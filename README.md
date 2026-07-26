# autoXRAY-lite

面向 Debian 12、个人 VPS、单用户长期使用的精简安装器。设计来源固定为 [`xVRVx/autoXRAY@a562bba96f58431f10673ffb2a16403f41d14e60`](https://github.com/xVRVx/autoXRAY/tree/a562bba96f58431f10673ffb2a16403f41d14e60)，但重新实现了安装、持久化、证书和验证流程。

只保留：

1. VLESS RAW REALITY Vision：公网 `443/TCP`。
2. VLESS XHTTP REALITY EXTRA：与 RAW 共用公网 `443/TCP`，fallback 到本机 `127.0.0.1:3333`，mode 为 `stream-one`。
3. Hysteria2：公网 `8080/UDP`，TLS，Brutal 上下行参数为 100 Mbps。

删除了 MTProto、WARP、WebSocket、gRPC、额外 TLS/VLESS 入口及俄罗斯网站分流。

## 使用

先把两个脚本上传到 VPS，然后执行：

```bash
sudo bash install-autoXRAY-lite.sh vpn.example.com you@example.com
```

前提：

- Debian 12，root 权限。
- 域名已有 IPv4 A 记录指向 VPS。
- TCP 80、TCP 443、UDP 8080 可从公网访问。
- TCP 443、TCP 3333、TCP 9443 和 UDP 8080 未被其他服务占用。
- 如果 TCP 80 已使用，只允许现有 Nginx 占用；Apache/Caddy 等会导致安装器停止。

重复执行相同命令不会重新生成 UUID、REALITY 密钥、Short ID、Hysteria2 密码、XHTTP path 或订阅 path。状态保存在 `/etc/autoXRAY-lite/state.env`，权限为 `600 root:root`。

## 模块说明

### 1. 安全边界和预检查

脚本使用 `set -Eeuo pipefail`，要求 root 和 Debian 12，验证域名/邮箱格式，并在修改系统前检查相关 TCP/UDP 端口。首次安装若发现现有 `/usr/local/bin/xray` 或 `xray.service` 会停止，避免覆盖其他部署。重复运行时会先停止自己管理的 Xray，再检查端口，并在失败时尝试恢复原服务。

### 2. 固定版本的 Xray 安装

不执行任何远程 Bash 脚本。安装器直接下载官方 Xray `v26.7.11` 发布包，仅支持 amd64/arm64，并使用脚本内置 SHA-256 校验：

- amd64：`aa11c3685c71da0ffc71e511db50404609e7e963bb914b048f59a6a00af8930e`
- arm64：`89cfe01674d7c9f6847b7dd9389537be9acb3b9dc3c6cb9fdeba87a3e4e57fc1`

Nginx、Certbot、curl、jq 等来自 Debian 12 apt 仓库；它们不是远程执行脚本。

### 3. 持久身份

首次运行用固定 Xray 二进制生成 UUID 和 X25519 REALITY 密钥，再生成独立的 Short ID、Hysteria2 密码、XHTTP path 和订阅 path。所有值写入 root-only 状态文件。重复运行必须使用同一域名，否则安装器拒绝继续，避免静默破坏已有客户端。

卸载脚本默认保留状态文件，因此卸载后重装仍能复用身份；只有 `--purge` 会永久删除它。

### 4. Nginx 与 Certbot

安装器不会写入或删除 `/etc/nginx/sites-available/default`。它只创建：

```text
/etc/nginx/sites-available/autoXRAY-lite.conf
/etc/nginx/sites-enabled/autoXRAY-lite.conf
```

签发前先创建仅包含 HTTP-01 challenge 的独立 vhost，运行 `nginx -t` 后才 reload；Certbot 成功后才复制证书。最终 Nginx 在公网监听 80，并仅在回环 `127.0.0.1:9443` 提供 HTTPS self-steal 目标和随机订阅 URL。

Xray 的证书副本位于 `/etc/autoXRAY-lite/cert`。安装器创建无登录权限的专用系统账号 `autoxraylite`，Xray 以该账号运行；私钥归 `autoxraylite:autoxraylite` 所有且权限为 `600`，证书链为 `644`。续期 hook 会用同样权限复制新证书，先执行 `nginx -t`，再 reload Nginx 和重启 Xray。

### 5. REALITY 443 复用

公网只有一个 VLESS/REALITY 入口：`0.0.0.0:443`、`network: raw`。具有 Vision flow 的客户端由 RAW 入口直接处理。

XHTTP REALITY 客户端使用同一地址和 REALITY 握手，但不带 Vision。RAW VLESS 入站的 fallback 将它通过 PROXY protocol v2 转到 `127.0.0.1:3333` 的 XHTTP 入站。XHTTP 使用固定持久 path、`stream-one`，EXTRA/XMUX/Padding/POST 分片位于客户端配置。

普通 TLS 探测或浏览器访问会被 REALITY 转给 `127.0.0.1:9443` 的本地 Nginx，由真实证书返回普通网站。

### 6. Hysteria2

Hysteria2 是独立应用代理协议，监听 `0.0.0.0:8080/UDP`，使用同一 Let's Encrypt 证书、独立认证密码、ALPN h3 和 Xray 的 Brutal QUIC 参数。请确认云安全组放行的是 UDP 8080，不是 TCP 8080。

### 7. Xray 服务加固和验证

systemd 服务使用专用的 `autoxraylite:autoxraylite`，仅保留绑定低端口所需的 `CAP_NET_BIND_SERVICE`，并启用 `NoNewPrivileges`、`ProtectHome`、`ProtectSystem=strict` 等限制。

任何启动或重启之前都会执行：

```bash
/usr/local/bin/xray run -test -config /etc/autoXRAY-lite/xray-server.json
nginx -t
```

只有两项均成功才启动 Xray。

### 8. 客户端输出

安装后生成：

```text
/etc/autoXRAY-lite/clients/subscription.txt
/etc/autoXRAY-lite/clients/share-links.txt
/etc/autoXRAY-lite/clients/xray-raw-reality.json
/etc/autoXRAY-lite/clients/xray-xhttp-reality.json
/etc/autoXRAY-lite/clients/xray-hysteria2.json
/etc/autoXRAY-lite/clients/xray-bundle.json
/etc/autoXRAY-lite/clients/sing-box.json
```

并通过随机 HTTPS URL 提供：

- `.txt`：由三条 VLESS/Hy2 分享链接组成的标准 Base64 订阅，供较新版本 v2rayN、v2rayNG、Happ 导入。
- `-links.txt`：未编码的逐行分享链接，便于手工导入和排错。
- `.json`：三个完整 Xray 客户端配置组成的数组。
- `-sing-box.json`：sing-box 完整配置，包含 RAW REALITY 与 Hysteria2 selector。

sing-box 官方列出的 V2Ray transports 不包含 XHTTP，因此 sing-box 文件故意不伪造 XHTTP 配置；可用传输列表见[官方文档](https://sing-box.sagernet.org/configuration/shared/v2ray-transport/)。sing-box 的 RAW REALITY 字段来自[官方 VLESS](https://sing-box.sagernet.org/configuration/outbound/vless/)和[TLS/REALITY](https://sing-box.sagernet.org/configuration/shared/tls/)文档，Hysteria2 字段来自[官方 Hysteria2 outbound](https://sing-box.sagernet.org/configuration/outbound/hysteria2/)文档。

由于不同 GUI 捆绑的内核版本不同，XHTTP EXTRA、Xray Hysteria2 与 sing-box Hysteria2 的端到端兼容性仍应在实际客户端验证。建议优先使用生成的 Xray JSON；导入失败时先升级客户端内核。

### 9. 卸载

保留身份，以便以后无损重装：

```bash
sudo bash uninstall-autoXRAY-lite.sh
```

同时永久删除 UUID、REALITY key 和所有持久状态：

```bash
sudo bash uninstall-autoXRAY-lite.sh --purge
```

卸载脚本只删除 lite 自己管理的 Xray、Nginx site、续期 hook 和网站目录，不卸载 Nginx/Certbot 等系统软件包，不修改 Nginx default，也不会自动删除 Let's Encrypt 证书，以免误删其他服务共享的证书。

## 需要开放的端口

| 端口 | 协议 | 用途 |
|---:|---|---|
| 80 | TCP | Let's Encrypt HTTP-01 和 HTTPS 跳转 |
| 443 | TCP | VLESS RAW/XHTTP REALITY |
| 8080 | UDP | Hysteria2 |

`3333/TCP` 和 `9443/TCP` 只监听回环，不应在防火墙中开放。

## 许可证与来源

本实现基于 `xVRVx/autoXRAY` 的固定提交 `a562bba96f58431f10673ffb2a16403f41d14e60`，沿用上游 GNU GPL v3；完整条款见同目录 `LICENSE`。Xray-core 和 sing-box 是各自项目的独立软件，本安装器只下载 Xray-core 的固定发行包，不重新分发其二进制文件。
