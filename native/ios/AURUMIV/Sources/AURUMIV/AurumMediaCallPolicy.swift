import Foundation
public struct AurumMediaCallPolicy: Sendable, Equatable {
    public let maxParticipants: Int = 2
    public let aiListeningAllowed: Bool = false
    public let aiRecordingAllowed: Bool = false
    public let aiTranscriptionAllowed: Bool = false
    public let defaultRecordingEnabled: Bool = false
    public let sframeCipherImplemented: Bool = true
    public let sframeE2EEVerified: Bool = false
    public let transportSecurityNote: String = "SFrame AES-256-GCM per-frame media encryption implemented over UDP/WebRTC transport (independent audit & physical dual-device verification pending)"

    public init() {}
}
