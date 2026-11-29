module storage.historian_outbox;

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
import storage.cartridge_hydrate;
import storage.snapshot_vault;

private sqlite3* getOrOpenPersistentSqliteHandle(string sqlitePath) nothrow {
    try {
        ensureConnectorDataDirAndMigrate();
        if (sqlitePath == g_historian_db_path && g_historian_db !is null) {
            return g_historian_db;
        }
        if (auto p = sqlitePath in g_outbox_sqlite_handles) {
            if (*p !is null) return *p;
        }
        sqlite3* hdb = null;
        int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX;
        if (sqlite3_open_v2(sqlitePath.toStringz(), &hdb, flags, null) != SQLITE_OK || hdb is null) {
            if (hdb !is null) sqlite3_close(hdb);
            return null;
        }
        execSql(hdb, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY; PRAGMA wal_autocheckpoint=1000;");
        sqlite3_busy_timeout(hdb, 5000);
        enforceStrictSqlitePerms(sqlitePath);
        g_outbox_sqlite_handles[sqlitePath] = hdb;
        return hdb;
    } catch (Throwable) {
        return null;
    }
}

void logHistorianBatch() {
    ensureHistorianMutex();
    bool histEnabled = false;
    string histTable = "sensor_telemetry";
    string[] histTags;
    long histRetLim = 10000;
    synchronized (g_historian_mutex) {
        histEnabled = g_historian.enabled;
        histTable = sanitizeSqlIdent(g_historian.table.length ? g_historian.table : "sensor_telemetry", "sensor_telemetry");
        histTags = g_historian.tags.dup;
        histRetLim = g_historian.retention_limit > 50 ? g_historian.retention_limit : 10000;
    }
    if (!histEnabled || histTags.length == 0) return;
    try {
        string histPath = sanitizeConnectorDataSqlitePath("local_historian.sqlite", "local_historian.sqlite");
        synchronized (ensureHistorianIoMutex()) {
            if (g_historian_db is null || g_historian_db_path != histPath) {
                if (g_historian_ins_stmt !is null) {
                    sqlite3_finalize(g_historian_ins_stmt);
                    g_historian_ins_stmt = null;
                    g_historian_ins_table = "";
                }
                g_historian_db = getOrOpenPersistentSqliteHandle(histPath);
                g_historian_db_path = g_historian_db !is null ? histPath : "";
            }
            sqlite3* hdb = g_historian_db;
            if (hdb is null) return;

            string tbl = histTable;
            if (g_historian_ins_stmt is null || g_historian_ins_table != tbl) {
                if (g_historian_ins_stmt !is null) {
                    sqlite3_finalize(g_historian_ins_stmt);
                    g_historian_ins_stmt = null;
                }
                execSql(hdb, format("CREATE TABLE IF NOT EXISTS %s (id INTEGER PRIMARY KEY AUTOINCREMENT, recorded_at TEXT, source TEXT, metric TEXT, value REAL, status TEXT, unit TEXT);", tbl));
                string sql = format("INSERT INTO %s (recorded_at, source, metric, value, status, unit) VALUES (?1, 'auto_historian', ?2, ?3, ?4, '');", tbl);
                if (sqlite3_prepare_v2(hdb, sql.toStringz(), -1, &g_historian_ins_stmt, null) == SQLITE_OK) {
                    g_historian_ins_table = tbl;
                } else {
                    g_historian_ins_stmt = null;
                    g_historian_ins_table = "";
                }
            }

            string ts = nowTimeStr();
            if (g_historian_ins_stmt !is null) {
                execSql(hdb, "BEGIN IMMEDIATE;");
                foreach (tg; histTags) {
                    double v = 0.0;
                    string qStatus = "OK";
                    int idx = findSlotBySlice(tg);
                    if (idx < 0) idx = getGlobalSlotIndex(tg);
                    if (idx >= 0 && g_mech_shm !is null) {
                        v = shmReadSlotFloat(&g_mech_shm.globals[idx]);
                        if (!isFinite(v)) v = 0.0;
                        ubyte q = g_mech_shm.globals[idx].quality;
                        if (q == GVL_QUALITY_FAULT) {
                            qStatus = "FAULT";
                        } else if (q == GVL_QUALITY_STALE || isGlobalStale(tg)) {
                            qStatus = "STALE";
                        }
                    } else {
                        qStatus = "FAULT";
                    }
                    sqlite3_reset(g_historian_ins_stmt);
                    sqlite3_clear_bindings(g_historian_ins_stmt);
                    sqlite3_bind_text(g_historian_ins_stmt, 1, ts.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(g_historian_ins_stmt, 2, tg.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_double(g_historian_ins_stmt, 3, v);
                    sqlite3_bind_text(g_historian_ins_stmt, 4, qStatus.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(g_historian_ins_stmt);
                }
                sqlite3_reset(g_historian_ins_stmt);
                execSql(hdb, "COMMIT;");
            }

            long curBatches = 0;
            synchronized (g_historian_mutex) {
                g_historian.last_logged_at = ts;
                g_historian.total_batches++;
                curBatches = g_historian.total_batches;
            }
            if (curBatches == 1 || (curBatches % 25) == 0) {
                long rLim = histRetLim;
                execSql(hdb, format("DELETE FROM %s WHERE id <= (SELECT COALESCE(MAX(id), 0) - %d FROM %s);", tbl, rLim, tbl));
                long newRowCnt = -1;
                sqlite3_stmt* cntStmt = null;
                if (sqlite3_prepare_v2(hdb, format("SELECT COUNT(*) FROM %s;", tbl).toStringz(), -1, &cntStmt, null) == SQLITE_OK) {
                    scope(exit) sqlite3_finalize(cntStmt);
                    if (sqlite3_step(cntStmt) == SQLITE_ROW) {
                        newRowCnt = sqlite3_column_int64(cntStmt, 0);
                    }
                }
                if (newRowCnt >= 0) {
                    synchronized (g_historian_mutex) {
                        g_historian.row_count = newRowCnt;
                    }
                }
            } else {
                synchronized (g_historian_mutex) {
                    g_historian.row_count += cast(long)histTags.length;
                }
            }
        }
    } catch (Exception) {}
}

void updateHostTelemetryInRam() {
    try {
        syncResilienceGlobalsInShm();
        int ipSlot = getGlobalSlotIndex("sys_ip");
        if (ipSlot >= 0) {
            string hostIp = detectHostPrimaryIp();
            if (hostIp.length > 0) {
                mech_gvl_set_str_slot(ipSlot, hostIp.toStringz(), hostIp.length);
            }
        }
        double tempC = 42.0;
        if (exists("/sys/class/thermal/thermal_zone0/temp")) {
            string rawT = readText("/sys/class/thermal/thermal_zone0/temp").strip();
            tempC = rawT.to!double / 1000.0;
        }
        int tempSlot = getGlobalSlotIndex("sys_temp_c");
        if (tempSlot >= 0) mech_gvl_set_float_slot(tempSlot, tempC);

        double ramPct = 25.0;
        double ramTotalGb = 16.0, ramAvailGb = 12.0, ramUsedGb = 4.0;
        if (exists("/proc/meminfo")) {
            long memTotKb = 0, memAvailKb = 0;
            foreach (ln; readText("/proc/meminfo").split("\n")) {
                if (ln.startsWith("MemTotal:")) {
                    auto pts = ln.split();
                    if (pts.length >= 2) memTotKb = pts[1].to!long;
                } else if (ln.startsWith("MemAvailable:")) {
                    auto pts = ln.split();
                    if (pts.length >= 2) memAvailKb = pts[1].to!long;
                }
            }
            if (memTotKb > 0) {
                ramTotalGb = cast(double)memTotKb / (1024.0 * 1024.0);
                ramAvailGb = cast(double)memAvailKb / (1024.0 * 1024.0);
                ramUsedGb = ramTotalGb - ramAvailGb;
                ramPct = (ramUsedGb / ramTotalGb) * 100.0;
                ramPct = cast(long)(ramPct * 10.0) / 10.0;
            }
        }
        int ramSlot = getGlobalSlotIndex("sys_ram_pct");
        if (ramSlot >= 0) mech_gvl_set_float_slot(ramSlot, ramPct);

        string loadAvg = "0.15";
        double cpuPct = 3.5;
        if (exists("/proc/loadavg")) {
            auto pts = readText("/proc/loadavg").strip().split();
            if (pts.length >= 1) {
                loadAvg = pts[0];
                try { cpuPct = pts[0].to!double * 12.5; if (cpuPct > 100.0) cpuPct = 100.0; } catch (Exception) {}
            }
        }
        int cpuSlot = getGlobalSlotIndex("sys_cpu_pct");
        if (cpuSlot >= 0) mech_gvl_set_float_slot(cpuSlot, cpuPct);

        JSONValue btop = parseJSON("{}");
        btop["cpu_pct"] = JSONValue(cpuPct);
        btop["cpu_cores"] = JSONValue(4);
        btop["cpu_mhz"] = JSONValue(2400);
        btop["load_avg"] = JSONValue(loadAvg);
        btop["ram_used_gb"] = JSONValue(cast(long)(ramUsedGb * 100.0) / 100.0);
        btop["ram_total_gb"] = JSONValue(cast(long)(ramTotalGb * 100.0) / 100.0);
        btop["ram_avail_gb"] = JSONValue(cast(long)(ramAvailGb * 100.0) / 100.0);
        btop["ram_pct"] = JSONValue(ramPct);
        btop["temp_c"] = JSONValue(tempC);
        btop["swap_used_gb"] = JSONValue(0.0);
        btop["swap_total_gb"] = JSONValue(2.0);
        btop["swap_pct"] = JSONValue(0.0);
        btop["disk_used_gb"] = JSONValue(18.5);
        btop["disk_total_gb"] = JSONValue(100.0);
        btop["disk_pct"] = JSONValue(18.5);
        btop["io_r_kbs"] = JSONValue(0.0);
        btop["io_w_kbs"] = JSONValue(0.0);
        JSONValue[] sizingCat;
        struct RefMod { string model; string params; double reqGb; }
        static immutable RefMod[6] refMods = [
            RefMod("Isolation Forest (ldc2 Native)", "32 Trees / 64 Samples", 0.01),
            RefMod("Vosk Small EN-US (Offline STT)", "50M Acoustic", 0.15),
            RefMod("Llama 3.2 1B Instruct (Q4_K_M)", "1.2B", 1.1),
            RefMod("Llama 3.2 3B Instruct (Q4_K_M)", "3.2B", 2.4),
            RefMod("Qwen 2.5 Coder 7B (Q4_K_M)", "7.6B", 5.2),
            RefMod("DeepSeek R1 Distill 8B (Q4_K_M)", "8.0B", 5.8)
        ];
        foreach (rm; refMods) {
            JSONValue sc = parseJSON("{}");
            sc["model"] = JSONValue(rm.model);
            sc["params"] = JSONValue(rm.params);
            sc["req_gb"] = JSONValue(rm.reqGb);
            if (ramAvailGb >= rm.reqGb * 1.3) {
                sc["level"] = JSONValue("ok");
                sc["badge"] = JSONValue("OPTIMAL (FITS IN RAM)");
            } else if (ramTotalGb >= rm.reqGb) {
                sc["level"] = JSONValue("warn");
                sc["badge"] = JSONValue("TIGHT (CHECK FREE RAM)");
            } else {
                sc["level"] = JSONValue("err");
                sc["badge"] = JSONValue("EXCEEDS HOST RAM");
            }
            sizingCat ~= sc;
        }
        btop["sizing_catalog"] = JSONValue(sizingCat);
        g_host_btop = btop;
    } catch (Exception) {}
}

// =========================================================================
// CARTRIDGE PROVISIONING, SCANNING, MOUNTING & JSON EXPORT/IMPORT
// =========================================================================

JSONValue scanCartridgesInfo() {
    JSONValue info = parseJSON("{}");
    info["active_path"] = JSONValue(g_active_cartridge_path);
    info["custom_dir"] = JSONValue(g_custom_cartridge_dir);
    JSONValue[] list;
    try {
        string scanDir = exists(g_custom_cartridge_dir) ? g_custom_cartridge_dir : WORKSPACE_ROOT;
        foreach (de; dirEntries(scanDir, "*.sqlite", SpanMode.shallow)) {
            string p = de.name;
            string bn = baseName(p);
            if (bn == "local_historian.sqlite" || bn == "local_failover.sqlite") continue;
            JSONValue item = parseJSON("{}");
            item["name"] = JSONValue(bn);
            item["path"] = JSONValue(p);
            item["active"] = JSONValue(p == g_active_cartridge_path);
            long szKb = 0;
            try { szKb = cast(long)(getSize(p) / 1024); } catch (Exception) {}
            item["size_kb"] = JSONValue(szKb);
            item["summary"] = JSONValue(p == g_active_cartridge_path
                ? format("%d Globals • %d Blocks • %d Tasks", g_mech_shm !is null ? g_mech_shm.header.num_globals : 0, g_blocks.length, g_tasks.length)
                : "SQLite WAL Cartridge");
            list ~= item;
        }
    } catch (Exception) {}
    info["cartridges"] = JSONValue(list);
    return info;
}

bool switchActiveCartridge(string targetPath, out string errMsg) {
    errMsg = "";
    if (!exists(targetPath)) {
        errMsg = "Cartridge file does not exist: " ~ targetPath;
        return false;
    }
    flushDirtyRuntimeToSqlite();
    quiesceAllTaskThreads();
    {
        import hal.hal_mechlink : mechLinkForceSafeOffAll;
        import hal.hal_mech_mini : mechMiniForceSafeOffAll;
        mechLinkForceSafeOffAll("CARTRIDGE_SWITCH");
        mechMiniForceSafeOffAll("CARTRIDGE_SWITCH");
    }
    synchronized (g_db_mutex) {
        sqlite3* newDb = null;
        if (sqlite3_open(targetPath.toStringz(), &newDb) != SQLITE_OK) {
            errMsg = "Failed to open SQLite cartridge: " ~ targetPath;
            return false;
        }
        initSchemaOnDb(newDb);
        enforceStrictSqlitePerms(targetPath);
        if (g_db !is null) {
            sqlite3_close(g_db);
        }
        g_db = newDb;
        g_active_cartridge_path = targetPath;
        saveCartridgePinFile();
    }
    hydrateFromActiveDb();
    generateMechSdkFiles(true);
    precompileAllActiveBlocks();
    syncAllTaskThreads();
    return true;
}

void provisionThermostatDemo() {
    // 1. Register Thermostat Globals
    string[4][] demoGlobals = [
        ["temp_f", "float", "72.4", "Process temperature (F) from sensor poller"],
        ["humidity", "float", "45.2", "Relative humidity (%)"],
        ["dewpoint_f", "float", "50.1", "Dewpoint (F)"],
        ["heat_index_f", "float", "72.4", "Heat Index (F)"],
        ["pressure_hpa", "float", "1013.2", "Barometric pressure (hPa)"],
        ["pressure_inhg", "float", "29.92", "Barometric pressure (inHg)"],
        ["target_temp_f", "float", "72.0", "Operator temperature setpoint (F)"],
        ["heater_mode", "int", "2", "Heater H-O-A selector: 2=AUTO, 1=HAND, 0=OFF"],
        ["heater_active", "bool", "false", "Heater coil command -> DO_0"],
        ["upper_limit", "float", "82.0", "High temperature alarm limit (F)"],
        ["lower_limit", "float", "65.0", "Low temperature alarm limit (F)"],
        ["high_temp_alarm", "bool", "false", "High limit alarm -> DO_1"],
        ["low_temp_alarm", "bool", "false", "Low limit alarm -> DO_2"],
        ["aux_relay", "bool", "false", "Auxiliary relay manual command -> DO_3"],
        ["fault_msg", "str", "OK", "Thermostat status / active alarm text"],
        ["last_dio_cb", "str", "NONE", "Callback log from karbon_dio_ctrl"]
    ];
    foreach (dg; demoGlobals) {
        registerOrUpdateGlobal(dg[0], dg[1], dg[2], 1, dg[3], nowTimeStr(), dg[2], 0, true, true);
    }

    // 2. Seed 3 Native Dlang Blocks: serial_poller, thermostat_ctrl, karbon_dio_ctrl
    LogicBlock b1;
    b1.name = "serial_poller";
    b1.block_type = "DLANG";
    b1.family = "GENERAL";
    b1.params_spec = "port: str = '/dev/ttyACM0', baud: int = 115200, timeout_s: float = 0.2";
    b1.params = b1.params_spec;
    b1.params_json = `[{"name":"port","var_type":"str","default_val":"/dev/ttyACM0","test_val":"","description":"Serial device path"},{"name":"baud","var_type":"int","default_val":"115200","test_val":"","description":"Baud rate"},{"name":"timeout_s","var_type":"float","default_val":"0.2","test_val":"","description":"Timeout (s)"}]`;
    b1.task_name = "UPDATE_ATM_DATA";
    b1.task_order = 10;
    b1.enabled = true;
    b1.description = "Polls USB/Serial environmental sensor frame over serial_acm0 and updates g.temp_f, g.humidity, g.dewpoint_f, g.pressure_inhg.";
    b1.code = defaultDlangThermostatBlockCode("serial_poller");

    LogicBlock b2;
    b2.name = "thermostat_ctrl";
    b2.block_type = "DLANG";
    b2.family = "THERMOSTAT";
    b2.params_spec = "target_temp_f: float = 72.0, heater_mode: int = 2, deadband_f: float = 1.0";
    b2.params = b2.params_spec;
    b2.params_json = `[{"name":"target_temp_f","var_type":"float","default_val":"72.0","test_val":"","description":"Setpoint override (F)"},{"name":"heater_mode","var_type":"int","default_val":"2","test_val":"","description":"2=AUTO, 1=HAND, 0=OFF"},{"name":"deadband_f","var_type":"float","default_val":"1.0","test_val":"","description":"Hysteresis deadband (F)"}]`;
    b2.task_name = "UPDATE_ATM_DATA";
    b2.task_order = 20;
    b2.enabled = true;
    b2.description = "Native Dlang H-O-A heater control: 1.0F hysteresis around target_temp_f, high/low limit alarms, DO_0..DO_3 via hal.sync_io()";
    b2.code = defaultDlangThermostatBlockCode("thermostat_ctrl");

    LogicBlock b3;
    b3.name = "karbon_dio_ctrl";
    b3.block_type = "DLANG";
    b3.family = "GENERAL";
    b3.params_spec = "channel_id: str = 'DO_1', state: int = 0";
    b3.params = b3.params_spec;
    b3.params_json = `[{"name":"channel_id","var_type":"str","default_val":"DO_1","test_val":"","description":"DIO channel"},{"name":"state","var_type":"int","default_val":"0","test_val":"","description":"Coil state"}]`;
    b3.task_name = "NONE";
    b3.task_order = 30;
    b3.enabled = true;
    b3.description = "Native Dlang callback block for pluggable FUNCTION_BLOCK DIO driver mode";
    b3.code = defaultDlangThermostatBlockCode("karbon_dio_ctrl");

    quiesceAllTaskThreads();
    LogicBlock[3] seeded = [b1, b2, b3];
    synchronized (g_block_mutex) {
        foreach (ref sb; seeded) {
            bool found = false;
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].name == sb.name) {
                    if (g_blocks[i].dl_handle !is null || g_blocks[i].so_path.length > 0) {
                        retireDlHandle(g_blocks[i].dl_handle, g_blocks[i].so_path, g_blocks[i].active_calls);
                    }
                    g_blocks[i] = sb;
                    found = true;
                    break;
                }
            }
            if (!found) g_blocks ~= sb;
        }
        bumpScheduleGen();
    }
    foreach (ref sb; seeded) {
        saveBlockToDb(sb);
    }

    // 3. Ensure UPDATE_ATM_DATA Task exists
    PlcTask tk;
    tk.task_name = "UPDATE_ATM_DATA";
    tk.interval_ms = 1000.0;
    tk.display_unit = "sec";
    tk.priority = 10;
    tk.enabled = true;
    tk.description = "1000ms Atmospheric Sensor Poller & Thermostat Control Scan";
    tk.status = "OK";
    synchronized (g_task_mutex) {
        bool found = false;
        for (size_t i = 0; i < g_tasks.length; i++) {
            if (g_tasks[i].task_name == tk.task_name) {
                g_tasks[i].interval_ms = 1000.0;
                g_tasks[i].enabled = true;
                found = true;
                break;
            }
        }
        if (!found) g_tasks ~= tk;
    }
    saveTaskToDb(tk);

    // 4. Ensure default PID & Curve Control Cards exist
    ControlCard[] seededCtrls;
    synchronized (g_ctrl_mutex) {
        if (g_controllers.length == 0) {
            ControlCard c1;
            c1.card_id = "primary_heater_pid";
            c1.name = "Primary Thermal Zone PID Controller";
            c1.card_type = "PID";
            c1.unit = "%";
            c1.kp = 4.5; c1.ki = 0.25; c1.kd = 0.8;
            g_controllers ~= c1;
            seededCtrls ~= c1;

            ControlCard c2;
            c2.card_id = "cure_oven_profile";
            c2.name = "Multi-Stage Ramp & Soak Target Curve";
            c2.card_type = "PROFILE_CURVE";
            c2.unit = "°F";
            c2.time_unit = "HOURS";
            c2.waypoints_json = `[{"t":0,"y":72,"curve":"POLY_IN","exp":2.0,"label":"Stage 1: Warm-Up"},{"t":4,"y":165,"curve":"S_CURVE","exp":2.0,"label":"Stage 2: Primary Ramp"},{"t":10,"y":165,"curve":"STEP","exp":2.0,"label":"Stage 3: Soak Hold"}]`;
            c2.waypoints = parseWaypointsJson(c2.waypoints_json);
            g_controllers ~= c2;
            seededCtrls ~= c2;
        }
    }
    foreach (ref sc; seededCtrls) {
        saveControlCardToDb(sc);
    }

    generateMechSdkFiles(true);
    precompileAllActiveBlocks();
    flushDirtyRuntimeToSqlite();
    syncAllTaskThreads();
}

// =========================================================================
// DUAL-MODE MARIADB / MYSQL WIRE PROTOCOL CLIENT & OUTBOX WORKER THREAD
// =========================================================================

struct DbOutboxItem {
    string conn_id;
    string table_name;
    string json_payload;
    string queued_at;
}

__gshared Mutex g_db_outbox_mutex;
__gshared DbOutboxItem[] g_db_outbox;
__gshared bool g_db_worker_started = false;

void ensureDbOutboxMutex() nothrow {
    if (g_db_outbox_mutex is null) {
        try { g_db_outbox_mutex = new Mutex(); } catch (Throwable) {}
    }
}

int getDbOutboxQueuedCount(string connId = "") nothrow {
    ensureDbOutboxMutex();
    try {
        synchronized (g_db_outbox_mutex) {
            if (connId.length == 0) return cast(int)g_db_outbox.length;
            int cnt = 0;
            foreach (ref item; g_db_outbox) {
                if (item.conn_id.toLower() == connId.toLower()) cnt++;
            }
            return cnt;
        }
    } catch (Throwable) {
        return 0;
    }
}

void enqueueDbOutboxPush(string connId, string tableName, string jsonPayload) nothrow {
    ensureDbOutboxMutex();
    try {
        string cid = connId.strip();
        string tbl = tableName.strip();
        string jStr = jsonPayload.strip();
        if (cid.length == 0 || jStr.length == 0) return;
        DbOutboxItem item;
        item.conn_id = cid;
        item.table_name = tbl;
        item.json_payload = jStr;
        item.queued_at = nowTimeStr();
        synchronized (g_db_outbox_mutex) {
            if (g_db_outbox.length < 16384) {
                g_db_outbox ~= item;
            }
        }
        if (!g_db_worker_started) spawnMariaDbOutboxWorker();
    } catch (Throwable) {}
}

int enqueueDbFlushDataFrame(string connId, string tableName, string dfName, bool clearAfter = true) nothrow {
    ensureDataPrimMutex();
    ensureDbOutboxMutex();
    try {
        string cid = connId.strip();
        string tbl = tableName.strip();
        string dfn = dfName.strip();
        if (cid.length == 0 || dfn.length == 0) return 0;

        string[] payloads;
        string summaryStr;
        string famStr = "GENERAL";
        synchronized (g_data_prim_mutex) {
            for (size_t i = 0; i < g_dataframes.length; i++) {
                if (g_dataframes[i].name == dfn) {
                    for (int r = 0; r < g_dataframes[i].row_count; r++) {
                        int rIdx = (g_dataframes[i].start_idx + r) & 2047;
                        JSONValue rObj = parseJSON("{}");
                        for (size_t c = 0; c < g_dataframes[i].col_names.length; c++) {
                            string cn = g_dataframes[i].col_names[c];
                            string ct = c < g_dataframes[i].col_types.length ? g_dataframes[i].col_types[c] : "float";
                            double nv = c < g_dataframes[i].rows[rIdx].length ? g_dataframes[i].rows[rIdx][c] : 0.0;
                            string sv = c < g_dataframes[i].str_rows[rIdx].length ? g_dataframes[i].str_rows[rIdx][c] : "";
                            if (ct == "string" || ct == "str" || ct == "time") {
                                rObj[cn] = JSONValue(sv);
                            } else if (ct == "bool") {
                                rObj[cn] = JSONValue(nv != 0.0 || sv == "true" || sv == "1");
                            } else if (ct == "int") {
                                rObj[cn] = JSONValue(cast(long)nv);
                            } else {
                                rObj[cn] = JSONValue(nv);
                            }
                        }
                        payloads ~= rObj.toString();
                    }
                    if (clearAfter && g_dataframes[i].row_count > 0) {
                        g_dataframes[i].start_idx = 0;
                        g_dataframes[i].row_count = 0;
                        g_dataframes[i].updated_at = nowTimeStr();
                        g_dataframes[i].dirty = true;
                        famStr = g_dataframes[i].family;
                        summaryStr = format("DataFrame(0/%d rows, cols=[%s])", g_dataframes[i].max_rows, g_dataframes[i].col_names.join(","));
                        syncDataFramesShmSnapshotLocked();
                    }
                    break;
                }
            }
        }
        if (summaryStr.length > 0) {
            int gIdx = getGlobalSlotIndex(dfn);
            if (gIdx >= 0) mech_gvl_set_str_slot(gIdx, summaryStr.ptr, summaryStr.length);
        }
        if (payloads.length > 0) {
            string ts = nowTimeStr();
            synchronized (g_db_outbox_mutex) {
                foreach (p; payloads) {
                    if (g_db_outbox.length < 16384) {
                        g_db_outbox ~= DbOutboxItem(cid, tbl, p, ts);
                    }
                }
            }
            if (!g_db_worker_started) spawnMariaDbOutboxWorker();
        }
        return cast(int)payloads.length;
    } catch (Throwable) {
        return 0;
    }
}

private string sanitizeSqlIdent(string raw, string fallback = "telemetry_log") nothrow {
    try {
        char[] buf;
        foreach (char c; raw.strip()) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
                buf ~= c;
            } else if (c == '-' || c == ' ' || c == '.') {
                buf ~= '_';
            }
        }
        if (buf.length == 0) return fallback;
        if (buf[0] >= '0' && buf[0] <= '9') buf = "_" ~ buf;
        return buf.idup;
    } catch (Throwable) {
        return fallback;
    }
}

