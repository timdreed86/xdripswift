import Foundation
import CoreData

public class BgReading: NSManagedObject {

    /// Retain every Watch receipt, including historical collection, for diagnosis.
    /// Only a live collection contributes to the shared-collector icon. Phone delivery
    /// can happen much later and must not turn a live Watch collection into backfill.
    func recordWatchCollection(at receivedAt: Date, collectedAt: Date? = nil, isBackfill: Bool = false) {
        if watchReceivedAt == nil { watchReceivedAt = receivedAt }
        // Older stores/payloads have no acquisition time. Do not invent one from sync time.
        if let collectedAt, watchCollectedAt == nil { watchCollectedAt = collectedAt }
        if !isBackfill {
            watchCollectedLive = true
            // The phone may have recovered this historical value before an offline
            // Watch delivered its live copy. Arrival order must not change the icon.
            if phoneCollectedLive?.boolValue == false {
                valueIsFromWatch = true
                backfilledAt = nil
            }
        } else if watchCollectedLive == nil {
            watchCollectedLive = false
        }
    }

    /// The caller has matched the same sensor cycle. Historical recovery must never
    /// relabel a run collected using only the Watch as simultaneous phone collection.
    /// A later live packet can still confirm participation, regardless of buffering.
    @discardableResult func recordPhoneCollection(isBackfill: Bool = false) -> Bool {
        guard !isBackfill else { return false }
        let changed = phoneCollectedLive?.boolValue != true || valueIsFromWatch
        phoneCollectedLive = true
        if valueIsFromWatch {
            valueIsFromWatch = false
            backfilledAt = nil
        }
        return changed
    }

    var wasAlsoCollectedByWatch: Bool {
        // Preserve legacy presentation when the old store has no live-path metadata.
        // New rows always record both flags, so backfill cannot imply live collection.
        !valueIsFromWatch && (phoneCollectedLive?.boolValue ?? true)
            && (watchCollectedLive?.boolValue ?? (watchReceivedAt != nil))
    }

    /// creates BgReading with given parameters.
    ///
    /// properties that are not in the parameter list get either value 0 or false (depending on type). id gets new value
    init(timeStamp: Date, sensor: Sensor?, calibration:Calibration?, rawData: Double, deviceName: String?, nsManagedObjectContext: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "BgReading", in: nsManagedObjectContext)!
        super.init(entity: entity, insertInto: nsManagedObjectContext)
        self.timeStamp = timeStamp
        self.sensor = sensor
        self.calibration = calibration
        self.rawData = rawData
        self.deviceName = deviceName
        self.backfilledAt = nil
        self.valueIsFromWatch = false
        self.watchReceivedAt = nil
        
