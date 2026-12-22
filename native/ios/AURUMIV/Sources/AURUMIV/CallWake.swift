import AVFoundation
import CallKit
import PushKit
import Security

/// Enabled only for an explicitly provisioned bundle. The binding and safety
/// number remain in the existing vault and never enter the push payload.
@MainActor final class CallWake: NSObject, @preconcurrency PKPushRegistryDelegate, @preconcurrency CXProviderDelegate {
    static let shared = CallWake()
    static var enabled: Bool { Bundle.main.object(forInfoDictionaryKey:"AurumVoIP") as? Bool == true }
    private var registry: PKPushRegistry?
    private var provider: CXProvider?
    private var pending: UUID?
    private var answered: UUID?
    private var timeout: Task<Void,Never>?
    private var lastRelation: String?
    private var envBootstrapped = false
    private weak var store: AppStore?
    private let call = InternetCall.shared
    private struct Account:Codable { let url:URL; let token:String; let relation:String }
    var savedRelayAddress: String { account()?.url.absoluteString ?? "" }
    static func environmentBootstrap(from env: [String: String] = ProcessInfo.processInfo.environment) -> (url: URL, token: String)? {
        let rawURL = (env["AURUM_CALL_RELAY_URL"] ?? env["AURUM_RELAY_URL"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawToken = (env["AURUM_CALL_RELAY_TOKEN"] ?? env["AURUM_RELAY_TOKEN"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty, !rawToken.isEmpty,
              rawToken.count >= 32, rawToken.count <= 128,
              let url = URL(string: rawURL),
              url.scheme?.lowercased() == "wss",
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            return nil
        }
        return (url, rawToken)
    }
    private var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"aurum.voip.device",
         kSecAttrAccount as String:Bundle.main.bundleIdentifier ?? "AURUM"]
    }
    private func account() -> Account? {
        var q = query
        q[kSecReturnData as String] = true
        var item:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Account.self,from:data)
    }

