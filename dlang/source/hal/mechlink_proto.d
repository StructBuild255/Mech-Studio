module hal.mechlink_proto;

/*
 * ============================================================================
 * MechLink v1 — Pure-Ethernet Smart Edge 4-Plane Binary Wire Contract (Dlang)
 * Exact @nogc nothrow mirror of MechLinkWire/src/mechlink_wire.h
 * ============================================================================
 */

import core.stdc.string : memcpy, memset;
import std.string : strip;

enum ushort MECHLINK_MAGIC             = 0x4C4D; // 'M' (0x4D), 'L' (0x4C) little-endian
enum ubyte  MECHLINK_PROTO_VER         = 1;
enum ushort MECHLINK_UDP_PORT          = 12077;
enum size_t MECHLINK_MAX_UDP_BYTES     = 1200;
enum size_t MECHLINK_HEADER_BYTES      = 16;
enum size_t MECHLINK_CRC_BYTES         = 2;
enum size_t MECHLINK_MAX_PAYLOAD_BYTES = 1182;

enum ushort MECHLINK_DEFAULT_LEASE_MS  = 250;
enum ushort MECHLINK_MIN_LEASE_MS      = 50;
enum ushort MECHLINK_MAX_LEASE_MS      = 5000;
enum uint   MECHLINK_HELLO_UNLEASED_MS = 1500;

enum uint MECHLINK_MAX_SLOTS         = 16;
enum uint MECHLINK_MAX_CHANNELS      = 256;
enum uint MECHLINK_MAX_PARAMS        = 256;
enum uint MECHLINK_MAX_RPCS          = 64;
enum uint MECHLINK_MAX_BURST_SAMPLES = 256;

// Virtual param_id flag in ML_OP_CONFIGURE for per-output hardware fail-safe values
enum ushort ML_SAFE_VAL_PARAM_BASE   = 0x8000;

// 4-Plane Opcodes
enum : ubyte {
    // Plane 1: Discovery & Self-Describing Manifest
    ML_OP_HELLO          = 0x01,
    ML_OP_WHOAMI_REQ     = 0x02,
    ML_OP_MANIFEST_REQ   = 0x03,
    ML_OP_MANIFEST_RESP  = 0x04,

    // Plane 2: IP Assignment & Edge Parameter Configuration
    ML_OP_ASSIGN_IP      = 0x10,
    ML_OP_ASSIGN_IP_ACK  = 0x11,
    ML_OP_CONFIGURE      = 0x12,
    ML_OP_CONFIGURE_ACK  = 0x13,

    // Plane 3: Deterministic Cyclic I/O & 250 ms Hardware Lease
    ML_OP_CYCLE_OUT      = 0x20,
    ML_OP_CYCLE_IN       = 0x21,
    ML_OP_SAFE_OFF       = 0x22,
    ML_OP_SAFE_OFF_ACK   = 0x23,

    // Plane 4: Async RPC Mailbox & High-Speed Burst Capture
    ML_OP_RPC_CALL       = 0x30,
    ML_OP_RPC_RESP       = 0x31,
    ML_OP_BURST_CHUNK    = 0x32,
}

// Node Health & Lease Flags (`node_flags`, ushort)
enum ushort ML_NODE_FLAG_BASE_24V_ACTIVE  = cast(ushort)(1U << 0);
enum ushort ML_NODE_FLAG_LEASED           = cast(ushort)(1U << 1);
enum ushort ML_NODE_FLAG_FAULT_PRESENT    = cast(ushort)(1U << 2);
enum ushort ML_NODE_FLAG_SAFE_OFF_ACTIVE  = cast(ushort)(1U << 3);
enum ushort ML_NODE_FLAG_WATCHDOG_TRIPPED = cast(ushort)(1U << 4);
enum ushort ML_NODE_FLAG_CONFIGURED       = cast(ushort)(1U << 5);
enum ushort ML_NODE_FLAG_BURST_ACTIVE     = cast(ushort)(1U << 6);

