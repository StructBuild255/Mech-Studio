#!/bin/sh
# ==============================================================================
# MECH STUDIO // UNIVERSAL 1-COMMAND INSTALLER & UPDATER
# Supports:
#   - Alpine Linux (musl + OpenRC) on Dell Edge Gateway 3001 / Industrial x86_64 & ARM
#   - Debian / Ubuntu (glibc + systemd) on x86_64 IPCs, OnLogic Karbon 300 & Dell Latitude 7212
#   - Raspberry Pi OS (AArch64 / ARMHF 40-Pin GPIO)
#
# One-Liner Install / Update:
#   curl -fsSL https://raw.githubusercontent.com/StructBuild255/Mech-Studio/main/install.sh | sudo sh
# ==============================================================================
set -e

REPO_URL="${MECH_REPO_URL:-https://github.com/StructBuild255/Mech-Studio.git}"
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "")"
if [ -n "${MECH_INSTALL_DIR:-}" ]; then
    INSTALL_DIR="${MECH_INSTALL_DIR}"
elif [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/build_mech_dlang.sh" ]; then
    INSTALL_DIR="${SCRIPT_DIR}"
elif [ -d "/opt/Mech-Studio" ] && [ ! -d "/opt/MechStudio" ]; then
    INSTALL_DIR="/opt/Mech-Studio"
else
    INSTALL_DIR="/opt/MechStudio"
fi

echo "=================================================================="
echo " MECH STUDIO // NATIVE DLANG PLC RUNTIME INSTALLER"
echo " Repository : ${REPO_URL}"
echo " Target Dir : ${INSTALL_DIR}"
echo "=================================================================="

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] Please run this installer as root (e.g. via sudo sh)."
    exit 1
fi

ARCH="$(uname -m)"
OS_ID="unknown"
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID}"
fi
echo "[1/6] Detected Platform: OS=${OS_ID} ARCH=${ARCH}"

# Ensure /dev/shm tmpfs is mounted for zero-flash-wear GVL & compiler scratch
if ! mount | grep -q "/dev/shm"; then
    mkdir -p /dev/shm
    mount -t tmpfs -o rw,nosuid,nodev,size=128m tmpfs /dev/shm 2>/dev/null || true
fi
mkdir -m 0700 -p /dev/shm/mech_build

echo "[2/6] Installing Toolchain & Hardware Dependencies..."
if [ -f /etc/alpine-release ] || command -v apk >/dev/null 2>&1; then
    apk update
    apk add --no-cache \
        git curl ca-certificates \
        ldc ldc-runtime \
        gcc g++ binutils musl-dev \
        sqlite sqlite-dev sqlite-libs \
        i2c-tools can-utils iproute2
elif command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq \
        git curl ca-certificates \
        ldc g++ binutils build-essential \
        libsqlite3-dev sqlite3 \
        i2c-tools can-utils iproute2
else
    echo "[WARN] Unknown package manager; assuming ldc2, g++, sqlite3, and git are already installed."
fi

echo "[3/6] Fetching / Updating Mech Studio Repository in ${INSTALL_DIR}..."
if [ -d "${INSTALL_DIR}/.git" ]; then
    cd "${INSTALL_DIR}"
    git remote set-url origin "${REPO_URL}" 2>/dev/null || true
    git fetch origin main
    git reset --hard origin/main
else
    mkdir -p "$(dirname "${INSTALL_DIR}")"
    if [ -d "${INSTALL_DIR}" ]; then
        # Preserve any existing .sqlite cartridges if directory exists without .git
        TMP_CLONE="$(mktemp -d "${TMPDIR:-/tmp}/mech_studio_clone.XXXXXX")"
        trap 'rm -rf "${TMP_CLONE}"' EXIT INT TERM
        git clone "${REPO_URL}" "${TMP_CLONE}"
        cp -a "${TMP_CLONE}/." "${INSTALL_DIR}/"
        rm -rf "${TMP_CLONE}"
        trap - EXIT INT TERM
    else
        git clone "${REPO_URL}" "${INSTALL_DIR}"
    fi
fi

cd "${INSTALL_DIR}"
chmod +x "${INSTALL_DIR}/build.sh" "${INSTALL_DIR}/build_mech_dlang.sh" "${INSTALL_DIR}/install.sh" "${INSTALL_DIR}/update.sh" 2>/dev/null || true

# Auto-detect Hardware Target Profile
HW_PROFILE="DELL_GATEWAY_3001"
DMI_PRODUCT=""
if [ -f /sys/class/dmi/id/product_name ]; then
    DMI_PRODUCT="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
fi
DT_MODEL=""
if [ -f /proc/device-tree/model ]; then
    DT_MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)"
fi

case "${DMI_PRODUCT}" in
    *7212*|*Latitude*)
        HW_PROFILE="DELL_LATITUDE_7212"
        ;;
    *3001*|*Edge\ Gateway*)
        HW_PROFILE="DELL_GATEWAY_3001"
        ;;
    *Karbon*|*K300*)
        HW_PROFILE="ONLOGIC_KARBON_300"
        ;;
esac

case "${DT_MODEL}" in
    *Raspberry\ Pi*)
        HW_PROFILE="ONLOGIC_KARBON_300"
        ;;
esac

