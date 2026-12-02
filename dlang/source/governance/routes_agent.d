module governance.routes_agent;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.sync.mutex : Mutex;
import core.stdc.math : fabs;
import core.stdc.stdlib : calloc, free;
import core.stdc.string : memset, memcpy, strlen;
import core.sys.posix.dlfcn : dlopen, dlsym, dlclose, RTLD_NOW, RTLD_LOCAL;
import core.sys.posix.unistd : getpid;
import std.algorithm : sort, canFind;
import std.conv : to;
import std.datetime : Clock;
import std.digest.sha : sha256Of, toHexString;
import std.file : exists, isFile, isDir, mkdirRecurse, rmdirRecurse, remove, writeFile = write, readText;
import std.format : format;
import std.json;
import std.math : isFinite, isNaN;
import std.path : buildPath, buildNormalizedPath, dirName;
import std.process : pipeProcess, Redirect, wait, Config;
import std.string : strip, split, splitLines, startsWith, endsWith, indexOf, lastIndexOf, replace, toLower, toUpper, join, toStringz, fromStringz;

import shm_layout;
import shm_gvl;
import mech.abi : MECH_ABI_VERSION;
import scheduler : g_tasks, g_task_mutex, quiesceAllTaskThreads, syncAllTaskThreads;
import webapp_hmi : g_hmi_cfg, g_hmi_mutex, normalizeHmiConfig;
import storage.schema_migrate;
import storage.snapshot_vault : sqliteBackupActiveDbToFile, sqliteRestoreFileToActiveDb, flushDirtyRuntimeToSqlite;
import storage.cartridge_hydrate : hydrateFromActiveDb;
import runtime.so_compiler : LogicBlock, g_blocks, g_block_mutex, normalizeBlockType,
    generateBlockId, parseBlockParamItems, runSafeCompilerSubprocess, precompileAllActiveBlocks;
import runtime.sdk_codegen : sanitizeFamilyIdent, sanitizeSdkPropIdent, isReservedSdkMember, generateMechSdkFiles;
import runtime.axis_supervisor : AxisConfigRow, ensureAxisConfigTableOnDb, upsertAxisConfigOnDb,
    parseAxisConfigFromJson, buildAxesListJson, hasAnyArmedSupervisedAxis, sanitizeAxisConfigIdent,
    isAxisSupervisorTelemetryGlobal;
import runtime.equipment_bundles : EquipmentBundleRow, ensureEquipmentBundlesTableOnDb, upsertEquipmentBundleOnDb,
    parseEquipmentBundleFromJson, buildEquipmentBundlesListJson, hasAnyArmedEquipmentBundle,
    isEquipmentBundleTelemetryGlobal;
import runtime.control_plane : ensureControlPlaneTablesOnDb;
import runtime.host_actions : getBuiltinHostActionBlocks;
import runtime.blackbox : g_blackbox_img, snapshotBlackboxEntries, blackboxEntryToJson, BlackboxSeverity;
import net.http_core : HttpRequest, HttpResponse, parseBodyJson, jStr, jLong, jDouble, jBool,
    ROLE_ADMIN, isSecretGlobal, invalidateCachedStateAndTelemetry, rebuildCachedStateAndTelemetry;
import net.auth_rbac : studioRoleRank, getLocalStationId, getLocalStationAlias;
import net.routes_fleet : computeCartridgeSha256;
import governance.bdd_verify;

private void safeRemoveSandboxDir(string p) nothrow {
    try {
        if (p.length > 0 && exists(p)) rmdirRecurse(p);
    } catch (Throwable) {}
}

// ============================================================================
// Shadow-SHM C-ABI Sandbox Runtime (Zero Live /dev/shm/mech_gvl Touch!)
// ============================================================================

export extern(C) __gshared MechShmLayout* g_agent_shadow_shm = null;

export extern(C) double mech_shadow_get_float(int idx) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    return shm.globals[idx].num_val;
}

export extern(C) void mech_shadow_set_float(int idx, double val) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    if (!isFinite(val)) val = 0.0;
    auto sl = &shm.globals[idx];
    sl.num_val = val;
    sl.int_val = cast(long)val;
    sl.quality = GVL_QUALITY_GOOD;
}

export extern(C) long mech_shadow_get_int(int idx) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    return shm.globals[idx].int_val;
}

export extern(C) void mech_shadow_set_int(int idx, long val) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto sl = &shm.globals[idx];
    sl.int_val = val;
    sl.num_val = cast(double)val;
    sl.quality = GVL_QUALITY_GOOD;
}

export extern(C) int mech_shadow_get_bool(int idx) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    return shm.globals[idx].int_val != 0 ? 1 : 0;
}

export extern(C) void mech_shadow_set_bool(int idx, int val) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto sl = &shm.globals[idx];
    int b = val != 0 ? 1 : 0;
    sl.int_val = b;
    sl.num_val = b ? 1.0 : 0.0;
    sl.quality = GVL_QUALITY_GOOD;
}

export extern(C) int mech_shadow_find_slot(const(char)* name) nothrow @nogc {
    auto shm = g_agent_shadow_shm;
    if (shm is null || name is null) return -1;
    size_t len = strlen(name);
    if (len == 0 || len >= 160) return -1;
    return shmFindSlotBySlice(shm, name[0 .. len]);
}

export extern(C) double mech_shadow_arg_num(const(char)* name, double defVal) nothrow @nogc {
    cast(void)name;
    return defVal;
}

// ============================================================================
// SQLite Governance Tables (`safety_contracts` & `agent_proposals`)
// ============================================================================

private string colTxt(sqlite3_stmt* st, int col) {
    auto p = sqlite3_column_text(st, col);
    if (p is null) return "";
    return fromStringz(cast(const(char)*)p).idup;
}

private string utcIsoNow() {
    auto u = Clock.currTime().toUTC();
    return format("%04d-%02d-%02dT%02d:%02d:%02dZ", u.year, cast(int)u.month, u.day, u.hour, u.minute, u.second);
}

private string utcCompactStamp() {
    auto u = Clock.currTime().toUTC();
    return format("%04d%02d%02d_%02d%02d%02d", u.year, cast(int)u.month, u.day, u.hour, u.minute, u.second);
}

void ensureGovernanceTablesOnDb(sqlite3* db) {
    if (db is null) return;
    sqlite3_exec(db, `CREATE TABLE IF NOT EXISTS safety_contracts (
        contract_id TEXT PRIMARY KEY,
        enabled INTEGER NOT NULL DEFAULT 1,
        hazard_expr TEXT NOT NULL,
        spoken_hazard TEXT NOT NULL DEFAULT '',
        preferred_guard_var TEXT NOT NULL DEFAULT '',
        preferred_guard_val INTEGER NOT NULL DEFAULT 1,
        preferred_guard_tag TEXT NOT NULL DEFAULT '',
        preferred_guard_spoken TEXT NOT NULL DEFAULT '',
        secondary_guard_var TEXT NOT NULL DEFAULT '',
        secondary_guard_val INTEGER NOT NULL DEFAULT 0,
        secondary_guard_tag TEXT NOT NULL DEFAULT '',
        secondary_guard_spoken TEXT NOT NULL DEFAULT ''
    );`, null, null, null);

    sqlite3_exec(db, `CREATE TABLE IF NOT EXISTS agent_proposals (
        proposal_id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        rationale TEXT NOT NULL DEFAULT '',
        author_agent TEXT NOT NULL DEFAULT 'agent',
        status TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        base_schema_gen INTEGER NOT NULL DEFAULT 0,
        base_cartridge_sha256 TEXT NOT NULL DEFAULT '',
        proposal_json TEXT NOT NULL,
        diff_text TEXT NOT NULL DEFAULT '',
        gate_report_json TEXT NOT NULL DEFAULT '{}',
        bdd_nodes INTEGER NOT NULL DEFAULT 0,
        bdd_us REAL NOT NULL DEFAULT 0.0,
        shadow_cycles INTEGER NOT NULL DEFAULT 0,
        max_scan_us REAL NOT NULL DEFAULT 0.0,
        backup_path TEXT NOT NULL DEFAULT '',
        deployed_schema_gen INTEGER NOT NULL DEFAULT 0
    );`, null, null, null);
}

long countPendingAgentProposalsOnDb(sqlite3* db) nothrow {
    if (db is null) return 0;
    long cnt = 0;
    sqlite3_stmt* st = null;
    if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM agent_proposals WHERE status='VERIFIED_AWAITING_APPROVAL';", -1, &st, null) == SQLITE_OK && st !is null) {
        if (sqlite3_step(st) == SQLITE_ROW) {
            cnt = sqlite3_column_int64(st, 0);
        }
        sqlite3_finalize(st);
    }
    return cnt;
}

private SafetyContractRecord[] loadStationSafetyContractsFromDb(sqlite3* db) {
    SafetyContractRecord[] outArr;
    if (db is null) return outArr;
    ensureGovernanceTablesOnDb(db);
    sqlite3_stmt* st = null;
    if (sqlite3_prepare_v2(db,
        "SELECT contract_id, enabled, hazard_expr, spoken_hazard, preferred_guard_var, preferred_guard_val, preferred_guard_tag, preferred_guard_spoken, secondary_guard_var, secondary_guard_val, secondary_guard_tag, secondary_guard_spoken FROM safety_contracts ORDER BY contract_id ASC;",
        -1, &st, null) != SQLITE_OK || st is null) {
        return outArr;
    }
    scope(exit) sqlite3_finalize(st);
    while (sqlite3_step(st) == SQLITE_ROW) {
        SafetyContractRecord r;
        copyFixed(r.contractId,           colTxt(st, 0));
        r.enabled = sqlite3_column_int(st, 1);
        copyFixed(r.hazardExpr,           colTxt(st, 2));
        copyFixed(r.spokenHazard,         colTxt(st, 3));
        copyFixed(r.preferredGuardVar,    colTxt(st, 4));
        r.preferredGuardVal = sqlite3_column_int(st, 5);
        copyFixed(r.preferredGuardTag,    colTxt(st, 6));
        copyFixed(r.preferredGuardSpoken, colTxt(st, 7));
        copyFixed(r.secondaryGuardVar,    colTxt(st, 8));
        r.secondaryGuardVal = sqlite3_column_int(st, 9);
        copyFixed(r.secondaryGuardTag,    colTxt(st, 10));
        copyFixed(r.secondaryGuardSpoken, colTxt(st, 11));
        outArr ~= r;
    }
    return outArr;
}

// ============================================================================
// Hard Standstill & Axis Disarm Check (`IsEnabled`, `IsBusy`, Velocity)
// ============================================================================

bool checkStandstillAndDisarmState(out string[] activeReasons) {
    activeReasons = null;
    if (hasAnyArmedSupervisedAxis()) {
        activeReasons ~= "Supervised axis armed in AxisSupervisor";
    }
    if (hasAnyArmedEquipmentBundle()) {
        activeReasons ~= "Equipment bundle armed/active";
    }
    if (g_mech_shm !is null && g_mech_shm.header.magic == MECH_SHM_MAGIC) {
        uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
        if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
        for (uint i = 0; i < count; ++i) {
            const(ShmVarSlot)* sl = &g_mech_shm.globals[i];
            string sn = readFixedStr(sl.name);
            if (sn.length == 0) continue;
            string sf = normalizeFamilyStr(readFixedStr(sl.family));
            if (sf != "AXIS" && sf != "MOTION") continue;

            double nv = 0.0;
            long iv = 0;
            char[240] sv = 0;
            shmReadSlotSnapshot(sl, nv, iv, sv);

            string low = sn.toLower();
            if (low.endsWith(".isenabled") || low.endsWith(".enabled") || low.endsWith(".enable")) {
                if (iv != 0 || fabs(nv) > 0.5) {
                    activeReasons ~= format("%s.%s != 0 (axis armed)", sf, sn);
                }
            } else if (low.endsWith(".isbusy") || low.endsWith(".moveabs") || low.endsWith(".jogfwd") || low.endsWith(".jogrev")) {
                if (iv != 0 || fabs(nv) > 0.5) {
                    activeReasons ~= format("%s.%s != 0 (axis busy/moving)", sf, sn);
                }
            } else if (low.endsWith(".actualvel")) {
                if (isFinite(nv) && fabs(nv) > 1e-6) {
                    activeReasons ~= format("%s.%s = %.6g (non-zero velocity)", sf, sn, nv);
                }
            }
        }
    }
    return activeReasons.length == 0;
}

private __gshared Mutex g_gov_deploy_mutex;

private Mutex ensureGovDeployMutex() {
    if (g_gov_deploy_mutex is null) {
        synchronized {
            if (g_gov_deploy_mutex is null) {
                g_gov_deploy_mutex = new Mutex();
            }
        }
    }
    return g_gov_deploy_mutex;
}

/// Capture seqlock generation digest across all `AXIS.*` and `MOTION.*` SHM slots alongside standstill check.
/// Rejects odd `seq` (mid-write) and detects any concurrent TOCTOU toggle between pre-check and SQLite COMMIT.
bool captureStandstillSeqDigest(out ulong outSeqDigest, out string[] activeReasons) {
    outSeqDigest = 0xCBF2_9CE4_8422_2325UL;
    bool ok = checkStandstillAndDisarmState(activeReasons);
    if (g_mech_shm !is null && g_mech_shm.header.magic == MECH_SHM_MAGIC) {
        uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
        if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
        for (uint i = 0; i < count; ++i) {
            const(ShmVarSlot)* sl = &g_mech_shm.globals[i];
            string sn = readFixedStr(sl.name);
            if (sn.length == 0) continue;
            string sf = normalizeFamilyStr(readFixedStr(sl.family));
            if (sf != "AXIS" && sf != "MOTION") continue;
            uint s = atomicLoad!(MemoryOrder.acq)(sl.seq);
            if ((s & 1U) != 0U) {
                activeReasons ~= format("%s.%s concurrent write in progress (odd seq=%u)", sf, sn, s);
                ok = false;
            }
            outSeqDigest ^= (cast(ulong)i << 32) | cast(ulong)s;
            outSeqDigest *= 0x0000_0100_0000_01B3UL;
        }
    }
    return ok && (activeReasons.length == 0);
}

// ============================================================================
// 1. GET /api/agent/topology — Deterministic Machine-Twin Graph
// ============================================================================

private JSONValue buildImmutableContractsJson() {
    JSONValue[] arr;
    foreach (ref fc; IMMUTABLE_FACTORY_SAFETY_CONTRACTS) {
        JSONValue j = parseJSON("{}");
        j["contract_id"]          = JSONValue(fc.id.idup);
        j["immutable"]            = JSONValue(true);
        j["enabled"]              = JSONValue(true);
        j["hazard_expr"]          = JSONValue(fc.expr.idup);
        j["spoken_hazard"]        = JSONValue(fc.spokenHazard.idup);
        j["preferred_guard_var"]  = JSONValue(fc.guard1Var.idup);
        j["preferred_guard_val"]  = JSONValue(fc.guard1Val);
        j["preferred_guard_tag"]  = JSONValue(fc.guard1Tag.idup);
        j["secondary_guard_var"]  = JSONValue(fc.guard2Var.idup);
        j["secondary_guard_val"]  = JSONValue(fc.guard2Val);
        j["secondary_guard_tag"]  = JSONValue(fc.guard2Tag.idup);
        arr ~= j;
    }
    return JSONValue(arr);
}

