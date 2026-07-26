#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -Eeuo pipefail

readonly STATE_DIR="/etc/autoXRAY-lite"
readonly STATE_FILE="${STATE_DIR}/state.env"
readonly MARKER_FILE="${STATE_DIR}/managed"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_SHARE_DIR="/usr/local/share/xray"
readonly XRAY_SERVICE="/etc/systemd/system/xray.service"
readonly XRAY_USER="autoxraylite"
readonly XRAY_GROUP="autoxraylite"
readonly NGINX_SITE="/etc/nginx/sites-available/autoXRAY-lite.conf"
readonly NGINX_LINK="/etc/nginx/sites-enabled/autoXRAY-lite.conf"
readonly WEB_ROOT="/var/www/autoXRAY-lite"
readonly RENEW_HOOK="/etc/letsencrypt/renewal-hooks/deploy/autoXRAY-lite.sh"

[[ ${EUID} -eq 0 ]] || { echo "请以 root 身份运行。" >&2; exit 1; }
[[ -f "$MARKER_FILE" ]] || { echo "未发现由 autoXRAY-lite 管理的安装。" >&2; exit 1; }

PURGE=false
if [[ "${1:-}" == "--purge" ]]; then
  PURGE=true
elif [[ -n "${1:-}" ]]; then
  echo "用法：sudo bash $0 [--purge]" >&2
  exit 1
fi

DOMAIN=""
if [[ -r "$STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE"
fi

systemctl disable --now xray 2>/dev/null || true
rm -f -- "$XRAY_SERVICE"
systemctl daemon-reload

rm -f -- "$NGINX_LINK" "$NGINX_SITE" "$RENEW_HOOK"
if command -v nginx >/dev/null 2>&1; then
  if nginx -t; then
    systemctl reload nginx 2>/dev/null || true
  else
    echo "警告：移除 lite 站点后 Nginx 仍有其他配置错误，未 reload。" >&2
  fi
fi

rm -f -- "$XRAY_BIN"
rm -rf -- "$XRAY_SHARE_DIR"
rm -rf -- "$WEB_ROOT"

if [[ "$PURGE" == true ]]; then
  rm -rf -- "$STATE_DIR"
  echo "已卸载并清除持久身份。原有客户端配置将无法在重新安装后继续使用。"
else
  rm -rf -- "${STATE_DIR}/clients" "${STATE_DIR}/cert"
  rm -f -- "${STATE_DIR}/xray-server.json"
  echo "已卸载程序，但保留 ${STATE_FILE} 和管理标记；重新安装将复用原有身份。"
fi

if id "$XRAY_USER" >/dev/null 2>&1; then
  deluser --system "$XRAY_USER" 2>/dev/null || true
fi
if getent group "$XRAY_GROUP" >/dev/null; then
  delgroup --system "$XRAY_GROUP" 2>/dev/null || true
fi

if [[ -n "$DOMAIN" ]]; then
  echo "Let's Encrypt 证书未自动删除，避免误删共享证书。若确认不再使用，可手动运行：certbot delete --cert-name ${DOMAIN}"
fi

echo "未卸载 Nginx、Certbot 或其他 Debian 软件包，也未修改它们的 default 配置。"
