module shm_layout;

import core.atomic : atomicLoad, atomicStore, atomicFence, cas, MemoryOrder;
import core.volatile : volatileLoad;
import core.stdc.string : memcpy, memset, strlen, strncmp;

extern(C) int sched_yield() nothrow @nogc;

enum int LINUX_O_CLOEXEC    = 0x80000; // O_CLOEXEC (02000000 octal on Linux x86_64/ARM64)
enum int LINUX_SOCK_CLOEXEC = 0x80000; // SOCK_CLOEXEC

enum uint MECH_SHM_MAGIC   = 0x4D454348; // "MECH"
enum uint SHM_GVL_VERSION  = 2;
alias MECH_SHM_VERSION     = SHM_GVL_VERSION;

enum size_t MECH_MAX_GLOBALS = 512;
enum size_t MECH_MAX_TASKS   = 64;

enum ubyte GVL_TYPE_FLOAT = 0;
enum ubyte GVL_TYPE_INT   = 1;
enum ubyte GVL_TYPE_BOOL  = 2;
enum ubyte GVL_TYPE_STR   = 3;

enum ubyte GVL_QUALITY_GOOD  = 0;
enum ubyte GVL_QUALITY_STALE = 1;
enum ubyte GVL_QUALITY_FAULT = 2;

/// Shared memory header (1024 bytes, natural 8-byte alignment).
struct ShmHeader {
    uint magic;                    // 0..4     (0x4D454348 "MECH")
    uint version_;                 // 4..8     (SHM_GVL_VERSION == 2)
    uint num_globals;              // 8..12    (<= 512)
    uint schema_gen;               // 12..16
    ulong engine_heartbeat_ns;     // 16..24
    int[64] di_state;              // 24..280  (256B)
    int[64] do_state;              // 280..536 (256B)
    double[29] ai_val;             // 536..768 (232B)
    double[29] ao_val;             // 768..1000 (232B)
    ubyte[24] reserved;            // 1000..1024 (24B)
}
alias MechShmHeader = ShmHeader;
static assert(ShmHeader.sizeof == 1024);
static assert(ShmHeader.sizeof % 8 == 0);
static assert(ShmHeader.engine_heartbeat_ns.offsetof == 16);
static assert(ShmHeader.ai_val.offsetof % 8 == 0);
static assert(ShmHeader.ao_val.offsetof % 8 == 0);

/// Per-variable GVL slot (360 bytes, natural 8-byte alignment — NO align(1)).
struct ShmVarSlot {
    char[48] name;                 // 0..48
    char[32] family;               // 48..80   (e.g. "GENERAL", "HVAC")
    ubyte var_type;                // 80       (0=FLOAT, 1=INT, 2=BOOL, 3=STR)
    ubyte dirty;                   // 81       (1 if modified since last SQLite flush)
    ubyte quality;                 // 82       (0=GOOD, 1=STALE, 2=FAULT)
    ubyte persistent;              // 83       (1 if retentive)
    shared(ubyte) write_lock;      // 84       (per-slot CAS writer lock)
    shared(ubyte) forced;          // 85       (1 if forced — blocks logic & HMI writes)
    ubyte is_time_str;             // 86       (1 if normalized HH:MM[:SS] string global)
    ubyte read_only;               // 87       (1 if access_scope == "read_only" — blocks direct HMI writes)
    shared(uint) seq;              // 88..92   (seqlock counter: odd=writing, even=idle)
    uint _pad1;                    // 92..96   (natural 8-byte alignment pad)
    double num_val;                // 96..104
    long int_val;                  // 104..112
    ulong updated_ns;              // 112..120
    char[240] str_val;             // 120..360
}
alias MechGlobalSlot = ShmVarSlot;
static assert(ShmVarSlot.sizeof == 360);
static assert(ShmVarSlot.sizeof % 8 == 0);
static assert(ShmVarSlot.seq.offsetof % 4 == 0);
static assert(ShmVarSlot.num_val.offsetof % 8 == 0);
static assert(ShmVarSlot.int_val.offsetof % 8 == 0);
static assert(ShmVarSlot.updated_ns.offsetof % 8 == 0);
static assert(ShmVarSlot.str_val.offsetof % 8 == 0);
static assert(ShmVarSlot.str_val.sizeof == 240);

