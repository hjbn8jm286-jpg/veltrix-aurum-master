import AVFoundation
import Combine
import Security

// A single disposable trust anchor for this test session, never installed on the device.
private final class LabTrust:NSObject,URLSessionDelegate {
    let certificate:Data
    init(_ certificate:Data) { self.certificate = certificate }
    func urlSession(_ session:URLSession,didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping @Sendable (URLSession.AuthChallengeDisposition,URLCredential?)->Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let anchor = SecCertificateCreateWithData(nil,certificate as CFData),
              SecTrustSetAnchorCertificates(trust,[anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust,true) == errSecSuccess,
              SecTrustEvaluateWithError(trust,nil) else { completionHandler(.cancelAuthenticationChallenge,nil); return }
        completionHandler(.useCredential,URLCredential(trust:trust))
    }
}
#if os(macOS)
@testable import AURUMCore
#endif

@MainActor final class RelayTrial {
    let route = InternetCall()
    let bridge = AurumCallMediaBridge()
    static func mark(_ stage:String) {
        #if os(iOS)
        let url = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("relay-stage.txt")
        try? Data(stage.utf8).write(to:url,options:.atomic)
        #endif
    }
    var decoded = 0
    var last: ContinuousClock.Instant?
    var worst = Duration.zero
    var observation: AnyCancellable?
    init() {
        observation = bridge.$remotePreviewImage.sink { [weak self] image in
            guard let self, let image else { return }
            if image.height == 1080 { self.decoded += 1 }
            if let last = self.last { self.worst = max(self.worst,last.duration(to:.now)) }
            self.last = .now
        }
    }
    var video: Task<Void,Never>?
    func open(_ key:String) throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["AURUM_LAB_URL"],let url = URL(string:raw),let token = env[key],
              let secret = env["AURUM_LAB_SESSION"],env["AURUM_CONTINUUM_LOOPBACK"] == "1"
        else { throw URLError(.badURL) }
        bridge.setMuted(true)
        guard let rawCert = env["AURUM_LAB_CERT"], let cert = Data(base64Encoded:rawCert) else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        let session = URLSession(configuration:config,delegate:LabTrust(cert),delegateQueue:nil)
        try route.connect(url:url,token:token,relationship:"synthetic",safety:secret,media:bridge,session:session)
    }
    func until(_ condition:()->Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for:.milliseconds(50))
        }
        throw URLError(.timedOut)
    }
    func startVideo() throws {
        var buffer:CVPixelBuffer?
        guard CVPixelBufferCreate(nil,1920,1080,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&buffer)==0,let image = buffer
        else { throw URLError(.cannotCreateFile) }
        video = Task { [bridge] in
            let encoder = AurumH264Encoder()
            let start = ContinuousClock.now
            var last = -30
            for n in 0..<1800 {
                if Task.isCancelled || !bridge.active { break }
                if let slot = bridge.videoBudget.reserve(screen:false,elapsed:Double(n-last)/30) {
                    last = n
                    CVPixelBufferLockBaseAddress(image,[])
                    let stride = CVPixelBufferGetBytesPerRow(image)
                    memset(CVPixelBufferGetBaseAddress(image)!.advanced(by:stride*(n%1080)),Int32(n%255),stride)
                    CVPixelBufferUnlockBaseAddress(image,[])
                    if let pixels = slot.scale(image),let frame = encoder.encode(pixels,time:CMTime(value:Int64(n),timescale:30),framesPerSecond:slot.fps,bitRateLimit:slot.bitRateLimit) {
                        bridge.sendEncodedVideoFrame(frame,slot:slot)
                    } else { bridge.videoBudget.finish(slot,success:false) }
                }
                try? await Task.sleep(until:start + .microseconds((n+1)*1000000/30),clock:.continuous)
            }
        }
    }
    func tablet() async throws {
        Self.mark("launch")
        let status = route.$line.sink { Self.mark($0) }
        defer { status.cancel() }
        try open("AURUM_LAB_C")
        try await until { route.incoming != nil }
        try await Task.sleep(for:.seconds(1))
        route.accept()
        try await until { bridge.active }
        try startVideo()
        try await until { bridge.remotePreviewImage?.height == 1080 && decoded >= 100 }
        Self.mark("rx100")
        try await until { decoded >= 510 }
        route.move()
        try await until { route.transferred && !bridge.active }
        video?.cancel()
        await route.disconnect()
        Self.mark("rx510-ok")
    }
}

#if os(macOS)
@main struct RelayRun {
    @MainActor static func main() async throws {
        let a = RelayTrial(), b = RelayTrial(), c = RelayTrial()
        let virtual = ProcessInfo.processInfo.environment["AURUM_LAB_C"] != nil
        let target = Task { if virtual { try await c.tablet() } }
        try a.open("AURUM_LAB_A")
        try b.open("AURUM_LAB_B")
        try await a.until { a.route.online && b.route.online && (!virtual || c.route.online) }
        a.route.dial()
        try await b.until { b.route.incoming != nil }
        guard !b.bridge.active else { throw URLError(.badServerResponse) }
        b.route.accept()
        try await a.until { a.bridge.active && b.bridge.active }
        try a.startVideo()
        try b.startVideo()
        try await a.until { a.decoded >= 15 && b.decoded >= 15 }
        print("connected 1080p"); fflush(stdout)
        let old = b.route.current, prior = b.decoded
        b.worst = .zero
        a.route.move()
        try await Task.sleep(for:.milliseconds(500))
        print("precommit",b.route.current == old,b.decoded,prior,a.bridge.active,b.bridge.framesRecv,b.bridge.remotePreviewImage?.height ?? 0,a.route.line,b.route.line,c.route.line); fflush(stdout)
        guard b.route.current == old, b.decoded>prior, a.bridge.active else { throw URLError(.cannotLoadFromNetwork) }
        try await a.until { a.route.transferred && !a.bridge.active && b.route.current != old }
        try await b.until { b.decoded >= prior + 85 && !b.bridge.qualityLine.isEmpty }
        let gap = b.worst
        let count = b.decoded, start = ContinuousClock.now
        try await Task.sleep(for:.seconds(10))
        let elapsed = start.duration(to:.now)
        let seconds = Double(elapsed.components.seconds)+Double(elapsed.components.attoseconds)/1e18
        let frames = b.decoded-count
        print("max gap across switch",gap)
        print("handoff confirmed, old uplink stopped, incoming frames",frames,"seconds",seconds,"fps",Double(frames)/seconds,b.bridge.qualityLine)
        fflush(stdout)
        guard gap < .seconds(1), b.bridge.active, b.bridge.remotePreviewImage?.height == 1080,frames >= 285 else { throw URLError(.cannotDecodeContentData) }
        try await a.until { a.route.incoming != nil }
        let before = b.decoded, oldCount = a.decoded
        b.worst = .zero
        a.route.accept()
        try await a.until { a.bridge.active }
        try a.startVideo()
        try await a.until { a.decoded > oldCount + 15 && b.decoded > before + 20 }
        print("return to Mac gap",b.worst)
        guard b.worst < .seconds(1) else { throw URLError(.timedOut) }
        await b.route.hangUp()
        try await a.until { !a.bridge.active }
        try await target.value
        await a.route.disconnect(); await b.route.disconnect()
        print("PASS relay, consent, handoff and live H264")
    }
}
#endif
