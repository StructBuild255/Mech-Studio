module storage.cartridge_hydrate;

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import core.stdc.string : strlen, memcpy;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, startsWith, endsWith, indexOf, replace, join;
import std.conv : to, octal;
import std.math : isFinite;
import std.json;
import std.format : format;
import std.file : exists, readText, write, copy, remove, dirEntries, SpanMode, getSize, isDir, mkdirRecurse;
import std.path : baseName, dirName, buildPath, buildNormalizedPath;
import std.digest.sha : sha1Of, sha256Of, SHA256, toHexString;
import std.digest.hmac : HMAC;
import std.process : execute, executeShell, pipeProcess, Redirect, wait;
import core.stdc.stdio : rename;
import core.sys.posix.strings : strncasecmp;
import core.sys.posix.fcntl : open, fcntl, F_SETFD, FD_CLOEXEC, O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC, F_GETFL, F_SETFL, O_RDWR, O_NOCTTY, O_NONBLOCK;
import core.sys.posix.sys.stat : chmod, fchmod, stat_t, stat;
import core.sys.posix.sys.socket;
import core.sys.posix.netinet.in_;
import core.sys.posix.arpa.inet : inet_addr, inet_pton;
import core.sys.posix.netdb : gethostbyname;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT, POLLERR, POLLHUP, POLLNVAL;
import core.sys.posix.unistd : posixClose = close, posixRead = read, posixWrite = write, posixFsync = fsync;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import shm_gvl;
import control_loops;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import scheduler;
import webapp_hmi;
import process_mapper;
import storage.schema_migrate;
import storage.snapshot_vault;
import storage.historian_outbox;

void archiveAndScrubLegacyDemoClutter(sqlite3* db) {
    if (db is null) return;
    if (getSysKv(db, "phase5_clean_scrub_v2", "") == "1") return;

    // Audit Pass 2: this destructive migration must only ever touch a cartridge that really
    // contains the legacy demo blocks. A production cartridge (e.g. a live thermostat with a
    // THERMOSTAT task / thermostat_ctrl block / retentive setpoints) is marked migrated and
    // left untouched.
    {
        long demoCount = 0;
        sqlite3_stmt* dStmt = null;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM logic_blocks WHERE name IN ('fast_can_io','discord_post','hello_world','serial_poller','karbon_dio_ctrl','obd_speed_poller','obd_utils');", -1, &dStmt, null) == SQLITE_OK) {
            if (sqlite3_step(dStmt) == SQLITE_ROW) demoCount = sqlite3_column_int64(dStmt, 0);
            sqlite3_finalize(dStmt);
        }
        if (demoCount == 0) {
            setSysKv(db, "phase4_clean_scrub_v1", "1");
            setSysKv(db, "phase5_clean_scrub_v2", "1");
            return;
        }
    }

    // 1. Archive existing blocks, tasks, globals, and families to /opt/MechStudio/examples/thermostat_demo.mech_cartridge.json
    try {
        string exDir = buildPath(WORKSPACE_ROOT, "examples");
        if (!exists(exDir)) mkdirRecurse(exDir);
        string archivePath = buildPath(exDir, "thermostat_demo.mech_cartridge.json");
        if (!exists(archivePath)) {
            JSONValue root = parseJSON("{}");
            root["format"] = JSONValue("MECH_STUDIO_CARTRIDGE_ARCHIVE_V1");
            root["archived_at"] = JSONValue(nowTimeStr());

            JSONValue[] globs;
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(db, "SELECT name, var_type, value_str, persistent, description FROM sys_globals;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    JSONValue g = parseJSON("{}");
                    g["name"] = JSONValue(colText(stmt, 0));
                    g["var_type"] = JSONValue(colText(stmt, 1));
                    g["value_str"] = JSONValue(colText(stmt, 2));
                    g["persistent"] = JSONValue(sqlite3_column_int(stmt, 3));
                    g["description"] = JSONValue(colText(stmt, 4));
                    globs ~= g;
                }
                sqlite3_finalize(stmt);
            }
            root["globals"] = JSONValue(globs);

            JSONValue[] blks;
            if (sqlite3_prepare_v2(db, "SELECT name, block_type, family, params_spec, task_name, task_order, description, code FROM logic_blocks;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    JSONValue b = parseJSON("{}");
                    b["name"] = JSONValue(colText(stmt, 0));
                    b["block_type"] = JSONValue(colText(stmt, 1));
                    b["family"] = JSONValue(colText(stmt, 2));
                    b["params_spec"] = JSONValue(colText(stmt, 3));
                    b["task_name"] = JSONValue(colText(stmt, 4));
                    b["task_order"] = JSONValue(sqlite3_column_int(stmt, 5));
                    b["description"] = JSONValue(colText(stmt, 6));
                    b["code"] = JSONValue(colText(stmt, 7));
                    blks ~= b;
                }
                sqlite3_finalize(stmt);
            }
            root["blocks"] = JSONValue(blks);

            JSONValue[] tsks;
            if (sqlite3_prepare_v2(db, "SELECT task_name, interval_ms, display_unit, priority, enabled, description FROM plc_tasks;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    JSONValue t = parseJSON("{}");
                    t["task_name"] = JSONValue(colText(stmt, 0));
                    t["interval_ms"] = JSONValue(sqlite3_column_double(stmt, 1));
                    t["display_unit"] = JSONValue(colText(stmt, 2));
                    t["priority"] = JSONValue(sqlite3_column_int(stmt, 3));
                    t["enabled"] = JSONValue(sqlite3_column_int(stmt, 4));
                    t["description"] = JSONValue(colText(stmt, 5));
                    tsks ~= t;
                }
                sqlite3_finalize(stmt);
            }
            root["tasks"] = JSONValue(tsks);

            write(archivePath, root.toPrettyString());
        }
    } catch (Exception) {}

    // 2. Scrub cluttered demo/test blocks, extra families, test tasks, and non-system test globals
    execSql(db, "DELETE FROM logic_blocks WHERE name IN ('fast_can_io','discord_post','hello_world','serial_poller','karbon_dio_ctrl','obd_speed_poller','obd_utils','thermostat_ctrl');");
    execSql(db, "DELETE FROM sys_families WHERE name IN ('CAN_CONTROL','DISCORD','OBD','THERMOSTAT','GENERAL');");
    execSql(db, "DELETE FROM plc_tasks WHERE task_name IN ('FAST_CAN_IO','TRUCK_OBD_POLL','DISCORD TEST','THERMOSTAT','UPDATE_ATM_DATA');");
    execSql(db, "DELETE FROM sys_globals WHERE name NOT LIKE 'sys_%' AND name NOT LIKE 'gps_%' AND name != 'loop_ticks' AND upper(COALESCE(family, '')) NOT IN ('QUEUE', 'AXIS', 'MOTION', 'CYL', 'MOVER', 'LOOP');");
    execSql(db, "DELETE FROM sys_watchers;");
    execSql(db, "DELETE FROM hal_primitives WHERE name NOT IN ('Karbon_300', 'Dell_Edge_Gateway_3001', 'Dell_Latitude_7212', 'Panasonic_Toughpad_FZG1', 'Beckhoff_CX2030');");

    // 3. Default to NONE (UNCONFIGURED) until user explicitly initializes a hardware board
    execSql(db, "DELETE FROM hal_io_points;");
    setSysKv(db, "hal_target_profile", "NONE");
    setSysKv(db, "hal_initialized", "0");
    setSysKv(db, "phase4_clean_scrub_v1", "1");
    setSysKv(db, "phase5_clean_scrub_v2", "1");
}

