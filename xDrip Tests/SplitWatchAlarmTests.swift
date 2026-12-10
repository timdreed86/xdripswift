//
//  SplitWatchAlarmTests.swift
//  xdripTests
//
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import UIKit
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

    func testGlucoseThresholdFastDropFastRiseAndMissedReadingAreRoutable() {
        let routable = AlertKind.allCases.filter { $0.splitWatchAlert != nil }
        XCTAssertEqual(Set(routable), [.verylow, .low, .high, .veryhigh, .fastdrop, .fastrise, .missedreading])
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

    // MARK: - Fast Drop and Fast Rise on the Watch (Split)

    private typealias Alert = DirectWatchAlertPolicy.GlucoseAlert
    private var allKinds: Set<Alert> { Set(Alert.allCases) }

    private func rateEntry(_ delta: Double, trigger: Double, enabled: Bool = true) -> DirectWatchAlertEntry {
        DirectWatchAlertEntry(startMinute: 0, threshold: delta, phoneEnabled: enabled, triggerValue: trigger)
    }

    func testWatchFastDropAndRiseUseThePhoneCondition() {
        let drop = rateEntry(10, trigger: 120)
        let rise = rateEntry(10, trigger: 160)
        func met(_ alert: Alert, _ previous: Double, _ latest: Double, gap: TimeInterval = 300, entry: DirectWatchAlertEntry? = nil, mgDl: Bool = true) -> Bool {
            DirectWatchAlertPolicy.rateConditionMet(alert, latest: latest, latestAt: now, previous: previous, previousAt: now.addingTimeInterval(-gap),
                                                    entry: entry ?? (alert == .fastDrop ? drop : rise), isMgDl: mgDl)
        }
        XCTAssertTrue(met(.fastDrop, 120, 109), "11 mg/dL down, below 120")
        XCTAssertFalse(met(.fastDrop, 120, 110), "exactly the value does not trip it (the phone uses >)")
        XCTAssertFalse(met(.fastDrop, 140, 120), "not below the trigger value")
        XCTAssertTrue(met(.fastDrop, 120, 109, gap: 309))
        XCTAssertFalse(met(.fastDrop, 120, 109, gap: 310), "the readings are 5 minutes 10 seconds apart or more")
        XCTAssertFalse(met(.fastDrop, 109, 120), "a rise is not a drop")
        XCTAssertTrue(met(.fastRise, 160, 171))
        XCTAssertFalse(met(.fastRise, 150, 160), "not above the trigger value")
        XCTAssertFalse(met(.fastRise, 171, 160))
        XCTAssertFalse(met(.low, 120, 100), "only the two rate alarms")
        XCTAssertFalse(met(.fastDrop, 120, 100, entry: DirectWatchAlertEntry(startMinute: 0, threshold: 10)), "no trigger value: an older phone schedule")
        // Rounded as the phone does: 120.4 -> 120 and 110.4 -> 110: exactly 10, not more.
        XCTAssertFalse(met(.fastDrop, 120.4, 110.4))
        XCTAssertTrue(met(.fastDrop, 120.6, 110.4), "121 - 110 = 11")
    }

    func testRateComparisonIsTheNewestReadingAtLeastFourMinutesOlderLikeThePhone() {
        let readings: [(measuredAt: Date, mgDl: Double)] = [(now.addingTimeInterval(-60), 101), (now.addingTimeInterval(-239), 102),
                                                            (now.addingTimeInterval(-240), 103), (now.addingTimeInterval(-600), 104)]
        XCTAssertEqual(DirectWatchAlertPolicy.rateComparisonReading(latestAt: now, readings: readings)?.mgDl, 103)
        XCTAssertNil(DirectWatchAlertPolicy.rateComparisonReading(latestAt: now, readings: [(now.addingTimeInterval(-100), 100)]))
        XCTAssertNil(DirectWatchAlertPolicy.rateComparisonReading(latestAt: now, readings: []))
    }

    /// The phone's own AlertKind.alertNeeded and the Watch's rateConditionMet on the same two readings,
    /// in mg/dL and mmol/L, over a grid of values, changes, trigger values and reading gaps.
    func testWatchFastDropAndRiseMatchThePhoneForTheSameReadings() throws {
        let core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let context = core.mainManagedObjectContext
        let oldState = LatestReadingSmoothing.liveState
        let oldUnit = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        defer {
            LatestReadingSmoothing.liveState = oldState
            UserDefaults.standard.bloodGlucoseUnitIsMgDl = oldUnit
        }
        // The Watch has no live smoothing: compare the readings as stored.
        LatestReadingSmoothing.liveState = nil
        let alertType = AlertType(enabled: true, name: "Split rate test", overrideMute: false, snooze: false, snoozePeriod: 0,
                                  vibrate: false, soundName: nil, alertEntries: nil, nsManagedObjectContext: context)
        func bg(_ value: Double, at date: Date) -> BgReading {
            let reading = BgReading(timeStamp: date, sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: context)
            reading.calculatedValue = value
            return reading
        }
        var compared = 0
        for mgDl in [true, false] {
            UserDefaults.standard.bloodGlucoseUnitIsMgDl = mgDl
            for (kind, alert) in [(AlertKind.fastdrop, Alert.fastDrop), (.fastrise, .fastRise)] {
                for delta in [10, 15] {
                    for trigger in [120, 160] {
                        let entry = AlertEntry(isDisabled: false, value: delta, triggerValue: trigger, alertKind: kind, start: 0,
                                               alertType: alertType, nsManagedObjectContext: context)
                        let watchEntry = DirectWatchAlertEntry(startMinute: 0, threshold: Double(delta), phoneEnabled: true, triggerValue: Double(trigger))
                        for previousValue in stride(from: 100.0, through: 180.0, by: 7.3) {
                            for change in [-16.4, -15.5, -10.6, -10.4, -9.0, 0, 9.0, 10.4, 10.6, 15.5, 16.4] {
                                for gap in [240.0, 300.0, 309.0, 310.0, 330.0] {
                                    let latestValue = previousValue + change
                                    let latest = bg(latestValue, at: now)
                                    let previous = bg(previousValue, at: now.addingTimeInterval(-gap))
                                    let phone = kind.alertNeeded(currentAlertEntry: entry, nextAlertEntry: nil, lastBgReading: latest, previous,
                                                                 lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded
                                    let watch = DirectWatchAlertPolicy.rateConditionMet(alert, latest: latestValue, latestAt: now,
                                                                                        previous: previousValue, previousAt: now.addingTimeInterval(-gap),
                                                                                        entry: watchEntry, isMgDl: mgDl)
                                    XCTAssertEqual(watch, phone, "\(kind) mgDl=\(mgDl) delta=\(delta) trigger=\(trigger) \(previousValue)->\(latestValue) gap=\(gap)")
                                    compared += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(compared, 1000)
        withExtendedLifetime(core) {}
    }

    func testSplitAlertFollowsThePhoneOrderOfAlertGroups() {
        let entries: [Alert: DirectWatchAlertEntry] = [
            .urgentLow: DirectWatchAlertEntry(startMinute: 0, threshold: 55), .low: DirectWatchAlertEntry(startMinute: 0, threshold: 70),
            .high: DirectWatchAlertEntry(startMinute: 0, threshold: 180), .urgentHigh: DirectWatchAlertEntry(startMinute: 0, threshold: 250),
            .fastDrop: rateEntry(10, trigger: 120), .fastRise: rateEntry(10, trigger: 160)
        ]
        func alert(_ previous: Double, _ latest: Double, last: [Alert: Date] = [:], snoozed: Set<Alert> = [],
                   disabled: Set<Alert> = []) -> Alert? {
            DirectWatchAlertPolicy.splitAlert(value: latest, measuredAt: now, now: now,
                                              previous: (measuredAt: now.addingTimeInterval(-300), mgDl: previous),
                                              entries: entries, enabled: { !disabled.contains($0) }, lastRaised: last,
                                              isSnoozed: { snoozed.contains($0) })
        }
        XCTAssertEqual(alert(80, 65), .fastDrop, "Fast Drop is checked before Low")
        XCTAssertEqual(alert(80, 65, last: [.fastDrop: now.addingTimeInterval(-60)]), .low, "Fast Drop cooling down: the next group")
        XCTAssertEqual(alert(80, 65, snoozed: [.fastDrop]), .low)
        XCTAssertEqual(alert(80, 65, disabled: [.fastDrop]), .low)
        XCTAssertEqual(alert(100, 95), nil)
        XCTAssertEqual(alert(170, 190), .fastRise, "Fast Rise is checked before High")
        XCTAssertEqual(alert(170, 190, last: [.fastRise: now.addingTimeInterval(-60)]), .high)
        XCTAssertEqual(alert(240, 260), .fastRise, "Fast Rise before Urgent High, as on the phone")
        XCTAssertEqual(alert(255, 260), .urgentHigh)
        XCTAssertEqual(alert(130, 125), nil, "a 5 mg/dL change trips nothing")
        XCTAssertEqual(alert(80, 65, last: [.fastDrop: now.addingTimeInterval(-DirectWatchAlertPolicy.splitRepeatInterval)]), .fastDrop,
                       "repeats on the next reading, like the other Split alarms")
        XCTAssertNil(DirectWatchAlertPolicy.splitAlert(value: 65, measuredAt: now.addingTimeInterval(-8 * 60), now: now,
                                                       previous: (measuredAt: now.addingTimeInterval(-13 * 60), mgDl: 80),
                                                       entries: entries, enabled: { _ in true }, lastRaised: [:]),
                     "a delayed reading never alarms")
        XCTAssertEqual(DirectWatchAlertPolicy.splitAlert(value: 65, measuredAt: now, now: now, previous: nil, entries: entries,
                                                         enabled: { _ in true }, lastRaised: [:]), .low,
                       "no reading to compare with: no rate alarm, the thresholds still work")
    }

    func testConfigurationCarriesRateAndMissedReadingSchedulesAndOlderPayloadsStillDecode() throws {
        var configuration = DirectWatchConfiguration(transmitterID: "8JHN24", slot: 2, isAnubis: true, sensorStartDate: now,
                                                     isMgDl: true, low: 70, high: 180)
        configuration.fastDropSchedule = [rateEntry(10, trigger: 120)]
        configuration.fastRiseSchedule = [rateEntry(12, trigger: 160, enabled: false)]
        configuration.missedReadingSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 30, phoneEnabled: true)]
        let decoded = try JSONDecoder().decode(DirectWatchConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(decoded, configuration)
        XCTAssertEqual(decoded.fastDropSchedule?.first?.triggerValue, 120)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        for key in ["fastDropSchedule", "fastRiseSchedule", "missedReadingSchedule"] { legacy.removeValue(forKey: key) }
        let old = try JSONDecoder().decode(DirectWatchConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.fastDropSchedule)
        XCTAssertNil(old.missedReadingSchedule)
    }

    func testWatchStatusListsTheKindsItRaisesAndOlderWatchesMeanTheFourThresholds() throws {
        let older = status()
        XCTAssertEqual(older.supportedSplitAlerts, Alert.thresholdAlerts)
        var newer = status()
        newer.splitAlerts = Alert.allCases.map(\.rawValue) + ["somethingLater"]
        XCTAssertEqual(newer.supportedSplitAlerts, allKinds, "unknown kinds from a later build are ignored")
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchAlarmStatus.self, from: JSONEncoder().encode(newer)), newer)
        XCTAssertFalse(newer.sameReport(as: older), "a Watch update that adds kinds is reported to the phone")
        XCTAssertEqual(newer.refreshed(batteryState: .unplugged, splitMode: true, at: now).splitAlerts, newer.splitAlerts)
    }

    func testPhoneOffersFastDropAndRiseOnlyToAWatchThatRaisesThem() throws {
        let harness = try makeHarness()
        for alert in [Alert.fastDrop, .fastRise] {
            XCTAssertFalse(offer(harness, alert: alert) {}, "an older Watch build does not raise \(alert): the phone sounds")
        }
        harness.link.link = .init(reachableNow: false, capability: .able, splitAlerts: allKinds)
        var fired = 0
        XCTAssertTrue(offer(harness, alert: .fastDrop) { fired += 1 })
        XCTAssertTrue(harness.center.added.contains { $0.identifier == SplitWatchAlarmCoordinator.backstopIdentifier(for: .fastDrop) })
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "the same escalation as the glucose alarms")
        XCTAssertFalse(harness.coordinator.offerToWatch(alert: .missedReading, readingAt: reading(harness), title: "", body: "",
                                                        backstopContent: UNMutableNotificationContent(), firePhone: {}),
                       "Missed Reading is planned, never offered as an immediate alarm")
    }

    // MARK: - Missed Reading in Split

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testWatchMissedReadingIsDueTheAlarmMinutesAfterItsOwnLastReadingAndRepeats() {
        let schedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 30, phoneEnabled: true)]
        let times = DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: now, schedule: schedule, snoozedUntil: nil, rearmAt: nil,
                                                                   now: now, calendar: utc)
        XCTAssertEqual(times, [now.addingTimeInterval(1800), now.addingTimeInterval(3600), now.addingTimeInterval(5400)])
        let later = DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: now, schedule: schedule, snoozedUntil: nil, rearmAt: nil,
                                                                   now: now.addingTimeInterval(1800), calendar: utc)
        XCTAssertEqual(later.first, now.addingTimeInterval(3600), "a time already past went off: the next repeat, never one in the past")
        XCTAssertEqual(DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: now, schedule: [DirectWatchAlertEntry(startMinute: 0, threshold: 30, phoneEnabled: false)],
                                                                      snoozedUntil: nil, rearmAt: nil, now: now, calendar: utc), [], "off on the phone")
        XCTAssertEqual(DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: now, schedule: nil, snoozedUntil: nil, rearmAt: nil,
                                                                      now: now, calendar: utc), [], "an older phone build sends no schedule")
    }

    func testWatchMissedReadingFollowsSnoozeReArmAndThePhonePeriods() {
        let schedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 30, phoneEnabled: true)]
        func first(snoozed: Date? = nil, rearm: Date? = nil, schedule: [DirectWatchAlertEntry]) -> Date? {
            DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: now, schedule: schedule, snoozedUntil: snoozed, rearmAt: rearm,
                                                           now: now.addingTimeInterval(60), calendar: utc).first
        }
        XCTAssertEqual(first(snoozed: now.addingTimeInterval(3600), schedule: schedule), now.addingTimeInterval(3600))
        XCTAssertEqual(first(rearm: now.addingTimeInterval(2100), schedule: schedule), now.addingTimeInterval(2100))
        XCTAssertEqual(first(rearm: now.addingTimeInterval(-60), schedule: schedule), now.addingTimeInterval(1800),
                       "a re-arm from before the last reading belongs to an earlier gap")
        // now is 13:46 UTC. A period from 14:00 with Missed Reading off: the phone plans nothing for 14:16.
        let offAt14 = schedule + [DirectWatchAlertEntry(startMinute: 14 * 60, threshold: 30, phoneEnabled: false)]
        XCTAssertNil(first(schedule: offAt14))
        // A period from 14:00 with longer minutes: the phone uses them.
        let longerAt14 = schedule + [DirectWatchAlertEntry(startMinute: 14 * 60, threshold: 45, phoneEnabled: true)]
        XCTAssertEqual(first(schedule: longerAt14), now.addingTimeInterval(45 * 60))
        // Off now, on from 14:00 with 10 minutes: due at 14:00 at the earliest.
        let onFrom14 = [DirectWatchAlertEntry(startMinute: 0, threshold: 10, phoneEnabled: false),
                        DirectWatchAlertEntry(startMinute: 14 * 60, threshold: 10, phoneEnabled: true)]
        let fourteen = utc.startOfDay(for: now).addingTimeInterval(14 * 3600)
        XCTAssertEqual(first(schedule: onFrom14), fourteen)
    }

    func testMissedReadingResponsesAnswerOnlyFromItsDueTime() {
        let due = now
        XCTAssertTrue(Policy.missedReadingResponseAnswers(respondedAt: due, dueAt: due))
        XCTAssertTrue(Policy.missedReadingResponseAnswers(respondedAt: due.addingTimeInterval(-90), dueAt: due),
                      "the Watch's last reading can be seconds older than the phone's")
        XCTAssertFalse(Policy.missedReadingResponseAnswers(respondedAt: due.addingTimeInterval(-5 * 60), dueAt: due),
                       "a response to the previous Missed Reading of the same gap never answers the next")
        XCTAssertFalse(Policy.responseAnswers(.missedReading, respondedAt: due.addingTimeInterval(-5 * 60), responseReadingAt: now,
                                              episodeStart: due, episodeReadingAt: now),
                       "the same last reading is not enough for Missed Reading")
        XCTAssertTrue(Policy.responseAnswers(.low, respondedAt: due.addingTimeInterval(-5 * 60), responseReadingAt: now,
                                             episodeStart: due, episodeReadingAt: now))
    }

    /// The safety property for Missed Reading: whatever the mode, the Watch's state and its build,
    /// and at whatever time the phone looks, the phone either schedules its own Missed Reading for the
    /// due time (as in Traditional mode), or waits for the Watch only while an able Watch raises it,
    /// and sounds by the escalation time unless the user responded.
    func testMissedReadingIsNeverSilentOnBothDevices() {
        let delay: TimeInterval = 5 * 60
        let due = now.addingTimeInterval(30 * 60)
        let capabilities: [Policy.WatchCapability] = [.able, .notConfigured, .noStatus, .notificationsOff(authorization: "denied"),
                                                      .splitNotConfirmed, .notCollecting(lastHeard: nil), .onCharger, .statusStale(at: now)]
        for mode in WatchAlarmMode.allCases {
            for raises in [false, true] {
                for capability in capabilities {
                    for planAt in [now, due, due.addingTimeInterval(delay - 1), due.addingTimeInterval(delay)] {
                        let plan = Policy.missedReadingPlan(mode: mode, watchRaisesMissedReading: raises, capability: capability,
                                                            dueAt: due, delay: delay, now: planAt)
                        let label = "mode=\(mode) raises=\(raises) capability=\(capability) planAt=\(planAt.timeIntervalSince(now))"
                        guard case .watchFirst(let escalateAt) = plan else { continue }
                        XCTAssertTrue(mode == .split && raises && capability == .able, label)
                        XCTAssertEqual(escalateAt, due.addingTimeInterval(delay), label)
                        // While waiting: the phone sounds at the escalation time, or at once (never before
                        // the due time) when the Watch can no longer alarm.
                        for checkAt in [now, due.addingTimeInterval(-1), due, escalateAt.addingTimeInterval(-1), escalateAt, escalateAt.addingTimeInterval(600)] {
                            for able in [false, true] {
                                let phoneAt = Policy.missedReadingPhoneTime(dueAt: due, delay: delay, watchAble: able, answered: false, now: checkAt)
                                if !able { XCTAssertEqual(phoneAt, max(due, checkAt), label) }
                                if checkAt >= escalateAt { XCTAssertEqual(phoneAt, checkAt, label) }
                                if able && checkAt < escalateAt { XCTAssertNil(phoneAt, "the Watch raises it: \(label)") }
                                XCTAssertNil(Policy.missedReadingPhoneTime(dueAt: due, delay: delay, watchAble: able, answered: true, now: checkAt))
                            }
                        }
                    }
                }
            }
        }
        // Every non-Split, non-able or older-Watch case schedules the phone's own Missed Reading.
        XCTAssertEqual(Policy.missedReadingPlan(mode: .traditional, watchRaisesMissedReading: true, capability: .able, dueAt: due, delay: delay, now: now), .phoneAtDue)
        XCTAssertEqual(Policy.missedReadingPlan(mode: .split, watchRaisesMissedReading: false, capability: .able, dueAt: due, delay: delay, now: now), .phoneAtDue)
        XCTAssertEqual(Policy.missedReadingPlan(mode: .split, watchRaisesMissedReading: true, capability: .notCollecting(lastHeard: now),
                                                dueAt: due, delay: delay, now: now), .phoneAtDue, "no Watch reading or contact for 10 minutes")
        XCTAssertEqual(Policy.missedReadingPlan(mode: .split, watchRaisesMissedReading: true, capability: .able, dueAt: due, delay: delay,
                                                now: due.addingTimeInterval(delay)), .phoneAtDue, "already past its escalation time")
    }

    private func offerMissed(_ harness: Harness, dueIn: TimeInterval = 30 * 60, fired: @escaping () -> Void) -> Bool {
        harness.coordinator.offerMissedReadingToWatch(dueAt: harness.clock.date.addingTimeInterval(dueIn), readingAt: reading(harness),
                                                      backstopContent: UNMutableNotificationContent(), firePhone: fired)
    }

    private func missedHarness(mode: WatchAlarmMode = .split, capability: Policy.WatchCapability = .able) throws -> Harness {
        let harness = try makeHarness(mode: mode, capability: capability)
        harness.link.link = .init(reachableNow: false, capability: capability, splitAlerts: allKinds)
        return harness
    }

    func testMissedReadingWithAnAbleWatchWaitsBehindABackstopAfterItsDueTime() throws {
        let harness = try missedHarness()
        var fired = 0
        XCTAssertTrue(offerMissed(harness) { fired += 1 })
        let backstop = try XCTUnwrap(harness.center.added.first)
        XCTAssertEqual(backstop.identifier, SplitWatchAlarmCoordinator.backstopIdentifier(for: .missedReading))
        let trigger = try XCTUnwrap(backstop.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(trigger.timeInterval, 30 * 60 + 5 * 60 + Policy.backstopGrace, accuracy: 0.5,
                       "the OS backstop goes off even if iOS suspends or ends the app")
        XCTAssertTrue(harness.coordinator.isWaiting(.missedReading))
        harness.clock.date = harness.clock.date.addingTimeInterval(30 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0, "due: the Watch raises it, the phone waits")
        harness.clock.date = harness.clock.date.addingTimeInterval(5 * 60 - 1)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        harness.clock.date = harness.clock.date.addingTimeInterval(1)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "nobody answered by the escalation time: the phone sounds")
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "once")
        XCTAssertFalse(harness.coordinator.isWaiting(.missedReading))
    }

    func testMissedReadingSoundsOnThePhoneAsTodayWhenTheWatchCannotRaiseIt() throws {
        for capability: Policy.WatchCapability in [.notCollecting(lastHeard: nil), .notConfigured, .noStatus, .onCharger,
                                                   .notificationsOff(authorization: "denied"), .splitNotConfirmed, .statusStale(at: now)] {
            let harness = try missedHarness(capability: capability)
            XCTAssertFalse(offerMissed(harness) { XCTFail("the caller schedules the phone's own Missed Reading") }, "\(capability)")
            XCTAssertTrue(harness.center.added.isEmpty, "no backstop and no wait: \(capability)")
        }
        let traditional = try missedHarness(mode: .traditional)
        XCTAssertFalse(offerMissed(traditional) {})
        let olderWatch = try makeHarness()
        XCTAssertFalse(offerMissed(olderWatch) {}, "a Watch build that does not list Missed Reading")
        XCTAssertTrue(olderWatch.center.added.isEmpty)
    }

    func testWatchThatStopsBeingAbleBeforeTheDueTimeHandsMissedReadingBackToThePhone() throws {
        let harness = try missedHarness()
        var fired = 0
        XCTAssertTrue(offerMissed(harness) { fired += 1 })
        harness.clock.date = harness.clock.date.addingTimeInterval(11 * 60)
        harness.link.link = .init(reachableNow: false, capability: .notCollecting(lastHeard: now), splitAlerts: allKinds)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "the phone takes it back at once; AlertManager then schedules it for its due time")
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .missedReading)))
        XCTAssertFalse(harness.coordinator.isWaiting(.missedReading))
    }

    func testMissedReadingAnsweredOnTheWatchAfterItsDueTimeEndsTheWait() throws {
        let harness = try missedHarness()
        var fired = 0
        XCTAssertTrue(offerMissed(harness) { fired += 1 })
        let due = harness.clock.date.addingTimeInterval(30 * 60)
        XCTAssertFalse(harness.coordinator.userResponded(.missedReading, respondedAt: due.addingTimeInterval(-10 * 60), readingAt: reading(harness)),
                       "a response from before it was due (an earlier Missed Reading) does not answer it")
        XCTAssertTrue(harness.coordinator.isWaiting(.missedReading))
        XCTAssertTrue(harness.coordinator.userResponded(.missedReading, respondedAt: due.addingTimeInterval(30), readingAt: reading(harness)))
        harness.clock.date = due.addingTimeInterval(3600)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 0)
        XCTAssertTrue(harness.center.removedPending.contains(SplitWatchAlarmCoordinator.backstopIdentifier(for: .missedReading)))
    }

    func testNewReadingOrANewPlanEndsTheMissedReadingWaitWithoutSound() throws {
        let harness = try missedHarness()
        var fired = 0
        XCTAssertTrue(offerMissed(harness) { fired += 1 })
        harness.coordinator.cancelMissedReading()
        XCTAssertFalse(harness.coordinator.isWaiting(.missedReading))
        XCTAssertTrue(offerMissed(harness) { fired += 1 })
        XCTAssertTrue(offerMissed(harness, dueIn: 5 * 60) { fired += 1 }, "a snooze or new reading replaces the plan")
        harness.clock.date = harness.clock.date.addingTimeInterval(10 * 60)
        harness.coordinator.escalateOverdue()
        XCTAssertEqual(fired, 1, "only the newest plan escalates")
    }

    func testWatchResponseToMissedReadingPlansItAgainInFiveMinutesLikeThePhoneDismiss() throws {
        let core = CoreDataManager(inMemoryModelName: "xdrip")
        let manager = AlertManager(coreDataManager: core, soundPlayer: nil, notificationCenter: NotificationCenterSpy())
        let harness = try missedHarness()
        manager.splitWatchAlarms = harness.coordinator
        XCTAssertTrue(offerMissed(harness, dueIn: 0) {})
        manager.receiveWatchAlarmAck(DirectWatchSplitAlarmAck(alarmID: nil, alert: .missedReading, snoozed: false,
                                                              at: harness.clock.date.addingTimeInterval(-15 * 60), readingAt: reading(harness)))
        XCTAssertFalse(manager.getSnoozeParameters(alertKind: .missedreading).getSnoozeValue().isSnoozed, "a stale response changes nothing")
        manager.receiveWatchAlarmAck(DirectWatchSplitAlarmAck(alarmID: nil, alert: .missedReading, snoozed: false,
                                                              at: harness.clock.date.addingTimeInterval(20), readingAt: reading(harness)))
        XCTAssertTrue(manager.getSnoozeParameters(alertKind: .missedreading).getSnoozeValue().isSnoozed)
        XCTAssertEqual(manager.getSnoozeParameters(alertKind: .missedreading).snoozePeriodInMinutes, 5)
        withExtendedLifetime(core) {}
    }

    func testSnoozesGoToTheWatchOnlyForKindsItKnows() throws {
        let core = CoreDataManager(inMemoryModelName: "xdrip")
        let manager = AlertManager(coreDataManager: core, soundPlayer: nil, notificationCenter: NotificationCenterSpy())
        let harness = try makeHarness()
        manager.splitWatchAlarms = harness.coordinator
        manager.snooze(alertKind: .fastdrop, snoozePeriodInMinutes: 30, response: nil)
        manager.snooze(alertKind: .low, snoozePeriodInMinutes: 30, response: nil)
        XCTAssertNil(manager.watchAlarmSnoozes().until[.fastDrop], "an older Watch build could not decode it")
        XCTAssertNotNil(manager.watchAlarmSnoozes().until[.low])
        harness.link.link = .init(reachableNow: false, capability: .able, splitAlerts: allKinds)
        XCTAssertNotNil(manager.watchAlarmSnoozes().until[.fastDrop])
        withExtendedLifetime(core) {}
    }

    func testNewKindsHaveTheirOwnWatchNotificationKinds() {
        XCTAssertEqual(WatchAlarmNotifications.kind(for: .fastDrop), "directWatch.fastDrop")
        XCTAssertEqual(WatchAlarmNotifications.kind(for: .missedReading), "directWatch.missedReading")
        XCTAssertFalse(WatchAlarmNotifications.belongs("directWatch.missed", to: WatchAlarmNotifications.kind(for: .missedReading)),
                       "the Watch's own Traditional missed-reading notification stays separate")
        let posting = WatchAlarmNotifications.Posting(kind: WatchAlarmNotifications.kind(for: .missedReading), token: "1000-2800")
        XCTAssertEqual(WatchAlarmNotifications.Posting(postingID: posting.id), posting)
        XCTAssertEqual(Alert(rawValue: "missedReading"), .missedReading)
        XCTAssertEqual(Alert.allCases.prefix(4), [.urgentLow, .low, .high, .urgentHigh], "raw values cross WatchConnectivity: new cases only at the end")
    }
}

