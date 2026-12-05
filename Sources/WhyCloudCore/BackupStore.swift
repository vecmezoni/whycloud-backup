import Foundation
import Observation

public struct BackupStoreOptions: Sendable {
    public var pollInterval: TimeInterval
    public var unlockDebounce: TimeInterval
    public var checkFullDiskAccess: (@Sendable () -> Bool)?
    public var now: @Sendable () -> Date

    public init(
        pollInterval: TimeInterval = 5,
        unlockDebounce: TimeInterval = SchedulerConstants.unlockDebounceSecs,
        checkFullDiskAccess: (@Sendable () -> Bool)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.pollInterval = pollInterval
        self.unlockDebounce = unlockDebounce
        self.checkFullDiskAccess = checkFullDiskAccess
        self.now = now
    }
}

private enum AlertKind: Hashable {
    case backupSucceeded
    case expiredTrust
    case encryptionRequired
    case fullDiskAccessRequired
    case backupWriteFailed
    case staleBackup
}

private struct AlertDedupeKey: Hashable {
    let kind: AlertKind
    let udidKey: String
}

private struct DeviceTransportState {
    var wifiAttached = false
    var usbAttached = false
    var lastProbeAt: Date?
    var lastUnlockedSeen = false
}

private struct BackupJob {
    let udid: String
    let isManual: Bool
    let windowKey: String?
}

@MainActor
private final class JobStepBox<T: Sendable> {
    var settled = false
    var cont: CheckedContinuation<T, Error>?
    var cleanup: (@MainActor () -> Void)?

    func complete(_ result: Result<T, Error>) {
        guard !settled else { return }
        settled = true
        cleanup?()
        cleanup = nil
        cont?.resume(with: result)
        cont = nil
    }
}

private var expiredTrustHint: String {
    String(localized: "This device no longer trusts your Mac. Connect it with a USB cable and choose Pair New Device… from the menu bar.", bundle: .whyCloud)
}

@MainActor
@Observable
public final class BackupStore {
    public let paths: AppPaths

    public private(set) var settings: BackupSettings
    public private(set) var devices: [ManagedDevice]
    public private(set) var hasFullDiskAccess: Bool
    public private(set) var pairingInFlight = false
    public private(set) var alerts: [UserAlert] = []

    public var hasActiveWork: Bool {
        pairingInFlight || devices.contains { $0.activity.isBusy }
    }

    public var activeBackupDevice: ManagedDevice? {
        devices.first { $0.activity.isActiveBackup }
    }

    @ObservationIgnored private let client: any DeviceClient
    @ObservationIgnored private let options: BackupStoreOptions
    @ObservationIgnored private let logger: AppLogger
    @ObservationIgnored private let lockGuard: FileLockGuard
    @ObservationIgnored private let encoder = StateCoding.makeEncoder()

    @ObservationIgnored private var transportStates: [String: DeviceTransportState] = [:]
    @ObservationIgnored private var backupQueue: [BackupJob] = []
    @ObservationIgnored private var activeJob: (udid: String, canceled: Bool)?
    @ObservationIgnored private var activeStepCancel: (@MainActor () -> Void)?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    @ObservationIgnored private var eventContinuation: AsyncStream<DeviceTransportEvent>.Continuation?

    @ObservationIgnored private var nextAlertId: UInt64 = 1
    @ObservationIgnored private var alertDedupe: [AlertDedupeKey: Date] = [:]
    @ObservationIgnored private var lastStaleCheckAt: Date?
    @ObservationIgnored private var stopped = false

    private init(
        paths: AppPaths,
        lockGuard: FileLockGuard,
        state: PersistedState,
        client: any DeviceClient,
        options: BackupStoreOptions,
        logger: AppLogger
    ) {
        let now = options.now()
        self.paths = paths
        self.lockGuard = lockGuard
        self.settings = state.settings
        self.devices = state.devices.map { dev in
            ManagedDevice(record: dev, activity: DeviceActivity.resting(for: dev, now: now))
        }
        self.hasFullDiskAccess = options.checkFullDiskAccess?() ?? paths.hasFullDiskAccess()
        self.client = client
        self.options = options
        self.logger = logger
        for dev in state.devices {
            self.transportStates[dev.udid.lowercased()] = DeviceTransportState()
        }
    }

