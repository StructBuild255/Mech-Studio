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
import core.stdc.stdio : snprintf;
import core.sync.mutex : Mutex;
import core.sync.rwmutex : ReadWriteMutex;
import core.sync.condition : Condition;
import core.sys.posix.pthread : pthread_mutex_t, pthread_mutexattr_t, pthread_mutexattr_init,
    pthread_mutexattr_destroy, pthread_mutexattr_settype, pthread_mutex_init, pthread_mutex_destroy,
    PTHREAD_MUTEX_RECURSIVE;

private extern(C) int pthread_mutexattr_setprotocol(pthread_mutexattr_t*, int) nothrow @nogc;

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
            pthread_mutex_destroy(hPtr);
            if (pthread_mutex_init(hPtr, &attr) != 0) {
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
import core.atomic : atomicOp, atomicLoad, atomicStore, MemoryOrder;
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

/// Strict (family, name) lookup without the GENERAL fallback.
int getGlobalSlotIndexStrict(string family, string name) {
    synchronized (g_gvl_mutex) {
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
            g_mech_shm.header.schema_gen++;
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
        if (moved > 0) g_mech_shm.header.schema_gen++;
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
            auto wt = new Thread({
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
            });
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
@property string MECH_BUILD_DIR() nothrow @nogc { return g_mech_build_dir; }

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
    string primaryPath = envShm.length > 0 ? envShm : "/dev/shm/mech_gvl";
    string[2] candidates = [
        primaryPath,
        format("/dev/shm/mech_gvl_%u", cast(uint)geteuid())
    ];
    g_shm_fd = -1;
    foreach (cand; candidates) {
        if (cand.length == 0) continue;
        int fd = open(cand.toStringz(), O_CREAT | O_RDWR | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0x180);
        if (fd >= 0) {
            stat_t st;
            if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && (st.st_uid == geteuid() || geteuid() == 0)) {
                g_shm_fd = fd;
                break;
            }
            close(fd);
        }
        if (envShm.length > 0) break;
    }
    if (g_shm_fd >= 0) {
        fcntl(g_shm_fd, F_SETFD, FD_CLOEXEC);
        fchmod(g_shm_fd, 0x180);
        ftruncate(g_shm_fd, MECH_SHM_TOTAL_BYTES);
        void* ptr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, g_shm_fd, 0);
        if (ptr !is MAP_FAILED && ptr !is null) {
            g_mech_shm = cast(MechShmLayout*)ptr;
        }
    }
    if (g_mech_shm is null) {
        // Fallback heap allocation if /dev/shm is unavailable
        import core.stdc.stdlib : calloc;
        g_mech_shm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
    }
    if (g_mech_shm is null) return false;

    // Initialize header cleanly on startup
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen = 1;
    g_mech_shm.header.engine_heartbeat_ns = monotonicNs();
    startWatcherWorkerOnce();
    return true;
}

void resetShmGlobals() {
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return;
        memset(g_mech_shm.globals.ptr, 0, MechGlobalSlot.sizeof * MECH_MAX_GLOBALS);
        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.header.num_globals, 0U);
        g_mech_shm.header.schema_gen++;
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
    string accessScope = ""
) {
    string cleanName = name.strip();
    if (cleanName.length == 0) return -1;
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return -1;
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
                g_mech_shm.header.schema_gen++;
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
        string resolvedFamily = famIn.length > 0
            ? normalizeFamilyStr(famIn)
            : normalizeFamilyStr(prevFamily);
        string resolvedAccessScope = accessScope.strip().length > 0
            ? normalizeAccessScope(accessScope)
            : normalizeAccessScope(prevAccessScope);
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

        shmBeginSlotWrite(slot);
        copyStrToFixed(slot.name, cleanName);
        shmCopyFixedStr(slot.family, resolvedFamily);
        slot.var_type = vt;
        slot.is_time_str = (normVtStr == "time") ? 1 : 0;
        slot.read_only = (resolvedAccessScope == "read_only") ? 1 : 0;
        slot.persistent = persistent ? 1 : 0;
        slot.quality = GVL_QUALITY_GOOD;
        atomicStore!(MemoryOrder.rel)(slot.forced, prevForced ? cast(ubyte)1 : cast(ubyte)0);
        if (markDirty) slot.dirty = 1;
        slot.updated_ns = monotonicNs();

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
                try { iv = cast(long)vClean.to!double; } catch (Exception) { iv = 0; }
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
            slot.int_val = cast(long)dv;
            if (badFloat) slot.quality = GVL_QUALITY_FAULT;
            char[64] buf;
            snprintf(buf.ptr, buf.length, "%g", dv);
            copyStrToFixed(slot.str_val, fromStringz(buf.ptr));
        } else {
            copyStrToFixed(slot.str_val, vClean);
            double dv = 0.0;
            try { dv = vClean.to!double; } catch (Exception) { dv = 0.0; }
            if (!isFinite(dv)) dv = 0.0;
            slot.num_val = dv;
            slot.int_val = cast(long)dv;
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
            prevForced ? prevPreForceVal : ""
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
            g_mech_shm.header.schema_gen++;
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
        g_mech_shm.header.schema_gen++;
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
    shmBeginSlotWrite(dst);
    memcpy(dst.name.ptr, src.name.ptr, dst.name.length);
    memcpy(dst.family.ptr, src.family.ptr, dst.family.length);
    dst.var_type = src.var_type;
    dst.dirty = src.dirty;
    dst.quality = src.quality;
    dst.persistent = src.persistent;
    dst.is_time_str = src.is_time_str;
    dst.read_only = src.read_only;
    atomicStore!(MemoryOrder.rel)(dst.forced, atomicLoad!(MemoryOrder.acq)(src.forced));
    dst.num_val = nv;
    dst.int_val = iv;
    dst.updated_ns = src.updated_ns;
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
    atomicStore!(MemoryOrder.rel)(dst.forced, cast(ubyte)0);
    dst.num_val = 0.0;
    dst.int_val = 0;
    dst.updated_ns = 0;
    memset(dst.str_val.ptr, 0, dst.str_val.length);
    shmEndSlotWrite(dst);
}