// MARK: - The reading on High, Low, Very High and Very Low notifications

extension SplitWatchAlarmTests {
    private typealias Text = GlucoseAlarmNotificationText
    private var urgent: String { "\u{203C}\u{FE0F}" }

    func testPhoneLowTitleAndBodyCarryReadingUnitAndTrendInMgDl() {
        let text = AlertKind.low.glucoseNotificationText(valueText: "62", isMgDl: true, trendArrow: "\u{2198}")
        XCTAssertEqual(text?.title, "62 mg/dL \u{2198} \u{00B7} " + Texts_Alerts.lowAlertTitle.uppercased())
        XCTAssertEqual(text?.body, "62 mg/dL \u{2198}")
    }

    func testPhoneVeryLowTitleKeepsUrgentPrefixInMgDl() {
        let text = AlertKind.verylow.glucoseNotificationText(valueText: "48", isMgDl: true, trendArrow: "\u{2193}")
        XCTAssertEqual(text?.title, urgent + " 48 mg/dL \u{2193} \u{00B7} " + Texts_Alerts.veryLowAlertTitle.uppercased())
        XCTAssertEqual(text?.body, "48 mg/dL \u{2193}")
    }

    func testPhoneHighTitleAndBodyInMmol() {
        let text = AlertKind.high.glucoseNotificationText(valueText: "13.9", isMgDl: false, trendArrow: "\u{2197}")
        XCTAssertEqual(text?.title, "13.9 mmol/L \u{2197} \u{00B7} " + Texts_Alerts.highAlertTitle.uppercased())
        XCTAssertEqual(text?.body, "13.9 mmol/L \u{2197}")
    }

