import SwiftUI
import Combine
import LectureCore

@MainActor
struct MarkdownDrafts {
    @Observable
    fileprivate final class Entry {
        var text: String?
        init(_ text: String) { self.text = text }
    }

    private var entries: [String: Entry] = [:]

    var keys: [String] { Array(entries.keys) }

    subscript(path: String) -> String? {
        get { entries[path]?.text }
        set {
            if let entry = entries[path] {
                entry.text = newValue
                if newValue == nil { entries.removeValue(forKey: path) }
            } else if let newValue {
                entries[path] = Entry(newValue)
            }
        }
    }
}

@main
struct NotesApp: App {
    @StateObject private var model = Workbench()
    @AppStorage("notes.appearance") private var appearance = "system"
    var body: some Scene {
        WindowGroup("Palladium") {
            WorkbenchView(model: model).frame(minWidth: 600, minHeight: 500)
                .onChange(of: appearance, initial: true) { _, value in
                    // Clear the native override immediately when returning to System.
                    // A nil SwiftUI color-scheme preference can retain the old window appearance.
                    switch value {
                    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                    case "light": NSApp.appearance = NSAppearance(named: .aqua)
                    default: NSApp.appearance = nil
                    }
                }
                .onDisappear { model.flushAutosave(); model.assistant?.stop(); model.ai?.stop(); if model.media?.isRecording == true { model.media?.stopMicrophone() } }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in model.flushAutosave() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.flushAutosave(); model.assistant?.stop(); model.ai?.stop(); model.media?.shutdown(); model.maps?.shutdown() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1280, height: 820)
        .commands {
            ChromeCommands()
            CommandGroup(replacing: .appSettings) {
                Button("Preferencias…") { model.showPreferences = true }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button("Nueva nota") { model.creationInitialName = ""; model.creationKind = "nota" }.keyboardShortcut("n")
                Button("Nuevo documento LaTeX") { model.creationInitialName = ""; model.creationKind = "latex" }
            }
            CommandGroup(after: .saveItem) {
                Button("Guardar nota en la copia") { model.saveDraft() }.keyboardShortcut("s").disabled(!model.isDirty)
            }
            CommandGroup(replacing: .printItem) {
                Button("Imprimir…") { model.printSelectedDocument() }.keyboardShortcut("p").disabled(!model.canPrintDocument)
                Button("Exportar PDF…") { model.exportSelectedPDF() }.disabled(model.selectedLibraryPath.map { !["md", "tex"].contains(URL(fileURLWithPath: $0).pathExtension) } ?? true)
            }
            CommandMenu("Notas") {
                Button("Abrir nota…") { model.showQuickOpen = true }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Buscar nota…") { model.showQuickOpen = true }.keyboardShortcut("t")
                Button("Atlas") { model.toggleMap() }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(model.maps == nil || model.activeNotebooks.isEmpty)
            }
            DocumentWorkspaceCommands(model: model)
        }
    }
}

