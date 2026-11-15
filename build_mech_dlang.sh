#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"
mkdir -m 0700 -p /dev/shm/mech_build 2>/dev/null || true
if [ -d /dev/shm/mech_build ] && [ ! -L /dev/shm/mech_build ] && [ "$(stat -c '%u' /dev/shm/mech_build 2>/dev/null || echo -1)" = "$(id -u)" ]; then
    chmod 0700 /dev/shm/mech_build 2>/dev/null || true
fi

# Clean any stray .o files inside workspace and prepare isolated mktemp build dir
find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -name '*.o' -exec rm -f {} + 2>/dev/null || true
BUILD_OBJ_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mech_build_obj.XXXXXX")"
trap 'rm -rf "${BUILD_OBJ_DIR}"' EXIT INT TERM

# Generate deterministic compile-time build_info.d (zero runtime git subprocesses)
GIT_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo 'unknown')"
BUILD_UTC="$(date -u +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '1970-01-01T00:00:00Z')"
cat > dlang/source/build_info.d <<EOF
module build_info;

enum string MECH_GIT_COMMIT = "${GIT_COMMIT}";
enum string MECH_BUILD_UTC  = "${BUILD_UTC}";
EOF

ARCH="$(uname -m 2>/dev/null || echo x86_64)"
CPU_FLAG=""
OPT_FLAG="-O3"
MEM_KB="$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 4096000)"
if [ "${MEM_KB:-4096000}" -lt 2500000 ]; then
    OPT_FLAG="-O1"
fi

case "$ARCH" in
    x86_64|amd64)
        CPU_FLAG="-mcpu=native"
        ;;
    aarch64|arm64)
        if [ -f /proc/device-tree/model ] && grep -qi "Raspberry Pi 3" /proc/device-tree/model 2>/dev/null; then
            CPU_FLAG="-mcpu=cortex-a53"
            OPT_FLAG="-O1"
        fi
        ;;
    arm*)
        CPU_FLAG=""
        OPT_FLAG="-O1"
        ;;
esac

PHOBOS_FLAG=""
for p in \
    /usr/lib/x86_64-linux-gnu/libphobos2-ldc-shared.so \
    /usr/lib/aarch64-linux-gnu/libphobos2-ldc-shared.so \
    /usr/lib/arm-linux-gnueabihf/libphobos2-ldc-shared.so \
    /usr/lib/libphobos2-ldc-shared.so \
    /usr/local/lib/libphobos2-ldc-shared.so \
    /lib/libphobos2-ldc-shared.so; do
    if [ -e "$p" ]; then
        PHOBOS_FLAG="-link-defaultlib-shared"
        break
    fi
done

SQLITE_FLAG="-L-lsqlite3"
for s in \
    /usr/lib/x86_64-linux-gnu/libsqlite3.so \
    /usr/lib/aarch64-linux-gnu/libsqlite3.so \
    /usr/lib/arm-linux-gnueabihf/libsqlite3.so \
    /usr/lib/libsqlite3.so; do
    if [ -e "$s" ]; then
        SQLITE_FLAG="-L-lsqlite3"
        break
    fi
    if [ -e "${s}.0" ]; then
        SQLITE_FLAG="-L${s}.0"
        break
    fi
done

OUT_BIN="${OUT_BIN:-${SCRIPT_DIR}/mech_studio_server}"
echo "[BUILD] Compiling Mech Studio Native Dlang Server (${OUT_BIN}) [commit=${GIT_COMMIT} arch=${ARCH} opt=${OPT_FLAG} cpu=${CPU_FLAG:-generic} phobos=${PHOBOS_FLAG:-static}]..."
rm -f "${OUT_BIN}.new" "${OUT_BIN}.new.o"

SOURCES="
dlang/source/main.d
dlang/source/build_info.d
dlang/source/shm_layout.d
dlang/source/shm_gvl.d
dlang/source/control_loops.d
dlang/source/scheduler.d
dlang/source/webapp_hmi.d
dlang/source/process_mapper.d
dlang/source/hal_io.d
dlang/source/hal/hal_core.d
dlang/source/hal/hal_mech_mini.d
dlang/source/hal/mechlink_proto.d
dlang/source/hal/hal_mechlink.d
dlang/source/hal/hal_port_sniffer.d
dlang/source/hal/hal_serial_modbus.d
dlang/source/hal/hal_can_i2c.d
dlang/source/hal/sdk_data_ml.d
dlang/source/hmi/widget_spec.d
dlang/source/hmi/peer_shadow_worker.d
dlang/source/block_compiler.d
dlang/source/runtime/blackbox.d
dlang/source/runtime/job_queue.d
dlang/source/runtime/so_compiler.d
dlang/source/runtime/sdk_codegen.d
dlang/source/runtime/sandbox_exec.d
dlang/source/runtime/selftest.d
dlang/source/db.d
dlang/source/storage/schema_migrate.d
dlang/source/storage/cartridge_hydrate.d
dlang/source/storage/snapshot_vault.d
dlang/source/storage/historian_outbox.d
dlang/source/http_server.d
dlang/source/net/http_core.d
dlang/source/net/auth_rbac.d
dlang/source/net/peer_rpc_client.d
dlang/source/net/routes_hmi_webapp.d
dlang/source/net/routes_studio.d
dlang/source/net/routes_hal_mesh.d
dlang/source/net/routes_devices_db.d
dlang/source/net/routes_fleet.d
"

