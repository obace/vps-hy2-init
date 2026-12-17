#!/usr/bin/env bash
# ==============================================================================
# VPS One-Click Setup Script (Optimized for Hysteria 2 & VLESS-REALITY)
# Repository: https://github.com/obace/vps-hy2-init
# Features:
#   - Non-interactive Debian/Ubuntu package update (with dpkg lock & needrestart handling)
#   - Smart RAM-aware Swap setup (container, Btrfs CoW, & low-disk safe)
#   - BBR + FQ pacing + TCP/UDP 16MB buffers + low-latency proxy tuning
#   - Reliable NTP sync (auto-installs systemd-timesyncd if missing) & nofile limits
# ==============================================================================

set -euo pipefail

SWAP_FILE="/var/swap"
SWAP_SIZE_MB="auto"
SYSCTL_FILE="/etc/sysctl.d/99-zz-hy2-bbr.conf"
LIMITS_FILE="/etc/security/limits.d/99-proxy-nofile.conf"
SYSTEMD_LIMITS_FILE="/etc/systemd/system.conf.d/99-proxy-nofile.conf"
AUTO_REBOOT=false

usage() {
  echo "Usage: $0 [--reboot] [--no-swap] [--swap-size <MB>]"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --reboot)
      AUTO_REBOOT=true
      shift
      ;;
    --no-swap)
      SWAP_SIZE_MB=0
      shift
      ;;
    --swap-size)
      if [ $# -lt 2 ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
        echo "Error: --swap-size requires a non-negative integer (in MB)."
        exit 1
      fi
      SWAP_SIZE_MB="$2"
      shift 2
      ;;
    --swap-size=*)
      val="${1#*=}"
      if ! [[ "$val" =~ ^[0-9]+$ ]]; then
        echo "Error: --swap-size requires a non-negative integer (in MB)."
        exit 1
      fi
      SWAP_SIZE_MB="$val"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [ "${EUID}" -ne 0 ]; then
  echo "Error: Please run this script as root!"
  exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
  echo "Error: This script only supports Debian/Ubuntu systems with apt-get."
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

get_total_ram_mb() {
  awk '/^MemTotal:/ {printf "%d\n", $2 / 1024}' /proc/meminfo 2>/dev/null || echo 0
}

get_free_disk_mb() {
  df -Pm /var 2>/dev/null | awk 'NR==2 {print $4}' || echo 0
}

get_fs_type() {
  stat -f -c %T /var 2>/dev/null || df -PT /var 2>/dev/null | awk 'NR==2 {print $2}' || echo "unknown"
}

resolve_smart_swap_mb() {
  local ram_mb="$1"
  if [ "$ram_mb" -le 0 ]; then
    echo 1024
  elif [ "$ram_mb" -lt 1792 ]; then
    # <= 1GB class VPS (e.g. 256M / 512M / 1G) -> 1GB swap
    echo 1024
  elif [ "$ram_mb" -lt 3584 ]; then
    # 2GB class VPS -> 512MB emergency swap
    echo 512
  else
    # >= 4GB class VPS (e.g. 2C4G) -> no swap needed by default
    echo 0
  fi
}

activate_swap_file() {
  chmod 0600 "$SWAP_FILE"
  if swapon "$SWAP_FILE" 2>/dev/null; then
    if ! grep -q "^${SWAP_FILE}[[:space:]]" /etc/fstab; then
      echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
    fi
    return 0
  fi
  return 1
}

try_create_swap_with_fallocate() {
  local size_mb="$1"
  fallocate -l "${size_mb}M" "$SWAP_FILE" 2>/dev/null && \
    mkswap "$SWAP_FILE" >/dev/null 2>&1 && \
    activate_swap_file
}

try_create_swap_with_dd() {
  local size_mb="$1"
  local is_btrfs="${2:-false}"
  rm -f "$SWAP_FILE"
  if [ "$is_btrfs" = true ]; then
    truncate -s 0 "$SWAP_FILE" 2>/dev/null || touch "$SWAP_FILE"
    chattr +C "$SWAP_FILE" 2>/dev/null || true
  fi
  dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size_mb" status=none 2>/dev/null && \
    mkswap "$SWAP_FILE" >/dev/null 2>&1 && \
    activate_swap_file
}

