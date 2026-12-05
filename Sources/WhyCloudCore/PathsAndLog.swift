import Darwin
import Foundation

public struct AppPaths: Equatable, Sendable {
    public let dataDir: URL
    public let stateFile: URL
    public let logsDir: URL
    public let logFile: URL
    public let appLockFile: URL
    public let backupRoot: URL

    public init(dataDir: URL, stateFile: URL, logsDir: URL, appLockFile: URL, backupRoot: URL) {
        self.dataDir = dataDir
        self.stateFile = stateFile
        self.logsDir = logsDir
        self.logFile = logsDir.appendingPathComponent("whycloud-backup.log")
        self.appLockFile = appLockFile
        self.backupRoot = backupRoot
    }

    public static func resolve(env: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        let home = env["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser

        let dataOverride = env["WHYCLOUD_DATA_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

        let dataDir = dataOverride ?? home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("whyCloud Backup", isDirectory: true)

        let logsDir = dataOverride != nil
            ? dataDir.appendingPathComponent("logs", isDirectory: true)
            : home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
                .appendingPathComponent("whyCloud Backup", isDirectory: true)

        let backupRoot = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("MobileSync", isDirectory: true)
            .appendingPathComponent("Backup", isDirectory: true)

        return AppPaths(
            dataDir: dataDir,
            stateFile: dataDir.appendingPathComponent("state.json"),
            logsDir: logsDir,
            appLockFile: dataDir.appendingPathComponent("app.lock"),
            backupRoot: backupRoot
        )
    }

    public func ensureDirs() throws {
        for dir in [dataDir, logsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    public func hasFullDiskAccess() -> Bool {
        AppPaths.checkDirectoryAccess(backupRoot)
    }

    public static func checkDirectoryAccess(_ target: URL) -> Bool {
        if let dp = opendir(target.path) {
            closedir(dp)
            return true
        }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        guard let dp = opendir(target.path) else {
            return false
        }
        closedir(dp)
        return true
    }
}

public final class FileLockGuard: @unchecked Sendable {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    public static func tryAcquire(at url: URL) throws -> FileLockGuard? {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw AppError.message(String(localized: "Failed to open lock file \(url.path): errno \(Int(errno))", bundle: .whyCloud))
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return FileLockGuard(fd: fd)
        }
        let err = errno
        close(fd)
        if err == EWOULDBLOCK {
            return nil
        }
        throw AppError.message(String(localized: "Failed to lock \(url.path): errno \(Int(err))", bundle: .whyCloud))
    }

    public func release() {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    deinit {
        release()
    }
}

public func atomicWriteFile(to url: URL, data: Data) throws {
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let tmp = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
    guard fd >= 0 else {
        throw AppError.message(String(localized: "Failed to open temp file \(tmp.path): errno \(Int(errno))", bundle: .whyCloud))
    }
    let written: Bool = data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return true }
        var remaining = buf.count
        var offset = 0
        while remaining > 0 {
            let n = write(fd, base.advanced(by: offset), remaining)
            if n <= 0 { return false }
            remaining -= n
            offset += n
        }
        return true
    }
    let synced = fsync(fd) == 0
    close(fd)
    guard written && synced else {
        unlink(tmp.path)
        throw AppError.message(String(localized: "Failed writing or syncing \(url.path)", bundle: .whyCloud))
    }
    if rename(tmp.path, url.path) != 0 {
        let err = errno
        unlink(tmp.path)
        throw AppError.message(String(localized: "Failed replacing \(url.path): errno \(Int(err))", bundle: .whyCloud))
    }
}

public final class AppLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let logURL: URL
    private let maxBytes: UInt64
    private let formatter: ISO8601DateFormatter

    public init(logURL: URL, maxBytes: UInt64 = 5 * 1024 * 1024) {
        self.logURL = logURL
        self.maxBytes = maxBytes
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.formatter = f
    }

    public func info(_ msg: String) { write(level: "INFO", msg: msg) }
    public func warn(_ msg: String) { write(level: "WARN", msg: msg) }
    public func debug(_ msg: String) { write(level: "DEBUG", msg: msg) }

    private func write(level: String, msg: String) {
        let line = "\(formatter.string(from: Date())) \(level) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        rotateIfNeeded()
        if !FileManager.default.fileExists(atPath: logURL.path) {
            let parent = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let fd = open(logURL.path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
            if fd >= 0 { close(fd) }
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64,
              size >= maxBytes
        else { return }
        let rotated = URL(fileURLWithPath: logURL.path + ".1")
        _ = try? FileManager.default.removeItem(at: rotated)
        _ = try? FileManager.default.moveItem(at: logURL, to: rotated)
    }
}
