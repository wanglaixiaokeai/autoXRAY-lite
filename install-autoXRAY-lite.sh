#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# autoXRAY-lite, derived from xVRVx/autoXRAY at
# a562bba96f58431f10673ffb2a16403f41d14e60.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly XRAY_VERSION="v26.7.28"
readonly XRAY_AMD64_SHA256="8195d909f1109b8f3d99eefe401a3c451d7bf4af71f24d3815420f77e5dd2a40"
readonly XRAY_ARM64_SHA256="f5698bb218ada3b4022db26fafc39601c5f53b46b19eb76c9616325985807501"
readonly LITE_VERSION="v0.4.0"
readonly STATE_DIR="/etc/autoXRAY-lite"
readonly STATE_FILE="${STATE_DIR}/state.env"
readonly MARKER_FILE="${STATE_DIR}/managed"
readonly CLIENT_DIR="${STATE_DIR}/clients"
readonly CERT_DIR="${STATE_DIR}/cert"
readonly XRAY_CONFIG="${STATE_DIR}/xray-server.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_SERVICE="/etc/systemd/system/xray.service"
readonly XRAY_USER="autoxraylite"
readonly XRAY_GROUP="autoxraylite"
readonly NGINX_SITE="/etc/nginx/sites-available/autoXRAY-lite.conf"
readonly NGINX_LINK="/etc/nginx/sites-enabled/autoXRAY-lite.conf"
readonly WEB_ROOT="/var/www/autoXRAY-lite"
readonly ACME_ROOT="/var/lib/letsencrypt"
readonly RENEW_HOOK="/etc/letsencrypt/renewal-hooks/deploy/autoXRAY-lite.sh"

WAS_XRAY_ACTIVE=false
INSTALL_FINISHED=false

log() { printf '\n[autoXRAY-lite] %s\n' "$*"; }
warn() { printf '\n[autoXRAY-lite] WARNING: %s\n' "$*" >&2; }
die() { printf '\n[autoXRAY-lite] ERROR: %s\n' "$*" >&2; exit 1; }

on_exit() {
  local code=$?
  if [[ $code -ne 0 && "${WAS_XRAY_ACTIVE}" == true && "${INSTALL_FINISHED}" == false ]]; then
    warn "安装中断，尝试恢复原有 xray.service。"
    systemctl start xray 2>/dev/null || true
  fi
  exit "$code"
}
trap on_exit EXIT

require_root_and_os() {
  [[ ${EUID} -eq 0 ]] || die "请以 root 身份运行。"
  [[ -r /etc/os-release ]] || die "无法识别操作系统。"
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ "${ID:-}" == "debian" && "${VERSION_ID:-}" == "12" ]] || \
    die "仅支持 Debian 12；检测到 ${PRETTY_NAME:-unknown}。"
}

ensure_memory_headroom() {
  local mem_kib swap_kib free_kib
  local -r swap_size_mib=512
  local -r minimum_free_after_swap_kib=524288
  mem_kib="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  swap_kib="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
  if (( mem_kib < 600000 && swap_kib == 0 )); then
    [[ ! -e /swapfile ]] || die "内存不足 600 MiB、没有活动 Swap，但 /swapfile 已存在；请先人工检查，安装器不会覆盖。"
    free_kib="$(df -Pk / | awk 'NR == 2 {print $4}')"
    (( free_kib >= swap_size_mib * 1024 + minimum_free_after_swap_kib )) || \
      die "磁盘空间不足：创建 ${swap_size_mib} MiB Swap 后必须至少保留 512 MiB。"
    log "内存不足 600 MiB 且没有 Swap；创建 ${swap_size_mib} MiB /swapfile，兼顾安装峰值与小磁盘空间。"
    if ! fallocate -l "${swap_size_mib}M" /swapfile; then
      dd if=/dev/zero of=/swapfile bs=1M count="$swap_size_mib" status=progress
    fi
    if ! { chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; }; then
      swapoff /swapfile 2>/dev/null || true
      rm -f -- /swapfile
      warn "当前虚拟化环境拒绝启用 Swap；已清理临时文件，将在现有内存下继续安装。"
      return
    fi
    grep -qE '^/swapfile[[:space:]]' /etc/fstab || printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
  fi
}