echo "=================================================="
echo "Starting VPS Setup (Hysteria 2 & VLESS-REALITY)..."
echo "=================================================="

# 1. Update & Upgrade Packages (wait up to 60s if apt-daily holds the lock)
echo "[1/6] Updating and upgrading packages..."
apt-get -o DPkg::Lock::Timeout=60 update -y
apt-get -o DPkg::Lock::Timeout=60 upgrade -y \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold"

# 2. Install Core Dependencies
echo "[2/6] Installing core dependencies..."
apt-get -o DPkg::Lock::Timeout=60 install -y --no-install-recommends \
  curl wget socat vim screen cron iptables unzip sudo git ca-certificates iproute2

# 3. Ensure NTP Time Synchronization (critical for REALITY / TLS handshakes)
echo "[3/6] Checking NTP time synchronization..."
if command -v timedatectl >/dev/null 2>&1; then
  if ! systemctl is-active --quiet chrony 2>/dev/null && \
     ! systemctl is-active --quiet chronyd 2>/dev/null && \
     ! systemctl is-active --quiet systemd-timesyncd 2>/dev/null; then
    if ! systemctl list-unit-files systemd-timesyncd.service 2>/dev/null | grep -q systemd-timesyncd; then
      echo "Installing systemd-timesyncd for reliable NTP sync..."
      apt-get -o DPkg::Lock::Timeout=60 install -y --no-install-recommends systemd-timesyncd || true
    fi
    systemctl enable --now systemd-timesyncd 2>/dev/null || true
  fi
  timedatectl set-ntp true 2>/dev/null || true
fi

# 4. Smart Swap Configuration (RAM-aware, disk-safe, Btrfs & container-safe)
echo "[4/6] Configuring Swap..."
TOTAL_RAM_MB="$(get_total_ram_mb)"
TARGET_SWAP_MB="$SWAP_SIZE_MB"

if [ "$TARGET_SWAP_MB" = "auto" ]; then
  TARGET_SWAP_MB="$(resolve_smart_swap_mb "$TOTAL_RAM_MB")"
  echo "Detected RAM: ${TOTAL_RAM_MB} MB -> Recommended Swap: ${TARGET_SWAP_MB} MB"
fi

if [ "$TARGET_SWAP_MB" -eq 0 ]; then
  if [ "$SWAP_SIZE_MB" = "auto" ]; then
    echo "RAM is sufficient (>= 4GB class). Skipping Swap creation (use --swap-size to force)."
  else
    echo "Swap setup skipped (--no-swap / --swap-size 0)."
  fi
elif swapon --show --noheadings 2>/dev/null | grep -q .; then
  echo "Swap is already active:"
  swapon --show
elif [ -f "$SWAP_FILE" ]; then
  if activate_swap_file || (mkswap "$SWAP_FILE" >/dev/null 2>&1 && activate_swap_file); then
    echo "Existing swap file activated."
  else
    echo "Warning: Failed to activate existing swap (unsupported in container?). Skipping."
  fi
else
  FREE_DISK_MB="$(get_free_disk_mb)"
  if [ "$FREE_DISK_MB" -lt $((TARGET_SWAP_MB + 512)) ]; then
    if [ "$TARGET_SWAP_MB" -gt 512 ] && [ "$FREE_DISK_MB" -ge 1024 ]; then
      echo "Notice: Low free disk space (${FREE_DISK_MB} MB). Reducing Swap size to 512 MB."
      TARGET_SWAP_MB=512
    else
      echo "Warning: Insufficient free disk space on /var (${FREE_DISK_MB} MB). Skipping Swap."
      TARGET_SWAP_MB=0
    fi
  fi

  if [ "$TARGET_SWAP_MB" -gt 0 ]; then
    FS_TYPE="$(get_fs_type)"
    if [ "$FS_TYPE" = "btrfs" ]; then
      if try_create_swap_with_dd "$TARGET_SWAP_MB" true; then
        echo "${TARGET_SWAP_MB}MB Swap configured on Btrfs (CoW disabled) and activated."
      else
        rm -f "$SWAP_FILE"
        echo "Warning: Unable to enable Swap on Btrfs in this environment. Skipping."
      fi
    elif try_create_swap_with_fallocate "$TARGET_SWAP_MB" || try_create_swap_with_dd "$TARGET_SWAP_MB" false; then
      echo "${TARGET_SWAP_MB}MB Swap configured and activated."
    else
      rm -f "$SWAP_FILE"
      echo "Warning: Unable to enable Swap in this environment. Skipping."
    fi
  fi
