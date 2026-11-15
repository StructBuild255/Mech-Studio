#!/bin/sh
# ==============================================================================
# MECH STUDIO // REPO-AGNOSTIC SYSTEM UPDATER (update.sh)
# Preserves all .sqlite cartridges, pulls the active branch from origin,
# recompiles mech_studio_server with LDC2, enforces the --selftest OTA gate
# BEFORE swapping binaries or restarting mech-studio.service, and enforces
# strict file permission hygiene.
# ==============================================================================
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"

if [ -n "${MECH_REPO_URL:-}" ]; then
    git remote set-url origin "${MECH_REPO_URL}" 2>/dev/null || git remote add origin "${MECH_REPO_URL}" 2>/dev/null || true
fi

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'main')"
if [ -z "${BRANCH}" ] || [ "${BRANCH}" = "HEAD" ]; then
    BRANCH="main"
fi

echo "=================================================================="
echo " MECH STUDIO // UPDATING FROM origin (${BRANCH})"
echo "=================================================================="

git reset --hard HEAD >/dev/null 2>&1 || true
git fetch -q origin "${BRANCH}"
git reset --hard "origin/${BRANCH}"

rm -f /dev/shm/mech_build/libblock_* /dev/shm/mech_build/wrap_* 2>/dev/null || true
find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -name '*.o' -exec rm -f {} + 2>/dev/null || true
chmod 0755 "${SCRIPT_DIR}"/*.sh "${SCRIPT_DIR}/scripts"/*.sh 2>/dev/null || true

# Build & run ./mech_studio_server.new --selftest BEFORE touching the live binary or service
./build_mech_dlang.sh

# Enforce deterministic file mode hygiene (go-w; 0755 dirs/scripts/bins, 0644 files, 0600 DBs & token)
chmod -R go-w "${SCRIPT_DIR}" 2>/dev/null || true
find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -path "${SCRIPT_DIR}/.venv" -prune -o -type d -exec chmod 0755 {} + 2>/dev/null || true
find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -path "${SCRIPT_DIR}/.venv" -prune -o -type f ! -name '*.sh' ! -name 'mech_studio_server*' ! -name 'mech_hmi*' -exec chmod 0644 {} + 2>/dev/null || true
chmod 0755 "${SCRIPT_DIR}"/*.sh "${SCRIPT_DIR}/scripts"/*.sh "${SCRIPT_DIR}/mech_studio_server" 2>/dev/null || true
[ -f "${SCRIPT_DIR}/mech_hmi" ] && chmod 0755 "${SCRIPT_DIR}/mech_hmi" 2>/dev/null || true
find "${SCRIPT_DIR}" -maxdepth 2 \( -name '*.sqlite*' -o -name '*.db*' -o -name '.local_api_token' -o -name '.initial_admin_credentials' -o -name '.mech_cartridge.json' \) -exec chmod 0600 {} + 2>/dev/null || true
if [ -x "${SCRIPT_DIR}/scripts/install_fieldbus_sudoers.sh" ]; then
    "${SCRIPT_DIR}/scripts/install_fieldbus_sudoers.sh" --best-effort || true
fi

if [ "${MECH_SKIP_RESTART:-0}" != "1" ]; then
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl restart mech-studio.service 2>/dev/null || sudo -n systemctl restart mech-studio.service 2>/dev/null || pkill -HUP -f mech_studio_server 2>/dev/null || true
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service mech-studio restart 2>/dev/null || sudo -n rc-service mech-studio restart 2>/dev/null || pkill -HUP -f mech_studio_server 2>/dev/null || true
    else
        pkill -HUP -f mech_studio_server 2>/dev/null || true
    fi
    echo "[OK] Mech Studio updated, verified (--selftest), and restarted."
else
    echo "[OK] Mech Studio updated, compiled, and verified (--selftest)."
fi
