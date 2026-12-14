//
//  BgReadingTrendTests.swift
//  xdripTests
//
//  Created by Paul Plant on 4/9/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
@testable import xdrip

final class BgReadingTrendTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var coreDataManager: CoreDataManager!

    override func setUp() {
        super.setUp()
        coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
    }

    override func tearDown() {
        coreDataManager = nil
        super.tearDown()
    }

    func testLatestReadingSmoothingReducesIsolatedSpikesAndDrops() {
        XCTAssertEqual(smoothedReading([100, 102, 104, 130]), 122, accuracy: 0.001)
        XCTAssertEqual(smoothedReading([100, 98, 96, 70]), 78, accuracy: 0.001)
        XCTAssertEqual(smoothedReading([100, 102, 104, 130, 108]), 108, accuracy: 0.001)
    }

    func testLatestReadingSmoothingToleratesFiveMinuteCadenceVariation() {
        for interval in [299.0, 301.0] {
            XCTAssertEqual(smoothedReading([98, 100, 102, 104, 130], interval: interval), 122)
            XCTAssertEqual(smoothedReading([98, 100, 102, 104, 130, 132], interval: interval), 132)
        }
    }

    func testLatestReadingSmoothingPassesTrendsAndConfirmedChangesThrough() {
        XCTAssertEqual(smoothedReading([100, 110, 120, 130]), 130)
        XCTAssertEqual(smoothedReading([100, 102, 104, 130, 132]), 132)
        XCTAssertEqual(smoothedReading([100, 98, 96, 70, 68]), 68)
        XCTAssertEqual(smoothedReading([100, 102, 104, 130], interval: 15 * 60), 130)
        XCTAssertEqual(smoothedReading(Array(repeating: 100, count: 12) + [130], interval: 60), 122)
    }

    func testLiveSmoothingPresetsLimitBothDirectionsAndPassSustainedChanges() {
        let expectations: [(LatestReadingSmoothing.Mode, Double, Double, Double)] = [
            (.off, 120, 80, 160),
            (.light, 117, 83, 156),
            (.medium, 114, 86, 152),
            (.strong, 112, 88, 152)
        ]
        for (mode, rise, drop, cappedRise) in expectations {
            XCTAssertEqual(smoothedReading([100, 100, 100, 120], mode: mode), rise, accuracy: 0.001)
            XCTAssertEqual(smoothedReading([100, 100, 100, 80], mode: mode), drop, accuracy: 0.001)
            XCTAssertEqual(smoothedReading([100, 100, 100, 160], mode: mode), cappedRise, accuracy: 0.001)
            XCTAssertEqual(smoothedReading([100, 102, 104, 130, 132], mode: mode), 132)
            XCTAssertEqual(smoothedReading([100, 98, 96, 70, 68], mode: mode), 68)
            XCTAssertEqual(smoothedReading([100, 102, 104, 130], interval: 900, mode: mode), 130)
        }
    }

    func testSmoothingKeepsLiveAndHistoricalValuesSeparate() {
        let current = reading(value: 130, secondsAgo: 0)
        let previous = reading(value: 106, secondsAgo: 300)
        current.adjustedValue = 128
        current.smoothedValue = 120
        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 122,
                                                 comparisonID: previous.id, comparisonValue: 106)
        previous.smoothedValue = 111

        XCTAssertEqual(current.calculatedValue, 130)
        XCTAssertEqual(current.finalValue, 122)
        XCTAssertEqual(current.historicalValue, 120)
        XCTAssertEqual(current.baselineValue, 128)
        XCTAssertEqual(current.previousLiveValue(for: previous), 106)
        let attributes = current.entity.attributesByName
        XCTAssertNil(attributes["latestSmoothedValue"])
        XCTAssertNil(attributes["livePreviousValue"])
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "latestReadingSmoothingState"))
    }

    func testGlucoseAlertsEvaluateTheDisplayedReading() {
        let current = reading(value: 70, secondsAgo: 0)
        let previous = reading(value: 100, secondsAgo: 300)
        let context = coreDataManager.mainManagedObjectContext
        let alertType = AlertType(enabled: true, name: "Smoothing test", overrideMute: false, snooze: false,
                                  snoozePeriod: 0, vibrate: false, soundName: nil, alertEntries: nil,
                                  nsManagedObjectContext: context)
        let low = AlertEntry(isDisabled: false, value: 75, triggerValue: 0, alertKind: .low, start: 0,
                             alertType: alertType, nsManagedObjectContext: context)
        let fastDrop = AlertEntry(isDisabled: false, value: 26, triggerValue: 90, alertKind: .fastdrop,
                                  start: 0, alertType: alertType, nsManagedObjectContext: context)

        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 78)
        XCTAssertFalse(AlertKind.low.alertNeeded(currentAlertEntry: low, nextAlertEntry: nil, lastBgReading: current,
                                                previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertFalse(AlertKind.fastdrop.alertNeeded(currentAlertEntry: fastDrop, nextAlertEntry: nil, lastBgReading: current,
                                                     previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)

        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 72)
        XCTAssertTrue(AlertKind.low.alertNeeded(currentAlertEntry: low, nextAlertEntry: nil, lastBgReading: current,
                                               previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertTrue(AlertKind.fastdrop.alertNeeded(currentAlertEntry: fastDrop, nextAlertEntry: nil, lastBgReading: current,
                                                    previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertEqual(current.calculatedValue, 70)
    }

    private func smoothedReading(_ values: [Double], interval: TimeInterval = 300, mode: LatestReadingSmoothing.Mode = .medium) -> Double {
        let samples = values.enumerated().map {
            LatestReadingSmoothing.Sample(date: now.addingTimeInterval(Double($0.offset) * interval), value: $0.element)
        }
        return LatestReadingSmoothing.value(for: samples[samples.count - 1], previous: Array(samples.dropLast()), mode: mode)
    }

    func testVeryRecentReadingUsesOlderTrendReading() {
        let current = reading(value: 101, secondsAgo: 0)
        let outOfTurnReading = reading(value: 98, secondsAgo: 20)
        let trendReading = reading(value: 97, secondsAgo: 5 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [outOfTurnReading, trendReading])
        current.calculatedValueSlope = slope
        current.hideSlope = hideSlope

        XCTAssertFalse(hideSlope)
        XCTAssertEqual(slope * 60_000, 0.8, accuracy: 0.001)
        XCTAssertEqual(current.slopeArrow(), "→")
    }

    func testTrendIsHiddenWhenOnlyVeryRecentReadingExists() {
        let current = reading(value: 101, secondsAgo: 0)
        let outOfTurnReading = reading(value: 98, secondsAgo: 20)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [outOfTurnReading])

        XCTAssertEqual(slope, 0)
        XCTAssertTrue(hideSlope)
    }

    func testNearestReadingWithEnoughElapsedTimeIsUsed() {
        let current = reading(value: 101, secondsAgo: 0)
        let olderReading = reading(value: 91, secondsAgo: 10 * 60)
        let nearestTrendReading = reading(value: 97, secondsAgo: 5 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [olderReading, nearestTrendReading])

        XCTAssertFalse(hideSlope)
        XCTAssertEqual(slope * 60_000, 0.8, accuracy: 0.001)
    }

    func testTrendIsHiddenAcrossLongReadingGap() {
        let current = reading(value: 101, secondsAgo: 0)
        let oldReading = reading(value: 97, secondsAgo: 22 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [oldReading])

        XCTAssertEqual(slope, 0)
        XCTAssertTrue(hideSlope)
    }

    private func reading(value: Double, secondsAgo: TimeInterval) -> BgReading {
        let bgReading = BgReading(timeStamp: now.addingTimeInterval(-secondsAgo), sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
        bgReading.calculatedValue = value
        return bgReading
    }
}

final class BgReadingDownstreamPolicyTests: XCTestCase {
    func testFirstAndNewerVisibleReadingsEnterDownstreamProcessing() {
        let first = Date(timeIntervalSince1970: 2_000_000_000)
        let next = first.addingTimeInterval(5 * 60)

        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: nil,
            currentVisibleReadingTimeStamp: first
        ))
        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: first,
            currentVisibleReadingTimeStamp: next
        ))
    }

    func testUnchangedOrHistoricalVisibleReadingDoesNotEnterDownstreamProcessing() {
        let current = Date(timeIntervalSince1970: 2_000_000_000)

        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: current
        ))
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: current.addingTimeInterval(-5 * 60)
        ))
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: nil
        ))
    }

    func testManualPostProcessingGateRemainsUnrestricted() {
        XCTAssertTrue(BgPostProcessingDownstreamGate.unrestricted.shouldProcess(currentVisibleReadingTimeStamp: nil))
    }

    func testSuppressedMinuteReadingsDoNotEnterDownstreamProcessing() {
        let coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let accessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        let firstTimeStamp = Date().addingTimeInterval(-6 * 60)
        let first = reading(timeStamp: firstTimeStamp, value: 100, coreDataManager: coreDataManager)
        coreDataManager.saveChanges()

        let previousVisibleTimeStamp = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(previousVisibleTimeStamp, first.timeStamp)

        for minute in 1..<5 {
            let suppressed = reading(
                timeStamp: firstTimeStamp.addingTimeInterval(Double(minute) * 60),
                value: 100,
                coreDataManager: coreDataManager
            )
            suppressed.isSuppressedByFiveMinuteCadence = true
        }
        coreDataManager.saveChanges()

        let visibleTimeStampAfterSuppressedReading = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(visibleTimeStampAfterSuppressedReading, first.timeStamp)
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: previousVisibleTimeStamp,
            currentVisibleReadingTimeStamp: visibleTimeStampAfterSuppressedReading
        ))

        let nextVisible = reading(timeStamp: firstTimeStamp.addingTimeInterval(5 * 60), value: 100, coreDataManager: coreDataManager)
        coreDataManager.saveChanges()

        let visibleTimeStampAfterNextVisibleReading = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(visibleTimeStampAfterNextVisibleReading, nextVisible.timeStamp)
        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: previousVisibleTimeStamp,
            currentVisibleReadingTimeStamp: visibleTimeStampAfterNextVisibleReading
        ))
    }

    private func reading(timeStamp: Date, value: Double, coreDataManager: CoreDataManager) -> BgReading {
        let reading = BgReading(
            timeStamp: timeStamp,
            sensor: nil,
            calibration: nil,
            rawData: value,
            deviceName: "downstream policy test",
            nsManagedObjectContext: coreDataManager.mainManagedObjectContext
        )
        reading.calculatedValue = value
        return reading
    }
}

