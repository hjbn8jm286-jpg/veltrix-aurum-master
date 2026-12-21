import CryptoKit
import Foundation

/// Host-side OPERA workspace persistence under the OPERA vault directory (iOS/iPad).
/// AES-256-GCM sealed — same format as Mac `OperaLocalStore`. Honest: Apple path ≠ EL0 svc_aurum.
public final class OperaLocalStore: @unchecked Sendable {
    private let root: URL
    private let fm = FileManager.default
    private let sealKey: SymmetricKey

    public init(root: URL, sealPassphrase: String) {
        self.root = root.appendingPathComponent("opera_workspace", isDirectory: true)
        try? fm.createDirectory(at: self.root, withIntermediateDirectories: true)
        let material = Data("aurum-opera-v1|\(sealPassphrase)".utf8)
        let digest = SHA256.hash(data: material)
        self.sealKey = SymmetricKey(data: Data(digest))
        migratePlaintextIfNeeded()
        migrateLegacyNotesIfNeeded(modeRoot: root)
    }

    private var worksURL: URL { root.appendingPathComponent("works.sealed") }
    private var docsURL: URL { root.appendingPathComponent("docs.sealed") }
    private var tasksURL: URL { root.appendingPathComponent("tasks.sealed") }
    private var metaURL: URL { root.appendingPathComponent("meta.json") }

    public func loadWorks() -> [AurumOperaWorkItem] { loadSealed(worksURL) }
    public func saveWorks(_ items: [AurumOperaWorkItem]) { saveSealed(items, to: worksURL) }

    public func loadDocs() -> [AurumOperaDocItem] { loadSealed(docsURL) }
    public func saveDocs(_ items: [AurumOperaDocItem]) { saveSealed(items, to: docsURL) }

    public func loadTasks() -> [AurumOperaTaskItem] { loadSealed(tasksURL) }
    public func saveTasks(_ items: [AurumOperaTaskItem]) { saveSealed(items, to: tasksURL) }

    public func loadMeta() -> [String: String] {
        guard let data = try? Data(contentsOf: metaURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [
                "format": "aurum-opera-doc-v1",
                "runtime": "apple-ios-opera",
                "sealed": "aes-256-gcm",
                "prisma": "0",
                "production_clearance": "false",
                "live_market": "0",
            ]
        }
        return obj
    }

    public func saveMeta(_ meta: [String: String]) {
        var m = meta
        m["sealed"] = "aes-256-gcm"
        m["format"] = m["format"] ?? "aurum-opera-doc-v1"
        if let data = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    private func loadSealed<T: Decodable>(_ url: URL) -> [T] {
        guard let blob = try? Data(contentsOf: url) else { return [] }
        guard let plain = try? open(blob) else { return [] }
        return (try? JSONDecoder().decode([T].self, from: plain)) ?? []
    }

    private func saveSealed<T: Encodable>(_ items: [T], to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let plain = try? enc.encode(items),
              let sealed = try? seal(plain) else { return }
        try? sealed.write(to: url, options: .atomic)
        var meta = loadMeta()
        meta["updated_at"] = ISO8601DateFormatter().string(from: Date())
        saveMeta(meta)
    }

    private func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: sealKey)
        guard let combined = box.combined else {
            throw NSError(domain: "AURUM.OperaStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "AES-GCM seal produced empty combined box",
            ])
        }
        return combined
    }

    private func open(_ blob: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: blob)
        return try AES.GCM.open(box, using: sealKey)
    }

    private func migratePlaintextIfNeeded() {
        migrateFile(legacyName: "works.json", sealedURL: worksURL, as: AurumOperaWorkItem.self)
        migrateFile(legacyName: "docs.json", sealedURL: docsURL, as: AurumOperaDocItem.self)
        migrateFile(legacyName: "tasks.json", sealedURL: tasksURL, as: AurumOperaTaskItem.self)
    }

    private func migrateFile<T: Codable>(legacyName: String, sealedURL: URL, as type: T.Type) {
        let legacy = root.appendingPathComponent(legacyName)
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: sealedURL.path) else { return }
        guard let data = try? Data(contentsOf: legacy),
              let items = try? JSONDecoder().decode([T].self, from: data) else { return }
        saveSealed(items, to: sealedURL)
        try? fm.removeItem(at: legacy)
    }

    /// One-shot: companion-era `opera_notes.json` → sealed Work items.
    private func migrateLegacyNotesIfNeeded(modeRoot: URL) {
        let notesURL = modeRoot.appendingPathComponent("opera_notes.json")
        guard fm.fileExists(atPath: notesURL.path) else { return }
        guard let data = try? Data(contentsOf: notesURL),
              let notes = try? JSONDecoder().decode([String].self, from: data),
              !notes.isEmpty else {
            try? fm.removeItem(at: notesURL)
            return
        }
        var works = loadWorks()
        for note in notes.reversed() {
            let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            works.insert(AurumOperaWorkItem(kind: "work", body: clean), at: 0)
        }
        saveWorks(works)
        try? fm.removeItem(at: notesURL)
    }
}
