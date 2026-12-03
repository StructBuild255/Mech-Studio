module shm_gvl;

public import shm_layout;

import core.sys.posix.sys.mman;
import core.sys.posix.fcntl;
import core.sys.posix.unistd;
import core.sys.posix.time;
import core.sys.posix.sys.stat : stat_t, fstat, lstat, chmod, fchmod, mkdir, S_ISDIR, S_ISLNK, S_ISREG;
import core.sys.posix.signal : SIGUSR2;
import core.sys.posix.setjmp : sigjmp_buf;
import core.stdc.string : memcpy, memset, strlen, strncmp;
import core.stdc.stdio : snprintf, rename;
import core.sync.mutex : Mutex;
import core.sync.rwmutex : ReadWriteMutex;
import core.sync.condition : Condition;
import core.sys.posix.pthread : pthread_mutex_t, pthread_mutexattr_t, pthread_mutexattr_init,
    pthread_mutexattr_destroy, pthread_mutexattr_settype, pthread_mutex_init, pthread_mutex_destroy,
    PTHREAD_MUTEX_RECURSIVE;

private extern(C) int pthread_mutexattr_setprotocol(pthread_mutexattr_t*, int) nothrow @nogc;
private extern(C) int pthread_mutexattr_getprotocol(const(pthread_mutexattr_t)*, int*) nothrow @nogc;

private __gshared const(void)*[64] g_pi_mutex_ptrs;
private shared uint g_pi_mutex_count = 0;

bool mutexHasPriorityInheritance(Mutex m) nothrow @nogc {
    if (m is null) return false;
    const(void)* target = cast(const(void)*)m;
    uint n = atomicLoad!(MemoryOrder.acq)(g_pi_mutex_count);
    if (n > g_pi_mutex_ptrs.length) n = cast(uint)g_pi_mutex_ptrs.length;
    for (uint i = 0; i < n; ++i) {
        if (g_pi_mutex_ptrs[i] is target) return true;
    }
    return false;
}

/// Priority-inheritance recursive D Mutex (`PTHREAD_MUTEX_RECURSIVE` + `PTHREAD_PRIO_INHERIT`)
/// so `SCHED_FIFO` cyclic task threads never suffer unbounded priority inversion on `synchronized` blocks.
Mutex newPiMutex() nothrow {
    Mutex m;
    try { m = new Mutex(); } catch (Throwable) { return null; }
    enum int LINUX_PTHREAD_PRIO_INHERIT = 1;
    auto hPtr = &m.tupleof[0];
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) == 0) {
        scope(exit) pthread_mutexattr_destroy(&attr);
        if (pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE) == 0 &&
            pthread_mutexattr_setprotocol(&attr, LINUX_PTHREAD_PRIO_INHERIT) == 0) {
            int proto = 0;
            bool piOk = (pthread_mutexattr_getprotocol(&attr, &proto) == 0 && proto == LINUX_PTHREAD_PRIO_INHERIT);
            pthread_mutex_destroy(hPtr);
            if (pthread_mutex_init(hPtr, &attr) == 0) {
                if (piOk) {
                    uint idx = atomicOp!"+="(g_pi_mutex_count, 1U) - 1U;
                    if (idx < g_pi_mutex_ptrs.length) {
                        g_pi_mutex_ptrs[idx] = cast(const(void)*)m;
                    }
                }
            } else {
                pthread_mutexattr_t fb;
                if (pthread_mutexattr_init(&fb) == 0) {
                    pthread_mutexattr_settype(&fb, PTHREAD_MUTEX_RECURSIVE);
                    pthread_mutex_init(hPtr, &fb);
                    pthread_mutexattr_destroy(&fb);
                } else {
                    pthread_mutex_init(hPtr, null);
                }
            }
        }
    }
    return m;
}
import core.thread : Thread;
import core.atomic : atomicOp, atomicLoad, atomicStore, atomicFence, MemoryOrder;
import core.volatile : volatileLoad;
import std.string : fromStringz, toStringz, strip, toLower, toUpper, indexOf;
import std.conv : to;
import std.datetime : Clock, SysTime;
import std.math : isNaN, isFinite, fabs;
import std.json;
import std.format : format;

// Thread-local Fault-Isolation Sandbox & Cooperative Watchdog state ([CRIT-02], [CRIT-03])
bool tls_in_block_exec = false;
sigjmp_buf tls_fault_jmp;
int tls_fault_sig = 0;
int tls_sdk_critical_depth = 0;
bool tls_watchdog_expired = false;

export extern(C) void enterSdkCritical() nothrow @nogc {
    tls_sdk_critical_depth++;
}

export extern(C) void exitSdkCritical() nothrow @nogc {
    if (tls_sdk_critical_depth > 0) {
        tls_sdk_critical_depth--;
    }
    // Never invoke siglongjmp inside exitSdkCritical() — cooperative unwind runs at
    // known lock-free SDK / loop back-edge checkpoints via mech_check_watchdog().
}

// Atomic schedule generation counter for zero-alloc thread-local task block list caching ([HIGH-11])
shared ulong g_schedule_gen = 1;
void bumpScheduleGen() nothrow @nogc { atomicOp!"+="(g_schedule_gen, 1UL); }
ulong getScheduleGen() nothrow @nogc { return atomicLoad(g_schedule_gen); }

export extern(C) __gshared MechShmLayout* g_mech_shm = null;
__gshared int g_shm_fd = -1;
__gshared bool g_shm_is_heap = false;
__gshared void function() nothrow g_on_shm_schema_compacted_cb = null;
__gshared void function(int, int) nothrow @nogc g_on_shm_mlock_result_cb = null;
__gshared void function() nothrow @nogc g_on_shm_emergency_safe_zero_nogc_cb = null;
__gshared void function(const(char)[]) nothrow @nogc g_on_shm_rt_safe_zero_reason_nogc_cb = null;
__gshared void function(string) nothrow g_on_shm_safe_zero_outputs_cb = null;
__gshared Mutex g_gvl_mutex;
__gshared ReadWriteMutex g_global_meta_rwmutex;

ReadWriteMutex ensureGlobalMetaRwMutex() nothrow {
    if (g_global_meta_rwmutex is null) {
        try { g_global_meta_rwmutex = new ReadWriteMutex(); } catch (Throwable) {}
    }
    return g_global_meta_rwmutex;
}

string normalizeAccessScope(string raw) nothrow {
    string s;
    try { s = raw.strip().toLower(); } catch (Exception) { s = raw; }
    if (s == "read_write" || s == "rw" || s == "external_read_write" || s == "public_rw") return "read_write";
    if (s == "read_only" || s == "ro" || s == "external_read_only" || s == "public_ro") return "read_only";
    return "private";
}

string sanitizeBlockVersionIdent(string raw) pure nothrow @safe {
    char[] buf;
    foreach (char c; raw) {
        if (c >= 'a' && c <= 'z') buf ~= cast(char)(c - 32);
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') buf ~= c;
        else if (c == '-' || c == ' ' || c == '.') buf ~= '_';
    }
    if (buf.length == 0) return "UNKNOWN";
    return buf.idup;
}

string normalizeWriterOwnerStr(string raw) pure nothrow @safe {
    // Trim ASCII whitespace
    size_t a = 0;
    size_t b = raw.length;
    while (a < b && (raw[a] == ' ' || raw[a] == '\t' || raw[a] == '\r' || raw[a] == '\n')) ++a;
    while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t' || raw[b - 1] == '\r' || raw[b - 1] == '\n')) --b;
    string s = raw[a .. b];
    if (s.length == 0) return "ANY";

    char[] up;
    up.reserve(s.length);
    foreach (char c; s) {
        up ~= (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    string u = up.idup;
    if (u == "ANY" || u == "SHARED" || u == "NONE" || u == "*") return "ANY";
    if (u == "HMI") return "HMI";
    if (u == "HARDWARE" || u == "HW") return "HARDWARE";
    if (u.length > 6 && u[0 .. 6] == "BLOCK:") {
        string blkPart = s[6 .. $];
        size_t x = 0, y = blkPart.length;
        while (x < y && (blkPart[x] == ' ' || blkPart[x] == '\t')) ++x;
        while (y > x && (blkPart[y - 1] == ' ' || blkPart[y - 1] == '\t')) --y;
        char[] cleanBlk;
        foreach (char c; blkPart[x .. y]) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
                cleanBlk ~= c;
            } else if (c == '-' || c == ' ') {
                cleanBlk ~= '_';
            }
        }
        return cleanBlk.length > 0 ? ("BLOCK:" ~ cleanBlk.idup) : "ANY";
    }
    // Bare block name convenience -> BLOCK:<name>
    char[] bareBlk;
    foreach (char c; s) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            bareBlk ~= c;
        }
    }
    return bareBlk.length > 0 ? ("BLOCK:" ~ bareBlk.idup) : "ANY";
}

__gshared shared(bool) g_shutdown_requested = false;
__gshared shared(uint)  g_sdk_scan_reset_gen  = 1U;
__gshared shared(ulong) g_sdk_override_scan_ns = 0UL;

void bumpSdkScanResetGen() nothrow @nogc {
    atomicOp!"+="(g_sdk_scan_reset_gen, 1U);
}

