module net.routes_fleet;

import etc.c.sqlite3;
import core.thread : Thread;
import core.time : dur, MonoTime;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import core.stdc.errno : errno, EINTR, EAGAIN, EWOULDBLOCK;
import core.stdc.stdio : rename;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.netinet.in_;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC, posixOpen = open, O_WRONLY, O_CREAT, O_TRUNC;
import core.sys.posix.unistd : close, read, write, fsync;
import core.stdc.string : strlen, memset;
import std.string : strip, split, indexOf, startsWith, endsWith, replace, toLower, toUpper, join, fromStringz, toStringz;
import std.conv : to;
import std.format : format;
import std.file : exists, mkdirRecurse, readText, dirEntries, SpanMode, isFile, isDir, getSize, remove, copy, writeFile = write, readFileBytes = read;
import std.path : buildPath, buildNormalizedPath, baseName, dirName, extension;
import std.json;
import std.process : execute, executeShell, Config;
import std.datetime : Clock;
import std.algorithm : sort, canFind;
import std.math : sin, cos, PI, fabs, isFinite;
import std.digest.sha : sha256Of, toHexString;

import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import shm_gvl;
import control_loops;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import scheduler;
import webapp_hmi;
import process_mapper;
import storage.schema_migrate, storage.cartridge_hydrate, storage.snapshot_vault, storage.historian_outbox;
import hmi.widget_spec;
import hmi.peer_shadow_worker : notifyPeerShadowConfigUpdated;
import runtime.blackbox : buildBlackboxDiagnosticsJson, buildBlackboxRecentFaultsSummaryJson;
import runtime.axis_supervisor : ensureAxisConfigTableOnDb, hydrateAxisSupervisorFromDb;
import runtime.equipment_bundles : ensureEquipmentBundlesTableOnDb, hydrateEquipmentBundlesFromDb;
import runtime.patchbay : loadPatchbaySheetsFromDb, savePatchbaySheetsOnDb;
import runtime.control_plane : ensureControlPlaneTablesOnDb, hydrateControlPlaneFromDb;
import runtime.job_queue : ensureQueueTablesOnDb, ensureQueueGlobalsInShm, syncQueueStateToShm;
import net.http_core;
import net.auth_rbac;
import net.routes_hmi_webapp;
import net.routes_studio;
import net.routes_hal_mesh;
import net.routes_devices_db;
import net.routes_fleet;

__gshared bool g_fleet_heartbeat_started = false;

enum string MECH_CARTRIDGE_REDACTED_SECRET = "***REDACTED***";

private string canonicalJsonString(const JSONValue v) {
    final switch (v.type) {
        case JSONType.null_:    return "null";
        case JSONType.true_:    return "true";
        case JSONType.false_:   return "false";
        case JSONType.integer:  return to!string(v.integer);
        case JSONType.uinteger: return to!string(v.uinteger);
        case JSONType.float_:   return isFinite(v.floating) ? format("%.9g", v.floating) : "0";
        case JSONType.string:   return JSONValue(v.str).toString();
        case JSONType.array: {
            string[] items;
            items.reserve(v.array.length);
            foreach (ref el; v.array) items ~= canonicalJsonString(el);
            return "[" ~ items.join(",") ~ "]";
        }
        case JSONType.object: {
            string[] keys = v.object.keys;
            sort(keys);
            string[] kv;
            kv.reserve(keys.length);
            foreach (k; keys) {
                kv ~= JSONValue(k).toString() ~ ":" ~ canonicalJsonString(v.object[k]);
            }
            return "{" ~ kv.join(",") ~ "}";
        }
    }
}

private bool isVolatileOrSecretCartridgeCol(string tableName, string colLower, int sqliteColType) pure nothrow @nogc {
    if (colLower == "id" && sqliteColType == SQLITE_INTEGER && tableName != "sys_gps_config") return true;
    if (colLower == "updated_at" || colLower == "updated_ms" || colLower == "created_at" || colLower == "timestamp" ||
        colLower == "db_password" || colLower == "api_key" || colLower == "api_token" || colLower == "hmac_secret_hex" ||
        colLower == "last_status" || colLower == "last_error" || colLower == "last_latency_ms" ||
        colLower == "total_inserted" || colLower == "spooled_count" || colLower == "last_raw_frame" ||
        colLower == "last_frame_ts" || colLower == "last_output" || colLower == "so_path" ||
        colLower == "so_size_bytes" || colLower == "latency_us" || colLower == "compiler_output" ||
        colLower == "last_triggered" || colLower == "trigger_count" || colLower == "last_event" ||
        colLower == "inside_state" || colLower == "last_pv" || colLower == "last_sp" ||
        colLower == "elapsed_sec" || colLower == "run_state" || colLower == "request_count" ||
        colLower == "last_client_ip" || colLower == "compiled_blob" || colLower == "compiled_sig") {
        return true;
    }
    if (tableName == "hal_io_points" && (colLower == "state" || colLower == "analog_value")) return true;
    if (tableName == "sys_packages" && colLower == "status") return true;
    if (tableName == "sys_cpp_packages" && colLower == "status") return true;
    if (tableName == "sys_processes" && colLower == "state") return true;
    if (tableName == "sys_devices" && colLower == "physical_endpoint_ip") return true;
    return false;
}

private void appendTableDigestLocked(sqlite3* db, ref string summary, string tagPrefix, string tableName, string orderBySql) {
    if (db is null) return;
    sqlite3_stmt* st = null;
    string sql = "SELECT * FROM " ~ tableName ~ " ORDER BY " ~ orderBySql ~ ";";
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) return;
    scope(exit) sqlite3_finalize(st);
    int colCnt = sqlite3_column_count(st);
    string[] colNames;
    colNames.length = colCnt;
    for (int c = 0; c < colCnt; ++c) {
        auto cp = sqlite3_column_name(st, c);
        colNames[c] = cp !is null ? cast(string)fromStringz(cp).idup.toLower() : format("c%d", c);
    }
    string[] rowDigests;
    while (sqlite3_step(st) == SQLITE_ROW) {
        string rowBuf = "";
        for (int c = 0; c < colCnt; ++c) {
            int ct = sqlite3_column_type(st, c);
            string cn = colNames[c];
            if (isVolatileOrSecretCartridgeCol(tableName, cn, ct)) continue;
            rowBuf ~= cn ~ "=";
            if (ct == SQLITE_INTEGER) {
                rowBuf ~= to!string(sqlite3_column_int64(st, c));
            } else if (ct == SQLITE_FLOAT) {
                double dv = sqlite3_column_double(st, c);
                rowBuf ~= isFinite(dv) ? format("%.9g", dv) : "0";
            } else if (ct == SQLITE_NULL) {
                rowBuf ~= "null";
            } else {
                string txt = colText(st, c);
                if (((tableName == "equipment_bundles" && (cn == "pins_json" || cn == "params_json")) ||
                     (tableName == "patchbay_nodes" && cn == "meta_json")) && txt.length > 0) {
                    try { txt = canonicalJsonString(parseJSON(txt)); } catch (Exception) {}
                }
                rowBuf ~= txt;
            }
            rowBuf ~= "|";
        }
        rowDigests ~= rowBuf;
    }
    sort(rowDigests);
    foreach (rd; rowDigests) {
        summary ~= tagPrefix ~ ":" ~ rd ~ ";";
    }
}

string buildCartridgeCanonicalSummary() {
    flushDirtyRuntimeToSqlite();
    string summary = "cart_v2|hal:" ~ getHalTargetProfile() ~ "|";
    string[string] famDescMap;
        if (g_mech_shm !is null) {
            string[] globEntries;
            synchronized (g_gvl_mutex) {
                auto rwm = ensureGlobalMetaRwMutex();
                if (rwm !is null) rwm.reader.lock();
                scope(exit) if (rwm !is null) rwm.reader.unlock();
                uint count = g_mech_shm.header.num_globals;
                if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                for (uint i = 0; i < count; i++) {
                    string nm = g_global_meta[i].name;
                    string nmLow = nm.toLower();
                    if (nm.length == 0 || nmLow.startsWith("sys_") || nmLow.startsWith("gps_") || nmLow == "loop_ticks") continue;
                    string fam = normalizeFamilyStr(g_global_meta[i].family);
                    if (fam == "MOTION" && nm.indexOf(".") < 0) continue;
                    if (fam == "QUEUE" || fam == "AXIS" || fam == "MOTION" || fam == "FSM" || fam == "CYL" || fam == "MOVER" || fam == "LOOP") continue;
                    if (fam.length > 0 && fam != "GENERAL" && fam !in famDescMap) {
                        famDescMap[fam] = "";
                    }
                    string vt = g_global_meta[i].var_type_str;
                    string initVal = g_global_meta[i].initial_value;
                    if (isSecretGlobal(nm, vt, initVal) && initVal.strip().length > 0) {
                        initVal = MECH_CARTRIDGE_REDACTED_SECRET;
                    }
                    globEntries ~= fam ~ "." ~ nm ~ ":" ~ vt ~ ":"
                        ~ normalizeAccessScope(g_global_meta[i].access_scope) ~ ":"
                        ~ normalizeWriterOwnerStr(g_global_meta[i].writer_owner) ~ ":"
                        ~ normalizeGlobalBobExposure(g_global_meta[i].bob_exposure) ~ ":"
                        ~ to!string(clampGlobalBobMinTier(g_global_meta[i].bob_min_tier)) ~ ":"
                        ~ (g_mech_shm.globals[i].persistent ? "1" : "0") ~ ":" ~ initVal;
                }
            }
            sort(globEntries);
            foreach (ge; globEntries) summary ~= "gv:" ~ ge ~ ";";
        }
        synchronized (g_block_mutex) {
            foreach (ref b; g_blocks) {
                string bFam = normalizeFamilyStr(b.family);
                if (bFam.length > 0 && bFam != "GENERAL" && bFam != "AXIS" && bFam != "MOTION" && bFam != "QUEUE" && bFam != "FSM" && bFam != "CYL" && bFam != "MOVER" && bFam != "LOOP" && bFam !in famDescMap) {
                    famDescMap[bFam] = "";
                }
            }
            foreach (ref f; g_families) {
                string fn = normalizeFamilyStr(f.name);
                if (fn.length == 0 || fn == "GENERAL" || fn == "AXIS" || fn == "MOTION" || fn == "QUEUE" || fn == "FSM" || fn == "CYL" || fn == "MOVER" || fn == "LOOP") continue;
                if (f.description.length > 0 || fn !in famDescMap) {
                    famDescMap[fn] = f.description;
                }
            }
            string[] famEntries;
            foreach (fn, fd; famDescMap) {
                famEntries ~= fn ~ ":" ~ fd;
            }
            sort(famEntries);
            foreach (fe; famEntries) summary ~= "fam:" ~ fe ~ ";";

            string[] blkEntries;
            foreach (ref b; g_blocks) {
                blkEntries ~= b.name.toLower() ~ ":" ~ normalizeBlockType(b.block_type) ~ ":"
                    ~ normalizeFamilyStr(b.family) ~ ":" ~ to!string(b.current_rev) ~ ":"
                    ~ (b.allow_remote_rpc ? "rpc1" : "rpc0") ~ ":"
                    ~ normalizeBlockBobExposure(b.bob_exposure) ~ ":"
                    ~ to!string(clampBlockBobMinTier(b.bob_min_tier)) ~ ":"
                    ~ (b.bob_require_confirm ? "cfm1" : "cfm0") ~ ":"
                    ~ b.bob_spoken_alias ~ ":"
                    ~ b.task_name.strip().toUpper() ~ ":"
                    ~ to!string(b.task_order) ~ ":" ~ (b.enabled ? "1" : "0") ~ ":"
                    ~ toHexString(sha256Of(b.code)).idup[0 .. 16];
            }
            sort(blkEntries);
            foreach (be; blkEntries) summary ~= "blk:" ~ be ~ ";";
        }
        synchronized (g_task_mutex) {
            string[] tskEntries;
            foreach (ref t; g_tasks) {
                tskEntries ~= t.task_name.strip().toUpper() ~ ":" ~ format("%.9g", t.interval_ms) ~ ":"
                    ~ (t.enabled ? "1" : "0") ~ ":" ~ to!string(t.priority) ~ ":" ~ t.owned_families;
            }
            sort(tskEntries);
            foreach (te; tskEntries) summary ~= "tsk:" ~ te ~ ";";
        }
        synchronized (g_hmi_mutex) {
            JSONValue hClean = (g_hmi_cfg.type == JSONType.object && g_hmi_cfg.object.length > 0)
                ? parseJSON(g_hmi_cfg.toString())
                : parseJSON(defaultHmiConfigJsonStr());
            normalizeHmiConfig(hClean);
            hClean["layout_cleared"] = JSONValue(jBool(hClean, "layout_cleared", false));
            if ("updated_at" in hClean.object) hClean.object.remove("updated_at");
            summary ~= "hmi:" ~ toHexString(sha256Of(canonicalJsonString(hClean))).idup ~ ";";
        }
        synchronized (g_hal_mutex) {
            string[] ioEntries;
            foreach (ref p; g_io_points) {
                ioEntries ~= p.point ~ ":" ~ p.direction ~ ":" ~ p.io_type ~ ":" ~ p.driver_mode ~ ":"
                    ~ p.mirror_global ~ ":" ~ p.watchdog_global ~ ":" ~ p.fail_safe_mode ~ ":"
                    ~ to!string(p.bcm_pin) ~ ":" ~ to!string(p.active_low) ~ ":" ~ p.target_block ~ ":"
                    ~ p.target_hal_driver ~ ":" ~ p.target_hal_fn ~ ":" ~ p.target_device ~ ":"
                    ~ p.on_payload ~ ":" ~ p.off_payload ~ ":" ~ p.hw_address ~ ":" ~ p.unit ~ ":" ~ p.description;
            }
            sort(ioEntries);
            foreach (ie; ioEntries) summary ~= "hio:" ~ ie ~ ";";

            string[] hpEntries;
            foreach (ref hp; g_hal_primitives) {
                hpEntries ~= hp.name ~ ":" ~ hp.lang ~ ":" ~ hp.hw_target ~ ":" ~ hp.signature ~ ":"
                    ~ toHexString(sha256Of(hp.code)).idup[0 .. 16] ~ ":" ~ hp.description;
            }
            sort(hpEntries);
            foreach (he; hpEntries) summary ~= "hp:" ~ he ~ ";";

            string[] alEntries;
            foreach (ref al; g_allocations) {
                alEntries ~= al.identifier ~ ":" ~ al.resource_type ~ ":" ~ al.assigned_role ~ ":" ~ al.notes;
            }
            sort(alEntries);
            foreach (ae; alEntries) summary ~= "al:" ~ ae ~ ";";
        }
        if (g_db_mutex !is null) {
            synchronized (g_db_mutex) {
                if (g_db !is null) {
                    ensureAxisConfigTableOnDb(g_db);
                    ensureEquipmentBundlesTableOnDb(g_db);
                    ensureQueueTablesOnDb(g_db);
                    ensureControlPlaneTablesOnDb(g_db);
                    appendTableDigestLocked(g_db, summary, "ax",  "axis_config",        "name ASC");
                    appendTableDigestLocked(g_db, summary, "eb",  "equipment_bundles",  "bundle_name ASC");
                    appendTableDigestLocked(g_db, summary, "il",  "safety_interlocks",  "sort_order ASC, name ASC");
                    appendTableDigestLocked(g_db, summary, "fm",  "fsm_machines",       "name ASC");
                    appendTableDigestLocked(g_db, summary, "fs",  "fsm_states",         "machine_name ASC, state_id ASC, state_name ASC");
                    appendTableDigestLocked(g_db, summary, "ft",  "fsm_transitions",    "machine_name ASC, from_state ASC, priority ASC, to_state ASC");
                    appendTableDigestLocked(g_db, summary, "pb",  "patchbay_nodes",     "node_id ASC");
                    {
                        string[] pbSheets = loadPatchbaySheetsFromDb(g_db);
                        if (!(pbSheets.length == 1 && pbSheets[0] == "Main Sheet") && pbSheets.length > 0) {
                            summary ~= "pbs:" ~ toHexString(sha256Of(pbSheets.join("\x1f"))).idup.toLower() ~ ";";
                        }
                    }
                    appendTableDigestLocked(g_db, summary, "jq",  "job_queue",          "seq_order ASC, part_name ASC");
                    appendTableDigestLocked(g_db, summary, "qp",  "job_queue_presets",  "job_code ASC");
                    appendTableDigestLocked(g_db, summary, "hc",  "hal_channels",       "alias_name ASC, chan_index ASC");
                    appendTableDigestLocked(g_db, summary, "mm",  "mech_mini_devices",  "uid_hex ASC");
                    appendTableDigestLocked(g_db, summary, "ml",  "mechlink_nodes",     "slot_num ASC, uid_hex ASC");
                    appendTableDigestLocked(g_db, summary, "nr",  "nic_roles",          "ifname ASC");
                    appendTableDigestLocked(g_db, summary, "shp", "sys_hal_ports",      "port_id ASC");
                    appendTableDigestLocked(g_db, summary, "shf", "sys_hal_profiles",   "id ASC");
                    appendTableDigestLocked(g_db, summary, "dev", "sys_devices",        "name ASC");
                    appendTableDigestLocked(g_db, summary, "pkg", "sys_packages",       "module_name ASC");
                    appendTableDigestLocked(g_db, summary, "cpp", "sys_cpp_packages",   "name ASC");
                    appendTableDigestLocked(g_db, summary, "ctl", "sys_controllers",    "card_id ASC");
                    appendTableDigestLocked(g_db, summary, "wt",  "sys_watchers",       "name ASC");
                    appendTableDigestLocked(g_db, summary, "prc", "sys_processes",      "process_id ASC");
                    appendTableDigestLocked(g_db, summary, "wa",  "sys_webapps",        "app_id ASC");
                    appendTableDigestLocked(g_db, summary, "df",  "sys_dataframes",     "name ASC");
                    appendTableDigestLocked(g_db, summary, "aim", "sys_ai_models",      "name ASC");
                    appendTableDigestLocked(g_db, summary, "ifm", "sys_iforest_models", "df_name ASC");
                    appendTableDigestLocked(g_db, summary, "gps", "sys_gps_config",     "id ASC");
                    appendTableDigestLocked(g_db, summary, "geo", "sys_geofences",      "name ASC");
                    appendTableDigestLocked(g_db, summary, "nt",  "sys_notes",          "scope ASC, target_name ASC, content ASC");
                }
            }
        }
        return summary;
}

