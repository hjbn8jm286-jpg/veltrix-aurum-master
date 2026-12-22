import SwiftUI
import AppKit

@main
struct PreviewApp: App {
    @State private var scene=0
    var body: some Scene {
        WindowGroup("AURUM IV  ·  通话预览") {
            PreviewRoot(scene:$scene).preferredColorScheme(.dark)
        }
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width:1056,height:704)
        .commands {
            CommandGroup(replacing:.newItem) {}
            CommandMenu("预览场景") {
                ForEach(PreviewRoot.titles.indices,id:\.self) { n in
                    Button(PreviewRoot.titles[n]) { scene=n }.keyboardShortcut(KeyEquivalent(Character(String(n+1))))
                }
            }
        }
    }
}

private struct PreviewRoot:View {
    @Binding var scene:Int
    static let titles = ["视频","语音","来电","弱网","共享","iPad 竖屏"]
    static func still(_ name:String) -> Image {
        guard let file=Bundle.main.url(forResource:name,withExtension:"png"),let image=NSImage(contentsOf:file)
        else {return Image(systemName:"person.circle")}
        return Image(nsImage:image)
    }
    static let peer = still("remote"), me = still("local")
    @State private var muted=false
    @State private var speaker=true
    @State private var camera=true
    @State private var finished=false
    @State private var connecting=false
    @State private var started=Date().addingTimeInterval(-124)
    @State private var showFloating=false
    @State private var sharing=false
    @State private var flipped=false
    @State private var remoteVideo=true
    private let name="林晚"

    private var selection: Binding<Int> {
        #if SMOKE
        .constant(scene)
        #else
        $scene
        #endif
    }

    private var display: CallDisplay {
        var v=CallDisplay(peer:name,connected:true,camera:camera,muted:muted,speaker:speaker,sharing:sharing)
        v.remote=remoteVideo ? Self.peer:nil
        v.portrait=Self.peer
        v.path="WebRTC"
        v.quality=scene == 3 ? "RTT 785 ms · 估计缺帧 12% · 上限 480p" : "RTT 92 ms · 估计缺帧 0% · 上限 1080p"
        v.detail=[("示例数据","仅交互演示，不连接设备或通话服务。"),("麦克风",muted ? "静音":"已开启"),("声音",speaker ? "已开启":"已关闭")]
        v.reconnect=scene==3 ? "网络中断，正在重连（1/4）" : ""
        v.handoffPending=connecting
        v.preview=true
        v.started=started
        return v
    }

    var body: some View {
        ZStack {
            Color.black
            if finished {
                CallBackdrop()
                VStack(spacing:20) {
                    Image(systemName:"phone.down").font(.largeTitle)
                    Text("通话已结束").font(.title)
                    Button("重新预览") { scene=0; reset() }.controlSize(.large)
                }
            } else if scene==2 {
                CallInvitation(peer:name,subtitle:"私人语音来电 · 预览",photo:Self.peer,
                               answer:{scene=1;started=Date()},decline:{finished=true})
            } else {
                CallStage(state:display,action:act) {
                    Self.me.resizable().scaledToFill()
                        .scaleEffect(x:flipped ? -1:1,y:1)
                } extras:{
                    Button { connecting.toggle() } label:{
                        Label(connecting ? "取消转接模拟":"模拟转到另一台设备",systemImage:"arrow.left.arrow.right")
                    }
                    Button { remoteVideo.toggle() } label:{
                        Label(remoteVideo ? "模拟对方关闭视频":"模拟对方打开视频",systemImage:"person.crop.rectangle")
                    }
                }
                .id(scene)
                .modifier(PreviewSize(portrait:scene==5))
                if showFloating {
                    VStack {
                        HStack {
                            Button {showFloating=false} label:{
                                ZStack(alignment:.topTrailing) {
                                    if remoteVideo {Self.peer.resizable().scaledToFill()}
                                    else { Color.black.overlay(Text(name)) }
                                    Image(systemName:"xmark.circle.fill").font(.title2).padding(8)
                                }
                                .frame(width:218,height:144).clipShape(RoundedRectangle(cornerRadius:16))
                                .overlay(RoundedRectangle(cornerRadius:16).stroke(.white.opacity(0.5)))
                            }.buttonStyle(.plain)
                            Spacer()
                        }
                        Spacer()
                    }.padding(.top,88).padding(.leading,22)
                }
            }
        }.frame(minWidth:550,minHeight:430)
        .toolbar {
            ToolbarItem(placement:.principal) {
                Picker("预览场景",selection:selection) {
                    ForEach(Self.titles.indices,id:\.self) { index in Text(Self.titles[index]).tag(index) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        .onChange(of:scene) { _ in reset() }
        #if SMOKE
        .task { @MainActor in
            func settle() async { try? await Task.sleep(for:.seconds(0.42)) }
            func check(_ ok:Bool,_ msg:String) {
                precondition(ok, msg)
                print("PASS", msg)
            }
            await settle()
            guard let win=NSApp.windows.first(where:{$0.isVisible && $0.frame.width>520}) else { fatalError("Missing test window") }
            @MainActor func click(_ x:CGFloat, _ y:CGFloat) {
                let pt=NSPoint(x:win.frame.width/2+x,y:y)
                for kind in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                    if let evt=NSEvent.mouseEvent(with:kind,location:pt,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:win.windowNumber,context:nil,eventNumber:3,clickCount:1,pressure:1) {
                        win.sendEvent(evt)
                    }
                }
            }
            click(-191,82)
            await settle()
            check(muted,"mute")
            click(-117,82)
            await settle()
            check(!camera,"camera off")
            click(-43,82)
            await settle()
            check(!speaker,"remote sound off")
            click(191,82)
            await settle()
            check(finished,"hang up")
            scene=2
            await settle()
            click(69,82)
            await settle()
            check(scene==1 && !finished && !camera,"accept into voice")
            scene=2
            await settle()
            click(-69,82)
            await settle()
            check(finished,"reject")
            scene=4
            await settle()
            click(30,82)
            await settle()
            check(!sharing,"stop sharing")
            print("Call UI smoke passed")
            NSApp.terminate(nil)
        }
        #else
        .onAppear { NSApp.activate(ignoringOtherApps:true) }
        #endif
    }
    private func reset() {
        finished=false;connecting=false;showFloating=false;flipped=false
        sharing=scene==4; camera=scene != 1; remoteVideo=scene != 1; muted=false;speaker=true
    }
    private func act(_ command:CallAction) {
        switch command {
        case .mute: muted.toggle()
        case .camera: camera.toggle()
        case .audio: speaker.toggle()
        case .share: sharing.toggle()
        case .flip: flipped.toggle()
        case .pip: showFloating.toggle()
        case .end: finished=true
        case .retryMic: break
        }
    }
}

private struct PreviewSize: ViewModifier {
    let portrait: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if portrait { content.aspectRatio(0.75, contentMode:.fit).frame(maxWidth:650) }
        else { content }
    }
}
