import CAurumCoreFFI
import Foundation
import SwiftUI
import UIKit

public enum AurumIOSCoreError: Error, LocalizedError {
    case engineClosed
    case rustFailure(String)

    public var errorDescription: String? {
        switch self {
        case .engineClosed: return "AURUM Rust core is not open"
        case .rustFailure(let msg): return msg
        }
    }
}

/// Direct Swift ↔ Rust FFI engine bridge for iOS/iPadOS (uses `AurumCoreFFI.xcframework`:
/// real `vodozemac 0.12` Olm Double Ratchet + AES-256-GCM persistent encrypted state, ZERO Python, ZERO mocks).
public final class IOSRustEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    public static var abiVersion: String {
        guard let ptr = aurum_core_version() else { return "unknown" }
        defer { aurum_string_free(ptr) }
        return String(cString: ptr)
    }

    public init(stateFile: URL, passphrase: String, displayName: String, deviceLabel: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h: OpaquePointer? = stateFile.path.withCString { sp in
            passphrase.withCString { pw in
                displayName.withCString { dn in
                    deviceLabel.withCString { dl in
                        aurum_engine_open(sp, pw, dn, dl, &errPtr)
                    }
                }
            }
        }
        guard let valid = h else {
            let msg: String
            if let e = errPtr {
                defer { aurum_string_free(e) }
                msg = String(cString: e)
            } else {
                msg = "Failed to open Rust core at \(stateFile.path)"
            }
            throw AurumIOSCoreError.rustFailure(msg)
        }
        self.handle = valid
    }

    deinit { close() }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            aurum_engine_close(h)
            handle = nil
        }
    }

    public func invoke(op: String, args: [String: Any] = [:]) throws -> [String: Any] {
        let reqData = try JSONSerialization.data(withJSONObject: ["op": op, "args": args])
        guard let reqStr = String(data: reqData, encoding: .utf8) else {
            throw AurumIOSCoreError.rustFailure("Invalid UTF-8 request")
        }
        let rawResp: String = try lock.withLock {
            guard let h = handle else { throw AurumIOSCoreError.engineClosed }
            guard let ptr = reqStr.withCString({ aurum_engine_invoke_json(h, $0) }) else {
                throw AurumIOSCoreError.rustFailure("NULL FFI response")
            }
            defer { aurum_string_free(ptr) }
            return String(cString: ptr)
        }
        guard let data = rawResp.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AurumIOSCoreError.rustFailure("Invalid JSON from Rust core")
        }
        if (dict["ok"] as? Bool) == true {
            return (dict["data"] as? [String: Any]) ?? [:]
        }
        throw AurumIOSCoreError.rustFailure((dict["error"] as? String) ?? "unknown error")
    }
}

/// Real iOS/iPadOS native AppStore backed by `AurumCoreFFI.xcframework` (Rust `vodozemac 0.12` Olm +
/// AES-256-GCM encrypted persistence + iOS Keychain master passphrase + Face ID / CallKit).
/// Replaces all previous in-memory fake arrays.
@MainActor
public final class AppStore: ObservableObject {
    @Published public var tab: AurumTab = .chat
    @Published public var bound: Bool = false
    @Published public var peerName: String = "未绑定"
    @Published public var aurumDomainUri: String = ""
    @Published public var vmailPrivateAddress: String = ""
    @Published public var safetyNumber: String = ""
    public internal(set) var nativeRelay = AurumZeroPythonRelay()
    @Published var mediaTypes = [String:String]()
    struct WorkspaceRow: Identifiable {
        let id:String
        let title:String
        let detail:String
        let done:Bool?
    }
    @Published var sharedRows = [WorkspaceRow]()
    func changeShared(_ operation:String, args:[String:Any]) {
        guard let engine else { return }
        do {
            _ = try engine.invoke(op:operation,args:args)
            try reloadFromRustCore()
        } catch { lastError = "无法更新记录" }
    }

    @Published var favorites = Set<String>()
    @Published var files = [String:String]()
    @Published var delivery = [String:String]()
    @Published var readSent = Set<String>()
    @Published public var messages: [ChatLine] = []
    @Published public var letters: [LetterItem] = []
    @Published public var memories: [MemoryItem] = []
    @Published public var timeCapsules: [AurumTimeCapsule] = []
    @Published public var language: AurumIOSLanguage = {
        let raw = UserDefaults.standard.string(forKey: AurumIOSLanguage.defaultsKey) ?? AurumIOSLanguage.zh.rawValue
        return AurumIOSLanguage(rawValue: raw) ?? .zh
    }()
    @Published public var quietMode: Bool = true