fi

# 5. Increase Open File Descriptor Limits (nofile)
echo "[5/6] Configuring open file descriptor limits (nofile)..."
mkdir -p /etc/security/limits.d /etc/systemd/system.conf.d
cat > "$LIMITS_FILE" << 'EOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

cat > "$SYSTEMD_LIMITS_FILE" << 'EOF'
[Manager]
DefaultLimitNOFILE=1048576
EOF

if [ "$(ps -p 1 -o comm= 2>/dev/null || true)" = "systemd" ]; then
  systemctl daemon-reexec 2>/dev/null || true
fi

# 6. Enable BBR + FQ + Hysteria 2 (UDP) & REALITY (TCP) Tuning
echo "[6/6] Applying BBR & proxy sysctl tuning..."
modprobe tcp_bbr 2>/dev/null || true

# Clean conflicting keys from /etc/sysctl.conf if present
if [ -f /etc/sysctl.conf ]; then
  for key in \
    net.core.default_qdisc \
    net.ipv4.tcp_congestion_control \
    net.ipv4.tcp_slow_start_after_idle \
    net.ipv4.tcp_mtu_probing \
    net.ipv4.tcp_notsent_lowat \
    net.core.rmem_max \
    net.core.wmem_max \
    net.core.rmem_default \
    net.core.wmem_default \
    net.ipv4.tcp_rmem \
    net.ipv4.tcp_wmem \
    net.core.somaxconn \
    net.ipv4.tcp_max_syn_backlog \
    vm.swappiness; do
    sed -i "/^[[:space:]]*${key}[[:space:]]*=/d" /etc/sysctl.conf
  done
fi

mkdir -p /etc/sysctl.d
cat > "$SYSCTL_FILE" << 'EOF'
# TCP BBR + FQ pacing (benefits both TCP/REALITY and Hysteria 2/QUIC pacing)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# TCP proxy tuning (improves VLESS / REALITY / SOCKS5 responsiveness, bufferbloat & MTU traversal)
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384

# Socket & TCP/UDP buffer limits up to 16MB for Hysteria 2 (quic-go) & high-BDP REALITY TCP
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216

# Connection backlog tuning for concurrent proxy handshakes
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096

# Prefer RAM over Swap to avoid proxy latency spikes
vm.swappiness = 10
EOF

if sysctl -p "$SYSCTL_FILE"; then
  echo "Sysctl settings applied via $SYSCTL_FILE."
else
  echo "Warning: Some sysctl parameters could not be applied (possibly restricted in container)."
fi

SWAP_STATUS="$(swapon --show --noheadings 2>/dev/null | awk 'NR>1{printf "; "} {printf "%s %s (%s)", $1, $3, $2}')"
[ -n "$SWAP_STATUS" ] || SWAP_STATUS="None"

echo "=================================================="
echo "Setup complete!"
echo "  RAM       : ${TOTAL_RAM_MB} MB"
echo "  Swap      : ${SWAP_STATUS}"
echo "  Time/NTP  : $(date -u '+%Y-%m-%d %H:%M:%S UTC') (synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo 'N/A'))"
echo "  TCP CC    : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')"
echo "  Qdisc     : $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')"
echo "  TCP R/W   : rmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo 'N/A') | wmem=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || echo 'N/A')"
echo "  Socket Max: rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 'N/A'), wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 'N/A')"
echo "  Backlog   : somaxconn=$(sysctl -n net.core.somaxconn 2>/dev/null || echo 'N/A'), syn_backlog=$(sysctl -n net.ipv4.tcp_max_syn_backlog 2>/dev/null || echo 'N/A')"
echo "  Swappiness: $(sysctl -n vm.swappiness 2>/dev/null || echo 'N/A')"

if [ "$AUTO_REBOOT" = true ]; then
  echo "System will reboot in 5 seconds..."
  sleep 5
  reboot
elif [ -f /var/run/reboot-required ]; then
  echo "Notice: System updates require a reboot (/var/run/reboot-required). Run 'reboot' when ready."
fi
echo "=================================================="