ensure_preflight_tools() {
  if ! command -v ss >/dev/null 2>&1; then
    log "安装端口检查所需的 iproute2。"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends iproute2
  fi
}

validate_domain() {
  local value=$1
  [[ "$value" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || \
    die "域名格式无效：$value"
}

validate_email() {
  local value=$1
  [[ "$value" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,63}$ ]] || \
    die "邮箱格式无效：$value"
}

listener_tcp() {
  ss -H -ltnp "sport = :$1" 2>/dev/null || true
}

listener_udp() {
  ss -H -lunp "sport = :$1" 2>/dev/null || true
}

assert_tcp_free() {
  local port=$1 output
  output="$(listener_tcp "$port")"
  [[ -z "$output" ]] || die "TCP ${port} 已被占用：${output}"
}

assert_udp_free() {
  local port=$1 output
  output="$(listener_udp "$port")"
  [[ -z "$output" ]] || die "UDP ${port} 已被占用：${output}"
}

check_ports() {
  local port80
  port80="$(listener_tcp 80)"
  if [[ -n "$port80" && "$port80" != *nginx* ]]; then
    die "TCP 80 已被非 Nginx 程序占用：${port80}"
  fi

  assert_tcp_free 443
  assert_tcp_free 3333

  if [[ ! -f "$MARKER_FILE" ]]; then
    assert_tcp_free 9443
  else
    local port9443
    port9443="$(listener_tcp 9443)"
    if [[ -n "$port9443" && "$port9443" != *nginx* ]]; then
      die "TCP 9443 已被非 Nginx 程序占用：${port9443}"
    fi
  fi

  assert_udp_free 443
}

check_existing_installation() {
  if [[ ! -f "$MARKER_FILE" ]]; then
    [[ ! -e "$XRAY_BIN" ]] || die "检测到现有 ${XRAY_BIN}；为避免覆盖，请先迁移或卸载现有 Xray。"
    [[ ! -e "$XRAY_SERVICE" ]] || die "检测到现有 ${XRAY_SERVICE}；为避免覆盖，请先迁移或卸载现有 Xray。"
    [[ ! -e "$NGINX_SITE" && ! -e "$NGINX_LINK" ]] || \
      die "检测到未受本安装器管理的 autoXRAY-lite Nginx 配置。"
  fi
}

load_or_initialize_identity() {
  local requested_domain=${1:-}
  local requested_email=${2:-}

  if [[ -f "$STATE_FILE" ]]; then
    [[ "$(stat -c '%U:%G' "$STATE_FILE")" == "root:root" ]] || die "状态文件必须属于 root:root。"
    chmod 600 "$STATE_FILE"
    # state.env 只由本脚本写入，值在写入前均经过格式约束。
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    validate_domain "$DOMAIN"
    validate_email "$EMAIL"
    if [[ -n "$requested_domain" && "$requested_domain" != "$DOMAIN" ]]; then
      die "已有状态属于 ${DOMAIN}；拒绝改为 ${requested_domain}，以免现有客户端失效。"
    fi
    log "复用已保存的 UUID、REALITY 密钥、Short ID、Hysteria2 密码和订阅路径。"
  else
    [[ -n "$requested_domain" ]] || die "用法：sudo bash $0 <域名> [邮箱]"
    DOMAIN="$requested_domain"
    EMAIL="${requested_email:-admin@${DOMAIN}}"
    validate_domain "$DOMAIN"
    validate_email "$EMAIL"
  fi

}

install_packages() {
  local -a packages=(adduser ca-certificates certbot curl iproute2 jq openssl unzip)
  if ! command -v nginx >/dev/null 2>&1; then
    packages+=(nginx-light)
  fi

  log "安装 Debian 12 软件包。"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends "${packages[@]}"
  apt-get clean

  nginx -t
  systemctl enable --now nginx
}

create_service_identity() {
  if ! getent group "$XRAY_GROUP" >/dev/null; then
    addgroup --system "$XRAY_GROUP"
  fi

  if id "$XRAY_USER" >/dev/null 2>&1; then
    [[ "$(id -gn "$XRAY_USER")" == "$XRAY_GROUP" ]] || \
      die "现有用户 ${XRAY_USER} 的主组不是 ${XRAY_GROUP}；拒绝复用。"
  else
    adduser --system --ingroup "$XRAY_GROUP" --no-create-home \
      --home /nonexistent --shell /usr/sbin/nologin "$XRAY_USER"
  fi
}

install_xray() {
  local machine asset sha url tmpdir
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)
      asset="Xray-linux-64.zip"
      sha="$XRAY_AMD64_SHA256"
      ;;
    aarch64|arm64)
      asset="Xray-linux-arm64-v8a.zip"
      sha="$XRAY_ARM64_SHA256"
      ;;
    *)
      die "仅支持 amd64 和 arm64；检测到 ${machine}。"
      ;;
  esac

  url="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/${asset}"
  tmpdir="$(mktemp -d)"
  trap 'rm -rf -- "$tmpdir"' RETURN

  log "下载固定版本 Xray ${XRAY_VERSION} 并校验内置 SHA-256。"
  curl --fail --location --proto '=https' --tlsv1.2 \
    --retry 4 --retry-all-errors --output "${tmpdir}/${asset}" "$url"
  printf '%s  %s\n' "$sha" "${tmpdir}/${asset}" | sha256sum --check --strict
  unzip -q "${tmpdir}/${asset}" -d "$tmpdir/unpacked"

  install -D -o root -g root -m 0755 "${tmpdir}/unpacked/xray" "$XRAY_BIN"

  rm -rf -- "$tmpdir"
  trap - RETURN
  "$XRAY_BIN" version
}

