import Foundation

public struct NotebookProfile: Codable, Equatable, Sendable {
    public var purpose = ""
    public var instructions = ""
    public var formatting = ""
    public var sourceRules = ""
    /// Missing on older profiles: web access is enabled by default.
    public var webSearchEnabled: Bool? = nil
    public var allowsWebSearch: Bool { webSearchEnabled ?? true }
    public init() {}
}

public enum NotebookActivityKind: String, Codable, Sendable { case reasoning, tool, status }

public struct NotebookActivity: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var title: String
    public var date = Date()
    public var detail: String? = nil
    public var kind: NotebookActivityKind? = nil
    public var failed: Bool? = nil
    /// Characters of the response written so far, for a step that is writing.
    public var written: Int? = nil
    public init(_ title: String) { self.title = title }
}

public struct NotebookMessage: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var role: String
    public var text: String
    public var date = Date()
    public var files: [String] = []
    public var checkpointID: String?
    public var appGenerated: Bool?
    public var activities: [NotebookActivity]?
    public var attachments: [NotebookAttachment]?
    public var usageTracked: Bool?
    /// Legacy local command receipts: excluded from the transcript and model context.
    public var contextCommand: Bool?
    /// Persistent UI boundary; excluded from provider prompts and chat turns.
    public var contextCompacted: Bool?
    public init(role: String, text: String, files: [String] = [], checkpointID: String? = nil, activities: [NotebookActivity]? = nil, appGenerated: Bool? = nil) {
        self.role = role; self.text = text; self.files = files; self.checkpointID = checkpointID; self.activities = activities; self.appGenerated = appGenerated
    }
}

public struct NotebookQueuedPrompt: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var text: String
    public var attachments: [NotebookAttachment]
    public var configuration: AIProviderConfiguration
    public var document: String?
    public var webEnabled: Bool?
    public var permission: AIEditAutonomy?
    public init(text: String, attachments: [NotebookAttachment], configuration: AIProviderConfiguration, document: String?, webEnabled: Bool = true) {
        self.text = text; self.attachments = attachments; self.configuration = configuration; self.document = document; self.webEnabled = webEnabled
    }
}

public struct NotebookChat: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var title: String
    public var messages: [NotebookMessage] = []
    public var draft = ""
    public var queuedPrompts: [NotebookQueuedPrompt]?
    public var attachments: [NotebookAttachment]?
    public init(title: String = "Nuevo chat") { self.title = title }
    public var conversationByteBudget: Int?
}

public struct NotebookProjectState: Codable, Equatable, Sendable {
    public var profile: NotebookProfile
    public var chats: [NotebookChat] = []
    public var activeChatID: String?
    public var pendingDrafts: [NotebookChat]?
    public init() { profile = NotebookProfile() }
}

public struct NotebookCheckpoint: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var notebookID: String
    public var date = Date()
    public var summary: String
    public var files: [String: String]
    public var changedFiles: [String]
    public var invalidatesProposals: Bool? = nil
    /// Older checkpoints did not record LaTeX sources, so restoring one must leave them alone.
    public var tracksLaTeX: Bool? = true
    public var tracksCustomUI: Bool? = true
}

public struct NotebookFileChange: Codable, Equatable, Sendable {
    public var path: String
    /// nil represents creation/deletion. Deletions and edits are recoverable through checkpoint restoration.
    public var before: String?
    public var after: String?
    public init(path: String, before: String?, after: String?) { self.path = path; self.before = before; self.after = after }
}

struct NotebookTransaction: Codable {
    var checkpoint: NotebookCheckpoint
    var changes: [NotebookFileChange]
}

/// All callers serialize writes on the app's main actor. The journal is durable before any note changes.
public final class NotebookProjectStore {
    public let workspace: SafeWorkspace
    public var notebooks: [Notebook]
    public private(set) var checkpoints: [NotebookCheckpoint] = []
    private var applying = false
    private var cachedUsageMessages: Set<String> = []
    private var loadedUsageNotebooks: Set<String> = []
    public var didChange: (() -> Void)?
    private let index = "projects/checkpoints.json"
    private let journal = "projects/transaction.json"

