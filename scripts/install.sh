#!/usr/bin/env bash
set -euo pipefail

# PhoneCast Linux installer (Node.js, Certbot, coturn, systemd).
# Run with --help for usage.

INSTALL_DIR="/opt/phone-cast"
SERVICE_NAME="phone-cast"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
DEPLOY_HOOK="/etc/letsencrypt/renewal-hooks/deploy/${SERVICE_NAME}-reload.sh"
APP_USER="phonecast"
HOST_KEY_FILE="/etc/phone-cast/host.key"

MODE="https"
DOMAIN=""
PORT=""
EMAIL=""
LOCAL_IP=""
EXTERNAL_IP=""

print_usage() {
  cat <<'USAGE_EOF'
PhoneCast Linux 一键部署脚本（默认启用 Let's Encrypt HTTPS/WSS）

用法:
  1) HTTPS 域名模式（推荐，自动申请并续签 Let's Encrypt 可信证书）:
     sudo bash install.sh <域名> [HTTPS端口，默认443] [邮箱，可选]
     示例:
       sudo bash install.sh cast.example.com
       sudo bash install.sh cast.example.com 8443 admin@example.com
       sudo bash install.sh --domain cast.example.com --port 443 --email admin@example.com

  2) 纯 HTTP 局域网测试模式（无域名）:
     sudo bash install.sh --http [HTTP端口，默认8080]
     示例:
       sudo bash install.sh --http 8080
       sudo bash install.sh 8080

  两种模式均支持 --external-ip <公网IPv4> 和 --local-ip <本机网卡IPv4>。
  多出口或 NAT 主机请填实际入站映射地址。指定公网地址后跳过联网探测。

前置条件（HTTPS 模式）:
  - 域名 A 记录已解析到当前服务器公网 IPv4
  - 服务器安全组与防火墙放行 80/tcp（用于 Let's Encrypt 校验与自动跳转）及 HTTPS 端口（默认 443/tcp）
USAGE_EOF
}

log_info() {
  printf '\033[1;34m[PhoneCast]\033[0m %s\n' "$1"
}

log_ok() {
  printf '\033[1;32m[PhoneCast]\033[0m %s\n' "$1"
}

log_warn() {
  printf '\033[1;33m[PhoneCast]\033[0m %s\n' "$1"
}

log_err() {
  printf '\033[1;31m[PhoneCast Error]\033[0m %s\n' "$1" >&2
}

is_unicast_ipv4() {
  local address="$1" octet
  local -a parts
  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a parts <<< "$address"
  for octet in "${parts[@]}"; do
    [[ "$octet" == 0 || "$octet" != 0* ]] || return 1
    (( octet <= 255 )) || return 1
  done
  (( parts[0] > 0 && parts[0] < 224 && parts[0] != 127 )) && [[ "$address" != 169.254.* ]]
}