if [ "${MEM_KB:-4096000}" -lt 2500000 ]; then
    OBJS=""
    for src in $SOURCES; do
        flat="$(printf '%s' "$src" | tr '/.' '__')"
        obj="${BUILD_OBJ_DIR}/${flat}.o"
        echo "  [CC] $src -> $obj"
        # shellcheck disable=SC2086
        ldc2 -c $OPT_FLAG -release -wi $CPU_FLAG -Idlang/source -J=hal_build "$src" -of="$obj"
        OBJS="$OBJS $obj"
    done
    echo "  [LD] Linking ${OUT_BIN}.new..."
    # shellcheck disable=SC2086
    ldc2 $CPU_FLAG $PHOBOS_FLAG $OBJS \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${OUT_BIN}.new"
else
    # shellcheck disable=SC2086
    ldc2 $OPT_FLAG -release -wi $CPU_FLAG $PHOBOS_FLAG \
        -Idlang/source \
        -J=hal_build \
        -od="${BUILD_OBJ_DIR}" \
        $SOURCES \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${OUT_BIN}.new"
fi

rm -rf "${BUILD_OBJ_DIR}"
rm -f "${OUT_BIN}.new.o" "${OUT_BIN}.o"
rm -f /dev/shm/mech_build/libblock_* /dev/shm/mech_build/wrap_* 2>/dev/null || true
chmod 0755 "${OUT_BIN}.new"

echo "[BUILD] Executing pre-swap OTA verification gate (${OUT_BIN}.new --selftest)..."
if ! "${OUT_BIN}.new" --selftest; then
    echo "[BUILD] FATAL: --selftest gate FAILED! Leaving existing ${OUT_BIN} untouched." >&2
    rm -f "${OUT_BIN}.new"
    exit 1
fi

mv -f "${OUT_BIN}.new" "${OUT_BIN}"
chmod 0755 "${OUT_BIN}"
du -h "${OUT_BIN}"
echo "[BUILD] SUCCESS: ${OUT_BIN} compiled and verified."

HMI_BIN="${SCRIPT_DIR}/mech_hmi"
RAYLIB_LIB=""
for rl in \
    /usr/local/lib/libraylib.a \
    /usr/local/lib/libraylib.so \
    /usr/lib/x86_64-linux-gnu/libraylib.a \
    /usr/lib/x86_64-linux-gnu/libraylib.so \
    /usr/lib/aarch64-linux-gnu/libraylib.a \
    /usr/lib/aarch64-linux-gnu/libraylib.so \
    /usr/lib/arm-linux-gnueabihf/libraylib.a \
    /usr/lib/arm-linux-gnueabihf/libraylib.so \
    /usr/lib/libraylib.a \
    /usr/lib/libraylib.so; do
    if [ -e "$rl" ]; then
        RAYLIB_LIB="$rl"
        break
    fi
done

if [ -n "$RAYLIB_LIB" ] && [ -f "dlang/source/hmi_raylib.d" ]; then
    echo "[BUILD] Compiling Native Raylib HMI (${HMI_BIN}) [raylib=${RAYLIB_LIB}]..."
    rm -f "${HMI_BIN}.new" "${HMI_BIN}.new.o"
    mkdir -p "${BUILD_OBJ_DIR}"
    # shellcheck disable=SC2086
    if ldc2 $OPT_FLAG -release -wi $CPU_FLAG $PHOBOS_FLAG \
        -Idlang/source \
        -od="${BUILD_OBJ_DIR}" \
        dlang/source/hmi_raylib.d \
        dlang/source/hmi/widget_spec.d \
        dlang/source/shm_layout.d \
        dlang/source/shm_gvl.d \
        -L-L/usr/local/lib \
        -L-lraylib \
        -L-lGL \
        -L-lm \
        -L-lpthread \
        -L-ldl \
        -L-lrt \
        -L-lX11 \
        -of="${HMI_BIN}.new"; then
        rm -rf "${BUILD_OBJ_DIR}"
        rm -f "${HMI_BIN}.new.o" "${HMI_BIN}.o"
        chmod 0755 "${HMI_BIN}.new"
        mv -f "${HMI_BIN}.new" "${HMI_BIN}"
        du -h "${HMI_BIN}"
        echo "[BUILD] SUCCESS: ${HMI_BIN} compiled."
    else
        rm -rf "${BUILD_OBJ_DIR}"
        echo "[BUILD] WARN: Failed to link ${HMI_BIN}; continuing with Web HMI."
    fi
fi

find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -name '*.o' -exec rm -f {} + 2>/dev/null || true
