import Foundation

/// all texts for Alert Type Settings Views related texts
class Texts_AlertTypeSettingsView {
    static private let filename = "AlertTypesSettingsView"
    
    // MARK: - Title of the screen
    
    static let alertTypesScreenTitle: String = {
        return NSLocalizedString("alerttypessettingsview_screentitle", tableName: filename, bundle: Bundle.main, value: "Alarm Types", comment: "shown on top of the screen that allows user to view all the alert types or add a new alert type")
    }()
    
    static let editAlertTypeScreenTitle: String = {
        return NSLocalizedString("alerttypesettingsview_screentitle", tableName: filename, bundle: Bundle.main, value: "Edit Alarm Type", comment: "shown on top of the screen that allows user to edit an alert type")
    }()
    
    static let alertTypeName: String = {
        return NSLocalizedString("alerttypesettingsview_name", tableName: filename, bundle: Bundle.main, value: "Name", comment: "when editing an alert type, field title for name")
    }()

    static let alertTypeVibrate: String = {
        return NSLocalizedString("alerttypesettingsview_vibrate", tableName: filename, bundle: Bundle.main, value: "Vibrate", comment: "when editing an alert type, field title for Vibrate")
    }()
    
    static let alertTypeSnoozeViaNotification: String = {
        return NSLocalizedString("alerttypesettingsview_snoozevianotification", tableName: filename, bundle: Bundle.main, value: "Snooze Via Notification", comment: "when editing an alert type, field title for Snooze Via Notification")
    }()
    
    static let alertTypeDefaultSnoozePeriod: String = {
        return NSLocalizedString("alerttypesettingsview_defaultsnoozeperiod", tableName: filename, bundle: Bundle.main, value: "Default Snooze Time", comment: "when editing an alert type, field title for Snooze Period")
    }()
    
    static let alertTypeOverrideMute: String = {
        return NSLocalizedString("alerttypesettingsview_overridemute", tableName: filename, bundle: Bundle.main, value: "Override Mute", comment: "when editing an alert type, field title for Override Mute")
    }()
    
    static let previewAlert = NSLocalizedString("alerttypesettingsview_previewalert", tableName: filename, bundle: .main, value: "Preview Alert", comment: "Play or pause the current alarm sound")

    static let testSectionTitle = NSLocalizedString("alerttypesettingsview_testsection", tableName: filename, bundle: .main, value: "Test This Alarm", comment: "Section header for the buttons that test an alarm type on the iPhone and on the Watch")

    static let testOnPhone = NSLocalizedString("alerttypesettingsview_testonphone", tableName: filename, bundle: .main, value: "Test on iPhone", comment: "Button that raises a test alarm with this alarm type on the iPhone")

    static let testOnWatch = NSLocalizedString("alerttypesettingsview_testonwatch", tableName: filename, bundle: .main, value: "Test on Watch", comment: "Button that sends a test alarm with this alarm type to the Apple Watch")

    static let testOnPhoneScheduled = NSLocalizedString("alerttypesettingsview_testonphonescheduled", tableName: filename, bundle: .main, value: "Test alarm in 5 seconds. You can lock the iPhone now.", comment: "Shown after tapping Test on iPhone")

    static let testOnWatchSending = NSLocalizedString("alerttypesettingsview_testonwatchsending", tableName: filename, bundle: .main, value: "Sending to the Watch in 5 seconds…", comment: "Shown after tapping Test on Watch, while waiting for the Watch")

    static let testOnWatchDelivered = NSLocalizedString("alerttypesettingsview_testonwatchdelivered", tableName: filename, bundle: .main, value: "Delivered now: the Watch confirmed it showed the test alarm.", comment: "Shown when the Watch confirmed it showed the test alarm")

    static let testOnWatchNotReachable = NSLocalizedString("alerttypesettingsview_testonwatchnotreachable_reason", tableName: filename, bundle: .main, value: "Not sent: %@. This live test needs xDrip open on the Watch. Real Split alarms do not depend on it: the Watch raises them from its own readings while its app is asleep.", comment: "Shown when the test could not be sent live to the Watch; %@ is the WatchConnectivity reason")