    public static func start(
        paths: AppPaths = .resolve(),
        client: (any DeviceClient)? = nil,
        options: BackupStoreOptions = BackupStoreOptions()
    ) throws -> BackupStore {
        try paths.ensureDirs()
        guard let lockGuard = try FileLockGuard.tryAcquire(at: paths.appLockFile) else {
            throw AppError.alreadyRunning
        }

        let logger = AppLogger(logURL: paths.logFile)
        let effectiveClient = client ?? LiveMobileDeviceClient(paths: paths, logger: logger)

        let state: PersistedState
        if FileManager.default.fileExists(atPath: paths.stateFile.path) {
            let data = try Data(contentsOf: paths.stateFile)
            state = try StateCoding.makeDecoder().decode(PersistedState.self, from: data)
            try state.validate()
        } else {
            state = PersistedState()
        }

        let store = BackupStore(
            paths: paths,
            lockGuard: lockGuard,
            state: state,
            client: effectiveClient,
            options: options,
            logger: logger
        )

        let (stream, continuation) = AsyncStream<DeviceTransportEvent>.makeStream()
        store.eventContinuation = continuation
        do {
            try effectiveClient.startEvents { event in
                continuation.yield(event)
            }
        } catch {
            lockGuard.release()
            throw error
        }

        store.eventTask = Task { [weak store] in
            for await event in stream {
                guard let store, !Task.isCancelled else { break }
                store.handleTransportEvent(event)
            }
        }

        store.pollTask = Task { [weak store] in
            while let store, !Task.isCancelled {
                await store.tick()
                let ns = UInt64(max(0.05, store.options.pollInterval) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }

        logger.info("whyCloud Backup started (pid=\(ProcessInfo.processInfo.processIdentifier), state=\(paths.stateFile.path))")
        return store
    }

    public func shutdown() async {
        guard !stopped else { return }
        stopped = true
        pollTask?.cancel()
        pollTask = nil
        eventTask?.cancel()
        eventTask = nil
        eventContinuation?.finish()
        eventContinuation = nil

        if let active = activeJob {
            activeJob?.canceled = true
            client.cancelBackup(udid: active.udid)
            activeStepCancel?()
        }
        client.stopEvents()

        if let qTask = queueTask {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await qTask.value }
                group.addTask { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                await group.next()
                group.cancelAll()
            }
        }
        lockGuard.release()
    }

    // MARK: - User Actions

    public func consumeAlerts() -> [UserAlert] {
        guard !alerts.isEmpty else { return [] }
        let out = alerts
        alerts.removeAll()
        return out
    }

    @discardableResult
    public func refreshFullDiskAccess() -> Bool {
        let fda = options.checkFullDiskAccess?() ?? paths.hasFullDiskAccess()
        if fda != hasFullDiskAccess {
            hasFullDiskAccess = fda
        }
        return fda
    }

    public func prepareFolder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    public func backupDevice(udid: String) throws {
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        let canonical = devices[idx].udid
        try enqueueJob(udid: canonical, isManual: true, windowKey: activeWindowKey(at: options.now()))
        ensurePumpRunning()
    }

    public func backupAll() throws {
        guard !devices.isEmpty else {
            throw AppError.message(String(localized: "No paired devices configured.", bundle: .whyCloud))
        }
        let win = activeWindowKey(at: options.now())
        var enqueued = 0
        for dev in devices {
            if (try? enqueueJob(udid: dev.udid, isManual: true, windowKey: win)) != nil {
                enqueued += 1
            }
        }
        if enqueued == 0 {
            throw AppError.message(String(localized: "Backups are already in progress for all devices.", bundle: .whyCloud))
        }
        ensurePumpRunning()
    }

    public func cancelDevice(udid: String) {
        let lower = udid.lowercased()
        if let qIdx = backupQueue.firstIndex(where: { $0.udid.lowercased() == lower }) {
            backupQueue.remove(at: qIdx)
            if let idx = deviceIndex(for: udid) {
                devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
            }
        }
        if let active = activeJob, active.udid.lowercased() == lower {
            activeJob?.canceled = true
            client.cancelBackup(udid: active.udid)
            activeStepCancel?()
            if let idx = deviceIndex(for: active.udid), devices[idx].activity.canCancel {
                devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
            }
        }
    }

    public func snoozeDevice(udid: String, hours: UInt32) throws {
        guard hours > 0 else { throw AppError.message(String(localized: "Snooze duration must be positive", bundle: .whyCloud)) }
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        let until = options.now().addingTimeInterval(TimeInterval(hours) * 3600)
        devices[idx].record.snoozedUntil = until
        try persist()
        if !devices[idx].activity.isBusy {
            devices[idx].activity = .snoozed(until)
        }
    }

    public func resumeDevice(udid: String) throws {
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        devices[idx].record.snoozedUntil = nil
        try persist()
        if !devices[idx].activity.isBusy {
            devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
        }
        Task { [weak self] in await self?.evaluateEligibleDevices() }
    }

    public func removeDevice(udid: String) throws {
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        if devices[idx].activity.isBusy {
            throw AppError.message(String(localized: "Cannot remove a device while a backup or encryption update is running.", bundle: .whyCloud))
        }
        let lower = udid.lowercased()
        backupQueue.removeAll { $0.udid.lowercased() == lower }
        devices.remove(at: idx)
        transportStates.removeValue(forKey: lower)
        try persist()
    }

    public func updateSettings(_ updated: BackupSettings) throws {
        try updated.validate()
        settings = updated
        try persist()
        Task { [weak self] in await self?.tick() }
    }

    public func pairUsb() async throws -> PairedReply {
        guard !pairingInFlight else {
            throw AppError.message(String(localized: "USB pairing is already in progress.", bundle: .whyCloud))
        }
        pairingInFlight = true
        defer { pairingInFlight = false }

        let reply = try await client.pairUsb()
        let now = options.now()
        let key = reply.udid.lowercased()

        if let idx = deviceIndex(for: reply.udid) {
            devices[idx].record.udid = reply.udid
            devices[idx].record.name = reply.deviceName
            devices[idx].record.productType = reply.productType
            devices[idx].record.encrypted = reply.willEncrypt
            devices[idx].record.clearError()
            if !devices[idx].activity.isBusy {
                devices[idx].activity = .idle
            }
        } else {
            let rec = DeviceRecord(
                udid: reply.udid,
                name: reply.deviceName,
                productType: reply.productType,
                encrypted: reply.willEncrypt,
                addedAt: now
            )
            devices.append(ManagedDevice(record: rec, activity: .idle))
        }
        var ts = transportStates[key] ?? DeviceTransportState()
        ts.usbAttached = true
        transportStates[key] = ts

        try persist()
        return reply
    }

    public func changeEncryption(udid: String, change: EncryptionChange) async throws {
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        guard !devices[idx].activity.isBusy else {
            throw AppError.message(String(localized: "Device is busy with another operation.", bundle: .whyCloud))
        }
        let targetUdid = devices[idx].udid
        devices[idx].activity = .changingEncryption
        defer {
            if let curIdx = deviceIndex(for: targetUdid), devices[curIdx].activity == .changingEncryption {
                devices[curIdx].activity = DeviceActivity.resting(for: devices[curIdx].record, now: options.now())
            }
        }

        try await client.changeEncryption(udid: targetUdid, change: change)
        if let curIdx = deviceIndex(for: targetUdid) {
            devices[curIdx].record.encrypted = change.resultsInEncrypted
            if change.resultsInEncrypted && devices[curIdx].record.lastErrorCode == BackupError.encryptionRequired.code {
                devices[curIdx].record.clearError()
            }
            try persist()
        }
    }

    // MARK: - Transport & Scheduling

    private func handleTransportEvent(_ event: DeviceTransportEvent) {
        guard !stopped else { return }
        switch event {
        case let .attached(udid, iface):
            guard let idx = deviceIndex(for: udid) else { return }
            let key = udid.lowercased()
            if devices[idx].udid != udid {
                devices[idx].record.udid = udid
                persistBestEffort(context: "udid_case")
            }
            var ts = transportStates[key] ?? DeviceTransportState()
            if iface == .wifi {
                ts.wifiAttached = true
                ts.lastProbeAt = nil
                if case .sleeping = devices[idx].activity {
                    devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
                }
            } else {
                ts.usbAttached = true
            }
            transportStates[key] = ts
            if iface == .wifi {
                Task { [weak self] in await self?.evaluateEligibleDevices() }
            }
        case let .detached(udid, iface):
            guard let idx = deviceIndex(for: udid) else { return }
            let key = udid.lowercased()
            var ts = transportStates[key] ?? DeviceTransportState()
            if iface == .wifi {
                ts.wifiAttached = false
                ts.lastUnlockedSeen = false
                if case .debouncingUnlock = devices[idx].activity {
                    devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
                }
            } else {
                ts.usbAttached = false
            }
            transportStates[key] = ts
        }
    }

    private func tick() async {
        guard !stopped else { return }
        refreshFullDiskAccess()
        checkStaleBackups()
        await evaluateEligibleDevices()
    }

    private func evaluateEligibleDevices() async {
        guard !stopped else { return }
        let now = options.now()
        var probeTargets: [(udid: String, windowKey: String)] = []
        var persistedSnoozeClear = false

        for idx in devices.indices {
            if let until = devices[idx].record.snoozedUntil, until <= now {
                devices[idx].record.snoozedUntil = nil
                persistedSnoozeClear = true
            }
            guard !devices[idx].activity.isBusy else { continue }

            let udid = devices[idx].udid
            let key = udid.lowercased()
            let ts = transportStates[key] ?? DeviceTransportState()

            guard let elig = try? evaluateEligibility(now: now, settings: settings, device: devices[idx].record) else {
                continue
            }
            guard case let .eligible(windowKey) = elig else {
                if case let .snoozed(until) = elig {
                    devices[idx].activity = .snoozed(until)
                } else if devices[idx].activity.isSnoozed || isDebouncing(devices[idx].activity) {
                    devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: now)
                }
                continue
            }

            if case let .sleeping(retryAfter, _) = devices[idx].activity, now < retryAfter {
                continue
            }
            if case let .debouncingUnlock(until) = devices[idx].activity {
                if now < until { continue }
                _ = try? enqueueJob(udid: udid, isManual: false, windowKey: windowKey)
                continue
            }

            guard ts.wifiAttached else { continue }
            if let lastProbe = ts.lastProbeAt, now.timeIntervalSince(lastProbe) < SchedulerConstants.idlePollSecs {
                continue
            }

            var updatedTs = ts
            updatedTs.lastProbeAt = now
            transportStates[key] = updatedTs
            devices[idx].activity = .probing(canCancel: false)
            probeTargets.append((udid, windowKey))
        }

        if persistedSnoozeClear {
            persistBestEffort(context: "snooze_clear")
        }

        if !probeTargets.isEmpty {
            let client = self.client
            let results = await withTaskGroup(of: (String, String, Result<DeviceProbe, Error>).self) { group in
                for (udid, windowKey) in probeTargets {
                    group.addTask {
                        do {
                            let probe = try await client.probe(udid: udid, waitForAttachSecs: 0)
                            return (udid, windowKey, .success(probe))
                        } catch {
                            return (udid, windowKey, .failure(error))
                        }
                    }
                }
                var out: [(String, String, Result<DeviceProbe, Error>)] = []
                for await item in group { out.append(item) }
                return out
            }

            let evalNow = options.now()
            for (udid, windowKey, res) in results {
                guard !stopped,
                      let idx = deviceIndex(for: udid),
                      devices[idx].activity == .probing(canCancel: false),
                      activeJob?.udid.lowercased() != udid.lowercased()
                else { continue }

                guard handleProbeOutcome(
                    idx: idx,
                    udid: udid,
                    windowKey: windowKey,
                    isManual: false,
                    now: evalNow,
                    result: res
                ) else { continue }

                let key = udid.lowercased()
                var ts = transportStates[key] ?? DeviceTransportState()
                if !ts.lastUnlockedSeen && options.unlockDebounce > 0 {
                    ts.lastUnlockedSeen = true
                    transportStates[key] = ts
                    devices[idx].activity = .debouncingUnlock(until: evalNow.addingTimeInterval(options.unlockDebounce))
                    continue
                }
                _ = try? enqueueJob(udid: udid, isManual: false, windowKey: windowKey)
            }
        }

        ensurePumpRunning()
    }

