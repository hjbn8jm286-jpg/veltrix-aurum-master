import SwiftUI

// All controls reflect the live bridge. Actions are owned by the platform call host.
struct CallDisplay {
    var peer: String
    var connected: Bool
    var camera: Bool
    var muted: Bool
    var speaker: Bool
    var sharing: Bool
    var startingShare = false
    var shareStatus = ""
    var shareFailed: Bool {
        ["失败","中断","不可用","异常"].contains(where:shareStatus.contains)
    }
    var recording = false
    var remote: Image?
    var portrait: Image?
    var path = ""
    var quality = ""
    var reconnect = ""
    var caution = ""
    var hint = ""
    var micProblem = false
    var cameraProblem = ""
    var detail: [(String,String)] = []
    var canFloat = true
    var handoffPending = false
    var started: Date?
    var english = false
    var preview = false

    func text(_ zh:String, _ en:String) -> String { english ? en : zh }
    var weakLink: Bool {
        // Only report actual observations. Unknown metrics have a neutral appearance.
        let words = quality.split(separator:" ")
        if let pos = words.firstIndex(of:"RTT"), pos+1 < words.count,
           let value = Int(words[pos+1]), value >= 400 { return true }
        for word in words where word.last == "%" {
            if let loss = Int(word.dropLast()), loss >= 5 { return true }
        }
        return false
    }
    var linkTitle: String {
        if !reconnect.isEmpty { return text("连接异常","Interrupted") }
        if !connected { return text("连接中","Connecting") }
        if weakLink { return text("网络较弱","Weak network") }
        return path.isEmpty ? text("已连接","Connected") : path
    }
}

enum CallAction { case mute, camera, audio, share, flip, pip, retryMic, end }

private let brass = Color(red:0.95,green:0.82,blue:0.59)
private let vermilion = Color(red:0.91,green:0.245,blue:0.25)
private let jade = Color(red:0.45,green:0.90,blue:0.71)
private struct CallGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) var solid
    let radius: CGFloat
    func body(content:Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        content
            .background(Color(white:0.075).opacity(solid ? 1 : 0.61),in:shape)
            .background(.ultraThinMaterial,in:shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.16),lineWidth:0.8))
            .shadow(color:.black.opacity(0.18),radius:12,y:5)
    }
}

private struct PressCallControl: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed && !reduced ? 0.94 : 1)
            .animation(.easeOut(duration:0.11),value:configuration.isPressed)
    }
}

private struct CallKey: View {
    let icon: String
    let name: String
    let size: CGFloat
    var active = false
    var destructive = false
    var enabled = true
    var labels = true
    var highlighted = false
    @State private var hover = false
    var body: some View {
        VStack(spacing:6) {
            Image(systemName:icon)
                .font(.system(size:size*0.405,weight:.medium))
                .frame(width:size,height:size)
                .foregroundStyle(active && !destructive ? Color.black : Color.white)
                .background(destructive ? vermilion : (active ? (highlighted ? brass : .white) : .white.opacity(hover ? 0.24 : 0.105)),in:Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.1),lineWidth:0.6))
            if labels {
                Text(name).font(.system(size:12,weight:.medium)).lineLimit(1).minimumScaleFactor(0.78)
                    .frame(width:size+12)
            }
        }.contentShape(Rectangle()).opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
        .accessibilityElement(children:.ignore).accessibilityLabel(name)
    }
}

struct CallBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors:[Color(red:0.105,green:0.102,blue:0.111),Color(red:0.047,green:0.044,blue:0.052)],startPoint:.topLeading,endPoint:.bottomTrailing)
            RadialGradient(colors:[Color(red:0.43,green:0.32,blue:0.20).opacity(0.52),.clear],center:UnitPoint(x:0.46,y:0.4),startRadius:0,endRadius:440)
            Canvas { context, size in
                for i in 0...25 {
                    let t = CGFloat(i)/25, w=size.width, h=size.height
                    var path = Path()
                    path.move(to:CGPoint(x:-4,y:h*(0.40+t*0.30)))
                    path.addCurve(to:CGPoint(x:w+4,y:h*(0.37+t*0.38)),
                                  control1:CGPoint(x:w*0.32,y:h*(0.95-t*0.55)),
                                  control2:CGPoint(x:w*0.76,y:h*(0.15+t*0.80)))
                    context.stroke(path,with:.color(brass.opacity(0.105)),lineWidth:0.58)
                }
            }.accessibilityHidden(true)
        }.ignoresSafeArea()
    }
}

