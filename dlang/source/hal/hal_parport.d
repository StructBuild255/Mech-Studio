module hal.hal_parport;

/*
 * Wave 2.4 — IEEE 1284 Parallel Port (`ppdev` + 1 kHz MPG Quadrature Decoder)
 *
 * Non-root character-device HAL driver using `/dev/parport0..7` (`<linux/ppdev.h>`).
 * Zero `inb`/`outb`/`ioperm` root port-I/O instructions: runs cleanly as `User=mech-studio`
 * with `GROUP="mech", MODE="0660"` udev rules (`/etc/udev/rules.d/99-mech-hardware.rules`).
 *
 * Supported Pin Modes:
 *   - SPP_OUT     : 8 Data DO (`DO_0..DO_7`, Pins 2..9), 5 Status DI (`DI_0..DI_4`, Pins 15,13,12,10,11),
 *                   4 Control DO (`DO_8..DO_11`, Pins 1,14,16,17)
 *   - PS2_BYTE_IN : `PPSETMODE(IEEE1284_MODE_BYTE)` + `PPDATADIR(1)` -> 8 Data DI (`DI_0..DI_7`, Pins 2..9)
 *                   + 5 Status DI (`DI_8..DI_12`, Pins 15,13,12,10,11) = 13 Digital Inputs total,
 *                   + 4 Control DO (`DO_0..DO_3`, Pins 1,14,16,17)
 *   - EPP_BIDIR   : `PPSETMODE(IEEE1284_MODE_EPP)` -> 8 Data DO (`DO_0..DO_7`) + 8 DI (`DI_0..DI_7`)
 *
 * Silicon Inversion Normalization (5V HIGH at DB25 terminal == logical 1):
 *   - Status Register Bit 7 (`0x80`, DB25 Pin 11 Busy) is inverted in PC parallel port silicon.
 *   - Control Register Bits 0, 1, 3 (`0x0B`, DB25 Pins 1 Strobe, 14 AutoFd, 17 SelectIn) are
 *     inverted in PC parallel port silicon (Pin 16 Init, Bit 2, is non-inverted).
 */

import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.fcntl : open, O_RDWR, O_NONBLOCK;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.unistd : posixClose = close;

import std.conv : to;
import std.file : exists, dirEntries, SpanMode;
import std.format : format;
import std.json;
import std.math : isNaN, isFinite;
import std.path : baseName, buildPath;
import std.string : strip, split, toUpper, toLower, startsWith, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import runtime.rt_sync : RtPiMutex;

// Linux <linux/ppdev.h> & <linux/parport.h> UAPI constants (verified on x86_64)
enum ulong PPSETMODE  = 0x40047080UL;
enum ulong PPRSTATUS  = 0x80017081UL;
enum ulong PPRCONTROL = 0x80017083UL;
enum ulong PPWCONTROL = 0x40017084UL;
enum ulong PPRDATA    = 0x80017085UL;
enum ulong PPWDATA    = 0x40017086UL;
enum ulong PPCLAIM    = 0x0000708BUL;
enum ulong PPRELEASE  = 0x0000708CUL;
enum ulong PPDATADIR  = 0x40047090UL;

enum int IEEE1284_MODE_BYTE   = (1 << 0); // 0x0001
enum int IEEE1284_MODE_EPP    = (1 << 6); // 0x0040
enum int IEEE1284_MODE_COMPAT = (1 << 8); // 0x0100

enum int PARPORT_O_CLOEXEC = 0x80000;

enum size_t MAX_PARPORT_CARDS = 4;
enum size_t MAX_PARPORT_DI    = 13;
enum size_t MAX_PARPORT_DO    = 12;
enum size_t MAX_PARPORT_ENCS  = 2;

enum ParportPortMode : ubyte {
    SppOut    = 0,
    Ps2ByteIn = 1,
    EppBidir  = 2,
}

struct ParportQuadChannel {
    bool   enabled        = false;
    ubyte  pin_a          = 0;       // DI_0..DI_12 index
    ubyte  pin_b          = 1;       // DI_0..DI_12 index
    ubyte  detent_div     = 1;       // 1 = every quadrature edge, 4 = 4 edges per click
    double scale_per_count = 0.03125; // e.g. 1/32" per count
    bool   seeded         = false;
    ubyte  prev_ab        = 0;
    long   raw_edges      = 0;
    long   counts         = 0;
    double position       = 0.0;
}

struct ParportCardRuntime {
    bool              active = false;
    bool              use_mock = false;
    int               port_index = 0; // 0..3 -> /dev/parport0..3
    int               fd = -1;
    bool              claimed = false;
    ParportPortMode   mode = ParportPortMode.SppOut;
    char[32]          node_id = 0;
    char[32]          tag_prefix = 0; // e.g. "LPT0"
    char[64]          dev_path = 0;   // e.g. "/dev/parport0"
    uint              invert_di_mask = 0;
    uint              invert_do_mask = 0;

