import Foundation
import Testing
import MindoraCore

@Suite("Reminders in the notch calendar")
struct ReminderItemTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    @Test func overdueMeansOpenAndDueBeforeThatDay() {
        let today = Date(timeIntervalSince1970: 1_797_465_600)  // 2026-12-17 00:00 UTC
        let yesterday = ReminderItem(id: "a", title: "Pay rent", due: today.addingTimeInterval(-3_600))
        let later = ReminderItem(id: "b", title: "Call Priya", due: today.addingTimeInterval(36_000))
        var done = yesterday
        done.isCompleted = true
        #expect(yesterday.isOverdue(on: today, calendar: calendar))
        #expect(!later.isOverdue(on: today, calendar: calendar))
        #expect(!done.isOverdue(on: today, calendar: calendar), "a ticked reminder is never overdue")
        #expect(!ReminderItem(id: "c", title: "Someday", due: nil).isOverdue(on: today, calendar: calendar))
    }

    @Test func providersWithoutRemindersStayEmpty() async {
        struct EventsOnly: CalendarProvider {
            func events(from start: Date, to end: Date) async -> [CalendarEvent] { [] }
        }
        let provider = EventsOnly()
        #expect(await provider.reminders(from: .now, to: .now, overdue: true).isEmpty)
        #expect(await provider.setReminder("x", completed: true) == false)
        #expect(provider.remindersAllowed == false)
    }
}