struct VoicePortrait: View {
    let name: String
    let photo: Image?
    let diameter: CGFloat
    var body: some View {
        ZStack {
            ForEach([1.52,1.30,1.13],id:\.self) { ratio in
                Circle().stroke(brass.opacity(ratio>1.40 ? 0.11 : 0.21),lineWidth:0.8)
                    .frame(width:diameter*ratio,height:diameter*ratio)
            }
            Group {
                if let photo { photo.resizable().scaledToFill() }
                else {
                    Circle().fill(LinearGradient(colors:[Color(red:0.42,green:0.34,blue:0.25),Color(red:0.18,green:0.16,blue:0.16)],startPoint:.topLeading,endPoint:.bottomTrailing))
                        .overlay(Text(String(name.prefix(1))).font(.system(size:diameter*0.4,weight:.medium,design:.serif)).foregroundStyle(brass))
                }
            }
            .frame(width:diameter,height:diameter).clipShape(Circle())
            .overlay(Circle().strokeBorder(brass.opacity(0.85),lineWidth:1.2))
        }.accessibilityHidden(true)
    }
}

struct CallTileBounds {
    let area: CGSize
    let edge: CGFloat
    let top: CGFloat
    let bottom: CGFloat
    var width: CGFloat {
        max(1,min(max(104,min(206,area.width * 0.192)),(area.height-top-bottom)*4/3,area.width-2*edge))
    }
    var height: CGFloat { width*0.75 }
    func point(right:Bool, low:Bool, translation:CGSize) -> CGPoint {
        let x = width/2 + edge
        let y = top + height/2
        let maxX = max(x,area.width-x)
        let maxY = max(y,area.height-bottom-height/2)
        return CGPoint(x:min(maxX,max(x,(right ? maxX : x)+translation.width)),
                       y:min(maxY,max(y,(low ? maxY : y)+translation.height)))
    }
}

struct CallStage<Local:View,Extras:View>: View {
    let state: CallDisplay
    let action: (CallAction)->Void
    @ViewBuilder let local: ()->Local
    @ViewBuilder let extras: ()->Extras
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var type
    @State private var right = true
    @State private var low = false
    @GestureState private var translation = CGSize.zero
    @State private var visible = true
    @State private var inspector = false
    @State private var controls = false
    @State private var confirmShare = false
    @State private var fill: Bool?
    @State private var touched = Date()
    @State private var hover = false
    @State private var drag = false

    private var canHide: Bool {
        state.remote != nil && !state.sharing && !state.shareFailed && !state.startingShare && !state.weakLink && !state.recording && !state.handoffPending &&
        state.caution.isEmpty && !state.micProblem && state.reconnect.isEmpty &&
        state.cameraProblem.isEmpty && state.connected && !voiceOver && !type.isAccessibilitySize &&
        !hover && !drag && !inspector && !controls && !confirmShare
    }
    private var chrome: Bool { visible || !canHide }
    private var fade: Animation? { reduceMotion ? nil : .easeInOut(duration:0.22) }
    private func reveal() {
        if !visible { withAnimation(fade) { visible = true } }
        if Date().timeIntervalSince(touched) > 0.45 { touched = Date() }
    }
    private func t(_ zh:String,_ en:String)->String { state.text(zh,en) }