string normalizeGlobalBobExposure(string raw) pure nothrow {
    size_t a = 0, b = raw.length;
    while (a < b && (raw[a] == ' ' || raw[a] == '\t' || raw[a] == '\r' || raw[a] == '\n')) ++a;
    while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t' || raw[b - 1] == '\r' || raw[b - 1] == '\n')) --b;
    auto s = raw[a .. b];
    if (s.length == 0) return "EXCLUDED";
    char[32] buf;
    if (s.length > buf.length) return "EXCLUDED";
    for (size_t i = 0; i < s.length; ++i) {
        char c = s[i];
        buf[i] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    auto u = buf[0 .. s.length];
    if (u == "BOB_WRITABLE" || u == "WRITABLE" || u == "RW") return "BOB_WRITABLE";
    if (u == "BOB_READABLE" || u == "READABLE" || u == "RO") return "BOB_READABLE";
    return "EXCLUDED";
}

int clampGlobalBobMinTier(int tier) pure nothrow @nogc {
    if (tier < 0) return 0;
    if (tier > 2) return 2;
    return tier;
}

string normalizeBlockBobExposure(string raw) pure nothrow {
    size_t a = 0, b = raw.length;
    while (a < b && (raw[a] == ' ' || raw[a] == '\t' || raw[a] == '\r' || raw[a] == '\n')) ++a;
    while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t' || raw[b - 1] == '\r' || raw[b - 1] == '\n')) --b;
    auto s = raw[a .. b];
    if (s.length == 0) return "EXCLUDED";
    char[32] buf;
    if (s.length > buf.length) return "EXCLUDED";
    for (size_t i = 0; i < s.length; ++i) {
        char c = s[i];
        buf[i] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    auto u = buf[0 .. s.length];
    if (u == "BOB_CALLABLE" || u == "CALLABLE") return "BOB_CALLABLE";
    return "EXCLUDED";
}

int clampBlockBobMinTier(int tier) pure nothrow @nogc {
    return (tier >= 2) ? 2 : 1;
}

string normalizeBlockExecutionClass(string raw) pure nothrow {
    size_t a = 0, b = raw.length;
    while (a < b && (raw[a] == ' ' || raw[a] == '\t' || raw[a] == '\r' || raw[a] == '\n')) ++a;
    while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t' || raw[b - 1] == '\r' || raw[b - 1] == '\n')) --b;
    auto s = raw[a .. b];
    if (s.length == 0) return "MACHINE_ACTUATION";
    char[32] buf;
    if (s.length > buf.length) return "MACHINE_ACTUATION";
    for (size_t i = 0; i < s.length; ++i) {
        char c = s[i];
        buf[i] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    auto u = buf[0 .. s.length];
    if (u == "HOST_ACTION" || u == "HOST") return "HOST_ACTION";
    return "MACHINE_ACTUATION";
}

struct GlobalExtraMeta {
    string name;
    string var_type_str; // "float", "int", "bool", "str", "time", "date", etc.
    string description;
    string initial_value;
    string updated_at;
    int stale_timeout_ms;
    bool is_new_for_db;
    string last_persisted_val;
    string family = "GENERAL";
    bool forced = false;
    string forced_value = "";
    // Pass 3: true once a sys_globals definition row is known to exist for (family, name).
    // Volatile (non-retentive) globals still get ONE definition row so they hydrate at boot
    // in creation order (stable slot index -> cached .so blobs stay valid).
    bool in_db = false;
    string access_scope = "private"; // "private", "read_only", "read_write"
    bool has_pre_force_value = false;
    string pre_force_value = "";
    string writer_owner = "ANY"; // "ANY", "HMI", "HARDWARE", or "BLOCK:<block_name>"
    string bob_exposure = "EXCLUDED"; // "EXCLUDED", "BOB_READABLE", "BOB_WRITABLE"
    int bob_min_tier = 1; // clamped 0..2 (1=L1_OPERATOR, 2=L2_COMMAND)
}

__gshared GlobalExtraMeta[MECH_MAX_GLOBALS] g_global_meta;

GlobalExtraMeta getGlobalMetaSnapshot(int slotIdx) nothrow {
    if (slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) return GlobalExtraMeta.init;
    auto rwm = ensureGlobalMetaRwMutex();
    if (rwm !is null) {
        try {
            synchronized (rwm.reader) {
                return g_global_meta[slotIdx];
            }
        } catch (Throwable) {}
    }
    return g_global_meta[slotIdx];
}

void markGlobalMetaInDb(int slotIdx, bool val = true) nothrow {
    if (slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) return;
    auto rwm = ensureGlobalMetaRwMutex();
    if (rwm !is null) {
        try {
            synchronized (rwm.writer) {
                g_global_meta[slotIdx].in_db = val;
            }
            return;
        } catch (Throwable) {}
    }
    g_global_meta[slotIdx].in_db = val;
}

// -------------------------------------------------------------------------
// Pass 3: Family-qualified GVL registry.
// Primary key is the canonical "FAMILY.name" (FAMILY upper-cased, name exact case), so
// g.nightlight.isActive and g.thermostat.isActive live in two distinct /dev/shm slots.
// A bare "name" key is ALSO present when it resolves unambiguously:
//   * exactly one family defines that name (case-insensitive), or
//   * several families define it and one of them is GENERAL (GENERAL owns the flat namespace).
// Ambiguous bare names (same name in >= 2 non-GENERAL families) have NO bare key and must be
// addressed as "FAMILY.name" / g.<family>.<name>.
// Both maps are rebuilt from g_global_meta (<= 512 entries) under g_gvl_mutex whenever the
// slot set, a name or a family changes (rebuildGlobalNameIndexLocked).
// -------------------------------------------------------------------------
__gshared int[string] g_name_to_slot;     // "FAMILY.name" and resolvable bare "name" -> slot
__gshared int[string] g_name_to_slot_ci;  // lower-cased versions of the same keys -> slot
__gshared int[string] g_bare_name_count;  // lower-cased bare name -> number of families defining it

string canonicalGlobalKey(string family, string name) nothrow {
    string n;
    try { n = name.strip(); } catch (Exception) { n = name; }
    return normalizeFamilyStr(family) ~ "." ~ n;
}

/// Split "g.fam.var (type)" / "g.fam.var" / "fam.var" / "var" into (family, var). family is "" when not qualified.
void splitGlobalPath(string raw, out string family, out string var) nothrow {
    family = "";
    string clean;
    try { clean = raw.strip(); } catch (Exception) { clean = raw; }
    if (clean.length > 2 && (clean[0 .. 2] == "g." || clean[0 .. 2] == "G.")) {
        clean = clean[2 .. $];
    }
    foreach (i, ch; clean) {
        if (ch == ' ' || ch == '(' || ch == '\t') {
            clean = clean[0 .. i];
            break;
        }
    }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. clean.length) {
        if (clean[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    if (dot > 0 && dot + 1 < cast(ptrdiff_t)clean.length) {
        family = normalizeFamilyStr(clean[0 .. dot]);
        try { var = clean[dot + 1 .. $].strip(); } catch (Exception) { var = clean[dot + 1 .. $]; }
    } else {
        var = clean;
    }
}

/// Normalize `"g.<family>.<tag> (type)"` / `"<family>.<tag>"` -> canonical `"FAMILY.tag"`, or `"tag"` if unqualified.
string normalizeCanonicalGlobalRef(string raw) nothrow {
    string fam, var;
    splitGlobalPath(raw, fam, var);
    if (var.length == 0) return "";
    if (fam.length > 0) return fam ~ "." ~ var;
    return var;
}

/// Must hold g_gvl_mutex.
void rebuildGlobalNameIndexLocked() {
    g_name_to_slot = null;
    g_name_to_slot_ci = null;
    g_bare_name_count = null;
    if (g_mech_shm is null) return;
    uint count = g_mech_shm.header.num_globals;
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
    int[string] bareFirst;
    int[string] bareGeneral;
    for (uint i = 0; i < count; i++) {
        string nm = g_global_meta[i].name;
        if (nm.length == 0) continue;
        string fam = normalizeFamilyStr(g_global_meta[i].family);
        string key = fam ~ "." ~ nm;
        if (key !in g_name_to_slot) g_name_to_slot[key] = cast(int)i;
        string keyLow = key.toLower();
        if (keyLow !in g_name_to_slot_ci) g_name_to_slot_ci[keyLow] = cast(int)i;
        string lb = nm.toLower();
        if (auto c = lb in g_bare_name_count) (*c)++; else g_bare_name_count[lb] = 1;
        if (lb !in bareFirst) bareFirst[lb] = cast(int)i;
        if (fam == "GENERAL" && lb !in bareGeneral) bareGeneral[lb] = cast(int)i;
    }
    for (uint i = 0; i < count; i++) {
        string nm = g_global_meta[i].name;
        if (nm.length == 0) continue;
        string lb = nm.toLower();
        int resolved = -1;
        if (g_bare_name_count[lb] == 1) resolved = bareFirst[lb];
        else if (auto pg = lb in bareGeneral) resolved = *pg;
        if (resolved == cast(int)i) {
            g_name_to_slot[nm] = cast(int)i;
            g_name_to_slot_ci[lb] = cast(int)i;
        }
    }
}

void rebuildGlobalNameIndex() {
    synchronized (g_gvl_mutex) {
        rebuildGlobalNameIndexLocked();
    }
}

/// Must hold g_gvl_mutex. family == "" -> bare-name resolution (unique or GENERAL).
/// family != "" -> exact (family, name); if not found and allowGeneralFallback, a name that
/// lives ONLY in GENERAL is returned (legacy g.<family>.<generalVar> access). A name owned by a
/// different non-GENERAL family is NEVER returned for a qualified lookup.
int findGlobalSlotLocked(string family, string name, bool allowGeneralFallback) {
    string nm = name.strip();
    if (nm.length == 0) return -1;
    string famClean = family.strip();
    if (famClean.length > 0) {
        string key = normalizeFamilyStr(famClean) ~ "." ~ nm;
        if (auto p = key in g_name_to_slot) return *p;
        if (auto p = key.toLower() in g_name_to_slot_ci) return *p;
        if (allowGeneralFallback) {
            string gkey = "GENERAL." ~ nm;
            if (auto p = gkey in g_name_to_slot) return *p;
            if (auto p = gkey.toLower() in g_name_to_slot_ci) return *p;
        }
        return -1;
    }
    if (auto p = nm in g_name_to_slot) return *p;
    if (auto p = nm.toLower() in g_name_to_slot_ci) return *p;
    return -1;
}

__gshared uint g_synced_shm_num_globals = 0;
__gshared uint g_synced_shm_schema_gen  = 0;

struct LiveSidecarSlotSnap {
    string family;
    string name;
    ubyte  var_type;
    ubyte  quality;
    uint   pad1;
    double num_val;
    long   int_val;
    ulong  updated_ns;
    string str_val;
    bool   used;
}

__gshared LiveSidecarSlotSnap[MECH_MAX_GLOBALS] g_live_sidecar_snaps;
__gshared size_t g_live_sidecar_snap_count = 0;

pragma(inline, true)
private long safeCastGvlDoubleToLong(double v) pure nothrow @nogc @safe {
    if (!isFinite(v)) return 0L;
    if (v >= 4.5e18) return 4_500_000_000_000_000_000L;
    if (v <= -4.5e18) return -4_500_000_000_000_000L;
    return cast(long)v;
}

/// True when `(family, name)` is owned exclusively by an external sidecar (`mech-ethercat` / `mech-com`)
/// and must sync strictly SHM -> Studio without Studio overwriting live telemetry to 0.
bool isSidecarTelemetryGlobal(string family, string name) nothrow {
    string fam = normalizeFamilyStr(family);
    if (fam == "COM") return true;
    if (fam != "MOTION") return false;
    string low;
    try { low = name.strip().toLower(); } catch (Exception) { low = name; }
    if (low.length >= 5 && low[0 .. 5] == "ecat.") return true;
    if (low.length < 7 || low[0 .. 4] != "axis") return false;
    ptrdiff_t dot = -1;
    foreach (i; 0 .. low.length) {
        if (low[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)low.length) return false;
    string sfx = low[cast(size_t)(dot + 1) .. $];
    return sfx == "statusword" || sfx == "ready" || sfx == "enabled" ||
           sfx == "fault" || sfx == "targetreached" || sfx == "errorcode" ||
           sfx == "actualpos" || sfx == "actualvel" || sfx == "dinmask" ||
           sfx == "in1" || sfx == "in2" || sfx == "in3" || sfx == "in4" ||
           sfx == "in5" || sfx == "in6" || sfx == "out1" || sfx == "out2";
}

private __gshared MechShmLayout* g_live_sidecar_snap_shm = null;

private void captureLiveSidecarTelemetryLocked() nothrow {
    if (g_mech_shm is null) return;
    if (g_live_sidecar_snap_shm !is g_mech_shm) {
        g_live_sidecar_snap_count = 0;
        g_live_sidecar_snap_shm   = g_mech_shm;
    }
    if (g_mech_shm.header.magic != MECH_SHM_MAGIC || g_mech_shm.header.version_ != SHM_GVL_VERSION) {
        g_live_sidecar_snap_count = 0;
        return;
    }
    ulong nowNs = monotonicNs();
    uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
    if (count == 0) {
        g_live_sidecar_snap_count = 0;
        return;
    }
    if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
    char[240] sbuf;
    for (uint i = 0; i < count; i++) {
        const(ShmVarSlot)* slot = &g_mech_shm.globals[i];
        string sn = readFixedStr(slot.name);
        if (sn.length == 0) continue;
        string sf = normalizeFamilyStr(readFixedStr(slot.family));
        if (!isSidecarTelemetryGlobal(sf, sn)) continue;
        ulong upd = slot.updated_ns;
        if (upd == 0 || (nowNs > upd && (nowNs - upd) > 2_500_000_000UL)) continue;
        double nv = 0.0;
        long iv = 0;
        shmReadSlotSnapshot(slot, nv, iv, sbuf);
        string sv = "";
        try { sv = fromStringz(sbuf.ptr).idup; } catch (Exception) {}

        bool updatedExisting = false;
        for (size_t k = 0; k < g_live_sidecar_snap_count; k++) {
            if (!g_live_sidecar_snaps[k].used &&
                g_live_sidecar_snaps[k].family == sf &&
                g_live_sidecar_snaps[k].name == sn) {
                g_live_sidecar_snaps[k].var_type   = slot.var_type;
                g_live_sidecar_snaps[k].quality    = slot.quality;
                g_live_sidecar_snaps[k].pad1       = shmReadSlotAuxU32(slot);
                g_live_sidecar_snaps[k].num_val    = nv;
                g_live_sidecar_snaps[k].int_val    = iv;
                g_live_sidecar_snaps[k].updated_ns = upd;
                g_live_sidecar_snaps[k].str_val    = sv;
                updatedExisting = true;
                break;
            }
        }
        if (!updatedExisting && g_live_sidecar_snap_count < g_live_sidecar_snaps.length) {
            g_live_sidecar_snaps[g_live_sidecar_snap_count++] = LiveSidecarSlotSnap(
                sf, sn, slot.var_type, slot.quality, shmReadSlotAuxU32(slot), nv, iv, upd, sv, false
            );
        }
    }
}

private bool tryConsumeLiveSidecarSnapshot(string fam, string name, out LiveSidecarSlotSnap outSnap) nothrow {
    if (g_live_sidecar_snap_shm !is g_mech_shm) return false;
    ulong nowNs = monotonicNs();
    for (size_t k = 0; k < g_live_sidecar_snap_count; k++) {
        if (g_live_sidecar_snaps[k].used) continue;
        if (g_live_sidecar_snaps[k].family == fam && g_live_sidecar_snaps[k].name == name) {
            g_live_sidecar_snaps[k].used = true;
            if (nowNs > g_live_sidecar_snaps[k].updated_ns &&
                (nowNs - g_live_sidecar_snaps[k].updated_ns) > 2_500_000_000UL) {
                return false;
            }
            outSnap = g_live_sidecar_snaps[k];
            return true;
        }
    }
    return false;
}

/// Adopt any SHM slots created directly by peer sidecars (`mech-ethercat`, `mech-com`, `mech-historian`)
/// into `g_global_meta` + `g_name_to_slot` without duplicating slots. Must hold `g_gvl_mutex`.
void syncExternalShmSlotsLocked() {
    if (g_mech_shm is null) return;
    if (g_mech_shm.header.magic != MECH_SHM_MAGIC || g_mech_shm.header.version_ != SHM_GVL_VERSION) return;
    uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
    uint curGen = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);

    bool anyAdopted = false;
    auto rwm = ensureGlobalMetaRwMutex();
    for (uint i = 0; i < count; i++) {
        const(ShmVarSlot)* slot = &g_mech_shm.globals[i];
        string sn = readFixedStr(slot.name);
        if (sn.length == 0) continue;
        string sf = normalizeFamilyStr(readFixedStr(slot.family));
        if (g_global_meta[i].name == sn && normalizeFamilyStr(g_global_meta[i].family) == sf) {
            continue;
        }
        string vtStr = varTypeCodeToStr(slot.var_type);
        string acc   = slot.read_only != 0 ? "read_only" : "read_write";
        char[240] sbuf;
        double dummyN = 0.0;
        long dummyI = 0;
        shmReadSlotSnapshot(slot, dummyN, dummyI, sbuf);
        string curVal = fromStringz(sbuf.ptr).idup;
        auto adoptedMeta = GlobalExtraMeta(
            sn,
            vtStr,
            g_global_meta[i].description,
            g_global_meta[i].initial_value.length ? g_global_meta[i].initial_value : curVal,
            g_global_meta[i].updated_at.length ? g_global_meta[i].updated_at : nowTimeStr(),
            g_global_meta[i].stale_timeout_ms,
            false,
            curVal,
            sf,
            atomicLoad!(MemoryOrder.acq)(slot.forced) != 0,
            "",
            g_global_meta[i].in_db,
            acc,
            false,
            "",
            g_global_meta[i].writer_owner.length ? g_global_meta[i].writer_owner : "ANY",
            g_global_meta[i].bob_exposure.length ? normalizeGlobalBobExposure(g_global_meta[i].bob_exposure) : "EXCLUDED",
            g_global_meta[i].bob_exposure.length ? clampGlobalBobMinTier(g_global_meta[i].bob_min_tier) : 1
        );
        if (rwm !is null) {
            synchronized (rwm.writer) {
                g_global_meta[i] = adoptedMeta;
            }
        } else {
            g_global_meta[i] = adoptedMeta;
        }
        anyAdopted = true;
    }
    if (anyAdopted) {
        rebuildGlobalNameIndexLocked();
    }
    g_synced_shm_num_globals = count;
    g_synced_shm_schema_gen  = curGen;
}

void syncExternalShmSlots() {
    if (g_mech_shm is null) return;
    uint curN = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
    uint curG = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
    if (curN == g_synced_shm_num_globals && curG == g_synced_shm_schema_gen) return;
    synchronized (g_gvl_mutex) {
        syncExternalShmSlotsLocked();
    }
}

/// Strict (family, name) lookup without the GENERAL fallback.
int getGlobalSlotIndexStrict(string family, string name) {
    synchronized (g_gvl_mutex) {
        syncExternalShmSlotsLocked();
        return findGlobalSlotLocked(family.length ? family : "GENERAL", name, false);
    }
}

/// True if ANY family defines this bare name (case-insensitive).
bool globalNameExistsInAnyFamily(string name) {
    synchronized (g_gvl_mutex) {
        return (name.strip().toLower() in g_bare_name_count) !is null;
    }
}

/// True if the bare name exists but cannot be resolved without a family qualifier.
bool isAmbiguousBareGlobalName(string name) {
    synchronized (g_gvl_mutex) {
        string lb = name.strip().toLower();
        if ((lb in g_bare_name_count) is null) return false;
        return (lb in g_name_to_slot_ci) is null;
    }
}

/// Move one global (keeping its slot index) to another family. Returns false on conflict.
bool moveGlobalToFamily(string fromFamily, string name, string toFamily) {
    synchronized (g_gvl_mutex) {
        int idx = findGlobalSlotLocked(fromFamily, name, false);
        if (idx < 0) return false;
        string target = normalizeFamilyStr(toFamily);
        int clash = findGlobalSlotLocked(target, name, false);
        if (clash >= 0 && clash != idx) return false;
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                g_global_meta[idx].family = target;
            }
        } else {
            g_global_meta[idx].family = target;
        }
        if (g_mech_shm !is null) {
            auto slot = &g_mech_shm.globals[idx];
            shmBeginSlotWrite(slot);
            shmCopyFixedStr(slot.family, target);
            shmEndSlotWrite(slot);
            atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        }
        rebuildGlobalNameIndexLocked();
        return true;
    }
}

/// Relabel every global of oldFamily to newFamily (family rename/delete). Globals whose name
/// already exists in newFamily are left where they are. Returns number moved.
int relabelGlobalFamily(string oldFamily, string newFamily) {
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return 0;
        string from = normalizeFamilyStr(oldFamily);
        string to = normalizeFamilyStr(newFamily);
        if (from == to) return 0;
        int moved = 0;
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        auto rwm = ensureGlobalMetaRwMutex();
        for (uint i = 0; i < count; i++) {
            if (g_global_meta[i].name.length == 0) continue;
            if (normalizeFamilyStr(g_global_meta[i].family) != from) continue;
            int clash = findGlobalSlotLocked(to, g_global_meta[i].name, false);
            if (clash >= 0 && clash != cast(int)i) continue;
            if (rwm !is null) {
                synchronized (rwm.writer) {
                    g_global_meta[i].family = to;
                }
            } else {
                g_global_meta[i].family = to;
            }
            auto slot = &g_mech_shm.globals[i];
            shmBeginSlotWrite(slot);
            shmCopyFixedStr(slot.family, to);
            shmEndSlotWrite(slot);
            moved++;
            rebuildGlobalNameIndexLocked();
        }
        if (moved > 0) atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        return moved;
    }
}

struct WatcherRuntime {
    long id;
    string name;
    string var_name;
    string condition; // ON_CHANGE, RISING_EDGE, FALLING_EDGE, ABOVE_THRESHOLD, BELOW_THRESHOLD
    string threshold;
    string target_block;
    bool enabled;
    long trigger_count;
    string last_triggered;
    double last_num;
    string last_str;
    bool initialized;
    bool dirty;
}

__gshared WatcherRuntime[] g_watchers;

struct LogEntry {
    long id;
    string timestamp;
    string level;
    string source;
    string message;
    bool synced;
}

__gshared LogEntry[] g_logs;
__gshared long g_next_log_id = 1;

struct FlightFrame {
    string timestamp;
    ulong monotonic_ns;
    double[string] num_snapshot;
    string[string] str_snapshot;
}

__gshared FlightFrame[150] g_flight_ring;
__gshared size_t g_flight_head = 0;
__gshared size_t g_flight_count = 0;

struct FlightRecording {
    long id;
    string timestamp;
    string fault_source;
    string fault_message;
    JSONValue snapshot_json;
    bool synced;
}

__gshared FlightRecording[] g_flight_recordings;
__gshared long g_next_flight_id = 1;

// Callback hook invoked when a watcher triggers a block
alias WatcherDispatchFn = void function(string blockName, string triggerReason);
__gshared WatcherDispatchFn g_watcher_dispatch_fn = null;

struct PendingWatcherTrigger {
    string block_name;
    string reason;
}

enum size_t WATCHER_RING_CAP = 256;
__gshared PendingWatcherTrigger[WATCHER_RING_CAP] g_watcher_ring;
__gshared size_t g_watcher_head = 0;
__gshared size_t g_watcher_tail = 0;
__gshared size_t g_watcher_count = 0;
__gshared Mutex g_watcher_q_mutex;
__gshared Condition g_watcher_q_cond;
__gshared bool g_watcher_worker_started = false;

void startWatcherWorkerOnce() nothrow {
    try {
        if (g_watcher_q_mutex is null) {
            g_watcher_q_mutex = new Mutex();
        }
        if (g_watcher_q_cond is null) {
            g_watcher_q_cond = new Condition(g_watcher_q_mutex);
        }
        synchronized (g_watcher_q_mutex) {
            if (g_watcher_worker_started) return;
            g_watcher_worker_started = true;
            auto wt = new Thread(function () {
                for (;;) {
                    PendingWatcherTrigger item;
                    bool hasItem = false;
                    try {
                        synchronized (g_watcher_q_mutex) {
                            while (g_watcher_count == 0) {
                                g_watcher_q_cond.wait();
                            }
                            item = g_watcher_ring[g_watcher_head];
                            g_watcher_ring[g_watcher_head] = PendingWatcherTrigger.init;
                            g_watcher_head = (g_watcher_head + 1) % WATCHER_RING_CAP;
                            g_watcher_count--;
                            hasItem = true;
                        }
                    } catch (Throwable) {}
                    if (hasItem && g_watcher_dispatch_fn !is null) {
                        try {
                            g_watcher_dispatch_fn(item.block_name, item.reason);
                        } catch (Throwable) {}
                    }
                }
            }, cast(size_t)(512 * 1024));
            wt.isDaemon = true;
            wt.start();
        }
    } catch (Throwable) {}
}

void enqueueWatcherTrigger(string blockName, string reason) nothrow {
    if (blockName.length == 0) return;
    startWatcherWorkerOnce();
    if (g_watcher_q_mutex is null || g_watcher_q_cond is null) return;
    try {
        synchronized (g_watcher_q_mutex) {
            if (g_watcher_count >= WATCHER_RING_CAP) {
                // Bounded ring: drop oldest rather than stalling real-time scan thread
                g_watcher_ring[g_watcher_head] = PendingWatcherTrigger.init;
                g_watcher_head = (g_watcher_head + 1) % WATCHER_RING_CAP;
                g_watcher_count--;
            }
            g_watcher_ring[g_watcher_tail] = PendingWatcherTrigger(blockName, reason);
            g_watcher_tail = (g_watcher_tail + 1) % WATCHER_RING_CAP;
            g_watcher_count++;
            g_watcher_q_cond.notify();
        }
    } catch (Throwable) {}
}

/// Retained as a lightweight wake-up no-op for legacy callers; actual dispatch runs on the persistent daemon worker.
void drainPendingWatcherTriggers() nothrow {
    if (g_watcher_q_mutex !is null && g_watcher_q_cond !is null) {
        try {
            synchronized (g_watcher_q_mutex) {
                if (g_watcher_count > 0) g_watcher_q_cond.notify();
            }
        } catch (Throwable) {}
    }
}

/// Audit Pass 2: druntime never pthread_join()s or pthread_detach()es a Thread that simply
/// returns (ThreadBase.~this skips detach once the thread unregistered itself), so every
/// short-lived Thread leaked its full pthread stack mapping (8 MB VA + ~28 kB RSS).
/// Measured in stress tests: +8.2 MB VmSize / +28 kB VmRSS per HTTP request, linear, unbounded.
/// Every short-lived / restartable thread must call this first thing in its body.
/// (Never join() a thread that called this.)
void detachCurrentThread() nothrow @nogc {
    import core.sys.posix.pthread : pthread_detach, pthread_self;
    pthread_detach(pthread_self());
}

ulong monotonicNs() nothrow @nogc {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
}

__gshared char[8][86400] g_day_time_strs;
__gshared bool g_day_time_strs_init = false;

void initDayTimeStrs() nothrow @nogc {
    if (g_day_time_strs_init) return;
    for (int s = 0; s < 86400; s++) {
        int hh = s / 3600;
        int mm = (s % 3600) / 60;
        int ss = s % 60;
        g_day_time_strs[s][0] = cast(char)('0' + (hh / 10));
        g_day_time_strs[s][1] = cast(char)('0' + (hh % 10));
        g_day_time_strs[s][2] = ':';
        g_day_time_strs[s][3] = cast(char)('0' + (mm / 10));
        g_day_time_strs[s][4] = cast(char)('0' + (mm % 10));
        g_day_time_strs[s][5] = ':';
        g_day_time_strs[s][6] = cast(char)('0' + (ss / 10));
        g_day_time_strs[s][7] = cast(char)('0' + (ss % 10));
    }
    g_day_time_strs_init = true;
}

static time_t tls_last_time_sec = 0;
static string tls_last_time_str = "00:00:00";

string nowTimeStr() nothrow @nogc {
    time_t now = core.sys.posix.time.time(null);
    if (now == tls_last_time_sec && tls_last_time_str.length == 8) {
        return tls_last_time_str;
    }
    if (!g_day_time_strs_init) {
        initDayTimeStrs();
    }
    tm lt;
    if (localtime_r(&now, &lt) !is null) {
        int secOfDay = lt.tm_hour * 3600 + lt.tm_min * 60 + lt.tm_sec;
        if (secOfDay >= 0 && secOfDay < 86400) {
            tls_last_time_sec = now;
            tls_last_time_str = cast(string)(g_day_time_strs[secOfDay][0 .. 8]);
            return tls_last_time_str;
        }
    }
    return "00:00:00";
}

void copyStrToFixed(size_t N)(ref char[N] dest, const(char)[] src) nothrow @nogc {
    memset(dest.ptr, 0, N);
    if (src.length == 0) return;
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    memcpy(dest.ptr, src.ptr, n);
    dest[n] = 0;
}

string readFixedStr(size_t N)(const ref char[N] src) nothrow {
    size_t len = 0;
    while (len < N && src[len] != 0) len++;
    if (len == 0) return "";
    return src[0 .. len].idup;
}

size_t normalizeTimeToBuf(const(char)[] raw, ref char[16] outBuf) nothrow @nogc {
    size_t start = 0;
    size_t end = raw.length;
    while (start < end && (raw[start] == ' ' || raw[start] == '\t' || raw[start] == '\r' || raw[start] == '\n')) start++;
    while (end > start && (raw[end - 1] == ' ' || raw[end - 1] == '\t' || raw[end - 1] == '\r' || raw[end - 1] == '\n')) end--;
    const(char)[] s = raw[start .. end];
    if (s.length < 3 || s.length > 12) return 0;

    ptrdiff_t c1 = -1;
    ptrdiff_t c2 = -1;
    for (size_t i = 0; i < s.length; i++) {
        char ch = s[i];
        if (ch == ':') {
            if (c1 < 0) c1 = cast(ptrdiff_t)i;
            else if (c2 < 0) c2 = cast(ptrdiff_t)i;
            else return 0;
        } else if (ch < '0' || ch > '9') {
            return 0;
        }
    }
    if (c1 <= 0 || c1 + 1 >= cast(ptrdiff_t)s.length) return 0;

    int hh = 0;
    for (ptrdiff_t i = 0; i < c1; i++) hh = hh * 10 + (s[i] - '0');
    if (hh < 0 || hh > 23) return 0;

    ptrdiff_t mEnd = (c2 > c1) ? c2 : cast(ptrdiff_t)s.length;
    if (mEnd <= c1 + 1) return 0;
    int mm = 0;
    for (ptrdiff_t i = c1 + 1; i < mEnd; i++) mm = mm * 10 + (s[i] - '0');
    if (mm < 0 || mm > 59) return 0;

    if (c2 > c1) {
        if (c2 + 1 >= cast(ptrdiff_t)s.length) return 0;
        int ss = 0;
        for (ptrdiff_t i = c2 + 1; i < cast(ptrdiff_t)s.length; i++) ss = ss * 10 + (s[i] - '0');
        if (ss < 0 || ss > 59) return 0;
        int n = snprintf(outBuf.ptr, outBuf.length, "%02d:%02d:%02d", hh, mm, ss);
        return n > 0 ? cast(size_t)n : 0;
    } else {
        int n = snprintf(outBuf.ptr, outBuf.length, "%02d:%02d", hh, mm);
        return n > 0 ? cast(size_t)n : 0;
    }
}

string normalizeTimeStr(string raw) nothrow {
    string s;
    try { s = raw.strip(); } catch (Exception) { s = raw; }
    if (s.length == 0 || s == "0" || s == "0.0") return "08:00";
    char[16] buf = 0;
    size_t n = normalizeTimeToBuf(s, buf);
    if (n > 0) return buf[0 .. n].idup;
    return s;
}

string todayIsoDateStr() nothrow {
    time_t now = core.sys.posix.time.time(null);
    tm lt;
    localtime_r(&now, &lt);
    char[16] buf = 0;
    int n = snprintf(buf.ptr, buf.length, "%04d-%02d-%02d", lt.tm_year + 1900, lt.tm_mon + 1, lt.tm_mday);
    if (n > 0) return buf[0 .. cast(size_t)n].idup;
    return "2026-11-05";
}

ubyte parseVarTypeCode(string vt) nothrow {
    string low;
    try { low = vt.strip().toLower(); } catch (Exception) { return GVL_TYPE_FLOAT; }
    if (low == "int" || low == "integer" || low == "long") return GVL_TYPE_INT;
    if (low == "bool" || low == "boolean") return GVL_TYPE_BOOL;
    if (low == "str" || low == "string" || low == "text" || low == "time" || low == "date" || low == "json" || low == "lookup" || low == "array" || low == "dataframe" || low == "list" || low == "dict" || low == "secret") return GVL_TYPE_STR;
    return GVL_TYPE_FLOAT;
}

string normalizeVarTypeStr(string vt) nothrow {
    string low;
    try { low = vt.strip().toLower(); } catch (Exception) { return "float"; }
    if (low == "int" || low == "integer" || low == "long") return "int";
    if (low == "bool" || low == "boolean") return "bool";
    if (low == "time") return "time";
    if (low == "date") return "date";
    if (low == "lookup") return "lookup";
    if (low == "array" || low == "list") return "array";
    if (low == "dataframe") return "dataframe";
    if (low == "json" || low == "dict") return "json";
    if (low == "str" || low == "string" || low == "text" || low == "secret") return "str";
    return "float";
}

string varTypeCodeToStr(ubyte code) nothrow {
    switch (code) {
        case GVL_TYPE_INT:  return "int";
        case GVL_TYPE_BOOL: return "bool";
        case GVL_TYPE_STR:  return "str";
        default:            return "float";
    }
}

string normalizeFamilyStr(string fam) nothrow {
    string clean;
    try { clean = fam.strip().toUpper(); } catch (Exception) { clean = ""; }
    return clean.length > 0 ? clean : "GENERAL";
}

version (AArch64) {
    enum int MECH_O_NOFOLLOW = 0x8000;
} else version (ARM) {
    enum int MECH_O_NOFOLLOW = 0x8000;
} else {
    enum int MECH_O_NOFOLLOW = 0x20000;
}

__gshared string g_mech_build_dir = "/dev/shm/mech_build";
__gshared string g_shm_path_override = "";
__gshared string g_hal_cache_dir = "";
@property string MECH_BUILD_DIR() nothrow @nogc { return g_mech_build_dir; }
string resolveHalCacheDir() nothrow {
    return g_hal_cache_dir.length > 0 ? g_hal_cache_dir : "hal_cache";
}

private bool verifyAndLockDir0700(string dirPath) {
    import std.file : mkdirRecurse;
    import std.path : dirName;
    if (dirPath.length == 0) return false;
    auto cPath = dirPath.toStringz();
    stat_t st;
    if (lstat(cPath, &st) != 0) {
        string parent = dirName(dirPath);
        if (parent.length > 0 && parent != "." && parent != "/") {
            try { mkdirRecurse(parent); } catch (Exception) {}
        }
        mkdir(cPath, 0x1C0);
        if (lstat(cPath, &st) != 0) return false;
    }
    if (S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) return false;
    if (st.st_uid != geteuid()) return false;
    if ((st.st_mode & 0x1FF) != 0x1C0) {
        if (chmod(cPath, 0x1C0) != 0) return false;
    }
    return true;
}

/// Enforces `0700` mode and `geteuid()` ownership on the `.so` scratch directory
/// before compiling or `dlopen()`-ing Function Blocks / HAL modules (`R1-SEC-04`).
/// Automatically isolates to `/dev/shm/mech_build_<uid>` if `/dev/shm/mech_build`
/// is owned by another local user.
string ensureSecureMechBuildDir() {
    string target = g_mech_build_dir.length > 0 ? g_mech_build_dir : "/dev/shm/mech_build";
    if (verifyAndLockDir0700(target)) {
        g_mech_build_dir = target;
        return target;
    }
    if (target == "/dev/shm/mech_build") {
        string perUid = format("/dev/shm/mech_build_%u", cast(uint)geteuid());
        if (verifyAndLockDir0700(perUid)) {
            g_mech_build_dir = perUid;
            return perUid;
        }
    }
    throw new Exception("Unsafe MECH_BUILD_DIR ownership or symlink detected: " ~ target);
}

bool initShmGvl(bool reset = false) {
    initDayTimeStrs();
    if (g_gvl_mutex is null) {
        g_gvl_mutex = newPiMutex();
    }
    ensureGlobalMetaRwMutex();
    import std.process : environment;
    string envShm = "";
    try { envShm = environment.get("MECH_SHM_PATH", "").strip(); } catch (Exception) {}
    if (envShm.length == 0 && g_shm_path_override.length > 0) {
        envShm = g_shm_path_override;
    }
    string primaryPath = envShm.length > 0 ? envShm : "/dev/shm/mech_gvl";
    string[2] candidates = [
        primaryPath,
        format("/dev/shm/mech_gvl_%u", cast(uint)geteuid())
    ];

    // Snapshot monotonic schema_gen and live sidecar telemetry from any existing valid backplane
    // BEFORE unmapping — NEVER memset or ftruncate an existing mapped /dev/shm/mech_gvl inode in place!
    uint nextSchemaGen = 1;
    g_live_sidecar_snap_count = 0;
    if (g_mech_shm !is null) {
        if (g_mech_shm.header.magic == MECH_SHM_MAGIC && g_mech_shm.header.version_ == SHM_GVL_VERSION) {
            captureLiveSidecarTelemetryLocked();
            nextSchemaGen = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.schema_gen) + 1U;
            if (nextSchemaGen == 0) nextSchemaGen = 1;
        }
        if (g_shm_is_heap) {
            import core.stdc.stdlib : free;
            free(g_mech_shm);
            g_shm_is_heap = false;
        } else {
            munmap(g_mech_shm, MECH_SHM_TOTAL_BYTES);
            if (g_shm_fd >= 0) close(g_shm_fd);
        }
        g_mech_shm = null;
        g_shm_fd = -1;
    } else {
        foreach (cand; candidates) {
            if (cand.length == 0) continue;
            int prevFd = open(cand.toStringz(), O_RDONLY | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW);
            if (prevFd >= 0) {
                stat_t pst;
                if (fstat(prevFd, &pst) == 0 && S_ISREG(pst.st_mode) && pst.st_size >= cast(typeof(pst.st_size))MECH_SHM_TOTAL_BYTES) {
                    void* prevPtr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ, MAP_SHARED, prevFd, 0);
                    if (prevPtr !is MAP_FAILED && prevPtr !is null) {
                        auto prevShm = cast(MechShmLayout*)prevPtr;
                        if (shmValidateAttach(prevPtr, cast(size_t)pst.st_size, false) == ShmReadStatus.ok) {
                            g_mech_shm = prevShm;
                            captureLiveSidecarTelemetryLocked();
                            nextSchemaGen = atomicLoad!(MemoryOrder.acq)(prevShm.header.schema_gen) + 1U;
                            if (nextSchemaGen == 0) nextSchemaGen = 1;
                            g_mech_shm = null;
                        }
                        munmap(prevPtr, MECH_SHM_TOTAL_BYTES);
                    }
                }
                close(prevFd);
                break;
            }
            if (envShm.length > 0) break;
        }
    }

    // Create fresh temporary inode (<cand>.tmp.<pid>.<ns>), ftruncate, mmap, populate, release-fence,
    // stamp MECH_SHM_MAGIC, and atomically rename() onto <cand> so sidecars never observe zeroed headers or SIGBUS.
    foreach (cand; candidates) {
        if (cand.length == 0) continue;
        string tmpPath = format("%s.tmp.%u.%u", cand, cast(uint)getpid(), cast(ulong)monotonicNs());
        unlink(tmpPath.toStringz());
        int tmpFd = open(tmpPath.toStringz(), O_CREAT | O_EXCL | O_RDWR | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0x1B4); // 0664
        if (tmpFd >= 0) {
            fcntl(tmpFd, F_SETFD, FD_CLOEXEC);
            fchmod(tmpFd, 0x1B4);
            {
                import core.sys.posix.grp : getgrnam;
                auto gr = getgrnam("mech");
                if (gr !is null) {
                    fchown(tmpFd, geteuid(), gr.gr_gid);
                }
            }
            if (ftruncate(tmpFd, MECH_SHM_TOTAL_BYTES) == 0) {
                void* ptr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, tmpFd, 0);
                if (ptr !is MAP_FAILED && ptr !is null) {
                    auto newShm = cast(MechShmLayout*)ptr;
                    memset(newShm, 0, MECH_SHM_TOTAL_BYTES);
                    {
                        import core.stdc.errno : errno;
                        errno = 0;
                        const int shmLockRc = mlock(newShm, MECH_SHM_TOTAL_BYTES);
                        const int shmLockErr = (shmLockRc == 0) ? 0 : errno;
                        auto cb = g_on_shm_mlock_result_cb;
                        if (cb !is null) cb(shmLockRc, shmLockErr);
                    }
                    for (size_t sci = 0; sci < MECH_SCOPE_CHANNELS; ++sci) {
                        newShm.mech_scope.slot_indices[sci] = -1;
                    }
                    newShm.mech_scope.armed           = 1U;
                    newShm.mech_scope.trigger_mode    = SCOPE_TRIG_FREE_RUN;
                    newShm.mech_scope.pre_trigger_pct = 50U;
                    newShm.mech_scope.decimate        = 1U;
                    atomicStore!(MemoryOrder.rel)(newShm.header.num_globals, 0U);
                    atomicStore!(MemoryOrder.rel)(newShm.header.schema_gen, nextSchemaGen);
                    newShm.header.engine_heartbeat_ns = monotonicNs();
                    shmStampHeaderMetadata(&newShm.header);

                    if (rename(tmpPath.toStringz(), cand.toStringz()) == 0) {
                        g_shm_fd = tmpFd;
                        g_mech_shm = newShm;
                        g_shm_is_heap = false;
                        break;
                    }
                    munmap(ptr, MECH_SHM_TOTAL_BYTES);
                }
            }
            close(tmpFd);
            unlink(tmpPath.toStringz());
        }
        if (envShm.length > 0) break;
    }

    if (g_mech_shm is null) {
        // Fallback heap allocation if /dev/shm is unavailable
        import core.stdc.stdlib : calloc;
        g_mech_shm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
        if (g_mech_shm !is null) {
            g_shm_is_heap = true;
            for (size_t sci = 0; sci < MECH_SCOPE_CHANNELS; ++sci) {
                g_mech_shm.mech_scope.slot_indices[sci] = -1;
            }
            g_mech_shm.mech_scope.armed           = 1U;
            g_mech_shm.mech_scope.trigger_mode    = SCOPE_TRIG_FREE_RUN;
            g_mech_shm.mech_scope.pre_trigger_pct = 50U;
            g_mech_shm.mech_scope.decimate        = 1U;
            atomicStore!(MemoryOrder.rel)(g_mech_shm.header.num_globals, 0U);
            atomicStore!(MemoryOrder.rel)(g_mech_shm.header.schema_gen, nextSchemaGen);
            g_mech_shm.header.engine_heartbeat_ns = monotonicNs();
            shmStampHeaderMetadata(&g_mech_shm.header);
        }
    }
    if (g_mech_shm is null) return false;

    g_synced_shm_num_globals = 0;
    g_synced_shm_schema_gen  = nextSchemaGen;
    if (g_on_shm_schema_compacted_cb !is null) g_on_shm_schema_compacted_cb();
    startWatcherWorkerOnce();
    return true;
}