string computeCartridgeSha256() {
    try {
        string summary = buildCartridgeCanonicalSummary();
        return toHexString(sha256Of(summary)).idup.toLower();
    } catch (Throwable) {
        return "0000000000000000000000000000000000000000000000000000000000000000";
    }
}

JSONValue buildFleetStatusJson() {
    if (g_local_api_token.length == 0 || g_node_uuid.length == 0) {
        synchronized (g_db_mutex) {
            ensureLocalApiToken(g_db);
            ensureNodeFleetIdentity(g_db);
        }
    }
    if (g_cached_git_hash == "HEAD" || g_cached_git_hash.length == 0) {
        refreshGitInfoCache();
    }

    long blocksCount = 0;
    long faultedBlocksCount = 0;
    JSONValue[] exposedBlocksArr;
    synchronized (g_block_mutex) {
        blocksCount = cast(long)g_blocks.length;
        foreach (ref b; g_blocks) {
            if (b.faulted) faultedBlocksCount++;
            if (b.allow_remote_rpc) {
                JSONValue eb = parseJSON("{}");
                eb["name"] = JSONValue(b.name);
                eb["family"] = JSONValue(b.family.length ? b.family : "GENERAL");
                eb["params_spec"] = JSONValue(b.params_spec);
                eb["description"] = JSONValue(b.description);
                eb["faulted"] = JSONValue(b.faulted);
                exposedBlocksArr ~= eb;
            }
        }
    }

    long globalsCount = 0;
    JSONValue[] exposedGlobalsArr;
    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            auto rwm = ensureGlobalMetaRwMutex();
            if (rwm !is null) rwm.reader.lock();
            scope(exit) if (rwm !is null) rwm.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            char[240] sbuf;
            for (uint i = 0; i < count; i++) {
                string gnm = g_global_meta[i].name.strip();
                if (gnm.length == 0) continue;
                globalsCount++;
                string asc = normalizeAccessScope(g_global_meta[i].access_scope);
                if (asc == "read_only" || asc == "read_write") {
                    auto slot = &g_mech_shm.globals[i];
                    string vt = g_global_meta[i].var_type_str;
                    string fam = normalizeFamilyStr(g_global_meta[i].family);
                    double snapNum = 0.0;
                    long snapInt = 0;
                    shmReadSlotSnapshot(slot, snapNum, snapInt, sbuf);
                    string sVal = fromStringz(sbuf.ptr).idup;
                    JSONValue eg = parseJSON("{}");
                    eg["name"] = JSONValue(gnm);
                    eg["family"] = JSONValue(fam);
                    eg["key"] = JSONValue(fam ~ "." ~ gnm);
                    eg["var_type"] = JSONValue(vt);
                    eg["access_scope"] = JSONValue(asc);
                    eg["value"] = JSONValue(sVal);
                    if (vt == "float") eg["live_value"] = JSONValue(isFinite(snapNum) ? snapNum : 0.0);
                    else if (vt == "int") eg["live_value"] = JSONValue(snapInt);
                    else if (vt == "bool") eg["live_value"] = JSONValue(snapInt != 0);
                    else eg["live_value"] = JSONValue(sVal);
                    eg["description"] = JSONValue(g_global_meta[i].description);
                    exposedGlobalsArr ~= eg;
                }
            }
        }
    }

    JSONValue[] mapperLinksArr;
    string selfHostName = getHostNameStr();
    ensureProcessMapperMutex();
    synchronized (g_proc_mutex) {
        foreach (ref proc; g_processes) {
            foreach (ref stp; proc.steps) {
                string cmd = stp.rpc_command.strip();
                string cond = stp.condition_expr.strip();
                if (cmd.toLower().startsWith("peer:")) {
                    string rem = cmd[5 .. $].strip();
                    auto cIdx = rem.indexOf(":");
                    if (cIdx > 0) {
                        string tNode = rem[0 .. cIdx].strip();
                        string tRest = rem[cIdx + 1 .. $].strip();
                        JSONValue ml = parseJSON("{}");
                        ml["source_node"] = JSONValue(selfHostName);
                        ml["source_tag"] = JSONValue(proc.process_id ~ ".step_" ~ to!string(stp.step_num));
                        ml["target_node"] = JSONValue(tNode);
                        if (tRest.indexOf("=") > 0 && tRest.indexOf("(") < 0) {
                            ml["target_global"] = JSONValue(tRest[0 .. tRest.indexOf("=")].strip());
                            ml["target_block"] = JSONValue("");
                        } else {
                            auto pIdx = tRest.indexOf("(");
                            ml["target_global"] = JSONValue("");
                            ml["target_block"] = JSONValue(pIdx > 0 ? tRest[0 .. pIdx].strip() : tRest);
                        }
                        mapperLinksArr ~= ml;
                    }
                }
                if (cond.toLower().startsWith("peer:")) {
                    string rem = cond[5 .. $].strip();
                    auto cIdx = rem.indexOf(":");
                    if (cIdx > 0) {
                        string tNode = rem[0 .. cIdx].strip();
                        string tRest = rem[cIdx + 1 .. $].strip();
                        JSONValue ml = parseJSON("{}");
                        ml["source_node"] = JSONValue(tNode);
                        ml["source_tag"] = JSONValue(tRest);
                        ml["target_node"] = JSONValue(selfHostName);
                        ml["target_global"] = JSONValue(proc.process_id ~ ".step_" ~ to!string(stp.step_num));
                        ml["target_block"] = JSONValue("");
                        mapperLinksArr ~= ml;
                    }
                }
            }
        }
    }
    synchronized (g_hmi_mutex) {
        if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
            foreach (w; g_hmi_cfg["widgets"].array) {
                if (w.type != JSONType.object) continue;
                string wid = jStr(w, "id");
                foreach (gk; ["bind_global", "write_global", "watch_global"]) {
                    string gv = jStr(w, gk).strip();
                    if (gv.toLower().startsWith("peer:")) {
                        string rem = gv[5 .. $].strip();
                        auto cIdx = rem.indexOf(":");
                        if (cIdx > 0) {
                            JSONValue ml = parseJSON("{}");
                            ml["source_node"] = JSONValue(selfHostName);
                            ml["source_tag"] = JSONValue("hmi." ~ wid);
                            ml["target_node"] = JSONValue(rem[0 .. cIdx].strip());
                            ml["target_global"] = JSONValue(rem[cIdx + 1 .. $].strip());
                            ml["target_block"] = JSONValue("");
                            mapperLinksArr ~= ml;
                        }
                    }
                }
                foreach (bk; ["target_block", "on_target_block", "off_target_block"]) {
                    string bv = jStr(w, bk).strip();
                    if (bv.toLower().startsWith("peer:")) {
                        string rem = bv[5 .. $].strip();
                        auto cIdx = rem.indexOf(":");
                        if (cIdx > 0) {
                            JSONValue ml = parseJSON("{}");
                            ml["source_node"] = JSONValue(selfHostName);
                            ml["source_tag"] = JSONValue("hmi." ~ wid);
                            ml["target_node"] = JSONValue(rem[0 .. cIdx].strip());
                            ml["target_global"] = JSONValue("");
                            ml["target_block"] = JSONValue(rem[cIdx + 1 .. $].strip());
                            mapperLinksArr ~= ml;
                        }
                    }
                }
            }
        }
    }

    double totalScanMs = 0.0;
    synchronized (g_task_mutex) {
        foreach (ref t; g_tasks) {
            if (t.enabled && t.last_cycle_ms > 0.0) {
                totalScanMs += t.last_cycle_ms;
            }
        }
    }
    long scanTimeUs = cast(long)(totalScanMs * 1000.0 + 0.5);
    long wgPortNum = 51820;
    try { wgPortNum = to!long(g_wg_listen_port.strip()); } catch (Exception) {}

    JSONValue r = parseJSON("{}");
    r["ok"] = JSONValue(true);
    r["node_uuid"] = JSONValue(g_node_uuid);
    r["hostname"] = JSONValue(selfHostName);
    r["hal_profile"] = JSONValue(getHalTargetProfile());
    r["fleet_role"] = JSONValue(g_fleet_role.length ? g_fleet_role : "edge_node");
    r["git_commit"] = JSONValue(MECH_GIT_COMMIT);
    r["build_utc"] = JSONValue(MECH_BUILD_UTC);
    r["cartridge_sha256"] = JSONValue(computeCartridgeSha256());
    r["plc_running"] = JSONValue(g_cyclic_enabled && !g_safe_mode);
    r["loop_ticks"] = JSONValue(cast(long)g_tick_count);
    r["scan_time_us"] = JSONValue(scanTimeUs);
    r["blocks_count"] = JSONValue(blocksCount);
    r["faulted_blocks_count"] = JSONValue(faultedBlocksCount);
    long devCount = 0;
    ensureDevicesMutex();
    synchronized (g_devices_mutex) { devCount = cast(long)g_devices.length; }
    r["globals_count"] = JSONValue(globalsCount);
    r["devices_count"] = JSONValue(devCount);
    r["uptime_sec"] = JSONValue(getServiceUptimeMs() / 1000);
    r["manager_enrolled"] = JSONValue(g_manager_url.strip().length > 0);
    r["manager_url"] = JSONValue(g_manager_url);
    r["wg_public_key"] = JSONValue(g_wg_public_key);
    r["wg_ip"] = JSONValue(g_wg_ip);
    r["wg_listen_port"] = JSONValue(wgPortNum);
    r["wg_enabled"] = JSONValue(g_wg_enabled);
    r["nic_roles"] = enumeratePhysicalNicsJson();
    r["exposed_globals"] = JSONValue(exposedGlobalsArr);
    r["exposed_blocks"] = JSONValue(exposedBlocksArr);
    r["mapper_links"] = JSONValue(mapperLinksArr);
    r["blackbox_recent_faults"] = buildBlackboxRecentFaultsSummaryJson(16);
    return r;
}