is_public_ipv4() {
  is_unicast_ipv4 "$1" || return 1
  local a b c d
  IFS=. read -r a b c d <<< "$1"
  case "$1" in
    10.*|192.168.*|192.0.2.*|198.51.100.*|203.0.113.*) return 1 ;;
  esac
  (( !(a == 100 && b >= 64 && b <= 127) &&
     !(a == 172 && b >= 16 && b <= 31) &&
     !(a == 198 && (b == 18 || b == 19)) &&
     !(a == 192 && b == 0 && c == 0) ))
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    print_usage
    exit 1
  fi

  local positional=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)
        print_usage
        exit 0
        ;;
      --http)
        MODE="http"
        shift
        ;;
      --external-ip)
        is_public_ipv4 "${2:-}" || { log_err "--external-ip 需要可用的公网 IPv4 地址"; exit 1; }
        EXTERNAL_IP="$2"
        shift 2
        ;;
      --local-ip)
        is_unicast_ipv4 "${2:-}" || { log_err "--local-ip 需要本机网卡的 IPv4 地址"; exit 1; }
        LOCAL_IP="$2"
        shift 2
        ;;
      --domain|-d)
        [[ $# -ge 2 ]] || { log_err "--domain 需要传入域名参数"; exit 1; }
        DOMAIN="$2"
        MODE="https"
        shift 2
        ;;
      --port|-p)
        [[ $# -ge 2 ]] || { log_err "--port 需要传入端口号"; exit 1; }
        PORT="$2"
        shift 2
        ;;
      --email|-e)
        [[ $# -ge 2 ]] || { log_err "--email 需要传入邮箱地址"; exit 1; }
        EMAIL="$2"
        shift 2
        ;;
      -*)
        log_err "未知参数: $1"
        print_usage
        exit 1
        ;;
      *)
        positional+=("$1")
        shift
        ;;
    esac
  done

  if [[ "${MODE}" == "http" ]]; then
    if [[ -z "${PORT}" && ${#positional[@]} -ge 1 ]]; then
      PORT="${positional[0]}"
    fi
    PORT="${PORT:-8080}"
  else
    if [[ -z "${DOMAIN}" && ${#positional[@]} -ge 1 ]]; then
      if [[ "${positional[0]}" =~ ^[0-9]+$ ]]; then
        MODE="http"
        PORT="${positional[0]}"
      else
        DOMAIN="${positional[0]}"
        if [[ -z "${PORT}" && ${#positional[@]} -ge 2 ]]; then
          PORT="${positional[1]}"
        fi
        if [[ -z "${EMAIL}" && ${#positional[@]} -ge 3 ]]; then
          EMAIL="${positional[2]}"
        fi
      fi
    fi

    if [[ "${MODE}" == "https" ]]; then
      PORT="${PORT:-443}"
    else
      PORT="${PORT:-8080}"
    fi
  fi

  if ! [[ "${PORT}" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
    log_err "无效端口号: ${PORT}（有效范围 1-65535）"
    exit 1
  fi

  if [[ "${MODE}" == "https" ]]; then
    DOMAIN="${DOMAIN#https://}"
    DOMAIN="${DOMAIN#http://}"
    DOMAIN="${DOMAIN%%/*}"
    DOMAIN="${DOMAIN%%:*}"
    if [[ -z "${DOMAIN}" ]] || ! [[ "${DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
      log_err "无效域名: '${DOMAIN}'。HTTPS 模式需要合法域名（例如 cast.example.com）。"
      exit 1
    fi
  fi
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_err "请使用 root 权限运行本脚本，例如: sudo bash $0 $*"
    exit 1
  fi
}

detect_distro() {
  OS_ID="unknown"
  OS_LIKE=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
  fi

  if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
  else
    log_err "未识别到支持的包管理器（apt-get / dnf / yum）。当前系统: ${OS_ID}"
    exit 1
  fi

  log_info "检测到系统: ${OS_ID} (pkg=${PKG_MGR})"
}

node_version_ok() {
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    return 1
  fi
  local major
  major="$(node -v 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/' || echo 0)"
  [[ "${major}" =~ ^[0-9]+$ ]] && (( major >= 22 ))
}

install_nodejs() {
  if node_version_ok; then
    log_ok "已安装满足要求的 Node.js $(node -v) / npm $(npm -v)"
    return 0
  fi

  log_info "正在安装 Node.js 24 LTS 与 npm..."
  case "${PKG_MGR}" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y curl ca-certificates gnupg
      if curl -fsSL https://deb.nodesource.com/setup_24.x | bash -; then
        apt-get install -y nodejs
      else
        log_warn "NodeSource 源不可达，回退使用系统默认 nodejs 与 npm 仓库..."
        apt-get install -y nodejs npm
      fi
      ;;
    dnf)
      dnf install -y curl ca-certificates
      if dnf module list nodejs 2>/dev/null | grep -E '^nodejs\s+24' >/dev/null; then
        dnf module reset -y nodejs || true
        dnf module enable -y nodejs:24
        dnf install -y nodejs npm
      elif curl -fsSL https://rpm.nodesource.com/setup_24.x | bash -; then
        dnf install -y nodejs
      else
        log_warn "回退使用系统默认 nodejs 与 npm 仓库..."
        dnf install -y nodejs npm
      fi
      ;;
    yum)
      yum install -y curl ca-certificates
      if curl -fsSL https://rpm.nodesource.com/setup_24.x | bash -; then
        yum install -y nodejs
      else
        yum install -y nodejs npm
      fi
      ;;
  esac

  if ! node_version_ok; then
    log_err "需要 Node.js 22 或以上版本及 npm。请检查软件源。"
    exit 1
  fi
  log_ok "Node.js $(node -v) / npm $(npm -v) 就绪"
}

install_certbot() {
  if command -v certbot >/dev/null 2>&1; then
    log_ok "已安装 certbot: $(certbot --version 2>&1 | head -n1)"
    return 0
  fi

  log_info "正在安装 Certbot（Let's Encrypt 客户端）..."
  case "${PKG_MGR}" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y certbot
      ;;
    dnf)
      if [[ "${OS_ID}" != "fedora" ]]; then
        dnf install -y epel-release || true
      fi
      dnf install -y certbot
      ;;
    yum)
      yum install -y epel-release || true
      yum install -y certbot
      ;;
  esac

  if ! command -v certbot >/dev/null 2>&1; then
    log_err "Certbot 安装失败，请手动安装 certbot 后重试。"
    exit 1
  fi
  log_ok "Certbot 安装完成: $(certbot --version 2>&1 | head -n1)"
}

configure_firewall() {
  local specs=("$@")
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    log_info "检测到运行中的 firewalld，正在放行端口: ${specs[*]}"
    for spec in "${specs[@]}"; do
      [[ "${spec}" == */* ]] || spec="${spec}/tcp"
      firewall-cmd --permanent --add-port="${spec}" >/dev/null
    done
    firewall-cmd --reload >/dev/null
    log_ok "firewalld 已放行端口: ${specs[*]}"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    log_info "检测到运行中的 ufw，正在放行端口: ${specs[*]}"
    for spec in "${specs[@]}"; do
      [[ "${spec}" == */* ]] || spec="${spec}/tcp"
      local ufw_spec="${spec//-/:}"
      ufw allow "${ufw_spec}" comment "PhoneCast" >/dev/null
    done
    log_ok "ufw 已放行端口: ${specs[*]}"
  else
    log_warn "未检测到活动中的 firewalld 或 ufw。如使用云服务器，请在安全组中放行入站端口: ${specs[*]}"
  fi
}

detect_turn_addresses() {
  if [[ -z "$LOCAL_IP" ]]; then
    LOCAL_IP="$(ip -4 route get 1.1.1.1 | awk '
      { for (i = 1; i < NF; i++) if ($i == "src") { print $(i+1); exit } }
    ')" || LOCAL_IP=""
  fi
  if ! is_unicast_ipv4 "$LOCAL_IP" || ! ip -4 -o addr show | awk -v addr="$LOCAL_IP" '
    { split($4, fields, "/"); if (fields[1] == addr) found=1 }
    END { exit !found }'; then
    log_err "无法确定本机出网地址，请检查 IPv4 路由或用 --local-ip 指定已绑定的网卡地址"
    return 1
  fi

  if [[ "$MODE" == "https" && -z "$EXTERNAL_IP" ]]; then
    local endpoint candidate
    for endpoint in https://api.ipify.org https://checkip.amazonaws.com https://ipv4.icanhazip.com; do
      if candidate="$(curl -4fsS --noproxy '*' --connect-timeout 3 --max-time 5 --max-filesize 64 "$endpoint" 2>/dev/null)"; then
        candidate="${candidate%$'\r'}"
        if is_public_ipv4 "$candidate"; then
          EXTERNAL_IP="$candidate"
          break
        fi
      fi
    done
  fi

  if [[ -z "$EXTERNAL_IP" ]]; then
    if [[ "$MODE" == "https" ]]; then
      log_err "无法确认 TURN 公网 IPv4，已停止部署。请用 --external-ip 指定实际入站映射地址。"
      return 1
    fi
    log_info "HTTP 局域网模式未指定 --external-ip，已跳过公网探测并仅按局域网模式配置 TURN"
  fi
  log_info "TURN 本机 IPv4: $LOCAL_IP，公网 IPv4: ${EXTERNAL_IP:-未配置}"
}

render_coturn_peer_rules() {
  cat <<'EOF'
denied-peer-ip=0.0.0.0-0.255.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=::1
denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
EOF
  if [[ "${MODE}" == "http" && -z "${EXTERNAL_IP}" ]]; then
    echo "denied-peer-ip=100.64.0.0-100.127.255.255"
    if [[ -n "${LOCAL_IP}" ]]; then
      echo "allowed-peer-ip=${LOCAL_IP}"
    fi
  else
    cat <<'EOF'
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=100.64.0.0-100.127.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
EOF
    if [[ -n "${EXTERNAL_IP}" ]]; then
      echo "allowed-peer-ip=${EXTERNAL_IP}"
    fi
  fi
}

setup_coturn() {
  local coturn_state_file="${INSTALL_DIR}/coturn.state"
  if [[ ! -f "${coturn_state_file}" ]]; then
    mkdir -p "${INSTALL_DIR}"
    local was_installed=0 was_enabled=0 was_active=0
    command -v turnserver >/dev/null 2>&1 && was_installed=1
    systemctl is-enabled --quiet coturn 2>/dev/null && was_enabled=1
    systemctl is-active --quiet coturn 2>/dev/null && was_active=1
    cat <<STATE_EOF > "${coturn_state_file}"
COTURN_WAS_INSTALLED=${was_installed}
COTURN_WAS_ENABLED=${was_enabled}
COTURN_WAS_ACTIVE=${was_active}
STATE_EOF
    chmod 600 "${coturn_state_file}"
  fi

  log_info "正在安装并配置 coturn (STUN + TURN-UDP 3478 + TURN-TLS 5349/443复用)..."
  case "${PKG_MGR}" in
    apt)
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq coturn openssl
      ;;
    dnf)
      dnf install -y -q coturn openssl || true
      ;;
    yum)
      yum install -y -q coturn openssl || true
      ;;
  esac

  if ! command -v turnserver >/dev/null 2>&1; then
    log_err "未能安装 coturn，请检查软件源"
    exit 1
  fi

  if [[ -f /etc/default/coturn ]]; then
    if [[ ! -e /etc/default/coturn.before-phonecast ]]; then
      cp -a /etc/default/coturn /etc/default/coturn.before-phonecast
    fi
    sed -i 's/^#\?TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
  fi

  local secret_file="${INSTALL_DIR}/turn.secret"
  if [[ ! -s "${secret_file}" ]]; then
    (umask 077 && openssl rand -hex 32 > "${secret_file}")
  fi
  chown root:"${APP_USER}" "${secret_file}"
  chmod 640 "${secret_file}"
  install -d -m 750 -o root -g "${APP_USER}" /etc/phone-cast
  if [[ ! -s "${HOST_KEY_FILE}" ]]; then
    (umask 077 && openssl rand -hex 24 > "${HOST_KEY_FILE}")
  fi
  chown root:"${APP_USER}" "${HOST_KEY_FILE}"
  chmod 640 "${HOST_KEY_FILE}"
  local turn_secret
  turn_secret="$(tr -d ' \r\n' < "${secret_file}")"

  local ext_line=""
  if [[ -n "$EXTERNAL_IP" ]]; then
    ext_line="external-ip=$EXTERNAL_IP"
    if [[ "$EXTERNAL_IP" != "$LOCAL_IP" ]]; then
      ext_line+="/$LOCAL_IP"
    fi
  fi

  local turn_user="turnserver"
  id -u "${turn_user}" >/dev/null 2>&1 || turn_user="coturn"
  id -u "${turn_user}" >/dev/null 2>&1 || turn_user="root"

  local tls_block=""
  if [[ "${MODE}" == "https" && -r "${INSTALL_DIR}/certs/fullchain.pem" ]]; then
    mkdir -p /etc/turnserver/certs
    install -m 644 -o "${turn_user}" -g "${turn_user}" "${INSTALL_DIR}/certs/fullchain.pem" /etc/turnserver/certs/fullchain.pem
    install -m 600 -o "${turn_user}" -g "${turn_user}" "${INSTALL_DIR}/certs/privkey.pem" /etc/turnserver/certs/privkey.pem
    tls_block="tls-listening-port=5349
cert=/etc/turnserver/certs/fullchain.pem
pkey=/etc/turnserver/certs/privkey.pem
no-tlsv1
no-tlsv1_1"
  fi

  local peer_rules
  peer_rules="$(render_coturn_peer_rules)"

  if [[ -f /etc/turnserver.conf && ! -e /etc/turnserver.conf.before-phonecast ]]; then
    cp -a /etc/turnserver.conf /etc/turnserver.conf.before-phonecast
  fi
  local turn_config
  turn_config="$(mktemp /etc/turnserver.conf.XXXXXX)"
  cat <<COTURN_CONF_EOF > "${turn_config}"
listening-port=3478
listening-ip=${LOCAL_IP}
listening-ip=127.0.0.1
relay-ip=${LOCAL_IP}
${ext_line}
min-port=49152
max-port=49252
realm=${DOMAIN:-phonecast.local}
server-name=${DOMAIN:-phonecast.local}
fingerprint
use-auth-secret
static-auth-secret=${turn_secret}
stale-nonce=600
${tls_block}
total-quota=120
user-quota=40
no-cli
no-multicast-peers
no-loopback-peers
${peer_rules}
simple-log
log-file=stdout
COTURN_CONF_EOF
  chown root:"${turn_user}" "${turn_config}"
  chmod 640 "${turn_config}"
  mv -f "${turn_config}" /etc/turnserver.conf
  systemctl enable coturn
  if ! systemctl restart coturn || ! systemctl is-active --quiet coturn; then
    log_err "coturn 启动失败，请检查 journalctl -u coturn"
    exit 1
  fi
  log_ok "coturn 服务已启动，稍后验证中继分配"
}

deploy_app_files() {
  log_info "正在部署 PhoneCast 服务端与网页端到 ${INSTALL_DIR}..."
  mkdir -p "${INSTALL_DIR}/public" "${INSTALL_DIR}/certs" "${INSTALL_DIR}/acme-webroot/.well-known/acme-challenge"

  cat <<'PHONECAST_PACKAGE_JSON_EOF' > "${INSTALL_DIR}/package.json"
{
  "name": "phone-cast-server",
  "version": "1.0.0",
  "description": "PhoneCast WebRTC signaling server, TLS 443 TURN multiplexer, and web viewer/sender",
  "license": "SEE LICENSE IN ../LICENSE",
  "private": true,
  "main": "server.js",
  "scripts": {
    "start": "node server.js",
    "test": "node --test"
  },
  "engines": {
    "node": ">=22"
  },
  "dependencies": {
    "ws": "^8.18.0"
  }
}
PHONECAST_PACKAGE_JSON_EOF

  cat <<'PHONECAST_PACKAGE_LOCK_EOF' > "${INSTALL_DIR}/package-lock.json"
{
  "name": "phone-cast-server",
  "version": "1.0.0",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "phone-cast-server",
      "version": "1.0.0",
      "license": "SEE LICENSE IN ../LICENSE",
      "dependencies": {
        "ws": "^8.18.0"
      },
      "engines": {
        "node": ">=22"
      }
    },
    "node_modules/ws": {
      "version": "8.23.2",
      "resolved": "https://registry.npmjs.org/ws/-/ws-8.23.2.tgz",
      "integrity": "sha512-k8Zc7HsqpROHbKpQHKLrwhmxCjtQjinQaM0+9KTmMvwl+kKvLKS3DZWvJYcBVcc1bRX0lo9T0zgVwmmclQ9V7g==",
      "license": "MIT",
      "engines": {
        "node": ">=10.0.0"
      },
      "peerDependencies": {
        "bufferutil": "^4.0.1",
        "utf-8-validate": ">=5.0.2"
      },
      "peerDependenciesMeta": {
        "bufferutil": {
          "optional": true
        },
        "utf-8-validate": {
          "optional": true
        }
      }
    }
  }
}
PHONECAST_PACKAGE_LOCK_EOF

  cat <<'PHONECAST_SERVER_JS_EOF' > "${INSTALL_DIR}/server.js"
'use strict';

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const net = require('net');
const path = require('path');
const tls = require('tls');
const { WebSocketServer, WebSocket } = require('ws');

const TLS_CERT_PATH = (process.env.TLS_CERT || '').trim();
const TLS_KEY_PATH = (process.env.TLS_KEY || '').trim();
const IS_HTTPS = Boolean(TLS_CERT_PATH && TLS_KEY_PATH);

const DEFAULT_PORT = IS_HTTPS ? 443 : 8080;
const PORT = parsePort(process.env.PORT, DEFAULT_PORT);
const HTTP_REDIRECT_PORT = parsePort(process.env.HTTP_REDIRECT_PORT, 0);

const ACME_WEBROOT = (process.env.ACME_WEBROOT || '').trim();
const PUBLIC_DOMAIN = (process.env.PUBLIC_DOMAIN || '').trim();
if (PUBLIC_DOMAIN && !validHostname(PUBLIC_DOMAIN)) {
  throw new Error('PUBLIC_DOMAIN must contain only a hostname, without a port or path');
}

const TURN_SECRET_FILE = (process.env.TURN_SECRET_FILE || '').trim();
const TURN_HOST_OVERRIDE = (process.env.TURN_HOST || '').trim();
const TURN_UDP_PORT = parsePort(process.env.TURN_UDP_PORT, 3478);
const TURN_TLS_PORT = parsePort(process.env.TURN_TLS_PORT, IS_HTTPS ? 443 : 5349);
const TURN_TLS_BACKUP_PORT = parsePort(process.env.TURN_TLS_BACKUP_PORT, 5349);
const TURN_INTERNAL_HOST = (process.env.TURN_INTERNAL_HOST || '127.0.0.1').trim();
const TURN_INTERNAL_TCP_PORT = parsePort(process.env.TURN_INTERNAL_TCP_PORT, 3478);
const TURN_CREDENTIAL_TTL_SEC = 12 * 3600;

const HOST = process.env.PHONECAST_BIND || '0.0.0.0';
const PUBLIC_INDEX_PATH = path.join(__dirname, 'public', 'index.html');
const HEARTBEAT_INTERVAL_MS = 25000;
const MAX_VIEWERS_PER_ROOM = 10;
const ALLOWED_CODECS = new Set(['h264', 'h265', 'vp9', 'vp8', 'av1']);

let turnSecret = loadTurnSecret();
let nextViewerSeq = 0;
let nextSessionSeq = 0;

const INVITE_LIFETIME_MS = 3_600_000;
const RECONNECT_GRACE_MS = 60_000;
const hostKey = (process.env.PHONECAST_HOST_KEY_FILE
  ? fs.readFileSync(process.env.PHONECAST_HOST_KEY_FILE, 'utf8')
  : process.env.PHONECAST_HOST_KEY || '').trim();
if (hostKey.length < 24 || hostKey.length > 128) {
  throw new Error('Configure a 24–128 character PHONECAST_HOST_KEY or PHONECAST_HOST_KEY_FILE');
}
const attempts = new Map();
const rooms = new Map();

function validHostname(name) {
  return name.length <= 253 && name.split('.').every(label =>
    /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label)
  );
}

function parsePort(raw, fallback) {
  const trimmed = (raw || '').trim();
  if (!trimmed) return fallback;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isInteger(parsed) && parsed >= 1 && parsed <= 65535 ? parsed : fallback;
}

function log(level, message) {
  const ts = new Date().toISOString();
  console.log(`[${ts}] [${level}] ${message}`);
}

function loadTlsCredentials() {
  return {
    cert: fs.readFileSync(TLS_CERT_PATH),
    key: fs.readFileSync(TLS_KEY_PATH),
  };
}

function loadTurnSecret() {
  const inline = (process.env.TURN_SECRET || '').trim();
  if (inline) return inline;
  if (TURN_SECRET_FILE) {
    try {
      const fromFile = fs.readFileSync(TURN_SECRET_FILE, 'utf8').trim();
      if (fromFile) return fromFile;
    } catch (err) {
      log('WARN', `Unable to read TURN_SECRET_FILE (${TURN_SECRET_FILE}): ${err.message}`);
    }
  }
  return '';
}

function normalizePolicy(raw, fallback = { p2p: true, udp: true, tcp: true }) {
  if (!raw || typeof raw !== 'object') {
    return { ...fallback };
  }
  return {
    p2p: typeof raw.p2p === 'boolean' ? raw.p2p : fallback.p2p,
    udp: typeof raw.udp === 'boolean' ? raw.udp : fallback.udp,
    tcp: typeof raw.tcp === 'boolean' ? raw.tcp : fallback.tcp,
  };
}

function normalizeMeta(raw, prev = { source: 'android', codec: 'h264', fps: 30, audio: true, width: 0, height: 0 }) {
  if (!raw || typeof raw !== 'object') {
    return { ...prev };
  }
  const source = raw.source === 'web'
    ? 'web'
    : raw.source === 'android'
      ? 'android'
      : (prev.source === 'web' ? 'web' : 'android');
  const rawCodec = typeof raw.codec === 'string' ? raw.codec.trim().toLowerCase() : '';
  const codec = ALLOWED_CODECS.has(rawCodec) ? rawCodec : (prev.codec || 'h264');
  const parsedFps = Number(raw.fps);
  const fps = Number.isFinite(parsedFps) && parsedFps >= 1
    ? Math.min(120, Math.max(1, Math.round(parsedFps)))
    : (prev.fps || 30);
  const audio = typeof raw.audio === 'boolean'
    ? raw.audio
    : typeof raw.hasAudio === 'boolean'
      ? raw.hasAudio
      : Boolean(prev.audio);
  const parsedW = Number(raw.width);
  const parsedH = Number(raw.height);
  const width = Number.isFinite(parsedW) && parsedW >= 0 ? Math.round(parsedW) : (prev.width || 0);
  const height = Number.isFinite(parsedH) && parsedH >= 0 ? Math.round(parsedH) : (prev.height || 0);
  return { source, codec, fps, audio, width, height };
}

function parseBoolParam(val, fallback) {
  if (val === null || val === undefined || val === '') return fallback;
  const lower = String(val).trim().toLowerCase();
  if (lower === '1' || lower === 'true' || lower === 'yes' || lower === 'on') return true;
  if (lower === '0' || lower === 'false' || lower === 'no' || lower === 'off') return false;
  return fallback;
}

function intersectPolicy(a, b) {
  return {
    p2p: Boolean(a.p2p && b.p2p),
    udp: Boolean(a.udp && b.udp),
    tcp: Boolean(a.tcp && b.tcp),
  };
}

function samePolicy(a, b) {
  if (!a || !b) return false;
  return a.p2p === b.p2p && a.udp === b.udp && a.tcp === b.tcp;
}

function hasAnyTransport(policy) {
  return Boolean(policy && (policy.p2p || policy.udp || policy.tcp));
}

function policyLabel(policy) {
  const parts = [];
  if (policy.p2p) parts.push('P2P');
  if (policy.udp) parts.push('UDP');
  if (policy.tcp) parts.push('TCP');
  return parts.length > 0 ? parts.join('>') : 'NONE';
}

function resolveTurnHost(requestHostHeader) {
  if (TURN_HOST_OVERRIDE) return TURN_HOST_OVERRIDE;
  if (PUBLIC_DOMAIN) return PUBLIC_DOMAIN;
  const host = String(requestHostHeader || '').trim();
  if (!host) return '127.0.0.1';
  if (host.startsWith('[')) {
    const end = host.indexOf(']');
    return end > 0 ? host.slice(0, end + 1) : host;
  }
  return host.split(':')[0];
}

function generateTurnCredentials(identity) {
  const expires = Math.floor(Date.now() / 1000) + TURN_CREDENTIAL_TTL_SEC;
  const safeId = String(identity || 'peer').replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 32) || 'peer';
  const username = `${expires}:${safeId}`;
  const credential = crypto.createHmac('sha1', turnSecret).update(username).digest('base64');
  return { username, credential, ttlSeconds: TURN_CREDENTIAL_TTL_SEC };
}

function buildIceConfig(effectivePolicy, identity, requestHostHeader) {
  const turnHost = resolveTurnHost(requestHostHeader);
  const iceTransportPolicy = effectivePolicy.p2p ? 'all' : 'relay';
  const iceServers = [];
  const hasTurn = Boolean(turnSecret);

  if (effectivePolicy.p2p) {
    iceServers.push({
      urls: [`stun:${turnHost}:${TURN_UDP_PORT}`],
    });
  }

  if (hasTurn && (effectivePolicy.udp || effectivePolicy.tcp)) {
    const creds = generateTurnCredentials(identity);

    if (effectivePolicy.udp) {
      iceServers.push({
        urls: [`turn:${turnHost}:${TURN_UDP_PORT}?transport=udp`],
        username: creds.username,
        credential: creds.credential,
      });
    }

    if (effectivePolicy.tcp) {
      const tlsUrls = [];
      if (IS_HTTPS && TURN_TLS_PORT > 0) {
        tlsUrls.push(`turns:${turnHost}:${TURN_TLS_PORT}?transport=tcp`);
      }
      if (TURN_TLS_BACKUP_PORT > 0 && TURN_TLS_BACKUP_PORT !== TURN_TLS_PORT) {
        tlsUrls.push(`turns:${turnHost}:${TURN_TLS_BACKUP_PORT}?transport=tcp`);
      }
      if (tlsUrls.length === 0) {
        tlsUrls.push(`turn:${turnHost}:${TURN_UDP_PORT}?transport=tcp`);
      }
      iceServers.push({
        urls: tlsUrls,
        username: creds.username,
        credential: creds.credential,
      });
    }
  }

  return {
    iceTransportPolicy,
    iceServers,
    turnAvailable: hasTurn,
  };
}

function isRelayCandidate(candidateObj) {
  if (!candidateObj) return false;
  const line = typeof candidateObj === 'string'
    ? candidateObj
    : typeof candidateObj.candidate === 'string'
      ? candidateObj.candidate
      : '';
  // Empty candidate signals end-of-candidates.
  if (line === '') return true;
  return /\btyp\s+relay\b/i.test(line);
}

function matchesSecret(input, expected) {
  if (typeof input !== 'string' || !expected) return false;
  const value = Buffer.from(input);
  const secret = Buffer.from(expected);
  return value.length === secret.length && crypto.timingSafeEqual(value, secret);
}

function disconnectViewers(room) {
  for (const viewer of room.viewers.values()) {
    teardownViewerSession(room, viewer);
    viewer.ws.close(4004, 'Invitation revoked or room closed');
  }
  room.viewers.clear();
}

function rotateInvite(room) {
  room.invite = crypto.randomBytes(24).toString('base64url');
  room.expiresAt = Date.now() + INVITE_LIFETIME_MS;
  disconnectViewers(room);
}

function sendInvite(room) {
  safeSendText(room.sender.ws, {
    type: 'host_ready',
    resume: room.resume,
    invite: room.invite,
    expiresAt: room.expiresAt,
  });
}

function authenticate(ws, auth) {
  const { roomId, role } = ws;
  const room = rooms.get(roomId);
  if (role === 'viewer') {
    if (!room || Date.now() >= room.expiresAt || !matchesSecret(auth.invite, room.invite)) {
      ws.close(4003, 'Invalid or expired invitation');
      return;
    }
    return room;
  }
  if (auth.resume) {
    if (!room || !matchesSecret(auth.resume, room.resume)) {
      ws.close(4004, 'Room expired');
      return;
    }
    clearTimeout(room.cleanup);
    return room;
  }
  if (!matchesSecret(auth.key, hostKey)) {
    ws.close(4003, 'Invalid host key');
    return;
  }
  if (room || rooms.size >= 100) {
    ws.close(4001, 'Room unavailable');
    return;
  }
  const created = {
    sender: null,
    viewers: new Map(),
    resume: crypto.randomBytes(32).toString('base64url'),
  };
  rotateInvite(created);
  rooms.set(roomId, created);
  return created;
}

function safeSendText(ws, payloadObj) {
  if (!ws || ws.readyState !== WebSocket.OPEN) {
    return false;
  }
  try {
    ws.send(JSON.stringify(payloadObj));
    return true;
  } catch (err) {
    log('WARN', `Failed to send text frame: ${err.message}`);
    return false;
  }
}

function broadcastRoomStatus(roomId) {
  const room = rooms.get(roomId);
  if (!room) return;

  const senderOnline = Boolean(room.sender && room.sender.ws.readyState === WebSocket.OPEN);
  const payload = {
    type: 'status',
    senderOnline,
    viewers: room.viewers.size,
    senderPolicy: senderOnline ? room.sender.policy : null,
    meta: senderOnline ? room.sender.meta : null,
    turnAvailable: Boolean(turnSecret),
  };

  if (senderOnline) {
    safeSendText(room.sender.ws, payload);
  }
  for (const viewer of room.viewers.values()) {
    safeSendText(viewer.ws, payload);
  }
}

function teardownViewerSession(room, viewer, notifySender = true) {
  if (!viewer.sessionId) return;
  const oldSessionId = viewer.sessionId;
  viewer.sessionId = null;
  viewer.effectivePolicy = null;

  if (notifySender && room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
    safeSendText(room.sender.ws, {
      type: 'viewer_leave',
      viewerId: viewer.viewerId,
      sessionId: oldSessionId,
    });
  }
}

function startViewerSession(roomId, room, viewer) {
  if (!room.sender || room.sender.ws.readyState !== WebSocket.OPEN) return;
  if (!viewer || viewer.ws.readyState !== WebSocket.OPEN) return;

  const now = Date.now();
  if (now >= viewer.resetAt) {
    viewer.resetAt = now + 60_000;
    viewer.negotiations = 0;
  }
  if (++viewer.negotiations > 30) {
    viewer.ws.close(4029, 'Too many negotiations');
    return;
  }
  const effective = intersectPolicy(room.sender.policy, viewer.policy);

  if (!hasAnyTransport(effective)) {
    teardownViewerSession(room, viewer, true);
    safeSendText(viewer.ws, {
      type: 'policy_mismatch',
      viewerId: viewer.viewerId,
      senderPolicy: room.sender.policy,
      viewerPolicy: viewer.policy,
      reason: '推流端与观看端没有共同开启的传输方式，请至少共同开启一项（P2P / 服务器 UDP / TCP 兜底）',
    });
    log('WARN', `Room "${roomId}" viewer ${viewer.viewerId} policy mismatch (sender=${policyLabel(room.sender.policy)}, viewer=${policyLabel(viewer.policy)})`);
    return;
  }

  if (!effective.p2p && !turnSecret) {
    teardownViewerSession(room, viewer, true);
    safeSendText(viewer.ws, {
      type: 'policy_mismatch',
      viewerId: viewer.viewerId,
      senderPolicy: room.sender.policy,
      viewerPolicy: viewer.policy,
      reason: '当前节点未配置 TURN 中转密钥，无法在关闭 P2P 时使用服务器中转',
    });
    return;
  }

  teardownViewerSession(room, viewer, true);

  const sessionId = `s_${++nextSessionSeq}`;
  viewer.sessionId = sessionId;
  viewer.effectivePolicy = effective;

  const senderIce = buildIceConfig(effective, `s_${roomId}_${viewer.viewerId}`, viewer.requestHost);
  const viewerIce = buildIceConfig(effective, `v_${roomId}_${viewer.viewerId}`, viewer.requestHost);

  log('INFO', `Room "${roomId}" starting WebRTC session ${sessionId} for viewer ${viewer.viewerId} policy=${policyLabel(effective)} icePolicy=${senderIce.iceTransportPolicy}`);

  safeSendText(viewer.ws, {
    type: 'rtc_prepare',
    viewerId: viewer.viewerId,
    sessionId,
    effectivePolicy: effective,
    senderPolicy: room.sender.policy,
    iceConfig: viewerIce,
    meta: room.sender.meta,
  });

  safeSendText(room.sender.ws, {
    type: 'viewer_join',
    viewerId: viewer.viewerId,
    sessionId,
    effectivePolicy: effective,
    viewerPolicy: viewer.policy,
    iceConfig: senderIce,
  });
}

function handleHttpRequest(req, res) {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Referrer-Policy', 'no-referrer');
  res.setHeader('X-Frame-Options', 'DENY');
  if (IS_HTTPS) {
    res.setHeader('Strict-Transport-Security', 'max-age=31536000');
  }

  let pathname = '/';
  try {
    const parsed = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
    pathname = parsed.pathname;
  } catch {
    res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Bad Request');
    return;
  }

  if (pathname === '/healthz') {
    const body = JSON.stringify({
      status: 'ok',
      https: IS_HTTPS,
      turnConfigured: Boolean(turnSecret),
      mux443: Boolean(IS_HTTPS && turnSecret && TURN_INTERNAL_TCP_PORT > 0),
      rooms: rooms.size,
      uptimeSec: Math.round(process.uptime()),
    });
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
    });
    res.end(body);
    return;
  }

  if (pathname === '/' || pathname === '/index.html') {
    fs.readFile(PUBLIC_INDEX_PATH, (err, content) => {
      if (err) {
        log('ERROR', `Unable to read ${PUBLIC_INDEX_PATH}: ${err.message}`);
        res.writeHead(500, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Internal Server Error: index.html not found');
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-cache, no-store, must-revalidate',
        'Content-Security-Policy': "frame-ancestors 'none'; base-uri 'none'; object-src 'none'",
      });
      res.end(content);
    });
    return;
  }

  res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
  res.end('Not Found');
}

const httpServer = http.createServer(handleHttpRequest);

const wss = new WebSocketServer({
  noServer: true,
  maxPayload: 512 * 1024, // 512 KiB
  perMessageDeflate: false,
});

httpServer.on('upgrade', (req, socket, head) => {
  let parsed;
  try {
    parsed = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  } catch {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return;
  }

  if (parsed.pathname !== '/ws') {
    socket.write('HTTP/1.1 404 Not Found\r\n\r\n');
    socket.destroy();
    return;
  }

  const role = (parsed.searchParams.get('role') || '').trim().toLowerCase();
  const roomId = (parsed.searchParams.get('room') || '').trim();

  if ((role !== 'sender' && role !== 'viewer') || !roomId || roomId.length > 64 || /[\x00-\x1f\x7f]/.test(roomId)) {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return;
  }

  const initialPolicy = {
    p2p: parseBoolParam(parsed.searchParams.get('p2p'), true),
    udp: parseBoolParam(parsed.searchParams.get('udp'), true),
    tcp: parseBoolParam(parsed.searchParams.get('tcp'), true),
  };

  const initialSource = parsed.searchParams.get('source') === 'web' ? 'web' : 'android';

  wss.handleUpgrade(req, socket, head, (ws) => {
    ws.role = role;
    ws.roomId = roomId;
    ws.initialPolicy = initialPolicy;
    ws.initialSource = initialSource;
    ws.requestHost = req.headers.host || '';
    ws.isAlive = true;
    wss.emit('connection', ws, req);
  });
});

wss.on('connection', (ws, req) => {
  if (req && req.socket && typeof req.socket.setNoDelay === 'function') {
    req.socket.setNoDelay(true);
  }

  const ip = req.socket.remoteAddress;
  const now = Date.now();
  let bucket = attempts.get(ip);
  if (!bucket || now >= bucket.reset) {
    bucket = { count: 0, reset: now + 60_000 };
    attempts.set(ip, bucket);
  }
  ws.on('error', () => ws.terminate());
  if (++bucket.count > 60 || wss.clients.size > 512) {
    ws.close(4029, 'Too many attempts');
    return;
  }

  ws.on('pong', () => { ws.isAlive = true; });
  const timeout = setTimeout(() => ws.terminate(), 8000);
  ws.once('close', () => clearTimeout(timeout));
  ws.once('message', (data, binary) => {
    clearTimeout(timeout);
    if (ws.readyState !== WebSocket.OPEN) return;
    let auth;
    try {
      if (!binary && data.length <= 2048) auth = JSON.parse(data.toString());
    } catch {}
    if (auth?.type !== 'auth') {
      ws.close(4003, 'Authentication required');
      return;
    }
    const room = authenticate(ws, auth);
    if (room) joinRoom(ws, room, ip);
  });
});

function joinRoom(ws, room, remoteIp) {
  const { role, roomId, initialPolicy, initialSource, requestHost } = ws;
  if (role === 'sender') {
    // Allow the original host to resume while its old socket is still half-open.
    if (room.sender && room.sender.ws !== ws) {
      log('WARN', `Room "${roomId}": replacing existing sender with new sender (${remoteIp})`);
      const oldSender = room.sender.ws;
      for (const viewer of room.viewers.values()) {
        teardownViewerSession(room, viewer, false);
      }
      room.sender = null;
      try {
        oldSender.close(4001, 'Replaced by another sender');
      } catch {}
    }

    const senderObj = {
      ws,
      policy: normalizePolicy(initialPolicy),
      meta: { source: initialSource || 'android', codec: 'h264', fps: 30, audio: true, width: 0, height: 0 },
    };
    room.sender = senderObj;
    sendInvite(room);

    log('INFO', `Sender joined room "${roomId}" from ${remoteIp} policy=${policyLabel(senderObj.policy)} (viewers=${room.viewers.size})`);
    broadcastRoomStatus(roomId);

    for (const viewer of room.viewers.values()) {
      startViewerSession(roomId, room, viewer);
    }

    ws.on('message', (data, isBinary) => {
      if (isBinary) return; // Signaling frames are JSON text only.
      let msg;
      try {
        msg = JSON.parse(data.toString('utf8'));
      } catch {
        return;
      }
      if (!msg || typeof msg.type !== 'string') return;
      if (room.sender !== senderObj) return;

      switch (msg.type) {
        case 'rotate_invite':
          rotateInvite(room);
          sendInvite(room);
          broadcastRoomStatus(roomId);
          break;
        case 'hello':
        case 'policy_update': {
          const prevPolicy = senderObj.policy;
          if (msg.policy) {
            senderObj.policy = normalizePolicy(msg.policy, prevPolicy);
          }
          if (msg.meta && typeof msg.meta === 'object') {
            senderObj.meta = normalizeMeta(msg.meta, senderObj.meta);
          }
          if (!samePolicy(prevPolicy, senderObj.policy)) {
            log('INFO', `Room "${roomId}" sender policy updated: ${policyLabel(prevPolicy)} -> ${policyLabel(senderObj.policy)}`);
            broadcastRoomStatus(roomId);
            for (const viewer of room.viewers.values()) {
              const newEff = intersectPolicy(senderObj.policy, viewer.policy);
              if (!samePolicy(viewer.effectivePolicy, newEff)) {
                startViewerSession(roomId, room, viewer);
              }
            }
          } else {
            broadcastRoomStatus(roomId);
          }
          break;
        }

        case 'stream_meta': {
          senderObj.meta = normalizeMeta(msg.meta || msg, senderObj.meta);
          broadcastRoomStatus(roomId);
          break;
        }

        case 'rtc_offer': {
          const viewer = room.viewers.get(msg.viewerId);
          if (!viewer || !msg.sdp || viewer.sessionId !== msg.sessionId) return;
          safeSendText(viewer.ws, {
            type: 'rtc_offer',
            viewerId: viewer.viewerId,
            sessionId: msg.sessionId,
            sdp: msg.sdp,
          });
          break;
        }

        case 'rtc_ice': {
          const viewer = room.viewers.get(msg.viewerId);
          if (!viewer || viewer.sessionId !== msg.sessionId || !msg.candidate) return;
          if (viewer.effectivePolicy && !viewer.effectivePolicy.p2p && !isRelayCandidate(msg.candidate)) {
            // Drop non-relay candidates when P2P is disabled.
            return;
          }
          safeSendText(viewer.ws, {
            type: 'rtc_ice',
            viewerId: viewer.viewerId,
            sessionId: msg.sessionId,
            candidate: msg.candidate,
          });
          break;
        }

        default:
          break;
      }
    });

    ws.on('close', (code) => {
      if (room.sender === senderObj) {
        room.sender = null;
        for (const viewer of room.viewers.values()) {
          viewer.sessionId = null;
          viewer.effectivePolicy = null;
        }
        log('INFO', `Sender left room "${roomId}" (code=${code})`);
        broadcastRoomStatus(roomId);
        const expire = () => {
          if (room.sender || rooms.get(roomId) !== room) return;
          rooms.delete(roomId);
          disconnectViewers(room);
        };
        if (code === 1000) expire();
        else room.cleanup = setTimeout(expire, RECONNECT_GRACE_MS).unref();
      }
    });

    ws.on('error', (err) => {
      log('WARN', `Sender socket error in room "${roomId}": ${err.message}`);
    });
    return;
  }

  if (room.viewers.size >= MAX_VIEWERS_PER_ROOM) {
    safeSendText(ws, {
      type: 'error',
      message: `房间观看人数已达上限 (${MAX_VIEWERS_PER_ROOM})`,
    });
    ws.close(4002, 'Room viewer limit reached');
    return;
  }

  const viewerId = `v_${++nextViewerSeq}_${crypto.randomBytes(2).toString('hex')}`;
  const viewer = {
    ws,
    viewerId,
    policy: normalizePolicy(initialPolicy),
    effectivePolicy: null,
    sessionId: null,
    requestHost,
    resetAt: Date.now() + 60_000,
    negotiations: 0,
    nextRestart: 0,
  };
  room.viewers.set(viewerId, viewer);

  log('INFO', `Viewer ${viewerId} joined room "${roomId}" from ${remoteIp} policy=${policyLabel(viewer.policy)} (viewers=${room.viewers.size})`);

  safeSendText(ws, {
    type: 'welcome',
    viewerId,
    turnAvailable: Boolean(turnSecret),
  });
  broadcastRoomStatus(roomId);

  if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
    startViewerSession(roomId, room, viewer);
  }

  ws.on('message', (data, isBinary) => {
    if (isBinary || !room.viewers.has(viewerId)) return;
    let msg;
    try {
      msg = JSON.parse(data.toString('utf8'));
    } catch {
      return;
    }
    if (!msg || typeof msg.type !== 'string') return;

    switch (msg.type) {
      case 'hello':
      case 'policy_update': {
        const prevPolicy = viewer.policy;
        if (msg.policy) {
          viewer.policy = normalizePolicy(msg.policy, prevPolicy);
        }
        if (!samePolicy(prevPolicy, viewer.policy)) {
          log('INFO', `Room "${roomId}" viewer ${viewerId} policy updated: ${policyLabel(prevPolicy)} -> ${policyLabel(viewer.policy)}`);
          if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
            const newEff = intersectPolicy(room.sender.policy, viewer.policy);
            if (!samePolicy(viewer.effectivePolicy, newEff)) {
              startViewerSession(roomId, room, viewer);
            }
          }
        }
        break;
      }

      case 'rtc_answer': {
        if (!room.sender || !msg.sdp || viewer.sessionId !== msg.sessionId) return;
        safeSendText(room.sender.ws, {
          type: 'rtc_answer',
          viewerId,
          sessionId: msg.sessionId,
          sdp: msg.sdp,
        });
        break;
      }

      case 'rtc_ice': {
        if (!room.sender || viewer.sessionId !== msg.sessionId || !msg.candidate) return;
        if (viewer.effectivePolicy && !viewer.effectivePolicy.p2p && !isRelayCandidate(msg.candidate)) {
          return;
        }
        safeSendText(room.sender.ws, {
          type: 'rtc_ice',
          viewerId,
          sessionId: msg.sessionId,
          candidate: msg.candidate,
        });
        break;
      }

      case 'request_restart':
      case 'request_keyframe': {
        const now = Date.now();
        if (now < viewer.nextRestart) return;
        viewer.nextRestart = now + 3000;
        if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
          log('INFO', `Room "${roomId}" viewer ${viewerId} requested stream restart/refresh`);
          startViewerSession(roomId, room, viewer);
        }
        break;
      }

      default:
        break;
    }
  });

  ws.on('close', (code) => {
    if (room.viewers.delete(viewerId)) {
      teardownViewerSession(room, viewer, true);
      log('INFO', `Viewer ${viewerId} left room "${roomId}" (code=${code}, viewers=${room.viewers.size})`);
      broadcastRoomStatus(roomId);
    }
  });

  ws.on('error', (err) => {
    log('WARN', `Viewer ${viewerId} socket error in room "${roomId}": ${err.message}`);
  });
}

// Drop half-open WebSocket connections and prune expired rate-limit buckets.
const heartbeatTimer = setInterval(() => {
  for (const [ip, bucket] of attempts) {
    if (Date.now() >= bucket.reset) attempts.delete(ip);
  }
  for (const ws of wss.clients) {
    if (ws.isAlive === false) {
      ws.terminate();
      continue;
    }
    ws.isAlive = false;
    try {
      ws.ping();
    } catch {
      ws.terminate();
    }
  }
}, HEARTBEAT_INTERVAL_MS);

// Demux HTTPS/WSS and TURN-over-TLS on the same TLS port via the STUN magic cookie (0x2112A442).
function isStunOrTurnHeader(buf) {
  return (
    buf.length >= 8 &&
    (buf[0] & 0xc0) === 0x00 &&
    buf[4] === 0x21 &&
    buf[5] === 0x12 &&
    buf[6] === 0xa4 &&
    buf[7] === 0x42
  );
}

function pipeToLocalTurn(tlsSocket, initialChunk) {
  const turnSocket = net.connect({
    host: TURN_INTERNAL_HOST,
    port: TURN_INTERNAL_TCP_PORT,
  });
  turnSocket.setNoDelay(true);

  const cleanup = () => {
    if (!tlsSocket.destroyed) tlsSocket.destroy();
    if (!turnSocket.destroyed) turnSocket.destroy();
  };

  turnSocket.on('error', cleanup);
  tlsSocket.on('error', cleanup);
  turnSocket.on('close', cleanup);
  tlsSocket.on('close', cleanup);

  turnSocket.write(initialChunk);
  tlsSocket.pipe(turnSocket);
  turnSocket.pipe(tlsSocket);
}

function handleTlsSocket(tlsSocket) {
  tlsSocket.setNoDelay(true);
  tlsSocket.on('error', () => {
    if (!tlsSocket.destroyed) tlsSocket.destroy();
  });

  if (!turnSecret || TURN_INTERNAL_TCP_PORT <= 0) {
    httpServer.emit('connection', tlsSocket);
    return;
  }

  let buffered = Buffer.alloc(0);
  let decided = false;

  const peekTimer = setTimeout(() => {
    if (!decided) {
      decided = true;
      tlsSocket.removeListener('data', onFirstData);
      if (buffered.length > 0) {
        tlsSocket.unshift(buffered);
        httpServer.emit('connection', tlsSocket);
      } else {
        tlsSocket.destroy();
      }
    }
  }, 10000);

  function finishToHttp(chunk) {
    decided = true;
    clearTimeout(peekTimer);
    tlsSocket.removeListener('data', onFirstData);
    tlsSocket.pause();
    tlsSocket.unshift(chunk);
    httpServer.emit('connection', tlsSocket);
    tlsSocket.resume();
  }

  function finishToTurn(chunk) {
    decided = true;
    clearTimeout(peekTimer);
    tlsSocket.removeListener('data', onFirstData);
    pipeToLocalTurn(tlsSocket, chunk);
  }

  function onFirstData(chunk) {
    if (decided) return;
    buffered = buffered.length === 0 ? chunk : Buffer.concat([buffered, chunk]);

    // STUN/TURN headers always have 00 in the top two bits; HTTP requests start with ASCII letters.
    if ((buffered[0] & 0xc0) !== 0x00) {
      finishToHttp(buffered);
      return;
    }

    if (buffered.length < 8) {
      return; // wait for magic cookie bytes 4..7
    }

    if (isStunOrTurnHeader(buffered)) {
      finishToTurn(buffered);
    } else {
      finishToHttp(buffered);
    }
  }

  tlsSocket.on('data', onFirstData);
  tlsSocket.on('close', () => {
    clearTimeout(peekTimer);
  });
}

// Fallback to certificate hostnames when PUBLIC_DOMAIN is not set.
let redirectCertificate;
function redirectHostname(header) {
  if (PUBLIC_DOMAIN) return PUBLIC_DOMAIN;
  const match = /^([a-z0-9.-]+)(?::([0-9]{1,5}))?$/i.exec(header || '');
  if (!match || !validHostname(match[1])) return null;
  const [, host, port] = match;
  if (port && (Number(port) < 1 || Number(port) > 65535)) return null;
  if (net.isIPv4(host)) return redirectCertificate.checkIP(host) ? host : null;
  return redirectCertificate.checkHost(host, { wildcards: false }) ? host : null;
}

let primaryServer;
if (IS_HTTPS) {
  const credentials = loadTlsCredentials();
  if (!PUBLIC_DOMAIN) redirectCertificate = new crypto.X509Certificate(credentials.cert);
  primaryServer = tls.createServer(
    {
      ...credentials,
      minVersion: 'TLSv1.2',
    },
    handleTlsSocket
  );
  primaryServer.on('tlsClientError', (err) => {
    log('WARN', `TLS handshake error: ${err.message}`);
  });
} else {
  primaryServer = httpServer;
}

// Serve ACME HTTP-01 challenges on HTTP_REDIRECT_PORT and redirect everything else to HTTPS.
let redirectServer = null;
if (IS_HTTPS && HTTP_REDIRECT_PORT > 0 && HTTP_REDIRECT_PORT !== PORT) {
  redirectServer = http.createServer((req, res) => {
    if (!req.url.startsWith('/') || req.url.startsWith('//') || req.url.includes('\\')) {
      res.writeHead(400);
      res.end('Bad Request');
      return;
    }

    const pathname = req.url.split('?', 1)[0];
    if (ACME_WEBROOT && pathname.startsWith('/.well-known/acme-challenge/')) {
      const token = pathname.slice('/.well-known/acme-challenge/'.length);
      if (/^[A-Za-z0-9_-]{1,128}$/.test(token)) {
        const challengeFile = path.join(ACME_WEBROOT, '.well-known', 'acme-challenge', token);
        fs.readFile(challengeFile, (err, data) => {
          if (err) {
            res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
            res.end('Challenge Not Found');
            return;
          }
          res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
          res.end(data);
        });
        return;
      }
    }

    const hostname = redirectHostname(req.headers.host);
    if (!hostname) {
      res.writeHead(400);
      res.end('Invalid Host');
      return;
    }
    const portSuffix = PORT === 443 ? '' : `:${PORT}`;
    const target = `https://${hostname}${portSuffix}${req.url}`;
    res.writeHead(301, { Location: target });
    res.end();
  });

  redirectServer.listen(HTTP_REDIRECT_PORT, HOST, () => {
    log('INFO', `HTTP ACME/Redirect listener running on http://${HOST}:${HTTP_REDIRECT_PORT}`);
  });
}

// Reload TLS cert and TURN secret on SIGHUP.
process.on('SIGHUP', () => {
  turnSecret = loadTurnSecret();
  if (!IS_HTTPS) {
    log('INFO', `SIGHUP: reloaded TURN secret (configured=${Boolean(turnSecret)})`);
    return;
  }
  try {
    const credentials = loadTlsCredentials();
    primaryServer.setSecureContext(credentials);
    if (!PUBLIC_DOMAIN) redirectCertificate = new crypto.X509Certificate(credentials.cert);
    log('INFO', `SIGHUP: hot-reloaded TLS cert & TURN secret (configured=${Boolean(turnSecret)})`);
  } catch (err) {
    log('ERROR', `SIGHUP: failed to reload TLS credentials: ${err.message}`);
  }
});

function shutdown(signal) {
  log('INFO', `Received ${signal}, shutting down PhoneCast signaling server...`);
  clearInterval(heartbeatTimer);
  for (const ws of wss.clients) {
    try {
      ws.close(1001, 'Server shutting down');
    } catch {
      ws.terminate();
    }
  }
  if (redirectServer) {
    redirectServer.close();
  }
  primaryServer.close(() => {
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 2500).unref();
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));

primaryServer.listen(PORT, HOST, () => {
  const scheme = IS_HTTPS ? 'https' : 'http';
  const wsScheme = IS_HTTPS ? 'wss' : 'ws';
  const muxNote = IS_HTTPS && turnSecret ? ` + TURN-TLS mux -> ${TURN_INTERNAL_HOST}:${TURN_INTERNAL_TCP_PORT}` : '';
  log('INFO', `PhoneCast WebRTC signaling server listening on ${scheme}://${HOST}:${PORT}${muxNote}`);
  log('INFO', `WebSocket endpoint: ${wsScheme}://<server-host>:${PORT}/ws?role=<sender|viewer>&room=<roomId>`);
  log('INFO', `TURN configured: ${Boolean(turnSecret)} (UDP ${TURN_UDP_PORT}, TLS ${TURN_TLS_PORT}/${TURN_TLS_BACKUP_PORT})`);
});
PHONECAST_SERVER_JS_EOF

  cat <<'PHONECAST_INDEX_HTML_EOF' > "${INSTALL_DIR}/public/index.html"
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
  <meta name="color-scheme" content="light dark" />
  <meta name="theme-color" content="#faf8ff" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="#121318" media="(prefers-color-scheme: dark)" />
  <title>PhoneCast · 手机远程桌面</title>
  <style>
    /* Theme tokens */
    :root {
      --md-sys-color-primary: #4d5c92;
      --md-sys-color-on-primary: #ffffff;
      --md-sys-color-primary-container: #dde1ff;
      --md-sys-color-on-primary-container: #06164b;

      --md-sys-color-secondary: #5b5d72;
      --md-sys-color-on-secondary: #ffffff;
      --md-sys-color-secondary-container: #e0e1f9;
      --md-sys-color-on-secondary-container: #181a2c;

      --md-sys-color-error: #ba1a1a;
      --md-sys-color-on-error: #ffffff;
      --md-sys-color-error-container: #ffdad6;
      --md-sys-color-on-error-container: #410002;

      --md-sys-color-success: #2e6a44;
      --md-sys-color-success-container: #b9eec6;
      --md-sys-color-on-success-container: #00210e;

      --md-sys-color-warning: #7c5800;
      --md-sys-color-warning-container: #ffdea6;
      --md-sys-color-on-warning-container: #271900;

      --md-sys-color-surface: #faf8ff;
      --md-sys-color-surface-container-lowest: #ffffff;
      --md-sys-color-surface-container-low: #f4f2fa;
      --md-sys-color-surface-container: #eeedf4;
      --md-sys-color-surface-container-high: #e8e7ef;
      --md-sys-color-surface-container-highest: #e3e1e9;
      --md-sys-color-on-surface: #1a1b21;
      --md-sys-color-on-surface-variant: #46464f;
      --md-sys-color-outline: #777680;
      --md-sys-color-outline-variant: #c7c5d0;
      --md-sys-color-inverse-surface: #2f3036;
      --md-sys-color-inverse-on-surface: #f1f0f7;

      /* Keep stage dark in both color schemes */
      --stage-bg: #1b1d24;
      --stage-bg-deep: #14151b;
      --stage-on: #e4e3ec;
      --stage-on-variant: #a7a8b6;
      --stage-accent: #b9c3f0;

      --radius-xs: 8px;
      --radius-sm: 12px;
      --radius-md: 16px;
      --radius-lg: 24px;
      --radius-xl: 32px;
      --radius-pill: 9999px;

      --ease-standard: cubic-bezier(0.2, 0, 0, 1);
      --ease-emphasized: cubic-bezier(0.05, 0.7, 0.1, 1);
      --ease-exit: cubic-bezier(0.3, 0, 0.8, 0.15);
      --dur-short: 150ms;
      --dur-medium: 280ms;
      --dur-long: 420ms;

      --font-sans: "Google Sans Text", "Google Sans", "Roboto Flex", "Roboto", "Inter",
        "Segoe UI Variable Text", "Segoe UI", "PingFang SC", "HarmonyOS Sans SC", "MiSans",
        "Microsoft YaHei UI", "Microsoft YaHei", "Noto Sans SC", system-ui, -apple-system, sans-serif;
      --font-display: "Google Sans", "Google Sans Display", "Roboto Flex", "Inter",
        "Segoe UI Variable Display", "Segoe UI", "PingFang SC", "HarmonyOS Sans SC", "MiSans",
        "Microsoft YaHei UI", "Microsoft YaHei", "Noto Sans SC", system-ui, sans-serif;
      --font-mono: "Google Sans Mono", "Roboto Mono", "JetBrains Mono", "SF Mono", "Cascadia Mono",
        Consolas, "PingFang SC", "Microsoft YaHei UI", monospace;
    }

    @media (prefers-color-scheme: dark) {
      :root {
        --md-sys-color-primary: #b9c3f0;
        --md-sys-color-on-primary: #1e2c60;
        --md-sys-color-primary-container: #354479;
        --md-sys-color-on-primary-container: #dde1ff;

        --md-sys-color-secondary: #c4c5dd;
        --md-sys-color-on-secondary: #2d2f42;
        --md-sys-color-secondary-container: #3c3e52;
        --md-sys-color-on-secondary-container: #e0e1f9;

        --md-sys-color-error: #ffb4ab;
        --md-sys-color-on-error: #690005;
        --md-sys-color-error-container: #7a1b16;
        --md-sys-color-on-error-container: #ffdad6;

        --md-sys-color-success: #96d5a6;
        --md-sys-color-success-container: #17462a;
        --md-sys-color-on-success-container: #b9eec6;

        --md-sys-color-warning: #eec26e;
        --md-sys-color-warning-container: #4f3a08;
        --md-sys-color-on-warning-container: #ffdea6;

        --md-sys-color-surface: #121318;
        --md-sys-color-surface-container-lowest: #0d0e13;
        --md-sys-color-surface-container-low: #1a1b21;
        --md-sys-color-surface-container: #1e1f25;
        --md-sys-color-surface-container-high: #282a2f;
        --md-sys-color-surface-container-highest: #33343a;
        --md-sys-color-on-surface: #e3e1e9;
        --md-sys-color-on-surface-variant: #c7c5d0;
        --md-sys-color-outline: #918f9a;
        --md-sys-color-outline-variant: #46464f;
        --md-sys-color-inverse-surface: #e3e1e9;
        --md-sys-color-inverse-on-surface: #2f3036;

        --stage-bg: #0f1015;
        --stage-bg-deep: #0b0c10;
      }
    }

    *,
    *::before,
    *::after {
      box-sizing: border-box;
      margin: 0;
      padding: 0;
    }

    html {
      -webkit-text-size-adjust: 100%;
      text-size-adjust: 100%;
    }

    body {
      font-family: var(--font-sans);
      font-size: 14px;
      line-height: 1.5;
      letter-spacing: 0.005em;
      background: var(--md-sys-color-surface);
      color: var(--md-sys-color-on-surface);
      min-height: 100vh;
      min-height: 100dvh;
      display: flex;
      flex-direction: column;
      -webkit-font-smoothing: antialiased;
      -moz-osx-font-smoothing: grayscale;
      text-rendering: optimizeLegibility;
      -webkit-tap-highlight-color: transparent;
    }

    svg {
      width: 20px;
      height: 20px;
      fill: currentColor;
      flex-shrink: 0;
    }

    .tnum {
      font-variant-numeric: tabular-nums;
      font-feature-settings: "tnum" 1;
    }

    .app-shell {
      width: 100%;
      max-width: 1440px;
      margin: 0 auto;
      padding: 12px 24px 24px;
      padding-top: max(12px, env(safe-area-inset-top));
      padding-left: max(24px, env(safe-area-inset-left));
      padding-right: max(24px, env(safe-area-inset-right));
      padding-bottom: max(24px, env(safe-area-inset-bottom));
      display: flex;
      flex-direction: column;
      gap: 12px;
      flex: 1;
    }

    .top-bar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 16px;
      min-height: 56px;
    }

    .brand {
      display: flex;
      align-items: center;
      gap: 12px;
      min-width: 0;
    }

    .brand-icon {
      width: 40px;
      height: 40px;
      border-radius: var(--radius-sm);
      background: var(--md-sys-color-primary-container);
      color: var(--md-sys-color-on-primary-container);
      display: grid;
      place-items: center;
      flex-shrink: 0;
    }

    .brand-text {
      min-width: 0;
    }

    .brand-text h1 {
      font-family: var(--font-display);
      font-size: 1.125rem;
      font-weight: 600;
      letter-spacing: -0.005em;
      line-height: 1.3;
    }

    .brand-text p {
      font-size: 0.75rem;
      line-height: 1.35;
      color: var(--md-sys-color-on-surface-variant);
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }

    .chips-row {
      display: flex;
      align-items: center;
      gap: 6px;
      flex-wrap: wrap;
      justify-content: flex-end;
    }

    .chip {
      display: inline-flex;
      align-items: center;
      gap: 8px;
      height: 32px;
      padding: 0 12px 0 10px;
      border-radius: var(--radius-xs);
      font-size: 0.8125rem;
      font-weight: 500;
      line-height: 1;
      letter-spacing: 0.01em;
      background: var(--md-sys-color-surface-container-high);
      color: var(--md-sys-color-on-surface-variant);
      white-space: nowrap;
      transition:
        background-color var(--dur-medium) var(--ease-standard),
        color var(--dur-medium) var(--ease-standard);
    }

    .chip svg {
      width: 16px;
      height: 16px;
      opacity: 0.85;
    }

    .chip-dot {
      position: relative;
      width: 8px;
      height: 8px;
      border-radius: 50%;
      background: var(--md-sys-color-outline);
      flex-shrink: 0;
      transition: background-color var(--dur-medium) var(--ease-standard);
    }

    .chip-dot::after {
      content: "";
      position: absolute;
      inset: -4px;
      border-radius: 50%;
      background: currentColor;
      opacity: 0;
    }

    .chip.is-success {
      background: var(--md-sys-color-success-container);
      color: var(--md-sys-color-on-success-container);
    }

    .chip.is-success .chip-dot {
      background: var(--md-sys-color-success);
      color: var(--md-sys-color-success);
    }

    .chip.is-success .chip-dot::after {
      animation: halo 2.8s var(--ease-standard) infinite;
    }

    .chip.is-warning {
      background: var(--md-sys-color-warning-container);
      color: var(--md-sys-color-on-warning-container);
    }

    .chip.is-warning .chip-dot {
      background: var(--md-sys-color-warning);
      animation: breathe 1.4s ease-in-out infinite;
    }

    .chip.is-error {
      background: var(--md-sys-color-error-container);
      color: var(--md-sys-color-on-error-container);
    }

    .chip.is-error .chip-dot {
      background: var(--md-sys-color-error);
    }

    .chip.is-tonal {
      background: var(--md-sys-color-secondary-container);
      color: var(--md-sys-color-on-secondary-container);
    }

    .chip-mono {
      font-variant-numeric: tabular-nums;
      font-feature-settings: "tnum" 1;
    }

    #chipBitrateText {
      display: inline-block;
      min-width: 7.2ch;
      text-align: right;
    }

    #chipViewersText {
      display: inline-block;
      min-width: 4.6em;
    }

    @keyframes breathe {
      0%, 100% { opacity: 1; transform: scale(1); }
      50% { opacity: 0.35; transform: scale(0.82); }
    }

    @keyframes halo {
      0% { opacity: 0.35; transform: scale(0.6); }
      70%, 100% { opacity: 0; transform: scale(1.6); }
    }

    .control-card {
      background: var(--md-sys-color-surface-container-low);
      border-radius: var(--radius-lg);
      padding: 8px;
    }

    .control-grid {
      display: grid;
      grid-template-columns: minmax(0, 1fr) minmax(160px, 240px) auto;
      gap: 8px;
      align-items: center;
    }

    .access-field {
      grid-column: 1 / -1;
      grid-row: 2;
    }

    .access-field[hidden] { display: none; }

    .field {
      position: relative;
      display: flex;
      align-items: center;
      gap: 12px;
      height: 56px;
      padding: 0 16px 0 14px;
      border-radius: var(--radius-md);
      background: var(--md-sys-color-surface-container-high);
      overflow: hidden;
      transition: background-color var(--dur-medium) var(--ease-standard);
    }

    .field::after {
      content: "";
      position: absolute;
      left: 14px;
      right: 14px;
      bottom: 0;
      height: 2px;
      border-radius: 2px 2px 0 0;
      background: var(--md-sys-color-primary);
      transform: scaleX(0);
      transition: transform var(--dur-long) var(--ease-emphasized);
    }

    .field:hover {
      background: color-mix(in srgb, var(--md-sys-color-on-surface) 4%, var(--md-sys-color-surface-container-high));
    }

    .field:focus-within {
      background: var(--md-sys-color-surface-container-highest);
    }

    .field:focus-within::after {
      transform: scaleX(1);
    }

    .field-icon {
      color: var(--md-sys-color-on-surface-variant);
      transition: color var(--dur-medium) var(--ease-standard);
    }

    .field:focus-within .field-icon,
    .field:focus-within label {
      color: var(--md-sys-color-primary);
    }

    .field-body {
      flex: 1;
      min-width: 0;
      display: flex;
      flex-direction: column;
      justify-content: center;
      gap: 1px;
    }

    .field label {
      font-size: 0.75rem;
      font-weight: 500;
      line-height: 16px;
      letter-spacing: 0.02em;
      color: var(--md-sys-color-on-surface-variant);
      cursor: text;
      transition: color var(--dur-medium) var(--ease-standard);
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }

    .field input {
      width: 100%;
      height: 24px;
      border: 0;
      outline: 0;
      background: transparent;
      color: var(--md-sys-color-on-surface);
      font: inherit;
      font-size: 0.9375rem;
      line-height: 24px;
      caret-color: var(--md-sys-color-primary);
      text-overflow: ellipsis;
    }

    .field input::placeholder {
      color: var(--md-sys-color-on-surface-variant);
      opacity: 0.6;
    }

    #nodeUrlInput {
      font-family: var(--font-mono);
      font-size: 0.875rem;
      letter-spacing: -0.01em;
    }

    #roomIdInput {
      font-variant-numeric: tabular-nums;
    }

    .field:has(input:disabled) {
      background: var(--md-sys-color-surface-container);
    }

    .field:has(input:disabled) input,
    .field:has(input:disabled) .field-icon {
      color: color-mix(in srgb, var(--md-sys-color-on-surface) 50%, transparent);
      cursor: default;
    }

    .actions {
      display: flex;
      align-items: center;
      gap: 8px;
      padding: 0 4px 0 4px;
    }

    .btn {
      position: relative;
      isolation: isolate;
      overflow: hidden;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 8px;
      height: 48px;
      padding: 0 22px 0 18px;
      border: 0;
      border-radius: var(--radius-pill);
      font: inherit;
      font-size: 0.875rem;
      font-weight: 500;
      letter-spacing: 0.01em;
      cursor: pointer;
      user-select: none;
      white-space: nowrap;
      transition:
        background-color var(--dur-medium) var(--ease-standard),
        color var(--dur-medium) var(--ease-standard),
        box-shadow var(--dur-medium) var(--ease-standard),
        border-radius var(--dur-medium) var(--ease-emphasized);
    }

    .btn::before {
      content: "";
      position: absolute;
      inset: 0;
      z-index: -1;
      background: currentColor;
      opacity: 0;
      transition: opacity var(--dur-short) var(--ease-standard);
    }

    .btn:hover:not(:disabled)::before { opacity: 0.08; }
    .btn:active:not(:disabled)::before { opacity: 0.12; }
    .btn:active:not(:disabled) { border-radius: var(--radius-sm); }

    .btn:focus-visible {
      outline: 2px solid var(--md-sys-color-primary);
      outline-offset: 2px;
    }

    .btn:disabled {
      background: color-mix(in srgb, var(--md-sys-color-on-surface) 10%, transparent);
      color: color-mix(in srgb, var(--md-sys-color-on-surface) 38%, transparent);
      box-shadow: none;
      cursor: not-allowed;
    }

    .btn svg {
      width: 20px;
      height: 20px;
    }

    .btn-filled {
      background: var(--md-sys-color-primary);
      color: var(--md-sys-color-on-primary);
    }

    .btn-filled:hover:not(:disabled) {
      box-shadow: 0 1px 2px rgba(0, 0, 0, 0.12), 0 2px 6px rgba(0, 0, 0, 0.08);
    }

    .btn-danger {
      background: var(--md-sys-color-error-container);
      color: var(--md-sys-color-on-error-container);
    }

    .btn-tonal {
      background: var(--md-sys-color-secondary-container);
      color: var(--md-sys-color-on-secondary-container);
    }

    .btn-icon {
      width: 48px;
      padding: 0;
    }

    .btn-primary-action {
      min-width: 132px;
    }

    /* Stage */
    .stage-card {
      flex: 1;
      display: flex;
      flex-direction: column;
      gap: 8px;
      padding: 8px;
      border-radius: var(--radius-xl);
      background: var(--md-sys-color-surface-container);
      min-height: 0;
    }

    .stage-viewport {
      position: relative;
      flex: 1;
      min-height: max(440px, calc(100vh - 260px)); /* dvh fallback */
      min-height: max(440px, calc(100dvh - 260px));
      border-radius: var(--radius-lg);
      overflow: hidden;
      isolation: isolate;
      color: var(--stage-on);
      background:
        radial-gradient(70% 60% at 50% 42%, color-mix(in srgb, var(--stage-accent) 9%, transparent) 0%, transparent 70%),
        linear-gradient(180deg, var(--stage-bg) 0%, var(--stage-bg-deep) 100%);
      --tone: #9a9bab;
    }

    .stage-viewport:fullscreen {
      border-radius: 0;
      width: 100vw;
      height: 100vh; /* dvh fallback */
      height: 100dvh;
      min-height: 0;
      background:
        radial-gradient(70% 60% at 50% 45%, color-mix(in srgb, var(--stage-accent) 6%, transparent) 0%, transparent 70%),
        #08090c;
    }

    .stage-viewport::backdrop {
      background: #08090c;
    }

    .stage-viewport.is-idle {
      cursor: none;
    }

    .stage-media {
      position: absolute;
      inset: 0;
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 20px;
    }

    .stage-viewport:fullscreen .stage-media {
      padding: 0;
    }

    #player,
    #canvasPlayer {
      display: block;
      height: 100%;
      width: auto;
      max-width: 100%;
      max-height: 100%;
      object-fit: contain;
      background: transparent;
      border-radius: 14px;
      transition: box-shadow var(--dur-long) var(--ease-standard), border-radius var(--dur-medium) var(--ease-standard);
    }

    #player.fit-width,
    #canvasPlayer.fit-width {
      width: 100%;
      height: auto;
    }

    @media (min-width: 768px) {
      .stage-viewport.is-landscape .stage-media {
        padding: 14px;
      }
    }

    #player[hidden],
    #canvasPlayer[hidden] {
      display: none;
    }

    .stage-viewport:has(.stage-overlay.is-hidden) #player,
    .stage-viewport:has(.stage-overlay.is-hidden) #canvasPlayer {
      box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.04), 0 24px 64px -12px rgba(0, 0, 0, 0.55);
    }

    .stage-viewport:fullscreen #player,
    .stage-viewport:fullscreen #canvasPlayer {
      border-radius: 0;
      box-shadow: none;
    }

    /* Match stage accent to active status chip */
    body:has(#chipConn.is-success) .stage-viewport { --tone: var(--stage-accent); }
    body:has(#chipConn.is-warning) .stage-viewport { --tone: #eec26e; }
    body:has(#chipConn.is-error) .stage-viewport { --tone: #ffb4ab; }
    body:has(#chipSender.is-success) .stage-viewport { --tone: #96d5a6; }

    .stage-overlay {
      position: absolute;
      inset: 0;
      z-index: 2;
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      gap: 20px;
      padding: 32px 24px 96px;
      text-align: center;
      color: var(--stage-on);
      background:
        radial-gradient(60% 50% at 50% 40%, color-mix(in srgb, var(--tone) 8%, transparent) 0%, transparent 72%),
        linear-gradient(180deg, var(--stage-bg) 0%, var(--stage-bg-deep) 100%);
      opacity: 1;
      visibility: visible;
      transition:
        opacity var(--dur-long) var(--ease-standard),
        visibility var(--dur-long) var(--ease-standard);
    }

    .stage-viewport:fullscreen .stage-overlay {
      background:
        radial-gradient(60% 50% at 50% 40%, color-mix(in srgb, var(--tone) 6%, transparent) 0%, transparent 72%),
        #08090c;
    }

    .stage-overlay.is-hidden {
      opacity: 0;
      visibility: hidden;
      pointer-events: none;
    }

    .overlay-hero {
      position: relative;
      width: 116px;
      height: 116px;
      border-radius: 38px;
      display: grid;
      place-items: center;
      color: var(--tone);
      background: color-mix(in srgb, var(--tone) 11%, transparent);
      transition: color var(--dur-long) var(--ease-standard), background-color var(--dur-long) var(--ease-standard);
    }

    .overlay-hero::before {
      content: "";
      position: absolute;
      inset: 0;
      border-radius: inherit;
      border: 1.5px solid var(--tone);
      opacity: 0;
    }

    body:has(#chipConn.is-warning) .overlay-hero::before,
    body:has(#chipConn.is-success):not(:has(#chipSender.is-success)) .overlay-hero::before {
      animation: ripple 2.4s var(--ease-standard) infinite;
    }

    @keyframes ripple {
      0% { opacity: 0.45; transform: scale(1); }
      100% { opacity: 0; transform: scale(1.35); }
    }

    .hero-svg {
      width: 72px;
      height: 72px;
      fill: none;
    }

    .hero-svg .wave {
      stroke: currentColor;
      stroke-width: 2.4;
      stroke-linecap: round;
    }

    .hero-svg .wave-1 { opacity: 0.55; }
    .hero-svg .wave-2 { opacity: 0.28; }

    body:has(#chipConn.is-warning) .hero-svg .wave,
    body:has(#chipConn.is-success) .hero-svg .wave {
      animation: wave 1.8s ease-in-out infinite;
    }

    body:has(#chipConn.is-warning) .hero-svg .wave-2,
    body:has(#chipConn.is-success) .hero-svg .wave-2 {
      animation-delay: 0.3s;
    }

    @keyframes wave {
      0%, 100% { opacity: 0.15; }
      50% { opacity: 0.8; }
    }

    .overlay-dot {
      position: absolute;
      top: 14px;
      right: 14px;
      width: 12px;
      height: 12px;
      border-radius: 50%;
      background: var(--tone);
      box-shadow: 0 0 0 4px var(--stage-bg);
      transition: background-color var(--dur-long) var(--ease-standard);
    }

    body:has(#chipConn.is-warning) .overlay-dot,
    body:has(#chipConn.is-success) .overlay-dot {
      animation: breathe 1.6s ease-in-out infinite;
    }

    .overlay-text {
      display: flex;
      flex-direction: column;
      align-items: center;
      gap: 6px;
      max-width: 460px;
    }

    .overlay-title {
      font-family: var(--font-display);
      font-size: 1.25rem;
      font-weight: 500;
      line-height: 1.35;
      letter-spacing: 0;
      color: var(--stage-on);
    }

    .overlay-subtitle {
      font-size: 0.875rem;
      line-height: 1.6;
      color: var(--stage-on-variant);
      overflow-wrap: anywhere;
      font-variant-numeric: tabular-nums;
    }

    .stage-live {
      position: absolute;
      top: 16px;
      left: 16px;
      z-index: 3;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      height: 26px;
      padding: 0 10px 0 8px;
      border-radius: var(--radius-pill);
      font-size: 0.6875rem;
      font-weight: 600;
      letter-spacing: 0.08em;
      color: #e6f4ea;
      background: rgba(18, 20, 26, 0.6);
      backdrop-filter: blur(12px) saturate(1.3);
      -webkit-backdrop-filter: blur(12px) saturate(1.3);
      opacity: 0;
      transform: translateY(-4px);
      pointer-events: none;
      transition: opacity var(--dur-medium) var(--ease-standard), transform var(--dur-medium) var(--ease-emphasized);
    }

    .stage-live .live-dot {
      width: 6px;
      height: 6px;
      border-radius: 50%;
      background: #7fd39a;
      animation: breathe 2s ease-in-out infinite;
    }

    .stage-viewport:has(.stage-overlay.is-hidden) .stage-live {
      opacity: 1;
      transform: none;
    }

    .stage-viewport.is-idle .stage-live {
      opacity: 0;
    }

    .stage-toolbar {
      position: absolute;
      left: 50%;
      bottom: 20px;
      z-index: 4;
      display: flex;
      gap: 2px;
      padding: 4px;
      border-radius: var(--radius-pill);
      background: rgba(22, 24, 31, 0.72);
      backdrop-filter: blur(16px) saturate(1.4);
      -webkit-backdrop-filter: blur(16px) saturate(1.4);
      box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.06), 0 8px 24px -8px rgba(0, 0, 0, 0.5);
      opacity: 0;
      transform: translate(-50%, 10px);
      transition:
        opacity var(--dur-medium) var(--ease-standard),
        transform var(--dur-medium) var(--ease-emphasized);
    }

    .stage-viewport:hover .stage-toolbar,
    .stage-viewport:focus-within .stage-toolbar {
      opacity: 1;
      transform: translate(-50%, 0);
    }

    .stage-viewport.is-idle .stage-toolbar {
      opacity: 0;
      transform: translate(-50%, 10px);
    }

    .overlay-fab {
      position: relative;
      isolation: isolate;
      overflow: hidden;
      height: 40px;
      padding: 0 16px 0 12px;
      border: 0;
      border-radius: var(--radius-pill);
      background: transparent;
      color: #e6e7ef;
      font: inherit;
      font-size: 0.8125rem;
      font-weight: 500;
      display: inline-flex;
      align-items: center;
      gap: 8px;
      cursor: pointer;
      white-space: nowrap;
      transition: background-color var(--dur-short) var(--ease-standard), border-radius var(--dur-medium) var(--ease-emphasized);
    }

    .overlay-fab:hover {
      background: rgba(255, 255, 255, 0.08);
    }

    .overlay-fab:active {
      background: rgba(255, 255, 255, 0.14);
      border-radius: var(--radius-sm);
    }

    .overlay-fab:focus-visible {
      outline: 2px solid var(--stage-accent);
      outline-offset: 1px;
    }

    .overlay-fab svg {
      width: 18px;
      height: 18px;
    }

    .toolbar-divider {
      width: 1px;
      margin: 10px 2px;
      background: rgba(255, 255, 255, 0.12);
    }

    .ico-exit,
    .label-exit,
    .ico-sound-off { display: none; }

    .stage-viewport:fullscreen .ico-enter,
    .stage-viewport:fullscreen .label-enter { display: none; }

    .stage-viewport:fullscreen .ico-exit,
    .stage-viewport:fullscreen .label-exit { display: inline; }

    #stageAudioBtn.is-muted .ico-sound-on { display: none; }
    #stageAudioBtn.is-muted .ico-sound-off { display: inline; }
    #stageAudioBtn.is-muted { color: #b4b5c2; }

    .stage-footer {
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 8px 12px;
      padding: 0 4px 0 2px;
      font-size: 0.75rem;
      color: var(--md-sys-color-on-surface-variant);
    }

    .footer-meta {
      display: flex;
      align-items: center;
      gap: 6px;
      flex-wrap: wrap;
      font-variant-numeric: tabular-nums;
      font-feature-settings: "tnum" 1;
    }

    .meta-item {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      height: 28px;
      padding: 0 10px 0 8px;
      border-radius: var(--radius-xs);
      background: var(--md-sys-color-surface-container-high);
      color: var(--md-sys-color-on-surface-variant);
      font-weight: 500;
      white-space: nowrap;
    }

    .meta-item svg {
      width: 15px;
      height: 15px;
      opacity: 0.75;
    }

    #metaResolution { min-width: 9.5em; }
    #metaDelay { min-width: 8.5em; }

    .footer-hint {
      display: inline-flex;
      align-items: center;
      gap: 4px;
      flex-wrap: wrap;
      opacity: 0.85;
    }

    kbd {
      display: inline-grid;
      place-items: center;
      min-width: 20px;
      height: 20px;
      padding: 0 5px;
      border-radius: 6px;
      font-family: var(--font-mono);
      font-size: 0.6875rem;
      font-weight: 600;
      color: var(--md-sys-color-on-surface);
      background: var(--md-sys-color-surface-container-highest);
    }

    .toast {
      position: fixed;
      left: 50%;
      bottom: max(24px, calc(env(safe-area-inset-bottom) + 12px));
      z-index: 999;
      max-width: min(560px, calc(100vw - 32px));
      padding: 14px 20px;
      border-radius: var(--radius-sm);
      background: var(--md-sys-color-inverse-surface);
      color: var(--md-sys-color-inverse-on-surface);
      font-size: 0.875rem;
      font-weight: 500;
      line-height: 1.45;
      box-shadow: 0 4px 8px rgba(0, 0, 0, 0.12), 0 8px 24px rgba(0, 0, 0, 0.16);
      opacity: 0;
      pointer-events: none;
      transform: translate(-50%, 16px) scale(0.98);
      transition:
        opacity var(--dur-medium) var(--ease-standard),
        transform var(--dur-medium) var(--ease-emphasized);
    }

    .toast.is-visible {
      opacity: 1;
      transform: translate(-50%, 0) scale(1);
    }

    @media (max-width: 1024px) {
      .control-grid {
        grid-template-columns: minmax(0, 1fr) minmax(140px, 200px) auto;
      }

      #fullscreenBtn .btn-label { display: none; }
      #fullscreenBtn { width: 48px; padding: 0; }
    }

    /* Respect display cutouts in fullscreen */
    .stage-viewport:fullscreen .stage-media {
      padding: env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left);
    }

    .stage-viewport:fullscreen .stage-toolbar {
      bottom: max(20px, calc(env(safe-area-inset-bottom) + 12px));
    }

    .stage-viewport:fullscreen .stage-live {
      top: max(16px, calc(env(safe-area-inset-top) + 8px));
      left: max(16px, calc(env(safe-area-inset-left) + 8px));
    }

    .transport-bar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 8px 12px;
      padding: 8px 10px 4px;
      margin-top: 4px;
      border-top: 1px solid color-mix(in srgb, var(--md-sys-color-outline-variant) 45%, transparent);
    }

    .transport-label {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      font-size: 0.75rem;
      font-weight: 500;
      color: var(--md-sys-color-on-surface-variant);
      letter-spacing: 0.01em;
    }

    .transport-label svg {
      width: 15px;
      height: 15px;
      fill: currentColor;
      opacity: 0.85;
    }

    .transport-toggles {
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 6px;
    }

    .transport-pill {
      position: relative;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      height: 30px;
      padding: 0 12px 0 10px;
      border-radius: var(--radius-pill);
      border: 1px solid var(--md-sys-color-outline-variant);
      background: var(--md-sys-color-surface-container);
      color: var(--md-sys-color-on-surface-variant);
      font: inherit;
      font-size: 0.75rem;
      font-weight: 500;
      cursor: pointer;
      user-select: none;
      transition:
        background var(--dur-short) var(--ease-standard),
        color var(--dur-short) var(--ease-standard),
        border-color var(--dur-short) var(--ease-standard);
    }

    .transport-pill:hover {
      background: var(--md-sys-color-surface-container-high);
    }

    .transport-pill .pill-check {
      width: 8px;
      height: 8px;
      border-radius: 50%;
      background: currentColor;
      opacity: 0.35;
      transition: opacity var(--dur-short) var(--ease-standard), transform var(--dur-short) var(--ease-standard);
    }

    .transport-pill[aria-pressed="true"] {
      background: var(--md-sys-color-secondary-container);
      color: var(--md-sys-color-on-secondary-container);
      border-color: color-mix(in srgb, var(--md-sys-color-primary) 35%, transparent);
    }

    .transport-pill[aria-pressed="true"] .pill-check {
      opacity: 1;
      background: var(--md-sys-color-primary);
    }

    .transport-pill .pill-order {
      font-family: var(--font-mono);
      font-size: 0.6875rem;
      opacity: 0.72;
    }

    .mode-bar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 8px 12px;
      padding: 2px 4px 10px;
      margin-bottom: 4px;
      border-bottom: 1px solid color-mix(in srgb, var(--md-sys-color-outline-variant) 45%, transparent);
    }

    .segmented-group {
      display: inline-flex;
      align-items: stretch;
      padding: 3px;
      border-radius: var(--radius-pill);
      border: 1px solid var(--md-sys-color-outline-variant);
      background: var(--md-sys-color-surface-container);
      gap: 2px;
    }

    .segmented-btn {
      position: relative;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 6px;
      height: 34px;
      padding: 0 16px;
      border: 0;
      border-radius: var(--radius-pill);
      background: transparent;
      color: var(--md-sys-color-on-surface-variant);
      font: inherit;
      font-size: 0.8125rem;
      font-weight: 500;
      cursor: pointer;
      user-select: none;
      white-space: nowrap;
      transition:
        background-color var(--dur-short) var(--ease-standard),
        color var(--dur-short) var(--ease-standard);
    }

    .segmented-btn:hover {
      background: color-mix(in srgb, var(--md-sys-color-on-surface) 6%, transparent);
    }

    .segmented-btn svg {
      width: 17px;
      height: 17px;
    }

    .segmented-btn[aria-pressed="true"] {
      background: var(--md-sys-color-secondary-container);
      color: var(--md-sys-color-on-secondary-container);
    }

    .mode-hint {
      font-size: 0.75rem;
      color: var(--md-sys-color-on-surface-variant);
      opacity: 0.9;
    }

    .field-action-btn {
      position: relative;
      z-index: 3;
      width: 34px;
      height: 34px;
      border: 0;
      border-radius: var(--radius-pill);
      background: transparent;
      color: var(--md-sys-color-on-surface-variant);
      display: inline-grid;
      place-items: center;
      cursor: pointer;
      flex-shrink: 0;
      transition: background-color var(--dur-short) var(--ease-standard), color var(--dur-short) var(--ease-standard);
    }

    .field-action-btn:hover:not(:disabled) {
      background: color-mix(in srgb, var(--md-sys-color-on-surface) 8%, transparent);
      color: var(--md-sys-color-primary);
    }

    .field-action-btn:disabled {
      opacity: 0.4;
      cursor: not-allowed;
    }

    .field-action-btn svg {
      width: 18px;
      height: 18px;
    }

    .mode-bar[hidden],
    .field-action-btn[hidden],
    .share-banner[hidden],
    .share-config[hidden],
    .overlay-fab[hidden],
    .toolbar-divider[hidden],
    #keyframeBtn[hidden] {
      display: none !important;
    }

    .share-banner {
      display: flex;
      align-items: center;
      gap: 10px;
      margin-top: 8px;
      padding: 10px 14px;
      border-radius: var(--radius-md);
      background: var(--md-sys-color-error-container);
      color: var(--md-sys-color-on-error-container);
      font-size: 0.8125rem;
      line-height: 1.45;
    }

    .share-banner svg {
      width: 18px;
      height: 18px;
      flex-shrink: 0;
    }

    .share-config {
      display: grid;
      grid-template-columns: repeat(3, minmax(130px, 1fr)) auto;
      gap: 8px;
      align-items: center;
      margin-top: 8px;
    }

    .share-select-field {
      position: relative;
      display: flex;
      flex-direction: column;
      justify-content: center;
      gap: 2px;
      height: 52px;
      padding: 0 32px 0 14px;
      border-radius: var(--radius-md);
      background: var(--md-sys-color-surface-container-high);
      transition: background-color var(--dur-short) var(--ease-standard);
    }

    .share-select-field:hover {
      background: color-mix(in srgb, var(--md-sys-color-on-surface) 4%, var(--md-sys-color-surface-container-high));
    }

    .share-select-field label {
      font-size: 0.7rem;
      font-weight: 500;
      color: var(--md-sys-color-on-surface-variant);
      line-height: 14px;
      pointer-events: none;
    }

    .share-select-field select {
      appearance: none;
      -webkit-appearance: none;
      width: 100%;
      border: 0;
      outline: 0;
      background: transparent;
      color: var(--md-sys-color-on-surface);
      font: inherit;
      font-size: 0.875rem;
      font-weight: 500;
      cursor: pointer;
      text-overflow: ellipsis;
    }

    .share-select-field select:disabled {
      opacity: 0.5;
      cursor: not-allowed;
    }

    .share-select-field select option {
      background: var(--md-sys-color-surface-container);
      color: var(--md-sys-color-on-surface);
    }

    .share-select-arrow {
      position: absolute;
      right: 10px;
      top: 50%;
      transform: translateY(-50%);
      width: 18px;
      height: 18px;
      color: var(--md-sys-color-on-surface-variant);
      pointer-events: none;
    }

    .share-audio-box {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      min-height: 52px;
      padding: 6px 14px;
      border-radius: var(--radius-md);
      background: var(--md-sys-color-surface-container-high);
      cursor: pointer;
      user-select: none;
    }

    .share-audio-box.is-disabled {
      opacity: 0.6;
      cursor: not-allowed;
    }

    .share-audio-text {
      display: flex;
      flex-direction: column;
      min-width: 0;
    }

    .share-audio-title {
      font-size: 0.8125rem;
      font-weight: 500;
      color: var(--md-sys-color-on-surface);
      line-height: 1.25;
    }

    .share-audio-hint {
      font-size: 0.6875rem;
      color: var(--md-sys-color-on-surface-variant);
      line-height: 1.3;
    }

    .m3-switch {
      position: relative;
      display: inline-flex;
      align-items: center;
      flex-shrink: 0;
      width: 44px;
      height: 26px;
    }

    .m3-switch input {
      position: absolute;
      opacity: 0;
      width: 100%;
      height: 100%;
      margin: 0;
      cursor: inherit;
    }

    .m3-switch-track {
      position: relative;
      width: 44px;
      height: 26px;
      border-radius: var(--radius-pill);
      border: 2px solid var(--md-sys-color-outline);
      background: var(--md-sys-color-surface-container-highest);
      transition:
        background-color var(--dur-short) var(--ease-standard),
        border-color var(--dur-short) var(--ease-standard);
    }

    .m3-switch-thumb {
      position: absolute;
      top: 50%;
      left: 4px;
      width: 14px;
      height: 14px;
      border-radius: 50%;
      background: var(--md-sys-color-outline);
      transform: translateY(-50%);
      transition:
        transform var(--dur-short) var(--ease-emphasized),
        width var(--dur-short) var(--ease-standard),
        height var(--dur-short) var(--ease-standard),
        background-color var(--dur-short) var(--ease-standard);
    }

    .m3-switch input:checked + .m3-switch-track {
      background: var(--md-sys-color-primary);
      border-color: var(--md-sys-color-primary);
    }

    .m3-switch input:checked + .m3-switch-track .m3-switch-thumb {
      width: 18px;
      height: 18px;
      background: var(--md-sys-color-on-primary);
      transform: translate(16px, -50%);
    }

    @media (max-width: 1024px) {
      .share-config {
        grid-template-columns: repeat(2, minmax(0, 1fr));
      }
      .share-audio-box {
        grid-column: 1 / -1;
      }
    }

    /* Mobile layout */
    @media (max-width: 767.98px) {
      .app-shell {
        padding: 8px 12px 12px;
        padding-top: max(8px, env(safe-area-inset-top));
        padding-left: max(12px, env(safe-area-inset-left));
        padding-right: max(12px, env(safe-area-inset-right));
        padding-bottom: max(12px, env(safe-area-inset-bottom));
        gap: 8px;
      }

      .top-bar {
        flex-direction: column;
        align-items: stretch;
        gap: 6px;
        min-height: 0;
        min-width: 0;
      }

      .top-bar > * {
        min-width: 0;
      }

      .brand { gap: 10px; }

      .brand-icon {
        width: 36px;
        height: 36px;
        border-radius: 10px;
      }

      .brand-text h1 { font-size: 1rem; }
      .brand-text p { font-size: 0.6875rem; }

      .chips-row {
        flex-wrap: nowrap;
        justify-content: flex-start;
        overflow-x: auto;
        overscroll-behavior-x: contain;
        -webkit-overflow-scrolling: touch;
        scrollbar-width: none;
        margin: 0 -12px;
        padding: 0 12px;
        mask-image: linear-gradient(90deg, transparent 0, #000 12px, #000 calc(100% - 12px), transparent 100%);
        -webkit-mask-image: linear-gradient(90deg, transparent 0, #000 12px, #000 calc(100% - 12px), transparent 100%);
      }

      .chips-row::-webkit-scrollbar { display: none; }

      .chip {
        height: 30px;
        flex-shrink: 0;
      }

      .control-card {
        border-radius: 22px;
        padding: 6px;
      }

      .transport-bar {
        padding: 6px 6px 2px;
        gap: 6px;
      }

      .transport-label {
        font-size: 0.6875rem;
      }

      .transport-toggles {
        width: 100%;
        gap: 6px;
      }

      .transport-pill {
        flex: 1 1 auto;
        justify-content: center;
        height: 32px;
        padding: 0 8px;
        font-size: 0.72rem;
      }

      .control-grid {
        grid-template-columns: minmax(0, 1fr) auto auto;
        gap: 6px;
      }

      .mode-bar {
        padding: 2px 4px 8px;
        gap: 6px;
      }

      .segmented-group {
        width: 100%;
      }

      .segmented-btn {
        flex: 1 1 0;
        padding: 0 10px;
      }

      .mode-hint {
        display: none;
      }

      .share-config {
        grid-template-columns: 1fr;
        gap: 6px;
      }

      .field-room:has(.field-action-btn:not([hidden])) input {
        padding-right: 48px !important;
      }

      .field-room .field-action-btn {
        margin-left: auto;
      }

      .control-grid > .field:first-child {
        grid-column: 1 / -1;
      }

      .actions {
        display: contents;
      }

      /* Stage toolbar already exposes fullscreen on mobile */
      #fullscreenBtn { display: none; }

      .control-grid .btn {
        height: 52px;
        min-height: 48px;
      }

      .control-grid .btn-icon {
        width: 52px;
        min-width: 48px;
      }

      .actions .btn-primary-action {
        min-width: 0;
        padding: 0 18px 0 14px;
      }

      /* Expand input hit area across the whole field */
      .field {
        height: 52px;
        gap: 10px;
        padding: 0 14px 0 12px;
        cursor: text;
      }

      .field::after { z-index: 3; }

      .field-icon {
        position: relative;
        z-index: 2;
        pointer-events: none;
      }

      .field-body {
        align-self: stretch;
        justify-content: flex-start;
        padding-top: 7px;
      }

      .field label {
        position: relative;
        z-index: 2;
        pointer-events: none;
      }

      .field input,
      #nodeUrlInput {
        position: absolute;
        inset: 0;
        z-index: 1;
        width: 100%;
        height: 100%;
        min-height: 48px;
        padding: 23px 14px 5px 42px;
        font-size: 16px; /* prevent iOS focus zoom */
        line-height: 24px;
      }

      #nodeUrlInput { letter-spacing: -0.02em; }

      .stage-card {
        padding: 6px;
        gap: 6px;
        border-radius: 24px;
      }

      .stage-viewport {
        min-height: max(300px, calc(100vh - 280px)); /* dvh fallback */
        min-height: max(300px, calc(100dvh - 260px - max(8px, env(safe-area-inset-top)) - max(12px, env(safe-area-inset-bottom))));
        border-radius: 18px;
      }

      .stage-media {
        padding: 8px;
      }

      #player,
      #canvasPlayer {
        border-radius: 10px;
      }

      .stage-live {
        top: 10px;
        left: 10px;
      }

      .stage-overlay {
        gap: 16px;
        padding: 24px 16px 76px;
      }

      .overlay-hero {
        width: 88px;
        height: 88px;
        border-radius: 28px;
      }

      .hero-svg {
        width: 56px;
        height: 56px;
      }

      .overlay-dot {
        top: 10px;
        right: 10px;
      }

      .overlay-title {
        font-size: 1.0625rem;
      }

      .overlay-subtitle {
        font-size: 0.8125rem;
      }

      .stage-toolbar {
        bottom: 12px;
        max-width: calc(100% - 16px);
      }

      .overlay-fab {
        padding: 0 12px 0 10px;
        gap: 6px;
        font-size: 0.78rem;
      }

      .stage-footer {
        padding: 0 2px;
      }

      .footer-meta {
        flex-wrap: nowrap;
        min-width: 0;
        overflow: hidden;
      }

      .meta-item { flex-shrink: 1; min-width: 0; }
      #metaResolution, #metaDelay { min-width: 0; overflow: hidden; text-overflow: ellipsis; }

      .footer-hint {
        display: none;
      }

      .toast {
        max-width: calc(100% - 24px - env(safe-area-inset-left) - env(safe-area-inset-right));
        padding: 12px 16px;
      }
    }

    /* Touch devices */
    @media (hover: none), (pointer: coarse) {
      .stage-toolbar {
        opacity: 1;
        transform: translate(-50%, 0);
      }

      .btn,
      .overlay-fab,
      .field,
      .field input,
      .stage-viewport {
        touch-action: manipulation; /* disable double-tap zoom */
      }

      .btn {
        min-height: 44px;
        min-width: 44px;
      }

      .overlay-fab {
        height: 44px;
        min-width: 44px;
        padding: 0 16px 0 14px;
      }

      .toolbar-divider { margin: 12px 2px; }

      .field input,
      #nodeUrlInput {
        font-size: 16px;
      }

      .stage-viewport {
        -webkit-user-select: none;
        user-select: none;
        -webkit-touch-callout: none;
      }

      /* Avoid sticky hover styles on touch screens */
      .btn:hover:not(:disabled)::before { opacity: 0; }
      .btn:active:not(:disabled)::before { opacity: 0.12; }
      .overlay-fab:hover { background: transparent; }
      .overlay-fab:active { background: rgba(255, 255, 255, 0.14); }
      .field:hover { background: var(--md-sys-color-surface-container-high); }
      .field:focus-within { background: var(--md-sys-color-surface-container-highest); }
    }

    @media (max-width: 767.98px) and (pointer: coarse) {
      .mode-bar {
        display: none !important;
      }
    }

    /* Compact landscape viewports */
    @media (orientation: landscape) and (max-height: 500px) and (pointer: coarse) {
      .stage-viewport {
        min-height: calc(100vh - 24px); /* dvh fallback */
        min-height: calc(100dvh - 24px - env(safe-area-inset-top) - env(safe-area-inset-bottom));
      }

      .overlay-hero { width: 72px; height: 72px; border-radius: 24px; }
      .hero-svg { width: 48px; height: 48px; }
      .stage-overlay { gap: 12px; padding: 16px 24px 68px; }
    }

    @media (prefers-reduced-motion: reduce) {
      *,
      *::before,
      *::after {
        animation-duration: 0.01ms !important;
        animation-iteration-count: 1 !important;
        transition-duration: 0.01ms !important;
      }
    }
  </style>
</head>
<body>
  <div class="app-shell">
    <header class="top-bar">
      <div class="brand">
        <div class="brand-icon" aria-hidden="true">
          <svg viewBox="0 0 24 24" style="width:22px;height:22px;">
            <path d="M17 1.01L7 1c-1.1 0-2 .9-2 2v18c0 1.1.9 2 2 2h10c1.1 0 2-.9 2-2V3c0-1.1-.9-1.99-2-1.99zM17 19H7V5h10v14z"/>
          </svg>
        </div>
        <div class="brand-text">
          <h1>PhoneCast</h1>
          <p>跨端实时投屏 · WebRTC 三档自适应</p>
        </div>
      </div>

      <div class="chips-row" role="status" aria-live="polite">
        <span id="chipConn" class="chip">
          <span class="chip-dot"></span>
          <span id="chipConnText">节点未连接</span>
        </span>
        <span id="chipSender" class="chip">
          <span class="chip-dot"></span>
          <span id="chipSenderText">手机离线</span>
        </span>
        <span id="chipTransport" class="chip" title="当前实际传输通道">
          <span class="chip-dot"></span>
          <span id="chipTransportText">待协商链路</span>
        </span>
        <span id="chipBitrate" class="chip is-tonal chip-mono" title="实时码率">
          <svg viewBox="0 0 24 24">
            <path d="M16 6l2.29 2.29-4.88 4.88-4-4L2 16.59 3.41 18l6-6 4 4 6.3-6.29L22 12V6z"/>
          </svg>
          <span id="chipBitrateText">0.0 KB/s</span>
        </span>
        <span id="chipViewers" class="chip chip-mono" title="当前观看人数">
          <svg viewBox="0 0 24 24">
            <path d="M12 4.5C7 4.5 2.73 7.61 1 12c1.73 4.39 6 7.5 11 7.5s9.27-3.11 11-7.5c-1.73-4.39-6-7.5-11-7.5zm0 12.5c-2.76 0-5-2.24-5-5s2.24-5 5-5 5 2.24 5 5-2.24 5-5 5zm0-8c-1.66 0-3 1.34-3 3s1.34 3 3 3 3-1.34 3-3-1.34-3-3-3z"/>
          </svg>
          <span id="chipViewersText">0 人观看</span>
        </span>
      </div>
    </header>

    <section class="control-card" aria-label="连接配置">
      <div id="modeBar" class="mode-bar" hidden>
        <div class="segmented-group" role="group" aria-label="工作模式">
          <button id="modeViewerBtn" type="button" class="segmented-btn" aria-pressed="true">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M21 3H3c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h5v2h8v-2h5c1.1 0 1.99-.9 1.99-2L23 5c0-1.1-.9-2-2-2zm0 14H3V5h18v12z"/>
            </svg>
            <span>观看画面</span>
          </button>
          <button id="modeShareBtn" type="button" class="segmented-btn" aria-pressed="false">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M20 18c1.1 0 1.99-.9 1.99-2L22 6c0-1.11-.9-2-2-2H4c-1.11 0-2 .89-2 2v10c0 1.1.89 2 2 2H0v2h24v-2h-4zM4 6h16v10H4V6zm9 3.47v-2l3.5 3.28-3.5 3.28v-2.05c-2.5 0-4.25.8-5.5 2.55.5-2.5 2-5 5.5-5.06z"/>
            </svg>
            <span>共享屏幕</span>
          </button>
        </div>
        <span id="modeHintText" class="mode-hint">接收手机或电脑的 WebRTC 实时画面与声音</span>
      </div>

      <form id="connectForm" class="control-grid" autocomplete="off">
        <div class="field">
          <svg class="field-icon" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M3.9 12c0-1.71 1.39-3.1 3.1-3.1h4V7H7c-2.76 0-5 2.24-5 5s2.24 5 5 5h4v-1.9H7c-1.71 0-3.1-1.39-3.1-3.1zM8 13h8v-2H8v2zm9-6h-4v1.9h4c1.71 0 3.1 1.39 3.1 3.1s-1.39 3.1-3.1 3.1h-4V17h4c2.76 0 5-2.24 5-5s-2.24-5-5-5z"/>
          </svg>
          <div class="field-body">
            <label for="nodeUrlInput">中转节点 WebSocket 地址 (WSS / WS)</label>
            <input id="nodeUrlInput" type="text" placeholder="wss://cast.example.com/ws" spellcheck="false" autocapitalize="off" required />
          </div>
        </div>
        <div class="field access-field" id="accessField">
          <div class="field-body">
            <label id="accessLabel" for="accessInput">观看邀请</label>
            <input type="password" id="accessInput" placeholder="粘贴房主发来的邀请链接" autocomplete="off" required />
          </div>
        </div>
        <div class="field access-field" id="invitation" hidden>
          <div class="field-body">
            <label id="inviteLabel" for="inviteLink">观看邀请</label>
            <input id="inviteLink" readonly />
          </div>
          <button type="button" class="btn btn-tonal" id="copyInvite">复制</button>
          <button type="button" class="btn btn-tonal" id="resetInvite">重置</button>
        </div>
        <div class="field field-room">
          <svg class="field-icon" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M20.5 9h-3.17l.67-4h-2l-.67 4h-4l.67-4h-2l-.67 4H6v2h3l-.67 4H5v2h3l-.67 4h2l.67-4h4l-.67 4h2l.67-4H19v-2h-3l.67-4h3.83V9zm-6.83 6h-4l.67-4h4l-.67 4z"/>
          </svg>
          <div class="field-body">
            <label for="roomIdInput">房间号</label>
            <input id="roomIdInput" type="text" placeholder="room1" maxlength="64" spellcheck="false" autocapitalize="off" required />
          </div>
          <button id="randomRoomBtn" type="button" class="field-action-btn" title="随机生成房间号" aria-label="随机生成房间号" hidden>
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M19 3H5c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h14c1.1 0 2-.9 2-2V5c0-1.1-.9-2-2-2zM7.5 18c-.83 0-1.5-.67-1.5-1.5S6.67 15 7.5 15s1.5.67 1.5 1.5S8.33 18 7.5 18zm0-9C6.67 9 6 8.33 6 7.5S6.67 6 7.5 6 9 6.67 9 7.5 8.33 9 7.5 9zm4.5 4.5c-.83 0-1.5-.67-1.5-1.5s.67-1.5 1.5-1.5 1.5.67 1.5 1.5-.67 1.5-1.5 1.5zm4.5 4.5c-.83 0-1.5-.67-1.5-1.5s.67-1.5 1.5-1.5 1.5.67 1.5 1.5-.67 1.5-1.5 1.5zm0-9c-.83 0-1.5-.67-1.5-1.5S15.67 6 16.5 6s1.5.67 1.5 1.5S17.33 9 16.5 9z"/>
            </svg>
          </button>
        </div>
        <div class="actions">
          <button id="toggleConnectBtn" type="submit" class="btn btn-filled btn-primary-action">
            <svg id="connectBtnIcon" viewBox="0 0 24 24">
              <path d="M8 5v14l11-7z"/>
            </svg>
            <span id="connectBtnText">连接房间</span>
          </button>
          <button id="keyframeBtn" type="button" class="btn btn-tonal btn-icon" title="刷新/重连媒体流" aria-label="刷新/重连媒体流" disabled>
            <svg viewBox="0 0 24 24">
              <path d="M17.65 6.35A7.958 7.958 0 0012 4c-4.42 0-7.99 3.58-7.99 8s3.57 8 7.99 8c3.73 0 6.84-2.55 7.73-6h-2.08A5.99 5.99 0 0112 18c-3.31 0-6-2.69-6-6s2.69-6 6-6c1.66 0 3.14.69 4.22 1.78L13 11h7V4l-2.35 2.35z"/>
            </svg>
          </button>
          <button id="fullscreenBtn" type="button" class="btn btn-tonal" title="切换全屏观看 (F)" aria-label="切换全屏观看">
            <svg viewBox="0 0 24 24">
              <path d="M7 14H5v5h5v-2H7v-3zm-2-4h2V7h3V5H5v5zm12 7h-3v2h5v-5h-2v3zM14 5v2h3v3h2V5h-5z"/>
            </svg>
            <span class="btn-label">全屏</span>
          </button>
        </div>
      </form>

      <div id="shareUnsupportedBanner" class="share-banner" role="status" hidden>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M1 21h22L12 2 1 21zm12-3h-2v-2h2v2zm0-4h-2v-4h2v4z"/>
        </svg>
        <span id="shareUnsupportedText">当前环境不支持浏览器屏幕共享</span>
      </div>

      <div id="shareConfigPanel" class="share-config" aria-label="屏幕共享参数" hidden>
        <div class="share-select-field">
          <label for="shareResSelect">输出分辨率上限</label>
          <select id="shareResSelect">
            <option value="native">原始分辨率</option>
            <option value="1080p">1080p (1920×1080)</option>
            <option value="720p" selected>720p (1280×720 · 推荐)</option>
            <option value="480p">480p (854×480)</option>
          </select>
          <svg class="share-select-arrow" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M7 10l5 5 5-5z"/>
          </svg>
        </div>

        <div class="share-select-field">
          <label for="shareFpsSelect">目标帧率</label>
          <select id="shareFpsSelect">
            <option value="15">15 fps (省带宽)</option>
            <option value="30" selected>30 fps (流畅推荐)</option>
            <option value="60">60 fps (高刷画面)</option>
          </select>
          <svg class="share-select-arrow" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M7 10l5 5 5-5z"/>
          </svg>
        </div>

        <div class="share-select-field">
          <label for="shareCodecSelect">WebRTC 视频编码</label>
          <select id="shareCodecSelect">
            <option value="h264">H.264</option>
            <option value="vp9">VP9</option>
            <option value="vp8">VP8</option>
            <option value="av1">AV1</option>
          </select>
          <svg class="share-select-arrow" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M7 10l5 5 5-5z"/>
          </svg>
        </div>

        <label id="shareAudioBox" class="share-audio-box" for="shareAudioToggle">
          <span class="share-audio-text">
            <span class="share-audio-title">同时传输声音</span>
            <span id="shareAudioHint" class="share-audio-hint">系统 / 标签页音频（弹窗需勾选）</span>
          </span>
          <span class="m3-switch">
            <input id="shareAudioToggle" type="checkbox" checked />
            <span class="m3-switch-track">
              <span class="m3-switch-thumb"></span>
            </span>
          </span>
        </label>
      </div>
      <div class="transport-bar" aria-label="传输方式开关">
        <span class="transport-label">
          <svg viewBox="0 0 24 24" aria-hidden="true">
            <path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm-1 17.93c-3.95-.49-7-3.85-7-7.93 0-.62.08-1.21.21-1.79L9 15v1c0 1.1.9 2 2 2v1.93zm6.9-2.54c-.26-.81-1-1.39-1.9-1.39h-1v-3c0-.55-.45-1-1-1H8v-2h2c.55 0 1-.45 1-1V7h2c1.1 0 2-.9 2-2v-.41c2.93 1.19 5 4.06 5 7.41 0 2.08-.8 3.97-2.1 5.39z"/>
          </svg>
          传输优先级（双端取交集）
        </span>
        <div class="transport-toggles" role="group" aria-label="传输方式开关">
          <button id="toggleP2p" type="button" class="transport-pill" aria-pressed="true" title="第 1 档：尝试 WebRTC P2P UDP 打洞直连（最低延迟）">
            <span class="pill-check" aria-hidden="true"></span>
            <span class="pill-order">1</span>
            <span>P2P 打洞</span>
          </button>
          <button id="toggleUdp" type="button" class="transport-pill" aria-pressed="true" title="第 2 档：关闭 P2P 或直连失败时走服务器 UDP 中转（无打洞）">
            <span class="pill-check" aria-hidden="true"></span>
            <span class="pill-order">2</span>
            <span>服务器 UDP</span>
          </button>
          <button id="toggleTcp" type="button" class="transport-pill" aria-pressed="true" title="第 3 档：UDP 被封时走 443/5349 TURN-TLS (TCP) 兜底">
            <span class="pill-check" aria-hidden="true"></span>
            <span class="pill-order">3</span>
            <span>TCP 兜底</span>
          </button>
        </div>
      </div>
    </section>

    <main class="stage-card">
      <div id="stageViewport" class="stage-viewport">
        <div class="stage-media">
          <video id="player" autoplay muted playsinline></video>
          <canvas id="canvasPlayer" hidden></canvas>
        </div>

        <div class="stage-live" aria-hidden="true">
          <span class="live-dot"></span>LIVE
        </div>

        <div id="stageOverlay" class="stage-overlay">
          <div class="overlay-hero" aria-hidden="true">
            <svg class="hero-svg" viewBox="0 0 96 96">
              <rect x="31" y="14" width="34" height="68" rx="9" stroke="currentColor" stroke-width="2.6"/>
              <rect x="36" y="22" width="24" height="46" rx="3.5" fill="currentColor" opacity="0.14"/>
              <path d="M44 75h8" stroke="currentColor" stroke-width="2.6" stroke-linecap="round"/>
              <path class="wave wave-1" d="M72 38a12 12 0 0 1 0 20"/>
              <path class="wave wave-2" d="M78 31a21 21 0 0 1 0 34"/>
              <path class="wave wave-1" d="M24 38a12 12 0 0 0 0 20"/>
              <path class="wave wave-2" d="M18 31a21 21 0 0 0 0 34"/>
            </svg>
            <span class="overlay-dot"></span>
          </div>
          <div class="overlay-text">
            <div id="overlayTitle" class="overlay-title">准备就绪</div>
            <div id="overlaySubtitle" class="overlay-subtitle">
              打开房主发来的邀请链接，或粘贴链接后点击「连接房间」。
            </div>
          </div>
        </div>

        <div class="stage-toolbar">
          <button id="stageAudioBtn" type="button" class="overlay-fab" title="声音开关 (M)" aria-pressed="true">
            <svg class="ico-sound-on" viewBox="0 0 24 24">
              <path d="M3 9v6h4l5 5V4L7 9H3zm13.5 3A4.5 4.5 0 0014 7.97v8.05c1.48-.73 2.5-2.25 2.5-4.02zM14 3.23v2.06c2.89.86 5 3.54 5 6.71s-2.11 5.85-5 6.71v2.06c4.01-.91 7-4.49 7-8.77s-2.99-7.86-7-8.77z"/>
            </svg>
            <svg class="ico-sound-off" viewBox="0 0 24 24">
              <path d="M16.5 12A4.5 4.5 0 0014 7.97v2.21l2.45 2.45c.03-.2.05-.41.05-.63zm2.5 0c0 .94-.2 1.82-.54 2.64l1.51 1.51A8.796 8.796 0 0021 12c0-4.28-2.99-7.86-7-8.77v2.06c2.89.86 5 3.54 5 6.71zM4.27 3L3 4.27 7.73 9H3v6h4l5 5v-6.73l4.25 4.25c-.67.52-1.42.93-2.25 1.18v2.06a8.99 8.99 0 003.69-1.81L19.73 21 21 19.73l-9-9L4.27 3zM12 4L9.91 6.09 12 8.18V4z"/>
            </svg>
            <span id="stageAudioLabel">声音</span>
          </button>
          <span id="stageToolbarDivAudio" class="toolbar-divider" aria-hidden="true"></span>
          <button id="stageRefreshBtn" type="button" class="overlay-fab" title="刷新媒体流">
            <svg viewBox="0 0 24 24">
              <path d="M17.65 6.35A7.958 7.958 0 0012 4c-4.42 0-7.99 3.58-7.99 8s3.57 8 7.99 8c3.73 0 6.84-2.55 7.73-6h-2.08A5.99 5.99 0 0112 18c-3.31 0-6-2.69-6-6s2.69-6 6-6c1.66 0 3.14.69 4.22 1.78L13 11h7V4l-2.35 2.35z"/>
            </svg>
            刷新画面
          </button>
          <span id="stageToolbarDivRefresh" class="toolbar-divider" aria-hidden="true"></span>
          <button id="stageFullscreenBtn" type="button" class="overlay-fab" title="全屏 (F)">
            <svg class="ico-enter" viewBox="0 0 24 24">
              <path d="M7 14H5v5h5v-2H7v-3zm-2-4h2V7h3V5H5v5zm12 7h-3v2h5v-5h-2v3zM14 5v2h3v3h2V5h-5z"/>
            </svg>
            <svg class="ico-exit" viewBox="0 0 24 24">
              <path d="M5 16h3v3h2v-5H5v2zm3-8H5v2h5V5H8v3zm6 11h2v-3h3v-2h-5v5zm2-11V5h-2v5h5V8h-3z"/>
            </svg>
            <span class="label-enter">全屏</span><span class="label-exit">退出全屏</span>
          </button>
        </div>
      </div>

      <footer class="stage-footer">
        <div class="footer-meta">
          <span class="meta-item">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M19 12h-2v3h-3v2h5v-5zM7 9h3V7H5v5h2V9zm14-6H3c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h18c1.1 0 2-.9 2-2V5c0-1.1-.9-2-2-2zm0 16.01H3V4.99h18v14.02z"/>
            </svg>
            <span id="metaResolution">分辨率：--</span>
          </span>
          <span class="meta-item">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M15 1H9v2h6V1zm-4 13h2V8h-2v6zm8.03-6.61l1.42-1.42c-.43-.51-.9-.99-1.41-1.41l-1.42 1.42A8.962 8.962 0 0012 4c-4.97 0-9 4.03-9 9s4.02 9 9 9 9-4.03 9-9c0-2.12-.74-4.07-1.97-5.61zM12 20c-3.87 0-7-3.13-7-7s3.13-7 7-7 7 3.13 7 7-3.13 7-7 7z"/>
            </svg>
            <span id="metaDelay">缓冲延迟：--</span>
          </span>
        </div>
        <span id="footerHint" class="footer-hint">仅观看模式 · 双击或按 <kbd>F</kbd> 全屏 · <kbd>M</kbd> 静音</span>
      </footer>
    </main>
  </div>

  <div id="toast" class="toast" role="alert"></div>

  <script>
    (function () {
      'use strict';

      const STORAGE_NODE_KEY = 'phonecast.nodeUrl';
      const STORAGE_ROOM_KEY = 'phonecast.roomId';
      const STORAGE_POLICY_KEY = 'phonecast.transportPolicy';
      const STORAGE_SHARE_CONFIG_KEY = 'phonecast.shareConfig';

      const els = {
        modeBar: document.getElementById('modeBar'),
        modeViewerBtn: document.getElementById('modeViewerBtn'),
        modeShareBtn: document.getElementById('modeShareBtn'),
        modeHintText: document.getElementById('modeHintText'),
        form: document.getElementById('connectForm'),
        nodeUrlInput: document.getElementById('nodeUrlInput'),
        accessField: document.getElementById('accessField'),
        accessInput: document.getElementById('accessInput'),
        accessLabel: document.getElementById('accessLabel'),
        invitation: document.getElementById('invitation'),
        inviteLink: document.getElementById('inviteLink'),
        inviteLabel: document.getElementById('inviteLabel'),
        copyInvite: document.getElementById('copyInvite'),
        resetInvite: document.getElementById('resetInvite'),
        roomIdInput: document.getElementById('roomIdInput'),
        randomRoomBtn: document.getElementById('randomRoomBtn'),
        toggleConnectBtn: document.getElementById('toggleConnectBtn'),
        connectBtnIcon: document.getElementById('connectBtnIcon'),
        connectBtnText: document.getElementById('connectBtnText'),
        keyframeBtn: document.getElementById('keyframeBtn'),
        fullscreenBtn: document.getElementById('fullscreenBtn'),
        shareUnsupportedBanner: document.getElementById('shareUnsupportedBanner'),
        shareUnsupportedText: document.getElementById('shareUnsupportedText'),
        shareConfigPanel: document.getElementById('shareConfigPanel'),
        shareResSelect: document.getElementById('shareResSelect'),
        shareFpsSelect: document.getElementById('shareFpsSelect'),
        shareCodecSelect: document.getElementById('shareCodecSelect'),
        shareAudioBox: document.getElementById('shareAudioBox'),
        shareAudioToggle: document.getElementById('shareAudioToggle'),
        shareAudioHint: document.getElementById('shareAudioHint'),
        toggleP2p: document.getElementById('toggleP2p'),
        toggleUdp: document.getElementById('toggleUdp'),
        toggleTcp: document.getElementById('toggleTcp'),
        stageViewport: document.getElementById('stageViewport'),
        stageMedia: document.querySelector('.stage-media'),
        stageAudioBtn: document.getElementById('stageAudioBtn'),
        stageAudioLabel: document.getElementById('stageAudioLabel'),
        stageToolbarDivAudio: document.getElementById('stageToolbarDivAudio'),
        stageRefreshBtn: document.getElementById('stageRefreshBtn'),
        stageToolbarDivRefresh: document.getElementById('stageToolbarDivRefresh'),
        stageFullscreenBtn: document.getElementById('stageFullscreenBtn'),
        player: document.getElementById('player'),
        canvasPlayer: document.getElementById('canvasPlayer'),
        stageOverlay: document.getElementById('stageOverlay'),
        overlayTitle: document.getElementById('overlayTitle'),
        overlaySubtitle: document.getElementById('overlaySubtitle'),
        chipConn: document.getElementById('chipConn'),
        chipConnText: document.getElementById('chipConnText'),
        chipSender: document.getElementById('chipSender'),
        chipSenderText: document.getElementById('chipSenderText'),
        chipTransport: document.getElementById('chipTransport'),
        chipTransportText: document.getElementById('chipTransportText'),
        chipBitrateText: document.getElementById('chipBitrateText'),
        chipViewersText: document.getElementById('chipViewersText'),
        metaResolution: document.getElementById('metaResolution'),
        metaDelay: document.getElementById('metaDelay'),
        footerHint: document.getElementById('footerHint'),
        toast: document.getElementById('toast'),
      };

      const state = {
        mode: 'viewer',
        ws: null,
        pc: null,
        remoteStream: null,
        sessionId: null,
        viewerId: null,
        policy: loadSavedPolicy(),
        effectivePolicy: null,
        pendingRemoteIce: [],
        remoteDescSet: false,
        manualDisconnect: false,
        connected: false,
        senderOnline: false,
        viewers: 0,
        hasVideoFrame: false,
        videoWidth: 0,
        videoHeight: 0,
        streamMeta: { source: 'android', codec: 'h264', fps: 30, audio: true },
        audioMuted: false,
        autoplayBlockedAudio: false,
        lastStatsBytes: 0,
        lastStatsTs: 0,
        lastJitterDelaySum: 0,
        lastJitterEmitted: 0,
        lastVideoPacketsLost: 0,
        lastVideoPacketsReceived: 0,
        appliedReceiverMode: null,
        lastIceRestartAt: 0,
        disconnectRecoveryTimer: null,
        reconnectTimer: null,
        reconnectAttempt: 0,
        toastTimer: null,
        localStream: null,
        senderPeers: new Map(),
        senderActive: false,
        resume: '',
        inviteExpires: 0,
        senderLastStatsBytes: 0,
        senderLastStatsTs: 0,
        shareCaps: detectShareCapabilities(),
        sharePrefs: loadShareConfig(),
      };

      function loadSavedPolicy() {
        try {
          const raw = localStorage.getItem(STORAGE_POLICY_KEY);
          if (raw) {
            const parsed = JSON.parse(raw);
            if (parsed && typeof parsed === 'object') {
              const p = {
                p2p: parsed.p2p !== false,
                udp: parsed.udp !== false,
                tcp: parsed.tcp !== false,
              };
              if (p.p2p || p.udp || p.tcp) return p;
            }
          }
        } catch {}
        return { p2p: true, udp: true, tcp: true };
      }

      function savePolicy() {
        try {
          localStorage.setItem(STORAGE_POLICY_KEY, JSON.stringify(state.policy));
        } catch {}
      }

      function renderPolicyButtons() {
        els.toggleP2p.setAttribute('aria-pressed', String(state.policy.p2p));
        els.toggleUdp.setAttribute('aria-pressed', String(state.policy.udp));
        els.toggleTcp.setAttribute('aria-pressed', String(state.policy.tcp));
      }

      function formatPolicySummary(p) {
        if (!p) return '未配置';
        const items = [];
        if (p.p2p) items.push('P2P');
        if (p.udp) items.push('服务器 UDP');
        if (p.tcp) items.push('TCP 兜底');
        return items.length ? items.join(' → ') : '全部关闭';
      }

      function getDefaultWsUrl() {
        if (window.location.host) {
          const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
          return `${proto}//${window.location.host}/ws`;
        }
        return 'wss://cast.example.com/ws';
      }

      function loadShareConfig() {
        const defaults = { res: '720p', fps: 30, codec: 'h264', audio: true };
        try {
          const raw = localStorage.getItem(STORAGE_SHARE_CONFIG_KEY);
          if (raw) {
            const parsed = JSON.parse(raw);
            if (parsed && typeof parsed === 'object') {
              return {
                res: ['native', '1080p', '720p', '480p'].includes(parsed.res) ? parsed.res : defaults.res,
                fps: [15, 30, 60].includes(Number(parsed.fps)) ? Number(parsed.fps) : defaults.fps,
                codec: ['h264', 'vp9', 'vp8', 'av1'].includes(parsed.codec) ? parsed.codec : defaults.codec,
                audio: typeof parsed.audio === 'boolean' ? parsed.audio : defaults.audio,
              };
            }
          }
        } catch {}
        return defaults;
      }

      function saveShareConfig() {
        try {
          localStorage.setItem(STORAGE_SHARE_CONFIG_KEY, JSON.stringify(state.sharePrefs));
        } catch {}
      }

      function detectShareCapabilities() {
        const ua = navigator.userAgent || '';
        const isCoarsePointer = Boolean(window.matchMedia && window.matchMedia('(pointer: coarse)').matches);
        const isMobileDevice = /Android|iPhone|iPad|iPod|Mobile|HarmonyOS/i.test(ua)
          || (navigator.maxTouchPoints > 1 && isCoarsePointer);

        const hasRtc = typeof window.RTCPeerConnection === 'function';
        const isSecure = Boolean(window.isSecureContext);
        const hasDisplayMedia = Boolean(navigator.mediaDevices && typeof navigator.mediaDevices.getDisplayMedia === 'function');
        const showShareEntry = !isMobileDevice && (hasDisplayMedia || !isSecure);
        const canShare = !isMobileDevice && isSecure && hasDisplayMedia && hasRtc;

        let reason = '';
        if (isMobileDevice) {
          reason = '手机端浏览器不支持网页共享屏幕，请使用 Android PhoneCast App 进行投屏。';
        } else if (!isSecure) {
          reason = '屏幕共享需要 HTTPS 或 localhost 安全上下文，当前页面为非加密 HTTP，已禁用共享入口。';
        } else if (!hasDisplayMedia) {
          reason = '当前浏览器不支持桌面屏幕采集 (getDisplayMedia)，请使用桌面版 Chrome / Edge / Firefox。';
        } else if (!hasRtc) {
          reason = '当前浏览器不支持 WebRTC (RTCPeerConnection)，无法进行屏幕推流。';
        }

        const codecMap = {
          h264: { key: 'h264', label: 'H.264', rtpMime: 'video/h264', recorderMime: 'video/webm;codecs=h264', supported: false },
          vp9: { key: 'vp9', label: 'VP9', rtpMime: 'video/vp9', recorderMime: 'video/webm;codecs=vp9', supported: false },
          vp8: { key: 'vp8', label: 'VP8', rtpMime: 'video/vp8', recorderMime: 'video/webm;codecs=vp8', supported: false },
          av1: { key: 'av1', label: 'AV1', rtpMime: 'video/av1', recorderMime: 'video/webm;codecs=av1', supported: false },
        };

        const rtpCaps = (typeof RTCRtpSender !== 'undefined' && typeof RTCRtpSender.getCapabilities === 'function')
          ? RTCRtpSender.getCapabilities('video')
          : null;

        if (rtpCaps && Array.isArray(rtpCaps.codecs) && rtpCaps.codecs.length > 0) {
          for (const item of rtpCaps.codecs) {
            const mime = String(item.mimeType || '').toLowerCase();
            if (mime === 'video/h264') codecMap.h264.supported = true;
            else if (mime === 'video/vp9') codecMap.vp9.supported = true;
            else if (mime === 'video/vp8') codecMap.vp8.supported = true;
            else if (mime === 'video/av1' || mime === 'video/av1x') codecMap.av1.supported = true;
          }
        } else if (typeof MediaRecorder !== 'undefined' && typeof MediaRecorder.isTypeSupported === 'function') {
          for (const c of Object.values(codecMap)) {
            try {
              c.supported = MediaRecorder.isTypeSupported(c.recorderMime);
            } catch {
              c.supported = false;
            }
          }
        } else if (hasRtc) {
          codecMap.h264.supported = true;
          codecMap.vp8.supported = true;
        }

        const isFirefox = /Firefox\//i.test(ua);
        const isSafariOnly = /Safari\//i.test(ua) && !/(Chrome|Chromium|Edg|OPR|Brave)/i.test(ua);
        const audioCaps = (typeof RTCRtpSender !== 'undefined' && typeof RTCRtpSender.getCapabilities === 'function')
          ? RTCRtpSender.getCapabilities('audio')
          : null;
        const hasAudioSendCap = !audioCaps || !Array.isArray(audioCaps.codecs) || audioCaps.codecs.length > 0;
        const canShareAudio = canShare && !isMobileDevice && !isFirefox && !isSafariOnly && hasAudioSendCap;

        return {
          showShareEntry,
          canShare,
          isMobileDevice,
          isSecure,
          hasDisplayMedia,
          reason,
          codecs: codecMap,
          canShareAudio,
        };
      }

      function initShareControlsFromCapabilities() {
        const caps = state.shareCaps;
        els.modeBar.hidden = !caps.showShareEntry;
        els.shareResSelect.value = state.sharePrefs.res;
        els.shareFpsSelect.value = String(state.sharePrefs.fps);

        const codecOrder = ['h264', 'vp9', 'vp8', 'av1'];
        let firstSupported = null;
        Array.from(els.shareCodecSelect.options).forEach((opt) => {
          const info = caps.codecs[opt.value];
          if (!info) return;
          if (info.supported) {
            opt.disabled = false;
            opt.textContent = info.label + (opt.value === 'h264' ? ' (硬件加速优先)' : '');
            if (!firstSupported) firstSupported = opt.value;
          } else {
            opt.disabled = true;
            opt.textContent = `${info.label}（不支持）`;
          }
        });

        const preferred = caps.codecs[state.sharePrefs.codec]?.supported
          ? state.sharePrefs.codec
          : (firstSupported || 'h264');
        state.sharePrefs.codec = preferred;
        els.shareCodecSelect.value = preferred;

        if (!caps.canShareAudio) {
          els.shareAudioToggle.checked = false;
          els.shareAudioToggle.disabled = true;
          els.shareAudioBox.classList.add('is-disabled');
          els.shareAudioHint.textContent = caps.canShare
            ? '当前浏览器不支持共享系统音频'
            : '当前环境不可采集音频';
        } else {
          els.shareAudioToggle.disabled = false;
          els.shareAudioBox.classList.remove('is-disabled');
          els.shareAudioToggle.checked = state.sharePrefs.audio;
          els.shareAudioHint.textContent = '共享屏幕/标签页时采集声音（弹窗需勾选）';
        }
        saveShareConfig();

        for (const key of codecOrder) {
          if (caps.codecs[key]?.supported) break;
        }
      }

      function generateRandomRoomCode() {
        const chars = 'abcdefghjkmnpqrstuvwxyz23456789';
        let suffix = '';
        for (let i = 0; i < 4; i++) {
          suffix += chars[Math.floor(Math.random() * chars.length)];
        }
        return `cast-${suffix}`;
      }

      function normalizeWsEndpoint(rawUrl, roomId, role = 'viewer', extraParams = null) {
        let trimmed = rawUrl.trim();
        if (!trimmed) {
          throw new Error('请输入中转节点 WebSocket 地址');
        }
        if (/^https:\/\//i.test(trimmed)) {
          trimmed = 'wss://' + trimmed.slice('https://'.length);
        } else if (/^http:\/\//i.test(trimmed)) {
          trimmed = 'ws://' + trimmed.slice('http://'.length);
        } else if (!/^wss?:\/\//i.test(trimmed)) {
          const proto = window.location.protocol === 'http:' ? 'ws://' : 'wss://';
          trimmed = proto + trimmed;
        }
        const url = new URL(trimmed);
        if (url.username || url.password || url.search || url.hash) {
          throw new Error('请输入节点地址，请勿包含账号、查询参数或邀请链接');
        }
        if (window.location.protocol === 'https:' && url.protocol === 'ws:') {
          throw new Error('当前页面为 HTTPS 安全上下文，请使用 wss:// 地址连接中转节点');
        }
        if (!url.pathname || url.pathname === '/') {
          url.pathname = '/ws';
        }
        url.searchParams.set('role', role);
        url.searchParams.set('room', roomId);
        url.searchParams.set('p2p', state.policy.p2p ? '1' : '0');
        url.searchParams.set('udp', state.policy.udp ? '1' : '0');
        url.searchParams.set('tcp', state.policy.tcp ? '1' : '0');
        if (extraParams && typeof extraParams === 'object') {
          for (const [k, v] of Object.entries(extraParams)) {
            url.searchParams.set(k, String(v));
          }
        }
        return url.toString();
      }

      function showToast(msg) {
        els.toast.textContent = msg;
        els.toast.classList.add('is-visible');
        clearTimeout(state.toastTimer);
        state.toastTimer = setTimeout(() => {
          els.toast.classList.remove('is-visible');
        }, 2600);
      }

      function setChipStyle(chipEl, variant, textEl, text) {
        chipEl.classList.remove('is-success', 'is-warning', 'is-error', 'is-tonal');
        if (variant) {
          chipEl.classList.add(variant);
        }
        textEl.textContent = text;
      }

      function setOverlay(visible, title, subtitle) {
        if (visible) {
          els.overlayTitle.textContent = title;
          els.overlaySubtitle.textContent = subtitle;
          els.stageOverlay.classList.remove('is-hidden');
        } else {
          els.stageOverlay.classList.add('is-hidden');
        }
      }

      function updateControlsUI(isActive) {
        const isShare = state.mode === 'share';
        els.nodeUrlInput.disabled = isActive;
        els.roomIdInput.disabled = isActive;
        els.accessInput.disabled = isActive;
        els.randomRoomBtn.disabled = isActive;
        els.keyframeBtn.disabled = isShare || !state.connected;

        if (isShare) {
          els.shareResSelect.disabled = isActive;
          els.shareFpsSelect.disabled = isActive;
          els.shareCodecSelect.disabled = isActive;
          els.shareAudioToggle.disabled = isActive || !state.shareCaps.canShareAudio;
          els.shareAudioBox.classList.toggle('is-disabled', isActive || !state.shareCaps.canShareAudio);
        }

        if (isActive) {
          els.toggleConnectBtn.disabled = false;
          els.toggleConnectBtn.classList.remove('btn-filled');
          els.toggleConnectBtn.classList.add('btn-danger');
          els.connectBtnText.textContent = isShare ? '停止共享' : '断开连接';
          els.connectBtnIcon.innerHTML = '<path d="M6 6h12v12H6z"/>';
        } else {
          els.toggleConnectBtn.disabled = isShare && !state.shareCaps.canShare;
          els.toggleConnectBtn.classList.remove('btn-danger');
          els.toggleConnectBtn.classList.add('btn-filled');
          els.connectBtnText.textContent = isShare ? '开始共享屏幕' : '连接房间';
          els.connectBtnIcon.innerHTML = isShare
            ? '<path d="M20 18c1.1 0 1.99-.9 1.99-2L22 6c0-1.11-.9-2-2-2H4c-1.11 0-2 .89-2 2v10c0 1.1.89 2 2 2H0v2h24v-2h-4zM4 6h16v10H4V6z"/>'
            : '<path d="M8 5v14l11-7z"/>';
        }
      }

      function updateAudioButtonUI() {
        if (!els.stageAudioBtn || !els.stageAudioLabel) return;
        const showMuted = state.audioMuted || state.autoplayBlockedAudio || els.player.muted;
        els.stageAudioBtn.classList.toggle('is-muted', showMuted);
        els.stageAudioBtn.setAttribute('aria-pressed', String(!showMuted));
        if (state.audioMuted) {
          els.stageAudioLabel.textContent = '已静音';
        } else if (state.autoplayBlockedAudio || els.player.muted) {
          els.stageAudioLabel.textContent = '点此开声';
        } else {
          els.stageAudioLabel.textContent = '声音';
        }
      }

      function tryPlayVideo(fromUserGesture = false) {
        const video = els.player;
        if (!video || !video.srcObject) return;
        if (fromUserGesture) {
          state.autoplayBlockedAudio = false;
        }
        video.muted = state.audioMuted || state.autoplayBlockedAudio;
        const playPromise = video.play();
        if (playPromise && typeof playPromise.catch === 'function') {
          playPromise.catch(() => {
            if (!video.muted) {
              // Retry muted if autoplay blocks unmuted playback.
              state.autoplayBlockedAudio = true;
              video.muted = true;
              updateAudioButtonUI();
              video.play().catch(() => {});
            }
          });
        }
        updateAudioButtonUI();
      }

      function toggleAudioMute() {
        if (state.autoplayBlockedAudio) {
          state.autoplayBlockedAudio = false;
          state.audioMuted = false;
          tryPlayVideo(true);
          showToast('声音已开启');
          return;
        }
        state.audioMuted = !state.audioMuted;
        els.player.muted = state.audioMuted;
        if (!state.audioMuted) {
          tryPlayVideo(true);
        }
        updateAudioButtonUI();
        showToast(state.audioMuted ? '已静音' : '声音已开启');
      }

      function updateStageAspectLayout(w, h) {
        if (!w || !h) return;
        state.videoWidth = w;
        state.videoHeight = h;
        const isLandscape = w > h;
        els.stageViewport.classList.toggle('is-landscape', isLandscape);

        const ratioStr = `${w} / ${h}`;
        els.player.style.aspectRatio = ratioStr;

        const container = els.stageMedia || els.stageViewport;
        const rect = container.getBoundingClientRect();
        const style = window.getComputedStyle(container);
        const padX = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
        const padY = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
        const availW = Math.max(1, rect.width - padX);
        const availH = Math.max(1, rect.height - padY);
        const fitWidth = (w / h) > (availW / availH);
        els.player.classList.toggle('fit-width', fitWidth);
      }

      if (typeof window.ResizeObserver === 'function' && els.stageMedia) {
        const ro = new window.ResizeObserver(() => {
          if (state.videoWidth > 0 && state.videoHeight > 0) {
            updateStageAspectLayout(state.videoWidth, state.videoHeight);
          }
        });
        ro.observe(els.stageMedia);
      }

      function sendSignal(obj) {
        if (state.ws && state.ws.readyState === WebSocket.OPEN) {
          try {
            state.ws.send(JSON.stringify(obj));
            return true;
          } catch {
            return false;
          }
        }
        return false;
      }

      function enhanceOpusStereoSdp(sdp) {
        if (!sdp) return sdp;
        const lines = sdp.split('\r\n');
        let opusPt = null;
        for (const line of lines) {
          const m = line.match(/^a=rtpmap:(\d+)\s+opus\/48000\/2/i);
          if (m) {
            opusPt = m[1];
            break;
          }
        }
        if (!opusPt) return sdp;
        let updated = false;
        const out = lines.map((line) => {
          if (line.startsWith(`a=fmtp:${opusPt} `)) {
            updated = true;
            let next = line;
            if (!/stereo=1/i.test(next)) next += ';stereo=1';
            if (!/sprop-stereo=1/i.test(next)) next += ';sprop-stereo=1';
            if (!/maxaveragebitrate=/i.test(next)) next += ';maxaveragebitrate=128000';
            if (!/useinbandfec=/i.test(next)) next += ';useinbandfec=1';
            return next;
          }
          return line;
        });
        if (!updated) {
          const idx = out.findIndex((l) => l.startsWith(`a=rtpmap:${opusPt} `));
          if (idx >= 0) {
            out.splice(idx + 1, 0, `a=fmtp:${opusPt} minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1;maxaveragebitrate=128000`);
          }
        }
        return out.join('\r\n');
      }

      function applyAdaptiveReceiverBuffer(pc, isP2pUdp, rttMs) {
        if (!pc || typeof pc.getReceivers !== 'function') return;
        const useTightLowLatency = Boolean(isP2pUdp && rttMs !== null && rttMs < 30);
        const nextMode = useTightLowLatency ? 'p2p-low' : 'adaptive';
        if (state.appliedReceiverMode === nextMode) return;
        state.appliedReceiverMode = nextMode;

        for (const receiver of pc.getReceivers()) {
          try {
            if ('jitterBufferTarget' in receiver) {
              receiver.jitterBufferTarget = useTightLowLatency ? 40 : null;
            }
          } catch {}
          try {
            if ('playoutDelayHint' in receiver) {
              receiver.playoutDelayHint = useTightLowLatency ? 0.04 : null;
            }
          } catch {}
        }
      }

      function clearDisconnectRecoveryTimer() {
        if (state.disconnectRecoveryTimer) {
          clearTimeout(state.disconnectRecoveryTimer);
          state.disconnectRecoveryTimer = null;
        }
      }

      function destroyPeerConnection(clearVideo = true) {
        clearDisconnectRecoveryTimer();
        state.sessionId = null;
        state.effectivePolicy = null;
        state.pendingRemoteIce = [];
        state.remoteDescSet = false;
        state.hasVideoFrame = false;
        state.lastStatsBytes = 0;
        state.lastStatsTs = 0;
        state.lastJitterDelaySum = 0;
        state.lastJitterEmitted = 0;
        state.lastVideoPacketsLost = 0;
        state.lastVideoPacketsReceived = 0;
        state.appliedReceiverMode = null;

        if (state.pc) {
          const oldPc = state.pc;
          state.pc = null;
          oldPc.ontrack = null;
          oldPc.onicecandidate = null;
          oldPc.oniceconnectionstatechange = null;
          oldPc.onconnectionstatechange = null;
          try {
            oldPc.close();
          } catch {}
        }

        if (clearVideo) {
          state.remoteStream = null;
          state.videoWidth = 0;
          state.videoHeight = 0;
          els.stageViewport.classList.remove('is-landscape');
          els.player.classList.remove('fit-width');
          els.player.style.aspectRatio = '';
          els.player.srcObject = null;
          els.metaResolution.textContent = '分辨率：--';
          els.metaDelay.textContent = '链路指标：--';
          els.chipBitrateText.textContent = '0.0 KB/s';
        }
      }

      function requestStreamRestart(reason) {
        const now = Date.now();
        if (now - state.lastIceRestartAt < 6000) return;
        state.lastIceRestartAt = now;
        if (sendSignal({ type: 'request_restart', reason: reason || 'manual' })) {
          setChipStyle(els.chipTransport, 'is-warning', els.chipTransportText, '重新协商链路...');
        }
      }

      function startWebRtcSession(msg) {
        destroyPeerConnection(true);
        state.sessionId = msg.sessionId;
        state.effectivePolicy = msg.effectivePolicy || { p2p: true, udp: true, tcp: true };
        if (msg.meta) {
          state.streamMeta = { ...state.streamMeta, ...msg.meta };
        }

        const iceConfig = msg.iceConfig || { iceServers: [], iceTransportPolicy: 'all' };
        const rtcConfig = {
          iceServers: Array.isArray(iceConfig.iceServers) ? iceConfig.iceServers : [],
          iceTransportPolicy: iceConfig.iceTransportPolicy === 'relay' ? 'relay' : 'all',
          iceCandidatePoolSize: 4,
          bundlePolicy: 'max-bundle',
          rtcpMuxPolicy: 'require',
        };

        const policyText = formatPolicySummary(state.effectivePolicy);
        setChipStyle(els.chipTransport, 'is-warning', els.chipTransportText, '协商链路中...');
        setOverlay(true, '正在建立 WebRTC 低延迟通道', `生效策略：${policyText}`);

        let pc;
        try {
          pc = new RTCPeerConnection(rtcConfig);
        } catch (err) {
          setChipStyle(els.chipTransport, 'is-error', els.chipTransportText, 'WebRTC 初始化失败');
          setOverlay(true, '浏览器不支持当前 WebRTC 配置', err.message || String(err));
          return;
        }

        state.pc = pc;
        state.remoteStream = new MediaStream();
        els.player.hidden = false;
        els.canvasPlayer.hidden = true;
        els.player.srcObject = state.remoteStream;

        pc.ontrack = (event) => {
          if (state.pc !== pc) return;
          if (event.track) {
            state.remoteStream.addTrack(event.track);
          }
          // Let browser choose jitter buffer until route stats arrive.
          applyAdaptiveReceiverBuffer(pc, false, null);
          tryPlayVideo(false);
        };

        pc.onicecandidate = (event) => {
          if (state.pc !== pc || !state.sessionId) return;
          if (!event.candidate) return;
          const candStr = event.candidate.candidate || '';
          // Drop non-relay candidates when P2P is disabled.
          if (state.effectivePolicy && !state.effectivePolicy.p2p && candStr && !/\btyp\s+relay\b/i.test(candStr)) {
            return;
          }
          sendSignal({
            type: 'rtc_ice',
            sessionId: state.sessionId,
            candidate: {
              candidate: candStr,
              sdpMid: event.candidate.sdpMid,
              sdpMLineIndex: event.candidate.sdpMLineIndex,
            },
          });
        };

        pc.oniceconnectionstatechange = () => {
          if (state.pc !== pc) return;
          const st = pc.iceConnectionState;
          if (st === 'connected' || st === 'completed') {
            clearDisconnectRecoveryTimer();
            pollWebRtcStats();
          } else if (st === 'disconnected') {
            setChipStyle(els.chipTransport, 'is-warning', els.chipTransportText, '链路波动恢复中...');
            // Reset jitter buffer target on transient disconnect.
            applyAdaptiveReceiverBuffer(pc, false, null);
            clearDisconnectRecoveryTimer();
            // Give transient network drops 12s to recover before restarting ICE.
            state.disconnectRecoveryTimer = setTimeout(() => {
              if (state.pc === pc && (pc.iceConnectionState === 'disconnected' || pc.iceConnectionState === 'failed')) {
                requestStreamRestart('ice_disconnected');
              }
            }, 12000);
          } else if (st === 'failed') {
            clearDisconnectRecoveryTimer();
            applyAdaptiveReceiverBuffer(pc, false, null);
            setChipStyle(els.chipTransport, 'is-error', els.chipTransportText, '当前策略链路不可达');
            setOverlay(
              true,
              '当前允许的传输链路无法连通',
              `生效策略：${formatPolicySummary(state.effectivePolicy)}。如处于受限网络，请开启「服务器 UDP」或「TCP 兜底」后自动重连。`
            );
            state.disconnectRecoveryTimer = setTimeout(() => {
              if (state.pc === pc && pc.iceConnectionState === 'failed') {
                requestStreamRestart('ice_failed');
              }
            }, 4000);
          }
        };
      }

      async function handleRtcOffer(msg) {
        const pc = state.pc;
        if (!pc || msg.sessionId !== state.sessionId || !msg.sdp) return;
        try {
          await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });
          if (state.pc !== pc) return;
          state.remoteDescSet = true;

          while (state.pendingRemoteIce.length > 0) {
            const c = state.pendingRemoteIce.shift();
            try {
              await pc.addIceCandidate(c);
            } catch {}
          }

          const answer = await pc.createAnswer();
          if (state.pc !== pc) return;
          const enhancedSdp = enhanceOpusStereoSdp(answer.sdp);
          await pc.setLocalDescription({ type: 'answer', sdp: enhancedSdp });
          if (state.pc !== pc) return;

          applyAdaptiveReceiverBuffer(pc, false, null);
          sendSignal({
            type: 'rtc_answer',
            sessionId: state.sessionId,
            sdp: enhancedSdp,
          });
        } catch (err) {
          console.warn('[PhoneCast] handleRtcOffer failed:', err);
          setChipStyle(els.chipTransport, 'is-error', els.chipTransportText, '信令协商失败');
        }
      }

      async function handleRtcIce(msg) {
        const pc = state.pc;
        if (!pc || msg.sessionId !== state.sessionId || !msg.candidate) return;
        if (!state.remoteDescSet) {
          state.pendingRemoteIce.push(msg.candidate);
          return;
        }
        try {
          await pc.addIceCandidate(msg.candidate);
        } catch {}
      }

      function classifyTransportFromPair(pair, localCand, remoteCand) {
        if (!pair) return null;
        const localType = (localCand && localCand.candidateType) || '';
        const remoteType = (remoteCand && remoteCand.candidateType) || '';
        const localRelayProto = String((localCand && localCand.relayProtocol) || '').toLowerCase();
        const remoteRelayProto = String((remoteCand && remoteCand.relayProtocol) || '').toLowerCase();
        const localProto = String((localCand && localCand.protocol) || '').toLowerCase();

        const isRelayed = localType === 'relay' || remoteType === 'relay';
        if (!isRelayed && (localType || remoteType)) {
          const isTcp = localProto === 'tcp';
          return {
            variant: 'is-success',
            label: isTcp ? 'P2P TCP 直连' : 'P2P UDP 直连',
            isP2pUdp: !isTcp,
          };
        }

        if (localRelayProto === 'tls' || localRelayProto === 'tcp' || remoteRelayProto === 'tls' || remoteRelayProto === 'tcp') {
          return { variant: 'is-warning', label: 'TCP (TLS) 兜底', isP2pUdp: false };
        }
        if (localRelayProto === 'udp' || remoteRelayProto === 'udp') {
          return { variant: 'is-tonal', label: '服务器 UDP 中转', isP2pUdp: false };
        }
        // Infer transport from policy when browser omits relayProtocol.
        if (isRelayed && state.effectivePolicy && !state.effectivePolicy.udp && state.effectivePolicy.tcp) {
          return { variant: 'is-warning', label: 'TCP (TLS) 兜底', isP2pUdp: false };
        }
        if (isRelayed && state.effectivePolicy?.udp && !state.effectivePolicy.tcp) {
          return { variant: 'is-tonal', label: '服务器 UDP 中转', isP2pUdp: false };
        }
        return { variant: 'is-tonal', label: isRelayed ? '中继协议未知' : '链路未知', isP2pUdp: false };
      }

      async function pollWebRtcStats() {
        const pc = state.pc;
        if (!pc || pc.signalingState === 'closed') return;
        try {
          const stats = await pc.getStats();
          if (state.pc !== pc) return;

          let totalBytes = 0;
          let fps = 0;
          let width = 0;
          let height = 0;
          let codecName = '';
          let jitterSum = 0;
          let jitterCount = 0;
          let videoPacketsLost = 0;
          let videoPacketsReceived = 0;
          let hasVideoPacketStats = false;
          let selectedPair = null;
          let transportSelectedId = null;

          stats.forEach((report) => {
            if (report.type === 'transport' && report.selectedCandidatePairId) {
              transportSelectedId = report.selectedCandidatePairId;
            }
          });

          stats.forEach((report) => {
            if (report.type === 'inbound-rtp') {
              totalBytes += Number(report.bytesReceived || 0);
              if (report.kind === 'video') {
                if (typeof report.framesPerSecond === 'number') {
                  fps = Math.round(report.framesPerSecond);
                }
                if (report.frameWidth && report.frameHeight) {
                  width = report.frameWidth;
                  height = report.frameHeight;
                }
                if (typeof report.jitterBufferDelay === 'number' && typeof report.jitterBufferEmittedCount === 'number') {
                  jitterSum = report.jitterBufferDelay;
                  jitterCount = report.jitterBufferEmittedCount;
                }
                if (typeof report.packetsReceived === 'number') {
                  videoPacketsReceived = report.packetsReceived;
                  videoPacketsLost = typeof report.packetsLost === 'number' ? Math.max(0, report.packetsLost) : 0;
                  hasVideoPacketStats = true;
                }
                if (report.codecId && stats.has(report.codecId)) {
                  const c = stats.get(report.codecId);
                  if (c && c.mimeType) {
                    codecName = c.mimeType.replace(/^video\//i, '').toUpperCase();
                  }
                }
              }
            } else if (report.type === 'candidate-pair') {
              if (transportSelectedId && report.id === transportSelectedId) {
                selectedPair = report;
              } else if (!selectedPair && report.nominated && report.state === 'succeeded') {
                selectedPair = report;
              }
            }
          });

          const now = performance.now();
          if (state.lastStatsTs > 0 && now > state.lastStatsTs && totalBytes >= state.lastStatsBytes) {
            const dtSec = (now - state.lastStatsTs) / 1000;
            const kbps = (totalBytes - state.lastStatsBytes) / 1024 / dtSec;
            els.chipBitrateText.textContent = `${kbps.toFixed(1)} KB/s`;
          }
          state.lastStatsBytes = totalBytes;
          state.lastStatsTs = now;

          let jitterMs = null;
          if (jitterCount > state.lastJitterEmitted && jitterSum >= state.lastJitterDelaySum) {
            jitterMs = Math.round(((jitterSum - state.lastJitterDelaySum) / (jitterCount - state.lastJitterEmitted)) * 1000);
          }
          state.lastJitterDelaySum = jitterSum;
          state.lastJitterEmitted = jitterCount;

          let lossPct = null;
          if (hasVideoPacketStats) {
            if (state.lastVideoPacketsReceived > 0 && videoPacketsReceived >= state.lastVideoPacketsReceived) {
              const dRecv = videoPacketsReceived - state.lastVideoPacketsReceived;
              const dLost = Math.max(0, videoPacketsLost - state.lastVideoPacketsLost);
              const dTotal = dRecv + dLost;
              if (dTotal > 0) {
                lossPct = (dLost / dTotal) * 100;
              }
            }
            state.lastVideoPacketsReceived = videoPacketsReceived;
            state.lastVideoPacketsLost = videoPacketsLost;
          }

          let rttMs = null;
          let isP2pUdp = false;
          if (selectedPair) {
            const localCand = stats.get(selectedPair.localCandidateId);
            const remoteCand = stats.get(selectedPair.remoteCandidateId);
            const route = classifyTransportFromPair(selectedPair, localCand, remoteCand);
            if (route) {
              isP2pUdp = Boolean(route.isP2pUdp);
              setChipStyle(els.chipTransport, route.variant, els.chipTransportText, route.label);
            }
            if (typeof selectedPair.currentRoundTripTime === 'number') {
              rttMs = Math.round(selectedPair.currentRoundTripTime * 1000);
            }
            applyAdaptiveReceiverBuffer(pc, isP2pUdp, rttMs);
          }

          if (width > 0 && height > 0) {
            els.metaResolution.textContent = `分辨率：${width} × ${height}`;
            if (width !== state.videoWidth || height !== state.videoHeight) {
              updateStageAspectLayout(width, height);
            }
          }

          const metrics = [];
          metrics.push(codecName || (state.streamMeta.codec === 'h265' ? 'H265' : 'H264'));
          if (fps > 0) metrics.push(`${fps} fps`);
          if (rttMs !== null) metrics.push(`RTT ${rttMs}ms`);
          if (jitterMs !== null) metrics.push(`缓冲 ${jitterMs}ms`);
          if (lossPct !== null) metrics.push(`丢包 ${lossPct.toFixed(1)}%`);
          els.metaDelay.textContent = metrics.join(' · ');
        } catch {}
      }

      function handleStatusMessage(payload) {
        if (state.mode !== 'viewer') return;
        const senderOnline = Boolean(payload.senderOnline);
        const viewers = Number.isFinite(payload.viewers) ? payload.viewers : 0;
        if (payload.meta) {
          state.streamMeta = { ...state.streamMeta, ...payload.meta };
        }
        const sourceLabel = state.streamMeta.source === 'web' ? '电脑' : '手机';

        state.senderOnline = senderOnline;
        state.viewers = viewers;
        els.chipViewersText.textContent = `${viewers} 人观看`;

        if (senderOnline) {
          setChipStyle(els.chipSender, 'is-success', els.chipSenderText, `${sourceLabel}在线`);
          if (!state.hasVideoFrame && !state.pc) {
            setOverlay(true, `${sourceLabel}已上线`, '正在协商 WebRTC 低延迟通道...');
          }
        } else {
          setChipStyle(els.chipSender, 'is-warning', els.chipSenderText, '等待推流端上线');
          setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');
          destroyPeerConnection(true);
          setOverlay(
            true,
            '等待推流端开始共享',
            `已进入房间「${els.roomIdInput.value.trim()}」，请在手机 App 或共享端浏览器点击「开始共享」。`
          );
        }
      }

      function handlePolicyMismatch(msg) {
        destroyPeerConnection(true);
        setChipStyle(els.chipTransport, 'is-error', els.chipTransportText, '传输策略无交集');
        const senderDesc = formatPolicySummary(msg.senderPolicy);
        const viewerDesc = formatPolicySummary(msg.viewerPolicy);
        setOverlay(
          true,
          '两端传输开关无交集',
          `${msg.reason || '请调整传输开关'}（手机端：${senderDesc} ｜ 网页端：${viewerDesc}）`
        );
      }

      function destroyAllSenderPeers() {
        for (const [viewerId, entry] of state.senderPeers.entries()) {
          closeSenderPeer(viewerId, entry);
        }
        state.senderPeers.clear();
        state.senderLastStatsBytes = 0;
        state.senderLastStatsTs = 0;
      }

      function closeSenderPeer(viewerId, existingEntry = null) {
        const entry = existingEntry || state.senderPeers.get(viewerId);
        if (!entry) return;
        state.senderPeers.delete(viewerId);
        const pc = entry.pc;
        if (pc) {
          pc.onicecandidate = null;
          pc.oniceconnectionstatechange = null;
          pc.onconnectionstatechange = null;
          try {
            pc.close();
          } catch {}
        }
      }

      function getSenderMaxBitrate(resKey, fps) {
        const highFps = fps >= 60;
        switch (resKey) {
          case 'native':
            return highFps ? 6500000 : 5000000;
          case '1080p':
            return highFps ? 5500000 : 4200000;
          case '480p':
            return highFps ? 2000000 : 1400000;
          case '720p':
          default:
            return highFps ? 3800000 : 2800000;
        }
      }

      function applySenderCodecPreference(pc, codecKey) {
        if (!pc || typeof pc.getTransceivers !== 'function') return;
        if (typeof RTCRtpSender === 'undefined' || typeof RTCRtpSender.getCapabilities !== 'function') return;
        const caps = RTCRtpSender.getCapabilities('video');
        if (!caps || !Array.isArray(caps.codecs) || caps.codecs.length === 0) return;

        const videoTransceiver = pc.getTransceivers().find(
          (t) => t && t.sender && t.sender.track && t.sender.track.kind === 'video'
        );
        if (!videoTransceiver || typeof videoTransceiver.setCodecPreferences !== 'function') return;

        const targetMime = `video/${String(codecKey || 'h264').toLowerCase()}`;
        const preferred = [];
        const resilience = [];
        const others = [];
        for (const c of caps.codecs) {
          const mime = String(c.mimeType || '').toLowerCase();
          if (mime === targetMime || (codecKey === 'av1' && mime === 'video/av1x')) {
            preferred.push(c);
          } else if (mime === 'video/rtx' || mime === 'video/red' || mime === 'video/ulpfec') {
            resilience.push(c);
          } else {
            others.push(c);
          }
        }
        if (preferred.length > 0) {
          try {
            videoTransceiver.setCodecPreferences([...preferred, ...resilience, ...others]);
          } catch {}
        }
      }

      async function applySenderVideoParameters(videoSender, resKey, fps) {
        if (!videoSender || typeof videoSender.getParameters !== 'function') return;
        try {
          const params = videoSender.getParameters() || {};
          params.degradationPreference = 'maintain-framerate';
          if (!Array.isArray(params.encodings) || params.encodings.length === 0) {
            params.encodings = [{}];
          }
          params.encodings[0].maxFramerate = fps;
          params.encodings[0].maxBitrate = getSenderMaxBitrate(resKey, fps);
          await videoSender.setParameters(params);
        } catch {}
      }

      function buildCurrentShareMeta() {
        const videoTrack = state.localStream && state.localStream.getVideoTracks()[0];
        const audioTracks = state.localStream ? state.localStream.getAudioTracks() : [];
        const settings = (videoTrack && typeof videoTrack.getSettings === 'function')
          ? videoTrack.getSettings()
          : {};
        return {
          source: 'web',
          codec: state.sharePrefs.codec || 'h264',
          fps: Number(state.sharePrefs.fps) || 30,
          audio: audioTracks.length > 0,
          width: Number(settings.width) || 0,
          height: Number(settings.height) || 0,
        };
      }

      async function createSenderPeerForViewer(msg) {
        if (!state.localStream || !msg || !msg.viewerId || !msg.sessionId) return;
        const viewerId = msg.viewerId;
        const sessionId = msg.sessionId;
        const effectivePolicy = msg.effectivePolicy || state.policy;
        closeSenderPeer(viewerId);

        const iceConfig = msg.iceConfig || { iceServers: [], iceTransportPolicy: 'all' };
        const rtcConfig = {
          iceServers: Array.isArray(iceConfig.iceServers) ? iceConfig.iceServers : [],
          iceTransportPolicy: iceConfig.iceTransportPolicy === 'relay' ? 'relay' : 'all',
          iceCandidatePoolSize: 4,
          bundlePolicy: 'max-bundle',
          rtcpMuxPolicy: 'require',
        };

        let pc;
        try {
          pc = new RTCPeerConnection(rtcConfig);
        } catch (err) {
          showToast('创建 WebRTC 推流连接失败：' + (err.message || err));
          return;
        }

        let videoSender = null;
        for (const track of state.localStream.getTracks()) {
          const sender = pc.addTrack(track, state.localStream);
          if (track.kind === 'video') {
            videoSender = sender;
          }
        }

        const entry = {
          pc,
          viewerId,
          sessionId,
          effectivePolicy,
          videoSender,
          pendingRemoteIce: [],
          remoteDescSet: false,
        };
        state.senderPeers.set(viewerId, entry);

        applySenderCodecPreference(pc, state.sharePrefs.codec);
        await applySenderVideoParameters(videoSender, state.sharePrefs.res, state.sharePrefs.fps);

        pc.onicecandidate = (event) => {
          if (state.senderPeers.get(viewerId) !== entry) return;
          if (!event.candidate) return;
          const candStr = event.candidate.candidate || '';
          if (effectivePolicy && !effectivePolicy.p2p && candStr && !/\btyp\s+relay\b/i.test(candStr)) {
            return;
          }
          sendSignal({
            type: 'rtc_ice',
            viewerId,
            sessionId,
            candidate: {
              candidate: candStr,
              sdpMid: event.candidate.sdpMid,
              sdpMLineIndex: event.candidate.sdpMLineIndex,
            },
          });
        };

        pc.oniceconnectionstatechange = () => {
          if (state.senderPeers.get(viewerId) !== entry) return;
          const st = pc.iceConnectionState;
          if (st === 'connected' || st === 'completed') {
            pollSenderWebRtcStats();
          } else if (st === 'failed') {
            setChipStyle(els.chipTransport, 'is-error', els.chipTransportText, '部分观看端链路失败');
          }
        };

        try {
          const offer = await pc.createOffer();
          if (state.senderPeers.get(viewerId) !== entry) return;
          const enhancedSdp = enhanceOpusStereoSdp(offer.sdp);
          await pc.setLocalDescription({ type: 'offer', sdp: enhancedSdp });
          if (state.senderPeers.get(viewerId) !== entry) return;

          sendSignal({
            type: 'rtc_offer',
            viewerId,
            sessionId,
            sdp: enhancedSdp,
          });
        } catch (err) {
          console.warn('[PhoneCast] sender createOffer failed:', err);
        }
      }

      async function handleSenderAnswer(msg) {
        if (!msg || !msg.viewerId || !msg.sdp) return;
        const entry = state.senderPeers.get(msg.viewerId);
        if (!entry || entry.sessionId !== msg.sessionId) return;
        const pc = entry.pc;
        try {
          await pc.setRemoteDescription({ type: 'answer', sdp: msg.sdp });
          if (state.senderPeers.get(msg.viewerId) !== entry) return;
          entry.remoteDescSet = true;
          while (entry.pendingRemoteIce.length > 0) {
            const c = entry.pendingRemoteIce.shift();
            try {
              await pc.addIceCandidate(c);
            } catch {}
          }
          await applySenderVideoParameters(entry.videoSender, state.sharePrefs.res, state.sharePrefs.fps);
        } catch (err) {
          console.warn('[PhoneCast] handleSenderAnswer failed:', err);
        }
      }

      async function handleSenderIce(msg) {
        if (!msg || !msg.viewerId || !msg.candidate) return;
        const entry = state.senderPeers.get(msg.viewerId);
        if (!entry || entry.sessionId !== msg.sessionId) return;
        if (!entry.remoteDescSet) {
          entry.pendingRemoteIce.push(msg.candidate);
          return;
        }
        try {
          await entry.pc.addIceCandidate(msg.candidate);
        } catch {}
      }

      async function pollSenderWebRtcStats() {
        if (!state.senderActive) return;
        if (state.senderPeers.size === 0) {
          els.chipBitrateText.textContent = '0.0 KB/s';
          setChipStyle(els.chipTransport, null, els.chipTransportText, '等待观看端接入');
          const meta = buildCurrentShareMeta();
          const resText = meta.width && meta.height ? `${meta.width} × ${meta.height}` : '--';
          els.metaResolution.textContent = `预览：${resText}`;
          els.metaDelay.textContent = `${String(meta.codec).toUpperCase()} · ${meta.fps} fps${meta.audio ? ' · 含声音' : ' · 无声音'}`;
          return;
        }

        let totalBytesSent = 0;
        let activeFps = 0;
        let activeCodec = '';
        let bestRoute = null;
        let minRttMs = null;

        try {
          const peerStatsList = await Promise.all(
            Array.from(state.senderPeers.values()).map(async (entry) => {
              if (!entry.pc || entry.pc.signalingState === 'closed') return null;
              return { entry, stats: await entry.pc.getStats() };
            })
          );

          for (const item of peerStatsList) {
            if (!item || !item.stats) continue;
            const { entry, stats } = item;
            let transportSelectedId = null;
            let selectedPair = null;

            stats.forEach((r) => {
              if (r.type === 'transport' && r.selectedCandidatePairId) {
                transportSelectedId = r.selectedCandidatePairId;
              }
            });

            stats.forEach((r) => {
              if (r.type === 'outbound-rtp') {
                totalBytesSent += Number(r.bytesSent || 0);
                if (r.kind === 'video') {
                  if (typeof r.framesPerSecond === 'number' && r.framesPerSecond > activeFps) {
                    activeFps = Math.round(r.framesPerSecond);
                  }
                  if (!activeCodec && r.codecId && stats.has(r.codecId)) {
                    const c = stats.get(r.codecId);
                    if (c && c.mimeType) {
                      activeCodec = c.mimeType.replace(/^video\//i, '').toUpperCase();
                    }
                  }
                }
              } else if (r.type === 'candidate-pair') {
                if (transportSelectedId && r.id === transportSelectedId) {
                  selectedPair = r;
                } else if (!selectedPair && r.nominated && r.state === 'succeeded') {
                  selectedPair = r;
                }
              }
            });

            if (selectedPair) {
              const localCand = stats.get(selectedPair.localCandidateId);
              const remoteCand = stats.get(selectedPair.remoteCandidateId);
              const prevEff = state.effectivePolicy;
              state.effectivePolicy = entry.effectivePolicy;
              const route = classifyTransportFromPair(selectedPair, localCand, remoteCand);
              state.effectivePolicy = prevEff;
              if (route && !bestRoute) {
                bestRoute = route;
              }
              if (typeof selectedPair.currentRoundTripTime === 'number') {
                const rtt = Math.round(selectedPair.currentRoundTripTime * 1000);
                if (minRttMs === null || rtt < minRttMs) minRttMs = rtt;
              }
            }
          }

          const now = performance.now();
          if (state.senderLastStatsTs > 0 && now > state.senderLastStatsTs && totalBytesSent >= state.senderLastStatsBytes) {
            const dtSec = (now - state.senderLastStatsTs) / 1000;
            const kbps = (totalBytesSent - state.senderLastStatsBytes) / 1024 / dtSec;
            els.chipBitrateText.textContent = `↑ ${kbps.toFixed(1)} KB/s`;
          }
          state.senderLastStatsBytes = totalBytesSent;
          state.senderLastStatsTs = now;

          if (bestRoute) {
            setChipStyle(els.chipTransport, bestRoute.variant, els.chipTransportText, bestRoute.label);
          }

          const meta = buildCurrentShareMeta();
          const metrics = [];
          metrics.push(activeCodec || String(meta.codec).toUpperCase());
          metrics.push(`${activeFps > 0 ? activeFps : meta.fps} fps`);
          if (minRttMs !== null) metrics.push(`RTT ${minRttMs}ms`);
          metrics.push(meta.audio ? '含声音' : '无声音');
          els.metaDelay.textContent = metrics.join(' · ');
        } catch {}
      }

      function connectionError(code, host) {
        switch (code) {
          case 4001: return '房间已被占用，请更换房间号';
          case 4002: return '观看人数已达上限';
          case 4003: return host ? '开房密钥错误，请核对节点与密钥' : '邀请无效或已过期，请向房主索取新链接';
          case 4004: return host ? '房间已过期，请重新共享' : '共享已结束或邀请已重置';
          case 4029: return '连接过于频繁，请稍后再试';
          default: return '';
        }
      }

      function showInvitation(wsUrl, msg) {
        const url = new URL(wsUrl);
        url.protocol = url.protocol === 'wss:' ? 'https:' : 'http:';
        url.pathname = '/';
        url.search = new URLSearchParams({ room: url.searchParams.get('room'), autoconnect: '1' });
        url.hash = 'invite=' + msg.invite;
        state.inviteExpires = msg.expiresAt;
        els.inviteLabel.textContent = '观看邀请 · 有效至 ' + new Date(msg.expiresAt).toLocaleTimeString();
        els.inviteLink.value = url.href;
        els.invitation.hidden = false;
        els.accessField.hidden = true;
      }

      els.copyInvite.addEventListener('click', async () => {
        if (Date.now() >= state.inviteExpires) return showToast('邀请已过期，请重置邀请');
        try {
          await navigator.clipboard.writeText(els.inviteLink.value);
          showToast('已复制观看邀请');
        } catch {
          els.inviteLink.select();
          showToast('已选中链接，请手动复制');
        }
      });
      els.resetInvite.addEventListener('click', () => {
        if (state.connected && confirm('重置邀请会断开所有观众，并使旧链接失效。继续吗？')) {
          sendSignal({ type: 'rotate_invite' });
        }
      });

      function connectShareWebSocket(rawNodeUrl, roomId) {
        clearReconnectTimer();
        const wsUrl = normalizeWsEndpoint(rawNodeUrl, roomId, 'sender', { source: 'web' });

        setChipStyle(els.chipConn, 'is-warning', els.chipConnText, '信令连接中...');
        let ws;
        try {
          ws = new WebSocket(wsUrl);
        } catch (err) {
          showToast('无法建立 WebSocket 连接：' + err.message);
          stopScreenShare(false, '信令连接失败');
          return;
        }

        state.ws = ws;

        ws.onopen = () => {
          if (state.ws !== ws) return;
          sendSignal(state.resume
            ? { type: 'auth', resume: state.resume }
            : { type: 'auth', key: els.accessInput.value.trim() });
        };

        ws.onmessage = (event) => {
          if (state.ws !== ws || typeof event.data !== 'string') return;
          let msg;
          try {
            msg = JSON.parse(event.data);
          } catch {
            return;
          }
          if (!msg || typeof msg.type !== 'string') return;

          if (!state.connected && msg.type !== 'host_ready') {
            stopScreenShare(false, '节点不支持邀请鉴权，请升级服务端');
            return;
          }
          switch (msg.type) {
            case 'host_ready':
              state.resume = msg.resume;
              els.accessInput.value = '';
              showInvitation(wsUrl, msg);
              state.reconnectAttempt = 0;
              if (!state.connected) {
                state.connected = true;
                setChipStyle(els.chipConn, 'is-success', els.chipConnText, '节点已连接');
                setChipStyle(els.chipTransport, null, els.chipTransportText, '等待观看端接入');
                sendSignal({ type: 'hello', policy: state.policy, meta: buildCurrentShareMeta() });
              }
              break;
            case 'status': {
              const viewers = Number.isFinite(msg.viewers) ? msg.viewers : 0;
              state.viewers = viewers;
              els.chipViewersText.textContent = `${viewers} 人观看`;
              break;
            }
            case 'viewer_join':
              createSenderPeerForViewer(msg);
              break;
            case 'viewer_leave':
              closeSenderPeer(msg.viewerId);
              break;
            case 'rtc_answer':
              handleSenderAnswer(msg);
              break;
            case 'rtc_ice':
              handleSenderIce(msg);
              break;
            case 'error':
              showToast(msg.message || '服务端返回错误');
              break;
            default:
              break;
          }
        };

        ws.onerror = () => {
          if (state.ws !== ws) return;
          setChipStyle(els.chipConn, 'is-error', els.chipConnText, '信令连接出错');
        };

        ws.onclose = (ev) => {
          if (state.ws !== ws) return;
          state.ws = null;
          state.connected = false;
          destroyAllSenderPeers();

          const reason = connectionError(ev.code, true);
          if (reason) return stopScreenShare(false, reason);
          if (state.manualDisconnect || !state.localStream || state.mode !== 'share') {
            return;
          }

          state.reconnectAttempt += 1;
          const delayMs = Math.min(10000, 1000 * Math.pow(2, Math.min(state.reconnectAttempt - 1, 3)));
          setChipStyle(els.chipConn, 'is-warning', els.chipConnText, `信令重连 (${Math.round(delayMs / 1000)}s)`);
          setChipStyle(els.chipTransport, null, els.chipTransportText, '等待信令恢复');
          showToast(`信令连接中断 (${ev.code || '异常'})，${Math.round(delayMs / 1000)} 秒后自动重连...`);

          state.reconnectTimer = setTimeout(() => {
            if (!state.manualDisconnect && state.localStream && state.mode === 'share') {
              connectShareWebSocket(rawNodeUrl, roomId);
            }
          }, delayMs);
        };
      }

      async function startScreenShare() {
        if (!state.shareCaps.canShare) {
          showToast(state.shareCaps.reason || '当前环境不支持屏幕共享');
          return;
        }
        clearReconnectTimer();
        const rawNodeUrl = els.nodeUrlInput.value.trim();
        const roomId = els.roomIdInput.value.trim();

        if (!roomId) {
          showToast('请输入房间号');
          els.roomIdInput.focus();
          return;
        }

        if (!state.policy.p2p && !state.policy.udp && !state.policy.tcp) {
          showToast('请至少开启一种传输方式');
          return;
        }

        try {
          normalizeWsEndpoint(rawNodeUrl, roomId, 'sender', { source: 'web' });
        } catch (err) {
          showToast(err.message || '节点地址格式不正确');
          els.nodeUrlInput.focus();
          return;
        }

        state.sharePrefs = {
          res: els.shareResSelect.value,
          fps: Number(els.shareFpsSelect.value) || 30,
          codec: els.shareCodecSelect.value || 'h264',
          audio: Boolean(state.shareCaps.canShareAudio && els.shareAudioToggle.checked),
        };
        saveShareConfig();

        try {
          savedNode = rawNodeUrl;
          localStorage.setItem(STORAGE_NODE_KEY, rawNodeUrl);
          localStorage.setItem(STORAGE_ROOM_KEY, roomId);
        } catch {}

        const resConstraints = {
          native: {},
          '1080p': { width: { ideal: 1920, max: 1920 }, height: { ideal: 1080, max: 1080 } },
          '720p': { width: { ideal: 1280, max: 1280 }, height: { ideal: 720, max: 720 } },
          '480p': { width: { ideal: 854, max: 854 }, height: { ideal: 480, max: 480 } },
        };
        const videoConstraints = {
          ...(resConstraints[state.sharePrefs.res] || {}),
          frameRate: { ideal: state.sharePrefs.fps, max: state.sharePrefs.fps },
          cursor: 'always',
        };
        const wantAudio = state.sharePrefs.audio;
        const audioConstraints = wantAudio
          ? { echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 2 }
          : false;

        setChipStyle(els.chipSender, 'is-warning', els.chipSenderText, '选择共享窗口...');
        let stream;
        try {
          stream = await navigator.mediaDevices.getDisplayMedia({
            video: videoConstraints,
            audio: audioConstraints,
          });
        } catch (err) {
          setChipStyle(els.chipSender, null, els.chipSenderText, '本机未共享');
          if (err && (err.name === 'NotAllowedError' || err.name === 'AbortError')) {
            showToast('已取消屏幕共享授权');
          } else {
            showToast('无法采集屏幕：' + ((err && err.message) || err));
          }
          return;
        }

        const videoTrack = stream.getVideoTracks()[0];
        if (!videoTrack || state.mode !== 'share' || state.senderActive ||
            rawNodeUrl !== els.nodeUrlInput.value.trim() || roomId !== els.roomIdInput.value.trim()) {
          stream.getTracks().forEach((t) => t.stop());
          return;
        }

        if ('contentHint' in videoTrack) {
          try {
            videoTrack.contentHint = state.sharePrefs.fps >= 30 ? 'motion' : 'detail';
          } catch {}
        }

        const audioTracks = stream.getAudioTracks();
        if (wantAudio && audioTracks.length === 0) {
          showToast('未勾选共享音频，已降级为仅共享画面');
        }

        state.manualDisconnect = false;
        state.localStream = stream;
        state.senderActive = true;
        state.hasVideoFrame = false;

        videoTrack.onended = () => {
          if (state.localStream === stream) {
            stopScreenShare(false, '已停止屏幕共享');
          }
        };

        if (audioTracks[0]) {
          audioTracks[0].onended = () => {
            if (state.localStream === stream && state.connected) {
              sendSignal({ type: 'stream_meta', meta: buildCurrentShareMeta() });
            }
          };
        }

        els.player.hidden = false;
        els.canvasPlayer.hidden = true;
        els.player.muted = true;
        els.player.srcObject = stream;
        els.player.play().catch(() => {});

        updateControlsUI(true);
        setChipStyle(els.chipSender, 'is-success', els.chipSenderText, '正在共享屏幕');
        connectShareWebSocket(rawNodeUrl, roomId);
        pollSenderWebRtcStats();
      }

      function stopScreenShare(silent = false, reasonText = '已停止屏幕共享') {
        state.manualDisconnect = true;
        state.senderActive = false;
        state.resume = '';
        els.inviteLink.value = '';
        els.invitation.hidden = true;
        els.accessField.hidden = false;
        clearReconnectTimer();

        if (state.ws) {
          const closingWs = state.ws;
          state.ws = null;
          try {
            closingWs.close(1000, 'Sender stopped sharing');
          } catch {}
        }
        state.connected = false;
        destroyAllSenderPeers();

        if (state.localStream) {
          const oldStream = state.localStream;
          state.localStream = null;
          for (const track of oldStream.getTracks()) {
            track.onended = null;
            try {
              track.stop();
            } catch {}
          }
        }

        state.hasVideoFrame = false;
        state.videoWidth = 0;
        state.videoHeight = 0;
        els.stageViewport.classList.remove('is-landscape');
        els.player.classList.remove('fit-width');
        els.player.style.aspectRatio = '';
        els.player.srcObject = null;
        els.metaResolution.textContent = '分辨率：--';
        els.metaDelay.textContent = '链路指标：--';
        els.chipBitrateText.textContent = '0.0 KB/s';
        els.chipViewersText.textContent = '0 人观看';

        updateControlsUI(false);
        setChipStyle(els.chipConn, null, els.chipConnText, '节点未连接');
        setChipStyle(els.chipSender, null, els.chipSenderText, '本机未共享');
        setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');

        if (!silent && state.mode === 'share') {
          setOverlay(
            true,
            reasonText,
            '选择分辨率与编码后点击「开始共享屏幕」，然后复制邀请链接发给观众。'
          );
          showToast(reasonText);
        }
      }

      function switchMode(nextMode) {
        if (nextMode !== 'viewer' && nextMode !== 'share') return;
        if (nextMode === 'share' && !state.shareCaps.showShareEntry) return;
        if (state.mode === nextMode) return;

        if (state.mode === 'viewer') {
          disconnect(true);
        } else {
          stopScreenShare(true);
        }

        state.mode = nextMode;
        const isShare = nextMode === 'share';

        els.modeViewerBtn.setAttribute('aria-pressed', String(!isShare));
        els.modeShareBtn.setAttribute('aria-pressed', String(isShare));

        els.shareConfigPanel.hidden = !isShare;
        els.randomRoomBtn.hidden = !isShare;
        els.accessInput.value = '';
        els.nodeUrlInput.readOnly = !isShare;
        els.roomIdInput.readOnly = !isShare;
        els.nodeUrlInput.value = savedNode || getDefaultWsUrl();
        els.accessLabel.textContent = isShare ? '开房密钥' : '观看邀请';
        els.accessInput.placeholder = isShare ? '输入节点管理员提供的密钥' : '粘贴房主发来的邀请链接';
        els.keyframeBtn.hidden = isShare;
        els.stageAudioBtn.hidden = isShare;
        els.stageToolbarDivAudio.hidden = isShare;
        els.stageRefreshBtn.hidden = isShare;
        els.stageToolbarDivRefresh.hidden = isShare;
        els.shareUnsupportedBanner.hidden = !(isShare && !state.shareCaps.canShare);
        if (isShare && !state.shareCaps.canShare) {
          els.shareUnsupportedText.textContent = state.shareCaps.reason;
        }

        if (isShare) {
          els.modeHintText.textContent = '将本机屏幕与声音实时推流至当前房间';
          els.footerHint.innerHTML = '屏幕共享模式 · 本地静音预览 · 双击或按 <kbd>F</kbd> 全屏';
          setChipStyle(els.chipSender, null, els.chipSenderText, '本机未共享');
          setOverlay(
            true,
            '准备共享本机屏幕',
            state.shareCaps.canShare
              ? '确认房间号与画面参数后点击「开始共享屏幕」，观看端可在另一台设备同步观看。'
              : state.shareCaps.reason
          );
        } else {
          els.modeHintText.textContent = '接收手机或电脑的 WebRTC 实时画面与声音';
          els.footerHint.innerHTML = '仅观看模式 · 双击或按 <kbd>F</kbd> 全屏 · <kbd>M</kbd> 静音';
          setChipStyle(els.chipSender, null, els.chipSenderText, '手机离线');
          setOverlay(
            true,
            '准备就绪',
            '粘贴房主发来的邀请链接后点击「连接房间」。'
          );
        }

        updateControlsUI(false);
        updateAudioButtonUI();
      }

      function clearReconnectTimer() {
        if (state.reconnectTimer) {
          clearTimeout(state.reconnectTimer);
          state.reconnectTimer = null;
        }
      }

      function readInvitation(link) {
        const url = new URL(link);
        const room = url.searchParams.get('room');
        const invite = new URLSearchParams(url.hash.slice(1)).get('invite');
        if (!['https:', 'http:'].includes(url.protocol) || !room || !invite) {
          throw new Error('请粘贴完整的观看邀请链接');
        }
        els.nodeUrlInput.value = (url.protocol === 'https:' ? 'wss://' : 'ws://') + url.host + '/ws';
        els.roomIdInput.value = room;
        return invite;
      }

      function connect() {
        let invite;
        try {
          invite = readInvitation(els.accessInput.value.trim());
        } catch {
          showToast('请粘贴完整的观看邀请链接');
          els.accessInput.focus();
          return;
        }
        clearReconnectTimer();
        const rawNodeUrl = els.nodeUrlInput.value.trim();
        const roomId = els.roomIdInput.value.trim();

        if (!roomId) {
          showToast('请输入房间号');
          els.roomIdInput.focus();
          return;
        }

        if (!state.policy.p2p && !state.policy.udp && !state.policy.tcp) {
          showToast('请至少开启一种传输方式');
          return;
        }

        let wsUrl;
        try {
          wsUrl = normalizeWsEndpoint(rawNodeUrl, roomId);
        } catch (err) {
          showToast(err.message || '节点地址格式不正确');
          els.nodeUrlInput.focus();
          return;
        }

        state.manualDisconnect = false;
        state.autoplayBlockedAudio = false;
        updateControlsUI(true);
        setChipStyle(els.chipConn, 'is-warning', els.chipConnText, '正在连接...');
        setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');
        setOverlay(true, '正在连接信令节点', rawNodeUrl);

        let ws;
        try {
          ws = new WebSocket(wsUrl);
        } catch (err) {
          showToast('无法建立 WebSocket 连接：' + err.message);
          disconnect(true);
          return;
        }

        state.ws = ws;

        ws.onopen = () => {
          if (state.ws !== ws) return;
          sendSignal({ type: 'auth', invite });
        };

        ws.onmessage = (event) => {
          if (state.ws !== ws || typeof event.data !== 'string') return;
          let msg;
          try {
            msg = JSON.parse(event.data);
          } catch {
            return;
          }
          if (!msg || typeof msg.type !== 'string') return;

          switch (msg.type) {
            case 'welcome':
              state.connected = true;
              state.reconnectAttempt = 0;
              updateControlsUI(true);
              setChipStyle(els.chipConn, 'is-success', els.chipConnText, '节点已连接');
              sendSignal({ type: 'hello', policy: state.policy });
              state.viewerId = msg.viewerId || null;
              break;
            case 'status':
              handleStatusMessage(msg);
              break;
            case 'rtc_prepare':
              startWebRtcSession(msg);
              break;
            case 'rtc_offer':
              handleRtcOffer(msg);
              break;
            case 'rtc_ice':
              handleRtcIce(msg);
              break;
            case 'policy_mismatch':
              handlePolicyMismatch(msg);
              break;
            case 'error':
              showToast(msg.message || '服务端返回错误');
              break;
            default:
              break;
          }
        };

        ws.onerror = () => {
          if (state.ws !== ws) return;
          setChipStyle(els.chipConn, 'is-error', els.chipConnText, '连接出错');
        };

        ws.onclose = (ev) => {
          if (state.ws !== ws) return;
          state.ws = null;
          state.connected = false;
          state.senderOnline = false;
          els.keyframeBtn.disabled = true;
          destroyPeerConnection(true);

          const reason = connectionError(ev.code, false);
          if (reason) {
            disconnect(true);
            setOverlay(true, reason, '请使用有效的观看邀请重新连接。');
            showToast(reason);
            return;
          }
          if (state.manualDisconnect) {
            updateControlsUI(false);
            setChipStyle(els.chipConn, null, els.chipConnText, '节点未连接');
            setChipStyle(els.chipSender, null, els.chipSenderText, '手机离线');
            setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');
            els.chipViewersText.textContent = '0 人观看';
            setOverlay(true, '已断开连接', '点击「连接房间」重新开始观看。');
            return;
          }

          state.reconnectAttempt += 1;
          const delayMs = Math.min(10000, 1000 * Math.pow(2, Math.min(state.reconnectAttempt - 1, 3)));
          setChipStyle(els.chipConn, 'is-warning', els.chipConnText, `重连中 (${Math.round(delayMs / 1000)}s)`);
          setChipStyle(els.chipSender, null, els.chipSenderText, '手机离线');
          setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');
          setOverlay(
            true,
            '信令连接已中断，正在自动重连...',
            `关闭代码: ${ev.code || '异常断开'}，将在 ${Math.round(delayMs / 1000)} 秒后重试`
          );

          state.reconnectTimer = setTimeout(() => {
            if (!state.manualDisconnect) {
              connect();
            }
          }, delayMs);
        };
      }

      function disconnect(silent = false) {
        state.manualDisconnect = true;
        clearReconnectTimer();
        if (state.ws) {
          const closingWs = state.ws;
          state.ws = null;
          try {
            closingWs.close(1000, 'User disconnected');
          } catch {}
        }
        state.connected = false;
        state.senderOnline = false;
        destroyPeerConnection(true);
        updateControlsUI(false);
        setChipStyle(els.chipConn, null, els.chipConnText, '节点未连接');
        setChipStyle(els.chipSender, null, els.chipSenderText, '手机离线');
        setChipStyle(els.chipTransport, null, els.chipTransportText, '待协商链路');
        els.chipViewersText.textContent = '0 人观看';
        if (!silent) {
          setOverlay(true, '已断开连接', '点击「连接房间」重新开始观看。');
        }
      }

      function toggleTransportOption(key) {
        const nextVal = !state.policy[key];
        const candidate = { ...state.policy, [key]: nextVal };
        if (!candidate.p2p && !candidate.udp && !candidate.tcp) {
          showToast('请至少保留一种传输方式开启');
          return;
        }
        state.policy = candidate;
        savePolicy();
        renderPolicyButtons();
        if (state.connected) {
          sendSignal({ type: 'policy_update', policy: state.policy });
          showToast(`已切换策略：${formatPolicySummary(state.policy)}`);
        }
      }

      function toggleFullscreen() {
        if (!document.fullscreenElement) {
          els.stageViewport.requestFullscreen?.().catch(() => {
            showToast('当前浏览器不支持全屏模式');
          });
        } else {
          document.exitFullscreen?.().catch(() => {});
        }
      }

      const onVideoReady = () => {
        if (els.player.videoWidth > 0 && els.player.videoHeight > 0) {
          if (!state.hasVideoFrame) {
            state.hasVideoFrame = true;
            setOverlay(false, '', '');
          }
          els.metaResolution.textContent = `分辨率：${els.player.videoWidth} × ${els.player.videoHeight}`;
          updateStageAspectLayout(els.player.videoWidth, els.player.videoHeight);
        }
      };
      els.player.addEventListener('loadedmetadata', onVideoReady);
      els.player.addEventListener('loadeddata', onVideoReady);
      els.player.addEventListener('playing', onVideoReady);
      els.player.addEventListener('resize', onVideoReady);

      setInterval(() => {
        if (state.mode === 'viewer' && state.connected && state.pc) {
          pollWebRtcStats();
        } else if (state.mode === 'share' && state.senderActive) {
          pollSenderWebRtcStats();
        }
      }, 1000);

      els.modeViewerBtn.addEventListener('click', () => switchMode('viewer'));
      els.modeShareBtn.addEventListener('click', () => switchMode('share'));

      els.randomRoomBtn.addEventListener('click', () => {
        if (state.senderActive || state.ws) return;
        const code = generateRandomRoomCode();
        els.roomIdInput.value = code;
        try {
          localStorage.setItem(STORAGE_ROOM_KEY, code);
        } catch {}
        showToast(`已生成房间号：${code}`);
      });

      const persistSharePrefsFromInputs = () => {
        state.sharePrefs = {
          res: els.shareResSelect.value,
          fps: Number(els.shareFpsSelect.value) || 30,
          codec: els.shareCodecSelect.value || 'h264',
          audio: Boolean(state.shareCaps.canShareAudio && els.shareAudioToggle.checked),
        };
        saveShareConfig();
      };
      els.shareResSelect.addEventListener('change', persistSharePrefsFromInputs);
      els.shareFpsSelect.addEventListener('change', persistSharePrefsFromInputs);
      els.shareCodecSelect.addEventListener('change', persistSharePrefsFromInputs);
      els.shareAudioToggle.addEventListener('change', persistSharePrefsFromInputs);

      els.form.addEventListener('submit', (e) => {
        e.preventDefault();
        if (state.mode === 'share') {
          if (state.senderActive || state.ws || state.reconnectTimer) {
            stopScreenShare(false, '已停止屏幕共享');
          } else {
            startScreenShare();
          }
          return;
        }
        if (state.ws || state.reconnectTimer) {
          disconnect();
        } else {
          connect();
        }
      });

      els.toggleP2p.addEventListener('click', () => toggleTransportOption('p2p'));
      els.toggleUdp.addEventListener('click', () => toggleTransportOption('udp'));
      els.toggleTcp.addEventListener('click', () => toggleTransportOption('tcp'));

      const handleManualRefresh = () => {
        if (!state.connected) return;
        requestStreamRestart('manual_refresh');
        showToast('正在重新协商媒体链路...');
      };

      els.keyframeBtn.addEventListener('click', handleManualRefresh);
      els.stageRefreshBtn.addEventListener('click', handleManualRefresh);
      els.stageAudioBtn.addEventListener('click', toggleAudioMute);
      els.fullscreenBtn.addEventListener('click', toggleFullscreen);
      els.stageFullscreenBtn.addEventListener('click', toggleFullscreen);
      els.stageViewport.addEventListener('dblclick', (e) => {
        if (e.target && e.target.closest && e.target.closest('.stage-toolbar')) return;
        toggleFullscreen();
      });
      els.stageViewport.addEventListener('pointerdown', () => {
        if (state.connected && state.autoplayBlockedAudio) {
          tryPlayVideo(true);
        }
      });

      document.addEventListener('keydown', (e) => {
        const tag = (e.target && e.target.tagName) || '';
        if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
        if (e.key === 'f' || e.key === 'F') {
          toggleFullscreen();
        } else if ((e.key === 'm' || e.key === 'M') && state.mode === 'viewer') {
          toggleAudioMute();
        }
      });

      renderPolicyButtons();
      initShareControlsFromCapabilities();
      updateAudioButtonUI();

      const query = new URLSearchParams(window.location.search);
      let savedNode = (() => {
        try { return localStorage.getItem(STORAGE_NODE_KEY); } catch { return null; }
      })();
      const savedRoom = (() => {
        try { return localStorage.getItem(STORAGE_ROOM_KEY); } catch { return null; }
      })();

      els.nodeUrlInput.readOnly = true;
      els.roomIdInput.readOnly = true;
      els.nodeUrlInput.value = savedNode || getDefaultWsUrl();
      els.roomIdInput.value = query.get('room') || savedRoom || 'room1';
      els.accessInput.addEventListener('input', () => {
        if (state.mode !== 'viewer') return;
        try { readInvitation(els.accessInput.value.trim()); } catch { /* still typing */ }
      });
      els.nodeUrlInput.addEventListener('input', () => { els.accessInput.value = ''; });
      if (location.hash.startsWith('#invite=')) {
        els.accessInput.value = location.href;
        history.replaceState(null, '', location.pathname + location.search);
        if (query.get('autoconnect') === '1') connect();
      } else if (query.get('mode') === 'share' && state.shareCaps.showShareEntry) {
        switchMode('share');
      }
    })();
  </script>

  <script>
    // Auto-hide fullscreen stage controls when idle.
    (function () {
      'use strict';
      const vp = document.getElementById('stageViewport');
      const fsBtn = document.getElementById('fullscreenBtn');
      const stageFsBtn = document.getElementById('stageFullscreenBtn');
      if (!vp) return;
      let idleTimer = null;

      const wake = () => {
        vp.classList.remove('is-idle');
        clearTimeout(idleTimer);
        if (document.fullscreenElement === vp) {
          idleTimer = setTimeout(() => vp.classList.add('is-idle'), 2600);
        }
      };

      vp.addEventListener('mousemove', wake);
      vp.addEventListener('pointerdown', wake);
      vp.addEventListener('touchstart', wake, { passive: true });

      document.addEventListener('fullscreenchange', () => {
        const isFs = document.fullscreenElement === vp;
        if (fsBtn) fsBtn.setAttribute('aria-pressed', String(isFs));
        if (stageFsBtn) stageFsBtn.setAttribute('title', isFs ? '退出全屏 (F)' : '全屏 (F)');
        wake();
      });
    })();
  </script>
</body>
</html>
PHONECAST_INDEX_HTML_EOF

  log_info "正在按锁文件安装生产依赖..."
  (cd "${INSTALL_DIR}" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund)
  if ! id -u "${APP_USER}" >/dev/null 2>&1; then
    local nologin_bin
    nologin_bin="$(command -v nologin || echo /sbin/nologin)"
    useradd --system --no-create-home --shell "${nologin_bin}" "${APP_USER}"
  fi

  chmod -R 755 "${INSTALL_DIR}/acme-webroot"
  chown root:root "${INSTALL_DIR}" "${INSTALL_DIR}"/{server.js,package.json,package-lock.json}
  chown -R root:root "${INSTALL_DIR}"/{node_modules,public,acme-webroot}
  log_ok "应用文件与依赖安装完成"
}

sync_tls_certs() {
  local le_dir="/etc/letsencrypt/live/${DOMAIN}"
  if [[ ! -r "${le_dir}/fullchain.pem" || ! -r "${le_dir}/privkey.pem" ]]; then
    log_err "未找到 Let's Encrypt 证书文件: ${le_dir}"
    exit 1
  fi
  install -d -m 750 -o "${APP_USER}" -g "${APP_USER}" "${INSTALL_DIR}/certs"
  install -m 644 -o "${APP_USER}" -g "${APP_USER}" "${le_dir}/fullchain.pem" "${INSTALL_DIR}/certs/fullchain.pem"
  install -m 600 -o "${APP_USER}" -g "${APP_USER}" "${le_dir}/privkey.pem" "${INSTALL_DIR}/certs/privkey.pem"
}

setup_letsencrypt_cert() {
  log_info "正在为域名 ${DOMAIN} 申请/校验 Let's Encrypt 可信 SSL 证书..."

  # Free port 80 briefly for initial ACME HTTP-01 challenge.
  if systemctl is-active --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
    systemctl stop "${SERVICE_NAME}.service"
  fi

  local acme_pid=""
  cleanup_acme_server() {
    if [[ -n "${acme_pid}" ]] && kill -0 "${acme_pid}" 2>/dev/null; then
      kill "${acme_pid}" 2>/dev/null || true
      wait "${acme_pid}" 2>/dev/null || true
    fi
  }
  trap cleanup_acme_server EXIT

  # Temporary HTTP-01 responder on port 80.
  node -e '
    const http = require("http");
    const fs = require("fs");
    const path = require("path");
    const root = process.argv[1];
    const srv = http.createServer((req, res) => {
      const urlPath = (req.url || "/").split("?")[0];
      const prefix = "/.well-known/acme-challenge/";
      if (!urlPath.startsWith(prefix)) {
        res.writeHead(404);
        res.end("Not Found");
        return;
      }
      const token = urlPath.slice(prefix.length);
      if (!/^[A-Za-z0-9_-]{1,128}$/.test(token)) {
        res.writeHead(400);
        res.end("Bad Token");
        return;
      }
      fs.readFile(path.join(root, ".well-known", "acme-challenge", token), (err, data) => {
        if (err) {
          res.writeHead(404);
          res.end("Not Found");
          return;
        }
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(data);
      });
    });
    srv.on("error", (err) => {
      console.error("[ACME HTTP-01] Cannot bind port 80:", err.message);
      process.exit(2);
    });
    srv.listen(80, "0.0.0.0", () => console.log("[ACME HTTP-01] Listening on :80"));
  ' "${INSTALL_DIR}/acme-webroot" &
  acme_pid=$!

  sleep 1
  if ! kill -0 "${acme_pid}" 2>/dev/null; then
    log_err "无法绑定 80 端口（可能被 Nginx / Apache / Caddy 等进程占用）。请先释放 80 端口后再执行本脚本。"
    exit 1
  fi

  local certbot_args=(
    certonly
    --webroot
    -w "${INSTALL_DIR}/acme-webroot"
    -d "${DOMAIN}"
    --non-interactive
    --agree-tos
    --keep-until-expiring
  )
  if [[ -n "${EMAIL}" ]]; then
    certbot_args+=(--email "${EMAIL}")
  else
    certbot_args+=(--register-unsafely-without-email)
  fi

  if ! certbot "${certbot_args[@]}"; then
    log_err "Let's Encrypt 证书申请失败！请检查：1) 域名 ${DOMAIN} 已正确解析到本机公网 IP；2) 云安全组已放行 TCP 80 端口。"
    exit 1
  fi

  cleanup_acme_server
  trap - EXIT

  sync_tls_certs

  # Reload phone-cast and restart coturn when certs renew.
  mkdir -p "$(dirname "${DEPLOY_HOOK}")"
  cat <<DEPLOY_HOOK_EOF > "${DEPLOY_HOOK}"
#!/usr/bin/env bash
set -euo pipefail
LE_DIR="/etc/letsencrypt/live/${DOMAIN}"
if [[ -r "\${LE_DIR}/fullchain.pem" && -r "\${LE_DIR}/privkey.pem" ]]; then
  install -d -m 750 -o ${APP_USER} -g ${APP_USER} "${INSTALL_DIR}/certs"
  install -m 644 -o ${APP_USER} -g ${APP_USER} "\${LE_DIR}/fullchain.pem" "${INSTALL_DIR}/certs/fullchain.pem"
  install -m 600 -o ${APP_USER} -g ${APP_USER} "\${LE_DIR}/privkey.pem" "${INSTALL_DIR}/certs/privkey.pem"
  systemctl reload-or-restart ${SERVICE_NAME}.service
  if [[ -d /etc/turnserver/certs ]]; then
    turn_user="\$(stat -c %U /etc/turnserver/certs/privkey.pem)"
    install -m 644 -o "\${turn_user}" -g "\${turn_user}" "\${LE_DIR}/fullchain.pem" /etc/turnserver/certs/fullchain.pem
    install -m 600 -o "\${turn_user}" -g "\${turn_user}" "\${LE_DIR}/privkey.pem" /etc/turnserver/certs/privkey.pem
    systemctl restart coturn
  fi
fi
DEPLOY_HOOK_EOF
  chmod +x "${DEPLOY_HOOK}"

  # Enable certbot auto-renewal.
  if systemctl cat certbot.timer >/dev/null 2>&1; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
    log_ok "已启用 certbot.timer 自动续签"
  elif systemctl cat certbot-renew.timer >/dev/null 2>&1; then
    systemctl enable --now certbot-renew.timer >/dev/null 2>&1 || true
    log_ok "已启用 certbot-renew.timer 自动续签"
  else
    cat <<'CRON_EOF' > /etc/cron.d/phone-cast-certbot-renew
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
17 3,15 * * * root certbot renew --quiet
CRON_EOF
    chmod 644 /etc/cron.d/phone-cast-certbot-renew
    log_ok "已写入 /etc/cron.d/phone-cast-certbot-renew 自动续签计划任务"
  fi

  log_ok "Let's Encrypt 证书已部署，续签后 coturn 将重启"
}

create_systemd_service() {
  local node_bin kill_bin
  node_bin="$(command -v node)"
  kill_bin="$(type -P kill 2>/dev/null || echo /bin/kill)"

  log_info "正在创建并启动 systemd 服务: ${SERVICE_FILE}..."

  local env_lines="Environment=NODE_ENV=production
Environment=PHONECAST_HOST_KEY_FILE=${HOST_KEY_FILE}
Environment=PORT=${PORT}"

  if [[ "${MODE}" == "https" ]]; then
    env_lines="${env_lines}
Environment=TLS_CERT=${INSTALL_DIR}/certs/fullchain.pem
Environment=TLS_KEY=${INSTALL_DIR}/certs/privkey.pem
Environment=HTTP_REDIRECT_PORT=80
Environment=ACME_WEBROOT=${INSTALL_DIR}/acme-webroot
Environment=PUBLIC_DOMAIN=${DOMAIN}
Environment=TURN_HOST=${DOMAIN}
Environment=TURN_TLS_PORT=${PORT}
Environment=TURN_TLS_BACKUP_PORT=5349"
  fi
  if [[ -s "${INSTALL_DIR}/turn.secret" ]]; then
    env_lines="${env_lines}
Environment=TURN_SECRET_FILE=${INSTALL_DIR}/turn.secret
Environment=TURN_UDP_PORT=3478
Environment=TURN_INTERNAL_HOST=127.0.0.1
Environment=TURN_INTERNAL_TCP_PORT=3478"
  fi

  cat <<SERVICE_EOF > "${SERVICE_FILE}"
[Unit]
Description=PhoneCast Relay Server & Material 3 Web Viewer
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${INSTALL_DIR}
${env_lines}
ExecStart=${node_bin} ${INSTALL_DIR}/server.js
ExecReload=${kill_bin} -HUP \$MAINPID
Restart=always
RestartSec=3
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
SERVICE_EOF

  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}.service" >/dev/null
  systemctl restart "${SERVICE_NAME}.service"

  local ok=0
  for _ in 1 2 3 4 5; do
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
      ok=1
      break
    fi
    sleep 1
  done

  if [[ "${ok}" -ne 1 ]]; then
    log_err "${SERVICE_NAME}.service 启动失败，最近日志如下："
    journalctl -u "${SERVICE_NAME}.service" -n 30 --no-pager || true
    exit 1
  fi
  log_ok "systemd 服务已启动并设为开机自启"
}