    func testPhoneVeryHighTitleAndBodyInMmol() {
        let text = AlertKind.veryhigh.glucoseNotificationText(valueText: "22.2", isMgDl: false, trendArrow: "\u{2191}\u{2191}")
        XCTAssertEqual(text?.title, urgent + " 22.2 mmol/L \u{2191}\u{2191} \u{00B7} " + Texts_Alerts.veryHighAlertTitle.uppercased())
        XCTAssertEqual(text?.body, "22.2 mmol/L \u{2191}\u{2191}")
    }

    func testPhoneAllFourKindsInBothUnitsStartWithTheReading() {
        for kind in [AlertKind.low, .verylow, .high, .veryhigh] {
            for (value, isMgDl, unit) in [("62", true, "mg/dL"), ("3.4", false, "mmol/L")] {
                guard let text = kind.glucoseNotificationText(valueText: value, isMgDl: isMgDl, trendArrow: "\u{2192}") else {
                    return XCTFail("\(kind) has no glucose text")
                }
                let expectedPrefix = kind.isUrgentGlucoseThreshold ? urgent + " " : ""
                XCTAssertTrue(text.title.hasPrefix(expectedPrefix + "\(value) \(unit) \u{2192} \u{00B7} "), "\(kind) \(unit): \(text.title)")
                XCTAssertEqual(text.body, "\(value) \(unit) \u{2192}")
            }
        }
    }

