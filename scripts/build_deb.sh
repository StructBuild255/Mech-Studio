#!/usr/bin/env bash
# Deterministic v1.2 Debian amd64 Package Builder & Gate Runner for Mech-Studio
# Conforms strictly to PACKAGING_LAW_v1.2.md
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VENDOR_ABI_DIR="$REPO_ROOT/dlang/vendor/mech_abi"

PKG_NAME="mech-studio"
PKG_VERSION="${PKG_VERSION:-1.9.1}"
ARCH="amd64"
DEB_FILE="${PKG_NAME}_${PKG_VERSION}_${ARCH}.deb"
DIST_DIR="$REPO_ROOT/dist"

if [ ! -f "$VENDOR_ABI_DIR/ABI_VERSION" ]; then
    echo "[FAIL] Missing $VENDOR_ABI_DIR/ABI_VERSION" >&2
    exit 1
fi
EXPECTED_ABI_VER="$(sed -n 's/^MECH_ABI_VERSION=//p' "$VENDOR_ABI_DIR/ABI_VERSION")"
if [ -z "$EXPECTED_ABI_VER" ]; then
    echo "[FAIL] Invalid MECH_ABI_VERSION header in $VENDOR_ABI_DIR/ABI_VERSION" >&2
    exit 1
fi

ABI_TEST_SCRIPT=""
if [ -n "${MECH_ABI_DIR:-}" ]; then
    if [ -f "$MECH_ABI_DIR/source/mech/abi/shm.d" ]; then
        ABI_SRC_ROOT="$MECH_ABI_DIR/source"
        [ -x "$MECH_ABI_DIR/scripts/test_abi.sh" ] && ABI_TEST_SCRIPT="$MECH_ABI_DIR/scripts/test_abi.sh"
    elif [ -f "$MECH_ABI_DIR/mech/abi/shm.d" ]; then
        ABI_SRC_ROOT="$MECH_ABI_DIR"
    else
        echo "[FAIL] Explicit MECH_ABI_DIR='$MECH_ABI_DIR' is invalid (missing mech/abi/*.d)" >&2
        exit 1
    fi
else
    if ! (cd "$VENDOR_ABI_DIR" && tail -n +2 ABI_VERSION | sha256sum -c >/dev/null 2>&1); then
        echo "[FAIL] Vendored Mech-ABI SHA-256 manifest verification failed in $VENDOR_ABI_DIR/ABI_VERSION" >&2
        exit 1
    fi
    if [ -d "$REPO_ROOT/../Mech-ABI/source/mech/abi" ]; then
        if ! (cd "$REPO_ROOT/../Mech-ABI/source" && tail -n +2 "$VENDOR_ABI_DIR/ABI_VERSION" | sha256sum -c >/dev/null 2>&1); then
            echo "[ABI DRIFT] Sibling ../Mech-ABI/source/mech/abi differs from vendored dlang/vendor/mech_abi/ABI_VERSION!" >&2
            echo "[ABI DRIFT] Run './build_mech_dlang.sh --sync-abi' or set MECH_ABI_DIR=../Mech-ABI." >&2
            exit 1
        fi
        [ -x "$REPO_ROOT/../Mech-ABI/scripts/test_abi.sh" ] && ABI_TEST_SCRIPT="$REPO_ROOT/../Mech-ABI/scripts/test_abi.sh"
    fi
    ABI_SRC_ROOT="$VENDOR_ABI_DIR"
fi