    private func enqueueJob(udid: String, isManual: Bool, windowKey: String?) throws {
        guard let idx = deviceIndex(for: udid) else {
            throw AppError.message(String(localized: "Unknown device \(udid)", bundle: .whyCloud))
        }
        let lower = udid.lowercased()
        if activeJob?.udid.lowercased() == lower
            || devices[idx].activity == .changingEncryption
            || backupQueue.contains(where: { $0.udid.lowercased() == lower })
        {
            throw BackupError.alreadyInProgress(udid)
        }
        backupQueue.append(BackupJob(udid: devices[idx].udid, isManual: isManual, windowKey: windowKey))
        devices[idx].activity = .queued(isManual: isManual)
    }

    private func ensurePumpRunning() {
        guard !stopped, queueTask == nil, !backupQueue.isEmpty else { return }
        queueTask = Task { [weak self] in
            defer { self?.queueTask = nil }
            while let self, !self.stopped, !self.backupQueue.isEmpty {
                let job = self.backupQueue.removeFirst()
                await self.runBackupJob(job)
            }
        }
    }

    private func runBackupJob(_ job: BackupJob) async {
        guard let startIdx = deviceIndex(for: job.udid) else { return }
        let udid = devices[startIdx].udid
        let lower = udid.lowercased()

        activeJob = (udid: udid, canceled: false)
        devices[startIdx].activity = .probing(canCancel: true)

        defer {
            let wasBusy = deviceIndex(for: udid).map { devices[$0].activity.isBusy } ?? false
            if wasBusy, let idx = deviceIndex(for: udid) {
                devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: options.now())
            }
            activeJob = nil
            activeStepCancel = nil
        }

