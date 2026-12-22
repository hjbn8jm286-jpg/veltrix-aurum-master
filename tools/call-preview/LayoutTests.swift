import SwiftUI

@main
enum LayoutTests {
    static func main() {
        let moves: [CGFloat] = [-1600, -90, 0, 134, 1600]
        var samples = 0
        for area in [CGSize(width:320,height:500), CGSize(width:375,height:320),
                     CGSize(width:528,height:704), CGSize(width:680,height:480),
                     CGSize(width:960,height:640), CGSize(width:1366,height:1024)] {
            let small = area.height < 450
            let bounds = CallTileBounds(area:area, edge:small || area.width < 600 ? 14 : 26,
                                        top:small ? 62:90, bottom:small ? 82:124)
            for right in [true,false] {
                for low in [true,false] {
                    for dx in moves {
                        for dy in moves {
                            let p = bounds.point(right:right,low:low,translation:CGSize(width:dx,height:dy))
                            precondition(p.x - bounds.width/2 >= bounds.edge - 0.001)
                            precondition(p.x + bounds.width/2 <= area.width - bounds.edge + 0.001)
                            precondition(p.y - bounds.height/2 >= bounds.top - 0.001)
                            precondition(p.y + bounds.height/2 <= area.height - bounds.bottom + 0.001)
                            samples += 1
                        }
                    }
                }
            }
        }
        var model = CallDisplay(peer:"林晚",connected:false,camera:true,muted:false,speaker:true,sharing:false)
        model.path = "WebRTC"
        precondition(!model.weakLink && model.linkTitle == "连接中")
        model.connected = true
        for (line,expected) in [("RTT",false), ("RTT ? ms",false), ("RTT 92 ms · 估计缺帧 0% · 上限 1080p",false),
                                ("RTT 400 ms · 估计缺帧 3% · 上限 720p",true), ("RTT 90 ms · 估计缺帧 5% · 上限 720p",true)] {
            model.quality = line
            precondition(model.weakLink == expected)
            precondition(model.linkTitle == (expected ? "网络较弱":"WebRTC"))
        }
        model.reconnect = "网络中断，正在重连"
        precondition(model.linkTitle == "连接异常")
        model.english = true
        precondition(model.linkTitle == "Interrupted")
        model.shareStatus = "屏幕共享失败（需录屏许可）"
        precondition(model.shareFailed)
        model.shareStatus = "屏幕共享中"
        precondition(!model.shareFailed)
        print("Passed \(samples) drag positions, connection states and share error checks")
    }
}
