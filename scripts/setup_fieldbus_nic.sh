#!/bin/sh
# =============================================================================
# Mech-Studio Deterministic Port-Role NIC Provisioner (Pure POSIX /bin/sh)
# =============================================================================
# Usage:
#   sudo ./scripts/setup_fieldbus_nic.sh <iface> [cidr] [DEDICATED_LOCAL_IO|MACHINE_LAN]
#   sudo ./scripts/setup_fieldbus_nic.sh <iface> --unassign
#
# Examples:
#   sudo ./scripts/setup_fieldbus_nic.sh enp8s0 192.168.77.1/24 DEDICATED_LOCAL_IO
#   sudo ./scripts/setup_fieldbus_nic.sh enp9s0 192.168.50.1/24 MACHINE_LAN
#   sudo ./scripts/setup_fieldbus_nic.sh enp8s0 --unassign
#
# Configures a physical wired Ethernet port for deterministic Mech-Studio
# Ethernet Port Roles:
#   - DEDICATED_LOCAL_IO: Isolated local PLC/IO backplane (192.168.77.1/24 or
#     192.168.78.1/24, carrier-ignore / always-up, never-default)
#   - MACHINE_LAN: Isolated local machine/HMI subnet (default 192.168.50.1/24,
#     never-default)
#   - --unassign / UNASSIGNED: Removes Mech-Studio port-role OS profile and
#     releases local static Fieldbus/Machine-LAN addresses on <iface>
#   - Strictly refuses to touch WAN_UPLINK (active default-route interface/subnet),
#     mech0 (10.77.0.x), wireless, or virtual interfaces.
# =============================================================================
set -eu

usage() {
    echo "Usage:" >&2
    echo "  $0 <iface> [cidr] [DEDICATED_LOCAL_IO|MACHINE_LAN]" >&2
    echo "  $0 <iface> --unassign" >&2
    exit 1
}

if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
    usage
fi

IFACE="$1"
ARG2="${2:-}"
ARG3="${3:-}"

UNASSIGN=0
ROLE="DEDICATED_LOCAL_IO"
CIDR=""

if [ "$ARG2" = "--unassign" ] || [ "$ARG2" = "UNASSIGNED" ] || [ "$ARG3" = "UNASSIGNED" ]; then
    UNASSIGN=1
    ROLE="UNASSIGNED"
else
    if [ "$ARG3" = "MACHINE_LAN" ] || [ "$ARG2" = "MACHINE_LAN" ]; then
        ROLE="MACHINE_LAN"
    elif [ "$ARG3" = "DEDICATED_LOCAL_IO" ] || [ "$ARG2" = "DEDICATED_LOCAL_IO" ]; then
        ROLE="DEDICATED_LOCAL_IO"
    fi
    if [ "$ARG2" = "MACHINE_LAN" ] || [ "$ARG2" = "DEDICATED_LOCAL_IO" ] || [ -z "$ARG2" ]; then
        if [ "$ROLE" = "MACHINE_LAN" ]; then
            CIDR="192.168.50.1/24"
        else
            CIDR="192.168.77.1/24"
        fi
    else
        CIDR="$ARG2"
    fi
fi

if [ -z "$IFACE" ] || [ "${#IFACE}" -gt 15 ]; then
    echo "[ERROR] Invalid interface name: '$IFACE'" >&2
    exit 1
fi

case "$IFACE" in
    *[!a-zA-Z0-9_.-]*)
        echo "[ERROR] Invalid characters in interface name: '$IFACE'" >&2
        exit 1
        ;;
    lo|mech*|wg*|tailscale*|docker*|br*|veth*|tun*|tap*|virbr*|wlan*|wlp*|wwan*|wwp*)
        echo "[ERROR] Refusing to configure virtual, wireless, or mesh interface '$IFACE'." >&2
        exit 1
        ;;
esac

if [ ! -d "/sys/class/net/$IFACE" ]; then
    echo "[ERROR] Network interface '$IFACE' does not exist on this host." >&2
    exit 1
fi

