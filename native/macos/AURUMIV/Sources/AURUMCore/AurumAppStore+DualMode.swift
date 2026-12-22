import Foundation

extension AurumAppStore {
    static let productModeDefaultsKey = "aurum.productMode.active"
    static let productModeDefaultKey = "aurum.productMode.default"
    static let rememberProductModeKey = "aurum.productMode.remember"

    /// Application-support / env base that owns `modes/vita` + `modes/opera` + `mode.prefs.json`.
    public var productModeBaseDirectory: URL { vaultRoot }

    public func vaultDirectory(for mode: AurumProductMode) -> URL {
        productModeBaseDirectory
            .appendingPathComponent("modes", isDirectory: true)
            .appendingPathComponent(mode.rawValue, isDirectory: true)
    }

    /// Cross-mode probe: reading the other mode's vault marker with this mode's key material must fail closed.
    public func probeCrossModeIsolation() -> (ok: Bool, detail: String) {
        guard let active = productMode else {
            return (false, "active=select|probe=skipped")
        }
        let other: AurumProductMode = (active == .vita) ? .opera : .vita
        let otherMarker = vaultDirectory(for: other).appendingPathComponent(".aurum_boot_marker.json")
        let otherState = vaultDirectory(for: other).appendingPathComponent("aurum_rust_state.enc")
        let foreignExists = FileManager.default.fileExists(atPath: otherMarker.path)
            || FileManager.default.fileExists(atPath: otherState.path)
        if !foreignExists {
            return (true, "probe-cross=PASS|foreign_vault=absent|active=\(active.rawValue)")
        }
        // Isolation rule: active dataDirectory must never be the foreign vault.
        let foreignRoot = vaultDirectory(for: other).path
        if dataDirectory.path == foreignRoot || dataDirectory.path.hasPrefix(foreignRoot + "/") {
            return (false, "probe-cross=FAIL|foreign_mounted_as_active")
        }
        return (true, "probe-cross=PASS|foreign_vault=present|not_opened|active=\(active.rawValue)")
    }

    public func loadProductModePrefs() {
        migrateLegacyVaultIntoVitaIfNeeded()
        rememberProductMode = UserDefaults.standard.object(forKey: Self.rememberProductModeKey) as? Bool ?? true
        if let raw = UserDefaults.standard.string(forKey: Self.productModeDefaultKey),
           let mode = AurumProductMode(rawValue: raw) {
            defaultProductMode = mode
        }
        if let env = ProcessInfo.processInfo.environment["AURUM_MODE"]?.lowercased(),
           let mode = AurumProductMode(rawValue: env) {
            productMode = mode
            needsModeChooser = false
            return
        }
        if rememberProductMode,
           let raw = UserDefaults.standard.string(forKey: Self.productModeDefaultsKey),
           let mode = AurumProductMode(rawValue: raw) {
            productMode = mode
            needsModeChooser = false
            return
        }
        // File prefs (CONFLUENTIA-compatible shape).
        let prefsURL = productModeBaseDirectory.appendingPathComponent("mode.prefs.json")
        if let data = try? Data(contentsOf: prefsURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let d = obj["default"] as? String, let mode = AurumProductMode(rawValue: d) {
                defaultProductMode = mode
            }
            if rememberProductMode, let last = obj["last"] as? String, let mode = AurumProductMode(rawValue: last) {
                productMode = mode
                needsModeChooser = false
                return
            }
        }
        productMode = nil
        needsModeChooser = true
    }

