module runtime.patchbay;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicFence, cas, MemoryOrder;
import core.sync.mutex : Mutex;
import core.volatile : volatileLoad;
import core.stdc.math : fabs;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.unistd : geteuid;
import std.algorithm : sort;
import std.conv : to;
import std.file : exists, readText, writeFile = write, dirEntries, SpanMode, isSymlink;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.path : baseName, buildPath, dirName;
import std.process : execute, environment;
import std.string : strip, split, toLower, toUpper, startsWith, endsWith, indexOf, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText, getSysKv, setSysKv, saveHmiConfigRow, saveHalIoPointRow, g_families, FamilyDef;
import hal.hal_core : HalIoPoint, g_io_points, g_port_configs, g_hal_mutex, HalPortConfig, getHalTargetProfile, rebuildFastHalMirrorTable;
import hal.hal_mechlink : buildMechLinkStateJson;
import hal.hal_mech_mini : buildMechMiniStateJson, triggerMechMiniDiscoveryProbe;
import hal.hal_parport : clearAllParportCards, applyParportCardFromJson, scanParportDevicesJson;
import hal.hal_comedi : clearAllComediCards, applyComediCardFromJson, scanComediDevicesJson;
import hal.hal_mech_driver_net : clearAllMechDriverNetNodes, applyMechDriverEdgeNodeFromJson, discoverMechDriverNetNodesJson, mdnPinModeToString, parseMdnPinModeStr;
import runtime.so_compiler : g_block_mutex;
import runtime.sdk_codegen : sanitizeFamilyIdent;
import runtime.rt_sync : RtPiMutex;
import webapp_hmi : g_hmi_cfg, g_hmi_mutex, g_webapp, g_webapp_mutex, ensureWebappMutex, normalizeHmiConfig;
import hmi.peer_shadow_worker : notifyPeerShadowConfigUpdated;
import net.http_core : HttpRequest, HttpResponse, rebuildCachedStateAndTelemetry, checkJsonNestingDepth, safeParseJson;
import runtime.axis_supervisor :
    AxisConfigRow,
    AXIS_BLACKBOARD_SUFFIXES,
    MAX_SUPERVISED_AXES,
    computeMechanicalPulsesPerUnit,
    sanitizeAxisConfigIdent,
    ensureAxisConfigTableOnDb,
    loadAxisConfigsFromDb,
    upsertAxisConfigOnDb,
    axisConfigRowToJson,
    parseAxisConfigFromJson,
    hydrateAxisSupervisorFromDb,
    axisSupervisorIngress,
    axisSupervisorEgress,
    lockAxisSupervisor,
    unlockAxisSupervisor;
import runtime.equipment_bundles :
    EquipmentBundleRow,
    MECH_MAX_EQUIPMENT_BUNDLES,
    sanitizeBundleIdent,
    bundleFamilyForKind,
    ensureEquipmentBundlesTableOnDb,
    loadEquipmentBundlesFromDb,
    upsertEquipmentBundleOnDb,
    dropBundleGvlSlotsAndDbRows,
    hydrateEquipmentBundlesFromDb,
    equipmentBundleRowToJson,
    parseEquipmentBundleFromJson,
    pinKeysForBundleKind,
    parseBundlePinSpec,
    bundleSupervisorIngress,
    bundleSupervisorEgress;

// ============================================================================
// PHASE 2.2: "Flick-to-Bind" Digital Input Edge Capture (@nogc Ring Buffer)
// ============================================================================

enum size_t PATCHBAY_EDGE_RING_CAP = 32;

struct PatchbayEdgeEvent {
    shared(uint) seq;                 // seqlock: odd = writing, even = committed
    int          slot_idx;            // 0 .. MECH_MAX_GLOBALS - 1
    char[80]     tag_name;            // e.g. "MOTION.AXIS0.In3", "IO.di_0"
    ubyte        old_val;             // 0 or 1
    ubyte        new_val;             // 0 or 1
    ubyte        inferred_active_low; // 1 = NC (resting 1, pulsed 0->1), 0 = NO (resting 0, pulsed 1->0)
    ulong        timestamp_ns;        // CLOCK_MONOTONIC ns
    ulong        edge_id;             // 1-based monotonic edge sequence
}

private struct DinSlotTrackState {
    uint  known_schema_gen;
    ubyte initialized;
    ubyte candidate;
    ubyte last_val;
    ubyte resting_val;
    ubyte pulsed_away;
    ulong last_edge_ns;
}

private __gshared RtPiMutex                                 g_patchbay_edge_mutex;
private __gshared shared(ulong)                             g_patchbay_edge_seq  = 0;
private __gshared PatchbayEdgeEvent[PATCHBAY_EDGE_RING_CAP] g_patchbay_edge_ring;
private __gshared DinSlotTrackState[MECH_MAX_GLOBALS]       g_din_track;
private __gshared ushort[MECH_MAX_GLOBALS]                  g_din_cand_indices;
private __gshared uint                                      g_din_cand_count      = 0U;
private __gshared uint                                      g_din_last_schema_gen = 0U;
private __gshared uint                                      g_din_last_num_glob   = 0U;
private __gshared const(void)*                              g_din_last_shm_ptr    = null;

// Test hooks for deterministic --selftest isolation (never touches live /etc or /run)
__gshared string g_patchbay_ecat_conf_override      = "";
__gshared string g_patchbay_discovery_json_override = "";
__gshared string g_patchbay_apply_helper_override   = "";
__gshared bool   g_patchbay_dry_apply_ecat_conf     = false;
__gshared bool   g_patchbay_force_fail_ecat_helper  = false;

private __gshared Mutex g_patchbay_deploy_mutex;

shared static this() {
    g_patchbay_deploy_mutex = new Mutex();
    g_patchbay_edge_mutex.initialize(false);
}

private void acquireEdgeLock() nothrow @nogc {
    g_patchbay_edge_mutex.lock();
}

private void releaseEdgeLock() nothrow @nogc {
    g_patchbay_edge_mutex.unlock();
}

package bool patchbayEdgeLockHasPrioInherit() nothrow @nogc {
    return g_patchbay_edge_mutex.hasPriorityInheritance();
}

void resetPatchbayEdgesForTest() nothrow @nogc {
    acquireEdgeLock();
    scope(exit) releaseEdgeLock();
    memset(g_patchbay_edge_ring.ptr, 0, g_patchbay_edge_ring.sizeof);
    memset(g_din_track.ptr, 0, g_din_track.sizeof);
    g_din_cand_count      = 0U;
    g_din_last_schema_gen = 0U;
    g_din_last_num_glob   = 0U;
    g_din_last_shm_ptr    = null;
    atomicStore!(MemoryOrder.rel)(g_patchbay_edge_seq, 0UL);
}

private bool asciiStartsWithCI(const(char)[] s, const(char)[] pfx) pure nothrow @nogc {
    if (s.length < pfx.length) return false;
    foreach (i; 0 .. pfx.length) {
        char a = s[i];
        char b = pfx[i];
        if (a >= 'a' && a <= 'z') a = cast(char)(a - 32);
        if (b >= 'a' && b <= 'z') b = cast(char)(b - 32);
        if (a != b) return false;
    }
    return true;
}

private bool asciiEndsWithCI(const(char)[] s, const(char)[] sfx) pure nothrow @nogc {
    if (s.length < sfx.length) return false;
    return asciiStartsWithCI(s[s.length - sfx.length .. $], sfx);
}

private bool asciiContainsCI(const(char)[] s, const(char)[] needle) pure nothrow @nogc {
    if (needle.length == 0) return true;
    if (s.length < needle.length) return false;
    size_t maxOff = s.length - needle.length;
    for (size_t i = 0; i <= maxOff; ++i) {
        if (asciiStartsWithCI(s[i .. $], needle)) return true;
    }
    return false;
}

private bool isLikelyDigitalOutputName(const(char)[] nm) pure nothrow @nogc {
    if (asciiStartsWithCI(nm, "do") || asciiStartsWithCI(nm, "out") || asciiStartsWithCI(nm, "relay")) {
        return true;
    }
    if (asciiContainsCI(nm, ".do") || asciiContainsCI(nm, ".out") || asciiContainsCI(nm, "_out") ||
        asciiEndsWithCI(nm, "cmd") || asciiEndsWithCI(nm, "_en") || asciiEndsWithCI(nm, ".enable")) {
        return true;
    }
    return false;
}

/// Pure @nogc classifier determining whether a GVL BOOL slot is a candidate physical/remote digital input.
bool isCandidateDigitalInputSlot(const(ShmVarSlot)* slot) nothrow @nogc {
    if (slot is null) return false;
    if (slot.var_type != GVL_TYPE_BOOL) return false;
    const(char)[] fam = shmFixedCStrSlice(slot.family);
    const(char)[] nm  = shmFixedCStrSlice(slot.name);
    if (nm.length == 0) return false;

    // 1. Dedicated fieldbus / hardware I/O & peer families: IO, NET, P1AM, MINI, MECHLINK, DI
    if (shmAsciiEqualsCI(fam, "IO") ||
        shmAsciiEqualsCI(fam, "NET") ||
        shmAsciiEqualsCI(fam, "P1AM") ||
        shmAsciiEqualsCI(fam, "MINI") ||
        shmAsciiEqualsCI(fam, "MECHLINK") ||
        shmAsciiEqualsCI(fam, "DI")) {
        return !isLikelyDigitalOutputName(nm);
    }

    // 2. EtherCAT drive digital inputs: MOTION.AXIS<N>.In* or MOTION.AXIS<N>.DI*
    if (shmAsciiEqualsCI(fam, "MOTION")) {
        if (!asciiStartsWithCI(nm, "AXIS")) return false;
        size_t dotIdx = size_t.max;
        foreach (k, ch; nm) {
            if (ch == '.') { dotIdx = k; break; }
        }
        if (dotIdx == size_t.max || dotIdx + 1 >= nm.length) return false;
        const(char)[] tail = nm[dotIdx + 1 .. $];
        if (asciiStartsWithCI(tail, "In") || asciiStartsWithCI(tail, "DI")) {
            return true;
        }
        return false;
    }

    // 3. Flat GENERAL digital input tags (di_*, in_*, lim_*, home_*, sw_*)
    if (fam.length == 0 || shmAsciiEqualsCI(fam, "GENERAL")) {
        if (asciiStartsWithCI(nm, "di_") || asciiStartsWithCI(nm, "di") ||
            asciiStartsWithCI(nm, "in_") || asciiStartsWithCI(nm, "lim_") ||
            asciiStartsWithCI(nm, "home_") || asciiStartsWithCI(nm, "sw_")) {
            return !isLikelyDigitalOutputName(nm);
        }
        return false;
    }

    // 4. Adopted MechLink / Mech-Mini / fieldbus rack families (custom alias families)
    if (!shmAsciiEqualsCI(fam, "SYSTEM") &&
        !shmAsciiEqualsCI(fam, "AXIS") &&
        !shmAsciiEqualsCI(fam, "QUEUE") &&
        !shmAsciiEqualsCI(fam, "FSM") &&
        !shmAsciiEqualsCI(fam, "COM") &&
        !shmAsciiEqualsCI(fam, "DO") &&
        !shmAsciiEqualsCI(fam, "AO")) {
        if (asciiStartsWithCI(nm, "di") || asciiContainsCI(nm, "_di") ||
            asciiStartsWithCI(nm, "in") || asciiContainsCI(nm, "_in") ||
            asciiStartsWithCI(nm, "lim") || asciiStartsWithCI(nm, "home") ||
            asciiStartsWithCI(nm, "sw") || asciiStartsWithCI(nm, "s")) {
            return !isLikelyDigitalOutputName(nm);
        }
    }

    return false;
}

private void formatCanonicalSlotTagNogc(const(ShmVarSlot)* slot, ref char[80] dst) nothrow @nogc {
    memset(dst.ptr, 0, dst.length);
    if (slot is null) return;
    const(char)[] fam = shmFixedCStrSlice(slot.family);
    const(char)[] nm  = shmFixedCStrSlice(slot.name);
    size_t pos = 0;
    if (fam.length > 0 && !shmAsciiEqualsCI(fam, "GENERAL")) {
        foreach (ch; fam) {
            if (pos + 2 >= dst.length) break;
            char up = (ch >= 'a' && ch <= 'z') ? cast(char)(ch - 32) : ch;
            dst[pos++] = up;
        }
        if (pos + 1 < dst.length) {
            dst[pos++] = '.';
        }
    }
    foreach (ch; nm) {
        if (pos + 1 >= dst.length) break;
        dst[pos++] = ch;
    }
    dst[pos] = 0;
}

/// Strictly @nogc nothrow digital input edge detector called from cyclic ingress & watchdog monitor.
/// Zero heap allocations, zero string hash lookups per scan, fixed 32-entry seqlocked ring buffer.
void patchbayScanDigitalInputEdges(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null) return;

    acquireEdgeLock();
    scope(exit) releaseEdgeLock();

    uint nGlobals = shm.header.num_globals;
    if (nGlobals > MECH_MAX_GLOBALS) nGlobals = cast(uint)MECH_MAX_GLOBALS;
    uint curSchemaGen = shm.header.schema_gen;
    if (curSchemaGen == 0U) curSchemaGen = 1U;

    if (shm !is g_din_last_shm_ptr) {
        memset(g_din_track.ptr, 0, g_din_track.sizeof);
        g_din_last_shm_ptr    = shm;
        g_din_last_schema_gen = 0U;
        g_din_last_num_glob   = 0U;
        g_din_cand_count      = 0U;
    }

    if (curSchemaGen != g_din_last_schema_gen || nGlobals != g_din_last_num_glob) {
        uint cCnt = 0U;
        for (uint i = 0; i < nGlobals; ++i) {
            const(ShmVarSlot)* slot = &shm.globals[i];
            auto tr = &g_din_track[i];
            tr.known_schema_gen = curSchemaGen;
            ubyte cand = isCandidateDigitalInputSlot(slot) ? 1 : 0;
            if (cand != tr.candidate) {
                tr.candidate   = cand;
                tr.initialized = 0;
                tr.pulsed_away = 0;
            }
            if (tr.candidate != 0) {
                g_din_cand_indices[cCnt++] = cast(ushort)i;
            }
        }
        g_din_cand_count      = cCnt;
        g_din_last_schema_gen = curSchemaGen;
        g_din_last_num_glob   = nGlobals;
    }

    const uint candLim = g_din_cand_count;
    for (uint k = 0; k < candLim; ++k) {
        const uint i = g_din_cand_indices[k];
        if (i >= nGlobals) continue;
        const(ShmVarSlot)* slot = &shm.globals[i];
        auto tr = &g_din_track[i];
        if (slot.var_type != GVL_TYPE_BOOL) continue;
        if (slot.quality != GVL_QUALITY_GOOD) continue;

        ubyte curVal = shmReadSlotBool(slot) != 0 ? 1 : 0;
        if (tr.initialized == 0) {
            tr.initialized = 1;
            tr.last_val    = curVal;
            tr.resting_val = curVal;
            tr.pulsed_away = 0;
            tr.last_edge_ns = nowNs;
            continue;
        }

        if (curVal == tr.last_val) continue;

        // If a switch remained steady in its non-resting state for > 10s, treat that as its new resting state
        if (tr.pulsed_away != 0 && nowNs > tr.last_edge_ns && (nowNs - tr.last_edge_ns) > 10_000_000_000UL) {
            tr.resting_val = tr.last_val;
            tr.pulsed_away = 0;
        }

        ubyte oldVal = tr.last_val;
        ubyte inferredActiveLow = 0;
        if (tr.pulsed_away == 0) {
            // Away-from-rest press edge:
            // Resting 1 -> 0 => NC (Active-Low = true)
            // Resting 0 -> 1 => NO (Active-Low = false)
            tr.pulsed_away    = 1;
            inferredActiveLow = (tr.resting_val == 1) ? 1 : 0;
        } else {
            // Return-to-rest release edge (1->0->1 or 0->1->0): preserve the resting polarity!
            inferredActiveLow = (tr.resting_val == 1) ? 1 : 0;
            if (curVal == tr.resting_val) {
                tr.pulsed_away = 0;
            }
        }

        tr.last_val     = curVal;
        tr.last_edge_ns = nowNs;

        ulong nextId = atomicLoad!(MemoryOrder.raw)(g_patchbay_edge_seq) + 1UL;
        size_t rIdx  = cast(size_t)((nextId - 1UL) % PATCHBAY_EDGE_RING_CAP);
        auto ev      = &g_patchbay_edge_ring[rIdx];

        uint prevSeq = atomicLoad!(MemoryOrder.raw)(ev.seq);
        uint oddSeq  = (prevSeq & 1U) != 0 ? prevSeq : (prevSeq + 1U);
        atomicStore!(MemoryOrder.rel)(ev.seq, oddSeq);
        atomicFence!(MemoryOrder.seq)();

        ev.slot_idx            = cast(int)i;
        formatCanonicalSlotTagNogc(slot, ev.tag_name);
        ev.old_val             = oldVal;
        ev.new_val             = curVal;
        ev.inferred_active_low = inferredActiveLow;
        ev.timestamp_ns        = nowNs;
        ev.edge_id             = nextId;

        atomicFence!(MemoryOrder.seq)();
        atomicStore!(MemoryOrder.rel)(ev.seq, oddSeq + 1U);
        atomicStore!(MemoryOrder.rel)(g_patchbay_edge_seq, nextId);
    }
}

// Compile-time enforcement of @nogc nothrow on the cyclic edge ring scanner
static assert(__traits(compiles, (MechShmLayout* s, ulong t) nothrow @nogc {
    patchbayScanDigitalInputEdges(s, t);
}));

private struct EdgeSnapshotItem {
    ulong  edge_id;
    int    slot_idx;
    string tag_name;
    bool   old_val;
    bool   new_val;
    bool   inferred_active_low;
    ulong  timestamp_ns;
}

JSONValue buildPatchbayRecentEdgesJson(string sinceMsParam = "", string sinceEdgeIdParam = "") {
    ulong nowNs = monotonicNs();
    if (g_mech_shm !is null) {
        patchbayScanDigitalInputEdges(g_mech_shm, nowNs);
    }
    ulong nowMonoMs = nowNs / 1_000_000UL;

    ulong minEdgeId = 0;
    if (sinceEdgeIdParam.strip().length > 0) {
        try { minEdgeId = to!ulong(sinceEdgeIdParam.strip()); } catch (Exception) { minEdgeId = 0; }
    }

    ulong cutoffNs = (nowNs > 10_000_000_000UL) ? (nowNs - 10_000_000_000UL) : 0UL;
    if (sinceMsParam.strip().length > 0) {
        try {
            ulong reqMs = to!ulong(sinceMsParam.strip());
            if (reqMs == 0UL) {
                cutoffNs = (nowNs > 10_000_000_000UL) ? (nowNs - 10_000_000_000UL) : 0UL;
            } else if (nowMonoMs > 600_000UL && reqMs <= 60_000UL) {
                // Relative window_ms lookback convenience (e.g. ?since_ms=5000)
                ulong winNs = reqMs * 1_000_000UL;
                cutoffNs = (nowNs > winNs) ? (nowNs - winNs) : 0UL;
            } else {
                // Monotonic ms cursor (e.g. ?since_ms=<server_mono_ms>)
                cutoffNs = reqMs * 1_000_000UL;
            }
        } catch (Exception) {}
    }

    EdgeSnapshotItem[] items;
    for (size_t i = 0; i < PATCHBAY_EDGE_RING_CAP; ++i) {
        auto ev = &g_patchbay_edge_ring[i];
        uint s1 = atomicLoad!(MemoryOrder.acq)(ev.seq);
        if ((s1 & 1U) != 0 || s1 == 0U) continue;
        ulong eid      = volatileLoad(cast(ulong*)&ev.edge_id);
        int   sidx     = cast(int)volatileLoad(cast(uint*)&ev.slot_idx);
        ubyte oVal     = volatileLoad(cast(ubyte*)&ev.old_val);
        ubyte nVal     = volatileLoad(cast(ubyte*)&ev.new_val);
        ubyte actLow   = volatileLoad(cast(ubyte*)&ev.inferred_active_low);
        ulong tsNs     = volatileLoad(cast(ulong*)&ev.timestamp_ns);
        char[80] localTag = 0;
        foreach (k; 0 .. localTag.length) {
            localTag[k] = cast(char)volatileLoad(cast(ubyte*)&ev.tag_name[k]);
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(ev.seq);
        if (s1 != s2 || eid == 0UL) continue;

        if (eid <= minEdgeId) continue;
        if (tsNs < cutoffNs) continue;

        size_t tLen = strlen(localTag.ptr);
        if (tLen == 0) continue;
        EdgeSnapshotItem it;
        it.edge_id             = eid;
        it.slot_idx            = sidx;
        it.tag_name            = localTag[0 .. tLen].idup;
        it.old_val             = (oVal != 0);
        it.new_val             = (nVal != 0);
        it.inferred_active_low = (actLow != 0);
        it.timestamp_ns        = tsNs;
        items ~= it;
    }

    items.sort!((a, b) => a.edge_id < b.edge_id);

    JSONValue[] arr;
    ulong latestEdgeId = atomicLoad!(MemoryOrder.acq)(g_patchbay_edge_seq);
    foreach (ref it; items) {
        JSONValue j = parseJSON("{}");
        j["edge_id"]             = JSONValue(it.edge_id);
        j["slot_idx"]            = JSONValue(it.slot_idx);
        j["tag_name"]            = JSONValue(it.tag_name);
        j["old_val"]             = JSONValue(it.old_val);
        j["new_val"]             = JSONValue(it.new_val);
        j["inferred_active_low"] = JSONValue(it.inferred_active_low);
        j["polarity"]            = JSONValue(it.inferred_active_low ? "NC" : "NO");
        j["timestamp_ns"]        = JSONValue(it.timestamp_ns);
        ulong tsMs               = it.timestamp_ns / 1_000_000UL;
        j["timestamp_ms"]        = JSONValue(tsMs);
        j["age_ms"]              = JSONValue(nowMonoMs >= tsMs ? (nowMonoMs - tsMs) : 0UL);
        arr ~= j;
    }

    JSONValue root = parseJSON("{}");
    root["ok"]             = JSONValue(true);
    root["server_mono_ms"] = JSONValue(nowMonoMs);
    root["latest_edge_id"] = JSONValue(latestEdgeId);
    root["edges"]          = JSONValue(arr);
    return root;
}

// ============================================================================
// PHASE 2.1 & 2.3: `patchbay_nodes` Persistence + EtherCAT / DIO State Builder
// ============================================================================

struct PatchbayNodeRow {
    string node_id    = "";
    string node_type  = "";
    double pos_x      = 80.0;
    double pos_y      = 80.0;
    string meta_json  = "{}";
    string sheet_name = "Main Sheet";
}

struct EthercatConfValues {
    string configured_iface = "auto";
    int    cycle_us         = 1000;
    int    motor_current_ma = 0;
    int    steps_per_rev    = 10000;
}

private string resolveEcatConfPath() nothrow {
    if (g_patchbay_ecat_conf_override.length > 0) return g_patchbay_ecat_conf_override;
    try {
        string v = environment.get("MECH_ECAT_CONF_PATH", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/etc/mech/ethercat.conf";
}

private string resolveDiscoveryJsonPath() nothrow {
    if (g_patchbay_discovery_json_override.length > 0) return g_patchbay_discovery_json_override;
    try {
        string v = environment.get("MECH_ECAT_DISCOVERY_JSON", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/run/mech/ethercat_discovery.json";
}

private string resolveEcatBinPath() nothrow {
    try {
        string v = environment.get("MECH_ECAT_BIN", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/usr/bin/mech-ethercat";
}

private string resolveApplyEcatHelperPath() nothrow {
    try {
        string v = environment.get("MECH_APPLY_ECAT_HELPER", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/usr/lib/mech/mech-ethercat/libexec/apply-ethercat-conf";
}

private bool isSafeIfaceToken(string s) pure nothrow @nogc {
    if (s.length == 0 || s.length > 32) return false;
    foreach (char c; s) {
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' || c == ':';
        if (!ok) return false;
    }
    return true;
}

EthercatConfValues readEthercatConfValues(string path = "") nothrow {
    EthercatConfValues cfg;
    try {
        string p = path.length > 0 ? path : resolveEcatConfPath();
        if (p.length == 0 || !exists(p)) return cfg;
        foreach (rawLine; readText(p).split("\n")) {
            string line = rawLine.strip();
            if (line.length == 0 || line[0] == '#' || line[0] == ';') continue;
            auto eq = line.indexOf("=");
            if (eq <= 0) continue;
            string k = line[0 .. eq].strip().toUpper();
            string v = line[eq + 1 .. $].strip();
            if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
                v = v[1 .. $ - 1].strip();
            }
            if (k == "MECH_ECAT_IFACE" && v.length > 0) {
                cfg.configured_iface = v;
            } else if (k == "MECH_ECAT_CYCLE_US") {
                try { cfg.cycle_us = to!int(v); } catch (Exception) {}
            } else if (k == "MECH_ECAT_MOTOR_CURRENT_MA") {
                try { cfg.motor_current_ma = to!int(v); } catch (Exception) {}
            } else if (k == "MECH_ECAT_STEPS_PER_REV") {
                try { cfg.steps_per_rev = to!int(v); } catch (Exception) {}
            }
        }
    } catch (Throwable) {}
    return cfg;
}

/// Read-only sysfs + /proc/net enumerator of safe physical wired NICs (protects management LANs).
private string[] detectProtectedOrIpIfaces() nothrow {
    string[] prot;
    void addUnique(string nm) nothrow {
        if (nm.length == 0) return;
        foreach (p; prot) {
            if (p == nm) return;
        }
        prot ~= nm;
    }
    try {
        if (exists("/proc/net/route")) {
            foreach (idx, rawLine; readText("/proc/net/route").split("\n")) {
                if (idx == 0) continue;
                string line = rawLine.strip();
                if (line.length == 0) continue;
                auto cols = line.split("\t");
                if (cols.length >= 2) {
                    // Protect ANY interface holding an IPv4 route or subnet entry!
                    addUnique(cols[0].strip());
                }
            }
        }
    } catch (Throwable) {}

    try {
        if (exists("/proc/net/ipv6_route")) {
            foreach (rawLine; readText("/proc/net/ipv6_route").split("\n")) {
                string line = rawLine.strip();
                if (line.length == 0) continue;
                string[] cols;
                foreach (tok; line.split(" ")) {
                    string t = tok.strip();
                    if (t.length > 0) cols ~= t;
                }
                if (cols.length >= 10 && cols[0] == "00000000000000000000000000000000" && cols[1] == "00") {
                    if (cols[9] != "lo") addUnique(cols[9]);
                }
            }
        }
    } catch (Throwable) {}

    try {
        if (exists("/proc/net/if_inet6")) {
            foreach (rawLine; readText("/proc/net/if_inet6").split("\n")) {
                string line = rawLine.strip();
                if (line.length == 0) continue;
                string[] cols;
                foreach (tok; line.split(" ")) {
                    string t = tok.strip();
                    if (t.length > 0) cols ~= t;
                }
                if (cols.length >= 6) {
                    string scopeHex = cols[3].toLower();
                    string ifName   = cols[5];
                    // Reject ANY non-link-local IPv6 address (0x20 = link-local fe80::)
                    if (scopeHex != "20") {
                        addUnique(ifName);
                    }
                }
            }
        }
    } catch (Throwable) {}

    try {
        if (exists("/proc/net/vlan/config")) {
            foreach (rawLine; readText("/proc/net/vlan/config").split("\n")) {
                string line = rawLine.strip();
                if (line.length == 0 || line.startsWith("VLAN") || line.startsWith("Name-Type")) continue;
                auto parts = line.split("|");
                if (parts.length >= 3) {
                    string vlanDev   = parts[0].strip();
                    string parentDev = parts[2].strip();
                    if (vlanDev.length > 0) addUnique(vlanDev);
                    if (parentDev.length > 0) addUnique(parentDev);
                }
            }
        }
    } catch (Throwable) {}

    return prot;
}

private bool isBridgeBondOrVlanMember(string ifn) nothrow {
    if (ifn.indexOf(".") >= 0 || ifn.indexOf(":") >= 0) return true;
    try {
        string baseDir = "/sys/class/net/" ~ ifn;
        if (exists(baseDir ~ "/master") || exists(baseDir ~ "/brport") || exists(baseDir ~ "/bridge")) {
            return true;
        }
        if (exists(baseDir)) {
            foreach (de; dirEntries(baseDir, SpanMode.shallow)) {
                if (baseName(de.name).startsWith("upper_")) return true;
            }
        }
    } catch (Throwable) {}
    return false;
}

private bool isDisallowedVirtualIfacePrefix(string low) pure nothrow @nogc {
    return low == "lo" || low.startsWith("wl") || low.startsWith("wlan") ||
           low.startsWith("wwan") || low.startsWith("docker") || low.startsWith("br") ||
           low.startsWith("virbr") || low.startsWith("veth") || low.startsWith("tun") ||
           low.startsWith("tap") || low.startsWith("tailscale") || low.startsWith("wg") ||
           low.startsWith("mech") || low.startsWith("zt") || low.startsWith("can") ||
           low.startsWith("vcan") || low.startsWith("bond") || low.startsWith("dummy") ||
           low.startsWith("sit") || low.startsWith("ip6tnl") || low.startsWith("gre");
}

string[] listSafeWiredCandidateNics() nothrow {
    string[] outIfs;
    try {
        string[] prot = detectProtectedOrIpIfaces();
        if (!exists("/sys/class/net")) return outIfs;
        foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
            string ifn = baseName(de.name);
            string low = ifn.toLower();
            if (isDisallowedVirtualIfacePrefix(low) || isBridgeBondOrVlanMember(ifn)) {
                continue;
            }
            bool skipProt = false;
            foreach (p; prot) {
                if (p == ifn) { skipProt = true; break; }
            }
            if (skipProt) continue;

            string baseDir = "/sys/class/net/" ~ ifn;
            if (!exists(baseDir ~ "/device")) continue;
            if (exists(baseDir ~ "/wireless") || exists(baseDir ~ "/phy80211") ||
                exists(baseDir ~ "/bridge") || exists(baseDir ~ "/tun_flags")) {
                continue;
            }
            if (exists(baseDir ~ "/type")) {
                string tp = readText(baseDir ~ "/type").strip();
                if (tp != "1") continue;
            }
            outIfs ~= ifn;
        }
        outIfs.sort();
    } catch (Throwable) {}
    return outIfs;
}

bool isProtectedManagementIface(string ifn) nothrow {
    try {
        string clean = ifn.strip();
        string low = clean.toLower();
        if (clean.length == 0 || low == "auto" || low == "none") return false;
        if (isDisallowedVirtualIfacePrefix(low) || isBridgeBondOrVlanMember(clean)) {
            return true;
        }
        foreach (p; detectProtectedOrIpIfaces()) {
            if (p == clean) return true;
        }
    } catch (Throwable) {}
    return false;
}

string sanitizePatchbaySheetName(string raw) pure nothrow {
    char[] buf;
    foreach (char c; raw.strip()) {
        if (c < 0x20 || c == 0x7F) continue;
        buf ~= c;
        if (buf.length >= 48) break;
    }
    string clean = buf.idup.strip();
    return clean.length > 0 ? clean : "Main Sheet";
}

string[] loadPatchbaySheetsFromDb(sqlite3* db) {
    string[] outSheets;
    bool[string] seen;
    void addSheet(string raw) {
        string s = sanitizePatchbaySheetName(raw);
        if (s.length == 0 || (s in seen)) return;
        seen[s] = true;
        outSheets ~= s;
    }

    if (db !is null) {
        ensureAxisConfigTableOnDb(db);
        string rawJson = getSysKv(db, "patchbay_sheets_json", "").strip();
        if (rawJson.length > 0) {
            try {
                auto jv = parseJSON(rawJson);
                if (jv.type == JSONType.array) {
                    foreach (it; jv.array) {
                        if (it.type == JSONType.string && it.str.strip().length > 0) {
                            addSheet(it.str);
                        }
                    }
                }
            } catch (Exception) {}
        }
        if (outSheets.length == 0) {
            addSheet("Main Sheet");
        }
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT DISTINCT COALESCE(sheet_name, 'Main Sheet') FROM patchbay_nodes ORDER BY rowid ASC;", -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            while (sqlite3_step(st) == SQLITE_ROW) {
                string sn = colText(st, 0).strip();
                if (sn.length > 0) addSheet(sn);
            }
        }
    }
    if (outSheets.length == 0) {
        addSheet("Main Sheet");
    }
    return outSheets;
}

void savePatchbaySheetsOnDb(sqlite3* db, const(string)[] sheets) {
    if (db is null) return;
    string[] norm;
    bool[string] seen;
    foreach (raw; sheets) {
        if (raw.strip().length == 0) continue;
        string s = sanitizePatchbaySheetName(raw);
        if (s in seen) continue;
        seen[s] = true;
        norm ~= s;
    }
    if (norm.length == 0) {
        norm ~= "Main Sheet";
    }
    JSONValue[] arr;
    foreach (s; norm) arr ~= JSONValue(s);
    setSysKv(db, "patchbay_sheets_json", JSONValue(arr).toString());
}

PatchbayNodeRow[] loadPatchbayNodesFromDb(sqlite3* db) {
    PatchbayNodeRow[] rows;
    if (db is null) return rows;
    ensureAxisConfigTableOnDb(db);
    sqlite3_stmt* stmt = null;
    enum string sql = "SELECT node_id, node_type, pos_x, pos_y, meta_json, COALESCE(sheet_name, 'Main Sheet') FROM patchbay_nodes ORDER BY node_id ASC;";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, null) != SQLITE_OK || stmt is null) return rows;
    scope(exit) sqlite3_finalize(stmt);
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        PatchbayNodeRow r;
        r.node_id    = colText(stmt, 0);
        r.node_type  = colText(stmt, 1);
        r.pos_x      = sqlite3_column_double(stmt, 2);
        r.pos_y      = sqlite3_column_double(stmt, 3);
        r.meta_json  = colText(stmt, 4);
        r.sheet_name = sanitizePatchbaySheetName(colText(stmt, 5));
        if (r.meta_json.strip().length == 0) r.meta_json = "{}";
        rows ~= r;
    }
    return rows;
}

bool upsertPatchbayNodeOnDb(sqlite3* db, ref const(PatchbayNodeRow) r, out string errMsg) {
    errMsg = "";
    if (db is null) { errMsg = "Database unavailable"; return false; }
    if (r.node_id.strip().length == 0) { errMsg = "Missing patchbay node_id"; return false; }
    ensureAxisConfigTableOnDb(db);
    sqlite3_stmt* stmt = null;
    enum string sql = `
INSERT INTO patchbay_nodes (node_id, node_type, pos_x, pos_y, meta_json, sheet_name)
VALUES (?1, ?2, ?3, ?4, ?5, ?6)
ON CONFLICT(node_id) DO UPDATE SET
    node_type=excluded.node_type,
    pos_x=excluded.pos_x,
    pos_y=excluded.pos_y,
    meta_json=excluded.meta_json,
    sheet_name=excluded.sheet_name;`;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, null) != SQLITE_OK || stmt is null) {
        errMsg = "Failed preparing patchbay_nodes upsert";
        return false;
    }
    scope(exit) sqlite3_finalize(stmt);
    string nid   = r.node_id.strip();
    string ntyp  = r.node_type.strip().length > 0 ? r.node_type.strip() : "generic";
    string meta  = r.meta_json.strip().length > 0 ? r.meta_json.strip() : "{}";
    string sheet = sanitizePatchbaySheetName(r.sheet_name);
    double px    = isFinite(r.pos_x) ? r.pos_x : 80.0;
    double py    = isFinite(r.pos_y) ? r.pos_y : 80.0;

    sqlite3_bind_text  (stmt, 1, nid.toStringz(),   -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 2, ntyp.toStringz(),  -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 3, px);
    sqlite3_bind_double(stmt, 4, py);
    sqlite3_bind_text  (stmt, 5, meta.toStringz(),  -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 6, sheet.toStringz(), -1, SQLITE_TRANSIENT);
    if (sqlite3_step(stmt) != SQLITE_DONE) {
        errMsg = "Failed saving patchbay_nodes row";
        return false;
    }
    return true;
}