if [ -d "/sys/class/net/$IFACE/wireless" ] || [ -d "/sys/class/net/$IFACE/phy80211" ]; then
    echo "[ERROR] Refusing to configure wireless interface '$IFACE'." >&2
    exit 1
fi

if [ -f "/sys/class/net/$IFACE/type" ]; then
    IF_TYPE="$(tr -d ' \t\r\n' < "/sys/class/net/$IFACE/type" 2>/dev/null || echo "")"
    if [ -n "$IF_TYPE" ] && [ "$IF_TYPE" != "1" ]; then
        echo "[ERROR] Refusing to configure non-Ethernet interface '$IFACE' (type=$IF_TYPE)." >&2
        exit 1
    fi
fi

ipv4_to_int() {
    _oifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086
    set -- $1
    IFS="$_oifs"
    [ "$#" -eq 4 ] || return 1
    for _oct in "$1" "$2" "$3" "$4"; do
        case "$_oct" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_oct" -ge 0 ] && [ "$_oct" -le 255 ] || return 1
    done
    printf '%s' "$(( ($1 * 16777216) + ($2 * 65536) + ($3 * 256) + $4 ))"
}

prefix_to_mask() {
    _p="$1"
    if [ "$_p" -le 0 ]; then
        printf '0'
    elif [ "$_p" -ge 32 ]; then
        printf '4294967295'
    else
        printf '%s' "$(( 4294967295 - ((1 << (32 - _p)) - 1) ))"
    fi
}

cidr_overlaps() {
    _ip1="${1%/*}"; _pf1="${1#*/}"; [ "$_pf1" = "$1" ] && _pf1=32
    _ip2="${2%/*}"; _pf2="${2#*/}"; [ "$_pf2" = "$2" ] && _pf2=32
    case "$_pf1" in ''|*[!0-9]*) return 1 ;; esac
    case "$_pf2" in ''|*[!0-9]*) return 1 ;; esac
    _n1="$(ipv4_to_int "$_ip1")" || return 1
    _n2="$(ipv4_to_int "$_ip2")" || return 1
    _mp="$_pf1"
    [ "$_pf2" -lt "$_mp" ] && _mp="$_pf2"
    _m="$(prefix_to_mask "$_mp")"
    [ "$(( _n1 & _m ))" -eq "$(( _n2 & _m ))" ]
}

# Anti-lockout guard 1: Never touch the active default-route interface (/proc/net/route + ip route)
ALL_DEF_IFS=""
if [ -r /proc/net/route ]; then
    PROC_DEF_IFS="$(awk 'NR>1 && $2=="00000000" {print $1}' /proc/net/route 2>/dev/null | sort -u || true)"
    for pif in $PROC_DEF_IFS; do
        if [ "$pif" = "$IFACE" ]; then
            echo "[ERROR] Anti-lockout guard: '$IFACE' carries the system default route (WAN_UPLINK). Aborting." >&2
            exit 1
        fi
        ALL_DEF_IFS="$ALL_DEF_IFS $pif"
    done
fi

DEFAULT_IFACES="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u || true)"
for dif in $DEFAULT_IFACES; do
    if [ "$dif" = "$IFACE" ]; then
        echo "[ERROR] Anti-lockout guard: '$IFACE' carries the system default route (WAN_UPLINK). Aborting." >&2
        exit 1
    fi
    ALL_DEF_IFS="$ALL_DEF_IFS $dif"
done

WAN_SUBNETS=""
for wif in $ALL_DEF_IFS; do
    for wcidr in $(ip -4 -o addr show dev "$wif" 2>/dev/null | awk '{print $4}' || true); do
        WAN_SUBNETS="$WAN_SUBNETS $wcidr"
    done
done

is_protected_cidr() {
    _cand="$1"
    if cidr_overlaps "$_cand" "127.0.0.0/8" || cidr_overlaps "$_cand" "10.77.0.0/24"; then
        return 0
    fi
    for _ws in $WAN_SUBNETS; do
        if cidr_overlaps "$_cand" "$_ws"; then
            return 0
        fi
    done
    return 1
}

