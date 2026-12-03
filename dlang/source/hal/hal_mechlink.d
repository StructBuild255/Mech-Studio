module hal.hal_mechlink;

/*
 * ============================================================================
 * MechLink v1 — Pure-Ethernet Smart Edge Coordinator (`hal_mechlink.d`)
 * ============================================================================
 * Manages discovery, self-describing 4-section Manifest fetch, deterministic
 * rack Slot IP assignment (192.168.77.(10 + slot)), edge slice parameter
 * configuration, cyclic 32-bit BOOL/INT32/UINT32/FLOAT32 seqlock GVL I/O
 * with per-channel hardware fault quality propagation, and async RPC + Burst
 * Scope waveform capture over Dedicated Local I/O (:12077).
 *
 * Strict Lock Hierarchy (deadlock-free):
 *   g_db_mutex -> g_mm_mutex -> g_ml_mutex -> g_sniffer_mutex
 * No function in this module ever acquires g_mm_mutex or g_db_mutex while
 * holding g_ml_mutex.
 * ============================================================================
 */

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.time : MonoTime, dur;
import core.stdc.string : memcpy, memset;
import core.sys.posix.arpa.inet : inet_addr, htonl, ntohl;
import etc.c.sqlite3;

import std.algorithm : sort, min, max;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isNaN, isFinite;
import std.string : strip, toLower, toUpper, toStringz, fromStringz;

private import shm_layout;
private import shm_gvl;
private import scheduler : g_cyclic_enabled, g_safe_mode;
private import runtime.so_compiler : g_block_mutex;
private import runtime.sdk_codegen : generateMechSdkFiles;
private import storage.schema_migrate : g_db, g_db_mutex, g_devices_mutex, g_devices, DeviceDef, g_families, FamilyDef, ensureDevicesMutex;
private import hal.mechlink_proto;
private import hal.hal_mech_mini : DedicatedIoNic,
                                   getDedicatedIoNicsSnapshot,
                                   copyDedicatedIoNicsToBuf,
                                   getMechMiniTakenSlotsAndIps,
                                   drainSharedUdpSocketOnce,
                                   sendSharedDedicatedUdp,
                                   isSharedMechTestLoopbackMode,
                                   getSharedMechUdpBoundPort,
                                   getUnassignedPortBeaconsJson,
                                   getMechMiniDroppedNonIoPackets,
                                   getSharedUdpPacketCounters;

struct MechLinkSlotRuntime {
    ubyte  slot_idx;
    ubyte  module_kind;
    ubyte  channel_count;
    ubyte  param_count;
    uint   module_code;
    string module_name;
}

struct MechLinkChannelRuntime {
    ushort chan_id;
    ubyte  slot_idx;
    ubyte  phys_ch;
    ubyte  data_type;
    ubyte  flags;
    string default_name;
    string tag_name;
    string unit_str;
    ubyte  fault_bits  = 0;
    bool   forced      = false;
    double forced_val  = 0.0;
    double safe_val    = 0.0;
    double live_val        = 0.0;
    uint   raw_u32         = 0;
    int    shm_slot        = -1;
    uint   last_tx_raw_u32 = 0;
    bool   last_tx_forced  = false;
    bool   has_tx_prev     = false;
}

struct MechLinkParamRuntime {
    ushort param_id;
    ubyte  slot_idx;
    ubyte  phys_ch;
    ubyte  param_type;
    ubyte  flags;
    float  default_val = 0.0f;
    float  min_val     = 0.0f;
    float  max_val     = 0.0f;
    string name;
    string unit_or_enum_csv;
    bool   has_override = false;
    double current_val  = 0.0;
}

struct MechLinkRpcRuntime {
    ushort   rpc_id;
    ubyte    arg_count;
    ubyte[4] arg_types;
    string   name;
    string   summary;
}

struct MechLinkRpcResult {
    uint   req_id32      = 0;
    ushort rpc_id        = 0;
    bool   completed     = false;
    ubyte  status_code   = 0;
    int    result_i32    = 0;
    float  result_f32    = 0.0f;
    string msg           = "";
    ulong  completed_ms  = 0;
}

struct MechLinkBurstCapture {
    uint    req_id32           = 0;
    ushort  chan_id            = 0;
    ushort  total_samples      = 0;
    ushort  received_samples   = 0;
    uint    sample_interval_us = 0;
    uint    actual_span_us     = 0;
    bool    complete           = false;
    ulong   updated_ms         = 0;
    float[] samples;
}

struct MechLinkDiagSnapshot {
    bool   found            = false;
    int    slot_num         = 0;
    string io_ifname        = "";
    string assigned_ip      = "";
    string uid_hex          = "";
    string node_model       = "";
    string endpoint         = "";
    ushort udp_port         = MECHLINK_UDP_PORT;
    string endpoint_display = "";
    bool   online           = false;
    double rtt_ms           = 0.0;
    ulong  rx_ok_count      = 0;
    ulong  crc_err_count    = 0;
    ulong  timeout_count    = 0;
    string watchdog_state   = "UNLEASED";
    ushort lease_timeout_ms = MECHLINK_DEFAULT_LEASE_MS;
    uint   scan_us          = 0;
    bool   base_24v_ok      = false;
}

struct MechLinkNodeRuntime {
    ulong  uid64;
    string uid_hex;
    bool   adopted          = false;
    int    slot_num         = 0;
    string alias_name       = "";
    string family_name      = "";
    string node_model       = "";
    string fw_version       = "";
    string mac_str          = "";

    string io_ifname        = "";
    int    io_ifindex       = 0;
    string assigned_ip      = "";
    string reported_ip      = "";
    string endpoint         = "";
    uint   assigned_ipv4_be = 0;
    uint   reported_ipv4_be = 0;
    uint   endpoint_ipv4_be = 0;
    ushort udp_port         = MECHLINK_UDP_PORT;
    DedicatedIoNic last_nic;

    uint   manifest_hash32         = 0;
    uint   fetched_manifest_hash32 = 0;
    bool   manifest_complete       = false;
    ushort expected_slots          = 0;
    ushort expected_channels       = 0;
    ushort expected_params         = 0;
    ushort expected_rpcs           = 0;

    ubyte  fetch_section        = 0;
    ushort fetch_next_idx       = 0;
    ulong  last_manifest_req_ms = 0;
    MechLinkSlotRuntime[]    pending_slots;
    MechLinkChannelRuntime[] pending_channels;
    MechLinkParamRuntime[]   pending_params;
    MechLinkRpcRuntime[]     pending_rpcs;

    MechLinkSlotRuntime[]    slots;
    MechLinkChannelRuntime[] channels;
    MechLinkParamRuntime[]   params;
    MechLinkRpcRuntime[]     rpcs;

    string[ushort] saved_tag_aliases;
    bool[ushort]   saved_forced_flags;
    double[ushort] saved_forced_vals;
    double[ushort] saved_safe_vals;
    double[ushort] saved_param_overrides;

    uint   local_config_gen32    = 1;
    uint   acked_config_gen32    = 0;
    uint   reported_config_gen32 = 0;
    ulong  last_config_tx_ms     = 0;
    ushort config_next_item_idx  = 0;
    ushort config_total_items    = 0;

    ushort lease_timeout_ms   = MECHLINK_DEFAULT_LEASE_MS;
    ushort node_flags         = 0;
    uint   scan_us            = 0;
    uint   uptime_sec         = 0;
    uint   cycle_seq32          = 0;
    bool   clear_trips_next     = false;
    ushort last_tx_master_flags = 0;
    bool   has_tx_cycle         = false;

    bool   online             = false;
    ulong  last_seen_mono_ms  = 0;
    ulong  last_lease_mono_ms = 0;
    ulong  last_tx_mono_ms    = 0;
    ulong  last_tx_mono_us    = 0;
    ulong  last_io_tx_mono_ms = 0;
    ulong  last_assign_ms     = 0;
    bool   awaiting_ack       = false;
    bool   db_sync_needed     = false;
    bool   shm_rebind_needed  = false;
    bool   force_map_dirty    = false;

    double rtt_ms        = 0.0;
    ulong  rx_ok_count   = 0;
    ulong  crc_err_count = 0;
    ulong  timeout_count = 0;

    int slot_online   = -1;
    int slot_safe_off = -1;
    int slot_base_24v = -1;
    int slot_scan_us  = -1;

    uint                 next_rpc_req_id = 1;
    bool                 rpc_in_flight   = false;
    ulong                rpc_started_ms  = 0;
    MechLinkRpcResult    last_rpc;
    MechLinkBurstCapture last_burst;
}

private __gshared Mutex g_ml_mutex;
private __gshared Condition g_ml_rpc_cond;
private __gshared MechLinkNodeRuntime[ulong] g_ml_nodes;
private __gshared ulong g_last_ml_recovery_whoami_ms = 0;

enum size_t MECHLINK_MAX_NODES_CAP       = 64;
enum size_t MECHLINK_MAX_OVERRIDE_AA_CAP = 256;

void ensureMechLinkMutex() nothrow {
    if (g_ml_mutex is null) {
        try {
            g_ml_mutex    = newPiMutex();
            g_ml_rpc_cond = new Condition(g_ml_mutex);
        } catch (Throwable) {}
    } else if (g_ml_rpc_cond is null) {
        try { g_ml_rpc_cond = new Condition(g_ml_mutex); } catch (Throwable) {}
    }
}

private void putBoundedUshortMap(V)(ref V[ushort] aa, ushort k, V v, size_t maxCap = MECHLINK_MAX_OVERRIDE_AA_CAP) nothrow {
    try {
        if ((k in aa) !is null || aa.length < maxCap) {
            aa[k] = v;
        }
    } catch (Throwable) {}
}

private bool ensureMechLinkNodeCapacityLocked(ulong incomingUid) nothrow {
    try {
        if ((incomingUid in g_ml_nodes) !is null) return true;
        if (g_ml_nodes.length < MECHLINK_MAX_NODES_CAP) return true;
        ulong evictUid = 0;
        bool foundEvict = false;
        ulong oldestMs = ulong.max;
        foreach (uid, ref n; g_ml_nodes) {
            if (!n.adopted && !n.online && n.last_seen_mono_ms <= oldestMs) {
                oldestMs   = n.last_seen_mono_ms;
                evictUid   = uid;
                foundEvict = true;
            }
        }
        if (!foundEvict) {
            oldestMs = ulong.max;
            foreach (uid, ref n; g_ml_nodes) {
                if (!n.adopted && n.last_seen_mono_ms <= oldestMs) {
                    oldestMs   = n.last_seen_mono_ms;
                    evictUid   = uid;
                    foundEvict = true;
                }
            }
        }
        if (foundEvict) {
            g_ml_nodes.remove(evictUid);
            return true;
        }
    } catch (Throwable) {}
    return false;
}

private void refreshMechLinkIpv4Cache(ref MechLinkNodeRuntime n) nothrow @nogc {
    n.assigned_ipv4_be = mlParseIpv4Be(n.assigned_ip);
    n.reported_ipv4_be = mlParseIpv4Be(n.reported_ip);
    n.endpoint_ipv4_be = mlParseIpv4Be(n.endpoint);
}

private MechLinkNodeRuntime cloneMechLinkNodeLocked(const ref MechLinkNodeRuntime src) {
    MechLinkNodeRuntime dst;
    dst.uid64                  = src.uid64;
    dst.uid_hex                = src.uid_hex;
    dst.adopted                = src.adopted;
    dst.slot_num               = src.slot_num;
    dst.alias_name             = src.alias_name;
    dst.family_name            = src.family_name;
    dst.node_model             = src.node_model;
    dst.fw_version             = src.fw_version;
    dst.mac_str                = src.mac_str;

    dst.io_ifname              = src.io_ifname;
    dst.io_ifindex             = src.io_ifindex;
    dst.assigned_ip            = src.assigned_ip;
    dst.reported_ip            = src.reported_ip;
    dst.endpoint               = src.endpoint;
    dst.assigned_ipv4_be       = src.assigned_ipv4_be;
    dst.reported_ipv4_be       = src.reported_ipv4_be;
    dst.endpoint_ipv4_be       = src.endpoint_ipv4_be;
    dst.udp_port               = src.udp_port;
    dst.last_nic               = src.last_nic;

    dst.manifest_hash32         = src.manifest_hash32;
    dst.fetched_manifest_hash32 = src.fetched_manifest_hash32;
    dst.manifest_complete       = src.manifest_complete;
    dst.expected_slots          = src.expected_slots;
    dst.expected_channels       = src.expected_channels;
    dst.expected_params         = src.expected_params;
    dst.expected_rpcs           = src.expected_rpcs;

    dst.fetch_section           = src.fetch_section;
    dst.fetch_next_idx          = src.fetch_next_idx;
    dst.last_manifest_req_ms    = src.last_manifest_req_ms;
    dst.pending_slots           = src.pending_slots.dup;
    dst.pending_channels        = src.pending_channels.dup;
    dst.pending_params          = src.pending_params.dup;
    dst.pending_rpcs            = src.pending_rpcs.dup;

    dst.slots                   = src.slots.dup;
    dst.channels                = src.channels.dup;
    dst.params                  = src.params.dup;
    dst.rpcs                    = src.rpcs.dup;

    foreach (k, v; src.saved_tag_aliases)     dst.saved_tag_aliases[k]     = v;
    foreach (k, v; src.saved_forced_flags)    dst.saved_forced_flags[k]    = v;
    foreach (k, v; src.saved_forced_vals)     dst.saved_forced_vals[k]     = v;
    foreach (k, v; src.saved_safe_vals)       dst.saved_safe_vals[k]       = v;
    foreach (k, v; src.saved_param_overrides) dst.saved_param_overrides[k] = v;

    dst.local_config_gen32    = src.local_config_gen32;
    dst.acked_config_gen32    = src.acked_config_gen32;
    dst.reported_config_gen32 = src.reported_config_gen32;
    dst.last_config_tx_ms     = src.last_config_tx_ms;
    dst.config_next_item_idx  = src.config_next_item_idx;
    dst.config_total_items    = src.config_total_items;

    dst.lease_timeout_ms   = src.lease_timeout_ms;
    dst.node_flags         = src.node_flags;
    dst.scan_us            = src.scan_us;
    dst.uptime_sec         = src.uptime_sec;
    dst.cycle_seq32          = src.cycle_seq32;
    dst.clear_trips_next     = src.clear_trips_next;
    dst.last_tx_master_flags = src.last_tx_master_flags;
    dst.has_tx_cycle         = src.has_tx_cycle;

    dst.online             = src.online;
    dst.last_seen_mono_ms  = src.last_seen_mono_ms;
    dst.last_lease_mono_ms = src.last_lease_mono_ms;
    dst.last_tx_mono_ms    = src.last_tx_mono_ms;
    dst.last_tx_mono_us    = src.last_tx_mono_us;
    dst.last_io_tx_mono_ms = src.last_io_tx_mono_ms;
    dst.last_assign_ms     = src.last_assign_ms;
    dst.awaiting_ack       = src.awaiting_ack;
    dst.db_sync_needed     = src.db_sync_needed;
    dst.shm_rebind_needed  = src.shm_rebind_needed;
    dst.force_map_dirty    = src.force_map_dirty;

    dst.rtt_ms        = src.rtt_ms;
    dst.rx_ok_count   = src.rx_ok_count;
    dst.crc_err_count = src.crc_err_count;
    dst.timeout_count = src.timeout_count;

    dst.slot_online   = src.slot_online;
    dst.slot_safe_off = src.slot_safe_off;
    dst.slot_base_24v = src.slot_base_24v;
    dst.slot_scan_us  = src.slot_scan_us;

    dst.next_rpc_req_id = src.next_rpc_req_id;
    dst.rpc_in_flight   = src.rpc_in_flight;
    dst.rpc_started_ms  = src.rpc_started_ms;
    dst.last_rpc        = src.last_rpc;
    dst.last_burst.req_id32           = src.last_burst.req_id32;
    dst.last_burst.chan_id            = src.last_burst.chan_id;
    dst.last_burst.total_samples      = src.last_burst.total_samples;
    dst.last_burst.received_samples   = src.last_burst.received_samples;
    dst.last_burst.sample_interval_us = src.last_burst.sample_interval_us;
    dst.last_burst.actual_span_us     = src.last_burst.actual_span_us;
    dst.last_burst.complete           = src.last_burst.complete;
    dst.last_burst.updated_ms         = src.last_burst.updated_ms;
    dst.last_burst.samples            = src.last_burst.samples.dup;
    return dst;
}

private ulong mlNowMonoMs() nothrow @nogc {
    return cast(ulong)MonoTime.currTime.ticks * 1_000UL / cast(ulong)MonoTime.ticksPerSecond;
}

private ulong mlNowMonoUs() nothrow @nogc {
    return cast(ulong)MonoTime.currTime.ticks * 1_000_000UL / cast(ulong)MonoTime.ticksPerSecond;
}

private string colTextMl(sqlite3_stmt* stmt, int idx) {
    auto p = sqlite3_column_text(stmt, idx);
    if (p is null) return "";
    return fromStringz(cast(const(char)*)p).idup;
}

string sanitizeMechLinkIdentifier(string raw) {
    char[] buf;
    bool prevUnderscore = false;
    foreach (char c; raw.strip()) {
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            buf ~= c;
            prevUnderscore = false;
        } else if (c >= 'A' && c <= 'Z') {
            buf ~= cast(char)(c + 32);
            prevUnderscore = false;
        } else if (!prevUnderscore && buf.length > 0) {
            buf ~= '_';
            prevUnderscore = true;
        }
    }
    while (buf.length > 0 && buf[$ - 1] == '_') {
        buf = buf[0 .. $ - 1];
    }
    if (buf.length > 0 && buf[0] >= '0' && buf[0] <= '9') {
        buf = "n_" ~ buf;
    }
    if (buf.length > 40) buf = buf[0 .. 40];
    return cast(string)buf;
}

private bool mlIsLeaseExpired(const ref MechLinkNodeRuntime n, ulong nowMs) pure nothrow @nogc {
    if (!n.online) return true;
    if ((n.node_flags & ML_NODE_FLAG_LEASED) == 0) return false;
    if (n.last_lease_mono_ms == 0) return true;
    ulong budget = cast(ulong)max(cast(int)n.lease_timeout_ms, cast(int)MECHLINK_MIN_LEASE_MS);
    return nowMs > n.last_lease_mono_ms && (nowMs - n.last_lease_mono_ms) > budget;
}

private string mlWatchdogState(const ref MechLinkNodeRuntime n, ulong nowMs) pure nothrow {
    if (!n.online) {
        return n.adopted ? "TRIPPED" : "OFFLINE";
    }
    bool exp = mlIsLeaseExpired(n, nowMs);
    if ((n.node_flags & ML_NODE_FLAG_WATCHDOG_TRIPPED) != 0 || exp) {
        return "TRIPPED";
    }
    if ((n.node_flags & ML_NODE_FLAG_LEASED) != 0 && (n.node_flags & ML_NODE_FLAG_SAFE_OFF_ACTIVE) == 0) {
        return "ACTIVE_LEASE";
    }
    if ((n.node_flags & ML_NODE_FLAG_SAFE_OFF_ACTIVE) != 0) {
        return "SAFE_OFF";
    }
    return "UNLEASED";
}

private string mlChannelGvlVarType(ubyte dtype) pure nothrow {
    switch (dtype) {
        case ML_DTYPE_BOOL_IN:
        case ML_DTYPE_BOOL_OUT:
            return "bool";
        case ML_DTYPE_FLOAT32_IN:
        case ML_DTYPE_FLOAT32_OUT:
            return "float";
        default:
            return "int";
    }
}

private string mlChannelGvlAccessScope(ubyte dtype) pure nothrow {
    return mlDtypeIsOutput(dtype) ? "read_write" : "read_only";
}