/// Hydrate Wave 2.4 hardware cards (`parport_card`, `comedi_card`, `mech_driver_edge`) stored in `patchbay_nodes`.
void hydratePatchbayHardwareNodesFromDb(sqlite3* db, bool pushReflexesNow = false) {
    clearAllParportCards();
    clearAllComediCards();
    clearAllMechDriverNetNodes();
    if (db is null) return;
    foreach (ref nr; loadPatchbayNodesFromDb(db)) {
        if (nr.node_type != "parport_card" && nr.node_type != "comedi_card" && nr.node_type != "mech_driver_edge") {
            continue;
        }
        JSONValue meta = parseJSON("{}");
        try { meta = parseJSON(nr.meta_json); } catch (Exception) { meta = parseJSON("{}"); }
        string diag;
        if (nr.node_type == "parport_card") {
            applyParportCardFromJson(nr.node_id, meta, diag);
        } else if (nr.node_type == "comedi_card") {
            applyComediCardFromJson(nr.node_id, meta, diag);
        } else if (nr.node_type == "mech_driver_edge") {
            applyMechDriverEdgeNodeFromJson(nr.node_id, meta, pushReflexesNow, diag);
        }
    }
}

private void ensurePatchbayPinGlobalOnDb(sqlite3* db, string fqTag, string ioType, string desc) {
    string clean = fqTag.strip();
    if (clean.length == 0) return;
    string fam = "GENERAL";
    string nm  = clean;
    auto dot = clean.indexOf(".");
    if (dot > 0 && dot + 1 < clean.length) {
        fam = sanitizeFamilyIdent(clean[0 .. dot]).toUpper();
        nm  = clean[dot + 1 .. $].strip();
    }
    if (fam.length == 0) fam = "GENERAL";
    if (nm.length == 0) return;

    string upIo = ioType.strip().toUpper();
    bool isBool = (upIo == "DI" || upIo == "DO" || upIo == "BOOL" || upIo.length == 0);
    bool isInput = (upIo == "DI" || upIo == "AI");
    string varType = isBool ? "bool" : "float";
    string initVal = isBool ? "false" : "0";
    string scopeStr = isInput ? "read_only" : "read_write";

    int slot = getGlobalSlotIndexStrict(fam, nm);
    if (slot < 0 && g_mech_shm !is null) {
        slot = registerOrUpdateGlobal(nm, varType, initVal, 0, desc, "patchbay", initVal, 0, false, true, fam, scopeStr);
    }
    if (db !is null) {
        int existingRow = 0;
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=upper(?1) AND lower(name)=lower(?2);", -1, &st, null) == SQLITE_OK && st !is null) {
            sqlite3_bind_text(st, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, nm.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(st) == SQLITE_ROW) existingRow = sqlite3_column_int(st, 0);
            sqlite3_finalize(st);
            st = null;
        }
        if (existingRow == 0) {
            if (sqlite3_prepare_v2(db, "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope) VALUES (?1, ?2, ?3, 0, ?4, 'patchbay', ?3, 0, ?5, ?6);", -1, &st, null) == SQLITE_OK && st !is null) {
                sqlite3_bind_text(st, 1, nm.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, varType.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, initVal.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, desc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 5, fam.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 6, scopeStr.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(st);
                sqlite3_finalize(st);
            }
        }
        if (slot >= 0) markGlobalMetaInDb(slot, true);
    }
    synchronized (g_block_mutex) {
        if (fam != "GENERAL") {
            bool hasFam = false;
            foreach (ref f; g_families) {
                if (sanitizeFamilyIdent(f.name).toUpper() == fam) { hasFam = true; break; }
            }
            if (!hasFam) {
                g_families ~= FamilyDef(fam, "Hardware Patchbay I/O family (" ~ fam ~ ")");
            }
        }
    }
}

