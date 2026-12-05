import CoreFoundation
import Darwin
import Foundation
import os

public enum ConnectionInterface: String, Equatable, Sendable {
    case usb
    case wifi
}

public enum DeviceTransportEvent: Equatable, Sendable {
    case attached(udid: String, interface: ConnectionInterface)
    case detached(udid: String, interface: ConnectionInterface)
}

public protocol DeviceClient: Sendable {
    func startEvents(_ handler: @escaping @Sendable (DeviceTransportEvent) -> Void) throws
    func stopEvents()
    func probe(udid: String, waitForAttachSecs: TimeInterval) async throws -> DeviceProbe
    func pairUsb() async throws -> PairedReply
    func runBackup(udid: String) async throws
    func cancelBackup(udid: String)
    func changeEncryption(udid: String, change: EncryptionChange) async throws
}

public func mapAMDErrorName(_ name: String?, code: Int32) -> BackupError {
    let label = name ?? String(format: "0x%08x", UInt32(bitPattern: code))
    switch label {
    case "kAMDInvalidHostIDError":
        return .invalidHostId
    case "kAMDEscrowLockedError":
        return .escrowLocked
    case "kAMDPasswordProtectedError", "kAMDPasswordRequiredError":
        return .passwordProtected
    case "kAMDMuxConnectError", "kAMDMuxError", "kAMDSendMessageError",
         "kAMDReceiveMessageError", "kAMDDeviceDisconnectedError":
        return .sleeping(label)
    default:
        return .unreachable(label)
    }
}

public func mapBackupToolError(rc: Int32, lastNegativeErr: Int32, hasFullDiskAccess: Bool, canceled: Bool) -> BackupError {
    if canceled {
        return .canceled
    }
    if !hasFullDiskAccess {
        return .fullDiskAccessRequired
    }
    let code = lastNegativeErr != 0 ? lastNegativeErr : rc
    if code == -40 {
        return .escrowLocked
    }
    if code == -1 {
        return .sleeping(String(localized: "device unreachable", bundle: .whyCloud))
    }
    return .deviceError(code: code, description: String(localized: "AppleMobileBackup exited with code \(Int(code))", bundle: .whyCloud))
}

