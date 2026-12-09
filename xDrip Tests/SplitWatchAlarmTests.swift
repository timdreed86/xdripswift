//
//  SplitWatchAlarmTests.swift
//  xdripTests
//
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import UserNotifications
import XCTest
@testable import xdrip

final class SplitWatchAlarmTests: XCTestCase {
    private typealias Policy = SplitWatchAlarmPolicy
    private let now = Date(timeIntervalSince1970: 1_000_000)

    // MARK: - Phone: does the Watch alarm, or does the phone sound now?

    private func status(allowed: Bool = true, split: Bool = true) -> DirectWatchAlarmStatus {
        DirectWatchAlarmStatus(notificationsAllowed: allowed, authorization: allowed ? "authorizationStatus=authorized" : "authorizationStatus=denied",
                               splitMode: split, at: now)
    }

    func testWatchCollectingNeedsAReadingOrContactWithinTenMinutes() {
        XCTAssertTrue(Policy.watchIsCollecting(lastReading: now.addingTimeInterval(-600), lastContact: nil, now: now))
        XCTAssertFalse(Policy.watchIsCollecting(lastReading: now.addingTimeInterval(-601), lastContact: nil, now: now))
        XCTAssertTrue(Policy.watchIsCollecting(lastReading: nil, lastContact: now.addingTimeInterval(-30), now: now),
                      "a queued transfer or any message counts, not only live reachability")
        XCTAssertTrue(Policy.watchIsCollecting(lastReading: now.addingTimeInterval(-3600), lastContact: now.addingTimeInterval(-500), now: now))
        XCTAssertFalse(Policy.watchIsCollecting(lastReading: nil, lastContact: nil, now: now))
        XCTAssertFalse(Policy.watchIsCollecting(lastReading: now.addingTimeInterval(120), lastContact: nil, now: now))
    }