@MainActor
final class Workbench: ObservableObject {
    var latexEditors: [String: LaTeXEditorController] = [:]
    @Published var sessions: [SessionDocument] = []
    @Published var selectedID: String?
    @Published var document: SessionDocument?
    @Published var notes: [String] = []
    @Published var libraryFiles: [String] = []
    @Published var selectedFile: String?
    @Published var selectedFolder: String?
    /// Notebooks and folders left open in the sidebar. Kept per workspace, so
    /// they survive a visit to Preferences and closing the app.
    @Published var sidebarExpanded: Set<NotebookSidebarSelection> = [.notebook("derecho")] {
        didSet { if sidebarExpanded != oldValue { saveSidebarExpanded() } }
    }
    private static let sidebarExpandedKey = "notes.sidebarExpanded"
    private func saveSidebarExpanded() {
        guard let root = workspace?.root.path else { return }
        var saved = UserDefaults.standard.dictionary(forKey: Self.sidebarExpandedKey) as? [String: [String]] ?? [:]
        saved[root] = sidebarExpanded.compactMap { item in
            switch item { case .notebook(let id): "n:" + id; case .folder(let path): "f:" + path; case .note: nil }
        }.sorted()
        UserDefaults.standard.set(saved, forKey: Self.sidebarExpandedKey)
    }
    private func restoreSidebarExpanded() {
        guard let root = workspace?.root.path, let saved = (UserDefaults.standard.dictionary(forKey: Self.sidebarExpandedKey) as? [String: [String]])?[root] else { return }
        sidebarExpanded = Set(saved.compactMap { $0.hasPrefix("n:") ? .notebook(String($0.dropFirst(2))) : $0.hasPrefix("f:") ? .folder(String($0.dropFirst(2))) : nil })
    }
    /// A collapsed folder or notebook a drag has rested on; its row opens.
    @Published var libraryExpandRequest: NotebookSidebarSelection?
    @Published var librarySelections: Set<NotebookSidebarSelection> = []
    @Published var documentDropPreview: DocumentPaneDropTarget?
    @Published var documentChatVisible = false
    @Published var folders: [String] = []
    @Published var noteText = ""
    @Published var errorText: String?
    @Published var busy = false
    @Published var showQuickOpen = false
    @Published var showPreferences = false
    @Published var showOnboarding = false
    var requestedPreferencesSection: NotebookPreferencesSection = .general
    @Published var creationKind: String?
    @Published var renamingItem: NotebookSidebarSelection?
    @Published var creationInitialName = ""
    @Published var layout = "preview" {
        didSet { if layout != oldValue, !selectingWorkspaceTab { documentWorkspace.setMode(layout) } }
    }
    @Published var documentWorkspace = DocumentWorkspace() {
        didSet { if !restoringDocumentWorkspace, documentWorkspace != oldValue { persistDocumentWorkspace() } }
    }
    var restoringDocumentWorkspace = true
    var selectingWorkspaceTab = false
    @Published var hideStudyComposer = false
    @Published var trash: [NotebookTrashEntry] = []
    @Published var notebooks: [Notebook] = [.copiedCourse] { didSet { projects?.notebooks = notebooks } }
    @Published var notebookOrdering = NotebookOrdering()
    @Published var selectedNotebookID = "derecho"
    @Published var notebookRevealRequest = 0
    @Published var selectedNote: String?
    var draftText: String { selectedNote.flatMap { drafts[$0] } ?? "" }
    @Published var previewHeading: String?
    @Published var statusText = ""
    var drafts = MarkdownDrafts()
    var openNoteSnapshots: [String: OpenNoteSnapshot] = [:]
    var autosaveTasks: [String: Task<Void, Never>] = [:]
    static let draftArchiveFile = "editor-drafts.json"
    var durableDraftArchive: (contents: DraftArchive, version: OpenNoteSnapshot.FileVersion)?
    var bases: [String: String] = [:]
    var editor: NotebookEditor?
    var workspace: SafeWorkspace?
    @Published var media: MediaController?
    var notebookWebEnabled: Bool { assistant?.state(currentNotebook).profile.allowsWebSearch ?? true }
    @Published var dictationActive = false
    private var dictationObservation: AnyCancellable?
    @Published var ai: AIController?
    var projects: NotebookProjectStore?
    @Published var assistant: NotebookAssistantController?
    @Published var maps: NotebookMapController?
    @Published var showMap = false
    @Published var showNotebookManagement = false
    @Published var notebookCheckpointSelection: String?
    var engine: ReplayEngine?

    /// Installed builds carry no embedded workspace path: they keep their data in
    /// Application Support and create an empty workspace on first launch.
    private static func installedWorkspace() throws -> URL {
        try prepareLibrary(FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Palladium", isDirectory: true))
    }
    static func prepareLibrary(_ root: URL) throws -> URL {
        let fm = FileManager.default
        let manifest = root.appendingPathComponent("original-hashes.json")
        if fm.fileExists(atPath: manifest.path) { return root }
        for folder in ["copied-course", "session-storage", "protected-original"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let contents: [String: Any] = ["originalRoot": root.appendingPathComponent("protected-original").path,
                                       "copyRoot": root.appendingPathComponent("copied-course").path,
                                       "originalHashes": [String: String](), "copyHashes": [String: String]()]
        try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys]).write(to: manifest, options: .atomic)
        // A new library starts without notebooks; the introduction offers the first one.
        try Data("[]".utf8).write(to: root.appendingPathComponent("session-storage/notebooks.json"), options: .atomic)
        return root
    }

