module runtime.blackbox;

import core.atomic : atomicLoad, atomicStore, atomicFetchAdd, atomicFence, MemoryOrder;
import core.volatile : volatileLoad, volatileStore;
import core.stdc.string : memset, memcpy, strlen;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT;
import core.sys.posix.unistd : close, ftruncate;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, fstat, fchmod;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC, CLOCK_REALTIME;
import std.conv : octal, to;
import std.string : toStringz;
import std.json;

enum string MECH_BLACKBOX_SHM_PATH = "/dev/shm/mech_blackbox";
enum uint MECH_BLACKBOX_MAGIC      = 0x4D424258; // "MBBX"
enum uint MECH_BLACKBOX_VERSION    = 1;
enum size_t MECH_BLACKBOX_BYTES    = 262_144;    // 256 KB
enum size_t MECH_BLACKBOX_SLOTS    = 1020;       // 1024B header + 1020 * 256B = 262,144B
enum int BLACKBOX_O_CLOEXEC        = 0x80000;    // O_CLOEXEC on Linux (x86_64/aarch64/arm)

enum BlackboxEventType : ushort {
    NONE                = 0,
    BOOT_INIT           = 1,
    PLC_STATE_CHANGE    = 2,
    SCAN_JITTER_SPIKE   = 3,
    BLOCK_SIGNAL_TRAP   = 4,
    WATCHDOG_COOP_TRIP  = 5,
    WATCHDOG_EMERG_TRIP = 6,
    HAL_SAFE_OFF        = 7,
    PEER_MESH_STATE     = 8,
    SHUTDOWN_CLEAN      = 9
}

enum BlackboxSeverity : ushort {
    INFO     = 1,
    WARN     = 2,
    FAULT    = 3,
    CRITICAL = 4
}

struct BlackboxEntry {
    shared(uint) seq;        // 0..4   seqlock counter (odd = writer active)
    ushort event_type;       // 4..6   BlackboxEventType
    ushort severity;         // 6..8   BlackboxSeverity
    ulong monotonic_ns;      // 8..16  CLOCK_MONOTONIC ns
    long wall_epoch_ms;      // 16..24 CLOCK_REALTIME epoch ms
    ulong duration_us;       // 24..32 scan/fault duration us
    int task_or_slot_id;     // 32..36 task or slot index (-1 if N/A)
    int sig_or_code;         // 36..40 POSIX signal or status code
    ulong seq_id;            // 40..48 global monotonic ticket
    ubyte[16] _reserved;     // 48..64 pad
    char[64] subject;        // 64..128 null-terminated subject
    char[128] detail;        // 128..256 null-terminated detail
}
static assert(BlackboxEntry.sizeof == 256, "BlackboxEntry must be 256 bytes");
static assert(BlackboxEntry.alignof == 8, "BlackboxEntry must be 8-byte aligned");

struct BlackboxHeader {
    uint magic;                  // 0..4
    uint version_;               // 4..8
    uint slot_capacity;          // 8..12
    shared(uint) restart_count;  // 12..16
    shared(ulong) write_idx;     // 16..24
    shared(ulong) total_events;  // 24..32
    shared(ulong) fault_count;   // 32..40
    long created_epoch_ms;       // 40..48
    long last_boot_epoch_ms;     // 48..56
    ubyte[968] _pad;             // 56..1024
}
static assert(BlackboxHeader.sizeof == 1024, "BlackboxHeader must be 1024 bytes");

struct MechBlackboxImage {
    BlackboxHeader header;
    BlackboxEntry[MECH_BLACKBOX_SLOTS] entries;
}
static assert(MechBlackboxImage.sizeof == MECH_BLACKBOX_BYTES, "MechBlackboxImage must be 256 KB");

__gshared MechBlackboxImage* g_blackbox_img = null;
__gshared string g_blackbox_active_path = MECH_BLACKBOX_SHM_PATH;

pragma(inline, true)
ulong blackboxMonoNs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
    }
    return 0;
}

pragma(inline, true)
long blackboxWallEpochMs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        return cast(long)ts.tv_sec * 1000L + cast(long)(ts.tv_nsec / 1_000_000L);
    }
    return 0;
}

