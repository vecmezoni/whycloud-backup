import Foundation

public enum AppError: LocalizedError, Equatable, Sendable {
    case alreadyRunning
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return String(localized: "whyCloud Backup is already running in the menu bar.", bundle: .whyCloud)
        case let .message(msg):
            return msg
        }
    }
}

public enum BackupError: LocalizedError, Equatable, Sendable {
    case unreachable(String)
    case sleeping(String)
    case invalidHostId
    case escrowLocked
    case passwordProtected
    case encryptionRequired
    case fullDiskAccessRequired
    case alreadyInProgress(String)
    case canceled
    case deviceError(code: Int32, description: String)
    case protocolError(String)

    public var code: String {
        switch self {
        case .unreachable: return "unreachable"
        case .sleeping: return "sleeping"
        case .invalidHostId: return "invalid_host_id"
        case .escrowLocked: return "escrow_locked"
        case .passwordProtected: return "password_protected"
        case .encryptionRequired: return "encryption_required"
        case .fullDiskAccessRequired: return "full_disk_access_required"
        case .alreadyInProgress: return "already_in_progress"
        case .canceled: return "canceled"
        case .deviceError: return "device_error"
        case .protocolError: return "protocol"
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .unreachable(msg):
            return String(localized: "device unreachable: \(msg)", bundle: .whyCloud, comment: "Backup error when device cannot be reached; %@ is underlying reason or code")
        case let .sleeping(msg):
            return String(localized: "device is asleep: \(msg)", bundle: .whyCloud, comment: "Backup error when device is asleep or disconnected; %@ is reason")
        case .invalidHostId:
            return String(localized: "device trust / pairing record rejected (InvalidHostID) — re-pair over USB", bundle: .whyCloud)
        case .escrowLocked:
            return String(localized: "device escrow keybag is locked (unlock device once)", bundle: .whyCloud)
        case .passwordProtected:
            return String(localized: "device is locked with a passcode", bundle: .whyCloud)
        case .encryptionRequired:
            return String(localized: "encrypted backup required, but WillEncrypt is false on device", bundle: .whyCloud)
        case .fullDiskAccessRequired:
            return String(localized: "Full Disk Access is required to back up to MobileSync/Backup", bundle: .whyCloud)
        case let .alreadyInProgress(udid):
            return String(localized: "backup already in progress for \(udid)", bundle: .whyCloud, comment: "%@ is device UDID")
        case .canceled:
            return String(localized: "backup canceled", bundle: .whyCloud)
        case let .deviceError(code, desc):
            return String(localized: "device reported backup error \(Int(code)): \(desc)", bundle: .whyCloud, comment: "%1$lld is numeric error code, %2$@ is error description")
        case let .protocolError(msg):
            return String(localized: "protocol error: \(msg)", bundle: .whyCloud, comment: "%@ is technical error description")
        }
    }

    public var isNonRetryable: Bool {
        switch self {
        case .invalidHostId, .encryptionRequired, .fullDiskAccessRequired:
            return true
        default:
            return false
        }
    }
}

public enum DeviceActivity: Equatable, Sendable {
    case idle
    case snoozed(Date)
    case sleeping(retryAfter: Date, locked: Bool)
    case debouncingUnlock(until: Date)
    case queued(isManual: Bool)
    case probing(canCancel: Bool)
    case backingUp
    case changingEncryption
    case error(String)

    public var isActiveBackup: Bool { self == .backingUp }

    public var canCancel: Bool {
        switch self {
        case .queued, .backingUp: return true
        case let .probing(canCancel): return canCancel
        default: return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .queued, .probing, .backingUp, .changingEncryption: return true
        default: return false
        }
    }

    public var isSnoozed: Bool {
        if case .snoozed = self { return true }
        return false
    }

    public var isError: Bool {
        if case .error = self { return true }
        return false
    }

    public static func resting(for record: DeviceRecord, now: Date) -> DeviceActivity {
        if let until = record.snoozedUntil, until > now {
            return .snoozed(until)
        }
        if let msg = record.lastErrorMessage {
            return .error(msg)
        }
        return .idle
    }
}

