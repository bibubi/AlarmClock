import Foundation
import SwiftUI
import Combine
import UIKit
import AVFoundation
import UserNotifications

#if canImport(AlarmKit)
import AlarmKit
#endif

#if canImport(AlarmKit)
struct AlarmMetadataPayload: AlarmMetadata {}
#endif

// MARK: - Model

enum MedSlot: String, Codable, Identifiable {
    case morning, evening

    var id: String { rawValue }
    var label: String { self == .morning ? "早上" : "晚上" }
    var shortLabel: String { self == .morning ? "早" : "晚" }

    func flipped() -> MedSlot { self == .morning ? .evening : .morning }
}

struct PlannedDose: Codable, Equatable, Identifiable {
    var date: Date
    var slot: MedSlot

    var id: String { PlannedDose.doseId(for: date, slot: slot) }

    static func doseId(for date: Date, slot: MedSlot) -> String {
        "\(Int(date.timeIntervalSince1970))-\(slot.rawValue)"
    }
}

enum DoseAction: String {
    case taken, skipped

    var label: String { self == .taken ? "已服用" : "已跳过" }
}

/// 一条已排定的提醒（系统闹钟或本地通知），用于「响铃排查」页面
struct ScheduledItem: Identifiable {
    enum Kind: String {
        case system = "系统闹钟"
        case notification = "本地通知"
        case snooze = "稍后提醒"
        case test = "测试"
    }

    let id: String
    let kind: Kind
    let title: String
    let date: Date
}

// MARK: - Scheduler

@MainActor
final class AlarmScheduler: ObservableObject {
    static let shared = AlarmScheduler()

    static let preScheduleCount = 32          // 提前预排的剂次数量
    static let activeRingGrace: TimeInterval = 2 * 3600   // 打开 App 时补响铃的时限
    static let recordRetention: TimeInterval = 7 * 24 * 3600
    static let defaultEveningMinutes = 22 * 60 + 30

    private enum Keys {
        static let interval = "med.intervalHalfDays"
        static let morningMinutes = "med.morningMinutes"
        static let eveningMinutes = "med.eveningMinutes"
        static let lastDoseDate = "med.lastDoseDate"
        static let lastDoseSlot = "med.lastDoseSlot"
        static let isRunning = "med.isRunning"
        static let plan = "med.plan"
        static let records = "med.records"
        static let snoozeUntil = "med.snoozeUntil"
        static let snoozeDose = "med.snoozeDose"
        static let snoozeAlarmID = "med.snoozeAlarmID"
        static let alarmIDs = "med.alarmIDs"
        static let reminderText = "med.reminderText"
        static let testAlarmID = "med.testAlarmID"
        static let testFireDate = "med.testFireDate"
    }

    static let snoozeDuration: TimeInterval = 10 * 60
    static let snoozeNotificationID = "med.snooze"
    static let testNotificationID = "medtest"
    static let testDelay: TimeInterval = 10
    static let defaultReminderText = "该吃药了"
    static let reminderTextMaxLength = 24
    /// 通知提示音（三音上行循环 ~28 秒）；随包内 chime.wav 生成
    static let notificationSound = "chime.wav"

    // MARK: settings（修改后自动重建计划）

