import SwiftUI

/// UI state only. PairingCard and the existing relay remain the authority on accepted data.
enum IntroductionStep: Equatable {
    case start, invite, receive, reply, confirm, returnCode, compare, finished

    var position: Int {
        switch self {
        case .start, .invite, .receive: return 1
        case .reply, .confirm, .returnCode: return 2
        case .compare, .finished: return 3
        }
    }

    func accepts(reply: Bool) -> Bool {
        switch self {
        case .receive: return true  // Also accepts a reply after the inviter relaunches.
        case .reply: return reply
        default: return false
        }
    }
}

public struct AurumPrimary: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold))
            .foregroundStyle(Color(red:0.10, green:0.085, blue:0.062))
            .multilineTextAlignment(.center)
            .padding(.horizontal,22).padding(.vertical,10)
            .frame(minHeight:46)
            .background(LinearGradient(colors:[
                Color(red:0.97,green:0.89,blue:0.72),
                Color(red:0.83,green:0.69,blue:0.44)
            ],startPoint:.topLeading,endPoint:.bottomTrailing),in:Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.3),lineWidth:1))
            .opacity(configuration.isPressed ? 0.76 : 1)
    }
}

struct WelcomeBackdrop: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            (dark ? Color(red:0.041,green:0.057,blue:0.085) : Color(red:0.988,green:0.978,blue:0.954))
            RadialGradient(colors:[Color(red:0.22,green:0.32,blue:0.47).opacity(dark ? 0.36 : 0.09), .clear],
                           center:UnitPoint(x:0.25,y:0.04),startRadius:0,endRadius:550)
            RadialGradient(colors:[Color(red:0.87,green:0.69,blue:0.39).opacity(0.12),.clear],
                           center:UnitPoint(x:0.77,y:0.73),startRadius:0,endRadius:380)
        }.ignoresSafeArea().accessibilityHidden(true)
    }
}

struct WelcomeEmblem: View {
    let symbol:String
    @Environment(\.colorScheme) var scheme
    var body:some View {
        let tint = scheme == .dark ? Color(red:0.92,green:0.81,blue:0.60) : Color(red:0.45,green:0.31,blue:0.12)
        ZStack {
            Circle().stroke(tint.opacity(0.17),lineWidth:1)
            Circle().inset(by:9).stroke(tint.opacity(0.42),lineWidth:1)
            Circle().inset(by:10).fill(tint.opacity(0.065))
            Image(systemName:symbol).font(.system(size:33,weight:.light)).foregroundStyle(tint)
        }.frame(width:96,height:96).accessibilityHidden(true)
    }
}

public struct WelcomeSpace: View {
    let english:Bool
    let busy:Bool
    let open:(Bool)->Void
    let remember:Binding<Bool>?
    public init(english:Bool, busy:Bool = false, remember:Binding<Bool>? = nil, open:@escaping (Bool)->Void) {
        self.english=english; self.busy=busy; self.open=open; self.remember=remember
    }
    public var body:some View {
        GeometryReader { frame in
            ScrollView {
                VStack(spacing:22) {
                    WelcomeEmblem(symbol:"envelope.open")
                    Text("AURUM IV").font(.system(size:38,weight:.medium,design:.serif)).tracking(5)
                        .accessibilityAddTraits(.isHeader)
                    Text(english ? "One place for the two of you." : "给两个人，留一处安静的地方。")
                        .font(.title3).multilineTextAlignment(.center)
                    VStack(spacing:12) {
                        Button { open(true) } label: {
                            Label(english ? "Enter private space" : "进入私人空间",systemImage:"person.2")
                        }.buttonStyle(AurumPrimary()).accessibilityIdentifier("space.personal")
                        Button { open(false) } label:{
                            Label(english ? "Open work space" : "使用工作空间",systemImage:"briefcase")
                                .padding(10).frame(minHeight:44)
                        }.buttonStyle(.plain).accessibilityIdentifier("space.work")
                    }.disabled(busy)
                    if let remember {
                        Toggle(english ? "Remember this choice" : "记住这次选择",isOn:remember).fixedSize()
                    }
                    if busy { ProgressView() }
                    Text(english ? "Private and work data stay separate. Switch spaces in Me." : "私人资料与工作资料分开保存，可在「我的」切换。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(26).frame(maxWidth:.infinity,minHeight:frame.size.height)
            }
        }.background(WelcomeBackdrop())
    }
}

public struct FirstConnection: View {
    let english:Bool
    let begin:(Bool)->Void
    public init(english:Bool, begin:@escaping (Bool)->Void) {
        self.english=english; self.begin=begin
    }
    public var body:some View {
        GeometryReader { frame in
            ScrollView {
                VStack(spacing:20) {
                    WelcomeEmblem(symbol:"link")
                    VStack(spacing:12) {
                        Text(english ? "Just the two of you" : "只属于你们两个人")
                            .font(.system(.largeTitle,design:.serif).weight(.medium))
                            .accessibilityAddTraits(.isHeader)
                        Text(english ? "Invite one person to exchange messages, letters and memories. Compare your safety numbers together before sharing anything personal." : "和一个人聊天，交换书信，留下共同回忆。\n你们各自确认邀请，再一起核对安全码。")
                            .font(.body).lineSpacing(5).foregroundStyle(.secondary).frame(maxWidth:400)
                    }
                    VStack(spacing:6) {
                        Button { begin(true) } label: {
                            Label(english ? "Invite someone" : "邀请对方",systemImage:"paperplane")
                                .frame(minWidth:148)
                        }.buttonStyle(AurumPrimary()).accessibilityIdentifier("pair.invite")
                        Button { begin(false) } label: {
                            Label(english ? "I have a code" : "我收到配对码了",systemImage:"qrcode")
                                .font(.body.weight(.medium)).padding(.horizontal,14).frame(minHeight:46)
                        }.buttonStyle(.plain).accessibilityIdentifier("pair.receive")
                    }.padding(.top,6)
                    Text(english ? "Test build · Use fictional content. Independent audit pending." : "内测期间请使用虚构内容，独立安全审计尚未完成。")
                        .font(.footnote).foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).padding(26)
                    .frame(maxWidth:.infinity,minHeight:frame.size.height)
            }
        }.background(WelcomeBackdrop())
    }
}
