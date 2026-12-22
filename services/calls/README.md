# AURUM IV 0.9.4 · 私有通话中继

此服务供一对已绑定的用户使用。两个客户端均主动向同一 WSS 地址建立连接。服务器转发原有 ACS1 信令和 SFrame 加密媒体。服务器可看到设备角色、时序及数据量。每套配置只服务一对用户，连接和推送令牌保存在进程内，重启后各设备需重连。未做大规模部署或独立安全审计。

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

在 Apple Developer 中为独立 App ID 启用 Push Notifications，准备覆盖设备且包含 aps-environment 的描述文件、匹配的签名身份，以及对应的 VoIP 服务证书和私钥。将以下 push 配置加入服务端 JSON 顶层，与 devices 同级。开发环境用 sandbox，生产环境改用 false。证书及密钥须为服务账号可读的 PEM 文件。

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
