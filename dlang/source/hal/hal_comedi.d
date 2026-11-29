module hal.hal_comedi;

/*
 * Wave 2.4 — Native Linux Comedi PCI/PCIe DAQ & High-Density DIO Driver (`hal_comedi.d`)
 *
 * Pure `@nogc nothrow` direct Linux kernel `<linux/comedi.h>` `ioctl` driver with ZERO external
 * `libcomedi.so` runtime dependency (maintaining minimal self-contained `.deb` dependencies).
 *
 * Features:
 *   - Auto-scans `/dev/comedi0..7`, `/sys/class/comedi/comedi*`, and `/sys/bus/pci/devices`
 *     (recognizing Advantech `0x13fe` e.g. `13fe:1752` PCI-1752 64-ch Isolated DO, NI `0x1093`,
 *     MCC `0x1307`, Amplicon `0x10b5`, Meilhaus `0x15cf`).
 *   - Uses `COMEDI_DEVINFO`, `COMEDI_SUBDINFO`, and `COMEDI_INSN` (`INSN_BITS` 32-bit bank writes
 *     matching `comedi_dio_bitfield2`, plus `INSN_READ`, `INSN_WRITE`, `INSN_CONFIG`).
 *   - Supports `DI`, `DO` (up to 64 channels per card via two 32-bit `INSN_BITS` banks),
 *     `AI`, `AO`, and `COMEDI_SUBD_COUNTER` quadrature/pulse counters.
 *   - Strictly suppresses physical `ioctl` output writes when `SIM_MODE` is active.
 */

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.fcntl : open, O_RDWR, O_NONBLOCK;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.unistd : posixClose = close;

import std.conv : to;
import std.file : exists, dirEntries, SpanMode, readText;
import std.format : format;
import std.json;
import std.math : isNaN, isFinite;
import std.path : baseName, buildPath;
import std.string : strip, split, toUpper, toLower, startsWith, indexOf, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import runtime.rt_sync : RtPiMutex;

// ============================================================================
// Exact Linux Kernel `<linux/comedi.h>` x86_64 UAPI Structs & IOCTLs
// ============================================================================

enum size_t COMEDI_NAMELEN = 20;

enum uint INSN_MASK_WRITE   = 0x8000000U;
enum uint INSN_MASK_READ    = 0x4000000U;
enum uint INSN_MASK_SPECIAL = 0x2000000U;

enum uint INSN_READ   = (0U | INSN_MASK_READ);                    // 0x04000000
enum uint INSN_WRITE  = (1U | INSN_MASK_WRITE);                   // 0x08000001
enum uint INSN_BITS   = (2U | INSN_MASK_READ | INSN_MASK_WRITE);  // 0x0C000002
enum uint INSN_CONFIG = (3U | INSN_MASK_READ | INSN_MASK_WRITE);  // 0x0C000003

enum uint COMEDI_INPUT  = 0;
enum uint COMEDI_OUTPUT = 1;

enum : uint {
    COMEDI_SUBD_UNUSED  = 0,
    COMEDI_SUBD_AI      = 1,
    COMEDI_SUBD_AO      = 2,
    COMEDI_SUBD_DI      = 3,
    COMEDI_SUBD_DO      = 4,
    COMEDI_SUBD_DIO     = 5,
    COMEDI_SUBD_COUNTER = 6,
    COMEDI_SUBD_TIMER   = 7,
    COMEDI_SUBD_PWM     = 12,
}

struct ComediDevInfo {
    uint     version_code;
    uint     n_subdevs;
    char[20] driver_name;
    char[20] board_name;
    int      read_subdevice;
    int      write_subdevice;
    int[30]  unused;
}
static assert(ComediDevInfo.sizeof == 176);

struct ComediSubdInfo {
    uint    type;
    uint    n_chan;
    uint    subd_flags;
    uint    timer_type;
    uint    len_chanlist;
    uint    maxdata;
    uint    flags;
    uint    range_type;
    uint    settling_time_0;
    uint    insn_bits_support;
    uint[8] unused;
}
static assert(ComediSubdInfo.sizeof == 72);

struct ComediInsn {
    uint    insn;
    uint    n;
    uint*   data;
    uint    subdev;
    uint    chanspec;
    uint[3] unused;
}
static assert(ComediInsn.sizeof == 40);

enum ulong COMEDI_DEVINFO  = 0x80B06401UL;
enum ulong COMEDI_SUBDINFO = 0x80486402UL;
enum ulong COMEDI_INSN     = 0x8028640CUL;

enum int COMEDI_O_CLOEXEC = 0x80000;

uint comediCrPack(uint chan, uint rng = 0, uint aref = 0) pure nothrow @nogc {
    return ((aref & 0x3U) << 24) | ((rng & 0xFFU) << 16) | (chan & 0xFFFFU);
}

enum size_t MAX_COMEDI_CARDS   = 4;
enum size_t MAX_COMEDI_SUBDEVS = 16;
enum size_t MAX_COMEDI_DI      = 64;
enum size_t MAX_COMEDI_DO      = 64;
enum size_t MAX_COMEDI_AI      = 16;
enum size_t MAX_COMEDI_AO      = 8;
enum size_t MAX_COMEDI_CNTS    = 4;

struct ComediCardRuntime {
    bool     active = false;
    bool     use_mock = false;
    int      minor_index = 0; // 0..3 -> /dev/comedi0..3
    int      fd = -1;
    bool     online = false;

    char[32] node_id = 0;
    char[32] tag_prefix = 0;
    char[64] dev_path = 0;
    char[24] driver_name = 0;
    char[32] board_name = 0;

    int      di_subdev  = -1;
    int      do_subdev  = -1;
    int      ai_subdev  = -1;
    int      ao_subdev  = -1;
    int      cnt_subdev = -1;

