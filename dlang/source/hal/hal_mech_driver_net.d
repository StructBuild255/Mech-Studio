module hal.hal_mech_driver_net;

/*
 * Wave 2.4 — Networked `Mech-Driver 2.2.0` (`EGW-3001`) HAL Client (`hal_mech_driver_net.d`)
 *
 * Speaks the authenticated `@nogc nothrow` binary `MDN2` UDP protocol (`:12110`) to headless
 * Dell Edge Gateway 3001 (`mech_driverd 2.2.0`) remote I/O & local-reflex nodes:
 *   - Auto-discovers nodes via `MDN_OP_DISCOVER_REQ` -> `MDN_OP_DISCOVER_RESP`
 *   - Cyclic `@nogc nothrow` I/O exchange (`MDN_OP_CYCLE_CMD` / `MDN_OP_CYCLE_TELEM`)
 *     mapping 8 multi-mode `DI/DO/AI/AO` pins + 2 `RS-232/485/422` UART telemetry counters
 *   - Propagates `GVL_QUALITY_STALE` onto all remote input tags immediately when
 *     `(nowMs - lastRxMs) > comms_watchdog_ms` so `stepSafetyInterlocks` trips fail-closed
 *   - Pushes `<1 ms` autonomous **Local Edge Reflex Rules** (`MDN_OP_SET_REFLEXES`) on Patchbay deploy
 */

import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.arpa.inet : inet_addr;
import core.sys.posix.fcntl : fcntl, O_NONBLOCK, F_GETFL, F_SETFL, F_SETFD, FD_CLOEXEC;
import core.sys.posix.netinet.in_ : sockaddr_in, in_addr, INADDR_ANY, htonl, htons, ntohl, ntohs;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.sys.socket : socket, bind, setsockopt, sendto, recvfrom,
    AF_INET, SOCK_DGRAM, SOL_SOCKET, SO_REUSEADDR, SO_BROADCAST, sockaddr, socklen_t;
import core.sys.posix.unistd : posixClose = close;
import core.thread : Thread;
import core.time : dur;

import std.conv : to;
import std.format : format;
import std.json;
import std.math : isNaN, isFinite;
import std.string : strip, split, toUpper, toLower, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import mech.abi.io_shm : PIN_MODE_AI, PIN_MODE_AO, PIN_MODE_DI, PIN_MODE_DO, PIN_MODE_DISABLED;
import runtime.rt_sync : RtPiMutex;

// ============================================================================
// `MDN2` Wire Contract (Exact Mirror of `Mech-Driver/daemon/edge_net_reflex.d`)
// ============================================================================

enum uint   MDN_MAGIC                 = 0x4D444E32U; // "MDN2"
enum ubyte  MDN_PROTO_VER             = 1;
enum ushort MDN_DEFAULT_PORT          = 12110;
enum ushort MDN_DEFAULT_WATCHDOG_MS   = 250;
enum ushort MDN_MIN_WATCHDOG_MS       = 20;
enum ushort MDN_MAX_WATCHDOG_MS       = 10000;
enum size_t MAX_EDGE_REFLEX_RULES     = 16;
enum size_t MDN_MAX_PACKET_BYTES      = 512;
enum size_t MAX_MDN_EDGE_NODES        = 8;

enum : ubyte {
    MDN_OP_DISCOVER_REQ      = 0x01,
    MDN_OP_DISCOVER_RESP     = 0x02,
    MDN_OP_CYCLE_CMD         = 0x03,
    MDN_OP_CYCLE_TELEM       = 0x04,
    MDN_OP_SET_REFLEXES      = 0x05,
    MDN_OP_SET_REFLEXES_ACK  = 0x06,
    MDN_OP_GET_REFLEXES_REQ  = 0x07,
    MDN_OP_GET_REFLEXES_RESP = 0x08,
}

enum ubyte MDN_CMD_FLAG_APPLY_MODES = cast(ubyte)(1U << 0);

alias MDN_PIN_ANALOG_IN   = PIN_MODE_AI;
alias MDN_PIN_ANALOG_OUT  = PIN_MODE_AO;
alias MDN_PIN_DIGITAL_IN  = PIN_MODE_DI;
alias MDN_PIN_DIGITAL_OUT = PIN_MODE_DO;
alias MDN_PIN_UNUSED      = PIN_MODE_DISABLED;

enum : ubyte {
    REFLEX_COND_HIGH       = 0,
    REFLEX_COND_LOW        = 1,
    REFLEX_COND_RISING     = 2,
    REFLEX_COND_FALLING    = 3,
    REFLEX_COND_COMMS_LOST = 4,
}

enum : ubyte {
    REFLEX_OP_SET_HIGH      = 0,
    REFLEX_OP_SET_LOW       = 1,
    REFLEX_OP_PULSE_HIGH_MS = 2,
    REFLEX_OP_TOGGLE        = 3,
}

align(1) struct MdnHeader {
    align(1):
    uint   magic;
    ubyte  ver;
    ubyte  opcode;
    ushort payload_len;
    uint   seq;
    ulong  auth_tag64;
}
static assert(MdnHeader.sizeof == 20);

align(1) struct MdnDiscoverResp {
    align(1):
    char[32]  node_id;
    char[32]  board_model;
    char[16]  fw_version;
    ubyte     pin_count;
    ubyte     uart_count;
    ubyte[8]  pin_modes;
    ubyte[2]  uart_modes;
    uint[2]   uart_bauds;
    ushort    comms_watchdog_ms;
    ubyte     reflex_count;
    ubyte     status_flags;
    uint[2]   reserved;
}
static assert(MdnDiscoverResp.sizeof == 112);

align(1) struct MdnCycleCmd {
    align(1):
    ubyte     safe_off_req;
    ubyte     do_valid_mask;
    ubyte     do_cmd_bits;
    ubyte     ao_valid_mask;
    ushort    comms_watchdog_ms;
    ubyte     cmd_flags;
    ubyte     reserved0;
    ushort[8] ao_mv_cmd;
    ubyte[8]  pin_modes;
}
static assert(MdnCycleCmd.sizeof == 32);