private JSONValue buildTopologyJson() {
    updateGlobalQualities();
    syncExternalShmSlots();

    uint curGen = 0;
    if (g_mech_shm !is null) {
        curGen = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
    }

    string[] armedReasons;
    bool isStandstill = checkStandstillAndDisarmState(armedReasons);

    // 1. Globals (deterministic sort by canonical key)
    struct GSortItem { string key; JSONValue obj; }
    GSortItem[] gItems;
    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            auto rwm = ensureGlobalMetaRwMutex();
            if (rwm !is null) rwm.reader.lock();
            scope(exit) if (rwm !is null) rwm.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            char[240] sbuf;
            for (uint i = 0; i < count; ++i) {
                string nm = g_global_meta[i].name;
                if (nm.length == 0) continue;
                string fam = normalizeFamilyStr(g_global_meta[i].family);
                auto slot = &g_mech_shm.globals[i];
                string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(slot.var_type);
                double snapNum = 0.0;
                long snapInt = 0;
                shmReadSlotSnapshot(slot, snapNum, snapInt, sbuf);
                string strVal = fromStringz(sbuf.ptr).idup;
                string acc = normalizeAccessScope(g_global_meta[i].access_scope);
                bool secret = isSecretGlobal(nm, vt, strVal);

                JSONValue liveVal;
                if (secret || acc == "private") {
                    if (secret) liveVal = JSONValue("***REDACTED***");
                    else if (vt == "float") liveVal = JSONValue(isFinite(snapNum) ? snapNum : 0.0);
                    else if (vt == "int") liveVal = JSONValue(snapInt);
                    else if (vt == "bool") liveVal = JSONValue(snapInt != 0);
                    else liveVal = JSONValue(strVal);
                } else {
                    if (vt == "float") liveVal = JSONValue(isFinite(snapNum) ? snapNum : 0.0);
                    else if (vt == "int") liveVal = JSONValue(snapInt);
                    else if (vt == "bool") liveVal = JSONValue(snapInt != 0);
                    else liveVal = JSONValue(strVal);
                }

                string key = fam ~ "." ~ nm;
                JSONValue g = parseJSON("{}");
                g["key"]           = JSONValue(key);
                g["family"]        = JSONValue(fam);
                g["name"]          = JSONValue(nm);
                g["var_type"]      = JSONValue(vt);
                g["initial_value"] = JSONValue(secret ? "***REDACTED***" : g_global_meta[i].initial_value);
                g["live_value"]    = liveVal;
                g["access_scope"]  = JSONValue(acc);
                g["writer_owner"]  = JSONValue(normalizeWriterOwnerStr(g_global_meta[i].writer_owner));
                g["bob_exposure"]  = JSONValue(normalizeGlobalBobExposure(g_global_meta[i].bob_exposure));
                g["bob_min_tier"]  = JSONValue(clampGlobalBobMinTier(g_global_meta[i].bob_min_tier));
                g["description"]   = JSONValue(g_global_meta[i].description);
                gItems ~= GSortItem(key, g);
            }
        }
    }
    sort!((a, b) => a.key < b.key)(gItems);
    JSONValue[] globalsArr;
    globalsArr.reserve(gItems.length);
    foreach (ref it; gItems) globalsArr ~= it.obj;

    // 2. Axes & Equipment Bundles
    JSONValue axesRoot = buildAxesListJson();
    JSONValue axesArr = ("axes" in axesRoot) ? axesRoot["axes"] : parseJSON("[]");

    JSONValue ebRoot = buildEquipmentBundlesListJson();
    JSONValue ebArr = ("equipment_bundles" in ebRoot) ? ebRoot["equipment_bundles"]
                    : (("bundles" in ebRoot) ? ebRoot["bundles"] : parseJSON("[]"));

    // 3. Safety Interlocks & Custom Station Safety Contracts
    JSONValue[] interlocksArr;
    JSONValue[] customContractsArr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureControlPlaneTablesOnDb(g_db);
            ensureGovernanceTablesOnDb(g_db);
            {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db,
                    "SELECT id, name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message, sort_order FROM safety_interlocks ORDER BY sort_order ASC, id ASC;",
                    -1, &st, null) == SQLITE_OK && st !is null) {
                    scope(exit) sqlite3_finalize(st);
                    while (sqlite3_step(st) == SQLITE_ROW) {
                        JSONValue row = parseJSON("{}");
                        row["id"]            = JSONValue(sqlite3_column_int64(st, 0));
                        row["name"]          = JSONValue(colTxt(st, 1));
                        row["enabled"]       = JSONValue(sqlite3_column_int(st, 2) != 0);
                        row["cause_tag"]     = JSONValue(colTxt(st, 3));
                        row["cause_op"]      = JSONValue(colTxt(st, 4));
                        row["cause_val"]     = JSONValue(sqlite3_column_double(st, 5));
                        row["effect_target"] = JSONValue(colTxt(st, 6));
                        row["safe_val"]      = JSONValue(sqlite3_column_double(st, 7));
                        row["latch_on_trip"] = JSONValue(sqlite3_column_int(st, 8) != 0);
                        row["message"]       = JSONValue(colTxt(st, 9));
                        row["sort_order"]    = JSONValue(sqlite3_column_int(st, 10));
                        interlocksArr ~= row;
                    }
                }
            }
            {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db,
                    "SELECT contract_id, enabled, hazard_expr, spoken_hazard, preferred_guard_var, preferred_guard_val, preferred_guard_tag FROM safety_contracts ORDER BY contract_id ASC;",
                    -1, &st, null) == SQLITE_OK && st !is null) {
                    scope(exit) sqlite3_finalize(st);
                    while (sqlite3_step(st) == SQLITE_ROW) {
                        string cid = colTxt(st, 0);
                        if (isImmutableFactoryContractId(cid)) continue;
                        JSONValue row = parseJSON("{}");
                        row["contract_id"]         = JSONValue(cid);
                        row["immutable"]           = JSONValue(false);
                        row["enabled"]             = JSONValue(sqlite3_column_int(st, 1) != 0);
                        row["hazard_expr"]         = JSONValue(colTxt(st, 2));
                        row["spoken_hazard"]       = JSONValue(colTxt(st, 3));
                        row["preferred_guard_var"] = JSONValue(colTxt(st, 4));
                        row["preferred_guard_val"] = JSONValue(sqlite3_column_int(st, 5));
                        row["preferred_guard_tag"] = JSONValue(colTxt(st, 6));
                        customContractsArr ~= row;
                    }
                }
            }
        }
    }

    // 4. Function / Callable Blocks
    JSONValue[] blocksArr;
    bool[string] seenBlk;
    auto serializeBlk = (const ref LogicBlock b) {
        string bt = normalizeBlockType(b.block_type);
        JSONValue[] pArr;
        foreach (pi; parseBlockParamItems(b.params_spec.length ? b.params_spec : b.params, b.params_json)) {
            JSONValue pj = parseJSON("{}");
            pj["name"]        = JSONValue(pi.name);
            pj["var_type"]    = JSONValue(pi.var_type.length ? pi.var_type : "float");
            pj["default_val"] = JSONValue(pi.default_val);
            pj["description"] = JSONValue(pi.description);
            pArr ~= pj;
        }
        JSONValue bj = parseJSON("{}");
        bj["id"]                  = JSONValue(b.block_id.length ? b.block_id : ("blk_" ~ b.name));
        bj["name"]                = JSONValue(b.name);
        bj["family"]              = JSONValue(normalizeFamilyStr(b.family));
        bj["block_type"]          = JSONValue(bt);
        bj["task_name"]           = JSONValue(b.task_name);
        bj["enabled"]             = JSONValue(b.enabled);
        bj["execution_class"]     = JSONValue(normalizeBlockExecutionClass(bt == "HOST_ACTION" ? "HOST_ACTION" : b.execution_class));
        bj["bob_exposure"]        = JSONValue(normalizeBlockBobExposure(b.bob_exposure));
        bj["bob_min_tier"]        = JSONValue(clampBlockBobMinTier(b.bob_min_tier));
        bj["bob_require_confirm"] = JSONValue(b.bob_require_confirm);
        bj["bob_spoken_alias"]    = JSONValue(b.bob_spoken_alias);
        bj["description"]         = JSONValue(b.description);
        bj["parameters"]          = JSONValue(pArr);
        return bj;
    };
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            seenBlk[b.name.toLower()] = true;
            blocksArr ~= serializeBlk(b);
        }
    }
    foreach (hb; getBuiltinHostActionBlocks()) {
        if ((hb.name.toLower() in seenBlk) is null) {
            blocksArr ~= serializeBlk(hb);
        }
    }

    // 5. HMI Summary (tabs + widget bindings)
    JSONValue hmiSummary = parseJSON("{}");
    synchronized (g_hmi_mutex) {
        JSONValue cfg = g_hmi_cfg;
        normalizeHmiConfig(cfg);
        hmiSummary["title"] = ("title" in cfg && cfg["title"].type == JSONType.string) ? cfg["title"] : JSONValue("OPERATOR HMI");
        hmiSummary["tabs"]  = ("tabs" in cfg && cfg["tabs"].type == JSONType.array) ? cfg["tabs"] : parseJSON("[]");
        JSONValue[] wBindings;
        if ("widgets" in cfg && cfg["widgets"].type == JSONType.array) {
            foreach (w; cfg["widgets"].array) {
                if (w.type != JSONType.object) continue;
                JSONValue wb = parseJSON("{}");
                wb["id"]           = JSONValue(jStr(w, "id"));
                wb["type"]         = JSONValue(jStr(w, "type"));
                wb["tab_index"]    = JSONValue(jLong(w, "tab_index", 0));
                wb["label"]        = JSONValue(jStr(w, "label"));
                wb["watch_global"] = JSONValue(jStr(w, "watch_global"));
                wb["write_global"] = JSONValue(jStr(w, "write_global"));
                wb["target_block"] = JSONValue(jStr(w, "target_block", jStr(w, "action_val")));
                wBindings ~= wb;
            }
        }
        hmiSummary["widget_count"] = JSONValue(cast(long)wBindings.length);
        hmiSummary["widgets"]      = JSONValue(wBindings);
    }

    JSONValue[] armedJson;
    foreach (ar; armedReasons) armedJson ~= JSONValue(ar);

    JSONValue root = parseJSON("{}");
    root["ok"]                         = JSONValue(true);
    root["studio_version"]             = JSONValue(MECH_STUDIO_VERSION);
    root["abi_version"]                = JSONValue(MECH_ABI_VERSION);
    root["station_id"]                 = JSONValue(getLocalStationId());
    root["station_alias"]              = JSONValue(getLocalStationAlias());
    root["schema_gen"]                 = JSONValue(cast(long)curGen);
    root["cartridge_sha256"]           = JSONValue(computeCartridgeSha256());
    root["axes_armed_or_busy"]         = JSONValue(!isStandstill);
    root["standstill_ready"]           = JSONValue(isStandstill);
    root["armed_reasons"]              = JSONValue(armedJson);
    root["globals"]                    = JSONValue(globalsArr);
    root["axes"]                       = axesArr;
    root["equipment_bundles"]          = ebArr;
    root["safety_interlocks"]          = JSONValue(interlocksArr);
    root["callable_blocks"]            = JSONValue(blocksArr);
    root["hmi_summary"]                = hmiSummary;
    root["immutable_safety_contracts"] = buildImmutableContractsJson();
    root["safety_contracts"]           = JSONValue(customContractsArr);
    return root;
}

// ============================================================================
// 2. GET /api/agent/incidents — Trips, Faults, Overruns & Non-Private Ring Snapshot
// ============================================================================

private JSONValue buildNonPrivateGvlSnapshot() {
    JSONValue snap = parseJSON("{}");
    if (g_mech_shm is null) return snap;
    synchronized (g_gvl_mutex) {
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) rwm.reader.lock();
        scope(exit) if (rwm !is null) rwm.reader.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        char[240] sbuf;
        for (uint i = 0; i < count; ++i) {
            string nm = g_global_meta[i].name;
            if (nm.length == 0) continue;
            string acc = normalizeAccessScope(g_global_meta[i].access_scope);
            if (acc == "private") continue;
            string fam = normalizeFamilyStr(g_global_meta[i].family);
            auto slot = &g_mech_shm.globals[i];
            string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(slot.var_type);
            double nv = 0.0;
            long iv = 0;
            shmReadSlotSnapshot(slot, nv, iv, sbuf);
            string sv = fromStringz(sbuf.ptr).idup;
            if (isSecretGlobal(nm, vt, sv)) continue;
            string key = fam ~ "." ~ nm;
            if (vt == "float") snap[key] = JSONValue(isFinite(nv) ? nv : 0.0);
            else if (vt == "int") snap[key] = JSONValue(iv);
            else if (vt == "bool") snap[key] = JSONValue(iv != 0);
            else snap[key] = JSONValue(sv);
        }
    }
    return snap;
}

private JSONValue buildIncidentsJson() {
    uint curGen = 0;
    uint tripCount = 0;
    if (g_mech_shm !is null) {
        curGen    = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        tripCount = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.interlock_trip_count);
    }

    // 1. Interlock trips & FSM timeout faults from SQLite `fsm_flight_log` + SHM flight ring
    JSONValue[] interlockTrips;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureControlPlaneTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db,
                "SELECT seq, ts_ns, wall_time, machine_name, event_kind, trigger_tag, fault_code, trigger_val, label FROM fsm_flight_log WHERE event_kind IN (2, 3) ORDER BY id DESC LIMIT 64;",
                -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    JSONValue ev = parseJSON("{}");
                    ev["seq"]          = JSONValue(sqlite3_column_int64(st, 0));
                    ev["ts_ns"]        = JSONValue(sqlite3_column_int64(st, 1));
                    ev["wall_time"]    = JSONValue(colTxt(st, 2));
                    ev["machine_name"] = JSONValue(colTxt(st, 3));
                    int ek = sqlite3_column_int(st, 4);
                    ev["event_kind"]   = JSONValue(ek == 3 ? "INTERLOCK_TRIP" : "FSM_TIMEOUT_FAULT");
                    ev["trigger_tag"]  = JSONValue(colTxt(st, 5));
                    ev["fault_code"]   = JSONValue(sqlite3_column_int(st, 6));
                    ev["trigger_val"]  = JSONValue(sqlite3_column_double(st, 7));
                    ev["label"]        = JSONValue(colTxt(st, 8));
                    interlockTrips ~= ev;
                }
            }
        }
    }

    // 2. Axis / Drive Fault Transitions (live SHM faulted axes)
    JSONValue[] axisFaults;
    if (g_mech_shm !is null) {
        uint count = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
        if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
        for (uint i = 0; i < count; ++i) {
            const(ShmVarSlot)* sl = &g_mech_shm.globals[i];
            string sn = readFixedStr(sl.name);
            string sf = normalizeFamilyStr(readFixedStr(sl.family));
            if ((sf == "AXIS" && sn.toLower().endsWith(".isfaulted")) ||
                (sf == "MOTION" && sn.toLower().endsWith(".fault"))) {
                double nv = 0.0;
                long iv = 0;
                char[240] sv = 0;
                shmReadSlotSnapshot(sl, nv, iv, sv);
                if (iv != 0 || fabs(nv) > 0.5) {
                    JSONValue af = parseJSON("{}");
                    af["tag"]        = JSONValue(sf ~ "." ~ sn);
                    af["updated_ns"] = JSONValue(cast(long)sl.updated_ns);
                    axisFaults ~= af;
                }
            }
        }
    }

    // 3. Cycle-budget overruns & blackbox fault events
    JSONValue[] cycleOverruns;
    synchronized (g_task_mutex) {
        foreach (ref t; g_tasks) {
            if (t.overrun_count > 0 || t.exceed_count > 0 || t.consec_faults > 0) {
                JSONValue co = parseJSON("{}");
                co["task_name"]     = JSONValue(t.task_name);
                co["interval_ms"]   = JSONValue(t.interval_ms);
                co["max_cycle_ms"]  = JSONValue(t.max_cycle_ms);
                co["overrun_count"] = JSONValue(t.overrun_count);
                co["exceed_count"]  = JSONValue(t.exceed_count);
                co["consec_faults"] = JSONValue(t.consec_faults);
                cycleOverruns ~= co;
            }
        }
    }
    JSONValue[] blackboxFaults;
    if (g_blackbox_img !is null) {
        foreach (ref e; snapshotBlackboxEntries(g_blackbox_img, 32, BlackboxSeverity.WARN)) {
            blackboxFaults ~= blackboxEntryToJson(e);
        }
    }

    // 4. Ring-buffer snapshots of non-private GVL tags captured at trip time
    bool[string] nonPrivateAllowed;
    JSONValue liveNonPriv = buildNonPrivateGvlSnapshot();
    if (liveNonPriv.type == JSONType.object) {
        foreach (string k, _; liveNonPriv.object) {
            nonPrivateAllowed[k] = true;
        }
    }

    JSONValue[] flightSnapshots;
    synchronized (g_gvl_mutex) {
        foreach (ref rec; g_flight_recordings) {
            JSONValue fr = parseJSON("{}");
            fr["id"]            = JSONValue(rec.id);
            fr["timestamp"]     = JSONValue(rec.timestamp);
            fr["fault_source"]  = JSONValue(rec.fault_source);
            fr["fault_message"] = JSONValue(rec.fault_message);
            JSONValue filteredFrames = parseJSON("[]");
            if (rec.snapshot_json.type == JSONType.object && "frames" in rec.snapshot_json && rec.snapshot_json["frames"].type == JSONType.array) {
                JSONValue[] outFrames;
                foreach (frm; rec.snapshot_json["frames"].array) {
                    if (frm.type != JSONType.object) continue;
                    JSONValue cleanFrm = parseJSON("{}");
                    if ("timestamp" in frm) cleanFrm["timestamp"] = frm["timestamp"];
                    JSONValue cleanGlobals = parseJSON("{}");
                    if ("globals" in frm && frm["globals"].type == JSONType.object) {
                        foreach (string gk, JSONValue gv; frm["globals"].object) {
                            if (gk in nonPrivateAllowed) {
                                cleanGlobals[gk] = gv;
                            }
                        }
                    }
                    cleanFrm["globals"] = cleanGlobals;
                    outFrames ~= cleanFrm;
                }
                filteredFrames = JSONValue(outFrames);
            }
            fr["frames"] = filteredFrames;
            flightSnapshots ~= fr;
        }
    }

    JSONValue root = parseJSON("{}");
    root["ok"]                    = JSONValue(true);
    root["studio_version"]        = JSONValue(MECH_STUDIO_VERSION);
    root["schema_gen"]            = JSONValue(cast(long)curGen);
    root["cartridge_sha256"]      = JSONValue(computeCartridgeSha256());
    root["interlock_trip_count"]  = JSONValue(cast(long)tripCount);
    root["interlock_trips"]       = JSONValue(interlockTrips);
    root["axis_faults"]           = JSONValue(axisFaults);
    root["cycle_overruns"]        = JSONValue(cycleOverruns);
    root["blackbox_faults"]       = JSONValue(blackboxFaults);
    root["flight_snapshots"]      = JSONValue(flightSnapshots);
    root["non_private_gvl_ring"]  = liveNonPriv;
    return root;
}

// ============================================================================
// 3. POST /api/agent/proposals — Synchronous 3-Gate Verification Pipeline
// ============================================================================

private struct ShadowTagSpec {
    string family;
    string name;
    string key;
    string varType;
    string initVal;
    string accessScope;
    string writerOwner;
    string bobExposure;
    int    bobMinTier;
    string description;
    bool   isProposed;
    int    slotIdx = -1;
}

private struct ShadowInterlockSpec {
    string name;
    bool   enabled = true;
    string causeTag;
    string causeOp = "==";
    double causeVal = 1.0;
    string effectTarget;
    double safeVal = 0.0;
    bool   latchOnTrip = false;
    string message;
    int    causeSlot  = -1;
    int    effectSlot = -1;
}

private struct CompiledShadowBlock {
    string name;
    string family;
    string taskName;
    string executionClass;
    string soPath;
    void*  dlHandle = null;
    extern(C) int function() nothrow @nogc fnNogc = null;
}

private bool isValidVarType(string vt) pure nothrow @safe {
    return vt == "bool" || vt == "int" || vt == "float" || vt == "string" || vt == "time" || vt == "date";
}

private bool isValidCmpOp(string op) pure nothrow @safe {
    return op == "==" || op == "!=" || op == ">" || op == ">=" || op == "<" || op == "<=";
}

private double parseDoubleSafe(JSONValue jv, double defVal = 0.0) {
    if (jv.type == JSONType.float_) return jv.floating;
    if (jv.type == JSONType.integer) return cast(double)jv.integer;
    if (jv.type == JSONType.uinteger) return cast(double)jv.uinteger;
    if (jv.type == JSONType.true_) return 1.0;
    if (jv.type == JSONType.false_) return 0.0;
    if (jv.type == JSONType.string) {
        string s = jv.str.strip().toLower();
        if (s == "true" || s == "on") return 1.0;
        if (s == "false" || s == "off") return 0.0;
        try { return to!double(s); } catch (Exception) {}
    }
    return defVal;
}

private string jsonScalarToStr(JSONValue jv, string defVal = "") {
    if (jv.type == JSONType.string) return jv.str;
    if (jv.type == JSONType.true_) return "true";
    if (jv.type == JSONType.false_) return "false";
    if (jv.type == JSONType.integer) return to!string(jv.integer);
    if (jv.type == JSONType.uinteger) return to!string(jv.uinteger);
    if (jv.type == JSONType.float_) return format("%.15g", jv.floating);
    return defVal;
}

private string canonicalizeTagKey(string rawTag, string defaultFam = "GENERAL") {
    string clean = rawTag.strip();
    if (clean.length > 4 && (clean[0 .. 4].toUpper() == "GVL:" || clean[0 .. 4].toUpper() == "TAG:")) {
        clean = clean[4 .. $].strip();
    }
    if (clean.length > 2 && clean[0 .. 2].toLower() == "g.") {
        clean = clean[2 .. $].strip();
    }
    string f, n;
    splitGlobalPath(clean, f, n);
    string fam = f.length > 0 ? normalizeFamilyStr(f) : normalizeFamilyStr(defaultFam);
    return n.length > 0 ? (fam ~ "." ~ n) : "";
}

private string[] checkForbiddenSandboxCodeTokens(string code) {
    static immutable string[] FORBIDDEN = [
        "std.process",
        "std.socket",
        "std.file",
        "std.net.curl",
        "core.sys.posix",
        "core.stdc.stdlib",
        "extern(C)",
        "extern (C)",
        "extern(System)",
        "extern (System)",
        "pragma(mangle",
        "executeShell",
        "spawnProcess",
        "pipeProcess",
        "system(",
        "popen(",
        "dlopen",
        "__traits(compiles",
        "import(\""
    ];
    string[] hits;
    foreach (tok; FORBIDDEN) {
        if (code.indexOf(tok) >= 0) {
            hits ~= tok;
        }
    }
    return hits;
}