void resetShmGlobals() {
    bumpSdkScanResetGen();
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return;
        captureLiveSidecarTelemetryLocked();
        uint prevCount = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
        if (prevCount > MECH_MAX_GLOBALS) prevCount = cast(uint)MECH_MAX_GLOBALS;
        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.header.num_globals, 0U);
        atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        for (uint z = 0; z < prevCount; ++z) {
            zeroShmSlotPayload(&g_mech_shm.globals[z]);
        }
        uint newGen = atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        g_synced_shm_num_globals = 0;
        g_synced_shm_schema_gen  = newGen;
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                for (size_t i = 0; i < MECH_MAX_GLOBALS; i++) {
                    g_global_meta[i] = GlobalExtraMeta.init;
                }
            }
        } else {
            for (size_t i = 0; i < MECH_MAX_GLOBALS; i++) {
                g_global_meta[i] = GlobalExtraMeta.init;
            }
        }
        rebuildGlobalNameIndexLocked();
    }
    if (g_on_shm_schema_compacted_cb !is null) g_on_shm_schema_compacted_cb();
}

/// Register a new global or update an existing one.
///
/// Pass 3: identity is (family, name). With a non-empty `family` the lookup is strict to that
/// family, so the same short name in another family gets its OWN slot. With an empty `family`
/// the bare-name resolution rules apply (unique name, else the GENERAL one); if nothing
/// resolves, a new GENERAL global is created.
int registerOrUpdateGlobal(
    string name,
    string varType,
    string valueStr,
    int persistent,
    string description,
    string updatedAt,
    string initialValue,
    int staleTimeoutMs,
    bool markDirty = false,
    bool isNewForDb = false,
    string family = "",
    string accessScope = "",
    string writerOwner = "",
    string bobExposure = "",
    int bobMinTier = -1
) {
    string cleanName = name.strip();
    if (cleanName.length == 0) return -1;
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return -1;
        syncExternalShmSlotsLocked();
        string famIn = family.strip();
        int idx = findGlobalSlotLocked(famIn, cleanName, false);
        bool structural = false;
        bool isNewSlot = false;
        if (idx >= 0) {
            bool exactHit = g_global_meta[idx].name == cleanName;
            if (!exactHit) {
                // Case-insensitive hit inside the same family
                if (isNewForDb && g_global_meta[idx].name.length > 0) {
                    return idx;
                }
                string existingVt = g_global_meta[idx].var_type_str;
                string incomingVt = normalizeVarTypeStr(varType);
                if (existingVt.length > 0 && existingVt != "int" && incomingVt == "int" && (valueStr.strip() == "0" || description.indexOf("Auto-registered") >= 0)) {
                    return idx;
                }
                structural = true; // name case changes
                atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
            }
        } else {
            if (g_mech_shm.header.num_globals >= MECH_MAX_GLOBALS) return -1;
            idx = cast(int)g_mech_shm.header.num_globals;
            auto rwmInit = ensureGlobalMetaRwMutex();
            if (rwmInit !is null) {
                synchronized (rwmInit.writer) {
                    g_global_meta[idx] = GlobalExtraMeta.init;
                }
            } else {
                g_global_meta[idx] = GlobalExtraMeta.init;
            }
            isNewSlot = true;
            structural = true;
        }

        string prevPersisted = g_global_meta[idx].last_persisted_val;
        string prevFamily = g_global_meta[idx].family;
        bool prevForced = g_global_meta[idx].forced;
        string prevForcedVal = g_global_meta[idx].forced_value;
        bool prevHasPreForce = g_global_meta[idx].has_pre_force_value;
        string prevPreForceVal = g_global_meta[idx].pre_force_value;
        bool prevInDb = g_global_meta[idx].in_db;
        string prevAccessScope = g_global_meta[idx].access_scope;
        string prevWriterOwner = g_global_meta[idx].writer_owner;
        string prevBobExp = isNewSlot ? "EXCLUDED" : normalizeGlobalBobExposure(g_global_meta[idx].bob_exposure);
        int prevBobTier = isNewSlot ? 1 : clampGlobalBobMinTier(g_global_meta[idx].bob_min_tier);
        string resolvedFamily = famIn.length > 0
            ? normalizeFamilyStr(famIn)
            : normalizeFamilyStr(prevFamily);
        string resolvedAccessScope = accessScope.strip().length > 0
            ? normalizeAccessScope(accessScope)
            : normalizeAccessScope(prevAccessScope);
        string resolvedWriterOwner = writerOwner.strip().length > 0
            ? normalizeWriterOwnerStr(writerOwner)
            : normalizeWriterOwnerStr(prevWriterOwner);
        string resolvedBobExp = bobExposure.strip().length > 0
            ? normalizeGlobalBobExposure(bobExposure)
            : prevBobExp;
        int resolvedBobTier = bobMinTier >= 0
            ? clampGlobalBobMinTier(bobMinTier)
            : prevBobTier;
        if (normalizeFamilyStr(prevFamily) != resolvedFamily) structural = true;

        ubyte vt = parseVarTypeCode(varType);
        string normVtStr = normalizeVarTypeStr(varType);
        auto slot = &g_mech_shm.globals[idx];
        if (!isNewForDb && prevForced && prevForcedVal.length > 0) {
            valueStr = prevForcedVal;
        }

        // Parse valueStr ahead of acquiring the per-slot writer lock so string/float formatting
        // does not extend the odd-seq window.
        string vClean = valueStr.strip();
        if (normVtStr == "time") {
            vClean = normalizeTimeStr(vClean);
            string initClean = initialValue.strip();
            initialValue = normalizeTimeStr(initClean.length ? initClean : vClean);
        } else if (normVtStr == "date") {
            if (vClean.length == 0 || vClean == "0" || vClean == "0.0") {
                vClean = todayIsoDateStr();
            }
            string initClean = initialValue.strip();
            if (initClean.length == 0 || initClean == "0" || initClean == "0.0") {
                initialValue = vClean;
            }
        }

        bool isSidecarTele = isSidecarTelemetryGlobal(resolvedFamily, cleanName);
        LiveSidecarSlotSnap liveSnap;
        bool hasCapturedSnap = isSidecarTele && tryConsumeLiveSidecarSnapshot(resolvedFamily, cleanName, liveSnap);
        ulong regNowNs = monotonicNs();
        bool keepExistingLiveSidecar = isSidecarTele && !isNewSlot &&
            slot.updated_ns > 0 && (regNowNs <= slot.updated_ns + 2_500_000_000UL);

        shmBeginSlotWrite(slot);
        copyStrToFixed(slot.name, cleanName);
        shmCopyFixedStr(slot.family, resolvedFamily);
        slot.var_type = vt;
        slot.is_time_str = (normVtStr == "time") ? 1 : 0;
        slot.read_only = (resolvedAccessScope == "read_only" || isSidecarTele) ? 1 : 0;
        slot.persistent = persistent ? 1 : 0;
        atomicStore!(MemoryOrder.rel)(slot.forced, prevForced ? cast(ubyte)1 : cast(ubyte)0);

        if (keepExistingLiveSidecar && !prevForced) {
            /* Preserve live sidecar telemetry already in SHM — NEVER overwrite to 0! */
        } else if (hasCapturedSnap && !prevForced) {
            slot.quality    = liveSnap.quality;
            atomicStore!(MemoryOrder.rel)(slot.aux_u32, liveSnap.pad1);
            slot.num_val    = liveSnap.num_val;
            slot.int_val    = liveSnap.int_val;
            slot.updated_ns = liveSnap.updated_ns;
            copyStrToFixed(slot.str_val, liveSnap.str_val);
        } else {
            slot.quality = GVL_QUALITY_GOOD;
            if (markDirty) slot.dirty = 1;
            slot.updated_ns = isSidecarTele ? 0UL : regNowNs;

            if (vt == GVL_TYPE_BOOL) {
                string low = vClean.toLower();
                bool b = (low == "true" || low == "1" || low == "on" || low == "yes");
                slot.int_val = b ? 1 : 0;
                slot.num_val = b ? 1.0 : 0.0;
                copyStrToFixed(slot.str_val, b ? "true" : "false");
            } else if (vt == GVL_TYPE_INT) {
                long iv = 0;
                try {
                    iv = vClean.to!long;
                } catch (Exception) {
                    try { iv = safeCastGvlDoubleToLong(vClean.to!double); } catch (Exception) { iv = 0; }
                }
                slot.int_val = iv;
                slot.num_val = cast(double)iv;
                char[64] buf;
                snprintf(buf.ptr, buf.length, "%lld", cast(long)iv);
                copyStrToFixed(slot.str_val, fromStringz(buf.ptr));
            } else if (vt == GVL_TYPE_FLOAT) {
                double dv = 0.0;
                bool badFloat = false;
                try {
                    dv = vClean.to!double;
                } catch (Exception) {
                    dv = 0.0;
                    badFloat = (vClean.length > 0);
                }
                if (!isFinite(dv)) {
                    dv = 0.0;
                    badFloat = true;
                }
                slot.num_val = dv;
                slot.int_val = safeCastGvlDoubleToLong(dv);
                if (badFloat) slot.quality = GVL_QUALITY_FAULT;
                char[64] buf;
                snprintf(buf.ptr, buf.length, "%.15g", dv);
                copyStrToFixed(slot.str_val, fromStringz(buf.ptr));
            } else {
                copyStrToFixed(slot.str_val, vClean);
                double dv = 0.0;
                try { dv = vClean.to!double; } catch (Exception) { dv = 0.0; }
                if (!isFinite(dv)) dv = 0.0;
                slot.num_val = dv;
                slot.int_val = safeCastGvlDoubleToLong(dv);
            }
        }
        string curSlotStr = readFixedStr(slot.str_val);
        shmEndSlotWrite(slot);

        auto nextMeta = GlobalExtraMeta(
            cleanName,
            normVtStr,
            description,
            initialValue,
            updatedAt.length ? updatedAt : nowTimeStr(),
            staleTimeoutMs,
            isNewForDb,
            markDirty ? prevPersisted : curSlotStr,
            resolvedFamily,
            prevForced,
            prevForced ? curSlotStr : "",
            prevInDb,
            resolvedAccessScope,
            prevForced ? prevHasPreForce : false,
            prevForced ? prevPreForceVal : "",
            resolvedWriterOwner,
            resolvedBobExp,
            resolvedBobTier
        );
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                g_global_meta[idx] = nextMeta;
            }
        } else {
            g_global_meta[idx] = nextMeta;
        }

        if (isNewSlot) {
            atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.header.num_globals, cast(uint)(idx + 1));
            atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        }
        if (structural) rebuildGlobalNameIndexLocked();
        return idx;
    }
}

