import AudioToolbox
import Foundation
import CoreData
import os
import UserNotifications
import SwiftUI
import UIKit

/// Notification operations used by alerts and their tests.
protocol AlertNotificationScheduling: AnyObject {
    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?)
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: AlertNotificationScheduling {}

/// has a function to check if an alert needs to be raised, and also raised the alert notification if needed.
///
/// has all the logic but should be not or almost not aware of the kind of alerts that exists. The logic that is different per type of alert is defined in type AlertKind.
public class AlertManager: NSObject {
    // MARK: - private properties
  
    /// snoozeActionIdentifier for alert notification
    private let snoozeActionIdentifier = "snoozeActionIdentifier"
    
    /// snoozeCategoryIdentifier for alert notification
    private let snoozeCategoryIdentifier = "snoozeCategoryIdentifier"

    /// Keeps Snooze and dismissal handling without invoking the chart content extension.
    private let textOnlySnoozeCategoryIdentifier = "textOnlySnoozeCategoryIdentifier"

    /// Category used when an alert has no Snooze button but dismissal still needs to be observed.
    private let dismissCategoryIdentifier = "dismissCategoryIdentifier"
    
    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryAlertManager)
    
    /// BgReadings instance
    private let bgReadingsAccessor: BgReadingsAccessor
    
    /// Calibrations instance
    private let calibrationsAccessor: CalibrationsAccessor
    
    /// Sensors instance
    private let sensorsAccessor: SensorsAccessor

    /// Provides the active saved Dexcom device's hardware start date. Battery-alert settling must
    /// remain tied to that exact device rather than the global cached battery value alone.
    private let blePeripheralAccessor: BLEPeripheralAccessor
    
    /// for getting alertTypes from coredata
    private var alertTypesAccessor: AlertTypesAccessor
    
    /// for getting alertEntries from coredata
    private var alertEntriesAccessor: AlertEntriesAccessor
    
    /// playSound instance
    private var soundPlayer: SoundPlayer?

    static let playbackCycleKey = "alarmPlaybackCycle"

    private struct AlarmPlayback {
        let kind: AlertKind
        let cycleID: String
        let alertType: AlertType
        let entry: AlertEntry?
        let repeats: Bool
    }

    private var activeAlarm: AlarmPlayback?

    /// Sound started by an Alarm Type test (Settings). Never an alarm: any real alarm replaces it.
    private var testAlarmCycleID: String?

    /// When the app last played an overdue Missed Reading alarm itself (Override Mute).
    private var overdueMissedReadingSoundedAt: Date?
    private var alarmConfigurationObserver: NSObjectProtocol?

    var protectedAlarmNotificationIdentifier: String? {
        guard let activeAlarm, activeAlarm.repeats else { return nil }
        return activeAlarm.kind.notificationIdentifier()
    }

    /// snooze parameters
    private var snoozeParameters = [SnoozeParameters]()

    /// Split Watch notifications. Nil until the Watch manager exists; then Traditional mode still
    /// keeps every alarm on the phone.
    var splitWatchAlarms: SplitWatchAlarmCoordinator?

    /// Sends the phone's glucose snooze state (the source of truth) to the Watch.
    var watchAlarmSnoozesChanged: ((DirectWatchAlarmSnoozes) -> Void)?
    
    /// helper array with all alert notification identifiers
    private var alertNotificationIdentifers = [String]()
    
    /// permanent reference to notificationcenter
    private let uNUserNotificationCenter: AlertNotificationScheduling

    /// Last immediate Not Looping notification created during this app run.
    /// This throttles repeats without marking the alert as user-snoozed.
    private var notLoopingLastNotificationDate: Date?
    
    // coredataManager instance
    private var coreDataManager: CoreDataManager
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - for closure that will stop playing sound
    private let applicationManagerKeyStopPlayingSound = "AlertManager-stopplayingsound"
    
    // MARK: - initializer
    
    init(coreDataManager: CoreDataManager, soundPlayer: SoundPlayer?, notificationCenter: AlertNotificationScheduling = UNUserNotificationCenter.current()) {
        // initialize properties
        self.bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        self.alertTypesAccessor = AlertTypesAccessor(coreDataManager: coreDataManager)
        self.alertEntriesAccessor = AlertEntriesAccessor(coreDataManager: coreDataManager)
        self.calibrationsAccessor = CalibrationsAccessor(coreDataManager: coreDataManager)
        self.sensorsAccessor = SensorsAccessor(coreDataManager: coreDataManager)
        self.blePeripheralAccessor = BLEPeripheralAccessor(coreDataManager: coreDataManager)
        self.soundPlayer = soundPlayer
        self.uNUserNotificationCenter = notificationCenter
        self.coreDataManager = coreDataManager
        
        // call super.init
        super.init()
        
        // initialize snoozeparameters
        self.snoozeParameters = SnoozeParametersAccessor(coreDataManager: coreDataManager).getSnoozeParameters()
        
        //  initialize array of alertNotifications
        initAlertNotificationIdentiferArray()
        
        // need to set the alert notification categories, get the existing categories first, call setAlertNotificationCategories in competionhandler
        UNUserNotificationCenter.current().getNotificationCategories(completionHandler: setAlertNotificationCategories(_:))
        
        // Opening the app acknowledges any sound still playing.
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyStopPlayingSound, closure: { [weak self] in
            self?.stopAlarmSound()
        })

        // Saved settings can disable a repeating alarm between reading checks.
        alarmConfigurationObserver = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: coreDataManager.mainManagedObjectContext, queue: .main) { [weak self] notification in
            guard let self, let active = self.activeAlarm, active.repeats else { return }
            let changed = [NSUpdatedObjectsKey, NSDeletedObjectsKey].flatMap {
                (notification.userInfo?[$0] as? Set<NSManagedObject>) ?? []
            }
            if changed.contains(where: { $0 === active.alertType || $0 === active.entry }) {
                self.validateRepeatingAlarm()
            }
        }
        
        // add observer for changes in UserDefaults
        addObservers()
    }
    
    // MARK: - public functions
    
    /// check all alerts and fire if needed
    /// - parameters:
    ///     - maxAgeOfLastBgReadingInSeconds : for master mode max 1 minute should be ok, but for follower mode it could be interesting to take a higher value
    /// - returns:
    ///     - if true then an immediate notification is created (immediate being not a future planned, like missed reading), which contains the bg reading in the text - so there's no need to create an additional notificationwith the text in it
    public func checkAlerts(maxAgeOfLastBgReadingInSeconds: Double) -> Bool {
        // Keep the repeating alarm available for snoozing from its notification.
        validateRepeatingAlarm()
        // A suspended app cannot run its escalation timer. Sound overdue Watch alarms now.
        splitWatchAlarms?.escalateOverdue()
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: alertNotificationIdentifers.filter { $0 != protectedAlarmNotificationIdentifier })
        
        // Do not return early for Snooze All. Each enabled alert must still evaluate its condition so
        // the consumer log can explain that a real alarm condition was suppressed by the snooze.
        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            // Snooze All still cancels pending alerts, even when the latest reading is stale.
            removePendingAlertsPreservingPlayback()
            trace("in checkAlerts, skipping as Snooze All is enabled for the next %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, snoozeAllAlertsUntilDate.daysAndHoursRemaining())
        }
        
        /// this is the return value
        var immediateNotificationCreated = false
        
        // get last bgreading, ignore sensor, because it must also work for follower mode
        let latestBgReadings = bgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4.0)
        
        // get latest calibration
        var lastCalibration: Calibration?
        if let latestSensor = sensorsAccessor.fetchActiveSensor() {
            lastCalibration = calibrationsAccessor.lastCalibrationForActiveSensor(withActivesensor: latestSensor)
        }
        
        // get transmitterBatteryInfo
        let transmitterBatteryInfo = UserDefaults.standard.transmitterBatteryInfo
        
        // all alerts will only be created if there's a reading, less than maxAgeOfLastBgReadingInSeconds seconds old
        if latestBgReadings.count > 0 {
            let lastBgReading = latestBgReadings[0]

            if abs(lastBgReading.timeStamp.timeIntervalSinceNow) < maxAgeOfLastBgReadingInSeconds {
                // Only clear pending alerts when we can rebuild them from a fresh reading.
                // Otherwise a stale reading would cancel the planned missed reading alert, including its snooze.
                removePendingAlertsPreservingPlayback()
                // A new reading ends a missed reading: stop its in-app sound, if still playing.
                stopAlarmSound(alertKind: .missedreading)
                // ... and any Split wait for it, and its escalated copy (the phone's notification is removed above).
                splitWatchAlarms?.cancelMissedReading()
                let missedReadingBackstop = SplitWatchAlarmCoordinator.backstopIdentifier(for: .missedReading)
                uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [missedReadingBackstop])
                uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [missedReadingBackstop])

                // reading is maxAgeOfLastBgReadingInSeconds seconds old, let's check the alerts
                // need to call checkAlert
                
                // if latestBgReadings[1] exists then assign it to lastButOneBgReading
                var lastButOneBgReading: BgReading?
                if latestBgReadings.count > 1 {
                    lastButOneBgReading = latestBgReadings[1]
                }

                // alerts are checked in order of importance - there should be only one alert raised, except missed reading alert which will always be checked.
                
                // create helper to check and fire alerts
                let checkAlertAndFireHelper = { (_ alertKind: AlertKind) -> Bool in self.checkAlertAndFire(alertKind: alertKind, lastBgReading: lastBgReading, lastButOneBgReading: lastButOneBgReading, lastCalibration: lastCalibration, transmitterBatteryInfo: transmitterBatteryInfo) }
                
                // Specify the order in which alerts should be checked and group those with related snoozes.
                var alertGroupsByPreference: [[AlertKind]] = [[.fastdrop], [.verylow, .low], [.fastrise], [.veryhigh, .high], [.calibration]]

                // Select exactly one persisted battery configuration from the received payload.
                // The firing path therefore reads the G7 value from the G7 AlertEntry, the G5 value
                // from the G5 AlertEntry, and a percentage only from the generic AlertEntry. Do not
                // use the configured transmitter type here: a device change can temporarily leave
                // that selection and the last received battery packet out of sync.
                if let batteryAlertKind = AlertKind.batteryAlertKind(for: transmitterBatteryInfo) {
                    alertGroupsByPreference.append([batteryAlertKind])
                }

                alertGroupsByPreference.append([.phonebatterylow])
                
                // only raise first alert group that's been tripped
                // check the result to see if it's an alert kind that creates an immediate notification that contains the reading value
                if let result = alertGroupsByPreference.first(where: { (alertGroup: [AlertKind]) -> Bool in
                    checkAlertGroupAndFire(alertGroup, checkAlertAndFireHelper)
                }) {
                    // in this check were assuming that if there's one alertKind in a group that creates an immediate notification, then also the other(s) do(es)
                    for alertKind in result {
                        if alertKind.createsImmediateNotificationWithBGReading() {
                            immediateNotificationCreated = true
                        }
                    }
                }
                    
                // the missed reading alert will be a future planned alert
                _ = checkAlertAndFireHelper(.missedreading)
                
            } else {
                trace("in checkAlerts, latestBgReadings is older than %{public}@ seconds", log: log, category: ConstantsLog.categoryAlertManager, type: .info, maxAgeOfLastBgReadingInSeconds.description)
            }
        } else {
            trace("in checkAlerts, latestBgReadings.count == 0", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        }
        
        return immediateNotificationCreated
    }

    /// Raises the only sensor-health event that belongs in the alarm system.
    ///
    /// A transmitter-reported terminal sensor or transmitter failure needs the user's normal Alerts
    /// screen controls and assigned Alert Type. Calculated noise, flatline and temporary transmitter
    /// issues do not enter this class. They remain sensor-health episodes presented by Home.
    ///
    /// This method creates one notification and applies the configured sound and vibration. It does
    /// not create an alarm cycle, repeat schedule, snooze action or Snooze All state.
    func raiseOneOffSensorFailureAlarm(_ issue: SensorHealthIssue) {
        let alertKind = AlertKind.sensorTransmitterFailure
        let (alertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(
            forAlertKind: alertKind,
            forWhen: Date(),
            alertTypesAccessor: alertTypesAccessor
        )

        guard !alertEntry.isDisabled, alertEntry.alertType.enabled else {
            trace(
                "sensor/transmitter failure alarm is disabled",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                // The sensor-health episode is logged separately with its precise transmitter
                // reason. This second row explains why no configured alarm was delivered.
                troubleshooting: .standard(.alert(
                    kindRawValue: alertKind.rawValue,
                    activity: .disabled
                ))
            )
            return
        }

        let content = UNMutableNotificationContent()
        content.title = issue.title
        content.body = issue.guidance
        content.interruptionLevel = .active
        content.threadIdentifier = "sensorHealth"
        content.userInfo = [
            SensorHealthIssueManager.notificationIsTerminalUserInfoKey: true
        ]

        applyImmediatePresentation(from: alertEntry.alertType, to: content)

        let request = UNNotificationRequest(
            identifier: SensorHealthIssueManager.notificationIdentifierPrefix + issue.id,
            content: content,
            trigger: nil
        )

        uNUserNotificationCenter.add(request) { [weak self] error in
            guard let error else {
                if let self {
                    trace(
                        "raised one-off sensor failure alarm",
                        log: self.log,
                        category: ConstantsLog.categoryAlertManager,
                        type: .info,
                        troubleshooting: .standard(.alert(kindRawValue: AlertKind.sensorTransmitterFailure.rawValue, activity: .raised))
                    )
                }
                return
            }

            guard let self else { return }
            trace(
                "unable to raise one-off sensor failure alarm: %{public}@",
                log: self.log,
                category: ConstantsLog.categoryAlertManager,
                type: .error,
                error.localizedDescription
            )
        }

        if alertEntry.alertType.vibrate {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    /// Stops and clears a one-off terminal failure alarm when its notification is opened.
    ///
    /// This performs the same immediate sound cleanup as a conventional alarm response without
    /// creating a snooze picker. Removing both notification states also prevents a delivered or
    /// not-yet-delivered copy from remaining after the app opens.
    func clearOneOffSensorFailureAlarm(notificationIdentifier: String) {
        stopAlarmSound(alertKind: .sensorTransmitterFailure)
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [notificationIdentifier])
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
    }

    /// Applies sound behavior from an Alert Type without adding a snooze notification category.
    /// Terminal failures are episode-deduplicated and never repeat or join Snooze All.
    private func applyImmediatePresentation(from alertType: AlertType, to content: UNMutableNotificationContent) {
        presentImmediateSound(alertKind: .sensorTransmitterFailure, alertType: alertType, entry: nil, soundFileName: resolvedSoundFileName(for: alertType), content: content)
    }

    /// Resolves the user-facing Alarm Type sound name to its bundled sound file.
    /// Nil means the default iOS sound and an empty string means no sound.
    func resolvedSoundFileName(for alertType: AlertType) -> String? {
        Self.resolvedSoundFileName(soundName: alertType.soundname)
    }

    /// Same as resolvedSoundFileName(for:), for an Alarm Type sound name that may not be saved yet.
    static func resolvedSoundFileName(soundName: String?) -> String? {
        guard let configuredName = soundName else { return nil }
        guard !configuredName.isEmpty else { return "" }

        for sound in ConstantsSounds.allCases {
            let components = sound.rawValue.split(separator: "/", maxSplits: 1).map(String.init)
            if components.count == 2, components[0] == configuredName {
                return components[1]
            }
        }

        return "xdripalert.aif"
    }

    /// Check the OS-AID loop-cycle alarm using the latest Nightscout device-status snapshot.
    /// The alarm is only allowed to fire when device-status data itself is fresh.
    func checkNotLoopingAlert(deviceStatus: NotLoopingDeviceStatus?) -> Bool {
        let deviceStatus = deviceStatus?.sanitizingFutureDates()

        guard UserDefaults.standard.dataFlowPolicy.showsAIDData,
              let deviceStatus
        else {
            trace("in checkNotLoopingAlert, skipping because OS-AID status import is disabled or device status is unavailable", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            trace("in checkNotLoopingAlert, skipping because Snooze All is enabled for the next %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, snoozeAllAlertsUntilDate.daysAndHoursRemaining())
            clearNotLoopingNotifications()
            return false
        }

        let (currentAlertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: .notlooping, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
        let alertValue = Int(currentAlertEntry.value)
        let threshold = TimeInterval(Double(alertValue) * 60.0)

        trace("in checkNotLoopingAlert, threshold = %{public}@ minutes, last device status check = %{public}@, last loop date = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertValue.description, deviceStatus.lastCheckedDate.description, deviceStatus.lastLoopDate.description)

        guard !currentAlertEntry.isDisabled,
              currentAlertEntry.alertType.enabled,
              deviceStatus.lastCheckedDate > Date().addingTimeInterval(-threshold),
              deviceStatus.createdAt > Date().addingTimeInterval(-threshold)
        else {
            trace("in checkNotLoopingAlert, skipping because alert is disabled, alert type is disabled, or the downloaded device status is stale", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        let loopIsStale = deviceStatus.lastLoopDate == .distantPast || Date().timeIntervalSince(deviceStatus.lastLoopDate) >= threshold
        guard loopIsStale else {
            trace("in checkNotLoopingAlert, skipping because the latest loop date is still inside the threshold", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        guard notLoopingNotificationThrottleHasExpired() else {
            trace("in checkNotLoopingAlert, skipping because the in-memory repeat throttle has not expired", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            return false
        }

        clearNotLoopingNotifications()
        let notificationCreated = checkAlertAndFire(alertKind: .notlooping, lastBgReading: nil, lastButOneBgReading: nil, lastCalibration: nil, transmitterBatteryInfo: nil, deviceStatus: deviceStatus)
        if notificationCreated {
            notLoopingLastNotificationDate = Date()
        } else {
            trace("in checkNotLoopingAlert, shared alert path did not create a notification", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        }

        return notificationCreated
    }
    
    /// Function to be called that receives the notification actions. Will handle the response. - called when user clicks a notification
    ///
    /// this function looks very similar to the function with the same name defined in  UNUserNotificationCenterDelegate, difference is that it returns an optional instance of PickerViewData. This will have the snooze data, ie title, actionHandler, cancelHandler, list of values, etc.  Goal is not to have UI related stuff in AlertManager class. it's the caller that needs to decide how to present the data
    /// - returns:
    ///     - PickerViewData : contains data that user needs to pick from, nil means nothing to pick from
    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) -> PickerViewData? {
        // declare returnValue
        var returnValue: PickerViewData?
        
        // loop through alertKinds to find matching notificationIdentifier
        loop: for alertKind in AlertKind.allCases {
            if isAlertNotification(response.notification.request.identifier, of: alertKind) {
                // user clicked an alert notification, time to stop playing if play
                stopAlarmSound(alertKind: alertKind, content: response.notification.request.content)
                // Any response on the phone answers a Split Watch alarm of the same kind.
                splitWatchAlarmAnswered(alertKind)
                
                switch response.actionIdentifier {
                case snoozeActionIdentifier:

                    // get the appicable alertEntry so we can find the alertType and default snooze value
                    let (currentAlertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
                    
                    trace("in userNotificationCenter, received actionIdentifier : snoozeActionIdentifier, snoozing alert %{public}@ for %{public}@ minutes (3)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), Int(currentAlertEntry.alertType.snoozeperiod).description)
                    
                    snooze(alertKind: alertKind, snoozePeriodInMinutes: Int(currentAlertEntry.alertType.snoozeperiod), response: response)
                    
                    // save changes in coredata
                    coreDataManager.saveChanges()
                    
                case UNNotificationDefaultActionIdentifier:
                    
                    trace("in userNotificationCenter, received actionIdentifier : UNNotificationDefaultActionIdentifier (user clicked the notification which opens the app, but not the snooze action in this notification)", log: log, category: ConstantsLog.categoryAlertManager, type: .info)

                    // create pickerViewData for the alertKind for which alert went off, and return it to the caller who in turn needs to allow the user to select a snoozeperiod
                    returnValue = createPickerViewData(forAlertKind: alertKind, content: response.notification.request.content, actionHandler: nil, cancelHandler: nil)

                case UNNotificationDismissActionIdentifier:
                    trace(
                        "in userNotificationCenter, received actionIdentifier : UNNotificationDismissActionIdentifier for alert %{public}@",
                        log: log,
                        category: ConstantsLog.categoryAlertManager,
                        type: .info,
                        troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .notificationDismissed)),
                        alertKind.descriptionForLogging()
                    )
                    
                    // user is swiping away the notification without opening the app, and not choosing the snooze option even if there would be an option to snooze
                    // if it's a reading alert (low, high, ...) then it will go off again in 5 minutes
                    // if it's a missed reading alert, let's replan it in 5 minutes
                    if alertKind == .missedreading {
                        snooze(alertKind: .missedreading, snoozePeriodInMinutes: 5, response: response)
                        // save changes in coredata
                        coreDataManager.saveChanges()
                    }

                default:
                    
                    trace("in userNotificationCenter, received actionIdentifier %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, response.actionIdentifier)
                }
                
                break loop
            }
        }
        
        return returnValue
    }
    
    /// get the snoozeParameter for the alertKind
    public func getSnoozeParameters(alertKind: AlertKind) -> SnoozeParameters {
        return snoozeParameters[alertKind.rawValue]
    }
    
    /// check if any alerts are currently snoozed and return the correct status
    public func snoozeStatus() -> AlertSnoozeStatus {
        // set the default value to inactive. We'll then only override it as necessary
        var snoozeStatus: AlertSnoozeStatus = .inactive
        
        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            return .allSnoozed
        }
        
        // loop through the alertKinds so that we can define if an urgent alert is snoozed, if just a non-urgent one, or none at all.
        // this is used to update the root view controller snooze icon
        for alertKind in AlertKind.allCases {
            switch alertKind.alertUrgencyType() {
            case .urgent:
                if snoozeParameters[alertKind.rawValue].getSnoozeValue().isSnoozed {
                    snoozeStatus = .urgent
                }
            default:
                // only overwrite with non-urgent if urgent hasn't already been assigned
                if snoozeStatus != .urgent && snoozeParameters[alertKind.rawValue].getSnoozeValue().isSnoozed {
                    snoozeStatus = .notUrgent
                }
            }
        }
        
        return snoozeStatus
    }

    /// Function to be called that receives the notification actions. Will handle the response. completionHandler will not necessarily be called. Only if the identifier (response.notification.request.identifier) is one of the alert notification identifers, then it will handle the response and also call completionhandler.
    /// called when notification created while app is in foreground
    ///
    /// this function looks very similar to the UNUserNotificationCenterDelegate function, difference is that it returns an optional instance of PickerViewData. This will have the snooze data, ie title, actionHandler, cancelHandler, list of values, etc.  Goal is not to have UI related stuff in AlertManager class. it's the caller that needs to decide how to present the data
    /// - returns:
    ///     - PickerViewData : contains data that user needs to pick from, nil means nothing to pick from
    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) -> PickerViewData? {
        // declare returnValue
        var returnValue: PickerViewData?
        
        /// check if it's for one of the alert notification
        loop: for alertKind in AlertKind.allCases {
            if isAlertNotification(notification.request.identifier, of: alertKind) {
                // it is possible to play the sound, show the content and/or set the badge counter as explained here https://developer.apple.com/documentation/usernotifications/unnotificationpresentationoptions
                // none of them seems useful here
                completionHandler([])
                
                // create pickerViewData for the alertKind for which alert went off, and return it to the caller who in turn needs to allow the user to select a snoozeperiod
                returnValue = createPickerViewData(forAlertKind: alertKind, content: notification.request.content, actionHandler: nil, cancelHandler: nil)
            }
        }
        return returnValue
    }
    
    /// to unSnooze an already snoozed alert
    public func unSnooze(alertKind: AlertKind) {
        // unsnooze
        getSnoozeParameters(alertKind: alertKind).unSnooze()
        
        // save changes in coredata
        coreDataManager.saveChanges()
        publishWatchAlarmSnoozes()

        // Clearing the saved snooze must also bring the planned missed reading alert forward.
        if alertKind == .missedreading {
            rescheduleMissedReadingAlert()
        }
    }
    
    /// creates PickerViewData which allows user to snooze an alert.
    /// - parameters:
    ///     - alertKind : alertKind for which PickerViewData should be created
    ///     - content : possible this pickerViewData is requested after user clicked an alert notification, in that case content is the content of that notification. It allows to re-use the sound, delay, etc. If nil then this is used for presnooze
    ///     - actionHandler : optional closure to execute after user clicks the ok button, the snooze it'self will be done by the pickerViewData, can be used for example to change the contents of a cell
    ///     - cancelHandler : optional closure to execute after user clicks the cancel button.
    public func createPickerViewData(forAlertKind alertKind: AlertKind, content: UNNotificationContent?, actionHandler: (() -> Void)?, cancelHandler: (() -> Void)?) -> PickerViewData {
        // find the default snooze period, so we can set selectedRow in the pickerviewdata
        let defaultSnoozePeriodInMinutes = Int(alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor).currentAlertEntry.alertType.snoozeperiod)
        
        // An older snooze picker must not stop a newer alarm of the same kind.
        let pickerCycleID = content?.userInfo[Self.playbackCycleKey] as? String
            ?? (activeAlarm?.kind == alertKind ? activeAlarm?.cycleID : nil)
            ?? UUID().uuidString
        var defaultRow = 0
        for (index, _) in ConstantsAlerts.snoozeValueMinutes.enumerated() {
            if ConstantsAlerts.snoozeValueMinutes[index] > defaultSnoozePeriodInMinutes {
                break
            } else {
                defaultRow = index
            }
        }
        
        return PickerViewData(withMainTitle: alertKind.configurationTitle(), withSubTitle: Texts_Alerts.selectSnoozeTime, withData: ConstantsAlerts.snoozeValueStrings, selectedRow: defaultRow, withPriority: .high, actionButtonText: Texts_Alerts.snooze, cancelButtonText: Texts_Common.Cancel, isFullScreen: true,
                              onActionClick: {
                                  (snoozeIndex: Int) in
            
                                  // if sound is currently playing then stop it
                                  self.stopAlarmSound(alertKind: alertKind, cycleID: pickerCycleID)
            
                                  // get snooze period
                                  let snoozePeriod = ConstantsAlerts.snoozeValueMinutes[snoozeIndex]
            
                                  // snooze
                                  let troubleshootingActivity: TroubleshootingAlertActivity = content == nil
                                      ? .preSnoozed(minutes: snoozePeriod)
                                      : .snoozed(minutes: snoozePeriod)
                                  trace(
                                      "    snoozing alert '%{public}@' for %{public}@ minutes (1)",
                                      log: self.log,
                                      category: ConstantsLog.categoryAlertManager,
                                      type: .info,
                                      troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: troubleshootingActivity)),
                                      alertKind.descriptionForLogging(),
                                      snoozePeriod.description
                                  )
                                  self.getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: snoozePeriod)
            
                                  // save changes in coredata
                                  self.coreDataManager.saveChanges()

                                  // Snoozing on the phone also snoozes the Watch and ends its escalation.
                                  self.splitWatchAlarmAnswered(alertKind)
                                  self.publishWatchAlarmSnoozes()
            
                                  // if it's a missed reading alert, then cancel any planned missed reading alerts and reschedule
                                  // if content is not nil, then it means a missed reading alert went off, the user clicked it, app opens, user clicks snooze, snoozing must be set
                                  // if content is nil, use the latest stored reading so the existing alert is replaced with the snoozed schedule.
                                  if alertKind == .missedreading {
                                      if let content = content {
                                          // schedule missed reading alert with same content
                                          self.scheduleMissedReadingAlert(snoozePeriodInMinutes: snoozePeriod, content: content)
                    
                                      } else {
                                          self.rescheduleMissedReadingAlert()
                                      }
                                  }
            
                                  // if actionHandler supplied by caller not nil, then execute it
                                  actionHandler?()
            
                              },
                              onCancelClick: {
                                  () in
            
                                  // if sound is currently playing then stop it
                                  self.stopAlarmSound(alertKind: alertKind, cycleID: pickerCycleID)

                                  // The user saw the alarm on the phone: a Split Watch alarm needs no escalation.
                                  if content != nil { self.splitWatchAlarmAnswered(alertKind) }
            
                                  // if cancelHandler supplied by caller not nil, then execute it
                                  cancelHandler?()
            
                              }, didSelectRowHandler: nil, largePresentationTitle: alertKind.largeSnoozeTitle())
    }
    
    /// - if it's a missed reading alert, then reschedule with a delay of snoozePeriodInMinutes, also with a repeat every snoozePeriodInMinutes
    /// - other alerts are snoozed normal
    /// - parameters:
    ///     - alertKind
    ///     - snoozePeriodInMinutes
    ///     - response  the UNNotificationResponse received from iOS when user clicks the notification
    public func snooze(alertKind: AlertKind, snoozePeriodInMinutes: Int, response: UNNotificationResponse?) {
        stopAlarmSound(alertKind: alertKind, content: response?.notification.request.content)
        // A response means the user snoozed a notification that had already fired. Calls without a
        // response prepare the alert ahead of a possible condition, such as the short automatic
        // rise/drop suppression after calibration, and must be described as a pre-snooze.
        let troubleshootingActivity: TroubleshootingAlertActivity = response == nil
            ? .preSnoozed(minutes: snoozePeriodInMinutes)
            : .snoozed(minutes: snoozePeriodInMinutes)
        trace(
            "Applying alert snooze state for '%{public}@' for %{public}@ minutes",
            log: log,
            category: ConstantsLog.categoryAlertManager,
            type: .info,
            troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: troubleshootingActivity)),
            alertKind.descriptionForLogging(),
            snoozePeriodInMinutes.description
        )

        // Store the snooze for every alert kind so notification actions and the snooze screen use the same expiry.
        // Missed reading alerts also need this state when a new reading rebuilds their notification.
        getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: snoozePeriodInMinutes)
        coreDataManager.saveChanges()
        splitWatchAlarmAnswered(alertKind)
        publishWatchAlarmSnoozes()

        // if it's a missedreading alert, then reschedule the alert with a delay of snoozePeriodInMinutes, repeating, with same content
        if alertKind == .missedreading {
            if let response = response {
                scheduleMissedReadingAlert(snoozePeriodInMinutes: snoozePeriodInMinutes, content: response.notification.request.content)
            } else {
                rescheduleMissedReadingAlert()
            }
            
        } else {
            trace("Snoozing alert '%{public}@' for %{public}@ minutes (2)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), snoozePeriodInMinutes.description)
        }
    }
    
    /// - gets and returns an array of AlertKinds that are 'not Disabled' and returns them in the correct order for UI use
    /// - returns:
    ///     - array of AlertKind type
    public func enabledAlertKinds() -> [AlertKind] {
        let alertEntriesPerAlertKind: [[AlertEntry]] = alertEntriesAccessor.getAllEntriesPerAlertKind(alertTypesAccessor: alertTypesAccessor)
        var orderedEnabledKinds: [AlertKind] = []
        // Use the same active-family presentation order as Alarm Settings. Hidden battery family
        // configurations must not reappear as duplicate rows in the Snooze screen.
        for alertKind in AlertKind.visibleAlertKinds(for: UserDefaults.standard.cgmTransmitterType) {
            if alertKind.supportsSnooze(),
               alertKind.rawValue < alertEntriesPerAlertKind.count,
               let firstEntry = alertEntriesPerAlertKind[alertKind.rawValue].first,
               !firstEntry.isDisabled {
                orderedEnabledKinds.append(alertKind)
            }
        }
        return orderedEnabledKinds
    }

    // MARK: - overriden functions
    
    override public func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if let keyPath = keyPath {
            if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
                switch keyPathEnum {
                case UserDefaults.Key.snoozeAllAlertsUntilDate:
                    if let until = UserDefaults.standard.snoozeAllAlertsUntilDate, until > Date() {
                        stopAlarmSound()
                        splitWatchAlarms?.cancelAll()
                    }
                    publishWatchAlarmSnoozes()

                case UserDefaults.Key.missedReadingAlertChanged:
                    
                    // if missedReadingAlertChanged didn't change to true then no further processing
                    guard UserDefaults.standard.missedReadingAlertChanged else { return }
                    
                    // Apply the new settings to the pending notification too.
                    rescheduleMissedReadingAlert()

                    UserDefaults.standard.missedReadingAlertChanged = false

                case UserDefaults.Key.notLoopingAlertChanged:
                    guard UserDefaults.standard.notLoopingAlertChanged else { return }
                    stopAlarmSound(alertKind: .notlooping)

                    clearNotLoopingNotifications()
                    resetNotLoopingNotificationThrottle()

                    UserDefaults.standard.notLoopingAlertChanged = false

                case UserDefaults.Key.nightscoutEnabled, UserDefaults.Key.nightscoutFollowType:
                    stopAlarmSound(alertKind: .notlooping)
                    clearNotLoopingNotifications()
                    resetNotLoopingNotificationThrottle()
                    
                default:
                    break
                }
            }
        }
    }

    /// Keep independent reminders and the active repeating alarm when rebuilding pending alerts.
    private func removePendingAlertsPreservingPlayback() {
        let protected = protectedAlarmNotificationIdentifier
        let identifiers = alertNotificationIdentifers + [AlertKind.notlooping.notificationIdentifier()]
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: identifiers.filter { $0 != protected })
    }

    /// Keep a repeating alarm audible unless an equally urgent or more urgent sound replaces it.
    func presentImmediateSound(alertKind: AlertKind, alertType: AlertType, entry: AlertEntry?, soundFileName: String?, content: UNMutableNotificationContent) {
        guard soundFileName != "" else { return }
        if let active = activeAlarm, active.repeats {
            if active.kind == alertKind {
                soundPlayer?.retryInterruptedPlayback()
                return
            }
            guard alertKind.alertUrgencyType().rawValue <= active.kind.alertUrgencyType().rawValue else { return }
        }

        stopAlarmSound()
        guard alertType.overridemute else {
            content.sound = soundFileName.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
            return
        }
        guard let soundPlayer else { return }
        let cycleID = UUID().uuidString
        let repeats = alertType.repeatSound && alertKind != .sensorTransmitterFailure
            && !alertKind.isSensorExpiryReminder && alertKind != .missedreading
        activeAlarm = AlarmPlayback(kind: alertKind, cycleID: cycleID, alertType: alertType, entry: entry, repeats: repeats)
        content.userInfo[Self.playbackCycleKey] = cycleID
        let repeatVibration: (() -> Void)? = alertType.vibrate ? { [weak alertType] in
            if alertType?.vibrate == true { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) }
        } : nil
        soundPlayer.playSound(soundFileName: soundFileName ?? "xdripalert.aif", repeatSound: repeats, repeatVibration: repeatVibration) { [weak self] in
            guard let self, self.activeAlarm?.cycleID == cycleID else { return }
            self.activeAlarm = nil
        }
    }

    /// Ignore actions from notifications or pickers created for an older alarm.
    func stopAlarmSound(alertKind: AlertKind? = nil, cycleID: String? = nil, content: UNNotificationContent? = nil) {
        if let alertKind {
            guard let active = activeAlarm, active.kind == alertKind else { return }
            let expectedCycleID = cycleID ?? (content?.userInfo[Self.playbackCycleKey] as? String)
            if let expectedCycleID, expectedCycleID != active.cycleID { return }
            if content != nil && expectedCycleID == nil && active.repeats { return }
        }
        activeAlarm = nil
        testAlarmCycleID = nil
        soundPlayer?.stopPlaying()
    }

    /// Check saved settings and retry interrupted playback without changing the snooze.
    func validateRepeatingAlarm() {
        guard let active = activeAlarm, active.repeats else { return }
        let type = active.alertType
        if type.isDeleted || !type.enabled || !type.overridemute || !type.repeatSound || type.soundname == ""
            || active.entry?.isDeleted == true || active.entry?.isDisabled == true
            || (active.entry != nil && active.entry?.alertType !== type) {
            stopAlarmSound(alertKind: active.kind, cycleID: active.cycleID)
        } else {
            soundPlayer?.retryInterruptedPlayback()
        }
    }

    // MARK: - Split Watch notifications

    /// The Watch reports that the user opened, dismissed or snoozed one of its glucose alarms.
    /// A Watch snooze uses this alarm's configured snooze period, as the phone's Snooze action does.
    func receiveWatchAlarmAck(_ ack: DirectWatchSplitAlarmAck) {
        guard !ack.isTest else {
            // A response to an Alarm Type test: no snooze and no change to any Split Watch alarm.
            trace("in receiveWatchAlarmAck, response to a test alarm ignored", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            return
        }
        guard let alertKind = AlertKind(splitWatchAlert: ack.alert) else { return }
        trace("in receiveWatchAlarmAck, Watch %{public}@ alert '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .info, ack.snoozed ? "snoozed" : "acknowledged", alertKind.descriptionForLogging())
        let answered = splitWatchAlarms?.userResponded(ack.alert, respondedAt: ack.at, readingAt: ack.readingAt) ?? false
        if !ack.snoozed, answered, alertKind == .missedreading {
            // As dismissing the phone's Missed Reading notification does: plan it again in 5 minutes.
            // The Watch re-arms its own Missed Reading by the same interval.
            snooze(alertKind: .missedreading, snoozePeriodInMinutes: Int(SplitWatchAlarmPolicy.missedReadingRearmMinutes), response: nil)
            return
        }
        guard ack.snoozed else { return }
        let (currentAlertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
        // An offline Watch queues its snooze. Apply only the part that has not expired yet.
        let remainingMinutes = Int(currentAlertEntry.alertType.snoozeperiod) - Int(max(0, Date().timeIntervalSince(ack.at)) / 60)
        guard remainingMinutes > 0 else { return }
        snooze(alertKind: alertKind, snoozePeriodInMinutes: remainingMinutes, response: nil)
    }

    /// Glucose snoozes for the Watch's own phone-away alerts, so a snooze on either device holds on both.
    func watchAlarmSnoozes(now: Date = Date()) -> DirectWatchAlarmSnoozes {
        var snoozes = DirectWatchAlarmSnoozes()
        // Only kinds this Watch build knows: an older build cannot decode the others.
        let watchKinds = splitWatchAlarms?.watchLink().splitAlerts ?? DirectWatchAlertPolicy.GlucoseAlert.thresholdAlerts
        for alertKind in AlertKind.allCases {
            // Skip the phone's own 5-minute pause after raising an alarm: it is not a user snooze, and
            // sent to the Watch it could silence the Watch's repeat while the phone waits for a response.
            guard let alert = alertKind.splitWatchAlert, watchKinds.contains(alert),
                  let remainingSeconds = getSnoozeParameters(alertKind: alertKind).getSnoozeValue().remainingSeconds,
                  remainingSeconds > ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes * 60 else { continue }
            snoozes.until[alert] = now.addingTimeInterval(TimeInterval(remainingSeconds))
        }
        snoozes.all = UserDefaults.standard.snoozeAllAlertsUntilDate.flatMap { $0 > now ? $0 : nil }
        return snoozes
    }

    /// A response on the phone (open, dismiss, snooze) also answers a Split Watch alarm of that kind.
    private func splitWatchAlarmAnswered(_ alertKind: AlertKind) {
        if let alert = alertKind.splitWatchAlert { splitWatchAlarms?.userResponded(alert) }
    }

    private func publishWatchAlarmSnoozes() {
        watchAlarmSnoozesChanged?(watchAlarmSnoozes())
    }

    /// The alarm's own notification, or the escalation backstop of a Split Watch alarm of that kind.
    private func isAlertNotification(_ identifier: String, of alertKind: AlertKind) -> Bool {
        identifier == alertKind.notificationIdentifier()
            || alertKind.splitWatchAlert.map { identifier == SplitWatchAlarmCoordinator.backstopIdentifier(for: $0) } == true
    }

    /// The pending phone notification that sounds a Split Watch alarm nobody answered, even if iOS
    /// has suspended the app. It carries the sound in the notification, so it follows the Silent switch.
    private func splitWatchBackstopContent(from content: UNMutableNotificationContent, soundFileName: String?) -> UNNotificationContent {
        let backstop = (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        // An attachment file can only be added once. Keep it for the phone's own notification.
        backstop.attachments = []
        if let soundFileName {
            backstop.sound = soundFileName.isEmpty ? nil : UNNotificationSound(named: UNNotificationSoundName(soundFileName))
        } else {
            backstop.sound = .default
        }
        return backstop
    }

    /// Split: the phone's Missed Reading after it left it to the Watch. Called when nobody answered by
    /// the escalation time, or when the Watch can no longer alarm (possibly before the reading is due).
    /// Not yet due: the phone's own notification for the due time, exactly as in Traditional mode.
    /// Due or overdue: a notification now, the phone's repeating notification after that, and the
    /// in-app sound when the Alarm Type has Override Mute. A newer reading ends the missed reading.
    private func missedReadingOnPhone(content: UNMutableNotificationContent, readingAt: Date?, dueAt: Date,
                                      repeatSeconds: Int) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            if let readingAt,
               let latest = self.bgReadingsAccessor.getLatestBgReadings(limit: 1, howOld: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false).first,
               latest.timeStamp > readingAt.addingTimeInterval(DirectWatchAlertPolicy.sameReadingTolerance) {
                trace("split watch alarm: missed reading not sounded on the phone, a newer reading arrived", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info)
                return
            }
            let identifier = AlertKind.missedreading.notificationIdentifier()
            let remaining = Int(ceil(dueAt.timeIntervalSinceNow))
            if remaining > 0 {
                self.addMissedReadingRequest(UNNotificationRequest(identifier: identifier, content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(max(60, remaining)), repeats: true)))
                trace("split watch alarm: missed reading scheduled on the phone for its due time, in %{public}@ seconds", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, remaining.description)
                return
            }
            self.addMissedReadingRequest(UNNotificationRequest(identifier: SplitWatchAlarmCoordinator.backstopIdentifier(for: .missedReading),
                                                               content: content, trigger: nil))
            self.addMissedReadingRequest(UNNotificationRequest(identifier: identifier, content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(max(60, repeatSeconds)), repeats: true)))
            trace("split watch alarm: missed reading sounds on the phone now", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: AlertKind.missedreading.rawValue, activity: .raised)))
            self.soundOverdueMissedReadingIfNeeded()
        }
    }

    private func addMissedReadingRequest(_ request: UNNotificationRequest) {
        uNUserNotificationCenter.add(request) { [log = self.log] error in
            if let error {
                trace("Unable to Add Notification Request %{public}@ (%{public}@)", log: log, category: ConstantsLog.categoryAlertManager, type: .error, request.identifier, error.localizedDescription)
            }
        }
    }

    // MARK: - Overdue Missed Reading with Override Mute

    /// The Missed Reading alarm is a scheduled notification with the sound inside it, so the Silent
    /// switch silences it. The app is still woken while readings are missing (a transmitter that
    /// connects without glucose, a heartbeat). Each wake asks whether the app should sound it.
    /// True when the alarm is overdue (now >= last reading + delay), not snoozed, and the app has not
    /// already sounded it in this cycle: at most once per delay period, and again only after that.
    static func overdueMissedReadingShouldSound(now: Date, lastReadingAt: Date, delayInMinutes: Int,
                                                lastSoundedAt: Date?, snoozed: Bool) -> Bool {
        guard delayInMinutes > 0, !snoozed else { return false }
        let period = TimeInterval(delayInMinutes * 60)
        guard now >= lastReadingAt.addingTimeInterval(period) else { return false }
        // A sound for an earlier gap (before the latest reading) does not count.
        guard let lastSoundedAt, lastSoundedAt >= lastReadingAt, lastSoundedAt <= now else { return true }
        return now >= lastSoundedAt.addingTimeInterval(period)
    }

    /// Plays an overdue Missed Reading alarm through the app's sound player when its Alarm Type has
    /// Override Mute on, the same way an immediate alarm sounds (presentImmediateSound: Missed
    /// Reading never repeats; vibrates once if Vibrate is on). The scheduled notification stays as
    /// the backstop. Tapping or snoozing that notification, opening the app or a new reading stops it.
    /// - returns: true if the sound was started
    @discardableResult
    func soundOverdueMissedReadingIfNeeded(now: Date = Date()) -> Bool {
        // Split: this wake may be past a Missed Reading's escalation time, or the Watch may no longer
        // be able to alarm. Either sounds it on the phone now. While the phone still waits for the
        // Watch, the Watch raises it and the phone stays quiet.
        splitWatchAlarms?.escalateOverdue()
        if splitWatchAlarms?.isWaiting(.missedReading) == true { return false }
        let alertMayFire = UserDefaults.standard.isMaster || UserDefaults.standard.followerBackgroundKeepAliveType != .disabled
        guard alertMayFire else { return false }
        if let snoozeAll = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAll > now { return false }
        guard let lastBgReading = bgReadingsAccessor.getLatestBgReadings(limit: 1, howOld: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false).first else { return false }
        let (entry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: .missedreading, forWhen: now, alertTypesAccessor: alertTypesAccessor)
        let alertType = entry.alertType
        guard !entry.isDisabled, alertType.enabled, alertType.overridemute else { return false }
        guard Self.overdueMissedReadingShouldSound(now: now, lastReadingAt: lastBgReading.timeStamp, delayInMinutes: Int(entry.value),
                                                   lastSoundedAt: overdueMissedReadingSoundedAt,
                                                   snoozed: getSnoozeParameters(alertKind: .missedreading).getSnoozeValue().isSnoozed) else { return false }
        // As in checkAlertAndFire: the app cannot play the default iOS sound, so it plays the xDrip sound.
        let soundFileName = resolvedSoundFileName(for: alertType) ?? "xdripalert.aif"
        guard soundFileName != "" else { return false }
        overdueMissedReadingSoundedAt = now
        trace("in soundOverdueMissedReadingIfNeeded, missed reading overdue by %{public}@ minutes, playing alarm sound (Override Mute)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: AlertKind.missedreading.rawValue, activity: .raised)), Int(now.timeIntervalSince(lastBgReading.timeStamp) / 60 - Double(entry.value)).description)
        presentImmediateSound(alertKind: .missedreading, alertType: alertType, entry: entry, soundFileName: soundFileName, content: UNMutableNotificationContent())
        if alertType.vibrate {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
        return true
    }

    // MARK: - Alarm Type tests (Settings > Alarm Types)

    static let testAlarmNotificationIdentifier = "xDripAlarmTypeTest"

    /// A test sound played by the app (Override Mute on) stops by itself after this time.
    static let testAlarmMaximumPlaybackSeconds: TimeInterval = 30

    /// The Alarm Type values a test uses. The editor passes its draft, so unsaved changes can be tested.
    struct TestAlarmSettings: Equatable {
        let name: String
        let soundName: String?
        let overrideMute: Bool
        let repeatSound: Bool
        let vibrate: Bool
    }

    /// How a real immediate alarm with these settings sounds (see checkAlertAndFire and presentImmediateSound).
    enum TestAlarmSound: Equatable {
        /// "No Sound" selected: vibration only, if enabled.
        case none
        /// Override Mute on: the app plays the file (ignores the Silent switch), the notification has no sound.
        case player(fileName: String, repeats: Bool)
        /// Override Mute off: the sound is in the notification. nil is the default iOS sound.
        case notification(fileName: String?)
    }

    static func testAlarmSound(for settings: TestAlarmSettings) -> TestAlarmSound {
        let fileName = resolvedSoundFileName(soundName: settings.soundName)
        if fileName == "" { return .none }
        // As in checkAlertAndFire: the app cannot play the default iOS sound, so it plays the xDrip sound.
        if settings.overrideMute { return .player(fileName: fileName ?? "xdripalert.aif", repeats: settings.repeatSound) }
        return .notification(fileName: fileName)
    }

    /// Settings > Alarm Types "Test on iPhone". After delay (so the user can lock the phone), posts
    /// "TEST: <name>" and sounds it as a real immediate alarm with these settings would.
    /// It does not change snoozes, the active alarm or Split Watch notifications.
    func testAlarmOnPhone(_ settings: TestAlarmSettings, after delay: TimeInterval) {
        trace("in testAlarmOnPhone, test alarm in %{public}@ seconds", log: log, category: ConstantsLog.categoryAlertManager, type: .info, Int(delay).description)
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "xDripAlarmTypeTest") {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.fireTestAlarm(settings)
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    /// Posts the test notification now. A sound the app plays stops after
    /// testAlarmMaximumPlaybackSeconds, when the notification is opened, or when a real alarm sounds.
    func fireTestAlarm(_ settings: TestAlarmSettings) {
        let content = UNMutableNotificationContent()
        content.title = Texts_AlertTypeSettingsView.testAlarmNotificationTitle + settings.name
        content.body = Texts_AlertTypeSettingsView.testAlarmNotificationBody

        switch Self.testAlarmSound(for: settings) {
        case .none:
            break
        case .notification(let fileName):
            content.sound = fileName.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
        case .player(let fileName, let repeats):
            if activeAlarm != nil {
                // Never interrupt a real alarm for a test.
                trace("in fireTestAlarm, a real alarm is sounding, test sound not played", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            } else if let soundPlayer {
                let cycleID = UUID().uuidString
                testAlarmCycleID = cycleID
                let repeatVibration: (() -> Void)? = settings.vibrate ? { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) } : nil
                soundPlayer.playSound(soundFileName: fileName, repeatSound: repeats, repeatVibration: repeatVibration) { [weak self] in
                    guard let self, self.testAlarmCycleID == cycleID else { return }
                    self.testAlarmCycleID = nil
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.testAlarmMaximumPlaybackSeconds) { [weak self] in
                    self?.stopTestAlarm(cycleID: cycleID)
                }
            }
        }

        uNUserNotificationCenter.add(UNNotificationRequest(identifier: Self.testAlarmNotificationIdentifier, content: content, trigger: nil)) { [weak self] error in
            guard let self else { return }
            trace("in fireTestAlarm, test notification %{public}@ %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: error == nil ? .info : .error, error == nil ? "posted" : "failed", error?.localizedDescription ?? "")
        }

        if settings.vibrate {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    /// Stops the test sound, unless a real alarm has taken over the player. A cycleID stops only that test.
    func stopTestAlarm(cycleID: String? = nil) {
        guard let current = testAlarmCycleID, cycleID == nil || cycleID == current else { return }
        testAlarmCycleID = nil
        guard activeAlarm == nil else { return }
        soundPlayer?.stopPlaying()
    }

    var isTestAlarmSounding: Bool { testAlarmCycleID != nil }

    /// Settings > Alarm Types "Test on Watch". After delay, sends a test alarm to the Watch: live
    /// when its app is reachable, otherwise queued so the Watch posts it when its app next wakes.
    /// The completion runs on the main queue with what happened. Responses on the Watch are ignored:
    /// a test never snoozes and never starts or ends an escalation.
    func testAlarmOnWatch(name: String, after delay: TimeInterval, completion: @escaping (SplitWatchTestResult) -> Void) {
        guard let splitWatchAlarms else {
            DispatchQueue.main.async { completion(.notReachable(reason: "no Watch connection on this iPhone")) }
            return
        }
        let title = Texts_AlertTypeSettingsView.testAlarmNotificationTitle + name
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            splitWatchAlarms.sendTest(title: title, body: Texts_AlertTypeSettingsView.testAlarmNotificationBody,
                                      alertTypeName: name, completion: completion)
        }
    }

    // MARK: - private helper functions
    
    /// Checks group of alerts - Not to be used for alerts with delay (ie missedreading)
    /// - parameters:
    ///     - alertGroup : array of AlertKind, function loops through alerts, as soon as one of them is snoozed, returns false. This is for example to allow that low alert goes off while very low is snoozed. In this case the array will be .verylow, .low  .verylow will be checked first
    ///     - checkAlertAndFireHelper : a function that will check the alert and if necessary fire (or plan it if for example missed reading alert)
    /// - returns:
    ///     - returns false early as soon as it finds a snoozed alert
    ///     - if no alert is snoozed, then returns true if as soon as one of the  alerts in the array is triggered
    private func checkAlertGroupAndFire(_ alertGroup: [AlertKind], _ checkAlertAndFireHelper: (_: AlertKind) -> Bool) -> Bool {
        for alertKind in alertGroup {
            // first check if the alert needs to fire, even if the alert would be snoozed, this will ensure logging.
            if checkAlertAndFireHelper(alertKind) { return true }
            
            if let remainingSeconds = getSnoozeParameters(alertKind: alertKind).getSnoozeValue().remainingSeconds {
                trace("in checkAlertGroupAndFire before calling getSnoozeValue for alert '%{public}@', remaining seconds = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging(), remainingSeconds.description)
            }
            
            // if alertKind is snoozed then we don't want to check the next alert (example if verylow is snoozed then don't check low)
            if getSnoozeParameters(alertKind: alertKind).getSnoozeValue().isSnoozed { return false }
        }
        
        return false
    }
    
    /// Recalculates the missed reading notification after its settings or saved snooze have changed.
    private func rescheduleMissedReadingAlert() {
        // Remove the previous schedule even if the alert is now disabled or no reading is available.
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])
        // Including a Split wait for the Watch; checkAlertAndFire below plans it again if still needed.
        splitWatchAlarms?.cancelMissedReading()

        // Ignore sensor and age so pre-snooze and unsnooze also work while readings are missing.
        let latestBgReadings = bgReadingsAccessor.getLatestBgReadings(limit: 1, howOld: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
        if let lastBgReading = latestBgReadings.first {
            _ = checkAlertAndFire(alertKind: .missedreading, lastBgReading: lastBgReading, lastButOneBgReading: nil, lastCalibration: nil, transmitterBatteryInfo: nil)
        }
    }

    /// will
    /// - remove any pending missed reading alert
    /// - create a new one repeating, repeat time will be equal to delay of first alert (that's what iOS allows us to do)
    private func scheduleMissedReadingAlert(snoozePeriodInMinutes: Int, content: UNNotificationContent) {
        // Missed-reading alerts report missing data, so they do not need a generated trend image.
        // Keep snoozed alerts text-only too, including notifications created by an older build.
        guard let content = content.mutableCopy() as? UNMutableNotificationContent else { return }
        content.attachments = []
        if content.categoryIdentifier == snoozeCategoryIdentifier {
            content.categoryIdentifier = textOnlySnoozeCategoryIdentifier
        }

        // remove any planned missed reading alerts
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])
        
        // replan missed reading alert, repeating with delay of snoozePeriodInMinutes
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(Double(snoozePeriodInMinutes) * 60.0), repeats: true)
        
        // create the notificationrequest
        let notificationRequest = UNNotificationRequest(identifier: AlertKind.missedreading.notificationIdentifier(), content: content, trigger: trigger)
        
        // Add Request to User Notification Center
        uNUserNotificationCenter.add(notificationRequest) { error in
            if let error = error {
                trace("Unable to Add Notification Request %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
            } else {
                trace("Scheduled missed reading alert with delay (and repeat) %{public}@ minutes", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, snoozePeriodInMinutes.description)
            }
        }
    }
    
    /// will check if the alert of type alertKind needs to be fired and also fires it, plays the sound, and if yes returns true, otherwise false
    private func checkAlertAndFire(alertKind: AlertKind, lastBgReading: BgReading?, lastButOneBgReading: BgReading?, lastCalibration: Calibration?, transmitterBatteryInfo: TransmitterBatteryInfo?, deviceStatus: NotLoopingDeviceStatus? = nil) -> Bool {
        /// This is only for missed reading alert. How many minutes between now and the moment the snooze expires (meaning when is it not snoozed anymore)
        ///
        /// will be initialized later
        var minimumDelayInSecondsToUse: Int?
        
        let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        let snoozeValue = getSnoozeParameters(alertKind: alertKind).getSnoozeValue()
        let snoozeAllIsActive = UserDefaults.standard.snoozeAllAlertsUntilDate.map { $0 > Date() } ?? false
        var conditionIsSuppressedBySnooze = snoozeAllIsActive
        
        if let remainingSeconds = getSnoozeParameters(alertKind: alertKind).getSnoozeValue().remainingSeconds {
            // snoozed state is informational, not an actual alert. Moved to .debug
            trace("in checkAlertAndFire before calling getSnoozeValue for alert '%{public}@', remaining seconds = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging(), remainingSeconds.description)
        }

        // check if snoozed
        if snoozeValue.isSnoozed {
            // depending on alertKind, check if the alert is snoozed. For missedreading, behaviour for snoozed alert is different than for the other alerts
            switch alertKind {
            case .missedreading: // any alert type that would be configured with a delay
                if getSnoozeParameters(alertKind: alertKind).snoozePeriodInMinutes > 0, let snoozeTimeStamp = getSnoozeParameters(alertKind: alertKind).snoozeTimeStamp {
                    // Round up so rebuilding the notification cannot make it fire before snooze expiry.
                    minimumDelayInSecondsToUse = Int(ceil(Date(timeInterval: TimeInterval(Double(getSnoozeParameters(alertKind: alertKind).snoozePeriodInMinutes) * 60.0), since: snoozeTimeStamp).timeIntervalSinceNow))
                    trace("in checkAlertAndFire, minimumDelayInSecondsToUse = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, minimumDelayInSecondsToUse!.description)
                } // if snoozePeriodInMinutes or snoozeTimeStamp is nil (which shouldn't be the case) continue without taking into account the snooze status
                
            default:
                trace("in checkAlertAndFire, alert '%{public}@' is currently snoozed", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                conditionIsSuppressedBySnooze = true
            }
        }
        
        // get the applicable current and next alertType from core data
        let (currentAlertEntry, nextAlertEntry) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
        
        validateRepeatingAlarm()
        if activeAlarm?.kind == alertKind, activeAlarm?.repeats == true { return false }

        // first we'll check if the user has intentionally disabled the alert kind. If so, then just return without doing any more
        if currentAlertEntry.isDisabled {
            trace("in checkAlertAndFire, alert '%{public}@' is disabled", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
            return false
        }
        
        // check if alert is required
        let (alertNeeded, alertBody, alertTitle, delayInSeconds) = alertKind.alertNeeded(currentAlertEntry: currentAlertEntry, nextAlertEntry: nextAlertEntry, lastBgReading: lastBgReading, lastButOneBgReading, lastCalibration: lastCalibration, transmitterBatteryInfo: transmitterBatteryInfo, deviceStatus: deviceStatus)

        // A low initial Voltage B is not trustworthy during the configured initial period of Dexcom
        // hardware life. G5/G6/ONE use the transmitter start date. G7/ONE+/Stelo use the sensor
        // start date. This gate affects only notification firing. The raw response remains available
        // to device details, Battery History, Loop metadata and Nightscout.
        if alertNeeded,
           let transmitterBatteryInfo = transmitterBatteryInfo,
           case .dexcom(let family, _, _, _, _, _) = transmitterBatteryInfo,
           DexcomBatteryAlertPolicy.shouldSuppress(
               alertKind: alertKind,
               hardwareStartDate: blePeripheralAccessor.activeDexcomBatteryStartDate(for: family)
            ) {
            trace(
                "alert '%{public}@' condition was met but the Dexcom battery is still within its initial %{public}@-hour settling period",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                alertKind.descriptionForLogging(),
                ConstantsAlerts.dexcomBatteryAlertSuppressionPeriodInHours.description
            )
            return false
        }

        if alertNeeded, conditionIsSuppressedBySnooze {
            trace(
                "alert '%{public}@' condition was met but the alert is snoozed",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .suppressedBySnooze)),
                alertKind.descriptionForLogging()
            )
            return false
        }
        
        // create a new property for delayInSeconds, if it's nil then set to 0 - because returnvalue might either be nil or 0, to be treated in the same way
        var delayInSecondsToUse = delayInSeconds == nil ? 0 : delayInSeconds!
        
        // if it's a delayed alert and if the alert is snoozed, then delay is either the momoment the alert expires, or the calculated delay, the maximu of the to values
        if let minimumDelayInSecondsToUse = minimumDelayInSecondsToUse {
            if minimumDelayInSecondsToUse > delayInSecondsToUse {
                // internal scheduling detail moved to debug
                trace("    increasing delayInSecondsToUse to %{public}@, because the alert is snoozed", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, minimumDelayInSecondsToUse.description)
                delayInSecondsToUse = minimumDelayInSecondsToUse
            }
        }
        
        // A missed reading alert may already be overdue when it is unsnoozed or its settings change.
        // Keep it repeating, with the minimum 60-second interval allowed by iOS.
        if alertKind == .missedreading {
            delayInSecondsToUse = max(60, delayInSecondsToUse)
        }

        let alertMayFire = UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType != .disabled)
        if alertNeeded && alertMayFire {
            // alert needs to be raised
            
            // the applicable alertentry
            var applicableAlertType = currentAlertEntry.alertType
            
            // if delayInSecondsToUse > 0, then possibly we need to use another alertType
            if delayInSecondsToUse > 0, let nextAlertEntry = nextAlertEntry {
                // if start of nextAlertEntry < start of currentAlertEntry, then ad 24 hours, because it means the nextAlertEntry is actually the one of the day after
                var nextAlertEntryStartValueToUse = nextAlertEntry.start
                if nextAlertEntry.start < currentAlertEntry.start {
                    nextAlertEntryStartValueToUse += nextAlertEntryStartValueToUse + 24 * 60
                }

                // check if current time + delayInSeconds falls within timezone of nextAlertEntry
                if Date().minutesSinceMidNightLocalTime() + delayInSecondsToUse / 60 > nextAlertEntryStartValueToUse {
                    applicableAlertType = nextAlertEntry.alertType
                }
            }

            // create the content for the alert notification, set body and text, category and also attachments and userInfo dict if available
            let content = UNMutableNotificationContent()
            
            // High, Low, Very High and Very Low carry the reading, unit and trend in the title and
            // the body, so it shows on the banner, the lock screen and the Watch without opening the
            // notification. Keep not looping minimal. Other alerts keep the shared prefix, title and value format
            let glucoseText = lastBgReading.flatMap { reading in
                alertKind.glucoseNotificationText(valueText: reading.finalValue.mgDlToMmolAndToString(mgDl: isMgDl), isMgDl: isMgDl,
                                                  trendArrow: reading.hideSlope ? nil : reading.slopeArrow())
            }
            if let alertTitle = alertTitle, let alertBody = alertBody {
                if alertKind == .notlooping {
                    content.title = alertTitle
                } else if let glucoseText {
                    content.title = glucoseText.title
                    content.body = glucoseText.body
                } else {
                    content.title = alertKind.alertUrgencyType().alertTitlePrefix + " " + alertTitle.uppercased() + " " + alertBody
                }
            }
            
            // Only glucose thresholds and rate-of-change alerts need glucose context.
            // Device, calibration and missing-data warnings remain text-only.
            let includesGlucose: Bool
            switch alertKind {
            case .verylow, .low, .high, .veryhigh, .fastdrop, .fastrise:
                includesGlucose = true
            case .missedreading, .calibration, .batterylow, .phonebatterylow, .notlooping,
                 .sensorTransmitterFailure, .dexcomG5BatteryLow, .dexcomG7BatteryLow, .sensorEndingSoon, .sensorExpectedExpiry:
                includesGlucose = false
            }

            // now let's start creating the custom content
            var alertNotificationDictionary = AlertNotificationDictionary()
            
            alertNotificationDictionary.alertTitle = alertKind.alertTitle().uppercased()
            alertNotificationDictionary.alertUrgencyTypeRawValue = alertKind.alertUrgencyType().rawValue
            
            // Supply glucose values and timestamps only to alerts that use the expanded chart.
            let hoursOfBgReadingsToSend: Double = ConstantsGlucoseChartSwiftUI.hoursToShowNotificationExpanded
            
            let bgReadings = includesGlucose ? bgReadingsAccessor.getLatestBgReadings(limit: nil, fromDate: Date().addingTimeInterval(-3600 * hoursOfBgReadingsToSend), forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false) : []
            
            if bgReadings.count > 0 {
                alertNotificationDictionary.isMgDl = isMgDl
                alertNotificationDictionary.slopeOrdinal = 0
                alertNotificationDictionary.deltaValueInUserUnit = 0
                alertNotificationDictionary.urgentLowLimitInMgDl = UserDefaults.standard.urgentLowMarkValue
                alertNotificationDictionary.lowLimitInMgDl = UserDefaults.standard.lowMarkValue
                alertNotificationDictionary.urgentHighLimitInMgDl = UserDefaults.standard.urgentHighMarkValue
                alertNotificationDictionary.highLimitInMgDl = UserDefaults.standard.highMarkValue
                
                // add delta and slope if available
                if bgReadings.count > 1 {
                    var previousValueInUserUnit = 0.0
                    var actualValueInUserUnit = 0.0
                    
                    previousValueInUserUnit = bgReadings[0].previousLiveValue(for: bgReadings[1]).mgDlToMmol(mgDl: isMgDl)
                    actualValueInUserUnit = bgReadings[0].finalValue.mgDlToMmol(mgDl: isMgDl)
                    
                    // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
                    if !isMgDl {
                        previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
                        actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
                    }
                    
                    alertNotificationDictionary.deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
                    
                    alertNotificationDictionary.slopeOrdinal = bgReadings[0].slopeOrdinal()
                }
                
                // create a new array, append all data and then assign that to the dictionary
                var bgReadingValues: [Double] = []
                var bgReadingDatesAsDouble: [Double] = []
                
                for bgReading in bgReadings {
                    bgReadingValues.append(bgReading.finalValue)
                    bgReadingDatesAsDouble.append(bgReading.timeStamp.timeIntervalSince1970)
                }
                
                alertNotificationDictionary.bgReadingValues = bgReadingValues
                alertNotificationDictionary.bgReadingDatesAsDouble = bgReadingDatesAsDouble
            }
            
            // check that we can correctly serialize the dictionary data and if so, add it to the notification content
            if let userInfo = alertNotificationDictionary.asDictionary {
                content.userInfo = userInfo
            }
            
            // Render only for a glucose alert that will actually be submitted. A failed render
            // must omit the thumbnail rather than attach an image from an earlier reading.
            // Rendering is optional: never block a background caller waiting for the UI thread.
            // High, Low, Very High and Very Low: the thumbnail is the reading itself (big digits, red
            // for Very, yellow otherwise). The chart stays in the expanded notification (userInfo).
            // Optional: if drawing or writing fails, the notification goes without an image.
            if glucoseText != nil, let lastBgReading,
               let imageData = GlucoseAlarmNotificationImage.pngData(valueText: lastBgReading.finalValue.mgDlToMmolAndToString(mgDl: isMgDl),
                                                                    unit: GlucoseAlarmNotificationText.unit(isMgDl: isMgDl),
                                                                    trendArrow: lastBgReading.hideSlope ? nil : lastBgReading.slopeArrow(),
                                                                    urgent: alertKind.isUrgentGlucoseThreshold) {
                let thumbnailURL = URL.documentsDirectory.appendingPathComponent("\(ConstantsGlucoseChartSwiftUI.filenameNotificationThumbnailImage).png")
                do {
                    try imageData.write(to: thumbnailURL)
                    content.attachments = [try UNNotificationAttachment(identifier: "thumbnail", url: thumbnailURL, options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false])]
                } catch {
                    content.attachments = []
                    trace("in checkAlerts, failed to create glucose value notification image: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
                }
            } else if includesGlucose, !bgReadings.isEmpty, Thread.isMainThread {
                // Reuse the expanded-chart fetch, but retain the thumbnail's shorter history window.
                let thumbnailStart = Date().addingTimeInterval(-3600 * ConstantsGlucoseChartSwiftUI.hoursToShowNotificationThumbnailImage)
                let thumbnailReadings = bgReadings.filter { $0.timeStamp >= thumbnailStart }
                let chart = GlucoseChartView(glucoseChartType: .notificationImageThumbnail,
                    bgReadingValues: thumbnailReadings.map(\.finalValue), bgReadingDates: thumbnailReadings.map(\.timeStamp),
                    isMgDl: isMgDl, urgentLowLimitInMgDl: UserDefaults.standard.urgentLowMarkValue,
                    lowLimitInMgDl: UserDefaults.standard.lowMarkValue, highLimitInMgDl: UserDefaults.standard.highMarkValue,
                    urgentHighLimitInMgDl: UserDefaults.standard.urgentHighMarkValue, liveActivityType: .normal,
                    hoursToShowScalingHours: nil, glucoseCircleDiameterScalingHours: nil, overrideChartHeight: nil,
                    overrideChartWidth: nil, highContrast: nil)
                let imageData = thumbnailReadings.isEmpty ? nil : MainActor.assumeIsolated { ImageRenderer(content: chart).uiImage?.pngData() }
                if let imageData {
                    let thumbnailURL = URL.documentsDirectory.appendingPathComponent("\(ConstantsGlucoseChartSwiftUI.filenameNotificationThumbnailImage).png")
                    do {
                        try imageData.write(to: thumbnailURL)
                        content.attachments = [try UNNotificationAttachment(identifier: "thumbnail", url: thumbnailURL, options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false])]
                    } catch {
                        trace("in checkAlerts, failed to create notification thumbnail: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
                    }
                }
            }

            // Every alert category requests dismissal callbacks so an explicit swipe-away can enter
            // the Activity Log. Alerts configured for snooze additionally expose the Snooze action.
            content.categoryIdentifier = applicableAlertType.snooze
                ? (includesGlucose ? snoozeCategoryIdentifier : textOnlySnoozeCategoryIdentifier)
                : dismissCategoryIdentifier

            // The sound
            // depending on mute override off or on, the sound will either be added to the notification content, or will be played by code here respectively - except if delayInSecondsToUse > 0, in which case we must use the sound in the notification
            //
            // soundToSet is the sound that will be played,
            // if soundToSet is nil ==> then default sound must be used,
            // if soundToSet = "" , empty string ==> no sound needs to be played
            // Start with default sound
            var soundToSet: String?
            
            // if applicableAlertType.soundname is nil, then keep soundToSet nil, otherwise find the sound file name
            if let alertTypeSoundName = applicableAlertType.soundname {
                if alertTypeSoundName == "" {
                    // no sound to play
                    soundToSet = ""
                } else {
                    // a sound name has been found in the alertType different from empty string (ie a sound must be played and it's not the default iOS sound)
                    // need to find the corresponding sound file name in ConstantsSounds
                    // start by setting it to to xdripalert, because the soundname found in the alert type might not be found in the list of sounds stored in the resources (although that shouldn't happen)
                    soundToSet = "xdripalert.aif"
                    soundloop: for sound in ConstantsSounds.allCases {
                        // ConstantsSounds defines available sounds. Per case there a string which is the soundname as shown in the UI and the filename of the sound in the Resources folder, seperated by backslash
                        // get array of indexes, of location of "/"
                        let indexOfBackSlash = sound.rawValue.indexes(of: "/")
                        // define range to get the soundname (as shown in UI)
                        let soundNameRange = sound.rawValue.startIndex..<indexOfBackSlash[0]
                        // now get the soundName in a string
                        let soundName = String(sound.rawValue[soundNameRange])
                        // check if it matches the soundname in the alerttype
                        if soundName == alertTypeSoundName {
                            // get indexOfBackSlash[0] + 1 because we don't need to backslash
                            let indexOfBackSlashPlusOne = sound.rawValue.index(after: indexOfBackSlash[0])
                            // get the range of the filename where the sound is stored
                            let soundFileNameRange = indexOfBackSlashPlusOne..<sound.rawValue.endIndex
                            // now get the filename
                            soundToSet = String(sound.rawValue[soundFileNameRange])
                            break soundloop
                        }
                    }
                }
            }
            // now we have the name of the file that has the soundfilename, we'll use it later to assign it to the content
            
            // if soundToSet == nil, it means user selected the default iOS sound in the alert type, however we don't have the mp3, so if override mute is on and delayInSeconds = nil, then we need to be able to play the sound here with the soundplayer, so we set soundToSet to xdrip sound
            if soundToSet == nil && applicableAlertType.overridemute && delayInSecondsToUse == 0 {
                soundToSet = "xdripalert.aif"
            }
            
            if delayInSecondsToUse > 0 {
                if let soundToSet {
                    if !soundToSet.isEmpty {
                        content.sound = UNNotificationSound(named: UNNotificationSoundName(soundToSet))
                    }
                } else {
                    content.sound = UNNotificationSound(named: UNNotificationSoundName(""))
                }
            }

            // Sound, notification and vibration on the phone. Split Watch notifications may run this
            // later, as the escalation of an alarm nobody answered on the Watch.
            let soundOnPhone: () -> Void = { [weak self] in
                guard let self else { return }
                if delayInSecondsToUse == 0 {
                    self.presentImmediateSound(alertKind: alertKind, alertType: applicableAlertType, entry: currentAlertEntry, soundFileName: soundToSet, content: content)
                }

                // create the trigger, only for notifications with delay
                var trigger: UNTimeIntervalNotificationTrigger?
                if delayInSecondsToUse > 0 {
                    // set repeats to true
                    trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(Double(delayInSecondsToUse)), repeats: true)
                }

                // create the notificationrequest
                let notificationRequest = UNNotificationRequest(identifier: alertKind.notificationIdentifier(), content: content, trigger: trigger)

                // Add Request to User Notification Center
                self.uNUserNotificationCenter.add(notificationRequest) { error in
                    if let error = error {
                        trace("Unable to Add Notification Request %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
                        if !content.attachments.isEmpty {
                            content.attachments = []
                            let fallbackNotificationRequest = UNNotificationRequest(identifier: alertKind.notificationIdentifier(), content: content, trigger: notificationRequest.trigger)
                            self.uNUserNotificationCenter.add(fallbackNotificationRequest) { fallbackError in
                                if let fallbackError = fallbackError {
                                    trace("Unable to Add Notification Request without attachment %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, fallbackError.localizedDescription)
                                } else {
                                    trace("in checkAlert, added notification request without attachment for alert '%{public}@'", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                                }
                            }
                        }
                    } else {
                        trace("in checkAlert, added notification request for alert '%{public}@'", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                    }
                }

                // if vibrate required , and if delay is nil, then vibrate
                if delayInSecondsToUse == 0, currentAlertEntry.alertType.vibrate {
                    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                }
            }

            // Split Watch notifications: a connected Watch sounds immediate glucose alarms and the
            // phone escalates if nobody answers. Every other case sounds on the phone right now.
            // Missed Reading (planned, due at missedReadingDueAt) goes the same way while the Watch is able.
            let missedReadingDueAt = Date().addingTimeInterval(TimeInterval(delayInSecondsToUse))
            if delayInSecondsToUse == 0, let splitWatchAlert = alertKind.splitWatchAlert, let splitWatchAlarms,
               splitWatchAlarms.offerToWatch(alert: splitWatchAlert, readingAt: lastBgReading?.timeStamp, title: content.title, body: content.body,
                                             backstopContent: splitWatchBackstopContent(from: content, soundFileName: soundToSet),
                                             firePhone: soundOnPhone) {
                trace("in checkAlert, alert '%{public}@' left to the Watch, phone escalates if unanswered (Split Watch notifications)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
            } else if alertKind == .missedreading, delayInSecondsToUse > 0, let splitWatchAlarms,
                      splitWatchAlarms.offerMissedReadingToWatch(dueAt: missedReadingDueAt,
                                                                 readingAt: lastBgReading?.timeStamp,
                                                                 backstopContent: splitWatchBackstopContent(from: content, soundFileName: soundToSet),
                                                                 firePhone: missedReadingOnPhone(content: content, readingAt: lastBgReading?.timeStamp,
                                                                                                 dueAt: missedReadingDueAt,
                                                                                                 repeatSeconds: Int(currentAlertEntry.value) * 60)) {
                trace("in checkAlert, missed reading left to the Watch, phone escalates if unanswered (Split Watch notifications)", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            } else {
                soundOnPhone()
            }

            // snooze default period, to avoid that alert goes off every minute for Libre 2, except if it's a delayed alert (for delayed alerts it looks a bit risky to me)
            if delayInSecondsToUse == 0, alertKind != .notlooping {
                trace("in checkAlert, snoozing alert '%{public}@' for %{public}@ minutes", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes.description)
                
                getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes)
            }
            
            // log the result
            if delayInSecondsToUse == 0 {
                trace("in checkAlert, raising alert '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .raised)), alertKind.descriptionForLogging())
            } else {
                let delayInMinutes = Int(round(Double(delayInSecondsToUse) / 60.0))
                trace("in checkAlert, scheduling future alert '%{public}@' with a delay of %{public}@ minutes", log: log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .scheduled(minutes: delayInMinutes))), alertKind.descriptionForLogging(), (Int(round(Double(delayInSecondsToUse) / 60 * 10)) / 10).description)
            }

            // check if app is allowed to send local notification and if not write info to trace
            UNUserNotificationCenter.current().getNotificationSettings { notificationSettings in
                
                switch notificationSettings.authorizationStatus {
                case .denied:
                    trace("   notificationSettings.authorizationStatus = denied", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .notificationsDenied)))
                case .notDetermined:
                    trace("   notificationSettings.authorizationStatus = notDetermined", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info)
                case .authorized, .ephemeral:
                    break
                case .provisional:
                    trace("   notificationSettings.authorizationStatus = provisional", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info)
                @unknown default:
                    trace("   notificationSettings.authorizationStatus is not recognised by this app version", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error)
                }
            }
            
            return true
            
        } else {
            if !UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled {
                trace("in checkAlert, there's no need to raise alert '%{public}@' because we're in follower mode and keep-alive is disabled", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging())
            } else {
                trace("in checkAlert, there's no need to raise alert '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging())
            }
            return false
        }
    }
    
    // helper method used during intialization of AlertManager
    private func initAlertNotificationIdentiferArray() {
        for alertKind in AlertKind.allCases {
            guard alertKind != .notlooping, !alertKind.isSensorExpiryReminder else { continue }
            alertNotificationIdentifers.append(alertKind.notificationIdentifier())
        }
    }
    
    /// adds the alert notification categories to the existing categories
    /// - parameters:
    ///     - existingCategories : notification categories that currently exist
    private func setAlertNotificationCategories(_ existingCategories: Set<UNNotificationCategory>) {
        // create var equal to existingCategories so we can add new categories
        var mutableExistingCategories = existingCategories
        
        // create the snooze action
        let action = UNNotificationAction(identifier: snoozeActionIdentifier, title: Texts_Alerts.snooze, options: [])
        
        // create the category - add option customDismissAction, this to make sure userNotificationCenter with didReceive will be called, which in turn will stop the soundPlayer, otherwise the user would dismiss the notification but in case off override mute, the sound keeps on playing
        let generalCategory = UNNotificationCategory(identifier: snoozeCategoryIdentifier, actions: [action], intentIdentifiers: [], options: [.customDismissAction])

        // A category is still required to receive dismiss callbacks when the alert's configured type
        // does not expose a Snooze action. This changes no visible notification controls.
        let dismissCategory = UNNotificationCategory(
            identifier: dismissCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        
        // add the category to the UNUserNotificationCenter
        mutableExistingCategories.insert(UNNotificationCategory(identifier: textOnlySnoozeCategoryIdentifier, actions: [action], intentIdentifiers: [], options: [.customDismissAction]))
        mutableExistingCategories.insert(generalCategory)
        mutableExistingCategories.insert(dismissCategory)
        
        // get UNUserNotificationCenter and set new list of categories
        UNUserNotificationCenter.current().setNotificationCategories(mutableExistingCategories)
    }

    /// when user changes M5Stack related settings, then the transmitter need to get that info, add observers
    private func addObservers() {
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.missedReadingAlertChanged.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.notLoopingAlertChanged.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue, options: .new, context: nil)
    }

    private func clearNotLoopingNotifications() {
        guard protectedAlarmNotificationIdentifier != AlertKind.notlooping.notificationIdentifier() else { return }
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [AlertKind.notlooping.notificationIdentifier()])
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.notlooping.notificationIdentifier()])
    }

    private func notLoopingNotificationThrottleHasExpired() -> Bool {
        guard let notLoopingLastNotificationDate else { return true }

        return Date().timeIntervalSince(notLoopingLastNotificationDate) >= TimeInterval(ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes * 60)
    }

    private func resetNotLoopingNotificationThrottle() {
        notLoopingLastNotificationDate = nil
    }

    deinit {
        if let alarmConfigurationObserver { NotificationCenter.default.removeObserver(alarmConfigurationObserver) }
        ApplicationManager.shared.removeClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyStopPlayingSound)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.missedReadingAlertChanged.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.notLoopingAlertChanged.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue)
    }
}