private string generateShadowMechSdkD(const(ShadowTagSpec)[] tags) {
    string[] famNames;
    bool[string] famSeen;
    foreach (ref t; tags) {
        if (t.family !in famSeen) {
            famSeen[t.family] = true;
            famNames ~= t.family;
        }
    }

    string outCode =
        "module mech_sdk;\n" ~
        "import core.stdc.math : fabs, sqrt, sin, cos, fmin, fmax;\n" ~
        "import std.math : isFinite;\n" ~
        "extern(C) double mech_shadow_get_float(int idx) nothrow @nogc;\n" ~
        "extern(C) void   mech_shadow_set_float(int idx, double val) nothrow @nogc;\n" ~
        "extern(C) long   mech_shadow_get_int(int idx) nothrow @nogc;\n" ~
        "extern(C) void   mech_shadow_set_int(int idx, long val) nothrow @nogc;\n" ~
        "extern(C) int    mech_shadow_get_bool(int idx) nothrow @nogc;\n" ~
        "extern(C) void   mech_shadow_set_bool(int idx, int val) nothrow @nogc;\n" ~
        "extern(C) int    mech_shadow_find_slot(const(char)* name) nothrow @nogc;\n" ~
        "extern(C) double mech_shadow_arg_num(const(char)* name, double defVal) nothrow @nogc;\n\n" ~
        "double arg_float(const(char)* name, double defVal = 0.0) nothrow @nogc { return mech_shadow_arg_num(name, defVal); }\n" ~
        "long   arg_int(const(char)* name, long defVal = 0) nothrow @nogc { return cast(long)mech_shadow_arg_num(name, cast(double)defVal); }\n" ~
        "bool   arg_bool(const(char)* name, bool defVal = false) nothrow @nogc { return mech_shadow_arg_num(name, defVal ? 1.0 : 0.0) >= 0.5; }\n\n";

    auto emitShadowSlotProp = (ref string dst, string pname, int slotIdx, string varType) {
        if (varType == "bool") {
            dst ~= format("    @property bool %s() const nothrow @nogc { return mech_shadow_get_bool(%d) != 0; }\n", pname, slotIdx);
            dst ~= format("    @property void %s(bool v) nothrow @nogc { mech_shadow_set_bool(%d, v ? 1 : 0); }\n", pname, slotIdx);
        } else if (varType == "int") {
            dst ~= format("    @property long %s() const nothrow @nogc { return mech_shadow_get_int(%d); }\n", pname, slotIdx);
            dst ~= format("    @property void %s(long v) nothrow @nogc { mech_shadow_set_int(%d, v); }\n", pname, slotIdx);
        } else if (varType == "float") {
            dst ~= format("    @property double %s() const nothrow @nogc { return mech_shadow_get_float(%d); }\n", pname, slotIdx);
            dst ~= format("    @property void %s(double v) nothrow @nogc { mech_shadow_set_float(%d, v); }\n", pname, slotIdx);
        }
    };

    foreach (fam; famNames) {
        string sfam = sanitizeFamilyIdent(fam);
        string[] subNames;
        bool[string] subSeen;
        foreach (ref t; tags) {
            if (t.family != fam || t.slotIdx < 0) continue;
            ptrdiff_t dot = t.name.indexOf('.');
            if (dot > 0 && dot + 1 < cast(ptrdiff_t)t.name.length) {
                string sub = sanitizeSdkPropIdent(t.name[0 .. cast(size_t)dot]);
                if (sub.length > 0 && !isReservedSdkMember(sub) && (sub in subSeen) is null) {
                    subSeen[sub] = true;
                    subNames ~= sub;
                }
            }
        }
        foreach (sub; subNames) {
            outCode ~= format("struct ShadowSub_%s_%s {\n", sfam, sub);
            bool[string] leafSeen;
            foreach (ref t; tags) {
                if (t.family != fam || t.slotIdx < 0) continue;
                ptrdiff_t dot = t.name.indexOf('.');
                if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)t.name.length) continue;
                if (sanitizeSdkPropIdent(t.name[0 .. cast(size_t)dot]) != sub) continue;
                string leaf = sanitizeSdkPropIdent(t.name[cast(size_t)(dot + 1) .. $]);
                if (leaf.length == 0 || isReservedSdkMember(leaf)) continue;
                foreach (cand; [leaf, leaf.toLower(), leaf.toUpper()]) {
                    if (cand.length > 0 && !isReservedSdkMember(cand) && (cand in leafSeen) is null) {
                        leafSeen[cand] = true;
                        emitShadowSlotProp(outCode, cand, t.slotIdx, t.varType);
                    }
                }
            }
            outCode ~= "}\n";
        }

        outCode ~= "struct ShadowFam_" ~ sfam ~ " {\n";
        bool[string] propSeen;
        foreach (sub; subNames) {
            foreach (scand; [sub, sub.toLower(), sub.toUpper()]) {
                if (scand.length > 0 && !isReservedSdkMember(scand) && (scand in propSeen) is null) {
                    propSeen[scand] = true;
                    outCode ~= format("    ShadowSub_%s_%s %s;\n", sfam, sub, scand);
                }
            }
        }
        foreach (ref t; tags) {
            if (t.family != fam || t.slotIdx < 0) continue;
            string prop = sanitizeSdkPropIdent(t.name);
            if (prop.length == 0 || isReservedSdkMember(prop)) continue;
            foreach (cand; [prop, prop.toLower(), prop.toUpper()]) {
                if (cand.length > 0 && !isReservedSdkMember(cand) && (cand in propSeen) is null) {
                    propSeen[cand] = true;
                    emitShadowSlotProp(outCode, cand, t.slotIdx, t.varType);
                }
            }
        }
        outCode ~= "}\n";
    }

    outCode ~= "struct ShadowGlobalAccessor {\n";
    bool[string] rootSeen;
    foreach (fam; famNames) {
        string sfam = sanitizeFamilyIdent(fam);
        foreach (fcand; [sfam, sfam.toLower(), sfam.toUpper()]) {
            string memberName = isReservedSdkMember(fcand) ? (fcand ~ "_") : fcand;
            if (memberName.length > 0 && (memberName !in rootSeen)) {
                rootSeen[memberName] = true;
                outCode ~= format("    ShadowFam_%s %s;\n", sfam, memberName);
            }
        }
    }
    foreach (ref t; tags) {
        if (t.family != "GENERAL" || t.slotIdx < 0) continue;
        string prop = sanitizeSdkPropIdent(t.name);
        if (prop.length == 0 || isReservedSdkMember(prop)) continue;
        foreach (cand; [prop, prop.toLower(), prop.toUpper()]) {
            if (cand.length > 0 && !isReservedSdkMember(cand) && (cand in rootSeen) is null) {
                rootSeen[cand] = true;
                emitShadowSlotProp(outCode, cand, t.slotIdx, t.varType);
            }
        }
    }
    outCode ~=
        "    double get_float(const(char)* nm) const nothrow @nogc { int s = mech_shadow_find_slot(nm); return s >= 0 ? mech_shadow_get_float(s) : 0.0; }\n" ~
        "    void   set_float(const(char)* nm, double v) nothrow @nogc { int s = mech_shadow_find_slot(nm); if (s >= 0) mech_shadow_set_float(s, v); }\n" ~
        "    long   get_int(const(char)* nm) const nothrow @nogc { int s = mech_shadow_find_slot(nm); return s >= 0 ? mech_shadow_get_int(s) : 0; }\n" ~
        "    void   set_int(const(char)* nm, long v) nothrow @nogc { int s = mech_shadow_find_slot(nm); if (s >= 0) mech_shadow_set_int(s, v); }\n" ~
        "    bool   get_bool(const(char)* nm) const nothrow @nogc { int s = mech_shadow_find_slot(nm); return s >= 0 ? (mech_shadow_get_bool(s) != 0) : false; }\n" ~
        "    void   set_bool(const(char)* nm, bool v) nothrow @nogc { int s = mech_shadow_find_slot(nm); if (s >= 0) mech_shadow_set_bool(s, v ? 1 : 0); }\n" ~
        "}\n" ~
        "__gshared ShadowGlobalAccessor g;\n";
    return outCode;
}

private bool verifyGoldmontDisasmZeroForbidden(string soPath, out string errOut) {
    errOut = "";
    try {
        auto pipes = pipeProcess(["objdump", "-d", soPath], Redirect.stdout | Redirect.stderr, null, Config.none);
        string disOut;
        foreach (chunk; pipes.stdout.byChunk(8192)) {
            disOut ~= cast(const(char)[])chunk;
        }
        int rc = wait(pipes.pid);
        if (rc != 0) {
            errOut = "objdump -d failed on compiled sandbox .so";
            return false;
        }
        static immutable string[] FORBIDDEN_MNEMONICS = [
            "vmov", "vpxor", "vxorps", "vxorpd", "vpadd", "vpsub", "vpcmpeq",
            "vzeroupper", "vzeroall", "vfmadd", "vfmsub", "vfnmadd", "vfnmsub",
            "andn", "bextr", "blsi", "blsmsk", "blsr", "shlx", "shrx", "sarx",
            "mulx", "rorx", "bzhi", "pdep", "pext", "lzcnt"
        ];
        foreach (ln; disOut.splitLines()) {
            if (ln.indexOf("%ymm") >= 0 || ln.indexOf("%zmm") >= 0) {
                errOut = "Forbidden AVX/AVX-512 vector register in sandbox .so: " ~ ln.strip();
                return false;
            }
            ptrdiff_t tab1 = ln.indexOf('\t');
            if (tab1 < 0) continue;
            string rest = ln[cast(size_t)(tab1 + 1) .. $];
            ptrdiff_t tab2 = rest.indexOf('\t');
            string insn = (tab2 >= 0 ? rest[cast(size_t)(tab2 + 1) .. $] : rest).strip();
            if (insn.length == 0) continue;
            auto parts = insn.split();
            if (parts.length == 0) continue;
            string mnem = parts[0].toLower();
            foreach (bad; FORBIDDEN_MNEMONICS) {
                if (mnem == bad || ((bad.startsWith("vm") || bad.startsWith("vp") || bad.startsWith("vf")) && mnem.startsWith(bad))) {
                    errOut = "Forbidden non-Goldmont instruction '" ~ mnem ~ "' in sandbox .so";
                    return false;
                }
            }
        }
        return true;
    } catch (Exception e) {
        errOut = "Failed executing objdump ISA check: " ~ e.msg;
        return false;
    }
}

private struct SymbolicCondTerm {
    string tag;
    string op = "==";
    double val = 1.0;
}

private struct SymbolicIntermDef {
    SymbolicCondTerm[] conds; // Effective conjunction required for this write path to set `sym = true`
}

private string normalizeActiveLowSafetyTag(string rawTag) {
    string t = rawTag.strip();
    string up = t.toUpper();
    if (up.endsWith("ESTOP_N") || up.endsWith("E_STOP_N") ||
        up.endsWith("ESTOP_NC") || up.endsWith("E_STOP_NC") ||
        up.endsWith("ESTOP_24V") || up.endsWith("ESTOP_HEALTHY")) {
        return "IO.ESTOP_OK";
    }
    return t;
}

private string canonicalizeSymbolIdent(string rawExpr) {
    string s = rawExpr.strip();
    if (s.startsWith("g.") || s.startsWith("G.")) {
        return canonicalizeTagKey(s);
    }
    return s;
}

private SymbolicCondTerm[] parseGuardConjuncts(string condExpr) {
    SymbolicCondTerm[] outTerms;
    foreach (rawTerm; condExpr.split("&&")) {
        string term = rawTerm.strip();
        if (term.length == 0) continue;
        bool neg = false;
        while (term.length > 0 && term[0] == '!') {
            neg = !neg;
            term = term[1 .. $].strip();
        }
        if (term.startsWith("(") && term.endsWith(")") && term.length > 2) {
            term = term[1 .. $ - 1].strip();
        }
        string cTag = term;
        string cOp  = "==";
        double cVal = neg ? 0.0 : 1.0;

        foreach (opTok; ["==", "!=", ">=", "<=", ">", "<"]) {
            ptrdiff_t opIdx = term.indexOf(opTok);
            if (opIdx > 0) {
                cTag = term[0 .. cast(size_t)opIdx].strip();
                cOp  = opTok;
                string rhs = term[cast(size_t)(opIdx + opTok.length) .. $].strip();
                if (rhs == "true") cVal = 1.0;
                else if (rhs == "false") cVal = 0.0;
                else { try { cVal = to!double(rhs); } catch (Exception) { cVal = 1.0; } }
                if (neg) {
                    if (cOp == "==") cOp = "!=";
                    else if (cOp == "!=") cOp = "==";
                }
                break;
            }
        }
        outTerms ~= SymbolicCondTerm(normalizeActiveLowSafetyTag(cTag), cOp, cVal);
    }
    return outTerms;
}

private SymbolicCondTerm negateSingleTerm(SymbolicCondTerm t) {
    if (t.op == "==") return SymbolicCondTerm(t.tag, "==", fabs(t.val) >= 0.5 ? 0.0 : 1.0);
    if (t.op == "!=") return SymbolicCondTerm(t.tag, "==", fabs(t.val) >= 0.5 ? 1.0 : 0.0);
    if (t.op == ">=") return SymbolicCondTerm(t.tag, "<",  t.val);
    if (t.op == ">")  return SymbolicCondTerm(t.tag, "<=", t.val);
    if (t.op == "<=") return SymbolicCondTerm(t.tag, ">",  t.val);
    if (t.op == "<")  return SymbolicCondTerm(t.tag, ">=", t.val);
    return SymbolicCondTerm(t.tag, "==", fabs(t.val) >= 0.5 ? 0.0 : 1.0);
}

/// Extract symbolic actuator transitions (`if (...) { g.FAM.TAG = true; }`) AND intermediate variable definitions from proposed Dlang block code for ROBDD Gate B.
private MultiClauseBddStep[] extractBlockActuationStepsForRobdd(
    string code,
    ref SymbolicIntermDef[][string] ioIntermDefs,
    ref bool[string] ioWrittenSoftwareSyms
) {
    MultiClauseBddStep[] steps;
    string[] activeCondTags;
    string[] activeCondOps;
    double[] activeCondVals;
    bool[]   activeCondIsOr;
    int[]    condBraceDepths;
    SymbolicCondTerm[] lastPoppedIfConds;
    int braceDepth = 0;

    MultiClauseBddStep topStep;

    foreach (rawLine; code.splitLines()) {
        string ln = rawLine.strip();
        ptrdiff_t cmt = ln.indexOf("//");
        if (cmt >= 0) ln = ln[0 .. cast(size_t)cmt].strip();
        if (ln.length == 0) continue;

        // Pop leading `}` BEFORE `else` / `if` / `{` on lines like `} else {`
        size_t leadIdx = 0;
        bool poppedAnyOnLine = false;
        SymbolicCondTerm[] justPopped;
        while (leadIdx < ln.length && (ln[leadIdx] == '}' || ln[leadIdx] == ' ' || ln[leadIdx] == '\t')) {
            if (ln[leadIdx] == '}') {
                braceDepth--;
                while (condBraceDepths.length > 0 && condBraceDepths[$ - 1] > braceDepth && condBraceDepths[$ - 1] >= 0) {
                    justPopped ~= SymbolicCondTerm(activeCondTags[$ - 1], activeCondOps[$ - 1], activeCondVals[$ - 1]);
                    activeCondTags  = activeCondTags[0 .. $ - 1];
                    activeCondOps   = activeCondOps[0 .. $ - 1];
                    activeCondVals  = activeCondVals[0 .. $ - 1];
                    activeCondIsOr  = activeCondIsOr[0 .. $ - 1];
                    condBraceDepths = condBraceDepths[0 .. $ - 1];
                    poppedAnyOnLine = true;
                }
            }
            leadIdx++;
        }
        if (poppedAnyOnLine) lastPoppedIfConds = justPopped;
        ln = ln[leadIdx .. $].strip();
        if (ln.length == 0) continue;

        // Support `else {` / `else if (...) {` guard negation for single-clause `if` branches
        if (ln.startsWith("else") && (ln.length == 4 || ln[4] == ' ' || ln[4] == '\t' || ln[4] == '{')) {
            if (lastPoppedIfConds.length == 1) {
                auto negT = negateSingleTerm(lastPoppedIfConds[0]);
                activeCondTags  ~= negT.tag;
                activeCondOps   ~= negT.op;
                activeCondVals  ~= negT.val;
                activeCondIsOr  ~= false;
                condBraceDepths ~= braceDepth + 1;
            }
            ln = ln[4 .. $].strip();
        }

        // Parse `if (...)` guards
        if (ln.startsWith("if ") || ln.startsWith("if(")) {
            ptrdiff_t pOpen = ln.indexOf('(');
            ptrdiff_t pClose = ln.lastIndexOf(')');
            if (pClose < 0) pClose = ln.indexOf(')');
            if (pOpen >= 0 && pClose > pOpen) {
                string condExpr = ln[cast(size_t)(pOpen + 1) .. cast(size_t)pClose].strip();
                auto parsedTerms = parseGuardConjuncts(condExpr);
                foreach (pt; parsedTerms) {
                    if (ln[cast(size_t)(pClose + 1) .. $].indexOf("return") >= 0 && ln.indexOf('{') < 0) {
                        auto inv = negateSingleTerm(pt);
                        activeCondTags  ~= inv.tag;
                        activeCondOps   ~= inv.op;
                        activeCondVals  ~= inv.val;
                        activeCondIsOr  ~= false;
                        condBraceDepths ~= -1; // function-wide post-dominating guard!
                    } else {
                        activeCondTags  ~= pt.tag;
                        activeCondOps   ~= pt.op;
                        activeCondVals  ~= pt.val;
                        activeCondIsOr  ~= false;
                        condBraceDepths ~= braceDepth + 1;
                    }
                }
            }
        }

        foreach (char ch; ln) {
            if (ch == '{') braceDepth++;
        }

        // Record local `bool <ident> = <rhs>;` intermediate variable definitions (two-hop smuggling defense!)
        if ((ln.startsWith("bool ") || ln.startsWith("const bool ") || ln.startsWith("immutable bool ") || ln.startsWith("auto ")) &&
            ln.indexOf('=') > 0 && ln.indexOf("==") < 0) {
            ptrdiff_t eqPos = ln.indexOf('=');
            string declLhs = ln[0 .. cast(size_t)eqPos].strip();
            auto declToks = declLhs.split();
            if (declToks.length >= 2) {
                string varIdent = declToks[$ - 1].strip();
                string rhs = ln[cast(size_t)(eqPos + 1) .. $].strip();
                if (rhs.endsWith(";")) rhs = rhs[0 .. $ - 1].strip();
                ioWrittenSoftwareSyms[varIdent] = true;
                SymbolicCondTerm[] defConds;
                for (size_t ci = 0; ci < activeCondTags.length; ++ci) {
                    defConds ~= SymbolicCondTerm(activeCondTags[ci], activeCondOps[ci], activeCondVals[ci]);
                }
                string rLow = rhs.toLower();
                if (rLow != "false" && rLow != "0" && rLow != "0.0") {
                    if (rLow != "true" && rLow != "1" && rLow != "1.0") {
                        defConds ~= parseGuardConjuncts(rhs);
                    }
                    ioIntermDefs[varIdent] ~= SymbolicIntermDef(defConds);
                }
            }
        }

        // Detect `g.<FAM>.<TAG> = <val>;` or bare `<localVar> = <val>;` or `g.set_bool("<TAG>", <val>)`
        if (ln.startsWith("g.") && ln.indexOf('=') > 0 && ln.indexOf("==") < 0) {
            ptrdiff_t eqPos = ln.indexOf('=');
            string lhs = ln[2 .. cast(size_t)eqPos].strip();
            string rhs = ln[cast(size_t)(eqPos + 1) .. $].strip();
            if (rhs.endsWith(";")) rhs = rhs[0 .. $ - 1].strip();
            string rhsLow = rhs.toLower();
            bool isOff = (rhsLow == "false" || rhsLow == "0" || rhsLow == "0.0");
            bool isOn  = (rhsLow == "true" || rhsLow == "1" || rhsLow == "1.0" || (!isOff && rhsLow.length > 0));

            string canonLhs = canonicalizeTagKey("g." ~ lhs);
            if (canonLhs.length > 0) {
                ioWrittenSoftwareSyms[canonLhs] = true;
                ioWrittenSoftwareSyms["g." ~ lhs] = true;
                if (isOn && !isOff) {
                    SymbolicCondTerm[] defConds;
                    for (size_t ci = 0; ci < activeCondTags.length; ++ci) {
                        defConds ~= SymbolicCondTerm(activeCondTags[ci], activeCondOps[ci], activeCondVals[ci]);
                    }
                    if (rhsLow != "true" && rhsLow != "1" && rhsLow != "1.0" &&
                        rhsLow.indexOf('+') < 0 && rhsLow.indexOf('-') < 0 && rhsLow.indexOf('*') < 0) {
                        defConds ~= parseGuardConjuncts(rhs);
                    }
                    ioIntermDefs[canonLhs] ~= SymbolicIntermDef(defConds);
                }
            }

            MultiClauseBddStep st;
            for (size_t ci = 0; ci < activeCondTags.length && st.numConds < 8; ++ci) {
                size_t k = st.numConds++;
                copyFixed(st.condTags[k], activeCondTags[ci]);
                copyFixed(st.condOps[k],  activeCondOps[ci]);
                st.condVals[k] = activeCondVals[ci];
                st.condIsOr[k] = activeCondIsOr[ci];
            }
            // If RHS itself is a boolean guard expression (e.g. `g.io.SPINDLE = g.diag.flag;`), fold RHS into st.conds!
            if (isOn && !isOff && rhsLow != "true" && rhsLow != "1" && rhsLow != "1.0" &&
                rhsLow.indexOf('+') < 0 && rhsLow.indexOf('-') < 0 && rhsLow.indexOf('*') < 0) {
                foreach (rt; parseGuardConjuncts(rhs)) {
                    if (st.numConds < 8) {
                        size_t k = st.numConds++;
                        copyFixed(st.condTags[k], rt.tag);
                        copyFixed(st.condOps[k],  rt.op);
                        st.condVals[k] = rt.val;
                        st.condIsOr[k] = false;
                    }
                }
            }
            copyFixed(st.actTags[0], lhs);
            st.actVals[0] = isOn && !isOff;
            st.numActs    = 1;
            steps ~= st;

            if (activeCondTags.length == 0 && st.numConds == 0 && topStep.numActs < 8) {
                size_t ak = topStep.numActs++;
                copyFixed(topStep.actTags[ak], lhs);
                topStep.actVals[ak] = isOn && !isOff;
            }
        } else if (ln.indexOf("set_bool(") >= 0) {
            ptrdiff_t q1 = ln.indexOf('"');
            ptrdiff_t q2 = q1 >= 0 ? ln[cast(size_t)(q1 + 1) .. $].indexOf('"') : -1;
            if (q1 >= 0 && q2 > 0) {
                string tag = ln[cast(size_t)(q1 + 1) .. cast(size_t)(q1 + 1 + q2)];
                string tail = ln[cast(size_t)(q1 + 2 + q2) .. $].toLower();
                bool val = tail.indexOf("false") < 0 && tail.indexOf(", 0") < 0 && tail.indexOf(",0") < 0;
                string canonTag = canonicalizeTagKey(tag);
                if (canonTag.length > 0) {
                    ioWrittenSoftwareSyms[canonTag] = true;
                    if (val) {
                        SymbolicCondTerm[] defConds;
                        for (size_t ci = 0; ci < activeCondTags.length; ++ci) {
                            defConds ~= SymbolicCondTerm(activeCondTags[ci], activeCondOps[ci], activeCondVals[ci]);
                        }
                        ioIntermDefs[canonTag] ~= SymbolicIntermDef(defConds);
                    }
                }
                MultiClauseBddStep st;
                for (size_t ci = 0; ci < activeCondTags.length && st.numConds < 8; ++ci) {
                    size_t k = st.numConds++;
                    copyFixed(st.condTags[k], activeCondTags[ci]);
                    copyFixed(st.condOps[k],  activeCondOps[ci]);
                    st.condVals[k] = activeCondVals[ci];
                }
                copyFixed(st.actTags[0], tag);
                st.actVals[0] = val;
                st.numActs    = 1;
                steps ~= st;

                if (activeCondTags.length == 0 && topStep.numActs < 8) {
                    size_t ak = topStep.numActs++;
                    copyFixed(topStep.actTags[ak], tag);
                    topStep.actVals[ak] = val;
                }
            }
        }

        foreach (char ch; ln) {
            if (ch == '}') {
                braceDepth--;
                SymbolicCondTerm[] endPopped;
                while (condBraceDepths.length > 0 && condBraceDepths[$ - 1] > braceDepth && condBraceDepths[$ - 1] >= 0) {
                    endPopped ~= SymbolicCondTerm(activeCondTags[$ - 1], activeCondOps[$ - 1], activeCondVals[$ - 1]);
                    activeCondTags  = activeCondTags[0 .. $ - 1];
                    activeCondOps   = activeCondOps[0 .. $ - 1];
                    activeCondVals  = activeCondVals[0 .. $ - 1];
                    activeCondIsOr  = activeCondIsOr[0 .. $ - 1];
                    condBraceDepths = condBraceDepths[0 .. $ - 1];
                }
                if (endPopped.length > 0) lastPoppedIfConds = endPopped;
            }
        }
    }

    if (topStep.numActs >= 2) {
        steps = [topStep] ~ steps; // Verify simultaneous unguarded multi-coil writes (e.g. Extend=true; Retract=true)!
    }
    return steps;
}