    func testPhoneMissingTrendLeavesNoArrowOrStraySpace() {
        for arrow in [nil, "", " "] as [String?] {
            let text = AlertKind.low.glucoseNotificationText(valueText: "62", isMgDl: true, trendArrow: arrow)
            XCTAssertEqual(text?.title, "62 mg/dL \u{00B7} " + Texts_Alerts.lowAlertTitle.uppercased())
            XCTAssertEqual(text?.body, "62 mg/dL")
        }
        let mmol = AlertKind.veryhigh.glucoseNotificationText(valueText: "22.2", isMgDl: false, trendArrow: nil)
        XCTAssertEqual(mmol?.body, "22.2 mmol/L")
        XCTAssertEqual(mmol?.title, urgent + " 22.2 mmol/L \u{00B7} " + Texts_Alerts.veryHighAlertTitle.uppercased())
    }

    func testPhoneOtherKindsKeepTheirExistingText() {
        for kind in AlertKind.allCases where ![.low, .verylow, .high, .veryhigh].contains(kind) {
            XCTAssertNil(kind.glucoseNotificationText(valueText: "62", isMgDl: true, trendArrow: "\u{2192}"), "\(kind)")
        }
    }

    func testWatchValueTextMatchesEarlierWatchFormat() {
        XCTAssertEqual(Text.valueText(mgDl: 61.6, isMgDl: true), "62")
        XCTAssertEqual(Text.valueText(mgDl: 62, isMgDl: false), "3.4")
        XCTAssertEqual(Text.reading(valueText: Text.valueText(mgDl: 250, isMgDl: false), isMgDl: false, trendArrow: nil), "13.9 mmol/L")
        XCTAssertEqual(Text.title(reading: "48 mg/dL \u{2193}", name: "xDrip: urgent low glucose"), "48 mg/dL \u{2193} \u{00B7} xDrip: urgent low glucose")
        XCTAssertEqual(Text.title(reading: "48 mg/dL", name: ""), "48 mg/dL")
    }