private string escapeSqlLiteral(string s) nothrow {
    try {
        return s.replace("\\", "\\\\").replace("'", "''");
    } catch (Throwable) {
        return "";
    }
}

private bool sockReadExact(int fd, ubyte[] buf) nothrow @nogc {
    size_t got = 0;
    while (got < buf.length) {
        auto r = posixRead(fd, buf.ptr + got, buf.length - got);
        if (r <= 0) return false;
        got += cast(size_t)r;
    }
    return true;
}

private bool sockWriteExact(int fd, const(ubyte)[] buf) nothrow @nogc {
    size_t sent = 0;
    while (sent < buf.length) {
        auto w = posixWrite(fd, buf.ptr + sent, buf.length - sent);
        if (w <= 0) return false;
        sent += cast(size_t)w;
    }
    return true;
}

private bool readMysqlPacket(int fd, out ubyte seqId, out ubyte[] payload) nothrow {
    seqId = 0;
    payload = [];
    ubyte[4] hdr;
    if (!sockReadExact(fd, hdr[])) return false;
    uint pktLen = cast(uint)hdr[0] | (cast(uint)hdr[1] << 8) | (cast(uint)hdr[2] << 16);
    seqId = hdr[3];
    if (pktLen == 0) return true;
    if (pktLen > 16 * 1024 * 1024) return false;
    try {
        payload = new ubyte[pktLen];
        return sockReadExact(fd, payload);
    } catch (Throwable) {
        return false;
    }
}