/// Rename a global in place (slot index unchanged). Pass 3: optional family scope.
bool renameGlobalInShm(string oldName, string newName, string family = "") {
    string cleanOld = oldName.strip();
    string cleanNew = newName.strip();
    if (cleanOld.length == 0 || cleanNew.length == 0) return false;
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return false;
        int idx = findGlobalSlotLocked(family, cleanOld, false);
        if (idx < 0 || idx >= cast(int)g_mech_shm.header.num_globals) return false;
        int clash = findGlobalSlotLocked(normalizeFamilyStr(g_global_meta[idx].family), cleanNew, false);
        if (clash >= 0 && clash != idx) return false;
        auto slot = &g_mech_shm.globals[idx];
        shmBeginSlotWrite(slot);
        copyStrToFixed(slot.name, cleanNew);
        shmEndSlotWrite(slot);
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                g_global_meta[idx].name = cleanNew;
            }
        } else {
            g_global_meta[idx].name = cleanNew;
        }
        atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        rebuildGlobalNameIndexLocked();
        return true;
    }
}

/// Copy payload fields from `src` into `dst` under per-slot seqlock write protection without
/// copying `src.write_lock` or `src.seq` (prevents stuck write_lock or odd seq during compaction).
private void copyShmSlotPayload(ShmVarSlot* dst, const(ShmVarSlot)* src) nothrow @nogc {
    double nv = 0.0;
    long iv = 0;
    char[240] sv = 0;
    shmReadSlotSnapshot(src, nv, iv, sv);
    uint srcPad1 = 0U;
    ulong srcUpd = 0UL;
    ubyte srcQual = 0;
    for (uint sp = 0; sp < 16U; ++sp) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(src.seq);
        if ((s1 & 1U) != 0U) continue;
        srcPad1 = atomicLoad!(MemoryOrder.acq)(src.aux_u32);
        srcUpd  = volatileLoad(cast(ulong*)&src.updated_ns);
        srcQual = volatileLoad(cast(ubyte*)&src.quality);
        atomicFence!(MemoryOrder.acq)();
        if (atomicLoad!(MemoryOrder.acq)(src.seq) == s1) break;
    }
    shmBeginSlotWrite(dst);
    memcpy(dst.name.ptr, src.name.ptr, dst.name.length);
    memcpy(dst.family.ptr, src.family.ptr, dst.family.length);
    dst.var_type = src.var_type;
    dst.dirty = src.dirty;
    dst.quality = srcQual;
    dst.persistent = src.persistent;
    dst.is_time_str = src.is_time_str;
    dst.read_only = src.read_only;
    atomicStore!(MemoryOrder.rel)(dst.aux_u32, srcPad1);
    atomicStore!(MemoryOrder.rel)(dst.forced, atomicLoad!(MemoryOrder.acq)(src.forced));
    dst.num_val = nv;
    dst.int_val = iv;
    dst.updated_ns = srcUpd;
    memcpy(dst.str_val.ptr, sv.ptr, dst.str_val.length);
    shmEndSlotWrite(dst);
}

