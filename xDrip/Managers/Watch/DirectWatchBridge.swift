//
//  DirectWatchBridge.swift
//  xDrip
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import CryptoKit

// MARK: - Transmitter roles and collection policy

enum DirectWatchTransmitterFamily: String, Codable {
    case g6
    case g7

    func availableSlots(isAnubis: Bool) -> [UInt8] {
        self == .g7 || isAnubis ? [1, 2, 3] : [1, 2]
    }
}

enum DirectWatchCollectionPolicy {
    enum InvalidConnectionRecovery: Equatable {
        case retryWithoutOptions
        case stopInvalidRequest
    }

    static func invalidConnectionRecovery(usedDelayOption: Bool) -> InvalidConnectionRecovery {
        usedDelayOption ? .retryWithoutOptions : .stopInvalidRequest
    }
    enum PendingRecovery: Equatable {
        case wait
        case retrySavedPeripheral
        case discoverInForeground
    }

    // Retry a stalled connection before it blocks another reading cycle.
    static let pendingConnectionLimit: TimeInterval = 2 * 60
    static let discoveryFallbackLimit: TimeInterval = 6 * 60
    static let savedPeripheralRetriesBeforeDiscovery = 2
    static let phoneLinkTimeout: TimeInterval = 60
    static let liveSyncReplyTimeout: TimeInterval = 30

    /// Resume starts a new wait. A later Bluetooth connection resets it again.
    static func counterReference(resumedAt: Date?, lastConnectedAt: Date?) -> Date? {
        [resumedAt, lastConnectedAt].compactMap { $0 }.max()
    }

    static func counterElapsed(resumedAt: Date?, lastConnectedAt: Date?, isPaused: Bool, now: Date) -> TimeInterval? {
        guard !isPaused, let reference = counterReference(resumedAt: resumedAt, lastConnectedAt: lastConnectedAt) else { return nil }
        return max(0, now.timeIntervalSince(reference))
    }

    /// Let G6 finish its current advertising window without repeatedly authenticating
    /// the same sample. CoreBluetooth owns this delay even while watchOS suspends us.
    static func reconnectDelay(family: DirectWatchTransmitterFamily, completedAt: Date?, failedAttempts: Int, now: Date) -> TimeInterval {
        let cycleDelay: TimeInterval
        if family == .g6, let completedAt {
            // Clamp backward clock changes as well as the completed advertising window.
            let elapsed = max(0, now.timeIntervalSince(completedAt))
            cycleDelay = max(0, 60 - elapsed)
        } else { cycleDelay = 0 }
        let failureDelay: TimeInterval = failedAttempts > 0 ? min(30, pow(2, Double(min(failedAttempts, 5)))) : 0
        return max(cycleDelay, failureDelay)
    }

    static func pendingRecovery(startedAt: Date?, now: Date, isForeground: Bool, savedRetryCount: Int) -> PendingRecovery {
        guard let startedAt else { return .wait }
        let age = now.timeIntervalSince(startedAt)
        if !isForeground {
            // A restored request can remain connecting for hours without a failure callback.
            // Use an execution opportunity already granted by watchOS to retry the same bond,
            // once it has exceeded the normal connection wait. Issuing the retry resets
            // startedAt, so repeated phone messages cannot create a cancellation loop.
            // Discovery and central-manager recreation remain foreground-only recovery.
            return age >= pendingConnectionLimit ? .retrySavedPeripheral : .wait
        }
        guard age >= pendingConnectionLimit else { return .wait }
        return savedRetryCount < savedPeripheralRetriesBeforeDiscovery ? .retrySavedPeripheral : .discoverInForeground
    }

    static func requiresBluetoothRestart(previous: DirectWatchConfiguration?, next: DirectWatchConfiguration?) -> Bool {
        previous?.transmitterID != next?.transmitterID
            || previous?.transmitterFamily != next?.transmitterFamily
            || previous?.slot != next?.slot
            || previous?.sensorStartDate != next?.sensorStartDate
            || previous?.pairingCode != next?.pairingCode
    }
}

// MARK: - Local Watch alert policy

/// Send the full daily schedule so crossing midnight or leaving the phone behind does not
/// leave the Watch using yesterday's threshold. Values are always stored in mg/dL.
/// Phone enabled/disabled flags are intentionally omitted. Only the Watch switches decide
/// whether these thresholds can issue local notifications.
struct DirectWatchAlertEntry: Codable, Equatable {
    let startMinute: Int
    let threshold: Double
    /// The phone alarm type's enabled flag for this period. Used only in Split mode, where the Watch
    /// raises the phone's glucose alarms. A distinct key, so the "enabled" flags that older phone
    /// builds sent are still discarded and cannot drive Traditional Watch alerts.
    var phoneEnabled: Bool? = nil
    /// Fast Drop and Fast Rise only: the phone alarm's trigger value in mg/dL (Fast Drop raises only
    /// below it, Fast Rise only above it). threshold is then the change in mg/dL between two readings.
    var triggerValue: Double? = nil

    var isValid: Bool { (0..<1440).contains(startMinute) && threshold.isFinite && threshold > 0 }

    static func current(in entries: [Self]?, at date: Date, calendar: Calendar = .current) -> Self? {
        guard let entries, !entries.isEmpty, entries.allSatisfy(\.isValid) else { return nil }
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let sorted = entries.sorted { $0.startMinute < $1.startMinute }
        return sorted.last { $0.startMinute <= minute } ?? sorted.last
    }
}

enum DirectWatchAlertPolicy {
    /// Raw values cross WatchConnectivity. Add cases only at the end of the list.
    enum GlucoseAlert: String, Codable, CaseIterable {
        case urgentLow, low, high, urgentHigh, fastDrop, fastRise, missedReading

        /// The four threshold alarms every Split Watch build raises. A Watch raises the others only
        /// when its alarm status lists them (DirectWatchAlarmStatus.splitAlerts), so the phone never
        /// waits for an older Watch build that cannot raise them.
        static let thresholdAlerts: Set<GlucoseAlert> = [.urgentLow, .low, .high, .urgentHigh]
    }

    /// Split mode: the phone re-raises an unanswered glucose alarm on its first reading at least
    /// 5 minutes after the last one (ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes).
    /// The Watch repeats on the same reading cadence; 30 seconds less absorbs reading jitter, so the
    /// Watch is never one reading behind the phone. Traditional keeps glucoseAlertRepeatInterval.
    static let splitRepeatInterval: TimeInterval = 4.5 * 60
    /// The phone and the Watch receive the same G6 reading seconds apart. Two timestamps this close
    /// are the same reading; readings are 5 minutes apart.
    static let sameReadingTolerance: TimeInterval = 120

    /// Traditional: queued transfers do not prove a live connection. Only successful live exchanges
    /// advance this clock. At exactly sixty seconds the phone still owns notifications.
    /// Split: the Watch raises glucose alarms from its own readings whether or not the phone is in
    /// contact; the phone waits for the Watch and escalates.
    static func mayNotify(collecting: Bool, lastPhoneContact: Date?, now: Date, splitMode: Bool = false) -> Bool {
        collecting && (splitMode || (lastPhoneContact.map { now.timeIntervalSince($0) > DirectWatchCollectionPolicy.phoneLinkTimeout } ?? true))
    }

    /// Traditional: the Watch switch decides. Split: the phone's alarm type for this period decides,
    /// because the phone waits for the Watch to raise exactly the alarms the phone raises.
    static func alertEnabled(splitMode: Bool, watchSwitch: Bool, entry: DirectWatchAlertEntry?) -> Bool {
        splitMode ? (entry?.phoneEnabled ?? true) : watchSwitch
    }

    static func repeatInterval(splitMode: Bool) -> TimeInterval {
        splitMode ? splitRepeatInterval : ConstantsDirectWatch.glucoseAlertRepeatInterval
    }

    /// The Watch posts each alarm once per reading, whether it came from its own evaluation or a
    /// live message from the phone. lastRaisedReadings holds the reading time of the last alarm per kind.
    static func isDuplicate(_ alert: GlucoseAlert, readingAt: Date?, lastRaisedReadings: [GlucoseAlert: Date]) -> Bool {
        guard let readingAt, let last = lastRaisedReadings[alert] else { return false }
        return abs(readingAt.timeIntervalSince(last)) <= sameReadingTolerance
    }

