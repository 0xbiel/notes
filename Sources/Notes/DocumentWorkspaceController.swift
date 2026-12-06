import Darwin
import SwiftUI
import LectureCore

struct OpenNoteSnapshot {
    struct FileVersion: Equatable {
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let modified: timespec
        private let changed: timespec

        init?(_ url: URL) {
            var file = stat()
            guard lstat(url.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1 else { return nil }
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            modified = file.st_mtimespec
            changed = file.st_ctimespec
        }

        static func == (left: Self, right: Self) -> Bool {
            left.device == right.device && left.inode == right.inode && left.size == right.size &&
                left.modified.tv_sec == right.modified.tv_sec && left.modified.tv_nsec == right.modified.tv_nsec &&
                left.changed.tv_sec == right.changed.tv_sec && left.changed.tv_nsec == right.changed.tv_nsec
        }
    }

    let version: FileVersion
    let text: String
    let mightContainImages: Bool

    static func hasImageSyntax(_ text: String) -> Bool {
        text.range(of: "![", options: .literal) != nil
    }
}

@MainActor extension Workbench {
    func readNoteForOpening(_ path: String, in workspace: SafeWorkspace) throws -> (text: String, mightContainImages: Bool, reused: Bool) {
        let url = try workspace.noteURL(path)
        let version = OpenNoteSnapshot.FileVersion(url)
        if let snapshot = openNoteSnapshots[path], snapshot.version == version {
            return (snapshot.text, snapshot.mightContainImages, true)
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let mightContainImages = OpenNoteSnapshot.hasImageSyntax(text)
            if let version, version == OpenNoteSnapshot.FileVersion(url) {
                openNoteSnapshots[path] = OpenNoteSnapshot(version: version, text: text, mightContainImages: mightContainImages)
            } else {
                openNoteSnapshots[path] = nil
            }
            return (text, mightContainImages, false)
        } catch {
            openNoteSnapshots[path] = nil
            throw error
        }
    }

    func persistDocumentWorkspace() {
        do { try workspace?.writeStorage("document-workspace.json", data: JSONEncoder().encode(documentWorkspace)) }
        catch { errorText = error.localizedDescription }
    }

    func restoreDocumentWorkspace() {
        defer { restoringDocumentWorkspace = false }
        guard let workspace, FileManager.default.fileExists(atPath: workspace.storageRoot.appendingPathComponent("document-workspace.json").path) else { return }
        do {
            var restored = try JSONDecoder().decode(DocumentWorkspace.self, from: workspace.readStorage("document-workspace.json"))
            guard restored.isValid else { return }
            restored.retainPaths(Set(libraryFiles.filter { projects?.owner(of: $0)?.archivedAt == nil }))
            documentWorkspace = restored
            // Load every visible Markdown buffer before mounting its editor.
            let visible = Set(restored.visibleIDs)
            for document in restored.documents where visible.contains(document.id) && document.path.hasSuffix(".md") {
                let disk = try readNoteForOpening(document.path, in: workspace).text
                if !hasDraft(for: document.path) { drafts[document.path] = disk; bases[document.path] = disk }
            }
            synchronizeWorkspaceSelection()
        } catch { errorText = error.localizedDescription }
    }

    func trackWorkspaceDocument(_ path: String) {
        guard !selectingWorkspaceTab else { return }
        if documentWorkspace.focused?.path != path { documentWorkspace.open(path) }
        selectingWorkspaceTab = true
        let mode = documentWorkspace.focused?.mode ?? "preview"
        if layout != mode { layout = mode }
        selectingWorkspaceTab = false
        if showPreferences { showPreferences = false }
    }

    func selectWorkspaceTab(_ id: String) {
        guard let document = documentWorkspace.documents.first(where: { $0.id == id }),
              documentWorkspace.focusedID != id || selectedLibraryPath != document.path,
              prepareMarkdownDraftForTabSwitch(to: document.path) else { return }
        documentWorkspace.select(id)
        synchronizeWorkspaceSelection(savePreviousDraft: false)
    }

    func synchronizeWorkspaceSelection(savePreviousDraft: Bool = true) {
        guard let document = documentWorkspace.focused else { openNotebook(selectedNotebookID); return }
        selectingWorkspaceTab = true
        defer { selectingWorkspaceTab = false }
        openLibraryFile(document.path, savePreviousDraft: savePreviousDraft)
        if layout != document.mode { layout = document.mode }
    }

    func splitWorkspace(_ axis: DocumentSplitAxis, path: String? = nil, before: Bool = false) {
        guard let selected = documentWorkspace.focused, let projects else { return }
        let target = path ?? selected.path
        do {
            guard let owner = projects.owner(of: target), owner.archivedAt == nil else { return }
            try NotebookFileLibrary(projects: projects).validate(target, notebookID: owner.id)
            documentWorkspace.split(path: target, axis: axis, before: before)
            synchronizeWorkspaceSelection()
        } catch { errorText = error.localizedDescription }
    }

    func closeWorkspaceTab(_ id: String) {
        guard let document = documentWorkspace.documents.first(where: { $0.id == id }) else { return }
        saveDraft(named: document.path)
        guard !hasDraft(for: document.path) else { return }
        if let controller = latexEditors[document.path], controller.dirty {
            // LaTeX has its own conflict-checked save and draft recovery.
            do { try controller.save() }
            catch { errorText = error.localizedDescription; return }
            guard !controller.dirty else { return }
        }
        documentWorkspace.close(id)
        if !documentWorkspace.documents.contains(where: { $0.path == document.path }) {
            openNoteSnapshots[document.path] = nil
        }
        synchronizeWorkspaceSelection()
    }

    func expandWorkspacePane(_ id: String) {
        selectWorkspaceTab(id)
        guard documentWorkspace.focusedID == id, selectedLibraryPath == documentWorkspace.focused?.path else { return }
        documentWorkspace.toggleExpanded(id)
    }

    func cycleWorkspaceTab(_ offset: Int) {
        let tabs = documentWorkspace.documents
        guard !tabs.isEmpty, let index = tabs.firstIndex(where: { $0.id == documentWorkspace.focusedID }) else { return }
        selectWorkspaceTab(tabs[(index + offset + tabs.count) % tabs.count].id)
    }

    func previewDocumentDrop(at point: NSPoint, in window: NSWindow, moving sourceID: String? = nil) {
        let target = DocumentPaneDropSurface.target(at: point, in: window, model: self)
        let allowed = target?.paneID == sourceID ? nil : target
        if documentDropPreview != allowed { documentDropPreview = allowed }
    }

    func openLibraryDocuments(_ items: Set<NotebookSidebarSelection>, at target: DocumentPaneDropTarget) {
        guard !items.isEmpty, let projects else { return }
        let paths = items.compactMap { item -> String? in if case .note(let path) = item { path } else { nil } }.sorted()
        guard paths.count == items.count else { return }
        do {
            for path in paths {
                guard let owner = projects.owner(of: path), owner.archivedAt == nil else { return }
                try NotebookFileLibrary(projects: projects).validate(path, notebookID: owner.id)
            }
            for path in paths {
                if documentWorkspace.insert(path: path, at: target) != nil { synchronizeWorkspaceSelection() }
            }
        } catch { errorText = error.localizedDescription }
    }

    func moveWorkspacePane(_ id: String, to target: DocumentPaneDropTarget) {
        documentWorkspace.move(id, to: target)
        synchronizeWorkspaceSelection()
    }
}