# Anti-lockout guard 2: Never touch an interface carrying an active WAN/LAN subnet or mesh (10.77.0.0/24)
EXISTING_V4="$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' || true)"
for cur in $EXISTING_V4; do
    if is_protected_cidr "$cur"; then
        echo "[ERROR] Anti-lockout guard: '$IFACE' holds management/mesh address '$cur'. Aborting." >&2
        exit 1
    fi
done

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] Root privileges required to write persistent OS network profiles (run with sudo)." >&2
    exit 1
fi

CONN_NAME="mech-fieldbus-${IFACE}"

if [ "$UNASSIGN" -eq 1 ]; then
    if command -v nmcli >/dev/null 2>&1; then
        nmcli connection down "$CONN_NAME" >/dev/null 2>&1 || true
        nmcli connection delete "$CONN_NAME" >/dev/null 2>&1 || true
    fi
    rm -f "/etc/NetworkManager/conf.d/20-mech-fieldbus-${IFACE}.conf"
    if command -v nmcli >/dev/null 2>&1; then
        nmcli general reload conf >/dev/null 2>&1 || true
    fi

    rm -f "/etc/systemd/network/20-mech-fieldbus-${IFACE}.network"
    if command -v networkctl >/dev/null 2>&1; then
        networkctl reload >/dev/null 2>&1 || true
    fi

    rm -f "/etc/network/interfaces.d/20-mech-fieldbus-${IFACE}"

    if [ -f /etc/network/interfaces ] && grep -q "Managed by Mech-Studio setup_fieldbus_nic.sh (${IFACE})" /etc/network/interfaces 2>/dev/null; then
        IF_MAIN="/etc/network/interfaces"
        TMP_IF="$(mktemp)"
        awk -v target="$IFACE" '
            BEGIN { skip = 0 }
            $0 ~ ("# Managed by Mech-Studio setup_fieldbus_nic\\.sh \\(" target "\\)") { next }
            $1 == "auto" && $2 == target { next }
            $1 == "allow-hotplug" && $2 == target { next }
            $1 == "iface" && $2 == target { skip = 1; next }
            skip == 1 && /^[[:space:]]*(auto|allow-hotplug|iface|mapping|source|source-directory)[[:space:]]+/ { skip = 0 }
            skip == 0 { print }
        ' "$IF_MAIN" > "$TMP_IF"
        chmod 0644 "$TMP_IF"
        mv "$TMP_IF" "$IF_MAIN"
    fi

    for old_cidr in $(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}'); do
        case "$old_cidr" in
            192.168.77.*|192.168.78.*|192.168.50.*|169.254.*)
                ip -4 addr del "$old_cidr" dev "$IFACE" 2>/dev/null || true
                ;;
        esac
    done

    # Keep physical PHY link administratively UP (with zero IPv4 addresses) and disable strict rp_filter
    # on this isolated port so 255.255.255.255:12077 MECH_HELLO beacons can be detected on unassigned ports.
    ip link set dev "$IFACE" up 2>/dev/null || true
    if [ -w "/proc/sys/net/ipv4/conf/${IFACE}/rp_filter" ]; then
        echo 0 > "/proc/sys/net/ipv4/conf/${IFACE}/rp_filter" 2>/dev/null || true
    fi

    echo "[OK] Unassigned port role on '${IFACE}'."
    exit 0
fi

case "$CIDR" in
    *.*.*.*/*) ;;
    *)
        echo "[ERROR] Invalid IPv4 CIDR '$CIDR' (expected e.g. 192.168.77.1/24)." >&2
        exit 1
        ;;
esac

if is_protected_cidr "$CIDR"; then
    echo "[ERROR] Anti-lockout guard: Target CIDR '$CIDR' overlaps active WAN_UPLINK / mech0 / loopback subnet." >&2
    exit 1
fi

IP_ADDR="${CIDR%/*}"
PREFIX="${CIDR#*/}"

case "$PREFIX" in
    ''|*[!0-9]*)
        echo "[ERROR] Invalid prefix length '$PREFIX' in '$CIDR'." >&2
        exit 1
        ;;
esac