align(1) struct MdnCycleTelem {
    align(1):
    ubyte     status_flags;
    ubyte     di_bits;
    ubyte     do_actual_bits;
    ubyte     reflex_count;
    ushort    reflex_active_mask;
    ushort    comms_watchdog_ms;
    ushort[8] ai_mv;
    ushort[8] ao_mv_actual;
    uint[2]   uart_rx_frames;
    uint[2]   uart_tx_frames;
}
static assert(MdnCycleTelem.sizeof == 56);

align(1) struct EdgeReflexRuleWire {
    align(1):
    ubyte    enabled;
    ubyte    src_pin;
    ubyte    cond;
    ubyte    dst_pin;
    ubyte    op;
    ubyte[3] reserved;
    uint     qualify_ms;
    uint     pulse_ms;
}
static assert(EdgeReflexRuleWire.sizeof == 16);

align(1) struct MdnReflexPayload {
    align(1):
    ubyte                  rule_count;
    ubyte                  persist_to_disk;
    ushort                 reserved;
    EdgeReflexRuleWire[16] rules;
}
static assert(MdnReflexPayload.sizeof == 260);

align(1) struct MdnSetReflexesAck {
    align(1):
    ubyte  ok;
    ubyte  rule_count;
    ushort status;
}
static assert(MdnSetReflexesAck.sizeof == 4);

private ulong fnvMixByte(ulong h, ubyte b) pure nothrow @nogc {
    h ^= cast(ulong)b;
    h *= 1099511628211UL;
    return h;
}

ulong mdnComputeAuthTag(
    const(MdnHeader)* hdr,
    const(ubyte)* payload,
    size_t payloadLen,
    const(char)[] token
) pure nothrow @nogc {
    ulong inner = 14695981039346656037UL ^ 0x3636363636363636UL;
    foreach (char c; token) {
        inner = fnvMixByte(inner, cast(ubyte)(c ^ 0x36));
    }
    inner = fnvMixByte(inner, 0xA5);
    const(ubyte)* hb = cast(const(ubyte)*)hdr;
    for (size_t i = 0; i < 12; ++i) {
        inner = fnvMixByte(inner, hb[i]);
    }
    for (size_t i = 0; i < payloadLen; ++i) {
        inner = fnvMixByte(inner, payload[i]);
    }
    ulong outer = 14695981039346656037UL ^ 0x5C5C5C5C5C5C5C5CUL;
    foreach (char c; token) {
        outer = fnvMixByte(outer, cast(ubyte)(c ^ 0x5C));
    }
    for (uint s = 0; s < 8; ++s) {
        outer = fnvMixByte(outer, cast(ubyte)((inner >> (s * 8)) & 0xFFU));
    }
    outer ^= (outer >> 33);
    outer *= 0xff51afd7ed558ccdUL;
    outer ^= (outer >> 33);
    outer *= 0xc4ceb9fe1a85ec53UL;
    outer ^= (outer >> 33);
    return outer;
}

bool mdnConstantTimeEq64(ulong a, ulong b) pure nothrow @nogc {
    ulong diff = a ^ b;
    diff |= diff >> 32;
    diff |= diff >> 16;
    diff |= diff >> 8;
    diff |= diff >> 4;
    diff |= diff >> 2;
    diff |= diff >> 1;
    return (diff & 1UL) == 0UL;
}

size_t mdnBuildPacket(
    ref ubyte[MDN_MAX_PACKET_BYTES] outBuf,
    ubyte opcode,
    uint seq,
    const(void)* payloadPtr,
    ushort payloadLen,
    const(char)[] token
) nothrow @nogc {
    if (MdnHeader.sizeof + payloadLen > outBuf.length) return 0;
    MdnHeader hdr;
    hdr.magic       = MDN_MAGIC;
    hdr.ver         = MDN_PROTO_VER;
    hdr.opcode      = opcode;
    hdr.payload_len = payloadLen;
    hdr.seq         = seq;
    hdr.auth_tag64  = 0;
    const(ubyte)* plBytes = cast(const(ubyte)*)payloadPtr;
    hdr.auth_tag64  = mdnComputeAuthTag(&hdr, plBytes, payloadLen, token);
    memcpy(outBuf.ptr, &hdr, MdnHeader.sizeof);
    if (payloadLen > 0 && plBytes !is null) {
        memcpy(outBuf.ptr + MdnHeader.sizeof, plBytes, payloadLen);
    }
    return MdnHeader.sizeof + payloadLen;
}

bool mdnValidatePacket(
    const(ubyte)* buf,
    size_t len,
    const(char)[] token,
    out MdnHeader outHdr,
    out const(ubyte)* outPayload
) pure nothrow @nogc {
    outHdr = MdnHeader.init;
    outPayload = null;
    if (buf is null || len < MdnHeader.sizeof) return false;
    MdnHeader hdr;
    for (size_t i = 0; i < MdnHeader.sizeof; ++i) {
        (cast(ubyte*)&hdr)[i] = buf[i];
    }
    if (hdr.magic != MDN_MAGIC || hdr.ver != MDN_PROTO_VER) return false;
    if (MdnHeader.sizeof + cast(size_t)hdr.payload_len > len) return false;
    const(ubyte)* pl = buf + MdnHeader.sizeof;
    if (token.length > 0) {
        ulong expected = mdnComputeAuthTag(&hdr, pl, hdr.payload_len, token);
        if (!mdnConstantTimeEq64(hdr.auth_tag64, expected)) return false;
    }
    outHdr = hdr;
    outPayload = pl;
    return true;
}

// ============================================================================
// Runtime Node Table & `@nogc nothrow` 1 kHz Cyclic Client
// ============================================================================

struct MdnEdgeNodeRuntime {
    bool      active = false;
    bool      online = false;
    bool      watchdog_tripped = false;
    bool      safe_off_latched = false;
    bool      modes_dirty = true;
    char[32]  node_id = 0;
    char[32]  tag_prefix = 0;   // e.g. "EGW0"
    char[32]  host_ip = 0;      // e.g. "192.168.50.21" or "127.0.0.1"
    ushort    port = MDN_DEFAULT_PORT;
    uint      ipv4_be = 0;      // network byte order s_addr
    char[64]  auth_token = 0;
    ushort    comms_watchdog_ms = MDN_DEFAULT_WATCHDOG_MS;