    public func setLanguage(_ language: AurumIOSLanguage) {
        self.language = language
        UserDefaults.standard.set(language.rawValue, forKey: AurumIOSLanguage.defaultsKey)
    }
    @Published public var readReceiptsEnabled: Bool = false
    @Published public var quietHours = AurumIOSQuietHours()
    @Published public var colorScheme: ColorScheme? = .dark
    @Published public var lastError: String? = nil
    @Published public var bookUnlocked: Bool = false
    @Published public var coreVersion: String = IOSRustEngine.abiVersion
    @Published public var productMode: AurumIOSProductMode? = nil
    @Published public var needsModeChooser: Bool = true
    @Published public var selectedOperaTab: AurumOperaTab = .work
    @Published public var operaWorks: [AurumOperaWorkItem] = []
    @Published public var operaDocs: [AurumOperaDocItem] = []
    @Published public var operaTasks: [AurumOperaTaskItem] = []
    @Published public var operaMeta: [String: String] = [:]
    @Published public var localVid: String = ""
    @Published public var peerVid: String = ""
    @Published public var relationshipId: String = ""
    @Published public var localDisplayName: String = "iPhone Owner"

    public private(set) var identity: DeviceIdentity
    public private(set) var stateFile: URL
    public private(set) var dataRoot: URL
    public private(set) var engine: IOSRustEngine?
    public private(set) var operaStore: OperaLocalStore?
    public private(set) var timeCapsuleStore: AurumTimeCapsuleStore?
    public private(set) var operaEngine: OperaEngine?
    @Published public var operaLastInvoke: String = ""
    @Published public var operaSurfaceLine: String = ""
    private var displayName: String
    private var passphraseOverride: String?

    public init(dataDirectory: URL? = nil, passphraseOverride: String? = nil, displayName: String = "AURUM") {
        self.dataRoot = dataDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AURUMIV-Core", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.dataRoot, withIntermediateDirectories: true)
        // Placeholder until mode chosen — real path is modes/{vita|opera}/aurum_state.enc
        self.stateFile = self.dataRoot.appendingPathComponent("aurum_state.enc")
        self.identity = DeviceIdentity(deviceId:"",label:"iOS")
        self.displayName = displayName
        self.passphraseOverride = passphraseOverride

        if let raw = UserDefaults.standard.string(forKey: "aurum.ios.productMode"),
           let mode = AurumIOSProductMode(rawValue: raw) {
            // Defer heavy open to enterProductMode to keep init lightweight for chooser.
            self.productMode = mode
            self.needsModeChooser = false
            Task { @MainActor in
                if self.productMode == mode && self.engine == nil &&
                    (self.passphraseOverride != nil || UIApplication.shared.applicationState != .background) {
                    self.enterProductMode(mode)
                }
            }
        } else if Self.hasBootstrapPairingEnvironment() {
            self.productMode = .vita
            self.needsModeChooser = false
            Task { @MainActor in
                if self.productMode == .vita && self.engine == nil &&
                    (self.passphraseOverride != nil || UIApplication.shared.applicationState != .background) {
                    self.enterProductMode(.vita)
                }
            }
        } else {
            self.needsModeChooser = true
            self.productMode = nil
        }
    }

    func resumeVault() {
        if let mode = productMode, engine == nil, !needsModeChooser,
           UIApplication.shared.isProtectedDataAvailable {
            enterProductMode(mode)
        }
        nativeRelay.becameActive()
    }

    func refreshMailbox() async {
        guard productMode == .vita, !needsModeChooser, !Task.isCancelled else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {
            // Keep an opted-in request alive without touching locked credentials.
            if UserDefaults.standard.bool(forKey:"aurum.ios.refreshScheduled") {
                AurumZeroPythonRelay.rescheduleWhileLocked()
            }
            return
        }
        if engine == nil, UserDefaults.standard.bool(forKey:"aurum.ios.refreshScheduled") {
            enterProductMode(.vita)
        }
        await nativeRelay.backgroundSync()
    }

