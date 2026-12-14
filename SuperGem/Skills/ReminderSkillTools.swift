import EventKit
import Foundation

@MainActor
final class ReminderSkillTools {
    nonisolated static let listDefinition = NativeSkillDefinition(
        owner: "reminders",
        spec: NativeSkillTools.spec("reminder_list", "Показать напоминания SuperGem.", needsMessageTimes: true),
        title: "Список напоминаний", network: false, privateRead: true, mutates: false
    )
    nonisolated static let addDefinition = NativeSkillDefinition(
        owner: "reminders",
        spec: NativeSkillTools.spec("reminder_add", "Создать напоминание. Срок в ISO 8601 с часовым поясом.",
            ["title"], optional: ["due_at", "notes"], needsMessageTimes: true),
        title: "Создать напоминание", network: false, privateRead: false, mutates: true
    )
    nonisolated static let editDefinition = NativeSkillDefinition(
        owner: "reminders",
        spec: NativeSkillTools.spec("reminder_edit", "Изменить напоминание SuperGem по ID. Пустой срок убирает дату.",
            ["id"], optional: ["title", "due_at", "notes", "completed"], typed: ["completed": "boolean"], needsMessageTimes: true),
        title: "Изменить напоминание", network: false, privateRead: true, mutates: true
    )

    private let defaults: UserDefaults
    private lazy var reminderStore = EKEventStore()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func list() async throws -> SkillToolOutput {
        try await ensureReminderAccess()
        try Task.checkCancellation()
        let items = reminderIDs.compactMap { reminderStore.calendarItem(withIdentifier: $0) as? EKReminder }
            .sorted { ($0.dueDateComponents?.date ?? .distantFuture) < ($1.dueDateComponents?.date ?? .distantFuture) }
        return SkillToolOutput(text: try toolJSON(items.map(reminderResult)))
    }

    private var reminderIDs: [String] {
        defaults.stringArray(forKey: "tools.reminders.ids") ?? []
    }

    private func ensureReminderAccess() async throws {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .fullAccess { return }
        if status == .notDetermined, (try await reminderStore.requestFullAccessToReminders()) { return }
        throw SuperGemError("Разрешите SuperGem доступ к напоминаниям в настройках iPhone.")
    }

    func save(isNew: Bool, args: [String: Any]) async throws -> SkillToolOutput {
        let title: String?
        if isNew || args["title"] != nil {
            title = try NativeSkillTools.requiredText(args["title"], field: "название")
        } else {
            title = nil
        }
        let dueInput = args["due_at"] as? String
        let dateFormat = ISO8601DateFormatter()
        let date: Date?
        if let dueInput, !dueInput.isEmpty {
            dateFormat.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fractional = dateFormat.date(from: dueInput)
            dateFormat.formatOptions = [.withInternetDateTime]
            guard let parsed = fractional ?? dateFormat.date(from: dueInput) else {
                throw SuperGemError("Укажите срок в ISO 8601 с часовым поясом.")
            }
            date = parsed
        } else {
            date = nil
        }
        let editID = try isNew ? nil : NativeSkillTools.requiredText(args["id"], field: "ID")
        if let editID, !reminderIDs.contains(editID) {
            throw SuperGemError("Напоминание SuperGem не найдено.")
        }
        try await ensureReminderAccess()
        try Task.checkCancellation()
        let reminder: EKReminder
        if let editID {
            guard let item = reminderStore.calendarItem(withIdentifier: editID) as? EKReminder else {
                throw SuperGemError("Напоминание SuperGem не найдено.")
            }
            reminder = item
        } else {
            guard let calendar = reminderStore.defaultCalendarForNewReminders() else {
                throw SuperGemError("В приложении «Напоминания» нет доступного списка.")
            }
            reminder = EKReminder(eventStore: reminderStore)
            reminder.calendar = calendar
        }
        if let title { reminder.title = title }
        if let notes = args["notes"] as? String { reminder.notes = notes.isEmpty ? nil : notes }
        if let completed = args["completed"] as? Bool { reminder.isCompleted = completed }
        if dueInput != nil {
            let calendar = Calendar.current
            reminder.dueDateComponents = date.map {
                calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: $0)
            }
            reminder.alarms = date.map { [EKAlarm(absoluteDate: $0)] }
        }
        try reminderStore.save(reminder, commit: true)
        if isNew {
            defaults.set(reminderIDs + [reminder.calendarItemIdentifier], forKey: "tools.reminders.ids")
        }
        return SkillToolOutput(text: try toolJSON(reminderResult(reminder)))
    }

    private func reminderResult(_ reminder: EKReminder) -> [String: Any] {
        var result: [String: Any] = [
            "id": reminder.calendarItemIdentifier, "title": reminder.title ?? "",
            "completed": reminder.isCompleted
        ]
        if let date = reminder.dueDateComponents?.date {
            result["due_at"] = ISO8601DateFormatter().string(from: date)
        }
        if let notes = reminder.notes { result["notes"] = notes }
        return result
    }
}