private void zeroShmSlotPayload(ShmVarSlot* dst) nothrow @nogc {
    shmBeginSlotWrite(dst);
    memset(dst.name.ptr, 0, dst.name.length);
    memset(dst.family.ptr, 0, dst.family.length);
    dst.var_type = 0;
    dst.dirty = 0;
    dst.quality = 0;
    dst.persistent = 0;
    dst.is_time_str = 0;
    dst.read_only = 0;
    atomicStore!(MemoryOrder.rel)(dst.aux_u32, 0U);
    atomicStore!(MemoryOrder.rel)(dst.forced, cast(ubyte)0);
    dst.num_val = 0.0;
    dst.int_val = 0;
    dst.updated_ns = 0;
    memset(dst.str_val.ptr, 0, dst.str_val.length);
    shmEndSlotWrite(dst);
}

struct GlobalKeyPair {
    string family;
    string name;
}

/// True if `(family, name)` is a protected internal system telemetry tag in GENERAL (`sys_*` or `loop_ticks`).
bool isReservedSystemGlobal(string family, string name) nothrow {
    string fam = normalizeFamilyStr(family);
    if (fam != "GENERAL") return false;
    string low;
    try { low = name.strip().toLower(); } catch (Exception) { low = name; }
    if (low.length == 0) return false;
    return (low.length >= 4 && low[0 .. 4] == "sys_") || low == "loop_ticks";
}