/// Per-task telemetry slot (128 bytes, natural 8-byte alignment).
struct ShmTaskSlot {
    char[48] task_name;            // 0..48
    uint active;                   // 48..52
    uint interval_ms;              // 52..56
    ulong cycle_count;             // 56..64
    double last_cycle_ms;          // 64..72
    double max_cycle_ms;           // 72..80
    ulong last_run_ns;             // 80..88
    int status_code;               // 88..92
    int os_tid;                    // 92..96
    double last_cycle_us;          // 96..104
    char[24] last_err;             // 104..128
}
alias MechTaskSlot = ShmTaskSlot;
static assert(ShmTaskSlot.sizeof == 128);
static assert(ShmTaskSlot.sizeof % 8 == 0);

/// Complete `/dev/shm/mech_gvl` shared memory image (193,536 bytes).
struct MechShmLayout {
    ShmHeader header;                        // 0..1024
    ShmVarSlot[MECH_MAX_GLOBALS] globals;    // 1024..185344
    ShmTaskSlot[MECH_MAX_TASKS] tasks;       // 185344..193536
}
alias ShmLayout = MechShmLayout;
enum size_t MECH_SHM_TOTAL_BYTES = MechShmLayout.sizeof;
static assert(MechShmLayout.globals.offsetof == 1024);
static assert(MechShmLayout.tasks.offsetof == 185_344);
static assert(MECH_SHM_TOTAL_BYTES == 193_536);

// =========================================================================
// SEQLOCK v2 WRITER & READER PRIMITIVES (Shared by Server & Raylib HMI)
// =========================================================================

void shmCopyFixedStr(size_t N)(ref char[N] dst, const(char)[] src) nothrow @nogc {
    size_t len = src.length < (N - 1) ? src.length : (N - 1);
    if (len > 0) {
        memcpy(dst.ptr, src.ptr, len);
    }
    memset(dst.ptr + len, 0, N - len);
}

bool shmAsciiEqualsCI(const(char)[] a, const(char)[] b) nothrow @nogc {
    if (a.length != b.length) return false;
    foreach (i; 0 .. a.length) {
        char x = a[i];
        char y = b[i];
        if (x >= 'a' && x <= 'z') x = cast(char)(x - 32);
        if (y >= 'a' && y <= 'z') y = cast(char)(y - 32);
        if (x != y) return false;
    }
    return true;
}

const(char)[] shmFixedCStrSlice(size_t N)(const ref char[N] buf) nothrow @nogc {
    size_t len = 0;
    while (len < N && buf[len] != 0) len++;
    return buf[0 .. len];
}

/// Acquire per-slot atomic writer lock (`cas` + `sched_yield` fallback) and advance `seq` to odd.
void shmBeginSlotWrite(ShmVarSlot* slot) nothrow @nogc {
    if (slot is null) return;
    uint spins = 0;
    while (!cas(&slot.write_lock, cast(ubyte)0, cast(ubyte)1)) {
        spins++;
        if ((spins & 63U) == 0) {
            sched_yield();
        }
        if (spins > 250_000U) {
            // Recover from a crashed external writer process so real-time tasks never hang
            atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)1);
            uint curStuck = atomicLoad!(MemoryOrder.acq)(slot.seq);
            if ((curStuck & 1U) != 0) {
                atomicStore!(MemoryOrder.rel)(slot.seq, curStuck + 1U);
            }
            break;
        }
    }
    uint cur = atomicLoad!(MemoryOrder.acq)(slot.seq);
    uint odd = (cur & 1U) != 0 ? cur : (cur + 1U);
    atomicStore!(MemoryOrder.seq)(slot.seq, odd);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) {
        asm nothrow @nogc { "" : : : "memory"; }
    }
}