if [ "$PREFIX" -lt 8 ] || [ "$PREFIX" -gt 30 ]; then
    echo "[ERROR] Unsupported prefix length /$PREFIX (expected /8../30)." >&2
    exit 1
fi

OLD_IFS="$IFS"
IFS='.'
# shellcheck disable=SC2086
set -- $IP_ADDR
IFS="$OLD_IFS"
if [ "$#" -ne 4 ]; then
    echo "[ERROR] Invalid IPv4 address '$IP_ADDR' in '$CIDR'." >&2
    exit 1
fi
O1="$1"
O2="$2"
O3="$3"
O4="$4"
for oct in "$O1" "$O2" "$O3" "$O4"; do
    case "$oct" in
        ''|*[!0-9]*)
            echo "[ERROR] Invalid IPv4 octet '$oct' in '$IP_ADDR'." >&2
            exit 1
            ;;
    esac
    if [ "$oct" -lt 0 ] || [ "$oct" -gt 255 ]; then
        echo "[ERROR] IPv4 octet out of range '$oct' in '$IP_ADDR'." >&2
        exit 1
    fi
done

# Convert IPv4 + prefix length into dotted-quad netmask and broadcast using POSIX arithmetic
IP_INT=$(( (O1 << 24) | (O2 << 16) | (O3 << 8) | O4 ))
SHIFT_BITS=$(( 32 - PREFIX ))
HOST_MASK=$(( (1 << SHIFT_BITS) - 1 ))
MASK_INT=$(( 4294967295 - HOST_MASK ))
NET_INT=$(( IP_INT & MASK_INT ))
BCAST_INT=$(( NET_INT | HOST_MASK ))

NETMASK="$(( (MASK_INT >> 24) & 255 )).$(( (MASK_INT >> 16) & 255 )).$(( (MASK_INT >> 8) & 255 )).$(( MASK_INT & 255 ))"
BCAST="$(( (BCAST_INT >> 24) & 255 )).$(( (BCAST_INT >> 16) & 255 )).$(( (BCAST_INT >> 8) & 255 )).$(( BCAST_INT & 255 ))"

BACKEND_USED=""

# 1. NetworkManager (nmcli)
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null && command -v nmcli >/dev/null 2>&1; then
    BACKEND_USED="NetworkManager"

    mkdir -p /etc/NetworkManager/conf.d
    cat > "/etc/NetworkManager/conf.d/20-mech-fieldbus-${IFACE}.conf" <<EOF
[device-mech-fieldbus-${IFACE}]
match-device=interface-name:${IFACE}
ignore-carrier=1
managed=1
EOF

    nmcli general reload conf >/dev/null 2>&1 || true
    nmcli device set "$IFACE" managed yes >/dev/null 2>&1 || true

    if nmcli -t -f NAME connection show | grep -Fxq "$CONN_NAME"; then
        nmcli connection modify "$CONN_NAME" \
            connection.interface-name "$IFACE" \
            connection.autoconnect yes \
            ipv4.method manual \
            ipv4.addresses "$CIDR" \
            ipv4.gateway "" \
            ipv4.never-default yes \
            ipv6.method link-local
    else
        nmcli connection add \
            type ethernet \
            con-name "$CONN_NAME" \
            ifname "$IFACE" \
            autoconnect yes \
            ipv4.method manual \
            ipv4.addresses "$CIDR" \
            ipv4.never-default yes \
            ipv6.method link-local
    fi
    nmcli connection up "$CONN_NAME" >/dev/null 2>&1 || true

# 2. systemd-networkd
elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-networkd 2>/dev/null; then
    BACKEND_USED="systemd-networkd"
    mkdir -p /etc/systemd/network
    NET_FILE="/etc/systemd/network/20-mech-fieldbus-${IFACE}.network"
    cat > "$NET_FILE" <<EOF
[Match]
Name=${IFACE}

[Link]
RequiredForOnline=no
ActivationPolicy=always-up

[Network]
Description=Mech-Studio ${ROLE} (${CIDR})
Address=${CIDR}
ConfigureWithoutCarrier=yes
IgnoreCarrierLoss=yes
LinkLocalAddressing=no
IPv6AcceptRA=no
EOF
    chmod 0644 "$NET_FILE"
    networkctl reload >/dev/null 2>&1 || true
    networkctl reconfigure "$IFACE" >/dev/null 2>&1 || true