/// Tim 2026-12-14: use the G6 transmitter's own trend arrow
final class DexcomTransmitterTrendTests: XCTestCase {
    private let now = Date()
    private var coreDataManager: CoreDataManager!

    override func setUp() {
        super.setUp()
        coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        DexcomTransmitterTrend.removeAll()
    }

    override func tearDown() {
        DexcomTransmitterTrend.removeAll()
        coreDataManager = nil
        super.tearDown()
    }

    // MARK: parsing byte 13

    func testG6GlucoseMessageParsesTrendByte() {
        XCTAssertEqual(g6Message(trendByte: 0x14)?.trendRate, 2.0)            // +20 tenths
        XCTAssertEqual(g6Message(trendByte: 0x05)?.trendRate, 0.5)
        XCTAssertEqual(g6Message(trendByte: 0xF1)?.trendRate, -1.5)           // -15 tenths
        XCTAssertEqual(g6Message(trendByte: 0xE2)?.trendRate, -3.0)           // -30 tenths
        XCTAssertNil(g6Message(trendByte: 0x7F)?.trendRate)                   // unknown
        XCTAssertNil(g6Message(trendByte: 0x80)?.trendRate)                   // Int8.min, treated as unknown
        XCTAssertEqual(g6Message(trendByte: 0x14)?.calculatedValue, 120)
        XCTAssertEqual(g6Message(trendByte: 0x14)?.algorithmStatus, .okay)
    }

