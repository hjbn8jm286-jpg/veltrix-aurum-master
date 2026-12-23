import Foundation
import CryptoKit
import Security
import Network
import UserNotifications
#if os(iOS)
import BackgroundTasks
import UIKit
#else
import AppKit
#endif
import SwiftUI

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct DeliverySummary: Equatable {
    let total: Int
    let messages: Int
    let attachments: Int
    let updates: Int
    let hasBreakdown: Bool

    init(_ status: [String:Any] = [:]) {
        total = max(0, status["pending_count"] as? Int ?? 0)
        let counts = status["pending_summary"] as? [String:Any]
        if let text = counts?["messages"] as? Int, text >= 0, text <= total,
           let files = counts?["attachments"] as? Int, files >= 0, files <= total - text,
           let other = counts?["updates"] as? Int, other == total - text - files {
            (messages, attachments, updates, hasBreakdown) = (text, files, other, true)
        } else {
            (messages, attachments, updates, hasBreakdown) = (0, 0, 0, false)
        }
    }
}

/// One instance per VITA vault. The relay handles ciphertext, never the vault key.
@MainActor
public final class AurumZeroPythonRelay: ObservableObject {
    typealias Object = [String: Any]
    typealias Engine = (String, Object) throws -> Object
    @Published public private(set) var baseURL = ""
    @Published public private(set) var status = "设置消息连接"
    @Published public private(set) var registered = false
    @Published public private(set) var busy = false
    @Published private(set) var summary = DeliverySummary()
    public var pending: Int { summary.total }
    var canRetry: Bool { !busy && !baseURL.isEmpty && !disconnected && !suspended }
    var queueHint: String {
        if pending == 0 { return "本机没有待发项。对方是否收到，请查看消息状态。" }
        if baseURL.isEmpty { return "待发内容已保存在本机。请先设置消息服务地址。" }
        if paused { return "投递已暂停。请检查配对和中继设置，再点重试。" }
        if disconnected { return "当前离线。恢复网络后，应用会在前台自动补发。" }
        if busy { return "正在同步。已确认的项目会从队列移除。" }
        if retryAt != nil { return "连接中断，应用将在前台自动重试。" }
        return "待发内容已保存在本机，重新打开应用后可继续发送。"
    }
    private func updateQueue(_ status: Object) {
        let value = DeliverySummary(status)
        if value != summary { summary = value }
        let rows = value.total == 0 ? [] : ((try? invoke?("delivery.items",[:])["items"] as? [Object]) ?? [])
        let fresh = rows.compactMap { row -> PendingItem? in
            guard let id = row["id"] as? String else { return nil }
            return PendingItem(id:id,file:row["file"] as? Bool == true,attempted:row["attempted"] as? Bool == true)
        }
        if fresh != items { items = fresh }
    }

    private func refreshQueue() {
        if let invoke, let status = try? invoke("delivery.status", [:]) {
            updateQueue(status)
        }
    }
    private(set) var authDeviceId = ""
    private(set) var authVid = ""
    private var deviceToken = ""
    @Published private(set) var libraryRevision = UUID()
    @Published private(set) var refreshResult = ""
    private var window: Task<Void, Never>?
    private var windowID: UUID?
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private var invoke: Engine?
    private var refresh: (() -> Void)?
    private var preferencesKey = ""
    @Published public private(set) var lastSuccess: Date?
    @Published public private(set) var noticeEnabled = false
    @Published public private(set) var noticeHint = ""
    @Published public private(set) var refreshEnabled = false
    @Published public private(set) var refreshHint = ""
    @Published public private(set) var retryAt: Date?
    private var monitor: NWPathMonitor?
    private var disconnected = false
    private var suspended = false
    private var paused = false
    private var cursor: Int64 = 0
    private var revisit: Date?
    private var more = false
    private var failures = 0
    private var canWait = false
    private var probeAfter: Date?
    @Published private(set) var fastDelivery = false
    @Published private(set) var awaitingHandshake = false
    private var lastNotice: ContinuousClock.Instant?
    private var noticeRevision = UUID()
    private let useSystemServices: Bool
    private static let noticeID = "com.veltrix.aurumiv.mailbox"
    nonisolated public static let refreshID = "com.veltrix.aurumiv.refresh"
    private let credentials: (String) throws -> String
    private static let session = makeSession(transfer:false)
    private static let fileSession = makeSession(transfer:true)
    private static func makeSession(transfer:Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = transfer ? 45 : 12
        config.timeoutIntervalForResource = transfer ? 180 : 25
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    init(credentials: ((String) throws -> String)? = nil) {
        // XCTest and command line hosts do not have an application notification center.
        let application = Bundle.main.object(forInfoDictionaryKey:"CFBundlePackageType") as? String == "APPL"
        self.useSystemServices = credentials == nil && application && Bundle.main.bundleURL.pathExtension == "app"
        self.credentials = credentials ?? Self.credential
    }
    private static func credential(_ account: String) throws -> String {
        let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"com.veltrix.aurumiv.relay.v1", kSecAttrAccount as String:account]
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(search as CFDictionary, &result)
        if code == errSecSuccess, let data = result as? Data, let value = String(data:data,encoding:.utf8) {
            return value
        }
        guard code == errSecItemNotFound else { throw URLError(.userAuthenticationRequired) }
        var bytes = [UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,32,&bytes) == errSecSuccess else { throw URLError(.unknown) }
        let token = Data(bytes).base64EncodedString()
        var add = query
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(add as CFDictionary,nil) == errSecSuccess else { throw URLError(.userAuthenticationRequired) }
        return token
    }

    func stop() {
        introduction = .start
        mirror.stop()
        resetTransport()
        awaitingHandshake = false
        if noticeEnabled { clearNotices() }
        noticeEnabled = false
        refreshEnabled = false
        refreshHint = ""
        noticeHint = ""
        preferencesKey = ""
        generation = UUID()
        registered = false
        busy = false
        deviceToken = ""
        cache = nil
        items = []
        retryTarget = nil
        problem = [:]
        transfer = nil
        collected = nil
        invoke = nil
        refresh = nil
        authDeviceId = ""
        authVid = ""
        summary = DeliverySummary()
        baseURL = ""
        failures = 0
        status = "设置消息连接"
    }