    func testWatchCapability() {
        let fresh = now.addingTimeInterval(-60)
        XCTAssertEqual(Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: status(), now: now), .able)
        XCTAssertEqual(Policy.watchCapability(configured: false, lastReading: fresh, lastContact: nil, status: status(), now: now), .notConfigured,
                       "Direct to Watch disabled or no Watch configuration")
        XCTAssertEqual(Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: nil, now: now), .noStatus,
                       "an older Watch build that never reported cannot be trusted to alarm")
        XCTAssertEqual(Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: status(allowed: false), now: now),
                       .notificationsOff(authorization: "authorizationStatus=denied"))
        XCTAssertEqual(Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: status(split: false), now: now),
                       .splitNotConfirmed)
        let stale = now.addingTimeInterval(-11 * 60)
        XCTAssertEqual(Policy.watchCapability(configured: true, lastReading: stale, lastContact: nil, status: status(), now: now),
                       .notCollecting(lastHeard: stale))
    }

    func testOnlySplitModeWithAnAbleWatchLeavesTheAlarmToTheWatch() {
        let capabilities: [Policy.WatchCapability] = [.able, .notConfigured, .noStatus, .notificationsOff(authorization: "denied"),
                                                      .splitNotConfirmed, .notCollecting(lastHeard: nil)]
        for mode in WatchAlarmMode.allCases {
            for routable in [false, true] {
                for capability in capabilities {
                    let expected: Policy.Owner = mode == .split && routable && capability == .able ? .watch : .phone
                    XCTAssertEqual(Policy.owner(mode: mode, alertIsRoutable: routable, capability: capability), expected,
                                   "mode=\(mode) routable=\(routable) capability=\(capability)")
                }
            }
        }
    }

    // MARK: - Phone: escalation and Watch responses

    func testWaitingAlarmEscalatesExactlyAtTheDeadline() {
        let delay: TimeInterval = 5 * 60
        XCTAssertEqual(Policy.escalationStep(acknowledged: false, episodeStart: now, delay: delay, now: now), .wait(until: now.addingTimeInterval(delay)))
        XCTAssertEqual(Policy.escalationStep(acknowledged: false, episodeStart: now, delay: delay, now: now.addingTimeInterval(delay - 1)),
                       .wait(until: now.addingTimeInterval(delay)))
        XCTAssertEqual(Policy.escalationStep(acknowledged: false, episodeStart: now, delay: delay, now: now.addingTimeInterval(delay)), .firePhone)
        XCTAssertEqual(Policy.escalationStep(acknowledged: true, episodeStart: now, delay: delay, now: now.addingTimeInterval(900)), .done)
    }

    func testWhichWatchResponsesAnswerTheWaitingAlarm() {
        let reading = now.addingTimeInterval(-20)
        // Responded after the phone started waiting.
        XCTAssertTrue(Policy.responseAnswers(respondedAt: now, responseReadingAt: nil, episodeStart: now, episodeReadingAt: reading))
        XCTAssertTrue(Policy.responseAnswers(respondedAt: now.addingTimeInterval(30), responseReadingAt: nil, episodeStart: now, episodeReadingAt: reading))
        // Stale: responded before the phone started waiting, to an earlier reading's alarm.
        XCTAssertFalse(Policy.responseAnswers(respondedAt: now.addingTimeInterval(-60), responseReadingAt: nil, episodeStart: now, episodeReadingAt: reading))
        XCTAssertFalse(Policy.responseAnswers(respondedAt: now.addingTimeInterval(-60), responseReadingAt: reading.addingTimeInterval(-300),
                                              episodeStart: now, episodeReadingAt: reading))
        // The Watch got this reading first, alarmed and was answered before the phone got its copy.
        XCTAssertTrue(Policy.responseAnswers(respondedAt: now.addingTimeInterval(-10), responseReadingAt: reading.addingTimeInterval(-15),
                                             episodeStart: now, episodeReadingAt: reading))
    }

    func testEscalationSettingIsAlwaysOneOfTheOptionsAndDefaultsToFiveMinutes() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SplitWatchAlarmTests.escalation"))
        defaults.removePersistentDomain(forName: "SplitWatchAlarmTests.escalation")
        XCTAssertEqual(defaults.splitWatchAlarmEscalationMinutes, 5)
        defaults.splitWatchAlarmEscalationMinutes = 0
        XCTAssertEqual(defaults.splitWatchAlarmEscalationMinutes, 5, "escalation can never be switched off")
        for minutes in [2, 5, 10, 15] {
            defaults.splitWatchAlarmEscalationMinutes = minutes
            XCTAssertEqual(defaults.splitWatchAlarmEscalationMinutes, minutes)
        }
        XCTAssertEqual(defaults.watchAlarmMode, .traditional)
    }

    /// The safety property: whenever the phone raises an alarm, some device sounds by the
    /// escalation deadline unless the user responded; the phone sounds at once unless it waits for an able Watch.
    func testSomeDeviceSoundsByTheDeadlineUntilTheUserResponds() {
        let delay: TimeInterval = 5 * 60
        let capabilities: [Policy.WatchCapability] = [.able, .notConfigured, .noStatus, .notificationsOff(authorization: "denied"),
                                                      .splitNotConfirmed, .notCollecting(lastHeard: nil)]
        for mode in WatchAlarmMode.allCases {
            for routable in [false, true] {
                for capability in capabilities {
                    for watchRaises in [false, true] {
                        for elapsed in [0, delay - 1, delay, delay * 3] {
                            let devices = Policy.soundingDevices(mode: mode, alertIsRoutable: routable, phoneEvaluates: true,
                                                                 capability: capability, watchRaises: watchRaises,
                                                                 acknowledged: false, elapsed: elapsed, delay: delay)
                            let label = "mode=\(mode) routable=\(routable) capability=\(capability) watchRaises=\(watchRaises) elapsed=\(elapsed)"
                            if elapsed >= delay { XCTAssertTrue(devices.contains(.phone), label) }
                            if Policy.owner(mode: mode, alertIsRoutable: routable, capability: capability) == .phone {
                                XCTAssertTrue(devices.contains(.phone), label)
                            } else if watchRaises {
                                XCTAssertFalse(devices.isEmpty, label)
                            }
                            XCTAssertTrue(Policy.soundingDevices(mode: mode, alertIsRoutable: routable, phoneEvaluates: true,
                                                                 capability: capability, watchRaises: watchRaises,
                                                                 acknowledged: true, elapsed: elapsed, delay: delay).isEmpty, label)
                        }
                    }
                }
            }
        }
    }

    func testBehaviorMatrix() {
        func devices(_ mode: WatchAlarmMode, phone: Bool = true, capability: Policy.WatchCapability = .able,
                     watchRaises: Bool = true, elapsed: TimeInterval = 0) -> Policy.Devices {
            Policy.soundingDevices(mode: mode, alertIsRoutable: true, phoneEvaluates: phone, capability: capability,
                                   watchRaises: watchRaises, acknowledged: false, elapsed: elapsed, delay: 300)
        }
        // Traditional: the phone sounds; the Watch adds its own alert only when it raises one (phone away).
        XCTAssertEqual(devices(.traditional, watchRaises: false), .phone)
        XCTAssertEqual(devices(.traditional, watchRaises: true), [.phone, .watch])
        XCTAssertEqual(devices(.traditional, phone: false), .watch)
        // Split, Watch collecting: Watch only, then both at the escalation deadline.
        XCTAssertEqual(devices(.split), .watch)
        XCTAssertEqual(devices(.split, elapsed: 299), .watch)
        XCTAssertEqual(devices(.split, elapsed: 300), [.watch, .phone])
        // Split, Watch collecting but its reading missing: silent until the deadline, then the phone.
        XCTAssertEqual(devices(.split, watchRaises: false), [])
        XCTAssertEqual(devices(.split, watchRaises: false, elapsed: 300), .phone)
        // Split, Watch not able to alarm: the phone sounds now.
        XCTAssertEqual(devices(.split, capability: .notCollecting(lastHeard: nil), watchRaises: false), .phone)
        XCTAssertEqual(devices(.split, capability: .notificationsOff(authorization: "denied"), watchRaises: false), .phone)
        XCTAssertEqual(devices(.split, phone: false), .watch)
        // Non-glucose alarms always stay on the phone.
        XCTAssertEqual(Policy.soundingDevices(mode: .split, alertIsRoutable: false, phoneEvaluates: true, capability: .able,
                                              watchRaises: false, acknowledged: false, elapsed: 0, delay: 300), .phone)
    }

    // MARK: - Watch: its own evaluation in Split mode

    func testSplitLiftsThePhoneContactGateAndTraditionalKeepsIt() {
        let contact = now.addingTimeInterval(-10)
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: contact, now: now))
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: contact, now: now, splitMode: false))
        XCTAssertTrue(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: contact, now: now, splitMode: true))
        XCTAssertTrue(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: now, now: now, splitMode: true))
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: false, lastPhoneContact: nil, now: now, splitMode: true),
                       "a Watch that is not collecting never alarms")
    }

    func testSplitUsesThePhoneEnabledFlagsAndTraditionalTheWatchSwitches() {
        let on = DirectWatchAlertEntry(startMinute: 0, threshold: 70, phoneEnabled: true)
        let off = DirectWatchAlertEntry(startMinute: 0, threshold: 70, phoneEnabled: false)
        XCTAssertTrue(DirectWatchAlertPolicy.alertEnabled(splitMode: true, watchSwitch: false, entry: on))
        XCTAssertFalse(DirectWatchAlertPolicy.alertEnabled(splitMode: true, watchSwitch: true, entry: off))
        XCTAssertTrue(DirectWatchAlertPolicy.alertEnabled(splitMode: true, watchSwitch: false,
                                                          entry: DirectWatchAlertEntry(startMinute: 0, threshold: 70)),
                      "unknown phone flag in Split: alarm rather than stay silent")
        XCTAssertFalse(DirectWatchAlertPolicy.alertEnabled(splitMode: false, watchSwitch: false, entry: on))
        XCTAssertTrue(DirectWatchAlertPolicy.alertEnabled(splitMode: false, watchSwitch: true, entry: off))
    }

    func testSplitRepeatsOnThePhoneCadenceAndTraditionalKeepsFifteenMinutes() {
        XCTAssertEqual(DirectWatchAlertPolicy.repeatInterval(splitMode: false), 15 * 60)
        XCTAssertEqual(DirectWatchAlertPolicy.repeatInterval(splitMode: true), 4.5 * 60)
        XCTAssertLessThan(DirectWatchAlertPolicy.repeatInterval(splitMode: true),
                          TimeInterval(ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes * 60),
                          "the Watch must never be a reading behind the phone's repeat")
        let low = DirectWatchAlertEntry(startMinute: 0, threshold: 70)
        func alert(lastLow: Date?, split: Bool) -> DirectWatchAlertPolicy.GlucoseAlert? {
            DirectWatchAlertPolicy.glucoseAlert(value: 60, measuredAt: now, now: now, urgent: nil, low: low,
                                                urgentEnabled: false, lowEnabled: true, lastUrgent: nil, lastLow: lastLow,
                                                repeatInterval: DirectWatchAlertPolicy.repeatInterval(splitMode: split))
        }
        XCTAssertEqual(alert(lastLow: now.addingTimeInterval(-300), split: true), .low)
        XCTAssertNil(alert(lastLow: now.addingTimeInterval(-300), split: false))
        XCTAssertNil(alert(lastLow: now.addingTimeInterval(-120), split: true))
    }

    func testSnoozedAlarmIsSuppressedOnTheWatch() {
        var snoozes = DirectWatchAlarmSnoozes()
        snoozes.until[.low] = now.addingTimeInterval(600)
        let low = DirectWatchAlertEntry(startMinute: 0, threshold: 70, phoneEnabled: true)
        XCTAssertNil(DirectWatchAlertPolicy.glucoseAlert(value: 60, measuredAt: now, now: now, urgent: nil, low: low,
                                                         urgentEnabled: false, lowEnabled: true, lastUrgent: nil, lastLow: nil,
                                                         isSnoozed: { snoozes.isSnoozed($0, at: now) }))
        snoozes = DirectWatchAlarmSnoozes(all: now.addingTimeInterval(60))
        XCTAssertNil(DirectWatchAlertPolicy.glucoseAlert(value: 60, measuredAt: now, now: now, urgent: nil, low: low,
                                                         urgentEnabled: false, lowEnabled: true, lastUrgent: nil, lastLow: nil,
                                                         isSnoozed: { snoozes.isSnoozed($0, at: now) }), "Snooze All")
    }

    func testTheWatchPostsEachAlarmOncePerReading() {
        let reading = now
        var last: [DirectWatchAlertPolicy.GlucoseAlert: Date] = [:]
        XCTAssertFalse(DirectWatchAlertPolicy.isDuplicate(.low, readingAt: reading, lastRaisedReadings: last))
        last[.low] = reading
        XCTAssertTrue(DirectWatchAlertPolicy.isDuplicate(.low, readingAt: reading, lastRaisedReadings: last))
        XCTAssertTrue(DirectWatchAlertPolicy.isDuplicate(.low, readingAt: reading.addingTimeInterval(8), lastRaisedReadings: last),
                      "the phone's copy of the same G6 reading, timestamped seconds apart")
        XCTAssertFalse(DirectWatchAlertPolicy.isDuplicate(.low, readingAt: reading.addingTimeInterval(300), lastRaisedReadings: last),
                       "the next reading may alarm again")
        XCTAssertFalse(DirectWatchAlertPolicy.isDuplicate(.urgentLow, readingAt: reading, lastRaisedReadings: last))
        XCTAssertFalse(DirectWatchAlertPolicy.isDuplicate(.low, readingAt: nil, lastRaisedReadings: last))
    }

    func testWatchComparesThresholdsWithThePhoneRounding() {
        let low = DirectWatchAlertEntry(startMinute: 0, threshold: 70)
        let high = DirectWatchAlertEntry(startMinute: 0, threshold: 180)
        func alert(_ value: Double, mgDl: Bool = true) -> DirectWatchAlertPolicy.GlucoseAlert? {
            DirectWatchAlertPolicy.glucoseAlert(value: value, measuredAt: now, now: now, urgent: nil, low: low,
                                                urgentEnabled: false, lowEnabled: true, lastUrgent: nil, lastLow: nil,
                                                high: high, highEnabled: true, isMgDl: mgDl)
        }
        // mg/dL: the phone compares whole numbers (AlertKind.alertNeeded, bgValueRounded).
        XCTAssertNil(alert(69.6), "rounds to 70, not below 70")
        XCTAssertEqual(alert(69.4), .low)
        XCTAssertNil(alert(180.4))
        XCTAssertEqual(alert(180.5), .high)
        // mmol/L display: one decimal of the mg/dL value.
        XCTAssertEqual(alert(69.94, mgDl: false), .low)
        XCTAssertNil(alert(69.96, mgDl: false))
    }

    func testOlderPhoneEnabledFlagsAreDiscardedButTheNewFieldRoundTrips() throws {
        let entry = DirectWatchAlertEntry(startMinute: 60, threshold: 70, phoneEnabled: false)
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchAlertEntry.self, from: JSONEncoder().encode(entry)), entry)
        let legacy = try JSONDecoder().decode(DirectWatchAlertEntry.self, from: Data(#"{"startMinute":0,"threshold":60,"enabled":false}"#.utf8))
        XCTAssertNil(legacy.phoneEnabled)
    }

    func testOnlyTheFourGlucoseThresholdAlarmsAreRoutable() {
        let routable = AlertKind.allCases.filter { $0.splitWatchAlert != nil }
        XCTAssertEqual(Set(routable), [.verylow, .low, .high, .veryhigh])
        for kind in routable {
            XCTAssertEqual(kind.splitWatchAlert.flatMap(AlertKind.init(splitWatchAlert:)), kind)
        }
    }

    // MARK: - Watch thresholds

    func testWatchHighAndUrgentHighAlerts() {
        let high = DirectWatchAlertEntry(startMinute: 0, threshold: 180)
        let urgentHigh = DirectWatchAlertEntry(startMinute: 0, threshold: 250)
        func alert(_ value: Double, highEnabled: Bool = true, urgentHighEnabled: Bool = true,
                   lastHigh: Date? = nil, lastUrgentHigh: Date? = nil,
                   snoozed: Set<DirectWatchAlertPolicy.GlucoseAlert> = []) -> DirectWatchAlertPolicy.GlucoseAlert? {
            DirectWatchAlertPolicy.glucoseAlert(value: value, measuredAt: now, now: now,
                urgent: DirectWatchAlertEntry(startMinute: 0, threshold: 55), low: DirectWatchAlertEntry(startMinute: 0, threshold: 70),
                urgentEnabled: true, lowEnabled: true, lastUrgent: nil, lastLow: nil,
                high: high, urgentHigh: urgentHigh, highEnabled: highEnabled, urgentHighEnabled: urgentHighEnabled,
                lastHigh: lastHigh, lastUrgentHigh: lastUrgentHigh, isSnoozed: { snoozed.contains($0) })
        }
        XCTAssertNil(alert(150))
        XCTAssertNil(alert(180), "High fires above the threshold, as on the phone")
        XCTAssertEqual(alert(181), .high)
        XCTAssertEqual(alert(260), .urgentHigh)
        XCTAssertEqual(alert(260, lastHigh: now), .urgentHigh, "Urgent High follows High immediately")
        XCTAssertNil(alert(260, lastUrgentHigh: now), "no downgrade to High while Urgent High repeats")
        XCTAssertNil(alert(200, lastUrgentHigh: now))
        XCTAssertEqual(alert(260, urgentHighEnabled: false), .high)
        XCTAssertNil(alert(200, highEnabled: false))
        XCTAssertNil(alert(200, lastHigh: now.addingTimeInterval(-14 * 60)))
        XCTAssertEqual(alert(200, lastHigh: now.addingTimeInterval(-15 * 60)), .high)
        XCTAssertNil(alert(200, snoozed: [.high]))
        XCTAssertNil(alert(200, snoozed: [.urgentHigh]), "a snoozed urgent alert also holds its partner, as on the phone")
        XCTAssertNil(alert(260, snoozed: [.urgentHigh]))
        XCTAssertEqual(alert(50), .urgentLow)
        XCTAssertNil(alert(65, snoozed: [.urgentLow]))
        XCTAssertNil(alert(50, snoozed: [.urgentLow]))
        // Older configurations without High schedules keep High silent.
        XCTAssertNil(DirectWatchAlertPolicy.glucoseAlert(value: 300, measuredAt: now, now: now, urgent: nil, low: nil,
                                                         urgentEnabled: true, lowEnabled: true, lastUrgent: nil, lastLow: nil,
                                                         highEnabled: true, urgentHighEnabled: true))
    }

    func testConfigurationCarriesHighSchedulesAndOlderPayloadsStillDecode() throws {
        var configuration = DirectWatchConfiguration(transmitterID: "8ABCDE", slot: 3, isAnubis: true,
                                                     sensorStartDate: now, isMgDl: true, low: 70, high: 180)
        configuration.highSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 180)]
        configuration.urgentHighSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 250)]
        let data = try JSONEncoder().encode(configuration)
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchConfiguration.self, from: data), configuration)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "highSchedule")
        legacy.removeValue(forKey: "urgentHighSchedule")
        let old = try JSONDecoder().decode(DirectWatchConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.highSchedule)
        XCTAssertNil(old.urgentHighSchedule)
    }

    func testSnoozesAndMessagesRoundTrip() throws {
        var snoozes = DirectWatchAlarmSnoozes()
        snoozes.until[.low] = now.addingTimeInterval(600)
        XCTAssertTrue(snoozes.isSnoozed(.low, at: now))
        XCTAssertFalse(snoozes.isSnoozed(.low, at: now.addingTimeInterval(600)))
        XCTAssertFalse(snoozes.isSnoozed(.urgentLow, at: now))
        snoozes.all = now.addingTimeInterval(60)
        XCTAssertTrue(snoozes.isSnoozed(.urgentHigh, at: now))
        XCTAssertEqual(DirectWatchAlarmSnoozes.decode(snoozes.payload), snoozes)

        let alarm = DirectWatchSplitAlarm(id: "a", alert: .urgentLow, title: "URGENT LOW 52", body: "", raisedAt: now)
        XCTAssertEqual(DirectWatchSplitAlarm.decode(alarm.payload), alarm)
        let ack = DirectWatchSplitAlarmAck(alarmID: nil, alert: .high, snoozed: true, at: now)
        XCTAssertEqual(DirectWatchSplitAlarmAck.decode(ack.payload), ack)
        XCTAssertNil(DirectWatchSplitAlarm.decode(ack.payload))
        let ackWithReading = DirectWatchSplitAlarmAck(alarmID: nil, alert: .low, snoozed: false, at: now, readingAt: now.addingTimeInterval(-30))
        XCTAssertEqual(DirectWatchSplitAlarmAck.decode(ackWithReading.payload), ackWithReading)
        let raised = DirectWatchSplitAlarmRaised(alert: .urgentLow, raisedAt: now, readingAt: now.addingTimeInterval(-5), mgDl: 52)
        XCTAssertEqual(DirectWatchSplitAlarmRaised.decode(raised.payload), raised)
        XCTAssertNil(DirectWatchSplitAlarmAck.decode(raised.payload), "a raised report is never a response")
        let status = DirectWatchAlarmStatus(notificationsAllowed: false, authorization: "authorizationStatus=denied", splitMode: true, at: now)
        XCTAssertEqual(DirectWatchAlarmStatus.decode(status.payload), status)
    }

    func testConfigurationCarriesTheAlarmModeAndOlderPayloadsMeanTraditional() throws {
        var configuration = DirectWatchConfiguration(transmitterID: "8ABCDE", slot: 3, isAnubis: true,
                                                     sensorStartDate: now, isMgDl: true, low: 70, high: 180)
        XCTAssertFalse(configuration.isSplitAlarmMode)
        configuration.alarmMode = WatchAlarmMode.split.rawValue
        configuration.splitEscalationMinutes = 10
        configuration.lowSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 70, phoneEnabled: true)]
        XCTAssertTrue(configuration.isSplitAlarmMode)
        let data = try JSONEncoder().encode(configuration)
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchConfiguration.self, from: data), configuration)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "alarmMode")
        let old = try JSONDecoder().decode(DirectWatchConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(old.isSplitAlarmMode)
    }

    // MARK: - Phone coordinator

    private final class NotificationCenterSpy: AlertNotificationScheduling {
        var added: [UNNotificationRequest] = []
        var removedPending: [String] = []
        var removedDelivered: [String] = []
        func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?) {
            added.append(request)
            completionHandler?(nil)
        }
        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { removedDelivered += identifiers }
        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) { removedPending += identifiers }
    }

    private struct Harness {
        let coordinator: SplitWatchAlarmCoordinator
        let center: NotificationCenterSpy
        let clock: Clock
        var sent: [(DirectWatchSplitAlarm, (SplitWatchTestResult) -> Void)] { box.sent }
        let box: SentBox
        let link: LinkBox
        let defaults: UserDefaults
    }

    private final class Clock { var date = Date(timeIntervalSince1970: 1_000_000) }
    private final class SentBox { var sent: [(DirectWatchSplitAlarm, (SplitWatchTestResult) -> Void)] = [] }
    private final class LinkBox { var link = SplitWatchAlarmCoordinator.WatchLink(reachableNow: false, capability: .able) }

    private func makeHarness(mode: WatchAlarmMode = .split, capability: Policy.WatchCapability = .able,
                             reachable: Bool = false) throws -> Harness {
        let suite = "SplitWatchAlarmTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.watchAlarmMode = mode
        let center = NotificationCenterSpy()
        let clock = Clock()
        let box = SentBox()
        let link = LinkBox()
        link.link = .init(reachableNow: reachable, capability: capability)
        let coordinator = SplitWatchAlarmCoordinator(notificationCenter: center, defaults: defaults, now: { clock.date })
        coordinator.watchLink = { link.link }
        coordinator.send = { alarm, completion in box.sent.append((alarm, completion)) }
        return Harness(coordinator: coordinator, center: center, clock: clock, box: box, link: link, defaults: defaults)
    }

    /// The phone's reading for these alarms: 20 seconds before the phone evaluates it.
    private func reading(_ harness: Harness) -> Date { harness.clock.date.addingTimeInterval(-20) }

    private func offer(_ harness: Harness, alert: DirectWatchAlertPolicy.GlucoseAlert = .urgentLow,
                       readingAt: Date? = nil, fired: @escaping () -> Void) -> Bool {
        harness.coordinator.offerToWatch(alert: alert, readingAt: readingAt ?? reading(harness), title: "URGENT LOW 52", body: "",
                                         backstopContent: UNMutableNotificationContent(), firePhone: fired)
    }

    private func drainMainQueue() {
        let done = expectation(description: "main queue")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testTraditionalModeKeepsTheAlarmOnThePhone() throws {
        let harness = try makeHarness(mode: .traditional, reachable: true)
        XCTAssertFalse(offer(harness) { XCTFail("the caller sounds the phone itself") })
        XCTAssertTrue(harness.sent.isEmpty)
        XCTAssertTrue(harness.center.added.isEmpty, "no backstop, no wait")
    }

    func testWatchThatCannotAlarmMeansThePhoneSoundsImmediately() throws {
        for capability: Policy.WatchCapability in [.notCollecting(lastHeard: nil), .notConfigured, .noStatus,
                                                   .notificationsOff(authorization: "denied"), .splitNotConfirmed] {
            let harness = try makeHarness(capability: capability, reachable: true)
            XCTAssertFalse(offer(harness) {}, "\(capability)")
            XCTAssertTrue(harness.sent.isEmpty)
            XCTAssertTrue(harness.center.added.isEmpty)
        }
    }

    func testSplitWithACollectingWatchMakesThePhoneWaitBehindABackstop() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        XCTAssertEqual(fired, 0, "the phone does not sound immediately")
        XCTAssertTrue(harness.sent.isEmpty, "an unreachable Watch is not required: it raises the alarm from its own reading")
        let backstop = try XCTUnwrap(harness.center.added.first)
        XCTAssertEqual(backstop.identifier, SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow))
        let trigger = try XCTUnwrap(backstop.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(trigger.timeInterval, 5 * 60 + Policy.backstopGrace, accuracy: 0.5)
    }

    func testReachableWatchAlsoGetsALiveCopyThatTheWaitDoesNotDependOn() throws {
        let harness = try makeHarness(reachable: true)
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        XCTAssertEqual(harness.sent.count, 1)
        XCTAssertEqual(harness.sent[0].0.readingAt, reading(harness))
        XCTAssertFalse(harness.sent[0].0.isTest)
        harness.sent[0].1(.notReachable(reason: "asleep"))
        drainMainQueue()
        XCTAssertEqual(fired, 0, "a failed live copy does not change the wait")
    }

    func testNoWatchResponseByTheDeadlineSoundsThePhone() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60 - 1)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        harness.clock.date = harness.clock.date.addingTimeInterval(1)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "an episode escalates once")
    }

    func testRepeatsKeepTheFirstDeadline() throws {
        let harness = try makeHarness()
        XCTAssertTrue(offer(harness) {})
        harness.clock.date = harness.clock.date.addingTimeInterval(4 * 60)
        XCTAssertTrue(offer(harness) {})
        XCTAssertEqual(harness.center.added.count, 1, "repeats never push the backstop later")
        harness.clock.date = harness.clock.date.addingTimeInterval(60)
        // Past the first deadline a repeat sounds on the phone.
        XCTAssertFalse(offer(harness) {})
    }

    func testWatchResponseAfterTheStartEndsTheWaitWithoutPhoneSound() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.userResponded(.urgentLow, respondedAt: harness.clock.date.addingTimeInterval(30))
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow)))
    }

    func testResponseForAnotherKindDoesNotEndTheWait() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.userResponded(.high, respondedAt: harness.clock.date.addingTimeInterval(30))
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1)
    }

    func testStaleQueuedResponseCannotCancelANewerAlarm() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        // Answered on the Watch a minute before this alarm, for the previous reading.
        harness.coordinator.userResponded(.urgentLow, respondedAt: harness.clock.date.addingTimeInterval(-60),
                                          readingAt: reading(harness).addingTimeInterval(-300))
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1)
    }

    func testResponseThatArrivedBeforeThePhoneGotTheSameReadingStillCounts() throws {
        let harness = try makeHarness()
        let phoneReading = reading(harness)
        // The Watch got the reading first: it alarmed, the user answered, and the response arrived
        // before the phone raised the same alarm from its own copy of that reading.
        harness.coordinator.userResponded(.urgentLow, respondedAt: harness.clock.date.addingTimeInterval(-5),
                                          readingAt: phoneReading.addingTimeInterval(-4))
        var fired = 0
        XCTAssertTrue(offer(harness, readingAt: phoneReading) { fired += 1 })
        XCTAssertTrue(harness.center.added.isEmpty, "already answered: no wait, no backstop")
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        // The next reading's alarm is not answered by it.
        XCTAssertTrue(offer(harness, readingAt: harness.clock.date.addingTimeInterval(-20)) { fired += 1 })
        XCTAssertEqual(harness.center.added.count, 1)
    }

    func testPhoneSideResponseAlwaysEndsTheWait() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.userResponded(.urgentLow)
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
    }

    func testWatchNoLongerAbleEndsTheWaitAndThePhoneSoundsTheNextRaise() throws {
        let harness = try makeHarness()
        XCTAssertTrue(offer(harness) {})
        harness.link.link = .init(reachableNow: false, capability: .notificationsOff(authorization: "denied"))
        XCTAssertFalse(offer(harness) {})
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow)))
    }

    func testSnoozeAllCancelsWithoutFiring() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.cancelAll()
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
    }

    // MARK: - Alarm Type tests (Settings > Alarm Types)

    func testTestAlarmIsMarkedAndUsesItsOwnNotification() {
        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "", at: now)
        XCTAssertTrue(test.isTest)
        XCTAssertEqual(DirectWatchSplitAlarm.decode(test.payload), test)
        XCTAssertEqual(test.notificationKind, "splitWatchAlarm.test")
        for alert in DirectWatchAlertPolicy.GlucoseAlert.allCases {
            let real = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: "", body: "", raisedAt: now)
            XCTAssertFalse(real.isTest)
            XCTAssertNotEqual(real.notificationKind, test.notificationKind, "a test never replaces a real alarm on the Watch")
            XCTAssertEqual(real.notificationKind, "directWatch.\(alert.rawValue)", "a live copy replaces the Watch's own alarm, never doubles it")
        }
        XCTAssertTrue(DirectWatchSplitAlarmAck(alarmID: test.id, alert: test.alert, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: nil, alert: .high, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: UUID().uuidString, alert: .high, snoozed: true, at: now).isTest)
    }

    func testSendTestReportsTheWatchResultOnceWithNoBackstopInAnyMode() throws {
        for mode in WatchAlarmMode.allCases {
            for result: SplitWatchTestResult in [.delivered, .refused(reason: "authorizationStatus=denied"),
                                                 .notReachable(reason: "isReachable=false"), .failed(reason: "x")] {
                let harness = try makeHarness(mode: mode, reachable: true)
                var results: [SplitWatchTestResult] = []
                harness.coordinator.sendTest(title: "TEST: Loud", body: "") { results.append($0) }
                XCTAssertEqual(harness.sent.count, 1)
                XCTAssertTrue(harness.sent[0].0.isTest)
                XCTAssertTrue(harness.center.added.isEmpty, "a test schedules no phone backstop")
                harness.sent[0].1(result)
                harness.sent[0].1(.delivered)
                drainMainQueue()
                XCTAssertEqual(results, [result], "the result is reported once")
                harness.clock.date = harness.clock.date.addingTimeInterval(3600)
                harness.coordinator.escalateOverdue()
                XCTAssertTrue(harness.center.added.isEmpty)
            }
        }
    }

    func testSendTestWithoutAWatchLinkSaysWhy() throws {
        let harness = try makeHarness()
        harness.coordinator.send = nil
        var results: [SplitWatchTestResult] = []
        harness.coordinator.sendTest(title: "TEST: Loud", body: "") { results.append($0) }
        drainMainQueue()
        guard case .notReachable = results.first else { return XCTFail("\(results)") }
    }

    func testWatchTestTextsNameTheReason() {
        XCTAssertTrue(AlertTypeEditorViewModel.watchTestText(.refused(reason: "authorizationStatus=denied")).contains("authorizationStatus=denied"))
        XCTAssertTrue(AlertTypeEditorViewModel.watchTestText(.notReachable(reason: "isReachable=false")).contains("isReachable=false"))
        XCTAssertNotEqual(AlertTypeEditorViewModel.watchTestText(.noReply), AlertTypeEditorViewModel.watchTestText(.delivered))
    }

    func testAlertManagerIgnoresResponsesToTestAlarms() throws {
        let core = CoreDataManager(inMemoryModelName: "xdrip")
        let manager = AlertManager(coreDataManager: core, soundPlayer: nil, notificationCenter: NotificationCenterSpy())
        let harness = try makeHarness()
        manager.splitWatchAlarms = harness.coordinator
        var fired = 0
        XCTAssertTrue(harness.coordinator.offerToWatch(alert: .high, readingAt: reading(harness), title: "HIGH 250", body: "",
                                                       backstopContent: UNMutableNotificationContent(), firePhone: { fired += 1 }))

        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "", at: harness.clock.date)
        manager.receiveWatchAlarmAck(DirectWatchSplitAlarmAck(alarmID: test.id, alert: test.alert, snoozed: true,
                                                              at: harness.clock.date.addingTimeInterval(10)))
        XCTAssertFalse(manager.getSnoozeParameters(alertKind: .high).getSnoozeValue().isSnoozed, "a test response never snoozes")
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "a test response does not answer the real High alarm")
        withExtendedLifetime(core) {}
    }

    func testAlertManagerPassesTheWatchResponseReadingToTheCoordinator() throws {
        let core = CoreDataManager(inMemoryModelName: "xdrip")
        let manager = AlertManager(coreDataManager: core, soundPlayer: nil, notificationCenter: NotificationCenterSpy())
        let harness = try makeHarness()
        manager.splitWatchAlarms = harness.coordinator
        var fired = 0
        let phoneReading = reading(harness)
        XCTAssertTrue(harness.coordinator.offerToWatch(alert: .low, readingAt: phoneReading, title: "LOW 65", body: "",
                                                       backstopContent: UNMutableNotificationContent(), firePhone: { fired += 1 }))
        // Answered on the Watch for this reading, timestamped (Watch clock) just before the phone's wait began.
        manager.receiveWatchAlarmAck(DirectWatchSplitAlarmAck(alarmID: nil, alert: .low, snoozed: false,
                                                              at: harness.clock.date.addingTimeInterval(-3), readingAt: phoneReading))
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        withExtendedLifetime(core) {}
    }

    // MARK: - Test on Watch: countdown, live or queued, dedupe and reports

    func testCountdownTextCountsDownEachSecondThenSays_Sending() {
        let total = 5
        XCTAssertEqual(AlertTypeEditorViewModel.countdownText(secondsLeft: 5, total: total, onWatch: true),
                       String(format: Texts_AlertTypeSettingsView.testOnWatchCountdown, "5…"))
        XCTAssertEqual(AlertTypeEditorViewModel.countdownText(secondsLeft: 3, total: total, onWatch: true),
                       String(format: Texts_AlertTypeSettingsView.testOnWatchCountdown, "5… 4… 3…"))
        XCTAssertTrue(AlertTypeEditorViewModel.countdownText(secondsLeft: 1, total: total, onWatch: true).contains("5… 4… 3… 2… 1…"))
        XCTAssertTrue(AlertTypeEditorViewModel.countdownText(secondsLeft: 2, total: total, onWatch: false).contains("5… 4… 3… 2…"))
        XCTAssertNotEqual(AlertTypeEditorViewModel.countdownText(secondsLeft: 2, total: total, onWatch: false),
                          AlertTypeEditorViewModel.countdownText(secondsLeft: 2, total: total, onWatch: true))
        XCTAssertEqual(AlertTypeEditorViewModel.countdownText(secondsLeft: 0, total: total, onWatch: true), Texts_AlertTypeSettingsView.testSending)
        XCTAssertEqual(AlertTypeEditorViewModel.countdownText(secondsLeft: 0, total: total, onWatch: false), Texts_AlertTypeSettingsView.testSending)
    }

    func testTestRouteIsLiveOnlyWhenReachableAndFallsBackToQueueWhenTheWatchWasNotReached() {
        XCTAssertEqual(SplitWatchTestRoute.route(reachableNow: true), .live)
        XCTAssertEqual(SplitWatchTestRoute.route(reachableNow: false), .queued)
        XCTAssertFalse(SplitWatchTestResult.delivered.fallsBackToQueue)
        XCTAssertFalse(SplitWatchTestResult.refused(reason: "denied").fallsBackToQueue, "the Watch answered: queuing cannot help")
        XCTAssertFalse(SplitWatchTestResult.queued(title: "TEST: Loud").fallsBackToQueue)
        XCTAssertTrue(SplitWatchTestResult.notReachable(reason: "isReachable=false").fallsBackToQueue)
        XCTAssertTrue(SplitWatchTestResult.failed(reason: "x").fallsBackToQueue)
        XCTAssertTrue(SplitWatchTestResult.noReply.fallsBackToQueue)
    }

    func testQueuedTestPostsOnceOnlyForFreshTests() {
        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "", at: now)
        XCTAssertTrue(SplitWatchQueuedTestPolicy.shouldPost(test, alreadyPosted: [], now: now.addingTimeInterval(4 * 60)))
        XCTAssertFalse(SplitWatchQueuedTestPolicy.shouldPost(test, alreadyPosted: [test.id], now: now), "live and queued copies post once")
        XCTAssertFalse(SplitWatchQueuedTestPolicy.shouldPost(test, alreadyPosted: [], now: now.addingTimeInterval(61 * 60)),
                       "a test that waited over an hour is dropped")
        let real = DirectWatchSplitAlarm(id: UUID().uuidString, alert: .urgentLow, title: "URGENT LOW", body: "", raisedAt: now)
        XCTAssertFalse(SplitWatchQueuedTestPolicy.shouldPost(real, alreadyPosted: [], now: now), "only tests take the queued path")

        var posted: [String] = []
        for index in 0..<30 { posted = SplitWatchQueuedTestPolicy.remember("id\(index)", in: posted) }
        posted = SplitWatchQueuedTestPolicy.remember("id29", in: posted)
        XCTAssertEqual(posted.count, SplitWatchQueuedTestPolicy.rememberedIDs)
        XCTAssertEqual(posted.last, "id29")
        XCTAssertEqual(Set(posted).count, posted.count)
    }

    func testQueuedTestPayloadCarriesOnlyTests() {
        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "body", at: now)
        XCTAssertEqual(DirectWatchSplitAlarm.decodeQueuedTest(test.queuedTestPayload), test)
        XCTAssertNil(DirectWatchSplitAlarm.decode(test.queuedTestPayload), "a queued test is not a live alarm message")
        XCTAssertNil(DirectWatchSplitAlarm.decodeQueuedTest(test.payload))
        let real = DirectWatchSplitAlarm(id: UUID().uuidString, alert: .low, title: "LOW", body: "", raisedAt: now)
        XCTAssertTrue(real.queuedTestPayload.isEmpty, "a real alarm is never queued")
        let report = DirectWatchSplitTestReport(alarmID: test.id, shown: true, at: now)
        XCTAssertEqual(DirectWatchSplitTestReport.decode(report.payload), report)
    }

    private final class QueueBox { var queued: [DirectWatchSplitAlarm] = []; var refusal: String? }

    func testUnreachableWatchGetsTheTestQueued() throws {
        let harness = try makeHarness(reachable: false)
        let queue = QueueBox()
        var results: [SplitWatchTestResult] = []
        harness.coordinator.queueTest = { queue.queued.append($0); return nil }
        harness.coordinator.sendTest(title: "TEST: Loud", body: "", alertTypeName: "Loud") { results.append($0) }
        drainMainQueue()
        XCTAssertTrue(harness.sent.isEmpty, "no live attempt while the Watch app is not reachable")
        XCTAssertEqual(queue.queued.count, 1)
        XCTAssertTrue(queue.queued[0].isTest)
        XCTAssertEqual(results, [.queued(title: "TEST: Loud")])
        let last = try XCTUnwrap(DirectWatchSettings.lastWatchTest(in: harness.defaults))
        XCTAssertEqual(last.alarmID, queue.queued[0].id)
        XCTAssertTrue(last.queued)
        XCTAssertEqual(last.alertTypeName, "Loud")
        XCTAssertTrue(harness.center.added.isEmpty, "a test schedules no phone backstop")
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertTrue(harness.center.added.isEmpty, "a test never escalates")
    }

    func testLiveTestThatDoesNotReachTheWatchIsQueuedAndAnsweredLiveTestIsNot() throws {
        for (live, expected) in [(SplitWatchTestResult.notReachable(reason: "gone"), SplitWatchTestResult.queued(title: "TEST: Loud")),
                                 (.failed(reason: "x"), .queued(title: "TEST: Loud")),
                                 (.delivered, .delivered),
                                 (.refused(reason: "denied"), .refused(reason: "denied"))] {
            let harness = try makeHarness(reachable: true)
            let queue = QueueBox()
            var results: [SplitWatchTestResult] = []
            harness.coordinator.queueTest = { queue.queued.append($0); return nil }
            harness.coordinator.sendTest(title: "TEST: Loud", body: "", alertTypeName: "Loud") { results.append($0) }
            XCTAssertEqual(harness.sent.count, 1, "reachable: live first")
            harness.sent[0].1(live)
            harness.sent[0].1(.delivered)
            drainMainQueue()
            XCTAssertEqual(results, [expected], "\(live)")
            XCTAssertEqual(queue.queued.map(\.id), expected == .queued(title: "TEST: Loud") ? [harness.sent[0].0.id] : [],
                           "the queued copy has the live test's ID, so the Watch posts it once")
        }
    }

    func testTestThatCannotBeQueuedReportsTheLiveReason() throws {
        let harness = try makeHarness(reachable: false)
        let queue = QueueBox()
        queue.refusal = "no paired Watch"
        var results: [SplitWatchTestResult] = []
        harness.coordinator.queueTest = { queue.queued.append($0); return queue.refusal }
        harness.coordinator.sendTest(title: "TEST: Loud", body: "", alertTypeName: "Loud") { results.append($0) }
        drainMainQueue()
        guard case .notReachable = results.first, results.count == 1 else { return XCTFail("\(results)") }
    }

    func testWatchReportIsKeptForTheMatchingTestAndShownWhenTheEditorReopens() throws {
        let harness = try makeHarness(reachable: false)
        let queue = QueueBox()
        harness.coordinator.queueTest = { queue.queued.append($0); return nil }
        harness.coordinator.sendTest(title: "TEST: Loud", body: "", alertTypeName: "Loud") { _ in }
        drainMainQueue()
        let id = try XCTUnwrap(queue.queued.first?.id)
        XCTAssertNil(DirectWatchSettings.recordWatchTestReport(DirectWatchSplitTestReport(alarmID: "test.other", shown: true, at: now), in: harness.defaults))
        let queuedText = AlertTypeEditorViewModel.lastWatchTestText(DirectWatchSettings.lastWatchTest(in: harness.defaults), alertTypeName: "Loud")
        XCTAssertEqual(queuedText, AlertTypeEditorViewModel.watchTestText(.queued(title: "TEST: Loud")))
        XCTAssertTrue(queuedText?.contains("TEST: Loud") == true)

        let shownAt = now.addingTimeInterval(120)
        let updated = try XCTUnwrap(DirectWatchSettings.recordWatchTestReport(DirectWatchSplitTestReport(alarmID: id, shown: true, at: shownAt), in: harness.defaults))
        XCTAssertEqual(updated.report?.at, shownAt)
        let reopened = AlertTypeEditorViewModel.lastWatchTestText(DirectWatchSettings.lastWatchTest(in: harness.defaults), alertTypeName: "Loud")
        XCTAssertEqual(reopened, String(format: Texts_AlertTypeSettingsView.testOnWatchShownAt, shownAt.formatted(date: .omitted, time: .shortened)))
        XCTAssertNil(AlertTypeEditorViewModel.lastWatchTestText(DirectWatchSettings.lastWatchTest(in: harness.defaults), alertTypeName: "Quiet"),
                     "another alarm type's editor does not show it")
        let refused = SplitWatchLastTest(alarmID: id, alertTypeName: "Loud", sentAt: now, queued: true,
                                         report: DirectWatchSplitTestReport(alarmID: id, shown: false, at: now, reason: "alerts=off"))
        XCTAssertTrue(AlertTypeEditorViewModel.lastWatchTestText(refused, alertTypeName: "Loud")?.contains("alerts=off") == true)
        let live = SplitWatchLastTest(alarmID: id, alertTypeName: "Loud", sentAt: now, queued: false)
        XCTAssertNil(AlertTypeEditorViewModel.lastWatchTestText(live, alertTypeName: "Loud"), "a live result was already shown")
    }

    // MARK: - Watch on its charger

    func testWatchOnItsChargerCannotAlarmSoThePhoneSoundsNow() {
        let fresh = now.addingTimeInterval(-60)
        func capability(_ battery: DirectWatchBatteryState?) -> Policy.WatchCapability {
            let report = DirectWatchAlarmStatus(notificationsAllowed: true, authorization: "authorizationStatus=authorized",
                                                splitMode: true, at: now, batteryState: battery)
            return Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: report, now: now)
        }
        XCTAssertEqual(capability(.charging), .onCharger)
        XCTAssertEqual(capability(.full), .onCharger)
        XCTAssertEqual(capability(.unplugged), .able)
        XCTAssertEqual(capability(.unknown), .able)
        XCTAssertEqual(capability(nil), .able, "an older Watch build without battery state: the status age still applies")
        XCTAssertEqual(Policy.owner(mode: .split, alertIsRoutable: true, capability: .onCharger), .phone)
    }

    func testAlarmStatusOlderThanTenMinutesMeansTheWatchCannotAlarm() {
        let fresh = now.addingTimeInterval(-60)
        func capability(statusAt: Date) -> Policy.WatchCapability {
            let status = DirectWatchAlarmStatus(notificationsAllowed: true, authorization: "authorizationStatus=authorized",
                                                splitMode: true, at: statusAt, batteryState: .unplugged)
            return Policy.watchCapability(configured: true, lastReading: fresh, lastContact: nil, status: status, now: now)
        }
        XCTAssertEqual(capability(statusAt: now.addingTimeInterval(-Policy.alarmStatusMaximumAge)), .able)
        let old = now.addingTimeInterval(-Policy.alarmStatusMaximumAge - 1)
        XCTAssertEqual(capability(statusAt: old), .statusStale(at: old), "a Watch put on its charger after its last status")
        let future = now.addingTimeInterval(120)
        XCTAssertEqual(capability(statusAt: future), .statusStale(at: future))
        XCTAssertEqual(Policy.owner(mode: .split, alertIsRoutable: true, capability: .statusStale(at: old)), .phone)
    }

    func testAlarmStatusCarriesTheBatteryStateAndOlderPayloadsStillDecode() throws {
        let status = DirectWatchAlarmStatus(notificationsAllowed: true, authorization: "a", splitMode: true, at: now, batteryState: .charging)
        XCTAssertEqual(DirectWatchAlarmStatus.decode(status.payload), status)
        XCTAssertTrue(status.isOnCharger)
        let older = DirectWatchAlarmStatus(notificationsAllowed: true, authorization: "a", splitMode: true, at: now)
        XCTAssertNil(DirectWatchAlarmStatus.decode(older.payload)?.batteryState)
        XCTAssertFalse(older.isOnCharger)
        XCTAssertTrue(status.sameReport(as: status.refreshed(batteryState: .charging, splitMode: true, at: now.addingTimeInterval(300))),
                      "a fresh stamp alone is not a change")
        XCTAssertFalse(status.sameReport(as: status.refreshed(batteryState: .unplugged, splitMode: true, at: now)))
        XCTAssertEqual(status.refreshed(batteryState: .unplugged, splitMode: true, at: now.addingTimeInterval(300)).at, now.addingTimeInterval(300))
    }

    func testWaitingAlarmSoundsOnThePhoneAsSoonAsTheWatchGoesOnItsCharger() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.escalateIfWatchCannotAlarm()
        XCTAssertEqual(fired, 0, "the Watch can still alarm")
        harness.link.link = .init(reachableNow: false, capability: .onCharger)
        harness.coordinator.escalateIfWatchCannotAlarm()
        XCTAssertEqual(fired, 1, "the phone does not wait out the escalation time")
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow)))
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "once")
        XCTAssertFalse(offer(harness) { fired += 1 }, "the next alarm sounds on the phone straight away")
    }

    func testAlarmCheckAlsoSoundsAWaitingAlarmWhenTheWatchStatusWentStale() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.link.link = .init(reachableNow: false, capability: .statusStale(at: harness.clock.date))
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1)
    }

    // MARK: - Watch notification identifiers (unique per posting, first copy + repeat)

    private typealias Notes = WatchAlarmNotifications

    func testEveryPostingGetsUniqueIdentifiersUnderItsKind() {
        XCTAssertEqual(Notes.repeatDelay, 5)
        var seen = Set<String>()
        for kind in Notes.allKinds {
            for _ in 0..<50 {
                let posting = Notes.Posting(kind: kind)
                XCTAssertNotEqual(posting.firstIdentifier, posting.repeatIdentifier)
                XCTAssertNotEqual(posting.firstIdentifier, kind, "never the fixed identifier watchOS would only update")
                for identifier in posting.identifiers {
                    XCTAssertTrue(seen.insert(identifier).inserted, "\(identifier) reused")
                    XCTAssertTrue(Notes.belongs(identifier, to: kind))
                    XCTAssertTrue(Notes.belongs(identifier, to: posting.id))
                }
            }
        }
        XCTAssertEqual(seen.count, Notes.allKinds.count * 100)
        let posting = Notes.Posting(kind: "directWatch.low", token: "abc")
        XCTAssertEqual(posting.id, "directWatch.low.abc")
        XCTAssertEqual(posting.firstIdentifier, "directWatch.low.abc.1")
        XCTAssertEqual(posting.repeatIdentifier, "directWatch.low.abc.2")
    }

    func testTwoTestsAndTwoAlarmsOfOneKindNeverShareAnIdentifier() {
        let first = DirectWatchSplitAlarm.test(title: "TEST", body: "", at: now)
        let second = DirectWatchSplitAlarm.test(title: "TEST", body: "", at: now)
        XCTAssertEqual(first.notificationKind, second.notificationKind)
        XCTAssertNotEqual(Notes.Posting(kind: first.notificationKind).firstIdentifier,
                          Notes.Posting(kind: second.notificationKind).firstIdentifier,
                          "a second test while the first is still in Notification Center must alert, not update")
        XCTAssertNotEqual(Notes.Posting(kind: Notes.kind(for: .low)).firstIdentifier, Notes.Posting(kind: Notes.kind(for: .low)).firstIdentifier)
    }

    func testKindMatchingIsExactOrDotPrefixed() {
        XCTAssertTrue(Notes.belongs("directWatch.low", to: "directWatch.low"), "the fixed identifier of older builds")
        XCTAssertTrue(Notes.belongs("directWatch.low.x.1", to: "directWatch.low"))
        XCTAssertFalse(Notes.belongs("directWatch.urgentLow.x.1", to: "directWatch.low"))
        XCTAssertFalse(Notes.belongs("directWatch.lowish.x.1", to: "directWatch.low"))
        XCTAssertFalse(Notes.belongs("directWatch.urgentHigh.x.1", to: "directWatch.high"))
        XCTAssertFalse(Notes.belongs("directWatch.lastLowAlert", to: "directWatch.low"))
        XCTAssertFalse(Notes.belongs("splitWatchAlarm.test.x.1", to: "splitWatchAlarm.high"))
        XCTAssertEqual(Notes.kinds(for: .high), ["directWatch.high", "splitWatchAlarm.high"])
        let all = ["directWatch.missed", "directWatch.low", "directWatch.low.a.1", "directWatch.urgentLow.b.2",
                   "splitWatchAlarm.low", "splitWatchAlarm.test.c.1", "directWatch.high.d.2"]
        XCTAssertEqual(Notes.matching(Notes.kinds(for: .low), in: all),
                       ["directWatch.low", "directWatch.low.a.1", "splitWatchAlarm.low"], "a snooze of Low clears every Low copy, nothing else")
        XCTAssertEqual(Notes.matching(["directWatch.missed"], in: all), ["directWatch.missed"])
    }

    func testPostingIDFromUserInfo() {
        let posting = Notes.Posting(kind: Notes.testKind, token: "t")
        XCTAssertEqual(Notes.Posting(postingID: posting.id), posting)
        XCTAssertEqual(Notes.Posting(postingID: "directWatch.urgentLow.u")?.kind, "directWatch.urgentLow")
        XCTAssertEqual(Notes.Posting(postingID: "directWatch.urgentLow.u")?.repeatIdentifier, "directWatch.urgentLow.u.2")
        XCTAssertNil(Notes.Posting(postingID: nil), "older builds carry no posting")
        XCTAssertNil(Notes.Posting(postingID: "directWatch.low"))
        XCTAssertNil(Notes.Posting(postingID: "directWatch.low."))
        XCTAssertNil(Notes.Posting(postingID: "directWatch.missed.x"))
    }

    func testBeforePostingRemovesOlderOfTheSameKindOnly() {
        let new = Notes.Posting(kind: "directWatch.low", token: "new")
        let old = Notes.Posting(kind: "directWatch.low", token: "old")
        let urgent = Notes.Posting(kind: "directWatch.urgentLow", token: "u")
        let test = Notes.Posting(kind: Notes.testKind, token: "t")
        let delivered = [old.firstIdentifier, "directWatch.low", urgent.firstIdentifier, test.firstIdentifier, "directWatch.missed"]
        let pending = [old.repeatIdentifier, urgent.repeatIdentifier, new.repeatIdentifier, "directWatch.missed"]
        let remove = Notes.toRemoveBeforePosting(new, delivered: delivered, pending: pending)
        XCTAssertEqual(remove.delivered, [old.firstIdentifier, "directWatch.low"])
        XCTAssertEqual(remove.pending, [old.repeatIdentifier], "an older repeat never sounds after the new alarm")
        let testRemove = Notes.toRemoveBeforePosting(Notes.Posting(kind: Notes.testKind), delivered: delivered, pending: pending)
        XCTAssertEqual(testRemove.delivered, [test.firstIdentifier], "a test only replaces an older test")
        XCTAssertEqual(testRemove.pending, [])
    }

    func testRepeatShownRemovesTheFirstCopy() {
        let posting = Notes.Posting(kind: "directWatch.high", token: "h")
        let other = Notes.Posting(kind: "directWatch.urgentHigh", token: "uh")
        let delivered = [posting.firstIdentifier, other.firstIdentifier]
        XCTAssertEqual(Notes.toRemoveWhenShown(posting.repeatIdentifier, delivered: delivered + [posting.repeatIdentifier]),
                       [posting.firstIdentifier])
        XCTAssertEqual(Notes.toRemoveWhenShown(posting.firstIdentifier, delivered: [posting.firstIdentifier, other.firstIdentifier]), [])
        XCTAssertEqual(Notes.toRemoveWhenShown("directWatch.missed", delivered: delivered), [], "not an alarm kind")
    }

    func testTidyKeepsTheNewestPerKind() {
        let low = Notes.Posting(kind: "directWatch.low", token: "l")
        let test = Notes.Posting(kind: Notes.testKind, token: "t")
        let t0 = now
        let t5 = now.addingTimeInterval(5)
        XCTAssertEqual(Notes.superseded(delivered: [(low.firstIdentifier, t0)]), [], "a repeat still pending: the first stays")
        let removed = Notes.superseded(delivered: [(low.firstIdentifier, t0), (low.repeatIdentifier, t5),
                                                   (test.firstIdentifier, t0), ("directWatch.missed", t0)])
        XCTAssertEqual(removed, [low.firstIdentifier])
        XCTAssertEqual(Notes.superseded(delivered: [(low.firstIdentifier, t0), (low.repeatIdentifier, t0)]), [low.firstIdentifier],
                       "same timestamp: the repeat is kept")
        XCTAssertEqual(Set(Notes.superseded(delivered: [(test.firstIdentifier, t0), (test.repeatIdentifier, t5),
                                                        ("splitWatchAlarm.test", t0)])),
                       [test.firstIdentifier, "splitWatchAlarm.test"])
    }
}