    static let testOnWatchRefused = NSLocalizedString("alerttypesettingsview_testonwatchrefused", tableName: filename, bundle: .main, value: "The Watch refused: %@. Until notifications for xDrip are allowed on the Watch (Watch app on iPhone > Notifications > xDrip), the Watch cannot sound any alarm and the iPhone sounds them all.", comment: "Shown when the Watch replied that it cannot post the test alarm; %@ is its reason")

    static let testOnWatchFailed = NSLocalizedString("alerttypesettingsview_testonwatchfailed", tableName: filename, bundle: .main, value: "Send failed: %@", comment: "Shown when sending the test to the Watch failed; %@ is the error")

    static let testOnWatchNoReply = NSLocalizedString("alerttypesettingsview_testonwatchnoreply", tableName: filename, bundle: .main, value: "No reply from the Watch within 15 seconds. The Watch app may be on an older build or was suspended mid-test.", comment: "Shown when the Watch did not reply to the test alarm within 15 seconds")

    static let testFooter = NSLocalizedString("alerttypesettingsview_testfooter", tableName: filename, bundle: .main, value: "Uses the settings above, including unsaved changes. A test does not snooze or change any alarm.", comment: "Footer below the alarm type test buttons")

    static let testAlarmNotificationTitle = NSLocalizedString("alerttypesettingsview_testnotificationtitle", tableName: filename, bundle: .main, value: "TEST: ", comment: "Start of the title of a test alarm notification, followed by the alarm type name")

    static let testAlarmNotificationBody = NSLocalizedString("alerttypesettingsview_testnotificationbody", tableName: filename, bundle: .main, value: "This is a test alarm. Nothing is snoozed or changed.", comment: "Body of a test alarm notification")

    static let alertTypeRepeatSound = NSLocalizedString("alerttypesettingsview_repeatsound", tableName: filename, bundle: .main, value: "Repeat Sound", comment: "Repeat immediate alarm audio until acknowledged")

    static let alertTypeSound: String = {
        return NSLocalizedString("alerttypesettingsview_sound", tableName: filename, bundle: Bundle.main, value: "Sound", comment: "when editing an alert type, field title for Sound")
    }()
    
    static let alertTypeDefaultIOSSound: String = {
        return NSLocalizedString("alerttypesettingsview_defaultiossound", tableName: filename, bundle: Bundle.main, value: "iOS Sound", comment: "when editing an alert type, if alert type sound name is default iOS sound")
    }()
    
    static let alertTypeGiveAName: String = {
        return NSLocalizedString("alerttypesettingsview_givename", tableName: filename, bundle: Bundle.main, value: "Alarm Name", comment: "when editing the name of an alert type, ")
    }()

    static let alertTypeGiveSnoozePeriod: String = {
        return NSLocalizedString("alerttypesettingsview_givesnoozeperiod", tableName: filename, bundle: Bundle.main, value: "Snooze Time in Minutes", comment: "when editing the snoozeperiod of an alert type, ")
    }()
    
    static let alertTypePickSoundName: String = {
        return NSLocalizedString("alerttypesettingsview_picksoundname", tableName: filename, bundle: Bundle.main, value: "Sound Name", comment: "when selecting the sound of an alert type, ")
    }()
    
    static let alertTypeNoSound: String = {
        return NSLocalizedString("alerttypesettingsview_nosound", tableName: filename, bundle: Bundle.main, value: "No Sound", comment: "when selecting the sound of an alert type, this is for no sound")
    }()
    
    static let alertTypeNameAlreadyExistsMessage: String = {
        return NSLocalizedString("alerttypenamealreadyexistsmessages", tableName: filename, bundle: Bundle.main, value: "An Alarm Type with this name already exists. Use a different name", comment: "when adding a new alert type, but the name is already used for another alert type, this is the error messages")
    }()

    static let confirmDeletionAlertType: String = {
        return NSLocalizedString("confirmdeletionalerttype", tableName: filename, bundle: Bundle.main, value: "Delete Alarm Type: ", comment: "when trying to delete an alert type, user needs to confirm first, this is the message")
    }()
    


}