# 3. Debian / Ubuntu ifupdown (/etc/network/interfaces.d)
elif [ -d /etc/network/interfaces.d ] && grep -Eq '^[[:space:]]*(source|source-directory)[[:space:]]+.*interfaces\.d' /etc/network/interfaces 2>/dev/null; then
    BACKEND_USED="ifupdown (/etc/network/interfaces.d)"
    IFD_FILE="/etc/network/interfaces.d/20-mech-fieldbus-${IFACE}"
    cat > "$IFD_FILE" <<EOF
# Managed by Mech-Studio setup_fieldbus_nic.sh (${IFACE}) — Role: ${ROLE}
auto ${IFACE}
iface ${IFACE} inet static
    address ${IP_ADDR}
    netmask ${NETMASK}
    pre-up ip link set dev ${IFACE} up || true
EOF
    chmod 0644 "$IFD_FILE"

# 4. Alpine OpenRC / classic /etc/network/interfaces
elif [ -f /etc/network/interfaces ]; then
    BACKEND_USED="interfaces (/etc/network/interfaces)"
    IF_MAIN="/etc/network/interfaces"
    TMP_IF="$(mktemp)"
    awk -v target="$IFACE" '
        BEGIN { skip = 0 }
        /^[[:space:]]*# Managed by Mech-Studio setup_fieldbus_nic\.sh/ && index($0, "(" target ")") > 0 { next }
        $1 == "auto" && $2 == target { next }
        $1 == "allow-hotplug" && $2 == target { next }
        $1 == "iface" && $2 == target { skip = 1; next }
        skip == 1 && /^[[:space:]]*(auto|allow-hotplug|iface|mapping|source|source-directory)[[:space:]]+/ { skip = 0 }
        skip == 0 { print }
    ' "$IF_MAIN" > "$TMP_IF"
    cat >> "$TMP_IF" <<EOF

# Managed by Mech-Studio setup_fieldbus_nic.sh (${IFACE}) — Role: ${ROLE}
auto ${IFACE}
iface ${IFACE} inet static
    address ${IP_ADDR}
    netmask ${NETMASK}
EOF
    chmod 0644 "$TMP_IF"
    mv "$TMP_IF" "$IF_MAIN"
else
    BACKEND_USED="systemd-networkd-dropin"
    mkdir -p /etc/systemd/network
    NET_FILE="/etc/systemd/network/20-mech-fieldbus-${IFACE}.network"
    cat > "$NET_FILE" <<EOF
[Match]
Name=${IFACE}

[Link]
RequiredForOnline=no
ActivationPolicy=always-up

[Network]
Description=Mech-Studio ${ROLE} (${CIDR})
Address=${CIDR}
ConfigureWithoutCarrier=yes
IgnoreCarrierLoss=yes
LinkLocalAddressing=no
IPv6AcceptRA=no
EOF
    chmod 0644 "$NET_FILE"
fi

# Live idempotent kernel state synchronization on <IFACE> ONLY (never touches other NICs):
for old_cidr in $(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}'); do
    if [ "$old_cidr" != "$CIDR" ]; then
        ip -4 addr del "$old_cidr" dev "$IFACE" 2>/dev/null || true
    fi
done

ip link set dev "$IFACE" up
ip -4 addr replace "$CIDR" broadcast "$BCAST" dev "$IFACE"
if [ "$ROLE" = "DEDICATED_LOCAL_IO" ] && [ -w "/proc/sys/net/ipv4/conf/${IFACE}/rp_filter" ]; then
    echo 0 > "/proc/sys/net/ipv4/conf/${IFACE}/rp_filter" 2>/dev/null || true
fi

echo "[OK] Configured NIC '${IFACE}' -> role=${ROLE} cidr=${CIDR} (backend: ${BACKEND_USED}, carrier-ignore/always-up, never-default)."
ip -4 -br addr show dev "$IFACE"