/// Reload configuration tables from the active SQLite cartridge.
///
/// Audit Pass 2: `fullRuntime = true` (boot / cartridge switch ONLY) wipes and rebuilds the
/// live runtime: /dev/shm GVL values + slot indices, forces, watchers, Function Blocks
/// (dropping every compiled .so handle), Master Tasks (orphaning every task OS thread),
/// controllers, HAL I/O, processes. It MUST be followed by syncAllTaskThreads().
/// Previously every Device / Allocation / Package / AI / Geofence save from the IDE called
/// this full reset at runtime: live non-retentive values reverted to initial values, all
/// task threads silently exited (generation mismatch) and stayed dead, and every block was
/// recompiled with ldc2 on its next scan. Those routes now use `fullRuntime = false`, which
/// only reloads allocations, devices, AI models, geofences and packages.
void hydrateFromActiveDb(bool fullRuntime = true) {
    synchronized (g_db_mutex) {
        if (g_db is null) return;

        if (!fullRuntime) {
            // Config-only reload: hardware allocations (normally part of section 7)
            synchronized (g_hal_mutex) {
                g_allocations = [];
                sqlite3_stmt* aStmt = null;
                if (sqlite3_prepare_v2(g_db, "SELECT id, resource_type, identifier, assigned_role, notes FROM sys_allocations;", -1, &aStmt, null) == SQLITE_OK) {
                    while (sqlite3_step(aStmt) == SQLITE_ROW) {
                        g_allocations ~= HwAllocation(
                            sqlite3_column_int64(aStmt, 0),
                            colText(aStmt, 1),
                            colText(aStmt, 2),
                            colText(aStmt, 3),
                            colText(aStmt, 4)
                        );
                    }
                    sqlite3_finalize(aStmt);
                }
            }
        }

        if (fullRuntime) {
        initSchemaOnDb(g_db);
        archiveAndScrubLegacyDemoClutter(g_db);
        execSql(g_db, "DELETE FROM sys_dataframes WHERE lower(name) LIKE '%_pipeline' AND lower(substr(name, 1, length(name)-9)) NOT IN (SELECT COALESCE(lower(process_id), '') FROM sys_processes);");
        execSql(g_db, "DELETE FROM sys_globals WHERE lower(name) LIKE '%_pipeline' AND lower(substr(name, 1, length(name)-9)) NOT IN (SELECT COALESCE(lower(process_id), '') FROM sys_processes);");
        if (getSysKv(g_db, "pass3_demo_proc_scrub_v2") != "1") {
            execSql(g_db, "DELETE FROM sys_processes WHERE process_id IN ('door_wrapper_line', 'multi_stage_orchestrator', 'thermal_zone_purge');");
            execSql(g_db, "DELETE FROM sys_dataframes WHERE name IN ('door_wrapper_line_pipeline', 'multi_stage_orchestrator_pipeline', 'thermal_zone_purge_pipeline') OR lower(name) LIKE '%_pipeline';");
            execSql(g_db, "DELETE FROM sys_globals WHERE lower(name) IN ('photo_eye', 'doors_completed', 'door_wrapper_line_pipeline', 'stage_gate_ready', 'units_completed', 'multi_stage_orchestrator_pipeline', 'batches_completed', 'thermal_zone_purge_pipeline', 'active_units') OR upper(COALESCE(family, '')) IN ('WRAPPER', 'THERMAL', 'PROCESS');");
            execSql(g_db, "DELETE FROM sys_families WHERE upper(COALESCE(name, '')) IN ('WRAPPER', 'THERMAL', 'PROCESS') AND upper(COALESCE(name, '')) NOT IN (SELECT DISTINCT COALESCE(upper(family), 'GENERAL') FROM logic_blocks) AND upper(COALESCE(name, '')) NOT IN (SELECT DISTINCT COALESCE(upper(family), 'GENERAL') FROM sys_globals);");
            execSql(g_db, "UPDATE logic_blocks SET last_author = 'admin' WHERE lower(last_author) != 'admin';");
            execSql(g_db, "UPDATE sys_api_keys SET key_token = 'mech_fleet_default_key' WHERE key_token LIKE '%_130%';");
            execSql(g_db, "UPDATE sys_gps_config SET sim_lat = 0.0, sim_lon = 0.0, sim_alt_ft = 0.0, sim_speed_mph = 0.0 WHERE abs(sim_lat) > 30.0 AND abs(sim_lon) > 90.0;");
            setSysKv(g_db, "pass3_demo_proc_scrub_v2", "1");
        }
        execSql(g_db, "DELETE FROM sys_families WHERE upper(COALESCE(name, '')) IN ('WRAPPER', 'THERMAL', 'PROCESS') AND upper(COALESCE(name, '')) NOT IN (SELECT DISTINCT COALESCE(upper(family), 'GENERAL') FROM logic_blocks) AND upper(COALESCE(name, '')) NOT IN (SELECT DISTINCT COALESCE(upper(family), 'GENERAL') FROM sys_globals) AND upper(COALESCE(name, '')) NOT IN (SELECT DISTINCT COALESCE(upper(family), 'PROCESS') FROM sys_processes);");
        resetShmGlobals();

        // 1. Hydrate sys_globals strictly in creation order (rowid). Pass 3: the old
        //    "non-int types first" ordering moved every runtime-created int global to a new slot
        //    on its first reboot, invalidating every cached .so that referenced it.
        {
            // Scrub any legacy stripped MOTION.* duplicate rows lacking an AXIS<n>./ECAT. prefix
            execSql(g_db, "DELETE FROM sys_globals WHERE upper(family) = 'MOTION' AND instr(name, '.') = 0;");
            execSql(g_db, "DELETE FROM sys_globals WHERE rowid IN (SELECT g1.rowid FROM sys_globals g1 JOIN sys_globals g2 ON upper(g1.family) = upper(g2.family) AND lower(g1.name) = lower(g2.name) AND g1.rowid != g2.rowid WHERE (lower(g1.var_type) = 'int' AND lower(g2.var_type) != 'int') OR (lower(g1.var_type) = lower(g2.var_type) AND g1.rowid < g2.rowid));");
            execSql(g_db, "UPDATE sys_globals SET var_type='time', value_str='08:00', initial_value='08:00' WHERE lower(name)='offtime' AND lower(var_type)='int' AND (value_str='0' OR value_str='');");
            sqlite3_stmt* stmt = null;
            string sql = "SELECT name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, COALESCE(access_scope, 'private'), COALESCE(writer_owner, 'ANY'), COALESCE(bob_exposure, 'EXCLUDED'), COALESCE(bob_min_tier, 1) FROM sys_globals ORDER BY rowid ASC;";
            if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    string nm = colText(stmt, 0);
                    string vt = colText(stmt, 1);
                    string valStr = colText(stmt, 2);
                    int pers = sqlite3_column_int(stmt, 3);
                    string desc = colText(stmt, 4);
                    string upd = colText(stmt, 5);
                    string initVal = colText(stmt, 6);
                    int staleMs = sqlite3_column_int(stmt, 7);
                    string fam = normalizeFamilyStr(colText(stmt, 8));
                    string accScope = normalizeAccessScope(colText(stmt, 9));
                    string wOwner = normalizeWriterOwnerStr(colText(stmt, 10));
                    string bobExp = normalizeGlobalBobExposure(colText(stmt, 11));
                    int bobTier = clampGlobalBobMinTier(sqlite3_column_int(stmt, 12));
                    string bootVal = (!pers && initVal.strip().length > 0) ? initVal : valStr;
                    registerOrUpdateGlobal(nm, vt, bootVal, pers, desc, upd, initVal, staleMs, false, false, fam, accScope, wOwner, bobExp, bobTier);
                }
                sqlite3_finalize(stmt);
            }
            // Every slot registered so far came from a sys_globals row
            synchronized (g_gvl_mutex) {
                auto rwmHyd = ensureGlobalMetaRwMutex();
                if (rwmHyd !is null) rwmHyd.writer.lock();
                scope(exit) if (rwmHyd !is null) rwmHyd.writer.unlock();
                uint hc = g_mech_shm !is null ? g_mech_shm.header.num_globals : 0;
                if (hc > MECH_MAX_GLOBALS) hc = MECH_MAX_GLOBALS;
                for (uint hi = 0; hi < hc; hi++) g_global_meta[hi].in_db = true;
            }
        }
        {
            string rawSafePause = getSysKv(g_db, "safe_outputs_on_pause", "1").strip().toLower();
            g_safe_outputs_on_pause = !(rawSafePause == "0" || rawSafePause == "false" || rawSafePause == "off");
        }
        ensureSystemGlobalsInShm();
        ensureResilienceSystemGlobals();
        {
            import runtime.job_queue : ensureQueueGlobalsInShm, syncQueueStateToShm;
            import runtime.axis_supervisor : hydrateAxisSupervisorFromDb;
            import runtime.equipment_bundles : hydrateEquipmentBundlesFromDb;
            import runtime.control_plane : hydrateControlPlaneFromDb;
            ensureQueueGlobalsInShm(g_db);
            syncQueueStateToShm(g_db);
            hydrateAxisSupervisorFromDb(g_db, false);
            hydrateEquipmentBundlesFromDb(g_db, false);
            hydrateControlPlaneFromDb(g_db);
        }

        // 2. Hydrate sys_families
        {
            FamilyDef[] newFamilies;
            bool hasQueueFam = false;
            bool hasAxisFam  = false;
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(g_db, "SELECT name, description FROM sys_families;", -1, &stmt, null) == SQLITE_OK) {
                scope(exit) if (stmt !is null) sqlite3_finalize(stmt);
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    string fn = colText(stmt, 0);
                    string upFn = fn.strip().toUpper();
                    if (upFn == "QUEUE") hasQueueFam = true;
                    if (upFn == "AXIS")  hasAxisFam  = true;
                    newFamilies ~= FamilyDef(fn, colText(stmt, 1));
                }
            }
            if (!hasQueueFam) {
                newFamilies ~= FamilyDef("QUEUE", "ERP / Barcode Cut-List & Job Queue");
            }
            if (!hasAxisFam) {
                newFamilies ~= FamilyDef("AXIS", "Declarative Setpoint-Chasing Axis Supervisor tags");
            }
            synchronized (g_block_mutex) {
                g_families = newFamilies;
            }
            {
                import runtime.equipment_bundles : hydrateEquipmentBundlesFromDb;
                import runtime.patchbay : hydratePatchbayHardwareNodesFromDb;
                hydrateEquipmentBundlesFromDb(g_db, false);
                hydratePatchbayHardwareNodesFromDb(g_db, false);
            }
        }

        // 3. Hydrate sys_watchers
        {
            synchronized (g_gvl_mutex) {
                g_watchers = [];
                sqlite3_stmt* stmt = null;
                if (sqlite3_prepare_v2(g_db, "SELECT id, name, var_name, condition, threshold, target_block, enabled, trigger_count, last_triggered FROM sys_watchers;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        WatcherRuntime w;
                        w.id = sqlite3_column_int64(stmt, 0);
                        w.name = colText(stmt, 1);
                        w.var_name = colText(stmt, 2);
                        w.condition = colText(stmt, 3);
                        w.threshold = colText(stmt, 4);
                        w.target_block = colText(stmt, 5);
                        w.enabled = sqlite3_column_int(stmt, 6) != 0;
                        w.trigger_count = sqlite3_column_int64(stmt, 7);
                        w.last_triggered = colText(stmt, 8);
                        g_watchers ~= w;
                    }
                    sqlite3_finalize(stmt);
                }
            }
        }

        // 4. Hydrate logic_blocks & auto-migrate any legacy PYTHON blocks to DLANG
        {
            if (fullRuntime) {
                purgeStaleBlockBuildArtifacts();
            }
            synchronized (g_block_mutex) {
                LogicBlock[string] prevByName;
                if (!fullRuntime) {
                    foreach (ref prevB; g_blocks) {
                        prevByName[prevB.name] = prevB;
                    }
                } else {
                    // Defer dlclose of every previously loaded block .so (task threads may still be inside them)
                    foreach (ref oldBlk; g_blocks) {
                        if (oldBlk.dl_handle !is null || oldBlk.so_path.length > 0) {
                            retireDlHandle(oldBlk.dl_handle, oldBlk.so_path, oldBlk.active_calls);
                        }
                    }
                }
                g_blocks = [];
                bool[string] seenBlockIds;
                string[string] backfillIds;
                bool[string] reusedPrevHandle;
                sqlite3_stmt* stmt = null;
                string sql = "SELECT name, block_type, family, category, parent_block, params_spec, task_name, task_order, trigger_mode, enabled, description, code, current_rev, last_author, last_run, last_status, last_output, last_duration_ms, run_count, params_json, compiled_blob, abi_tag, params, compiled_sig, COALESCE(block_id, ''), COALESCE(allow_remote_rpc, 0), COALESCE(faulted, 0), COALESCE(last_error, ''), COALESCE(bob_exposure, 'EXCLUDED'), COALESCE(bob_min_tier, 1), COALESCE(bob_require_confirm, 0), COALESCE(bob_spoken_alias, ''), COALESCE(execution_class, 'MACHINE_ACTUATION') FROM logic_blocks ORDER BY task_order ASC, name ASC;";
                if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        LogicBlock b;
                        b.name = colText(stmt, 0);
                        string rawType = colText(stmt, 1);
                        b.block_type = normalizeBlockType(rawType);
                        b.family = colText(stmt, 2);
                        b.category = colText(stmt, 3);
                        b.parent_block = colText(stmt, 4);
                        b.params_spec = colText(stmt, 5);
                        b.task_name = colText(stmt, 6);
                        b.task_order = sqlite3_column_int(stmt, 7);
                        b.trigger_mode = colText(stmt, 8);
                        b.enabled = sqlite3_column_int(stmt, 9) != 0;
                        b.description = colText(stmt, 10);
                        b.code = colText(stmt, 11);
                        b.current_rev = sqlite3_column_int(stmt, 12);
                        b.last_author = colText(stmt, 13);
                        b.last_run = colText(stmt, 14);
                        b.last_status = colText(stmt, 15);
                        b.last_output = colText(stmt, 16);
                        b.last_duration_ms = sqlite3_column_double(stmt, 17);
                        b.run_count = sqlite3_column_int64(stmt, 18);
                        b.params_json = colText(stmt, 19);
                        b.compiled_blob = colBlob(stmt, 20);
                        b.abi_tag = colText(stmt, 21);
                        b.params = colText(stmt, 22);
                        b.compiled_sig = colText(stmt, 23);
                        b.block_id = colText(stmt, 24).strip();
                        b.allow_remote_rpc = sqlite3_column_int(stmt, 25) != 0;
                        b.faulted = sqlite3_column_int(stmt, 26) != 0;
                        b.last_error = colText(stmt, 27);
                        b.bob_exposure = normalizeBlockBobExposure(colText(stmt, 28));
                        b.bob_min_tier = clampBlockBobMinTier(sqlite3_column_int(stmt, 29));
                        b.bob_require_confirm = sqlite3_column_int(stmt, 30) != 0;
                        b.bob_spoken_alias = colText(stmt, 31).strip();
                        b.execution_class = normalizeBlockExecutionClass(colText(stmt, 32));
                        if (b.block_id.length == 0 || (b.block_id in seenBlockIds) !is null) {
                            b.block_id = generateBlockId();
                            backfillIds[b.name] = b.block_id;
                        }
                        seenBlockIds[b.block_id] = true;
                        if (b.params.length == 0) b.params = b.params_spec;

                        if (rawType.toUpper().startsWith("PY") || (b.block_type == "DLANG" && looksLikeLegacyPythonCode(b.code))) {
                            b.block_type = "DLANG";
                            b.code = defaultDlangThermostatBlockCode(b.name);
                            b.compiled_blob = [];
                            b.abi_tag = "";
                            b.compiled_sig = "";
                            b.blob_dirty = true;
                        } else if (!fullRuntime) {
                            if (auto pb = b.name in prevByName) {
                                if (pb.dl_handle !is null && pb.entry_fn !is null &&
                                    pb.block_type == b.block_type && pb.code == b.code &&
                                    pb.params == b.params && pb.task_name == b.task_name &&
                                    pb.family == b.family && pb.compiled_sig.length > 0 &&
                                    pb.compiled_sig == b.compiled_sig) {
                                    b.dl_handle = pb.dl_handle;
                                    b.entry_fn = pb.entry_fn;
                                    b.active_calls = pb.active_calls;
                                    b.so_path = pb.so_path;
                                    reusedPrevHandle[b.name] = true;
                                }
                            }
                        }
                        g_blocks ~= b;
                    }
                    sqlite3_finalize(stmt);
                }
                if (!fullRuntime) {
                    foreach (pName, ref oldBlk; prevByName) {
                        if ((pName in reusedPrevHandle) is null) {
                            if (oldBlk.dl_handle !is null || oldBlk.so_path.length > 0) {
                                retireDlHandle(oldBlk.dl_handle, oldBlk.so_path, oldBlk.active_calls);
                            }
                        }
                    }
                }
                foreach (bName, bId; backfillIds) {
                    sqlite3_stmt* uStmt = null;
                    if (sqlite3_prepare_v2(g_db, "UPDATE logic_blocks SET block_id=?1 WHERE name=?2;", -1, &uStmt, null) == SQLITE_OK) {
                        sqlite3_bind_text(uStmt, 1, bId.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(uStmt, 2, bName.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(uStmt);
                        sqlite3_finalize(uStmt);
                    }
                }
            }
            // Persist any Python -> Dlang migration immediately
            execSql(g_db, "UPDATE logic_blocks SET block_type='DLANG' WHERE UPPER(block_type) LIKE 'PY%';");
        }

        // 5. Hydrate plc_tasks
        {
            if (fullRuntime) {
                execSql(g_db, "UPDATE plc_tasks SET consec_faults=0, status='OK' WHERE status='FAULT' OR consec_faults > 0;");
            }
            synchronized (g_task_mutex) {
                g_tasks = [];
                sqlite3_stmt* stmt = null;
                string sql = "SELECT task_name, interval_ms, display_unit, schedule_at, priority, enabled, description, last_cycle_ms, cycle_count, last_run, max_consec_faults, consec_faults, on_fault_block, overrun_count, status, cpu_core, owned_families FROM plc_tasks ORDER BY priority ASC, task_name ASC;";
                if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        PlcTask t;
                        t.task_name = colText(stmt, 0);
                        t.interval_ms = sqlite3_column_double(stmt, 1);
                        t.display_unit = colText(stmt, 2);
                        t.schedule_at = colText(stmt, 3);
                        t.priority = sqlite3_column_int(stmt, 4);
                        t.enabled = sqlite3_column_int(stmt, 5) != 0;
                        t.description = colText(stmt, 6);
                        t.last_cycle_ms = sqlite3_column_double(stmt, 7);
                        t.cycle_count = sqlite3_column_int64(stmt, 8);
                        t.last_run = colText(stmt, 9);
                        t.max_consec_faults = sqlite3_column_int(stmt, 10);
                        t.consec_faults = fullRuntime ? 0 : sqlite3_column_int(stmt, 11);
                        t.on_fault_block = colText(stmt, 12);
                        t.overrun_count = sqlite3_column_int(stmt, 13);
                        t.exceed_count = t.overrun_count;
                        t.status = colText(stmt, 14);
                        if (fullRuntime && (t.status == "FAULT" || t.status.length == 0)) {
                            t.status = "OK";
                        }
                        if (fullRuntime && t.last_cycle_ms > 1000.0) {
                            t.last_cycle_ms = 0.0;
                            t.max_cycle_ms = 0.0;
                        }
                        t.cpu_core = sqlite3_column_type(stmt, 15) == SQLITE_NULL ? -1 : sqlite3_column_int(stmt, 15);
                        t.owned_families = normalizeOwnedFamiliesCsv(colText(stmt, 16));
                        g_tasks ~= t;
                    }
                    sqlite3_finalize(stmt);
                }
            }
        }

        // 6. Hydrate sys_controllers
        {
            synchronized (g_ctrl_mutex) {
                g_controllers = [];
                sqlite3_stmt* stmt = null;
                string sql = "SELECT card_id, name, card_type, description, unit, enabled, pv_global, sp_global, out_global, time_unit, waypoints_json, assurance_max_dev, run_state, elapsed_sec, kp, ki, kd, direction, out_min, out_max, deadband, rise_rate_per_sec, fall_rate_per_sec, curve_mode, window_sec, min_on_sec, min_off_sec, min_dwell_sec, last_pv, last_sp, last_output, updated_at FROM sys_controllers;";
                if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        ControlCard c;
                        c.card_id = colText(stmt, 0);
                        c.name = colText(stmt, 1);
                        c.card_type = colText(stmt, 2);
                        c.description = colText(stmt, 3);
                        c.unit = colText(stmt, 4);
                        c.enabled = sqlite3_column_int(stmt, 5) != 0;
                        c.pv_global = colText(stmt, 6);
                        c.sp_global = colText(stmt, 7);
                        c.out_global = colText(stmt, 8);
                        c.time_unit = colText(stmt, 9);
                        c.waypoints_json = colText(stmt, 10);
                        c.waypoints = parseWaypointsJson(c.waypoints_json);
                        c.assurance_max_dev = sqlite3_column_double(stmt, 11);
                        c.run_state = colText(stmt, 12);
                        c.elapsed_sec = sqlite3_column_double(stmt, 13);
                        c.kp = sqlite3_column_double(stmt, 14);
                        c.ki = sqlite3_column_double(stmt, 15);
                        c.kd = sqlite3_column_double(stmt, 16);
                        c.direction = colText(stmt, 17);
                        c.out_min = sqlite3_column_double(stmt, 18);
                        c.out_max = sqlite3_column_double(stmt, 19);
                        c.deadband = sqlite3_column_double(stmt, 20);
                        c.rise_rate_per_sec = sqlite3_column_double(stmt, 21);
                        c.fall_rate_per_sec = sqlite3_column_double(stmt, 22);
                        c.curve_mode = colText(stmt, 23);
                        c.window_sec = sqlite3_column_double(stmt, 24);
                        c.min_on_sec = sqlite3_column_double(stmt, 25);
                        c.min_off_sec = sqlite3_column_double(stmt, 26);
                        c.min_dwell_sec = sqlite3_column_double(stmt, 27);
                        c.last_pv = sqlite3_column_double(stmt, 28);
                        c.last_sp = sqlite3_column_double(stmt, 29);
                        c.last_output = sqlite3_column_double(stmt, 30);
                        c.updated_at = colText(stmt, 31);
                        g_controllers ~= c;
                    }
                    sqlite3_finalize(stmt);
                }
                if (g_controllers.length == 0) {
                    ControlCard c1;
                    c1.card_id = "primary_heater_pid";
                    c1.name = "Primary Thermal Zone PID Controller";
                    c1.card_type = "PID";
                    c1.unit = "%";
                    c1.kp = 4.5; c1.ki = 0.25; c1.kd = 0.8;
                    g_controllers ~= c1;
                    saveControlCardToDb(c1);

                    ControlCard c2;
                    c2.card_id = "profile_step_soak";
                    c2.name = "Multi-Stage Ramp & Soak Target Curve";
                    c2.card_type = "PROFILE_CURVE";
                    c2.unit = "°F";
                    c2.time_unit = "SECONDS";
                    c2.waypoints_json = `[{"t":0,"y":70,"curve":"LINEAR","exp":2.0,"label":"Stage 1: Ambient"},{"t":10,"y":75,"curve":"S_CURVE","exp":2.0,"label":"Stage 2: Ramp"},{"t":30,"y":120,"curve":"STEP","exp":2.0,"label":"Stage 3: Soak Hold"}]`;
                    c2.waypoints = parseWaypointsJson(c2.waypoints_json);
                    g_controllers ~= c2;
                    saveControlCardToDb(c2);
                }
            }
        }

        // 7. Hydrate hal_io_points, sys_hal_ports, hal_primitives (Dedicated Board HAL Modules) & sys_allocations
        {
            // Restore custom HAL cartridges & initialize board OUTSIDE g_hal_mutex so initializeHalBoard()
            // never triggers g_hal_mutex -> ldc2 / g_gvl_mutex lock inversion or long lock hold times.
            {
                if (!exists("hal_build")) { try { mkdirRecurse("hal_build"); } catch (Exception) {} }
                sqlite3_stmt* profStmt = null;
                if (sqlite3_prepare_v2(g_db, "SELECT id, d_filename, d_source FROM sys_hal_profiles;", -1, &profStmt, null) == SQLITE_OK) {
                    while (sqlite3_step(profStmt) == SQLITE_ROW) {
                        string pid = colText(profStmt, 0);
                        string dfn = colText(profStmt, 1);
                        string dsrc = colText(profStmt, 2);
                        if (dfn.length > 0 && dsrc.strip().length > 0) {
                            string diskPath = buildPath("hal_build", dfn);
                            if (!exists(diskPath)) {
                                try { write(diskPath, dsrc); } catch (Exception) {}
                            }
                        }
                    }
                    sqlite3_finalize(profStmt);
                }
                discoverHalProfilesRegistry(true);
            }

            string rawSavedProf = getSysKv(g_db, "hal_target_profile", "NONE").strip();
            string rawInitFlag  = getSysKv(g_db, "hal_initialized", "0").strip().toLower();
            string normSaved    = normalizeHalProfileId(rawSavedProf);
            if (normSaved == "NONE" && detectHostHardwareProfile() == "PANASONIC_FZ_G1") {
                normSaved = "PANASONIC_FZ_G1";
                rawInitFlag = "1";
            }
            bool wantInit       = (rawInitFlag == "1" || rawInitFlag == "true") && normSaved != "NONE";

            if (!wantInit) {
                synchronized (g_hal_mutex) {
                    g_hal_io_mode = "NONE";
                    g_hal_initialized = false;
                    g_io_points = [];
                }
                setSysKv(g_db, "hal_target_profile", "NONE");
                setSysKv(g_db, "hal_initialized", "0");
                syncHalProfileGlobalAndBuf("NONE");
            } else {
                string[] bootDiag;
                initializeHalBoard(normSaved, bootDiag);
                setSysKv(g_db, "hal_target_profile", g_hal_io_mode);
                setSysKv(g_db, "hal_initialized", "1");
            }

            {
                sqlite3_stmt* insProfG = null;
                if (sqlite3_prepare_v2(g_db, "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES ('sys_hal_profile', 'str', ?1, 1, 'Active Host Hardware Target Profile (Read-Only Appliance Constant)', ?2, ?1, 0, 'GENERAL') ON CONFLICT(family, name) DO UPDATE SET value_str=excluded.value_str, initial_value=excluded.initial_value, updated_at=excluded.updated_at;", -1, &insProfG, null) == SQLITE_OK) {
                    sqlite3_bind_text(insProfG, 1, g_hal_io_mode.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(insProfG, 2, nowTimeStr().toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(insProfG);
                    sqlite3_finalize(insProfG);
                }
                int profSlot = getGlobalSlotIndex("GENERAL.sys_hal_profile");
                if (profSlot >= 0) {
                    markGlobalMetaInDb(profSlot, true);
                }
            }

            HalPrimitive[] primSnap;
            synchronized (g_hal_mutex) {
                sqlite3_stmt* stmt = null;
                HalIoPoint[] dbPts;
                {
                    string sql = "SELECT point, direction, mirror_global, description, bcm_pin, active_low, state, updated_at, fail_safe_mode, watchdog_global, io_type, driver_mode, target_block, target_hal_driver, target_hal_fn, target_device, on_payload, off_payload, hw_address, analog_value, unit, pin_mode, raw_counts FROM hal_io_points ORDER BY point ASC;";
                    if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                        while (sqlite3_step(stmt) == SQLITE_ROW) {
                            HalIoPoint pt;
                            pt.point = colText(stmt, 0);
                            pt.direction = colText(stmt, 1);
                            pt.mirror_global = normalizeCanonicalGlobalRef(colText(stmt, 2));
                            pt.description = colText(stmt, 3);
                            pt.bcm_pin = sqlite3_column_int(stmt, 4);
                            pt.active_low = sqlite3_column_int(stmt, 5);
                            pt.state = sqlite3_column_int(stmt, 6);
                            pt.updated_at = colText(stmt, 7);
                            pt.fail_safe_mode = colText(stmt, 8);
                            pt.watchdog_global = normalizeCanonicalGlobalRef(colText(stmt, 9));
                            pt.io_type = colText(stmt, 10);
                            pt.driver_mode = colText(stmt, 11);
                            pt.target_block = colText(stmt, 12);
                            pt.target_hal_driver = colText(stmt, 13);
                            pt.target_hal_fn = colText(stmt, 14);
                            pt.target_device = colText(stmt, 15);
                            pt.on_payload = colText(stmt, 16);
                            pt.off_payload = colText(stmt, 17);
                            pt.hw_address = colText(stmt, 18);
                            pt.analog_value = sqlite3_column_double(stmt, 19);
                            pt.unit = colText(stmt, 20);
                            pt.pin_mode = colText(stmt, 21);
                            pt.raw_counts = sqlite3_column_int(stmt, 22);
                            if (pt.pin_mode.strip().length == 0) {
                                if (pt.io_type == "AI") pt.pin_mode = "AnalogIn";
                                else if (pt.io_type == "AO") pt.pin_mode = "AnalogOut";
                                else if (pt.direction == "IN") pt.pin_mode = "DigitalIn";
                                else pt.pin_mode = "DigitalOut";
                            }
                            if (g_hal_io_mode == "DELL_GATEWAY_3001" && (pt.driver_mode == "AD5593R_I2C" || pt.driver_mode == "DELL_GATEWAY_3001" || pt.point.startsWith("IO_"))) {
                                setAd5593PinModeOnPoint(pt, pt.pin_mode);
                            }
                            dbPts ~= pt;
                        }
                        sqlite3_finalize(stmt);
                        stmt = null;
                    }
                }
                static bool isCustomOrVirtualDriverMode(string dmRaw) pure nothrow {
                    return dmRaw == "VIRTUAL_HAL" || dmRaw == "MODBUS_TCP" || dmRaw == "HTTP_POST" ||
                           dmRaw == "UDP_SEND" || dmRaw == "TCP_SEND" || dmRaw == "FUNCTION_BLOCK" ||
                           dmRaw == "HAL_DRIVER";
                }
                if (g_hal_initialized && g_hal_io_mode != "NONE") {
                    foreach (ref dbPt; dbPts) {
                        bool matched = false;
                        string dmUp = dbPt.driver_mode.strip().toUpper();
                        bool compatBoard = (normalizeHalProfileId(dmUp) == g_hal_io_mode) ||
                                           (g_hal_io_mode == "DELL_GATEWAY_3001" && dmUp == "AD5593R_I2C") ||
                                           (g_hal_io_mode == "ONLOGIC_KARBON_300" && dmUp == "KARBON_DIO");
                        for (size_t gi = 0; gi < g_io_points.length; gi++) {
                            if (g_io_points[gi].point == dbPt.point) {
                                matched = true;
                                if (compatBoard || isCustomOrVirtualDriverMode(dmUp)) {
                                    g_io_points[gi] = dbPt;
                                } else {
                                    g_io_points[gi].mirror_global = dbPt.mirror_global;
                                    g_io_points[gi].watchdog_global = dbPt.watchdog_global;
                                    g_io_points[gi].fail_safe_mode = dbPt.fail_safe_mode;
                                    if (dbPt.description.length > 0) g_io_points[gi].description = dbPt.description;
                                }
                                break;
                            }
                        }
                        if (!matched && (compatBoard || isCustomOrVirtualDriverMode(dmUp))) {
                            g_io_points ~= dbPt;
                        }
                    }
                    execSql(g_db, "DELETE FROM hal_io_points;");
                    foreach (ref pt; g_io_points) {
                        saveHalIoPointRow(g_db, pt);
                    }
                } else if (dbPts.length > 0) {
                    HalIoPoint[] customPts;
                    foreach (ref dbPt; dbPts) {
                        if (isCustomOrVirtualDriverMode(dbPt.driver_mode.strip().toUpper())) {
                            customPts ~= dbPt;
                        }
                    }
                    g_io_points = customPts;
                }

                // Hydrate sys_hal_ports -> g_port_configs
                g_port_configs = [];
                if (sqlite3_prepare_v2(g_db, "SELECT port_id, port_type, role, logical_alias, ipv4_cidr, gateway, dns, can_backend, can_bitrate, can_restart_ms, serial_mode, baud_rate, enabled, updated_at FROM sys_hal_ports ORDER BY port_id ASC;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        HalPortConfig pc;
                        pc.port_id = colText(stmt, 0);
                        pc.port_type = colText(stmt, 1);
                        pc.role = colText(stmt, 2);
                        pc.logical_alias = colText(stmt, 3);
                        pc.ipv4_cidr = colText(stmt, 4);
                        pc.gateway = colText(stmt, 5);
                        pc.dns = colText(stmt, 6);
                        pc.can_backend = colText(stmt, 7);
                        pc.can_bitrate = sqlite3_column_int(stmt, 8);
                        pc.can_restart_ms = sqlite3_column_int(stmt, 9);
                        pc.serial_mode = colText(stmt, 10);
                        pc.baud_rate = sqlite3_column_int(stmt, 11);
                        pc.enabled = sqlite3_column_int(stmt, 12) != 0;
                        pc.updated_at = colText(stmt, 13);
                        g_port_configs ~= pc;
                    }
                    sqlite3_finalize(stmt);
                }

                if (g_port_configs.length == 0) {
                    // Seed default 3x Ethernet NICs, CAN0, and DB9/ACM Serial ports
                    HalPortConfig[7] defPorts = [
                        HalPortConfig("enp2s0", "ETHERNET_NIC", "WAN_DHCP", "eth0", "DHCP", "", "8.8.8.8", "SOCKETCAN", 250000, 100, "RS-232", 115200, true, nowTimeStr()),
                        HalPortConfig("enp3s0", "ETHERNET_NIC", "PLC_STATIC", "eth1", "10.10.0.1/24", "", "", "SOCKETCAN", 250000, 100, "RS-232", 115200, true, nowTimeStr()),
                        HalPortConfig("enp4s0", "ETHERNET_NIC", "RAW_BRIDGE", "eth2", "192.168.100.1/24", "", "", "SOCKETCAN", 250000, 100, "RS-232", 115200, true, nowTimeStr()),
                        HalPortConfig("can0",   "CAN_BUS",      "CAN 2.0B / J1939 Fieldbus", "can0", "", "", "", "SOCKETCAN", 250000, 100, "RS-232", 115200, true, nowTimeStr()),
                        HalPortConfig("/dev/ttyS0",   "SERIAL_UART", "COM1 RS-232/422/485 DB9", "serial0", "", "", "", "SOCKETCAN", 250000, 100, "RS-485 Half-Duplex", 115200, true, nowTimeStr()),
                        HalPortConfig("/dev/ttyS1",   "SERIAL_UART", "COM2 RS-232/422/485 DB9", "serial1", "", "", "", "SOCKETCAN", 250000, 100, "RS-232", 115200, true, nowTimeStr()),
                        HalPortConfig("/dev/ttyACM0", "SERIAL_UART", "Karbon STM32 / USB-CDC Bridge", "serial_acm0", "", "", "", "SOCKETCAN", 250000, 100, "USB-CDC", 115200, true, nowTimeStr())
                    ];
                    foreach (ref dp; defPorts) {
                        g_port_configs ~= dp;
                        saveHalPortConfigRow(g_db, dp);
                    }
                }

                // Apply saved CAN & Serial configs to runtime handles
                foreach (ref pc; g_port_configs) {
                    if (pc.port_type == "CAN_BUS" && pc.port_id == "can0") {
                        g_can_backend = pc.can_backend.length ? pc.can_backend : "SOCKETCAN";
                        g_can_bitrate = pc.can_bitrate > 0 ? pc.can_bitrate : 250000;
                        g_can_restart_ms = pc.can_restart_ms > 0 ? pc.can_restart_ms : 100;
                    } else if (pc.port_type == "SERIAL_UART") {
                        for (int si = 0; si < 4; si++) {
                            if (g_serial_ports[si].logical_alias == pc.logical_alias || g_serial_ports[si].dev_path == pc.port_id) {
                                if (pc.port_id.startsWith("/dev/")) g_serial_ports[si].dev_path = pc.port_id;
                                if (pc.baud_rate > 0) g_serial_ports[si].baud = pc.baud_rate;
                                if (pc.serial_mode.length > 0) g_serial_ports[si].electrical_mode = pc.serial_mode;
                            }
                        }
                    }
                }

                // Load all persisted HAL primitives while ensuring the 2 Master Board-Specific Dlang HAL Modules
                // (Karbon_300 and Dell_Edge_Gateway_3001) are always present and up to date:
                foreach (ref oldHp; g_hal_primitives) {
                    if (oldHp.dl_handle !is null || oldHp.so_path.length > 0) {
                        retireDlHandle(oldHp.dl_handle, oldHp.so_path);
                    }
                }
                g_hal_primitives = [];
                if (sqlite3_prepare_v2(g_db, "SELECT name, hw_target, signature, description, code, last_status, last_output, lang, so_path, so_size_bytes, exported_funcs_json, latency_us, compiler_output FROM hal_primitives ORDER BY name ASC;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        HalPrimitive hp;
                        hp.name = colText(stmt, 0);
                        hp.hw_target = colText(stmt, 1);
                        hp.signature = colText(stmt, 2);
                        hp.description = colText(stmt, 3);
                        hp.code = colText(stmt, 4);
                        hp.last_status = colText(stmt, 5);
                        hp.last_output = colText(stmt, 6);
                        hp.lang = colText(stmt, 7);
                        hp.so_path = colText(stmt, 8);
                        hp.so_size_bytes = sqlite3_column_int64(stmt, 9);
                        hp.exported_funcs_json = colText(stmt, 10);
                        hp.latency_us = sqlite3_column_double(stmt, 11);
                        hp.compiler_output = colText(stmt, 12);
                        g_hal_primitives ~= hp;
                    }
                    sqlite3_finalize(stmt);
                }


                seedBuiltinEquipmentHalDrivers();

                g_allocations = [];
                if (sqlite3_prepare_v2(g_db, "SELECT id, resource_type, identifier, assigned_role, notes FROM sys_allocations;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        g_allocations ~= HwAllocation(
                            sqlite3_column_int64(stmt, 0),
                            colText(stmt, 1),
                            colText(stmt, 2),
                            colText(stmt, 3),
                            colText(stmt, 4)
                        );
                    }
                    sqlite3_finalize(stmt);
                }

                primSnap = g_hal_primitives.dup;
            }

            // F-18: Compile any HAL driver whose .so is missing or needs recompile OUTSIDE g_hal_mutex
            for (size_t i = 0; i < primSnap.length; i++) {
                string diskCacheSoPath = buildPath(resolveHalCacheDir(), format("lib%s.so", primSnap[i].name));
                if (!exists(diskCacheSoPath)) {
                    diskCacheSoPath = buildPath(WORKSPACE_ROOT, "hal_cache", format("lib%s.so", primSnap[i].name));
                }
                if (primSnap[i].last_status == "COMPILED_SO" && (primSnap[i].so_path.length == 0 || !exists(primSnap[i].so_path)) && exists(diskCacheSoPath)) {
                    try {
                        string buildDir = ensureSecureMechBuildDir();
                        ulong gen = nextSoBuildSeq();
                        string shmSoPath = format("%s/libhalprim_%s_%d.so", buildDir, primSnap[i].name, gen);
                        copy(diskCacheSoPath, shmSoPath);
                        primSnap[i].so_path = shmSoPath;
                    } catch (Exception) {}
                }
                if (primSnap[i].last_status != "COMPILED_SO" || primSnap[i].so_path.length == 0 || !exists(primSnap[i].so_path)) {
                    compileHalPrimitiveSo(primSnap[i]);
                }
            }

            synchronized (g_hal_mutex) {
                g_hal_primitives = primSnap;
            }

            foreach (ref hp; primSnap) {
                saveHalPrimitiveRow(g_db, hp);
            }

            // Also sync hal_primitives into any alternate *_core.sqlite and mech_studio.sqlite if separate
            string dataRoot = g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT;
            string[] altDbPaths = [buildPath(dataRoot, "mech_studio.sqlite")];
            try {
                foreach (de; dirEntries(dataRoot, "*_core.sqlite", SpanMode.shallow)) {
                    altDbPaths ~= de.name;
                }
            } catch (Exception) {}
            foreach (altPath; altDbPaths) {
                if (exists(altPath) && altPath != g_active_cartridge_path) {
                    sqlite3* adb = null;
                    if (sqlite3_open(altPath.toStringz(), &adb) == SQLITE_OK) {
                        initSchemaOnDb(adb);
                        foreach (ref hp; primSnap) {
                            saveHalPrimitiveRow(adb, hp);
                        }
                        sqlite3_close(adb);
                    }
                }
            }
            rebuildFastHalMirrorTable();
        }
        } // end if (fullRuntime): sections 1-7

        // 8. Hydrate sys_devices
        {
            DeviceDef[] newDevices;
            sqlite3_stmt* stmt = null;
            string sql = "SELECT name, protocol, address, port, api_key, headers_json, description, last_status, last_latency_ms, db_name, db_user, db_password, failover_enabled, failover_sqlite_file, auto_schema, spooled_count, tag_bindings_json, poll_enabled, poll_ms, last_raw_frame, last_frame_ts, macros_json, default_table, total_inserted, last_error, group_name, comm_method, local_iface, baud_rate, data_framing, line_term, station_id, sub_protocol, COALESCE(api_token, ''), COALESCE(paired, 0), COALESCE(wg_ip, ''), COALESCE(physical_endpoint_ip, ''), COALESCE(wg_public_key, ''), COALESCE(wg_listen_port, 51820), COALESCE(node_uuid, ''), COALESCE(hal_profile, ''), COALESCE(dtr_reset_on_open, 0) FROM sys_devices;";
            if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                scope(exit) if (stmt !is null) sqlite3_finalize(stmt);
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    DeviceDef d;
                    d.name = colText(stmt, 0);
                    d.protocol = colText(stmt, 1);
                    d.address = colText(stmt, 2);
                    d.port = sqlite3_column_int(stmt, 3);
                    d.api_key = colText(stmt, 4).strip();
                    d.headers_json = colText(stmt, 5);
                    d.description = colText(stmt, 6);
                    d.last_status = colText(stmt, 7);
                    d.last_latency_ms = sqlite3_column_double(stmt, 8);
                    d.db_name = colText(stmt, 9);
                    d.db_user = colText(stmt, 10);
                    d.db_password = colText(stmt, 11);
                    d.failover_enabled = sqlite3_column_int(stmt, 12) != 0;
                    d.failover_sqlite_file = colText(stmt, 13);
                    d.auto_schema = sqlite3_column_int(stmt, 14) != 0;
                    d.spooled_count = sqlite3_column_int(stmt, 15);
                    d.tag_bindings_json = colText(stmt, 16);
                    d.poll_enabled = sqlite3_column_int(stmt, 17);
                    d.poll_ms = sqlite3_column_int(stmt, 18);
                    d.last_raw_frame = colText(stmt, 19);
                    d.last_frame_ts = colText(stmt, 20);
                    d.macros_json = colText(stmt, 21);
                    d.default_table = colText(stmt, 22);
                    if (d.default_table.strip().length == 0) d.default_table = "telemetry_log";
                    d.total_inserted = sqlite3_column_int64(stmt, 23);
                    d.last_error = colText(stmt, 24);
                    d.group_name = colText(stmt, 25).strip().toUpper();
                    if (d.group_name.length == 0) d.group_name = "GENERAL";
                    d.comm_method = colText(stmt, 26).strip().toUpper();
                    d.local_iface = colText(stmt, 27).strip();
                    if (d.local_iface.length == 0) d.local_iface = "ANY";
                    d.baud_rate = sqlite3_column_int(stmt, 28);
                    if (d.baud_rate <= 0) d.baud_rate = (d.port > 300 ? d.port : 115200);
                    d.data_framing = colText(stmt, 29).strip().toUpper();
                    if (d.data_framing.length == 0) d.data_framing = "8N1";
                    d.line_term = colText(stmt, 30);
                    if (d.line_term.length == 0) d.line_term = "\\n";
                    d.station_id = sqlite3_column_int(stmt, 31);
                    if (d.station_id <= 0) d.station_id = 1;
                    d.sub_protocol = colText(stmt, 32).strip().toUpper();
                    d.api_token = colText(stmt, 33).strip();
                    if (d.api_token.length == 0 && d.api_key.length > 0 && d.api_key != "dev_bypass") {
                        d.api_token = d.api_key;
                    } else if (d.api_key.length == 0 && d.api_token.length > 0) {
                        d.api_key = d.api_token;
                    }
                    d.paired = (sqlite3_column_int(stmt, 34) != 0) || (d.api_token.length >= 16 && d.api_token != "dev_bypass");
                    d.wg_ip = colText(stmt, 35).strip();
                    d.physical_endpoint_ip = colText(stmt, 36).strip();
                    if (d.physical_endpoint_ip.length == 0 && !d.address.startsWith("10.77.0.") && !d.address.startsWith("/dev/") && !d.address.endsWith(".sqlite")) {
                        d.physical_endpoint_ip = d.address.strip();
                    }
                    d.wg_public_key = colText(stmt, 37).strip();
                    d.wg_listen_port = sqlite3_column_int(stmt, 38);
                    if (d.wg_listen_port <= 0) d.wg_listen_port = 51820;
                    d.node_uuid = colText(stmt, 39).strip();
                    d.hal_profile = colText(stmt, 40).strip();
                    d.dtr_reset_on_open = sqlite3_column_int(stmt, 41) != 0;
                    if (d.address.startsWith("/dev/")) {
                        synchronized (g_hal_mutex) {
                            for (int si = 0; si < 4; si++) {
                                if (g_serial_ports[si].dev_path == d.address) {
                                    g_serial_ports[si].dtr_reset_on_open = d.dtr_reset_on_open;
                                }
                            }
                        }
                    }

                    string pUp = d.protocol.strip().toUpper();
                    if (d.comm_method.length == 0) {
                        if (pUp == "USB_SERIAL" || d.address.indexOf("ttyUSB") >= 0 || d.address.indexOf("ttyACM") >= 0) {
                            d.comm_method = "USB";
                        } else if (pUp == "RS485_SERIAL" || pUp == "RS-485" || pUp == "MODBUS_RTU") {
                            d.comm_method = "RS-485";
                        } else if (pUp == "RS422_SERIAL" || pUp == "RS-422") {
                            d.comm_method = "RS-422";
                        } else if (pUp == "RS232_SERIAL" || pUp == "RS-232" || pUp == "SERIAL" || d.address.startsWith("/dev/tty")) {
                            d.comm_method = "RS-232";
                        } else {
                            d.comm_method = "ETHERNET";
                        }
                    }
                    if (d.sub_protocol.length == 0) {
                        if (pUp == "MECH_PEER") d.sub_protocol = "MECH_PEER";
                        else if (pUp == "MECHLINK") d.sub_protocol = "MECHLINK";
                        else if (pUp == "MECH_MINI") d.sub_protocol = "MECH_MINI";
                        else if (pUp == "MODBUS_TCP") d.sub_protocol = "MODBUS_TCP";
                        else if (pUp == "UDP_SOCKET" || pUp == "RAW_UDP") d.sub_protocol = "RAW_UDP";
                        else if (pUp == "TCP_SOCKET" || pUp == "RAW_TCP") d.sub_protocol = "RAW_TCP";
                        else if (pUp == "RS485_SERIAL" || pUp == "MODBUS_RTU") d.sub_protocol = "MODBUS_RTU";
                        else if (d.comm_method == "ETHERNET") d.sub_protocol = "MECH_PEER";
                        else d.sub_protocol = "RAW_SERIAL";
                    }
                    if (d.group_name != "GENERAL") {
                        synchronized (g_block_mutex) {
                            bool fExists = false;
                            foreach (ref f; g_families) {
                                if (f.name.toUpper() == d.group_name) { fExists = true; break; }
                            }
                            if (!fExists) g_families ~= FamilyDef(d.group_name, "");
                        }
                    }
                    if (d.protocol.toUpper() == "LOCAL_SQLITE") {
                        d.online = true;
                        d.last_seen_ms = nowMonoMs();
                        d.consec_failures = 0;
                    } else if (!fullRuntime) {
                        ensureDevicesMutex();
                        synchronized (g_devices_mutex) {
                            foreach (ref prevDev; g_devices) {
                                if (prevDev.name.toLower() == d.name.toLower() && prevDev.address == d.address && prevDev.port == d.port) {
                                    d.online = prevDev.online;
                                    d.last_seen_ms = prevDev.last_seen_ms;
                                    d.consec_failures = prevDev.consec_failures;
                                    d.serial_fd = prevDev.serial_fd;
                                    d.serial_inode = prevDev.serial_inode;
                                    break;
                                }
                            }
                        }
                    }
                    newDevices ~= d;
                }
            }
            ensureConnectorDataDirAndMigrate();
            execSql(g_db, "DELETE FROM sys_devices WHERE lower(name)='mech_studio' OR lower(db_name)='mech_studio.sqlite' OR lower(address)='mech_studio.sqlite';");
            DeviceDef[] filteredDevices;
            bool hasHistorian = false;
            string activeBaseLower = baseName(g_active_cartridge_path).toLower();
            foreach (ref dv; newDevices) {
                string nmLow = dv.name.strip().toLower();
                string dbLow = baseName(dv.db_name.strip()).toLower();
                string adLow = baseName(dv.address.strip()).toLower();
                if (nmLow == "mech_studio" || dbLow == "mech_studio.sqlite" || adLow == "mech_studio.sqlite" ||
                    (activeBaseLower.length > 0 && (dbLow == activeBaseLower || adLow == activeBaseLower))) {
                    continue;
                }
                if (nmLow == "local_historian") hasHistorian = true;
                filteredDevices ~= dv;
            }
            newDevices = filteredDevices;
            if (!hasHistorian) {
                DeviceDef lh;
                lh.name = "local_historian";
                lh.protocol = "LOCAL_SQLITE";
                lh.address = "local_historian.sqlite";
                lh.db_name = "local_historian.sqlite";
                lh.last_status = "ONLINE";
                lh.last_latency_ms = 0.2;
                lh.online = true;
                lh.last_seen_ms = nowMonoMs();
                lh.description = "Built-in Local SQLite WAL Time-Series Historian (sensor_telemetry)";
                newDevices ~= lh;
                execSql(g_db, "INSERT OR IGNORE INTO sys_devices (name, protocol, address, port, description, last_status, last_latency_ms, db_name) VALUES ('local_historian', 'LOCAL_SQLITE', 'local_historian.sqlite', 0, 'Built-in Local SQLite WAL Time-Series Historian (sensor_telemetry)', 'ONLINE', 0.2, 'local_historian.sqlite');");
            }
            ensureDevicesMutex();
            synchronized (g_device_serial_mutex) {
                synchronized (g_devices_mutex) {
                    foreach (ref oldDev; g_devices) {
                        if (oldDev.serial_fd < 0) continue;
                        bool keptFd = false;
                        foreach (ref newDev; newDevices) {
                            if (newDev.serial_fd == oldDev.serial_fd) {
                                keptFd = true;
                                break;
                            }
                        }
                        if (!keptFd) {
                            posixClose(oldDev.serial_fd);
                            oldDev.serial_fd = -1;
                        }
                    }
                    g_devices = newDevices;
                }
            }
        }
        if (fullRuntime) {
            import hal.hal_mech_mini : hydrateMechMiniFromDb;
            import hal.hal_mechlink : hydrateMechLinkFromDb;
            import runtime.autonomous_rules : hydrateAutonomousRulesFromDb, evaluateAutonomousRulesTick1Hz;
            hydrateMechMiniFromDb(g_db);
            hydrateMechLinkFromDb(g_db);
            hydrateAutonomousRulesFromDb(g_db);
            evaluateAutonomousRulesTick1Hz();
        }
        ensureHistorianMutex();
        bool needHistSeed = false;
        synchronized (g_historian_mutex) {
            needHistSeed = (fullRuntime && g_historian.row_count == 0);
        }
        if (needHistSeed) {
            logHistorianBatch();
        }

        ensureLocalApiToken(g_db);
        ensureNodeFleetIdentity(g_db);
        hydrateNicRolesFromDbLocked(g_db);
        if (fullRuntime) {
            restorePersistedFieldbusNicsAtStartup("");
        }
        refreshFieldIoRawIfIndicesCache();
        {
            import hal.hal_mech_mini : refreshMechMiniDedicatedNics;
            refreshMechMiniDedicatedNics();
        }
        {
            string udpRemoteIo = getSysKv(g_db, "hal_remote_udp_io_enabled", "0").strip().toLower();
            syncRemoteUdpIoListener(udpRemoteIo == "1" || udpRemoteIo == "true");
        }

        if (fullRuntime) {
        // 9. Hydrate sys_users, sys_sessions, sys_api_keys, security_logs
        {
            UserRecord[] loadedUsers;
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(g_db, "SELECT username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked FROM sys_users;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    loadedUsers ~= UserRecord(
                        colText(stmt, 0), colText(stmt, 1), colText(stmt, 2), colText(stmt, 3),
                        colText(stmt, 4), colText(stmt, 5), colText(stmt, 6),
                        sqlite3_column_int(stmt, 7), sqlite3_column_int(stmt, 8), sqlite3_column_int(stmt, 9)
                    );
                }
                sqlite3_finalize(stmt);
            }
            if (loadedUsers.length == 0) {
                ubyte[16] rndPw;
                bool gotCsprng = false;
                try {
                    int ufd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
                    if (ufd >= 0) {
                        scope(exit) posixClose(ufd);
                        if (posixRead(ufd, rndPw.ptr, rndPw.length) == rndPw.length) gotCsprng = true;
                    }
                } catch (Exception) {}
                string initAdminPass;
                if (gotCsprng) {
                    static immutable char[16] hexDig = "0123456789abcdef";
                    char[32] pwBuf;
                    foreach (idx, b; rndPw) {
                        pwBuf[idx * 2]     = hexDig[(b >> 4) & 0xF];
                        pwBuf[idx * 2 + 1] = hexDig[b & 0xF];
                    }
                    initAdminPass = "mech_" ~ pwBuf[0 .. 24].idup;
                } else {
                    auto dg = sha256Of(format("%s:%d:%s", nowTimeStr(), monotonicNs(), g_active_cartridge_path));
                    initAdminPass = "mech_" ~ toHexString(dg).idup.toLower()[0 .. 24];
                }

                UserRecord adm;
                adm.username = "admin";
                adm.password_hash = hashUserPasswordPbkdf2(initAdminPass, adm.salt);
                adm.role = "ADMIN";
                adm.theme = "dark";
                adm.created_at = nowTimeStr();
                adm.last_login = nowTimeStr();
                loadedUsers ~= adm;
                sqlite3_stmt* insAdm = null;
                if (sqlite3_prepare_v2(g_db, "INSERT OR IGNORE INTO sys_users (username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked) VALUES (?1, ?2, ?3, 'ADMIN', 'dark', ?4, ?4, 0, 5, 0);", -1, &insAdm, null) == SQLITE_OK) {
                    sqlite3_bind_text(insAdm, 1, adm.username.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(insAdm, 2, adm.password_hash.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(insAdm, 3, adm.salt.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(insAdm, 4, adm.created_at.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(insAdm);
                    sqlite3_finalize(insAdm);
                }
                if (getSysKv(g_db, "require_ui_login", "").strip().length == 0) {
                    setSysKv(g_db, "require_ui_login", "true");
                }
                string credDir = g_active_cartridge_path.length > 0 ? dirName(g_active_cartridge_path) : "";
                if (credDir.length == 0 || credDir == ".") {
                    string dataSub = buildPath(WORKSPACE_ROOT, "data");
                    credDir = exists(dataSub) ? dataSub : WORKSPACE_ROOT;
                }
                string credBody = format("username=admin\npassword=%s\ncreated_at=%s\n", initAdminPass, adm.created_at);
                writeStrict0600File(buildPath(credDir, ".initial_admin_credentials"), credBody);
                try {
                    import std.process : environment;
                    import core.sys.posix.unistd : geteuid, fchown;
                    import core.sys.posix.grp : getgrnam;
                    string etcCredPath = environment.get("MECH_STUDIO_ADMIN_CREDS_PATH", "").strip();
                    if (etcCredPath.length == 0 && geteuid() == 0 && exists("/etc/mech")) {
                        etcCredPath = "/etc/mech/studio-admin.credentials";
                    }
                    if (etcCredPath.length > 0) {
                        string etcDir = dirName(etcCredPath);
                        if (etcDir.length > 0 && !exists(etcDir)) mkdirRecurse(etcDir);
                        string tmpEtc = etcCredPath ~ ".tmp";
                        int efd = open(tmpEtc.toStringz(), O_CREAT | O_WRONLY | O_TRUNC | LINUX_O_CLOEXEC, octal!640);
                        if (efd >= 0) {
                            auto cbytes = cast(const(ubyte)[])credBody;
                            posixWrite(efd, cbytes.ptr, cbytes.length);
                            fchmod(efd, octal!640);
                            if (geteuid() == 0) {
                                auto gr = getgrnam("mech");
                                if (gr !is null) fchown(efd, 0, gr.gr_gid);
                            }
                            posixClose(efd);
                            rename(tmpEtc.toStringz(), etcCredPath.toStringz());
                        }
                    }
                } catch (Exception) {}
            }

            SessionRecord[] loadedSessions;
            ulong bootMonoMs = nowMonoMs();
            if (sqlite3_prepare_v2(g_db, "SELECT token, username, role, created_at, expires_at FROM sys_sessions;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    SessionRecord sr = SessionRecord(
                        colText(stmt, 0), colText(stmt, 1), colText(stmt, 2),
                        colText(stmt, 3), sqlite3_column_double(stmt, 4)
                    );
                    sr.created_mono_ms = bootMonoMs;
                    sr.last_seen_mono_ms = bootMonoMs;
                    sr.expires_mono_ms = bootMonoMs + 12UL * 3600UL * 1000UL;
                    loadedSessions ~= sr;
                    if (loadedSessions.length >= 256) break;
                }
                sqlite3_finalize(stmt);
            }

            ApiKeyRecord[] loadedKeys;
            if (sqlite3_prepare_v2(g_db, "SELECT id, name, key_prefix, key_hash, role, created_by, created_at, last_used, key_token FROM sys_api_keys;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    loadedKeys ~= ApiKeyRecord(
                        sqlite3_column_int64(stmt, 0), colText(stmt, 1), colText(stmt, 2),
                        colText(stmt, 3), colText(stmt, 8), colText(stmt, 4),
                        colText(stmt, 5), colText(stmt, 6), colText(stmt, 7)
                    );
                }
                sqlite3_finalize(stmt);
            }
            if (loadedKeys.length == 0) {
                ApiKeyRecord ak;
                ak.id = 1;
                ak.name = "node_local_token";
                ak.key_token = g_local_api_token;
                ak.key_prefix = g_local_api_token.length >= 8 ? g_local_api_token[0 .. 8] ~ "..." : "mech_tok...";
                ak.role = "ADMIN";
                ak.created_by = "system";
                ak.created_at = nowTimeStr();
                ak.last_used = "LIVE";
                loadedKeys ~= ak;
            }

            synchronized (ensureAuthMutex()) {
                g_users = loadedUsers;
                g_sessions = loadedSessions;
                g_api_keys = loadedKeys;
            }

            SecurityLogRecord[] loadedLogs;
            if (sqlite3_prepare_v2(g_db, "SELECT id, timestamp, username, action, detail FROM security_logs ORDER BY id DESC LIMIT 100;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    loadedLogs ~= SecurityLogRecord(
                        sqlite3_column_int64(stmt, 0), colText(stmt, 1), colText(stmt, 2),
                        colText(stmt, 3), colText(stmt, 4)
                    );
                }
                sqlite3_finalize(stmt);
            }
            synchronized (ensureAuditMutex()) {
                g_security_logs = loadedLogs;
            }
        }

        // 10. Hydrate sys_hmi & sys_webapps
        {
            sqlite3_stmt* stmt = null;
            synchronized (g_hmi_mutex) {
                g_hmi_cfg = parseJSON(defaultHmiConfigJsonStr());
                if (sqlite3_prepare_v2(g_db, "SELECT config_json, title, base_w, base_h, tabs_json, widgets_json, layout_cleared FROM sys_hmi WHERE id=1;", -1, &stmt, null) == SQLITE_OK) {
                    if (sqlite3_step(stmt) == SQLITE_ROW) {
                        string cj = colText(stmt, 0);
                        string titleCol = colText(stmt, 1);
                        int bwCol = sqlite3_column_int(stmt, 2);
                        int bhCol = sqlite3_column_int(stmt, 3);
                        string tabsCol = colText(stmt, 4);
                        string widgetsCol = colText(stmt, 5);
                        int clearedCol = sqlite3_column_int(stmt, 6);

                        bool hasExplicitCols = (widgetsCol.strip().length > 2 && widgetsCol.strip() != "[]") || clearedCol != 0;
                        if (cj.strip().length > 0) {
                            try {
                                g_hmi_cfg = parseJSON(cj);
                            } catch (Exception) {}
                        } else if (hasExplicitCols) {
                            g_hmi_cfg = parseJSON("{}");
                        }
                        if (g_hmi_cfg.type != JSONType.object) {
                            g_hmi_cfg = parseJSON(defaultHmiConfigJsonStr());
                        }
                        if (("title" !in g_hmi_cfg || g_hmi_cfg["title"].type != JSONType.string || g_hmi_cfg["title"].str.strip().length == 0) && titleCol.strip().length > 0) {
                            g_hmi_cfg["title"] = JSONValue(titleCol);
                        }
                        if ("base_w" !in g_hmi_cfg && bwCol > 0) g_hmi_cfg["base_w"] = JSONValue(bwCol);
                        if ("base_h" !in g_hmi_cfg && bhCol > 0) g_hmi_cfg["base_h"] = JSONValue(bhCol);
                        if (("tabs" !in g_hmi_cfg || g_hmi_cfg["tabs"].type != JSONType.array || g_hmi_cfg["tabs"].array.length == 0) && tabsCol.strip().length > 0) {
                            try { g_hmi_cfg["tabs"] = parseJSON(tabsCol); } catch (Exception) {}
                        }
                        if (("widgets" !in g_hmi_cfg || g_hmi_cfg["widgets"].type != JSONType.array || g_hmi_cfg["widgets"].array.length == 0) && widgetsCol.strip().length > 0) {
                            try { g_hmi_cfg["widgets"] = parseJSON(widgetsCol); } catch (Exception) {}
                        }
                        if ("layout_cleared" !in g_hmi_cfg) {
                            g_hmi_cfg["layout_cleared"] = JSONValue(clearedCol != 0);
                        }
                    }
                    sqlite3_finalize(stmt);
                }
                // Auto-heal v1.2.1/v1.2.2 motion-bench cartridges whose sys_hmi was overwritten by default Thermostat widgets
                {
                    string bpTag = getSysKv(g_db, "cartridge_blueprint", "").strip();
                    if (bpTag.startsWith("motion-bench-") && g_hmi_cfg.toString().indexOf("CHAMBER TEMP") >= 0) {
                        string mbPath = "/usr/share/mech/cartridges/motion-bench.sqlite";
                        if (exists(mbPath)) {
                            sqlite3* mbDb = null;
                            if (sqlite3_open_v2(mbPath.toStringz(), &mbDb, SQLITE_OPEN_READONLY, null) == SQLITE_OK && mbDb !is null) {
                                scope(exit) sqlite3_close(mbDb);
                                sqlite3_stmt* mbStmt = null;
                                if (sqlite3_prepare_v2(mbDb, "SELECT title, base_w, base_h, tabs_json, widgets_json FROM sys_hmi WHERE id=1;", -1, &mbStmt, null) == SQLITE_OK) {
                                    if (sqlite3_step(mbStmt) == SQLITE_ROW) {
                                        string mTitle = colText(mbStmt, 0);
                                        int mBw = sqlite3_column_int(mbStmt, 1);
                                        int mBh = sqlite3_column_int(mbStmt, 2);
                                        string mTabs = colText(mbStmt, 3);
                                        string mWidgets = colText(mbStmt, 4);
                                        if (mTitle.length > 0) g_hmi_cfg["title"] = JSONValue(mTitle);
                                        if (mBw > 0) g_hmi_cfg["base_w"] = JSONValue(mBw);
                                        if (mBh > 0) g_hmi_cfg["base_h"] = JSONValue(mBh);
                                        if (mTabs.strip().length > 0) { try { g_hmi_cfg["tabs"] = parseJSON(mTabs); } catch (Exception) {} }
                                        if (mWidgets.strip().length > 0) { try { g_hmi_cfg["widgets"] = parseJSON(mWidgets); } catch (Exception) {} }
                                    }
                                    sqlite3_finalize(mbStmt);
                                }
                            }
                        }
                    }
                }
                normalizeHmiConfig(g_hmi_cfg);
                saveHmiConfigRow(g_db, g_hmi_cfg);
            }

            if (sqlite3_prepare_v2(g_db, "SELECT app_id, title, port, enabled, serve_mode, auth_mode, poll_ms, active_tab, html_code, css_code, js_code, files_json, updated_at FROM sys_webapps LIMIT 1;", -1, &stmt, null) == SQLITE_OK) {
                if (sqlite3_step(stmt) == SQLITE_ROW) {
                    ensureWebappMutex();
                    synchronized (g_webapp_mutex) {
                        g_webapp.app_id = colText(stmt, 0);
                        g_webapp.title = colText(stmt, 1);
                        g_webapp.port = sqlite3_column_int(stmt, 2);
                        g_webapp.enabled = sqlite3_column_int(stmt, 3) != 0;
                        g_webapp.serve_mode = colText(stmt, 4);
                        g_webapp.auth_mode = colText(stmt, 5);
                        g_webapp.poll_ms = sqlite3_column_int(stmt, 6);
                        g_webapp.active_tab = sqlite3_column_int(stmt, 7);
                        string hc = colText(stmt, 8);
                        string cc = colText(stmt, 9);
                        string jc = colText(stmt, 10);
                        if (hc.strip().length > 0) g_webapp.html_code = hc;
                        if (cc.strip().length > 0) g_webapp.css_code = cc;
                        if (jc.strip().length > 0) g_webapp.js_code = jc;
                        g_webapp.files_json = colText(stmt, 11);
                        g_webapp.updated_at = colText(stmt, 12);
                    }
                }
                sqlite3_finalize(stmt);
            }
        }

        } // end if (fullRuntime): sections 9-10

        // 11. Hydrate sys_ai_models & sys_geofences
        {
            AiModelDef[] loadedAi;
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(g_db, "SELECT name, engine_type, endpoint, model_id, api_key, system_prompt, watch_globals, output_global, last_output, sample_count, model_blob_json, tool_family FROM sys_ai_models;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    loadedAi ~= AiModelDef(
                        colText(stmt, 0), colText(stmt, 1), colText(stmt, 2), colText(stmt, 3),
                        colText(stmt, 4), colText(stmt, 5), colText(stmt, 6), colText(stmt, 7),
                        colText(stmt, 8), sqlite3_column_int64(stmt, 9), colText(stmt, 10), colText(stmt, 11)
                    );
                }
                sqlite3_finalize(stmt);
            }
            if (loadedAi.length == 0) {
                loadedAi ~= AiModelDef();
            }
            ensureAiMutex();
            synchronized (g_ai_mutex) {
                g_ai_models = loadedAi;
            }

            g_geofences = [];
            if (sqlite3_prepare_v2(g_db, "SELECT id, name, center_lat, center_lon, radius_m, radius_unit, radius_val, on_enter_block, on_exit_block, enabled, inside_state, trigger_count, last_event FROM sys_geofences;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    g_geofences ~= GeofenceDef(
                        sqlite3_column_int64(stmt, 0), colText(stmt, 1),
                        sqlite3_column_double(stmt, 2), sqlite3_column_double(stmt, 3),
                        sqlite3_column_double(stmt, 4), colText(stmt, 5),
                        sqlite3_column_double(stmt, 6), colText(stmt, 7), colText(stmt, 8),
                        sqlite3_column_int(stmt, 9) != 0, sqlite3_column_int(stmt, 10),
                        sqlite3_column_int64(stmt, 11), colText(stmt, 12)
                    );
                }
                sqlite3_finalize(stmt);
            }
        }

        // 12. Hydrate sys_packages & sys_cpp_packages (Built-In Dlang Fleet SDK + Native C/C++ Linker Profiles)
        {
            g_packages = [];
            sqlite3_stmt* stmt = null;
            bool hasLegacyPy = false;
            if (sqlite3_prepare_v2(g_db, "SELECT id, module_name, alias, status FROM sys_packages ORDER BY id ASC;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    PackageDef pd;
                    pd.id = sqlite3_column_int64(stmt, 0);
                    pd.module_name = colText(stmt, 1);
                    pd.alias_name = colText(stmt, 2);
                    string rawSt = colText(stmt, 3);
                    if (pd.module_name == "pykarbon" || pd.module_name == "vosk" || pd.module_name == "os" || rawSt.startsWith("ERROR")) {
                        hasLegacyPy = true;
                    }
                    pd.status = "LOADED";
                    pd.enabled = 1;
                    g_packages ~= pd;
                }
                sqlite3_finalize(stmt);
            }

            if (g_packages.length == 0 || hasLegacyPy) {
                execSql(g_db, "DELETE FROM sys_packages;");
                g_packages = [];
                string[2][] dlangSdkModules = [
                    ["mech.shm_gvl", "g"],
                    ["mech.hal_gpio", "gpio"],
                    ["mech.hal_analog", "adc"],
                    ["mech.hal_uart", "serial0"],
                    ["mech.hal_can", "can0"],
                    ["mech.hal_eth", "eth0"],
                    ["mech.control_pid", "ctrl"],
                    ["mech.timers_json", "risingEdge"],
                    ["mech.data_ml", "ml"],
                    ["mech.ai_sdk", "ai"],
                    ["mech.d_headers", "sdk"],
                    ["mech.hal_ffi", "ffi"],
                    ["std.json", "json"],
                    ["std.math", "math"],
                    ["core.sys.posix", "posix"]
                ];
                foreach (idx, m; dlangSdkModules) {
                    PackageDef pd;
                    pd.id = cast(long)(idx + 1);
                    pd.module_name = m[0];
                    pd.alias_name = m[1];
                    pd.enabled = 1;
                    pd.status = "LOADED";
                    g_packages ~= pd;

                    sqlite3_stmt* ins = null;
                    if (sqlite3_prepare_v2(g_db, "INSERT INTO sys_packages (module_name, alias, status) VALUES (?1, ?2, 'LOADED');", -1, &ins, null) == SQLITE_OK) {
                        sqlite3_bind_text(ins, 1, pd.module_name.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ins, 2, pd.alias_name.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(ins);
                        sqlite3_finalize(ins);
                    }
                }
            }

            g_cpp_packages = [];
            if (sqlite3_prepare_v2(g_db, "SELECT rowid, name, headers_csv, libs_flags, sys_pkg, enabled, description FROM sys_cpp_packages ORDER BY rowid ASC;", -1, &stmt, null) == SQLITE_OK) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    CppPackageDef cp;
                    cp.id = sqlite3_column_int64(stmt, 0);
                    cp.name = colText(stmt, 1);
                    cp.headers_csv = colText(stmt, 2);
                    cp.libs_flags = colText(stmt, 3);
                    cp.sys_pkg = colText(stmt, 4);
                    cp.enabled = sqlite3_column_int(stmt, 5);
                    cp.description = colText(stmt, 6);
                    g_cpp_packages ~= cp;
                }
                sqlite3_finalize(stmt);
            }
            if (g_cpp_packages.length == 0) {
                string[5][] defCpp = [
                    ["sqlite3", "sqlite3.h", "-lsqlite3", "libsqlite3-dev", "Native SQLite3 C API & WAL Engine"],
                    ["gpiod", "gpiod.h", "-lgpiod", "libgpiod-dev", "Linux libgpiod Character-Device GPIO Library"],
                    ["curl", "curl/curl.h", "-lcurl", "libcurl4-openssl-dev", "libcurl Native HTTP/REST/TLS Client"],
                    ["pthread_rt", "pthread.h, time.h, sys/mman.h", "-lpthread -lrt", "build-essential", "POSIX Real-Time Clock, Threads & Shared Memory"]
                ];
                foreach (idx, dc; defCpp) {
                    CppPackageDef cp;
                    cp.id = cast(long)(idx + 1);
                    cp.name = dc[0];
                    cp.headers_csv = dc[1];
                    cp.libs_flags = dc[2];
                    cp.sys_pkg = dc[3];
                    cp.enabled = 1;
                    cp.description = dc[4];
                    g_cpp_packages ~= cp;

                    sqlite3_stmt* ins = null;
                    if (sqlite3_prepare_v2(g_db, "INSERT OR REPLACE INTO sys_cpp_packages (name, headers_csv, libs_flags, sys_pkg, enabled, status, description) VALUES (?1, ?2, ?3, ?4, 1, 'READY', ?5);", -1, &ins, null) == SQLITE_OK) {
                        sqlite3_bind_text(ins, 1, cp.name.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ins, 2, cp.headers_csv.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ins, 3, cp.libs_flags.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ins, 4, cp.sys_pkg.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ins, 5, cp.description.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(ins);
                        sqlite3_finalize(ins);
                    }
                }
            }
            scanInstalledSystemPackages();
        }

        if (fullRuntime) {
        // 13. Hydrate sys_dataframes & sys_iforest_models
        {
            ensureDataPrimMutex();
            synchronized (g_data_prim_mutex) {
                g_signal_arrays = [];
                g_dataframes = [];
                g_iforest_models = [];

                sqlite3_stmt* stmt = null;
                if (sqlite3_prepare_v2(g_db, "SELECT name, columns_json, rows_json, family, max_rows, col_types_json, str_rows_json, description, updated_at FROM sys_dataframes;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        string dfName = colText(stmt, 0);
                        string colsJ = colText(stmt, 1);
                        string rowsJ = colText(stmt, 2);
                        string fam = colText(stmt, 3);
                        int maxR = sqlite3_column_int(stmt, 4);
                        string typesJ = colText(stmt, 5);
                        string strRowsJ = colText(stmt, 6);
                        string desc = colText(stmt, 7);
                        string upd = colText(stmt, 8);
                        try {
                            MechDataFrame df;
                            df.name = dfName;
                            df.family = fam.strip().length > 0 ? fam.strip().toUpper() : "GENERAL";
                            df.max_rows = (maxR > 0 && maxR <= 2048) ? maxR : 256;
                            df.description = desc;
                            df.updated_at = upd;
                            auto cj = parseJSON(colsJ);
                            if (cj.type == JSONType.array) {
                                foreach (el; cj.array) {
                                    if (el.type == JSONType.string) df.col_names ~= el.str;
                                }
                            }
                            if (typesJ.strip().length > 0) {
                                try {
                                    auto tj = parseJSON(typesJ);
                                    if (tj.type == JSONType.array) {
                                        foreach (el; tj.array) {
                                            if (el.type == JSONType.string) df.col_types ~= el.str;
                                        }
                                    }
                                } catch (Exception) {}
                            }
                            while (df.col_types.length < df.col_names.length) df.col_types ~= "float";
                            auto rj = parseJSON(rowsJ);
                            if (rj.type == JSONType.array) {
                                foreach (rel; rj.array) {
                                    if (rel.type == JSONType.array && df.row_count < 2048) {
                                        double[] rowVals = new double[df.col_names.length];
                                        string[] strVals = new string[df.col_names.length];
                                        rowVals[] = 0.0;
                                        for (size_t k = 0; k < strVals.length; k++) strVals[k] = "";
                                        for (size_t k = 0; k < rel.array.length && k < rowVals.length; k++) {
                                            auto cell = rel.array[k];
                                            if (cell.type == JSONType.float_) { rowVals[k] = cell.floating; strVals[k] = format("%g", cell.floating); }
                                            else if (cell.type == JSONType.integer) { rowVals[k] = cast(double)cell.integer; strVals[k] = to!string(cell.integer); }
                                            else if (cell.type == JSONType.uinteger) { rowVals[k] = cast(double)cell.uinteger; strVals[k] = to!string(cell.uinteger); }
                                            else if (cell.type == JSONType.string) { strVals[k] = cell.str; try { rowVals[k] = to!double(cell.str); } catch (Exception) {} }
                                            else if (cell.type == JSONType.true_) { rowVals[k] = 1.0; strVals[k] = "true"; }
                                            else if (cell.type == JSONType.false_) { rowVals[k] = 0.0; strVals[k] = "false"; }
                                        }
                                        df.rows[df.row_count] = rowVals;
                                        df.str_rows[df.row_count] = strVals;
                                        df.row_count++;
                                    }
                                }
                            }
                            if (strRowsJ.strip().length > 0) {
                                try {
                                    auto sj = parseJSON(strRowsJ);
                                    if (sj.type == JSONType.array) {
                                        for (int r = 0; r < df.row_count && r < cast(int)sj.array.length; r++) {
                                            if (sj.array[r].type == JSONType.array) {
                                                for (size_t k = 0; k < df.col_names.length && k < sj.array[r].array.length; k++) {
                                                    if (sj.array[r].array[k].type == JSONType.string) {
                                                        df.str_rows[r][k] = sj.array[r].array[k].str;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } catch (Exception) {}
                            }
                            df.dirty = false;
                            g_dataframes ~= df;
                            string sumStr = format("DataFrame(%d/%d rows, cols=[%s])", df.row_count, df.max_rows, df.col_names.join(","));
                            int gIdx = getGlobalSlotIndex(dfName);
                            if (gIdx >= 0) {
                                mech_gvl_set_str_slot(gIdx, sumStr.ptr, sumStr.length);
                                g_mech_shm.globals[gIdx].dirty = 0;
                            } else {
                                registerOrUpdateGlobal(dfName, "dataframe", sumStr, 1, df.description.length > 0 ? df.description : "Shared-Memory Pipeline & Telemetry DataFrame", df.updated_at, sumStr, 0, false, false, df.family);
                            }
                        } catch (Exception) {}
                    }
                    sqlite3_finalize(stmt);
                }
                syncDataFramesShmSnapshotLocked();

                if (sqlite3_prepare_v2(g_db, "SELECT df_name, model_json, updated_at FROM sys_iforest_models;", -1, &stmt, null) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        string dfName = colText(stmt, 0);
                        string modJ = colText(stmt, 1);
                        string upd = colText(stmt, 2);
                        try {
                            auto mj = parseJSON(modJ);
                            if (mj.type == JSONType.object) {
                                IsolationForestModel m;
                                m.df_name = dfName;
                                m.updated_at = upd;
                                if ("sample_size" in mj && mj["sample_size"].type == JSONType.integer) {
                                    m.sample_size = cast(int)mj["sample_size"].integer;
                                }
                                if ("col_names" in mj && mj["col_names"].type == JSONType.array) {
                                    foreach (ce; mj["col_names"].array) {
                                        if (ce.type == JSONType.string) m.col_names ~= ce.str;
                                    }
                                }
                                if ("trees" in mj && mj["trees"].type == JSONType.array) {
                                    foreach (te; mj["trees"].array) {
                                        if (te.type == JSONType.array) {
                                            ITreeNode[] treeNodes;
                                            foreach (ne; te.array) {
                                                if (ne.type == JSONType.array && ne.array.length >= 5) {
                                                    ITreeNode n;
                                                    n.split_col = cast(int)ne.array[0].integer;
                                                    n.split_val = ne.array[1].type == JSONType.float_ ? ne.array[1].floating : cast(double)ne.array[1].integer;
                                                    n.left = cast(int)ne.array[2].integer;
                                                    n.right = cast(int)ne.array[3].integer;
                                                    n.leaf_size = cast(int)ne.array[4].integer;
                                                    if (ne.array.length >= 7) {
                                                        n.col_min = ne.array[5].type == JSONType.float_ ? ne.array[5].floating : cast(double)ne.array[5].integer;
                                                        n.col_max = ne.array[6].type == JSONType.float_ ? ne.array[6].floating : cast(double)ne.array[6].integer;
                                                    }
                                                    treeNodes ~= n;
                                                }
                                            }
                                            if (treeNodes.length > 0) m.trees ~= treeNodes;
                                        }
                                    }
                                }
                                m.dirty = false;
                                if (m.trees.length > 0) g_iforest_models ~= m;
                            }
                        } catch (Exception) {}
                    }
                    sqlite3_finalize(stmt);
                }
            }
        }

        // 14. Hydrate sys_processes (Visual Process Mapper)
        hydrateProcessesFromSqlite(g_db);
        {
            string wgDiag;
            applyWireGuardMeshConfig(wgDiag);
        }
        } // end if (fullRuntime): sections 13-14
        generateMechSdkFiles(true);
    }
    bumpScheduleGen();
}


void initDatabaseEngine() {
    if (g_service_boot_mono_ns == 0) {
        g_service_boot_mono_ns = monotonicNs();
    }
    if (g_db_mutex is null) {
        g_db_mutex = new Mutex();
    }
    ensureDevicesMutex();
    ensureAiMutex();
    ensureHistorianMutex();
    ensureWebappMutex();
    loadCartridgePinFile();
    synchronized (g_db_mutex) {
        ensureStarterCartridgeIfMissing();
        {
            import storage.snapshot_vault : verifyOrRecoverCartridgeFromBak;
            bool recOk = false;
            string usedBak, recErr;
            string dataRootForBak = g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT;
            verifyOrRecoverCartridgeFromBak(g_active_cartridge_path, buildPath(dataRootForBak, "backups"), recOk, usedBak, recErr);
        }
        if (sqlite3_open(g_active_cartridge_path.toStringz(), &g_db) == SQLITE_OK) {
            initSchemaOnDb(g_db);
            enforceStrictSqlitePerms(g_active_cartridge_path);
        }
        // Also ensure default mech_studio.sqlite is scrubbed clean if an alternate cartridge is active
        string dataRoot = g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT;
        string fallbackDbPath = buildPath(dataRoot, "mech_studio.sqlite");
        if (g_active_cartridge_path != fallbackDbPath && exists(fallbackDbPath)) {
            sqlite3* fbDb = null;
            if (sqlite3_open(fallbackDbPath.toStringz(), &fbDb) == SQLITE_OK) {
                initSchemaOnDb(fbDb);
                archiveAndScrubLegacyDemoClutter(fbDb);
                sqlite3_close(fbDb);
                enforceStrictSqlitePerms(fallbackDbPath);
            }
        }
    }
    hydrateFromActiveDb();
    spawnMariaDbOutboxWorker();
    spawnDeviceLinkMonitorWorker();
    spawnWebhookOutboxWorker();
}