    /// Mirrors the phone's alert groups: an urgent alert is checked first and, while it is
    /// cooling down or snoozed, its non-urgent partner stays silent instead of downgrading.
    /// Values and thresholds are mg/dL, compared after the phone's rounding (AlertKind.alertNeeded:
    /// whole mg/dL, or one decimal of the mg/dL value when the phone shows mmol/L), so both devices
    /// raise the same alarm kind for the same reading.
    static func glucoseAlert(value: Double, measuredAt: Date, now: Date,
                             urgent: DirectWatchAlertEntry?, low: DirectWatchAlertEntry?,
                             urgentEnabled: Bool, lowEnabled: Bool,
                             lastUrgent: Date?, lastLow: Date?,
                             high: DirectWatchAlertEntry? = nil, urgentHigh: DirectWatchAlertEntry? = nil,
                             highEnabled: Bool = false, urgentHighEnabled: Bool = false,
                             lastHigh: Date? = nil, lastUrgentHigh: Date? = nil,
                             isSnoozed: (GlucoseAlert) -> Bool = { _ in false },
                             isMgDl: Bool = true,
                             repeatInterval: TimeInterval = ConstantsDirectWatch.glucoseAlertRepeatInterval) -> GlucoseAlert? {
        let age = now.timeIntervalSince(measuredAt)
        guard value.isFinite, value > 0, age >= -60, age <= ConstantsDirectWatch.readingDelayedAfter else { return nil }
        func cooledDown(_ date: Date?) -> Bool {
            date.map { now.timeIntervalSince($0) >= repeatInterval } ?? true
        }
        func rounded(_ x: Double) -> Double {
            let multiplier: Double = isMgDl ? 1 : 10
            return (x * multiplier).rounded() / multiplier
        }
        let value = rounded(value)
        if urgentEnabled, let urgent, value < rounded(urgent.threshold) {
            // Never downgrade an urgent condition to Low while its repeat timer is active.
            return cooledDown(lastUrgent) && !isSnoozed(.urgentLow) ? .urgentLow : nil
        }
        if lowEnabled, let low, value < rounded(low.threshold) {
            return cooledDown(lastLow) && cooledDown(lastUrgent) && !isSnoozed(.low) && !isSnoozed(.urgentLow) ? .low : nil
        }
        if urgentHighEnabled, let urgentHigh, value > rounded(urgentHigh.threshold) {
            return cooledDown(lastUrgentHigh) && !isSnoozed(.urgentHigh) ? .urgentHigh : nil
        }
        if highEnabled, let high, value > rounded(high.threshold),
           cooledDown(lastHigh), cooledDown(lastUrgentHigh), !isSnoozed(.high), !isSnoozed(.urgentHigh) { return .high }
        return nil
    }

    // MARK: Split: Fast Drop and Fast Rise

    /// The phone compares the latest reading with the newest one at least 4 minutes older
    /// (BgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4)).
    static let rateMinimumReadingGap: TimeInterval = 4 * 60
    /// ... and raises Fast Drop or Fast Rise only when the two are less than 5 minutes 10 seconds
    /// apart (AlertKind.alertNeeded).
    static let rateMaximumReadingGap: TimeInterval = 5 * 60 + 10

    /// The reading the phone would compare the latest one with: the newest at least
    /// rateMinimumReadingGap older. Nil when there is none.
    static func rateComparisonReading(latestAt: Date, readings: [(measuredAt: Date, mgDl: Double)]) -> (measuredAt: Date, mgDl: Double)? {
        readings.filter { latestAt.timeIntervalSince($0.measuredAt) >= rateMinimumReadingGap }.max { $0.measuredAt < $1.measuredAt }
    }

    /// The phone's Fast Drop / Fast Rise condition (AlertKind.alertNeeded), with the same rounding as
    /// glucoseAlert: the readings at most rateMaximumReadingGap apart, the change between them (rounded
    /// values) more than the alarm's value, and the latest reading below (drop) or above (rise) the
    /// alarm's trigger value. All values mg/dL.
    static func rateConditionMet(_ alert: GlucoseAlert, latest: Double, latestAt: Date, previous: Double, previousAt: Date,
                                 entry: DirectWatchAlertEntry?, isMgDl: Bool) -> Bool {
        guard alert == .fastDrop || alert == .fastRise, let entry, let trigger = entry.triggerValue, trigger.isFinite, trigger > 0,
              latest.isFinite, latest > 0, previous.isFinite, previous > 0,
              latestAt.timeIntervalSince(previousAt) < rateMaximumReadingGap else { return false }
        func rounded(_ x: Double) -> Double {
            let multiplier: Double = isMgDl ? 1 : 10
            return (x * multiplier).rounded() / multiplier
        }
        if alert == .fastDrop {
            return rounded(previous) - rounded(latest) > rounded(entry.threshold) && rounded(latest) < rounded(trigger)
        }
        return rounded(latest) - rounded(previous) > rounded(entry.threshold) && rounded(latest) > rounded(trigger)
    }

    /// Split: the one alarm the Watch raises for a reading, in the phone's order of alert groups
    /// (AlertManager.checkAlerts): Fast Drop, then Urgent Low / Low, then Fast Rise, then Urgent High /
    /// High. A group whose alarm is cooling down or snoozed lets the next group be checked, as on the
    /// phone. Thresholds, rounding and cool-down as glucoseAlert.
    static func splitAlert(value: Double, measuredAt: Date, now: Date,
                           previous: (measuredAt: Date, mgDl: Double)?,
                           entries: [GlucoseAlert: DirectWatchAlertEntry],
                           enabled: (GlucoseAlert) -> Bool,
                           lastRaised: [GlucoseAlert: Date],
                           isSnoozed: (GlucoseAlert) -> Bool = { _ in false },
                           isMgDl: Bool = true,
                           repeatInterval: TimeInterval = splitRepeatInterval) -> GlucoseAlert? {
        let age = now.timeIntervalSince(measuredAt)
        guard value.isFinite, value > 0, age >= -60, age <= ConstantsDirectWatch.readingDelayedAfter else { return nil }
        func rate(_ alert: GlucoseAlert) -> GlucoseAlert? {
            guard enabled(alert), let previous,
                  rateConditionMet(alert, latest: value, latestAt: measuredAt, previous: previous.mgDl, previousAt: previous.measuredAt,
                                   entry: entries[alert], isMgDl: isMgDl),
                  lastRaised[alert].map({ now.timeIntervalSince($0) >= repeatInterval }) ?? true,
                  !isSnoozed(alert) else { return nil }
            return alert
        }
        func group(low: Bool) -> GlucoseAlert? {
            glucoseAlert(value: value, measuredAt: measuredAt, now: now,
                         urgent: entries[.urgentLow], low: entries[.low],
                         urgentEnabled: low && enabled(.urgentLow), lowEnabled: low && enabled(.low),
                         lastUrgent: lastRaised[.urgentLow], lastLow: lastRaised[.low],
                         high: entries[.high], urgentHigh: entries[.urgentHigh],
                         highEnabled: !low && enabled(.high), urgentHighEnabled: !low && enabled(.urgentHigh),
                         lastHigh: lastRaised[.high], lastUrgentHigh: lastRaised[.urgentHigh],
                         isSnoozed: isSnoozed, isMgDl: isMgDl, repeatInterval: repeatInterval)
        }
        return rate(.fastDrop) ?? group(low: true) ?? rate(.fastRise) ?? group(low: false)
    }

    // MARK: Split: Missed Reading

    /// How many Missed Reading postings the Watch schedules ahead. A Watch that gets no readings may
    /// not be woken, so the repeats are scheduled in advance, like the phone's repeating notification.
    static let splitMissedReadingPostings = 3
    /// A response on the Watch re-arms Missed Reading this much later, as dismissing the phone's
    /// Missed Reading notification snoozes it for 5 minutes (AlertManager).
    static let splitMissedReadingRearmInterval: TimeInterval = SplitWatchAlarmPolicy.missedReadingRearmMinutes * 60

    /// Split: when the Watch raises Missed Reading for its own last reading, mirroring the phone's
    /// planned Missed Reading notification (AlertKind.alertNeeded .missedreading): due the alarm's
    /// minutes after the last reading, using the period that applies at the last reading; if the
    /// period at the due time is a different one, it is skipped when that period is off and uses that
    /// period's minutes when they are longer. With the period off, the next period decides. Then
    /// repeating every period, like the phone's repeating notification. A snooze or a re-arm after
    /// the last reading moves the start. Times already past are not returned: they were posted.
    /// Empty when Missed Reading is off or the schedule is missing or invalid.
    static func splitMissedReadingTimes(lastReadingAt: Date, schedule: [DirectWatchAlertEntry]?, snoozedUntil: Date?,
                                        rearmAt: Date?, now: Date, count: Int = splitMissedReadingPostings,
                                        calendar: Calendar = .current) -> [Date] {
        guard let current = DirectWatchAlertEntry.current(in: schedule, at: lastReadingAt, calendar: calendar),
              let schedule else { return [] }
        func minutes(_ entry: DirectWatchAlertEntry) -> TimeInterval { entry.threshold * 60 }
        var period: TimeInterval
        var due: Date
        if current.phoneEnabled ?? true {
            period = minutes(current)
            due = lastReadingAt.addingTimeInterval(period)
            if let atDue = DirectWatchAlertEntry.current(in: schedule, at: due, calendar: calendar), atDue.startMinute != current.startMinute {
                guard atDue.phoneEnabled ?? true else { return [] }
                if atDue.threshold > current.threshold {
                    period = minutes(atDue)
                    due = lastReadingAt.addingTimeInterval(period)
                }
            }
        } else {
            // The next period, if it has Missed Reading on: due no earlier than that period's start.
            let sorted = schedule.sorted { $0.startMinute < $1.startMinute }
            guard let next = sorted.first(where: { $0.startMinute > current.startMinute }) ?? sorted.first,
                  next.startMinute != current.startMinute, next.phoneEnabled ?? true else { return [] }
            period = minutes(next)
            let dayStart = calendar.startOfDay(for: lastReadingAt)
            var nextStart = dayStart.addingTimeInterval(TimeInterval(next.startMinute * 60))
            if nextStart <= lastReadingAt { nextStart = calendar.date(byAdding: .day, value: 1, to: nextStart) ?? nextStart.addingTimeInterval(86_400) }
            due = max(lastReadingAt.addingTimeInterval(period), nextStart)
        }
        period = max(60, period)
        var start = due
        for date in [snoozedUntil, rearmAt].compactMap({ $0 }) where date > lastReadingAt { start = max(start, date) }
        // Past times already went off: continue with the next repeat, never one in the past.
        var first = start
        if first <= now {
            let skipped = floor(now.timeIntervalSince(first) / period) + 1
            first = first.addingTimeInterval(skipped * period)
        }
        return (0..<max(0, count)).map { first.addingTimeInterval(TimeInterval($0) * period) }
    }