    func testTrendArrowUsesBgReadingThresholds() {
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: -4), "\u{2193}\u{2193}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: -3.5), "\u{2193}\u{2193}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: -2.5), "\u{2193}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: -1.5), "\u{2198}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: 0), "\u{2192}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: 1.5), "\u{2197}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: 3), "\u{2191}")
        XCTAssertEqual(Text.trendArrow(mgDlPerMinute: 4), "\u{2191}\u{2191}")
        XCTAssertNil(Text.trendArrow(mgDlPerMinute: .nan))
    }

    func testWatchTrendNeedsARecentEarlierReading() {
        XCTAssertEqual(Text.trendArrow(latest: 62, latestAt: now, previous: 72, previousAt: now.addingTimeInterval(-300)), "\u{2193}")
        XCTAssertEqual(Text.trendArrow(latest: 62, latestAt: now, previous: 60, previousAt: now.addingTimeInterval(-300)), "\u{2192}")
        XCTAssertNil(Text.trendArrow(latest: 62, latestAt: now, previous: nil, previousAt: nil))
        XCTAssertNil(Text.trendArrow(latest: 62, latestAt: now, previous: 90, previousAt: now.addingTimeInterval(-16 * 60)))
        XCTAssertNil(Text.trendArrow(latest: 62, latestAt: now, previous: 90, previousAt: now.addingTimeInterval(60)))
    }

    func testNotificationImageDrawsForBothSeveritiesAndWithoutTrend() throws {
        for (value, unit, arrow, urgent) in [("48", "mg/dL", "\u{2193}" as String?, true), ("13.9", "mmol/L", nil, false), ("400", "mg/dL", "\u{2191}\u{2191}", true)] {
            let data = try XCTUnwrap(GlucoseAlarmNotificationImage.pngData(valueText: value, unit: unit, trendArrow: arrow, urgent: urgent))
            let image = try XCTUnwrap(UIImage(data: data))
            XCTAssertEqual(image.size, GlucoseAlarmNotificationImage.size)
        }
        XCTAssertNil(GlucoseAlarmNotificationImage.pngData(valueText: " ", unit: "mg/dL", trendArrow: nil, urgent: false))
    }
}