    var body: some View {
        GeometryReader { geo in
            let size=geo.size
            let narrow = size.width < 600
            let cropped = fill ?? (size.width < size.height && !state.sharing)
            let small = size.height < 450
            let inset:CGFloat = narrow || small ? 14 : 26
            ZStack {
                Color.black
                if let frame=state.remote {
                    frame.resizable().aspectRatio(contentMode:cropped ? .fill : .fit)
                        .frame(width:size.width,height:size.height).clipped()
                    LinearGradient(colors:[.black.opacity(0.55),.clear,.clear,.black.opacity(0.52)],startPoint:.top,endPoint:.bottom)
                        .opacity(chrome ? 1:0)
                } else {
                    CallBackdrop()
                    voiceStage(size)
                }
                Color.clear.contentShape(Rectangle())
                    .onTapGesture {
                        if chrome && canHide { withAnimation(fade) { visible = false } }
                        else { reveal() }
                    }
                    .accessibilityHidden(true)
                if !chrome && (state.muted || !state.speaker) {
                    HStack(spacing:10) {
                        if state.muted { Image(systemName:"mic.slash.fill") }
                        if !state.speaker { Image(systemName:"speaker.slash.fill") }
                    }.padding(12).modifier(CallGlass(radius:22))
                        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                        .padding(inset).allowsHitTesting(false)
                }
                if state.camera && !state.sharing {
                    let bounds = CallTileBounds(area:size,edge:inset,top:small ? 62:90,bottom:small ? 82:124)
                    selfTile(bounds)
                }
                VStack(spacing:8) {
                    header(narrow:narrow,small:small,cropped:cropped)
                    notices
                    Spacer(minLength:0)
                    dock(width:size.width,small:small,cropped:cropped)
                }
                .padding(.horizontal,inset).padding(.top,small ? 6:18).padding(.bottom,small ? 10:22)
                .opacity(chrome ? 1:0).allowsHitTesting(chrome).accessibilityHidden(!chrome)
            }.frame(width:size.width,height:size.height).clipped()
            #if os(macOS)
            .onContinuousHover { phase in
                if case .active = phase { reveal() }
            }
            #endif
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme,.dark)
        .task(id:touched) {
            do { try await Task.sleep(for:.seconds(5)) } catch { return }
            if canHide { withAnimation(fade) { visible=false } }
        }
        .onChange(of:canHide) { _ in visible = true; touched = Date() }
        .onChange(of:state.remote == nil) { empty in if empty {fill = nil} }
        .confirmationDialog(t("确认共享？","Share your screen?"),isPresented:$confirmShare,titleVisibility:.visible) {
            Button(t("开始共享","Start sharing")) { action(.share) }
            Button(t("取消","Cancel"),role:.cancel) {}
        } message: {
            #if os(macOS)
            Text(t("对方将看到主屏幕上的内容，包括通知。请先收起私人信息。","Your entire main display, including notifications, will be visible."))
            #else
            Text(t("对方将看到本应用的画面，请先收起私人信息。","Your app window will be visible. Hide private information first."))
            #endif
        }
    }

    private func voiceStage(_ size: CGSize) -> some View {
        let short = size.height < 460
        return VStack(spacing:short ? 8:18) {
            VoicePortrait(name:state.peer,photo:state.portrait,diameter:min(156,size.height*0.22))
            Text(state.peer).font(.system(size:short ? 23:34,weight:.medium,design:.serif))
                .lineLimit(1).padding(.horizontal,24)
            HStack(spacing:8) {
                Image(systemName:"waveform").foregroundStyle(brass)
                Text(!state.connected ? t("等待对方加入","Waiting for your contact") :
                        state.camera ? t("对方未发送画面","Waiting for video") : t("语音通话","Audio call"))
            }.font(.callout).foregroundStyle(.white.opacity(0.78))
        }.padding(.bottom,short ? 14:38)
    }