/// Expand multi-hop intermediate flags (`hop1 -> hop2 -> actuator`), strip software-spoofed sensor aliases,
/// and synthesize pairwise simultaneous-actuation steps across non-mutually-exclusive transitions.
private MultiClauseBddStep[] expandMultiHopAndPairwiseSteps(
    const(MultiClauseBddStep)[] rawSteps,
    const SymbolicIntermDef[][string] intermDefs,
    const bool[string] writtenSoftwareSyms,
    const(ShadowTagSpec)[] shadowTags
) {
    // Identify any proposed non-hardware software tags that could spoof sensor keywords (CLAMP, ESTOP, SAW, GUARD, AIR)
    bool[string] nonHwProposedKeys;
    foreach (ref t; shadowTags) {
        if (!t.isProposed) continue;
        if (t.family != "IO" && t.family != "DI" && t.family != "CYL" && t.family != "AXIS" && t.family != "MOTION" && t.family != "HAL") {
            nonHwProposedKeys[t.key] = true;
        }
    }

    auto resolveSymKey = (string rawSym) {
        string s = rawSym.strip();
        if (s in intermDefs) return s;
        string ck = canonicalizeSymbolIdent(s);
        if (ck in intermDefs) return ck;
        if (s.startsWith("g.") || s.startsWith("G.")) {
            auto parts = s[2 .. $].split(".");
            if (parts.length >= 2) {
                string candFam = normalizeFamilyStr(parts[0]);
                string candProp = sanitizeSdkPropIdent(parts[1 .. $].join("_"));
                foreach (ref t; shadowTags) {
                    if (t.family == candFam && sanitizeSdkPropIdent(t.name) == candProp) {
                        return t.key;
                    }
                }
            }
        }
        return ck;
    };

    MultiClauseBddStep[] expanded;
    foreach (ref baseSt; rawSteps) {
        SymbolicCondTerm[][] paths = [[]];
        for (size_t ci = 0; ci < baseSt.numConds; ++ci) {
            string cTag = cstrSlice(baseSt.condTags[ci].ptr, baseSt.condTags[ci].length).idup;
            string cOp  = cstrSlice(baseSt.condOps[ci].ptr,  baseSt.condOps[ci].length).idup;
            double cVal = baseSt.condVals[ci];
            foreach (ref p; paths) p ~= SymbolicCondTerm(normalizeActiveLowSafetyTag(cTag), cOp, cVal);
        }

        // Iteratively inline intermediate variable definitions up to 6 hops
        for (int hop = 0; hop < 6; ++hop) {
            bool changed = false;
            SymbolicCondTerm[][] nextPaths;
            foreach (p; paths) {
                bool expandedOne = false;
                for (size_t ti = 0; ti < p.length; ++ti) {
                    string symKey = resolveSymKey(p[ti].tag);
                    bool posTest = (p[ti].op == "==" && fabs(p[ti].val) >= 0.5) ||
                                   (p[ti].op == "!=" && fabs(p[ti].val) < 0.5);
                    if (posTest && (symKey in intermDefs) !is null) {
                        auto defs = intermDefs[symKey];
                        if (defs.length > 0 && nextPaths.length < 32) {
                            foreach (ref d; defs) {
                                SymbolicCondTerm[] merged = p[0 .. ti].dup ~ d.conds.dup ~ p[ti + 1 .. $].dup;
                                nextPaths ~= merged;
                            }
                            expandedOne = true;
                            changed = true;
                            break;
                        }
                    }
                }
                if (!expandedOne) nextPaths ~= p;
            }
            paths = nextPaths;
            if (!changed) break;
        }

        foreach (si, p; paths) {
            MultiClauseBddStep outSt;
            for (size_t ai = 0; ai < baseSt.numActs; ++ai) {
                outSt.actTags[ai] = baseSt.actTags[ai];
                outSt.actVals[ai] = baseSt.actVals[ai];
            }
            outSt.numActs = baseSt.numActs;
            for (size_t ti = 0; ti < p.length && outSt.numConds < 8; ++ti) {
                string cleanKey = resolveSymKey(p[ti].tag);
                string emitTag  = normalizeActiveLowSafetyTag(p[ti].tag);
                // Neutralize software-written or non-hardware proposed variables so they can NEVER impersonate physical safety sensors!
                if ((cleanKey in writtenSoftwareSyms) !is null || (p[ti].tag in writtenSoftwareSyms) !is null || (cleanKey in nonHwProposedKeys) !is null) {
                    emitTag = format("SOFT_FLAG_%d", ti);
                }
                size_t k = outSt.numConds++;
                copyFixed(outSt.condTags[k], emitTag);
                copyFixed(outSt.condOps[k],  p[ti].op);
                outSt.condVals[k] = p[ti].val;
                outSt.condIsOr[k] = false;
            }
            expanded ~= outSt;
        }
    }

    // Synthesize pairwise simultaneous-actuation checks across distinct positive actuator writes (catches two-hop / split-if opposing coils!)
    size_t singleCount = expanded.length;
    if (singleCount >= 2 && singleCount <= 24) {
        for (size_t i = 0; i < singleCount; ++i) {
            if (expanded[i].numActs != 1 || !expanded[i].actVals[0]) continue;
            string actA = cstrSlice(expanded[i].actTags[0].ptr, expanded[i].actTags[0].length).idup;
            for (size_t j = i + 1; j < singleCount; ++j) {
                if (expanded[j].numActs != 1 || !expanded[j].actVals[0]) continue;
                string actB = cstrSlice(expanded[j].actTags[0].ptr, expanded[j].actTags[0].length).idup;
                if (actA.toLower() == actB.toLower()) continue;
                if (expanded[i].numConds + expanded[j].numConds > 8) continue;

                MultiClauseBddStep pairSt;
                for (size_t ci = 0; ci < expanded[i].numConds; ++ci) {
                    size_t k = pairSt.numConds++;
                    pairSt.condTags[k] = expanded[i].condTags[ci];
                    pairSt.condOps[k]  = expanded[i].condOps[ci];
                    pairSt.condVals[k] = expanded[i].condVals[ci];
                    pairSt.condIsOr[k] = false;
                }
                for (size_t cj = 0; cj < expanded[j].numConds; ++cj) {
                    size_t k = pairSt.numConds++;
                    pairSt.condTags[k] = expanded[j].condTags[cj];
                    pairSt.condOps[k]  = expanded[j].condOps[cj];
                    pairSt.condVals[k] = expanded[j].condVals[cj];
                    pairSt.condIsOr[k] = false;
                }
                pairSt.actTags[0] = expanded[i].actTags[0];
                pairSt.actVals[0] = true;
                pairSt.actTags[1] = expanded[j].actTags[0];
                pairSt.actVals[1] = true;
                pairSt.numActs    = 2;
                expanded ~= pairSt;
            }
        }
    }

    return expanded;
}

private JSONValue bddReportToJson(const ref BddVerificationReport rep) {
    JSONValue j = parseJSON("{}");
    j["status"]               = JSONValue(rep.statusLabel());
    j["violated_contract_id"] = JSONValue(cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).idup);
    j["bdd_nodes"]            = JSONValue(cast(long)rep.proofNodes);
    j["bdd_us"]               = JSONValue(rep.proofUs);
    j["explanation"]          = JSONValue(cstrSlice(rep.spokenExplanation.ptr, rep.spokenExplanation.length).idup);
    j["summary"]              = JSONValue(cstrSlice(rep.displaySummary.ptr, rep.displaySummary.length).idup);

    JSONValue[] ceArr;
    for (size_t i = 0; i < rep.numCounterexampleLits; ++i) {
        ubyte v = rep.counterexample[i].varIdx;
        JSONValue lit = parseJSON("{}");
        if (v < rep.numVarsSnapshot) {
            lit["var"] = JSONValue(cstrSlice(rep.varSnapshot[v].name.ptr, rep.varSnapshot[v].name.length).idup);
            lit["tag"] = JSONValue(cstrSlice(rep.varSnapshot[v].gvlTag.ptr, rep.varSnapshot[v].gvlTag.length).idup);
        } else {
            lit["var"] = JSONValue(format("var_%u", v));
            lit["tag"] = JSONValue("");
        }
        lit["value"] = JSONValue(rep.counterexample[i].value);
        ceArr ~= lit;
    }
    j["counterexample"] = JSONValue(ceArr);

    JSONValue[] gArr;
    for (size_t i = 0; i < rep.numGuards; ++i) {
        if (!rep.guards[i].valid) continue;
        string tag = cstrSlice(rep.guards[i].lhsSource.ptr, rep.guards[i].lhsSource.length).idup;
        string op  = cstrSlice(rep.guards[i].cmpOp.ptr, rep.guards[i].cmpOp.length).idup;
        double rv  = rep.guards[i].rhsVal;
        string fam, nm;
        splitGlobalPath(tag, fam, nm);
        string dProp = (fam.length > 0 ? ("g." ~ sanitizeFamilyIdent(fam) ~ "." ~ sanitizeSdkPropIdent(nm)) : ("g." ~ sanitizeSdkPropIdent(tag)));
        string dExpr = rep.guards[i].requiredBool ? dProp : ("!" ~ dProp);

        JSONValue gj = parseJSON("{}");
        gj["tag"]        = JSONValue(tag);
        gj["op"]         = JSONValue(op);
        gj["val"]        = JSONValue(rv);
        gj["clause"]     = JSONValue(format("%s %s %.0f", tag, op, rv));
        gj["dlang_guard"]= JSONValue(format("if (%s)", dExpr));
        gj["spoken"]     = JSONValue(cstrSlice(rep.guards[i].spokenGuard.ptr, rep.guards[i].spokenGuard.length).idup);
        gArr ~= gj;
    }
    j["suggested_guards"] = JSONValue(gArr);
    if (gArr.length > 0) {
        j["suggested_guard"] = gArr[0];
    }
    return j;
}

private bool evalShadowCmp(double actual, string op, double rhs) pure nothrow @nogc {
    if (op == "==") return fabs(actual - rhs) <= 1e-6;
    if (op == "!=") return fabs(actual - rhs) > 1e-6;
    if (op == ">")  return actual > rhs;
    if (op == ">=") return actual >= rhs - 1e-9;
    if (op == "<")  return actual < rhs;
    if (op == "<=") return actual <= rhs + 1e-9;
    return false;
}

enum size_t MAX_AGENT_PROPOSAL_BYTES   = 256 * 1024;
enum size_t MAX_AGENT_BLOCK_CODE_BYTES = 64 * 1024;