private bool readLiveBoolTag(string fqTag, out bool qualityGood) nothrow {
    qualityGood = false;
    try {
        if (g_mech_shm is null || fqTag.length == 0) return false;
        int idx = mech_gvl_find_slot(fqTag.toStringz());
        if (idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return false;
        qualityGood = (g_mech_shm.globals[idx].quality == GVL_QUALITY_GOOD);
        return shmReadSlotBool(&g_mech_shm.globals[idx]) != 0;
    } catch (Throwable) {
        return false;
    }
}

private double readLiveFloatTag(string fqTag, double fallback = 0.0) nothrow {
    try {
        if (g_mech_shm is null || fqTag.length == 0) return fallback;
        int idx = mech_gvl_find_slot(fqTag.toStringz());
        if (idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return fallback;
        return shmReadSlotFloat(&g_mech_shm.globals[idx]);
    } catch (Throwable) {
        return fallback;
    }
}

private long readLiveIntTag(string fqTag, long fallback = 0) nothrow {
    try {
        if (g_mech_shm is null || fqTag.length == 0) return fallback;
        int idx = mech_gvl_find_slot(fqTag.toStringz());
        if (idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return fallback;
        return shmReadSlotInt(&g_mech_shm.globals[idx]);
    } catch (Throwable) {
        return fallback;
    }
}

private void writeLiveBoolTagIfPresent(string fqTag, bool val) nothrow {
    try {
        if (g_mech_shm is null || fqTag.length == 0) return;
        int idx = mech_gvl_find_slot(fqTag.toStringz());
        if (idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
        mech_gvl_set_bool_slot(idx, val ? 1 : 0);
    } catch (Throwable) {}
}

private string dioNodeIdForTag(string tag) {
    string t = tag.strip();
    auto dot = t.indexOf(".");
    if (dot > 0) {
        string fam = t[0 .. dot].toUpper();
        string rest = t[dot + 1 .. $];
        if (fam == "MOTION" && rest.toUpper().startsWith("AXIS")) {
            size_t d2 = rest.indexOf(".");
            if (d2 > 4) {
                string idxStr = rest[4 .. d2];
                return "dio_drive_" ~ idxStr;
            }
            return "dio_drive_0";
        }
        return "dio_" ~ fam.toLower();
    }
    return "dio_io";
}

struct AxisSpotlightDiag {
    string code;
    string tone;
    string badge;
    string text;
}

string describeCia402FaultReason(long errCode, long statusword = 0) pure {
    uint sw16 = cast(uint)(statusword & 0xFFFF);
    string swState = ((sw16 & 0x004F) == 0x000F)
        ? "CiA 402 Fault Reaction Active"
        : (((sw16 & 0x004F) == 0x0008) ? "CiA 402 Fault Latched" : "CiA 402 Drive Fault");
    uint u16 = cast(uint)(errCode & 0xFFFF);
    switch (u16) {
        case 0xFF01: return "BUS LOSS / DISARMED";
        case 0xFF11: return "PP Setpoint Ack Timeout";
        case 0xFF12: return "Homing Error / Timeout";
        case 0x2310, 0x2320: return "Phase Overcurrent · " ~ swState;
        case 0x3210: return "DC Bus Overvoltage · " ~ swState;
        case 0x3220: return "DC Bus Undervoltage · " ~ swState;
        case 0x4210, 0x4310: return "Drive Overtemperature · " ~ swState;
        case 0x7300, 0x7305: return "Encoder / Feedback Fault · " ~ swState;
        case 0x8611: return "Following Error · " ~ swState;
        default:     return swState;
    }
}

AxisSpotlightDiag formatAxisSpotlightDiagnostic(
    int    motionAxisIdx,
    bool   busUp,
    bool   isEnabled,
    bool   isFaulted,
    long   faultCode,
    long   statusword,
    bool   isHomed,
    bool   requireHoming,
    double actualPos,
    double softMin,
    double softMax,
    bool   atTarget,
    bool   isBusy,
    bool   limNeg,
    bool   limPos,
    bool   estop,
    string driveMode = "CIA402",
    string posFeedbackTag = ""
) {
    if (estop || faultCode == -2) {
        return AxisSpotlightDiag(
            "ESTOP", "fault", "▲ E-STOP",
            "E-STOP ACTIVE — Release E-Stop & press Fault Reset"
        );
    }
    uint uCode = cast(uint)(faultCode & 0xFFFF);
    if (isFaulted || faultCode != 0) {
        if (uCode == 0xFF01) {
            return AxisSpotlightDiag(
                "FAULT_BUS_LOSS", "fault", "▲ FAULT 0xFF01",
                "BUS LOSS / DISARMED — Check cable & press Fault Reset"
            );
        }
        if (uCode == 0xFF11) {
            return AxisSpotlightDiag(
                "FAULT_PP_ACK", "fault", "▲ FAULT 0xFF11",
                "0x603F=0xFF11 (CiA 402 PP Setpoint Ack Timeout) — Press Fault Reset"
            );
        }
        if (uCode == 0xFF12) {
            return AxisSpotlightDiag(
                "FAULT_HOMING", "fault", "▲ FAULT 0xFF12",
                "0x603F=0xFF12 (CiA 402 Homing Error / Timeout) — Check home switch & press Fault Reset"
            );
        }
        if (uCode == 0xFF30) {
            return AxisSpotlightDiag(
                "FAULT_VALVE_STALL", "fault", "▲ FAULT 0xFF30",
                "VALVE STALL / NO MOTION — Check cylinder/hydraulic pressure, coils & encoder"
            );
        }
        if (uCode == 0xFF31) {
            return AxisSpotlightDiag(
                "FAULT_FEEDBACK_STALE", "fault", "▲ FAULT 0xFF31",
                "ENCODER / FEEDBACK STALE — Check linear scale wiring & press Fault Reset"
            );
        }
        if (uCode == 0xFF32) {
            return AxisSpotlightDiag(
                "FAULT_MOTOR_SLIP", "fault", "▲ FAULT 0xFF32",
                "MECHANICAL SLIP / CHAIN STALL — Check chain, sprocket, H-bridge & linear scale"
            );
        }
        if (uCode == 0xFF33) {
            return AxisSpotlightDiag(
                "FAULT_MOTOR_RUNAWAY", "fault", "▲ FAULT 0xFF33",
                "RUNAWAY / INVERTED MOTOR OR ENCODER — Check motor polarity & encoder scale sign"
            );
        }
        string hexStr = format("0x%04X", uCode);
        string reason = describeCia402FaultReason(faultCode, statusword);
        return AxisSpotlightDiag(
            "FAULT_DRIVE", "fault", "▲ FAULT " ~ hexStr,
            format("0x603F=%s (%s) — Clear fault & press Fault Reset", hexStr, reason)
        );
    }
    if (driveMode != "CIA402") {
        if (posFeedbackTag.strip().length == 0) {
            return AxisSpotlightDiag(
                "UNWIRED", "warn", "○ UNWIRED",
                "UNWIRED — Connect Position Feedback tag on Patchbay to enable valve positioning"
            );
        }
    } else if (motionAxisIdx < 0) {
        return AxisSpotlightDiag(
            "UNWIRED", "warn", "○ UNWIRED",
            "UNWIRED — Connect Drive IN on Patchbay to enable motion"
        );
    }
    if (limNeg) {
        return AxisSpotlightDiag(
            "HW_LIMIT_MIN", "warn", "⚠ HW LIMIT −",
            "HARDWARE LIMIT MIN — Negative switch active; jog + away"
        );
    }
    if (limPos) {
        return AxisSpotlightDiag(
            "HW_LIMIT_MAX", "warn", "⚠ HW LIMIT +",
            "HARDWARE LIMIT MAX — Positive switch active; jog − away"
        );
    }
    if (requireHoming && !isHomed) {
        return AxisSpotlightDiag(
            "UNHOMED", "warn", "⚠ UNHOMED",
            "UNHOMED — Home required before move"
        );
    }
    double lo = softMin <= softMax ? softMin : softMax;
    double hi = softMin <= softMax ? softMax : softMin;
    if ((hi - lo) > 1e-6 && (!requireHoming || isHomed)) {
        if (actualPos <= lo + 1e-6 && isEnabled) {
            return AxisSpotlightDiag(
                "SOFT_LIMIT_MIN", "warn", "⚠ SOFT LIMIT MIN",
                format("SOFT LIMIT MIN — At lower travel bound (%.4g)", lo)
            );
        }
        if (actualPos >= hi - 1e-6 && isEnabled) {
            return AxisSpotlightDiag(
                "SOFT_LIMIT_MAX", "warn", "⚠ SOFT LIMIT MAX",
                format("SOFT LIMIT MAX — At upper travel bound (%.4g)", hi)
            );
        }
    }
    if (isEnabled) {
        string detail = atTarget ? "At target position" : (isBusy ? "Motion active" : "Holding torque active");
        return AxisSpotlightDiag(
            "ARMED", "ok", "● READY / ARMED",
            "READY / ARMED — " ~ detail
        );
    }
    if (!busUp) {
        return AxisSpotlightDiag(
            "BUS_STANDBY", "warn", "○ STANDBY",
            "BUS STANDBY — Waiting for EtherCAT OP before arming"
        );
    }
    return AxisSpotlightDiag(
        "DISARMED", "idle", "○ SAFE",
        "SAFE / DISARMED — Toggle Torque ARMED to enable"
    );
}

JSONValue buildPatchbayStateJson() {
    ulong nowNs = monotonicNs();
    if (g_mech_shm !is null) {
        patchbayScanDigitalInputEdges(g_mech_shm, nowNs);
    }

    EthercatConfValues ecatConf = readEthercatConfValues();
    string[] candidateNics = listSafeWiredCandidateNics();

    JSONValue discJson = parseJSON("{}");
    string discPath = resolveDiscoveryJsonPath();
    if (discPath.length > 0 && exists(discPath)) {
        try { discJson = parseJSON(readText(discPath)); } catch (Exception) { discJson = parseJSON("{}"); }
    }
    if (discJson.type == JSONType.object && "candidate_ifaces" in discJson && discJson["candidate_ifaces"].type == JSONType.array) {
        foreach (it; discJson["candidate_ifaces"].array) {
            if (it.type == JSONType.string) {
                string c = it.str.strip();
                if (c.length > 0 && !isProtectedManagementIface(c)) {
                    bool seen = false;
                    foreach (ex; candidateNics) {
                        if (ex == c) { seen = true; break; }
                    }
                    if (!seen) candidateNics ~= c;
                }
            }
        }
    }

    bool qDummy = false;
    bool ecatBusUp     = readLiveBoolTag("MOTION.ECAT.BusUp", qDummy);
    long ecatHb        = readLiveIntTag("MOTION.ECAT.Heartbeat", 0);
    long ecatSlavesShm = readLiveIntTag("MOTION.ECAT.SlaveCount", 0);
    long ecatWkcAct    = readLiveIntTag("MOTION.ECAT.WkcActual", 0);
    long ecatWkcExp    = readLiveIntTag("MOTION.ECAT.WkcExpected", 0);
    double ecatJitUs   = readLiveFloatTag("MOTION.ECAT.CycleJitterUs", 0.0);

    // Check heartbeat freshness (<= 3.5 s)
    if (ecatBusUp && g_mech_shm !is null) {
        int hbSlot = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
        if (hbSlot >= 0) {
            ulong upd = g_mech_shm.globals[hbSlot].updated_ns;
            if (upd > 0 && nowNs > upd && (nowNs - upd) > 3_500_000_000UL) {
                ecatBusUp = false;
            }
        }
    }

    string activeIface = ecatConf.configured_iface;
    if (discJson.type == JSONType.object && "active_iface" in discJson && discJson["active_iface"].type == JSONType.string) {
        string ai = discJson["active_iface"].str.strip();
        if (ai.length > 0) activeIface = ai;
    }

    AxisConfigRow[] axisRows;
    EquipmentBundleRow[] bundleRows;
    PatchbayNodeRow[] savedNodes;
    string[] sheetsList;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            axisRows   = loadAxisConfigsFromDb(g_db);
            bundleRows = loadEquipmentBundlesFromDb(g_db);
            savedNodes = loadPatchbayNodesFromDb(g_db);
            sheetsList = loadPatchbaySheetsFromDb(g_db);
        }
    }
    if (sheetsList.length == 0) sheetsList = ["Main Sheet"];

    HalIoPoint[] localIoSnap;
    HalPortConfig[] hostPortSnap;
    string halProf = getHalTargetProfile();
    if (g_hal_mutex !is null) {
        synchronized (g_hal_mutex) {
            localIoSnap  = g_io_points.dup;
            hostPortSnap = g_port_configs.dup;
        }
    }

    PatchbayNodeRow[string] nodeMap;
    foreach (ref nr; savedNodes) {
        nodeMap[nr.node_id] = nr;
    }

    void ensureSheetInList(string s) {
        string clean = sanitizePatchbaySheetName(s);
        foreach (ex; sheetsList) {
            if (ex == clean) return;
        }
        sheetsList ~= clean;
    }

    string sheetForNode(string nid) {
        if (auto p = nid in nodeMap) {
            string sn = sanitizePatchbaySheetName(p.sheet_name);
            ensureSheetInList(sn);
            return sn;
        }
        return sheetsList[0];
    }

    double nextLeftY  = 64.0;
    double nextRightY = 64.0;

    void assignCoords(string nid, bool leftCol, double estHeight, out double px, out double py) {
        if (auto p = nid in nodeMap) {
            px = p.pos_x;
            py = p.pos_y;
            return;
        }
        if (leftCol) {
            px = 64.0;
            py = nextLeftY;
            nextLeftY += estHeight + 32.0;
        } else {
            px = 576.0;
            py = nextRightY;
            nextRightY += estHeight + 32.0;
        }
    }

    string[string] tagOwnerNode;
    string[string] tagOwnerPort;
    bool[string]   claimedHardwareFamilies;
    struct BusAxisOwner {
        string node_id;
        string port_key;
    }
    BusAxisOwner[string] busAxisOwnerMap;

    // 1. Build EtherCAT Drive Nodes (merging discovery JSON + live MOTION.AXIS<N> telemetry)
    JSONValue[] driveNodes;
    bool[int] coveredDriveIdx;

    if (discJson.type == JSONType.object && "slaves" in discJson && discJson["slaves"].type == JSONType.array) {
        foreach (sIdx, sj; discJson["slaves"].array) {
            if (sj.type != JSONType.object) continue;
            int chIdx = cast(int)sIdx;
            if ("slot" in sj && sj["slot"].type == JSONType.integer) {
                int sl = cast(int)sj["slot"].integer;
                if (sl >= 1 && sl <= 8) chIdx = sl - 1;
            }
            coveredDriveIdx[chIdx] = true;
            string nid = format("ecat_drive_%d", chIdx);
            double px, py;
            assignCoords(nid, true, 176.0, px, py);

            string pfx = format("MOTION.AXIS%d.", chIdx);
            bool dRdy = readLiveBoolTag(pfx ~ "Ready",   qDummy);
            bool dEn  = readLiveBoolTag(pfx ~ "Enabled", qDummy);
            bool dFlt = readLiveBoolTag(pfx ~ "Fault",   qDummy);
            long dErr = readLiveIntTag (pfx ~ "ErrorCode", 0);
            long dSw  = readLiveIntTag (pfx ~ "Statusword", 0);
            double dPos = readLiveFloatTag(pfx ~ "ActualPos", 0.0);

            int spr = ecatConf.steps_per_rev > 0 ? ecatConf.steps_per_rev : 10000;
            if ("steps_per_rev" in sj && sj["steps_per_rev"].type == JSONType.integer && sj["steps_per_rev"].integer > 0) {
                spr = cast(int)sj["steps_per_rev"].integer;
            }
            int curMa = ecatConf.motor_current_ma;
            if (curMa <= 0 && "motor_current_ma" in sj && sj["motor_current_ma"].type == JSONType.integer && sj["motor_current_ma"].integer > 0) {
                curMa = cast(int)sj["motor_current_ma"].integer;
            }

            JSONValue dj = parseJSON(sj.toString());
            dj["node_id"]            = JSONValue(nid);
            dj["node_type"]          = JSONValue("ecat_drive");
            dj["sheet_name"]         = JSONValue(sheetForNode(nid));
            dj["motion_axis_idx"]    = JSONValue(chIdx);
            dj["pos_x"]              = JSONValue(px);
            dj["pos_y"]              = JSONValue(py);
            dj["configured_iface"]   = JSONValue(ecatConf.configured_iface);
            dj["active_iface"]       = JSONValue(activeIface);
            dj["bus_up"]             = JSONValue(ecatBusUp);
            dj["steps_per_rev"]      = JSONValue(spr);
            dj["motor_current_ma"]   = JSONValue(curMa);
            if ("min_current_ma" !in dj) dj["min_current_ma"] = JSONValue(500);
            if ("max_current_ma" !in dj) dj["max_current_ma"] = JSONValue(6000);
            dj["live_ready"]         = JSONValue(dRdy);
            dj["live_enabled"]       = JSONValue(dEn);
            dj["live_fault"]         = JSONValue(dFlt);
            dj["live_error_code"]    = JSONValue(dErr);
            dj["live_statusword"]    = JSONValue(dSw);
            dj["live_actual_pulses"] = JSONValue(dPos);
            driveNodes ~= dj;
        }
    }

    // Ensure every referenced ECAT motion_axis_idx (or default channel 0) has a visual EtherCAT drive card even offline
    int[] ensureChannels = [0];
    foreach (ref ar; axisRows) {
        string bId = ar.bus_id.strip().length ? ar.bus_id.strip().toUpper() : "ECAT";
        if (bId == "ECAT" && ar.motion_axis_idx >= 0 && ar.motion_axis_idx <= 7) {
            bool found = false;
            foreach (c; ensureChannels) {
                if (c == ar.motion_axis_idx) { found = true; break; }
            }
            if (!found) ensureChannels ~= ar.motion_axis_idx;
        }
    }
    foreach (chIdx; ensureChannels) {
        if (chIdx in coveredDriveIdx) continue;
        coveredDriveIdx[chIdx] = true;
        string nid = format("ecat_drive_%d", chIdx);
        double px, py;
        assignCoords(nid, true, 176.0, px, py);

        string pfx = format("MOTION.AXIS%d.", chIdx);
        bool dRdy = readLiveBoolTag(pfx ~ "Ready",   qDummy);
        bool dEn  = readLiveBoolTag(pfx ~ "Enabled", qDummy);
        bool dFlt = readLiveBoolTag(pfx ~ "Fault",   qDummy);
        long dErr = readLiveIntTag (pfx ~ "ErrorCode", 0);
        long dSw  = readLiveIntTag (pfx ~ "Statusword", 0);
        double dPos = readLiveFloatTag(pfx ~ "ActualPos", 0.0);

        JSONValue dj = parseJSON("{}");
        dj["node_id"]              = JSONValue(nid);
        dj["node_type"]            = JSONValue("ecat_drive");
        dj["sheet_name"]           = JSONValue(sheetForNode(nid));
        dj["slot"]                 = JSONValue(chIdx + 1);
        dj["motion_axis_idx"]      = JSONValue(chIdx);
        dj["name"]                 = JSONValue("ECR60 / CiA 402");
        dj["vendor"]               = JSONValue("Rtelligent");
        dj["model"]                = JSONValue("ECR60");
        dj["drive_class"]          = JSONValue("open_loop_stepper");
        dj["al_state"]             = JSONValue(ecatBusUp ? "OP" : "OFFLINE");
        dj["pos_x"]                = JSONValue(px);
        dj["pos_y"]                = JSONValue(py);
        dj["configured_iface"]     = JSONValue(ecatConf.configured_iface);
        dj["active_iface"]         = JSONValue(activeIface);
        dj["bus_up"]               = JSONValue(ecatBusUp);
        dj["steps_per_rev"]        = JSONValue(ecatConf.steps_per_rev > 0 ? ecatConf.steps_per_rev : 10000);
        dj["motor_current_ma"]     = JSONValue(ecatConf.motor_current_ma);
        dj["min_current_ma"]       = JSONValue(500);
        dj["max_current_ma"]       = JSONValue(6000);
        dj["supports_current_sdo"] = JSONValue(true);
        dj["supports_steps_sdo"]   = JSONValue(true);
        dj["live_ready"]           = JSONValue(dRdy);
        dj["live_enabled"]         = JSONValue(dEn);
        dj["live_fault"]           = JSONValue(dFlt);
        dj["live_error_code"]      = JSONValue(dErr);
        dj["live_statusword"]      = JSONValue(dSw);
        dj["live_actual_pulses"]   = JSONValue(dPos);
        driveNodes ~= dj;
    }

    // 1b. Build MechLink Rack (P1AM-100/200) Nodes with Pin-Accurate Module DI/DO/AI/AO + [AXIS] Ports
    JSONValue[] mechlinkRacks;
    bool[string] seenMechlinkNids;
    bool[string] seenMechlinkUids;
    JSONValue mlState = parseJSON("{}");
    try { mlState = buildMechLinkStateJson(); } catch (Throwable) { mlState = parseJSON("{}"); }

    void appendMechlinkRackFromJson(JSONValue mn) {
        if (mn.type != JSONType.object) return;
        string uidHex = ("uid_hex" in mn && mn["uid_hex"].type == JSONType.string) ? mn["uid_hex"].str.strip() : "";
        string aliasNm = ("alias_name" in mn && mn["alias_name"].type == JSONType.string) ? mn["alias_name"].str.strip() : "";
        string famNm = ("family_name" in mn && mn["family_name"].type == JSONType.string && mn["family_name"].str.strip().length > 0)
            ? mn["family_name"].str.strip().toUpper()
            : (aliasNm.length > 0 ? sanitizeFamilyIdent(aliasNm).toUpper() : (uidHex.length >= 4 ? "ML_" ~ uidHex[$ - 4 .. $].toUpper() : "P1AM"));
        if (famNm.length == 0) famNm = "P1AM";

        string nid = "";
        foreach (ref nr; savedNodes) {
            if (nr.node_type != "mechlink_rack") continue;
            try {
                auto sm = parseJSON(nr.meta_json);
                if (sm.type == JSONType.object) {
                    string sUid = ("uid_hex" in sm && sm["uid_hex"].type == JSONType.string) ? sm["uid_hex"].str.strip() : "";
                    string sAl  = ("alias_name" in sm && sm["alias_name"].type == JSONType.string) ? sm["alias_name"].str.strip() : "";
                    if ((uidHex.length > 0 && sUid.toLower() == uidHex.toLower()) ||
                        (aliasNm.length > 0 && sAl.toLower() == aliasNm.toLower())) {
                        nid = nr.node_id;
                        break;
                    }
                }
            } catch (Exception) {}
        }
        if (nid.length == 0) {
            string slug = aliasNm.length > 0 ? sanitizeAxisConfigIdent(aliasNm).toLower() : sanitizeAxisConfigIdent(uidHex).toLower();
            if (slug.length == 0) slug = "rack_1";
            nid = "mechlink_" ~ slug;
        }
        if (nid in seenMechlinkNids) return;
        seenMechlinkNids[nid] = true;
        if (uidHex.length > 0) seenMechlinkUids[uidHex.toLower()] = true;
        claimedHardwareFamilies[famNm] = true;

        bool adopted = ("adopted" in mn && mn["adopted"].type == JSONType.true_);
        bool online  = ("online" in mn && mn["online"].type == JSONType.true_);

        string[long] slotNameByIdx;
        JSONValue[] axisPorts;
        int mPortOrdinal = 0;
        if ("slots" in mn && mn["slots"].type == JSONType.array) {
            foreach (sj; mn["slots"].array) {
                if (sj.type != JSONType.object) continue;
                long slIdx = ("slot_idx" in sj && sj["slot_idx"].type == JSONType.integer) ? sj["slot_idx"].integer : 0;
                string mKind = ("module_kind" in sj && sj["module_kind"].type == JSONType.string) ? sj["module_kind"].str.toUpper() : "";
                string mName = ("module_name" in sj && sj["module_name"].type == JSONType.string) ? sj["module_name"].str : "";
                slotNameByIdx[slIdx] = mName;
                string mNameUp = mName.toUpper();
                if (mKind.indexOf("MOTION") >= 0 || mKind.indexOf("PWM") >= 0 ||
                    mNameUp.indexOf("AXIS") >= 0 || mNameUp.indexOf("02AM") >= 0 ||
                    mNameUp.indexOf("STEP") >= 0 || mNameUp.indexOf("POS") >= 0 || mNameUp.indexOf("PWM") >= 0) {
                    string pKey = format("ml_axis_%s_%d", famNm, mPortOrdinal);
                    JSONValue ap = parseJSON("{}");
                    ap["port_key"]        = JSONValue(pKey);
                    ap["bus_id"]          = JSONValue(famNm);
                    ap["motion_axis_idx"] = JSONValue(mPortOrdinal);
                    ap["slot_idx"]        = JSONValue(slIdx);
                    ap["label"]           = JSONValue(format("S%d %s [AXIS]", slIdx, mName.length ? mName : "Motion"));
                    axisPorts ~= ap;
                    busAxisOwnerMap[famNm ~ ":" ~ to!string(mPortOrdinal)] = BusAxisOwner(nid, pKey);
                    mPortOrdinal++;
                }
            }
        }

        JSONValue[] pinArr;
        if ("channels" in mn && mn["channels"].type == JSONType.array) {
            foreach (cj; mn["channels"].array) {
                if (cj.type != JSONType.object) continue;
                string tShort = ("tag_name" in cj && cj["tag_name"].type == JSONType.string && cj["tag_name"].str.strip().length > 0)
                    ? cj["tag_name"].str.strip()
                    : (("default_name" in cj && cj["default_name"].type == JSONType.string) ? cj["default_name"].str.strip() : "");
                if (tShort.length == 0) continue;
                bool isOut = ("is_output" in cj && cj["is_output"].type == JSONType.true_);
                string dt  = ("data_type" in cj && cj["data_type"].type == JSONType.string) ? cj["data_type"].str.toUpper() : "BOOL";
                bool isBool = (dt.indexOf("BOOL") >= 0 || dt == "DI" || dt == "DO");
                string ioType = isBool ? (isOut ? "DO" : "DI") : (isOut ? "AO" : "AI");
                long slIdx = ("slot_idx" in cj && cj["slot_idx"].type == JSONType.integer) ? cj["slot_idx"].integer : 0;
                string fqTag = famNm ~ "." ~ tShort;
                bool qGood = online;
                bool bVal = false;
                double numVal = ("live_val" in cj && (cj["live_val"].type == JSONType.float_ || cj["live_val"].type == JSONType.integer))
                    ? (cj["live_val"].type == JSONType.float_ ? cj["live_val"].floating : cast(double)cj["live_val"].integer)
                    : 0.0;
                if (adopted && g_mech_shm !is null) {
                    if (isBool) bVal = readLiveBoolTag(fqTag, qGood);
                    else numVal = readLiveFloatTag(fqTag, numVal);
                } else {
                    bVal = (numVal != 0.0);
                }
                string modNm = slotNameByIdx.get(slIdx, "");
                JSONValue pj = parseJSON("{}");
                pj["tag"]          = JSONValue(fqTag);
                pj["short_name"]   = JSONValue(tShort);
                pj["label"]        = JSONValue(slIdx > 0 ? format("S%d %s", slIdx, tShort) : tShort);
                pj["module_name"]  = JSONValue(modNm);
                pj["slot_idx"]     = JSONValue(slIdx);
                pj["io_type"]      = JSONValue(ioType);
                pj["is_input"]     = JSONValue(!isOut);
                pj["value"]        = JSONValue(bVal);
                pj["num_val"]      = JSONValue(numVal);
                pj["quality_good"] = JSONValue(qGood);
                pinArr ~= pj;

                tagOwnerNode[fqTag] = nid;
                tagOwnerPort[fqTag] = fqTag;
            }
        }

        double estH = 96.0 + cast(double)(pinArr.length + axisPorts.length) * 26.0;
        double px, py;
        assignCoords(nid, true, estH, px, py);

        JSONValue rj = parseJSON(mn.toString());
        rj["node_id"]     = JSONValue(nid);
        rj["node_type"]   = JSONValue("mechlink_rack");
        rj["sheet_name"]  = JSONValue(sheetForNode(nid));
        rj["family_name"] = JSONValue(famNm);
        rj["title"]       = JSONValue(aliasNm.length > 0 ? ("MechLink · " ~ aliasNm) : ("MechLink · " ~ (("node_model" in mn && mn["node_model"].type == JSONType.string && mn["node_model"].str.length) ? mn["node_model"].str : "P1AM-100/200")));
        rj["pos_x"]       = JSONValue(px);
        rj["pos_y"]       = JSONValue(py);
        rj["pins"]        = JSONValue(pinArr);
        rj["axis_ports"]  = JSONValue(axisPorts);
        mechlinkRacks ~= rj;
    }

    if (mlState.type == JSONType.object) {
        if ("adopted" in mlState && mlState["adopted"].type == JSONType.array) {
            foreach (mn; mlState["adopted"].array) appendMechlinkRackFromJson(mn);
        }
        if ("discovered" in mlState && mlState["discovered"].type == JSONType.array) {
            foreach (mn; mlState["discovered"].array) appendMechlinkRackFromJson(mn);
        }
    }
    // Also surface manually staged / offline `mechlink_rack` canvas cards from `patchbay_nodes`
    foreach (ref nr; savedNodes) {
        if (nr.node_type != "mechlink_rack") continue;
        if (nr.node_id in seenMechlinkNids) continue;
        seenMechlinkNids[nr.node_id] = true;
        JSONValue meta = parseJSON("{}");
        try { meta = parseJSON(nr.meta_json); } catch (Exception) { meta = parseJSON("{}"); }
        if (meta.type != JSONType.object) meta = parseJSON("{}");

        string aliasNm = ("alias_name" in meta && meta["alias_name"].type == JSONType.string && meta["alias_name"].str.strip().length > 0)
            ? meta["alias_name"].str.strip()
            : (("name" in meta && meta["name"].type == JSONType.string) ? meta["name"].str.strip() : "P1AM_RACK_1");
        string famNm = sanitizeFamilyIdent(aliasNm).toUpper();
        if (famNm.length == 0) famNm = "P1AM";
        claimedHardwareFamilies[famNm] = true;

        JSONValue[] pinArr;
        if ("pins" in meta && meta["pins"].type == JSONType.array) {
            foreach (mp; meta["pins"].array) {
                if (mp.type != JSONType.object) continue;
                string pnm = ("name" in mp && mp["name"].type == JSONType.string) ? sanitizeAxisConfigIdent(mp["name"].str) : "";
                if (pnm.length == 0) continue;
                string ioT = ("io_type" in mp && mp["io_type"].type == JSONType.string) ? mp["io_type"].str.toUpper() : "DI";
                bool isIn  = (ioT == "DI" || ioT == "AI");
                string fq  = ("tag" in mp && mp["tag"].type == JSONType.string && mp["tag"].str.strip().length > 0)
                    ? mp["tag"].str.strip() : (famNm ~ "." ~ pnm);
                bool qG = false;
                bool bV = readLiveBoolTag(fq, qG);
                JSONValue pj = parseJSON("{}");
                pj["tag"]          = JSONValue(fq);
                pj["short_name"]   = JSONValue(pnm);
                pj["label"]        = JSONValue(pnm);
                pj["io_type"]      = JSONValue(ioT);
                pj["is_input"]     = JSONValue(isIn);
                pj["value"]        = JSONValue(bV);
                pj["num_val"]      = JSONValue(readLiveFloatTag(fq, bV ? 1.0 : 0.0));
                pj["quality_good"] = JSONValue(qG);
                pinArr ~= pj;
                tagOwnerNode[fq] = nr.node_id;
                tagOwnerPort[fq] = fq;
            }
        } else {
            static immutable string[4] defMlPins = ["S1_DI1", "S1_DI2", "S1_DI3", "S2_DO1"];
            foreach (k, dp; defMlPins) {
                bool isIn = k < 3;
                string ioT = isIn ? "DI" : "DO";
                string fq = famNm ~ "." ~ dp;
                bool qG = false;
                bool bV = readLiveBoolTag(fq, qG);
                JSONValue pj = parseJSON("{}");
                pj["tag"]          = JSONValue(fq);
                pj["short_name"]   = JSONValue(dp);
                pj["label"]        = JSONValue(dp);
                pj["io_type"]      = JSONValue(ioT);
                pj["is_input"]     = JSONValue(isIn);
                pj["value"]        = JSONValue(bV);
                pj["num_val"]      = JSONValue(bV ? 1.0 : 0.0);
                pj["quality_good"] = JSONValue(qG);
                pinArr ~= pj;
                tagOwnerNode[fq] = nr.node_id;
                tagOwnerPort[fq] = fq;
            }
        }

        JSONValue[] axisPorts;
        bool hasMotion = ("has_motion" !in meta) || meta["has_motion"].type == JSONType.true_;
        if (hasMotion) {
            string pKey = format("ml_axis_%s_0", famNm);
            JSONValue ap = parseJSON("{}");
            ap["port_key"]        = JSONValue(pKey);
            ap["bus_id"]          = JSONValue(famNm);
            ap["motion_axis_idx"] = JSONValue(0);
            ap["slot_idx"]        = JSONValue(1);
            ap["label"]           = JSONValue("P1-02AM / Stepper [AXIS]");
            axisPorts ~= ap;
            busAxisOwnerMap[famNm ~ ":0"] = BusAxisOwner(nr.node_id, pKey);
        }

        JSONValue rj = parseJSON("{}");
        rj["node_id"]     = JSONValue(nr.node_id);
        rj["node_type"]   = JSONValue("mechlink_rack");
        rj["sheet_name"]  = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
        rj["uid_hex"]     = JSONValue(("uid_hex" in meta && meta["uid_hex"].type == JSONType.string) ? meta["uid_hex"].str : "");
        rj["alias_name"]  = JSONValue(aliasNm);
        rj["family_name"] = JSONValue(famNm);
        rj["node_model"]  = JSONValue(("node_model" in meta && meta["node_model"].type == JSONType.string) ? meta["node_model"].str : "P1AM-200");
        rj["endpoint"]    = JSONValue(("ip" in meta && meta["ip"].type == JSONType.string) ? meta["ip"].str : (("endpoint" in meta && meta["endpoint"].type == JSONType.string) ? meta["endpoint"].str : "10.78.0.140"));
        rj["io_ifname"]   = JSONValue(("io_ifname" in meta && meta["io_ifname"].type == JSONType.string) ? meta["io_ifname"].str : "");
        rj["adopted"]     = JSONValue(false);
        rj["online"]      = JSONValue(false);
        rj["title"]       = JSONValue("MechLink · " ~ aliasNm);
        rj["pos_x"]       = JSONValue(nr.pos_x);
        rj["pos_y"]       = JSONValue(nr.pos_y);
        rj["pins"]        = JSONValue(pinArr);
        rj["axis_ports"]  = JSONValue(axisPorts);
        rj["meta"]        = meta;
        ensureSheetInList(nr.sheet_name);
        mechlinkRacks ~= rj;
    }

    // 1c. Build Mech-Mini Field Nodes (UDP / USB COBS)
    JSONValue[] mechMiniNodes;
    bool[string] seenMechMiniNids;
    JSONValue mmState = parseJSON("{}");
    try { mmState = buildMechMiniStateJson(); } catch (Throwable) { mmState = parseJSON("{}"); }

    void appendMechMiniFromJson(JSONValue dn) {
        if (dn.type != JSONType.object) return;
        string uidHex = ("uid_hex" in dn && dn["uid_hex"].type == JSONType.string) ? dn["uid_hex"].str.strip() : "";
        string aliasNm = ("alias_name" in dn && dn["alias_name"].type == JSONType.string) ? dn["alias_name"].str.strip() : "";
        string famNm = ("family_name" in dn && dn["family_name"].type == JSONType.string && dn["family_name"].str.strip().length > 0)
            ? dn["family_name"].str.strip().toUpper()
            : (aliasNm.length > 0 ? sanitizeFamilyIdent(aliasNm).toUpper() : (uidHex.length >= 4 ? "MINI_" ~ uidHex[$ - 4 .. $].toUpper() : "MINI"));
        if (famNm.length == 0) famNm = "MINI";

        string nid = "";
        foreach (ref nr; savedNodes) {
            if (nr.node_type != "mech_mini") continue;
            try {
                auto sm = parseJSON(nr.meta_json);
                if (sm.type == JSONType.object) {
                    string sUid = ("uid_hex" in sm && sm["uid_hex"].type == JSONType.string) ? sm["uid_hex"].str.strip() : "";
                    string sAl  = ("alias_name" in sm && sm["alias_name"].type == JSONType.string) ? sm["alias_name"].str.strip() : "";
                    if ((uidHex.length > 0 && sUid.toLower() == uidHex.toLower()) ||
                        (aliasNm.length > 0 && sAl.toLower() == aliasNm.toLower())) {
                        nid = nr.node_id;
                        break;
                    }
                }
            } catch (Exception) {}
        }
        if (nid.length == 0) {
            string slug = aliasNm.length > 0 ? sanitizeAxisConfigIdent(aliasNm).toLower() : sanitizeAxisConfigIdent(uidHex).toLower();
            if (slug.length == 0) slug = "node_1";
            nid = "mech_mini_" ~ slug;
        }
        if (nid in seenMechMiniNids) return;
        seenMechMiniNids[nid] = true;
        claimedHardwareFamilies[famNm] = true;

        bool adopted = ("adopted" in dn && dn["adopted"].type == JSONType.true_);
        bool online  = ("online" in dn && dn["online"].type == JSONType.true_);

        JSONValue[] pinArr;
        if ("channels" in dn && dn["channels"].type == JSONType.array) {
            foreach (cj; dn["channels"].array) {
                if (cj.type != JSONType.object) continue;
                string mode = ("mode" in cj && cj["mode"].type == JSONType.string) ? cj["mode"].str.toUpper() : "DI";
                if (mode == "DISABLED") continue;
                string tShort = ("tag_name" in cj && cj["tag_name"].type == JSONType.string && cj["tag_name"].str.strip().length > 0)
                    ? cj["tag_name"].str.strip()
                    : (("term_label" in cj && cj["term_label"].type == JSONType.string) ? sanitizeAxisConfigIdent(cj["term_label"].str) : "");
                if (tShort.length == 0) continue;
                bool isIn = (mode == "DI" || mode == "AI");
                bool isBool = (mode == "DI" || mode == "DO");
                string fqTag = famNm ~ "." ~ tShort;
                bool qGood = online;
                bool bVal = false;
                double numVal = ("live_val" in cj && (cj["live_val"].type == JSONType.float_ || cj["live_val"].type == JSONType.integer))
                    ? (cj["live_val"].type == JSONType.float_ ? cj["live_val"].floating : cast(double)cj["live_val"].integer)
                    : 0.0;
                if (adopted && g_mech_shm !is null) {
                    if (isBool) bVal = readLiveBoolTag(fqTag, qGood);
                    else numVal = readLiveFloatTag(fqTag, numVal);
                } else {
                    bVal = (numVal != 0.0);
                }
                string termLbl = ("term_label" in cj && cj["term_label"].type == JSONType.string && cj["term_label"].str.length > 0)
                    ? cj["term_label"].str : tShort;
                JSONValue pj = parseJSON("{}");
                pj["tag"]          = JSONValue(fqTag);
                pj["short_name"]   = JSONValue(tShort);
                pj["label"]        = JSONValue(termLbl ~ " (" ~ tShort ~ ")");
                pj["io_type"]      = JSONValue(mode);
                pj["is_input"]     = JSONValue(isIn);
                pj["value"]        = JSONValue(bVal);
                pj["num_val"]      = JSONValue(numVal);
                pj["quality_good"] = JSONValue(qGood);
                pinArr ~= pj;

                tagOwnerNode[fqTag] = nid;
                tagOwnerPort[fqTag] = fqTag;
            }
        }

        JSONValue[] axisPorts;
        long stpCnt = ("stepper_count" in dn && dn["stepper_count"].type == JSONType.integer) ? dn["stepper_count"].integer : 0;
        if (stpCnt > 0) {
            string pKey = format("mm_axis_%s_0", famNm);
            JSONValue ap = parseJSON("{}");
            ap["port_key"]        = JSONValue(pKey);
            ap["bus_id"]          = JSONValue(famNm);
            ap["motion_axis_idx"] = JSONValue(0);
            ap["label"]           = JSONValue("PUL/DIR Stepper [AXIS]");
            axisPorts ~= ap;
            busAxisOwnerMap[famNm ~ ":0"] = BusAxisOwner(nid, pKey);
        }

        double estH = 88.0 + cast(double)(pinArr.length + axisPorts.length) * 26.0;
        double px, py;
        assignCoords(nid, true, estH, px, py);

        JSONValue mj = parseJSON(dn.toString());
        mj["node_id"]     = JSONValue(nid);
        mj["node_type"]   = JSONValue("mech_mini");
        mj["sheet_name"]  = JSONValue(sheetForNode(nid));
        mj["family_name"] = JSONValue(famNm);
        mj["title"]       = JSONValue("Mech-Mini · " ~ (aliasNm.length ? aliasNm : (("board_name" in dn && dn["board_name"].type == JSONType.string) ? dn["board_name"].str : uidHex)));
        mj["pos_x"]       = JSONValue(px);
        mj["pos_y"]       = JSONValue(py);
        mj["pins"]        = JSONValue(pinArr);
        mj["axis_ports"]  = JSONValue(axisPorts);
        mechMiniNodes ~= mj;
    }

    if (mmState.type == JSONType.object) {
        if ("adopted" in mmState && mmState["adopted"].type == JSONType.array) {
            foreach (dn; mmState["adopted"].array) appendMechMiniFromJson(dn);
        }
        if ("discovered" in mmState && mmState["discovered"].type == JSONType.array) {
            foreach (dn; mmState["discovered"].array) appendMechMiniFromJson(dn);
        }
    }
    foreach (ref nr; savedNodes) {
        if (nr.node_type != "mech_mini") continue;
        if (nr.node_id in seenMechMiniNids) continue;
        seenMechMiniNids[nr.node_id] = true;
        JSONValue meta = parseJSON("{}");
        try { meta = parseJSON(nr.meta_json); } catch (Exception) { meta = parseJSON("{}"); }
        if (meta.type != JSONType.object) meta = parseJSON("{}");
        string aliasNm = ("alias_name" in meta && meta["alias_name"].type == JSONType.string && meta["alias_name"].str.strip().length > 0)
            ? meta["alias_name"].str.strip() : "MINI_1";
        string famNm = sanitizeFamilyIdent(aliasNm).toUpper();
        if (famNm.length == 0) famNm = "MINI_1";
        claimedHardwareFamilies[famNm] = true;

        JSONValue[] pinArr;
        static immutable string[6] defMmPins = ["DI_0", "DI_1", "DI_2", "DO_0", "DO_1", "AI_0"];
        foreach (dp; defMmPins) {
            bool isIn = dp.startsWith("DI") || dp.startsWith("AI");
            string ioT = dp[0 .. 2];
            string fq = famNm ~ "." ~ dp;
            bool qG = false;
            bool bV = readLiveBoolTag(fq, qG);
            JSONValue pj = parseJSON("{}");
            pj["tag"]          = JSONValue(fq);
            pj["short_name"]   = JSONValue(dp);
            pj["label"]        = JSONValue(dp);
            pj["io_type"]      = JSONValue(ioT);
            pj["is_input"]     = JSONValue(isIn);
            pj["value"]        = JSONValue(bV);
            pj["num_val"]      = JSONValue(readLiveFloatTag(fq, bV ? 1.0 : 0.0));
            pj["quality_good"] = JSONValue(qG);
            pinArr ~= pj;
            tagOwnerNode[fq] = nr.node_id;
            tagOwnerPort[fq] = fq;
        }
        JSONValue mj = parseJSON("{}");
        mj["node_id"]     = JSONValue(nr.node_id);
        mj["node_type"]   = JSONValue("mech_mini");
        mj["sheet_name"]  = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
        mj["alias_name"]  = JSONValue(aliasNm);
        mj["family_name"] = JSONValue(famNm);
        mj["board_name"]  = JSONValue(("board_name" in meta && meta["board_name"].type == JSONType.string) ? meta["board_name"].str : "Controllino / P1AM / Opta");
        mj["endpoint"]    = JSONValue(("endpoint" in meta && meta["endpoint"].type == JSONType.string) ? meta["endpoint"].str : "10.78.0.120");
        mj["adopted"]     = JSONValue(false);
        mj["online"]      = JSONValue(false);
        mj["title"]       = JSONValue("Mech-Mini · " ~ aliasNm);
        mj["pos_x"]       = JSONValue(nr.pos_x);
        mj["pos_y"]       = JSONValue(nr.pos_y);
        mj["pins"]        = JSONValue(pinArr);
        mj["axis_ports"]  = JSONValue((JSONValue[]).init);
        mj["meta"]        = meta;
        ensureSheetInList(nr.sheet_name);
        mechMiniNodes ~= mj;
    }

    // 1d. Build Onboard Local Digital I/O & Relays Node (`hal_io_points` / `Mech-Driver`)
    JSONValue[] localIoNodes;
    bool hasSavedLocalIo = ("local_dio_0" in nodeMap) !is null;
    if (localIoSnap.length > 0 || hasSavedLocalIo) {
        string nid = "local_dio_0";
        JSONValue[] pinArr;
        if (localIoSnap.length > 0) {
            foreach (ref pt; localIoSnap) {
                string ptUp = pt.point.strip().toUpper();
                if (ptUp.length == 0) continue;
                bool isIn = (pt.direction.toUpper() == "IN" || pt.io_type.toUpper() == "DI" || pt.io_type.toUpper() == "AI" ||
                             ptUp.startsWith("DI") || ptUp.startsWith("AI")) &&
                            !ptUp.startsWith("DO") && !ptUp.startsWith("AO");
                string ioT = pt.io_type.strip().length ? pt.io_type.strip().toUpper() : (isIn ? "DI" : "DO");
                string fqTag = pt.mirror_global.strip().length > 0 ? pt.mirror_global.strip() : (ioT ~ "." ~ ptUp);
                bool qGood = (halProf != "NONE");
                bool bVal = (pt.state != 0);
                if (pt.mirror_global.strip().length > 0 && g_mech_shm !is null) {
                    bool shmQ = false;
                    bool shmB = readLiveBoolTag(fqTag, shmQ);
                    if (shmQ) { bVal = shmB; qGood = true; }
                }
                JSONValue pj = parseJSON("{}");
                pj["point"]         = JSONValue(ptUp);
                pj["tag"]           = JSONValue(fqTag);
                pj["mirror_global"] = JSONValue(pt.mirror_global);
                pj["label"]         = JSONValue(pt.description.strip().length ? (ptUp ~ " · " ~ pt.description.strip()) : ptUp);
                pj["io_type"]       = JSONValue(ioT);
                pj["is_input"]      = JSONValue(isIn);
                pj["value"]         = JSONValue(bVal);
                pj["num_val"]       = JSONValue(isFinite(pt.analog_value) ? pt.analog_value : (bVal ? 1.0 : 0.0));
                pj["quality_good"]  = JSONValue(qGood);
                pinArr ~= pj;

                tagOwnerNode[fqTag] = nid;
                tagOwnerPort[fqTag] = fqTag;
            }
        } else {
            static immutable string[8] defLoc = ["DI_0", "DI_1", "DI_2", "DI_3", "DO_0", "DO_1", "DO_2", "DO_3"];
            foreach (ptUp; defLoc) {
                bool isIn = ptUp.startsWith("DI");
                string ioT = isIn ? "DI" : "DO";
                string fqTag = ioT ~ "." ~ ptUp;
                bool qG = false;
                bool bV = readLiveBoolTag(fqTag, qG);
                JSONValue pj = parseJSON("{}");
                pj["point"]         = JSONValue(ptUp);
                pj["tag"]           = JSONValue(fqTag);
                pj["mirror_global"] = JSONValue("");
                pj["label"]         = JSONValue(ptUp);
                pj["io_type"]       = JSONValue(ioT);
                pj["is_input"]      = JSONValue(isIn);
                pj["value"]         = JSONValue(bV);
                pj["num_val"]       = JSONValue(bV ? 1.0 : 0.0);
                pj["quality_good"]  = JSONValue(qG);
                pinArr ~= pj;
                tagOwnerNode[fqTag] = nid;
                tagOwnerPort[fqTag] = fqTag;
            }
        }

        double estH = 76.0 + cast(double)pinArr.length * 26.0;
        double px, py;
        assignCoords(nid, true, estH, px, py);

        JSONValue lj = parseJSON("{}");
        lj["node_id"]     = JSONValue(nid);
        lj["node_type"]   = JSONValue("local_io");
        lj["sheet_name"]  = JSONValue(sheetForNode(nid));
        lj["hal_profile"] = JSONValue(halProf);
        lj["title"]       = JSONValue("Onboard Digital I/O & Relays (" ~ (halProf != "NONE" ? halProf : "Local GPIO") ~ ")");
        lj["pos_x"]       = JSONValue(px);
        lj["pos_y"]       = JSONValue(py);
        lj["pins"]        = JSONValue(pinArr);
        localIoNodes ~= lj;
    }

    // 1e. Host Ports Inventory (`Hardware Matrix` + candidate NICs) & Port/Remote Fieldbus Nodes
    JSONValue[] hostPortsJson;
    bool[string] seenHostPortIds;
    void addHostPortEntry(string pid, string ptype, string role, string aliasStr) {
        string clean = pid.strip();
        if (clean.length == 0 || (clean in seenHostPortIds)) return;
        seenHostPortIds[clean] = true;
        JSONValue hp = parseJSON("{}");
        hp["port_id"]       = JSONValue(clean);
        hp["port_type"]     = JSONValue(ptype);
        hp["role"]          = JSONValue(role);
        hp["logical_alias"] = JSONValue(aliasStr);
        hostPortsJson ~= hp;
    }
    foreach (ref hp; hostPortSnap) {
        addHostPortEntry(hp.port_id, hp.port_type, hp.role, hp.logical_alias);
    }
    foreach (cn; candidateNics) {
        addHostPortEntry(cn, "ETHERNET_NIC", "DEDICATED_IO_CANDIDATE", cn);
    }
    addHostPortEntry("/dev/ttyS0",   "SERIAL_UART", "SERIAL", "serial0");
    addHostPortEntry("/dev/ttyS1",   "SERIAL_UART", "SERIAL", "serial1");
    addHostPortEntry("/dev/ttyUSB0", "SERIAL_UART", "RS485_USB", "serial_usb0");
    addHostPortEntry("/dev/ttyACM0", "SERIAL_UART", "CDC_ACM", "serial_acm0");
    addHostPortEntry("can0",         "CAN_BUS",     "SOCKETCAN", "can0");

    // 1f. Remote / Fieldbus Port-Bound Device Nodes stored in `patchbay_nodes`
    JSONValue[] remoteNodes;
    foreach (ref nr; savedNodes) {
        if (nr.node_type != "remote_ip" && nr.node_type != "port_device") continue;
        JSONValue meta = parseJSON("{}");
        try { meta = parseJSON(nr.meta_json); } catch (Exception) { meta = parseJSON("{}"); }
        if (meta.type != JSONType.object) meta = parseJSON("{}");

        string devName = ("name" in meta && meta["name"].type == JSONType.string && meta["name"].str.strip().length > 0)
            ? meta["name"].str.strip() : nr.node_id;
        string famNm = sanitizeFamilyIdent(devName).toUpper();
        if (famNm.length == 0) famNm = "MODBUS";

        JSONValue[] pinArr;
        if ("pins" in meta && meta["pins"].type == JSONType.array) {
            foreach (mp; meta["pins"].array) {
                if (mp.type != JSONType.object) continue;
                string pnm = ("name" in mp && mp["name"].type == JSONType.string) ? sanitizeAxisConfigIdent(mp["name"].str) : "";
                if (pnm.length == 0) continue;
                string ioT = ("io_type" in mp && mp["io_type"].type == JSONType.string) ? mp["io_type"].str.toUpper() : "DI";
                string addr = ("addr" in mp && mp["addr"].type == JSONType.string) ? mp["addr"].str
                    : (("addr" in mp && mp["addr"].type == JSONType.integer) ? to!string(mp["addr"].integer) : "");
                bool isIn = (ioT == "DI" || ioT == "AI");
                string fq = ("tag" in mp && mp["tag"].type == JSONType.string && mp["tag"].str.strip().length > 0)
                    ? mp["tag"].str.strip() : (famNm ~ "." ~ pnm);
                bool qG = false;
                bool bV = readLiveBoolTag(fq, qG);
                JSONValue pj = parseJSON("{}");
                pj["name"]         = JSONValue(pnm);
                pj["tag"]          = JSONValue(fq);
                pj["label"]        = JSONValue(addr.length ? format("%s (@%s)", pnm, addr) : pnm);
                pj["addr"]         = JSONValue(addr);
                pj["io_type"]      = JSONValue(ioT);
                pj["is_input"]     = JSONValue(isIn);
                pj["value"]        = JSONValue(bV);
                pj["num_val"]      = JSONValue(readLiveFloatTag(fq, bV ? 1.0 : 0.0));
                pj["quality_good"] = JSONValue(qG);
                pinArr ~= pj;

                tagOwnerNode[fq] = nr.node_id;
                tagOwnerPort[fq] = fq;
            }
        }

        JSONValue rj = parseJSON("{}");
        rj["node_id"]      = JSONValue(nr.node_id);
        rj["node_type"]    = JSONValue("remote_ip");
        rj["sheet_name"]   = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
        rj["pos_x"]        = JSONValue(nr.pos_x);
        rj["pos_y"]        = JSONValue(nr.pos_y);
        rj["name"]         = JSONValue(devName);
        rj["family_name"]  = JSONValue(famNm);
        rj["port_binding"] = JSONValue(("port_binding" in meta && meta["port_binding"].type == JSONType.string) ? meta["port_binding"].str : "IP:Port");
        rj["ip"]           = JSONValue(("ip" in meta && meta["ip"].type == JSONType.string) ? meta["ip"].str : "192.0.2.50");
        rj["port"]         = JSONValue(("port" in meta && meta["port"].type == JSONType.integer) ? meta["port"].integer : 502L);
        rj["protocol"]     = JSONValue(("protocol" in meta && meta["protocol"].type == JSONType.string) ? meta["protocol"].str : "MODBUS_TCP");
        rj["notes"]        = JSONValue(("notes" in meta && meta["notes"].type == JSONType.string) ? meta["notes"].str : "");
        rj["pins"]         = JSONValue(pinArr);
        rj["meta"]         = meta;
        ensureSheetInList(nr.sheet_name);
        remoteNodes ~= rj;
    }

    // 1g. Wave 2.4 Hardware Nodes: Parallel Port (`parport_card`), Comedi PCI/PCIe (`comedi_card`),
    //     and Networked Mech-Driver EGW-3001 (`mech_driver_edge`)
    JSONValue discoveredParports = scanParportDevicesJson();
    JSONValue discoveredComedi   = scanComediDevicesJson();
    JSONValue discoveredEdge     = discoverMechDriverNetNodesJson("", 20);

    JSONValue[] parportNodes;
    JSONValue[] comediNodes;
    JSONValue[] mechDriverEdgeNodes;

    foreach (ref nr; savedNodes) {
        if (nr.node_type != "parport_card" && nr.node_type != "comedi_card" && nr.node_type != "mech_driver_edge") continue;
        JSONValue meta = parseJSON("{}");
        try { meta = parseJSON(nr.meta_json); } catch (Exception) { meta = parseJSON("{}"); }
        if (meta.type != JSONType.object) meta = parseJSON("{}");
        ensureSheetInList(nr.sheet_name);

        JSONValue makeHwPin(string fq, string shortNm, string lbl, string ioT, bool isIn) {
            bool qG = false;
            bool bV = readLiveBoolTag(fq, qG);
            JSONValue pj = parseJSON("{}");
            pj["tag"]          = JSONValue(fq);
            pj["short_name"]   = JSONValue(shortNm);
            pj["label"]        = JSONValue(lbl);
            pj["io_type"]      = JSONValue(ioT);
            pj["is_input"]     = JSONValue(isIn);
            pj["value"]        = JSONValue(bV);
            pj["num_val"]      = JSONValue(readLiveFloatTag(fq, bV ? 1.0 : 0.0));
            pj["quality_good"] = JSONValue(qG);
            tagOwnerNode[fq]   = nr.node_id;
            tagOwnerPort[fq]   = fq;
            return pj;
        }

        if (nr.node_type == "parport_card") {
            int pIdx = ("port_index" in meta && meta["port_index"].type == JSONType.integer) ? cast(int)meta["port_index"].integer : 0;
            string pfx = ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string && meta["tag_prefix"].str.strip().length > 0)
                ? sanitizeFamilyIdent(meta["tag_prefix"].str).toUpper() : format("LPT%d", pIdx);
            string pMode = ("port_mode" in meta && meta["port_mode"].type == JSONType.string) ? meta["port_mode"].str.strip().toUpper() : "SPP_OUT";
            claimedHardwareFamilies[pfx] = true;
            uint diCnt = pMode == "PS2_BYTE_IN" ? 13 : (pMode == "EPP_BIDIR" ? 8 : 5);
            uint doCnt = pMode == "PS2_BYTE_IN" ? 4  : (pMode == "EPP_BIDIR" ? 8 : 12);
            JSONValue[] pArr;
            for (uint i = 0; i < diCnt; ++i) {
                string sn = format("DI_%u", i);
                pArr ~= makeHwPin(pfx ~ "." ~ sn, sn, sn, "DI", true);
            }
            for (uint i = 0; i < doCnt; ++i) {
                string sn = format("DO_%u", i);
                pArr ~= makeHwPin(pfx ~ "." ~ sn, sn, sn, "DO", false);
            }
            for (uint e = 0; e < 2; ++e) {
                string ek = e == 0 ? "enc0" : "enc1";
                if (ek in meta && meta[ek].type == JSONType.object && "enabled" in meta[ek] &&
                    (meta[ek]["enabled"].type == JSONType.true_ || (meta[ek]["enabled"].type == JSONType.integer && meta[ek]["enabled"].integer != 0))) {
                    string sn = format("ENC%u_POS", e);
                    pArr ~= makeHwPin(pfx ~ "." ~ sn, sn, format("MPG %u Pos", e), "AI", true);
                }
            }
            JSONValue cj = parseJSON("{}");
            cj["node_id"]     = JSONValue(nr.node_id);
            cj["node_type"]   = JSONValue("parport_card");
            cj["sheet_name"]  = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
            cj["pos_x"]       = JSONValue(nr.pos_x);
            cj["pos_y"]       = JSONValue(nr.pos_y);
            cj["title"]       = JSONValue(format("Parallel Port · %s (%s)", pfx, pMode));
            cj["family_name"] = JSONValue(pfx);
            cj["port_mode"]   = JSONValue(pMode);
            cj["dev_path"]    = JSONValue(("dev_path" in meta && meta["dev_path"].type == JSONType.string) ? meta["dev_path"].str : format("/dev/parport%d", pIdx));
            cj["pins"]        = JSONValue(pArr);
            cj["meta"]        = meta;
            parportNodes ~= cj;
        } else if (nr.node_type == "comedi_card") {
            int mIdx = ("minor_index" in meta && meta["minor_index"].type == JSONType.integer) ? cast(int)meta["minor_index"].integer : 0;
            string pfx = ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string && meta["tag_prefix"].str.strip().length > 0)
                ? sanitizeFamilyIdent(meta["tag_prefix"].str).toUpper() : format("DAQ%d", mIdx);
            string brd = ("board_name" in meta && meta["board_name"].type == JSONType.string && meta["board_name"].str.strip().length > 0)
                ? meta["board_name"].str.strip() : "PCI-1752 / Comedi DAQ";
            claimedHardwareFamilies[pfx] = true;
            uint diCnt  = ("di_count" in meta && meta["di_count"].type == JSONType.integer) ? cast(uint)meta["di_count"].integer : 0;
            uint doCnt  = ("do_count" in meta && meta["do_count"].type == JSONType.integer) ? cast(uint)meta["do_count"].integer : 16;
            uint aiCnt  = ("ai_count" in meta && meta["ai_count"].type == JSONType.integer) ? cast(uint)meta["ai_count"].integer : 0;
            uint aoCnt  = ("ao_count" in meta && meta["ao_count"].type == JSONType.integer) ? cast(uint)meta["ao_count"].integer : 0;
            uint cntCnt = ("cnt_count" in meta && meta["cnt_count"].type == JSONType.integer) ? cast(uint)meta["cnt_count"].integer : 0;
            if (diCnt > 64) diCnt = 64;
            if (doCnt > 64) doCnt = 64;
            JSONValue[] pArr;
            for (uint i = 0; i < diCnt; ++i)  pArr ~= makeHwPin(format("%s.DI_%u", pfx, i),  format("DI_%u", i),  format("DI %u", i),  "DI", true);
            for (uint i = 0; i < doCnt; ++i)  pArr ~= makeHwPin(format("%s.DO_%u", pfx, i),  format("DO_%u", i),  format("DO %u", i),  "DO", false);
            for (uint i = 0; i < aiCnt; ++i)  pArr ~= makeHwPin(format("%s.AI_%u", pfx, i),  format("AI_%u", i),  format("AI %u", i),  "AI", true);
            for (uint i = 0; i < aoCnt; ++i)  pArr ~= makeHwPin(format("%s.AO_%u", pfx, i),  format("AO_%u", i),  format("AO %u", i),  "AO", false);
            for (uint i = 0; i < cntCnt; ++i) pArr ~= makeHwPin(format("%s.CNT%u_POS", pfx, i), format("CNT%u_POS", i), format("CNT %u", i), "AI", true);
            JSONValue cj = parseJSON("{}");
            cj["node_id"]     = JSONValue(nr.node_id);
            cj["node_type"]   = JSONValue("comedi_card");
            cj["sheet_name"]  = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
            cj["pos_x"]       = JSONValue(nr.pos_x);
            cj["pos_y"]       = JSONValue(nr.pos_y);
            cj["title"]       = JSONValue(format("Comedi · %s (%s)", pfx, brd));
            cj["family_name"] = JSONValue(pfx);
            cj["board_name"]  = JSONValue(brd);
            cj["dev_path"]    = JSONValue(("dev_path" in meta && meta["dev_path"].type == JSONType.string) ? meta["dev_path"].str : format("/dev/comedi%d", mIdx));
            cj["pins"]        = JSONValue(pArr);
            cj["meta"]        = meta;
            comediNodes ~= cj;
        } else if (nr.node_type == "mech_driver_edge") {
            string pfx = ("tag_prefix" in meta && meta["tag_prefix"].type == JSONType.string && meta["tag_prefix"].str.strip().length > 0)
                ? sanitizeFamilyIdent(meta["tag_prefix"].str).toUpper() : "EGW0";
            string hostIp = ("host_ip" in meta && meta["host_ip"].type == JSONType.string && meta["host_ip"].str.strip().length > 0)
                ? meta["host_ip"].str.strip() : "127.0.0.1";
            long port = ("port" in meta && meta["port"].type == JSONType.integer) ? meta["port"].integer : 12110L;
            claimedHardwareFamilies[pfx] = true;
            string[8] pModes = ["DI", "DI", "DI", "DI", "DO", "DO", "DO", "DO"];
            if ("pin_modes" in meta && meta["pin_modes"].type == JSONType.array) {
                foreach (idx, el; meta["pin_modes"].array) {
                    if (idx >= 8) break;
                    if (el.type == JSONType.string) pModes[idx] = el.str.strip().toUpper();
                    else if (el.type == JSONType.integer) pModes[idx] = mdnPinModeToString(cast(ubyte)el.integer);
                }
            }
            JSONValue[] pArr;
            for (uint p = 0; p < 8; ++p) {
                string ioT = pModes[p];
                if (ioT == "UNUSED" || ioT == "DISABLED") continue;
                bool isIn = (ioT == "DI" || ioT == "AI");
                string sn = format("IO_%u", p);
                pArr ~= makeHwPin(pfx ~ "." ~ sn, sn, format("IO_%u (%s)", p, ioT), ioT, isIn);
            }
            for (uint u = 0; u < 2; ++u) {
                string sn = format("UART%u_RX", u);
                pArr ~= makeHwPin(pfx ~ "." ~ sn, sn, format("UART%u RX", u), "AI", true);
            }
            bool qOn = false;
            bool isOnline = readLiveBoolTag(pfx ~ ".ONLINE", qOn);
            JSONValue cj = parseJSON("{}");
            cj["node_id"]     = JSONValue(nr.node_id);
            cj["node_type"]   = JSONValue("mech_driver_edge");
            cj["sheet_name"]  = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
            cj["pos_x"]       = JSONValue(nr.pos_x);
            cj["pos_y"]       = JSONValue(nr.pos_y);
            cj["title"]       = JSONValue(format("EGW-3001 · %s (%s:%d)", pfx, hostIp, port));
            cj["family_name"] = JSONValue(pfx);
            cj["host_ip"]     = JSONValue(hostIp);
            cj["port"]        = JSONValue(port);
            cj["online"]      = JSONValue(isOnline);
            cj["pins"]        = JSONValue(pArr);
            cj["meta"]        = meta;
            mechDriverEdgeNodes ~= cj;
        }
    }

    // 2. Build Digital I/O Block Nodes with Live Pin Boolean States
    struct DioPinItem {
        string tag;
        string label;
        string io_type;
        bool   value;
        double num_val;
        bool   quality_good;
    }
    DioPinItem[][string] groupedPins;
    string[string] groupTitles;
    bool[string] seenPinTags;

    void registerPin(string fqTag, string labelHint = "", bool allowClaimedSkip = true, string ioTypeHint = "DI") {
        string clean = fqTag.strip();
        if (clean.length == 0 || (clean in seenPinTags)) return;
        if (allowClaimedSkip && (clean in tagOwnerNode)) return;
        if (allowClaimedSkip) {
            auto dIdx = clean.indexOf(".");
            if (dIdx > 0) {
                string fUp = clean[0 .. dIdx].toUpper();
                if (fUp != "MOTION" && (fUp in claimedHardwareFamilies)) return;
            }
        }
        seenPinTags[clean] = true;
        string gid = dioNodeIdForTag(clean);
        if (gid !in groupTitles) {
            if (gid.startsWith("dio_drive_")) {
                groupTitles[gid] = "ECR60 Drive " ~ gid["dio_drive_".length .. $] ~ " Inputs";
            } else if (gid == "dio_p1am") {
                groupTitles[gid] = "P1AM-100 / 200 Local 24V DIO";
            } else if (gid == "dio_mechlink") {
                groupTitles[gid] = "MechLink Smart Edge DIO";
            } else if (gid == "dio_mini") {
                groupTitles[gid] = "Mech-Mini Field DIO";
            } else if (gid == "dio_net") {
                groupTitles[gid] = "Network / Peer Digital Inputs";
            } else {
                groupTitles[gid] = "Controller Digital I/O (" ~ gid["dio_".length .. $].toUpper() ~ ")";
            }
        }
        bool qGood = false;
        bool bVal  = readLiveBoolTag(clean, qGood);
        double nVal = readLiveFloatTag(clean, bVal ? 1.0 : 0.0);
        string lbl = labelHint;
        if (lbl.length == 0) {
            auto dot = clean.indexOf(".");
            lbl = (dot >= 0 && dot + 1 < clean.length) ? clean[dot + 1 .. $] : clean;
        }
        string ioT = ioTypeHint.strip().length ? ioTypeHint.strip().toUpper() : "DI";
        groupedPins[gid] ~= DioPinItem(clean, lbl, ioT, bVal, nVal, qGood);
    }

    // Seed standard ECR60 In3..In6 pins for each discovered drive channel
    foreach (chIdx; ensureChannels) {
        foreach (inNum; 3 .. 7) {
            registerPin(format("MOTION.AXIS%d.In%d", chIdx, inNum), format("DI%d (In%d)", inNum, inNum), false, "DI");
        }
    }

    // Scan live SHM for all candidate digital input boolean slots not already owned by a hardware rack card
    if (g_mech_shm !is null) {
        uint nG = g_mech_shm.header.num_globals;
        if (nG > MECH_MAX_GLOBALS) nG = cast(uint)MECH_MAX_GLOBALS;
        for (uint i = 0; i < nG; ++i) {
            const(ShmVarSlot)* slot = &g_mech_shm.globals[i];
            if (!isCandidateDigitalInputSlot(slot)) continue;
            char[80] tagBuf;
            formatCanonicalSlotTagNogc(slot, tagBuf);
            size_t tLen = strlen(tagBuf.ptr);
            if (tLen > 0) {
                registerPin(tagBuf[0 .. tLen].idup, "", true, "DI");
            }
        }
    }

    // Also include any custom tag bound on an axis_config or equipment_bundles row if no hardware card already owns that pin
    foreach (ref ar; axisRows) {
        if (ar.pin_home_tag.strip().length > 0    && (ar.pin_home_tag.strip() !in tagOwnerNode))    registerPin(ar.pin_home_tag,    "", false, "DI");
        if (ar.pin_lim_neg_tag.strip().length > 0 && (ar.pin_lim_neg_tag.strip() !in tagOwnerNode)) registerPin(ar.pin_lim_neg_tag, "", false, "DI");
        if (ar.pin_lim_pos_tag.strip().length > 0 && (ar.pin_lim_pos_tag.strip() !in tagOwnerNode)) registerPin(ar.pin_lim_pos_tag, "", false, "DI");
        if (ar.pin_estop_tag.strip().length > 0   && (ar.pin_estop_tag.strip() !in tagOwnerNode))   registerPin(ar.pin_estop_tag,   "", false, "DI");
        if (ar.drive_mode != "CIA402") {
            if (ar.pos_feedback_tag.strip().length > 0 && (ar.pos_feedback_tag.strip() !in tagOwnerNode)) registerPin(ar.pos_feedback_tag, "", false, "AI");
            if (ar.extend_out_tag.strip().length > 0   && (ar.extend_out_tag.strip() !in tagOwnerNode))   registerPin(ar.extend_out_tag,   "", false, "DO");
            if (ar.retract_out_tag.strip().length > 0  && (ar.retract_out_tag.strip() !in tagOwnerNode))  registerPin(ar.retract_out_tag,  "", false, "DO");
            if (ar.fast_out_tag.strip().length > 0     && (ar.fast_out_tag.strip() !in tagOwnerNode))     registerPin(ar.fast_out_tag,     "", false, "DO");
            if (ar.prop_out_tag.strip().length > 0     && (ar.prop_out_tag.strip() !in tagOwnerNode))     registerPin(ar.prop_out_tag,     "", false, "AO");
            if (ar.pwm_out_tag.strip().length > 0      && (ar.pwm_out_tag.strip() !in tagOwnerNode))      registerPin(ar.pwm_out_tag,      "", false, "AO");
            if (ar.fwd_out_tag.strip().length > 0      && (ar.fwd_out_tag.strip() !in tagOwnerNode))      registerPin(ar.fwd_out_tag,      "", false, "DO");
            if (ar.rev_out_tag.strip().length > 0      && (ar.rev_out_tag.strip() !in tagOwnerNode))      registerPin(ar.rev_out_tag,      "", false, "DO");
            if (ar.brake_out_tag.strip().length > 0    && (ar.brake_out_tag.strip() !in tagOwnerNode))    registerPin(ar.brake_out_tag,    "", false, "DO");
        }
    }
    foreach (ref br; bundleRows) {
        JSONValue pinsObj = parseJSON("{}");
        try { pinsObj = parseJSON(br.pins_json); } catch (Exception) {}
        foreach (pk; pinKeysForBundleKind(br.bundle_kind)) {
            string tg;
            bool inv;
            parseBundlePinSpec(pinsObj, pk, tg, inv);
            if (tg.length > 0 && (tg !in tagOwnerNode)) {
                string ioH = (pk.endsWith("_do")) ? "DO"
                    : ((pk.endsWith("_ao") || pk == "rpm_cmd_out") ? "AO"
                    : ((pk == "pv_in" || pk == "rpm_actual_in" || pk == "temp_in") ? "AI" : "DI"));
                registerPin(tg, "", false, ioH);
            }
        }
    }

    string[] dioGroupKeys = groupedPins.keys;
    dioGroupKeys.sort();
    JSONValue[] dioBlocks;
    foreach (gid; dioGroupKeys) {
        auto pins = groupedPins[gid];
        pins.sort!((a, b) => a.tag < b.tag);
        double estH = 64.0 + cast(double)pins.length * 28.0;
        double px, py;
        assignCoords(gid, true, estH, px, py);

        JSONValue[] pinArr;
        foreach (ref p; pins) {
            bool isIn = (p.io_type == "DI" || p.io_type == "AI");
            JSONValue pj = parseJSON("{}");
            pj["tag"]          = JSONValue(p.tag);
            pj["label"]        = JSONValue(p.label);
            pj["io_type"]      = JSONValue(p.io_type);
            pj["is_input"]     = JSONValue(isIn);
            pj["value"]        = JSONValue(p.value);
            pj["num_val"]      = JSONValue(p.num_val);
            pj["quality_good"] = JSONValue(p.quality_good);
            pinArr ~= pj;
        }
        JSONValue bj = parseJSON("{}");
        bj["node_id"]    = JSONValue(gid);
        bj["node_type"]  = JSONValue("dio_block");
        bj["sheet_name"] = JSONValue(sheetForNode(gid));
        bj["title"]      = JSONValue(groupTitles.get(gid, gid));
        bj["pos_x"]      = JSONValue(px);
        bj["pos_y"]      = JSONValue(py);
        bj["pins"]       = JSONValue(pinArr);
        dioBlocks ~= bj;
    }

    // 3. Build Axis Supervisor Nodes + Equipment Bundle Nodes + Derived Typed Wires
    JSONValue[] axesArr;
    JSONValue[] bundlesArr;
    JSONValue[] wiresArr;
    foreach (ref ar; axisRows) {
        string nid = "axis_" ~ ar.name;
        double px, py;
        assignCoords(nid, false, 248.0, px, py);

        string pfx = "AXIS." ~ ar.name ~ ".";
        bool axEn      = readLiveBoolTag (pfx ~ "IsEnabled",  qDummy);
        bool axCmdEn   = readLiveBoolTag (pfx ~ "Enable",     qDummy);
        bool axFlt     = readLiveBoolTag (pfx ~ "IsFaulted",  qDummy);
        long axFltCode = readLiveIntTag  (pfx ~ "FaultCode",  0);
        bool axHomed   = readLiveBoolTag (pfx ~ "IsHomed",    qDummy);
        double axActP  = readLiveFloatTag(pfx ~ "ActualPos",  0.0);
        double axActV  = readLiveFloatTag(pfx ~ "ActualVel",  0.0);
        double axTgtP  = readLiveFloatTag(pfx ~ "TargetPos",  0.0);
        bool axAtTgt   = readLiveBoolTag (pfx ~ "AtTarget",   qDummy);
        bool axInPos   = readLiveBoolTag (pfx ~ "InPos",      qDummy);
        bool axBusy    = readLiveBoolTag (pfx ~ "IsBusy",     qDummy);
        long axMode    = readLiveIntTag  (pfx ~ "Mode",       0);
        bool swHome    = readLiveBoolTag (pfx ~ "HomeSwitch", qDummy);
        bool swNeg     = readLiveBoolTag (pfx ~ "LimNeg",     qDummy);
        bool swPos     = readLiveBoolTag (pfx ~ "LimPos",     qDummy);
        bool swEstop   = readLiveBoolTag (pfx ~ "EStop",      qDummy);

        JSONValue aj = axisConfigRowToJson(ar);
        aj["node_id"]    = JSONValue(nid);
        aj["node_type"]  = JSONValue("axis_supervisor");
        aj["sheet_name"] = JSONValue(sheetForNode(nid));
        aj["pos_x"]      = JSONValue(px);
        aj["pos_y"]      = JSONValue(py);

        long motSw = (ar.drive_mode == "CIA402" && ar.motion_axis_idx >= 0 && ar.motion_axis_idx <= 7)
            ? readLiveIntTag(format("MOTION.AXIS%d.Statusword", ar.motion_axis_idx), 0)
            : 0;
        AxisSpotlightDiag diag = formatAxisSpotlightDiagnostic(
            ar.motion_axis_idx,
            ar.drive_mode == "CIA402" ? ecatBusUp : true,
            axEn,
            axFlt,
            axFltCode,
            motSw,
            axHomed,
            ar.require_homing != 0,
            axActP,
            ar.soft_min,
            ar.soft_max,
            axAtTgt || axInPos,
            axBusy,
            swNeg,
            swPos,
            swEstop,
            ar.drive_mode,
            ar.pos_feedback_tag
        );

        JSONValue tel = parseJSON("{}");
        tel["IsEnabled"]  = JSONValue(axEn);
        tel["Enable"]     = JSONValue(axCmdEn);
        tel["IsFaulted"]  = JSONValue(axFlt);
        tel["FaultCode"]  = JSONValue(axFltCode);
        tel["Statusword"] = JSONValue(motSw);
        tel["IsHomed"]    = JSONValue(axHomed);
        tel["ActualPos"]  = JSONValue(axActP);
        tel["ActualVel"]  = JSONValue(axActV);
        tel["TargetPos"]  = JSONValue(axTgtP);
        tel["AtTarget"]   = JSONValue(axAtTgt);
        tel["InPos"]      = JSONValue(axInPos);
        tel["IsBusy"]     = JSONValue(axBusy);
        tel["Mode"]       = JSONValue(axMode);
        tel["HomeSwitch"] = JSONValue(swHome);
        tel["LimNeg"]     = JSONValue(swNeg);
        tel["LimPos"]     = JSONValue(swPos);
        tel["EStop"]      = JSONValue(swEstop);
        tel["diag_code"]  = JSONValue(diag.code);
        tel["diag_tone"]  = JSONValue(diag.tone);
        tel["diag_badge"] = JSONValue(diag.badge);
        tel["diag_text"]  = JSONValue(diag.text);
        aj["telemetry"]   = tel;
        axesArr ~= aj;

        if (ar.drive_mode == "CIA402" && ar.motion_axis_idx >= 0 && ar.motion_axis_idx <= 7) {
            string busIdUp = ar.bus_id.strip().length ? ar.bus_id.strip().toUpper() : "ECAT";
            string fromNode = format("ecat_drive_%d", ar.motion_axis_idx);
            string fromPort = format("axis_ch_%d", ar.motion_axis_idx);
            if (busIdUp != "ECAT") {
                string bKey = busIdUp ~ ":" ~ to!string(ar.motion_axis_idx);
                if (auto bow = bKey in busAxisOwnerMap) {
                    fromNode = bow.node_id;
                    fromPort = bow.port_key;
                }
            }
            JSONValue w = parseJSON("{}");
            w["id"]              = JSONValue("w_drv_" ~ ar.name);
            w["wire_type"]       = JSONValue("drive_channel");
            w["bus_id"]          = JSONValue(busIdUp);
            w["from_node"]       = JSONValue(fromNode);
            w["from_port"]       = JSONValue(fromPort);
            w["to_node"]         = JSONValue(nid);
            w["to_port"]         = JSONValue("drive_in");
            w["motion_axis_idx"] = JSONValue(ar.motion_axis_idx);
            w["invert"]          = JSONValue(ar.invert_dir != 0);
            wiresArr ~= w;
        }

        void appendDioWire(string portKey, string tagVal, int invFlag) {
            string cleanTag = tagVal.strip();
            if (cleanTag.length == 0) return;
            string srcNode = (cleanTag in tagOwnerNode) ? tagOwnerNode[cleanTag] : dioNodeIdForTag(cleanTag);
            string srcPort = (cleanTag in tagOwnerPort) ? tagOwnerPort[cleanTag] : cleanTag;
            JSONValue w = parseJSON("{}");
            w["id"]        = JSONValue("w_" ~ portKey ~ "_" ~ ar.name);
            w["wire_type"] = JSONValue("dio_pin");
            w["tag"]       = JSONValue(cleanTag);
            w["from_node"] = JSONValue(srcNode);
            w["from_port"] = JSONValue(srcPort);
            w["to_node"]   = JSONValue(nid);
            w["to_port"]   = JSONValue(portKey);
            w["invert"]    = JSONValue(invFlag != 0);
            wiresArr ~= w;
        }

        if (ar.drive_mode == "VALVE_2COIL" || ar.drive_mode == "VALVE_PROP_AO" || ar.drive_mode == "MOTOR_PWM_DIR") {
            appendDioWire("pos_feedback", ar.pos_feedback_tag, 0);
            if (ar.drive_mode == "VALVE_2COIL") {
                appendDioWire("extend_out",  ar.extend_out_tag,  0);
                appendDioWire("retract_out", ar.retract_out_tag, 0);
                appendDioWire("fast_out",    ar.fast_out_tag,    0);
            } else if (ar.drive_mode == "VALVE_PROP_AO") {
                appendDioWire("prop_out",    ar.prop_out_tag,    0);
            } else {
                appendDioWire("pwm_out",     ar.pwm_out_tag,     0);
                appendDioWire("fwd_out",     ar.fwd_out_tag,     0);
                appendDioWire("rev_out",     ar.rev_out_tag,     0);
                appendDioWire("brake_out",   ar.brake_out_tag,   0);
            }
        }

        appendDioWire("home",    ar.pin_home_tag,    ar.pin_home_invert);
        appendDioWire("lim_neg", ar.pin_lim_neg_tag, ar.pin_lim_neg_invert);
        appendDioWire("lim_pos", ar.pin_lim_pos_tag, ar.pin_lim_pos_invert);
        appendDioWire("estop",   ar.pin_estop_tag,   ar.pin_estop_invert);
    }

    // 3b. Build Equipment Bundle Nodes (`CYLINDER`, `PRIMEMOVER`, `LOOP`) + Derived Typed Wires
    foreach (ref br; bundleRows) {
        string nid = "bundle_" ~ br.bundle_name;
        double px = br.canvas_x;
        double py = br.canvas_y;
        string sh = sanitizePatchbaySheetName(br.sheet_name);
        if (auto p = nid in nodeMap) {
            px = p.pos_x;
            py = p.pos_y;
            sh = sanitizePatchbaySheetName(p.sheet_name);
        } else if (!isFinite(px) || !isFinite(py) || (px == 760.0 && py == 140.0 && nextRightY > 64.0)) {
            assignCoords(nid, false, 224.0, px, py);
        } else {
            nextRightY = (py + 256.0 > nextRightY) ? (py + 256.0) : nextRightY;
        }
        ensureSheetInList(sh);

        JSONValue bj = equipmentBundleRowToJson(br);
        bj["node_id"]    = JSONValue(nid);
        bj["node_type"]  = JSONValue("equipment_bundle");
        bj["sheet_name"] = JSONValue(sh);
        bj["pos_x"]      = JSONValue(px);
        bj["pos_y"]      = JSONValue(py);
        bj["canvas_x"]   = JSONValue(px);
        bj["canvas_y"]   = JSONValue(py);

        JSONValue bTel = parseJSON("{}");
        if (br.bundle_kind == "CYLINDER") {
            string pfx = "CYL." ~ br.bundle_name ~ ".";
            bTel["CmdExtend"]   = JSONValue(readLiveBoolTag(pfx ~ "CmdExtend",   qDummy));
            bTel["CmdRetract"]  = JSONValue(readLiveBoolTag(pfx ~ "CmdRetract",  qDummy));
            bTel["IsExtended"]  = JSONValue(readLiveBoolTag(pfx ~ "IsExtended",  qDummy));
            bTel["IsRetracted"] = JSONValue(readLiveBoolTag(pfx ~ "IsRetracted", qDummy));
            bTel["IsMoving"]    = JSONValue(readLiveBoolTag(pfx ~ "IsMoving",    qDummy));
            bTel["StrokeMs"]    = JSONValue(readLiveIntTag (pfx ~ "StrokeMs",    0));
            bTel["Fault"]       = JSONValue(readLiveBoolTag(pfx ~ "Fault",       qDummy));
            bTel["FaultCode"]   = JSONValue(readLiveIntTag (pfx ~ "FaultCode",   0));
        } else if (br.bundle_kind == "PRIMEMOVER") {
            string pfx = "MOVER." ~ br.bundle_name ~ ".";
            bTel["CmdRun"]    = JSONValue(readLiveBoolTag (pfx ~ "CmdRun",    qDummy));
            bTel["TargetRpm"] = JSONValue(readLiveFloatTag(pfx ~ "TargetRpm", 0.0));
            bTel["State"]     = JSONValue(readLiveIntTag  (pfx ~ "State",     0));
            bTel["ActualRpm"] = JSONValue(readLiveFloatTag(pfx ~ "ActualRpm", 0.0));
            bTel["AtSpeed"]   = JSONValue(readLiveBoolTag (pfx ~ "AtSpeed",   qDummy));
            bTel["Temp"]      = JSONValue(readLiveFloatTag(pfx ~ "Temp",      0.0));
            bTel["Fault"]     = JSONValue(readLiveBoolTag (pfx ~ "Fault",     qDummy));
            bTel["FaultCode"] = JSONValue(readLiveIntTag  (pfx ~ "FaultCode", 0));
        } else {
            string pfx = "LOOP." ~ br.bundle_name ~ ".";
            bTel["Enable"]    = JSONValue(readLiveBoolTag (pfx ~ "Enable",    qDummy));
            bTel["Setpoint"]  = JSONValue(readLiveFloatTag(pfx ~ "Setpoint",  0.0));
            bTel["Kp"]        = JSONValue(readLiveFloatTag(pfx ~ "Kp",        0.0));
            bTel["Ki"]        = JSONValue(readLiveFloatTag(pfx ~ "Ki",        0.0));
            bTel["Kd"]        = JSONValue(readLiveFloatTag(pfx ~ "Kd",        0.0));
            bTel["ActualPv"]  = JSONValue(readLiveFloatTag(pfx ~ "ActualPv",  0.0));
            bTel["OutputPct"] = JSONValue(readLiveFloatTag(pfx ~ "OutputPct", 0.0));
            bTel["InBand"]    = JSONValue(readLiveBoolTag (pfx ~ "InBand",    qDummy));
            bTel["Fault"]     = JSONValue(readLiveBoolTag (pfx ~ "Fault",     qDummy));
            bTel["FaultCode"] = JSONValue(readLiveIntTag  (pfx ~ "FaultCode", 0));
        }
        bj["telemetry"] = bTel;
        bundlesArr ~= bj;

        JSONValue pinsObj = parseJSON("{}");
        try { pinsObj = parseJSON(br.pins_json); } catch (Exception) {}
        foreach (pk; pinKeysForBundleKind(br.bundle_kind)) {
            string cleanTag;
            bool inv;
            parseBundlePinSpec(pinsObj, pk, cleanTag, inv);
            if (cleanTag.length == 0) continue;
            string srcNode = (cleanTag in tagOwnerNode) ? tagOwnerNode[cleanTag] : dioNodeIdForTag(cleanTag);
            string srcPort = (cleanTag in tagOwnerPort) ? tagOwnerPort[cleanTag] : cleanTag;
            JSONValue w = parseJSON("{}");
            w["id"]        = JSONValue("w_eb_" ~ br.bundle_name ~ "_" ~ pk);
            w["wire_type"] = JSONValue("dio_pin");
            w["tag"]       = JSONValue(cleanTag);
            w["from_node"] = JSONValue(srcNode);
            w["from_port"] = JSONValue(srcPort);
            w["to_node"]   = JSONValue(nid);
            w["to_port"]   = JSONValue(pk);
            w["invert"]    = JSONValue(inv);
            wiresArr ~= w;
        }
    }

    // 4. All saved node coordinates + sheet_name map for client round-tripping
    JSONValue[] nodesJsonArr;
    foreach (ref nr; savedNodes) {
        JSONValue nj = parseJSON("{}");
        nj["node_id"]    = JSONValue(nr.node_id);
        nj["node_type"]  = JSONValue(nr.node_type);
        nj["sheet_name"] = JSONValue(sanitizePatchbaySheetName(nr.sheet_name));
        nj["pos_x"]      = JSONValue(nr.pos_x);
        nj["pos_y"]      = JSONValue(nr.pos_y);
        try {
            nj["meta"] = parseJSON(nr.meta_json);
        } catch (Exception) {
            nj["meta"] = parseJSON("{}");
        }
        nodesJsonArr ~= nj;
    }

    JSONValue[] sheetsJsonArr;
    foreach (sn; sheetsList) sheetsJsonArr ~= JSONValue(sn);

    JSONValue[] candJson;
    foreach (cn; candidateNics) candJson ~= JSONValue(cn);

    JSONValue ecatObj = parseJSON("{}");
    ecatObj["configured_iface"] = JSONValue(ecatConf.configured_iface);
    ecatObj["active_iface"]     = JSONValue(activeIface);
    ecatObj["cycle_us"]         = JSONValue(ecatConf.cycle_us);
    ecatObj["motor_current_ma"] = JSONValue(ecatConf.motor_current_ma);
    ecatObj["steps_per_rev"]    = JSONValue(ecatConf.steps_per_rev);
    ecatObj["bus_up"]           = JSONValue(ecatBusUp);
    ecatObj["heartbeat"]        = JSONValue(ecatHb);
    ecatObj["slave_count"]      = JSONValue(ecatSlavesShm);
    ecatObj["wkc_actual"]       = JSONValue(ecatWkcAct);
    ecatObj["wkc_expected"]     = JSONValue(ecatWkcExp);
    ecatObj["cycle_jitter_us"]  = JSONValue(ecatJitUs);
    ecatObj["candidate_ifaces"] = JSONValue(candJson);
    ecatObj["ecat_installed"]   = JSONValue(exists(resolveEcatBinPath()));

    JSONValue root = parseJSON("{}");
    root["ok"]              = JSONValue(true);
    root["server_mono_ms"]  = JSONValue(nowNs / 1_000_000UL);
    root["sheets"]          = JSONValue(sheetsJsonArr);
    root["ethercat"]        = ecatObj;
    root["drives"]          = JSONValue(driveNodes);
    root["dio_blocks"]      = JSONValue(dioBlocks);
    root["mechlink_racks"]  = JSONValue(mechlinkRacks);
    root["mech_mini_nodes"] = JSONValue(mechMiniNodes);
    root["local_io_nodes"]         = JSONValue(localIoNodes);
    root["parport_nodes"]          = JSONValue(parportNodes);
    root["comedi_nodes"]           = JSONValue(comediNodes);
    root["mech_driver_edge_nodes"] = JSONValue(mechDriverEdgeNodes);
    root["discovered_parports"]    = discoveredParports;
    root["discovered_comedi"]      = discoveredComedi;
    root["discovered_edge_nodes"]  = discoveredEdge;
    root["host_ports"]             = JSONValue(hostPortsJson);
    root["axes"]              = JSONValue(axesArr);
    root["equipment_bundles"] = JSONValue(bundlesArr);
    root["remote_devices"]    = JSONValue(remoteNodes);
    root["wires"]             = JSONValue(wiresArr);
    root["saved_nodes"]       = JSONValue(nodesJsonArr);
    return root;
}

