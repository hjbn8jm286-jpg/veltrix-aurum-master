# AURUM IV 0.9.8 · 私有通话中继

此服务供一对已绑定的用户使用。两个客户端均主动向同一 WSS 地址建立连接。服务器转发 ACS1 信令和加密的 ICE 协商消息，WSS 也可转发 SFrame 媒体。服务器可看到设备角色、时序及数据量。每套配置只服务一对用户，连接和推送令牌保存在进程内，重启后各设备需重连。未做大规模部署或独立安全审计。

## 部署

准备一台外网可达的主机、解析到该主机的域名以及与域名匹配的有效 TLS 证书和私钥。使用独立的非特权账号，在本目录内运行以下命令。示例采用 Python 3.11 或更高版本和 TCP 9443。替换证书路径并按需配置防火墙。不要把私钥、推送凭据或设备配置提交到仓库。

```sh
umask 077
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python server.py "$HOME/aurum-devices.json" --init
.venv/bin/python server.py "$HOME/aurum-devices.json" --bind 0.0.0.0 --port 9443 \
  --cert /path/to/fullchain.pem --key /path/to/privkey.pem
```

把生成文件中对应设备的 token 分别安全交给设备持有人。a_mac 和 a_tablet 属于同一个人，b_mac 和 b_tablet 属于另一人。每台设备只需自身的凭据。遗失设备时替换对应 token 并重启服务，现有连接会断开。服务端拒绝同一凭据同时重复上线。

在 Mac 聊天工具栏打开「互联网通话」，在 iPad 的「我 → 私人语音、视频与屏幕共享」打开通话设置。填写同一地址，例如 `wss://calls.example.org:9443`，以及各自凭据。先绑定同一关系，再连接通话服务。呼叫从语音开始，接听后可打开相机。转接时保持目标设备在线，点击「转到另一台设备」并在目标设备确认。目标设备和对端完成新会话双向验证后才替换原连接。转接不会自动开启新设备的摄像头。局域网直连通话与中继通话是两条不同路径，此转接流程适用于从中继拨出的通话。

## iPad 锁屏来电

现有 0.9.9 iPadPush.app 的显式标识为 `com.veltrix.aurumiv.candidate094`。内嵌描述文件和签名均为 development，已启用 AurumVoIP 和 voip 后台模式。公网中继已配置 APNs 沙盒。0.9.4 曾在锁屏状态接听成功，0.9.9 和本分支尚未完成真机复测。生产环境需要匹配的发行描述文件、签名权限和生产端配置。

客户端收到 online 后注册 PushKit 令牌。中继对拨号和转接的每个目标都尝试唤醒，即使目标在线、已通过 WSS 收到响铃或转接通知，也会尝试推送。缺少 push 配置或目标令牌时跳过。本分支的令牌轮换保护尚未部署，详见[核对清单](../../docs/VOIP-LOCKSCREEN-CHECKLIST.md)。

如需配置其他构建，在 Apple Developer 中为独立 App ID 启用 Push Notifications，准备覆盖设备且包含 aps-environment 的描述文件、匹配的签名身份，以及对应的 VoIP 服务证书和私钥。将以下 push 配置加入服务端 JSON 顶层，与 devices 同级。开发环境用 sandbox，生产环境改用 false。证书及密钥须为服务账号可读的 PEM 文件。

```json
{
  "push": {
    "bundle": "com.example.aurum",
    "sandbox": true,
    "certificate": "/path/to/voip.pem",
    "key": "/path/to/voip-key.pem"
  }
}
```

在仓库根目录构建和安装独立客户端。命令使用本机 Xcode、匹配的开发签名及已经生成的 iOS Rust 库。

```sh
bash scripts/build_aurum_xcframework.sh
python3 scripts/build_call_client.py --device "$IPAD_UDID" --profile "$PROFILE" \
  --bundle "$APP_ID" --output "$HOME/AURUM-094.app"
xcrun devicectl device install app --device "$IPAD_UDID" "$HOME/AURUM-094.app"
```

签名脚本只对具有相匹配权限的显式 App ID 加入推送权限与 voip 后台模式。普通通配描述文件可用于前台验收。启用推送的客户端会把 WSS 设备凭据保存在本机钥匙串。APNs 只携带呼叫标识和过期时间。绑定资料仍从原资料库获取。设备需要已完成首次解锁。首次运行和服务端重启后请打开应用并确认在线。真机验收需在不同网络下检查锁屏接听、拒接、超时、过期推送、应用重启和转接失败回退。

## 验证

在本目录运行 `.venv/bin/python test_service.py -v`。客户端合成测试在仓库根目录运行以下命令。

```sh
work=$(mktemp -d)
bash scripts/build_call_soak.sh "$work/trial" scripts/RelayTrial.swift
services/calls/.venv/bin/python scripts/test_call_relay.py "$work/trial"
```

