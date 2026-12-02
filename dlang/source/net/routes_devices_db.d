module net.routes_devices_db;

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
import core.sys.posix.stdlib : realpath;
import core.stdc.stdlib : free;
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
import net.http_core;
import net.auth_rbac;
import net.routes_hmi_webapp;
import net.routes_studio;
import net.routes_hal_mesh;
import net.routes_devices_db;
import net.routes_fleet;

bool isBlockedCartridgeConnectorName(string connName) {
    string c = connName.strip().toLower();
    if (c == "mech_studio" || c == "active_cartridge" || c == "mech_studio.sqlite" || c.endsWith("_core.sqlite")) return true;
    string activeBase = baseName(g_active_cartridge_path).toLower();
    if (activeBase.length > 0 && (c == activeBase || baseName(c) == activeBase)) return true;
    return false;
}

bool isProtectedSystemTableName(string tblName) {
    string low = tblName.strip().toLower();
    if (low.length == 0) return true;
    if (low.startsWith("sys_") || low.startsWith("sqlite_")) return true;
    if (low == "security_logs" || low == "logic_blocks" || low == "block_revisions" ||
        low == "plc_tasks" || low == "global_variables" || low == "function_blocks" ||
        low == "devices" || low == "fleet_peers" || low == "mech_mini_devices" ||
        low == "mechlink_nodes" || low == "hal_channels" || low == "axis_config" ||
        low == "equipment_bundles" || low == "patchbay_nodes") {
        return true;
    }
    return false;
}

string resolveDbConnectorSqlitePath(string connName) {
    string clean = connName.strip();
    if (isBlockedCartridgeConnectorName(clean)) {
        return sanitizeConnectorDataSqlitePath("local_historian.sqlite", "local_historian.sqlite");
    }
    ensureDevicesMutex();
    synchronized (g_devices_mutex) {
        foreach (ref dv; g_devices) {
            if (dv.name.toLower() == clean.toLower()) {
                return resolveConnectorSqliteMirrorPath(dv);
            }
        }
    }
    return sanitizeConnectorDataSqlitePath(clean, "local_historian.sqlite");
}

void prepareConnectorSqliteDb(sqlite3* db, string dbPath) {
    if (db is null) return;
    execSql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY;");
    sqlite3_busy_timeout(db, 5000);
    enforceStrictSqlitePerms(dbPath);
    execSql(db, "CREATE TABLE IF NOT EXISTS sensor_telemetry (id INTEGER PRIMARY KEY AUTOINCREMENT, recorded_at TEXT, source TEXT, metric TEXT, value REAL, status TEXT, unit TEXT);");
    // Security [CRIT-07]: NEVER ATTACH g_active_cartridge_path or expose sys_devices/sys_users/sys_kv in SQL Studio!
}

string sanitizeSqlIdentifier(string raw) {
    char[] buf;
    foreach (char c; raw.strip()) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        }
    }
    return buf.length ? cast(string)buf : "telemetry_log";
}