    ubyte             di_count = 5;
    ubyte             do_count = 12;
    ubyte[MAX_PARPORT_DI] di_vals = 0;
    ubyte[MAX_PARPORT_DO] do_vals = 0;
    ubyte             last_raw_data_out = 0xFF;
    ubyte             last_raw_ctrl_out = 0xFF;
    bool              hw_outputs_seeded = false;

    ParportQuadChannel[MAX_PARPORT_ENCS] enc;

    uint              resolved_schema_gen = 0;
    int[MAX_PARPORT_DI]   di_slots = -1;
    int[MAX_PARPORT_DO]   do_slots = -1;
    int[MAX_PARPORT_ENCS] enc_pos_slots = -1;
    int[MAX_PARPORT_ENCS] enc_cnt_slots = -1;
}

/// Injectable mock `ppdev` state for deterministic non-root `--selftest` (`Suite 29c`).
struct MockParportHwState {
    bool   enabled = false;
    bool   claimed = false;
    int    ieee_mode = IEEE1284_MODE_COMPAT;
    int    data_dir  = 0;
    ubyte  raw_data_in    = 0;
    ubyte  raw_status_in  = 0x80; // raw 0x80 => Pin 11 Busy silicon-inverted => logical 0
    ubyte  raw_control_in = 0x0B; // raw 0x0B => Pins 1,14,17 silicon-inverted => logical 0
    ubyte  last_data_out    = 0;
    ubyte  last_control_out = 0x0B;
    ulong  read_ioctl_count  = 0;
    ulong  write_ioctl_count = 0;
}

private __gshared RtPiMutex g_parport_rt_mutex;
private __gshared bool      g_parport_mutex_ready = false;
private __gshared ParportCardRuntime[MAX_PARPORT_CARDS] g_parport_cards;
private __gshared MockParportHwState[MAX_PARPORT_CARDS] g_mock_parports;

// Gray-code quadrature state lookup: index = (prevAB << 2) | curAB
private static immutable byte[16] QUAD_DELTA_LUT = [
     0, +1, -1,  0,
    -1,  0,  0, +1,
    +1,  0,  0, -1,
     0, -1, +1,  0
];

void ensureParportMutex() nothrow @nogc {
    if (!g_parport_mutex_ready) {
        g_parport_rt_mutex.initialize(false);
        g_parport_mutex_ready = true;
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

ParportPortMode parseParportModeStr(string raw) pure nothrow @nogc {
    if (raw.length >= 3) {
        // Case-insensitive prefix check without GC
        if ((raw[0] == 'P' || raw[0] == 'p') && (raw[1] == 'S' || raw[1] == 's') && raw[2] == '2') {
            return ParportPortMode.Ps2ByteIn;
        }
        if ((raw[0] == 'E' || raw[0] == 'e') && (raw[1] == 'P' || raw[1] == 'p') && (raw[2] == 'P' || raw[2] == 'p')) {
            return ParportPortMode.EppBidir;
        }
    }
    return ParportPortMode.SppOut;
}

string parportModeToString(ParportPortMode m) pure nothrow @nogc {
    final switch (m) {
        case ParportPortMode.SppOut:    return "SPP_OUT";
        case ParportPortMode.Ps2ByteIn: return "PS2_BYTE_IN";
        case ParportPortMode.EppBidir:  return "EPP_BIDIR";
    }
}

/// Normalize raw `PPRSTATUS` byte so 5V HIGH at DB25 terminal == logical 1:
/// Bit 7 (`0x80`, DB25 Pin 11 Busy) is hardware-inverted in PC parallel port silicon.
/// Returned 5-bit value maps: bit0=Pin15(Err), bit1=Pin13(Sel), bit2=Pin12(PErr), bit3=Pin10(Ack), bit4=Pin11(Busy).
ubyte normalizeParportStatus5(ubyte rawStatus) pure nothrow @nogc {
    ubyte norm = cast(ubyte)(rawStatus ^ 0x80U);
    return cast(ubyte)((norm >> 3) & 0x1FU);
}

/// Encode 4 logical Control outputs (`0..3` = DB25 Pins 1, 14, 16, 17) into raw `PPWCONTROL` byte:
/// Bits 0, 1, 3 (`0x0B`: Pin 1 Strobe, Pin 14 AutoFd, Pin 17 SelectIn) are hardware-inverted in PC silicon.
ubyte encodeParportControlRaw(ubyte logicalCtrl4, bool triStateDataBus) pure nothrow @nogc {
    ubyte raw = cast(ubyte)((logicalCtrl4 & 0x0FU) ^ 0x0BU);
    if (triStateDataBus) raw |= 0x20U; // Bit 5 = PS/2 bidirectional tri-state enable
    return raw;
}

/// Normalize raw `PPRCONTROL` byte into 4 logical bits (`0..3` = Pins 1, 14, 16, 17).
ubyte normalizeParportControl4(ubyte rawCtrl) pure nothrow @nogc {
    return cast(ubyte)((rawCtrl ^ 0x0BU) & 0x0FU);
}

// ============================================================================
// Mock `ppdev` Control API for `--selftest` (`Suite 29c`)
// ============================================================================

void configureMockParport(int portIdx, bool enable) nothrow @nogc {
    if (portIdx < 0 || portIdx >= cast(int)MAX_PARPORT_CARDS) return;
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    g_mock_parports[portIdx] = MockParportHwState.init;
    g_mock_parports[portIdx].enabled = enable;
}

void setMockParportInputs(int portIdx, ubyte rawDataIn, ubyte rawStatusIn, ubyte rawCtrlIn = 0x0B) nothrow @nogc {
    if (portIdx < 0 || portIdx >= cast(int)MAX_PARPORT_CARDS) return;
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    g_mock_parports[portIdx].raw_data_in    = rawDataIn;
    g_mock_parports[portIdx].raw_status_in  = rawStatusIn;
    g_mock_parports[portIdx].raw_control_in = rawCtrlIn;
}

MockParportHwState getMockParportState(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= cast(int)MAX_PARPORT_CARDS) return MockParportHwState.init;
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    return g_mock_parports[portIdx];
}

void resetMockParportCounters(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= cast(int)MAX_PARPORT_CARDS) return;
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    g_mock_parports[portIdx].read_ioctl_count  = 0;
    g_mock_parports[portIdx].write_ioctl_count = 0;
}

