#!/bin/bash
set -euo pipefail

# ==============================================================================
# === CONFIGURATION (defaults, override via ./config.env next to script) ===
# === Split-IP (INBOUND/OUTBOUND) — только авто-детект, хардкода адресов нет ===
# ==============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Logging
LOG_FILE="/root/new-server.log"

# System settings
SWAP_SIZE_MB=512
# Silent liveness endpoint for host pollers (see configure_liveness_probe).
LIVENESS_PORT="${LIVENESS_PORT:-22220}"
# The endpoint is open to the world on purpose: it answers ONLY to a client
# that greets with "GOPROXY-LIVE v1 <token>". Everyone else gets silence and
# nothing is logged. Same token goes into [Network] LivenessToken on pollers.
LIVENESS_TOKEN="${LIVENESS_TOKEN:-}"

SSH_PORTS=(22 24940)

# Security & Fail2ban (secret: real value comes from config.env inside the archive)
F2B_IGNORE_IPS="__SET_IN_CONFIG_ENV__"
F2B_BANTIME="30d"
F2B_FINDTIME="1440m"
F2B_MAXRETRY=4

# Setup Archive
SETUP_ARCHIVE_URL="https://raw.githubusercontent.com/hummer74/new-server/main/setarc.7z"

# Reverse SSH Tunnel, jumper x (secret: real host comes from config.env inside the archive)
ROUTER_USER="tunneluser"
ROUTER_HOST="__SET_IN_CONFIG_ENV__"
ROUTER_PORT=24930
# Reverse SSH Tunnel, jumper z (secret: real host comes from config.env inside the archive)
Z_ROUTER_USER="tunneluser"
Z_ROUTER_HOST="__SET_IN_CONFIG_ENV__"
Z_ROUTER_PORT=24940

# Tailscale (optional step: local file next to script wins, else URL)
TAILSCALE_INSTALL_URL="https://raw.githubusercontent.com/hummer74/new-server/main/tailscale-insall.sh"

# Locale
SYSTEM_LANG="ru_RU.UTF-8"

# Override defaults from config.env if present (script dir or /root/)
if [ -f "$SCRIPT_DIR/config.env" ]; then
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/config.env"
elif [ -f /root/config.env ]; then
    # shellcheck disable=SC1091
    source /root/config.env
fi
# ==============================================================================
# === GLOBAL STATE VARIABLES ===
# ==============================================================================
DEBIAN_VERSION_ID=""
DEBIAN_CODENAME=""
INBOUND_IP=""
OUTBOUND_IP=""
USE_SPLIT_NETWORK="false"
NEW_HOSTNAME=""
MASTER_PASSWORD=""

# ==============================================================================
# === FUNCTIONS ===
# ==============================================================================

init_logging() {
    exec 3>&1 4>&2
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo "=== Script started at $(date '+%Y-%m-%d %H:%M:%S') ===" >&3
    echo "=== new-server run started at $(date '+%Y-%m-%d %H:%M:%S') (goes to log; re-runs append below) ==="
}

check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "This script must be run as root."
        exit 1
    fi
}

# Robust Debian major release: VERSION_ID -> /etc/debian_version ->
# lsb_release -> APT deb822 feature probe. Prints 0 when undetected
# (Debian testing/unstable have empty VERSION_ID).
debian_major() {
    local v="${VERSION_ID:-}"
    if [[ "$v" =~ ^([0-9]+) ]]; then
        echo "${BASH_REMATCH[1]}"
        return 0
    fi
    if [ -f /etc/debian_version ]; then
        v=$(cut -d. -f1 /etc/debian_version 2>/dev/null || true)
        if [[ "$v" =~ ^[0-9]+$ ]]; then
            echo "$v"
            return 0
        fi
    fi
    if command -v lsb_release >/dev/null 2>&1; then
        v=$(lsb_release -rs 2>/dev/null | cut -d. -f1 || true)
        if [[ "$v" =~ ^[0-9]+$ ]]; then
            echo "$v"
            return 0
        fi
    fi
    if apt-get --help 2>/dev/null | grep -q "deb822"; then
        echo "12"
        return 0
    fi
    echo "0"
    return 0
}

detect_os() {
    if [ -f /etc/os-release ]; then
        source /etc/os-release
        # On Debian testing/unstable, VERSION_ID might be empty. Default to 0.
        DEBIAN_VERSION_ID="${VERSION_ID:-0}"
        if [ -z "${VERSION_CODENAME:-}" ] && [ -n "${VERSION:-}" ]; then
            DEBIAN_CODENAME=$(echo "$VERSION" | sed -n 's/.*(\(.*\)).*/\1/p')
        else
            DEBIAN_CODENAME="${VERSION_CODENAME:-unknown}"
        fi
    else
        echo "Error: Failed to determine Debian version (/etc/os-release not found)."
        exit 1
    fi

    if [ "$DEBIAN_CODENAME" = "unknown" ]; then
        echo "Error: Failed to determine Debian codename."
        exit 1
    fi
    if [ "${ID:-}" != "debian" ]; then
        echo "Error: only Debian is supported (detected ID=${ID:-unknown})."
        exit 1
    fi
    local DEB_MAJOR
    DEB_MAJOR=$(debian_major)
    case "$DEB_MAJOR" in
        6|7|8|9|10)
            echo "Error: Debian 11+ required (detected $DEB_MAJOR; 6-10 are cut off)."
            exit 1
            ;;
        0)
            echo "WARNING: Debian release undetected (testing/unstable?). Continuing as modern Debian."
            ;;
    esac
    echo "Detected OS: ${PRETTY_NAME:-$NAME $VERSION} (codename: $DEBIAN_CODENAME)"
}