    /// A pending OS notification cannot run a reachability check at delivery time. Move its
    /// deadline on each live exchange so it can never fire inside the recent-contact window.
    static func missedReadingDeadline(collectedAt: Date, lastPhoneContact: Date?) -> Date {
        let missed = collectedAt.addingTimeInterval(ConstantsDirectWatch.missedReadingNotificationDelay)
        return max(missed, lastPhoneContact?.addingTimeInterval(DirectWatchCollectionPolicy.phoneLinkTimeout + 1) ?? missed)
    }
}

// MARK: - Split Watch alarms

/// Phone setting. Traditional keeps every alarm on the phone. Split: the Watch raises glucose
/// alarms from its own readings, and the phone sounds them only if nobody answers on the Watch.
enum WatchAlarmMode: Int, CaseIterable {
    case traditional = 0
    case split = 1
}

/// Pure rules for Split mode. Both devices evaluate the same thresholds (phone schedules synced in
/// DirectWatchConfiguration). The Watch sounds; the phone waits for a Watch response and escalates.
enum SplitWatchAlarmPolicy {
    /// A Watch reading or any Watch message (live or queued) within this window: the Watch is
    /// collecting, so it evaluates the same readings as the phone.
    static let watchCollectingWindow: TimeInterval = 10 * 60
    /// A Watch alarm status older than this no longer shows that the Watch can alarm now (for
    /// example a Watch just put on its charger). The Watch sends a fresh status with every reading.
    static let alarmStatusMaximumAge: TimeInterval = 10 * 60
    /// Test on Watch: no reply within this time is reported as no reply.
    static let liveTestReplyTimeout: TimeInterval = 15
    /// The OS-scheduled phone backstop fires this long after the in-app escalation, so a running
    /// app replaces it with the full alarm (Override Mute, repeat) instead of doubling it.
    static let backstopGrace: TimeInterval = 15
    /// A response to Missed Reading on the Watch plans it again this much later on both devices, as
    /// dismissing the phone's Missed Reading notification does (AlertManager).
    static let missedReadingRearmMinutes: Double = 5
    static let escalationDelayOptionsInMinutes = [2, 5, 10, 15]
    static let defaultEscalationDelayInMinutes = 5

    enum Owner: Equatable { case phone, watch }
    enum EscalationStep: Equatable { case wait(until: Date), firePhone, done }

    struct Devices: OptionSet, Equatable {
        let rawValue: Int
        static let phone = Devices(rawValue: 1)
        static let watch = Devices(rawValue: 2)
    }

    /// Whether the phone may leave a glucose alarm to the Watch. Anything but able: the phone sounds now.
    enum WatchCapability: Equatable {
        case able
        /// Direct to Watch is off, or no paired Watch has xDrip installed.
        case notConfigured
        /// The Watch has not reported its alarm status (Watch app not updated or never opened).
        case noStatus
        /// The Watch reported that notifications for xDrip are not allowed; it can never alarm.
        case notificationsOff(authorization: String)
        /// The Watch has not yet received Split mode from the phone.
        case splitNotConfirmed
        /// No Watch reading or message within watchCollectingWindow.
        case notCollecting(lastHeard: Date?)
        /// The Watch reported that it is on its charger (charging or full), so nobody is wearing it.
        case onCharger
        /// The Watch's last alarm status is older than alarmStatusMaximumAge (or from the future).
        case statusStale(at: Date)
    }

    static func watchIsCollecting(lastReading: Date?, lastContact: Date?, now: Date) -> Bool {
        guard let latest = [lastReading, lastContact].compactMap({ $0 }).max() else { return false }
        let age = now.timeIntervalSince(latest)
        return age >= -60 && age <= watchCollectingWindow
    }

    static func watchCapability(configured: Bool, lastReading: Date?, lastContact: Date?,
                                status: DirectWatchAlarmStatus?, now: Date) -> WatchCapability {
        guard configured else { return .notConfigured }
        guard let status else { return .noStatus }
        let statusAge = now.timeIntervalSince(status.at)
        guard statusAge >= -60 && statusAge <= alarmStatusMaximumAge else { return .statusStale(at: status.at) }
        guard status.notificationsAllowed else { return .notificationsOff(authorization: status.authorization) }
        guard status.splitMode else { return .splitNotConfirmed }
        guard !status.isOnCharger else { return .onCharger }
        guard watchIsCollecting(lastReading: lastReading, lastContact: lastContact, now: now) else {
            return .notCollecting(lastHeard: [lastReading, lastContact].compactMap { $0 }.max())
        }
        return .able
    }

    /// Which device sounds an immediate glucose alarm the phone has just decided to raise.
    static func owner(mode: WatchAlarmMode, alertIsRoutable: Bool, capability: WatchCapability) -> Owner {
        mode == .split && alertIsRoutable && capability == .able ? .watch : .phone
    }

    /// While the phone waits: a response ends the episode; otherwise the phone sounds at the deadline.
    static func escalationStep(acknowledged: Bool, episodeStart: Date, delay: TimeInterval, now: Date) -> EscalationStep {
        if acknowledged { return .done }
        let deadline = episodeStart.addingTimeInterval(delay)
        return now >= deadline ? .firePhone : .wait(until: deadline)
    }

    /// A Watch response answers the phone's waiting alarm when the user responded after the phone
    /// started waiting, or responded to the Watch alarm for the same (or a newer) reading. The second
    /// case covers a Watch that got the reading, alarmed and was answered before the phone got its copy.
    /// A response to an earlier reading's alarm, delivered late, never answers a newer alarm.
    /// A Watch "raised" report is not a response: raising is not the user noticing.
    static func responseAnswers(respondedAt: Date, responseReadingAt: Date?,
                                episodeStart: Date, episodeReadingAt: Date?) -> Bool {
        if respondedAt >= episodeStart { return true }
        guard let responseReadingAt, let episodeReadingAt else { return false }
        return responseReadingAt >= episodeReadingAt.addingTimeInterval(-DirectWatchAlertPolicy.sameReadingTolerance)
    }

    /// Missed Reading repeats for the same last reading, so the reading cannot match a response to its
    /// episode. A Watch response answers the phone's waiting Missed Reading only when the user
    /// responded no earlier than sameReadingTolerance before it was due (the Watch's own last reading
    /// may be a few seconds older than the phone's). A response to an earlier Missed Reading of the
    /// same gap never answers a later one: the phone then sounds at its escalation time.
    static func missedReadingResponseAnswers(respondedAt: Date, dueAt: Date) -> Bool {
        respondedAt >= dueAt.addingTimeInterval(-DirectWatchAlertPolicy.sameReadingTolerance)
    }

    /// responseAnswers for every kind: Missed Reading by its due time, the others by reading.
    static func responseAnswers(_ alert: DirectWatchAlertPolicy.GlucoseAlert, respondedAt: Date, responseReadingAt: Date?,
                                episodeStart: Date, episodeReadingAt: Date?) -> Bool {
        alert == .missedReading
            ? missedReadingResponseAnswers(respondedAt: respondedAt, dueAt: episodeStart)
            : responseAnswers(respondedAt: respondedAt, responseReadingAt: responseReadingAt,
                              episodeStart: episodeStart, episodeReadingAt: episodeReadingAt)
    }

    /// What the phone does with its planned Missed Reading notification, due at dueAt.
    enum MissedReadingPlan: Equatable {
        /// Schedule the phone's own notification for dueAt exactly as in Traditional mode.
        case phoneAtDue
        /// The Watch raises it from its own readings; the phone sounds at dueAt + escalation unless
        /// a Watch response arrives, or at once when the Watch can no longer alarm.
        case watchFirst(escalateAt: Date)
    }

    /// Split Missed Reading ownership. The phone leaves Missed Reading to the Watch only in Split mode,
    /// with an able Watch whose build raises Missed Reading, and only while the escalation time is
    /// still ahead. Anything else (including no Watch reading or contact for 10 minutes): the phone
    /// schedules its own Missed Reading exactly as in Traditional mode. When in doubt, the phone sounds.
    static func missedReadingPlan(mode: WatchAlarmMode, watchRaisesMissedReading: Bool, capability: WatchCapability,
                                  dueAt: Date, delay: TimeInterval, now: Date) -> MissedReadingPlan {
        guard owner(mode: mode, alertIsRoutable: watchRaisesMissedReading, capability: capability) == .watch else { return .phoneAtDue }
        let escalateAt = dueAt.addingTimeInterval(delay)
        return escalateAt > now ? .watchFirst(escalateAt: escalateAt) : .phoneAtDue
    }

    /// When the phone, having left a Missed Reading to the Watch, sounds it after all.
    /// - returns: the time the phone's own notification should go off: dueAt when the Watch can no
    ///   longer alarm before the Missed Reading is due (as in Traditional mode), now when it is due or
    ///   overdue and nobody answered by the escalation time or the Watch can no longer alarm; nil while
    ///   the phone still waits.
    static func missedReadingPhoneTime(dueAt: Date, delay: TimeInterval, watchAble: Bool, answered: Bool, now: Date) -> Date? {
        if answered { return nil }
        if !watchAble { return max(dueAt, now) }
        return now >= dueAt.addingTimeInterval(delay) ? now : nil
    }

