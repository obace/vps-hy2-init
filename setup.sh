#!/usr/bin/env bash
# ==============================================================================
# VPS One-Click Setup Script (Optimized for Hysteria 2 & VLESS-REALITY)
# Repository: https://github.com/obace/vps-hy2-init
# Features:
#   - Non-interactive Debian/Ubuntu package update (with dpkg lock wait) & core tools
#   - Idempotent 1GB Swap setup (container & Btrfs-safe, fallocate -> dd fallback)
#   - BBR + FQ pacing + TCP/UDP proxy tuning + NTP sync check
# ==============================================================================

set -euo pipefail

SWAP_FILE="/var/swap"
SWAP_SIZE_MB=1024
SYSCTL_FILE="/etc/sysctl.d/99-zz-hy2-bbr.conf"
AUTO_REBOOT=false

for arg in "$@"; do
  case "$arg" in
    --reboot)
      AUTO_REBOOT=true
      ;;
    --no-swap)
      SWAP_SIZE_MB=0
      ;;
    -h|--help)
      echo "Usage: $0 [--reboot] [--no-swap]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg"
      echo "Usage: $0 [--reboot] [--no-swap]"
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
  fallocate -l "${SWAP_SIZE_MB}M" "$SWAP_FILE" 2>/dev/null && \
    mkswap "$SWAP_FILE" >/dev/null 2>&1 && \
    activate_swap_file
}

try_create_swap_with_dd() {
  rm -f "$SWAP_FILE"
  dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_SIZE_MB" status=none 2>/dev/null && \
    mkswap "$SWAP_FILE" >/dev/null 2>&1 && \
    activate_swap_file
}

echo "=================================================="
echo "Starting VPS Setup (Hysteria 2 & VLESS-REALITY)..."
echo "=================================================="

# 1. Update & Upgrade Packages (wait up to 60s if apt-daily holds the lock)
echo "[1/5] Updating and upgrading packages..."
apt-get -o DPkg::Lock::Timeout=60 update -y
apt-get -o DPkg::Lock::Timeout=60 upgrade -y \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold"

# 2. Install Core Dependencies
echo "[2/5] Installing core dependencies..."
apt-get -o DPkg::Lock::Timeout=60 install -y --no-install-recommends \
  curl wget socat vim screen cron iptables unzip sudo git ca-certificates iproute2

# 3. Ensure NTP Time Synchronization (critical for REALITY / TLS handshakes)
echo "[3/5] Checking NTP time synchronization..."
if command -v timedatectl >/dev/null 2>&1; then
  timedatectl set-ntp true 2>/dev/null || true
fi

# 4. Configure Swap (idempotent, Btrfs & container-safe)
echo "[4/5] Configuring Swap..."
if [ "$SWAP_SIZE_MB" -eq 0 ]; then
  echo "Swap setup skipped (--no-swap)."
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
  if try_create_swap_with_fallocate || try_create_swap_with_dd; then
    echo "1GB Swap configured and activated."
  else
    rm -f "$SWAP_FILE"
    echo "Warning: Unable to enable Swap in this environment. Skipping."
  fi
fi

# 5. Enable BBR + FQ + Hysteria 2 (UDP) & REALITY (TCP) Tuning
echo "[5/5] Applying BBR & proxy sysctl tuning..."
modprobe tcp_bbr 2>/dev/null || true

# Clean conflicting keys from /etc/sysctl.conf if present
if [ -f /etc/sysctl.conf ]; then
  for key in \
    net.core.default_qdisc \
    net.ipv4.tcp_congestion_control \
    net.ipv4.tcp_slow_start_after_idle \
    net.ipv4.tcp_mtu_probing \
    net.core.rmem_max \
    net.core.wmem_max \
    net.core.rmem_default \
    net.core.wmem_default \
    vm.swappiness; do
    sed -i "/^[[:space:]]*${key}[[:space:]]*=/d" /etc/sysctl.conf
  done
fi

mkdir -p /etc/sysctl.d
cat > "$SYSCTL_FILE" << 'EOF'
# TCP BBR + FQ pacing (benefits both TCP/REALITY and Hysteria 2/QUIC pacing)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# TCP proxy tuning (improves VLESS / REALITY / SOCKS5 responsiveness & MTU traversal)
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1

# Increase UDP/socket buffer limits for Hysteria 2 (quic-go) & high-BDP TCP
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 262144
net.core.wmem_default = 262144

# Prefer RAM over Swap to avoid proxy latency spikes
vm.swappiness = 10
EOF

if sysctl -p "$SYSCTL_FILE"; then
  echo "Sysctl settings applied via $SYSCTL_FILE."
else
  echo "Warning: Some sysctl parameters could not be applied (possibly restricted in container)."
fi

echo "=================================================="
echo "Setup complete!"
echo "  TCP CC    : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')"
echo "  Qdisc     : $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')"
echo "  TCP Tuning: slow_start_after_idle=$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null || echo 'N/A'), mtu_probing=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 'N/A')"
echo "  Socket Max: rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 'N/A'), wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 'N/A')"
echo "  Swappiness: $(sysctl -n vm.swappiness 2>/dev/null || echo 'N/A')"

if [ "$AUTO_REBOOT" = true ]; then
  echo "System will reboot in 5 seconds..."
  sleep 5
  reboot
elif [ -f /var/run/reboot-required ]; then
  echo "Notice: System updates require a reboot (/var/run/reboot-required). Run 'reboot' when ready."
fi
echo "=================================================="