configure_network_ips() {
    echo "--- Network Analysis ---"
    # All global IPv4 addresses on all interfaces (route-based src yields only
    # ONE address, so it must not be the primary source for split detection).
    IPV4_LIST=($(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | sort -u))
    if [ "${#IPV4_LIST[@]}" -eq 0 ]; then
        IPV4_LIST=($(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || ip -4 addr show | grep inet | grep -v '127.0.0.1' | awk '{print $2}' | cut -d/ -f1))
    fi
    NUM_IPS=${#IPV4_LIST[@]}

    if [ "$NUM_IPS" -gt 1 ]; then
        echo "Found multiple IPv4 addresses:"
        for i in "${!IPV4_LIST[@]}"; do
            echo "[$i] ${IPV4_LIST[$i]}"
        done
        
        while true; do
            read -p "Do you want to use Inbound/Outbound split technology? (Y/N): " use_split || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
            case "$use_split" in
                [Yy]*) USE_SPLIT_NETWORK="true"; break ;;
                [Nn]*) break ;;
                *) echo "Invalid input. Please enter exactly Y or N." ;;
            esac
        done

        if [ "$USE_SPLIT_NETWORK" == "true" ]; then
            if [ "$NUM_IPS" -eq 2 ]; then
                INBOUND_IP=${IPV4_LIST[0]}
                OUTBOUND_IP=${IPV4_LIST[1]}
                echo "Auto-selected: Inbound=$INBOUND_IP, Outbound=$OUTBOUND_IP"
                while true; do
                    read -p "Swap them? (y/N): " swap_choice || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
                    case "$swap_choice" in
                        [Yy]*) INBOUND_IP=${IPV4_LIST[1]}; OUTBOUND_IP=${IPV4_LIST[0]}; echo "Swapped: Inbound=$INBOUND_IP, Outbound=$OUTBOUND_IP"; break ;;
                        [Nn]*|"") break ;;
                        *) echo "Invalid input. Please enter exactly y or N." ;;
                    esac
                done
            else
                MAX_IDX=$((NUM_IPS - 1))
                while true; do
                    read -p "Select index for INBOUND IP (0-$MAX_IDX): " in_idx || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
                    if [[ "$in_idx" =~ ^[0-9]+$ ]] && [ "$in_idx" -ge 0 ] && [ "$in_idx" -le "$MAX_IDX" ]; then
                        INBOUND_IP=${IPV4_LIST[$in_idx]}
                        break
                    else
                        echo "Invalid index."
                    fi
                done
                while true; do
                    read -p "Select index for OUTBOUND IP (0-$MAX_IDX): " out_idx || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
                    if [[ "$out_idx" =~ ^[0-9]+$ ]] && [ "$out_idx" -ge 0 ] && [ "$out_idx" -le "$MAX_IDX" ]; then
                        if [ "${IPV4_LIST[$out_idx]}" == "$INBOUND_IP" ]; then
                            echo "INBOUND and OUTBOUND must be different addresses."
                        else
                            OUTBOUND_IP=${IPV4_LIST[$out_idx]}
                            break
                        fi
                    else
                        echo "Invalid index."
                    fi
                done
            fi
        else
            INBOUND_IP=${IPV4_LIST[0]:-""}
            OUTBOUND_IP=${IPV4_LIST[0]:-""}
        fi
    else
        INBOUND_IP=${IPV4_LIST[0]:-""}
        OUTBOUND_IP=${IPV4_LIST[0]:-""}
    fi

    if [ -z "$INBOUND_IP" ]; then
        # No local global IPv4 found. curl may not even be installed yet
        # (install_packages runs later), so probe carefully and never
        # silently substitute 127.0.0.1 — that would bind SSH to loopback.
        if command -v curl >/dev/null 2>&1; then
            INBOUND_IP=$(curl -4 -s --max-time 5 ifconfig.me 2>/dev/null || true)
        fi
        if [ -z "$INBOUND_IP" ]; then
            echo "WARNING: could not detect any IPv4 address; leaving INBOUND empty (sshd will listen on all interfaces)."
            INBOUND_IP=""
        fi
    fi
    if [ -z "$OUTBOUND_IP" ]; then
        OUTBOUND_IP="$INBOUND_IP"
    fi
    # Validate AFTER the curl fallback: boxes behind NAT get a public IP that
    # is not assigned to any local interface. Pinning sshd/UFW/SNAT to it
    # would fail or blackhole traffic, so drop it (sshd then listens on all).
    if [ -n "$INBOUND_IP" ] && ! ip -4 addr show | grep -qw "$INBOUND_IP"; then
        echo "WARNING: $INBOUND_IP is not assigned locally (NAT?) — not pinning services to it."
        if [ "$OUTBOUND_IP" == "$INBOUND_IP" ]; then
            OUTBOUND_IP=""
        fi
        INBOUND_IP=""
    fi

    cat > /root/.network_config <<EOF
USE_SPLIT_NETWORK=$USE_SPLIT_NETWORK
INBOUND_IP=$INBOUND_IP
OUTBOUND_IP=$OUTBOUND_IP
EOF
}

fix_apt_sources() {
    echo "Checking and fixing APT sources..."
    # Only stock Debian files are moved; third-party repos (tailscale.list etc.) stay.
    if [ -d /etc/apt/sources.list.d ]; then
        for src in /etc/apt/sources.list.d/debian.sources; do
            if [ -f "$src" ]; then
                echo "Found deb822 file: $src - moving to /root/apt-backups/"
                mkdir -p /root/apt-backups
                mv "$src" "/root/apt-backups/$(basename "$src").bak-$(date +%Y%m%d%H%M%S)"
            fi
        done
        for listfile in /etc/apt/sources.list.d/debian.list; do
            if [ -f "$listfile" ]; then
                echo "Removing conflicting .list file: $listfile"
                mkdir -p /root/apt-backups
                mv "$listfile" "/root/apt-backups/$(basename "$listfile").bak-$(date +%Y%m%d%H%M%S)"
            fi
        done
    fi

    cat > /etc/apt/sources.list <<EOF
deb http://deb.debian.org/debian ${DEBIAN_CODENAME} main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${DEBIAN_CODENAME}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${DEBIAN_CODENAME}-security main contrib non-free non-free-firmware
EOF

    # Remove non-free-firmware only for Debian versions strictly older than 12
    if [[ "$DEBIAN_VERSION_ID" =~ ^(8|9|10|11)$ ]]; then
        sed -i 's/ non-free-firmware//g' /etc/apt/sources.list
    fi

    sed -i '/-backports/d' /etc/apt/sources.list 2>/dev/null || true
    echo "APT sources fixed."
}

# Fresh cloud images run cloud-init / unattended-upgrades in the background,
# holding the dpkg/apt locks. Starting apt while they hold the lock kills the
# script instantly (observed live: pid 834). Wait bounded, then proceed.
wait_for_apt_lock() {
    echo "# Waiting for dpkg/apt locks (cloud-init, unattended-upgrades)..."
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 \
       || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
        sleep 5
        waited=$((waited + 5))
        if [ "$waited" -ge 300 ]; then
            echo "WARNING: apt lock still held after ${waited}s — proceeding anyway."
            break
        fi
    done
    if command -v cloud-init >/dev/null 2>&1; then
        cloud-init status --wait >/dev/null 2>&1 || true
    fi
}