// Per-Channel Hardware Fault Bits (`fault_bits`, ubyte)
enum ubyte ML_FAULT_UNDER_RANGE  = cast(ubyte)(1U << 0);
enum ubyte ML_FAULT_OVER_RANGE   = cast(ubyte)(1U << 1);
enum ubyte ML_FAULT_BURNOUT      = cast(ubyte)(1U << 2);
enum ubyte ML_FAULT_MISSING_24V  = cast(ubyte)(1U << 3);
enum ubyte ML_FAULT_HSC_OVERFLOW = cast(ubyte)(1U << 4);
enum ubyte ML_FAULT_SMART_TRIP   = cast(ubyte)(1U << 5);

// Channel Metadata Flags
enum ubyte ML_CHFLAG_RELAY       = cast(ubyte)(1U << 0);
enum ubyte ML_CHFLAG_PWM         = cast(ubyte)(1U << 1);
enum ubyte ML_CHFLAG_HSC         = cast(ubyte)(1U << 2);
enum ubyte ML_CHFLAG_TEMPERATURE = cast(ubyte)(1U << 3);
enum ubyte ML_CHFLAG_ANALOG      = cast(ubyte)(1U << 4);

// Parameter Metadata Flags
enum ubyte ML_PFLAG_HW_RECONFIG  = cast(ubyte)(1U << 0);

// Master Cyclic Command Flags
enum ushort ML_MASTER_FLAG_CYCLIC_RUN  = cast(ushort)(1U << 0);
enum ushort ML_MASTER_FLAG_CLEAR_TRIPS = cast(ushort)(1U << 1);

// Manifest Sections
enum : ubyte {
    ML_SEC_SLOTS    = 1,
    ML_SEC_CHANNELS = 2,
    ML_SEC_PARAMS   = 3,
    ML_SEC_RPCS     = 4,
}

// Module Kinds
enum : ubyte {
    ML_MOD_GENERIC     = 0,
    ML_MOD_DI          = 1,
    ML_MOD_DO          = 2,
    ML_MOD_COMBO_DIO   = 3,
    ML_MOD_AI          = 4,
    ML_MOD_AO          = 5,
    ML_MOD_COMBO_AIO   = 6,
    ML_MOD_RTD         = 7,
    ML_MOD_THM         = 8,
    ML_MOD_NTC         = 9,
    ML_MOD_HSC         = 10,
    ML_MOD_PWM         = 11,
    ML_MOD_CPU_GATEWAY = 12,
    ML_MOD_MOTION      = 13,
}

// Channel Data Types
enum : ubyte {
    ML_DTYPE_BOOL_IN     = 1,
    ML_DTYPE_BOOL_OUT    = 2,
    ML_DTYPE_INT32_IN    = 3,
    ML_DTYPE_INT32_OUT   = 4,
    ML_DTYPE_UINT32_IN   = 5,
    ML_DTYPE_UINT32_OUT  = 6,
    ML_DTYPE_FLOAT32_IN  = 7,
    ML_DTYPE_FLOAT32_OUT = 8,
}

// Parameter Types
enum : ubyte {
    ML_PTYPE_INT32   = 1,
    ML_PTYPE_FLOAT32 = 2,
    ML_PTYPE_ENUM_U8 = 3,
}

// RPC Scalar Argument Types
enum : ubyte {
    ML_ARG_NONE    = 0,
    ML_ARG_INT32   = 1,
    ML_ARG_FLOAT32 = 2,
}

// Status Codes
enum : ubyte {
    ML_STATUS_OK            = 0,
    ML_STATUS_BAD_RPC       = 1,
    ML_STATUS_BAD_ARGS      = 2,
    ML_STATUS_HW_ERR        = 3,
    ML_STATUS_BUSY          = 4,
    ML_STATUS_HASH_MISMATCH = 5,
}

align(1) struct MlHeader {
    align(1):
    ushort magic;
    ubyte  proto_ver;
    ubyte  opcode;
    ushort flags;
    ushort payload_len;
    ulong  uid64;
}

align(1) struct MlHelloPayload {
    align(1):
    char[16] node_model;
    char[8]  fw_version;
    uint     manifest_hash32;
    uint     config_gen32;
    ushort   slot_count;
    ushort   channel_count;
    ushort   param_count;
    ushort   rpc_count;
    ushort   node_flags;
    ushort   lease_timeout_ms;
    uint     current_ipv4_be;
    ubyte[6] mac;
    ubyte    rack_slot;
    ubyte    reserved0;
}