pragma(inline, true)
private void copyFixedStr(size_t N)(ref char[N] dst, const(char)[] src) nothrow @nogc {
    memset(dst.ptr, 0, N);
    if (src.length == 0) return;
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    memcpy(dst.ptr, src.ptr, n);
    dst[n] = '\0';
}

pragma(inline, true)
private string readFixedStr(size_t N)(const ref char[N] buf) {
    size_t len = 0;
    while (len < N && buf[len] != '\0') len++;
    return buf[0 .. len].idup;
}

string blackboxEventTypeName(ushort et) pure nothrow @safe {
    switch (et) {
        case BlackboxEventType.BOOT_INIT:           return "BOOT_INIT";
        case BlackboxEventType.PLC_STATE_CHANGE:    return "PLC_STATE_CHANGE";
        case BlackboxEventType.SCAN_JITTER_SPIKE:   return "SCAN_JITTER_SPIKE";
        case BlackboxEventType.BLOCK_SIGNAL_TRAP:   return "BLOCK_SIGNAL_TRAP";
        case BlackboxEventType.WATCHDOG_COOP_TRIP:  return "WATCHDOG_COOP_TRIP";
        case BlackboxEventType.WATCHDOG_EMERG_TRIP: return "WATCHDOG_EMERG_TRIP";
        case BlackboxEventType.HAL_SAFE_OFF:        return "HAL_SAFE_OFF";
        case BlackboxEventType.PEER_MESH_STATE:     return "PEER_MESH_STATE";
        case BlackboxEventType.SHUTDOWN_CLEAN:      return "SHUTDOWN_CLEAN";
        default:                                    return "UNKNOWN";
    }
}

string blackboxSeverityName(ushort sev) pure nothrow @safe {
    switch (sev) {
        case BlackboxSeverity.INFO:     return "INFO";
        case BlackboxSeverity.WARN:     return "WARN";
        case BlackboxSeverity.FAULT:    return "FAULT";
        case BlackboxSeverity.CRITICAL: return "CRITICAL";
        default:                        return "INFO";
    }
}

bool initBlackboxOnImage(MechBlackboxImage* img, bool resetHistory = false) nothrow @nogc {
    if (img is null) return false;
    long nowMs = blackboxWallEpochMs();
    bool validExisting = (!resetHistory &&
        img.header.magic == MECH_BLACKBOX_MAGIC &&
        img.header.version_ == MECH_BLACKBOX_VERSION &&
        img.header.slot_capacity == MECH_BLACKBOX_SLOTS);
    if (validExisting) {
        atomicFetchAdd(img.header.restart_count, 1U);
        img.header.last_boot_epoch_ms = nowMs;
        atomicFence();
    } else {
        memset(img, 0, MECH_BLACKBOX_BYTES);
        img.header.version_ = MECH_BLACKBOX_VERSION;
        img.header.slot_capacity = MECH_BLACKBOX_SLOTS;
        atomicStore(img.header.restart_count, 1U);
        atomicStore(img.header.write_idx, 0UL);
        atomicStore(img.header.total_events, 0UL);
        atomicStore(img.header.fault_count, 0UL);
        img.header.created_epoch_ms = nowMs;
        img.header.last_boot_epoch_ms = nowMs;
        atomicFence();
        img.header.magic = MECH_BLACKBOX_MAGIC;
    }
    return true;
}