// ============================================================================
// Low-Level `ppdev` / Mock Register Operations (`@nogc nothrow`)
// ============================================================================

private void closeParportCardLocked(ref ParportCardRuntime card) nothrow @nogc {
    if (card.use_mock && card.port_index >= 0 && card.port_index < cast(int)MAX_PARPORT_CARDS) {
        g_mock_parports[card.port_index].claimed = false;
        card.claimed = false;
        card.fd = -1;
        return;
    }
    if (card.fd >= 0) {
        if (card.claimed) {
            ioctl(card.fd, PPRELEASE);
            card.claimed = false;
        }
        posixClose(card.fd);
        card.fd = -1;
    }
}

private bool openAndConfigureParportLocked(ref ParportCardRuntime card) nothrow @nogc {
    closeParportCardLocked(card);

    int ieeeMode = IEEE1284_MODE_COMPAT;
    int dataDir  = 0;
    if (card.mode == ParportPortMode.Ps2ByteIn) {
        ieeeMode = IEEE1284_MODE_BYTE;
        dataDir  = 1;
        card.di_count = 13;
        card.do_count = 4;
    } else if (card.mode == ParportPortMode.EppBidir) {
        ieeeMode = IEEE1284_MODE_EPP;
        dataDir  = 0;
        card.di_count = 8;
        card.do_count = 8;
    } else {
        ieeeMode = IEEE1284_MODE_COMPAT;
        dataDir  = 0;
        card.di_count = 5;
        card.do_count = 12;
    }

    if (card.port_index >= 0 && card.port_index < cast(int)MAX_PARPORT_CARDS &&
        g_mock_parports[card.port_index].enabled) {
        card.use_mock = true;
        auto mp = &g_mock_parports[card.port_index];
        mp.claimed   = true;
        mp.ieee_mode = ieeeMode;
        mp.data_dir  = dataDir;
        card.claimed = true;
        card.hw_outputs_seeded = false;
        return true;
    }

    card.use_mock = false;
    if (card.dev_path[0] == 0) return false;
    int fd = open(card.dev_path.ptr, O_RDWR | O_NONBLOCK | PARPORT_O_CLOEXEC);
    if (fd < 0) return false;
    if (ioctl(fd, PPCLAIM) != 0) {
        posixClose(fd);
        return false;
    }
    ioctl(fd, PPSETMODE, &ieeeMode);
    ioctl(fd, PPDATADIR, &dataDir);
    if (card.mode == ParportPortMode.Ps2ByteIn) {
        ubyte safeCtrl = encodeParportControlRaw(0, true);
        ioctl(fd, PPWCONTROL, &safeCtrl);
    }
    card.fd = fd;
    card.claimed = true;
    card.hw_outputs_seeded = false;
    return true;
}