    func testG5GlucoseMessageParsesTrendByte() {
        var bytes: [UInt8] = [0x31, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x78, 0x00, 0x06, 0xF6]
        XCTAssertEqual(GlucoseDataRxMessage(data: Data(bytes))?.trendRate, -1.0)
        bytes[13] = 0x7F
        XCTAssertNil(GlucoseDataRxMessage(data: Data(bytes))?.trendRate)
    }

    // MARK: rate to arrow, Dexcom limits

    func testRateMapsToDexcomArrowAtBoundaries() {
        let expectations: [(Double, String, String, Int)] = [
            (-4.0, "\u{2193}\u{2193}", "DoubleDown", 7),
            (-3.0, "\u{2193}\u{2193}", "DoubleDown", 7),   // xDrip alone would show ↓ (needs <= -3.5)
            (-2.9, "\u{2193}", "SingleDown", 6),
            (-2.0, "\u{2193}", "SingleDown", 6),
            (-1.9, "\u{2198}", "FortyFiveDown", 5),
            (-1.0, "\u{2198}", "FortyFiveDown", 5),
            (-0.9, "\u{2192}", "Flat", 4),
            (0.0, "\u{2192}", "Flat", 4),
            (0.9, "\u{2192}", "Flat", 4),
            (1.0, "\u{2197}", "FortyFiveUp", 3),          // xDrip alone would show → (flat up to and including 1)
            (1.9, "\u{2197}", "FortyFiveUp", 3),
            (2.0, "\u{2191}", "SingleUp", 2),             // xDrip alone would show ↗
            (2.9, "\u{2191}", "SingleUp", 2),
            (3.0, "\u{2191}\u{2191}", "DoubleUp", 1),     // xDrip alone would show ↑ (needs > 3.5)
            (3.4, "\u{2191}\u{2191}", "DoubleUp", 1),
            (5.0, "\u{2191}\u{2191}", "DoubleUp", 1)
        ]
        for (rate, arrow, name, ordinal) in expectations {
            let bgReading = reading(value: 120, secondsAgo: 0)
            DexcomTransmitterTrend.record(rate: rate, for: bgReading)
            XCTAssertEqual(bgReading.slopeArrow(), arrow, "rate \(rate)")
            XCTAssertEqual(bgReading.slopeName, name, "rate \(rate)")
            XCTAssertEqual(bgReading.slopeOrdinal(), ordinal, "rate \(rate)")
            XCTAssertFalse(bgReading.hideSlope)
            // the stored slope stays close to the transmitter's rate
            XCTAssertEqual(bgReading.calculatedValueSlope * 60_000, rate, accuracy: 0.51, "rate \(rate)")
        }
    }