/// Delete a global and compact the slot table. Pass 3: optional family scope; "FAM.name" accepted.
bool deleteGlobalFromShm(string name, string family = "") {
    string famQ = family;
    string varQ;
    string famParsed;
    splitGlobalPath(name, famParsed, varQ);
    if (famQ.strip().length == 0) famQ = famParsed;
    if (varQ.length == 0) return false;
    GlobalKeyPair[1] one;
    one[0] = GlobalKeyPair(famQ, varQ);
    return bulkDeleteGlobalsFromShm(one[]) > 0;
}

/// Atomically remove multiple globals from `/dev/shm/mech_gvl` in a single O(N) compaction pass,
/// preserving live values, quality flags, and forced states on all surviving slots.
int bulkDeleteGlobalsFromShm(const(GlobalKeyPair)[] targets) {
    if (targets.length == 0) return 0;
    int dropCount = 0;
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return 0;
        uint count = g_mech_shm.header.num_globals;
        if (count == 0) return 0;
        if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;

        bool[MECH_MAX_GLOBALS] dropMask = false;
        foreach (ref t; targets) {
            string famQ = t.family;
            string varQ;
            string famParsed;
            splitGlobalPath(t.name, famParsed, varQ);
            if (famQ.strip().length == 0) famQ = famParsed;
            if (varQ.length == 0) continue;
            int idx = findGlobalSlotLocked(famQ, varQ, false);
            if (idx >= 0 && idx < cast(int)count && !dropMask[idx]) {
                dropMask[idx] = true;
                dropCount++;
            }
        }
        if (dropCount == 0) return 0;

        uint writeIdx = 0;
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                for (uint readIdx = 0; readIdx < count; readIdx++) {
                    if (dropMask[readIdx]) continue;
                    if (writeIdx != readIdx) {
                        copyShmSlotPayload(&g_mech_shm.globals[writeIdx], &g_mech_shm.globals[readIdx]);
                        g_global_meta[writeIdx] = g_global_meta[readIdx];
                    }
                    writeIdx++;
                }
                for (uint z = writeIdx; z < count; z++) {
                    zeroShmSlotPayload(&g_mech_shm.globals[z]);
                    g_global_meta[z] = GlobalExtraMeta.init;
                }
            }
        } else {
            for (uint readIdx = 0; readIdx < count; readIdx++) {
                if (dropMask[readIdx]) continue;
                if (writeIdx != readIdx) {
                    copyShmSlotPayload(&g_mech_shm.globals[writeIdx], &g_mech_shm.globals[readIdx]);
                    g_global_meta[writeIdx] = g_global_meta[readIdx];
                }
                writeIdx++;
            }
            for (uint z = writeIdx; z < count; z++) {
                zeroShmSlotPayload(&g_mech_shm.globals[z]);
                g_global_meta[z] = GlobalExtraMeta.init;
            }
        }
        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.header.num_globals, writeIdx);
        atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        rebuildGlobalNameIndexLocked();
    }
    if (g_on_shm_schema_compacted_cb !is null) g_on_shm_schema_compacted_cb();
    return dropCount;
}

/// Resolve "name", "family.name" or "g.family.name" to a slot index (-1 if unknown/ambiguous).
int getGlobalSlotIndex(string name) {
    string fam;
    string var;
    splitGlobalPath(name, fam, var);
    if (var.length == 0) return -1;
    synchronized (g_gvl_mutex) {
        syncExternalShmSlotsLocked();
        return findGlobalSlotLocked(fam, var, true);
    }
}


private void writeUnforcedSlotStringValue(int idx, string vt, string valStr) {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    if (vt == "float") {
        double d = 0.0;
        try { d = to!double(valStr.strip()); } catch (Exception) {}
        mech_gvl_set_float_slot(idx, d);
    } else if (vt == "int") {
        long l = 0;
        try { l = to!long(valStr.strip()); } catch (Exception) {
            try { l = cast(long)to!double(valStr.strip()); } catch (Exception) {}
        }
        mech_gvl_set_int_slot(idx, l);
    } else if (vt == "bool") {
        string s = valStr.strip().toLower();
        int b = (s == "1" || s == "true" || s == "on" || s == "yes") ? 1 : 0;
        mech_gvl_set_bool_slot(idx, b);
    } else {
        mech_gvl_set_str_slot(idx, valStr.toStringz(), valStr.length);
    }
}

bool setGlobalForceState(string name, bool forced, string valStr, bool hasVal) {
    if (g_mech_shm is null) return false;
    int idx = getGlobalSlotIndex(name);
    if (idx < 0) return false;
    synchronized (g_gvl_mutex) {
        auto rwm = ensureGlobalMetaRwMutex();
        string vt;
        bool wasForced = false;
        bool prevHasPre = false;
        string prevPreVal = "";
        char[240] preBuf = 0;
        shmReadSlotStr(&g_mech_shm.globals[idx], preBuf.ptr, preBuf.length);
        string curBeforeStr = readFixedStr(preBuf);

        if (rwm !is null) {
            synchronized (rwm.writer) {
                wasForced = g_global_meta[idx].forced;
                prevHasPre = g_global_meta[idx].has_pre_force_value;
                prevPreVal = g_global_meta[idx].pre_force_value;
                g_global_meta[idx].forced = false;
                vt = g_global_meta[idx].var_type_str;
            }
        } else {
            wasForced = g_global_meta[idx].forced;
            prevHasPre = g_global_meta[idx].has_pre_force_value;
            prevPreVal = g_global_meta[idx].pre_force_value;
            g_global_meta[idx].forced = false;
            vt = g_global_meta[idx].var_type_str;
        }
        atomicStore!(MemoryOrder.rel)(g_mech_shm.globals[idx].forced, cast(ubyte)0);

        bool nextHasPre = false;
        string nextPreVal = "";
        if (forced) {
            nextHasPre = wasForced ? prevHasPre : true;
            nextPreVal = wasForced ? prevPreVal : curBeforeStr;
            if (hasVal) {
                writeUnforcedSlotStringValue(idx, vt, valStr);
            }
        } else {
            if (hasVal) {
                writeUnforcedSlotStringValue(idx, vt, valStr);
            } else if (wasForced && prevHasPre) {
                writeUnforcedSlotStringValue(idx, vt, prevPreVal);
            }
        }
        atomicStore!(MemoryOrder.rel)(g_mech_shm.globals[idx].forced, forced ? cast(ubyte)1 : cast(ubyte)0);
        char[240] snapBuf = 0;
        shmReadSlotStr(&g_mech_shm.globals[idx], snapBuf.ptr, snapBuf.length);
        string curStr = readFixedStr(snapBuf);
        string ts = nowTimeStr();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                g_global_meta[idx].forced = forced;
                g_global_meta[idx].forced_value = forced ? curStr : "";
                g_global_meta[idx].has_pre_force_value = nextHasPre;
                g_global_meta[idx].pre_force_value = nextPreVal;
                g_global_meta[idx].updated_at = ts;
            }
        } else {
            g_global_meta[idx].forced = forced;
            g_global_meta[idx].forced_value = forced ? curStr : "";
            g_global_meta[idx].has_pre_force_value = nextHasPre;
            g_global_meta[idx].pre_force_value = nextPreVal;
            g_global_meta[idx].updated_at = ts;
        }
    }
    return true;
}

int forcedGlobalsCount() nothrow @nogc {
    if (g_mech_shm is null) return 0;
    uint num = g_mech_shm.header.num_globals;
    if (num > MECH_MAX_GLOBALS) num = cast(uint)MECH_MAX_GLOBALS;
    int cnt = 0;
    for (uint i = 0; i < num; i++) {
        if (atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[i].forced) != 0) {
            cnt++;
        }
    }
    return cnt;
}

int unforceAllGlobals() {
    int cleared = 0;
    synchronized (g_gvl_mutex) {
        struct PendingRestore { int idx; string vt; string valStr; }
        PendingRestore[] restores;
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                for (size_t i = 0; i < MECH_MAX_GLOBALS; i++) {
                    bool shmWasForced = false;
                    if (g_mech_shm !is null) {
                        shmWasForced = atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[i].forced) != 0;
                        atomicStore!(MemoryOrder.rel)(g_mech_shm.globals[i].forced, cast(ubyte)0);
                    }
                    if (g_global_meta[i].forced || shmWasForced) {
                        if (g_global_meta[i].has_pre_force_value) {
                            restores ~= PendingRestore(cast(int)i, g_global_meta[i].var_type_str, g_global_meta[i].pre_force_value);
                        }
                        g_global_meta[i].forced = false;
                        g_global_meta[i].forced_value = "";
                        g_global_meta[i].has_pre_force_value = false;
                        g_global_meta[i].pre_force_value = "";
                        cleared++;
                    }
                }
            }
        } else {
            for (size_t i = 0; i < MECH_MAX_GLOBALS; i++) {
                bool shmWasForced = false;
                if (g_mech_shm !is null) {
                    shmWasForced = atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[i].forced) != 0;
                    atomicStore!(MemoryOrder.rel)(g_mech_shm.globals[i].forced, cast(ubyte)0);
                }
                if (g_global_meta[i].forced || shmWasForced) {
                    if (g_global_meta[i].has_pre_force_value) {
                        restores ~= PendingRestore(cast(int)i, g_global_meta[i].var_type_str, g_global_meta[i].pre_force_value);
                    }
                    g_global_meta[i].forced = false;
                    g_global_meta[i].forced_value = "";
                    g_global_meta[i].has_pre_force_value = false;
                    g_global_meta[i].pre_force_value = "";
                    cleared++;
                }
            }
        }
        foreach (ref pr; restores) {
            writeUnforcedSlotStringValue(pr.idx, pr.vt, pr.valStr);
        }
    }
    return cleared;
}

