# vps-hy2-init

面向 Debian / Ubuntu VPS 的一键初始化脚本，同时针对 **Hysteria 2 (QUIC/UDP)** 与 **VLESS + Vision + REALITY (TCP)** 节点场景进行了优化。

## 一键运行

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/obace/vps-hy2-init/main/setup.sh)
```

### 可选参数

- `--reboot`：执行完成后自动重启（默认不强制断开 SSH，仅在需要时提示重启）
- `--no-swap`：跳过创建 1GB Swap

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/obace/vps-hy2-init/main/setup.sh) --reboot
```

## 脚本内容与优化说明

1. **非交互式系统更新与常用工具安装**：自动配置 `DEBIAN_FRONTEND=noninteractive` 与 `DPkg::Lock::Timeout=60`（避免新开机后台 `apt-daily` 锁冲突），使用 `--no-install-recommends` 精简安装常用工具。
2. **NTP 时间同步**：尝试启用 `timedatectl set-ntp true`，防止系统时间偏差导致 REALITY / TLS 握手失败。
3. **容器与 Btrfs 兼容的 1GB Swap**：具备幂等检查；先尝试 `fallocate` + `swapon`，失败（如 Btrfs 文件系统）自动清理并回退到 `dd`，在无权限容器中安全跳过。
4. **BBR + FQ + Hysteria 2 (UDP) & REALITY (TCP) 内核调优**（写入 `/etc/sysctl.d/99-zz-hy2-bbr.conf`）：
   - `net.core.default_qdisc = fq` 与 `net.ipv4.tcp_congestion_control = bbr`：启用 BBR，同时 `fq` 利于 TCP 与 QUIC/hy2 平滑发包。
   - `net.ipv4.tcp_slow_start_after_idle = 0` 与 `net.ipv4.tcp_mtu_probing = 1`：优化 REALITY / TCP 代理长连接复用响应与跨国 MTU 探测。
   - `net.core.rmem_max = 16777216` / `net.core.wmem_max = 16777216`：提高 UDP/Socket 收发缓冲区上限至 16MB，解决 `quic-go` 常见的 receive buffer 不足警告。
   - `vm.swappiness = 10`：降低换出到 Swap 的倾向，减少代理进程延迟抖动。