public enum EncryptionChange: Equatable, Sendable {
    case enable(new: String)
    case change(old: String, new: String)
    case disable(old: String)

    public var oldNewPasswords: (String, String) {
        switch self {
        case let .enable(new): return ("", new)
        case let .change(old, new): return (old, new)
        case let .disable(old): return (old, "")
        }
    }

    public var resultsInEncrypted: Bool {
        if case .disable = self { return false }
        return true
    }
}

public struct DeviceProbe: Equatable, Sendable {
    public var udid: String
    public var deviceName: String
    public var productType: String?
    public var passwordProtected: Bool
    public var batteryPct: UInt8?
    public var isCharging: Bool?
    public var willEncrypt: Bool

    public init(
        udid: String,
        deviceName: String,
        productType: String? = nil,
        passwordProtected: Bool,
        batteryPct: UInt8? = nil,
        isCharging: Bool? = nil,
        willEncrypt: Bool
    ) {
        self.udid = udid
        self.deviceName = deviceName
        self.productType = productType
        self.passwordProtected = passwordProtected
        self.batteryPct = batteryPct
        self.isCharging = isCharging
        self.willEncrypt = willEncrypt
    }
}

public struct PairedReply: Equatable, Sendable {
    public var udid: String
    public var deviceName: String
    public var productType: String?
    public var willEncrypt: Bool
    public var wifiSyncEnabled: Bool

    public init(
        udid: String,
        deviceName: String,
        productType: String? = nil,
        willEncrypt: Bool,
        wifiSyncEnabled: Bool
    ) {
        self.udid = udid
        self.deviceName = deviceName
        self.productType = productType
        self.willEncrypt = willEncrypt
        self.wifiSyncEnabled = wifiSyncEnabled
    }
}

public struct UserAlert: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let title: String
    public let body: String

    public init(id: UInt64, title: String, body: String) {
        self.id = id
        self.title = title
        self.body = body
    }
}

public struct ManagedDevice: Identifiable, Equatable, Sendable {
    public var id: String { record.udid }
    public var record: DeviceRecord
    public var activity: DeviceActivity
    public var batteryPct: UInt8?
    public var isCharging: Bool?

    public var udid: String { record.udid }
    public var name: String { record.name }
    public var isIpad: Bool { record.productType?.hasPrefix("iPad") ?? false }
    public var encrypted: Bool? { record.encrypted }
    public var lastSuccessAt: Date? { record.lastSuccessAt }
    public var lastError: String? { record.lastErrorMessage }

    public init(
        record: DeviceRecord,
        activity: DeviceActivity,
        batteryPct: UInt8? = nil,
        isCharging: Bool? = nil
    ) {
        self.record = record
        self.activity = activity
        self.batteryPct = batteryPct
        self.isCharging = isCharging
    }
}

public enum ScheduleWeekday: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case everyDay = "every_day"
    case monday
    case tuesday
    case wednesday
    case thursday
    case friday
    case saturday
    case sunday

    public var calendarWeekday: Int? {
        switch self {
        case .everyDay: return nil
        case .sunday: return 1
        case .monday: return 2
        case .tuesday: return 3
        case .wednesday: return 4
        case .thursday: return 5
        case .friday: return 6
        case .saturday: return 7
        }
    }

    public func matches(date: Date, calendar: Calendar = .current) -> Bool {
        guard let target = calendarWeekday else { return true }
        return calendar.component(.weekday, from: date) == target
    }

    public var localizedName: String {
        switch self {
        case .everyDay: return String(localized: "Every Day", bundle: .whyCloud)
        case .monday: return String(localized: "Monday", bundle: .whyCloud)
        case .tuesday: return String(localized: "Tuesday", bundle: .whyCloud)
        case .wednesday: return String(localized: "Wednesday", bundle: .whyCloud)
        case .thursday: return String(localized: "Thursday", bundle: .whyCloud)
        case .friday: return String(localized: "Friday", bundle: .whyCloud)
        case .saturday: return String(localized: "Saturday", bundle: .whyCloud)
        case .sunday: return String(localized: "Sunday", bundle: .whyCloud)
        }
    }

    public var localizedShortName: String {
        switch self {
        case .everyDay: return String(localized: "Every Day", bundle: .whyCloud)
        case .monday: return String(localized: "Mon", bundle: .whyCloud)
        case .tuesday: return String(localized: "Tue", bundle: .whyCloud)
        case .wednesday: return String(localized: "Wed", bundle: .whyCloud)
        case .thursday: return String(localized: "Thu", bundle: .whyCloud)
        case .friday: return String(localized: "Fri", bundle: .whyCloud)
        case .saturday: return String(localized: "Sat", bundle: .whyCloud)
        case .sunday: return String(localized: "Sun", bundle: .whyCloud)
        }
    }
}