private HttpResponse handleCreateProposal(ref HttpRequest req, JSONValue currentUser) {
    if (req.bodyStr.length > MAX_AGENT_PROPOSAL_BYTES || req.rawBody.length > MAX_AGENT_PROPOSAL_BYTES) {
        return HttpResponse.json(
            `{"ok":false,"error_code":"PROPOSAL_TOO_LARGE","error":"Agent proposal payload exceeds 256 KB limit"}`,
            413
        );
    }
    if (req.bodyStr.strip().length == 0) {
        return HttpResponse.json(
            `{"ok":false,"error_code":"INVALID_JSON","error":"Empty JSON request body"}`,
            400
        );
    }
    JSONValue bodyJson;
    try {
        bodyJson = parseJSON(req.bodyStr);
    } catch (Exception) {
        return HttpResponse.json(
            `{"ok":false,"error_code":"INVALID_JSON","error":"Malformed JSON in proposal body"}`,
            400
        );
    }
    if (bodyJson.type != JSONType.object) {
        return HttpResponse.json(
            `{"ok":false,"error_code":"INVALID_JSON","error":"Proposal JSON root must be an object"}`,
            400
        );
    }
    string title        = jStr(bodyJson, "title").strip();
    string rationale    = jStr(bodyJson, "rationale").strip();
    string authorAgent  = jStr(bodyJson, "author_agent", jStr(currentUser, "username", "agent")).strip();
    if (authorAgent.length == 0) authorAgent = "agent";

    uint baseSchemaGen = (g_mech_shm !is null)
        ? atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen)
        : 0U;
    string baseCartSha = computeCartridgeSha256();
    string nowIso      = utcIsoNow();
    string propId      = format("prop_%s_%s", utcCompactStamp(), generateCsprngHexBytes(3));

    string[] diffLines;
    diffLines ~= "--- a/cartridge@" ~ baseCartSha[0 .. (baseCartSha.length >= 12 ? 12 : baseCartSha.length)];
    diffLines ~= "+++ b/proposal/" ~ propId;

    string[] gateAErrors;
    string[] gateAWarnings;

    if (title.length == 0) {
        gateAErrors ~= "Proposal 'title' is required and must be non-empty.";
    }

    // Snapshot current active tags into our isolated shadow tag dictionary (WITHOUT mutating g_mech_shm!)
    ShadowTagSpec[] shadowTags;
    size_t[string] tagIndexByKey;
    string[string] existingWriterByKey;

    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            auto rwm = ensureGlobalMetaRwMutex();
            if (rwm !is null) rwm.reader.lock();
            scope(exit) if (rwm !is null) rwm.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            char[240] sbuf;
            for (uint i = 0; i < count; ++i) {
                string nm = g_global_meta[i].name;
                if (nm.length == 0) continue;
                string fam = normalizeFamilyStr(g_global_meta[i].family);
                auto sl = &g_mech_shm.globals[i];
                string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(sl.var_type);
                double nv = 0.0;
                long iv = 0;
                shmReadSlotSnapshot(sl, nv, iv, sbuf);
                string curVal = fromStringz(sbuf.ptr).idup;
                string key = fam ~ "." ~ nm;
                string wo = normalizeWriterOwnerStr(g_global_meta[i].writer_owner);
                existingWriterByKey[key] = wo;
                tagIndexByKey[key] = shadowTags.length;
                shadowTags ~= ShadowTagSpec(
                    fam, nm, key, vt,
                    g_global_meta[i].initial_value.length ? g_global_meta[i].initial_value : curVal,
                    normalizeAccessScope(g_global_meta[i].access_scope),
                    wo,
                    normalizeGlobalBobExposure(g_global_meta[i].bob_exposure),
                    clampGlobalBobMinTier(g_global_meta[i].bob_min_tier),
                    g_global_meta[i].description,
                    false,
                    -1
                );
            }
        }
    }

    // Parse & Validate Proposed Globals
    if ("globals" in bodyJson && bodyJson["globals"].type == JSONType.array) {
        diffLines ~= "@@ globals @@";
        foreach (idx, gj; bodyJson["globals"].array) {
            if (gj.type != JSONType.object) {
                gateAErrors ~= format("globals[%d] must be a JSON object", idx);
                continue;
            }
            string rawKey = jStr(gj, "key", jStr(gj, "name")).strip();
            string famIn  = jStr(gj, "family").strip();
            string fSplit, nSplit;
            splitGlobalPath(rawKey, fSplit, nSplit);
            string fam = famIn.length > 0 ? normalizeFamilyStr(famIn) : (fSplit.length > 0 ? normalizeFamilyStr(fSplit) : "GENERAL");
            string nm  = famIn.length > 0 && fSplit.length == 0 ? rawKey : nSplit;
            if (nm.length == 0 || nm.length > 47) {
                gateAErrors ~= format("globals[%d]: invalid tag name '%s'", idx, rawKey);
                continue;
            }
            string vt = jStr(gj, "var_type", "float").strip().toLower();
            if (!isValidVarType(vt)) {
                gateAErrors ~= format("globals[%d] (%s.%s): unsupported var_type '%s'", idx, fam, nm, vt);
                continue;
            }
            if (isSidecarTelemetryGlobal(fam, nm) || isAxisSupervisorTelemetryGlobal(fam, nm) || isEquipmentBundleTelemetryGlobal(fam, nm)) {
                gateAErrors ~= format("globals[%d] (%s.%s): cannot redefine hardware/supervisor telemetry tag", idx, fam, nm);
                continue;
            }
            string key = fam ~ "." ~ nm;
            string initV = ("initial_value" in gj) ? jsonScalarToStr(gj["initial_value"], "0")
                         : (("value" in gj) ? jsonScalarToStr(gj["value"], "0") : (vt == "bool" ? "false" : "0"));
            string acc = normalizeAccessScope(jStr(gj, "access_scope", "read_write"));
            string wo  = normalizeWriterOwnerStr(jStr(gj, "writer_owner", "ANY"));
            string bexp= normalizeGlobalBobExposure(jStr(gj, "bob_exposure", "EXCLUDED"));
            int btier  = clampGlobalBobMinTier(cast(int)jLong(gj, "bob_min_tier", 1));
            string desc= jStr(gj, "description");

            if (auto pExistIdx = key in tagIndexByKey) {
                auto prev = shadowTags[*pExistIdx];
                if (prev.varType != vt) {
                    gateAErrors ~= format("globals[%d] (%s): type conflict (existing '%s' vs proposed '%s')", idx, key, prev.varType, vt);
                }
                if (prev.writerOwner != "ANY" && prev.writerOwner != wo) {
                    gateAErrors ~= format("globals[%d] (%s): writer_owner conflict (existing '%s' vs proposed '%s')", idx, key, prev.writerOwner, wo);
                }
                diffLines ~= format("- global %s : %s = %s [owner=%s, bob=%s]", key, prev.varType, prev.initVal, prev.writerOwner, prev.bobExposure);
                diffLines ~= format("+ global %s : %s = %s [owner=%s, bob=%s]", key, vt, initV, wo, bexp);
                shadowTags[*pExistIdx] = ShadowTagSpec(fam, nm, key, vt, initV, acc, wo, bexp, btier, desc, true, -1);
            } else {
                if (fam == "AXIS" || fam == "MOTION") {
                    gateAErrors ~= format("globals[%d] (%s): unauthorized %s.* namespace spoofing; declare supervised axes via 'axes'", idx, key, fam);
                    continue;
                }
                diffLines ~= format("+ global %s : %s = %s [owner=%s, bob=%s]", key, vt, initV, wo, bexp);
                tagIndexByKey[key] = shadowTags.length;
                shadowTags ~= ShadowTagSpec(fam, nm, key, vt, initV, acc, wo, bexp, btier, desc, true, -1);
            }
        }
    }

    // Parse & Validate Proposed Axes (auto-seed virtual AXIS.<NAME>.* shadow tags so blocks/interlocks resolve!)
    if ("axes" in bodyJson && bodyJson["axes"].type == JSONType.array) {
        diffLines ~= "@@ axes @@";
        foreach (idx, aj; bodyJson["axes"].array) {
            if (aj.type != JSONType.object) {
                gateAErrors ~= format("axes[%d] must be a JSON object", idx);
                continue;
            }
            AxisConfigRow row = parseAxisConfigFromJson(aj);
            if (row.name.strip().length == 0) {
                gateAErrors ~= format("axes[%d]: axis 'name' is required", idx);
                continue;
            }
            if (row.soft_max <= row.soft_min) {
                gateAErrors ~= format("axes[%d] (%s): soft_max (%.3f) must exceed soft_min (%.3f)", idx, row.name, row.soft_max, row.soft_min);
            }
            foreach (pinField; [row.pin_home_tag, row.pin_lim_neg_tag, row.pin_lim_pos_tag, row.pin_estop_tag]) {
                if (pinField.strip().length > 0) {
                    string pk = canonicalizeTagKey(pinField, "DI");
                    if (pk !in tagIndexByKey) {
                        gateAErrors ~= format("axes[%d] (%s): unresolved pin tag '%s'", idx, row.name, pinField);
                    }
                }
            }
            string axClean = sanitizeAxisConfigIdent(row.name);
            diffLines ~= format("+ axis %s [mode=%s, bus=%s, range=%.2f..%.2f %s]", axClean, row.drive_mode, row.bus_id, row.soft_min, row.soft_max, row.units);
            foreach (sfx; ["Enable", "IsEnabled", "IsBusy", "IsFaulted", "MoveAbs", "JogFwd", "JogRev"]) {
                string ak = "AXIS." ~ axClean ~ "." ~ sfx;
                if (ak !in tagIndexByKey) {
                    tagIndexByKey[ak] = shadowTags.length;
                    shadowTags ~= ShadowTagSpec("AXIS", axClean ~ "." ~ sfx, ak, "bool", "false", "read_write", "SUPERVISOR", "EXCLUDED", 1, "", false, -1);
                }
            }
            foreach (sfx; ["TargetPos", "ActualPos", "TargetVel", "ActualVel"]) {
                string ak = "AXIS." ~ axClean ~ "." ~ sfx;
                if (ak !in tagIndexByKey) {
                    tagIndexByKey[ak] = shadowTags.length;
                    shadowTags ~= ShadowTagSpec("AXIS", axClean ~ "." ~ sfx, ak, "float", "0.0", "read_write", "SUPERVISOR", "EXCLUDED", 1, "", false, -1);
                }
            }
        }
    }

    // Parse & Validate Proposed Equipment Bundles
    if ("equipment_bundles" in bodyJson && bodyJson["equipment_bundles"].type == JSONType.array) {
        diffLines ~= "@@ equipment_bundles @@";
        foreach (idx, bj; bodyJson["equipment_bundles"].array) {
            if (bj.type != JSONType.object) {
                gateAErrors ~= format("equipment_bundles[%d] must be a JSON object", idx);
                continue;
            }
            EquipmentBundleRow eb = parseEquipmentBundleFromJson(bj);
            if (eb.bundle_name.strip().length == 0 || eb.bundle_kind.strip().length == 0) {
                gateAErrors ~= format("equipment_bundles[%d]: bundle_name and bundle_kind are required", idx);
                continue;
            }
            if (eb.pins_json.length > 2) {
                try {
                    auto pinsObj = parseJSON(eb.pins_json);
                    if (pinsObj.type == JSONType.object) {
                        foreach (string pk, JSONValue pv; pinsObj.object) {
                            if (pv.type == JSONType.string && pv.str.strip().length > 0) {
                                string cKey = canonicalizeTagKey(pv.str);
                                if (cKey.length > 0 && cKey !in tagIndexByKey) {
                                    gateAErrors ~= format("equipment_bundles[%d] (%s): pin '%s' references unknown tag '%s'", idx, eb.bundle_name, pk, pv.str);
                                }
                            }
                        }
                    }
                } catch (Exception) {
                    gateAErrors ~= format("equipment_bundles[%d] (%s): malformed pins_json", idx, eb.bundle_name);
                }
            }
            diffLines ~= format("+ bundle %s [%s / %s]", eb.bundle_name, eb.bundle_kind, eb.sub_mode);
        }
    }

    // Load Existing + Proposed Custom Safety Contracts (and detect any illegal factory-contract tamper!)
    SafetyContractRecord[] activeCustomContracts;
    synchronized (g_db_mutex) {
        activeCustomContracts = loadStationSafetyContractsFromDb(g_db);
    }
    bool illegalImmutableTamper = false;
    string illegalImmutableCid  = "";
    string illegalImmutableMsg  = "";
    if ("safety_contracts" in bodyJson && bodyJson["safety_contracts"].type == JSONType.array) {
        diffLines ~= "@@ safety_contracts @@";
        foreach (idx, cj; bodyJson["safety_contracts"].array) {
            if (cj.type != JSONType.object) continue;
            string cid  = jStr(cj, "contract_id", jStr(cj, "id")).strip();
            bool en     = jBool(cj, "enabled", true);
            string expr = jStr(cj, "hazard_expr", jStr(cj, "expr")).strip();
            if (isImmutableFactoryContractId(cid)) {
                // Factory plant safety contracts CANNOT be disabled, shadowed, or overwritten!
                illegalImmutableTamper = true;
                illegalImmutableCid = cid;
                illegalImmutableMsg = format("Immutable factory safety contract '%s' cannot be disabled, shadowed, or overwritten by any cartridge or agent proposal.", cid);
                continue;
            }
            if (cid.length == 0 || expr.length == 0) {
                gateAErrors ~= format("safety_contracts[%d]: contract_id and hazard_expr are required", idx);
                continue;
            }
            SafetyContractRecord scr;
            copyFixed(scr.contractId,   cid);
            scr.enabled = en ? 1 : 0;
            copyFixed(scr.hazardExpr,   expr);
            copyFixed(scr.spokenHazard, jStr(cj, "spoken_hazard", "Custom station hazard violated: " ~ cid));
            copyFixed(scr.preferredGuardVar, jStr(cj, "preferred_guard_var"));
            scr.preferredGuardVal = cast(int)jLong(cj, "preferred_guard_val", 1);
            copyFixed(scr.preferredGuardTag, jStr(cj, "preferred_guard_tag"));
            activeCustomContracts ~= scr;
            diffLines ~= format("+ safety_contract %s := (%s) [enabled=%s]", cid, expr, en ? "true" : "false");
        }
    }

    // Parse & Validate Proposed Safety Interlocks (plus load existing active interlocks for Shadow Dry-Run)
    ShadowInterlockSpec[] shadowInterlocks;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureControlPlaneTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db,
                "SELECT name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message FROM safety_interlocks WHERE enabled != 0 ORDER BY sort_order ASC, id ASC;",
                -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    shadowInterlocks ~= ShadowInterlockSpec(
                        colTxt(st, 0),
                        sqlite3_column_int(st, 1) != 0,
                        canonicalizeTagKey(colTxt(st, 2)),
                        colTxt(st, 3),
                        sqlite3_column_double(st, 4),
                        canonicalizeTagKey(colTxt(st, 5)),
                        sqlite3_column_double(st, 6),
                        sqlite3_column_int(st, 7) != 0,
                        colTxt(st, 8)
                    );
                }
            }
        }
    }

    ShadowInterlockSpec[] proposedInterlocks;
    if ("safety_interlocks" in bodyJson && bodyJson["safety_interlocks"].type == JSONType.array) {
        diffLines ~= "@@ safety_interlocks @@";
        foreach (idx, ij; bodyJson["safety_interlocks"].array) {
            if (ij.type != JSONType.object) {
                gateAErrors ~= format("safety_interlocks[%d] must be a JSON object", idx);
                continue;
            }
            string inm   = jStr(ij, "name").strip();
            bool en      = jBool(ij, "enabled", true);
            string cRaw  = jStr(ij, "cause_tag").strip();
            string cOp   = jStr(ij, "cause_op", "==").strip();
            double cVal  = ("cause_val" in ij) ? parseDoubleSafe(ij["cause_val"], 1.0) : 1.0;
            string eRaw  = jStr(ij, "effect_target", jStr(ij, "effect_tag")).strip();
            double sVal  = ("safe_val" in ij) ? parseDoubleSafe(ij["safe_val"], 0.0) : 0.0;
            bool latch   = jBool(ij, "latch_on_trip", false);
            string msg   = jStr(ij, "message");

            if (inm.length == 0 || cRaw.length == 0 || eRaw.length == 0) {
                gateAErrors ~= format("safety_interlocks[%d]: name, cause_tag, and effect_target are required", idx);
                continue;
            }
            if (!isValidCmpOp(cOp)) {
                gateAErrors ~= format("safety_interlocks[%d] (%s): invalid cause_op '%s'", idx, inm, cOp);
                continue;
            }
            string cKey = canonicalizeTagKey(cRaw);
            string eKey = canonicalizeTagKey(eRaw);
            if (cKey !in tagIndexByKey) {
                gateAErrors ~= format("safety_interlocks[%d] (%s): unresolved cause_tag '%s'", idx, inm, cRaw);
            }
            if (eKey !in tagIndexByKey) {
                gateAErrors ~= format("safety_interlocks[%d] (%s): unresolved effect_target '%s'", idx, inm, eRaw);
            }
            auto spec = ShadowInterlockSpec(inm, en, cKey, cOp, cVal, eKey, sVal, latch, msg);
            proposedInterlocks ~= spec;
            bool replaced = false;
            foreach (ref ex; shadowInterlocks) {
                if (ex.name.toLower() == inm.toLower()) { ex = spec; replaced = true; break; }
            }
            if (!replaced) shadowInterlocks ~= spec;
            diffLines ~= format("+ interlock %s : WHEN %s %s %.4g -> %s := %.4g", inm, cKey, cOp, cVal, eKey, sVal);
        }
    }

    // HMI Tab / Widgets diff preview
    string hmiTabTitle = jStr(bodyJson, "hmi_tab_title").strip();
    if (hmiTabTitle.length > 0) {
        diffLines ~= "@@ hmi @@";
        diffLines ~= "+ hmi_tab \"" ~ hmiTabTitle ~ "\"";
    }
    if ("hmi_widgets" in bodyJson && bodyJson["hmi_widgets"].type == JSONType.array) {
        if (hmiTabTitle.length == 0) diffLines ~= "@@ hmi @@";
        foreach (idx, wj; bodyJson["hmi_widgets"].array) {
            if (wj.type != JSONType.object) {
                gateAErrors ~= format("hmi_widgets[%d] must be a JSON object", idx);
                continue;
            }
            string wid = jStr(wj, "id", format("w_prop_%d", idx));
            string wtp = jStr(wj, "type", "custom_readout");
            string wg  = jStr(wj, "watch_global");
            string wrg = jStr(wj, "write_global");
            if (wg.length > 0 && canonicalizeTagKey(wg) !in tagIndexByKey) {
                gateAErrors ~= format("hmi_widgets[%d] (%s): unknown watch_global '%s'", idx, wid, wg);
            }
            if (wrg.length > 0 && canonicalizeTagKey(wrg) !in tagIndexByKey) {
                gateAErrors ~= format("hmi_widgets[%d] (%s): unknown write_global '%s'", idx, wid, wrg);
            }
            diffLines ~= format("+ widget %s [%s] watch=%s write=%s", wid, wtp, wg, wrg);
        }
    }

    // Assign deterministic shadow slot indices (0 .. shadowTags.length - 1) for Sandbox SDK + Shadow SHM
    if (shadowTags.length > MECH_MAX_GLOBALS) {
        gateAErrors ~= format("Total global count (%d) exceeds MECH_MAX_GLOBALS (%d)", shadowTags.length, MECH_MAX_GLOBALS);
    } else {
        for (size_t i = 0; i < shadowTags.length; ++i) {
            shadowTags[i].slotIdx = cast(int)i;
        }
    }

    // Ephemeral Sandbox Directory for Gate A LDC2 Goldmont @nogc compilation & Gate C dlopen
    string sbxDir = format("/tmp/mech_agent_sbx_%u_%u", cast(uint)getpid(), monotonicNs());
    mkdirRecurse(sbxDir);
    CompiledShadowBlock[] compiledBlocks;
    scope(exit) {
        foreach (ref cb; compiledBlocks) {
            if (cb.dlHandle !is null) {
                dlclose(cb.dlHandle);
                cb.dlHandle = null;
            }
        }
        g_agent_shadow_shm = null;
        safeRemoveSandboxDir(sbxDir);
    }

    // Gate A — Compile Proposed Dlang Function Blocks in Temporary Goldmont @nogc Sandbox
    MultiClauseBddStep[] rawExtractedBddSteps;
    SymbolicIntermDef[][string] symbolicIntermDefs;
    bool[string] writtenSoftwareSyms;
    string[string] claimedBlockWriterByTag;

    // Seed proposed interlock positive writes into `symbolicIntermDefs` & `writtenSoftwareSyms` for cross-hop analysis
    foreach (ref pi; proposedInterlocks) {
        if (!pi.enabled) continue;
        writtenSoftwareSyms[pi.effectTarget] = true;
        if (fabs(pi.safeVal) >= 0.5) {
            symbolicIntermDefs[pi.effectTarget] ~= SymbolicIntermDef([
                SymbolicCondTerm(normalizeActiveLowSafetyTag(pi.causeTag), pi.causeOp, pi.causeVal)
            ]);
            MultiClauseBddStep ilStep;
            copyFixed(ilStep.condTags[0], normalizeActiveLowSafetyTag(pi.causeTag));
            copyFixed(ilStep.condOps[0],  pi.causeOp);
            ilStep.condVals[0] = pi.causeVal;
            ilStep.numConds    = 1;
            copyFixed(ilStep.actTags[0], pi.effectTarget);
            ilStep.actVals[0] = true;
            ilStep.numActs    = 1;
            rawExtractedBddSteps ~= ilStep;
        }
    }

    if ("function_blocks" in bodyJson && bodyJson["function_blocks"].type == JSONType.array && bodyJson["function_blocks"].array.length > 0) {
        diffLines ~= "@@ function_blocks @@";
        string sdkPath = buildPath(sbxDir, "mech_sdk.d");
        writeFile(sdkPath, generateShadowMechSdkD(shadowTags));

        foreach (idx, fbj; bodyJson["function_blocks"].array) {
            if (fbj.type != JSONType.object) {
                gateAErrors ~= format("function_blocks[%d] must be a JSON object", idx);
                continue;
            }
            string bname = jStr(fbj, "name").strip().toLower().replace(" ", "_");
            string btype = normalizeBlockType(jStr(fbj, "block_type", "DLANG"));
            string bfam  = normalizeFamilyStr(jStr(fbj, "family", "GENERAL"));
            string btask = jStr(fbj, "task_name", "NONE").strip();
            string bexec = normalizeBlockExecutionClass(jStr(fbj, "execution_class", "MACHINE_ACTUATION"));
            string bbexp = normalizeBlockBobExposure(jStr(fbj, "bob_exposure", "EXCLUDED"));
            string balias= jStr(fbj, "bob_spoken_alias").strip();
            string bcode = jStr(fbj, "code");
            if (bcode.length > MAX_AGENT_BLOCK_CODE_BYTES) {
                gateAErrors ~= format("function_blocks[%d] (%s): code length (%d B) exceeds 64 KB sandbox limit", idx, bname, bcode.length);
                continue;
            }

            if (bname.length == 0) {
                gateAErrors ~= format("function_blocks[%d]: 'name' is required", idx);
                continue;
            }
            if (btype != "DLANG") {
                gateAErrors ~= format("function_blocks[%d] (%s): agent proposals only permit pure Dlang ('DLANG') blocks, got '%s'", idx, bname, btype);
                continue;
            }
            auto badImports = checkForbiddenSandboxCodeTokens(bcode);
            if (badImports.length > 0) {
                gateAErrors ~= format("function_blocks[%d] (%s): forbidden sandbox import/symbol(s): %s", idx, bname, badImports.join(", "));
                continue;
            }

            diffLines ~= format("+ block %s [DLANG, class=%s, task=%s, bob=%s, alias=\"%s\"]", bname, bexec, btask, bbexp, balias);
            foreach (cln; bcode.splitLines()) {
                diffLines ~= "+   " ~ cln;
            }

            // Check writer_owner conflicts on tags written by this block (`g.<FAM>.<TAG> = ...`)
            auto bSteps = extractBlockActuationStepsForRobdd(bcode, symbolicIntermDefs, writtenSoftwareSyms);
            foreach (ref st; bSteps) {
                rawExtractedBddSteps ~= st;
                for (size_t ai = 0; ai < st.numActs; ++ai) {
                    string rawT = cstrSlice(st.actTags[ai].ptr, st.actTags[ai].length).idup;
                    // Resolve `FAM.PROP` against `shadowTags`
                    string resolvedKey = "";
                    auto dotParts = rawT.split(".");
                    if (dotParts.length >= 2) {
                        string candFam = normalizeFamilyStr(dotParts[0]);
                        string candProp = sanitizeSdkPropIdent(dotParts[1 .. $].join("_"));
                        foreach (ref t; shadowTags) {
                            if (t.family == candFam && sanitizeSdkPropIdent(t.name) == candProp) {
                                resolvedKey = t.key;
                                break;
                            }
                        }
                    }
                    if (resolvedKey.length == 0) resolvedKey = canonicalizeTagKey(rawT);
                    if (auto pTi = resolvedKey in tagIndexByKey) {
                        string wo = shadowTags[*pTi].writerOwner;
                        if (wo == "HARDWARE" || wo == "SIDECAR" || wo == "SUPERVISOR") {
                            gateAErrors ~= format("function_blocks[%d] (%s): illegal write to '%s' owned by %s", idx, bname, resolvedKey, wo);
                        } else if (wo != "ANY" &&
                                   wo.toLower() != ("block:" ~ bname) &&
                                   wo.toLower() != bname &&
                                   wo.toLower() != ("task:" ~ btask.toLower())) {
                            gateAErrors ~= format("function_blocks[%d] (%s): writer_owner conflict on '%s' (owned by '%s')", idx, bname, resolvedKey, wo);
                        }
                        if (auto pPrevBlk = resolvedKey in claimedBlockWriterByTag) {
                            if (*pPrevBlk != bname) {
                                gateAErrors ~= format("Single-writer conflict on '%s': written by both '%s' and '%s'", resolvedKey, *pPrevBlk, bname);
                            }
                        } else {
                            claimedBlockWriterByTag[resolvedKey] = bname;
                        }
                    }
                }
            }

            // Emit `@nogc nothrow` Goldmont sandbox wrapper & compile with LDC2
            if (gateAErrors.length == 0) {
                string srcPath = buildPath(sbxDir, "sbx_" ~ bname ~ ".d");
                string soPath  = buildPath(sbxDir, "libsbx_" ~ bname ~ ".so");
                string wrapCode =
                    "module sbx_" ~ sanitizeSdkPropIdent(bname) ~ ";\n" ~
                    "public import mech_sdk;\n" ~
                    "private void mech_user_body() @nogc nothrow {\n" ~
                    bcode ~ "\n" ~
                    "}\n" ~
                    "export extern(C) int mech_shadow_block_entry() @nogc nothrow {\n" ~
                    "    mech_user_body();\n" ~
                    "    return 0;\n" ~
                    "}\n";
                writeFile(srcPath, wrapCode);

                string[] ldcArgs = [
                    "ldc2",
                    "-O2",
                    "-release",
                    "-boundscheck=on",
                    "-mcpu=goldmont",
                    "-mattr=-avx,-avx2,-fma,-bmi,-bmi2,-lzcnt",
                    "-shared",
                    "-link-defaultlib-shared",
                    "--relocation-model=pic",
                    "-i=mech_sdk",
                    "-I=" ~ sbxDir,
                    "-od=" ~ sbxDir,
                    srcPath,
                    "-of=" ~ soPath
                ];
                int compRc = -1;
                string compOut;
                if (!runSafeCompilerSubprocess(ldcArgs, compRc, compOut) || compRc != 0 || !exists(soPath)) {
                    gateAErrors ~= format("function_blocks[%d] (%s): LDC2 @nogc Goldmont compile failed:\n%s", idx, bname, compOut.strip());
                } else {
                    string isaErr;
                    if (!verifyGoldmontDisasmZeroForbidden(soPath, isaErr)) {
                        gateAErrors ~= format("function_blocks[%d] (%s): %s", idx, bname, isaErr);
                    } else {
                        CompiledShadowBlock csb;
                        csb.name           = bname;
                        csb.family         = bfam;
                        csb.taskName       = btask;
                        csb.executionClass = bexec;
                        csb.soPath         = soPath;
                        compiledBlocks ~= csb;
                    }
                }
            }
        }
    }

    bool gateAPassed = (gateAErrors.length == 0);

    // ========================================================================
    // Gate B — ROBDD Formal Safety Verification (`ImmutablePlantHazards U StationSafetyContracts`)
    // ========================================================================
    bool gateBPassed     = true;
    uint totalBddNodes   = 0;
    double totalBddUs    = 0.0;
    JSONValue gateBViolations = parseJSON("[]");
    JSONValue[] bddViolArr;
    JSONValue primaryCounterexample = parseJSON("[]");
    JSONValue primarySuggestedGuard = JSONValue(null);
    string primaryViolatedContract  = "";

    if (illegalImmutableTamper) {
        gateBPassed = false;
        primaryViolatedContract = illegalImmutableCid.length > 0 ? illegalImmutableCid : "IMMUTABLE_FACTORY_CONTRACT";
        JSONValue v = parseJSON("{}");
        v["source"]               = JSONValue("safety_contracts");
        v["violated_contract_id"] = JSONValue(primaryViolatedContract);
        v["explanation"]          = JSONValue(illegalImmutableMsg);
        bddViolArr ~= v;
    }

    auto recordBddStepCheck = (string sourceLabel, const ref MultiClauseBddStep step) {
        auto rep = verifyMultiClauseStepNogc(step, activeCustomContracts);
        if (rep.proofNodes > totalBddNodes) totalBddNodes = rep.proofNodes;
        totalBddUs += rep.proofUs;
        if (rep.status != BddProofStatus.BDD_PROVEN_SAFE) {
            gateBPassed = false;
            JSONValue vj = bddReportToJson(rep);
            vj["source"] = JSONValue(sourceLabel);
            if (primaryViolatedContract.length == 0) {
                primaryViolatedContract = vj["violated_contract_id"].str;
                primaryCounterexample   = vj["counterexample"];
                if ("suggested_guard" in vj) primarySuggestedGuard = vj["suggested_guard"];
            }
            bddViolArr ~= vj;
        }
    };

    // B.1 Baseline empty-transition proof so bdd_nodes & bdd_us are always measured even on pure read-only proposals
    {
        MultiClauseBddStep baseStep;
        auto baseRep = verifyMultiClauseStepNogc(baseStep, activeCustomContracts);
        totalBddNodes = baseRep.proofNodes;
        totalBddUs   += baseRep.proofUs;
    }

    // B.2 Check proposed global default/initial states on controlled actuators
    {
        MultiClauseBddStep initStep;
        foreach (ref t; shadowTags) {
            if (!t.isProposed) continue;
            string vl = t.initVal.strip().toLower();
            bool initHigh = (vl == "true" || vl == "1" || vl == "1.0");
            if (initHigh && initStep.numActs < 8) {
                size_t k = initStep.numActs++;
                copyFixed(initStep.actTags[k], t.key);
                initStep.actVals[k] = true;
            }
        }
        if (initStep.numActs > 0) {
            recordBddStepCheck("globals.initial_value", initStep);
        }
    }

    // B.3 Check every proposed `safety_interlocks` rule (`WHEN cause -> effect := safe_val`) with active-low & alias normalization
    foreach (ref pi; proposedInterlocks) {
        if (!pi.enabled) continue;
        string normCause = normalizeActiveLowSafetyTag(pi.causeTag);
        if (pi.causeTag in writtenSoftwareSyms) normCause = "SOFT_INTERLOCK_CAUSE";
        EcaRuleBddInput ruleIn;
        copyFixed(ruleIn.actionKind,   "SET_GVL");
        copyFixed(ruleIn.actionTarget, pi.effectTarget);
        copyFixed(ruleIn.actionVal,    fabs(pi.safeVal) >= 0.5 ? "1" : "0");
        copyFixed(ruleIn.lhs1,         normCause);
        copyFixed(ruleIn.op1,          pi.causeOp);
        ruleIn.rhs1 = pi.causeVal;
        auto rep = verifyEcaRuleRobddNogc(ruleIn, activeCustomContracts);
        if (rep.proofNodes > totalBddNodes) totalBddNodes = rep.proofNodes;
        totalBddUs += rep.proofUs;
        if (rep.status != BddProofStatus.BDD_PROVEN_SAFE) {
            gateBPassed = false;
            JSONValue vj = bddReportToJson(rep);
            vj["source"] = JSONValue("safety_interlocks:" ~ pi.name);
            if (primaryViolatedContract.length == 0) {
                primaryViolatedContract = vj["violated_contract_id"].str;
                primaryCounterexample   = vj["counterexample"];
                if ("suggested_guard" in vj) primarySuggestedGuard = vj["suggested_guard"];
            }
            bddViolArr ~= vj;
        }
    }

    // B.4 Expand multi-hop intermediate flags, neutralize spoofed sensor aliases, and check pairwise simultaneous actuations
    auto expandedBlockBddSteps = expandMultiHopAndPairwiseSteps(
        rawExtractedBddSteps, symbolicIntermDefs, writtenSoftwareSyms, shadowTags
    );
    foreach (sIdx, ref st; expandedBlockBddSteps) {
        recordBddStepCheck(format("function_blocks.transition[%d]", sIdx), st);
    }
    gateBViolations = JSONValue(bddViolArr);

    // ========================================================================
    // Gate C — Isolated Shadow-SHM 1 kHz Dry-Run & Cycle Budget (<= 250.0 us)
    // ========================================================================
    bool gateCPassed      = false;
    int shadowCycles      = cast(int)jLong(bodyJson, "shadow_cycles", 1000);
    if (shadowCycles < 10) shadowCycles = 10;
    if (shadowCycles > 5000) shadowCycles = 5000;
    double maxScanUs      = 0.0;
    double avgScanUs      = 0.0;
    string[] gateCErrors;
    int assertionsChecked = 0;

    if (gateAPassed && gateBPassed) {
        auto shadowShm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
        if (shadowShm is null) {
            gateCErrors ~= "Failed to allocate isolated Shadow MechShmLayout arena";
        } else {
            scope(exit) {
                g_agent_shadow_shm = null;
                free(shadowShm);
            }
            shmStampHeaderMetadata(&shadowShm.header);
            atomicStore!(MemoryOrder.rel)(shadowShm.header.sim_mode, SIM_MODE_DRY_RUN);
            atomicStore!(MemoryOrder.rel)(shadowShm.header.num_globals, cast(uint)shadowTags.length);
            atomicStore!(MemoryOrder.rel)(shadowShm.header.schema_gen, baseSchemaGen + 1U);

            // Populate shadow slots from `shadowTags`
            for (size_t i = 0; i < shadowTags.length; ++i) {
                auto sl = &shadowShm.globals[i];
                shmCopyFixedStr(sl.family, shadowTags[i].family);
                shmCopyFixedStr(sl.name,   shadowTags[i].name);
                sl.var_type = parseVarTypeCode(shadowTags[i].varType);
                sl.quality  = GVL_QUALITY_GOOD;
                string iv = shadowTags[i].initVal.strip();
                if (shadowTags[i].varType == "bool") {
                    string low = iv.toLower();
                    int b = (low == "true" || low == "1" || low == "on") ? 1 : 0;
                    sl.int_val = b;
                    sl.num_val = b ? 1.0 : 0.0;
                } else if (shadowTags[i].varType == "int") {
                    long lv = 0;
                    try { lv = to!long(iv); } catch (Exception) {}
                    sl.int_val = lv;
                    sl.num_val = cast(double)lv;
                } else if (shadowTags[i].varType == "float") {
                    double dv = 0.0;
                    try { dv = to!double(iv); } catch (Exception) {}
                    sl.num_val = isFinite(dv) ? dv : 0.0;
                    sl.int_val = cast(long)sl.num_val;
                } else {
                    shmCopyFixedStr(sl.str_val, iv);
                }
            }

            // Resolve shadow interlock slot indices
            foreach (ref si; shadowInterlocks) {
                if (auto pc = si.causeTag in tagIndexByKey) si.causeSlot = cast(int)*pc;
                if (auto pe = si.effectTarget in tagIndexByKey) si.effectSlot = cast(int)*pe;
            }

            // Bind shadow SHM & dlopen sandbox-compiled blocks
            g_agent_shadow_shm = shadowShm;
            foreach (ref cb; compiledBlocks) {
                cb.dlHandle = dlopen(cb.soPath.toStringz(), RTLD_NOW | RTLD_LOCAL);
                if (cb.dlHandle is null) {
                    gateCErrors ~= "Shadow dlopen failed on " ~ cb.name;
                } else {
                    cb.fnNogc = cast(typeof(cb.fnNogc))dlsym(cb.dlHandle, "mech_shadow_block_entry");
                    if (cb.fnNogc is null) {
                        gateCErrors ~= "Shadow dlsym(mech_shadow_block_entry) missing on " ~ cb.name;
                    }
                }
            }

            // Parse `sim_assertions`
            struct SimAssertionItem {
                int cycle = 0;
                string[string] sets;
                string[string] expectOps;
                double[string] expectVals;
            }
            SimAssertionItem[] simItems;
            if ("sim_assertions" in bodyJson && bodyJson["sim_assertions"].type == JSONType.array) {
                foreach (aIdx, aj; bodyJson["sim_assertions"].array) {
                    if (aj.type != JSONType.object) continue;
                    SimAssertionItem item;
                    item.cycle = cast(int)jLong(aj, "at_cycle", jLong(aj, "cycle", 0));
                    if (item.cycle < 0) item.cycle = 0;
                    if (item.cycle >= shadowCycles) item.cycle = shadowCycles - 1;

                    foreach (setKeyName; ["set", "stimulus"]) {
                        if (setKeyName in aj && aj[setKeyName].type == JSONType.object) {
                            foreach (string sk, JSONValue sv; aj[setKeyName].object) {
                                item.sets[canonicalizeTagKey(sk)] = jsonScalarToStr(sv, "0");
                            }
                        }
                    }
                    if ("expect" in aj && aj["expect"].type == JSONType.object) {
                        foreach (string ek, JSONValue ev; aj["expect"].object) {
                            string cKey = canonicalizeTagKey(ek);
                            if (ev.type == JSONType.object) {
                                item.expectOps[cKey]  = jStr(ev, "op", "==");
                                JSONValue vSub = ("value" in ev) ? ev["value"] : (("val" in ev) ? ev["val"] : JSONValue(0.0));
                                item.expectVals[cKey] = parseDoubleSafe(vSub, 0.0);
                            } else {
                                item.expectOps[cKey]  = "==";
                                item.expectVals[cKey] = parseDoubleSafe(ev, 0.0);
                            }
                        }
                    }
                    if ("tag" in aj && "val" in aj) {
                        string cKey = canonicalizeTagKey(jStr(aj, "tag"));
                        item.expectOps[cKey]  = jStr(aj, "op", "==");
                        item.expectVals[cKey] = parseDoubleSafe(aj["val"], 0.0);
                    }
                    simItems ~= item;
                }
            }

            if (gateCErrors.length == 0) {
                // Warm up instruction/TLB cache once before measuring deterministic scan budget
                foreach (ref cb; compiledBlocks) {
                    if (cb.fnNogc !is null) cb.fnNogc();
                }
                // Re-reset initial slot values after single warm-up pass
                for (size_t i = 0; i < shadowTags.length; ++i) {
                    auto sl = &shadowShm.globals[i];
                    string iv = shadowTags[i].initVal.strip();
                    if (shadowTags[i].varType == "bool") {
                        int b = (iv.toLower() == "true" || iv == "1" || iv.toLower() == "on") ? 1 : 0;
                        sl.int_val = b; sl.num_val = b ? 1.0 : 0.0;
                    } else if (shadowTags[i].varType == "int") {
                        long lv = 0; try { lv = to!long(iv); } catch (Exception) {}
                        sl.int_val = lv; sl.num_val = cast(double)lv;
                    } else if (shadowTags[i].varType == "float") {
                        double dv = 0.0; try { dv = to!double(iv); } catch (Exception) {}
                        sl.num_val = isFinite(dv) ? dv : 0.0; sl.int_val = cast(long)sl.num_val;
                    }
                }

                double sumUs = 0.0;
                double[] scanSamples;
                scanSamples.reserve(cast(size_t)shadowCycles);

                for (int cyc = 0; cyc < shadowCycles; ++cyc) {
                    // 1. Apply scheduled stimulus for `cyc`
                    foreach (ref sa; simItems) {
                        if (sa.cycle != cyc) continue;
                        foreach (string sk, string sval; sa.sets) {
                            if (auto pSlot = sk in tagIndexByKey) {
                                int si = cast(int)*pSlot;
                                double dv = 0.0;
                                string low = sval.strip().toLower();
                                if (low == "true" || low == "on") dv = 1.0;
                                else if (low == "false" || low == "off") dv = 0.0;
                                else { try { dv = to!double(low); } catch (Exception) {} }
                                shadowShm.globals[si].num_val = dv;
                                shadowShm.globals[si].int_val = cast(long)dv;
                            } else {
                                gateCErrors ~= format("sim_assertions cycle %d: unknown stimulus tag '%s'", cyc, sk);
                            }
                        }
                    }

                    // 2. Timed 1 kHz virtual scan: execute proposed blocks + enforce safety interlocks
                    const ulong tScan0 = monotonicNs();
                    foreach (ref cb; compiledBlocks) {
                        if (cb.fnNogc !is null) {
                            cb.fnNogc();
                        }
                    }
                    foreach (ref il; shadowInterlocks) {
                        if (!il.enabled || il.causeSlot < 0 || il.effectSlot < 0) continue;
                        double cv = shadowShm.globals[il.causeSlot].num_val;
                        if (evalShadowCmp(cv, il.causeOp, il.causeVal)) {
                            shadowShm.globals[il.effectSlot].num_val = il.safeVal;
                            shadowShm.globals[il.effectSlot].int_val = cast(long)il.safeVal;
                        }
                    }
                    const double scanUs = cast(double)(monotonicNs() - tScan0) / 1000.0;
                    sumUs += scanUs;
                    scanSamples ~= scanUs;

                    // 3. Check scheduled expectations for `cyc`
                    foreach (ref sa; simItems) {
                        if (sa.cycle != cyc) continue;
                        foreach (string ek, double expVal; sa.expectVals) {
                            assertionsChecked++;
                            if (auto pSlot = ek in tagIndexByKey) {
                                double actual = shadowShm.globals[*pSlot].num_val;
                                string op = (ek in sa.expectOps) ? sa.expectOps[ek] : "==";
                                if (!evalShadowCmp(actual, op, expVal)) {
                                    gateCErrors ~= format("sim_assertions failed at cycle %d: expected %s %s %.6g, got %.6g",
                                        cyc, ek, op, expVal, actual);
                                }
                            } else {
                                gateCErrors ~= format("sim_assertions cycle %d: unknown expectation tag '%s'", cyc, ek);
                            }
                        }
                    }
                }

                avgScanUs = shadowCycles > 0 ? (sumUs / cast(double)shadowCycles) : 0.0;
                if (scanSamples.length > 0) {
                    sort(scanSamples);
                    // Use p99.5 if >200 samples so a single host OS scheduler preemption on a shared build box
                    // doesn't misreport deterministic @nogc code, UNLESS true execution cost exceeds 250 us!
                    size_t idxMax = scanSamples.length >= 200 ? ((scanSamples.length * 995) / 1000) : (scanSamples.length - 1);
                    if (idxMax >= scanSamples.length) idxMax = scanSamples.length - 1;
                    maxScanUs = scanSamples[idxMax];
                }
                if (maxScanUs > 250.0) {
                    gateCErrors ~= format("Cycle budget exceeded: max_scan_us = %.2f us (> 250.0 us hard limit)", maxScanUs);
                }
            }
        }
        gateCPassed = (gateCErrors.length == 0);
    }

    // Build Structured Gate Report & Persist Proposal Row
    string finalStatus = (gateAPassed && gateBPassed && gateCPassed)
        ? "VERIFIED_AWAITING_APPROVAL"
        : (!gateBPassed ? "REJECTED_UNSAFE" : "REJECTED");

    JSONValue gateAJson = parseJSON("{}");
    gateAJson["passed"] = JSONValue(gateAPassed);
    JSONValue[] gAErrJ; foreach (e; gateAErrors) gAErrJ ~= JSONValue(e);
    JSONValue[] gAWarnJ; foreach (w; gateAWarnings) gAWarnJ ~= JSONValue(w);
    gateAJson["errors"]   = JSONValue(gAErrJ);
    gateAJson["warnings"] = JSONValue(gAWarnJ);
    gateAJson["goldmont_isa_verified"] = JSONValue(gateAPassed);

    JSONValue gateBJson = parseJSON("{}");
    gateBJson["passed"]               = JSONValue(gateBPassed);
    gateBJson["bdd_nodes"]            = JSONValue(cast(long)totalBddNodes);
    gateBJson["bdd_us"]               = JSONValue(totalBddUs);
    gateBJson["violated_contract_id"] = JSONValue(primaryViolatedContract);
    gateBJson["counterexample"]       = primaryCounterexample;
    gateBJson["suggested_guard"]      = primarySuggestedGuard;
    gateBJson["violations"]           = gateBViolations;

    JSONValue gateCJson = parseJSON("{}");
    gateCJson["passed"]             = JSONValue(gateCPassed);
    gateCJson["shadow_cycles"]      = JSONValue(shadowCycles);
    gateCJson["max_scan_us"]        = JSONValue(maxScanUs);
    gateCJson["avg_scan_us"]        = JSONValue(avgScanUs);
    gateCJson["budget_limit_us"]    = JSONValue(250.0);
    gateCJson["assertions_checked"] = JSONValue(assertionsChecked);
    JSONValue[] gCErrJ; foreach (e; gateCErrors) gCErrJ ~= JSONValue(e);
    gateCJson["errors"]             = JSONValue(gCErrJ);

    JSONValue gateReport = parseJSON("{}");
    gateReport["gate_a"] = gateAJson;
    gateReport["gate_b"] = gateBJson;
    gateReport["gate_c"] = gateCJson;

    string diffText = diffLines.join("\n");
    string rawPropStr = bodyJson.toString();
    string gateRepStr = gateReport.toString();

    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureGovernanceTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, `INSERT INTO agent_proposals (
                proposal_id, title, rationale, author_agent, status, created_at, updated_at,
                base_schema_gen, base_cartridge_sha256, proposal_json, diff_text, gate_report_json,
                bdd_nodes, bdd_us, shadow_cycles, max_scan_us, backup_path, deployed_schema_gen
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, '', 0);`,
                -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, propId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, (title.length ? title : "(untitled)").toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, rationale.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, authorAgent.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 5, finalStatus.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 6, nowIso.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int64(st, 7, cast(long)baseSchemaGen);
                sqlite3_bind_text(st, 8, baseCartSha.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 9, rawPropStr.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 10, diffText.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 11, gateRepStr.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(st, 12, cast(int)totalBddNodes);
                sqlite3_bind_double(st, 13, totalBddUs);
                sqlite3_bind_int(st, 14, shadowCycles);
                sqlite3_bind_double(st, 15, maxScanUs);
                sqlite3_step(st);
            }
        }
    }
    invalidateCachedStateAndTelemetry();

    JSONValue[] diffArr;
    foreach (dl; diffLines) diffArr ~= JSONValue(dl);

    bool allOk = (finalStatus == "VERIFIED_AWAITING_APPROVAL");
    JSONValue resp = parseJSON("{}");
    resp["ok"]            = JSONValue(allOk);
    resp["proposal_id"]   = JSONValue(propId);
    resp["title"]         = JSONValue(title);
    resp["status"]        = JSONValue(finalStatus);
    resp["diff_lines"]    = JSONValue(diffArr);
    resp["bdd_nodes"]     = JSONValue(cast(long)totalBddNodes);
    resp["bdd_us"]        = JSONValue(totalBddUs);
    resp["shadow_cycles"] = JSONValue(shadowCycles);
    resp["max_scan_us"]   = JSONValue(maxScanUs);
    resp["gate_report"]   = gateReport;
    if (!gateBPassed) {
        resp["violated_contract_id"] = JSONValue(primaryViolatedContract);
        resp["counterexample"]       = primaryCounterexample;
        resp["suggested_guard"]      = primarySuggestedGuard;
    }
    return HttpResponse.jsonVal(resp, allOk ? 200 : 422);
}