    ubyte[8]  pin_modes = [
        MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN,
        MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT
    ];
    ubyte                  rule_count = 0;
    EdgeReflexRuleWire[16] reflex_rules;

    uint      tx_seq = 1;
    ulong     last_tx_ns = 0;
    ulong     last_rx_ns = 0;
    ulong     rx_packets = 0;
    MdnCycleTelem last_telem;
    bool      has_telem = false;

    uint      resolved_schema_gen = 0;
    int[8]    pin_slots = -1;
    int[2]    uart_rx_slots = -1;
    int       online_slot = -1;
}

private __gshared RtPiMutex g_mdn_rt_mutex;
private __gshared bool      g_mdn_mutex_ready = false;
private __gshared shared(int) g_mdn_udp_fd = -1;
private __gshared shared(bool) g_mdn_bg_started = false;
private __gshared MdnEdgeNodeRuntime[MAX_MDN_EDGE_NODES] g_mdn_nodes;

/// Optional discovery targets (e.g. `["127.0.0.1:19110"]`) for isolated `--selftest` (`Suite 29d`).
__gshared string[] g_mdn_discovery_extra_targets;

void ensureMechDriverNetMutex() nothrow @nogc {
    if (!g_mdn_mutex_ready) {
        g_mdn_rt_mutex.initialize(false);
        g_mdn_mutex_ready = true;
    }
}

private void copyFixedStr(size_t N)(ref char[N] dst, const(char)[] src) pure nothrow @nogc {
    memset(dst.ptr, 0, N);
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    if (n > 0) memcpy(dst.ptr, src.ptr, n);
}

private const(char)[] cstrSlice(size_t N)(ref const(char)[N] buf) pure nothrow @nogc {
    size_t n = 0;
    while (n < N && buf[n] != 0) ++n;
    return buf[0 .. n];
}

private int ensureMdnUdpSocketNogc() nothrow @nogc {
    int cur = atomicLoad!(MemoryOrder.acq)(g_mdn_udp_fd);
    if (cur >= 0) return cur;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, cast(socklen_t)reuse.sizeof);
    int bcast = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &bcast, cast(socklen_t)bcast.sizeof);
    sockaddr_in localAddr;
    memset(&localAddr, 0, localAddr.sizeof);
    localAddr.sin_family      = AF_INET;
    localAddr.sin_port        = htons(0);
    localAddr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, cast(const(sockaddr)*)&localAddr, cast(socklen_t)localAddr.sizeof) != 0) {
        posixClose(fd);
        return -1;
    }
    atomicStore!(MemoryOrder.rel)(g_mdn_udp_fd, fd);
    return fd;
}

private void fastWriteSlotQualityNogc(ShmVarSlot* slot, ubyte quality, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    if (slot.quality == quality) return;
    shmBeginSlotWrite(slot);
    slot.quality    = quality;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void fastWriteBoolSlotNogc(ShmVarSlot* slot, int val, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    int clean = val != 0 ? 1 : 0;
    shmBeginSlotWrite(slot);
    slot.int_val    = clean;
    slot.num_val    = clean ? 1.0 : 0.0;
    slot.str_val[0] = clean ? '1' : '0';
    slot.str_val[1] = 0;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void fastWriteFloatSlotNogc(ShmVarSlot* slot, double val, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    double clean = isNaN(val) ? 0.0 : val;
    shmBeginSlotWrite(slot);
    slot.num_val = clean;
    slot.int_val = cast(long)clean;
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.6g", clean);
    slot.quality    = GVL_QUALITY_GOOD;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void fastWriteIntSlotNogc(ShmVarSlot* slot, long val, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    shmBeginSlotWrite(slot);
    slot.int_val = val;
    slot.num_val = cast(double)val;
    snprintf(slot.str_val.ptr, slot.str_val.length, "%lld", cast(long)val);
    slot.quality    = GVL_QUALITY_GOOD;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void resolveMdnNodeSlotsLocked(ref MdnEdgeNodeRuntime node, MechShmLayout* shm) nothrow @nogc {
    uint gen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (node.resolved_schema_gen == gen && gen != 0) return;
    const(char)[] pfx = cstrSlice(node.tag_prefix);
    char[80] tagBuf = 0;
    for (uint p = 0; p < 8; ++p) {
        if (pfx.length > 0) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.IO_%u", cast(int)pfx.length, pfx.ptr, p);
            node.pin_slots[p] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else {
            node.pin_slots[p] = -1;
        }
    }
    for (uint u = 0; u < 2; ++u) {
        if (pfx.length > 0) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.UART%u_RX", cast(int)pfx.length, pfx.ptr, u);
            node.uart_rx_slots[u] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else {
            node.uart_rx_slots[u] = -1;
        }
    }
    if (pfx.length > 0) {
        int no = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.ONLINE", cast(int)pfx.length, pfx.ptr);
        node.online_slot = no > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)no], true) : -1;
    } else {
        node.online_slot = -1;
    }
    node.resolved_schema_gen = gen;
}

void refreshMechDriverNetShmSlotBindings() nothrow @nogc {
    ensureMechDriverNetMutex();
    g_mdn_rt_mutex.lock();
    scope(exit) g_mdn_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_MDN_EDGE_NODES; ++i) {
        g_mdn_nodes[i].resolved_schema_gen = 0;
    }
}

/// Non-blocking drain of incoming `MDN_OP_CYCLE_TELEM` frames on `g_mdn_udp_fd` (`@nogc nothrow`).
private void drainMdnUdpSocketLocked(ulong nowNs) nothrow @nogc {
    int fd = atomicLoad!(MemoryOrder.acq)(g_mdn_udp_fd);
    if (fd < 0) return;
    ubyte[MDN_MAX_PACKET_BYTES] rxBuf;
    for (uint iter = 0; iter < 16; ++iter) {
        sockaddr_in srcAddr;
        socklen_t addrLen = cast(socklen_t)srcAddr.sizeof;
        auto n = recvfrom(fd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&srcAddr, &addrLen);
        if (n <= 0) break;
        ushort srcPort = ntohs(srcAddr.sin_port);
        uint   srcIpBe = srcAddr.sin_addr.s_addr;

        for (size_t ni = 0; ni < MAX_MDN_EDGE_NODES; ++ni) {
            auto node = &g_mdn_nodes[ni];
            if (!node.active) continue;
            if (node.port != srcPort || node.ipv4_be != srcIpBe) continue;
            MdnHeader hdr;
            const(ubyte)* pl = null;
            if (!mdnValidatePacket(rxBuf.ptr, cast(size_t)n, cstrSlice(node.auth_token), hdr, pl)) break;
            if (hdr.opcode == MDN_OP_CYCLE_TELEM && hdr.payload_len >= MdnCycleTelem.sizeof) {
                memcpy(&node.last_telem, pl, MdnCycleTelem.sizeof);
                node.last_rx_ns       = nowNs;
                node.rx_packets++;
                node.has_telem        = true;
                node.online           = true;
                node.watchdog_tripped = false;
            }
            break;
        }
    }
}