private void setShmSlotQuality(int slotIdx, ubyte qual) nothrow @nogc {
    if (g_mech_shm is null || slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[slotIdx];
    if (slot.quality == qual) return;
    shmBeginSlotWrite(slot);
    slot.quality = qual;
    shmEndSlotWrite(slot);
}

private int clampDoubleToI32(double val) pure nothrow @nogc {
    if (!isFinite(val)) return 0;
    if (val <= cast(double)int.min) return int.min;
    if (val >= cast(double)int.max) return int.max;
    return cast(int)val;
}

private uint clampDoubleToU32(double val) pure nothrow @nogc {
    if (!isFinite(val) || val <= 0.0) return 0U;
    if (val >= cast(double)uint.max) return uint.max;
    return cast(uint)val;
}

private long clampDoubleToI64(double val) pure nothrow @nogc {
    if (!isFinite(val)) return 0L;
    if (val <= -9.2233720368547748e18) return long.min;
    if (val >= 9.2233720368547748e18) return long.max;
    return cast(long)val;
}

private double unpackChannelRawToDouble(ubyte dtype, uint raw) nothrow @nogc {
    switch (dtype) {
        case ML_DTYPE_BOOL_IN:
        case ML_DTYPE_BOOL_OUT:
            return raw != 0 ? 1.0 : 0.0;
        case ML_DTYPE_INT32_IN:
        case ML_DTYPE_INT32_OUT:
            return cast(double)mlUnpackI32(raw);
        case ML_DTYPE_UINT32_IN:
        case ML_DTYPE_UINT32_OUT:
            return cast(double)raw;
        case ML_DTYPE_FLOAT32_IN:
        case ML_DTYPE_FLOAT32_OUT: {
            float f = mlUnpackF32(raw);
            return isFinite(f) ? cast(double)f : 0.0;
        }
        default:
            return 0.0;
    }
}

private uint packChannelDoubleToRaw(ubyte dtype, double val) nothrow @nogc {
    if (!isFinite(val)) val = 0.0;
    switch (dtype) {
        case ML_DTYPE_BOOL_IN:
        case ML_DTYPE_BOOL_OUT:
            return val != 0.0 ? 1U : 0U;
        case ML_DTYPE_INT32_IN:
        case ML_DTYPE_INT32_OUT:
            return mlPackI32(clampDoubleToI32(val));
        case ML_DTYPE_UINT32_IN:
        case ML_DTYPE_UINT32_OUT:
            return clampDoubleToU32(val);
        case ML_DTYPE_FLOAT32_IN:
        case ML_DTYPE_FLOAT32_OUT:
            return mlPackF32(cast(float)val);
        default:
            return 0U;
    }
}

private uint packParamDoubleToRaw(ubyte ptype, double val) nothrow @nogc {
    if (!isFinite(val)) val = 0.0;
    if (ptype == ML_PTYPE_FLOAT32) {
        return mlPackF32(cast(float)val);
    }
    if (ptype == ML_PTYPE_ENUM_U8) {
        int iv = clampDoubleToI32(val);
        if (iv < 0) iv = 0;
        if (iv > 255) iv = 255;
        return cast(uint)iv;
    }
    return mlPackI32(clampDoubleToI32(val));
}

private void syncChannelForceFromShmLocked(ref MechLinkNodeRuntime n, ref MechLinkChannelRuntime ch) nothrow @nogc {
    if (g_mech_shm is null || ch.shm_slot < 0 || ch.shm_slot >= cast(int)MECH_MAX_GLOBALS) return;
    bool shmForced = atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[ch.shm_slot].forced) != 0;
    if (shmForced) {
        double fv = 0.0;
        if (ch.data_type == ML_DTYPE_BOOL_IN || ch.data_type == ML_DTYPE_BOOL_OUT) {
            fv = mech_gvl_get_bool_slot(ch.shm_slot) != 0 ? 1.0 : 0.0;
        } else if (ch.data_type == ML_DTYPE_FLOAT32_IN || ch.data_type == ML_DTYPE_FLOAT32_OUT) {
            fv = mech_gvl_get_float_slot(ch.shm_slot);
        } else {
            fv = cast(double)mech_gvl_get_int_slot(ch.shm_slot);
        }
        if (!isFinite(fv)) fv = 0.0;
        if (!ch.forced || ch.forced_val != fv) {
            ch.forced         = true;
            ch.forced_val     = fv;
            n.force_map_dirty = true;
            n.db_sync_needed  = true;
        }
        if (!mlDtypeIsOutput(ch.data_type)) {
            ch.live_val = fv;
        }
    } else if (ch.forced) {
        ch.forced         = false;
        ch.forced_val     = 0.0;
        n.force_map_dirty = true;
        n.db_sync_needed  = true;
        if (!mlDtypeIsOutput(ch.data_type)) {
            ch.live_val = unpackChannelRawToDouble(ch.data_type, ch.raw_u32);
        }
    }
}

private void syncNodeSavedForceMapLocked(ref MechLinkNodeRuntime n) nothrow {
    if (!n.force_map_dirty) return;
    try {
        n.saved_forced_flags.clear();
        n.saved_forced_vals.clear();
        foreach (ref ch; n.channels) {
            if (ch.forced) {
                putBoundedUshortMap(n.saved_forced_flags, ch.chan_id, true);
                putBoundedUshortMap(n.saved_forced_vals,  ch.chan_id, ch.forced_val);
            }
        }
        n.force_map_dirty = false;
    } catch (Throwable) {}
}

private void pushMechLinkInputsToShmLocked(ref MechLinkNodeRuntime n) nothrow {
    if (g_mech_shm is null || !n.adopted) return;

    ulong nowMs = mlNowMonoMs();
    bool leaseExp = mlIsLeaseExpired(n, nowMs);
    bool healthyComm = n.online && !leaseExp;
    ubyte diagQual = healthyComm ? GVL_QUALITY_GOOD : GVL_QUALITY_STALE;

    if (n.slot_online >= 0) {
        mech_gvl_set_bool_slot_with_quality(n.slot_online, n.online ? 1 : 0, GVL_QUALITY_GOOD);
    }
    if (n.slot_safe_off >= 0) {
        bool safeAct = !healthyComm || ((n.node_flags & ML_NODE_FLAG_SAFE_OFF_ACTIVE) != 0);
        mech_gvl_set_bool_slot_with_quality(n.slot_safe_off, safeAct ? 1 : 0, GVL_QUALITY_GOOD);
    }
    if (n.slot_base_24v >= 0) {
        bool b24 = n.online && ((n.node_flags & ML_NODE_FLAG_BASE_24V_ACTIVE) != 0);
        mech_gvl_set_bool_slot_with_quality(n.slot_base_24v, b24 ? 1 : 0, diagQual);
    }
    if (n.slot_scan_us >= 0) {
        mech_gvl_set_int_slot_with_quality(n.slot_scan_us, cast(long)n.scan_us, diagQual);
    }

    foreach (ref ch; n.channels) {
        if (ch.shm_slot < 0) continue;
        syncChannelForceFromShmLocked(n, ch);
        if (!healthyComm) {
            if (mlDtypeIsOutput(ch.data_type) && !ch.forced) {
                ch.live_val = ch.safe_val;
            }
            setShmSlotQuality(ch.shm_slot, GVL_QUALITY_STALE);
            continue;
        }
        if (!mlDtypeIsOutput(ch.data_type)) {
            double v = ch.forced ? ch.forced_val : ch.live_val;
            ubyte qual = (ch.fault_bits != 0 && !ch.forced) ? GVL_QUALITY_FAULT : GVL_QUALITY_GOOD;
            if (ch.data_type == ML_DTYPE_BOOL_IN) {
                mech_gvl_set_bool_slot_with_quality(ch.shm_slot, v != 0.0 ? 1 : 0, qual);
            } else if (ch.data_type == ML_DTYPE_FLOAT32_IN) {
                mech_gvl_set_float_slot_with_quality(ch.shm_slot, v, qual);
            } else {
                mech_gvl_set_int_slot_with_quality(ch.shm_slot, clampDoubleToI64(v), qual);
            }
        } else {
            setShmSlotQuality(ch.shm_slot, ch.fault_bits != 0 ? GVL_QUALITY_FAULT : GVL_QUALITY_GOOD);
        }
    }
}

// =========================================================================
// TRANSPORT HELPERS (Never lock g_mm_mutex while holding g_ml_mutex!)
// =========================================================================

private uint computeSlotIpv4Be(const ref DedicatedIoNic nic, int slotNum) pure nothrow @nogc {
    int clamped = slotNum < 1 ? 1 : (slotNum > 64 ? 64 : slotNum);
    uint subHost = ntohl(nic.subnet_be) & 0xFFFFFF00U;
    return htonl(subHost | cast(uint)(10 + clamped));
}

private bool selectNicForNode(const ref MechLinkNodeRuntime n, const(DedicatedIoNic)[] nics, out DedicatedIoNic outNic) nothrow @nogc {
    outNic = DedicatedIoNic.init;
    if (n.last_nic.ifindex > 0) {
        foreach (ref dn; nics) {
            if (dn.ifindex == n.last_nic.ifindex) { outNic = dn; return true; }
        }
    }
    if (n.io_ifindex > 0) {
        foreach (ref dn; nics) {
            if (dn.ifindex == n.io_ifindex) { outNic = dn; return true; }
        }
    }
    if (n.io_ifname.length > 0) {
        foreach (ref dn; nics) {
            if (dn.ifname == n.io_ifname) { outNic = dn; return true; }
        }
    }
    uint aBe = n.assigned_ipv4_be != 0 ? n.assigned_ipv4_be : mlParseIpv4Be(n.assigned_ip);
    if (aBe != 0 && aBe != 0xFFFFFFFFU) {
        foreach (ref dn; nics) {
            if ((aBe & dn.netmask_be) == dn.subnet_be) { outNic = dn; return true; }
        }
    }
    if (nics.length > 0) {
        outNic = nics[0];
        return true;
    }
    if (n.last_nic.ifindex > 0) {
        outNic = n.last_nic;
        return true;
    }
    return false;
}

private bool sendNodeUnicastLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic, const(ubyte)[] frame) nothrow @nogc {
    if (frame.length == 0 || nic.ifindex <= 0) return false;
    ushort dstPort = n.udp_port > 0 ? n.udp_port : MECHLINK_UDP_PORT;
    if (isSharedMechTestLoopbackMode()) {
        return sendSharedDedicatedUdp(nic, htonl(0x7F000001U), dstPort, frame);
    }
    uint ipBe = n.assigned_ipv4_be != 0
        ? n.assigned_ipv4_be
        : (n.reported_ipv4_be != 0 ? n.reported_ipv4_be : n.endpoint_ipv4_be);
    if (ipBe == 0) {
        string dstStr = n.assigned_ip.length > 0 ? n.assigned_ip : (n.reported_ip.length > 0 ? n.reported_ip : n.endpoint);
        ipBe = mlParseIpv4Be(dstStr);
    }
    if (ipBe == 0 || ipBe == 0xFFFFFFFFU) return false;
    return sendSharedDedicatedUdp(nic, ipBe, dstPort, frame);
}

private bool sendAssignIpLocked(
    ref MechLinkNodeRuntime n,
    const ref DedicatedIoNic nic,
    uint targetIpBe,
    ubyte rackSlot
) nothrow {
    MlAssignIp pl;
    pl.assigned_ipv4_be = targetIpBe;
    pl.subnet_mask_be   = nic.netmask_be != 0 ? nic.netmask_be : htonl(0xFFFFFF00U);
    pl.master_ipv4_be   = nic.host_ipv4_be;
    pl.rack_slot        = rackSlot;
    pl.flags            = 1;
    pl.lease_timeout_ms = n.lease_timeout_ms >= MECHLINK_MIN_LEASE_MS ? n.lease_timeout_ms : MECHLINK_DEFAULT_LEASE_MS;

    ubyte[64] frame;
    size_t flen = mlBuildFrame(frame[], ML_OP_ASSIGN_IP, 0, n.uid64, &pl, cast(ushort)MlAssignIp.sizeof);
    if (flen == 0) return false;

    n.assigned_ip    = mlFormatIpv4Be(targetIpBe);
    n.io_ifname      = nic.ifname;
    n.io_ifindex     = nic.ifindex;
    n.last_nic       = nic;
    n.last_assign_ms = mlNowMonoMs();
    refreshMechLinkIpv4Cache(n);

    ushort dstPort = n.udp_port > 0 ? n.udp_port : MECHLINK_UDP_PORT;
    if (isSharedMechTestLoopbackMode()) {
        return sendSharedDedicatedUdp(nic, htonl(0x7F000001U), dstPort, frame[0 .. flen]);
    }
    bool ok1 = (nic.bcast_be != 0 && nic.bcast_be != 0xFFFFFFFFU)
        ? sendSharedDedicatedUdp(nic, nic.bcast_be, dstPort, frame[0 .. flen])
        : false;
    bool ok2 = sendSharedDedicatedUdp(nic, htonl(0xFFFFFFFFU), dstPort, frame[0 .. flen]);
    return ok1 || ok2;
}

private uint allocateStagingIpForMechLinkBeLocked(
    const ref DedicatedIoNic nic,
    ulong forUid,
    const(uint)[] extraTakenIpsBe
) nothrow @nogc {
    uint subHost = ntohl(nic.subnet_be) & 0xFFFFFF00U;
    if (auto cur = forUid in g_ml_nodes) {
        uint curBe = cur.assigned_ipv4_be != 0 ? cur.assigned_ipv4_be : mlParseIpv4Be(cur.assigned_ip);
        if (curBe != 0) {
            uint curHost = ntohl(curBe);
            uint oct = curHost & 0xFFU;
            if ((curHost & 0xFFFFFF00U) == subHost && oct >= 100 && oct <= 179) {
                bool collision = false;
                foreach (ref od; g_ml_nodes.byValue) {
                    if (od.uid64 == forUid) continue;
                    uint odAss = od.assigned_ipv4_be != 0 ? od.assigned_ipv4_be : mlParseIpv4Be(od.assigned_ip);
                    uint odRep = od.reported_ipv4_be != 0 ? od.reported_ipv4_be : mlParseIpv4Be(od.reported_ip);
                    if (odAss == curBe || odRep == curBe) {
                        collision = true;
                        break;
                    }
                }
                if (!collision) {
                    foreach (ipBe; extraTakenIpsBe) {
                        if (ipBe == curBe) { collision = true; break; }
                    }
                }
                if (!collision) return curBe;
            }
        }
    }
    for (uint oct = 100; oct <= 179; oct++) {
        uint candBe = htonl(subHost | oct);
        bool taken = false;
        foreach (ref od; g_ml_nodes.byValue) {
            if (od.uid64 == forUid) continue;
            uint odAss = od.assigned_ipv4_be != 0 ? od.assigned_ipv4_be : mlParseIpv4Be(od.assigned_ip);
            uint odRep = od.reported_ipv4_be != 0 ? od.reported_ipv4_be : mlParseIpv4Be(od.reported_ip);
            if (odAss == candBe || odRep == candBe) {
                taken = true;
                break;
            }
        }
        if (!taken) {
            foreach (ipBe; extraTakenIpsBe) {
                if (ipBe == candBe) { taken = true; break; }
            }
        }
        if (!taken) return candBe;
    }
    return htonl(subHost | 140U);
}

private uint allocateStagingIpForMechLinkLocked(
    const ref DedicatedIoNic nic,
    ulong forUid,
    const(string)[] extraTakenIps
) nothrow {
    uint[64] extraBe;
    size_t n = 0;
    foreach (ip; extraTakenIps) {
        if (n >= extraBe.length) break;
        uint b = mlParseIpv4Be(ip);
        if (b != 0) extraBe[n++] = b;
    }
    return allocateStagingIpForMechLinkBeLocked(nic, forUid, extraBe[0 .. n]);
}

bool isMechLinkIpOrSlotTaken(int checkSlot, string checkIp, string checkAlias) nothrow {
    ensureMechLinkMutex();
    try {
        synchronized (g_ml_mutex) {
            foreach (uid, ref n; g_ml_nodes) {
                if (checkIp.length > 0 && (n.assigned_ip == checkIp || n.reported_ip == checkIp)) return true;
                if (n.adopted) {
                    if (checkSlot > 0 && n.slot_num == checkSlot) return true;
                    if (checkAlias.length > 0 && n.alias_name == checkAlias) return true;
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

bool hasOnlineAdoptedMechLinkOnIface(string ifname) nothrow {
    if (ifname.length == 0) return false;
    ensureMechLinkMutex();
    try {
        synchronized (g_ml_mutex) {
            foreach (uid, ref n; g_ml_nodes) {
                if (n.adopted && n.online && n.io_ifname == ifname) return true;
            }
        }
    } catch (Throwable) {}
    return false;
}

// =========================================================================
// PIPELINED 4-SECTION MANIFEST FETCH & PARAMETER CONFIG PUSH
// =========================================================================

private ubyte maxItemsForSection(ubyte section) pure nothrow @nogc {
    switch (section) {
        case ML_SEC_SLOTS:    return 16;
        case ML_SEC_CHANNELS: return 24;
        case ML_SEC_PARAMS:   return 12;
        case ML_SEC_RPCS:     return 12;
        default:              return 12;
    }
}

private uint maxTotalForSection(ubyte section) pure nothrow @nogc {
    switch (section) {
        case ML_SEC_SLOTS:    return MECHLINK_MAX_SLOTS;
        case ML_SEC_CHANNELS: return MECHLINK_MAX_CHANNELS;
        case ML_SEC_PARAMS:   return MECHLINK_MAX_PARAMS;
        case ML_SEC_RPCS:     return MECHLINK_MAX_RPCS;
        default:              return 0;
    }
}

private void abortManifestFetchLocked(ref MechLinkNodeRuntime n) nothrow {
    n.pending_slots.length    = 0;
    n.pending_channels.length = 0;
    n.pending_params.length   = 0;
    n.pending_rpcs.length     = 0;
    n.fetch_section           = 0;
    n.fetch_next_idx          = 0;
    n.manifest_complete       = false;
}

private void sendCurrentManifestReqLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic) nothrow {
    if (n.fetch_section < ML_SEC_SLOTS || n.fetch_section > ML_SEC_RPCS) return;
    MlManifestReq req;
    req.section         = n.fetch_section;
    req.max_items       = maxItemsForSection(n.fetch_section);
    req.start_idx       = n.fetch_next_idx;
    req.expected_hash32 = n.manifest_hash32;

    ubyte[64] frame;
    size_t flen = mlBuildFrame(frame[], ML_OP_MANIFEST_REQ, 0, n.uid64, &req, cast(ushort)MlManifestReq.sizeof);
    if (flen > 0 && sendNodeUnicastLocked(n, nic, frame[0 .. flen])) {
        n.last_manifest_req_ms = mlNowMonoMs();
    }
}

private void beginManifestFetchLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic) nothrow {
    abortManifestFetchLocked(n);
    n.fetch_section = ML_SEC_SLOTS;
    sendCurrentManifestReqLocked(n, nic);
}

private size_t buildConfigureItemsLocked(ref MechLinkNodeRuntime n, MlParamWriteItem[] itemsBuf) nothrow {
    size_t cnt = 0;

    // Pass 1: Overridden parameters first so explicit overrides always transmit in Chunk 0
    foreach (ref pm; n.params) {
        if (!pm.has_override) continue;
        if (cnt >= itemsBuf.length) break;
        MlParamWriteItem wi;
        wi.param_id   = pm.param_id;
        wi.param_type = pm.param_type;
        wi.reserved   = 0;
        wi.raw_u32    = packParamDoubleToRaw(pm.param_type, pm.current_val);
        itemsBuf[cnt++] = wi;
    }

    // Pass 2: Per-output hardware fail-safe values (`ML_SAFE_VAL_PARAM_BASE | chan_id`)
    foreach (ref ch; n.channels) {
        if (!mlDtypeIsOutput(ch.data_type)) continue;
        if (cnt >= itemsBuf.length) break;
        MlParamWriteItem wi;
        wi.param_id   = mlMakeSafeValParamId(ch.chan_id);
        wi.param_type = ch.data_type;
        wi.reserved   = 0;
        wi.raw_u32    = packChannelDoubleToRaw(ch.data_type, ch.safe_val);
        itemsBuf[cnt++] = wi;
    }

    // Pass 3: Non-overridden parameters (resets prior cartridge overrides back to defaults)
    foreach (ref pm; n.params) {
        if (pm.has_override) continue;
        if (cnt >= itemsBuf.length) break;
        MlParamWriteItem wi;
        wi.param_id   = pm.param_id;
        wi.param_type = pm.param_type;
        wi.reserved   = 0;
        wi.raw_u32    = packParamDoubleToRaw(pm.param_type, cast(double)pm.default_val);
        itemsBuf[cnt++] = wi;
    }

    return cnt;
}

private bool sendConfigureChunkAtLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic, size_t startIdx) nothrow {
    if (!n.manifest_complete) return false;

    MlParamWriteItem[MECHLINK_MAX_PARAMS + MECHLINK_MAX_CHANNELS] itemsBuf;
    size_t totalItems = buildConfigureItemsLocked(n, itemsBuf[]);

    enum size_t MAX_ITEMS_PER_PKT = (MECHLINK_MAX_PAYLOAD_BYTES - MlConfigureHdr.sizeof) / MlParamWriteItem.sizeof;
    if (startIdx >= totalItems) startIdx = 0;
    size_t chunkCnt = (totalItems > startIdx) ? min(MAX_ITEMS_PER_PKT, totalItems - startIdx) : 0;

    ubyte[MECHLINK_MAX_UDP_BYTES] pl;
    MlConfigureHdr chdr;
    chdr.manifest_hash32 = n.fetched_manifest_hash32;
    chdr.config_gen32    = n.local_config_gen32;
    chdr.item_count      = cast(ushort)chunkCnt;
    chdr.reserved        = 0;
    memcpy(pl.ptr, &chdr, MlConfigureHdr.sizeof);

    size_t off = MlConfigureHdr.sizeof;
    if (chunkCnt > 0) {
        size_t copyBytes = chunkCnt * MlParamWriteItem.sizeof;
        memcpy(pl.ptr + off, itemsBuf.ptr + startIdx, copyBytes);
        off += copyBytes;
    }

    ubyte[MECHLINK_MAX_UDP_BYTES] frame;
    size_t flen = mlBuildFrame(frame[], ML_OP_CONFIGURE, 0, n.uid64, pl.ptr, cast(ushort)off);
    if (flen == 0) return false;
    if (sendNodeUnicastLocked(n, nic, frame[0 .. flen])) {
        n.config_total_items   = cast(ushort)totalItems;
        n.config_next_item_idx = cast(ushort)(startIdx + chunkCnt);
        n.last_config_tx_ms    = mlNowMonoMs();
        n.has_tx_cycle         = false;
        return true;
    }
    return false;
}

private bool sendConfigureFrameLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic) nothrow {
    return sendConfigureChunkAtLocked(n, nic, 0);
}

private void finalizeManifestFetchLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic) {
    syncNodeSavedForceMapLocked(n);
    // Preserve previous shm_slot bindings if channel count/IDs overlap
    int[ushort] prevShmSlots;
    foreach (ref oldCh; n.channels) {
        if (oldCh.shm_slot >= 0) prevShmSlots[oldCh.chan_id] = oldCh.shm_slot;
        if (oldCh.tag_name.length > 0 && oldCh.tag_name != oldCh.default_name) {
            putBoundedUshortMap(n.saved_tag_aliases, oldCh.chan_id, oldCh.tag_name);
        }
        if (oldCh.forced) {
            putBoundedUshortMap(n.saved_forced_flags, oldCh.chan_id, true);
            putBoundedUshortMap(n.saved_forced_vals,  oldCh.chan_id, oldCh.forced_val);
        }
    }
    foreach (ref oldPm; n.params) {
        if (oldPm.has_override) {
            putBoundedUshortMap(n.saved_param_overrides, oldPm.param_id, oldPm.current_val);
        }
    }

    static immutable string[4] reservedSysTags = ["online", "safe_off_active", "base_24v_ok", "scan_us"];
    bool[string] usedTags;
    foreach (rt; reservedSysTags) usedTags[rt] = true;

    foreach (ref ch; n.pending_channels) {
        string baseTag = "";
        if (auto pSaved = ch.chan_id in n.saved_tag_aliases) {
            baseTag = sanitizeMechLinkIdentifier(*pSaved);
        }
        if (baseTag.length == 0) {
            baseTag = sanitizeMechLinkIdentifier(ch.default_name);
        }
        if (baseTag.length == 0) {
            baseTag = format("s%u_ch%u", cast(uint)ch.slot_idx, cast(uint)ch.phys_ch);
        }
        string uniqueTag = baseTag;
        int dup = 2;
        while ((uniqueTag in usedTags) !is null) {
            uniqueTag = format("%s_%d", baseTag, dup++);
        }
        usedTags[uniqueTag] = true;
        ch.tag_name = uniqueTag;

        if (auto pF = ch.chan_id in n.saved_forced_flags) ch.forced = *pF;
        if (auto pV = ch.chan_id in n.saved_forced_vals)  ch.forced_val = *pV;
        if (auto pS = ch.chan_id in n.saved_safe_vals)    ch.safe_val = *pS;
        if (auto pSlot = ch.chan_id in prevShmSlots)      ch.shm_slot = *pSlot;
    }

    foreach (ref pm; n.pending_params) {
        if (auto pOv = pm.param_id in n.saved_param_overrides) {
            pm.has_override = true;
            pm.current_val  = *pOv;
        } else {
            pm.has_override = false;
            pm.current_val  = cast(double)pm.default_val;
        }
    }

    n.slots                   = n.pending_slots.dup;
    n.channels                = n.pending_channels.dup;
    n.params                  = n.pending_params.dup;
    n.rpcs                    = n.pending_rpcs.dup;
    n.pending_slots.length    = 0;
    n.pending_channels.length = 0;
    n.pending_params.length   = 0;
    n.pending_rpcs.length     = 0;
    n.fetch_section           = 0;
    n.fetch_next_idx          = 0;
    n.fetched_manifest_hash32 = n.manifest_hash32;
    n.manifest_complete       = true;

    if (n.adopted) {
        n.shm_rebind_needed = true;
        n.db_sync_needed    = true;
        sendConfigureFrameLocked(n, nic);
    }
}

