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
        static let disconnected = WatchLink(reachableNow: false, capability: .notConfigured)
    }

    /// Sends an alarm live. Real alarms do not depend on it; tests report its result.
    var send: ((DirectWatchSplitAlarm, @escaping (SplitWatchTestResult) -> Void) -> Void)?
    var watchLink: () -> WatchLink = { .disconnected }

    /// One unanswered alarm per kind. Repeats keep the first deadline.
    private struct Episode {
        let start: Date
        let readingAt: Date?
        var firePhone: () -> Void
        var timer: DispatchWorkItem?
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
    func offerToWatch(alert: GlucoseAlert, readingAt: Date?, phoneSound: String? = nil, title: String, body: String,
                      backstopContent: UNNotificationContent, firePhone: @escaping () -> Void) -> Bool {
        let date = now()
        let link = watchLink()
        let mode = defaults.watchAlarmMode
        guard SplitWatchAlarmPolicy.owner(mode: mode, alertIsRoutable: true, capability: link.capability) == .watch else {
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
           SplitWatchAlarmPolicy.responseAnswers(respondedAt: response.at, responseReadingAt: response.readingAt,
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
            let alarm = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: title, body: body, raisedAt: date,
                                              readingAt: readingAt, phoneSound: phoneSound)
            send(alarm) { [log = self.log] result in
                trace("split watch alarm: live copy of %{public}@: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue, String(describing: result))
            }
        }
        return true
    }

    /// Settings > Alarm Types "Test on Watch": a live send only, with no episode, backstop or
    /// escalation. The completion runs once on the main queue with what happened.
    func sendTest(title: String, body: String, phoneSound: String? = nil, completion: @escaping (SplitWatchTestResult) -> Void) {
        var alarm = DirectWatchSplitAlarm.test(title: title, body: body, at: now())
        // The test plays the sound a real alarm of this type plays on the Watch.
        alarm.phoneSound = phoneSound
        let replyLock = NSLock()
        var answered = false
        let finish: (SplitWatchTestResult) -> Void = { [log = self.log] result in
            replyLock.lock()
            let first = !answered
            answered = true
            replyLock.unlock()
            guard first else { return }
            trace("split watch alarm: test result %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, String(describing: result))
            DispatchQueue.main.async { completion(result) }
        }
        guard let send else { return finish(.notReachable(reason: "no Watch connection on this iPhone")) }
        DispatchQueue.main.asyncAfter(deadline: .now() + SplitWatchAlarmPolicy.liveTestReplyTimeout) { finish(.noReply) }
        trace("split watch alarm: sending a test alarm to the Watch", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        send(alarm, finish)
    }

    /// The user responded (opened, dismissed or snoozed). respondedAt and readingAt come from a
    /// Watch response; nil respondedAt is a response on the phone, which always answers.
    func userResponded(_ alert: GlucoseAlert, respondedAt: Date? = nil, readingAt: Date? = nil) {
        lock.lock()
        if let respondedAt, respondedAt >= (watchResponses[alert]?.at ?? .distantPast) {
            watchResponses[alert] = Response(at: respondedAt, readingAt: readingAt)
        }
        guard let episode = episodes[alert] else {
            lock.unlock()
            return
        }
        let answers = respondedAt.map {
            SplitWatchAlarmPolicy.responseAnswers(respondedAt: $0, responseReadingAt: readingAt,
                                                  episodeStart: episode.start, episodeReadingAt: episode.readingAt)
        } ?? true
        lock.unlock()
        guard answers else {
            trace("split watch alarm: an older Watch response does not answer the current %{public}@ alarm", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alert.rawValue)
            return
        }
        end(alert, fire: false)
    }

    /// Snooze All, or any change that makes pending Watch alarms obsolete.
    func cancelAll() {
        GlucoseAlert.allCases.forEach { end($0, fire: false) }
    }

    /// Run on every alarm check: a suspended app may have missed its in-app timer.
    func escalateOverdue() {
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