private bool ppReadRegistersLocked(ref ParportCardRuntime card, out ubyte rawData, out ubyte rawStatus, out ubyte rawCtrl) nothrow @nogc {
    rawData = 0;
    rawStatus = 0x80;
    rawCtrl = 0x0B;
    if (card.use_mock) {
        if (card.port_index < 0 || card.port_index >= cast(int)MAX_PARPORT_CARDS) return false;
        auto mp = &g_mock_parports[card.port_index];
        if (!mp.enabled || !mp.claimed) return false;
        rawData   = mp.raw_data_in;
        rawStatus = mp.raw_status_in;
        rawCtrl   = mp.raw_control_in;
        mp.read_ioctl_count++;
        return true;
    }
    if (card.fd < 0 || !card.claimed) return false;
    if (ioctl(card.fd, PPRSTATUS, &rawStatus) != 0) return false;
    if (card.mode == ParportPortMode.Ps2ByteIn) {
        if (ioctl(card.fd, PPRDATA, &rawData) != 0) return false;
    } else if (card.mode == ParportPortMode.EppBidir) {
        ioctl(card.fd, PPRCONTROL, &rawCtrl);
    }
    return true;
}

private void ppWriteOutputsLocked(ref ParportCardRuntime card, ubyte rawDataOut, ubyte rawCtrlOut, bool writeData, bool writeCtrl) nothrow @nogc {
    if (card.use_mock) {
        if (card.port_index < 0 || card.port_index >= cast(int)MAX_PARPORT_CARDS) return;
        auto mp = &g_mock_parports[card.port_index];
        if (!mp.enabled || !mp.claimed) return;
        if (writeData) {
            mp.last_data_out = rawDataOut;
            mp.write_ioctl_count++;
        }
        if (writeCtrl) {
            mp.last_control_out = rawCtrlOut;
            mp.write_ioctl_count++;
        }
        return;
    }
    if (card.fd < 0 || !card.claimed) return;
    if (writeData) {
        ubyte d = rawDataOut;
        ioctl(card.fd, PPWDATA, &d);
    }
    if (writeCtrl) {
        ubyte c = rawCtrlOut;
        ioctl(card.fd, PPWCONTROL, &c);
    }
}

// ============================================================================
// SHM Slot Resolution & Fast 1 kHz `@nogc nothrow` Ingress / Egress
// ============================================================================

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

private void resolveParportShmSlotsLocked(ref ParportCardRuntime card, MechShmLayout* shm) nothrow @nogc {
    uint gen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (card.resolved_schema_gen == gen && gen != 0) return;
    const(char)[] pfx = cstrSlice(card.tag_prefix);
    char[80] tagBuf = 0;
    for (uint i = 0; i < MAX_PARPORT_DI; ++i) {
        if (pfx.length > 0 && i < card.di_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.DI_%u", cast(int)pfx.length, pfx.ptr, i);
            card.di_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else {
            card.di_slots[i] = -1;
        }
    }
    for (uint i = 0; i < MAX_PARPORT_DO; ++i) {
        if (pfx.length > 0 && i < card.do_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.DO_%u", cast(int)pfx.length, pfx.ptr, i);
            card.do_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else {
            card.do_slots[i] = -1;
        }
    }
    for (uint e = 0; e < MAX_PARPORT_ENCS; ++e) {
        if (pfx.length > 0) {
            int np = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.ENC%u_POS", cast(int)pfx.length, pfx.ptr, e);
            card.enc_pos_slots[e] = np > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)np], true) : -1;
            int nc = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.ENC%u_COUNTS", cast(int)pfx.length, pfx.ptr, e);
            card.enc_cnt_slots[e] = nc > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)nc], true) : -1;
        } else {
            card.enc_pos_slots[e] = -1;
            card.enc_cnt_slots[e] = -1;
        }
    }
    card.resolved_schema_gen = gen;
}

void refreshParportShmSlotBindings() nothrow @nogc {
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_PARPORT_CARDS; ++i) {
        g_parport_cards[i].resolved_schema_gen = 0;
    }
}