private void advanceManifestSectionOrFinalizeLocked(ref MechLinkNodeRuntime n, const ref DedicatedIoNic nic) {
    while (n.fetch_section >= ML_SEC_SLOTS && n.fetch_section <= ML_SEC_RPCS) {
        bool skipEmpty = false;
        if (n.fetch_section == ML_SEC_SLOTS && n.expected_slots == 0 && n.fetch_next_idx == 0) skipEmpty = true;
        if (n.fetch_section == ML_SEC_CHANNELS && n.expected_channels == 0 && n.fetch_next_idx == 0) skipEmpty = true;
        if (n.fetch_section == ML_SEC_PARAMS && n.expected_params == 0 && n.fetch_next_idx == 0) skipEmpty = true;
        if (n.fetch_section == ML_SEC_RPCS && n.expected_rpcs == 0 && n.fetch_next_idx == 0) skipEmpty = true;

        if (!skipEmpty) {
            sendCurrentManifestReqLocked(n, nic);
            return;
        }
        n.fetch_section++;
        n.fetch_next_idx = 0;
    }
    finalizeManifestFetchLocked(n, nic);
}

// =========================================================================
// INCOMING UDP :12077 PACKET DISPATCHER (Called from drainUdpSocketLocked)
// =========================================================================

void handleIncomingMechLinkUdpPacketFromWire(
    const(ubyte)[] raw,
    uint srcIpv4Be,
    ushort srcPort,
    const ref DedicatedIoNic rxNic,
    const(uint)[] mmTakenIpsBe = null
) {
    ensureMechLinkMutex();
    MlHeader hdr;
    const(ubyte)[] pl;
    if (!mlValidateFrame(raw, hdr, pl)) {
        synchronized (g_ml_mutex) {
            if (raw.length >= MlHeader.sizeof) {
                MlHeader peek;
                memcpy(&peek, raw.ptr, MlHeader.sizeof);
                if (peek.magic == MECHLINK_MAGIC && peek.uid64 != 0) {
                    if (auto p = peek.uid64 in g_ml_nodes) {
                        p.crc_err_count++;
                        return;
                    }
                }
            }
            if (srcIpv4Be != 0) {
                foreach (uid, ref n; g_ml_nodes) {
                    if (n.assigned_ipv4_be == srcIpv4Be || n.endpoint_ipv4_be == srcIpv4Be) {
                        n.crc_err_count++;
                        return;
                    }
                }
            }
        }
        return;
    }
    if (hdr.uid64 == 0 || hdr.opcode == ML_OP_WHOAMI_REQ) return;

    ulong nowMs = mlNowMonoMs();
    ulong nowUs = mlNowMonoUs();

    synchronized (g_ml_mutex) {
        if (hdr.opcode == ML_OP_HELLO) {
            if (pl.length < MlHelloPayload.sizeof) return;
            MlHelloPayload hp;
            memcpy(&hp, pl.ptr, MlHelloPayload.sizeof);

            // F-10: Strictly enforce hard section bounds on HELLO before allocating manifest state
            if (hp.slot_count > MECHLINK_MAX_SLOTS ||
                hp.channel_count > MECHLINK_MAX_CHANNELS ||
                hp.param_count > MECHLINK_MAX_PARAMS ||
                hp.rpc_count > MECHLINK_MAX_RPCS) {
                if (auto existingBad = hdr.uid64 in g_ml_nodes) {
                    abortManifestFetchLocked(*existingBad);
                    existingBad.crc_err_count++;
                }
                return;
            }

            string modelStr = mlFixedStrToString(hp.node_model[]);
            if (modelStr.length == 0) modelStr = "MECHLINK-NODE";
            string fwStr  = mlFixedStrToString(hp.fw_version[]);
            string macStr = format("%02X:%02X:%02X:%02X:%02X:%02X",
                                   hp.mac[0], hp.mac[1], hp.mac[2], hp.mac[3], hp.mac[4], hp.mac[5]);
            uint repIpBe  = hp.current_ipv4_be != 0 ? hp.current_ipv4_be : srcIpv4Be;
            string repIp  = repIpBe != 0 ? mlFormatIpv4Be(repIpBe) : "";

            auto pNode = hdr.uid64 in g_ml_nodes;
            if (pNode is null) {
                if (!ensureMechLinkNodeCapacityLocked(hdr.uid64)) {
                    return;
                }
                MechLinkNodeRuntime nn;
                nn.uid64                  = hdr.uid64;
                nn.uid_hex                = mlFormatUidHex(hdr.uid64);
                nn.adopted                = false;
                nn.slot_num               = 0;
                nn.node_model             = modelStr;
                nn.fw_version             = fwStr;
                nn.mac_str                = macStr;
                nn.io_ifname              = rxNic.ifname;
                nn.io_ifindex             = rxNic.ifindex;
                nn.last_nic               = rxNic;
                nn.reported_ip            = repIp;
                nn.endpoint               = isSharedMechTestLoopbackMode() ? "127.0.0.1" : repIp;
                nn.udp_port               = srcPort > 0 ? srcPort : MECHLINK_UDP_PORT;
                nn.manifest_hash32        = hp.manifest_hash32;
                nn.reported_config_gen32  = hp.config_gen32;
                nn.expected_slots         = hp.slot_count;
                nn.expected_channels      = hp.channel_count;
                nn.expected_params        = hp.param_count;
                nn.expected_rpcs          = hp.rpc_count;
                nn.node_flags             = hp.node_flags;
                nn.lease_timeout_ms       = hp.lease_timeout_ms >= MECHLINK_MIN_LEASE_MS ? hp.lease_timeout_ms : MECHLINK_DEFAULT_LEASE_MS;
                nn.online                 = true;
                nn.last_seen_mono_ms      = nowMs;
                nn.rx_ok_count            = 1;
                refreshMechLinkIpv4Cache(nn);

                g_ml_nodes[hdr.uid64] = nn;
                pNode = hdr.uid64 in g_ml_nodes;
            } else {
                bool movedNic = (rxNic.ifname.length > 0 && pNode.io_ifname != rxNic.ifname);
                pNode.node_model            = modelStr;
                pNode.fw_version            = fwStr;
                pNode.mac_str               = macStr;
                if (rxNic.ifindex > 0) {
                    pNode.io_ifindex = rxNic.ifindex;
                    pNode.io_ifname  = rxNic.ifname;
                    pNode.last_nic   = rxNic;
                }
                if (srcPort > 0) pNode.udp_port = srcPort;
                pNode.reported_ip           = repIp;
                pNode.manifest_hash32       = hp.manifest_hash32;
                pNode.reported_config_gen32 = hp.config_gen32;
                pNode.expected_slots        = hp.slot_count;
                pNode.expected_channels     = hp.channel_count;
                pNode.expected_params       = hp.param_count;
                pNode.expected_rpcs         = hp.rpc_count;
                pNode.node_flags            = hp.node_flags;
                if ((hp.node_flags & ML_NODE_FLAG_CONFIGURED) == 0) {
                    pNode.acked_config_gen32 = 0;
                }
                if ((hp.node_flags & ML_NODE_FLAG_LEASED) == 0) {
                    pNode.last_lease_mono_ms = 0;
                    pNode.has_tx_cycle       = false;
                }
                pNode.online                = true;
                pNode.last_seen_mono_ms     = nowMs;
                pNode.rx_ok_count++;
                refreshMechLinkIpv4Cache(*pNode);
                if (pNode.adopted && movedNic) pNode.db_sync_needed = true;
            }

            if (pNode is null) return;

            if (pNode.adopted) {
                pushMechLinkInputsToShmLocked(*pNode);
                if (rxNic.ifindex > 0) {
                    int sNum = pNode.slot_num > 0 ? pNode.slot_num : 1;
                    uint slotIpBe = computeSlotIpv4Be(rxNic, sNum);
                    string slotIpStr = mlFormatIpv4Be(slotIpBe);
                    if (pNode.assigned_ip != slotIpStr) {
                        pNode.assigned_ip    = slotIpStr;
                        pNode.db_sync_needed = true;
                    }
                    pNode.endpoint = isSharedMechTestLoopbackMode() ? "127.0.0.1" : slotIpStr;
                    refreshMechLinkIpv4Cache(*pNode);
                    if (hp.current_ipv4_be != slotIpBe) {
                        if (pNode.last_assign_ms == 0 || (nowMs - pNode.last_assign_ms) >= 50) {
                            sendAssignIpLocked(*pNode, rxNic, slotIpBe, cast(ubyte)sNum);
                        }
                        return;
                    }
                }
            } else if (rxNic.ifindex > 0) {
                uint stageIpBe = allocateStagingIpForMechLinkBeLocked(rxNic, pNode.uid64, mmTakenIpsBe);
                string stageIpStr = mlFormatIpv4Be(stageIpBe);
                pNode.assigned_ip = stageIpStr;
                pNode.endpoint    = isSharedMechTestLoopbackMode() ? "127.0.0.1" : stageIpStr;
                refreshMechLinkIpv4Cache(*pNode);
                if (hp.current_ipv4_be != stageIpBe) {
                    if (pNode.last_assign_ms == 0 || (nowMs - pNode.last_assign_ms) >= 60) {
                        sendAssignIpLocked(*pNode, rxNic, stageIpBe, 0);
                    }
                    return;
                }
            }

            // Node is at its assigned IP -> fetch Manifest if missing/changed, or push Config if unconfigured/gen-mismatched!
            if (!pNode.manifest_complete || pNode.fetched_manifest_hash32 != pNode.manifest_hash32) {
                if (pNode.fetch_section == 0 || (nowMs - pNode.last_manifest_req_ms) >= 80) {
                    beginManifestFetchLocked(*pNode, rxNic);
                }
            } else if (pNode.adopted &&
                       ((hp.node_flags & ML_NODE_FLAG_CONFIGURED) == 0 ||
                        pNode.acked_config_gen32 != pNode.local_config_gen32)) {
                if (pNode.last_config_tx_ms == 0 || (nowMs - pNode.last_config_tx_ms) >= 80) {
                    sendConfigureFrameLocked(*pNode, rxNic);
                }
            }
            return;
        }

        auto nPtr = hdr.uid64 in g_ml_nodes;
        if (nPtr is null) return;

        nPtr.online            = true;
        nPtr.last_seen_mono_ms = nowMs;
        nPtr.rx_ok_count++;
        if (rxNic.ifindex > 0) {
            nPtr.io_ifindex = rxNic.ifindex;
            nPtr.io_ifname  = rxNic.ifname;
            nPtr.last_nic   = rxNic;
        }
        if (srcPort > 0) nPtr.udp_port = srcPort;
        if (nPtr.awaiting_ack) {
            if (nPtr.last_tx_mono_us > 0 && nowUs >= nPtr.last_tx_mono_us) {
                ulong dtUs = nowUs - nPtr.last_tx_mono_us;
                nPtr.rtt_ms = cast(double)((dtUs + 5UL) / 10UL) / 100.0;
            }
            nPtr.awaiting_ack = false;
        }

        switch (hdr.opcode) {
            case ML_OP_ASSIGN_IP_ACK: {
                if (pl.length < MlAssignIpAck.sizeof) return;
                MlAssignIpAck ack;
                memcpy(&ack, pl.ptr, MlAssignIpAck.sizeof);
                nPtr.reported_ip     = mlFormatIpv4Be(ack.active_ipv4_be);
                nPtr.endpoint        = isSharedMechTestLoopbackMode() ? "127.0.0.1" : nPtr.reported_ip;
                nPtr.manifest_hash32 = ack.manifest_hash32;
                refreshMechLinkIpv4Cache(*nPtr);
                if (!nPtr.manifest_complete || nPtr.fetched_manifest_hash32 != nPtr.manifest_hash32) {
                    beginManifestFetchLocked(*nPtr, nPtr.last_nic);
                } else if (nPtr.adopted &&
                           ((nPtr.node_flags & ML_NODE_FLAG_CONFIGURED) == 0 ||
                            nPtr.acked_config_gen32 != nPtr.local_config_gen32)) {
                    sendConfigureFrameLocked(*nPtr, nPtr.last_nic);
                }
                break;
            }

            case ML_OP_MANIFEST_RESP: {
                if (pl.length < MlManifestRespHdr.sizeof) return;
                MlManifestRespHdr rh;
                memcpy(&rh, pl.ptr, MlManifestRespHdr.sizeof);
                if (rh.manifest_hash32 != nPtr.manifest_hash32) {
                    nPtr.manifest_hash32 = rh.manifest_hash32;
                    beginManifestFetchLocked(*nPtr, nPtr.last_nic);
                    return;
                }
                if (rh.section != nPtr.fetch_section || rh.start_idx != nPtr.fetch_next_idx) {
                    return;
                }

                // F-10: Widen arithmetic to uint BEFORE clamping & enforce hard section bounds
                uint secMax = maxTotalForSection(rh.section);
                uint totalU32 = cast(uint)rh.total_count;
                uint startU32 = cast(uint)rh.start_idx;
                uint itemU32  = cast(uint)rh.item_count;
                if (secMax == 0 || totalU32 > secMax || startU32 > secMax || (startU32 + itemU32) > secMax) {
                    abortManifestFetchLocked(*nPtr);
                    nPtr.crc_err_count++;
                    return;
                }

                const(ubyte)* bodyPtr = pl.ptr + MlManifestRespHdr.sizeof;
                size_t bodyBytes = pl.length - MlManifestRespHdr.sizeof;

                if (rh.section == ML_SEC_SLOTS) {
                    size_t cnt = min(cast(size_t)itemU32, bodyBytes / MlSlotDesc.sizeof);
                    uint nextIdxU32 = cast(uint)nPtr.fetch_next_idx + cast(uint)cnt;
                    if ((totalU32 > 0 && cnt == 0) || nextIdxU32 > secMax || (totalU32 > 0 && nextIdxU32 > totalU32)) {
                        abortManifestFetchLocked(*nPtr);
                        nPtr.crc_err_count++;
                        return;
                    }
                    for (size_t i = 0; i < cnt; i++) {
                        MlSlotDesc sd;
                        memcpy(&sd, bodyPtr + i * MlSlotDesc.sizeof, MlSlotDesc.sizeof);
                        MechLinkSlotRuntime sr;
                        sr.slot_idx      = sd.slot_idx;
                        sr.module_kind   = sd.module_kind;
                        sr.channel_count = sd.channel_count;
                        sr.param_count   = sd.param_count;
                        sr.module_code   = sd.module_code;
                        sr.module_name   = mlFixedStrToString(sd.module_name[]);
                        nPtr.pending_slots ~= sr;
                    }
                    nPtr.fetch_next_idx = cast(ushort)nextIdxU32;
                    if (totalU32 == 0 || nextIdxU32 >= totalU32) {
                        nPtr.fetch_section  = ML_SEC_CHANNELS;
                        nPtr.fetch_next_idx = 0;
                    }
                } else if (rh.section == ML_SEC_CHANNELS) {
                    size_t cnt = min(cast(size_t)itemU32, bodyBytes / MlChanDesc.sizeof);
                    uint nextIdxU32 = cast(uint)nPtr.fetch_next_idx + cast(uint)cnt;
                    if ((totalU32 > 0 && cnt == 0) || nextIdxU32 > secMax || (totalU32 > 0 && nextIdxU32 > totalU32)) {
                        abortManifestFetchLocked(*nPtr);
                        nPtr.crc_err_count++;
                        return;
                    }
                    for (size_t i = 0; i < cnt; i++) {
                        MlChanDesc cd;
                        memcpy(&cd, bodyPtr + i * MlChanDesc.sizeof, MlChanDesc.sizeof);
                        MechLinkChannelRuntime cr;
                        cr.chan_id      = cd.chan_id;
                        cr.slot_idx     = cd.slot_idx;
                        cr.phys_ch      = cd.phys_ch;
                        cr.data_type    = cd.data_type;
                        cr.flags        = cd.flags;
                        cr.default_name = mlFixedStrToString(cd.default_name[]);
                        cr.tag_name     = cr.default_name;
                        cr.unit_str     = mlFixedStrToString(cd.unit_str[]);
                        nPtr.pending_channels ~= cr;
                    }
                    nPtr.fetch_next_idx = cast(ushort)nextIdxU32;
                    if (totalU32 == 0 || nextIdxU32 >= totalU32) {
                        nPtr.fetch_section  = ML_SEC_PARAMS;
                        nPtr.fetch_next_idx = 0;
                    }
                } else if (rh.section == ML_SEC_PARAMS) {
                    size_t cnt = min(cast(size_t)itemU32, bodyBytes / MlParamDesc.sizeof);
                    uint nextIdxU32 = cast(uint)nPtr.fetch_next_idx + cast(uint)cnt;
                    if ((totalU32 > 0 && cnt == 0) || nextIdxU32 > secMax || (totalU32 > 0 && nextIdxU32 > totalU32)) {
                        abortManifestFetchLocked(*nPtr);
                        nPtr.crc_err_count++;
                        return;
                    }
                    for (size_t i = 0; i < cnt; i++) {
                        MlParamDesc pd;
                        memcpy(&pd, bodyPtr + i * MlParamDesc.sizeof, MlParamDesc.sizeof);
                        MechLinkParamRuntime pr;
                        pr.param_id         = pd.param_id;
                        pr.slot_idx         = pd.slot_idx;
                        pr.phys_ch          = pd.phys_ch;
                        pr.param_type       = pd.param_type;
                        pr.flags            = pd.flags;
                        pr.default_val      = isFinite(pd.default_val) ? pd.default_val : 0.0f;
                        pr.min_val          = isFinite(pd.min_val)     ? pd.min_val     : 0.0f;
                        pr.max_val          = isFinite(pd.max_val)     ? pd.max_val     : 0.0f;
                        pr.name             = mlFixedStrToString(pd.name[]);
                        pr.unit_or_enum_csv = mlFixedStrToString(pd.unit_or_enum_csv[]);
                        pr.current_val      = cast(double)pr.default_val;
                        nPtr.pending_params ~= pr;
                    }
                    nPtr.fetch_next_idx = cast(ushort)nextIdxU32;
                    if (totalU32 == 0 || nextIdxU32 >= totalU32) {
                        nPtr.fetch_section  = ML_SEC_RPCS;
                        nPtr.fetch_next_idx = 0;
                    }
                } else if (rh.section == ML_SEC_RPCS) {
                    size_t cnt = min(cast(size_t)itemU32, bodyBytes / MlRpcDesc.sizeof);
                    uint nextIdxU32 = cast(uint)nPtr.fetch_next_idx + cast(uint)cnt;
                    if ((totalU32 > 0 && cnt == 0) || nextIdxU32 > secMax || (totalU32 > 0 && nextIdxU32 > totalU32)) {
                        abortManifestFetchLocked(*nPtr);
                        nPtr.crc_err_count++;
                        return;
                    }
                    for (size_t i = 0; i < cnt; i++) {
                        MlRpcDesc rd;
                        memcpy(&rd, bodyPtr + i * MlRpcDesc.sizeof, MlRpcDesc.sizeof);
                        MechLinkRpcRuntime rr;
                        rr.rpc_id    = rd.rpc_id;
                        rr.arg_count = rd.arg_count;
                        rr.arg_types = rd.arg_types;
                        rr.name      = mlFixedStrToString(rd.name[]);
                        rr.summary   = mlFixedStrToString(rd.summary[]);
                        nPtr.pending_rpcs ~= rr;
                    }
                    nPtr.fetch_next_idx = cast(ushort)nextIdxU32;
                    if (totalU32 == 0 || nextIdxU32 >= totalU32) {
                        nPtr.fetch_section  = cast(ubyte)(ML_SEC_RPCS + 1);
                        nPtr.fetch_next_idx = 0;
                    }
                }
                advanceManifestSectionOrFinalizeLocked(*nPtr, nPtr.last_nic);
                break;
            }

            case ML_OP_CONFIGURE_ACK: {
                if (pl.length < MlConfigureAck.sizeof) return;
                MlConfigureAck ack;
                memcpy(&ack, pl.ptr, MlConfigureAck.sizeof);
                if (ack.status_code == ML_STATUS_OK) {
                    if (ack.config_gen32 == nPtr.local_config_gen32 &&
                        nPtr.config_next_item_idx < nPtr.config_total_items) {
                        sendConfigureChunkAtLocked(*nPtr, nPtr.last_nic, nPtr.config_next_item_idx);
                    } else {
                        nPtr.acked_config_gen32    = ack.config_gen32;
                        nPtr.reported_config_gen32 = ack.config_gen32;
                        nPtr.node_flags           |= ML_NODE_FLAG_CONFIGURED;
                    }
                } else if (ack.status_code == ML_STATUS_HASH_MISMATCH) {
                    nPtr.manifest_hash32 = ack.manifest_hash32;
                    beginManifestFetchLocked(*nPtr, nPtr.last_nic);
                }
                break;
            }

            case ML_OP_CYCLE_IN: {
                if (pl.length < MlCycleInHdr.sizeof) return;
                MlCycleInHdr ci;
                memcpy(&ci, pl.ptr, MlCycleInHdr.sizeof);
                if (ci.manifest_hash32 != 0 && nPtr.fetched_manifest_hash32 != 0 &&
                    ci.manifest_hash32 != nPtr.fetched_manifest_hash32) {
                    nPtr.manifest_hash32 = ci.manifest_hash32;
                    beginManifestFetchLocked(*nPtr, nPtr.last_nic);
                    return;
                }
                nPtr.scan_us    = ci.scan_us;
                nPtr.uptime_sec = ci.uptime_sec;
                nPtr.node_flags = ci.node_flags;
                if ((ci.node_flags & ML_NODE_FLAG_CONFIGURED) == 0) {
                    nPtr.acked_config_gen32 = 0;
                }
                if ((ci.node_flags & ML_NODE_FLAG_LEASED) != 0) {
                    nPtr.last_lease_mono_ms = (nPtr.last_io_tx_mono_ms > 0 && nPtr.last_io_tx_mono_ms <= nowMs)
                        ? nPtr.last_io_tx_mono_ms
                        : nowMs;
                } else {
                    nPtr.last_lease_mono_ms = 0;
                }

                size_t valOff = mlCycleInValuesOffset(ci.channel_count);
                size_t reqBytes = mlCycleInPayloadBytes(ci.channel_count);
                if (pl.length >= reqBytes && ci.channel_count > 0) {
                    const(ubyte)* fPtr = pl.ptr + MlCycleInHdr.sizeof;
                    const(ubyte)* vPtr = pl.ptr + valOff;
                    foreach (ref ch; nPtr.channels) {
                        if (ch.chan_id < ci.channel_count) {
                            ch.fault_bits = fPtr[ch.chan_id];
                            uint rawVal = 0;
                            memcpy(&rawVal, vPtr + cast(size_t)ch.chan_id * uint.sizeof, uint.sizeof);
                            ch.raw_u32  = rawVal;
                            double unpacked = unpackChannelRawToDouble(ch.data_type, rawVal);
                            if (!ch.forced || mlDtypeIsOutput(ch.data_type)) {
                                ch.live_val = unpacked;
                            } else {
                                ch.live_val = ch.forced_val;
                            }
                        }
                    }
                }
                pushMechLinkInputsToShmLocked(*nPtr);
                break;
            }

            case ML_OP_SAFE_OFF_ACK: {
                if (pl.length < MlSafeOffAck.sizeof) return;
                MlSafeOffAck ack;
                memcpy(&ack, pl.ptr, MlSafeOffAck.sizeof);
                nPtr.node_flags         = ack.node_flags;
                nPtr.last_lease_mono_ms = 0;
                pushMechLinkInputsToShmLocked(*nPtr);
                break;
            }

            case ML_OP_BURST_CHUNK: {
                if (pl.length < MlBurstChunkHdr.sizeof) return;
                MlBurstChunkHdr bh;
                memcpy(&bh, pl.ptr, MlBurstChunkHdr.sizeof);
                if (bh.total_samples == 0 || bh.total_samples > 4096) return;

                if (nPtr.last_burst.req_id32 != bh.req_id32 ||
                    nPtr.last_burst.samples.length != bh.total_samples) {
                    nPtr.last_burst = MechLinkBurstCapture.init;
                    nPtr.last_burst.req_id32       = bh.req_id32;
                    nPtr.last_burst.chan_id        = bh.chan_id;
                    nPtr.last_burst.total_samples  = bh.total_samples;
                    nPtr.last_burst.samples.length = bh.total_samples;
                    foreach (ref sv; nPtr.last_burst.samples) sv = 0.0f;
                }
                nPtr.last_burst.sample_interval_us = bh.sample_interval_us;
                nPtr.last_burst.actual_span_us     = bh.actual_span_us;
                nPtr.last_burst.updated_ms         = nowMs;

                size_t availFloats = (pl.length - MlBurstChunkHdr.sizeof) / float.sizeof;
                size_t copyCnt = min(cast(size_t)bh.chunk_count, availFloats);
                if (bh.chunk_offset < bh.total_samples) {
                    size_t maxFit = cast(size_t)bh.total_samples - cast(size_t)bh.chunk_offset;
                    if (copyCnt > maxFit) copyCnt = maxFit;
                    if (copyCnt > 0) {
                        memcpy(nPtr.last_burst.samples.ptr + bh.chunk_offset,
                               pl.ptr + MlBurstChunkHdr.sizeof,
                               copyCnt * float.sizeof);
                        ushort endPos = cast(ushort)(bh.chunk_offset + copyCnt);
                        if (endPos > nPtr.last_burst.received_samples) {
                            nPtr.last_burst.received_samples = endPos;
                        }
                    }
                }
                if (nPtr.last_burst.received_samples >= nPtr.last_burst.total_samples) {
                    nPtr.last_burst.complete = true;
                    if (g_ml_rpc_cond !is null) g_ml_rpc_cond.notifyAll();
                }
                break;
            }

            case ML_OP_RPC_RESP: {
                if (pl.length < MlRpcResp.sizeof) return;
                MlRpcResp rr;
                memcpy(&rr, pl.ptr, MlRpcResp.sizeof);
                nPtr.last_rpc.req_id32     = rr.req_id32;
                nPtr.last_rpc.rpc_id       = rr.rpc_id;
                nPtr.last_rpc.completed    = true;
                nPtr.last_rpc.status_code  = rr.status_code;
                nPtr.last_rpc.result_i32   = rr.result_i32;
                nPtr.last_rpc.result_f32   = rr.result_f32;
                nPtr.last_rpc.msg          = mlFixedStrToString(rr.msg[]);
                nPtr.last_rpc.completed_ms = nowMs;

                // After reinit_backplane, immediately query fresh HELLO so 24V/manifest hash updates right away
                if (rr.rpc_id == 1 && nPtr.last_nic.ifindex > 0) {
                    ubyte[32] wreq;
                    size_t wn = mlBuildFrame(wreq[], ML_OP_WHOAMI_REQ, 0, nPtr.uid64, null, 0);
                    if (wn > 0) sendNodeUnicastLocked(*nPtr, nPtr.last_nic, wreq[0 .. wn]);
                }
                if (g_ml_rpc_cond !is null) g_ml_rpc_cond.notifyAll();
                break;
            }

            default:
                break;
        }
    }
}