create_state_if_missing() {
  if [[ ! -f "$STATE_FILE" ]]; then
    local key_output
    log "首次安装：生成并持久化单用户凭据。"
    UUID="$($XRAY_BIN uuid)"
    key_output="$($XRAY_BIN x25519)"
    REALITY_PRIVATE_KEY="$(printf '%s\n' "$key_output" | sed -n 's/^PrivateKey: //p')"
    REALITY_PUBLIC_KEY="$(printf '%s\n' "$key_output" | sed -n -e 's/^Password (PublicKey): //p' -e 's/^PublicKey: //p' | head -n 1)"
    SHORT_ID="$(openssl rand -hex 8)"
    HY2_PASSWORD="$(openssl rand -hex 16)"
    XHTTP_PATH="$(openssl rand -hex 8)"
    SUBSCRIPTION_PATH="$(openssl rand -hex 16)"

    [[ -n "$UUID" && -n "$REALITY_PRIVATE_KEY" && -n "$REALITY_PUBLIC_KEY" ]] || \
      die "生成 Xray 凭据失败。"
  fi

  # 目录可遍历，敏感文件本身仍为 600；这样 nginx(www-data) 和 xray(autoxraylite)
  # 才能分别读取各自的受限子目录/文件。
  install -d -o root -g root -m 0755 "$STATE_DIR"
  cat >"$STATE_FILE" <<EOF
DOMAIN='${DOMAIN}'
EMAIL='${EMAIL}'
UUID='${UUID}'
REALITY_PRIVATE_KEY='${REALITY_PRIVATE_KEY}'
REALITY_PUBLIC_KEY='${REALITY_PUBLIC_KEY}'
SHORT_ID='${SHORT_ID}'
HY2_PASSWORD='${HY2_PASSWORD}'
XHTTP_PATH='${XHTTP_PATH}'
SUBSCRIPTION_PATH='${SUBSCRIPTION_PATH}'
EOF
  chown root:root "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  printf '%s\n' "managed by autoXRAY-lite" >"$MARKER_FILE"
  chmod 600 "$MARKER_FILE"
}

check_domain_resolution() {
  local resolved
  resolved="$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u | paste -sd ',' - || true)"
  [[ -n "$resolved" ]] || die "域名 ${DOMAIN} 没有可用的 IPv4 DNS 记录。"
  log "${DOMAIN} 当前解析到：${resolved}。请确认其中包含本 VPS 公网 IPv4。"
}

check_nginx_domain_conflict() {
  local escaped_domain
  escaped_domain="${DOMAIN//./\\.}"
  if grep -RhsE --exclude='autoXRAY-lite.conf' \
    "server_name[[:space:]][^;]*${escaped_domain}([[:space:];]|$)" \
    /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null | grep -q .; then
    die "现有 Nginx 配置已经声明 ${DOMAIN}；本脚本不会覆盖或合并它。"
  fi
}

