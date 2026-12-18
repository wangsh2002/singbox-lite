# singbox-lite (LowMem · ZeroLog · Clash/Mihomo 精简版)

面向 **低内存（64MB / 128MB / 256MB / 512MB）** 与 **小磁盘 VPS / 容器小鸡** 改造的单文件 `sing-box` 管理脚本：

- **彻底零日志（零落盘）**：
  - `sing-box` `config.json` 强制写入 `"log": { "disabled": true }`（启动与重启前自动校验并修复）。
  - `systemd` 服务写入 `StandardOutput=null`、`StandardError=null`，阻断向 `systemd-journald` 写入任何日志。
  - `OpenRC` 服务写入 `output_log="/dev/null"`、`error_log="/dev/null"`；无 init 的 `direct` 模式直接重定向至 `/dev/null`。
  - 移除所有脚本运行日志、定时日志清理任务与永久 `.bak_dns_*` 备份文件。
  - 内置可选菜单 `[13] 系统低空间/无日志优化`：一眼查看磁盘、`/var/log` Top 5 大文件与日志/网络状态；支持将 `systemd-journald` 切换为纯内存 `4MB` 上限（`Storage=volatile`）、可选停用/恢复 `rsyslog` 与 `apt-daily` 后台更新定时器（防夜间 OOM 及 apt 缓存回涨）、清理 `/var/log` 历史日志（含可选移除 `/var/log/btmp` 阻断 SSH 爆破写盘）、以及 KVM 下的 BBR + 低内存 TCP 缓冲调优。
- **深度低内存与低空间优化**：
  - 自动识别物理内存及 cgroup v1/v2 容器内存上限，协同注入 `GOMEMLIMIT`、`GOGC`、`GOMAXPROCS` 与 `OOMScoreAdjust=500`（靠 `GOMEMLIMIT` 控内存、不过度压低 `GOGC` 避免 Swap/GC 抖动卡死，内存极限时优先重启 `sing-box` 保住容器与 SSH）。
  - **免 `yq`、免 `wget`**：使用已安装的 `jq` 维护 `clash.json` 并原生渲染标准缩进 `clash.yaml`，直接省掉 ~11MB 的 `yq` 二进制和额外下载源；所有网络下载统一用 `curl`（带超时与自动重试）。
  - 核心升级前自动预检剩余磁盘空间，并使用同目录硬链接回滚（0 字节额外磁盘与页缓存开销）。
  - 所有环境安装依赖均启用 `--no-install-recommends`，低内存（≤256MB）自动逐包安装避免 OOM，安装完成后立即清理 `apt`/`yum`/`dnf` 缓存。
  - 移除 `xray_manager.sh`、`advanced_relay.sh`、`parser.sh`、Argo 隧道（`cloudflared`）以及 `yq` / `wget` / `cron` / `socat` / `lsof` / `unzip` / `procps` / `nftables` 等多余预装依赖；端口检测内置 `/proc/net` 纯 `awk` 回退，`nftables` 仅在启用 Hysteria2 端口跳跃时按需安装。
  - 改为单配置 `-c /usr/local/etc/sing-box/config.json` 启动，不再维护双配置 `relay.json`。
- **专注 Clash / Mihomo 可用订阅**：
  - 只保留可直接写入 `clash.yaml` 并被 Clash / Mihomo 使用的主流协议（移除 Snell、裸 VLESS TCP、裸 SOCKS5、Any-Reality）。
  - 查看节点时支持直接导出：**仅 `proxies:` 节点片段**（方便粘贴进自定义规则模板）、**完整 `clash.yaml`**、**聚合 Base64 订阅**，并附带一条可直接复制的 `scp` 拉取命令。

---

## 一键安装与启动（上传到你的 GitHub 后直接使用）

将本仓库推送到你自己的 GitHub 仓库后（默认仓库配置为 `wangsh2002/singbox-lite`，如改名请同步修改 `singbox.sh` 顶部的 `GITHUB_REPO`）：

```bash
(curl -LfsS https://raw.githubusercontent.com/wangsh2002/singbox-lite/main/singbox.sh -o /usr/local/bin/sb || wget -q https://raw.githubusercontent.com/wangsh2002/singbox-lite/main/singbox.sh -O /usr/local/bin/sb) && chmod +x /usr/local/bin/sb && sb
```

> 如使用自定义仓库名或分支，也可以通过环境变量覆盖在线更新来源：
> ```bash
> SB_GITHUB_REPO="你的用户名/你的仓库名" SB_GITHUB_BRANCH="main" sb
> ```

安装完成后，以后直接运行：