    func attach(root: URL? = nil, endpoint: String?, engine: @escaping Engine, refresh: @escaping () -> Void) throws {
        stop()
        let snap = try engine("core.snapshot", [:])
        guard let id = (snap["devices"] as? [Object])?.first?["device_id"] as? String,
              let vid = (snap["identity"] as? Object)?["v_id"] as? String else { throw URLError(.cannotParseResponse) }
        authDeviceId = id
        authVid = vid
        preferencesKey = "AurumRelay.\(id)"
        noticeEnabled = useSystemServices && UserDefaults.standard.bool(forKey:preferencesKey + ".notice")
        #if os(iOS)
        refreshEnabled = useSystemServices && UserDefaults.standard.bool(forKey:preferencesKey + ".refresh")
        suspended = useSystemServices && UIApplication.shared.applicationState == .background
        #endif
        cache = root?.appendingPathComponent("encrypted-parts",isDirectory:true)
        self.invoke = engine
        introduction = restoredIntroduction()
        let state = try engine("delivery.status",[:])
        let link = state["binding"] as? Object
        awaitingHandshake = link?["session_ready"] as? Bool == false
        self.refresh = refresh
        updateQueue(state)
        configure(endpoint ?? UserDefaults.standard.string(forKey:preferencesKey) ?? "", save:false)
    }

    static func normalized(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let parts = URLComponents(string:text), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1","[::1]"].contains(host)) else { return nil }
        return url.absoluteString.hasSuffix("/") ? String(url.absoluteString.dropLast()) : url.absoluteString
    }

    func configure(_ raw: String, save: Bool = true) {
        guard invoke != nil else { return }
        let clean = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard clean.isEmpty || Self.normalized(clean) != nil else {
            status = "地址无效，请使用 HTTPS 根地址"
            return
        }
        resetTransport()
        generation = UUID()
        busy = false
        registered = false
        failures = 0
        deviceToken = ""
        baseURL = Self.normalized(clean) ?? ""
        if save { UserDefaults.standard.set(baseURL,forKey:preferencesKey) }
        status = baseURL.isEmpty ? "设置消息连接" : "等待连接"
        if useSystemServices, !baseURL.isEmpty, !baseURL.hasPrefix("http://") {
            let current = generation
            let path = NWPathMonitor()
            monitor = path
            path.pathUpdateHandler = { [weak self] update in
                let connected = update.status != .unsatisfied
                Task { @MainActor in
                    guard let self, self.generation == current else { return }
                    self.networkChanged(connected)
                }
            }
            path.start(queue: DispatchQueue(label:"aurum.vita.path"))
        }
        scheduleRefresh()
        kick()
    }