write_nginx_http_site() {
  install -d -o root -g root -m 0755 "$ACME_ROOT/.well-known/acme-challenge" "$WEB_ROOT"
  cat >"$NGINX_SITE" <<EOF
# Managed by autoXRAY-lite. Existing default site files are not modified.
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
        default_type text/plain;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
  ln -sfn "$NGINX_SITE" "$NGINX_LINK"
  nginx -t
  systemctl reload nginx
}

obtain_certificate() {
  if [[ -s "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" && \
        -s "/etc/letsencrypt/live/${DOMAIN}/privkey.pem" ]] && \
     openssl x509 -in "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" \
       -noout -checkhost "$DOMAIN" >/dev/null 2>&1 && \
     openssl x509 -in "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" \
       -noout -checkend 604800 >/dev/null 2>&1; then
    log "复用现有且至少七天有效的 ${DOMAIN} 证书。"
    return 0
  fi

  log "使用 Certbot webroot 获取或复用 ${DOMAIN} 的 Let's Encrypt 证书。"
  certbot certonly --webroot --webroot-path "$ACME_ROOT" \
    --cert-name "$DOMAIN" --domain "$DOMAIN" \
    --email "$EMAIL" --agree-tos --non-interactive --keep-until-expiring

  [[ -s "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" ]] || die "证书链不存在。"
  [[ -s "/etc/letsencrypt/live/${DOMAIN}/privkey.pem" ]] || die "证书私钥不存在。"
}

copy_certificate_for_xray() {
  install -d -o root -g "$XRAY_GROUP" -m 0750 "$CERT_DIR"
  install -o root -g "$XRAY_GROUP" -m 0644 "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" "${CERT_DIR}/fullchain.pem"
  # 私钥副本归专用服务用户所有，600 确保只有该用户可读。
  install -o "$XRAY_USER" -g "$XRAY_GROUP" -m 0600 "/etc/letsencrypt/live/${DOMAIN}/privkey.pem" "${CERT_DIR}/privkey.pem"
}

write_renew_hook() {
  install -d -o root -g root -m 0755 "$(dirname "$RENEW_HOOK")"
  cat >"$RENEW_HOOK" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
DOMAIN='${DOMAIN}'
CERT_DIR='${CERT_DIR}'
XRAY_USER='${XRAY_USER}'
XRAY_GROUP='${XRAY_GROUP}'
EXPECTED_LINEAGE="/etc/letsencrypt/live/\${DOMAIN}"
if [[ -n "\${RENEWED_LINEAGE:-}" && "\${RENEWED_LINEAGE}" != "\${EXPECTED_LINEAGE}" ]]; then
  exit 0
fi
install -d -o root -g "\${XRAY_GROUP}" -m 0750 "\${CERT_DIR}"
install -o root -g "\${XRAY_GROUP}" -m 0644 "\${EXPECTED_LINEAGE}/fullchain.pem" "\${CERT_DIR}/fullchain.pem"
install -o "\${XRAY_USER}" -g "\${XRAY_GROUP}" -m 0600 "\${EXPECTED_LINEAGE}/privkey.pem" "\${CERT_DIR}/privkey.pem"
nginx -t
systemctl reload nginx
systemctl try-restart xray
EOF
  chown root:root "$RENEW_HOOK"
  chmod 700 "$RENEW_HOOK"
}

write_nginx_final_site() {
  cat >"$NGINX_SITE" <<EOF
# Managed by autoXRAY-lite. Existing default site files are not modified.
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
        default_type text/plain;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

# Local REALITY self-steal target. It is not exposed directly to the Internet.
server {
    listen 127.0.0.1:9443 ssl http2;
    server_name ${DOMAIN};
    root ${WEB_ROOT};
    index index.html;
    access_log off;

    ssl_certificate /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:autoXRAYlite:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy no-referrer always;

    location = /${SUBSCRIPTION_PATH}.txt {
        alias ${CLIENT_DIR}/subscription.txt;
        default_type text/plain;
        etag off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
    }

    location = /${SUBSCRIPTION_PATH}-links.txt {
        alias ${CLIENT_DIR}/share-links.txt;
        default_type text/plain;
        etag off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
    }

    location = /${SUBSCRIPTION_PATH}.json {
        alias ${CLIENT_DIR}/xray-bundle.json;
        default_type application/json;
        etag off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
    }

    location = /${SUBSCRIPTION_PATH}-sing-box.json {
        alias ${CLIENT_DIR}/sing-box.json;
        default_type application/json;
        etag off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
    }

    location / {
        try_files \$uri /index.html;
    }
}
EOF

  cat >"${WEB_ROOT}/index.html" <<EOF
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${DOMAIN}</title></head>
<body><h1>Welcome</h1><p>This site is running normally.</p></body>
</html>
EOF
  chown root:root "$NGINX_SITE" "${WEB_ROOT}/index.html"
  chmod 644 "$NGINX_SITE" "${WEB_ROOT}/index.html"
  nginx -t
  systemctl reload nginx
}