private bool writeMysqlPacket(int fd, ubyte seqId, const(ubyte)[] payload) nothrow {
    try {
        uint pktLen = cast(uint)payload.length;
        ubyte[] frame = new ubyte[4 + pktLen];
        frame[0] = cast(ubyte)(pktLen & 0xFF);
        frame[1] = cast(ubyte)((pktLen >> 8) & 0xFF);
        frame[2] = cast(ubyte)((pktLen >> 16) & 0xFF);
        frame[3] = seqId;
        if (pktLen > 0) {
            memcpy(frame.ptr + 4, payload.ptr, pktLen);
        }
        return sockWriteExact(fd, frame);
    } catch (Throwable) {
        return false;
    }
}

private ulong readLenEncInt(const(ubyte)[] buf, ref size_t pos, out bool isNull) nothrow @nogc {
    isNull = false;
    if (pos >= buf.length) { isNull = true; return 0; }
    ubyte b = buf[pos++];
    if (b < 0xFB) return b;
    if (b == 0xFB) { isNull = true; return 0; }
    if (b == 0xFC && pos + 2 <= buf.length) {
        ulong v = cast(ulong)buf[pos] | (cast(ulong)buf[pos + 1] << 8);
        pos += 2;
        return v;
    }
    if (b == 0xFD && pos + 3 <= buf.length) {
        ulong v = cast(ulong)buf[pos] | (cast(ulong)buf[pos + 1] << 8) | (cast(ulong)buf[pos + 2] << 16);
        pos += 3;
        return v;
    }
    if (b == 0xFE && pos + 8 <= buf.length) {
        ulong v = 0;
        for (int i = 0; i < 8; i++) v |= (cast(ulong)buf[pos + i] << (i * 8));
        pos += 8;
        return v;
    }
    return 0;
}

private string readLenEncStr(const(ubyte)[] buf, ref size_t pos, out bool isNull) nothrow {
    ulong slen = readLenEncInt(buf, pos, isNull);
    if (isNull || pos + slen > buf.length) return "";
    try {
        string s = (cast(const(char)[])buf[pos .. pos + cast(size_t)slen]).idup;
        pos += cast(size_t)slen;
        return s;
    } catch (Throwable) {
        pos = buf.length;
        return "";
    }
}

private string parseMysqlErrPacket(const(ubyte)[] pkt) nothrow {
    try {
        if (pkt.length < 3) return "MariaDB protocol error";
        uint errCode = cast(uint)pkt[1] | (cast(uint)pkt[2] << 8);
        size_t msgStart = 3;
        if (pkt.length >= 9 && pkt[3] == '#') msgStart = 9;
        string msg = (cast(const(char)[])pkt[msgStart .. $]).idup;
        return format("MariaDB Error %d: %s", errCode, msg);
    } catch (Throwable) {
        return "MariaDB protocol error";
    }
}