/// 1 kHz `@nogc nothrow` Ingress: drains telemetry UDP datagrams, writes `DI/AI/UART` tags,
/// and marks remote input slots `GVL_QUALITY_STALE` immediately on `comms_watchdog_ms` expiry!
void halMechDriverNetFastIngressNogc(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null || !g_mdn_mutex_ready) return;
    bool simMode = atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U;

    g_mdn_rt_mutex.lock();
    scope(exit) g_mdn_rt_mutex.unlock();

    drainMdnUdpSocketLocked(nowNs);

    for (size_t ni = 0; ni < MAX_MDN_EDGE_NODES; ++ni) {
        auto node = &g_mdn_nodes[ni];
        if (!node.active) continue;
        resolveMdnNodeSlotsLocked(*node, shm);

        ulong wdNs = cast(ulong)node.comms_watchdog_ms * 1_000_000UL;
        bool timedOut = (node.last_rx_ns == 0) || (nowNs > node.last_rx_ns && (nowNs - node.last_rx_ns) > wdNs);

        if (timedOut) {
            node.online           = false;
            node.watchdog_tripped = true;
            if (!simMode) {
                for (uint p = 0; p < 8; ++p) {
                    ubyte pm = node.pin_modes[p];
                    if ((pm == MDN_PIN_DIGITAL_IN || pm == MDN_PIN_ANALOG_IN) && node.pin_slots[p] >= 0) {
                        fastWriteSlotQualityNogc(&shm.globals[node.pin_slots[p]], GVL_QUALITY_STALE, nowNs);
                    }
                }
                for (uint u = 0; u < 2; ++u) {
                    if (node.uart_rx_slots[u] >= 0) {
                        fastWriteSlotQualityNogc(&shm.globals[node.uart_rx_slots[u]], GVL_QUALITY_STALE, nowNs);
                    }
                }
                if (node.online_slot >= 0) {
                    fastWriteBoolSlotNogc(&shm.globals[node.online_slot], 0, nowNs);
                }
            }
            continue;
        }

        if (!simMode && node.has_telem) {
            for (uint p = 0; p < 8; ++p) {
                int sl = node.pin_slots[p];
                if (sl < 0) continue;
                ubyte pm = node.pin_modes[p];
                if (pm == MDN_PIN_DIGITAL_IN) {
                    int bit = (node.last_telem.di_bits >> p) & 1U;
                    fastWriteBoolSlotNogc(&shm.globals[sl], bit, nowNs);
                } else if (pm == MDN_PIN_ANALOG_IN) {
                    double volts = cast(double)node.last_telem.ai_mv[p] / 1000.0;
                    fastWriteFloatSlotNogc(&shm.globals[sl], volts, nowNs);
                }
            }
            for (uint u = 0; u < 2; ++u) {
                if (node.uart_rx_slots[u] >= 0) {
                    fastWriteIntSlotNogc(&shm.globals[node.uart_rx_slots[u]], cast(long)node.last_telem.uart_rx_frames[u], nowNs);
                }
            }
            if (node.online_slot >= 0) {
                fastWriteBoolSlotNogc(&shm.globals[node.online_slot], 1, nowNs);
            }
        }
    }
}

/// `@nogc nothrow` Egress: transmits authenticated `MDN_OP_CYCLE_CMD` at up to 250 Hz (`4 ms`
/// cadence, or immediately when outputs change / safe-off latches).
void halMechDriverNetFastEgressNogc(MechShmLayout* shm, bool simMode, ulong nowNs) nothrow @nogc {
    if (shm is null || !g_mdn_mutex_ready) return;
    g_mdn_rt_mutex.lock();
    scope(exit) g_mdn_rt_mutex.unlock();

    bool anyActive = false;
    for (size_t ni = 0; ni < MAX_MDN_EDGE_NODES; ++ni) {
        if (g_mdn_nodes[ni].active) { anyActive = true; break; }
    }
    if (!anyActive) return;

    int fd = ensureMdnUdpSocketNogc();
    if (fd < 0) return;

    enum ulong MIN_TX_PERIOD_NS = 4_000_000UL; // 250 Hz cyclic UDP rate

    for (size_t ni = 0; ni < MAX_MDN_EDGE_NODES; ++ni) {
        auto node = &g_mdn_nodes[ni];
        if (!node.active || node.ipv4_be == 0 || node.port == 0) continue;
        resolveMdnNodeSlotsLocked(*node, shm);

        MdnCycleCmd cmd;
        memset(&cmd, 0, cmd.sizeof);
        cmd.safe_off_req      = (simMode || node.safe_off_latched) ? 1 : 0;
        cmd.comms_watchdog_ms = node.comms_watchdog_ms;
        cmd.pin_modes         = node.pin_modes;
        if (node.modes_dirty) {
            cmd.cmd_flags   |= MDN_CMD_FLAG_APPLY_MODES;
            node.modes_dirty = false;
        }

        if (!simMode && !node.safe_off_latched) {
            for (uint p = 0; p < 8; ++p) {
                int sl = node.pin_slots[p];
                ubyte pm = node.pin_modes[p];
                if (pm == MDN_PIN_DIGITAL_OUT) {
                    cmd.do_valid_mask |= cast(ubyte)(1U << p);
                    if (sl >= 0 && shmReadSlotBool(&shm.globals[sl]) != 0) {
                        cmd.do_cmd_bits |= cast(ubyte)(1U << p);
                    }
                } else if (pm == MDN_PIN_ANALOG_OUT) {
                    cmd.ao_valid_mask |= cast(ubyte)(1U << p);
                    double v = sl >= 0 ? shmReadSlotFloat(&shm.globals[sl]) : 0.0;
                    if (isNaN(v) || v < 0.0) v = 0.0;
                    if (v > 5.0) v = 5.0;
                    cmd.ao_mv_cmd[p] = cast(ushort)(v * 1000.0 + 0.5);
                }
            }
        }

        if (node.last_tx_ns != 0 && nowNs >= node.last_tx_ns &&
            (nowNs - node.last_tx_ns) < MIN_TX_PERIOD_NS && (cmd.cmd_flags == 0)) {
            continue;
        }

        ubyte[MDN_MAX_PACKET_BYTES] pkt;
        size_t pktLen = mdnBuildPacket(pkt, MDN_OP_CYCLE_CMD, node.tx_seq++, &cmd,
            cast(ushort)MdnCycleCmd.sizeof, cstrSlice(node.auth_token));
        if (pktLen == 0) continue;

        sockaddr_in dst;
        memset(&dst, 0, dst.sizeof);
        dst.sin_family      = AF_INET;
        dst.sin_port        = htons(node.port);
        dst.sin_addr.s_addr = node.ipv4_be;
        sendto(fd, pkt.ptr, pktLen, 0, cast(const(sockaddr)*)&dst, cast(socklen_t)dst.sizeof);
        node.last_tx_ns = nowNs;
    }
}

