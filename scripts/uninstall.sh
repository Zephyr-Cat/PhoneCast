#!/usr/bin/env bash
set -euo pipefail

# PhoneCast Linux uninstaller. Run with --help for options.

INSTALL_DIR="/opt/phone-cast"
SERVICE_NAME="phone-cast"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
DEPLOY_HOOK="/etc/letsencrypt/renewal-hooks/deploy/${SERVICE_NAME}-reload.sh"
CRON_FILE="/etc/cron.d/phone-cast-certbot-renew"
APP_USER="phonecast"
HOST_KEY_DIR="/etc/phone-cast"
HOST_KEY_FILE="${HOST_KEY_DIR}/host.key"
COTURN_CONF="/etc/turnserver.conf"
COTURN_BACKUP="/etc/turnserver.conf.before-phonecast"
COTURN_DEFAULT="/etc/default/coturn"
COTURN_DEFAULT_BACKUP="/etc/default/coturn.before-phonecast"
COTURN_STATE_FILE="${INSTALL_DIR}/coturn.state"
COTURN_CERTS_DIR="/etc/turnserver/certs"

ASSUME_YES="false"
KEEP_HOST_KEY="false"

print_usage() {
  cat <<'USAGE_EOF'
PhoneCast Linux 卸载与清理脚本

用法:
  sudo bash uninstall.sh [选项]

选项:
  -y, --yes            跳过交互式确认直接卸载
      --keep-host-key  保留 /etc/phone-cast/host.key（方便后续重装复用开房密钥）
  -h, --help           显示本帮助信息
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

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -y|--yes)
        ASSUME_YES="true"
        shift
        ;;
      --keep-host-key)
        KEEP_HOST_KEY="true"
        shift
        ;;
      -h|--help)
        print_usage
        exit 0
        ;;
      *)
        log_err "未知参数: $1"
        print_usage
        exit 1
        ;;
    esac
  done
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_err "请使用 root 权限运行本脚本，例如: sudo bash $0 $*"
    exit 1
  fi
}

confirm_uninstall() {
  if [[ "${ASSUME_YES}" == "true" ]]; then
    return 0
  fi

  if [[ ! -t 0 ]]; then
    log_err "当前为非交互式终端，请传入 -y 或 --yes 参数确认卸载。"
    exit 1
  fi

  printf '即将停止 %s 服务并清理 %s' "${SERVICE_NAME}" "${INSTALL_DIR}"
  if [[ "${KEEP_HOST_KEY}" == "true" ]]; then
    printf '（保留 %s）' "${HOST_KEY_FILE}"
  else
    printf ' 及 %s' "${HOST_KEY_DIR}"
  fi
  printf '，是否继续？[y/N] '

  local reply
  read -r reply
  case "${reply}" in
    y|Y|yes|YES)
      return 0
      ;;
    *)
      log_info "已取消卸载。"
      exit 0
      ;;
  esac
}

remove_systemd_service() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
      log_info "正在停止 ${SERVICE_NAME}.service..."
      systemctl stop "${SERVICE_NAME}.service" || true
    fi
    if systemctl is-enabled --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
      log_info "正在禁用 ${SERVICE_NAME}.service..."
      systemctl disable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    fi
  fi

  if [[ -f "${SERVICE_FILE}" ]]; then
    rm -f "${SERVICE_FILE}"
    log_ok "已移除 ${SERVICE_FILE}"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
  fi
}

remove_certbot_hooks() {
  if [[ -f "${DEPLOY_HOOK}" ]]; then
    rm -f "${DEPLOY_HOOK}"
    log_ok "已移除续签钩子 ${DEPLOY_HOOK}"
  fi
  if [[ -f "${CRON_FILE}" ]]; then
    rm -f "${CRON_FILE}"
    log_ok "已移除定时任务 ${CRON_FILE}"
  fi
}

fix_coturn_conf_permissions() {
  [[ -f "${COTURN_CONF}" ]] || return 0
  local turn_user="turnserver"
  id -u "${turn_user}" >/dev/null 2>&1 || turn_user="coturn"
  id -u "${turn_user}" >/dev/null 2>&1 || turn_user="root"
  if [[ "${turn_user}" != "root" ]]; then
    local perms
    perms="$(stat -c '%U:%G:%a' "${COTURN_CONF}" 2>/dev/null || true)"
    if [[ "${perms}" == "root:root:600" ]]; then
      chown root:"${turn_user}" "${COTURN_CONF}"
      chmod 640 "${COTURN_CONF}"
    fi
  fi
}

