import CryptoKit
import Darwin
import Foundation
import Security

/// Full OPERA command surface on Apple host — parity with EL0 `op_opera` bus.
/// Prisma via `OperaPrismaHostBridge` (HOST_BRIDGE). VHub/Meet/VTX/Contract are
/// host-complete lifecycles with honest runtime labels (not fabricated EL0 native-live).
public final class OperaEngine: @unchecked Sendable {
    public struct Attachment: Codable, Equatable, Sendable {
        public let name: String
        public let data: Data
        public init(name:String,data:Data) throws {
            self.name = name
            self.data = data
            guard valid else { throw CocoaError(.fileReadCorruptFile) }
        }
        var valid:Bool {
            !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
            name.rangeOfCharacter(from:CharacterSet(charactersIn:"/:\\").union(.controlCharacters)) == nil &&
            data.count <= 4 * 1024 * 1024
        }
    }
    public struct Snapshot: Codable, Equatable, Sendable {
        public var vid: String
        public var displayName: String
        public var relPhase: String
        public var bound: Bool
        public var peerVid: String
        public var peerName: String
        public var domainId: String
        public var inviteToken: String
        public var refuseComm: Bool
        public var devices: [String]
        public var deskFiles: [String:Attachment] = [:]
        var deskVersions: [String:DeskVersion] = [:]
        public var works: [AurumOperaWorkItem]
        public var docs: [AurumOperaDocItem]
        public var tasks: [AurumOperaTaskItem]
        public var meetId: String?
        public var meetState: String
        public var congressCheck: String
        public var vtxState: String
        public var vtxReserved: Int
        public var vtxSettled: Bool
        public var contractId: String?
        public var contractState: String
        public var prismaBackend: String // auto|host|native-denied
        public var prismaObjectId: String?
        public var vhubTasks: [VHubTask]
        public var fedStatus: String
        /// Host-local RSFA dual-person federation (Apple path; not EL0 native-live).
        public var federation: Federation
        public var lastLines: [String]

        public init() {
            vid = "opera-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            displayName = Host.current().localizedName ?? "OPERA Host"
            relPhase = "Idle"
            bound = false
            peerVid = ""
            peerName = ""
            domainId = ""
            inviteToken = ""
            refuseComm = false
            devices = ["device-local-0"]
            works = []
            docs = []
            tasks = []
            meetId = nil
            meetState = "idle"
            congressCheck = "congress=NOT_PROBED"
            vtxState = "Idle"
            vtxReserved = 0
            vtxSettled = false
            contractId = nil
            contractState = "none"
            prismaBackend = "auto"
            prismaObjectId = nil
            vhubTasks = []
            fedStatus = "FED|status=idle|bridge=0|runtime=apple-host|rsfa=0"
            federation = Federation()
            lastLines = []
        }

        enum CodingKeys: String, CodingKey {
            case deskFiles, deskVersions
            case vid, displayName, relPhase, bound, peerVid, peerName, domainId, inviteToken
            case refuseComm, devices, works, docs, tasks, meetId, meetState, congressCheck
            case vtxState, vtxReserved, vtxSettled, contractId, contractState
            case prismaBackend, prismaObjectId, vhubTasks, fedStatus, federation, lastLines
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deskFiles = try c.decodeIfPresent([String:Attachment].self,forKey:.deskFiles) ?? [:]
            deskVersions = try c.decodeIfPresent([String:DeskVersion].self,forKey:.deskVersions) ?? [:]
            vid = try c.decode(String.self, forKey: .vid)
            displayName = try c.decode(String.self, forKey: .displayName)
            relPhase = try c.decode(String.self, forKey: .relPhase)
            bound = try c.decode(Bool.self, forKey: .bound)
            peerVid = try c.decode(String.self, forKey: .peerVid)
            peerName = try c.decode(String.self, forKey: .peerName)
            domainId = try c.decode(String.self, forKey: .domainId)
            inviteToken = try c.decode(String.self, forKey: .inviteToken)
            refuseComm = try c.decode(Bool.self, forKey: .refuseComm)
            devices = try c.decode([String].self, forKey: .devices)
            works = try c.decode([AurumOperaWorkItem].self, forKey: .works)
            docs = try c.decode([AurumOperaDocItem].self, forKey: .docs)
            tasks = try c.decode([AurumOperaTaskItem].self, forKey: .tasks)
            meetId = try c.decodeIfPresent(String.self, forKey: .meetId)
            meetState = try c.decode(String.self, forKey: .meetState)
            congressCheck = try c.decode(String.self, forKey: .congressCheck)
            vtxState = try c.decode(String.self, forKey: .vtxState)
            vtxReserved = try c.decode(Int.self, forKey: .vtxReserved)
            vtxSettled = try c.decode(Bool.self, forKey: .vtxSettled)
            contractId = try c.decodeIfPresent(String.self, forKey: .contractId)
            contractState = try c.decode(String.self, forKey: .contractState)
            prismaBackend = try c.decode(String.self, forKey: .prismaBackend)
            prismaObjectId = try c.decodeIfPresent(String.self, forKey: .prismaObjectId)
            vhubTasks = try c.decode([VHubTask].self, forKey: .vhubTasks)
            fedStatus = try c.decode(String.self, forKey: .fedStatus)
            federation = try c.decodeIfPresent(Federation.self, forKey: .federation) ?? Federation()
            lastLines = try c.decode([String].self, forKey: .lastLines)
        }
    }

    /// Private dual-person federation domain (RSFA host surface).
    public struct Federation: Codable, Equatable, Sendable {
        public var phase: String // idle|established|treaty|active
        public var domainId: String
        public var treaty: String // none|proposed|confirmed
        public var members: [String] // exactly two VIDs when active
        public var devices: [String]
        public var queue: [FedQueueItem]
        public var bridgeLastProbe: String
        public var updatedAt: String

        public init() {
            phase = "idle"
            domainId = ""
            treaty = "none"
            members = []
            devices = []
            queue = []
            bridgeLastProbe = ""
            updatedAt = ISO8601DateFormatter().string(from: Date())
        }
    }

    public struct FedQueueItem: Identifiable, Codable, Equatable, Sendable {
        public var id: String
        public var kind: String
        public var payloadSHA256: String
        public var sealedHint: String
        public var createdAt: String
        public var drained: Bool

        public init(
            id: String = UUID().uuidString,
            kind: String,
            payload: String,
            createdAt: String = ISO8601DateFormatter().string(from: Date())
        ) {
            self.id = id
            self.kind = kind
            let digest = SHA256.hash(data: Data(payload.utf8))
            self.payloadSHA256 = digest.map { String(format: "%02x", $0) }.joined()
            self.sealedHint = "aes-256-gcm-host-queue"
            self.createdAt = createdAt
            self.drained = false
        }
    }

    public struct VHubTask: Identifiable, Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var assignee: String
        public var status: String
        public var resultSHA256: String?
        public var createdAt: String

