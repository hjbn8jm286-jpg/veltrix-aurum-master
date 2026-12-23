import AVFoundation
import Combine
import Network
#if os(iOS)
import UIKit
#endif
#if os(macOS)
@testable import AURUMCore
#endif

// Explicit real-camera mode only. Capture stays in memory, with no audio input.
private final class TrialNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

private final class TrialCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label:"aurum.test.camera")
    let encoder = AurumH264Encoder()
    let bridge: AurumCallMediaBridge
    var last = 0.0
    var dimensions = ""
    init(_ bridge: AurumCallMediaBridge) { self.bridge = bridge }

    func prepare() async throws {
        guard await AVCaptureDevice.requestAccess(for:.video) else { throw URLError(.noPermissionsToReadFile) }
        try await withCheckedThrowingContinuation { (result:CheckedContinuation<Void,Error>) in
            queue.async { [self] in
                #if os(iOS)
                let device = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.front)
                #else
                let device = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.unspecified)
                #endif
                let output = AVCaptureVideoDataOutput()
                guard let device, let input = try? AVCaptureDeviceInput(device:device),
                      session.canAddInput(input) else { result.resume(throwing:URLError(.resourceUnavailable));return }
                session.addInput(input)
                if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
                else if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                guard session.canAddOutput(output) else { result.resume(throwing:URLError(.cannotLoadFromNetwork));return }
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self,queue:queue)
                session.addOutput(output)
                CallCameraTiming.preferThirty(device)
                session.startRunning()
                if session.isRunning { result.resume() }
                else { result.resume(throwing:URLError(.resourceUnavailable)) }
            }
        }
    }
    func stop() { queue.async { [self] in session.stopRunning();encoder.reset() } }
    func captureOutput(_ output:AVCaptureOutput,didOutput sample:CMSampleBuffer,from connection:AVCaptureConnection) {
        let now = CMSampleBufferGetPresentationTimeStamp(sample)
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return }
        if dimensions.isEmpty {
            dimensions = "\(CVPixelBufferGetWidth(source))x\(CVPixelBufferGetHeight(source))"
            let size = dimensions
            Task { @MainActor in RelayTrial.captureSize = size }
        }
        let budget = bridge.videoBudget
        guard let slot = budget.reserve(screen:false,elapsed:CallCameraTiming.elapsed(now.seconds,after:last)) else { return }
        last = now.seconds
        guard let pixels = slot.scale(source),
              let data = encoder.encode(pixels,time:now,framesPerSecond:slot.fps,
                  bitRateLimit:slot.bitRateLimit,forceKeyFrame:slot.forceKeyFrame) else {
            budget.finish(slot,success:false);return
        }
        Task { @MainActor [bridge] in bridge.sendEncodedVideoFrame(data,slot:slot) }
    }
}

@MainActor final class RelayTrial {
    static var captureSize = ""
    private var camera: TrialCamera?
    var interruptSession: URLSession?
    var endurance: Bool { real && ProcessInfo.processInfo.environment["AURUM_TEST_ENDURANCE"] == "1" }
    var verifyResume: Bool { ProcessInfo.processInfo.environment["AURUM_TEST_RESUME"] == "1" }

    var real: Bool { ProcessInfo.processInfo.environment["AURUM_TEST_CAMERA"] == "1" }
    func prepare() async throws {
        guard real else { return }
        let source = TrialCamera(bridge)
        camera = source
        Self.mark("camera authorization")
        try await source.prepare()
        Self.mark("camera running")
    }
    func finishCapture() { camera?.stop(); camera = nil }