    public func enterProductMode(_ mode: AurumIOSProductMode) {
        engine?.close()
        nativeRelay.stop()
        mediaTypes = [:]
        files = [:]; delivery = [:]; readSent = []
        engine = nil
        clearOperaSession()
        sharedRows = []
        favorites = []
        messages = []; letters = []; memories = []; timeCapsules = []
        bound = false; peerName = "未绑定"; safetyNumber = ""
        localVid = ""; peerVid = ""; relationshipId = ""
        productMode = mode
        needsModeChooser = false
        UserDefaults.standard.set(mode.rawValue, forKey: "aurum.ios.productMode")

        guard passphraseOverride != nil || UIApplication.shared.isProtectedDataAvailable else {
            lastError = "设备已锁定，请解锁后继续"
            return
        }
        let modeDir = dataRoot.appendingPathComponent("modes/\(mode.rawValue)", isDirectory: true)
        try? FileManager.default.createDirectory(at: modeDir, withIntermediateDirectories: true)
        // Migrate legacy single-vault into vita once.
        if mode == .vita {
            let legacy = dataRoot.appendingPathComponent("aurum_state.enc")
            let dest = modeDir.appendingPathComponent("aurum_state.enc")
            if FileManager.default.fileExists(atPath: legacy.path),
               !FileManager.default.fileExists(atPath: dest.path) {
                do { try FileManager.default.copyItem(at:legacy,to:dest) }
                catch { lastError = "未能复制原资料，已停止打开以保护原件"; return }
            }
        }
        stateFile = modeDir.appendingPathComponent("aurum_state.enc")
        do {
            let pass: String
            if let passphraseOverride {
                pass = passphraseOverride
                identity = DeviceIdentity(deviceId:"isolated",label:"iOS")
            } else {
                pass = try Self.resolveVaultKey(for:mode,existing:FileManager.default.fileExists(atPath:stateFile.path),
                    read:KeychainStore.read,insert:KeychainStore.set)
                identity = try DeviceIdentity.loadOrCreate()
            }
            timeCapsuleStore = AurumTimeCapsuleStore(root:modeDir,sealPassphrase:pass)
            let eng = try IOSRustEngine(
                stateFile: stateFile,
                passphrase: pass,
                displayName: displayName,
                deviceLabel: identity.label
            )
            engine = eng
            if mode == .vita {
                let mailRelayEnv = ProcessInfo.processInfo.environment["AURUM_RELAY_URL"].flatMap {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.lowercased().hasPrefix("wss://") ? nil : trimmed
                }
                try nativeRelay.attach(root:stateFile.deletingLastPathComponent(),endpoint:mailRelayEnv,
                    engine:{ op,args in try eng.invoke(op:op,args:args) },
                    refresh:{ [weak self] in try? self?.reloadFromRustCore() })
            }
            coreVersion = IOSRustEngine.abiVersion
            try reloadFromRustCore()
            if mode == .vita {
                bootstrapPairingFromEnvironmentIfNeeded()
                CallWake.shared.restoreIfNeeded()
            }
            if mode == .opera {
                operaStore = OperaLocalStore(root: modeDir, sealPassphrase: pass)
                operaEngine = try OperaEngine(root: modeDir, sealPassphrase: pass)
                reloadOperaWorkspace()
                selectedOperaTab = .work
                operaSurfaceLine = operaEngine?.invoke("surface") ?? ""
                _ = operaEngine?.invoke("eco discover")
                _ = operaEngine?.invoke("prisma attest")
            }
            reloadTimeCapsules()
            mergeCapsulesIntoLetters()
            lastError = nil
        } catch {
            if mode == .opera {
                returnToModeChooser()
                lastError = "工作资料无法打开，请检查设备是否已解锁。原文件已保留。"
            } else { lastError = error.localizedDescription }
        }
    }

    public func returnToModeChooser() {
        engine?.close()
        nativeRelay.stop()
        mediaTypes = [:]
        files = [:]; delivery = [:]; readSent = []
        engine = nil
        clearOperaSession()
        timeCapsuleStore = nil
        timeCapsules = []
        productMode = nil
        needsModeChooser = true
        sharedRows = []
        favorites = []
        messages = []; letters = []; memories = []
        localVid = ""; peerVid = ""; relationshipId = ""
        UserDefaults.standard.removeObject(forKey: "aurum.ios.productMode")
    }