void evaluateWatchersForSlot(int idx, double oldNum, double newNum) {
    if (idx < 0 || idx >= MECH_MAX_GLOBALS || g_mech_shm is null) return;
    if (g_watchers.length == 0) return;

    auto meta = getGlobalMetaSnapshot(idx);
    string vname = meta.name;
    if (vname.length == 0) return;
    string vLow = vname.toLower();
    string qualLow = canonicalGlobalKey(meta.family, vname).toLower();

    PendingWatcherTrigger[16] firedLocal;
    size_t firedCount = 0;

    synchronized (g_gvl_mutex) {
        if (g_watchers.length == 0) return;
        foreach (ref w; g_watchers) {
            if (!w.enabled) continue;
            // Pass 3: watcher may reference "name" (bare, only if it resolves to THIS slot) or "FAMILY.name"
            string wLow = w.var_name.strip().toLower();
            if (wLow.length > 2 && wLow[0 .. 2] == "g.") wLow = wLow[2 .. $];
            if (wLow != qualLow) {
                if (wLow != vLow) continue;
                auto pb = vLow in g_name_to_slot_ci;
                if (pb is null || *pb != idx) continue;
            }

            if (!w.initialized) {
                w.last_num = oldNum;
                w.initialized = true;
            }

            double thresh = 0.0;
            try { thresh = w.threshold.strip().to!double; } catch (Exception) { thresh = 0.0; }

            bool fired = false;
            string cond = w.condition.toUpper();
            if (cond == "ON_CHANGE") {
                fired = fabs(newNum - w.last_num) > 1e-9;
            } else if (cond == "RISING_EDGE") {
                double edge = w.threshold.strip().length ? thresh : 0.5;
                fired = (w.last_num < edge && newNum >= edge);
            } else if (cond == "FALLING_EDGE") {
                double edge = w.threshold.strip().length ? thresh : 0.5;
                fired = (w.last_num >= edge && newNum < edge);
            } else if (cond == "ABOVE_THRESHOLD" || cond == "ABOVE" || cond == ">") {
                fired = (w.last_num <= thresh && newNum > thresh);
            } else if (cond == "BELOW_THRESHOLD" || cond == "BELOW" || cond == "<") {
                fired = (w.last_num >= thresh && newNum < thresh);
            }

            w.last_num = newNum;
            if (fired) {
                w.trigger_count++;
                w.last_triggered = nowTimeStr();
                w.dirty = true;
                if (w.target_block.length > 0 && w.target_block.toUpper() != "NONE" && firedCount < firedLocal.length) {
                    firedLocal[firedCount++] = PendingWatcherTrigger(
                        w.target_block,
                        format("Watcher '%s' (%s on g.%s = %g)", w.name, cond, vname, newNum)
                    );
                }
            }
        }
    }

    for (size_t i = 0; i < firedCount; i++) {
        enqueueWatcherTrigger(firedLocal[i].block_name, firedLocal[i].reason);
    }
}

// =========================================================================
// FAST EXTERN(C) SLOT & NAME ACCESSORS FOR COMPILED BLOCKS (mech_sdk)
// =========================================================================

export extern(C) MechShmLayout* mech_get_shm_ptr() nothrow @nogc {
    return g_mech_shm;
}

export extern(C) uint mech_sdk_get_reset_gen() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_sdk_scan_reset_gen);
}

export extern(C) ulong mech_sdk_get_scan_ns() nothrow @nogc {
    ulong ovr = atomicLoad!(MemoryOrder.acq)(g_sdk_override_scan_ns);
    if (ovr != 0UL) return ovr;
    return monotonicNs();
}

__gshared shared(bool) g_shm_dead_writer_fault_latched = false;
__gshared shared(int)  g_shm_dead_writer_fault_slot    = -1;

bool isShmDeadWriterFaultLatched() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_shm_dead_writer_fault_latched);
}

void clearShmDeadWriterFaultLatch() nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_latched, false);
    atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_slot, -1);
}

void latchShmDeadWriterAndSafeZeroNogc(int slotIdx) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_slot, slotIdx);
    const bool wasLatched = atomicLoad!(MemoryOrder.acq)(g_shm_dead_writer_fault_latched);
    atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_latched, true);
    if (g_mech_shm !is null) {
        if (slotIdx >= 0 && slotIdx < cast(int)MECH_MAX_GLOBALS) {
            shmFenceDeadWriterSlot(&g_mech_shm.globals[slotIdx], monotonicNs());
        }
        memset(g_mech_shm.header.do_state.ptr, 0, g_mech_shm.header.do_state.sizeof);
        for (size_t i = 0; i < g_mech_shm.header.ao_val.length; ++i) {
            shmVolatileStoreDouble(&g_mech_shm.header.ao_val[i], 0.0);
        }
        atomicFence!(MemoryOrder.rel)();
    }
    if (!wasLatched) {
        auto emgCb = g_on_shm_emergency_safe_zero_nogc_cb;
        if (emgCb !is null) emgCb();
    }
}

/// Evaluate whether `shm.header.engine_heartbeat_ns` or a writer slot heartbeat has stalled past `maxSilenceNs`.
bool checkShmWriterWatchdog(MechShmLayout* shm, ulong nowNs, ulong maxSilenceNs) nothrow {
    if (shm is null || maxSilenceNs == 0UL) return true;
    const ulong hbNs = volatileLoad(cast(ulong*)&shm.header.engine_heartbeat_ns);
    if (hbNs != 0UL && nowNs > hbNs && (nowNs - hbNs) > maxSilenceNs) {
        atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_latched, true);
        memset(shm.header.do_state.ptr, 0, shm.header.do_state.sizeof);
        for (size_t i = 0; i < shm.header.ao_val.length; ++i) {
            shmVolatileStoreDouble(&shm.header.ao_val[i], 0.0);
        }
        atomicFence!(MemoryOrder.rel)();
        auto rtCb = g_on_shm_rt_safe_zero_reason_nogc_cb;
        if (rtCb !is null) {
            rtCb("SHM_WRITER_HEARTBEAT_STALE");
        } else {
            auto szCb = g_on_shm_safe_zero_outputs_cb;
            if (szCb !is null) szCb("SHM_WRITER_HEARTBEAT_STALE");
        }
        return false;
    }
    return true;
}

export extern(C) double mech_gvl_get_float_slot(int idx) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    double v = 0.0;
    const ShmReadStatus st = shmReadSlotFloatEx(&g_mech_shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return 0.0;
    }
    return (st == ShmReadStatus.ok) ? v : 0.0;
}

export extern(C) void mech_gvl_set_float_slot_with_quality(int idx, double val, ubyte quality) nothrow {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    bool badFloat = !isFinite(val);
    if (badFloat) val = 0.0;
    ubyte finalQ = badFloat ? GVL_QUALITY_FAULT : quality;
    shmBeginSlotWrite(slot);
    double oldVal = slot.num_val;
    slot.num_val = val;
    slot.int_val = safeCastGvlDoubleToLong(val);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.15g", val);
    slot.updated_ns = monotonicNs();
    slot.quality = finalQ;
    slot.dirty = 1;
    shmEndSlotWrite(slot);
    if (finalQ == GVL_QUALITY_GOOD && g_watchers.length > 0 && fabs(val - oldVal) > 1e-9) {
        try { evaluateWatchersForSlot(idx, oldVal, val); } catch (Throwable) {}
    }
}

export extern(C) void mech_gvl_set_float_slot(int idx, double val) nothrow {
    mech_gvl_set_float_slot_with_quality(idx, val, GVL_QUALITY_GOOD);
}

export extern(C) long mech_gvl_get_int_slot(int idx) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    long v = 0;
    const ShmReadStatus st = shmReadSlotIntEx(&g_mech_shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return 0;
    }
    return (st == ShmReadStatus.ok) ? v : 0;
}

export extern(C) void mech_gvl_set_int_slot_with_quality(int idx, long val, ubyte quality) nothrow {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    shmBeginSlotWrite(slot);
    long oldInt = slot.int_val;
    double oldVal = slot.num_val;
    slot.int_val = val;
    slot.num_val = cast(double)val;
    snprintf(slot.str_val.ptr, slot.str_val.length, "%lld", cast(long)val);
    slot.updated_ns = monotonicNs();
    slot.quality = quality;
    slot.dirty = 1;
    shmEndSlotWrite(slot);
    if (quality == GVL_QUALITY_GOOD && g_watchers.length > 0 && (oldInt != val || fabs(cast(double)val - oldVal) > 1e-9)) {
        try { evaluateWatchersForSlot(idx, oldVal, cast(double)val); } catch (Throwable) {}
    }
}

export extern(C) void mech_gvl_set_int_slot(int idx, long val) nothrow {
    mech_gvl_set_int_slot_with_quality(idx, val, GVL_QUALITY_GOOD);
}

export extern(C) int mech_gvl_get_bool_slot(int idx) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    int v = 0;
    const ShmReadStatus st = shmReadSlotBoolEx(&g_mech_shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return 0;
    }
    return (st == ShmReadStatus.ok) ? v : 0;
}

export extern(C) void mech_gvl_set_bool_slot_with_quality(int idx, int val, ubyte quality) nothrow {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    int b = val != 0 ? 1 : 0;
    shmBeginSlotWrite(slot);
    double oldVal = slot.num_val;
    slot.int_val = b;
    slot.num_val = b ? 1.0 : 0.0;
    const(char)* bs = b ? "true" : "false";
    size_t blen = b ? 4 : 5;
    memcpy(slot.str_val.ptr, bs, blen);
    slot.str_val[blen] = 0;
    slot.updated_ns = monotonicNs();
    slot.quality = quality;
    slot.dirty = 1;
    shmEndSlotWrite(slot);
    if (quality == GVL_QUALITY_GOOD && g_watchers.length > 0 && fabs((b ? 1.0 : 0.0) - oldVal) > 1e-9) {
        try { evaluateWatchersForSlot(idx, oldVal, b ? 1.0 : 0.0); } catch (Throwable) {}
    }
}

export extern(C) void mech_gvl_set_bool_slot(int idx, int val) nothrow {
    mech_gvl_set_bool_slot_with_quality(idx, val, GVL_QUALITY_GOOD);
}

static char[240][8] t_str_slot_bufs;
static uint t_str_slot_buf_idx = 0;

export extern(C) const(char)* mech_gvl_get_str_slot(int idx) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return "";
    auto slot = &g_mech_shm.globals[idx];
    char* dst = t_str_slot_bufs[t_str_slot_buf_idx & 7].ptr;
    t_str_slot_buf_idx++;
    const ShmReadStatus st = shmReadSlotStrEx(slot, dst, 240);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        dst[0] = 0;
    }
    return dst;
}

export extern(C) void mech_gvl_set_str_slot(int idx, const(char)* s, size_t len) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    char[16] normTimeBuf = 0;
    const(char)* writePtr = s;
    size_t writeLen = len;
    if (s !is null && len > 0 && slot.is_time_str != 0) {
        size_t tn = normalizeTimeToBuf(s[0 .. len], normTimeBuf);
        if (tn > 0) {
            writePtr = normTimeBuf.ptr;
            writeLen = tn;
        }
    }
    shmBeginSlotWrite(slot);
    size_t n = 0;
    if (writePtr !is null && writeLen > 0) {
        n = writeLen < (slot.str_val.length - 1) ? writeLen : (slot.str_val.length - 1);
        memcpy(slot.str_val.ptr, writePtr, n);
    }
    slot.str_val[n] = 0;
    slot.updated_ns = monotonicNs();
    slot.quality = GVL_QUALITY_GOOD;
    slot.dirty = 1;
    shmEndSlotWrite(slot);
}

/// C-ABI by-name lookup used by the by-name SDK accessors and HAL mirror globals.
/// Pass 3 + Seqlock v2: reads embedded `ShmVarSlot.family` directly from `/dev/shm/mech_gvl`
/// with zero `g_global_meta` slice data races.
int findSlotBySlice(const(char)[] q) nothrow @nogc {
    return shmFindSlotBySlice(g_mech_shm, q);
}

int findSlotByNameC(const(char)* namePtr) nothrow @nogc {
    if (g_mech_shm is null || namePtr is null) return -1;
    size_t qlen = strlen(namePtr);
    if (qlen == 0 || qlen >= 160) return -1;
    return findSlotBySlice(namePtr[0 .. qlen]);
}

export extern(C) int mech_gvl_find_slot(const(char)* name) nothrow @nogc {
    return findSlotByNameC(name);
}

export extern(C) uint mech_axis_tx_begin(int modeSlotIdx) nothrow @nogc {
    import runtime.rt_sync : beginShmAxisCommandTx;
    return beginShmAxisCommandTx(g_mech_shm, modeSlotIdx);
}

