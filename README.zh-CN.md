[English](./README.md) | **中文（简体）**

# PhoneCast · 基于 WebRTC 的低延迟跨设备投屏工具

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](https://github.com/the-shop/mitnc/blob/main/LICENSE)
[![Android](https://img.shields.io/badge/Android-8.0%2B-3DDC84.svg)](https://github.com/Zephyr-Cat/PhoneCast/releases)
[![Architecture](https://img.shields.io/badge/Arch-arm64--v8a-informational.svg)](https://github.com/Zephyr-Cat/PhoneCast/releases)
[![WebRTC](https://img.shields.io/badge/Protocol-WebRTC-007ACC.svg)](#网络架构)
[![Node.js](https://img.shields.io/badge/Node.js-22%2B-339933.svg)](./server/package.json)
[![Server](https://img.shields.io/badge/Server-Linux-FCC624.svg)](#一linux-节点部署与运维)
[![Latest Release](https://img.shields.io/github/v/release/Zephyr-Cat/PhoneCast)](https://github.com/Zephyr-Cat/PhoneCast/releases/latest)
[![GitHub Downloads](https://img.shields.io/github/downloads/Zephyr-Cat/PhoneCast/total)](https://github.com/Zephyr-Cat/PhoneCast/releases)

PhoneCast 是一款可自托管的 WebRTC 跨设备屏幕共享与投屏工具，支持从 Android 设备或桌面浏览器共享画面，观众在支持 WebRTC 的主流浏览器中打开邀请链接即可观看，无需安装专用观看端。PhoneCast 仅用于画面与声音投屏，不提供远程键鼠或设备反向控制功能。

---

## 核心功能

- **基于 WebRTC 的低延迟屏幕共享**：通过 WebRTC 建立点对点或中继媒体连接，支持按需调整分辨率、帧率与视频编码偏好。
- **Android 客户端与桌面浏览器推流**：Android 端基于 `MediaProjection` 采集画面，无需 Root 或无障碍权限；桌面端可通过支持 `getDisplayMedia` 的浏览器直接发起屏幕共享。
- **浏览器即开即看**：观众在支持 WebRTC 的主流桌面或移动浏览器中打开或粘贴邀请链接即可观看，无需安装额外客户端。
- **P2P / TURN-UDP / TURN-TLS 三档自适应传输**：支持 STUN 协助直连、UDP 中继与 TLS 中继，适配不同网络与防火墙环境。
- HTTPS 模式支持 **TCP 443 端口复用**。Node.js 在 TCP 443 端口终止 TLS 连接，同一端口承载 HTTPS、WSS 信令与 TURN-TLS。客户端也可通过备用的 TCP 5349 端口直连 `coturn` 使用 TURN-TLS。
- **传输策略独立控制与运行时热切换**：推流端与观看端各自持久化 3 个独立传输开关，协商时取双端交集；推流过程中切换开关会触发受影响观众的会话重新协商。
- **多观众房间**：单个房间支持 1 位房主、最多 10 位并发观众（发送端 1 对 N 直连/中继网格）。
- **Android 系统内部音频采集**：Android 10+ 支持通过 `AudioPlaybackCapture` 采集 48 kHz 立体声系统播放音频，不打开物理麦克风（受目标应用权限策略限制）。
- **邀请链接鉴权、凭证轮换与断线恢复**：WebSocket 首条消息鉴权、1 小时有效期的 `#invite=` 邀请链接、一键重置邀请并踢出旧观众，以及房主异常断线后 60 秒内凭专用 `resume` 令牌恢复房间。
- **自托管 Linux 一键部署与卸载**：提供单文件安装脚本 `scripts/install.sh`（自动部署 Node.js、Certbot、`coturn`、systemd 最小权限服务、防火墙及安装后自检）与清理脚本 `scripts/uninstall.sh`。

---

## 网络架构

默认的 HTTPS 部署中，推流端和观看端都通过自托管 Linux 节点的 TCP 443 端口交换 WSS 信令。WebRTC ICE 根据网络可达性与双方协商的传输策略选择媒体路径。在 **P2P 直连模式** 下，媒体数据直接在推流端与观看端之间传输。每位观众均与推流端建立独立的 `RTCPeerConnection`，无需 SFU 或 MCU。

```mermaid
flowchart TB
    Sender["推流端<br/>（Android 客户端 / 桌面浏览器）"]
    Viewer["观看端<br/>（浏览器，每房间最多 10 人）"]

    subgraph Node["自托管 Linux 节点"]
        Mux["Node.js TLS 分流<br/>与 WSS 信令"]
        Coturn["coturn 客户端监听端口"]
        Relay["coturn 中继端点<br/>（UDP 49152–49252）"]
        Mux <-->|"明文 TURN · TCP<br/>127.0.0.1:3478"| Coturn
        Coturn ---|"分配"| Relay
    end

    Sender <-.->|"WSS · TCP 443"| Mux
    Viewer <-.->|"WSS · TCP 443"| Mux
    Sender <-->|"TURN-TLS · TCP 443"| Mux
    Viewer <-->|"TURN-TLS · TCP 443"| Mux
    Sender <-->|"STUN / TURN-UDP · UDP 3478<br/>TURN-TLS · TCP 5349（可选）"| Coturn
    Viewer <-->|"STUN / TURN-UDP · UDP 3478<br/>TURN-TLS · TCP 5349（可选）"| Coturn

    Sender <-->|"P2P 直连媒体"| Viewer
    Relay <-->|"UDP 中继媒体"| Peer["对端 ICE 候选<br/>（直连或中继）"]
```

TCP 443 上的 TLS 握手完成后，Node.js 检查解密后应用数据的开头是否为带有 STUN 魔数 `0x2112A442` 的报文头，并将识别出的 TURN 流量通过明文 TCP 转发到 `127.0.0.1:3478` 的 `coturn`。

推流端和观看端都可各自申请 TURN 中继。`coturn` 在 `49152–49252` 范围内分配 UDP 中继端点，用于与对端 ICE 候选交换媒体数据。对端候选也可以是另一个中继端点。各客户端与 TURN 服务器之间的数据仍通过图中所示的客户端连接传输。

---

## Android 下载与校验

从本仓库的 **[Releases → 最新版本 → Assets](https://github.com/Zephyr-Cat/PhoneCast/releases/latest)** 下载以 `arm64-v8a.apk` 结尾的安装包和同名 `.sha256` 文件。手机需运行 Android 8.0+（`API 26+`）并支持 `arm64-v8a`。仅观看时直接在浏览器打开邀请链接即可，无需安装客户端。

以 `1.0.1` 为例，在下载目录中运行以下命令校验安装包，校验通过后在手机上安装：

```bash
# Linux / WSL
sha256sum -c PhoneCast-1.0.1-arm64-v8a.apk.sha256
```

```powershell
# Windows PowerShell，输出 True 表示匹配
$apk = 'PhoneCast-1.0.1-arm64-v8a.apk'
$expected = (Get-Content -LiteralPath "$apk.sha256" -Raw).Split(' ')[0]
(Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash -eq $expected
```

---

## 快速开始：如何共享和观看

1. **部署节点**：节点管理员按下文部署 Linux 节点，私下把节点地址和开房密钥提供给允许开房的房主。
2. **开始共享**：房主在 Android 客户端或桌面浏览器的共享模式中填写节点地址（例如 `wss://cast.example.com/ws`）、房间号和开房密钥，点击开始共享并授权录屏。
3. **分享邀请**：房主复制观看邀请链接发给观众。观众可直接打开完整链接，或在观看页粘贴链接，节点地址与房间号会自动填入。
4. **重置与关闭**：房主重置邀请时，当前观众会立即断开（`close code 4004`），旧链接失效；停止共享（`close code 1000`）后房间立即关闭。邀请在创建或重置后 **1 小时内** 可用于加入或重连，已连接的观众在邀请过期后仍可继续观看。

**从旧版升级时，请同步更新服务端、网页和 Android 客户端。** 旧版仅凭房间号的连接方式已停用。当前版本使用 WebSocket 首条 JSON 消息鉴权（8 秒超时）。开房密钥仅用于创建空闲房间；房主异常断线后，服务端保留房间 **60 秒**，客户端使用本次共享生成的专用 `resume` 凭证恢复。重启服务会清空内存中的所有房间。

持有完整邀请链接的人都能观看，请按需重置。链接的 `#invite=` 片段包含观看凭证，页面读取后会从地址栏移除；刷新页面后请重新打开原链接。公网环境请使用 HTTPS/WSS，明文 HTTP/WS 仅适合隔离的本地测试环境。

---

## 三档自适应传输机制

Android 客户端与网页端各自提供 **3 个持久化独立开关**。观众进房时，服务端自动计算双端开关的**交集**，并为本次会话下发 ICE 配置与动态 HMAC-SHA1 临时 TURN 凭证（有效期 12 小时）。

| 档位 | 传输通道 | 界面开关名 | 实际行为 |
| :---: | :--- | :--- | :--- |
| **1** | P2P 直连 | P2P 打洞 | 双端均开启时使用 `iceTransportPolicy: "all"` 并配合 `UDP 3478` STUN 尝试直连；任一端关闭后，双端均强制 `iceTransportPolicy: "relay"`，并在客户端与服务端同时过滤非 `relay` 候选。 |
| **2** | TURN-UDP | 服务器 UDP | 通过 `coturn` 的 `turn:<host>:3478?transport=udp` 中转。 |
| **3** | TURN-TLS（TCP 兜底） | TCP 兜底 | HTTPS 模式下通过 `turns:<host>:443?transport=tcp`（与 HTTPS/WSS 共用 443）及备用 `turns:<host>:5349?transport=tcp` 中转；明文 HTTP 模式下回退至 `turn:<host>:3478?transport=tcp`。 |

**链路选择与热切换说明：**
- **ICE 并发探测选路**：WebRTC 并非严格等待第 1 档超时后再尝试第 2、3 档，而是并发收集所有已开启通道的候选，由 ICE 按候选优先级与实时网络可达性自动择优（直连可用时，P2P 候选优先级通常高于中继候选）。
- **运行时热切换**：推流过程中切换开关会向服务端发送 `policy_update`；若某位观众对应的有效策略交集发生变化，服务端会关闭其原有 WebRTC 会话并触发新一轮 Offer/Answer 协商（画面会出现短暂重连）。
- **前提条件**：双端至少需要共同开启一项传输通道；禁用 P2P 时，节点必须已配置 TURN（`TURN_SECRET` / `TURN_SECRET_FILE`）。
- 多观众场景采用**发送端 1 对 N 网格连接**（每房间最多 10 人）。各连接共用画面与音频采集，每位观众拥有独立的 `RTCPeerConnection`。各连接码率相近时，发送端上行带宽用量通常随并发观众数近似线性增长。编码与计算开销取决于 WebRTC 实现、编码器复用情况及各连接的编码参数。

---

## 一、Linux 节点部署与运维

推荐使用独立的 Linux 主机，准备 `systemd`、`apt`/`dnf`/`yum`、可解析到本机公网 IPv4 的域名，并确保 `80`、`443` 及 TURN 端口空闲。安装脚本会按需安装或更新 Node.js（低于 22 时）、Certbot 和 `coturn`，调整活动防火墙（`ufw`/`firewalld`），创建非 root 系统用户 `phonecast`（仅授予 `CAP_NET_BIND_SERVICE` 并启用 `NoNewPrivileges=true`），写入 `/etc/systemd/system/phone-cast.service` 与 `/etc/turnserver.conf`。首次安装前会使用 `cp -a` 备份原有的 `/etc/turnserver.conf` 与 `/etc/default/coturn`（后缀 `.before-phonecast`），并将安装前的 `coturn` 服务状态记录至 `/opt/phone-cast/coturn.state`。升级时会重启服务，请安排维护时间。

### 1. 部署前安全组放行端口（入站 Ingress）
- **TCP `80`**：Let's Encrypt HTTP-01 自动验证与 HTTPS 301 跳转
- **TCP `443`**：HTTPS 网页 + WSS 信令 + **TURN-TLS 复用**
- **UDP `3478`**：STUN + TURN-UDP 控制口
- **UDP `49152-49252`**：`coturn` 中继分配媒体端口段（TURN-UDP 与 TURN-TLS 分配的中继端点均使用该端口段）
- **TCP `5349`**（可选备用）：`coturn` 原生 TURNS 端口

使用 `--http` 进行局域网测试且需要明文 TURN over TCP 时，还需允许测试网络入站访问 **TCP `3478`**。安装脚本不会自动放行这个端口。

### 2. 一键部署命令

```bash
scp scripts/install.sh root@你的服务器IP:/root/install.sh
ssh root@你的服务器IP
sudo bash /root/install.sh cast.example.com
```

脚本根据 `ip -4 route get 1.1.1.1` 返回的源地址选择网卡。HTTPS 模式下依次通过 ipify、AWS 和 icanhazip 探测公网 IPv4，所有探测都失败时会在写入服务和防火墙配置前停止。`--http` 局域网测试模式默认跳过公网 IP 探测，并在 `coturn` 中放行 RFC1918 私网段（仍拦截回环与链路本地/元数据网段），除非显式传入 `--external-ip`。

如果主机使用 NAT、多个公网出口或 VPN，自动探测到的出口地址可能与云控制台分配的入站地址不同。此时用 `--external-ip` 指定实际接收 TURN 流量的公网 IPv4（跳过公网探测），用 `--local-ip` 指定对应的本机网卡 IPv4：

```bash
sudo bash /root/install.sh cast.example.com --external-ip 你的公网IPv4 --local-ip 你的网卡IPv4
```

安装脚本将域名写入 `PUBLIC_DOMAIN`，HTTP 跳转固定使用该域名。自行配置 HTTPS 服务且省略此变量时，HTTP 跳转仅接受 TLS 证书明确列出的主机名或 IPv4 地址。使用泛域名证书时请设置具体的 `PUBLIC_DOMAIN`。

脚本在 `/etc/phone-cast/host.key` 生成随机开房密钥，重复部署会保留已有密钥。管理员在服务器上执行 `sudo cat /etc/phone-cast/host.key` 查看。请仅将密钥提供给允许开房的人，观众只需邀请链接。更换该文件后重启 `phone-cast` 生效。

安装结束前会检查本机 `/healthz` 接口、WebSocket 开房鉴权、UDP 中继分配，以及 HTTPS 模式下的同端口 TURN-TLS 分配。检查需要 `coturn` 提供的 `turnutils_uclient`。部署后应从外网实际打开邀请链接，确认云防火墙、域名和中继端口可达。

### 3. 常用运维命令

```bash
systemctl status phone-cast coturn
journalctl -u phone-cast -f
systemctl reload phone-cast      # 重新加载节点证书与 TURN 密钥
systemctl restart phone-cast coturn
```

证书续签时，Certbot deploy hook 会重新加载节点证书并重启 `coturn`，已有中继连接可能短暂中断。

### 4. 卸载与清理

```bash
scp scripts/uninstall.sh root@你的服务器IP:/root/uninstall.sh
ssh root@你的服务器IP
sudo bash /root/uninstall.sh
```

脚本会停止并禁用 `phone-cast` systemd 服务、清理 `/opt/phone-cast`、移除 Certbot 续签钩子与 `/etc/turnserver/certs`，并恢复 `/etc/turnserver.conf.before-phonecast` 与 `/etc/default/coturn.before-phonecast` 备份。根据 `/opt/phone-cast/coturn.state` 记录：若安装 PhoneCast 前本机并未启用 `coturn`，卸载后会自动停止并禁用 `coturn`；若原本已运行 `coturn`，则会恢复原配置并按原状态重启。如需重装复用原有开房密钥或非交互执行，可加 `--keep-host-key` 和 `-y`；系统软件包（`nodejs`/`coturn`/`certbot`）、`/etc/letsencrypt` 证书及防火墙端口规则默认保留，避免影响同机其他服务。

---

## 二、Android 源码编译

准备 JDK 17 或 21、Android SDK Platform 35 和 Build Tools 34.0.0。设置 `ANDROID_HOME` 指向 SDK。项目附带 Gradle 8.9 Wrapper，首次构建需要下载 Gradle 和依赖。

在 `android/` 下执行以下命令：

```powershell
# Windows PowerShell
.\gradlew.bat :app:assembleDebug
```

```bash
# Linux / macOS
sh ./gradlew :app:assembleDebug
```

调试包位于 `android/app/build/outputs/apk/debug/app-debug.apk`。支持 Android 8.0+（`minSdk = 26`，`targetSdk = 35`）的 `arm64-v8a` 设备。系统内录需要 Android 10+（`API 29+`）、`RECORD_AUDIO` 与录屏授权，且播放应用需允许 `AudioPlaybackCapture`（采集 `USAGE_MEDIA`、`USAGE_GAME`、`USAGE_UNKNOWN` 音频）；无内录权限时可仅共享画面。

发布者在私有构建环境配置 `PHONECAST_KEYSTORE_PATH`（建议绝对路径）、`PHONECAST_KEYSTORE_PASSWORD`、`PHONECAST_KEY_ALIAS` 和 `PHONECAST_KEY_PASSWORD`，使用 `:app:assembleRelease` 构建签名 APK。发布前通过 Android SDK 的 `apksigner verify --verbose` 检查签名，将 APK 和 SHA-256 校验值放入 GitHub Releases。签名文件由发布者自行保管。

---

## 三、服务端开发与发布检查

使用 Node.js 22 或以上版本（推荐 24 LTS），准备 OpenSSL 以生成一次性的测试证书。在 Linux 或 WSL 的 `server/` 目录运行以下命令：

```bash
npm ci
npm test
export PHONECAST_HOST_KEY="$(openssl rand -hex 24)"
printf '%s\n' "$PHONECAST_HOST_KEY"
PHONECAST_BIND=127.0.0.1 npm start
```

用浏览器访问 `http://127.0.0.1:8080/?mode=share`。使用终端刚输出的密钥开房。开发模式默认仅支持直连。正式部署使用 `PHONECAST_HOST_KEY_FILE` 指向密钥文件，文件优先于环境变量，密钥长度需为 24 至 128 个字符。

修改服务端、网页或依赖后，在项目根目录执行以下命令。安装脚本内嵌的文件由同步工具生成，部署时用锁文件执行 `npm ci`：

```bash
node scripts/sync-installer.mjs
node scripts/sync-installer.mjs --check
bash -n scripts/install.sh
bash -n scripts/uninstall.sh
bash scripts/turn-addresses.test.sh
```

联调时用两台设备分别尝试仅开启 P2P、仅开启服务器 UDP、仅开启 TURN-TLS（TCP 兜底）。检查观看端有画面，重置邀请后旧链接不能再加入，新链接可以观看，停止共享后观众断开。

---

## 项目目录结构

```text
.
├── server/
│   ├── package.json            # 仅依赖 ws（Node.js >= 22）
│   ├── server.js               # TLS 443（HTTPS/WSS + TURN-TLS 分流）、WebRTC 信令与 HMAC 动态 TURN 凭证
│   ├── rooms.test.js           # 房间鉴权、断线恢复、邀请轮换与关闭测试
│   ├── redirect.test.js        # HTTPS 跳转主机校验与安全响应头测试
│   └── public/
│       └── index.html          # 浏览器观看与桌面共享界面
├── scripts/
│   ├── sync-installer.mjs      # 将源码与依赖锁文件同步到安装脚本
│   ├── install.sh              # 单文件自包含 Linux 一键部署脚本（Node.js + Certbot + coturn）
│   ├── uninstall.sh            # Linux 卸载与 coturn 配置/状态恢复脚本
│   └── turn-addresses.test.sh  # TURN 地址探测与 coturn 规则单元测试
├── android/                    # Android Studio 工程（Kotlin + Compose Material 3 + libwebrtc）
│   └── app/src/main/java/com/phonecast/app/
│       ├── webrtc/
│       │   ├── ProjectionVideoCapturer.kt   # 单 VirtualDisplay 动态横竖屏采集（兼容 Android 14+ 限制）
│       │   ├── PlaybackAudioInjector.kt     # Android 10+ AudioPlaybackCapture（48 kHz 立体声 10 ms PCM 注入）
│       │   └── WebRtcCastEngine.kt          # 1 对 N WebRTC 引擎、ICE 策略控制与 RTT/码率统计
│       ├── network/RelayWebSocketClient.kt  # WebRTC 信令客户端
│       ├── service/ScreenCastService.kt     # 前台服务、策略热切换与屏幕旋转监听
│       └── ui/PhoneCastScreen.kt            # Material 3 界面与三档传输开关
├── .github/workflows/ci.yml    # 服务端、脚本与 Android Debug 构建检查
├── README.md
└── README.zh-CN.md
```

---

## 常见问题与已知限制

- **受限网络 / 国内云主机部署超时**：如果访问 NodeSource、npm 官方源或公网 IP 探测接口超时，可先通过系统包管理器或国内镜像预装 Node.js 22+，并在运行 `install.sh` 时显式传入 `--external-ip <公网IPv4>` 与 `--local-ip <本机网卡IPv4>` 跳过公网探测。若仅 npm 依赖下载超时，可通过环境变量指定镜像源执行安装：`npm_config_registry=https://registry.npmmirror.com sudo -E bash /root/install.sh cast.example.com`。
- **与 Nginx / Caddy / Traefik 共存**：一键脚本默认独占 `80/tcp` 与 `443/tcp`，用于 Let's Encrypt HTTP-01 验证、HTTP 跳转及 443 端口的 HTTPS/WSS/TURN-TLS 字节分流。若自行将 `server.js` 放在反向代理后方，请将节点服务端口改到独立端口（如 `PORT=8443` 或 HTTP 模式内网端口），在反代配置中为 `/ws` 透传 WebSocket 所需的 `Upgrade` 与 `Connection` 请求头，并注意：1) 443 端口复用 TURN-TLS 将不可用，客户端需依赖 UDP `3478` 或备用 `5349`；2) 服务端限流（每 IP 每分钟 60 次连接）基于直连 socket 地址（`req.socket.remoteAddress`），反代转发时所有访客会被归入代理本机 IP 的同一限流桶。
- **RHEL / AlmaLinux / Rocky / Fedora 的 SELinux**：若 `journalctl -u coturn` 提示无权读取 `/etc/turnserver/certs/*.pem`，请检查审计日志或执行 `sudo restorecon -Rv /etc/turnserver/certs` 修复安全上下文。
- **端侧采集、编码与浏览器限制**：
  - Android 10+ 系统内录受目标应用清单 `allowAudioPlaybackCapture` 策略限制，部分 DRM 音视频或受保护应用会强制静音或黑屏。
  - Android 推流端支持 **H.264** 与 **H.265 (HEVC)**；桌面浏览器推流端按浏览器能力支持 **H.264、VP9、VP8、AV1**。若 iOS / Safari 或部分桌面浏览器对 H.265 硬件解码支持不佳导致黑屏，请在 Android 推流端将编码切换为 **H.264 通用**。
  - 手机端浏览器不支持 `getDisplayMedia` 屏幕共享，请使用 Android PhoneCast 客户端发起推流，手机浏览器仅用于观看。
- **服务端接入上限**为单节点最多 100 个并发房间、512 条 WebSocket 连接，每房间最多 10 位观众。这些程序设定的上限共同生效，节点可能先达到其中一项。实际承载能力取决于服务器资源、网络带宽、TURN 使用情况和客户端能力，需通过压测确定。

---

## 开源许可证

本项目基于 **Mozilla Public License 2.0（MPL-2.0）** 开源，完整条款见 [`LICENSE`](./LICENSE)。

MPL-2.0 采用文件级著佐权（Copyleft）。可将 PhoneCast 集成到开源或闭源产品中，其他独立且不受 MPL 约束的文件可以保持闭源。分发受 MPL 约束的源代码时，须按 MPL-2.0 分发这些源码及受其约束的修改。分发包含受 MPL 约束的软件的可执行版本时，也须按 MPL-2.0 提供对应的受约束源码及修改，并告知接收者如何获取。具体义务以许可证完整条款为准。

项目使用的第三方依赖（如 `ws`、AndroidX、OkHttp、Kotlin Coroutines、`webrtc-sdk` 等）保留各自的许可证与版权声明。