    /// Whole-system view of one glucose alarm condition. phoneEvaluates: the phone has the reading
    /// and raises the alarm. watchRaises: the Watch raised it from its own reading (or a live copy).
    /// elapsed: time since the phone started waiting.
    static func soundingDevices(mode: WatchAlarmMode, alertIsRoutable: Bool, phoneEvaluates: Bool,
                                capability: WatchCapability, watchRaises: Bool,
                                acknowledged: Bool, elapsed: TimeInterval, delay: TimeInterval) -> Devices {
        if acknowledged { return [] }
        let watch: Devices = watchRaises && alertIsRoutable ? .watch : []
        guard phoneEvaluates else { return watch }
        switch owner(mode: mode, alertIsRoutable: alertIsRoutable, capability: capability) {
        case .phone:
            return Devices.phone.union(watch)
        case .watch:
            let start = Date(timeIntervalSince1970: 0)
            switch escalationStep(acknowledged: false, episodeStart: start, delay: delay, now: start.addingTimeInterval(elapsed)) {
            case .firePhone: return Devices.phone.union(watch)
            case .wait, .done: return watch
            }
        }
    }
}

/// Settings > Alarm Types "Test on Watch": what happened to the live test message.
enum SplitWatchTestResult: Equatable {
    /// The Watch replied that it posted the test notification.
    case delivered
    /// The Watch replied that it could not post it (for example notifications not allowed).
    case refused(reason: String)
    /// The live link was not available, with the WCSession reason.
    case notReachable(reason: String)
    /// sendMessage failed.
    case failed(reason: String)
    /// No reply within liveTestReplyTimeout.
    case noReply
    /// Not delivered live; queued with transferUserInfo. The Watch posts it when watchOS next wakes
    /// the xDrip Watch app (the same way real Split alarms reach the Watch) and reports back.
    case queued(title: String)

    /// Whether a live result means the test should also go by the queued path. Refused (the Watch
    /// answered that it cannot post notifications) and delivered do not; the Watch was reached.
    var fallsBackToQueue: Bool {
        switch self {
        case .delivered, .refused, .queued: return false
        case .notReachable, .failed, .noReply: return true
        }
    }
}

/// Settings > Alarm Types "Test on Watch": how a test goes to the Watch. Live when the Watch app is
/// reachable now; otherwise queued, which wakes the Watch app at its next opportunity.
enum SplitWatchTestRoute: Equatable {
    case live
    case queued

    static func route(reachableNow: Bool) -> Self { reachableNow ? .live : .queued }
}

/// Watch to phone: what happened to a test alarm (live or queued) on the Watch.
struct DirectWatchSplitTestReport: Codable, Equatable {
    static let key = "splitWatchTestReport"
    let alarmID: String
    /// The Watch posted the test notification. False: refused, with reason.
    let shown: Bool
    let at: Date
    var reason: String? = nil

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Phone side: the last Test on Watch, kept so the alarm type editor shows its outcome when reopened.
struct SplitWatchLastTest: Codable, Equatable {
    let alarmID: String
    let alertTypeName: String
    let sentAt: Date
    var queued: Bool
    var report: DirectWatchSplitTestReport? = nil
}

/// Watch side: whether a test alarm received by the queued path should be posted now. Only tests
/// are ever queued (real alarms are raised by the Watch from its own readings); each test is posted
/// once even if it arrives both live and queued; a test that waited longer than maximumAge (Watch
/// off or away for a long time) is dropped rather than shown out of context.
enum SplitWatchQueuedTestPolicy {
    static let maximumAge: TimeInterval = 60 * 60
    /// How many recent test IDs the Watch remembers for dedupe.
    static let rememberedIDs = 20

    static func shouldPost(_ alarm: DirectWatchSplitAlarm, alreadyPosted: [String], now: Date) -> Bool {
        guard alarm.isTest, !alreadyPosted.contains(alarm.id) else { return false }
        let age = now.timeIntervalSince(alarm.raisedAt)
        return age >= -5 * 60 && age <= maximumAge
    }

    static func remember(_ id: String, in posted: [String]) -> [String] {
        Array((posted.filter { $0 != id } + [id]).suffix(rememberedIDs))
    }
}

/// Phone to Watch, live only: the phone raised this alarm now. An optimisation for a reachable
/// Watch whose own reading is late or missing; the Watch posts it unless it already posted this kind
/// for this reading. Tests use it too, and the Watch replies deliveredKey or refusedKey.
struct DirectWatchSplitAlarm: Codable, Equatable {
    static let key = "splitWatchAlarm"
    static let deliveredKey = "splitWatchAlarmDelivered"
    static let refusedKey = "splitWatchAlarmRefused"
    let id: String
    let alert: DirectWatchAlertPolicy.GlucoseAlert
    let title: String
    let body: String
    let raisedAt: Date
    /// The phone's reading for this alarm. Optional for older payloads and tests.
    var readingAt: Date? = nil

    /// Phone to Watch, queued (transferUserInfo): a test that could not go live. Its own key, so
    /// only tests ever take the queued path.
    static let queuedTestKey = "splitWatchAlarmQueuedTest"

    var queuedTestPayload: [String: Any] {
        guard isTest, let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.queuedTestKey: data]
    }

    static func decodeQueuedTest(_ payload: [String: Any]) -> Self? {
        guard let data = payload[queuedTestKey] as? Data, data.count <= 4096,
              let alarm = try? JSONDecoder().decode(Self.self, from: data), alarm.isTest else { return nil }
        return alarm
    }

    /// Test alarms from Settings > Alarm Types carry this ID prefix. Both devices ignore responses
    /// to them: no snooze, no escalation.
    static let testIDPrefix = "test."

    static func isTestID(_ id: String?) -> Bool { id?.hasPrefix(testIDPrefix) == true }

    var isTest: Bool { Self.isTestID(id) }

    /// The Watch notification kind: a test has its own, so it never replaces a real alarm still on
    /// the Watch. Real alarms share the Watch's own kind, so a live copy replaces, never doubles.
    /// Each posting gets a unique identifier under this kind (WatchAlarmNotifications).
    var notificationKind: String { isTest ? WatchAlarmNotifications.testKind : WatchAlarmNotifications.kind(for: alert) }

