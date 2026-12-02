module hal.hal_mech_mini;

/*
 * Mech-Mini Native Zero-Config Plug-and-Play Remote I/O Engine
 * Exact Dlang mirror of MechMiniCore/src/mech_mini_proto.h (Proto v1)
 *
 * Transports:
 *   1. Ethernet UDP (:12077) — Stateless raw binary frames [Header(16B) | Payload | CRC16-CCITT(2B)]
 *   2. USB CDC / Serial (115200 8N1, ~HUPCL / dtr_reset_on_open = 0) — COBS-encoded frames + 0x00 delimiter
 *
 * Supported Hardware:
 *   - Controllino Maxi (ATmega2560 + W5100 SPI + USB)
 *   - ProductivityOpen P1AM-100 (SAMD21 + W5500 + P1000 Slots 1..15)
 *   - ProductivityOpen P1AM-200 (SAMD51 + W5500 + P1000 Slots 1..15)
 *   - Arduino Opta (STM32H747 + Ethernet + OptaBlue D1608E/D1608S/A0602)
 */

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur, MonoTime;
import core.stdc.string : memcpy, memcmp, memset, strlen;
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR;
import core.sys.posix.unistd : posixClose = close, posixRead = read, posixWrite = write;
import core.sys.posix.fcntl : open, fcntl, O_RDWR, O_NOCTTY, O_NONBLOCK, F_GETFD, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL;
import core.sys.posix.poll : pollfd, poll, POLLIN;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.uio : iovec;
import core.sys.posix.net.if_ : if_nametoindex;
import core.sys.posix.netinet.in_;
import core.sys.posix.arpa.inet : inet_addr, inet_ntoa;
import core.sys.posix.sys.stat : stat_t, stat;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.termios;

import std.algorithm : min, max, sort;
import std.array : appender;
import std.conv : to;
import std.file : exists, isDir, isFile, dirEntries, SpanMode, readLink;
import std.format : format;
import std.json;
import std.math : isNaN;
import std.path : dirName, baseName, buildPath, buildNormalizedPath;
import std.string : strip, toLower, toUpper, startsWith, indexOf, lastIndexOf, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import scheduler : g_cyclic_enabled, g_safe_mode;
import hal.hal_core : g_safe_outputs_on_pause;
import hal.mechlink_proto : mlParseIpv4Be;
import runtime.so_compiler : g_block_mutex;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText, DeviceDef, FamilyDef, g_families, g_devices, g_devices_mutex, ensureDevicesMutex;

// =========================================================================
// 1. SHARED BINARY WIRE CONTRACT v1 (EXACT MIRROR OF mech_mini_proto.h)
// =========================================================================

enum ushort MECH_MINI_MAGIC             = 0x4D4D; // "MM" little-endian
enum ubyte  MECH_MINI_PROTO_VER         = 1;
enum ushort MECH_MINI_UDP_PORT          = 12077;
enum ushort MECH_MINI_DEFAULT_LEASE_MS  = 250;
enum ushort MECH_MINI_MIN_LEASE_MS      = 50;
enum ushort MECH_MINI_MAX_LEASE_MS      = 5000;
enum uint   MECH_MINI_HELLO_INTERVAL_MS = 1000;
enum uint   MECH_MINI_MAX_SLOTS         = 15;
enum uint   MECH_MINI_MAX_CHANNELS      = 64;
enum size_t MECH_MINI_MAX_RAW_FRAME     = 600;
enum size_t MECH_MINI_MAX_COBS_FRAME    = 640;

enum : ubyte {
    MM_OP_MECH_HELLO      = 0x01,
    MM_OP_WHOAMI_REQ      = 0x02,
    MM_OP_WHOAMI_ACK      = 0x03,
    MM_OP_PIN_CONFIG      = 0x04,
    MM_OP_PIN_CONFIG_ACK  = 0x05,
    MM_OP_IO_EXCHANGE     = 0x06,
    MM_OP_IO_EXCHANGE_ACK = 0x07,
    MM_OP_SAFE_OFF        = 0x08,
    MM_OP_SAFE_OFF_ACK    = 0x09,
    MM_OP_ASSIGN_IP       = 0x0A,
}
alias MM_PKT_ASSIGN_IP = MM_OP_ASSIGN_IP;

enum : ubyte {
    MM_BOARD_UNKNOWN          = 0,
    MM_BOARD_CONTROLLINO_MAXI = 1,
    MM_BOARD_P1AM_100         = 2,
    MM_BOARD_P1AM_200         = 3,
    MM_BOARD_ARDUINO_OPTA     = 4,
}

enum : ubyte {
    MM_TRANSPORT_ETHERNET_UDP = 1,
    MM_TRANSPORT_USB_COBS     = 2,
}

enum : ubyte {
    MM_MODE_DISABLED        = 0,
    MM_MODE_DI              = 1,
    MM_MODE_DO              = 2,
    MM_MODE_AI              = 3,
    MM_MODE_AO              = 4,
    MM_MODE_PWM_OUT         = 5,
    MM_MODE_STEPPER_PUL_DIR = 6,
}

enum ubyte MM_CAP_DI              = cast(ubyte)(1U << MM_MODE_DI);
enum ubyte MM_CAP_DO              = cast(ubyte)(1U << MM_MODE_DO);
enum ubyte MM_CAP_AI              = cast(ubyte)(1U << MM_MODE_AI);
enum ubyte MM_CAP_AO              = cast(ubyte)(1U << MM_MODE_AO);
enum ubyte MM_CAP_PWM_OUT         = cast(ubyte)(1U << MM_MODE_PWM_OUT);
enum ubyte MM_CAP_STEPPER_PUL_DIR = cast(ubyte)(1U << MM_MODE_STEPPER_PUL_DIR);

enum ubyte MM_CHFLAG_RELAY        = 0x01;
enum ubyte MM_CHFLAG_ANALOG_0_10V = 0x02;
enum ubyte MM_CHFLAG_PWM          = 0x04;
enum ubyte MM_CHFLAG_STEP_CAP     = 0x08;

enum ubyte MM_STATUS_LEASED           = 0x01;
enum ubyte MM_STATUS_SAFE_OFF_ACTIVE  = 0x02;
enum ubyte MM_STATUS_STEPPER_ENABLED  = 0x04;
enum ubyte MM_STATUS_STEPPER_IN_POS   = 0x08;
enum ubyte MM_STATUS_CONFIGURED       = 0x10;
enum ubyte MM_STATUS_WATCHDOG_TRIPPED = 0x20;

enum ubyte MM_STEP_CMD_ENABLE    = 0x01;
enum ubyte MM_STEP_CMD_ZERO_HOME = 0x02;
enum ubyte MM_STEP_CMD_HALT      = 0x04;

enum : ubyte {
    MM_SLOT_BASE        = 1,
    MM_SLOT_P1000_DI    = 2,
    MM_SLOT_P1000_DO    = 3,
    MM_SLOT_P1000_AI    = 4,
    MM_SLOT_P1000_AO    = 5,
    MM_SLOT_P1000_COMBO = 6,
    MM_SLOT_OPTA_D1608E = 7,
    MM_SLOT_OPTA_D1608S = 8,
    MM_SLOT_OPTA_A0602  = 9,
}

align(1) struct MechMiniHeader {
    align(1):
    ushort magic;
    ubyte  proto_ver;
    ubyte  opcode;
    ushort seq;
    ushort payload_len;
    ulong  uid64;
}

align(1) struct MechMiniHelloFixed {
    align(1):
    ubyte    board_model;
    ubyte    transport;
    ubyte    fw_major;
    ubyte    fw_minor;
    ubyte    status_flags;
    ubyte    slot_count;
    ubyte    channel_count;
    ubyte    stepper_count;
    ushort   comm_lease_ms;
    ushort   config_crc16;
    uint     ipv4_be;
    ubyte[6] mac;
    ushort   reserved;
}

align(1) struct MechMiniSlotDesc {
    align(1):
    ubyte    slot_index;
    ubyte    slot_type;
    ubyte    di_count;
    ubyte    do_count;
    ubyte    ai_count;
    ubyte    ao_count;
    char[10] model_name;
}

align(1) struct MechMiniChanDesc {
    align(1):
    ubyte   chan_index;
    ubyte   slot_index;
    ubyte   sub_index;
    ubyte   cap_mask;
    ubyte   cur_mode;
    ubyte   flags;
    char[6] term_label;
}

align(1) struct MechMiniPinConfigFixed {
    align(1):
    ushort comm_lease_ms;
    ubyte  channel_count;
    ubyte  stepper_enable;
    ubyte  stepper_pul_chan;
    ubyte  stepper_dir_chan;
    ubyte  static_ip_enable;
    ubyte  reserved0;
    uint   static_ipv4_be;
    uint   static_mask_be;
}

align(1) struct MechMiniPinCfgItem {
    align(1):
    ubyte  chan_index;
    ubyte  mode;
    ushort safe_val;
}

align(1) struct MechMiniPinConfigAck {
    align(1):
    ushort config_crc16;
    ushort comm_lease_ms;
    ubyte  applied_channels;
    ubyte  status_flags;
    ushort reserved;
}

align(1) struct MechMiniIoReqFixed {
    align(1):
    ulong  do_mask;
    int    stepper_target;
    uint   stepper_max_hz;
    uint   stepper_accel_sps2;
    ushort comm_lease_ms;
    ubyte  stepper_cmd_flags;
    ubyte  ao_count;
    uint   reserved;
}

align(1) struct MechMiniAoWrite {
    align(1):
    ubyte  chan_index;
    ubyte  mode;
    ushort raw_u16;
}

align(1) struct MechMiniIoAckFixed {
    align(1):
    ulong  di_mask;
    ulong  do_actual_mask;
    int    stepper_actual;
    int    stepper_vel_sps;
    ubyte  status_flags;
    ubyte  ai_count;
    ushort uptime_sec;
}

align(1) struct MechMiniAiRead {
    align(1):
    ubyte  chan_index;
    ubyte  flags;
    ushort raw_u16;
}

align(1) struct MechMiniSafeOffAck {
    align(1):
    ulong do_safe_mask;
}

align(1) struct MechMiniAssignIp {
    align(1):
    uint   assigned_ipv4_be;
    uint   subnet_mask_be;
    uint   master_ipv4_be;
    ubyte  slot_id;
    ubyte  flags;
    ushort comm_lease_ms;
}

static assert(MechMiniHeader.sizeof         == 16);
static assert(MechMiniHelloFixed.sizeof     == 24);
static assert(MechMiniSlotDesc.sizeof       == 16);
static assert(MechMiniChanDesc.sizeof       == 12);
static assert(MechMiniPinConfigFixed.sizeof == 16);
static assert(MechMiniPinCfgItem.sizeof     == 4);
static assert(MechMiniPinConfigAck.sizeof   == 8);
static assert(MechMiniIoReqFixed.sizeof     == 28);
static assert(MechMiniAoWrite.sizeof        == 4);
static assert(MechMiniIoAckFixed.sizeof     == 28);
static assert(MechMiniAiRead.sizeof         == 4);
static assert(MechMiniSafeOffAck.sizeof     == 8);
static assert(MechMiniAssignIp.sizeof       == 16);

// =========================================================================
// 2. WIRE FRAMING, CRC-16-CCITT & COBS HELPERS (@nogc nothrow)
// =========================================================================

ushort mmCrc16Ccitt(const(ubyte)[] data) pure nothrow @nogc {
    ushort crc = 0xFFFF;
    foreach (b; data) {
        crc ^= cast(ushort)(cast(ushort)b << 8);
        for (int i = 0; i < 8; i++) {
            if ((crc & 0x8000) != 0) {
                crc = cast(ushort)((crc << 1) ^ 0x1021);
            } else {
                crc = cast(ushort)(crc << 1);
            }
        }
    }
    return crc;
}

size_t mmBuildFrame(
    ubyte[] outBuf,
    ubyte opcode,
    ushort seq,
    ulong uid64,
    const(void)* payload,
    ushort payloadLen
) nothrow @nogc {
    size_t total = MechMiniHeader.sizeof + cast(size_t)payloadLen + 2;
    if (outBuf.length < total) return 0;

    MechMiniHeader hdr;
    hdr.magic       = MECH_MINI_MAGIC;
    hdr.proto_ver   = MECH_MINI_PROTO_VER;
    hdr.opcode      = opcode;
    hdr.seq         = seq;
    hdr.payload_len = payloadLen;
    hdr.uid64       = uid64;

    memcpy(outBuf.ptr, &hdr, MechMiniHeader.sizeof);
    if (payloadLen > 0 && payload !is null) {
        memcpy(outBuf.ptr + MechMiniHeader.sizeof, payload, payloadLen);
    }
    ushort crc = mmCrc16Ccitt(outBuf[0 .. MechMiniHeader.sizeof + payloadLen]);
    outBuf[MechMiniHeader.sizeof + payloadLen]     = cast(ubyte)(crc & 0xFF);
    outBuf[MechMiniHeader.sizeof + payloadLen + 1] = cast(ubyte)((crc >> 8) & 0xFF);
    return total;
}

bool mmValidateFrame(
    const(ubyte)[] buf,
    out MechMiniHeader outHdr,
    out const(ubyte)[] outPayload
) nothrow @nogc {
    outHdr = MechMiniHeader.init;
    outPayload = null;
    if (buf.length < MechMiniHeader.sizeof + 2) return false;

    MechMiniHeader hdr;
    memcpy(&hdr, buf.ptr, MechMiniHeader.sizeof);
    if (hdr.magic != MECH_MINI_MAGIC || hdr.proto_ver != MECH_MINI_PROTO_VER) return false;

    size_t expected = MechMiniHeader.sizeof + cast(size_t)hdr.payload_len + 2;
    if (buf.length != expected) return false;

    ushort rxCrc = cast(ushort)(cast(ushort)buf[$ - 2] | (cast(ushort)buf[$ - 1] << 8));
    ushort calc  = mmCrc16Ccitt(buf[0 .. $ - 2]);
    if (rxCrc != calc) return false;

    outHdr = hdr;
    if (hdr.payload_len > 0) {
        outPayload = buf[MechMiniHeader.sizeof .. MechMiniHeader.sizeof + hdr.payload_len];
    }
    return true;
}

size_t mmCobsEncodeWithDelim(const(ubyte)[] input, ubyte[] output) pure nothrow @nogc {
    if (output.length < input.length + (input.length / 254) + 3) return 0;
    size_t readIdx  = 0;
    size_t writeIdx = 1;
    size_t codeIdx  = 0;
    ubyte  code     = 1;

    while (readIdx < input.length) {
        if (input[readIdx] == 0) {
            output[codeIdx] = code;
            code = 1;
            codeIdx = writeIdx++;
            if (writeIdx >= output.length) return 0;
            readIdx++;
        } else {
            if (writeIdx >= output.length) return 0;
            output[writeIdx++] = input[readIdx++];
            code++;
            if (code == 0xFF) {
                output[codeIdx] = code;
                code = 1;
                codeIdx = writeIdx++;
                if (writeIdx >= output.length && readIdx < input.length) return 0;
            }
        }
    }
    output[codeIdx] = code;
    if (writeIdx >= output.length) return 0;
    output[writeIdx++] = 0x00;
    return writeIdx;
}

size_t mmCobsDecode(const(ubyte)[] rawInput, ubyte[] output) pure nothrow @nogc {
    const(ubyte)[] input = rawInput;
    if (input.length > 0 && input[$ - 1] == 0x00) {
        input = input[0 .. $ - 1];
    }
    if (input.length == 0 || output.length == 0) return 0;
    size_t readIdx  = 0;
    size_t writeIdx = 0;

    while (readIdx < input.length) {
        ubyte code = input[readIdx];
        if (code == 0 || readIdx + cast(size_t)code > input.length) return 0;
        readIdx++;
        for (ubyte i = 1; i < code; i++) {
            if (readIdx >= input.length || writeIdx >= output.length) return 0;
            ubyte b = input[readIdx++];
            if (b == 0) return 0;
            output[writeIdx++] = b;
        }
        if (code != 0xFF && readIdx < input.length) {
            if (writeIdx >= output.length) return 0;
            output[writeIdx++] = 0x00;
        }
    }
    return writeIdx;
}

void mmCopyFixedStr(char[] dst, string src) pure nothrow @nogc {
    foreach (ref c; dst) c = '\0';
    size_t n = src.length < dst.length ? src.length : dst.length;
    for (size_t i = 0; i < n; i++) dst[i] = src[i];
}

string mmFixedStrToString(const(char)[] raw) pure {
    size_t end = 0;
    while (end < raw.length && raw[end] != '\0') end++;
    return raw[0 .. end].idup.strip();
}

string mmFormatUidHex(ulong uid64) {
    return format("%016X", uid64);
}

bool mmParseUidHex(string raw, out ulong uidOut) {
    uidOut = 0;
    string s = raw.strip().toUpper();
    if (s.startsWith("0X")) s = s[2 .. $];
    if (s.length == 0 || s.length > 16) return false;
    ulong acc = 0;
    foreach (char c; s) {
        ulong v = 0;
        if (c >= '0' && c <= '9') v = cast(ulong)(c - '0');
        else if (c >= 'A' && c <= 'F') v = cast(ulong)(10 + (c - 'A'));
        else return false;
        acc = (acc << 4) | v;
    }
    if (acc == 0) return false;
    uidOut = acc;
    return true;
}

string mmBoardModelName(ubyte model) pure {
    switch (model) {
        case MM_BOARD_CONTROLLINO_MAXI: return "CONTROLLINO_MAXI";
        case MM_BOARD_P1AM_100:         return "P1AM_100";
        case MM_BOARD_P1AM_200:         return "P1AM_200";
        case MM_BOARD_ARDUINO_OPTA:     return "ARDUINO_OPTA";
        default:                        return "MECH_MINI_GENERIC";
    }
}

string mmModeToString(ubyte mode) pure {
    switch (mode) {
        case MM_MODE_DI:              return "DI";
        case MM_MODE_DO:              return "DO";
        case MM_MODE_AI:              return "AI";
        case MM_MODE_AO:              return "AO";
        case MM_MODE_PWM_OUT:         return "PWM_OUT";
        case MM_MODE_STEPPER_PUL_DIR: return "STEPPER_PUL_DIR";
        default:                      return "DISABLED";
    }
}

ubyte mmModeFromString(string raw) pure {
    string u = raw.strip().toUpper();
    if (u == "DI" || u == "DIGITAL_IN")  return MM_MODE_DI;
    if (u == "DO" || u == "DIGITAL_OUT" || u == "RELAY") return MM_MODE_DO;
    if (u == "AI" || u == "ANALOG_IN")   return MM_MODE_AI;
    if (u == "AO" || u == "ANALOG_OUT")  return MM_MODE_AO;
    if (u == "PWM" || u == "PWM_OUT")    return MM_MODE_PWM_OUT;
    if (u == "STEPPER" || u == "STEPPER_PUL_DIR" || u == "PUL_DIR") return MM_MODE_STEPPER_PUL_DIR;
    return MM_MODE_DISABLED;
}

// =========================================================================
// 3. RUNTIME STRUCTURES & GLOBAL REGISTRY
// =========================================================================

struct MechMiniSlotInfo {
    ubyte  slot_index;
    ubyte  slot_type;
    ubyte  di_count;
    ubyte  do_count;
    ubyte  ai_count;
    ubyte  ao_count;
    string model_name;
}

struct MechMiniChannelRuntime {
    ubyte  chan_index;
    ubyte  slot_index;
    ubyte  sub_index;
    string term_label;
    string tag_name;
    ubyte  cap_mask;
    ubyte  mode;
    ubyte  flags;
    ushort safe_val   = 0;
    bool   forced     = false;
    double forced_val = 0.0;
    double live_val   = 0.0;
    int    shm_slot   = -1;
}

struct MechMiniDeviceRuntime {
    ulong  uid64;
    string uid_hex;
    bool   adopted;
    int    slot_num        = 0;  // 0 = unassigned discovered board, 1..64 = committed slot
    string io_ifname       = ""; // e.g. "enp8s0" on Dedicated Local I/O, or "/dev/ttyACM0" on USB
    int    io_ifindex      = 0;
    string assigned_ip     = ""; // Coordinator-assigned IP (.100..179 staging or .11..74 slot)
    string reported_ip     = ""; // Live ipv4_be reported by MCU in MECH_HELLO / WHOAMI_ACK
    uint   assigned_ipv4_be = 0;
    uint   reported_ipv4_be = 0;
    uint   endpoint_ipv4_be = 0;
    string alias_name;
    string family_name;
    ubyte  board_model;
    string board_name;
    ubyte  transport;
    string endpoint;    // Socket peer IPv4 (192.168.77.x or 127.0.0.1 in selftest) or /dev/ttyACM0
    ushort udp_port        = MECH_MINI_UDP_PORT;
    bool   static_endpoint = false;
    int    usb_fd          = -1;
    string fw_version;
    string mac_str;

    ushort comm_lease_ms      = MECH_MINI_DEFAULT_LEASE_MS;
    ushort config_crc16       = 0;
    ushort expected_cfg_crc16 = 0;
    ubyte  status_flags       = 0;
    ubyte  stepper_count      = 0;
    bool   stepper_enable     = false;
    ubyte  stepper_pul_chan   = 0xFF;
    ubyte  stepper_dir_chan   = 0xFF;

    ulong  di_mask = 0;
    ulong  do_actual_mask = 0;
    int    stepper_actual = 0;
    int    stepper_vel_sps = 0;
    ushort uptime_sec = 0;

    ulong  last_seen_mono_ms   = 0;
    ulong  last_eth_rx_mono_ms = 0;
    ulong  last_usb_rx_mono_ms = 0;
    ulong  last_ack_mono_ms    = 0;
    ulong  last_tx_mono_ms     = 0;
    ulong  last_tx_mono_us     = 0;
    ulong  last_io_tx_mono_ms  = 0;
    ulong  last_lease_mono_ms  = 0;
    ulong  last_assign_mono_ms = 0;
    string usb_endpoint        = "";
    bool   db_sync_needed      = false;
    ushort tx_seq              = 0;
    bool   awaiting_ack        = false;
    bool   online              = false;
    bool   safe_off_sent       = false;

    // Industrial Fieldbus Diagnostics
    double rtt_ms        = 0.0;
    ulong  rx_ok_count   = 0;
    ulong  crc_err_count = 0;
    ulong  timeout_count = 0;

    MechMiniSlotInfo[]       slots;
    MechMiniChannelRuntime[] channels;

    // Stepper & health GVL slot indices (-1 if unused)
    int slot_online            = -1;
    int slot_safe_off          = -1;
    int slot_axis_enable       = -1;
    int slot_axis_target_steps = -1;
    int slot_axis_max_hz       = -1;
    int slot_axis_accel        = -1;
    int slot_axis_zero_cmd     = -1;
    int slot_axis_actual_steps = -1;
    int slot_axis_in_position  = -1;
}

struct DedicatedIoNic {
    int    ifindex      = 0;
    string ifname;
    uint   host_ipv4_be = 0;
    uint   netmask_be   = 0;
    uint   subnet_be    = 0;
    uint   bcast_be     = 0;
}

private __gshared Mutex g_mm_mutex;
private __gshared Mutex g_udp_rx_mutex;
private __gshared Mutex g_udp_rx_drain_mutex;
private __gshared DedicatedIoNic[16] g_udp_rx_nics;
private __gshared size_t g_udp_rx_nic_count = 0;
private __gshared uint[128] g_udp_mm_ips_be;
private __gshared size_t g_udp_mm_ip_count = 0;
private __gshared shared(ulong) g_mm_dropped_non_io_pkts_atomic = 0;
private __gshared MechMiniDeviceRuntime[ulong] g_mm_devices;
private __gshared DedicatedIoNic[] g_mm_dedicated_nics;
private __gshared bool  g_mm_test_loopback_mode  = false;
private __gshared ulong g_mm_dropped_non_io_pkts = 0;
private __gshared shared(ulong) g_mm_udp_rx_pkts = 0;
private __gshared shared(ulong) g_mm_udp_tx_pkts = 0;
private __gshared int g_mm_udp_fd = -1;
private __gshared ushort g_mm_bound_port = 0;
private __gshared shared(int)    g_shared_udp_fd        = -1;
private __gshared shared(ushort) g_shared_bound_port    = 0;
private __gshared shared(bool)   g_shared_test_loopback = false;
private __gshared shared(bool) g_mm_running = false;
private __gshared bool g_mm_usb_probe_enabled = false;
private __gshared shared(ulong) g_mm_usb_pause_until_mono_ms = 0;
private __gshared Thread g_mm_thread = null;

enum ulong MECH_MINI_ETH_PRIORITY_MS          = 2500UL;
enum ulong MECH_MINI_UNASSIGNED_BEACON_TTL_MS = 15_000UL;

struct UnassignedPortBeacon {
    string ifname;
    ulong  uid64;
    string uid_hex;
    ubyte  board_model;
    string board_name;
    ulong  last_seen_mono_ms;
}
private __gshared UnassignedPortBeacon[string] g_mm_unassigned_beacons;
private __gshared string[int] g_mm_test_unassigned_ifindex_map;

private struct UsbSerialStream {
    int    fd = -1;
    string dev_path;
    ulong  inode = 0;
    ubyte[MECH_MINI_MAX_COBS_FRAME] rx_buf;
    size_t rx_len = 0;
    bool   overflow = false;
    ulong  opened_mono_ms = 0;
    bool   identified = false;
    ubyte  probe_retries = 0;
}
private __gshared UsbSerialStream[string] g_mm_usb_streams;
private __gshared ulong[string] g_mm_probed_unresponsive_inode;
private __gshared char[128][16] g_mm_claimed_usb_paths;
private __gshared ulong  g_mm_last_whoami_uid  = 0;
private __gshared string g_mm_last_whoami_src  = "";
private __gshared ushort g_mm_last_whoami_port = 0;
private __gshared ulong  g_mm_last_whoami_ms   = 0;

private void addClaimedUsbPathSlotLocked(ref size_t count, string p) nothrow @nogc {
    if (count >= g_mm_claimed_usb_paths.length || p.length == 0 || p.length >= 127) return;
    if (p.length < 5 || p[0 .. 5] != "/dev/") return;
    for (size_t i = 0; i < count; i++) {
        if (strlen(g_mm_claimed_usb_paths[i].ptr) == p.length &&
            memcmp(g_mm_claimed_usb_paths[i].ptr, p.ptr, p.length) == 0) {
            return;
        }
    }
    memset(g_mm_claimed_usb_paths[count].ptr, 0, 128);
    memcpy(g_mm_claimed_usb_paths[count].ptr, p.ptr, p.length);
    g_mm_claimed_usb_paths[count][p.length] = 0;
    count++;
}