```bash
sb
```

也支持免菜单快捷子命令（方便在本地一键拉取小鸡 Clash 配置）：

```bash
sb clash      # 输出完整 clash.yaml
sb proxies    # 仅输出 proxies: 节点片段
sb status     # 查看运行状态（同样支持 start / restart / stop）
sb help       # 查看命令帮助

# 本地电脑一键拉取示例：
ssh root@你的小鸡 "sb clash" > clash.yaml
ssh root@你的小鸡 "sb proxies" > proxies.yaml
```

首次启动后，按提示进入主菜单 **`[9] 安装/更新 sing-box 核心`** 安装核心（官方稳定版或支持 XHTTP 的 Biao-Box），再通过 **`[1] 添加节点`** 创建节点即可。

---

## 支持的 Clash / Mihomo 节点协议

| 编号 | 协议 | 说明 |
| ---: | --- | --- |
| 1 | **VLESS + TCP + Reality + Vision** | 主力推荐，无需域名和证书 |
| 2 | VLESS + WebSocket + TLS | 支持自签或自备证书，兼容 CDN |
| 3 | Trojan + WebSocket + TLS | 支持自签或自备证书，兼容 CDN |
| 4 | VLESS + gRPC + TLS | 支持 CDN 回源 |
| 5 | AnyTLS | 仅保留 Mihomo 兼容的标准 AnyTLS |
| 6 | Hysteria2 | 支持 Salamander 混淆与端口跳跃 |
| 7 | TUIC v5 | QUIC/UDP 协议 |
| 8 | Shadowsocks | 经典 SS / SS2022 / ShadowTLS v3 |
| 9 | VLESS + XHTTP + Reality | 需在 `[9] -> [3]` 安装 Biao-Box 核心 |
| 10 | VLESS + XHTTP + TLS | 需在 `[9] -> [3]` 安装 Biao-Box 核心 |
| 11 | 批量创建节点 | 一次创建多个直连协议节点 |

---

## 主菜单一览

| 分类 | 编号 | 功能 |
| --- | ---: | --- |
| 节点与 Clash 订阅 | 1 | 添加节点 (Clash/Mihomo) |
|  | 2 | 查看节点 / 导出 Clash 配置（支持 `proxies` 片段 / 完整 `clash.yaml` / Base64） |
|  | 3 | 修改节点 |
|  | 4 | 删除节点 |
| 服务与核心 | 5 | 重启服务 |
|  | 6 | 停止服务 |
|  | 7 | 查看运行状态 |
|  | 8 | 检查配置文件 |
|  | 9 | 安装/更新 sing-box 核心（官方最新版 / 官方锁定版 / Biao-Box） |
|  | 10 | 定时重启设置 |
| 系统与维护 | 11 | DNS 设置 |
|  | 12 | 时间诊断/校时 |
|  | 13 | **系统低空间 / 无日志优化**（可选限制 journald 为纯内存 4MB + 清理缓存与旧日志） |
|  | 14 | 更新脚本（从你自己的 GitHub 仓库拉取单文件 `singbox.sh`） |
|  | 15 | 卸载脚本 |

---

## 低内存参数参考

脚本会根据 `/proc/meminfo` 与 cgroup v1/v2 上限自动为 `sing-box` 设置：

| 机器可用内存 | `GOMEMLIMIT` | `GOGC` | `GOMAXPROCS` | 包安装策略 |
| --- | --- | --- | --- | --- |
| ≤ 128 MB | `总内存 × 5/16`（最低 `24MiB`，100MB 档 `31MiB`） | `80` | `2` | 逐包安装 + `--no-install-recommends` + 立即清缓存 |
| 129 – 256 MB | `总内存 × 45%` | `80` | `2` | 逐包安装 + `--no-install-recommends` + 立即清缓存 |
| 257 – 512 MB | `总内存 × 60%` | `90` | 默认 | `--no-install-recommends` + 立即清缓存 |
| > 512 MB | `总内存 × 75%` | `100` | 默认 | `--no-install-recommends` + 立即清缓存 |

---

## 文件路径说明

- 主脚本：`/usr/local/bin/sb`
- sing-box 核心：`/usr/local/bin/sing-box`
- 主配置（已禁用日志）：`/usr/local/etc/sing-box/config.json`
- Clash / Mihomo 完整订阅文件：`/usr/local/etc/sing-box/clash.yaml`（由 `clash.json` 纯 `jq` 渲染）
- 节点元数据：`/usr/local/etc/sing-box/metadata.json`
- 运行时目录（tmpfs）：`/run/singboxlite/`