update_system() {
    echo "# Install all updates."
    wait_for_apt_lock
    dpkg --configure -a
    apt-get clean && rm -rf /var/lib/apt/lists/*
    echo "# Updating package lists..."
    apt-get update -y || { echo "ERROR: apt update failed"; exit 1; }
    echo "# Full upgrade..."
    DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y -o Dpkg::Options::="--force-confold" || { echo "ERROR: apt full-upgrade failed"; exit 1; }
    apt-get autoremove -y && apt-get autoclean
    apt-get autoremove --purge -y
    echo ""
}

setup_swap() {
    local SWAP_FILE="/swapfile"
    if swapon --show=NAME --noheadings --raw | grep -q "^${SWAP_FILE}$"; then
        echo "Swap file $SWAP_FILE is already active. Skipping swap creation."
        if ! grep -qF "$SWAP_FILE" /etc/fstab; then
            cp /etc/fstab /etc/fstab.bak.$(date +%Y%m%d%H%M%S)
            echo "$SWAP_FILE none swap sw 0 0" >> /etc/fstab
            echo "Added swap entry to /etc/fstab."
        fi
    else
        echo "# Creating swap file (${SWAP_SIZE_MB} MB)..."
        if [ -f "$SWAP_FILE" ]; then
            swapoff "$SWAP_FILE" 2>/dev/null || true
            rm -f "$SWAP_FILE"
        fi
        if fallocate -l "${SWAP_SIZE_MB}M" "$SWAP_FILE" 2>/dev/null; then
            echo "Using fallocate."
        else
            echo "fallocate not supported, using dd..."
            dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_SIZE_MB" status=progress
        fi
        chmod 600 "$SWAP_FILE"
        mkswap "$SWAP_FILE"
        swapon "$SWAP_FILE"
        cp /etc/fstab /etc/fstab.bak.$(date +%Y%m%d%H%M%S)
        sed -i "\\#^$SWAP_FILE#d" /etc/fstab
        echo "$SWAP_FILE none swap sw 0 0" >> /etc/fstab
        echo "Swap configured."
    fi
}

ask_hostname() {
    printf "\\033[33m# Change PRETTY hostname!!!\\033[0m\\n"
    while true; do
        read -p "Type new PRETTY hostname here: " NEW_HOSTNAME || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
        if [ -n "$NEW_HOSTNAME" ]; then
            break
        else
            echo "Hostname cannot be empty. Please enter a valid name."
        fi
    done
    hostnamectl set-hostname "$NEW_HOSTNAME" --pretty
    echo ""
}

harden_network() {
    echo "IPv6 stays ENABLED. Blocking echo/probing, enabling forwarding..."
    # One-time cleanup of legacy hardening from older runs (IPv6 used to be
    # disabled via GRUB/modprobe; without cleanup the report below would lie).
    if [ -f /etc/default/grub ] && grep -q "ipv6.disable=1" /etc/default/grub 2>/dev/null; then
        echo "Removing legacy ipv6.disable=1 from GRUB..."
        sed -i 's/ *ipv6.disable=1//g' /etc/default/grub
        update-grub || true
    fi
    if [ -f /etc/modprobe.d/blacklist-ipv6.conf ] && grep -q "blacklist[[:space:]]\+ipv6" /etc/modprobe.d/blacklist-ipv6.conf 2>/dev/null; then
        echo "Removing legacy IPv6 modprobe blacklist..."
        rm -f /etc/modprobe.d/blacklist-ipv6.conf
        update-initramfs -u || true
    fi
    # Stale per-interface IPv6 kill-switches from older script versions.
    # Policy is IPv6 ENABLED; these drop-ins contradict 99-hardened.conf.
    for stale in /etc/sysctl.d/11-disable-ipv6.conf /etc/sysctl.d/12-disable-ipv6.conf; do
        if [ -f "$stale" ]; then
            echo "Removing stale $stale (IPv6 stays enabled)..."
            rm -f "$stale"
        fi
    done
    cat > /etc/sysctl.d/99-hardened.conf <<EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.icmp_echo_ignore_all = 1
net.ipv6.icmp.echo_ignore_all = 1
EOF
    sysctl --system

    if systemctl is-active --quiet exim4 2>/dev/null || systemctl is-failed --quiet exim4 2>/dev/null; then
        systemctl stop exim4 2>/dev/null || true
        systemctl disable exim4 2>/dev/null || true
    fi
}

configure_ssh() {
    echo ""
    printf "\\033[33m# Configure SSH to listen on specified ports.\\033[0m\\n"
    mkdir -p /etc/ssh/sshd_config.d
    
    > /etc/ssh/sshd_config.d/99-custom.conf
    for port in "${SSH_PORTS[@]}"; do
        echo "Port $port" >> /etc/ssh/sshd_config.d/99-custom.conf
    done

    cat >> /etc/ssh/sshd_config.d/99-custom.conf <<EOF
$([ "$USE_SPLIT_NETWORK" == "true" ] && echo "ListenAddress 127.0.0.1" || true)
$([ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "$INBOUND_IP" ] && echo "ListenAddress $INBOUND_IP" || true)
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
EOF

    if ! grep -q "^Include /etc/ssh/sshd_config.d/\*.conf" /etc/ssh/sshd_config; then
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi
    # Drop stock Port lines so only 99-custom.conf defines ports (idempotent)
    if grep -q "^Port " /etc/ssh/sshd_config; then
        cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)
        sed -i '/^Port /d' /etc/ssh/sshd_config
    fi

    if sshd -t; then
        systemctl reload ssh
        echo "SSH service reloaded successfully."
    else
        echo "SSH configuration syntax error. Reload aborted."
    fi
    echo ""
}

install_packages() {
    echo "# Install standard tools and security packages..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y sudo ufw cron rsyslog mc curl wget unzip p7zip-full htop unattended-upgrades apt-listchanges bsd-mailx iptables fail2ban dos2unix locales screen dnsutils openssl gpg autossh socat python3-systemd git nftables wireguard-tools jq needrestart || { echo "ERROR: package installation failed"; exit 1; }
}

configure_locales() {
    echo "Set UTF-8 locales."
    locale-gen en_US.UTF-8 ru_RU.UTF-8
    if ! locale -a | grep -qi "ru_ru\.utf8\|ru_ru\.utf-8"; then
        echo "ru_RU.UTF-8 not found, forcing generation..."
        sed -i 's/^# ru_RU.UTF-8/ru_RU.UTF-8/' /etc/locale.gen
        locale-gen ru_RU.UTF-8
    fi
    cat > /etc/default/locale <<EOF
LANG=$SYSTEM_LANG
EOF
    if ! grep -q "^LANG=" /etc/environment 2>/dev/null; then
        echo "LANG=$SYSTEM_LANG" >> /etc/environment
    fi
    export LANG="$SYSTEM_LANG"
    unset LC_ALL LC_CTYPE LC_MESSAGES 2>/dev/null || true
    echo ""
}

configure_fail2ban() {
    echo "Configuring Fail2ban..."
    systemctl enable fail2ban.service || echo "WARNING: enable fail2ban failed (continuing)."
    cat > /etc/fail2ban/fail2ban.local <<EOF
[Definition]
allowipv6 = auto
EOF

    local ignore_ips="$F2B_IGNORE_IPS"
    if [ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "$INBOUND_IP" ]; then
        ignore_ips="$INBOUND_IP $OUTBOUND_IP $ignore_ips"
    fi

    # Fix logic for missing logpath in newer Debian
    local f2b_sshd_log=""
    if [[ "$DEBIAN_VERSION_ID" =~ ^(8|9|10|11)$ ]]; then
        f2b_sshd_log="logpath = %(sshd_log)s"
    fi

    local f2b_backend_line=""
    if ! [[ "$DEBIAN_VERSION_ID" =~ ^(8|9|10|11)$ ]]; then
        f2b_backend_line="backend = systemd"
    fi

    local ports_csv=$(IFS=,; echo "${SSH_PORTS[*]}")

    cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime = $F2B_BANTIME
findtime = $F2B_FINDTIME
maxretry = $F2B_MAXRETRY
ignoreip = $ignore_ips
$f2b_backend_line

[sshd]
enabled = true
port = $ports_csv
$f2b_sshd_log
EOF

    if fail2ban-client -t >/dev/null 2>&1; then
        systemctl restart fail2ban.service || echo "WARNING: Fail2ban failed to start."
        sleep 2
        if systemctl is-active --quiet fail2ban.service; then
            echo "Fail2ban is active and protecting SSH."
        else
            echo "WARNING: Fail2ban failed to start."
        fi
    else
        echo "ERROR: Fail2ban configuration invalid."
        exit 1
    fi
    echo ""
}

configure_unattended_upgrades() {
    echo "# Configuring unattended-upgrades..."
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<EOF
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    cat > /etc/apt/apt.conf.d/50unattended-upgrades <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::Mail "root";
Unattended-Upgrade::MailOnlyOnError "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "00:01";
EOF
    systemctl enable unattended-upgrades || echo "WARNING: enable unattended-upgrades failed (continuing)."
    systemctl restart unattended-upgrades || echo "WARNING: restart unattended-upgrades failed (continuing)."
    echo ""
}

# Log limits: 1MB, rotate by size, keep 1 old copy. Syslog untouched by design.
# Mirror of log-limits.sh (keep in sync).
configure_log_limits() {
    echo "# Setting log size limits (1MB, rotate 1)..."

    cat > /etc/logrotate.d/fleet <<'EOF'
/root/new-server.log /root/reverse_ssh.log /root/auto-update.log {
    weekly
    minsize 1M
    rotate 1
    compress
    missingok
    notifempty
    copytruncate
}
EOF

    cat > /etc/logrotate.d/fail2ban <<'EOF'
/var/log/fail2ban.log {
    weekly
    minsize 1M
    rotate 1
    compress
    missingok
    notifempty
    create 640 root adm
    postrotate
        fail2ban-client flushlogs 1>/dev/null || true
    endscript
}
EOF

    cat > /etc/logrotate.d/unattended-upgrades <<'EOF'
/var/log/unattended-upgrades/unattended-upgrades.log
/var/log/unattended-upgrades/unattended-upgrades-dpkg.log
/var/log/unattended-upgrades/unattended-upgrades-shutdown.log
{
    weekly
    minsize 1M
    rotate 1
    compress
    missingok
    notifempty
    copytruncate
}
EOF

    cat > /etc/logrotate.d/ufw <<'EOF'
/var/log/ufw.log
{
    weekly
    minsize 1M
    rotate 1
    compress
    missingok
    notifempty
    copytruncate
}
EOF

    for _lc in fleet fail2ban unattended-upgrades ufw; do
        logrotate -d "/etc/logrotate.d/$_lc" >/dev/null 2>&1 \
            || echo "WARNING: logrotate config $_lc invalid."
    done
    unset _lc

    if command -v docker >/dev/null 2>&1; then
        BEFORE=$(docker ps --format '{{.Names}}' 2>/dev/null | sort)
        if [ ! -f /etc/docker/daemon.json ]; then
            echo '{}' > /etc/docker/daemon.json
        fi
        DOUT=$(python3 - /etc/docker/daemon.json <<'PYEOF'
import json, shutil, sys
p = sys.argv[1]
try:
    with open(p) as f:
        cfg = json.load(f)
except (FileNotFoundError, ValueError):
    cfg = {}
opts = cfg.setdefault("log-opts", {})
if opts.get("max-size") == "1m" and opts.get("max-file") == "2":
    print("already ok")
else:
    shutil.copy(p, p + ".bak")
    opts["max-size"] = "1m"
    opts["max-file"] = "2"
    with open(p, "w") as f:
        json.dump(cfg, f, indent=4)
    print("updated")
PYEOF
)
        echo "daemon.json: $DOUT"
        if [ "$DOUT" = "updated" ]; then
            if systemctl is-active --quiet docker; then
                systemctl restart docker
                sleep 5
                AFTER=$(docker ps --format '{{.Names}}' 2>/dev/null | sort)
                if [ "$BEFORE" = "$AFTER" ]; then
                    echo "docker restarted, all containers back."
                else
                    echo "WARNING: container set changed after restart. Before: [$BEFORE] After: [$AFTER]"
                fi
            else
                echo "docker not running, caps will apply on next start."
            fi
        fi
    else
        echo "no docker here, skipping log-opts."
    fi

    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=10M\n' > /etc/systemd/journald.conf.d/fleet.conf
    systemctl restart systemd-journald
    journalctl --rotate >/dev/null 2>&1 || true
    journalctl --vacuum-size=10M >/dev/null 2>&1 || true
    journalctl --disk-usage
    echo ""
}

configure_profile() {
    if ! grep -q 'mc-interactive-guard' ~/.profile; then
        cat >> ~/.profile << 'EOF'

# mc-interactive-guard: only for interactive shells (keeps scp/sftp working)
[[ $- == *i* ]] && { sudo mc 2>/dev/null; }
EOF
    fi
}

ask_master_password_and_extract() {
    wget -O setarc.7z "$SETUP_ARCHIVE_URL"
    if [ ! -s setarc.7z ]; then
        echo "Error: downloaded file is empty"
        exit 1
    fi

    MASTER_PASSWORD=""
    # Preserve live SSH access: setarc.7z carries its own .ssh/authorized_keys
    # and '7za x -aoa' below would silently replace ours -> instant lockout.
    # Stash ours now, merge back after extraction.
    local KEPT_KEYS=""
    if [ -f ~/.ssh/authorized_keys ]; then
        KEPT_KEYS=$(mktemp)
        cp ~/.ssh/authorized_keys "$KEPT_KEYS"
        echo "Live authorized_keys stashed (${KEPT_KEYS})."
    fi
    # NOTE: 7za receives the password via -p, so it is briefly visible in the
    # process list (ps) during extraction. Unavoidable with p7zip CLI.
    for attempt in {1..5}; do
        read -s -p "Enter master password for setup & user (attempt $attempt/5): " MASTER_PASSWORD || { echo; echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
        echo
        if 7za x -p"$MASTER_PASSWORD" setarc.7z -aoa >/dev/null 2>&1; then
            echo "Archive extracted successfully."
            break
        else
            echo "Wrong password."
            if [ $attempt -eq 5 ]; then
                echo "Failed to extract archive after 5 attempts. Exiting."
                exit 1
            fi
        fi
    done
    rm -f setarc.7z

    echo "Fixing permissions..."
    chmod 700 ~/.config/htop 2>/dev/null || true
    chmod 700 ~/.config/mc 2>/dev/null || true
    chmod 700 ~/.ssh
    # '|| true' appended to prevent script crash due to 'set -e' if mask matches nothing
    chmod 600 ~/.ssh/* 2>/dev/null || true
    chmod 644 ~/.ssh/*.pub 2>/dev/null || true
    chmod 600 ~/.ssh/authorized_keys 2>/dev/null || true
    chmod 644 ~/.ssh/known_hosts 2>/dev/null || true
    chmod 644 ~/.ssh/config 2>/dev/null || true
    chmod +x ~/*.sh 2>/dev/null || true
    # ------------------------------------------------------------------
    # SSH key audit: show what is already in authorized_keys before install
    # and let the operator decide what to do with keys that are NOT from
    # the setup archive. Dedupe is by key material (type+base64), so CRLF
    # or spacing differences no longer produce duplicates; option-prefixed
    # lines (restrict,command=...) are preserved verbatim.
    # ------------------------------------------------------------------
    if [ -n "${KEPT_KEYS:-}" ] && [ -f "$KEPT_KEYS" ]; then
        _kg_keys() {
            tr -d '\r' < "$1" | awk '
                { line=$0; sub(/^[ \t]+/, "", line) }
                line == "" { next }
                line ~ /^#/ { next }
                {
                    t=""; b=""; c=""
                    n=split(line, f, /[ \t]+/)
                    for (i=1; i<=n; i++) {
                        if (f[i] ~ /^(ssh-|ecdsa-|sk-)/) { t=f[i]; b=f[i+1]; c=f[i+2]; break }
                    }
                    if (t != "" && b != "") print line "\t" t" "b "\t" c
                }'
        }
        _kg_fp() { printf '%s\n' "$1" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}'; }
        _ask() { _ask_var="${2:-}"; if [ -r /dev/tty ]; then read -r -p "$1" _ask_var < /dev/tty || true; fi; }

        _ARCH="$HOME/.ssh/authorized_keys"
        _STASH="$KEPT_KEYS"
        _BAK="$HOME/.ssh/authorized_keys.preinstall.$(date +%Y%m%d-%H%M%S)"
        cp -a "$_STASH" "$_BAK" 2>/dev/null || true

        _kg_keys "$_ARCH" | cut -f2 | sort -u > "${_STASH}.arch"
        : > "${_STASH}.foreign"
        echo ""
        echo "=== SSH keys already present before install ==="
        _n=0
        while IFS=$'\t' read -r _orig _tb _com; do
            [ -n "${_tb:-}" ] || continue
            _n=$((_n + 1))
            if grep -Fxq "$_tb" "${_STASH}.arch"; then
                _mark="archive"
            else
                _mark="FOREIGN"
                printf '%s\t%s\n' "$_orig" "${_com:-<no comment>}" >> "${_STASH}.foreign"
            fi
            printf '  %2d) %-22s %-30s %s\n' "$_n" "$(_kg_fp "$_tb")" "${_com:-<no comment>}" "[$_mark]"
        done < <(_kg_keys "$_STASH")

        _nf=$(grep -c . "${_STASH}.foreign" 2>/dev/null || true)
        [ -n "${_nf:-}" ] || _nf=0
        echo ""
        echo "Pre-install backup: $_BAK"
        echo "Keys not present in the setup archive (FOREIGN): $_nf"

        if [ "$_nf" -gt 0 ]; then
            _kg_mode=""
            _tries=0
            while [ -z "$_kg_mode" ]; do
                _tries=$((_tries + 1))
                if [ "$_tries" -gt 5 ] || [ ! -r /dev/tty ]; then
                    _kg_mode="keep"
                    echo "No interactive answer (or too many invalid entries) — defaulting to KEEP."
                    break
                fi
                _ask "What to do with FOREIGN keys? [K]eep / [D]rop / [S]elect / [A]bort (default K): "
                case "${_ask_var:-K}" in
                    K|k) _kg_mode="keep" ;;
                    D|d) _kg_mode="drop" ;;
                    S|s) _kg_mode="select" ;;
                    A|a) echo "ABORT: authorized_keys now holds only archive keys; pre-install backup: $_BAK"
                         rm -f "$_STASH" "${_STASH}.arch" "${_STASH}.foreign"
                         exit 1 ;;
                    *) echo "Enter K, D, S or A." ;;
                esac
            done
        else
            _kg_mode="keep"
        fi

        # Append only keys chosen above that the archive does not already carry.
        : > "${_STASH}.append"
        while IFS=$'\t' read -r _orig _tb _com; do
            [ -n "${_tb:-}" ] || continue
            if grep -Fxq "$_tb" "${_STASH}.arch"; then
                continue
            fi
            _take=0
            case "$_kg_mode" in
                keep)   _take=1 ;;
                drop)   _take=0 ;;
                select)
                    _ask "Keep FOREIGN key ${_com:-<no comment>} [$(_kg_fp "$_tb")]? [y/N]: " "n"
                    case "${_ask_var:-n}" in y|Y) _take=1 ;; *) _take=0 ;; esac ;;
            esac
            [ "$_take" -eq 1 ] && printf '%s\n' "$_orig" >> "${_STASH}.append"
        done < <(_kg_keys "$_STASH")

        _ap=$(grep -c . "${_STASH}.append" 2>/dev/null || true)
        [ -n "${_ap:-}" ] || _ap=0
        if [ "$_ap" -gt 0 ]; then
            cat "${_STASH}.append" >> "$HOME/.ssh/authorized_keys"
        fi
        echo "Merged back $_ap pre-existing key(s); foreign-key policy: $_kg_mode."
        rm -f "$_STASH" "${_STASH}.arch" "${_STASH}.foreign" "${_STASH}.append"
        chmod 600 "$HOME/.ssh/authorized_keys"
    fi
    # config.env may have arrived inside the archive (top-of-script source ran before extraction).
    if [ -f ./config.env ]; then
        echo "Sourcing ./config.env from archive."
        # shellcheck disable=SC1091
        source ./config.env
    fi
    # Secrets must come from config.env (archive); refuse to run on placeholders or empties.
    for _req in "$ROUTER_HOST" "$Z_ROUTER_HOST" "$F2B_IGNORE_IPS"; do
        case "$_req" in
            ""|*__SET_IN_CONFIG_ENV__*)
                echo "ERROR: secrets not provided (config.env missing or incomplete). Aborting."
                exit 1
                ;;
        esac
    done
    unset _req
    echo ""
}

apply_system_passwords() {
    if [ -f ~/.ssh/passwd.txt ]; then
        local rc=0 bad=""
        chpasswd < ~/.ssh/passwd.txt || rc=$?

        # Verify the result, not only the exit code: re-hash every password from the
        # file with the salt now present in /etc/shadow and compare. Prints the users
        # whose stored hash does not match (empty = all applied). Works with any
        # crypt algorithm the host libc supports (yescrypt, sha512, ...).
        if command -v perl >/dev/null 2>&1; then
            bad=$(perl -e '
                my $sf = $ENV{SHADOW_FILE} || "/etc/shadow";
                open my $fh, "<", $ARGV[0] or exit 0;
                my %pw;
                while (<$fh>) {
                    s/\s+\z//;
                    my ($u, $p) = split /:/, $_;
                    $pw{$u} = $p if defined $u && defined $p;
                }
                open my $sh, "<", $sf or exit 0;
                my %h;
                while (<$sh>) {
                    s/\s+\z//;
                    my ($u, $p) = split /:/, $_;
                    $h{$u} = $p if defined $u;
                }
                for my $u (sort keys %pw) {
                    my $x = $h{$u}; next unless defined $x;
                    my $c = crypt($pw{$u}, $x);
                    print "$u\n" unless defined $c && $c eq $x;
                }
            ' ~/.ssh/passwd.txt 2>/dev/null)
            if [ -n "$bad" ]; then
                rc=1
                echo "ERROR: password not applied for: $(printf '%s' "$bad" | tr '\n' ' ')" >&2
            fi
        fi

        # Never leave plaintext passwords on disk: wipe the file right after use,
        # even when the apply or the verification failed (and then abort loudly).
        if command -v shred >/dev/null 2>&1; then
            shred -u ~/.ssh/passwd.txt 2>/dev/null || rm -f ~/.ssh/passwd.txt
        else
            rm -f ~/.ssh/passwd.txt
        fi
        if [ "$rc" -ne 0 ]; then
            echo "ERROR: passwd apply failed (rc=$rc); ~/.ssh/passwd.txt wiped anyway." >&2
            exit 1
        fi
    fi
}
setup_users() {
    printf "\\033[33m# Add ordinary user OPOSSUM with PASSWORD!\\033[0m\\n"
    if grep -q "^opossum:" /etc/passwd; then
        echo "User opossum already exists. Updating password..."
        local pass=$(openssl passwd -6 "$MASTER_PASSWORD")
        usermod -p "$pass" opossum
        usermod -aG sudo opossum 2>/dev/null || true
        echo "Password for opossum updated."
    else
        local pass=$(openssl passwd -6 "$MASTER_PASSWORD")
        if useradd -m -p "$pass" opossum; then
            echo "User opossum added to system!"
            usermod -aG sudo opossum
        else
            echo "Failed to add user!"
        fi
    fi

    if [ -d /home/opossum ]; then
        if [ -f /root/opossum.7z ]; then
            # Same lockout hazard as root keys: re-runs would wipe keys the
            # user may have added to opossum's authorized_keys. Stash & merge.
            local OPOSSUM_KEPT=""
            if [ -f /home/opossum/.ssh/authorized_keys ]; then
                OPOSSUM_KEPT=$(mktemp)
                cp /home/opossum/.ssh/authorized_keys "$OPOSSUM_KEPT"
            fi
            cp /root/opossum.7z /home/opossum/
            cd /home/opossum
            7za x -p"$MASTER_PASSWORD" opossum.7z -aoa
            rm -f opossum.7z
            if [ -n "$OPOSSUM_KEPT" ] && [ -f "$OPOSSUM_KEPT" ]; then
                mkdir -p /home/opossum/.ssh
                touch /home/opossum/.ssh/authorized_keys
                while IFS= read -r keyline || [ -n "$keyline" ]; do
                    [ -z "$keyline" ] && continue
                    grep -Fxq "$keyline" /home/opossum/.ssh/authorized_keys || echo "$keyline" >> /home/opossum/.ssh/authorized_keys
                done < "$OPOSSUM_KEPT"
                rm -f "$OPOSSUM_KEPT"
                chmod 600 /home/opossum/.ssh/authorized_keys
                echo "Live opossum SSH keys merged back."
            fi
            chmod +x opossum.sh 2>/dev/null || true
            chown -R opossum:opossum /home/opossum
            cd /root
        else
            echo "/root/opossum.7z not found, skipping opossum setup."
        fi
    fi

    unset MASTER_PASSWORD
    echo ""
}

cleanup_markers() {
    systemctl reset-failed 2>/dev/null || true
    local safe_name=$(echo "$NEW_HOSTNAME" | tr ' ' '_' | tr -cd '[:alnum:]_-')
    for old_marker in /root/zzz-*; do
        if [ -f "$old_marker" ] && [ "$(basename "$old_marker")" != "zzz-$safe_name" ]; then
            rm -f "$old_marker"
            echo "Removed old marker: $old_marker"
        fi
    done
    touch "/root/zzz-$safe_name"
    echo ""
}

configure_ufw() {
    echo "Configuring UFW firewall (IPv4+IPv6)..."
    if [ -f /etc/default/ufw ] && ! grep -q "^IPV6=yes" /etc/default/ufw; then
        sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
    fi
    ufw default deny incoming || true
    ufw default allow outgoing || true
    for port in "${SSH_PORTS[@]}"; do
        # NOTE: do NOT use 'ufw limit' here. It rate-limits to 6 NEW conns per
        # 30s per source: any client that retries (SSH clients reconnecting,
        # plain TCP SYN retransmits every 1/2/4/8/16s) trips it, gets REJECTed,
        # and the ICMP reject often never reaches the client -> the client just
        # hangs on connect. Brute-force protection is fail2ban's job (bantime
        # 30d). Deletes first for re-run safety.
        if [ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "$INBOUND_IP" ]; then
            ufw delete limit to "$INBOUND_IP" port "$port" proto tcp 2>/dev/null || true
            ufw delete allow to "$INBOUND_IP" port "$port" proto tcp 2>/dev/null || true
            ufw allow to "$INBOUND_IP" port "$port" proto tcp || { echo "ERROR: ufw allow failed for $INBOUND_IP:$port"; exit 1; }
            echo "Allowed SSH port $port on $INBOUND_IP in UFW."
        else
            ufw delete limit "$port/tcp" 2>/dev/null || true
            ufw delete allow "$port/tcp" 2>/dev/null || true
            ufw allow "$port/tcp" || { echo "ERROR: ufw allow failed for port $port"; exit 1; }
            echo "Allowed SSH port $port in UFW."
        fi
    done
    if [ -f /etc/wireguard/wg0.conf ]; then
        ufw allow 51820/udp 2>/dev/null || true
        echo "Allowed WireGuard 51820/udp (wg0.conf exists)."
    fi
    echo "SSH ports are allowed (deny incoming, limit enabled, IPv6 on)."
    echo ""
}

configure_liveness_probe() {
    # Quiet liveness channel for pollers (GoProxy on the owner machines).
    # ICMP echo is disabled fleet-wide (net.ipv4/ipv6 icmp_echo_ignore_all=1),
    # and a bare TCP dial to :22 makes sshd log kex_exchange_identification for
    # every probe. So: a dumb listener that answers "OK" only to a client
    # greeting with "GOPROXY-LIVE v1 <token>" and stays silent otherwise —
    # no data for scanners, no log line anywhere, no auth.
    # Concurrency: socat forks one child per connection (max-children=64 caps
    # it), so N simultaneous pollers are served by N children; idle connections
    # are cut after 1s (-T1).
    echo "Configuring silent liveness endpoint on tcp/$LIVENESS_PORT..."
    command -v socat >/dev/null 2>&1 || { echo "ERROR: socat missing"; exit 1; }
    if [ -z "${LIVENESS_TOKEN:-}" ]; then
        LIVENESS_TOKEN="$(openssl rand -hex 16)"
        echo "WARNING: LIVENESS_TOKEN was empty — generated a per-host token."
        echo "         Put this value into [Network] LivenessToken on the pollers:"
        echo "         $LIVENESS_TOKEN"
    fi
    # Readable by the DynamicUser that runs the gate (0644: no local user base
    # on these boxes; the value also lives in the client binary, it is not an
    # authentication secret but a politeness filter).
    printf '%s
' "$LIVENESS_TOKEN" > /etc/liveness.token
    chmod 644 /etc/liveness.token
    cat > /usr/local/sbin/liveness-gate.sh <<'GATE'
#!/bin/sh
# Answer only to "GOPROXY-LIVE v1 <token>". Everything else: silence, no logs.
IFS= read -r line
token="$(cat /etc/liveness.token 2>/dev/null)"
if [ -n "$token" ] && [ "$line" = "GOPROXY-LIVE v1 $token" ]; then
    printf 'OK
'
fi
exit 0
GATE
    chmod 755 /usr/local/sbin/liveness-gate.sh
    cat > /etc/systemd/system/liveness.service <<UNIT
[Unit]
Description=Silent liveness probe endpoint (answers only to token holders)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/socat -T1 TCP-LISTEN:${LIVENESS_PORT},fork,reuseaddr,backlog=32,max-children=64 EXEC:/usr/local/sbin/liveness-gate.sh
DynamicUser=yes
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
Restart=always
RestartSec=2
StandardOutput=null
StandardError=null

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable liveness.service
    systemctl restart liveness.service || { echo "ERROR: liveness.service failed to start"; exit 1; }
    # Open to the world by design; the gate is the filter. Drop stale per-source rules.
    ufw delete allow "$LIVENESS_PORT/tcp" 2>/dev/null || true
    ufw allow "$LIVENESS_PORT/tcp" comment "liveness probe (token gate)" || { echo "ERROR: ufw allow failed"; exit 1; }
    echo "Liveness endpoint is up (token-gated, silent to strangers)."
    echo ""
}

is_self_z_jumper() {
    # True (0) when this host IS the z-jumper: any resolution of
    # Z_ROUTER_HOST matches a local global IPv4. Hostname is NOT used
    # (pretty-name is hand-typed and changes on reruns/renames).
    local rip lip
    for rip in $(getent ahosts "$Z_ROUTER_HOST" 2>/dev/null | awk '{print $1}' | sort -u; echo "$Z_ROUTER_HOST"); do
        for lip in $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true); do
            [ "$rip" == "$lip" ] && return 0
        done
    done
    return 1
}

setup_reverse_tunnel_to() {
    # One jumper leg. Arg JID: x = OpenWrt router, z = 03-RU reserve.
    local JID="$1"
    local KEY_PATH="/root/.ssh/ssh2router-key"
    local REVERSE_LOG="/root/reverse_ssh.log"
    local RHOST RPORT RUSER RDESC
    case "$JID" in
        x) RHOST="$ROUTER_HOST"; RPORT="$ROUTER_PORT"; RUSER="$ROUTER_USER"; RDESC="OpenWrt" ;;
        z) RHOST="$Z_ROUTER_HOST"; RPORT="$Z_ROUTER_PORT"; RUSER="$Z_ROUTER_USER"; RDESC="03-RU" ;;
        *) echo "ERROR: unknown jumper '$JID'." | tee -a "$REVERSE_LOG"; return 1 ;;
    esac

    if [ "$JID" == "z" ] && is_self_z_jumper; then
        echo "SKIP leg [z]: this host IS z-jumper ($Z_ROUTER_HOST matches a local IP; hostname=$(hostname)) — self-tunnel not created." | tee -a "$REVERSE_LOG"
        for svc in $(systemctl list-units --type=service --all "reverse-tunnel-z@*" --no-legend 2>/dev/null | awk '{print $1}' || true); do
            [ -n "$svc" ] || continue
            systemctl stop "$svc" 2>/dev/null || true
            systemctl disable "$svc" 2>/dev/null || true
            echo "Removed stale self-tunnel unit: $svc" | tee -a "$REVERSE_LOG"
        done
        return 0
    fi

    # Deterministic: senior SSH port from config, not from ss parsing
    local LOCAL_SSH_PORT="${SSH_PORTS[${#SSH_PORTS[@]}-1]}"
    if [ -z "$LOCAL_SSH_PORT" ]; then
        LOCAL_SSH_PORT=22
    fi
    
    echo "Local SSH port: $LOCAL_SSH_PORT (leg $JID -> $RDESC $RHOST:$RPORT)" | tee -a "$REVERSE_LOG"
    local NAME_PREFIX=$(echo "$NEW_HOSTNAME" | grep -oE '[0-9]{2}' | head -n 1 || true)
    local DEFAULT_REVERSE_PORT="25900"
    
    if [ -n "$NAME_PREFIX" ]; then
        DEFAULT_REVERSE_PORT="259$NAME_PREFIX"
    fi
    
    printf "Enter REMOTE port on %s-jumper %s %s (default %s): " "$JID" "$RDESC" "$RHOST" "$DEFAULT_REVERSE_PORT"
    read USER_INPUT_PORT || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
    local REVERSE_PORT=${USER_INPUT_PORT:-$DEFAULT_REVERSE_PORT}
    
    if ! [[ "$REVERSE_PORT" =~ ^[0-9]+$ ]]; then
        echo "Error: port must be a number, skipping tunnel setup." | tee -a "$REVERSE_LOG"
        return 0
    fi

    local SERVICE_TEMPLATE="/etc/systemd/system/reverse-tunnel-${JID}@.service"
    local SERVICE_INSTANCE="reverse-tunnel-${JID}@${REVERSE_PORT}.service"
    
    # Leg x also owns legacy single-template units (reverse-tunnel@*).
    local UNIT_GLOB="reverse-tunnel-${JID}@*"
    local UNIT_EXCLUDE='^$'
    if [ "$JID" == "x" ]; then
        UNIT_GLOB="reverse-tunnel*"
        UNIT_EXCLUDE='reverse-tunnel-z@'
    fi
    mapfile -t EXISTING_SERVICES < <(systemctl list-units --type=service --all "$UNIT_GLOB" --no-legend 2>/dev/null | awk '{print $1}' | grep -v "$UNIT_EXCLUDE" || true)
    if [ ${#EXISTING_SERVICES[@]} -gt 0 ]; then
        echo "Found existing tunnel services:" | tee -a "$REVERSE_LOG"
        for i in "${!EXISTING_SERVICES[@]}"; do
            printf "[%d] %s\n" "$((i+1))" "${EXISTING_SERVICES[$i]}"
        done | tee -a "$REVERSE_LOG"
        echo "Options: [Number] delete specific, [A]ll delete all, [S]kip to add new"
        read -p "Select action: " ACTION || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
        case "$ACTION" in
            [aA]* )
                for svc in "${EXISTING_SERVICES[@]}"; do
                    systemctl stop "$svc" 2>/dev/null || true
                    systemctl disable "$svc" 2>/dev/null || true
                done
                ;;
            [sS]* | "" ) ;;
            [0-9]* )
                local IDX=$((ACTION-1))
                if [ "$IDX" -ge 0 ] && [ "$IDX" -lt "${#EXISTING_SERVICES[@]}" ]; then
                    local SELECTED_SVC="${EXISTING_SERVICES[$IDX]}"
                    systemctl stop "$SELECTED_SVC" 2>/dev/null || true
                    systemctl disable "$SELECTED_SVC" 2>/dev/null || true
                fi
                ;;
        esac
    fi
    
    # Bind outbound socket to OUTBOUND_IP only if that IP really exists locally.
    # No hardcoded addresses: values come only from auto-detected $OUTBOUND_IP.
    # BIND_OPT expands inline (no extra continuation line -> no broken ExecStart).
    local BIND_OPT=""
    if [ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "${OUTBOUND_IP:-}" ]; then
        if ip -4 addr show | grep -qw "$OUTBOUND_IP"; then
            BIND_OPT="-o BindAddress=$OUTBOUND_IP"
        else
            echo "WARNING: OUTBOUND_IP=$OUTBOUND_IP not found locally, connecting via default route." | tee -a "$REVERSE_LOG"
        fi
    fi

    cat > "$SERVICE_TEMPLATE" <<EOF
[Unit]
Description=Reverse SSH Tunnel to $RDESC ($RHOST) on port %i
After=network-online.target
Wants=network-online.target

[Service]
User=root
Group=root
Environment="AUTOSSH_GATETIME=0"

ExecStart=/usr/bin/autossh -M 0 -N \\
    -o "StrictHostKeyChecking=no" \\
    -o "UserKnownHostsFile=/dev/null" $BIND_OPT \\
    -o "ServerAliveInterval=60" \\
    -o "ServerAliveCountMax=3" \\
    -o "ExitOnForwardFailure=yes" \\
    -o "TCPKeepAlive=yes" \\
    -i $KEY_PATH \\
    -p $RPORT \\
    -R %i:127.0.0.1:$LOCAL_SSH_PORT \\
    $RUSER@$RHOST

Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    # Guard against the 127:0:0:1 corruption (dots must stay dots)
    if ! grep -q '127\.0\.0\.1' "$SERVICE_TEMPLATE"; then
        echo "ERROR: generated $SERVICE_TEMPLATE has no 127.0.0.1 — refusing to enable." | tee -a "$REVERSE_LOG"
        echo "Check BIND_OPT/quoting, template left on disk for inspection."
        return 1
    fi
    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze verify "$SERVICE_TEMPLATE" 2>&1 | tee -a "$REVERSE_LOG" || true
    fi
    systemctl daemon-reload
    systemctl enable "$SERVICE_INSTANCE" || echo "WARNING: enable $SERVICE_INSTANCE failed (continuing)." | tee -a "$REVERSE_LOG"
    systemctl restart "$SERVICE_INSTANCE" || echo "WARNING: restart $SERVICE_INSTANCE failed (continuing)." | tee -a "$REVERSE_LOG"
    sleep 3
    if systemctl is-active --quiet "$SERVICE_INSTANCE"; then
        echo "Tunnel service $SERVICE_INSTANCE is active." | tee -a "$REVERSE_LOG"
    else
        echo "ERROR: Tunnel service $SERVICE_INSTANCE failed to start." | tee -a "$REVERSE_LOG"
        journalctl -u "$SERVICE_INSTANCE" --no-pager -n 15 | tee -a "$REVERSE_LOG" || true
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] REVERSE Tunnel [$JID]: ${RHOST}:${REVERSE_PORT} -> ${NEW_HOSTNAME}:${LOCAL_SSH_PORT} (Status: $(systemctl is-active "$SERVICE_INSTANCE"))" >> "$REVERSE_LOG"
}

setup_reverse_tunnel() {
    # Both jumper legs, always. No selection prompt.
    echo "=============================================="
    echo " Setting up Reverse SSH Tunnels (x + z) "
    echo "=============================================="
    local KEY_PATH="/root/.ssh/ssh2router-key"
    local REVERSE_LOG="/root/reverse_ssh.log"

    if [ ! -f "$KEY_PATH" ]; then
        echo "ERROR: $KEY_PATH not found (it arrives inside setarc.7z -> /root/.ssh/)." | tee -a "$REVERSE_LOG"
        echo "Reverse tunnel cannot be set up without this private key."
        while true; do
            read -p "Abort installation [q] or continue WITHOUT tunnel [c]? (q/c): " key_choice || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
            case "$key_choice" in
                [Qq]*) echo "Aborted by user (missing ssh2router key)."; exit 1 ;;
                [Cc]*) echo "Continuing without reverse tunnel." | tee -a "$REVERSE_LOG"; return 0 ;;
                *) echo "Enter q or c." ;;
            esac
        done
    fi

    chmod 600 "$KEY_PATH"
    setup_reverse_tunnel_to x
    setup_reverse_tunnel_to z
}

setup_tailscale_exit_node() {
    echo "=============================================="
    echo " Optional: Tailscale Exit Node "
    echo "=============================================="
    while true; do
        read -p "Install and configure Tailscale as Exit Node? [y/N]: " ts_answer || { echo "ERROR: no input (stdin closed?). Aborting."; exit 1; }
        case "$ts_answer" in
            [Yy]*) break ;;
            [Nn]*|"") echo "Skipping Tailscale setup."; return 0 ;;
            *) echo "Enter y or N." ;;
        esac
    done

    echo ">>> Installing Tailscale..."
    if ! command -v tailscale >/dev/null 2>&1; then
        if [ -f "$SCRIPT_DIR/tailscale-insall.sh" ]; then
            bash "$SCRIPT_DIR/tailscale-insall.sh"
        else
            bash -c "$(curl -fsSL "$TAILSCALE_INSTALL_URL")"
        fi
        sleep 2
    else
        echo "Tailscale already installed."
    fi

    echo ">>> Ensuring IP forwarding (IPv6 stays enabled)..."
    grep -q "^net.ipv4.ip_forward" /etc/sysctl.d/99-hardened.conf 2>/dev/null || echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/99-hardened.conf
    grep -q "^net.ipv6.conf.all.forwarding" /etc/sysctl.d/99-hardened.conf 2>/dev/null || echo "net.ipv6.conf.all.forwarding = 1" >> /etc/sysctl.d/99-hardened.conf
    sysctl --system >/dev/null 2>&1 || echo "   (Some sysctl keys not applied — ok if kernel lacks IPv6)"

    echo ">>> Connecting to Tailscale and advertising Exit Node..."
    echo "    (Approve login URL if shown, then approve Exit Node in Admin Console)"
    if ! tailscale up --advertise-exit-node; then
        echo "WARNING: 'tailscale up' failed (login not completed?). Continuing without Exit Node SNAT."
        echo "Rerun later: tailscale up --advertise-exit-node (or standalone tailscale-exit-node.sh)."
        return 0
    fi
    echo ">>> Waiting for network settings..."
    sleep 3

    # Outbound IP: split-network OUTBOUND_IP wins, no hardcoded addresses
    local TS_OUTBOUND_IP=""
    if [ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "${OUTBOUND_IP:-}" ]; then
        TS_OUTBOUND_IP="$OUTBOUND_IP"
        echo "Split-network active: using Outbound IP ($TS_OUTBOUND_IP) for Exit Node SNAT."
    else
        if command -v curl >/dev/null 2>&1; then
            TS_OUTBOUND_IP=$(curl -4 -s --max-time 5 ifconfig.me 2>/dev/null || true)
        fi
        if [ -z "${TS_OUTBOUND_IP:-}" ]; then
            TS_OUTBOUND_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}' || true)
        fi
    fi

    # SNAT --to-source requires a LOCALLY assigned address. Behind NAT the
    # curl fallback returns the public IP, which is not local: SNAT to it
    # either fails or blackholes traffic. Fall back to MASQUERADE instead.
    if [ -n "${TS_OUTBOUND_IP:-}" ] && ! ip -4 addr show | grep -qw "$TS_OUTBOUND_IP"; then
        echo "WARNING: $TS_OUTBOUND_IP is not assigned locally (NAT?) — leaving default MASQUERADE."
        TS_OUTBOUND_IP=""
    fi

    if [ -z "${TS_OUTBOUND_IP:-}" ]; then
        echo "WARNING: Could not detect outbound IP. Skipping SNAT (default MASQUERADE stays)."
    else
        echo "   Outbound IP: $TS_OUTBOUND_IP"
        echo ">>> Configuring SNAT for Exit Node traffic..."
        if iptables -t nat -L ts-postrouting &>/dev/null; then
            iptables -t nat -D ts-postrouting -m mark --mark 0x40000/0xff0000 -j MASQUERADE 2>/dev/null || true
            if ! iptables -t nat -C ts-postrouting -m mark --mark 0x40000/0xff0000 -j SNAT --to-source "$TS_OUTBOUND_IP" 2>/dev/null; then
                iptables -t nat -A ts-postrouting -m mark --mark 0x40000/0xff0000 -j SNAT --to-source "$TS_OUTBOUND_IP"
            fi
            echo "   Rule applied."
        else
            echo "   Chain ts-postrouting not ready yet, rule will apply at boot."
        fi

        echo ">>> Creating fix-exit-node-ip.service..."
        # NOTE: ts-postrouting is created by tailscaled AFTER it starts, so a plain
        # After=tailscaled.service still races it at boot (observed: "No
        # chain/target/match", exit 1). Wait for the chain, then apply SNAT
        # idempotently; fail loud if the chain never appears.
        cat > /etc/systemd/system/fix-exit-node-ip.service <<EOF
[Unit]
Description=Fix Exit Node SNAT IP to $TS_OUTBOUND_IP
After=tailscaled.service
Requires=tailscaled.service

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'for i in \$(seq 1 60); do iptables -t nat -L ts-postrouting >/dev/null 2>&1 && break; sleep 1; done; iptables -t nat -D ts-postrouting -m mark --mark 0x40000/0xff0000 -j MASQUERADE 2>/dev/null; iptables -t nat -C ts-postrouting -m mark --mark 0x40000/0xff0000 -j SNAT --to-source $TS_OUTBOUND_IP 2>/dev/null || iptables -t nat -A ts-postrouting -m mark --mark 0x40000/0xff0000 -j SNAT --to-source $TS_OUTBOUND_IP'

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable fix-exit-node-ip.service || echo "WARNING: enable fix-exit-node-ip failed (continuing)."
        echo "   Service fix-exit-node-ip.service enabled."
    fi

    systemctl enable tailscaled &>/dev/null || true

    echo ""
    echo "=== Tailscale Exit Node ready ==="
    if [ -n "${TS_OUTBOUND_IP:-}" ]; then
        echo "Exit Node traffic leaves via: $TS_OUTBOUND_IP"
    else
        echo "Exit Node traffic uses default IP (MASQUERADE)."
    fi
    echo "Tailscale IP:"
    tailscale ip -4 2>/dev/null || echo "  (check with: tailscale ip -4)"
    echo "Approve this machine as Exit Node: https://login.tailscale.com/admin/machines"
}

configure_cron() {
    local CRON_TMP=$(mktemp)
    trap 'rm -f "${CRON_TMP:-}"' RETURN
    crontab -l 2>/dev/null > "$CRON_TMP" || echo "# New crontab" > "$CRON_TMP"

    add_cron_job() {
        if ! grep -Fxq "$1" "$CRON_TMP"; then
            echo "$1" >> "$CRON_TMP"
        fi
    }

    add_cron_job "@reboot         date >> /root/reboot.log"
    add_cron_job "0 0 1 * *       date > /root/reboot.log"
    add_cron_job "5 */3 * * *      /root/auto-update.sh"
    add_cron_job "*/5 * * * *      systemctl reset-failed"

    crontab "$CRON_TMP"
    rm -f "$CRON_TMP"
    echo "Crontab successfully updated."
}