    private func selfTile(_ b:CallTileBounds) -> some View {
        let tile = RoundedRectangle(cornerRadius:b.width<150 ? 14:19,style:.continuous)
        return ZStack(alignment:.bottomLeading) {
            Color(white:0.10)
            local().allowsHitTesting(false)
            if !state.cameraProblem.isEmpty {
                Color(white:0.12).overlay(Image(systemName:"video.slash").font(.title2))
            }
            LinearGradient(colors:[.clear,.black.opacity(0.46)],startPoint:.center,endPoint:.bottom)
            HStack(spacing:5) {
                if state.muted { Image(systemName:"mic.slash.fill") }
                Text(t("我","You"))
            }.font(.caption.weight(.medium)).padding(10)
        }
        .frame(width:b.width,height:b.height)
        .clipShape(tile).overlay(tile.strokeBorder(.white.opacity(0.42),lineWidth:1))
        .shadow(color:.black.opacity(0.28),radius:12,y:5)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance:2)
            .updating($translation) { value,offset,_ in offset=value.translation }
            .onChanged { _ in drag=true }
            .onEnded { value in
                let p = b.point(right:right,low:low,translation:value.translation)
                withAnimation(reduceMotion ? nil : .spring(response:0.34,dampingFraction:0.85)) {
                    right = p.x >= b.area.width/2
                    low = p.y >= b.area.height/2
                    drag=false
                }
                reveal()
            })
        .onChange(of:translation) { if $0 == .zero {drag=false} }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(t("本机预览","Self view"))
        .accessibilityAction(named:Text(t("左右移动","Switch sides"))) { right.toggle() }
        .accessibilityAction(named:Text(t("上下移动","Move vertically"))) { low.toggle() }
        .position(b.point(right:right,low:low,translation:translation))
    }

    private func header(narrow:Bool,small:Bool,cropped:Bool) -> some View {
        HStack(spacing:12) {
            VStack(alignment:.leading,spacing:5) {
                if state.remote != nil {
                    Text(state.peer).font(.system(size:narrow ? 19:23,weight:.semibold)).lineLimit(1)
                } else {
                    Text("AURUM IV").tracking(3).font(.system(size:16,weight:.medium,design:.serif)).foregroundStyle(brass)
                }
                HStack(spacing:7) {
                    if state.connected,let start=state.started {
                        Text(start,style:.timer).monospacedDigit().fixedSize()
                    }
                    if narrow && state.connected {
                        Text(t("加密未独立核验","Unaudited")).lineLimit(1)
                    }
                    if !narrow && state.connected {
                        Text("·")
                        Label(t("加密尚未独立核验","Encryption not independently audited"),systemImage:"lock").lineLimit(1)
                    }
                    if state.preview { Text(t("预览","Preview")).foregroundStyle(brass) }
                }.foregroundStyle(.white.opacity(0.85)).font(.caption)
            }
            .shadow(color:.black.opacity(0.55),radius:5)
            Spacer(minLength:0)
            Button { inspector.toggle() } label: {
                HStack(spacing:7) {
                    Image(systemName:state.reconnect.isEmpty && !state.weakLink ? "cellularbars" : "wifi.exclamationmark")
                        .foregroundStyle(!state.reconnect.isEmpty || state.weakLink ? .orange :
                            (state.quality.isEmpty ? Color.white : jade))
                    if !narrow {
                        Text(state.linkTitle).font(.callout.weight(.medium)).lineLimit(1)
                    }
                    Image(systemName:"info.circle").font(.callout)
                }.padding(.horizontal,14).frame(height:small ? 38:44).modifier(CallGlass(radius:24))
            }.buttonStyle(PressCallControl()).accessibilityLabel(t("通话详情","Call details") + " · " + state.linkTitle)
                .popover(isPresented:$inspector) { details }
            if narrow && state.remote != nil {
                Button { fill = !cropped; reveal() } label: {
                    Image(systemName:cropped ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right")
                        .frame(width:44,height:44).modifier(CallGlass(radius:24))
                }.buttonStyle(PressCallControl())
                .accessibilityLabel(cropped ? t("显示完整画面","Fit video"):t("填满窗口","Fill window"))
            }
            if !narrow {
                Button { action(.pip) } label: {
                    Image(systemName:"pip.enter").font(.system(size:17,weight:.medium))
                        .frame(width:44,height:44).modifier(CallGlass(radius:24))
                }.buttonStyle(PressCallControl()).disabled(!state.canFloat)
                    .opacity(state.canFloat ? 1:0.45)
                    .accessibilityLabel(t("画中画","Picture in picture")).help(t("画中画","Picture in picture"))
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if !state.hint.isEmpty { notice(state.hint,"network",brass).textSelection(.enabled) }
        if state.recording { notice(t("正在录制","Recording"),"record.circle.fill",.red) }
        if !state.caution.isEmpty { notice(state.caution,"exclamationmark.shield.fill",.orange) }
        if !state.reconnect.isEmpty { notice(state.reconnect,"wifi.exclamationmark",.orange) }
        else if state.weakLink { notice(t("网络较弱","Weak network"),"wifi.exclamationmark",.orange) }
        if state.shareFailed { notice(t("共享异常，请查看通话详情","Sharing failed. See call details."),"display",.orange) }
        if state.sharing {
            Button { action(.share) } label: {
                Label(t("共享中  ·  停止共享","Sharing  ·  Stop sharing"),systemImage:"stop.circle.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(.black)
                    .padding(.horizontal,16).frame(minHeight:40).background(brass,in:Capsule())
            }.buttonStyle(.plain)
        } else if state.startingShare { notice(t("正在启动共享","Preparing to share"),"display",brass) }
        else if state.handoffPending { notice(t("等待另一台设备接听","Waiting for the other device"),"arrow.left.arrow.right",brass) }
        else if state.micProblem && !state.muted && state.connected {
            Button { action(.retryMic) } label: {
                notice(t("麦克风未启动 · 重试","Microphone unavailable · Retry"),"mic.slash",.orange)
            }.buttonStyle(.plain)
        } else if state.camera && !state.cameraProblem.isEmpty {
            notice(state.cameraProblem,"video.slash",.orange)
        }
    }

    private func notice(_ message:String,_ icon:String,_ color:Color) -> some View {
        Label(message,systemImage:icon).font(.footnote.weight(.medium)).lineLimit(2)
            .foregroundStyle(color).padding(.horizontal,14).padding(.vertical,8)
            .modifier(CallGlass(radius:16))
    }

    private var details: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:15) {
                HStack {
                    Text(t("通话详情","Call details")).font(.title2.weight(.semibold))
                    Spacer()
                    Button { inspector=false } label: {
                        Image(systemName:"xmark.circle.fill").font(.title2)
                    }.buttonStyle(.plain).accessibilityLabel(t("关闭","Close"))
                }
                Label(t("仅双方参与，不自动录制。加密尚未独立核验。","Two participants. No automatic recording. Encryption not independently audited."),systemImage:"lock.shield")
                    .font(.callout).foregroundStyle(brass).fixedSize(horizontal:false,vertical:true)
                Divider()
                let fields = [(t("传输路径","Path"),state.path),(t("网络质量","Network"),state.quality)] + state.detail
                ForEach(fields.indices,id:\.self) { i in
                    let field = fields[i]
                    if !field.1.isEmpty {
                        VStack(alignment:.leading,spacing:4) {
                            Text(field.0).font(.caption).foregroundStyle(.secondary)
                            Text(field.1).font(.body).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                }
            }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
        }
        #if os(macOS)
        .frame(width:350,height:362)
        #else
        .frame(idealWidth:350,idealHeight:440)
        #endif
        .environment(\.colorScheme,.dark)
    }

    private func dock(width:CGFloat,small:Bool,cropped:Bool) -> some View {
        let compact = width < 500 || small || type.isAccessibilitySize
        let size:CGFloat = compact ? 44 : 50
        let showSpeaker = width >= 393
        let showShare = width >= 335
        let full = width >= 600 && !small
        return HStack(spacing:full ? 12 : (compact ? 5:6)) {
            key(.mute,state.muted ? "mic.slash.fill":"mic.fill",
                state.muted ? t("取消静音","Unmute") : t("静音","Mute"),size,compact,active:state.muted)
            key(.camera,state.camera ? "video.fill":"video.slash.fill",
                state.camera ? t("关视频","Video off") : t("开视频","Video on"),size,compact,
                active:!state.camera,enabled:!state.sharing && !state.startingShare)
            if showSpeaker {
                key(.audio,state.speaker ? "speaker.wave.2.fill":"speaker.slash.fill",
                    state.speaker ? t("关闭声音","Sound off") : t("打开声音","Sound on"),size,compact,active:!state.speaker)
            }
            if showShare {
                key(.share,state.sharing ? "stop.fill":"rectangle.on.rectangle",
                    state.sharing ? t("停止共享","Stop") : t("共享","Share"),size,compact,
                    active:state.sharing,enabled:state.sharing || (state.connected && !state.startingShare))
            }
            Button { controls.toggle() } label: {
                CallKey(icon:"ellipsis",name:t("更多","More"),size:size,active:controls,labels:!compact)
            }
            .buttonStyle(PressCallControl()).help(t("更多","More"))
            .popover(isPresented:$controls) {
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Text(t("更多操作","Options")).font(.headline)
                        Spacer()
                        Button { controls=false } label: { Image(systemName:"xmark.circle.fill").font(.title2) }
                            .accessibilityLabel(t("关闭","Close"))
                    }.padding(.bottom,6)
                    if !showSpeaker {
                        option(.audio,"speaker.wave.2",state.speaker ? t("关闭对方声音","Sound off"):t("打开对方声音","Sound on"))
                    }
                    if !showShare {
                        option(.share,"rectangle.on.rectangle",state.sharing ? t("停止共享","Stop sharing"):t("共享","Share"))
                            .disabled(!state.sharing && (!state.connected || state.startingShare))
                    }
                    if width<600 { option(.pip,"pip.enter",t("画中画","Picture in picture")).disabled(!state.canFloat) }
                    option(.flip,"arrow.triangle.2.circlepath.camera",t("切换镜头","Switch camera"))
                        .disabled(!state.camera || state.sharing)
                    if state.remote != nil && width >= 600 {
                        Button { fill = !cropped; controls=false } label: {
                            Label(cropped ? t("显示完整画面","Fit video"):t("填满窗口","Fill window"),
                                  systemImage:cropped ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right")
                        }
                    }
                    Divider()
                    extras()
                }
                .buttonStyle(.plain).labelStyle(.titleAndIcon).padding(20)
                .frame(idealWidth:264,minHeight:178,alignment:.topLeading)
                .environment(\.colorScheme,.dark)
            }
            if full { Rectangle().fill(.white.opacity(0.18)).frame(width:1,height:36).offset(y:-9) }
            key(.end,"phone.down.fill",t("挂断","End"),size,compact,destructive:true)
        }
        .padding(.horizontal,full ? 18:10).padding(.vertical,full ? 14:10)
        .modifier(CallGlass(radius:compact ? 36:34))
        .onHover { hover=$0 }
        .accessibilityElement(children:.contain)
    }

    private func issue(_ command:CallAction) {
        reveal()
        if command == .share && !state.sharing { confirmShare=true }
        else { action(command) }
    }

    private func option(_ command:CallAction,_ symbol:String,_ text:String) -> some View {
        Button { controls=false; issue(command) } label: {
            Label(text,systemImage:symbol).frame(minHeight:34)
        }
    }

    private func key(_ command:CallAction,_ symbol:String,_ title:String,_ size:CGFloat,_ compact:Bool,
                     active:Bool=false,enabled:Bool=true,destructive:Bool=false) -> some View {
        Button { issue(command) } label: {
            CallKey(icon:symbol,name:title,size:size,active:active,destructive:destructive,enabled:enabled,labels:!compact,highlighted:command == .share)
        }
        .buttonStyle(PressCallControl()).help(title).disabled(!enabled)
        .accessibilityIdentifier("call-\(command)")
    }
}

struct CallInvitation: View {
    let peer:String
    let subtitle:String
    var english = false
    var photo:Image?
    let answer:(()->Void)?
    let decline:()->Void
    var body: some View {
        ZStack {
            CallBackdrop()
            VStack(spacing:16) {
                Text("AURUM IV").font(.system(.headline,design:.serif)).tracking(3).foregroundStyle(brass)
                Spacer(minLength:8)
                VoicePortrait(name:peer,photo:photo,diameter:108)
                Text(peer).font(.system(.largeTitle,design:.serif).weight(.medium)).lineLimit(1)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength:8)
                HStack(spacing:68) {
                    Button(action:decline) {
                        CallKey(icon:"phone.down.fill",name:answer == nil ? (english ? "Cancel":"取消"):(english ? "Decline":"拒接"),size:58,destructive:true)
                    }
                    if let answer {
                        Button(action:answer) {
                            VStack(spacing:6) {
                                Image(systemName:"phone.fill").font(.title2)
                                    .frame(width:58,height:58).background(Color(red:0.12,green:0.65,blue:0.39),in:Circle())
                                Text(english ? "Answer":"接听").font(.caption.weight(.medium))
                            }
                        }
                    }
                }.buttonStyle(PressCallControl())
            }.foregroundStyle(.white).padding(.vertical,30).padding(.horizontal,16)
        }.environment(\.colorScheme,.dark)
    }
}
