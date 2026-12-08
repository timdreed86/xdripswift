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

    // MARK: - Routing

    func testOnlySplitModeWithALiveFreshWatchRoutesToTheWatch() {
        for mode in WatchAlarmMode.allCases {
            for routable in [false, true] {
                for live in [false, true] {
                    for fresh in [false, true] {
                        let expected: Policy.Owner = mode == .split && routable && live && fresh ? .watch : .phone
                        XCTAssertEqual(Policy.owner(mode: mode, alertIsRoutable: routable, watchLive: live, watchFresh: fresh), expected,
                                       "mode=\(mode) routable=\(routable) live=\(live) fresh=\(fresh)")
                    }
                }
            }
        }
    }

    func testWatchLiveNeedsReachabilityOrContactWithinSixtySeconds() {
        XCTAssertTrue(Policy.watchIsLive(reachableNow: true, lastContact: nil, now: now))
        XCTAssertTrue(Policy.watchIsLive(reachableNow: false, lastContact: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(Policy.watchIsLive(reachableNow: false, lastContact: now.addingTimeInterval(-61), now: now))
        XCTAssertFalse(Policy.watchIsLive(reachableNow: false, lastContact: nil, now: now))
    }

    func testWatchFreshNeedsAReadingWithinSixMinutes() {
        XCTAssertTrue(Policy.watchIsFresh(lastReading: now.addingTimeInterval(-360), now: now))
        XCTAssertFalse(Policy.watchIsFresh(lastReading: now.addingTimeInterval(-361), now: now))
        XCTAssertFalse(Policy.watchIsFresh(lastReading: nil, now: now))
        XCTAssertFalse(Policy.watchIsFresh(lastReading: now.addingTimeInterval(120), now: now))
    }

    // MARK: - Escalation timing

    func testUnconfirmedDeliveryFiresThePhoneImmediately() {
        XCTAssertEqual(Policy.escalationStep(delivery: .failed, acknowledged: false, firstSentAt: now, delay: 300, now: now), .firePhone)
    }

    func testDeliveredAlarmEscalatesExactlyAtTheDeadline() {
        let delay: TimeInterval = 5 * 60
        XCTAssertEqual(Policy.escalationStep(delivery: .delivered, acknowledged: false, firstSentAt: now, delay: delay, now: now),
                       .wait(until: now.addingTimeInterval(delay)))
        XCTAssertEqual(Policy.escalationStep(delivery: .delivered, acknowledged: false, firstSentAt: now, delay: delay,
                                             now: now.addingTimeInterval(delay - 1)), .wait(until: now.addingTimeInterval(delay)))
        XCTAssertEqual(Policy.escalationStep(delivery: .delivered, acknowledged: false, firstSentAt: now, delay: delay,
                                             now: now.addingTimeInterval(delay)), .firePhone)
    }

    func testAcknowledgementEndsEscalation() {
        XCTAssertEqual(Policy.escalationStep(delivery: .delivered, acknowledged: true, firstSentAt: now, delay: 300, now: now.addingTimeInterval(900)), .done)
        XCTAssertEqual(Policy.escalationStep(delivery: .failed, acknowledged: true, firstSentAt: now, delay: 300, now: now), .done)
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

    /// The safety property: for every combination, some device sounds until the user responds.
    func testSomeDeviceAlwaysSoundsUntilTheUserResponds() {
        let delay: TimeInterval = 5 * 60
        for mode in WatchAlarmMode.allCases {
            for routable in [false, true] {
                for live in [false, true] {
                    for fresh in [false, true] {
                        for watchCollects in [false, true] {
                            for delivery in [Policy.Delivery.delivered, .failed] {
                                for elapsed in [0, delay - 1, delay, delay * 3] {
                                    let devices = Policy.soundingDevices(mode: mode, alertIsRoutable: routable, phoneEvaluates: true,
                                        watchCollects: watchCollects, watchLive: live, watchFresh: fresh,
                                        delivery: delivery, acknowledged: false, elapsed: elapsed, delay: delay)
                                    XCTAssertFalse(devices.isEmpty, "mode=\(mode) routable=\(routable) live=\(live) fresh=\(fresh) delivery=\(delivery) elapsed=\(elapsed)")
                                    XCTAssertTrue(Policy.soundingDevices(mode: mode, alertIsRoutable: routable, phoneEvaluates: true,
                                        watchCollects: watchCollects, watchLive: live, watchFresh: fresh,
                                        delivery: delivery, acknowledged: true, elapsed: elapsed, delay: delay).isEmpty)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testBehaviorMatrix() {
        func devices(_ mode: WatchAlarmMode, phone: Bool, watchLive: Bool, delivery: Policy.Delivery = .delivered,
                     elapsed: TimeInterval = 0) -> Policy.Devices {
            Policy.soundingDevices(mode: mode, alertIsRoutable: true, phoneEvaluates: phone, watchCollects: true,
                                   watchLive: watchLive, watchFresh: watchLive, delivery: delivery,
                                   acknowledged: false, elapsed: elapsed, delay: 300)
        }
        // Traditional: the phone sounds; the Watch adds its own alert only when the phone link is gone.
        XCTAssertEqual(devices(.traditional, phone: true, watchLive: true), .phone)
        XCTAssertEqual(devices(.traditional, phone: true, watchLive: false), [.phone, .watch])
        XCTAssertEqual(devices(.traditional, phone: false, watchLive: false), .watch)
        // Split: both connected means Watch only, then both after the escalation delay.
        XCTAssertEqual(devices(.split, phone: true, watchLive: true), .watch)
        XCTAssertEqual(devices(.split, phone: true, watchLive: true, elapsed: 299), .watch)
        XCTAssertEqual(devices(.split, phone: true, watchLive: true, elapsed: 300), [.watch, .phone])
        XCTAssertEqual(devices(.split, phone: true, watchLive: true, delivery: .failed), .phone)
        XCTAssertEqual(devices(.split, phone: true, watchLive: false), [.phone, .watch])
        XCTAssertEqual(devices(.split, phone: false, watchLive: false), .watch)
        // Non-glucose alarms always stay on the phone.
        XCTAssertEqual(Policy.soundingDevices(mode: .split, alertIsRoutable: false, phoneEvaluates: true, watchCollects: true,
                                              watchLive: true, watchFresh: true, delivery: .delivered, acknowledged: false,
                                              elapsed: 0, delay: 300), .phone)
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
        var sent: [(DirectWatchSplitAlarm, (Bool) -> Void)] { box.sent }
        let box: SentBox
    }

    private final class Clock { var date = Date(timeIntervalSince1970: 1_000_000) }
    private final class SentBox { var sent: [(DirectWatchSplitAlarm, (Bool) -> Void)] = [] }

    private func makeHarness(mode: WatchAlarmMode = .split, live: Bool = true) throws -> Harness {
        let suite = "SplitWatchAlarmTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.watchAlarmMode = mode
        let center = NotificationCenterSpy()
        let clock = Clock()
        let box = SentBox()
        let coordinator = SplitWatchAlarmCoordinator(notificationCenter: center, defaults: defaults, now: { clock.date })
        coordinator.watchLink = {
            live ? .init(reachableNow: true, lastContact: clock.date, lastReading: clock.date.addingTimeInterval(-60)) : .disconnected
        }
        coordinator.send = { alarm, completion in box.sent.append((alarm, completion)) }
        return Harness(coordinator: coordinator, center: center, clock: clock, box: box)
    }

    private func offer(_ harness: Harness, fired: @escaping () -> Void) -> Bool {
        harness.coordinator.offerToWatch(alert: .urgentLow, title: "URGENT LOW 52", body: "",
                                         backstopContent: UNMutableNotificationContent(), firePhone: fired)
    }

    private func drainMainQueue() {
        let done = expectation(description: "main queue")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testTraditionalModeKeepsTheAlarmOnThePhone() throws {
        let harness = try makeHarness(mode: .traditional)
        XCTAssertFalse(offer(harness) { XCTFail("the caller sounds the phone itself") })
        XCTAssertTrue(harness.sent.isEmpty)
        XCTAssertTrue(harness.center.added.isEmpty)
    }

    func testDisconnectedWatchKeepsTheAlarmOnThePhone() throws {
        let harness = try makeHarness(live: false)
        XCTAssertFalse(offer(harness) {})
        XCTAssertTrue(harness.sent.isEmpty)
    }

    func testSplitSchedulesTheBackstopBeforeContactingTheWatch() throws {
        let harness = try makeHarness()
        XCTAssertTrue(offer(harness) {})
        XCTAssertEqual(harness.sent.count, 1)
        let backstop = try XCTUnwrap(harness.center.added.first)
        XCTAssertEqual(backstop.identifier, SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow))
        let trigger = try XCTUnwrap(backstop.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(trigger.timeInterval, 5 * 60 + Policy.backstopGrace, accuracy: 0.5)
    }

    func testFailedDeliveryFiresThePhoneImmediately() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.sent[0].1(false)
        drainMainQueue()
        XCTAssertEqual(fired, 1)
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow)))
    }

    func testConfirmedThenUnansweredEscalatesAtTheDeadline() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.sent[0].1(true)
        drainMainQueue()
        XCTAssertEqual(fired, 0)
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
        harness.sent[0].1(true)
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        // Past the first deadline a repeat is not sent to the Watch again: the phone sounds it.
        XCTAssertFalse(offer(harness) {})
        XCTAssertEqual(harness.sent.count, 1)
        XCTAssertEqual(harness.center.added.count, 1, "repeats never push the backstop later")
    }

    func testWatchResponseStopsEscalation() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.sent[0].1(true)
        drainMainQueue()
        harness.coordinator.userResponded(.urgentLow, respondedAt: harness.clock.date.addingTimeInterval(30))
        harness.clock.date = harness.clock.date.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .urgentLow)))
    }

    func testStaleQueuedResponseCannotCancelANewerAlarm() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.sent[0].1(true)
        drainMainQueue()
        harness.coordinator.userResponded(.urgentLow, respondedAt: harness.clock.date.addingTimeInterval(-60))
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1)
    }

    func testSnoozeAllCancelsWithoutFiring() throws {
        let harness = try makeHarness()
        var fired = 0
        XCTAssertTrue(offer(harness) { fired += 1 })
        harness.coordinator.cancelAll()
        harness.sent[0].1(false)
        drainMainQueue()
        XCTAssertEqual(fired, 0, "a late reply for a cancelled alarm does nothing")
    }

    // MARK: - Alarm Type tests (Settings > Alarm Types)

    func testTestAlarmIsMarkedAndUsesItsOwnNotification() {
        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "", at: now)
        XCTAssertTrue(test.isTest)
        XCTAssertEqual(DirectWatchSplitAlarm.decode(test.payload), test)
        XCTAssertEqual(test.notificationIdentifier, "splitWatchAlarm.test")
        for alert in DirectWatchAlertPolicy.GlucoseAlert.allCases {
            let real = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: "", body: "", raisedAt: now)
            XCTAssertFalse(real.isTest)
            XCTAssertNotEqual(real.notificationIdentifier, test.notificationIdentifier, "a test never replaces a real alarm on the Watch")
        }
        XCTAssertTrue(DirectWatchSplitAlarmAck(alarmID: test.id, alert: test.alert, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: nil, alert: .high, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: UUID().uuidString, alert: .high, snoozed: true, at: now).isTest)
    }

    func testSendTestHasNoBackstopOrEscalationInAnyMode() throws {
        for mode in WatchAlarmMode.allCases {
            let harness = try makeHarness(mode: mode)
            var results: [Bool] = []
            harness.coordinator.sendTest(title: "TEST: Loud", body: "") { results.append($0) }
            XCTAssertEqual(harness.sent.count, 1)
            XCTAssertTrue(harness.sent[0].0.isTest)
            XCTAssertTrue(harness.center.added.isEmpty, "a test schedules no phone backstop")
            harness.sent[0].1(true)
            harness.sent[0].1(false)
            drainMainQueue()
            XCTAssertEqual(results, [true], "the result is reported once")
            harness.clock.date = harness.clock.date.addingTimeInterval(3600)
            harness.coordinator.escalateOverdue()
            XCTAssertTrue(harness.center.added.isEmpty)
        }
    }

    func testSendTestFailsWithoutAWatchLink() throws {
        let harness = try makeHarness()
        harness.coordinator.send = nil
        var results: [Bool] = []
        harness.coordinator.sendTest(title: "TEST: Loud", body: "") { results.append($0) }
        drainMainQueue()
        XCTAssertEqual(results, [false])
    }

    func testAlertManagerIgnoresResponsesToTestAlarms() throws {
        let core = CoreDataManager(inMemoryModelName: "xdrip")
        let manager = AlertManager(coreDataManager: core, soundPlayer: nil, notificationCenter: NotificationCenterSpy())
        let harness = try makeHarness()
        manager.splitWatchAlarms = harness.coordinator
        var fired = 0
        XCTAssertTrue(harness.coordinator.offerToWatch(alert: .high, title: "HIGH 250", body: "",
                                                       backstopContent: UNMutableNotificationContent(), firePhone: { fired += 1 }))
        harness.sent[0].1(true)
        drainMainQueue()

        let test = DirectWatchSplitAlarm.test(title: "TEST: Loud", body: "", at: harness.clock.date)
        manager.receiveWatchAlarmAck(DirectWatchSplitAlarmAck(alarmID: test.id, alert: test.alert, snoozed: true,
                                                              at: harness.clock.date.addingTimeInterval(10)))
        XCTAssertFalse(manager.getSnoozeParameters(alertKind: .high).getSnoozeValue().isSnoozed, "a test response never snoozes")
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "a test response does not answer the real High alarm")
        withExtendedLifetime(core) {}
    }
}
