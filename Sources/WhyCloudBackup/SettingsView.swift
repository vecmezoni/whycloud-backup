import SwiftUI
import WhyCloudCore

private enum FrequencyOption: Hashable {
    case days(Int)
    case custom

    static let presets = [1, 2, 3, 7, 14, 30]

    init(intervalDays: Int, usingCustom: Bool) {
        if !usingCustom && Self.presets.contains(intervalDays) {
            self = .days(intervalDays)
        } else {
            self = .custom
        }
    }

    var title: String {
        switch self {
        case .days(1): return String(localized: "Every Day", bundle: .whyCloud)
        case .days(7): return String(localized: "Every Week", bundle: .whyCloud)
        case .days(14): return String(localized: "Every 2 Weeks", bundle: .whyCloud)
        case let .days(n): return String(localized: "Every \(n) days", bundle: .whyCloud)
        case .custom: return String(localized: "Custom…", bundle: .whyCloud)
        }
    }
}

struct SettingsView: View {
    let store: BackupStore
    @State private var settingsError: String?
    @State private var usingCustomInterval = false
    @State private var customDaysText = ""
    @FocusState private var customDaysFocused: Bool

    private static func parseHHMM(_ raw: String) -> Date {
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = parts.count == 2 ? parts[0] : 20
        comps.minute = parts.count == 2 ? parts[1] : 0
        return Calendar.current.date(from: comps) ?? Date()
    }

    private static func formatHHMM(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    private func save(_ updated: BackupSettings) {
        do {
            try store.updateSettings(updated)
            settingsError = nil
        } catch {
            settingsError = errorText(error)
        }
    }

    private var frequencyBinding: Binding<FrequencyOption> {
        Binding(
            get: {
                FrequencyOption(
                    intervalDays: store.settings.intervalDays,
                    usingCustom: usingCustomInterval
                )
            },
            set: { option in
                switch option {
                case let .days(days):
                    usingCustomInterval = false
                    var updated = store.settings
                    updated.intervalDays = days
                    save(updated)
                case .custom:
                    usingCustomInterval = true
                }
            }
        )
    }

    private func commitCustomDays() {
        let trimmed = customDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            customDaysText = String(store.settings.intervalDays)
            return
        }
        let clamped = max(1, min(365, parsed))
        customDaysText = String(clamped)
        if clamped != store.settings.intervalDays {
            var updated = store.settings
            updated.intervalDays = clamped
            save(updated)
        }
    }

    private func weekdayBinding(for id: UUID) -> Binding<ScheduleWeekday> {
        Binding(
            get: { store.settings.ranges.first(where: { $0.id == id })?.weekday ?? .everyDay },
            set: { weekday in
                var updated = store.settings
                guard let idx = updated.ranges.firstIndex(where: { $0.id == id }) else { return }
                updated.ranges[idx].weekday = weekday
                save(updated)
            }
        )
    }

    private func rangeTimeBinding(for id: UUID, isStart: Bool) -> Binding<Date> {
        Binding(
            get: {
                let raw = store.settings.ranges.first(where: { $0.id == id })
                    .map { isStart ? $0.start : $0.end } ?? (isStart ? "20:00" : "04:00")
                return Self.parseHHMM(raw)
            },
            set: { date in
                var updated = store.settings
                guard let idx = updated.ranges.firstIndex(where: { $0.id == id }) else { return }
                let formatted = Self.formatHHMM(date)
                if isStart {
                    updated.ranges[idx].start = formatted
                } else {
                    updated.ranges[idx].end = formatted
                }
                save(updated)
            }
        )
    }

    private func addRange() {
        var updated = store.settings
        let nextDay: ScheduleWeekday = if updated.ranges.isEmpty {
            .everyDay
        } else {
            ScheduleWeekday.allCases.first(where: { day in
                day != .everyDay && !updated.ranges.contains(where: { $0.weekday == day })
            }) ?? .everyDay
        }
        updated.ranges.append(ScheduleRange(weekday: nextDay, start: "20:00", end: "04:00"))
        withAnimation(.easeInOut(duration: 0.18)) {
            save(updated)
        }
    }

    private func removeRange(_ id: UUID) {
        var updated = store.settings
        updated.ranges.removeAll { $0.id == id }
        withAnimation(.easeInOut(duration: 0.18)) {
            save(updated)
        }
    }

    private var showCustomIntervalRow: Bool {
        usingCustomInterval || !FrequencyOption.presets.contains(store.settings.intervalDays)
    }

