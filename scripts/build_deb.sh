#!/usr/bin/env bash
# Deterministic v1.2 Debian amd64 Package Builder & Gate Runner for Mech-Studio
# Conforms strictly to PACKAGING_LAW_v1.2.md
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ABI_ROOT="${MECH_ABI_DIR:-$REPO_ROOT/../Mech-ABI}"

PKG_NAME="mech-studio"
PKG_VERSION="${PKG_VERSION:-1.7.2}"
ARCH="amd64"
DEB_FILE="${PKG_NAME}_${PKG_VERSION}_${ARCH}.deb"
DIST_DIR="$REPO_ROOT/dist"

if [ ! -d "$ABI_ROOT/source/mech/abi" ]; then
    echo "[FAIL] Mech-ABI not found at $ABI_ROOT" >&2
    exit 1
fi

STAGE_TMP="$(mktemp -d /tmp/mech-studio-deb.XXXXXX)"
cleanup() {
    rm -rf "$STAGE_TMP"
    rm -f "$REPO_ROOT/mech_studio_server" "$REPO_ROOT/mech_hmi" "$REPO_ROOT/dlang/source/build_info.d"
}
trap cleanup EXIT

echo "==> [1/5] Running Mech-ABI v0.5.1 contract verification gate..."
"$ABI_ROOT/scripts/test_abi.sh"

echo "==> [2/5] Compiling Mech-Studio (enforcing Mech-ABI static asserts) & running 31-suite --selftest..."
(
    cd "$REPO_ROOT"
    MECH_ABI_DIR="$ABI_ROOT" MECH_REQUIRE_ABI=1 OUT_BIN="$STAGE_TMP/mech_studio_server" ./build_mech_dlang.sh
)
"$STAGE_TMP/mech_studio_server" --version

echo "==> [3/5] Running migrate-opt-studio, stamp-motion-bench & mech-studio-passwd --selftest gates..."
python3 "$REPO_ROOT/scripts/migrate-opt-studio" --selftest
python3 "$REPO_ROOT/scripts/stamp-motion-bench" --selftest
python3 "$REPO_ROOT/scripts/mech-studio-passwd" --selftest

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
nm -D "$STAGE_TMP/mech_studio_server" > "$STAGE_TMP/dynsym.txt"
grep -q "mech_gvl_get_float" "$STAGE_TMP/dynsym.txt"
grep -q "mech_gvl_find_slot" "$STAGE_TMP/dynsym.txt"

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
install -m 0755 "$STAGE_TMP/mech_studio_server"         "$PKGROOT/usr/lib/mech/mech-studio/mech_studio_server"
if [ -f "$REPO_ROOT/mech_hmi" ]; then
    strip --strip-unneeded "$REPO_ROOT/mech_hmi"
    verify_atom_isa "$REPO_ROOT/mech_hmi"
    install -m 0755 "$REPO_ROOT/mech_hmi"               "$PKGROOT/usr/lib/mech/mech-studio/mech_hmi"
fi

install -m 0755 "$REPO_ROOT/scripts/migrate-opt-studio"          "$PKGROOT/usr/lib/mech/mech-studio/migrate-opt-studio"
install -m 0755 "$REPO_ROOT/scripts/stamp-motion-bench"          "$PKGROOT/usr/lib/mech/mech-studio/stamp-motion-bench"
install -m 0755 "$REPO_ROOT/scripts/mech-studio-passwd"          "$PKGROOT/usr/lib/mech/mech-studio/mech-studio-passwd"
install -m 0755 "$REPO_ROOT/scripts/setup_fieldbus_nic.sh"       "$PKGROOT/usr/lib/mech/mech-studio/scripts/setup_fieldbus_nic.sh"
install -m 0755 "$REPO_ROOT/scripts/install_fieldbus_sudoers.sh" "$PKGROOT/usr/lib/mech/mech-studio/scripts/install_fieldbus_sudoers.sh"
install -m 0644 "$REPO_ROOT/CHARTER.txt"                         "$PKGROOT/usr/lib/mech/mech-studio/CHARTER.txt"
install -m 0644 "$REPO_ROOT/LICENSE"                             "$PKGROOT/usr/lib/mech/mech-studio/LICENSE"
install -m 0644 "$REPO_ROOT/NOTICE"                              "$PKGROOT/usr/lib/mech/mech-studio/NOTICE"
mkdir -p "$PKGROOT/usr/lib/mech/mech-studio/hal_build/mech/abi"
install -m 0644 "$REPO_ROOT/hal_build/"*.d                       "$PKGROOT/usr/lib/mech/mech-studio/hal_build/"
install -m 0644 "$ABI_ROOT/source/mech/abi/io_shm.d"             "$PKGROOT/usr/lib/mech/mech-studio/hal_build/mech/abi/io_shm.d"
install -m 0644 "$REPO_ROOT/examples/thermostat_demo.mech_cartridge.json" \
    "$PKGROOT/usr/lib/mech/mech-studio/examples/thermostat_demo.mech_cartridge.json"

cp -a "$REPO_ROOT/ui" "$PKGROOT/usr/lib/mech/mech-studio/ui"
find "$PKGROOT/usr/lib/mech/mech-studio/ui" -type d -exec chmod 0755 {} +
find "$PKGROOT/usr/lib/mech/mech-studio/ui" -type f -exec chmod 0644 {} +

ln -s ../lib/mech/mech-studio/mech_studio_server        "$PKGROOT/usr/bin/mech-studio-server"
ln -s ../lib/mech/mech-studio/mech_studio_server        "$PKGROOT/usr/bin/mech_studio_server"
ln -s ../lib/mech/mech-studio/migrate-opt-studio        "$PKGROOT/usr/bin/migrate-opt-studio"
ln -s ../lib/mech/mech-studio/stamp-motion-bench        "$PKGROOT/usr/bin/stamp-motion-bench"
ln -s ../lib/mech/mech-studio/mech-studio-passwd        "$PKGROOT/usr/bin/mech-studio-passwd"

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
    "./usr/lib/mech/mech-studio/migrate-opt-studio" \
    "./usr/lib/mech/mech-studio/stamp-motion-bench" \
    "./usr/lib/mech/mech-studio/mech-studio-passwd" \
    "./usr/lib/mech/mech-studio/ui/index.html" \
    "./usr/lib/mech/mech-studio/hal_build/hal_common.d" \
    "./usr/lib/mech/mech-studio/scripts/setup_fieldbus_nic.sh" \
    "./usr/bin/mech-studio-server" \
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
if grep -Eq '__pycache__|\.pyc|(^|/)\.env$|local_api_token|initial_admin_credentials' "$STAGE_TMP/paths.txt"; then
    echo "[FAIL] Forbidden secret or cache file leaked into .deb!" >&2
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