/// 1 kHz `@nogc nothrow` Ingress: reads status/data inputs, normalizes silicon inversions,
/// decodes 2-channel MPG quadrature handwheels, and publishes to `/dev/shm/mech_gvl`.
void halParportFastIngressNogc(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null) return;
    if (atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U) return;
    if (!g_parport_mutex_ready) return;

    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();

    for (size_t ci = 0; ci < MAX_PARPORT_CARDS; ++ci) {
        auto card = &g_parport_cards[ci];
        if (!card.active || !card.claimed) continue;
        resolveParportShmSlotsLocked(*card, shm);

        ubyte rawData = 0, rawStatus = 0x80, rawCtrl = 0x0B;
        if (!ppReadRegistersLocked(*card, rawData, rawStatus, rawCtrl)) continue;

        ubyte status5 = normalizeParportStatus5(rawStatus);
        if (card.mode == ParportPortMode.Ps2ByteIn) {
            for (uint b = 0; b < 8; ++b) {
                ubyte v = cast(ubyte)((rawData >> b) & 1U);
                if ((card.invert_di_mask & (1U << b)) != 0) v ^= 1U;
                card.di_vals[b] = v;
            }
            for (uint s = 0; s < 5; ++s) {
                uint idx = 8U + s;
                ubyte v = cast(ubyte)((status5 >> s) & 1U);
                if ((card.invert_di_mask & (1U << idx)) != 0) v ^= 1U;
                card.di_vals[idx] = v;
            }
        } else if (card.mode == ParportPortMode.EppBidir) {
            for (uint s = 0; s < 5; ++s) {
                ubyte v = cast(ubyte)((status5 >> s) & 1U);
                if ((card.invert_di_mask & (1U << s)) != 0) v ^= 1U;
                card.di_vals[s] = v;
            }
            ubyte ctrl4 = normalizeParportControl4(rawCtrl);
            for (uint c = 0; c < 3; ++c) {
                uint idx = 5U + c;
                ubyte v = cast(ubyte)((ctrl4 >> c) & 1U);
                if ((card.invert_di_mask & (1U << idx)) != 0) v ^= 1U;
                card.di_vals[idx] = v;
            }
        } else {
            for (uint s = 0; s < 5; ++s) {
                ubyte v = cast(ubyte)((status5 >> s) & 1U);
                if ((card.invert_di_mask & (1U << s)) != 0) v ^= 1U;
                card.di_vals[s] = v;
            }
        }

        for (uint i = 0; i < card.di_count && i < MAX_PARPORT_DI; ++i) {
            int sl = card.di_slots[i];
            if (sl >= 0 && sl < cast(int)MECH_MAX_GLOBALS) {
                fastWriteBoolSlotNogc(&shm.globals[sl], card.di_vals[i], nowNs);
            }
        }

        // 2-Channel 1 kHz Quadrature MPG Decoder
        for (uint e = 0; e < MAX_PARPORT_ENCS; ++e) {
            auto q = &card.enc[e];
            if (!q.enabled) continue;
            ubyte pa = (q.pin_a < card.di_count) ? card.di_vals[q.pin_a] : 0;
            ubyte pb = (q.pin_b < card.di_count) ? card.di_vals[q.pin_b] : 0;
            ubyte curAB = cast(ubyte)((pa & 1U) | ((pb & 1U) << 1));
            if (!q.seeded) {
                q.prev_ab = curAB;
                q.seeded  = true;
            } else if (curAB != q.prev_ab) {
                byte delta = QUAD_DELTA_LUT[((q.prev_ab & 0x3U) << 2) | (curAB & 0x3U)];
                q.prev_ab = curAB;
                if (delta != 0) {
                    q.raw_edges += delta;
                    long div = q.detent_div > 1 ? cast(long)q.detent_div : 1L;
                    q.counts   = q.raw_edges / div;
                    q.position = cast(double)q.counts * q.scale_per_count;
                }
            }
            if (card.enc_pos_slots[e] >= 0) {
                fastWriteFloatSlotNogc(&shm.globals[card.enc_pos_slots[e]], q.position, nowNs);
            }
            if (card.enc_cnt_slots[e] >= 0) {
                fastWriteIntSlotNogc(&shm.globals[card.enc_cnt_slots[e]], q.counts, nowNs);
            }
        }
    }
}

