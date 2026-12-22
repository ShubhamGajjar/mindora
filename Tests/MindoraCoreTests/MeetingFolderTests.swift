import Foundation
import GRDB
import Testing
@testable import MindoraCore

/// Meeting folders: the v11 migration, the store's folder operations, the library's folder
/// filter, the sample store and the MCP folder tools.
@Suite struct MeetingFolderTests {
    let start = Date(timeIntervalSince1970: 1_797_400_000)

    func meeting(_ id: String, minutesAgo: Double = 0, status: StoredMeeting.Status = .summarized) -> StoredMeeting {
        StoredMeeting(id: id, app: "teams", title: id, start: start.addingTimeInterval(-minutesAgo * 60), status: status, folder: "/tmp/\(id)")
    }

    // MARK: Store

    @Test func migrationAddsTheFolderTableAndColumn() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-folders-\(UUID().uuidString)/mindora.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try store.writer.read { db in
            #expect(try db.tableExists("meetingFolder"))
            let folderColumns = Set(try db.columns(in: "meetingFolder").map(\.name))
            #expect(folderColumns == ["id", "name", "createdAt", "sortOrder"])
            #expect(try db.columns(in: "meeting").contains { $0.name == "folderId" })
        }
        // Opening it again runs nothing twice.
        _ = try Store(url: url)
    }

    @Test func folderNamesAreUniqueIgnoringCase() async throws {
        let store = try Store.inMemory()
        let archive = try await store.createMeetingFolder(named: "Archive")
        let other = try await store.createMeetingFolder(named: "Other")
        await #expect(throws: MeetingFolderError.duplicateName("archive")) { try await store.createMeetingFolder(named: "archive") }
        await #expect(throws: MeetingFolderError.duplicateName("ARCHIVE")) { try await store.renameMeetingFolder(other.id, to: "ARCHIVE") }
        // Renaming a folder to its own name in another case is fine.
        try await store.renameMeetingFolder(archive.id, to: "ARCHIVE")
    }

    @Test func trashedAndRecordingMeetingsAreNotInAFolderList() async throws {
        let store = try Store.inMemory()
        try await store.save(meeting("kept"))
        var trashed = meeting("trashed")
        trashed.trashedAt = start
        try await store.save(trashed)
        try await store.save(meeting("live", status: .recording))
        let folder = try await store.createMeetingFolder(named: "Clients")
        try await store.moveMeetings(["kept", "trashed", "live"], toFolder: folder.id)
        #expect(try await store.meetingFolderIDs() == ["kept": folder.id])
    }

    @Test func createRenameMoveAndDelete() async throws {
        let store = try Store.inMemory()
        for (index, id) in ["a", "b", "c"].enumerated() { try await store.save(meeting(id, minutesAgo: Double(index))) }

        let work = try await store.createMeetingFolder(named: "  Work  ")
        let home = try await store.createMeetingFolder(named: "Home")
        #expect(work.name == "Work")
        #expect(home.sortOrder == work.sortOrder + 1)
        await #expect(throws: MeetingFolderError.emptyName) { try await store.createMeetingFolder(named: "   ") }

        try await store.moveMeetings(["a", "b", "nope"], toFolder: work.id)
        try await store.moveMeetings(["c"], toFolder: home.id)
        var folders = try await store.meetingFolders()
        #expect(folders.map(\.folder.name) == ["Work", "Home"])
        #expect(folders.map(\.count) == [2, 1])
        #expect(try await store.folderID(ofMeeting: "a") == work.id)
        await #expect(throws: MeetingFolderError.notFound) { try await store.moveMeetings(["a"], toFolder: "fld_missing") }

        // Saving a meeting again (a summary, a rename) keeps its folder.
        var a = try #require(try await store.meeting(id: "a"))
        a.title = "Renamed"
        try await store.save(a)
        #expect(try await store.folderID(ofMeeting: "a") == work.id)

        try await store.renameMeetingFolder(work.id, to: "Clients")
        #expect(try await store.meetingFolder(id: work.id)?.name == "Clients")
        await #expect(throws: MeetingFolderError.emptyName) { try await store.renameMeetingFolder(work.id, to: "") }
        await #expect(throws: MeetingFolderError.notFound) { try await store.renameMeetingFolder("fld_missing", to: "X") }

        try await store.moveMeetings(["b"], toFolder: nil)
        #expect(try await store.folderID(ofMeeting: "b") == nil)

        // Deleting a folder never deletes its meetings.
        try await store.deleteMeetingFolder(work.id)
        #expect(try await store.meeting(id: "a") != nil)
        #expect(try await store.folderID(ofMeeting: "a") == nil)
        folders = try await store.meetingFolders()
        #expect(folders.map(\.folder.id) == [home.id])
        await #expect(throws: MeetingFolderError.notFound) { try await store.deleteMeetingFolder(work.id) }
    }

    @Test func countsLeaveOutTheTrashAndRecordings() async throws {
        let store = try Store.inMemory()
        try await store.save(meeting("a"))
        try await store.save(meeting("rec", status: .recording))
        var trashed = meeting("old")
        trashed.trashedAt = start
        try await store.save(trashed)
        let folder = try await store.createMeetingFolder(named: "Work")
        try await store.moveMeetings(["a", "rec", "old"], toFolder: folder.id)
        #expect(try await store.meetingFolders().first?.count == 1)
    }

    // MARK: Library

    @Test func libraryFiltersByFolderAndReportsChanges() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let library = StoredMeetingLibrary(service: fixture.service)
        var changes = library.changes().makeAsyncIterator()

        let folder = try await library.createFolder(named: "Hiring")
        _ = await changes.next()
        try await library.moveMeetings([fixture.hiringID], toFolder: folder.id)
        _ = await changes.next()

        #expect(try await library.folders().map(\.meetingCount) == [1])
        let filed = try await library.meetings(matching: MeetingQuery(folderID: folder.id))
        #expect(filed.map(\.id) == [fixture.hiringID])
        #expect(filed.first?.folderID == folder.id)
        #expect(try await library.meetings(matching: MeetingQuery()).count == 2)
        // Transcript search respects the folder too.
        #expect(try await library.meetings(matching: MeetingQuery(text: "load test", folderID: folder.id)).isEmpty)
        #expect(try await library.meeting(id: fixture.hiringID)?.overview.folderID == folder.id)

        try await library.renameFolder(folder.id, to: "Recruiting")
        _ = await changes.next()
        #expect(try await library.folders().first?.name == "Recruiting")
        try await library.deleteFolder(folder.id)
        #expect(try await library.folders().isEmpty)
        #expect(try await library.meetings(matching: MeetingQuery()).allSatisfy { $0.folderID == nil })
    }

    // MARK: Sample store

    @Test func sampleStoreFilesMeetings() async throws {
        let store = SampleMeetingStore(lineInterval: .seconds(3_600), clock: { Date(timeIntervalSince1970: 1_797_400_000) })
        let all = try await store.meetings(matching: MeetingQuery())
        let folder = try await store.createFolder(named: "Work")
        try await store.moveMeetings(Array(all.prefix(2).map(\.id)), toFolder: folder.id)
        #expect(try await store.folders().first?.meetingCount == 2)
        #expect(try await store.meetings(matching: MeetingQuery(folderID: folder.id)).count == 2)
        await #expect(throws: MeetingFolderError.emptyName) { try await store.renameFolder(folder.id, to: " ") }
        try await store.deleteFolder(folder.id)
        #expect(try await store.meetings(matching: MeetingQuery()).count == all.count)
        #expect(try await store.folders().isEmpty)
    }

    // MARK: MCP

    @Test func mcpFolderTools() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        #expect(try await fixture.call("create_folder", ["name": .string("Work")]).isError)  // Changes not allowed yet.
        try await fixture.allowChanges()

        let created = try fixture.json(try await fixture.call("create_folder", ["name": .string("Work")]).text)
        let id = try #require(created["id"].flatMap { if case .string(let s) = $0 { s } else { nil } })
        #expect(try await fixture.call("add_to_folder", ["id": .string(fixture.budgetID), "folder": .string("work")]).isError == false)

        let folders = try fixture.json(try await fixture.call("list_folders").text)
        #expect(folders[0]?["name"] == .string("Work") && folders[0]?["meeting_count"] == .number(1))
        let list = try fixture.json(try await fixture.call("list_meetings", ["folder": .string(id)]).text)
        #expect(list.count == 1 && list[0]?["id"] == .string(fixture.budgetID))
        #expect(list[0]?["folders"]?[0]?["name"] == .string("Work"))

        #expect(try await fixture.call("rename_folder", ["folder": .string("Work"), "name": .string("Clients")]).isError == false)
        #expect(try await fixture.call("rename_folder", ["folder": .string("Clients"), "name": .string("  ")]).isError)
        #expect(try await fixture.call("remove_from_folder", ["id": .string(fixture.budgetID), "folder": .string("Clients")]).isError == false)
        #expect(try await fixture.service.store.folderID(ofMeeting: fixture.budgetID) == nil)
        #expect(try await fixture.call("delete_folder", ["folder": .string("Clients")]).isError == false)
        #expect(try await fixture.call("list_folders").text == "[]")
        #expect(try await fixture.call("add_to_folder", ["id": .string(fixture.budgetID), "folder": .string("Gone")]).isError)
    }
}
