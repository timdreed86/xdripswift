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

    func testWatchAlarmSoundFollowsThePhoneAlarmType() {
        typealias Sound = DirectWatchAlarmSound
        XCTAssertEqual(Sound.watchFile(phoneFile: "Emergency_Alarm.caf", alert: .low), "Emergency_Alarm.caf", "a bundled sound is used as is")
        XCTAssertEqual(Sound.watchFile(phoneFile: nil, alert: .low), "xdripalert.aif", "iOS default on the phone: the xDrip alarm")
        XCTAssertNil(Sound.watchFile(phoneFile: "", alert: .urgentLow), "no phone sound: the Watch default, never silent")
        XCTAssertEqual(Sound.watchFile(phoneFile: "Tornado_Siren.caf", alert: .high), "Emergency_Alarm.caf")
        XCTAssertEqual(Sound.watchFile(phoneFile: "Siri_Urgent_Low_Glucose.caf", alert: .urgentLow), "Siri_Alert_Urgent_Low_Glucose.caf")
        XCTAssertEqual(Sound.watchFile(phoneFile: "Chimes_Glassy.caf", alert: .low), "shortlow1.caf")
        XCTAssertEqual(Sound.watchFile(phoneFile: "Chimes_Glassy.caf", alert: .urgentHigh), "Alarm_Buzzer.caf")
        for alert in DirectWatchAlertPolicy.GlucoseAlert.allCases {
            for file in ConstantsSounds.allSoundsBySoundNameAndFileName().fileNames {
                if let mapped = Sound.watchFile(phoneFile: file, alert: alert) {
                    XCTAssertTrue(Sound.bundledFiles.contains(mapped), "\(file) maps to a file the Watch app carries")
                }
            }
        }
        // Every bundled file exists in the app bundle the tests run in (the same source files).
        for file in Sound.bundledFiles {
            XCTAssertNotNil(Bundle.main.url(forResource: file, withExtension: nil), file)
        }
        XCTAssertEqual(AlertManager.soundFileName(forAlertTypeSoundName: nil), nil)
        XCTAssertEqual(AlertManager.soundFileName(forAlertTypeSoundName: ""), "")
        XCTAssertEqual(AlertManager.soundFileName(forAlertTypeSoundName: "Emergency Alarm"), "Emergency_Alarm.caf")
        XCTAssertEqual(AlertManager.soundFileName(forAlertTypeSoundName: "no such sound"), "xdripalert.aif")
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
        return Harness(coordinator: coordinator, center: center, clock: clock, box: box, link: link)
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
        XCTAssertEqual(test.notificationIdentifier, "splitWatchAlarm.test")
        for alert in DirectWatchAlertPolicy.GlucoseAlert.allCases {
            let real = DirectWatchSplitAlarm(id: UUID().uuidString, alert: alert, title: "", body: "", raisedAt: now)
            XCTAssertFalse(real.isTest)
            XCTAssertNotEqual(real.notificationIdentifier, test.notificationIdentifier, "a test never replaces a real alarm on the Watch")
            XCTAssertEqual(real.notificationIdentifier, "directWatch.\(alert.rawValue)", "a live copy replaces the Watch's own alarm, never doubles it")
        }
        XCTAssertTrue(DirectWatchSplitAlarmAck(alarmID: test.id, alert: test.alert, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: nil, alert: .high, snoozed: true, at: now).isTest)
        XCTAssertFalse(DirectWatchSplitAlarmAck(alarmID: UUID().uuidString, alert: .high, snoozed: true, at: now).isTest)
    }

    func testSendTestReportsTheWatchResultOnceWithNoBackstopInAnyMode() throws {
        for mode in WatchAlarmMode.allCases {
            for result: SplitWatchTestResult in [.delivered, .refused(reason: "authorizationStatus=denied"),
                                                 .notReachable(reason: "isReachable=false"), .failed(reason: "x")] {
                let harness = try makeHarness(mode: mode)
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
}