    // MARK: recalculation and fallback

    func testRecalculationKeepsTransmitterTrend() {
        let previous = reading(value: 100, secondsAgo: 5 * 60)
        let current = reading(value: 100, secondsAgo: 0)
        DexcomTransmitterTrend.record(rate: 2.0, for: current)

        // xDrip's own calculation from the readings would be flat
        let (slope, hidden) = current.calculateSlope(lastBgReadings: [previous])
        XCTAssertFalse(hidden)
        XCTAssertEqual(BgReading.slopeOrdinal(slope: slope, hidden: hidden), 2)

        // also without any previous reading (first reading of a session)
        var noReadings = [BgReading]()
        NoCalibrator().findSlope(for: current, last2Readings: &noReadings)
        XCTAssertEqual(current.slopeArrow(), "\u{2191}")
        XCTAssertFalse(current.hideSlope)
    }

    func testReadingWithoutTransmitterTrendUsesXDripSlope() {
        let previous = reading(value: 100, secondsAgo: 5 * 60)
        let current = reading(value: 110, secondsAgo: 0)

        XCTAssertFalse(DexcomTransmitterTrend.apply(rate: nil, to: current, calibrator: NoCalibrator()))
        XCTAssertNil(current.transmitterTrendSlope)

        let (slope, hidden) = current.calculateSlope(lastBgReadings: [previous])
        XCTAssertFalse(hidden)
        XCTAssertEqual(slope * 60_000, 2.0, accuracy: 0.001)
    }

    func testNativeModeAppliesTransmitterTrend() {
        let previous = reading(value: 100, secondsAgo: 5 * 60)
        let current = reading(value: 100, secondsAgo: 0)

        XCTAssertTrue(DexcomTransmitterTrend.apply(rate: -2.5, to: current, calibrator: NoCalibrator()))
        var last = [previous]
        NoCalibrator().findSlope(for: current, last2Readings: &last)
        XCTAssertEqual(current.slopeArrow(), "\u{2193}")
    }

    func testNonNativeModeKeepsXDripSlope() {
        let previous = reading(value: 100, secondsAgo: 5 * 60)
        let current = reading(value: 100, secondsAgo: 0)

        XCTAssertFalse(DexcomTransmitterTrend.apply(rate: -2.5, to: current, calibrator: DexcomCalibrator()))
        XCTAssertNil(current.transmitterTrendSlope)

        var last = [previous]
        DexcomCalibrator().findSlope(for: current, last2Readings: &last)
        XCTAssertEqual(current.slopeArrow(), "\u{2192}")
    }

    private func g6Message(trendByte: UInt8) -> DexcomG6GlucoseDataRxMessage? {
        // opcode, status, sequence (4), timestamp (4), glucose 120 (2), algorithm state okay, trend, 2 more bytes
        let bytes: [UInt8] = [0x4F, 0x00, 0x01, 0x00, 0x00, 0x00, 0x2C, 0x01, 0x00, 0x00, 0x78, 0x00, 0x06, trendByte, 0x00, 0x00]
        return DexcomG6GlucoseDataRxMessage(data: Data(bytes), transmitterStartDate: now)
    }

    private func reading(value: Double, secondsAgo: TimeInterval) -> BgReading {
        let bgReading = BgReading(timeStamp: now.addingTimeInterval(-secondsAgo), sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
        bgReading.calculatedValue = value
        return bgReading
    }
}