    public init(workspace: SafeWorkspace, notebooks: [Notebook]) throws {
        self.workspace = workspace; self.notebooks = notebooks
        if exists(index) { checkpoints = try JSONDecoder().decode([NotebookCheckpoint].self, from: workspace.readStorage(index)) }
        try recover()
    }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: workspace.storageRoot.appendingPathComponent(name).path) }
    public static func digest(_ text: String) -> String { LectureCore.digest(Data(text.utf8)) }
    private func statePath(_ id: String) -> String { "projects/" + Self.digest(id) + "/state.json" }
    public func loadState(_ notebook: Notebook) throws -> NotebookProjectState {
        let path = statePath(notebook.id)
        let state = exists(path) ? try JSONDecoder().decode(NotebookProjectState.self, from: workspace.readStorage(path)) : .init()
        try cacheUsage(state, notebookID: notebook.id)
        loadedUsageNotebooks.insert(notebook.id)
        return state
    }
    public func saveState(_ state: NotebookProjectState, notebookID: String) throws {
        try cacheSavedUsage(notebookID)
        try cacheUsage(state, notebookID: notebookID)
        try workspace.writeStorage(statePath(notebookID), data: JSONEncoder().encode(state))
    }
    private func cacheSavedUsage(_ notebookID: String) throws {
        guard !loadedUsageNotebooks.contains(notebookID) else { return }
        let path = statePath(notebookID)
        if exists(path) {
            let state = try JSONDecoder().decode(NotebookProjectState.self, from: workspace.readStorage(path))
            try cacheUsage(state, notebookID: notebookID)
        }
        loadedUsageNotebooks.insert(notebookID)
    }
    private func cacheUsage(_ state: NotebookProjectState, notebookID: String) throws {
        let identifiers = Set(state.chats.flatMap(\.messages).filter { $0.role == "assistant" }.map(\.id))
        guard !identifiers.isSubset(of: cachedUsageMessages) else { return }
        try ProviderUsageLog(workspace: workspace).cacheHistory(state, notebookID: notebookID)
        cachedUsageMessages.formUnion(identifiers)
    }
    public func forgetNotebook(_ notebookID: String) throws {
        guard !applying else { throw ReplayError.conflict }
        try cacheSavedUsage(notebookID)
        let remaining = checkpoints.filter { $0.notebookID != notebookID }
        try workspace.writeStorage(index, data: JSONEncoder().encode(remaining))
        checkpoints = remaining
        try workspace.removeStorage(statePath(notebookID))
        didChange?()
    }

    public func owner(of path: String) -> Notebook? {
        notebooks.lazy.filter { $0.rootPrefix.isEmpty || path.hasPrefix($0.rootPrefix + "/") }
            .max { $0.rootPrefix.count < $1.rootPrefix.count }
    }
    public func validate(_ path: String, notebookID: String) throws {
        _ = try workspace.noteURL(path)
        guard let notebook = owner(of: path), notebook.id == notebookID, notebook.archivedAt == nil else { throw MediaError.invalid("El archivo no pertenece a este cuaderno: \(path)") }
    }
    public func texts(_ notebookID: String) throws -> [String: String] {
        let paths = try workspace.editableNames().filter { owner(of: $0)?.id == notebookID }
        return try texts(at: paths)
    }
    private func texts(at paths: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(paths.count)
        for path in paths { result[path] = try workspace.readNote(path) }
        return result
    }
    private func blob(_ text: String) throws -> String {
        let data = Data(text.utf8)
        let hash = LectureCore.digest(data)
        let path = "projects/blobs/" + hash + ".txt"
        if !exists(path) { try workspace.writeStorage(path, data: data) }
        return hash
    }
    public func content(_ hash: String) throws -> String {
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw MediaError.invalid("Versión dañada.") }
        let text = String(decoding: try workspace.readStorage("projects/blobs/" + hash + ".txt"), as: UTF8.self)
        guard Self.digest(text) == hash else { throw MediaError.invalid("Versión dañada.") }
        return text
    }
    private func manifest(_ texts: [String: String]) throws -> [String: String] { try texts.mapValues { try blob($0) } }
    private func persistIndex() throws { try workspace.writeStorage(index, data: JSONEncoder().encode(checkpoints)) }
    public func timeline(_ id: String) -> [NotebookCheckpoint] { checkpoints.filter { $0.notebookID == id } }
    @discardableResult public func capture(_ id: String, summary: String, invalidatesProposals: Bool = false) throws -> NotebookCheckpoint {
        let files = try manifest(texts(id))
        return try capture(id, summary: summary, files: files, previous: checkpoints.last { $0.notebookID == id }, invalidatesProposals: invalidatesProposals)
    }

    public func captureAll(summary: String) throws {
        guard !notebooks.isEmpty else { return }
        var pathsByNotebook: [String: [String]] = [:]
        for path in try workspace.editableNames() {
            if let id = owner(of: path)?.id { pathsByNotebook[id, default: []].append(path) }
        }
        for notebook in notebooks {
            let files = try manifest(texts(at: pathsByNotebook[notebook.id] ?? []))
            _ = try capture(notebook.id, summary: summary, files: files, previous: checkpoints.last { $0.notebookID == notebook.id })
        }
    }

    private func capture(_ id: String, summary: String, files: [String: String], previous: NotebookCheckpoint?, invalidatesProposals: Bool = false) throws -> NotebookCheckpoint {
        if let previous, previous.files == files { return previous }
        let changed = Set(files.keys).union(previous?.files.keys.map { $0 } ?? []).filter { files[$0] != previous?.files[$0] }.sorted()
        let checkpoint = NotebookCheckpoint(notebookID: id, summary: summary, files: files, changedFiles: changed, invalidatesProposals: invalidatesProposals)
        checkpoints.append(checkpoint)
        do { try persistIndex() } catch { checkpoints.removeLast(); throw error }
        didChange?(); return checkpoint
    }
    public func installWriteTracking() {
        workspace.noteMutation = { [weak self] path, before, after in
            guard let self, !self.applying else { return false }
            guard let notebook = self.owner(of: path) else { throw MediaError.invalid("Archivo sin cuaderno.") }
            _ = try self.apply(notebook.id, summary: before == nil ? "Crear \(URL(fileURLWithPath: path).lastPathComponent)" : "Guardar \(URL(fileURLWithPath: path).lastPathComponent)", changes: [.init(path: path, before: before, after: after)])
            return true
        }
    }
    @discardableResult public func apply(_ id: String, summary: String, changes: [NotebookFileChange], invalidatesProposals: Bool = false) throws -> NotebookCheckpoint {
        try recover()
        guard !applying, !changes.isEmpty, Set(changes.map { $0.path.precomposedStringWithCanonicalMapping.lowercased() }).count == changes.count else { throw MediaError.invalid("Cambios duplicados o vacíos.") }
        let before = try texts(id)
        for change in changes {
            try validate(change.path, notebookID: id)
            guard before[change.path] == change.before else { throw ReplayError.conflict }
            if change.before == nil, FileManager.default.fileExists(atPath: try workspace.noteURL(change.path).path) { throw ReplayError.conflict }
        }
        let previous = checkpoints.last { $0.notebookID == id }
        let beforeFiles = try manifest(before)
        _ = try capture(id, summary: previous == nil ? "Inicio" : "Cambios anteriores", files: beforeFiles, previous: previous)
        var afterFiles = beforeFiles
        for change in changes { afterFiles[change.path] = try change.after.map(blob) }
        let checkpoint = NotebookCheckpoint(notebookID: id, summary: summary, files: afterFiles, changedFiles: changes.map(\.path).sorted(), invalidatesProposals: invalidatesProposals)
        let transaction = NotebookTransaction(checkpoint: checkpoint, changes: changes)
        try workspace.writeStorage(journal, data: JSONEncoder().encode(transaction))
        applying = true
        defer { applying = false }
        do {
            for change in changes { try write(change.path, from: change.before, to: change.after) }
            checkpoints.append(checkpoint)
            do { try persistIndex() } catch { checkpoints.removeLast(); throw error }
        } catch {
            // Recovery verifies each file before rollback, never overwriting an unrelated external edit.
            do { try recover() } catch { throw MediaError.invalid("La transacción necesita recuperación: \(error.localizedDescription)") }
            throw error
        }
        // A saved index is the commit point. A leftover journal is completed during recovery.
        try? workspace.writeStorage(journal, data: Data("null".utf8))
        didChange?(); return checkpoint
    }
    private func write(_ path: String, from: String?, to: String?) throws {
        if let to {
            if let from { try workspace.writeNote(path, expected: from, replacement: to) }
            else { try workspace.createNote(path, text: to) }
        } else if let from { try workspace.removeNote(path, expected: from) }
    }
    public func recover() throws {
        guard exists(journal), let transaction = try JSONDecoder().decode(NotebookTransaction?.self, from: workspace.readStorage(journal)) else { return }
        let committed = checkpoints.contains { $0.id == transaction.checkpoint.id }
        let wasApplying = applying; applying = true; defer { applying = wasApplying }
        for change in transaction.changes {
            try validate(change.path, notebookID: transaction.checkpoint.notebookID)
            let url = try workspace.noteURL(change.path)
            let current = FileManager.default.fileExists(atPath: url.path) ? try workspace.readNote(change.path) : nil
            guard current == change.before || current == change.after else { throw ReplayError.conflict }
        }
        for change in transaction.changes.reversed() {
            let url = try workspace.noteURL(change.path)
            let current = FileManager.default.fileExists(atPath: url.path) ? try workspace.readNote(change.path) : nil
            let desired = committed ? change.after : change.before
            if current != desired { try write(change.path, from: current, to: desired) }
        }
        try workspace.writeStorage(journal, data: Data("null".utf8))
    }
    @discardableResult public func restore(_ checkpoint: NotebookCheckpoint) throws -> NotebookCheckpoint {
        guard checkpoints.contains(checkpoint) else { throw MediaError.invalid("Versión desconocida.") }
        var current = try texts(checkpoint.notebookID)
        if checkpoint.tracksLaTeX != true { current = current.filter { !$0.key.hasSuffix(".tex") } }
        if checkpoint.tracksCustomUI != true { current = current.filter { !NotebookCustomUI.isCustomUI($0.key) } }
        let target = try checkpoint.files.mapValues { try content($0) }
        let changes = Set(current.keys).union(target.keys).sorted().compactMap { path -> NotebookFileChange? in
            current[path] == target[path] ? nil : .init(path: path, before: current[path], after: target[path])
        }
        guard !changes.isEmpty else { return try capture(checkpoint.notebookID, summary: "Sin cambios") }
        return try apply(checkpoint.notebookID, summary: "Restaurar · \(checkpoint.summary)", changes: changes, invalidatesProposals: true)
    }
}