    uint     di_count  = 0;
    uint     do_count  = 0;
    uint     ai_count  = 0;
    uint     ao_count  = 0;
    uint     cnt_count = 0;

    uint     ai_maxdata = 65535;
    uint     ao_maxdata = 4095;
    double   ai_min_v   = -10.0;
    double   ai_max_v   = 10.0;
    double   ao_min_v   = 0.0;
    double   ao_max_v   = 10.0;
    double   cnt_scale  = 1.0;

    ulong    last_do_bits64 = 0;
    bool     do_seeded = false;
    double[MAX_COMEDI_AO] last_ao_v = 0.0;
    bool     ao_seeded = false;

    uint     resolved_schema_gen = 0;
    int[MAX_COMEDI_DI]   di_slots = -1;
    int[MAX_COMEDI_DO]   do_slots = -1;
    int[MAX_COMEDI_AI]   ai_slots = -1;
    int[MAX_COMEDI_AO]   ao_slots = -1;
    int[MAX_COMEDI_CNTS] cnt_slots = -1;
}

/// Injectable mock Comedi device state for deterministic non-root `--selftest` (`Suite 29c`).
struct MockComediDeviceState {
    bool               enabled = false;
    char[20]           driver_name = 0;
    char[20]           board_name = 0;
    uint               n_subdevs = 0;
    ComediSubdInfo[8]  subdevs;
    ulong              mock_di_bits64 = 0;
    ulong              last_do_bits64 = 0;
    uint[MAX_COMEDI_AI]   mock_ai_raw = 32768;
    uint[MAX_COMEDI_AO]   last_ao_raw = 0;
    uint[MAX_COMEDI_CNTS] mock_cnt_raw = 0;
    ulong              read_insn_count  = 0;
    ulong              write_insn_count = 0;
    ulong              bitfield_bank_writes = 0;
}

private __gshared RtPiMutex g_comedi_rt_mutex;
private __gshared bool      g_comedi_mutex_ready = false;
private __gshared ComediCardRuntime[MAX_COMEDI_CARDS]   g_comedi_cards;
private __gshared MockComediDeviceState[MAX_COMEDI_CARDS] g_mock_comedi;