// ============================================================================
// PHASE 2.3: Stage Validation, Diff Compiler & IEC 60204-1 Bumpless Deploy
// ============================================================================

struct PatchbayDiffItem {
    string target;
    string field;
    string before;
    string after;
    string summary;
}

struct StagedPatchbayPlan {
    bool                 valid = true;
    string[]             errors;
    string[]             warnings;
    string[]             armed_axes;
    string[]             armed_bundles;
    bool                 requires_ecat_restart = false;
    bool                 has_ecat_section      = false;
    bool                 has_sheets            = false;
    string[]             cur_sheets;
    string[]             next_sheets;
    EthercatConfValues   cur_ecat;
    EthercatConfValues   next_ecat;
    AxisConfigRow[]      cur_axes;
    AxisConfigRow[]      next_axes;
    string[]             deleted_axes;
    string[]             affected_axes;
    EquipmentBundleRow[] cur_bundles;
    EquipmentBundleRow[] next_bundles;
    string[]             deleted_bundles;
    string[]             affected_bundles;
    PatchbayNodeRow[]    next_nodes;
    string[]             deleted_nodes;
    PatchbayDiffItem[]   diffs;
}

private void appendDiff(ref StagedPatchbayPlan plan, string target, string field, string before, string after, string summary) {
    if (before == after) return;
    plan.diffs ~= PatchbayDiffItem(target, field, before, after, summary);
}

