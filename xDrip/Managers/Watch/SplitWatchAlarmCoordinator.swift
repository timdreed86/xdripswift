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
/// AlertManager still evaluates every alarm (thresholds, schedules, snooze). For a glucose alarm
/// it asks this coordinator whether the Watch should sound it instead of the phone. The phone
/// stays quiet only after the Watch confirms it posted the alarm, and the phone sounds the alarm
/// itself when:
/// - the Watch is not connected or did not confirm delivery within 15 seconds (immediately),
/// - the user has not responded on either device by the escalation deadline.
///
/// Two backstops enforce the deadline: an in-app timer (full alarm with Override Mute) and a
/// pending iOS notification scheduled before the Watch is contacted, which fires even if iOS
/// suspends or terminates the app in the meantime.
final class SplitWatchAlarmCoordinator {
    typealias GlucoseAlert = DirectWatchAlertPolicy.GlucoseAlert

    struct WatchLink {
        let reachableNow: Bool
        let lastContact: Date?
        let lastReading: Date?
        static let disconnected = WatchLink(reachableNow: false, lastContact: nil, lastReading: nil)
    }

    /// Sends the alarm live. The completion must be called with true only when the Watch replied
    /// that it posted the notification.
    var send: ((DirectWatchSplitAlarm, @escaping (Bool) -> Void) -> Void)?
    var watchLink: () -> WatchLink = { .disconnected }

    /// One unacknowledged Watch alarm per kind. Repeats keep the first deadline.
    private struct Episode {
        let firstSentAt: Date
        var alarmID: String
        var firePhone: () -> Void
        var timer: DispatchWorkItem?
    }

