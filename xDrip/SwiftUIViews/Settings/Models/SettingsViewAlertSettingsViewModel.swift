import Foundation
import AVFoundation

fileprivate enum Setting:Int, CaseIterable {
    
    /// alert types
    case alertTypes = 0
    
    /// alerts
    case alerts = 1
    
    /// volume test for sound played by soundPlayer
    case volumeTestSoundPlayer = 2
    
    /// volume test for sound play in iOS notification
    case volumeTestiOSSound = 3

    /// Controls iOS notifications for flatline and temporary sensor issues.
    /// Home banners remain available. Terminal failures use the main Alerts screen setting.
    case sensorHealthNotifications = 4

    /// Selects the oversized picker for snoozing an active alarm.
    case preferLargeSnoozeScreen = 5

    /// Traditional (iPhone sounds every alarm) or Split (connected Watch sounds glucose alarms).
    case watchNotifications = 6

    /// Split only: minutes without a Watch response before the iPhone sounds the alarm.
    case splitWatchEscalation = 7
    
}

enum AlertSettingsRowGroup {
    case alertTypes
    case alerts
    case sensorHealth
    case watchNotifications
    case volumeTests
}

/// conforms to SettingsViewModelProtocol for all alert settings in the first sections screen
struct SettingsViewAlertSettingsViewModel:SettingsViewModelProtocol {

    private let rowGroup: AlertSettingsRowGroup

    init(rowGroup: AlertSettingsRowGroup = .alertTypes) {
        self.rowGroup = rowGroup
    }
    
    // MARK: - Native SwiftUI rows

    func settingsSectionTitle() -> String? {
        switch rowGroup {
        case .alertTypes, .alerts:
            return nil
        case .sensorHealth, .watchNotifications:
            return nil
        case .volumeTests:
            return Texts_SettingsView.volumeTestsSectionTitle
        }
    }

    func settingsSectionFooter() -> String? {
        switch rowGroup {
        case .alertTypes:
            return Texts_SettingsView.alertTypesSectionFooter
        case .alerts:
            return Texts_SettingsView.alertsSectionFooter
        case .sensorHealth:
            return Texts_SettingsView.sensorHealthNotificationsFooter
        case .watchNotifications:
            guard UserDefaults.standard.watchAlarmMode == .split else { return Texts_SettingsView.watchNotificationsFooter }
            return Texts_SettingsView.watchNotificationsFooter + "\n\n" + Self.splitWatchStatusText()
        case .volumeTests:
            return nil
        }
    }

    func settingsRows(sectionID: Int) -> [SettingsRow] {
        switch rowGroup {
        case .alertTypes:
            return [
                nativeSettingsRow(id: "alerts.alertTypes", index: Setting.alertTypes.rawValue, sectionID: sectionID)
            ]
        case .alerts:
            return [
                nativeSettingsRow(id: "alerts.alerts", index: Setting.alerts.rawValue, sectionID: sectionID),
                // Keep this presentation preference beside the Alarms destination it affects.
                nativeSettingsRow(
                    id: "alerts.preferLargeSnoozeScreen",
                    index: Setting.preferLargeSnoozeScreen.rawValue,
                    sectionID: sectionID
                )
            ]
        case .sensorHealth:
            return [
                nativeSettingsRow(
                    id: "alerts.sensorHealthNotifications",
                    index: Setting.sensorHealthNotifications.rawValue,
                    sectionID: sectionID
                )
            ]
        case .watchNotifications:
            return [
                nativeSettingsRow(id: "alerts.watchNotifications", index: Setting.watchNotifications.rawValue, sectionID: sectionID),
                nativeSettingsRow(
                    id: "alerts.splitWatchEscalation",
                    index: Setting.splitWatchEscalation.rawValue,
                    sectionID: sectionID,
                    isVisible: UserDefaults.standard.watchAlarmMode == .split
                )
            ]
        case .volumeTests:
            return [
                volumeTestRow(id: "alerts.volumeTestiOSSound", index: Setting.volumeTestiOSSound.rawValue, sectionID: sectionID, symbolName: "bell"),
                volumeTestRow(id: "alerts.volumeTestSoundPlayer", index: Setting.volumeTestSoundPlayer.rawValue, sectionID: sectionID, symbolName: "bell.slash")
            ]
        }
    }

    /// Builds the volume-test rows as visible action rows while keeping the original
    /// selection logic below. These rows play a sound immediately, so they should
    /// look tappable instead of reading like passive settings values.
    private func volumeTestRow(id: String, index: Int, sectionID: Int, symbolName: String) -> SettingsRow {
        var row = nativeSettingsRow(id: id, index: index, sectionID: sectionID)
        row.icon = SettingsIcon(symbolName: symbolName, color: .accentColor)
        row.titleColor = .accentColor
        return row
    }