verify_deployment() {
  if ! command -v turnutils_uclient >/dev/null || ! command -v timeout >/dev/null; then
    log_err "验证 TURN 需要 turnutils_uclient 和 timeout，请检查 coturn 和 coreutils 包"
    exit 1
  fi
  local base="http://127.0.0.1:${PORT}"
  local -a curl_options=()
  if [[ "${MODE}" == "https" ]]; then
    base="https://${DOMAIN}:${PORT}"
    curl_options+=(--resolve "${DOMAIN}:${PORT}:127.0.0.1")
  fi
  if ! curl -fsS --noproxy '*' --retry 5 --retry-connrefused --max-time 5 "${curl_options[@]}" "${base}/healthz" >/dev/null; then
    log_err "节点健康检查失败，请检查服务日志和证书"
    exit 1
  fi
  (
    cd "${INSTALL_DIR}"
    node - "${base}" "${HOST_KEY_FILE}" <<'CHECK_WS'
const fs = require('node:fs');
const crypto = require('node:crypto');
const WebSocket = require('ws');
const room = crypto.randomUUID();
const endpoint = process.argv[2].replace(/^http/, 'ws') + '/ws?role=sender&room=' + room;
const ws = new WebSocket(endpoint, {
  lookup: (_, options, callback) => callback(null, '127.0.0.1', 4),
  family: 4,
});
const timeout = setTimeout(() => ws.terminate(), 8000);
process.exitCode = 1;
ws.on('open', () => {
  const key = fs.readFileSync(process.argv[3], 'utf8').trim();
  ws.send(JSON.stringify({ type: 'auth', key }));
});
ws.once('message', data => {
  if (JSON.parse(data).type === 'host_ready') process.exitCode = 0;
  ws.close(1000);
});
ws.on('close', () => clearTimeout(timeout));
CHECK_WS
  ) || { log_err "WebSocket 开房验证失败"; exit 1; }
  log_ok "节点和开房鉴权检查通过"

  local username password
  username="$(( $(date +%s) + 60 )):check"
  password="$(node -e '
    const secret = require("fs").readFileSync(process.argv[1], "utf8").trim();
    console.log(require("crypto").createHmac("sha1", secret).update(process.argv[2]).digest("base64"));
  ' "${INSTALL_DIR}/turn.secret" "${username}")"
  check_turn_allocation 3478 "${username}" "${password}"
  if [[ "${MODE}" == "https" ]]; then
    check_turn_allocation "${PORT}" "${username}" "${password}" -t -S
  fi
}

