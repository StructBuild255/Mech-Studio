#!/bin/sh
# ==============================================================================
# Mech Studio Universal Edge Deployer
# Targets:
#   - Debian / Raspberry Pi OS (glibc + apt + systemd, x86_64 / AArch64 / ARM)
#   - Alpine Linux (musl + apk + OpenRC, Dell Edge Gateway 3001 / Edge Nodes)
# ==============================================================================
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "")"
if [ -z "${MECH_DIR:-}" ]; then
    if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/build_mech_dlang.sh" ]; then
        MECH_DIR="${SCRIPT_DIR}"
    elif [ -d "/opt/Mech-Studio" ] && [ ! -d "/opt/MechStudio" ]; then
        MECH_DIR="/opt/Mech-Studio"
    else
        MECH_DIR="/opt/MechStudio"
    fi
fi
cd "$MECH_DIR"

if [ "$(id -u)" -eq 0 ]; then
    PRIV=""
elif command -v sudo >/dev/null 2>&1; then
    PRIV="sudo -n"
elif command -v doas >/dev/null 2>&1; then
    PRIV="doas -n"
else
    PRIV=""
fi

ARCH="$(uname -m 2>/dev/null || echo unknown)"
echo "[DEPLOY] Target Architecture: ${ARCH} // Directory: ${MECH_DIR}"

# 1. Detect Package Manager & Install Dependencies (ldc, sqlite-dev, i2c-tools)
if command -v apk >/dev/null 2>&1; then
    echo "[DEPLOY] Detected Alpine Linux (apk / musl)..."
    $PRIV apk update
    $PRIV apk add --no-cache ldc ldc-runtime sqlite-dev sqlite-libs i2c-tools iproute2 can-utils gcc g++ musl-dev sudo
elif command -v apt-get >/dev/null 2>&1; then
    echo "[DEPLOY] Detected Debian / Raspberry Pi OS (apt / glibc)..."
    if ! command -v ldc2 >/dev/null 2>&1 || ! dpkg -s libsqlite3-dev >/dev/null 2>&1 || ! command -v sudo >/dev/null 2>&1; then
        $PRIV env DEBIAN_FRONTEND=noninteractive apt-get update -qq
        $PRIV env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ldc libsqlite3-dev i2c-tools iproute2 can-utils g++ sudo
    fi
else
    echo "[WARN] Unknown package manager; assuming ldc2 and sqlite3 headers are already installed."
fi

# 2. Ensure I2C / GPIO Kernel Modules on Edge Gateways & Raspberry Pi
$PRIV modprobe i2c-dev 2>/dev/null || true

# 3. Compile Mech Studio Native Dlang Server
chmod +x "$MECH_DIR/build_mech_dlang.sh" "$MECH_DIR/scripts/setup_fieldbus_nic.sh" "$MECH_DIR/scripts/install_fieldbus_sudoers.sh" 2>/dev/null || true
"$MECH_DIR/build_mech_dlang.sh"

SERVICE_USER="${SUDO_USER:-$(id -un)}"
if [ -x "$MECH_DIR/scripts/install_fieldbus_sudoers.sh" ]; then
    $PRIV "$MECH_DIR/scripts/install_fieldbus_sudoers.sh" --user "$SERVICE_USER" --dir "$MECH_DIR"
fi

# 4. Install & Start Service (systemd vs. Alpine OpenRC)
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    echo "[DEPLOY] Configuring systemd service (mech-studio.service)..."
    $PRIV tee /etc/systemd/system/mech-studio.service >/dev/null <<EOF
[Unit]
Description=Mech Studio Native Dlang Industrial Runtime & IDE
After=network.target

[Service]
Type=simple
User=${SERVICE_USER}
WorkingDirectory=${MECH_DIR}
ExecStart=${MECH_DIR}/mech_studio_server
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    $PRIV systemctl daemon-reload
    $PRIV systemctl enable mech-studio.service
    $PRIV systemctl restart mech-studio.service
    $PRIV systemctl is-active mech-studio.service
elif command -v rc-service >/dev/null 2>&1 || [ -d /etc/init.d ]; then
    echo "[DEPLOY] Configuring Alpine OpenRC service (/etc/init.d/mech-studio)..."
    $PRIV tee /etc/init.d/mech-studio >/dev/null <<EOF
#!/sbin/openrc-run

name="mech-studio"
description="Mech Studio Native Dlang Industrial Runtime & IDE"
command="${MECH_DIR}/mech_studio_server"
directory="${MECH_DIR}"
command_background=true
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/mech-studio.log"
error_log="/var/log/mech-studio.err"

depend() {
    need net
    after firewall
}
EOF
    $PRIV chmod +x /etc/init.d/mech-studio
    $PRIV rc-update add mech-studio default 2>/dev/null || true
    $PRIV rc-service mech-studio restart
else
    echo "[DEPLOY] No systemd or OpenRC detected; starting mech_studio_server directly..."
    pkill -f "$MECH_DIR/mech_studio_server" 2>/dev/null || true
    nohup "$MECH_DIR/mech_studio_server" >/var/log/mech-studio.log 2>&1 &
fi

echo "[DEPLOY] Mech Studio Edge Deployment Complete on $(hostname) (${ARCH})."