bool mariadbWireHandshakeAndQuery(
    string host,
    int port,
    string user,
    string password,
    string dbName,
    string sqlToRun,
    out string serverVersion,
    out JSONValue rowsOut,
    out string errMsg,
    out double latencyMs,
    bool readOnlySession = false
) nothrow {
    serverVersion = "";
    try { rowsOut = parseJSON("[]"); } catch (Throwable) {}
    errMsg = "";
    latencyMs = 0.0;

    ulong t0 = monotonicNs();
    string cleanHost = host.strip();
    if (cleanHost.length == 0) cleanHost = "127.0.0.1";
    int cleanPort = port > 0 ? port : 3306;

    int fd = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
    if (fd < 0) {
        fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    if (fd < 0) {
        errMsg = "Failed to create TCP socket";
        return false;
    }
    scope(exit) posixClose(fd);

    timeval tv;
    tv.tv_sec = 2;
    tv.tv_usec = 500_000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t)tv.sizeof);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t)tv.sizeof);

    sockaddr_in addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(cast(ushort)cleanPort);
    uint ipAddr = inet_addr(cleanHost.toStringz());
    if (ipAddr == 0xFFFFFFFFU) {
        auto he = gethostbyname(cleanHost.toStringz());
        if (he !is null && he.h_addr_list !is null && he.h_addr_list[0] !is null) {
            memcpy(&ipAddr, he.h_addr_list[0], 4);
        } else {
            errMsg = "Cannot resolve MariaDB host: " ~ cleanHost;
            return false;
        }
    }
    addr.sin_addr.s_addr = ipAddr;

    if (connect(fd, cast(sockaddr*)&addr, addr.sizeof) != 0) {
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        errMsg = "TCP connection refused or timed out (" ~ cleanHost ~ ":" ~ cleanPort.to!string ~ ")";
        return false;
    }

    ubyte seq = 0;
    ubyte[] hsPkt;
    if (!readMysqlPacket(fd, seq, hsPkt) || hsPkt.length == 0) {
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        errMsg = "No handshake packet received from MariaDB server";
        return false;
    }
    if (hsPkt[0] == 0xFF) {
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        errMsg = parseMysqlErrPacket(hsPkt);
        return false;
    }

    try {
        size_t pos = 1;
        while (pos < hsPkt.length && hsPkt[pos] != 0) pos++;
        serverVersion = (cast(const(char)[])hsPkt[1 .. pos]).idup;
        if (pos < hsPkt.length) pos++; // skip NUL
        pos += 4; // connection id

        ubyte[20] scramble;
        size_t sLen = 0;
        if (pos + 8 <= hsPkt.length) {
            memcpy(scramble.ptr, hsPkt.ptr + pos, 8);
            sLen = 8;
            pos += 8;
        }
        if (pos < hsPkt.length) pos++; // filler
        if (pos + 2 <= hsPkt.length) pos += 2; // cap lower
        if (pos + 16 <= hsPkt.length) {
            pos += 1; // charset
            pos += 2; // status
            pos += 2; // cap upper
            ubyte authLen = hsPkt[pos];
            pos += 1;
            pos += 10; // reserved
            size_t rem = hsPkt.length > pos ? hsPkt.length - pos : 0;
            if (rem >= 12) {
                memcpy(scramble.ptr + 8, hsPkt.ptr + pos, 12);
                sLen = 20;
            }
        }

        // Build HandshakeResponse41
        uint clientFlags = 0x00000001U | 0x00000200U | 0x00002000U | 0x00008000U | 0x00080000U;
        string cleanDb = dbName.strip();
        if (cleanDb.length > 0) clientFlags |= 0x00000008U;

        ubyte[] resp;
        resp.length = 32;
        resp[0] = cast(ubyte)(clientFlags & 0xFF);
        resp[1] = cast(ubyte)((clientFlags >> 8) & 0xFF);
        resp[2] = cast(ubyte)((clientFlags >> 16) & 0xFF);
        resp[3] = cast(ubyte)((clientFlags >> 24) & 0xFF);
        // max packet 16MB
        resp[4] = 0x00; resp[5] = 0x00; resp[6] = 0x00; resp[7] = 0x01;
        // charset 33 (utf8_general_ci)
        resp[8] = 33;
        for (size_t z = 9; z < 32; z++) resp[z] = 0;

        string cleanUser = user.strip().length > 0 ? user.strip() : "root";
        resp ~= cast(const(ubyte)[])cleanUser;
        resp ~= 0;

        if (password.length == 0 || sLen < 20) {
            resp ~= 0;
        } else {
            auto stage1 = sha1Of(cast(const(ubyte)[])password);
            auto stage2 = sha1Of(stage1[]);
            ubyte[40] seedCat;
            memcpy(seedCat.ptr, scramble.ptr, 20);
            memcpy(seedCat.ptr + 20, stage2.ptr, 20);
            auto stage3 = sha1Of(seedCat[]);
            resp ~= 20;
            for (size_t i = 0; i < 20; i++) {
                resp ~= cast(ubyte)(stage1[i] ^ stage3[i]);
            }
        }

        if (cleanDb.length > 0) {
            resp ~= cast(const(ubyte)[])cleanDb;
            resp ~= 0;
        }
        string pluginName = "mysql_native_password";
        resp ~= cast(const(ubyte)[])pluginName;
        resp ~= 0;

        if (!writeMysqlPacket(fd, cast(ubyte)(seq + 1), resp)) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = "Failed to send MariaDB auth packet";
            return false;
        }

        ubyte authSeq = 0;
        ubyte[] authResp;
        if (!readMysqlPacket(fd, authSeq, authResp) || authResp.length == 0) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = "MariaDB closed connection during authentication";
            return false;
        }

        // Handle AuthSwitchRequest (0xFE)
        if (authResp[0] == 0xFE && authResp.length > 1) {
            size_t p = 1;
            while (p < authResp.length && authResp[p] != 0) p++;
            string switchPlugin = (cast(const(char)[])authResp[1 .. p]).idup;
            if (p < authResp.length) p++;
            const(ubyte)[] switchSeed = authResp[p .. $];
            ubyte[] switchReply;
            if (switchPlugin == "mysql_native_password" && password.length > 0 && switchSeed.length >= 20) {
                auto st1 = sha1Of(cast(const(ubyte)[])password);
                auto st2 = sha1Of(st1[]);
                ubyte[40] sc;
                memcpy(sc.ptr, switchSeed.ptr, 20);
                memcpy(sc.ptr + 20, st2.ptr, 20);
                auto st3 = sha1Of(sc[]);
                for (size_t i = 0; i < 20; i++) switchReply ~= cast(ubyte)(st1[i] ^ st3[i]);
            } else if (password.length > 0) {
                switchReply ~= cast(const(ubyte)[])password;
                switchReply ~= 0;
            }
            writeMysqlPacket(fd, cast(ubyte)(authSeq + 1), switchReply);
            if (!readMysqlPacket(fd, authSeq, authResp) || authResp.length == 0) {
                latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
                errMsg = "MariaDB auth switch failed";
                return false;
            }
        }

        if (authResp[0] == 0xFF) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = parseMysqlErrPacket(authResp);
            return false;
        }

        string cleanSql = sqlToRun.strip();
        if (cleanSql.length == 0) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            ubyte[1] quitPkt = [0x01];
            writeMysqlPacket(fd, 0, quitPkt[]);
            return true;
        }

        if (readOnlySession) {
            static bool execMysqlSimpleCmd(int sockFd, string cmd, out string cmdErr) {
                cmdErr = "";
                ubyte[] pkt = new ubyte[1 + cmd.length];
                pkt[0] = 0x03;
                memcpy(pkt.ptr + 1, cmd.ptr, cmd.length);
                if (!writeMysqlPacket(sockFd, 0, pkt)) {
                    cmdErr = "Failed to send read-only transaction guard";
                    return false;
                }
                ubyte seq = 0;
                ubyte[] resp;
                if (!readMysqlPacket(sockFd, seq, resp) || resp.length == 0) {
                    cmdErr = "Empty response to read-only transaction guard";
                    return false;
                }
                if (resp[0] == 0xFF) {
                    cmdErr = parseMysqlErrPacket(resp);
                    return false;
                }
                return true;
            }
            if (!execMysqlSimpleCmd(fd, "SET SESSION TRANSACTION READ ONLY", errMsg) ||
                !execMysqlSimpleCmd(fd, "START TRANSACTION READ ONLY", errMsg)) {
                latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
                ubyte[1] quitPkt = [0x01];
                writeMysqlPacket(fd, 0, quitPkt[]);
                return false;
            }
        }
        scope(exit) {
            if (readOnlySession) {
                enum string rbSql = "ROLLBACK";
                ubyte[1 + rbSql.length] rbPkt;
                rbPkt[0] = 0x03;
                memcpy(rbPkt.ptr + 1, rbSql.ptr, rbSql.length);
                if (writeMysqlPacket(fd, 0, rbPkt[])) {
                    ubyte rbSeq = 0;
                    ubyte[] rbResp;
                    readMysqlPacket(fd, rbSeq, rbResp);
                }
            }
        }

        // Execute COM_QUERY (0x03)
        ubyte[] qPkt = new ubyte[1 + cleanSql.length];
        qPkt[0] = 0x03;
        memcpy(qPkt.ptr + 1, cleanSql.ptr, cleanSql.length);
        if (!writeMysqlPacket(fd, 0, qPkt)) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = "Failed to write COM_QUERY packet";
            return false;
        }

        ubyte qSeq = 0;
        ubyte[] qResp;
        if (!readMysqlPacket(fd, qSeq, qResp) || qResp.length == 0) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = "Empty response to COM_QUERY";
            return false;
        }
        if (qResp[0] == 0xFF) {
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            errMsg = parseMysqlErrPacket(qResp);
            return false;
        }
        if (qResp[0] == 0x00) {
            // OK packet (INSERT / UPDATE / CREATE / DELETE)
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            ubyte[1] quitPkt = [0x01];
            writeMysqlPacket(fd, 0, quitPkt[]);
            return true;
        }

        // Resultset: qResp contains column count
        size_t cPos = 0;
        bool cNull = false;
        ulong colCount = readLenEncInt(qResp, cPos, cNull);
        string[] colNames;
        for (ulong c = 0; c < colCount; c++) {
            ubyte cdSeq = 0;
            ubyte[] cdPkt;
            if (!readMysqlPacket(fd, cdSeq, cdPkt)) break;
            size_t p = 0;
            bool isN = false;
            readLenEncStr(cdPkt, p, isN); // catalog
            readLenEncStr(cdPkt, p, isN); // schema
            readLenEncStr(cdPkt, p, isN); // table
            readLenEncStr(cdPkt, p, isN); // org_table
            string colName = readLenEncStr(cdPkt, p, isN); // name
            colNames ~= colName.length > 0 ? colName : format("col_%d", c);
        }

        // Read EOF packet after column defs (if length < 9 and first byte == 0xFE)
        JSONValue[] parsedRows;
        while (true) {
            ubyte rSeq = 0;
            ubyte[] rPkt;
            if (!readMysqlPacket(fd, rSeq, rPkt) || rPkt.length == 0) break;
            if (rPkt[0] == 0xFF) {
                errMsg = parseMysqlErrPacket(rPkt);
                break;
            }
            if (rPkt[0] == 0xFE && rPkt.length < 9) {
                if (parsedRows.length == 0 && rSeq == cast(ubyte)(colCount + 1)) {
                    // This was the column-def EOF packet; continue to read row packets!
                    continue;
                }
                break; // End of row packets
            }
            size_t rp = 0;
            JSONValue rowObj = parseJSON("{}");
            for (size_t c = 0; c < colNames.length; c++) {
                bool cellNull = false;
                string cellStr = readLenEncStr(rPkt, rp, cellNull);
                if (cellNull) {
                    rowObj[colNames[c]] = JSONValue(null);
                } else {
                    rowObj[colNames[c]] = JSONValue(cellStr);
                }
            }
            parsedRows ~= rowObj;
        }
        rowsOut = JSONValue(parsedRows);
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        ubyte[1] quitPkt = [0x01];
        writeMysqlPacket(fd, 0, quitPkt[]);
        return errMsg.length == 0;
    } catch (Throwable e) {
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        errMsg = "MariaDB client exception";
        return false;
    }
}

string resolveConnectorSqliteMirrorPath(const ref DeviceDef dev) nothrow {
    if (dev.protocol == "LOCAL_SQLITE") {
        string dbFile = dev.db_name.strip().length > 0 ? dev.db_name.strip() : dev.address.strip();
        return sanitizeConnectorDataSqlitePath(dbFile, "local_historian.sqlite");
    }
    string fFile = dev.failover_sqlite_file.strip();
    return sanitizeConnectorDataSqlitePath(fFile, "local_failover.sqlite");
}

private bool insertJsonRowIntoSqliteFile(string sqlitePath, string tableName, JSONValue rowObj, bool autoSchema, out string errOut) nothrow {
    errOut = "";
    try {
        if (rowObj.type != JSONType.object) {
            errOut = "Payload is not a JSON object";
            return false;
        }
        string cleanTbl = sanitizeSqlIdent(tableName, "telemetry_log");
        string cleanLower = cleanTbl.toLower();
        if (cleanLower.startsWith("sys_") || cleanLower.startsWith("sqlite_") || cleanLower == "security_logs") {
            errOut = "Protected system table name rejected";
            return false;
        }
        string confinedPath = sanitizeConnectorDataSqlitePath(sqlitePath, "local_failover.sqlite");

        struct BindColVal {
            int kind; // 1=int64, 2=double, 3=text
            long iv;
            double dv;
            string sv;
        }
        string[] colNames;
        string[] colDefs;
        string[] placeholders;
        BindColVal[] binds;

        bool hasTs = false;
        foreach (string k, JSONValue v; rowObj.object) {
            string ck = sanitizeSqlIdent(k, "");
            if (ck.length == 0 || ck == "id") continue;
            if (ck == "recorded_at" || ck == "timestamp") hasTs = true;
            colNames ~= ck;
            placeholders ~= format("?%d", cast(int)colNames.length);
            if (v.type == JSONType.integer || v.type == JSONType.uinteger) {
                colDefs ~= ck ~ " INTEGER";
                binds ~= BindColVal(1, v.type == JSONType.integer ? v.integer : cast(long)v.uinteger, 0.0, "");
            } else if (v.type == JSONType.float_) {
                double fv = isFinite(v.floating) ? v.floating : 0.0;
                colDefs ~= ck ~ " REAL";
                binds ~= BindColVal(2, 0, fv, "");
            } else if (v.type == JSONType.true_ || v.type == JSONType.false_) {
                colDefs ~= ck ~ " INTEGER";
                binds ~= BindColVal(1, v.type == JSONType.true_ ? 1L : 0L, 0.0, "");
            } else if (v.type == JSONType.string) {
                colDefs ~= ck ~ " TEXT";
                binds ~= BindColVal(3, 0, 0.0, v.str);
            } else {
                colDefs ~= ck ~ " TEXT";
                binds ~= BindColVal(3, 0, 0.0, v.toString());
            }
        }
        if (!hasTs) {
            colNames ~= "recorded_at";
            placeholders ~= format("?%d", cast(int)colNames.length);
            colDefs ~= "recorded_at TEXT";
            binds ~= BindColVal(3, 0, 0.0, nowTimeStr());
        }
        if (colNames.length == 0) return false;

        synchronized (ensureHistorianIoMutex()) {
            sqlite3* tdb = getOrOpenPersistentSqliteHandle(confinedPath);
            if (tdb is null) {
                errOut = "Cannot open local SQLite file: " ~ confinedPath;
                return false;
            }
            if (autoSchema) {
                string createSql = format("CREATE TABLE IF NOT EXISTS %s (id INTEGER PRIMARY KEY AUTOINCREMENT, %s);", cleanTbl, colDefs.join(", "));
                execSql(tdb, createSql);
                for (size_t i = 0; i < colNames.length; i++) {
                    execSql(tdb, format("ALTER TABLE %s ADD COLUMN %s;", cleanTbl, colDefs[i]));
                }
            }
            string insSql = format("INSERT INTO %s (%s) VALUES (%s);", cleanTbl, colNames.join(", "), placeholders.join(", "));
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(tdb, insSql.toStringz(), -1, &stmt, null) != SQLITE_OK || stmt is null) {
                auto ep = sqlite3_errmsg(tdb);
                errOut = ep !is null ? fromStringz(ep).idup : "SQLite prepare error";
                return false;
            }
            scope(exit) sqlite3_finalize(stmt);
            for (size_t i = 0; i < binds.length; i++) {
                int idx = cast(int)(i + 1);
                if (binds[i].kind == 1) sqlite3_bind_int64(stmt, idx, binds[i].iv);
                else if (binds[i].kind == 2) sqlite3_bind_double(stmt, idx, binds[i].dv);
                else sqlite3_bind_text(stmt, idx, binds[i].sv.toStringz(), -1, SQLITE_TRANSIENT);
            }
            int stepRc = sqlite3_step(stmt);
            if (stepRc != SQLITE_DONE && stepRc != SQLITE_ROW) {
                auto ep = sqlite3_errmsg(tdb);
                errOut = ep !is null ? fromStringz(ep).idup : "SQLite step error";
                return false;
            }
            execSql(tdb, format("DELETE FROM %s WHERE id <= (SELECT COALESCE(MAX(id), 0) - 10000 FROM %s);", cleanTbl, cleanTbl));
            return true;
        }
    } catch (Throwable) {
        errOut = "SQLite insert exception";
        return false;
    }
}