private final class MobileDeviceAPI: @unchecked Sendable {
    typealias NotifyCallback = @convention(c) (UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Void
    typealias FnSubscribeWithOptions = @convention(c) (
        NotifyCallback, UInt32, UInt32, UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>?, CFDictionary?
    ) -> Int32
    typealias FnUnsubscribe = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias FnCopyDeviceID = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFString>?
    typealias FnGetInterfaceType = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias FnDeviceOp = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias FnCopyValue = @convention(c) (UnsafeMutableRawPointer, CFString?, CFString?) -> Unmanaged<CFTypeRef>?
    typealias FnSetValue = @convention(c) (UnsafeMutableRawPointer, CFString?, CFString, CFTypeRef) -> Int32
    typealias FnCancelBackup = @convention(c) (CFString) -> Void
    typealias FnChangePassword = @convention(c) (CFString, CFString, CFString, UnsafeMutablePointer<Int32>?) -> Int32
    typealias FnInitialize = @convention(c) (CFString?) -> Void
    typealias FnErrorString = @convention(c) (Int32) -> UnsafePointer<CChar>?

    static let shared = MobileDeviceAPI()

    private let handle: UnsafeMutableRawPointer
    let subscribeWithOptions: FnSubscribeWithOptions
    let unsubscribe: FnUnsubscribe
    let copyDeviceIdentifier: FnCopyDeviceID
    let getInterfaceType: FnGetInterfaceType
    let connect: FnDeviceOp
    let disconnect: FnDeviceOp
    let validatePairing: FnDeviceOp
    let pair: FnDeviceOp
    let startSession: FnDeviceOp
    let stopSession: FnDeviceOp
    let copyValue: FnCopyValue
    let setValue: FnSetValue
    let cancelBackupRestore: FnCancelBackup?
    let changeBackupPassword: FnChangePassword?
    let errorString: FnErrorString?

    private static func sym<T>(_ handle: UnsafeMutableRawPointer, _ name: String) -> T? {
        dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
    }

    private init?() {
        let path = "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice"
        guard let h = dlopen(path, RTLD_LAZY),
              let sub: FnSubscribeWithOptions = Self.sym(h, "AMDeviceNotificationSubscribeWithOptions"),
              let unsub: FnUnsubscribe = Self.sym(h, "AMDeviceNotificationUnsubscribe"),
              let copyID: FnCopyDeviceID = Self.sym(h, "AMDeviceCopyDeviceIdentifier"),
              let ifaceType: FnGetInterfaceType = Self.sym(h, "AMDeviceGetInterfaceType"),
              let conn: FnDeviceOp = Self.sym(h, "AMDeviceConnect"),
              let disc: FnDeviceOp = Self.sym(h, "AMDeviceDisconnect"),
              let valPair: FnDeviceOp = Self.sym(h, "AMDeviceValidatePairing"),
              let pairFn: FnDeviceOp = Self.sym(h, "AMDevicePair"),
              let startSess: FnDeviceOp = Self.sym(h, "AMDeviceStartSession"),
              let stopSess: FnDeviceOp = Self.sym(h, "AMDeviceStopSession"),
              let copyVal: FnCopyValue = Self.sym(h, "AMDeviceCopyValue"),
              let setVal: FnSetValue = Self.sym(h, "AMDeviceSetValue")
        else {
            return nil
        }
        self.handle = h
        self.subscribeWithOptions = sub
        self.unsubscribe = unsub
        self.copyDeviceIdentifier = copyID
        self.getInterfaceType = ifaceType
        self.connect = conn
        self.disconnect = disc
        self.validatePairing = valPair
        self.pair = pairFn
        self.startSession = startSess
        self.stopSession = stopSess
        self.copyValue = copyVal
        self.setValue = setVal
        self.cancelBackupRestore = Self.sym(h, "AMSCancelBackupRestore")
        self.changeBackupPassword = Self.sym(h, "AMSChangeBackupPassword")
        self.errorString = Self.sym(h, "AMDErrorString")
        let initialize: FnInitialize? = Self.sym(h, "AMSInitialize")
        initialize?(nil)
    }

    func error(for rc: Int32) -> BackupError {
        let name = errorString?(rc).map { String(cString: $0) }
        return mapAMDErrorName(name, code: rc)
    }
}

private struct StoredDeviceKey: Hashable {
    let udidKey: String
    let interface: ConnectionInterface
}

private struct StoredDeviceEntry {
    let udid: String
    let retained: UnsafeMutableRawPointer
}

private final class NotificationBridgeBox: @unchecked Sendable {
    weak var client: LiveMobileDeviceClient?
    init(client: LiveMobileDeviceClient) { self.client = client }
}

private final class RetainedDevice: @unchecked Sendable {
    let ptr: UnsafeMutableRawPointer

    init(_ raw: UnsafeMutableRawPointer) {
        _ = Unmanaged<AnyObject>.fromOpaque(raw).retain()
        self.ptr = raw
    }

    deinit {
        Unmanaged<AnyObject>.fromOpaque(ptr).release()
    }
}

public final class LiveMobileDeviceClient: DeviceClient, @unchecked Sendable {
    private let paths: AppPaths
    private let logger: AppLogger?
    private let lock = NSLock()

    private var handles: [StoredDeviceKey: StoredDeviceEntry] = [:]
    private var pointerKeys: [UInt: StoredDeviceKey] = [:]
    private var eventHandler: (@Sendable (DeviceTransportEvent) -> Void)?
    private var listenerThread: Thread?
    private var listenerRunLoop: CFRunLoop?
    private var subscription: UnsafeMutableRawPointer?
    private var stoppedSema: DispatchSemaphore?
    private var canceledUdids = Set<String>()
    private var activeProcesses: [String: Process] = [:]