/// Delete a global and compact the slot table. Pass 3: optional family scope; "FAM.name" accepted.
bool deleteGlobalFromShm(string name, string family = "") {
    string famQ = family;
    string varQ;
    string famParsed;
    splitGlobalPath(name, famParsed, varQ);
    if (famQ.strip().length == 0) famQ = famParsed;
    if (varQ.length == 0) return false;
    synchronized (g_gvl_mutex) {
        if (g_mech_shm is null) return false;
        int delIdx = findGlobalSlotLocked(famQ, varQ, false);
        if (delIdx < 0 || delIdx >= cast(int)g_mech_shm.header.num_globals) return false;
        uint count = g_mech_shm.header.num_globals;
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) {
            synchronized (rwm.writer) {
                for (uint i = cast(uint)delIdx; i + 1 < count; i++) {
                    copyShmSlotPayload(&g_mech_shm.globals[i], &g_mech_shm.globals[i + 1]);
                    g_global_meta[i] = g_global_meta[i + 1];
                }
                zeroShmSlotPayload(&g_mech_shm.globals[count - 1]);
                g_global_meta[count - 1] = GlobalExtraMeta.init;
            }
        } else {
            for (uint i = cast(uint)delIdx; i + 1 < count; i++) {
                copyShmSlotPayload(&g_mech_shm.globals[i], &g_mech_shm.globals[i + 1]);
                g_global_meta[i] = g_global_meta[i + 1];
            }
            zeroShmSlotPayload(&g_mech_shm.globals[count - 1]);
            g_global_meta[count - 1] = GlobalExtraMeta.init;
        }
        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.header.num_globals, count - 1);
        g_mech_shm.header.schema_gen++;
        rebuildGlobalNameIndexLocked();
        return true;
    }
}

/// Resolve "name", "family.name" or "g.family.name" to a slot index (-1 if unknown/ambiguous).
int getGlobalSlotIndex(string name) {
    string fam;
    string var;
    splitGlobalPath(name, fam, var);
    if (var.length == 0) return -1;
    synchronized (g_gvl_mutex) {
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

export extern(C) double mech_gvl_get_float_slot(int idx) nothrow @nogc {
    if (g_mech_shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    return shmReadSlotFloat(&g_mech_shm.globals[idx]);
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
    slot.int_val = cast(long)val;
    snprintf(slot.str_val.ptr, slot.str_val.length, "%g", val);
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
    return shmReadSlotInt(&g_mech_shm.globals[idx]);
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
    return shmReadSlotBool(&g_mech_shm.globals[idx]);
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
    shmReadSlotStr(slot, dst, 240);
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

void updateGlobalQualities() {
    if (g_mech_shm is null) return;
    ulong nowNs = monotonicNs();
    uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
    for (uint i = 0; i < count; i++) {
        auto slot = &g_mech_shm.globals[i];
        double curVal = shmReadSlotFloat(slot);
        if (!isFinite(curVal)) {
            shmBeginSlotWrite(slot);
            slot.num_val = 0.0;
            slot.int_val = 0;
            snprintf(slot.str_val.ptr, slot.str_val.length, "0");
            slot.quality = GVL_QUALITY_FAULT;
            shmEndSlotWrite(slot);
            continue;
        }
        ubyte curQ = slot.quality;
        if (curQ == GVL_QUALITY_FAULT) {
            continue;
        }
        int timeoutMs = getGlobalMetaSnapshot(cast(int)i).stale_timeout_ms;
        if (timeoutMs > 0) {
            ulong ageMs = (nowNs > slot.updated_ns)
                ? (nowNs - slot.updated_ns) / 1_000_000UL
                : 0;
            ubyte wantQ = (ageMs > cast(ulong)timeoutMs)
                ? GVL_QUALITY_STALE
                : GVL_QUALITY_GOOD;
            if (curQ != wantQ) {
                shmBeginSlotWrite(slot);
                slot.quality = wantQ;
                shmEndSlotWrite(slot);
            }
        }
        /* When stale_timeout_ms <= 0, NEVER clobber GVL_QUALITY_STALE or GVL_QUALITY_FAULT
         * driven explicitly by HAL fieldbus drivers (MechLink / Mech-Mini / Modbus). */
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
    ubyte curQ = slot.quality;
    if (curQ == GVL_QUALITY_STALE || curQ == GVL_QUALITY_FAULT) return true;
    int timeoutMs = getGlobalMetaSnapshot(idx).stale_timeout_ms;
    if (timeoutMs <= 0) return false;
    ulong nowNs = monotonicNs();
    ulong ageMs = (nowNs > slot.updated_ns)
        ? (nowNs - slot.updated_ns) / 1_000_000UL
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