/// 1 kHz `@nogc nothrow` Egress: writes DO slots to Data/Control registers with PC silicon
/// inversion compensation. Strictly suppressed when `simMode == true`.
void halParportFastEgressNogc(MechShmLayout* shm, bool simMode) nothrow @nogc {
    if (shm is null || simMode) return;
    if (atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U) return;
    if (!g_parport_mutex_ready) return;

    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();

    for (size_t ci = 0; ci < MAX_PARPORT_CARDS; ++ci) {
        auto card = &g_parport_cards[ci];
        if (!card.active || !card.claimed) continue;
        resolveParportShmSlotsLocked(*card, shm);

        for (uint i = 0; i < card.do_count && i < MAX_PARPORT_DO; ++i) {
            int sl = card.do_slots[i];
            ubyte v = 0;
            if (sl >= 0 && sl < cast(int)MECH_MAX_GLOBALS) {
                v = shmReadSlotBool(&shm.globals[sl]) != 0 ? 1 : 0;
            }
            if ((card.invert_do_mask & (1U << i)) != 0) v ^= 1U;
            card.do_vals[i] = v;
        }

        if (card.mode == ParportPortMode.Ps2ByteIn) {
            ubyte ctrl4 = cast(ubyte)(
                (card.do_vals[0] & 1U) |
                ((card.do_vals[1] & 1U) << 1) |
                ((card.do_vals[2] & 1U) << 2) |
                ((card.do_vals[3] & 1U) << 3)
            );
            ubyte rawCtrl = encodeParportControlRaw(ctrl4, true);
            if (!card.hw_outputs_seeded || rawCtrl != card.last_raw_ctrl_out) {
                ppWriteOutputsLocked(*card, 0, rawCtrl, false, true);
                card.last_raw_ctrl_out = rawCtrl;
                card.hw_outputs_seeded = true;
            }
        } else if (card.mode == ParportPortMode.EppBidir) {
            ubyte rawData = 0;
            for (uint b = 0; b < 8; ++b) {
                if (card.do_vals[b] != 0) rawData |= cast(ubyte)(1U << b);
            }
            if (!card.hw_outputs_seeded || rawData != card.last_raw_data_out) {
                ppWriteOutputsLocked(*card, rawData, 0, true, false);
                card.last_raw_data_out = rawData;
                card.hw_outputs_seeded = true;
            }
        } else {
            ubyte rawData = 0;
            for (uint b = 0; b < 8; ++b) {
                if (card.do_vals[b] != 0) rawData |= cast(ubyte)(1U << b);
            }
            ubyte ctrl4 = cast(ubyte)(
                (card.do_vals[8]  & 1U) |
                ((card.do_vals[9]  & 1U) << 1) |
                ((card.do_vals[10] & 1U) << 2) |
                ((card.do_vals[11] & 1U) << 3)
            );
            ubyte rawCtrl = encodeParportControlRaw(ctrl4, false);
            bool chgData = !card.hw_outputs_seeded || rawData != card.last_raw_data_out;
            bool chgCtrl = !card.hw_outputs_seeded || rawCtrl != card.last_raw_ctrl_out;
            if (chgData || chgCtrl) {
                ppWriteOutputsLocked(*card, rawData, rawCtrl, chgData, chgCtrl);
                card.last_raw_data_out = rawData;
                card.last_raw_ctrl_out = rawCtrl;
                card.hw_outputs_seeded = true;
            }
        }
    }
}

void parportForceSafeOffAll(string reason = "SAFE_OFF") nothrow @nogc {
    if (!g_parport_mutex_ready) return;
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    bool sim = (g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U);
    for (size_t ci = 0; ci < MAX_PARPORT_CARDS; ++ci) {
        auto card = &g_parport_cards[ci];
        if (!card.active || !card.claimed) continue;
        memset(card.do_vals.ptr, 0, card.do_vals.sizeof);
        if (!sim) {
            bool tri = (card.mode == ParportPortMode.Ps2ByteIn);
            ubyte safeCtrl = encodeParportControlRaw(0, tri);
            ppWriteOutputsLocked(*card, 0, safeCtrl, !tri, card.mode != ParportPortMode.EppBidir);
            card.last_raw_data_out = 0;
            card.last_raw_ctrl_out = safeCtrl;
            card.hw_outputs_seeded = true;
        }
    }
}

// ============================================================================
// Control-Plane Provisioning, Auto-Discovery & Patchbay JSON Hydration
// ============================================================================

void clearAllParportCards() nothrow {
    ensureParportMutex();
    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_PARPORT_CARDS; ++i) {
        closeParportCardLocked(g_parport_cards[i]);
        g_parport_cards[i] = ParportCardRuntime.init;
    }
}

private string sanitizeParportPrefix(string raw, int portIdx) {
    char[] buf;
    foreach (char c; raw.strip()) {
        if (c >= 'a' && c <= 'z') buf ~= cast(char)(c - 32);
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') buf ~= c;
    }
    if (buf.length == 0) return format("LPT%d", portIdx);
    return cast(string)buf;
}