    private func resetTransport() {
        canWait = false
        fastDelivery = false
        probeAfter = nil
        lastNotice = nil
        noticeRevision = UUID()
        window?.cancel()
        window = nil
        windowID = nil
        refreshResult = ""
        libraryRevision = UUID()
        monitor?.cancel()
        monitor = nil
        worker?.cancel()
        worker = nil
        cursor = 0
        revisit = nil
        disconnected = false
        paused = false
        more = false
        retryAt = nil
        lastSuccess = nil
        #if os(iOS)
        if useSystemServices, !preferencesKey.isEmpty {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:Self.refreshID)
            UserDefaults.standard.set(false,forKey:"aurum.ios.refreshScheduled")
        }
        #endif
    }

    func networkChanged(_ available: Bool) {
        guard !baseURL.isEmpty, disconnected == available else { return }
        disconnected = !available
        if available {
            failures = 0
            retryAt = nil
            if !paused { kick() }
        } else {
            worker?.cancel()
            worker = nil
            retryAt = nil
            if !paused { status = "离线，联网后自动补发" }
        }
    }

    public func becameActive() {
        suspended = false
        lastNotice = nil
        if noticeEnabled {
            clearNotices()
            Task { [weak self] in await self?.updateNoticePermission() }
        }
        window?.cancel()
        if !paused && !busy { kick() }
    }

    public func enteredBackground() {
        mirror.stop()
        suspended = true
        worker?.cancel()
        worker = nil
        scheduleRefresh()
    }

    public func backgroundSync() async {
        #if os(iOS)
        guard refreshEnabled, useSystemServices, suspended, !baseURL.isEmpty else { return }
        scheduleRefresh()
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        await runRefreshWindow()
        #endif
    }

    // A bounded, cancellable pass. No concurrent foreground and background drains.
    func runRefreshWindow(budget: Duration = .seconds(18)) async {
        guard suspended, !Task.isCancelled, window == nil, !paused, !baseURL.isEmpty else { return }
        guard !disconnected else { refreshResult = "离线，已保留待同步内容"; return }
        let id = UUID()
        windowID = id
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.busy && !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(40))
            }
            for _ in 0..<4 {
                guard self.windowID == id, self.suspended, !self.paused, !self.disconnected,
                      !Task.isCancelled else { return }
                let before = self.lastSuccess
                await self.sync(background:true)
                guard !Task.isCancelled, self.windowID == id else { return }
                guard let finished = self.lastSuccess, finished != before else {
                    self.refreshResult = "后台刷新未完成，待下次同步"
                    return
                }
                self.refreshResult = finished.formatted(date:.omitted,time:.shortened) +
                    (self.more ? " 已部分同步，剩余内容待续" : " 后台刷新完成")
                if !self.more { return }
                await Task.yield()
            }
        }
        window = task
        let timeout = Task {
            do { try await Task.sleep(for: budget) } catch { return }
            task.cancel()
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        timeout.cancel()
        guard windowID == id else { return }
        window = nil
        windowID = nil
        if task.isCancelled { refreshResult = "刷新中断，未完成的内容将自动续传" }
        if !suspended && !busy { kick() }
    }

    func setRefresh(_ enabled: Bool) {
        guard useSystemServices, invoke != nil else { return }
        if !enabled { window?.cancel() }
        refreshEnabled = enabled
        UserDefaults.standard.set(enabled,forKey:preferencesKey + ".refresh")
        scheduleRefresh()
    }

    #if os(iOS)
    static func rescheduleWhileLocked() {
        let request = BGAppRefreshTaskRequest(identifier:refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow:900)
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    private func scheduleRefresh() {
        #if os(iOS)
        guard useSystemServices else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:Self.refreshID)
        UserDefaults.standard.set(refreshEnabled && !baseURL.isEmpty && !paused,forKey:"aurum.ios.refreshScheduled")
        refreshHint = ""
        guard refreshEnabled, !baseURL.isEmpty, !paused else { return }
        let request = BGAppRefreshTaskRequest(identifier:Self.refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow:900)
        do {
            try BGTaskScheduler.shared.submit(request)
            refreshHint = "已申请，执行时间由系统决定"
        } catch { refreshHint = "系统未接受刷新请求，请检查后台 App 刷新设置" }
        #endif
    }

    private func clearNotices() {
        guard useSystemServices, !preferencesKey.isEmpty, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers:[Self.noticeID])
        center.removeDeliveredNotifications(withIdentifiers:[Self.noticeID])
    }

    func updateNoticePermission() async {
        guard noticeEnabled, useSystemServices else { return }
        let id = noticeRevision
        let permission = await UNUserNotificationCenter.current().notificationSettings()
        guard noticeEnabled, noticeRevision == id else { return }
        noticeHint = permission.authorizationStatus == .denied ? "系统通知已关闭，请在系统设置中允许通知。" : ""
    }

    func setNotices(_ enabled: Bool) async {
        guard useSystemServices, invoke != nil, Bundle.main.bundleIdentifier != nil else { return }
        noticeRevision = UUID()
        let id = noticeRevision
        var allowed = false
        if enabled {
            allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert])) == true
        }
        guard id == noticeRevision else { return }
        noticeEnabled = allowed
        noticeHint = enabled && !allowed ? "未获系统授权，请检查通知设置" : ""
        UserDefaults.standard.set(allowed,forKey:preferencesKey + ".notice")
        if !allowed { lastNotice = nil; clearNotices() }
    }

    static func allowsNotice(_ settings:Object, at date:Date, calendar:Calendar = .current) -> Bool {
        guard settings["quiet_mode"] as? Bool == false,
              let hours = settings["quiet_hours"] as? Object,
              let enabled = hours["enabled"] as? Bool else { return false }
        if !enabled { return true }
        func minutes(_ field:String) -> Int? {
            guard let value = hours[field] as? String else { return nil }
            let parts = value.split(separator:":",omittingEmptySubsequences:false)
            guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
                  (0...23).contains(h), (0...59).contains(m) else { return nil }
            return h*60+m
        }
        guard let start = minutes("start"), let end = minutes("end"), start != end else { return false }
        let now = calendar.component(.hour,from:date)*60 + calendar.component(.minute,from:date)
        return start < end ? now < start || now >= end : now >= end && now < start
    }

    static func isNewContent(_ result:Object) -> Bool {
        result["received"] as? Bool == true && result["duplicate"] as? Bool != true &&
            ["chat","file","letter"].contains(result["kind"] as? String ?? "")
    }

    nonisolated static func noticeDue(last: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        guard let last else { return true }
        return now >= last + .seconds(12)
    }

    private func notifyIfNeeded() {
        guard noticeEnabled, useSystemServices, let settings = try? invoke?("delivery.status",[:]),
              Self.allowsNotice(settings, at:Date()) else { return }
        #if os(iOS)
        guard UIApplication.shared.applicationState == .background else { return }
        #else
        guard !NSApp.isActive else { return }
        #endif
        let now = ContinuousClock.now
        guard Self.noticeDue(last:lastNotice, now:now) else { return }
        lastNotice = now
        let revision = noticeRevision
        let content = UNMutableNotificationContent()
        content.title = "AURUM IV"
        content.body = "有新消息，请打开应用查看。"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:Self.noticeID,content:content,trigger:nil),
                                                 withCompletionHandler:{ [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.noticeRevision == revision, self.lastNotice == now else { return }
                self.lastNotice = nil
                self.noticeHint = "系统未能发送提醒，请检查通知设置。"
            }
        })
    }

    public func retry() {
        guard canRetry else { return }
        paused = false
        failures = 0
        cursor = 0
        revisit = nil
        retryAt = nil
        scheduleRefresh()
        kick()
    }

    static func delay(_ failures:Int) -> Int { min(60, 3 * (1 << max(0,min(5,failures)))) }

    // Never occupy the sync lock while idle. Local sends cancel this request.
    private func waitForMail() async -> Bool {
        guard canWait, failures == 0, !more, !busy, !Task.isCancelled,
              probeAfter.map({ $0 <= Date() }) ?? true else { return false }
        let current = generation
        let began = ContinuousClock.now
        do {
            let hint = try await request("/v1/native/wait?after=\(cursor)&wait_ms=6000")
            guard !Task.isCancelled, current == generation else { return false }
            if hint["state"] as? String == "poll" {
                fastDelivery = false
                probeAfter = Date(timeIntervalSinceNow:7)
                return false
            }
            guard let state = hint["state"] as? String,
                  state == "ready" || (state == "idle" && ContinuousClock.now - began >= .seconds(1))
            else { throw URLError(.badServerResponse) }
            fastDelivery = true
            if state == "ready" { try await Task.sleep(for:.milliseconds(35)) }
            return true
        } catch {
            guard !Task.isCancelled, current == generation else { return false }
            // The hint is optional. Do not pause delivery if a proxy blocks it.
            fastDelivery = false
            probeAfter = Date(timeIntervalSinceNow:60)
            return false
        }
    }

    func kick() {
        guard !baseURL.isEmpty, !busy, !paused, !suspended, !disconnected else { return }
        worker?.cancel()
        let current = generation
        worker = Task { [weak self] in
            while !Task.isCancelled, self?.generation == current {
                await self?.sync()
                guard self?.generation == current, self?.paused == false, self?.disconnected == false,
                      self?.suspended == false else { return }
                if await self?.waitForMail() == true { continue }
                guard !Task.isCancelled else { return }
                let seconds = Self.delay(self?.failures ?? 0)
                let drain = self?.more == true && self?.failures == 0
                try? await Task.sleep(nanoseconds:drain ? 200_000_000 : UInt64(seconds) * 1_000_000_000)
            }
        }
    }

    private func request(_ path: String, body: Object? = nil, auth: Bool = true) async throws -> Object {
        guard let url = URL(string:baseURL + path), !baseURL.isEmpty else { throw URLError(.badURL) }
        let current = generation
        var request = URLRequest(url:url)
        if auth {
            guard registered else { throw URLError(.userAuthenticationRequired) }
            request.setValue("Bearer \(deviceToken)",forHTTPHeaderField:"Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        let (data, response) = try await Self.session.data(for:request)
        guard generation == current, !Task.isCancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 { registered = false }
            throw NSError(domain:"AURUM.Relay",code:http.statusCode)
        }
        guard let obj = try JSONSerialization.jsonObject(with:data) as? Object, obj["ok"] as? Bool == true else {
            throw URLError(.cannotParseResponse)
        }
        return obj
    }

    func sync(background:Bool = false) async {
        guard !busy, !disconnected, !paused, (!suspended || background), !Task.isCancelled, !baseURL.isEmpty, let engine = invoke else { return }
        let current = generation
        busy = true
        canWait = false
        var changed = false
        var newContent = false
        var sending:String?
        more = false
        defer {
            if generation == current {
                busy = false
                if !canWait || failures > 0 { fastDelivery = false }
                if changed {
                    libraryRevision = UUID()
                    refreshQueue()
                    refresh?()
                }
                if newContent { notifyIfNeeded() }
                if (Task.isCancelled || background) && !suspended && !disconnected && !paused { kick() }
            }
        }
        do {
            let snap = try engine("delivery.status",[:])
            updateQueue(snap)
            guard let link = snap["binding"] as? Object, let domain = link["domain_id"] as? String,
                  let peer = link["peer_vid"] as? String, let relationship = link["relationship_id"] as? String else {
                status = "等待配对"
                return
            }
            awaitingHandshake = link["session_ready"] as? Bool == false
            if !registered {
                let identity = try engine("identity.bundle",[:])
                let token = try credentials(baseURL + "|" + authDeviceId)
                let registration = try await request("/v1/native/register",body:[
                    "v_id":authVid, "device_id":authDeviceId, "registration_secret":token,
                    "ed25519_b64":identity["ed25519_b64"] ?? "", "curve25519_b64":identity["curve25519_b64"] ?? ""
                ],auth:false)
                guard registration["v_id"] as? String == authVid, registration["device_id"] as? String == authDeviceId,
                      registration["device_token"] as? String == token else { throw URLError(.userAuthenticationRequired) }
                deviceToken = token
                registered = true
            }
            let pair = try await request("/v1/native/bind_announce",body:["domain_id":domain,"relationship_id":relationship,"peer_vid":peer])
            let isFirst = pair["vid_a"] as? String == authVid
            guard pair["ready"] as? Bool == true,
                  pair[isFirst ? "vid_b" : "vid_a"] as? String == peer,
                  pair[isFirst ? "device_a" : "device_b"] as? String == authDeviceId,
                  let device = pair[isFirst ? "device_b" : "device_a"] as? String else {
                status = "等待对方连接"
                return
            }
            // Do not let an unreadable prefix starve later valid messages.
            if let due = revisit, Date() >= due {
                cursor = 0
                revisit = nil
            }
            for _ in 0..<(background ? 1 : 4) {
                try Task.checkCancellation()
                let inbox = try await request("/v1/native/pull?after=\(cursor)&limit=32")
                guard let rows = inbox["envelopes"] as? [Object], rows.count <= 200 else {
                    throw URLError(.cannotParseResponse)
                }
                let paged = inbox["next_after"] != nil
                canWait = paged && (inbox["wait_ms_max"] as? Int ?? 0) >= 6000
                if !canWait { fastDelivery = false }
                var next = cursor
                var acknowledged = [String]()
                for row in rows {
                    try Task.checkCancellation()
                    if paged {
                        guard let seq = row["seq"] as? Int64, seq > next else { throw URLError(.cannotParseResponse) }
                        next = seq
                    }
                    guard let env = row["envelope"] as? Object, let id = row["msg_id"] as? String,
                          env["msg_id"] as? String == id, env["sender_device_id"] as? String == device,
                          env["sender_vid"] as? String == peer,
                          env["recipient_device_id"] as? String == authDeviceId, env["recipient_vid"] as? String == authVid,
                          env["domain_id"] as? String == domain else { continue }
                    do {
                        let result = try engine("delivery.receive",env)
                        if result["received"] as? Bool == true { awaitingHandshake = false }
                        if Self.isNewContent(result) { newContent = true }
                        if result["duplicate"] as? Bool != true { changed = true }
                        acknowledged.append(id)
                    } catch { continue }
                }
                if rows.count != acknowledged.count && revisit == nil { revisit = Date(timeIntervalSinceNow:60) }
                if !acknowledged.isEmpty {
                    let ack = try await request("/v1/native/ack",body:["msg_ids":acknowledged])
                    guard let count = ack["acked"] as? Int, count == acknowledged.count else {
                        throw URLError(.badServerResponse)
                    }
                }
                guard paged else { break } // 0.8.2 relay supports the original non-paged response.
                guard inbox["next_after"] as? Int64 == next, let hasMore = inbox["has_more"] as? Bool,
                      !hasMore || !rows.isEmpty else { throw URLError(.cannotParseResponse) }
                cursor = next
                more = hasMore
                if !hasMore {
                    // Normally the acknowledged inbox is empty. Restart at zero so a
                    // restored relay database with a lower sequence can recover.
                    if revisit == nil { cursor = 0 }
                    break
                }
                await Task.yield()
                guard current == generation else { return }
            }
            let queue = try engine("delivery.pending",[:])["envelopes"] as? [Object] ?? []
            for envelope in queue.prefix(background ? 4 : 32) {
                try Task.checkCancellation()
                guard envelope["domain_id"] as? String == domain, envelope["peer_vid"] as? String == peer,
                      let id = envelope["msg_id"] as? String else { throw URLError(.badServerResponse) }
                sending = id
                if envelope["attempted"] as? Bool != true && (envelope["upload"] != nil || items.contains(where: { $0.id == id })) {
                    _ = try engine("delivery.begin",["msg_id":id])
                    changed = true
                }
                if let upload = envelope["upload"] as? Object {
                    try await putParts(upload,domain:domain,id:id,invoke:engine)
                    guard let att = upload["id"] as? String, let digest = upload["digest"] as? String,
                          let encoded = upload["cipher"] as? String, let cipher = Data(base64Encoded:encoded)
                    else { throw URLError(.cannotDecodeContentData) }
                    if cache != nil { try saveCipher(cipher,digest:digest) }
                    transfer = upload["parts"] == nil ? "正在上传 · 1/1" : "正在提交文件清单"
                    defer { transfer = nil }
                    _ = try await blob(domain,att,upload:cipher,digest:digest)
                }
                var wire = envelope.filter { ["protocol","msg_id","domain_id","sender_vid","olm_msg_type","ciphertext_b64"].contains($0.key) }
                wire["sender_device_id"] = authDeviceId
                wire["recipient_vid"] = peer
                wire["recipient_device_id"] = device
                let accepted = try await request("/v1/native/send",body:wire)
                guard accepted["msg_id"] as? String == id else { throw URLError(.badServerResponse) }
                _ = try engine("delivery.accept",["msg_id":id])
                sending = nil
                if problem[id] != nil { problem[id] = nil }
                changed = true
                if retryTarget == id { retryTarget = nil; break }
            }
            updateQueue(try engine("delivery.status",[:]))
            more = more || pending > 0
            failures = 0
            lastSuccess = Date()
            retryAt = nil
            status = more ? "正在补发和同步" : (revisit == nil ? "消息已连接" : "有未能解密的消息，已保留")
        } catch {
            guard current == generation, !Task.isCancelled, !disconnected else { return }
            let e = error as NSError
            if e.domain == "AURUM.Relay" && e.code == 429 {
                failures = min(5, failures+1)
                retryAt = Date(timeIntervalSinceNow:Double(Self.delay(failures)))
                status = "消息服务繁忙，稍后自动重试"
            } else if (e.domain == "AURUM.Relay" && (400..<500).contains(e.code) &&
                ![408,425,429].contains(e.code)) || e.code == NSURLErrorUserAuthenticationRequired {
                paused = true
                scheduleRefresh()
                retryAt = nil
                status = "授权或配对失败，已暂停。检查设置后点重试"
            } else {
                failures = min(5, failures+1)
                retryAt = Date(timeIntervalSinceNow:Double(Self.delay(failures)))
                status = "连接中断，等待自动重试"
            }
            if let sending {
                problem[sending] = e.domain == "AURUM.Relay" ? "中继返回 HTTP \(e.code) · " + status : e.localizedDescription
            }
        }
    }

    nonisolated static func validFilename(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
        name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/\\:"))) == nil
    }

    var mediaScope: String? {
        guard let invoke, let binding = try? invoke("delivery.status",[:])["binding"] as? Object else { return nil }
        return binding["relationship_id"] as? String
    }

    func queueClip(_ clip:PrivateClip, recipient:String) throws -> String {
        guard !recipient.isEmpty, mediaScope == recipient else { throw ClipError.recipient }
        let filename = UUID().uuidString + "." + clip.kind.suffix
        return try sealFile(data:Data(contentsOf:clip.file.url),filename:filename,caption:clip.title,kind:clip.kind)
    }

    public func queueFile(data: Data, filename: String, caption: String = "") throws -> String {
        try sealFile(data:data,filename:filename,caption:caption,kind:nil)
    }

    private func sealFile(data:Data,filename:String,caption:String,kind:ClipType?) throws -> String {
        guard let invoke, Self.validFilename(filename), !data.isEmpty, data.count <= (kind == nil ? Self.maxFile : 15*1024*1024-28) else {
            throw URLError(.cannotCreateFile)
        }
        var fields:Object = ["filename":filename,"caption":caption]
        if data.count > Self.blockSize && kind == nil {
            fields.merge(try prepareParts(data,invoke:invoke)) { _, value in value }
        } else {
            fields["data_b64"] = data.base64EncodedString()
        }
        if let kind { fields["media"] = kind.rawValue }
        let result = try invoke("delivery.file",fields)
        guard let id = result["msg_id"] as? String else { throw URLError(.cannotParseResponse) }
        queued()
        libraryRevision = UUID()
        refresh?()
        return id
    }

    public func queueFile(at url: URL, caption: String = "") throws -> String {
        let info = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
        guard url.isFileURL, info.isRegularFile == true, let size = info.fileSize,
              size > 0, size <= Self.maxFile else { throw URLError(.dataLengthExceedsMaximum) }
        return try queueFile(data:Data(contentsOf:url),filename:url.lastPathComponent,caption:caption)
    }

    func mediaIndex() throws -> (scope:String, items:[ShelfItem]) {
        guard let invoke, let scope = mediaScope, !scope.isEmpty else { throw ClipError.recipient }
        let index = try invoke("delivery.media",[:])
        guard index["relationship_id"] as? String == scope,
              let rows = index["items"] as? [Object] else { throw ClipError.invalid }
        var seen = Set<String>()
        return (scope, rows.compactMap(ShelfItem.init).filter { seen.insert($0.id).inserted })
    }

    func mark(_ item:ShelfItem, scope:String) throws {
        guard let invoke, mediaScope == scope,
              try invoke("delivery.attachment",["msg_id":item.id])["relationship_id"] as? String == scope
        else { throw ClipError.recipient }
        _ = try invoke("message.favorite",["msg_id":item.id,"favorited":!item.favorite])
        libraryRevision = UUID()
        refresh?()
    }

    struct PendingItem: Identifiable, Equatable {
        let id:String
        let file:Bool
        let attempted:Bool
    }
    @Published private(set) var items:[PendingItem] = []
    @Published private(set) var problem:[String:String] = [:]
    @Published private(set) var transfer: String?
    private var retryTarget:String?
    private var cache:URL?
    private static let blockSize = 4 * 1024 * 1024
    private static let maxFile = 25 * blockSize

    func cancelPending(_ id:String) throws {
        guard !busy, let invoke else { throw URLError(.resourceUnavailable) }
        _ = try invoke("delivery.cancel",["msg_id":id])
        problem[id] = nil
        if retryTarget == id { retryTarget = nil }
        refreshQueue()
        refresh?()
        libraryRevision = UUID()
        if paused && items.first?.attempted != true { retry() }
    }

    func retryPending(_ id:String) {
        guard canRetry, items.contains(where: { $0.id == id }) else { return }
        // Keep the session order. Drain prerequisites before this ID.
        retryTarget = id
        retry()
    }

    static func checksum(_ data:Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }

    private func location(_ digest:String) throws -> URL {
        guard let cache, digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw URLError(.cannotCreateFile) }
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        return cache.appendingPathComponent(digest)
    }

    func cached(_ digest:String) throws -> Data {
        let bytes = try Data(contentsOf:location(digest))
        guard Self.checksum(bytes) == digest else { throw URLError(.cannotDecodeContentData) }
        return bytes
    }

    func saveCipher(_ data:Data, digest:String) throws {
        guard Self.checksum(data) == digest else { throw URLError(.cannotDecodeContentData) }
        try data.write(to:location(digest),options:.atomic)
    }

    private func prepareParts(_ data:Data, invoke:Engine) throws -> Object {
        var parts = [Object]()
        for offset in stride(from:0,to:data.count,by:Self.blockSize) {
            let block = data.subdata(in:offset..<min(data.count,offset+Self.blockSize))
            let sealed = try invoke("attachment.encrypt",["data_b64":block.base64EncodedString()])
            guard let encoded = sealed["cipher_b64"] as? String, let bytes = Data(base64Encoded:encoded),
                  let key = sealed["file_key_b64"] as? String, let sha = sealed["sha256"] as? String
            else { throw URLError(.cannotParseResponse) }
            let digest = Self.checksum(bytes)
            try saveCipher(bytes,digest:digest)
            parts.append(["id":"att_"+UUID().uuidString, "digest":digest, "file_key_b64":key, "sha256":sha])
        }
        let manifest = try JSONSerialization.data(withJSONObject:["parts":parts,"sha256":Self.checksum(data)])
        return ["parts":parts.map { ["id":$0["id"]!, "digest":$0["digest"]!] },
                "length":data.count, "data_b64":manifest.base64EncodedString()]
    }

    private func putParts(_ upload:Object, domain:String, id:String, invoke:Engine) async throws {
        guard let parts = upload["parts"] as? [Object] else { return }
        defer { transfer = nil }
        for (index,part) in parts.enumerated().dropFirst(upload["next"] as? Int ?? 0) {
            guard let aid = part["id"] as? String, let digest = part["digest"] as? String else {
                throw URLError(.cannotParseResponse)
            }
            try Task.checkCancellation()
            transfer = "正在上传 · \(index + 1)/\(parts.count)"
            _ = try await blob(domain,aid,upload:cached(digest),digest:digest)
            _ = try invoke("delivery.checkpoint",["msg_id":id,"part":aid])
        }
    }

    // Only ciphertext is persisted. The existing core validates and opens each part.
    private func fetch(_ meta:Object, domain:String?, invoke:Engine, local:Data? = nil) async throws -> Data {
        guard let aid = (meta["id"] ?? meta["attachment_id"]) as? String,
              let digest = (meta["digest"] ?? meta["cipher_sha256"]) as? String,
              let key = meta["file_key_b64"] as? String, let sha = meta["sha256"] as? String,
              sha.count == 64 else { throw URLError(.cannotParseResponse) }
        let data:Data
        var cacheHit = false
        if let local { data = local }
        else if let saved = try? cached(digest) { data = saved; cacheHit = true }
        else if let domain {
            let showProgress = transfer == nil
            if showProgress { transfer = "正在下载附件" }
            defer { if showProgress { transfer = nil } }
            data = try await blob(domain,aid)
        }
        else { throw URLError(.fileDoesNotExist) }
        guard Self.checksum(data) == digest else { throw URLError(.cannotDecodeContentData) }
        let output = try invoke("attachment.decrypt",["file_key_b64":key,"sha256":sha,"cipher_b64":data.base64EncodedString()])
        guard let encoded = output["data_b64"] as? String, let plain = Data(base64Encoded:encoded)
        else { throw URLError(.cannotDecodeContentData) }
        if cache != nil {
            if !cacheHit {
                try saveCipher(data,digest:digest)
            }
            collected?.insert(digest)
        }
        return plain
    }

    struct OwnItem:Identifiable {
        let id:String
        let body:String
        let file:Bool
    }

    func ownItems() throws -> [OwnItem] {
        guard let invoke else { throw DeviceSync.Failure.stopped }
        let state = try invoke("core.snapshot",[:])
        let states = state["delivery"] as? [String:String] ?? [:]
        return (state["messages"] as? [Object] ?? []).reversed().compactMap { row in
            guard let id = row["msg_id"] as? String, states[id] == "device", let body = row["body"] as? String
            else { return nil }
            return OwnItem(id:id,body:body,file:row["attachment"] is Object)
        }
    }

    func saveForDevices(text:String, file:URL? = nil) throws {
        guard let invoke else { throw DeviceSync.Failure.stopped }
        var args:Object = ["body":text]
        if let file {
            let info = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
            guard file.isFileURL, info.isRegularFile == true, let size = info.fileSize,
                  (1...Self.maxFile).contains(size), Self.validFilename(file.lastPathComponent)
            else { throw URLError(.dataLengthExceedsMaximum) }
            let raw = try Data(contentsOf:file)
            guard raw.count == size else { throw DeviceSync.Failure.changed }
            let parts = try prepareParts(raw,invoke:invoke)
            let manifest = try invoke("attachment.encrypt",["data_b64":parts["data_b64"]!])
            guard let encoded = manifest["cipher_b64"] as? String, let bytes = Data(base64Encoded:encoded),
                  let key = manifest["file_key_b64"] as? String, let sha = manifest["sha256"] as? String
            else { throw DeviceSync.Failure.frame }
            let digest = Self.checksum(bytes)
            try saveCipher(bytes,digest:digest)
            args["body"] = file.lastPathComponent
            args["attachment"] = ["attachment_id":"att_"+UUID().uuidString,"filename":file.lastPathComponent,
                "size_bytes":size,"part_count":(size-1)/Self.blockSize+1,
                "mime_type":"application/vnd.aurum.parts-v1","cipher_sha256":digest,
                "file_key_b64":key,"sha256":sha] as Object
        }
        _ = try invoke("mirror.post",args)
        libraryRevision = UUID()
        refresh?()
    }

    lazy var mirror = DeviceSync(self)

    func syncVersion() throws -> String {
        guard let invoke, let version = try invoke("mirror.version",[:])["version"] as? String
        else { throw DeviceSync.Failure.stopped }
        return version
    }

    func captureSync(password:String) async throws -> (version:String,envelope:String,digests:Set<String>) {
        guard let invoke, collected == nil else { throw DeviceSync.Failure.stopped }
        let before = try syncVersion()
        let snap = try invoke("core.snapshot",[:])
        let delivery = snap["delivery"] as? [String:String] ?? [:]
        let rows = snap["messages"] as? [Object] ?? []
        collected = []
        defer { collected = nil }
        for row in rows {
            guard let id = row["msg_id"] as? String, row["attachment"] is Object,
                  row["recalled"] as? Bool != true, delivery[id] != "cancelled" else { continue }
            try Task.checkCancellation()
            _ = try await openFile(id:id)
        }
        let result = try invoke("mirror.export",["password":password])
        guard let version = result["version"] as? String, version == before,
              let encoded = result["backup_b64"] as? String, let digests = collected
        else { throw DeviceSync.Failure.changed }
        return (version,encoded,digests)
    }

    func applySync(_ envelope:String,password:String) throws -> Int {
        guard let invoke, let count = try invoke("mirror.merge",["password":password,"backup_b64":envelope])["applied"] as? Int
        else { throw DeviceSync.Failure.frame }
        if count > 0 {
            libraryRevision = UUID()
            refresh?()
        }
        return count
    }

    var collected:Set<String>?
    public func openFile(id:String) async throws -> (String,Data) {
        guard let invoke else { throw URLError(.notConnectedToInternet) }
        let revision = generation
        let history = try invoke("history.attachment",["msg_id":id])
        let offline = history["attachment"] != nil
        let op = offline ? "history.attachment" : "delivery.attachment"
        let descriptor = try invoke(op,["msg_id":id])
        let domain = descriptor["domain_id"] as? String
        guard offline || (domain != nil && descriptor["relationship_id"] as? String == mediaScope),
              let att = descriptor["attachment"] as? Object,
              let name = att["filename"] as? String, Self.validFilename(name),
              let aid = att["attachment_id"] as? String else { throw URLError(.cannotParseResponse) }
        let queued = try invoke("delivery.queued_blob",["msg_id":id,"attachment_id":aid])
        let local = (queued["cipher"] as? String).flatMap { Data(base64Encoded:$0) }
        let raw = try await fetch(att,domain:domain,invoke:invoke,local:local)
        var data = Data()
        if att["mime_type"] as? String == "application/vnd.aurum.parts-v1" {
            guard let manifest = try JSONSerialization.jsonObject(with:raw) as? Object,
                  let parts = manifest["parts"] as? [Object], (1...25).contains(parts.count),
                  let length = att["size_bytes"] as? Int, (1...Self.maxFile).contains(length),
                  parts.count == (length-1)/Self.blockSize+1 else { throw URLError(.cannotParseResponse) }
            defer { transfer = nil }
            for (index,part) in parts.enumerated() {
                try Task.checkCancellation()
                guard revision == generation else { throw CancellationError() }
                transfer = "正在读取 · \(index+1)/\(parts.count)"
                let block = try await fetch(part,domain:domain,invoke:invoke)
                guard block.count == min(Self.blockSize,length-data.count) else { throw URLError(.cannotDecodeContentData) }
                data.append(block)
            }
            guard data.count == length, Self.checksum(data) == manifest["sha256"] as? String
            else { throw URLError(.cannotDecodeContentData) }
        } else { data = raw }
        try Task.checkCancellation()
        guard revision == generation, let fresh = try invoke(op,["msg_id":id])["attachment"] as? Object,
              fresh["attachment_id"] as? String == aid else { throw ClipError.recipient }
        return (name,data)
    }

    private func blob(_ domain: String, _ att: String, upload: Data? = nil, digest: String = "") async throws -> Data {
        let current = generation
        guard registered, !deviceToken.isEmpty,
              [domain,att].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 &&
                  $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } }),
              let url = URL(string:baseURL + "/v1/native/attachments/\(domain)/\(att)") else {
            throw URLError(.notConnectedToInternet)
        }
        var req = URLRequest(url:url)
        req.setValue("Bearer \(deviceToken)", forHTTPHeaderField:"Authorization")
        if let upload {
            req.httpMethod = "PUT"
            req.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
            req.setValue(digest,forHTTPHeaderField:"X-Aurum-Ciphertext-SHA256")
            req.httpBody = upload
        }
        let (data,response) = try await Self.fileSession.data(for:req)
        guard generation == current, !Task.isCancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 { registered = false }
        guard http.statusCode == 200 else { throw NSError(domain:"AURUM.Relay",code:http.statusCode) }
        guard !data.isEmpty, data.count <= 15*1024*1024 else { throw URLError(.dataLengthExceedsMaximum) }
        if upload != nil {
            guard let obj = try JSONSerialization.jsonObject(with:data) as? Object, obj["ok"] as? Bool == true,
                  obj["attachment_id"] as? String == att else { throw URLError(.cannotParseResponse) }
        }
        return data
    }

    func queued() {
        refreshQueue()
        kick()
    }

    public func read(_ id: String) {
        guard let invoke else { return }
        do {
            let result = try invoke("delivery.read",["msg_id":id])
            guard result["queued"] as? Bool != false else { refreshQueue(); return }
            refresh?()
            queued()
        } catch { status = "未发送已读回执" }
    }

    func pairingCode() throws -> String {
        guard let engine = invoke else { throw URLError(.notConnectedToInternet) }
        var publicInfo = try engine("identity.bundle",[:])
        if let pair = try engine("core.snapshot",[:])["binding"] as? Object, let domain = pair["domain_id"] as? String {
            publicInfo["domain_id"] = domain
            publicInfo["intended_peer"] = pair["peer_vid"]
            publicInfo.removeValue(forKey:"one_time_key")
        }
        let data = try JSONSerialization.data(withJSONObject:publicInfo,options:.sortedKeys)
        return String(decoding:data,as:UTF8.self)
    }

    func pair(_ text: String, bootstrap: Bool = false) throws {
        guard let engine = invoke, text.utf8.count < 8192,
              let bundle = try JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object,
              let vid = bundle["v_id"] as? String, !vid.isEmpty, vid != authVid,
              let ed = bundle["ed25519_b64"] as? String, let curve = bundle["curve25519_b64"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        func validKey(_ key: String) -> Bool {
            Data(base64Encoded:key.padding(toLength:44,withPad:"=",startingAt:0))?.count == 32 &&
                (key.utf8.count == 43 || key.utf8.count == 44)
        }
        guard validKey(ed), validKey(curve) else { throw URLError(.cannotParseResponse) }
        var args: Object = ["peer_vid":vid,"peer_name":bundle["display_name"] as? String ?? "对方",
                            "peer_ed25519_b64":ed,"peer_curve25519_b64":curve]
        if let domain = bundle["domain_id"] as? String {
            guard domain.count == 32, domain.allSatisfy({ $0.isHexDigit }),
                  bundle["intended_peer"] as? String == authVid else { throw URLError(.cannotParseResponse) }
            args["domain_id"] = domain
        } else {
            guard let key = (bundle["one_time_key"] as? Object)?["curve25519_b64"] as? String,
                  validKey(key) else { throw URLError(.cannotParseResponse) }
            args["peer_otk_b64"] = key
            if bootstrap { args["bootstrap"] = true }
        }
        _ = try engine("binding.bind",args)
        introduction = restoredIntroduction()
        awaitingHandshake = args["domain_id"] != nil
        refreshQueue()
        libraryRevision = UUID()
        refresh?()
        kick()
    }

    // Local navigation hint only. Never used by message delivery, trust or the cryptographic engine.
    private var introductionKey: String? {
        guard let invoke, !authDeviceId.isEmpty,
              let pair = try? invoke("core.snapshot", [:])["binding"] as? Object,
              let relationship = pair["relationship_id"] as? String, !relationship.isEmpty,
              let number = pair["safety_number"] as? String, !number.isEmpty else { return nil }
        let key = [authDeviceId, relationship, number].joined(separator:"|")
        return "Aurum.Intro." + Data(SHA256.hash(data:Data(key.utf8))).base64EncodedString()
    }
    @Published private(set) var introduction:IntroductionStep = .start
    private func restoredIntroduction() -> IntroductionStep {
        guard let key = introductionKey else { return safety == nil ? .start : .compare }
        switch UserDefaults.standard.string(forKey:key) {
        case "return": return .returnCode
        case "done": return .finished
        default: return .compare
        }
    }
    func rememberIntroduction(_ step:IntroductionStep, matching number:String) {
        guard !number.isEmpty, number == safety, let key = introductionKey else { return }
        let value:String
        switch step {
        case .returnCode: value = "return"
        case .compare: value = "compare"
        case .finished: value = "done"
        default: return
        }
        introduction = step
        UserDefaults.standard.set(value,forKey:key)
    }

    var safety: String? {
        guard let engine = invoke, let info = try? engine("core.snapshot",[:])["binding"] as? Object else { return nil }
        return info["safety_number"] as? String
    }
}