/// Advance `seq` to even and release per-slot atomic writer lock.
void shmEndSlotWrite(ShmVarSlot* slot) nothrow @nogc {
    if (slot is null) return;
    version (LDC) {
        asm nothrow @nogc { "" : : : "memory"; }
    }
    atomicFence!(MemoryOrder.seq)();
    uint cur = atomicLoad!(MemoryOrder.raw)(slot.seq);
    uint even = (cur & 1U) != 0 ? (cur + 1U) : (cur + 2U);
    atomicStore!(MemoryOrder.rel)(slot.seq, even);
    atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)0);
}

private double shmVolatileLoadDouble(const(double)* p) nothrow @nogc {
    ulong bits = volatileLoad(cast(ulong*)p);
    return *cast(double*)&bits;
}

private long shmVolatileLoadLong(const(long)* p) nothrow @nogc {
    return cast(long)volatileLoad(cast(ulong*)p);
}

private void shmVolatileCopyStr240(const(ShmVarSlot)* slot, ref ulong[30] wordsOut) nothrow @nogc {
    const(ulong)* srcWords = cast(const(ulong)*)slot.str_val.ptr;
    foreach (w; 0 .. 30) {
        wordsOut[w] = volatileLoad(cast(ulong*)(srcWords + w));
    }
}

/// Seqlock read loop for `double num_val` with `atomicFence!(MemoryOrder.acq)()` between payload read and `seq` re-check.
double shmReadSlotFloat(const(ShmVarSlot)* slot) nothrow @nogc {
    if (slot is null) return 0.0;
    for (uint attempt = 0; attempt < 1_000_000U; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0) {
            if ((attempt & 15U) == 15U) sched_yield();
            continue;
        }
        double v = shmVolatileLoadDouble(&slot.num_val);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) return v;
        if ((attempt & 15U) == 15U) sched_yield();
    }
    return shmVolatileLoadDouble(&slot.num_val);
}

/// Seqlock read loop for `long int_val` with `atomicFence!(MemoryOrder.acq)()` between payload read and `seq` re-check.
long shmReadSlotInt(const(ShmVarSlot)* slot) nothrow @nogc {
    if (slot is null) return 0;
    for (uint attempt = 0; attempt < 1_000_000U; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0) {
            if ((attempt & 15U) == 15U) sched_yield();
            continue;
        }
        long v = shmVolatileLoadLong(&slot.int_val);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) return v;
        if ((attempt & 15U) == 15U) sched_yield();
    }
    return shmVolatileLoadLong(&slot.int_val);
}

/// Seqlock read loop for boolean state (`int_val != 0`).
int shmReadSlotBool(const(ShmVarSlot)* slot) nothrow @nogc {
    return shmReadSlotInt(slot) != 0 ? 1 : 0;
}

/// Seqlock read loop for `str_val` into caller buffer (`dstCap >= 1`).
void shmReadSlotStr(const(ShmVarSlot)* slot, char* dst, size_t dstCap) nothrow @nogc {
    if (dst is null || dstCap == 0) return;
    if (slot is null) {
        dst[0] = 0;
        return;
    }
    size_t copyMax = dstCap - 1;
    if (copyMax > slot.str_val.length) copyMax = slot.str_val.length;
    ulong[30] tmpWords = void;
    for (uint attempt = 0; attempt < 1_000_000U; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0) {
            if ((attempt & 15U) == 15U) sched_yield();
            continue;
        }
        shmVolatileCopyStr240(slot, tmpWords);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            memcpy(dst, tmpWords.ptr, copyMax);
            dst[copyMax] = 0;
            return;
        }
        if ((attempt & 15U) == 15U) sched_yield();
    }
    shmVolatileCopyStr240(slot, tmpWords);
    memcpy(dst, tmpWords.ptr, copyMax);
    dst[copyMax] = 0;
}