        if !refreshFullDiskAccess() {
            failDevice(idx: startIdx, windowKey: job.isManual ? nil : job.windowKey, error: .fullDiskAccessRequired, deviceName: devices[startIdx].name)
            return
        }

        let ts = transportStates[lower] ?? DeviceTransportState()
        let waitSecs: TimeInterval = (job.isManual && !ts.usbAttached && !ts.wifiAttached) ? 5 : 0
        let probeResult: Result<DeviceProbe, Error>
        do {
            let probe = try await runJobStep { [client] in
                try await client.probe(udid: udid, waitForAttachSecs: waitSecs)
            }
            if activeJob?.canceled == true {
                logger.info("Backup canceled during probe for \(udid)")
                return
            }
            probeResult = .success(probe)
        } catch {
            if activeJob?.canceled == true || error is CancellationError {
                logger.info("Backup canceled during probe for \(udid)")
                return
            }
            probeResult = .failure(error)
        }

        guard let probeIdx = deviceIndex(for: udid),
              handleProbeOutcome(
                  idx: probeIdx,
                  udid: udid,
                  windowKey: job.windowKey,
                  isManual: job.isManual,
                  now: options.now(),
                  result: probeResult
              )
        else { return }

        if activeJob?.canceled == true { return }
        guard let activeIdx = deviceIndex(for: udid) else { return }
        devices[activeIdx].activity = .backingUp

