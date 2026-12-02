#!/bin/sh
# =============================================================================
# Mech-Studio Scoped Sudoers Installer for Ethernet Port Roles (Idempotent)
# =============================================================================
# Installs setup_fieldbus_nic.sh to /usr/local/libexec/mech-studio/setup_fieldbus_nic.sh
# owned strictly root:root (0755) inside root-owned 0755 /usr/local/libexec and
# /usr/local/libexec/mech-studio directories, and installs /etc/sudoers.d/mech-fieldbus
# (root:root, 0440, visudo -cf verified) granting the unprivileged Mech-Studio
# service user NOPASSWD execution strictly and exclusively for
# /usr/local/libexec/mech-studio/setup_fieldbus_nic.sh.
#
# Usage:
#   sudo ./scripts/install_fieldbus_sudoers.sh [service_user] [mech_dir]
#   ./scripts/install_fieldbus_sudoers.sh --best-effort
# =============================================================================
set -eu

BEST_EFFORT=0
REQ_USER=""
REQ_DIR=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --best-effort)
            BEST_EFFORT=1
            shift
            ;;
        --user)
            REQ_USER="${2:-}"
            shift 2
            ;;
        --dir)
            REQ_DIR="${2:-}"
            shift 2
            ;;
        *)
            if [ -z "$REQ_USER" ]; then
                REQ_USER="$1"
            elif [ -z "$REQ_DIR" ]; then
                REQ_DIR="$1"
            fi
            shift
            ;;
    esac
done

SCRIPT_SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "")"
if [ -n "$REQ_DIR" ]; then
    MECH_DIR="$REQ_DIR"
elif [ -n "$SCRIPT_SELF_DIR" ] && [ -f "$SCRIPT_SELF_DIR/setup_fieldbus_nic.sh" ]; then
    MECH_DIR="$(cd "$SCRIPT_SELF_DIR/.." && pwd)"
elif [ -d "/usr/lib/mech/mech-studio" ]; then
    MECH_DIR="/usr/lib/mech/mech-studio"
elif [ -d "/opt/MechStudio" ]; then
    MECH_DIR="/opt/MechStudio"
else
    MECH_DIR="/opt/Mech-Studio"
fi

# Detect unprivileged Mech-Studio service user
SERVICE_USER="$REQ_USER"
if [ -z "$SERVICE_USER" ]; then
    for unit_cand in /etc/systemd/system/mech-studio.service /lib/systemd/system/mech-studio.service; do
        if [ -f "$unit_cand" ]; then
            UNIT_USER="$(awk -F= '/^[[:space:]]*User=/{gsub(/[[:space:]]/, "", $2); print $2; exit}' "$unit_cand" 2>/dev/null || true)"
            if [ -n "$UNIT_USER" ] && [ "$UNIT_USER" != "root" ]; then
                SERVICE_USER="$UNIT_USER"
                break
            fi
        fi
    done
fi
if [ -z "$SERVICE_USER" ] && id -u mech-studio >/dev/null 2>&1; then
    SERVICE_USER="mech-studio"