/// Consistent snapshot of numeric + string payload for telemetry / flight-recorder readers.
void shmReadSlotSnapshot(const(ShmVarSlot)* slot, out double numOut, out long intOut, ref char[240] strOut) nothrow @nogc {
    numOut = 0.0;
    intOut = 0;
    strOut[0] = 0;
    if (slot is null) return;
    ulong[30] tmpWords = void;
    for (uint attempt = 0; attempt < 1_000_000U; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0) {
            if ((attempt & 15U) == 15U) sched_yield();
            continue;
        }
        double nv = shmVolatileLoadDouble(&slot.num_val);
        long iv = shmVolatileLoadLong(&slot.int_val);
        shmVolatileCopyStr240(slot, tmpWords);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            numOut = nv;
            intOut = iv;
            memcpy(strOut.ptr, tmpWords.ptr, 240);
            strOut[239] = 0;
            return;
        }
        if ((attempt & 15U) == 15U) sched_yield();
    }
    numOut = shmVolatileLoadDouble(&slot.num_val);
    intOut = shmVolatileLoadLong(&slot.int_val);
    shmVolatileCopyStr240(slot, tmpWords);
    memcpy(strOut.ptr, tmpWords.ptr, 240);
    strOut[239] = 0;
}

/// Lock-free cross-process lookup accepting `"name"`, `"FAMILY.name"`, or `"g.family.name"`.
int shmFindSlotBySlice(const(MechShmLayout)* shm, const(char)[] q, bool allowGeneralFallback = true) nothrow @nogc {
    if (shm is null || q.length == 0 || q.length >= 160) return -1;
    if (shm.header.magic != MECH_SHM_MAGIC || shm.header.version_ != SHM_GVL_VERSION) return -1;
    uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;

    while (q.length > 0 && (q[0] == ' ' || q[0] == '\t')) q = q[1 .. $];
    if (q.length > 2 && (q[0] == 'g' || q[0] == 'G') && q[1] == '.') q = q[2 .. $];
    foreach (i; 0 .. q.length) {
        if (q[i] == ' ' || q[i] == '(' || q[i] == '\t') {
            q = q[0 .. i];
            break;
        }
    }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. q.length) {
        if (q[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    const(char)[] fam = (dot > 0) ? q[0 .. cast(size_t)dot] : null;
    const(char)[] nm  = (dot > 0) ? q[cast(size_t)dot + 1 .. $] : q;
    if (nm.length == 0 || nm.length >= 48) return -1;

    int famHit = -1;
    int firstHit = -1;
    int generalHit = -1;
    int hits = 0;
    int ciFamHit = -1;
    int ciFirstHit = -1;
    int ciGeneralHit = -1;
    int ciHits = 0;

    for (uint i = 0; i < count; i++) {
        const(char)[] sn = shmFixedCStrSlice(shm.globals[i].name);
        if (sn.length == 0) continue;
        bool exactName = (sn.length == nm.length && strncmp(sn.ptr, nm.ptr, nm.length) == 0);
        bool ciName = exactName || shmAsciiEqualsCI(sn, nm);
        if (!ciName) continue;

        const(char)[] mf = shmFixedCStrSlice(shm.globals[i].family);
        bool isGeneral = (mf.length == 0 || shmAsciiEqualsCI(mf, "GENERAL"));
        bool famMatches = (fam !is null) && (shmAsciiEqualsCI(mf, fam) || (isGeneral && shmAsciiEqualsCI(fam, "GENERAL")));

        if (exactName) {
            if (famMatches && famHit < 0) famHit = cast(int)i;
            hits++;
            if (firstHit < 0) firstHit = cast(int)i;
            if (isGeneral && generalHit < 0) generalHit = cast(int)i;
        }
        if (famMatches && ciFamHit < 0) ciFamHit = cast(int)i;
        ciHits++;
        if (ciFirstHit < 0) ciFirstHit = cast(int)i;
        if (isGeneral && ciGeneralHit < 0) ciGeneralHit = cast(int)i;
    }

    if (fam !is null) {
        if (famHit >= 0) return famHit;
        if (ciFamHit >= 0) return ciFamHit;
        if (allowGeneralFallback && ciHits == 1) {
            if (generalHit >= 0) return generalHit;
            return ciGeneralHit;
        }
        return -1;
    }
    if (ciHits == 1) return (hits == 1) ? firstHit : ciFirstHit;
    return (generalHit >= 0) ? generalHit : ciGeneralHit;
}