align(1) struct MlManifestReq {
    align(1):
    ubyte  section;
    ubyte  max_items;
    ushort start_idx;
    uint   expected_hash32;
}

align(1) struct MlManifestRespHdr {
    align(1):
    uint   manifest_hash32;
    ubyte  section;
    ubyte  item_count;
    ushort start_idx;
    ushort total_count;
    ushort reserved;
}

align(1) struct MlSlotDesc {
    align(1):
    ubyte    slot_idx;
    ubyte    module_kind;
    ubyte    channel_count;
    ubyte    param_count;
    uint     module_code;
    char[20] module_name;
}

align(1) struct MlChanDesc {
    align(1):
    ushort   chan_id;
    ubyte    slot_idx;
    ubyte    phys_ch;
    ubyte    data_type;
    ubyte    flags;
    ushort   reserved;
    char[24] default_name;
    char[8]  unit_str;
}

align(1) struct MlParamDesc {
    align(1):
    ushort   param_id;
    ubyte    slot_idx;
    ubyte    phys_ch;
    ubyte    param_type;
    ubyte    flags;
    ushort   reserved;
    float    default_val;
    float    min_val;
    float    max_val;
    char[24] name;
    char[40] unit_or_enum_csv;
}

align(1) struct MlRpcDesc {
    align(1):
    ushort   rpc_id;
    ubyte    arg_count;
    ubyte[4] arg_types;
    ubyte    reserved;
    char[24] name;
    char[48] summary;
}

align(1) struct MlAssignIp {
    align(1):
    uint   assigned_ipv4_be;
    uint   subnet_mask_be;
    uint   master_ipv4_be;
    ubyte  rack_slot;
    ubyte  flags;
    ushort lease_timeout_ms;
}

align(1) struct MlAssignIpAck {
    align(1):
    uint   active_ipv4_be;
    ubyte  rack_slot;
    ubyte  status_code;
    ushort lease_timeout_ms;
    uint   manifest_hash32;
}

align(1) struct MlConfigureHdr {
    align(1):
    uint   manifest_hash32;
    uint   config_gen32;
    ushort item_count;
    ushort reserved;
}

align(1) struct MlParamWriteItem {
    align(1):
    ushort param_id;
    ubyte  param_type;
    ubyte  reserved;
    uint   raw_u32;
}

align(1) struct MlConfigureAck {
    align(1):
    uint   manifest_hash32;
    uint   config_gen32;
    ushort applied_count;
    ubyte  status_code;
    ubyte  reserved;
}

align(1) struct MlCycleOutHdr {
    align(1):
    uint   seq32;
    uint   manifest_hash32;
    ushort lease_timeout_ms;
    ushort out_count;
    ushort master_flags;
    ushort reserved;
}

align(1) struct MlChanWrite {
    align(1):
    ushort chan_id;
    ubyte  data_type;
    ubyte  reserved;
    uint   raw_u32;
}

align(1) struct MlCycleInHdr {
    align(1):
    uint   seq32;
    uint   manifest_hash32;
    uint   scan_us;
    uint   uptime_sec;
    ushort node_flags;
    ushort channel_count;
}

align(1) struct MlSafeOffAck {
    align(1):
    ushort node_flags;
    ushort reserved;
    uint   manifest_hash32;
}

align(1) struct MlRpcCall {
    align(1):
    uint     req_id32;
    ushort   rpc_id;
    ubyte    arg_count;
    ubyte[4] arg_types;
    ubyte    reserved;
    uint[4]  args_raw;
}

align(1) struct MlRpcResp {
    align(1):
    uint     req_id32;
    ushort   rpc_id;
    ubyte    status_code;
    ubyte    reserved;
    int      result_i32;
    float    result_f32;
    char[48] msg;
}

align(1) struct MlBurstChunkHdr {
    align(1):
    uint   req_id32;
    ushort chan_id;
    ushort total_samples;
    ushort chunk_offset;
    ushort chunk_count;
    uint   sample_interval_us;
    uint   actual_span_us;
}