    init(workspaceRoot: URL? = nil) {
        do {
            let arguments = CommandLine.arguments
            let argumentIndex = arguments.firstIndex(of: "--workspace")
            let path: String
            if let workspaceRoot { path = workspaceRoot.path }
            else if let argumentIndex, argumentIndex + 1 < arguments.count { path = arguments[argumentIndex + 1] }
            else if let bundlePath = Bundle.main.object(forInfoDictionaryKey: "PrototypeWorkspace") as? String { path = bundlePath }
            else { path = try Self.installedWorkspace().path }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("original-hashes.json"))) as? [String: Any]
            guard let original = manifest?["originalRoot"] as? String else { throw ReplayError.missingWorkspace }
            let workspace = try SafeWorkspace(root: root, originalRoot: URL(fileURLWithPath: original))
            self.workspace = workspace
            restoreSidebarExpanded()
            media = try MediaController(workspace: workspace)
            if let media {
                dictationObservation = media.$isRecording.combineLatest(media.$busy)
                    .map { $0 || $1 }.removeDuplicates()
                    .sink { [weak self] active in self?.dictationActive = active }
            }
            editor = try NotebookEditor(workspace: workspace)
            if let editor {
                ai = try AIController(workspace: workspace, editor: editor)
                ai?.hasDraft = { [weak self] name in self?.hasDraft(for: name) ?? true }
                ai?.onAutomaticEdit = { [weak self] change in
                    guard let self else { return }
                    self.bases[change.filename] = change.after; self.drafts[change.filename] = change.after
                    self.persistDrafts(); self.refreshEditorFromDisk()
                    do { try self.engine?.acknowledgeEditorSave(filename: change.filename, before: change.before, after: change.after) }
                    catch { self.statusText = "Nota guardada; la sesión de simulación tiene un conflicto." }
                }
                media?.onTranscriptUpdate = { [weak self] job in self?.receiveDictation(job) }
            }
            let draftArchiveURL = workspace.storageRoot.appendingPathComponent(Self.draftArchiveFile)
            if FileManager.default.fileExists(atPath: draftArchiveURL.path) {
                let version = OpenNoteSnapshot.FileVersion(draftArchiveURL)
                let archive = try JSONDecoder().decode(DraftArchive.self, from: workspace.readStorage(Self.draftArchiveFile))
                for name in archive.drafts.keys { _ = try workspace.noteURL(name) }
                for name in archive.bases.keys { _ = try workspace.noteURL(name) }
                var pending = DraftArchive(drafts: [:], bases: [:])
                for (path, text) in archive.drafts where text != archive.bases[path] {
                    drafts[path] = text
                    bases[path] = archive.bases[path]
                    pending.drafts[path] = text
                    pending.bases[path] = archive.bases[path]
                }
                if let version, version == OpenNoteSnapshot.FileVersion(draftArchiveURL) { durableDraftArchive = (pending, version) }
            }
            if FileManager.default.fileExists(atPath: workspace.storageRoot.appendingPathComponent("notebooks.json").path) {
                notebooks = try JSONDecoder().decode([Notebook].self, from: workspace.readStorage("notebooks.json"))
            }
            try loadNotebookOrdering()
            let projects = try NotebookProjectStore(workspace: workspace, notebooks: notebooks)
            self.projects = projects
            try refreshLibraryContents()
            assistant = try NotebookAssistantController(store: projects)
            assistant?.onLibraryChange = { [weak self] paths in self?.refreshProjectFiles(paths) }
            maps = NotebookMapController(workspace: workspace)
            maps?.stale = { [weak self] in self?.refreshMap() }
            assistant?.dispatchQueued = { [weak self] notebook, chatID, item in
                self?.dispatchNotebookPrompt(notebook: notebook, chatID: chatID, item: item)
            }
            try loadTrash()
            try projects.captureAll(summary: "Inicio")
            projects.installWriteTracking()
            try reconcileProjectHistory()
            media?.createNotebookTarget = { [weak self] notebook in
                guard let self else { throw CancellationError() }
                return try self.sessionNote(in: notebook)
            }
            sessions = try workspace.loadSessions()
            selectedNotebookID = activeNotebooks.first?.id ?? ""
            let visible = visibleNotes
            let visiblePaths = Set(visible)
            if let session = sessions.first(where: { visiblePaths.contains($0.targetNote) }) { select(session.id) }
            if let first = visible.first(where: { $0.hasPrefix("Tema 1") }) ?? visible.first { openNote(first) }
            else { selectedNote = nil; selectedNotebookID = activeNotebooks.first?.id ?? "" }
            restoreDocumentWorkspace()
            // Only someone opening their own, still empty library is new; a workspace handed in is not.
            if workspaceRoot == nil, argumentIndex == nil, activeNotebooks.isEmpty, notes.isEmpty, !UserDefaults.standard.bool(forKey: "notes.onboarded") {
                if UserDefaults.standard.object(forKey: "notes.language") == nil {
                    UserDefaults.standard.set(Locale.preferredLanguages.first?.hasPrefix("es") == true ? "es" : "en", forKey: "notes.language")
                }
                showOnboarding = true
            }
        } catch {
            errorText = error.localizedDescription
            if projects == nil {
                let reason = error.localizedDescription
                workspace?.noteMutation = { _, _, _ in throw MediaError.invalid("No se puede editar hasta recuperar el cuaderno: " + reason) }
            }
        }
    }

    struct DictationTarget {
        var notebook: Notebook
        var chatID: String
        var jobID: String
        var delivered: Set<String> = []
    }
    var dictationTarget: DictationTarget?
    func toggleMicrophone() {
        guard let media, let assistant else { return }
        if media.isRecording { media.stopMicrophone(); return }
        guard !media.busy, !activeNotebooks.isEmpty else { return }
        guard media.available(for: nil) else {
            requestedPreferencesSection = .transcription; showPreferences = true; return
        }
        do {
            let notebook = currentNotebook
            let chatID = try assistant.chat(notebook)?.id ?? assistant.newChat(notebook)
            let jobID = UUID().uuidString
            dictationTarget = DictationTarget(notebook: notebook, chatID: chatID, jobID: jobID)
            hideStudyComposer = false
            media.startMicrophone(notebook: notebook, note: "", dictationID: jobID)
        } catch { errorText = error.localizedDescription }
    }
    func receiveDictation(_ job: MediaJob) {
        guard var target = dictationTarget, target.jobID == job.id, let assistant else { return }
        let fresh = job.transcript.filter { !target.delivered.contains($0.id) }
        do {
            if !fresh.isEmpty {
                try assistant.appendDictation(fresh.map(\.text).joined(separator: " "), notebook: target.notebook, chatID: target.chatID)
                target.delivered.formUnion(fresh.map(\.id))
            }
            dictationTarget = job.stage == .transcribed ? nil : target
        } catch { dictationTarget = nil; media?.error = error.localizedDescription; media?.stopMicrophone() }
    }

    func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: "notes.onboarded")
        showOnboarding = false
    }

    func select(_ id: String) {
        guard let workspace, let session = sessions.first(where: { $0.id == id }) else { return }
        selectedID = id
        selectedNotebookID = session.notebookID
        engine = ReplayEngine(session: session, workspace: workspace)
        refresh()
    }

    func refresh() {
        guard let engine else { return }
        document = engine.session
        if let i = sessions.firstIndex(where: { $0.id == engine.session.id }) { sessions[i] = engine.session }
        do { noteText = try engine.workspace.readNote(engine.session.targetNote) }
        catch { errorText = error.localizedDescription }
        refreshEditorFromDisk()
    }

    func perform(_ action: () throws -> Void) {
        do { try action(); refresh() }
        catch { errorText = error.localizedDescription; refresh() }
    }

}