write_xray_server_config() {
  install -d -o root -g root -m 0755 "$STATE_DIR"
  cat >"$XRAY_CONFIG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-raw-reality-vision",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "dest": "127.0.0.1:3333",
            "xver": 2
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "127.0.0.1:9443",
          "xver": 0,
          "serverNames": ["${DOMAIN}"],
          "privateKey": "${REALITY_PRIVATE_KEY}",
          "shortIds": ["${SHORT_ID}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    },
    {
      "tag": "vless-xhttp-reality-extra",
      "listen": "127.0.0.1",
      "port": 3333,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "mode": "stream-one",
          "path": "/${XHTTP_PATH}"
        },
        "sockopt": {
          "acceptProxyProtocol": true
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    },
    {
      "tag": "hysteria2",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "hysteria",
      "settings": {
        "version": 2,
        "clients": [
          {
            "auth": "${HY2_PASSWORD}"
          }
        ]
      },
      "streamSettings": {
        "network": "hysteria",
        "security": "tls",
        "tlsSettings": {
          "serverName": "${DOMAIN}",
          "alpn": ["h3"],
          "certificates": [
            {
              "usage": "encipherment",
              "certificateFile": "${CERT_DIR}/fullchain.pem",
              "keyFile": "${CERT_DIR}/privkey.pem"
            }
          ]
        },
        "hysteriaSettings": {
          "version": 2,
          "auth": "${HY2_PASSWORD}",
          "udpIdleTimeout": 60,
          "masquerade": {
            "type": "file",
            "dir": "${WEB_ROOT}"
          }
        },
        "finalmask": {
          "quicParams": {
            "maxIncomingStreams": 64
          }
        }
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIPv4"
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "ip": [
          "0.0.0.0/8",
          "10.0.0.0/8",
          "100.64.0.0/10",
          "127.0.0.0/8",
          "169.254.0.0/16",
          "172.16.0.0/12",
          "192.168.0.0/16",
          "224.0.0.0/4",
          "240.0.0.0/4",
          "::1/128",
          "fc00::/7",
          "fe80::/10",
          "ff00::/8"
        ],
        "outboundTag": "block"
      },
      {
        "port": "25",
        "outboundTag": "block"
      },
      {
        "protocol": ["bittorrent"],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
  chown root:"$XRAY_GROUP" "$XRAY_CONFIG"
  chmod 640 "$XRAY_CONFIG"
}

write_xray_service() {
  cat >"$XRAY_SERVICE" <<EOF
[Unit]
Description=autoXRAY-lite Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=simple
User=${XRAY_USER}
Group=${XRAY_GROUP}
Environment=GOMEMLIMIT=192MiB
ExecStartPre=${XRAY_BIN} run -test -config ${XRAY_CONFIG}
ExecStart=${XRAY_BIN} run -config ${XRAY_CONFIG}
Restart=on-failure
RestartSec=2s
RestartPreventExitStatus=23
MemoryMax=256M
LimitNOFILE=65536
TasksMax=256
UMask=0077
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
  chown root:root "$XRAY_SERVICE"
  chmod 644 "$XRAY_SERVICE"
  systemctl daemon-reload
}

write_xray_client_common_prefix() {
  cat <<'EOF'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "mixed",
      "settings": { "udp": true },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
EOF
}

write_xray_client_common_suffix() {
  cat <<'EOF'
    ,
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ]
}
EOF
}

write_client_files() {
  local extra_json extra_encoded path_encoded raw_uri xhttp_uri hy2_uri
  install -d -o root -g www-data -m 0750 "$CLIENT_DIR"

  # 固定最多三条外层连接，避免低 maxConcurrency 在多设备路由器上放大 TLS/REALITY 连接数。
  extra_json='{"noGRPCHeader":false,"xPaddingBytes":"100-300","xmux":{"maxConnections":3,"hMaxRequestTimes":"600-900","hMaxReusableSecs":"1800-3000","hKeepAlivePeriod":0}}'
  extra_encoded="$(jq -rn --arg value "$extra_json" '$value|@uri')"
  path_encoded="$(jq -rn --arg value "/${XHTTP_PATH}" '$value|@uri')"

  raw_uri="vless://${UUID}@${DOMAIN}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#autoXRAY-lite-RAW-REALITY-Vision"
  xhttp_uri="vless://${UUID}@${DOMAIN}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${SHORT_ID}&type=xhttp&mode=stream-one&path=${path_encoded}&extra=${extra_encoded}#autoXRAY-lite-XHTTP-REALITY-EXTRA"
  hy2_uri="hysteria2://${HY2_PASSWORD}@${DOMAIN}:443?sni=${DOMAIN}#autoXRAY-lite-Hysteria2"

  printf '%s\n%s\n%s\n' "$raw_uri" "$xhttp_uri" "$hy2_uri" >"${CLIENT_DIR}/share-links.txt"
  base64 -w 0 "${CLIENT_DIR}/share-links.txt" >"${CLIENT_DIR}/subscription.txt"
  printf '\n' >>"${CLIENT_DIR}/subscription.txt"

  {
    write_xray_client_common_prefix
    cat <<EOF
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${DOMAIN}",
            "port": 443,
            "users": [
              {
                "id": "${UUID}",
                "encryption": "none",
                "flow": "xtls-rprx-vision"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "fingerprint": "chrome",
          "serverName": "${DOMAIN}",
          "password": "${REALITY_PUBLIC_KEY}",
          "shortId": "${SHORT_ID}",
          "spiderX": "/"
        }
      }
    }
EOF
    write_xray_client_common_suffix
  } >"${CLIENT_DIR}/xray-raw-reality.json"

  {
    write_xray_client_common_prefix
    cat <<EOF
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${DOMAIN}",
            "port": 443,
            "users": [
              {
                "id": "${UUID}",
                "encryption": "none"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "xhttpSettings": {
          "mode": "stream-one",
          "path": "/${XHTTP_PATH}",
          "extra": ${extra_json}
        },
        "realitySettings": {
          "fingerprint": "chrome",
          "serverName": "${DOMAIN}",
          "password": "${REALITY_PUBLIC_KEY}",
          "shortId": "${SHORT_ID}",
          "spiderX": "/"
        }
      }
    }
EOF
    write_xray_client_common_suffix
  } >"${CLIENT_DIR}/xray-xhttp-reality.json"

  {
    write_xray_client_common_prefix
    cat <<EOF
    {
      "tag": "proxy",
      "protocol": "hysteria",
      "settings": {
        "address": "${DOMAIN}",
        "port": 443,
        "version": 2
      },
      "streamSettings": {
        "network": "hysteria",
        "security": "tls",
        "tlsSettings": {
          "serverName": "${DOMAIN}",
          "alpn": ["h3"]
        },
        "hysteriaSettings": {
          "version": 2,
          "auth": "${HY2_PASSWORD}"
        }
      }
    }
EOF
    write_xray_client_common_suffix
  } >"${CLIENT_DIR}/xray-hysteria2.json"

  jq -s '.' \
    "${CLIENT_DIR}/xray-raw-reality.json" \
    "${CLIENT_DIR}/xray-xhttp-reality.json" \
    "${CLIENT_DIR}/xray-hysteria2.json" >"${CLIENT_DIR}/xray-bundle.json"

  cat >"${CLIENT_DIR}/sing-box.json" <<EOF
{
  "log": {
    "level": "info"
  },
  "inbounds": [
    {
      "type": "mixed",
      "tag": "mixed-in",
      "listen": "127.0.0.1",
      "listen_port": 2080
    }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "proxy",
      "outbounds": ["raw-reality", "hysteria2"],
      "default": "raw-reality"
    },
    {
      "type": "vless",
      "tag": "raw-reality",
      "server": "${DOMAIN}",
      "server_port": 443,
      "uuid": "${UUID}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "utls": {
          "enabled": true,
          "fingerprint": "chrome"
        },
        "reality": {
          "enabled": true,
          "public_key": "${REALITY_PUBLIC_KEY}",
          "short_id": "${SHORT_ID}"
        }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "server": "${DOMAIN}",
      "server_port": 443,
      "password": "${HY2_PASSWORD}",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "alpn": ["h3"]
      }
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "final": "proxy"
  }
}
EOF

  chown -R root:www-data "$CLIENT_DIR"
  find "$CLIENT_DIR" -type d -exec chmod 750 {} +
  find "$CLIENT_DIR" -type f -exec chmod 640 {} +
}

