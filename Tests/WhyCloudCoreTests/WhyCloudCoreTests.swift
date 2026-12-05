import Foundation
import os
import XCTest
@testable import WhyCloudCore

final class WhyCloudCoreTests: XCTestCase {
    private func makePaths(tmp: URL, hasBackupRootAccess: Bool = true) -> AppPaths {
        let dataDir = tmp.appendingPathComponent("data", isDirectory: true)
        let logsDir = tmp.appendingPathComponent("logs", isDirectory: true)
        let backupRoot = hasBackupRootAccess
            ? tmp.appendingPathComponent("MobileSync/Backup", isDirectory: true)
            : URL(fileURLWithPath: "/__missing_root_denied_for_test__", isDirectory: true)
        if hasBackupRootAccess {
            try? FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        }
        return AppPaths(
            dataDir: dataDir,
            stateFile: dataDir.appendingPathComponent("state.json"),
            logsDir: logsDir,
            appLockFile: dataDir.appendingPathComponent("app.lock"),
            backupRoot: backupRoot
        )
    }

    func testLegacyStateJsonAndArbitraryFractionalSecondsDecode() throws {
        let legacyJSON = """
        {
          "settings": {
            "backup_root": "/Users/test/Backups/whyCloud",
            "require_encryption": true,
            "window_start": "18:00",
            "window_end": "00:00",
            "snapshots_enabled": true
          },
          "devices": [
            {
              "udid": "00008150-000601091186401C",
              "name": "iphone",
              "product_type": "iPhone17,1",
              "encrypted": true,
              "added_at": "2026-11-21T20:00:00.123456Z",
              "last_seen_at": "2026-11-24T19:29:41Z",
              "window_key": "2026-11-24",
              "completed_in_window": false,
              "retries_in_window": 0
            }
          ]
        }
        """
        let state = try StateCoding.makeDecoder().decode(PersistedState.self, from: Data(legacyJSON.utf8))
        try state.validate()
        XCTAssertEqual(state.settings.intervalDays, 1)
        XCTAssertEqual(state.settings.ranges.count, 1)
        XCTAssertEqual(state.settings.ranges.first?.weekday, .everyDay)
        XCTAssertEqual(state.settings.ranges.first?.start, "18:00")
        XCTAssertEqual(state.settings.ranges.first?.end, "00:00")
        XCTAssertEqual(state.devices.count, 1)
        XCTAssertEqual(state.devices[0].udid, "00008150-000601091186401C")
        XCTAssertEqual(state.devices[0].encrypted, true)

        let encoded = String(data: try StateCoding.makeEncoder().encode(state), encoding: .utf8) ?? ""
        for key in ["\"interval_days\"", "\"ranges\"", "\"product_type\"", "\"added_at\"", "\"window_key\"", "\"completed_in_window\"", "\"retries_in_window\""] {
            XCTAssertTrue(encoded.contains(key), "Expected snake_case JSON key \(key) in \(encoded)")
        }

        let emptyRanges = PersistedState(settings: BackupSettings(intervalDays: 3, ranges: []))
        let roundTripped = try StateCoding.makeDecoder().decode(
            PersistedState.self,
            from: StateCoding.makeEncoder().encode(emptyRanges)
        )
        XCTAssertEqual(roundTripped.settings.intervalDays, 3)
        XCTAssertTrue(roundTripped.settings.ranges.isEmpty)

        for ts in [
            "2026-11-24T19:29:41Z",
            "2026-11-24T19:29:41.5Z",
            "2026-11-24T19:29:41.12Z",
            "2026-11-24T19:29:41.123Z",
            "2026-11-24T19:29:41.123456Z",
            "2026-11-24T19:29:41.123456789+02:00",
        ] {
            XCTAssertNotNil(StateCoding.parseRFC3339(ts), "Expected valid RFC3339 date: \(ts)")
        }
        XCTAssertNotNil(StateCoding.parseRFC3339(StateCoding.formatRFC3339(Date())))
        XCTAssertNil(StateCoding.parseRFC3339("not-a-date"))
    }

    func testScheduleWindowAndEligibilityMidnightRolloverAndBackoff() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let win = try ScheduleWindow.parse(start: "20:00", end: "04:00")