void handleIncomingMechLinkUdpPacket(
    const(ubyte)[] raw,
    string srcIp,
    ushort srcPort,
    const ref DedicatedIoNic rxNic,
    const(string)[] mmTakenIps = null
) {
    uint srcBe = mlParseIpv4Be(srcIp);
    uint[64] mmBe;
    size_t cnt = 0;
    foreach (ip; mmTakenIps) {
        if (cnt >= mmBe.length) break;
        uint b = mlParseIpv4Be(ip);
        if (b != 0) mmBe[cnt++] = b;
    }
    handleIncomingMechLinkUdpPacketFromWire(raw, srcBe, srcPort, rxNic, mmBe[0 .. cnt]);
}

// =========================================================================
// PERIODIC MAINTENANCE, CYCLIC SCAN & SAFE_OFF
// =========================================================================

void mechLinkMaintenanceTick(ulong nowMs, ushort probePortHint = MECHLINK_UDP_PORT) {
    ensureMechLinkMutex();
    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    bool needRecoveryWhoami = false;

    synchronized (g_ml_mutex) {
        ulong[] deadUnadopted;
        foreach (uid, ref n; g_ml_nodes) {
            if (n.awaiting_ack && n.last_tx_mono_ms > 0 && nowMs > n.last_tx_mono_ms) {
                ulong ackBudget = max(60UL, cast(ulong)min(cast(int)n.lease_timeout_ms, 150));
                if ((nowMs - n.last_tx_mono_ms) >= ackBudget) {
                    n.timeout_count++;
                    n.awaiting_ack = false;
                }
            }
            if (mlIsLeaseExpired(n, nowMs) && (n.node_flags & ML_NODE_FLAG_LEASED) != 0) {
                n.node_flags &= cast(ushort)~ML_NODE_FLAG_LEASED;
                n.node_flags |= cast(ushort)(ML_NODE_FLAG_SAFE_OFF_ACTIVE | ML_NODE_FLAG_WATCHDOG_TRIPPED);
                n.last_lease_mono_ms = 0;
                pushMechLinkInputsToShmLocked(n);
            }

            ulong staleLim = (n.adopted && (n.node_flags & ML_NODE_FLAG_LEASED) != 0)
                ? max(1500UL, cast(ulong)n.lease_timeout_ms * 4UL)
                : 3500UL;
            if (n.online && n.last_seen_mono_ms > 0 && nowMs > n.last_seen_mono_ms &&
                (nowMs - n.last_seen_mono_ms) > staleLim) {
                n.online = false;
                if (n.adopted) {
                    pushMechLinkInputsToShmLocked(n);
                } else {
                    deadUnadopted ~= uid;
                }
            } else if (!n.adopted && !n.online) {
                deadUnadopted ~= uid;
            }

            // Retry manifest chunk if packet dropped
            if (n.online && !n.manifest_complete && n.fetch_section > 0 &&
                (nowMs - n.last_manifest_req_ms) >= 90) {
                DedicatedIoNic nic;
                if (selectNicForNode(n, nics, nic)) {
                    sendCurrentManifestReqLocked(n, nic);
                }
            }

            bool ipMismatch = (!isSharedMechTestLoopbackMode() &&
                               n.assigned_ipv4_be != 0 && n.reported_ipv4_be != 0 && n.reported_ipv4_be != n.assigned_ipv4_be);
            bool needConfig = ((n.node_flags & ML_NODE_FLAG_CONFIGURED) == 0) ||
                              (n.acked_config_gen32 != n.local_config_gen32);
            if (n.adopted && n.online && n.manifest_complete && !ipMismatch && needConfig) {
                if (n.last_config_tx_ms == 0 || (nowMs >= n.last_config_tx_ms && (nowMs - n.last_config_tx_ms) >= 120UL)) {
                    DedicatedIoNic nic;
                    if (selectNicForNode(n, nics, nic)) {
                        sendConfigureFrameLocked(n, nic);
                    }
                }
            } else if (n.adopted && (!n.online || !n.manifest_complete || ipMismatch)) {
                needRecoveryWhoami = true;
            }
        }
        foreach (du; deadUnadopted) {
            g_ml_nodes.remove(du);
        }
        if (needRecoveryWhoami) {
            if (g_last_ml_recovery_whoami_ms > 0 && nowMs >= g_last_ml_recovery_whoami_ms &&
                (nowMs - g_last_ml_recovery_whoami_ms) < 200UL) {
                needRecoveryWhoami = false;
            } else {
                g_last_ml_recovery_whoami_ms = nowMs;
            }
        }
    }

    if (needRecoveryWhoami && nics.length > 0 && !isSharedMechTestLoopbackMode()) {
        ubyte[32] req;
        size_t flen = mlBuildFrame(req[], ML_OP_WHOAMI_REQ, 0, 0, null, 0);
        if (flen > 0) {
            foreach (ref nic; nics) {
                if (nic.bcast_be != 0 && nic.bcast_be != 0xFFFFFFFFU) {
                    sendSharedDedicatedUdp(nic, nic.bcast_be, probePortHint, req[0 .. flen]);
                }
                sendSharedDedicatedUdp(nic, htonl(0xFFFFFFFFU), probePortHint, req[0 .. flen]);
            }
        }
    }
}

private __gshared bool g_ml_force_rate_limit_in_test = false;

void setMechLinkForceRateLimitForTest(bool en) nothrow @nogc {
    g_ml_force_rate_limit_in_test = en;
}

void mechLinkCyclicScan() {
    ensureMechLinkMutex();
    drainSharedUdpSocketOnce(0);
    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    if (nicCnt == 0) return;
    auto nics = nicsBuf[0 .. nicCnt];

    bool effectiveRun = (g_cyclic_enabled && !g_safe_mode);
    bool loopbackMode = isSharedMechTestLoopbackMode();
    bool sentAny = false;

    synchronized (g_ml_mutex) {
        ulong nowMs = mlNowMonoMs();
        foreach (uid, ref n; g_ml_nodes) {
            if (!n.adopted || !n.manifest_complete) continue;
            // F-05: Never skip cyclic scan while rpc_in_flight — maintain 100% continuous hardware lease!
            if (!loopbackMode &&
                n.assigned_ipv4_be != 0 && n.reported_ipv4_be != 0 && n.reported_ipv4_be != n.assigned_ipv4_be) {
                continue;
            }

            DedicatedIoNic nic;
            if (!selectNicForNode(n, nics, nic)) continue;

            // F-08: Gate output actuation until node is configured AND acked_config_gen32 matches active cartridge!
            bool configSynced = ((n.node_flags & ML_NODE_FLAG_CONFIGURED) != 0) &&
                                (n.acked_config_gen32 == n.local_config_gen32);

            bool hasForcedOut = false;
            foreach (ref ch; n.channels) {
                syncChannelForceFromShmLocked(n, ch);
                if (ch.forced && mlDtypeIsOutput(ch.data_type)) {
                    hasForcedOut = true;
                }
            }

            import runtime.sim_backplane : isSimModeActive;
            bool simActive = isSimModeActive(g_mech_shm);

            bool allowActuate = configSynced && !g_safe_mode && !simActive && (effectiveRun || hasForcedOut);
            ushort proposedMasterFlags = allowActuate ? ML_MASTER_FLAG_CYCLIC_RUN : 0;
            bool willClearTrips = (n.clear_trips_next && configSynced);
            if (willClearTrips) {
                proposedMasterFlags |= ML_MASTER_FLAG_CLEAR_TRIPS;
            }

            bool outboundChanged = !n.has_tx_cycle || (proposedMasterFlags != n.last_tx_master_flags);

            ubyte[MECHLINK_MAX_UDP_BYTES] plBuf;
            size_t off = MlCycleOutHdr.sizeof;
            ushort outCnt = 0;
            uint[MECHLINK_MAX_CHANNELS] pendingRaw = 0;
            size_t[MECHLINK_MAX_CHANNELS] pendingChIdx = 0;

            for (size_t ci = 0; ci < n.channels.length; ci++) {
                auto ch = &n.channels[ci];
                if (!mlDtypeIsOutput(ch.data_type)) continue;
                if (off + MlChanWrite.sizeof > MECHLINK_MAX_PAYLOAD_BYTES) break;

                double cmdVal = ch.safe_val;
                if (configSynced && !g_safe_mode && !simActive) {
                    if (ch.forced) {
                        cmdVal = ch.forced_val;
                    } else if (effectiveRun && g_mech_shm !is null && ch.shm_slot >= 0) {
                        if (ch.data_type == ML_DTYPE_BOOL_OUT) {
                            cmdVal = mech_gvl_get_bool_slot(ch.shm_slot) != 0 ? 1.0 : 0.0;
                        } else if (ch.data_type == ML_DTYPE_FLOAT32_OUT) {
                            cmdVal = mech_gvl_get_float_slot(ch.shm_slot);
                        } else {
                            cmdVal = cast(double)mech_gvl_get_int_slot(ch.shm_slot);
                        }
                    }
                }

                MlChanWrite cw;
                cw.chan_id   = ch.chan_id;
                cw.data_type = ch.data_type;
                cw.reserved  = 0;
                cw.raw_u32   = packChannelDoubleToRaw(ch.data_type, cmdVal);
                if (!ch.has_tx_prev || cw.raw_u32 != ch.last_tx_raw_u32 || ch.forced != ch.last_tx_forced) {
                    outboundChanged = true;
                }
                if (outCnt < MECHLINK_MAX_CHANNELS) {
                    pendingRaw[outCnt]   = cw.raw_u32;
                    pendingChIdx[outCnt] = ci;
                }
                memcpy(plBuf.ptr + off, &cw, MlChanWrite.sizeof);
                off += MlChanWrite.sizeof;
                outCnt++;
            }

            // F-18: Bypass 6 ms inter-scan rate limiter immediately whenever any outbound value, force, or flag changed!
            if ((!loopbackMode || g_ml_force_rate_limit_in_test) && !outboundChanged && n.last_io_tx_mono_ms > 0 &&
                nowMs >= n.last_io_tx_mono_ms && (nowMs - n.last_io_tx_mono_ms) < 6UL) {
                continue;
            }

            if (willClearTrips) {
                n.clear_trips_next = false;
            }
            MlCycleOutHdr co;
            n.cycle_seq32++;
            co.seq32            = n.cycle_seq32;
            co.manifest_hash32  = n.fetched_manifest_hash32;
            co.lease_timeout_ms = n.lease_timeout_ms >= MECHLINK_MIN_LEASE_MS ? n.lease_timeout_ms : MECHLINK_DEFAULT_LEASE_MS;
            co.out_count        = outCnt;
            co.master_flags     = proposedMasterFlags;
            co.reserved         = 0;
            memcpy(plBuf.ptr, &co, MlCycleOutHdr.sizeof);

            ubyte[MECHLINK_MAX_UDP_BYTES] txFrame;
            size_t txLen = mlBuildFrame(txFrame[], ML_OP_CYCLE_OUT, 0, n.uid64, plBuf.ptr, cast(ushort)off);
            if (txLen > 0) {
                if (n.awaiting_ack && n.last_tx_mono_ms > 0 && nowMs > n.last_tx_mono_ms) {
                    ulong ackBudget = max(50UL, cast(ulong)min(cast(int)n.lease_timeout_ms, 150));
                    if ((nowMs - n.last_tx_mono_ms) >= ackBudget) {
                        n.timeout_count++;
                        n.awaiting_ack = false;
                    }
                }
                ulong sendUs = mlNowMonoUs();
                if (sendNodeUnicastLocked(n, nic, txFrame[0 .. txLen])) {
                    n.last_tx_mono_ms      = nowMs;
                    n.last_tx_mono_us      = sendUs;
                    n.last_io_tx_mono_ms   = nowMs;
                    n.last_tx_master_flags = co.master_flags;
                    n.has_tx_cycle         = true;
                    for (ushort k = 0; k < outCnt && k < MECHLINK_MAX_CHANNELS; k++) {
                        size_t cIdx = pendingChIdx[k];
                        if (cIdx < n.channels.length) {
                            n.channels[cIdx].last_tx_raw_u32 = pendingRaw[k];
                            n.channels[cIdx].last_tx_forced  = n.channels[cIdx].forced;
                            n.channels[cIdx].has_tx_prev     = true;
                        }
                    }
                    n.awaiting_ack = true;
                    sentAny        = true;
                }
            }
        }
    }

    if (sentAny) {
        drainSharedUdpSocketOnce(5);
    }
}