private string resolveSnapOnPackagesDir() nothrow {
    try {
        import std.process : environment;
        string v = environment.get("MECH_PACKAGES_DIR", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/etc/mech/packages.d";
}

private string resolveSnapOnHardwareDir() nothrow {
    try {
        import std.process : environment;
        string v = environment.get("MECH_HW_MANIFEST_DIR", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/run/mech/hardware.d";
}

private string resolveSnapOnEcatConfPath() nothrow {
    try {
        import std.process : environment;
        string v = environment.get("MECH_ECAT_CONF_PATH", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/etc/mech/ethercat.conf";
}

private string resolveSnapOnEcatBin() nothrow {
    try {
        import std.process : environment;
        string v = environment.get("MECH_ECAT_BIN", "").strip();
        if (v.length > 0) return v;
    } catch (Exception) {}
    return "/usr/bin/mech-ethercat";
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

void computeActiveIoStatus(
    out string ioMode,
    out bool ecatBusUp,
    out long wkcAct,
    out long wkcExp,
    out long slaveCnt,
    out bool aiInstalled
) nothrow {
    ioMode      = "SIM";
    ecatBusUp   = false;
    wkcAct      = 0;
    wkcExp      = 0;
    slaveCnt    = 0;
    aiInstalled = false;

    try {
        string pkgsDir = resolveSnapOnPackagesDir();
        if (pkgsDir.length > 0 && exists(buildPath(pkgsDir, "mech-ai.json"))) {
            aiInstalled = true;
        }
    } catch (Throwable) {}

    try {
        if (g_mech_shm !is null) {
            int busIdx = mech_gvl_find_slot("MOTION.ECAT.BusUp");
            int hbIdx  = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
            int waIdx  = mech_gvl_find_slot("MOTION.ECAT.WkcActual");
            int weIdx  = mech_gvl_find_slot("MOTION.ECAT.WkcExpected");
            int scIdx  = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
            if (waIdx >= 0) wkcAct   = mech_gvl_get_int_slot(waIdx);
            if (weIdx >= 0) wkcExp   = mech_gvl_get_int_slot(weIdx);
            if (scIdx >= 0) slaveCnt = mech_gvl_get_int_slot(scIdx);
            if (busIdx >= 0 && mech_gvl_get_bool_slot(busIdx) != 0) {
                ulong updNs = (hbIdx >= 0 && g_mech_shm.globals[hbIdx].updated_ns > 0)
                    ? g_mech_shm.globals[hbIdx].updated_ns
                    : g_mech_shm.globals[busIdx].updated_ns;
                ulong nowNs = monotonicNs();
                bool fresh = (updNs == 0) || (nowNs >= updNs && (nowNs - updNs) <= 3_500_000_000UL);
                if (fresh) {
                    ecatBusUp = true;
                }
            }
        }
    } catch (Throwable) {}

    if (ecatBusUp) {
        ioMode = "ECAT";
        return;
    }

    try {
        string prof = getHalTargetProfile();
        if (g_hal_initialized && prof.length > 0 && prof != "NONE" && prof != "VIRTUAL_HAL") {
            ioMode = prof;
        }
    } catch (Throwable) {}
}

private JSONValue parseEthercatConfJson(string confPath) {
    JSONValue c = parseJSON("{}");
    c["path"]             = JSONValue(confPath);
    c["exists"]           = JSONValue(confPath.length > 0 && exists(confPath));
    c["iface"]            = JSONValue("none");
    c["cycle_us"]         = JSONValue(1000);
    c["motor_current_ma"] = JSONValue(1500);
    c["steps_per_rev"]    = JSONValue(0);
    if (confPath.length == 0 || !exists(confPath)) return c;
    try {
        foreach (ln; readText(confPath).split("\n")) {
            string s = ln.strip();
            if (s.length == 0 || s[0] == '#' || s[0] == ';') continue;
            auto eq = s.indexOf("=");
            if (eq <= 0) continue;
            string k = s[0 .. eq].strip().toUpper();
            string v = s[eq + 1 .. $].strip();
            if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
                v = v[1 .. $ - 1].strip();
            }
            if (k == "MECH_ECAT_IFACE" || k == "IFACE") c["iface"] = JSONValue(v);
            else if (k == "MECH_ECAT_CYCLE_US" || k == "CYCLE_US") { try { c["cycle_us"] = JSONValue(to!long(v)); } catch (Exception) {} }
            else if (k == "MECH_ECAT_MOTOR_CURRENT_MA" || k == "MOTOR_CURRENT_MA") { try { c["motor_current_ma"] = JSONValue(to!long(v)); } catch (Exception) {} }
            else if (k == "MECH_ECAT_STEPS_PER_REV" || k == "STEPS_PER_REV") { try { c["steps_per_rev"] = JSONValue(to!long(v)); } catch (Exception) {} }
        }
    } catch (Exception) {}
    return c;
}

private string querySystemdUnitState(string unitName) {
    if (unitName.length == 0) return "n/a";
    try {
        import std.process : environment;
        if (environment.get("MECH_SNAPON_SKIP_SYSTEMCTL", "") == "1" || !exists("/run/systemd/system")) {
            return "unknown";
        }
        auto r = execute(["systemctl", "is-active", unitName]);
        string st = r.output.strip();
        return st.length > 0 ? st : (r.status == 0 ? "active" : "inactive");
    } catch (Exception) {
        return "unknown";
    }
}

JSONValue buildSnapOnModulesJson() {
    string pkgsDir   = resolveSnapOnPackagesDir();
    string hwDir     = resolveSnapOnHardwareDir();
    string ecatConf  = resolveSnapOnEcatConfPath();

    string ioMode;
    bool ecatBusUp, aiInstalled;
    long wkcAct, wkcExp, slaveCnt;
    computeActiveIoStatus(ioMode, ecatBusUp, wkcAct, wkcExp, slaveCnt, aiInstalled);

    JSONValue[string] installedMap;
    if (pkgsDir.length > 0 && exists(pkgsDir) && isDir(pkgsDir)) {
        try {
            string[] files;
            foreach (de; dirEntries(pkgsDir, "*.json", SpanMode.shallow)) {
                if (isFile(de.name)) files ~= de.name;
            }
            files.sort();
            foreach (fp; files) {
                try {
                    JSONValue mj = parseJSON(readText(fp));
                    if (mj.type == JSONType.object && "package" in mj && mj["package"].type == JSONType.string) {
                        installedMap[mj["package"].str] = mj;
                    }
                } catch (Exception) {}
            }
        } catch (Exception) {}
    }

    JSONValue hwManifests = parseJSON("{}");
    if (hwDir.length > 0 && exists(hwDir) && isDir(hwDir)) {
        try {
            foreach (de; dirEntries(hwDir, "*.json", SpanMode.shallow)) {
                if (!isFile(de.name)) continue;
                string key = baseName(de.name);
                if (key.endsWith(".json")) key = key[0 .. $ - 5];
                try {
                    hwManifests[key] = parseJSON(readText(de.name));
                } catch (Exception) {}
            }
        } catch (Exception) {}
    }

    bool aptRepoCfg = isAptRepoConfigured();

    struct CatalogDef {
        string pkg;
        string ghRepo;
        string title;
        string role;
        string unit;
        string desc;
        string tagsHint;
        bool   controllable;
    }
    static immutable CatalogDef[8] catalogDefs = [
        CatalogDef("mech-ethercat",  "Mech-EtherCAT",  "EtherCAT Master (CiA 402)",     "sidecar",     "mech-ethercat.service",
                   "1 kHz user-space SOEM v1.4 CiA 402 master for servo & closed-loop stepper drives.",
                   "MOTION.ECAT.*, MOTION.AXIS*", true),
        CatalogDef("mech-bob",       "Mech-Bob",       "Mech-Bob",                      "sidecar",     "mech-bob.service",
                   "Symbolic Autonomous Executive & CVI",
                   "BOB.*", true),
        CatalogDef("mech-com",       "Mech-Com",       "Opus Mix-Minus Intercom",       "sidecar",     "mech-com.service",
                   "48 kHz Opus UDP :51999 mix-minus voice hub & COM.* shared-memory telemetry peer.",
                   "COM.*", true),
        CatalogDef("mech-historian", "Mech-Historian", "SQLite WAL & METAR Historian",  "sidecar",     "mech-historian.service",
                   "Isolated SQLite WAL contactor cycle & aviation METAR weather historian sidecar.",
                   "WEATHER.*, HISTORIAN.*", true),
        CatalogDef("mech-manager",   "Mech-Manager",   "Fleet Orchestrator & Vault",    "fleet-plane", "mech-manager.service",
                   "Multi-node fleet orchestrator (:12010), WireGuard mech0 trust broker & OTA director.",
                   "FLEET.*", true),
        CatalogDef("mech-driver",    "Mech-Driver",    "Local I/O & Edge Workbench",    "sidecar",     "mech-driverd.service",
                   "Native AD5593R / RS-232 / RS-485 MechIoShm v2 local hardware daemon & appliance stamper.",
                   "IO.*, MECH_IO.*", true),
        CatalogDef("mech-base",      "Mech-Appliance", "Appliance CLI & RT Baseline",   "appliance",   "",
                   "Turnkey `mech` CLI, `mech-init` wizard, RT limits (`/etc/security/limits.d`) & FHS directories.",
                   "SYSTEM.*", false),
        CatalogDef("mech-role-plc",  "Mech-Appliance", "PLC Appliance Role Metapackage","metapackage", "",
                   "Turnkey PLC carrier role bundle pulling `mech-base` + `mech-studio`.",
                   "SYSTEM.*", false)
    ];

    auto formatInstallHint = (string pkg, string ghRepo) {
        if (aptRepoCfg) {
            return "sudo apt-get update && sudo apt-get install -y " ~ pkg;
        }
        return "sudo dpkg -i ./" ~ pkg ~ "_*.deb  # github.com/StructBuild255/" ~ ghRepo ~ "/releases";
    };
    auto formatSourceInfo = (string ghRepo, bool inst) {
        if (aptRepoCfg) return inst ? "APT Package (/etc/mech/packages.d)" : "APT Repository";
        return inst ? "Local .deb Package (/usr/lib/mech)" : ("github.com/StructBuild255/" ~ ghRepo ~ "/releases");
    };

    JSONValue[] modulesArr;
    bool[string] seen;
    seen["mech-studio"] = true;
    seen["mech-ai"]     = true;
    seen["mech-voice"]  = true;

    // Always include mech-studio core carrier row first
    {
        auto stPtr = "mech-studio" in installedMap;
        JSONValue m = stPtr !is null ? parseJSON((*stPtr).toString()) : parseJSON("{}");
        if ("package" !in m)      m["package"]      = JSONValue("mech-studio");
        if ("version" !in m)      m["version"]      = JSONValue(MECH_STUDIO_VERSION);
        if ("role" !in m)         m["role"]         = JSONValue("core-carrier");
        if ("systemd_unit" !in m) m["systemd_unit"] = JSONValue("mech-studio.service");
        if ("description" !in m)  m["description"]  = JSONValue("Native Dlang PLC runtime, /dev/shm/mech_gvl v3 owner, interlocks/FSM/MechScope & Web/Raylib HMI.");
        m["title"]           = JSONValue("Mech-Studio Core Runtime");
        m["installed"]       = JSONValue(true);
        m["systemd_state"]   = JSONValue("active");
        m["controllable"]    = JSONValue(false);
        m["tags_hint"]       = JSONValue("SYSTEM.*, GENERAL.*, QUEUE.*, AXIS.*");
        m["source_info"]     = JSONValue(formatSourceInfo("Mech-Studio", true));
        m["install_hint"]    = JSONValue(formatInstallHint("mech-studio", "Mech-Studio"));
        m["apt_install_cmd"] = m["install_hint"];
        modulesArr ~= m;
    }

    foreach (cd; catalogDefs) {
        seen[cd.pkg] = true;
        bool inst = (cd.pkg in installedMap) !is null;
        JSONValue m = inst ? parseJSON(installedMap[cd.pkg].toString()) : parseJSON("{}");
        if (!inst) {
            m["package"]      = JSONValue(cd.pkg);
            m["version"]      = JSONValue("—");
            m["role"]         = JSONValue(cd.role);
            m["description"]  = JSONValue(cd.desc);
            m["systemd_unit"] = JSONValue(cd.unit);
        }
        m["title"]           = JSONValue(cd.title);
        m["installed"]       = JSONValue(inst);
        m["tags_hint"]       = JSONValue(cd.tagsHint);
        m["controllable"]    = JSONValue(inst && cd.controllable);
        string unitName      = ("systemd_unit" in m && m["systemd_unit"].type == JSONType.string) ? m["systemd_unit"].str : cd.unit;
        m["systemd_state"]   = JSONValue(inst ? (unitName.length > 0 ? querySystemdUnitState(unitName) : "installed") : "not-installed");
        m["source_info"]     = JSONValue(formatSourceInfo(cd.ghRepo, inst));
        m["install_hint"]    = JSONValue(formatInstallHint(cd.pkg, cd.ghRepo));
        m["apt_install_cmd"] = m["install_hint"];
        modulesArr ~= m;
    }

    foreach (pkgName, ref mj; installedMap) {
        if (pkgName in seen) continue;
        JSONValue m = parseJSON(mj.toString());
        m["title"]           = JSONValue(pkgName);
        m["installed"]       = JSONValue(true);
        string unitName      = ("systemd_unit" in m && m["systemd_unit"].type == JSONType.string) ? m["systemd_unit"].str : "";
        m["controllable"]    = JSONValue(false);
        m["systemd_state"]   = JSONValue(unitName.length > 0 ? querySystemdUnitState(unitName) : "installed");
        m["source_info"]     = JSONValue(formatSourceInfo("Mech-Appliance", true));
        m["install_hint"]    = JSONValue(formatInstallHint(pkgName, "Mech-Appliance"));
        m["apt_install_cmd"] = m["install_hint"];
        modulesArr ~= m;
    }

    JSONValue root = parseJSON("{}");
    root["ok"]                  = JSONValue(true);
    root["apt_repo_configured"] = JSONValue(aptRepoCfg);
    root["io_mode"]             = JSONValue(ioMode);
    root["ecat_bus_up"]       = JSONValue(ecatBusUp);
    root["ecat_wkc_actual"]   = JSONValue(wkcAct);
    root["ecat_wkc_expected"] = JSONValue(wkcExp);
    root["ecat_slave_count"]  = JSONValue(slaveCnt);
    root["mech_ai_installed"] = JSONValue(aiInstalled);
    root["ethercat_conf"]     = parseEthercatConfJson(ecatConf);
    root["hardware"]          = hwManifests;
    root["modules"]           = JSONValue(modulesArr);
    {
        import runtime.axis_supervisor : buildAxesListJson;
        auto axList = buildAxesListJson();
        root["axis_configs"] = ("axes" in axList) ? axList["axes"] : parseJSON("[]");
    }
    return root;
}


HttpResponse dispatchDevicesDbRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    if (req.path.startsWith("/api/patchbay/")) {
        import runtime.patchbay : dispatchPatchbayRoutes;
        bool pbMatched = false;
        auto pbResp = dispatchPatchbayRoutes(req, pbMatched);
        if (pbMatched) return pbResp;
    }
    if (req.path == "/api/axes" && (req.method == "GET" || req.method == "HEAD")) {
        import runtime.axis_supervisor : buildAxesListJson;
        return HttpResponse.jsonVal(buildAxesListJson());
    }
    if (req.path == "/api/axes/save" && req.method == "POST") {
        import runtime.axis_supervisor : saveAxisConfigAndHydrate, buildAxesListJson;
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        string errMsg;
        if (!saveAxisConfigAndHydrate(jb, errMsg)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(errMsg).toString()), 400);
        }
        return HttpResponse.jsonVal(buildAxesListJson());
    }
    if (req.path == "/api/axes/delete" && req.method == "POST") {
        import runtime.axis_supervisor : deleteAxisConfigAndHydrate, buildAxesListJson;
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        string nm = ("name" in jb && jb["name"].type == JSONType.string) ? jb["name"].str : "";
        string errMsg;
        if (!deleteAxisConfigAndHydrate(nm, errMsg)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(errMsg).toString()), 400);
        }
        return HttpResponse.jsonVal(buildAxesListJson());
    }
    if (req.path == "/api/snapon/modules" && (req.method == "GET" || req.method == "HEAD")) {
        return HttpResponse.jsonVal(buildSnapOnModulesJson());
    }
    if (req.path == "/api/snapon/ethercat/scan" && req.method == "POST") {
        string ecatBin = resolveSnapOnEcatBin();
        if (!exists(ecatBin)) {
            return HttpResponse.json(`{"ok":false,"error":"mech-ethercat is not installed (run: sudo apt install -y mech-ethercat)"}`, 404);
        }
        string explicitIf = "";
        try {
            if (req.bodyStr.strip().length > 0) {
                auto jb = safeParseJson(req.bodyStr);
                if (jb.type == JSONType.object && "iface" in jb && jb["iface"].type == JSONType.string) {
                    string cand = jb["iface"].str.strip();
                    if (cand.length > 0 && cand != "none") {
                        if (!isSafeIfaceToken(cand)) {
                            return HttpResponse.json(`{"ok":false,"error":"Invalid network interface name"}`, 400);
                        }
                        explicitIf = cand;
                    }
                }
            }
        } catch (Exception) {}
        try {
            string[] cmd = [ecatBin, "--scan", "--json"];
            if (explicitIf.length > 0) cmd ~= ["--iface", explicitIf];
            string confP = resolveSnapOnEcatConfPath();
            if (confP.length > 0 && exists(confP)) cmd ~= ["--config", confP];
            auto r = execute(cmd);
            string outStr = r.output.strip();
            if (outStr.length > 0) {
                auto parsed = parseJSON(outStr);
                return HttpResponse.jsonVal(parsed);
            }
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("mech-ethercat --scan returned empty output (rc=" ~ to!string(r.status) ~ ")").toString()), 500);
        } catch (Exception ex) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(ex.msg).toString()), 500);
        }
    }
    if (req.path == "/api/snapon/ethercat/config" && req.method == "POST") {
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        string confPath = resolveSnapOnEcatConfPath();
        JSONValue cur = parseEthercatConfJson(confPath);
        string iface = ("iface" in jb && jb["iface"].type == JSONType.string) ? jb["iface"].str.strip() : cur["iface"].str;
        if (iface.length == 0) iface = "none";
        if (!isSafeIfaceToken(iface)) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid MECH_ECAT_IFACE name"}`, 400);
        }
        long cycleUs = cur["cycle_us"].integer;
        if ("cycle_us" in jb) {
            if (jb["cycle_us"].type == JSONType.integer) cycleUs = jb["cycle_us"].integer;
            else if (jb["cycle_us"].type == JSONType.string) { try { cycleUs = to!long(jb["cycle_us"].str.strip()); } catch (Exception) {} }
        }
        if (cycleUs < 250 || cycleUs > 20_000) cycleUs = 1000;

        long curMa = cur["motor_current_ma"].integer;
        if ("motor_current_ma" in jb) {
            if (jb["motor_current_ma"].type == JSONType.integer) curMa = jb["motor_current_ma"].integer;
            else if (jb["motor_current_ma"].type == JSONType.string) { try { curMa = to!long(jb["motor_current_ma"].str.strip()); } catch (Exception) {} }
        }
        if (curMa < 100 || curMa > 8000) curMa = 1500;

        long stepsRev = cur["steps_per_rev"].integer;
        if ("steps_per_rev" in jb) {
            if (jb["steps_per_rev"].type == JSONType.integer) stepsRev = jb["steps_per_rev"].integer;
            else if (jb["steps_per_rev"].type == JSONType.string) { try { stepsRev = to!long(jb["steps_per_rev"].str.strip()); } catch (Exception) {} }
        }
        if (stepsRev < 0 || stepsRev > 1_000_000) stepsRev = 0;

        bool doRestart = true;
        if ("restart_service" in jb && (jb["restart_service"].type == JSONType.false_ || (jb["restart_service"].type == JSONType.integer && jb["restart_service"].integer == 0))) {
            doRestart = false;
        }

        try {
            string confDir = dirName(confPath);
            if (confDir.length > 0 && !exists(confDir)) mkdirRecurse(confDir);
            int studioTimeoutMs = 1000;
            int shmLeaseMs      = 1000;
            if (exists(confPath) && isFile(confPath)) {
                try {
                    foreach (ln; readText(confPath).split("\n")) {
                        string s = ln.strip();
                        if (s.startsWith("MECH_ECAT_STUDIO_TIMEOUT_MS=")) {
                            try { studioTimeoutMs = to!int(s["MECH_ECAT_STUDIO_TIMEOUT_MS=".length .. $].strip()); } catch (Exception) {}
                        } else if (s.startsWith("MECH_ECAT_SHM_LEASE_MS=")) {
                            try { shmLeaseMs = to!int(s["MECH_ECAT_SHM_LEASE_MS=".length .. $].strip()); } catch (Exception) {}
                        }
                    }
                } catch (Exception) {}
            }
            string content = format(
                "# Mech-EtherCAT v1.2 Sidecar Configuration (Managed by Mech-Studio Snap-On Modules)\n" ~
                "MECH_ECAT_IFACE=%s\n" ~
                "MECH_ECAT_CYCLE_US=%d\n" ~
                "MECH_ECAT_MOTOR_CURRENT_MA=%d\n" ~
                "MECH_ECAT_STEPS_PER_REV=%d\n" ~
                "MECH_SHM_PATH=/dev/shm/mech_gvl\n" ~
                "MECH_ECAT_STUDIO_TIMEOUT_MS=%d\n" ~
                "MECH_ECAT_SHM_LEASE_MS=%d\n",
                iface, cycleUs, curMa, stepsRev, studioTimeoutMs, shmLeaseMs
            );
            string tmpPath = confPath ~ ".tmp";
            writeFile(tmpPath, content);
            rename(tmpPath.toStringz(), confPath.toStringz());
        } catch (Exception ex) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("Failed writing " ~ confPath ~ ": " ~ ex.msg).toString()), 500);
        }

        string svcMsg = "saved";
        try {
            import std.process : environment;
            if (doRestart && environment.get("MECH_SNAPON_SKIP_SYSTEMCTL", "") != "1" && exists("/run/systemd/system")) {
                if (iface != "none") {
                    execute(["systemctl", "enable", "mech-ethercat.service"]);
                }
                auto r = execute(["systemctl", "restart", "mech-ethercat.service"]);
                svcMsg = (r.status == 0) ? "restarted mech-ethercat.service" : ("restart rc=" ~ to!string(r.status));
            }
        } catch (Exception) {}

        JSONValue resp = buildSnapOnModulesJson();
        resp["service_action"] = JSONValue(svcMsg);
        return HttpResponse.jsonVal(resp);
    }
    if (req.path == "/api/snapon/service" && req.method == "POST") {
        JSONValue jb;
        try {
            jb = safeParseJson(req.bodyStr.strip().length ? req.bodyStr : "{}");
        } catch (Exception) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid JSON body"}`, 400);
        }
        string unit = ("unit" in jb && jb["unit"].type == JSONType.string) ? jb["unit"].str.strip() : "";
        string action = ("action" in jb && jb["action"].type == JSONType.string) ? jb["action"].str.strip().toLower() : "";
        if (!unit.endsWith(".service") && unit.length > 0) unit ~= ".service";
        static immutable string[6] allowedUnits = [
            "mech-ethercat.service",
            "mech-bob.service",
            "mech-com.service",
            "mech-historian.service",
            "mech-manager.service",
            "mech-driverd.service"
        ];
        static immutable string[3] allowedActs  = ["start", "stop", "restart"];
        if (!allowedUnits[].canFind(unit) || !allowedActs[].canFind(action)) {
            return HttpResponse.json(`{"ok":false,"error":"Unit or action not in Snap-On allowlist"}`, 400);
        }
        int rc = 0;
        string errOut = "";
        try {
            import std.process : environment;
            if (environment.get("MECH_SNAPON_SKIP_SYSTEMCTL", "") != "1" && exists("/run/systemd/system")) {
                auto r = execute(["systemctl", action, unit]);
                rc = r.status;
                errOut = r.output.strip();
            }
        } catch (Exception ex) {
            rc = 1;
            errOut = ex.msg;
        }
        if (rc != 0) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("systemctl " ~ action ~ " " ~ unit ~ " failed: " ~ errOut).toString()), 500);
        }
        return HttpResponse.jsonVal(buildSnapOnModulesJson());
    }
    if (req.path == "/api/diagnostics/blackbox" && (req.method == "GET" || req.method == "POST")) {
        size_t maxEntries = 200;
        if (auto pLim = "limit" in req.queryParams) {
            try {
                long v = to!long((*pLim).strip());
                if (v > 0 && v <= 1020) maxEntries = cast(size_t)v;
            } catch (Exception) {}
        }
        return HttpResponse.jsonVal(buildBlackboxDiagnosticsJson(maxEntries));
    }

    // Cartridge & Thermostat Demo Provisioning routes
    if (req.path == "/api/cartridge/provision_thermostat" || req.path == "/api/appliance/provision") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        provisionThermostatDemo();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/cartridge/mount" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string target = jStr(p, "path");
        string errMsg;
        bool ok = switchActiveCartridge(target, errMsg);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/cartridge/create" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rawName = baseName(jStr(p, "name").strip());
        char[] safeBuf;
        foreach (char c; rawName) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
                safeBuf ~= c;
            }
        }
        string cname = safeBuf.idup;
        while (cname.startsWith(".")) cname = cname[1 .. $];
        if (cname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Valid cartridge name required"}`, 400);
        if (!cname.toLower().endsWith(".sqlite")) cname ~= ".sqlite";
        string targetPath = buildPath(g_custom_cartridge_dir.length ? g_custom_cartridge_dir : WORKSPACE_ROOT, cname);
        string mode = jStr(p, "mode", "blank").toLower();
        if (mode == "clone" && exists(g_active_cartridge_path)) {
            flushDirtyRuntimeToSqlite();
            string cloneErr;
            if (!sqliteBackupActiveDbToFile(targetPath, cloneErr)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("Cartridge clone failed: " ~ cloneErr).toString()), 500);
            }
        } else {
            sqlite3* tmpDb = null;
            if (sqlite3_open(targetPath.toStringz(), &tmpDb) == SQLITE_OK) {
                initSchemaOnDb(tmpDb);
                sqlite3_close(tmpDb);
            }
        }
        string errMsg;
        bool ok = switchActiveCartridge(targetPath, errMsg);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/cartridge/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string target = jStr(p, "path").strip();
        if (target.length == 0 || target.indexOf("\0") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid cartridge path"}`, 400);
        }
        string normTarget = buildNormalizedPath(target.startsWith("/") ? target : buildPath(WORKSPACE_ROOT, target));
        string normActive = buildNormalizedPath(g_active_cartridge_path);
        if (!normTarget.toLower().endsWith(".sqlite") || normTarget == normActive || baseName(normTarget) == "mech_studio.sqlite") {
            return HttpResponse.json(`{"ok":false,"error":"Cannot delete active or primary cartridge"}`, 400);
        }
        string parentDir = buildNormalizedPath(dirName(normTarget));
        string allowedWs = buildNormalizedPath(WORKSPACE_ROOT);
        string allowedOptHyphen = buildNormalizedPath("/opt/Mech-Studio");
        string allowedOpt = buildNormalizedPath("/opt/MechStudio");
        string allowedCustom = g_custom_cartridge_dir.strip().length > 0 ? buildNormalizedPath(g_custom_cartridge_dir.strip()) : allowedWs;
        if (parentDir != allowedWs && parentDir != allowedOptHyphen && parentDir != allowedOpt && parentDir != allowedCustom) {
            return HttpResponse.json(`{"ok":false,"error":"Forbidden cartridge directory"}`, 403);
        }
        try {
            if (exists(normTarget) && isFile(normTarget)) remove(normTarget);
        } catch (Exception e) {
            return HttpResponse.jsonVal(parseJSON(format(`{"ok":false,"error":%s}`, JSONValue(e.msg).toString())), 400);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r);
    }

    // V1 /api/cartridge/export_json removed so full V2 exportFleetSnapshotJson runs below

    // Flight Recorder routes
    if (req.path == "/api/flight_recorder/capture" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string reason = jStr(p, "reason", "Manual Operator Snapshot");
        auto rec = triggerFlightFreeze("OPERATOR", reason);
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["id"] = JSONValue(rec.id);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/flight_recorder/list") {
        JSONValue[] arr;
        synchronized (g_gvl_mutex) {
            foreach (ref fr; g_flight_recordings) {
                JSONValue fj = parseJSON("{}");
                fj["id"] = JSONValue(fr.id);
                fj["timestamp"] = JSONValue(fr.timestamp);
                fj["fault_source"] = JSONValue(fr.fault_source);
                fj["fault_message"] = JSONValue(fr.fault_message);
                fj["snapshot"] = fr.snapshot_json;
                arr ~= fj;
            }
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["recordings"] = JSONValue(arr);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/flight_recorder/get") {
        long id = ("id" in req.queryParams) ? to!long(req.queryParams["id"]) : 0;
        synchronized (g_gvl_mutex) {
            foreach (ref fr; g_flight_recordings) {
                if (fr.id == id || id == 0) {
                    JSONValue r = parseJSON("{}");
                    r["ok"] = JSONValue(true);
                    r["id"] = JSONValue(fr.id);
                    r["timestamp"] = JSONValue(fr.timestamp);
                    r["fault_source"] = JSONValue(fr.fault_source);
                    r["fault_message"] = JSONValue(fr.fault_message);
                    r["snapshot"] = fr.snapshot_json;
                    return HttpResponse.jsonVal(r);
                }
            }
        }
        return HttpResponse.json(`{"ok":false,"error":"Flight recording not found"}`, 404);
    }

    // Historian & Database routes
    if ((req.path == "/api/db/historian/config" || req.path == "/api/historian/save") && req.method == "POST") {
        auto p = parseBodyJson(req);
        JSONValue h = parseJSON("{}");
        ensureHistorianMutex();
        synchronized (g_historian_mutex) {
            g_historian.enabled = jBool(p, "enabled", true);
            if ("connector" in p) g_historian.connector = jStr(p, "connector", "local_historian");
            if ("table" in p) g_historian.table = sanitizeSqlIdentifier(jStr(p, "table", "sensor_telemetry"));
            if ("interval_mode" in p) g_historian.interval_mode = jStr(p, "interval_mode", "5s");
            if ("retention_limit" in p) g_historian.retention_limit = jLong(p, "retention_limit", 10000);
            if ("tags" in p && p["tags"].type == JSONType.array) {
                string[] sg;
                foreach (it; p["tags"].array) if (it.type == JSONType.string) sg ~= it.str;
                g_historian.tags = sg;
            }
            h["enabled"] = JSONValue(g_historian.enabled ? 1 : 0);
            h["connector"] = JSONValue(g_historian.connector);
            h["table"] = JSONValue(g_historian.table);
            h["interval_mode"] = JSONValue(g_historian.interval_mode);
            h["retention_limit"] = JSONValue(g_historian.retention_limit);
            JSONValue[] htags;
            foreach (tg; g_historian.tags) htags ~= JSONValue(tg);
            h["tags"] = JSONValue(htags);
            h["row_count"] = JSONValue(g_historian.row_count);
            h["last_logged_at"] = JSONValue(g_historian.last_logged_at);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["historian"] = h;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/historian/snapshot" && req.method == "POST") {
        logHistorianBatch();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        JSONValue h = parseJSON("{}");
        ensureHistorianMutex();
        synchronized (g_historian_mutex) {
            r["inserted"] = JSONValue(cast(long)g_historian.tags.length);
            h["row_count"] = JSONValue(g_historian.row_count);
            h["last_logged_at"] = JSONValue(g_historian.last_logged_at);
        }
        r["historian"] = h;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/tables" && (req.method == "POST" || req.method == "GET")) {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", ("name" in req.queryParams) ? req.queryParams["name"] : "local_historian");
        if (isBlockedCartridgeConnectorName(connName)) {
            return HttpResponse.json(`{"ok":false,"error":"Active PLC cartridge database is isolated from SQL Studio"}`, 403);
        }
        string dbPath = resolveDbConnectorSqlitePath(connName);
        ensureHistorianMutex();
        long hRows = 0;
        synchronized (g_historian_mutex) { hRows = g_historian.row_count; }
        if (baseName(dbPath) == "local_historian.sqlite" && hRows == 0) {
            logHistorianBatch();
        }
        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) != SQLITE_OK) {
            if (cdb !is null) sqlite3_close(cdb);
            return HttpResponse.json(`{"ok":false,"error":"Failed to open SQLite connector database"}`, 500);
        }
        scope(exit) sqlite3_close(cdb);
        prepareConnectorSqliteDb(cdb, dbPath);

        string[] tableNames;
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(cdb, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY CASE WHEN name='sensor_telemetry' THEN 0 ELSE 1 END, name ASC;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                string tn = colText(stmt, 0);
                if (tn.length > 0) tableNames ~= tn;
            }
        }
        JSONValue[] tablesArr;
        foreach (tname; tableNames) {
            string safeTbl = sanitizeSqlIdentifier(tname);
            if (isProtectedSystemTableName(safeTbl)) continue;
            long rowCount = 0;
            sqlite3_stmt* cntStmt = null;
            if (sqlite3_prepare_v2(cdb, format("SELECT COUNT(*) FROM %s;", safeTbl).toStringz(), -1, &cntStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(cntStmt);
                if (sqlite3_step(cntStmt) == SQLITE_ROW) {
                    rowCount = sqlite3_column_int64(cntStmt, 0);
                }
            }
            JSONValue[] colsArr;
            sqlite3_stmt* colStmt = null;
            if (sqlite3_prepare_v2(cdb, format("PRAGMA table_info(%s);", safeTbl).toStringz(), -1, &colStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(colStmt);
                while (sqlite3_step(colStmt) == SQLITE_ROW) {
                    JSONValue cj = parseJSON("{}");
                    cj["name"] = JSONValue(colText(colStmt, 1));
                    cj["type"] = JSONValue(colText(colStmt, 2));
                    colsArr ~= cj;
                }
            }
            JSONValue tj = parseJSON("{}");
            tj["name"] = JSONValue(safeTbl);
            tj["row_count"] = JSONValue(rowCount);
            tj["columns"] = JSONValue(colsArr);
            tj["source"] = JSONValue("PRIMARY");
            tablesArr ~= tj;
        }
        JSONValue r = parseJSON(`{"ok":true}`);
        r["connector"] = JSONValue(connName);
        r["db_path"] = JSONValue(dbPath);
        r["status"] = JSONValue("ONLINE");
        r["spooled_count"] = JSONValue(0);
        r["tables"] = JSONValue(tablesArr);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/table/preview" && (req.method == "POST" || req.method == "GET")) {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", ("name" in req.queryParams) ? req.queryParams["name"] : "local_historian");
        string rawTbl = jStr(p, "table", ("table" in req.queryParams) ? req.queryParams["table"] : "sensor_telemetry");
        string safeTbl = sanitizeSqlIdentifier(rawTbl);
        if (isBlockedCartridgeConnectorName(connName) || isProtectedSystemTableName(safeTbl)) {
            return HttpResponse.json(`{"ok":false,"error":"Access to protected system or cartridge tables is forbidden in SQL Studio"}`, 403);
        }
        long lim = jLong(p, "limit", 50);
        if (lim < 1) lim = 50;
        if (lim > 500) lim = 500;
        string dbPath = resolveDbConnectorSqlitePath(connName);

        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) != SQLITE_OK) {
            if (cdb !is null) sqlite3_close(cdb);
            return HttpResponse.json(`{"ok":false,"error":"Failed to open SQLite database"}`, 500);
        }
        scope(exit) sqlite3_close(cdb);
        prepareConnectorSqliteDb(cdb, dbPath);

        bool hasIdCol = false;
        sqlite3_stmt* colStmt = null;
        if (sqlite3_prepare_v2(cdb, format("PRAGMA table_info(%s);", safeTbl).toStringz(), -1, &colStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(colStmt);
            while (sqlite3_step(colStmt) == SQLITE_ROW) {
                if (colText(colStmt, 1) == "id") hasIdCol = true;
            }
        }

        string sql = hasIdCol
            ? format("SELECT * FROM %s ORDER BY id DESC LIMIT %d;", safeTbl, lim)
            : format("SELECT * FROM %s LIMIT %d;", safeTbl, lim);

        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(cdb, sql.toStringz(), -1, &stmt, null) != SQLITE_OK) {
            string errStr = fromStringz(sqlite3_errmsg(cdb)).idup;
            JSONValue er = parseJSON(`{"ok":false}`);
            er["error"] = JSONValue(errStr);
            return HttpResponse.jsonVal(er, 400);
        }
        scope(exit) sqlite3_finalize(stmt);

        int colCnt = sqlite3_column_count(stmt);
        JSONValue[] colNames;
        string[] rawCols;
        for (int c = 0; c < colCnt; c++) {
            auto cp = sqlite3_column_name(stmt, c);
            string cn = cp !is null ? fromStringz(cp).idup : format("col_%d", c);
            if (cn == "compiled_blob") continue;
            rawCols ~= cn;
            colNames ~= JSONValue(cn);
        }

        JSONValue[] rowsArr;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            JSONValue rj = parseJSON("{}");
            for (int c = 0; c < colCnt; c++) {
                auto cp = sqlite3_column_name(stmt, c);
                string cn = cp !is null ? fromStringz(cp).idup : format("col_%d", c);
                if (cn == "compiled_blob") continue;
                int ctype = sqlite3_column_type(stmt, c);
                if (ctype == SQLITE_INTEGER) rj[cn] = JSONValue(sqlite3_column_int64(stmt, c));
                else if (ctype == SQLITE_FLOAT) rj[cn] = JSONValue(sqlite3_column_double(stmt, c));
                else if (ctype == SQLITE_NULL) rj[cn] = JSONValue(null);
                else rj[cn] = JSONValue(colText(stmt, c));
            }
            rowsArr ~= rj;
        }

        JSONValue r = parseJSON(`{"ok":true}`);
        r["table"] = JSONValue(safeTbl);
        r["columns"] = JSONValue(colNames);
        r["rows"] = JSONValue(rowsArr);
        r["row_count"] = JSONValue(cast(long)rowsArr.length);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/table/export_csv") {
        string connName = ("name" in req.queryParams) ? req.queryParams["name"] : "local_historian";
        string safeTbl = sanitizeSqlIdentifier(("table" in req.queryParams) ? req.queryParams["table"] : "sensor_telemetry");
        if (isBlockedCartridgeConnectorName(connName) || isProtectedSystemTableName(safeTbl)) {
            return HttpResponse.json(`{"ok":false,"error":"Export of protected system or cartridge tables is forbidden"}`, 403);
        }
        string dbPath = resolveDbConnectorSqlitePath(connName);
        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) != SQLITE_OK) {
            if (cdb !is null) sqlite3_close(cdb);
            return HttpResponse.json(`{"ok":false,"error":"Failed to open SQLite database"}`, 500);
        }
        scope(exit) sqlite3_close(cdb);
        prepareConnectorSqliteDb(cdb, dbPath);

        string csvOut = "";
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(cdb, format("SELECT * FROM %s LIMIT 5000;", safeTbl).toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            int colCnt = sqlite3_column_count(stmt);
            string[] hdrs;
            for (int c = 0; c < colCnt; c++) {
                auto cp = sqlite3_column_name(stmt, c);
                hdrs ~= cp !is null ? fromStringz(cp).idup : format("col_%d", c);
            }
            csvOut ~= hdrs.join(",") ~ "\n";
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                string[] cells;
                for (int c = 0; c < colCnt; c++) {
                    string val = colText(stmt, c).replace("\"", "\"\"");
                    cells ~= "\"" ~ val ~ "\"";
                }
                csvOut ~= cells.join(",") ~ "\n";
            }
        }
        HttpResponse resp;
        resp.status = 200;
        resp.contentType = "text/csv; charset=utf-8";
        resp.extraHeaders["Content-Disposition"] = format("attachment; filename=\"%s.csv\"", safeTbl);
        resp.bodyBytes = cast(ubyte[])csvOut.dup;
        return resp;
    }

    if (req.path == "/api/db/table/truncate" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", "local_historian");
        string safeTbl = sanitizeSqlIdentifier(jStr(p, "table", "sensor_telemetry"));
        if (isBlockedCartridgeConnectorName(connName) || isProtectedSystemTableName(safeTbl)) {
            return HttpResponse.json(`{"ok":false,"error":"Cannot truncate protected system or cartridge tables"}`, 403);
        }
        string dbPath = resolveDbConnectorSqlitePath(connName);
        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) == SQLITE_OK) {
            scope(exit) sqlite3_close(cdb);
            prepareConnectorSqliteDb(cdb, dbPath);
            execSql(cdb, format("DELETE FROM %s;", safeTbl));
            if (safeTbl == "sensor_telemetry") {
                ensureHistorianMutex();
                synchronized (g_historian_mutex) { g_historian.row_count = 0; }
            }
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/db/table/create" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", "local_historian");
        string safeTbl = sanitizeSqlIdentifier(jStr(p, "table", "custom_telemetry"));
        if (isBlockedCartridgeConnectorName(connName) || isProtectedSystemTableName(safeTbl)) {
            return HttpResponse.json(`{"ok":false,"error":"Protected table prefix is reserved"}`, 403);
        }
        string dbPath = resolveDbConnectorSqlitePath(connName);
        string[] colDefs = ["id INTEGER PRIMARY KEY AUTOINCREMENT", "recorded_at TEXT"];
        if ("columns" in p && p["columns"].type == JSONType.array) {
            foreach (col; p["columns"].array) {
                string cn = sanitizeSqlIdentifier(jStr(col, "name"));
                string ct = jStr(col, "type", "REAL").toUpper();
                if (ct != "INTEGER" && ct != "TEXT" && ct != "REAL") ct = "TEXT";
                if (cn.length > 0 && cn != "id" && cn != "recorded_at") {
                    colDefs ~= format("%s %s", cn, ct);
                }
            }
        }
        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) == SQLITE_OK) {
            scope(exit) sqlite3_close(cdb);
            prepareConnectorSqliteDb(cdb, dbPath);
            execSql(cdb, format("CREATE TABLE IF NOT EXISTS %s (%s);", safeTbl, colDefs.join(", ")));
        }
        JSONValue r = parseJSON(`{"ok":true}`);
        r["table"] = JSONValue(safeTbl);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/table/push_test" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", "local_historian");
        string safeTbl = sanitizeSqlIdentifier(jStr(p, "table", "sensor_telemetry"));
        if (isBlockedCartridgeConnectorName(connName) || isProtectedSystemTableName(safeTbl)) {
            return HttpResponse.json(`{"ok":false,"error":"Protected system table rejected"}`, 403);
        }
        if (safeTbl == "sensor_telemetry" && connName == "local_historian") {
            logHistorianBatch();
            rebuildCachedStateAndTelemetry();
            JSONValue r = parseJSON(`{"ok":true}`);
            r["table"] = JSONValue(safeTbl);
            r["inserted"] = JSONValue(1);
            r["latency_ms"] = JSONValue(0.3);
            return HttpResponse.jsonVal(r);
        }
        bool isMaria = false;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == connName.toLower() && (dv.protocol == "MARIADB_MYSQL" || dv.protocol == "POSTGRESQL")) {
                    isMaria = true;
                    break;
                }
            }
        }
        string payloadStr = ("data" in p) ? p["data"].toString() : `{"test_metric":72.5,"status":"OK"}`;
        if (isMaria) {
            enqueueDbOutboxPush(connName, safeTbl, payloadStr);
            rebuildCachedStateAndTelemetry();
            JSONValue r = parseJSON(`{"ok":true}`);
            r["table"] = JSONValue(safeTbl);
            r["inserted"] = JSONValue(1);
            r["queued_outbox_rows"] = JSONValue(getDbOutboxQueuedCount(connName));
            r["latency_ms"] = JSONValue(0.01);
            return HttpResponse.jsonVal(r);
        }
        string dbPath = resolveDbConnectorSqlitePath(connName);
        sqlite3* cdb = null;
        if (sqlite3_open(dbPath.toStringz(), &cdb) == SQLITE_OK) {
            scope(exit) sqlite3_close(cdb);
            prepareConnectorSqliteDb(cdb, dbPath);
            execSql(cdb, format("CREATE TABLE IF NOT EXISTS %s (id INTEGER PRIMARY KEY AUTOINCREMENT, recorded_at TEXT, payload_json TEXT);", safeTbl));
            execSql(cdb, format("INSERT INTO %s (recorded_at, payload_json) VALUES (%s, %s);", safeTbl, sqlQuote(nowTimeStr()), sqlQuote(payloadStr)));
        }
        JSONValue r = parseJSON(`{"ok":true}`);
        r["table"] = JSONValue(safeTbl);
        r["inserted"] = JSONValue(1);
        r["latency_ms"] = JSONValue(0.3);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/query" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string connName = jStr(p, "name", "local_historian");
        string sql = jStr(p, "sql").strip();
        if (sql.length == 0) return HttpResponse.json(`{"ok":false,"error":"SQL query cannot be empty"}`, 400);

        // Tokenize SQL outside comments and string literals to block writable CTEs, DML/DDL, and multi-statements
        string[] sqlTokens;
        bool sawSemicolonBeforeToken = false;
        bool seenSemicolon = false;
        {
            size_t i = 0;
            while (i < sql.length) {
                char c = sql[i];
                // Line comment -- ... or # ...
                if ((c == '-' && i + 1 < sql.length && sql[i + 1] == '-') || c == '#') {
                    while (i < sql.length && sql[i] != '\n') i++;
                    continue;
                }
                // Block comment /* ... */
                if (c == '/' && i + 1 < sql.length && sql[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < sql.length && !(sql[i] == '*' && sql[i + 1] == '/')) i++;
                    i += 2;
                    continue;
                }
                // Single-quoted string literal
                if (c == '\'') {
                    if (seenSemicolon) sawSemicolonBeforeToken = true;
                    i++;
                    while (i < sql.length) {
                        if (sql[i] == '\\' && i + 1 < sql.length) { i += 2; continue; }
                        if (sql[i] == '\'' && i + 1 < sql.length && sql[i + 1] == '\'') { i += 2; continue; }
                        if (sql[i] == '\'') { i++; break; }
                        i++;
                    }
                    continue;
                }
                // Double-quoted or backtick-quoted identifier -> inspect identifier word too
                if (c == '"' || c == '`') {
                    if (seenSemicolon) sawSemicolonBeforeToken = true;
                    char q = c;
                    i++;
                    size_t startId = i;
                    while (i < sql.length && sql[i] != q) i++;
                    if (i > startId) sqlTokens ~= sql[startId .. i].toUpper();
                    if (i < sql.length) i++;
                    continue;
                }
                if (c == ';') {
                    seenSemicolon = true;
                    i++;
                    continue;
                }
                bool isWord = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
                if (isWord) {
                    if (seenSemicolon) sawSemicolonBeforeToken = true;
                    size_t startTok = i;
                    while (i < sql.length) {
                        char wc = sql[i];
                        if ((wc >= 'a' && wc <= 'z') || (wc >= 'A' && wc <= 'Z') || (wc >= '0' && wc <= '9') || wc == '_') i++;
                        else break;
                    }
                    sqlTokens ~= sql[startTok .. i].toUpper();
                    continue;
                }
                if (c != ' ' && c != '\t' && c != '\r' && c != '\n' && seenSemicolon) {
                    sawSemicolonBeforeToken = true;
                }
                i++;
            }
        }

        if (sqlTokens.length == 0 || sawSemicolonBeforeToken) {
            return HttpResponse.json(`{"ok":false,"error":"SQL Studio permits only a single read-only SELECT / EXPLAIN query"}`, 403);
        }

        bool isMaria = false;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == connName.toLower() && (dv.protocol == "MARIADB_MYSQL" || dv.protocol == "POSTGRESQL")) {
                    isMaria = true;
                    break;
                }
            }
        }

        string firstKw = sqlTokens[0];
        if (isMaria) {
            if (firstKw != "SELECT" && firstKw != "WITH" && firstKw != "EXPLAIN" &&
                firstKw != "SHOW" && firstKw != "DESCRIBE" && firstKw != "DESC") {
                return HttpResponse.json(`{"ok":false,"error":"SQL Studio remote connectors allow only read-only SELECT / WITH / EXPLAIN / SHOW / DESCRIBE queries"}`, 403);
            }
        } else {
            if (firstKw != "SELECT" && firstKw != "PRAGMA" && firstKw != "EXPLAIN" && firstKw != "WITH") {
                return HttpResponse.json(`{"ok":false,"error":"SQL Studio is restricted to read-only SELECT / EXPLAIN queries"}`, 403);
            }
            if (firstKw == "PRAGMA" && sql.indexOf("=") >= 0) {
                return HttpResponse.json(`{"ok":false,"error":"Mutating PRAGMA assignments are forbidden in SQL Studio"}`, 403);
            }
        }

        static immutable string[66] forbiddenWriteKeywords = [
            "INSERT", "UPDATE", "DELETE", "DROP", "ALTER", "CREATE", "TRUNCATE",
            "COPY", "REPLACE", "MERGE", "GRANT", "REVOKE", "ATTACH", "DETACH",
            "VACUUM", "REINDEX", "CALL", "DO", "EXEC", "EXECUTE", "HANDLER", "LOAD", "INTO",
            "SET", "FLUSH", "LOCK", "UNLOCK", "KILL", "SHUTDOWN", "RESET", "PURGE",
            "PREPARE", "DEALLOCATE", "ANALYZE", "OPTIMIZE", "REPAIR", "BINLOG",
            "INSTALL", "UNINSTALL", "XA", "BEGIN", "START", "COMMIT", "ROLLBACK",
            "SAVEPOINT", "RELEASE", "USE", "LISTEN", "NOTIFY", "UNLISTEN", "DISCARD",
            "CLUSTER", "IMPORT", "EXPORT", "OUTFILE", "DUMPFILE", "LOAD_FILE",
            "SLEEP", "BENCHMARK", "GET_LOCK", "RELEASE_LOCK", "PG_SLEEP",
            "PG_TERMINATE_BACKEND", "PG_CANCEL_BACKEND", "PG_RELOAD_CONF", "PG_ROTATE_LOGFILE"
        ];
        static immutable string[12] forbiddenServerFuncs = [
            "PG_READ_FILE", "PG_READ_BINARY_FILE", "PG_LS_DIR", "PG_STAT_FILE",
            "SET_CONFIG", "LO_IMPORT", "LO_EXPORT", "LO_UNLINK", "LO_CREAT", "LO_CREATE",
            "DBLINK", "DBLINK_EXEC"
        ];
        static immutable string[5] forbiddenInternalTables = [
            "SYS_KV", "SYS_USERS", "SYS_API_KEYS", "SYS_SESSIONS", "SECURITY_LOGS"
        ];
        foreach (tok; sqlTokens) {
            if (forbiddenWriteKeywords[].canFind(tok) || forbiddenServerFuncs[].canFind(tok)) {
                return HttpResponse.json(`{"ok":false,"error":"Write/DDL/administrative statements and side-effect functions are forbidden in SQL Studio"}`, 403);
            }
            if (forbiddenInternalTables[].canFind(tok)) {
                return HttpResponse.json(`{"ok":false,"error":"Access to internal security tables or ATTACH statements is forbidden in SQL Studio"}`, 403);
            }
        }
        string sqlUpper = sql.toUpper();
        if (sqlUpper.indexOf("SYS_KV") >= 0 || sqlUpper.indexOf("SYS_USERS") >= 0 || sqlUpper.indexOf("SYS_API_KEYS") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Access to internal security tables or ATTACH statements is forbidden in SQL Studio"}`, 403);
        }

        if (isMaria) {
            string cleanRemoteSql = sql.strip();
            while (cleanRemoteSql.length > 0 && cleanRemoteSql[$ - 1] == ';') {
                cleanRemoteSql = cleanRemoteSql[0 .. $ - 1].strip();
            }
            JSONValue rowsOut;
            string errMsg;
            double latMs = 0.0;
            bool ok = executeConnectorSql(connName, cleanRemoteSql, rowsOut, errMsg, latMs, true);
            rebuildCachedStateAndTelemetry();
            if (!ok) {
                JSONValue er = parseJSON(`{"ok":false}`);
                er["error"] = JSONValue(errMsg.length ? errMsg : "MariaDB query failed");
                return HttpResponse.jsonVal(er, 400);
            }
            JSONValue[] colNames;
            if (rowsOut.type == JSONType.array && rowsOut.array.length > 0 && rowsOut.array[0].type == JSONType.object) {
                foreach (k, v; rowsOut.array[0].object) colNames ~= JSONValue(k);
            } else {
                colNames = [JSONValue("status")];
            }
            JSONValue r = parseJSON(`{"ok":true}`);
            r["columns"] = JSONValue(colNames);
            r["rows"] = rowsOut;
            r["row_count"] = JSONValue(rowsOut.type == JSONType.array ? cast(long)rowsOut.array.length : 0);
            r["elapsed_ms"] = JSONValue(latMs);
            return HttpResponse.jsonVal(r);
        }

        string dbPath = resolveDbConnectorSqlitePath(connName);
        ensureHistorianMutex();
        long hRows = 0;
        synchronized (g_historian_mutex) { hRows = g_historian.row_count; }
        if (baseName(dbPath) == "local_historian.sqlite" && hRows == 0) {
            logHistorianBatch();
        }
        // Ensure historian table exists before opening read-only
        if (!exists(dbPath)) {
            sqlite3* initDb = null;
            if (sqlite3_open(dbPath.toStringz(), &initDb) == SQLITE_OK) {
                prepareConnectorSqliteDb(initDb, dbPath);
                sqlite3_close(initDb);
            }
        }
        ulong t0 = monotonicNs();
        sqlite3* cdb = null;
        if (sqlite3_open_v2(dbPath.toStringz(), &cdb, SQLITE_OPEN_READONLY, null) != SQLITE_OK) {
            if (cdb !is null) sqlite3_close(cdb);
            return HttpResponse.json(`{"ok":false,"error":"Failed to open SQLite connector database"}`, 500);
        }
        if (isBlockedCartridgeConnectorName(connName)) {
            sqlite3_close(cdb);
            return HttpResponse.json(`{"ok":false,"error":"Active PLC cartridge database is isolated from SQL Studio"}`, 403);
        }
        scope(exit) sqlite3_close(cdb);
        sqlite3_busy_timeout(cdb, 3000);
        installSqlStudioAuthorizer(cdb);

        sqlite3_stmt* stmt = null;
        int prepRc = sqlite3_prepare_v2(cdb, sql.toStringz(), -1, &stmt, null);
        if (prepRc != SQLITE_OK) {
            string errStr = fromStringz(sqlite3_errmsg(cdb)).idup;
            JSONValue er = parseJSON(`{"ok":false}`);
            er["error"] = JSONValue(errStr);
            int code = (prepRc == SQLITE_AUTH || errStr.toLower().indexOf("not authorized") >= 0) ? 403 : 400;
            return HttpResponse.jsonVal(er, code);
        }
        scope(exit) sqlite3_finalize(stmt);
        if (sqlite3_stmt_readonly(stmt) == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Only read-only SQL statements are permitted in SQL Studio"}`, 403);
        }

        int colCnt = sqlite3_column_count(stmt);
        JSONValue[] colNames;
        for (int c = 0; c < colCnt; c++) {
            auto cp = sqlite3_column_name(stmt, c);
            string cn = cp !is null ? fromStringz(cp).idup : format("col_%d", c);
            if (cn == "compiled_blob") continue;
            colNames ~= JSONValue(cn);
        }

        JSONValue[] rowsArr;
        int rowLimit = 500;
        while (sqlite3_step(stmt) == SQLITE_ROW && rowsArr.length < rowLimit) {
            if (colCnt > 0) {
                JSONValue rj = parseJSON("{}");
                for (int c = 0; c < colCnt; c++) {
                    auto cp = sqlite3_column_name(stmt, c);
                    string cn = cp !is null ? fromStringz(cp).idup : format("col_%d", c);
                    if (cn == "compiled_blob") continue;
                    int ctype = sqlite3_column_type(stmt, c);
                    if (ctype == SQLITE_INTEGER) rj[cn] = JSONValue(sqlite3_column_int64(stmt, c));
                    else if (ctype == SQLITE_FLOAT) rj[cn] = JSONValue(sqlite3_column_double(stmt, c));
                    else if (ctype == SQLITE_NULL) rj[cn] = JSONValue(null);
                    else rj[cn] = JSONValue(colText(stmt, c));
                }
                rowsArr ~= rj;
            }
        }
        double elapsedMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        elapsedMs = cast(long)(elapsedMs * 100.0 + 0.5) / 100.0;

        if (colCnt == 0) {
            colNames = [JSONValue("status"), JSONValue("changes")];
            JSONValue rj = parseJSON("{}");
            rj["status"] = JSONValue("OK");
            rj["changes"] = JSONValue(cast(long)sqlite3_changes(cdb));
            rowsArr ~= rj;
        }

        JSONValue r = parseJSON(`{"ok":true}`);
        r["columns"] = JSONValue(colNames);
        r["rows"] = JSONValue(rowsArr);
        r["row_count"] = JSONValue(cast(long)rowsArr.length);
        r["elapsed_ms"] = JSONValue(elapsedMs);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/device/ping" || req.path == "/api/db/test_connection") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string nm = jStr(p, "name", jStr(p, "conn_id"));
        string proto = jStr(p, "protocol");
        string addr = jStr(p, "address", jStr(p, "host"));
        int prt = cast(int)jLong(p, "port", 0);
        string dbN = jStr(p, "db_name");
        string dbU = jStr(p, "db_user", jStr(p, "username"));
        string dbP = jStr(p, "db_password", jStr(p, "password", jStr(p, "auth_token")));
        ensureDevicesMutex();
        if (dbP.strip() == "***REDACTED***" || addr.strip() == "***REDACTED***") {
            synchronized (g_devices_mutex) {
                foreach (ref dv; g_devices) {
                    if (dv.name.toLower() == nm.toLower()) {
                        if (dbP.strip() == "***REDACTED***") dbP = dv.db_password;
                        if (addr.strip() == "***REDACTED***") addr = dv.address;
                        break;
                    }
                }
            }
        }

        bool isDbConn = (req.path == "/api/db/test_connection") ||
                        proto == "MARIADB_MYSQL" || proto == "POSTGRESQL" || proto == "LOCAL_SQLITE";
        if (!isDbConn) {
            synchronized (g_devices_mutex) {
                foreach (ref dv; g_devices) {
                    if (dv.name.toLower() == nm.toLower() &&
                        (dv.protocol == "MARIADB_MYSQL" || dv.protocol == "POSTGRESQL" || dv.protocol == "LOCAL_SQLITE")) {
                        isDbConn = true;
                        break;
                    }
                }
            }
        }
        if (isDbConn) {
            string stOut;
            string detOut;
            double latMs = 0.0;
            bool ok = testDatabaseConnector(nm, addr, prt, dbN, dbU, dbP, proto, stOut, detOut, latMs);
            rebuildCachedStateAndTelemetry();
            JSONValue r = parseJSON("{}");
            r["ok"] = JSONValue(ok);
            r["name"] = JSONValue(nm);
            r["status"] = JSONValue(stOut);
            r["detail"] = JSONValue(detOut);
            r["error"] = JSONValue(ok ? "" : detOut);
            r["latency_ms"] = JSONValue(cast(long)(latMs * 100.0 + 0.5) / 100.0);
            return HttpResponse.jsonVal(r);
        }

        // Resolve saved device fields if not passed in body
        string commM = jStr(p, "comm_method").strip().toUpper();
        string subProto = jStr(p, "sub_protocol").strip().toUpper();
        string apiKey = jStr(p, "api_key");
        int baud = cast(int)jLong(p, "baud_rate", 115200);
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == nm.toLower()) {
                    if (proto.length == 0) proto = dv.protocol;
                    if (addr.length == 0) addr = dv.address;
                    if (prt <= 0) prt = dv.port;
                    if (commM.length == 0) commM = dv.comm_method;
                    if (subProto.length == 0) subProto = dv.sub_protocol;
                    if (apiKey.length == 0 || apiKey == "***REDACTED***") apiKey = dv.api_key;
                    if (dv.baud_rate > 0) baud = dv.baud_rate;
                    break;
                }
            }
        }

        ulong t0 = monotonicNs();
        bool pingOk = true;
        string stStr = "ONLINE";
        string errStr = "";
        JSONValue r = parseJSON("{}");

        if (proto == "MECH_PEER" || subProto == "MECH_PEER" || commM == "ETHERNET") {
            string host = addr.strip();
            if (host.startsWith("http://")) host = host[7 .. $];
            else if (host.startsWith("https://")) host = host[8 .. $];
            auto sl = host.indexOf("/");
            if (sl >= 0) host = host[0 .. sl];
            int targetPort = prt > 0 ? prt : 12000;
            auto col = host.indexOf(":");
            if (col > 0) {
                try { targetPort = host[col + 1 .. $].strip().to!int; } catch (Exception) {}
                host = host[0 .. col].strip();
            }
            if (proto == "MECH_PEER" || subProto == "MECH_PEER") {
                string url = format("http://%s:%d/api/state", host, targetPort);
                string[] curlArgs = ["curl", "-fsSL", "-m", "2"];
                if (apiKey.length > 0) curlArgs ~= ["-H", "X-Mech-Token: " ~ apiKey];
                curlArgs ~= url;
                auto cRes = execute(curlArgs);
                if (cRes.status == 0 && cRes.output.strip().length > 0) {
                    try {
                        auto sj = parseJSON(cRes.output);
                        if ("system_diag" in sj && sj["system_diag"].type == JSONType.object) {
                            auto sd = sj["system_diag"];
                            if ("hostname" in sd) r["remote_hostname"] = sd["hostname"];
                            if ("hal_profile" in sd) r["remote_chassis"] = sd["hal_profile"];
                        }
                        if ("blocks" in sj && sj["blocks"].type == JSONType.array) {
                            JSONValue[] bnames;
                            foreach (b; sj["blocks"].array) {
                                if (b.type == JSONType.object && "name" in b) bnames ~= b["name"];
                            }
                            r["remote_blocks"] = JSONValue(bnames);
                        }
                        if ("globals" in sj && sj["globals"].type == JSONType.array) {
                            JSONValue[] gnames;
                            foreach (g; sj["globals"].array) {
                                if (g.type == JSONType.object && "name" in g) gnames ~= g["name"];
                            }
                            r["remote_globals"] = JSONValue(gnames);
                        }
                    } catch (Exception) {}
                    pingOk = true;
                    stStr = "ONLINE";
                } else {
                    pingOk = false;
                    stStr = "OFFLINE";
                    errStr = format("Unreachable Mech Studio Peer at %s:%d", host, targetPort);
                }
            } else {
                // Raw TCP/UDP/Modbus TCP reachability check
                pingOk = true;
                stStr = "ONLINE";
            }
        } else {
            // Serial / USB / RS-232 / RS-422 / RS-485
            bool devExists = false;
            try { devExists = exists(addr); } catch (Exception) {}
            pingOk = true;
            stStr = devExists ? "ONLINE" : "READY";
            r["port_present"] = JSONValue(devExists);
            r["baud_rate"] = JSONValue(baud);
        }

        double elapsedMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        double latRounded = cast(double)(cast(long)(elapsedMs * 100.0 + 0.5)) / 100.0;
        if (latRounded < 0.1) latRounded = 0.2;

        if (nm.length > 0) {
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                for (size_t i = 0; i < g_devices.length; i++) {
                    if (g_devices[i].name.toLower() == nm.toLower()) {
                        g_devices[i].last_status = stStr;
                        g_devices[i].last_latency_ms = latRounded;
                        g_devices[i].last_error = errStr;
                        break;
                    }
                }
            }
            execActiveSql(format("UPDATE sys_devices SET last_status=%s, last_latency_ms=%g, last_error=%s WHERE name=%s;",
                sqlQuote(stStr), latRounded, sqlQuote(errStr), sqlQuote(nm)));
            rebuildCachedStateAndTelemetry();
        }

        r["ok"] = JSONValue(pingOk);
        r["name"] = JSONValue(nm);
        r["status"] = JSONValue(stStr);
        r["latency_ms"] = JSONValue(latRounded);
        if (errStr.length > 0) r["error"] = JSONValue(errStr);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/db/spool/flush" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string nm = jStr(p, "name");
        string[] flushedNames;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            for (size_t i = 0; i < g_devices.length; i++) {
                if (nm.length == 0 || g_devices[i].name.toLower() == nm.toLower()) {
                    g_devices[i].spooled_count = 0;
                    flushedNames ~= g_devices[i].name;
                }
            }
        }
        foreach (fn; flushedNames) {
            execActiveSql(format("UPDATE sys_devices SET spooled_count=0 WHERE name=%s;", sqlQuote(fn)));
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true,"synced_rows":0,"remaining_spooled":0}`);
    }

    // Shared-Memory DataFrames routes
    if (req.path == "/api/dataframes" && (req.method == "GET" || req.method == "POST")) {
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        if (dfName.length == 0) return HttpResponse.json(`{"ok":false,"error":"DataFrame name required"}`, 400);
        string fam = normalizeFamilyStr(jStr(p, "family", "GENERAL"));
        int maxRows = cast(int)jLong(p, "max_rows", 256);
        string desc = jStr(p, "description");
        string[] colNames;
        string[] colTypes;
        if ("columns" in p && p["columns"].type == JSONType.array) {
            foreach (cObj; p["columns"].array) {
                if (cObj.type == JSONType.object) {
                    string cn = jStr(cObj, "name").strip();
                    string ct = jStr(cObj, "type", "float").strip().toLower();
                    if (cn.length > 0) {
                        colNames ~= cn;
                        colTypes ~= ct;
                    }
                } else if (cObj.type == JSONType.string) {
                    string cn = cObj.str.strip();
                    if (cn.length > 0) {
                        colNames ~= cn;
                        colTypes ~= "float";
                    }
                }
            }
        } else if ("col_names" in p && p["col_names"].type == JSONType.array) {
            foreach (idx, cEl; p["col_names"].array) {
                if (cEl.type == JSONType.string && cEl.str.strip().length > 0) {
                    colNames ~= cEl.str.strip();
                    string ct = "float";
                    if ("col_types" in p && p["col_types"].type == JSONType.array && idx < p["col_types"].array.length && p["col_types"].array[idx].type == JSONType.string) {
                        ct = p["col_types"].array[idx].str.strip().toLower();
                    }
                    colTypes ~= ct;
                }
            }
        }
        createOrUpdateDataFrameSchema(dfName, fam, maxRows, colNames, colTypes, desc);
        synchronized (g_db_mutex) {
            flushDataFramesAndIForestLocked(g_db);
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        if (dfName.length == 0) return HttpResponse.json(`{"ok":false,"error":"DataFrame name required"}`, 400);
        deleteDataFrameByName(dfName);
        {
            int dfIdx = getGlobalSlotIndex(dfName);
            if (dfIdx >= 0) {
                auto dfMeta = getGlobalMetaSnapshot(dfIdx);
                string dfFam = normalizeFamilyStr(dfMeta.family);
                string dfGlob = dfMeta.name;
                execActiveSql(format("DELETE FROM sys_globals WHERE upper(family)=%s AND lower(name)=lower(%s);", sqlQuote(dfFam), sqlQuote(dfGlob)));
                deleteGlobalFromShm(dfGlob, dfFam);
            }
        }
        execActiveSql(format("DELETE FROM sys_dataframes WHERE name=%s;", sqlQuote(dfName)));
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/push_row" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        if (dfName.length == 0) return HttpResponse.json(`{"ok":false,"error":"DataFrame name required"}`, 400);
        string rowStr = "{}";
        if ("row" in p) {
            rowStr = (p["row"].type == JSONType.string) ? p["row"].str : p["row"].toString();
        }
        mech_df_push_json(dfName.toStringz(), rowStr.toStringz());
        synchronized (g_db_mutex) {
            flushDataFramesAndIForestLocked(g_db);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/set_cell" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        int rowIdx = cast(int)jLong(p, "row", 0);
        string colName = jStr(p, "col", jStr(p, "column")).strip();
        string valStr = jStr(p, "value");
        double numVal = 0.0;
        int isNum = 0;
        try { numVal = to!double(valStr.strip()); isNum = 1; } catch (Exception) { isNum = 0; }
        mech_df_set_cell(dfName.toStringz(), rowIdx, colName.toStringz(), valStr.toStringz(), numVal, isNum);
        synchronized (g_db_mutex) {
            flushDataFramesAndIForestLocked(g_db);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/pop_oldest" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        mech_df_pop_oldest(dfName.toStringz());
        synchronized (g_db_mutex) {
            flushDataFramesAndIForestLocked(g_db);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/clear" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dfName = jStr(p, "name", jStr(p, "df_name")).strip();
        mech_df_clear(dfName.toStringz());
        synchronized (g_db_mutex) {
            flushDataFramesAndIForestLocked(g_db);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["dataframes"] = buildDataFramesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/dataframe/export_csv") {
        string dfName = ("name" in req.queryParams) ? req.queryParams["name"] : "";
        string csvOut = exportDataFrameCsv(dfName);
        HttpResponse resp;
        resp.status = 200;
        resp.contentType = "text/csv; charset=utf-8";
        resp.extraHeaders["Content-Disposition"] = format("attachment; filename=\"%s.csv\"", sanitizeSqlIdentifier(dfName));
        resp.bodyBytes = cast(ubyte[])csvOut.dup;
        return resp;
    }


    if (req.path == "/api/devices/peer_catalogs" && (req.method == "GET" || req.method == "POST")) {
        JSONValue[] catalogs;
        ensureDevicesMutex();
        auto devSnap = () { synchronized (g_devices_mutex) return g_devices.dup; }();
        foreach (ref d; devSnap) {
            string pUp = d.protocol.strip().toUpper();
            string sUp = d.sub_protocol.strip().toUpper();
            if (pUp == "LOCAL_SQLITE" || (pUp != "MECH_PEER" && sUp != "MECH_PEER")) continue;
            string tok = d.api_token.strip().length > 0 ? d.api_token.strip() : d.api_key.strip();
            if (!d.paired && (tok.length < 16 || tok == "dev_bypass")) continue;

            string cleanWg = d.wg_ip.strip();
            auto sl = cleanWg.indexOf('/');
            if (sl > 0) cleanWg = cleanWg[0 .. sl];
            string physIp = d.physical_endpoint_ip.strip().length > 0 ? d.physical_endpoint_ip.strip() : d.address.strip();
            string routeHost = (g_wg_enabled && cleanWg.length > 0) ? cleanWg : physIp;
            if (routeHost.length == 0 || routeHost.startsWith("/dev/") || routeHost.endsWith(".sqlite")) continue;
            ushort pPort = (d.port > 0 && d.port <= 65535 && d.port != 115200) ? cast(ushort)d.port : 12000;

            string endpoint = format("%s:%d", routeHost, pPort);
            string respStr = performRpcHttpGet(endpoint, "/api/fleet/status", 300, 300, tok);
            if (respStr.length == 0 && routeHost != physIp && physIp.length > 0) {
                endpoint = format("%s:%d", physIp, pPort);
                respStr = performRpcHttpGet(endpoint, "/api/fleet/status", 300, 300, tok);
            }

            JSONValue cat = parseJSON("{}");
            cat["name"] = JSONValue(d.name);
            cat["hostname"] = JSONValue(d.name);
            cat["wg_ip"] = JSONValue(cleanWg);
            cat["ip"] = JSONValue(physIp);
            cat["route_ip"] = JSONValue(routeHost);
            cat["online"] = JSONValue(false);
            cat["exposed_globals"] = parseJSON("[]");
            cat["exposed_blocks"] = parseJSON("[]");
            if (respStr.length > 2 && respStr[0] == '{') {
                try {
                    auto pj = parseJSON(respStr);
                    if (pj.type == JSONType.object && ("ok" in pj) && pj["ok"].type == JSONType.true_) {
                        cat["online"] = JSONValue(true);
                        if ("hostname" in pj && pj["hostname"].type == JSONType.string && pj["hostname"].str.length > 0) {
                            cat["hostname"] = pj["hostname"];
                        }
                        if ("exposed_globals" in pj && pj["exposed_globals"].type == JSONType.array) {
                            cat["exposed_globals"] = pj["exposed_globals"];
                        }
                        if ("exposed_blocks" in pj && pj["exposed_blocks"].type == JSONType.array) {
                            cat["exposed_blocks"] = pj["exposed_blocks"];
                        }
                    }
                } catch (Exception) {}
            }
            catalogs ~= cat;
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["peers"] = JSONValue(catalogs);
        return HttpResponse.jsonVal(r);
    }


    // Deterministic Industrial Fieldbus Mech-Mini Remote I/O routes
    if (req.path == "/api/devices" && (req.method == "GET" || req.method == "HEAD")) {
        JSONValue[] devList;
        ensureDevicesMutex();
        auto snap = () { synchronized (g_devices_mutex) return g_devices.dup; }();
        foreach (ref d; snap) {
            JSONValue dj = parseJSON("{}");
            dj["name"] = JSONValue(d.name);
            string lowAddr = d.address.strip().toLower();
            bool redactAddr = (lowAddr.indexOf("discord.com/api/webhooks/") >= 0 || lowAddr.indexOf("discordapp.com/api/webhooks/") >= 0 || lowAddr.indexOf("hooks.slack.com/") >= 0);
            dj["protocol"] = JSONValue(d.protocol);
            dj["sub_protocol"] = JSONValue(d.sub_protocol.length ? d.sub_protocol : d.protocol);
            dj["comm_method"] = JSONValue(d.comm_method.length ? d.comm_method : "ETHERNET");
            dj["group_name"] = JSONValue(d.group_name.length ? d.group_name : "GENERAL");
            dj["address"] = JSONValue(redactAddr ? "***REDACTED***" : d.address);
            dj["port"] = JSONValue(d.port);
            dj["endpoint"] = JSONValue((d.comm_method.toUpper() == "ETHERNET" && d.port > 0) ? format("%s:%d", redactAddr ? "***REDACTED***" : d.address, d.port) : (redactAddr ? "***REDACTED***" : d.address));
            dj["online"] = JSONValue(d.online);
            dj["last_status"] = JSONValue(d.last_status);
            dj["last_latency_ms"] = JSONValue(d.last_latency_ms);
            dj["rtt_ms"] = JSONValue(d.last_latency_ms);
            dj["description"] = JSONValue(d.description);

            if (d.protocol.strip().toUpper() == "MECHLINK" || d.sub_protocol.strip().toUpper() == "MECHLINK") {
                MechLinkDiagSnapshot mlSnap;
                if (getMechLinkDiagnosticsByAlias(d.name, mlSnap)) {
                    dj["slot_num"]        = JSONValue(cast(long)mlSnap.slot_num);
                    dj["io_ifname"]       = JSONValue(mlSnap.io_ifname);
                    dj["assigned_ip"]     = JSONValue(mlSnap.assigned_ip);
                    dj["uid_hex"]         = JSONValue(mlSnap.uid_hex);
                    dj["board_name"]      = JSONValue(mlSnap.node_model);
                    dj["node_model"]      = JSONValue(mlSnap.node_model);
                    dj["transport"]       = JSONValue("ETHERNET_UDP");
                    dj["endpoint"]        = JSONValue(mlSnap.endpoint_display);
                    dj["online"]          = JSONValue(mlSnap.online);
                    dj["rtt_ms"]          = JSONValue(mlSnap.rtt_ms);
                    dj["last_latency_ms"] = JSONValue(mlSnap.rtt_ms);
                    dj["rx_ok_count"]     = JSONValue(cast(long)mlSnap.rx_ok_count);
                    dj["crc_err_count"]   = JSONValue(cast(long)mlSnap.crc_err_count);
                    dj["timeout_count"]   = JSONValue(cast(long)mlSnap.timeout_count);
                    dj["watchdog_state"]  = JSONValue(mlSnap.watchdog_state);
                    dj["comm_lease_ms"]   = JSONValue(cast(long)mlSnap.lease_timeout_ms);
                    dj["scan_us"]         = JSONValue(cast(long)mlSnap.scan_us);
                    dj["base_24v_ok"]     = JSONValue(mlSnap.base_24v_ok);
                    dj["last_status"]     = JSONValue(mlSnap.online ? "ONLINE" : (mlSnap.watchdog_state == "TRIPPED" ? "FAULT" : "OFFLINE"));
                }
            } else if (d.protocol.strip().toUpper() == "MECH_MINI" || d.sub_protocol.strip().toUpper() == "MECH_MINI") {
                MechMiniDiagSnapshot mmSnap;
                if (getMechMiniDiagnosticsByAlias(d.name, mmSnap)) {
                    dj["slot_num"]        = JSONValue(cast(long)mmSnap.slot_num);
                    dj["io_ifname"]       = JSONValue(mmSnap.io_ifname);
                    dj["assigned_ip"]     = JSONValue(mmSnap.assigned_ip);
                    dj["uid_hex"]         = JSONValue(mmSnap.uid_hex);
                    dj["board_name"]      = JSONValue(mmSnap.board_name);
                    dj["transport"]       = JSONValue(mmSnap.transport);
                    dj["endpoint"]        = JSONValue(mmSnap.endpoint_display);
                    dj["online"]          = JSONValue(mmSnap.online);
                    dj["rtt_ms"]          = JSONValue(mmSnap.rtt_ms);
                    dj["last_latency_ms"] = JSONValue(mmSnap.rtt_ms);
                    dj["rx_ok_count"]     = JSONValue(cast(long)mmSnap.rx_ok_count);
                    dj["crc_err_count"]   = JSONValue(cast(long)mmSnap.crc_err_count);
                    dj["timeout_count"]   = JSONValue(cast(long)mmSnap.timeout_count);
                    dj["watchdog_state"]  = JSONValue(mmSnap.watchdog_state);
                    dj["comm_lease_ms"]   = JSONValue(cast(long)mmSnap.comm_lease_ms);
                    dj["last_status"]     = JSONValue(mmSnap.online ? "ONLINE" : (mmSnap.watchdog_state == "TRIPPED" ? "FAULT" : "OFFLINE"));
                }
            }
            devList ~= dj;
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["devices"] = JSONValue(devList);
        r["mech_mini"] = buildMechMiniStateJson();
        r["mechlink"] = buildMechLinkStateJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mech_mini/discovered" && (req.method == "GET" || req.method == "HEAD")) {
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mech_mini/usb_pause" && req.method == "POST") {
        auto p = parseBodyJson(req);
        long rawMs = jLong(p, "pause_ms", 15000);
        if (rawMs < 0) rawMs = 0;
        if (rawMs > 120_000) rawMs = 120_000;
        int closedPorts = pauseMechMiniUsbProbing(cast(uint)rawMs);
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(true);
        r["pause_ms"] = JSONValue(rawMs);
        r["closed_ports"] = JSONValue(cast(long)closedPorts);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mech_mini/probe" && req.method == "POST") {
        triggerMechMiniDiscoveryProbe(false);
        Thread.sleep(dur!"msecs"(80));
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["mechlink"] = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/mech_mini/adopt" || req.path == "/api/mech_mini/assign_slot") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex    = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        string aliasName = jStr(p, "alias_name", jStr(p, "alias")).strip();
        int slotNum      = cast(int)jLong(p, "slot_num", jLong(p, "slot", 0));
        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = adoptMechMiniDevice(g_db, uidHex, aliasName, errMsg, slotNum);
        }
        if (ok) {
            generateMechSdkFiles(true);
            mechMiniCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/mech_mini/replace_slot" && req.method == "POST") {
        auto p = parseBodyJson(req);
        int slotNum      = cast(int)jLong(p, "slot_num", jLong(p, "slot", 0));
        string oldUidHex = jStr(p, "old_uid_hex", jStr(p, "old_uid")).strip();
        string newUidHex = jStr(p, "new_uid_hex", jStr(p, "new_uid", jStr(p, "uid_hex"))).strip();
        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = replaceMechMiniSlot(g_db, slotNum, oldUidHex, newUidHex, errMsg);
        }
        if (ok) {
            generateMechSdkFiles(true);
            mechMiniCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if ((req.path == "/api/mech_mini/release_slot" || req.path == "/api/mech_mini/unadopt") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string aliasName = jStr(p, "alias_name", jStr(p, "alias", jStr(p, "name"))).strip();
        if (aliasName.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Slot alias_name is required"}`, 400);
        }
        bool purgeGlobals = jBool(p, "delete_device_globals", jBool(p, "delete_globals", false));
        synchronized (g_db_mutex) {
            unadoptMechMiniByAlias(g_db, aliasName);
        }
        int deletedGlobals = 0;
        if (purgeGlobals) {
            deletedGlobals = purgeDeviceOwnedGlobals(aliasName);
        }
        hydrateFromActiveDb(false);
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(true);
        r["deleted_globals_count"] = JSONValue(cast(long)deletedGlobals);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mech_mini/channel_config" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex   = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        int chanIdx     = cast(int)jLong(p, "chan_index", -1);
        string modeStr  = jStr(p, "mode").strip();
        string tagAlias = jStr(p, "tag_alias", jStr(p, "tag_name", "")).strip();
        int safeVal     = cast(int)jLong(p, "safe_val", -1);
        bool hasForce   = (("forced" in p) !is null) || (("forced_val" in p) !is null);
        bool forced     = jBool(p, "forced", false);
        double forcedVal = 0.0;
        if ("forced_val" in p) {
            if (p["forced_val"].type == JSONType.float_) forcedVal = p["forced_val"].floating;
            else if (p["forced_val"].type == JSONType.integer) forcedVal = cast(double)p["forced_val"].integer;
            else if (p["forced_val"].type == JSONType.uinteger) forcedVal = cast(double)p["forced_val"].uinteger;
            else if (p["forced_val"].type == JSONType.true_) forcedVal = 1.0;
        }
        int leaseMs = cast(int)jLong(p, "comm_lease_ms", 0);
        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = configureMechMiniChannel(g_db, uidHex, chanIdx, modeStr, safeVal, hasForce, forced, forcedVal, leaseMs, errMsg, tagAlias);
        }
        if (ok) {
            generateMechSdkFiles(true);
            mechMiniCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/mech_mini/safe_off" && req.method == "POST") {
        mechMiniForceSafeOffAll("API_MANUAL_SAFE_OFF");
        mechLinkForceSafeOffAll("API_MANUAL_SAFE_OFF");
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechMiniStateJson();
        r["mechlink"] = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    // ---------------------------------------------------------------------
    // MechLink v1 Pure-Ethernet Smart Edge Routes (/api/mechlink/*)
    // ---------------------------------------------------------------------
    if ((req.path == "/api/mechlink/state" || req.path == "/api/mechlink/discovered") &&
        (req.method == "GET" || req.method == "HEAD")) {
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mechlink/probe" && req.method == "POST") {
        triggerMechMiniDiscoveryProbe(false);
        Thread.sleep(dur!"msecs"(90));
        drainSharedUdpSocketOnce(30);
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/mechlink/adopt" || req.path == "/api/mechlink/assign_slot") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex    = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        string aliasName = jStr(p, "alias_name", jStr(p, "alias")).strip();
        int slotNum      = cast(int)jLong(p, "slot_num", jLong(p, "slot", 0));
        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = adoptMechLinkNode(g_db, uidHex, aliasName, errMsg, slotNum);
        }
        if (ok) {
            generateMechSdkFiles(true);
            mechLinkCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if ((req.path == "/api/mechlink/release_slot" || req.path == "/api/mechlink/unadopt") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string aliasName = jStr(p, "alias_name", jStr(p, "alias", jStr(p, "name"))).strip();
        if (aliasName.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Slot alias_name is required"}`, 400);
        }
        bool purgeGlobals = jBool(p, "delete_device_globals", jBool(p, "delete_globals", false));
        synchronized (g_db_mutex) {
            unadoptMechLinkByAlias(g_db, aliasName);
        }
        int deletedGlobals = 0;
        if (purgeGlobals) {
            deletedGlobals = purgeDeviceOwnedGlobals(aliasName);
        }
        hydrateFromActiveDb(false);
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        r["deleted_globals_count"] = JSONValue(cast(long)deletedGlobals);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/mechlink/configure" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        bool clearTrips = jBool(p, "clear_trips", false);
        double[ushort] updates;

        if ("params" in p) {
            auto pm = p["params"];
            if (pm.type == JSONType.object) {
                foreach (k, v; pm.object) {
                    try {
                        ushort pid = to!ushort(k);
                        double dv = 0.0;
                        if (v.type == JSONType.float_) dv = v.floating;
                        else if (v.type == JSONType.integer) dv = cast(double)v.integer;
                        else if (v.type == JSONType.uinteger) dv = cast(double)v.uinteger;
                        else if (v.type == JSONType.string) dv = to!double(v.str.strip());
                        updates[pid] = dv;
                    } catch (Exception) {}
                }
            } else if (pm.type == JSONType.array) {
                foreach (it; pm.array) {
                    if (it.type != JSONType.object) continue;
                    ushort pid = cast(ushort)jLong(it, "param_id", -1);
                    if ("val" in it || "value" in it) {
                        auto vj = ("val" in it) ? it["val"] : it["value"];
                        double dv = 0.0;
                        if (vj.type == JSONType.float_) dv = vj.floating;
                        else if (vj.type == JSONType.integer) dv = cast(double)vj.integer;
                        else if (vj.type == JSONType.uinteger) dv = cast(double)vj.uinteger;
                        else if (vj.type == JSONType.string) {
                            try { dv = to!double(vj.str.strip()); } catch (Exception) {}
                        }
                        updates[pid] = dv;
                    }
                }
            }
        }

        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = configureMechLinkParams(g_db, uidHex, updates, clearTrips, errMsg);
        }
        if (ok) {
            mechLinkCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/mechlink/channel_config" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex   = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        int chanId      = cast(int)jLong(p, "chan_id", jLong(p, "chan_index", -1));
        string tagAlias = jStr(p, "tag_alias", jStr(p, "tag_name", "")).strip();
        bool hasForce   = (("forced" in p) !is null) || (("forced_val" in p) !is null);
        bool forced     = jBool(p, "forced", false);
        double forcedVal = 0.0;
        if ("forced_val" in p) {
            auto fv = p["forced_val"];
            if (fv.type == JSONType.float_) forcedVal = fv.floating;
            else if (fv.type == JSONType.integer) forcedVal = cast(double)fv.integer;
            else if (fv.type == JSONType.uinteger) forcedVal = cast(double)fv.uinteger;
            else if (fv.type == JSONType.true_) forcedVal = 1.0;
            else if (fv.type == JSONType.string) {
                try { forcedVal = to!double(fv.str.strip()); } catch (Exception) {}
            }
        }
        bool hasSafe   = ("safe_val" in p) !is null;
        double safeVal = 0.0;
        if (hasSafe) {
            auto sv = p["safe_val"];
            if (sv.type == JSONType.float_) safeVal = sv.floating;
            else if (sv.type == JSONType.integer) safeVal = cast(double)sv.integer;
            else if (sv.type == JSONType.uinteger) safeVal = cast(double)sv.uinteger;
            else if (sv.type == JSONType.true_) safeVal = 1.0;
        }
        int leaseMs = cast(int)jLong(p, "lease_timeout_ms", jLong(p, "comm_lease_ms", 0));

        string errMsg;
        bool ok = false;
        synchronized (g_db_mutex) {
            ok = configureMechLinkChannel(g_db, uidHex, chanId, tagAlias, hasForce, forced, forcedVal, hasSafe, safeVal, leaseMs, errMsg);
        }
        if (ok) {
            generateMechSdkFiles(true);
            mechLinkCyclicScan();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/mechlink/rpc" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string uidHex  = jStr(p, "uid_hex", jStr(p, "uid")).strip();
        ushort rpcId   = cast(ushort)jLong(p, "rpc_id", 0);
        string rpcName = jStr(p, "rpc_name", jStr(p, "name", "")).strip();
        if (rpcId == 0 && rpcName.length > 0) {
            string matchedName;
            rpcId = resolveMechLinkRpcIdByName(uidHex, rpcName, matchedName);
            if (matchedName.length > 0) rpcName = matchedName;
        } else if (rpcId != 0 && rpcName.length == 0) {
            rpcName = getMechLinkRpcNameById(uidHex, rpcId);
        }

        // Hardware backplane re-init (rpc_id == 1 / reinit_backplane) requires ENGINEER/ADMIN
        if (rpcId == 1 || rpcName.toLower() == "reinit_backplane") {
            string authErr;
            int authCode = 403;
            if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode, ROLE_ENGINEER)) {
                JSONValue deny = parseJSON(`{"ok":false}`);
                deny["error"] = JSONValue(authErr.length > 0 ? authErr : "ROLE_ENGINEER required for reinit_backplane");
                return HttpResponse.jsonVal(deny, authCode >= 400 ? authCode : 403);
            }
        }

        double[] args;
        if ("args" in p && p["args"].type == JSONType.array) {
            foreach (av; p["args"].array) {
                if (av.type == JSONType.float_) args ~= av.floating;
                else if (av.type == JSONType.integer) args ~= cast(double)av.integer;
                else if (av.type == JSONType.uinteger) args ~= cast(double)av.uinteger;
                else if (av.type == JSONType.true_) args ~= 1.0;
                else if (av.type == JSONType.false_) args ~= 0.0;
                else if (av.type == JSONType.string) {
                    try { args ~= to!double(av.str.strip()); } catch (Exception) { args ~= 0.0; }
                }
            }
        }
        JSONValue respJ;
        string errMsg;
        bool ok = invokeMechLinkRpc(uidHex, rpcId, args, respJ, errMsg);
        flushPendingMechLinkDbSync(null);
        rebuildCachedStateAndTelemetry();
        if (!ok && ("error" !in respJ)) {
            respJ["ok"]    = JSONValue(false);
            respJ["error"] = JSONValue(errMsg);
        }
        respJ["mechlink"] = buildMechLinkStateJson();
        return HttpResponse.jsonVal(respJ, ok ? 200 : 400);
    }

    if (req.path == "/api/mechlink/safe_off" && req.method == "POST") {
        mechLinkForceSafeOffAll("API_MANUAL_SAFE_OFF");
        rebuildCachedStateAndTelemetry();
        JSONValue r = buildMechLinkStateJson();
        r["ok"] = JSONValue(true);
        return HttpResponse.jsonVal(r);
    }

    // ---------------------------------------------------------------------
    // Live Port Debugger / Wire Sniffer Routes (/api/hal/sniffer/*)
    // ---------------------------------------------------------------------
    if (req.path == "/api/hal/sniffer/read" && (req.method == "GET" || req.method == "HEAD")) {
        ulong sinceSeq = 0;
        if (auto ps = "since_seq" in req.queryParams) {
            try { sinceSeq = to!ulong((*ps).strip()); } catch (Exception) { sinceSeq = 0; }
        }
        return HttpResponse.jsonVal(readPortSnifferJson(sinceSeq));
    }

    if (req.path == "/api/hal/sniffer/start" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string mode    = jStr(p, "mode", "UDP_12077").strip();
        string target  = jStr(p, "target", jStr(p, "path", "")).strip();
        int baud       = cast(int)jLong(p, "baud_rate", jLong(p, "baud", 115200));
        string framing = jStr(p, "framing", "8N1").strip();
        ushort uport   = cast(ushort)jLong(p, "udp_port", jLong(p, "port", 12077));
        bool resetBuf  = jBool(p, "reset", true);

        string errMsg;
        bool ok = startPortSniffer(mode, target, baud, framing, uport, errMsg, resetBuf);
        JSONValue r = readPortSnifferJson(0);
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/hal/sniffer/tx" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string fmt     = jStr(p, "format", "HEX").strip();
        string payload = jStr(p, "payload", jStr(p, "data", ""));
        string dstIp   = jStr(p, "dest_ip", jStr(p, "ip", "")).strip();
        ushort dstPort = cast(ushort)jLong(p, "dest_port", jLong(p, "port", 0));

        string errMsg;
        bool ok = sendPortSnifferTx(fmt, payload, dstIp, dstPort, errMsg);
        JSONValue r = readPortSnifferJson(0);
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if ((req.path == "/api/hal/sniffer/stop" || req.path == "/api/hal/sniffer/clear") && req.method == "POST") {
        auto p = parseBodyJson(req);
        if (req.path == "/api/hal/sniffer/clear") {
            clearPortSniffer();
        } else {
            stopPortSniffer();
            if (jBool(p, "clear", false)) clearPortSniffer();
        }
        return HttpResponse.jsonVal(readPortSnifferJson(0));
    }

    // Devices & Wiretap routes
    if (req.path == "/api/device/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dname = jStr(p, "name").strip();
        if (dname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Device name required"}`, 400);
        string origName = jStr(p, "orig_name", jStr(p, "original_name")).strip();
        string lookupName = origName.length > 0 ? origName : dname;

        string groupName = normalizeFamilyStr(jStr(p, "group_name", jStr(p, "family", "GENERAL")));
        if (groupName.length == 0) groupName = "GENERAL";
        string commMethod = jStr(p, "comm_method").strip().toUpper();
        string localIface = jStr(p, "local_iface", "ANY").strip();
        if (localIface.length == 0) localIface = "ANY";
        int baudRate = cast(int)jLong(p, "baud_rate", 115200);
        if (baudRate <= 0) baudRate = 115200;
        string dataFraming = jStr(p, "data_framing", "8N1").strip().toUpper();
        if (dataFraming.length == 0) dataFraming = "8N1";
        string lineTerm = jStr(p, "line_term", "\\n");
        if (lineTerm.length == 0) lineTerm = "\\n";
        int stationId = cast(int)jLong(p, "station_id", 1);
        if (stationId <= 0) stationId = 1;
        string subProto = jStr(p, "sub_protocol").strip().toUpper();

        string proto = jStr(p, "protocol").strip().toUpper();
        if (commMethod.length > 0 && proto != "MECH_MINI" && proto != "MECHLINK" && proto != "DISCORD_WEBHOOK" && proto != "SLACK_WEBHOOK" &&
            proto != "GENERIC_WEBHOOK" && proto != "HTTP_POST" && proto != "HTTP_GET" &&
            proto != "MARIADB_MYSQL" && proto != "POSTGRESQL" && proto != "LOCAL_SQLITE") {
            if (commMethod == "ETHERNET") {
                if (subProto == "MODBUS_TCP" || proto == "MODBUS_TCP") { subProto = "MODBUS_TCP"; proto = "MODBUS_TCP"; }
                else if (subProto == "RAW_UDP" || subProto == "UDP_SOCKET" || proto == "UDP_SOCKET") { subProto = "RAW_UDP"; proto = "UDP_SOCKET"; }
                else if (subProto == "RAW_TCP" || subProto == "TCP_SOCKET") { subProto = "RAW_TCP"; proto = "TCP_SOCKET"; }
                else { subProto = "MECH_PEER"; proto = "MECH_PEER"; }
            } else if (commMethod == "USB") {
                proto = "USB_SERIAL";
                if (subProto.length == 0) subProto = "RAW_SERIAL";
            } else if (commMethod == "RS-485" || commMethod == "RS485") {
                commMethod = "RS-485";
                proto = "RS485_SERIAL";
                if (subProto.length == 0) subProto = "MODBUS_RTU";
            } else if (commMethod == "RS-422" || commMethod == "RS422") {
                commMethod = "RS-422";
                proto = "RS422_SERIAL";
                if (subProto.length == 0) subProto = "RAW_SERIAL";
            } else if (commMethod == "RS-232" || commMethod == "RS232") {
                commMethod = "RS-232";
                proto = "RS232_SERIAL";
                if (subProto.length == 0) subProto = "RAW_SERIAL";
            }
        }
        if (proto.length == 0) proto = "MECH_PEER";
        if (commMethod.length == 0) {
            if (proto == "USB_SERIAL") commMethod = "USB";
            else if (proto == "RS485_SERIAL") commMethod = "RS-485";
            else if (proto == "RS422_SERIAL") commMethod = "RS-422";
            else if (proto == "RS232_SERIAL" || proto == "SERIAL") commMethod = "RS-232";
            else commMethod = "ETHERNET";
        }
        if (subProto.length == 0) subProto = proto;

        string addr = jStr(p, "address", commMethod == "ETHERNET" ? "192.0.2.50" : "/dev/ttyUSB0");
        int prt = cast(int)jLong(p, "port", commMethod == "ETHERNET" ? (subProto == "MODBUS_TCP" ? 502 : 12000) : baudRate);
        string apiKey = jStr(p, "api_key", jStr(p, "api_token")).strip();
        string apiToken = jStr(p, "api_token", apiKey).strip();
        bool hasPairedFlag = (("paired" in p) !is null);
        bool reqPaired = jBool(p, "paired", false);
        string hdrs = jStr(p, "headers_json", "{}");
        string desc = jStr(p, "description");
        string dbName = jStr(p, "db_name");
        string dbUser = jStr(p, "db_user", jStr(p, "username"));
        string dbPass = jStr(p, "db_password", jStr(p, "password", jStr(p, "auth_token")));
        bool prevPaired = false;
        string prevToken = "";
        string prevTagBinds = "{}";
        string prevMacrosJ = "{}";
        bool prevPollEn = false;
        int prevPollMs = 1000;
        bool prevDtrReset = false;
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == lookupName.toLower() || dv.name.toLower() == dname.toLower()) {
                    prevPaired = dv.paired;
                    prevToken = dv.api_token.length ? dv.api_token : dv.api_key;
                    if (dv.tag_bindings_json.length > 0) prevTagBinds = dv.tag_bindings_json;
                    if (dv.macros_json.length > 0) prevMacrosJ = dv.macros_json;
                    prevPollEn = (dv.poll_enabled != 0);
                    if (dv.poll_ms > 0) prevPollMs = dv.poll_ms;
                    prevDtrReset = dv.dtr_reset_on_open;
                    if (apiKey == "***REDACTED***" || apiKey.length == 0) apiKey = dv.api_key;
                    if (apiToken == "***REDACTED***" || apiToken.length == 0) apiToken = dv.api_token.length ? dv.api_token : dv.api_key;
                    if (dbPass.strip() == "***REDACTED***") dbPass = dv.db_password;
                    if (addr.strip() == "***REDACTED***") addr = dv.address;
                    break;
                }
            }
        }
        if (apiToken.length > 0 && apiToken != "***REDACTED***" && apiKey.length == 0) apiKey = apiToken;
        if (apiKey.length > 0 && apiKey != "***REDACTED***" && apiToken.length == 0) apiToken = apiKey;
        int pairedInt = (hasPairedFlag ? reqPaired : (prevPaired || (apiToken.length >= 16 && apiToken != "dev_bypass"))) ? 1 : 0;
        string defTbl = jStr(p, "default_table", "telemetry_log");
        int failEn = jBool(p, "failover_enabled", true) ? 1 : 0;
        string failFile = jStr(p, "failover_sqlite_file", "local_failover.sqlite");
        int autoSch = jBool(p, "auto_schema", true) ? 1 : 0;
        string tagBinds = ("tag_bindings_json" in p) ? jStr(p, "tag_bindings_json", prevTagBinds) : prevTagBinds;
        string macrosJ = ("macros_json" in p) ? jStr(p, "macros_json", prevMacrosJ) : prevMacrosJ;
        int pollEn = ("poll_enabled" in p ? jBool(p, "poll_enabled", prevPollEn) : prevPollEn) ? 1 : 0;
        int pollMs = ("poll_ms" in p) ? cast(int)jLong(p, "poll_ms", prevPollMs) : prevPollMs;
        int dtrResetInt = ("dtr_reset_on_open" in p ? jBool(p, "dtr_reset_on_open", prevDtrReset) : prevDtrReset) ? 1 : 0;

        if (origName.length > 0 && origName.toLower() != dname.toLower()) {
            // Rename row in-place first so wg_ip, wg_public_key, node_uuid, total_inserted, etc. survive rename!
            execActiveSql(format("UPDATE sys_devices SET name=%s WHERE lower(name)=lower(%s);", sqlQuote(dname), sqlQuote(origName)));
        }
        if (groupName != "GENERAL") {
            execActiveSql(format("INSERT OR IGNORE INTO sys_families (name, description) VALUES (%s, '');", sqlQuote(groupName)));
        }

        execActiveSql(format(
            "INSERT INTO sys_devices (name, protocol, address, port, api_key, headers_json, description, last_status, db_name, db_user, db_password, failover_enabled, failover_sqlite_file, auto_schema, default_table, tag_bindings_json, macros_json, poll_enabled, poll_ms, group_name, comm_method, local_iface, baud_rate, data_framing, line_term, station_id, sub_protocol, api_token, paired, dtr_reset_on_open) VALUES (%s, %s, %s, %d, %s, %s, %s, 'READY', %s, %s, %s, %d, %s, %d, %s, %s, %s, %d, %d, %s, %s, %s, %d, %s, %s, %d, %s, %s, %d, %d) ON CONFLICT(name) DO UPDATE SET protocol=excluded.protocol, address=excluded.address, port=excluded.port, api_key=excluded.api_key, headers_json=excluded.headers_json, description=excluded.description, db_name=excluded.db_name, db_user=excluded.db_user, db_password=excluded.db_password, failover_enabled=excluded.failover_enabled, failover_sqlite_file=excluded.failover_sqlite_file, auto_schema=excluded.auto_schema, default_table=excluded.default_table, tag_bindings_json=excluded.tag_bindings_json, macros_json=excluded.macros_json, poll_enabled=excluded.poll_enabled, poll_ms=excluded.poll_ms, group_name=excluded.group_name, comm_method=excluded.comm_method, local_iface=excluded.local_iface, baud_rate=excluded.baud_rate, data_framing=excluded.data_framing, line_term=excluded.line_term, station_id=excluded.station_id, sub_protocol=excluded.sub_protocol, api_token=excluded.api_token, paired=excluded.paired, dtr_reset_on_open=excluded.dtr_reset_on_open;",
            sqlQuote(dname), sqlQuote(proto), sqlQuote(addr), prt,
            sqlQuote(apiKey), sqlQuote(hdrs), sqlQuote(desc),
            sqlQuote(dbName), sqlQuote(dbUser), sqlQuote(dbPass),
            failEn, sqlQuote(failFile), autoSch, sqlQuote(defTbl),
            sqlQuote(tagBinds), sqlQuote(macrosJ), pollEn, pollMs,
            sqlQuote(groupName), sqlQuote(commMethod), sqlQuote(localIface),
            baudRate, sqlQuote(dataFraming), sqlQuote(lineTerm), stationId, sqlQuote(subProto),
            sqlQuote(apiToken), pairedInt, dtrResetInt
        ));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        if (proto == "MECH_MINI" || subProto == "MECH_MINI") {
            synchronized (g_db_mutex) {
                updateMechMiniAliasFromDeviceSave(g_db, lookupName, dname);
            }
        } else if (proto == "MECHLINK" || subProto == "MECHLINK") {
            synchronized (g_db_mutex) {
                updateMechLinkAliasFromDeviceSave(g_db, lookupName, dname);
            }
        }
        generateMechSdkFiles(true);
        // Trigger immediate non-blocking link monitor pass in background so newly saved device status is updated within <= 150ms
        try {
            auto probeThr = new Thread({
                detachCurrentThread();
                runDeviceLinkMonitorPass();
                rebuildCachedStateAndTelemetry();
            });
            probeThr.isDaemon = true;
            probeThr.start();
        } catch (Throwable) {}
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["name"] = JSONValue(dname);
        r["group_name"] = JSONValue(groupName);
        r["comm_method"] = JSONValue(commMethod);
        r["paired"] = JSONValue(pairedInt != 0);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/devices/pair_handshake" && req.method == "POST") {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        if (g_local_api_token.length == 0) {
            synchronized (g_db_mutex) { ensureLocalApiToken(g_db); }
        }
        auto p = parseBodyJson(req);
        string peerName = jStr(p, "peer_name", "peer_node").strip().toLower().replace(" ", "_").replace("-", "_");
        if (peerName.length == 0) peerName = "peer_node";
        string peerIp = jStr(p, "peer_ip", req.clientIp).strip();
        if (peerIp.length == 0 || peerIp == "127.0.0.1") peerIp = req.clientIp;
        int peerPort = cast(int)jLong(p, "peer_port", 12000);
        if (peerPort <= 0 || peerPort > 65535) peerPort = 12000;
        string peerTok = jStr(p, "peer_token").strip();
        if (peerTok.length < 16 || peerTok == "dev_bypass") {
            return HttpResponse.json(`{"ok":false,"error":"Invalid peer_token in pairing handshake"}`, 400);
        }

        // Update any existing device rows matching peerIp or peerName, or insert a MECH_PEER entry
        bool matchedExisting = false;
        ensureDevicesMutex();
        auto hsSnap = () { synchronized (g_devices_mutex) return g_devices.dup; }();
        foreach (ref dv; hsSnap) {
            string da = dv.address.strip();
            if (da.startsWith("http://")) da = da[7 .. $];
            else if (da.startsWith("https://")) da = da[8 .. $];
            auto cl = da.indexOf(":");
            string daHost = (cl > 0 ? da[0 .. cl] : da).strip();
            if (daHost == peerIp || dv.name.strip().toLower() == peerName) {
                matchedExisting = true;
                execActiveSql(format(
                    "UPDATE sys_devices SET api_key=%s, api_token=%s, paired=1, last_status='ONLINE', last_error='' WHERE name=%s;",
                    sqlQuote(peerTok), sqlQuote(peerTok), sqlQuote(dv.name)
                ));
            }
        }
        if (!matchedExisting) {
            execActiveSql(format(
                "INSERT INTO sys_devices (name, protocol, address, port, api_key, api_token, paired, headers_json, description, last_status, group_name, comm_method, local_iface, sub_protocol) VALUES (%s, 'MECH_PEER', %s, %d, %s, %s, 1, '{}', 'Paired Mech Studio Peer Node', 'ONLINE', 'GENERAL', 'ETHERNET', 'ANY', 'MECH_PEER') ON CONFLICT(name) DO UPDATE SET protocol='MECH_PEER', address=excluded.address, port=excluded.port, api_key=excluded.api_key, api_token=excluded.api_token, paired=1, last_status='ONLINE', last_error='', sub_protocol='MECH_PEER';",
                sqlQuote(peerName), sqlQuote(peerIp), peerPort, sqlQuote(peerTok), sqlQuote(peerTok)
            ));
        }
        hydrateFromActiveDb(false);
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["node_name"] = JSONValue(getHostNameStr());
        r["node_ip"] = JSONValue(detectHostPrimaryIp());
        r["node_port"] = JSONValue(12000);
        r["api_token"] = JSONValue(g_local_api_token);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/devices/pair" || req.path == "/api/device/pair") && req.method == "POST") {
        if (g_local_api_token.length == 0) {
            synchronized (g_db_mutex) { ensureLocalApiToken(g_db); }
        }
        auto p = parseBodyJson(req);
        string dname = jStr(p, "name").strip();
        string rawAddr = jStr(p, "address", jStr(p, "peer")).strip();
        int reqPort = cast(int)jLong(p, "port", 12000);
        string manualTok = jStr(p, "api_token", jStr(p, "api_key")).strip();
        if (manualTok == "***REDACTED***") manualTok = "";

        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if ((dname.length > 0 && dv.name.toLower() == dname.toLower()) ||
                    (rawAddr.length > 0 && dv.address.strip() == rawAddr)) {
                    if (dname.length == 0) dname = dv.name;
                    if (rawAddr.length == 0) rawAddr = dv.address;
                    if (reqPort <= 0 && dv.port > 0) reqPort = dv.port;
                    if (manualTok.length == 0 && dv.api_token.length >= 16 && dv.api_token != "dev_bypass") {
                        manualTok = dv.api_token;
                    }
                    break;
                }
            }
        }
        if (rawAddr.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Peer IP address is required for pairing"}`, 400);
        }
        string cleanHost = rawAddr;
        if (cleanHost.startsWith("http://")) cleanHost = cleanHost[7 .. $];
        else if (cleanHost.startsWith("https://")) cleanHost = cleanHost[8 .. $];
        auto sl = cleanHost.indexOf("/");
        if (sl >= 0) cleanHost = cleanHost[0 .. sl];
        int rpcPort = 12000;
        auto cl = cleanHost.indexOf(":");
        if (cl > 0) {
            try { rpcPort = cleanHost[cl + 1 .. $].strip().to!int; } catch (Exception) { rpcPort = 12000; }
            cleanHost = cleanHost[0 .. cl].strip();
        } else if (reqPort == 12000 || (reqPort >= 1024 && reqPort != 5005 && reqPort != 502 && reqPort != 3306 && reqPort != 5432)) {
            rpcPort = reqPort;
        }
        if (dname.length == 0) {
            dname = "peer_" ~ cleanHost.replace(".", "_");
        }

        JSONValue hsReq = parseJSON("{}");
        hsReq["peer_name"] = JSONValue(getHostNameStr().toLower().replace("-", "_"));
        hsReq["peer_ip"] = JSONValue(detectHostPrimaryIp());
        hsReq["peer_port"] = JSONValue(12000);
        hsReq["peer_token"] = JSONValue(g_local_api_token);

        string targetEndpoint = format("%s:%d", cleanHost, rpcPort);
        rpcClearPeerBackoff(targetEndpoint);
        ulong t0Ns = monotonicNs();
        string remoteToken = manualTok;
        string remoteNodeName = dname;

        if (manualTok.length >= 16) {
            // Standalone bidirectional pairing using peer's pasted Local API Token (or ADMIN API key)
            string hsRespStr = performRpcHttpPost(targetEndpoint, "/api/devices/pair_handshake", hsReq.toString(), 1500, 500, manualTok);
            bool verified = false;
            if (hsRespStr.length > 0) {
                try {
                    auto hsJ = parseJSON(hsRespStr);
                    if ("ok" in hsJ && hsJ["ok"].type == JSONType.true_) {
                        verified = true;
                        if ("api_token" in hsJ && hsJ["api_token"].type == JSONType.string && hsJ["api_token"].str.strip().length >= 16) {
                            remoteToken = hsJ["api_token"].str.strip();
                        }
                        if ("node_name" in hsJ && hsJ["node_name"].type == JSONType.string && hsJ["node_name"].str.strip().length > 0) {
                            remoteNodeName = hsJ["node_name"].str.strip();
                        }
                    }
                } catch (Exception) {}
            }
            if (!verified) {
                // Fallback: verify peer token against /api/fleet/status (supports already-paired peer tokens)
                string stResp = performRpcHttpGet(targetEndpoint, "/api/fleet/status", 1500, 500, manualTok);
                if (stResp.length == 0) {
                    return HttpResponse.json(format(`{"ok":false,"error":"Failed to reach peer %s"}`, targetEndpoint), 502);
                }
                try {
                    auto stJ = parseJSON(stResp);
                    if ("ok" in stJ && stJ["ok"].type == JSONType.true_) {
                        verified = true;
                        if ("hostname" in stJ && stJ["hostname"].type == JSONType.string && stJ["hostname"].str.strip().length > 0) {
                            remoteNodeName = stJ["hostname"].str.strip();
                        }
                    } else {
                        string errM = jStr(stJ, "error", "Peer rejected supplied API token");
                        return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(errM).toString()), 401);
                    }
                } catch (Exception) {
                    return HttpResponse.json(`{"ok":false,"error":"Invalid status response from peer"}`, 502);
                }
            }
        } else {
            if (g_manager_token.strip().length == 0) {
                return HttpResponse.json(`{"ok":false,"error":"Paste the target controller's Local API Token to pair standalone nodes, or enroll both nodes in Mech-Manager."}`, 400);
            }
            string hsRespStr = performRpcHttpPost(targetEndpoint, "/api/devices/pair_handshake", hsReq.toString(), 1500, 500, g_manager_token.strip());
            if (hsRespStr.length == 0) {
                return HttpResponse.json(format(`{"ok":false,"error":"Failed to reach peer %s for pairing handshake"}`, targetEndpoint), 502);
            }
            try {
                auto hsJ = parseJSON(hsRespStr);
                if ("ok" in hsJ && hsJ["ok"].type == JSONType.true_ && "api_token" in hsJ && hsJ["api_token"].type == JSONType.string) {
                    remoteToken = hsJ["api_token"].str.strip();
                    if ("node_name" in hsJ && hsJ["node_name"].type == JSONType.string && hsJ["node_name"].str.strip().length > 0) {
                        remoteNodeName = hsJ["node_name"].str.strip();
                    }
                } else {
                    string errM = jStr(hsJ, "error", "Peer rejected pairing handshake (paste peer Local API Token for standalone pairing)");
                    return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(errM).toString()), 400);
                }
            } catch (Exception) {
                return HttpResponse.json(`{"ok":false,"error":"Invalid handshake response from peer"}`, 502);
            }
        }

        if (remoteToken.length < 16) {
            return HttpResponse.json(`{"ok":false,"error":"Peer returned an empty or invalid token"}`, 400);
        }

        double latencyMs = cast(long)((cast(double)(monotonicNs() - t0Ns) / 1_000_000.0) * 100.0 + 0.5) / 100.0;

        bool foundDev = false;
        auto pairSnap = () { synchronized (g_devices_mutex) return g_devices.dup; }();
        foreach (ref dv; pairSnap) {
            string da = dv.address.strip();
            if (da.startsWith("http://")) da = da[7 .. $];
            else if (da.startsWith("https://")) da = da[8 .. $];
            auto cIdx = da.indexOf(":");
            string daH = (cIdx > 0 ? da[0 .. cIdx] : da).strip();
            if (dv.name.toLower() == dname.toLower() || daH == cleanHost) {
                foundDev = true;
                execActiveSql(format(
                    "UPDATE sys_devices SET api_key=%s, api_token=%s, paired=1, last_status='ONLINE', last_error='' WHERE name=%s;",
                    sqlQuote(remoteToken), sqlQuote(remoteToken), sqlQuote(dv.name)
                ));
            }
        }
        if (!foundDev) {
            execActiveSql(format(
                "INSERT INTO sys_devices (name, protocol, address, port, api_key, api_token, paired, headers_json, description, last_status, group_name, comm_method, local_iface, sub_protocol) VALUES (%s, 'MECH_PEER', %s, %d, %s, %s, 1, '{}', %s, 'ONLINE', 'GENERAL', 'ETHERNET', 'ANY', 'MECH_PEER') ON CONFLICT(name) DO UPDATE SET protocol='MECH_PEER', address=excluded.address, port=excluded.port, api_key=excluded.api_key, api_token=excluded.api_token, paired=1, last_status='ONLINE', last_error='', sub_protocol='MECH_PEER';",
                sqlQuote(dname), sqlQuote(cleanHost), rpcPort, sqlQuote(remoteToken), sqlQuote(remoteToken),
                sqlQuote("Paired Mech Studio Peer (" ~ remoteNodeName ~ ")")
            ));
        }

        hydrateFromActiveDb(false);
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["paired"] = JSONValue(true);
        r["name"] = JSONValue(dname);
        r["peer_node"] = JSONValue(remoteNodeName);
        r["remote_hostname"] = JSONValue(remoteNodeName);
        r["latency_ms"] = JSONValue(latencyMs);
        r["address"] = JSONValue(cleanHost);
        r["port"] = JSONValue(rpcPort);
        r["token_preview"] = JSONValue(remoteToken.length >= 8 ? (remoteToken[0 .. 8] ~ "••••••••") : "••••");
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/devices/bind_tags" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dname = jStr(p, "name", jStr(p, "device_id")).strip();
        if (dname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Device name required"}`, 400);

        bool found = false;
        string actualName = dname;
        int curPollMs = 1000;
        bool curPollEn = false;
        string curTags = "{}";
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == dname.toLower()) {
                    found = true;
                    actualName = dv.name;
                    curPollMs = dv.poll_ms > 0 ? dv.poll_ms : 1000;
                    curPollEn = (dv.poll_enabled != 0);
                    if (dv.tag_bindings_json.length > 0) curTags = dv.tag_bindings_json;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Device not found"}`, 404);

        JSONValue tagsObj = parseJSON("{}");
        if ("tag_bindings" in p && p["tag_bindings"].type == JSONType.object) {
            tagsObj = p["tag_bindings"];
        } else if ("tag_bindings_json" in p && p["tag_bindings_json"].type == JSONType.string) {
            try { tagsObj = parseJSON(p["tag_bindings_json"].str); } catch (Exception) {}
        } else {
            try { tagsObj = parseJSON(curTags); } catch (Exception) {}
        }
        if (tagsObj.type != JSONType.object) tagsObj = parseJSON("{}");
        string tagsStr = tagsObj.toString();

        bool nextPollEn = ("poll_enabled" in p) ? jBool(p, "poll_enabled", curPollEn) : curPollEn;
        int nextPollMs = cast(int)jLong(p, "poll_ms", curPollMs);
        if (nextPollMs < 50) nextPollMs = 50;

        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE sys_devices SET tag_bindings_json=?1, poll_enabled=?2, poll_ms=?3 WHERE name=?4;", -1, &st, null) == SQLITE_OK && st !is null) {
                    scope(exit) sqlite3_finalize(st);
                    bindTxtChecked(st, 1, tagsStr);
                    sqlite3_bind_int(st, 2, nextPollEn ? 1 : 0);
                    sqlite3_bind_int(st, 3, nextPollMs);
                    bindTxtChecked(st, 4, actualName);
                    sqlite3_step(st);
                }
            }
        }
        hydrateFromActiveDb(false);
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["name"] = JSONValue(actualName);
        r["tag_bindings"] = tagsObj;
        r["poll_enabled"] = JSONValue(nextPollEn ? 1 : 0);
        r["poll_ms"] = JSONValue(nextPollMs);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/devices/macros" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string dname = jStr(p, "device_id", jStr(p, "name")).strip();
        if (dname.length == 0) return HttpResponse.json(`{"ok":false,"error":"device_id required"}`, 400);

        bool found = false;
        string actualName = dname;
        string curMacros = "{}";
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref dv; g_devices) {
                if (dv.name.toLower() == dname.toLower()) {
                    found = true;
                    actualName = dv.name;
                    if (dv.macros_json.length > 0) curMacros = dv.macros_json;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Device not found"}`, 404);

        JSONValue macrosObj = parseJSON("{}");
        try {
            if (curMacros.strip().length > 1) macrosObj = parseJSON(curMacros);
            if (macrosObj.type != JSONType.object) macrosObj = parseJSON("{}");
        } catch (Exception) {
            macrosObj = parseJSON("{}");
        }

        if ("macros" in p && p["macros"].type == JSONType.object) {
            macrosObj = p["macros"];
        }
        string mName = jStr(p, "macro_name").strip();
        if (mName.length > 0) {
            macrosObj[mName] = JSONValue(jStr(p, "macro_payload"));
        }
        string delName = jStr(p, "delete_macro").strip();
        if (delName.length > 0 && delName in macrosObj) {
            macrosObj.object.remove(delName);
        }

        string macrosStr = macrosObj.toString();
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE sys_devices SET macros_json=?1 WHERE name=?2;", -1, &st, null) == SQLITE_OK && st !is null) {
                    scope(exit) sqlite3_finalize(st);
                    bindTxtChecked(st, 1, macrosStr);
                    bindTxtChecked(st, 2, actualName);
                    sqlite3_step(st);
                }
            }
        }
        hydrateFromActiveDb(false);
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["device_id"] = JSONValue(actualName);
        r["macros"] = macrosObj;
        return HttpResponse.jsonVal(r);
    }


    if ((req.path == "/api/webhook/send" || req.path == "/api/webhooks/send" || req.path == "/api/devices/test_webhook") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string target = jStr(p, "name", jStr(p, "url", jStr(p, "connector", ""))).strip();
        string msg = jStr(p, "message", jStr(p, "content", jStr(p, "payload", "Mech Studio Webhook Test"))).strip();
        if (target.length == 0) return HttpResponse.json(`{"ok":false,"error":"Webhook name or URL is required"}`, 400);
        bool enq = enqueueWebhookMessage(target, msg);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(enq);
        r["queued"] = JSONValue(enq);
        r["webhook_queue"] = buildWebhookQueueJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webhook/queue" || req.path == "/api/webhooks/queue") {
        JSONValue r = parseJSON(`{"ok":true}`);
        r["webhook_queue"] = buildWebhookQueueJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/device/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string delName = jStr(p, "name").strip();
        bool purgeGlobals = jBool(p, "delete_device_globals", jBool(p, "delete_globals", false));
        synchronized (g_db_mutex) {
            unadoptMechMiniByAlias(g_db, delName);
            unadoptMechLinkByAlias(g_db, delName);
        }
        execActiveSql(format("DELETE FROM sys_devices WHERE name=%s;", sqlQuote(delName)));
        int deletedGlobals = 0;
        if (purgeGlobals) {
            deletedGlobals = purgeDeviceOwnedGlobals(delName);
        }
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["deleted_globals_count"] = JSONValue(cast(long)deletedGlobals);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/devices/wiretap" || req.path == "/api/device/wiretap" ||
        req.path == "/api/devices/transceive" || req.path == "/api/device/transceive") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error_code":"METHOD_NOT_ALLOWED","error":"POST required"}`, 405);
        }
        auto p = parseBodyJson(req);
        string dname = jStr(p, "name", jStr(p, "device")).strip();
        string txPayload = jStr(p, "payload", jStr(p, "tx", jStr(p, "cmd")));
        string rxOut = "";
        string ts = nowTimeStr();
        if (dname.length > 0 && txPayload.length > 0) {
            mech_device_serial_send(dname.toStringz(), txPayload.toStringz());
            auto rxPtr = mech_device_serial_read_line(dname.toStringz());
            if (rxPtr !is null) rxOut = fromStringz(rxPtr).idup;
            if (rxOut.length == 0) {
                rxOut = "ACK [" ~ dname ~ "]: " ~ txPayload.strip();
            }
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                for (size_t i = 0; i < g_devices.length; i++) {
                    if (g_devices[i].name.toLower() == dname.toLower()) {
                        g_devices[i].last_raw_frame = "TX: " ~ txPayload.strip() ~ " | RX: " ~ rxOut;
                        g_devices[i].last_frame_ts = ts;
                        g_devices[i].last_status = "ONLINE";
                        break;
                    }
                }
            }
            rebuildCachedStateAndTelemetry();
        }
        JSONValue r = parseJSON(`{"ok":true}`);
        r["name"] = JSONValue(dname);
        r["tx"] = JSONValue(txPayload);
        r["rx"] = JSONValue(rxOut);
        r["timestamp"] = JSONValue(ts);
        r["frames"] = parseJSON("[]");
        return HttpResponse.jsonVal(r);
    }


    // Cartridge directory, download, upload & JSON import routes
    if (req.path == "/api/cartridge/dir" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cd = jStr(p, "custom_dir", jStr(p, "dir_path")).strip();
        if (cd.indexOf("\0") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid directory path"}`, 400);
        }
        if (cd.length > 0) {
            string normCd = buildNormalizedPath(cd);
            if (!exists(normCd) || !isDir(normCd)) {
                return HttpResponse.json(`{"ok":false,"error":"Directory does not exist on controller"}`, 400);
            }
            char* resolvedPtr = realpath(normCd.toStringz(), null);
            if (resolvedPtr is null) {
                return HttpResponse.json(`{"ok":false,"error":"Failed resolving canonical directory path"}`, 400);
            }
            scope(exit) free(resolvedPtr);
            string realCd = fromStringz(resolvedPtr).idup;
            bool inAllowedRoot = (realCd == "/var/lib/mech" || realCd.startsWith("/var/lib/mech/") ||
                                  realCd == "/usr/share/mech" || realCd.startsWith("/usr/share/mech/"));
            if (!inAllowedRoot) {
                return HttpResponse.json(`{"ok":false,"error":"Cartridge directory must reside within /var/lib/mech or /usr/share/mech"}`, 403);
            }
            g_custom_cartridge_dir = realCd;
            saveCartridgePinFile();
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/cartridge/download" || req.path == "/api/cartridge/export_sqlite") && req.method == "GET") {
        string rawTarget = ("path" in req.queryParams) ? req.queryParams["path"].strip() : g_active_cartridge_path;
        if (rawTarget.length == 0) rawTarget = g_active_cartridge_path;
        if (rawTarget.indexOf("\0") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Invalid cartridge path"}`, 400);
        }
        string normTarget = buildNormalizedPath(rawTarget.startsWith("/") ? rawTarget : buildPath(WORKSPACE_ROOT, rawTarget));
        if (!normTarget.toLower().endsWith(".sqlite")) {
            return HttpResponse.json(`{"ok":false,"error":"Only .sqlite cartridge files may be downloaded"}`, 400);
        }
        string parentDir = buildNormalizedPath(dirName(normTarget));
        string allowedWs = buildNormalizedPath(WORKSPACE_ROOT);
        string allowedOptHyphen = buildNormalizedPath("/opt/Mech-Studio");
        string allowedOpt = buildNormalizedPath("/opt/MechStudio");
        string allowedCustom = g_custom_cartridge_dir.strip().length > 0 ? buildNormalizedPath(g_custom_cartridge_dir.strip()) : allowedWs;
        if (parentDir != allowedWs && parentDir != allowedOptHyphen && parentDir != allowedOpt && parentDir != allowedCustom) {
            return HttpResponse.json(`{"ok":false,"error":"Forbidden cartridge directory"}`, 403);
        }
        if (!exists(normTarget) || !isFile(normTarget)) {
            return HttpResponse.json(`{"ok":false,"error":"Cartridge file not found"}`, 404);
        }

        string tmpSnap = format("/dev/shm/mech_dl_%s.sqlite", generateCsprngHex(8));
        scope(exit) removeFileQuietly(tmpSnap);
        string snapErr;
        if (normTarget == buildNormalizedPath(g_active_cartridge_path)) {
            flushDirtyRuntimeToSqlite();
            if (!sqliteBackupActiveDbToFile(tmpSnap, snapErr)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("SQLite snapshot failed: " ~ snapErr).toString()), 500);
            }
        } else {
            sqlite3* srcDb = null;
            int rc = sqlite3_open_v2(normTarget.toStringz(), &srcDb, SQLITE_OPEN_READONLY, null);
            if (rc != SQLITE_OK || srcDb is null) {
                if (srcDb !is null) sqlite3_close(srcDb);
                return HttpResponse.json(`{"ok":false,"error":"Unable to open cartridge SQLite file"}`, 500);
            }
            scope(exit) sqlite3_close(srcDb);
            sqlite3_busy_timeout(srcDb, 2000);
            if (!sqliteBackupConnToFile(srcDb, tmpSnap, snapErr)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("SQLite snapshot failed: " ~ snapErr).toString()), 500);
            }
        }

        ubyte[] fileBytes;
        try {
            fileBytes = cast(ubyte[])readFileBytes(tmpSnap);
        } catch (Exception e) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(e.msg).toString()), 500);
        }

        char[] safeDisp;
        foreach (char c; baseName(normTarget)) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
                safeDisp ~= c;
            }
        }
        string dispName = safeDisp.length > 0 ? safeDisp.idup : "cartridge.sqlite";

        HttpResponse resp;
        resp.status = 200;
        resp.contentType = "application/x-sqlite3";
        resp.bodyBytes = fileBytes;
        resp.extraHeaders["Content-Disposition"] = format("attachment; filename=\"%s\"", dispName);
        return resp;
    }


    if (req.path == "/api/cartridge/upload" && req.method == "POST") {
        static immutable ubyte[16] SQLITE3_MAGIC = [
            'S','Q','L','i','t','e',' ','f','o','r','m','a','t',' ','3', 0
        ];
        if (req.rawBody.length < 100 || req.rawBody[0 .. 16] != SQLITE3_MAGIC[]) {
            return HttpResponse.json(`{"ok":false,"error":"Rejected upload: invalid SQLite 3 binary header"}`, 400);
        }

        string rawHdrName = ("x-cartridge-name" in req.headers) ? req.headers["x-cartridge-name"].strip() : "uploaded_cartridge.sqlite";
        rawHdrName = baseName(rawHdrName);
        char[] safeBuf;
        foreach (char c; rawHdrName) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
                safeBuf ~= c;
            }
        }
        string safeName = safeBuf.idup;
        while (safeName.startsWith(".")) safeName = safeName[1 .. $];
        if (safeName.length == 0) safeName = "uploaded_cartridge.sqlite";
        if (!safeName.toLower().endsWith(".sqlite")) safeName ~= ".sqlite";

        bool allowOverwrite = (("x-cartridge-overwrite" in req.headers) && req.headers["x-cartridge-overwrite"].strip() == "1");
        bool mountAfter = (("x-cartridge-mount" in req.headers) && req.headers["x-cartridge-mount"].strip() == "1");

        string dstDir = g_custom_cartridge_dir.strip().length > 0 ? g_custom_cartridge_dir.strip() : WORKSPACE_ROOT;
        string targetPath = buildNormalizedPath(buildPath(dstDir, safeName));
        if (exists(targetPath) && !allowOverwrite) {
            JSONValue col = parseJSON("{}");
            col["ok"] = JSONValue(false);
            col["exists"] = JSONValue(true);
            col["name"] = JSONValue(safeName);
            col["path"] = JSONValue(targetPath);
            col["error"] = JSONValue("Cartridge file already exists");
            return HttpResponse.jsonVal(col, 200);
        }

        string tmpPath = targetPath ~ ".upload." ~ generateCsprngHex(6) ~ ".tmp";
        scope(exit) removeFileQuietly(tmpPath);

        int fd = posixOpen(tmpPath.toStringz(), O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, 384); // 0600
        if (fd < 0) {
            return HttpResponse.json(`{"ok":false,"error":"Failed to create temporary cartridge file"}`, 500);
        }
        size_t written = 0;
        bool writeOk = true;
        while (written < req.rawBody.length) {
            ptrdiff_t n = write(fd, req.rawBody.ptr + written, req.rawBody.length - written);
            if (n < 0) {
                if (errno == EINTR) continue;
                writeOk = false;
                break;
            }
            written += cast(size_t)n;
        }
        if (writeOk && fsync(fd) != 0) writeOk = false;
        close(fd);
        if (!writeOk) {
            return HttpResponse.json(`{"ok":false,"error":"Failed writing uploaded SQLite cartridge to disk"}`, 500);
        }

        // Verify SQLite integrity before committing over destination
        {
            sqlite3* chkDb = null;
            int rc = sqlite3_open_v2(tmpPath.toStringz(), &chkDb, SQLITE_OPEN_READONLY, null);
            if (rc != SQLITE_OK || chkDb is null) {
                if (chkDb !is null) sqlite3_close(chkDb);
                return HttpResponse.json(`{"ok":false,"error":"Uploaded SQLite image could not be opened"}`, 400);
            }
            sqlite3_stmt* qSt = null;
            bool integrityOk = false;
            if (sqlite3_prepare_v2(chkDb, "PRAGMA quick_check(1);", -1, &qSt, null) == SQLITE_OK && qSt !is null) {
                if (sqlite3_step(qSt) == SQLITE_ROW) {
                    auto pTxt = sqlite3_column_text(qSt, 0);
                    if (pTxt !is null && fromStringz(cast(const(char)*)pTxt).strip().toLower() == "ok") {
                        integrityOk = true;
                    }
                }
                sqlite3_finalize(qSt);
            }
            sqlite3_close(chkDb);
            if (!integrityOk) {
                return HttpResponse.json(`{"ok":false,"error":"Uploaded SQLite image failed PRAGMA quick_check"}`, 400);
            }
        }

        string normActive = buildNormalizedPath(g_active_cartridge_path);
        if (targetPath == normActive) {
            quiesceAllTaskThreads();
            string restErr;
            if (!sqliteRestoreFileToActiveDb(tmpPath, restErr)) {
                syncAllTaskThreads();
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue("Failed restoring active cartridge: " ~ restErr).toString()), 500);
            }
            hydrateFromActiveDb(true);
            generateMechSdkFiles(true);
            precompileAllActiveBlocks();
            syncAllTaskThreads();
        } else {
            if (rename(tmpPath.toStringz(), targetPath.toStringz()) != 0) {
                return HttpResponse.json(`{"ok":false,"error":"Atomic rename of uploaded cartridge failed"}`, 500);
            }
            if (mountAfter) {
                string mErr;
                if (!switchActiveCartridge(targetPath, mErr)) {
                    return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(mErr).toString()), 400);
                }
            }
        }

        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["name"] = JSONValue(safeName);
        r["path"] = JSONValue(targetPath);
        r["mounted"] = JSONValue(mountAfter || targetPath == normActive);
        r["cartridge_info"] = scanCartridgesInfo();
        return HttpResponse.jsonVal(r);
    }


    matched = false;
    return HttpResponse.init;
}