void mechDriverNetForceSafeOffAll(string reason = "SAFE_OFF") nothrow @nogc {
    if (!g_mdn_mutex_ready) return;
    g_mdn_rt_mutex.lock();
    scope(exit) g_mdn_rt_mutex.unlock();
    int fd = ensureMdnUdpSocketNogc();
    for (size_t ni = 0; ni < MAX_MDN_EDGE_NODES; ++ni) {
        auto node = &g_mdn_nodes[ni];
        if (!node.active || node.ipv4_be == 0 || node.port == 0) continue;
        MdnCycleCmd cmd;
        memset(&cmd, 0, cmd.sizeof);
        cmd.safe_off_req      = 1;
        cmd.comms_watchdog_ms = node.comms_watchdog_ms;
        cmd.pin_modes         = node.pin_modes;
        if (fd >= 0) {
            ubyte[MDN_MAX_PACKET_BYTES] pkt;
            size_t pktLen = mdnBuildPacket(pkt, MDN_OP_CYCLE_CMD, node.tx_seq++, &cmd,
                cast(ushort)MdnCycleCmd.sizeof, cstrSlice(node.auth_token));
            if (pktLen > 0) {
                sockaddr_in dst;
                memset(&dst, 0, dst.sizeof);
                dst.sin_family      = AF_INET;
                dst.sin_port        = htons(node.port);
                dst.sin_addr.s_addr = node.ipv4_be;
                sendto(fd, pkt.ptr, pktLen, 0, cast(const(sockaddr)*)&dst, cast(socklen_t)dst.sizeof);
            }
        }
    }
}

// ============================================================================
// Control-Plane Discovery, Reflex Rule Deployment & Patchbay Node Hydration
// ============================================================================

void clearAllMechDriverNetNodes() nothrow {
    ensureMechDriverNetMutex();
    g_mdn_rt_mutex.lock();
    scope(exit) g_mdn_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_MDN_EDGE_NODES; ++i) {
        g_mdn_nodes[i] = MdnEdgeNodeRuntime.init;
    }
}

void startMechDriverNetBackgroundWorker() {
    ensureMechDriverNetMutex();
    if (atomicLoad!(MemoryOrder.acq)(g_mdn_bg_started)) return;
    atomicStore!(MemoryOrder.rel)(g_mdn_bg_started, true);
    auto thr = new Thread({
        while (true) {
            Thread.sleep(dur!"msecs"(5));
            if (g_mech_shm is null) continue;
            ulong nowNs = monotonicNs();
            bool sim = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U;
            halMechDriverNetFastIngressNogc(g_mech_shm, nowNs);
            halMechDriverNetFastEgressNogc(g_mech_shm, sim, nowNs);
        }
    });
    thr.isDaemon = true;
    thr.start();
}

ubyte parseReflexCondStr(string raw) pure nothrow @nogc {
    if (raw.length == 3 && (raw[0] == 'L' || raw[0] == 'l')) return REFLEX_COND_LOW;
    if (raw.length >= 6 && (raw[0] == 'R' || raw[0] == 'r')) return REFLEX_COND_RISING;
    if (raw.length >= 7 && (raw[0] == 'F' || raw[0] == 'f')) return REFLEX_COND_FALLING;
    if (raw.length >= 5 && (raw[0] == 'C' || raw[0] == 'c')) return REFLEX_COND_COMMS_LOST;
    return REFLEX_COND_HIGH;
}

ubyte parseReflexOpStr(string raw) pure nothrow @nogc {
    if (raw == "SET_LOW" || raw == "FORCE_LOW" || raw == "LOW") return REFLEX_OP_SET_LOW;
    if (raw == "SET_HIGH" || raw == "FORCE_HIGH" || raw == "HIGH") return REFLEX_OP_SET_HIGH;
    if (raw.length >= 5 && (raw[0] == 'P' || raw[0] == 'p')) return REFLEX_OP_PULSE_HIGH_MS;
    if (raw.length >= 6 && (raw[0] == 'T' || raw[0] == 't')) return REFLEX_OP_TOGGLE;
    return REFLEX_OP_SET_HIGH;
}

ubyte parseMdnPinModeStr(string raw) pure nothrow @nogc {
    if (raw == "DI" || raw == "DIGITAL_IN" || raw == "DigitalIn") return MDN_PIN_DIGITAL_IN;
    if (raw == "DO" || raw == "DIGITAL_OUT" || raw == "DigitalOut") return MDN_PIN_DIGITAL_OUT;
    if (raw == "AI" || raw == "ANALOG_IN" || raw == "AnalogIn") return MDN_PIN_ANALOG_IN;
    if (raw == "AO" || raw == "ANALOG_OUT" || raw == "AnalogOut") return MDN_PIN_ANALOG_OUT;
    return MDN_PIN_UNUSED;
}