    private static let backupToolCandidates = [
        "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/AppleMobileDeviceHelper.app/Contents/Resources/AppleMobileBackup",
        "/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/Current/AppleMobileDeviceHelper.app/Contents/Resources/AppleMobileBackup",
    ]

    private let blockingQueue = DispatchQueue(label: "com.whycloudbackup.mobiledevice", attributes: .concurrent)

    public init(paths: AppPaths = .resolve(), logger: AppLogger? = nil) {
        self.paths = paths
        self.logger = logger
    }

    deinit {
        stopEvents()
    }

    public func startEvents(_ handler: @escaping @Sendable (DeviceTransportEvent) -> Void) throws {
        stopEvents()
        guard let api = MobileDeviceAPI.shared else {
            throw AppError.message(String(localized: "Failed to load Apple MobileDevice.framework", bundle: .whyCloud))
        }

        let startSema = DispatchSemaphore(value: 0)
        let threadDoneSema = DispatchSemaphore(value: 0)
        let startError = OSAllocatedUnfairLock<BackupError?>(initialState: nil)

        lock.withLock {
            self.eventHandler = handler
            self.stoppedSema = threadDoneSema
        }

        let thread = Thread { [weak self] in
            defer { threadDoneSema.signal() }
            guard let self else {
                startSema.signal()
                return
            }
            let rl = CFRunLoopGetCurrent()
            let bridgeBox = NotificationBridgeBox(client: self)
            let retainedCtx = Unmanaged.passRetained(bridgeBox).toOpaque()
            let opts: CFDictionary = ["NotificationOptionSearchForPairedDevices": true] as CFDictionary
            var sub: UnsafeMutableRawPointer?

            let rc = api.subscribeWithOptions(
                { infoPtr, rawCtx in
                    guard let rawCtx else { return }
                    let box = Unmanaged<NotificationBridgeBox>.fromOpaque(rawCtx).takeUnretainedValue()
                    box.client?.handleRawNotification(infoPtr: infoPtr)
                },
                0,
                0,
                retainedCtx,
                &sub,
                opts
            )

            if rc != 0 {
                startError.withLock { $0 = api.error(for: rc) }
                Unmanaged<NotificationBridgeBox>.fromOpaque(retainedCtx).release()
                startSema.signal()
                return
            }

            self.lock.withLock {
                self.listenerRunLoop = rl
                self.subscription = sub
            }
            startSema.signal()
            CFRunLoopRun()
            // Unsubscribe runs on the run loop before CFRunLoopStop; release context only after exit.
            Unmanaged<NotificationBridgeBox>.fromOpaque(retainedCtx).release()
        }
        thread.name = "com.whycloudbackup.md-listener"
        lock.withLock { self.listenerThread = thread }
        thread.start()
        startSema.wait()

        if let err = startError.withLock({ $0 }) {
            stopEvents()
            throw err
        }
    }

    public func stopEvents() {
        let (rl, sub, thread, doneSema, oldEntries) = lock.withLock {
            () -> (CFRunLoop?, UnsafeMutableRawPointer?, Thread?, DispatchSemaphore?, [StoredDeviceEntry]) in
            let rl = listenerRunLoop
            let sub = subscription
            let thread = listenerThread
            let doneSema = stoppedSema
            let entries = Array(handles.values)
            handles.removeAll()
            pointerKeys.removeAll()
            listenerRunLoop = nil
            subscription = nil
            listenerThread = nil
            stoppedSema = nil
            eventHandler = nil
            return (rl, sub, thread, doneSema, entries)
        }

        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
                if let sub, let api = MobileDeviceAPI.shared {
                    _ = api.unsubscribe(sub)
                }
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
            if let thread, Thread.current !== thread {
                _ = doneSema?.wait(timeout: .now() + 2)
            }
        } else if let sub, let api = MobileDeviceAPI.shared {
            _ = api.unsubscribe(sub)
        }

        for entry in oldEntries {
            Unmanaged<AnyObject>.fromOpaque(entry.retained).release()
        }
    }