private string fmtDblDiff(double v) {
    if (!isFinite(v)) return "0";
    return format("%.6g", v);
}

private void markAffectedAxis(ref StagedPatchbayPlan plan, string name) {
    if (name.length == 0) return;
    foreach (a; plan.affected_axes) {
        if (a == name) return;
    }
    plan.affected_axes ~= name;
}

private void markAffectedBundle(ref StagedPatchbayPlan plan, string name) {
    if (name.length == 0) return;
    foreach (b; plan.affected_bundles) {
        if (b == name) return;
    }
    plan.affected_bundles ~= name;
}

private bool isBundleCurrentlyArmedInShm(string bundleName, string bundleKind) nothrow {
    try {
        bool q = false;
        if (bundleKind == "PRIMEMOVER") {
            string pfx = "MOVER." ~ bundleName ~ ".";
            bool cmdRun = readLiveBoolTag(pfx ~ "CmdRun", q);
            long st = readLiveIntTag(pfx ~ "State", 0);
            return cmdRun || (st >= 1 && st <= 5);
        }
        if (bundleKind == "LOOP") {
            string pfx = "LOOP." ~ bundleName ~ ".";
            return readLiveBoolTag(pfx ~ "Enable", q);
        }
        string pfx = "CYL." ~ bundleName ~ ".";
        return readLiveBoolTag(pfx ~ "IsMoving", q) ||
               readLiveBoolTag(pfx ~ "CmdExtend", q) ||
               readLiveBoolTag(pfx ~ "CmdRetract", q);
    } catch (Throwable) {
        return false;
    }
}

private bool isAxisCurrentlyArmedInShm(string axisName, int motionAxisIdx, out bool isMoving) nothrow {
    isMoving = false;
    try {
        bool q = false;
        string pfx = "AXIS." ~ axisName ~ ".";
        bool isEn  = readLiveBoolTag(pfx ~ "IsEnabled", q);
        bool cmdEn = readLiveBoolTag(pfx ~ "Enable",    q);
        double vel = readLiveFloatTag(pfx ~ "ActualVel", 0.0);
        if (fabs(vel) > 1e-3) isMoving = true;

        bool drvEn = false;
        if (motionAxisIdx >= 0 && motionAxisIdx <= 7) {
            string mpfx = "MOTION.AXIS" ~ cast(char)('0' + motionAxisIdx) ~ ".";
            drvEn = readLiveBoolTag(mpfx ~ "Enabled", q) || readLiveBoolTag(mpfx ~ "Enable", q);
            double rVel = readLiveFloatTag(mpfx ~ "ActualVel", 0.0);
            if (fabs(rVel) > 1.0) isMoving = true;
        }
        return isEn || cmdEn || drvEn;
    } catch (Throwable) {
        return false;
    }
}