export extern(C) void mech_axis_tx_commit(int modeSlotIdx, uint oddToken) nothrow @nogc {
    import runtime.rt_sync : commitShmAxisCommandTx;
    commitShmAxisCommandTx(g_mech_shm, modeSlotIdx, oddToken);
}

/// Auto-register helper for the by-name setters: honours "FAMILY.name".
private int autoRegisterByName(const(char)* name, string varType, string valStr) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string fam;
        string var;
        splitGlobalPath(fromStringz(name).idup, fam, var);
        if (var.length == 0) return -1;
        return registerOrUpdateGlobal(var, varType, valStr, 1, "", nowTimeStr(), valStr, 0, true, true, fam);
    } catch (Throwable) {
        return -1;
    }
}

export extern(C) double mech_gvl_get_float(const(char)* name) nothrow @nogc {
    int idx = findSlotByNameC(name);
    return idx >= 0 ? mech_gvl_get_float_slot(idx) : 0.0;
}

export extern(C) void mech_gvl_set_float(const(char)* name, double val) nothrow {
    int idx = findSlotByNameC(name);
    if (idx < 0 && name !is null) {
        string initStr = "0";
        try { if (isFinite(val)) initStr = val.to!string; } catch (Throwable) {}
        try { idx = autoRegisterByName(name, "float", initStr); } catch (Throwable) {}
    }
    if (idx >= 0) mech_gvl_set_float_slot(idx, val);
}

export extern(C) long mech_gvl_get_int(const(char)* name) nothrow @nogc {
    int idx = findSlotByNameC(name);
    return idx >= 0 ? mech_gvl_get_int_slot(idx) : 0;
}

export extern(C) void mech_gvl_set_int(const(char)* name, long val) nothrow {
    int idx = findSlotByNameC(name);
    if (idx < 0 && name !is null) {
        try { idx = autoRegisterByName(name, "int", val.to!string); } catch (Throwable) {}
    }
    if (idx >= 0) mech_gvl_set_int_slot(idx, val);
}

export extern(C) int mech_gvl_get_bool(const(char)* name) nothrow @nogc {
    int idx = findSlotByNameC(name);
    return idx >= 0 ? mech_gvl_get_bool_slot(idx) : 0;
}

export extern(C) void mech_gvl_set_bool(const(char)* name, int val) nothrow {
    int idx = findSlotByNameC(name);
    if (idx < 0 && name !is null) {
        idx = autoRegisterByName(name, "bool", val ? "true" : "false");
    }
    if (idx >= 0) mech_gvl_set_bool_slot(idx, val);
}

export extern(C) const(char)* mech_gvl_get_str(const(char)* name) nothrow @nogc {
    int idx = findSlotByNameC(name);
    return idx >= 0 ? mech_gvl_get_str_slot(idx) : "";
}

export extern(C) void mech_gvl_set_str(const(char)* name, const(char)* val) nothrow {
    if (val is null) val = "";
    int idx = findSlotByNameC(name);
    if (idx < 0 && name !is null) {
        try { idx = autoRegisterByName(name, "str", fromStringz(val).idup); } catch (Throwable) {}
    }
    if (idx >= 0) mech_gvl_set_str_slot(idx, val, strlen(val));
}

// =========================================================================
// STALENESS WATCHDOG, LOGS & BLACK-BOX FLIGHT RECORDER
// =========================================================================

private void readSlotQualityAndUpdatedNs(const(ShmVarSlot)* slot, out ubyte qualOut, out ulong updNsOut) nothrow @nogc {
    qualOut  = GVL_QUALITY_STALE;
    updNsOut = 0UL;
    if (slot is null) return;
    for (uint sp = 0; sp < 16U; ++sp) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) continue;
        ubyte q = volatileLoad(cast(ubyte*)&slot.quality);
        ulong u = volatileLoad(cast(ulong*)&slot.updated_ns);
        atomicFence!(MemoryOrder.acq)();
        if (atomicLoad!(MemoryOrder.acq)(slot.seq) == s1) {
            qualOut  = q;
            updNsOut = u;
            return;
        }
    }
    qualOut  = volatileLoad(cast(ubyte*)&slot.quality);
    updNsOut = volatileLoad(cast(ulong*)&slot.updated_ns);
}

void updateGlobalQualities() {
    if (g_mech_shm is null) return;
    ulong nowNs = monotonicNs();
    uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
    bool tripSafeZero = false;
    string tripReason = "";
    for (uint i = 0; i < count; i++) {
        auto slot = &g_mech_shm.globals[i];
        double curVal = 0.0;
        const ShmReadStatus rdSt = shmReadSlotFloatEx(slot, curVal);
        if (rdSt == ShmReadStatus.deadWriterOddSeq) {
            latchShmDeadWriterAndSafeZeroNogc(cast(int)i);
            tripSafeZero = true;
            tripReason = "SHM_DEAD_WRITER_ODD_SEQ";
            continue;
        }
        if (!isFinite(curVal)) {
            shmBeginSlotWrite(slot);
            slot.num_val = 0.0;
            slot.int_val = 0;
            snprintf(slot.str_val.ptr, slot.str_val.length, "0");
            slot.quality = GVL_QUALITY_FAULT;
            shmEndSlotWrite(slot);
            continue;
        }
        ubyte curQ = 0;
        ulong updNs = 0;
        readSlotQualityAndUpdatedNs(slot, curQ, updNs);
        if (curQ == GVL_QUALITY_FAULT) {
            continue;
        }
        int timeoutMs = getGlobalMetaSnapshot(cast(int)i).stale_timeout_ms;
        if (timeoutMs > 0) {
            ulong ageMs = (nowNs > updNs)
                ? (nowNs - updNs) / 1_000_000UL
                : 0;
            ubyte wantQ = (ageMs > cast(ulong)timeoutMs)
                ? GVL_QUALITY_STALE
                : GVL_QUALITY_GOOD;
            if (curQ != wantQ) {
                shmBeginSlotWrite(slot);
                slot.quality = wantQ;
                shmEndSlotWrite(slot);
                if (wantQ == GVL_QUALITY_STALE) {
                    const(char)[] fam = shmFixedCStrSlice(slot.family);
                    if (shmAsciiEqualsCI(fam, "MOTION") || shmAsciiEqualsCI(fam, "AXIS") || shmAsciiEqualsCI(fam, "IO")) {
                        atomicStore!(MemoryOrder.rel)(g_shm_dead_writer_fault_latched, true);
                        tripSafeZero = true;
                        tripReason = "SHM_WRITER_WATCHDOG_STALE";
                    }
                }
            }
        }
        /* When stale_timeout_ms <= 0, NEVER clobber GVL_QUALITY_STALE or GVL_QUALITY_FAULT
         * driven explicitly by HAL fieldbus drivers (MechLink / Mech-Mini / Modbus). */
    }
    if (tripSafeZero) {
        if (g_mech_shm !is null) {
            memset(g_mech_shm.header.do_state.ptr, 0, g_mech_shm.header.do_state.sizeof);
            for (size_t i = 0; i < g_mech_shm.header.ao_val.length; ++i) {
                shmVolatileStoreDouble(&g_mech_shm.header.ao_val[i], 0.0);
            }
            atomicFence!(MemoryOrder.rel)();
        }
        auto szCb = g_on_shm_safe_zero_outputs_cb;
        if (szCb !is null) szCb(tripReason.length ? tripReason : "SHM_WATCHDOG_SAFE_ZERO");
    }
}

bool isGlobalStale(string name) {
    if (g_mech_shm is null) return false;
    string clean = normalizeCanonicalGlobalRef(name);
    if (clean.length == 0) return false;
    int idx = findSlotBySlice(clean);
    if (idx < 0) idx = getGlobalSlotIndex(clean);
    if (idx < 0) return true; // Fail-closed: configured watchdog tag missing from SHM is unhealthy!
    auto slot = &g_mech_shm.globals[idx];
    ubyte curQ = 0;
    ulong updNs = 0;
    readSlotQualityAndUpdatedNs(slot, curQ, updNs);
    if (curQ == GVL_QUALITY_STALE || curQ == GVL_QUALITY_FAULT) return true;
    int timeoutMs = getGlobalMetaSnapshot(idx).stale_timeout_ms;
    if (timeoutMs <= 0) return false;
    ulong nowNs = monotonicNs();
    ulong ageMs = (nowNs > updNs)
        ? (nowNs - updNs) / 1_000_000UL
        : 0;
    bool stale = ageMs > cast(ulong)timeoutMs;
    ubyte wantQ = stale ? GVL_QUALITY_STALE : GVL_QUALITY_GOOD;
    if (curQ != wantQ) {
        shmBeginSlotWrite(slot);
        slot.quality = wantQ;
        shmEndSlotWrite(slot);
    }
    return stale;
}

void addLog(string level, string source, string message) {
    synchronized (g_gvl_mutex) {
        LogEntry e;
        e.id = g_next_log_id++;
        e.timestamp = nowTimeStr();
        e.level = level;
        e.source = source;
        e.message = message;
        e.synced = false;
        g_logs = e ~ g_logs;
        if (g_logs.length > 250) {
            g_logs = g_logs[0 .. 250];
        }
    }
}

void recordFlightTick() {
    if (g_mech_shm is null) return;
    synchronized (g_gvl_mutex) {
        FlightFrame f;
        f.timestamp = nowTimeStr();
        f.monotonic_ns = monotonicNs();
        uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        auto rwm = ensureGlobalMetaRwMutex();
        for (uint i = 0; i < count; i++) {
            string nm;
            string fam;
            if (rwm !is null) {
                synchronized (rwm.reader) {
                    nm = g_global_meta[i].name;
                    fam = g_global_meta[i].family;
                }
            } else {
                nm = g_global_meta[i].name;
                fam = g_global_meta[i].family;
            }
            if (nm.length == 0) continue;
            // Pass 3: same-name globals in different families must not overwrite each other
            if (auto pb = nm in g_name_to_slot) {
                if (*pb != cast(int)i) nm = canonicalGlobalKey(fam, nm);
            } else {
                nm = canonicalGlobalKey(fam, nm);
            }
            double nv = 0.0;
            long iv = 0;
            char[240] sv = 0;
            shmReadSlotSnapshot(&g_mech_shm.globals[i], nv, iv, sv);
            f.num_snapshot[nm] = isFinite(nv) ? nv : 0.0;
            f.str_snapshot[nm] = readFixedStr(sv);
        }
        g_flight_ring[g_flight_head] = f;
        g_flight_head = (g_flight_head + 1) % g_flight_ring.length;
        if (g_flight_count < g_flight_ring.length) g_flight_count++;
    }
}

FlightRecording triggerFlightFreeze(string faultSource, string faultMessage) {
    recordFlightTick();
    synchronized (g_gvl_mutex) {
        FlightRecording rec;
        rec.id = g_next_flight_id++;
        rec.timestamp = nowTimeStr();
        rec.fault_source = faultSource;
        rec.fault_message = faultMessage;

        JSONValue[] framesJson;
        size_t startIdx = (g_flight_head + g_flight_ring.length - g_flight_count) % g_flight_ring.length;
        for (size_t k = 0; k < g_flight_count; k++) {
            size_t idx = (startIdx + k) % g_flight_ring.length;
            auto ff = g_flight_ring[idx];
            JSONValue fj = parseJSON("{}");
            fj["timestamp"] = JSONValue(ff.timestamp);
            JSONValue vals = parseJSON("{}");
            foreach (vn, vv; ff.str_snapshot) {
                vals[vn] = JSONValue(vv);
            }
            fj["globals"] = vals;
            framesJson ~= fj;
        }
        JSONValue snap = parseJSON("{}");
        snap["frame_count"] = JSONValue(cast(long)framesJson.length);
        snap["frames"] = JSONValue(framesJson);
        rec.snapshot_json = snap;
        rec.synced = false;

        g_flight_recordings = rec ~ g_flight_recordings;
        if (g_flight_recordings.length > 25) {
            g_flight_recordings = g_flight_recordings[0 .. 25];
        }
        return rec;
    }
}

int findOrAllocateTaskSlot(string taskName, uint intervalMs, bool enabled) {
    if (g_mech_shm is null) return -1;
    string clean = taskName.strip();
    if (clean.length == 0) return -1;
    synchronized (g_gvl_mutex) {
        for (int i = 0; i < cast(int)MECH_MAX_TASKS; i++) {
            string existing = readFixedStr(g_mech_shm.tasks[i].task_name);
            if (existing == clean) {
                g_mech_shm.tasks[i].interval_ms = intervalMs;
                g_mech_shm.tasks[i].active = enabled ? 1 : 0;
                return i;
            }
        }
        for (int i = 0; i < cast(int)MECH_MAX_TASKS; i++) {
            if (g_mech_shm.tasks[i].task_name[0] == 0) {
                copyStrToFixed(g_mech_shm.tasks[i].task_name, clean);
                g_mech_shm.tasks[i].interval_ms = intervalMs;
                g_mech_shm.tasks[i].active = enabled ? 1 : 0;
                g_mech_shm.tasks[i].status_code = 0;
                return i;
            }
        }
        return -1;
    }
}