    let route = InternetCall()
    let bridge = AurumCallMediaBridge()
    static func mark(_ stage:String) {
        #if os(iOS)
        let url = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("aurum094-lab-stage.txt")
        try? Data(stage.utf8).write(to:url,options:.atomic)
        #endif
    }
    var decoded = 0, all = 0, mid = 0, low = 0
    private var activated: ContinuousClock.Instant?
    private var activation: AnyCancellable?
    private(set) var firstFrameMS = -1
    private(set) var firstFullMS = -1
    var last: ContinuousClock.Instant?
    var worst = Duration.zero
    var observation: AnyCancellable?
    init() {
        activation = bridge.$active.sink { [weak self] active in
            if active { self?.activated = .now }
        }
        observation = bridge.$remotePreviewImage.sink { [weak self] image in
            guard let self, let image else { return }
            if let activated = self.activated, self.firstFullMS < 0 {
                let elapsed = activated.duration(to:.now).components
                let ms = Int(elapsed.seconds)*1000 + Int(elapsed.attoseconds/1_000_000_000_000_000)
                if self.firstFrameMS < 0 { self.firstFrameMS = ms }
                if image.height == 1080 { self.firstFullMS = ms }
            }
            self.all += 1; if image.height == 720 { self.mid += 1 }; if image.height == 480 {self.low += 1}; if image.height == 1080 { self.decoded += 1 }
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
        route.preferDatagrams = env["FORCE"] == "udp" || endurance
        route.relayOnly = env["FORCE"] == "turn" || env["FORCE"] == "udp"
        route.allowRTC = env["FORCE"] != "wss"
        bridge.setMuted(true)
        if verifyResume && key == "AURUM_LAB_B" {
            guard url.host == "rtc.aurumiv.com" && url.scheme == "wss" else { throw URLError(.badURL) }
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 30
            interruptSession = URLSession(configuration:config,delegate:TrialNoRedirect(),delegateQueue:nil)
        }
        let session = interruptSession
        try route.connect(url:url,token:token,relationship:"synthetic",safety:secret,media:bridge,session:session)
    }
    func until(_ condition:()->Bool) async throws {
        for _ in 0..<1000 {
            if route.line.contains("中断"){print(route.line);fflush(stdout);throw URLError(.cannotConnectToHost)}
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
        bridge.setRemoteSoundEnabled(false)
        Task { [route,bridge] in
            let samples=Data(repeating:0,count:640)
            var next=ContinuousClock.now
            while bridge.active {
                do { _ = try await route.send(samples,kind:.audioPCM16) } catch { if !bridge.active { return } }
                next = max(next.advanced(by:.milliseconds(20)),ContinuousClock.now)
                try? await Task.sleep(until:next,clock:.continuous)
            }
        }
        if real { return }
        video = Task { [bridge] in
            let encoder = AurumH264Encoder()
            let start = ContinuousClock.now
            var last = -30
            for n in 0..<7200 {
                if Task.isCancelled || !bridge.active { break }
                if let slot = bridge.videoBudget.reserve(screen:false,elapsed:Double(n-last)/30) {
                    last = n
                    CVPixelBufferLockBaseAddress(image,[])
                    let stride = CVPixelBufferGetBytesPerRow(image)
                    memset(CVPixelBufferGetBaseAddress(image)!.advanced(by:stride*(n%1080)),Int32(n%255),stride)
                    CVPixelBufferUnlockBaseAddress(image,[])
                    if let pixels = slot.scale(image),let frame = encoder.encode(pixels,time:CMTime(value:Int64(n),timescale:30),framesPerSecond:slot.fps,bitRateLimit:slot.bitRateLimit,forceKeyFrame:slot.forceKeyFrame) {
                        bridge.sendEncodedVideoFrame(frame,slot:slot)
                    } else { bridge.videoBudget.finish(slot,success:false) }
                }
                try? await Task.sleep(until:start + .microseconds((n+1)*1000000/30),clock:.continuous)
            }
        }
    }
    func tablet() async throws {
        #if os(iOS)
        let previous = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previous }
        #endif
        let monitor = NWPathMonitor()
        monitor.start(queue:DispatchQueue(label:"lab.network"))
        defer { monitor.cancel() }
        Self.mark("launch")
        let status = route.$line.sink { Self.mark($0) }
        defer { status.cancel() }
        defer { finishCapture() }
        try await prepare()
        try open("AURUM_LAB_C")
        try await until { route.incoming != nil }
        try await Task.sleep(for:.seconds(1))
        route.accept()
        try await until { bridge.active }
        try startVideo()
        try await until { bridge.remotePreviewImage != nil }
        Self.mark("rx video")
        let start = ContinuousClock.now
        all = 0; decoded = 0; mid = 0; low = 0; worst = .zero; last = start
        let baseRTC = route.rtcVideo, baseWSS = route.wssVideo, baseUDP = route.udpVideo
        var timeline = [[String:Any]]()
        for _ in 0..<(endurance ? 980 : (real ? 660 : 225)) {
            let path = monitor.currentPath
            let access = path.usesInterfaceType(.cellular) ? "cellular" : (path.usesInterfaceType(.wifi) ? "wifi" : "other")
            worst = max(worst,(last ?? start).duration(to:.now))
            let time = start.duration(to:.now).components
            if endurance && time.seconds >= 180 { route.preferDatagrams = false }
            timeline.append(["repairs":route.relayRepairs,"parity":route.relayParity,"attempt":route.rtc?.attempt ?? -1,"udp":route.udpVideo-baseUDP,"rtc":route.rtcVideo-baseRTC,"wss":route.wssVideo-baseWSS,"t":Double(time.seconds)+Double(time.attoseconds)/1e18,
                "frames":all,"full":decoded,"path":route.mediaPath,"online":route.online,
                "ms":Double(worst.components.seconds)*1000+Double(worst.components.attoseconds)/1e15])
            Self.mark("\(access) \(route.mediaPath) rx=\(route.rtc?.received ?? 0) tx=\(route.rtc?.sent ?? 0) frames=\(all) fhd=\(decoded) mid=\(mid) low=\(low) gap=\(worst) time=\(start.duration(to:.now)) rtc=\(route.rtcVideo-baseRTC) wss=\(route.wssVideo-baseWSS) udp=\(route.udpVideo-baseUDP) backup=\(route.backupCount) "+bridge.qualityLine)
            try await Task.sleep(for:.seconds(1))
            if !bridge.active { break }
        }
        #if os(iOS)
        let output = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("rtc-result.json")
        let elapsed = start.duration(to:.now).components
        let stats: [String:Any] = ["timeline":timeline,"source":Self.captureSize,"firstFrameMS":firstFrameMS,"firstFullMS":firstFullMS,"total":all,"full":decoded,"mid":mid,"low":low,
            "seconds":Double(elapsed.seconds)+Double(elapsed.attoseconds)/1e18,
            "gap":Double(worst.components.seconds)+Double(worst.components.attoseconds)/1e18]
        try JSONSerialization.data(withJSONObject:stats).write(to:output,options:.atomic)
        #endif
        Self.mark("done "+String(decoded))
        video?.cancel()
        await route.disconnect()
    }
}
#if os(macOS)
@main struct RelayRun {
    @MainActor static func main() async throws {
        if ProcessInfo.processInfo.environment["AURUM_TEST_TABLET_ONLY"] == "1" {
            let caller = RelayTrial()
            defer { caller.finishCapture() }
            try await caller.prepare()
            if caller.verifyResume && ProcessInfo.processInfo.environment["AURUM_TEST_LONG_OUTAGE"] == "1" {
                caller.route.simulatedSignalOutage = .seconds(14)
            }
            try caller.open("AURUM_LAB_B")
            try await caller.until { caller.route.online }
            caller.route.dial()
            try await caller.until { caller.bridge.active }
            try caller.startVideo()
            try await caller.until { caller.all > 0 }
            caller.all=0; caller.decoded=0; caller.mid=0; caller.low=0
            caller.worst = .zero
            let start = ContinuousClock.now
            caller.last = start
            let original = caller.route.current
            var restored = false
            for i in 1...(caller.verifyResume ? 120 : (caller.endurance ? 900 : (caller.real ? 600 : 180))) {
                try await Task.sleep(until:start + .seconds(i),clock:.continuous)
                guard caller.bridge.active else {
                    print("trial ended early",i,"received",caller.all,"gap",caller.worst,"source",RelayTrial.captureSize,"firstFrameMS",caller.firstFrameMS,"firstFullMS",caller.firstFullMS)
                    await caller.route.disconnect()
                    return
                }
                caller.worst = max(caller.worst,(caller.last ?? start).duration(to:.now))
                if caller.endurance && i == 180 { caller.route.preferDatagrams = false }
                if i == 20, let session = caller.interruptSession {
                    let tasks = await session.allTasks
                    guard let socket = tasks.compactMap({$0 as? URLSessionWebSocketTask}).first else {
                        throw URLError(.cannotFindHost)
                    }
                    socket.cancel(with:.goingAway,reason:nil)
                    print("test signal interruption",i)
                }
                if caller.verifyResume && !restored && caller.route.line.contains("已恢复") {
                    restored = original != nil && original == caller.route.current
                    print("resumed same call",restored,"at",i)
                }
                if i % 2 == 0 {
                    print("elapsed",i,"frames",caller.all,"1080",caller.decoded,"720",caller.mid,"480",caller.low,"gap",caller.worst,"rtc",caller.route.rtcVideo,"udp",caller.route.udpVideo,"wss",caller.route.wssVideo,caller.bridge.qualityLine,"path",caller.route.mediaPath,"online",caller.route.online,"attempt",caller.route.rtc?.attempt ?? -1,"repairs",caller.route.relayRepairs,"parity",caller.route.relayParity)
                    fflush(stdout)
                }
            }
            print("source",RelayTrial.captureSize,"firstFrameMS",caller.firstFrameMS,"firstFullMS",caller.firstFullMS)
            await caller.route.hangUp()
            await caller.route.disconnect()
            return
        }
        let a = RelayTrial(), b = RelayTrial()
        try a.open("AURUM_LAB_A")
        try b.open("AURUM_LAB_B")
        try await a.until { a.route.online && b.route.online }
        a.route.dial()
        try await b.until { b.route.incoming != nil }
        b.route.accept()
        try await a.until { a.bridge.active && b.bridge.active }
        let env=ProcessInfo.processInfo.environment
        if env["TABLET"] == "yes" {
            a.route.move()
            try await a.until { a.route.transferred && !a.bridge.active }
            print("transferred");fflush(stdout)
        } else {try a.startVideo()}
        try b.startVideo()
        for n in 0..<17 {
            try await Task.sleep(for:.seconds(1))
            print("setup",n,b.route.mediaPath,b.route.rtc?.sent ?? -1,b.route.rtc?.received ?? -1,b.all,b.bridge.qualityLine);fflush(stdout)
            if b.route.udpVideo > 5 || (env["FORCE"] != "udp" && (b.route.rtc?.received ?? 0)>5) || env["FORCE"]=="wss" && b.all>1 {break}
        }
        b.all=0;b.decoded=0;b.mid=0;b.low=0;b.worst = .zero
        let start = ContinuousClock.now
        b.last = start
        let oldRTC = b.route.rtcVideo, oldWSS = b.route.wssVideo, oldUDP = b.route.udpVideo
        for i in 1...(Int(env["SPAN"] ?? "12") ?? 12) {
            try await Task.sleep(for:.seconds(1))
            b.worst = max(b.worst,(b.last ?? start).duration(to:.now))
            print(i,b.all,b.decoded,b.mid,b.low,b.worst,b.bridge.qualityLine,b.route.mediaPath,b.route.rtc?.sent ?? -1,b.route.rtc?.received ?? -1,b.route.rtc?.dropped ?? -1,"video",b.route.rtcVideo-oldRTC,b.route.wssVideo-oldWSS,"retry",b.route.rtc?.attempt ?? 0,"udp",b.route.udpVideo-oldUDP,"backup",b.route.backupCount,"elapsed",start.duration(to:.now));fflush(stdout)
        }
        await b.route.hangUp()
        await a.route.disconnect(); await b.route.disconnect()
    }
}
#endif
