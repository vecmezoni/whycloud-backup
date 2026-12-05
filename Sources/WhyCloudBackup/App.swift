import AppKit
import AppUpdater
import Foundation
import Observation
import ServiceManagement
import SwiftUI
import UserNotifications
import WhyCloudCore

func errorText(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

private enum EncryptionMode {
    case enable, change, disable

    func spec(for name: String) -> (
        title: String, prompt: String, button: String, placeholders: [String],
        errTitle: String, okTitle: String, okMsg: String
    ) {
        switch self {
        case .enable:
            return (
                String(localized: "Turn On Encryption for “\(name)”", bundle: .whyCloud),
                String(localized: "Enter a password to protect backups. You’ll need this password to restore.", bundle: .whyCloud),
                String(localized: "Turn On", bundle: .whyCloud),
                [
                    String(localized: "New Password", bundle: .whyCloud),
                    String(localized: "Verify Password", bundle: .whyCloud),
                ],
                String(localized: "Couldn’t Turn On Encryption", bundle: .whyCloud),
                String(localized: "Encryption Is On", bundle: .whyCloud),
                String(localized: "Backups of “\(name)” are now encrypted. Keep the password somewhere safe — backups can’t be restored without it.", bundle: .whyCloud)
            )
        case .change:
            return (
                String(localized: "Change Backup Password for “\(name)”", bundle: .whyCloud),
                String(localized: "Enter your current password and a new password.", bundle: .whyCloud),
                String(localized: "Change Password", bundle: .whyCloud),
                [
                    String(localized: "Current Password", bundle: .whyCloud),
                    String(localized: "New Password", bundle: .whyCloud),
                    String(localized: "Verify New Password", bundle: .whyCloud),
                ],
                String(localized: "Couldn’t Change Password", bundle: .whyCloud),
                String(localized: "Password Changed", bundle: .whyCloud),
                String(localized: "Use the new password to restore future backups.", bundle: .whyCloud)
            )
        case .disable:
            return (
                String(localized: "Turn Off Encryption for “\(name)”", bundle: .whyCloud),
                String(localized: "Enter the current backup password to turn off encryption. Automatic backups will pause while encryption is off.", bundle: .whyCloud),
                String(localized: "Turn Off", bundle: .whyCloud),
                [String(localized: "Current Password", bundle: .whyCloud)],
                String(localized: "Couldn’t Turn Off Encryption", bundle: .whyCloud),
                String(localized: "Encryption Is Off", bundle: .whyCloud),
                String(localized: "Backups of “\(name)” are paused until you turn encryption back on.", bundle: .whyCloud)
            )
        }
    }
}

@MainActor
@Observable
final class UpdateController {
    private let updater = AppUpdater(owner: "vecmezoni", repo: "whycloud-backup")

    private(set) var availableUpdate: Update?
    private(set) var isChecking = false
    private(set) var installingVersion: String?

    @ObservationIgnored private var activeCheckTask: Task<Update?, Error>?
    @ObservationIgnored private var periodicTask: Task<Void, Never>?

    var isInstalling: Bool { installingVersion != nil }
    var isBusy: Bool { isChecking || isInstalling }

    var menuTitle: String {
        if let version = installingVersion {
            return String(localized: "Installing Update v\(version)…", bundle: .whyCloud)
        }
        if let update = availableUpdate {
            return String(localized: "Update to v\(update.version) & Relaunch…", bundle: .whyCloud)
        }
        if isChecking {
            return String(localized: "Checking for Updates…", bundle: .whyCloud)
        }
        return String(localized: "Check for Updates…", bundle: .whyCloud)
    }

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private var currentVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    func startBackgroundChecks() {
        guard periodicTask == nil, isBundledApp else { return }
        periodicTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            while let self, !Task.isCancelled {
                if !self.isInstalling {
                    _ = try? await self.runCheck()
                }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    func stopBackgroundChecks() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    func performMenuAction() {
        if let update = availableUpdate {
            Task { await install(update) }
        } else {
            Task { await performManualCheck() }
        }
    }

    private func runCheck() async throws -> Update? {
        if let existing = activeCheckTask {
            return try await existing.value
        }
        isChecking = true
        let task = Task<Update?, Error> { @MainActor [weak self] in
            guard let self else { return nil }
            let latest = try await self.updater.check()
            guard !self.isInstalling else {
                await latest?.discard()
                return nil
            }
            if let latest {
                if self.availableUpdate?.version != latest.version {
                    await self.availableUpdate?.discard()
                    self.availableUpdate = latest
                } else {
                    await latest.discard()
                }
            } else {
                await self.availableUpdate?.discard()
                self.availableUpdate = nil
            }
            return self.availableUpdate
        }
        activeCheckTask = task
        defer {
            activeCheckTask = nil
            isChecking = false
        }
        return try await task.value
    }

    private func performManualCheck() async {
        let shell = AppShell.shared
        guard isBundledApp else {
            shell.showAlert(
                title: String(localized: "Updates Unavailable", bundle: .whyCloud),
                message: String(localized: "Automatic updates require running the packaged whyCloud Backup app.", bundle: .whyCloud)
            )
            return
        }
        guard !isInstalling else { return }

        let discovered: Update?
        do {
            discovered = try await runCheck()
        } catch {
            shell.showAlert(title: String(localized: "Update Check Failed", bundle: .whyCloud), message: errorText(error))
            return
        }

        guard let update = discovered else {
            shell.showAlert(
                title: String(localized: "You’re Up to Date", bundle: .whyCloud),
                message: String(localized: "whyCloud Backup \(currentVersionString) is the latest version available.", bundle: .whyCloud)
            )
            return
        }

        if shell.promptConfirm(
            title: String(localized: "whyCloud Backup \(update.version) Is Available", bundle: .whyCloud),
            message: String(localized: "Download, install, and relaunch whyCloud Backup now?", bundle: .whyCloud),
            confirmButton: String(localized: "Update & Relaunch", bundle: .whyCloud),
            destructive: false
        ) {
            await install(update)
        }
    }

    private func install(_ update: Update) async {
        guard !isBusy else { return }
        let shell = AppShell.shared
        guard confirmStopActiveWorkIfNeeded(shell: shell) else { return }

        installingVersion = update.version
        let prepared: PreparedUpdate
        do {
            prepared = try await update.prepareInstallation()
        } catch {
            installingVersion = nil
            // Clear the reference because prepareInstallation marks the Update consumed.
            availableUpdate = nil
            shell.showAlert(title: String(localized: "Couldn’t Prepare Update", bundle: .whyCloud), message: errorText(error))
            return
        }

        guard confirmStopActiveWorkIfNeeded(shell: shell) else {
            await prepared.discard()
            installingVersion = nil
            availableUpdate = nil
            return
        }

        stopBackgroundChecks()
        availableUpdate = nil
        shell.quitting = true
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        await shell.store.shutdown()
        shell.clearSleepAssertion()

        do {
            try await prepared.installAndRelaunch()
            shell.readyToTerminateForUpdate = true
        } catch {
            installingVersion = nil
            await prepared.discard()
            let errMsg = errorText(error)
            shell.showAlert(
                title: String(localized: "Couldn’t Install Update", bundle: .whyCloud),
                message: String(localized: "\(errMsg)\n\nwhyCloud Backup will quit now so backups stay in a clean state.", bundle: .whyCloud)
            )
            shell.readyToTerminateForUpdate = true
            NSApp.terminate(nil)
        }
    }

    private func confirmStopActiveWorkIfNeeded(shell: AppShell) -> Bool {
        guard shell.store.hasActiveWork else { return true }
        return shell.promptConfirm(
            title: String(localized: "Stop Active Operation and Update?", bundle: .whyCloud),
            message: String(localized: "A backup or device operation is currently in progress. Installing the update will cancel it and relaunch whyCloud Backup.", bundle: .whyCloud),
            confirmButton: String(localized: "Update & Relaunch", bundle: .whyCloud),
            destructive: true
        )
    }
}

@MainActor
final class AppShell {
    static let shared = AppShell()

    let store: BackupStore
    let updater = UpdateController()
    fileprivate var quitting = false
    fileprivate var readyToTerminateForUpdate = false

    private var sleepToken: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var activeObserver: NSObjectProtocol?

    private lazy var relativeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.doesRelativeDateFormatting = true
        return fmt
    }()

    private lazy var timeOnlyFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateStyle = .none
        fmt.timeStyle = .short
        return fmt
    }()

    private init() {
        do {
            let started = try BackupStore.start()
            self.store = started
        } catch AppError.alreadyRunning {
            Self.presentAlert(
                title: String(localized: "whyCloud Backup", bundle: .whyCloud),
                message: errorText(AppError.alreadyRunning)
            )
            exit(0)
        } catch {
            Self.presentAlert(
                title: String(localized: "whyCloud Backup Couldn’t Start", bundle: .whyCloud),
                message: errorText(error)
            )
            exit(1)
        }

        installSignalHandlers()
        observeStore()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.store.refreshFullDiskAccess() }
        }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    private func observeStore() {
        syncSideEffects()
        trackStoreChanges()
    }

    private func trackStoreChanges() {
        withObservationTracking {
            _ = store.alerts
            _ = store.devices
            _ = store.pairingInFlight
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncSideEffects()
                self.trackStoreChanges()
            }
        }
    }

    private func syncSideEffects() {
        let pending = store.consumeAlerts()
        if !pending.isEmpty {
            deliverNotifications(pending)
        }
        updateSleepAssertion(active: store.hasActiveWork)
    }

    fileprivate func clearSleepAssertion() {
        updateSleepAssertion(active: false)
    }

    private func updateSleepAssertion(active: Bool) {
        if active && sleepToken == nil {
            sleepToken = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled,
                reason: String(localized: "whyCloud Backup is backing up a device", bundle: .whyCloud)
            )
        } else if !active, let token = sleepToken {
            ProcessInfo.processInfo.endActivity(token)
            sleepToken = nil
        }
    }

    private func deliverNotifications(_ alerts: [UserAlert]) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // MARK: - Formatting

    var activeStatusSystemSymbol: String? {
        if store.activeBackupDevice != nil { return "arrow.triangle.2.circlepath.icloud" }
        if !store.hasFullDiskAccess || store.devices.contains(where: { $0.activity.isError }) {
            return "exclamationmark.icloud"
        }
        return nil
    }

    static let hasCustomBrandSymbol: Bool = {
        NSImage(symbolName: "whycloud.symbol", bundle: nil, variableValue: 1.0) != nil
    }()

    var headerLine: String {
        if !store.hasFullDiskAccess { return String(localized: "Full Disk Access Required", bundle: .whyCloud) }
        if let active = store.activeBackupDevice { return String(localized: "\(active.name) — Backing Up…", bundle: .whyCloud) }
        if store.devices.isEmpty { return String(localized: "No Devices", bundle: .whyCloud) }
        if let newest = store.devices.compactMap(\.lastSuccessAt).max() {
            let formatted = formatRelative(newest)
            return String(localized: "Latest Backup: \(formatted)", bundle: .whyCloud)
        }
        return String(localized: "No Backups Yet", bundle: .whyCloud)
    }

    func formatRelative(_ date: Date) -> String {
        relativeFormatter.string(from: date)
    }

    func phaseText(for dev: ManagedDevice) -> String? {
        switch dev.activity {
        case .backingUp: return String(localized: "Backing Up…", bundle: .whyCloud)
        case .probing: return String(localized: "Connecting…", bundle: .whyCloud)
        case .changingEncryption: return String(localized: "Updating Encryption…", bundle: .whyCloud)
        case .debouncingUnlock: return String(localized: "Waiting to Start…", bundle: .whyCloud)
        case .queued: return String(localized: "Waiting for Another Backup…", bundle: .whyCloud)
        case let .sleeping(_, locked):
            return locked
                ? String(localized: "Locked — Unlock to Back Up", bundle: .whyCloud)
                : String(localized: "Not Reachable on Wi-Fi", bundle: .whyCloud)
        case let .snoozed(until):
            let time = timeOnlyFormatter.string(from: until)
            return String(localized: "Backups Skipped Until \(time)", bundle: .whyCloud)
        case .error: return String(localized: "Last Backup Failed", bundle: .whyCloud)
        case .idle: return nil
        }
    }

    // MARK: - Commands & Dialogs

    func run(_ errorTitle: String, _ op: () throws -> Void) {
        do {
            try op()
        } catch {
            showAlert(title: errorTitle, message: errorText(error))
        }
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func openFolder(_ path: String, requiresFullDiskAccess: Bool = false) {
        if requiresFullDiskAccess && !store.refreshFullDiskAccess() {
            if promptConfirm(
                title: String(localized: "Full Disk Access Required", bundle: .whyCloud),
                message: String(localized: "macOS blocks access to MobileSync/Backup until whyCloud Backup has Full Disk Access.\n\nOpen System Settings ▸ Privacy & Security ▸ Full Disk Access?", bundle: .whyCloud),
                confirmButton: String(localized: "Open Settings", bundle: .whyCloud),
                destructive: false
            ) {
                openFullDiskAccessSettings()
            }
            return
        }
        do {
            try store.prepareFolder(path)
            if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
                showAlert(
                    title: String(localized: "Couldn’t Open Folder", bundle: .whyCloud),
                    message: String(localized: "macOS couldn’t open \(path).", bundle: .whyCloud)
                )
            }
        } catch {
            showAlert(title: String(localized: "Couldn’t Open Folder", bundle: .whyCloud), message: errorText(error))
        }
    }

    func toggleLaunchAtLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled {
                try svc.unregister()
            } else {
                try svc.register()
                if svc.status == .requiresApproval,
                   promptConfirm(
                       title: String(localized: "Allow in Login Items", bundle: .whyCloud),
                       message: String(localized: "whyCloud Backup is switched off in System Settings ▸ General ▸ Login Items. Open Login Items to enable it?", bundle: .whyCloud),
                       confirmButton: String(localized: "Open Login Items", bundle: .whyCloud),
                       destructive: false
                   )
                {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            showAlert(title: String(localized: "Couldn’t Change Login Item", bundle: .whyCloud), message: error.localizedDescription)
        }
    }

    func pairUsbFlow() {
        guard promptConfirm(
            title: String(localized: "Pair a New Device", bundle: .whyCloud),
            message: String(localized: "Connect your iPhone or iPad with a USB cable and unlock it.\n\nWhen asked on the device, tap Trust and enter your passcode.", bundle: .whyCloud),
            confirmButton: String(localized: "Pair", bundle: .whyCloud),
            destructive: false
        ) else { return }

        Task {
            do {
                let info = try await store.pairUsb()
                guard !quitting else { return }
                let msg = Self.pairReadyMessage(
                    wifiSync: info.wifiSyncEnabled,
                    willEncrypt: info.willEncrypt
                )
                showAlert(title: String(localized: "“\(info.deviceName)” Is Ready", bundle: .whyCloud), message: msg)
            } catch {
                guard !quitting else { return }
                showAlert(title: String(localized: "Couldn’t Pair Device", bundle: .whyCloud), message: errorText(error))
            }
        }
    }

    private static func pairReadyMessage(wifiSync: Bool, willEncrypt: Bool) -> String {
        let base = wifiSync
            ? String(localized: "Backups will run automatically over Wi-Fi according to your schedule.", bundle: .whyCloud)
            : String(localized: "Wi-Fi backups couldn’t be turned on, so use Back Up Now while connected by USB.", bundle: .whyCloud)
        if willEncrypt { return base }
        let pause = String(localized: "Backups are paused until you turn on encryption. Choose this device ▸ Encryption ▸ Turn On Encryption… in the menu bar.", bundle: .whyCloud)
        return wifiSync ? pause : "\(base)\n\n\(pause)"
    }

    private func passwordsMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        showAlert(
            title: String(localized: "Passwords Don’t Match", bundle: .whyCloud),
            message: String(localized: "Enter the same password twice.", bundle: .whyCloud)
        )
        return false
    }

    fileprivate func encryptionFlow(_ dev: ManagedDevice, mode: EncryptionMode) {
        let s = mode.spec(for: dev.name)
        guard let inputs = promptPasswords(
            title: s.title,
            message: s.prompt,
            confirmButton: s.button,
            placeholders: s.placeholders
        ) else { return }

        if inputs.contains(where: \.isEmpty) {
            showAlert(
                title: String(localized: "Password Required", bundle: .whyCloud),
                message: String(localized: "Passwords can’t be empty.", bundle: .whyCloud)
            )
            return
        }

        let change: EncryptionChange
        switch mode {
        case .enable:
            guard passwordsMatch(inputs[0], inputs[1]) else { return }
            change = .enable(new: inputs[0])
        case .change:
            guard passwordsMatch(inputs[1], inputs[2]) else { return }
            change = .change(old: inputs[0], new: inputs[1])
        case .disable:
            change = .disable(old: inputs[0])
        }

        Task {
            do {
                try await store.changeEncryption(udid: dev.udid, change: change)
                guard !quitting else { return }
                showAlert(title: s.okTitle, message: s.okMsg)
            } catch {
                guard !quitting else { return }
                showAlert(title: s.errTitle, message: errorText(error))
            }
        }
    }

    func removeDeviceFlow(_ dev: ManagedDevice) {
        guard promptConfirm(
            title: String(localized: "Remove “\(dev.name)”?", bundle: .whyCloud),
            message: String(localized: "Its existing backups stay on disk. To back it up again, you’ll need to pair it again.", bundle: .whyCloud),
            confirmButton: String(localized: "Remove", bundle: .whyCloud),
            destructive: true
        ) else { return }
        run(String(localized: "Couldn’t Remove Device", bundle: .whyCloud)) { try store.removeDevice(udid: dev.udid) }
    }

    func showAlert(title: String, message: String) {
        Self.presentAlert(title: title, message: message)
    }

    private static func makeAlert(title: String, message: String, style: NSAlert.Style = .informational) -> NSAlert {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        return alert
    }

    private static func presentAlert(title: String, message: String) {
        let alert = makeAlert(title: title, message: message)
        alert.addButton(withTitle: String(localized: "OK", bundle: .whyCloud))
        alert.runModal()
    }

    func promptConfirm(title: String, message: String, confirmButton: String, destructive: Bool) -> Bool {
        let alert = Self.makeAlert(title: title, message: message, style: destructive ? .warning : .informational)
        let confirm = alert.addButton(withTitle: confirmButton)
        confirm.hasDestructiveAction = destructive
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .whyCloud))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func promptPasswords(title: String, message: String, confirmButton: String, placeholders: [String]) -> [String]? {
        let alert = Self.makeAlert(title: title, message: message)
        alert.addButton(withTitle: confirmButton)
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .whyCloud))

        let fields = placeholders.map { placeholder in
            let field = NSSecureTextField()
            field.placeholderString = placeholder
            field.widthAnchor.constraint(equalToConstant: 260).isActive = true
            return field
        }
        for i in 0..<max(0, fields.count - 1) { fields[i].nextKeyView = fields[i + 1] }
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        alert.layout()
        alert.window.initialFirstResponder = fields.first
        return alert.runModal() == .alertFirstButtonReturn ? fields.map(\.stringValue) : nil
    }

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.quitting else { return }
                    self.quitting = true
                    Task {
                        await self.store.shutdown()
                        exit(0)
                    }
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        AppShell.shared.updater.startBackgroundChecks()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let shell = AppShell.shared
        if shell.readyToTerminateForUpdate { return .terminateNow }
        if shell.updater.isInstalling { return .terminateCancel }
        if shell.quitting { return .terminateLater }
        if shell.store.hasActiveWork,
           !shell.promptConfirm(
               title: String(localized: "Stop Active Operation and Quit?", bundle: .whyCloud),
               message: String(localized: "A backup or device operation is currently in progress. Quitting now will cancel it.", bundle: .whyCloud),
               confirmButton: String(localized: "Quit", bundle: .whyCloud),
               destructive: true
           )
        {
            return .terminateCancel
        }
        shell.updater.stopBackgroundChecks()
        shell.quitting = true
        if sender.modalWindow != nil { sender.abortModal() }
        Task {
            await shell.store.shutdown()
            shell.clearSleepAssertion()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct DeviceSubmenu: View {
    let dev: ManagedDevice
    let store: BackupStore

    var body: some View {
        let shell = AppShell.shared
        Menu {
            let backupDate = dev.lastSuccessAt.map { shell.formatRelative($0) }
                ?? String(localized: "Never", bundle: .whyCloud)
            Text(String(localized: "Latest Backup: \(backupDate)", bundle: .whyCloud))
            if let status = shell.phaseText(for: dev) { Text(status) }
            if let pct = dev.batteryPct {
                Text(
                    dev.isCharging == true
                        ? String(localized: "Battery: \(Int(pct))%, Charging", bundle: .whyCloud)
                        : String(localized: "Battery: \(Int(pct))%", bundle: .whyCloud)
                )
            }
            if !dev.activity.isActiveBackup, let err = dev.lastError, !err.isEmpty {
                Text(err.count > 60 ? String(err.prefix(60)) + "…" : err)
            }
            Divider()

            PrimaryBackupButton(dev: dev, store: store)

            if dev.activity.isSnoozed {
                Button(String(localized: "Resume Backups", bundle: .whyCloud)) {
                    shell.run(String(localized: "Couldn’t Resume Backups", bundle: .whyCloud)) {
                        try store.resumeDevice(udid: dev.udid)
                    }
                }
            } else {
                Menu(String(localized: "Skip Backups", bundle: .whyCloud)) {
                    ForEach([
                        (String(localized: "For 1 Hour", bundle: .whyCloud), UInt32(1)),
                        (String(localized: "For 4 Hours", bundle: .whyCloud), UInt32(4)),
                        (String(localized: "Until Tomorrow", bundle: .whyCloud), UInt32(12)),
                    ], id: \.1) { label, hrs in
                        Button(label) {
                            shell.run(String(localized: "Couldn’t Skip Backups", bundle: .whyCloud)) {
                                try store.snoozeDevice(udid: dev.udid, hours: hrs)
                            }
                        }
                    }
                }
            }
            Divider()

            Button(String(localized: "Show in Finder", bundle: .whyCloud)) {
                let target = store.paths.backupRoot.appendingPathComponent(dev.udid, isDirectory: true).path
                shell.openFolder(target, requiresFullDiskAccess: true)
            }

            let canEnable = dev.encrypted != true
            let canModify = dev.encrypted != false
            Menu(String(localized: "Encryption", bundle: .whyCloud)) {
                Text(
                    dev.encrypted == true
                        ? String(localized: "Encrypted Backups: On", bundle: .whyCloud)
                        : (dev.encrypted == false
                            ? String(localized: "Encrypted Backups: Off", bundle: .whyCloud)
                            : String(localized: "Encrypted Backups: Unknown", bundle: .whyCloud))
                )
                Divider()
                Button(String(localized: "Turn On Encryption…", bundle: .whyCloud)) { shell.encryptionFlow(dev, mode: .enable) }
                    .disabled(!canEnable || dev.activity.isBusy)
                Button(String(localized: "Change Password…", bundle: .whyCloud)) { shell.encryptionFlow(dev, mode: .change) }
                    .disabled(!canModify || dev.activity.isBusy)
                Button(String(localized: "Turn Off Encryption…", bundle: .whyCloud)) { shell.encryptionFlow(dev, mode: .disable) }
                    .disabled(!canModify || dev.activity.isBusy)
            }
            Divider()

            Button(String(localized: "Remove “\(dev.name)”…", bundle: .whyCloud)) { shell.removeDeviceFlow(dev) }
        } label: {
            Label(dev.name, systemImage: dev.isIpad ? "ipad" : "iphone")
        }
    }
}

struct PrimaryBackupButton: View {
    let dev: ManagedDevice
    let store: BackupStore

    var body: some View {
        if dev.activity.canCancel {
            let label = if case .queued = dev.activity {
                String(localized: "Cancel Queued Backup", bundle: .whyCloud)
            } else {
                String(localized: "Stop Backing Up", bundle: .whyCloud)
            }
            Button(label) { store.cancelDevice(udid: dev.udid) }
        } else {
            Button(String(localized: "Back Up Now", bundle: .whyCloud)) {
                AppShell.shared.run(String(localized: "Couldn’t Start Backup", bundle: .whyCloud)) {
                    try store.backupDevice(udid: dev.udid)
                }
            }
        }
    }
}

private struct MenuBarContent: View {
    let store: BackupStore
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let shell = AppShell.shared
        Text(shell.headerLine)
        Text(store.settings.localizedScheduleSummary)
        if !store.hasFullDiskAccess {
            Button(String(localized: "Grant Full Disk Access…", bundle: .whyCloud)) { shell.openFullDiskAccessSettings() }
        }
        Divider()

        if !store.devices.isEmpty {
            Section(String(localized: "Devices", bundle: .whyCloud)) {
                ForEach(store.devices) { dev in
                    DeviceSubmenu(dev: dev, store: store)
                }
                if store.devices.count == 1 {
                    PrimaryBackupButton(dev: store.devices[0], store: store)
                } else {
                    Button(String(localized: "Back Up All Now", bundle: .whyCloud)) {
                        shell.run(String(localized: "Couldn’t Start Backup", bundle: .whyCloud)) { try store.backupAll() }
                    }
                }
            }
            Divider()
        }

        Button(
            store.pairingInFlight
                ? String(localized: "Pairing Device via USB…", bundle: .whyCloud)
                : String(localized: "Pair New Device…", bundle: .whyCloud)
        ) {
            shell.pairUsbFlow()
        }
        .disabled(store.pairingInFlight)
        Divider()

        Button(String(localized: "Open Backups Folder", bundle: .whyCloud)) {
            shell.openFolder(store.paths.backupRoot.path, requiresFullDiskAccess: true)
        }
        Button(String(localized: "Open Logs Folder", bundle: .whyCloud)) { shell.openFolder(store.paths.logsDir.path) }
        Button(String(localized: "Settings…", bundle: .whyCloud)) {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")

        Toggle(
            String(localized: "Open at Login", bundle: .whyCloud),
            isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { _ in shell.toggleLaunchAtLogin() }
            )
        )
        Divider()

        Button(shell.updater.menuTitle) {
            shell.updater.performMenuAction()
        }
        .disabled(shell.updater.isBusy)

        Button(String(localized: "About whyCloud Backup", bundle: .whyCloud)) {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        }
        Button(String(localized: "Quit whyCloud Backup", bundle: .whyCloud)) { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@main
struct WhyCloudBackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let store = AppShell.shared.store

    var body: some Scene {
        let shell = AppShell.shared
        MenuBarExtra {
            MenuBarContent(store: store)
        } label: {
            if let systemName = shell.activeStatusSystemSymbol {
                Image(systemName: systemName)
            } else if AppShell.hasCustomBrandSymbol {
                Image("whycloud.symbol")
            } else {
                Image(systemName: "icloud.and.arrow.up")
            }
        }

        Settings {
            SettingsView(store: store)
        }
    }
}