        ageAdjustedRawValue = 0
        calibrationFlag = false
        calculatedValue = 0
        calculatedValueSlope = 0
        a = 0
        b = 0
        c = 0
        ra = 0
        rb = 0
        rc = 0 
        adjustedValue = nil
        smoothedValue = nil
        hideSlope = false
        id = UniqueId.createEventId()
    }

    private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?) {
        super.init(entity: entity, insertInto: context)
    }
    
    /// log the contents to a string
    public func log(_ indentation: String) -> String {
        var r:String = "bgreading = "
        r += "\n" + indentation + "timestamp = " + timeStamp.description + "\n"
        r += "\n" + indentation + "uniqueid = " + id
        r += "\n" + indentation + "a = " + a.description
        r += "\n" + indentation + "ageAdjustedRawValue = " + ageAdjustedRawValue.description
        r += "\n" + indentation + "backfilledAt = " + (backfilledAt?.description ?? "nil")
        r += "\n" + indentation + "b = " + b.description
        r += "\n" + indentation + "c = " + c.description
        r += "\n" + indentation + "calculatedValue = " + calculatedValue.description
        r += "\n" + indentation + "adjustedValue = " + (adjustedValue?.description ?? "nil")
        r += "\n" + indentation + "smoothedValue = " + (smoothedValue?.description ?? "nil")
        r += "\n" + indentation + "finalValue = " + finalValue.description
        r += "\n" + indentation + "calculatedValueSlope = " + calculatedValueSlope.description
        if let calibration = calibration {
            r += "\n" + indentation + "calibration = " + calibration.log("      ")
        }
        r += "\n" + indentation + "calibrationFlag = " + calibrationFlag.description
        r += "\n" + indentation + "hideSlope = " + hideSlope.description
        r += "\n" + indentation + "ra = " + ra.description
        r += "\n" + indentation + "rawData = " + rawData.description
        r += "\n" + indentation + "rb = " + rb.description
        r += "\n" + indentation + "rc = " + rc.description
        if let sensor = sensor {
            r += "\n" + indentation + "sensor = " + sensor.log(indentation: "      ")
        }
        return r
    }
    
    /// returns a string with an arrow representation of the slope
    func slopeArrow() -> String {
        let slope_by_minute = calculatedValueSlope * 60000
        if (slope_by_minute <= (-3.5)) {
            return "\u{2193}\u{2193}" // ↓↓
        } else if (slope_by_minute <= (-2)) {
            return "\u{2193}" // ↓
        } else if (slope_by_minute <= (-1)) {
            return "\u{2198}" // ↘
        } else if (slope_by_minute <= (1)) {
            return "\u{2192}" // →
        } else if (slope_by_minute <= (2)) {
            return "\u{2197}" // ↗
        } else if (slope_by_minute <= (3.5)) {
            return "\u{2191}" // ↑
        } else {
            return "\u{2191}\u{2191}" // ↑↑
        }
    }
    
    func slopeOrdinal() -> Int {
        Self.slopeOrdinal(slope: calculatedValueSlope, hidden: hideSlope)
    }

    static func slopeOrdinal(slope: Double, hidden: Bool) -> Int {
        let slope_by_minute = slope * 60000
        var ordinal = 0
        if !hidden {
            if (slope_by_minute <= (-3.5)) {
                ordinal = 7
            } else if (slope_by_minute <= (-2)) {
                ordinal = 6
            } else if (slope_by_minute <= (-1)) {
                ordinal = 5
            } else if (slope_by_minute <= (1)) {
                ordinal = 4
            } else if (slope_by_minute <= (2)) {
                ordinal = 3
            } else if (slope_by_minute <= (3.5)) {
                ordinal = 2
            } else {
                ordinal = 1
            }
        }
        return ordinal
    }
    
    /// creates string with bg value in correct unit or "HIGH" or "LOW", or other like ???
    func unitizedString(unitIsMgDl: Bool) -> String {
        var returnValue: String
        let value = finalValue
        
        if (value >= 400) {
            returnValue = Texts_Common.HIGH
        } else if (value >= 40) {
            returnValue = value.mgDlToMmolAndToString(mgDl: unitIsMgDl)
        } else if (value > 12) {
            returnValue = Texts_Common.LOW
        } else {
            switch(value) {
            case 0:
                returnValue = "??0"
                break
            case 1:
                returnValue = "?SN"
                break
            case 2:
                returnValue = "??2"
                break
            case 3:
                returnValue = "?NA"
                break
            case 5:
                returnValue = "?NC"
                break
            case 6:
                returnValue = "?CD"
                break
            case 9:
                returnValue = "?AD"
                break
            case 12:
                returnValue = "?RF"
                break
            default:
                returnValue = "???"
                break
            }
        }
        return returnValue
    }
    
    /// creates string with difference from previous reading and also unit
    func unitizedDeltaString(previousBgReading: BgReading?, showUnit: Bool, highGranularity: Bool, mgDl: Bool) -> String {
        
        guard let previousBgReading = previousBgReading else {
            return "???"
        }
        
        if timeStamp.timeIntervalSince(previousBgReading.timeStamp) > Double(ConstantsBGGraphBuilder.maxSlopeInMinutes * 60) {
            // don't show delta if there are not enough values or the values are more than 20 mintes apart
            return "???"
        }

        var previousValueInUserUnit = previousLiveValue(for: previousBgReading).mgDlToMmol(mgDl: mgDl)
        var actualValueInUserUnit = finalValue.mgDlToMmol(mgDl: mgDl)
        
        // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
        if !mgDl {
            previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
            actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
        }
        
        let deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
        
        // a delta > 100mg/dL will not happen with real BG values -> problematic sensor data
        if abs(deltaValueInUserUnit.mmolToMgdl(mgDl: mgDl)) > 100 {
            return "ERR"
        }
        
        // let's carefully convert the delta value into a string
        // if in mmol/L, then use a different function to keep everything aligned
        let deltaValueAsString = mgDl ? deltaValueInUserUnit.mgDlToMmolAndToString(mgDl: mgDl) : deltaValueInUserUnit.mmolToString()
        
        var deltaSign: String = ""
        
        if deltaValueInUserUnit > 0 {
            deltaSign = "+"
        }
        
        // quickly check "value" and prevent "-0mg/dl" or "-0.0mmol/l" being displayed
        // show unitized zero deltas as +0 or +0.0 as per Nightscout format
        if deltaValueInUserUnit == 0.0 {
            return (mgDl ? "+0" : "+0.0") + (showUnit ? (" " + (mgDl ? Texts_Common.mgdl : Texts_Common.mmol)) : "")
        } else {
            return deltaSign + deltaValueAsString + (showUnit ? (" " + (mgDl ? Texts_Common.mgdl : Texts_Common.mmol)) : "")
        }
    }
    
    func currentSlope(previousBgReading: BgReading?) -> Double {
        
        if let previousBgReading = previousBgReading {
            let (slope,_) = calculateSlope(lastBgReading: previousBgReading)
            return slope
        } else {
            return 0.0
        }

    }
    
    /// Return the BgRange description/type of the current BgReading value based on the configured objectives
    func bgRangeDescription() -> BgRangeDescription {
        
        // Prepare the bgReading value
        let bgValue = self.finalValue.mgDlToMmol(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
        
        if (bgValue >= UserDefaults.standard.urgentHighMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.urgentLowMarkValueInUserChosenUnit){
            // BG is higher than urgentHigh or lower than urgentLow objectives
            return BgRangeDescription.urgent
        }
        
        if (bgValue >= UserDefaults.standard.highMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.lowMarkValueInUserChosenUnit){
            // BG is between urgentHigh/high and low/urgentLow objectives
            return BgRangeDescription.notUrgent
        }
        
        // BG is not high or low so considered "in range"
        return BgRangeDescription.inRange
    }
    
    /// calculates the trend using the nearest older reading with enough elapsed time
    ///
    /// very close readings can have a small glucose difference which becomes an extreme
    /// per-minute slope. Using at least four minutes keeps the arrow based on trend over time.
    func calculateSlope(lastBgReadings: [BgReading]) -> (Double, Bool) {
        // Tim 2026-12-14: use the G6 transmitter's own trend arrow
        // every slope (re)calculation for a reading with a stored transmitter trend keeps that trend
        if let transmitterTrendSlope = transmitterTrendSlope {
            return (transmitterTrendSlope, false)
        }

        let minimumTimeInterval = TimeInterval(minutes: Double(ConstantsBGGraphBuilder.minSlopeInMinutes))

        guard let lastBgReading = lastBgReadings
            .filter({ timeStamp.timeIntervalSince($0.timeStamp) >= minimumTimeInterval })
            .min(by: { timeStamp.timeIntervalSince($0.timeStamp) < timeStamp.timeIntervalSince($1.timeStamp) }) else {
            return (0, true)
        }

        return calculateSlope(lastBgReading: lastBgReading)
    }

    /// taken over form xdripplus
    ///
    /// - parameters:
    ///     - currentBgReading : reading for which slope is calculated
    ///     - lastBgReading : last reading result of call to BgReadings.getLatestBgReadings(1, sensor) sensor the current sensor and ignore calculatedValue and ignoreRawData both set to false
    /// - returns:
    ///     - calculated slope and hideSlope
    func calculateSlope(lastBgReading:BgReading) -> (Double, Bool) {
        let timeIntervalInMinutes = timeStamp.timeIntervalSince(lastBgReading.timeStamp) / 60.0

        // never create a trend from an equal, newer, very close or discontinuous reading
        if timeIntervalInMinutes < Double(ConstantsBGGraphBuilder.minSlopeInMinutes) || timeIntervalInMinutes > Double(ConstantsBGGraphBuilder.maxSlopeInMinutes) {
            return (0, true)
        }
        
        return ((previousLiveValue(for: lastBgReading) - finalValue) / (lastBgReading.timeStamp.toMillisecondsAsDouble() - timeStamp.toMillisecondsAsDouble()), false)
    }

    /// Tim 2026-12-14: use the G6 transmitter's own trend arrow
    /// - slope in mg/dL per millisecond from the Dexcom transmitter's own trend, nil if this reading has none
    var transmitterTrendSlope: Double? {
        DexcomTransmitterTrend.slope(forReadingID: id)
    }

    var finalValue: Double {
        latestSmoothedValue ?? historicalValue
    }

    var latestSmoothedValue: Double? {
        latestSmoothingState?.smoothedValue
    }

    var livePreviousValue: Double? {
        latestSmoothingState?.comparisonValue
    }

    private var latestSmoothingState: LatestReadingSmoothing.LiveState? {
        guard let state = LatestReadingSmoothing.liveState, state.readingID == id else { return nil }
        return state
    }

    var baselineValue: Double {
        adjustedValue?.doubleValue ?? calculatedValue
    }

    /// Historical exports exclude smoothing of the current reading.
    var historicalValue: Double {
        smoothedValue?.doubleValue ?? baselineValue
    }

    func previousLiveValue(for previousReading: BgReading) -> Double {
        guard let state = latestSmoothingState else { return previousReading.finalValue }
        if state.comparisonID == previousReading.id, let comparison = state.comparisonValue {
            return comparison
        }
        return state.presentedValues[previousReading.id] ?? previousReading.baselineValue
    }

    static func slope(currentValue: Double, currentDate: Date, previousValue: Double, previousDate: Date) -> (Double, Bool) {
        let interval = currentDate.timeIntervalSince(previousDate)
        guard interval >= .minutes(Double(ConstantsBGGraphBuilder.minSlopeInMinutes)),
              interval <= .minutes(Double(ConstantsBGGraphBuilder.maxSlopeInMinutes)) else { return (0, true) }
        return ((currentValue - previousValue) / (interval * 1000), false)
    }

    
    /// slopeName for upload to Nightscout
    public var slopeName:String {
        Self.slopeName(slope: calculatedValueSlope, hidden: hideSlope)
    }

    static func slopeName(slope: Double, hidden: Bool) -> String {
        let slope_by_minute = slope * 60000
        var arrow = "NONE"
        if (slope_by_minute <= (-3.5)) {
            arrow = "DoubleDown" // ↓↓
        } else if (slope_by_minute <= (-2)) {
            arrow = "SingleDown" // ↓
        } else if (slope_by_minute <= (-1)) {
            arrow = "FortyFiveDown" // ↘
        } else if (slope_by_minute <= (1)) {
            arrow = "Flat" // →
        } else if (slope_by_minute <= (2)) {
            arrow = "FortyFiveUp" // ↗
        } else if (slope_by_minute <= (3.5)) {
            arrow = "SingleUp" // ↑
        } else if (slope_by_minute <= (40)) {
            arrow = "DoubleUp" // ↑↑
        }
        
        if hidden {
            arrow = "NOT COMPUTABLE"
        }
        return arrow
    }
}

