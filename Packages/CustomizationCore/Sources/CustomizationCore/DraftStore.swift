// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct Draft: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var text: String
    public var title: String
    public var workspaceDraftName: String?
    public var fileURL: URL?
    public var bookmark: Data?
    public var fileModificationDate: Date?
    public var encoding: UInt
    public var utf8BOM: Bool
    public var lineEnding: String
    public var syntax: String
    public var isEdited: Bool
    public var selection: NSRange

    public init(id: UUID = UUID(), text: String, title: String, fileURL: URL? = nil, bookmark: Data? = nil,
                encoding: UInt = String.Encoding.utf8.rawValue, utf8BOM: Bool = false, lineEnding: String = "\n",
                syntax: String = "Plain Text", isEdited: Bool = true, selection: NSRange = NSRange(location: 0, length: 0)) {

        self.id = id; self.text = text; self.title = title; self.fileURL = fileURL; self.bookmark = bookmark
        self.encoding = encoding; self.utf8BOM = utf8BOM; self.lineEnding = lineEnding; self.syntax = syntax
        self.isEdited = isEdited; self.selection = selection
    }
}

public struct DraftSession: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public var tabs: [UUID]
        public var selected: UUID
        public var frame: CGRect?

        public init(tabs: [UUID], selected: UUID, frame: CGRect? = nil) {

            self.tabs = tabs
            self.selected = selected
            self.frame = frame
        }
    }

    public var version = 1
    public var drafts: [Draft]
    public var selected: UUID?
    public var closed: [Draft]
    /// Sessions saved before windows could be separated have one implicit window.
    public var windows: [Window]?

    public var windowLayout: [Window] {

        if let windows { return windows }
        guard let selected = self.selected ?? self.drafts.last?.id else { return [] }
        return [Window(tabs: self.drafts.map(\.id), selected: selected)]
    }

    public init(drafts: [Draft], selected: UUID?, closed: [Draft] = [], windows: [Window]? = nil) {

        self.drafts = drafts; self.selected = selected; self.closed = closed
        self.windows = windows
    }
}

public struct DraftMetadata: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var workspaceDraftName: String?
    public var fileURL: URL?
    public var bookmark: Data?
    public var fileModificationDate: Date?
    public var encoding: UInt
    public var utf8BOM: Bool
    public var lineEnding: String
    public var syntax: String
    public var isEdited: Bool
    public var selection: NSRange
    /// Revision number for dirty/untitled drafts stored under `drafts/<id>-<rev>.txt`.
    /// Nil for unmodified on-disk files so plaintext is never duplicated in Application Support.
    public var payloadRevision: Int?

    public init(id: UUID = UUID(), title: String, workspaceDraftName: String? = nil, fileURL: URL? = nil,
                bookmark: Data? = nil, fileModificationDate: Date? = nil, encoding: UInt = String.Encoding.utf8.rawValue,
                utf8BOM: Bool = false, lineEnding: String = "\n", syntax: String = "Plain Text",
                isEdited: Bool = true, selection: NSRange = NSRange(location: 0, length: 0), payloadRevision: Int? = nil) {

        self.id = id; self.title = title; self.workspaceDraftName = workspaceDraftName
        self.fileURL = fileURL; self.bookmark = bookmark; self.fileModificationDate = fileModificationDate
        self.encoding = encoding; self.utf8BOM = utf8BOM; self.lineEnding = lineEnding
        self.syntax = syntax; self.isEdited = isEdited; self.selection = selection
        self.payloadRevision = payloadRevision
    }
}

public struct DraftManifest: Codable, Equatable, Sendable {
    public var version = 2
    public var documents: [DraftMetadata]
    public var selected: UUID?
    public var closed: [DraftMetadata]
    public var windows: [DraftSession.Window]

    public init(documents: [DraftMetadata], selected: UUID?, closed: [DraftMetadata] = [], windows: [DraftSession.Window]) {

        self.documents = documents
        self.selected = selected
        self.closed = closed
        self.windows = windows
    }
}

public struct DraftPayloadKey: Hashable, Sendable {
    public let id: UUID
    public let revision: Int

    public init(id: UUID, revision: Int) {

        self.id = id
        self.revision = revision
    }

    var filename: String { "\(self.id.uuidString)-\(self.revision).txt" }
}