private void rebuildClaimedUsbPathsLocked() nothrow {
    try {
        size_t count = 0;
        foreach (dp, ref st; g_mm_usb_streams) {
            if (st.fd >= 0) addClaimedUsbPathSlotLocked(count, dp);
        }
        foreach (uid, ref dev; g_mm_devices) {
            if (dev.usb_endpoint.length > 0) addClaimedUsbPathSlotLocked(count, dev.usb_endpoint);
            if (dev.transport == MM_TRANSPORT_USB_COBS && dev.endpoint.length > 0) {
                addClaimedUsbPathSlotLocked(count, dev.endpoint);
            }
        }
        for (size_t k = count; k < g_mm_claimed_usb_paths.length; k++) {
            g_mm_claimed_usb_paths[k][0] = 0;
        }
    } catch (Throwable) {}
}

/// Lock-free @nogc query used by hal_serial_modbus so generic serial/Karbon probes never collide
/// with an active Mech-Mini USB COBS stream or dual-connected Mech-Mini USB fallback port.
bool isMechMiniUsbPathClaimedC(const(char)* cPath) nothrow @nogc {
    if (cPath is null || cPath[0] == 0) return false;
    size_t n = strlen(cPath);
    if (n == 0 || n >= 128) return false;
    for (size_t i = 0; i < g_mm_claimed_usb_paths.length; i++) {
        if (g_mm_claimed_usb_paths[i][0] == 0) continue;
        if (strlen(g_mm_claimed_usb_paths[i].ptr) == n &&
            memcmp(g_mm_claimed_usb_paths[i].ptr, cPath, n) == 0) {
            return true;
        }
    }
    return false;
}

struct MechMiniDiagSnapshot {
    bool   found;
    int    slot_num;
    string io_ifname;
    string assigned_ip;
    string uid_hex;
    string board_name;
    string transport;
    string endpoint;
    ushort udp_port;
    string endpoint_display;
    bool   static_endpoint;
    bool   online;
    double rtt_ms;
    ulong  rx_ok_count;
    ulong  crc_err_count;
    ulong  timeout_count;
    string watchdog_state;
    ushort comm_lease_ms;
}

bool mmIsLeaseExpiredOnRead(const ref MechMiniDeviceRuntime d, ulong nowMs = 0) nothrow @nogc {
    if (!d.adopted || (d.status_flags & MM_STATUS_LEASED) == 0) return false;
    ulong refMs = d.last_lease_mono_ms > 0 ? d.last_lease_mono_ms : d.last_seen_mono_ms;
    if (refMs == 0) return false;
    ulong cur = (nowMs > 0) ? nowMs : mmNowMonoMs();
    return (cur > refMs) && ((cur - refMs) > cast(ulong)d.comm_lease_ms);
}

string mmWatchdogState(const ref MechMiniDeviceRuntime d, ulong nowMs = 0) nothrow @nogc {
    if ((d.status_flags & MM_STATUS_WATCHDOG_TRIPPED) != 0) return "TRIPPED";
    if (mmIsLeaseExpiredOnRead(d, nowMs)) return "TRIPPED";
    if (!d.online) return (d.adopted && d.rx_ok_count > 0) ? "TRIPPED" : "OFFLINE";
    if ((d.status_flags & MM_STATUS_SAFE_OFF_ACTIVE) != 0) return "SAFE_OFF";
    if ((d.status_flags & MM_STATUS_LEASED) != 0) return "ACTIVE_LEASE";
    return "STANDBY";
}

void ensureMechMiniMutex() nothrow {
    if (g_mm_mutex is null) {
        g_mm_mutex = newPiMutex();
    }
    if (g_udp_rx_mutex is null) {
        g_udp_rx_mutex = newPiMutex();
    }
    if (g_udp_rx_drain_mutex is null) {
        g_udp_rx_drain_mutex = newPiMutex();
    }
}

private void syncUdpRxCacheLocked() nothrow {
    if (g_udp_rx_mutex is null) return;
    try {
        synchronized (g_udp_rx_mutex) {
            size_t nc = g_mm_dedicated_nics.length < g_udp_rx_nics.length ? g_mm_dedicated_nics.length : g_udp_rx_nics.length;
            for (size_t i = 0; i < nc; i++) {
                g_udp_rx_nics[i] = g_mm_dedicated_nics[i];
            }
            g_udp_rx_nic_count = nc;
            size_t ic = 0;
            foreach (uid, ref d; g_mm_devices) {
                if (d.assigned_ipv4_be == 0 && d.assigned_ip.length > 0) {
                    d.assigned_ipv4_be = mlParseIpv4Be(d.assigned_ip);
                }
                if (d.assigned_ipv4_be != 0 && ic < g_udp_mm_ips_be.length) {
                    g_udp_mm_ips_be[ic++] = d.assigned_ipv4_be;
                }
            }
            g_udp_mm_ip_count = ic;
        }
    } catch (Throwable) {}
}

private ulong mmNowMonoMs() nothrow @nogc {
    ulong t   = cast(ulong)MonoTime.currTime.ticks;
    ulong tps = cast(ulong)MonoTime.ticksPerSecond;
    if (tps == 1_000_000_000UL) return t / 1_000_000UL;
    return (t / tps) * 1_000UL + ((t % tps) * 1_000UL) / tps;
}

private ulong mmNowMonoUs() nothrow @nogc {
    ulong t   = cast(ulong)MonoTime.currTime.ticks;
    ulong tps = cast(ulong)MonoTime.ticksPerSecond;
    if (tps == 1_000_000_000UL) return t / 1_000UL;
    return (t / tps) * 1_000_000UL + ((t % tps) * 1_000_000UL) / tps;
}

ushort getMechMiniBoundPort() nothrow @nogc {
    return g_mm_bound_port;
}

bool mmHasRecentEthRx(const ref MechMiniDeviceRuntime d, ulong nowMs) pure nothrow @nogc {
    return d.last_eth_rx_mono_ms > 0 && nowMs >= d.last_eth_rx_mono_ms &&
           (nowMs - d.last_eth_rx_mono_ms) <= MECH_MINI_ETH_PRIORITY_MS;
}

ulong getMechMiniUsbPauseRemainingMs(ulong nowMs = 0) nothrow @nogc {
    ulong until = atomicLoad(g_mm_usb_pause_until_mono_ms);
    if (until == 0) return 0;
    ulong cur = (nowMs > 0) ? nowMs : mmNowMonoMs();
    return (until > cur) ? (until - cur) : 0;
}

bool isMechMiniUsbPaused(ulong nowMs = 0) nothrow @nogc {
    return getMechMiniUsbPauseRemainingMs(nowMs) > 0;
}

/// Closes open Mech-Mini USB serial descriptors (~HUPCL preserved so DTR does not glitch unless external tool opens it)
/// and suppresses USB probing/reopening for `pauseMs` milliseconds (0 = resume immediately).
int pauseMechMiniUsbProbing(uint pauseMs) nothrow {
    ensureMechMiniMutex();
    uint clamped = pauseMs > 120_000U ? 120_000U : pauseMs;
    if (clamped == 0) {
        atomicStore(g_mm_usb_pause_until_mono_ms, 0UL);
        try {
            synchronized (g_mm_mutex) {
                g_mm_probed_unresponsive_inode.clear();
            }
        } catch (Throwable) {}
        return 0;
    }
    ulong nowMs = mmNowMonoMs();
    atomicStore(g_mm_usb_pause_until_mono_ms, nowMs + cast(ulong)clamped);

    int closedCount = 0;
    try {
        synchronized (g_mm_mutex) {
            foreach (dp, ref st; g_mm_usb_streams) {
                if (st.fd >= 0) {
                    termios tio;
                    if (tcgetattr(st.fd, &tio) == 0) {
                        tio.c_cflag &= ~HUPCL;
                        tcsetattr(st.fd, TCSANOW, &tio);
                    }
                    posixClose(st.fd);
                    st.fd = -1;
                    closedCount++;
                }
            }
            g_mm_usb_streams.clear();
            g_mm_probed_unresponsive_inode.clear();
            foreach (uid, ref dev; g_mm_devices) {
                dev.usb_fd = -1;
            }
            rebuildClaimedUsbPathsLocked();
        }
        import hal.hal_serial_modbus : closeNonKarbonUsbSerialPortsForPause;
        closedCount += closeNonKarbonUsbSerialPortsForPause();
    } catch (Throwable) {}
    return closedCount;
}