// MARK: - DEXCOM TRANSMITTER TREND

/// Tim 2026-12-14: use the G6 transmitter's own trend arrow
///
/// In native (Dexcom algorithm) mode the G5/G6 transmitter sends its own trend with each live glucose value.
/// The rate is kept per reading id outside Core Data (no model migration), so every later slope recalculation
/// (post-processing, smoothing, next reading) returns the transmitter's trend instead of xDrip's calculated one.
/// Readings without an entry (backfill, non-native mode, other CGMs, older than the retention) use xDrip's own slope.
enum DexcomTransmitterTrend {

    /// trend rate in mg/dL per minute from the transmitter's signed trend byte (tenths of mg/dL per minute)
    /// - returns nil for 0x7F (unknown) and 0x80 (Int8.min, also treated as unknown)
    static func rate(fromTrendByte byte: UInt8) -> Double? {
        let trend = Int8(bitPattern: byte)
        guard trend != Int8.max, trend != Int8.min else { return nil }
        return Double(trend) / 10
    }

    /// slope in mg/dL per millisecond for a transmitter rate in mg/dL per minute
    ///
    /// Dexcom's arrows (as in CGMBLEKit): ↓↓ <= -3, ↓ <= -2, ↘ <= -1, → < 1, ↗ < 2, ↑ < 3, ↑↑ >= 3.
    /// xDrip's arrows use other limits (↓↓ <= -3.5, ↓ <= -2, ↘ <= -1, → <= 1, ↗ <= 2, ↑ <= 3.5, ↑↑ above),
    /// so the rate is clamped just inside the xDrip range of the Dexcom arrow. Every xDrip arrow consumer
    /// (slopeArrow, slopeOrdinal, slopeName, Watch, widgets, Dexcom Share, Nightscout) then shows Dexcom's arrow.
    static func slope(forRate rate: Double) -> Double {
        let margin = 0.001
        let tenths = Int((rate * 10).rounded())
        let range: ClosedRange<Double>
        switch tenths {
        case ...(-30): range = -Double.greatestFiniteMagnitude...(-3.5 - margin)
        case ...(-20): range = (-3.5 + margin)...(-2 - margin)
        case ...(-10): range = (-2 + margin)...(-1 - margin)
        case ..<10: range = (-1 + margin)...(1 - margin)
        case ..<20: range = (1 + margin)...(2 - margin)
        case ..<30: range = (2 + margin)...(3.5 - margin)
        default: range = (3.5 + margin)...Double.greatestFiniteMagnitude
        }
        return min(max(rate, range.lowerBound), range.upperBound) / 60000
    }

