import AVFoundation
import Foundation
import LocalAuthentication

#if canImport(CallKit)
import CallKit
#endif

/// Native iOS / iPadOS hardware & OS security capabilities (Biometrics, AVFoundation, CallKit).
/// Strictly 1:1 private communications; zero WebView, zero AI call eavesdropping.
public enum IOSNativeCapabilities {
    /// Authenticate user via Face ID / Touch ID / device passcode.
    public static func authenticateOwner(reason: String = "解锁 AURUM IV 私人通信空间") async -> Bool {
        await withCheckedContinuation { cont in
            let ctx = LAContext()
            var err: NSError?
            let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
                ? .deviceOwnerAuthenticationWithBiometrics
                : .deviceOwnerAuthentication
            guard ctx.canEvaluatePolicy(policy, error: &err) else {
                cont.resume(returning: false)
                return
            }
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
                cont.resume(returning: ok)
            }
        }
    }

    public static func requestAudioVideoPermissions() async -> (audio: Bool, video: Bool) {
        let audio = await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { cont.resume(returning: $0) }
        }
        let video = await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .video) { cont.resume(returning: $0) }
        }
        return (audio, video)
    }
}

#if canImport(CallKit) && os(iOS)
/// Native CallKit 1:1 private call provider adapter (strictly maximum 1 active 1:1 peer call).
public final class PrivateCallKitManager: NSObject, CXProviderDelegate {
    private let provider: CXProvider
    private let callController = CXCallController()

    public override init() {
        let cfg = CXProviderConfiguration()
        cfg.maximumCallGroups = 1
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportsVideo = true
        cfg.includesCallsInRecents = false // Privacy guardrail: do not leak private call history to system recents
        cfg.supportedHandleTypes = [.generic]
        self.provider = CXProvider(configuration: cfg)
        super.init()
        self.provider.setDelegate(self, queue: nil)
    }

    public func reportIncomingPrivateCall(uuid: UUID, peerName: String, hasVideo: Bool, completion: @escaping (Error?) -> Void) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: peerName)
        update.localizedCallerName = peerName
        update.hasVideo = hasVideo
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsHolding = false
        provider.reportNewIncomingCall(with: uuid, update: update, completion: completion)
    }

    public func providerDidReset(_ provider: CXProvider) {}
}
#endif