    @Published var intervalHalfDays: Int {
        didSet { persist(); scheduleRebuild() }
    }
    @Published var morningMinutes: Int {
        didSet { persist(); scheduleRebuild() }
    }
    @Published var eveningMinutes: Int {
        didSet { persist(); scheduleRebuild() }
    }
    @Published var lastDoseDate: Date {
        didSet { persist(); scheduleRebuild() }
    }
    @Published var lastDoseSlot: MedSlot {
        didSet { persist(); scheduleRebuild() }
    }
    /// 提醒文案（系统闹钟标题、通知标题、App 内响铃页都用它）
    @Published var reminderText: String {
        didSet {
            let trimmed = reminderText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if reminderText != Self.defaultReminderText {
                    reminderText = Self.defaultReminderText
                }
                return
            }
            if trimmed.count > Self.reminderTextMaxLength {
                reminderText = String(trimmed.prefix(Self.reminderTextMaxLength))
                return
            }
            guard reminderText != oldValue else { return }
            persist()
            // 文案已写进系统闹钟，改完必须重建才会生效
            scheduleRebuild()
        }
    }
    @Published private(set) var isRunning: Bool

    // MARK: runtime state

    @Published private(set) var plan: [PlannedDose] = []
    @Published private(set) var isRinging = false
    @Published private(set) var ringingDose: PlannedDose?
    @Published private(set) var snoozedDose: PlannedDose?
    @Published private(set) var snoozeUntil: Date?
    @Published private(set) var scheduleDescription = ""
    @Published private(set) var errorMessage: String?
    /// 系统闹钟（AlarmKit）是否可用；不可用时退化为本地通知
    @Published private(set) var usesSystemAlarm = false
    /// 当前是否是手动测试触发的响铃（测试不写入服药记录）
    @Published private(set) var isTestRing = false
    /// 测试提醒实际挂在哪条通道上，直接显示给用户，便于判断锁屏会不会响
    @Published private(set) var testArmInfo = ""
    /// 「响铃排查」查询结果：当前所有已排定的提醒（系统闹钟 + 本地通知）
    @Published private(set) var scheduledItems: [ScheduledItem] = []
    /// 上次查询时间
    @Published private(set) var auditTime: Date?
    /// 系统里本 App 当前的闹钟总数（含未登记的旧版本残留）
    @Published private(set) var systemAlarmTotal = 0
    /// 其中未登记、来源不明的残留闹钟数量
    @Published private(set) var systemAlarmOrphans = 0
    /// 上次扫描系统闹钟的时间
    @Published private(set) var lastSystemScan: Date?

    private var records: [String: String] = [:]
    private var alarmIDs: [String: String] = [:]   // doseId -> AlarmKit UUID
    private var snoozeAlarmID: String?
    private var testAlarmID: String?
    /// 测试提醒的预定触发时刻；用于回到前台时判断是否已过点需要补响
    private var testFireDate: Date?
    private var monitor: Timer?
    private var player: AVAudioPlayer?
    private var rebuildTask: Task<Void, Never>?
    private var rebuildGeneration = 0

    private let defaults = UserDefaults.standard

    // MARK: init

    private init() {
        let interval = defaults.object(forKey: Keys.interval) as? Int ?? 2
        intervalHalfDays = min(14, max(1, interval))
        morningMinutes = defaults.object(forKey: Keys.morningMinutes) as? Int ?? 7 * 60 + 30
        eveningMinutes = defaults.object(forKey: Keys.eveningMinutes) as? Int ?? Self.defaultEveningMinutes
        lastDoseSlot = MedSlot(rawValue: defaults.string(forKey: Keys.lastDoseSlot) ?? "") ?? .evening
        let storedText = defaults.string(forKey: Keys.reminderText)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        reminderText = storedText.isEmpty ? Self.defaultReminderText : storedText

        if let stored = defaults.object(forKey: Keys.lastDoseDate) as? Date {
            lastDoseDate = stored
        } else {
            // 默认校准：昨天晚上（常见场景）
            var day = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
            day = Calendar.current.startOfDay(for: day)
            let m = Self.defaultEveningMinutes
            lastDoseDate = Calendar.current.date(
                byAdding: DateComponents(minute: m),
                to: day
            ) ?? day
        }

        isRunning = defaults.bool(forKey: Keys.isRunning)

        if let data = defaults.data(forKey: Keys.records),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            records = decoded
        }
        if let data = defaults.data(forKey: Keys.plan),
           let decoded = try? JSONDecoder().decode([PlannedDose].self, from: data) {
            plan = decoded
        }
        // 关键：恢复已排定系统闹钟的 ID 对照表。
        // 不恢复的话，重启后无法取消旧的 AlarmKit 闹钟，会出现「按旧时间乱响」的残留闹铃
        if let data = defaults.data(forKey: Keys.alarmIDs),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            alarmIDs = decoded
        }
        snoozeAlarmID = defaults.string(forKey: Keys.snoozeAlarmID)
        if let until = defaults.object(forKey: Keys.snoozeUntil) as? Date,
           let data = defaults.data(forKey: Keys.snoozeDose),
           let dose = try? JSONDecoder().decode(PlannedDose.self, from: data) {
            snoozedDose = dose
            snoozeUntil = until
        }
        pruneRecords()
    }

    // MARK: derived

    var isAlternating: Bool { intervalHalfDays % 2 == 1 }
    var isTwiceDaily: Bool { intervalHalfDays == 1 }

    var intervalText: String {
        let days = Double(intervalHalfDays) / 2
        return days.truncatingRemainder(dividingBy: 1) == 0
            ? String(Int(days))
            : String(format: "%.1f", days)
    }

    var intervalHint: String {
        if isTwiceDaily { return "每天 2 次 · 早晚各一次" }
        if isAlternating { return "每 \(intervalText) 天 1 次 · 早晚自动交替" }
        return "每 \(intervalText) 天 1 次 · 固定在\(lastDoseSlot.label)"
    }

    func anchor(for slot: MedSlot) -> (hour: Int, minute: Int) {
        let m = slot == .morning ? morningMinutes : eveningMinutes
        return (m / 60, m % 60)
    }

    func anchorDate(for slot: MedSlot, on day: Date = Date()) -> Date {
        let (h, m) = anchor(for: slot)
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: day)
        comps.hour = h
        comps.minute = m
        return Calendar.current.date(from: comps) ?? day
    }

    var missedDoses: [PlannedDose] {
        let now = Date()
        return plan.filter { $0.date <= now && records[$0.id] == nil }
    }

    var upcomingDoses: [PlannedDose] {
        let now = Date()
        return plan.filter { $0.date > now }
    }

    /// 下一个等待用户操作（已服用/跳过）的剂次，可能是刚过点的未记录剂次
    var nextActionable: PlannedDose? {
        plan.first { records[$0.id] == nil }
    }

    func action(for dose: PlannedDose) -> DoseAction? {
        records[dose.id].flatMap(DoseAction.init(rawValue:))
    }

    /// 下一次实际会响铃的剂次与时刻：稍后提醒生效时取稍后时间，否则取下一剂计划时间
    var nextReminder: (dose: PlannedDose, date: Date)? {
        if let dose = snoozedDose, let until = snoozeUntil,
           records[dose.id] == nil, until > Date() {
            return (dose, until)
        }
        guard let dose = nextActionable else { return nil }
        return (dose, dose.date)
    }

    // MARK: start / stop

    func start() async {
        errorMessage = nil
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            if !granted {
                errorMessage = "通知权限被拒绝，请到系统设置里允许「通知」"
            }
        } catch {
            errorMessage = "通知授权失败：\(error.localizedDescription)"
        }
        isRunning = true
        defaults.set(true, forKey: Keys.isRunning)
        scheduleRebuild()
    }

    func stop() async {
        rebuildTask?.cancel()
        rebuildTask = nil
        rebuildGeneration += 1
        await cancelAllScheduled()
        await cancelSnoozeReminder()
        await cancelTestReminder()
        monitor?.invalidate()
        monitor = nil
        stopRinging()
        clearSnooze()
        isRunning = false
        defaults.set(false, forKey: Keys.isRunning)
        // 停止后计划彻底清空，避免界面上还留着旧计划
        plan = []
        defaults.removeObject(forKey: Keys.plan)
        scheduleDescription = ""
        // 排查结果一并清空，停止后应为空
        scheduledItems = []
        auditTime = nil
        systemAlarmTotal = 0
        systemAlarmOrphans = 0
        lastSystemScan = nil
        testArmInfo = ""
    }

    func refreshOnActive() async {
        await resumeTestIfNeeded()
        guard isRunning else { return }
        startMonitor()
        let futureUnrecorded = upcomingDoses.filter { records[$0.id] == nil }.count
        if futureUnrecorded < 16 {
            scheduleRebuild()
        }
        if let until = snoozeUntil, until > Date() {
            await scheduleSnoozeReminder()
        }
        evaluateRinging()
    }

    // MARK: scheduling core

    /// 由上一剂推导下一剂：非整天间隔时早晚交替，钟点取对应锚点时间
    private func nextDose(after prev: PlannedDose) -> PlannedDose {
        let slot: MedSlot = isAlternating ? prev.slot.flipped() : prev.slot
        let nominal = prev.date.addingTimeInterval(Double(intervalHalfDays) * 12 * 3600)
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: nominal)
        let (h, m) = anchor(for: slot)
        comps.hour = h
        comps.minute = m
        let date = Calendar.current.date(from: comps) ?? nominal
        return PlannedDose(date: date, slot: slot)
    }

    func buildUpcoming(count: Int) -> [PlannedDose] {
        var result: [PlannedDose] = []
        var current = PlannedDose(date: lastDoseDate, slot: lastDoseSlot)
        var steps = 0
        let now = Date()
        while result.count < count && steps < 500 {
            steps += 1
            let next = nextDose(after: current)
            current = next
            if next.date > now { result.append(next) }
        }
        return result
    }

    private func scheduleRebuild() {
        guard isRunning else { return }
        rebuildGeneration += 1
        let generation = rebuildGeneration
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            await self?.rebuild(generation: generation)
        }
    }

    private func rebuild(generation: Int) async {
        let upcoming = buildUpcoming(count: Self.preScheduleCount)
        plan = upcoming
        defaults.set(encode(upcoming), forKey: Keys.plan)

        var usedSystem = false
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            do {
                let state = try await AlarmManager.shared.requestAuthorization()
                usedSystem = (state == .authorized)
            } catch {
                usedSystem = false
            }
        }
        #endif
        guard generation == rebuildGeneration, !Task.isCancelled else { return }

        usesSystemAlarm = usedSystem
        scheduleDescription = usedSystem
            ? "系统闹钟 · 可穿透静音与专注模式"
            : "本地通知 · 静音模式下可能没有声音"

        await scheduleAll(upcoming)
        guard generation == rebuildGeneration, !Task.isCancelled else { return }

        // 重建会清空全部已排定提醒，稍后提醒需要重新挂回
        await scheduleSnoozeReminder()
        guard generation == rebuildGeneration, !Task.isCancelled else { return }

        startMonitor()
        evaluateRinging()
    }

    /// 先清空全部已排定提醒，再逐剂重新排定，保证与当前计划严格一致
    private func scheduleAll(_ doses: [PlannedDose]) async {
        await cancelAllScheduled()

        if usesSystemAlarm {
            #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                let manager = AlarmManager.shared
                for dose in doses {
                    do {
                        let uuid = try await scheduleAlarmKit(dose, at: dose.date, manager: manager)
                        alarmIDs[dose.id] = uuid.uuidString
                    } catch {
                        // 单剂排定失败 → 该剂退化为本地通知，绝不静默丢弃
                        await addNotification(for: dose)
                    }
                }
            }
            #endif
        } else {
            for dose in doses {
                await addNotification(for: dose)
            }
        }

        defaults.set(encode(alarmIDs), forKey: Keys.alarmIDs)
    }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private func scheduleAlarmKit(_ dose: PlannedDose, at date: Date, manager: AlarmManager) async throws -> UUID {
        let alert = AlarmPresentation.Alert(
            title: LocalizedStringResource(stringLiteral: reminderText),
            stopButton: AlarmButton(
                text: "知道了",
                textColor: .white,
                systemImageName: "pills.fill"
            )
        )

        let attributes = AlarmAttributes<AlarmMetadataPayload>(
            presentation: AlarmPresentation(alert: alert, countdown: nil, paused: nil),
            metadata: AlarmMetadataPayload(),
            tintColor: .orange
        )

        let configuration = AlarmManager.AlarmConfiguration(
            countdownDuration: nil,
            schedule: .fixed(date),
            attributes: attributes,
            stopIntent: nil,
            secondaryIntent: nil,
            sound: .default
        )

        let id = UUID()
        _ = try await manager.schedule(id: id, configuration: configuration)
        return id
    }

    /// App 已在前台自行响铃时，撤掉这一剂的系统闹钟，避免两路声音叠加
    @available(iOS 26.0, *)
    private func cancelSystemAlarm(for dose: PlannedDose) async {
        guard let uuidStr = alarmIDs[dose.id], let uuid = UUID(uuidString: uuidStr) else { return }
        try? await AlarmManager.shared.cancel(id: uuid)
        alarmIDs[dose.id] = nil
        defaults.set(encode(alarmIDs), forKey: Keys.alarmIDs)
    }

    /// 测试提醒的系统闹钟：10 秒后触发，锁屏也全屏弹出
    @available(iOS 26.0, *)
    private func scheduleTestAlarmKit(at date: Date) async throws -> UUID {
        let alert = AlarmPresentation.Alert(
            title: "测试提醒",
            stopButton: AlarmButton(
                text: "知道了",
                textColor: .white,
                systemImageName: "pills.fill"
            )
        )
        let attributes = AlarmAttributes<AlarmMetadataPayload>(
            presentation: AlarmPresentation(alert: alert, countdown: nil, paused: nil),
            metadata: AlarmMetadataPayload(),
            tintColor: .orange
        )
        let configuration = AlarmManager.AlarmConfiguration(
            countdownDuration: nil,
            schedule: .fixed(date),
            attributes: attributes,
            stopIntent: nil,
            secondaryIntent: nil,
            sound: .default
        )
        let id = UUID()
        _ = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
        return id
    }
    #endif

    private func addNotification(for dose: PlannedDose) async {
        let interval = dose.date.timeIntervalSinceNow
        guard interval > 0.5 else { return }
        let content = UNMutableNotificationContent()
        content.title = reminderText
        content.body = "\(Self.dateText(dose.date)) \(Self.timeText(dose.date)) · \(dose.slot.label)剂"
        content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: Self.notificationSound))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let request = UNNotificationRequest(identifier: "med.\(dose.id)", content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    // MARK: snooze（稍后提醒）

    /// 稍后提醒：不记录本剂，10 分钟后再次响铃
    func snooze(_ dose: PlannedDose) async {
        snoozedDose = dose
        snoozeUntil = Date().addingTimeInterval(Self.snoozeDuration)
        persistSnooze()
        stopRinging()
        await scheduleSnoozeReminder()
    }

    private func scheduleSnoozeReminder() async {
        await cancelSnoozeReminder()
        guard isRunning,
              let dose = snoozedDose,
              let until = snoozeUntil,
              until.timeIntervalSinceNow > 0.5,
              records[dose.id] == nil else { return }

        if usesSystemAlarm {
            #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                do {
                    let uuid = try await scheduleAlarmKit(dose, at: until, manager: AlarmManager.shared)
                    snoozeAlarmID = uuid.uuidString
                    return
                } catch {
                    // 系统闹钟排定失败 → 退化为本地通知
                }
            }
            #endif
        }

        let content = UNMutableNotificationContent()
        content.title = reminderText
        content.body = "\(Self.dateText(dose.date)) \(Self.timeText(dose.date)) · \(dose.slot.label)剂 尚未记录"
        content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: Self.notificationSound))
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(1, until.timeIntervalSinceNow),
            repeats: false
        )
        let request = UNNotificationRequest(
            identifier: Self.snoozeNotificationID,
            content: content,
            trigger: trigger
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func cancelSnoozeReminder() async {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [Self.snoozeNotificationID])
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            if let id = snoozeAlarmID, let uuid = UUID(uuidString: id) {
                try? await AlarmManager.shared.cancel(id: uuid)
            }
        }
        #endif
        snoozeAlarmID = nil
        persistSnooze()
    }

    private func clearSnooze() {
        snoozedDose = nil
        snoozeUntil = nil
        snoozeAlarmID = nil
        persistSnooze()
    }

    private func persistSnooze() {
        defaults.set(snoozeUntil, forKey: Keys.snoozeUntil)
        if let id = snoozeAlarmID {
            defaults.set(id, forKey: Keys.snoozeAlarmID)
        } else {
            defaults.removeObject(forKey: Keys.snoozeAlarmID)
        }
        if let dose = snoozedDose, let data = encode(dose) {
            defaults.set(data, forKey: Keys.snoozeDose)
        } else {
            defaults.removeObject(forKey: Keys.snoozeDose)
        }
    }

    private func cancelAllScheduled() async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let medIds = pending.map(\.identifier).filter { $0.hasPrefix("med.") }
        if !medIds.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: medIds)
        }
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            // 先按登记表逐个取消
            for uuidStr in alarmIDs.values {
                if let uuid = UUID(uuidString: uuidStr) {
                    try? await AlarmManager.shared.cancel(id: uuid)
                }
            }
            // 再枚举系统里本 App 的全部闹钟一并取消：
            // 旧版本遗留、登记表丢失的闹钟只能靠枚举才找得到
            for alarm in (try? AlarmManager.shared.alarms) ?? [] {
                try? await AlarmManager.shared.cancel(id: alarm.id)
            }
        }
        #endif
        alarmIDs = [:]
        defaults.removeObject(forKey: Keys.alarmIDs)
        systemAlarmTotal = 0
        systemAlarmOrphans = 0
    }

    // MARK: 系统闹钟扫描（清理旧版本残留）

    /// 本 App 自己登记过的闹钟 ID
    private var trackedAlarmIDs: Set<String> {
        var set = Set(alarmIDs.values)
        if let id = snoozeAlarmID { set.insert(id) }
        if let id = testAlarmID { set.insert(id) }
        return set
    }

    /// 扫描系统里本 App 的全部闹钟，统计未登记（旧版本遗留）的数量
    func scanSystemAlarms() {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let all = (try? AlarmManager.shared.alarms) ?? []
            let tracked = trackedAlarmIDs
            systemAlarmTotal = all.count
            systemAlarmOrphans = all.filter { !tracked.contains($0.id.uuidString) }.count
            lastSystemScan = Date()
            return
        }
        #endif
        systemAlarmTotal = 0
        systemAlarmOrphans = 0
        lastSystemScan = Date()
    }

    /// 只取消未登记的旧版本残留闹钟，保留当前正常排期
    func cancelOrphanSystemAlarms() async {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let tracked = trackedAlarmIDs
            for alarm in (try? AlarmManager.shared.alarms) ?? []
            where !tracked.contains(alarm.id.uuidString) {
                try? await AlarmManager.shared.cancel(id: alarm.id)
            }
        }
        #endif
        scanSystemAlarms()
        await auditScheduledReminders()
    }

    // MARK: 响铃排查（查询已排定的提醒）

    /// 查询当前实际已排定的全部提醒：已知的系统闹钟 + 待触发的本地通知。
    /// 用来回答「为什么响铃」：把每个会响的时刻、通道列出来对照。
    func auditScheduledReminders() async {
        var items: [ScheduledItem] = []
        let now = Date()

        // 1. 已知的系统闹钟（AlarmKit，按剂次 ID 对照计划时间）
        for (doseId, _) in alarmIDs {
            if let dose = plannedDose(from: doseId) {
                items.append(ScheduledItem(
                    id: "sys-\(doseId)",
                    kind: .system,
                    title: "\(reminderText) · \(dose.slot.label)剂",
                    date: dose.date
                ))
            }
        }
        if snoozeAlarmID != nil, let dose = snoozedDose, let until = snoozeUntil {
            items.append(ScheduledItem(
                id: "sys-snooze",
                kind: .snooze,
                title: "稍后提醒 · \(dose.slot.label)剂",
                date: until
            ))
        }
        if testAlarmID != nil, let fire = testFireDate {
            items.append(ScheduledItem(id: "sys-test", kind: .test, title: "测试提醒", date: fire))
        }

        // 2. 待触发的本地通知（含系统闹钟失败后退化为通知的那部分）
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        for req in pending {
            guard let trigger = req.trigger as? UNTimeIntervalNotificationTrigger else { continue }
            let fire = now.addingTimeInterval(trigger.timeInterval)
            let kind: ScheduledItem.Kind
            if req.identifier == Self.snoozeNotificationID {
                kind = .snooze
            } else if req.identifier == Self.testNotificationID {
                kind = .test
            } else if req.identifier.hasPrefix("med.") {
                kind = .notification
            } else {
                continue
            }
            items.append(ScheduledItem(
                id: "ntf-\(req.identifier)",
                kind: kind,
                title: req.content.title,
                date: fire
            ))
        }

        items.sort { $0.date < $1.date }
        scheduledItems = items
        auditTime = now
        scanSystemAlarms()
    }

    /// 一键清除全部已排定的提醒（系统闹钟 + 本地通知 + 稍后提醒 + 测试），
    /// 然后按当前设置重新排定。用于清理历史残留的「乱响」闹钟。
    func purgeAndRebuild() async {
        rebuildTask?.cancel()
        rebuildTask = nil
        rebuildGeneration += 1
        await cancelAllScheduled()
        await cancelSnoozeReminder()
        await cancelTestReminder()
        clearSnooze()
        scheduledItems = []
        auditTime = nil
        scheduleRebuild()
    }

    /// 从剂次 ID（"epoch-slot"）反查剂次；优先用内存里的 plan
    private func plannedDose(from doseId: String) -> PlannedDose? {
        if let dose = plan.first(where: { $0.id == doseId }) { return dose }
        let parts = doseId.split(separator: "-")
        guard parts.count == 2,
              let epoch = Double(parts[0]),
              let slot = MedSlot(rawValue: String(parts[1])) else { return nil }
        return PlannedDose(date: Date(timeIntervalSince1970: epoch), slot: slot)
    }

    // MARK: record

    func record(_ dose: PlannedDose, action: DoseAction) async {
        records[dose.id] = action.rawValue
        pruneRecords()
        persistRecords()
        stopRinging()
        if snoozedDose?.id == dose.id {
            await cancelSnoozeReminder()
            clearSnooze()
        }
        lastDoseDate = dose.date
        lastDoseSlot = dose.slot
    }

    // MARK: in-app ringing

    func startMonitorIfNeeded() {
        guard isRunning else { return }
        startMonitor()
        evaluateRinging()
    }

    private func startMonitor() {
        monitor?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateRinging()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        monitor = timer
    }

    /// 到点响铃判定：App 在前台跨过剂次时间，或刚打开 App 且剂次在 2 小时内过点且未记录。
    /// 前台一律由 App 自己全屏响铃并播放声音（系统闹钟只在 App 不在前台时接管），
    /// 避免「系统闹钟没弹出来就彻底没提醒」这种致命空档。
    func evaluateRinging() {
        guard isRunning, !isRinging else { return }
        let now = Date()

        // 稍后提醒：等待期内不响铃；到点后再次响铃（同一剂次，仍未记录）
        if let dose = snoozedDose, let until = snoozeUntil, records[dose.id] == nil {
            if now < until { return }
            if now.timeIntervalSince(until) <= Self.activeRingGrace {
                startRinging(dose)
                return
            }
            clearSnooze()
        }

        guard let dose = plan.first(where: {
            records[$0.id] == nil
                && now >= $0.date
                && now.timeIntervalSince($0.date) <= Self.activeRingGrace
        }) else { return }

        startRinging(dose)
    }

    private func startRinging(_ dose: PlannedDose) {
        guard !isRinging else { return }
        isRinging = true
        ringingDose = dose

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.duckOthers])
        try? session.setActive(true)

        if let url = Bundle.main.url(forResource: "alarm", withExtension: "wav") {
            player = try? AVAudioPlayer(contentsOf: url)
            player?.numberOfLoops = -1
            player?.volume = 1
            player?.play()
        }

        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()

        #if canImport(AlarmKit)
        if #available(iOS 26.0, *), usesSystemAlarm, !isTestRing {
            Task { await cancelSystemAlarm(for: dose) }
        }
        #endif
    }

    private func stopRinging() {
        player?.stop()
        player = nil
        isRinging = false
        ringingDose = nil
        isTestRing = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 测试提醒（不写入服药记录）

    /// 手动测试：立即进入全屏响铃，用于验证提醒页面与声音
    func startTestRinging() {
        guard !isRinging else { return }
        isTestRing = true
        startRinging(PlannedDose(date: Date(), slot: .morning))
    }

    func endTestRinging() {
        stopRinging()
    }

    // MARK: 测试提醒（锁屏 / 后台同样生效）

    /// 排定 10 秒后的测试提醒。
    /// App 在前台时由界面倒数计时器接管全屏响铃；锁屏或退到后台时由系统闹钟接管，
    /// 系统闹钟不可用则退化为本地通知（带 28 秒提示音），确保任何状态下都真的会响。
    func armTestReminder() async {
        await cancelTestReminder()
        let fire = Date().addingTimeInterval(Self.testDelay)
        testFireDate = fire
        defaults.set(fire, forKey: Keys.testFireDate)
        testArmInfo = ""

        var scheduledBySystem = false
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            do {
                // 关键：测试必须自己申请闹钟权限，不再依赖「是否已启动提醒」，
                // 否则权限没拿到时锁屏不会有任何动静
                let state = try await AlarmManager.shared.requestAuthorization()
                if state == .authorized {
                    let uuid = try await scheduleTestAlarmKit(at: fire)
                    testAlarmID = uuid.uuidString
                    defaults.set(uuid.uuidString, forKey: Keys.testAlarmID)
                    usesSystemAlarm = true
                    scheduledBySystem = true
                    testArmInfo = "已排定系统闹钟 · 锁屏也会全屏响铃"
                } else {
                    testArmInfo = "未获得闹钟权限 · 只能用本地通知"
                }
            } catch {
                testArmInfo = "系统闹钟排定失败 · 改用本地通知"
            }
        } else {
            testArmInfo = "系统低于 iOS 26 · 只能用本地通知"
        }
        #else
        testArmInfo = "此构建不含闹钟能力 · 只能用本地通知"
        #endif

        guard !scheduledBySystem else { return }

        // 退化为本地通知：同样要确保通知权限已拿到，否则锁屏也不会响
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else {
            testArmInfo += " · 通知权限未开启"
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "测试提醒"
        content.body = "这是一次测试，不会写入服药记录"
        content.sound = UNNotificationSound(
            named: UNNotificationSoundName(rawValue: Self.notificationSound)
        )
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: Self.testDelay, repeats: false)
        let request = UNNotificationRequest(
            identifier: Self.testNotificationID,
            content: content,
            trigger: trigger
        )
        try? await UNUserNotificationCenter.current().add(request)
        testArmInfo = "已排定本地通知 · 静音模式下可能没有声音"
    }

    func cancelTestReminder() async {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [Self.testNotificationID])
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            if let stored = testAlarmID ?? defaults.string(forKey: Keys.testAlarmID),
               let uuid = UUID(uuidString: stored) {
                try? await AlarmManager.shared.cancel(id: uuid)
            }
        }
        #endif
        testAlarmID = nil
        testFireDate = nil
        defaults.removeObject(forKey: Keys.testAlarmID)
        defaults.removeObject(forKey: Keys.testFireDate)
    }

    /// 测试提醒已在锁屏/后台触发 → 用户点通知或回到 App 时进入全屏测试响铃
    func fireTestReminder() async {
        await cancelTestReminder()
        startTestRinging()
    }

    /// 回到前台补响：测试提醒已在后台过点且未处理
    private func resumeTestIfNeeded() async {
        let fire = testFireDate ?? (defaults.object(forKey: Keys.testFireDate) as? Date)
        guard let fire else { return }
        let elapsed = Date().timeIntervalSince(fire)
        guard elapsed >= 0 else { return }
        guard elapsed <= 300 else {
            await cancelTestReminder()
            return
        }
        // 系统闹钟已经负责过锁屏响铃，回到前台不再重放，避免重复打扰
        if testAlarmID != nil || defaults.string(forKey: Keys.testAlarmID) != nil {
            await cancelTestReminder()
            return
        }
        await fireTestReminder()
    }

    // MARK: persistence helpers

    private func persist() {
        defaults.set(intervalHalfDays, forKey: Keys.interval)
        defaults.set(morningMinutes, forKey: Keys.morningMinutes)
        defaults.set(eveningMinutes, forKey: Keys.eveningMinutes)
        defaults.set(lastDoseDate, forKey: Keys.lastDoseDate)
        defaults.set(lastDoseSlot.rawValue, forKey: Keys.lastDoseSlot)
        defaults.set(reminderText, forKey: Keys.reminderText)
    }

    private func persistRecords() {
        defaults.set(encode(records), forKey: Keys.records)
    }

    private func pruneRecords() {
        let cutoff = Date().addingTimeInterval(-Self.recordRetention)
        records = records.filter { key, _ in
            guard let epoch = key.split(separator: "-").first, let t = Double(epoch) else { return false }
            return Date(timeIntervalSince1970: t) > cutoff
        }
    }

    private func encode<T: Encodable>(_ value: T) -> Data? {
        try? JSONEncoder().encode(value)
    }

    // MARK: formatting

    static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f.string(from: date)
    }

    static func timeText(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    static func weekdayText(_ date: Date) -> String {
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let index = Calendar.current.component(.weekday, from: date) - 1
        return names[index]
    }
}
