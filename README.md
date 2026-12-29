**English** | [中文（简体）](./README.zh-CN.md)

# PhoneCast · Low-Latency WebRTC Screen Mirroring

[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](./LICENSE)
[![Android](https://img.shields.io/badge/Android-8.0%2B-3DDC84.svg)](https://github.com/Zephyr-Cat/PhoneCast/releases)
[![Architecture](https://img.shields.io/badge/Arch-arm64--v8a-informational.svg)](https://github.com/Zephyr-Cat/PhoneCast/releases)
[![WebRTC](https://img.shields.io/badge/Protocol-WebRTC-007ACC.svg)](#network-architecture)
[![Node.js](https://img.shields.io/badge/Node.js-22%2B-339933.svg)](./server/package.json)
[![Server](https://img.shields.io/badge/Server-Linux-FCC624.svg)](#1-linux-node-deployment--operations)
[![Latest Release](https://img.shields.io/github/v/release/Zephyr-Cat/PhoneCast)](https://github.com/Zephyr-Cat/PhoneCast/releases/latest)
[![GitHub Downloads](https://img.shields.io/github/downloads/Zephyr-Cat/PhoneCast/total)](https://github.com/Zephyr-Cat/PhoneCast/releases)

PhoneCast is a self-hosted WebRTC screen mirroring tool for sharing screens from Android devices or desktop browsers to modern web browsers with WebRTC support. Viewers open an invitation link directly in their browser—no dedicated viewer app is needed. PhoneCast is strictly for screen and audio mirroring; it does not provide remote input or device control.

---

## Features

- **Low-Latency WebRTC Screen Mirroring**: Uses WebRTC peer connections with configurable resolution, frame rate, and codec preferences.
- **Android & Desktop Browser Senders**: Share from the Android app (via `MediaProjection`, requiring no root or Accessibility permissions) or from a desktop browser supporting `getDisplayMedia`.
- **Browser-Based Viewing**: Viewers join by opening or pasting an invitation link in a modern desktop or mobile browser—no viewer app required.
- **3-Tier Adaptive Transport**: Supports direct P2P (assisted by STUN), TURN-UDP, and TURN-TLS relay.
- **TCP 443 Port Multiplexing.** In HTTPS mode, Node.js terminates TLS on TCP 443 and handles HTTPS, WSS signaling, and TURN-TLS on that port. Clients can also connect directly to `coturn` over TURN-TLS on TCP 5349 as an optional fallback.
- **Independent Transport Toggles & Runtime Switching**: Both sender and viewer persist independent toggles for P2P, TURN-UDP, and TURN-TLS. Changing toggles mid-stream renegotiates affected viewer sessions using the intersection of both sides.
- **Multi-Viewer Rooms**: Supports 1 host and up to 10 concurrent viewers per room (1-to-N sender mesh).
- **Android Internal Audio Capture**: Captures 48 kHz stereo system playback audio on Android 10+ via `AudioPlaybackCapture` without opening the physical microphone (subject to target app permissions).
- **Invitation Auth, Rotation & Session Resume**: First-message WebSocket authentication, 1-hour invitation links (`#invite=`), one-click invitation rotation that disconnects existing viewers, and a 60-second host reconnect grace window via a session-specific resume token.
- **Self-Hosted One-Click Linux Deployment**: Single-file installer (`scripts/install.sh`) sets up Node.js, Let's Encrypt Certbot, `coturn`, systemd service hardening, firewall rules, and post-install self-checks, paired with `scripts/uninstall.sh` for cleanup.

---

## Network Architecture

In the default HTTPS deployment, both sides exchange signaling through the self-hosted Linux node over WSS on TCP 443. WebRTC ICE selects the media path based on network reachability and the negotiated transport policy. In **P2P mode**, media travels directly between the sender and the viewer. Each viewer maintains an independent `RTCPeerConnection` with the sender, with no SFU or MCU.

```mermaid
flowchart TB
    Sender["Sender<br/>(Android / desktop browser)"]
    Viewer["Viewer<br/>(browser, up to 10 per room)"]

    subgraph Node["Self-Hosted Linux Node"]
        Mux["Node.js TLS multiplexing<br/>and WSS signaling"]
        Coturn["coturn client listeners"]
        Relay["coturn relay endpoint<br/>(UDP 49152–49252)"]
        Mux <-->|"Plain TURN over TCP<br/>127.0.0.1:3478"| Coturn
        Coturn ---|"Allocates"| Relay
    end

    Sender <-.->|"WSS · TCP 443"| Mux
    Viewer <-.->|"WSS · TCP 443"| Mux
    Sender <-->|"TURN-TLS · TCP 443"| Mux
    Viewer <-->|"TURN-TLS · TCP 443"| Mux
    Sender <-->|"STUN / TURN-UDP · UDP 3478<br/>TURN-TLS · TCP 5349 (optional)"| Coturn
    Viewer <-->|"STUN / TURN-UDP · UDP 3478<br/>TURN-TLS · TCP 5349 (optional)"| Coturn

    Sender <-->|"Direct P2P media"| Viewer
    Relay <-->|"Relayed media over UDP"| Peer["Remote ICE candidate<br/>(direct or relayed)"]
```

On TCP 443, after the TLS handshake, Node.js checks the beginning of the decrypted application data for a STUN header with magic cookie `0x2112A442`. It forwards TURN traffic to `coturn` over plaintext TCP at `127.0.0.1:3478`.

The sender and viewer can each obtain a TURN allocation. `coturn` allocates a UDP relay endpoint in the `49152–49252` range for exchanging media with the remote ICE candidate. That candidate may itself be a relay endpoint. Each client exchanges data with its TURN server over the client-to-server transport shown above.

---

## Android App Download & Verification

Download the `arm64-v8a.apk` package and its matching `.sha256` file from **[Releases → Latest → Assets](https://github.com/Zephyr-Cat/PhoneCast/releases/latest)**. Requires Android 8.0+ (`API 26+`) on an `arm64-v8a` device. Viewers only need to open the invitation link in a browser—no app installation is required.

Using `1.0.1` as an example, verify the checksum in your download directory before installing:

```bash
# Linux / WSL
sha256sum -c PhoneCast-1.0.1-arm64-v8a.apk.sha256
```

```powershell
# Windows PowerShell (outputs True when matched)
$apk = 'PhoneCast-1.0.1-arm64-v8a.apk'
$expected = (Get-Content -LiteralPath "$apk.sha256" -Raw).Split(' ')[0]
(Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash -eq $expected
```

---

## Quick Start: How Sharing and Viewing Work

1. **Deploy a node**: The node administrator deploys the Linux server as described below and privately shares the node URL and host key with authorized hosts.
2. **Start sharing**: In the Android app or desktop browser Share mode, the host enters the node URL (e.g. `wss://cast.example.com/ws`), room ID, and host key, then starts sharing and grants screen capture permission.
3. **Invite viewers**: The host copies the viewing invitation link and sends it to viewers. Viewers can open the full link directly or paste it on the viewer page—the node URL and room ID are filled automatically.
4. **Rotate or stop**: Rotating the invitation immediately disconnects current viewers (`close code 4004`) and invalidates the old link. Stopping the share (`close code 1000`) closes the room immediately. Invitations remain valid for joining or reconnecting for **1 hour** after creation or rotation; already-connected viewers can continue watching after expiry.

**When upgrading from an older version, update the server, web page, and Android app together.** Legacy room-ID-only connections are disabled. Current versions authenticate on the first WebSocket JSON message (within an 8-second timeout). The host key is only used to open an idle room; after an unexpected disconnect, the server keeps the room for **60 seconds** and the host reconnects using a session-specific `resume` token. Restarting the server clears all in-memory rooms.

Anyone holding the full invitation link can watch—rotate it whenever needed. The `#invite=` fragment holds the viewing credential and is stripped from the browser address bar once read; reopen the original link if you refresh the page. Use HTTPS/WSS on public networks; plaintext HTTP/WS is only suitable for isolated local testing.

---

## 3-Tier Adaptive Transport Mechanism

Both the Android app and the web UI provide **3 persistent independent toggles**. On join, the server computes the **intersection** of the sender's and each viewer's enabled toggles and generates per-session ICE servers and temporary HMAC-SHA1 TURN credentials (12-hour TTL).

| Tier | Transport | UI Label (ZH) | Behavior |
| :---: | :--- | :--- | :--- |
| **1** | P2P Direct | P2P 打洞 | Enabled when both sides allow P2P (`iceTransportPolicy: "all"` with STUN on `UDP 3478`). If either side disables P2P, both peers enforce `iceTransportPolicy: "relay"` and filter non-relay ICE candidates on both client and server. |
| **2** | TURN-UDP | 服务器 UDP | Relayed via `turn:<host>:3478?transport=udp` through `coturn`. |
| **3** | TURN-TLS (TCP fallback) | TCP 兜底 | Relayed over TLS via `turns:<host>:443?transport=tcp` (multiplexed with HTTPS/WSS) and `turns:<host>:5349?transport=tcp` (backup). In plaintext HTTP mode, falls back to `turn:<host>:3478?transport=tcp`. |

**How route selection and runtime switching work:**
- **ICE selection**: WebRTC does not strictly wait for Tier 1 to time out before trying Tier 2 or Tier 3. Instead, ICE gathers all enabled candidates concurrently and selects the best reachable candidate pair based on ICE priority and live network conditions (direct P2P candidates have higher ICE priority than relay candidates when reachable).
- **Runtime hot-switching**: Toggling a switch mid-stream sends `policy_update` to the server. If a viewer's effective intersection changes, the server tears down that viewer's existing WebRTC session and initiates a fresh offer/answer renegotiation (causing a brief reconnection pause).
- **Requirements**: Both sides must share at least one enabled transport. When P2P is disabled, the node must have TURN configured (`TURN_SECRET` / `TURN_SECRET_FILE`).
- **Multi-viewer scaling.** PhoneCast uses a **1-to-N sender mesh** (up to 10 viewers per room). Capture is shared, and each viewer has its own `RTCPeerConnection`. When connections have similar bitrates, the sender's uplink bandwidth usage typically grows roughly in proportion to the number of active viewers. Encoding and compute overhead depend on the WebRTC implementation, any encoder reuse, and each connection's encoding settings.

---

## 1. Linux Node Deployment & Operations

Use a dedicated Linux host with `systemd`, `apt`/`dnf`/`yum`, a domain pointing to the server's public IPv4, and ports `80`, `443`, and TURN ports free. The installer installs or updates Node.js (if below 22), Certbot, and `coturn`, updates active firewall rules (`ufw`/`firewalld`), creates a dedicated non-root `phonecast` user with `CAP_NET_BIND_SERVICE` and `NoNewPrivileges=true`, and writes `/etc/systemd/system/phone-cast.service` and `/etc/turnserver.conf`. Existing `/etc/turnserver.conf` and `/etc/default/coturn` files are backed up with `cp -a` to `*.before-phonecast` on first install, and the pre-install `coturn` service state is recorded in `/opt/phone-cast/coturn.state`. Upgrades restart the services—plan a maintenance window accordingly.

### 1. Required Inbound Firewall / Security Group Ports
- **TCP `80`**: Let's Encrypt HTTP-01 validation and HTTPS 301 redirect
- **TCP `443`**: HTTPS web UI + WSS signaling + **TURN-TLS multiplexing**
- **UDP `3478`**: STUN + TURN-UDP control
- **UDP `49152-49252`**: `coturn` allocated media relay port range (used by both TURN-UDP and TURN-TLS relay allocations)
- **TCP `5349`** (optional backup): native `coturn` TURNS port

For `--http` LAN testing with plaintext TURN over TCP, also allow inbound **TCP `3478`** from the test network. The installer does not open this port automatically.

### 2. One-Click Install Command

```bash
scp scripts/install.sh root@YOUR_SERVER_IP:/root/install.sh
ssh root@YOUR_SERVER_IP
sudo bash /root/install.sh cast.example.com
```

The script selects the outbound interface via `ip -4 route get 1.1.1.1`. In HTTPS mode it probes public IPv4 via ipify, AWS, and icanhazip in order, aborting before writing service or firewall configs if all probes fail. In `--http` LAN test mode, public IP probing is skipped by default and `coturn` allows RFC1918 private LAN peers (while still blocking loopback and link-local/metadata ranges) unless `--external-ip` is explicitly passed.

If the host sits behind NAT, multiple public egress IPs, or a VPN, the detected egress IP may differ from the inbound IP assigned by your cloud console. Pass `--external-ip` with the actual inbound public IPv4 for TURN traffic (skipping external probes) and `--local-ip` with the matching local interface IPv4:

```bash
sudo bash /root/install.sh cast.example.com --external-ip YOUR_PUBLIC_IPV4 --local-ip YOUR_LOCAL_IPV4
```

The installer sets `PUBLIC_DOMAIN` to your domain so HTTP redirects always target it. When running HTTPS manually without `PUBLIC_DOMAIN`, HTTP redirects only accept hostnames or IPv4 addresses explicitly listed on the TLS certificate (set `PUBLIC_DOMAIN` explicitly if using a wildcard certificate).

The script generates a random host key at `/etc/phone-cast/host.key` and preserves it across re-runs. Administrators can view it with `sudo cat /etc/phone-cast/host.key`. Share this key only with authorized hosts—viewers only need invitation links. Restart `phone-cast` after editing the key file.

Before finishing, the installer verifies `/healthz`, WebSocket host authentication, UDP relay allocation, and same-port TURN-TLS allocation (in HTTPS mode) using `turnutils_uclient` from `coturn`. Afterward, test an invitation link from an external network to confirm cloud firewall, DNS, and relay ports are reachable.

### 3. Common Operations

```bash
systemctl status phone-cast coturn
journalctl -u phone-cast -f
systemctl reload phone-cast      # Hot-reload TLS cert & TURN secret
systemctl restart phone-cast coturn
```

On certificate renewal, the Certbot deploy hook reloads `phone-cast` and restarts `coturn`, which may briefly interrupt active relayed connections.

### 4. Uninstall & Cleanup

```bash
scp scripts/uninstall.sh root@YOUR_SERVER_IP:/root/uninstall.sh
ssh root@YOUR_SERVER_IP
sudo bash /root/uninstall.sh
```

The uninstaller stops and disables `phone-cast.service`, removes `/opt/phone-cast`, deletes Certbot renewal hooks and `/etc/turnserver/certs`, and restores `/etc/turnserver.conf.before-phonecast` and `/etc/default/coturn.before-phonecast`. Based on `/opt/phone-cast/coturn.state`, if `coturn` was not enabled before PhoneCast was installed, it stops and disables `coturn`; otherwise it restores the prior config and service state. Use `--keep-host-key` to retain `/etc/phone-cast/host.key` for reinstallation, or `-y` for non-interactive mode. System packages (`nodejs`, `coturn`, `certbot`), `/etc/letsencrypt` certificates, and firewall rules are left intact so other services on the host are not disrupted.

---

## 2. Building the Android App from Source

Requires JDK 17 or 21, Android SDK Platform 35, and Build Tools 34.0.0 with `ANDROID_HOME` configured. The repository includes Gradle 8.9 Wrapper (the first build downloads Gradle and dependencies).

Run inside `android/`:

```powershell
# Windows PowerShell
.\gradlew.bat :app:assembleDebug
```

```bash
# Linux / macOS
sh ./gradlew :app:assembleDebug
```

The debug APK is output to `android/app/build/outputs/apk/debug/app-debug.apk`. Supports `arm64-v8a` devices running Android 8.0+ (`minSdk = 26`, `targetSdk = 35`). Internal audio capture requires Android 10+ (`API 29+`), `RECORD_AUDIO` and screen capture permissions, and target apps that allow `AudioPlaybackCapture` (captures `USAGE_MEDIA`, `USAGE_GAME`, and `USAGE_UNKNOWN`); without audio permission, video-only sharing still works.

For signed release builds, set `PHONECAST_KEYSTORE_PATH` (absolute path recommended), `PHONECAST_KEYSTORE_PASSWORD`, `PHONECAST_KEY_ALIAS`, and `PHONECAST_KEY_PASSWORD` in a private build environment and run `:app:assembleRelease`. Verify the signature with Android SDK's `apksigner verify --verbose` before publishing the APK and `.sha256` file to GitHub Releases.

---

## 3. Server Development & Pre-Release Checks

Requires Node.js 22 or newer (24 LTS recommended) and OpenSSL for generating ephemeral test certificates. Run inside `server/` on Linux or WSL:

```bash
npm ci
npm test
export PHONECAST_HOST_KEY="$(openssl rand -hex 24)"
printf '%s\n' "$PHONECAST_HOST_KEY"
PHONECAST_BIND=127.0.0.1 npm start
```

Open `http://127.0.0.1:8080/?mode=share` in a browser and use the printed key to start a room. Development HTTP mode defaults to direct P2P only. Production deployments should use `PHONECAST_HOST_KEY_FILE` (which takes precedence over `PHONECAST_HOST_KEY`; length must be 24–128 characters).

After modifying the server, web UI, or dependencies, run the following checks from the repository root:

```bash
node scripts/sync-installer.mjs
node scripts/sync-installer.mjs --check
bash -n scripts/install.sh
bash -n scripts/uninstall.sh
bash scripts/turn-addresses.test.sh
```

For end-to-end verification, test with two devices using P2P-only, TURN-UDP-only, and TURN-TLS-only toggles. Confirm video playback works, rotating the invitation disconnects old viewers and blocks the old link, the new link works, and stopping the share disconnects viewers.

---

## Repository Structure

```text
.
├── server/
│   ├── package.json            # Single runtime dependency: ws (Node.js >= 22)
│   ├── server.js               # TLS 443 (HTTPS/WSS + TURN-TLS mux), WebRTC signaling, HMAC TURN credentials
│   ├── rooms.test.js           # Room auth, resume, invite rotation, and close tests
│   ├── redirect.test.js        # HTTPS redirect host validation & security header tests
│   └── public/
│       └── index.html          # Web viewer and desktop screen-share UI
├── scripts/
│   ├── sync-installer.mjs      # Syncs server sources & lockfile into install.sh
│   ├── install.sh              # Self-contained Linux one-click installer (Node.js + Certbot + coturn)
│   ├── uninstall.sh            # Linux uninstaller & coturn config/state restorer
│   └── turn-addresses.test.sh  # Unit tests for TURN IP detection & coturn peer rules
├── android/                    # Android Studio project (Kotlin + Compose Material 3 + libwebrtc)
│   └── app/src/main/java/com/phonecast/app/
│       ├── webrtc/
│       │   ├── ProjectionVideoCapturer.kt   # Single-VirtualDisplay rotation-safe screen capturer (Android 14+ compliant)
│       │   ├── PlaybackAudioInjector.kt     # Android 10+ AudioPlaybackCapture (48 kHz stereo 10 ms PCM -> WebRTC)
│       │   └── WebRtcCastEngine.kt          # 1-to-N WebRTC sender engine, ICE policy enforcement & RTT/bitrate stats
│       ├── network/RelayWebSocketClient.kt  # WebRTC signaling client
│       ├── service/ScreenCastService.kt     # Foreground service, live policy updates & rotation listener
│       └── ui/PhoneCastScreen.kt            # Material 3 UI & transport toggles
├── .github/workflows/ci.yml    # Server, script, and Android debug build checks
├── README.md
└── README.zh-CN.md
```

---

## Troubleshooting & Known Limitations

- **Restricted networks / mirror timeouts**: If NodeSource, the official npm registry, or public IP probe endpoints time out, pre-install Node.js 22+ via your OS package manager or a local mirror and pass `--external-ip <PUBLIC_IPV4>` and `--local-ip <LOCAL_IPV4>` to `install.sh`. If only `npm ci` times out, pass a custom registry, e.g. `npm_config_registry=https://registry.npmmirror.com sudo -E bash /root/install.sh cast.example.com`.
- **Coexisting with Nginx / Caddy / Traefik**: The one-click installer expects dedicated ownership of `80/tcp` and `443/tcp` for ACME HTTP-01 challenges, HTTPS redirects, and 443 HTTPS/WSS/TURN-TLS demuxing. If placing `server.js` behind a reverse proxy on a separate port (e.g. `PORT=8443` or internal HTTP), forward WebSocket `Upgrade` and `Connection` headers on `/ws`, and note that: 1) port-443 TURN-TLS multiplexing is unavailable behind an HTTP proxy (clients must use UDP `3478` or `5349`); 2) rate limiting (60 connection attempts/min per IP) uses `req.socket.remoteAddress`, so proxied clients share the proxy's rate-limit bucket.
- **SELinux on RHEL / AlmaLinux / Rocky / Fedora**: If `journalctl -u coturn` reports permission errors reading `/etc/turnserver/certs/*.pem`, check audit logs or run `sudo restorecon -Rv /etc/turnserver/certs`.
- **Client capture, codec & browser limits**:
  - Android 10+ internal audio capture respects each app's `allowAudioPlaybackCapture` manifest flag; DRM-protected or restricted apps may output silence or black video.
  - The Android sender offers **H.264** and **H.265 (HEVC)**; the desktop browser sender offers **H.264, VP9, VP8, and AV1** depending on browser capabilities. If iOS / Safari or certain desktop browsers show a black screen with H.265, switch the Android sender codec to **H.264**.
  - Mobile browsers do not support `getDisplayMedia` screen capture; use the Android PhoneCast app to share from a phone, and use mobile browsers for viewing only.
- **Server admission limits.** The program allows up to 100 concurrent rooms and 512 WebSocket connections per node, with up to 10 viewers per room. These limits apply together, so a node may reach one before the others. Actual capacity depends on server resources, network bandwidth, TURN usage, and client capabilities and must be determined through load testing.

---

## License

PhoneCast is licensed under the **MIT + No Capture License (`MITNC-1.1`)**. See [`LICENSE`](./LICENSE) for the full text.

MITNC-1.1 grants permissive MIT-style terms to everyone except Excluded Parties: AI labs that train general-purpose models on publicly available third-party works and then either asymmetrically restrict lawful public research while keeping internal models unrestricted, or VIP-gate frontier models to a hand-picked few. All text-and-data-mining rights are reserved against Excluded Parties; a lab that verifiably cures the conduct for 30 consecutive days regains prospective rights. Because it excludes parties based on conduct, it is a source-available license rather than an OSI-approved open-source license.

Third-party dependencies (such as `ws`, AndroidX, OkHttp, Kotlin Coroutines, and `webrtc-sdk`) retain their respective licenses and copyright notices.