        let evening = cal.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 21, minute: 0))!
        XCTAssertEqual(win.evaluate(at: evening, calendar: cal), WindowEvaluation(active: true, windowKey: "2026-11-24"))

        let afterMidnight = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 2, minute: 30))!
        XCTAssertEqual(win.evaluate(at: afterMidnight, calendar: cal), WindowEvaluation(active: true, windowKey: "2026-11-24"))

        let daytime = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 12, minute: 0))!
        XCTAssertEqual(win.evaluate(at: daytime, calendar: cal), WindowEvaluation(active: false, windowKey: "2026-11-25"))

        XCTAssertEqual(retryBackoffDuration(failedAttempts: 0, maxRetries: 3), 0)
        XCTAssertEqual(retryBackoffDuration(failedAttempts: 1, maxRetries: 3), 15 * 60)
        XCTAssertEqual(retryBackoffDuration(failedAttempts: 2, maxRetries: 3), 45 * 60)
        XCTAssertNil(retryBackoffDuration(failedAttempts: 3, maxRetries: 3))
    }

    func testIntervalDaysWeekdayRangesOvernightAndEmptyAnyTime() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!

        // 1. Empty ranges ("Any Time") with intervalDays = 3.
        let anyTimeSettings = BackupSettings(intervalDays: 3, ranges: [])
        let monNoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 12, minute: 0))!
        var dev = DeviceRecord(udid: "DEV-SCHED", name: "iPhone", encrypted: true, addedAt: monNoon)
        XCTAssertEqual(
            try evaluateEligibility(now: monNoon, settings: anyTimeSettings, device: dev, calendar: cal),
            .eligible(windowKey: "2026-12-07")
        )
        dev.recordSuccess(windowKey: "2026-12-07", isEncrypted: true, now: monNoon)
        let wedNoon = monNoon.addingTimeInterval(2 * 86400)
        if case .intervalNotDue = try evaluateEligibility(now: wedNoon, settings: anyTimeSettings, device: dev, calendar: cal) {
        } else {
            XCTFail("Expected .intervalNotDue before 3 full days elapse")
        }
        let thuNoon = monNoon.addingTimeInterval(3 * 86400)
        XCTAssertEqual(
            try evaluateEligibility(now: thuNoon, settings: anyTimeSettings, device: dev, calendar: cal),
            .eligible(windowKey: "2026-12-10")
        )

        // 2. Specific weekday overnight range (Friday 22:00 - Saturday 06:00).
        let fridayOvernight = BackupSettings(
            intervalDays: 1,
            ranges: [ScheduleRange(weekday: .friday, start: "22:00", end: "06:00")]
        )
        let friEarly = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 2, minute: 0))! // Fri 02:00
        let friNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 23, minute: 0))! // Fri 23:00
        let satEarly = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 3, minute: 0))! // Sat 03:00
        let satMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 7, minute: 0))! // Sat 07:00
        let freshDev = DeviceRecord(udid: "DEV-FRI", name: "iPhone", encrypted: true, addedAt: friEarly)
        XCTAssertEqual(try evaluateEligibility(now: friEarly, settings: fridayOvernight, device: freshDev, calendar: cal), .outsideWindow)
        XCTAssertEqual(try evaluateEligibility(now: friNight, settings: fridayOvernight, device: freshDev, calendar: cal), .eligible(windowKey: "2026-12-04"))
        XCTAssertEqual(try evaluateEligibility(now: satEarly, settings: fridayOvernight, device: freshDev, calendar: cal), .eligible(windowKey: "2026-12-04"))
        XCTAssertEqual(try evaluateEligibility(now: satMorning, settings: fridayOvernight, device: freshDev, calendar: cal), .outsideWindow)

        // 3. Multi-day interval anchored to overnight occurrence start day.
        let nightly3d = BackupSettings(
            intervalDays: 3,
            ranges: [ScheduleRange(weekday: .everyDay, start: "20:00", end: "04:00")]
        )
        var overnightDev = DeviceRecord(udid: "DEV-3D", name: "iPhone", encrypted: true, addedAt: friEarly)
        // Finished Sunday 01:30 AM inside Saturday's 2026-12-05 window.
        let sun130am = cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 1, minute: 30))!
        overnightDev.recordSuccess(windowKey: "2026-12-05", isEncrypted: true, now: sun130am)
        let sunNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 21, minute: 0))!
        let monNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 21, minute: 0))!
        let tueNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 21, minute: 0))!
        if case .intervalNotDue = try evaluateEligibility(now: sunNight, settings: nightly3d, device: overnightDev, calendar: cal) {
        } else { XCTFail("Expected .intervalNotDue 1 day later") }
        if case .intervalNotDue = try evaluateEligibility(now: monNight, settings: nightly3d, device: overnightDev, calendar: cal) {
        } else { XCTFail("Expected .intervalNotDue 2 days later") }
        XCTAssertEqual(
            try evaluateEligibility(now: tueNight, settings: nightly3d, device: overnightDev, calendar: cal),
            .eligible(windowKey: "2026-12-08")
        )
    }

    func testCheckDirectoryAccessDetectsDeniedAndWritableRoots() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        XCTAssertTrue(AppPaths.checkDirectoryAccess(tmp.appendingPathComponent("MobileSync/Backup", isDirectory: true)))
        XCTAssertFalse(AppPaths.checkDirectoryAccess(URL(fileURLWithPath: "/__missing_root_denied_for_test__", isDirectory: true)))
    }

    @MainActor
    func testManualBackupFailureDoesNotConsumeWindowRetriesAndManualSuccessCompletesWindow() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let now = Date()
        var dev = DeviceRecord(udid: "DEV-1", name: "iPhone", encrypted: true, addedAt: now)
        dev.windowKey = "2026-11-24"
        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [dev]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        client.probeResult = .success(DeviceProbe(udid: "DEV-1", deviceName: "iPhone", passwordProtected: false, batteryPct: 80, isCharging: true, willEncrypt: true))
        client.backupError = .sleeping("disconnected")

        let store = try BackupStore.start(paths: paths, client: client, options: BackupStoreOptions(pollInterval: 60))
        client.emit(.attached(udid: "DEV-1", interface: .wifi))
        for _ in 0..<3 {
            try store.backupDevice(udid: "DEV-1")
            try await waitUntil { client.currentBackupCalls() >= 1 && !(store.devices.first?.activity.isBusy ?? false) }
        }
        let midState = try StateCoding.makeDecoder().decode(PersistedState.self, from: Data(contentsOf: paths.stateFile))
        XCTAssertEqual(midState.devices[0].retriesInWindow, 0)

        client.backupError = nil
        try store.backupDevice(udid: "DEV-1")
        try await waitUntil { store.devices.first?.lastSuccessAt != nil }
        let endState = try StateCoding.makeDecoder().decode(PersistedState.self, from: Data(contentsOf: paths.stateFile))
        XCTAssertTrue(endState.devices[0].completedInWindow)
        await store.shutdown()
    }

    @MainActor
    func testEncryptionRequiredBlocksBothWifiAndUsbBackups() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let dev = DeviceRecord(udid: "DEV-ENC", name: "iPhone", encrypted: true, addedAt: Date())
        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [dev]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        client.probeResult = .success(DeviceProbe(udid: "DEV-ENC", deviceName: "iPhone", passwordProtected: false, batteryPct: 90, isCharging: false, willEncrypt: false))
        let store = try BackupStore.start(paths: paths, client: client, options: BackupStoreOptions(pollInterval: 60))
        client.emit(.attached(udid: "DEV-ENC", interface: .usb))
        try await Task.sleep(nanoseconds: 50_000_000)

        try store.backupDevice(udid: "DEV-ENC")
        try await waitUntil { !store.alerts.isEmpty }
        XCTAssertEqual(client.currentBackupCalls(), 0)
        XCTAssertTrue(store.devices.first?.activity.isError ?? false)
        await store.shutdown()
    }

    @MainActor
    func testPairUsbAndChangeEncryptionUpdateState() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let client = MockDeviceClient()
        client.pairResult = .success(PairedReply(udid: "DEV-USB", deviceName: "iPad Pro", productType: "iPad14,5", willEncrypt: false, wifiSyncEnabled: true))
        let store = try BackupStore.start(paths: paths, client: client, options: BackupStoreOptions(pollInterval: 60))

        let reply = try await store.pairUsb()
        XCTAssertEqual(reply.udid, "DEV-USB")
        XCTAssertTrue(store.devices[0].isIpad)
        XCTAssertEqual(store.devices[0].encrypted, false)

        try await store.changeEncryption(udid: "DEV-USB", change: .enable(new: "secret"))
        XCTAssertEqual(store.devices[0].encrypted, true)
        await store.shutdown()
    }

    func testErrorMappers() {
        XCTAssertEqual(mapAMDErrorName("kAMDInvalidHostIDError", code: -1), .invalidHostId)
        XCTAssertEqual(mapAMDErrorName("kAMDEscrowLockedError", code: -1), .escrowLocked)
        XCTAssertEqual(mapAMDErrorName("kAMDMuxConnectError", code: -1), .sleeping("kAMDMuxConnectError"))
        XCTAssertEqual(
            mapBackupToolError(rc: 3, lastNegativeErr: -41, hasFullDiskAccess: false, canceled: false),
            .fullDiskAccessRequired
        )
        XCTAssertEqual(
            mapBackupToolError(rc: 3, lastNegativeErr: -41, hasFullDiskAccess: true, canceled: true),
            .canceled
        )
    }

    @MainActor
    func testFullDiskAccessDeniedBlocksBackupAndAlerts() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [DeviceRecord(udid: "DEV-FDA", name: "iPhone", encrypted: true, addedAt: Date())]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        let opts = BackupStoreOptions(pollInterval: 60, unlockDebounce: 0, checkFullDiskAccess: { false })
        let store = try BackupStore.start(paths: paths, client: client, options: opts)
        XCTAssertFalse(store.hasFullDiskAccess)
        try store.backupDevice(udid: "DEV-FDA")
        try await waitUntil { !store.alerts.isEmpty }
        XCTAssertEqual(client.currentBackupCalls(), 0)
        XCTAssertTrue(store.devices.first?.activity.isError ?? false)
        XCTAssertEqual(store.alerts.first?.title, String(localized: "Full Disk Access Required", bundle: .whyCloud))
        XCTAssertEqual(store.consumeAlerts().count, 1)
        XCTAssertTrue(store.alerts.isEmpty)
        await store.shutdown()
    }

    @MainActor
    func testScheduledWifiDebouncePasscodeLockAndCaseInsensitiveUdid() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [DeviceRecord(udid: "dev-auto", name: "iPhone", encrypted: true, addedAt: Date())]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        client.probeResult = .success(DeviceProbe(udid: "DEV-AUTO", deviceName: "My iPhone", passwordProtected: true, batteryPct: 75, isCharging: false, willEncrypt: true))
        let opts = BackupStoreOptions(pollInterval: 0.05, unlockDebounce: 0.15, checkFullDiskAccess: { true })
        let store = try BackupStore.start(paths: paths, client: client, options: opts)

        try store.snoozeDevice(udid: "DEV-AUTO", hours: 2)
        XCTAssertTrue(store.devices.first?.activity.isSnoozed ?? false)
        client.emit(.attached(udid: "DEV-AUTO", interface: .wifi))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(client.currentBackupCalls(), 0)

        try store.resumeDevice(udid: "dev-auto")
        try await waitUntil {
            if case .sleeping(_, locked: true) = store.devices.first?.activity { return true }
            return false
        }
        XCTAssertEqual(client.currentBackupCalls(), 0)

        // Unlock device -> enters unlockDebounce before backing up without triple-probing.
        client.probeResult = .success(DeviceProbe(udid: "DEV-AUTO", deviceName: "My iPhone", passwordProtected: false, batteryPct: 75, isCharging: true, willEncrypt: true))
        client.emit(.attached(udid: "DEV-AUTO", interface: .wifi))
        try await waitUntil { store.devices.first?.lastSuccessAt != nil }
        XCTAssertEqual(store.devices.first?.name, "My iPhone")
        XCTAssertEqual(store.devices.first?.batteryPct, 75)
        XCTAssertEqual(client.currentProbeCalls(), 3)

        try store.removeDevice(udid: "DEV-AUTO")
        XCTAssertTrue(store.devices.isEmpty)
        await store.shutdown()
    }

    @MainActor
    func testCancelDuringProbeDoesNotRecordErrorAndQueueLockGuardWorks() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let g1 = try FileLockGuard.tryAcquire(at: paths.appLockFile)
        XCTAssertNotNil(g1)
        XCTAssertNil(try FileLockGuard.tryAcquire(at: paths.appLockFile))
        g1?.release()

        let d1 = DeviceRecord(udid: "DEV-A", name: "iPhone A", encrypted: true, addedAt: Date())
        let d2 = DeviceRecord(udid: "DEV-B", name: "iPhone B", encrypted: true, addedAt: Date())
        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [d1, d2]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        client.probeDelayNanos = 400_000_000
        client.probeResult = .success(DeviceProbe(udid: "DEV-A", deviceName: "Phone", passwordProtected: false, willEncrypt: true))

        let store = try BackupStore.start(
            paths: paths,
            client: client,
            options: BackupStoreOptions(pollInterval: 60, checkFullDiskAccess: { true })
        )
        try store.backupAll()
        XCTAssertThrowsError(try store.backupAll())

        try await waitUntil { store.devices.first(where: { $0.udid == "DEV-A" })?.activity == .probing(canCancel: true) }
        store.cancelDevice(udid: "DEV-B")
        store.cancelDevice(udid: "DEV-A")
        try await waitUntil { !(store.devices.first(where: { $0.udid == "DEV-A" })?.activity.isBusy ?? true) }
        XCTAssertEqual(store.devices.first(where: { $0.udid == "DEV-A" })?.activity, .idle)
        XCTAssertEqual(store.devices.first(where: { $0.udid == "DEV-B" })?.activity, .idle)
        XCTAssertEqual(client.currentBackupCalls(), 0)
        await store.shutdown()
    }

    func testLiveMobileDeviceEventsStartStopRepeatLifecycle() {
        let client = LiveMobileDeviceClient()
        for _ in 0..<3 {
            do {
                try client.startEvents { _ in }
            } catch BackupError.unreachable("kAMDMuxCreateListenerError") {
                // Expected inside sandboxed test runners without /var/run/usbmuxd access; still verifies dlopen/dlsym & cleanup.
            } catch {
                XCTFail("Unexpected error starting MobileDevice listener: \(error)")
            }
            client.stopEvents()
        }
    }

    func testLocalizationCatalogResolvesStringsAndInflection() {
        let english = Locale(identifier: "en")
        XCTAssertNotNil(Bundle.whyCloud.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "en"))
        XCTAssertEqual(
            String(localized: "Quit whyCloud Backup", bundle: .whyCloud, locale: english),
            "Quit whyCloud Backup"
        )
        XCTAssertEqual(
            String(localized: "\("Phone") hasn’t backed up in over \(1) days.", bundle: .whyCloud, locale: english),
            "Phone hasn’t backed up in over 1 day."
        )
        XCTAssertEqual(
            String(localized: "\("Phone") hasn’t backed up in over \(7) days.", bundle: .whyCloud, locale: english),
            "Phone hasn’t backed up in over 7 days."
        )
        XCTAssertEqual(
            BackupError.deviceError(code: -42, description: "timeout").errorDescription,
            String(localized: "device reported backup error \(-42): \("timeout")", bundle: .whyCloud)
        )
        XCTAssertEqual(BackupSettings(intervalDays: 1, ranges: []).localizedScheduleSummary, "Every day · Any Time")
        XCTAssertEqual(BackupSettings(intervalDays: 3, ranges: []).localizedIntervalDescription, "Every 3 days")
        XCTAssertEqual(
            BackupSettings(
                intervalDays: 1,
                ranges: [
                    ScheduleRange(weekday: .monday, start: "09:00", end: "11:00"),
                    ScheduleRange(weekday: .friday, start: "20:00", end: "23:00"),
                ]
            ).localizedScheduleSummary,
            "Every day · 2 windows"
        )
    }

    func testManualBackupOutsideWindowClearsOldWindowKeyForMultiDayInterval() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let nightly = BackupSettings(
            intervalDays: 1,
            ranges: [ScheduleRange(weekday: .everyDay, start: "20:00", end: "04:00")]
        )
        let fri = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 10, minute: 0))!
        var dev = DeviceRecord(udid: "DEV-MAN", name: "iPhone", encrypted: true, addedAt: fri)

        let sun1am = cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 1, minute: 0))!
        dev.recordSuccess(windowKey: "2026-12-05", isEncrypted: true, now: sun1am)

        // Manual backup Monday 14:00 (outside 20:00-04:00 window -> windowKey == nil).
        let mon2pm = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 14, minute: 0))!
        dev.recordSuccess(windowKey: nil, isEncrypted: true, now: mon2pm)
        XCTAssertNil(dev.windowKey)
        XCTAssertFalse(dev.completedInWindow)

        let monNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 21, minute: 0))!
        if case .intervalNotDue = try evaluateEligibility(now: monNight, settings: nightly, device: dev, calendar: cal) {
        } else {
            XCTFail("Expected Monday manual backup to satisfy Monday night")
        }

        let tueNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 21, minute: 0))!
        XCTAssertEqual(
            try evaluateEligibility(now: tueNight, settings: nightly, device: dev, calendar: cal),
            .eligible(windowKey: "2026-12-08")
        )
    }

    func testRetryExhaustionAndNonRetryableStopsWindowRetries() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let settings = BackupSettings(intervalDays: 1, ranges: [])
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10, minute: 0))!

        var retryable = DeviceRecord(udid: "DEV-R", name: "iPhone", encrypted: true, addedAt: start)
        for attempt in 1...SchedulerConstants.maxRetriesPerWindow {
            let t = start.addingTimeInterval(TimeInterval(attempt) * 3600)
            retryable.recordFailure(windowKey: "2026-12-07", error: .sleeping("drop"), now: t)
        }
        XCTAssertEqual(retryable.retriesInWindow, SchedulerConstants.maxRetriesPerWindow)
        XCTAssertNil(retryable.nextRetryAfter)
        XCTAssertEqual(
            try evaluateEligibility(now: start.addingTimeInterval(4 * 3600), settings: settings, device: retryable, calendar: cal),
            .retriesExhausted
        )
        let nextDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 1, minute: 0))!
        XCTAssertEqual(
            try evaluateEligibility(now: nextDay, settings: settings, device: retryable, calendar: cal),
            .eligible(windowKey: "2026-12-08")
        )

        var fatal = DeviceRecord(udid: "DEV-F", name: "iPad", encrypted: true, addedAt: start)
        fatal.recordFailure(windowKey: "2026-12-07", error: .invalidHostId, now: start)
        XCTAssertEqual(fatal.retriesInWindow, SchedulerConstants.maxRetriesPerWindow)
        XCTAssertEqual(
            try evaluateEligibility(now: start.addingTimeInterval(600), settings: settings, device: fatal, calendar: cal),
            .retriesExhausted
        )
    }

    @MainActor
    func testStaleAlertCooldownChangeEncryptionClearsErrorAndLockfile() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var dev = DeviceRecord(udid: "DEV-STALE", name: "My iPhone", encrypted: false, addedAt: base)
        dev.recordFailure(windowKey: "2026-12-05", error: .encryptionRequired, now: base)
        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 10, ranges: []),
            devices: [dev]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let clockLock = OSAllocatedUnfairLock(initialState: base.addingTimeInterval(11 * 86400))
        let client = MockDeviceClient()
        let opts = BackupStoreOptions(
            pollInterval: 60,
            unlockDebounce: 0,
            checkFullDiskAccess: { true },
            now: { clockLock.withLock { $0 } }
        )
        let store = try BackupStore.start(paths: paths, client: client, options: opts)
        XCTAssertThrowsError(try BackupStore.start(paths: paths, client: MockDeviceClient(), options: opts)) { err in
            XCTAssertEqual(err as? AppError, .alreadyRunning)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(store.alerts.isEmpty, "11 days should not trigger 12-day stale threshold for 10-day interval")

        // Day 13 -> stale alert once, then deduped within 12h.
        clockLock.withLock { $0 = base.addingTimeInterval(13 * 86400) }
        try store.updateSettings(BackupSettings(intervalDays: 10, ranges: []))
        try await waitUntil { store.alerts.count == 1 }
        XCTAssertEqual(store.alerts.first?.title, String(localized: "Backup Overdue", bundle: .whyCloud))
        _ = store.consumeAlerts()

        clockLock.withLock { $0 = base.addingTimeInterval(13 * 86400 + 3600) }
        try store.updateSettings(BackupSettings(intervalDays: 10, ranges: []))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(store.alerts.isEmpty, "Alert should stay deduped inside 12-hour window")

        // Enabling encryption clears prior encryptionRequired error.
        try await store.changeEncryption(udid: "DEV-STALE", change: .enable(new: "secret"))
        XCTAssertEqual(store.devices.first?.encrypted, true)
        XCTAssertEqual(store.devices.first?.activity, .idle)
        await store.shutdown()
    }

    @MainActor
    func testCancelDuringNonCancellableProbeUnblocksQueueImmediately() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = makePaths(tmp: tmp)
        try paths.ensureDirs()

        let seed = PersistedState(
            settings: BackupSettings(intervalDays: 1, ranges: []),
            devices: [
                DeviceRecord(udid: "DEV-HANG", name: "Hanging Phone", encrypted: true, addedAt: Date()),
                DeviceRecord(udid: "DEV-NEXT", name: "Next iPad", encrypted: true, addedAt: Date()),
            ]
        )
        try atomicWriteFile(to: paths.stateFile, data: StateCoding.makeEncoder().encode(seed))

        let client = MockDeviceClient()
        let hangSema = DispatchSemaphore(value: 0)
        defer { hangSema.signal() }
        client.probeBlockers["DEV-HANG"] = hangSema
        client.probeResult = .success(DeviceProbe(udid: "DEV-NEXT", deviceName: "Next iPad", passwordProtected: false, willEncrypt: true))

        let store = try BackupStore.start(
            paths: paths,
            client: client,
            options: BackupStoreOptions(pollInterval: 60, checkFullDiskAccess: { true })
        )
        try store.backupAll()
        try await waitUntil { store.devices.first(where: { $0.udid == "DEV-HANG" })?.activity == .probing(canCancel: true) }

        XCTAssertThrowsError(try store.removeDevice(udid: "DEV-HANG"))
        store.cancelDevice(udid: "DEV-HANG")
        XCTAssertEqual(store.devices.first(where: { $0.udid == "DEV-HANG" })?.activity, .idle)
        try await waitUntil(timeout: 2.0) { store.devices.first(where: { $0.udid == "DEV-NEXT" })?.lastSuccessAt != nil }
        await store.shutdown()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3.0, _ pred: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pred() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }
}