如已通过 scripts/test_device_sync.py 安装本版本的独立 MirrorProbe，可在最后一条命令追加 `--device "$IPAD_UDID"`。测试会在本机 Wi-Fi 接口上创建临时加密服务，关闭进程即失效。临时信任锚只用于测试会话，不安装到系统。合成测试不使用用户资料库、相机或麦克风。

## 中继拥塞检查

运行服务测试时，test_slow_receiver_does_not_block_reverse_media 让一个方向的媒体写入等待，同时检查反向记录能否到达。中继在锁内验证通话编号和收件连接，在锁外等待媒体写入。同一条 WebSocket 连接仍按顺序读取。接收队列高水位为 4 帧，写入缓冲高水位为 16 KiB。持续两秒无法完成写入时关闭慢连接。

中继锁竞争的测试结果不能直接推算跨公网通话延迟。真机验收应同时记录接收帧数、连续画面最大间隔及双方实测往返时间。服务重启后设备需要重新连接才能重新登记推送令牌。

## 0.9.8 的可选 TURN 部署

两个终端在通话建立后均报告支持 WebRTC 时，服务端才签发独立的四小时 TURN 凭据。设备优先尝试 UDP 直连，对方可以看到 ICE 候选地址。若无法直连，可使用 TURN。客户端与 TURN 的连接可选 UDP 或 TCP，中继到对端使用 UDP。没有配置 TURN、旧版客户端或数据通道不可用时沿用 WSS。WSS 仍须在线。媒体使用无序 WebRTC 数据通道，保留原有端到端加密格式。视频按网络和编码负载调整到 1080p、720p 或 480p。

在服务器上进入 turn 目录，先将 turnserver.conf 的 realm 调整为实际域名。使用宿主机网络，放行 TCP 和 UDP 3478、UDP 49160 至 49190。WSS 仍使用其原有 TLS 端口。示例仅配置 IPv4。请保留私网地址限制和用量限制。

```sh
sudo python3 init.py "$PRIVATE_IPV4" "$PUBLIC_IPV4"
sudo docker compose up -d
```

初始化只执行一次。将 private.conf 中 static-auth-secret 的值通过服务器本地受限配置写入 WSS 服务的设备 JSON 顶层对象 turn 的 secret 字段。turn.host 填写与 WSS 相同的主机名，省略端口。重启 WSS 服务后重新连接设备。禁止将上述文件打包到客户端或提交源码库。回退时移除 turn 配置并重启 WSS，确认客户端恢复后再停用 coturn。

在测试客户端分别设置 relayOnly 为 true 或 allowRTC 为 false 可验证强制 TURN 和 WSS。记录实际选中路径、两端解码统计和最长画面间隔。单看 ICE 连接成功不能确认音视频质量。

### 真实服务测试程序

```sh
bash scripts/build_call_soak.sh /tmp/aurum-rtc-trial scripts/RTCTrial.swift
```

只在隔离的测试设备和测试账号上运行。通过进程环境设置 AURUM_LAB_URL、AURUM_LAB_SESSION（本次随机生成，两端相同）、AURUM_CONTINUUM_LOOPBACK=1 和 AURUM_LAB_A、AURUM_LAB_B 两个独立设备的凭据。FORCE 可设为 auto、turn、udp 或 wss，SPAN 是采样秒数。Mac 进程使用 TABLET=yes 时，先以 AURUM_RTC_TRIAL=1 构建独立 iPad probe，再为平板进程提供相同服务、会话、模式、回环选项以及单独的 AURUM_LAB_C。凭据严禁硬编码。两端生成移动行图案和静音采样，关闭扬声器。记录转接后接收画面总数、1080p、720p、480p 帧数、最大间隔、链路估计和数据通道计数。检查每秒的路径标识，强制 TURN 仍可能回退 WSS。

### 0.9.8 配额与故障排查

本版服务器使用每条分配 375000 字节每秒，总计 6000000 字节每秒。多个网络接口及 UDP、TCP 候选会占用多条分配。原来的 1500000 配置在隔离实验里触发了 486 Allocation Bandwidth Quota Reached。运行 `sh turn/check_capacity.sh` 在禁用外部网络的临时容器中做收发回归。该脚本的回环设置和临时账号仅用于隔离容器。生产配置仍然限制私网地址、用户及总分配数。

升级已有实例时，先在服务器上备份 private.conf 与 turnserver.conf。保留原域名、地址映射及认证配置，分别将两个文件的 max-bps 更新为 375000。确认没有活动通话，再在 turn 目录运行 `docker compose up -d --force-recreate`，确认两个传输协议的监听端口均正常。回退时恢复两个备份并重新创建容器。信令服务协议保持兼容。

客户端在 WSS 可用时为同一次通话最多重试两次。优先回退 WSS，重建通道后再恢复媒体。每轮的 SDP 和 ICE 候选均携带序号。延迟持续较高且平稳的 TURN 路径按相对基线的排队延迟判断升档，同时保留绝对延迟和丢包保护。WSS 按绝对延迟保护。中继视频 480p、720p、1080p 的平均编码目标上限分别是 420、900、1600 kbps。

