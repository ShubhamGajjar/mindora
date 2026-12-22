import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

@MainActor
@Suite("Meeting folders in the library model")
struct MeetingFolderModelTests {
    func model() async -> MeetingLibraryModel {
        let model = MeetingLibraryModel(store: SampleMeetingStore(lineInterval: .seconds(3_600)))
        await model.reload()
        return model
    }

    @Test func createStartsRenamingAndPicksAFreeName() async throws {
        let model = await model()
        #expect(model.folders.isEmpty)
        let first = try #require(await model.createFolder())
        #expect(first.name == "New Folder")
        #expect(model.renamingFolderID == first.id)
        #expect(model.folders.map(\.id) == [first.id])
        #expect(model.nextFolderName == "New Folder 2")
    }

    @Test func renameRefusesBlankNamesAndSaves() async throws {
        let model = await model()
        let folder = try #require(await model.createFolder())
        #expect(await model.renameFolder(folder.id, to: "   ") == false)
        #expect(model.renamingFolderID == folder.id, "a blank name keeps the field open")
        #expect(model.folders.first?.name == "New Folder")
        #expect(await model.renameFolder(folder.id, to: " Clients "))
        #expect(model.folders.first?.name == "Clients")
        #expect(model.renamingFolderID == nil)
    }

    @Test func moveAndFilterByFolder() async throws {
        let model = await model()
        let total = model.meetings.count
        let ids = Array(model.meetings.prefix(2).map(\.id))
        let folder = try #require(await model.createFolder(named: "Work"))
        #expect(await model.move(ids + ["not-a-meeting"], toFolder: folder.id))
        #expect(model.folders.first?.meetingCount == 2)
        #expect(await model.move(["not-a-meeting"], toFolder: folder.id) == false)

        model.selectedFolderID = folder.id
        await model.reload()
        #expect(Set(model.meetings.map(\.id)) == Set(ids))
        #expect(model.selectedFolder?.name == "Work")
        #expect(!model.isLibraryEmpty, "an empty folder isn't an empty library")

        #expect(await model.move([ids[0]], toFolder: nil))
        #expect(model.meetings.map(\.id) == [ids[1]])

        model.selectedFolderID = nil
        await model.reload()
        #expect(model.meetings.count == total)
    }

    @Test func newFolderFromARowMovesTheMeeting() async throws {
        let model = await model()
        let id = try #require(model.meetings.first?.id)
        let folder = try #require(await model.createFolder(moving: [id]))
        // B5: the library shows all meetings by default; a filed meeting stays there, in its folder,
        // and leaves Unfiled.
        #expect(model.scope == .all)
        #expect(model.renamingFolderID == folder.id)
        await model.reload()
        #expect(model.meetings.first { $0.id == id }?.folderID == folder.id)
        model.scope = .unfiled
        await model.reload()
        #expect(!model.meetings.contains { $0.id == id })
    }

    @Test func searchFromUnfiledStillFindsFiledMeetings() async throws {
        let model = await model()
        let target = try #require(model.meetings.first)
        _ = try #require(await model.createFolder(moving: [target.id]))
        model.query.text = target.title
        await model.reload()
        #expect(model.meetings.contains { $0.id == target.id })
    }

    @Test func deletingTheSelectedFolderShowsAllMeetingsAgain() async throws {
        let model = await model()
        let total = model.meetings.count
        let folder = try #require(await model.createFolder(named: "Work"))
        await model.move(Array(model.meetings.prefix(3).map(\.id)), toFolder: folder.id)
        model.selectedFolderID = folder.id
        await model.reload()
        await model.deleteFolder(folder.id)
        #expect(model.folders.isEmpty)
        #expect(model.selectedFolderID == nil)
        #expect(model.meetings.count == total, "no meeting is deleted with its folder")
        #expect(model.meetings.allSatisfy { $0.folderID == nil })
    }
}