JSONValue exportFleetSnapshotJson(bool includeSecrets = false) {
    flushDirtyRuntimeToSqlite();
    if (g_local_api_token.length == 0 || g_node_uuid.length == 0) {
        synchronized (g_db_mutex) {
            ensureLocalApiToken(g_db);
            ensureNodeFleetIdentity(g_db);
        }
    }
    if (g_cached_git_hash == "HEAD" || g_cached_git_hash.length == 0) {
        refreshGitInfoCache();
    }

    JSONValue dummyTele;
    JSONValue globalsArr = buildGlobalsArrayAndTelemetry(dummyTele);

    JSONValue[] blocksArr;
    JSONValue[] familiesArr;
    synchronized (g_block_mutex) {
        foreach (ref f; g_families) {
            JSONValue fj = parseJSON("{}");
            fj["name"] = JSONValue(f.name);
            fj["description"] = JSONValue(f.description);
            familiesArr ~= fj;
        }
        foreach (ref b; g_blocks) {
            blocksArr ~= buildBlockJson(b);
        }
    }

    JSONValue[] tasksArr;
    synchronized (g_task_mutex) {
        foreach (ref t; g_tasks) {
            tasksArr ~= buildTaskJson(t);
        }
    }

    JSONValue hmiSnap;
    synchronized (g_hmi_mutex) {
        if (g_hmi_cfg.type != JSONType.object) {
            g_hmi_cfg = parseJSON(defaultHmiConfigJsonStr());
        }
        normalizeHmiConfig(g_hmi_cfg);
        hmiSnap = parseJSON(g_hmi_cfg.toString());
    }

    JSONValue mapperFlows = buildProcessesArrayJson();

    JSONValue[] halArr;
    JSONValue[] allocArr;
    synchronized (g_hal_mutex) {
        foreach (ref hp; g_hal_primitives) {
            JSONValue hj = parseJSON("{}");
            hj["name"] = JSONValue(hp.name);
            hj["lang"] = JSONValue(hp.lang);
            hj["hw_target"] = JSONValue(hp.hw_target);
            hj["signature"] = JSONValue(hp.signature);
            hj["code"] = JSONValue(hp.code);
            hj["description"] = JSONValue(hp.description);
            halArr ~= hj;
        }
        foreach (ref al; g_allocations) {
            JSONValue aj = parseJSON("{}");
            aj["id"] = JSONValue(al.id);
            aj["resource_type"] = JSONValue(al.resource_type);
            aj["identifier"] = JSONValue(al.identifier);
            aj["assigned_role"] = JSONValue(al.assigned_role);
            aj["notes"] = JSONValue(al.notes);
            allocArr ~= aj;
        }
    }

    JSONValue halConfig = parseJSON("{}");
    halConfig["hal_profile"] = JSONValue(getHalTargetProfile());
    halConfig["hal_target_profile"] = JSONValue(getHalTargetProfile());
    halConfig["hal_initialized"] = JSONValue(g_hal_initialized && getHalTargetProfile() != "NONE");
    halConfig["hal_io"] = buildHalIoJson();
    halConfig["hal_primitives"] = JSONValue(halArr);
    halConfig["allocations"] = JSONValue(allocArr);

    JSONValue mechMiniDevicesArr = parseJSON("[]");
    JSONValue mechLinkNodesArr   = parseJSON("[]");
    JSONValue halChannelsArr     = parseJSON("[]");
    JSONValue nicRolesArr        = parseJSON("[]");
    JSONValue sysDevicesArr      = parseJSON("[]");
    JSONValue sysHalPortsArr     = parseJSON("[]");
    JSONValue sysCppPackagesArr  = parseJSON("[]");
    JSONValue controllersArr     = parseJSON("[]");
    JSONValue watchersArr        = parseJSON("[]");
    JSONValue dataframesArr      = parseJSON("[]");
    JSONValue queuePresetsArr    = parseJSON("[]");
    JSONValue jobQueueArr        = parseJSON("[]");
    JSONValue axisConfigArr      = parseJSON("[]");
    JSONValue equipmentBundlesArr = parseJSON("[]");
    JSONValue patchbayNodesArr   = parseJSON("[]");
    JSONValue patchbaySheetsArr  = parseJSON("[\"Main Sheet\"]");
    JSONValue webappsArr         = parseJSON("[]");
    JSONValue safetyInterlocksArr = parseJSON("[]");
    JSONValue fsmMachinesArr      = parseJSON("[]");
    JSONValue fsmStatesArr        = parseJSON("[]");
    JSONValue fsmTransitionsArr   = parseJSON("[]");
    JSONValue sysPackagesArr      = parseJSON("[]");
    JSONValue sysHalProfilesArr   = parseJSON("[]");
    JSONValue sysAiModelsArr      = parseJSON("[]");
    JSONValue sysIforestModelsArr = parseJSON("[]");
    JSONValue sysGpsConfigArr     = parseJSON("[]");
    JSONValue sysGeofencesArr     = parseJSON("[]");
    JSONValue sysNotesArr         = parseJSON("[]");

    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureAxisConfigTableOnDb(g_db);
            ensureEquipmentBundlesTableOnDb(g_db);
            ensureQueueTablesOnDb(g_db);
            ensureControlPlaneTablesOnDb(g_db);
            mechMiniDevicesArr  = exportSqliteTableRowsLocked(g_db, "mech_mini_devices");
            mechLinkNodesArr    = exportSqliteTableRowsLocked(g_db, "mechlink_nodes");
            halChannelsArr      = exportSqliteTableRowsLocked(g_db, "hal_channels");
            nicRolesArr         = exportSqliteTableRowsLocked(g_db, "nic_roles");
            sysDevicesArr       = exportSqliteTableRowsLocked(g_db, "sys_devices");
            sysHalPortsArr      = exportSqliteTableRowsLocked(g_db, "sys_hal_ports");
            sysCppPackagesArr   = exportSqliteTableRowsLocked(g_db, "sys_cpp_packages");
            controllersArr      = exportSqliteTableRowsLocked(g_db, "sys_controllers");
            watchersArr         = exportSqliteTableRowsLocked(g_db, "sys_watchers");
            dataframesArr       = exportSqliteTableRowsLocked(g_db, "sys_dataframes");
            queuePresetsArr     = exportSqliteTableRowsLocked(g_db, "job_queue_presets");
            jobQueueArr         = exportSqliteTableRowsLocked(g_db, "job_queue");
            axisConfigArr       = exportSqliteTableRowsLocked(g_db, "axis_config");
            equipmentBundlesArr = exportSqliteTableRowsLocked(g_db, "equipment_bundles");
            patchbayNodesArr    = exportSqliteTableRowsLocked(g_db, "patchbay_nodes");
            {
                JSONValue[] shJv;
                foreach (sh; loadPatchbaySheetsFromDb(g_db)) shJv ~= JSONValue(sh);
                patchbaySheetsArr = JSONValue(shJv);
            }
            webappsArr          = exportSqliteTableRowsLocked(g_db, "sys_webapps");
            safetyInterlocksArr = exportSqliteTableRowsLocked(g_db, "safety_interlocks");
            fsmMachinesArr      = exportSqliteTableRowsLocked(g_db, "fsm_machines");
            fsmStatesArr        = exportSqliteTableRowsLocked(g_db, "fsm_states");
            fsmTransitionsArr   = exportSqliteTableRowsLocked(g_db, "fsm_transitions");
            sysPackagesArr      = exportSqliteTableRowsLocked(g_db, "sys_packages");
            sysHalProfilesArr   = exportSqliteTableRowsLocked(g_db, "sys_hal_profiles");
            sysAiModelsArr      = exportSqliteTableRowsLocked(g_db, "sys_ai_models");
            sysIforestModelsArr = exportSqliteTableRowsLocked(g_db, "sys_iforest_models");
            sysGpsConfigArr     = exportSqliteTableRowsLocked(g_db, "sys_gps_config");
            sysGeofencesArr     = exportSqliteTableRowsLocked(g_db, "sys_geofences");
            sysNotesArr         = exportSqliteTableRowsLocked(g_db, "sys_notes");
        }
    }

    if (!includeSecrets) {
        if (sysDevicesArr.type == JSONType.array) {
            JSONValue[] redactedDevs;
            foreach (dRow; sysDevicesArr.array) {
                if (dRow.type == JSONType.object) {
                    JSONValue cp = parseJSON(dRow.toString());
                    foreach (sk; ["db_password", "api_key", "api_token"]) {
                        if (sk in cp.object && jStr(cp, sk).strip().length > 0) {
                            cp[sk] = JSONValue(MECH_CARTRIDGE_REDACTED_SECRET);
                        }
                    }
                    redactedDevs ~= cp;
                } else {
                    redactedDevs ~= dRow;
                }
            }
            sysDevicesArr = JSONValue(redactedDevs);
        }
        if (sysAiModelsArr.type == JSONType.array) {
            JSONValue[] redactedAi;
            foreach (aRow; sysAiModelsArr.array) {
                if (aRow.type == JSONType.object) {
                    JSONValue cp = parseJSON(aRow.toString());
                    if ("api_key" in cp.object && jStr(cp, "api_key").strip().length > 0) {
                        cp["api_key"] = JSONValue(MECH_CARTRIDGE_REDACTED_SECRET);
                    }
                    redactedAi ~= cp;
                } else {
                    redactedAi ~= aRow;
                }
            }
            sysAiModelsArr = JSONValue(redactedAi);
        }
    }

    JSONValue snap = parseJSON("{}");
    snap["ok"] = JSONValue(true);
    snap["format"] = JSONValue("MECH_STUDIO_CARTRIDGE_SNAPSHOT_V2");
    snap["node_uuid"] = JSONValue(g_node_uuid);
    snap["hostname"] = JSONValue(getHostNameStr());
    snap["fleet_role"] = JSONValue(g_fleet_role.length ? g_fleet_role : "edge_node");
    snap["git_commit"] = JSONValue(g_cached_git_hash);
    snap["cartridge_sha256"] = JSONValue(computeCartridgeSha256());
    snap["timestamp"] = JSONValue(nowTimeStr());
    snap["globals"] = globalsArr;
    snap["blocks"] = JSONValue(blocksArr);
    snap["families"] = JSONValue(familiesArr);
    snap["tasks"] = JSONValue(tasksArr);
    JSONValue hmiScreensArr = parseJSON("[]");
    if (hmiSnap.type == JSONType.array) {
        hmiScreensArr = hmiSnap;
    } else if (hmiSnap.type == JSONType.object && hmiSnap.object.length > 0) {
        hmiScreensArr = JSONValue([hmiSnap]);
    }
    snap["hmi_screens"] = hmiScreensArr;
    snap["hmi"] = hmiSnap;
    snap["mapper_flows"] = mapperFlows;
    snap["processes"] = mapperFlows;
    snap["hal_config"] = halConfig;
    snap["mech_mini_devices"] = mechMiniDevicesArr;
    snap["mechlink_nodes"] = mechLinkNodesArr;
    snap["hal_channels"] = halChannelsArr;
    snap["nic_roles"] = nicRolesArr;
    snap["sys_devices"] = sysDevicesArr;
    snap["devices"] = sysDevicesArr;
    snap["sys_hal_ports"] = sysHalPortsArr;
    snap["sys_cpp_packages"] = sysCppPackagesArr;
    snap["sys_controllers"] = controllersArr;
    snap["controllers"] = controllersArr;
    snap["sys_watchers"] = watchersArr;
    snap["watchers"] = watchersArr;
    snap["sys_dataframes"] = dataframesArr;
    snap["dataframes"] = dataframesArr;
    snap["job_queue_presets"] = queuePresetsArr;
    snap["job_queue"] = jobQueueArr;
    snap["axis_config"] = axisConfigArr;
    snap["equipment_bundles"] = equipmentBundlesArr;
    snap["patchbay_nodes"] = patchbayNodesArr;
    snap["patchbay_sheets"] = patchbaySheetsArr;
    snap["sys_webapps"] = webappsArr;
    snap["safety_interlocks"] = safetyInterlocksArr;
    snap["fsm_machines"] = fsmMachinesArr;
    snap["fsm_states"] = fsmStatesArr;
    snap["fsm_transitions"] = fsmTransitionsArr;
    snap["sys_packages"] = sysPackagesArr;
    snap["sys_hal_profiles"] = sysHalProfilesArr;
    snap["sys_ai_models"] = sysAiModelsArr;
    snap["sys_iforest_models"] = sysIforestModelsArr;
    snap["sys_gps_config"] = sysGpsConfigArr;
    snap["sys_geofences"] = sysGeofencesArr;
    snap["sys_notes"] = sysNotesArr;
    snap["secrets_redacted"] = JSONValue(!includeSecrets);
    return snap;
}

private JSONValue exportSqliteTableRowsLocked(sqlite3* db, string tableName) {
    JSONValue[] rows;
    if (db is null || tableName.length == 0) return JSONValue(rows);
    sqlite3_stmt* st = null;
    string sql = "SELECT * FROM " ~ tableName ~ " ORDER BY rowid ASC;";
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
        return JSONValue(rows);
    }
    scope(exit) sqlite3_finalize(st);
    int colCount = sqlite3_column_count(st);
    string[] colNames;
    colNames.length = colCount;
    for (int c = 0; c < colCount; c++) {
        auto cname = sqlite3_column_name(st, c);
        colNames[c] = cname !is null ? cast(string)fromStringz(cname).idup : format("col_%d", c);
    }
    while (sqlite3_step(st) == SQLITE_ROW) {
        JSONValue rj = parseJSON("{}");
        for (int c = 0; c < colCount; c++) {
            string cn = colNames[c];
            int ct = sqlite3_column_type(st, c);
            if (cn == "id" && ct == SQLITE_INTEGER && tableName != "sys_gps_config") continue;
            if (ct == SQLITE_INTEGER) {
                rj[cn] = JSONValue(cast(long)sqlite3_column_int64(st, c));
            } else if (ct == SQLITE_FLOAT) {
                double dv = sqlite3_column_double(st, c);
                rj[cn] = JSONValue(isFinite(dv) ? dv : 0.0);
            } else if (ct == SQLITE_NULL) {
                rj[cn] = JSONValue(null);
            } else {
                rj[cn] = JSONValue(colText(st, c));
            }
        }
        rows ~= rj;
    }
    return JSONValue(rows);
}

private long importSqliteTableRowsLocked(sqlite3* db, string tableName, const(JSONValue)[] rows, bool deleteExisting = true) {
    if (db is null || tableName.length == 0) return 0;
    string[] validCols;
    {
        sqlite3_stmt* ti = null;
        string pSql = "PRAGMA table_info(" ~ tableName ~ ");";
        if (sqlite3_prepare_v2(db, pSql.toStringz(), -1, &ti, null) != SQLITE_OK || ti is null) {
            throw new Exception("PRAGMA table_info(" ~ tableName ~ ") failed");
        }
        scope(exit) sqlite3_finalize(ti);
        while (sqlite3_step(ti) == SQLITE_ROW) {
            string cn = colText(ti, 1).strip();
            string ctypeUp = colText(ti, 2).strip().toUpper();
            if (cn.length == 0) continue;
            if (cn.toLower() == "id" && ctypeUp == "INTEGER" && tableName != "sys_gps_config") continue;
            validCols ~= cn;
        }
    }
    if (deleteExisting) {
        if (!execSqlChecked(db, "DELETE FROM " ~ tableName ~ ";")) {
            throw new Exception("DELETE FROM " ~ tableName ~ " failed");
        }
    }
    long imported = 0;
    foreach (rItem; rows) {
        if (rItem.type != JSONType.object) continue;
        string[] cols;
        string[] placeholders;
        JSONValue[] vals;
        foreach (cn; validCols) {
            if (auto vp = (cn in rItem)) {
                cols ~= cn;
                vals ~= *vp;
                placeholders ~= format("?%d", cast(int)cols.length);
            }
        }
        if (cols.length == 0) continue;
        string insSql = "INSERT OR REPLACE INTO " ~ tableName ~ " (" ~ cols.join(", ") ~ ") VALUES (" ~ placeholders.join(", ") ~ ");";
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
            string em = cast(string)fromStringz(sqlite3_errmsg(db)).idup;
            throw new Exception("prepare " ~ tableName ~ " failed: " ~ em);
        }
        scope(exit) sqlite3_finalize(st);
        for (size_t i = 0; i < vals.length; i++) {
            int idx = cast(int)(i + 1);
            auto v = vals[i];
            if (v.type == JSONType.integer) {
                sqlite3_bind_int64(st, idx, v.integer);
            } else if (v.type == JSONType.uinteger) {
                sqlite3_bind_int64(st, idx, cast(long)v.uinteger);
            } else if (v.type == JSONType.float_) {
                sqlite3_bind_double(st, idx, isFinite(v.floating) ? v.floating : 0.0);
            } else if (v.type == JSONType.true_) {
                sqlite3_bind_int(st, idx, 1);
            } else if (v.type == JSONType.false_) {
                sqlite3_bind_int(st, idx, 0);
            } else if (v.type == JSONType.null_) {
                sqlite3_bind_null(st, idx);
            } else if (v.type == JSONType.string) {
                bindTxtChecked(st, idx, v.str);
            } else {
                bindTxtChecked(st, idx, v.toString());
            }
        }
        stepDoneChecked(db, st, tableName);
        imported++;
    }
    return imported;
}

