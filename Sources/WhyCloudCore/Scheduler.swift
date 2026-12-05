import Foundation

public enum SchedulerConstants {
    public static let unlockDebounceSecs: TimeInterval = 25
    public static let idlePollSecs: TimeInterval = 75
    public static let sleepBackoffSecs: TimeInterval = 240
    public static let maxRetriesPerWindow: UInt32 = 3
    public static let staleAfterDays: Int = 7
}

public struct WindowEvaluation: Equatable, Sendable {
    public let active: Bool
    public let windowKey: String
}

public enum Eligibility: Equatable, Sendable {
    case eligible(windowKey: String)
    case outsideWindow
    case intervalNotDue(Date)
    case completedInWindow
    case snoozed(Date)
    case retryBackoff(Date)
    case retriesExhausted
}

public struct ScheduleWindow: Equatable, Sendable {
    public let startMinutes: Int
    public let endMinutes: Int

    public static func parse(start: String, end: String) throws -> ScheduleWindow {
        let s = try parseHHMM(start, field: String(localized: "start time", bundle: .whyCloud))
        let e = try parseHHMM(end, field: String(localized: "end time", bundle: .whyCloud))
        return ScheduleWindow(startMinutes: s, endMinutes: e)
    }

    private static func parseHHMM(_ raw: String, field: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let h = Int(parts[0]), (0...23).contains(h),
              let m = Int(parts[1]), (0...59).contains(m)
        else {
            throw AppError.message(String(localized: "invalid \(field) '\(raw)' (expected HH:MM)", bundle: .whyCloud))
        }
        return h * 60 + m
    }

    public func evaluate(at date: Date, weekday: ScheduleWeekday = .everyDay, calendar: Calendar = .current) -> WindowEvaluation {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let todayStart = calendar.startOfDay(for: date)
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let todayKey = Self.formatDay(todayStart, calendar: calendar)
        let yesterdayKey = Self.formatDay(yesterdayStart, calendar: calendar)

        if startMinutes < endMinutes {
            let inTime = mins >= startMinutes && mins < endMinutes
            return WindowEvaluation(active: inTime && weekday.matches(date: todayStart, calendar: calendar), windowKey: todayKey)
        } else if startMinutes > endMinutes {
            if mins >= startMinutes {
                return WindowEvaluation(active: weekday.matches(date: todayStart, calendar: calendar), windowKey: todayKey)
            } else if mins < endMinutes {
                return WindowEvaluation(active: weekday.matches(date: yesterdayStart, calendar: calendar), windowKey: yesterdayKey)
            } else {
                return WindowEvaluation(active: false, windowKey: todayKey)
            }
        } else {
            if mins >= startMinutes {
                return WindowEvaluation(active: weekday.matches(date: todayStart, calendar: calendar), windowKey: todayKey)
            } else {
                return WindowEvaluation(active: weekday.matches(date: yesterdayStart, calendar: calendar), windowKey: yesterdayKey)
            }
        }
    }

    public static func evaluate(settings: BackupSettings, at date: Date, calendar: Calendar = .current) throws -> WindowEvaluation {
        let todayKey = formatDay(date, calendar: calendar)
        if settings.ranges.isEmpty {
            return WindowEvaluation(active: true, windowKey: todayKey)
        }
        var latestActiveKey: String?
        for range in settings.ranges {
            let win = try parse(start: range.start, end: range.end)
            let eval = win.evaluate(at: date, weekday: range.weekday, calendar: calendar)
            if eval.active {
                if let current = latestActiveKey {
                    if eval.windowKey > current { latestActiveKey = eval.windowKey }
                } else {
                    latestActiveKey = eval.windowKey
                }
            }
        }
        if let key = latestActiveKey {
            return WindowEvaluation(active: true, windowKey: key)
        }
        return WindowEvaluation(active: false, windowKey: todayKey)
    }

    static func formatDay(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static func parseDay(_ raw: String, calendar: Calendar) -> Date? {
        let parts = raw.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2])
        else { return nil }
        return calendar.date(from: DateComponents(year: y, month: m, day: d))
    }
}

public func retryBackoffDuration(failedAttempts: UInt32, maxRetries: UInt32) -> TimeInterval? {
    if failedAttempts == 0 { return 0 }
    if failedAttempts >= maxRetries { return nil }
    return failedAttempts == 1 ? 15 * 60 : 45 * 60
}

public func evaluateEligibility(
    now: Date,
    settings: BackupSettings,
    device: DeviceRecord,
    calendar: Calendar = .current
) throws -> Eligibility {
    if let until = device.snoozedUntil, until > now {
        return .snoozed(until)
    }
    try settings.validateInterval()
    let eval = try ScheduleWindow.evaluate(settings: settings, at: now, calendar: calendar)
    guard eval.active else { return .outsideWindow }

    if device.windowKey == eval.windowKey {
        if device.completedInWindow {
            return .completedInWindow
        }
        if device.retriesInWindow >= SchedulerConstants.maxRetriesPerWindow {
            return .retriesExhausted
        }
        if let retryAfter = device.nextRetryAfter, now < retryAfter {
            return .retryBackoff(retryAfter)
        }
    }

    if let lastSuccess = device.lastSuccessAt {
        if settings.ranges.isEmpty {
            let nextDue = lastSuccess.addingTimeInterval(TimeInterval(settings.intervalDays) * 86400)
            if now < nextDue {
                return .intervalNotDue(nextDue)
            }
        } else if let occDate = ScheduleWindow.parseDay(eval.windowKey, calendar: calendar) {
            let lastDay = calendar.startOfDay(for: lastSuccess)
            let lastEffectiveDay: Date
            if let prevKey = device.windowKey,
               let prevOcc = ScheduleWindow.parseDay(prevKey, calendar: calendar),
               lastSuccess >= prevOcc,
               lastSuccess.timeIntervalSince(prevOcc) < 48 * 3600
            {
                lastEffectiveDay = prevOcc
            } else {
                lastEffectiveDay = lastDay
            }
            let elapsedDays = calendar.dateComponents([.day], from: lastEffectiveDay, to: occDate).day ?? 0
            if elapsedDays < settings.intervalDays {
                let nextDue = calendar.date(byAdding: .day, value: settings.intervalDays, to: lastEffectiveDay) ?? occDate
                return .intervalNotDue(nextDue)
            }
        }
    }

    return .eligible(windowKey: eval.windowKey)
}