StagedPatchbayPlan compilePatchbayStagePlan(JSONValue jb) {
    StagedPatchbayPlan plan;
    if (jb.type != JSONType.object) {
        plan.valid = false;
        plan.errors ~= "Expected JSON object payload";
        return plan;
    }

    plan.cur_ecat  = readEthercatConfValues();
    plan.next_ecat = plan.cur_ecat;

    PatchbayNodeRow[] existingNodes;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            plan.cur_axes    = loadAxisConfigsFromDb(g_db);
            plan.cur_bundles = loadEquipmentBundlesFromDb(g_db);
            existingNodes    = loadPatchbayNodesFromDb(g_db);
            plan.cur_sheets  = loadPatchbaySheetsFromDb(g_db);
        }
    }
    if (plan.cur_sheets.length == 0) plan.cur_sheets = ["Main Sheet"];

    if ("sheets" in jb && jb["sheets"].type == JSONType.array) {
        plan.has_sheets = true;
        bool[string] seenSheets;
        foreach (sv; jb["sheets"].array) {
            if (sv.type == JSONType.string && sv.str.strip().length > 0) {
                string s = sanitizePatchbaySheetName(sv.str);
                if (s !in seenSheets) {
                    seenSheets[s] = true;
                    plan.next_sheets ~= s;
                }
            }
        }
        if (plan.next_sheets.length == 0) plan.next_sheets ~= "Main Sheet";
        if (plan.cur_sheets != plan.next_sheets) {
            import std.string : join;
            appendDiff(plan, "patchbay_sheets", "sheets",
                plan.cur_sheets.join(", "), plan.next_sheets.join(", "),
                format("Update Patchbay sheets (%d -> %d)", plan.cur_sheets.length, plan.next_sheets.length));
        }
    } else {
        plan.next_sheets = plan.cur_sheets.dup;
    }

    AxisConfigRow[string] curAxisMap;
    foreach (ref ca; plan.cur_axes) {
        curAxisMap[ca.name] = ca;
    }

    // 1. Deleted axes
    bool[string] deletedSet;
    if ("deleted_axes" in jb && jb["deleted_axes"].type == JSONType.array) {
        foreach (dv; jb["deleted_axes"].array) {
            if (dv.type == JSONType.string) {
                string clean = sanitizeAxisConfigIdent(dv.str);
                if (clean.length > 0 && (clean in curAxisMap) && (clean !in deletedSet)) {
                    deletedSet[clean] = true;
                    plan.deleted_axes ~= clean;
                    markAffectedAxis(plan, clean);
                    appendDiff(plan, "AXIS." ~ clean, "axis_config", "present", "deleted",
                        "Delete Axis Supervisor '" ~ clean ~ "' and release its /dev/shm/mech_gvl slots");
                }
            }
        }
    }

    // 2. EtherCAT conf section
    if ("ethercat" in jb && jb["ethercat"].type == JSONType.object) {
        plan.has_ecat_section = true;
        auto ej = jb["ethercat"];
        if ("configured_iface" in ej && ej["configured_iface"].type == JSONType.string) {
            string reqIf = ej["configured_iface"].str.strip();
            if (reqIf.length > 0) plan.next_ecat.configured_iface = reqIf;
        } else if ("iface" in ej && ej["iface"].type == JSONType.string) {
            string reqIf = ej["iface"].str.strip();
            if (reqIf.length > 0) plan.next_ecat.configured_iface = reqIf;
        }
        if ("motor_current_ma" in ej) {
            if (ej["motor_current_ma"].type == JSONType.integer)
                plan.next_ecat.motor_current_ma = cast(int)ej["motor_current_ma"].integer;
            else if (ej["motor_current_ma"].type == JSONType.float_)
                plan.next_ecat.motor_current_ma = cast(int)ej["motor_current_ma"].floating;
        }
        if ("steps_per_rev" in ej) {
            if (ej["steps_per_rev"].type == JSONType.integer)
                plan.next_ecat.steps_per_rev = cast(int)ej["steps_per_rev"].integer;
            else if (ej["steps_per_rev"].type == JSONType.float_)
                plan.next_ecat.steps_per_rev = cast(int)ej["steps_per_rev"].floating;
        }

        string cif = plan.next_ecat.configured_iface;
        if (cif.toLower() == "auto") {
            plan.next_ecat.configured_iface = "auto";
        } else if (cif.toLower() == "none") {
            plan.next_ecat.configured_iface = "none";
        } else if (!isSafeIfaceToken(cif)) {
            plan.valid = false;
            plan.errors ~= "Invalid EtherCAT interface name '" ~ cif ~ "'";
        } else if (isProtectedManagementIface(cif)) {
            plan.valid = false;
            plan.errors ~= "Refused EtherCAT interface '" ~ cif ~ "': interface carries management LAN / IP traffic";
        }

        if (plan.next_ecat.motor_current_ma < 0 ||
            (plan.next_ecat.motor_current_ma > 0 && plan.next_ecat.motor_current_ma < 500) ||
            plan.next_ecat.motor_current_ma > 6000) {
            plan.valid = false;
            plan.errors ~= "EtherCAT motor_current_ma must be 0 (drive default) or in 500..6000 mA";
        }
        if (plan.next_ecat.steps_per_rev < 200 || plan.next_ecat.steps_per_rev > 256000) {
            plan.valid = false;
            plan.errors ~= "EtherCAT steps_per_rev must be in 200..256000";
        }

        if (plan.cur_ecat.configured_iface != plan.next_ecat.configured_iface) {
            plan.requires_ecat_restart = true;
            appendDiff(plan, "ethercat.conf", "MECH_ECAT_IFACE",
                plan.cur_ecat.configured_iface, plan.next_ecat.configured_iface,
                format("Bind EtherCAT master NIC: %s -> %s (reloads mech-ethercat)", plan.cur_ecat.configured_iface, plan.next_ecat.configured_iface));
        }
        if (plan.cur_ecat.motor_current_ma != plan.next_ecat.motor_current_ma) {
            plan.requires_ecat_restart = true;
            appendDiff(plan, "ethercat.conf", "MECH_ECAT_MOTOR_CURRENT_MA",
                to!string(plan.cur_ecat.motor_current_ma), to!string(plan.next_ecat.motor_current_ma),
                format("Update Pre-Op SDO 0x2000 Peak Current: %d mA -> %d mA (reloads mech-ethercat)", plan.cur_ecat.motor_current_ma, plan.next_ecat.motor_current_ma));
        }
        if (plan.cur_ecat.steps_per_rev != plan.next_ecat.steps_per_rev) {
            plan.requires_ecat_restart = true;
            appendDiff(plan, "ethercat.conf", "MECH_ECAT_STEPS_PER_REV",
                to!string(plan.cur_ecat.steps_per_rev), to!string(plan.next_ecat.steps_per_rev),
                format("Update Pre-Op SDO 0x2001 Drive Steps/Rev: %d -> %d (reloads mech-ethercat)", plan.cur_ecat.steps_per_rev, plan.next_ecat.steps_per_rev));
        }
    }

    // 3. Axes array (merge over existing rows when fields omitted)
    if ("axes" in jb && jb["axes"].type == JSONType.array) {
        bool[string] seenAxisNames;
        foreach (aj; jb["axes"].array) {
            if (aj.type != JSONType.object) {
                plan.valid = false;
                plan.errors ~= "Each entry in axes[] must be a JSON object";
                continue;
            }
            string rawNm = ("name" in aj && aj["name"].type == JSONType.string) ? aj["name"].str : "";
            string cleanNm = sanitizeAxisConfigIdent(rawNm);
            if (cleanNm.length == 0) {
                plan.valid = false;
                plan.errors ~= "Axis name must contain letters, digits, or underscores";
                continue;
            }
            if (cleanNm in deletedSet) continue;
            if (cleanNm in seenAxisNames) {
                plan.valid = false;
                plan.errors ~= "Duplicate axis name '" ~ cleanNm ~ "' in payload";
                continue;
            }
            seenAxisNames[cleanNm] = true;

            AxisConfigRow baseRow = (cleanNm in curAxisMap) ? curAxisMap[cleanNm] : AxisConfigRow.init;
            baseRow.name = cleanNm;
            AxisConfigRow r = parseAxisConfigFromJson(aj, baseRow);
            r.name = cleanNm;

            if (r.mech_calc_enabled != 0) {
                double computedPpu = 0.0;
                string calcErr;
                if (!computeMechanicalPulsesPerUnit(
                        r.drive_steps_per_rev,
                        r.gear_ratio_num,
                        r.gear_ratio_den,
                        r.lead_per_rev,
                        computedPpu,
                        calcErr)) {
                    plan.valid = false;
                    plan.errors ~= "AXIS." ~ cleanNm ~ " mechanical calculator invalid: " ~ calcErr;
                } else {
                    r.pulses_per_unit = computedPpu;
                }
            } else if (!isFinite(r.pulses_per_unit) || fabs(r.pulses_per_unit) <= 1e-9) {
                plan.valid = false;
                plan.errors ~= "AXIS." ~ cleanNm ~ ": pulses_per_unit must be finite and non-zero";
            }

            if (r.motion_axis_idx < -1 || r.motion_axis_idx > 7) {
                plan.valid = false;
                plan.errors ~= format("AXIS.%s: motion_axis_idx (%d) must be -1 (unwired) or in 0..7", cleanNm, r.motion_axis_idx);
            }
            if (!isFinite(r.soft_min) || !isFinite(r.soft_max) || r.soft_max <= r.soft_min) {
                plan.valid = false;
                plan.errors ~= format("AXIS.%s: soft_max (%g) must be > soft_min (%g)", cleanNm, r.soft_max, r.soft_min);
            }
            if (!isFinite(r.max_vel) || r.max_vel <= 0.0 || !isFinite(r.default_vel) || r.default_vel <= 0.0 || r.default_vel > r.max_vel) {
                plan.valid = false;
                plan.errors ~= format("AXIS.%s: default_vel (%g) must be > 0 and <= max_vel (%g)", cleanNm, r.default_vel, r.max_vel);
            }
            if (!isFinite(r.max_accel) || r.max_accel <= 0.0 || !isFinite(r.max_decel) || r.max_decel <= 0.0) {
                plan.valid = false;
                plan.errors ~= format("AXIS.%s: max_accel and max_decel must be > 0", cleanNm);
            }
            if (r.motor_current_ma < 0 || (r.motor_current_ma > 0 && r.motor_current_ma < 500) || r.motor_current_ma > 6000) {
                plan.valid = false;
                plan.errors ~= format("AXIS.%s: motor_current_ma (%d) must be 0 or in 500..6000 mA", cleanNm, r.motor_current_ma);
            }
            if (r.drive_mode != "CIA402") {
                if (!isFinite(r.pos_feedback_scale) || fabs(r.pos_feedback_scale) <= 1e-12) {
                    plan.valid = false;
                    plan.errors ~= format("AXIS.%s: pos_feedback_scale must be finite and non-zero", cleanNm);
                }
                if (!isFinite(r.in_pos_band) || r.in_pos_band < 0.0 || !isFinite(r.approach_window) || r.approach_window < 0.0) {
                    plan.valid = false;
                    plan.errors ~= format("AXIS.%s: in_pos_band and approach_window must be >= 0", cleanNm);
                }
                if (r.stall_timeout_ms < 0) {
                    plan.valid = false;
                    plan.errors ~= format("AXIS.%s: stall_timeout_ms must be >= 0", cleanNm);
                }
            }

            plan.next_axes ~= r;
        }

        // Preserve any existing axes not mentioned in `axes[]` and not in `deleted_axes` IF partial_axes == true;
        // otherwise if caller sent full canvas `axes[]` snapshot, treat `axes[]` as authoritative unless `merge_axes` is true.
        bool mergeUnspecified = ("merge_axes" in jb && jb["merge_axes"].type == JSONType.true_);
        if (mergeUnspecified) {
            foreach (ref ca; plan.cur_axes) {
                if ((ca.name !in seenAxisNames) && (ca.name !in deletedSet)) {
                    plan.next_axes ~= ca;
                }
            }
        } else {
            foreach (ref ca; plan.cur_axes) {
                if ((ca.name !in seenAxisNames) && (ca.name !in deletedSet)) {
                    plan.deleted_axes ~= ca.name;
                    deletedSet[ca.name] = true;
                    markAffectedAxis(plan, ca.name);
                    appendDiff(plan, "AXIS." ~ ca.name, "axis_config", "present", "deleted",
                        "Delete Axis Supervisor '" ~ ca.name ~ "'");
                }
            }
        }
    } else {
        foreach (ref ca; plan.cur_axes) {
            if (ca.name !in deletedSet) {
                plan.next_axes ~= ca;
            }
        }
    }

    if (plan.next_axes.length > MAX_SUPERVISED_AXES) {
        plan.valid = false;
        plan.errors ~= format("Exceeded maximum supervised axes (%d > %d)", plan.next_axes.length, MAX_SUPERVISED_AXES);
    }

    // 4. Duplicate Drive-Channel Conflict Guard across enabled wired CIA402 axes (scoped per bus_id)
    string[string] channelOwner;
    foreach (ref r; plan.next_axes) {
        if (r.enabled_cfg == 0 || r.drive_mode != "CIA402" || r.motion_axis_idx < 0) continue;
        string busKey = (r.bus_id.strip().length ? r.bus_id.strip().toUpper() : "ECAT") ~ ":" ~ to!string(r.motion_axis_idx);
        if (auto prevOwner = busKey in channelOwner) {
            plan.valid = false;
            plan.errors ~= format(
                "Duplicate drive channel conflict: axes '%s' and '%s' both bind %s AXIS%d",
                *prevOwner, r.name, (r.bus_id.strip().length ? r.bus_id.strip().toUpper() : "ECAT"), r.motion_axis_idx
            );
        } else {
            channelOwner[busKey] = r.name;
        }
    }

    // 5. Compute per-axis configuration diffs
    foreach (ref r; plan.next_axes) {
        string tgt = "AXIS." ~ r.name;
        string rChanLbl = (r.drive_mode != "CIA402")
            ? (r.drive_mode ~ (r.pos_feedback_tag.strip().length ? (" [" ~ r.pos_feedback_tag.strip() ~ "]") : " [UNWIRED]"))
            : (r.motion_axis_idx < 0 ? "UNWIRED" : format("MOTION.AXIS%d", r.motion_axis_idx));
        if (r.name !in curAxisMap) {
            markAffectedAxis(plan, r.name);
            appendDiff(plan, tgt, "axis_config", "none",
                format("%s (%s)", rChanLbl, r.units),
                format("Create Axis Supervisor g.AXIS.%s / g.bundles.%s (%s, %s)", r.name, r.name, rChanLbl, r.units));
            continue;
        }
        auto prev = curAxisMap[r.name];
        size_t beforeDiffLen = plan.diffs.length;

        if (prev.enabled_cfg != r.enabled_cfg) {
            appendDiff(plan, tgt, "enabled_cfg", to!string(prev.enabled_cfg), to!string(r.enabled_cfg),
                format("%s: supervisor %s", tgt, r.enabled_cfg ? "enabled" : "disabled"));
        }
        if (prev.drive_mode != r.drive_mode) {
            appendDiff(plan, tgt, "drive_mode", prev.drive_mode, r.drive_mode,
                format("%s drive mode: %s -> %s", tgt, prev.drive_mode, r.drive_mode));
        }
        if (prev.owner_block != r.owner_block) {
            appendDiff(plan, tgt, "owner_block",
                prev.owner_block.length ? prev.owner_block : "ANY",
                r.owner_block.length ? r.owner_block : "ANY",
                format("%s Single-Writer owner: %s -> %s", tgt,
                    prev.owner_block.length ? prev.owner_block : "ANY",
                    r.owner_block.length ? r.owner_block : "ANY"));
        }
        if (prev.motion_axis_idx != r.motion_axis_idx) {
            string prevChanLbl = prev.motion_axis_idx < 0 ? "UNWIRED" : format("MOTION.AXIS%d", prev.motion_axis_idx);
            appendDiff(plan, tgt, "motion_axis_idx", prevChanLbl, rChanLbl,
                format("%s drive channel: %s -> %s", tgt, prevChanLbl, rChanLbl));
        }
        if (prev.pos_feedback_tag != r.pos_feedback_tag ||
            fabs(prev.pos_feedback_scale - r.pos_feedback_scale) > 1e-6 ||
            fabs(prev.pos_feedback_offset - r.pos_feedback_offset) > 1e-6 ||
            prev.extend_out_tag != r.extend_out_tag ||
            prev.retract_out_tag != r.retract_out_tag ||
            prev.fast_out_tag != r.fast_out_tag ||
            prev.prop_out_tag != r.prop_out_tag ||
            prev.pwm_out_tag != r.pwm_out_tag ||
            prev.fwd_out_tag != r.fwd_out_tag ||
            prev.rev_out_tag != r.rev_out_tag ||
            prev.brake_out_tag != r.brake_out_tag ||
            fabs(prev.min_pwm_pct - r.min_pwm_pct) > 1e-6 ||
            fabs(prev.max_pwm_pct - r.max_pwm_pct) > 1e-6 ||
            prev.dir_deadtime_ms != r.dir_deadtime_ms ||
            fabs(prev.in_pos_band - r.in_pos_band) > 1e-6 ||
            fabs(prev.approach_window - r.approach_window) > 1e-6 ||
            prev.stall_timeout_ms != r.stall_timeout_ms ||
            fabs(prev.prop_kp - r.prop_kp) > 1e-6) {
            string bV = format("fb=%s ext=%s ret=%s fast=%s prop=%s pwm=%s fwd=%s rev=%s brk=%s pwm=[%s,%s] dt=%d band=%s win=%s stall=%d kp=%s",
                prev.pos_feedback_tag, prev.extend_out_tag, prev.retract_out_tag, prev.fast_out_tag, prev.prop_out_tag,
                prev.pwm_out_tag, prev.fwd_out_tag, prev.rev_out_tag, prev.brake_out_tag,
                fmtDblDiff(prev.min_pwm_pct), fmtDblDiff(prev.max_pwm_pct), prev.dir_deadtime_ms,
                fmtDblDiff(prev.in_pos_band), fmtDblDiff(prev.approach_window), prev.stall_timeout_ms, fmtDblDiff(prev.prop_kp));
            string aV = format("fb=%s ext=%s ret=%s fast=%s prop=%s pwm=%s fwd=%s rev=%s brk=%s pwm=[%s,%s] dt=%d band=%s win=%s stall=%d kp=%s",
                r.pos_feedback_tag, r.extend_out_tag, r.retract_out_tag, r.fast_out_tag, r.prop_out_tag,
                r.pwm_out_tag, r.fwd_out_tag, r.rev_out_tag, r.brake_out_tag,
                fmtDblDiff(r.min_pwm_pct), fmtDblDiff(r.max_pwm_pct), r.dir_deadtime_ms,
                fmtDblDiff(r.in_pos_band), fmtDblDiff(r.approach_window), r.stall_timeout_ms, fmtDblDiff(r.prop_kp));
            appendDiff(plan, tgt, "valve_config", bV, aV,
                format("%s actuator/PWM & encoder parameters updated", tgt));
        }
        if (prev.units != r.units) {
            appendDiff(plan, tgt, "units", prev.units, r.units,
                format("%s engineering units: '%s' -> '%s'", tgt, prev.units, r.units));
        }
        if (prev.bus_id != r.bus_id) {
            appendDiff(plan, tgt, "bus_id", prev.bus_id, r.bus_id,
                format("%s fieldbus transport: %s -> %s", tgt, prev.bus_id, r.bus_id));
        }
        if (prev.follow_master_axis != r.follow_master_axis ||
            fabs(prev.follow_ratio_num - r.follow_ratio_num) > 1e-6 ||
            fabs(prev.follow_ratio_den - r.follow_ratio_den) > 1e-6) {
            string bGear = prev.follow_master_axis.length
                ? format("%s (%s:%s)", prev.follow_master_axis, fmtDblDiff(prev.follow_ratio_num), fmtDblDiff(prev.follow_ratio_den))
                : "NONE";
            string aGear = r.follow_master_axis.length
                ? format("%s (%s:%s)", r.follow_master_axis, fmtDblDiff(r.follow_ratio_num), fmtDblDiff(r.follow_ratio_den))
                : "NONE";
            appendDiff(plan, tgt, "electronic_gearing", bGear, aGear,
                format("%s electronic gearing: %s -> %s", tgt, bGear, aGear));
        }
        if (prev.mech_calc_enabled != r.mech_calc_enabled) {
            appendDiff(plan, tgt, "mech_calc_enabled", to!string(prev.mech_calc_enabled != 0 ? 1 : 0), to!string(r.mech_calc_enabled != 0 ? 1 : 0),
                format("%s mechanical ratio calculator: %s", tgt, r.mech_calc_enabled ? "ON" : "OFF"));
        }
        if (fabs(prev.drive_steps_per_rev - r.drive_steps_per_rev) > 1e-6 ||
            fabs(prev.gear_ratio_num - r.gear_ratio_num) > 1e-6 ||
            fabs(prev.gear_ratio_den - r.gear_ratio_den) > 1e-6 ||
            fabs(prev.lead_per_rev - r.lead_per_rev) > 1e-6) {
            string bRatio = format("%s steps/rev * (%s:%s) / %s", fmtDblDiff(prev.drive_steps_per_rev), fmtDblDiff(prev.gear_ratio_num), fmtDblDiff(prev.gear_ratio_den), fmtDblDiff(prev.lead_per_rev));
            string aRatio = format("%s steps/rev * (%s:%s) / %s", fmtDblDiff(r.drive_steps_per_rev), fmtDblDiff(r.gear_ratio_num), fmtDblDiff(r.gear_ratio_den), fmtDblDiff(r.lead_per_rev));
            appendDiff(plan, tgt, "mechanical_ratio", bRatio, aRatio,
                format("%s drivetrain ratio: %s -> %s", tgt, bRatio, aRatio));
        }
        if (fabs(prev.pulses_per_unit - r.pulses_per_unit) > 1e-6) {
            appendDiff(plan, tgt, "pulses_per_unit", fmtDblDiff(prev.pulses_per_unit), fmtDblDiff(r.pulses_per_unit),
                format("%s scaling: %s -> %s pulses/%s", tgt, fmtDblDiff(prev.pulses_per_unit), fmtDblDiff(r.pulses_per_unit), r.units));
        }
        if ((prev.invert_dir != 0) != (r.invert_dir != 0)) {
            appendDiff(plan, tgt, "invert_dir", prev.invert_dir ? "1" : "0", r.invert_dir ? "1" : "0",
                format("%s motor direction polarity: %s", tgt, r.invert_dir ? "INVERTED" : "NORMAL"));
        }
        if (fabs(prev.soft_min - r.soft_min) > 1e-6 || fabs(prev.soft_max - r.soft_max) > 1e-6) {
            appendDiff(plan, tgt, "soft_limits",
                format("[%s, %s] %s", fmtDblDiff(prev.soft_min), fmtDblDiff(prev.soft_max), prev.units),
                format("[%s, %s] %s", fmtDblDiff(r.soft_min), fmtDblDiff(r.soft_max), r.units),
                format("%s soft travel limits: [%s, %s] -> [%s, %s] %s", tgt, fmtDblDiff(prev.soft_min), fmtDblDiff(prev.soft_max), fmtDblDiff(r.soft_min), fmtDblDiff(r.soft_max), r.units));
        }
        if (fabs(prev.default_vel - r.default_vel) > 1e-6 || fabs(prev.max_vel - r.max_vel) > 1e-6 ||
            fabs(prev.default_accel - r.default_accel) > 1e-6 || fabs(prev.max_accel - r.max_accel) > 1e-6 ||
            fabs(prev.default_decel - r.default_decel) > 1e-6 || fabs(prev.max_decel - r.max_decel) > 1e-6) {
            appendDiff(plan, tgt, "kinematics",
                format("vel=%s/%s acc=%s/%s dec=%s/%s", fmtDblDiff(prev.default_vel), fmtDblDiff(prev.max_vel), fmtDblDiff(prev.default_accel), fmtDblDiff(prev.max_accel), fmtDblDiff(prev.default_decel), fmtDblDiff(prev.max_decel)),
                format("vel=%s/%s acc=%s/%s dec=%s/%s", fmtDblDiff(r.default_vel), fmtDblDiff(r.max_vel), fmtDblDiff(r.default_accel), fmtDblDiff(r.max_accel), fmtDblDiff(r.default_decel), fmtDblDiff(r.max_decel)),
                format("%s velocity/accel limits updated", tgt));
        }
        if (prev.pull_in_dir != r.pull_in_dir || fabs(prev.pull_in_dist - r.pull_in_dist) > 1e-6) {
            appendDiff(plan, tgt, "backlash_pull_in",
                format("dir=%d dist=%s", prev.pull_in_dir, fmtDblDiff(prev.pull_in_dist)),
                format("dir=%d dist=%s", r.pull_in_dir, fmtDblDiff(r.pull_in_dist)),
                format("%s backlash pull-in: dir=%d dist=%s %s", tgt, r.pull_in_dir, fmtDblDiff(r.pull_in_dist), r.units));
        }
        if (prev.require_homing != r.require_homing || prev.home_dir != r.home_dir ||
            fabs(prev.home_search_vel - r.home_search_vel) > 1e-6 ||
            fabs(prev.home_latch_vel - r.home_latch_vel) > 1e-6 ||
            fabs(prev.home_offset - r.home_offset) > 1e-6) {
            appendDiff(plan, tgt, "homing",
                format("req=%d dir=%d vSearch=%s vLatch=%s off=%s", prev.require_homing, prev.home_dir, fmtDblDiff(prev.home_search_vel), fmtDblDiff(prev.home_latch_vel), fmtDblDiff(prev.home_offset)),
                format("req=%d dir=%d vSearch=%s vLatch=%s off=%s", r.require_homing, r.home_dir, fmtDblDiff(r.home_search_vel), fmtDblDiff(r.home_latch_vel), fmtDblDiff(r.home_offset)),
                format("%s homing parameters updated", tgt));
        }
        if (prev.motor_current_ma != r.motor_current_ma) {
            appendDiff(plan, tgt, "motor_current_ma", to!string(prev.motor_current_ma), to!string(r.motor_current_ma),
                format("%s motor current metadata: %d mA -> %d mA", tgt, prev.motor_current_ma, r.motor_current_ma));
        }

        void diffPin(string label, string fieldKey, string bTag, int bInv, string aTag, int aInv) {
            string bStr = bTag.strip().length > 0 ? (bTag.strip() ~ (bInv ? " (NC Active-Low)" : " (NO Active-High)")) : "unwired";
            string aStr = aTag.strip().length > 0 ? (aTag.strip() ~ (aInv ? " (NC Active-Low)" : " (NO Active-High)")) : "unwired";
            if (bStr != aStr) {
                appendDiff(plan, tgt, fieldKey, bStr, aStr,
                    format("%s %s switch: %s -> %s", tgt, label, bStr, aStr));
            }
        }
        diffPin("Home",  "pin_home",    prev.pin_home_tag,    prev.pin_home_invert,    r.pin_home_tag,    r.pin_home_invert);
        diffPin("Lim-",  "pin_lim_neg", prev.pin_lim_neg_tag, prev.pin_lim_neg_invert, r.pin_lim_neg_tag, r.pin_lim_neg_invert);
        diffPin("Lim+",  "pin_lim_pos", prev.pin_lim_pos_tag, prev.pin_lim_pos_invert, r.pin_lim_pos_tag, r.pin_lim_pos_invert);
        diffPin("EStop", "pin_estop",   prev.pin_estop_tag,   prev.pin_estop_invert,   r.pin_estop_tag,   r.pin_estop_invert);

        if (plan.diffs.length > beforeDiffLen) {
            markAffectedAxis(plan, r.name);
        }
    }

    // 5b. Equipment Bundles (`CYLINDER`, `PRIMEMOVER`, `LOOP`) staging, validation & diffs
    EquipmentBundleRow[string] curBundleMap;
    string[string] curBundleLowerMap;
    foreach (ref cb; plan.cur_bundles) {
        curBundleMap[cb.bundle_name] = cb;
        curBundleLowerMap[cb.bundle_name.toLower()] = cb.bundle_name;
    }

    bool[string] deletedBundleSet;
    if ("deleted_bundles" in jb && jb["deleted_bundles"].type == JSONType.array) {
        foreach (dv; jb["deleted_bundles"].array) {
            if (dv.type == JSONType.string) {
                string clean = sanitizeBundleIdent(dv.str);
                string exKey = (clean.toLower() in curBundleLowerMap) ? curBundleLowerMap[clean.toLower()] : clean;
                if (exKey.length > 0 && (exKey in curBundleMap) && (exKey !in deletedBundleSet)) {
                    deletedBundleSet[exKey] = true;
                    plan.deleted_bundles ~= exKey;
                    markAffectedBundle(plan, exKey);
                    string fam = bundleFamilyForKind(curBundleMap[exKey].bundle_kind);
                    appendDiff(plan, fam ~ "." ~ exKey, "equipment_bundle", "present", "deleted",
                        format("Delete Equipment Bundle '%s' (%s) and release its /dev/shm/mech_gvl slots", exKey, curBundleMap[exKey].bundle_kind));
                }
            }
        }
    }

    if ("equipment_bundles" in jb && jb["equipment_bundles"].type == JSONType.array) {
        bool[string] seenBundleLower;
        foreach (bj; jb["equipment_bundles"].array) {
            if (bj.type != JSONType.object) {
                plan.valid = false;
                plan.errors ~= "Each entry in equipment_bundles[] must be a JSON object";
                continue;
            }
            string rawNm = ("bundle_name" in bj && bj["bundle_name"].type == JSONType.string)
                ? bj["bundle_name"].str
                : (("name" in bj && bj["name"].type == JSONType.string) ? bj["name"].str : "");
            string cleanNm = sanitizeBundleIdent(rawNm);
            if (cleanNm.length == 0) {
                plan.valid = false;
                plan.errors ~= "Equipment bundle_name must contain letters, digits, or underscores";
                continue;
            }
            string exKey = (cleanNm.toLower() in curBundleLowerMap) ? curBundleLowerMap[cleanNm.toLower()] : "";
            if ((cleanNm in deletedBundleSet) || (exKey.length > 0 && (exKey in deletedBundleSet))) continue;
            if (cleanNm.toLower() in seenBundleLower) {
                plan.valid = false;
                plan.errors ~= "Duplicate equipment bundle name '" ~ cleanNm ~ "' in payload";
                continue;
            }
            seenBundleLower[cleanNm.toLower()] = true;

            EquipmentBundleRow baseB = (exKey.length > 0 && (exKey in curBundleMap)) ? curBundleMap[exKey] : EquipmentBundleRow.init;
            EquipmentBundleRow br = parseEquipmentBundleFromJson(bj, baseB);
            br.bundle_name = cleanNm;
            br.sheet_name  = sanitizePatchbaySheetName(br.sheet_name);
            plan.next_bundles ~= br;
        }

        bool mergeBundles = ("merge_bundles" in jb && jb["merge_bundles"].type == JSONType.true_);
        if (mergeBundles) {
            foreach (ref cb; plan.cur_bundles) {
                if ((cb.bundle_name.toLower() !in seenBundleLower) && (cb.bundle_name !in deletedBundleSet)) {
                    plan.next_bundles ~= cb;
                }
            }
        } else {
            foreach (ref cb; plan.cur_bundles) {
                if ((cb.bundle_name.toLower() !in seenBundleLower) && (cb.bundle_name !in deletedBundleSet)) {
                    plan.deleted_bundles ~= cb.bundle_name;
                    deletedBundleSet[cb.bundle_name] = true;
                    markAffectedBundle(plan, cb.bundle_name);
                    string fam = bundleFamilyForKind(cb.bundle_kind);
                    appendDiff(plan, fam ~ "." ~ cb.bundle_name, "equipment_bundle", "present", "deleted",
                        format("Delete Equipment Bundle '%s' (%s)", cb.bundle_name, cb.bundle_kind));
                }
            }
        }
    } else {
        foreach (ref cb; plan.cur_bundles) {
            if (cb.bundle_name !in deletedBundleSet) {
                plan.next_bundles ~= cb;
            }
        }
    }

    if (plan.next_bundles.length > MECH_MAX_EQUIPMENT_BUNDLES) {
        plan.valid = false;
        plan.errors ~= format("Exceeded maximum equipment bundles (%d > %d)", plan.next_bundles.length, MECH_MAX_EQUIPMENT_BUNDLES);
    }

    // Ensure unique `g.bundles.<Name>` across both axes and equipment_bundles
    {
        string[string] sdkBundleOwner;
        foreach (ref ar; plan.next_axes) {
            sdkBundleOwner[ar.name.toLower()] = "AXIS." ~ ar.name;
        }
        foreach (ref br; plan.next_bundles) {
            string low = br.bundle_name.toLower();
            if (auto prevOwn = low in sdkBundleOwner) {
                plan.valid = false;
                plan.errors ~= format(
                    "g.bundles.%s name collision: Equipment Bundle '%s' conflicts with %s",
                    br.bundle_name, br.bundle_name, *prevOwn
                );
            } else {
                sdkBundleOwner[low] = bundleFamilyForKind(br.bundle_kind) ~ "." ~ br.bundle_name;
            }
        }
    }

    foreach (ref br; plan.next_bundles) {
        string fam = bundleFamilyForKind(br.bundle_kind);
        string tgt = fam ~ "." ~ br.bundle_name;
        string exKey = (br.bundle_name.toLower() in curBundleLowerMap) ? curBundleLowerMap[br.bundle_name.toLower()] : "";
        if (exKey.length == 0 || (exKey !in curBundleMap)) {
            markAffectedBundle(plan, br.bundle_name);
            appendDiff(plan, tgt, "equipment_bundle", "none",
                format("%s (%s)", br.bundle_kind, br.sub_mode),
                format("Create Equipment Bundle g.bundles.%s (%s / %s)", br.bundle_name, br.bundle_kind, br.sub_mode));
            continue;
        }
        auto prevB = curBundleMap[exKey];
        size_t beforeB = plan.diffs.length;
        if (prevB.bundle_kind != br.bundle_kind || prevB.sub_mode != br.sub_mode) {
            appendDiff(plan, tgt, "mode", prevB.bundle_kind ~ "/" ~ prevB.sub_mode, br.bundle_kind ~ "/" ~ br.sub_mode,
                format("%s mode: %s/%s -> %s/%s", tgt, prevB.bundle_kind, prevB.sub_mode, br.bundle_kind, br.sub_mode));
        }
        if (prevB.enabled != br.enabled) {
            appendDiff(plan, tgt, "enabled", to!string(prevB.enabled), to!string(br.enabled),
                format("%s supervisor %s", tgt, br.enabled ? "enabled" : "disabled"));
        }
        if (prevB.pins_json != br.pins_json) {
            appendDiff(plan, tgt, "pins_json", prevB.pins_json, br.pins_json,
                format("%s cross-bus pin wiring updated", tgt));
        }
        if (prevB.params_json != br.params_json) {
            appendDiff(plan, tgt, "params_json", prevB.params_json, br.params_json,
                format("%s bundle supervision parameters updated", tgt));
        }
        if (prevB.owner_block != br.owner_block) {
            appendDiff(plan, tgt, "owner_block",
                prevB.owner_block.length ? prevB.owner_block : "ANY",
                br.owner_block.length ? br.owner_block : "ANY",
                format("%s Single-Writer owner: %s -> %s", tgt,
                    prevB.owner_block.length ? prevB.owner_block : "ANY",
                    br.owner_block.length ? br.owner_block : "ANY"));
        }
        if (plan.diffs.length > beforeB) {
            markAffectedBundle(plan, br.bundle_name);
        }
    }

    // 6. Canvas layout, Sheet placement & Hardware / Port nodes
    PatchbayNodeRow[string] curNodeMap;
    foreach (ref nr; existingNodes) curNodeMap[nr.node_id] = nr;

    if ("deleted_nodes" in jb && jb["deleted_nodes"].type == JSONType.array) {
        foreach (dn; jb["deleted_nodes"].array) {
            if (dn.type == JSONType.string) {
                string nid = dn.str.strip();
                if (nid.length > 0 && (nid in curNodeMap)) {
                    plan.deleted_nodes ~= nid;
                    string cType = curNodeMap[nid].node_type;
                    if (cType == "remote_ip" || cType == "port_device" || cType == "mechlink_rack" || cType == "mech_mini" || cType == "local_io" ||
                        cType == "parport_card" || cType == "comedi_card" || cType == "mech_driver_edge") {
                        appendDiff(plan, nid, cType, "present", "deleted",
                            "Remove Patchbay hardware node '" ~ nid ~ "'");
                    }
                }
            }
        }
    }

    if ("nodes" in jb && jb["nodes"].type == JSONType.array) {
        foreach (nj; jb["nodes"].array) {
            if (nj.type != JSONType.object) continue;
            string nid = ("node_id" in nj && nj["node_id"].type == JSONType.string) ? nj["node_id"].str.strip() : "";
            if (nid.length == 0) continue;
            PatchbayNodeRow nr;
            nr.node_id   = nid;
            nr.node_type = ("node_type" in nj && nj["node_type"].type == JSONType.string) ? nj["node_type"].str.strip() : "canvas_node";
            nr.pos_x     = ("pos_x" in nj && (nj["pos_x"].type == JSONType.float_ || nj["pos_x"].type == JSONType.integer))
                ? (nj["pos_x"].type == JSONType.float_ ? nj["pos_x"].floating : cast(double)nj["pos_x"].integer)
                : 80.0;
            nr.pos_y     = ("pos_y" in nj && (nj["pos_y"].type == JSONType.float_ || nj["pos_y"].type == JSONType.integer))
                ? (nj["pos_y"].type == JSONType.float_ ? nj["pos_y"].floating : cast(double)nj["pos_y"].integer)
                : 80.0;
            if ("sheet_name" in nj && nj["sheet_name"].type == JSONType.string && nj["sheet_name"].str.strip().length > 0) {
                nr.sheet_name = sanitizePatchbaySheetName(nj["sheet_name"].str);
            } else if (nid in curNodeMap) {
                nr.sheet_name = sanitizePatchbaySheetName(curNodeMap[nid].sheet_name);
            } else {
                nr.sheet_name = plan.next_sheets.length > 0 ? plan.next_sheets[0] : "Main Sheet";
            }
            bool sheetSeen = false;
            foreach (exS; plan.next_sheets) {
                if (exS == nr.sheet_name) { sheetSeen = true; break; }
            }
            if (!sheetSeen) plan.next_sheets ~= nr.sheet_name;

            if ("meta" in nj && nj["meta"].type == JSONType.object) {
                nr.meta_json = nj["meta"].toString();
            } else if ("meta_json" in nj && nj["meta_json"].type == JSONType.string) {
                nr.meta_json = nj["meta_json"].str;
            } else if (nid in curNodeMap) {
                nr.meta_json = curNodeMap[nid].meta_json;
            } else {
                nr.meta_json = "{}";
            }
            plan.next_nodes ~= nr;

            if (nr.node_type == "remote_ip" || nr.node_type == "port_device" || nr.node_type == "mechlink_rack" || nr.node_type == "mech_mini" || nr.node_type == "local_io" ||
                nr.node_type == "parport_card" || nr.node_type == "comedi_card" || nr.node_type == "mech_driver_edge") {
                string prevMeta = (nid in curNodeMap) ? curNodeMap[nid].meta_json : "";
                if (prevMeta != nr.meta_json) {
                    appendDiff(plan, nid, nr.node_type,
                        prevMeta.length ? prevMeta : "none",
                        nr.meta_json,
                        (prevMeta.length ? "Update" : "Create") ~ " Patchbay hardware node '" ~ nid ~ "'");
                }
            }
            if (nid in curNodeMap && sanitizePatchbaySheetName(curNodeMap[nid].sheet_name) != nr.sheet_name) {
                appendDiff(plan, nid, "sheet_name",
                    sanitizePatchbaySheetName(curNodeMap[nid].sheet_name),
                    nr.sheet_name,
                    format("Move node '%s' to sheet '%s'", nid, nr.sheet_name));
            }
        }
    }

    // Sync sheet_name / canvas_x / canvas_y onto next_bundles if matching `bundle_<Name>` canvas node was submitted
    foreach (ref nr; plan.next_nodes) {
        if (nr.node_id.startsWith("bundle_")) {
            string bnm = nr.node_id["bundle_".length .. $];
            foreach (ref br; plan.next_bundles) {
                if (br.bundle_name.toLower() == bnm.toLower()) {
                    br.sheet_name = nr.sheet_name;
                    br.canvas_x   = nr.pos_x;
                    br.canvas_y   = nr.pos_y;
                }
            }
        }
    }

    // If EtherCAT daemon restart is required, every enabled axis on the bus is affected
    if (plan.requires_ecat_restart) {
        foreach (ref ca; plan.cur_axes) {
            if (ca.enabled_cfg != 0) markAffectedAxis(plan, ca.name);
        }
    }

    // Check armed status for warnings
    foreach (axName; plan.affected_axes) {
        int mIdx = 0;
        if (auto p = axName in curAxisMap) mIdx = p.motion_axis_idx;
        bool moving = false;
        if (isAxisCurrentlyArmedInShm(axName, mIdx, moving)) {
            plan.armed_axes ~= axName;
            plan.warnings ~= format(
                "IEC 60204-1 warning: axis '%s' is currently armed%s; disarm before deploying.",
                axName, moving ? " and moving" : ""
            );
        }
    }
    foreach (bName; plan.affected_bundles) {
        string exKey = (bName.toLower() in curBundleLowerMap) ? curBundleLowerMap[bName.toLower()] : bName;
        if (exKey in curBundleMap) {
            if (isBundleCurrentlyArmedInShm(exKey, curBundleMap[exKey].bundle_kind)) {
                plan.armed_bundles ~= exKey;
                plan.warnings ~= format(
                    "IEC 60204-1 warning: equipment bundle '%s' is currently active; it will be disarmed safely on deploy.",
                    exKey
                );
            }
        }
    }

    return plan;
}