public extension BackupSettings {
    var localizedIntervalDescription: String {
        String(localized: "Every \(intervalDays) days", bundle: .whyCloud)
    }

    var localizedScheduleSummary: String {
        let freq = localizedIntervalDescription
        if ranges.isEmpty {
            return String(localized: "\(freq) · Any Time", bundle: .whyCloud, comment: "%@ is backup frequency e.g. 'Every day'")
        }
        if ranges.count == 1, let r = ranges.first {
            if r.weekday == .everyDay {
                return String(localized: "\(freq) · \(r.start)–\(r.end)", bundle: .whyCloud, comment: "%1$@ is frequency, %2$@ is start time, %3$@ is end time")
            }
            let day = r.weekday.localizedShortName
            return String(localized: "\(freq) · \(day) \(r.start)–\(r.end)", bundle: .whyCloud, comment: "%1$@ is frequency, %2$@ is short weekday, %3$@ is start time, %4$@ is end time")
        }
        return String(localized: "\(freq) · \(ranges.count) windows", bundle: .whyCloud, comment: "%1$@ is frequency, %2$lld is count of time windows")
    }
}

public struct ScheduleRange: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var weekday: ScheduleWeekday
    public var start: String
    public var end: String

    enum CodingKeys: String, CodingKey {
        case id, weekday, start, end
    }

    public init(
        id: UUID = UUID(),
        weekday: ScheduleWeekday = .everyDay,
        start: String = "20:00",
        end: String = "04:00"
    ) {
        self.id = id
        self.weekday = weekday
        self.start = start
        self.end = end
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.weekday = try c.decodeIfPresent(ScheduleWeekday.self, forKey: .weekday) ?? .everyDay
        self.start = try c.decodeIfPresent(String.self, forKey: .start) ?? "20:00"
        self.end = try c.decodeIfPresent(String.self, forKey: .end) ?? "04:00"
    }

    public func validate() throws {
        _ = try ScheduleWindow.parse(start: start, end: end)
    }
}

public struct BackupSettings: Codable, Equatable, Sendable {
    public var intervalDays: Int
    public var ranges: [ScheduleRange]

    public static let defaultRanges = [ScheduleRange(weekday: .everyDay, start: "20:00", end: "04:00")]

    enum CodingKeys: String, CodingKey {
        case intervalDays, ranges
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case windowStart, windowEnd
    }