restore_or_clean_coturn() {
  local was_enabled=0 was_active=0
  if [[ -r "${COTURN_STATE_FILE}" ]]; then
    grep -qx 'COTURN_WAS_ENABLED=1' "${COTURN_STATE_FILE}" && was_enabled=1
    grep -qx 'COTURN_WAS_ACTIVE=1' "${COTURN_STATE_FILE}" && was_active=1
  fi

  if [[ -e "${COTURN_DEFAULT_BACKUP}" ]]; then
    mv -f "${COTURN_DEFAULT_BACKUP}" "${COTURN_DEFAULT}"
    log_ok "已从 ${COTURN_DEFAULT_BACKUP} 恢复 ${COTURN_DEFAULT}"
  fi

  if [[ -e "${COTURN_BACKUP}" ]]; then
    mv -f "${COTURN_BACKUP}" "${COTURN_CONF}"
    fix_coturn_conf_permissions
    log_ok "已从 ${COTURN_BACKUP} 恢复原 ${COTURN_CONF}"
    if command -v systemctl >/dev/null 2>&1; then
      if [[ "${was_enabled}" -eq 1 || "${was_active}" -eq 1 ]]; then
        if [[ "${was_enabled}" -ne 1 ]]; then
          systemctl disable coturn >/dev/null 2>&1 || true
        fi
        if [[ "${was_active}" -eq 1 ]]; then
          if ! systemctl restart coturn; then
            log_warn "已恢复原 coturn 配置，但重启 coturn 失败，请检查 journalctl -u coturn"
          fi
        else
          systemctl stop coturn >/dev/null 2>&1 || true
        fi
      else
        systemctl stop coturn >/dev/null 2>&1 || true
        systemctl disable coturn >/dev/null 2>&1 || true
        log_ok "安装前未启用 coturn，已停止并禁用 coturn 服务"
      fi
    fi
  else
    if command -v systemctl >/dev/null 2>&1; then
      systemctl stop coturn >/dev/null 2>&1 || true
      systemctl disable coturn >/dev/null 2>&1 || true
    fi
    if [[ -f "${COTURN_CONF}" ]]; then
      rm -f "${COTURN_CONF}"
      log_ok "已停止 coturn 并移除 ${COTURN_CONF}"
    fi
  fi

  if [[ -d "${COTURN_CERTS_DIR}" ]]; then
    rm -rf "${COTURN_CERTS_DIR}"
    log_ok "已移除 ${COTURN_CERTS_DIR}"
  fi
}

remove_app_files_and_user() {
  if [[ -d "${INSTALL_DIR}" ]]; then
    rm -rf "${INSTALL_DIR}"
    log_ok "已移除 ${INSTALL_DIR}"
  fi

  if [[ "${KEEP_HOST_KEY}" == "true" ]]; then
    if [[ -f "${HOST_KEY_FILE}" ]]; then
      log_info "按要求保留开房密钥文件: ${HOST_KEY_FILE}"
    fi
  elif [[ -d "${HOST_KEY_DIR}" ]]; then
    rm -rf "${HOST_KEY_DIR}"
    log_ok "已移除 ${HOST_KEY_DIR}"
  fi

  if id -u "${APP_USER}" >/dev/null 2>&1; then
    userdel "${APP_USER}" 2>/dev/null || log_warn "未能移除系统用户 ${APP_USER}，请确认无残留进程后手动清理。"
    if ! id -u "${APP_USER}" >/dev/null 2>&1; then
      log_ok "已移除系统用户 ${APP_USER}"
    fi
  fi
}

print_summary() {
  cat <<SUMMARY_EOF

====================================================================
  PhoneCast 卸载完成！
====================================================================
  已清理项:
    - systemd 服务: ${SERVICE_FILE}
    - 应用安装目录: ${INSTALL_DIR}
    - Certbot 钩子: ${DEPLOY_HOOK}、${CRON_FILE}
    - coturn 配置/证书: 已恢复备份（如有）或移除 PhoneCast 生成的配置，并清理 ${COTURN_CERTS_DIR}
SUMMARY_EOF

  if [[ "${KEEP_HOST_KEY}" == "true" ]]; then
    printf '    - 开房密钥    : 已保留 %s\n' "${HOST_KEY_FILE}"
  else
    printf '    - 开房密钥    : 已移除 %s\n' "${HOST_KEY_DIR}"
  fi

  cat <<'PRESERVED_EOF'

  以下系统组件已刻意保留（避免误伤同机其他服务），如有需要请自行清理:
    - 系统软件包  : nodejs、coturn、certbot（可用 apt/dnf/yum 卸载）
    - TLS 证书    : /etc/letsencrypt/ 下的已有证书与续签定时器
    - 防火墙规则  : TCP 80/443/5349 与 UDP 3478、49152-49252（请按需在 ufw/firewalld/云安全组关闭）
====================================================================
PRESERVED_EOF
}

main() {
  parse_args "$@"
  require_root "$@"
  confirm_uninstall
  remove_systemd_service
  remove_certbot_hooks
  restore_or_clean_coturn
  remove_app_files_and_user
  print_summary
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