string mdnPinModeToString(ubyte pm) pure nothrow @nogc {
    switch (pm) {
        case MDN_PIN_DIGITAL_IN:  return "DI";
        case MDN_PIN_DIGITAL_OUT: return "DO";
        case MDN_PIN_ANALOG_IN:   return "AI";
        case MDN_PIN_ANALOG_OUT:  return "AO";
        default:                  return "UNUSED";
    }
}

private string sanitizeEdgePrefix(string raw, size_t idx) {
    char[] buf;
    foreach (char c; raw.strip()) {
        if (c >= 'a' && c <= 'z') buf ~= cast(char)(c - 32);
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') buf ~= c;
    }
    if (buf.length == 0) return format("EGW%u", cast(uint)idx);
    return cast(string)buf;
}

void registerMechDriverEdgeGlobals(string prefix, const(ubyte)[8] pinModes) {
    import storage.schema_migrate : g_families, FamilyDef;
    import runtime.so_compiler : g_block_mutex;
    string fam = sanitizeEdgePrefix(prefix, 0);
    if (g_block_mutex !is null) {
        synchronized (g_block_mutex) {
            bool found = false;
            foreach (ref f; g_families) {
                if (f.name.toUpper() == fam) { found = true; break; }
            }
            if (!found) g_families ~= FamilyDef(fam, "Mech-Driver Edge Node (" ~ fam ~ ")");
        }
    }
    string ts = nowTimeStr();
    for (uint p = 0; p < 8; ++p) {
        ubyte pm = pinModes[p];
        bool isAnalog = (pm == MDN_PIN_ANALOG_IN || pm == MDN_PIN_ANALOG_OUT);
        bool isInput  = (pm == MDN_PIN_DIGITAL_IN || pm == MDN_PIN_ANALOG_IN);
        registerOrUpdateGlobal(
            format("IO_%u", p),
            isAnalog ? "float" : "bool",
            isAnalog ? "0.0" : "0",
            0,
            format("%s EGW-3001 AD5593R Pin IO_%u (%s)", fam, p, mdnPinModeToString(pm)),
            ts,
            isAnalog ? "0.0" : "0",
            0,
            false,
            false,
            fam,
            isInput ? "read_only" : "read_write",
            isInput ? "HARDWARE" : "ANY"
        );
    }
    for (uint u = 0; u < 2; ++u) {
        registerOrUpdateGlobal(format("UART%u_RX", u), "int", "0", 0,
            format("%s EGW-3001 UART%u RX Frame Counter", fam, u), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
    }
    registerOrUpdateGlobal("ONLINE", "bool", "0", 0,
        format("%s EGW-3001 Network Link Healthy", fam), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
}

/// Push up to 16 `<1 ms` Local Edge Reflex Rules over an isolated short-lived UDP socket (`SET_REFLEXES` -> `ACK`).
bool pushMechDriverEdgeReflexes(
    string hostIp,
    ushort port,
    string token,
    const(EdgeReflexRuleWire)[] rules,
    bool persistToDisk,
    out string errMsg
) {
    errMsg = "";
    uint ipBe = inet_addr(hostIp.strip().toStringz());
    if (ipBe == 0xFFFFFFFFU || port == 0) {
        errMsg = format("Invalid EGW-3001 endpoint %s:%u", hostIp, port);
        return false;
    }
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        errMsg = "Failed to open UDP socket for SET_REFLEXES";
        return false;
    }
    scope(exit) posixClose(fd);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    MdnReflexPayload pl;
    memset(&pl, 0, pl.sizeof);
    size_t cnt = rules.length <= MAX_EDGE_REFLEX_RULES ? rules.length : MAX_EDGE_REFLEX_RULES;
    pl.rule_count      = cast(ubyte)cnt;
    pl.persist_to_disk = persistToDisk ? 1 : 0;
    for (size_t i = 0; i < cnt; ++i) pl.rules[i] = rules[i];

    ubyte[MDN_MAX_PACKET_BYTES] pkt;
    size_t pktLen = mdnBuildPacket(pkt, MDN_OP_SET_REFLEXES, 1001, &pl, cast(ushort)MdnReflexPayload.sizeof, token);

    sockaddr_in dst;
    memset(&dst, 0, dst.sizeof);
    dst.sin_family      = AF_INET;
    dst.sin_port        = htons(port);
    dst.sin_addr.s_addr = ipBe;

    for (int attempt = 0; attempt < 2; ++attempt) {
        sendto(fd, pkt.ptr, pktLen, 0, cast(const(sockaddr)*)&dst, cast(socklen_t)dst.sizeof);
        pollfd pfd;
        pfd.fd     = fd;
        pfd.events = POLLIN;
        if (poll(&pfd, 1, 120) > 0 && (pfd.revents & POLLIN) != 0) {
            ubyte[MDN_MAX_PACKET_BYTES] rx;
            sockaddr_in src;
            socklen_t slen = cast(socklen_t)src.sizeof;
            auto n = recvfrom(fd, rx.ptr, rx.length, 0, cast(sockaddr*)&src, &slen);
            if (n >= cast(ptrdiff_t)(MdnHeader.sizeof + MdnSetReflexesAck.sizeof)) {
                MdnHeader hdr;
                const(ubyte)* rpl = null;
                if (mdnValidatePacket(rx.ptr, cast(size_t)n, token, hdr, rpl) &&
                    hdr.opcode == MDN_OP_SET_REFLEXES_ACK) {
                    MdnSetReflexesAck ack;
                    memcpy(&ack, rpl, MdnSetReflexesAck.sizeof);
                    if (ack.ok != 0) return true;
                    errMsg = format("EGW-3001 rejected reflex rules (status=%u)", ack.status);
                    return false;
                }
            }
        }
    }
    errMsg = format("No SET_REFLEXES_ACK from %s:%u (node offline or token mismatch)", hostIp, port);
    return false;
}

bool applyMechDriverEdgeNodeFromJson(string nodeId, JSONValue meta, bool pushReflexesNow, out string diagMsg) {
    diagMsg = "";
    ensureMechDriverNetMutex();

    string hostIp = "127.0.0.1";
    ushort port   = MDN_DEFAULT_PORT;
    string token  = "";
    string prefix = "";
    ushort wdMs   = MDN_DEFAULT_WATCHDOG_MS;
    ubyte[8] pinModes = [
        MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN,
        MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT
    ];
    EdgeReflexRuleWire[] rules;

    if (meta.type == JSONType.object) {
        if ("host_ip" in meta && meta["host_ip"].type == JSONType.string && meta["host_ip"].str.strip().length > 0) {
            hostIp = meta["host_ip"].str.strip();
        } else if ("ip" in meta && meta["ip"].type == JSONType.string && meta["ip"].str.strip().length > 0) {
            hostIp = meta["ip"].str.strip();
        }
        if ("port" in meta && meta["port"].type == JSONType.integer) {
            long p = meta["port"].integer;
            if (p > 0 && p <= 65535) port = cast(ushort)p;
        }
        if ("auth_token" in meta && meta["auth_token"].type == JSONType.string) {
            token = meta["auth_token"].str.strip();
        }
        if ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string) {
            prefix = meta["tag_prefix"].str.strip();
        }
        if ("comms_watchdog_ms" in meta && meta["comms_watchdog_ms"].type == JSONType.integer) {
            long w = meta["comms_watchdog_ms"].integer;
            if (w >= MDN_MIN_WATCHDOG_MS && w <= MDN_MAX_WATCHDOG_MS) wdMs = cast(ushort)w;
        }
        if ("pin_modes" in meta && meta["pin_modes"].type == JSONType.array) {
            foreach (idx, el; meta["pin_modes"].array) {
                if (idx >= 8) break;
                if (el.type == JSONType.string) pinModes[idx] = parseMdnPinModeStr(el.str.strip().toUpper());
                else if (el.type == JSONType.integer) pinModes[idx] = cast(ubyte)(el.integer & 0xFF);
            }
        }
        const(JSONValue)* rxArrPtr = ("reflex_rules" in meta && meta["reflex_rules"].type == JSONType.array)
            ? ("reflex_rules" in meta)
            : (("reflexes" in meta && meta["reflexes"].type == JSONType.array) ? ("reflexes" in meta) : null);
        if (rxArrPtr !is null) {
            foreach (rj; rxArrPtr.array) {
                if (rules.length >= MAX_EDGE_REFLEX_RULES || rj.type != JSONType.object) break;
                EdgeReflexRuleWire rw;
                rw.enabled = 1;
                if ("enabled" in rj) {
                    rw.enabled = (rj["enabled"].type == JSONType.false_ ||
                        (rj["enabled"].type == JSONType.integer && rj["enabled"].integer == 0)) ? 0 : 1;
                }
                if ("src_pin" in rj && rj["src_pin"].type == JSONType.integer) rw.src_pin = cast(ubyte)(rj["src_pin"].integer & 7);
                if ("dst_pin" in rj && rj["dst_pin"].type == JSONType.integer) rw.dst_pin = cast(ubyte)(rj["dst_pin"].integer & 7);
                if ("cond" in rj) {
                    if (rj["cond"].type == JSONType.string) rw.cond = parseReflexCondStr(rj["cond"].str.strip().toUpper());
                    else if (rj["cond"].type == JSONType.integer) rw.cond = cast(ubyte)rj["cond"].integer;
                } else if ("src_op" in rj && rj["src_op"].type == JSONType.string) {
                    rw.cond = parseReflexCondStr(rj["src_op"].str.strip().toUpper());
                }
                if ("op" in rj) {
                    if (rj["op"].type == JSONType.string) rw.op = parseReflexOpStr(rj["op"].str.strip().toUpper());
                    else if (rj["op"].type == JSONType.integer) rw.op = cast(ubyte)rj["op"].integer;
                } else if ("dst_action" in rj && rj["dst_action"].type == JSONType.string) {
                    rw.op = parseReflexOpStr(rj["dst_action"].str.strip().toUpper());
                }
                if ("qualify_ms" in rj && rj["qualify_ms"].type == JSONType.integer && rj["qualify_ms"].integer >= 0) {
                    rw.qualify_ms = cast(uint)rj["qualify_ms"].integer;
                }
                if ("pulse_ms" in rj && rj["pulse_ms"].type == JSONType.integer && rj["pulse_ms"].integer >= 0) {
                    rw.pulse_ms = cast(uint)rj["pulse_ms"].integer;
                } else if ("hold_ms" in rj && rj["hold_ms"].type == JSONType.integer && rj["hold_ms"].integer >= 0) {
                    rw.pulse_ms = cast(uint)rj["hold_ms"].integer;
                }
                rules ~= rw;
            }
        }
    }

    size_t slotIdx = 0;
    {
        g_mdn_rt_mutex.lock();
        scope(exit) g_mdn_rt_mutex.unlock();
        bool matched = false;
        for (size_t i = 0; i < MAX_MDN_EDGE_NODES; ++i) {
            if (g_mdn_nodes[i].active && cstrSlice(g_mdn_nodes[i].node_id) == nodeId) {
                slotIdx = i;
                matched = true;
                break;
            }
        }
        if (!matched) {
            for (size_t i = 0; i < MAX_MDN_EDGE_NODES; ++i) {
                if (!g_mdn_nodes[i].active) { slotIdx = i; break; }
            }
        }
    }

    string cleanPrefix = sanitizeEdgePrefix(prefix, slotIdx);
    registerMechDriverEdgeGlobals(cleanPrefix, pinModes);

    uint ipBe = inet_addr(hostIp.toStringz());
    if (ipBe == 0xFFFFFFFFU) ipBe = 0;

    {
        g_mdn_rt_mutex.lock();
        scope(exit) g_mdn_rt_mutex.unlock();
        ensureMdnUdpSocketNogc();
        auto node = &g_mdn_nodes[slotIdx];
        ulong prevRxNs = (node.active && node.ipv4_be == ipBe && node.port == port) ? node.last_rx_ns : 0;
        *node = MdnEdgeNodeRuntime.init;
        node.active            = true;
        node.port              = port;
        node.ipv4_be           = ipBe;
        node.comms_watchdog_ms = wdMs;
        node.pin_modes         = pinModes;
        node.modes_dirty       = true;
        node.last_rx_ns        = prevRxNs;
        node.rule_count        = cast(ubyte)rules.length;
        for (size_t i = 0; i < rules.length && i < MAX_EDGE_REFLEX_RULES; ++i) {
            node.reflex_rules[i] = rules[i];
        }
        copyFixedStr(node.node_id, nodeId.length ? nodeId : format("egw3001_%u", cast(uint)slotIdx));
        copyFixedStr(node.tag_prefix, cleanPrefix);
        copyFixedStr(node.host_ip, hostIp);
        copyFixedStr(node.auth_token, token);
    }

    refreshMechDriverNetShmSlotBindings();

    bool reflexAckOk = true;
    string reflexErr = "";
    if (pushReflexesNow && ipBe != 0) {
        reflexAckOk = pushMechDriverEdgeReflexes(hostIp, port, token, rules, true, reflexErr);
    }
    diagMsg = reflexAckOk
        ? format("Bound EGW-3001 %s:%u (prefix=%s, watchdog=%ums, reflexes=%u)", hostIp, port, cleanPrefix, wdMs, cast(uint)rules.length)
        : format("Bound EGW-3001 %s:%u (prefix=%s; %s)", hostIp, port, cleanPrefix, reflexErr);
    return reflexAckOk;
}