bool hasOnlineAdoptedMechMiniOnIface(string ifname) nothrow {
    try {
        string clean = ifname.strip();
        if (clean.length == 0) return false;
        ensureMechMiniMutex();
        synchronized (g_mm_mutex) {
            foreach (uid, ref dev; g_mm_devices) {
                if (dev.adopted && dev.online &&
                    dev.transport == MM_TRANSPORT_ETHERNET_UDP &&
                    dev.io_ifname == clean) {
                    return true;
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

private string mmFormatIpv4Be(uint ipBe) nothrow {
    try {
        uint h = ntohl(ipBe);
        return format("%u.%u.%u.%u", (h >> 24) & 0xFF, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF);
    } catch (Throwable) {
        return "";
    }
}

private void refreshMechMiniIpv4Cache(ref MechMiniDeviceRuntime d) nothrow @nogc {
    d.assigned_ipv4_be = d.assigned_ip.length > 0 ? mlParseIpv4Be(d.assigned_ip) : 0U;
    d.reported_ipv4_be = d.reported_ip.length > 0 ? mlParseIpv4Be(d.reported_ip) : 0U;
    d.endpoint_ipv4_be = d.endpoint.length > 0    ? mlParseIpv4Be(d.endpoint)    : 0U;
}

private MechMiniDeviceRuntime cloneMechMiniDeviceLocked(ref MechMiniDeviceRuntime src) {
    MechMiniDeviceRuntime c = src;
    c.slots    = src.slots.dup;
    c.channels = src.channels.dup;
    return c;
}

private void mergeLiveMechMiniRuntimeFieldsLocked(ref MechMiniDeviceRuntime dst, const ref MechMiniDeviceRuntime live) nothrow @nogc {
    dst.reported_ip         = live.reported_ip;
    dst.reported_ipv4_be    = live.reported_ipv4_be;
    dst.last_seen_mono_ms   = live.last_seen_mono_ms;
    dst.last_eth_rx_mono_ms = live.last_eth_rx_mono_ms;
    dst.last_usb_rx_mono_ms = live.last_usb_rx_mono_ms;
    dst.last_ack_mono_ms    = live.last_ack_mono_ms;
    dst.last_tx_mono_ms     = live.last_tx_mono_ms;
    dst.last_tx_mono_us     = live.last_tx_mono_us;
    dst.last_io_tx_mono_ms  = live.last_io_tx_mono_ms;
    dst.last_lease_mono_ms  = live.last_lease_mono_ms;
    dst.last_assign_mono_ms = live.last_assign_mono_ms;
    dst.usb_fd              = live.usb_fd;
    if (live.usb_endpoint.length > 0) dst.usb_endpoint = live.usb_endpoint;
    if (live.io_ifindex > 0 && dst.io_ifindex == 0) dst.io_ifindex = live.io_ifindex;
    dst.tx_seq              = live.tx_seq;
    dst.awaiting_ack        = live.awaiting_ack;
    dst.online              = live.online;
    dst.status_flags        = live.status_flags;
    dst.config_crc16        = live.config_crc16;
    dst.di_mask             = live.di_mask;
    dst.do_actual_mask      = live.do_actual_mask;
    dst.stepper_actual      = live.stepper_actual;
    dst.stepper_vel_sps     = live.stepper_vel_sps;
    dst.uptime_sec          = live.uptime_sec;
    dst.rtt_ms              = live.rtt_ms;
    dst.rx_ok_count         = live.rx_ok_count;
    dst.crc_err_count       = live.crc_err_count;
    dst.timeout_count       = live.timeout_count;
    foreach (ref dch; dst.channels) {
        foreach (ref lch; live.channels) {
            if (lch.chan_index == dch.chan_index) {
                dch.live_val = lch.live_val;
                break;
            }
        }
    }
    refreshMechMiniIpv4Cache(dst);
}

// =========================================================================
// 4. SQLITE PERSISTENCE & STARTUP HYDRATION
// =========================================================================

void ensureMechMiniTablesOnDb(sqlite3* db) {
    if (db is null) return;
    enum string ddl = `
CREATE TABLE IF NOT EXISTS mech_mini_devices (
    uid_hex TEXT PRIMARY KEY,
    alias_name TEXT UNIQUE,
    family_name TEXT,
    slot_num INTEGER DEFAULT 0,
    io_ifname TEXT DEFAULT '',
    assigned_ip TEXT DEFAULT '',
    board_model INTEGER DEFAULT 0,
    board_name TEXT DEFAULT '',
    transport INTEGER DEFAULT 1,
    endpoint TEXT DEFAULT '',
    port INTEGER DEFAULT 12077,
    static_endpoint INTEGER DEFAULT 0,
    fw_version TEXT DEFAULT '1.0',
    comm_lease_ms INTEGER DEFAULT 250,
    stepper_enable INTEGER DEFAULT 0,
    stepper_pul_chan INTEGER DEFAULT 255,
    stepper_dir_chan INTEGER DEFAULT 255,
    stepper_count INTEGER DEFAULT 0,
    slots_json TEXT DEFAULT '[]',
    adopted_at TEXT DEFAULT ''
);
CREATE TABLE IF NOT EXISTS hal_channels (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    uid_hex TEXT,
    alias_name TEXT,
    chan_index INTEGER,
    slot_index INTEGER DEFAULT 0,
    sub_index INTEGER DEFAULT 0,
    term_label TEXT DEFAULT '',
    tag_name TEXT DEFAULT '',
    tag_alias TEXT DEFAULT '',
    cap_mask INTEGER DEFAULT 0,
    mode INTEGER DEFAULT 1,
    flags INTEGER DEFAULT 0,
    safe_val INTEGER DEFAULT 0,
    forced INTEGER DEFAULT 0,
    forced_val REAL DEFAULT 0.0,
    UNIQUE(uid_hex, chan_index)
);
CREATE INDEX IF NOT EXISTS idx_hal_channels_uid ON hal_channels(uid_hex, chan_index);
`;
    execSql(db, ddl);

    // Idempotent column migrations for existing cartridges
    bool[string] devCols;
    sqlite3_stmt* ti = null;
    if (sqlite3_prepare_v2(db, "PRAGMA table_info(mech_mini_devices);", -1, &ti, null) == SQLITE_OK) {
        while (sqlite3_step(ti) == SQLITE_ROW) {
            devCols[colText(ti, 1).strip().toLower()] = true;
        }
        sqlite3_finalize(ti);
        ti = null;
    }
    if ("static_endpoint" !in devCols) execSql(db, "ALTER TABLE mech_mini_devices ADD COLUMN static_endpoint INTEGER DEFAULT 0;");
    if ("slot_num" !in devCols)        execSql(db, "ALTER TABLE mech_mini_devices ADD COLUMN slot_num INTEGER DEFAULT 0;");
    if ("io_ifname" !in devCols)       execSql(db, "ALTER TABLE mech_mini_devices ADD COLUMN io_ifname TEXT DEFAULT '';");
    if ("assigned_ip" !in devCols)     execSql(db, "ALTER TABLE mech_mini_devices ADD COLUMN assigned_ip TEXT DEFAULT '';");

    bool[string] chanCols;
    if (sqlite3_prepare_v2(db, "PRAGMA table_info(hal_channels);", -1, &ti, null) == SQLITE_OK) {
        while (sqlite3_step(ti) == SQLITE_ROW) {
            chanCols[colText(ti, 1).strip().toLower()] = true;
        }
        sqlite3_finalize(ti);
        ti = null;
    }
    if ("tag_alias" !in chanCols) {
        execSql(db, "ALTER TABLE hal_channels ADD COLUMN tag_alias TEXT DEFAULT '';");
        execSql(db, "UPDATE hal_channels SET tag_alias = tag_name WHERE tag_alias IS NULL OR trim(tag_alias) = '';");
    }
}

private string sanitizeMechMiniAlias(string raw) pure {
    char[] outBuf;
    foreach (char c; raw.strip()) {
        if (c >= 'A' && c <= 'Z') outBuf ~= cast(char)(c + 32);
        else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') outBuf ~= c;
        else if (c == '-' || c == ' ' || c == '.') outBuf ~= '_';
    }
    string s = cast(string)outBuf;
    while (s.length > 0 && s[0] == '_') s = s[1 .. $];
    while (s.length > 0 && s[$ - 1] == '_') s = s[0 .. $ - 1];
    if (s.length > 0 && s[0] >= '0' && s[0] <= '9') s = "mm_" ~ s;
    if (s.length > 28) s = s[0 .. 28];
    return s;
}

private string deriveChannelTagName(const ref MechMiniSlotInfo[] slots, ubyte slotIdx, ubyte subIdx, string termLabel, ubyte mode, ubyte flags) {
    if (slotIdx > 0) {
        // Expansion slot naming: s1_di1, s2_rl1, s2_do1, s1_ai1, s1_ao1
        string prefix = format("s%u_", slotIdx);
        foreach (ref sl; slots) {
            if (sl.slot_index == slotIdx && (sl.slot_type == MM_SLOT_OPTA_D1608E || sl.slot_type == MM_SLOT_OPTA_D1608S || sl.slot_type == MM_SLOT_OPTA_A0602)) {
                prefix = format("e%u_", slotIdx);
                break;
            }
        }
        string kind = "ch";
        if (mode == MM_MODE_DI) kind = "di";
        else if (mode == MM_MODE_DO) kind = ((flags & MM_CHFLAG_RELAY) != 0) ? "rl" : "do";
        else if (mode == MM_MODE_AI) kind = "ai";
        else if (mode == MM_MODE_AO) kind = "ao";
        else if (mode == MM_MODE_PWM_OUT) kind = "pwm";
        return format("%s%s%u", prefix, kind, cast(uint)(subIdx + 1));
    }
    string clean = sanitizeMechMiniAlias(termLabel);
    if (clean.length == 0) clean = format("ch%u", subIdx);
    return clean;
}

private string channelGvlVarType(ubyte mode) pure {
    if (mode == MM_MODE_DI || mode == MM_MODE_DO) return "bool";
    return "int";
}

private string channelGvlAccessScope(ubyte mode) pure {
    if (mode == MM_MODE_DI || mode == MM_MODE_AI) return "read_only";
    return "read_write";
}

private int ensureDeviceTagInShmAndDb(sqlite3* db, string familyName, string tagName, string varType, string initVal, string desc, string accessScope) {
    string ts = "boot";
    int slot = getGlobalSlotIndexStrict(familyName, tagName);
    if (slot < 0 && g_mech_shm !is null) {
        slot = registerOrUpdateGlobal(tagName, varType, initVal, 0, desc, ts, initVal, 0, false, true, familyName, accessScope);
    } else if (slot >= 0 && g_mech_shm !is null) {
        // Ensure var_type matches if pin mode changed between bool (DI/DO) and int (AI/AO/PWM)
        auto meta = getGlobalMetaSnapshot(slot);
        if (meta.var_type_str != varType) {
            slot = registerOrUpdateGlobal(tagName, varType, initVal, 0, desc, ts, initVal, 0, false, true, familyName, accessScope);
        }
    }
    if (db !is null) {
        sqlite3_stmt* stmt = null;
        enum string sql = `INSERT INTO sys_globals
            (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope)
            VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, ?6, ?7)
            ON CONFLICT(family, name) DO UPDATE SET
                var_type = excluded.var_type,
                description = excluded.description,
                access_scope = excluded.access_scope;`;
        // Fallback if older sys_globals lacks composite unique constraint: check existence first
        int existingRow = 0;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=upper(?1) AND lower(name)=lower(?2);", -1, &stmt, null) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, familyName.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 2, tagName.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(stmt) == SQLITE_ROW) existingRow = sqlite3_column_int(stmt, 0);
            sqlite3_finalize(stmt);
            stmt = null;
        }
        if (existingRow > 0) {
            if (sqlite3_prepare_v2(db, "UPDATE sys_globals SET var_type=?1, description=?2, access_scope=?3 WHERE upper(COALESCE(family,'GENERAL'))=upper(?4) AND lower(name)=lower(?5);", -1, &stmt, null) == SQLITE_OK) {
                sqlite3_bind_text(stmt, 1, varType.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 2, desc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 3, accessScope.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 4, familyName.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 5, tagName.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(stmt);
                sqlite3_finalize(stmt);
            }
        } else {
            if (sqlite3_prepare_v2(db, "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope) VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, ?6, ?7);", -1, &stmt, null) == SQLITE_OK) {
                sqlite3_bind_text(stmt, 1, tagName.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 2, varType.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 3, initVal.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 4, desc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 5, ts.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 6, familyName.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(stmt, 7, accessScope.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(stmt);
                sqlite3_finalize(stmt);
            }
        }
        if (slot >= 0) markGlobalMetaInDb(slot, true);
    }
    return slot;
}

private void bindAdoptedDeviceShmTags(sqlite3* db, ref MechMiniDeviceRuntime dev) {
    string fam = dev.family_name;
    string famDesc = format("Mech-Mini Native I/O (%s [%s])", dev.board_name, dev.uid_hex);

    if (db !is null) {
        sqlite3_stmt* fStmt = null;
        if (sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES (?1, ?2);", -1, &fStmt, null) == SQLITE_OK) {
            sqlite3_bind_text(fStmt, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(fStmt, 2, famDesc.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(fStmt);
            sqlite3_finalize(fStmt);
        }
    }

    if (g_block_mutex !is null) {
        synchronized (g_block_mutex) {
            bool found = false;
            foreach (ref f; g_families) {
                if (f.name.toUpper() == fam) { found = true; break; }
            }
            if (!found) g_families ~= FamilyDef(fam, famDesc);
        }
    }

    dev.slot_online   = ensureDeviceTagInShmAndDb(db, fam, "online", "bool", "false", "Mech-Mini live comm status", "read_only");
    dev.slot_safe_off = ensureDeviceTagInShmAndDb(db, fam, "safe_off_active", "bool", "true", "True when Mech-Mini outputs are held in safe state", "read_only");

    foreach (ref ch; dev.channels) {
        string vt = channelGvlVarType(ch.mode);
        string initV = (vt == "bool") ? ((ch.safe_val != 0) ? "true" : "false") : to!string(ch.safe_val);
        string desc = format("%s [%s] %s (%s)", dev.alias_name, ch.term_label, mmModeToString(ch.mode), dev.board_name);
        ch.shm_slot = ensureDeviceTagInShmAndDb(db, fam, ch.tag_name, vt, initV, desc, channelGvlAccessScope(ch.mode));
    }

    if (dev.stepper_count > 0) {
        dev.slot_axis_enable       = ensureDeviceTagInShmAndDb(db, fam, "axis_enable", "bool", "false", "Enable PUL/DIR stepper pulse generator", "read_write");
        dev.slot_axis_target_steps = ensureDeviceTagInShmAndDb(db, fam, "axis_target_steps", "int", "0", "Signed 32-bit stepper target step count", "read_write");
        dev.slot_axis_max_hz       = ensureDeviceTagInShmAndDb(db, fam, "axis_max_hz", "int", "5000", "Stepper maximum pulse frequency (Hz)", "read_write");
        dev.slot_axis_accel        = ensureDeviceTagInShmAndDb(db, fam, "axis_accel", "int", "20000", "Stepper linear ramp acceleration (steps/s^2)", "read_write");
        dev.slot_axis_zero_cmd     = ensureDeviceTagInShmAndDb(db, fam, "axis_zero_cmd", "bool", "false", "Rising-edge zero/home accumulator trigger", "read_write");
        dev.slot_axis_actual_steps = ensureDeviceTagInShmAndDb(db, fam, "axis_actual_steps", "int", "0", "Live stepper step accumulator from MCU", "read_only");
        dev.slot_axis_in_position  = ensureDeviceTagInShmAndDb(db, fam, "axis_in_position", "bool", "true", "True when axis_actual_steps == axis_target_steps", "read_only");
    }
}

private void upsertSysDeviceMirrorOnDb(sqlite3* db, const ref MechMiniDeviceRuntime dev) {
    if (db is null) return;
    string commMethod = (dev.transport == MM_TRANSPORT_USB_COBS) ? "USB" : "ETHERNET";
    string desc = format("Mech-Mini %s [UID %s] (%d ch, %dms safe lease)", dev.board_name, dev.uid_hex, dev.channels.length, dev.comm_lease_ms);

    sqlite3_stmt* delStmt = null;
    if (sqlite3_prepare_v2(db, "DELETE FROM sys_devices WHERE name=?1;", -1, &delStmt, null) == SQLITE_OK) {
        sqlite3_bind_text(delStmt, 1, dev.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(delStmt);
        sqlite3_finalize(delStmt);
    }

    sqlite3_stmt* ins = null;
    enum string sql = `INSERT INTO sys_devices
        (name, protocol, address, port, description, last_status, group_name, comm_method, baud_rate, data_framing, hal_profile, dtr_reset_on_open)
        VALUES (?1, 'MECH_MINI', ?2, ?3, ?4, ?5, ?6, ?7, 115200, '8N1', ?8, 0);`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &ins, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(ins);
        string st = dev.online ? "ONLINE" : "DISCOVERING";
        sqlite3_bind_text(ins, 1, dev.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 2, dev.endpoint.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(ins, 3, dev.udp_port);
        sqlite3_bind_text(ins, 4, desc.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 5, st.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 6, dev.family_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 7, commMethod.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 8, dev.board_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(ins);
    }

    ensureDevicesMutex();
    if (g_devices_mutex !is null) {
        synchronized (g_devices_mutex) {
            bool updated = false;
            foreach (ref gd; g_devices) {
                if (gd.name == dev.alias_name) {
                    gd.protocol = "MECH_MINI";
                    gd.address = dev.endpoint;
                    gd.port = dev.udp_port;
                    gd.description = desc;
                    gd.group_name = dev.family_name;
                    gd.comm_method = commMethod;
                    gd.hal_profile = dev.board_name;
                    gd.dtr_reset_on_open = false;
                    gd.last_status = dev.online ? "ONLINE" : "DISCOVERING";
                    updated = true;
                    break;
                }
            }
            if (!updated) {
                DeviceDef nd;
                nd.name = dev.alias_name;
                nd.protocol = "MECH_MINI";
                nd.address = dev.endpoint;
                nd.port = dev.udp_port;
                nd.description = desc;
                nd.group_name = dev.family_name;
                nd.comm_method = commMethod;
                nd.baud_rate = 115200;
                nd.data_framing = "8N1";
                nd.hal_profile = dev.board_name;
                nd.dtr_reset_on_open = false;
                nd.last_status = dev.online ? "ONLINE" : "DISCOVERING";
                g_devices ~= nd;
            }
        }
    }
}

void hydrateMechMiniFromDb(sqlite3* db) {
    ensureMechMiniMutex();
    if (db is null) return;
    ensureMechMiniTablesOnDb(db);

    MechMiniDeviceRuntime[] loaded;
    {
        sqlite3_stmt* stmt = null;
        enum string q = `SELECT uid_hex, alias_name, family_name, board_model, board_name, transport,
                                endpoint, port, fw_version, comm_lease_ms, stepper_enable,
                                stepper_pul_chan, stepper_dir_chan, stepper_count, slots_json,
                                COALESCE(static_endpoint, 0), COALESCE(slot_num, 0),
                                COALESCE(io_ifname, ''), COALESCE(assigned_ip, '')
                         FROM mech_mini_devices ORDER BY COALESCE(slot_num, 0) ASC, rowid ASC;`;
        if (sqlite3_prepare_v2(db, q.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                MechMiniDeviceRuntime d;
                d.uid_hex = colText(stmt, 0).strip().toUpper();
                if (!mmParseUidHex(d.uid_hex, d.uid64)) continue;
                d.adopted          = true;
                d.alias_name       = colText(stmt, 1).strip();
                d.family_name      = colText(stmt, 2).strip().toUpper();
                d.board_model      = cast(ubyte)sqlite3_column_int(stmt, 3);
                d.board_name       = colText(stmt, 4).strip();
                d.transport        = cast(ubyte)sqlite3_column_int(stmt, 5);
                d.endpoint         = colText(stmt, 6).strip();
                d.udp_port         = cast(ushort)sqlite3_column_int(stmt, 7);
                if (d.udp_port == 0) d.udp_port = MECH_MINI_UDP_PORT;
                d.fw_version       = colText(stmt, 8).strip();
                d.comm_lease_ms    = cast(ushort)sqlite3_column_int(stmt, 9);
                if (d.comm_lease_ms < MECH_MINI_MIN_LEASE_MS) d.comm_lease_ms = MECH_MINI_DEFAULT_LEASE_MS;
                d.stepper_enable   = sqlite3_column_int(stmt, 10) != 0;
                d.stepper_pul_chan = cast(ubyte)sqlite3_column_int(stmt, 11);
                d.stepper_dir_chan = cast(ubyte)sqlite3_column_int(stmt, 12);
                d.stepper_count    = cast(ubyte)sqlite3_column_int(stmt, 13);
                d.static_endpoint  = sqlite3_column_int(stmt, 15) != 0;
                d.slot_num         = sqlite3_column_int(stmt, 16);
                d.io_ifname        = colText(stmt, 17).strip();
                d.assigned_ip      = colText(stmt, 18).strip();

                string slotsRaw = colText(stmt, 14);
                try {
                    auto sj = parseJSON(slotsRaw);
                    if (sj.type == JSONType.array) {
                        foreach (it; sj.array) {
                            MechMiniSlotInfo si;
                            if ("slot_index" in it) si.slot_index = cast(ubyte)it["slot_index"].integer;
                            if ("slot_type" in it)  si.slot_type  = cast(ubyte)it["slot_type"].integer;
                            if ("di_count" in it)   si.di_count   = cast(ubyte)it["di_count"].integer;
                            if ("do_count" in it)   si.do_count   = cast(ubyte)it["do_count"].integer;
                            if ("ai_count" in it)   si.ai_count   = cast(ubyte)it["ai_count"].integer;
                            if ("ao_count" in it)   si.ao_count   = cast(ubyte)it["ao_count"].integer;
                            if ("model_name" in it) si.model_name = it["model_name"].str;
                            d.slots ~= si;
                        }
                    }
                } catch (Exception) {}
                loaded ~= d;
            }
        }
    }

    // Backfill slot_num (1..64) on any legacy adopted rows where slot_num == 0
    bool[int] usedSlots;
    foreach (ref d; loaded) {
        if (d.slot_num > 0) usedSlots[d.slot_num] = true;
    }
    foreach (ref d; loaded) {
        if (d.slot_num <= 0) {
            for (int s = 1; s <= 64; s++) {
                if ((s in usedSlots) is null) {
                    d.slot_num = s;
                    usedSlots[s] = true;
                    break;
                }
            }
            if (d.transport == MM_TRANSPORT_ETHERNET_UDP && d.assigned_ip.length == 0) {
                d.assigned_ip = format("192.168.77.%d", 10 + d.slot_num);
                if (!g_mm_test_loopback_mode) d.endpoint = d.assigned_ip;
            }
            sqlite3_stmt* upSlot = null;
            if (sqlite3_prepare_v2(db, "UPDATE mech_mini_devices SET slot_num=?1, assigned_ip=?2 WHERE uid_hex=?3;", -1, &upSlot, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(upSlot);
                sqlite3_bind_int(upSlot, 1, d.slot_num);
                sqlite3_bind_text(upSlot, 2, d.assigned_ip.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(upSlot, 3, d.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(upSlot);
            }
        } else if (d.transport == MM_TRANSPORT_ETHERNET_UDP && d.assigned_ip.length == 0) {
            d.assigned_ip = format("192.168.77.%d", 10 + d.slot_num);
        }
        if (d.transport == MM_TRANSPORT_USB_COBS && d.io_ifname.length == 0) {
            d.io_ifname = d.endpoint;
        }
        if (d.transport == MM_TRANSPORT_USB_COBS && d.endpoint.startsWith("/dev/")) {
            d.usb_endpoint = d.endpoint;
        }
    }

    for (size_t i = 0; i < loaded.length; i++) {
        sqlite3_stmt* cStmt = null;
        enum string cq = `SELECT chan_index, slot_index, sub_index, term_label,
                                 COALESCE(NULLIF(trim(tag_alias), ''), tag_name),
                                 cap_mask, mode, flags, safe_val, forced, forced_val
                          FROM hal_channels WHERE uid_hex=?1 ORDER BY chan_index ASC;`;
        if (sqlite3_prepare_v2(db, cq.toStringz(), -1, &cStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(cStmt);
            sqlite3_bind_text(cStmt, 1, loaded[i].uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
            while (sqlite3_step(cStmt) == SQLITE_ROW) {
                MechMiniChannelRuntime ch;
                ch.chan_index = cast(ubyte)sqlite3_column_int(cStmt, 0);
                ch.slot_index = cast(ubyte)sqlite3_column_int(cStmt, 1);
                ch.sub_index  = cast(ubyte)sqlite3_column_int(cStmt, 2);
                ch.term_label = colText(cStmt, 3);
                ch.tag_name   = colText(cStmt, 4);
                ch.cap_mask   = cast(ubyte)sqlite3_column_int(cStmt, 5);
                ch.mode       = cast(ubyte)sqlite3_column_int(cStmt, 6);
                ch.flags      = cast(ubyte)sqlite3_column_int(cStmt, 7);
                ch.safe_val   = cast(ushort)sqlite3_column_int(cStmt, 8);
                ch.forced     = sqlite3_column_int(cStmt, 9) != 0;
                double fv     = sqlite3_column_double(cStmt, 10);
                ch.forced_val = isNaN(fv) ? 0.0 : fv;
                ch.live_val   = 0.0;
                loaded[i].channels ~= ch;
            }
        }
        bindAdoptedDeviceShmTags(db, loaded[i]);
        ubyte[MECH_MINI_MAX_RAW_FRAME] tmpCfg;
        buildPinConfigFrameLocked(loaded[i], tmpCfg[]);
        loaded[i].tx_seq = 0;
        refreshMechMiniIpv4Cache(loaded[i]);
    }

    bool[ulong] newUids;
    foreach (ref d; loaded) {
        newUids[d.uid64] = true;
    }

    synchronized (g_mm_mutex) {
        ulong[] toRemove;
        foreach (k, ref prev; g_mm_devices) {
            if (prev.adopted && (k in newUids) is null) {
                // F-08: De-energize removed Mech-Mini boards on cartridge hot-swap and release slot IP
                ubyte[32] sf;
                prev.tx_seq++;
                size_t sn = mmBuildFrame(sf[], MM_OP_SAFE_OFF, prev.tx_seq, prev.uid64, null, 0);
                if (sn > 0) sendRawFrameToDeviceLocked(prev, sf[0 .. sn]);
                if (prev.online && prev.transport == MM_TRANSPORT_ETHERNET_UDP) {
                    DedicatedIoNic nic;
                    if (findDedicatedNicForDeviceLocked(prev, nic)) {
                        uint stageIp = allocateStagingIpBeLocked(nic, prev.uid64);
                        sendAssignIpToDeviceLocked(prev, nic, stageIp, 0, prev.udp_port);
                    }
                }
                if (prev.online) {
                    prev.adopted     = false;
                    prev.slot_num    = 0;
                    prev.alias_name  = "";
                    prev.family_name = "";
                    refreshMechMiniIpv4Cache(prev);
                } else {
                    toRemove ~= k;
                }
            }
        }
        foreach (k; toRemove) g_mm_devices.remove(k);
        foreach (ref d; loaded) {
            if (auto live = d.uid64 in g_mm_devices) {
                mergeLiveMechMiniRuntimeFieldsLocked(d, *live);
                // Force fresh PIN_CONFIG push for the newly activated cartridge
                d.status_flags &= cast(ubyte)~MM_STATUS_CONFIGURED;
                d.config_crc16  = 0;
            }
            refreshMechMiniIpv4Cache(d);
            g_mm_devices[d.uid64] = d;
        }
        rebuildClaimedUsbPathsLocked();
        syncUdpRxCacheLocked();
    }
}

// =========================================================================
// 5. PORT-ISOLATED IP_PKTINFO TRANSPORT, SAFE USB (~HUPCL), & COORDINATOR
// =========================================================================

private extern(C) {
    struct LinuxIfaddrs {
        LinuxIfaddrs* ifa_next;
        char*         ifa_name;
        uint          ifa_flags;
        sockaddr*     ifa_addr;
        sockaddr*     ifa_netmask;
        sockaddr*     ifa_ifu;
        void*         ifa_data;
    }
    int getifaddrs(LinuxIfaddrs** ifap) nothrow @nogc;
    void freeifaddrs(LinuxIfaddrs* ifa) nothrow @nogc;
    char* if_indextoname(uint ifindex, char* ifname) nothrow @nogc;
}

private enum uint LINUX_IFF_UP        = 0x1;
private enum uint LINUX_IFF_BROADCAST = 0x2;
private enum uint LINUX_IFF_LOOPBACK  = 0x8;
private enum int  LINUX_IP_PKTINFO    = 8;
private enum speed_t LINUX_B115200    = 0x1002;

private struct LinuxInPktInfo {
    int     ipi_ifindex;
    in_addr ipi_spec_dst;
    in_addr ipi_addr;
}

private bool parseCidrToIpv4MaskBe(string cidrRaw, out uint ipBeOut, out uint maskBeOut) nothrow {
    ipBeOut   = 0;
    maskBeOut = htonl(0xFFFFFF00U);
    try {
        string s = cidrRaw.strip();
        if (s.length == 0) return false;
        auto sl = s.indexOf("/");
        string ipPart = sl > 0 ? s[0 .. sl] : s;
        int pfx = 24;
        if (sl > 0 && sl + 1 < s.length) {
            try { pfx = to!int(s[sl + 1 .. $].strip()); } catch (Exception) { pfx = 24; }
        }
        if (pfx < 8 || pfx > 30) pfx = 24;
        uint a = inet_addr(ipPart.toStringz());
        if (a == 0U || a == 0xFFFFFFFFU) return false;
        ipBeOut = a;
        uint maskHost = (pfx == 32) ? 0xFFFFFFFFU : (0xFFFFFFFFU << (32 - pfx));
        maskBeOut = htonl(maskHost);
        return true;
    } catch (Throwable) {
        return false;
    }
}

/// Refreshes the list of Dedicated Local I/O interfaces allowed to exchange UDP :12077 frames.
void refreshMechMiniDedicatedNics() nothrow {
    ensureMechMiniMutex();
    try {
        import hal.hal_serial_modbus : getConfiguredNicRoleRecordsSnapshot;
        auto roleRecs = getConfiguredNicRoleRecordsSnapshot();

        DedicatedIoNic[] nextNics;
        bool testMode = false;
        synchronized (g_mm_mutex) {
            testMode = g_mm_test_loopback_mode;
        }

        if (testMode) {
            DedicatedIoNic loNic;
            int loIdx = cast(int)if_nametoindex("lo");
            if (loIdx <= 0) loIdx = 1;
            loNic.ifindex      = loIdx;
            loNic.ifname       = "lo";
            loNic.host_ipv4_be = htonl(0xC0A84D01U); // Simulated 192.168.77.1
            loNic.netmask_be   = htonl(0xFFFFFF00U); // 255.255.255.0
            loNic.subnet_be    = htonl(0xC0A84D00U);
            loNic.bcast_be     = htonl(0xC0A84DFFU);
            nextNics ~= loNic;
        } else {
            uint[string] liveIpBeMap;
            uint[string] liveMaskBeMap;
            LinuxIfaddrs* ifaHead = null;
            if (getifaddrs(&ifaHead) == 0 && ifaHead !is null) {
                scope(exit) freeifaddrs(ifaHead);
                for (auto cur = ifaHead; cur !is null; cur = cur.ifa_next) {
                    if (cur.ifa_name is null || cur.ifa_addr is null) continue;
                    if (cur.ifa_addr.sa_family != AF_INET) continue;
                    if ((cur.ifa_flags & LINUX_IFF_LOOPBACK) != 0) continue;
                    string nm = fromStringz(cur.ifa_name).idup;
                    uint ipBe = (cast(sockaddr_in*)cur.ifa_addr).sin_addr.s_addr;
                    uint maskBe = htonl(0xFFFFFF00U);
                    if (cur.ifa_netmask !is null && cur.ifa_netmask.sa_family == AF_INET) {
                        uint m = (cast(sockaddr_in*)cur.ifa_netmask).sin_addr.s_addr;
                        if (m != 0 && m != 0xFFFFFFFFU) maskBe = m;
                    }
                    if ((nm in liveIpBeMap) is null) {
                        liveIpBeMap[nm]   = ipBe;
                        liveMaskBeMap[nm] = maskBe;
                    }
                }
            }

            import hal.hal_serial_modbus : readDefaultRouteIfaces;
            auto defRouteIfs = readDefaultRouteIfaces();

            foreach (ref rec; roleRecs) {
                if (rec.role != "DEDICATED_LOCAL_IO") continue;
                string ifn = rec.ifname.strip();
                if (ifn.length == 0 || ifn == "lo" || ifn.startsWith("mech") || ifn.startsWith("wg")) continue;
                if ((ifn in defRouteIfs) !is null) continue;
                int idx = cast(int)if_nametoindex(ifn.toStringz());
                if (idx <= 0) continue;

                uint ipBe = 0;
                uint maskBe = htonl(0xFFFFFF00U);
                if (auto pIp = ifn in liveIpBeMap) {
                    ipBe   = *pIp;
                    maskBe = liveMaskBeMap[ifn];
                } else {
                    parseCidrToIpv4MaskBe(rec.ipv4_cidr, ipBe, maskBe);
                }
                if (ipBe == 0) {
                    ipBe   = htonl(0xC0A84D01U); // 192.168.77.1 fallback
                    maskBe = htonl(0xFFFFFF00U);
                }
                // Extra safety: never allow loopback, mech0 (10.77.0.0/24), or any active default-route WAN subnet
                uint ipHost = ntohl(ipBe);
                if ((ipHost & 0xFF000000U) == 0x7F000000U || (ipHost & 0xFFFFFF00U) == 0x0A4D0000U) {
                    continue;
                }
                bool overlapsWan = false;
                foreach (wanIf, _; defRouteIfs) {
                    if (auto pWanIp = wanIf in liveIpBeMap) {
                        uint wanMaskBe = liveMaskBeMap[wanIf];
                        uint commonMaskBe = maskBe & wanMaskBe;
                        if ((ipBe & commonMaskBe) == ((*pWanIp) & commonMaskBe)) {
                            overlapsWan = true;
                            break;
                        }
                    }
                }
                if (overlapsWan) continue;

                DedicatedIoNic dn;
                dn.ifindex      = idx;
                dn.ifname       = ifn;
                dn.host_ipv4_be = ipBe;
                dn.netmask_be   = maskBe;
                dn.subnet_be    = ipBe & maskBe;
                dn.bcast_be     = dn.subnet_be | ~maskBe;
                nextNics ~= dn;
            }
        }

        synchronized (g_mm_mutex) {
            g_mm_dedicated_nics = nextNics;
            string[] clearKeys;
            foreach (bk, ref bv; g_mm_unassigned_beacons) {
                foreach (ref dn; nextNics) {
                    if (bv.ifname == dn.ifname) {
                        clearKeys ~= bk;
                        break;
                    }
                }
            }
            foreach (ck; clearKeys) g_mm_unassigned_beacons.remove(ck);
            syncUdpRxCacheLocked();
        }
    } catch (Throwable) {}
}

/// Records valid Mech-Mini or MechLink v1 UDP beacons hitting a physical wired UNASSIGNED NIC (still dropped from control!).
private void maybeRecordUnassignedPortBeaconLocked(int rxIfIdx, const(ubyte)[] raw) nothrow {
    if (rxIfIdx <= 0 || raw.length < 12) return;
    try {
        import hal.mechlink_proto : mlHasMagic, mlValidateFrame, MlHeader, MlHelloPayload, ML_OP_HELLO, mlFormatUidHex, mlFixedStrToString;
        ulong bUid = 0;
        string bUidHex = "";
        ubyte boardModel = MM_BOARD_UNKNOWN;
        string boardName = "MECH_MINI_GENERIC";

        if (mlHasMagic(raw)) {
            MlHeader mhdr;
            const(ubyte)[] mpl;
            if (!mlValidateFrame(raw, mhdr, mpl) || mhdr.uid64 == 0) return;
            bUid      = mhdr.uid64;
            bUidHex   = mlFormatUidHex(mhdr.uid64);
            boardName = "MECHLINK_NODE";
            if (mhdr.opcode == ML_OP_HELLO && mpl.length >= MlHelloPayload.sizeof) {
                MlHelloPayload hp;
                memcpy(&hp, mpl.ptr, MlHelloPayload.sizeof);
                string mstr = mlFixedStrToString(hp.node_model[]);
                if (mstr.length > 0) boardName = mstr;
            }
        } else {
            if (raw.length < MechMiniHeader.sizeof + 2) return;
            MechMiniHeader hdr;
            const(ubyte)[] pl;
            if (!mmValidateFrame(raw, hdr, pl) || hdr.uid64 == 0) return;
            bUid    = hdr.uid64;
            bUidHex = mmFormatUidHex(hdr.uid64);
            if ((hdr.opcode == MM_OP_MECH_HELLO || hdr.opcode == MM_OP_WHOAMI_ACK) && pl.length >= MechMiniHelloFixed.sizeof) {
                MechMiniHelloFixed fx;
                memcpy(&fx, pl.ptr, MechMiniHelloFixed.sizeof);
                boardModel = fx.board_model;
                boardName  = mmBoardModelName(boardModel);
            } else if (auto devPtr = hdr.uid64 in g_mm_devices) {
                boardModel = devPtr.board_model;
                boardName  = devPtr.board_name;
            }
        }

        string ifName = "";
        if (auto pTestIf = rxIfIdx in g_mm_test_unassigned_ifindex_map) {
            ifName = *pTestIf;
        } else if (!g_mm_test_loopback_mode) {
            char[32] ifBuf = 0;
            if (if_indextoname(cast(uint)rxIfIdx, ifBuf.ptr) !is null) {
                ifName = fromStringz(ifBuf.ptr).idup.strip();
            }
            if (ifName.length > 0) {
                import hal.hal_serial_modbus : isUnassignedPhysicalWiredNic;
                if (!isUnassignedPhysicalWiredNic(ifName)) {
                    ifName = "";
                }
            }
        }
        if (ifName.length == 0) return;

        string bKey = ifName ~ ":" ~ bUidHex;
        UnassignedPortBeacon rec;
        rec.ifname            = ifName;
        rec.uid64             = bUid;
        rec.uid_hex           = bUidHex;
        rec.board_model       = boardModel;
        rec.board_name        = boardName;
        rec.last_seen_mono_ms = mmNowMonoMs();
        if (bKey !in g_mm_unassigned_beacons && g_mm_unassigned_beacons.length >= 64) {
            string oldestKey = "";
            ulong oldestMs = ulong.max;
            foreach (k, ref v; g_mm_unassigned_beacons) {
                if (v.last_seen_mono_ms < oldestMs) {
                    oldestMs = v.last_seen_mono_ms;
                    oldestKey = k;
                }
            }
            if (oldestKey.length > 0) g_mm_unassigned_beacons.remove(oldestKey);
            if (g_mm_unassigned_beacons.length >= 64) return;
        }
        g_mm_unassigned_beacons[bKey] = rec;
    } catch (Throwable) {}
}

private bool findDedicatedNicByIfIndexLocked(int ifIdx, out DedicatedIoNic outNic) nothrow @nogc {
    outNic = DedicatedIoNic.init;
    if (ifIdx <= 0) return false;
    foreach (ref dn; g_mm_dedicated_nics) {
        if (dn.ifindex == ifIdx) {
            outNic = dn;
            return true;
        }
    }
    return false;
}

private bool findDedicatedNicForDeviceLocked(const ref MechMiniDeviceRuntime dev, out DedicatedIoNic outNic) nothrow @nogc {
    outNic = DedicatedIoNic.init;
    if (g_mm_dedicated_nics.length == 0) return false;
    if (dev.io_ifindex > 0) {
        foreach (ref dn; g_mm_dedicated_nics) {
            if (dn.ifindex == dev.io_ifindex) {
                outNic = dn;
                return true;
            }
        }
    }
    if (dev.io_ifname.length > 0) {
        foreach (ref dn; g_mm_dedicated_nics) {
            if (dn.ifname == dev.io_ifname) {
                outNic = dn;
                return true;
            }
        }
    }
    if (dev.assigned_ip.length > 0) {
        uint aBe = dev.assigned_ipv4_be != 0 ? dev.assigned_ipv4_be : mlParseIpv4Be(dev.assigned_ip);
        if (aBe != 0 && aBe != 0xFFFFFFFFU) {
            foreach (ref dn; g_mm_dedicated_nics) {
                if ((aBe & dn.netmask_be) == dn.subnet_be) {
                    outNic = dn;
                    return true;
                }
            }
        }
    }
    outNic = g_mm_dedicated_nics[0];
    return true;
}

/// Lock-free port-isolated UDP send via sendmsg + IP_PKTINFO (shared by Mech-Mini, MechLink v1, & Sniffer).
bool sendSharedDedicatedUdp(
    const ref DedicatedIoNic nic,
    uint dstIpBe,
    ushort dstPort,
    const(ubyte)[] rawFrame
) nothrow @nogc {
    int fd = atomicLoad(g_shared_udp_fd);
    if (fd < 0 || nic.ifindex <= 0 || rawFrame.length == 0) return false;

    ushort effPort = dstPort > 0 ? dstPort : MECH_MINI_UDP_PORT;
    sockaddr_in dst;
    memset(&dst, 0, dst.sizeof);
    dst.sin_family      = AF_INET;
    dst.sin_port        = htons(effPort);
    dst.sin_addr.s_addr = dstIpBe;

    if (atomicLoad(g_shared_test_loopback)) {
        uint loopBe = htonl(0x7F000001U);
        dst.sin_addr.s_addr = loopBe;
        auto s = sendto(fd, rawFrame.ptr, rawFrame.length, 0, cast(const(sockaddr)*)&dst, cast(socklen_t)dst.sizeof);
        if (s == cast(ptrdiff_t)rawFrame.length) {
            atomicOp!"+="(g_mm_udp_tx_pkts, 1UL);
            import hal.hal_port_sniffer : snifferTapUdp12077;
            snifferTapUdp12077(true, rawFrame, loopBe, effPort, nic.ifname);
            return true;
        }
        return false;
    }

    iovec iov;
    iov.iov_base = cast(void*)rawFrame.ptr;
    iov.iov_len  = rawFrame.length;

    enum size_t cmsgAlign      = size_t.sizeof;
    enum size_t cmsgHdrAligned = (cmsghdr.sizeof + cmsgAlign - 1) & ~(cmsgAlign - 1);
    enum size_t cmsgDataLen    = cmsgHdrAligned + LinuxInPktInfo.sizeof;
    enum size_t cmsgSpace      = (cmsgDataLen + cmsgAlign - 1) & ~(cmsgAlign - 1);

    align(8) ubyte[cmsgSpace] cmsgBuf;
    memset(cmsgBuf.ptr, 0, cmsgBuf.sizeof);

    auto cm = cast(cmsghdr*)cmsgBuf.ptr;
    cm.cmsg_len   = cast(typeof(cm.cmsg_len))cmsgDataLen;
    cm.cmsg_level = IPPROTO_IP;
    cm.cmsg_type  = LINUX_IP_PKTINFO;

    auto pkt = cast(LinuxInPktInfo*)(cmsgBuf.ptr + cmsgHdrAligned);
    pkt.ipi_ifindex         = nic.ifindex;
    pkt.ipi_spec_dst.s_addr = nic.host_ipv4_be;

    msghdr mh;
    memset(&mh, 0, mh.sizeof);
    mh.msg_name       = &dst;
    mh.msg_namelen    = cast(socklen_t)dst.sizeof;
    mh.msg_iov        = &iov;
    mh.msg_iovlen     = cast(typeof(mh.msg_iovlen))1;
    mh.msg_control    = cmsgBuf.ptr;
    mh.msg_controllen = cast(typeof(mh.msg_controllen))cmsgSpace;

    auto sent = sendmsg(fd, &mh, 0);
    if (sent == cast(ptrdiff_t)rawFrame.length) {
        atomicOp!"+="(g_mm_udp_tx_pkts, 1UL);
        import hal.hal_port_sniffer : snifferTapUdp12077;
        snifferTapUdp12077(true, rawFrame, dstIpBe, effPort, nic.ifname);
        return true;
    }
    return false;
}

/// Strictly port-isolated UDP send via sendmsg + IP_PKTINFO (zero bleed to WAN_UPLINK or MACHINE_LAN).
private bool sendUdpViaDedicatedNicLocked(
    const ref DedicatedIoNic nic,
    uint dstIpBe,
    ushort dstPort,
    const(ubyte)[] rawFrame
) nothrow @nogc {
    return sendSharedDedicatedUdp(nic, dstIpBe, dstPort, rawFrame);
}

int getSharedMechUdpFd() nothrow @nogc {
    return atomicLoad(g_shared_udp_fd);
}

ushort getSharedMechUdpBoundPort() nothrow @nogc {
    return atomicLoad(g_shared_bound_port);
}

bool isSharedMechTestLoopbackMode() nothrow @nogc {
    return atomicLoad(g_shared_test_loopback);
}

void getSharedUdpPacketCounters(out ulong rxPkts, out ulong txPkts) nothrow @nogc {
    rxPkts = atomicLoad(g_mm_udp_rx_pkts);
    txPkts = atomicLoad(g_mm_udp_tx_pkts);
}

DedicatedIoNic[] getDedicatedIoNicsSnapshot() nothrow {
    ensureMechMiniMutex();
    try {
        synchronized (g_mm_mutex) {
            return g_mm_dedicated_nics.dup;
        }
    } catch (Throwable) {
        return null;
    }
}

size_t copyDedicatedIoNicsToBuf(DedicatedIoNic[] outBuf) nothrow @nogc {
    if (g_udp_rx_mutex is null || outBuf.length == 0) return 0;
    g_udp_rx_mutex.lock_nothrow();
    scope(exit) g_udp_rx_mutex.unlock_nothrow();
    size_t n = g_udp_rx_nic_count < outBuf.length ? g_udp_rx_nic_count : outBuf.length;
    for (size_t i = 0; i < n; i++) {
        outBuf[i] = g_udp_rx_nics[i];
    }
    return n;
}

void getMechMiniTakenSlotsAndIps(out int[] takenSlots, out string[] takenIps, out string[] takenAliases) {
    takenSlots   = null;
    takenIps     = null;
    takenAliases = null;
    ensureMechMiniMutex();
    synchronized (g_mm_mutex) {
        foreach (uid, ref d; g_mm_devices) {
            if (d.assigned_ip.length > 0) takenIps ~= d.assigned_ip;
            if (d.reported_ip.length > 0 && d.reported_ip != d.assigned_ip) takenIps ~= d.reported_ip;
            if (d.adopted) {
                if (d.slot_num > 0) takenSlots ~= d.slot_num;
                if (d.alias_name.length > 0) takenAliases ~= d.alias_name;
            }
        }
    }
}

void drainSharedUdpSocketOnce(int pollWaitMs = 0) {
    ensureMechMiniMutex();
    int fd = atomicLoad(g_shared_udp_fd);
    if (fd < 0) return;
    if (pollWaitMs > 0) {
        pollfd pfd;
        pfd.fd     = fd;
        pfd.events = POLLIN;
        if (poll(&pfd, 1, pollWaitMs) <= 0) return;
    }
    drainUdpSocketDecoupled();
}

bool sendMechLinkBroadcastOrUnicast(string ifNamePref, string dstIpStr, ushort dstPort, const(ubyte)[] rawFrame) nothrow {
    if (rawFrame.length == 0) return false;
    auto nics = getDedicatedIoNicsSnapshot();
    if (nics.length == 0) return false;
    ushort effPort = dstPort > 0 ? dstPort : MECH_MINI_UDP_PORT;

    try {
        string cleanDst = dstIpStr.strip();
        if (cleanDst.length == 0 || cleanDst == "255.255.255.255") {
            bool anyOk = false;
            foreach (ref nic; nics) {
                if (ifNamePref.length > 0 && nic.ifname != ifNamePref) continue;
                if (nic.bcast_be != 0 && nic.bcast_be != 0xFFFFFFFFU) {
                    if (sendSharedDedicatedUdp(nic, nic.bcast_be, effPort, rawFrame)) anyOk = true;
                }
                if (sendSharedDedicatedUdp(nic, htonl(0xFFFFFFFFU), effPort, rawFrame)) anyOk = true;
            }
            return anyOk;
        }
        uint addrBe = inet_addr(cleanDst.toStringz());
        if (addrBe == 0) return false;
        foreach (ref nic; nics) {
            if (ifNamePref.length > 0 && nic.ifname == ifNamePref) {
                if (nic.netmask_be != 0 && (addrBe & nic.netmask_be) == nic.subnet_be) {
                    return sendSharedDedicatedUdp(nic, addrBe, effPort, rawFrame);
                }
                return false;
            }
        }
        foreach (ref nic; nics) {
            if (nic.netmask_be != 0 && (addrBe & nic.netmask_be) == nic.subnet_be) {
                return sendSharedDedicatedUdp(nic, addrBe, effPort, rawFrame);
            }
        }
        return false;
    } catch (Throwable) {
        return false;
    }
}

private uint computeSlotIpBe(const ref DedicatedIoNic nic, int slotNum) pure nothrow @nogc {
    int clamped = slotNum < 1 ? 1 : (slotNum > 64 ? 64 : slotNum);
    uint subHost = ntohl(nic.subnet_be) & 0xFFFFFF00U;
    return htonl(subHost | cast(uint)(10 + clamped));
}

private uint allocateStagingIpBeLocked(const ref DedicatedIoNic nic, ulong forUid) nothrow {
    uint subHost = ntohl(nic.subnet_be) & 0xFFFFFF00U;
    try {
        // Reuse existing staging IP if already assigned to this UID and free of collision
        if (auto cur = forUid in g_mm_devices) {
            if (cur.assigned_ip.length > 0) {
                uint curBe = inet_addr(cur.assigned_ip.toStringz());
                uint curHost = ntohl(curBe);
                uint oct = curHost & 0xFFU;
                if ((curHost & 0xFFFFFF00U) == subHost && oct >= 100 && oct <= 179) {
                    bool collision = false;
                    foreach (otherUid, ref od; g_mm_devices) {
                        if (otherUid != forUid && (od.assigned_ip == cur.assigned_ip || od.reported_ip == cur.assigned_ip)) {
                            collision = true;
                            break;
                        }
                    }
                    if (!collision) return curBe;
                }
            }
        }

        for (uint oct = 100; oct <= 179; oct++) {
            uint candBe = htonl(subHost | oct);
            string candStr = mmFormatIpv4Be(candBe);
            bool taken = false;
            foreach (otherUid, ref od; g_mm_devices) {
                if (otherUid == forUid) continue;
                if (od.assigned_ip == candStr || od.reported_ip == candStr) {
                    taken = true;
                    break;
                }
            }
            if (!taken) {
                import hal.hal_mechlink : isMechLinkIpOrSlotTaken;
                if (isMechLinkIpOrSlotTaken(0, candStr, "")) taken = true;
            }
            if (!taken) return candBe;
        }
    } catch (Throwable) {}
    return htonl(subHost | 100U);
}

private bool sendAssignIpToDeviceLocked(
    ref MechMiniDeviceRuntime dev,
    const ref DedicatedIoNic nic,
    uint targetIpBe,
    ubyte slotId,
    ushort peerPortHint = MECH_MINI_UDP_PORT
) nothrow {
    MechMiniAssignIp pl;
    pl.assigned_ipv4_be = targetIpBe;
    pl.subnet_mask_be   = nic.netmask_be != 0 ? nic.netmask_be : htonl(0xFFFFFF00U);
    pl.master_ipv4_be   = nic.host_ipv4_be;
    pl.slot_id          = slotId;
    pl.flags            = 1;
    pl.comm_lease_ms    = dev.comm_lease_ms >= MECH_MINI_MIN_LEASE_MS ? dev.comm_lease_ms : MECH_MINI_DEFAULT_LEASE_MS;

    ubyte[64] frame;
    dev.tx_seq++;
    size_t fLen = mmBuildFrame(frame[], MM_OP_ASSIGN_IP, dev.tx_seq, dev.uid64, &pl, cast(ushort)MechMiniAssignIp.sizeof);
    if (fLen == 0) return false;

    dev.assigned_ip         = mmFormatIpv4Be(targetIpBe);
    dev.assigned_ipv4_be    = targetIpBe;
    dev.io_ifname           = nic.ifname;
    dev.io_ifindex          = nic.ifindex;
    dev.last_assign_mono_ms = mmNowMonoMs();

    ushort dstPort = peerPortHint > 0 ? peerPortHint : (dev.udp_port > 0 ? dev.udp_port : MECH_MINI_UDP_PORT);
    if (g_mm_test_loopback_mode) {
        return sendUdpViaDedicatedNicLocked(nic, htonl(0x7F000001U), dstPort, frame[0 .. fLen]);
    }
    // Subnet broadcast on the isolated Dedicated Local I/O port reaches factory-blank / provisional boards
    // even if two boards booted onto the same provisional .180+ IP (only matching hdr.uid64 accepts it!)
    bool okBcast = sendUdpViaDedicatedNicLocked(nic, nic.bcast_be, dstPort, frame[0 .. fLen]);
    bool okLim   = sendUdpViaDedicatedNicLocked(nic, htonl(INADDR_BROADCAST), dstPort, frame[0 .. fLen]);
    return okBcast || okLim;
}

private int openSafeUsbCobsPort(string devPath) nothrow {
    int fd = open(devPath.toStringz(), O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return -1;

    int fdFlags = fcntl(fd, F_GETFD, 0);
    if (fdFlags >= 0) fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC);

    termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        // Raw 115200 8N1 with ~HUPCL so closing NEVER drops DTR or resets AVR Controllino!
        tio.c_iflag &= ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON | IXOFF | IXANY);
        tio.c_oflag &= ~OPOST;
        tio.c_lflag &= ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
        tio.c_cflag &= ~(CSIZE | PARENB | CSTOPB | HUPCL);
        tio.c_cflag |= (CS8 | CREAD | CLOCAL | LINUX_B115200);
        cfsetispeed(&tio, LINUX_B115200);
        cfsetospeed(&tio, LINUX_B115200);
        tio.c_cc[VMIN]  = 0;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }

    // Ensure DTR | RTS are asserted for ATmega16U2 / SAMD21 / STM32H7 CDC-ACM forwarding
    // (e.g. after avrdude closes with HUPCL -> DTR=0), without pulsing DTR if already high.
    int mcs = 0;
    if (ioctl(fd, 0x5415 /* TIOCMGET */, &mcs) == 0) {
        enum int MM_TIOCM_DTR_RTS = 0x002 /* TIOCM_DTR */ | 0x004 /* TIOCM_RTS */;
        if ((mcs & MM_TIOCM_DTR_RTS) != MM_TIOCM_DTR_RTS) {
            mcs |= MM_TIOCM_DTR_RTS;
            ioctl(fd, 0x5418 /* TIOCMSET */, &mcs);
        }
    }
    return fd;
}

private bool sendRawFrameToDeviceLocked(ref MechMiniDeviceRuntime dev, const(ubyte)[] rawFrame) nothrow {
    if (rawFrame.length == 0) return false;

    if (dev.transport == MM_TRANSPORT_USB_COBS) {
        if (isMechMiniUsbPaused()) return false;
        int fd = dev.usb_fd;
        if (fd < 0 && dev.endpoint.startsWith("/dev/")) {
            if (auto st = dev.endpoint in g_mm_usb_streams) {
                fd = st.fd;
                dev.usb_fd = fd;
            } else {
                fd = openSafeUsbCobsPort(dev.endpoint);
                if (fd >= 0) {
                    UsbSerialStream ns;
                    ns.fd = fd;
                    ns.dev_path = dev.endpoint;
                    ns.opened_mono_ms = mmNowMonoMs();
                    ns.identified = true;
                    g_mm_usb_streams[dev.endpoint] = ns;
                    dev.usb_fd = fd;
                    rebuildClaimedUsbPathsLocked();
                }
            }
        }
        if (fd < 0) return false;
        ubyte[MECH_MINI_MAX_COBS_FRAME] cobsBuf;
        size_t cLen = mmCobsEncodeWithDelim(rawFrame, cobsBuf[]);
        if (cLen == 0) return false;
        auto wr = posixWrite(fd, cobsBuf.ptr, cLen);
        return wr == cast(ptrdiff_t)cLen;
    }

    if (g_mm_udp_fd < 0) return false;
    DedicatedIoNic nic;
    if (!findDedicatedNicForDeviceLocked(dev, nic)) {
        return false; // Zero Dedicated Local I/O ports configured -> refuse UDP egress!
    }

    uint addrBe = g_mm_test_loopback_mode
        ? htonl(0x7F000001U)
        : (dev.assigned_ipv4_be != 0
            ? dev.assigned_ipv4_be
            : (dev.assigned_ip.length > 0
                ? mlParseIpv4Be(dev.assigned_ip)
                : (dev.endpoint_ipv4_be != 0 ? dev.endpoint_ipv4_be : mlParseIpv4Be(dev.endpoint))));
    if (addrBe == 0U || addrBe == 0xFFFFFFFFU) return false;

    return sendUdpViaDedicatedNicLocked(
        nic,
        addrBe,
        dev.udp_port > 0 ? dev.udp_port : MECH_MINI_UDP_PORT,
        rawFrame
    );
}

private size_t buildPinConfigFrameLocked(ref MechMiniDeviceRuntime dev, ubyte[] outBuf) nothrow @nogc {
    ubyte[MECH_MINI_MAX_RAW_FRAME] pl;
    MechMiniPinConfigFixed fx;
    fx.comm_lease_ms    = dev.comm_lease_ms;
    fx.channel_count    = cast(ubyte)min(dev.channels.length, cast(size_t)MECH_MINI_MAX_CHANNELS);
    fx.stepper_enable   = dev.stepper_enable ? 1 : 0;
    fx.stepper_pul_chan = dev.stepper_pul_chan;
    fx.stepper_dir_chan = dev.stepper_dir_chan;
    fx.static_ip_enable = 0;
    fx.reserved0        = 0;
    fx.static_ipv4_be   = 0;
    fx.static_mask_be   = 0;

    memcpy(pl.ptr, &fx, MechMiniPinConfigFixed.sizeof);
    size_t off = MechMiniPinConfigFixed.sizeof;

    for (size_t i = 0; i < fx.channel_count; i++) {
        MechMiniPinCfgItem it;
        it.chan_index = dev.channels[i].chan_index;
        it.mode       = dev.channels[i].mode;
        it.safe_val   = dev.channels[i].safe_val;
        memcpy(pl.ptr + off, &it, MechMiniPinCfgItem.sizeof);
        off += MechMiniPinCfgItem.sizeof;
    }

    dev.expected_cfg_crc16 = mmCrc16Ccitt(pl[0 .. off]);
    dev.tx_seq++;
    return mmBuildFrame(outBuf, MM_OP_PIN_CONFIG, dev.tx_seq, dev.uid64, pl.ptr, cast(ushort)off);
}

private void pushInputsToShmLocked(ref MechMiniDeviceRuntime dev) nothrow {
    if (g_mech_shm is null || !dev.adopted) return;

    const bool safeActive = !dev.online || ((dev.status_flags & (MM_STATUS_SAFE_OFF_ACTIVE | MM_STATUS_WATCHDOG_TRIPPED)) != 0);
    const ubyte inQual = dev.online ? GVL_QUALITY_GOOD : GVL_QUALITY_STALE;

    if (dev.slot_online >= 0) {
        mech_gvl_set_bool_slot(dev.slot_online, dev.online ? 1 : 0);
    }
    if (dev.slot_safe_off >= 0) {
        mech_gvl_set_bool_slot(dev.slot_safe_off, safeActive ? 1 : 0);
    }

    foreach (ref ch; dev.channels) {
        if (ch.mode == MM_MODE_DI) {
            bool bitOn = ((dev.di_mask >> ch.chan_index) & 1UL) != 0;
            ch.live_val = ch.forced ? (ch.forced_val != 0.0 ? 1.0 : 0.0) : (bitOn ? 1.0 : 0.0);
            if (ch.shm_slot >= 0) {
                mech_gvl_set_bool_slot_with_quality(ch.shm_slot, ch.live_val != 0.0 ? 1 : 0, ch.forced ? GVL_QUALITY_GOOD : inQual);
            }
        } else if (ch.mode == MM_MODE_DO) {
            bool actOn = ((dev.do_actual_mask >> ch.chan_index) & 1UL) != 0;
            ch.live_val = actOn ? 1.0 : 0.0;
        } else if (ch.mode == MM_MODE_AI) {
            if (ch.forced) ch.live_val = ch.forced_val;
            if (ch.shm_slot >= 0) {
                mech_gvl_set_int_slot_with_quality(ch.shm_slot, cast(long)ch.live_val, ch.forced ? GVL_QUALITY_GOOD : inQual);
            }
        }
    }

    if (dev.stepper_count > 0) {
        if (dev.slot_axis_actual_steps >= 0) {
            mech_gvl_set_int_slot_with_quality(dev.slot_axis_actual_steps, cast(long)dev.stepper_actual, inQual);
        }
        if (dev.slot_axis_in_position >= 0) {
            bool inPos = dev.online && ((dev.status_flags & MM_STATUS_STEPPER_IN_POS) != 0);
            mech_gvl_set_bool_slot_with_quality(dev.slot_axis_in_position, inPos ? 1 : 0, inQual);
        }
    }
}

private void recordInvalidCrcForSourceLocked(
    const(ubyte)[] raw,
    ubyte rxTransport,
    string srcEndpoint,
    ushort srcPort,
    uint srcIpv4Be = 0
) {
    if (raw.length >= MechMiniHeader.sizeof) {
        MechMiniHeader peekHdr;
        memcpy(&peekHdr, raw.ptr, MechMiniHeader.sizeof);
        if (peekHdr.magic == MECH_MINI_MAGIC && peekHdr.uid64 != 0) {
            if (auto devByUid = peekHdr.uid64 in g_mm_devices) {
                devByUid.crc_err_count++;
                return;
            }
        }
    }
    foreach (uid, ref dev; g_mm_devices) {
        if (dev.transport != rxTransport) continue;
        bool matchSrc = false;
        if (srcIpv4Be != 0 && rxTransport == MM_TRANSPORT_ETHERNET_UDP) {
            if (dev.endpoint_ipv4_be == srcIpv4Be || dev.assigned_ipv4_be == srcIpv4Be) matchSrc = true;
        }
        if (!matchSrc && srcEndpoint.length > 0 && (dev.endpoint == srcEndpoint || dev.assigned_ip == srcEndpoint)) {
            matchSrc = true;
        }
        if (matchSrc) {
            if (rxTransport != MM_TRANSPORT_ETHERNET_UDP || srcPort == 0 || dev.udp_port == srcPort) {
                dev.crc_err_count++;
                return;
            }
        }
    }
}

private void noteValidAckRxLocked(ref MechMiniDeviceRuntime dev, ulong nowMs, ulong nowUs) nothrow @nogc {
    dev.rx_ok_count++;
    dev.last_seen_mono_ms = nowMs;
    dev.online = true;
    if (dev.awaiting_ack) {
        if (dev.last_tx_mono_us > 0 && nowUs >= dev.last_tx_mono_us) {
            ulong dtUs = nowUs - dev.last_tx_mono_us;
            dev.rtt_ms = cast(double)((dtUs + 5UL) / 10UL) / 100.0;
        }
        dev.awaiting_ack = false;
    }
}

private void handleIncomingFrameLocked(
    const(ubyte)[] raw,
    ubyte rxTransport,
    string srcEndpoint,
    ushort srcPort,
    int usbFd,
    int rxIfIndex = 0,
    string rxIfName = "",
    uint srcIpv4Be = 0
) {
    MechMiniHeader hdr;
    const(ubyte)[] pl;
    if (!mmValidateFrame(raw, hdr, pl)) {
        recordInvalidCrcForSourceLocked(raw, rxTransport, srcEndpoint, srcPort, srcIpv4Be);
        return;
    }
    if (hdr.uid64 == 0 || hdr.opcode == MM_OP_WHOAMI_REQ) {
        return;
    }

    if (rxTransport == MM_TRANSPORT_USB_COBS && srcEndpoint.startsWith("/dev/")) {
        import hal.hal_serial_modbus : evictGenericSerialPortPath;
        evictGenericSerialPortPath(srcEndpoint);
    }

    ulong nowMs = mmNowMonoMs();
    ulong nowUs = mmNowMonoUs();

    if (hdr.opcode == MM_OP_MECH_HELLO || hdr.opcode == MM_OP_WHOAMI_ACK) {
        if (pl.length < MechMiniHelloFixed.sizeof) return;
        MechMiniHelloFixed fx;
        memcpy(&fx, pl.ptr, MechMiniHelloFixed.sizeof);

        size_t slotsBytes = cast(size_t)fx.slot_count * MechMiniSlotDesc.sizeof;
        size_t chansBytes = cast(size_t)fx.channel_count * MechMiniChanDesc.sizeof;
        if (pl.length < MechMiniHelloFixed.sizeof + slotsBytes + chansBytes) return;

        if (srcEndpoint.length == 0 && srcIpv4Be != 0) {
            srcEndpoint = mmFormatIpv4Be(srcIpv4Be);
        }

        g_mm_last_whoami_uid  = hdr.uid64;
        g_mm_last_whoami_src  = srcEndpoint;
        g_mm_last_whoami_port = srcPort;
        g_mm_last_whoami_ms   = nowMs;

        string macFormatted = format("%02X:%02X:%02X:%02X:%02X:%02X",
            fx.mac[0], fx.mac[1], fx.mac[2], fx.mac[3], fx.mac[4], fx.mac[5]);
        string fwStr = format("%u.%u", fx.fw_major, fx.fw_minor);
        string mcuReportedIp = fx.ipv4_be != 0 ? mmFormatIpv4Be(fx.ipv4_be) : srcEndpoint;

        DedicatedIoNic rxNic;
        bool hasRxNic = (rxTransport == MM_TRANSPORT_ETHERNET_UDP) &&
                        findDedicatedNicByIfIndexLocked(rxIfIndex, rxNic);

        auto existing = hdr.uid64 in g_mm_devices;
        if (existing is null) {
            if (g_mm_devices.length >= 64) {
                ulong oldestUid = 0;
                ulong oldestMs = ulong.max;
                foreach (k, ref v; g_mm_devices) {
                    if (!v.adopted && v.last_seen_mono_ms < oldestMs) {
                        oldestMs = v.last_seen_mono_ms;
                        oldestUid = k;
                    }
                }
                if (oldestUid != 0) g_mm_devices.remove(oldestUid);
                if (g_mm_devices.length >= 64) return;
            }
            // Brand-new discovered Mech-Mini board
            MechMiniDeviceRuntime nd;
            nd.uid64             = hdr.uid64;
            nd.uid_hex           = mmFormatUidHex(hdr.uid64);
            nd.adopted           = false;
            nd.slot_num          = 0;
            nd.io_ifindex        = rxIfIndex;
            nd.io_ifname         = rxTransport == MM_TRANSPORT_USB_COBS ? srcEndpoint : rxIfName;
            nd.reported_ip       = mcuReportedIp;
            nd.board_model       = fx.board_model;
            nd.board_name        = mmBoardModelName(fx.board_model);
            nd.transport         = rxTransport;
            nd.endpoint          = srcEndpoint;
            nd.udp_port          = (rxTransport == MM_TRANSPORT_ETHERNET_UDP && srcPort > 0) ? srcPort : MECH_MINI_UDP_PORT;
            nd.usb_fd            = usbFd;
            nd.fw_version        = fwStr;
            nd.mac_str           = macFormatted;
            nd.comm_lease_ms     = fx.comm_lease_ms >= MECH_MINI_MIN_LEASE_MS ? fx.comm_lease_ms : MECH_MINI_DEFAULT_LEASE_MS;
            nd.config_crc16      = fx.config_crc16;
            nd.status_flags      = fx.status_flags;
            nd.stepper_count     = fx.stepper_count;
            nd.last_seen_mono_ms   = nowMs;
            nd.last_eth_rx_mono_ms = (rxTransport == MM_TRANSPORT_ETHERNET_UDP) ? nowMs : 0;
            nd.last_usb_rx_mono_ms = (rxTransport == MM_TRANSPORT_USB_COBS) ? nowMs : 0;
            nd.usb_endpoint        = (rxTransport == MM_TRANSPORT_USB_COBS) ? srcEndpoint : "";
            nd.online              = true;
            nd.rx_ok_count         = 1;

            const(ubyte)* sPtr = pl.ptr + MechMiniHelloFixed.sizeof;
            for (size_t s = 0; s < fx.slot_count; s++) {
                MechMiniSlotDesc sd;
                memcpy(&sd, sPtr + s * MechMiniSlotDesc.sizeof, MechMiniSlotDesc.sizeof);
                nd.slots ~= MechMiniSlotInfo(sd.slot_index, sd.slot_type, sd.di_count, sd.do_count, sd.ai_count, sd.ao_count, mmFixedStrToString(sd.model_name[]));
            }

            const(ubyte)* cPtr = sPtr + slotsBytes;
            for (size_t c = 0; c < fx.channel_count; c++) {
                MechMiniChanDesc cd;
                memcpy(&cd, cPtr + c * MechMiniChanDesc.sizeof, MechMiniChanDesc.sizeof);
                MechMiniChannelRuntime ch;
                ch.chan_index = cd.chan_index;
                ch.slot_index = cd.slot_index;
                ch.sub_index  = cd.sub_index;
                ch.term_label = mmFixedStrToString(cd.term_label[]);
                ch.cap_mask   = cd.cap_mask;
                ch.mode       = cd.cur_mode;
                ch.flags      = cd.flags;
                ch.safe_val   = 0;
                ch.tag_name   = deriveChannelTagName(nd.slots, ch.slot_index, ch.sub_index, ch.term_label, ch.mode, ch.flags);
                nd.channels ~= ch;
            }
            if (nd.stepper_count > 0 && nd.channels.length >= 2) {
                nd.stepper_pul_chan = 0;
                nd.stepper_dir_chan = 1;
            }

            refreshMechMiniIpv4Cache(nd);
            g_mm_devices[hdr.uid64] = nd;
            existing = hdr.uid64 in g_mm_devices;
            if (rxTransport == MM_TRANSPORT_USB_COBS) rebuildClaimedUsbPathsLocked();
        } else {
            if (rxTransport == MM_TRANSPORT_USB_COBS) {
                existing.last_usb_rx_mono_ms = nowMs;
                if (srcEndpoint.length > 0 && existing.usb_endpoint != srcEndpoint) {
                    existing.usb_endpoint = srcEndpoint;
                    rebuildClaimedUsbPathsLocked();
                }
                if (usbFd >= 0) existing.usb_fd = usbFd;

                // Deterministic Dual-Transport Priority: always prefer ETHERNET_UDP whenever valid Ethernet frames
                // arrived within the last 2500 ms — never thrash transport/endpoint/lease on USB beacons!
                if (mmHasRecentEthRx(*existing, nowMs)) {
                    return;
                }
                bool switchedToUsb = (existing.transport != MM_TRANSPORT_USB_COBS || existing.endpoint != srcEndpoint);
                existing.transport  = MM_TRANSPORT_USB_COBS;
                existing.endpoint   = srcEndpoint;
                existing.io_ifname  = srcEndpoint;
                existing.io_ifindex = 0;
                if (existing.adopted && switchedToUsb) {
                    existing.db_sync_needed = true;
                }
            } else {
                bool promotedOrMovedNic = (existing.transport != MM_TRANSPORT_ETHERNET_UDP) ||
                                          (rxIfName.length > 0 && existing.io_ifname != rxIfName);
                existing.last_eth_rx_mono_ms = nowMs;
                existing.transport = MM_TRANSPORT_ETHERNET_UDP;
                if (srcPort > 0) existing.udp_port = srcPort;
                if (rxIfIndex > 0) existing.io_ifindex = rxIfIndex;
                if (rxIfName.length > 0) existing.io_ifname = rxIfName;
                existing.reported_ip = mcuReportedIp;
                if (g_mm_test_loopback_mode) {
                    existing.endpoint = "127.0.0.1";
                } else if (existing.assigned_ip.length > 0) {
                    existing.endpoint = existing.assigned_ip;
                } else if (mcuReportedIp.length > 0) {
                    existing.endpoint = mcuReportedIp;
                }
                if (existing.adopted && promotedOrMovedNic) {
                    existing.db_sync_needed = true;
                }
            }
            existing.fw_version    = fwStr;
            existing.mac_str       = macFormatted;
            ubyte mergedFlags      = fx.status_flags;
            if ((mergedFlags & MM_STATUS_LEASED) == 0) {
                existing.last_lease_mono_ms = 0;
            } else if (mmIsLeaseExpiredOnRead(*existing, nowMs)) {
                mergedFlags &= cast(ubyte)~MM_STATUS_LEASED;
                mergedFlags |= cast(ubyte)(MM_STATUS_SAFE_OFF_ACTIVE | MM_STATUS_WATCHDOG_TRIPPED);
                existing.last_lease_mono_ms = 0;
            }
            existing.status_flags  = mergedFlags;
            existing.config_crc16  = fx.config_crc16;
            existing.stepper_count = fx.stepper_count;
            refreshMechMiniIpv4Cache(*existing);
            noteValidAckRxLocked(*existing, nowMs, nowUs);
        }

        if (existing is null) return;

        // Coordinator Address & Stateless Reboot Recovery State Machine
        if (existing.adopted) {
            pushInputsToShmLocked(*existing);
            if (rxTransport == MM_TRANSPORT_ETHERNET_UDP && hasRxNic) {
                int slotNum = existing.slot_num > 0 ? existing.slot_num : 1;
                uint slotIpBe = computeSlotIpBe(rxNic, slotNum);
                string slotIpStr = mmFormatIpv4Be(slotIpBe);
                if (existing.assigned_ip != slotIpStr) {
                    existing.assigned_ip    = slotIpStr;
                    existing.db_sync_needed = true;
                }
                existing.endpoint = g_mm_test_loopback_mode ? "127.0.0.1" : slotIpStr;
                refreshMechMiniIpv4Cache(*existing);

                if (fx.ipv4_be != slotIpBe) {
                    // Board booted at provisional .180+ or staging .100+: assign deterministic Slot IP (.11..74) immediately!
                    if (existing.last_assign_mono_ms == 0 || (nowMs - existing.last_assign_mono_ms) >= 40) {
                        sendAssignIpToDeviceLocked(*existing, rxNic, slotIpBe, cast(ubyte)slotNum, existing.udp_port);
                    }
                    return;
                }
            }

            // Board is at its committed Slot IP (or USB COBS): push saved PIN_CONFIG if unconfigured or CRC mismatched!
            bool needsConfig = ((fx.status_flags & MM_STATUS_CONFIGURED) == 0) ||
                               (existing.expected_cfg_crc16 != 0 && fx.config_crc16 != existing.expected_cfg_crc16);
            if (needsConfig) {
                ubyte[MECH_MINI_MAX_RAW_FRAME] cfgFrame;
                size_t cLen = buildPinConfigFrameLocked(*existing, cfgFrame[]);
                if (cLen > 0 && sendRawFrameToDeviceLocked(*existing, cfgFrame[0 .. cLen])) {
                    existing.last_tx_mono_ms = nowMs;
                    existing.last_tx_mono_us = nowUs;
                    existing.awaiting_ack    = true;
                }
            }
        } else {
            // Unassigned board: refresh manifest & assign collision-free staging IP (.100..179) on Dedicated Local I/O
            existing.slots.length = 0;
            const(ubyte)* sPtr = pl.ptr + MechMiniHelloFixed.sizeof;
            for (size_t s = 0; s < fx.slot_count; s++) {
                MechMiniSlotDesc sd;
                memcpy(&sd, sPtr + s * MechMiniSlotDesc.sizeof, MechMiniSlotDesc.sizeof);
                existing.slots ~= MechMiniSlotInfo(sd.slot_index, sd.slot_type, sd.di_count, sd.do_count, sd.ai_count, sd.ao_count, mmFixedStrToString(sd.model_name[]));
            }
            if (rxTransport == MM_TRANSPORT_ETHERNET_UDP && hasRxNic) {
                uint stageIpBe = allocateStagingIpBeLocked(rxNic, existing.uid64);
                string stageIpStr = mmFormatIpv4Be(stageIpBe);
                existing.assigned_ip = stageIpStr;
                if (fx.ipv4_be != stageIpBe) {
                    if (existing.last_assign_mono_ms == 0 || (nowMs - existing.last_assign_mono_ms) >= 60) {
                        sendAssignIpToDeviceLocked(*existing, rxNic, stageIpBe, 0, existing.udp_port);
                    }
                } else if (!g_mm_test_loopback_mode) {
                    existing.endpoint = stageIpStr;
                }
                refreshMechMiniIpv4Cache(*existing);
                syncUdpRxCacheLocked();
            }
        }
        return;
    }

    auto devPtr = hdr.uid64 in g_mm_devices;
    if (devPtr is null) return;

    if (rxTransport == MM_TRANSPORT_USB_COBS) {
        devPtr.last_usb_rx_mono_ms = nowMs;
        if (srcEndpoint.length > 0 && devPtr.usb_endpoint != srcEndpoint) {
            devPtr.usb_endpoint = srcEndpoint;
            rebuildClaimedUsbPathsLocked();
        }
        if (usbFd >= 0) devPtr.usb_fd = usbFd;
        if (mmHasRecentEthRx(*devPtr, nowMs)) {
            return;
        }
        bool switchedUsb = (devPtr.transport != MM_TRANSPORT_USB_COBS || (srcEndpoint.length > 0 && devPtr.endpoint != srcEndpoint));
        devPtr.transport  = MM_TRANSPORT_USB_COBS;
        devPtr.io_ifindex = 0;
        if (srcEndpoint.length > 0) {
            devPtr.endpoint  = srcEndpoint;
            devPtr.io_ifname = srcEndpoint;
        }
        if (devPtr.adopted && switchedUsb) devPtr.db_sync_needed = true;
    } else {
        bool switchedEth = (devPtr.transport != MM_TRANSPORT_ETHERNET_UDP) ||
                           (rxIfName.length > 0 && devPtr.io_ifname != rxIfName);
        devPtr.last_eth_rx_mono_ms = nowMs;
        devPtr.transport = MM_TRANSPORT_ETHERNET_UDP;
        if (srcPort > 0) devPtr.udp_port = srcPort;
        if (rxIfIndex > 0) devPtr.io_ifindex = rxIfIndex;
        if (rxIfName.length > 0) devPtr.io_ifname = rxIfName;
        if (g_mm_test_loopback_mode) {
            devPtr.endpoint         = "127.0.0.1";
            devPtr.endpoint_ipv4_be = htonl(0x7F000001U);
        } else if (devPtr.assigned_ip.length > 0) {
            devPtr.endpoint         = devPtr.assigned_ip;
            devPtr.endpoint_ipv4_be = devPtr.assigned_ipv4_be != 0 ? devPtr.assigned_ipv4_be : mlParseIpv4Be(devPtr.assigned_ip);
        } else if (srcEndpoint.length > 0) {
            devPtr.endpoint         = srcEndpoint;
            devPtr.endpoint_ipv4_be = srcIpv4Be != 0 ? srcIpv4Be : mlParseIpv4Be(srcEndpoint);
        } else if (devPtr.endpoint.length == 0 && srcIpv4Be != 0) {
            devPtr.endpoint         = mmFormatIpv4Be(srcIpv4Be);
            devPtr.endpoint_ipv4_be = srcIpv4Be;
        }
        if (devPtr.adopted && switchedEth) devPtr.db_sync_needed = true;
    }
    devPtr.last_ack_mono_ms = nowMs;
    noteValidAckRxLocked(*devPtr, nowMs, nowUs);

    if (hdr.opcode == MM_OP_PIN_CONFIG_ACK && pl.length >= MechMiniPinConfigAck.sizeof) {
        MechMiniPinConfigAck ack;
        memcpy(&ack, pl.ptr, MechMiniPinConfigAck.sizeof);
        devPtr.config_crc16  = ack.config_crc16;
        devPtr.comm_lease_ms = ack.comm_lease_ms;
        devPtr.status_flags  = ack.status_flags;
        if ((ack.status_flags & MM_STATUS_LEASED) == 0) {
            devPtr.last_lease_mono_ms = 0;
        }
        pushInputsToShmLocked(*devPtr);
        return;
    }

    if (hdr.opcode == MM_OP_IO_EXCHANGE_ACK && pl.length >= MechMiniIoAckFixed.sizeof) {
        MechMiniIoAckFixed ack;
        memcpy(&ack, pl.ptr, MechMiniIoAckFixed.sizeof);
        devPtr.di_mask         = ack.di_mask;
        devPtr.do_actual_mask  = ack.do_actual_mask;
        devPtr.stepper_actual  = ack.stepper_actual;
        devPtr.stepper_vel_sps = ack.stepper_vel_sps;
        devPtr.status_flags    = ack.status_flags;
        devPtr.uptime_sec      = ack.uptime_sec;
        if ((ack.status_flags & MM_STATUS_LEASED) != 0) {
            devPtr.last_lease_mono_ms = (devPtr.last_io_tx_mono_ms > 0 && devPtr.last_io_tx_mono_ms <= nowMs)
                ? devPtr.last_io_tx_mono_ms
                : nowMs;
        } else {
            devPtr.last_lease_mono_ms = 0;
        }

        size_t maxAi = (pl.length - MechMiniIoAckFixed.sizeof) / MechMiniAiRead.sizeof;
        size_t aiCount = min(cast(size_t)ack.ai_count, maxAi);
        const(ubyte)* aiPtr = pl.ptr + MechMiniIoAckFixed.sizeof;
        for (size_t i = 0; i < aiCount; i++) {
            MechMiniAiRead ar;
            memcpy(&ar, aiPtr + i * MechMiniAiRead.sizeof, MechMiniAiRead.sizeof);
            foreach (ref ch; devPtr.channels) {
                if (ch.chan_index == ar.chan_index) {
                    if (!ch.forced) ch.live_val = cast(double)ar.raw_u16;
                    break;
                }
            }
        }
        pushInputsToShmLocked(*devPtr);
        return;
    }

    if (hdr.opcode == MM_OP_SAFE_OFF_ACK && pl.length >= MechMiniSafeOffAck.sizeof) {
        MechMiniSafeOffAck ack;
        memcpy(&ack, pl.ptr, MechMiniSafeOffAck.sizeof);
        devPtr.do_actual_mask     = ack.do_safe_mask;
        devPtr.status_flags      |= MM_STATUS_SAFE_OFF_ACTIVE;
        devPtr.status_flags      &= cast(ubyte)~MM_STATUS_LEASED;
        devPtr.last_lease_mono_ms = 0;
        pushInputsToShmLocked(*devPtr);
    }
}

private int extractRxPktInfoIfIndex(const(ubyte)* cbuf, size_t clen) pure nothrow @nogc {
    enum size_t cmsgAlign      = size_t.sizeof;
    enum size_t cmsgHdrAligned = (cmsghdr.sizeof + cmsgAlign - 1) & ~(cmsgAlign - 1);
    if (cbuf is null || clen < cmsgHdrAligned + LinuxInPktInfo.sizeof) return 0;
    size_t off = 0;
    while (off + cmsghdr.sizeof <= clen) {
        auto cm = cast(const(cmsghdr)*)(cbuf + off);
        if (cm.cmsg_len < cmsghdr.sizeof || off + cm.cmsg_len > clen) break;
        if (cm.cmsg_level == IPPROTO_IP &&
            cm.cmsg_type == LINUX_IP_PKTINFO &&
            cm.cmsg_len >= cmsgHdrAligned + LinuxInPktInfo.sizeof) {
            auto pkt = cast(const(LinuxInPktInfo)*)(cbuf + off + cmsgHdrAligned);
            return pkt.ipi_ifindex;
        }
        size_t step = (cm.cmsg_len + cmsgAlign - 1) & ~(cmsgAlign - 1);
        if (step == 0) break;
        off += step;
    }
    return 0;
}

/// Strictly port-isolated UDP ingress: drops any UDP frame whose IP_PKTINFO ipi_ifindex
/// is NOT configured as DEDICATED_LOCAL_IO!
/// F-18: Decoupled from g_mm_mutex so MechLink (:12077) cyclic RX/TX never contends on Mech-Mini USB/config locks.
private void drainUdpSocketDecoupled() {
    ensureMechMiniMutex();
    int fd = atomicLoad(g_shared_udp_fd);
    if (fd < 0) return;
    ubyte[1536] rxBuf;
    align(8) ubyte[128] cmsgBuf;

    synchronized (g_udp_rx_drain_mutex) {
        for (int iter = 0; iter < 64; iter++) {
            sockaddr_in src;
            int rxIfIdx = 0;
            ptrdiff_t n = 0;
            DedicatedIoNic rxNic;
            bool isDedicated = false;
            uint[128] mmIpsBe;
            size_t mmCnt = 0;

            synchronized (g_udp_rx_mutex) {
                fd = atomicLoad(g_shared_udp_fd);
                if (fd < 0) break;
                memset(&src, 0, src.sizeof);
                memset(cmsgBuf.ptr, 0, cmsgBuf.sizeof);

                iovec iov;
                iov.iov_base = rxBuf.ptr;
                iov.iov_len  = rxBuf.length;

                msghdr mh;
                memset(&mh, 0, mh.sizeof);
                mh.msg_name       = &src;
                mh.msg_namelen    = cast(socklen_t)src.sizeof;
                mh.msg_iov        = &iov;
                mh.msg_iovlen     = cast(typeof(mh.msg_iovlen))1;
                mh.msg_control    = cmsgBuf.ptr;
                mh.msg_controllen = cast(typeof(mh.msg_controllen))cmsgBuf.sizeof;

                n = recvmsg(fd, &mh, 0);
                if (n > 0) {
                    rxIfIdx = extractRxPktInfoIfIndex(cmsgBuf.ptr, cast(size_t)mh.msg_controllen);
                    for (size_t ni = 0; ni < g_udp_rx_nic_count; ni++) {
                        if (g_udp_rx_nics[ni].ifindex == rxIfIdx) {
                            rxNic = g_udp_rx_nics[ni];
                            isDedicated = true;
                            break;
                        }
                    }
                    if (isDedicated) {
                        mmCnt = g_udp_mm_ip_count;
                        if (mmCnt > mmIpsBe.length) mmCnt = mmIpsBe.length;
                        if (mmCnt > 0) memcpy(mmIpsBe.ptr, g_udp_mm_ips_be.ptr, mmCnt * uint.sizeof);
                    }
                }
            }
            if (n <= 0) break;

            const(ubyte)[] pktSlice = rxBuf[0 .. cast(size_t)n];
            if (!isDedicated) {
                // Hard port isolation: drop frames arriving on WAN_UPLINK, MACHINE_LAN, UNASSIGNED, or mech0!
                atomicOp!"+="(g_mm_dropped_non_io_pkts_atomic, 1UL);
                synchronized (g_mm_mutex) {
                    g_mm_dropped_non_io_pkts = atomicLoad(g_mm_dropped_non_io_pkts_atomic);
                    maybeRecordUnassignedPortBeaconLocked(rxIfIdx, pktSlice);
                }
                continue;
            }
            if (!atomicLoad(g_shared_test_loopback) && rxNic.host_ipv4_be != 0 && src.sin_addr.s_addr == rxNic.host_ipv4_be) {
                // Ignore host's own looped-back broadcast WHOAMI_REQ / ASSIGN_IP datagrams
                continue;
            }
            atomicOp!"+="(g_mm_udp_rx_pkts, 1UL);

            uint srcIpBe = src.sin_addr.s_addr;
            ushort port  = ntohs(src.sin_port);

            import hal.hal_port_sniffer : snifferTapUdp12077;
            snifferTapUdp12077(false, pktSlice, srcIpBe, port, rxNic.ifname);

            import hal.mechlink_proto : mlHasMagic;
            if (mlHasMagic(pktSlice)) {
                import hal.hal_mechlink : handleIncomingMechLinkUdpPacketFromWire;
                handleIncomingMechLinkUdpPacketFromWire(pktSlice, srcIpBe, port, rxNic, mmIpsBe[0 .. mmCnt]);
                continue;
            }

            synchronized (g_mm_mutex) {
                handleIncomingFrameLocked(
                    pktSlice,
                    MM_TRANSPORT_ETHERNET_UDP,
                    "",
                    port,
                    -1,
                    rxNic.ifindex,
                    rxNic.ifname,
                    srcIpBe
                );
            }
        }
    }
}

private void drainUsbStreamsLocked() {
    if (isMechMiniUsbPaused()) return;
    string[] toClose;
    ulong nowMs = mmNowMonoMs();
    ubyte[256] chunk;
    ubyte[MECH_MINI_MAX_RAW_FRAME] decoded;

    foreach (devPath, ref st; g_mm_usb_streams) {
        if (st.fd < 0) { toClose ~= devPath; continue; }
        for (int iter = 0; iter < 16; iter++) {
            auto n = posixRead(st.fd, chunk.ptr, chunk.length);
            if (n < 0) {
                int e = errno;
                if (e != EAGAIN && e != EWOULDBLOCK && e != EINTR) {
                    toClose ~= devPath;
                }
                break;
            }
            if (n == 0) break;
            for (ptrdiff_t i = 0; i < n; i++) {
                ubyte b = chunk[cast(size_t)i];
                if (b == 0x00) {
                    if (!st.overflow && st.rx_len > 0) {
                        size_t dLen = mmCobsDecode(st.rx_buf[0 .. st.rx_len], decoded[]);
                        if (dLen > 0) {
                            st.identified = true;
                            handleIncomingFrameLocked(decoded[0 .. dLen], MM_TRANSPORT_USB_COBS, devPath, 0, st.fd, 0, devPath);
                        } else {
                            foreach (uid, ref dev; g_mm_devices) {
                                if (dev.usb_endpoint == devPath || dev.endpoint == devPath) dev.crc_err_count++;
                            }
                        }
                    } else if (st.overflow) {
                        foreach (uid, ref dev; g_mm_devices) {
                            if (dev.usb_endpoint == devPath || dev.endpoint == devPath) dev.crc_err_count++;
                        }
                    }
                    st.rx_len = 0;
                    st.overflow = false;
                } else if (st.rx_len < st.rx_buf.length) {
                    st.rx_buf[st.rx_len++] = b;
                } else {
                    st.overflow = true;
                }
            }
        }
        if (!st.identified) {
            ulong ageMs = nowMs - st.opened_mono_ms;
            if ((st.probe_retries == 0 && ageMs >= 1500) ||
                (st.probe_retries == 1 && ageMs >= 3200) ||
                (st.probe_retries == 2 && ageMs >= 4800)) {
                st.probe_retries++;
                ubyte[32] reqRaw;
                size_t reqLen = mmBuildFrame(reqRaw[], MM_OP_WHOAMI_REQ, cast(ushort)(1 + st.probe_retries), 0, null, 0);
                ubyte[48] reqCobs;
                size_t cobsLen = mmCobsEncodeWithDelim(reqRaw[0 .. reqLen], reqCobs[]);
                if (cobsLen > 0) posixWrite(st.fd, reqCobs.ptr, cobsLen);
            } else if (ageMs > 6200) {
                bool isAdoptedUsbEndpoint = false;
                foreach (uid, ref dev; g_mm_devices) {
                    if (dev.adopted && (dev.usb_endpoint == devPath || dev.endpoint == devPath)) {
                        isAdoptedUsbEndpoint = true;
                        break;
                    }
                }
                if (!isAdoptedUsbEndpoint) {
                    g_mm_probed_unresponsive_inode[devPath] = st.inode;
                }
                toClose ~= devPath;
            }
        }
    }

    foreach (dp; toClose) {
        if (auto p = dp in g_mm_usb_streams) {
            if (p.fd >= 0) posixClose(p.fd);
            foreach (uid, ref dev; g_mm_devices) {
                if (dev.usb_fd == p.fd) dev.usb_fd = -1;
            }
            g_mm_usb_streams.remove(dp);
        }
    }
    if (toClose.length > 0) {
        rebuildClaimedUsbPathsLocked();
    }
}

/// F-18: Scans /dev/serial/by-id and opens CDC-ACM streams OUTSIDE g_mm_mutex so blocking serial
/// open()/tcsetattr()/ioctl() syscalls never stall cyclic backplane scans.
private void probeUsbByIdOnce(bool forceReprobe) {
    if (isMechMiniUsbPaused()) return;

    bool enabled = false;
    bool[string] openStreams;
    ulong[string] unresponsiveSnap;
    synchronized (g_mm_mutex) {
        enabled = g_mm_usb_probe_enabled;
        if (forceReprobe) {
            g_mm_probed_unresponsive_inode.clear();
        } else {
            foreach (k, v; g_mm_probed_unresponsive_inode) unresponsiveSnap[k] = v;
        }
        foreach (k, ref st; g_mm_usb_streams) {
            openStreams[k] = true;
        }
    }
    if (!enabled && !forceReprobe) return;
    if (!exists("/dev/serial/by-id") || !isDir("/dev/serial/by-id")) return;

    ubyte[32] reqRaw;
    size_t reqLen = mmBuildFrame(reqRaw[], MM_OP_WHOAMI_REQ, 1, 0, null, 0);
    ubyte[48] reqCobs;
    size_t cobsLen = mmCobsEncodeWithDelim(reqRaw[0 .. reqLen], reqCobs[]);
    if (cobsLen == 0) return;

    UsbSerialStream[] openedList;
    try {
        import hal.hal_serial_modbus : g_karbon_mcu_dev, evictGenericSerialPortPath;
        foreach (de; dirEntries("/dev/serial/by-id", SpanMode.shallow)) {
            if (isMechMiniUsbPaused()) break;
            string linkPath = de.name;
            string linkLower = baseName(linkPath).toLower();
            if (linkLower.indexOf("1fc9_00a3") >= 0 ||
                linkLower.indexOf("u-blox") >= 0 ||
                linkLower.indexOf("ublox") >= 0 ||
                linkLower.indexOf("sierra_wireless") >= 0) {
                continue;
            }
            string realDev = linkPath;
            try {
                string target = readLink(linkPath);
                realDev = buildNormalizedPath(dirName(linkPath), target);
            } catch (Exception) {}

            if (g_karbon_mcu_dev.length > 0 && realDev == g_karbon_mcu_dev) continue;
            if ((realDev in openStreams) !is null) continue;

            stat_t stBuf;
            if (stat(realDev.toStringz(), &stBuf) != 0) continue;
            ulong ino = cast(ulong)stBuf.st_ino;

            if (!forceReprobe) {
                if (auto prevIno = realDev in unresponsiveSnap) {
                    if (*prevIno == ino) continue;
                }
            }

            evictGenericSerialPortPath(realDev);
            int fd = openSafeUsbCobsPort(realDev);
            if (fd < 0) continue;
            posixWrite(fd, reqCobs.ptr, cobsLen);

            UsbSerialStream us;
            us.fd = fd;
            us.dev_path = realDev;
            us.inode = ino;
            us.opened_mono_ms = mmNowMonoMs();
            us.identified = false;
            openedList ~= us;
            openStreams[realDev] = true;
        }
    } catch (Exception) {}

    if (openedList.length > 0) {
        synchronized (g_mm_mutex) {
            bool addedAny = false;
            bool pausedNow = isMechMiniUsbPaused();
            foreach (ref us; openedList) {
                if (pausedNow || (us.dev_path in g_mm_usb_streams) !is null) {
                    if (us.fd >= 0) posixClose(us.fd);
                    continue;
                }
                g_mm_usb_streams[us.dev_path] = us;
                addedAny = true;
            }
            if (addedAny) {
                rebuildClaimedUsbPathsLocked();
            }
        }
    }
}

/// Strictly port-isolated discovery probe: sends WHOAMI_REQ (both Mech-Mini & MechLink v1)
/// ONLY out interfaces designated as DEDICATED_LOCAL_IO!
private void sendDedicatedIoWhoamiProbeLocked(ushort targetUdpPort = MECH_MINI_UDP_PORT) nothrow @nogc {
    if (g_mm_udp_fd < 0 || g_mm_dedicated_nics.length == 0) return;
    ubyte[32] reqMm;
    size_t nMm = mmBuildFrame(reqMm[], MM_OP_WHOAMI_REQ, 1, 0, null, 0);

    import hal.mechlink_proto : mlBuildFrame, ML_OP_WHOAMI_REQ;
    ubyte[32] reqMl;
    size_t nMl = mlBuildFrame(reqMl[], ML_OP_WHOAMI_REQ, 0, 0, null, 0);

    if (g_mm_test_loopback_mode) {
        if (targetUdpPort > 0 && targetUdpPort != g_mm_bound_port) {
            if (nMm > 0) sendUdpViaDedicatedNicLocked(g_mm_dedicated_nics[0], htonl(0x7F000001U), targetUdpPort, reqMm[0 .. nMm]);
            if (nMl > 0) sendUdpViaDedicatedNicLocked(g_mm_dedicated_nics[0], htonl(0x7F000001U), targetUdpPort, reqMl[0 .. nMl]);
        }
        return;
    }

    foreach (ref nic; g_mm_dedicated_nics) {
        if (nic.bcast_be != 0 && nic.bcast_be != 0xFFFFFFFFU) {
            if (nMm > 0) sendUdpViaDedicatedNicLocked(nic, nic.bcast_be, targetUdpPort, reqMm[0 .. nMm]);
            if (nMl > 0) sendUdpViaDedicatedNicLocked(nic, nic.bcast_be, targetUdpPort, reqMl[0 .. nMl]);
        }
        if (nMm > 0) sendUdpViaDedicatedNicLocked(nic, htonl(INADDR_BROADCAST), targetUdpPort, reqMm[0 .. nMm]);
        if (nMl > 0) sendUdpViaDedicatedNicLocked(nic, htonl(INADDR_BROADCAST), targetUdpPort, reqMl[0 .. nMl]);
    }
}

// =========================================================================
// 6B. BACKGROUND DISCOVERY THREAD + CYCLIC SCAN + EXPLICIT SAFE_OFF
// =========================================================================

ushort startMechMiniService(ushort bindPort = MECH_MINI_UDP_PORT, bool enableUsbProbe = false) {
    ensureMechMiniMutex();
    stopMechMiniService();

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;

    int fdFlags = fcntl(fd, F_GETFD, 0);
    if (fdFlags >= 0) fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, cast(socklen_t)one.sizeof);
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, cast(socklen_t)one.sizeof);
    setsockopt(fd, IPPROTO_IP, LINUX_IP_PKTINFO, &one, cast(socklen_t)one.sizeof);

    sockaddr_in addr;
    memset(&addr, 0, addr.sizeof);
    addr.sin_family      = AF_INET;
    addr.sin_port        = htons(bindPort);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);

    if (bind(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) != 0) {
        posixClose(fd);
        return 0;
    }

    sockaddr_in actual;
    socklen_t actualLen = cast(socklen_t)actual.sizeof;
    ushort actualPort = bindPort;
    if (getsockname(fd, cast(sockaddr*)&actual, &actualLen) == 0) {
        actualPort = ntohs(actual.sin_port);
    }

    synchronized (g_mm_mutex) {
        g_mm_udp_fd = fd;
        g_mm_bound_port = actualPort;
        atomicStore(g_shared_udp_fd, fd);
        atomicStore(g_shared_bound_port, actualPort);
        g_mm_usb_probe_enabled = enableUsbProbe;
    }
    refreshMechMiniDedicatedNics();
    atomicStore(g_mm_running, true);

    g_mm_thread = new Thread({
        ulong lastUsbScanMs      = 0;
        ulong lastUdpProbeMs     = mmNowMonoMs();
        ulong lastNicRefreshMs   = mmNowMonoMs();
        ulong lastFastRecoveryMs = 0;
        bool  prevUsbPaused      = false;
        while (atomicLoad(g_mm_running)) {
            int curUdp = atomicLoad(g_shared_udp_fd);
            if (curUdp >= 0) {
                pollfd pfd;
                pfd.fd = curUdp;
                pfd.events = POLLIN;
                poll(&pfd, 1, 20);
            } else {
                Thread.sleep(dur!"msecs"(20));
            }
            if (!atomicLoad(g_mm_running)) break;

            ulong nowMs = mmNowMonoMs();
            if ((nowMs - lastNicRefreshMs) >= 4000) {
                lastNicRefreshMs = nowMs;
                refreshMechMiniDedicatedNics();
            }

            drainSharedUdpSocketOnce(0);

            bool curUsbPaused = isMechMiniUsbPaused(nowMs);
            bool runUsbProbe = false;
            bool forceUsbReprobe = false;
            synchronized (g_mm_mutex) {
                drainUsbStreamsLocked();
                if (prevUsbPaused && !curUsbPaused && g_mm_usb_probe_enabled) {
                    lastUsbScanMs = nowMs;
                    runUsbProbe = true;
                    forceUsbReprobe = true;
                } else if (g_mm_usb_probe_enabled && (nowMs - lastUsbScanMs) >= 3000) {
                    lastUsbScanMs = nowMs;
                    runUsbProbe = true;
                }
                prevUsbPaused = curUsbPaused;
            }
            if (runUsbProbe) {
                probeUsbByIdOnce(forceUsbReprobe);
            }

            synchronized (g_mm_mutex) {

                if (!g_mm_test_loopback_mode && (nowMs - lastUdpProbeMs) >= 5000) {
                    lastUdpProbeMs = nowMs;
                    sendDedicatedIoWhoamiProbeLocked(g_mm_bound_port > 0 ? g_mm_bound_port : MECH_MINI_UDP_PORT);
                }

                // Refresh monotonic timestamp AFTER socket/USB drains so newly received frames never have last_seen_mono_ms > nowMs
                nowMs = mmNowMonoMs();

                bool anyAdoptedNeedsRecovery = false;
                ushort recoveryHintPort = g_mm_bound_port > 0 ? g_mm_bound_port : MECH_MINI_UDP_PORT;

                // Exchange timeout, comm-lease watchdog, dual-transport fallback, & <500ms stateless recovery check
                ulong[] staleUnadoptedUids;
                foreach (uid, ref dev; g_mm_devices) {
                    if (dev.transport == MM_TRANSPORT_ETHERNET_UDP && !mmHasRecentEthRx(dev, nowMs) &&
                        !isMechMiniUsbPaused(nowMs) && dev.usb_endpoint.length > 0 &&
                        ((dev.usb_endpoint in g_mm_usb_streams) !is null ||
                         (dev.last_usb_rx_mono_ms > 0 && nowMs >= dev.last_usb_rx_mono_ms && (nowMs - dev.last_usb_rx_mono_ms) <= 5000UL))) {
                        dev.transport  = MM_TRANSPORT_USB_COBS;
                        dev.endpoint   = dev.usb_endpoint;
                        dev.io_ifname  = dev.usb_endpoint;
                        dev.io_ifindex = 0;
                        if (dev.adopted) dev.db_sync_needed = true;
                    }
                    if (dev.awaiting_ack && dev.last_tx_mono_ms > 0 && nowMs > dev.last_tx_mono_ms) {
                        ulong ackBudgetMs = max(60UL, cast(ulong)min(cast(int)dev.comm_lease_ms, 150));
                        if ((nowMs - dev.last_tx_mono_ms) >= ackBudgetMs) {
                            dev.timeout_count++;
                            dev.awaiting_ack = false;
                        }
                    }
                    if (mmIsLeaseExpiredOnRead(dev, nowMs)) {
                        dev.status_flags &= cast(ubyte)~MM_STATUS_LEASED;
                        dev.status_flags |= cast(ubyte)(MM_STATUS_SAFE_OFF_ACTIVE | MM_STATUS_WATCHDOG_TRIPPED);
                        dev.last_lease_mono_ms = 0;
                        pushInputsToShmLocked(dev);
                    }
                    ulong staleLim = (dev.adopted && (dev.status_flags & MM_STATUS_LEASED) != 0)
                        ? max(1500UL, cast(ulong)dev.comm_lease_ms * 4UL)
                        : 3500UL;
                    if (dev.online && dev.last_seen_mono_ms > 0 && nowMs > dev.last_seen_mono_ms &&
                        (nowMs - dev.last_seen_mono_ms) > staleLim) {
                        dev.online = false;
                        if (dev.adopted) {
                            pushInputsToShmLocked(dev);
                        } else {
                            staleUnadoptedUids ~= uid;
                        }
                    } else if (!dev.adopted && !dev.online) {
                        staleUnadoptedUids ~= uid;
                    }
                    if (dev.adopted && dev.transport == MM_TRANSPORT_ETHERNET_UDP &&
                        (!dev.online || (dev.status_flags & MM_STATUS_CONFIGURED) == 0 ||
                         (dev.assigned_ip.length > 0 && dev.reported_ip.length > 0 && dev.reported_ip != dev.assigned_ip))) {
                        anyAdoptedNeedsRecovery = true;
                        if (dev.udp_port > 0) recoveryHintPort = dev.udp_port;
                    }
                }
                foreach (deadUid; staleUnadoptedUids) {
                    g_mm_devices.remove(deadUid);
                }

                if (anyAdoptedNeedsRecovery && (nowMs - lastFastRecoveryMs) >= 100) {
                    lastFastRecoveryMs = nowMs;
                    sendDedicatedIoWhoamiProbeLocked(g_mm_test_loopback_mode ? recoveryHintPort : MECH_MINI_UDP_PORT);
                }
            }
            {
                import hal.hal_mechlink : mechLinkMaintenanceTick, flushPendingMechLinkDbSync;
                ushort bp = atomicLoad(g_shared_bound_port);
                mechLinkMaintenanceTick(mmNowMonoMs(), bp > 0 ? bp : MECH_MINI_UDP_PORT);
                flushPendingMechLinkDbSync(null);
            }
            flushPendingMechMiniDbSync(null);
        }
    });
    g_mm_thread.isDaemon = true;
    g_mm_thread.start();

    if (!g_mm_test_loopback_mode || enableUsbProbe) {
        triggerMechMiniDiscoveryProbe(enableUsbProbe);
    }
    return actualPort;
}

void stopMechMiniService() {
    ensureMechMiniMutex();
    atomicStore(g_mm_running, false);
    if (g_mm_thread !is null) {
        try { g_mm_thread.join(false); } catch (Throwable) {}
        g_mm_thread = null;
    }
    synchronized (g_mm_mutex) {
        synchronized (g_udp_rx_mutex) {
            atomicStore(g_shared_udp_fd, -1);
            atomicStore(g_shared_bound_port, cast(ushort)0);
        }
        if (g_mm_udp_fd >= 0) {
            posixClose(g_mm_udp_fd);
            g_mm_udp_fd = -1;
        }
        g_mm_bound_port = 0;
        foreach (dp, ref st; g_mm_usb_streams) {
            if (st.fd >= 0) posixClose(st.fd);
        }
        g_mm_usb_streams.clear();
        foreach (uid, ref dev; g_mm_devices) {
            dev.usb_fd = -1;
        }
        rebuildClaimedUsbPathsLocked();
    }
}

void triggerMechMiniDiscoveryProbe(bool forceUsbReprobe = false, ushort targetUdpPort = MECH_MINI_UDP_PORT) {
    ensureMechMiniMutex();
    refreshMechMiniDedicatedNics();
    synchronized (g_mm_mutex) {
        sendDedicatedIoWhoamiProbeLocked(targetUdpPort);
    }
    if (forceUsbReprobe) {
        probeUsbByIdOnce(true);
    }
}

/// Immediately assert SAFE_OFF across all adopted Mech-Mini boards (PLC pause / fault / safe-mode / shutdown).
void mechMiniForceSafeOffAll(string reason = "HOST_SAFE_OFF") {
    cast(void)reason;
    ensureMechMiniMutex();
    bool sentAny = false;
    synchronized (g_mm_mutex) {
        ubyte[32] frame;
        foreach (uid, ref dev; g_mm_devices) {
            if (!dev.adopted) continue;
            dev.tx_seq++;
            size_t n = mmBuildFrame(frame[], MM_OP_SAFE_OFF, dev.tx_seq, dev.uid64, null, 0);
            if (n > 0) {
                if (sendRawFrameToDeviceLocked(dev, frame[0 .. n])) sentAny = true;
                dev.safe_off_sent = true;
            }
            // Reset non-forced DO/AO/PWM slots in SHM to configured safe state
            if (g_mech_shm !is null) {
                foreach (ref ch; dev.channels) {
                    if (ch.forced || ch.shm_slot < 0) continue;
                    if (ch.mode == MM_MODE_DO) {
                        mech_gvl_set_bool_slot(ch.shm_slot, ch.safe_val != 0 ? 1 : 0);
                    } else if (ch.mode == MM_MODE_AO || ch.mode == MM_MODE_PWM_OUT) {
                        mech_gvl_set_int_slot(ch.shm_slot, cast(long)ch.safe_val);
                    }
                }
                if (dev.slot_axis_enable >= 0) {
                    mech_gvl_set_bool_slot(dev.slot_axis_enable, 0);
                }
            }
        }
    }
    if (sentAny) {
        drainSharedUdpSocketOnce(5);
    }
    synchronized (g_mm_mutex) {
        drainUsbStreamsLocked();
    }
}

/// Cyclic backplane exchange for all adopted Mech-Mini slots (called every scan from mech_hal_sync_io).
void mechMiniCyclicScan() {
    ensureMechMiniMutex();
    if (atomicLoad(g_shared_udp_fd) < 0 && g_mm_usb_streams.length == 0) return;

    drainSharedUdpSocketOnce(0);

    bool effectiveRun = (g_cyclic_enabled && !g_safe_mode);
    bool sentAnyUdp = false;

    synchronized (g_mm_mutex) {
        if (g_mm_devices.length == 0 && g_mm_usb_streams.length == 0) return;
        drainUsbStreamsLocked();

        ulong nowMs = mmNowMonoMs();

        foreach (uid, ref dev; g_mm_devices) {
            if (!dev.adopted) continue;

            if (dev.transport == MM_TRANSPORT_ETHERNET_UDP && !mmHasRecentEthRx(dev, nowMs) &&
                !isMechMiniUsbPaused(nowMs) && dev.usb_endpoint.length > 0 &&
                ((dev.usb_endpoint in g_mm_usb_streams) !is null ||
                 (dev.last_usb_rx_mono_ms > 0 && nowMs >= dev.last_usb_rx_mono_ms && (nowMs - dev.last_usb_rx_mono_ms) <= 5000UL))) {
                dev.transport      = MM_TRANSPORT_USB_COBS;
                dev.endpoint       = dev.usb_endpoint;
                dev.io_ifname      = dev.usb_endpoint;
                dev.io_ifindex     = 0;
                dev.db_sync_needed = true;
            }

            bool ipPendingOnEth = (dev.transport == MM_TRANSPORT_ETHERNET_UDP &&
                                   dev.assigned_ip.length > 0 &&
                                   dev.reported_ip.length > 0 &&
                                   dev.reported_ip != dev.assigned_ip);

            // Stateless Reboot / Promotion Guard: never energize outputs before Slot IP + PIN_CONFIG are confirmed!
            if ((dev.status_flags & MM_STATUS_CONFIGURED) == 0 || ipPendingOnEth) {
                if (dev.transport == MM_TRANSPORT_ETHERNET_UDP) {
                    DedicatedIoNic nic;
                    if (!findDedicatedNicForDeviceLocked(dev, nic)) continue;
                    int slotNum = dev.slot_num > 0 ? dev.slot_num : 1;
                    uint slotIpBe = computeSlotIpBe(nic, slotNum);
                    string slotIpStr = mmFormatIpv4Be(slotIpBe);
                    dev.assigned_ip = slotIpStr;
                    dev.endpoint    = g_mm_test_loopback_mode ? "127.0.0.1" : slotIpStr;
                    if (dev.reported_ip.length > 0 && dev.reported_ip != slotIpStr) {
                        if ((nowMs - dev.last_assign_mono_ms) >= 40) {
                            if (sendAssignIpToDeviceLocked(dev, nic, slotIpBe, cast(ubyte)slotNum, dev.udp_port)) {
                                sentAnyUdp = true;
                            }
                        }
                        continue;
                    }
                }
                if (dev.online && (nowMs - dev.last_tx_mono_ms) >= 40) {
                    ubyte[MECH_MINI_MAX_RAW_FRAME] cfgFrame;
                    size_t cfgLen = buildPinConfigFrameLocked(dev, cfgFrame[]);
                    if (cfgLen > 0 && sendRawFrameToDeviceLocked(dev, cfgFrame[0 .. cfgLen])) {
                        dev.last_tx_mono_ms = nowMs;
                        dev.last_tx_mono_us = mmNowMonoUs();
                        dev.awaiting_ack    = true;
                        if (dev.transport == MM_TRANSPORT_ETHERNET_UDP) sentAnyUdp = true;
                    }
                }
                continue;
            }

            bool hasForcedOutput = false;
            foreach (ref ch; dev.channels) {
                if (ch.forced && (ch.mode == MM_MODE_DO || ch.mode == MM_MODE_AO || ch.mode == MM_MODE_PWM_OUT)) {
                    hasForcedOutput = true;
                    break;
                }
            }

            import runtime.sim_backplane : isSimModeActive;
            bool simActive = isSimModeActive(g_mech_shm);

            if (simActive || g_safe_mode || (!effectiveRun && !hasForcedOutput && g_safe_outputs_on_pause)) {
                if (!dev.safe_off_sent) {
                    ubyte[32] sf;
                    dev.tx_seq++;
                    size_t sn = mmBuildFrame(sf[], MM_OP_SAFE_OFF, dev.tx_seq, dev.uid64, null, 0);
                    if (sn > 0 && sendRawFrameToDeviceLocked(dev, sf[0 .. sn])) {
                        dev.safe_off_sent = true;
                        if (dev.transport == MM_TRANSPORT_ETHERNET_UDP) sentAnyUdp = true;
                    }
                }
                continue;
            }

            dev.safe_off_sent = false;

            ulong doMask = 0;
            MechMiniAoWrite[32] aoItems;
            ubyte aoCount = 0;

            foreach (ref ch; dev.channels) {
                if (ch.mode == MM_MODE_DO) {
                    bool outOn = false;
                    if (ch.forced) {
                        outOn = (ch.forced_val != 0.0);
                    } else if (effectiveRun && g_mech_shm !is null && ch.shm_slot >= 0) {
                        outOn = (mech_gvl_get_bool_slot(ch.shm_slot) != 0);
                    } else {
                        outOn = (ch.safe_val != 0);
                    }
                    if (outOn) doMask |= (1UL << ch.chan_index);
                } else if ((ch.mode == MM_MODE_AO || ch.mode == MM_MODE_PWM_OUT) && aoCount < 32) {
                    long rawVal = cast(long)ch.safe_val;
                    if (ch.forced) {
                        rawVal = cast(long)ch.forced_val;
                    } else if (effectiveRun && g_mech_shm !is null && ch.shm_slot >= 0) {
                        rawVal = mech_gvl_get_int_slot(ch.shm_slot);
                    }
                    if (rawVal < 0) rawVal = 0;
                    if (rawVal > 65535) rawVal = 65535;
                    aoItems[aoCount] = MechMiniAoWrite(ch.chan_index, ch.mode, cast(ushort)rawVal);
                    aoCount++;
                }
            }

            MechMiniIoReqFixed req;
            req.do_mask            = doMask;
            req.comm_lease_ms      = dev.comm_lease_ms;
            req.ao_count           = aoCount;
            req.stepper_target     = 0;
            req.stepper_max_hz     = 5000;
            req.stepper_accel_sps2 = 20000;
            req.stepper_cmd_flags  = 0;

            if (dev.stepper_count > 0 && effectiveRun && g_mech_shm !is null) {
                bool en = (dev.slot_axis_enable >= 0) && (mech_gvl_get_bool_slot(dev.slot_axis_enable) != 0);
                bool zeroCmd = (dev.slot_axis_zero_cmd >= 0) && (mech_gvl_get_bool_slot(dev.slot_axis_zero_cmd) != 0);
                if (zeroCmd && dev.slot_axis_zero_cmd >= 0) {
                    req.stepper_cmd_flags |= MM_STEP_CMD_ZERO_HOME;
                    mech_gvl_set_bool_slot(dev.slot_axis_zero_cmd, 0);
                }
                if (en) {
                    req.stepper_cmd_flags |= MM_STEP_CMD_ENABLE;
                    if (dev.slot_axis_target_steps >= 0) {
                        req.stepper_target = cast(int)mech_gvl_get_int_slot(dev.slot_axis_target_steps);
                    }
                    if (dev.slot_axis_max_hz >= 0) {
                        long hz = mech_gvl_get_int_slot(dev.slot_axis_max_hz);
                        if (hz > 0) req.stepper_max_hz = cast(uint)hz;
                    }
                    if (dev.slot_axis_accel >= 0) {
                        long acc = mech_gvl_get_int_slot(dev.slot_axis_accel);
                        if (acc > 0) req.stepper_accel_sps2 = cast(uint)acc;
                    }
                }
            }

            ubyte[MechMiniIoReqFixed.sizeof + 32 * MechMiniAoWrite.sizeof] plBuf;
            memcpy(plBuf.ptr, &req, MechMiniIoReqFixed.sizeof);
            size_t plLen = MechMiniIoReqFixed.sizeof;
            if (aoCount > 0) {
                size_t aoBytes = cast(size_t)aoCount * MechMiniAoWrite.sizeof;
                memcpy(plBuf.ptr + plLen, aoItems.ptr, aoBytes);
                plLen += aoBytes;
            }

            ubyte[MECH_MINI_MAX_RAW_FRAME] txFrame;
            dev.tx_seq++;
            size_t txLen = mmBuildFrame(txFrame[], MM_OP_IO_EXCHANGE, dev.tx_seq, dev.uid64, plBuf.ptr, cast(ushort)plLen);
            if (txLen > 0) {
                if (dev.awaiting_ack && dev.last_tx_mono_ms > 0) {
                    ulong ackBudgetMs = max(50UL, cast(ulong)min(cast(int)dev.comm_lease_ms, 150));
                    if ((nowMs - dev.last_tx_mono_ms) >= ackBudgetMs) {
                        dev.timeout_count++;
                        dev.awaiting_ack = false;
                    }
                }
                ulong sendUs = mmNowMonoUs();
                if (sendRawFrameToDeviceLocked(dev, txFrame[0 .. txLen])) {
                    dev.last_tx_mono_ms    = nowMs;
                    dev.last_tx_mono_us    = sendUs;
                    dev.last_io_tx_mono_ms = nowMs;
                    dev.awaiting_ack       = true;
                    if (dev.transport == MM_TRANSPORT_ETHERNET_UDP) sentAnyUdp = true;
                }
            }
        }

        drainUsbStreamsLocked();
    }

    if (sentAnyUdp) {
        drainSharedUdpSocketOnce(5);
    }
}

// =========================================================================
// 7. DEDICATED LOCAL I/O SLOT ASSIGNMENT, REPLACEMENT, & PIN_CONFIG API
// =========================================================================

private void persistCommittedDeviceAndChannelsToDb(sqlite3* db, ref MechMiniDeviceRuntime snapshot) {
    if (db is null) return;
    ensureMechMiniTablesOnDb(db);

    JSONValue[] slotsArr;
    foreach (ref sl; snapshot.slots) {
        JSONValue sj = parseJSON("{}");
        sj["slot_index"] = JSONValue(cast(long)sl.slot_index);
        sj["slot_type"]  = JSONValue(cast(long)sl.slot_type);
        sj["di_count"]   = JSONValue(cast(long)sl.di_count);
        sj["do_count"]   = JSONValue(cast(long)sl.do_count);
        sj["ai_count"]   = JSONValue(cast(long)sl.ai_count);
        sj["ao_count"]   = JSONValue(cast(long)sl.ao_count);
        sj["model_name"] = JSONValue(sl.model_name);
        slotsArr ~= sj;
    }
    string slotsJson = JSONValue(slotsArr).toString();

    sqlite3_stmt* dStmt = null;
    enum string dSql = `INSERT INTO mech_mini_devices
        (uid_hex, alias_name, family_name, slot_num, io_ifname, assigned_ip,
         board_model, board_name, transport, endpoint, port, static_endpoint,
         fw_version, comm_lease_ms, stepper_enable, stepper_pul_chan, stepper_dir_chan, stepper_count, slots_json, adopted_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 0, ?12, ?13, ?14, ?15, ?16, ?17, ?18, datetime('now'))
        ON CONFLICT(uid_hex) DO UPDATE SET
            alias_name = excluded.alias_name,
            family_name = excluded.family_name,
            slot_num = excluded.slot_num,
            io_ifname = excluded.io_ifname,
            assigned_ip = excluded.assigned_ip,
            transport = excluded.transport,
            endpoint = excluded.endpoint,
            port = excluded.port,
            static_endpoint = excluded.static_endpoint,
            fw_version = excluded.fw_version,
            comm_lease_ms = excluded.comm_lease_ms,
            stepper_enable = excluded.stepper_enable,
            stepper_pul_chan = excluded.stepper_pul_chan,
            stepper_dir_chan = excluded.stepper_dir_chan,
            stepper_count = excluded.stepper_count,
            slots_json = excluded.slots_json;`;
    if (sqlite3_prepare_v2(db, dSql.toStringz(), -1, &dStmt, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(dStmt);
        sqlite3_bind_text(dStmt, 1, snapshot.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(dStmt, 2, snapshot.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(dStmt, 3, snapshot.family_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(dStmt, 4, snapshot.slot_num);
        sqlite3_bind_text(dStmt, 5, snapshot.io_ifname.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(dStmt, 6, snapshot.assigned_ip.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(dStmt, 7, snapshot.board_model);
        sqlite3_bind_text(dStmt, 8, snapshot.board_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(dStmt, 9, snapshot.transport);
        sqlite3_bind_text(dStmt, 10, snapshot.endpoint.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(dStmt, 11, snapshot.udp_port);
        sqlite3_bind_text(dStmt, 12, snapshot.fw_version.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(dStmt, 13, snapshot.comm_lease_ms);
        sqlite3_bind_int(dStmt, 14, snapshot.stepper_enable ? 1 : 0);
        sqlite3_bind_int(dStmt, 15, snapshot.stepper_pul_chan);
        sqlite3_bind_int(dStmt, 16, snapshot.stepper_dir_chan);
        sqlite3_bind_int(dStmt, 17, snapshot.stepper_count);
        sqlite3_bind_text(dStmt, 18, slotsJson.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(dStmt);
    }

    foreach (ref ch; snapshot.channels) {
        sqlite3_stmt* cStmt = null;
        enum string cSql = `INSERT INTO hal_channels
            (uid_hex, alias_name, chan_index, slot_index, sub_index, term_label, tag_name, tag_alias, cap_mask, mode, flags, safe_val, forced, forced_val)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
            ON CONFLICT(uid_hex, chan_index) DO UPDATE SET
                alias_name = excluded.alias_name,
                tag_name = excluded.tag_name,
                tag_alias = excluded.tag_alias,
                mode = excluded.mode,
                safe_val = excluded.safe_val,
                forced = excluded.forced,
                forced_val = excluded.forced_val;`;
        if (sqlite3_prepare_v2(db, cSql.toStringz(), -1, &cStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(cStmt);
            sqlite3_bind_text(cStmt, 1, snapshot.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(cStmt, 2, snapshot.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(cStmt, 3, ch.chan_index);
            sqlite3_bind_int(cStmt, 4, ch.slot_index);
            sqlite3_bind_int(cStmt, 5, ch.sub_index);
            sqlite3_bind_text(cStmt, 6, ch.term_label.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(cStmt, 7, ch.tag_name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(cStmt, 8, ch.cap_mask);
            sqlite3_bind_int(cStmt, 9, ch.mode);
            sqlite3_bind_int(cStmt, 10, ch.flags);
            sqlite3_bind_int(cStmt, 11, ch.safe_val);
            sqlite3_bind_int(cStmt, 12, ch.forced ? 1 : 0);
            sqlite3_bind_double(cStmt, 13, ch.forced_val);
            sqlite3_step(cStmt);
        }
    }
    upsertSysDeviceMirrorOnDb(db, snapshot);
}

void flushPendingMechMiniDbSync(sqlite3* dbOverride = null) nothrow {
    ensureMechMiniMutex();
    try {
        MechMiniDeviceRuntime[] snaps;
        synchronized (g_mm_mutex) {
            foreach (uid, ref dev; g_mm_devices) {
                if (dev.adopted && dev.db_sync_needed) {
                    dev.db_sync_needed = false;
                    snaps ~= cloneMechMiniDeviceLocked(dev);
                }
            }
        }
        if (snaps.length == 0) return;
        sqlite3* targetDb = dbOverride !is null ? dbOverride : g_db;
        if (targetDb is null) return;
        if (dbOverride !is null || g_db_mutex is null) {
            foreach (ref s; snaps) persistCommittedDeviceAndChannelsToDb(targetDb, s);
        } else {
            synchronized (g_db_mutex) {
                foreach (ref s; snaps) persistCommittedDeviceAndChannelsToDb(targetDb, s);
            }
        }
    } catch (Throwable) {}
}

private void pushSlotAssignmentAndPinConfig(ulong uid) {
    bool sentAssignUdp = false;
    synchronized (g_mm_mutex) {
        auto devPtr = uid in g_mm_devices;
        if (devPtr is null) return;
        pushInputsToShmLocked(*devPtr);
        if (devPtr.transport == MM_TRANSPORT_ETHERNET_UDP) {
            DedicatedIoNic nic;
            if (findDedicatedNicForDeviceLocked(*devPtr, nic)) {
                int slotNum = devPtr.slot_num > 0 ? devPtr.slot_num : 1;
                uint slotIpBe = computeSlotIpBe(nic, slotNum);
                string slotIpStr = mmFormatIpv4Be(slotIpBe);
                devPtr.assigned_ip = slotIpStr;
                if (!g_mm_test_loopback_mode) devPtr.endpoint = slotIpStr;
                refreshMechMiniIpv4Cache(*devPtr);
                syncUdpRxCacheLocked();

                if (devPtr.reported_ip != slotIpStr) {
                    sentAssignUdp = sendAssignIpToDeviceLocked(*devPtr, nic, slotIpBe, cast(ubyte)slotNum, devPtr.udp_port);
                }
            }
        }
    }
    if (sentAssignUdp) {
        drainSharedUdpSocketOnce(25);
    }

    // Ensure PIN_CONFIG is pushed & acknowledged so cyclic IO_EXCHANGE starts immediately
    bool sentCfgUdp = false;
    bool sentCfgUsb = false;
    synchronized (g_mm_mutex) {
        auto devPtr = uid in g_mm_devices;
        if (devPtr is null) return;
        if ((devPtr.status_flags & MM_STATUS_CONFIGURED) == 0 || devPtr.config_crc16 != devPtr.expected_cfg_crc16 || devPtr.expected_cfg_crc16 == 0) {
            ubyte[MECH_MINI_MAX_RAW_FRAME] cfgBuf;
            size_t cfgLen = buildPinConfigFrameLocked(*devPtr, cfgBuf[]);
            if (cfgLen > 0) {
                ulong sendUs = mmNowMonoUs();
                if (sendRawFrameToDeviceLocked(*devPtr, cfgBuf[0 .. cfgLen])) {
                    devPtr.last_tx_mono_ms = mmNowMonoMs();
                    devPtr.last_tx_mono_us = sendUs;
                    devPtr.awaiting_ack    = true;
                    if (devPtr.transport == MM_TRANSPORT_ETHERNET_UDP) sentCfgUdp = true;
                    else sentCfgUsb = true;
                }
            }
        }
    }
    if (sentCfgUdp) {
        drainSharedUdpSocketOnce(25);
    } else if (sentCfgUsb) {
        Thread.sleep(dur!"msecs"(5));
        synchronized (g_mm_mutex) {
            drainUsbStreamsLocked();
        }
    }
}

/// Assigns a discovered Mech-Mini board on Dedicated Local I/O (or USB) to a deterministic DIN-Rail Slot (1..64).
bool adoptMechMiniDevice(
    sqlite3* db,
    string uidHexRaw,
    string aliasRaw,
    out string errOut,
    int requestedSlotNum = 0
) {
    errOut = "";
    ensureMechMiniMutex();
    refreshMechMiniDedicatedNics();
    if (db is null) db = g_db;

    ulong uid = 0;
    if (!mmParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid 64-bit Mech-Mini UID hex.";
        return false;
    }

    string aliasClean = sanitizeMechMiniAlias(aliasRaw);
    if (aliasClean.length == 0) {
        errOut = "Slot alias must contain at least one letter or digit (e.g., saw_cell).";
        return false;
    }
    string famName = aliasClean.toUpper();

    MechMiniDeviceRuntime snapshot;
    synchronized (g_mm_mutex) {
        auto p = uid in g_mm_devices;
        if (p is null) {
            errOut = "Mech-Mini UID " ~ mmFormatUidHex(uid) ~ " not found in discovered list.";
            return false;
        }
        if (!p.adopted && !p.online) {
            g_mm_devices.remove(uid);
            errOut = "Mech-Mini UID " ~ mmFormatUidHex(uid) ~ " is offline and no longer reachable.";
            return false;
        }
        foreach (otherUid, ref otherDev; g_mm_devices) {
            if (otherUid != uid && otherDev.adopted && otherDev.alias_name == aliasClean) {
                errOut = "Alias '" ~ aliasClean ~ "' is already assigned to Slot " ~ to!string(otherDev.slot_num) ~ ".";
                return false;
            }
            if (requestedSlotNum > 0 && otherUid != uid && otherDev.adopted && otherDev.slot_num == requestedSlotNum) {
                errOut = "Slot " ~ to!string(requestedSlotNum) ~ " is already occupied by '" ~ otherDev.alias_name ~ "'.";
                return false;
            }
        }

        {
            import hal.hal_mechlink : isMechLinkIpOrSlotTaken;
            if (isMechLinkIpOrSlotTaken(0, "", aliasClean)) {
                errOut = "Alias '" ~ aliasClean ~ "' is already assigned to a MechLink rack.";
                return false;
            }
            if (requestedSlotNum > 0 && isMechLinkIpOrSlotTaken(requestedSlotNum, "", "")) {
                errOut = "Slot " ~ to!string(requestedSlotNum) ~ " is already occupied by a MechLink rack.";
                return false;
            }
        }

        int chosenSlot = requestedSlotNum;
        if (chosenSlot <= 0) {
            chosenSlot = (p.adopted && p.slot_num > 0) ? p.slot_num : 0;
        }
        if (chosenSlot <= 0) {
            import hal.hal_mechlink : isMechLinkIpOrSlotTaken;
            bool[int] occupied;
            foreach (otherUid, ref otherDev; g_mm_devices) {
                if (otherUid != uid && otherDev.adopted && otherDev.slot_num > 0) {
                    occupied[otherDev.slot_num] = true;
                }
            }
            for (int s = 1; s <= 64; s++) {
                if ((s in occupied) is null && !isMechLinkIpOrSlotTaken(s, "", "")) {
                    chosenSlot = s;
                    break;
                }
            }
            if (chosenSlot <= 0) chosenSlot = 1;
        }

        if (p.transport == MM_TRANSPORT_ETHERNET_UDP) {
            DedicatedIoNic nic;
            if (!findDedicatedNicForDeviceLocked(*p, nic)) {
                errOut = "No Ethernet port is configured as Dedicated Local I/O.";
                return false;
            }
            uint slotIpBe = computeSlotIpBe(nic, chosenSlot);
            p.assigned_ip = mmFormatIpv4Be(slotIpBe);
            p.io_ifname   = nic.ifname;
            p.io_ifindex  = nic.ifindex;
            p.endpoint    = g_mm_test_loopback_mode ? "127.0.0.1" : p.assigned_ip;
        } else {
            p.assigned_ip = "";
            if (p.io_ifname.length == 0) p.io_ifname = p.endpoint;
        }

        p.adopted         = true;
        p.slot_num        = chosenSlot;
        p.alias_name      = aliasClean;
        p.family_name     = famName;
        p.static_endpoint = false;
        if (p.stepper_count > 0) {
            p.stepper_enable = true;
        }
        bool[string] usedTags;
        foreach (ref ch; p.channels) {
            if (ch.tag_name.length == 0) {
                ch.tag_name = deriveChannelTagName(p.slots, ch.slot_index, ch.sub_index, ch.term_label, ch.mode, ch.flags);
            }
            string baseTag = ch.tag_name;
            int dupSeq = 2;
            while ((ch.tag_name in usedTags) !is null) {
                ch.tag_name = format("%s_%d", baseTag, dupSeq++);
            }
            usedTags[ch.tag_name] = true;
        }
        refreshMechMiniIpv4Cache(*p);
        snapshot = cloneMechMiniDeviceLocked(*p);
    }

    if (db !is null) {
        ensureMechMiniTablesOnDb(db);
        bindAdoptedDeviceShmTags(db, snapshot);
        persistCommittedDeviceAndChannelsToDb(db, snapshot);
    } else {
        bindAdoptedDeviceShmTags(null, snapshot);
    }

    synchronized (g_mm_mutex) {
        // F-19: Preserve all live runtime counters, USB fd, timestamps, and channel live_vals accumulated during SQLite write
        if (auto livePtr = uid in g_mm_devices) {
            mergeLiveMechMiniRuntimeFieldsLocked(snapshot, *livePtr);
        } else {
            refreshMechMiniIpv4Cache(snapshot);
        }
        g_mm_devices[uid] = snapshot;
        syncUdpRxCacheLocked();
    }
    pushSlotAssignmentAndPinConfig(uid);
    {
        import runtime.sdk_codegen : generateMechSdkFiles;
        generateMechSdkFiles(true);
    }
    return true;
}

/// 1-Click Hardware Replacement: rebinds an existing committed Slot (preserving slot_num, alias_name,
/// custom tag_alias / GVL tag bindings, pin modes, and safe values) onto a newly discovered board of the same family.
bool replaceMechMiniSlot(
    sqlite3* db,
    int slotNum,
    string oldUidHexRaw,
    string newUidHexRaw,
    out string errOut
) {
    errOut = "";
    ensureMechMiniMutex();
    refreshMechMiniDedicatedNics();
    if (db is null) db = g_db;

    ulong newUid = 0;
    if (!mmParseUidHex(newUidHexRaw, newUid)) {
        errOut = "Invalid replacement Mech-Mini UID hex.";
        return false;
    }
    ulong explicitOldUid = 0;
    if (oldUidHexRaw.strip().length > 0) {
        mmParseUidHex(oldUidHexRaw, explicitOldUid);
    }

    string oldUidHexToDelete = "";
    MechMiniDeviceRuntime newSnapshot;

    synchronized (g_mm_mutex) {
        auto newPtr = newUid in g_mm_devices;
        if (newPtr is null) {
            errOut = "Replacement board UID " ~ mmFormatUidHex(newUid) ~ " is not in the discovered list.";
            return false;
        }
        if (newPtr.adopted) {
            errOut = "Replacement board is already assigned to Slot " ~ to!string(newPtr.slot_num) ~ ".";
            return false;
        }

        ulong foundOldUid = 0;
        foreach (u, ref d; g_mm_devices) {
            if (!d.adopted) continue;
            if ((slotNum > 0 && d.slot_num == slotNum) || (explicitOldUid != 0 && u == explicitOldUid)) {
                foundOldUid = u;
                break;
            }
        }
        if (foundOldUid == 0) {
            errOut = "Target committed slot was not found.";
            return false;
        }
        if (foundOldUid == newUid) {
            errOut = "Board is already assigned to this slot.";
            return false;
        }

        auto oldPtr = foundOldUid in g_mm_devices;
        if (oldPtr.board_model != newPtr.board_model) {
            errOut = format("Board model mismatch: Slot %d expects %s, replacement is %s.",
                oldPtr.slot_num, oldPtr.board_name, newPtr.board_name);
            return false;
        }

        // Safely de-energize & release old board if still reachable on wire
        ubyte[32] sf;
        oldPtr.tx_seq++;
        size_t sn = mmBuildFrame(sf[], MM_OP_SAFE_OFF, oldPtr.tx_seq, oldPtr.uid64, null, 0);
        if (sn > 0) sendRawFrameToDeviceLocked(*oldPtr, sf[0 .. sn]);
        if (oldPtr.online && oldPtr.transport == MM_TRANSPORT_ETHERNET_UDP) {
            DedicatedIoNic oldNic;
            if (findDedicatedNicForDeviceLocked(*oldPtr, oldNic)) {
                uint stageIp = allocateStagingIpBeLocked(oldNic, oldPtr.uid64);
                sendAssignIpToDeviceLocked(*oldPtr, oldNic, stageIp, 0, oldPtr.udp_port);
            }
        }

        oldUidHexToDelete = oldPtr.uid_hex;
        int targetSlot    = oldPtr.slot_num > 0 ? oldPtr.slot_num : (slotNum > 0 ? slotNum : 1);

        // Copy slot identity, GVL bindings, pin modes, custom tag_aliases, and safe defaults onto new board
        newPtr.adopted            = true;
        newPtr.slot_num           = targetSlot;
        newPtr.alias_name         = oldPtr.alias_name;
        newPtr.family_name        = oldPtr.family_name;
        newPtr.static_endpoint    = false;
        newPtr.comm_lease_ms      = oldPtr.comm_lease_ms;
        newPtr.last_io_tx_mono_ms = 0;
        newPtr.last_lease_mono_ms = 0;
        newPtr.stepper_enable     = oldPtr.stepper_enable;
        newPtr.stepper_pul_chan   = oldPtr.stepper_pul_chan;
        newPtr.stepper_dir_chan   = oldPtr.stepper_dir_chan;

        newPtr.slot_online            = oldPtr.slot_online;
        newPtr.slot_safe_off          = oldPtr.slot_safe_off;
        newPtr.slot_axis_enable       = oldPtr.slot_axis_enable;
        newPtr.slot_axis_target_steps = oldPtr.slot_axis_target_steps;
        newPtr.slot_axis_max_hz       = oldPtr.slot_axis_max_hz;
        newPtr.slot_axis_accel        = oldPtr.slot_axis_accel;
        newPtr.slot_axis_zero_cmd     = oldPtr.slot_axis_zero_cmd;
        newPtr.slot_axis_actual_steps = oldPtr.slot_axis_actual_steps;
        newPtr.slot_axis_in_position  = oldPtr.slot_axis_in_position;

        foreach (ref nch; newPtr.channels) {
            bool matched = false;
            foreach (ref och; oldPtr.channels) {
                if (och.chan_index == nch.chan_index) {
                    nch.tag_name   = och.tag_name;
                    if (och.mode == MM_MODE_DISABLED || (nch.cap_mask & (1U << och.mode)) != 0) {
                        nch.mode = och.mode;
                    }
                    nch.safe_val   = och.safe_val;
                    nch.forced     = och.forced;
                    nch.forced_val = och.forced_val;
                    nch.shm_slot   = och.shm_slot;
                    matched        = true;
                    break;
                }
            }
            if (!matched && nch.tag_name.length == 0) {
                nch.tag_name = deriveChannelTagName(newPtr.slots, nch.slot_index, nch.sub_index, nch.term_label, nch.mode, nch.flags);
            }
        }

        if (newPtr.transport == MM_TRANSPORT_ETHERNET_UDP) {
            DedicatedIoNic nic;
            if (!findDedicatedNicForDeviceLocked(*newPtr, nic)) {
                errOut = "No Ethernet port is configured as Dedicated Local I/O.";
                newPtr.adopted = false;
                return false;
            }
            uint slotIpBe = computeSlotIpBe(nic, targetSlot);
            newPtr.assigned_ip = mmFormatIpv4Be(slotIpBe);
            newPtr.io_ifname   = nic.ifname;
            newPtr.io_ifindex  = nic.ifindex;
            newPtr.endpoint    = g_mm_test_loopback_mode ? "127.0.0.1" : newPtr.assigned_ip;
        } else {
            newPtr.assigned_ip = "";
            if (newPtr.io_ifname.length == 0) newPtr.io_ifname = newPtr.endpoint;
        }

        refreshMechMiniIpv4Cache(*newPtr);
        newSnapshot = cloneMechMiniDeviceLocked(*newPtr);

        if (oldPtr.online) {
            oldPtr.adopted     = false;
            oldPtr.slot_num    = 0;
            oldPtr.alias_name  = "";
            oldPtr.family_name = "";
            refreshMechMiniIpv4Cache(*oldPtr);
        } else {
            g_mm_devices.remove(foundOldUid);
        }
    }

    if (db !is null) {
        ensureMechMiniTablesOnDb(db);
        sqlite3_stmt* del1 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM mech_mini_devices WHERE uid_hex=?1;", -1, &del1, null) == SQLITE_OK) {
            sqlite3_bind_text(del1, 1, oldUidHexToDelete.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(del1);
            sqlite3_finalize(del1);
        }
        sqlite3_stmt* del2 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM hal_channels WHERE uid_hex=?1;", -1, &del2, null) == SQLITE_OK) {
            sqlite3_bind_text(del2, 1, oldUidHexToDelete.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(del2);
            sqlite3_finalize(del2);
        }
        bindAdoptedDeviceShmTags(db, newSnapshot);
        persistCommittedDeviceAndChannelsToDb(db, newSnapshot);
    } else {
        bindAdoptedDeviceShmTags(null, newSnapshot);
    }

    synchronized (g_mm_mutex) {
        if (auto livePtr = newUid in g_mm_devices) {
            mergeLiveMechMiniRuntimeFieldsLocked(newSnapshot, *livePtr);
            newSnapshot.last_io_tx_mono_ms = 0;
            newSnapshot.last_lease_mono_ms = 0;
        } else {
            refreshMechMiniIpv4Cache(newSnapshot);
        }
        g_mm_devices[newUid] = newSnapshot;
        syncUdpRxCacheLocked();
    }
    pushSlotAssignmentAndPinConfig(newUid);
    return true;
}

/// Safe alias-sync helper when /api/device/save updates a MECH_MINI device (never overwrites coordinator slot IP).
bool updateMechMiniAliasFromDeviceSave(
    sqlite3* db,
    string origAliasRaw,
    string newAliasRaw
) {
    ensureMechMiniMutex();
    if (db is null) db = g_db;
    string lookupClean = sanitizeMechMiniAlias(origAliasRaw.length > 0 ? origAliasRaw : newAliasRaw);
    string newClean    = sanitizeMechMiniAlias(newAliasRaw);
    if (lookupClean.length == 0 || newClean.length == 0 || lookupClean == newClean) return false;

    string foundUidHex = "";
    int foundSlot = 0;
    synchronized (g_mm_mutex) {
        foreach (uid, ref dev; g_mm_devices) {
            if (dev.adopted && dev.alias_name == lookupClean) {
                foundUidHex = dev.uid_hex;
                foundSlot   = dev.slot_num;
                break;
            }
        }
    }
    if (foundUidHex.length == 0) return false;
    string adoptErr;
    return adoptMechMiniDevice(db, foundUidHex, newClean, adoptErr, foundSlot);
}

bool getMechMiniOnlineAndStaleMs(string aliasOrIpRaw, out bool onlineOut, out double staleMsOut) nothrow {
    onlineOut = false;
    staleMsOut = 999999999.0;
    try {
        string q = aliasOrIpRaw.strip().toLower();
        if (q.length == 0) return false;
        string qAlias = sanitizeMechMiniAlias(q);
        ensureMechMiniMutex();
        ulong nowMs = mmNowMonoMs();
        synchronized (g_mm_mutex) {
            foreach (uid, ref d; g_mm_devices) {
                if (!d.adopted) continue;
                bool match = (qAlias.length > 0 && d.alias_name.toLower() == qAlias) ||
                             (d.assigned_ip.length > 0 && d.assigned_ip.toLower() == q) ||
                             (d.endpoint.length > 0 && d.endpoint.toLower() == q);
                if (!match) continue;
                bool expired = mmIsLeaseExpiredOnRead(d, nowMs);
                onlineOut = d.online && !expired;
                if (d.last_seen_mono_ms > 0) {
                    staleMsOut = nowMs >= d.last_seen_mono_ms ? cast(double)(nowMs - d.last_seen_mono_ms) : 0.0;
                }
                return true;
            }
        }
    } catch (Throwable) {}
    return false;
}

bool getMechMiniDiagnosticsByAlias(string aliasRaw, out MechMiniDiagSnapshot outSnap) {
    outSnap = MechMiniDiagSnapshot.init;
    string clean = sanitizeMechMiniAlias(aliasRaw);
    if (clean.length == 0) return false;
    ensureMechMiniMutex();
    drainSharedUdpSocketOnce(0);
    synchronized (g_mm_mutex) {
        foreach (uid, ref d; g_mm_devices) {
            if (d.adopted && d.alias_name == clean) {
                outSnap.found            = true;
                outSnap.slot_num         = d.slot_num;
                outSnap.io_ifname        = d.io_ifname;
                outSnap.assigned_ip      = d.assigned_ip;
                outSnap.uid_hex          = d.uid_hex;
                outSnap.board_name       = d.board_name;
                outSnap.transport        = (d.transport == MM_TRANSPORT_USB_COBS) ? "USB_COBS" : "ETHERNET_UDP";
                string dispEp            = (d.transport == MM_TRANSPORT_USB_COBS)
                    ? d.endpoint
                    : (d.assigned_ip.length > 0 ? d.assigned_ip : d.endpoint);
                outSnap.endpoint         = dispEp;
                outSnap.udp_port         = d.udp_port;
                outSnap.endpoint_display = (d.transport == MM_TRANSPORT_USB_COBS)
                    ? dispEp
                    : format("%s:%u", dispEp, d.udp_port > 0 ? d.udp_port : MECH_MINI_UDP_PORT);
                outSnap.static_endpoint  = false;
                outSnap.online           = d.online;
                outSnap.rtt_ms           = isNaN(d.rtt_ms) ? 0.0 : d.rtt_ms;
                outSnap.rx_ok_count      = d.rx_ok_count;
                outSnap.crc_err_count    = d.crc_err_count;
                outSnap.timeout_count    = d.timeout_count;
                outSnap.watchdog_state   = mmWatchdogState(d, mmNowMonoMs());
                outSnap.comm_lease_ms    = d.comm_lease_ms;
                return true;
            }
        }
    }
    return false;
}

bool configureMechMiniChannel(
    sqlite3* db,
    string uidHexRaw,
    int chanIndex,
    string modeStr,
    int safeVal,
    bool hasForceUpdate,
    bool forced,
    double forcedVal,
    int commLeaseMs,
    out string errOut,
    string tagAliasRaw = ""
) {
    errOut = "";
    ensureMechMiniMutex();
    if (db is null) db = g_db;

    ulong uid = 0;
    if (!mmParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid Mech-Mini UID.";
        return false;
    }

    MechMiniDeviceRuntime snapshot;
    MechMiniChannelRuntime updatedChan;
    string oldTagName = "";
    bool chanFound = false;
    bool tagRenamed = false;

    synchronized (g_mm_mutex) {
        auto devPtr = uid in g_mm_devices;
        if (devPtr is null || !devPtr.adopted) {
            errOut = "Adopted Mech-Mini slot not found.";
            return false;
        }
        if (commLeaseMs >= MECH_MINI_MIN_LEASE_MS && commLeaseMs <= MECH_MINI_MAX_LEASE_MS) {
            devPtr.comm_lease_ms = cast(ushort)commLeaseMs;
        }
        foreach (ref ch; devPtr.channels) {
            if (ch.chan_index == chanIndex) {
                if (tagAliasRaw.strip().length > 0) {
                    string cleanTag = sanitizeMechMiniAlias(tagAliasRaw);
                    if (cleanTag.length == 0) {
                        errOut = "Tag alias must contain letters or digits (e.g. clamp_valve).";
                        return false;
                    }
                    static immutable string[9] reservedTags = [
                        "online", "safe_off_active", "axis_enable", "axis_target_steps",
                        "axis_max_hz", "axis_accel", "axis_zero_cmd", "axis_actual_steps", "axis_in_position"
                    ];
                    foreach (rt; reservedTags) {
                        if (cleanTag == rt) {
                            errOut = "Tag '" ~ cleanTag ~ "' is reserved by system status/stepper signals.";
                            return false;
                        }
                    }
                    foreach (ref otherCh; devPtr.channels) {
                        if (otherCh.chan_index != chanIndex && otherCh.tag_name == cleanTag) {
                            errOut = "Tag '" ~ cleanTag ~ "' is already used on terminal " ~ otherCh.term_label ~ ".";
                            return false;
                        }
                    }
                    if (cleanTag != ch.tag_name) {
                        oldTagName  = ch.tag_name;
                        ch.tag_name = cleanTag;
                        tagRenamed  = true;
                    }
                }
                if (modeStr.strip().length > 0) {
                    ubyte newMode = mmModeFromString(modeStr);
                    if (newMode != MM_MODE_DISABLED && (ch.cap_mask & (1U << newMode)) == 0) {
                        errOut = format("Terminal %s does not support mode %s.", ch.term_label, modeStr);
                        return false;
                    }
                    ch.mode = newMode;
                }
                if (safeVal >= 0 && safeVal <= 65535) {
                    ch.safe_val = cast(ushort)safeVal;
                }
                if (hasForceUpdate) {
                    ch.forced = forced;
                    ch.forced_val = forcedVal;
                }
                updatedChan = ch;
                chanFound = true;
                break;
            }
        }
        if (!chanFound && chanIndex >= 0) {
            errOut = "Channel index out of range.";
            return false;
        }
        snapshot = cloneMechMiniDeviceLocked(*devPtr);
    }

    if (chanFound) {
        if (tagRenamed && oldTagName.length > 0) {
            renameGlobalInShm(oldTagName, updatedChan.tag_name, snapshot.family_name);
            if (db !is null) {
                sqlite3_stmt* delOld = null;
                if (sqlite3_prepare_v2(db, "DELETE FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=upper(?1) AND lower(name)=lower(?2);", -1, &delOld, null) == SQLITE_OK) {
                    sqlite3_bind_text(delOld, 1, snapshot.family_name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(delOld, 2, oldTagName.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(delOld);
                    sqlite3_finalize(delOld);
                }
            }
        }

        string vt = channelGvlVarType(updatedChan.mode);
        string initV = (vt == "bool") ? ((updatedChan.safe_val != 0) ? "true" : "false") : to!string(updatedChan.safe_val);
        string desc = format("%s [%s] %s (%s)", snapshot.alias_name, updatedChan.term_label, mmModeToString(updatedChan.mode), snapshot.board_name);
        int newSlot = ensureDeviceTagInShmAndDb(db, snapshot.family_name, updatedChan.tag_name, vt, initV, desc, channelGvlAccessScope(updatedChan.mode));
        updatedChan.shm_slot = newSlot;

        if (db !is null) {
            ensureMechMiniTablesOnDb(db);
            sqlite3_stmt* uStmt = null;
            enum string uSql = `UPDATE hal_channels SET tag_name=?1, tag_alias=?1, mode=?2, safe_val=?3, forced=?4, forced_val=?5 WHERE uid_hex=?6 AND chan_index=?7;`;
            if (sqlite3_prepare_v2(db, uSql.toStringz(), -1, &uStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(uStmt);
                sqlite3_bind_text(uStmt, 1, updatedChan.tag_name.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(uStmt, 2, updatedChan.mode);
                sqlite3_bind_int(uStmt, 3, updatedChan.safe_val);
                sqlite3_bind_int(uStmt, 4, updatedChan.forced ? 1 : 0);
                sqlite3_bind_double(uStmt, 5, updatedChan.forced_val);
                sqlite3_bind_text(uStmt, 6, snapshot.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(uStmt, 7, updatedChan.chan_index);
                sqlite3_step(uStmt);
            }
        }
    }

    if (db !is null && commLeaseMs >= MECH_MINI_MIN_LEASE_MS) {
        sqlite3_stmt* lStmt = null;
        if (sqlite3_prepare_v2(db, "UPDATE mech_mini_devices SET comm_lease_ms=?1 WHERE uid_hex=?2;", -1, &lStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(lStmt);
            sqlite3_bind_int(lStmt, 1, snapshot.comm_lease_ms);
            sqlite3_bind_text(lStmt, 2, snapshot.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(lStmt);
        }
    }

    bool sentCfg = false;
    synchronized (g_mm_mutex) {
        auto devPtr = uid in g_mm_devices;
        if (devPtr !is null) {
            if (chanFound) {
                foreach (ref ch; devPtr.channels) {
                    if (ch.chan_index == updatedChan.chan_index) {
                        ch.tag_name = updatedChan.tag_name;
                        ch.shm_slot = updatedChan.shm_slot;
                        break;
                    }
                }
            }
            pushInputsToShmLocked(*devPtr);
            ubyte[MECH_MINI_MAX_RAW_FRAME] cfgBuf;
            size_t cfgLen = buildPinConfigFrameLocked(*devPtr, cfgBuf[]);
            if (cfgLen > 0) {
                ulong sendUs = mmNowMonoUs();
                if (sendRawFrameToDeviceLocked(*devPtr, cfgBuf[0 .. cfgLen])) {
                    devPtr.last_tx_mono_ms = mmNowMonoMs();
                    devPtr.last_tx_mono_us = sendUs;
                    devPtr.awaiting_ack    = true;
                    sentCfg = true;
                }
            }
        }
    }
    if (sentCfg) {
        drainSharedUdpSocketOnce(10);
        synchronized (g_mm_mutex) {
            drainUsbStreamsLocked();
        }
    }
    if (tagRenamed) {
        import runtime.sdk_codegen : generateMechSdkFiles;
        generateMechSdkFiles(true);
    }
    return true;
}

void unadoptMechMiniByAlias(sqlite3* db, string aliasRaw) {
    string cleanAlias = sanitizeMechMiniAlias(aliasRaw);
    if (cleanAlias.length == 0) return;
    ensureMechMiniMutex();
    if (db is null) db = g_db;

    string removedUidHex = "";
    synchronized (g_mm_mutex) {
        ulong removeUid = 0;
        bool shouldRemove = false;
        foreach (uid, ref dev; g_mm_devices) {
            if (dev.adopted && dev.alias_name == cleanAlias) {
                ubyte[32] sf;
                dev.tx_seq++;
                size_t sn = mmBuildFrame(sf[], MM_OP_SAFE_OFF, dev.tx_seq, dev.uid64, null, 0);
                if (sn > 0) sendRawFrameToDeviceLocked(dev, sf[0 .. sn]);

                if (dev.online && dev.transport == MM_TRANSPORT_ETHERNET_UDP) {
                    DedicatedIoNic nic;
                    if (findDedicatedNicForDeviceLocked(dev, nic)) {
                        uint stageIp = allocateStagingIpBeLocked(nic, dev.uid64);
                        sendAssignIpToDeviceLocked(dev, nic, stageIp, 0, dev.udp_port);
                    }
                }
                removedUidHex = dev.uid_hex;
                if (dev.online) {
                    dev.adopted     = false;
                    dev.slot_num    = 0;
                    dev.alias_name  = "";
                    dev.family_name = "";
                    refreshMechMiniIpv4Cache(dev);
                } else {
                    removeUid    = uid;
                    shouldRemove = true;
                }
                break;
            }
        }
        if (shouldRemove) {
            g_mm_devices.remove(removeUid);
        }
        syncUdpRxCacheLocked();
    }

    if (db !is null) {
        sqlite3_stmt* st1 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM mech_mini_devices WHERE alias_name=?1 OR uid_hex=?2;", -1, &st1, null) == SQLITE_OK) {
            sqlite3_bind_text(st1, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 2, removedUidHex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(st1);
            sqlite3_finalize(st1);
        }
        sqlite3_stmt* st2 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM hal_channels WHERE alias_name=?1 OR uid_hex=?2;", -1, &st2, null) == SQLITE_OK) {
            sqlite3_bind_text(st2, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st2, 2, removedUidHex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(st2);
            sqlite3_finalize(st2);
        }
        sqlite3_stmt* st3 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM sys_devices WHERE name=?1;", -1, &st3, null) == SQLITE_OK) {
            sqlite3_bind_text(st3, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(st3);
            sqlite3_finalize(st3);
        }
    }

    ensureDevicesMutex();
    if (g_devices_mutex !is null) {
        synchronized (g_devices_mutex) {
            DeviceDef[] kept;
            foreach (ref gd; g_devices) {
                if (gd.name != cleanAlias) kept ~= gd;
            }
            g_devices = kept;
        }
    }
}

/// Re-resolve cached `/dev/shm/mech_gvl` slot indices on all adopted Mech-Mini nodes after GVL slot compaction.
void refreshMechMiniShmSlotBindings() {
    ensureMechMiniMutex();
    if (g_mm_mutex is null || g_mech_shm is null) return;
    synchronized (g_mm_mutex) {
        foreach (uid, ref dev; g_mm_devices) {
            if (!dev.adopted || dev.family_name.length == 0) continue;
            string fam = dev.family_name;
            dev.slot_online   = getGlobalSlotIndexStrict(fam, "online");
            dev.slot_safe_off = getGlobalSlotIndexStrict(fam, "safe_off_active");
            foreach (ref ch; dev.channels) {
                ch.shm_slot = ch.tag_name.length > 0 ? getGlobalSlotIndexStrict(fam, ch.tag_name) : -1;
            }
            if (dev.stepper_count > 0) {
                dev.slot_axis_enable       = getGlobalSlotIndexStrict(fam, "axis_enable");
                dev.slot_axis_target_steps = getGlobalSlotIndexStrict(fam, "axis_target_steps");
                dev.slot_axis_max_hz       = getGlobalSlotIndexStrict(fam, "axis_max_hz");
                dev.slot_axis_accel        = getGlobalSlotIndexStrict(fam, "axis_accel");
                dev.slot_axis_zero_cmd     = getGlobalSlotIndexStrict(fam, "axis_zero_cmd");
                dev.slot_axis_actual_steps = getGlobalSlotIndexStrict(fam, "axis_actual_steps");
                dev.slot_axis_in_position  = getGlobalSlotIndexStrict(fam, "axis_in_position");
            }
        }
    }
}

void setMechMiniTestLoopbackIsolation(bool enabled) nothrow {
    ensureMechMiniMutex();
    try {
        synchronized (g_mm_mutex) {
            g_mm_test_loopback_mode  = enabled;
            atomicStore(g_shared_test_loopback, enabled);
            g_mm_dropped_non_io_pkts = 0;
            atomicStore(g_mm_dropped_non_io_pkts_atomic, 0UL);
            atomicStore(g_mm_udp_rx_pkts, 0UL);
            atomicStore(g_mm_udp_tx_pkts, 0UL);
        }
    } catch (Throwable) {}
    refreshMechMiniDedicatedNics();
}

ulong getMechMiniDroppedNonIoPackets() nothrow {
    ensureMechMiniMutex();
    try {
        synchronized (g_mm_mutex) {
            ulong a = atomicLoad(g_mm_dropped_non_io_pkts_atomic);
            return a > g_mm_dropped_non_io_pkts ? a : g_mm_dropped_non_io_pkts;
        }
    } catch (Throwable) {
        return atomicLoad(g_mm_dropped_non_io_pkts_atomic);
    }
}

void setMechMiniTestUnassignedIfIndex(int ifIdx, string ifName) nothrow {
    ensureMechMiniMutex();
    try {
        synchronized (g_mm_mutex) {
            if (ifName.length == 0) {
                g_mm_test_unassigned_ifindex_map.remove(ifIdx);
            } else {
                g_mm_test_unassigned_ifindex_map[ifIdx] = ifName;
            }
        }
    } catch (Throwable) {}
}

void forceMechMiniDeviceOfflineForTest(ulong uid) {
    ensureMechMiniMutex();
    synchronized (g_mm_mutex) {
        if (auto p = uid in g_mm_devices) {
            p.online = false;
        }
    }
}

void clearMechMiniRegistryForTest() {
    ensureMechMiniMutex();
    atomicStore(g_mm_usb_pause_until_mono_ms, 0UL);
    synchronized (g_mm_mutex) {
        g_mm_devices.clear();
        g_mm_unassigned_beacons.clear();
        g_mm_test_unassigned_ifindex_map.clear();
        g_mm_probed_unresponsive_inode.clear();
        g_mm_last_whoami_uid     = 0;
        g_mm_last_whoami_src     = "";
        g_mm_last_whoami_port    = 0;
        g_mm_last_whoami_ms      = 0;
        g_mm_dropped_non_io_pkts = 0;
        atomicStore(g_mm_dropped_non_io_pkts_atomic, 0UL);
        atomicStore(g_mm_udp_rx_pkts, 0UL);
        atomicStore(g_mm_udp_tx_pkts, 0UL);
        syncUdpRxCacheLocked();
    }
}

/// Injects a UDP frame through the exact Dedicated Local I/O IP_PKTINFO ingress filter (used by selftest [7]/[8] to verify WAN_UPLINK drop).
void injectMechMiniUdpPacketWithIfIndexForTest(const(ubyte)[] raw, string srcEndpoint, ushort srcPort, int rxIfIndex) {
    ensureMechMiniMutex();
    DedicatedIoNic rxNic;
    bool okNic = false;
    synchronized (g_mm_mutex) {
        okNic = findDedicatedNicByIfIndexLocked(rxIfIndex, rxNic);
        if (!okNic) {
            atomicOp!"+="(g_mm_dropped_non_io_pkts_atomic, 1UL);
            g_mm_dropped_non_io_pkts = atomicLoad(g_mm_dropped_non_io_pkts_atomic);
            maybeRecordUnassignedPortBeaconLocked(rxIfIndex, raw);
            return;
        }
    }
    import hal.mechlink_proto : mlHasMagic;
    if (mlHasMagic(raw)) {
        import hal.hal_mechlink : handleIncomingMechLinkUdpPacket;
        handleIncomingMechLinkUdpPacket(raw, srcEndpoint, srcPort, rxNic);
        return;
    }
    synchronized (g_mm_mutex) {
        handleIncomingFrameLocked(raw, MM_TRANSPORT_ETHERNET_UDP, srcEndpoint, srcPort, -1, rxNic.ifindex, rxNic.ifname);
    }
}

/// Injects a raw packet directly into the Mech-Mini / MechLink RX validator (used by deterministic selftests for CRC error accounting).
void injectMechMiniRawPacketForTest(const(ubyte)[] raw, ubyte rxTransport, string srcEndpoint, ushort srcPort) {
    ensureMechMiniMutex();
    synchronized (g_mm_mutex) {
        if (rxTransport == MM_TRANSPORT_ETHERNET_UDP) {
            import hal.mechlink_proto : mlHasMagic;
            if (mlHasMagic(raw)) {
                DedicatedIoNic nic = g_mm_dedicated_nics.length > 0 ? g_mm_dedicated_nics[0] : DedicatedIoNic.init;
                import hal.hal_mechlink : handleIncomingMechLinkUdpPacket;
                handleIncomingMechLinkUdpPacket(raw, srcEndpoint, srcPort, nic);
                return;
            }
        }
        int ifIdx = (rxTransport == MM_TRANSPORT_ETHERNET_UDP && g_mm_dedicated_nics.length > 0) ? g_mm_dedicated_nics[0].ifindex : 0;
        string ifNm = (rxTransport == MM_TRANSPORT_ETHERNET_UDP && g_mm_dedicated_nics.length > 0) ? g_mm_dedicated_nics[0].ifname : srcEndpoint;
        handleIncomingFrameLocked(raw, rxTransport, srcEndpoint, srcPort, -1, ifIdx, ifNm);
    }
}

JSONValue getUnassignedPortBeaconsJson() {
    ensureMechMiniMutex();
    JSONValue[] arr;
    ulong nowSnap = mmNowMonoMs();
    synchronized (g_mm_mutex) {
        string[] staleBeaconKeys;
        string[] activeBeaconKeys;
        foreach (bk, ref bv; g_mm_unassigned_beacons) {
            bool nowDedicated = false;
            foreach (ref dn; g_mm_dedicated_nics) {
                if (dn.ifname == bv.ifname) { nowDedicated = true; break; }
            }
            if (nowDedicated || (nowSnap > bv.last_seen_mono_ms && (nowSnap - bv.last_seen_mono_ms) > MECH_MINI_UNASSIGNED_BEACON_TTL_MS)) {
                staleBeaconKeys ~= bk;
            } else {
                activeBeaconKeys ~= bk;
            }
        }
        foreach (sk; staleBeaconKeys) g_mm_unassigned_beacons.remove(sk);
        sort(activeBeaconKeys);
        foreach (ak; activeBeaconKeys) {
            auto bv = g_mm_unassigned_beacons[ak];
            JSONValue bj = parseJSON("{}");
            bj["ifname"]      = JSONValue(bv.ifname);
            bj["board_model"] = JSONValue(cast(long)bv.board_model);
            bj["board_name"]  = JSONValue(bv.board_name);
            bj["uid_hex"]     = JSONValue(bv.uid_hex);
            bj["age_ms"]      = JSONValue(cast(long)(nowSnap >= bv.last_seen_mono_ms ? (nowSnap - bv.last_seen_mono_ms) : 0));
            arr ~= bj;
        }
    }
    return JSONValue(arr);
}

// =========================================================================
// 8. JSON SERIALIZATION & DIAGNOSTICS
// =========================================================================

private JSONValue serializeMechMiniDevice(const ref MechMiniDeviceRuntime d) {
    JSONValue j = parseJSON("{}");
    j["uid_hex"]         = JSONValue(d.uid_hex);
    j["adopted"]         = JSONValue(d.adopted);
    j["slot_num"]        = JSONValue(cast(long)d.slot_num);
    j["io_ifname"]       = JSONValue(d.io_ifname);
    j["assigned_ip"]     = JSONValue(d.assigned_ip);
    j["reported_ip"]     = JSONValue(d.reported_ip);
    j["alias_name"]      = JSONValue(d.alias_name);
    j["family_name"]     = JSONValue(d.family_name);
    j["board_model"]     = JSONValue(cast(long)d.board_model);
    j["board_name"]      = JSONValue(d.board_name);
    j["transport"]       = JSONValue(d.transport == MM_TRANSPORT_USB_COBS ? "USB_COBS" : "ETHERNET_UDP");
    j["endpoint"]        = JSONValue(d.transport == MM_TRANSPORT_USB_COBS
                                     ? d.endpoint
                                     : (d.assigned_ip.length > 0 ? d.assigned_ip : d.endpoint));
    j["udp_port"]        = JSONValue(cast(long)d.udp_port);
    j["fw_version"]      = JSONValue(d.fw_version);
    j["mac"]             = JSONValue(d.mac_str);
    j["comm_lease_ms"]   = JSONValue(cast(long)d.comm_lease_ms);
    j["config_crc16"]    = JSONValue(cast(long)d.config_crc16);
    j["status_flags"]    = JSONValue(cast(long)d.status_flags);
    ulong nowMsSnap   = mmNowMonoMs();
    bool leaseExpired = mmIsLeaseExpiredOnRead(d, nowMsSnap);
    bool wdTripped    = ((d.status_flags & MM_STATUS_WATCHDOG_TRIPPED) != 0) || leaseExpired;
    j["online"]          = JSONValue(d.online);
    j["configured"]      = JSONValue((d.status_flags & MM_STATUS_CONFIGURED) != 0);
    j["leased"]          = JSONValue(((d.status_flags & MM_STATUS_LEASED) != 0) && !leaseExpired);
    j["safe_off_active"] = JSONValue(((d.status_flags & MM_STATUS_SAFE_OFF_ACTIVE) != 0) || leaseExpired);
    j["watchdog_tripped"]= JSONValue(wdTripped);
    j["watchdog_state"]  = JSONValue(mmWatchdogState(d, nowMsSnap));
    j["di_mask"]         = JSONValue(cast(long)d.di_mask);
    j["do_actual_mask"]  = JSONValue(cast(long)d.do_actual_mask);
    j["rtt_ms"]          = JSONValue(isNaN(d.rtt_ms) ? 0.0 : d.rtt_ms);
    j["rx_ok_count"]     = JSONValue(cast(long)d.rx_ok_count);
    j["crc_err_count"]   = JSONValue(cast(long)d.crc_err_count);
    j["timeout_count"]   = JSONValue(cast(long)d.timeout_count);
    j["stepper_count"]   = JSONValue(cast(long)d.stepper_count);
    j["stepper_enable"]  = JSONValue(d.stepper_enable);
    j["stepper_actual"]  = JSONValue(cast(long)d.stepper_actual);
    j["stepper_vel_sps"] = JSONValue(cast(long)d.stepper_vel_sps);
    j["stepper_in_pos"]  = JSONValue((d.status_flags & MM_STATUS_STEPPER_IN_POS) != 0);
    j["uptime_sec"]      = JSONValue(cast(long)d.uptime_sec);

    JSONValue[] slotsArr;
    foreach (ref sl; d.slots) {
        JSONValue sj = parseJSON("{}");
        sj["slot_index"] = JSONValue(cast(long)sl.slot_index);
        sj["slot_type"]  = JSONValue(cast(long)sl.slot_type);
        sj["di_count"]   = JSONValue(cast(long)sl.di_count);
        sj["do_count"]   = JSONValue(cast(long)sl.do_count);
        sj["ai_count"]   = JSONValue(cast(long)sl.ai_count);
        sj["ao_count"]   = JSONValue(cast(long)sl.ao_count);
        sj["model_name"] = JSONValue(sl.model_name);
        slotsArr ~= sj;
    }
    j["slots"] = JSONValue(slotsArr);

    JSONValue[] chArr;
    foreach (ref ch; d.channels) {
        JSONValue cj = parseJSON("{}");
        cj["chan_index"]     = JSONValue(cast(long)ch.chan_index);
        cj["slot_index"]     = JSONValue(cast(long)ch.slot_index);
        cj["sub_index"]      = JSONValue(cast(long)ch.sub_index);
        cj["term_label"]     = JSONValue(ch.term_label);
        cj["tag_name"]       = JSONValue(ch.tag_name);
        cj["tag_alias"]      = JSONValue(ch.tag_name);
        cj["gvl_path"]       = JSONValue(d.adopted ? ("g." ~ d.alias_name ~ "." ~ ch.tag_name) : "");
        cj["cap_mask"]       = JSONValue(cast(long)ch.cap_mask);
        cj["flags"]          = JSONValue(cast(long)ch.flags);
        cj["is_relay"]       = JSONValue((ch.flags & MM_CHFLAG_RELAY) != 0);
        cj["is_analog_0_10v"]= JSONValue((ch.flags & MM_CHFLAG_ANALOG_0_10V) != 0);
        cj["is_pwm"]         = JSONValue((ch.flags & MM_CHFLAG_PWM) != 0);
        cj["is_step_cap"]    = JSONValue((ch.flags & MM_CHFLAG_STEP_CAP) != 0);
        cj["mode"]           = JSONValue(mmModeToString(ch.mode));
        cj["safe_val"]       = JSONValue(cast(long)ch.safe_val);
        cj["forced"]         = JSONValue(ch.forced);
        cj["forced_val"]     = JSONValue(isNaN(ch.forced_val) ? 0.0 : ch.forced_val);
        cj["live_val"]       = JSONValue(isNaN(ch.live_val) ? 0.0 : ch.live_val);

        string[] caps;
        if ((ch.cap_mask & MM_CAP_DI) != 0)              caps ~= "DI";
        if ((ch.cap_mask & MM_CAP_DO) != 0)              caps ~= "DO";
        if ((ch.cap_mask & MM_CAP_AI) != 0)              caps ~= "AI";
        if ((ch.cap_mask & MM_CAP_AO) != 0)              caps ~= "AO";
        if ((ch.cap_mask & MM_CAP_PWM_OUT) != 0)         caps ~= "PWM_OUT";
        if ((ch.cap_mask & MM_CAP_STEPPER_PUL_DIR) != 0) caps ~= "STEPPER_PUL_DIR";
        caps ~= "DISABLED";
        JSONValue[] capsJv;
        foreach (cp; caps) capsJv ~= JSONValue(cp);
        cj["supported_modes"] = JSONValue(capsJv);

        chArr ~= cj;
    }
    j["channels"] = JSONValue(chArr);
    return j;
}

JSONValue buildMechMiniStateJson() {
    ensureMechMiniMutex();
    JSONValue root = parseJSON("{}");
    JSONValue[] discArr;
    JSONValue[] adoptArr;
    JSONValue[] ioNicsArr;
    JSONValue[] unassignedBeaconArr;
    ulong droppedCnt = 0;
    ulong nowSnap    = mmNowMonoMs();

    drainSharedUdpSocketOnce(0);
    synchronized (g_mm_mutex) {
        ulong aDrop = atomicLoad(g_mm_dropped_non_io_pkts_atomic);
        droppedCnt = aDrop > g_mm_dropped_non_io_pkts ? aDrop : g_mm_dropped_non_io_pkts;
        foreach (ref dn; g_mm_dedicated_nics) {
            JSONValue nj = parseJSON("{}");
            nj["ifname"]  = JSONValue(dn.ifname);
            nj["ifindex"] = JSONValue(cast(long)dn.ifindex);
            nj["host_ip"] = JSONValue(mmFormatIpv4Be(dn.host_ipv4_be));
            ioNicsArr ~= nj;
        }

        string[] staleBeaconKeys;
        string[] activeBeaconKeys;
        foreach (bk, ref bv; g_mm_unassigned_beacons) {
            bool nowDedicated = false;
            foreach (ref dn; g_mm_dedicated_nics) {
                if (dn.ifname == bv.ifname) { nowDedicated = true; break; }
            }
            if (nowDedicated || (nowSnap > bv.last_seen_mono_ms && (nowSnap - bv.last_seen_mono_ms) > MECH_MINI_UNASSIGNED_BEACON_TTL_MS)) {
                staleBeaconKeys ~= bk;
            } else {
                activeBeaconKeys ~= bk;
            }
        }
        foreach (sk; staleBeaconKeys) g_mm_unassigned_beacons.remove(sk);
        sort(activeBeaconKeys);
        foreach (ak; activeBeaconKeys) {
            auto bv = g_mm_unassigned_beacons[ak];
            JSONValue bj = parseJSON("{}");
            bj["ifname"]      = JSONValue(bv.ifname);
            bj["board_model"] = JSONValue(cast(long)bv.board_model);
            bj["board_name"]  = JSONValue(bv.board_name);
            bj["uid_hex"]     = JSONValue(bv.uid_hex);
            bj["age_ms"]      = JSONValue(cast(long)(nowSnap >= bv.last_seen_mono_ms ? (nowSnap - bv.last_seen_mono_ms) : 0));
            unassignedBeaconArr ~= bj;
        }

        ulong[] discKeys;
        ulong[] adoptKeys;
        foreach (k, ref v; g_mm_devices) {
            if (v.adopted) adoptKeys ~= k;
            else if (v.online) discKeys ~= k;
        }
        sort(discKeys);
        sort!((a, b) => (g_mm_devices[a].slot_num != g_mm_devices[b].slot_num)
                        ? (g_mm_devices[a].slot_num < g_mm_devices[b].slot_num)
                        : (a < b))(adoptKeys);

        foreach (k; discKeys)  discArr  ~= serializeMechMiniDevice(g_mm_devices[k]);
        foreach (k; adoptKeys) adoptArr ~= serializeMechMiniDevice(g_mm_devices[k]);
    }
    ulong pauseRemMs = getMechMiniUsbPauseRemainingMs(nowSnap);
    root["udp_port"]                = JSONValue(cast(long)(g_mm_bound_port > 0 ? g_mm_bound_port : MECH_MINI_UDP_PORT));
    root["dedicated_io_nics"]       = JSONValue(ioNicsArr);
    root["udp_rx_packets"]          = JSONValue(cast(long)atomicLoad(g_mm_udp_rx_pkts));
    root["udp_tx_packets"]          = JSONValue(cast(long)atomicLoad(g_mm_udp_tx_pkts));
    root["dropped_non_io_packets"]  = JSONValue(cast(long)droppedCnt);
    root["unassigned_port_beacons"] = JSONValue(unassignedBeaconArr);
    root["usb_paused"]              = JSONValue(pauseRemMs > 0);
    root["usb_paused_remaining_ms"] = JSONValue(cast(long)pauseRemMs);
    root["discovered"]              = JSONValue(discArr);
    root["adopted"]                 = JSONValue(adoptArr);
    return root;
}