JSONValue planToStageJson(ref const(StagedPatchbayPlan) plan) {
    JSONValue root = parseJSON("{}");
    root["ok"]                    = JSONValue(true);
    root["valid"]                 = JSONValue(plan.valid);
    root["requires_ecat_restart"] = JSONValue(plan.requires_ecat_restart);

    JSONValue[] errs;
    foreach (e; plan.errors) errs ~= JSONValue(e);
    root["errors"] = JSONValue(errs);

    JSONValue[] warns;
    foreach (w; plan.warnings) warns ~= JSONValue(w);
    root["warnings"] = JSONValue(warns);

    JSONValue[] armed;
    foreach (a; plan.armed_axes) armed ~= JSONValue(a);
    root["armed_axes"] = JSONValue(armed);

    JSONValue[] armedB;
    foreach (b; plan.armed_bundles) armedB ~= JSONValue(b);
    root["armed_bundles"] = JSONValue(armedB);

    JSONValue[] diffs;
    foreach (ref d; plan.diffs) {
        JSONValue dj = parseJSON("{}");
        dj["target"]  = JSONValue(d.target);
        dj["field"]   = JSONValue(d.field);
        dj["before"]  = JSONValue(d.before);
        dj["after"]   = JSONValue(d.after);
        dj["summary"] = JSONValue(d.summary);
        diffs ~= dj;
    }
    root["diff"] = JSONValue(diffs);

    JSONValue[] calcAxes;
    foreach (ref r; plan.next_axes) {
        calcAxes ~= axisConfigRowToJson(r);
    }
    root["computed_axes"] = JSONValue(calcAxes);

    JSONValue[] calcBundles;
    foreach (ref br; plan.next_bundles) {
        calcBundles ~= equipmentBundleRowToJson(br);
    }
    root["computed_bundles"] = JSONValue(calcBundles);
    return root;
}

private bool applyEthercatConfViaHelper(ref const(EthercatConfValues) nextEcat, out string errMsg) {
    errMsg = "";
    if (g_patchbay_force_fail_ecat_helper) {
        errMsg = "apply-ethercat-conf failed (simulated helper failure)";
        return false;
    }
    if (g_patchbay_apply_helper_override.length > 0) {
        if (!exists(g_patchbay_apply_helper_override)) {
            errMsg = "Override EtherCAT config helper not found at " ~ g_patchbay_apply_helper_override;
            return false;
        }
        try {
            auto res = execute([
                g_patchbay_apply_helper_override,
                "--iface", nextEcat.configured_iface,
                "--current-ma", to!string(nextEcat.motor_current_ma),
                "--steps-per-rev", to!string(nextEcat.steps_per_rev > 0 ? nextEcat.steps_per_rev : 10000)
            ]);
            if (res.status != 0) {
                errMsg = "apply-ethercat-conf failed: " ~ res.output.strip();
                return false;
            }
            return true;
        } catch (Exception e) {
            errMsg = "Failed invoking apply-ethercat-conf: " ~ e.msg;
            return false;
        }
    }
    if (g_patchbay_dry_apply_ecat_conf) {
        try {
            string p = resolveEcatConfPath();
            if (p.length > 0) {
                mkdirParentSafe(p);
                int studioTimeoutMs = 1000;
                int shmLeaseMs      = 1000;
                import std.file : isFile;
                if (exists(p) && isFile(p)) {
                    try {
                        foreach (ln; readText(p).split("\n")) {
                            string s = ln.strip();
                            if (s.startsWith("MECH_ECAT_STUDIO_TIMEOUT_MS=")) {
                                try { studioTimeoutMs = to!int(s["MECH_ECAT_STUDIO_TIMEOUT_MS=".length .. $].strip()); } catch (Exception) {}
                            } else if (s.startsWith("MECH_ECAT_SHM_LEASE_MS=")) {
                                try { shmLeaseMs = to!int(s["MECH_ECAT_SHM_LEASE_MS=".length .. $].strip()); } catch (Exception) {}
                            }
                        }
                    } catch (Exception) {}
                }
                string bodyTxt = format(
                    "# Managed by Mech-Studio Hardware Patchbay\n" ~
                    "MECH_ECAT_IFACE=%s\n" ~
                    "MECH_ECAT_CYCLE_US=%d\n" ~
                    "MECH_ECAT_MOTOR_CURRENT_MA=%d\n" ~
                    "MECH_ECAT_STEPS_PER_REV=%d\n" ~
                    "MECH_ECAT_STUDIO_TIMEOUT_MS=%d\n" ~
                    "MECH_ECAT_SHM_LEASE_MS=%d\n",
                    nextEcat.configured_iface,
                    nextEcat.cycle_us > 0 ? nextEcat.cycle_us : 1000,
                    nextEcat.motor_current_ma,
                    nextEcat.steps_per_rev > 0 ? nextEcat.steps_per_rev : 10000,
                    studioTimeoutMs,
                    shmLeaseMs
                );
                writeFile(p, bodyTxt);
            }
            return true;
        } catch (Exception e) {
            errMsg = e.msg;
            return false;
        }
    }

    enum string kRootOwnedHelper = "/usr/lib/mech/mech-ethercat/libexec/apply-ethercat-conf";
    string helper = (geteuid() == 0) ? resolveApplyEcatHelperPath() : kRootOwnedHelper;
    if (!exists(helper)) {
        errMsg = "EtherCAT config helper not installed at " ~ helper ~ " (install mech-ethercat >= 0.1.8)";
        return false;
    }

    string[] cmd;
    if (geteuid() == 0) {
        cmd = [
            helper,
            "--iface", nextEcat.configured_iface,
            "--current-ma", to!string(nextEcat.motor_current_ma),
            "--steps-per-rev", to!string(nextEcat.steps_per_rev > 0 ? nextEcat.steps_per_rev : 10000)
        ];
    } else {
        cmd = [
            "sudo", "-n", kRootOwnedHelper,
            "--iface", nextEcat.configured_iface,
            "--current-ma", to!string(nextEcat.motor_current_ma),
            "--steps-per-rev", to!string(nextEcat.steps_per_rev > 0 ? nextEcat.steps_per_rev : 10000)
        ];
    }

    try {
        auto res = execute(cmd);
        if (res.status != 0) {
            errMsg = "apply-ethercat-conf failed: " ~ res.output.strip();
            return false;
        }
        return true;
    } catch (Exception e) {
        errMsg = "Failed invoking apply-ethercat-conf: " ~ e.msg;
        return false;
    }
}

private void mkdirParentSafe(string filePath) {
    import std.file : mkdirRecurse;
    string d = dirName(filePath);
    if (d.length > 0 && !exists(d)) {
        mkdirRecurse(d);
    }
}