private void buildMariaDbCreateAndInsertSql(string tableName, JSONValue rowObj, bool autoSchema, out string createSql, out string insertSql) nothrow {
    createSql = "";
    insertSql = "";
    try {
        if (rowObj.type != JSONType.object) return;
        string cleanTbl = sanitizeSqlIdent(tableName, "telemetry_log");
        string[] colNames;
        string[] colDefs;
        string[] valLiterals;
        bool hasTs = false;
        foreach (string k, JSONValue v; rowObj.object) {
            string ck = sanitizeSqlIdent(k, "");
            if (ck.length == 0 || ck == "id") continue;
            if (ck == "recorded_at" || ck == "timestamp") hasTs = true;
            colNames ~= "`" ~ ck ~ "`";
            if (v.type == JSONType.integer || v.type == JSONType.uinteger) {
                colDefs ~= "`" ~ ck ~ "` BIGINT";
                valLiterals ~= to!string(v.type == JSONType.integer ? v.integer : cast(long)v.uinteger);
            } else if (v.type == JSONType.float_) {
                colDefs ~= "`" ~ ck ~ "` DOUBLE";
                valLiterals ~= format("%g", v.floating);
            } else if (v.type == JSONType.true_ || v.type == JSONType.false_) {
                colDefs ~= "`" ~ ck ~ "` TINYINT(1)";
                valLiterals ~= (v.type == JSONType.true_ ? "1" : "0");
            } else if (v.type == JSONType.string) {
                colDefs ~= "`" ~ ck ~ "` VARCHAR(255)";
                valLiterals ~= "'" ~ escapeSqlLiteral(v.str) ~ "'";
            } else {
                colDefs ~= "`" ~ ck ~ "` TEXT";
                valLiterals ~= "'" ~ escapeSqlLiteral(v.toString()) ~ "'";
            }
        }
        if (!hasTs) {
            colNames ~= "`recorded_at`";
            colDefs ~= "`recorded_at` VARCHAR(64)";
            valLiterals ~= "'" ~ escapeSqlLiteral(nowTimeStr()) ~ "'";
        }
        if (colNames.length == 0) return;
        if (autoSchema) {
            createSql = format("CREATE TABLE IF NOT EXISTS `%s` (`id` BIGINT AUTO_INCREMENT PRIMARY KEY, %s);", cleanTbl, colDefs.join(", "));
        }
        insertSql = format("INSERT INTO `%s` (%s) VALUES (%s);", cleanTbl, colNames.join(", "), valLiterals.join(", "));
    } catch (Throwable) {}
}

private void processDbOutboxBatch(DbOutboxItem[] batch) nothrow {
    foreach (ref item; batch) {
        try {
            auto jv = parseJSON(item.json_payload);
            if (jv.type != JSONType.object) continue;

            DeviceDef dev;
            bool foundDev = false;
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                foreach (ref d; g_devices) {
                    if (d.name.toLower() == item.conn_id.toLower()) {
                        dev = d;
                        foundDev = true;
                        break;
                    }
                }
            }
            if (!foundDev) {
                dev.name = item.conn_id;
                dev.protocol = "MARIADB_MYSQL";
                dev.address = "127.0.0.1";
                dev.port = 3306;
                dev.db_name = "mech_telemetry";
                dev.db_user = "root";
                dev.failover_enabled = true;
                dev.failover_sqlite_file = "local_failover.sqlite";
                dev.auto_schema = true;
                dev.default_table = item.table_name.length > 0 ? item.table_name : "telemetry_log";
            }

            string targetTable = item.table_name.strip().length > 0 ? item.table_name.strip() : (dev.default_table.strip().length > 0 ? dev.default_table.strip() : "telemetry_log");
            string mirrorPath = resolveConnectorSqliteMirrorPath(dev);

            if (dev.protocol == "LOCAL_SQLITE") {
                ulong t0 = monotonicNs();
                string sErr;
                bool ok = insertJsonRowIntoSqliteFile(mirrorPath, targetTable, jv, dev.auto_schema, sErr);
                double latMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
                updateConnectorRuntimeMetrics(dev.name, ok ? "ONLINE" : "ERROR", ok ? "OK" : sErr, latMs, ok ? 1 : 0, 0);
            } else {
                string createSql;
                string insertSql;
                buildMariaDbCreateAndInsertSql(targetTable, jv, dev.auto_schema, createSql, insertSql);
                string srvVer;
                JSONValue dummyRows;
                string mErr;
                double latMs = 0.0;
                if (createSql.length > 0) {
                    mariadbWireHandshakeAndQuery(dev.address, dev.port, dev.db_user, dev.db_password, dev.db_name, createSql, srvVer, dummyRows, mErr, latMs);
                }
                bool remoteOk = mariadbWireHandshakeAndQuery(dev.address, dev.port, dev.db_user, dev.db_password, dev.db_name, insertSql, srvVer, dummyRows, mErr, latMs);
                string sErr;
                insertJsonRowIntoSqliteFile(mirrorPath, targetTable, jv, true, sErr);
                if (remoteOk) {
                    updateConnectorRuntimeMetrics(dev.name, "ONLINE", "OK (" ~ srvVer ~ ")", latMs, 1, 0);
                } else {
                    updateConnectorRuntimeMetrics(dev.name, dev.failover_enabled ? "FAILOVER_SPOOL" : "OFFLINE", mErr, latMs, 0, dev.failover_enabled ? 1 : 0);
                }
            }
        } catch (Throwable) {}
    }
}