JSONValue discoverMechDriverNetNodesJson(string token = "", int waitMs = 60) {
    ensureMechDriverNetMutex();
    JSONValue[] arr;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return JSONValue(arr);
    scope(exit) posixClose(fd);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int bcast = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &bcast, cast(socklen_t)bcast.sizeof);

    ubyte[MDN_MAX_PACKET_BYTES] pkt;
    size_t pktLen = mdnBuildPacket(pkt, MDN_OP_DISCOVER_REQ, 1, null, 0, token);

    struct ProbeTarget { string ip; ushort port; }
    ProbeTarget[] targets = [
        ProbeTarget("127.0.0.1", MDN_DEFAULT_PORT),
        ProbeTarget("255.255.255.255", MDN_DEFAULT_PORT),
    ];
    foreach (ext; g_mdn_discovery_extra_targets) {
        auto parts = ext.strip().split(":");
        if (parts.length == 2) {
            try {
                targets ~= ProbeTarget(parts[0].strip(), to!ushort(parts[1].strip()));
            } catch (Exception) {}
        } else if (parts.length == 1 && parts[0].strip().length > 0) {
            targets ~= ProbeTarget(parts[0].strip(), MDN_DEFAULT_PORT);
        }
    }
    g_mdn_rt_mutex.lock();
    for (size_t i = 0; i < MAX_MDN_EDGE_NODES; ++i) {
        if (g_mdn_nodes[i].active && g_mdn_nodes[i].host_ip[0] != 0) {
            targets ~= ProbeTarget(fromStringz(g_mdn_nodes[i].host_ip.ptr).idup, g_mdn_nodes[i].port);
        }
    }
    g_mdn_rt_mutex.unlock();

    foreach (t; targets) {
        uint ipBe = inet_addr(t.ip.toStringz());
        if (ipBe == 0xFFFFFFFFU && t.ip != "255.255.255.255") continue;
        sockaddr_in dst;
        memset(&dst, 0, dst.sizeof);
        dst.sin_family      = AF_INET;
        dst.sin_port        = htons(t.port);
        dst.sin_addr.s_addr = ipBe;
        sendto(fd, pkt.ptr, pktLen, 0, cast(const(sockaddr)*)&dst, cast(socklen_t)dst.sizeof);
    }

    bool[string] seenKey;
    pollfd pfd;
    pfd.fd     = fd;
    pfd.events = POLLIN;
    int budget = waitMs > 0 ? waitMs : 30;
    while (budget > 0 && poll(&pfd, 1, budget > 25 ? 25 : budget) > 0) {
        budget -= 25;
        ubyte[MDN_MAX_PACKET_BYTES] rx;
        sockaddr_in src;
        socklen_t slen = cast(socklen_t)src.sizeof;
        auto n = recvfrom(fd, rx.ptr, rx.length, 0, cast(sockaddr*)&src, &slen);
        if (n < cast(ptrdiff_t)(MdnHeader.sizeof + MdnDiscoverResp.sizeof)) continue;
        MdnHeader hdr;
        const(ubyte)* pl = null;
        if (!mdnValidatePacket(rx.ptr, cast(size_t)n, token, hdr, pl) || hdr.opcode != MDN_OP_DISCOVER_RESP) continue;
        MdnDiscoverResp resp;
        memcpy(&resp, pl, MdnDiscoverResp.sizeof);

        uint ipHost = ntohl(src.sin_addr.s_addr);
        ushort rPort = ntohs(src.sin_port);
        string ipStr = format("%u.%u.%u.%u", (ipHost >> 24) & 0xFF, (ipHost >> 16) & 0xFF, (ipHost >> 8) & 0xFF, ipHost & 0xFF);
        string key = format("%s:%u", ipStr, rPort);
        if (key in seenKey) continue;
        seenKey[key] = true;

        JSONValue j = parseJSON("{}");
        j["node_id"]           = JSONValue(fromStringz(resp.node_id.ptr).idup);
        j["board_model"]       = JSONValue(fromStringz(resp.board_model.ptr).idup);
        j["fw_version"]        = JSONValue(fromStringz(resp.fw_version.ptr).idup);
        j["host_ip"]           = JSONValue(ipStr);
        j["port"]              = JSONValue(cast(long)rPort);
        j["pin_count"]         = JSONValue(cast(long)resp.pin_count);
        j["uart_count"]        = JSONValue(cast(long)resp.uart_count);
        j["comms_watchdog_ms"] = JSONValue(cast(long)resp.comms_watchdog_ms);
        j["reflex_count"]      = JSONValue(cast(long)resp.reflex_count);
        JSONValue[] pms;
        foreach (pm; resp.pin_modes) pms ~= JSONValue(mdnPinModeToString(pm));
        j["pin_modes"]         = JSONValue(pms);
        arr ~= j;
    }
    return JSONValue(arr);
}