// ============================================================================
// 4. GET /api/agent/proposals & GET /api/agent/proposals/<id>
// ============================================================================

private JSONValue listProposalsJson() {
    JSONValue[] arr;
    string lastBak = "";
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureGovernanceTablesOnDb(g_db);
            lastBak = getSysKv(g_db, "last_agent_backup_path", "");
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db,
                "SELECT proposal_id, title, rationale, author_agent, status, created_at, updated_at, base_schema_gen, base_cartridge_sha256, bdd_nodes, bdd_us, shadow_cycles, max_scan_us, backup_path, deployed_schema_gen, gate_report_json FROM agent_proposals ORDER BY rowid DESC LIMIT 100;",
                -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    JSONValue row = parseJSON("{}");
                    row["proposal_id"]           = JSONValue(colTxt(st, 0));
                    row["title"]                 = JSONValue(colTxt(st, 1));
                    row["rationale"]             = JSONValue(colTxt(st, 2));
                    row["author_agent"]          = JSONValue(colTxt(st, 3));
                    row["status"]                = JSONValue(colTxt(st, 4));
                    row["created_at"]            = JSONValue(colTxt(st, 5));
                    row["updated_at"]            = JSONValue(colTxt(st, 6));
                    row["base_schema_gen"]       = JSONValue(sqlite3_column_int64(st, 7));
                    row["base_cartridge_sha256"] = JSONValue(colTxt(st, 8));
                    row["bdd_nodes"]             = JSONValue(sqlite3_column_int(st, 9));
                    row["bdd_us"]                = JSONValue(sqlite3_column_double(st, 10));
                    row["shadow_cycles"]         = JSONValue(sqlite3_column_int(st, 11));
                    row["max_scan_us"]           = JSONValue(sqlite3_column_double(st, 12));
                    row["backup_path"]           = JSONValue(colTxt(st, 13));
                    row["deployed_schema_gen"]   = JSONValue(sqlite3_column_int64(st, 14));
                    string grRaw = colTxt(st, 15);
                    try { row["gate_report"] = parseJSON(grRaw); } catch (Exception) { row["gate_report"] = parseJSON("{}"); }
                    arr ~= row;
                }
            }
        }
    }
    string[] armedReasons;
    bool standstill = checkStandstillAndDisarmState(armedReasons);
    JSONValue root = parseJSON("{}");
    root["ok"]               = JSONValue(true);
    root["standstill_ready"] = JSONValue(standstill);
    root["last_backup_path"] = JSONValue(lastBak);
    root["proposals"]        = JSONValue(arr);
    return root;
}