HttpResponse executePatchbayDeploy(JSONValue jb) {
    synchronized (g_patchbay_deploy_mutex) {
        auto plan = compilePatchbayStagePlan(jb);
        if (!plan.valid) {
            JSONValue resp = planToStageJson(plan);
            resp["ok"]    = JSONValue(false);
            resp["error"] = JSONValue(plan.errors.length > 0 ? plan.errors[0] : "Patchbay validation failed");
            return HttpResponse.jsonVal(resp, 400);
        }

        bool disarmRequested = ("disarm_armed" in jb && (
            jb["disarm_armed"].type == JSONType.true_ ||
            (jb["disarm_armed"].type == JSONType.integer && jb["disarm_armed"].integer != 0)
        ));

        AxisConfigRow[string] curMap;
        foreach (ref ca; plan.cur_axes) curMap[ca.name] = ca;

        // Helper closure to check armed/moving state and optionally disarm under AxisSupervisor spinlock
        bool checkAndDisarmAffected(out string[] armedOut, out string[] movingOut) {
            armedOut  = null;
            movingOut = null;
            lockAxisSupervisor();
            scope(exit) unlockAxisSupervisor();
            foreach (axName; plan.affected_axes) {
                int mIdx = (axName in curMap) ? curMap[axName].motion_axis_idx : -1;
                bool moving = false;
                if (isAxisCurrentlyArmedInShm(axName, mIdx, moving)) {
                    if (moving) movingOut ~= axName;
                    armedOut ~= axName;
                }
            }
            if (movingOut.length > 0 || (armedOut.length > 0 && !disarmRequested)) {
                return false;
            }
            if (armedOut.length > 0 && disarmRequested) {
                foreach (axName; armedOut) {
                    int mIdx = (axName in curMap) ? curMap[axName].motion_axis_idx : -1;
                    writeLiveBoolTagIfPresent("AXIS." ~ axName ~ ".Enable", false);
                    if (mIdx >= 0 && mIdx <= 7) {
                        writeLiveBoolTagIfPresent(format("MOTION.AXIS%d.Enable", mIdx), false);
                    }
                }
            }
            return true;
        }

        HttpResponse buildArmedErrorResponse(string[] armedBlocking, string[] movingBlocking) {
            JSONValue resp = planToStageJson(plan);
            resp["ok"]   = JSONValue(false);
            resp["code"] = JSONValue("AXIS_ARMED");
            JSONValue[] armedArr;
            foreach (a; armedBlocking) armedArr ~= JSONValue(a);
            resp["armed_axes"] = JSONValue(armedArr);
            if (movingBlocking.length > 0) {
                resp["error"] = JSONValue(format(
                    "IEC 60204-1 safety guard: axis '%s' is actively moving. Bring the axis to a stop and disarm before deploying.",
                    movingBlocking[0]
                ));
            } else {
                resp["error"] = JSONValue(format(
                    "IEC 60204-1 safety guard: axis '%s' is currently armed (IsEnabled=true). Disarm the axis first or confirm disarm-and-deploy.",
                    armedBlocking[0]
                ));
            }
            return HttpResponse.jsonVal(resp, 409);
        }

        // 1. IEC 60204-1 Armed-Axis Deploy Safety Guard (locked check + disarm)
        string[] armedBlocking;
        string[] movingBlocking;
        if (!checkAndDisarmAffected(armedBlocking, movingBlocking)) {
            return buildArmedErrorResponse(armedBlocking, movingBlocking);
        }
        if (armedBlocking.length > 0 && disarmRequested && g_mech_shm !is null) {
            axisSupervisorIngress();
            axisSupervisorEgress();
        }

        // 2. Apply EtherCAT hardware configuration BEFORE mutating SQLite or AxisSupervisor
        //    so any helper/restart failure aborts cleanly with zero kinematic split-brain!
        bool ecatRestarted = false;
        if (plan.requires_ecat_restart) {
            string helperErr;
            if (!applyEthercatConfViaHelper(plan.next_ecat, helperErr)) {
                JSONValue errJson = planToStageJson(plan);
                errJson["ok"]              = JSONValue(false);
                errJson["code"]            = JSONValue("ECAT_APPLY_FAILED");
                errJson["ecat_restarted"]  = JSONValue(false);
                errJson["applied_changes"] = JSONValue(0L);
                errJson["error"]           = JSONValue(
                    helperErr.length > 0 ? helperErr : "Failed applying EtherCAT configuration"
                );
                return HttpResponse.jsonVal(errJson, 500);
            }
            ecatRestarted = true;
        }

        // 3. Re-verify under AxisSupervisor lock right before committing SQLite + reloading supervisor
        if (!checkAndDisarmAffected(armedBlocking, movingBlocking)) {
            return buildArmedErrorResponse(armedBlocking, movingBlocking);
        }

        // 3b. Auto-bind local `hal_io_points` mirror_global if any axis switch or Patchbay card bound `DI.DI_x` / `DO.DO_x`
        HalIoPoint[] updatedHalPoints;
        if (g_hal_mutex !is null) {
            bool[string] referencedTags;
            foreach (ref ar; plan.next_axes) {
                if (ar.pin_home_tag.strip().length > 0)      referencedTags[ar.pin_home_tag.strip()]      = true;
                if (ar.pin_lim_neg_tag.strip().length > 0)   referencedTags[ar.pin_lim_neg_tag.strip()]   = true;
                if (ar.pin_lim_pos_tag.strip().length > 0)   referencedTags[ar.pin_lim_pos_tag.strip()]   = true;
                if (ar.pin_estop_tag.strip().length > 0)     referencedTags[ar.pin_estop_tag.strip()]     = true;
                if (ar.pos_feedback_tag.strip().length > 0)  referencedTags[ar.pos_feedback_tag.strip()]  = true;
                if (ar.extend_out_tag.strip().length > 0)    referencedTags[ar.extend_out_tag.strip()]    = true;
                if (ar.retract_out_tag.strip().length > 0)   referencedTags[ar.retract_out_tag.strip()]   = true;
                if (ar.fast_out_tag.strip().length > 0)      referencedTags[ar.fast_out_tag.strip()]      = true;
                if (ar.prop_out_tag.strip().length > 0)      referencedTags[ar.prop_out_tag.strip()]      = true;
                if (ar.pwm_out_tag.strip().length > 0)       referencedTags[ar.pwm_out_tag.strip()]       = true;
                if (ar.fwd_out_tag.strip().length > 0)       referencedTags[ar.fwd_out_tag.strip()]       = true;
                if (ar.rev_out_tag.strip().length > 0)       referencedTags[ar.rev_out_tag.strip()]       = true;
                if (ar.brake_out_tag.strip().length > 0)     referencedTags[ar.brake_out_tag.strip()]     = true;
            }
            foreach (ref br; plan.next_bundles) {
                JSONValue pinsObj = parseJSON("{}");
                try { pinsObj = parseJSON(br.pins_json); } catch (Exception) {}
                foreach (pk; pinKeysForBundleKind(br.bundle_kind)) {
                    string tg;
                    bool inv;
                    parseBundlePinSpec(pinsObj, pk, tg, inv);
                    if (tg.length > 0) referencedTags[tg] = true;
                }
            }
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_io_points.length; i++) {
                    string ptUp = g_io_points[i].point.strip().toUpper();
                    if (ptUp.length == 0) continue;
                    bool isIn = (g_io_points[i].direction.toUpper() == "IN" || g_io_points[i].io_type.toUpper() == "DI" ||
                                 ptUp.startsWith("DI") || ptUp.startsWith("AI")) &&
                                !ptUp.startsWith("DO") && !ptUp.startsWith("AO");
                    string ioT = g_io_points[i].io_type.strip().length ? g_io_points[i].io_type.strip().toUpper() : (isIn ? "DI" : "DO");
                    string defTag = ioT ~ "." ~ ptUp;
                    if (g_io_points[i].mirror_global.strip().length == 0 && (defTag in referencedTags)) {
                        g_io_points[i].mirror_global = defTag;
                        g_io_points[i].dirty = true;
                        updatedHalPoints ~= g_io_points[i];
                    } else if (g_io_points[i].mirror_global.strip().length > 0 && (g_io_points[i].mirror_global.strip() in referencedTags)) {
                        updatedHalPoints ~= g_io_points[i];
                    }
                }
            }
        }

        // 4. Persist axis_config + equipment_bundles + patchbay_nodes + sheets atomically in SQLite WAL & reload in-process
        string dbErr;
        synchronized (g_db_mutex) {
            if (g_db is null) {
                return HttpResponse.json(`{"ok":false,"error":"Active SQLite cartridge unavailable"}`, 500);
            }
            ensureAxisConfigTableOnDb(g_db);
            ensureEquipmentBundlesTableOnDb(g_db);
            execSql(g_db, "BEGIN IMMEDIATE;");
            bool committed = false;
            scope(exit) {
                if (!committed) execSql(g_db, "ROLLBACK;");
            }

            EquipmentBundleRow[string] curBundleLower;
            foreach (ref cb; plan.cur_bundles) curBundleLower[cb.bundle_name.toLower()] = cb;
            string[2][] changedKindBundles;

            // Delete removed axes
            foreach (delNm; plan.deleted_axes) {
                sqlite3_stmt* dSt = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM axis_config WHERE name=?1;", -1, &dSt, null) == SQLITE_OK && dSt !is null) {
                    sqlite3_bind_text(dSt, 1, delNm.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(dSt);
                    sqlite3_finalize(dSt);
                }
                string pfx = delNm ~ ".%";
                sqlite3_stmt* gSt = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_globals WHERE upper(family)='AXIS' AND name LIKE ?1;", -1, &gSt, null) == SQLITE_OK && gSt !is null) {
                    sqlite3_bind_text(gSt, 1, pfx.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(gSt);
                    sqlite3_finalize(gSt);
                }
            }

            // Delete removed equipment_bundles
            foreach (delB; plan.deleted_bundles) {
                sqlite3_stmt* dB = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM equipment_bundles WHERE lower(bundle_name)=lower(?1);", -1, &dB, null) == SQLITE_OK && dB !is null) {
                    sqlite3_bind_text(dB, 1, delB.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(dB);
                    sqlite3_finalize(dB);
                }
                string bPfx = delB ~ ".%";
                foreach (fam; ["CYL", "MOVER", "LOOP"]) {
                    sqlite3_stmt* gB = null;
                    if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_globals WHERE upper(family)=?1 AND lower(name) LIKE lower(?2);", -1, &gB, null) == SQLITE_OK && gB !is null) {
                        sqlite3_bind_text(gB, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gB, 2, bPfx.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(gB);
                        sqlite3_finalize(gB);
                    }
                }
            }

            // Upsert configured axes
            foreach (ref ar; plan.next_axes) {
                if (!upsertAxisConfigOnDb(g_db, ar, dbErr)) {
                    return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(dbErr).toString()), 400);
                }
                if (ar.drive_mode != "CIA402") {
                    if (ar.pos_feedback_tag.strip().length > 0) ensurePatchbayPinGlobalOnDb(g_db, ar.pos_feedback_tag, "AI", "Axis " ~ ar.name ~ " pos_feedback");
                    if (ar.extend_out_tag.strip().length > 0)   ensurePatchbayPinGlobalOnDb(g_db, ar.extend_out_tag,   "DO", "Axis " ~ ar.name ~ " extend_out");
                    if (ar.retract_out_tag.strip().length > 0)  ensurePatchbayPinGlobalOnDb(g_db, ar.retract_out_tag,  "DO", "Axis " ~ ar.name ~ " retract_out");
                    if (ar.fast_out_tag.strip().length > 0)     ensurePatchbayPinGlobalOnDb(g_db, ar.fast_out_tag,     "DO", "Axis " ~ ar.name ~ " fast_out");
                    if (ar.prop_out_tag.strip().length > 0)     ensurePatchbayPinGlobalOnDb(g_db, ar.prop_out_tag,     "AO", "Axis " ~ ar.name ~ " prop_out");
                    if (ar.pwm_out_tag.strip().length > 0)      ensurePatchbayPinGlobalOnDb(g_db, ar.pwm_out_tag,      "AO", "Axis " ~ ar.name ~ " pwm_out");
                    if (ar.fwd_out_tag.strip().length > 0)      ensurePatchbayPinGlobalOnDb(g_db, ar.fwd_out_tag,      "DO", "Axis " ~ ar.name ~ " fwd_out");
                    if (ar.rev_out_tag.strip().length > 0)      ensurePatchbayPinGlobalOnDb(g_db, ar.rev_out_tag,      "DO", "Axis " ~ ar.name ~ " rev_out");
                    if (ar.brake_out_tag.strip().length > 0)    ensurePatchbayPinGlobalOnDb(g_db, ar.brake_out_tag,    "DO", "Axis " ~ ar.name ~ " brake_out");
                }
            }

            // Upsert configured equipment_bundles + ensure any newly bound pin tags exist in GVL
            foreach (ref br; plan.next_bundles) {
                if (auto prevB = br.bundle_name.toLower() in curBundleLower) {
                    if (prevB.bundle_kind != br.bundle_kind) {
                        changedKindBundles ~= [prevB.bundle_name, prevB.bundle_kind];
                        string oldFam = bundleFamilyForKind(prevB.bundle_kind);
                        string oldPfx = prevB.bundle_name ~ ".%";
                        sqlite3_stmt* gOld = null;
                        if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_globals WHERE upper(family)=?1 AND lower(name) LIKE lower(?2);", -1, &gOld, null) == SQLITE_OK && gOld !is null) {
                            sqlite3_bind_text(gOld, 1, oldFam.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(gOld, 2, oldPfx.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(gOld);
                            sqlite3_finalize(gOld);
                        }
                    }
                }
                if (!upsertEquipmentBundleOnDb(g_db, br, dbErr, false)) {
                    return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(dbErr).toString()), 400);
                }
                JSONValue pinsObj = parseJSON("{}");
                try { pinsObj = parseJSON(br.pins_json); } catch (Exception) {}
                foreach (pk; pinKeysForBundleKind(br.bundle_kind)) {
                    string tg;
                    bool inv;
                    parseBundlePinSpec(pinsObj, pk, tg, inv);
                    if (tg.length > 0) {
                        string ioT = (pk.endsWith("_do")) ? "DO"
                            : ((pk.endsWith("_ao") || pk == "rpm_cmd_out") ? "AO"
                            : ((pk == "pv_in" || pk == "rpm_actual_in" || pk == "temp_in") ? "AI" : "DI"));
                        ensurePatchbayPinGlobalOnDb(g_db, tg, ioT, "Bundle " ~ br.bundle_name ~ " pin " ~ pk);
                    }
                }
            }

            // Delete removed patchbay_nodes
            foreach (dnid; plan.deleted_nodes) {
                sqlite3_stmt* nSt = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM patchbay_nodes WHERE node_id=?1;", -1, &nSt, null) == SQLITE_OK && nSt !is null) {
                    sqlite3_bind_text(nSt, 1, dnid.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(nSt);
                    sqlite3_finalize(nSt);
                }
            }

            // Upsert patchbay_nodes
            foreach (ref nr; plan.next_nodes) {
                if (!upsertPatchbayNodeOnDb(g_db, nr, dbErr)) {
                    return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(dbErr).toString()), 400);
                }
            }

            if (plan.has_sheets || plan.next_sheets.length > 1 || (plan.next_sheets.length == 1 && plan.next_sheets[0] != "Main Sheet")) {
                savePatchbaySheetsOnDb(g_db, plan.next_sheets);
            }

            foreach (ref hpt; updatedHalPoints) {
                saveHalIoPointRow(g_db, hpt);
                ensurePatchbayPinGlobalOnDb(g_db, hpt.mirror_global, hpt.io_type, "Onboard Digital I/O (" ~ hpt.point ~ ")");
            }

            // Register custom pin GVL slots declared on fieldbus/port/rack nodes
            foreach (ref nr; plan.next_nodes) {
                if (nr.node_type != "remote_ip" && nr.node_type != "port_device" && nr.node_type != "mechlink_rack" && nr.node_type != "mech_mini") {
                    continue;
                }
                try {
                    auto meta = parseJSON(nr.meta_json);
                    if (meta.type == JSONType.object && "pins" in meta && meta["pins"].type == JSONType.array) {
                        string devNm = ("name" in meta && meta["name"].type == JSONType.string && meta["name"].str.strip().length > 0)
                            ? meta["name"].str.strip()
                            : (("alias_name" in meta && meta["alias_name"].type == JSONType.string && meta["alias_name"].str.strip().length > 0)
                                ? meta["alias_name"].str.strip() : nr.node_id);
                        string famNm = sanitizeFamilyIdent(devNm).toUpper();
                        if (famNm.length == 0) famNm = "MODBUS";
                        foreach (mp; meta["pins"].array) {
                            if (mp.type != JSONType.object) continue;
                            string pnm = ("name" in mp && mp["name"].type == JSONType.string) ? sanitizeAxisConfigIdent(mp["name"].str) : "";
                            if (pnm.length == 0) continue;
                            string ioT = ("io_type" in mp && mp["io_type"].type == JSONType.string) ? mp["io_type"].str.toUpper() : "DI";
                            string fq = ("tag" in mp && mp["tag"].type == JSONType.string && mp["tag"].str.strip().length > 0)
                                ? mp["tag"].str.strip() : (famNm ~ "." ~ pnm);
                            ensurePatchbayPinGlobalOnDb(g_db, fq, ioT, "Patchbay " ~ devNm ~ " pin " ~ pnm);
                        }
                    }
                } catch (Exception) {}
            }

            execSql(g_db, "COMMIT;");
            committed = true;

            // Clean SHM slots for deleted axes (all 26 Wave 2.3 blackboard suffixes)
            if (plan.deleted_axes.length > 0) {
                foreach (delNm; plan.deleted_axes) {
                    GlobalKeyPair[AXIS_BLACKBOARD_SUFFIXES.length] dropTargets;
                    foreach (idx, sfx; AXIS_BLACKBOARD_SUFFIXES) {
                        dropTargets[idx] = GlobalKeyPair("AXIS", delNm ~ "." ~ sfx);
                    }
                    bulkDeleteGlobalsFromShm(dropTargets[]);
                }
            }

            // Clean SHM slots for deleted or kind-changed equipment_bundles
            foreach (delB; plan.deleted_bundles) {
                dropBundleGvlSlotsAndDbRows(null, delB, "");
            }
            foreach (ck; changedKindBundles) {
                dropBundleGvlSlotsAndDbRows(null, ck[0], ck[1]);
            }

            synchronized (g_block_mutex) {
                bool hasAxisFam = false;
                foreach (ref f; g_families) {
                    if (sanitizeFamilyIdent(f.name).toUpper() == "AXIS") { hasAxisFam = true; break; }
                }
                if (!hasAxisFam) {
                    g_families ~= FamilyDef("AXIS", "Declarative Setpoint-Chasing Axis Supervisor tags");
                }
            }

            // Force Enable=false on affected axes BEFORE & AFTER hydration (never auto-enable torque!)
            foreach (axName; plan.affected_axes) {
                writeLiveBoolTagIfPresent("AXIS." ~ axName ~ ".Enable", false);
            }
            foreach (bName; plan.affected_bundles) {
                writeLiveBoolTagIfPresent("CYL."   ~ bName ~ ".CmdExtend",  false);
                writeLiveBoolTagIfPresent("CYL."   ~ bName ~ ".CmdRetract", false);
                writeLiveBoolTagIfPresent("MOVER." ~ bName ~ ".CmdRun",     false);
                writeLiveBoolTagIfPresent("LOOP."  ~ bName ~ ".Enable",     false);
            }

            hydrateAxisSupervisorFromDb(g_db, true);
            hydrateEquipmentBundlesFromDb(g_db, true);
            hydratePatchbayHardwareNodesFromDb(g_db, true);

            foreach (ref ar; plan.next_axes) {
                bool wasAffected = false;
                foreach (af; plan.affected_axes) {
                    if (af == ar.name) { wasAffected = true; break; }
                }
                if (wasAffected) {
                    writeLiveBoolTagIfPresent("AXIS." ~ ar.name ~ ".Enable", false);
                    if (ar.drive_mode == "CIA402" && ar.motion_axis_idx >= 0 && ar.motion_axis_idx <= 7) {
                        writeLiveBoolTagIfPresent(format("MOTION.AXIS%d.Enable", ar.motion_axis_idx), false);
                    }
                }
            }
            if (g_mech_shm !is null) {
                // Bumpless sync TargetPos = ActualPos & NudgeDelta = 0.0 under updated scaling
                axisSupervisorIngress();
                bundleSupervisorIngress();
                axisSupervisorEgress();
                bundleSupervisorEgress();
            }
        }

        if (g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) == SIM_MODE_DRY_RUN) {
            import runtime.sim_backplane : ensureSimMotionSlotsForConfiguredAxes;
            ensureSimMotionSlotsForConfiguredAxes();
        }

        if (updatedHalPoints.length > 0) {
            rebuildFastHalMirrorTable();
        }

        {
            import runtime.sdk_codegen : generateMechSdkFiles;
            generateMechSdkFiles(true);
        }

        rebuildCachedStateAndTelemetry();

        JSONValue outJson = planToStageJson(plan);
        outJson["ok"]              = JSONValue(true);
        outJson["applied_changes"] = JSONValue(cast(long)plan.diffs.length);
        outJson["ecat_restarted"]  = JSONValue(ecatRestarted);
        outJson["state"]           = buildPatchbayStateJson();
        return HttpResponse.jsonVal(outJson, 200);
    }
}

// ============================================================================
// PHASE 2.3: One-Click HMI Axis Supervisor Card Stamper (`stamp-hmi-widget`)
// ============================================================================

HttpResponse stampAxisHmiWidgetCard(JSONValue jb) {
    string rawName = ("name" in jb && jb["name"].type == JSONType.string) ? jb["name"].str : "";
    string cleanName = sanitizeAxisConfigIdent(rawName);
    if (cleanName.length == 0) {
        return HttpResponse.json(`{"ok":false,"error":"Missing valid axis name"}`, 400);
    }

    AxisConfigRow axRow;
    bool foundAxis = false;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            foreach (ref r; loadAxisConfigsFromDb(g_db)) {
                if (r.name == cleanName) {
                    axRow = r;
                    foundAxis = true;
                    break;
                }
            }
        }
    }
    if (!foundAxis) {
        return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("Axis '" ~ cleanName ~ "' not found in axis_config").toString()), 404);
    }

    string unitStr = axRow.units.strip().length > 0 ? axRow.units.strip() : "in";
    string nudgeNegVal = "-0.0625";
    string nudgePosVal = "0.0625";
    string nudgeNegLbl = `NUDGE -1/16"`;
    string nudgePosLbl = `NUDGE +1/16"`;
    double stepVal     = 0.0625;

    string uLow = unitStr.toLower();
    if (uLow == "mm") {
        nudgeNegVal = "-1.0"; nudgePosVal = "1.0";
        nudgeNegLbl = "NUDGE -1.0 mm"; nudgePosLbl = "NUDGE +1.0 mm";
        stepVal = 1.0;
    } else if (uLow == "rev") {
        nudgeNegVal = "-0.05"; nudgePosVal = "0.05";
        nudgeNegLbl = "NUDGE -0.05 rev"; nudgePosLbl = "NUDGE +0.05 rev";
        stepVal = 0.05;
    } else if (uLow == "deg") {
        nudgeNegVal = "-1.0"; nudgePosVal = "1.0";
        nudgeNegLbl = "NUDGE -1.0 deg"; nudgePosLbl = "NUDGE +1.0 deg";
        stepVal = 1.0;
    }

    string lowId = cleanName.toLower();
    string idPfx = "w_axsup_" ~ lowId ~ "_";
    string tagPfx = "AXIS." ~ cleanName ~ ".";
    string tabTitle = "AXIS: " ~ cleanName;

    int targetTab = -1;
    if ("tab_index" in jb && jb["tab_index"].type == JSONType.integer) {
        targetTab = cast(int)jb["tab_index"].integer;
    }

    JSONValue updatedCfg;
    synchronized (g_hmi_mutex) {
        normalizeHmiConfig(g_hmi_cfg);
        JSONValue[] tabsArr;
        if ("tabs" in g_hmi_cfg && g_hmi_cfg["tabs"].type == JSONType.array) {
            tabsArr = g_hmi_cfg["tabs"].array.dup;
        }
        if (targetTab < 0 || targetTab >= cast(int)tabsArr.length) {
            int existingIdx = -1;
            foreach (ti, tv; tabsArr) {
                if (tv.type == JSONType.string && tv.str.strip().toUpper() == tabTitle.toUpper()) {
                    existingIdx = cast(int)ti;
                    break;
                }
            }
            if (existingIdx >= 0) {
                targetTab = existingIdx;
            } else {
                targetTab = cast(int)tabsArr.length;
                tabsArr ~= JSONValue(tabTitle);
                g_hmi_cfg["tabs"] = JSONValue(tabsArr);
            }
        }

        JSONValue[] keptWidgets;
        if ("widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
            foreach (wj; g_hmi_cfg["widgets"].array) {
                if (wj.type == JSONType.object && "id" in wj && wj["id"].type == JSONType.string) {
                    if (wj["id"].str.startsWith(idPfx)) continue;
                }
                keptWidgets ~= wj;
            }
        }

        JSONValue mkLed(string sfx, string lbl, string tag, int x, int y, int w, int h, string col) {
            JSONValue o = parseJSON("{}");
            o["id"]           = JSONValue(idPfx ~ sfx);
            o["type"]         = JSONValue("custom_led");
            o["tab_index"]    = JSONValue(targetTab);
            o["label"]        = JSONValue(lbl);
            o["watch_global"] = JSONValue(tagPfx ~ tag);
            o["write_global"] = JSONValue("");
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue(col);
            return o;
        }

        int cardPrec = (uLow == "in") ? 4 : 3;

        JSONValue mkReadout(string sfx, string lbl, string tag, string u, double mn, double mx, int x, int y, int w, int h, string col) {
            JSONValue o = parseJSON("{}");
            o["id"]           = JSONValue(idPfx ~ sfx);
            o["type"]         = JSONValue("custom_readout");
            o["tab_index"]    = JSONValue(targetTab);
            o["label"]        = JSONValue(lbl);
            o["watch_global"] = JSONValue(tagPfx ~ tag);
            o["write_global"] = JSONValue("");
            o["unit"]         = JSONValue(u);
            o["min_val"]      = JSONValue(mn);
            o["max_val"]      = JSONValue(mx);
            o["step_val"]     = JSONValue(stepVal);
            o["precision"]    = JSONValue(cardPrec);
            o["decimals"]     = JSONValue(cardPrec);
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue(col);
            return o;
        }

        JSONValue mkSpinner(string sfx, string lbl, string tag, string u, double mn, double mx, double stp, int prec, int x, int y, int w, int h, string col) {
            JSONValue o = parseJSON("{}");
            o["id"]           = JSONValue(idPfx ~ sfx);
            o["type"]         = JSONValue("gui_spinner");
            o["tab_index"]    = JSONValue(targetTab);
            o["label"]        = JSONValue(lbl);
            o["watch_global"] = JSONValue(tagPfx ~ tag);
            o["write_global"] = JSONValue(tagPfx ~ tag);
            o["unit"]         = JSONValue(u);
            o["min_val"]      = JSONValue(mn);
            o["max_val"]      = JSONValue(mx);
            o["step_val"]     = JSONValue(stp);
            o["precision"]    = JSONValue(prec);
            o["decimals"]     = JSONValue(prec);
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue(col);
            return o;
        }

        JSONValue mkToggle(string sfx, string lbl, string tag, string onLbl, string offLbl, int x, int y, int w, int h, string col) {
            JSONValue o = parseJSON("{}");
            o["id"]           = JSONValue(idPfx ~ sfx);
            o["type"]         = JSONValue("gui_toggle_slider");
            o["tab_index"]    = JSONValue(targetTab);
            o["label"]        = JSONValue(lbl);
            o["watch_global"] = JSONValue(tagPfx ~ tag);
            o["write_global"] = JSONValue(tagPfx ~ tag);
            o["on_label"]     = JSONValue(onLbl);
            o["off_label"]    = JSONValue(offLbl);
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue(col);
            return o;
        }

        JSONValue mkBtn(string sfx, string lbl, string tag, string setVal, bool pulse, int x, int y, int w, int h, string col) {
            JSONValue o = parseJSON("{}");
            o["id"]           = JSONValue(idPfx ~ sfx);
            o["type"]         = JSONValue("gui_button");
            o["tab_index"]    = JSONValue(targetTab);
            o["label"]        = JSONValue(lbl);
            o["watch_global"] = JSONValue(tagPfx ~ tag);
            o["write_global"] = JSONValue(tagPfx ~ tag);
            o["set_value"]    = JSONValue(setVal);
            if (pulse) {
                o["release_value"] = JSONValue("0");
                o["pulse_ms"]      = JSONValue(220);
            }
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue(col);
            return o;
        }

        JSONValue mkSpotlight(int x, int y, int w, int h) {
            JSONValue o = parseJSON("{}");
            o["id"]              = JSONValue(idPfx ~ "spotlight");
            o["type"]            = JSONValue("custom_alarm_banner");
            o["tab_index"]       = JSONValue(targetTab);
            o["label"]           = JSONValue(cleanName ~ " LIVE DIAGNOSTICS");
            o["watch_global"]    = JSONValue(tagPfx ~ "FaultCode");
            o["write_global"]    = JSONValue("");
            o["axis_name"]       = JSONValue(cleanName);
            o["motion_axis_idx"] = JSONValue(axRow.motion_axis_idx);
            o["require_homing"]  = JSONValue(axRow.require_homing);
            o["soft_min"]        = JSONValue(axRow.soft_min);
            o["soft_max"]        = JSONValue(axRow.soft_max);
            o["min_val"]         = JSONValue(axRow.soft_min);
            o["max_val"]         = JSONValue(axRow.soft_max);
            o["nominal_text"]    = JSONValue("READY / ARMED");
            o["x"] = JSONValue(x); o["y"] = JSONValue(y); o["w"] = JSONValue(w); o["h"] = JSONValue(h);
            o["color"] = JSONValue("#3fb950");
            return o;
        }

        // 13-Widget Declarative Axis Supervisor Control Card + Plain-English Spotlight Strip
        keptWidgets ~= mkLed      ("homed",    cleanName ~ " HOMED",      "IsHomed",      16,  68, 320, 72, "#58a6ff");
        keptWidgets ~= mkLed      ("attarget", cleanName ~ " AT TARGET",  "AtTarget",    352,  68, 320, 72, "#3fb950");
        keptWidgets ~= mkLed      ("fault",    cleanName ~ " FAULT",      "IsFaulted",   688,  68, 320, 72, "#f85149");

        keptWidgets ~= mkReadout  ("actpos",   cleanName ~ " ACTUAL POS", "ActualPos",   unitStr, axRow.soft_min, axRow.soft_max,  16, 148, 488, 96, "#58a6ff");
        keptWidgets ~= mkSpinner  ("tgtpos",   cleanName ~ " TARGET POS", "TargetPos",   unitStr, axRow.soft_min, axRow.soft_max, stepVal, cardPrec, 520, 148, 488, 96, "#3fb950");

        keptWidgets ~= mkToggle   ("enable",   cleanName ~ " TORQUE",     "Enable",      "ARMED", "SAFE", 16, 252, 250, 92, "#3fb950");
        keptWidgets ~= mkBtn      ("fltrst",   "FAULT RESET",             "FaultReset",  "1",     true,  280, 252, 224, 92, "#d29922");
        keptWidgets ~= mkBtn      ("nudgeneg", nudgeNegLbl,               "NudgeDelta",  nudgeNegVal, false, 520, 252, 236, 92, "#58a6ff");
        keptWidgets ~= mkBtn      ("nudgepos", nudgePosLbl,               "NudgeDelta",  nudgePosVal, false, 772, 252, 236, 92, "#58a6ff");

        keptWidgets ~= mkSpinner  ("profvel",  "CRUISE VELOCITY",         "ProfileVel",  unitStr ~ "/s", 0.01, axRow.max_vel, 0.25, 2, 16, 352, 488, 92, "#d2a8ff");
        keptWidgets ~= mkBtn      ("modepp",   "MODE: POSITION CHASE",    "Mode",        "1",     false, 520, 352, 236, 92, "#3fb950");
        keptWidgets ~= mkBtn      ("modehm",   "MODE: HOME SEARCH",       "Mode",        "3",     false, 772, 352, 236, 92, "#d2a8ff");

        keptWidgets ~= mkSpotlight(16, 454, 992, 68);

        g_hmi_cfg["widgets"]        = JSONValue(keptWidgets);
        g_hmi_cfg["layout_cleared"] = JSONValue(0);
        normalizeHmiConfig(g_hmi_cfg);
        updatedCfg = g_hmi_cfg;
    }

    ensureWebappMutex();
    synchronized (g_webapp_mutex) {
        g_webapp.enabled = true;
    }
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            saveHmiConfigRow(g_db, updatedCfg);
        }
    }
    notifyPeerShadowConfigUpdated();
    rebuildCachedStateAndTelemetry();

    JSONValue resp = parseJSON("{}");
    resp["ok"]           = JSONValue(true);
    resp["axis"]         = JSONValue(cleanName);
    resp["tab_index"]    = JSONValue(targetTab);
    resp["tab_title"]    = JSONValue(tabTitle);
    resp["widget_count"] = JSONValue(13);
    return HttpResponse.jsonVal(resp, 200);
}

HttpResponse triggerPatchbayEthercatScan(JSONValue jb) {
    cast(void)jb;
    try { triggerMechMiniDiscoveryProbe(false); } catch (Throwable) {}
    enum string kRootOwnedEcatBin = "/usr/lib/mech/mech-ethercat/mech-ethercat";
    string ecatBin = (geteuid() == 0) ? resolveEcatBinPath() : (exists(kRootOwnedEcatBin) ? kRootOwnedEcatBin : resolveEcatBinPath());
    bool scannedLive = false;
    string scanNote = "";
    if (exists(ecatBin)) {
        try {
            string[] cmd;
            if (geteuid() == 0) {
                cmd = [ecatBin, "--discover-json"];
            } else {
                cmd = ["sudo", "-n", kRootOwnedEcatBin, "--discover-json"];
            }
            auto res = execute(cmd);
            scannedLive = (res.status == 0);
            if (res.status != 0) scanNote = res.output.strip();
        } catch (Exception e) {
            scanNote = e.msg;
        }
    } else {
        scanNote = "mech-ethercat binary not installed; returning SHM/sysfs state";
    }

    JSONValue st = buildPatchbayStateJson();
    st["scanned_live"] = JSONValue(scannedLive);
    if (scanNote.length > 0) st["scan_note"] = JSONValue(scanNote);
    return HttpResponse.jsonVal(st, 200);
}

// ============================================================================
// HTTP Route Dispatcher for `/api/patchbay/*`
// ============================================================================

HttpResponse dispatchPatchbayRoutes(ref HttpRequest req, out bool matched) {
    matched = true;

    if (req.bodyStr.length > 0 && !checkJsonNestingDepth(req.bodyStr, 64)) {
        return HttpResponse.json(`{"ok":false,"error":"JSON nesting depth exceeds maximum limit (64)"}`, 400);
    }

    if (req.path == "/api/patchbay/state" && (req.method == "GET" || req.method == "HEAD")) {
        return HttpResponse.jsonVal(buildPatchbayStateJson(), 200);
    }

    if (req.path == "/api/patchbay/recent-edges" && (req.method == "GET" || req.method == "HEAD")) {
        string sinceMs     = ("since_ms" in req.queryParams)      ? req.queryParams["since_ms"]      : "";
        string sinceEdgeId = ("since_edge_id" in req.queryParams) ? req.queryParams["since_edge_id"] : "";
        return HttpResponse.jsonVal(buildPatchbayRecentEdgesJson(sinceMs, sinceEdgeId), 200);
    }

    if (req.path == "/api/patchbay/stage" && req.method == "POST") {
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"valid":false,"error":"Invalid JSON body"}`, 400);
        }
        auto plan = compilePatchbayStagePlan(jb);
        return HttpResponse.jsonVal(planToStageJson(plan), 200);
    }

    if (req.path == "/api/patchbay/deploy" && req.method == "POST") {
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        return executePatchbayDeploy(jb);
    }

    if (req.path == "/api/patchbay/stamp-hmi-widget" && req.method == "POST") {
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        return stampAxisHmiWidgetCard(jb);
    }

    if (req.path == "/api/patchbay/scan" && req.method == "POST") {
        JSONValue jb = parseJSON("{}");
        try {
            if (req.bodyStr.strip().length > 0) jb = safeParseJson(req.bodyStr);
        } catch (Exception) {}
        return triggerPatchbayEthercatScan(jb);
    }

    matched = false;
    return HttpResponse.init;
}