    var body: some View {
        Form {
            Section {
                Picker(String(localized: "Back Up", bundle: .whyCloud), selection: frequencyBinding) {
                    ForEach(FrequencyOption.presets, id: \.self) { days in
                        let opt = FrequencyOption.days(days)
                        Text(opt.title).tag(opt)
                    }
                    Divider()
                    Text(FrequencyOption.custom.title).tag(FrequencyOption.custom)
                }

                if showCustomIntervalRow {
                    LabeledContent(String(localized: "Interval (Days)", bundle: .whyCloud)) {
                        HStack(spacing: 6) {
                            TextField("", text: $customDaysText)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 56)
                                .focused($customDaysFocused)
                                .onSubmit { commitCustomDays() }
                                .onChange(of: customDaysFocused) { _, focused in
                                    if !focused { commitCustomDays() }
                                }
                            Stepper(
                                "",
                                value: Binding(
                                    get: { store.settings.intervalDays },
                                    set: { newValue in
                                        var updated = store.settings
                                        updated.intervalDays = max(1, min(365, newValue))
                                        save(updated)
                                    }
                                ),
                                in: 1...365
                            )
                            .labelsHidden()
                        }
                    }
                }
            } header: {
                Text(String(localized: "Frequency", bundle: .whyCloud))
            } footer: {
                Text(String(localized: "Each device backs up once per interval when unlocked on Wi-Fi.", bundle: .whyCloud))
                    .foregroundStyle(.secondary)
            }

            Section {
                if store.settings.ranges.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "clock")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Any Time", bundle: .whyCloud))
                            Text(String(localized: "Backups can start whenever a device is unlocked on Wi-Fi.", bundle: .whyCloud))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(action: addRange) {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(String(localized: "Add Time Range", bundle: .whyCloud))
                        .help(String(localized: "Add time range", bundle: .whyCloud))
                    }
                    .padding(.vertical, 2)
                } else {
                    ForEach(store.settings.ranges) { range in
                        HStack(spacing: 10) {
                            Picker("", selection: weekdayBinding(for: range.id)) {
                                ForEach(ScheduleWeekday.allCases, id: \.self) { day in
                                    Text(day.localizedName).tag(day)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 128, alignment: .leading)

                            Spacer(minLength: 4)

                            DatePicker("", selection: rangeTimeBinding(for: range.id, isStart: true), displayedComponents: .hourAndMinute)
                                .labelsHidden()

                            Text("–")
                                .foregroundStyle(.secondary)

                            DatePicker("", selection: rangeTimeBinding(for: range.id, isStart: false), displayedComponents: .hourAndMinute)
                                .labelsHidden()

                            Button {
                                removeRange(range.id)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(String(localized: "Remove Time Range", bundle: .whyCloud))
                            .help(String(localized: "Remove time range", bundle: .whyCloud))
                        }
                    }

                    Button(action: addRange) {
                        Label(String(localized: "Add Time Range", bundle: .whyCloud), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                }
            } header: {
                Text(String(localized: "Allowed Times", bundle: .whyCloud))
            } footer: {
                Text(String(localized: "Leave empty to allow backups at any time. Ranges ending earlier than they start continue overnight.", bundle: .whyCloud))
                    .foregroundStyle(.secondary)
            }

            Section(String(localized: "Permissions", bundle: .whyCloud)) {
                LabeledContent(String(localized: "Full Disk Access", bundle: .whyCloud)) {
                    HStack(spacing: 8) {
                        Text(
                            store.hasFullDiskAccess
                                ? String(localized: "Allowed", bundle: .whyCloud)
                                : String(localized: "Required", bundle: .whyCloud)
                        )
                        .foregroundStyle(store.hasFullDiskAccess ? Color.secondary : Color.orange)
                        if !store.hasFullDiskAccess {
                            Button(String(localized: "Grant…", bundle: .whyCloud)) { AppShell.shared.openFullDiskAccessSettings() }
                        }
                    }
                }
            }

            if let settingsError {
                Section {
                    Text(settingsError).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 340, idealHeight: 410, maxHeight: 560)
        .onAppear {
            usingCustomInterval = !FrequencyOption.presets.contains(store.settings.intervalDays)
            customDaysText = String(store.settings.intervalDays)
        }
        .onChange(of: store.settings.intervalDays) { _, newValue in
            customDaysText = String(newValue)
        }
    }
}