check_turn_allocation() {
  local port="$1" username="$2" password="$3" output
  shift 3
  output="$(timeout 12 turnutils_uclient -v -c -y -n 1 -m 2 -u "${username}" -w "${password}" -p "${port}" "$@" 127.0.0.1 2>&1 || true)"
  if ! grep -qi 'received relay addr' <<< "${output}"; then
    log_err "TURN 端口 ${port} 分配失败，请检查 turnutils_uclient、coturn 日志和密钥配置"
    exit 1
  fi
  log_ok "TURN 端口 ${port} 本机中继分配通过"
}

print_summary() {
  local web_url ws_url port_suffix=""
  if [[ "${MODE}" == "https" ]]; then
    [[ "${PORT}" -ne 443 ]] && port_suffix=":${PORT}"
    web_url="https://${DOMAIN}${port_suffix}/"
    ws_url="wss://${DOMAIN}${port_suffix}/ws"
  else
    [[ "${PORT}" -ne 80 ]] && port_suffix=":${PORT}"
    web_url="http://${LOCAL_IP}${port_suffix}/"
    ws_url="ws://${LOCAL_IP}${port_suffix}/ws"
  fi

  cat <<SUMMARY_EOF

====================================================================
  PhoneCast 部署完成！
====================================================================
  运行模式       : ${MODE^^}
  网页观看地址   : ${web_url}
  手机端节点地址 : ${ws_url}
  查看开房密钥   : sudo cat ${HOST_KEY_FILE}（仅提供给房主）
  观看方式       : 房主开始共享后复制邀请链接
  程序安装路径   : ${INSTALL_DIR}
  服务单元文件   : ${SERVICE_FILE}
SUMMARY_EOF

  if [[ "${MODE}" == "https" ]]; then
    cat <<HTTPS_INFO_EOF
  TLS 证书路径   : ${INSTALL_DIR}/certs/fullchain.pem
  自动续签钩子   : ${DEPLOY_HOOK}
  HTTP 跳转端口  : 80/tcp（自动 301 跳转 HTTPS + ACME 自动续签）
HTTPS_INFO_EOF
  fi

  cat <<COMMANDS_EOF

  常用管理命令:
    查看状态     : systemctl status ${SERVICE_NAME}
    实时日志     : journalctl -u ${SERVICE_NAME} -f
    热重载证书   : systemctl reload ${SERVICE_NAME}
    重启服务     : systemctl restart ${SERVICE_NAME}
    停止服务     : systemctl stop ${SERVICE_NAME}
====================================================================
COMMANDS_EOF
}