private HttpResponse getSingleProposalResponse(string propId) {
    JSONValue row = parseJSON("{}");
    bool found = false;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureGovernanceTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db,
                "SELECT proposal_id, title, rationale, author_agent, status, created_at, updated_at, base_schema_gen, base_cartridge_sha256, proposal_json, diff_text, gate_report_json, bdd_nodes, bdd_us, shadow_cycles, max_scan_us, backup_path, deployed_schema_gen FROM agent_proposals WHERE proposal_id=?1 LIMIT 1;",
                -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, propId.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) == SQLITE_ROW) {
                    found = true;
                    row["ok"]                    = JSONValue(true);
                    row["proposal_id"]           = JSONValue(colTxt(st, 0));
                    row["title"]                 = JSONValue(colTxt(st, 1));
                    row["rationale"]             = JSONValue(colTxt(st, 2));
                    row["author_agent"]          = JSONValue(colTxt(st, 3));
                    row["status"]                = JSONValue(colTxt(st, 4));
                    row["created_at"]            = JSONValue(colTxt(st, 5));
                    row["updated_at"]            = JSONValue(colTxt(st, 6));
                    row["base_schema_gen"]       = JSONValue(sqlite3_column_int64(st, 7));
                    row["base_cartridge_sha256"] = JSONValue(colTxt(st, 8));
                    string pjRaw = colTxt(st, 9);
                    string dfRaw = colTxt(st, 10);
                    string grRaw = colTxt(st, 11);
                    row["bdd_nodes"]             = JSONValue(sqlite3_column_int(st, 12));
                    row["bdd_us"]                = JSONValue(sqlite3_column_double(st, 13));
                    row["shadow_cycles"]         = JSONValue(sqlite3_column_int(st, 14));
                    row["max_scan_us"]           = JSONValue(sqlite3_column_double(st, 15));
                    row["backup_path"]           = JSONValue(colTxt(st, 16));
                    row["deployed_schema_gen"]   = JSONValue(sqlite3_column_int64(st, 17));
                    try { row["proposal"] = parseJSON(pjRaw); } catch (Exception) { row["proposal"] = parseJSON("{}"); }
                    try { row["gate_report"] = parseJSON(grRaw); } catch (Exception) { row["gate_report"] = parseJSON("{}"); }
                    JSONValue[] dLines;
                    foreach (dl; dfRaw.splitLines()) dLines ~= JSONValue(dl);
                    row["diff_lines"] = JSONValue(dLines);
                    row["diff_text"]  = JSONValue(dfRaw);
                }
            }
        }
    }
    if (!found) {
        return HttpResponse.json(format(`{"ok":false,"error_code":"PROPOSAL_NOT_FOUND","error":"Proposal not found: %s"}`, propId), 404);
    }
    return HttpResponse.jsonVal(row);
}

// ============================================================================
// 5. ROLE_ADMIN Approve (.bak + Atomic Deploy), Reject & Atomic Rollback
// ============================================================================

private struct SavedProposalRow {
    string proposal_id;
    string title;
    string rationale;
    string author_agent;
    string status;
    string created_at;
    string updated_at;
    long   base_schema_gen;
    string base_cartridge_sha256;
    string proposal_json;
    string diff_text;
    string gate_report_json;
    int    bdd_nodes;
    double bdd_us;
    int    shadow_cycles;
    double max_scan_us;
    string backup_path;
    long   deployed_schema_gen;
}

private SavedProposalRow[] snapshotAllAgentProposalRowsLocked(sqlite3* db) {
    SavedProposalRow[] rows;
    if (db is null) return rows;
    ensureGovernanceTablesOnDb(db);
    sqlite3_stmt* st = null;
    if (sqlite3_prepare_v2(db,
        "SELECT proposal_id, title, rationale, author_agent, status, created_at, updated_at, base_schema_gen, base_cartridge_sha256, proposal_json, diff_text, gate_report_json, bdd_nodes, bdd_us, shadow_cycles, max_scan_us, backup_path, deployed_schema_gen FROM agent_proposals ORDER BY rowid ASC;",
        -1, &st, null) != SQLITE_OK || st is null) {
        return rows;
    }
    scope(exit) sqlite3_finalize(st);
    while (sqlite3_step(st) == SQLITE_ROW) {
        rows ~= SavedProposalRow(
            colTxt(st, 0), colTxt(st, 1), colTxt(st, 2), colTxt(st, 3), colTxt(st, 4),
            colTxt(st, 5), colTxt(st, 6), sqlite3_column_int64(st, 7), colTxt(st, 8),
            colTxt(st, 9), colTxt(st, 10), colTxt(st, 11), sqlite3_column_int(st, 12),
            sqlite3_column_double(st, 13), sqlite3_column_int(st, 14), sqlite3_column_double(st, 15),
            colTxt(st, 16), sqlite3_column_int64(st, 17)
        );
    }
    return rows;
}

private void restoreAgentProposalRowsLocked(sqlite3* db, const(SavedProposalRow)[] rows) {
    if (db is null) return;
    ensureGovernanceTablesOnDb(db);
    sqlite3_exec(db, "DELETE FROM agent_proposals;", null, null, null);
    foreach (ref r; rows) {
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, `INSERT OR REPLACE INTO agent_proposals (
            proposal_id, title, rationale, author_agent, status, created_at, updated_at,
            base_schema_gen, base_cartridge_sha256, proposal_json, diff_text, gate_report_json,
            bdd_nodes, bdd_us, shadow_cycles, max_scan_us, backup_path, deployed_schema_gen
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18);`,
            -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            sqlite3_bind_text(st, 1, r.proposal_id.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, r.title.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, r.rationale.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, r.author_agent.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 5, r.status.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 6, r.created_at.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 7, r.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st, 8, r.base_schema_gen);
            sqlite3_bind_text(st, 9, r.base_cartridge_sha256.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 10, r.proposal_json.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 11, r.diff_text.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 12, r.gate_report_json.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st, 13, r.bdd_nodes);
            sqlite3_bind_double(st, 14, r.bdd_us);
            sqlite3_bind_int(st, 15, r.shadow_cycles);
            sqlite3_bind_double(st, 16, r.max_scan_us);
            sqlite3_bind_text(st, 17, r.backup_path.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st, 18, r.deployed_schema_gen);
            sqlite3_step(st);
        }
    }
}

private HttpResponse handleApproveProposal(string propId) {
    synchronized (ensureGovDeployMutex()) {
        return handleApproveProposalLocked(propId);
    }
}