        logger.info("Starting AppleMobileBackup for \(udid)")
        do {
            try await runJobStep { [client] in
                try await client.runBackup(udid: udid)
            }
            guard activeJob?.canceled != true, let doneIdx = deviceIndex(for: udid) else { return }
            let now = options.now()
            devices[doneIdx].record.recordSuccess(
                windowKey: job.windowKey,
                isEncrypted: devices[doneIdx].encrypted,
                now: now
            )
            devices[doneIdx].activity = .idle
            persistBestEffort(context: "backup_success")
            logger.info("Backup succeeded for \(udid)")
            raiseAlert(
                kind: .backupSucceeded,
                udid: udid,
                title: String(localized: "Backup Finished", bundle: .whyCloud),
                body: String(localized: "\(devices[doneIdx].name) backed up cleanly.", bundle: .whyCloud)
            )
        } catch {
            let backupErr = (error as? BackupError) ?? .protocolError(error.localizedDescription)
            if activeJob?.canceled == true || backupErr == .canceled || error is CancellationError {
                logger.info("Backup canceled for \(udid)")
                return
            }
            logger.warn("Backup failed for \(udid): \(backupErr.localizedDescription)")
            if let failIdx = deviceIndex(for: udid) {
                failDevice(idx: failIdx, windowKey: job.isManual ? nil : job.windowKey, error: backupErr, deviceName: devices[failIdx].name)
            }
        }
    }

    private func runJobStep<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let box = JobStepBox<T>()
        return try await withCheckedThrowingContinuation { cont in
            box.cont = cont
            let task = Task {
                do {
                    let value = try await work()
                    await MainActor.run { box.complete(.success(value)) }
                } catch {
                    await MainActor.run { box.complete(.failure(error)) }
                }
            }
            box.cleanup = { @MainActor [weak self] in
                self?.activeStepCancel = nil
            }
            activeStepCancel = { @MainActor [weak box] in
                task.cancel()
                box?.complete(.failure(CancellationError()))
            }
            if activeJob?.canceled == true || Task.isCancelled {
                task.cancel()
                box.complete(.failure(CancellationError()))
            }
        }
    }

    // MARK: - Helpers

    private func handleProbeOutcome(
        idx: Int,
        udid: String,
        windowKey: String?,
        isManual: Bool,
        now: Date,
        result: Result<DeviceProbe, Error>
    ) -> Bool {
        let lower = udid.lowercased()
        switch result {
        case let .success(probe):
            applyProbeSuccess(idx: idx, probe: probe)
            if !probe.willEncrypt {
                logger.warn("Backup blocked for \(udid): encryption required")
                failDevice(idx: idx, windowKey: isManual ? nil : windowKey, error: .encryptionRequired, deviceName: probe.deviceName)
                return false
            }
            if probe.passwordProtected {
                if isManual {
                    failDevice(idx: idx, windowKey: nil, error: .passwordProtected, deviceName: probe.deviceName)
                } else {
                    transportStates[lower]?.lastUnlockedSeen = false
                    devices[idx].activity = .sleeping(
                        retryAfter: now.addingTimeInterval(SchedulerConstants.idlePollSecs),
                        locked: true
                    )
                }
                return false
            }
            return true
        case let .failure(err):
            let backupErr = (err as? BackupError) ?? .protocolError(err.localizedDescription)
            if !isManual, backupErr == .passwordProtected || isDeferredTransportError(backupErr) {
                logger.info("Probe deferred for \(udid): \(backupErr.localizedDescription)")
                transportStates[lower]?.lastUnlockedSeen = false
                devices[idx].activity = .sleeping(
                    retryAfter: now.addingTimeInterval(SchedulerConstants.sleepBackoffSecs),
                    locked: backupErr == .passwordProtected
                )
            } else {
                logger.warn("Probe failed for \(udid): \(backupErr.localizedDescription)")
                failDevice(idx: idx, windowKey: isManual ? nil : windowKey, error: backupErr, deviceName: devices[idx].name)
            }
            return false
        }
    }

    private func applyProbeSuccess(idx: Int, probe: DeviceProbe) {
        let resolvedType = probe.productType ?? devices[idx].record.productType
        let changed = devices[idx].record.name != probe.deviceName
            || devices[idx].record.productType != resolvedType
            || devices[idx].record.encrypted != probe.willEncrypt

        devices[idx].record.name = probe.deviceName
        devices[idx].record.productType = resolvedType
        devices[idx].record.encrypted = probe.willEncrypt
        devices[idx].batteryPct = probe.batteryPct
        devices[idx].isCharging = probe.isCharging
        if changed {
            persistBestEffort(context: "probe_metadata")
        }
    }

    private func failDevice(idx: Int, windowKey: String?, error: BackupError, deviceName: String) {
        let now = options.now()
        devices[idx].record.recordFailure(windowKey: windowKey, error: error, now: now)
        devices[idx].activity = DeviceActivity.resting(for: devices[idx].record, now: now)
        persistBestEffort(context: "backup_failure")

        if let (kind, title, body) = alertSpec(for: error, deviceName: deviceName) {
            raiseAlert(kind: kind, udid: devices[idx].udid, title: title, body: body)
        }
    }

    private func alertSpec(for error: BackupError, deviceName: String) -> (AlertKind, String, String)? {
        switch error {
        case .fullDiskAccessRequired:
            return (
                .fullDiskAccessRequired,
                String(localized: "Full Disk Access Required", bundle: .whyCloud),
                String(localized: "Allow whyCloud Backup in System Settings ▸ Privacy & Security ▸ Full Disk Access so AppleMobileBackup can write to MobileSync/Backup.", bundle: .whyCloud)
            )
        case .invalidHostId:
            return (
                .expiredTrust,
                String(localized: "Device Trust Expired", bundle: .whyCloud),
                expiredTrustHint
            )
        case .encryptionRequired:
            return (
                .encryptionRequired,
                String(localized: "Encryption Required for \(deviceName)", bundle: .whyCloud),
                String(localized: "Turn on encrypted backups for \(deviceName) before backing up.", bundle: .whyCloud)
            )
        case .deviceError:
            return (
                .backupWriteFailed,
                String(localized: "Backup Failed", bundle: .whyCloud),
                error.localizedDescription
            )
        default:
            return nil
        }
    }

    private func checkStaleBackups() {
        let now = options.now()
        if let prev = lastStaleCheckAt, now.timeIntervalSince(prev) < 15 * 60 {
            return
        }
        lastStaleCheckAt = now
        let staleDays = max(SchedulerConstants.staleAfterDays, settings.intervalDays + 2)
        let cutoff = TimeInterval(staleDays * 86400)
        for dev in devices {
            let ref = dev.lastSuccessAt ?? dev.record.addedAt
            if now.timeIntervalSince(ref) >= cutoff {
                raiseAlert(
                    kind: .staleBackup,
                    udid: dev.udid,
                    title: String(localized: "Backup Overdue", bundle: .whyCloud),
                    body: String(localized: "\(dev.name) hasn’t backed up in over \(staleDays) days.", bundle: .whyCloud, comment: "%1$@ is device name, %2$lld is number of days")
                )
            }
        }
    }

    private func raiseAlert(kind: AlertKind, udid: String, title: String, body: String) {
        let now = options.now()
        let key = AlertDedupeKey(kind: kind, udidKey: udid.lowercased())
        if let last = alertDedupe[key], now.timeIntervalSince(last) < 12 * 3600 {
            return
        }
        alertDedupe[key] = now
        let id = nextAlertId
        nextAlertId &+= 1
        alerts.append(UserAlert(id: id, title: title, body: body))
    }

    private func activeWindowKey(at now: Date) -> String? {
        guard let eval = try? ScheduleWindow.evaluate(settings: settings, at: now) else {
            return nil
        }
        return eval.active ? eval.windowKey : nil
    }

    private func deviceIndex(for udid: String) -> Int? {
        devices.firstIndex { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }
    }

    private func isDebouncing(_ activity: DeviceActivity) -> Bool {
        if case .debouncingUnlock = activity { return true }
        return false
    }

    private func isDeferredTransportError(_ error: BackupError) -> Bool {
        switch error {
        case .sleeping, .unreachable: return true
        default: return false
        }
    }

    private func persistBestEffort(context: String) {
        do {
            try persist()
        } catch {
            logger.warn("Failed to persist state (\(context)): \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        let state = PersistedState(settings: settings, devices: devices.map(\.record))
        let data = try encoder.encode(state)
        try atomicWriteFile(to: paths.stateFile, data: data)
    }
}
