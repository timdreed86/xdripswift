//
//  SplitWatchAlarmCoordinator.swift
//  xdrip
//
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import OSLog
import UserNotifications

/// Phone side of the "Split" Watch notifications setting.
///
/// AlertManager still evaluates every alarm (thresholds, schedules, snooze). The Watch evaluates the
/// same thresholds on its own readings and sounds glucose alarms itself, even while its app is
/// asleep. For an immediate glucose alarm this coordinator decides whether the phone waits:
/// - the Watch cannot alarm (not collecting within 10 minutes, notifications not allowed on the
///   Watch, Split not yet confirmed by the Watch, Direct to Watch off): the phone sounds now;
/// - otherwise the phone waits, and sounds the alarm itself at the escalation deadline unless a
///   Watch response (opened, dismissed, snoozed) for that alarm kind arrives first.
///
/// Two backstops enforce the deadline: an in-app timer (full alarm with Override Mute) and a
/// pending iOS notification scheduled when the wait starts, which fires even if iOS suspends or
/// terminates the app in the meantime. A Watch "raised" report never ends the wait.
final class SplitWatchAlarmCoordinator {
    typealias GlucoseAlert = DirectWatchAlertPolicy.GlucoseAlert

    struct WatchLink {
        /// WCSession reachability now: only used for the optional live copy of the alarm.
        let reachableNow: Bool
        let capability: SplitWatchAlarmPolicy.WatchCapability
        /// The kinds the Watch build raises in Split mode (from its alarm status). The phone never
        /// waits for a kind the Watch does not raise.
        var splitAlerts: Set<GlucoseAlert> = GlucoseAlert.thresholdAlerts
        static let disconnected = WatchLink(reachableNow: false, capability: .notConfigured)
    }

    /// Sends an alarm live. Real alarms do not depend on it; tests report its result.
    var send: ((DirectWatchSplitAlarm, @escaping (SplitWatchTestResult) -> Void) -> Void)?
    /// Queues a test with transferUserInfo, delivered when watchOS next wakes the Watch app.
    /// Returns nil when queued, or the reason it could not be queued. Only tests use it.
    var queueTest: ((DirectWatchSplitAlarm) -> String?)?
    var watchLink: () -> WatchLink = { .disconnected }

    /// One unanswered alarm per kind. Repeats keep the first deadline.
    private struct Episode {
        let start: Date
        let readingAt: Date?
        var firePhone: () -> Void
        var timer: DispatchWorkItem?
        /// Missed Reading only: at its due time, check that the Watch can still alarm.
        var dueCheck: DispatchWorkItem? = nil
    }

    /// The latest Watch response per kind, kept so a response that reaches the phone before the
    /// phone's own copy of the same reading still answers that alarm.
    private struct Response {
        let at: Date
        let readingAt: Date?
    }

