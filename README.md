# vps-hy2-init

面向 Debian / Ubuntu VPS 的一键初始化脚本，同时针对 **Hysteria 2 (QUIC/UDP)** 与 **VLESS + Vision + REALITY (TCP)** 节点场景进行了优化。

## 一键运行

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/obace/vps-hy2-init/main/setup.sh)
```

### 可选参数

- `--reboot`：执行完成后自动重启（默认不强制断开 SSH，仅在需要时提示重启）
- `--no-swap`：强制跳过创建 Swap
- `--swap-size <MB>`：手动指定 Swap 大小（单位 MB，例如 `--swap-size 2048`）

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/obace/vps-hy2-init/main/setup.sh) --reboot
```

## 脚本内容与优化说明

1. **非交互式系统更新与常用工具安装**：自动配置 `DEBIAN_FRONTEND=noninteractive`、`NEEDRESTART_MODE=a` 与 `DPkg::Lock::Timeout=60`（避免新开机后台 `apt-daily` 锁冲突与 Ubuntu `needrestart` 阻塞），使用 `--no-install-recommends` 精简安装常用工具。
2. **可靠 NTP 时间同步**：自动检测是否运行 `chrony` / `systemd-timesyncd`，最小化镜像缺失服务时自动补装 `systemd-timesyncd` 并开启 `timedatectl set-ntp true`，防止时间偏差导致 REALITY / TLS 握手失败。
3. **智能内存检测与安全的 Swap 配置**：
   - 自动根据 `/proc/meminfo` 检测物理内存决定默认 Swap 策略：
     - **<= 1GB 级别机型**（如 512M / 1G）：自动创建 **1024 MB** Swap，防止 `apt` 升级或内存峰值 OOM；
     - **2GB 级别机型**：自动创建 **512 MB** 应急 Swap；
     - **>= 4GB 级别机型**（如 2C4G）：**默认不创建 Swap**，避免代理节点产生不必要的磁盘换页延迟（如需强制开启可传 `--swap-size <MB>`）。
   - 创建前自动检查 `/var` 剩余磁盘空间避免写满小盘；兼容 Btrfs（自动设置 `chattr +C` 禁用 CoW 后 `dd` 创建）与普通文件系统（`fallocate` 优先并回退 `dd`），在无权限容器中安全跳过。
4. **文件句柄上限提升（`nofile`）**：写入 `/etc/security/limits.d/99-proxy-nofile.conf` 与 `/etc/systemd/system.conf.d/99-proxy-nofile.conf`，将默认最大打开文件数提升至 `1048576`，避免 Hysteria 2 / Xray 高并发连接报 `too many open files`。
5. **BBR + FQ + Hysteria 2 (UDP) & REALITY (TCP) 内核调优**（写入 `/etc/sysctl.d/99-zz-hy2-bbr.conf`）：
   - `net.core.default_qdisc = fq` 与 `net.ipv4.tcp_congestion_control = bbr`：启用 BBR，同时 `fq` 利于 TCP 与 QUIC/hy2 平滑发包。
   - `net.ipv4.tcp_slow_start_after_idle = 0`、`net.ipv4.tcp_mtu_probing = 1` 与 `net.ipv4.tcp_notsent_lowat = 16384`：优化 REALITY / TCP 代理长连接复用、跨国 MTU 探测与缓冲区低延迟响应。
   - `net.core.rmem_max` / `wmem_max = 16777216` 以及 `net.ipv4.tcp_rmem` / `tcp_wmem` 上限 `16777216`：同时满足 `quic-go` UDP 缓冲与高 BDP 跨国 TCP 窗口自动调优。
   - `net.core.somaxconn = 4096` 与 `net.ipv4.tcp_max_syn_backlog = 4096`：提升高并发握手队列上限。
   - `vm.swappiness = 10`：降低换出到 Swap 的倾向，减少代理进程延迟抖动。