RESOLVED_ABI_VER="$(sed -n 's/.*enum string MECH_ABI_VERSION *= *"\([^"]*\)".*/\1/p' "$ABI_SRC_ROOT/mech/abi/package.d")"
if [ "$RESOLVED_ABI_VER" != "$EXPECTED_ABI_VER" ]; then
    echo "[FAIL] Mech-ABI version mismatch: package.d has '$RESOLVED_ABI_VER', ABI_VERSION expects '$EXPECTED_ABI_VER'" >&2
    exit 1
fi

STAGE_TMP="$(mktemp -d /tmp/mech-studio-deb.XXXXXX)"
cleanup() {
    rm -rf "$STAGE_TMP"
    rm -rf "$REPO_ROOT/bin"
    rm -f "$REPO_ROOT/mech_studio_server" "$REPO_ROOT/mech_hmi" "$REPO_ROOT/dlang/source/build_info.d"
}
trap cleanup EXIT

echo "==> [1/5] Running Mech-ABI v${EXPECTED_ABI_VER} contract verification gate..."
if [ -n "$ABI_TEST_SCRIPT" ]; then
    MECH_STUDIO_DIR="$REPO_ROOT" "$ABI_TEST_SCRIPT" --require-studio
else
    ldc2 -O2 -wi -boundscheck=on -c \
        -mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt \
        -I="$ABI_SRC_ROOT" \
        "$ABI_SRC_ROOT/mech/abi/package.d" \
        "$ABI_SRC_ROOT/mech/abi/shm.d" \
        "$ABI_SRC_ROOT/mech/abi/io_shm.d" \
        "$ABI_SRC_ROOT/mech/abi/intercom.d" \
        "$ABI_SRC_ROOT/mech/abi/motion.d" \
        "$REPO_ROOT/dlang/source/shm_layout.d" \
        -od="$STAGE_TMP/abi_x64_obj"
    ldc2 -mtriple=aarch64-linux-gnu -O2 -wi -boundscheck=on -c \
        -I="$ABI_SRC_ROOT" \
        "$ABI_SRC_ROOT/mech/abi/package.d" \
        "$ABI_SRC_ROOT/mech/abi/shm.d" \
        "$ABI_SRC_ROOT/mech/abi/io_shm.d" \
        "$ABI_SRC_ROOT/mech/abi/intercom.d" \
        "$ABI_SRC_ROOT/mech/abi/motion.d" \
        -od="$STAGE_TMP/abi_arm64_obj"
    echo "[PASS] Standalone vendored Mech-ABI v${EXPECTED_ABI_VER} x86_64 + arm64 static asserts & SHA-256 manifest verified."
fi

echo "==> [2/5] Compiling Mech-Studio, mech-torture & mech-studio-agent (enforcing Mech-ABI v${EXPECTED_ABI_VER} + ROBDD manifest) & running --selftest + --ci..."
if ! (cd "$REPO_ROOT/dlang/source/governance" && tail -n 1 BDD_VERIFY_MANIFEST | sha256sum -c >/dev/null 2>&1); then
    echo "[FAIL] Vendored ROBDD verifier SHA-256 manifest verification failed in dlang/source/governance/BDD_VERIFY_MANIFEST" >&2
    exit 1
fi
(
    cd "$REPO_ROOT"
    MECH_REQUIRE_ABI=1 \
        OUT_BIN="$STAGE_TMP/mech_studio_server" \
        TORTURE_BIN="$STAGE_TMP/mech-torture" \
        AGENT_BIN="$STAGE_TMP/mech-studio-agent" \
        ./build_mech_dlang.sh
)
"$STAGE_TMP/mech_studio_server" --version
"$STAGE_TMP/mech-studio-agent" --version
"$STAGE_TMP/mech-studio-agent" --help >/dev/null
"$STAGE_TMP/mech-torture" --ci
MECH_AGENT_BIN="$STAGE_TMP/mech-studio-agent" "$STAGE_TMP/mech-torture" --hostile-ci

echo "==> [3/5] Running zero-Python native migrate-opt-studio, stamp-motion-bench & mech-studio-passwd --selftest gates..."
MECH_STUDIO_BIN="$STAGE_TMP/mech_studio_server" "$REPO_ROOT/scripts/migrate-opt-studio" --selftest
MECH_STUDIO_BIN="$STAGE_TMP/mech_studio_server" "$REPO_ROOT/scripts/stamp-motion-bench" --selftest
MECH_STUDIO_BIN="$STAGE_TMP/mech_studio_server" "$REPO_ROOT/scripts/mech-studio-passwd" --selftest

echo "==> [4/5] Compiling sanitized cartridge blueprints (studio-base.sqlite & motion-bench.sqlite)..."
STARTER_SQLITE="$STAGE_TMP/studio-base.sqlite"
sqlite3 "$STARTER_SQLITE" < "$REPO_ROOT/cartridges/studio_base.sql"
BP_TAG="$(sqlite3 "$STARTER_SQLITE" "SELECT val FROM sys_kv WHERE key='cartridge_blueprint';")"
if [ "$BP_TAG" != "studio-base-v1.4.0" ]; then
    echo "[FAIL] Unexpected cartridge_blueprint marker in studio-base.sqlite: $BP_TAG" >&2
    exit 1
fi

MOTION_SQLITE="$STAGE_TMP/motion-bench.sqlite"
sqlite3 "$MOTION_SQLITE" < "$REPO_ROOT/cartridges/motion_bench.sql"
MB_TAG="$(sqlite3 "$MOTION_SQLITE" "SELECT val FROM sys_kv WHERE key='cartridge_blueprint';")"
if [ "$MB_TAG" != "motion-bench-v1.4.0" ]; then
    echo "[FAIL] Unexpected cartridge_blueprint marker in motion-bench.sqlite: $MB_TAG" >&2
    exit 1
fi

echo "==> [5/5] Staging FHS v1.2 rootfs & running Debian smoke checks..."
PKGROOT="$STAGE_TMP/pkgroot"
mkdir -p \
    "$PKGROOT/DEBIAN" \
    "$PKGROOT/usr/lib/mech/mech-studio/scripts" \
    "$PKGROOT/usr/lib/mech/mech-studio/hal_build" \
    "$PKGROOT/usr/lib/mech/mech-studio/examples" \
    "$PKGROOT/usr/bin" \
    "$PKGROOT/etc/mech/packages.d" \
    "$PKGROOT/etc/udev/rules.d" \
    "$PKGROOT/usr/share/mech/cartridges" \
    "$PKGROOT/lib/systemd/system"

sed \
    -e "s/@VERSION@/${PKG_VERSION}/g" \
    -e "s/@ARCH@/${ARCH}/g" \
    "$REPO_ROOT/packaging/DEBIAN/control.in" > "$PKGROOT/DEBIAN/control"

install -m 0644 "$REPO_ROOT/packaging/DEBIAN/conffiles" "$PKGROOT/DEBIAN/conffiles"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/postinst"  "$PKGROOT/DEBIAN/postinst"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/prerm"     "$PKGROOT/DEBIAN/prerm"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/postrm"    "$PKGROOT/DEBIAN/postrm"

strip --strip-debug "$STAGE_TMP/mech_studio_server"
strip --strip-debug "$STAGE_TMP/mech-torture"
strip --strip-debug "$STAGE_TMP/mech-studio-agent"
nm -D "$STAGE_TMP/mech_studio_server" > "$STAGE_TMP/dynsym.txt"
grep -q "mech_gvl_get_float" "$STAGE_TMP/dynsym.txt"
grep -q "mech_gvl_find_slot" "$STAGE_TMP/dynsym.txt"
grep -q "mech_axis_tx_begin" "$STAGE_TMP/dynsym.txt"

verify_atom_isa() {
    local bin_path="$1"
    local label
    label="$(basename "$bin_path")"
    local dis_file="$STAGE_TMP/disasm_${label}.txt"
    local isa_regex='%ymm|%zmm|\b(vmov[a-z0-9]*|vpxor[a-z0-9]*|vxorps|vxorpd|vpadd[a-z0-9]*|vpsub[a-z0-9]*|vpcmpeq[a-z0-9]*|vzeroupper|vzeroall|vfmadd[a-z0-9]*|vfmsub[a-z0-9]*|vfnmadd[a-z0-9]*|vfnmsub[a-z0-9]*|andn|bextr|blsi|blsmsk|blsr|shlx|shrx|sarx|mulx|rorx|bzhi|pdep|pext|lzcnt)\b'
    objdump -d "$bin_path" > "$dis_file"
    local hits
    hits="$(grep -Ec "$isa_regex" "$dis_file" || true)"
    if [ "$hits" -ne 0 ]; then
        echo "[FAIL] Non-portable AVX/AVX2/BMI1/BMI2/FMA/LZCNT instructions ($hits hits) leaked into $label!" >&2
        grep -E "$isa_regex" "$dis_file" | head -n 15 >&2
        exit 1
    fi
    echo "[PASS] Atom-ISA gate verified: 0 AVX/AVX2/BMI1/BMI2/FMA/LZCNT instructions in $label."
}

verify_atom_isa "$STAGE_TMP/mech_studio_server"
verify_atom_isa "$STAGE_TMP/mech-torture"
verify_atom_isa "$STAGE_TMP/mech-studio-agent"
install -m 0755 "$STAGE_TMP/mech_studio_server"         "$PKGROOT/usr/lib/mech/mech-studio/mech_studio_server"
install -m 0755 "$STAGE_TMP/mech-torture"               "$PKGROOT/usr/lib/mech/mech-studio/mech-torture"
install -m 0755 "$STAGE_TMP/mech-studio-agent"          "$PKGROOT/usr/lib/mech/mech-studio/mech-studio-agent"
if [ -f "$REPO_ROOT/mech_hmi" ]; then
    strip --strip-unneeded "$REPO_ROOT/mech_hmi"
    verify_atom_isa "$REPO_ROOT/mech_hmi"
    install -m 0755 "$REPO_ROOT/mech_hmi"               "$PKGROOT/usr/lib/mech/mech-studio/mech_hmi"
fi

install -m 0755 "$REPO_ROOT/scripts/migrate-opt-studio"          "$PKGROOT/usr/lib/mech/mech-studio/migrate-opt-studio"
install -m 0755 "$REPO_ROOT/scripts/stamp-motion-bench"          "$PKGROOT/usr/lib/mech/mech-studio/stamp-motion-bench"
install -m 0755 "$REPO_ROOT/scripts/mech-studio-passwd"          "$PKGROOT/usr/lib/mech/mech-studio/mech-studio-passwd"
install -m 0755 "$REPO_ROOT/scripts/mech-studio-pair"            "$PKGROOT/usr/lib/mech/mech-studio/mech-studio-pair"
install -m 0755 "$REPO_ROOT/scripts/setup_fieldbus_nic.sh"       "$PKGROOT/usr/lib/mech/mech-studio/scripts/setup_fieldbus_nic.sh"
install -m 0755 "$REPO_ROOT/scripts/install_fieldbus_sudoers.sh" "$PKGROOT/usr/lib/mech/mech-studio/scripts/install_fieldbus_sudoers.sh"
install -m 0644 "$REPO_ROOT/CHARTER.txt"                         "$PKGROOT/usr/lib/mech/mech-studio/CHARTER.txt"
install -m 0644 "$REPO_ROOT/LICENSE"                             "$PKGROOT/usr/lib/mech/mech-studio/LICENSE"
install -m 0644 "$REPO_ROOT/NOTICE"                              "$PKGROOT/usr/lib/mech/mech-studio/NOTICE"
mkdir -p "$PKGROOT/usr/lib/mech/mech-studio/hal_build/mech/abi"
install -m 0644 "$REPO_ROOT/hal_build/"*.d                       "$PKGROOT/usr/lib/mech/mech-studio/hal_build/"
install -m 0644 "$ABI_SRC_ROOT/mech/abi/io_shm.d"                "$PKGROOT/usr/lib/mech/mech-studio/hal_build/mech/abi/io_shm.d"
install -m 0644 "$REPO_ROOT/examples/thermostat_demo.mech_cartridge.json" \
    "$PKGROOT/usr/lib/mech/mech-studio/examples/thermostat_demo.mech_cartridge.json"

cp -a "$REPO_ROOT/ui" "$PKGROOT/usr/lib/mech/mech-studio/ui"
find "$PKGROOT/usr/lib/mech/mech-studio/ui" -type d -exec chmod 0755 {} +
find "$PKGROOT/usr/lib/mech/mech-studio/ui" -type f -exec chmod 0644 {} +

ln -s ../lib/mech/mech-studio/mech_studio_server        "$PKGROOT/usr/bin/mech-studio-server"
ln -s ../lib/mech/mech-studio/mech_studio_server        "$PKGROOT/usr/bin/mech_studio_server"
ln -s ../lib/mech/mech-studio/mech-studio-agent         "$PKGROOT/usr/bin/mech-studio-agent"
ln -s ../lib/mech/mech-studio/mech-torture              "$PKGROOT/usr/bin/mech-torture"
ln -s ../lib/mech/mech-studio/migrate-opt-studio        "$PKGROOT/usr/bin/migrate-opt-studio"
ln -s ../lib/mech/mech-studio/stamp-motion-bench        "$PKGROOT/usr/bin/stamp-motion-bench"
ln -s ../lib/mech/mech-studio/mech-studio-passwd        "$PKGROOT/usr/bin/mech-studio-passwd"
ln -s ../lib/mech/mech-studio/mech-studio-pair          "$PKGROOT/usr/bin/mech-studio-pair"

install -m 0644 "$REPO_ROOT/packaging/studio.conf"      "$PKGROOT/etc/mech/studio.conf"
install -m 0644 "$REPO_ROOT/packaging/mech-studio.json" "$PKGROOT/etc/mech/packages.d/mech-studio.json"
install -m 0644 "$REPO_ROOT/packaging/99-mech-hardware.rules" "$PKGROOT/etc/udev/rules.d/99-mech-hardware.rules"
install -m 0644 "$STARTER_SQLITE"                       "$PKGROOT/usr/share/mech/cartridges/studio-base.sqlite"
install -m 0644 "$MOTION_SQLITE"                        "$PKGROOT/usr/share/mech/cartridges/motion-bench.sqlite"
install -m 0644 "$REPO_ROOT/packaging/mech-studio.service" "$PKGROOT/lib/systemd/system/mech-studio.service"

OUT_TMP_DEB="$STAGE_TMP/$DEB_FILE"
dpkg-deb --build --root-owner-group "$PKGROOT" "$OUT_TMP_DEB" >/dev/null

dpkg-deb --contents "$OUT_TMP_DEB" > "$STAGE_TMP/contents.txt"
dpkg-deb --info "$OUT_TMP_DEB" > "$STAGE_TMP/info.txt"
awk '{print $6}' "$STAGE_TMP/contents.txt" > "$STAGE_TMP/paths.txt"

grep -q "Architecture: amd64" "$STAGE_TMP/info.txt"

for req in \
    "./usr/lib/mech/mech-studio/mech_studio_server" \
    "./usr/lib/mech/mech-studio/mech-studio-agent" \
    "./usr/lib/mech/mech-studio/mech-torture" \
    "./usr/lib/mech/mech-studio/migrate-opt-studio" \
    "./usr/lib/mech/mech-studio/stamp-motion-bench" \
    "./usr/lib/mech/mech-studio/mech-studio-passwd" \
    "./usr/lib/mech/mech-studio/ui/index.html" \
    "./usr/lib/mech/mech-studio/hal_build/hal_common.d" \
    "./usr/lib/mech/mech-studio/scripts/setup_fieldbus_nic.sh" \
    "./usr/bin/mech-studio-server" \
    "./usr/bin/mech-studio-agent" \
    "./usr/bin/mech-torture" \
    "./usr/bin/mech-studio-pair" \
    "./usr/bin/migrate-opt-studio" \
    "./usr/bin/stamp-motion-bench" \
    "./usr/bin/mech-studio-passwd" \
    "./etc/mech/studio.conf" \
    "./etc/mech/packages.d/mech-studio.json" \
    "./etc/udev/rules.d/99-mech-hardware.rules" \
    "./usr/share/mech/cartridges/studio-base.sqlite" \
    "./usr/share/mech/cartridges/motion-bench.sqlite" \
    "./lib/systemd/system/mech-studio.service"; do
    if ! grep -Fxq "$req" "$STAGE_TMP/paths.txt"; then
        echo "[FAIL] Missing required FHS path in .deb: $req" >&2
        exit 1
    fi
done

# Ensure zero .sqlite/.db files exist outside /usr/share/mech/cartridges/
LEAKED="$(grep -E '\.(sqlite|db)$' "$STAGE_TMP/paths.txt" | grep -v '^\./usr/share/mech/cartridges/' || true)"
if [ -n "$LEAKED" ]; then
    echo "[FAIL] Forbidden runtime database leaked into .deb: $LEAKED" >&2
    exit 1
fi
if grep -Eq '__pycache__|\.pyc|\.py$|(^|/)\.env$|local_api_token|agent_api_token|initial_admin_credentials' "$STAGE_TMP/paths.txt"; then
    echo "[FAIL] Forbidden Python, secret, or cache file leaked into .deb!" >&2
    exit 1
fi
if grep -Eqi '^Depends:.*python' "$STAGE_TMP/info.txt"; then
    echo "[FAIL] Forbidden Python dependency leaked into DEBIAN/control!" >&2
    exit 1
fi

while IFS= read -r cf; do
    [ -z "$cf" ] && continue
    case "$cf" in
        /etc/mech/*|/etc/udev/rules.d/*) ;;
        *) echo "[FAIL] Conffile $cf does not start with /etc/mech/ or /etc/udev/rules.d/" >&2; exit 1 ;;
    esac
    if [ ! -f "$PKGROOT$cf" ]; then
        echo "[FAIL] Conffile $cf missing from staged rootfs" >&2
        exit 1
    fi
done < "$PKGROOT/DEBIAN/conffiles"

UNIT_FILE="$PKGROOT/lib/systemd/system/mech-studio.service"
grep -q "^Restart=on-failure" "$UNIT_FILE"
grep -q "^After=network-online.target" "$UNIT_FILE"
grep -q "^Wants=network-online.target" "$UNIT_FILE"
grep -q "^ReadWritePaths=/var/lib/mech/mech-studio" "$UNIT_FILE"
grep -q "^ProtectSystem=strict" "$UNIT_FILE"

"$PKGROOT/usr/lib/mech/mech-studio/mech_studio_server" --version

mkdir -p "$DIST_DIR"
cp -f "$OUT_TMP_DEB" "$DIST_DIR/$DEB_FILE"
echo "[PASS] Built and verified $DIST_DIR/$DEB_FILE ($(stat -c '%s' "$DIST_DIR/$DEB_FILE") bytes)"