package void bindTxtChecked(sqlite3_stmt* stmt, int idx, string val) {
    sqlite3_bind_text(stmt, idx, val.length ? val.ptr : "".ptr, cast(int)val.length, SQLITE_TRANSIENT);
}

package void stepDoneChecked(sqlite3* db, sqlite3_stmt* stmt, string ctx) {
    int rc = sqlite3_step(stmt);
    if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
        string em = db !is null ? cast(string)fromStringz(sqlite3_errmsg(db)).idup : "SQLite step error";
        throw new Exception(ctx ~ ": " ~ em);
    }
}

private bool execSqlChecked(sqlite3* db, string sql) {
    if (db is null) return false;
    char* errMsg = null;
    int rc = sqlite3_exec(db, sql.toStringz(), null, null, &errMsg);
    if (errMsg !is null) sqlite3_free(errMsg);
    return rc == SQLITE_OK;
}

package void removeFileQuietly(string p) nothrow {
    try {
        if (p.length > 0 && exists(p)) remove(p);
    } catch (Throwable) {}
}

JSONValue deployFleetSnapshotJson(JSONValue payload, bool defaultPreserveHardware = true) {
    JSONValue snap = ("snapshot" in payload && payload["snapshot"].type == JSONType.object)
        ? payload["snapshot"]
        : payload;

    // Support V1 .mech_cartridge.json table-map archives (e.g. examples/thermostat_demo.mech_cartridge.json)
    if (snap.type == JSONType.object && "tables" in snap && snap["tables"].type == JSONType.object) {
        JSONValue normSnap = parseJSON(snap.toString());
        foreach (string tKey, JSONValue tVal; snap["tables"].object) {
            if (tVal.type != JSONType.object || "rows" !in tVal || tVal["rows"].type != JSONType.array) continue;
            auto rows = tVal["rows"];
            if (tKey == "sys_families" && "families" !in normSnap) {
                normSnap["families"] = rows;
            } else if (tKey == "sys_hmi" && "sys_hmi" !in normSnap && rows.array.length > 0 && rows.array[0].type == JSONType.object) {
                JSONValue hRow = parseJSON(rows.array[0].toString());
                if ("tabs" !in hRow && "tabs_json" in hRow && hRow["tabs_json"].type == JSONType.string) {
                    try { hRow["tabs"] = parseJSON(hRow["tabs_json"].str); } catch (Exception) {}
                }
                if ("widgets" !in hRow && "widgets_json" in hRow && hRow["widgets_json"].type == JSONType.string) {
                    try { hRow["widgets"] = parseJSON(hRow["widgets_json"].str); } catch (Exception) {}
                }
                normSnap["sys_hmi"] = hRow;
            } else if (tKey !in normSnap) {
                normSnap[tKey] = rows;
            }
        }
        if ("hal_config" !in normSnap && ("hal_io_points" in normSnap || "hal_primitives" in normSnap)) {
            JSONValue hc = parseJSON("{}");
            if ("hal_io_points" in normSnap) hc["hal_io"] = normSnap["hal_io_points"];
            if ("hal_primitives" in normSnap) hc["hal_primitives"] = normSnap["hal_primitives"];
            normSnap["hal_config"] = hc;
        }
        snap = normSnap;
    }

    bool preserveHw = defaultPreserveHardware;
    if (payload.type == JSONType.object && "preserve_hardware" in payload) {
        preserveHw = jBool(payload, "preserve_hardware", preserveHw);
    } else if (snap.type == JSONType.object && "preserve_hardware" in snap) {
        preserveHw = jBool(snap, "preserve_hardware", preserveHw);
    }

    flushDirtyRuntimeToSqlite();
    string bakPath = g_active_cartridge_path.length
        ? (g_active_cartridge_path ~ ".bak")
        : buildPath(WORKSPACE_ROOT, "mech_studio.db.bak");
    string bakErr;
    if (!sqliteBackupActiveDbToFile(bakPath, bakErr)) {
        JSONValue err = parseJSON("{}");
        err["ok"] = JSONValue(false);
        err["error"] = JSONValue("Pre-deploy SQLite online backup failed: " ~ bakErr);
        return err;
    }

    quiesceAllTaskThreads();

    long globalsImported = 0;
    long blocksImported = 0;
    long tasksImported = 0;
    long flowsImported = 0;
    long mechMiniImported = 0;
    long mechLinkImported = 0;
    long halChannelsImported = 0;
    long halIoPointsImported = 0;
    long halPrimitivesImported = 0;
    long allocationsImported = 0;
    long nicRolesImported = 0;
    long sysDevicesImported = 0;
    long sysHalPortsImported = 0;
    long sysCppPackagesImported = 0;
    long controllersImported = 0;
    long watchersImported = 0;
    long dataframesImported = 0;
    long queuePresetsImported = 0;
    long jobQueueImported = 0;
    long axisConfigImported = 0;
    long equipmentBundlesImported = 0;
    long patchbayNodesImported = 0;
    long webappsImported = 0;
    long safetyInterlocksImported = 0;
    long fsmMachinesImported = 0;
    long fsmStatesImported = 0;
    long fsmTransitionsImported = 0;
    bool hmiImported = false;

    string tsNow = nowTimeStr();
    bool txFailed = false;
    string txErrMsg = "";

    synchronized (g_db_mutex) {
        if (g_db is null) {
            JSONValue err = parseJSON(`{"ok":false,"error":"SQLite cartridge database is not open"}`);
            return err;
        }
        ensureAxisConfigTableOnDb(g_db);
        ensureEquipmentBundlesTableOnDb(g_db);
        ensureQueueTablesOnDb(g_db);
        ensureControlPlaneTablesOnDb(g_db);
        if (!execSqlChecked(g_db, "BEGIN IMMEDIATE TRANSACTION;")) {
            JSONValue err = parseJSON(`{"ok":false,"error":"Failed to begin SQLite IMMEDIATE transaction"}`);
            return err;
        }
        try {
            auto upsertFamily = (string fn, string fd, bool replaceDesc) {
                if (fn.length == 0 || fn == "GENERAL") return;
                string fSql = replaceDesc
                    ? "INSERT INTO sys_families (name, description) VALUES (?1, ?2) ON CONFLICT(name) DO UPDATE SET description=excluded.description;"
                    : "INSERT OR IGNORE INTO sys_families (name, description) VALUES (?1, ?2);";
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, fSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
                    throw new Exception("prepare sys_families failed");
                }
                scope(exit) sqlite3_finalize(st);
                bindTxtChecked(st, 1, fn);
                bindTxtChecked(st, 2, fd);
                stepDoneChecked(g_db, st, "sys_families");
            };

            if ("families" in snap && snap["families"].type == JSONType.array) {
                foreach (fItem; snap["families"].array) {
                    string fn = normalizeFamilyStr(jStr(fItem, "name", "GENERAL"));
                    string fd = jStr(fItem, "description");
                    upsertFamily(fn, fd, true);
                }
            }

            JSONValue* globsPtr = ("globals" in snap);
            if (globsPtr is null) globsPtr = ("sys_globals" in snap);
            if (globsPtr !is null && globsPtr.type == JSONType.array) {
                if (!execSqlChecked(g_db, "DELETE FROM sys_globals WHERE name NOT LIKE 'sys_%';")) {
                    throw new Exception("DELETE FROM sys_globals failed");
                }
                sqlite3_stmt* gSt = null;
                enum string gSql = "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13) ON CONFLICT(family, name) DO UPDATE SET var_type=excluded.var_type, value_str=excluded.value_str, persistent=excluded.persistent, description=excluded.description, updated_at=excluded.updated_at, initial_value=excluded.initial_value, stale_timeout_ms=excluded.stale_timeout_ms, access_scope=excluded.access_scope, writer_owner=excluded.writer_owner, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier;";
                if (sqlite3_prepare_v2(g_db, gSql.toStringz(), -1, &gSt, null) != SQLITE_OK || gSt is null) {
                    throw new Exception("prepare sys_globals failed");
                }
                scope(exit) sqlite3_finalize(gSt);

                foreach (gItem; globsPtr.array) {
                    string gname = jStr(gItem, "name").strip();
                    string gLow = gname.toLower();
                    if (gname.length == 0 || gLow.startsWith("sys_") || gLow.startsWith("gps_") || gLow == "loop_ticks") continue;
                    string fam = normalizeFamilyStr(jStr(gItem, "family", "GENERAL"));
                    if (fam == "QUEUE" || fam == "AXIS" || fam == "MOTION" || fam == "FSM" || fam == "CYL" || fam == "MOVER" || fam == "LOOP") continue;
                    string vt = jStr(gItem, "var_type", "float").strip().toLower();
                    string valStr = jStr(gItem, "value", jStr(gItem, "value_str", jStr(gItem, "initial_value", "0")));
                    string initVal = jStr(gItem, "initial_value", valStr);
                    int pers = jBool(gItem, "persistent", true) ? 1 : 0;
                    string desc = jStr(gItem, "description");
                    int staleMs = cast(int)jLong(gItem, "stale_timeout_ms", 0);
                    string accScope = normalizeAccessScope(jStr(gItem, "access_scope", "private"));
                    string wOwner = normalizeWriterOwnerStr(jStr(gItem, "writer_owner", "ANY"));
                    string bobExp = normalizeGlobalBobExposure(jStr(gItem, "bob_exposure", "EXCLUDED"));
                    int bobTier = clampGlobalBobMinTier(cast(int)jLong(gItem, "bob_min_tier", 1));
                    upsertFamily(fam, "", false);

                    sqlite3_reset(gSt);
                    sqlite3_clear_bindings(gSt);
                    bindTxtChecked(gSt, 1, gname);
                    bindTxtChecked(gSt, 2, vt);
                    bindTxtChecked(gSt, 3, valStr);
                    sqlite3_bind_int(gSt, 4, pers);
                    bindTxtChecked(gSt, 5, desc);
                    bindTxtChecked(gSt, 6, tsNow);
                    bindTxtChecked(gSt, 7, initVal);
                    sqlite3_bind_int(gSt, 8, staleMs);
                    bindTxtChecked(gSt, 9, fam);
                    bindTxtChecked(gSt, 10, accScope);
                    bindTxtChecked(gSt, 11, wOwner);
                    bindTxtChecked(gSt, 12, bobExp);
                    sqlite3_bind_int(gSt, 13, bobTier);
                    stepDoneChecked(g_db, gSt, "sys_globals");
                    globalsImported++;
                }
            }

            JSONValue* blksPtr = ("blocks" in snap);
            if (blksPtr is null) blksPtr = ("logic_blocks" in snap);
            if (blksPtr !is null && blksPtr.type == JSONType.array) {
                if (!execSqlChecked(g_db, "DELETE FROM logic_blocks;")) {
                    throw new Exception("DELETE FROM logic_blocks failed");
                }
                sqlite3_stmt* bSt = null;
                enum string bSql = "INSERT INTO logic_blocks (block_id, name, block_type, family, category, parent_block, params_spec, params, params_json, task_name, task_order, trigger_mode, enabled, description, code, current_rev, last_author, last_run, last_status, last_output, last_duration_ms, run_count, allow_remote_rpc, bob_exposure, bob_min_tier, bob_require_confirm, bob_spoken_alias, execution_class) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, 'admin', 'NEVER', 'IDLE', '', 0.0, 0, ?17, ?18, ?19, ?20, ?21, ?22) ON CONFLICT(name) DO UPDATE SET block_id=excluded.block_id, block_type=excluded.block_type, family=excluded.family, category=excluded.category, parent_block=excluded.parent_block, params_spec=excluded.params_spec, params=excluded.params, params_json=excluded.params_json, task_name=excluded.task_name, task_order=excluded.task_order, trigger_mode=excluded.trigger_mode, enabled=excluded.enabled, description=excluded.description, code=excluded.code, current_rev=excluded.current_rev, allow_remote_rpc=excluded.allow_remote_rpc, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier, bob_require_confirm=excluded.bob_require_confirm, bob_spoken_alias=excluded.bob_spoken_alias, execution_class=excluded.execution_class;";
                if (sqlite3_prepare_v2(g_db, bSql.toStringz(), -1, &bSt, null) != SQLITE_OK || bSt is null) {
                    throw new Exception("prepare logic_blocks failed");
                }
                scope(exit) sqlite3_finalize(bSt);

                foreach (bItem; blksPtr.array) {
                    string bname = jStr(bItem, "name").strip().toLower();
                    if (bname.length == 0) continue;
                    string bid = jStr(bItem, "block_id", "blk_" ~ bname).strip();
                    string bt = normalizeBlockType(jStr(bItem, "block_type", "DLANG"));
                    string fam = normalizeFamilyStr(jStr(bItem, "family", jStr(bItem, "category", "GENERAL")));
                    string pblk = jStr(bItem, "parent_block");
                    string pspec = jStr(bItem, "params_spec", jStr(bItem, "params"));
                    string pjson = ("params_json" in bItem)
                        ? (bItem["params_json"].type == JSONType.string ? bItem["params_json"].str : bItem["params_json"].toString())
                        : "[]";
                    string tname = jStr(bItem, "task_name", "NONE").strip().toUpper();
                    int torder = cast(int)jLong(bItem, "task_order", 10);
                    string trig = jStr(bItem, "trigger_mode", "PERIODIC");
                    int en = jBool(bItem, "enabled", true) ? 1 : 0;
                    int remRpc = jBool(bItem, "allow_remote_rpc", false) ? 1 : 0;
                    string bobExp = normalizeBlockBobExposure(jStr(bItem, "bob_exposure", "EXCLUDED"));
                    int bobTier = clampBlockBobMinTier(cast(int)jLong(bItem, "bob_min_tier", 1));
                    int bobCfm = jBool(bItem, "bob_require_confirm", false) ? 1 : 0;
                    string bobAlias = jStr(bItem, "bob_spoken_alias").strip();
                    string execCls = normalizeBlockExecutionClass(jStr(bItem, "execution_class", bt == "HOST_ACTION" ? "HOST_ACTION" : "MACHINE_ACTUATION"));
                    string desc = jStr(bItem, "description");
                    string code = jStr(bItem, "code");
                    int rev = cast(int)jLong(bItem, "current_rev", 1);
                    upsertFamily(fam, "", false);

                    sqlite3_reset(bSt);
                    sqlite3_clear_bindings(bSt);
                    bindTxtChecked(bSt, 1, bid);
                    bindTxtChecked(bSt, 2, bname);
                    bindTxtChecked(bSt, 3, bt);
                    bindTxtChecked(bSt, 4, fam);
                    bindTxtChecked(bSt, 5, fam);
                    bindTxtChecked(bSt, 6, pblk);
                    bindTxtChecked(bSt, 7, pspec);
                    bindTxtChecked(bSt, 8, pspec);
                    bindTxtChecked(bSt, 9, pjson);
                    bindTxtChecked(bSt, 10, tname);
                    sqlite3_bind_int(bSt, 11, torder);
                    bindTxtChecked(bSt, 12, trig);
                    sqlite3_bind_int(bSt, 13, en);
                    bindTxtChecked(bSt, 14, desc);
                    bindTxtChecked(bSt, 15, code);
                    sqlite3_bind_int(bSt, 16, rev);
                    sqlite3_bind_int(bSt, 17, remRpc);
                    bindTxtChecked(bSt, 18, bobExp);
                    sqlite3_bind_int(bSt, 19, bobTier);
                    sqlite3_bind_int(bSt, 20, bobCfm);
                    bindTxtChecked(bSt, 21, bobAlias);
                    bindTxtChecked(bSt, 22, execCls);
                    stepDoneChecked(g_db, bSt, "logic_blocks");
                    blocksImported++;
                }
            }

            JSONValue* tsksPtr = ("tasks" in snap);
            if (tsksPtr is null) tsksPtr = ("plc_tasks" in snap);
            if (tsksPtr !is null && tsksPtr.type == JSONType.array) {
                if (!execSqlChecked(g_db, "DELETE FROM plc_tasks;")) {
                    throw new Exception("DELETE FROM plc_tasks failed");
                }
                sqlite3_stmt* tSt = null;
                enum string tSql = "INSERT INTO plc_tasks (task_name, interval_ms, display_unit, schedule_at, priority, enabled, description, max_consec_faults, consec_faults, overrun_count, on_fault_block, last_cycle_ms, cycle_count, status, last_run, cpu_core, owned_families) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, 0, ?9, 0.0, 0, 'OK', 'NEVER', ?10, ?11) ON CONFLICT(task_name) DO UPDATE SET interval_ms=excluded.interval_ms, display_unit=excluded.display_unit, schedule_at=excluded.schedule_at, priority=excluded.priority, enabled=excluded.enabled, description=excluded.description, max_consec_faults=excluded.max_consec_faults, on_fault_block=excluded.on_fault_block, cpu_core=excluded.cpu_core, owned_families=excluded.owned_families;";
                if (sqlite3_prepare_v2(g_db, tSql.toStringz(), -1, &tSt, null) != SQLITE_OK || tSt is null) {
                    throw new Exception("prepare plc_tasks failed");
                }
                scope(exit) sqlite3_finalize(tSt);

                foreach (tItem; tsksPtr.array) {
                    string tname = jStr(tItem, "task_name").strip().toUpper();
                    if (tname.length == 0) continue;
                    double ivMs = jDouble(tItem, "interval_ms", 100.0);
                    string dunit = jStr(tItem, "display_unit", "ms");
                    string schedAt = jStr(tItem, "schedule_at", "06:00 AM");
                    int prio = cast(int)jLong(tItem, "priority", 10);
                    int en = jBool(tItem, "enabled", true) ? 1 : 0;
                    string desc = jStr(tItem, "description");
                    int maxF = cast(int)jLong(tItem, "max_consec_faults", 3);
                    string onF = jStr(tItem, "on_fault_block", "NONE");
                    int cpuC = cast(int)jLong(tItem, "cpu_core", -1);
                    string ownedF = jStr(tItem, "owned_families");

                    sqlite3_reset(tSt);
                    sqlite3_clear_bindings(tSt);
                    bindTxtChecked(tSt, 1, tname);
                    sqlite3_bind_double(tSt, 2, ivMs);
                    bindTxtChecked(tSt, 3, dunit);
                    bindTxtChecked(tSt, 4, schedAt);
                    sqlite3_bind_int(tSt, 5, prio);
                    sqlite3_bind_int(tSt, 6, en);
                    bindTxtChecked(tSt, 7, desc);
                    sqlite3_bind_int(tSt, 8, maxF);
                    bindTxtChecked(tSt, 9, onF);
                    sqlite3_bind_int(tSt, 10, cpuC);
                    bindTxtChecked(tSt, 11, ownedF);
                    stepDoneChecked(g_db, tSt, "plc_tasks");
                    tasksImported++;
                }
            }

            JSONValue* hmiPtr = ("hmi_screens" in snap);
            if (hmiPtr is null) hmiPtr = ("hmi" in snap);
            if (hmiPtr is null) hmiPtr = ("sys_hmi" in snap);
            if (hmiPtr !is null) {
                JSONValue hObj = parseJSON("{}");
                if (hmiPtr.type == JSONType.object) {
                    hObj = parseJSON(hmiPtr.toString());
                } else if (hmiPtr.type == JSONType.array && hmiPtr.array.length > 0 && hmiPtr.array[0].type == JSONType.object) {
                    hObj = parseJSON(hmiPtr.array[0].toString());
                }
                if (hObj.type == JSONType.object) {
                    normalizeHmiConfig(hObj);
                    saveHmiConfigRow(g_db, hObj);
                    hmiImported = true;
                }
            }

            JSONValue* flowsPtr = ("mapper_flows" in snap);
            if (flowsPtr is null) flowsPtr = ("processes" in snap);
            if (flowsPtr is null) flowsPtr = ("sys_processes" in snap);
            if (flowsPtr !is null && flowsPtr.type == JSONType.array) {
                if (!execSqlChecked(g_db, "DELETE FROM sys_processes;")) {
                    throw new Exception("DELETE FROM sys_processes failed");
                }
                sqlite3_stmt* pSt = null;
                enum string pSql = "INSERT INTO sys_processes (process_id, title, family, token_prefix, state, mariadb_conn_id, mariadb_table, stations_json, steps_json, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10) ON CONFLICT(process_id) DO UPDATE SET title=excluded.title, family=excluded.family, token_prefix=excluded.token_prefix, state=excluded.state, mariadb_conn_id=excluded.mariadb_conn_id, mariadb_table=excluded.mariadb_table, stations_json=excluded.stations_json, steps_json=excluded.steps_json, updated_at=excluded.updated_at;";
                if (sqlite3_prepare_v2(g_db, pSql.toStringz(), -1, &pSt, null) != SQLITE_OK || pSt is null) {
                    throw new Exception("prepare sys_processes failed");
                }
                scope(exit) sqlite3_finalize(pSt);

                foreach (prItem; flowsPtr.array) {
                    if (prItem.type != JSONType.object) continue;
                    string pid = jStr(prItem, "process_id").strip();
                    if (pid.length == 0) continue;
                    string title = jStr(prItem, "title", pid);
                    string fam = normalizeFamilyStr(jStr(prItem, "family", "PROCESS"));
                    string pfx = jStr(prItem, "token_prefix", "UNIT");
                    string st = jStr(prItem, "state", "STOPPED");
                    string mConn = jStr(prItem, "mariadb_conn_id");
                    string mTbl = jStr(prItem, "mariadb_table", pid ~ "_trace");
                    string stJ = ("stations" in prItem) ? prItem["stations"].toString() : "[]";
                    string stpJ = ("steps" in prItem) ? prItem["steps"].toString() : "[]";

                    sqlite3_reset(pSt);
                    sqlite3_clear_bindings(pSt);
                    bindTxtChecked(pSt, 1, pid);
                    bindTxtChecked(pSt, 2, title);
                    bindTxtChecked(pSt, 3, fam);
                    bindTxtChecked(pSt, 4, pfx);
                    bindTxtChecked(pSt, 5, st);
                    bindTxtChecked(pSt, 6, mConn);
                    bindTxtChecked(pSt, 7, mTbl);
                    bindTxtChecked(pSt, 8, stJ);
                    bindTxtChecked(pSt, 9, stpJ);
                    bindTxtChecked(pSt, 10, tsNow);
                    stepDoneChecked(g_db, pSt, "sys_processes");
                    flowsImported++;
                }
            }

            if ("hal_config" in snap && snap["hal_config"].type == JSONType.object) {
                auto hc = snap["hal_config"];
                if (!preserveHw) {
                    string prof = jStr(hc, "hal_profile", jStr(hc, "hal_target_profile")).strip();
                    if (prof.length > 0) {
                        setSysKv(g_db, "hal_target_profile", prof);
                        if ("hal_initialized" in hc) {
                            setSysKv(g_db, "hal_initialized", jBool(hc, "hal_initialized", prof != "NONE") ? "1" : "0");
                        } else {
                            setSysKv(g_db, "hal_initialized", prof != "NONE" ? "1" : "0");
                        }
                    }
                }
                if ("hal_io" in hc) {
                    JSONValue[] ioPts;
                    if (hc["hal_io"].type == JSONType.array) {
                        ioPts = hc["hal_io"].array.dup;
                    } else if (hc["hal_io"].type == JSONType.object) {
                        auto hio = hc["hal_io"];
                        if ("points" in hio && hio["points"].type == JSONType.array) {
                            ioPts = hio["points"].array.dup;
                        } else {
                            foreach (grpKey; ["DO", "DI", "AI", "AO"]) {
                                if (grpKey in hio && hio[grpKey].type == JSONType.array) {
                                    ioPts ~= hio[grpKey].array;
                                }
                            }
                        }
                    }
                    for (size_t pi = 0; pi < ioPts.length; pi++) {
                        if (ioPts[pi].type == JSONType.object) {
                            if ("mirror_global" in ioPts[pi] && ioPts[pi]["mirror_global"].type == JSONType.string) {
                                ioPts[pi]["mirror_global"] = JSONValue(normalizeCanonicalGlobalRef(ioPts[pi]["mirror_global"].str));
                            }
                            if ("watchdog_global" in ioPts[pi] && ioPts[pi]["watchdog_global"].type == JSONType.string) {
                                ioPts[pi]["watchdog_global"] = JSONValue(normalizeCanonicalGlobalRef(ioPts[pi]["watchdog_global"].str));
                            }
                        }
                    }
                    if (!preserveHw) {
                        halIoPointsImported = importSqliteTableRowsLocked(g_db, "hal_io_points", ioPts, true);
                    } else if (ioPts.length > 0) {
                        sqlite3_stmt* ioUpd = null;
                        enum string ioUpdSql = "UPDATE hal_io_points SET mirror_global=?1, watchdog_global=?2, fail_safe_mode=?3, description=?4, active_low=?5, target_block=?6, unit=?7, updated_at=?8 WHERE point=?9;";
                        if (sqlite3_prepare_v2(g_db, ioUpdSql.toStringz(), -1, &ioUpd, null) != SQLITE_OK || ioUpd is null) {
                            throw new Exception("prepare hal_io_points overlay failed");
                        }
                        scope(exit) sqlite3_finalize(ioUpd);
                        JSONValue[] virtPts;
                        foreach (ptObj; ioPts) {
                            if (ptObj.type != JSONType.object) continue;
                            string ptName = jStr(ptObj, "point", jStr(ptObj, "channel")).strip().toUpper();
                            if (ptName.length == 0) continue;
                            string dm = jStr(ptObj, "driver_mode").strip().toUpper();
                            if (dm == "VIRTUAL_HAL" || dm == "MODBUS_TCP" || dm == "HTTP_POST" || dm == "UDP_SEND" || dm == "TCP_SEND" || dm == "FUNCTION_BLOCK" || dm == "HAL_DRIVER") {
                                virtPts ~= ptObj;
                                continue;
                            }
                            sqlite3_reset(ioUpd);
                            sqlite3_clear_bindings(ioUpd);
                            bindTxtChecked(ioUpd, 1, normalizeCanonicalGlobalRef(jStr(ptObj, "mirror_global")));
                            bindTxtChecked(ioUpd, 2, normalizeCanonicalGlobalRef(jStr(ptObj, "watchdog_global")));
                            bindTxtChecked(ioUpd, 3, jStr(ptObj, "fail_safe_mode", "FORCE_OFF"));
                            bindTxtChecked(ioUpd, 4, jStr(ptObj, "description"));
                            sqlite3_bind_int(ioUpd, 5, cast(int)jLong(ptObj, "active_low", 0));
                            bindTxtChecked(ioUpd, 6, jStr(ptObj, "target_block"));
                            bindTxtChecked(ioUpd, 7, jStr(ptObj, "unit"));
                            bindTxtChecked(ioUpd, 8, tsNow);
                            bindTxtChecked(ioUpd, 9, ptName);
                            stepDoneChecked(g_db, ioUpd, "hal_io_points");
                            if (sqlite3_changes(g_db) > 0) halIoPointsImported++;
                        }
                        if (virtPts.length > 0) {
                            halIoPointsImported += importSqliteTableRowsLocked(g_db, "hal_io_points", virtPts, false);
                        }
                    }
                }
                if ("hal_primitives" in hc && hc["hal_primitives"].type == JSONType.array) {
                    JSONValue[] primRows = hc["hal_primitives"].array.dup;
                    for (size_t hi = 0; hi < primRows.length; hi++) {
                        if (primRows[hi].type == JSONType.object) {
                            primRows[hi]["last_status"] = JSONValue("READY");
                            primRows[hi]["so_path"] = JSONValue("");
                        }
                    }
                    halPrimitivesImported = importSqliteTableRowsLocked(g_db, "hal_primitives", primRows, !preserveHw);
                }
                if ("allocations" in hc && hc["allocations"].type == JSONType.array) {
                    allocationsImported = importSqliteTableRowsLocked(g_db, "sys_allocations", hc["allocations"].array, !preserveHw);
                }
            }
            if (allocationsImported == 0) {
                JSONValue* alPtr = ("sys_allocations" in snap);
                if (alPtr is null) alPtr = ("allocations" in snap);
                if (alPtr !is null && alPtr.type == JSONType.array) {
                    allocationsImported = importSqliteTableRowsLocked(g_db, "sys_allocations", alPtr.array, !preserveHw);
                }
            }

            if (!preserveHw) {
                if (auto nrPtr = ("nic_roles" in snap)) {
                    if (nrPtr.type == JSONType.array) {
                        nicRolesImported = importSqliteTableRowsLocked(g_db, "nic_roles", nrPtr.array, true);
                    }
                }
            }
            if (auto shpPtr = ("sys_hal_ports" in snap)) {
                if (shpPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        sysHalPortsImported = importSqliteTableRowsLocked(g_db, "sys_hal_ports", shpPtr.array, true);
                    } else {
                        JSONValue[] nonEthPorts;
                        foreach (pObj; shpPtr.array) {
                            if (pObj.type != JSONType.object) continue;
                            if (jStr(pObj, "port_type", "ETHERNET_NIC").strip().toUpper() != "ETHERNET_NIC") {
                                nonEthPorts ~= pObj;
                            }
                        }
                        if (nonEthPorts.length > 0) {
                            sysHalPortsImported = importSqliteTableRowsLocked(g_db, "sys_hal_ports", nonEthPorts, false);
                        }
                    }
                }
            }
            if (auto cppPtr = ("sys_cpp_packages" in snap)) {
                if (cppPtr.type == JSONType.array) {
                    sysCppPackagesImported = importSqliteTableRowsLocked(g_db, "sys_cpp_packages", cppPtr.array, !preserveHw);
                }
            }
            {
                JSONValue* devPtr = ("sys_devices" in snap);
                if (devPtr is null) devPtr = ("devices" in snap);
                if (devPtr !is null && devPtr.type == JSONType.array) {
                    static struct ExistingDevSecrets {
                        string db_password;
                        string api_key;
                        string api_token;
                    }
                    ExistingDevSecrets[string] existingSecrets;
                    {
                        sqlite3_stmt* secSt = null;
                        if (sqlite3_prepare_v2(g_db, "SELECT name, db_password, api_key, COALESCE(api_token,'') FROM sys_devices;", -1, &secSt, null) == SQLITE_OK && secSt !is null) {
                            scope(exit) sqlite3_finalize(secSt);
                            while (sqlite3_step(secSt) == SQLITE_ROW) {
                                existingSecrets[colText(secSt, 0).strip().toLower()] = ExistingDevSecrets(
                                    colText(secSt, 1), colText(secSt, 2), colText(secSt, 3));
                            }
                        }
                    }
                    JSONValue[] resolvedDevs;
                    foreach (dObj; devPtr.array) {
                        if (dObj.type != JSONType.object) continue;
                        JSONValue cp = parseJSON(dObj.toString());
                        string dKey = jStr(cp, "name").strip().toLower();
                        auto exPtr = (dKey in existingSecrets);
                        if ("db_password" in cp.object && jStr(cp, "db_password") == MECH_CARTRIDGE_REDACTED_SECRET) {
                            cp["db_password"] = JSONValue(exPtr !is null ? exPtr.db_password : "");
                        }
                        if ("api_key" in cp.object && jStr(cp, "api_key") == MECH_CARTRIDGE_REDACTED_SECRET) {
                            cp["api_key"] = JSONValue(exPtr !is null ? exPtr.api_key : "");
                        }
                        if ("api_token" in cp.object && jStr(cp, "api_token") == MECH_CARTRIDGE_REDACTED_SECRET) {
                            cp["api_token"] = JSONValue(exPtr !is null ? exPtr.api_token : "");
                        }
                        resolvedDevs ~= cp;
                    }
                    if (!preserveHw) {
                        sysDevicesImported = importSqliteTableRowsLocked(g_db, "sys_devices", resolvedDevs, true);
                    } else {
                        if (!execSqlChecked(g_db, "DELETE FROM sys_devices WHERE upper(COALESCE(protocol,'')) NOT IN ('MECHLINK','MECH_MINI') AND lower(name) != 'local_historian';")) {
                            throw new Exception("DELETE non-hardware sys_devices failed");
                        }
                        JSONValue[] nonHwDevs;
                        foreach (dObj; resolvedDevs) {
                            string dp = jStr(dObj, "protocol").strip().toUpper();
                            if (dp == "MECHLINK" || dp == "MECH_MINI") continue;
                            nonHwDevs ~= dObj;
                        }
                        if (nonHwDevs.length > 0) {
                            sysDevicesImported = importSqliteTableRowsLocked(g_db, "sys_devices", nonHwDevs, false);
                        }
                    }
                }
            }

            if (auto mmPtr = ("mech_mini_devices" in snap)) {
                if (mmPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        mechMiniImported = importSqliteTableRowsLocked(g_db, "mech_mini_devices", mmPtr.array, true);
                    }
                }
            }
            if (auto mlPtr = ("mechlink_nodes" in snap)) {
                if (mlPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        mechLinkImported = importSqliteTableRowsLocked(g_db, "mechlink_nodes", mlPtr.array, true);
                    } else {
                        sqlite3_stmt* mlUpd = null;
                        enum string mlUpdSql = "UPDATE mechlink_nodes SET lease_timeout_ms=?1, overrides_json=?2, config_gen32=MAX(config_gen32 + 1, ?3) WHERE lower(alias_name)=lower(?4);";
                        if (sqlite3_prepare_v2(g_db, mlUpdSql.toStringz(), -1, &mlUpd, null) != SQLITE_OK || mlUpd is null) {
                            throw new Exception("prepare mechlink_nodes overlay failed");
                        }
                        scope(exit) sqlite3_finalize(mlUpd);
                        foreach (mlObj; mlPtr.array) {
                            if (mlObj.type != JSONType.object) continue;
                            string al = jStr(mlObj, "alias_name").strip();
                            if (al.length == 0) continue;
                            int leaseMs = cast(int)jLong(mlObj, "lease_timeout_ms", 250);
                            if (leaseMs < 50) leaseMs = 250;
                            string ovJson = ("overrides_json" in mlObj)
                                ? (mlObj["overrides_json"].type == JSONType.string ? mlObj["overrides_json"].str : mlObj["overrides_json"].toString())
                                : "{}";
                            long cfgGen = jLong(mlObj, "config_gen32", 1);
                            sqlite3_reset(mlUpd);
                            sqlite3_clear_bindings(mlUpd);
                            sqlite3_bind_int(mlUpd, 1, leaseMs);
                            bindTxtChecked(mlUpd, 2, ovJson);
                            sqlite3_bind_int64(mlUpd, 3, cfgGen);
                            bindTxtChecked(mlUpd, 4, al);
                            stepDoneChecked(g_db, mlUpd, "mechlink_nodes");
                            if (sqlite3_changes(g_db) > 0) mechLinkImported++;
                        }
                    }
                }
            }
            if (auto hcPtr = ("hal_channels" in snap)) {
                if (hcPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        halChannelsImported = importSqliteTableRowsLocked(g_db, "hal_channels", hcPtr.array, true);
                    }
                }
            }
            {
                JSONValue* ctrlPtr = ("sys_controllers" in snap);
                if (ctrlPtr is null) ctrlPtr = ("controllers" in snap);
                if (ctrlPtr !is null && ctrlPtr.type == JSONType.array) {
                    controllersImported = importSqliteTableRowsLocked(g_db, "sys_controllers", ctrlPtr.array);
                }
            }
            {
                JSONValue* wtPtr = ("sys_watchers" in snap);
                if (wtPtr is null) wtPtr = ("watchers" in snap);
                if (wtPtr !is null && wtPtr.type == JSONType.array) {
                    watchersImported = importSqliteTableRowsLocked(g_db, "sys_watchers", wtPtr.array);
                }
            }
            {
                JSONValue* dfPtr = ("sys_dataframes" in snap);
                if (dfPtr is null) dfPtr = ("dataframes" in snap);
                if (dfPtr !is null && dfPtr.type == JSONType.array) {
                    dataframesImported = importSqliteTableRowsLocked(g_db, "sys_dataframes", dfPtr.array);
                }
            }
            {
                JSONValue* qpPtr = ("job_queue_presets" in snap);
                if (qpPtr is null) qpPtr = ("queue_presets" in snap);
                if (qpPtr !is null && qpPtr.type == JSONType.array) {
                    queuePresetsImported = importSqliteTableRowsLocked(g_db, "job_queue_presets", qpPtr.array);
                }
            }
            {
                JSONValue* jqPtr = ("job_queue" in snap);
                if (jqPtr !is null && jqPtr.type == JSONType.array) {
                    jobQueueImported = importSqliteTableRowsLocked(g_db, "job_queue", jqPtr.array);
                }
            }
            {
                JSONValue* axPtr = ("axis_config" in snap);
                if (axPtr is null) axPtr = ("axes" in snap);
                if (axPtr !is null && axPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        axisConfigImported = importSqliteTableRowsLocked(g_db, "axis_config", axPtr.array);
                    } else {
                        static struct LocalAxisHwBinding {
                            int motion_axis_idx;
                            string bus_id;
                            string pos_feedback_tag;
                            string extend_out_tag;
                            string retract_out_tag;
                            string fast_out_tag;
                            string prop_out_tag;
                            string pwm_out_tag;
                            string fwd_out_tag;
                            string rev_out_tag;
                            string brake_out_tag;
                            string pin_home_tag;
                            string pin_lim_neg_tag;
                            string pin_lim_pos_tag;
                            string pin_estop_tag;
                        }
                        LocalAxisHwBinding[string] localHwMap;
                        sqlite3_stmt* axHwSt = null;
                        if (sqlite3_prepare_v2(g_db, "SELECT name, motion_axis_idx, bus_id, COALESCE(pos_feedback_tag,''), COALESCE(extend_out_tag,''), COALESCE(retract_out_tag,''), COALESCE(fast_out_tag,''), COALESCE(prop_out_tag,''), COALESCE(pwm_out_tag,''), COALESCE(fwd_out_tag,''), COALESCE(rev_out_tag,''), COALESCE(brake_out_tag,''), COALESCE(pin_home_tag,''), COALESCE(pin_lim_neg_tag,''), COALESCE(pin_lim_pos_tag,''), COALESCE(pin_estop_tag,'') FROM axis_config;", -1, &axHwSt, null) == SQLITE_OK && axHwSt !is null) {
                            scope(exit) sqlite3_finalize(axHwSt);
                            while (sqlite3_step(axHwSt) == SQLITE_ROW) {
                                localHwMap[colText(axHwSt, 0).strip().toUpper()] = LocalAxisHwBinding(
                                    sqlite3_column_int(axHwSt, 1), colText(axHwSt, 2),
                                    colText(axHwSt, 3), colText(axHwSt, 4), colText(axHwSt, 5),
                                    colText(axHwSt, 6), colText(axHwSt, 7), colText(axHwSt, 8),
                                    colText(axHwSt, 9), colText(axHwSt, 10), colText(axHwSt, 11),
                                    colText(axHwSt, 12), colText(axHwSt, 13), colText(axHwSt, 14), colText(axHwSt, 15));
                            }
                        }
                        JSONValue[] mergedAxes;
                        foreach (axObj; axPtr.array) {
                            if (axObj.type != JSONType.object) continue;
                            JSONValue cp = parseJSON(axObj.toString());
                            string aKey = jStr(cp, "name").strip().toUpper();
                            if (auto loc = aKey in localHwMap) {
                                cp["motion_axis_idx"] = JSONValue(cast(long)loc.motion_axis_idx);
                                if (loc.bus_id.strip().length > 0) cp["bus_id"] = JSONValue(loc.bus_id);
                                if (loc.pos_feedback_tag.strip().length > 0) cp["pos_feedback_tag"] = JSONValue(loc.pos_feedback_tag);
                                if (loc.extend_out_tag.strip().length > 0)   cp["extend_out_tag"]   = JSONValue(loc.extend_out_tag);
                                if (loc.retract_out_tag.strip().length > 0)  cp["retract_out_tag"]  = JSONValue(loc.retract_out_tag);
                                if (loc.fast_out_tag.strip().length > 0)     cp["fast_out_tag"]     = JSONValue(loc.fast_out_tag);
                                if (loc.prop_out_tag.strip().length > 0)     cp["prop_out_tag"]     = JSONValue(loc.prop_out_tag);
                                if (loc.pwm_out_tag.strip().length > 0)      cp["pwm_out_tag"]      = JSONValue(loc.pwm_out_tag);
                                if (loc.fwd_out_tag.strip().length > 0)      cp["fwd_out_tag"]      = JSONValue(loc.fwd_out_tag);
                                if (loc.rev_out_tag.strip().length > 0)      cp["rev_out_tag"]      = JSONValue(loc.rev_out_tag);
                                if (loc.brake_out_tag.strip().length > 0)    cp["brake_out_tag"]    = JSONValue(loc.brake_out_tag);
                                if (loc.pin_home_tag.strip().length > 0)     cp["pin_home_tag"]     = JSONValue(loc.pin_home_tag);
                                if (loc.pin_lim_neg_tag.strip().length > 0)  cp["pin_lim_neg_tag"]  = JSONValue(loc.pin_lim_neg_tag);
                                if (loc.pin_lim_pos_tag.strip().length > 0)  cp["pin_lim_pos_tag"]  = JSONValue(loc.pin_lim_pos_tag);
                                if (loc.pin_estop_tag.strip().length > 0)    cp["pin_estop_tag"]    = JSONValue(loc.pin_estop_tag);
                            }
                            mergedAxes ~= cp;
                        }
                        axisConfigImported = importSqliteTableRowsLocked(g_db, "axis_config", mergedAxes);
                    }
                }
            }
            {
                JSONValue* ebPtr = ("equipment_bundles" in snap);
                if (ebPtr !is null && ebPtr.type == JSONType.array) {
                    if (!preserveHw) {
                        equipmentBundlesImported = importSqliteTableRowsLocked(g_db, "equipment_bundles", ebPtr.array);
                    } else {
                        string[string] localBundlePins;
                        sqlite3_stmt* ebHwSt = null;
                        if (sqlite3_prepare_v2(g_db, "SELECT bundle_name, COALESCE(pins_json, '{}') FROM equipment_bundles;", -1, &ebHwSt, null) == SQLITE_OK && ebHwSt !is null) {
                            scope(exit) sqlite3_finalize(ebHwSt);
                            while (sqlite3_step(ebHwSt) == SQLITE_ROW) {
                                localBundlePins[colText(ebHwSt, 0).strip().toLower()] = colText(ebHwSt, 1);
                            }
                        }
                        JSONValue[] mergedBundles;
                        foreach (ebObj; ebPtr.array) {
                            if (ebObj.type != JSONType.object) continue;
                            JSONValue cp = parseJSON(ebObj.toString());
                            string bKey = jStr(cp, "bundle_name").strip().toLower();
                            if (auto locPins = bKey in localBundlePins) {
                                if ((*locPins).strip().length > 2) {
                                    cp["pins_json"] = JSONValue(*locPins);
                                }
                            }
                            mergedBundles ~= cp;
                        }
                        equipmentBundlesImported = importSqliteTableRowsLocked(g_db, "equipment_bundles", mergedBundles);
                    }
                }
            }
            if (auto spPtr = ("sys_packages" in snap)) {
                if (spPtr.type == JSONType.array) {
                    importSqliteTableRowsLocked(g_db, "sys_packages", spPtr.array, true);
                }
            }
            if (auto shpProfPtr = ("sys_hal_profiles" in snap)) {
                if (shpProfPtr.type == JSONType.array && !preserveHw) {
                    importSqliteTableRowsLocked(g_db, "sys_hal_profiles", shpProfPtr.array, true);
                }
            }
            if (auto aimPtr = ("sys_ai_models" in snap)) {
                if (aimPtr.type == JSONType.array) {
                    string[string] existingAiKeys;
                    sqlite3_stmt* aiSt = null;
                    if (sqlite3_prepare_v2(g_db, "SELECT name, api_key FROM sys_ai_models;", -1, &aiSt, null) == SQLITE_OK && aiSt !is null) {
                        scope(exit) sqlite3_finalize(aiSt);
                        while (sqlite3_step(aiSt) == SQLITE_ROW) {
                            existingAiKeys[colText(aiSt, 0).strip().toLower()] = colText(aiSt, 1);
                        }
                    }
                    JSONValue[] resolvedAi;
                    foreach (aObj; aimPtr.array) {
                        if (aObj.type != JSONType.object) continue;
                        JSONValue cp = parseJSON(aObj.toString());
                        string ak = jStr(cp, "name").strip().toLower();
                        if ("api_key" in cp.object && jStr(cp, "api_key") == MECH_CARTRIDGE_REDACTED_SECRET) {
                            auto exKey = ak in existingAiKeys;
                            cp["api_key"] = JSONValue(exKey !is null ? *exKey : "");
                        }
                        resolvedAi ~= cp;
                    }
                    importSqliteTableRowsLocked(g_db, "sys_ai_models", resolvedAi, true);
                }
            }
            if (auto ifmPtr = ("sys_iforest_models" in snap)) {
                if (ifmPtr.type == JSONType.array) {
                    importSqliteTableRowsLocked(g_db, "sys_iforest_models", ifmPtr.array, true);
                }
            }
            if (auto gpsPtr = ("sys_gps_config" in snap)) {
                if (gpsPtr.type == JSONType.array && !preserveHw) {
                    importSqliteTableRowsLocked(g_db, "sys_gps_config", gpsPtr.array, true);
                }
            }
            if (auto geoPtr = ("sys_geofences" in snap)) {
                if (geoPtr.type == JSONType.array) {
                    importSqliteTableRowsLocked(g_db, "sys_geofences", geoPtr.array, true);
                }
            }
            if (auto ntPtr = ("sys_notes" in snap)) {
                if (ntPtr.type == JSONType.array) {
                    importSqliteTableRowsLocked(g_db, "sys_notes", ntPtr.array, true);
                }
            }
            {
                JSONValue* pbPtr = ("patchbay_nodes" in snap);
                if (pbPtr !is null && pbPtr.type == JSONType.array) {
                    patchbayNodesImported = importSqliteTableRowsLocked(g_db, "patchbay_nodes", pbPtr.array);
                }
                JSONValue* pbsPtr = ("patchbay_sheets" in snap);
                if (pbsPtr !is null && pbsPtr.type == JSONType.array) {
                    string[] shIn;
                    foreach (sv; pbsPtr.array) {
                        if (sv.type == JSONType.string && sv.str.strip().length > 0) shIn ~= sv.str;
                    }
                    savePatchbaySheetsOnDb(g_db, shIn);
                } else if (pbPtr !is null && pbPtr.type == JSONType.array) {
                    savePatchbaySheetsOnDb(g_db, loadPatchbaySheetsFromDb(g_db));
                }
            }
            {
                JSONValue* waPtr = ("sys_webapps" in snap);
                if (waPtr is null) waPtr = ("webapps" in snap);
                if (waPtr !is null && waPtr.type == JSONType.array) {
                    webappsImported = importSqliteTableRowsLocked(g_db, "sys_webapps", waPtr.array);
                }
            }
            {
                JSONValue* ilPtr = ("safety_interlocks" in snap);
                if (ilPtr !is null && ilPtr.type == JSONType.array) {
                    safetyInterlocksImported = importSqliteTableRowsLocked(g_db, "safety_interlocks", ilPtr.array);
                }
            }
            {
                JSONValue* fmPtr = ("fsm_machines" in snap);
                JSONValue* fsPtr = ("fsm_states" in snap);
                JSONValue* ftPtr = ("fsm_transitions" in snap);
                if ((fmPtr !is null && fmPtr.type == JSONType.array) ||
                    (fsPtr !is null && fsPtr.type == JSONType.array) ||
                    (ftPtr !is null && ftPtr.type == JSONType.array)) {
                    execSqlChecked(g_db, "DELETE FROM fsm_transitions;");
                    execSqlChecked(g_db, "DELETE FROM fsm_states;");
                    if (fmPtr !is null && fmPtr.type == JSONType.array) {
                        fsmMachinesImported = importSqliteTableRowsLocked(g_db, "fsm_machines", fmPtr.array, true);
                    }
                    if (fsPtr !is null && fsPtr.type == JSONType.array) {
                        fsmStatesImported = importSqliteTableRowsLocked(g_db, "fsm_states", fsPtr.array, false);
                    }
                    if (ftPtr !is null && ftPtr.type == JSONType.array) {
                        fsmTransitionsImported = importSqliteTableRowsLocked(g_db, "fsm_transitions", ftPtr.array, false);
                    }
                }
            }

            if (!execSqlChecked(g_db, "COMMIT;")) {
                throw new Exception("SQLite COMMIT failed");
            }
        } catch (Exception e) {
            execSql(g_db, "ROLLBACK;");
            txFailed = true;
            txErrMsg = e.msg;
        }
    }

    if (txFailed) {
        string restoreErr;
        sqliteRestoreFileToActiveDb(bakPath, restoreErr);
        hydrateFromActiveDb(true);
        generateMechSdkFiles(true);
        precompileAllActiveBlocks();
        syncAllTaskThreads();
        rebuildCachedStateAndTelemetry();
        JSONValue err = parseJSON("{}");
        err["ok"] = JSONValue(false);
        err["error"] = JSONValue("Snapshot transaction failed (rolled back): " ~ txErrMsg);
        return err;
    }

    // Reload all tables into RAM and /dev/shm, regenerate SDK, and recompile all Function Block .so files outside g_block_mutex
    hydrateFromActiveDb(true);
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureQueueGlobalsInShm(g_db);
            syncQueueStateToShm(g_db);
            hydrateAxisSupervisorFromDb(g_db, false);
            hydrateEquipmentBundlesFromDb(g_db, false);
            hydrateControlPlaneFromDb(g_db);
        }
    }
    generateMechSdkFiles(true);
    precompileAllActiveBlocks();
    syncAllTaskThreads();
    rebuildCachedStateAndTelemetry();

    JSONValue counts = parseJSON("{}");
    counts["globals"] = JSONValue(globalsImported);
    counts["sys_globals"] = JSONValue(globalsImported);
    counts["blocks"] = JSONValue(blocksImported);
    counts["logic_blocks"] = JSONValue(blocksImported);
    counts["tasks"] = JSONValue(tasksImported);
    counts["plc_tasks"] = JSONValue(tasksImported);
    counts["mapper_flows"] = JSONValue(flowsImported);
    counts["equipment_bundles"] = JSONValue(equipmentBundlesImported);
    counts["mech_mini_devices"] = JSONValue(mechMiniImported);
    counts["mechlink_nodes"] = JSONValue(mechLinkImported);
    counts["hal_channels"] = JSONValue(halChannelsImported);
    counts["hal_io_points"] = JSONValue(halIoPointsImported);
    counts["hal_primitives"] = JSONValue(halPrimitivesImported);
    counts["allocations"] = JSONValue(allocationsImported);
    counts["nic_roles"] = JSONValue(nicRolesImported);
    counts["sys_devices"] = JSONValue(sysDevicesImported);
    counts["sys_hal_ports"] = JSONValue(sysHalPortsImported);
    counts["sys_cpp_packages"] = JSONValue(sysCppPackagesImported);
    counts["sys_controllers"] = JSONValue(controllersImported);
    counts["controllers"] = JSONValue(controllersImported);
    counts["sys_watchers"] = JSONValue(watchersImported);
    counts["sys_dataframes"] = JSONValue(dataframesImported);
    counts["job_queue_presets"] = JSONValue(queuePresetsImported);
    counts["job_queue"] = JSONValue(jobQueueImported);
    counts["axis_config"] = JSONValue(axisConfigImported);
    counts["patchbay_nodes"] = JSONValue(patchbayNodesImported);
    counts["sys_webapps"] = JSONValue(webappsImported);
    counts["safety_interlocks"] = JSONValue(safetyInterlocksImported);
    counts["fsm_machines"] = JSONValue(fsmMachinesImported);
    counts["fsm_states"] = JSONValue(fsmStatesImported);
    counts["fsm_transitions"] = JSONValue(fsmTransitionsImported);
    counts["hmi"] = JSONValue(hmiImported);
    counts["sys_hmi"] = JSONValue(hmiImported);

    JSONValue r = parseJSON("{}");
    r["ok"] = JSONValue(true);
    r["preserve_hardware"] = JSONValue(preserveHw);
    r["backup_path"] = JSONValue(bakPath);
    r["cartridge_sha256"] = JSONValue(computeCartridgeSha256());
    r["counts"] = counts;
    r["imported"] = counts;
    r["cartridge_info"] = scanCartridgesInfo();
    return r;
}