void updateConnectorRuntimeMetrics(string connName, string status, string lastErr, double latencyMs, int addInserted, int addSpooled) nothrow {
    try {
        ensureDevicesMutex();
        bool matched = false;
        string dName;
        long totIns = 0;
        int spCnt = 0;
        synchronized (g_devices_mutex) {
            for (size_t i = 0; i < g_devices.length; i++) {
                if (g_devices[i].name.toLower() == connName.toLower()) {
                    g_devices[i].last_status = status;
                    g_devices[i].last_error = lastErr;
                    g_devices[i].last_latency_ms = latencyMs;
                    if (addInserted > 0) g_devices[i].total_inserted += addInserted;
                    if (addSpooled > 0) g_devices[i].spooled_count += addSpooled;
                    dName = g_devices[i].name;
                    totIns = g_devices[i].total_inserted;
                    spCnt = g_devices[i].spooled_count;
                    matched = true;
                    break;
                }
            }
        }
        if (matched) {
            synchronized (g_db_mutex) {
                if (g_db !is null) {
                    sqlite3_stmt* stmt = null;
                    string sql = "UPDATE sys_devices SET last_status=?1, last_error=?2, last_latency_ms=?3, total_inserted=?4, spooled_count=?5 WHERE name=?6;";
                    if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                        sqlite3_bind_text(stmt, 1, status.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(stmt, 2, lastErr.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_double(stmt, 3, latencyMs);
                        sqlite3_bind_int64(stmt, 4, totIns);
                        sqlite3_bind_int(stmt, 5, spCnt);
                        sqlite3_bind_text(stmt, 6, dName.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(stmt);
                        sqlite3_finalize(stmt);
                    }
                }
            }
        }
    } catch (Throwable) {}
}

void spawnMariaDbOutboxWorker() {
    ensureDbOutboxMutex();
    if (g_db_worker_started) return;
    g_db_worker_started = true;
    auto t = new Thread({
        while (true) {
            try {
                DbOutboxItem[] batch;
                synchronized (g_db_outbox_mutex) {
                    if (g_db_outbox.length > 0) {
                        size_t take = g_db_outbox.length > 64 ? 64 : g_db_outbox.length;
                        batch = g_db_outbox[0 .. take].dup;
                        g_db_outbox = g_db_outbox[take .. $];
                    }
                }
                if (batch.length > 0) {
                    processDbOutboxBatch(batch);
                } else {
                    Thread.sleep(dur!"msecs"(100));
                }
            } catch (Throwable) {
                try { Thread.sleep(dur!"msecs"(250)); } catch (Throwable) {}
            }
        }
    });
    t.isDaemon = true;
    t.start();
}

bool testDatabaseConnector(
    string connId,
    string hostOverride,
    int portOverride,
    string dbNameOverride,
    string userOverride,
    string passOverride,
    string protoOverride,
    out string statusOut,
    out string detailOut,
    out double latencyMs
) {
    statusOut = "OFFLINE";
    detailOut = "";
    latencyMs = 0.0;

    DeviceDef dev;
    dev.name = connId.strip();
    dev.protocol = protoOverride.strip().length > 0 ? protoOverride.strip() : "MARIADB_MYSQL";
    dev.address = hostOverride.strip().length > 0 ? hostOverride.strip() : "127.0.0.1";
    dev.port = portOverride > 0 ? portOverride : 3306;
    dev.db_name = dbNameOverride.strip();
    dev.db_user = userOverride.strip().length > 0 ? userOverride.strip() : "root";
    dev.db_password = passOverride;

    ensureDevicesMutex();
    synchronized (g_devices_mutex) {
        foreach (ref d; g_devices) {
            if (d.name.toLower() == dev.name.toLower()) {
                if (protoOverride.strip().length == 0) dev.protocol = d.protocol;
                if (hostOverride.strip().length == 0) dev.address = d.address;
                if (portOverride <= 0) dev.port = d.port;
                if (dbNameOverride.strip().length == 0) dev.db_name = d.db_name;
                if (userOverride.strip().length == 0) dev.db_user = d.db_user;
                if (passOverride.length == 0) dev.db_password = d.db_password;
                break;
            }
        }
    }

    if (dev.protocol == "LOCAL_SQLITE") {
        ulong t0 = monotonicNs();
        string path = resolveConnectorSqliteMirrorPath(dev);
        sqlite3* tdb = null;
        if (sqlite3_open(path.toStringz(), &tdb) == SQLITE_OK && tdb !is null) {
            execSql(tdb, "PRAGMA journal_mode=WAL;");
            sqlite3_close(tdb);
            latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            statusOut = "ONLINE";
            detailOut = "SQLite WAL engine ready (" ~ path ~ ")";
            updateConnectorRuntimeMetrics(dev.name, "ONLINE", "OK", latencyMs, 0, 0);
            return true;
        }
        statusOut = "ERROR";
        detailOut = "Unable to open SQLite file: " ~ path;
        return false;
    }

    string srvVer;
    JSONValue rows;
    string errMsg;
    bool ok = mariadbWireHandshakeAndQuery(dev.address, dev.port, dev.db_user, dev.db_password, dev.db_name, "SELECT 1 AS ok;", srvVer, rows, errMsg, latencyMs);
    if (ok) {
        statusOut = "ONLINE";
        detailOut = format("Connected to MariaDB/MySQL %s (%s:%d/%s) in %.2f ms", srvVer, dev.address, dev.port, dev.db_name, latencyMs);
        updateConnectorRuntimeMetrics(dev.name, "ONLINE", "OK (" ~ srvVer ~ ")", latencyMs, 0, 0);
        return true;
    } else {
        statusOut = "OFFLINE";
        detailOut = errMsg;
        updateConnectorRuntimeMetrics(dev.name, "OFFLINE", errMsg, latencyMs, 0, 0);
        return false;
    }
}

bool executeConnectorSql(string connId, string sqlStmt, out JSONValue rowsOut, out string errMsg, out double latencyMs, bool readOnlySession = false) nothrow {
    try { rowsOut = parseJSON("[]"); } catch (Throwable) {}
    errMsg = "";
    latencyMs = 0.0;
    try {
        DeviceDef dev;
        bool found = false;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref d; g_devices) {
                if (d.name.toLower() == connId.strip().toLower()) {
                    dev = d;
                    found = true;
                    break;
                }
            }
        }
        if (!found) {
            dev.name = connId.strip();
            dev.protocol = "LOCAL_SQLITE";
            dev.db_name = "local_historian.sqlite";
        }

        if (dev.protocol == "MARIADB_MYSQL" || dev.protocol == "POSTGRESQL") {
            string srvVer;
            bool ok = mariadbWireHandshakeAndQuery(dev.address, dev.port, dev.db_user, dev.db_password, dev.db_name, sqlStmt, srvVer, rowsOut, errMsg, latencyMs, readOnlySession);
            if (ok) {
                updateConnectorRuntimeMetrics(dev.name, "ONLINE", "OK", latencyMs, 0, 0);
                return true;
            }
            if (!dev.failover_enabled) {
                updateConnectorRuntimeMetrics(dev.name, "OFFLINE", errMsg, latencyMs, 0, 0);
                return false;
            }
            // Fall through to local failover SQLite mirror if remote MariaDB is offline
        }

        ulong t0 = monotonicNs();
        string path = resolveConnectorSqliteMirrorPath(dev);
        sqlite3* tdb = null;
        int openFlags = readOnlySession ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
        if (sqlite3_open_v2(path.toStringz(), &tdb, openFlags, null) != SQLITE_OK || tdb is null) {
            if (tdb !is null) sqlite3_close(tdb);
            errMsg = "Cannot open SQLite database: " ~ path;
            return false;
        }
        scope(exit) sqlite3_close(tdb);
        sqlite3_busy_timeout(tdb, 2500);
        installSqlStudioAuthorizer(tdb);

        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(tdb, sqlStmt.toStringz(), -1, &stmt, null) != SQLITE_OK || stmt is null) {
            auto ep = sqlite3_errmsg(tdb);
            if (ep !is null) errMsg = fromStringz(ep).idup;
            return false;
        }
        scope(exit) sqlite3_finalize(stmt);
        if (readOnlySession && sqlite3_stmt_readonly(stmt) == 0) {
            errMsg = "Only read-only SQL statements are permitted";
            return false;
        }

        int colCnt = sqlite3_column_count(stmt);
        JSONValue[] arr;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            JSONValue rObj = parseJSON("{}");
            for (int c = 0; c < colCnt; c++) {
                auto cnPtr = sqlite3_column_name(stmt, c);
                string cn = cnPtr !is null ? fromStringz(cnPtr).idup : format("col_%d", c);
                int cType = sqlite3_column_type(stmt, c);
                if (cType == SQLITE_INTEGER) rObj[cn] = JSONValue(sqlite3_column_int64(stmt, c));
                else if (cType == SQLITE_FLOAT) rObj[cn] = JSONValue(sqlite3_column_double(stmt, c));
                else if (cType == SQLITE_NULL) rObj[cn] = JSONValue(null);
                else rObj[cn] = JSONValue(colText(stmt, c));
            }
            arr ~= rObj;
            if (arr.length >= 500) break;
        }
        rowsOut = JSONValue(arr);
        latencyMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        return true;
    } catch (Throwable) {
        errMsg = "SQL execution error";
        return false;
    }
}

export extern(C) void mech_db_push(const(char)* connIdPtr, const(char)* tableNamePtr, const(char)* jsonPayloadPtr) nothrow {
    if (connIdPtr is null || jsonPayloadPtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string cid = fromStringz(connIdPtr).idup;
        string tbl = tableNamePtr !is null ? fromStringz(tableNamePtr).idup : "";
        string jStr = fromStringz(jsonPayloadPtr).idup;
        enqueueDbOutboxPush(cid, tbl, jStr);
    } catch (Throwable) {}
}

export extern(C) int mech_db_flush_dataframe(const(char)* connIdPtr, const(char)* tableNamePtr, const(char)* dfNamePtr, int clearAfter) nothrow {
    if (connIdPtr is null || dfNamePtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string cid = fromStringz(connIdPtr).idup;
        string tbl = tableNamePtr !is null ? fromStringz(tableNamePtr).idup : "";
        string dfn = fromStringz(dfNamePtr).idup;
        return enqueueDbFlushDataFrame(cid, tbl, dfn, clearAfter != 0);
    } catch (Throwable) {
        return 0;
    }
}

private __gshared char[16384][4] g_db_query_ret_ring;
private __gshared uint g_db_query_ret_idx = 0;

export extern(C) const(char)* mech_db_query(const(char)* connIdPtr, const(char)* sqlQueryPtr) nothrow {
    uint slot = (g_db_query_ret_idx++) & 3;
    g_db_query_ret_ring[slot][0] = '[';
    g_db_query_ret_ring[slot][1] = ']';
    g_db_query_ret_ring[slot][2] = 0;
    if (connIdPtr is null || sqlQueryPtr is null) return g_db_query_ret_ring[slot].ptr;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string cid = fromStringz(connIdPtr).idup;
        string sql = fromStringz(sqlQueryPtr).idup;
        JSONValue rowsOut;
        string errMsg;
        double latMs;
        if (executeConnectorSql(cid, sql, rowsOut, errMsg, latMs)) {
            string jStr = rowsOut.toString();
            size_t copyLen = jStr.length < 16383 ? jStr.length : 16383;
            if (copyLen > 0) memcpy(g_db_query_ret_ring[slot].ptr, jStr.ptr, copyLen);
            g_db_query_ret_ring[slot][copyLen] = 0;
        }
    } catch (Throwable) {}
    return g_db_query_ret_ring[slot].ptr;
}

export extern(C) int mech_db_exec(const(char)* connIdPtr, const(char)* sqlStmtPtr) nothrow {
    if (connIdPtr is null || sqlStmtPtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string cid = fromStringz(connIdPtr).idup;
        string sql = fromStringz(sqlStmtPtr).idup;
        JSONValue rowsOut;
        string errMsg;
        double latMs;
        return executeConnectorSql(cid, sql, rowsOut, errMsg, latMs) ? 1 : 0;
    } catch (Throwable) {
        return 0;
    }
}

// =========================================================================
// POWER-LOSS & BOOT-ORDER RESILIENCE:
// 1. Non-Blocking Device Circuit Breaker & Background Auto-Reconnect (2s)
// 2. Store-and-Forward Outbound Webhook Retry Queue (64 msgs, 10s/10m)
// 3. Engineer-Programmable System & Device Health SDK Primitives
// =========================================================================


__gshared bool g_link_monitor_started = false;

bool probeTcpEndpointNonBlocking(string rawHost, ushort defaultPort, int timeoutMs, out string resolvedHost, out ushort resolvedPort, out double latencyMs) nothrow {
    resolvedHost = "127.0.0.1";
    resolvedPort = defaultPort > 0 ? defaultPort : 12000;
    latencyMs = 0.0;
    try {
        string h = rawHost.strip();
        if (h.startsWith("http://")) h = h[7 .. $];
        else if (h.startsWith("https://")) h = h[8 .. $];
        auto sl = h.indexOf("/");
        if (sl >= 0) h = h[0 .. sl];
        auto col = h.indexOf(":");
        if (col > 0) {
            try {
                int p = h[col + 1 .. $].strip().to!int;
                if (p > 0 && p <= 65535) resolvedPort = cast(ushort)p;
            } catch (Exception) {}
            h = h[0 .. col].strip();
        }
        if (h.length == 0 || h == "localhost") h = "127.0.0.1";
        resolvedHost = h;

        uint addrBe = 0;
        if (inet_pton(AF_INET, h.toStringz(), &addrBe) != 1) {
            auto he = gethostbyname(h.toStringz());
            if (he is null || he.h_addr_list is null || he.h_addr_list[0] is null) return false;
            addrBe = *cast(uint*)he.h_addr_list[0];
        }

        ulong t0 = monotonicNs();
        int fd = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
        if (fd < 0) fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return false;
        scope(exit) posixClose(fd);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

        sockaddr_in sa;
        sa.sin_family = AF_INET;
        sa.sin_port = htons(resolvedPort);
        sa.sin_addr.s_addr = addrBe;

        int cr = connect(fd, cast(sockaddr*)&sa, cast(socklen_t)sa.sizeof);
        if (cr != 0) {
            if (errno != EINPROGRESS && errno != EINTR) return false;
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, timeoutMs > 0 ? timeoutMs : 150);
            if (pr <= 0) return false;
            int soErr = 0;
            socklen_t errLen = cast(socklen_t)soErr.sizeof;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) != 0 || soErr != 0) {
                return false;
            }
        }
        double ms = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        latencyMs = cast(double)(cast(long)(ms * 100.0 + 0.5)) / 100.0;
        if (latencyMs < 0.1) latencyMs = 0.1;
        return true;
    } catch (Throwable) {
        return false;
    }
}