extension AlertManager: SensorHealthOneOffAlarmRaising {}

/// The reading drawn as a notification thumbnail for High, Low, Very High and Very Low alarms:
/// big bold digits over the unit and trend, on red (Very) or yellow. Nil if drawing fails.
enum GlucoseAlarmNotificationImage {
    static let size = CGSize(width: 300, height: 300)

    static func pngData(valueText: String, unit: String, trendArrow: String?, urgent: Bool) -> Data? {
        let value = valueText.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        let background = urgent ? UIColor(red: 0.84, green: 0.11, blue: 0.11, alpha: 1) : UIColor(red: 1, green: 0.80, blue: 0, alpha: 1)
        let foreground = urgent ? UIColor.white : UIColor.black
        let secondLine = [unit, trendArrow?.trimmingCharacters(in: .whitespaces) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")

        // Largest bold size at which the value fits with a margin.
        let maxWidth = size.width - 40
        var valueSize: CGFloat = 160
        var valueAttributes: [NSAttributedString.Key: Any] = [:]
        var valueBounds = CGSize.zero
        repeat {
            valueAttributes = [.font: UIFont.systemFont(ofSize: valueSize, weight: .heavy), .foregroundColor: foreground]
            valueBounds = (value as NSString).size(withAttributes: valueAttributes)
            valueSize -= 6
        } while valueBounds.width > maxWidth && valueSize > 30
        let lineAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 48, weight: .semibold), .foregroundColor: foreground]
        let lineBounds = secondLine.isEmpty ? .zero : (secondLine as NSString).size(withAttributes: lineAttributes)
        let gap: CGFloat = secondLine.isEmpty ? 0 : 4
        let top = (size.height - valueBounds.height - gap - lineBounds.height) / 2

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            background.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 56).fill()
            (value as NSString).draw(at: CGPoint(x: (size.width - valueBounds.width) / 2, y: top), withAttributes: valueAttributes)
            if !secondLine.isEmpty {
                (secondLine as NSString).draw(at: CGPoint(x: (size.width - lineBounds.width) / 2, y: top + valueBounds.height + gap),
                                              withAttributes: lineAttributes)
            }
        }
        return data.isEmpty ? nil : data
    }
}