final class FleetHeartbeatWorker : Thread {
    this() {
        this.isDaemon = true;
        super(&run);
    }

    void run() {
        detachCurrentThread();
        while (true) {
            try {
                Thread.sleep(dur!"seconds"(10));
                string mgrUrl = g_manager_url.strip();
                if (mgrUrl.length == 0) continue; // Dormant: zero CPU/network overhead when un-enrolled

                string clean = mgrUrl;
                if (clean.startsWith("http://")) clean = clean[7 .. $];
                else if (clean.startsWith("https://")) clean = clean[8 .. $];
                string basePath = "";
                auto sl = clean.indexOf("/");
                if (sl >= 0) {
                    basePath = clean[sl .. $].strip();
                    if (basePath == "/") basePath = "";
                    clean = clean[0 .. sl].strip();
                }
                if (clean.length == 0) continue;
                if (clean.indexOf(":") < 0) clean ~= ":12010";

                string hbPath = basePath ~ "/api/manager/heartbeat";
                string payload = buildFleetStatusJson().toString();
                performRpcHttpPost(clean, hbPath, payload, 1500, 500);
            } catch (Throwable) {}
        }
    }
}

void startFleetHeartbeatThread() {
    if (g_fleet_heartbeat_started) return;
    g_fleet_heartbeat_started = true;
    try {
        auto hb = new FleetHeartbeatWorker();
        hb.start();
    } catch (Throwable) {}
}