    func start() {
        guard Self.enabled, provider == nil else { return }
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.includesCallsInRecents = false
        config.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration:config)
        provider?.setDelegate(self,queue:.main)
        call.onIncoming = { [weak self] _ in self?.completeAnswer() }
        call.onEnded = { [weak self] in self?.endSystemCall() }
        if account() != nil { register() }
    }
    private func register() {
        if registry == nil {
            registry = PKPushRegistry(queue:.main)
            registry?.delegate = self
        }
        registry?.desiredPushTypes = [.voIP]
        if let existing = registry?.pushToken(for: .voIP), !existing.isEmpty {
            call.registerPush(existing.map { String(format:"%02x",$0) }.joined())
        }
    }
    func enable(url:URL,token:String,relation:String) {
        guard Self.enabled, url.scheme?.lowercased() == "wss",
              let data = try? JSONEncoder().encode(Account(url:url,token:token,relation:relation)) else { return }
        start()
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let result = SecItemAdd(attrs as CFDictionary,nil)
        if result == errSecDuplicateItem {
            guard SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary) == errSecSuccess else { return }
        } else if result != errSecSuccess { return }
        register()
    }
    func disable() {
        guard Self.enabled else { return }
        SecItemDelete(query as CFDictionary)
        registry?.desiredPushTypes = []
        registry = nil
        endSystemCall()
    }
    func attach(_ value:AppStore) {
        store = value
        if let lastRelation,!lastRelation.isEmpty,lastRelation != value.relationshipId {
            disable()
            Task { await call.unregister() }
        }
        lastRelation = value.relationshipId
        NSLog("[AURUM-CallWake] attach voip=%d bound=%d hasRel=%d hasSafety=%d hasEnv=%d online=%d",
              Self.enabled ? 1 : 0, value.bound ? 1 : 0, value.relationshipId.isEmpty ? 0 : 1,
              value.safetyNumber.isEmpty ? 0 : 1, Self.environmentBootstrap() != nil ? 1 : 0,
              call.online ? 1 : 0)
        applyEnvironmentBootstrapIfNeeded()
        restore()
    }
    func restoreIfNeeded() {
        applyEnvironmentBootstrapIfNeeded()
        restore()
    }
    private func applyEnvironmentBootstrapIfNeeded() {
        guard !envBootstrapped, let store else { return }
        if !store.bound && AppStore.hasBootstrapPairingEnvironment() {
            if store.productMode == nil || store.needsModeChooser {
                store.enterProductMode(.vita)
            }
            store.bootstrapPairingFromEnvironmentIfNeeded()
        }
        guard store.bound,
              !store.relationshipId.isEmpty, !store.safetyNumber.isEmpty,
              let env = Self.environmentBootstrap() else { return }
        envBootstrapped = true
        NSLog("[AURUM-CallWake] applying env bootstrap voip=%d bound=%d hasRel=%d hasSafety=%d online=%d",
              Self.enabled ? 1 : 0, store.bound ? 1 : 0, store.relationshipId.isEmpty ? 0 : 1,
              store.safetyNumber.isEmpty ? 0 : 1, call.online ? 1 : 0)
        if Self.enabled {
            enable(url: env.url, token: env.token, relation: store.relationshipId)
        }
        if !call.online {
            try? call.connect(url: env.url, token: env.token, relationship: store.relationshipId,
                              safety: store.safetyNumber, media: .shared)
        }
    }
    private func restore() {
        guard Self.enabled,!call.online,let store,store.bound,!store.safetyNumber.isEmpty,
              let config = account(),config.relation == store.relationshipId else { return }
        register()
        try? call.connect(url:config.url,token:config.token,relationship:config.relation,
                          safety:store.safetyNumber,media:.shared)
    }
    func prepareAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord,mode:.voiceChat,options:[.allowBluetoothHFP,.defaultToSpeaker])
        if pending == nil { try? session.setActive(true) }
    }
    func answer() {
        if let pending {
            CXCallController().request(CXTransaction(action:CXAnswerCallAction(call:pending))) { _ in }
        } else { prepareAudio(); call.accept() }
    }
    private func completeAnswer() {
        guard let id = answered, pending == id, let incoming = call.incoming,
              UUID(uuidString:incoming) == id else { return }
        timeout?.cancel()
        prepareAudio()
        call.accept()
    }
    private func endSystemCall() {
        timeout?.cancel()
        if let pending { provider?.reportCall(with:pending,endedAt:Date(),reason:.remoteEnded) }
        pending = nil; answered = nil
    }
    func pushRegistry(_ registry:PKPushRegistry,didUpdate credentials:PKPushCredentials,for type:PKPushType) {
        NSLog("[AURUM-CallWake] voip token updated len=%d online=%d", credentials.token.count, call.online ? 1 : 0)
        call.registerPush(credentials.token.map { String(format:"%02x",$0) }.joined())
    }
    func pushRegistry(_ registry:PKPushRegistry,didInvalidatePushTokenFor type:PKPushType) {
        call.registerPush("")
    }
    func pushRegistry(_ registry:PKPushRegistry,didReceiveIncomingPushWith payload:PKPushPayload,
                      for type:PKPushType,completion:@escaping ()->Void) {
        let raw = payload.dictionaryPayload["call"] as? String
        let id = raw.flatMap(UUID.init(uuidString:)) ?? UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type:.generic,value:"AURUM IV")
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        let expires = payload.dictionaryPayload["expires"] as? Double ?? 0
        guard let provider else { completion(); return }
        provider.reportNewIncomingCall(with:id,update:update) { [weak self] error in
            Task { @MainActor in
                defer { completion() }
                guard let self, error == nil else { return }
                let seconds = expires - Date().timeIntervalSince1970
                guard seconds > 0,seconds <= 35,self.pending == nil,self.call.current == nil,self.account() != nil else {
                    self.provider?.reportCall(with:id,endedAt:Date(),reason:.unanswered)
                    return
                }
                self.pending = id
                self.restore()
                self.timeout = Task {
                    do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
                    if self.pending == id { self.endSystemCall() }
                }
            }
        }
    }
    func providerDidReset(_ provider:CXProvider) {
        endSystemCall()
        Task { await call.hangUp() }
    }
    func provider(_ provider:CXProvider,perform action:CXAnswerCallAction) {
        guard pending == action.callUUID else { action.fail(); return }
        answered = action.callUUID
        prepareAudio()
        completeAnswer()
        action.fulfill()
    }
    func provider(_ provider:CXProvider,perform action:CXEndCallAction) {
        if pending == action.callUUID {
            pending = nil; answered = nil; timeout?.cancel()
            if call.incoming != nil { call.reject() } else { Task { await call.hangUp() } }
        }
        action.fulfill()
    }
    func provider(_ provider:CXProvider,perform action:CXSetMutedCallAction) {
        guard pending == action.callUUID else { action.fail(); return }
        AurumCallMediaBridge.shared.setMuted(action.isMuted)
        action.fulfill()
    }
    func provider(_ provider:CXProvider,didActivate session:AVAudioSession) {
        AurumCallMediaBridge.shared.retryMicrophone()
    }
}