void ensureComediMutex() nothrow @nogc {
    if (!g_comedi_mutex_ready) {
        g_comedi_rt_mutex.initialize(false);
        g_comedi_mutex_ready = true;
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

// ============================================================================
// Mock Comedi Control API (`Suite 29c` — Advantech PCI-1752 64-DO + 2 Counter)
// ============================================================================

void configureMockComediPci1752(int minorIdx, bool enable) nothrow @nogc {
    if (minorIdx < 0 || minorIdx >= cast(int)MAX_COMEDI_CARDS) return;
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    auto mc = &g_mock_comedi[minorIdx];
    *mc = MockComediDeviceState.init;
    mc.enabled = enable;
    if (!enable) return;
    copyFixedStr(mc.driver_name, "adv_pci1750");
    copyFixedStr(mc.board_name, "pci1752");
    mc.n_subdevs = 2;
    mc.subdevs[0].type              = COMEDI_SUBD_DO;
    mc.subdevs[0].n_chan            = 64;
    mc.subdevs[0].maxdata           = 1;
    mc.subdevs[0].insn_bits_support = 1;
    mc.subdevs[1].type              = COMEDI_SUBD_COUNTER;
    mc.subdevs[1].n_chan            = 2;
    mc.subdevs[1].maxdata           = 0xFFFFFFFFU;
}

void setMockComediInputs(int minorIdx, ulong diBits64, uint cnt0 = 0, uint cnt1 = 0) nothrow @nogc {
    if (minorIdx < 0 || minorIdx >= cast(int)MAX_COMEDI_CARDS) return;
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    g_mock_comedi[minorIdx].mock_di_bits64  = diBits64;
    g_mock_comedi[minorIdx].mock_cnt_raw[0] = cnt0;
    g_mock_comedi[minorIdx].mock_cnt_raw[1] = cnt1;
}

MockComediDeviceState getMockComediState(int minorIdx) nothrow @nogc {
    if (minorIdx < 0 || minorIdx >= cast(int)MAX_COMEDI_CARDS) return MockComediDeviceState.init;
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    return g_mock_comedi[minorIdx];
}

void resetMockComediCounters(int minorIdx) nothrow @nogc {
    if (minorIdx < 0 || minorIdx >= cast(int)MAX_COMEDI_CARDS) return;
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    g_mock_comedi[minorIdx].read_insn_count      = 0;
    g_mock_comedi[minorIdx].write_insn_count     = 0;
    g_mock_comedi[minorIdx].bitfield_bank_writes = 0;
}

// ============================================================================
// Low-Level Kernel `COMEDI_DEVINFO` / `COMEDI_SUBDINFO` / `COMEDI_INSN` (`@nogc`)
// ============================================================================

private void closeComediCardLocked(ref ComediCardRuntime card) nothrow @nogc {
    if (card.fd >= 0) {
        posixClose(card.fd);
        card.fd = -1;
    }
    card.online = false;
}

private void assignSubdevicesLocked(ref ComediCardRuntime card, const(ComediSubdInfo)* subds, uint nSubd) nothrow @nogc {
    card.di_subdev  = -1; card.di_count  = 0;
    card.do_subdev  = -1; card.do_count  = 0;
    card.ai_subdev  = -1; card.ai_count  = 0;
    card.ao_subdev  = -1; card.ao_count  = 0;
    card.cnt_subdev = -1; card.cnt_count = 0;

    for (uint s = 0; s < nSubd; ++s) {
        uint tp = subds[s].type;
        uint nc = subds[s].n_chan;
        if (tp == COMEDI_SUBD_DI && card.di_subdev < 0) {
            card.di_subdev = cast(int)s;
            card.di_count  = nc > MAX_COMEDI_DI ? MAX_COMEDI_DI : nc;
        } else if (tp == COMEDI_SUBD_DO && card.do_subdev < 0) {
            card.do_subdev = cast(int)s;
            card.do_count  = nc > MAX_COMEDI_DO ? MAX_COMEDI_DO : nc;
        } else if (tp == COMEDI_SUBD_DIO) {
            // Split bidirectional DIO subdevice cleanly if dedicated DI/DO subdevices absent
            if (card.di_subdev < 0 && card.do_subdev < 0) {
                uint half = nc >= 2 ? (nc / 2) : nc;
                card.di_subdev = cast(int)s;
                card.di_count  = half > MAX_COMEDI_DI ? MAX_COMEDI_DI : half;
            }
        } else if (tp == COMEDI_SUBD_AI && card.ai_subdev < 0) {
            card.ai_subdev  = cast(int)s;
            card.ai_count   = nc > MAX_COMEDI_AI ? MAX_COMEDI_AI : nc;
            card.ai_maxdata = subds[s].maxdata > 0 ? subds[s].maxdata : 65535;
        } else if (tp == COMEDI_SUBD_AO && card.ao_subdev < 0) {
            card.ao_subdev  = cast(int)s;
            card.ao_count   = nc > MAX_COMEDI_AO ? MAX_COMEDI_AO : nc;
            card.ao_maxdata = subds[s].maxdata > 0 ? subds[s].maxdata : 4095;
        } else if (tp == COMEDI_SUBD_COUNTER && card.cnt_subdev < 0) {
            card.cnt_subdev = cast(int)s;
            card.cnt_count  = nc > MAX_COMEDI_CNTS ? MAX_COMEDI_CNTS : nc;
        }
    }
}

private bool openAndProbeComediLocked(ref ComediCardRuntime card) nothrow @nogc {
    closeComediCardLocked(card);
    if (card.minor_index >= 0 && card.minor_index < cast(int)MAX_COMEDI_CARDS &&
        g_mock_comedi[card.minor_index].enabled) {
        auto mc = &g_mock_comedi[card.minor_index];
        card.use_mock = true;
        card.online   = true;
        copyFixedStr(card.driver_name, cstrSlice(mc.driver_name));
        copyFixedStr(card.board_name, cstrSlice(mc.board_name));
        assignSubdevicesLocked(card, mc.subdevs.ptr, mc.n_subdevs <= 8 ? mc.n_subdevs : 8);
        card.do_seeded = false;
        card.ao_seeded = false;
        return true;
    }

    card.use_mock = false;
    if (card.dev_path[0] == 0) return false;
    int fd = open(card.dev_path.ptr, O_RDWR | O_NONBLOCK | COMEDI_O_CLOEXEC);
    if (fd < 0) return false;

    ComediDevInfo dinfo;
    memset(&dinfo, 0, dinfo.sizeof);
    if (ioctl(fd, COMEDI_DEVINFO, &dinfo) != 0 || dinfo.n_subdevs == 0 || dinfo.n_subdevs > 32) {
        posixClose(fd);
        return false;
    }

    ComediSubdInfo[32] subds;
    memset(subds.ptr, 0, subds.sizeof);
    if (ioctl(fd, COMEDI_SUBDINFO, subds.ptr) != 0) {
        posixClose(fd);
        return false;
    }

    card.fd     = fd;
    card.online = true;
    copyFixedStr(card.driver_name, cstrSlice(dinfo.driver_name));
    copyFixedStr(card.board_name, cstrSlice(dinfo.board_name));
    assignSubdevicesLocked(card, subds.ptr, dinfo.n_subdevs <= MAX_COMEDI_SUBDEVS ? dinfo.n_subdevs : MAX_COMEDI_SUBDEVS);
    card.do_seeded = false;
    card.ao_seeded = false;
    return true;
}

/// Execute 32-bit `INSN_BITS` (`comedi_dio_bitfield2`) read/write on `baseChan` (`0` or `32`).
private bool comediDioBitfieldBankLocked(
    ref ComediCardRuntime card,
    int subdev,
    uint baseChan,
    uint writeMask,
    uint writeBits,
    out uint readBits
) nothrow @nogc {
    readBits = 0;
    if (subdev < 0) return false;
    if (card.use_mock) {
        if (card.minor_index < 0 || card.minor_index >= cast(int)MAX_COMEDI_CARDS) return false;
        auto mc = &g_mock_comedi[card.minor_index];
        if (!mc.enabled) return false;
        uint shift = baseChan >= 32 ? 32U : 0U;
        if (writeMask != 0) {
            ulong mask64 = (cast(ulong)writeMask) << shift;
            ulong bits64 = (cast(ulong)(writeBits & writeMask)) << shift;
            mc.last_do_bits64 = (mc.last_do_bits64 & ~mask64) | bits64;
            mc.write_insn_count++;
            mc.bitfield_bank_writes++;
            readBits = cast(uint)((mc.last_do_bits64 >> shift) & 0xFFFFFFFFUL);
        } else {
            mc.read_insn_count++;
            readBits = cast(uint)((mc.mock_di_bits64 >> shift) & 0xFFFFFFFFUL);
        }
        return true;
    }
    if (card.fd < 0 || !card.online) return false;
    uint[2] data = [writeMask, writeBits];
    ComediInsn insn;
    memset(&insn, 0, insn.sizeof);
    insn.insn     = INSN_BITS;
    insn.n        = 2;
    insn.data     = data.ptr;
    insn.subdev   = cast(uint)subdev;
    insn.chanspec = baseChan;
    if (ioctl(card.fd, COMEDI_INSN, &insn) < 0) return false;
    readBits = data[1];
    return true;
}

private bool comediInsnReadSampleLocked(ref ComediCardRuntime card, int subdev, uint chan, out uint sample, bool isCounter) nothrow @nogc {
    sample = 0;
    if (subdev < 0) return false;
    if (card.use_mock) {
        if (card.minor_index < 0 || card.minor_index >= cast(int)MAX_COMEDI_CARDS) return false;
        auto mc = &g_mock_comedi[card.minor_index];
        if (!mc.enabled) return false;
        mc.read_insn_count++;
        if (isCounter) {
            sample = chan < MAX_COMEDI_CNTS ? mc.mock_cnt_raw[chan] : 0;
        } else {
            sample = chan < MAX_COMEDI_AI ? mc.mock_ai_raw[chan] : 0;
        }
        return true;
    }
    if (card.fd < 0 || !card.online) return false;
    uint data = 0;
    ComediInsn insn;
    memset(&insn, 0, insn.sizeof);
    insn.insn     = INSN_READ;
    insn.n        = 1;
    insn.data     = &data;
    insn.subdev   = cast(uint)subdev;
    insn.chanspec = comediCrPack(chan, 0, 0);
    if (ioctl(card.fd, COMEDI_INSN, &insn) < 0) return false;
    sample = data;
    return true;
}

private bool comediInsnWriteSampleLocked(ref ComediCardRuntime card, int subdev, uint chan, uint sample) nothrow @nogc {
    if (subdev < 0) return false;
    if (card.use_mock) {
        if (card.minor_index < 0 || card.minor_index >= cast(int)MAX_COMEDI_CARDS) return false;
        auto mc = &g_mock_comedi[card.minor_index];
        if (!mc.enabled) return false;
        mc.write_insn_count++;
        if (chan < MAX_COMEDI_AO) mc.last_ao_raw[chan] = sample;
        return true;
    }
    if (card.fd < 0 || !card.online) return false;
    uint data = sample;
    ComediInsn insn;
    memset(&insn, 0, insn.sizeof);
    insn.insn     = INSN_WRITE;
    insn.n        = 1;
    insn.data     = &data;
    insn.subdev   = cast(uint)subdev;
    insn.chanspec = comediCrPack(chan, 0, 0);
    return ioctl(card.fd, COMEDI_INSN, &insn) >= 0;
}

// ============================================================================
// SHM Slot Binding & Fast 1 kHz `@nogc nothrow` Ingress / Egress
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

private void resolveComediShmSlotsLocked(ref ComediCardRuntime card, MechShmLayout* shm) nothrow @nogc {
    uint gen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (card.resolved_schema_gen == gen && gen != 0) return;
    const(char)[] pfx = cstrSlice(card.tag_prefix);
    char[80] tagBuf = 0;
    for (uint i = 0; i < MAX_COMEDI_DI; ++i) {
        if (pfx.length > 0 && i < card.di_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.DI_%u", cast(int)pfx.length, pfx.ptr, i);
            card.di_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else card.di_slots[i] = -1;
    }
    for (uint i = 0; i < MAX_COMEDI_DO; ++i) {
        if (pfx.length > 0 && i < card.do_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.DO_%u", cast(int)pfx.length, pfx.ptr, i);
            card.do_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else card.do_slots[i] = -1;
    }
    for (uint i = 0; i < MAX_COMEDI_AI; ++i) {
        if (pfx.length > 0 && i < card.ai_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.AI_%u", cast(int)pfx.length, pfx.ptr, i);
            card.ai_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else card.ai_slots[i] = -1;
    }
    for (uint i = 0; i < MAX_COMEDI_AO; ++i) {
        if (pfx.length > 0 && i < card.ao_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.AO_%u", cast(int)pfx.length, pfx.ptr, i);
            card.ao_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else card.ao_slots[i] = -1;
    }
    for (uint i = 0; i < MAX_COMEDI_CNTS; ++i) {
        if (pfx.length > 0 && i < card.cnt_count) {
            int n = snprintf(tagBuf.ptr, tagBuf.length, "%.*s.CNT%u_POS", cast(int)pfx.length, pfx.ptr, i);
            card.cnt_slots[i] = n > 0 ? shmFindSlotBySlice(shm, tagBuf[0 .. cast(size_t)n], true) : -1;
        } else card.cnt_slots[i] = -1;
    }
    card.resolved_schema_gen = gen;
}

void refreshComediShmSlotBindings() nothrow @nogc {
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_COMEDI_CARDS; ++i) {
        g_comedi_cards[i].resolved_schema_gen = 0;
    }
}

void halComediFastIngressNogc(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null) return;
    if (atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U) return;
    if (!g_comedi_mutex_ready) return;

    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();

    for (size_t ci = 0; ci < MAX_COMEDI_CARDS; ++ci) {
        auto card = &g_comedi_cards[ci];
        if (!card.active || !card.online) continue;
        resolveComediShmSlotsLocked(*card, shm);

        if (card.di_subdev >= 0 && card.di_count > 0) {
            uint lo = 0, hi = 0;
            if (comediDioBitfieldBankLocked(*card, card.di_subdev, 0, 0, 0, lo)) {
                uint n0 = card.di_count < 32 ? card.di_count : 32;
                for (uint b = 0; b < n0; ++b) {
                    int sl = card.di_slots[b];
                    if (sl >= 0) fastWriteBoolSlotNogc(&shm.globals[sl], (lo >> b) & 1U, nowNs);
                }
            }
            if (card.di_count > 32 && comediDioBitfieldBankLocked(*card, card.di_subdev, 32, 0, 0, hi)) {
                for (uint b = 32; b < card.di_count && b < MAX_COMEDI_DI; ++b) {
                    int sl = card.di_slots[b];
                    if (sl >= 0) fastWriteBoolSlotNogc(&shm.globals[sl], (hi >> (b - 32)) & 1U, nowNs);
                }
            }
        }

        if (card.ai_subdev >= 0 && card.ai_count > 0) {
            double span = card.ai_max_v - card.ai_min_v;
            double denom = card.ai_maxdata > 0 ? cast(double)card.ai_maxdata : 65535.0;
            for (uint ch = 0; ch < card.ai_count; ++ch) {
                int sl = card.ai_slots[ch];
                if (sl < 0) continue;
                uint raw = 0;
                if (comediInsnReadSampleLocked(*card, card.ai_subdev, ch, raw, false)) {
                    double v = card.ai_min_v + (cast(double)raw / denom) * span;
                    fastWriteFloatSlotNogc(&shm.globals[sl], v, nowNs);
                }
            }
        }

        if (card.cnt_subdev >= 0 && card.cnt_count > 0) {
            for (uint ch = 0; ch < card.cnt_count; ++ch) {
                int sl = card.cnt_slots[ch];
                if (sl < 0) continue;
                uint rawCnt = 0;
                if (comediInsnReadSampleLocked(*card, card.cnt_subdev, ch, rawCnt, true)) {
                    int signedCnt = cast(int)rawCnt;
                    fastWriteFloatSlotNogc(&shm.globals[sl], cast(double)signedCnt * card.cnt_scale, nowNs);
                }
            }
        }
    }
}

void halComediFastEgressNogc(MechShmLayout* shm, bool simMode) nothrow @nogc {
    if (shm is null || simMode) return;
    if (atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U) return;
    if (!g_comedi_mutex_ready) return;

    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();

    for (size_t ci = 0; ci < MAX_COMEDI_CARDS; ++ci) {
        auto card = &g_comedi_cards[ci];
        if (!card.active || !card.online) continue;
        resolveComediShmSlotsLocked(*card, shm);

        if (card.do_subdev >= 0 && card.do_count > 0) {
            ulong desired64 = 0;
            for (uint b = 0; b < card.do_count && b < MAX_COMEDI_DO; ++b) {
                int sl = card.do_slots[b];
                if (sl >= 0 && shmReadSlotBool(&shm.globals[sl]) != 0) {
                    desired64 |= (1UL << b);
                }
            }
            uint loCur  = cast(uint)(desired64 & 0xFFFFFFFFUL);
            uint loPrev = cast(uint)(card.last_do_bits64 & 0xFFFFFFFFUL);
            uint mask0  = card.do_count >= 32 ? 0xFFFFFFFFU : ((1U << card.do_count) - 1U);
            uint dummy  = 0;
            if (!card.do_seeded || loCur != loPrev) {
                comediDioBitfieldBankLocked(*card, card.do_subdev, 0, mask0, loCur & mask0, dummy);
            }
            if (card.do_count > 32) {
                uint hiCnt  = card.do_count - 32;
                uint mask1  = hiCnt >= 32 ? 0xFFFFFFFFU : ((1U << hiCnt) - 1U);
                uint hiCur  = cast(uint)((desired64 >> 32) & 0xFFFFFFFFUL);
                uint hiPrev = cast(uint)((card.last_do_bits64 >> 32) & 0xFFFFFFFFUL);
                if (!card.do_seeded || hiCur != hiPrev) {
                    comediDioBitfieldBankLocked(*card, card.do_subdev, 32, mask1, hiCur & mask1, dummy);
                }
            }
            card.last_do_bits64 = desired64;
            card.do_seeded      = true;
        }

        if (card.ao_subdev >= 0 && card.ao_count > 0) {
            double span = card.ao_max_v - card.ao_min_v;
            if (span <= 0.0) span = 10.0;
            for (uint ch = 0; ch < card.ao_count; ++ch) {
                int sl = card.ao_slots[ch];
                if (sl < 0) continue;
                double v = shmReadSlotFloat(&shm.globals[sl]);
                if (isNaN(v)) v = card.ao_min_v;
                if (v < card.ao_min_v) v = card.ao_min_v;
                if (v > card.ao_max_v) v = card.ao_max_v;
                double diff = v - card.last_ao_v[ch];
                if (diff < 0.0) diff = -diff;
                if (!card.ao_seeded || diff > 1e-6) {
                    uint raw = cast(uint)(((v - card.ao_min_v) / span) * cast(double)card.ao_maxdata + 0.5);
                    if (raw > card.ao_maxdata) raw = card.ao_maxdata;
                    comediInsnWriteSampleLocked(*card, card.ao_subdev, ch, raw);
                    card.last_ao_v[ch] = v;
                }
            }
            card.ao_seeded = true;
        }
    }
}

void comediForceSafeOffAll(string reason = "SAFE_OFF") nothrow @nogc {
    if (!g_comedi_mutex_ready) return;
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    bool sim = (g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U);
    for (size_t ci = 0; ci < MAX_COMEDI_CARDS; ++ci) {
        auto card = &g_comedi_cards[ci];
        if (!card.active || !card.online) continue;
        card.last_do_bits64 = 0;
        if (!sim && card.do_subdev >= 0 && card.do_count > 0) {
            uint dummy = 0;
            uint mask0 = card.do_count >= 32 ? 0xFFFFFFFFU : ((1U << card.do_count) - 1U);
            comediDioBitfieldBankLocked(*card, card.do_subdev, 0, mask0, 0, dummy);
            if (card.do_count > 32) {
                uint hiCnt = card.do_count - 32;
                uint mask1 = hiCnt >= 32 ? 0xFFFFFFFFU : ((1U << hiCnt) - 1U);
                comediDioBitfieldBankLocked(*card, card.do_subdev, 32, mask1, 0, dummy);
            }
            card.do_seeded = true;
        }
        if (!sim && card.ao_subdev >= 0 && card.ao_count > 0) {
            for (uint ch = 0; ch < card.ao_count; ++ch) {
                comediInsnWriteSampleLocked(*card, card.ao_subdev, ch, 0);
                card.last_ao_v[ch] = 0.0;
            }
            card.ao_seeded = true;
        }
    }
}

// ============================================================================
// Control-Plane Provisioning, PCI/Sysfs Auto-Discovery & Patchbay Hydration
// ============================================================================

void clearAllComediCards() nothrow {
    ensureComediMutex();
    g_comedi_rt_mutex.lock();
    scope(exit) g_comedi_rt_mutex.unlock();
    for (size_t i = 0; i < MAX_COMEDI_CARDS; ++i) {
        closeComediCardLocked(g_comedi_cards[i]);
        g_comedi_cards[i] = ComediCardRuntime.init;
    }
}

private string sanitizeComediPrefix(string raw, int minorIdx) {
    char[] buf;
    foreach (char c; raw.strip()) {
        if (c >= 'a' && c <= 'z') buf ~= cast(char)(c - 32);
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') buf ~= c;
    }
    if (buf.length == 0) return format("DAQ%d", minorIdx);
    return cast(string)buf;
}

void registerComediPinGlobals(string prefix, uint diCnt, uint doCnt, uint aiCnt, uint aoCnt, uint cntCnt) {
    import storage.schema_migrate : g_families, FamilyDef;
    import runtime.so_compiler : g_block_mutex;
    string fam = sanitizeComediPrefix(prefix, 0);
    if (g_block_mutex !is null) {
        synchronized (g_block_mutex) {
            bool found = false;
            foreach (ref f; g_families) {
                if (f.name.toUpper() == fam) { found = true; break; }
            }
            if (!found) g_families ~= FamilyDef(fam, "Comedi PCI/PCIe DAQ/DIO (" ~ fam ~ ")");
        }
    }
    string ts = nowTimeStr();
    for (uint i = 0; i < diCnt && i < MAX_COMEDI_DI; ++i) {
        registerOrUpdateGlobal(format("DI_%u", i), "bool", "0", 0,
            format("%s Comedi Digital Input %u", fam, i), ts, "0", 0, false, false, fam, "read_only", "HARDWARE");
    }
    for (uint i = 0; i < doCnt && i < MAX_COMEDI_DO; ++i) {
        registerOrUpdateGlobal(format("DO_%u", i), "bool", "0", 0,
            format("%s Comedi Digital Output %u", fam, i), ts, "0", 0, false, false, fam, "read_write", "ANY");
    }
    for (uint i = 0; i < aiCnt && i < MAX_COMEDI_AI; ++i) {
        registerOrUpdateGlobal(format("AI_%u", i), "float", "0.0", 0,
            format("%s Comedi Analog Input %u (V)", fam, i), ts, "0.0", 0, false, false, fam, "read_only", "HARDWARE");
    }
    for (uint i = 0; i < aoCnt && i < MAX_COMEDI_AO; ++i) {
        registerOrUpdateGlobal(format("AO_%u", i), "float", "0.0", 0,
            format("%s Comedi Analog Output %u (V)", fam, i), ts, "0.0", 0, false, false, fam, "read_write", "ANY");
    }
    for (uint i = 0; i < cntCnt && i < MAX_COMEDI_CNTS; ++i) {
        registerOrUpdateGlobal(format("CNT%u_POS", i), "float", "0.0", 0,
            format("%s Comedi Counter/Encoder %u Position", fam, i), ts, "0.0", 0, false, false, fam, "read_only", "HARDWARE");
    }
}

bool applyComediCardFromJson(string nodeId, JSONValue meta, out string diagMsg) {
    diagMsg = "";
    ensureComediMutex();
    int minorIdx = 0;
    string devPath = "/dev/comedi0";
    string prefix  = "";
    double cntScale = 1.0;
    uint fallbackDi = 0, fallbackDo = 64, fallbackAi = 0, fallbackAo = 0, fallbackCnt = 0;

    if (meta.type == JSONType.object) {
        if ("minor_index" in meta && meta["minor_index"].type == JSONType.integer) {
            minorIdx = cast(int)meta["minor_index"].integer;
        }
        if ("dev_path" in meta && meta["dev_path"].type == JSONType.string && meta["dev_path"].str.strip().length > 0) {
            devPath = meta["dev_path"].str.strip();
            if (devPath.startsWith("/dev/comedi") && devPath.length > "/dev/comedi".length) {
                try { minorIdx = to!int(devPath["/dev/comedi".length .. $]); } catch (Exception) {}
            }
        } else {
            devPath = format("/dev/comedi%d", minorIdx);
        }
        if ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string) {
            prefix = meta["tag_prefix"].str.strip();
        }
        if ("cnt_scale" in meta) {
            double sc = meta["cnt_scale"].type == JSONType.float_ ? meta["cnt_scale"].floating
                      : (meta["cnt_scale"].type == JSONType.integer ? cast(double)meta["cnt_scale"].integer : 1.0);
            if (isFinite(sc) && sc != 0.0) cntScale = sc;
        }
        if ("di_count" in meta && meta["di_count"].type == JSONType.integer) fallbackDi = cast(uint)meta["di_count"].integer;
        if ("do_count" in meta && meta["do_count"].type == JSONType.integer) fallbackDo = cast(uint)meta["do_count"].integer;
        if ("ai_count" in meta && meta["ai_count"].type == JSONType.integer) fallbackAi = cast(uint)meta["ai_count"].integer;
        if ("ao_count" in meta && meta["ao_count"].type == JSONType.integer) fallbackAo = cast(uint)meta["ao_count"].integer;
        if ("cnt_count" in meta && meta["cnt_count"].type == JSONType.integer) fallbackCnt = cast(uint)meta["cnt_count"].integer;
    }

    if (minorIdx < 0 || minorIdx >= cast(int)MAX_COMEDI_CARDS) minorIdx = 0;
    string cleanPrefix = sanitizeComediPrefix(prefix, minorIdx);

    uint regDi = fallbackDi, regDo = fallbackDo, regAi = fallbackAi, regAo = fallbackAo, regCnt = fallbackCnt;
    bool probedOk = false;
    string drvName = "", brdName = "";

    {
        g_comedi_rt_mutex.lock();
        scope(exit) g_comedi_rt_mutex.unlock();
        auto card = &g_comedi_cards[minorIdx];
        closeComediCardLocked(*card);
        *card = ComediCardRuntime.init;
        card.active      = true;
        card.minor_index = minorIdx;
        card.cnt_scale   = cntScale;
        copyFixedStr(card.node_id, nodeId.length > 0 ? nodeId : format("comedi_%d", minorIdx));
        copyFixedStr(card.tag_prefix, cleanPrefix);
        copyFixedStr(card.dev_path, devPath);

        probedOk = openAndProbeComediLocked(*card);
        if (probedOk) {
            regDi  = card.di_count;
            regDo  = card.do_count;
            regAi  = card.ai_count;
            regAo  = card.ao_count;
            regCnt = card.cnt_count;
            drvName = fromStringz(card.driver_name.ptr).idup;
            brdName = fromStringz(card.board_name.ptr).idup;
        } else {
            card.di_count  = fallbackDi > MAX_COMEDI_DI ? MAX_COMEDI_DI : fallbackDi;
            card.do_count  = fallbackDo > MAX_COMEDI_DO ? MAX_COMEDI_DO : fallbackDo;
            card.ai_count  = fallbackAi > MAX_COMEDI_AI ? MAX_COMEDI_AI : fallbackAi;
            card.ao_count  = fallbackAo > MAX_COMEDI_AO ? MAX_COMEDI_AO : fallbackAo;
            card.cnt_count = fallbackCnt > MAX_COMEDI_CNTS ? MAX_COMEDI_CNTS : fallbackCnt;
        }
    }

    registerComediPinGlobals(cleanPrefix, regDi, regDo, regAi, regAo, regCnt);
    refreshComediShmSlotBindings();

    diagMsg = probedOk
        ? format("Bound %s (%s / %s, DI=%u DO=%u AI=%u AO=%u CNT=%u, prefix=%s)",
            devPath, brdName, drvName, regDi, regDo, regAi, regAo, regCnt, cleanPrefix)
        : format("Configured %s (prefix=%s, DI=%u DO=%u; device offline)", devPath, cleanPrefix, regDi, regDo);
    return probedOk;
}

private string lookupPciComediBoardModel(string vendorHex, string deviceHex) {
    string v = vendorHex.toLower();
    string d = deviceHex.toLower();
    if (v == "0x13fe") {
        if (d == "0x1752") return "Advantech PCI-1752 64-ch Isolated Digital Output";
        if (d == "0x1754") return "Advantech PCI-1754 64-ch Isolated Digital Input";
        if (d == "0x1756") return "Advantech PCI-1756 64-ch Isolated DIO";
        if (d == "0x1750") return "Advantech PCI-1750 32-ch Isolated DIO";
        if (d == "0x1710") return "Advantech PCI-1710 Multifunction DAQ";
        return format("Advantech PCI DAQ/DIO (%s:%s)", v, d);
    }
    if (v == "0x1093") return format("National Instruments PCI/PCIe DAQ (%s:%s)", v, d);
    if (v == "0x1307") return format("Measurement Computing PCI DAQ (%s:%s)", v, d);
    if (v == "0x15cf") return format("Meilhaus PCI DAQ (%s:%s)", v, d);
    return "";
}

JSONValue scanComediDevicesJson() {
    ensureComediMutex();
    JSONValue[] arr;
    bool[int] seenMinor;

    for (int i = 0; i < 8; ++i) {
        string devPath = format("/dev/comedi%d", i);
        string sysPath = format("/sys/class/comedi/comedi%d", i);
        bool mockEn = false;
        bool activeCard = false;
        uint diCnt = 0, doCnt = 0, aiCnt = 0, aoCnt = 0, cntCnt = 0;
        string drvName = "", brdName = "", prefix = format("DAQ%d", i);

        if (i < cast(int)MAX_COMEDI_CARDS) {
            g_comedi_rt_mutex.lock();
            mockEn = g_mock_comedi[i].enabled;
            if (mockEn) {
                drvName = fromStringz(g_mock_comedi[i].driver_name.ptr).idup;
                brdName = fromStringz(g_mock_comedi[i].board_name.ptr).idup;
                for (uint s = 0; s < g_mock_comedi[i].n_subdevs && s < 8; ++s) {
                    auto sd = g_mock_comedi[i].subdevs[s];
                    if (sd.type == COMEDI_SUBD_DI) diCnt = sd.n_chan;
                    else if (sd.type == COMEDI_SUBD_DO) doCnt = sd.n_chan;
                    else if (sd.type == COMEDI_SUBD_AI) aiCnt = sd.n_chan;
                    else if (sd.type == COMEDI_SUBD_AO) aoCnt = sd.n_chan;
                    else if (sd.type == COMEDI_SUBD_COUNTER) cntCnt = sd.n_chan;
                }
            }
            if (g_comedi_cards[i].active) {
                activeCard = true;
                prefix = fromStringz(g_comedi_cards[i].tag_prefix.ptr).idup;
                if (drvName.length == 0) drvName = fromStringz(g_comedi_cards[i].driver_name.ptr).idup;
                if (brdName.length == 0) brdName = fromStringz(g_comedi_cards[i].board_name.ptr).idup;
                if (diCnt == 0) diCnt = g_comedi_cards[i].di_count;
                if (doCnt == 0) doCnt = g_comedi_cards[i].do_count;
                if (aiCnt == 0) aiCnt = g_comedi_cards[i].ai_count;
                if (aoCnt == 0) aoCnt = g_comedi_cards[i].ao_count;
                if (cntCnt == 0) cntCnt = g_comedi_cards[i].cnt_count;
            }
            g_comedi_rt_mutex.unlock();
        }

        if (!mockEn && (exists(devPath) || exists(sysPath))) {
            int fd = open(devPath.toStringz(), O_RDWR | O_NONBLOCK | COMEDI_O_CLOEXEC);
            if (fd >= 0) {
                ComediDevInfo di;
                memset(&di, 0, di.sizeof);
                if (ioctl(fd, COMEDI_DEVINFO, &di) == 0 && di.n_subdevs > 0 && di.n_subdevs <= 32) {
                    drvName = fromStringz(di.driver_name.ptr).idup;
                    brdName = fromStringz(di.board_name.ptr).idup;
                    ComediSubdInfo[32] sds;
                    memset(sds.ptr, 0, sds.sizeof);
                    if (ioctl(fd, COMEDI_SUBDINFO, sds.ptr) == 0) {
                        for (uint s = 0; s < di.n_subdevs; ++s) {
                            if (sds[s].type == COMEDI_SUBD_DI && diCnt == 0) diCnt = sds[s].n_chan;
                            else if (sds[s].type == COMEDI_SUBD_DO && doCnt == 0) doCnt = sds[s].n_chan;
                            else if (sds[s].type == COMEDI_SUBD_AI && aiCnt == 0) aiCnt = sds[s].n_chan;
                            else if (sds[s].type == COMEDI_SUBD_AO && aoCnt == 0) aoCnt = sds[s].n_chan;
                            else if (sds[s].type == COMEDI_SUBD_COUNTER && cntCnt == 0) cntCnt = sds[s].n_chan;
                        }
                    }
                }
                posixClose(fd);
            }
            if (drvName.length == 0 && exists(buildPath(sysPath, "driver_name"))) {
                try { drvName = readText(buildPath(sysPath, "driver_name")).strip(); } catch (Exception) {}
            }
            if (brdName.length == 0 && exists(buildPath(sysPath, "board_name"))) {
                try { brdName = readText(buildPath(sysPath, "board_name")).strip(); } catch (Exception) {}
            }
        }

        if (!mockEn && !exists(devPath) && !exists(sysPath) && !activeCard) continue;
        seenMinor[i] = true;

        JSONValue j = parseJSON("{}");
        j["minor_index"] = JSONValue(i);
        j["dev_path"]    = JSONValue(devPath);
        j["driver_name"] = JSONValue(drvName.length ? drvName : "comedi");
        j["board_name"]  = JSONValue(brdName.length ? brdName : format("comedi%d", i));
        j["label"]       = JSONValue(format("Comedi %s (%s, DI=%u DO=%u AI=%u AO=%u CNT=%u)",
                            brdName.length ? brdName : format("DAQ %d", i), devPath, diCnt, doCnt, aiCnt, aoCnt, cntCnt));
        j["di_count"]    = JSONValue(cast(long)diCnt);
        j["do_count"]    = JSONValue(cast(long)doCnt);
        j["ai_count"]    = JSONValue(cast(long)aiCnt);
        j["ao_count"]    = JSONValue(cast(long)aoCnt);
        j["cnt_count"]   = JSONValue(cast(long)cntCnt);
        j["mock"]        = JSONValue(mockEn);
        j["tag_prefix"]  = JSONValue(prefix);
        j["status"]      = JSONValue((mockEn || exists(devPath)) ? "READY" : "OFFLINE");
        arr ~= j;
    }

    // Also inspect `/sys/bus/pci/devices` for Advantech / NI / MCC DAQ cards even before driver bind
    try {
        if (exists("/sys/bus/pci/devices")) {
            foreach (de; dirEntries("/sys/bus/pci/devices", SpanMode.shallow)) {
                string vPath = buildPath(de.name, "vendor");
                string dPath = buildPath(de.name, "device");
                if (!exists(vPath) || !exists(dPath)) continue;
                string v = readText(vPath).strip().toLower();
                string d = readText(dPath).strip().toLower();
                string model = lookupPciComediBoardModel(v, d);
                if (model.length == 0) continue;
                JSONValue pj = parseJSON("{}");
                pj["pci_slot"]   = JSONValue(baseName(de.name));
                pj["vendor_id"]  = JSONValue(v);
                pj["device_id"]  = JSONValue(d);
                pj["board_name"] = JSONValue(model);
                pj["dev_path"]   = JSONValue("/dev/comedi0");
                pj["label"]      = JSONValue(format("%s [PCI %s]", model, baseName(de.name)));
                pj["do_count"]   = JSONValue(d == "0x1752" ? 64 : (d == "0x1756" ? 32 : 0));
                pj["di_count"]   = JSONValue(d == "0x1754" ? 64 : (d == "0x1756" ? 32 : 0));
                pj["status"]     = JSONValue(seenMinor.length > 0 ? "BOUND" : "PCI_DETECTED");
                arr ~= pj;
            }
        }
    } catch (Exception) {}

    return JSONValue(arr);
}