HttpResponse handleFleetDiscoveryRoute(ref HttpRequest req) {
    if (g_node_uuid.length == 0 || g_wg_public_key.length == 0) {
        synchronized (g_db_mutex) {
            ensureNodeFleetIdentity(g_db);
        }
    }
    JSONValue dj = parseJSON("{}");
    dj["ok"] = JSONValue(true);
    dj["service"] = JSONValue("mech_studio");
    dj["hostname"] = JSONValue(getHostNameStr());
    dj["node_uuid"] = JSONValue(g_node_uuid);
    dj["hal_profile"] = JSONValue(getHalTargetProfile());
    dj["git_commit"] = JSONValue(MECH_GIT_COMMIT);
    dj["build_utc"] = JSONValue(MECH_BUILD_UTC);
    dj["wg_public_key"] = JSONValue(g_wg_public_key);
    return HttpResponse.jsonVal(dj);
}

HttpResponse dispatchFleetRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    if (req.path == "/api/system/version" && (req.method == "GET" || req.method == "POST")) {
        refreshGitInfoCache(false);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["git_hash"] = JSONValue(MECH_GIT_COMMIT);
        r["git_commit"] = JSONValue(MECH_GIT_COMMIT);
        r["build_utc"] = JSONValue(MECH_BUILD_UTC);
        r["git_branch"] = JSONValue(g_cached_git_branch);
        r["remote_url"] = JSONValue(g_cached_git_remote);
        r["git_remote"] = JSONValue(g_cached_git_remote);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/system/git_remote" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string url = jStr(p, "remote_url", jStr(p, "url")).strip();
        if (url.length == 0 || url.indexOf("\n") >= 0 || url.indexOf("\r") >= 0 || url.indexOf("\0") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Valid Git remote URL is required"}`, 400);
        }
        bool isValidGitUrl = !url.startsWith("origin/") && url != "origin" && url != "origin/Mech-Studio.git"
            && (url.indexOf("://") >= 0 || url.startsWith("git@") || url.startsWith("/"));
        if (isValidGitUrl) {
            auto res = execute(["git", "remote", "set-url", "origin", url], null, Config.none, size_t.max, WORKSPACE_ROOT);
            if (res.status != 0) {
                res = execute(["git", "remote", "add", "origin", url], null, Config.none, size_t.max, WORKSPACE_ROOT);
            }
            if (res.status != 0) {
                JSONValue err = parseJSON("{}");
                err["ok"] = JSONValue(false);
                err["error"] = JSONValue("Failed to set remote.origin.url: " ~ res.output.strip());
                return HttpResponse.jsonVal(err, 500);
            }
        }
        refreshGitInfoCache(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["remote_url"] = JSONValue(g_cached_git_remote);
        r["git_branch"] = JSONValue(g_cached_git_branch);
        r["git_hash"] = JSONValue(g_cached_git_hash);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/system/check_update" && (req.method == "POST" || req.method == "GET")) {
        refreshGitInfoCache(true);
        string branch = g_cached_git_branch.length ? g_cached_git_branch : "main";
        auto fetchRes = execute(["timeout", "5", "git", "fetch", "origin", branch], null, Config.none, size_t.max, WORKSPACE_ROOT);
        string localHash = shellTrimInWorkspace(["git", "rev-parse", "--short", "HEAD"]);
        if (localHash.length == 0) localHash = g_cached_git_hash;
        string remoteRef = "origin/" ~ branch;
        string remoteHash = shellTrimInWorkspace(["git", "rev-parse", "--short", remoteRef]);
        if (remoteHash.length == 0) remoteHash = localHash;
        string behindStr = shellTrimInWorkspace(["git", "rev-list", "HEAD.." ~ remoteRef, "--count"]);
        long behindCount = 0;
        try { if (behindStr.length > 0) behindCount = to!long(behindStr); } catch (Exception) {}
        string changelogStr = shellTrimInWorkspace(["git", "log", "HEAD.." ~ remoteRef, "--oneline", "-n", "5"]);
        JSONValue[] changelogLines;
        if (changelogStr.length > 0) {
            foreach (ln; changelogStr.split("\n")) {
                string cleanLn = ln.strip();
                if (cleanLn.length > 0) changelogLines ~= JSONValue(cleanLn);
            }
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(fetchRes.status == 0);
        r["remote_url"] = JSONValue(g_cached_git_remote);
        r["branch"] = JSONValue(branch);
        r["local_hash"] = JSONValue(localHash);
        r["remote_hash"] = JSONValue(remoteHash);
        r["behind_count"] = JSONValue(behindCount);
        r["update_available"] = JSONValue(behindCount > 0);
        r["changelog"] = JSONValue(changelogStr);
        r["changelog_lines"] = JSONValue(changelogLines);
        if (fetchRes.status != 0) {
            r["fetch_warning"] = JSONValue(fetchRes.output.strip());
        }
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/system/update" || req.path == "/api/fleet/ota") && req.method == "POST") {
        {
            string authErr;
            int authCode = 401;
            if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode, ROLE_ADMIN)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        }
        flushDirtyRuntimeToSqlite();
        string cmd = "cd " ~ shQuote(WORKSPACE_ROOT) ~ " && MECH_SKIP_RESTART=1 ./update.sh 2>&1";
        auto res = executeShell(cmd);
        refreshGitInfoCache(true);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(res.status == 0);
        r["log"] = JSONValue(res.output);
        r["output"] = JSONValue(res.output);
        r["git_hash"] = JSONValue(g_cached_git_hash);
        r["git_commit"] = JSONValue(g_cached_git_hash);
        r["git_branch"] = JSONValue(g_cached_git_branch);
        if (res.status != 0) {
            r["restarting"] = JSONValue(false);
            r["error"] = JSONValue("Update or build failed (exit " ~ to!string(res.status) ~ ")");
            return HttpResponse.jsonVal(r, 500);
        }
        r["restarting"] = JSONValue(true);
        executeShell("nohup sh -c 'sleep 1 && (systemctl restart mech-studio.service 2>/dev/null || sudo -n systemctl restart mech-studio.service 2>/dev/null || pkill -HUP -f mech_studio_server 2>/dev/null)' >/dev/null 2>&1 &");
        return HttpResponse.jsonVal(r);
    }

    // Mech-Manager Fleet Orchestration routes (/api/fleet/*)
    if (req.path == "/api/fleet/status" && (req.method == "GET" || req.method == "POST")) {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetRpcRequest(req, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        JSONValue stJ = buildFleetStatusJson();
        string reqTok = extractRequestApiToken(req);
        if (reqTok.length >= 16 && ((g_manager_token.strip().length >= 16 && constantTimeEquals(reqTok, g_manager_token.strip())) || (g_local_api_token.length >= 16 && constantTimeEquals(reqTok, g_local_api_token)))) {
            stJ["local_api_token"] = JSONValue(g_local_api_token);
        }
        return HttpResponse.jsonVal(stJ);
    }

    if (req.path == "/api/fleet/enroll" && req.method == "POST") {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        auto p = parseBodyJson(req);
        string mgrUrl = ("manager_url" in p) ? jStr(p, "manager_url").strip() : g_manager_url;
        string mgrTok = ("manager_token" in p) ? jStr(p, "manager_token").strip() : g_manager_token;
        string flRole = ("fleet_role" in p) ? jStr(p, "fleet_role").strip() : g_fleet_role;
        string assignedWgIp = jStr(p, "assigned_wg_ip", jStr(p, "wg_ip")).strip();
        if (flRole.length == 0) flRole = "edge_node";

        g_manager_url = mgrUrl;
        g_manager_token = mgrTok;
        g_fleet_role = flRole;
        if (assignedWgIp.length > 0) {
            g_wg_ip = assignedWgIp;
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                setSysKv(g_db, "manager_url", g_manager_url);
                setSysKv(g_db, "manager_token", g_manager_token);
                setSysKv(g_db, "fleet_role", g_fleet_role);
                if (assignedWgIp.length > 0) {
                    setSysKv(g_db, "wg_ip", g_wg_ip);
                }
                ensureLocalApiToken(g_db);
                ensureNodeFleetIdentity(g_db);
            }
        }
        string wgDiag;
        if (g_wg_ip.length > 0) {
            applyWireGuardMeshConfig(wgDiag);
        }
        rebuildCachedStateAndTelemetry();

        JSONValue r = buildFleetStatusJson();
        r["local_api_token"] = JSONValue(g_local_api_token);
        r["wg_public_key"] = JSONValue(g_wg_public_key);
        r["wg_ip"] = JSONValue(g_wg_ip);
        if (wgDiag.length > 0) r["wg_status"] = JSONValue(wgDiag);
        r["status"] = buildFleetStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/fleet/plc_control") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        auto p = parseBodyJson(req);
        string act = jStr(p, "action", jStr(p, "cmd")).strip().toLower();
        if (act == "run" || act == "start" || act == "resume") {
            string rejCode, rejReason;
            if (!trySetPlcCyclicState(true, false, rejCode, rejReason, "FLEET_RUN")) {
                JSONValue rej = parseJSON("{}");
                rej["ok"] = JSONValue(false);
                rej["error_code"] = JSONValue(rejCode);
                rej["error"] = JSONValue(rejReason);
                return HttpResponse.jsonVal(rej, 409);
            }
            syncAllTaskThreads();
            rebuildCachedStateAndTelemetry();
            return HttpResponse.json(format(`{"ok":true,"action":"run","plc_running":%s}`, g_cyclic_enabled ? "true" : "false"));
        } else if (act == "pause" || act == "stop" || act == "halt") {
            setPlcCyclicState(false, false, "FLEET_PAUSE");
            syncAllTaskThreads();
            rebuildCachedStateAndTelemetry();
            return HttpResponse.json(`{"ok":true,"action":"pause","plc_running":false}`);
        } else if (act == "safe_mode") {
            setPlcCyclicState(false, true, "FLEET_SAFE_MODE");
            syncAllTaskThreads();
            rebuildCachedStateAndTelemetry();
            return HttpResponse.json(`{"ok":true,"action":"safe_mode","plc_running":false,"safe_mode":true}`);
        } else if (act == "restart" || act == "reboot_service") {
            flushDirtyDataFramesShmSnapshot();
            flushDirtyRuntimeToSqlite();
            executeShell("nohup sh -c 'sleep 1 && (systemctl restart mech-studio.service 2>/dev/null || sudo -n systemctl restart mech-studio.service 2>/dev/null || pkill -HUP -f mech_studio_server 2>/dev/null)' >/dev/null 2>&1 &");
            return HttpResponse.json(`{"ok":true,"action":"restart","restarting":true}`);
        }
        return HttpResponse.json(`{"ok":false,"error":"Invalid action: expected run, pause, safe_mode, or restart"}`, 400);
    }

    if (req.path == "/api/fleet/sync_peers" && req.method == "POST") {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        auto p = parseBodyJson(req);
        JSONValue[] peersArr;
        if (p.type == JSONType.array) {
            peersArr = p.array;
        } else if (p.type == JSONType.object && "peers" in p && p["peers"].type == JSONType.array) {
            peersArr = p["peers"].array;
        } else if (p.type == JSONType.object && ("ip" in p || "address" in p || "physical_endpoint_ip" in p || "wg_ip" in p)) {
            peersArr = [p];
        }

        if (p.type == JSONType.object) {
            string topSelfWg = jStr(p, "self_wg_ip", jStr(p, "assigned_wg_ip")).strip();
            if (topSelfWg.length > 0) {
                g_wg_ip = topSelfWg;
                synchronized (g_db_mutex) {
                    if (g_db !is null) setSysKv(g_db, "wg_ip", g_wg_ip);
                }
            }
            if ("wg_enabled" in p) {
                g_wg_enabled = jBool(p, "wg_enabled", g_wg_enabled);
                synchronized (g_db_mutex) {
                    if (g_db !is null) setSysKv(g_db, "wg_enabled", g_wg_enabled ? "true" : "false");
                }
            }
        }

        string selfIp = detectHostPrimaryIp();
        string selfHost = getHostNameStr().toLower();
        long syncedCount = 0;

        foreach (item; peersArr) {
            if (item.type != JSONType.object) continue;
            string puuid = jStr(item, "node_uuid").strip();
            string pname = jStr(item, "hostname", jStr(item, "name")).strip();
            string physIp = jStr(item, "physical_endpoint_ip", jStr(item, "ip", jStr(item, "address"))).strip();
            string wgIp = jStr(item, "wg_ip").strip();
            string wgPub = jStr(item, "wg_public_key").strip();
            int wgPort = cast(int)jLong(item, "wg_listen_port", 51820);
            if (wgPort <= 0 || wgPort > 65535) wgPort = 51820;
            int pport = cast(int)jLong(item, "port", 12000);
            if (pport <= 0 || pport > 65535) pport = 12000;
            string ptok = jStr(item, "local_api_token", jStr(item, "api_token", jStr(item, "api_key"))).strip();
            string phal = jStr(item, "hal_profile", "NONE").strip();

            // Check if this entry represents THIS node itself (so Mech-Manager can push the whole roster to every node)
            bool isSelf = (puuid.length > 0 && puuid == g_node_uuid)
                || (wgPub.length > 0 && wgPub == g_wg_public_key)
                || (pname.length > 0 && pname.toLower() == selfHost)
                || (physIp.length > 0 && physIp == selfIp && (pname.length == 0 || pname.toLower() == selfHost));
            if (isSelf) {
                if (wgIp.length > 0) {
                    g_wg_ip = wgIp;
                    synchronized (g_db_mutex) {
                        if (g_db !is null) setSysKv(g_db, "wg_ip", g_wg_ip);
                    }
                }
                continue;
            }

            string cleanWgIp = wgIp;
            auto sl = cleanWgIp.indexOf('/');
            if (sl > 0) cleanWgIp = cleanWgIp[0 .. sl];

            string routeAddr = (g_wg_enabled && cleanWgIp.length > 0) ? cleanWgIp : (physIp.length > 0 ? physIp : cleanWgIp);
            if (routeAddr.length == 0) continue;
            if (pname.length == 0) pname = "peer_" ~ routeAddr.replace(".", "_");

            string desc = "Fleet Synced Peer (" ~ (phal.length ? phal : "MECH_PEER") ~ ")";
            bool matchedExisting = false;
            ensureDevicesMutex();
            auto syncSnap = () { synchronized (g_devices_mutex) return g_devices.dup; }();
            foreach (ref dv; syncSnap) {
                string da = dv.address.strip();
                if (da.startsWith("http://")) da = da[7 .. $];
                else if (da.startsWith("https://")) da = da[8 .. $];
                auto cl = da.indexOf(":");
                string daHost = (cl > 0 ? da[0 .. cl] : da).strip();
                if ((puuid.length > 0 && dv.node_uuid == puuid) ||
                    (physIp.length > 0 && (daHost == physIp || dv.physical_endpoint_ip == physIp)) ||
                    (cleanWgIp.length > 0 && (daHost == cleanWgIp || dv.wg_ip == cleanWgIp)) ||
                    dv.name.strip().toLower() == pname.toLower()) {
                    matchedExisting = true;
                    execActiveSql(format(
                        "UPDATE sys_devices SET address=%s, port=%d, api_key=%s, api_token=%s, paired=1, wg_ip=%s, physical_endpoint_ip=%s, wg_public_key=%s, wg_listen_port=%d, node_uuid=%s, hal_profile=%s, last_status='ONLINE', last_error='' WHERE name=%s;",
                        sqlQuote(routeAddr), pport, sqlQuote(ptok), sqlQuote(ptok),
                        sqlQuote(cleanWgIp), sqlQuote(physIp), sqlQuote(wgPub), wgPort,
                        sqlQuote(puuid), sqlQuote(phal), sqlQuote(dv.name)
                    ));
                }
            }
            if (!matchedExisting) {
                execActiveSql(format(
                    "INSERT INTO sys_devices (name, protocol, address, port, api_key, api_token, paired, headers_json, description, last_status, group_name, comm_method, local_iface, sub_protocol, wg_ip, physical_endpoint_ip, wg_public_key, wg_listen_port, node_uuid, hal_profile) VALUES (%s, 'MECH_PEER', %s, %d, %s, %s, 1, '{}', %s, 'ONLINE', 'GENERAL', 'ETHERNET', 'ANY', 'MECH_PEER', %s, %s, %s, %d, %s, %s) ON CONFLICT(name) DO UPDATE SET protocol='MECH_PEER', address=excluded.address, port=excluded.port, api_key=excluded.api_key, api_token=excluded.api_token, paired=1, description=CASE WHEN length(sys_devices.description)>0 THEN sys_devices.description ELSE excluded.description END, last_status='ONLINE', last_error='', sub_protocol='MECH_PEER', wg_ip=excluded.wg_ip, physical_endpoint_ip=excluded.physical_endpoint_ip, wg_public_key=excluded.wg_public_key, wg_listen_port=excluded.wg_listen_port, node_uuid=excluded.node_uuid, hal_profile=excluded.hal_profile;",
                    sqlQuote(pname), sqlQuote(routeAddr), pport, sqlQuote(ptok), sqlQuote(ptok), sqlQuote(desc),
                    sqlQuote(cleanWgIp), sqlQuote(physIp), sqlQuote(wgPub), wgPort, sqlQuote(puuid), sqlQuote(phal)
                ));
            }
            syncedCount++;
        }

        hydrateFromActiveDb(false);
        string wgDiag;
        bool wgOk = applyWireGuardMeshConfig(wgDiag);
        rpcClearAllPeerBackoffs();
        runDeviceLinkMonitorPass();
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();

        long devCnt = 0;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) { devCnt = cast(long)g_devices.length; }

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["synced_count"] = JSONValue(syncedCount);
        r["wg_ip"] = JSONValue(g_wg_ip);
        r["wg_enabled"] = JSONValue(g_wg_enabled);
        r["wg_ok"] = JSONValue(wgOk);
        r["wg_status"] = JSONValue(wgDiag);
        r["devices_count"] = JSONValue(devCnt);
        return HttpResponse.jsonVal(r);
    }


    if ((req.path == "/api/system/ram_limit" || req.path == "/api/system/settings" || req.path == "/api/hal/settings") && (req.method == "GET" || req.method == "POST")) {
        bool udpEnabled = isRemoteUdpIoListenerActive();
        if (req.method == "POST") {
            auto p = parseBodyJson(req);
            if ("sys_ram_limit_mb" in p || "ram_limit_mb" in p) {
                double lim = jDouble(p, "sys_ram_limit_mb", jDouble(p, "ram_limit_mb", g_sys_ram_limit_mb));
                setSysRamLimitMb(lim);
            }
            if ("safe_outputs_on_pause" in p) {
                bool reqSop = jBool(p, "safe_outputs_on_pause", g_safe_outputs_on_pause);
                g_safe_outputs_on_pause = reqSop;
                synchronized (g_db_mutex) {
                    if (g_db !is null) setSysKv(g_db, "safe_outputs_on_pause", reqSop ? "1" : "0");
                }
            }
            if ("hal_remote_udp_io_enabled" in p || "remote_udp_io_enabled" in p) {
                bool reqUdp = ("hal_remote_udp_io_enabled" in p)
                    ? jBool(p, "hal_remote_udp_io_enabled", false)
                    : jBool(p, "remote_udp_io_enabled", false);
                synchronized (g_db_mutex) {
                    if (g_db !is null) setSysKv(g_db, "hal_remote_udp_io_enabled", reqUdp ? "1" : "0");
                }
                syncRemoteUdpIoListener(reqUdp);
                udpEnabled = isRemoteUdpIoListenerActive();
            }
            rebuildCachedStateAndTelemetry();
        }
        double curRss = getProcessRssMb();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["sys_ram_limit_mb"] = JSONValue(g_sys_ram_limit_mb);
        r["sys_ram_mb"] = JSONValue(curRss);
        r["sys_ram_over_limit"] = JSONValue(curRss > g_sys_ram_limit_mb);
        r["sys_uptime_ms"] = JSONValue(getServiceUptimeMs());
        r["hal_remote_udp_io_enabled"] = JSONValue(udpEnabled);
        r["safe_outputs_on_pause"] = JSONValue(g_safe_outputs_on_pause);
        return HttpResponse.jsonVal(r);
    }


    if ((req.path == "/api/fleet/snapshot/export" || req.path == "/api/cartridge/export_json") && (req.method == "GET" || req.method == "POST")) {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        bool includeSecrets = false;
        if ("include_secrets" in req.queryParams) {
            string v = req.queryParams["include_secrets"].strip().toLower();
            includeSecrets = (v == "1" || v == "true" || v == "yes");
        } else if (req.method == "POST" && req.bodyStr.strip().length > 0) {
            auto p = parseBodyJson(req);
            includeSecrets = jBool(p, "include_secrets", false);
        }
        JSONValue snap = exportFleetSnapshotJson(includeSecrets);
        HttpResponse resp = HttpResponse.json(snap.toPrettyString(), 200);
        if (req.path == "/api/cartridge/export_json" || ("download" in req.queryParams)) {
            resp.extraHeaders["Content-Disposition"] = format("attachment; filename=\"%s.mech_cartridge.json\"", getHostNameStr().toLower());
        }
        return resp;
    }

    if ((req.path == "/api/fleet/snapshot/deploy" || req.path == "/api/cartridge/import_json") && req.method == "POST") {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        auto p = parseBodyJson(req);
        bool defaultPreserveHw = (req.path == "/api/fleet/snapshot/deploy");
        JSONValue res = deployFleetSnapshotJson(p, defaultPreserveHw);
        bool ok = ("ok" in res && res["ok"].type == JSONType.true_);
        return HttpResponse.jsonVal(res, ok ? 200 : 400);
    }


    matched = false;
    return HttpResponse.init;
}
