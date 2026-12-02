#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"

DO_SYNC_ABI=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --sync-abi)
            DO_SYNC_ABI=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--sync-abi]"
            echo "  --sync-abi   Refresh dlang/vendor/mech_abi/ from ../Mech-ABI (or \$MECH_ABI_DIR)"
            exit 0
            ;;
        *)
            echo "[BUILD] FATAL: Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

VENDOR_ABI_DIR="${SCRIPT_DIR}/dlang/vendor/mech_abi"
ABI_FILE_LIST="mech/abi/intercom.d mech/abi/io_shm.d mech/abi/motion.d mech/abi/package.d mech/abi/shm.d"

if [ "$DO_SYNC_ABI" -eq 1 ]; then
    SYNC_SRC_REPO="${MECH_ABI_DIR:-}"
    if [ -z "$SYNC_SRC_REPO" ]; then
        if [ -d "${SCRIPT_DIR}/../Mech-ABI/source/mech/abi" ]; then
            SYNC_SRC_REPO="${SCRIPT_DIR}/../Mech-ABI"
        elif [ -d "${SCRIPT_DIR}/../Mech-ABI-main/source/mech/abi" ]; then
            SYNC_SRC_REPO="${SCRIPT_DIR}/../Mech-ABI-main"
        else
            echo "[SYNC-ABI] FATAL: ../Mech-ABI not found (set MECH_ABI_DIR=/path/to/Mech-ABI)." >&2
            exit 1
        fi
    fi
    if [ ! -f "${SYNC_SRC_REPO}/source/mech/abi/package.d" ] || [ ! -f "${SYNC_SRC_REPO}/LICENSE" ]; then
        echo "[SYNC-ABI] FATAL: Invalid Mech-ABI repository at '${SYNC_SRC_REPO}' (missing source/mech/abi/package.d or LICENSE)." >&2
        exit 1
    fi
    for rel in $ABI_FILE_LIST; do
        if [ ! -f "${SYNC_SRC_REPO}/source/${rel}" ]; then
            echo "[SYNC-ABI] FATAL: Missing '${SYNC_SRC_REPO}/source/${rel}'." >&2
            exit 1
        fi
    done
    SYNC_VER="$(sed -n 's/.*enum string MECH_ABI_VERSION *= *"\([^"]*\)".*/\1/p' "${SYNC_SRC_REPO}/source/mech/abi/package.d")"
    if [ -z "$SYNC_VER" ]; then
        echo "[SYNC-ABI] FATAL: Could not parse MECH_ABI_VERSION from '${SYNC_SRC_REPO}/source/mech/abi/package.d'." >&2
        exit 1
    fi
    mkdir -p "${VENDOR_ABI_DIR}/mech/abi"
    cp -f "${SYNC_SRC_REPO}/LICENSE" "${VENDOR_ABI_DIR}/LICENSE"
    chmod 0644 "${VENDOR_ABI_DIR}/LICENSE"
    for rel in $ABI_FILE_LIST; do
        cp -f "${SYNC_SRC_REPO}/source/${rel}" "${VENDOR_ABI_DIR}/${rel}"
        chmod 0644 "${VENDOR_ABI_DIR}/${rel}"
    done
    {
        printf 'MECH_ABI_VERSION=%s\n' "$SYNC_VER"
        (cd "${VENDOR_ABI_DIR}" && sha256sum $ABI_FILE_LIST)
    } > "${VENDOR_ABI_DIR}/ABI_VERSION"
    chmod 0644 "${VENDOR_ABI_DIR}/ABI_VERSION"
    echo "[SYNC-ABI] Synchronized dlang/vendor/mech_abi/ to Mech-ABI v${SYNC_VER} (5 .d files + MIT LICENSE + SHA-256 manifest)."
    exit 0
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
        CPU_FLAG="-mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt"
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
TORTURE_BIN="${TORTURE_BIN:-${SCRIPT_DIR}/bin/mech-torture}"
AGENT_BIN="${AGENT_BIN:-${SCRIPT_DIR}/bin/mech-studio-agent}"
BDD_MANIFEST="${SCRIPT_DIR}/dlang/source/governance/BDD_VERIFY_MANIFEST"
if [ ! -f "${BDD_MANIFEST}" ]; then
    echo "[BUILD] FATAL: Missing ROBDD manifest at ${BDD_MANIFEST}!" >&2
    exit 1
fi
if ! (cd "${SCRIPT_DIR}/dlang/source/governance" && tail -n 1 BDD_VERIFY_MANIFEST | sha256sum -c >/dev/null 2>&1); then
    echo "[BUILD] FATAL: Vendored ROBDD verifier SHA-256 verification failed in ${BDD_MANIFEST}!" >&2
    exit 1
fi
if [ -f "${SCRIPT_DIR}/../Mech-Bob/source/bob/bdd_verify.d" ]; then
    EXPECTED_BOB_BDD_SHA="$(sed -n 's/^UPSTREAM_MECH_BOB_BDD_VERIFY_SHA256=//p' "${BDD_MANIFEST}")"
    ACTUAL_BOB_BDD_SHA="$(sha256sum "${SCRIPT_DIR}/../Mech-Bob/source/bob/bdd_verify.d" | awk '{print $1}')"
    if [ -n "${EXPECTED_BOB_BDD_SHA}" ] && [ "${EXPECTED_BOB_BDD_SHA}" != "${ACTUAL_BOB_BDD_SHA}" ]; then
        echo "[BDD DRIFT] Sibling ../Mech-Bob/source/bob/bdd_verify.d (${ACTUAL_BOB_BDD_SHA}) differs from ${BDD_MANIFEST} (${EXPECTED_BOB_BDD_SHA})!" >&2
        exit 1
    fi
fi
if [ -n "${MECH_ABI_DIR:-}" ]; then
    if [ -f "${MECH_ABI_DIR}/source/mech/abi/shm.d" ]; then
        ABI_SRC_ROOT="${MECH_ABI_DIR}/source"
    elif [ -f "${MECH_ABI_DIR}/mech/abi/shm.d" ]; then
        ABI_SRC_ROOT="${MECH_ABI_DIR}"
    else
        echo "[BUILD] FATAL: Explicit MECH_ABI_DIR='${MECH_ABI_DIR}' is invalid (expected '${MECH_ABI_DIR}/source/mech/abi/shm.d' or '${MECH_ABI_DIR}/mech/abi/shm.d')." >&2
        exit 1
    fi
    for rel in $ABI_FILE_LIST; do
        if [ ! -f "${ABI_SRC_ROOT}/${rel}" ]; then
            echo "[BUILD] FATAL: Explicit MECH_ABI_DIR='${MECH_ABI_DIR}' is missing '${rel}'." >&2
            exit 1
        fi
    done
else
    if [ ! -f "${VENDOR_ABI_DIR}/ABI_VERSION" ] || [ ! -f "${VENDOR_ABI_DIR}/mech/abi/shm.d" ]; then
        echo "[BUILD] FATAL: Vendored Mech-ABI not found at ${VENDOR_ABI_DIR} (run './build_mech_dlang.sh --sync-abi' or set MECH_ABI_DIR)." >&2
        exit 1
    fi
    if ! (cd "${VENDOR_ABI_DIR}" && tail -n +2 ABI_VERSION | sha256sum -c >/dev/null 2>&1); then
        echo "[BUILD] FATAL: Vendored Mech-ABI SHA-256 manifest verification failed in ${VENDOR_ABI_DIR}/ABI_VERSION!" >&2
        exit 1
    fi
    if [ -d "${SCRIPT_DIR}/../Mech-ABI/source/mech/abi" ]; then
        if ! (cd "${SCRIPT_DIR}/../Mech-ABI/source" && tail -n +2 "${VENDOR_ABI_DIR}/ABI_VERSION" | sha256sum -c >/dev/null 2>&1); then
            echo "[ABI DRIFT] Sibling ../Mech-ABI/source/mech/abi differs from vendored dlang/vendor/mech_abi/ABI_VERSION!" >&2
            echo "[ABI DRIFT] Run './build_mech_dlang.sh --sync-abi' to refresh vendored ABI, or set MECH_ABI_DIR=../Mech-ABI explicitly." >&2
            exit 1
        fi
    fi
    ABI_SRC_ROOT="${VENDOR_ABI_DIR}"
fi
ABI_VER="$(sed -n 's/.*enum string MECH_ABI_VERSION *= *"\([^"]*\)".*/\1/p' "${ABI_SRC_ROOT}/mech/abi/package.d")"
ABI_FLAGS="-I=${ABI_SRC_ROOT} -J=${ABI_SRC_ROOT} -d-version=Have_mech_abi -d-version=Require_mech_abi"
ABI_SOURCES="
${ABI_SRC_ROOT}/mech/abi/shm.d
${ABI_SRC_ROOT}/mech/abi/io_shm.d
${ABI_SRC_ROOT}/mech/abi/motion.d
"
echo "[BUILD] Compiling Mech Studio Native Dlang Server (${OUT_BIN}) [commit=${GIT_COMMIT} arch=${ARCH} opt=${OPT_FLAG} cpu=${CPU_FLAG:-generic} phobos=${PHOBOS_FLAG:-static} abi=v${ABI_VER:-unknown}@${ABI_SRC_ROOT}]..."
rm -f "${OUT_BIN}.new" "${OUT_BIN}.new.o"

CORE_SOURCES="
${ABI_SOURCES}
dlang/source/build_info.d
dlang/source/shm_layout.d
dlang/source/shm_gvl.d
dlang/source/control_loops.d
dlang/source/scheduler.d
dlang/source/webapp_hmi.d
dlang/source/process_mapper.d
dlang/source/hal/hal_core.d
dlang/source/hal/hal_mech_mini.d
dlang/source/hal/mechlink_proto.d
dlang/source/hal/hal_mechlink.d
dlang/source/hal/hal_port_sniffer.d
dlang/source/hal/hal_serial_modbus.d
dlang/source/hal/hal_can_i2c.d
dlang/source/hal/hal_parport.d
dlang/source/hal/hal_comedi.d
dlang/source/hal/hal_mech_driver_net.d
dlang/source/hal/sdk_data_ml.d
dlang/source/hmi/widget_spec.d
dlang/source/hmi/peer_shadow_worker.d
dlang/source/runtime/rt_sync.d
dlang/source/runtime/blackbox.d
dlang/source/runtime/job_queue.d
dlang/source/runtime/axis_supervisor.d
dlang/source/runtime/equipment_bundles.d
dlang/source/runtime/control_plane.d
dlang/source/runtime/sim_backplane.d
dlang/source/runtime/patchbay.d
dlang/source/runtime/motion_primitives.d
dlang/source/runtime/so_compiler.d
dlang/source/runtime/sdk_codegen.d
dlang/source/runtime/sandbox_exec.d
dlang/source/runtime/host_actions.d
dlang/source/runtime/autonomous_rules.d
dlang/source/runtime/selftest.d
dlang/source/storage/schema_migrate.d
dlang/source/storage/cartridge_hydrate.d
dlang/source/storage/snapshot_vault.d
dlang/source/storage/historian_outbox.d
dlang/source/storage/cli_admin_tools.d
dlang/source/governance/bdd_verify.d
dlang/source/governance/routes_agent.d
dlang/source/net/http_core.d
dlang/source/net/auth_rbac.d
dlang/source/net/peer_rpc_client.d
dlang/source/net/routes_hmi_webapp.d
dlang/source/net/routes_studio.d
dlang/source/net/routes_hal_mesh.d
dlang/source/net/routes_devices_db.d
dlang/source/net/routes_fleet.d
dlang/source/net/routes_control_plane.d
dlang/source/net/routes_bob.d
"

TORTURE_SOURCES="
dlang/source/torture_main.d
dlang/source/torture/package.d
dlang/source/torture/suite_h1_governance.d
dlang/source/torture/suite_h2_seqlock_canary.d
dlang/source/torture/suite_h3_wraparound_fuzz.d
dlang/source/torture/suite_h4_chaos_sensors.d
dlang/source/torture/suite_h5_protocol_vault.d
"

mkdir -p "$(dirname "${TORTURE_BIN}")" "$(dirname "${AGENT_BIN}")"
rm -f "${TORTURE_BIN}.new" "${TORTURE_BIN}.new.o" "${AGENT_BIN}.new" "${AGENT_BIN}.new.o"

if [ "${MEM_KB:-4096000}" -lt 2500000 ]; then
    OBJS=""
    for src in $CORE_SOURCES; do
        flat="$(printf '%s' "$src" | tr '/.' '__')"
        obj="${BUILD_OBJ_DIR}/${flat}.o"
        echo "  [CC] $src -> $obj"
        # shellcheck disable=SC2086
        ldc2 -c $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $ABI_FLAGS -Idlang/source -J=hal_build "$src" -of="$obj"
        OBJS="$OBJS $obj"
    done
    TORTURE_OBJS=""
    for tsrc in $TORTURE_SOURCES; do
        tflat="$(printf '%s' "$tsrc" | tr '/.' '__')"
        tobj="${BUILD_OBJ_DIR}/${tflat}.o"
        echo "  [CC] $tsrc -> $tobj"
        # shellcheck disable=SC2086
        ldc2 -c $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $ABI_FLAGS -Idlang/source -J=hal_build "$tsrc" -of="$tobj"
        TORTURE_OBJS="$TORTURE_OBJS $tobj"
    done
    MAIN_OBJ="${BUILD_OBJ_DIR}/main.o"
    # shellcheck disable=SC2086
    ldc2 -c $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $ABI_FLAGS -Idlang/source -J=hal_build dlang/source/main.d -of="$MAIN_OBJ"
    echo "  [LD] Linking ${OUT_BIN}.new..."
    # shellcheck disable=SC2086
    ldc2 $CPU_FLAG $PHOBOS_FLAG "$MAIN_OBJ" $OBJS \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${OUT_BIN}.new"
    echo "  [LD] Linking ${TORTURE_BIN}.new..."
    # shellcheck disable=SC2086
    ldc2 $CPU_FLAG $PHOBOS_FLAG $TORTURE_OBJS $OBJS \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${TORTURE_BIN}.new"
else
    CORE_OBJ="${BUILD_OBJ_DIR}/mech_studio_core.o"
    # shellcheck disable=SC2086
    ldc2 -c $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $ABI_FLAGS \
        -Idlang/source \
        -J=hal_build \
        $CORE_SOURCES \
        -of="${CORE_OBJ}"

    # shellcheck disable=SC2086
    ldc2 $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $PHOBOS_FLAG $ABI_FLAGS \
        -Idlang/source \
        -J=hal_build \
        -od="${BUILD_OBJ_DIR}" \
        dlang/source/main.d "${CORE_OBJ}" \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${OUT_BIN}.new"

    echo "[BUILD] Linking Standalone Verification & Benchmark Harness (${TORTURE_BIN})..."
    # shellcheck disable=SC2086
    ldc2 $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $PHOBOS_FLAG $ABI_FLAGS \
        -Idlang/source \
        -J=hal_build \
        -od="${BUILD_OBJ_DIR}" \
        $TORTURE_SOURCES "${CORE_OBJ}" \
        -L--export-dynamic \
        -L-E \
        $SQLITE_FLAG \
        -L-ldl \
        -L-lpthread \
        -L-lm \
        -of="${TORTURE_BIN}.new"
fi

echo "[BUILD] Compiling Standalone Coding-Agent CLI & MCP Stdio Server (${AGENT_BIN})..."
# shellcheck disable=SC2086
ldc2 $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $PHOBOS_FLAG $ABI_FLAGS \
    -Idlang/source \
    -od="${BUILD_OBJ_DIR}" \
    dlang/source/agent_cli_main.d \
    dlang/source/build_info.d \
    -L-lpthread \
    -L-lm \
    -of="${AGENT_BIN}.new"

rm -rf "${BUILD_OBJ_DIR}"
rm -f "${OUT_BIN}.new.o" "${OUT_BIN}.o" "${TORTURE_BIN}.new.o" "${TORTURE_BIN}.o" "${AGENT_BIN}.new.o" "${AGENT_BIN}.o"
rm -f /dev/shm/mech_build/libblock_* /dev/shm/mech_build/wrap_* 2>/dev/null || true
chmod 0755 "${OUT_BIN}.new" "${TORTURE_BIN}.new" "${AGENT_BIN}.new"

echo "[BUILD] Executing pre-swap OTA verification gate (${OUT_BIN}.new --selftest)..."
if ! MECH_AGENT_BIN="${AGENT_BIN}.new" "${OUT_BIN}.new" --selftest; then
    echo "[BUILD] FATAL: --selftest gate FAILED! Leaving existing ${OUT_BIN} untouched." >&2
    rm -f "${OUT_BIN}.new" "${TORTURE_BIN}.new" "${AGENT_BIN}.new" "${SCRIPT_DIR}/hal_build/Karbon_300.d"
    exit 1
fi
rm -f "${SCRIPT_DIR}/hal_build/Karbon_300.d"

mv -f "${OUT_BIN}.new" "${OUT_BIN}"
mv -f "${TORTURE_BIN}.new" "${TORTURE_BIN}"
mv -f "${AGENT_BIN}.new" "${AGENT_BIN}"
chmod 0755 "${OUT_BIN}" "${TORTURE_BIN}" "${AGENT_BIN}"
du -h "${OUT_BIN}" "${TORTURE_BIN}" "${AGENT_BIN}"
echo "[BUILD] SUCCESS: ${OUT_BIN}, ${TORTURE_BIN}, and ${AGENT_BIN} compiled and verified."

HMI_BIN="${HMI_BIN:-${SCRIPT_DIR}/mech_hmi}"
RAYLIB_LIB=""
for rl in \
    /usr/local/lib/libraylib.a \
    /usr/lib/x86_64-linux-gnu/libraylib.a \
    /usr/lib/aarch64-linux-gnu/libraylib.a \
    /usr/lib/arm-linux-gnueabihf/libraylib.a \
    /usr/lib/libraylib.a \
    /usr/local/lib/libraylib.so \
    /usr/lib/x86_64-linux-gnu/libraylib.so \
    /usr/lib/aarch64-linux-gnu/libraylib.so \
    /usr/lib/arm-linux-gnueabihf/libraylib.so \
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
    RAYLIB_LINK_ARG="-L-lraylib"
    case "$RAYLIB_LIB" in
        *.a) RAYLIB_LINK_ARG="-L${RAYLIB_LIB}" ;;
    esac
    # shellcheck disable=SC2086
    if ldc2 $OPT_FLAG -release -boundscheck=on -wi $CPU_FLAG $PHOBOS_FLAG $ABI_FLAGS \
        -Idlang/source \
        -od="${BUILD_OBJ_DIR}" \
        $ABI_SOURCES \
        dlang/source/hmi_raylib.d \
        dlang/source/hmi/widget_spec.d \
        dlang/source/runtime/rt_sync.d \
        dlang/source/shm_layout.d \
        dlang/source/shm_gvl.d \
        $RAYLIB_LINK_ARG \
        -L-lGL \
        -L-lm \
        -L-lpthread \
        -L-ldl \
        -L-lrt \
        -L-lX11 \
        -of="${HMI_BIN}.new"; then
        rm -rf "${BUILD_OBJ_DIR}"
        rm -f "${HMI_BIN}.new.o" "${HMI_BIN}.o"
        if readelf -d "${HMI_BIN}.new" 2>/dev/null | grep -qi 'raylib'; then
            echo "[BUILD] FATAL: ${HMI_BIN}.new has undeclared dynamic libraylib dependency!" >&2
            rm -f "${HMI_BIN}.new"
            exit 1
        fi
        chmod 0755 "${HMI_BIN}.new"
        mv -f "${HMI_BIN}.new" "${HMI_BIN}"
        du -h "${HMI_BIN}"
        echo "[BUILD] SUCCESS: ${HMI_BIN} compiled (static raylib verified)."
    else
        rm -rf "${BUILD_OBJ_DIR}"
        echo "[BUILD] FATAL: Failed to link ${HMI_BIN}." >&2
        exit 1
    fi
fi

find "${SCRIPT_DIR}" -path "${SCRIPT_DIR}/.git" -prune -o -name '*.o' -exec rm -f {} + 2>/dev/null || true