public struct DeliveryBar: View {
    @ObservedObject var relay: AurumZeroPythonRelay
    @State private var settings = false
    @State private var showingQueue = false
    @State private var address = ""

    @State private var cancelFailed = false
    private let english:Bool
    private let settingsOnly:Bool
    public init(relay:AurumZeroPythonRelay,english:Bool=false,settingsOnly:Bool=false) {
        self.relay=relay;self.english=english;self.settingsOnly=settingsOnly
    }
    public var body: some View {
        HStack {
            if settingsOnly {
                Button { address = relay.baseURL; settings = true } label: {
                    Label(english ? "Devices and message service" : "设备与消息连接", systemImage:"lock.shield")
                }
            } else {
                Label(relay.status, systemImage:"lock.shield")
            }
            Spacer()
            if !settingsOnly {
            if relay.awaitingHandshake { Text("等待对方连接") }
            MediaShelfButton(relay:relay)
            if let transfer = relay.transfer { Text(transfer).monospacedDigit() }
            if relay.pending > 0 {
                Button { showingQueue = true } label: {
                    Label("待发 \(relay.pending)", systemImage:"tray.and.arrow.up")
                        .monospacedDigit().fixedSize()
                }.accessibilityHint("查看待发项目和重试状态")
            }
            if !relay.baseURL.isEmpty && !relay.registered { Button("重试") { relay.retry() }.disabled(!relay.canRetry) }
            }
        }
        .font(settingsOnly ? .body : .caption).padding(.horizontal,settingsOnly ? 0 : 16).padding(.vertical,6)
        .sheet(isPresented:$showingQueue) {
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    HStack {
                        Text("发件箱").font(.title2.bold())
                        Spacer()
                        Button("完成") { showingQueue = false }
                    }
                    queueOverview
                    Text("按会话顺序重试。已开始发送的项目可能已送达，无法取消。").font(.caption)
                    LazyVStack(spacing:12) {
                        ForEach(relay.items) { item in
                            VStack(alignment:.leading) {
                                HStack {
                                    Label((item.file ? "附件 " : "消息 ") + String(item.id.suffix(8)),systemImage:item.file ? "paperclip" : "bubble.left")
                                    Spacer()
                                    Button("重试") { relay.retryPending(item.id) }.disabled(!relay.canRetry)
                                    if !item.attempted {
                                        Button("取消发送",role:.destructive) {
                                            do { try relay.cancelPending(item.id) }
                                            catch { cancelFailed = true }
                                        }.disabled(relay.busy)
                                    }
                                }
                                if let cause = relay.problem[item.id] { Text(cause).font(.caption).foregroundStyle(.orange) }
                            }
                            Divider()
                        }
                    }.alert("未能取消，请刷新投递状态",isPresented:$cancelFailed) { Button("好") {} }
                    if relay.baseURL.isEmpty {
                        Text("请在「我的 → 设备与消息连接」中设置消息服务。").font(.callout)
                    } else {
                        Button("立即重试") { relay.retry() }
                            .buttonStyle(.borderedProminent).disabled(!relay.canRetry)
                    }
                }.padding(22)
            }
            #if os(macOS)
            .frame(width:420,height:370)
            #endif
        }
        .sheet(isPresented:$settings) {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    HStack { Text("私人连接").font(.title2.bold()); Spacer(); Button("完成") { settings = false } }
                    ConnectionShortcut(relay:relay,english:english)
                    DisclosureGroup("管理设备同步") { DeviceSyncPanel(sync:relay.mirror) }
                    Divider()
                    Text("连接与投递").font(.headline)
                    Text("双方需使用同一消息服务。只填写你信任的地址，连接时会提交公开身份和设备标识。留空可断开，未发消息保存在加密库中。")
                    TextField("https:// 消息服务地址",text:$address).textFieldStyle(.roundedBorder)
                    Button("保存连接设置") { relay.configure(address) }
                    Text(relay.status).font(.caption)
                    if relay.fastDelivery && relay.registered {
                        Label("支持前台新消息唤醒", systemImage:"bolt.fill").font(.caption)
                    }
                    queueOverview
                    Toggle("后台收到新消息时提醒",isOn:Binding(get:{ relay.noticeEnabled },
                        set:{ enabled in Task { await relay.setNotices(enabled) } }))
                    Text("仅显示通用提示，12 秒内合并提醒。静谧模式和安静时段内不提醒。未接入远程推送。").font(.caption)
                    if !relay.noticeHint.isEmpty { Text(relay.noticeHint).font(.caption) }
                    #if os(iOS)
                    Toggle("允许系统后台刷新",isOn:Binding(get:{ relay.refreshEnabled },set:{ relay.setRefresh($0) }))
                    Text("后台刷新由系统安排，锁屏可能延迟。打开应用会立即同步。").font(.caption)
                    if !relay.refreshResult.isEmpty { Text(relay.refreshResult).font(.caption) }
                    if !relay.refreshHint.isEmpty { Text(relay.refreshHint).font(.caption) }
                    #else
                    Text("需保持应用运行。").font(.caption)
                    #endif
                }.padding(22)
            }
            .task { await relay.updateNoticePermission() }
            #if os(macOS)
            .frame(width:540,height:620)
            #endif
        }
    }

    private var queueOverview: some View {
        let counts = relay.summary
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Label("待发项目",systemImage:"tray.and.arrow.up").font(.headline)
                Spacer()
                if relay.busy { ProgressView().controlSize(.small) }
                Text(String(counts.total)).font(.title3.bold().monospacedDigit())
            }
            if counts.total > 0 && counts.hasBreakdown {
                Divider()
                queueRow("消息和书信", "bubble.left", counts.messages)
                queueRow("文件和媒体", "paperclip", counts.attachments)
                queueRow("回执及其他更新", "arrow.triangle.2.circlepath", counts.updates)
            }
            Text(relay.queueHint).font(.callout).fixedSize(horizontal:false,vertical:true)
            if let date = relay.retryAt {
                Text("下次尝试 " + date.formatted(date:.omitted,time:.standard)).font(.caption)
            }
            if let date = relay.lastSuccess {
                Text("上次同步 " + date.formatted()).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).background(.quaternary,in:RoundedRectangle(cornerRadius:14))
    }

    private func queueRow(_ title:String, _ icon:String, _ value:Int) -> some View {
        HStack {
            Label(title,systemImage:icon)
            Spacer()
            Text(String(value)).monospacedDigit()
        }.font(.subheadline).accessibilityElement(children:.combine)
    }
}