finalize_and_reboot() {
    echo ""
    printf "\\033[33mLast update and finalizing.\\033[0m\\n"
    apt-get clean && rm -rf /var/lib/apt/lists/* && apt-get update -y && apt-get full-upgrade -y -o Dpkg::Options::="--force-confold" && apt-get autoremove -y && apt-get autoclean
    apt-get autoremove --purge -y

    if [ "$USE_SPLIT_NETWORK" == "true" ] && [ -n "$OUTBOUND_IP" ]; then
        # Match only real default routes with a gateway ('default via ...'),
        # so multipath/proto lines ('default proto static ...') can't leak
        # words like 'static' into GATEWAY/MAIN_IFACE.
        # NOTE: 'onlink' is required for hosters with an out-of-subnet gateway
        # (e.g. /32 addresses, OVH-style failover); harmless when on-link.
        local MAIN_IFACE=$(ip -4 route show default | awk '$1=="default" && $2=="via" {print $5; exit}')
        local GATEWAY=$(ip -4 route show default | awk '$1=="default" && $2=="via" {print $3; exit}')
        
        if [ -z "$GATEWAY" ] || [ -z "$MAIN_IFACE" ]; then
            echo "WARNING: Could not detect Gateway or Interface. Skipping outbound route setup."
        else
            local IP_BIN=$(command -v ip)
            cat > /etc/systemd/system/set-outbound-route.service <<EOF
[Unit]
Description=Set default outbound IP route
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$IP_BIN route replace default via $GATEWAY dev $MAIN_IFACE onlink src $OUTBOUND_IP
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
            systemctl enable set-outbound-route.service || echo "WARNING: enable set-outbound-route failed (continuing)."
            
            if ! $IP_BIN route replace default via "$GATEWAY" dev "$MAIN_IFACE" onlink src "$OUTBOUND_IP" 2>/dev/null; then
                echo "ERROR: Failed to apply outbound route."
                systemctl disable set-outbound-route.service
            else
                echo "Outbound route configured to use $OUTBOUND_IP"
            fi
        fi
    fi

    echo "Enabling UFW..."
    ufw --force enable
    ufw status verbose

    echo "REBOOT in 5s..."
    sleep 5
    reboot now
}

# ==============================================================================
# === MAIN EXECUTION ===
# ==============================================================================

init_logging
check_root
detect_os
configure_network_ips
fix_apt_sources
update_system
setup_swap
ask_hostname
harden_network
configure_ssh
install_packages
ask_master_password_and_extract
configure_locales
configure_fail2ban
configure_unattended_upgrades
configure_log_limits
configure_profile
apply_system_passwords
setup_users
cleanup_markers
configure_ufw
configure_liveness_probe
setup_reverse_tunnel
setup_tailscale_exit_node
configure_cron
finalize_and_reboot