    private var episodes: [GlucoseAlert: Episode] = [:]
    private var watchResponses: [GlucoseAlert: Response] = [:]
    private let lock = NSLock()
    private let notificationCenter: AlertNotificationScheduling
    private let now: () -> Date
    private let defaults: UserDefaults
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryAlertManager)

    init(notificationCenter: AlertNotificationScheduling = UNUserNotificationCenter.current(),
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.notificationCenter = notificationCenter
        self.defaults = defaults
        self.now = now
    }

    static func backstopIdentifier(for alert: GlucoseAlert) -> String { "splitWatchAlarm.backstop.\(alert.rawValue)" }

    private var escalationDelay: TimeInterval { TimeInterval(defaults.splitWatchAlarmEscalationMinutes * 60) }

    /// Decides who sounds an immediate glucose alarm.
    /// - parameter readingAt: the reading that raised the alarm, to match Watch responses to it.
    /// - returns: false when the phone must sound it now, as in Traditional mode. true when the
    ///   phone waits for the Watch; firePhone is then called later if nobody answers.
    func offerToWatch(alert: GlucoseAlert, readingAt: Date?, title: String, body: String,
                      backstopContent: UNNotificationContent, firePhone: @escaping () -> Void) -> Bool {
        let date = now()
        let link = watchLink()
        let mode = defaults.watchAlarmMode
        // Missed Reading is planned, not immediate: offerMissedReadingToWatch.
        let routable = alert != .missedReading && link.splitAlerts.contains(alert)
        guard SplitWatchAlarmPolicy.owner(mode: mode, alertIsRoutable: routable, capability: link.capability) == .watch else {
            // The phone sounds this alarm itself. Any earlier wait for it is replaced.
            end(alert, fire: false)
            trace("split watch alarm: %{public}@ sounds on the phone now (mode=%{public}@, watch=%{public}@)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, mode.rawValue.description, String(describing: link.capability))
            return false
        }

        let delay = escalationDelay
        lock.lock()
        if let episode = episodes[alert],
           SplitWatchAlarmPolicy.escalationStep(acknowledged: false, episodeStart: episode.start, delay: delay, now: date) == .firePhone {
            // Still unanswered at its deadline, for example after iOS suspended the timer.
            lock.unlock()
            end(alert, fire: false)
            trace("split watch alarm: %{public}@ unanswered past its deadline, phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return false
        }
        let isNewEpisode = episodes[alert] == nil
        if isNewEpisode, let response = watchResponses[alert],
           SplitWatchAlarmPolicy.responseAnswers(alert, respondedAt: response.at, responseReadingAt: response.readingAt,
                                                 episodeStart: date, episodeReadingAt: readingAt) {
            lock.unlock()
            trace("split watch alarm: %{public}@ already answered on the Watch for this reading, phone stays quiet", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return true
        }
        var timer: DispatchWorkItem?
        if isNewEpisode {
            let item = DispatchWorkItem { [weak self] in self?.escalateIfStillOpen(alert, start: date) }
            timer = item
            episodes[alert] = Episode(start: date, readingAt: readingAt, firePhone: firePhone, timer: item)
        } else {
            episodes[alert]?.firePhone = firePhone
        }
        let start = episodes[alert]?.start ?? date
        lock.unlock()

        if isNewEpisode, let timer {
            // The OS backstop first, so no later failure in this app can leave both devices silent.
            scheduleBackstop(alert, content: backstopContent,
                             after: start.addingTimeInterval(delay + SplitWatchAlarmPolicy.backstopGrace).timeIntervalSince(date))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timer)
            trace("split watch alarm: %{public}@ left to the Watch, phone sounds in %{public}@ minutes unless answered", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, defaults.splitWatchAlarmEscalationMinutes.description)
        }

        // Optimisation only: a reachable Watch also gets a live copy, in case its own reading is
        // late or missing. It posts each kind once per reading. The wait above does not depend on it.
        if link.reachableNow, let send {
            let alarm = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: title, body: body, raisedAt: date, readingAt: readingAt)
            send(alarm) { [log = self.log] result in
                trace("split watch alarm: live copy of %{public}@: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, String(describing: result))
            }
        }
        return true
    }

    /// Decides who sounds a planned Missed Reading, due at dueAt (the phone's last reading plus the
    /// alarm's minutes). See SplitWatchAlarmPolicy.missedReadingPlan.
    /// - returns: false when the phone must schedule its own Missed Reading now, exactly as in
    ///   Traditional mode. true when the Watch raises it from its own readings: the phone then waits
    ///   behind an OS backstop at dueAt + escalation, re-checks the Watch at dueAt, and calls firePhone
    ///   if nobody answered by the escalation time or as soon as the Watch can no longer alarm (also
    ///   before dueAt). firePhone must then sound at max(dueAt, now). A new plan (a new reading, a
    ///   snooze, a settings change) replaces the previous one.
    func offerMissedReadingToWatch(dueAt: Date, readingAt: Date?, backstopContent: UNNotificationContent,
                                   firePhone: @escaping () -> Void) -> Bool {
        let alert = GlucoseAlert.missedReading
        let date = now()
        let link = watchLink()
        let mode = defaults.watchAlarmMode
        let delay = escalationDelay
        end(alert, fire: false)
        guard case .watchFirst(let escalateAt) = SplitWatchAlarmPolicy.missedReadingPlan(
            mode: mode, watchRaisesMissedReading: link.splitAlerts.contains(alert), capability: link.capability,
            dueAt: dueAt, delay: delay, now: date) else {
            trace("split watch alarm: missedReading scheduled on the phone as usual (mode=%{public}@, watch=%{public}@, raises missed reading=%{public}@)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, mode.rawValue.description, String(describing: link.capability), link.splitAlerts.contains(alert).description)
            return false
        }
        let timer = DispatchWorkItem { [weak self] in self?.escalateIfStillOpen(alert, start: dueAt) }
        let dueCheck = DispatchWorkItem { [weak self] in self?.escalateIfWatchCannotAlarm() }
        lock.lock()
        episodes[alert] = Episode(start: dueAt, readingAt: readingAt, firePhone: firePhone, timer: timer, dueCheck: dueCheck)
        lock.unlock()
        // The OS backstop first, so no later failure in this app can leave both devices silent.
        scheduleBackstop(alert, content: backstopContent,
                         after: escalateAt.addingTimeInterval(SplitWatchAlarmPolicy.backstopGrace).timeIntervalSince(date))
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, escalateAt.timeIntervalSince(date)), execute: timer)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, dueAt.timeIntervalSince(date)), execute: dueCheck)
        trace("split watch alarm: missedReading due in %{public}@ minutes left to the Watch, phone sounds %{public}@ minutes after that unless answered", log: log, category: ConstantsLog.categoryAlertManager, type: .info, Int(dueAt.timeIntervalSince(date) / 60).description, defaults.splitWatchAlarmEscalationMinutes.description)
        return true
    }

    /// Whether the phone is waiting for the Watch on this kind (nobody answered, not yet escalated).
    func isWaiting(_ alert: GlucoseAlert) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return episodes[alert] != nil
    }

    /// A new reading (or Missed Reading switched off or rescheduled) ends a planned Missed Reading:
    /// the phone stops waiting for it, without sounding.
    func cancelMissedReading() {
        end(.missedReading, fire: false)
    }

    /// Settings > Alarm Types "Test on Watch", with no episode, backstop or escalation. Live when
    /// the Watch app is reachable now; otherwise, or when the live send does not reach the Watch,
    /// queued with transferUserInfo so the Watch posts it itself when its app next wakes (as for
    /// real Split alarms). The Watch posts each test once. The completion runs once on the main
    /// queue. The test is recorded so its Watch report can be shown later.
    func sendTest(title: String, body: String, alertTypeName: String = "", completion: @escaping (SplitWatchTestResult) -> Void) {
        let alarm = DirectWatchSplitAlarm.test(title: title, body: body, at: now())
        let replyLock = NSLock()
        var answered = false
        let finish: (SplitWatchTestResult) -> Void = { [log = self.log, defaults = self.defaults] result in
            replyLock.lock()
            let first = !answered
            answered = true
            replyLock.unlock()
            guard first else { return }
            if case .queued = result {
                // Keep a report that already arrived (a live copy the Watch showed after the live timeout).
                var test = DirectWatchSettings.lastWatchTest(in: defaults).flatMap { $0.alarmID == alarm.id ? $0 : nil }
                    ?? SplitWatchLastTest(alarmID: alarm.id, alertTypeName: alertTypeName, sentAt: alarm.raisedAt, queued: true)
                test.queued = true
                DirectWatchSettings.recordWatchTest(test, in: defaults)
            }
            trace("split watch alarm: test %{public}@ result %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alarm.id, String(describing: result))
            DispatchQueue.main.async { completion(result) }
        }
        // Recorded before sending, so a report that arrives before the result still matches.
        DirectWatchSettings.recordWatchTest(SplitWatchLastTest(alarmID: alarm.id, alertTypeName: alertTypeName,
                                                               sentAt: alarm.raisedAt, queued: false), in: defaults)
        let queue: (SplitWatchTestResult) -> Void = { [weak self] liveResult in
            guard let self, let queueTest = self.queueTest else { return finish(liveResult) }
            if let reason = queueTest(alarm) {
                trace("split watch alarm: test could not be queued: %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, reason)
                return finish(liveResult)
            }
            trace("split watch alarm: test queued for the Watch (live: %{public}@)", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, String(describing: liveResult))
            finish(.queued(title: title))
        }
        let route = SplitWatchTestRoute.route(reachableNow: watchLink().reachableNow && send != nil)
        guard route == .live, let send else {
            return queue(.notReachable(reason: send == nil ? "no Watch connection on this iPhone" : "WCSession isReachable=false"))
        }
        let liveLock = NSLock()
        var liveAnswered = false
        let liveFinish: (SplitWatchTestResult) -> Void = { result in
            liveLock.lock()
            let first = !liveAnswered
            liveAnswered = true
            liveLock.unlock()
            guard first else { return }
            if result.fallsBackToQueue { queue(result) } else { finish(result) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SplitWatchAlarmPolicy.liveTestReplyTimeout) { liveFinish(.noReply) }
        trace("split watch alarm: sending test %{public}@ to the Watch live", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alarm.id)
        send(alarm, liveFinish)
    }

    /// The user responded (opened, dismissed or snoozed). respondedAt and readingAt come from a
    /// Watch response; nil respondedAt is a response on the phone, which always answers.
    /// - returns: true when it ended an alarm the phone was waiting on.
    @discardableResult
    func userResponded(_ alert: GlucoseAlert, respondedAt: Date? = nil, readingAt: Date? = nil) -> Bool {
        lock.lock()
        if let respondedAt, respondedAt >= (watchResponses[alert]?.at ?? .distantPast) {
            watchResponses[alert] = Response(at: respondedAt, readingAt: readingAt)
        }
        guard let episode = episodes[alert] else {
            lock.unlock()
            return false
        }
        let answers = respondedAt.map {
            SplitWatchAlarmPolicy.responseAnswers(alert, respondedAt: $0, responseReadingAt: readingAt,
                                                  episodeStart: episode.start, episodeReadingAt: episode.readingAt)
        } ?? true
        lock.unlock()
        guard answers else {
            trace("split watch alarm: an older Watch response does not answer the current %{public}@ alarm", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return false
        }
        end(alert, fire: false)
        return true
    }

    /// Snooze All, or any change that makes pending Watch alarms obsolete.
    func cancelAll() {
        GlucoseAlert.allCases.forEach { end($0, fire: false) }
    }

    /// The Watch can no longer alarm (for example it reported that it is on its charger, or its
    /// status went stale): every alarm still waiting for it sounds on the phone now.
    func escalateIfWatchCannotAlarm() {
        let capability = watchLink().capability
        guard capability != .able else { return }
        lock.lock()
        let waiting = Array(episodes.keys)
        lock.unlock()
        waiting.forEach {
            trace("split watch alarm: %{public}@ was waiting for the Watch, which can no longer alarm (%{public}@), phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, $0.rawValue, String(describing: capability))
            end($0, fire: true)
        }
    }

    /// Run on every alarm check: a suspended app may have missed its in-app timer.
    func escalateOverdue() {
        escalateIfWatchCannotAlarm()
        let date = now()
        let delay = escalationDelay
        lock.lock()
        let overdue = episodes.filter { _, episode in
            SplitWatchAlarmPolicy.escalationStep(acknowledged: false, episodeStart: episode.start, delay: delay, now: date) == .firePhone
        }.map(\.key)
        lock.unlock()
        overdue.forEach {
            trace("split watch alarm: %{public}@ unanswered past its deadline, phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, $0.rawValue)
            end($0, fire: true)
        }
    }

    private func escalateIfStillOpen(_ alert: GlucoseAlert, start: Date) {
        lock.lock()
        let open = episodes[alert]?.start == start
        lock.unlock()
        guard open else { return }
        trace("split watch alarm: no response to %{public}@ within %{public}@ minutes, phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, defaults.splitWatchAlarmEscalationMinutes.description)
        end(alert, fire: true)
    }

    /// Removes the episode, its timer and its OS backstop. With fire, the phone sounds the alarm.
    private func end(_ alert: GlucoseAlert, fire: Bool) {
        lock.lock()
        let episode = episodes.removeValue(forKey: alert)
        lock.unlock()
        guard let episode else { return }
        episode.timer?.cancel()
        episode.dueCheck?.cancel()
        let identifier = Self.backstopIdentifier(for: alert)
        notificationCenter.removePendingNotificationRequests(withIdentifiers: [identifier])
        if !fire { notificationCenter.removeDeliveredNotifications(withIdentifiers: [identifier]) }
        if fire {
            if Thread.isMainThread { episode.firePhone() } else { DispatchQueue.main.async { episode.firePhone() } }
        }
    }

    private func scheduleBackstop(_ alert: GlucoseAlert, content: UNNotificationContent, after interval: TimeInterval) {
        let request = UNNotificationRequest(identifier: Self.backstopIdentifier(for: alert), content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, interval), repeats: false))
        notificationCenter.add(request) { [weak self] error in
            guard let self, let error else { return }
            // Without the OS backstop a suspended phone could stay silent: sound the phone now.
            trace("split watch alarm: backstop for %{public}@ could not be scheduled (%{public}@), phone sounds now", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, alert.rawValue, error.localizedDescription)
            DispatchQueue.main.async { self.end(alert, fire: true) }
        }
    }
}

extension AlertKind {
    /// Alarms that Split mode can hand to the Watch: the glucose thresholds, Fast Drop, Fast Rise and
    /// Missed Reading. Everything else stays on the phone.
    var splitWatchAlert: DirectWatchAlertPolicy.GlucoseAlert? {
        switch self {
        case .verylow: return .urgentLow
        case .low: return .low
        case .high: return .high
        case .veryhigh: return .urgentHigh
        case .fastdrop: return .fastDrop
        case .fastrise: return .fastRise
        case .missedreading: return .missedReading
        default: return nil
        }
    }

    init?(splitWatchAlert: DirectWatchAlertPolicy.GlucoseAlert) {
        switch splitWatchAlert {
        case .urgentLow: self = .verylow
        case .low: self = .low
        case .high: self = .high
        case .urgentHigh: self = .veryhigh
        case .fastDrop: self = .fastdrop
        case .fastRise: self = .fastrise
        case .missedReading: self = .missedreading
        }
    }
}