    public init(
        intervalDays: Int = 1,
        ranges: [ScheduleRange] = BackupSettings.defaultRanges
    ) {
        self.intervalDays = max(1, intervalDays)
        self.ranges = ranges
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.intervalDays = max(1, try c.decodeIfPresent(Int.self, forKey: .intervalDays) ?? 1)
        if let decodedRanges = try c.decodeIfPresent([ScheduleRange].self, forKey: .ranges) {
            self.ranges = decodedRanges
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            let legacyStart = try legacy.decodeIfPresent(String.self, forKey: .windowStart)
            let legacyEnd = try legacy.decodeIfPresent(String.self, forKey: .windowEnd)
            if legacyStart != nil || legacyEnd != nil {
                self.ranges = [
                    ScheduleRange(
                        weekday: .everyDay,
                        start: legacyStart ?? "20:00",
                        end: legacyEnd ?? "04:00"
                    ),
                ]
            } else {
                self.ranges = BackupSettings.defaultRanges
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(intervalDays, forKey: .intervalDays)
        try c.encode(ranges, forKey: .ranges)
    }

    public func validateInterval() throws {
        guard intervalDays >= 1, intervalDays <= 365 else {
            throw AppError.message(String(localized: "Backup interval must be between 1 and 365 days.", bundle: .whyCloud))
        }
    }

    public func validate() throws {
        try validateInterval()
        for range in ranges {
            try range.validate()
        }
    }
}

public struct DeviceRecord: Codable, Equatable, Sendable {
    public var udid: String
    public var name: String
    public var productType: String?
    public var encrypted: Bool?
    public var addedAt: Date
    public var lastSuccessAt: Date?
    public var windowKey: String?
    public var completedInWindow: Bool
    public var retriesInWindow: UInt32
    public var nextRetryAfter: Date?
    public var snoozedUntil: Date?
    public var lastErrorCode: String?
    public var lastErrorMessage: String?

    enum CodingKeys: String, CodingKey {
        case udid, name, productType, encrypted, addedAt, lastSuccessAt
        case windowKey, completedInWindow, retriesInWindow, nextRetryAfter
        case snoozedUntil, lastErrorCode, lastErrorMessage
    }

    public init(
        udid: String,
        name: String,
        productType: String? = nil,
        encrypted: Bool? = nil,
        addedAt: Date,
        lastSuccessAt: Date? = nil,
        windowKey: String? = nil,
        completedInWindow: Bool = false,
        retriesInWindow: UInt32 = 0,
        nextRetryAfter: Date? = nil,
        snoozedUntil: Date? = nil,
        lastErrorCode: String? = nil,
        lastErrorMessage: String? = nil
    ) {
        self.udid = udid
        self.name = name
        self.productType = productType
        self.encrypted = encrypted
        self.addedAt = addedAt
        self.lastSuccessAt = lastSuccessAt
        self.windowKey = windowKey
        self.completedInWindow = completedInWindow
        self.retriesInWindow = retriesInWindow
        self.nextRetryAfter = nextRetryAfter
        self.snoozedUntil = snoozedUntil
        self.lastErrorCode = lastErrorCode
        self.lastErrorMessage = lastErrorMessage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.udid = try c.decode(String.self, forKey: .udid)
        self.name = try c.decode(String.self, forKey: .name)
        self.productType = try c.decodeIfPresent(String.self, forKey: .productType)
        self.encrypted = try c.decodeIfPresent(Bool.self, forKey: .encrypted)
        self.addedAt = try c.decode(Date.self, forKey: .addedAt)
        self.lastSuccessAt = try c.decodeIfPresent(Date.self, forKey: .lastSuccessAt)
        self.windowKey = try c.decodeIfPresent(String.self, forKey: .windowKey)
        self.completedInWindow = try c.decodeIfPresent(Bool.self, forKey: .completedInWindow) ?? false
        self.retriesInWindow = try c.decodeIfPresent(UInt32.self, forKey: .retriesInWindow) ?? 0
        self.nextRetryAfter = try c.decodeIfPresent(Date.self, forKey: .nextRetryAfter)
        self.snoozedUntil = try c.decodeIfPresent(Date.self, forKey: .snoozedUntil)
        self.lastErrorCode = try c.decodeIfPresent(String.self, forKey: .lastErrorCode)
        self.lastErrorMessage = try c.decodeIfPresent(String.self, forKey: .lastErrorMessage)
    }

    public mutating func clearError() {
        retriesInWindow = 0
        nextRetryAfter = nil
        lastErrorCode = nil
        lastErrorMessage = nil
    }

    public mutating func recordSuccess(windowKey: String?, isEncrypted: Bool?, now: Date) {
        if let isEncrypted {
            encrypted = isEncrypted
        }
        lastSuccessAt = now
        if let wkey = windowKey {
            self.windowKey = wkey
            completedInWindow = true
        } else {
            self.windowKey = nil
            completedInWindow = false
        }
        retriesInWindow = 0
        nextRetryAfter = nil
        lastErrorCode = nil
        lastErrorMessage = nil
    }

    public mutating func recordFailure(windowKey: String?, error: BackupError, now: Date) {
        if let wkey = windowKey {
            let sameWindow = self.windowKey == wkey
            if !(sameWindow && completedInWindow) {
                let prevRetries = sameWindow ? retriesInWindow : 0
                if error.isNonRetryable {
                    retriesInWindow = SchedulerConstants.maxRetriesPerWindow
                    nextRetryAfter = nil
                } else {
                    let nextCount = prevRetries &+ 1
                    retriesInWindow = nextCount
                    if let delay = retryBackoffDuration(failedAttempts: nextCount, maxRetries: SchedulerConstants.maxRetriesPerWindow) {
                        nextRetryAfter = now.addingTimeInterval(delay)
                    } else {
                        nextRetryAfter = nil
                    }
                }
                self.windowKey = wkey
                completedInWindow = false
            }
        }
        lastErrorCode = error.code
        lastErrorMessage = error.localizedDescription
    }
}

public struct PersistedState: Codable, Equatable, Sendable {
    public var settings: BackupSettings
    public var devices: [DeviceRecord]

    public init(settings: BackupSettings = BackupSettings(), devices: [DeviceRecord] = []) {
        self.settings = settings
        self.devices = devices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.settings = try c.decodeIfPresent(BackupSettings.self, forKey: .settings) ?? BackupSettings()
        self.devices = try c.decodeIfPresent([DeviceRecord].self, forKey: .devices) ?? []
    }

    public func validate() throws {
        try settings.validate()
        var seen = Set<String>()
        for dev in devices {
            guard validateUdid(dev.udid) else {
                throw AppError.message(String(localized: "Invalid device UDID in state.json: \(dev.udid)", bundle: .whyCloud))
            }
            if !seen.insert(dev.udid.lowercased()).inserted {
                throw AppError.message(String(localized: "Duplicate device UDID in state.json: \(dev.udid)", bundle: .whyCloud))
            }
        }
    }
}

public func validateUdid(_ udid: String) -> Bool {
    guard !udid.isEmpty, udid.count <= 128, udid != ".", udid != ".." else { return false }
    return udid.unicodeScalars.allSatisfy { s in
        (s.value >= 0x30 && s.value <= 0x39)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
            || s == "-"
    }
}

public enum StateCoding {
    private static func normalizeFractionalSeconds(_ raw: String) -> String {
        guard let tIdx = raw.firstIndex(of: "T"),
              let dotIdx = raw[tIdx...].firstIndex(of: ".")
        else { return raw }
        let fracStart = raw.index(after: dotIdx)
        var fracEnd = fracStart
        while fracEnd < raw.endIndex, raw[fracEnd].isASCII, raw[fracEnd].isNumber {
            fracEnd = raw.index(after: fracEnd)
        }
        guard fracEnd > fracStart else { return raw }
        let frac = raw[fracStart..<fracEnd]
        let millis = frac.count >= 3
            ? String(frac.prefix(3))
            : frac + String(repeating: "0", count: 3 - frac.count)
        return raw[..<fracStart] + millis + raw[fracEnd...]
    }

    public static func parseRFC3339(_ raw: String) -> Date? {
        let normalized = normalizeFractionalSeconds(raw)
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(normalized) {
            return d
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(normalized)
    }

    public static func formatRFC3339(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            let str = try c.decode(String.self)
            guard let date = parseRFC3339(str) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid RFC3339 date: \(str)")
            }
            return date
        }
        return decoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(formatRFC3339(date))
        }
        return encoder
    }
}