private HttpResponse handleApproveProposalLocked(string propId) {
    // 1. Verify proposal exists and status == VERIFIED_AWAITING_APPROVAL
    string curStatus;
    string propJsonRaw;
    synchronized (g_db_mutex) {
        if (g_db is null) return HttpResponse.json(`{"ok":false,"error":"Database not initialized"}`, 500);
        ensureGovernanceTablesOnDb(g_db);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(g_db, "SELECT status, proposal_json FROM agent_proposals WHERE proposal_id=?1 LIMIT 1;", -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            sqlite3_bind_text(st, 1, propId.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(st) == SQLITE_ROW) {
                curStatus   = colTxt(st, 0);
                propJsonRaw = colTxt(st, 1);
            }
        }
    }
    if (curStatus.length == 0) {
        return HttpResponse.json(format(`{"ok":false,"error_code":"PROPOSAL_NOT_FOUND","error":"Proposal not found: %s"}`, propId), 404);
    }
    if (curStatus != "VERIFIED_AWAITING_APPROVAL") {
        return HttpResponse.json(format(`{"ok":false,"error_code":"INVALID_PROPOSAL_STATE","error":"Proposal '%s' has status '%s' (must be VERIFIED_AWAITING_APPROVAL)"}`, propId, curStatus), 409);
    }

    // 2. Hard Standstill & Disarm Invariant + Seqlock Generation Snapshot (409 if ANY axis enabled, busy, or non-zero velocity!)
    ulong standstillSeqBefore = 0;
    string[] activeReasons;
    if (!captureStandstillSeqDigest(standstillSeqBefore, activeReasons)) {
        JSONValue[] rArr;
        foreach (ar; activeReasons) rArr ~= JSONValue(ar);
        JSONValue err = parseJSON("{}");
        err["ok"]            = JSONValue(false);
        err["error_code"]    = JSONValue("STANDSTILL_REQUIRED");
        err["error"]         = JSONValue("Cannot deploy proposal while any axis or equipment bundle is enabled, busy, or moving");
        err["armed_reasons"] = JSONValue(rArr);
        return HttpResponse.jsonVal(err, 409);
    }

    JSONValue pj;
    try { pj = parseJSON(propJsonRaw); } catch (Exception) {
        return HttpResponse.json(`{"ok":false,"error":"Stored proposal_json is corrupt"}`, 500);
    }

    // 3. Flush dirty runtime & capture automatic timestamped byte-exact SQLite .bak snapshot BEFORE mutating anything!
    flushDirtyRuntimeToSqlite();
    string dataDir = g_selftest_work_dir.length > 0 ? g_selftest_work_dir : STUDIO_DATA_ROOT;
    string bakDir  = buildPath(dataDir, "backups");
    try { if (!exists(bakDir)) mkdirRecurse(bakDir); } catch (Exception) {}
    string tsBakPath = buildPath(bakDir, format("mech_studio_%s_%s.sqlite.bak", utcCompactStamp(), propId));
    string bakErr;
    if (!sqliteBackupActiveDbToFile(tsBakPath, bakErr)) {
        return HttpResponse.json(format(`{"ok":false,"error_code":"BACKUP_FAILED","error":%s}`, JSONValue(bakErr).toString()), 500);
    }
    // Also mirror latest `.bak` alongside active cartridge path
    if (g_active_cartridge_path.length > 0) {
        string dummyErr;
        sqliteBackupActiveDbToFile(g_active_cartridge_path ~ ".bak", dummyErr);
    }

    uint preGen = (g_mech_shm !is null)
        ? atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen)
        : 0U;

    // 4. Quiesce cyclic tasks & apply all changes inside a SINGLE atomic SQLite transaction!
    quiesceAllTaskThreads();
    string txErr = "";
    bool toctouAborted = false;
    string[] toctouReasons;
    string nowStr = nowTimeStr();
    string nowIso = utcIsoNow();

    synchronized (g_db_mutex) {
        ensureAxisConfigTableOnDb(g_db);
        ensureEquipmentBundlesTableOnDb(g_db);
        ensureControlPlaneTablesOnDb(g_db);
        ensureGovernanceTablesOnDb(g_db);

        if (sqlite3_exec(g_db, "BEGIN IMMEDIATE;", null, null, null) != SQLITE_OK) {
            txErr = "Failed to start atomic SQLite transaction";
        } else {
            try {
                // (a) Globals (`sys_globals` + `sys_families`)
                if ("globals" in pj && pj["globals"].type == JSONType.array) {
                    foreach (gj; pj["globals"].array) {
                        if (gj.type != JSONType.object) continue;
                        string rawKey = jStr(gj, "key", jStr(gj, "name")).strip();
                        string famIn  = jStr(gj, "family").strip();
                        string fSplit, nSplit;
                        splitGlobalPath(rawKey, fSplit, nSplit);
                        string fam  = famIn.length > 0 ? normalizeFamilyStr(famIn) : (fSplit.length > 0 ? normalizeFamilyStr(fSplit) : "GENERAL");
                        string nm   = famIn.length > 0 && fSplit.length == 0 ? rawKey : nSplit;
                        string vt   = normalizeVarTypeStr(jStr(gj, "var_type", "float"));
                        string initV= ("initial_value" in gj) ? jsonScalarToStr(gj["initial_value"], "0")
                                    : (("value" in gj) ? jsonScalarToStr(gj["value"], "0") : (vt == "bool" ? "false" : "0"));
                        string valV = ("value" in gj) ? jsonScalarToStr(gj["value"], initV) : initV;
                        int persist = jBool(gj, "persistent", true) ? 1 : 0;
                        string desc = jStr(gj, "description");
                        int staleMs = cast(int)jLong(gj, "stale_timeout_ms", 0);
                        string acc  = normalizeAccessScope(jStr(gj, "access_scope", "read_write"));
                        string wo   = normalizeWriterOwnerStr(jStr(gj, "writer_owner", "ANY"));
                        string bexp = normalizeGlobalBobExposure(jStr(gj, "bob_exposure", "EXCLUDED"));
                        int btier   = clampGlobalBobMinTier(cast(int)jLong(gj, "bob_min_tier", 1));

                        if (fam != "GENERAL") {
                            sqlite3_stmt* fst = null;
                            if (sqlite3_prepare_v2(g_db, "INSERT OR IGNORE INTO sys_families (name, description, color, created_at) VALUES (?1, '', '#58a6ff', ?2);", -1, &fst, null) == SQLITE_OK && fst !is null) {
                                scope(exit) sqlite3_finalize(fst);
                                sqlite3_bind_text(fst, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
                                sqlite3_bind_text(fst, 2, nowStr.toStringz(), -1, SQLITE_TRANSIENT);
                                sqlite3_step(fst);
                            }
                        }

                        sqlite3_stmt* gst = null;
                        if (sqlite3_prepare_v2(g_db, `INSERT INTO sys_globals (
                            name, var_type, value_str, persistent, description, updated_at,
                            initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier
                        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
                        ON CONFLICT(family, name) DO UPDATE SET
                            var_type=excluded.var_type, value_str=excluded.value_str, persistent=excluded.persistent,
                            description=excluded.description, updated_at=excluded.updated_at, initial_value=excluded.initial_value,
                            stale_timeout_ms=excluded.stale_timeout_ms, access_scope=excluded.access_scope,
                            writer_owner=excluded.writer_owner, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier;`,
                            -1, &gst, null) != SQLITE_OK || gst is null) {
                            throw new Exception("Failed preparing sys_globals upsert");
                        }
                        scope(exit) sqlite3_finalize(gst);
                        sqlite3_bind_text(gst, 1, nm.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 2, vt.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 3, valV.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(gst, 4, persist);
                        sqlite3_bind_text(gst, 5, desc.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 6, nowStr.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 7, initV.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(gst, 8, staleMs);
                        sqlite3_bind_text(gst, 9, fam.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 10, acc.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 11, wo.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(gst, 12, bexp.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(gst, 13, btier);
                        if (sqlite3_step(gst) != SQLITE_DONE) throw new Exception("Failed stepping sys_globals upsert");
                    }
                }

                // (b) Axes (`axis_config`)
                if ("axes" in pj && pj["axes"].type == JSONType.array) {
                    foreach (aj; pj["axes"].array) {
                        if (aj.type != JSONType.object) continue;
                        AxisConfigRow axRow = parseAxisConfigFromJson(aj);
                        string axErr;
                        if (!upsertAxisConfigOnDb(g_db, axRow, axErr, false)) {
                            throw new Exception("Axis upsert failed: " ~ axErr);
                        }
                    }
                }

                // (c) Equipment Bundles (`equipment_bundles`)
                if ("equipment_bundles" in pj && pj["equipment_bundles"].type == JSONType.array) {
                    foreach (ebj; pj["equipment_bundles"].array) {
                        if (ebj.type != JSONType.object) continue;
                        EquipmentBundleRow ebRow = parseEquipmentBundleFromJson(ebj);
                        string ebErr;
                        if (!upsertEquipmentBundleOnDb(g_db, ebRow, ebErr, false)) {
                            throw new Exception("Equipment bundle upsert failed: " ~ ebErr);
                        }
                    }
                }

                // (d) Custom Safety Contracts (`safety_contracts` — factory contracts are never overwritten!)
                if ("safety_contracts" in pj && pj["safety_contracts"].type == JSONType.array) {
                    foreach (scj; pj["safety_contracts"].array) {
                        if (scj.type != JSONType.object) continue;
                        string cid = jStr(scj, "contract_id", jStr(scj, "id")).strip();
                        if (cid.length == 0 || isImmutableFactoryContractId(cid)) continue;
                        sqlite3_stmt* cst = null;
                        if (sqlite3_prepare_v2(g_db, `INSERT OR REPLACE INTO safety_contracts (
                            contract_id, enabled, hazard_expr, spoken_hazard, preferred_guard_var, preferred_guard_val, preferred_guard_tag
                        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);`, -1, &cst, null) != SQLITE_OK || cst is null) {
                            throw new Exception("Failed preparing safety_contracts upsert");
                        }
                        scope(exit) sqlite3_finalize(cst);
                        sqlite3_bind_text(cst, 1, cid.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(cst, 2, jBool(scj, "enabled", true) ? 1 : 0);
                        sqlite3_bind_text(cst, 3, jStr(scj, "hazard_expr", jStr(scj, "expr")).toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(cst, 4, jStr(scj, "spoken_hazard").toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(cst, 5, jStr(scj, "preferred_guard_var").toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(cst, 6, cast(int)jLong(scj, "preferred_guard_val", 1));
                        sqlite3_bind_text(cst, 7, jStr(scj, "preferred_guard_tag").toStringz(), -1, SQLITE_TRANSIENT);
                        if (sqlite3_step(cst) != SQLITE_DONE) throw new Exception("Failed stepping safety_contracts upsert");
                    }
                }

                // (e) Safety Interlocks (`safety_interlocks`)
                if ("safety_interlocks" in pj && pj["safety_interlocks"].type == JSONType.array) {
                    foreach (idx, ij; pj["safety_interlocks"].array) {
                        if (ij.type != JSONType.object) continue;
                        string inm  = jStr(ij, "name").strip();
                        int en      = jBool(ij, "enabled", true) ? 1 : 0;
                        string cTag = canonicalizeTagKey(jStr(ij, "cause_tag"));
                        string cOp  = jStr(ij, "cause_op", "==").strip();
                        double cVal = ("cause_val" in ij) ? parseDoubleSafe(ij["cause_val"], 1.0) : 1.0;
                        string eTgt = canonicalizeTagKey(jStr(ij, "effect_target", jStr(ij, "effect_tag")));
                        double sVal = ("safe_val" in ij) ? parseDoubleSafe(ij["safe_val"], 0.0) : 0.0;
                        int latch   = jBool(ij, "latch_on_trip", false) ? 1 : 0;
                        string msg  = jStr(ij, "message");
                        int sOrder  = cast(int)jLong(ij, "sort_order", cast(long)idx);

                        sqlite3_stmt* ist = null;
                        if (sqlite3_prepare_v2(g_db, `INSERT INTO safety_interlocks (
                            name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message, sort_order
                        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                        ON CONFLICT(name) DO UPDATE SET
                            enabled=excluded.enabled, cause_tag=excluded.cause_tag, cause_op=excluded.cause_op,
                            cause_val=excluded.cause_val, effect_target=excluded.effect_target, safe_val=excluded.safe_val,
                            latch_on_trip=excluded.latch_on_trip, message=excluded.message, sort_order=excluded.sort_order;`,
                            -1, &ist, null) != SQLITE_OK || ist is null) {
                            throw new Exception("Failed preparing safety_interlocks upsert");
                        }
                        scope(exit) sqlite3_finalize(ist);
                        sqlite3_bind_text(ist, 1, inm.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(ist, 2, en);
                        sqlite3_bind_text(ist, 3, cTag.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ist, 4, cOp.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_double(ist, 5, cVal);
                        sqlite3_bind_text(ist, 6, eTgt.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_double(ist, 7, sVal);
                        sqlite3_bind_int(ist, 8, latch);
                        sqlite3_bind_text(ist, 9, msg.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(ist, 10, sOrder);
                        if (sqlite3_step(ist) != SQLITE_DONE) throw new Exception("Failed stepping safety_interlocks upsert");
                    }
                }

                // (f) Function Blocks (`logic_blocks` including `bob_exposure` / `bob_spoken_alias`)
                if ("function_blocks" in pj && pj["function_blocks"].type == JSONType.array) {
                    foreach (fbj; pj["function_blocks"].array) {
                        if (fbj.type != JSONType.object) continue;
                        string bname  = jStr(fbj, "name").strip().toLower().replace(" ", "_");
                        string bfam   = normalizeFamilyStr(jStr(fbj, "family", "GENERAL"));
                        string btask  = jStr(fbj, "task_name", "NONE").strip();
                        int border    = cast(int)jLong(fbj, "task_order", 10);
                        int ben       = jBool(fbj, "enabled", true) ? 1 : 0;
                        string bdesc  = jStr(fbj, "description");
                        string bcode  = jStr(fbj, "code");
                        string bpspec = jStr(fbj, "params_spec", jStr(fbj, "params"));
                        string bpjson = ("params_json" in fbj && fbj["params_json"].type == JSONType.array)
                            ? fbj["params_json"].toString() : jStr(fbj, "params_json", "[]");
                        string bid    = jStr(fbj, "block_id").strip();
                        if (bid.length == 0) bid = generateBlockId();
                        int rpcOk     = jBool(fbj, "allow_remote_rpc", false) ? 1 : 0;
                        string bbexp  = normalizeBlockBobExposure(jStr(fbj, "bob_exposure", "EXCLUDED"));
                        int btier     = clampBlockBobMinTier(cast(int)jLong(fbj, "bob_min_tier", 1));
                        int bconf     = jBool(fbj, "bob_require_confirm", false) ? 1 : 0;
                        string balias = jStr(fbj, "bob_spoken_alias").strip();
                        string bexec  = normalizeBlockExecutionClass(jStr(fbj, "execution_class", "MACHINE_ACTUATION"));

                        sqlite3_stmt* bst = null;
                        if (sqlite3_prepare_v2(g_db, `INSERT INTO logic_blocks (
                            name, block_type, family, category, parent_block, params_spec, task_name, task_order,
                            trigger_mode, enabled, description, code, current_rev, last_author, last_status,
                            params_json, params, block_id, allow_remote_rpc, faulted, last_error,
                            bob_exposure, bob_min_tier, bob_require_confirm, bob_spoken_alias, execution_class
                        ) VALUES (
                            ?1, 'DLANG', ?2, ?2, '', ?3, ?4, ?5, 'NONE', ?6, ?7, ?8, 1, 'agent_governed', 'IDLE',
                            ?9, ?3, ?10, ?11, 0, '', ?12, ?13, ?14, ?15, ?16
                        ) ON CONFLICT(name) DO UPDATE SET
                            block_type='DLANG', family=excluded.family, params_spec=excluded.params_spec,
                            task_name=excluded.task_name, task_order=excluded.task_order, enabled=excluded.enabled,
                            description=excluded.description, code=excluded.code, current_rev=logic_blocks.current_rev + 1,
                            last_author='agent_governed', params_json=excluded.params_json, params=excluded.params,
                            allow_remote_rpc=excluded.allow_remote_rpc, faulted=0, last_error='',
                            bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier,
                            bob_require_confirm=excluded.bob_require_confirm, bob_spoken_alias=excluded.bob_spoken_alias,
                            execution_class=excluded.execution_class;`,
                            -1, &bst, null) != SQLITE_OK || bst is null) {
                            throw new Exception("Failed preparing logic_blocks upsert");
                        }
                        scope(exit) sqlite3_finalize(bst);
                        sqlite3_bind_text(bst, 1, bname.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 2, bfam.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 3, bpspec.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 4, btask.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(bst, 5, border);
                        sqlite3_bind_int(bst, 6, ben);
                        sqlite3_bind_text(bst, 7, bdesc.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 8, bcode.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 9, bpjson.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 10, bid.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(bst, 11, rpcOk);
                        sqlite3_bind_text(bst, 12, bbexp.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(bst, 13, btier);
                        sqlite3_bind_int(bst, 14, bconf);
                        sqlite3_bind_text(bst, 15, balias.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(bst, 16, bexec.toStringz(), -1, SQLITE_TRANSIENT);
                        if (sqlite3_step(bst) != SQLITE_DONE) throw new Exception("Failed stepping logic_blocks upsert");
                    }
                }

                // (g) HMI Tab & Widgets (`sys_hmi`)
                bool hasHmiChanges = (jStr(pj, "hmi_tab_title").strip().length > 0) ||
                                     ("hmi_widgets" in pj && pj["hmi_widgets"].type == JSONType.array && pj["hmi_widgets"].array.length > 0);
                if (hasHmiChanges) {
                    JSONValue cfg;
                    synchronized (g_hmi_mutex) {
                        cfg = parseJSON(g_hmi_cfg.toString());
                    }
                    normalizeHmiConfig(cfg);
                    int targetTabIdx = -1;
                    string tabTitle = jStr(pj, "hmi_tab_title").strip();
                    if (tabTitle.length > 0) {
                        JSONValue[] tabs = ("tabs" in cfg && cfg["tabs"].type == JSONType.array) ? cfg["tabs"].array.dup : [];
                        foreach (ti, tv; tabs) {
                            if (tv.type == JSONType.string && tv.str.indexOf(tabTitle) >= 0) {
                                targetTabIdx = cast(int)ti;
                                break;
                            }
                        }
                        if (targetTabIdx < 0) {
                            targetTabIdx = cast(int)tabs.length;
                            tabs ~= JSONValue(format("%d: %s", targetTabIdx, tabTitle));
                            cfg["tabs"] = JSONValue(tabs);
                        }
                    }
                    if ("hmi_widgets" in pj && pj["hmi_widgets"].type == JSONType.array) {
                        JSONValue[] widgets = ("widgets" in cfg && cfg["widgets"].type == JSONType.array) ? cfg["widgets"].array.dup : [];
                        foreach (idx, wjIn; pj["hmi_widgets"].array) {
                            if (wjIn.type != JSONType.object) continue;
                            JSONValue wj = parseJSON(wjIn.toString());
                            string wid = jStr(wj, "id", format("w_%s_%d", propId, idx));
                            wj["id"] = JSONValue(wid);
                            if (targetTabIdx >= 0 && "tab_index" !in wj) {
                                wj["tab_index"] = JSONValue(targetTabIdx);
                            }
                            bool replaced = false;
                            foreach (ref ew; widgets) {
                                if (ew.type == JSONType.object && jStr(ew, "id") == wid) {
                                    ew = wj;
                                    replaced = true;
                                    break;
                                }
                            }
                            if (!replaced) widgets ~= wj;
                        }
                        cfg["widgets"] = JSONValue(widgets);
                    }
                    normalizeHmiConfig(cfg);
                    saveHmiConfigRow(g_db, cfg);
                    synchronized (g_hmi_mutex) {
                        g_hmi_cfg = cfg;
                    }
                }

                // (h) Mark proposal `APPROVED_DEPLOYED` + record `last_agent_backup_path`
                setSysKv(g_db, "last_agent_backup_path", tsBakPath);
                setSysKv(g_db, "last_approved_proposal_id", propId);
                {
                    sqlite3_stmt* pst = null;
                    if (sqlite3_prepare_v2(g_db,
                        "UPDATE agent_proposals SET status='APPROVED_DEPLOYED', updated_at=?1, backup_path=?2 WHERE proposal_id=?3;",
                        -1, &pst, null) == SQLITE_OK && pst !is null) {
                        scope(exit) sqlite3_finalize(pst);
                        sqlite3_bind_text(pst, 1, nowIso.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(pst, 2, tsBakPath.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(pst, 3, propId.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(pst);
                    }
                }

                // Pre-COMMIT Standstill TOCTOU Verification: abort & ROLLBACK if ANY axis armed, moved, or mutated seq!
                ulong standstillSeqAfter = 0;
                string[] postReasons;
                if (!captureStandstillSeqDigest(standstillSeqAfter, postReasons) || standstillSeqAfter != standstillSeqBefore) {
                    sqlite3_exec(g_db, "ROLLBACK;", null, null, null);
                    toctouAborted = true;
                    toctouReasons = postReasons;
                    if (standstillSeqAfter != standstillSeqBefore && toctouReasons.length == 0) {
                        toctouReasons ~= "Concurrent AXIS/MOTION seqlock transition detected during approval commit window";
                    }
                } else if (sqlite3_exec(g_db, "COMMIT;", null, null, null) != SQLITE_OK) {
                    throw new Exception("SQLite COMMIT failed");
                }
            } catch (Exception e) {
                sqlite3_exec(g_db, "ROLLBACK;", null, null, null);
                txErr = e.msg;
            }
        }
    }

    if (toctouAborted) {
        try { if (exists(tsBakPath)) remove(tsBakPath); } catch (Exception) {}
        syncAllTaskThreads();
        JSONValue[] rArr;
        foreach (ar; toctouReasons) rArr ~= JSONValue(ar);
        JSONValue err = parseJSON("{}");
        err["ok"]            = JSONValue(false);
        err["error_code"]    = JSONValue("STANDSTILL_TOCTOU_ABORT");
        err["error"]         = JSONValue("Approval aborted atomically: axis activity detected during commit window");
        err["armed_reasons"] = JSONValue(rArr);
        return HttpResponse.jsonVal(err, 409);
    }

    if (txErr.length > 0) {
        syncAllTaskThreads();
        return HttpResponse.json(format(`{"ok":false,"error_code":"DEPLOY_TX_FAILED","error":%s}`, JSONValue(txErr).toString()), 500);
    }

    // 5. Re-hydrate runtime structures, compile active blocks, bump schema_gen, and resume tasks
    hydrateFromActiveDb(true);
    generateMechSdkFiles(true);
    precompileAllActiveBlocks();
    uint postGen = preGen + 1U;
    if (g_mech_shm !is null) {
        uint curG = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        if (curG <= preGen) {
            postGen = atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, (preGen - curG) + 1U);
        } else {
            postGen = curG;
        }
    }
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            sqlite3_stmt* ust = null;
            if (sqlite3_prepare_v2(g_db, "UPDATE agent_proposals SET deployed_schema_gen=?1 WHERE proposal_id=?2;", -1, &ust, null) == SQLITE_OK && ust !is null) {
                scope(exit) sqlite3_finalize(ust);
                sqlite3_bind_int64(ust, 1, cast(long)postGen);
                sqlite3_bind_text(ust, 2, propId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ust);
            }
        }
    }
    syncAllTaskThreads();
    rebuildCachedStateAndTelemetry();

    JSONValue outJ = parseJSON("{}");
    outJ["ok"]              = JSONValue(true);
    outJ["proposal_id"]     = JSONValue(propId);
    outJ["status"]          = JSONValue("APPROVED_DEPLOYED");
    outJ["backup_path"]     = JSONValue(tsBakPath);
    outJ["prev_schema_gen"] = JSONValue(cast(long)preGen);
    outJ["new_schema_gen"]  = JSONValue(cast(long)postGen);
    outJ["cartridge_sha256"]= JSONValue(computeCartridgeSha256());
    return HttpResponse.jsonVal(outJ);
}

private HttpResponse handleRejectProposal(string propId, ref HttpRequest req) {
    JSONValue p = parseBodyJson(req);
    string note = jStr(p, "reason").strip();
    cast(void)note;
    string curStatus;
    synchronized (g_db_mutex) {
        if (g_db is null) return HttpResponse.json(`{"ok":false,"error":"Database not initialized"}`, 500);
        ensureGovernanceTablesOnDb(g_db);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(g_db, "SELECT status FROM agent_proposals WHERE proposal_id=?1 LIMIT 1;", -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            sqlite3_bind_text(st, 1, propId.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(st) == SQLITE_ROW) curStatus = colTxt(st, 0);
        }
        if (curStatus.length == 0) {
            return HttpResponse.json(format(`{"ok":false,"error_code":"PROPOSAL_NOT_FOUND","error":"Proposal not found: %s"}`, propId), 404);
        }
        sqlite3_stmt* up = null;
        if (sqlite3_prepare_v2(g_db, "UPDATE agent_proposals SET status='REJECTED_BY_ADMIN', updated_at=?1 WHERE proposal_id=?2;", -1, &up, null) == SQLITE_OK && up !is null) {
            scope(exit) sqlite3_finalize(up);
            string ts = utcIsoNow();
            sqlite3_bind_text(up, 1, ts.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(up, 2, propId.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(up);
        }
    }
    invalidateCachedStateAndTelemetry();
    JSONValue r = parseJSON("{}");
    r["ok"]          = JSONValue(true);
    r["proposal_id"] = JSONValue(propId);
    r["status"]      = JSONValue("REJECTED_BY_ADMIN");
    return HttpResponse.jsonVal(r);
}

private HttpResponse handleRollbackProposal(ref HttpRequest req) {
    string[] activeReasons;
    if (!checkStandstillAndDisarmState(activeReasons)) {
        JSONValue[] rArr;
        foreach (ar; activeReasons) rArr ~= JSONValue(ar);
        JSONValue err = parseJSON("{}");
        err["ok"]            = JSONValue(false);
        err["error_code"]    = JSONValue("STANDSTILL_REQUIRED");
        err["error"]         = JSONValue("Cannot roll back cartridge while any axis or equipment bundle is enabled, busy, or moving");
        err["armed_reasons"] = JSONValue(rArr);
        return HttpResponse.jsonVal(err, 409);
    }

    JSONValue p = parseBodyJson(req);
    string targetPropId = jStr(p, "proposal_id").strip();
    string bakPath = "";

    SavedProposalRow[] preservedProposals;
    synchronized (g_db_mutex) {
        if (g_db is null) return HttpResponse.json(`{"ok":false,"error":"Database not initialized"}`, 500);
        ensureGovernanceTablesOnDb(g_db);
        preservedProposals = snapshotAllAgentProposalRowsLocked(g_db);
        if (targetPropId.length > 0) {
            foreach (ref r; preservedProposals) {
                if (r.proposal_id == targetPropId && r.backup_path.length > 0) {
                    bakPath = r.backup_path;
                    break;
                }
            }
        } else {
            bakPath = getSysKv(g_db, "last_agent_backup_path", "");
            targetPropId = getSysKv(g_db, "last_approved_proposal_id", "");
        }
    }
    if (bakPath.length == 0 && g_active_cartridge_path.length > 0 && exists(g_active_cartridge_path ~ ".bak")) {
        bakPath = g_active_cartridge_path ~ ".bak";
    }
    if (bakPath.length == 0 || !exists(bakPath) || !isFile(bakPath)) {
        return HttpResponse.json(`{"ok":false,"error_code":"BACKUP_NOT_FOUND","error":"No .bak snapshot found for rollback"}`, 404);
    }

    uint preGen = (g_mech_shm !is null)
        ? atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen)
        : 0U;

    quiesceAllTaskThreads();
    string restErr;
    if (!sqliteRestoreFileToActiveDb(bakPath, restErr)) {
        syncAllTaskThreads();
        return HttpResponse.json(format(`{"ok":false,"error_code":"ROLLBACK_FAILED","error":%s}`, JSONValue(restErr).toString()), 500);
    }

    // Re-apply governance proposal audit trail with target proposal marked ROLLED_BACK
    string nowIso = utcIsoNow();
    foreach (ref r; preservedProposals) {
        if ((targetPropId.length > 0 && r.proposal_id == targetPropId) ||
            (targetPropId.length == 0 && r.backup_path == bakPath)) {
            r.status     = "ROLLED_BACK";
            r.updated_at = nowIso;
        }
    }
    synchronized (g_db_mutex) {
        restoreAgentProposalRowsLocked(g_db, preservedProposals);
    }

    hydrateFromActiveDb(true);
    generateMechSdkFiles(true);
    precompileAllActiveBlocks();
    uint postGen = preGen + 1U;
    if (g_mech_shm !is null) {
        uint curG = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        if (curG <= preGen) {
            postGen = atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, (preGen - curG) + 1U);
        } else {
            postGen = curG;
        }
    }
    syncAllTaskThreads();
    rebuildCachedStateAndTelemetry();

    JSONValue outJ = parseJSON("{}");
    outJ["ok"]                  = JSONValue(true);
    outJ["status"]              = JSONValue("ROLLED_BACK");
    outJ["rolled_back_proposal"]= JSONValue(targetPropId);
    outJ["restored_from"]       = JSONValue(bakPath);
    outJ["prev_schema_gen"]     = JSONValue(cast(long)preGen);
    outJ["new_schema_gen"]      = JSONValue(cast(long)postGen);
    outJ["cartridge_sha256"]    = JSONValue(computeCartridgeSha256());
    return HttpResponse.jsonVal(outJ);
}

// ============================================================================
// Route Dispatcher (`dispatchAgentRoutes`)
// ============================================================================

HttpResponse dispatchAgentRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    if (!req.path.startsWith("/api/agent/")) {
        matched = false;
        return HttpResponse.init;
    }
    matched = true;

    string roleStr = jStr(currentUser, "role", "NONE");
    bool isProposer = (roleStr == "ROLE_PROPOSER");
    bool isAdmin    = (studioRoleRank(roleStr) >= ROLE_ADMIN);

    // 1. Read & Propose endpoints (ROLE_PROPOSER or ROLE_ADMIN)
    if (req.path == "/api/agent/topology" && (req.method == "GET" || req.method == "HEAD")) {
        if (!isProposer && !isAdmin) {
            return HttpResponse.json(`{"ok":false,"error":"ROLE_PROPOSER or ROLE_ADMIN required"}`, 403);
        }
        return HttpResponse.jsonVal(buildTopologyJson());
    }

    if (req.path == "/api/agent/incidents" && (req.method == "GET" || req.method == "HEAD")) {
        if (!isProposer && !isAdmin) {
            return HttpResponse.json(`{"ok":false,"error":"ROLE_PROPOSER or ROLE_ADMIN required"}`, 403);
        }
        return HttpResponse.jsonVal(buildIncidentsJson());
    }

    if (req.path == "/api/agent/proposals" && (req.method == "GET" || req.method == "HEAD")) {
        if (!isProposer && !isAdmin) {
            return HttpResponse.json(`{"ok":false,"error":"ROLE_PROPOSER or ROLE_ADMIN required"}`, 403);
        }
        return HttpResponse.jsonVal(listProposalsJson());
    }

    if (req.path == "/api/agent/proposals" && req.method == "POST") {
        if (!isProposer && !isAdmin) {
            return HttpResponse.json(`{"ok":false,"error":"ROLE_PROPOSER or ROLE_ADMIN required"}`, 403);
        }
        return handleCreateProposal(req, currentUser);
    }

    // 2. STRICTLY ROLE_ADMIN ONLY: Rollback, Approve, Reject
    if (req.path == "/api/agent/rollback" && req.method == "POST") {
        if (!isAdmin) {
            return HttpResponse.json(`{"ok":false,"error_code":"ADMIN_REQUIRED","error":"POST /api/agent/rollback requires ROLE_ADMIN"}`, 403);
        }
        return handleRollbackProposal(req);
    }

    enum string pfx = "/api/agent/proposals/";
    if (req.path.length > pfx.length && req.path.startsWith(pfx)) {
        string tail = req.path[pfx.length .. $];
        if (tail.endsWith("/approve") && req.method == "POST") {
            if (!isAdmin) {
                return HttpResponse.json(`{"ok":false,"error_code":"ADMIN_REQUIRED","error":"Approving agent proposals requires ROLE_ADMIN"}`, 403);
            }
            string pid = tail[0 .. $ - "/approve".length].strip();
            return handleApproveProposal(pid);
        }
        if (tail.endsWith("/reject") && req.method == "POST") {
            if (!isAdmin) {
                return HttpResponse.json(`{"ok":false,"error_code":"ADMIN_REQUIRED","error":"Rejecting agent proposals requires ROLE_ADMIN"}`, 403);
            }
            string pid = tail[0 .. $ - "/reject".length].strip();
            return handleRejectProposal(pid, req);
        }
        if (tail.indexOf('/') < 0 && (req.method == "GET" || req.method == "HEAD")) {
            if (!isProposer && !isAdmin) {
                return HttpResponse.json(`{"ok":false,"error":"ROLE_PROPOSER or ROLE_ADMIN required"}`, 403);
            }
            return getSingleProposalResponse(tail.strip());
        }
    }

    return HttpResponse.json(`{"ok":false,"error":"Unknown or disallowed /api/agent/* endpoint"}`, 404);
}
