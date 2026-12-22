import Foundation
import Testing

@testable import MindoraCore

/// N3: what the hub shows of your calendars and reminders.
@Suite struct CalendarFilterTests {
    private func event(_ id: String, calendar: String?) -> CalendarEvent {
        var event = CalendarEvent(id: id, title: id, start: Date(), end: Date().addingTimeInterval(600))
        event.calendarID = calendar
        return event
    }

    @Test func hiddenCalendarsLeaveTheHub() {
        let events = [event("a", calendar: "home"), event("b", calendar: "holidays"), event("c", calendar: nil)]
        #expect(CalendarFilter.visible(events, hidden: ["holidays"]).map(\.id) == ["a", "c"])
        #expect(CalendarFilter.visible(events, hidden: []).count == 3)
    }

    @Test func hiddenListsLeaveTheHub() {
        var groceries = ReminderItem(id: "1", title: "Milk", due: Date())
        groceries.listID = "groceries"
        var work = ReminderItem(id: "2", title: "Ship", due: Date())
        work.listID = "work"
        #expect(CalendarFilter.visible([groceries, work], hidden: ["groceries"]).map(\.id) == ["2"])
    }

    @Test func calendarsAreGroupedByAccount() {
        let calendars = [
            CalendarInfo(id: "1", title: "Work", account: "iCloud", kind: .events),
            CalendarInfo(id: "2", title: "Birthdays", account: "Other", kind: .events),
            CalendarInfo(id: "3", title: "Home", account: "iCloud", kind: .events),
        ]
        let groups = CalendarFilter.grouped(calendars)
        #expect(groups.map(\.account) == ["iCloud", "Other"])
        #expect(groups[0].calendars.map(\.title) == ["Home", "Work"])
    }

    @Test func settingsDefaultAndRoundTrip() throws {
        let empty = try JSONDecoder().decode(MindoraConfig.self, from: Data("{}".utf8))
        #expect(empty.shell.artVisualizer && empty.shell.artTint && empty.shell.artSeekBar)
        #expect(empty.shell.hiddenCalendars.isEmpty)
        #expect(empty.shell.pillStyle == .blackToGlass)
        var config = MindoraConfig()
        config.shell.hiddenCalendars = ["holidays"]
        config.shell.artTint = false
        config.shell.pillStyle = .tinted
        let again = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(again.shell.hiddenCalendars == ["holidays"])
        #expect(!again.shell.artTint)
        #expect(again.shell.pillStyle == .tinted)
    }
}

@Suite struct ShelfDragOutTests {
    @Test func movesByDefaultAndKeepsTheChoice() throws {
        let empty = try JSONDecoder().decode(MindoraConfig.self, from: Data("{}".utf8))
        #expect(empty.shell.shelfDragOut == .move)
        var config = MindoraConfig()
        config.shell.shelfDragOut = .copy
        let again = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(again.shell.shelfDragOut == .copy)
    }

    @Test func anUnknownValueFallsBackToMove() throws {
        let odd = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"shell":{"shelfDragOut":"teleport"}}"#.utf8))
        #expect(odd.shell.shelfDragOut == .move)
        #expect(ShelfDragOut.allCases.map(\.displayName) == ["Move", "Copy"])
    }
}