void runDeviceLinkMonitorPass() nothrow {
    try {
        ensureDevicesMutex();
        DeviceDef[] devSnap;
        synchronized (g_devices_mutex) {
            devSnap = g_devices.dup;
        }
        foreach (ref snapDev; devSnap) {
            string dName = snapDev.name;
            string proto = snapDev.protocol.strip().toUpper();
            string subProto = snapDev.sub_protocol.strip().toUpper();
            string commM = snapDev.comm_method.strip().toUpper();
            string addr = snapDev.address.strip();

            if (proto == "LOCAL_SQLITE") {
                synchronized (g_devices_mutex) {
                    foreach (ref d; g_devices) {
                        if (d.name == dName) {
                            d.online = true;
                            d.last_seen_ms = nowMonoMs();
                            d.consec_failures = 0;
                            d.last_status = "ONLINE";
                            break;
                        }
                    }
                }
                continue;
            }
            if (proto == "DISCORD_WEBHOOK" || proto == "SLACK_WEBHOOK" || proto == "HTTPS_POST" || proto == "HTTP_REST") {
                continue;
            }

            bool isSerial = (commM == "USB" || commM == "RS-232" || commM == "RS-422" || commM == "RS-485" ||
                             proto == "USB_SERIAL" || proto == "RS232_SERIAL" || proto == "RS422_SERIAL" ||
                             proto == "RS485_SERIAL" || proto == "SERIAL" || proto == "MODBUS_RTU" ||
                             addr.startsWith("/dev/tty") || addr.startsWith("/dev/serial"));

            if (isSerial) {
                string devPath = addr.length > 0 ? addr : "/dev/ttyUSB0";
                stat_t stBuf;
                bool nodeExists = (stat(devPath.toStringz(), &stBuf) == 0);
                ulong curInode = nodeExists ? cast(ulong)stBuf.st_ino : 0;

                // Also check if any generic serial port slot holds a hung-up fd on this path
                for (int spIdx = 0; spIdx < 4; spIdx++) {
                    if (g_serial_ports[spIdx].fd >= 0) {
                        if (!nodeExists || serialFdHungUp(g_serial_ports[spIdx].fd)) {
                            string openP = fromStringz(g_serial_ports[spIdx].open_path.ptr).idup;
                            if (openP == devPath) {
                                closeGenericSerialPort(spIdx, true);
                            }
                        }
                    }
                }

                synchronized (g_device_serial_mutex) {
                    int curFd = -1;
                    ulong prevInode = 0;
                    int baud = 115200;
                    string dataFraming = "8N1";
                    bool dtrResetOnOpen = false;
                    bool stillExists = false;
                    synchronized (g_devices_mutex) {
                        foreach (ref d; g_devices) {
                            if (d.name == dName) {
                                curFd = d.serial_fd;
                                prevInode = d.serial_inode;
                                baud = d.baud_rate > 0 ? d.baud_rate : (d.port > 300 ? d.port : 115200);
                                dataFraming = d.data_framing;
                                dtrResetOnOpen = d.dtr_reset_on_open;
                                stillExists = true;
                                break;
                            }
                        }
                    }
                    if (!stillExists) continue;

                    if (curFd >= 0) {
                        bool hungUp = !nodeExists || serialFdHungUp(curFd) ||
                                      (prevInode != 0 && curInode != prevInode);
                        if (hungUp) {
                            posixClose(curFd);
                            curFd = -1;
                            synchronized (g_devices_mutex) {
                                foreach (ref d; g_devices) {
                                    if (d.name == dName) {
                                        d.serial_fd = -1;
                                        d.serial_inode = 0;
                                        d.online = false;
                                        d.consec_failures++;
                                        d.last_status = "RECONNECTING";
                                        d.last_error = "Serial device node disconnected — awaiting reconnect (" ~ devPath ~ ")";
                                        break;
                                    }
                                }
                            }
                        } else {
                            synchronized (g_devices_mutex) {
                                foreach (ref d; g_devices) {
                                    if (d.name == dName) {
                                        d.online = true;
                                        d.last_seen_ms = nowMonoMs();
                                        d.consec_failures = 0;
                                        d.last_status = "ONLINE";
                                        d.last_error = "";
                                        break;
                                    }
                                }
                            }
                        }
                    }

                    if (curFd < 0) {
                        if (!nodeExists) {
                            synchronized (g_devices_mutex) {
                                foreach (ref d; g_devices) {
                                    if (d.name == dName) {
                                        d.online = false;
                                        d.consec_failures++;
                                        d.last_status = "RECONNECTING";
                                        d.last_error = "Waiting for serial device node " ~ devPath;
                                        break;
                                    }
                                }
                            }
                        } else {
                            int newFd = openAndConfigureSerialFd(devPath.toStringz(), baud, dataFraming, commM, dtrResetOnOpen);
                            if (newFd >= 0) {
                                bool assigned = false;
                                synchronized (g_devices_mutex) {
                                    foreach (ref d; g_devices) {
                                        if (d.name == dName) {
                                            d.serial_fd = newFd;
                                            d.serial_inode = curInode;
                                            d.online = true;
                                            d.last_seen_ms = nowMonoMs();
                                            d.consec_failures = 0;
                                            d.last_latency_ms = 0.2;
                                            d.last_status = "ONLINE";
                                            d.last_error = "";
                                            assigned = true;
                                            break;
                                        }
                                    }
                                }
                                if (!assigned) {
                                    posixClose(newFd);
                                }
                            } else {
                                synchronized (g_devices_mutex) {
                                    foreach (ref d; g_devices) {
                                        if (d.name == dName) {
                                            d.online = false;
                                            d.consec_failures++;
                                            d.last_status = "RECONNECTING";
                                            d.last_error = "Cannot open serial node " ~ devPath;
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                // Ethernet device (MECH_PEER, MODBUS_TCP, TCP_SOCKET, RAW_TCP, MARIADB_MYSQL, POSTGRESQL, RAW_UDP)
                if (proto == "UDP_SOCKET" || proto == "RAW_UDP" || subProto == "RAW_UDP") {
                    synchronized (g_devices_mutex) {
                        foreach (ref d; g_devices) {
                            if (d.name == dName) {
                                d.online = true;
                                d.last_seen_ms = nowMonoMs();
                                d.consec_failures = 0;
                                d.last_status = "ONLINE";
                                break;
                            }
                        }
                    }
                    continue;
                }
                ushort defPort = 12000;
                if (snapDev.port > 0 && snapDev.port <= 65535) defPort = cast(ushort)snapDev.port;
                else if (proto == "MODBUS_TCP" || subProto == "MODBUS_TCP") defPort = 502;
                else if (proto == "MARIADB_MYSQL") defPort = 3306;
                else if (proto == "POSTGRESQL") defPort = 5432;

                string resHost;
                ushort resPort;
                double latMs = 0.0;
                string probeAddr = addr;
                string physIp = snapDev.physical_endpoint_ip.strip();
                if (g_wg_enabled && snapDev.wg_ip.strip().length > 0) {
                    probeAddr = snapDev.wg_ip.strip();
                    auto sl = probeAddr.indexOf('/');
                    if (sl > 0) probeAddr = probeAddr[0 .. sl];
                } else if (!g_wg_enabled && physIp.length > 0) {
                    probeAddr = physIp;
                }
                // <= 150 ms non-blocking socket probe (executed with zero locks held)
                bool ok = probeTcpEndpointNonBlocking(probeAddr, defPort, 150, resHost, resPort, latMs);
                if (!ok && probeAddr != physIp && physIp.length > 0) {
                    // Fallback probe on physical_endpoint_ip if wg_ip handshake is still warming up
                    ok = probeTcpEndpointNonBlocking(physIp, defPort, 150, resHost, resPort, latMs);
                }
                string peerKey = format("%s:%d", resHost, resPort);
                if (ok) {
                    synchronized (g_devices_mutex) {
                        foreach (ref d; g_devices) {
                            if (d.name == dName) {
                                d.online = true;
                                d.last_seen_ms = nowMonoMs();
                                d.consec_failures = 0;
                                d.last_latency_ms = latMs;
                                d.last_status = "ONLINE";
                                d.last_error = "";
                                break;
                            }
                        }
                    }
                    rpcClearPeerBackoff(peerKey);
                } else {
                    synchronized (g_devices_mutex) {
                        foreach (ref d; g_devices) {
                            if (d.name == dName) {
                                d.online = false;
                                d.consec_failures++;
                                d.last_status = "OFFLINE";
                                d.last_error = format("Unreachable (%s:%d, consecutive failures: %d)", resHost, resPort, d.consec_failures);
                                break;
                            }
                        }
                    }
                    rpcTripPeerBackoff(peerKey);
                }
            }
        }
    } catch (Throwable) {}
}

void spawnDeviceLinkMonitorWorker() {
    if (g_link_monitor_started) return;
    g_link_monitor_started = true;
    auto t = new Thread({
        while (true) {
            runDeviceLinkMonitorPass();
            try { Thread.sleep(dur!"msecs"(2000)); } catch (Throwable) {}
        }
    });
    t.isDaemon = true;
    t.start();
}

// =========================================================================
// STORE-AND-FORWARD OUTBOUND WEBHOOK RETRY QUEUE
// (Bounded 64-message ring buffer, 10s retry interval, 10-minute max TTL)
// =========================================================================

enum size_t WEBHOOK_QUEUE_MAX_ITEMS     = 64;
enum ulong  WEBHOOK_RETRY_INTERVAL_MS   = 10_000UL;   // 10 seconds
enum ulong  WEBHOOK_MAX_TTL_MS          = 600_000UL;  // 10 minutes

struct WebhookQueueItem {
    ulong  id;
    string name;
    string target_url;
    string protocol;
    string headers_json;
    string api_key;
    string body_json;
    string message_preview;
    ulong  enqueued_mono_ms;
    ulong  next_retry_mono_ms;
    uint   attempts;
    string last_error;
    string status; // "QUEUED", "RETRYING"
}

__gshared Mutex g_webhook_queue_mutex;
__gshared WebhookQueueItem[] g_webhook_queue;
__gshared ulong g_webhook_next_id = 1;
__gshared ulong g_webhook_delivered_total = 0;
__gshared ulong g_webhook_expired_total = 0;
__gshared bool  g_webhook_worker_started = false;

void ensureWebhookQueueMutex() nothrow {
    if (g_webhook_queue_mutex is null) {
        try {
            synchronized {
                if (g_webhook_queue_mutex is null) g_webhook_queue_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
}

private void resolveWebhookTarget(string nameOrUrl, out string connectorName, out string targetUrl, out string proto, out string hdrsJson, out string apiKey) nothrow {
    connectorName = nameOrUrl.strip();
    targetUrl = "";
    proto = "DISCORD_WEBHOOK";
    hdrsJson = "{}";
    apiKey = "";
    try {
        string clean = nameOrUrl.strip();
        if (clean.startsWith("http://") || clean.startsWith("https://")) {
            targetUrl = clean;
            string low = clean.toLower();
            if (low.indexOf("hooks.slack.com") >= 0) proto = "SLACK_WEBHOOK";
            else if (low.indexOf("discord.com/api/webhooks") >= 0 || low.indexOf("discordapp.com/api/webhooks") >= 0) proto = "DISCORD_WEBHOOK";
            else proto = "HTTPS_POST";
            return;
        }
        // 1. Check g_devices for matching webhook/API connector name
        string lowName = clean.toLower();
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref d; g_devices) {
                if (d.name.strip().toLower() == lowName) {
                    connectorName = d.name;
                    targetUrl = d.address.strip();
                    if (d.port > 0 && targetUrl.indexOf("://") < 0) {
                        targetUrl = format("http://%s:%d", targetUrl, d.port);
                    } else if (targetUrl.length > 0 && !targetUrl.startsWith("http://") && !targetUrl.startsWith("https://")) {
                        targetUrl = "http://" ~ targetUrl;
                    }
                    proto = d.protocol.strip().length ? d.protocol.strip().toUpper() : "HTTPS_POST";
                    hdrsJson = d.headers_json;
                    apiKey = d.api_key;
                    return;
                }
            }
        }
        // 2. Check /dev/shm/mech_gvl for a string global holding a webhook URL
        int gSlot = getGlobalSlotIndex(clean);
        if (gSlot >= 0 && g_mech_shm !is null) {
            string gVal = readFixedStr(g_mech_shm.globals[gSlot].str_val).strip();
            if (gVal.startsWith("http://") || gVal.startsWith("https://")) {
                targetUrl = gVal;
                return;
            }
        }
    } catch (Throwable) {}
}

bool enqueueWebhookMessage(string nameOrUrl, string message) nothrow {
    ensureWebhookQueueMutex();
    if (g_webhook_queue_mutex is null) return false;
    try {
        string cleanTarget = nameOrUrl.strip();
        string cleanMsg = message.strip();
        if (cleanTarget.length == 0 || cleanMsg.length == 0) return false;

        string connName, targetUrl, proto, hdrsJson, apiKey;
        resolveWebhookTarget(cleanTarget, connName, targetUrl, proto, hdrsJson, apiKey);
        if (targetUrl.length == 0) {
            // Allow queuing by symbolic name even if URL is configured later or is a local test endpoint
            if (cleanTarget.indexOf(":") >= 0) targetUrl = "http://" ~ cleanTarget;
            else targetUrl = "http://127.0.0.1:59999/webhook/" ~ cleanTarget;
        }

        string bodyJson;
        if (cleanMsg.startsWith("{") && cleanMsg.endsWith("}")) {
            bodyJson = cleanMsg;
        } else {
            JSONValue j = parseJSON("{}");
            if (proto == "SLACK_WEBHOOK" || targetUrl.toLower().indexOf("hooks.slack.com") >= 0) {
                j["text"] = JSONValue(cleanMsg);
            } else {
                j["content"] = JSONValue(cleanMsg);
            }
            bodyJson = j.toString();
        }

        ulong nowMs = nowMonoMs();
        synchronized (g_webhook_queue_mutex) {
            // Deduplicate if the exact same connector + message is already queued/retrying
            foreach (ref existing; g_webhook_queue) {
                if (existing.target_url == targetUrl && existing.body_json == bodyJson) {
                    return true;
                }
            }
            // Enforce bounded 64-message ring buffer
            if (g_webhook_queue.length >= WEBHOOK_QUEUE_MAX_ITEMS) {
                g_webhook_queue = g_webhook_queue[1 .. $];
            }
            WebhookQueueItem item;
            item.id = g_webhook_next_id++;
            item.name = connName;
            item.target_url = targetUrl;
            item.protocol = proto;
            item.headers_json = hdrsJson;
            item.api_key = apiKey;
            item.body_json = bodyJson;
            item.message_preview = cleanMsg.length > 96 ? cleanMsg[0 .. 96] ~ "..." : cleanMsg;
            item.enqueued_mono_ms = nowMs;
            item.next_retry_mono_ms = nowMs; // Dispatch immediately on background worker
            item.attempts = 0;
            item.last_error = "";
            item.status = "QUEUED";
            g_webhook_queue ~= item;
        }
        return true;
    } catch (Throwable) {
        return false;
    }
}

private bool attemptWebhookHttpPost(ref const(WebhookQueueItem) item, out int httpCode, out string errOut) nothrow {
    httpCode = 0;
    errOut = "";
    try {
        string url = item.target_url.strip();
        if (!url.startsWith("http://") && !url.startsWith("https://")) {
            errOut = "Invalid webhook URL scheme";
            return false;
        }
        string[] args = [
            "curl", "-sS", "--connect-timeout", "2", "-m", "4",
            "-o", "/dev/null", "-w", "%{http_code}",
            "-H", "Content-Type: application/json"
        ];
        if (item.api_key.strip().length > 0) {
            args ~= ["-H", "Authorization: Bearer " ~ item.api_key.strip()];
        }
        args ~= ["-X", "POST", "--data-raw", item.body_json, url];
        auto res = execute(args);
        string outStr = res.output.strip();
        if (outStr.length >= 3) {
            try { httpCode = outStr[$ - 3 .. $].to!int; } catch (Exception) {}
        }
        if (res.status == 0 && httpCode >= 200 && httpCode < 300) {
            return true;
        }
        if (res.status != 0) {
            errOut = format("Network/DNS unreachable (curl exit %d, HTTP %d)", res.status, httpCode);
        } else {
            errOut = format("HTTP %d response from endpoint", httpCode);
        }
        return false;
    } catch (Throwable) {
        errOut = "Transport exception";
        return false;
    }
}

private void updateWebhookDeviceStatus(string connName, string status, string lastErr, int queuedForConn, bool deliveredOne) nothrow {
    try {
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            for (size_t i = 0; i < g_devices.length; i++) {
                if (g_devices[i].name.toLower() == connName.toLower()) {
                    g_devices[i].last_status = status;
                    g_devices[i].last_error = lastErr;
                    g_devices[i].spooled_count = queuedForConn;
                    if (deliveredOne) {
                        g_devices[i].online = true;
                        g_devices[i].last_seen_ms = nowMonoMs();
                        g_devices[i].consec_failures = 0;
                        g_devices[i].total_inserted++;
                    }
                    break;
                }
            }
        }
    } catch (Throwable) {}
}

void spawnWebhookOutboxWorker() {
    ensureWebhookQueueMutex();
    if (g_webhook_worker_started) return;
    g_webhook_worker_started = true;
    auto t = new Thread({
        while (true) {
            try {
                ulong nowMs = nowMonoMs();
                bool hasDue = false;
                WebhookQueueItem dueItem;
                size_t dueIdx = 0;

                synchronized (g_webhook_queue_mutex) {
                    // First expire any messages older than 10 minutes (WEBHOOK_MAX_TTL_MS)
                    size_t w = 0;
                    for (size_t r = 0; r < g_webhook_queue.length; r++) {
                        if (nowMs > g_webhook_queue[r].enqueued_mono_ms &&
                            (nowMs - g_webhook_queue[r].enqueued_mono_ms) > WEBHOOK_MAX_TTL_MS) {
                            g_webhook_expired_total++;
                            continue;
                        }
                        g_webhook_queue[w++] = g_webhook_queue[r];
                    }
                    g_webhook_queue.length = w;

                    for (size_t i = 0; i < g_webhook_queue.length; i++) {
                        if (nowMs >= g_webhook_queue[i].next_retry_mono_ms) {
                            dueItem = g_webhook_queue[i];
                            dueIdx = i;
                            hasDue = true;
                            break;
                        }
                    }
                }

                if (!hasDue) {
                    Thread.sleep(dur!"msecs"(200));
                    continue;
                }

                int httpCode = 0;
                string errStr = "";
                bool ok = attemptWebhookHttpPost(dueItem, httpCode, errStr);
                ulong afterMs = nowMonoMs();
                int remForConn = 0;

                synchronized (g_webhook_queue_mutex) {
                    // Find item by id in case queue shifted
                    ptrdiff_t foundIdx = -1;
                    for (size_t i = 0; i < g_webhook_queue.length; i++) {
                        if (g_webhook_queue[i].id == dueItem.id) {
                            foundIdx = cast(ptrdiff_t)i;
                            break;
                        }
                    }
                    if (foundIdx >= 0) {
                        if (ok) {
                            // Remove delivered item
                            g_webhook_delivered_total++;
                            for (size_t k = cast(size_t)foundIdx; k + 1 < g_webhook_queue.length; k++) {
                                g_webhook_queue[k] = g_webhook_queue[k + 1];
                            }
                            g_webhook_queue.length = g_webhook_queue.length - 1;
                        } else {
                            g_webhook_queue[foundIdx].attempts++;
                            g_webhook_queue[foundIdx].status = "RETRYING";
                            g_webhook_queue[foundIdx].last_error = errStr;
                            g_webhook_queue[foundIdx].next_retry_mono_ms = afterMs + WEBHOOK_RETRY_INTERVAL_MS;
                        }
                    }
                    foreach (ref q; g_webhook_queue) {
                        if (q.name.toLower() == dueItem.name.toLower()) remForConn++;
                    }
                }

                if (ok) {
                    updateWebhookDeviceStatus(dueItem.name, "ONLINE", "", remForConn, true);
                } else {
                    updateWebhookDeviceStatus(dueItem.name, "RETRYING", errStr, remForConn, false);
                }
            } catch (Throwable) {
                try { Thread.sleep(dur!"msecs"(250)); } catch (Throwable) {}
            }
        }
    });
    t.isDaemon = true;
    t.start();
}

int getWebhookQueueDepth() nothrow @nogc {
    return cast(int)g_webhook_queue.length;
}

JSONValue buildWebhookQueueJson() {
    ensureWebhookQueueMutex();
    JSONValue res = parseJSON("{}");
    JSONValue[] itemsArr;
    ulong nowMs = nowMonoMs();
    if (g_webhook_queue_mutex !is null) {
        synchronized (g_webhook_queue_mutex) {
            foreach (ref item; g_webhook_queue) {
                JSONValue j = parseJSON("{}");
                j["id"] = JSONValue(cast(long)item.id);
                j["name"] = JSONValue(item.name);
                j["protocol"] = JSONValue(item.protocol);
                j["status"] = JSONValue(item.status);
                j["attempts"] = JSONValue(cast(long)item.attempts);
                j["message_preview"] = JSONValue(item.message_preview);
                j["last_error"] = JSONValue(item.last_error);
                long ageSec = nowMs >= item.enqueued_mono_ms ? cast(long)((nowMs - item.enqueued_mono_ms) / 1000UL) : 0;
                long nextRetrySec = item.next_retry_mono_ms > nowMs ? cast(long)((item.next_retry_mono_ms - nowMs) / 1000UL) : 0;
                j["age_sec"] = JSONValue(ageSec);
                j["next_retry_sec"] = JSONValue(nextRetrySec);
                itemsArr ~= j;
            }
        }
    }
    res["depth"] = JSONValue(cast(long)itemsArr.length);
    res["max_capacity"] = JSONValue(cast(long)WEBHOOK_QUEUE_MAX_ITEMS);
    res["retry_interval_sec"] = JSONValue(cast(long)(WEBHOOK_RETRY_INTERVAL_MS / 1000UL));
    res["max_ttl_sec"] = JSONValue(cast(long)(WEBHOOK_MAX_TTL_MS / 1000UL));
    res["delivered_total"] = JSONValue(cast(long)g_webhook_delivered_total);
    res["expired_total"] = JSONValue(cast(long)g_webhook_expired_total);
    res["items"] = JSONValue(itemsArr);
    return res;
}


export extern(C) int mech_dev_is_online(const(char)* devId) nothrow {
    if (devId is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string q = fromStringz(devId).idup.strip().toLower();
        if (q.length == 0) return 0;
        {
            import hal.hal_mechlink : getMechLinkOnlineAndStaleMs;
            bool mlOnline = false;
            double mlStale = 0.0;
            if (getMechLinkOnlineAndStaleMs(q, mlOnline, mlStale)) {
                return mlOnline ? 1 : 0;
            }
        }
        {
            import hal.hal_mech_mini : getMechMiniOnlineAndStaleMs;
            bool mmOnline = false;
            double mmStale = 0.0;
            if (getMechMiniOnlineAndStaleMs(q, mmOnline, mmStale)) {
                return mmOnline ? 1 : 0;
            }
        }
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref d; g_devices) {
                if (d.name.strip().toLower() == q || d.address.strip().toLower() == q) {
                    return d.online ? 1 : 0;
                }
            }
        }
    } catch (Throwable) {}
    return 0;
}

export extern(C) double mech_dev_stale_ms(const(char)* devId) nothrow {
    if (devId is null) return 999999999.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string q = fromStringz(devId).idup.strip().toLower();
        if (q.length == 0) return 999999999.0;
        {
            import hal.hal_mechlink : getMechLinkOnlineAndStaleMs;
            bool mlOnline = false;
            double mlStale = 999999999.0;
            if (getMechLinkOnlineAndStaleMs(q, mlOnline, mlStale)) {
                return mlStale;
            }
        }
        {
            import hal.hal_mech_mini : getMechMiniOnlineAndStaleMs;
            bool mmOnline = false;
            double mmStale = 999999999.0;
            if (getMechMiniOnlineAndStaleMs(q, mmOnline, mmStale)) {
                return mmStale;
            }
        }
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref d; g_devices) {
                if (d.name.strip().toLower() == q || d.address.strip().toLower() == q) {
                    if (d.last_seen_ms == 0) return 999999999.0;
                    ulong nowMs = nowMonoMs();
                    return nowMs >= d.last_seen_ms ? cast(double)(nowMs - d.last_seen_ms) : 0.0;
                }
            }
        }
    } catch (Throwable) {}
    return 999999999.0;
}

export extern(C) int mech_webhook_send(const(char)* nameOrUrl, const(char)* message) nothrow {
    if (nameOrUrl is null || message is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string target = fromStringz(nameOrUrl).idup;
        string msg = fromStringz(message).idup;
        return enqueueWebhookMessage(target, msg) ? 1 : 0;
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) int mech_webhook_queue_depth() nothrow @nogc {
    return getWebhookQueueDepth();
}