void mechLinkForceSafeOffAll(string reason = "HOST_SAFE_OFF") {
    cast(void)reason;
    ensureMechLinkMutex();
    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    bool sentAny = false;

    synchronized (g_ml_mutex) {
        ubyte[32] frame;
        foreach (uid, ref n; g_ml_nodes) {
            if (!n.adopted) continue;
            DedicatedIoNic nic;
            if (selectNicForNode(n, nics, nic)) {
                size_t flen = mlBuildFrame(frame[], ML_OP_SAFE_OFF, 0, n.uid64, null, 0);
                if (flen > 0 && sendNodeUnicastLocked(n, nic, frame[0 .. flen])) {
                    sentAny = true;
                }
            }
            if (g_mech_shm !is null) {
                foreach (ref ch; n.channels) {
                    syncChannelForceFromShmLocked(n, ch);
                    if (ch.forced || ch.shm_slot < 0 || !mlDtypeIsOutput(ch.data_type)) continue;
                    if (ch.data_type == ML_DTYPE_BOOL_OUT) {
                        mech_gvl_set_bool_slot(ch.shm_slot, ch.safe_val != 0.0 ? 1 : 0);
                    } else if (ch.data_type == ML_DTYPE_FLOAT32_OUT) {
                        mech_gvl_set_float_slot(ch.shm_slot, ch.safe_val);
                    } else {
                        mech_gvl_set_int_slot(ch.shm_slot, clampDoubleToI64(ch.safe_val));
                    }
                }
            }
        }
    }
    if (sentAny) {
        drainSharedUdpSocketOnce(5);
    }
}

// =========================================================================
// SQLITE PERSISTENCE & /dev/shm/mech_gvl HYDRATION
// =========================================================================

void ensureMechLinkTablesOnDb(sqlite3* db) {
    if (db is null) return;
    enum string ddl = `
        CREATE TABLE IF NOT EXISTS mechlink_nodes (
            uid_hex TEXT PRIMARY KEY,
            alias_name TEXT NOT NULL,
            family_name TEXT NOT NULL,
            slot_num INTEGER NOT NULL DEFAULT 1,
            io_ifname TEXT NOT NULL DEFAULT '',
            assigned_ip TEXT NOT NULL DEFAULT '',
            endpoint TEXT NOT NULL DEFAULT '',
            udp_port INTEGER NOT NULL DEFAULT 12077,
            node_model TEXT NOT NULL DEFAULT '',
            fw_version TEXT NOT NULL DEFAULT '',
            mac_str TEXT NOT NULL DEFAULT '',
            lease_timeout_ms INTEGER NOT NULL DEFAULT 250,
            manifest_hash32 INTEGER NOT NULL DEFAULT 0,
            config_gen32 INTEGER NOT NULL DEFAULT 1,
            manifest_json TEXT NOT NULL DEFAULT '{}',
            overrides_json TEXT NOT NULL DEFAULT '{}',
            adopted_at TEXT NOT NULL DEFAULT ''
        );
    `;
    sqlite3_exec(db, ddl.toStringz(), null, null, null);
}