static assert(MlHeader.sizeof          == 16);
static assert(MlHelloPayload.sizeof    == 56);
static assert(MlManifestReq.sizeof     == 8);
static assert(MlManifestRespHdr.sizeof == 12);
static assert(MlSlotDesc.sizeof        == 28);
static assert(MlChanDesc.sizeof        == 40);
static assert(MlParamDesc.sizeof       == 84);
static assert(MlRpcDesc.sizeof         == 80);
static assert(MlAssignIp.sizeof        == 16);
static assert(MlAssignIpAck.sizeof     == 12);
static assert(MlConfigureHdr.sizeof    == 12);
static assert(MlParamWriteItem.sizeof  == 8);
static assert(MlConfigureAck.sizeof    == 12);
static assert(MlCycleOutHdr.sizeof     == 16);
static assert(MlChanWrite.sizeof       == 8);
static assert(MlCycleInHdr.sizeof      == 20);
static assert(MlSafeOffAck.sizeof      == 8);
static assert(MlRpcCall.sizeof         == 28);
static assert(MlRpcResp.sizeof         == 64);
static assert(MlBurstChunkHdr.sizeof   == 20);

// =========================================================================
// @nogc nothrow Wire Helpers
// =========================================================================

ushort mlCrc16Ccitt(const(ubyte)[] data) pure nothrow @nogc {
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

uint mlFnv1a32Update(uint h, const(void)* data, size_t len) pure nothrow @nogc {
    auto p = cast(const(ubyte)*)data;
    for (size_t i = 0; i < len; i++) {
        h ^= cast(uint)p[i];
        h *= 16777619U;
    }
    return h;
}

uint mlPackF32(float v) nothrow @nogc {
    uint u = 0;
    memcpy(&u, &v, uint.sizeof);
    return u;
}

float mlUnpackF32(uint u) nothrow @nogc {
    float v = 0.0f;
    memcpy(&v, &u, float.sizeof);
    return v;
}

uint mlPackI32(int v) nothrow @nogc {
    uint u = 0;
    memcpy(&u, &v, uint.sizeof);
    return u;
}

int mlUnpackI32(uint u) nothrow @nogc {
    int v = 0;
    memcpy(&v, &u, int.sizeof);
    return v;
}

bool mlDataTypeIsOutput(ubyte dt) pure nothrow @nogc {
    return dt == ML_DTYPE_BOOL_OUT ||
           dt == ML_DTYPE_INT32_OUT ||
           dt == ML_DTYPE_UINT32_OUT ||
           dt == ML_DTYPE_FLOAT32_OUT;
}

string mlDataTypeToString(ubyte dt) pure nothrow @nogc {
    switch (dt) {
        case ML_DTYPE_BOOL_IN:     return "BOOL_IN";
        case ML_DTYPE_BOOL_OUT:    return "BOOL_OUT";
        case ML_DTYPE_INT32_IN:    return "INT32_IN";
        case ML_DTYPE_INT32_OUT:   return "INT32_OUT";
        case ML_DTYPE_UINT32_IN:   return "UINT32_IN";
        case ML_DTYPE_UINT32_OUT:  return "UINT32_OUT";
        case ML_DTYPE_FLOAT32_IN:  return "FLOAT32_IN";
        case ML_DTYPE_FLOAT32_OUT: return "FLOAT32_OUT";
        default:                   return "FLOAT32_IN";
    }
}

string mlModuleKindToString(ubyte mk) pure nothrow @nogc {
    switch (mk) {
        case ML_MOD_DI:          return "DI";
        case ML_MOD_DO:          return "DO";
        case ML_MOD_COMBO_DIO:   return "COMBO_DIO";
        case ML_MOD_AI:          return "AI";
        case ML_MOD_AO:          return "AO";
        case ML_MOD_COMBO_AIO:   return "COMBO_AIO";
        case ML_MOD_RTD:         return "RTD";
        case ML_MOD_THM:         return "THM";
        case ML_MOD_NTC:         return "NTC";
        case ML_MOD_HSC:         return "HSC";
        case ML_MOD_PWM:         return "PWM";
        case ML_MOD_CPU_GATEWAY: return "CPU_GATEWAY";
        case ML_MOD_MOTION:      return "MOTION";
        default:                 return "GENERIC";
    }
}

string mlParamTypeToString(ubyte pt) pure nothrow @nogc {
    switch (pt) {
        case ML_PTYPE_INT32:   return "INT32";
        case ML_PTYPE_FLOAT32: return "FLOAT32";
        case ML_PTYPE_ENUM_U8: return "ENUM_U8";
        default:               return "FLOAT32";
    }
}

string mlRpcArgTypeToString(ubyte at) pure nothrow @nogc {
    switch (at) {
        case ML_ARG_INT32:   return "INT32";
        case ML_ARG_FLOAT32: return "FLOAT32";
        default:             return "NONE";
    }
}

alias mlDtypeIsOutput = mlDataTypeIsOutput;
alias mlDtypeToString = mlDataTypeToString;

string mlFormatUidHex(ulong uid) pure nothrow {
    static immutable char[16] HEX = "0123456789ABCDEF";
    char[16] buf;
    for (int i = 15; i >= 0; i--) {
        buf[i] = HEX[cast(size_t)(uid & 0xFUL)];
        uid >>= 4;
    }
    return buf.idup;
}

bool mlParseUidHex(string s, out ulong outUid) pure nothrow @nogc {
    outUid = 0;
    size_t start = 0;
    while (start < s.length && (s[start] == ' ' || s[start] == '\t')) start++;
    size_t end = s.length;
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t')) end--;
    if (end - start >= 2 && s[start] == '0' && (s[start + 1] == 'x' || s[start + 1] == 'X')) {
        start += 2;
    }
    if (end <= start || (end - start) > 16) return false;
    ulong acc = 0;
    for (size_t i = start; i < end; i++) {
        char c = s[i];
        ulong nib = 0;
        if (c >= '0' && c <= '9') nib = cast(ulong)(c - '0');
        else if (c >= 'a' && c <= 'f') nib = cast(ulong)(10 + (c - 'a'));
        else if (c >= 'A' && c <= 'F') nib = cast(ulong)(10 + (c - 'A'));
        else return false;
        acc = (acc << 4) | nib;
    }
    outUid = acc;
    return acc != 0;
}

bool mlIsSafeValParam(ushort paramId) pure nothrow @nogc {
    return (paramId & ML_SAFE_VAL_PARAM_BASE) != 0;
}

ushort mlSafeValChanId(ushort paramId) pure nothrow @nogc {
    return cast(ushort)(paramId & cast(ushort)(~ML_SAFE_VAL_PARAM_BASE));
}

ushort mlMakeSafeValParamId(ushort chanId) pure nothrow @nogc {
    return cast(ushort)(ML_SAFE_VAL_PARAM_BASE | (chanId & cast(ushort)(~ML_SAFE_VAL_PARAM_BASE)));
}

bool mlParseIpv4Be(const(char)[] s, out uint outBe) pure nothrow @nogc {
    outBe = 0;
    size_t i = 0;
    while (i < s.length && (s[i] == ' ' || s[i] == '\t')) i++;
    size_t end = s.length;
    while (end > i && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\0')) end--;
    if (i >= end) return false;

    ubyte[4] octets;
    for (int part = 0; part < 4; part++) {
        if (i >= end || s[i] < '0' || s[i] > '9') return false;
        uint val = 0;
        size_t digits = 0;
        while (i < end && s[i] >= '0' && s[i] <= '9') {
            val = val * 10U + cast(uint)(s[i] - '0');
            if (val > 255U) return false;
            i++;
            digits++;
        }
        if (digits == 0) return false;
        octets[part] = cast(ubyte)val;
        if (part < 3) {
            if (i >= end || s[i] != '.') return false;
            i++;
        }
    }
    if (i != end) return false;
    uint res = cast(uint)octets[0]
             | (cast(uint)octets[1] << 8)
             | (cast(uint)octets[2] << 16)
             | (cast(uint)octets[3] << 24);
    outBe = res;
    return res != 0 && res != 0xFFFFFFFFU;
}

uint mlParseIpv4Be(const(char)[] s) pure nothrow @nogc {
    uint outBe = 0;
    return mlParseIpv4Be(s, outBe) ? outBe : 0U;
}

size_t mlFormatIpv4BeBuf(uint ipv4Be, ref char[16] buf) pure nothrow @nogc {
    buf[] = '\0';
    ubyte[4] b = [
        cast(ubyte)(ipv4Be & 0xFFU),
        cast(ubyte)((ipv4Be >> 8) & 0xFFU),
        cast(ubyte)((ipv4Be >> 16) & 0xFFU),
        cast(ubyte)((ipv4Be >> 24) & 0xFFU)
    ];
    size_t pos = 0;
    for (int part = 0; part < 4; part++) {
        uint v = b[part];
        if (v >= 100U) {
            buf[pos++] = cast(char)('0' + (v / 100U));
            buf[pos++] = cast(char)('0' + ((v / 10U) % 10U));
            buf[pos++] = cast(char)('0' + (v % 10U));
        } else if (v >= 10U) {
            buf[pos++] = cast(char)('0' + (v / 10U));
            buf[pos++] = cast(char)('0' + (v % 10U));
        } else {
            buf[pos++] = cast(char)('0' + v);
        }
        if (part < 3) buf[pos++] = '.';
    }
    return pos;
}

string mlFormatIpv4Be(uint ipv4Be) nothrow {
    char[16] buf;
    size_t n = mlFormatIpv4BeBuf(ipv4Be, buf);
    return buf[0 .. n].idup;
}

void mlCopyFixedStr(char[] dst, const(char)[] src) pure nothrow @nogc {
    foreach (ref c; dst) c = '\0';
    if (dst.length == 0 || src.length == 0) return;
    size_t maxCopy = dst.length - 1;
    size_t n = src.length < maxCopy ? src.length : maxCopy;
    for (size_t i = 0; i < n; i++) dst[i] = src[i];
}

string mlFixedStrToString(const(char)[] raw) pure {
    size_t end = 0;
    while (end < raw.length && raw[end] != '\0') end++;
    return raw[0 .. end].idup.strip();
}

size_t mlCycleInValuesOffset(ushort channelCount) pure nothrow @nogc {
    size_t alignedFaults = (cast(size_t)channelCount + 3U) & ~cast(size_t)3U;
    return MlCycleInHdr.sizeof + alignedFaults;
}

size_t mlCycleInPayloadBytes(ushort channelCount) pure nothrow @nogc {
    return mlCycleInValuesOffset(channelCount) + cast(size_t)channelCount * uint.sizeof;
}

bool mlHasMagic(const(ubyte)[] buf) nothrow @nogc {
    if (buf.length < 2) return false;
    ushort m = cast(ushort)(cast(ushort)buf[0] | (cast(ushort)buf[1] << 8));
    return m == MECHLINK_MAGIC;
}

size_t mlBuildFrame(
    ubyte[] outBuf,
    ubyte opcode,
    ushort flags,
    ulong uid64,
    const(void)* payload,
    ushort payloadLen
) nothrow @nogc {
    size_t total = MECHLINK_HEADER_BYTES + cast(size_t)payloadLen + MECHLINK_CRC_BYTES;
    if (outBuf.length < total || total > MECHLINK_MAX_UDP_BYTES) return 0;

    MlHeader hdr;
    hdr.magic       = MECHLINK_MAGIC;
    hdr.proto_ver   = MECHLINK_PROTO_VER;
    hdr.opcode      = opcode;
    hdr.flags       = flags;
    hdr.payload_len = payloadLen;
    hdr.uid64       = uid64;

    memcpy(outBuf.ptr, &hdr, MlHeader.sizeof);
    if (payloadLen > 0 && payload !is null) {
        memcpy(outBuf.ptr + MlHeader.sizeof, payload, payloadLen);
    }

    ushort crc = mlCrc16Ccitt(outBuf[0 .. MlHeader.sizeof + payloadLen]);
    outBuf[MlHeader.sizeof + payloadLen]     = cast(ubyte)(crc & 0xFF);
    outBuf[MlHeader.sizeof + payloadLen + 1] = cast(ubyte)((crc >> 8) & 0xFF);
    return total;
}

bool mlValidateFrame(
    const(ubyte)[] buf,
    out MlHeader outHdr,
    out const(ubyte)[] outPayload
) nothrow @nogc {
    outHdr = MlHeader.init;
    outPayload = null;
    if (buf.length < MECHLINK_HEADER_BYTES + MECHLINK_CRC_BYTES || buf.length > MECHLINK_MAX_UDP_BYTES) {
        return false;
    }

    MlHeader hdr;
    memcpy(&hdr, buf.ptr, MlHeader.sizeof);
    if (hdr.magic != MECHLINK_MAGIC || hdr.proto_ver != MECHLINK_PROTO_VER) {
        return false;
    }

    size_t expected = MECHLINK_HEADER_BYTES + cast(size_t)hdr.payload_len + MECHLINK_CRC_BYTES;
    if (buf.length != expected) return false;

    ushort rxCrc = cast(ushort)(cast(ushort)buf[$ - 2] | (cast(ushort)buf[$ - 1] << 8));
    ushort calc  = mlCrc16Ccitt(buf[0 .. $ - 2]);
    if (rxCrc != calc) return false;

    outHdr = hdr;
    if (hdr.payload_len > 0) {
        outPayload = buf[MlHeader.sizeof .. MlHeader.sizeof + hdr.payload_len];
    }
    return true;
}

// ============================================================================
// Pure @nogc nothrow COBS Framing + CRC-16-CCITT Validation
// Rejects 0-byte, embedded-0x00, truncated code blocks, oversize, & bit-flips
// ============================================================================

enum size_t MECHLINK_MAX_COBS_BYTES = MECHLINK_MAX_UDP_BYTES + (MECHLINK_MAX_UDP_BYTES / 254) + 4;

size_t mlCobsEncode(const(ubyte)[] input, ubyte[] output) pure nothrow @nogc {
    if (input.length == 0 || input.length > MECHLINK_MAX_UDP_BYTES) return 0;
    const size_t minCap = input.length + (input.length / 254U) + 2U;
    if (output.length < minCap) return 0;

    size_t readIdx  = 0;
    size_t writeIdx = 1;
    size_t codeIdx  = 0;
    ubyte  code     = 1;

    while (readIdx < input.length) {
        if (input[readIdx] == 0) {
            output[codeIdx] = code;
            code = 1;
            codeIdx = writeIdx++;
            if (writeIdx > output.length) return 0;
            readIdx++;
        } else {
            if (writeIdx >= output.length) return 0;
            output[writeIdx++] = input[readIdx++];
            code++;
            if (code == 0xFF && readIdx < input.length) {
                output[codeIdx] = code;
                code = 1;
                codeIdx = writeIdx++;
                if (writeIdx > output.length) return 0;
            }
        }
    }
    output[codeIdx] = code;
    return writeIdx;
}

size_t mlCobsEncodeWithDelim(const(ubyte)[] input, ubyte[] output) pure nothrow @nogc {
    if (output.length < 2) return 0;
    size_t encLen = mlCobsEncode(input, output[0 .. $ - 1]);
    if (encLen == 0 || encLen >= output.length) return 0;
    output[encLen] = 0x00;
    return encLen + 1;
}

size_t mlCobsDecode(const(ubyte)[] rawInput, ubyte[] output) pure nothrow @nogc {
    const(ubyte)[] input = rawInput;
    if (input.length > 0 && input[$ - 1] == 0x00) {
        input = input[0 .. $ - 1];
    }
    if (input.length < 2 || input.length > MECHLINK_MAX_COBS_BYTES || output.length == 0) {
        return 0;
    }

    size_t readIdx  = 0;
    size_t writeIdx = 0;

    while (readIdx < input.length) {
        const ubyte code = input[readIdx];
        if (code == 0) return 0; // Embedded 0x00 inside COBS payload is always invalid
        if (readIdx + cast(size_t)code > input.length) return 0; // Truncated block!
        readIdx++;

        const size_t dataBytes = cast(size_t)code - 1U;
        if (writeIdx + dataBytes > output.length) return 0; // Output overflow!
        for (size_t i = 0; i < dataBytes; ++i) {
            const ubyte b = input[readIdx++];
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

bool mlValidateCobsFrame(
    const(ubyte)[] cobsBytes,
    ubyte[] decodeScratch,
    out MlHeader outHdr,
    out const(ubyte)[] outPayload
) nothrow @nogc {
    outHdr = MlHeader.init;
    outPayload = null;
    if (decodeScratch.length < MECHLINK_MAX_UDP_BYTES) return false;
    const size_t decLen = mlCobsDecode(cobsBytes, decodeScratch);
    if (decLen == 0 || decLen > MECHLINK_MAX_UDP_BYTES) return false;
    return mlValidateFrame(decodeScratch[0 .. decLen], outHdr, outPayload);
}