fi
if [ -z "$SERVICE_USER" ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    SERVICE_USER="${SUDO_USER}"
fi
if [ -z "$SERVICE_USER" ] && command -v stat >/dev/null 2>&1; then
    for probe_path in "$MECH_DIR/mech_studio.sqlite" "$MECH_DIR"; do
        if [ -e "$probe_path" ]; then
            OWNER_U="$(stat -c '%U' "$probe_path" 2>/dev/null || true)"
            if [ -n "$OWNER_U" ] && [ "$OWNER_U" != "root" ] && [ "$OWNER_U" != "UNKNOWN" ]; then
                SERVICE_USER="$OWNER_U"
                break
            fi
        fi
    done
fi
if [ -z "$SERVICE_USER" ] && [ -n "${USER:-}" ] && [ "${USER}" != "root" ]; then
    SERVICE_USER="${USER}"
fi

if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
        if [ "$BEST_EFFORT" -eq 1 ]; then
            exec sudo -n "$0" --best-effort --user "$SERVICE_USER" --dir "$MECH_DIR"
        else
            exec sudo -n "$0" --user "$SERVICE_USER" --dir "$MECH_DIR"
        fi
    fi
    if [ "$BEST_EFFORT" -eq 1 ]; then
        chmod 0755 "$MECH_DIR/scripts/setup_fieldbus_nic.sh" "$MECH_DIR/scripts/install_fieldbus_sudoers.sh" 2>/dev/null || true
        exit 0
    fi
    echo "[ERROR] Root privileges required to install /usr/local/libexec/mech-studio/setup_fieldbus_nic.sh and /etc/sudoers.d/mech-fieldbus." >&2
    exit 1
fi

SRC_SCRIPT=""
for cand_dir in "$MECH_DIR" "/opt/MechStudio" "/opt/Mech-Studio"; do
    if [ -f "$cand_dir/scripts/setup_fieldbus_nic.sh" ]; then
        SRC_SCRIPT="$cand_dir/scripts/setup_fieldbus_nic.sh"
        chmod 0755 "$cand_dir/scripts/setup_fieldbus_nic.sh" 2>/dev/null || true
        break
    fi
done

if [ -z "$SRC_SCRIPT" ]; then
    echo "[ERROR] Could not locate scripts/setup_fieldbus_nic.sh under $MECH_DIR" >&2
    exit 1
fi

# 1. Create & verify strict 0755 root:root directory chain in /usr/local/libexec/mech-studio
LIBEXEC_BASE="/usr/local/libexec"
LIBEXEC_DIR="/usr/local/libexec/mech-studio"
LIBEXEC_SCRIPT="${LIBEXEC_DIR}/setup_fieldbus_nic.sh"

mkdir -p "$LIBEXEC_DIR"
chown root:root /usr/local "$LIBEXEC_BASE" "$LIBEXEC_DIR"
chmod 0755 "$LIBEXEC_BASE" "$LIBEXEC_DIR"

TMP_BIN="$(mktemp "${LIBEXEC_DIR}/.setup_fieldbus_nic.XXXXXX")"
cp -f "$SRC_SCRIPT" "$TMP_BIN"
chown root:root "$TMP_BIN"
chmod 0755 "$TMP_BIN"
mv -f "$TMP_BIN" "$LIBEXEC_SCRIPT"

if command -v stat >/dev/null 2>&1; then
    for d in "$LIBEXEC_BASE" "$LIBEXEC_DIR" "$LIBEXEC_SCRIPT"; do
        D_OWN="$(stat -c '%u:%g' "$d")"
        D_MODE="$(stat -c '%a' "$d")"
        if [ "$D_OWN" != "0:0" ] || [ "$D_MODE" != "755" ]; then
            echo "[ERROR] Ownership/mode verification failed on $d (got ${D_OWN} ${D_MODE}, expected 0:0 755)" >&2
            exit 1
        fi
    done
fi

# 2. Build scoped /etc/sudoers.d/mech-fieldbus pointing EXCLUSIVELY to /usr/local/libexec/mech-studio/setup_fieldbus_nic.sh
if [ -n "$SERVICE_USER" ] && [ "$SERVICE_USER" != "root" ] && id -u "$SERVICE_USER" >/dev/null 2>&1; then
    mkdir -p /etc/sudoers.d
    SUDOERS_DST="/etc/sudoers.d/mech-fieldbus"
    TMP_SUDO="$(mktemp /etc/sudoers.d/.mech_fieldbus_XXXXXX)"
    cat > "$TMP_SUDO" <<EOF
# Managed by Mech-Studio — Scoped NOPASSWD exclusively for root-owned libexec Ethernet Port Role helper
Defaults!${LIBEXEC_SCRIPT} !requiretty
${SERVICE_USER} ALL=(root) NOPASSWD: ${LIBEXEC_SCRIPT}
EOF
    chown root:root "$TMP_SUDO"
    chmod 0440 "$TMP_SUDO"

    if command -v visudo >/dev/null 2>&1; then
        if ! visudo -cf "$TMP_SUDO" >/dev/null 2>&1; then
            echo "[ERROR] visudo syntax validation failed for $TMP_SUDO" >&2
            rm -f "$TMP_SUDO"
            exit 1
        fi
    fi

    mv -f "$TMP_SUDO" "$SUDOERS_DST"
    chown root:root "$SUDOERS_DST"
    chmod 0440 "$SUDOERS_DST"
    rm -f /etc/sudoers.d/mech-fieldbus-nic
    echo "[OK] Installed ${LIBEXEC_SCRIPT} (0755 root:root) and ${SUDOERS_DST} (0440) for user '${SERVICE_USER}'."
fi