    public func reloadOperaWorkspace() {
        if let engine = operaEngine {
            engine.reloadFromDisk()
            let snap = engine.state
            operaWorks = snap.works
            operaDocs = snap.docs
            operaTasks = snap.tasks
            operaMeta = [
                "format": "aurum-opera-doc-v1",
                "runtime": "apple-ios-opera",
                "sealed": "aes-256-gcm",
                "prisma": (snap.prismaBackend == "host" || snap.prismaObjectId != nil) ? "1" : "0",
                "prisma_backend": snap.prismaBackend,
                "rel_phase": snap.relPhase,
                "meet": snap.meetState,
                "vtx": snap.vtxState,
                "vhub": "\(snap.vhubTasks.count)",
                "production_clearance": "false",
                "live_market": "0",
            ]
            if let store = operaStore {
                store.saveWorks(operaWorks)
                store.saveDocs(operaDocs)
                store.saveTasks(operaTasks)
                store.saveMeta(operaMeta)
            }
            return
        }
        guard let store = operaStore else { return }
        operaWorks = store.loadWorks()
        operaDocs = store.loadDocs()
        operaTasks = store.loadTasks()
        operaMeta = store.loadMeta()
    }

    @discardableResult
    public func invokeOpera(_ command: String) -> String {
        guard productMode == .opera, let engine = operaEngine else { return "ERR|E_PERM|not_opera" }
        let line = engine.invoke(command)
        operaLastInvoke = line
        reloadOperaWorkspace()
        operaSurfaceLine = engine.invoke("surface")
        return line
    }

    public func ensureOperaRelationActive() {
        guard let engine = operaEngine else { return }
        if engine.state.relPhase != "Active" || !engine.state.bound {
            _ = invokeOpera("rel establish peer-opera-counterpart")
        }
    }