    public func persistProductModePrefs() {
        UserDefaults.standard.set(rememberProductMode, forKey: Self.rememberProductModeKey)
        if let mode = defaultProductMode {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.productModeDefaultKey)
        }
        if let mode = productMode, rememberProductMode {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.productModeDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.productModeDefaultsKey)
        }
        let obj: [String: Any] = [
            "default": defaultProductMode?.rawValue ?? "vita",
            "last": productMode?.rawValue as Any,
            "remember": rememberProductMode,
            "production_clearance": false,
            "live_market": 0,
        ]
        let dir = productModeBaseDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("mode.prefs.json"), options: .atomic)
        }
    }

    public func enterProductMode(_ mode: AurumProductMode) async {
        shutdown()
        clearModeSessionState()
        productMode = mode
        needsModeChooser = false
        dataDirectory = vaultDirectory(for: mode)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        persistProductModePrefs()
        let env = ProcessInfo.processInfo.environment
        let passOverride = env["AURUM_PASSPHRASE"]
        if mode == .opera {
            do {
                let sealPass: String
                if let passOverride, !passOverride.isEmpty {
                    sealPass = passOverride
                } else {
                    sealPass = try KeychainManager.loadOrCreateVaultSecret(forMode: .opera)
                }
                operaEngine = try OperaEngine(root: dataDirectory, sealPassphrase: sealPass)
                operaStore = OperaLocalStore(root: dataDirectory, sealPassphrase: sealPass)
            } catch {
                errorMessage = error.localizedDescription
                isBooting = false
                needsModeChooser = true
                return
            }
            // Prefer full engine state; keep OperaLocalStore as sealed mirror for docs/works/tasks.
            reloadOperaWorkspace()
            selectedOperaTab = .work
            operaSurfaceLine = operaEngine?.invoke("surface") ?? ""
            _ = operaEngine?.invoke("eco discover")
            _ = operaEngine?.invoke("prisma attest")
        } else {
            operaStore = nil
            operaEngine = nil
            operaLastInvoke = ""
            operaSurfaceLine = ""
            selectedTab = .chat
        }
        let display = env["AURUM_DISPLAY_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        await boot(
            passphraseOverride: passOverride,
            displayName: (display?.isEmpty == false) ? display! : (NSFullUserName().isEmpty ? "Traveler" : NSFullUserName()),
            relayURL: env["AURUM_RELAY_URL"],
            preferZeroPython: env["AURUM_ZERO_PYTHON"] == "1",
            productModeOverride: mode
        )
        let probe = probeCrossModeIsolation()
        if !probe.ok {
            showBannerInternal(aurumText(language, "空间隔离检查异常，请先暂停使用并查看高级诊断。", "Space isolation check failed. Pause and review diagnostics."))
        }
    }

    public func returnToModeChooser() {
        shutdown()
        clearModeSessionState()
        productMode = nil
        needsModeChooser = true
        isBooting = false
        UserDefaults.standard.removeObject(forKey: Self.productModeDefaultsKey)
        persistProductModePrefs()
        showBannerInternal(aurumText(language,"已关闭当前空间","Space closed"))
    }

    public func enterDefaultProductMode() async {
        let mode = defaultProductMode ?? .vita
        await enterProductMode(mode)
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
                "runtime": "apple-host-opera",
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
            // Mirror into OperaLocalStore for sealed file compatibility.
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
        guard productMode == .opera, let engine = operaEngine else {
            return "ERR|E_PERM|not_opera"
        }
        let line = engine.invoke(command)
        operaLastInvoke = line
        reloadOperaWorkspace()
        operaSurfaceLine = engine.invoke("surface")
        return line
    }

    public func addOperaWork(body: String, kind: String = "work") {
        guard productMode == .opera else { return }
        if operaEngine != nil {
            let cmd = kind == "work-letter" ? "work-letter \(body)" : "work \(body)"
            // Auto-establish bilateral relation if idle so full surface is usable.
            ensureOperaRelationActive()
            _ = invokeOpera(cmd)
            return
        }
        guard let store = operaStore else { return }
        var items = operaWorks
        items.insert(AurumOperaWorkItem(kind: kind, body: body), at: 0)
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

    public func ensureOperaRelationActive() {
        guard let engine = operaEngine else { return }
        let phase = engine.state.relPhase
        if phase != "Active" || !engine.state.bound {
            _ = invokeOpera("rel establish peer-opera-counterpart")
        }
    }

    func clearModeSessionState() {
        identity = nil
        bindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
        messages = []
        letters = []
        memories = []
        devices = []
        collabNotes = []
        collabEvents = []
        collabTodos = []
        operaWorks = []
        operaDocs = []
        operaTasks = []
        operaMeta = [:]
        operaStore = nil
        operaEngine = nil
        operaLastInvoke = ""
        operaSurfaceLine = ""
        latestInvite = nil
        rtcSession = nil
        safetyNumber = ""
        safetyVerified = false
    }

    func migrateLegacyVaultIntoVitaIfNeeded() {
        let base = productModeBaseDirectory
        let vita = vaultDirectory(for: .vita)
        let fm = FileManager.default
        try? fm.createDirectory(at: vita, withIntermediateDirectories: true)
        // Never copy a legacy state over a populated mode or alongside a hybrid identity.
        guard let names = try? fm.contentsOfDirectory(atPath: vita.path),
              Set(names).isSubset(of: [".DS_Store", ".aurum_boot_marker.json"]),
              let legacy = try? fm.contentsOfDirectory(atPath: base.path),
              legacy.contains("aurum_rust_state.enc"),
              Set(legacy).isDisjoint(with: ["device", "relay", "vault.sqlite", "client.sqlite", "aurum_client.sqlite3"])
        else { return }
        let state = "aurum_rust_state.enc"
        try? fm.copyItem(at: base.appendingPathComponent(state), to: vita.appendingPathComponent(state))
    }
}