    func storeMessageHandler(messageHandler: ((String, String) -> Void)) {
        // this ViewModel does need to send back messages to the viewcontroller asynchronously
    }
    
    func completeSettingsViewRefreshNeeded(index: Int) -> Bool {
        // The escalation row is shown only in Split mode.
        return Setting(rawValue: index) == .watchNotifications
    }
        
    func isEnabled(index: Int) -> Bool {
        return true
    }

    func settingsToggle(index: Int) -> SettingsToggleControl? {
        switch Setting(rawValue: index) {
        case .sensorHealthNotifications:
            return SettingsToggleControl(
                isOn: { UserDefaults.standard.sensorHealthNotificationsEnabled },
                setIsOn: { UserDefaults.standard.sensorHealthNotificationsEnabled = $0 }
            )
        case .preferLargeSnoozeScreen:
            return SettingsToggleControl(
                isOn: { UserDefaults.standard.preferLargeSnoozeScreen },
                setIsOn: { UserDefaults.standard.preferLargeSnoozeScreen = $0 }
            )
        default:
            return nil
        }
    }
    
    func onRowSelect(index: Int) -> SettingsSelectedRowAction {
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Setting in SettingsViewAlertSettingsViewModel onRowSelect") }

        switch setting {
        case .alertTypes:
            return .performSegue(withIdentifier: SettingsSegueIdentifier.settingsToAlertTypeSettings.rawValue, sender: nil)
        case .alerts:
            return .performSegue(withIdentifier: SettingsSegueIdentifier.settingsToAlertSettings.rawValue, sender: nil)
        case .sensorHealthNotifications:
            return .nothing
        case .preferLargeSnoozeScreen:
            return .nothing

        case .watchNotifications:
            let modes = WatchAlarmMode.allCases
            return .selectFromList(title: Texts_SettingsView.watchNotifications, data: modes.map(\.settingsTitle),
                                   selectedRow: modes.firstIndex(of: UserDefaults.standard.watchAlarmMode),
                                   actionTitle: nil, cancelTitle: nil, actionHandler: { index in
                                       guard modes.indices.contains(index) else { return }
                                       UserDefaults.standard.watchAlarmMode = modes[index]
                                   }, cancelHandler: nil, didSelectRowHandler: nil)

        case .splitWatchEscalation:
            let options = SplitWatchAlarmPolicy.escalationDelayOptionsInMinutes
            return .selectFromList(title: Texts_SettingsView.splitWatchEscalation, data: options.map(Self.minutesText),
                                   selectedRow: options.firstIndex(of: UserDefaults.standard.splitWatchAlarmEscalationMinutes),
                                   actionTitle: nil, cancelTitle: nil, actionHandler: { index in
                                       guard options.indices.contains(index) else { return }
                                       UserDefaults.standard.splitWatchAlarmEscalationMinutes = options[index]
                                   }, cancelHandler: nil, didSelectRowHandler: nil)
            
        case .volumeTestSoundPlayer:
            
            // here the volume of the soundplayer will be tested.
            // soundplayer is used for alerts with override mute = on, except for missed reading alerts or any other delayed alert
            
            // create a soundplayer
            let soundPlayer = SoundPlayer()
            
            // start playing the xdripalert.aif
            soundPlayer.playSound(soundFileName: "xdripalert.aif")
            
            return SettingsSelectedRowAction.showInfoText(title: Texts_Common.warning, message: Texts_SettingsView.volumeTestSoundPlayerExplanation, actionHandler: {
                
                // user clicked ok, which will close the pop up and also player should stop playing
                soundPlayer.stopPlaying()
                
            })
            
        case .volumeTestiOSSound:

            // here the iOS sound volume will be tested.
            // this volume is used for alerts with override mute = off, and for missed reading alerts
            // we use a notification for that with sound = xdripalert.aif
            // The app is in the foreground  now (otherwise user wouldn't be able to select this option)
            //    the RootViewController is conforming to UNUserNotificationCenterDelegate. As soon as notification content is added to uNUserNotificationCenter, the function userNotificationCenter willPresent will be called. There the completionHandler with .sound is called, which will cause the sound to be played
            
            // define and set the content
            let content = UNMutableNotificationContent()
            // body and title will not be shown, because app is in the foreground
            content.body = "will not be shown"
            content.title = "will not be shown"
            // sound
            content.sound = UNNotificationSound.init(named: UNNotificationSoundName.init("xdripalert.aif"))
            // notification request
            let notificationRequest = UNNotificationRequest(identifier: ConstantsNotifications.notificationIdentifierForVolumeTest, content: content, trigger: nil)
            // Add Request to User Notification Center
            UNUserNotificationCenter.current().add(notificationRequest)
            
            return SettingsSelectedRowAction.showInfoText(title: Texts_Common.warning, message: Texts_SettingsView.volumeTestiOSSoundExplanation, actionHandler: nil)
            
        }
    }
    