main() {
  parse_args "$@"
  require_root "$@"
  detect_distro
  if ! command -v ip >/dev/null || ! command -v curl >/dev/null; then
    if [[ "$PKG_MGR" == apt ]]; then
      apt-get update
      apt-get install -y iproute2 curl ca-certificates
    else
      "$PKG_MGR" install -y iproute curl ca-certificates
    fi
  fi
  detect_turn_addresses
  install_nodejs

  if [[ "${MODE}" == "https" ]]; then
    install_certbot
    deploy_app_files
    if [[ "${PORT}" -eq 80 ]]; then
      log_err "HTTPS 端口不能设置为 80（80 端口保留给 Let's Encrypt HTTP-01 验证与跳转）。"
      exit 1
    fi
    configure_firewall "80/tcp" "${PORT}/tcp" "5349/tcp" "3478/udp" "49152-49252/udp"
    setup_letsencrypt_cert
    setup_coturn
  else
    log_warn "当前以纯 HTTP 模式部署（端口 ${PORT}）。如需 HTTPS 可信证书，请执行: sudo bash $0 <你的域名>"
    deploy_app_files
    configure_firewall "${PORT}/tcp" "3478/udp" "49152-49252/udp"
    setup_coturn
  fi

  create_systemd_service
  verify_deployment
  print_summary
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