if [ -e /dev/ttyACM0 ] && [ "${HW_PROFILE}" = "DELL_GATEWAY_3001" ] && [ -z "${DMI_PRODUCT}" ]; then
    HW_PROFILE="ONLOGIC_KARBON_300"
fi
echo "[4/6] Hardware Profile Selected: ${HW_PROFILE} (DMI='${DMI_PRODUCT}' DT='${DT_MODEL}')"

echo "[5/6] Building Standalone Native Dlang Server & HAL Drivers (vendored Mech-ABI + --selftest gate)..."
./build.sh

# Enforce deterministic permission hygiene (go-w; 0755 dirs/bins, 0644 assets, 0600 secrets/DBs)
find "${INSTALL_DIR}" -path "${INSTALL_DIR}/.git" -prune -o -name '*.o' -exec rm -f {} + 2>/dev/null || true
chmod -R go-w "${INSTALL_DIR}" 2>/dev/null || true
find "${INSTALL_DIR}" -path "${INSTALL_DIR}/.git" -prune -o -type d -exec chmod 0755 {} + 2>/dev/null || true
find "${INSTALL_DIR}" -path "${INSTALL_DIR}/.git" -prune -o -type f -exec chmod 0644 {} + 2>/dev/null || true
chmod 0755 "${INSTALL_DIR}"/*.sh "${INSTALL_DIR}/scripts"/*.sh "${INSTALL_DIR}/mech_studio_server" 2>/dev/null || true
[ -f "${INSTALL_DIR}/mech_hmi" ] && chmod 0755 "${INSTALL_DIR}/mech_hmi" 2>/dev/null || true
find "${INSTALL_DIR}" -maxdepth 2 \( -name '*.sqlite*' -o -name '*.db*' -o -name '.local_api_token' -o -name '.initial_admin_credentials' -o -name '.mech_cartridge.json' \) -exec chmod 0600 {} + 2>/dev/null || true
if [ -x "${INSTALL_DIR}/scripts/install_fieldbus_sudoers.sh" ]; then
    "${INSTALL_DIR}/scripts/install_fieldbus_sudoers.sh" --dir "${INSTALL_DIR}" || true
fi

# Seed hardware profile into mech_studio.sqlite if sqlite3 CLI is present and key is unset
if command -v sqlite3 >/dev/null 2>&1 && [ -f "${INSTALL_DIR}/mech_studio.sqlite" ]; then
    sqlite3 "${INSTALL_DIR}/mech_studio.sqlite" \
        "CREATE TABLE IF NOT EXISTS sys_kv (key TEXT PRIMARY KEY, val TEXT); INSERT OR IGNORE INTO sys_kv (key, val) VALUES ('hal_target_profile', '${HW_PROFILE}');" 2>/dev/null || true
fi

# Install /usr/local/bin/mech-update helper
mkdir -p /usr/local/bin
ln -sf "${INSTALL_DIR}/update.sh" /usr/local/bin/mech-update
chmod +x /usr/local/bin/mech-update

echo "[6/6] Registering & Starting Background Service (Zero-SD-Wear RAM Logging)..."
if command -v rc-service >/dev/null 2>&1 || [ -f /etc/alpine-release ]; then
    cat >/etc/init.d/mech-studio <<EOF
#!/sbin/openrc-run

name="Mech Studio Native Dlang PLC Runtime"
description="Mech Studio Industrial Control Plane (RAM /dev/shm GVL + SQLite WAL)"
directory="${INSTALL_DIR}"
command="${INSTALL_DIR}/mech_studio_server"
command_background="yes"
pidfile="/run/mech-studio.pid"
output_log="/dev/shm/mech_studio.log"
error_log="/dev/shm/mech_studio.err"

depend() {
    need net localmount
    after firewall
}

start_pre() {
    mkdir -m 0700 -p /dev/shm/mech_build
}
EOF
    chmod +x /etc/init.d/mech-studio
    rc-update add mech-studio default 2>/dev/null || true
    rc-service mech-studio restart
elif command -v systemctl >/dev/null 2>&1; then
    cat >/etc/systemd/system/mech-studio.service <<EOF
[Unit]
Description=Mech Studio Native Dlang Industrial Control Plane
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=${INSTALL_DIR}
ExecStartPre=/bin/mkdir -m 0700 -p /dev/shm/mech_build
ExecStart=${INSTALL_DIR}/mech_studio_server
Restart=always
RestartSec=2
LimitNOFILE=65535
StandardOutput=append:/dev/shm/mech_studio.log
StandardError=append:/dev/shm/mech_studio.log

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable mech-studio.service >/dev/null 2>&1 || true
    systemctl restart mech-studio.service
else
    pkill -f "${INSTALL_DIR}/mech_studio_server" 2>/dev/null || true
    nohup "${INSTALL_DIR}/mech_studio_server" >/dev/shm/mech_studio.log 2>&1 &
fi

NODE_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1)"
[ -z "${NODE_IP}" ] && NODE_IP="127.0.0.1"

echo "=================================================================="
echo " MECH STUDIO INSTALLATION COMPLETE"
echo " Studio IDE URL : http://${NODE_IP}:12000"
echo " Web HMI URL    : http://${NODE_IP}:12001"
echo " Fast Update    : sudo mech-update"
echo "=================================================================="