    private var episodes: [GlucoseAlert: Episode] = [:]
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
    /// - returns: false when the phone must sound it now, as in Traditional mode. true when the
    ///   Watch was asked to sound it; firePhone is then called later if escalation is needed.
    func offerToWatch(alert: GlucoseAlert, title: String, body: String,
                      backstopContent: UNNotificationContent, firePhone: @escaping () -> Void) -> Bool {
        let date = now()
        let link = watchLink()
        let owner = SplitWatchAlarmPolicy.owner(
            mode: defaults.watchAlarmMode, alertIsRoutable: true,
            watchLive: SplitWatchAlarmPolicy.watchIsLive(reachableNow: link.reachableNow, lastContact: link.lastContact, now: date),
            watchFresh: SplitWatchAlarmPolicy.watchIsFresh(lastReading: link.lastReading, now: date))
        guard owner == .watch, let send else {
            // The phone sounds this alarm itself. Any earlier Watch episode for it is replaced.
            end(alert, fire: false)
            trace("split watch alarm: %{public}@ stays on the phone (mode=%{public}@, reachable=%{public}@)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, defaults.watchAlarmMode.rawValue.description, link.reachableNow.description)
            return false
        }

        let alarm = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: title, body: body, raisedAt: date)
        lock.lock()
        if let episode = episodes[alert],
           SplitWatchAlarmPolicy.escalationStep(delivery: .delivered, acknowledged: false, firstSentAt: episode.firstSentAt,
                                                delay: escalationDelay, now: date) == .firePhone {
            // Still unanswered at its deadline, for example after iOS suspended the timer.
            lock.unlock()
            end(alert, fire: false)
            trace("split watch alarm: %{public}@ unanswered past its deadline, phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return false
        }
        let isNewEpisode = episodes[alert] == nil
        if isNewEpisode {
            episodes[alert] = Episode(firstSentAt: date, alarmID: alarm.id, firePhone: firePhone)
        } else {
            episodes[alert]?.alarmID = alarm.id
            episodes[alert]?.firePhone = firePhone
        }
        let firstSentAt = episodes[alert]?.firstSentAt ?? date
        lock.unlock()

        // Schedule the OS backstop before contacting the Watch, so no later failure in this app
        // can leave both devices silent.
        if isNewEpisode {
            scheduleBackstop(alert, content: backstopContent,
                             after: firstSentAt.addingTimeInterval(escalationDelay + SplitWatchAlarmPolicy.backstopGrace).timeIntervalSince(date))
        }

        let replyLock = NSLock()
        var answered = false
        let finish: (Bool) -> Void = { [weak self] delivered in
            replyLock.lock()
            let first = !answered
            answered = true
            replyLock.unlock()
            guard first else { return }
            DispatchQueue.main.async { self?.deliveryResult(alert, alarmID: alarm.id, delivered: delivered) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SplitWatchAlarmPolicy.deliveryReplyTimeout) { finish(false) }
        trace("split watch alarm: sending %{public}@ to the Watch, escalation after %{public}@ minutes", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, defaults.splitWatchAlarmEscalationMinutes.description)
        send(alarm, finish)
        return true
    }

    /// Settings > Alarm Types "Test on Watch": a live send only, with no episode, backstop or
    /// escalation. The completion runs once on the main queue: true only when the Watch replied
    /// that it posted the test notification, false on failure or after deliveryReplyTimeout.
    func sendTest(title: String, body: String, completion: @escaping (Bool) -> Void) {
        let alarm = DirectWatchSplitAlarm.test(title: title, body: body, at: now())
        let replyLock = NSLock()
        var answered = false
        let finish: (Bool) -> Void = { [log = self.log] delivered in
            replyLock.lock()
            let first = !answered
            answered = true
            replyLock.unlock()
            guard first else { return }
            trace("split watch alarm: test %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, delivered ? "confirmed by the Watch" : "not confirmed by the Watch")
            DispatchQueue.main.async { completion(delivered) }
        }
        guard let send else { return finish(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + SplitWatchAlarmPolicy.deliveryReplyTimeout) { finish(false) }
        trace("split watch alarm: sending a test alarm to the Watch", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        send(alarm, finish)
    }

    /// The user responded on the Watch or the phone (opened, dismissed or snoozed): stop escalating.
    /// respondedAt is the Watch's response time; a queued response older than the current alarm
    /// cannot cancel that alarm's escalation.
    func userResponded(_ alert: GlucoseAlert, respondedAt: Date? = nil) {
        lock.lock()
        let firstSentAt = episodes[alert]?.firstSentAt
        lock.unlock()
        if let respondedAt, let firstSentAt, respondedAt < firstSentAt { return }
        end(alert, fire: false)
    }

    /// Snooze All, or any change that makes pending Watch alarms obsolete.
    func cancelAll() {
        GlucoseAlert.allCases.forEach { end($0, fire: false) }
    }

    /// Run on every alarm check: a suspended app may have missed its in-app timer.
    func escalateOverdue() {
        let date = now()
        lock.lock()
        let overdue = episodes.filter { _, episode in
            SplitWatchAlarmPolicy.escalationStep(delivery: .delivered, acknowledged: false, firstSentAt: episode.firstSentAt,
                                                 delay: escalationDelay, now: date) == .firePhone
        }.map(\.key)
        lock.unlock()
        overdue.forEach { end($0, fire: true) }
    }

    private func deliveryResult(_ alert: GlucoseAlert, alarmID: String, delivered: Bool) {
        lock.lock()
        guard var episode = episodes[alert], episode.alarmID == alarmID else {
            // Already answered, escalated or replaced by a newer send.
            lock.unlock()
            return
        }
        let step = SplitWatchAlarmPolicy.escalationStep(delivery: delivered ? .delivered : .failed, acknowledged: false,
                                                        firstSentAt: episode.firstSentAt, delay: escalationDelay, now: now())
        if case .wait(let deadline) = step {
            episode.timer?.cancel()
            let timer = DispatchWorkItem { [weak self] in self?.escalateIfStillOpen(alert, alarmID: alarmID) }
            episode.timer = timer
            episodes[alert] = episode
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSince(now())), execute: timer)
            trace("split watch alarm: Watch confirmed %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return
        }
        lock.unlock()
        trace("split watch alarm: %{public}@ %{public}@, phone sounds now", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, delivered ? "reached its deadline" : "was not confirmed by the Watch")
        end(alert, fire: step == .firePhone)
    }

    private func escalateIfStillOpen(_ alert: GlucoseAlert, alarmID: String) {
        lock.lock()
        let open = episodes[alert]?.alarmID == alarmID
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
    /// Glucose threshold alarms that Split mode can hand to the Watch. Everything else stays on the phone.
    var splitWatchAlert: DirectWatchAlertPolicy.GlucoseAlert? {
        switch self {
        case .verylow: return .urgentLow
        case .low: return .low
        case .high: return .high
        case .veryhigh: return .urgentHigh
        default: return nil
        }
    }

    init?(splitWatchAlert: DirectWatchAlertPolicy.GlucoseAlert) {
        switch splitWatchAlert {
        case .urgentLow: self = .verylow
        case .low: self = .low
        case .high: self = .high
        case .urgentHigh: self = .veryhigh
        }
    }
}