    private func handleRawNotification(infoPtr: UnsafeRawPointer?) {
        guard let infoPtr, let api = MobileDeviceAPI.shared else { return }
        let dev = infoPtr.load(fromByteOffset: 0, as: UnsafeMutableRawPointer?.self)
        let msg = infoPtr.load(fromByteOffset: MemoryLayout<UnsafeMutableRawPointer?>.stride, as: UInt32.self)
        guard let dev else { return }
        let ptrKey = UInt(bitPattern: dev)

        if msg == 1 {
            guard let cfUdid = api.copyDeviceIdentifier(dev)?.takeRetainedValue() else { return }
            let udid = cfUdid as String
            let iface: ConnectionInterface
            switch api.getInterfaceType(dev) {
            case 1: iface = .usb
            case 2: iface = .wifi
            default: return
            }
            _ = Unmanaged<AnyObject>.fromOpaque(dev).retain()
            let key = StoredDeviceKey(udidKey: udid.lowercased(), interface: iface)
            let handler: (@Sendable (DeviceTransportEvent) -> Void)? = lock.withLock {
                if let prev = handles[key] {
                    pointerKeys.removeValue(forKey: UInt(bitPattern: prev.retained))
                    Unmanaged<AnyObject>.fromOpaque(prev.retained).release()
                }
                handles[key] = StoredDeviceEntry(udid: udid, retained: dev)
                pointerKeys[ptrKey] = key
                return eventHandler
            }
            logger?.debug("MobileDevice attached udid=\(udid) iface=\(iface.rawValue)")
            handler?(.attached(udid: udid, interface: iface))
        } else if msg == 2 {
            let (removed, handler): ((String, ConnectionInterface)?, (@Sendable (DeviceTransportEvent) -> Void)?) = lock.withLock {
                guard let key = pointerKeys.removeValue(forKey: ptrKey) else {
                    return (nil, nil)
                }
                guard let prev = handles.removeValue(forKey: key) else {
                    return (nil, eventHandler)
                }
                Unmanaged<AnyObject>.fromOpaque(prev.retained).release()
                return ((prev.udid, key.interface), eventHandler)
            }
            if let (udid, iface) = removed {
                logger?.debug("MobileDevice detached udid=\(udid) iface=\(iface.rawValue)")
                handler?(.detached(udid: udid, interface: iface))
            }
        }
    }

    private func copyRetainedHandle(udid: String) -> RetainedDevice? {
        let lower = udid.lowercased()
        return lock.withLock {
            if let entry = handles[StoredDeviceKey(udidKey: lower, interface: .usb)] {
                return RetainedDevice(entry.retained)
            }
            if let entry = handles[StoredDeviceKey(udidKey: lower, interface: .wifi)] {
                return RetainedDevice(entry.retained)
            }
            return nil
        }
    }

    private func pickSingleUsbHandle() throws -> (String, RetainedDevice)? {
        let usbEntries = lock.withLock {
            handles.compactMap { k, v in
                k.interface == .usb ? (v.udid, v.retained) : nil
            }
        }
        guard usbEntries.count <= 1 else {
            throw BackupError.unreachable(String(localized: "Multiple USB devices connected. Disconnect all but the device you want to pair.", bundle: .whyCloud))
        }
        guard let (udid, ptr) = usbEntries.first else { return nil }
        return (udid, RetainedDevice(ptr))
    }