    /// entries older than this are dropped, readings older than this fall back to xDrip's own slope when recalculated
    static let retention: TimeInterval = 24 * 60 * 60

    static let storeKey = "dexcomTransmitterTrendRates"

    private struct Entry: Codable, Equatable {
        let rate: Double
        let timeStamp: Date
    }

    private static let lock = NSLock()
    private static var entries: [String: Entry] = UserDefaults.standard.data(forKey: storeKey).flatMap {
        try? JSONDecoder().decode([String: Entry].self, from: $0)
    } ?? [:]

    /// records the transmitter rate for the reading when the calibrator is native (NoCalibrator, values are Dexcom's)
    /// - returns false, leaving xDrip's calculated slope, when the rate is nil or xDrip's own calibration algorithm is used
    @discardableResult
    static func apply(rate: Double?, to bgReading: BgReading, calibrator: Calibrator) -> Bool {
        guard calibrator is NoCalibrator, let rate = rate else { return false }
        record(rate: rate, for: bgReading)
        return true
    }

    /// store the transmitter rate (mg/dL per minute) for a reading and apply it to the reading's slope
    static func record(rate: Double, for bgReading: BgReading) {
        lock.lock()
        entries[bgReading.id] = Entry(rate: rate, timeStamp: bgReading.timeStamp)
        let oldest = Date().addingTimeInterval(-retention)
        entries = entries.filter { $0.value.timeStamp >= oldest }
        if let encoded = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(encoded, forKey: storeKey)
        }
        lock.unlock()