真机试验输出 video 后两列分别是 Mac 收到并通过验证的 RTC、WSS 视频包累计数，retry 为重试序号，elapsed 为基于单调时钟的实际秒数。视频包数与解码数分开记录。最大间隔包含测试首尾等待，不能与旧版仅统计帧间隔的日志直接对比。自动模式可能选择本地接口，需要用强制中继验证经过公网的媒体。不要把所有解码帧都归入当前界面显示的路径。

### 0.9.8 可选 UDP 中继

升级时先备份 WSS 服务与 coturn 的配置。将 coturn 实际读取的 private.conf 和模板中的 max-port 都调整为 49190，保留认证配置。确认无通话后重建 coturn 容器。旧服务的 UDP 49191 防火墙规则可沿用，单独映射给信令服务。保持 TCP 8443 和已有 TLS 证书路径不变。以现有凭据启动时，在 server.py 命令末尾加 `--udp`，容器增加 `49191:49191/udp` 映射。未启用时仍可用 WebRTC、TURN 和 WSS。回退前先停用新增 UDP 映射，再恢复旧的端口上限。

服务端只为已确认通话的两个终端分配临时票据，通过原有 WSS 送达。每个方向的外层数据报使用 HMAC-SHA256 校验，携带 64 位序号。服务端对新地址发随机挑战，仅在收到认证回送后才转发媒体。每端限速 375000 字节每秒，允许短时突发。转接或挂断后撤销旧路由。无端到端密钥传给服务器。传输层认证独立于 SFrame。禁止在日志中记录票据、设备令牌或完整信令。

每片携带不超过 1080 字节的密文。未完成的帧最多缓存 12 组，230 毫秒后在收到后续片段时清理。通过双向探测后才启用，自动模式使用 120 毫秒切换裕量，避免两条路径延迟接近时反复切换。备用副本只发送已经封装的媒体记录，长期额度每秒 48000 字节，突发上限 16384 字节。接收端缓存最近 192 份已验证的小包，重复数据不再次交付。延迟、网络拥塞及无线网络切换仍可能导致降档或掉线。

试验时 FORCE=udp 优先使用独立 UDP 中继，同时关闭 WebRTC 直连。FORCE=turn 只允许 TURN 与 WSS。用于测量的 udp 表示从独立中继收到的去重视频记录数，backup 表示本地额外发送的音视频记录数。平板采样从首张可解码画面开启，Mac 在传输协商后开始计时。二者不能直接相减计算单向延迟。

### 0.9.8 异地节点部署和撤销

主站继续处理 WSS 信令、TURN 及本地 UDP。每台异地节点只接收当前通话的一对临时转发票据。使用独立公网主机和仅 DNS 的主机名。保留主站和每台节点的 UDP 49191，允许节点出站访问主站的 WSS。不要在已绑定该端口的主站启动边缘容器。

1. 每台节点单独生成 32 字节随机凭据，可用 Python 的 secrets.token_urlsafe(32)。通过受保护的配置通道分发，避免写入仓库、镜像或命令行参数。
2. 主站原设备配置增加可选的顶层 edges 对象，将各节点完整域名映射到各自凭据，最多三台。保留原有设备及 TURN 配置。在没有通话时重启主站。
3. 在对应节点的 /etc/aurum/edge.json 写入 JSON 对象，control 字段为主站完整 wss URL，token 字段为此节点的凭据。文件只允许管理员与容器用户 65437 读取。在本目录执行 docker compose -f edge.compose.yaml up -d --build。节点无需保存设备登录信息或推送密钥。
4. 建立新通话时，两端并行探测已连接的节点。每条路径都要通过双向探测。选路成本由平滑 RTT、两倍抖动和探测丢失惩罚相加得到。节点间保留 55 毫秒切换裕量。连接中途新加入的节点在下一次协商生效。旧客户端可忽略新增字段。
5. 挂断或转接时主站下发清空指令。控制连接关闭时节点清空路由，静默时在 9 秒超时后清空。停用时先停边缘容器，再从主站配置移除对应项并在空闲时重启。保留原有 WebRTC 和 WSS 回退。
6. 在项目根目录用 Python 3.11 以上环境安装 services/calls/requirements.txt 后运行 python3 scripts/test_regional_udp.py，验证本地两个独立监听器、TLS 控制连接、双向转发及节点掉线。真实跨区域验收仍需不同地域服务器。

拥塞控制沿用三档分辨率。RTC 参考最近 12 次有效探测的最低延迟。遇到拥塞时编码上限乘以 0.7，最低 320 kbps。每两个良好反馈周期增加 160 kbps，最高 1600 kbps。拥塞期间备用流量降至每秒 18000 字节，突发上限 6144 字节，并为语音预留 1024 字节。