    public func probe(udid: String, waitForAttachSecs: TimeInterval) async throws -> DeviceProbe {
        guard let api = MobileDeviceAPI.shared else {
            throw AppError.message(String(localized: "Failed to load Apple MobileDevice.framework", bundle: .whyCloud))
        }
        let deadline = Date().addingTimeInterval(max(0, waitForAttachSecs))
        var retained = copyRetainedHandle(udid: udid)
        while retained == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 250_000_000)
            retained = copyRetainedHandle(udid: udid)
        }
        guard let dev = retained else {
            throw BackupError.sleeping(String(localized: "device not currently attached", bundle: .whyCloud))
        }
        return try await runBlocking { [self] in
            try self.withDeviceSession(api: api, dev: dev.ptr) {
                DeviceProbe(
                    udid: udid,
                    deviceName: self.copyValue(api: api, dev: dev.ptr, domain: nil, key: "DeviceName") ?? udid,
                    productType: self.copyValue(api: api, dev: dev.ptr, domain: nil, key: "ProductType"),
                    passwordProtected: self.copyBool(api: api, dev: dev.ptr, domain: nil, key: "PasswordProtected") ?? false,
                    batteryPct: self.copyInt(api: api, dev: dev.ptr, domain: "com.apple.mobile.battery", key: "BatteryCurrentCapacity")
                        .map { UInt8(clamping: max(0, min(100, $0))) },
                    isCharging: self.copyBool(api: api, dev: dev.ptr, domain: "com.apple.mobile.battery", key: "BatteryIsCharging"),
                    willEncrypt: self.copyBool(api: api, dev: dev.ptr, domain: "com.apple.mobile.backup", key: "WillEncrypt") ?? false
                )
            }
        }
    }

    public func pairUsb() async throws -> PairedReply {
        guard let api = MobileDeviceAPI.shared else {
            throw AppError.message(String(localized: "Failed to load Apple MobileDevice.framework", bundle: .whyCloud))
        }
        let attachDeadline = Date().addingTimeInterval(30)
        var picked: (String, RetainedDevice)?
        while Date() < attachDeadline {
            if let found = try pickSingleUsbHandle() {
                picked = found
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let (udid, dev) = picked else {
            throw BackupError.unreachable(String(localized: "No USB-connected device found. Connect your iPhone or iPad via USB and unlock it.", bundle: .whyCloud))
        }

        return try await runBlocking { [self] in
            let pairDeadline = Date().addingTimeInterval(30)
            return try self.withDeviceSession(api: api, dev: dev.ptr, pairUntil: pairDeadline) {
                let setRc = api.setValue(
                    dev.ptr,
                    "com.apple.mobile.wireless_lockdown" as CFString,
                    "EnableWifiConnections" as CFString,
                    kCFBooleanTrue
                )
                if setRc != 0 {
                    self.logger?.warn("EnableWifiConnections set failed: \(api.error(for: setRc).localizedDescription)")
                }

                let name = self.copyValue(api: api, dev: dev.ptr, domain: nil, key: "DeviceName") ?? udid
                let productType = self.copyValue(api: api, dev: dev.ptr, domain: nil, key: "ProductType")
                let willEncrypt = self.copyBool(api: api, dev: dev.ptr, domain: "com.apple.mobile.backup", key: "WillEncrypt") ?? false
                let wifiSyncEnabled = self.copyBool(
                    api: api,
                    dev: dev.ptr,
                    domain: "com.apple.mobile.wireless_lockdown",
                    key: "EnableWifiConnections"
                ) ?? (setRc == 0)

                return PairedReply(
                    udid: udid,
                    deviceName: name,
                    productType: productType,
                    willEncrypt: willEncrypt,
                    wifiSyncEnabled: wifiSyncEnabled
                )
            }
        }
    }

    public func runBackup(udid: String) async throws {
        let lower = udid.lowercased()
        _ = lock.withLock { canceledUdids.remove(lower) }
        guard let toolPath = Self.backupToolCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw BackupError.protocolError(String(localized: "AppleMobileBackup binary not found on macOS", bundle: .whyCloud))
        }

        try await runBlocking { [self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: toolPath)
            proc.arguments = ["-b", "--target", udid]

            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe

            do {
                try proc.run()
            } catch {
                throw BackupError.protocolError(String(localized: "failed to start AppleMobileBackup: \(error.localizedDescription)", bundle: .whyCloud))
            }

            let canceledEarly = self.lock.withLock { () -> Bool in
                self.activeProcesses[lower] = proc
                return self.canceledUdids.contains(lower)
            }
            if canceledEarly {
                MobileDeviceAPI.shared?.cancelBackupRestore?(udid as CFString)
                proc.terminate()
            }

            // Drain stderr before waiting for exit to avoid deadlocking if AppleMobileBackup fills the pipe buffer.
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let errMsg = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let wasCanceled = self.lock.withLock { () -> Bool in
                if self.activeProcesses[lower] === proc {
                    self.activeProcesses.removeValue(forKey: lower)
                }
                return self.canceledUdids.remove(lower) != nil
            }
            let rc = proc.terminationStatus
            if rc == 0 && !wasCanceled {
                return
            }
            if !errMsg.isEmpty {
                self.logger?.warn("AppleMobileBackup stderr (\(udid)): \(errMsg)")
            }
            throw mapBackupToolError(
                rc: rc,
                lastNegativeErr: 0,
                hasFullDiskAccess: self.paths.hasFullDiskAccess(),
                canceled: wasCanceled
            )
        }
    }

    public func cancelBackup(udid: String) {
        let lower = udid.lowercased()
        let proc = lock.withLock { () -> Process? in
            _ = canceledUdids.insert(lower)
            return activeProcesses[lower]
        }
        MobileDeviceAPI.shared?.cancelBackupRestore?(udid as CFString)
        proc?.terminate()
    }

    public func changeEncryption(udid: String, change: EncryptionChange) async throws {
        guard let api = MobileDeviceAPI.shared else {
            throw AppError.message(String(localized: "Failed to load Apple MobileDevice.framework", bundle: .whyCloud))
        }
        guard let changePw = api.changeBackupPassword else {
            throw BackupError.protocolError(String(localized: "Backup password changes are not supported on this macOS version.", bundle: .whyCloud))
        }
        try await runBlocking {
            let (oldPw, newPw) = change.oldNewPasswords
            var outErr: Int32 = 0
            let rc = changePw(udid as CFString, oldPw as CFString, newPw as CFString, &outErr)
            if rc == 0 && outErr >= 0 {
                return
            }
            let code = outErr < 0 ? outErr : rc
            throw BackupError.deviceError(
                code: code,
                description: String(localized: "AppleMobileBackup failed to update backup encryption (code \(Int(code)))", bundle: .whyCloud)
            )
        }
    }

    private func withDeviceSession<T>(
        api: MobileDeviceAPI,
        dev: UnsafeMutableRawPointer,
        pairUntil: Date? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let rcConn = api.connect(dev)
        guard rcConn == 0 else { throw api.error(for: rcConn) }
        defer { _ = api.disconnect(dev) }

        let rcVal = api.validatePairing(dev)
        if rcVal != 0 {
            guard let pairUntil else { throw api.error(for: rcVal) }
            var lastRc = rcVal
            while Date() < pairUntil {
                let rcPair = api.pair(dev)
                if rcPair == 0 {
                    lastRc = 0
                    break
                }
                lastRc = rcPair
                let errName = api.errorString?(rcPair).map { String(cString: $0) }
                let mapped = mapAMDErrorName(errName, code: rcPair)
                if mapped != .passwordProtected && errName != "kAMDPairingDialogResponsePendingError" {
                    throw mapped
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
            if lastRc != 0 {
                throw api.error(for: lastRc)
            }
        }

        let rcSess = api.startSession(dev)
        guard rcSess == 0 else { throw api.error(for: rcSess) }
        defer { _ = api.stopSession(dev) }
        return try body()
    }

    private func copyValue(api: MobileDeviceAPI, dev: UnsafeMutableRawPointer, domain: String?, key: String) -> String? {
        api.copyValue(dev, domain as CFString?, key as CFString)?.takeRetainedValue() as? String
    }

    private func copyBool(api: MobileDeviceAPI, dev: UnsafeMutableRawPointer, domain: String?, key: String) -> Bool? {
        guard let val = api.copyValue(dev, domain as CFString?, key as CFString)?.takeRetainedValue() else { return nil }
        if let b = val as? Bool { return b }
        return (val as? NSNumber)?.boolValue
    }

    private func copyInt(api: MobileDeviceAPI, dev: UnsafeMutableRawPointer, domain: String?, key: String) -> Int? {
        (api.copyValue(dev, domain as CFString?, key as CFString)?.takeRetainedValue() as? NSNumber)?.intValue
    }

    private func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            blockingQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