void registerParportPinGlobals(string prefix, ParportPortMode mode, bool enc0En, bool enc1En) {
    import storage.schema_migrate : g_families, FamilyDef;
    import runtime.so_compiler : g_block_mutex;
    string fam = sanitizeParportPrefix(prefix, 0);
    if (g_block_mutex !is null) {
        synchronized (g_block_mutex) {
            bool found = false;
            foreach (ref f; g_families) {
                if (f.name.toUpper() == fam) { found = true; break; }
            }
            if (!found) g_families ~= FamilyDef(fam, "IEEE 1284 Parallel Port (" ~ fam ~ ")");
        }
    }
    uint diCnt = mode == ParportPortMode.Ps2ByteIn ? 13 : (mode == ParportPortMode.EppBidir ? 8 : 5);
    uint doCnt = mode == ParportPortMode.Ps2ByteIn ? 4  : (mode == ParportPortMode.EppBidir ? 8 : 12);
    string ts = nowTimeStr();
    for (uint i = 0; i < diCnt; ++i) {
        registerOrUpdateGlobal(format("DI_%u", i), "bool", "0", 0,
            format("%s Parallel Port Digital Input %u", fam, i), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
    }
    for (uint i = 0; i < doCnt; ++i) {
        registerOrUpdateGlobal(format("DO_%u", i), "bool", "0", 0,
            format("%s Parallel Port Digital Output %u", fam, i), ts, "0", 0, false, false, fam, "read_write", "ANY");
    }
    if (enc0En) {
        registerOrUpdateGlobal("ENC0_POS", "float", "0.0", 0,
            format("%s MPG Quadrature Encoder 0 Position", fam), ts, "0.0", 0, false, false, fam, "read_only", "HARDWARE");
        registerOrUpdateGlobal("ENC0_COUNTS", "int", "0", 0,
            format("%s MPG Quadrature Encoder 0 Counts", fam), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
    }
    if (enc1En) {
        registerOrUpdateGlobal("ENC1_POS", "float", "0.0", 0,
            format("%s MPG Quadrature Encoder 1 Position", fam), ts, "0.0", 0, false, false, fam, "read_only", "HARDWARE");
        registerOrUpdateGlobal("ENC1_COUNTS", "int", "0", 0,
            format("%s MPG Quadrature Encoder 1 Counts", fam), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
    }
}

bool applyParportCardFromJson(string nodeId, JSONValue meta, out string diagMsg) {
    diagMsg = "";
    ensureParportMutex();
    int portIdx = 0;
    string devPath = "/dev/parport0";
    string modeStr = "SPP_OUT";
    string prefix  = "";
    uint invDi = 0, invDo = 0;
    ParportQuadChannel[2] encs;

    if (meta.type == JSONType.object) {
        if ("port_index" in meta && meta["port_index"].type == JSONType.integer) {
            portIdx = cast(int)meta["port_index"].integer;
        }
        if ("dev_path" in meta && meta["dev_path"].type == JSONType.string && meta["dev_path"].str.strip().length > 0) {
            devPath = meta["dev_path"].str.strip();
            if (devPath.startsWith("/dev/parport") && devPath.length > "/dev/parport".length) {
                try { portIdx = to!int(devPath["/dev/parport".length .. $]); } catch (Exception) {}
            }
        } else {
            devPath = format("/dev/parport%d", portIdx);
        }
        if ("port_mode" in meta && meta["port_mode"].type == JSONType.string) {
            modeStr = meta["port_mode"].str.strip().toUpper();
        }
        if ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string) {
            prefix = meta["tag_prefix"].str.strip();
        }
        if ("invert_di_mask" in meta && (meta["invert_di_mask"].type == JSONType.integer || meta["invert_di_mask"].type == JSONType.uinteger)) {
            invDi = cast(uint)meta["invert_di_mask"].integer;
        }
        if ("invert_do_mask" in meta && (meta["invert_do_mask"].type == JSONType.integer || meta["invert_do_mask"].type == JSONType.uinteger)) {
            invDo = cast(uint)meta["invert_do_mask"].integer;
        }
        for (uint e = 0; e < 2; ++e) {
            string ek = e == 0 ? "enc0" : "enc1";
            encs[e].pin_a = cast(ubyte)(e * 2);
            encs[e].pin_b = cast(ubyte)(e * 2 + 1);
            if (ek in meta && meta[ek].type == JSONType.object) {
                auto ej = meta[ek];
                if ("enabled" in ej) {
                    encs[e].enabled = (ej["enabled"].type == JSONType.true_) ||
                        (ej["enabled"].type == JSONType.integer && ej["enabled"].integer != 0);
                }
                if ("pin_a" in ej && ej["pin_a"].type == JSONType.integer) {
                    int pa = cast(int)ej["pin_a"].integer;
                    if (pa >= 0 && pa < 13) encs[e].pin_a = cast(ubyte)pa;
                } else if ("pin_a_di" in ej && ej["pin_a_di"].type == JSONType.integer) {
                    int pa = cast(int)ej["pin_a_di"].integer;
                    if (pa >= 0 && pa < 13) encs[e].pin_a = cast(ubyte)pa;
                }
                if ("pin_b" in ej && ej["pin_b"].type == JSONType.integer) {
                    int pb = cast(int)ej["pin_b"].integer;
                    if (pb >= 0 && pb < 13) encs[e].pin_b = cast(ubyte)pb;
                } else if ("pin_b_di" in ej && ej["pin_b_di"].type == JSONType.integer) {
                    int pb = cast(int)ej["pin_b_di"].integer;
                    if (pb >= 0 && pb < 13) encs[e].pin_b = cast(ubyte)pb;
                }
                if ("detent_div" in ej && ej["detent_div"].type == JSONType.integer) {
                    int dv = cast(int)ej["detent_div"].integer;
                    encs[e].detent_div = (dv == 4 || dv == 2) ? cast(ubyte)dv : 1;
                }
                if ("scale_per_count" in ej) {
                    double sc = ej["scale_per_count"].type == JSONType.float_ ? ej["scale_per_count"].floating
                              : (ej["scale_per_count"].type == JSONType.integer ? cast(double)ej["scale_per_count"].integer : 0.03125);
                    if (isFinite(sc) && sc != 0.0) encs[e].scale_per_count = sc;
                }
            }
        }
    }

    if (portIdx < 0 || portIdx >= cast(int)MAX_PARPORT_CARDS) portIdx = 0;
    ParportPortMode mode = parseParportModeStr(modeStr);
    string cleanPrefix = sanitizeParportPrefix(prefix, portIdx);

    registerParportPinGlobals(cleanPrefix, mode, encs[0].enabled, encs[1].enabled);

    g_parport_rt_mutex.lock();
    scope(exit) g_parport_rt_mutex.unlock();

    auto card = &g_parport_cards[portIdx];
    closeParportCardLocked(*card);
    *card = ParportCardRuntime.init;
    card.active         = true;
    card.port_index     = portIdx;
    card.mode           = mode;
    card.invert_di_mask = invDi;
    card.invert_do_mask = invDo;
    card.enc[0]         = encs[0];
    card.enc[1]         = encs[1];
    copyFixedStr(card.node_id, nodeId.length > 0 ? nodeId : format("parport_%d", portIdx));
    copyFixedStr(card.tag_prefix, cleanPrefix);
    copyFixedStr(card.dev_path, devPath);

    bool ok = openAndConfigureParportLocked(*card);
    diagMsg = ok
        ? format("Claimed %s (%s, prefix=%s)", devPath, parportModeToString(mode), cleanPrefix)
        : format("Configured %s (%s, prefix=%s; hardware device offline/unclaimed)", devPath, parportModeToString(mode), cleanPrefix);
    return ok;
}

JSONValue scanParportDevicesJson() {
    ensureParportMutex();
    JSONValue[] arr;
    for (int i = 0; i < cast(int)MAX_PARPORT_CARDS; ++i) {
        string devPath = format("/dev/parport%d", i);
        string sysPath = format("/sys/class/ppdev/parport%d", i);
        bool mockEn = false;
        bool claimed = false;
        string modeStr = "SPP_OUT";
        string prefix  = format("LPT%d", i);
        g_parport_rt_mutex.lock();
        mockEn  = g_mock_parports[i].enabled;
        if (g_parport_cards[i].active) {
            claimed = g_parport_cards[i].claimed;
            modeStr = parportModeToString(g_parport_cards[i].mode);
            prefix  = fromStringz(g_parport_cards[i].tag_prefix.ptr).idup;
        }
        g_parport_rt_mutex.unlock();

        bool devExists = mockEn || exists(devPath) || exists(sysPath);
        if (!devExists && !g_parport_cards[i].active) continue;

        string baseIo = "";
        try {
            string ioFile = format("/proc/sys/dev/parport/parport%d/base-addr", i);
            if (exists(ioFile)) {
                import std.file : readText;
                auto parts = readText(ioFile).strip().split();
                if (parts.length > 0) {
                    int addr = to!int(parts[0]);
                    baseIo = format("0x%03X", addr);
                }
            }
        } catch (Exception) {}
        if (baseIo.length == 0) baseIo = (i == 0 ? "0x378" : "PCIe");

        JSONValue j = parseJSON("{}");
        j["port_index"] = JSONValue(i);
        j["dev_path"]   = JSONValue(devPath);
        j["base_io"]    = JSONValue(baseIo);
        j["label"]      = JSONValue(format("IEEE 1284 Parallel Port %d (%s, %s)", i, devPath, baseIo));
        j["claimed"]    = JSONValue(claimed);
        j["mock"]       = JSONValue(mockEn);
        j["port_mode"]  = JSONValue(modeStr);
        j["tag_prefix"] = JSONValue(prefix);
        arr ~= j;
    }
    return JSONValue(arr);
}