validate_and_start() {
  log "验证 Xray 与 Nginx 配置。"
  "$XRAY_BIN" run -test -config "$XRAY_CONFIG"
  "$XRAY_BIN" run -test -config "${CLIENT_DIR}/xray-raw-reality.json"
  "$XRAY_BIN" run -test -config "${CLIENT_DIR}/xray-xhttp-reality.json"
  "$XRAY_BIN" run -test -config "${CLIENT_DIR}/xray-hysteria2.json"
  jq -e 'type == "array" and length == 3' "${CLIENT_DIR}/xray-bundle.json" >/dev/null
  jq -e 'type == "object"' "${CLIENT_DIR}/sing-box.json" >/dev/null
  nginx -t

  systemctl daemon-reload
  systemctl enable --now xray
  systemctl restart xray
  systemctl is-active --quiet xray || die "xray.service 未正常运行。"
  systemctl is-active --quiet nginx || die "nginx.service 未正常运行。"
}

print_result() {
  local raw_uri xhttp_uri hy2_uri
  raw_uri="$(sed -n '1p' "${CLIENT_DIR}/share-links.txt")"
  xhttp_uri="$(sed -n '2p' "${CLIENT_DIR}/share-links.txt")"
  hy2_uri="$(sed -n '3p' "${CLIENT_DIR}/share-links.txt")"

  cat <<EOF

============================================================
autoXRAY-lite 安装完成
============================================================
autoXRAY-lite:    ${LITE_VERSION}
Xray:             ${XRAY_VERSION}
服务端配置:       ${XRAY_CONFIG}
持久状态:         ${STATE_FILE}
客户端文件:       ${CLIENT_DIR}

v2rayN / v2rayNG / Happ 分享订阅:
https://${DOMAIN}/${SUBSCRIPTION_PATH}.txt

逐行原始分享链接:
https://${DOMAIN}/${SUBSCRIPTION_PATH}-links.txt

Xray JSON 配置包:
https://${DOMAIN}/${SUBSCRIPTION_PATH}.json

sing-box 配置（RAW REALITY + Hysteria2；不含 XHTTP）:
https://${DOMAIN}/${SUBSCRIPTION_PATH}-sing-box.json

RAW REALITY Vision:
${raw_uri}

XHTTP REALITY EXTRA:
${xhttp_uri}

Hysteria2:
${hy2_uri}
拥塞控制:         默认 BBR（不写固定 Brutal 带宽）

请在云安全组/防火墙中仅放行：
- TCP 80   （Let's Encrypt HTTP-01）
- TCP 443  （VLESS REALITY）
- UDP 443  （Hysteria2；与 TCP 443 不冲突）

不要开放 TCP 3333 或 TCP 9443，它们只供本机使用。
============================================================
EOF
}

main() {
  require_root_and_os
  ensure_preflight_tools
  check_existing_installation
  load_or_initialize_identity "${1:-}" "${2:-}"
  check_domain_resolution

  if systemctl is-active --quiet xray 2>/dev/null && [[ -f "$MARKER_FILE" ]]; then
    WAS_XRAY_ACTIVE=true
    systemctl stop xray
  fi

  check_ports
  ensure_memory_headroom
  install_packages
  create_service_identity
  check_nginx_domain_conflict
  install_xray
  create_state_if_missing

  # 首次生成 state 后重新载入，确保后续只使用磁盘中的持久值。
  # shellcheck disable=SC1090
  source "$STATE_FILE"

  write_nginx_http_site
  obtain_certificate
  copy_certificate_for_xray
  write_renew_hook
  write_client_files
  write_nginx_final_site
  write_xray_server_config
  write_xray_service
  validate_and_start

  INSTALL_FINISHED=true
  WAS_XRAY_ACTIVE=false
  print_result
}

main "$@"