bool initBlackbox(string shmPath = MECH_BLACKBOX_SHM_PATH, bool resetHistory = false) nothrow {
    try {
        if (g_blackbox_img !is null && g_blackbox_active_path == shmPath && !resetHistory) {
            return true;
        }
        if (g_blackbox_img !is null) {
            munmap(g_blackbox_img, MECH_BLACKBOX_BYTES);
            g_blackbox_img = null;
        }
        int fd = open(shmPath.toStringz(), O_RDWR | O_CREAT | BLACKBOX_O_CLOEXEC, octal!600);
        if (fd < 0) return false;
        fchmod(fd, octal!600);

        stat_t st;
        bool sizeMatched = (fstat(fd, &st) == 0 && cast(size_t)st.st_size == MECH_BLACKBOX_BYTES);
        if (!sizeMatched) {
            if (ftruncate(fd, cast(long)MECH_BLACKBOX_BYTES) != 0) {
                close(fd);
                return false;
            }
        }

        void* ptr = mmap(null, MECH_BLACKBOX_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (ptr == MAP_FAILED || ptr is null) return false;

        auto img = cast(MechBlackboxImage*)ptr;
        initBlackboxOnImage(img, resetHistory || !sizeMatched);
        g_blackbox_img = img;
        g_blackbox_active_path = shmPath;
        return true;
    } catch (Throwable) {
        return false;
    }
}

void closeBlackbox() nothrow @nogc {
    if (g_blackbox_img !is null) {
        munmap(g_blackbox_img, MECH_BLACKBOX_BYTES);
        g_blackbox_img = null;
    }
}

void recordBlackboxEventOnImage(
    MechBlackboxImage* img,
    ushort eventType,
    ushort severity,
    const(char)[] subject,
    const(char)[] detail,
    int taskOrSlotId = -1,
    ulong durationUs = 0,
    int sigOrCode = 0
) nothrow @nogc {
    if (img is null || img.header.magic != MECH_BLACKBOX_MAGIC) return;

    ulong monoNs = blackboxMonoNs();
    long wallMs = blackboxWallEpochMs();
    ulong ticket = atomicFetchAdd(img.header.write_idx, 1UL);
    size_t idx = cast(size_t)(ticket % MECH_BLACKBOX_SLOTS);
    BlackboxEntry* slot = &img.entries[idx];

    uint prevSeq = volatileLoad(cast(uint*)&slot.seq);
    uint oddSeq = (prevSeq & ~1U) + 1U;
    volatileStore(cast(uint*)&slot.seq, oddSeq);
    atomicFence();

    slot.event_type = eventType;
    slot.severity = severity;
    slot.monotonic_ns = monoNs;
    slot.wall_epoch_ms = wallMs;
    slot.duration_us = durationUs;
    slot.task_or_slot_id = taskOrSlotId;
    slot.sig_or_code = sigOrCode;
    slot.seq_id = ticket;
    copyFixedStr(slot.subject, subject);
    copyFixedStr(slot.detail, detail);

    atomicFence();
    volatileStore(cast(uint*)&slot.seq, oddSeq + 1U);

    atomicFetchAdd(img.header.total_events, 1UL);
    if (severity >= BlackboxSeverity.WARN) {
        atomicFetchAdd(img.header.fault_count, 1UL);
    }
}

void recordBlackboxEvent(
    ushort eventType,
    ushort severity,
    const(char)[] subject,
    const(char)[] detail,
    int taskOrSlotId = -1,
    ulong durationUs = 0,
    int sigOrCode = 0
) nothrow @nogc {
    recordBlackboxEventOnImage(
        g_blackbox_img,
        eventType,
        severity,
        subject,
        detail,
        taskOrSlotId,
        durationUs,
        sigOrCode
    );
}

bool readBlackboxSlotConsistent(const(BlackboxEntry)* slot, out BlackboxEntry snap) nothrow @nogc {
    if (slot is null) return false;
    for (int attempt = 0; attempt < 16; attempt++) {
        uint s1 = volatileLoad(cast(uint*)&slot.seq);
        if ((s1 & 1U) != 0) continue;
        atomicFence();
        memcpy(&snap, slot, BlackboxEntry.sizeof);
        atomicFence();
        uint s2 = volatileLoad(cast(uint*)&slot.seq);
        if (s1 == s2) return (snap.event_type != BlackboxEventType.NONE);
    }
    return false;
}

BlackboxEntry[] snapshotBlackboxEntries(MechBlackboxImage* img, size_t maxEntries = 200, ushort minSeverity = 0) {
    BlackboxEntry[] collected;
    if (img is null || img.header.magic != MECH_BLACKBOX_MAGIC) return collected;

    ulong head = atomicLoad!(MemoryOrder.acq)(img.header.write_idx);
    size_t avail = head < MECH_BLACKBOX_SLOTS ? cast(size_t)head : MECH_BLACKBOX_SLOTS;
    if (avail == 0) return collected;

    collected.reserve(avail < maxEntries ? avail : maxEntries);
    // Iterate newest -> oldest
    for (size_t back = 0; back < avail; back++) {
        ulong t = head - 1UL - back;
        size_t idx = cast(size_t)(t % MECH_BLACKBOX_SLOTS);
        BlackboxEntry snap;
        if (!readBlackboxSlotConsistent(&img.entries[idx], snap)) continue;
        if (minSeverity > 0 && snap.severity < minSeverity) continue;
        collected ~= snap;
        if (collected.length >= maxEntries) break;
    }
    return collected;
}

JSONValue blackboxEntryToJson(const ref BlackboxEntry e) {
    JSONValue j = parseJSON("{}");
    j["seq_id"] = JSONValue(cast(long)e.seq_id);
    j["monotonic_ns"] = JSONValue(cast(long)e.monotonic_ns);
    j["wall_epoch_ms"] = JSONValue(e.wall_epoch_ms);
    j["event_type"] = JSONValue(blackboxEventTypeName(e.event_type));
    j["event_type_id"] = JSONValue(cast(int)e.event_type);
    j["severity"] = JSONValue(blackboxSeverityName(e.severity));
    j["severity_id"] = JSONValue(cast(int)e.severity);
    j["task_or_slot_id"] = JSONValue(e.task_or_slot_id);
    j["duration_us"] = JSONValue(cast(long)e.duration_us);
    j["sig_or_code"] = JSONValue(e.sig_or_code);
    j["subject"] = JSONValue(readFixedStr(e.subject));
    j["detail"] = JSONValue(readFixedStr(e.detail));
    return j;
}

JSONValue buildBlackboxDiagnosticsJson(size_t limit = 200, ushort minSeverity = 0) {
    JSONValue root = parseJSON("{}");
    root["ok"] = JSONValue(true);
    root["shm_path"] = JSONValue(g_blackbox_active_path);
    root["shm_bytes"] = JSONValue(cast(long)MECH_BLACKBOX_BYTES);
    root["slot_capacity"] = JSONValue(cast(long)MECH_BLACKBOX_SLOTS);

    if (g_blackbox_img is null || g_blackbox_img.header.magic != MECH_BLACKBOX_MAGIC) {
        root["mounted"] = JSONValue(false);
        root["restart_count"] = JSONValue(0);
        root["total_events"] = JSONValue(0);
        root["fault_count"] = JSONValue(0);
        root["events"] = parseJSON("[]");
        root["entries"] = parseJSON("[]");
        return root;
    }

    root["mounted"] = JSONValue(true);
    root["restart_count"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.restart_count));
    root["write_idx"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.write_idx));
    root["total_events"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.total_events));
    root["fault_count"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.fault_count));
    root["created_epoch_ms"] = JSONValue(g_blackbox_img.header.created_epoch_ms);
    root["last_boot_epoch_ms"] = JSONValue(g_blackbox_img.header.last_boot_epoch_ms);

    auto items = snapshotBlackboxEntries(g_blackbox_img, limit, minSeverity);
    JSONValue[] arr;
    arr.reserve(items.length);
    foreach (ref e; items) {
        arr ~= blackboxEntryToJson(e);
    }
    root["events"] = JSONValue(arr);
    root["entries"] = JSONValue(arr);
    return root;
}

JSONValue buildBlackboxRecentFaultsSummaryJson(size_t maxFaults = 8) {
    JSONValue sum = parseJSON("{}");
    if (g_blackbox_img is null || g_blackbox_img.header.magic != MECH_BLACKBOX_MAGIC) {
        sum["mounted"] = JSONValue(false);
        sum["total_events"] = JSONValue(0);
        sum["fault_count"] = JSONValue(0);
        sum["restart_count"] = JSONValue(0);
        sum["items"] = parseJSON("[]");
        return sum;
    }
    sum["mounted"] = JSONValue(true);
    sum["total_events"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.total_events));
    sum["fault_count"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.fault_count));
    sum["restart_count"] = JSONValue(cast(long)atomicLoad(g_blackbox_img.header.restart_count));

    auto items = snapshotBlackboxEntries(g_blackbox_img, maxFaults, BlackboxSeverity.WARN);
    JSONValue[] arr;
    arr.reserve(items.length);
    foreach (ref e; items) {
        arr ~= blackboxEntryToJson(e);
    }
    sum["items"] = JSONValue(arr);
    return sum;
}