        bgReading.calculatedValueSlope = slope(forRate: rate)
        bgReading.hideSlope = false
    }

    /// slope in mg/dL per millisecond for the reading, nil if no transmitter trend is stored for it
    static func slope(forReadingID id: String) -> Double? {
        lock.lock()
        let entry = entries[id]
        lock.unlock()
        return entry.map { slope(forRate: $0.rate) }
    }

    /// remove all stored rates, used by tests
    static func removeAll() {
        lock.lock()
        entries = [:]
        UserDefaults.standard.removeObject(forKey: storeKey)
        lock.unlock()
    }
}

// MARK: - SNAPSHOT STRUCT

/// Thread/Queue-safe snapshot of a BgReading (detached from Core Data)
public struct BgReadingSnapshot: Sendable, Hashable {
    public let timeStamp: Date
    public let calculatedValue: Double
    public let rawData: Double
    public let finalValue: Double
    public let adjustedValue: Double?
    public let smoothedValue: Double?
    var livePreviousValue: Double? = nil

    var historicalValue: Double {
        smoothedValue ?? adjustedValue ?? calculatedValue
    }
    public let backfilledAt: Date?
    public let valueIsFromWatch: Bool
    public let watchReceivedAt: Date?
    public let wasAlsoCollectedByWatch: Bool
    public let calculatedValueSlope: Double
    public let hideSlope: Bool
    public let id: String
    public let deviceName: String?
    public let calibrationSnapshot: CalibrationSnapshot?
    public let sensorID: String?
    public let objectID: NSManagedObjectID