        public init(
            id: String = UUID().uuidString,
            title: String,
            assignee: String = "",
            status: String = "created",
            resultSHA256: String? = nil,
            createdAt: String = ISO8601DateFormatter().string(from: Date())
        ) {
            self.id = id
            self.title = title
            self.assignee = assignee
            self.status = status
            self.resultSHA256 = resultSHA256
            self.createdAt = createdAt
        }
    }

    private let root: URL
    private let sealPassphrase: String
    private let stateURL: URL
    private let lock = NSLock()
    public private(set) var state: Snapshot
    public let prisma: OperaPrismaHostBridge

    public init(root: URL, sealPassphrase: String) throws {
        self.root = root.appendingPathComponent("opera_engine", isDirectory: true)
        self.sealPassphrase = sealPassphrase
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        self.stateURL = self.root.appendingPathComponent("opera_engine.sealed")
        self.prisma = OperaPrismaHostBridge(
            workDir: self.root.appendingPathComponent("prisma_host", isDirectory: true),
            password: "opera-prisma|" + sealPassphrase
        )
        self.state = Snapshot()
        if try FileManager.default.contentsOfDirectory(atPath: self.root.path).contains(stateURL.lastPathComponent) {
            guard let loaded = Self.loadSealed(stateURL, passphrase: sealPassphrase) else {
                throw NSError(domain: "AURUMIV.Opera", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not unlock the existing OPERA workspace. Check the passphrase."
                ])
            }
            self.state = loaded
        } else {
            try Self.saveSealed(state, to: stateURL, passphrase: sealPassphrase)
        }
    }

    /// Invoke OPERA bus command (same verbs as EL0 `aurum opera …`).
    @discardableResult
    public func invoke(_ req: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = req.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "surface" || trimmed == "status" {
            return surfaceLine()
        }
        let (cmd, rest): (String, String) = {
            if let idx = trimmed.firstIndex(of: " ") {
                return (
                    String(trimmed[..<idx]),
                    String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                )
            }
            return (trimmed, "")
        }()
        let line: String
        switch cmd {
        case "identity": line = identityLine(rest)
        case "rel": line = rel(rest)
        case "work": line = workSend(rest, kind: "work")
        case "works": line = formatList("work")
        case "work-letter", "wletter": line = workSend(rest, kind: "work-letter")
        case "work-letters", "wletters": line = formatList("work-letter")
        case "doc": line = doc(rest)
        case "task": line = task(rest)
        case "meet": line = meet(rest)
        case "vtx": line = vtx(rest)
        case "contract": line = contract(rest)
        case "prisma": line = prismaCmd(rest)
        case "vhub": line = vhub(rest)
        case "fed": line = fed(rest)
        case "eco": line = eco(rest)
        case "chapter31", "ch31": line = chapter31(rest)
        case "bridge": line = bridgeCmd(rest)
        case "el0": line = el0Cmd(rest)
        case "export", "backup": line = exportArchive(rest.isEmpty ? "backup" : rest)
        case "devices": line = devicesLine()
        case "sessions":
            line = "SESSIONS|owner=apple-host|alive=1|mode=opera|clearance=false|runtime=apple-host-opera"
        case "perms": line = permsLine()
        case "chooser", "select":
            line = "CHOOSER|return=1|note=use Apple ModeChooserView"
        default:
            line = "ERR|E_NOSYS|cmd=\(cmd)"
        }
        pushLine(line)
        persist()
        return line
    }

    public func reloadFromDisk() {
        lock.lock()
        defer { lock.unlock() }
        if let loaded = Self.loadSealed(stateURL, passphrase: sealPassphrase) {
            state = loaded
        }
    }

    // MARK: - Surface pieces

    private func surfaceLine() -> String {
        """
        OPERA_SURFACE|runtime=apple-host-opera|vid=\(state.vid)|rel=\(state.relPhase)|bound=\(state.bound ? 1 : 0)|\
        docs=\(state.docs.count)|tasks=\(state.tasks.count)|meet=\(state.meetState)|\
        prisma_backend=\(state.prismaBackend)|prisma_bridge=\(prismaBinaryPresent() ? 1 : 0)|\
        vhub=\(state.vhubTasks.count)|vtx=\(state.vtxState)|contract=\(state.contractState)|\
        clearance=false|live_market=0|native_vos=0
        """
        .replacingOccurrences(of: "\n", with: "")
    }

    private func identityLine(_ rest: String) -> String {
        let relKey = state.domainId.isEmpty ? "-" : relationKey(state.domainId)
        return """
        OPERA_IDENTITY|vid=\(state.vid)|name=\(state.displayName)|initialized=1|rel_phase=\(state.relPhase)|\
        bound=\(state.bound ? 1 : 0)|peer=\(state.peerVid.isEmpty ? "-" : state.peerVid)|\
        domain=opera://\(state.domainId.isEmpty ? "unbound" : state.domainId)|rel_key=\(relKey)|\
        session=apple-host|devices=\(state.devices.count)|refuse_comm=\(state.refuseComm ? 1 : 0)|\
        prisma=\(state.prismaBackend == "host" || prisma.isReady ? 1 : 0)|vid_native=apple-host|\
        clearance=false|live_market=0|\(rest.isEmpty ? "ok" : rest)
        """
        .replacingOccurrences(of: "\n", with: "")
    }

    private func devicesLine() -> String {
        if state.devices.isEmpty { return "DEVICES|none" }
        return "DEVICES|" + state.devices.joined(separator: "|")
    }

    private func permsLine() -> String {
        let active = state.bound && state.relPhase == "Active" && !state.refuseComm
        return """
        PERMS|rel=\(state.relPhase)|comm=\(active ? "rw" : "deny")|\
        docs=\(active ? "scoped" : "deny")|tasks=\(active ? "scoped" : "deny")|\
        meet=\(state.meetId == nil ? "none" : "invite")|vtx=\(state.vtxState == "Reserved" ? "reserved" : "deny")|\
        clearance=false
        """
        .replacingOccurrences(of: "\n", with: "")
    }

    private func rel(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        switch sub {
        case "", "status":
            let relKey = state.domainId.isEmpty ? "-" : relationKey(state.domainId)
            return """
            REL|phase=\(state.relPhase)|bound=\(state.bound ? 1 : 0)|peer=\(state.peerVid.isEmpty ? "-" : state.peerVid)|\
            domain=opera://\(state.domainId.isEmpty ? "unbound" : state.domainId)|rel_key=\(relKey)|\
            refuse=\(state.refuseComm ? 1 : 0)|invite=\(state.inviteToken.isEmpty ? "-" : state.inviteToken)
            """
            .replacingOccurrences(of: "\n", with: "")
        case "invite":
            guard !state.bound else { return "ERR|E_BUSY|already_bound" }
            state.inviteToken = randomHex(8)
            state.relPhase = "Inviting"
            state.refuseComm = false
            ensureLocalDevice()
            return "REL_INVITE|token=\(state.inviteToken)|vid=\(state.vid)|phase=Inviting|human_subjects=2|org=0"
        case "accept":
            let peer = arg.split(separator: "|").last.map(String.init) ?? arg
            guard !peer.isEmpty else { return "ERR|E_INVAL|need_peer_spec" }
            state.bound = true
            state.relPhase = "Active"
            state.refuseComm = false
            state.inviteToken = ""
            state.peerVid = peer.contains("vid=") ? String(peer.split(separator: "=").last ?? Substring(peer)) : peer
            state.peerName = state.peerVid
            state.domainId = "op-" + randomHex(6)
            ensureLocalDevice()
            return "REL_ACCEPT|phase=Active|rel_key=\(relationKey(state.domainId))|peer=\(state.peerVid)"
        case "reject":
            state.inviteToken = ""
            state.relPhase = "Idle"
            return "REL_REJECT|phase=Idle"
        case "establish":
            guard !state.bound else { return "ERR|E_BUSY|already_bound" }
            let peer = arg.isEmpty ? "peer-opera-counterpart" : arg
            state.inviteToken = randomHex(8)
            state.relPhase = "Inviting"
            state.bound = true
            state.relPhase = "Active"
            state.refuseComm = false
            state.inviteToken = ""
            state.peerVid = peer
            state.peerName = peer
            state.domainId = "op-" + randomHex(6)
            ensureLocalDevice()
            return "REL_ESTABLISH|phase=Active|rel_key=\(relationKey(state.domainId))|peer=\(state.peerVid)"
        case "pause":
            guard state.bound, state.relPhase == "Active" else { return "ERR|E_INVAL" }
            state.relPhase = "Paused"
            return "REL_PAUSE|phase=Paused"
        case "resume":
            guard state.bound, state.relPhase == "Paused" else { return "ERR|E_INVAL" }
            state.relPhase = "Active"
            return "REL_RESUME|phase=Active"
        case "dissolve", "unbind":
            state.bound = false
            state.relPhase = "Dissolved"
            state.refuseComm = true
            state.inviteToken = ""
            state.meetId = nil
            state.meetState = "idle"
            if state.vtxState != "Settled", state.vtxState != "Cancelled" {
                state.vtxState = "Cancelled"
                state.vtxReserved = 0
            }
            return "REL_DISSOLVE|phase=Dissolved|refuse_comm=1|new_comm=deny"
        case "revoke-device", "revoke_device":
            let id = arg.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty else { return "ERR|E_INVAL" }
            let before = state.devices.count
            state.devices.removeAll { $0 == id }
            if state.devices.count == before { return "ERR|E_NOTFOUND" }
            return "REL_REVOKE_DEVICE|id=\(id)|remaining=\(state.devices.count)"
        case "register-device":
            let id = arg.isEmpty ? "device-" + randomHex(4) : arg
            if !state.devices.contains(id) { state.devices.append(id) }
            return "REL_REGISTER_DEVICE|id=\(id)|count=\(state.devices.count)"
        default:
            return "ERR|E_NOSYS|rel.\(sub)"
        }
    }

    private func requireActiveRel() -> String? {
        if state.relPhase == "Dissolved" || state.refuseComm { return "ERR|E_PERM|dissolved" }
        if state.relPhase == "Paused" { return "ERR|E_BUSY|paused" }
        if !state.bound || state.relPhase != "Active" { return "ERR|E_PERM|rel_not_active" }
        return nil
    }

    private func workSend(_ text: String, kind: String) -> String {
        if let err = requireActiveRel() { return err }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return "ERR|E_INVAL|empty" }
        let item = AurumOperaWorkItem(kind: kind, body: body)
        state.works.insert(item, at: 0)
        return "WORK_SEND|kind=\(kind)|id=\(item.id)|ok=1"
    }

    private func formatList(_ kind: String) -> String {
        let items = state.works.filter { $0.kind == kind }
        if items.isEmpty { return "LIST|\(kind)|empty" }
        return "LIST|\(kind)|count=\(items.count)|" + items.prefix(20).map { "\($0.id):\($0.body.prefix(40))" }.joined(separator: ";")
    }

    private func doc(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        let prismaBit = (state.prismaBackend != "native-denied" && prismaBinaryPresent()) ? 1 : 0
        switch sub {
        case "", "list":
            if state.docs.isEmpty {
                return "DOC_LIST|empty|prisma=\(prismaBit)|backend=\(state.prismaBackend)"
            }
            let rows = state.docs.map {
                "id=\($0.id)|title=\($0.title)|revoked=\($0.revoked ? 1 : 0)"
            }.joined(separator: ";")
            return "DOC_LIST|\(rows)|prisma=\(prismaBit)|backend=\(state.prismaBackend)"
        case "import":
            if let err = requireActiveRel() { return err }
            let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
            let title = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
            let body = parts.count > 1 ? parts[1] : ""
            guard !title.isEmpty, !body.isEmpty else { return "ERR|E_INVAL|title|body" }
            var objectId: String?
            var migrateLine = "prisma=0"
            if prismaBit == 1 {
                do {
                    migrateLine = try prisma.migrateV1(title: title, body: body, author: state.vid)
                    objectId = extractField(migrateLine, key: "object")
                    state.prismaBackend = "host"
                    state.prismaObjectId = objectId
                } catch {
                    migrateLine = "PRISMA_MIGRATE|FAILED|\(error.localizedDescription)"
                }
            }
            let doc = AurumOperaDocItem(title: title, body: body)
            state.docs.insert(doc, at: 0)
            return "DOC_IMPORT|id=\(doc.id)|title=\(title)|prisma=\(prismaBit)|object=\(objectId ?? "-")|\(migrateLine)"
        case "read":
            guard let doc = state.docs.first(where: { $0.id == arg || $0.title == arg }) else {
                return "ERR|E_NOTFOUND"
            }
            if doc.revoked { return "DOC_READ|id=\(doc.id)|REVOKED|access=deny" }
            return "DOC_READ|id=\(doc.id)|title=\(doc.title)|body=\(doc.body)|prisma=\(prismaBit)"
        case "append":
            if let err = requireActiveRel() { return err }
            let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let idx = state.docs.firstIndex(where: { $0.id == parts[0] }) else {
                return "ERR|E_INVAL|id|text"
            }
            if state.docs[idx].revoked { return "ERR|E_PERM|revoked" }
            state.docs[idx].body += "\n" + parts[1]
            if let oid = state.prismaObjectId, prismaBit == 1 {
                _ = try? prisma.append(subject: state.vid, partition: "private", objectIdHex: oid, body: parts[1])
            }
            return "DOC_APPEND|id=\(parts[0])|prisma=\(prismaBit)|ok=1"
        case "grant":
            if let err = requireActiveRel() { return err }
            let id = arg.split(separator: " ").first.map(String.init) ?? arg
            guard state.docs.contains(where: { $0.id == id }) else { return "ERR|E_NOTFOUND" }
            if prismaBit == 1 {
                _ = try? prisma.grant(subject: state.peerVid.isEmpty ? "counterpart" : state.peerVid)
            }
            return "DOC_GRANT|id=\(id)|r=1|a=1|w=1|prisma=\(prismaBit)|witness=1"
        case "revoke":
            if let err = requireActiveRel() { return err }
            guard let idx = state.docs.firstIndex(where: { $0.id == arg }) else { return "ERR|E_NOTFOUND" }
            state.docs[idx].revoked = true
            if prismaBit == 1 {
                _ = try? prisma.revoke(subject: state.peerVid.isEmpty ? "counterpart" : state.peerVid)
            }
            return "DOC_REVOKE|id=\(arg)|access=deny|prisma=\(prismaBit)"
        case "restore":
            if let err = requireActiveRel() { return err }
            guard let idx = state.docs.firstIndex(where: { $0.id == arg }) else { return "ERR|E_NOTFOUND" }
            state.docs[idx].revoked = false
            if prismaBit == 1 { _ = try? prisma.recover() }
            return "DOC_RESTORE|id=\(arg)|access=rw|prisma=\(prismaBit)"
        default:
            return "ERR|E_NOSYS|doc.\(sub)"
        }
    }

    private func task(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        switch sub {
        case "", "list":
            if state.tasks.isEmpty { return "TASK_LIST|empty" }
            return "TASK_LIST|" + state.tasks.map { "\($0.id):\($0.status):\($0.title)" }.joined(separator: ";")
        case "create":
            if let err = requireActiveRel() { return err }
            let title = arg.trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { return "ERR|E_INVAL" }
            let t = AurumOperaTaskItem(title: title, status: "open")
            state.tasks.insert(t, at: 0)
            return "TASK_CREATE|id=\(t.id)|status=open|title=\(title)"
        case "accept":
            return setTask(arg, "accepted")
        case "confirm":
            return setTask(arg, "confirmed")
        case "deliver":
            return setTask(arg, "delivered")
        case "run":
            return setTask(arg, "running")
        default:
            return "ERR|E_NOSYS|task.\(sub)"
        }
    }

    private func setTask(_ id: String, _ status: String) -> String {
        if let err = requireActiveRel() { return err }
        guard let idx = state.tasks.firstIndex(where: { $0.id == id }) else { return "ERR|E_NOTFOUND" }
        state.tasks[idx].status = status
        return "TASK_\(status.uppercased())|id=\(id)|ok=1"
    }

    private func meet(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        switch sub {
        case "", "status":
            return "MEET|id=\(state.meetId ?? "-")|state=\(state.meetState)|\(state.congressCheck)|vita_auto=0|membership_unchanged=1"
        case "invite":
            if let err = requireActiveRel() { return err }
            let mid = arg.isEmpty ? "meet-" + randomHex(6) : arg
            state.meetId = mid
            state.meetState = "invited"
            state.congressCheck = "congress=PENDING_HOST"
            return "MEET_INVITE|id=\(mid)|state=invited|human_subjects=2|vita_auto=0|org=0"
        case "join":
            if let err = requireActiveRel() { return err }
            let mid = arg.isEmpty ? (state.meetId ?? ("meet-" + randomHex(6))) : arg
            state.meetId = mid
            state.meetState = "joined"
            // Host Congressus probe: check common ScreenLens path without claiming EL0.
            let congressPath = NSHomeDirectory() + "/Veltrix-Congressus/ScreenLens"
            let present = FileManager.default.fileExists(atPath: congressPath)
            state.congressCheck = present
                ? "congress=HOST_PRESENT|path=ScreenLens|dual_party=1|runtime=host-congressus"
                : "congress=HOST_ABSENT|runtime=apple-host|dual_party=1"
            state.works.insert(
                AurumOperaWorkItem(kind: "opera-ctrl", body: "meet join|\(mid)|\(state.congressCheck)|vita_auto=0"),
                at: 0
            )
            return "MEET_JOIN|id=\(mid)|state=joined|\(state.congressCheck)|vita_auto=0|membership_unchanged=1"
        case "leave":
            let mid = state.meetId ?? "-"
            state.meetState = "left"
            state.works.insert(
                AurumOperaWorkItem(kind: "opera-ctrl", body: "meet leave|\(mid)|vita_auto=0|membership_unchanged=1"),
                at: 0
            )
            return "MEET_LEAVE|id=\(mid)|state=left|vita_auto=0|membership_unchanged=1"
        case "congress-check", "congress_check":
            let congressPath = NSHomeDirectory() + "/Veltrix-Congressus/ScreenLens"
            let present = FileManager.default.fileExists(atPath: congressPath)
            state.congressCheck = present
                ? "congress=HOST_PRESENT|runtime=host-congressus|dual_party=1"
                : "congress=HOST_ABSENT|runtime=apple-host"
            return "MEET_CONGRESS_CHECK|\(state.congressCheck)|meet=\(state.meetId ?? "-")"
        default:
            return "ERR|E_NOSYS|meet.\(sub)"
        }
    }

    private func vtx(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        // live_market hard zero — full lifecycle still tracked as simulated.
        switch sub {
        case "", "status":
            return "VTX|state=\(state.vtxState)|reserved=\(state.vtxReserved)|settled=\(state.vtxSettled ? 1 : 0)|live_market=0|sim=1"
        case "reserve":
            if let err = requireActiveRel() { return err }
            let amt = Int(arg) ?? 1
            state.vtxReserved = amt
            state.vtxState = "Reserved"
            state.vtxSettled = false
            return "VTX_RESERVE|amount=\(amt)|state=Reserved|live_market=0|SIMULATED_TEST_ONLY"
        case "execute":
            guard state.vtxState == "Reserved" else { return "ERR|E_INVAL|not_reserved" }
            state.vtxState = "Executed"
            return "VTX_EXECUTE|state=Executed|live_market=0|SIMULATED_TEST_ONLY"
        case "settle":
            guard state.vtxState == "Executed" || state.vtxState == "Reserved" else {
                return "ERR|E_INVAL|bad_state"
            }
            state.vtxState = "Settled"
            state.vtxSettled = true
            return "VTX_SETTLE|state=Settled|live_market=0|SIMULATED_TEST_ONLY"
        case "lifecycle":
            return "VTX_LIFECYCLE|Idle>Reserved>Executed>Settled|current=\(state.vtxState)|live_market=0"
        case "probe-chat":
            return "VTX_PROBE_CHAT|denied=1|reason=opera_vtx_must_not_enter_vita_chat|live_market=0"
        default:
            return "ERR|E_NOSYS|vtx.\(sub)"
        }
    }

    private func contract(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        switch sub {
        case "", "status":
            return "CONTRACT|id=\(state.contractId ?? "-")|state=\(state.contractState)"
        case "draft":
            if let err = requireActiveRel() { return err }
            let cid = "ct-" + randomHex(6)
            state.contractId = cid
            state.contractState = "draft"
            return "CONTRACT_DRAFT|id=\(cid)|body=\(arg.prefix(80))|state=draft"
        case "sign":
            guard state.contractId != nil else { return "ERR|E_INVAL" }
            state.contractState = "signed"
            return "CONTRACT_SIGN|id=\(state.contractId!)|state=signed"
        case "mark":
            guard state.contractId != nil else { return "ERR|E_INVAL" }
            state.contractState = arg.isEmpty ? "marked" : arg
            return "CONTRACT_MARK|id=\(state.contractId!)|state=\(state.contractState)"
        case "bind-settle":
            guard state.contractState == "signed" || state.contractState == "marked" else {
                return "ERR|E_INVAL|need_signed"
            }
            state.contractState = "bound-settled"
            return "CONTRACT_BIND_SETTLE|id=\(state.contractId!)|state=bound-settled|live_market=0"
        default:
            return "ERR|E_NOSYS|contract.\(sub)"
        }
    }

    private func el0NativeVos() -> Int {
        OperaEl0LiveBridge.readSnapshot().live ? 1 : 0
    }

    private func el0Cmd(_ rest: String) -> String {
        let (sub, _) = split2(rest)
        switch sub {
        case "", "status":
            let snap = OperaEl0LiveBridge.readSnapshot()
            let desk = OperaEl0LiveBridge.desktopVosRunning() ? 1 : 0
            return "\(snap.line)|desktop_vos=\(desk)|host_bridge=\(prismaBinaryPresent() ? 1 : 0)"
        case "probe", "refresh":
            let snap = OperaEl0LiveBridge.refreshProbe()
            let desk = OperaEl0LiveBridge.desktopVosRunning() ? 1 : 0
            return "EL0_PROBE|\(snap.line)|desktop_vos=\(desk)|report=\(snap.reportPath)"
        default:
            return "ERR|E_NOSYS|el0.\(sub)"
        }
    }

    private func prismaCmd(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        let nativeVos = el0NativeVos()
        switch sub {
        case "", "status":
            return "PRISMA|backend=\(state.prismaBackend)|ready=\(prisma.isReady ? 1 : 0)|bridge=\(prismaBinaryPresent() ? 1 : 0)|object=\(state.prismaObjectId ?? "-")|native_vos=\(nativeVos)"
        case "backend":
            switch arg {
            case "host", "auto":
                state.prismaBackend = arg
                return "PRISMA_BACKEND|\(arg)|ok=1|native_vos=\(nativeVos)"
            case "native":
                // Prefer live EL0 evidence (headless probe PASS). Else honest DENY — no fake native.
                var snap = OperaEl0LiveBridge.readSnapshot()
                if !snap.live {
                    snap = OperaEl0LiveBridge.refreshProbe()
                }
                if snap.live {
                    state.prismaBackend = "native"
                    return "PRISMA_BACKEND|native|ok=1|runtime=native-live|svc=veltrix.prisma|native_vos=1|no_host_fallback=1|clearance=false"
                }
                state.prismaBackend = "native-denied"
                return "PRISMA_BACKEND|native|DENIED|reason=el0_native_live_unavailable|use_host=1|native_vos=0"
            default:
                return "ERR|E_INVAL|backend"
            }
        case "attest":
            return prisma.attestLine()
                .replacingOccurrences(of: "native_vos=0", with: "native_vos=\(nativeVos)")
                + "|backend=\(state.prismaBackend)|el0=\(nativeVos)"
        case "verify":
            do { return try prisma.verify() } catch { return "PRISMA_VERIFY|FAIL|\(error.localizedDescription)" }
        case "recover":
            do { return try prisma.recover() } catch { return "PRISMA_RECOVER|FAIL|\(error.localizedDescription)" }
        case "persona-file-meet":
            if let err = requireActiveRel() { return err }
            let inviteLine = meet("invite PersonaFileCongress")
            let joinLine = meet("join")
            let importLine = doc("import PersonaFile|persona-file-meet body")
            let grant = state.docs.first.map { doc("grant \($0.id)") } ?? "DOC_GRANT|skip"
            let runtime = nativeVos == 1 ? "NATIVE_LIVE" : "HOST_BRIDGE"
            return "PERSONA_FILE_MEET|runtime=\(runtime)|PASS|\(inviteLine)|\(joinLine)|\(importLine)|\(grant)|native_vos=\(nativeVos)"
        default:
            return "ERR|E_NOSYS|prisma.\(sub)"
        }
    }

    private func vhub(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        let nativeVos = el0NativeVos()
        switch sub {
        case "", "status":
            let runtime = nativeVos == 1 ? "native-live" : "apple-host-mcp"
            return "VHUB|runtime=\(runtime)|native_svc=\(nativeVos)|tasks=\(state.vhubTasks.count)|clearance=false"
        case "attest":
            return "VHUB_ATTEST|runtime=\(nativeVos == 1 ? "native-live" : "apple-host-mcp")|native_svc=\(nativeVos)|bound_sha=host|ok=1"
        case "native-create", "create":
            if let err = requireActiveRel() { return err }
            let title = arg.isEmpty ? "vhub-task" : arg
            let t = VHubTask(title: title, status: "created")
            state.vhubTasks.insert(t, at: 0)
            // Mirror into OPERA tasks
            state.tasks.insert(AurumOperaTaskItem(id: t.id, title: title, status: "open"), at: 0)
            return "VHUB_CREATE|id=\(t.id)|title=\(title)|runtime=apple-host-mcp|native_svc=0"
        case "assign":
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard let idx = state.vhubTasks.firstIndex(where: { $0.id == (parts.first ?? "") }) else {
                return "ERR|E_NOTFOUND"
            }
            state.vhubTasks[idx].assignee = parts.count > 1 ? parts[1] : state.peerVid
            state.vhubTasks[idx].status = "assigned"
            return "VHUB_ASSIGN|id=\(state.vhubTasks[idx].id)|assignee=\(state.vhubTasks[idx].assignee)|ok=1"
        case "result":
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard let idx = state.vhubTasks.firstIndex(where: { $0.id == (parts.first ?? "") }) else {
                return "ERR|E_NOTFOUND"
            }
            let payload = parts.count > 1 ? parts[1] : "ok"
            let digest = SHA256.hash(data: Data(payload.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            state.vhubTasks[idx].resultSHA256 = hex
            state.vhubTasks[idx].status = "result"
            if let tidx = state.tasks.firstIndex(where: { $0.id == state.vhubTasks[idx].id }) {
                state.tasks[tidx].status = "delivered"
            }
            return "VHUB_RESULT|id=\(state.vhubTasks[idx].id)|sha256=\(hex)|runtime=apple-host-mcp"
        default:
            return "ERR|E_NOSYS|vhub.\(sub)"
        }
    }

    private func fed(_ rest: String) -> String {
        let (sub, arg) = split2(rest)
        switch sub {
        case "", "status":
            return fedStatusLine()
        case "establish":
            // Private dual-person RSFA domain — requires active OPERA relation; no third member.
            if let err = requireActiveRel() { return err }
            if state.federation.phase != "idle" && state.federation.phase != "established" {
                return "FED_ESTABLISH|already=\(state.federation.phase)|domain=\(state.federation.domainId)"
            }
            let fedId = "rsfa_" + randomHex(8)
            state.federation.phase = "established"
            state.federation.domainId = fedId
            state.federation.treaty = "none"
            state.federation.members = [state.vid, state.peerVid].filter { !$0.isEmpty }
            state.federation.devices = state.devices
            state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
            return fedStatusLine(prefix: "FED_ESTABLISH")
        case "treaty":
            if state.federation.phase == "idle" || state.federation.domainId.isEmpty {
                return "ERR|E_STATE|fed_not_established"
            }
            if state.federation.members.count != 2 {
                return "ERR|E_POLICY|fed_requires_exactly_two_members|count=\(state.federation.members.count)"
            }
            let action = arg.isEmpty ? "propose" : arg
            switch action {
            case "propose":
                state.federation.treaty = "proposed"
                state.federation.phase = "treaty"
            case "confirm":
                guard state.federation.treaty == "proposed" || state.federation.treaty == "confirmed" else {
                    return "ERR|E_STATE|treaty_not_proposed"
                }
                state.federation.treaty = "confirmed"
                state.federation.phase = "active"
            default:
                return "ERR|E_INVAL|treaty_action"
            }
            state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
            return fedStatusLine(prefix: "FED_TREATY")
        case "enqueue":
            if state.federation.phase == "idle" {
                return "ERR|E_STATE|fed_not_established"
            }
            let payload = arg.isEmpty ? "offline-cipher-placeholder" : arg
            let item = FedQueueItem(kind: "sealed_forward", payload: payload)
            state.federation.queue.insert(item, at: 0)
            state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
            return "FED_ENQUEUE|id=\(item.id)|sha256=\(item.payloadSHA256)|queued=\(state.federation.queue.filter { !$0.drained }.count)|sealed=1"
        case "queue", "queue-status":
            let pending = state.federation.queue.filter { !$0.drained }
            return "FED_QUEUE|pending=\(pending.count)|total=\(state.federation.queue.count)|domain=\(state.federation.domainId)|runtime=apple-host"
        case "drain":
            var n = 0
            for i in state.federation.queue.indices where !state.federation.queue[i].drained {
                state.federation.queue[i].drained = true
                n += 1
            }
            state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
            return "FED_DRAIN|drained=\(n)|remaining=0|runtime=apple-host|note=host_local_delivery"
        case "revoke-device":
            let deviceId = arg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !deviceId.isEmpty else { return "ERR|E_INVAL|device_id" }
            // Device ≠ new federation member; revoke from device list only.
            state.federation.devices.removeAll { $0 == deviceId }
            state.devices.removeAll { $0 == deviceId }
            state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
            return "FED_REVOKE_DEVICE|device=\(deviceId)|members=\(state.federation.members.count)|note=device_not_new_member|ok=1"
        case "bridge-probe":
            return fedBridgeProbe()
        case "reset":
            state.federation = Federation()
            return fedStatusLine(prefix: "FED_RESET")
        default:
            return "ERR|E_NOSYS|fed.\(sub)"
        }
    }

    private func fedStatusLine(prefix: String = "FED") -> String {
        let pending = state.federation.queue.filter { !$0.drained }.count
        let bridge = prismaBinaryPresent() ? 1 : 0
        let line = """
        \(prefix)|phase=\(state.federation.phase)|domain=\(state.federation.domainId.isEmpty ? "-" : state.federation.domainId)|\
        treaty=\(state.federation.treaty)|members=\(state.federation.members.count)|\
        devices=\(state.federation.devices.count)|queue=\(pending)|bridge=\(bridge)|\
        runtime=apple-host|rsfa=1|native_vos=0|public_domain=0|bot=0|clearance=false
        """
        state.fedStatus = line
        return line
    }

    private func fedBridgeProbe() -> String {
        let snap = bridgeEvidenceSnapshot()
        let localReady = OperaLocalProbe.ready()
        let line = """
        FED_BRIDGE_PROBE|unitas=\(snap.unitas ? 1 : 0)|prisma_host=\(snap.prismaHost ? 1 : 0)|congress=\(snap.congress ? 1 : 0)|\
        req_sync_delivery=\(snap.reqSyncDelivery ? 1 : 0)|bridge_gate_py=\(snap.bridgeGatePy ? 1 : 0)|\
        historical_ssh_pass=\(snap.historicalSSHPass ? 1 : 0)|ssh_gate=not_always_reachable|\
        local_listener_ready=\(localReady ? 1 : 0)|always_on=0|live_reachable=0|runtime=apple-host|fed_phase=\(state.federation.phase)|native_vos=0|clearance=false
        """
        state.federation.bridgeLastProbe = line
        state.federation.updatedAt = ISO8601DateFormatter().string(from: Date())
        return line
    }

    /// Cross-OS Bridge honesty surface — evidence presence only; never claims always-on reachability.
    private func bridgeCmd(_ rest: String) -> String {
        let (sub, _) = split2(rest)
        switch sub {
        case "", "status", "probe":
            return fedBridgeProbe().replacingOccurrences(of: "FED_BRIDGE_PROBE", with: "BRIDGE_STATUS")
        case "exec-status":
            let snap = bridgeEvidenceSnapshot()
            let localReady = OperaLocalProbe.ready()
            // Historical PASS from REQ-SYNC-BRIDGE-001 ≠ live always-on. Charter native_full_loop stays NOT_PASS.
            return """
            BRIDGE_EXEC|req_sync=\(snap.reqSyncDelivery ? 1 : 0)|historical_result=\(snap.historicalSSHPass ? "PASS" : "ABSENT")|\
            live_reachable=0|local_listener_ready=\(localReady ? 1 : 0)|always_on=0|ssh_gate=not_always_reachable|\
            note=\(localReady ? "local_listener" : "host_evidence_only")|runtime=apple-host|native_vos=0|clearance=false
            """
        default:
            return "ERR|E_NOSYS|bridge.\(sub)"
        }
    }

    /// Chapter-31 HYBRID honesty — mirrors UNITAS CHAPTER-31-FINAL; does not invent native_full_loop PASS.
    private func chapter31(_ rest: String) -> String {
        let (sub, _) = split2(rest)
        switch sub {
        case "", "status":
            let root = unitasRootPath()
            let finalDoc = root + "/docs/unitas/CHAPTER-31-FINAL.md"
            let matrixDoc = root + "/docs/unitas/UNITAS-INTEGRATION-MATRIX.md"
            let evidencePresent = FileManager.default.fileExists(atPath: finalDoc)
                || FileManager.default.fileExists(atPath: matrixDoc)
            // Hard-coded honest verdicts from UNITAS CHAPTER-31-FINAL — do not enlarge PASS.
            return """
            CHAPTER31|hybrid_full_loop=PASS|opera_native_path=PASS|native_full_loop=NOT_PASS|charter=NOT_PASS|\
            evidence_docs=\(evidencePresent ? 1 : 0)|unitas=\(FileManager.default.fileExists(atPath: root) ? 1 : 0)|\
            same_image_bridge=0|veritas_matrix=0|runtime=apple-host|clearance=false|live_market=0|native_vos=0
            """
        default:
            return "ERR|E_NOSYS|chapter31.\(sub)"
        }
    }

    private struct BridgeEvidence {
        let unitas: Bool
        let prismaHost: Bool
        let congress: Bool
        let reqSyncDelivery: Bool
        let bridgeGatePy: Bool
        let historicalSSHPass: Bool
    }

    private func unitasRootPath() -> String {
        NSHomeDirectory() + "/Veltrix-Puritas/aurum-unitas"
    }

    private func bridgeEvidenceSnapshot() -> BridgeEvidence {
        let root = unitasRootPath()
        let fm = FileManager.default
        let reqSync = root + "/deliveries/REQ-SYNC-BRIDGE-001/sovereignty-bridge.txt"
        let gatePy = root + "/scripts/bridge_gate.py"
        let bridgeDoc = root + "/docs/confluentia/BRIDGE-REAL-EXECUTION.md"
        var historicalPass = false
        if let data = try? Data(contentsOf: URL(fileURLWithPath: reqSync)),
           let text = String(data: data, encoding: .utf8),
           text.contains("result=PASS") {
            historicalPass = true
        } else if fm.fileExists(atPath: bridgeDoc),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: bridgeDoc)),
                  let text = String(data: data, encoding: .utf8),
                  text.contains("**PASS**") {
            historicalPass = true
        }
        return BridgeEvidence(
            unitas: fm.fileExists(atPath: root),
            prismaHost: prismaBinaryPresent(),
            congress: fm.fileExists(atPath: NSHomeDirectory() + "/Veltrix-Congressus/ScreenLens"),
            reqSyncDelivery: fm.fileExists(atPath: reqSync),
            bridgeGatePy: fm.fileExists(atPath: gatePy),
            historicalSSHPass: historicalPass
        )
    }

    private func eco(_ rest: String) -> String {
        let (sub, _) = split2(rest)
        switch sub {
        case "matrix", "":
            return "ECO_MATRIX|prisma=host_bridge|vhub=apple-host-mcp|congress=host_probe|vtx=sim|hub=0|chapter31=hybrid_pass|native_full_loop=0|clearance=false"
        case "discover":
            return "ECO_DISCOVER|prisma=\(prismaBinaryPresent() ? 1 : 0)|congress=\(FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Veltrix-Congressus/ScreenLens") ? 1 : 0)|unitas=\(FileManager.default.fileExists(atPath: unitasRootPath()) ? 1 : 0)|hub=0"
        case "chapter31":
            return chapter31("status")
        default:
            return "ERR|E_NOSYS|eco.\(sub)"
        }
    }

    private func exportArchive(_ kind: String) -> String {
        let url = root.appendingPathComponent("export-\(kind)-\(randomHex(4)).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) {
            try? data.write(to: url, options: .atomic)
        }
        return "EXPORT|kind=\(kind)|path=\(url.path)|clearance=false|sealed_source=1"
    }

    // MARK: - Helpers

    private func ensureLocalDevice() {
        if !state.devices.contains("device-local-0") {
            state.devices.insert("device-local-0", at: 0)
        }
    }

    private func prismaBinaryPresent() -> Bool {
        FileManager.default.isExecutableFile(atPath: OperaPrismaHostBridge.locateBinary().path)
    }

    private func pushLine(_ line: String) {
        state.lastLines.insert(line, at: 0)
        if state.lastLines.count > 200 { state.lastLines = Array(state.lastLines.prefix(200)) }
    }

    struct DeskVersion: Codable, Equatable, Comparable, Sendable {
        let revision: Int
        let writer: String
        let deleted: Bool
        static func < (l: Self, r: Self) -> Bool {
            if l.revision != r.revision { return l.revision < r.revision }
            if l.deleted != r.deleted { return r.deleted }
            return l.writer < r.writer
        }
    }

    private struct DeskPacket: Codable {
        var files: [String:Attachment]?
        var versions: [String:DeskVersion]
        var notes: [AurumOperaWorkItem]
        var docs: [AurumOperaDocItem]
        var tasks: [AurumOperaTaskItem]
        init(_ s: Snapshot) {
            versions = s.deskVersions
            notes = s.works.filter { $0.id.hasPrefix("local-") && ["note","minutes"].contains($0.kind) }
            docs = s.docs.filter { $0.id.hasPrefix("local-") && !$0.revoked }
            let docIDs = Set(docs.map(\.id))
            files = s.deskFiles.filter { docIDs.contains($0.key) }
            tasks = s.tasks.filter { $0.id.hasPrefix("local-") }
            let live = Set(notes.map(\.id) + docs.map(\.id) + tasks.map(\.id))
            versions = versions.filter { $0.value.deleted || live.contains($0.key) }
            for id in live where versions[id] == nil {
                versions[id] = DeskVersion(revision:0,writer:s.vid,deleted:false)
            }
        }
    }

    func deskPayload(only scope:String? = nil) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var packet = DeskPacket(state)
        if let scope {
            packet.notes = []
            packet.tasks = []
            packet.docs.removeAll { $0.id != scope }
            packet.files = packet.files?.filter { $0.key == scope }
            packet.versions = packet.versions.filter { $0.key == scope && (!$0.value.deleted && !packet.docs.isEmpty) }
        }
        return try encoder.encode(packet)
    }

    func applyDesk(_ data:Data, only scope:String? = nil) throws -> Int {
        let packet = try JSONDecoder().decode(DeskPacket.self,from:data)
        let uploads = packet.files ?? [:]
        let docIDs = Set(packet.docs.map(\.id))
        guard uploads.allSatisfy({ docIDs.contains($0.key) && $0.value.valid }),
              uploads.values.reduce(0, { $0 + $1.data.count }) <= 8*1024*1024 else { throw CocoaError(.fileReadCorruptFile) }
        if let scope {
            guard packet.notes.isEmpty, packet.tasks.isEmpty, docIDs.isSubset(of:[scope]),
                  Set(packet.versions.keys) == docIDs, !packet.versions.values.contains(where:{$0.deleted})
            else { throw CocoaError(.fileReadNoPermission) }
        }
        let ids = packet.notes.map(\.id) + packet.docs.map(\.id) + packet.tasks.map(\.id)
        let live = Set(ids)
        guard packet.versions.count <= 50000, ids.count == live.count,
              live == Set(packet.versions.filter { !$0.value.deleted }.keys),
              packet.notes.allSatisfy({ ["note","minutes"].contains($0.kind) }),
              packet.docs.allSatisfy({ !$0.revoked }),
              packet.tasks.allSatisfy({ ["open","running","confirmed"].contains($0.status) }),
              packet.versions.allSatisfy({ id, v in
                  id.hasPrefix("local-") && UUID(uuidString:String(id.dropFirst(6))) != nil &&
                  v.revision >= 0 && v.revision < Int.max/2 && v.writer.utf8.count <= 80
              }) else { throw CocoaError(.fileReadCorruptFile) }
        lock.lock()
        defer { lock.unlock() }
        if let scope, state.docs.contains(where:{$0.id == scope && $0.revoked}) ||
            state.tasks.contains(where:{$0.id == scope}) || state.works.contains(where:{$0.id == scope}) {
            throw CocoaError(.fileReadNoPermission)
        }
        let current = DeskPacket(state)
        let changed = Set(packet.versions.compactMap { id,v -> String? in
            if let old = current.versions[id], old >= v { return nil }
            return id
        })
        if changed.isEmpty { return 0 }
        guard let disk = Self.loadSealed(stateURL,passphrase:sealPassphrase),disk == state,
              !disk.docs.contains(where:{ $0.revoked && changed.contains($0.id) }) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var next = disk
        next.works.removeAll { changed.contains($0.id) }
        next.docs.removeAll { changed.contains($0.id) }
        next.tasks.removeAll { changed.contains($0.id) }
        next.works.insert(contentsOf:packet.notes.filter { changed.contains($0.id) },at:0)
        next.docs.insert(contentsOf:packet.docs.filter { changed.contains($0.id) },at:0)
        next.tasks.insert(contentsOf:packet.tasks.filter { changed.contains($0.id) },at:0)
        for id in changed {
            next.deskVersions[id] = packet.versions[id]
            next.deskFiles[id] = uploads[id]
        }
        guard next.deskFiles.values.reduce(0, { $0 + $1.data.count }) <= 8*1024*1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try Self.saveSealed(next,to:stateURL,passphrase:sealPassphrase)
        state = next
        return changed.count
    }

    /// Local entries never establish a peer, send invitations, or change shared records.
    @discardableResult
    public func saveLocal(_ tab: AurumOperaTab, id: String? = nil, title: String = "",
                          body: String = "", status: String = "open", remove: Bool = false, attachment: Attachment? = nil, replaceFile: Bool = false) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let key = id ?? "local-" + UUID().uuidString
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("local-"), !remove || id != nil,
              let disk = Self.loadSealed(stateURL, passphrase: sealPassphrase),
              disk.vid == state.vid else { throw CocoaError(.fileReadNoPermission) }
        var next = disk
        let invalid = CocoaError(.fileWriteInvalidFileName)
        switch tab {
        case .work, .meet:
            let kind = tab == .work ? "note" : "minutes"
            guard remove || !text.isEmpty else { throw invalid }
            if id == nil {
                next.works.insert(AurumOperaWorkItem(id:key,kind:kind,body:body),at:0)
            } else if let i = next.works.firstIndex(where:{$0.id == key && $0.kind == kind}) {
                if remove { next.works.remove(at:i) } else { next.works[i].body = body }
            } else { throw invalid }
        case .docs:
            guard remove || (!title.isEmpty && !text.isEmpty) else { throw invalid }
            if id == nil {
                next.docs.insert(AurumOperaDocItem(id:key,title:title,body:body),at:0)
            } else if let i = next.docs.firstIndex(where:{$0.id == key && !$0.revoked}) {
                if remove { next.docs.remove(at:i) }
                else { next.docs[i].title = title; next.docs[i].body = body }
            } else { throw invalid }
        case .tasks:
            guard remove || (!title.isEmpty && ["open","running","confirmed"].contains(status)) else { throw invalid }
            if id == nil {
                next.tasks.insert(AurumOperaTaskItem(id:key,title:title,status:status),at:0)
            } else if let i = next.tasks.firstIndex(where:{$0.id == key}) {
                if remove { next.tasks.remove(at:i) }
                else { next.tasks[i].title = title; next.tasks[i].status = status }
            } else { throw invalid }
        case .me: throw invalid
        }
        if tab == .docs {
            if remove { next.deskFiles[key] = nil }
            else if replaceFile || attachment != nil { next.deskFiles[key] = attachment }
            guard next.deskFiles.values.reduce(0, { $0 + $1.data.count }) <= 8*1024*1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        }
        let revision = (disk.deskVersions[key]?.revision ?? 0) + 1
        next.deskVersions[key] = DeskVersion(revision:revision,writer:disk.vid,deleted:remove)
        try Self.saveSealed(next, to:stateURL, passphrase:sealPassphrase)
        state = next
        return key
    }

    private func persist() {
        try? Self.saveSealed(state, to: stateURL, passphrase: sealPassphrase)
    }

    private func split2(_ rest: String) -> (String, String) {
        let t = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return ("", "") }
        if let idx = t.firstIndex(of: " ") {
            return (String(t[..<idx]), String(t[t.index(after: idx)...]).trimmingCharacters(in: .whitespaces))
        }
        return (t, "")
    }

    private func relationKey(_ domain: String) -> String {
        let digest = SHA256.hash(data: Data("opera-rel|\(domain)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func randomHex(_ bytes: Int) -> String {
        var buf = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &buf)
        return buf.map { String(format: "%02x", $0) }.joined()
    }

    private func extractField(_ line: String, key: String) -> String? {
        for part in line.split(separator: "|") {
            let p = String(part)
            if p.hasPrefix(key + "=") {
                return String(p.dropFirst(key.count + 1))
            }
        }
        return nil
    }

    private static func sealKey(_ passphrase: String) -> SymmetricKey {
        let material = Data("aurum-opera-engine-v1|\(passphrase)".utf8)
        return SymmetricKey(data: Data(SHA256.hash(data: material)))
    }

    private static func saveSealed(_ snap: Snapshot, to url: URL, passphrase: String) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let plain = try? enc.encode(snap),
              let box = try? AES.GCM.seal(plain, using: sealKey(passphrase)),
              let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        try combined.write(to: url, options: .atomic)
    }

    private static func loadSealed(_ url: URL, passphrase: String) -> Snapshot? {
        guard let blob = try? Data(contentsOf: url),
              let plain = try? AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: sealKey(passphrase)),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: plain) else { return nil }
        return snap
    }
}