    func storeRowReloadClosure(rowReloadClosure: ((Int) -> Void)) {}
    
    func sectionTitle() -> String? {
        return Texts_SettingsView.sectionTitleAlerting
    }
    
    func numberOfRows() -> Int {
        return Setting.allCases.count
    }

    
    func settingsRowText(index: Int) -> String {
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Setting in SettingsViewAlertSettingsViewModel onRowSelect") }
        
        switch setting {
            
        case .alertTypes:
            return Texts_SettingsView.labelAlertTypes
        case .alerts:
            return Texts_SettingsView.labelAlerts
        case .sensorHealthNotifications:
            return Texts_SettingsView.sensorHealthNotifications
        case .preferLargeSnoozeScreen:
            return Texts_SettingsView.preferLargeSnoozeScreen
        case .watchNotifications:
            return Texts_SettingsView.watchNotifications
        case .splitWatchEscalation:
            return Texts_SettingsView.splitWatchEscalation
            
        case .volumeTestSoundPlayer:
            return Texts_SettingsView.volumeTestSoundPlayer
            
        case .volumeTestiOSSound:
            return Texts_SettingsView.volumeTestiOSSound
            
        }
    }
    
    func accessoryType(index: Int) -> SettingsAccessory {
        
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Section") }
        
        switch setting {

        case .alertTypes, .alerts:
            
            return .disclosure

        case .sensorHealthNotifications, .preferLargeSnoozeScreen:
            return .none

        case .watchNotifications, .splitWatchEscalation:
            return .disclosure
            
        case .volumeTestSoundPlayer, .volumeTestiOSSound:
            
            return .none
            
        }
        
    }
    
    func detailedText(index: Int) -> String? {
        switch Setting(rawValue: index) {
        case .watchNotifications:
            return UserDefaults.standard.watchAlarmMode.settingsTitle
        case .splitWatchEscalation:
            return Self.minutesText(UserDefaults.standard.splitWatchAlarmEscalationMinutes)
        default:
            return nil
        }
    }

    /// What the Watch last reported, so a Watch that can never alarm (notifications off) is visible here.
    static func splitWatchStatusText(now: Date = .now) -> String {
        let status: String
        switch DirectWatchSettings.splitWatchCapability(sessionReady: true, now: now) {
        case .able:
            status = Texts_SettingsView.splitWatchStatusAble
        case .notConfigured:
            status = Texts_SettingsView.splitWatchStatusNotConfigured
        case .noStatus:
            status = Texts_SettingsView.splitWatchStatusNoStatus
        case .notificationsOff(let authorization):
            status = String(format: Texts_SettingsView.splitWatchStatusNotificationsOff, authorization)
        case .splitNotConfirmed:
            status = Texts_SettingsView.splitWatchStatusSplitNotConfirmed
        case .notCollecting(let lastHeard):
            status = String(format: Texts_SettingsView.splitWatchStatusNotCollecting,
                            lastHeard.map { "\(Int(now.timeIntervalSince($0) / 60)) \(Texts_Common.minutes)" } ?? "-")
        case .onCharger:
            status = Texts_SettingsView.splitWatchStatusOnCharger
        case .statusStale(let at):
            status = String(format: Texts_SettingsView.splitWatchStatusStale,
                            "\(max(0, Int(now.timeIntervalSince(at) / 60))) \(Texts_Common.minutes)")
        }
        guard let raised = DirectWatchSettings.lastRaisedAlarm() else { return status }
        return status + " " + String(format: Texts_SettingsView.splitWatchLastRaised, raised.alert.rawValue,
                                     raised.raisedAt.formatted(date: .omitted, time: .shortened))
    }

    private static func minutesText(_ minutes: Int) -> String {
        "\(minutes) \(Texts_Common.minutes)"
    }
    
}

private extension WatchAlarmMode {
    var settingsTitle: String {
        switch self {
        case .traditional: return Texts_SettingsView.watchNotificationsTraditional
        case .split: return Texts_SettingsView.watchNotificationsSplit
        }
    }
}