private final class MockDeviceClient: DeviceClient, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DeviceTransportEvent) -> Void)?
    var probeResult: Result<DeviceProbe, BackupError> = .failure(.sleeping("not mocked"))
    var pairResult: Result<PairedReply, BackupError> = .failure(.unreachable("not connected"))
    var backupError: BackupError?
    var changeEncryptionError: BackupError?
    var probeDelayNanos: UInt64 = 0
    var backupDelayNanos: UInt64 = 0
    var probeBlockers: [String: DispatchSemaphore] = [:]
    private var backupCalls = 0
    private var probeCalls = 0

    func currentBackupCalls() -> Int { lock.withLock { backupCalls } }
    func currentProbeCalls() -> Int { lock.withLock { probeCalls } }

    func startEvents(_ handler: @escaping @Sendable (DeviceTransportEvent) -> Void) throws {
        lock.withLock { self.handler = handler }
    }

    func stopEvents() {
        lock.withLock { self.handler = nil }
    }

    func emit(_ event: DeviceTransportEvent) {
        let h = lock.withLock { handler }
        h?(event)
    }

    func probe(udid: String, waitForAttachSecs: TimeInterval) async throws -> DeviceProbe {
        let (delay, blocker) = lock.withLock {
            probeCalls += 1
            return (probeDelayNanos, probeBlockers[udid])
        }
        if let blocker {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = blocker.wait(timeout: .now() + 5)
                    cont.resume()
                }
            }
        } else if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        return try lock.withLock { probeResult }.get()
    }

    func pairUsb() async throws -> PairedReply {
        try pairResult.get()
    }

    func runBackup(udid: String) async throws {
        let (err, delay): (BackupError?, UInt64) = lock.withLock {
            backupCalls += 1
            return (backupError, backupDelayNanos)
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        if let err { throw err }
    }

    func cancelBackup(udid: String) {}

    func changeEncryption(udid: String, change: EncryptionChange) async throws {
        if let err = changeEncryptionError { throw err }
    }
}