    public func slopeArrow() -> String {
        let slopeByMinute = calculatedValueSlope * 60000
        
        if slopeByMinute <= (-3.5) {
            return "\u{2193}\u{2193}"
        } else if slopeByMinute <= (-2) {
            return "\u{2193}"
        } else if slopeByMinute <= (-1) {
            return "\u{2198}"
        } else if slopeByMinute <= 1 {
            return "\u{2192}"
        } else if slopeByMinute <= 2 {
            return "\u{2197}"
        } else if slopeByMinute <= 3.5 {
            return "\u{2191}"
        } else {
            return "\u{2191}\u{2191}"
        }
    }

    public func slopeOrdinal() -> Int {
        var ordinal = 0
        let slopeByMinute = calculatedValueSlope * 60000

        if !hideSlope {
            if slopeByMinute <= (-3.5) {
                ordinal = 7
            } else if slopeByMinute <= (-2) {
                ordinal = 6
            } else if slopeByMinute <= (-1) {
                ordinal = 5
            } else if slopeByMinute <= 1 {
                ordinal = 4
            } else if slopeByMinute <= 2 {
                ordinal = 3
            } else if slopeByMinute <= 3.5 {
                ordinal = 2
            } else {
                ordinal = 1
            }
        }

        return ordinal
    }
    
    func bgRangeDescription() -> BgRangeDescription {
        let bgValue = finalValue.mgDlToMmol(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
        
        if (bgValue >= UserDefaults.standard.urgentHighMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.urgentLowMarkValueInUserChosenUnit) {
            return .urgent
        }
        
        if (bgValue >= UserDefaults.standard.highMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.lowMarkValueInUserChosenUnit) {
            return .notUrgent
        }
        
        return .inRange
    }
}

public struct CalibrationSnapshot: Sendable, Hashable {
    public let id: String
    public let timeStamp: Date
    public let slope: Double
    public let intercept: Double
    public let bg: Double
    public let rawValue: Double
}