private int ensureMechLinkTagInShmAndDb(
    sqlite3* db,
    string familyName,
    string tagName,
    string varType,
    string initVal,
    string desc,
    string accessScope
) {
    string ts = "boot";
    int slot = getGlobalSlotIndexStrict(familyName, tagName);
    if (slot < 0 && g_mech_shm !is null) {
        slot = registerOrUpdateGlobal(tagName, varType, initVal, 0, desc, ts, initVal, 0, false, true, familyName, accessScope);
    } else if (slot >= 0 && g_mech_shm !is null) {
        auto meta = getGlobalMetaSnapshot(slot);
        if (meta.var_type_str != varType) {
            slot = registerOrUpdateGlobal(tagName, varType, initVal, 0, desc, ts, initVal, 0, false, true, familyName, accessScope);
        }
    }
    if (db !is null) {
        sqlite3_stmt* stmt = null;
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

private string mlFormatChannelValStr(ubyte dtype, double val) {
    if (!isFinite(val)) val = 0.0;
    switch (dtype) {
        case ML_DTYPE_BOOL_IN:
        case ML_DTYPE_BOOL_OUT:
            return val != 0.0 ? "true" : "false";
        case ML_DTYPE_FLOAT32_IN:
        case ML_DTYPE_FLOAT32_OUT:
            return to!string(val);
        case ML_DTYPE_UINT32_IN:
        case ML_DTYPE_UINT32_OUT:
            return to!string(clampDoubleToU32(val));
        default:
            return to!string(clampDoubleToI32(val));
    }
}

private void bindMechLinkShmTags(sqlite3* db, ref MechLinkNodeRuntime n) {
    string fam = n.family_name;
    string famDesc = format("MechLink Smart Edge (%s [%s])", n.node_model, n.uid_hex);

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

    n.slot_online   = ensureMechLinkTagInShmAndDb(db, fam, "online", "bool", "false", "MechLink live Ethernet lease health", "read_only");
    n.slot_safe_off = ensureMechLinkTagInShmAndDb(db, fam, "safe_off_active", "bool", "true", "True when MechLink outputs are forced safe", "read_only");
    n.slot_base_24v = ensureMechLinkTagInShmAndDb(db, fam, "base_24v_ok", "bool", "false", "24VDC backplane field power active", "read_only");
    n.slot_scan_us  = ensureMechLinkTagInShmAndDb(db, fam, "scan_us", "int", "0", "Node internal backplane scan duration (us)", "read_only");

    foreach (ref ch; n.channels) {
        string vt = mlChannelGvlVarType(ch.data_type);
        string initV = mlFormatChannelValStr(ch.data_type, ch.safe_val);
        string unitSuffix = ch.unit_str.length > 0 ? (" [" ~ ch.unit_str ~ "]") : "";
        string desc = format("%s Slot %u Ch %u (%s%s, %s)",
                             n.alias_name, cast(uint)ch.slot_idx, cast(uint)ch.phys_ch,
                             mlDtypeToString(ch.data_type), unitSuffix, n.node_model);
        ch.shm_slot = ensureMechLinkTagInShmAndDb(db, fam, ch.tag_name, vt, initV, desc, mlChannelGvlAccessScope(ch.data_type));
        if (ch.shm_slot >= 0 && g_mech_shm !is null) {
            string fullPath = fam ~ "." ~ ch.tag_name;
            if (ch.forced) {
                setGlobalForceState(fullPath, true, mlFormatChannelValStr(ch.data_type, ch.forced_val), true);
            } else if (atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[ch.shm_slot].forced) != 0) {
                setGlobalForceState(fullPath, false, initV, true);
            }
        }
        if (!n.online && ch.shm_slot >= 0) {
            setShmSlotQuality(ch.shm_slot, GVL_QUALITY_STALE);
        }
    }
}

private void upsertMechLinkSysDeviceMirror(sqlite3* db, const ref MechLinkNodeRuntime n) {
    if (db is null) return;
    string desc = format("MechLink v1 %s [UID %s] (%d slots, %d ch, %dms lease)",
                         n.node_model, n.uid_hex, n.slots.length, n.channels.length, n.lease_timeout_ms);
    string ep = n.assigned_ip.length > 0 ? n.assigned_ip : n.endpoint;

    sqlite3_stmt* delStmt = null;
    if (sqlite3_prepare_v2(db, "DELETE FROM sys_devices WHERE name=?1;", -1, &delStmt, null) == SQLITE_OK) {
        sqlite3_bind_text(delStmt, 1, n.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(delStmt);
        sqlite3_finalize(delStmt);
    }

    sqlite3_stmt* ins = null;
    enum string sql = `INSERT INTO sys_devices
        (name, protocol, address, port, description, last_status, group_name, comm_method, baud_rate, data_framing, hal_profile, dtr_reset_on_open)
        VALUES (?1, 'MECHLINK', ?2, ?3, ?4, ?5, ?6, 'ETHERNET', 115200, '8N1', ?7, 0);`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &ins, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(ins);
        string st = n.online ? "ONLINE" : "DISCOVERING";
        sqlite3_bind_text(ins, 1, n.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 2, ep.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(ins, 3, n.udp_port);
        sqlite3_bind_text(ins, 4, desc.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 5, st.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 6, n.family_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 7, n.node_model.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(ins);
    }

    ensureDevicesMutex();
    if (g_devices_mutex !is null) {
        synchronized (g_devices_mutex) {
            bool updated = false;
            foreach (ref gd; g_devices) {
                if (gd.name == n.alias_name) {
                    gd.protocol     = "MECHLINK";
                    gd.address      = ep;
                    gd.port         = n.udp_port;
                    gd.description  = desc;
                    gd.group_name   = n.family_name;
                    gd.comm_method  = "ETHERNET";
                    gd.hal_profile  = n.node_model;
                    gd.last_status  = n.online ? "ONLINE" : "DISCOVERING";
                    updated         = true;
                    break;
                }
            }
            if (!updated) {
                DeviceDef nd;
                nd.name              = n.alias_name;
                nd.protocol          = "MECHLINK";
                nd.address           = ep;
                nd.port              = n.udp_port;
                nd.description       = desc;
                nd.group_name        = n.family_name;
                nd.comm_method       = "ETHERNET";
                nd.baud_rate         = 115200;
                nd.data_framing      = "8N1";
                nd.hal_profile       = n.node_model;
                nd.dtr_reset_on_open = false;
                nd.last_status       = n.online ? "ONLINE" : "DISCOVERING";
                g_devices ~= nd;
            }
        }
    }
}

private string buildManifestCacheJson(const ref MechLinkNodeRuntime n) {
    JSONValue m = parseJSON("{}");
    JSONValue[] sArr;
    foreach (ref s; n.slots) {
        JSONValue sj = parseJSON("{}");
        sj["slot_idx"]      = JSONValue(cast(long)s.slot_idx);
        sj["module_kind"]   = JSONValue(cast(long)s.module_kind);
        sj["channel_count"] = JSONValue(cast(long)s.channel_count);
        sj["param_count"]   = JSONValue(cast(long)s.param_count);
        sj["module_code"]   = JSONValue(cast(long)s.module_code);
        sj["module_name"]   = JSONValue(s.module_name);
        sArr ~= sj;
    }
    m["slots"] = JSONValue(sArr);

    JSONValue[] cArr;
    foreach (ref c; n.channels) {
        JSONValue cj = parseJSON("{}");
        cj["chan_id"]      = JSONValue(cast(long)c.chan_id);
        cj["slot_idx"]     = JSONValue(cast(long)c.slot_idx);
        cj["phys_ch"]      = JSONValue(cast(long)c.phys_ch);
        cj["data_type"]    = JSONValue(cast(long)c.data_type);
        cj["flags"]        = JSONValue(cast(long)c.flags);
        cj["default_name"] = JSONValue(c.default_name);
        cj["tag_name"]     = JSONValue(c.tag_name);
        cj["unit_str"]     = JSONValue(c.unit_str);
        cArr ~= cj;
    }
    m["channels"] = JSONValue(cArr);

    JSONValue[] pArr;
    foreach (ref p; n.params) {
        JSONValue pj = parseJSON("{}");
        pj["param_id"]         = JSONValue(cast(long)p.param_id);
        pj["slot_idx"]         = JSONValue(cast(long)p.slot_idx);
        pj["phys_ch"]          = JSONValue(cast(long)p.phys_ch);
        pj["param_type"]       = JSONValue(cast(long)p.param_type);
        pj["flags"]            = JSONValue(cast(long)p.flags);
        pj["default_val"]      = JSONValue(isFinite(p.default_val) ? cast(double)p.default_val : 0.0);
        pj["min_val"]          = JSONValue(isFinite(p.min_val) ? cast(double)p.min_val : 0.0);
        pj["max_val"]          = JSONValue(isFinite(p.max_val) ? cast(double)p.max_val : 0.0);
        pj["name"]             = JSONValue(p.name);
        pj["unit_or_enum_csv"] = JSONValue(p.unit_or_enum_csv);
        pArr ~= pj;
    }
    m["params"] = JSONValue(pArr);

    JSONValue[] rArr;
    foreach (ref r; n.rpcs) {
        JSONValue rj = parseJSON("{}");
        rj["rpc_id"]    = JSONValue(cast(long)r.rpc_id);
        rj["arg_count"] = JSONValue(cast(long)r.arg_count);
        JSONValue[] at;
        for (size_t i = 0; i < 4; i++) at ~= JSONValue(cast(long)r.arg_types[i]);
        rj["arg_types"] = JSONValue(at);
        rj["name"]      = JSONValue(r.name);
        rj["summary"]   = JSONValue(r.summary);
        rArr ~= rj;
    }
    m["rpcs"] = JSONValue(rArr);
    return m.toString();
}

private string buildOverridesJson(const ref MechLinkNodeRuntime n) {
    JSONValue ov = parseJSON("{}");
    JSONValue tagsObj = parseJSON("{}");
    JSONValue forceObj = parseJSON("{}");
    JSONValue safeObj = parseJSON("{}");
    foreach (ref ch; n.channels) {
        string k = to!string(ch.chan_id);
        if (ch.tag_name.length > 0) tagsObj[k] = JSONValue(ch.tag_name);
        if (ch.forced) {
            JSONValue fj = parseJSON("{}");
            fj["forced"]     = JSONValue(true);
            fj["forced_val"] = JSONValue(isFinite(ch.forced_val) ? ch.forced_val : 0.0);
            forceObj[k] = fj;
        }
        if (ch.safe_val != 0.0) {
            safeObj[k] = JSONValue(isFinite(ch.safe_val) ? ch.safe_val : 0.0);
        }
    }
    JSONValue pObj = parseJSON("{}");
    foreach (ref pm; n.params) {
        if (pm.has_override) {
            pObj[to!string(pm.param_id)] = JSONValue(isFinite(pm.current_val) ? pm.current_val : 0.0);
        }
    }
    foreach (pid, val; n.saved_param_overrides) {
        string pk = to!string(pid);
        if ((pk in pObj) is null) {
            pObj[pk] = JSONValue(isFinite(val) ? val : 0.0);
        }
    }
    ov["tag_aliases"] = tagsObj;
    ov["forces"]      = forceObj;
    ov["safe_vals"]   = safeObj;
    ov["params"]      = pObj;
    return ov.toString();
}

private void persistMechLinkNodeToDb(sqlite3* db, ref MechLinkNodeRuntime snap) {
    if (db is null) return;
    ensureMechLinkTablesOnDb(db);
    string mJson  = buildManifestCacheJson(snap);
    string ovJson = buildOverridesJson(snap);

    sqlite3_stmt* stmt = null;
    enum string sql = `INSERT INTO mechlink_nodes
        (uid_hex, alias_name, family_name, slot_num, io_ifname, assigned_ip, endpoint, udp_port,
         node_model, fw_version, mac_str, lease_timeout_ms, manifest_hash32, config_gen32,
         manifest_json, overrides_json, adopted_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, datetime('now'))
        ON CONFLICT(uid_hex) DO UPDATE SET
            alias_name = excluded.alias_name,
            family_name = excluded.family_name,
            slot_num = excluded.slot_num,
            io_ifname = excluded.io_ifname,
            assigned_ip = excluded.assigned_ip,
            endpoint = excluded.endpoint,
            udp_port = excluded.udp_port,
            node_model = excluded.node_model,
            fw_version = excluded.fw_version,
            mac_str = excluded.mac_str,
            lease_timeout_ms = excluded.lease_timeout_ms,
            manifest_hash32 = excluded.manifest_hash32,
            config_gen32 = excluded.config_gen32,
            manifest_json = excluded.manifest_json,
            overrides_json = excluded.overrides_json;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(stmt);
        sqlite3_bind_text(stmt, 1, snap.uid_hex.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, snap.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, snap.family_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 4, snap.slot_num);
        sqlite3_bind_text(stmt, 5, snap.io_ifname.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 6, snap.assigned_ip.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 7, snap.endpoint.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 8, snap.udp_port);
        sqlite3_bind_text(stmt, 9, snap.node_model.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 10, snap.fw_version.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 11, snap.mac_str.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 12, snap.lease_timeout_ms);
        sqlite3_bind_int64(stmt, 13, cast(long)snap.fetched_manifest_hash32);
        sqlite3_bind_int64(stmt, 14, cast(long)snap.local_config_gen32);
        sqlite3_bind_text(stmt, 15, mJson.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 16, ovJson.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
    }
    upsertMechLinkSysDeviceMirror(db, snap);
}

void flushPendingMechLinkDbSync(sqlite3* dbOverride = null) nothrow {
    ensureMechLinkMutex();
    try {
        MechLinkNodeRuntime[] snaps;
        bool[] needRebind;
        synchronized (g_ml_mutex) {
            foreach (uid, ref n; g_ml_nodes) {
                if (!n.adopted) continue;
                foreach (ref ch; n.channels) syncChannelForceFromShmLocked(n, ch);
                syncNodeSavedForceMapLocked(n);
                if (n.db_sync_needed || n.shm_rebind_needed) {
                    needRebind ~= n.shm_rebind_needed;
                    n.db_sync_needed    = false;
                    n.shm_rebind_needed = false;
                    snaps ~= cloneMechLinkNodeLocked(n);
                }
            }
        }
        if (snaps.length == 0) return;
        bool anyRebound = false;
        sqlite3* targetDb = dbOverride !is null ? dbOverride : g_db;
        for (size_t i = 0; i < snaps.length; i++) {
            if (targetDb !is null && dbOverride is null && g_db_mutex !is null) {
                synchronized (g_db_mutex) {
                    if (needRebind[i]) bindMechLinkShmTags(targetDb, snaps[i]);
                    persistMechLinkNodeToDb(targetDb, snaps[i]);
                }
            } else {
                if (needRebind[i]) bindMechLinkShmTags(targetDb, snaps[i]);
                if (targetDb !is null) persistMechLinkNodeToDb(targetDb, snaps[i]);
            }
            if (needRebind[i]) {
                anyRebound = true;
                synchronized (g_ml_mutex) {
                    if (auto live = snaps[i].uid64 in g_ml_nodes) {
                        live.slot_online   = snaps[i].slot_online;
                        live.slot_safe_off = snaps[i].slot_safe_off;
                        live.slot_base_24v = snaps[i].slot_base_24v;
                        live.slot_scan_us  = snaps[i].slot_scan_us;
                        foreach (ref sc; snaps[i].channels) {
                            foreach (ref lc; live.channels) {
                                if (lc.chan_id == sc.chan_id) { lc.shm_slot = sc.shm_slot; break; }
                            }
                        }
                        pushMechLinkInputsToShmLocked(*live);
                    }
                }
            }
        }
        if (anyRebound && dbOverride is null) {
            generateMechSdkFiles(true);
        }
    } catch (Throwable) {}
}

void hydrateMechLinkFromDb(sqlite3* db) {
    ensureMechLinkMutex();
    if (db is null) return;
    ensureMechLinkTablesOnDb(db);

    MechLinkNodeRuntime[] loaded;
    {
        sqlite3_stmt* stmt = null;
        enum string q = `SELECT uid_hex, alias_name, family_name, slot_num, io_ifname, assigned_ip,
                                endpoint, udp_port, node_model, fw_version, mac_str, lease_timeout_ms,
                                manifest_hash32, config_gen32, manifest_json, overrides_json
                         FROM mechlink_nodes ORDER BY slot_num ASC, rowid ASC;`;
        if (sqlite3_prepare_v2(db, q.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                MechLinkNodeRuntime n;
                n.uid_hex = colTextMl(stmt, 0).strip().toUpper();
                if (!mlParseUidHex(n.uid_hex, n.uid64)) continue;
                n.adopted                 = true;
                n.alias_name              = colTextMl(stmt, 1).strip();
                n.family_name             = colTextMl(stmt, 2).strip().toUpper();
                n.slot_num                = sqlite3_column_int(stmt, 3);
                if (n.slot_num <= 0) n.slot_num = 1;
                n.io_ifname               = colTextMl(stmt, 4).strip();
                n.assigned_ip             = colTextMl(stmt, 5).strip();
                if (n.assigned_ip.length == 0) n.assigned_ip = format("192.168.77.%d", 10 + n.slot_num);
                n.endpoint                = colTextMl(stmt, 6).strip();
                if (n.endpoint.length == 0) n.endpoint = n.assigned_ip;
                n.udp_port                = cast(ushort)sqlite3_column_int(stmt, 7);
                if (n.udp_port == 0) n.udp_port = MECHLINK_UDP_PORT;
                n.node_model              = colTextMl(stmt, 8).strip();
                n.fw_version              = colTextMl(stmt, 9).strip();
                n.mac_str                 = colTextMl(stmt, 10).strip();
                n.lease_timeout_ms        = cast(ushort)sqlite3_column_int(stmt, 11);
                if (n.lease_timeout_ms < MECHLINK_MIN_LEASE_MS) n.lease_timeout_ms = MECHLINK_DEFAULT_LEASE_MS;
                n.manifest_hash32         = cast(uint)sqlite3_column_int64(stmt, 12);
                n.fetched_manifest_hash32 = n.manifest_hash32;
                n.local_config_gen32      = cast(uint)max(1L, sqlite3_column_int64(stmt, 13));
                refreshMechLinkIpv4Cache(n);

                string mRaw  = colTextMl(stmt, 14);
                string ovRaw = colTextMl(stmt, 15);
                try {
                    auto ov = parseJSON(ovRaw);
                    if (ov.type == JSONType.object) {
                        if ("tag_aliases" in ov && ov["tag_aliases"].type == JSONType.object) {
                            foreach (k, v; ov["tag_aliases"].object) {
                                if (v.type == JSONType.string) putBoundedUshortMap(n.saved_tag_aliases, to!ushort(k), v.str);
                            }
                        }
                        if ("forces" in ov && ov["forces"].type == JSONType.object) {
                            foreach (k, v; ov["forces"].object) {
                                if (v.type == JSONType.object) {
                                    ushort cid = to!ushort(k);
                                    putBoundedUshortMap(n.saved_forced_flags, cid, ("forced" in v && v["forced"].type == JSONType.true_));
                                    if ("forced_val" in v) {
                                        double fv = 0.0;
                                        if (v["forced_val"].type == JSONType.float_) fv = v["forced_val"].floating;
                                        else if (v["forced_val"].type == JSONType.integer) fv = cast(double)v["forced_val"].integer;
                                        putBoundedUshortMap(n.saved_forced_vals, cid, isFinite(fv) ? fv : 0.0);
                                    }
                                }
                            }
                        }
                        if ("safe_vals" in ov && ov["safe_vals"].type == JSONType.object) {
                            foreach (k, v; ov["safe_vals"].object) {
                                ushort cid = to!ushort(k);
                                double sv = 0.0;
                                if (v.type == JSONType.float_) sv = v.floating;
                                else if (v.type == JSONType.integer) sv = cast(double)v.integer;
                                putBoundedUshortMap(n.saved_safe_vals, cid, isFinite(sv) ? sv : 0.0);
                            }
                        }
                        if ("params" in ov && ov["params"].type == JSONType.object) {
                            foreach (k, v; ov["params"].object) {
                                ushort pid = to!ushort(k);
                                double pv = 0.0;
                                if (v.type == JSONType.float_) pv = v.floating;
                                else if (v.type == JSONType.integer) pv = cast(double)v.integer;
                                putBoundedUshortMap(n.saved_param_overrides, pid, isFinite(pv) ? pv : 0.0);
                            }
                        }
                    }
                } catch (Exception) {}

                try {
                    auto mj = parseJSON(mRaw);
                    if (mj.type == JSONType.object) {
                        if ("slots" in mj && mj["slots"].type == JSONType.array) {
                            foreach (sj; mj["slots"].array) {
                                if (n.slots.length >= MECHLINK_MAX_SLOTS) break;
                                MechLinkSlotRuntime sr;
                                if ("slot_idx" in sj)      sr.slot_idx      = cast(ubyte)sj["slot_idx"].integer;
                                if ("module_kind" in sj)   sr.module_kind   = cast(ubyte)sj["module_kind"].integer;
                                if ("channel_count" in sj) sr.channel_count = cast(ubyte)sj["channel_count"].integer;
                                if ("param_count" in sj)   sr.param_count   = cast(ubyte)sj["param_count"].integer;
                                if ("module_code" in sj)   sr.module_code   = cast(uint)sj["module_code"].integer;
                                if ("module_name" in sj)   sr.module_name   = sj["module_name"].str;
                                n.slots ~= sr;
                            }
                        }
                        if ("channels" in mj && mj["channels"].type == JSONType.array) {
                            static immutable string[4] reservedHydrateTags = ["online", "safe_off_active", "base_24v_ok", "scan_us"];
                            bool[string] usedHydrateTags;
                            foreach (rt; reservedHydrateTags) usedHydrateTags[rt] = true;
                            foreach (cj; mj["channels"].array) {
                                if (n.channels.length >= MECHLINK_MAX_CHANNELS) break;
                                MechLinkChannelRuntime cr;
                                if ("chan_id" in cj)      cr.chan_id      = cast(ushort)cj["chan_id"].integer;
                                if ("slot_idx" in cj)     cr.slot_idx     = cast(ubyte)cj["slot_idx"].integer;
                                if ("phys_ch" in cj)      cr.phys_ch      = cast(ubyte)cj["phys_ch"].integer;
                                if ("data_type" in cj)    cr.data_type    = cast(ubyte)cj["data_type"].integer;
                                if ("flags" in cj)        cr.flags        = cast(ubyte)cj["flags"].integer;
                                if ("default_name" in cj) cr.default_name = cj["default_name"].str;
                                if ("tag_name" in cj)     cr.tag_name     = cj["tag_name"].str;
                                if ("unit_str" in cj)     cr.unit_str     = cj["unit_str"].str;
                                string baseTag = "";
                                if (auto pSaved = cr.chan_id in n.saved_tag_aliases) {
                                    baseTag = sanitizeMechLinkIdentifier(*pSaved);
                                }
                                if (baseTag.length == 0) {
                                    baseTag = sanitizeMechLinkIdentifier(cr.tag_name);
                                }
                                if (baseTag.length == 0) {
                                    baseTag = sanitizeMechLinkIdentifier(cr.default_name);
                                }
                                if (baseTag.length == 0) {
                                    baseTag = format("s%u_ch%u", cast(uint)cr.slot_idx, cast(uint)cr.phys_ch);
                                }
                                string uniqueTag = baseTag;
                                int dup = 2;
                                while ((uniqueTag in usedHydrateTags) !is null) {
                                    uniqueTag = format("%s_%d", baseTag, dup++);
                                }
                                usedHydrateTags[uniqueTag] = true;
                                cr.tag_name = uniqueTag;
                                if (auto pf = cr.chan_id in n.saved_forced_flags) cr.forced = *pf;
                                if (auto pv = cr.chan_id in n.saved_forced_vals)  cr.forced_val = *pv;
                                if (auto ps = cr.chan_id in n.saved_safe_vals)    cr.safe_val = *ps;
                                n.channels ~= cr;
                            }
                        }
                        if ("params" in mj && mj["params"].type == JSONType.array) {
                            foreach (pj; mj["params"].array) {
                                if (n.params.length >= MECHLINK_MAX_PARAMS) break;
                                MechLinkParamRuntime pr;
                                if ("param_id" in pj)   pr.param_id   = cast(ushort)pj["param_id"].integer;
                                if ("slot_idx" in pj)   pr.slot_idx   = cast(ubyte)pj["slot_idx"].integer;
                                if ("phys_ch" in pj)    pr.phys_ch    = cast(ubyte)pj["phys_ch"].integer;
                                if ("param_type" in pj) pr.param_type = cast(ubyte)pj["param_type"].integer;
                                if ("flags" in pj)      pr.flags      = cast(ubyte)pj["flags"].integer;
                                if ("default_val" in pj) {
                                    float dv = pj["default_val"].type == JSONType.float_
                                        ? cast(float)pj["default_val"].floating
                                        : cast(float)pj["default_val"].integer;
                                    pr.default_val = isFinite(dv) ? dv : 0.0f;
                                }
                                if ("min_val" in pj) {
                                    float mnv = pj["min_val"].type == JSONType.float_
                                        ? cast(float)pj["min_val"].floating
                                        : cast(float)pj["min_val"].integer;
                                    pr.min_val = isFinite(mnv) ? mnv : 0.0f;
                                }
                                if ("max_val" in pj) {
                                    float mxv = pj["max_val"].type == JSONType.float_
                                        ? cast(float)pj["max_val"].floating
                                        : cast(float)pj["max_val"].integer;
                                    pr.max_val = isFinite(mxv) ? mxv : 0.0f;
                                }
                                if ("name" in pj)             pr.name             = pj["name"].str;
                                if ("unit_or_enum_csv" in pj) pr.unit_or_enum_csv = pj["unit_or_enum_csv"].str;
                                if (auto pov = pr.param_id in n.saved_param_overrides) {
                                    pr.has_override = true;
                                    pr.current_val  = isFinite(*pov) ? *pov : 0.0;
                                } else {
                                    pr.current_val = cast(double)pr.default_val;
                                }
                                n.params ~= pr;
                            }
                        }
                        if ("rpcs" in mj && mj["rpcs"].type == JSONType.array) {
                            foreach (rj; mj["rpcs"].array) {
                                if (n.rpcs.length >= MECHLINK_MAX_RPCS) break;
                                MechLinkRpcRuntime rr;
                                if ("rpc_id" in rj)    rr.rpc_id    = cast(ushort)rj["rpc_id"].integer;
                                if ("arg_count" in rj) rr.arg_count = cast(ubyte)rj["arg_count"].integer;
                                if ("arg_types" in rj && rj["arg_types"].type == JSONType.array) {
                                    auto arr = rj["arg_types"].array;
                                    for (size_t k = 0; k < min(arr.length, 4UL); k++) {
                                        rr.arg_types[k] = cast(ubyte)arr[k].integer;
                                    }
                                }
                                if ("name" in rj)    rr.name    = rj["name"].str;
                                if ("summary" in rj) rr.summary = rj["summary"].str;
                                n.rpcs ~= rr;
                            }
                        }
                    }
                } catch (Exception) {}

                n.manifest_complete = (n.fetched_manifest_hash32 != 0);
                bindMechLinkShmTags(db, n);
                upsertMechLinkSysDeviceMirror(db, n);
                loaded ~= n;
                if (loaded.length >= MECHLINK_MAX_NODES_CAP) break;
            }
        }
    }

    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    int[] mmSlots;
    string[] mmIps;
    string[] mmAliases;
    getMechMiniTakenSlotsAndIps(mmSlots, mmIps, mmAliases);

    bool[ulong] newUids;
    foreach (ref d; loaded) newUids[d.uid64] = true;

    bool sentAnyWire = false;
    synchronized (g_ml_mutex) {
        ulong[] removeOfflineUids;
        ubyte[32] sf;

        // F-08: Immediately de-energize & release any previously adopted racks removed by cartridge switch
        foreach (uid, ref prev; g_ml_nodes) {
            if (!prev.adopted) continue;
            DedicatedIoNic nic;
            if (selectNicForNode(prev, nics, nic)) {
                size_t sn = mlBuildFrame(sf[], ML_OP_SAFE_OFF, 0, prev.uid64, null, 0);
                if (sn > 0 && sendNodeUnicastLocked(prev, nic, sf[0 .. sn])) {
                    sentAnyWire = true;
                }
                if ((uid in newUids) is null && prev.online) {
                    uint stageIp = allocateStagingIpForMechLinkLocked(nic, prev.uid64, mmIps);
                    if (sendAssignIpLocked(prev, nic, stageIp, 0)) {
                        sentAnyWire = true;
                    }
                }
            }
            if ((uid in newUids) is null) {
                if (prev.online) {
                    prev.adopted            = false;
                    prev.slot_num           = 0;
                    prev.alias_name         = "";
                    prev.family_name        = "";
                    prev.acked_config_gen32 = 0;
                    prev.last_lease_mono_ms = 0;
                    refreshMechLinkIpv4Cache(prev);
                } else {
                    removeOfflineUids ~= uid;
                }
            }
        }
        foreach (ru; removeOfflineUids) g_ml_nodes.remove(ru);

        // Install newly hydrated racks, preserving live transport state and forcing fresh ML_OP_CONFIGURE
        foreach (ref d; loaded) {
            if (auto prev = d.uid64 in g_ml_nodes) {
                d.online             = prev.online;
                d.reported_ip        = prev.reported_ip;
                d.io_ifindex         = prev.io_ifindex;
                if (d.io_ifname.length == 0) d.io_ifname = prev.io_ifname;
                d.last_nic           = prev.last_nic;
                d.last_seen_mono_ms  = prev.last_seen_mono_ms;
                d.rx_ok_count        = prev.rx_ok_count;
                d.crc_err_count      = prev.crc_err_count;
                d.timeout_count      = prev.timeout_count;
                d.rtt_ms             = prev.rtt_ms;
                d.scan_us            = prev.scan_us;
                d.uptime_sec         = prev.uptime_sec;
                d.cycle_seq32        = prev.cycle_seq32;
                d.next_rpc_req_id    = prev.next_rpc_req_id;
                d.node_flags         = cast(ushort)((prev.node_flags & ~ML_NODE_FLAG_LEASED) | ML_NODE_FLAG_SAFE_OFF_ACTIVE);
                d.last_lease_mono_ms = 0;
                uint minGen          = prev.local_config_gen32 + 1U;
                if (minGen == 0) minGen = 1U;
                if (d.local_config_gen32 < minGen) d.local_config_gen32 = minGen;
            }
            d.acked_config_gen32 = 0;
            if (isSharedMechTestLoopbackMode()) d.endpoint = "127.0.0.1";
            refreshMechLinkIpv4Cache(d);
            g_ml_nodes[d.uid64] = d;

            if (auto cur = d.uid64 in g_ml_nodes) {
                pushMechLinkInputsToShmLocked(*cur);
                if (cur.online) {
                    DedicatedIoNic nic;
                    if (selectNicForNode(*cur, nics, nic)) {
                        int sNum = cur.slot_num > 0 ? cur.slot_num : 1;
                        uint slotIpBe = computeSlotIpv4Be(nic, sNum);
                        if (!isSharedMechTestLoopbackMode() && cur.reported_ipv4_be != 0 && cur.reported_ipv4_be != slotIpBe) {
                            if (sendAssignIpLocked(*cur, nic, slotIpBe, cast(ubyte)sNum)) {
                                sentAnyWire = true;
                            }
                        } else if (cur.manifest_complete) {
                            if (sendConfigureFrameLocked(*cur, nic)) {
                                sentAnyWire = true;
                            }
                        }
                    }
                }
            }
        }
    }

    if (sentAnyWire) {
        for (int iter = 0; iter < 4; iter++) {
            drainSharedUdpSocketOnce(15);
            bool allCfgDone = true;
            synchronized (g_ml_mutex) {
                foreach (uid, ref cur; g_ml_nodes) {
                    if (cur.adopted && cur.online && cur.manifest_complete &&
                        cur.acked_config_gen32 != cur.local_config_gen32) {
                        allCfgDone = false;
                        break;
                    }
                }
            }
            if (allCfgDone) break;
        }
    }
}

// =========================================================================
// ADOPTION, RELEASE, CHANNEL CONFIG, EDGE PARAM PUSH, & LIVE RPC API
// =========================================================================

bool adoptMechLinkNode(
    sqlite3* db,
    string uidHexRaw,
    string aliasRaw,
    out string errOut,
    int requestedSlotNum = 0
) {
    errOut = "";
    ensureMechLinkMutex();
    if (db is null) db = g_db;

    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid 64-bit MechLink UID hex.";
        return false;
    }

    string aliasClean = sanitizeMechLinkIdentifier(aliasRaw);
    if (aliasClean.length == 0) {
        errOut = "Slot alias must contain letters or digits (e.g. p1am_rack).";
        return false;
    }
    string famName = aliasClean.toUpper();

    drainSharedUdpSocketOnce(0);
    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    int[] mmSlots;
    string[] mmIps;
    string[] mmAliases;
    getMechMiniTakenSlotsAndIps(mmSlots, mmIps, mmAliases);

    foreach (ma; mmAliases) {
        if (ma == aliasClean) {
            errOut = "Alias '" ~ aliasClean ~ "' is already used by an adopted Mech-Mini slot.";
            return false;
        }
    }

    MechLinkNodeRuntime snap;
    DedicatedIoNic chosenNic;
    uint chosenIpBe = 0;

    synchronized (g_ml_mutex) {
        auto p = uid in g_ml_nodes;
        if (p is null) {
            errOut = "MechLink UID " ~ mlFormatUidHex(uid) ~ " not found in discovered list.";
            return false;
        }
        if (!p.adopted && !p.online) {
            g_ml_nodes.remove(uid);
            errOut = "MechLink node " ~ mlFormatUidHex(uid) ~ " is offline and no longer reachable.";
            return false;
        }
        foreach (otherUid, ref od; g_ml_nodes) {
            if (otherUid != uid && od.adopted && od.alias_name == aliasClean) {
                errOut = "Alias '" ~ aliasClean ~ "' is already assigned to Slot " ~ to!string(od.slot_num) ~ ".";
                return false;
            }
            if (requestedSlotNum > 0 && otherUid != uid && od.adopted && od.slot_num == requestedSlotNum) {
                errOut = "Slot " ~ to!string(requestedSlotNum) ~ " is already occupied by '" ~ od.alias_name ~ "'.";
                return false;
            }
        }
        if (requestedSlotNum > 0) {
            foreach (ms; mmSlots) {
                if (ms == requestedSlotNum) {
                    errOut = "Slot " ~ to!string(requestedSlotNum) ~ " is already occupied by a Mech-Mini device.";
                    return false;
                }
            }
        }

        int chosenSlot = requestedSlotNum > 0 ? requestedSlotNum : (p.adopted && p.slot_num > 0 ? p.slot_num : 0);
        if (chosenSlot <= 0) {
            bool[int] occupied;
            foreach (ms; mmSlots) occupied[ms] = true;
            foreach (otherUid, ref od; g_ml_nodes) {
                if (otherUid != uid && od.adopted && od.slot_num > 0) occupied[od.slot_num] = true;
            }
            for (int s = 1; s <= 64; s++) {
                if ((s in occupied) is null) { chosenSlot = s; break; }
            }
            if (chosenSlot <= 0) chosenSlot = 1;
        }

        if (!selectNicForNode(*p, nics, chosenNic)) {
            errOut = "No Ethernet port is configured as Dedicated Local I/O.";
            return false;
        }

        chosenIpBe    = computeSlotIpv4Be(chosenNic, chosenSlot);
        p.adopted     = true;
        p.slot_num    = chosenSlot;
        p.alias_name  = aliasClean;
        p.family_name = famName;
        p.assigned_ip = mlFormatIpv4Be(chosenIpBe);
        p.io_ifname   = chosenNic.ifname;
        p.io_ifindex  = chosenNic.ifindex;
        p.last_nic    = chosenNic;
        p.endpoint    = isSharedMechTestLoopbackMode() ? "127.0.0.1" : p.assigned_ip;
        refreshMechLinkIpv4Cache(*p);

        snap = cloneMechLinkNodeLocked(*p);
    }

    if (db !is null) {
        ensureMechLinkTablesOnDb(db);
        bindMechLinkShmTags(db, snap);
        persistMechLinkNodeToDb(db, snap);
    } else {
        bindMechLinkShmTags(null, snap);
    }

    bool needAssignWait = false;
    synchronized (g_ml_mutex) {
        if (auto live = uid in g_ml_nodes) {
            live.adopted       = true;
            live.slot_num      = snap.slot_num;
            live.alias_name    = snap.alias_name;
            live.family_name   = snap.family_name;
            live.assigned_ip   = snap.assigned_ip;
            live.endpoint      = snap.endpoint;
            live.slot_online   = snap.slot_online;
            live.slot_safe_off = snap.slot_safe_off;
            live.slot_base_24v = snap.slot_base_24v;
            live.slot_scan_us  = snap.slot_scan_us;
            refreshMechLinkIpv4Cache(*live);
            foreach (ref sc; snap.channels) {
                foreach (ref lc; live.channels) {
                    if (lc.chan_id == sc.chan_id) { lc.shm_slot = sc.shm_slot; break; }
                }
            }
            pushMechLinkInputsToShmLocked(*live);

            if (isSharedMechTestLoopbackMode() || live.reported_ip != live.assigned_ip) {
                sendAssignIpLocked(*live, chosenNic, chosenIpBe, cast(ubyte)live.slot_num);
                needAssignWait = true;
            } else if (live.manifest_complete) {
                sendConfigureFrameLocked(*live, chosenNic);
                needAssignWait = true;
            }
        }
    }

    if (needAssignWait) {
        drainSharedUdpSocketOnce(25);
        synchronized (g_ml_mutex) {
            if (auto live = uid in g_ml_nodes) {
                if (live.manifest_complete &&
                    ((live.node_flags & ML_NODE_FLAG_CONFIGURED) == 0 ||
                     live.acked_config_gen32 != live.local_config_gen32)) {
                    sendConfigureFrameLocked(*live, chosenNic);
                }
            }
        }
        for (int iter = 0; iter < 4; iter++) {
            drainSharedUdpSocketOnce(20);
            bool done = true;
            synchronized (g_ml_mutex) {
                if (auto live = uid in g_ml_nodes) {
                    done = !live.manifest_complete || (live.acked_config_gen32 == live.local_config_gen32);
                }
            }
            if (done) break;
        }
    }
    generateMechSdkFiles(true);
    return true;
}

void unadoptMechLinkByAlias(sqlite3* db, string aliasRaw) {
    string cleanAlias = sanitizeMechLinkIdentifier(aliasRaw);
    if (cleanAlias.length == 0) return;
    ensureMechLinkMutex();
    if (db is null) db = g_db;

    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    int[] mmSlots;
    string[] mmIps;
    string[] mmAliases;
    getMechMiniTakenSlotsAndIps(mmSlots, mmIps, mmAliases);

    string removedUidHex = "";
    string removedFam = "";
    string[] forcedTagNames;
    synchronized (g_ml_mutex) {
        ulong removeUid = 0;
        bool shouldRemove = false;
        foreach (uid, ref n; g_ml_nodes) {
            if (n.adopted && n.alias_name == cleanAlias) {
                removedFam = n.family_name;
                foreach (ref ch; n.channels) {
                    syncChannelForceFromShmLocked(n, ch);
                    if (ch.forced && ch.tag_name.length > 0) forcedTagNames ~= ch.tag_name;
                    ch.forced     = false;
                    ch.forced_val = 0.0;
                }
                n.saved_forced_flags.clear();
                n.saved_forced_vals.clear();
                DedicatedIoNic nic;
                if (selectNicForNode(n, nics, nic)) {
                    ubyte[32] sf;
                    size_t sn = mlBuildFrame(sf[], ML_OP_SAFE_OFF, 0, n.uid64, null, 0);
                    if (sn > 0) sendNodeUnicastLocked(n, nic, sf[0 .. sn]);
                    if (n.online) {
                        uint stageIp = allocateStagingIpForMechLinkLocked(nic, n.uid64, mmIps);
                        sendAssignIpLocked(n, nic, stageIp, 0);
                    }
                }
                removedUidHex = n.uid_hex;
                if (n.online) {
                    n.adopted            = false;
                    n.slot_num           = 0;
                    n.alias_name         = "";
                    n.family_name        = "";
                    n.acked_config_gen32 = 0;
                    n.last_lease_mono_ms = 0;
                    refreshMechLinkIpv4Cache(n);
                } else {
                    removeUid    = uid;
                    shouldRemove = true;
                }
                break;
            }
        }
        if (shouldRemove) {
            g_ml_nodes.remove(removeUid);
        }
    }

    if (removedFam.length > 0) {
        foreach (tn; forcedTagNames) {
            setGlobalForceState(removedFam ~ "." ~ tn, false, "", false);
        }
    }

    if (db !is null) {
        sqlite3_stmt* s1 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM mechlink_nodes WHERE alias_name=?1 OR uid_hex=?2;", -1, &s1, null) == SQLITE_OK) {
            sqlite3_bind_text(s1, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(s1, 2, removedUidHex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(s1);
            sqlite3_finalize(s1);
        }
        sqlite3_stmt* s2 = null;
        if (sqlite3_prepare_v2(db, "DELETE FROM sys_devices WHERE name=?1;", -1, &s2, null) == SQLITE_OK) {
            sqlite3_bind_text(s2, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(s2);
            sqlite3_finalize(s2);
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

/// Re-resolve cached `/dev/shm/mech_gvl` slot indices on all adopted MechLink nodes after GVL slot compaction.
void refreshMechLinkShmSlotBindings() {
    ensureMechLinkMutex();
    if (g_ml_mutex is null || g_mech_shm is null) return;
    synchronized (g_ml_mutex) {
        foreach (uid, ref n; g_ml_nodes) {
            if (!n.adopted || n.family_name.length == 0) continue;
            string fam = n.family_name;
            n.slot_online   = getGlobalSlotIndexStrict(fam, "online");
            n.slot_safe_off = getGlobalSlotIndexStrict(fam, "safe_off_active");
            n.slot_base_24v = getGlobalSlotIndexStrict(fam, "base_24v_ok");
            n.slot_scan_us  = getGlobalSlotIndexStrict(fam, "scan_us");
            foreach (ref ch; n.channels) {
                ch.shm_slot = ch.tag_name.length > 0 ? getGlobalSlotIndexStrict(fam, ch.tag_name) : -1;
            }
        }
    }
}

bool updateMechLinkAliasFromDeviceSave(sqlite3* db, string origAliasRaw, string newAliasRaw) {
    ensureMechLinkMutex();
    if (db is null) db = g_db;
    string lookupClean = sanitizeMechLinkIdentifier(origAliasRaw.length > 0 ? origAliasRaw : newAliasRaw);
    string newClean    = sanitizeMechLinkIdentifier(newAliasRaw);
    if (lookupClean.length == 0 || newClean.length == 0 || lookupClean == newClean) return false;

    string uidHex = "";
    int slotNum = 0;
    synchronized (g_ml_mutex) {
        foreach (uid, ref n; g_ml_nodes) {
            if (n.adopted && n.alias_name == lookupClean) {
                uidHex  = n.uid_hex;
                slotNum = n.slot_num;
                break;
            }
        }
    }
    if (uidHex.length == 0) return false;
    string err;
    return adoptMechLinkNode(db, uidHex, newClean, err, slotNum);
}

bool configureMechLinkChannel(
    sqlite3* db,
    string uidHexRaw,
    int chanId,
    string tagAliasRaw,
    bool hasForce,
    bool forced,
    double forcedVal,
    bool hasSafe,
    double safeVal,
    int leaseMs,
    out string errOut
) {
    errOut = "";
    ensureMechLinkMutex();
    if (db is null) db = g_db;
    if (!isFinite(forcedVal)) forcedVal = 0.0;
    if (!isFinite(safeVal))   safeVal   = 0.0;

    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid MechLink UID.";
        return false;
    }

    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];

    MechLinkNodeRuntime snap;
    MechLinkChannelRuntime updatedCh;
    string oldTag = "";
    bool chFound = false;
    bool renamed = false;

    synchronized (g_ml_mutex) {
        auto nPtr = uid in g_ml_nodes;
        if (nPtr is null || !nPtr.adopted) {
            errOut = "Adopted MechLink node not found.";
            return false;
        }
        if (leaseMs >= MECHLINK_MIN_LEASE_MS && leaseMs <= MECHLINK_MAX_LEASE_MS) {
            nPtr.lease_timeout_ms = cast(ushort)leaseMs;
        }
        foreach (ref ch; nPtr.channels) {
            syncChannelForceFromShmLocked(*nPtr, ch);
            if (cast(int)ch.chan_id == chanId) {
                if (tagAliasRaw.strip().length > 0) {
                    string cleanTag = sanitizeMechLinkIdentifier(tagAliasRaw);
                    if (cleanTag.length == 0) {
                        errOut = "Tag alias must contain letters or digits.";
                        return false;
                    }
                    static immutable string[4] res = ["online", "safe_off_active", "base_24v_ok", "scan_us"];
                    foreach (r; res) {
                        if (cleanTag == r) {
                            errOut = "Tag '" ~ cleanTag ~ "' is reserved by system diagnostics.";
                            return false;
                        }
                    }
                    foreach (ref och; nPtr.channels) {
                        if (och.chan_id != ch.chan_id && och.tag_name == cleanTag) {
                            errOut = "Tag '" ~ cleanTag ~ "' is already used on channel " ~ to!string(och.chan_id) ~ ".";
                            return false;
                        }
                    }
                    if (cleanTag != ch.tag_name) {
                        oldTag      = ch.tag_name;
                        ch.tag_name = cleanTag;
                        putBoundedUshortMap(nPtr.saved_tag_aliases, ch.chan_id, cleanTag);
                        renamed     = true;
                    }
                }
                if (hasForce) {
                    ch.forced     = forced;
                    ch.forced_val = forced ? forcedVal : 0.0;
                    if (forced) {
                        putBoundedUshortMap(nPtr.saved_forced_flags, ch.chan_id, true);
                        putBoundedUshortMap(nPtr.saved_forced_vals,  ch.chan_id, forcedVal);
                    } else {
                        nPtr.saved_forced_flags.remove(ch.chan_id);
                        nPtr.saved_forced_vals.remove(ch.chan_id);
                        if (!mlDtypeIsOutput(ch.data_type)) {
                            ch.live_val = unpackChannelRawToDouble(ch.data_type, ch.raw_u32);
                        }
                    }
                }
                if (hasSafe) {
                    ch.safe_val = safeVal;
                    putBoundedUshortMap(nPtr.saved_safe_vals, ch.chan_id, safeVal);
                    nPtr.local_config_gen32++;
                    if (nPtr.local_config_gen32 == 0) nPtr.local_config_gen32 = 1;
                }
                updatedCh = ch;
                chFound   = true;
                break;
            }
        }
        if (!chFound && chanId >= 0) {
            errOut = "Channel ID not found in node manifest.";
            return false;
        }
        syncNodeSavedForceMapLocked(*nPtr);
        snap = cloneMechLinkNodeLocked(*nPtr);
    }

    if (chFound) {
        if (renamed && oldTag.length > 0) {
            renameGlobalInShm(oldTag, updatedCh.tag_name, snap.family_name);
            if (db !is null) {
                sqlite3_stmt* delOld = null;
                if (sqlite3_prepare_v2(db, "DELETE FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=upper(?1) AND lower(name)=lower(?2);", -1, &delOld, null) == SQLITE_OK) {
                    sqlite3_bind_text(delOld, 1, snap.family_name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(delOld, 2, oldTag.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(delOld);
                    sqlite3_finalize(delOld);
                }
            }
        }
        string vt = mlChannelGvlVarType(updatedCh.data_type);
        string initV = mlFormatChannelValStr(updatedCh.data_type, updatedCh.safe_val);
        string desc = format("%s Slot %u Ch %u (%s, %s)",
                             snap.alias_name, cast(uint)updatedCh.slot_idx, cast(uint)updatedCh.phys_ch,
                             mlDtypeToString(updatedCh.data_type), snap.node_model);
        updatedCh.shm_slot = ensureMechLinkTagInShmAndDb(db, snap.family_name, updatedCh.tag_name, vt, initV, desc, mlChannelGvlAccessScope(updatedCh.data_type));

        // F-22: Unify MechLink channel forcing onto ShmVarSlot.forced / g_global_meta outside g_ml_mutex
        if (hasForce && updatedCh.shm_slot >= 0) {
            string fullPath = snap.family_name ~ "." ~ updatedCh.tag_name;
            string fValStr  = forced ? mlFormatChannelValStr(updatedCh.data_type, forcedVal) : "";
            setGlobalForceState(fullPath, forced, fValStr, forced);
        }
    }

    if (db !is null) {
        persistMechLinkNodeToDb(db, snap);
    }

    bool sentSafeCfg = false;
    synchronized (g_ml_mutex) {
        if (auto live = uid in g_ml_nodes) {
            live.last_io_tx_mono_ms = 0;
            if (chFound) {
                foreach (ref lc; live.channels) {
                    if (lc.chan_id == updatedCh.chan_id) {
                        lc.tag_name = updatedCh.tag_name;
                        lc.shm_slot = updatedCh.shm_slot;
                        syncChannelForceFromShmLocked(*live, lc);
                        break;
                    }
                }
            }
            pushMechLinkInputsToShmLocked(*live);
            if (hasSafe && live.online && live.manifest_complete) {
                DedicatedIoNic nic;
                if (selectNicForNode(*live, nics, nic)) {
                    sentSafeCfg = sendConfigureFrameLocked(*live, nic);
                }
            }
        }
    }
    if (sentSafeCfg) {
        for (int iter = 0; iter < 4; iter++) {
            drainSharedUdpSocketOnce(20);
            bool done = true;
            synchronized (g_ml_mutex) {
                if (auto live = uid in g_ml_nodes) {
                    done = (live.acked_config_gen32 == live.local_config_gen32);
                }
            }
            if (done) break;
        }
    }
    if (renamed) {
        generateMechSdkFiles(true);
    }
    return true;
}

bool configureMechLinkParams(
    sqlite3* db,
    string uidHexRaw,
    double[ushort] paramUpdates,
    bool clearSmartTrips,
    out string errOut
) {
    errOut = "";
    ensureMechLinkMutex();
    if (db is null) db = g_db;

    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid MechLink UID.";
        return false;
    }

    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    MechLinkNodeRuntime snap;
    bool sentCfg = false;

    synchronized (g_ml_mutex) {
        auto nPtr = uid in g_ml_nodes;
        if (nPtr is null) {
            errOut = "MechLink node not found.";
            return false;
        }
        foreach (pid, rawVal; paramUpdates) {
            double val = isFinite(rawVal) ? rawVal : 0.0;
            bool matched = false;
            foreach (ref pm; nPtr.params) {
                if (pm.param_id == pid) {
                    double clamped = val;
                    if (pm.max_val > pm.min_val) {
                        if (clamped < cast(double)pm.min_val) clamped = cast(double)pm.min_val;
                        if (clamped > cast(double)pm.max_val) clamped = cast(double)pm.max_val;
                    }
                    pm.has_override = true;
                    pm.current_val  = clamped;
                    putBoundedUshortMap(nPtr.saved_param_overrides, pid, clamped);
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                putBoundedUshortMap(nPtr.saved_param_overrides, pid, val);
            }
        }
        if (clearSmartTrips) {
            nPtr.clear_trips_next = true;
        }
        nPtr.last_io_tx_mono_ms = 0;
        nPtr.local_config_gen32++;
        if (nPtr.local_config_gen32 == 0) nPtr.local_config_gen32 = 1;
        DedicatedIoNic nic;
        if (selectNicForNode(*nPtr, nics, nic)) {
            sentCfg = sendConfigureFrameLocked(*nPtr, nic);
        }
        syncNodeSavedForceMapLocked(*nPtr);
        snap = cloneMechLinkNodeLocked(*nPtr);
    }

    if (sentCfg) {
        for (int iter = 0; iter < 4; iter++) {
            drainSharedUdpSocketOnce(25);
            bool done = true;
            synchronized (g_ml_mutex) {
                if (auto live = uid in g_ml_nodes) {
                    done = (live.acked_config_gen32 == live.local_config_gen32);
                }
            }
            if (done) break;
        }
    }
    if (db !is null && snap.adopted) {
        persistMechLinkNodeToDb(db, snap);
    }
    return true;
}

ushort resolveMechLinkRpcIdByName(string uidHexRaw, string rpcNameRaw, out string resolvedNameOut) {
    resolvedNameOut = "";
    ensureMechLinkMutex();
    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) return 0;
    string want = rpcNameRaw.strip().toLower();
    synchronized (g_ml_mutex) {
        if (auto nPtr = uid in g_ml_nodes) {
            foreach (ref rd; nPtr.rpcs) {
                if (want.length > 0 && rd.name.strip().toLower() == want) {
                    resolvedNameOut = rd.name;
                    return rd.rpc_id;
                }
            }
        }
    }
    return 0;
}

string getMechLinkRpcNameById(string uidHexRaw, ushort rpcId) {
    ensureMechLinkMutex();
    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) return "";
    synchronized (g_ml_mutex) {
        if (auto nPtr = uid in g_ml_nodes) {
            foreach (ref rd; nPtr.rpcs) {
                if (rd.rpc_id == rpcId) return rd.name;
            }
        }
    }
    return "";
}

bool invokeMechLinkRpc(
    string uidHexRaw,
    ushort rpcId,
    const(double)[] scalarArgs,
    out JSONValue respJson,
    out string errOut
) {
    respJson = parseJSON("{}");
    errOut   = "";
    ensureMechLinkMutex();

    ulong uid = 0;
    if (!mlParseUidHex(uidHexRaw, uid)) {
        errOut = "Invalid MechLink UID.";
        return false;
    }

    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    uint reqId = 0;

    synchronized (g_ml_mutex) {
        auto nPtr = uid in g_ml_nodes;
        if (nPtr is null) {
            errOut = "MechLink node not found.";
            return false;
        }
        if (!nPtr.online) {
            errOut = "MechLink node is offline.";
            return false;
        }
        DedicatedIoNic nic;
        if (!selectNicForNode(*nPtr, nics, nic)) {
            errOut = "No Dedicated Local I/O Ethernet interface available.";
            return false;
        }

        MlRpcCall call;
        reqId = nPtr.next_rpc_req_id++;
        if (reqId == 0) reqId = nPtr.next_rpc_req_id++;
        call.req_id32  = reqId;
        call.rpc_id    = rpcId;
        call.arg_count = cast(ubyte)min(scalarArgs.length, 4UL);
        call.reserved  = 0;

        // Match declared arg_types from RPC manifest when available
        ubyte[4] declTypes = [ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32];
        foreach (ref rd; nPtr.rpcs) {
            if (rd.rpc_id == rpcId) {
                declTypes = rd.arg_types;
                break;
            }
        }
        for (size_t i = 0; i < call.arg_count; i++) {
            ubyte at = declTypes[i] != ML_ARG_NONE ? declTypes[i] : ML_ARG_INT32;
            call.arg_types[i] = at;
            double v = isFinite(scalarArgs[i]) ? scalarArgs[i] : 0.0;
            call.args_raw[i] = (at == ML_ARG_FLOAT32) ? mlPackF32(cast(float)v) : mlPackI32(clampDoubleToI32(v));
        }

        nPtr.last_rpc       = MechLinkRpcResult.init;
        nPtr.rpc_in_flight  = true;
        nPtr.rpc_started_ms = mlNowMonoMs();
        ubyte[128] frame;
        size_t flen = mlBuildFrame(frame[], ML_OP_RPC_CALL, 0, nPtr.uid64, &call, cast(ushort)MlRpcCall.sizeof);
        if (flen == 0 || !sendNodeUnicastLocked(*nPtr, nic, frame[0 .. flen])) {
            nPtr.rpc_in_flight = false;
            errOut = "Failed to transmit ML_OP_RPC_CALL over Dedicated Local I/O.";
            return false;
        }
    }

    scope(exit) {
        synchronized (g_ml_mutex) {
            if (auto nPtr = uid in g_ml_nodes) {
                nPtr.rpc_in_flight = false;
            }
        }
    }

    // Wait up to 4200 ms for reinit_backplane (multi-slice P1.init) or 2200 ms for standard RPCs + burst chunks.
    // F-05: mechLinkCyclicScan continues uninterrupted while we wait on g_ml_rpc_cond!
    ulong deadline = mlNowMonoMs() + (rpcId == 1 ? 4200UL : 2200UL);
    MechLinkRpcResult gotRes;
    MechLinkBurstCapture gotBurst;
    bool hasBurst = false;

    while (mlNowMonoMs() < deadline) {
        drainSharedUdpSocketOnce(0);
        synchronized (g_ml_mutex) {
            if (auto nPtr = uid in g_ml_nodes) {
                if (nPtr.last_rpc.completed && nPtr.last_rpc.req_id32 == reqId) {
                    gotRes = nPtr.last_rpc;
                    if (nPtr.last_burst.req_id32 == reqId) {
                        gotBurst         = nPtr.last_burst;
                        gotBurst.samples = nPtr.last_burst.samples.dup;
                        hasBurst         = true;
                    }
                    break;
                }
            }
            if (g_ml_rpc_cond !is null) {
                g_ml_rpc_cond.wait(dur!"msecs"(4));
            }
        }
    }

    if (!gotRes.completed) {
        errOut = "Timed out waiting for ML_OP_RPC_RESP from node.";
        return false;
    }

    if (hasBurst && !gotBurst.complete) {
        ulong burstDeadline = mlNowMonoMs() + 100UL;
        while (mlNowMonoMs() < burstDeadline) {
            drainSharedUdpSocketOnce(0);
            synchronized (g_ml_mutex) {
                if (auto nPtr = uid in g_ml_nodes) {
                    if (nPtr.last_burst.req_id32 == reqId) {
                        gotBurst         = nPtr.last_burst;
                        gotBurst.samples = nPtr.last_burst.samples.dup;
                        if (gotBurst.complete) break;
                    }
                }
                if (g_ml_rpc_cond !is null) {
                    g_ml_rpc_cond.wait(dur!"msecs"(4));
                }
            }
        }
    }

    respJson["ok"]          = JSONValue(gotRes.status_code == ML_STATUS_OK);
    respJson["req_id32"]    = JSONValue(cast(long)gotRes.req_id32);
    respJson["rpc_id"]      = JSONValue(cast(long)gotRes.rpc_id);
    respJson["status_code"] = JSONValue(cast(long)gotRes.status_code);
    respJson["result_i32"]  = JSONValue(cast(long)gotRes.result_i32);
    respJson["result_f32"]  = JSONValue(isFinite(gotRes.result_f32) ? cast(double)gotRes.result_f32 : 0.0);
    respJson["msg"]         = JSONValue(gotRes.msg);

    if (hasBurst) {
        respJson["burst"] = serializeBurstCapture(gotBurst);
    }
    if (gotRes.status_code != ML_STATUS_OK) {
        errOut = gotRes.msg.length > 0 ? gotRes.msg : ("RPC failed with status " ~ to!string(gotRes.status_code));
    }
    return gotRes.status_code == ML_STATUS_OK;
}

bool getMechLinkOnlineAndStaleMs(string aliasOrIpRaw, out bool onlineOut, out double staleMsOut) nothrow {
    onlineOut  = false;
    staleMsOut = 999999999.0;
    ensureMechLinkMutex();
    try {
        string q = aliasOrIpRaw.strip().toLower();
        if (q.length == 0) return false;
        string cleanId = sanitizeMechLinkIdentifier(aliasOrIpRaw);
        ulong nowMs = mlNowMonoMs();
        synchronized (g_ml_mutex) {
            foreach (uid, ref n; g_ml_nodes) {
                if (!n.adopted) continue;
                if (n.alias_name.toLower() == q ||
                    (cleanId.length > 0 && n.alias_name == cleanId) ||
                    (n.assigned_ip.length > 0 && n.assigned_ip.toLower() == q) ||
                    (n.endpoint.length > 0 && n.endpoint.toLower() == q)) {
                    if (n.last_seen_mono_ms > 0) {
                        staleMsOut = nowMs >= n.last_seen_mono_ms ? cast(double)(nowMs - n.last_seen_mono_ms) : 0.0;
                    }
                    ulong freshBudget = max(1500UL, cast(ulong)n.lease_timeout_ms * 4UL);
                    onlineOut = n.online &&
                                !mlIsLeaseExpired(n, nowMs) &&
                                n.last_seen_mono_ms > 0 &&
                                (nowMs <= n.last_seen_mono_ms || (nowMs - n.last_seen_mono_ms) <= freshBudget);
                    return true;
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

bool getMechLinkDiagnosticsByAlias(string aliasRaw, out MechLinkDiagSnapshot outSnap) {
    outSnap = MechLinkDiagSnapshot.init;
    string clean = sanitizeMechLinkIdentifier(aliasRaw);
    if (clean.length == 0) return false;
    ensureMechLinkMutex();
    drainSharedUdpSocketOnce(0);
    ulong nowMs = mlNowMonoMs();

    synchronized (g_ml_mutex) {
        foreach (uid, ref n; g_ml_nodes) {
            if (n.adopted && n.alias_name == clean) {
                outSnap.found            = true;
                outSnap.slot_num         = n.slot_num;
                outSnap.io_ifname        = n.io_ifname;
                outSnap.assigned_ip      = n.assigned_ip;
                outSnap.uid_hex          = n.uid_hex;
                outSnap.node_model       = n.node_model;
                string ep                = n.assigned_ip.length > 0 ? n.assigned_ip : n.endpoint;
                outSnap.endpoint         = ep;
                outSnap.udp_port         = n.udp_port;
                outSnap.endpoint_display = format("%s:%u", ep, n.udp_port > 0 ? n.udp_port : MECHLINK_UDP_PORT);
                outSnap.online           = n.online;
                outSnap.rtt_ms           = isNaN(n.rtt_ms) ? 0.0 : n.rtt_ms;
                outSnap.rx_ok_count      = n.rx_ok_count;
                outSnap.crc_err_count    = n.crc_err_count;
                outSnap.timeout_count    = n.timeout_count;
                outSnap.watchdog_state   = mlWatchdogState(n, nowMs);
                outSnap.lease_timeout_ms = n.lease_timeout_ms;
                outSnap.scan_us          = n.scan_us;
                outSnap.base_24v_ok      = (n.node_flags & ML_NODE_FLAG_BASE_24V_ACTIVE) != 0;
                return true;
            }
        }
    }
    return false;
}

// =========================================================================
// JSON SERIALIZATION & SELFTEST HELPERS
// =========================================================================

private JSONValue serializeBurstCapture(const ref MechLinkBurstCapture b) {
    JSONValue j = parseJSON("{}");
    j["req_id32"]           = JSONValue(cast(long)b.req_id32);
    j["chan_id"]            = JSONValue(cast(long)b.chan_id);
    j["total_samples"]      = JSONValue(cast(long)b.total_samples);
    j["received_samples"]   = JSONValue(cast(long)b.received_samples);
    j["sample_interval_us"] = JSONValue(cast(long)b.sample_interval_us);
    j["actual_span_us"]     = JSONValue(cast(long)b.actual_span_us);
    j["complete"]           = JSONValue(b.complete);
    JSONValue[] sArr;
    sArr.reserve(b.samples.length);
    foreach (sv; b.samples) {
        sArr ~= JSONValue(isFinite(sv) ? cast(double)sv : 0.0);
    }
    j["samples"] = JSONValue(sArr);
    return j;
}

private JSONValue serializeMechLinkNode(const ref MechLinkNodeRuntime n, ulong nowMs) {
    JSONValue j = parseJSON("{}");
    bool leaseExp = mlIsLeaseExpired(n, nowMs);

    j["uid_hex"]          = JSONValue(n.uid_hex);
    j["adopted"]          = JSONValue(n.adopted);
    j["slot_num"]         = JSONValue(cast(long)n.slot_num);
    j["alias_name"]       = JSONValue(n.alias_name);
    j["family_name"]      = JSONValue(n.family_name);
    j["node_model"]       = JSONValue(n.node_model);
    j["fw_version"]       = JSONValue(n.fw_version);
    j["mac"]              = JSONValue(n.mac_str);
    j["transport"]        = JSONValue("ETHERNET_UDP");
    j["io_ifname"]        = JSONValue(n.io_ifname);
    j["assigned_ip"]      = JSONValue(n.assigned_ip);
    j["reported_ip"]      = JSONValue(n.reported_ip);
    j["endpoint"]         = JSONValue(n.assigned_ip.length > 0 ? n.assigned_ip : n.endpoint);
    j["udp_port"]         = JSONValue(cast(long)n.udp_port);
    j["manifest_hash32"]  = JSONValue(format("0x%08X", n.manifest_hash32));
    j["manifest_ready"]   = JSONValue(n.manifest_complete);
    j["config_gen32"]     = JSONValue(cast(long)n.local_config_gen32);
    j["lease_timeout_ms"] = JSONValue(cast(long)n.lease_timeout_ms);
    j["node_flags"]       = JSONValue(cast(long)n.node_flags);
    j["base_24v_active"]  = JSONValue((n.node_flags & ML_NODE_FLAG_BASE_24V_ACTIVE) != 0);
    j["leased"]           = JSONValue(((n.node_flags & ML_NODE_FLAG_LEASED) != 0) && !leaseExp);
    j["configured"]       = JSONValue((n.node_flags & ML_NODE_FLAG_CONFIGURED) != 0);
    j["fault_present"]    = JSONValue((n.node_flags & ML_NODE_FLAG_FAULT_PRESENT) != 0);
    j["safe_off_active"]  = JSONValue(((n.node_flags & ML_NODE_FLAG_SAFE_OFF_ACTIVE) != 0) || leaseExp);
    j["watchdog_tripped"] = JSONValue(((n.node_flags & ML_NODE_FLAG_WATCHDOG_TRIPPED) != 0) || leaseExp);
    j["watchdog_state"]   = JSONValue(mlWatchdogState(n, nowMs));
    j["online"]           = JSONValue(n.online);
    j["scan_us"]          = JSONValue(cast(long)n.scan_us);
    j["uptime_sec"]       = JSONValue(cast(long)n.uptime_sec);
    j["rtt_ms"]           = JSONValue(isNaN(n.rtt_ms) ? 0.0 : n.rtt_ms);
    j["rx_ok_count"]      = JSONValue(cast(long)n.rx_ok_count);
    j["crc_err_count"]    = JSONValue(cast(long)n.crc_err_count);
    j["timeout_count"]    = JSONValue(cast(long)n.timeout_count);

    JSONValue[] sArr;
    foreach (ref s; n.slots) {
        JSONValue sj = parseJSON("{}");
        sj["slot_idx"]      = JSONValue(cast(long)s.slot_idx);
        sj["module_kind"]   = JSONValue(mlModuleKindToString(s.module_kind));
        sj["channel_count"] = JSONValue(cast(long)s.channel_count);
        sj["param_count"]   = JSONValue(cast(long)s.param_count);
        sj["module_code"]   = JSONValue(format("0x%08X", s.module_code));
        sj["module_name"]   = JSONValue(s.module_name);
        sArr ~= sj;
    }
    j["slots"] = JSONValue(sArr);

    JSONValue[] cArr;
    foreach (ref c; n.channels) {
        JSONValue cj = parseJSON("{}");
        cj["chan_id"]       = JSONValue(cast(long)c.chan_id);
        cj["slot_idx"]      = JSONValue(cast(long)c.slot_idx);
        cj["phys_ch"]       = JSONValue(cast(long)c.phys_ch);
        cj["data_type"]     = JSONValue(mlDtypeToString(c.data_type));
        cj["is_output"]     = JSONValue(mlDtypeIsOutput(c.data_type));
        cj["flags"]         = JSONValue(cast(long)c.flags);
        cj["default_name"]  = JSONValue(c.default_name);
        cj["tag_name"]      = JSONValue(c.tag_name);
        cj["gvl_path"]      = JSONValue(n.adopted ? ("g." ~ n.alias_name ~ "." ~ c.tag_name) : "");
        cj["unit_str"]      = JSONValue(c.unit_str);
        cj["fault_bits"]    = JSONValue(cast(long)c.fault_bits);
        cj["forced"]        = JSONValue(c.forced);
        cj["forced_val"]    = JSONValue(isFinite(c.forced_val) ? c.forced_val : 0.0);
        cj["safe_val"]      = JSONValue(isFinite(c.safe_val) ? c.safe_val : 0.0);
        cj["live_val"]      = JSONValue(isFinite(c.live_val) ? c.live_val : 0.0);

        string[] fLabels;
        if ((c.fault_bits & ML_FAULT_BURNOUT) != 0)      fLabels ~= "BURNOUT";
        if ((c.fault_bits & ML_FAULT_UNDER_RANGE) != 0)  fLabels ~= "UNDER_RANGE";
        if ((c.fault_bits & ML_FAULT_OVER_RANGE) != 0)   fLabels ~= "OVER_RANGE";
        if ((c.fault_bits & ML_FAULT_MISSING_24V) != 0)  fLabels ~= "MISSING_24V";
        if ((c.fault_bits & ML_FAULT_HSC_OVERFLOW) != 0) fLabels ~= "HSC_OVERFLOW";
        if ((c.fault_bits & ML_FAULT_SMART_TRIP) != 0)   fLabels ~= "SMART_TRIP";
        JSONValue[] fJv;
        foreach (fl; fLabels) fJv ~= JSONValue(fl);
        cj["fault_labels"] = JSONValue(fJv);
        cArr ~= cj;
    }
    j["channels"] = JSONValue(cArr);

    JSONValue[] pArr;
    foreach (ref p; n.params) {
        JSONValue pj = parseJSON("{}");
        pj["param_id"]         = JSONValue(cast(long)p.param_id);
        pj["slot_idx"]         = JSONValue(cast(long)p.slot_idx);
        pj["phys_ch"]          = JSONValue(cast(long)p.phys_ch);
        pj["param_type"]       = JSONValue(mlParamTypeToString(p.param_type));
        pj["hw_reconfig"]      = JSONValue((p.flags & ML_PFLAG_HW_RECONFIG) != 0);
        pj["default_val"]      = JSONValue(isFinite(p.default_val) ? cast(double)p.default_val : 0.0);
        pj["min_val"]          = JSONValue(isFinite(p.min_val) ? cast(double)p.min_val : 0.0);
        pj["max_val"]          = JSONValue(isFinite(p.max_val) ? cast(double)p.max_val : 0.0);
        pj["current_val"]      = JSONValue(isFinite(p.current_val) ? p.current_val : 0.0);
        pj["has_override"]     = JSONValue(p.has_override);
        pj["name"]             = JSONValue(p.name);
        pj["unit_or_enum_csv"] = JSONValue(p.unit_or_enum_csv);
        pArr ~= pj;
    }
    j["params"] = JSONValue(pArr);

    JSONValue[] rArr;
    foreach (ref r; n.rpcs) {
        JSONValue rj = parseJSON("{}");
        rj["rpc_id"]    = JSONValue(cast(long)r.rpc_id);
        rj["arg_count"] = JSONValue(cast(long)r.arg_count);
        JSONValue[] at;
        for (size_t i = 0; i < r.arg_count && i < 4; i++) {
            at ~= JSONValue(r.arg_types[i] == ML_ARG_FLOAT32 ? "FLOAT32" : "INT32");
        }
        rj["arg_types"] = JSONValue(at);
        rj["name"]      = JSONValue(r.name);
        rj["summary"]   = JSONValue(r.summary);
        rArr ~= rj;
    }
    j["rpcs"] = JSONValue(rArr);

    if (n.last_rpc.completed) {
        JSONValue lr = parseJSON("{}");
        lr["req_id32"]    = JSONValue(cast(long)n.last_rpc.req_id32);
        lr["rpc_id"]      = JSONValue(cast(long)n.last_rpc.rpc_id);
        lr["status_code"] = JSONValue(cast(long)n.last_rpc.status_code);
        lr["result_i32"]  = JSONValue(cast(long)n.last_rpc.result_i32);
        lr["result_f32"]  = JSONValue(isFinite(n.last_rpc.result_f32) ? cast(double)n.last_rpc.result_f32 : 0.0);
        lr["msg"]         = JSONValue(n.last_rpc.msg);
        j["last_rpc"]     = lr;
    }
    if (n.last_burst.total_samples > 0) {
        j["last_burst"] = serializeBurstCapture(n.last_burst);
    }
    return j;
}

JSONValue buildMechLinkStateJson() {
    ensureMechLinkMutex();
    drainSharedUdpSocketOnce(0);
    DedicatedIoNic[16] nicsBuf;
    size_t nicCnt = copyDedicatedIoNicsToBuf(nicsBuf[]);
    auto nics = nicsBuf[0 .. nicCnt];
    JSONValue unassignedBeacons = getUnassignedPortBeaconsJson();
    ulong rxPkts, txPkts;
    getSharedUdpPacketCounters(rxPkts, txPkts);
    ulong droppedCnt = getMechMiniDroppedNonIoPackets();

    JSONValue root = parseJSON("{}");
    JSONValue[] ioNicsArr;
    foreach (ref dn; nics) {
        JSONValue nj = parseJSON("{}");
        nj["ifname"]  = JSONValue(dn.ifname);
        nj["ifindex"] = JSONValue(cast(long)dn.ifindex);
        nj["host_ip"] = JSONValue(mlFormatIpv4Be(dn.host_ipv4_be));
        ioNicsArr ~= nj;
    }

    JSONValue[] discArr;
    JSONValue[] adoptArr;
    ulong nowSnap = mlNowMonoMs();

    synchronized (g_ml_mutex) {
        ulong[] discKeys;
        ulong[] adoptKeys;
        foreach (k, ref v; g_ml_nodes) {
            if (v.adopted) {
                foreach (ref ch; v.channels) syncChannelForceFromShmLocked(v, ch);
                syncNodeSavedForceMapLocked(v);
                adoptKeys ~= k;
            } else if (v.online) {
                discKeys ~= k;
            }
        }
        sort(discKeys);
        sort!((a, b) => (g_ml_nodes[a].slot_num != g_ml_nodes[b].slot_num)
                        ? (g_ml_nodes[a].slot_num < g_ml_nodes[b].slot_num)
                        : (a < b))(adoptKeys);

        foreach (k; discKeys)  discArr  ~= serializeMechLinkNode(g_ml_nodes[k], nowSnap);
        foreach (k; adoptKeys) adoptArr ~= serializeMechLinkNode(g_ml_nodes[k], nowSnap);
    }

    ushort boundPort = getSharedMechUdpBoundPort();
    root["udp_port"]                = JSONValue(cast(long)(boundPort > 0 ? boundPort : MECHLINK_UDP_PORT));
    root["dedicated_io_nics"]       = JSONValue(ioNicsArr);
    root["udp_rx_packets"]          = JSONValue(cast(long)rxPkts);
    root["udp_tx_packets"]          = JSONValue(cast(long)txPkts);
    root["dropped_non_io_packets"]  = JSONValue(cast(long)droppedCnt);
    root["unassigned_port_beacons"] = unassignedBeacons;
    root["discovered"]              = JSONValue(discArr);
    root["adopted"]                 = JSONValue(adoptArr);
    return root;
}

void clearMechLinkRegistryForTest() {
    ensureMechLinkMutex();
    synchronized (g_ml_mutex) {
        g_ml_nodes.clear();
    }
}

void forceMechLinkNodeOfflineForTest(ulong uid) {
    ensureMechLinkMutex();
    synchronized (g_ml_mutex) {
        if (auto p = uid in g_ml_nodes) {
            p.online            = false;
            p.last_lease_mono_ms = 0;
            pushMechLinkInputsToShmLocked(*p);
        }
    }
}