    public func addOperaWork(body: String, kind: String = "work") {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            ensureOperaRelationActive()
            _ = invokeOpera(kind == "work-letter" ? "work-letter \(body)" : "work \(body)")
            return
        }
        guard let store = operaStore else { return }
        let clean = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var items = operaWorks
        items.insert(AurumOperaWorkItem(kind: kind, body: clean), at: 0)
        operaWorks = items
        store.saveWorks(items)
    }

    public func addOperaDoc(title: String, body: String) {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            ensureOperaRelationActive()
            _ = invokeOpera("doc import \(title)|\(body)")
            return
        }
        guard let store = operaStore else { return }
        var items = operaDocs
        items.insert(AurumOperaDocItem(title: title, body: body), at: 0)
        operaDocs = items
        store.saveDocs(items)
    }

    public func revokeOperaDoc(id: String) {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            _ = invokeOpera("doc revoke \(id)")
            return
        }
        guard let store = operaStore else { return }
        operaDocs = operaDocs.map { doc in
            var d = doc
            if d.id == id { d.revoked = true }
            return d
        }
        store.saveDocs(operaDocs)
    }

    public func addOperaTask(title: String) {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            ensureOperaRelationActive()
            _ = invokeOpera("task create \(title)")
            return
        }
        guard let store = operaStore else { return }
        var items = operaTasks
        items.insert(AurumOperaTaskItem(title: title), at: 0)
        operaTasks = items
        store.saveTasks(items)
    }

    public func setOperaTaskStatus(id: String, status: String) {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            let verb: String
            switch status {
            case "accepted": verb = "accept"
            case "confirmed": verb = "confirm"
            case "delivered": verb = "deliver"
            case "running": verb = "run"
            default: verb = status
            }
            _ = invokeOpera("task \(verb) \(id)")
            return
        }
        guard let store = operaStore else { return }
        operaTasks = operaTasks.map { task in
            var t = task
            if t.id == id { t.status = status }
            return t
        }
        store.saveTasks(operaTasks)
    }

    private func clearOperaSession() {
        operaWorks = []
        operaDocs = []
        operaTasks = []
        operaMeta = [:]
        operaStore = nil
        operaEngine = nil
        operaLastInvoke = ""
        operaSurfaceLine = ""
        selectedOperaTab = .work
    }

    static func resolveVaultKey(for mode:AurumIOSProductMode, existing:Bool,
                                read:(String) throws -> Data?, insert:(Data,String) throws -> Void) throws -> String {
        let account = "aurum-vault-passphrase.\(mode.rawValue)"
        func decode(_ raw:Data) throws -> String {
            guard let text = String(data:raw,encoding:.utf8), !text.isEmpty else { throw URLError(.cannotDecodeContentData) }
            return text
        }
        if let raw = try read(account) { return try decode(raw) }
        if mode == .vita, let legacy = try read("aurum-vault-passphrase") {
            let text = try decode(legacy)
            try insert(legacy,account)
            return text
        }
        guard !existing else { throw URLError(.userAuthenticationRequired) }
        let generated = "AURUM-IOS-\(mode.rawValue)-" + UUID().uuidString
        try insert(Data(generated.utf8),account)
        return generated
    }

    /// Persist Quiet Space into the Rust vault. `quiet_hours` round-trips once the core includes that field.
    public func persistQuiet(
        quietMode newQuiet: Bool? = nil,
        readReceipts newReceipts: Bool? = nil,
        quietHoursEnabled: Bool? = nil,
        quietHoursStart: String? = nil,
        quietHoursEnd: String? = nil
    ) {
        guard let eng = engine else {
            lastError = "核心未打开"
            return
        }
        var args: [String: Any] = [:]
        if let newQuiet { args["quiet_mode"] = newQuiet }
        if let newReceipts { args["read_receipts"] = newReceipts }
        if quietHoursEnabled != nil || quietHoursStart != nil || quietHoursEnd != nil {
            let startRaw = quietHoursStart ?? quietHours.start
            let endRaw = quietHoursEnd ?? quietHours.end
            guard let start = AurumIOSQuietHours.normalizedClock(startRaw),
                  let end = AurumIOSQuietHours.normalizedClock(endRaw) else {
                lastError = "安静时段需要 24 小时制 HH:mm，例如 22:00 与 08:00"
                return
            }
            args["quiet_hours"] = [
                "enabled": quietHoursEnabled ?? quietHours.enabled,
                "start": start,
                "end": end,
            ]
        }
        do {
            _ = try eng.invoke(op: "settings.update", args: args)
            try reloadFromRustCore()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func toggleFavorite(_ id:String) {
        guard let engine else { return }
        do {
            _ = try engine.invoke(op:"message.favorite",args:["msg_id":id,"favorited":!favorites.contains(id)])
            try reloadFromRustCore()
        } catch { lastError = "暂时无法更新收藏" }
    }

    public func reloadFromRustCore() throws {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        let snap = try eng.invoke(op: "core.snapshot")
        if let identity = snap["identity"] as? [String: Any] {
            localVid = (identity["v_id"] as? String) ?? (identity["vid"] as? String) ?? localVid
            localDisplayName = (identity["display_name"] as? String) ?? localDisplayName
        }
        if localVid.isEmpty, let eng = engine {
            if let bundle = try? eng.invoke(op: "identity.bundle") {
                localVid = (bundle["v_id"] as? String) ?? localVid
                localDisplayName = (bundle["display_name"] as? String) ?? localDisplayName
            }
        }
        if let binding = snap["binding"] as? [String: Any], (binding["bound"] as? Bool) == true {
            bound = true
            peerName = (binding["peer_name"] as? String)
                ?? (binding["peer_display_name"] as? String)
                ?? "唯一连接"
            peerVid = (binding["peer_vid"] as? String) ?? peerVid
            relationshipId = (binding["relationship_id"] as? String) ?? relationshipId
            aurumDomainUri = (binding["aurum_domain_uri"] as? String) ?? ""
            vmailPrivateAddress = (binding["self_private_email"] as? String) ?? ""
            safetyNumber = (binding["safety_number"] as? String) ?? ""
        } else if let bs = snap["binding_status"] as? [String: Any],
                  (bs["bound"] as? Bool) == true,
                  let binding = bs["binding"] as? [String: Any] {
            bound = true
            peerName = (binding["peer_display_name"] as? String) ?? (binding["peer_vid"] as? String) ?? "唯一连接"
            peerVid = (binding["peer_vid"] as? String) ?? ""
            relationshipId = (binding["relationship_id"] as? String) ?? ""
            safetyNumber = (snap["safety_number"] as? String) ?? safetyNumber
        } else {
            bound = false
            peerName = "未绑定"
            peerVid = ""
            relationshipId = ""
            aurumDomainUri = ""
            vmailPrivateAddress = ""
            safetyNumber = ""
        }

        delivery = snap["delivery"] as? [String:String] ?? [:]
        readSent = Set(snap["read_sent"] as? [String] ?? [])
        let rawMsgs = ((snap["messages"] as? [[String: Any]]) ?? []).filter { delivery[$0["msg_id"] as? String ?? ""] != "device" }
        mediaTypes = [:]
        files = [:]
        for m in rawMsgs {
            if let id = m["msg_id"] as? String, let att = m["attachment"] as? [String:Any],
               let name = att["filename"] as? String {
                files[id] = name
                mediaTypes[id] = att["mime_type"] as? String
            }
        }
        favorites = Set(rawMsgs.compactMap { $0["starred"] as? Bool == true ? $0["msg_id"] as? String : nil })
        messages = rawMsgs.compactMap { m in
            guard let id = m["msg_id"] as? String, let text = m["body"] as? String else { return nil }
            let dir: ChatLine.Direction = (m["direction"] as? String) == "out" ? .out : .in
            let ts = (m["timestamp"] as? Double) ?? Date().timeIntervalSince1970
            return ChatLine(id: id, direction: dir, text: text, at: Date(timeIntervalSince1970: ts))
        }

        let rawLetters = (snap["letters"] as? [[String: Any]]) ?? []
        letters = rawLetters.compactMap { l in
            guard let id = l["letter_id"] as? String ?? l["id"] as? String else { return nil }
            let title = (l["subject"] as? String) ?? (l["title"] as? String) ?? "私人书信"
            let body = (l["body"] as? String) ?? ""
            let deliver = (l["deliver_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
                ?? (l["unlock_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            let locked = (l["locked"] as? Bool) ?? (deliver.map { $0 > Date() } ?? false)
            return LetterItem(
                id: id,
                title: title,
                body: locked ? "" : body,
                deliverAt: deliver,
                isCapsule: (l["is_capsule"] as? Bool) ?? (deliver != nil),
                locked: locked,
                stationery: (l["stationery"] as? String) ?? "letter"
            )
        }

        var workspace = [WorkspaceRow]()
        for (kind,key) in [("notes","note_id"),("events","event_id"),("todos","todo_id")] {
            for row in snap[kind] as? [[String:Any]] ?? [] {
                guard let id = row[key] as? String, let title = row["title"] as? String else { continue }
                let detail = ["date_iso","notes","content"].compactMap { row[$0] as? String }.joined(separator:" ")
                workspace.append(WorkspaceRow(id:id,title:title,detail:detail,done:row["done"] as? Bool))
            }
        }
        sharedRows = workspace
        let rawMemories = (snap["memories"] as? [[String: Any]])
            ?? (snap["archive_memories"] as? [[String: Any]])
            ?? []
        memories = rawMemories.compactMap { mem in
            guard let id = mem["entry_id"] as? String ?? mem["memory_id"] as? String,
                  let title = mem["title"] as? String else { return nil }
            let body = (mem["body"] as? String) ?? (mem["story"] as? String) ?? ""
            return MemoryItem(id: id, title: title, story: body, starred: (mem["starred"] as? Bool) ?? false)
        }

        if let book = snap["book"] as? [String: Any] {
            bookUnlocked = (book["unlocked"] as? Bool) ?? false
        }
        if let settings = snap["settings"] as? [String: Any] {
            if let quiet = settings["quiet_mode"] as? Bool { quietMode = quiet }
            if let receipts = settings["read_receipts"] as? Bool { readReceiptsEnabled = receipts }
            if let hours = settings["quiet_hours"] as? [String: Any] {
                quietHours.enabled = (hours["enabled"] as? Bool) ?? quietHours.enabled
                if let start = hours["start"] as? String { quietHours.start = start }
                if let end = hours["end"] as? String { quietHours.end = end }
            }
        }
        reloadTimeCapsules()
        mergeCapsulesIntoLetters()
    }

    public func currentConstellation() -> AurumConstellation.Map {
        guard bound, !relationshipId.isEmpty, !localVid.isEmpty, !peerVid.isEmpty else {
            return .unbound
        }
        let starred = memories.filter(\.starred).map {
            AurumConstellation.StarredMemory(
                memoryId: $0.id,
                title: $0.title,
                memoryDate: nil,
                memoryType: "story"
            )
        }
        return AurumConstellation.build(
            relationshipId: relationshipId,
            localVid: localVid,
            peerVid: peerVid,
            localDisplayName: localDisplayName,
            peerDisplayName: peerName,
            starred: starred
        )
    }

    public func reloadTimeCapsules() {
        timeCapsules = timeCapsuleStore?.list() ?? []
    }

    public func mergeCapsulesIntoLetters() {
        let now = Date()
        let mapped = timeCapsules.map { cap -> LetterItem in
            let gate = cap.gated(at: now)
            let unlock = ISO8601DateFormatter().date(from: cap.unlockAt)
            return LetterItem(
                id: cap.capsuleId,
                title: cap.title,
                body: gate.visibleMessage ?? "",
                deliverAt: unlock,
                isCapsule: true,
                locked: !gate.unlocked,
                stationery: "time_capsule"
            )
        }
        let ordinary = letters.filter { $0.stationery != "time_capsule" }
        letters = ordinary + mapped
    }

    @discardableResult
    public func createTimeCapsule(title: String, message: String, unlockAt: Date) -> Bool {
        guard bound, !relationshipId.isEmpty, let store = timeCapsuleStore else {
            lastError = "需先建立唯一连接才能创建时间胶囊"
            return false
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let cap = AurumTimeCapsule(
            relationshipId: relationshipId,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "时间胶囊" : title,
            message: message,
            unlockAt: iso.string(from: unlockAt),
            senderVid: localVid.isEmpty ? identity.deviceId : localVid,
            senderName: localDisplayName
        )
        do {
            _ = try store.upsert(cap)
            reloadTimeCapsules()
            mergeCapsulesIntoLetters()
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    public func toggleMemoryStar(_ item: MemoryItem) {
        guard let eng = engine else { return }
        do {
            _ = try eng.invoke(op: "memory.toggle_star", args: [
                "entry_id": item.id,
                "starred": !item.starred,
            ])
            try reloadFromRustCore()
        } catch {
            // Local optimistic toggle if Rust op unavailable.
            memories = memories.map { m in
                m.id == item.id
                    ? MemoryItem(id: m.id, title: m.title, story: m.story, starred: !m.starred)
                    : m
            }
            lastError = error.localizedDescription
        }
    }

    public func exportPublicBundle() throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        return try eng.invoke(op: "identity.bundle")
    }

    public func bindWithPeerBundle(
        _ peerBundle: [String: Any],
        domainId: String? = nil,
        initiateOlmSession: Bool = true
    ) throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        var args: [String: Any] = [
            "peer_vid": peerBundle["v_id"] as? String ?? "",
            "peer_name": peerBundle["display_name"] as? String ?? "Partner",
            "peer_ed25519_b64": peerBundle["ed25519_b64"] as? String ?? "",
            "peer_curve25519_b64": peerBundle["curve25519_b64"] as? String ?? "",
        ]
        if initiateOlmSession {
            if let otkObj = peerBundle["one_time_key"] as? [String: Any],
               let otk = otkObj["curve25519_b64"] as? String {
                args["peer_otk_b64"] = otk
            } else if let otk = peerBundle["otk_b64"] as? String {
                args["peer_otk_b64"] = otk
            }
        }
        if let dom = domainId {
            args["domain_id"] = dom
        }
        let res = try eng.invoke(op: "binding.bind", args: args)
        try reloadFromRustCore()
        return res
    }

    static func hasBootstrapPairingEnvironment(from env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let selfPair = (env["AURUM_BOOTSTRAP_SELF_PAIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pairingCode = (env["AURUM_BOOTSTRAP_PAIRING_CODE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return selfPair == "1" || !pairingCode.isEmpty
    }

    func bootstrapPairingFromEnvironmentIfNeeded(from env: [String: String] = ProcessInfo.processInfo.environment) {
        guard !bound, engine != nil, Self.hasBootstrapPairingEnvironment(from: env) else { return }
        let pairingCode = (env["AURUM_BOOTSTRAP_PAIRING_CODE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let selfPair = (env["AURUM_BOOTSTRAP_SELF_PAIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let peerBundle: [String: Any]
            if !pairingCode.isEmpty {
                let rawBundle: String
                if pairingCode.hasPrefix("AURUMIV1:") {
                    let card = try PairingCard(pairingCode, own: localVid)
                    rawBundle = card.bundle
                } else {
                    rawBundle = pairingCode
                }
                guard let parsed = try JSONSerialization.jsonObject(with: Data(rawBundle.utf8)) as? [String: Any] else {
                    throw URLError(.cannotParseResponse)
                }
                peerBundle = parsed
            } else if selfPair == "1" {
                let tempFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("aurum-bootstrap-peer-\(UUID().uuidString).enc")
                defer { try? FileManager.default.removeItem(at: tempFile) }
                let peer = try IOSRustEngine(
                    stateFile: tempFile,
                    passphrase: "AURUM-BOOTSTRAP-\(UUID().uuidString)",
                    displayName: "AURUM Peer",
                    deviceLabel: "Peer"
                )
                defer { peer.close() }
                peerBundle = try peer.invoke(op: "identity.bundle")
            } else {
                return
            }
            _ = try bindWithPeerBundle(peerBundle)
            NSLog("[AURUM-Bootstrap] auto-paired bound=%d hasRel=%d hasSafety=%d",
                  bound ? 1 : 0, relationshipId.isEmpty ? 0 : 1, safetyNumber.isEmpty ? 0 : 1)
        } catch {
            NSLog("[AURUM-Bootstrap] auto-pair failed: %@", error.localizedDescription)
        }
    }

    /// Encrypts message via real `vodozemac 0.12` Olm Double Ratchet in Rust and persists locally.
    @discardableResult
    public func sendText(_ text: String) -> [String: Any]? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let eng = engine else { return nil }
        do {
            guard bound else { lastError = "请先配对，草稿已保留"; return nil }
            let env = try eng.invoke(op:"delivery.enqueue",args:["kind":"chat","body":clean])
            nativeRelay.queued()
            try? reloadFromRustCore()
            lastError = nil
            return env
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Receives and decrypts a real `vodozemac 0.12` Olm ciphertext envelope from the unique bound peer.
    @discardableResult
    public func receiveEncryptedEnvelope(_ envelope: [String: Any]) throws -> String {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        let res = try eng.invoke(op: "message.open", args: envelope)
        try reloadFromRustCore()
        return (res["body"] as? String) ?? ""
    }

    @discardableResult
    public func sendPrivateLetter(subject: String, body: String, deliverAt: Date? = nil) throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        if deliverAt == nil {
            let result = try eng.invoke(op:"delivery.enqueue",args:["kind":"letter","body":subject+"\n\n"+body])
            nativeRelay.queued()
            try reloadFromRustCore()
            return result
        }
        var args: [String: Any] = ["subject": subject, "body": body]
        if let d = deliverAt { args["deliver_at"] = UInt64(d.timeIntervalSince1970) }
        let res = try eng.invoke(op: "letter.send_local", args: args)
        try reloadFromRustCore()
        return res
    }

    public func publishTextMemory(title: String, body: String) {
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty, let eng = engine else { return }
        do {
            _ = try eng.invoke(op: "memory.publish", args: [
                "title": title.isEmpty ? "回忆" : title,
                "body": cleanBody,
                "category": "text",
            ])
            try reloadFromRustCore()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func exportPersonalData() throws -> [String: Any] {
        guard let eng = engine else { throw AurumIOSCoreError.engineClosed }
        return try eng.invoke(op: "memory.export")
    }
}

public struct ChatLine: Identifiable {
    public enum Direction { case `in`, out }
    public let id: String
    public let direction: Direction
    public let text: String
    public let at: Date
}

public struct LetterItem: Identifiable {
    public let id: String
    public let title: String
    public let body: String
    public let deliverAt: Date?
    public let isCapsule: Bool
    public let locked: Bool
    public let stationery: String

    public init(
        id: String,
        title: String,
        body: String,
        deliverAt: Date? = nil,
        isCapsule: Bool = false,
        locked: Bool = false,
        stationery: String = "letter"
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.deliverAt = deliverAt
        self.isCapsule = isCapsule
        self.locked = locked
        self.stationery = stationery
    }
}

public struct MemoryItem: Identifiable {
    public let id: String
    public let title: String
    public let story: String
    public let starred: Bool
}

public enum AurumIOSLanguage: String, CaseIterable, Identifiable {
    case zh
    case en
    public static let defaultsKey = "aurum.ios.language"
    public var id: String { rawValue }
    public var label: String { self == .zh ? "中文" : "English" }
}

public struct AurumIOSQuietHours: Equatable {
    public var enabled: Bool
    public var start: String
    public var end: String

    public init(enabled: Bool = false, start: String = "22:00", end: String = "08:00") {
        self.enabled = enabled
        self.start = start
        self.end = end
    }

    public static func normalizedClock(_ raw: String) -> String? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...23).contains(hour),
              (0...59).contains(minute) else { return nil }
        return String(format: "%02d:%02d", hour, minute)
    }
}

public struct DeviceIdentity {
    public let deviceId: String
    public let label: String

    static func loadOrCreate() throws -> DeviceIdentity {
        if let data = try KeychainStore.read(account:"device-id") {
            guard let id = String(data:data,encoding:.utf8), !id.isEmpty else { throw URLError(.cannotDecodeContentData) }
            return DeviceIdentity(deviceId:id,label:"iOS")
        }
        let id = "ios_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)
        try KeychainStore.set(Data(id.utf8), account: "device-id")
        return DeviceIdentity(deviceId: String(id), label: "iOS")
    }
}