    /// A test alarm. alert only fills the required field; the Watch ignores responses to tests.
    static func test(title: String, body: String, at date: Date) -> Self {
        Self(id: testIDPrefix + UUID().uuidString, alert: .high, title: title, body: body, raisedAt: date)
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Identifiers for glucose alarm and test notifications on the Watch.
///
/// watchOS treats a request whose identifier matches a notification still in Notification Center
/// as an update: one tap, no banner, no sound. So every posting gets a unique identifier under its
/// kind ("directWatch.low.<token>.1"), and the older ones of that kind are removed first, which
/// keeps one per kind in Notification Center and lets the new one alert in full.
///
/// Each posting is two copies: the first at once, the repeat `repeatDelay` later (a second tap and
/// sound; a backgrounded Watch app cannot tap or sound by itself). The repeat replaces the first.
enum WatchAlarmNotifications {
    /// Gap between the first copy and its repeat.
    static let repeatDelay: TimeInterval = 5
    /// Kind of the tests from the phone's Settings > Alarm Types.
    static let testKind = "splitWatchAlarm.test"
    static let firstCopySuffix = "1"
    static let repeatCopySuffix = "2"

    /// Kind of a real glucose alarm, also the fixed identifier builds before 7.3.0 (7) used.
    static func kind(for alert: DirectWatchAlertPolicy.GlucoseAlert) -> String { "directWatch.\(alert.rawValue)" }

    /// Every kind a glucose alarm was ever posted under (including the old "splitWatchAlarm.<kind>").
    static func kinds(for alert: DirectWatchAlertPolicy.GlucoseAlert) -> [String] {
        [kind(for: alert), "splitWatchAlarm.\(alert.rawValue)"]
    }

    /// Kinds that keep one notification each in Notification Center.
    static var allKinds: [String] { DirectWatchAlertPolicy.GlucoseAlert.allCases.map { kind(for: $0) } + [testKind] }

    /// One alarm or test as posted: a first copy and its repeat share the posting id.
    struct Posting: Equatable {
        let kind: String
        /// "<kind>.<token>"; carried in userInfo so a response finds the other copy.
        let id: String
        var firstIdentifier: String { "\(id).\(WatchAlarmNotifications.firstCopySuffix)" }
        var repeatIdentifier: String { "\(id).\(WatchAlarmNotifications.repeatCopySuffix)" }
        var identifiers: [String] { [firstIdentifier, repeatIdentifier] }

        init(kind: String, token: String = UUID().uuidString) {
            self.kind = kind
            id = "\(kind).\(token)"
        }

        /// The posting a userInfo posting id names. Nil for notifications from older builds.
        init?(postingID: String?) {
            guard let postingID, let kind = WatchAlarmNotifications.allKinds.first(where: { postingID.hasPrefix($0 + ".") }),
                  postingID.count > kind.count + 1 else { return nil }
            self.kind = kind
            id = postingID
        }
    }

    /// True for the kind's fixed identifier (older builds) and every unique identifier under it.
    /// "directWatch.low" never matches "directWatch.urgentLow…" or "directWatch.lowX".
    static func belongs(_ identifier: String, to kind: String) -> Bool {
        identifier == kind || identifier.hasPrefix(kind + ".")
    }

    /// Identifiers among `identifiers` that belong to any of `kinds`.
    static func matching(_ kinds: [String], in identifiers: [String]) -> [String] {
        identifiers.filter { identifier in kinds.contains { belongs(identifier, to: $0) } }
    }

    /// Before posting: every delivered or pending notification of the same kind that is not this posting.
    static func toRemoveBeforePosting(_ posting: Posting, delivered: [String], pending: [String]) -> (delivered: [String], pending: [String]) {
        let older = { (identifier: String) in belongs(identifier, to: posting.kind) && !belongs(identifier, to: posting.id) }
        return (delivered.filter(older), pending.filter(older))
    }

    /// When a copy is shown: the other delivered notifications of its kind (the first copy, when the repeat shows).
    static func toRemoveWhenShown(_ identifier: String, delivered: [String]) -> [String] {
        guard let kind = allKinds.first(where: { belongs(identifier, to: $0) }) else { return [] }
        return delivered.filter { $0 != identifier && belongs($0, to: kind) }
    }

    /// A tidy pass: per kind, every delivered notification but the newest (the first copy, once its
    /// repeat has been delivered, and anything an overlapping posting left behind).
    static func superseded(delivered: [(identifier: String, date: Date)]) -> [String] {
        allKinds.flatMap { kind -> [String] in
            let ofKind = delivered.filter { belongs($0.identifier, to: kind) }
            guard let newest = ofKind.max(by: { ($0.date, $0.identifier) < ($1.date, $1.identifier) }) else { return [] }
            return ofKind.filter { $0.identifier != newest.identifier }.map(\.identifier)
        }
    }
}

/// The reading on a High, Low, Urgent High or Urgent Low alarm notification, in the title as well
/// as the body, so it shows on the iPhone banner and lock screen and on the Watch short look
/// without opening the notification. Content only: identifiers, timing, sounds and snoozes are
/// not touched. Shared by the phone (AlertKind.glucoseNotificationText) and the Watch.
enum GlucoseAlarmNotificationText {
    static let separator = " \u{00B7} "
    /// Readings further apart than this give no trend arrow on the Watch.
    static let trendMaximumReadingGap: TimeInterval = 15 * 60

    static func unit(isMgDl: Bool) -> String { isMgDl ? "mg/dL" : "mmol/L" }

    /// "62" or "3.4", as the Watch has always formatted it. The phone passes its own
    /// (Double.mgDlToMmolAndToString).
    static func valueText(mgDl: Double, isMgDl: Bool) -> String {
        isMgDl ? String(format: "%.0f", mgDl) : String(format: "%.1f", mgDl / 18)
    }

    /// "62 mg/dL \u{2198}", or "62 mg/dL" without a trend.
    static func reading(valueText: String, isMgDl: Bool, trendArrow: String?) -> String {
        let base = "\(valueText.trimmingCharacters(in: .whitespaces)) \(unit(isMgDl: isMgDl))"
        guard let arrow = trendArrow?.trimmingCharacters(in: .whitespaces), !arrow.isEmpty else { return base }
        return "\(base) \(arrow)"
    }

    /// Reading first, so it stays visible when a small screen cuts the title:
    /// "\u{203C}\u{FE0F} 48 mg/dL \u{2193} \u{00B7} VERY LOW ALARM", "62 mg/dL \u{2198} \u{00B7} LOW ALARM".
    static func title(reading: String, name: String, prefix: String = "") -> String {
        let prefix = prefix.trimmingCharacters(in: .whitespaces)
        let name = name.trimmingCharacters(in: .whitespaces)
        return (prefix.isEmpty ? "" : prefix + " ") + reading + (name.isEmpty ? "" : separator + name)
    }

    /// Arrow for a change in mg/dL per minute, with BgReading.slopeArrow's thresholds.
    static func trendArrow(mgDlPerMinute: Double) -> String? {
        guard mgDlPerMinute.isFinite else { return nil }
        switch mgDlPerMinute {
        case ...(-3.5): return "\u{2193}\u{2193}"
        case ...(-2): return "\u{2193}"
        case ...(-1): return "\u{2198}"
        case ...1: return "\u{2192}"
        case ...2: return "\u{2197}"
        case ...3.5: return "\u{2191}"
        default: return "\u{2191}\u{2191}"
        }
    }

    /// Arrow from two readings (mg/dL). Nil without a previous reading, or when they are out of
    /// order or more than trendMaximumReadingGap apart.
    static func trendArrow(latest: Double, latestAt: Date, previous: Double?, previousAt: Date?) -> String? {
        guard let previous, let previousAt, latest.isFinite, previous.isFinite else { return nil }
        let gap = latestAt.timeIntervalSince(previousAt)
        guard gap > 0, gap <= trendMaximumReadingGap else { return nil }
        return trendArrow(mgDlPerMinute: (latest - previous) / (gap / 60))
    }
}

/// Watch to phone: the user responded to an alarm (opened, tapped, dismissed or snoozed).
/// alarmID is set only for live copies and tests. readingAt is the reading the alarm was for.
struct DirectWatchSplitAlarmAck: Codable, Equatable {
    static let key = "splitWatchAlarmAck"
    let alarmID: String?
    let alert: DirectWatchAlertPolicy.GlucoseAlert
    let snoozed: Bool
    let at: Date
    var readingAt: Date? = nil

    /// A response to a test alarm from Settings > Alarm Types.
    var isTest: Bool { DirectWatchSplitAlarm.isTestID(alarmID) }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Watch to phone: the Watch posted a glucose alarm. For the phone's log and settings status only;
/// it never ends the phone's wait.
struct DirectWatchSplitAlarmRaised: Codable, Equatable {
    static let key = "splitWatchAlarmRaised"
    let alert: DirectWatchAlertPolicy.GlucoseAlert
    let raisedAt: Date
    let readingAt: Date?
    let mgDl: Double?

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Watch to phone, with every status message and reading batch: whether this Watch can sound
/// Split alarms. Without a report that allows it, the phone sounds every alarm itself.
struct DirectWatchAlarmStatus: Codable, Equatable {
    static let key = "splitWatchAlarmStatus"
    /// Notifications for xDrip are authorized on the Watch and alerts are not disabled.
    let notificationsAllowed: Bool
    /// UNAuthorizationStatus and alert setting as text, for the phone's settings and log.
    let authorization: String
    /// The Watch has Split mode from the phone's configuration.
    let splitMode: Bool
    let at: Date
    /// WKInterfaceDevice battery state. Nil from older Watch builds.
    var batteryState: DirectWatchBatteryState? = nil
    /// Raw values of the GlucoseAlert kinds this Watch build raises in Split mode. Nil from older
    /// Watch builds, which raise only the four threshold alarms.
    var splitAlerts: [String]? = nil

    /// The alarms the phone may leave to this Watch. Always the four threshold alarms; others only
    /// when this Watch build lists them.
    var supportedSplitAlerts: Set<DirectWatchAlertPolicy.GlucoseAlert> {
        DirectWatchAlertPolicy.GlucoseAlert.thresholdAlerts
            .union((splitAlerts ?? []).compactMap(DirectWatchAlertPolicy.GlucoseAlert.init(rawValue:)))
    }

    /// Charging or full: the Watch is on its charger, not on a wrist.
    var isOnCharger: Bool { batteryState == .charging || batteryState == .full }

    /// Same content apart from the time it was stamped.
    func sameReport(as other: DirectWatchAlarmStatus?) -> Bool {
        guard let other else { return false }
        return notificationsAllowed == other.notificationsAllowed && authorization == other.authorization
            && splitMode == other.splitMode && batteryState == other.batteryState && splitAlerts == other.splitAlerts
    }

    /// The same report stamped now with the current battery state, for the next message to the phone.
    func refreshed(batteryState: DirectWatchBatteryState?, splitMode: Bool, at date: Date) -> DirectWatchAlarmStatus {
        DirectWatchAlarmStatus(notificationsAllowed: notificationsAllowed, authorization: authorization,
                               splitMode: splitMode, at: date, batteryState: batteryState, splitAlerts: splitAlerts)
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Watch battery state, as WKInterfaceDevice reports it.
enum DirectWatchBatteryState: String, Codable {
    case unknown, unplugged, charging, full
}

/// Phone to Watch: the phone's snooze state (the source of truth) for the Watch glucose alerts.
struct DirectWatchAlarmSnoozes: Codable, Equatable {
    static let key = "splitWatchAlarmSnoozes"
    var until: [DirectWatchAlertPolicy.GlucoseAlert: Date] = [:]
    var all: Date? = nil

    func isSnoozed(_ alert: DirectWatchAlertPolicy.GlucoseAlert, at now: Date) -> Bool {
        (all.map { $0 > now } ?? false) || (until[alert].map { $0 > now } ?? false)
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.key: data]
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload[key] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

// MARK: - Setup and cross-device controls

/// Identifies the Bluetooth binding independently of sensor dates and display settings.
struct DirectWatchConnectionIdentity: Codable, Equatable {
    let transmitterID: String
    let family: DirectWatchTransmitterFamily
    let slot: UInt8
}

/// A separate clock keeps offline Watch choices independent of phone configuration updates.
/// UUID ordering resolves simultaneous changes consistently on both devices.
struct DirectWatchCollectionControl: Codable, Equatable {
    let connection: DirectWatchConnectionIdentity
    let isPaused: Bool
    let revision: Double
    let id: String
    // Optional for controls saved before the resume counter was introduced.
    let changedAt: Date?

    init(connection: DirectWatchConnectionIdentity, isPaused: Bool,
         previousRevision: Double = 0, now: Date = .now) {
        self.connection = connection
        self.isPaused = isPaused
        revision = max(now.timeIntervalSince1970, previousRevision + 1)
        id = UUID().uuidString
        changedAt = now
    }

    func resumedAt(for connection: DirectWatchConnectionIdentity?) -> Date? {
        self.connection == connection && !isPaused ? changedAt : nil
    }

    func isNewer(than previous: DirectWatchCollectionControl?) -> Bool {
        guard revision.isFinite, revision > 0 else { return false }
        guard let previous else { return true }
        return revision > previous.revision || (revision == previous.revision && id > previous.id)
    }

    func supersedes(_ previous: Self?, for connection: DirectWatchConnectionIdentity?) -> Bool {
        self.connection == connection && isNewer(than: previous?.connection == connection ? previous : nil)
    }

    static func decode(_ payload: [String: Any]) -> DirectWatchCollectionControl? {
        guard let data = payload["directWatchCollectionControl"] as? Data, data.count <= 2048,
              let control = try? JSONDecoder().decode(Self.self, from: data),
              control.revision.isFinite, control.revision > 0, UUID(uuidString: control.id) != nil else { return nil }
        return control
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["directWatchCollectionControl": data]
    }
}

/// Connection telemetry is separate from readings: an authenticated reading may follow later.
struct DirectWatchConnectionEvent: Codable {
    let connection: DirectWatchConnectionIdentity
    let connectedAt: Date
    let controlID: String?

    func matches(_ configuration: DirectWatchConfiguration, control: DirectWatchCollectionControl?, now: Date) -> Bool {
        connection == configuration.connectionIdentity && controlID == control?.id
            && connectedAt.timeIntervalSince1970.isFinite && connectedAt >= configuration.sensorStartDate
            && connectedAt <= now.addingTimeInterval(60)
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload["directWatchConnectionEvent"] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["directWatchConnectionEvent": data]
    }
}

/// Configuration shared by the phone and Watch, without Core Data or Bluetooth objects.
struct DirectWatchConfiguration: Codable, Equatable {
    let transmitterID: String
    let slot: UInt8
    let isAnubis: Bool
    var sensorStartDate: Date
    var isMgDl: Bool
    var low: Double
    var high: Double
    // Older stored configurations may not contain the family or pairing code.
    var family: DirectWatchTransmitterFamily? = nil
    var pairingCode: String? = nil
    var deviceName: String? = nil
    // Optional so older phone and Watch builds can still exchange collection configuration.
    // Missing or invalid schedules silence their alerts without stopping Bluetooth collection.
    var urgentLowSchedule: [DirectWatchAlertEntry]? = nil
    var lowSchedule: [DirectWatchAlertEntry]? = nil
    var highSchedule: [DirectWatchAlertEntry]? = nil
    var urgentHighSchedule: [DirectWatchAlertEntry]? = nil
    // Split only: the phone's Fast Drop, Fast Rise and Missed Reading alarm schedules. For Missed
    // Reading the threshold is the alarm's minutes. Missing: the Watch does not raise these.
    var fastDropSchedule: [DirectWatchAlertEntry]? = nil
    var fastRiseSchedule: [DirectWatchAlertEntry]? = nil
    var missedReadingSchedule: [DirectWatchAlertEntry]? = nil
    // The phone's Watch Notifications setting (WatchAlarmMode raw value) and Split escalation
    // minutes. Sent with the configuration so a sleeping Watch app has them when it next collects.
    var alarmMode: Int? = nil
    var splitEscalationMinutes: Int? = nil

    /// Split mode: the Watch raises the phone's glucose alarms from its own readings.
    var isSplitAlarmMode: Bool { alarmMode == WatchAlarmMode.split.rawValue }

    var transmitterFamily: DirectWatchTransmitterFamily { family ?? .g6 }
    var connectionIdentity: DirectWatchConnectionIdentity {
        DirectWatchConnectionIdentity(transmitterID: transmitterID, family: transmitterFamily, slot: slot)
    }

    func isValid(phoneSlot: UInt8? = nil) -> Bool {
        guard transmitterFamily.availableSlots(isAnubis: isAnubis).contains(slot), slot != phoneSlot,
              sensorStartDate.timeIntervalSince1970.isFinite,
              low.isFinite, high.isFinite, low > 0, high > low else { return false }
        switch transmitterFamily {
        case .g6:
            return transmitterID.count == 6 && transmitterID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        case .g7:
            return transmitterID.uppercased().hasPrefix("DX") && transmitterID.count >= 4
                && pairingCode?.count == 4 && pairingCode?.allSatisfy(\.isNumber) == true
        }
    }
}

// MARK: - Durable readings and local session boundaries

/// Local collection sessions use the time the Watch applies a choice, not the phone's request time.
struct DirectWatchCollectionSession: Codable, Equatable, Identifiable {
    let id: UUID
    let connection: DirectWatchConnectionIdentity
    let startedAt: Date
    let isResume: Bool
    var endedAt: Date?
    var endedByPause: Bool = false
    // Preserve this identity after old acknowledged readings expire from the local history.
    // Otherwise the oldest retained reading would incorrectly look like the session's first.
    var firstReadingID: String? = nil

    /// Acquisition times keep delayed phone sync and backfill timestamps separate from collection sessions.
    func intervalBefore(_ reading: DirectWatchReading, in readings: [DirectWatchReading]) -> TimeInterval? {
        guard reading.collectionSessionID == id, let collectedAt = reading.collectedAt else { return nil }
        let previous = readings.lazy.filter { $0.collectionSessionID == id && $0.id != reading.id }
            .compactMap(\.collectedAt).filter { $0 < collectedAt }.max()
        guard previous != nil || firstReadingID == nil || firstReadingID == reading.id else { return nil }
        return max(0, collectedAt.timeIntervalSince(previous ?? startedAt))
    }

    static func update(_ sessions: inout [Self], collecting: Bool, connection: DirectWatchConnectionIdentity?,
                       paused: Bool, now: Date) {
        if let index = sessions.indices.last, sessions[index].endedAt == nil {
            if collecting && sessions[index].connection == connection { return }
            sessions[index].endedAt = now
            sessions[index].endedByPause = paused
        }
        if collecting, let connection {
            let isResume = sessions.last.map { $0.connection == connection && $0.endedByPause } ?? false
            sessions.append(Self(id: UUID(), connection: connection, startedAt: now, isResume: isResume))
        }
    }
}

struct DirectWatchReading: Codable, Equatable, Identifiable {
    let transmitterID: String
    let sensorStartCounter: UInt32
    let sensorStartDate: Date
    let transmitterSeconds: UInt32
    let measuredAt: Date
    let mgDl: Double
    let state: UInt8
    var family: DirectWatchTransmitterFamily? = nil
    /// When the Watch obtained this value from the transmitter, independent of phone sync.
    var collectedAt: Date? = nil
    // Older readings stay ungrouped. Backfilled values belong to the session that collected them.
    var collectionSessionID: UUID? = nil
    /// Ownership is recorded per upload service so the phone can continue other destinations.
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil
    /// Tim 2026-12-14: use the G6 transmitter's own trend arrow
    /// - G6 only: the transmitter's trend in mg/dL per minute, nil when unknown and for G7 and older Watch builds
    var trendRate: Double? = nil

    var id: String { "\(family == .g7 ? "g7:" : "")\(transmitterID):\(sensorStartCounter):\(transmitterSeconds)" }
    var isUsable: Bool { (state == 6 || state == 7) && mgDl.isFinite && (12...400).contains(mgDl) }
    var isWatchBackfill: Bool {
        guard let collectedAt else { return false }
        return collectedAt.timeIntervalSince(measuredAt) >= ConstantsDirectWatch.minimumWatchBackfillAge
    }

    /// Accept only this transmitter's active sensor, plausible native values and nonfuture samples.
    /// The phone repeats this validation before importing or acknowledging a Watch batch.
    func belongs(to configuration: DirectWatchConfiguration, now: Date = Date()) -> Bool {
        transmitterID == configuration.transmitterID && (family ?? .g6) == configuration.transmitterFamily && isUsable
            && abs(sensorStartDate.timeIntervalSince(configuration.sensorStartDate)) <= 120
            && measuredAt >= sensorStartDate && measuredAt <= now.addingTimeInterval(60)
            && transmitterSeconds >= sensorStartCounter && sensorStartCounter > 0
    }
}

/// Configuration sent over the existing setup channel. Credentials are carried separately
/// and written to the Watch Keychain; neither is stored in the collector's reading archive.
struct DirectWatchNightscoutConfiguration: Codable, Equatable, Sendable {
    static let version = 1
    let version: Int
    let revision: Double
    let enabled: Bool
    let destination: String?
    let schedule: String?
    let enabledSince: Date

    func scheduleIsOn(at date: Date, calendar: Calendar = .current) -> Bool {
        DirectWatchUploadSchedule.isOn(schedule, at: date, calendar: calendar)
    }

    static func normalizedDestination(_ value: String?, port: Int? = nil) -> String? {
        guard let value, var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.query = nil
        parts.fragment = nil
        if let port, port > 0 { parts.port = port }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }
}

struct DirectWatchNightscoutCredentials: Codable, Equatable, Sendable {
    let secretHash: String?
    let token: String?
}

struct DirectWatchDexcomShareConfiguration: Codable, Equatable, Sendable {
    static let version = 1
    let version: Int
    let revision: Double
    let enabled: Bool
    let baseURL: String?
    let username: String?
    let serialNumber: String?
    let schedule: String?
    let enabledSince: Date

    func scheduleIsOn(at date: Date, calendar: Calendar = .current) -> Bool {
        DirectWatchUploadSchedule.isOn(schedule, at: date, calendar: calendar)
    }
}

enum DirectWatchUploadSchedule {
    static func isOn(_ schedule: String?, at date: Date, calendar: Calendar = .current) -> Bool {
        guard let schedule else { return true }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return isOn(schedule, minute: (components.hour ?? 0) * 60 + (components.minute ?? 0))
    }

    // The first interval starts at midnight. Each saved transition flips the state.
    static func isOn(_ schedule: String, minute: Int) -> Bool {
        schedule.split(separator: "-").prefix { (Int($0) ?? 0) <= minute }.count.isMultiple(of: 2)
    }
}

struct DirectWatchDexcomShareCredentials: Codable, Equatable, Sendable {
    let username: String
    let password: String
}

enum DirectWatchUploadService: String, Codable, CaseIterable {
    case nightscout
    case dexcomShare
}

struct DirectWatchUploadOwnership {
    var nightscout = false
    var dexcomShare = false
}

enum DirectWatchUploadRouting {
    static func shouldOwnReading(enabled: Bool, configurationReady: Bool, queueHasCapacity: Bool,
                                 collectedAt: Date, enabledSince: Date) -> Bool {
        enabled && configurationReady && queueHasCapacity && collectedAt >= enabledSince
    }

    static func shouldUploadFromPhone(service: DirectWatchUploadService, watchNightscoutOwned: Bool,
                                      watchDexcomShareOwned: Bool) -> Bool {
        switch service {
        case .nightscout: return !watchNightscoutOwned
        case .dexcomShare: return !watchDexcomShareOwned
        }
    }
}

enum DirectWatchUploadSettings {
    static let enabledKey = "directWatch.cloudUploadEnabled"
    static let enabledSinceKey = "directWatch.cloudUploadEnabledSince"
    static let changed = Notification.Name("DirectWatchCloudUploadSettingsChanged")
    static let statusKey = "directWatchUploadStatus"

    // Keep the established Nightscout transport keys so an installed Watch can accept a
    // configuration update from this iPhone without coupling glucose delivery to uploads.
    static let nightscoutConfigurationKey = "directWatch.nightscoutConfiguration"
    static let nightscoutCredentialsKey = "directWatch.nightscoutCredentials"
    static let nightscoutEnabledSinceKey = "directWatch.nightscoutEnabledSince"
    static let dexcomShareConfigurationKey = "directWatch.dexcomShareConfiguration"
    static let dexcomShareCredentialsKey = "directWatch.dexcomShareCredentials"
    static let dexcomShareEnabledSinceKey = "directWatch.dexcomShareEnabledSince"
    static let blockPhoneSyncKey = "directWatch.blockPhoneImport"
}

struct DirectWatchUploadServiceStatus: Equatable {
    let service: DirectWatchUploadService
    let isReady: Bool
    let pending: Int
    let hasError: Bool
    let lastUpload: Date?

    var payload: [String: Any] {
        var result: [String: Any] = ["enabled": isReady, "pending": pending, "hasError": hasError]
        if let lastUpload { result["lastUpload"] = lastUpload.timeIntervalSince1970 }
        return [service.rawValue: result]
    }
}

enum DirectWatchUploadRetry {
    static let maximumDelay: TimeInterval = 60 * 60
    static let scheduleCheckInterval: TimeInterval = 5 * 60

    static func delay(afterFailures failures: Int) -> TimeInterval {
        min(maximumDelay, pow(2, Double(min(failures, 11))) * 15)
    }
}

enum DirectWatchServiceReadingStatus: Equatable {
    case disabled, notTracked, pending, uploaded, error
}

// MARK: - Phone settings and validated collector telemetry

/// Only the configured binding owns these settings. This never alters glucose provenance in Core Data.
enum DirectWatchSettings {
    static let changed = Notification.Name("DirectWatchConfigurationChanged")
    static let statusChanged = Notification.Name("DirectWatchStatusChanged")
    static let requestLogs = Notification.Name("DirectWatchRequestLogs")
    static let logsChanged = Notification.Name("DirectWatchLogsChanged")
    static let logRequestIDKey = "directWatchLogRequestID"
    static let logDataKey = "directWatchLogData"
    static let logsRequestedDateKey = "directWatch.logsRequestedDate"
    static let logsReceivedDateKey = "directWatch.logsReceivedDate"
    static let logsFailedKey = "directWatch.logsFailed"
    static let collectionControlKey = "directWatch.collectionControl"
    static let collectionControlClockKey = "directWatch.collectionControlClock"
    static let configurationKey = "directWatch.configuration.v1"
    static let pausedKey = "directWatch.pausedPhoneTransmitter"
    static let revisionKey = "directWatch.configurationRevision"
    static let lastConnectedDateKey = "directWatch.lastConnectedDate"
    static let lastCollectedDateKey = "directWatch.lastCollectedDate"
    static let lastContactDateKey = "directWatch.lastContactDate"
    static let lastStatusKey = "directWatch.lastStatus"
    static let lastStatusDateKey = "directWatch.lastStatusDate"
    static let unavailableReasonKey = "directWatch.unavailableReason"
    /// The Watch's latest DirectWatchAlarmStatus (Split mode), as encoded data.
    static let alarmStatusKey = "directWatch.splitAlarmStatus"
    /// The Watch's latest DirectWatchSplitAlarmRaised, as encoded data, for the settings status.
    static let lastRaisedAlarmKey = "directWatch.splitAlarmLastRaised"
    /// The last Test on Watch and its outcome, as encoded SplitWatchLastTest.
    static let lastWatchTestKey = "directWatch.splitAlarmLastTest"
    /// Posted on the main queue when a Watch test report arrives.
    static let watchTestReportReceived = Notification.Name("DirectWatchSplitTestReportReceived")

    static var readingImportBlocked: Bool { UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey) }
    static func blockReadingImport(_ blocked: Bool) {
        guard !blocked || configuration.map({ watchCollectionIsActive(for: $0.transmitterID) }) == true else { return }
        UserDefaults.standard.set(blocked, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        advanceRevision()
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static var collectionControl: DirectWatchCollectionControl? {
        UserDefaults.standard.data(forKey: collectionControlKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchCollectionControl.self, from: $0) }
    }

    static var watchIsPaused: Bool {
        guard let configuration, let control = collectionControl,
              control.connection == configuration.connectionIdentity else { return false }
        return control.isPaused
    }

    static func watchCollectionIsActive(for transmitterID: String,
                                        family: DirectWatchTransmitterFamily? = nil) -> Bool {
        guard let configuration, configuration.transmitterID == transmitterID else { return false }
        if let family, configuration.transmitterFamily != family { return false }
        return !watchIsPaused && UserDefaults.standard.string(forKey: unavailableReasonKey) == nil
    }

    static func pauseWatch(_ paused: Bool) {
        guard let configuration else { return }
        let control = DirectWatchCollectionControl(connection: configuration.connectionIdentity, isPaused: paused,
                                                    previousRevision: UserDefaults.standard.double(forKey: collectionControlClockKey))
        _ = receiveCollectionControl(control)
    }

    @discardableResult static func receiveCollectionControl(_ control: DirectWatchCollectionControl) -> Bool {
        guard let configuration, control.supersedes(collectionControl, for: configuration.connectionIdentity),
              let data = try? JSONEncoder().encode(control) else { return false }
        UserDefaults.standard.set(data, forKey: collectionControlKey)
        UserDefaults.standard.set(max(control.revision, UserDefaults.standard.double(forKey: collectionControlClockKey)), forKey: collectionControlClockKey)
        if control.isPaused { clearTestingOverrides() }
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
        return true
    }

    /// Test-only phone overrides must never outlive the Watch collection they control.
    @discardableResult private static func clearTestingOverrides() -> Bool {
        let defaults = UserDefaults.standard
        let hadPhonePause = defaults.string(forKey: pausedKey) != nil
        let hadBlockedSync = defaults.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        guard hadPhonePause || hadBlockedSync else { return false }
        defaults.removeObject(forKey: pausedKey)
        defaults.set(false, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        advanceRevision()
        return true
    }

    static func resetTestingOverridesIfCollectionUnavailable() {
        if let configuration, watchCollectionIsActive(for: configuration.transmitterID) { return }
        guard clearTestingOverrides() else { return }
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    /// Connection events carry the current control identity. Old queued events cannot reset a
    /// resume counter for a later pause/resume choice or for another Bluetooth slot.
    static func recordConnection(_ event: DirectWatchConnectionEvent, now: Date = .now) {
        guard let configuration, event.matches(configuration, control: collectionControl, now: now) else { return }
        let previous = UserDefaults.standard.object(forKey: lastConnectedDateKey) as? Date ?? .distantPast
        guard event.connectedAt > previous else { return }
        UserDefaults.standard.set(event.connectedAt, forKey: lastConnectedDateKey)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static func advanceRevision(now: Date = .now, in defaults: UserDefaults = .standard) {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        defaults.set(max(now.timeIntervalSince1970, defaults.double(forKey: revisionKey) + 1), forKey: revisionKey)
    }

    /// Communication can be fresh while glucose is stale. Only acknowledged reading batches
    /// supply latestReadingAt. A heartbeat updates contact time without making readings green.
    static func recordContact(latestReadingAt: Date? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        defaults.set(now, forKey: lastContactDateKey)
        if let latestReadingAt, latestReadingAt <= now.addingTimeInterval(60) {
            let previous = defaults.object(forKey: lastCollectedDateKey) as? Date ?? .distantPast
            defaults.set(max(previous, latestReadingAt), forKey: lastCollectedDateKey)
        }
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    /// Split mode: the Watch reported whether it can sound alarms. Any Watch message is contact.
    static func recordAlarmStatus(_ status: DirectWatchAlarmStatus, now: Date = .now, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(status), forKey: alarmStatusKey)
        recordContact(now: now, in: defaults)
    }

    static func alarmStatus(in defaults: UserDefaults = .standard) -> DirectWatchAlarmStatus? {
        defaults.data(forKey: alarmStatusKey).flatMap { try? JSONDecoder().decode(DirectWatchAlarmStatus.self, from: $0) }
    }

    static func recordRaisedAlarm(_ raised: DirectWatchSplitAlarmRaised, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(raised), forKey: lastRaisedAlarmKey)
    }

    static func lastRaisedAlarm(in defaults: UserDefaults = .standard) -> DirectWatchSplitAlarmRaised? {
        defaults.data(forKey: lastRaisedAlarmKey).flatMap { try? JSONDecoder().decode(DirectWatchSplitAlarmRaised.self, from: $0) }
    }

    static func recordWatchTest(_ test: SplitWatchLastTest, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(test), forKey: lastWatchTestKey)
    }

    static func lastWatchTest(in defaults: UserDefaults = .standard) -> SplitWatchLastTest? {
        defaults.data(forKey: lastWatchTestKey).flatMap { try? JSONDecoder().decode(SplitWatchLastTest.self, from: $0) }
    }

    /// Attaches a Watch report to the last test when the IDs match. Returns the updated test.
    @discardableResult
    static func recordWatchTestReport(_ report: DirectWatchSplitTestReport, in defaults: UserDefaults = .standard) -> SplitWatchLastTest? {
        guard var test = lastWatchTest(in: defaults), test.alarmID == report.alarmID else { return nil }
        test.report = report
        recordWatchTest(test, in: defaults)
        return test
    }

    /// The phone's view of whether the Watch can sound Split alarms, from what the Watch last
    /// reported (live or queued). sessionReady: a paired Watch with xDrip installed.
    static func splitWatchCapability(sessionReady: Bool, now: Date = .now, in defaults: UserDefaults = .standard) -> SplitWatchAlarmPolicy.WatchCapability {
        SplitWatchAlarmPolicy.watchCapability(
            configured: sessionReady && configuration != nil,
            lastReading: defaults.object(forKey: lastCollectedDateKey) as? Date,
            lastContact: defaults.object(forKey: lastContactDateKey) as? Date,
            status: alarmStatus(in: defaults), now: now)
    }

    static var configuration: DirectWatchConfiguration? {
        DirectWatchCompatibility.migrateSettings()
        return UserDefaults.standard.data(forKey: configurationKey).flatMap { try? JSONDecoder().decode(DirectWatchConfiguration.self, from: $0) }
    }

    /// One setup owns telemetry at a time. Reusing another slot/transmitter's reading age would
    /// make a newly added connection appear healthy before it has collected anything.
    static func clearTelemetry(in defaults: UserDefaults = .standard) {
        for key in [lastConnectedDateKey, lastCollectedDateKey, lastContactDateKey,
                    lastStatusKey, lastStatusDateKey, unavailableReasonKey, alarmStatusKey, lastRaisedAlarmKey] {
            defaults.removeObject(forKey: key)
        }
    }

    static func save(_ configuration: DirectWatchConfiguration?) {
        DirectWatchCompatibility.migrateSettings()
        let previous = self.configuration
        let bindingChanged = previous?.connectionIdentity != configuration?.connectionIdentity
        let sensorChanged = previous?.sensorStartDate != configuration?.sensorStartDate
        UserDefaults.standard.set(configuration.flatMap { try? JSONEncoder().encode($0) }, forKey: configurationKey)
        advanceRevision()
        if bindingChanged || sensorChanged { clearTelemetry() }
        if configuration == nil {
            _ = clearTestingOverrides()
        } else if bindingChanged {
            // Keep the independent control clock monotonic, but start the new binding enabled.
            // A queued pause from the previous binding must never pause this one.
            _ = clearTestingOverrides()
            pauseWatch(false)
        }
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    /// Home and peripheral status use exactly the banner's state ordering and age thresholds.
    static func readingStatus(at date: Date = .now) -> DirectWatchReadingStatus {
        guard let configuration else { return .off }
        let collected = (UserDefaults.standard.object(forKey: lastCollectedDateKey) as? Date)
            .flatMap { $0 >= configuration.sensorStartDate ? $0 : nil }
        return DirectWatchReadingStatus(isConfigured: true,
                                       isSuspended: UserDefaults.standard.string(forKey: unavailableReasonKey) != nil,
                                       latestReadingAt: collected, now: date, isPaused: watchIsPaused,
                                       resumedAt: collectionControl?.resumedAt(for: configuration.connectionIdentity),
                                       lastConnectedAt: UserDefaults.standard.object(forKey: lastConnectedDateKey) as? Date)
    }

    static func phoneIsPaused(_ transmitterID: String) -> Bool {
        configuration?.transmitterID == transmitterID && UserDefaults.standard.string(forKey: pausedKey) == transmitterID
    }

    static func pausePhone(_ paused: Bool, transmitterID: String) {
        DirectWatchCompatibility.migrateSettings()
        guard !paused || watchCollectionIsActive(for: transmitterID) else { return }
        UserDefaults.standard.set(paused ? transmitterID : nil, forKey: pausedKey)
        advanceRevision()
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// Saved Watch telemetry belongs only to the matching sensor and Bluetooth family.
    static func diagnosticLines(transmitterID: String?, family: DirectWatchTransmitterFamily,
                                reachable: Bool, in defaults: UserDefaults = .standard) -> [String] {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        let configuration = defaults.data(forKey: configurationKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchConfiguration.self, from: $0) }
        guard let configuration else { return ["Direct to Watch: not configured"] }
        guard configuration.transmitterID.uppercased() == transmitterID?.uppercased(), configuration.transmitterFamily == family else {
            return ["Direct to Watch: not configured for this peripheral"]
        }
        let control = defaults.data(forKey: collectionControlKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchCollectionControl.self, from: $0) }
        let paused = control?.connection == configuration.connectionIdentity && control?.isPaused == true
        let reason = defaults.string(forKey: unavailableReasonKey)
        let formatter = ISO8601DateFormatter()
        func date(_ key: String) -> String {
            (defaults.object(forKey: key) as? Date).map { formatter.string(from: $0) } ?? "nil"
        }
        return [
            "Direct to Watch: configured",
            "Watch Bluetooth slot: \(configuration.slot) (0x\(String(format: "%02X", configuration.slot)))",
            "Watch collection paused: \(paused)",
            "Watch collection suspended: \(reason != nil)",
            "Watch suspension reason: \(reason ?? "nil")",
            "Watch reachable now: \(reachable)",
            "Watch last reported status: \(defaults.string(forKey: lastStatusKey) ?? "nil")",
            "Watch status received: \(date(lastStatusDateKey))",
            "Watch last contact: \(date(lastContactDateKey))",
            "Watch last connected: \(date(lastConnectedDateKey))",
            "Watch last reading: \(date(lastCollectedDateKey))",
            "iPhone BLE collection paused for Watch testing: \(defaults.string(forKey: pausedKey) == configuration.transmitterID)",
            "Watch logs requested: \(date(logsRequestedDateKey))",
            "Watch logs received: \(date(logsReceivedDateKey))",
            "Watch log request failed: \(defaults.bool(forKey: logsFailedKey))"
        ]
    }

    static var receivedLogURL: URL {
        DirectWatchCompatibility.logURL(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    /// Requesting another export must not erase the last successful receipt or its file.
    static func recordLogRequest(queued: Bool, requestID: String? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        defaults.set(queued ? now : nil, forKey: logsRequestedDateKey)
        defaults.set(!queued, forKey: logsFailedKey)
        var receipt: [String: Any] = [logsFailedKey: !queued]
        receipt[logRequestIDKey] = requestID
        NotificationCenter.default.post(name: logsChanged, object: nil, userInfo: receipt)
    }

    /// Call only after the incoming file has been saved. Transfer submission is not receipt.
    static func recordLogsReceived(requestID: String? = nil, data: Data? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        defaults.set(now, forKey: logsReceivedDateKey)
        defaults.removeObject(forKey: logsRequestedDateKey)
        defaults.set(false, forKey: logsFailedKey)
        var receipt: [String: Any] = [:]
        receipt[logRequestIDKey] = requestID
        receipt[logDataKey] = data
        NotificationCenter.default.post(name: logsChanged, object: nil, userInfo: receipt)
    }
}



// MARK: - Shared status presentation

/// Reading freshness is shared by both status banners. Communication alone cannot reset it.
enum DirectWatchReadingStatus: Equatable {
    case off, paused, suspended, connecting, waiting, current, delayed, overdue

    init(isConfigured: Bool, isSuspended: Bool, latestReadingAt: Date?, now: Date, isPaused: Bool = false,
         resumedAt: Date? = nil, lastConnectedAt: Date? = nil) {
        if !isConfigured { self = .off }
        else if isPaused { self = .paused }
        else if isSuspended { self = .suspended }
        else if let resumedAt, lastConnectedAt.map({ $0 < resumedAt }) ?? true { self = .connecting }
        else if let latestReadingAt {
            self = Self(age: now.timeIntervalSince(latestReadingAt))
        } else { self = .waiting }
    }

    /// Also used for elapsed connection/session intervals, without manufacturing a reading date.
    init(age: TimeInterval) {
        if age > ConstantsDirectWatch.readingOverdueAfter { self = .overdue }
        else if age > ConstantsDirectWatch.readingDelayedAfter { self = .delayed }
        else { self = .current }
    }

    var title: String {
        switch self {
        case .connecting: TextsDirectWatch.connecting
        case .paused: TextsDirectWatch.pausedShort
        case .off: TextsDirectWatch.noConnection
        case .suspended: TextsDirectWatch.suspended
        case .waiting: TextsDirectWatch.waiting
        case .current: TextsDirectWatch.collecting
        case .delayed: TextsDirectWatch.delayed
        case .overdue: TextsDirectWatch.overdue
        }
    }
}
