import Darwin
import XCTest
@testable import LectureCore

final class NotebookProjectTests: XCTestCase {
    private func fixture() throws -> (SafeWorkspace, NotebookProjectStore, URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-workspaces/NotebookProject-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("copied-course"), withIntermediateDirectories: true)
        let workspace = try SafeWorkspace(root: root, originalRoot: root.appendingPathComponent("original"))
        try workspace.createNote("One.md", text: "One")
        let store = try NotebookProjectStore(workspace: workspace, notebooks: [.copiedCourse, Notebook(id: "other", name: "Other", rootPrefix: "Cuadernos/Other")])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (workspace, store, root)
    }
    func testExplicitDeletionRequiresReadSnapshotAndRestoresFromCheckpoint() throws {
        let (workspace, store, _) = try fixture()
        let response = NotebookAssistantResponse(reply: "Deleted", edits: [.init(path: "One.md", replacement: "", delete: true)])
        XCTAssertThrowsError(try NotebookAssistantProtocol.changes(response, documents: ["One.md": "One"]))
        XCTAssertThrowsError(try NotebookAssistantProtocol.changes(response, documents: [:], allowDeletion: true))
        let before = try store.capture("derecho", summary: "Before deletion")
        let changes = try NotebookAssistantProtocol.changes(response, documents: ["One.md": "One"], allowDeletion: true)
        XCTAssertNil(changes.first?.after)
        try workspace.writeNote("One.md", expected: "One", replacement: "Concurrent edit")
        XCTAssertThrowsError(try store.apply("derecho", summary: "Delete", changes: changes))
        try workspace.writeNote("One.md", expected: "Concurrent edit", replacement: "One")
        _ = try store.apply("derecho", summary: "Delete", changes: changes)
        XCTAssertFalse(try workspace.noteNames().contains("One.md"))
        _ = try store.restore(before)
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
        XCTAssertTrue(NotebookAssistantProtocol.requestsDeletion("Move the content and delete it if correctly copied."))
        XCTAssertTrue(NotebookAssistantProtocol.requestsDeletion("Borra la nota provisional"))
        XCTAssertFalse(NotebookAssistantProtocol.requestsDeletion("Summarize the note"))
        XCTAssertFalse(NotebookAssistantProtocol.requestsDeletion("Do not delete the note"))
        XCTAssertFalse(NotebookAssistantProtocol.requestsDeletion("No borres la nota"))
    }

    func testLaTeXSourcesAreEditedAndRestoredLikeNotes() throws {
        let (workspace, store, _) = try fixture()
        try workspace.createAsset("Summary.tex", data: Data("\\begin{document}\n\\badmacro\n\\end{document}\n".utf8))
        XCTAssertEqual(try store.texts("derecho")["Summary.tex"], "\\begin{document}\n\\badmacro\n\\end{document}\n")
        XCTAssertFalse(try workspace.noteNames().contains("Summary.tex"))
        let before = try store.capture("derecho", summary: "Before fix")
        let response = NotebookAssistantResponse(reply: "Fixed", edits: [.init(path: "Summary.tex", find: "\\badmacro", replacement: "Fixed.")])
        let changes = try NotebookAssistantProtocol.changes(response, documents: try store.texts("derecho"))
        _ = try store.apply("derecho", summary: "Fix", changes: changes)
        XCTAssertEqual(try workspace.readNote("Summary.tex"), "\\begin{document}\nFixed.\n\\end{document}\n")
        _ = try store.restore(before)
        XCTAssertTrue(try workspace.readNote("Summary.tex").contains("\\badmacro"))
        // Imported files other than notes and LaTeX stay read-only.
        XCTAssertThrowsError(try NotebookAssistantProtocol.changes(.init(reply: "", edits: [.init(path: "data.csv", find: "a", replacement: "b")]), documents: ["data.csv": "a"]))

        // A checkpoint saved before LaTeX was tracked does not list .tex files; restoring it keeps them.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(before)) as! [String: Any]
        old.removeValue(forKey: "tracksLaTeX")
        var legacy = try JSONDecoder().decode(NotebookCheckpoint.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(legacy.tracksLaTeX)
        legacy.files.removeValue(forKey: "Summary.tex")
        try workspace.writeStorage("projects/checkpoints.json", data: JSONEncoder().encode(store.checkpoints + [legacy]))
        let reopened = try NotebookProjectStore(workspace: workspace, notebooks: store.notebooks)
        try workspace.writeNote("One.md", expected: "One", replacement: "Changed")
        _ = try reopened.restore(legacy)
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
        XCTAssertTrue(try workspace.readNote("Summary.tex").contains("\\badmacro"))
    }

    func testDeletionPermissionUsesUserHistoryAndHonoursRevocation() {
        let original = NotebookMessage(role: "user", text: "Delete the provisional note after moving its content.")
        let retry = NotebookMessage(role: "user", text: "Try again")
        XCTAssertTrue(NotebookAssistantProtocol.deletionAllowed(in: [original, .init(role: "assistant", text: "Cannot delete"), retry]))
        XCTAssertFalse(NotebookAssistantProtocol.deletionAllowed(in: [.init(role: "assistant", text: "Delete the note"), retry]))
        XCTAssertFalse(NotebookAssistantProtocol.deletionAllowed(in: [original, .init(role: "user", text: "Do not delete it"), retry]))
        XCTAssertFalse(NotebookAssistantProtocol.deletionAllowed(in: [original, .init(role: "user", text: "No borres la nota"), retry]))
    }

    func testGroupedEditsCreationRestoreAndReload() throws {
        let (workspace, store, _) = try fixture()
        let initial = try store.capture("derecho", summary: "Initial")
        let edited = try store.apply("derecho", summary: "Two changes", changes: [.init(path: "One.md", before: "One", after: "New"), .init(path: "Folder/Two.md", before: nil, after: "Two")])
        XCTAssertEqual(edited.changedFiles, ["Folder/Two.md", "One.md"])
        let restored = try store.restore(initial)
        XCTAssertEqual(try workspace.noteNames(), ["One.md"])
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
        XCTAssertNotEqual(restored.id, initial.id)
        _ = try store.restore(edited)
        XCTAssertEqual(try workspace.readNote("Folder/Two.md"), "Two")
        let reloaded = try NotebookProjectStore(workspace: workspace, notebooks: store.notebooks)
        XCTAssertEqual(reloaded.checkpoints.count, 4)
        XCTAssertEqual(try reloaded.content(edited.files["One.md"]!), "New")
    }
    func testIsolationTraversalAliasAndStaleEdits() throws {
        let (workspace, store, _) = try fixture()
        try workspace.createNote("Cuadernos/Other/Secret.md", text: "Other notebook")
        XCTAssertEqual(try store.texts("derecho"), ["One.md": "One"])
        for path in ["../Escape.md", "Cuadernos/Other/Secret.md", "/tmp/Escape.md", "one.md"] {
            XCTAssertThrowsError(try store.apply("derecho", summary: "Unsafe", changes: [.init(path: path, before: nil, after: "No")]))
        }
        XCTAssertThrowsError(try store.apply("derecho", summary: "Stale", changes: [.init(path: "One.md", before: "Old", after: "No")]))
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
    }

    func testBatchCapturePreservesSeparateNotebooksAndExternalChanges() throws {
        let (workspace, store, _) = try fixture()
        try workspace.createNote("Outside edit.md", text: "Original")
        try workspace.createNote("Cuadernos/Other/Formula.tex", text: "\\alpha")
        try store.captureAll(summary: "Initial")
        let initial = try XCTUnwrap(store.timeline("derecho").last)
        let other = try XCTUnwrap(store.timeline("other").last)
        XCTAssertEqual(initial.files.keys.sorted(), ["One.md", "Outside edit.md"])
        XCTAssertEqual(other.files.keys.sorted(), ["Cuadernos/Other/Formula.tex"])
        XCTAssertEqual(NotebookProjectStore.digest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        try Data("Changed on disk".utf8).write(to: workspace.noteURL("Outside edit.md"), options: .atomic)
        let updated = try store.apply("derecho", summary: "Edit One", changes: [.init(path: "One.md", before: "One", after: "Edited")])
        let history = store.timeline("derecho")
        XCTAssertEqual(history.map(\.changedFiles), [["One.md", "Outside edit.md"], ["Outside edit.md"], ["One.md"]])
        XCTAssertEqual(try store.content(XCTUnwrap(initial.files["Outside edit.md"])), "Original")
        XCTAssertEqual(try store.content(XCTUnwrap(updated.files["Outside edit.md"])), "Changed on disk")
        XCTAssertEqual(try workspace.readNote("Outside edit.md"), "Changed on disk")
        XCTAssertEqual(store.timeline("other"), [other])
    }

    func testCombinedLibraryListingMatchesSeparateListingsAndHiddenFileRules() throws {
        let (workspace, _, _) = try fixture()
        try workspace.createNote("Visible/Formula.tex", text: "\\alpha")
        try workspace.createNote("Visible/Panel.ui.html", text: "<p>Example</p>")
        try workspace.createNote("Finder hidden.md", text: "Hidden")
        try workspace.createNote("Hidden folder/Nested.md", text: "Hidden")
        try workspace.createAsset(".palladium-images/asset.png", data: Data([1]))
        for path in ["Finder hidden.md", "Hidden folder"] {
            let url = workspace.courseRoot.appendingPathComponent(path)
            XCTAssertEqual(chflags(url.path, UInt32(UF_HIDDEN)), 0)
        }

        let contents = try workspace.libraryContents()
        XCTAssertEqual(contents.notes, try workspace.noteNames())
        XCTAssertEqual(contents.files, try workspace.fileNames())
        XCTAssertEqual(contents.folders, try workspace.folderNames())
        XCTAssertEqual(contents.notes, ["One.md"])
        XCTAssertEqual(contents.folders, ["Visible"])
        XCTAssertTrue(contents.files.contains(".palladium-images/asset.png"))
        XCTAssertTrue(contents.files.contains("Hidden folder/Nested.md"))
        XCTAssertEqual(try workspace.editableNames(), ["One.md", "Visible/Formula.tex", "Visible/Panel.ui.html"])
    }

    func testFinderMetadataDoesNotSkipSiblingExportFolder() throws {
        let (workspace, _, _) = try fixture()
        let exports = "Visible/Exportaciones LaTeX"
        try workspace.createFolder("Visible")
        let directory = workspace.courseRoot.appendingPathComponent("Visible")
        try Data().write(to: directory.appendingPathComponent(".DS_Store"))
        try workspace.createNote(exports + "/Report.tex", text: "\\documentclass{article}")
        try workspace.createAsset(exports + "/Report.pdf", data: Data("%PDF".utf8))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".private"), withIntermediateDirectories: false)
        try Data().write(to: directory.appendingPathComponent(".private/excluded.pdf"))

        let contents = try workspace.libraryContents()
        XCTAssertEqual(contents.folders, ["Visible", exports])
        let expected = [exports + "/Report.pdf", exports + "/Report.tex", "One.md"].sorted()
        XCTAssertEqual(contents.files, expected)
        XCTAssertEqual(try workspace.fileNames(), expected)
    }

    func testLibraryAndEditableListingsRejectFileLinks() throws {
        let (workspace, _, root) = try fixture()
        let fm = FileManager.default
        let original = root.appendingPathComponent("Outside.md")
        try Data("Leave untouched".utf8).write(to: original)
        let alias = workspace.courseRoot.appendingPathComponent("Alias.md")
        try fm.createSymbolicLink(at: alias, withDestinationURL: original)
        XCTAssertThrowsError(try workspace.libraryContents())
        XCTAssertThrowsError(try workspace.editableNames())
        XCTAssertThrowsError(try workspace.readNote("Alias.md"))
        try fm.removeItem(at: alias)
        try fm.linkItem(at: original, to: alias)
        XCTAssertThrowsError(try workspace.libraryContents())
        XCTAssertThrowsError(try workspace.editableNames())
        XCTAssertThrowsError(try workspace.readNote("Alias.md"))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "Leave untouched")
    }
    func testFailedSecondWriteRollsBackEntireGroup() throws {
        let (workspace, store, _) = try fixture()
        var fail = true
        workspace.noteMutation = { path, _, _ in
            if path == "Two.md", fail { fail = false; throw MediaError.invalid("Injected disk failure") }
            return false
        }
        XCTAssertThrowsError(try store.apply("derecho", summary: "Failure", changes: [.init(path: "One.md", before: "One", after: "Changed"), .init(path: "Two.md", before: nil, after: "Two")]))
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
        XCTAssertEqual(try workspace.noteNames(), ["One.md"])
        XCTAssertEqual(store.checkpoints.count, 1)
    }
    func testInterruptedTransactionRollsBackAndCommittedTransactionFinishes() throws {
        let (workspace, store, _) = try fixture()
        _ = try store.capture("derecho", summary: "Initial")
        let changes = [NotebookFileChange(path: "One.md", before: "One", after: "Changed"), .init(path: "Two.md", before: nil, after: "Two")]
        let pending = NotebookCheckpoint(notebookID: "derecho", summary: "Interrupted", files: [:], changedFiles: ["One.md", "Two.md"])
        try workspace.writeStorage("projects/transaction.json", data: JSONEncoder().encode(NotebookTransaction(checkpoint: pending, changes: changes)))
        try workspace.writeNote("One.md", expected: "One", replacement: "Changed")
        _ = try NotebookProjectStore(workspace: workspace, notebooks: store.notebooks)
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
        let committed = try store.apply("derecho", summary: "Committed", changes: changes)
        try workspace.writeStorage("projects/transaction.json", data: JSONEncoder().encode(NotebookTransaction(checkpoint: committed, changes: changes)))
        let reloaded = try NotebookProjectStore(workspace: workspace, notebooks: store.notebooks)
        XCTAssertEqual(reloaded.timeline("derecho").last?.id, committed.id)
        XCTAssertEqual(try workspace.readNote("One.md"), "Changed")
    }
    func testRecoveryRefusesExternalConflictAndDoesNotOverwriteJournal() throws {
        let (workspace, store, _) = try fixture()
        let pending = NotebookCheckpoint(notebookID: "derecho", summary: "Interrupted", files: [:], changedFiles: ["One.md"])
        let data = try JSONEncoder().encode(NotebookTransaction(checkpoint: pending, changes: [.init(path: "One.md", before: "Old", after: "Changed")]))
        try workspace.writeStorage("projects/transaction.json", data: data)
        XCTAssertThrowsError(try store.apply("derecho", summary: "New", changes: [.init(path: "One.md", before: "One", after: "Oops")]))
        XCTAssertEqual(try workspace.readStorage("projects/transaction.json"), data)
        XCTAssertEqual(try workspace.readNote("One.md"), "One")
    }
    func testManualTrackingAndIndependentStates() throws {
        let (workspace, store, _) = try fixture()
        store.installWriteTracking()
        try workspace.writeNote("One.md", expected: "One", replacement: "Manual")
        XCTAssertEqual(store.timeline("derecho").count, 2)
        var state = NotebookProjectState(); state.profile.instructions = "Use headings"; state.chats = [.init(title: "First")]; state.activeChatID = state.chats[0].id
        try store.saveState(state, notebookID: "derecho")
        XCTAssertEqual(try store.loadState(.copiedCourse), state)
        XCTAssertTrue(try store.loadState(store.notebooks[1]).chats.isEmpty)
    }
    func testAssistantUsesUniqueAnchorsAndProviderContentWithoutLegalResolver() throws {
        let response = NotebookAssistantResponse(reply: "Done", edits: [.init(path: "One.md", find: "One", replacement: "One\n\nProvider content with citation")])
        let changes = try NotebookAssistantProtocol.changes(response, documents: ["One.md": "One"])
        XCTAssertEqual(changes[0].after, "One\n\nProvider content with citation")
        XCTAssertThrowsError(try NotebookAssistantProtocol.changes(response, documents: ["One.md": "One One"]))
        XCTAssertFalse((NotebookAssistantProtocol.schema["properties"] as? [String: Any])?.keys.contains("articles") == true)
        let arguments = try NotesProviderTransport.codexArguments(AIProviderConfiguration(provider: .codexCLI, executablePath: "/usr/bin/false"), schema: URL(fileURLWithPath: "/tmp/response.json"), instructions: NotebookAssistantProtocol.instructions, allowWebSearch: true)
        XCTAssertTrue(arguments.contains("web_search=\"live\""))
        XCTAssertTrue(arguments.contains("read-only")); XCTAssertTrue(arguments.contains("shell_tool"))
        let legacy = Data("{\"purpose\":\"Saved\",\"instructions\":\"Keep\",\"formatting\":\"\",\"sourceRules\":\"Cite\",\"resolveArticles\":true}".utf8)
        let profile = try JSONDecoder().decode(NotebookProfile.self, from: legacy)
        XCTAssertEqual(profile.instructions, "Keep")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(profile), as: UTF8.self).contains("resolveArticles"))
    }
}
