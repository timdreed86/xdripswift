//
//  DirectWatchCollector.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
@preconcurrency import CoreBluetooth
import Combine
import UserNotifications
import WatchConnectivity
import WatchKit

/// Collects native readings on the Watch and retains them until the phone acknowledges them.
/// CoreBluetooth callbacks and collector state are handled on the main queue.
@MainActor final class DirectWatchCollector: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate, @preconcurrency DexcomG7AuthSessionTransport {
    struct CollectionFeedback: Equatable { let id = UUID(); let isPaused: Bool }
    @Published private(set) var status = TextsDirectWatch.collectionOff
    @Published private(set) var readings: [DirectWatchReading] = []
    @Published private(set) var collectionSessions: [DirectWatchCollectionSession] = []
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastConnectedAt: Date?
    @Published private(set) var phoneBLECollectionPaused = false
    @Published private(set) var collectionControl: DirectWatchCollectionControl?
    @Published private(set) var collectionFeedback: CollectionFeedback?
    // A local Watch choice, independent of phone configuration and collection pause/resume.
    // A missing key defaults to false, including upgrades from the automatic alert.
    @Published private(set) var missedReadingNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.missedReadingNotificationsKey)
    @Published private(set) var urgentLowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.urgentLowNotificationsKey)
    @Published private(set) var lowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.lowNotificationsKey)
    @Published private(set) var highNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.highNotificationsKey)
    @Published private(set) var urgentHighNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.urgentHighNotificationsKey)
    let uploadCoordinator: DirectWatchUploadCoordinator
    private var lastPhoneContactAt = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastPhoneContactKey) as? Date
    private var lastPublishedControlID: String?

    var isPaused: Bool {
        isConfigured && collectionControl?.connection == connectionIdentity && collectionControl?.isPaused == true
    }
    var collectionResumedAt: Date? { collectionControl?.resumedAt(for: connectionIdentity) }
    // Configured means a binding exists. Enabled additionally requires an available sensor
    // configuration and an unpaused local choice. Keep those states separate during suspension.
    private var collectionIsEnabled: Bool { isConfigured && configuration != nil && !isPaused }
    var collectionAllowsCloudUpload: Bool { collectionIsEnabled && !storageFailed }

    var latestReadingAt: Date? {
        guard let configuration else { return nil }
        return readings.first { $0.belongs(to: configuration) }?.measuredAt
    }

    @Published private(set) var isConfigured = false
    private(set) var configuration: DirectWatchConfiguration?
    private var connectionIdentity: DirectWatchConnectionIdentity?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var auth: CBCharacteristic?
    private var control: CBCharacteristic?
    private var authStream: CBCharacteristic?
    private var g7AuthSession: DexcomG7AuthSession?
    private var g7Authenticated = false
    private var g7GlucoseRequested = false
    private var g7AuthenticationBlocked = false
    private var authSent = false
    private var challengeSent = false
    private var clock: (seconds: UInt32, start: UInt32, epoch: Date)?
    private var timeout: Timer?
    private var connectionTimeout: Timer?
    private var connectionRequestedAt: Date?
    private var lastCycleCompletedAt: Date?
    private var failedConnectionAttempts = 0
    private var connectionIsActive = false
    private var cycleCompletedThisConnection = false
    private var delayOptionUnavailable = false
    private var lastRequestUsedDelayOption = false
    private var connectionRequestBlocked = false
    private var recoveryCallbackTimeout: Timer?
    private var pendingRecovery: DirectWatchCollectionPolicy.PendingRecovery?
    private var savedPeripheralRetryCount = 0
    private var discoveryFallbackStartedAt: Date?
    private var discoveryFallbackTimeout: Timer?
    private var isForeground = false
    private var liveSyncID: UUID?
    private var liveSyncStartedAt: Date?
    private var liveSyncTimeout: Timer?
    private var lastQueuedBatchData: Data?
    private var lastQueuedBatchAt = Date.distantPast
    private var lastSync = Date.distantPast
    // Separate timers let an Urgent Low alert follow a Low alert immediately.
    private var lastUrgentLowAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastUrgentLowAlertKey) as? Date
    private var lastLowAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastLowAlertKey) as? Date
    private var lastHighAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastHighAlertKey) as? Date
    private var lastUrgentHighAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastUrgentHighAlertKey) as? Date
    private var lastFastDropAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastFastDropAlertKey) as? Date
    private var lastFastRiseAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastFastRiseAlertKey) as? Date
    private var lastMissedReadingAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastMissedReadingAlertKey) as? Date
    /// The phone's glucose snoozes (source of truth), plus snoozes made here while the phone was away.
    private var alarmSnoozes = UserDefaults.standard.data(forKey: ConstantsDirectWatch.alarmSnoozesKey)
        .flatMap { try? JSONDecoder().decode(DirectWatchAlarmSnoozes.self, from: $0) } ?? DirectWatchAlarmSnoozes()
    /// Reading time of the last glucose alarm posted per kind, so own evaluation and a live copy
    /// from the phone never post the same alarm twice.
    private var lastRaisedReadings = UserDefaults.standard.data(forKey: ConstantsDirectWatch.lastRaisedReadingsKey)
        .flatMap { try? JSONDecoder().decode([DirectWatchAlertPolicy.GlucoseAlert: Date].self, from: $0) } ?? [:]
    /// Whether this Watch can sound Split alarms, as last reported to the phone. Nil until checked.
    @Published private(set) var alarmStatus: DirectWatchAlarmStatus?
    /// Split mode from the phone: the Watch raises the phone's glucose alarms from its own readings.
    var splitAlarmMode: Bool { configuration?.isSplitAlarmMode == true }
    private static let maximumJournalLines = 3000
    private static let journalFlushDelay: UInt64 = 1_000_000_000
    private var journal: [String] = []
    private var journalFlushTask: Task<Void, Never>?
    private var reportLogSnapshot: (id: String, data: Data, createdAt: TimeInterval)?
    private var pendingIDs: Set<String> = []
    private var configurationRevision: Double = 0
    private var storageFailed = false
    private var requestedNotifications = false

    private let service = CBUUID(string: "F8083532-849E-531C-C594-30F1F86A4EA5")
    private let advertisement = CBUUID(string: "FEBC")
    private let authUUID = CBUUID(string: "F8083535-849E-531C-C594-30F1F86A4EA5")
    private let controlUUID = CBUUID(string: "F8083534-849E-531C-C594-30F1F86A4EA5")
    private let authStreamUUID = CBUUID(string: "F8083538-849E-531C-C594-30F1F86A4EA5")
    private let storeURL = DirectWatchCompatibility.collectorStoreURL(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    private let logURL = DirectWatchCompatibility.logURL(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])

    // Bluetooth objects are transient. Persist only their identifier and recovery clocks so
    // watchOS restoration can reuse the same pending connection after an app update.
    private struct Store: Codable {
        var collectionControl: DirectWatchCollectionControl?
        var collectionSessions: [DirectWatchCollectionSession]?
        var configuration: DirectWatchConfiguration?
        var revision: Double
        var readings: [DirectWatchReading]
        var pendingIDs: Set<String>
        var peripheralID: UUID?
        var connectionRequestedAt: Date?
        var lastConnectedAt: Date?
        var lastCycleCompletedAt: Date?
        var delayOptionUnavailable: Bool?
        var connectionIdentity: DirectWatchConnectionIdentity?
        var isConfigured: Bool?
    }
    private var peripheralID: UUID?

    // MARK: - Initialization and stored data

    init(uploadCoordinator: DirectWatchUploadCoordinator? = nil) {
        self.uploadCoordinator = uploadCoordinator ?? DirectWatchUploadCoordinator()
        super.init()
        // Split alarms: the phone treats a Watch on its charger as unable to alarm.
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        // Pausing collection holds both queues. A request already sent can still finish.
        self.uploadCoordinator.nightscoutUploader.collectionAllowsUpload = { [weak self] in
            self?.collectionAllowsCloudUpload == true && self?.uploadCoordinator.cloudUploadEnabled == true
        }
        self.uploadCoordinator.dexcomShareUploader.collectionAllowsUpload = self.uploadCoordinator.nightscoutUploader.collectionAllowsUpload
        self.uploadCoordinator.nightscoutUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log(message) }
        }
        self.uploadCoordinator.dexcomShareUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log("Dexcom Share: \(message)") }
        }
        if let data = try? Data(contentsOf: storeURL) {
            do {
                let store = try JSONDecoder().decode(Store.self, from: data)
                restore(store)
            } catch {
                storageFailed = true
                status = TextsDirectWatch.storageReadFailed
            }
        }
        if let text = try? String(contentsOf: logURL, encoding: .utf8) { journal = text.components(separatedBy: "\n").filter { !$0.isEmpty } }
        if !storageFailed {
            self.uploadCoordinator.reconcileStagedReadings(in: readings)
        }
        configureG7Authentication()
        if configuration == nil && isConfigured { status = TextsDirectWatch.suspendedCheckPhone }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        log("Direct to Watch collector 11 launched, app build=\(build), pending=\(pendingCount), savedPeripheral=\(peripheralID != nil), delayOptionUnavailable=\(delayOptionUnavailable), recovery=backgroundWakeSavedRetry, background BLE remains subject to watchOS limits")
        if isPaused {
            status = TextsDirectWatch.paused
            // Restore only to cancel any OS-held connection left across a process restart.
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionRestoreIdentifierKey: DirectWatchCompatibility.centralRestorationIdentifier])
        }
        if collectionIsEnabled && !storageFailed {
            updateCollectionSessions()
            if save() { start() }
        }
        // Old automatic high and sensor alerts are no longer part of the Watch alert settings.
        clearNotifications(collectionIsEnabled && !storageFailed
                           ? ConstantsDirectWatch.glucoseNotificationIDs + ConstantsDirectWatch.sensorNotificationIDs
                           : ConstantsDirectWatch.notificationIDs)
        // Replace any legacy eleven-minute request, or cancel it for the default-off setting.
        updateMissedReadingNotification()
    }

    // A single snapshot defines both the on-disk format and rollback after a failed save.
    // Keep old optional fields decodable: phone and Watch updates need not happen together.
    private var storedState: Store {
        Store(collectionControl: collectionControl, collectionSessions: collectionSessions,
              configuration: configuration, revision: configurationRevision,
              readings: readings, pendingIDs: pendingIDs, peripheralID: peripheralID,
              connectionRequestedAt: connectionRequestedAt, lastConnectedAt: lastConnectedAt,
              lastCycleCompletedAt: lastCycleCompletedAt, delayOptionUnavailable: delayOptionUnavailable,
              connectionIdentity: connectionIdentity, isConfigured: isConfigured)
    }

    private func restore(_ store: Store) {
        collectionControl = store.collectionControl
        collectionSessions = store.collectionSessions ?? []
        configuration = store.configuration
        configurationRevision = store.revision
        readings = store.readings
        pendingIDs = store.pendingIDs
        peripheralID = store.peripheralID
        connectionRequestedAt = store.connectionRequestedAt
        lastConnectedAt = store.lastConnectedAt
        lastCycleCompletedAt = store.lastCycleCompletedAt
        delayOptionUnavailable = store.delayOptionUnavailable ?? false
        connectionIdentity = store.connectionIdentity ?? store.configuration?.connectionIdentity
        isConfigured = store.isConfigured ?? (store.configuration != nil)
        pendingCount = pendingIDs.count
    }

    /// A completed atomic write is the boundary for changing controls and acknowledging samples.
    @discardableResult private func save() -> Bool {
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(storedState)
            try data.write(to: storeURL, options: .atomic)
            pendingCount = pendingIDs.count
            return true
        } catch {
            status = String(format: TextsDirectWatch.storageSaveFailedFormat, error.localizedDescription)
            log(status)
            return false
        }
    }

    private func log(_ message: String) {
        journal.append("\(ISO8601DateFormatter().string(from: Date())) \(message)")
        if journal.count > Self.maximumJournalLines {
            journal.removeFirst(journal.count - Self.maximumJournalLines)
        }
        // Keep the journal available for export immediately. Batch disk writes during a burst of BLE or upload events.
        guard journalFlushTask == nil else { return }
        journalFlushTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: Self.journalFlushDelay) } catch { return }
            self?.flushJournal()
        }
    }

    private func flushJournal() {
        guard let journalFlushTask else { return }
        journalFlushTask.cancel()
        self.journalFlushTask = nil
        try? (journal.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
    }

    func recordPhoneLinkDiagnostic(_ message: String) {
        log("Phone link: \(message)")
    }

    // MARK: - Collection control

    func setPaused(_ paused: Bool) {
        guard isConfigured, let connectionIdentity, !storageFailed, paused != isPaused else { return }
        let control = DirectWatchCollectionControl(connection: connectionIdentity, isPaused: paused,
                                                    previousRevision: collectionControl?.revision ?? 0)
        if applyCollectionControl(control) {
            publishCollectionControl()
        }
    }

    func receiveCollectionControl(_ payload: [String: Any]) {
        guard let control = DirectWatchCollectionControl.decode(DirectWatchCompatibility.normalized(payload)),
              isConfigured, control.supersedes(collectionControl, for: connectionIdentity) else { return }
        if applyCollectionControl(control) { lastPublishedControlID = control.id }
    }

    /// Save the choice and its Watch-applied boundary before affecting Bluetooth.
    /// A failed write leaves the previous choice available for retry, rather than acknowledging it.
    @discardableResult private func applyCollectionControl(_ control: DirectWatchCollectionControl) -> Bool {
        let previous = collectionControl
        let previouslyPaused = isPaused
        let previousSessions = collectionSessions
        collectionControl = control
        updateCollectionSessions()
        guard save() else {
            collectionControl = previous
            collectionSessions = previousSessions
            return false
        }
        if isPaused {
            stop()
            status = TextsDirectWatch.paused
        } else { start() }
        updateMissedReadingNotification()
        log("Watch collection paused=\(isPaused), control=\(control.id)")
        publishCollectionFeedback(previouslyPaused: previouslyPaused)
        return true
    }

    private func publishCollectionFeedback(previouslyPaused: Bool) {
        guard isConfigured, let control = collectionControl, control.connection == connectionIdentity,
              control.isPaused != previouslyPaused else { return }
        collectionFeedback = CollectionFeedback(isPaused: control.isPaused)
        WKInterfaceDevice.current().play(control.isPaused ? .stop : .start)
    }

    private func updateCollectionSessions() {
        DirectWatchCollectionSession.update(&collectionSessions, collecting: collectionIsEnabled,
                                            connection: connectionIdentity, paused: isPaused, now: Date())
        // Retain recent empty sessions and every session referenced by stored readings.
        let referenced = Set(readings.compactMap(\.collectionSessionID))
        let recent = Set(collectionSessions.suffix(ConstantsDirectWatch.maximumRecentCollectionSessions).map(\.id))
        collectionSessions.removeAll { !recent.contains($0.id) && !referenced.contains($0.id) }
    }

    private func publishCollectionControl() {
        let session = WCSession.default
        guard let control = collectionControl, control.connection == connectionIdentity,
              control.id != lastPublishedControlID, session.activationState == .activated else { return }
        let payload = DirectWatchCompatibility.outgoing(control.payload)
        // Queue the choice even when the phone is away. A live message provides immediate feedback.
        session.transferUserInfo(payload)
        if session.isReachable {
            session.sendMessage(payload, replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    self?.recordLivePhoneContact()
                    self?.receiveCollectionControl(response)
                }
            }, errorHandler: nil)
        }
        lastPublishedControlID = control.id
    }

    // MARK: - Configuration

    @discardableResult func receiveConfiguration(_ payload: [String: Any]) -> Bool {
        let payload = DirectWatchCompatibility.normalized(payload)
        // Reject reordered snapshots and invalid clocks before mutating the current binding.
        guard let revision = payload["directWatchRevision"] as? Double, revision.isFinite,
              revision >= configurationRevision else { return false }
        let next = payload["directWatchEnabled"] as? Bool == false ? nil
            : (payload["directWatchConfiguration"] as? Data).flatMap { try? JSONDecoder().decode(DirectWatchConfiguration.self, from: $0) }
        guard payload["directWatchEnabled"] as? Bool == false || next?.isValid() == true else { return false }
        guard !storageFailed else { return false }
        if let phoneSyncDisabled = payload["directWatchPhoneSyncDisabled"] as? Bool {
            UserDefaults.standard.set(phoneSyncDisabled, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        }
        // A configuration transfer is also a background execution opportunity. Previously an
        // unchanged snapshot returned without checking the hours-old restored BLE request.
        // start() respects pause/suspension and connect() bounds recovery by request age.
        defer {
            start()
            updateMissedReadingNotification()
            refreshAlarmStatus()
        }
        if let paused = payload["directWatchPhonePaused"] as? Bool, paused != phoneBLECollectionPaused {
            phoneBLECollectionPaused = paused
            log("Phone BLE collection paused=\(paused)")
        }
        let configured = payload["directWatchConfigured"] as? Bool ?? (next != nil)
        let connectionChanged = next.map { $0.connectionIdentity != connectionIdentity } ?? false
        let sensorChanged = next.map { $0.sensorStartDate != configuration?.sensorStartDate } ?? false
        let pairingCodeChanged = configuration?.transmitterFamily == .g7
            && configuration?.transmitterID == next?.transmitterID
            && configuration?.slot == next?.slot
            && configuration?.pairingCode != next?.pairingCode
        let changed = configuration != next || configurationRevision != revision || isConfigured != configured
        let restartBluetooth = DirectWatchCollectionPolicy.requiresBluetoothRestart(previous: configuration, next: next)
        if let reason = payload["directWatchUnavailableReason"] as? String {
            if status != String(format: TextsDirectWatch.suspendedReasonFormat, reason) { log(String(format: TextsDirectWatch.suspendedReasonFormat, reason)) }
        }
        guard changed else {
            receiveCollectionControl(payload)
            uploadCoordinator.receiveConfiguration(payload)
            if isPaused { status = TextsDirectWatch.paused }
            else if let reason = payload["directWatchUnavailableReason"] as? String { status = String(format: TextsDirectWatch.suspendedReasonFormat, reason) }
            return true
        }
        let previousState = storedState
        let previouslyPaused = isPaused
        let previousConnection = connectionIdentity
        if restartBluetooth { stop() }
        if pairingCodeChanged { g7AuthSession?.updatePairingCode(next?.pairingCode) }
        // Suspension stops collection but keeps the binding for the same transmitter and slot.
        if connectionChanged {
            peripheralID = nil
            connectionIdentity = next?.connectionIdentity
        }
        if connectionChanged || sensorChanged {
            // A retained BLE target can be reused, but the previous sensor's connection time
            // must not count as a connection made for this sensor's new configuration.
            lastConnectedAt = nil
            lastCycleCompletedAt = nil
        }
        configuration = next
        isConfigured = configured
        if restartBluetooth { configureG7Authentication() }
        configurationRevision = revision
        // Apply configuration and any newer pause choice in one durable snapshot. In particular,
        // do not briefly start a newly received configuration whose accompanying choice is paused.
        let incomingControl = DirectWatchCollectionControl.decode(payload)
        let controlChanged = incomingControl?.supersedes(collectionControl, for: connectionIdentity) == true
        if controlChanged { collectionControl = incomingControl }
        updateCollectionSessions()
        guard save() else {
            // Leave the revision retryable. Without rollback an identical retransmission would
            // look already applied even though the new setup had never reached the disk.
            restore(previousState)
            configureG7Authentication()
            return false
        }
        uploadCoordinator.receiveConfiguration(payload)
        if controlChanged { lastPublishedControlID = incomingControl?.id }
        log("Configuration received, enabled=\(next != nil), slot=\(next?.slot ?? 0)")
        if isPaused {
            stop()
            status = TextsDirectWatch.paused
        } else if next != nil && (restartBluetooth || controlChanged) { start() }
        else if let reason = payload["directWatchUnavailableReason"] as? String { status = String(format: TextsDirectWatch.suspendedReasonFormat, reason) }
        // Only a pause/resume command on the current connection gets feedback. Initial
        // configuration and a new transmitter binding remain silent.
        if controlChanged && previousConnection == connectionIdentity {
            publishCollectionFeedback(previouslyPaused: previouslyPaused)
        }
        return true
    }

    // MARK: - App lifecycle

    func start() {
        guard collectionIsEnabled, configuration?.isValid() == true, !storageFailed else { return }
        uploadCoordinator.retryPendingUploads()
        requestNotificationAuthorization()
        if central == nil {
            status = TextsDirectWatch.waitingTransmitter
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionRestoreIdentifierKey: DirectWatchCompatibility.centralRestorationIdentifier])
        } else if central?.state == .poweredOn { connect() }
    }

    private func stop() {
        timeout?.invalidate()
        timeout = nil
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = nil
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = nil
        discoveryFallbackStartedAt = nil
        pendingRecovery = nil
        savedPeripheralRetryCount = 0
        failedConnectionAttempts = 0
        connectionIsActive = false
        connectionRequestBlocked = false
        lastRequestUsedDelayOption = false
        connectionRequestedAt = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        auth = nil
        control = nil
        authStream = nil
        g7AuthSession?.resetForConnection()
        status = TextsDirectWatch.collectionOff
        clearNotifications(ConstantsDirectWatch.notificationIDs)
    }

    func foreground() {
        isForeground = true
        log("App active, status=\(status)")
        refreshAlarmStatus()
        if collectionIsEnabled { start() }
        sync()
    }

    func background() {
        isForeground = false
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        if discoveryFallbackStartedAt != nil { finishDiscoveryFallback(reason: "Watch app backgrounded") }
        log("App entered background, status=\(status)")
        flushJournal()
    }

    @MainActor func handleBluetoothBackground() async {
        defer { flushJournal() }
        log("Bluetooth background task started")
        guard collectionIsEnabled else {
            sync()
            log("Bluetooth background task completed, collection inactive")
            return
        }
        connect()
        uploadCoordinator.retryPendingUploads()
        // Keep the granted task alive briefly for the asynchronous auth/time/glucose exchange.
        // This does not extend watchOS's Bluetooth budget or create additional runtime.
        for _ in 0..<15 {
            if Task.isCancelled || !collectionIsEnabled { break }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { break }
            // G7 has no G6 time-response tuple. Use the common completion flag so a finished
            // G7 exchange does not keep every granted background task alive for all 15 seconds.
            if cycleCompletedThisConnection && peripheral?.state != .connected && !uploadCoordinator.isUploading { break }
        }
        sync()
        log("Bluetooth background task completed")
    }

    // These timers are installed on the collector's main run loop, so the
    // callback can stay synchronous with the Bluetooth state it inspects.
    private func scheduleTimer(after interval: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
    }

    // MARK: - Connection and recovery

    private func connect() {
        guard let central, central.state == .poweredOn, collectionIsEnabled, !storageFailed, !g7AuthenticationBlocked, !connectionRequestBlocked else { return }
        if pendingRecovery != nil {
            if let peripheral {
                if peripheral.state == .disconnected { completePendingRecovery(for: peripheral) }
                else if isForeground && recoveryCallbackTimeout == nil { awaitPendingCancellation(of: peripheral, checksRemaining: 3) }
            }
            return
        }
        if let discoveryFallbackStartedAt {
            if !isForeground || Date().timeIntervalSince(discoveryFallbackStartedAt) >= DirectWatchCollectionPolicy.discoveryFallbackLimit {
                finishDiscoveryFallback(reason: isForeground ? "discovery window elapsed" : "Watch app backgrounded")
            } else if !central.isScanning {
                central.scanForPeripherals(withServices: [advertisement])
                log("Resumed foreground discovery fallback, saved peripheral retained")
            }
            return
        }
        if let peripheral, peripheral.state == .connected {
            if !connectionIsActive { centralManager(central, didConnect: peripheral) }
            return
        }
        if let peripheral, peripheral.state == .connecting {
            if connectionRequestedAt == nil {
                connectionRequestedAt = .now
                _ = save()
            }
            let recovery = DirectWatchCollectionPolicy.pendingRecovery(startedAt: connectionRequestedAt, now: .now,
                                                                        isForeground: isForeground, savedRetryCount: savedPeripheralRetryCount)
            if recovery == .wait { scheduleConnectionTimeout(for: peripheral) }
            else { beginPendingRecovery(recovery, for: peripheral) }
            return
        }
        if let peripheralID, let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first {
            peripheral = known
            known.delegate = self
            if known.state == .connected { centralManager(central, didConnect: known) }
            else { requestConnection(to: known) }
            log("Pending reconnect to saved Watch peripheral")
        } else {
            central.scanForPeripherals(withServices: [advertisement])
            log("Scanning for transmitter, saved peripheral available=\(peripheralID != nil), isScanning=\(central.isScanning)")
        }
    }

    private func scheduleConnectionTimeout(for target: CBPeripheral) {
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        // Pending connects survive suspension. Timers are only useful in the foreground.
        // Background recovery is checked on an actual wake, never by a suspended Timer.
        guard isForeground, let startedAt = connectionRequestedAt else { return }
        let remaining = max(0.1, DirectWatchCollectionPolicy.pendingConnectionLimit - Date().timeIntervalSince(startedAt))
        connectionTimeout = scheduleTimer(after: remaining) { [weak self, weak target] in
            guard let self, let target, self.peripheral === target, target.state == .connecting else { return }
            self.connect()
        }
    }

    private func requestConnection(to target: CBPeripheral) {
        guard collectionIsEnabled, let central, central.state == .poweredOn, let configuration, !storageFailed, !g7AuthenticationBlocked, !connectionRequestBlocked else { return }
        // Background callbacks and foreground refreshes may both reach this path.
        // Never replace a queued delayed connection or reset its recovery deadline.
        guard target.state == .disconnected else {
            if target.state == .connecting {
                if connectionRequestedAt == nil {
                    connectionRequestedAt = .now
                    _ = save()
                }
                scheduleConnectionTimeout(for: target)
            }
            return
        }
        let delay = delayOptionUnavailable ? 0 : DirectWatchCollectionPolicy.reconnectDelay(family: configuration.transmitterFamily,
                                                              completedAt: lastCycleCompletedAt,
                                                              failedAttempts: failedConnectionAttempts, now: .now)
        connectionRequestedAt = Date().addingTimeInterval(delay)
        guard save() else { return }
        status = delay > 0 ? TextsDirectWatch.waitingCycle : TextsDirectWatch.connectingSaved
        log("BLE reconnect queued, delay=\(Int(ceil(delay)))s, failedAttempts=\(failedConnectionAttempts), foreground=\(isForeground), authentication retained")
        lastRequestUsedDelayOption = delay > 0
        // Use integral seconds. If this Watch rejects the option, didFailToConnect
        // disables it and retries once with no options rather than repeating the request.
        central.connect(target, options: delay > 0 ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: Int(ceil(delay)))] : nil)
        scheduleConnectionTimeout(for: target)
    }

    private func beginPendingRecovery(_ action: DirectWatchCollectionPolicy.PendingRecovery, for target: CBPeripheral) {
        guard action != .wait, pendingRecovery == nil else { return }
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        pendingRecovery = action
        let pendingAge = connectionRequestedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
        connectionRequestedAt = nil
        _ = save()
        status = action == .retrySavedPeripheral ? TextsDirectWatch.retryingSaved : TextsDirectWatch.checkingDiscovery
        log("Pending connection stale, age=\(pendingAge)s, action=\(action), savedRetries=\(savedPeripheralRetryCount), foreground=\(isForeground), saved peripheral retained")
        central?.cancelPeripheralConnection(target)
        awaitPendingCancellation(of: target, checksRemaining: 3)
    }

    private func awaitPendingCancellation(of target: CBPeripheral, checksRemaining: Int) {
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = scheduleTimer(after: 3) { [weak self, weak target] in
            guard let self, let target, self.peripheral === target, self.pendingRecovery != nil else { return }
            self.recoveryCallbackTimeout = nil
            if target.state == .disconnected {
                self.completePendingRecovery(for: target)
            } else if !self.isForeground {
                self.log("Pending cancellation recovery deferred until foreground, saved peripheral retained")
            } else if checksRemaining > 1 {
                self.log("Waiting for saved peripheral cancellation, state=\(target.state.rawValue)")
                self.central?.cancelPeripheralConnection(target)
                self.awaitPendingCancellation(of: target, checksRemaining: checksRemaining - 1)
            } else {
                // A missing CoreBluetooth cancellation callback must not require a Watch reboot.
                self.log("Saved peripheral cancellation did not finish, recreating central manager and retaining identifier")
                self.recoveryCallbackTimeout = nil
                self.pendingRecovery = nil
                self.peripheral = nil
                self.connectionIsActive = false
                self.connectionRequestedAt = nil
                self.central = nil
                self.start()
            }
        }
    }

    private func completePendingRecovery(for target: CBPeripheral) {
        guard let action = pendingRecovery, peripheral === target else { return }
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = nil
        pendingRecovery = nil
        if action == .discoverInForeground && isForeground,
           let central, central.state == .poweredOn, peripheralID != nil {
            startDiscoveryFallback(using: central)
        } else {
            savedPeripheralRetryCount += 1
            status = TextsDirectWatch.retryingSaved
            log("Retrying saved peripheral, attempt=\(savedPeripheralRetryCount), foreground=\(isForeground)")
            requestConnection(to: target)
        }
    }

    private func startDiscoveryFallback(using central: CBCentralManager) {
        peripheral = nil
        discoveryFallbackStartedAt = .now
        status = TextsDirectWatch.scanningRetained
        central.scanForPeripherals(withServices: [advertisement])
        log("Foreground discovery fallback started, saved peripheral retained, isScanning=\(central.isScanning)")
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = scheduleTimer(after: DirectWatchCollectionPolicy.discoveryFallbackLimit) { [weak self] in
            self?.finishDiscoveryFallback(reason: "discovery window elapsed")
        }
    }

    private func finishDiscoveryFallback(reason: String) {
        guard discoveryFallbackStartedAt != nil else { return }
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = nil
        discoveryFallbackStartedAt = nil
        central?.stopScan()
        savedPeripheralRetryCount = 0
        guard let central, central.state == .poweredOn, let peripheralID,
              let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first else {
            status = TextsDirectWatch.waitingDiscovery
            log("Discovery fallback ended (\(reason)), saved peripheral unavailable to CoreBluetooth")
            if isForeground { connect() }
            return
        }
        peripheral = known
        known.delegate = self
        status = TextsDirectWatch.reconnectingSaved
        log("Discovery fallback ended (\(reason)), reconnecting saved peripheral")
        if known.state == .connected { centralManager(central, didConnect: known) }
        else { requestConnection(to: known) }
    }

    /// Forget only this app's cached peripheral target. The Watch's system bond is managed by watchOS.
    // Automatic recovery keeps the saved target and authentication. This user-requested path
    // intentionally rediscovers the peripheral and, for G7, clears this slot's saved key.
    @discardableResult func resetBluetoothConnection() -> Bool {
        guard collectionIsEnabled, !storageFailed else { return false }
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = nil
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = nil
        pendingRecovery = nil
        discoveryFallbackStartedAt = nil
        savedPeripheralRetryCount = 0
        failedConnectionAttempts = 0
        connectionIsActive = false
        lastCycleCompletedAt = nil
        let recreateCentral = connectionRequestBlocked
        connectionRequestBlocked = false
        connectionRequestedAt = nil
        timeout?.invalidate()
        timeout = nil
        central?.stopScan()
        let previous = peripheral
        peripheral = nil
        peripheralID = nil
        auth = nil
        control = nil
        authStream = nil
        if configuration?.transmitterFamily == .g7 {
            // This explicit action intentionally clears this Watch slot's confirmed key so an
            // unused or reset G7 slot can run ownership bootstrap again.
            g7AuthSession?.clearPersistedAuthentication()
            log("Cleared saved G7 Watch authentication for pair again")
        } else { g7AuthSession?.resetForConnection() }
        g7AuthenticationBlocked = false
        clock = nil
        if let previous { central?.cancelPeripheralConnection(previous) }
        if recreateCentral { central = nil }
        guard save() else { return false }
        status = TextsDirectWatch.scanningToPair
        log("User requested Reset connection, cleared saved Watch peripheral and starting discovery")
        if central == nil { start() }
        else { connect() }
        return true
    }

    // MARK: - CoreBluetooth callbacks

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        guard !isPaused else {
            status = TextsDirectWatch.paused
            return
        }
        log("Bluetooth state=\(central.state.rawValue)")
        if central.state == .poweredOn { connect() }
        else {
            connectionIsActive = false
            status = String(format: TextsDirectWatch.bluetoothUnavailableFormat, central.state.rawValue)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard self.central == nil || central === self.central else { return }
        guard collectionIsEnabled else {
            for restored in (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? [] {
                central.cancelPeripheralConnection(restored)
            }
            return
        }
        guard let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first,
              restored.identifier == peripheralID else { return }
        peripheral = restored
        restored.delegate = self
        log("CoreBluetooth restored saved peripheral, state=\(restored.state.rawValue), pendingAge=\(connectionRequestedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1)s")
        if restored.state == .connecting {
            if connectionRequestedAt == nil { connectionRequestedAt = .now }
            scheduleConnectionTimeout(for: restored)
        }
        if restored.state == .connected && central.state == .poweredOn { self.centralManager(central, didConnect: restored) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central else { return }
        guard collectionIsEnabled, let configuration, self.peripheral == nil else { return }
        let expected = configuration.transmitterFamily == .g7
            ? configuration.transmitterID.uppercased()
            : "DEXCOM" + configuration.transmitterID.suffix(2)
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard name?.uppercased() == expected else { return }
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = nil
        discoveryFallbackStartedAt = nil
        savedPeripheralRetryCount = 0
        self.peripheral = peripheral
        peripheralID = peripheral.identifier
        peripheral.delegate = self
        guard save() else {
            self.peripheral = nil
            return
        }
        central.stopScan()
        requestConnection(to: peripheral)
        status = TextsDirectWatch.connectingTransmitter
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        log("Discovered transmitter, RSSI=\(RSSI), connectable=\(connectable.map { $0 ? "true" : "false" } ?? "unknown")")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral, collectionIsEnabled else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard !connectionIsActive else {
            log("Duplicate connected callback ignored")
            return
        }
        connectionIsActive = true
        cycleCompletedThisConnection = false
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = nil
        pendingRecovery = nil
        savedPeripheralRetryCount = 0
        connectionRequestedAt = nil
        lastConnectedAt = Date()
        _ = save()
        auth = nil
        control = nil
        authStream = nil
        authSent = false
        challengeSent = false
        g7Authenticated = false
        g7GlucoseRequested = false
        g7AuthSession?.resetForConnection()
        clock = nil
        status = TextsDirectWatch.authenticating
        log("Connected, family=\(configuration?.transmitterFamily.rawValue ?? "none"), slot=\(configuration?.slot ?? 0)")
        peripheral.discoverServices([service])
        sync()
        timeout?.invalidate()
        timeout = scheduleTimer(after: 75) { [weak self] in
            guard let self else { return }
            self.log("Connection setup/read timed out")
            self.status = TextsDirectWatch.transmitterTimeout
            self.central?.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral else { return }
        connectionIsActive = false
        if pendingRecovery != nil {
            log("Saved peripheral cancellation completed, callback=disconnect")
            completePendingRecovery(for: peripheral)
            return
        }
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        connectionRequestedAt = nil
        timeout?.invalidate()
        timeout = nil
        if let error {
            let detail = error as NSError
            log("Disconnected: \(detail.localizedDescription), domain=\(detail.domain), code=\(detail.code)")
        } else { log("Disconnected: normal") }
        auth = nil
        control = nil
        authStream = nil
        g7AuthSession?.resetForConnection()
        if collectionIsEnabled && !storageFailed {
            if !cycleCompletedThisConnection { failedConnectionAttempts = min(failedConnectionAttempts + 1, 5) }
            status = TextsDirectWatch.waitingNextReading
            if !g7AuthenticationBlocked { requestConnection(to: peripheral) }
        }
        sync()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral else { return }
        if pendingRecovery != nil {
            log("Saved peripheral cancellation completed, callback=connect failure")
            completePendingRecovery(for: peripheral)
            return
        }
        connectionTimeout?.invalidate()
        connectionTimeout = nil
        if let error {
            let detail = error as NSError
            log("Connect failed: \(detail.localizedDescription), domain=\(detail.domain), code=\(detail.code)")
        } else { log("Connect failed without error") }
        connectionRequestedAt = nil
        guard collectionIsEnabled, !storageFailed, !g7AuthenticationBlocked else { return }
        let detail = error as NSError?
        if detail?.domain == CBErrorDomain && detail?.code == CBError.invalidParameters.rawValue {
            switch DirectWatchCollectionPolicy.invalidConnectionRecovery(usedDelayOption: lastRequestUsedDelayOption) {
            case .retryWithoutOptions:
                delayOptionUnavailable = true
                lastRequestUsedDelayOption = false
                log("Watch rejected delayed connection option, disabled persistently, retrying saved peripheral once without options")
                guard save() else { return }
                requestConnection(to: peripheral)
            case .stopInvalidRequest:
                connectionRequestBlocked = true
                _ = save()
                status = TextsDirectWatch.bluetoothRejected
                log("Plain connection request rejected, automatic retries stopped to prevent an invalid-request loop")
            }
            sync()
            return
        }
        savedPeripheralRetryCount += 1
        failedConnectionAttempts = min(failedConnectionAttempts + 1, 5)
        status = TextsDirectWatch.retryingSaved
        log("Saved peripheral connection failed, retry=\(savedPeripheralRetryCount), identifier retained")
        requestConnection(to: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error {
            fail(error)
            return
        }
        for service in peripheral.services ?? [] where service.uuid == self.service {
            peripheral.discoverCharacteristics(configuration?.transmitterFamily == .g7
                ? [authUUID, controlUUID, authStreamUUID] : [authUUID, controlUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error {
            fail(error)
            return
        }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == authUUID { auth = characteristic }
            if characteristic.uuid == controlUUID { control = characteristic }
            if characteristic.uuid == authStreamUUID { authStream = characteristic }
        }
        if configuration?.transmitterFamily == .g7 {
            if let auth, let authStream, control != nil {
                g7AuthSession?.configure(receiveAuthentication: auth, authStream: authStream)
            }
        } else if let auth, control != nil { peripheral.setNotifyValue(true, for: auth) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard collectionIsEnabled, self.peripheral === peripheral, let configuration else { return }
        if let error {
            fail(error)
            return
        }
        guard characteristic.isNotifying else { return }
        if configuration.transmitterFamily == .g7 {
            if characteristic.uuid == authUUID || characteristic.uuid == authStreamUUID {
                g7AuthSession?.notificationStateUpdated(for: characteristic)
            } else if characteristic.uuid == controlUUID, g7Authenticated {
                requestG7GlucoseIfReady()
            }
            return
        }
        if characteristic.uuid == authUUID && !authSent {
            authSent = true
            guard let slot = DexcomG6BluetoothSlot(rawValue: configuration.slot) else { return }
            write(AuthRequestTxMessage(slot: slot).data, to: auth)
        } else if characteristic.uuid == controlUUID {
            write(DexcomG6WatchProtocol.command(0x24), to: control)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error { fail(error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard collectionIsEnabled, self.peripheral === peripheral, let configuration else { return }
        if let error {
            fail(error)
            return
        }
        guard let data = characteristic.value, let opcode = data.first else { return }
        log("Received opcode=\(String(format: "%02X", opcode)), bytes=\(data.count)")
        if configuration.transmitterFamily == .g7 {
            if characteristic.uuid == authUUID { g7AuthSession?.receiveAuthentication(data) }
            else if characteristic.uuid == authStreamUUID { g7AuthSession?.receiveAuthStream(data) }
            else if characteristic.uuid == controlUUID { receiveG7Glucose(data, configuration: configuration) }
            return
        }
        if characteristic.uuid == authUUID {
            if opcode == 3, data.count >= 17, !challengeSent,
               let hash = DexcomG6WatchProtocol.challengeHash(transmitterID: configuration.transmitterID, challenge: data.subdata(in: 9..<17)) {
                challengeSent = true
                write(Data([4]) + hash, to: auth)
            } else if opcode == 5, data.count >= 3 {
                guard data[1] == 1 else {
                    status = TextsDirectWatch.g6AuthRejected
                    log(status)
                    return
                }
                if data[2] == 2 {
                    status = TextsDirectWatch.acceptPairing
                    write(Data([6, 60]), to: auth)
                    write(Data([7]), to: auth)
                } else if let control { peripheral.setNotifyValue(true, for: control) }
            } else if opcode == 8, let control { peripheral.setNotifyValue(true, for: control) }
            return
        }
        guard characteristic.uuid == controlUUID else { return }
        if opcode == 0x25, data.count >= 12, DexcomG6WatchProtocol.hasValidCRC(data),
           let seconds = DexcomWatchProtocol.uint32(data, at: 2), let start = DexcomWatchProtocol.uint32(data, at: 6),
           start > 0, start <= seconds, seconds <= UInt32(Int32.max) {
            clock = (seconds, start, Date().addingTimeInterval(-Double(seconds)))
            write(DexcomG6WatchProtocol.command(0x30), to: control)
        } else if let glucose = DexcomG6WatchProtocol.glucose(data), let clock,
                  glucose.seconds <= clock.seconds + 60, glucose.seconds >= clock.start {
            let reading = DirectWatchReading(transmitterID: configuration.transmitterID, sensorStartCounter: clock.start,
                                         sensorStartDate: clock.epoch.addingTimeInterval(Double(clock.start)),
                                         transmitterSeconds: glucose.seconds,
                                         measuredAt: clock.epoch.addingTimeInterval(Double(glucose.seconds)), mgDl: glucose.value, state: glucose.state,
                                         trendRate: glucose.trendRate) // Tim 2026-12-14: use the G6 transmitter's own trend arrow
            if reading.belongs(to: configuration) { accept(reading) }
            else {
                status = String(format: TextsDirectWatch.g6StateFormat, Int(glucose.state))
                log("No usable reading: state=\(glucose.state), session match=\(abs(reading.sensorStartDate.timeIntervalSince(configuration.sensorStartDate)) <= 120)")
            }
            // Match the phone's existing G6 flow: release BLE after collecting this cycle.
            lastCycleCompletedAt = .now
            cycleCompletedThisConnection = true
            failedConnectionAttempts = 0
            _ = save()
            central?.cancelPeripheralConnection(peripheral)
        }
    }

    private func write(_ data: Data, to characteristic: CBCharacteristic?) {
        guard collectionIsEnabled, let peripheral, let characteristic else { return }
        log("Sending opcode=\(String(format: "%02X", data.first ?? 0))")
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }

    // MARK: - G7 authentication transport

    /// Reuse the phone's G7 authentication implementation. Only this Watch slot's keys are
    /// reset by the explicit Reset connection action. Ordinary reconnects retain ownership.
    private func configureG7Authentication() {
        guard let configuration, configuration.transmitterFamily == .g7,
              let slot = DexcomG7BluetoothSlot(rawValue: configuration.slot) else {
            g7AuthSession = nil
            return
        }
        let session = DexcomG7AuthSession(transmitterID: configuration.transmitterID,
                                         pairingCode: configuration.pairingCode, bluetoothSlot: slot)
        session.transport = self
        g7AuthSession = session
        g7AuthenticationBlocked = false
        log("G7 authentication prepared for slot \(configuration.slot)")
    }

    private func requestG7GlucoseIfReady() {
        guard g7Authenticated, !g7GlucoseRequested, let control, control.isNotifying else { return }
        g7GlucoseRequested = true
        // Primary G7 data requests are a bare 0x4E byte, without the G6 CRC.
        write(Data([0x4E]), to: control)
    }

    private func receiveG7Glucose(_ data: Data, configuration: DirectWatchConfiguration) {
        guard data.first == 0x4E else { return }
        cycleCompletedThisConnection = true
        failedConnectionAttempts = 0
        if let reading = DexcomG7WatchProtocol.reading(data, configuration: configuration) { accept(reading) }
        else { log("G7 reading rejected: status=\(data.count > 1 ? data[1] : 0), state=\(data.count > 14 ? data[14] : 0), invalid or mismatched session") }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func authSessionSetNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        guard collectionIsEnabled else { return }
        peripheral?.setNotifyValue(enabled, for: characteristic)
    }

    @discardableResult func authSessionWrite(_ data: Data, to characteristic: CBCharacteristic,
                                             type: CBCharacteristicWriteType) -> Bool {
        guard collectionIsEnabled, let peripheral, peripheral.state == .connected else { return false }
        peripheral.writeValue(data, for: characteristic, type: type)
        return true
    }

    func authSessionDidAuthenticate() {
        guard collectionIsEnabled else { return }
        g7Authenticated = true
        status = TextsDirectWatch.g7Requesting
        log(status)
        if let control {
            if control.isNotifying { requestG7GlucoseIfReady() }
            else { peripheral?.setNotifyValue(true, for: control) }
        }
    }

    func authSessionDidRejectPersistedKey() {
        guard collectionIsEnabled else { return }
        g7AuthenticationBlocked = true
        status = TextsDirectWatch.g7KeyRejected
        log(status)
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func authSessionRequiresCleanReconnect() {
        guard collectionIsEnabled else { return }
        log("G7 ownership needs a clean reconnect")
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func authSessionDidFail(_ message: String) {
        guard collectionIsEnabled else { return }
        status = TextsDirectWatch.g7AuthFailed
        log("G7 authentication: \(message)")
    }

    func authSessionDidProgress(_ message: String) {
        guard collectionIsEnabled else { return }
        // Detailed protocol progress stays in the log. The visible state uses the Watch language.
        status = TextsDirectWatch.authenticating
        log(message)
    }

    func authSessionSchedule(after delay: TimeInterval, _ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard self?.collectionIsEnabled == true else { return }
            action()
        }
    }

    private func fail(_ error: Error) {
        let detail = error as NSError
        status = String(format: TextsDirectWatch.bluetoothErrorFormat, detail.localizedDescription)
        log("\(status), domain=\(detail.domain), code=\(detail.code)")
        if detail.domain == CBErrorDomain && (detail.code == CBError.Code.leGattNearBackgroundNotificationLimit.rawValue || detail.code == CBError.Code.leGattExceededBackgroundNotificationLimit.rawValue) {
            status = TextsDirectWatch.backgroundLimit
            log(status)
        }
        // Includes watchOS near/exceeded background-budget errors in the persistent journal.
    }

    // MARK: - Readings and local notifications

    /// Called only by live message receipts and replies, never delayed background transfers.
    /// Keep missed-reading delivery outside the sixty-second phone contact window even when
    /// watchOS suspends the app before the next transmitter cycle.
    func recordLivePhoneContact(at date: Date = .now) {
        lastPhoneContactAt = date
        // Preserve recent contact across a Watch process restart. A delayed transfer cannot
        // update this value, and no explicit disk flush is needed on the live-message path.
        UserDefaults.standard.set(date, forKey: ConstantsDirectWatch.lastPhoneContactKey)
        // Traditional: the phone owns alarms while in contact. Split: the Watch's alarms stay until answered.
        if !splitAlarmMode { clearNotifications(ConstantsDirectWatch.glucoseNotificationIDs) }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: DirectWatchCompatibility.missedReadingNotificationIDs)
        updateMissedReadingNotification()
    }

    private func requestNotificationAuthorization() {
        // A collecting Watch can receive Split alarms from the phone even with every local alert off.
        guard !requestedNotifications,
              collectionIsEnabled || urgentLowNotificationsEnabled || lowNotificationsEnabled || highNotificationsEnabled
                || urgentHighNotificationsEnabled || missedReadingNotificationsEnabled else { return }
        requestedNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, error in
            DispatchQueue.main.async {
                self?.log("Local notifications allowed=\(allowed), error=\(error?.localizedDescription ?? "none")")
                if allowed { self?.updateMissedReadingNotification() }
                self?.refreshAlarmStatus()
            }
        }
    }

    /// Removes these fixed identifiers, and every unique alarm identifier posted under them as a kind
    /// ("directWatch.low" also removes "directWatch.low.<token>.1" and ".2"), pending and delivered.
    private func clearNotifications(_ identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        // Only the unique ones here: a fixed identifier (directWatch.missed) may be re-added meanwhile.
        let unique = { (found: [String]) in WatchAlarmNotifications.matching(identifiers, in: found).filter { !identifiers.contains($0) } }
        center.getPendingNotificationRequests { requests in
            let ids = unique(requests.map(\.identifier))
            if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
        }
        center.getDeliveredNotifications { notifications in
            let ids = unique(notifications.map(\.request.identifier))
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    func setUrgentLowNotificationsEnabled(_ enabled: Bool) {
        urgentLowNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.urgentLowNotificationsKey)
        if !enabled { clearNotifications(["directWatch.urgentLow"]) }
        else { requestNotificationAuthorization() }
    }

    func setLowNotificationsEnabled(_ enabled: Bool) {
        lowNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.lowNotificationsKey)
        if !enabled { clearNotifications(["directWatch.low"]) }
        else { requestNotificationAuthorization() }
    }

    func setHighNotificationsEnabled(_ enabled: Bool) {
        highNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.highNotificationsKey)
        if !enabled { clearNotifications(["directWatch.high"]) }
        else { requestNotificationAuthorization() }
    }

    func setUrgentHighNotificationsEnabled(_ enabled: Bool) {
        urgentHighNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.urgentHighNotificationsKey)
        if !enabled { clearNotifications(["directWatch.urgentHigh"]) }
        else { requestNotificationAuthorization() }
    }

    func setMissedReadingNotificationsEnabled(_ enabled: Bool) {
        guard enabled != missedReadingNotificationsEnabled else { return }
        missedReadingNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.missedReadingNotificationsKey)
        log("Missed reading notifications enabled=\(enabled)")
        if !enabled { clearNotifications(DirectWatchCompatibility.missedReadingNotificationIDs) }
        else { requestNotificationAuthorization() }
        updateMissedReadingNotification()
    }

    /// Use Watch receipt time, never phone sync time. A new session starts its own deadline
    /// even if it has not collected a first reading. Opening a screen cannot restart it.
    private func updateMissedReadingNotification(clearSplitDelivered: Bool = false) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: DirectWatchCompatibility.missedReadingNotificationIDs)
        // Split: the phone's Missed Reading alarm instead of this Watch's own "no recent reading".
        updateSplitMissedReading(clearDelivered: clearSplitDelivered)
        guard !splitAlarmMode else { return }
        guard missedReadingNotificationsEnabled, collectionIsEnabled, !storageFailed,
              let configuration else { return }
        let collectedAt = readings.first(where: { $0.belongs(to: configuration) })?.collectedAt
        guard let reference = [collectedAt, collectionResumedAt, collectionSessions.last?.startedAt].compactMap({ $0 }).max() else { return }
        let content = UNMutableNotificationContent()
        content.title = TextsDirectWatch.noRecentReading
        content.body = TextsDirectWatch.checkConnection
        content.sound = .default
        let deadline = DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reference, lastPhoneContact: lastPhoneContactAt)
        center.add(UNNotificationRequest(identifier: "directWatch.missed", content: content,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, deadline.timeIntervalSinceNow), repeats: false)))
    }

    /// Split: schedules the phone's Missed Reading alarm on this Watch, due the alarm's minutes after
    /// this Watch's own last reading (DirectWatchAlertPolicy.splitMissedReadingTimes), with its repeats
    /// scheduled ahead, because a Watch that gets no readings may not be woken. Each posting has a
    /// unique identifier and its repeat copy 5 s later, as every alarm. Earlier pending ones are
    /// removed first, then the new ones added, in that order. In Traditional mode, or with Missed
    /// Reading off on the phone, nothing is scheduled.
    /// - parameter clearDelivered: also remove a Missed Reading still on screen (a new reading, a snooze).
    private func updateSplitMissedReading(clearDelivered: Bool = false) {
        let kind = WatchAlarmNotifications.kind(for: .missedReading)
        let center = UNUserNotificationCenter.current()
        var requests: [UNNotificationRequest] = []
        var description = "none"
        if splitAlarmMode, collectionIsEnabled, !storageFailed, let configuration,
           let last = readings.first(where: { $0.belongs(to: configuration) }) {
            let now = Date()
            let snoozedUntil = [alarmSnoozes.all, alarmSnoozes.until[.missedReading]].compactMap { $0 }.filter { $0 > now }.max()
            let rearmAt = UserDefaults.standard.object(forKey: ConstantsDirectWatch.missedReadingRearmKey) as? Date
            let times = DirectWatchAlertPolicy.splitMissedReadingTimes(lastReadingAt: last.measuredAt, schedule: configuration.missedReadingSchedule,
                                                                       snoozedUntil: snoozedUntil, rearmAt: rearmAt, now: now)
            for time in times {
                let content = UNMutableNotificationContent()
                content.title = TextsDirectWatch.missedReadingAlarm
                content.body = String(format: TextsDirectWatch.missedReadingAlarmBody, Int(time.timeIntervalSince(last.measuredAt) / 60))
                content.sound = .default
                content.categoryIdentifier = ConstantsDirectWatch.alarmCategoryID
                content.threadIdentifier = kind
                // Unique per reading and time, so a delivered one is never updated silently, and stable,
                // so scheduling the same time again replaces rather than doubles it.
                let posting = WatchAlarmNotifications.Posting(kind: kind, token: "\(Int(last.measuredAt.timeIntervalSince1970))-\(Int(time.timeIntervalSince1970))")
                content.userInfo = [ConstantsDirectWatch.alarmKindUserInfoKey: DirectWatchAlertPolicy.GlucoseAlert.missedReading.rawValue,
                                    ConstantsDirectWatch.alarmReadingUserInfoKey: last.measuredAt.timeIntervalSince1970,
                                    ConstantsDirectWatch.alarmPostingUserInfoKey: posting.id]
                let first = max(1, time.timeIntervalSince(now))
                requests.append(UNNotificationRequest(identifier: posting.firstIdentifier, content: content,
                                                      trigger: UNTimeIntervalNotificationTrigger(timeInterval: first, repeats: false)))
                requests.append(UNNotificationRequest(identifier: posting.repeatIdentifier, content: content,
                                                      trigger: UNTimeIntervalNotificationTrigger(timeInterval: first + WatchAlarmNotifications.repeatDelay, repeats: false)))
            }
            description = times.map { $0.ISO8601Format() }.joined(separator: ", ")
        }
        let toAdd = requests
        center.getPendingNotificationRequests { [weak self] pending in
            let keep = Set(toAdd.map(\.identifier))
            let old = WatchAlarmNotifications.matching([kind], in: pending.map(\.identifier)).filter { !keep.contains($0) }
            if !old.isEmpty { center.removePendingNotificationRequests(withIdentifiers: old) }
            if clearDelivered {
                center.getDeliveredNotifications { delivered in
                    let ids = WatchAlarmNotifications.matching([kind], in: delivered.map(\.request.identifier))
                    if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
                }
            }
            toAdd.forEach { request in
                center.add(request) { error in
                    if let error { DispatchQueue.main.async { self?.log("Missed Reading \(request.identifier) not scheduled: \(error.localizedDescription)") } }
                }
            }
            if !old.isEmpty || !toAdd.isEmpty {
                DispatchQueue.main.async { self?.log("Split Missed Reading scheduled at: \(description)") }
            }
        }
    }

    /// Commit the sample and pending identity together before publishing glucose or alarms.
    /// A local storage failure stops collection instead of displaying an unsaved sample.
    private func accept(_ incoming: DirectWatchReading) {
        var reading = incoming
        if reading.collectedAt == nil { reading.collectedAt = Date() }
        guard collectionIsEnabled else { return }
        guard !readings.contains(where: { $0.id == reading.id }) else { return }
        let phoneReachable = WCSession.default.activationState == .activated && WCSession.default.isReachable
        let phoneSyncDisabled = UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        reading.collectionSessionID = collectionSessions.last.flatMap { $0.endedAt == nil ? $0.id : nil }
        let ownership = uploadCoordinator.stageReading(reading, alongside: readings,
            phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled)
        reading.watchNightscoutOwned = ownership.nightscout
        reading.watchDexcomShareOwned = ownership.dexcomShare
        let previousReadings = readings
        let previousPending = pendingIDs
        let previousSessions = collectionSessions
        if let index = collectionSessions.indices.last, collectionSessions[index].endedAt == nil,
           collectionSessions[index].firstReadingID == nil,
           !readings.contains(where: { $0.collectionSessionID == collectionSessions[index].id }) {
            // Older sessions without this field retain their existing, unknown first boundary.
            collectionSessions[index].firstReadingID = reading.id
        }
        readings.append(reading)
        readings.sort { $0.measuredAt > $1.measuredAt }
        pendingIDs.insert(reading.id)
        readings.removeAll { $0.measuredAt < Date().addingTimeInterval(-ConstantsDirectWatch.localReadingRetention) && !pendingIDs.contains($0.id) }
        guard save() else {
            if ownership.nightscout || ownership.dexcomShare { uploadCoordinator.reconcileStagedReadings(in: []) }
            readings = previousReadings
            pendingIDs = previousPending
            collectionSessions = previousSessions
            storageFailed = true
            clearNotifications(ConstantsDirectWatch.notificationIDs)
            central?.stopScan()
            return
        }
        if ownership.nightscout || ownership.dexcomShare {
            uploadCoordinator.reconcileStagedReadings(in: [reading])
            uploadCoordinator.retryPendingUploads()
        }
        let nightscout = uploadCoordinator.nightscoutUploader
        let share = uploadCoordinator.dexcomShareUploader
        log("Cloud upload route: measuredAt=\(reading.measuredAt.ISO8601Format()), iPhoneReachable=\(phoneReachable), phoneSyncDisabled=\(phoneSyncDisabled), enabled=\(uploadCoordinator.cloudUploadEnabled), Nightscout(queued=\(ownership.nightscout), ready=\(nightscout.isReady), scheduleActive=\(nightscout.scheduleIsActive), pending=\(nightscout.pendingCount)), DexcomShare(queued=\(ownership.dexcomShare), ready=\(share.isReady), scheduleActive=\(share.scheduleIsActive), pending=\(share.pendingCount))")
        status = TextsDirectWatch.readingReceived
        removeSupersededAlarmNotifications()
        log("Stored Watch reading at \(reading.measuredAt), mg/dL=\(reading.mgDl), pending=\(pendingCount)")
        // A new reading ends a missed reading: its re-arm and any Split Missed Reading still on screen go.
        UserDefaults.standard.removeObject(forKey: ConstantsDirectWatch.missedReadingRearmKey)
        updateMissedReadingNotification(clearSplitDelivered: splitAlarmMode)
        let now = Date()
        let split = splitAlarmMode
        if split, DirectWatchAlertPolicy.mayNotify(collecting: collectionIsEnabled && !storageFailed,
                                                   lastPhoneContact: lastPhoneContactAt, now: now, splitMode: true), let configuration {
            raiseSplitAlarm(for: reading, configuration: configuration, now: now)
        } else if DirectWatchAlertPolicy.mayNotify(collecting: collectionIsEnabled && !storageFailed,
                                            lastPhoneContact: lastPhoneContactAt, now: now, splitMode: split), let configuration {
            let urgent = DirectWatchAlertEntry.current(in: configuration.urgentLowSchedule, at: now)
            let low = DirectWatchAlertEntry.current(in: configuration.lowSchedule, at: now)
            let high = DirectWatchAlertEntry.current(in: configuration.highSchedule, at: now)
            let urgentHigh = DirectWatchAlertEntry.current(in: configuration.urgentHighSchedule, at: now)
            if let alert = DirectWatchAlertPolicy.glucoseAlert(value: reading.mgDl, measuredAt: reading.measuredAt, now: now,
                    urgent: urgent, low: low,
                    urgentEnabled: DirectWatchAlertPolicy.alertEnabled(splitMode: split, watchSwitch: urgentLowNotificationsEnabled, entry: urgent),
                    lowEnabled: DirectWatchAlertPolicy.alertEnabled(splitMode: split, watchSwitch: lowNotificationsEnabled, entry: low),
                    lastUrgent: lastUrgentLowAlert, lastLow: lastLowAlert,
                    high: high, urgentHigh: urgentHigh,
                    highEnabled: DirectWatchAlertPolicy.alertEnabled(splitMode: split, watchSwitch: highNotificationsEnabled, entry: high),
                    urgentHighEnabled: DirectWatchAlertPolicy.alertEnabled(splitMode: split, watchSwitch: urgentHighNotificationsEnabled, entry: urgentHigh),
                    lastHigh: lastHighAlert, lastUrgentHigh: lastUrgentHighAlert,
                    isSnoozed: { [alarmSnoozes] in alarmSnoozes.isSnoozed($0, at: now) },
                    isMgDl: configuration.isMgDl,
                    repeatInterval: DirectWatchAlertPolicy.repeatInterval(splitMode: split)),
               !DirectWatchAlertPolicy.isDuplicate(alert, readingAt: reading.measuredAt, lastRaisedReadings: lastRaisedReadings) {
                let text = thresholdAlarmText(alert, reading: reading, configuration: configuration)
                notify(title: text.title, body: text.body, kind: WatchAlarmNotifications.kind(for: alert), alert: alert,
                       readingAt: reading.measuredAt, mgDl: reading.mgDl)
            }
        }
        // Keep the phone's view current after a background launch, where foreground() never runs,
        // and tell it at once when the Watch went onto or came off its charger. watchOS has no
        // battery change notification, so the state is checked at every reading (about 5 minutes).
        refreshAlarmStatus()
        sync()
    }

    /// Split: the phone's alarm for this reading (DirectWatchAlertPolicy.splitAlert), in the phone's
    /// order: Fast Drop, Urgent Low / Low, Fast Rise, Urgent High / High. Enabled flags, thresholds
    /// and snoozes all come from the phone. Posted once per reading.
    private func raiseSplitAlarm(for reading: DirectWatchReading, configuration: DirectWatchConfiguration, now: Date) {
        typealias Alert = DirectWatchAlertPolicy.GlucoseAlert
        var entries: [Alert: DirectWatchAlertEntry] = [:]
        entries[.urgentLow] = DirectWatchAlertEntry.current(in: configuration.urgentLowSchedule, at: now)
        entries[.low] = DirectWatchAlertEntry.current(in: configuration.lowSchedule, at: now)
        entries[.high] = DirectWatchAlertEntry.current(in: configuration.highSchedule, at: now)
        entries[.urgentHigh] = DirectWatchAlertEntry.current(in: configuration.urgentHighSchedule, at: now)
        entries[.fastDrop] = DirectWatchAlertEntry.current(in: configuration.fastDropSchedule, at: now)
        entries[.fastRise] = DirectWatchAlertEntry.current(in: configuration.fastRiseSchedule, at: now)
        var lastRaised: [Alert: Date] = [:]
        lastRaised[.urgentLow] = lastUrgentLowAlert
        lastRaised[.low] = lastLowAlert
        lastRaised[.high] = lastHighAlert
        lastRaised[.urgentHigh] = lastUrgentHighAlert
        lastRaised[.fastDrop] = lastFastDropAlert
        lastRaised[.fastRise] = lastFastRiseAlert
        let previous = DirectWatchAlertPolicy.rateComparisonReading(
            latestAt: reading.measuredAt,
            readings: readings.filter { $0.id != reading.id && $0.belongs(to: configuration) }.map { (measuredAt: $0.measuredAt, mgDl: $0.mgDl) })
        let enabled: (Alert) -> Bool = { alert in
            // Fast Drop and Fast Rise need a schedule from the phone; the four thresholds keep their
            // existing rule (a missing flag from an older phone build means enabled).
            if (alert == .fastDrop || alert == .fastRise) && entries[alert] == nil { return false }
            return DirectWatchAlertPolicy.alertEnabled(splitMode: true, watchSwitch: false, entry: entries[alert])
        }
        guard let alert = DirectWatchAlertPolicy.splitAlert(value: reading.mgDl, measuredAt: reading.measuredAt, now: now,
                                                            previous: previous, entries: entries, enabled: enabled,
                                                            lastRaised: lastRaised,
                                                            isSnoozed: { [alarmSnoozes] in alarmSnoozes.isSnoozed($0, at: now) },
                                                            isMgDl: configuration.isMgDl),
              !DirectWatchAlertPolicy.isDuplicate(alert, readingAt: reading.measuredAt, lastRaisedReadings: lastRaisedReadings) else { return }
        if DirectWatchAlertPolicy.GlucoseAlert.thresholdAlerts.contains(alert) {
            let text = thresholdAlarmText(alert, reading: reading, configuration: configuration, previous: previous)
            notify(title: text.title, body: text.body, kind: WatchAlarmNotifications.kind(for: alert), alert: alert,
                   readingAt: reading.measuredAt, mgDl: reading.mgDl)
            return
        }
        let value = configuration.isMgDl ? String(format: "%.0f mg/dL", reading.mgDl) : String(format: "%.1f mmol/L", reading.mgDl / 18)
        var body = value
        if let previous, alert == .fastDrop || alert == .fastRise {
            let delta = reading.mgDl - previous.mgDl
            body += configuration.isMgDl ? String(format: " (%+.0f)", delta) : String(format: " (%+.1f)", delta / 18)
        }
        notify(title: Self.title(for: alert), body: body, kind: WatchAlarmNotifications.kind(for: alert), alert: alert,
               readingAt: reading.measuredAt, mgDl: reading.mgDl)
    }

    /// High, Low, Urgent High and Urgent Low: the reading, unit and trend in the title (shown on the
    /// short look) and the body: "48 mg/dL \u{2193} \u{00B7} xDrip: urgent low glucose", "48 mg/dL \u{2193}".
    /// The trend comes from the reading before (`previous`, else the newest at least
    /// DirectWatchAlertPolicy.rateMinimumReadingGap older); none if that is too old.
    private func thresholdAlarmText(_ alert: DirectWatchAlertPolicy.GlucoseAlert, reading: DirectWatchReading,
                                    configuration: DirectWatchConfiguration,
                                    previous: (measuredAt: Date, mgDl: Double)? = nil) -> (title: String, body: String) {
        let previous = previous ?? DirectWatchAlertPolicy.rateComparisonReading(
            latestAt: reading.measuredAt,
            readings: readings.filter { $0.id != reading.id && $0.belongs(to: configuration) }.map { (measuredAt: $0.measuredAt, mgDl: $0.mgDl) })
        // Tim 2026-12-14: use the G6 transmitter's own trend arrow, else the trend from the reading before
        let arrow = reading.trendRate.flatMap(DexcomG6Trend.arrow(forRate:))
            ?? GlucoseAlarmNotificationText.trendArrow(latest: reading.mgDl, latestAt: reading.measuredAt,
                                                       previous: previous?.mgDl, previousAt: previous?.measuredAt)
        let text = GlucoseAlarmNotificationText.reading(
            valueText: GlucoseAlarmNotificationText.valueText(mgDl: reading.mgDl, isMgDl: configuration.isMgDl),
            isMgDl: configuration.isMgDl, trendArrow: arrow)
        return (GlucoseAlarmNotificationText.title(reading: text, name: Self.title(for: alert)), text)
    }

    private static func title(for alert: DirectWatchAlertPolicy.GlucoseAlert) -> String {
        switch alert {
        case .urgentLow: TextsDirectWatch.urgentLowGlucose
        case .low: TextsDirectWatch.lowGlucose
        case .high: TextsDirectWatch.highGlucose
        case .urgentHigh: TextsDirectWatch.urgentHighGlucose
        case .fastDrop: TextsDirectWatch.fastDropGlucose
        case .fastRise: TextsDirectWatch.fastRiseGlucose
        case .missedReading: TextsDirectWatch.missedReadingAlarm
        }
    }

    private static func lastAlertKey(for alert: DirectWatchAlertPolicy.GlucoseAlert) -> String {
        switch alert {
        case .urgentLow: ConstantsDirectWatch.lastUrgentLowAlertKey
        case .low: ConstantsDirectWatch.lastLowAlertKey
        case .high: ConstantsDirectWatch.lastHighAlertKey
        case .urgentHigh: ConstantsDirectWatch.lastUrgentHighAlertKey
        case .fastDrop: ConstantsDirectWatch.lastFastDropAlertKey
        case .fastRise: ConstantsDirectWatch.lastFastRiseAlertKey
        case .missedReading: ConstantsDirectWatch.lastMissedReadingAlertKey
        }
    }

    /// Posts a glucose alarm: haptic always, sound unless the Watch is in Silent Mode (watchOS does
    /// not let apps override it), then once more after WatchAlarmNotifications.repeatDelay. Records it
    /// for the repeat interval and dedupe, and in Split mode tells the phone it was raised (the phone
    /// keeps waiting for a response).
    private func notify(title: String, body: String, kind: String, alert: DirectWatchAlertPolicy.GlucoseAlert,
                        readingAt: Date?, mgDl: Double?, alarmID: String? = nil, completion: ((Error?) -> Void)? = nil) {
        let now = Date()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // watchOS offers no custom notification sounds (UNNotificationSound(named:) is unavailable).
        content.sound = .default
        content.categoryIdentifier = ConstantsDirectWatch.alarmCategoryID
        var userInfo: [String: Any] = [ConstantsDirectWatch.alarmKindUserInfoKey: alert.rawValue]
        if let alarmID { userInfo[ConstantsDirectWatch.alarmIDUserInfoKey] = alarmID }
        if let readingAt { userInfo[ConstantsDirectWatch.alarmReadingUserInfoKey] = readingAt.timeIntervalSince1970 }
        content.userInfo = userInfo
        // Record before posting, so a reading and a live copy arriving together cannot both post.
        UserDefaults.standard.set(now, forKey: Self.lastAlertKey(for: alert))
        switch alert {
        case .urgentLow: lastUrgentLowAlert = now
        case .low: lastLowAlert = now
        case .high: lastHighAlert = now
        case .urgentHigh: lastUrgentHighAlert = now
        case .fastDrop: lastFastDropAlert = now
        case .fastRise: lastFastRiseAlert = now
        case .missedReading: lastMissedReadingAlert = now
        }
        if let readingAt {
            lastRaisedReadings[alert] = readingAt
            UserDefaults.standard.set(try? JSONEncoder().encode(lastRaisedReadings), forKey: ConstantsDirectWatch.lastRaisedReadingsKey)
        }
        postAlarmNotification(content, kind: kind) { [weak self] identifier, error in
            guard let self else { return }
            self.log("Local alert \(identifier) posted=\(error == nil) \(error?.localizedDescription ?? ""), \(body), reading=\(readingAt?.ISO8601Format() ?? "none"), split=\(self.splitAlarmMode)")
            if error == nil && self.splitAlarmMode {
                self.sendToPhone(DirectWatchSplitAlarmRaised(alert: alert, raisedAt: now, readingAt: readingAt, mgDl: mgDl).payload)
            }
            completion?(error)
        }
    }

    /// Posts an alarm or test with a unique identifier, so watchOS shows a banner and sounds every
    /// time instead of silently updating a notification still in Notification Center. Removes the
    /// older ones of the same kind first (one per kind stays), then schedules the repeat copy
    /// WatchAlarmNotifications.repeatDelay later. The repeat replaces the first: removed in
    /// willPresent when the app is in front, else by the tidy pass below or the next posting.
    /// Calls completion on the main queue with the first copy's identifier.
    private func postAlarmNotification(_ content: UNMutableNotificationContent, kind: String,
                                       completion: @escaping (String, Error?) -> Void) {
        let posting = WatchAlarmNotifications.Posting(kind: kind)
        var userInfo = content.userInfo
        userInfo[ConstantsDirectWatch.alarmPostingUserInfoKey] = posting.id
        content.userInfo = userInfo
        content.threadIdentifier = kind
        let first = UNNotificationRequest(identifier: posting.firstIdentifier, content: content, trigger: nil)
        let second = UNNotificationRequest(identifier: posting.repeatIdentifier, content: content,
                                           trigger: UNTimeIntervalNotificationTrigger(timeInterval: WatchAlarmNotifications.repeatDelay, repeats: false))
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            center.getPendingNotificationRequests { pending in
                let older = WatchAlarmNotifications.toRemoveBeforePosting(posting, delivered: delivered.map(\.request.identifier),
                                                                         pending: pending.map(\.identifier))
                if !older.pending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: older.pending) }
                if !older.delivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: older.delivered) }
                center.add(first) { error in
                    guard error == nil else {
                        DispatchQueue.main.async { completion(first.identifier, error) }
                        return
                    }
                    center.add(second) { repeatError in
                        DispatchQueue.main.async { [weak self] in
                            if let repeatError { self?.log("Repeat \(second.identifier) not scheduled: \(repeatError.localizedDescription)") }
                            completion(first.identifier, nil)
                            // Best effort while the app still runs: leave only the repeat once it is delivered.
                            DispatchQueue.main.asyncAfter(deadline: .now() + WatchAlarmNotifications.repeatDelay + 1) { [weak self] in
                                self?.removeSupersededAlarmNotifications()
                            }
                        }
                    }
                }
            }
        }
    }

    /// Leaves the newest delivered alarm notification per kind (the repeat once it was delivered).
    func removeSupersededAlarmNotifications() {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let ids = WatchAlarmNotifications.superseded(delivered: notifications.map { (identifier: $0.request.identifier, date: $0.date) })
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// A copy of an alarm or test is on screen: remove the other delivered ones of its kind (the
    /// first copy, when its repeat arrives).
    func alarmNotificationShown(_ identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let ids = WatchAlarmNotifications.toRemoveWhenShown(identifier, delivered: notifications.map(\.request.identifier))
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// Queued so the phone gets it even while its app is suspended, and live too when reachable.
    private func sendToPhone(_ payload: [String: Any]) {
        let session = WCSession.default
        guard session.activationState == .activated, !payload.isEmpty else { return }
        session.transferUserInfo(payload)
        if session.isReachable {
            session.sendMessage(payload, replyHandler: { _ in }, errorHandler: nil)
        }
    }

    /// Checks notification permission and reports it, with the Split mode this Watch has, to the
    /// phone. A Watch that cannot post notifications can never alarm; the phone then sounds every alarm.
    func refreshAlarmStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized && settings.alertSetting != .disabled
            let authorization = "authorizationStatus=\(Self.describe(settings.authorizationStatus)), alerts=\(settings.alertSetting == .enabled ? "on" : "off"), sound=\(settings.soundSetting == .enabled ? "on" : "off")"
            DispatchQueue.main.async {
                guard let self else { return }
                let status = DirectWatchAlarmStatus(notificationsAllowed: allowed, authorization: authorization,
                                                    splitMode: self.splitAlarmMode, at: Date(),
                                                    batteryState: Self.currentBatteryState(),
                                                    splitAlerts: DirectWatchAlertPolicy.GlucoseAlert.allCases.map(\.rawValue))
                let changed = !status.sameReport(as: self.alarmStatus)
                self.alarmStatus = status
                guard changed else { return }
                self.log("Alarm status: notificationsAllowed=\(allowed), \(authorization), split=\(status.splitMode), battery=\(status.batteryState?.rawValue ?? "unknown")")
                self.sendToPhone(status.payload)
            }
        }
    }

    /// The alarm status for a message to the phone, stamped now with the current battery state.
    /// The phone only trusts a status from the last 10 minutes, so every message carries a fresh one.
    private var currentAlarmStatusPayload: [String: Any] {
        alarmStatus?.refreshed(batteryState: Self.currentBatteryState(), splitMode: splitAlarmMode, at: Date()).payload ?? [:]
    }

    static func currentBatteryState() -> DirectWatchBatteryState {
        let device = WKInterfaceDevice.current()
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        switch device.batteryState {
        case .charging: return .charging
        case .full: return .full
        case .unplugged: return .unplugged
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    private nonisolated static func describe(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "notDetermined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .provisional: "provisional"
        @unknown default: "unknown(\(status.rawValue))"
        }
    }

    // MARK: - Split Watch alarms

    /// Posts an alarm the phone sent live (a test, or a copy of a real alarm). The reply tells the
    /// phone what happened: posted, or refused with the reason (for example notification permission).
    /// A real alarm already posted for this kind and reading is not posted again.
    func postSplitAlarm(_ alarm: DirectWatchSplitAlarm, reply: @escaping ([String: Any]) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized && settings.alertSetting != .disabled
            let reason = "notifications for xDrip are not allowed on the Watch (authorizationStatus=\(Self.describe(settings.authorizationStatus)), alerts=\(settings.alertSetting == .enabled ? "on" : "off"))"
            DispatchQueue.main.async {
                guard let self else { return }
                guard allowed else {
                    self.log("Split alarm \(alarm.isTest ? "test" : alarm.alert.rawValue) refused: \(reason)")
                    self.refreshAlarmStatus()
                    reply([DirectWatchSplitAlarm.refusedKey: reason])
                    return
                }
                if !alarm.isTest,
                   DirectWatchAlertPolicy.isDuplicate(alarm.alert, readingAt: alarm.readingAt, lastRaisedReadings: self.lastRaisedReadings) {
                    self.log("Split alarm \(alarm.alert.rawValue) for reading \(alarm.readingAt?.ISO8601Format() ?? "none") already posted")
                    reply([DirectWatchSplitAlarm.deliveredKey: alarm.id])
                    return
                }
                if alarm.isTest {
                    guard !self.postedTestIDs.contains(alarm.id) else {
                        self.log("Split alarm test \(alarm.id) already posted")
                        reply([DirectWatchSplitAlarm.deliveredKey: alarm.id])
                        return
                    }
                    self.postTest(alarm) { error in
                        reply(error == nil ? [DirectWatchSplitAlarm.deliveredKey: alarm.id]
                              : [DirectWatchSplitAlarm.refusedKey: error?.localizedDescription ?? "posting failed"])
                    }
                    return
                }
                self.notify(title: alarm.title, body: alarm.body, kind: alarm.notificationKind, alert: alarm.alert,
                            readingAt: alarm.readingAt, mgDl: nil, alarmID: alarm.id) { error in
                    reply(error == nil ? [DirectWatchSplitAlarm.deliveredKey: alarm.id]
                          : [DirectWatchSplitAlarm.refusedKey: error?.localizedDescription ?? "posting failed"])
                }
            }
        }
    }

    /// A test the phone queued (transferUserInfo) because the Watch app was not reachable. watchOS
    /// delivers it when it next wakes this app, for example for a reading: the Watch then posts the
    /// test itself, as it does real Split alarms, and reports back to the phone. Posted once per test.
    func receiveQueuedTest(_ alarm: DirectWatchSplitAlarm) {
        guard SplitWatchQueuedTestPolicy.shouldPost(alarm, alreadyPosted: postedTestIDs, now: Date()) else {
            log("Queued test \(alarm.id) not posted (already posted or older than \(Int(SplitWatchQueuedTestPolicy.maximumAge / 60)) minutes)")
            return
        }
        log("Queued test \(alarm.id) received, \(Int(Date().timeIntervalSince(alarm.raisedAt))) s after the phone sent it")
        // Holds the WatchConnectivity background task open until the notification is posted.
        queuedTestPostsInFlight += 1
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized && settings.alertSetting != .disabled
            let reason = "notifications for xDrip are not allowed on the Watch (authorizationStatus=\(Self.describe(settings.authorizationStatus)), alerts=\(settings.alertSetting == .enabled ? "on" : "off"))"
            DispatchQueue.main.async {
                guard let self else { return }
                guard allowed else {
                    self.log("Queued test \(alarm.id) refused: \(reason)")
                    self.refreshAlarmStatus()
                    self.sendToPhone(DirectWatchSplitTestReport(alarmID: alarm.id, shown: false, at: Date(), reason: reason).payload)
                    self.queuedTestPostsInFlight -= 1
                    return
                }
                self.postTest(alarm) { [weak self] _ in self?.queuedTestPostsInFlight -= 1 }
            }
        }
    }

    /// Queued tests received but not yet posted; the WatchConnectivity background task waits for 0.
    private(set) var queuedTestPostsInFlight = 0

    func logBackgroundTask(_ message: String) { log(message) }

    /// Test alarm IDs already posted (live or queued), newest last.
    private var postedTestIDs: [String] {
        UserDefaults.standard.stringArray(forKey: ConstantsDirectWatch.postedTestAlarmIDsKey) ?? []
    }

    /// Posts a test notification with the same content, category and test ID whether it came live or
    /// queued; responses to it are ignored (no snooze, no escalation). Reports the result to the phone.
    private func postTest(_ alarm: DirectWatchSplitAlarm, completion: @escaping (Error?) -> Void) {
        // Remember before posting, so a live and a queued copy arriving together cannot both post.
        UserDefaults.standard.set(SplitWatchQueuedTestPolicy.remember(alarm.id, in: postedTestIDs), forKey: ConstantsDirectWatch.postedTestAlarmIDsKey)
        let content = UNMutableNotificationContent()
        content.title = alarm.title
        content.body = alarm.body
        content.sound = .default
        content.categoryIdentifier = ConstantsDirectWatch.alarmCategoryID
        content.userInfo = [ConstantsDirectWatch.alarmKindUserInfoKey: alarm.alert.rawValue,
                            ConstantsDirectWatch.alarmIDUserInfoKey: alarm.id]
        postAlarmNotification(content, kind: alarm.notificationKind) { [weak self] identifier, error in
            self?.log("Split alarm test \(alarm.id) posted=\(error == nil) as \(identifier) \(error?.localizedDescription ?? "")")
            self?.sendToPhone(DirectWatchSplitTestReport(alarmID: alarm.id, shown: error == nil, at: Date(),
                                                         reason: error?.localizedDescription).payload)
            completion(error)
        }
    }

    /// The phone's snooze state replaces the local copy. Snoozed alarms are removed from the screen,
    /// and their repeat copies not yet shown are cancelled.
    func receiveAlarmSnoozes(_ snoozes: DirectWatchAlarmSnoozes) {
        alarmSnoozes = snoozes
        saveAlarmSnoozes()
        let now = Date()
        // Missed Reading is scheduled ahead: reschedule it for the new snooze (in order, not cleared here).
        let missedSnoozed = snoozes.isSnoozed(.missedReading, at: now)
        updateSplitMissedReading(clearDelivered: missedSnoozed)
        let snoozed = DirectWatchAlertPolicy.GlucoseAlert.allCases.filter { $0 != .missedReading && snoozes.isSnoozed($0, at: now) }
        guard !snoozed.isEmpty else { return }
        clearNotifications(snoozed.flatMap { WatchAlarmNotifications.kinds(for: $0) })
    }

    /// The user answered one copy of an alarm or test: the other copy is not needed (a pending repeat
    /// never sounds, a delivered first copy goes).
    private func removeOtherCopies(ofPosting postingID: String?) {
        guard let posting = WatchAlarmNotifications.Posting(postingID: postingID) else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: posting.identifiers)
        center.removeDeliveredNotifications(withIdentifiers: posting.identifiers)
    }

    /// The user opened, dismissed or snoozed a glucose alarm here. Tell the phone so it stops its
    /// escalation and, for a snooze, snoozes the same alarm on the phone.
    func respondToAlarm(kind: String?, alarmID: String?, readingAt: Date? = nil, postingID: String? = nil, snoozed: Bool) {
        removeOtherCopies(ofPosting: postingID)
        guard let kind, let alert = DirectWatchAlertPolicy.GlucoseAlert(rawValue: kind) else { return }
        guard !DirectWatchSplitAlarm.isTestID(alarmID) else {
            // A test from the phone's Alarm Types settings: no local snooze, nothing to tell the phone.
            log("Test alarm response ignored, snoozed=\(snoozed)")
            return
        }
        if snoozed {
            // Keep the Watch quiet while the phone is away. The phone answers with its own period.
            alarmSnoozes.until[alert] = max(alarmSnoozes.until[alert] ?? .distantPast,
                                            Date().addingTimeInterval(ConstantsDirectWatch.localAlarmSnoozeInterval))
            saveAlarmSnoozes()
        }
        if alert == .missedReading {
            // Opened or dismissed: again in 5 minutes if readings are still missing, as on the phone.
            // Its repeats scheduled ahead move with it.
            if !snoozed {
                UserDefaults.standard.set(Date().addingTimeInterval(DirectWatchAlertPolicy.splitMissedReadingRearmInterval),
                                          forKey: ConstantsDirectWatch.missedReadingRearmKey)
            }
            updateSplitMissedReading()
        }
        let ack = DirectWatchSplitAlarmAck(alarmID: alarmID, alert: alert, snoozed: snoozed, at: Date(), readingAt: readingAt)
        log("Alarm response: \(alert.rawValue), snoozed=\(snoozed), reading=\(readingAt?.ISO8601Format() ?? "none")")
        // Queued and live: the phone stops waiting as soon as either arrives; duplicates are harmless.
        sendToPhone(ack.payload)
    }

    /// Opening the app answers every glucose alarm still on screen.
    func acknowledgeDeliveredAlarms() {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let alarms = notifications.filter { $0.request.content.categoryIdentifier == ConstantsDirectWatch.alarmCategoryID }
            let identifiers = alarms.map(\.request.identifier)
            // Both copies of one posting answer once.
            var postings = Set<String>()
            let responses = alarms.compactMap { notification -> (String?, String?, Date?, String?)? in
                let userInfo = notification.request.content.userInfo
                let posting = userInfo[ConstantsDirectWatch.alarmPostingUserInfoKey] as? String
                if let posting, !postings.insert(posting).inserted { return nil }
                return (userInfo[ConstantsDirectWatch.alarmKindUserInfoKey] as? String,
                        userInfo[ConstantsDirectWatch.alarmIDUserInfoKey] as? String,
                        (userInfo[ConstantsDirectWatch.alarmReadingUserInfoKey] as? Double).map(Date.init(timeIntervalSince1970:)),
                        posting)
            }
            DispatchQueue.main.async { [weak self] in
                guard !responses.isEmpty else { return }
                center.removeDeliveredNotifications(withIdentifiers: identifiers)
                responses.forEach { self?.respondToAlarm(kind: $0.0, alarmID: $0.1, readingAt: $0.2, postingID: $0.3, snoozed: false) }
            }
        }
    }

    private func saveAlarmSnoozes() {
        UserDefaults.standard.set(try? JSONEncoder().encode(alarmSnoozes), forKey: ConstantsDirectWatch.alarmSnoozesKey)
    }

    var connectionEventPayload: [String: Any] {
        guard isConfigured, let connectionIdentity, let lastConnectedAt else { return [:] }
        return DirectWatchConnectionEvent(connection: connectionIdentity, connectedAt: lastConnectedAt,
                                          controlID: collectionControl?.id).payload
    }

    // MARK: - Phone sync and diagnostics

    /// Live messages provide immediate delivery. Queued transfers survive a missing phone.
    /// Keep only one live reading batch in flight, falling back after a bounded reply timeout.
    func sync() {
        publishCollectionControl()
        let session = WCSession.default
        if session.activationState == .activated && session.isReachable {
            session.sendMessage(DirectWatchCompatibility.outgoing(["directWatchStatus": "\(status); pending=\(pendingCount)"].merging(uploadCoordinator.statusPayload, uniquingKeysWith: { _, new in new }).merging(collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new })
                .merging(currentAlarmStatusPayload, uniquingKeysWith: { _, new in new })
                .merging(connectionEventPayload, uniquingKeysWith: { _, new in new })), replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    self?.recordLivePhoneContact()
                    self?.receiveCollectionControl(response)
                }
            }, errorHandler: nil)
        }
        if let id = liveSyncID, let startedAt = liveSyncStartedAt, Date().timeIntervalSince(startedAt) >= DirectWatchCollectionPolicy.liveSyncReplyTimeout {
            expireLiveSync(id)
            return
        }
        guard session.activationState == .activated, liveSyncID == nil, Date().timeIntervalSince(lastSync) > 5 else { return }
        guard let batch = pendingBatch() else { return }
        let payload = batch.payload
        lastSync = Date()
        if session.isReachable {
            let id = UUID()
            liveSyncID = id
            liveSyncStartedAt = .now
            liveSyncTimeout?.invalidate()
            liveSyncTimeout = scheduleTimer(after: DirectWatchCollectionPolicy.liveSyncReplyTimeout) { [weak self] in
                self?.expireLiveSync(id)
            }
            log("Sending live batch, count=\(batch.count)")
            session.sendMessage(DirectWatchCompatibility.outgoing(payload), replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.recordLivePhoneContact()
                    self.finishLiveSync(id)
                    self.acknowledge(response)
                    if (response["directWatchAcknowledged"] as? [String])?.isEmpty == true {
                        self.log("Phone did not acknowledge batch, verify active sensor and native transmitter configuration")
                    }

                }
            }, errorHandler: { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.liveSyncID == id else { return }
                    self.finishLiveSync(id)
                    self.log("Live sync failed: \(error.localizedDescription)")
                    self.queuePendingBatch()
                }
            })
        } else { queueBatch(payload) }
    }

    // A late reply can still acknowledge its own saved identities, but must not end a newer
    // batch's timeout. The UUID scopes completion independently of the actual reading IDs.
    private func finishLiveSync(_ id: UUID) {
        guard liveSyncID == id else { return }
        liveSyncTimeout?.invalidate()
        liveSyncTimeout = nil
        liveSyncID = nil
        liveSyncStartedAt = nil
    }

    private func expireLiveSync(_ id: UUID) {
        guard liveSyncID == id else { return }
        finishLiveSync(id)
        log("Live sync reply overdue, retaining readings and using queued transfer")
        queuePendingBatch()
    }

    /// Send oldest unsynced samples first, prioritising the active sensor. Never discard old
    /// pending identities merely because their configuration is temporarily unavailable.
    private func pendingBatch() -> (count: Int, payload: [String: Any])? {
        let pending = readings.filter { pendingIDs.contains($0.id) }
        let current = pending.filter { reading in configuration.map { reading.belongs(to: $0) } ?? false }
        let batch = Array((current.isEmpty ? pending : current).suffix(ConstantsDirectWatch.maximumSyncBatchReadings))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard !batch.isEmpty, let data = try? encoder.encode(batch) else { return nil }
        // The alarm status rides along, so the phone learns it from queued batches too.
        return (batch.count, ["directWatchReadings": data].merging(connectionEventPayload, uniquingKeysWith: { _, new in new })
            .merging(currentAlarmStatusPayload, uniquingKeysWith: { _, new in new }))
    }

    private func queuePendingBatch() {
        if let batch = pendingBatch() { queueBatch(batch.payload) }
    }

    private func queueBatch(_ payload: [String: Any]) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard !session.outstandingUserInfoTransfers.contains(where: { DirectWatchCompatibility.normalized($0.userInfo)["directWatchReadings"] != nil }) else { return }
        // Delivery may finish before the phone's acknowledgement returns. Avoid queuing
        // the same batch on every Bluetooth callback while preserving retry after a minute.
        let data = payload["directWatchReadings"] as? Data
        guard data != lastQueuedBatchData || Date().timeIntervalSince(lastQueuedBatchAt) >= 60 else { return }
        session.transferUserInfo(DirectWatchCompatibility.outgoing(payload))
        lastQueuedBatchData = data
        lastQueuedBatchAt = .now
        log("Queued batch for phone")
    }

    /// Transfer completion alone is not delivery confirmation: only the phone's post-save
    /// identities remove samples from the durable queue. Roll back the queue if saving fails.
    func acknowledge(_ payload: [String: Any]) {
        let payload = DirectWatchCompatibility.normalized(payload)
        receiveCollectionControl(payload)
        guard let ids = payload["directWatchAcknowledged"] as? [String], !ids.isEmpty else { return }
        let previous = pendingIDs
        pendingIDs.subtract(ids)
        guard pendingIDs != previous else { return }
        if save() {
            log("Phone acknowledged \(ids.count) readings, pending=\(pendingCount)")
            if pendingCount > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.sync() } }
        } else { pendingIDs = previous }
    }

    func reportLogReply(requestID: String, offset: Int) -> [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime
        if offset == 0 {
            log("Issue Report log requested")
            reportLogSnapshot = (requestID, Data((journal.joined(separator: "\n") + "\n").utf8), now)
        }
        guard let snapshot = reportLogSnapshot, snapshot.id == requestID, now - snapshot.createdAt < DirectWatchLogReply.requestTimeout,
              let reply = DirectWatchLogReply.payload(data: snapshot.data, requestID: requestID, offset: offset) else {
            return ["directWatchLogFailed": true, DirectWatchLogReply.requestIDKey: requestID]
        }
        if offset + DirectWatchLogReply.chunkBytes >= snapshot.data.count { reportLogSnapshot = nil }
        return reply
    }

    @discardableResult func sendLogs(requestID: String? = nil) -> Bool {
        guard WCSession.default.activationState == .activated else { return false }
        log("Log export requested")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Direct-to-Watch-\(UUID().uuidString).log")
        do {
            try (journal.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            var metadata: [String: Any] = ["directWatchLog": true]
            metadata["directWatchLogRequestID"] = requestID
            WCSession.default.transferFile(url, metadata: DirectWatchCompatibility.outgoing(metadata))
            // A queued transfer can wait for the phone. Only the phone can confirm receipt.
            return true
        } catch {
            status = String(format: TextsDirectWatch.exportFailedFormat, error.localizedDescription)
            return false
        }
    }
}