/// Incremental, crash-safe workspace persistence. Clean disk files store only metadata;
/// unsaved/untitled drafts are written individually under `drafts/`.
public final class DraftStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()
    private var latestSequence: UInt64 = 0

    public init(directory: URL) { self.directory = directory }

    private var draftsDirectory: URL { self.directory.appendingPathComponent("drafts", isDirectory: true) }
    private var manifestURL: URL { self.directory.appendingPathComponent("manifest.json") }
    private var previousManifestURL: URL { self.directory.appendingPathComponent("manifest.previous.json") }
    private var legacySessionURL: URL { self.directory.appendingPathComponent("session.json") }
    private var previousLegacySessionURL: URL { self.directory.appendingPathComponent("session.previous.json") }

    public struct LoadedState: Equatable, Sendable {
        public let session: DraftSession
        public let revisions: [UUID: Int]
    }

    public func load() throws -> DraftSession? {

        try self.loadState()?.session
    }

    public func loadState() throws -> LoadedState? {

        try self.lock.withLock {
            if let state = try self.loadManifest() {
                return state
            }
            if let legacy = try self.loadLegacySession() {
                return LoadedState(session: legacy, revisions: [:])
            }
            return nil
        }
    }

    public func saveIncremental(manifest: DraftManifest, dirtyPayloads: [DraftPayloadKey: String], sequence: UInt64? = nil) throws {

        try self.lock.withLock {
            if let sequence {
                guard sequence >= self.latestSequence else { return }
                self.latestSequence = sequence
            }
            // Validate manifest and dirty payload selection bounds in memory before mutating disk state.
            let data = try JSONEncoder().encode(manifest)
            let decoded = try self.decodeManifest(data, validatingPayloads: false)
            for item in decoded.documents + decoded.closed {
                if let revision = item.payloadRevision {
                    let key = DraftPayloadKey(id: item.id, revision: revision)
                    let text: String
                    if let dirtyText = dirtyPayloads[key] {
                        text = dirtyText
                    } else {
                        text = try self.readPayload(id: item.id, revision: revision)
                    }
                    let length = text.utf16.count
                    guard item.selection.location <= length, item.selection.length <= length - item.selection.location else {
                        throw ContentError.invalid("会话备份无效，已保留原备份文件。")
                    }
                }
            }

            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: self.draftsDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])

            if let previousData = try? Data(contentsOf: self.manifestURL),
               (try? self.decodeManifest(previousData, validatingPayloads: true)) != nil {
                try previousData.write(to: self.previousManifestURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.previousManifestURL.path)
            }

            for (key, text) in dirtyPayloads {
                let fileURL = self.draftsDirectory.appendingPathComponent(key.filename)
                try Data(text.utf8).write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }

            try data.write(to: self.manifestURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.manifestURL.path)

            self.pruneOrphanDraftFiles()
        }
    }

    /// Convenience adapter preserving the full-session interface for unit tests and migration callers.
    public func save(_ session: DraftSession) throws {

        let existingRevisions: [UUID: Int] = self.lock.withLock {
            guard let data = try? Data(contentsOf: self.manifestURL),
                  let manifest = try? JSONDecoder().decode(DraftManifest.self, from: data)
            else { return [:] }
            var map: [UUID: Int] = [:]
            for item in manifest.documents + manifest.closed {
                if let revision = item.payloadRevision { map[item.id] = max(map[item.id] ?? 0, revision) }
            }
            return map
        }

        let windows = session.windowLayout
        var dirtyPayloads: [DraftPayloadKey: String] = [:]
        func toMetadata(_ draft: Draft) -> DraftMetadata {
            let needsPayload = draft.isEdited || draft.fileURL == nil
            let revision = needsPayload ? (existingRevisions[draft.id] ?? 0) + 1 : nil
            if let revision {
                dirtyPayloads[DraftPayloadKey(id: draft.id, revision: revision)] = draft.text
            }
            var metadata = DraftMetadata(
                id: draft.id,
                title: draft.title,
                workspaceDraftName: draft.workspaceDraftName,
                fileURL: draft.fileURL,
                bookmark: draft.bookmark,
                fileModificationDate: draft.fileModificationDate,
                encoding: draft.encoding,
                utf8BOM: draft.utf8BOM,
                lineEnding: draft.lineEnding,
                syntax: draft.syntax,
                isEdited: draft.isEdited,
                selection: draft.selection,
                payloadRevision: revision
            )
            metadata.fileModificationDate = draft.fileModificationDate
            return metadata
        }
        let manifest = DraftManifest(
            documents: session.drafts.map(toMetadata),
            selected: session.selected,
            closed: session.closed.map(toMetadata),
            windows: windows
        )
        try self.saveIncremental(manifest: manifest, dirtyPayloads: dirtyPayloads)
    }

    private func loadManifest() throws -> LoadedState? {

        var lastError: (any Error)?
        var foundAny = false
        for url in [self.manifestURL, self.previousManifestURL] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            foundAny = true
            do {
                let data = try Data(contentsOf: url)
                let manifest = try self.decodeManifest(data, validatingPayloads: true)
                let session = try self.materializeSession(from: manifest)
                var revisions: [UUID: Int] = [:]
                for item in manifest.documents + manifest.closed {
                    if let revision = item.payloadRevision { revisions[item.id] = revision }
                }
                return LoadedState(session: session, revisions: revisions)
            } catch {
                lastError = error
            }
        }
        if foundAny, let lastError { throw lastError }
        return nil
    }

    private func loadLegacySession() throws -> DraftSession? {

        var lastError: (any Error)?
        for url in [self.legacySessionURL, self.previousLegacySessionURL] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do { return try self.decodeLegacySession(Data(contentsOf: url)) }
            catch { lastError = error }
        }
        if let lastError { throw lastError }
        return nil
    }

    private func decodeManifest(_ data: Data, validatingPayloads: Bool) throws -> DraftManifest {

        let manifest = try JSONDecoder().decode(DraftManifest.self, from: data)
        guard manifest.version == 2,
              Set(manifest.documents.map(\.id)).count == manifest.documents.count,
              manifest.selected == nil || manifest.documents.contains(where: { $0.id == manifest.selected }),
              (manifest.documents + manifest.closed).allSatisfy({ $0.selection.location >= 0 && $0.selection.length >= 0 })
        else { throw ContentError.invalid("会话备份无效，已保留原备份文件。") }

        let tabs = manifest.windows.flatMap(\.tabs)
        guard tabs.count == manifest.documents.count,
              Set(tabs) == Set(manifest.documents.map(\.id)),
              manifest.windows.allSatisfy({ $0.tabs.contains($0.selected) })
        else { throw ContentError.invalid("会话中的窗口或页签无效，已保留原备份文件。") }

        if validatingPayloads {
            for item in manifest.documents + manifest.closed {
                if let revision = item.payloadRevision {
                    let text = try self.readPayload(id: item.id, revision: revision)
                    let length = text.utf16.count
                    guard item.selection.location <= length, item.selection.length <= length - item.selection.location else {
                        throw ContentError.invalid("会话备份无效，已保留原备份文件。")
                    }
                }
            }
        }
        return manifest
    }

    private func materializeSession(from manifest: DraftManifest) throws -> DraftSession {

        func toDraft(_ item: DraftMetadata) throws -> Draft {
            let text = if let revision = item.payloadRevision {
                try self.readPayload(id: item.id, revision: revision)
            } else {
                ""
            }
            var draft = Draft(
                id: item.id,
                text: text,
                title: item.title,
                fileURL: item.fileURL,
                bookmark: item.bookmark,
                encoding: item.encoding,
                utf8BOM: item.utf8BOM,
                lineEnding: item.lineEnding,
                syntax: item.syntax,
                isEdited: item.isEdited,
                selection: item.selection
            )
            draft.fileModificationDate = item.fileModificationDate
            draft.workspaceDraftName = item.workspaceDraftName
            return draft
        }
        return DraftSession(
            drafts: try manifest.documents.map(toDraft),
            selected: manifest.selected,
            closed: try manifest.closed.map(toDraft),
            windows: manifest.windows
        )
    }

    private func readPayload(id: UUID, revision: Int) throws -> String {

        let key = DraftPayloadKey(id: id, revision: revision)
        let url = self.draftsDirectory.appendingPathComponent(key.filename)
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ContentError.invalid("草稿正文损坏，已保留原备份文件。")
        }
        return text
    }

    private func pruneOrphanDraftFiles() {

        var referenced: Set<String> = []
        for url in [self.manifestURL, self.previousManifestURL] {
            if let data = try? Data(contentsOf: url),
               let manifest = try? JSONDecoder().decode(DraftManifest.self, from: data) {
                for item in manifest.documents + manifest.closed {
                    if let revision = item.payloadRevision {
                        referenced.insert(DraftPayloadKey(id: item.id, revision: revision).filename)
                    }
                }
            }
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: self.draftsDirectory, includingPropertiesForKeys: nil) else { return }
        for file in files where !referenced.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func decodeLegacySession(_ data: Data) throws -> DraftSession {

        let session = try JSONDecoder().decode(DraftSession.self, from: data)
        guard session.version == 1, Set(session.drafts.map(\.id)).count == session.drafts.count,
              session.selected == nil || session.drafts.contains(where: { $0.id == session.selected }),
              (session.drafts + session.closed).allSatisfy({
                  $0.selection.location >= 0 && $0.selection.length >= 0 &&
                  $0.selection.location <= $0.text.utf16.count && $0.selection.length <= $0.text.utf16.count - $0.selection.location
              })
        else { throw ContentError.invalid("会话备份无效，已保留原备份文件。") }
        if let windows = session.windows {
            let tabs = windows.flatMap(\.tabs)
            guard tabs.count == session.drafts.count, Set(tabs) == Set(session.drafts.map(\.id)),
                  windows.allSatisfy({ $0.tabs.contains($0.selected) })
            else { throw ContentError.invalid("会话中的窗口或页签无效，已保留原备份文件。") }
        }
        return session
    }
}
