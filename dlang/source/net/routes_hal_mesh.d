module net.routes_hal_mesh;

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
import net.http_core;
import net.auth_rbac;
import net.routes_hmi_webapp;
import net.routes_studio;
import net.routes_hal_mesh;
import net.routes_devices_db;
import net.routes_fleet;

HttpResponse dispatchHalMeshRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    // HAL I/O & Native Driver routes
    if (req.path == "/api/hal/io") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/hal/io/map" || req.path == "/api/hal/io/save") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string ch = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].point == ch) {
                    if ("description" in p) g_io_points[i].description = jStr(p, "description");
                    else if ("label" in p) g_io_points[i].description = jStr(p, "label");
                    if ("mirror_global" in p) g_io_points[i].mirror_global = normalizeCanonicalGlobalRef(jStr(p, "mirror_global"));
                    if ("driver_mode" in p) g_io_points[i].driver_mode = jStr(p, "driver_mode", "KARBON_DIO");
                    if ("bcm_pin" in p) g_io_points[i].bcm_pin = cast(int)jLong(p, "bcm_pin", g_io_points[i].bcm_pin);
                    if ("active_low" in p) g_io_points[i].active_low = jBool(p, "active_low", false) ? 1 : 0;
                    if ("target_block" in p) g_io_points[i].target_block = jStr(p, "target_block");
                    if ("target_hal_driver" in p) g_io_points[i].target_hal_driver = jStr(p, "target_hal_driver");
                    if ("target_hal_fn" in p) g_io_points[i].target_hal_fn = jStr(p, "target_hal_fn");
                    if ("target_device" in p) g_io_points[i].target_device = jStr(p, "target_device");
                    if ("on_payload" in p) g_io_points[i].on_payload = jStr(p, "on_payload");
                    if ("off_payload" in p) g_io_points[i].off_payload = jStr(p, "off_payload");
                    if ("hw_address" in p) g_io_points[i].hw_address = jStr(p, "hw_address");
                    if ("unit" in p) g_io_points[i].unit = jStr(p, "unit");
                    if ("fail_safe_mode" in p) g_io_points[i].fail_safe_mode = jStr(p, "fail_safe_mode", "FORCE_OFF");
                    if ("watchdog_global" in p) g_io_points[i].watchdog_global = normalizeCanonicalGlobalRef(jStr(p, "watchdog_global"));
                    g_io_points[i].updated_at = nowTimeStr();
                    g_io_points[i].dirty = true;
                    break;
                }
            }
        }
        {
            HalIoPoint savedPt;
            bool hasPt = false;
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_io_points.length; i++) {
                    if (g_io_points[i].point == ch) { savedPt = g_io_points[i]; hasPt = true; break; }
                }
            }
            if (hasPt) {
                synchronized (g_db_mutex) {
                    saveHalIoPointRow(g_db, savedPt);
                }
            }
        }
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/hal/io/simulate" || req.path == "/api/hal/io/toggle") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string ch = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        int stVal = cast(int)jLong(p, "state", jLong(p, "value", 0));
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].point == ch) {
                    if ("state" in p || "value" in p) {
                        g_io_points[i].state = stVal != 0 ? 1 : 0;
                    } else {
                        g_io_points[i].state = (g_io_points[i].state == 0) ? 1 : 0;
                    }
                    g_io_points[i].analog_value = jDouble(p, "value", cast(double)g_io_points[i].state);
                    g_io_points[i].updated_at = nowTimeStr();
                    bool isOut, isAna;
                    int pinIdx = parsePointPinIndex(g_io_points[i].point, isOut, isAna);
                    if (g_mech_shm !is null && pinIdx >= 0) {
                        if (!isOut && !isAna && pinIdx < 64) {
                            g_mech_shm.header.di_state[pinIdx] = cast(ubyte)(g_io_points[i].state != 0 ? 1 : 0);
                        } else if (isOut && !isAna && pinIdx < 64) {
                            mech_hal_digital_write(pinIdx, g_io_points[i].state);
                        } else if (!isOut && isAna && pinIdx < 29) {
                            g_mech_shm.header.ai_val[pinIdx] = g_io_points[i].analog_value;
                        } else if (isOut && isAna && pinIdx < 29) {
                            mech_hal_analog_write(pinIdx, g_io_points[i].analog_value);
                        }
                    }
                    if (g_io_points[i].mirror_global.length > 0) {
                        if (isAna) {
                            mech_gvl_set_float(g_io_points[i].mirror_global.toStringz(), g_io_points[i].analog_value);
                        } else {
                            mech_gvl_set_bool(g_io_points[i].mirror_global.toStringz(), g_io_points[i].state);
                        }
                    }
                    import runtime.control_plane : stepSafetyInterlocks;
                    stepSafetyInterlocks(g_mech_shm, monotonicNs());
                    if (g_mech_shm !is null && isOut && !isAna && pinIdx >= 0 && pinIdx < 64) {
                        g_io_points[i].state = g_mech_shm.header.do_state[pinIdx] != 0 ? 1 : 0;
                    } else if (g_mech_shm !is null && isOut && isAna && pinIdx >= 0 && pinIdx < 29) {
                        g_io_points[i].analog_value = g_mech_shm.header.ao_val[pinIdx];
                    }
                    break;
                }
            }
        }
        {
            HalIoPoint savedPt;
            bool hasPt = false;
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_io_points.length; i++) {
                    if (g_io_points[i].point == ch) { savedPt = g_io_points[i]; hasPt = true; break; }
                }
            }
            if (hasPt) {
                synchronized (g_db_mutex) {
                    saveHalIoPointRow(g_db, savedPt);
                }
            }
        }
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/io/analog_write" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string ch = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        double val = jDouble(p, "analog_value", jDouble(p, "value", 0.0));
        HalIoPoint savedPt;
        bool hasPt = false;
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].point == ch) {
                    g_io_points[i].analog_value = val;
                    g_io_points[i].updated_at = nowTimeStr();
                    if (g_io_points[i].mirror_global.length > 0) {
                        mech_gvl_set_float(g_io_points[i].mirror_global.toStringz(), val);
                    }
                    savedPt = g_io_points[i];
                    hasPt = true;
                    break;
                }
            }
        }
        if (hasPt) {
            synchronized (g_db_mutex) {
                saveHalIoPointRow(g_db, savedPt);
            }
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/hal/io/add" || req.path == "/api/hal/io/create") && req.method == "POST") {
        auto p = parseBodyJson(req);
        HalIoPoint pt;
        pt.point = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        pt.io_type = jStr(p, "io_type", "DI").toUpper();
        pt.direction = jStr(p, "direction", (pt.io_type == "DO" || pt.io_type == "AO") ? "OUT" : "IN");
        pt.description = jStr(p, "description", jStr(p, "label", pt.point));
        pt.mirror_global = normalizeCanonicalGlobalRef(jStr(p, "mirror_global"));
        pt.driver_mode = jStr(p, "driver_mode", "KARBON_DIO");
        pt.bcm_pin = cast(int)jLong(p, "bcm_pin", 0);
        pt.active_low = jBool(p, "active_low", false) ? 1 : 0;
        pt.fail_safe_mode = jStr(p, "fail_safe_mode", "FORCE_OFF");
        pt.watchdog_global = normalizeCanonicalGlobalRef(jStr(p, "watchdog_global"));
        pt.target_block = jStr(p, "target_block");
        pt.target_hal_driver = jStr(p, "target_hal_driver");
        pt.target_hal_fn = jStr(p, "target_hal_fn");
        pt.target_device = jStr(p, "target_device", "karbon300_stm32");
        pt.on_payload = jStr(p, "on_payload");
        pt.off_payload = jStr(p, "off_payload");
        pt.hw_address = jStr(p, "hw_address", format("/dev/ttyACM0:%s", pt.point));
        pt.unit = jStr(p, "unit");
        pt.updated_at = nowTimeStr();
        synchronized (g_hal_mutex) {
            bool found = false;
            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].point == pt.point) { g_io_points[i] = pt; found = true; break; }
            }
            if (!found) g_io_points ~= pt;
        }
        synchronized (g_db_mutex) {
            saveHalIoPointRow(g_db, pt);
        }
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/deinitialize" && req.method == "POST") {
        string[] diagLog;
        deinitializeHalBoard(diagLog);
        synchronized (g_db_mutex) {
            setSysKv(g_db, "hal_target_profile", "NONE");
            setSysKv(g_db, "hal_initialized", "0");
            execSql(g_db, format("INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES ('sys_hal_profile', 'str', 'NONE', 1, 'Active Host Hardware Target Profile (Read-Only Appliance Constant)', %s, 'NONE', 0, 'GENERAL') ON CONFLICT(family, name) DO UPDATE SET value_str='NONE', initial_value='NONE', updated_at=excluded.updated_at;",
                sqlQuote(nowTimeStr())));
            execSql(g_db, "DELETE FROM hal_io_points;");
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue[] diagArr;
        foreach (line; diagLog) diagArr ~= JSONValue(line);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_initialized"] = JSONValue(false);
        r["hal_target_profile"] = JSONValue("NONE");
        r["target"] = JSONValue("NONE");
        r["active_profile"] = JSONValue("NONE");
        r["sys_hal_profile"] = JSONValue("NONE");
        r["diag_log"] = JSONValue(diagArr);
        r["diag_text"] = JSONValue(diagLog.join("\n"));
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/hal/initialize" || req.path == "/api/hal/io/provision_target") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string target = jStr(p, "profile", jStr(p, "target", jStr(p, "id", jStr(p, "hal_target_profile", jStr(p, "profile_id", "NONE")))));
        string normTarget = normalizeHalProfileId(target);
        string[] diagLog;
        if (normTarget == "NONE") {
            deinitializeHalBoard(diagLog);
        } else {
            initializeHalBoard(normTarget, diagLog);
        }
        HalIoPoint[] ioSnap;
        synchronized (g_hal_mutex) {
            ioSnap = g_io_points.dup;
        }
        synchronized (g_db_mutex) {
            setSysKv(g_db, "hal_target_profile", g_hal_io_mode);
            setSysKv(g_db, "hal_initialized", (g_hal_initialized && g_hal_io_mode != "NONE") ? "1" : "0");
            execSql(g_db, format("INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES ('sys_hal_profile', 'str', %s, 1, 'Active Host Hardware Target Profile (Read-Only Appliance Constant)', %s, %s, 0, 'GENERAL') ON CONFLICT(family, name) DO UPDATE SET value_str=excluded.value_str, initial_value=excluded.initial_value, updated_at=excluded.updated_at;",
                sqlQuote(g_hal_io_mode), sqlQuote(nowTimeStr()), sqlQuote(g_hal_io_mode)));
            execSql(g_db, "DELETE FROM hal_io_points;");
            foreach (ref pt; ioSnap) {
                saveHalIoPointRow(g_db, pt);
            }
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue[] diagArr;
        foreach (line; diagLog) diagArr ~= JSONValue(line);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_initialized"] = JSONValue(g_hal_initialized && g_hal_io_mode != "NONE");
        r["hal_target_profile"] = JSONValue(getHalTargetProfile());
        r["target"] = JSONValue(getHalTargetProfile());
        r["active_profile"] = JSONValue(getHalTargetProfile());
        r["sys_hal_profile"] = JSONValue(getHalTargetProfile());
        r["diag_log"] = JSONValue(diagArr);
        r["diag_text"] = JSONValue(diagLog.join("\n"));
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/profiles" && req.method == "GET") {
        bool forceScan = ("refresh" in req.queryParams && req.queryParams["refresh"] == "1");
        discoverHalProfilesRegistry(forceScan);
        string activeMode = (g_hal_initialized && g_hal_io_mode.length > 0 && g_hal_io_mode != "NONE") ? g_hal_io_mode : "NONE";
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_initialized"] = JSONValue(activeMode != "NONE");
        r["active_profile"] = JSONValue(activeMode);
        r["sys_hal_profile"] = JSONValue(activeMode);
        r["profiles"] = buildHalProfilesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/profile/import" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rawCode = jStr(p, "code", jStr(p, "source", jStr(p, "d_source", "")));
        string rawUrl = jStr(p, "url", "");
        string reqId = jStr(p, "id", jStr(p, "profile_id", ""));
        bool activate = jBool(p, "activate", false);

        HalTargetProfileEntry imported;
        string errMsg;
        if (!importPluggableHalProfile(rawCode, rawUrl, reqId, errMsg, imported)) {
            JSONValue er = parseJSON("{}");
            er["ok"] = JSONValue(false);
            er["error"] = JSONValue(errMsg.length ? errMsg : "Failed to import HAL profile cartridge");
            return HttpResponse.jsonVal(er, 400);
        }

        string dSrc = "";
        string dummyFn;
        try { dSrc = exportHalProfileSource(imported.id, dummyFn); } catch (Exception) {}
        synchronized (g_db_mutex) {
            saveHalProfileCartridgeRow(g_db, imported, dSrc);
        }

        if (activate) {
            string[] impDiag;
            initializeHalBoard(imported.id, impDiag);
            HalIoPoint[] ioSnap;
            synchronized (g_hal_mutex) {
                ioSnap = g_io_points.dup;
            }
            synchronized (g_db_mutex) {
                setSysKv(g_db, "hal_target_profile", g_hal_io_mode);
                setSysKv(g_db, "hal_initialized", "1");
                execSql(g_db, format("INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES ('sys_hal_profile', 'str', %s, 1, 'Active Host Hardware Target Profile (Read-Only Appliance Constant)', %s, %s, 0, 'GENERAL') ON CONFLICT(family, name) DO UPDATE SET value_str=excluded.value_str, initial_value=excluded.initial_value, updated_at=excluded.updated_at;",
                    sqlQuote(g_hal_io_mode), sqlQuote(nowTimeStr()), sqlQuote(g_hal_io_mode)));
                execSql(g_db, "DELETE FROM hal_io_points;");
                foreach (ref pt; ioSnap) {
                    saveHalIoPointRow(g_db, pt);
                }
            }
            generateMechSdkFiles(true);
        }

        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["profile"] = buildHalProfileEntryJson(imported);
        r["profiles"] = buildHalProfilesArrayJson();
        r["active_profile"] = JSONValue(g_hal_io_mode);
        r["sys_hal_profile"] = JSONValue(g_hal_io_mode);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/profile/export" && req.method == "GET") {
        string profId = ("id" in req.queryParams && req.queryParams["id"].strip().length > 0)
            ? req.queryParams["id"].strip()
            : g_hal_io_mode;
        string fname;
        string src = exportHalProfileSource(profId, fname);
        if ("format" in req.queryParams && req.queryParams["format"].toLower() == "json") {
            JSONValue r = parseJSON("{}");
            r["ok"] = JSONValue(true);
            r["id"] = JSONValue(normalizeHalProfileId(profId));
            r["filename"] = JSONValue(fname);
            r["code"] = JSONValue(src);
            return HttpResponse.jsonVal(r);
        }
        HttpResponse resp;
        resp.status = 200;
        resp.contentType = "text/plain; charset=utf-8";
        resp.extraHeaders["Content-Disposition"] = format(`attachment; filename="%s"`, fname);
        resp.bodyBytes = cast(ubyte[])src.dup;
        return resp;
    }

    if (req.path == "/api/hal/profile/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string profId = normalizeHalProfileId(jStr(p, "id", jStr(p, "profile_id", "")));
        if (profId.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Profile id required"}`, 400);
        }
        string errMsg;
        if (!deleteCustomHalProfile(profId, errMsg)) {
            JSONValue er = parseJSON("{}");
            er["ok"] = JSONValue(false);
            er["error"] = JSONValue(errMsg);
            return HttpResponse.jsonVal(er, 400);
        }
        synchronized (g_db_mutex) {
            deleteHalProfileCartridgeRow(g_db, profId);
        }
        if (g_hal_io_mode == profId) {
            string[] delDiag;
            deinitializeHalBoard(delDiag);
            synchronized (g_db_mutex) {
                setSysKv(g_db, "hal_target_profile", "NONE");
                setSysKv(g_db, "hal_initialized", "0");
                execSql(g_db, format("INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES ('sys_hal_profile', 'str', 'NONE', 1, 'Active Host Hardware Target Profile (Read-Only Appliance Constant)', %s, 'NONE', 0, 'GENERAL') ON CONFLICT(family, name) DO UPDATE SET value_str='NONE', initial_value='NONE', updated_at=excluded.updated_at;",
                    sqlQuote(nowTimeStr())));
                execSql(g_db, "DELETE FROM hal_io_points;");
            }
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["profiles"] = buildHalProfilesArrayJson();
        r["active_profile"] = JSONValue(g_hal_io_mode);
        r["sys_hal_profile"] = JSONValue(g_hal_io_mode);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/io/pin_mode" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string ch = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        string pm = jStr(p, "pin_mode", "DigitalOut");
        HalIoPoint savedPt;
        bool hasPt = false;
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].point == ch) {
                    setAd5593PinModeOnPoint(g_io_points[i], pm);
                    savedPt = g_io_points[i];
                    hasPt = true;
                    break;
                }
            }
        }
        if (hasPt) {
            synchronized (g_db_mutex) {
                saveHalIoPointRow(g_db, savedPt);
            }
        }
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/ad5593/config" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string bus = jStr(p, "i2c_bus", g_ad5593r.i2c_bus);
        bool g2x = jBool(p, "gain_2x", g_ad5593r.gain_2x);
        initAd5593rHardware(bus, g2x);
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["ad5593r"] = buildAd5593StatusJson();
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/beckhoff/scan" && req.method == "POST") {
        synchronized (g_hal_mutex) {
            discoverBeckhoffSideRail(true);
        }
        rebuildFastHalMirrorTable();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["beckhoff"] = buildBeckhoffStatusJson();
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/beckhoff/lcd" && req.method == "POST") {
        auto p = parseBodyJson(req);
        bool doReset = jBool(p, "reset", jBool(p, "reset_auto", false));
        synchronized (g_hal_mutex) {
            if (doReset) {
                mech_hal_beckhoff_lcd_reset();
            } else {
                string l1 = jStr(p, "line1", "");
                string l2 = jStr(p, "line2", "");
                if ("backlight" in p) {
                    g_beckhoff.lcd_backlight = jBool(p, "backlight", true);
                }
                mech_hal_beckhoff_lcd(l1.toStringz(), l2.toStringz());
            }
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["beckhoff"] = buildBeckhoffStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/beckhoff/nav" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string key = jStr(p, "key", jStr(p, "direction", "NONE")).strip().toUpper();
        synchronized (g_hal_mutex) {
            beckhoffSetNavKey(key.toStringz());
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["nav_key"] = JSONValue(fromStringz(mech_hal_beckhoff_nav_key()).idup);
        r["beckhoff"] = buildBeckhoffStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/rpi/pin" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if ("pwm_channel" in p || "duty_pct" in p) {
            int pwmCh = cast(int)jLong(p, "pwm_channel", jLong(p, "channel", 0));
            double duty = jDouble(p, "duty_pct", jDouble(p, "duty", 0.0));
            mech_hal_rpi_pwm(pwmCh, duty);
            rebuildCachedStateAndTelemetry();
            JSONValue r = parseJSON("{}");
            r["ok"] = JSONValue(true);
            r["rpi"] = buildRpiStatusJson();
            r["hal_io"] = buildHalIoJson();
            return HttpResponse.jsonVal(r);
        }
        int bcmPin = cast(int)jLong(p, "bcm_pin", jLong(p, "bcm", -1));
        int physPin = cast(int)jLong(p, "phys_pin", jLong(p, "pin", -1));
        string newMode = jStr(p, "mode", jStr(p, "pin_mode", ""));
        bool hasState = ("state" in p) || ("value" in p);
        int reqState = cast(int)jLong(p, "state", jLong(p, "value", 0));
        bool toggleSt = jBool(p, "toggle", !hasState && newMode.strip().length == 0);
        JSONValue r = setRpiPinFromApi(bcmPin, physPin, newMode, reqState, hasState, toggleSt);
        rebuildCachedStateAndTelemetry();
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/force_safe_state" && req.method == "POST") {
        forceSafeState();
        HalIoPoint[] ioSnap;
        synchronized (g_hal_mutex) {
            ioSnap = g_io_points.dup;
        }
        synchronized (g_db_mutex) {
            foreach (ref pt; ioSnap) {
                saveHalIoPointRow(g_db, pt);
            }
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/port_config" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "port_id").strip();
        if (pid.length == 0) return HttpResponse.json(`{"ok":false,"error":"port_id required"}`, 400);
        HalPortConfig pc;
        pc.port_id = pid;
        pc.port_type = jStr(p, "port_type", "ETHERNET_NIC");
        pc.role = jStr(p, "role", "WAN_DHCP");
        pc.logical_alias = jStr(p, "logical_alias", "eth0");
        pc.ipv4_cidr = jStr(p, "ipv4_cidr", "");
        pc.gateway = jStr(p, "gateway", "");
        pc.dns = jStr(p, "dns", "");
        pc.can_backend = jStr(p, "can_backend", "SOCKETCAN");
        pc.can_bitrate = cast(int)jLong(p, "can_bitrate", 250000);
        pc.can_restart_ms = cast(int)jLong(p, "can_restart_ms", 100);
        pc.serial_mode = jStr(p, "serial_mode", "RS-232");
        pc.baud_rate = cast(int)jLong(p, "baud_rate", 115200);
        pc.enabled = jBool(p, "enabled", true);
        pc.updated_at = nowTimeStr();

        synchronized (g_hal_mutex) {
            bool found = false;
            for (size_t i = 0; i < g_port_configs.length; i++) {
                if (g_port_configs[i].port_id == pid) {
                    g_port_configs[i] = pc;
                    found = true;
                    break;
                }
            }
            if (!found) g_port_configs ~= pc;
            if (pc.port_type == "SERIAL_UART") {
                for (int si = 0; si < 4; si++) {
                    if (g_serial_ports[si].dev_path == pid || g_serial_ports[si].logical_alias == pc.logical_alias) {
                        g_serial_ports[si].electrical_mode = pc.serial_mode;
                        g_serial_ports[si].baud = pc.baud_rate;
                        g_serial_ports[si].logical_alias = pc.logical_alias;
                        mech_serial_begin(si, pc.baud_rate, pid.toStringz());
                    }
                }
            }
        }
        synchronized (g_db_mutex) {
            saveHalPortConfigRow(g_db, pc);
        }
        invalidatePhysicalNicsCache();
        JSONValue hw = scanLiveLinuxHardware(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["system_hw"] = hw;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hal/can_control" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string iface = jStr(p, "iface", "can0");
        string bk = jStr(p, "backend", g_can_backend);
        int br = cast(int)jLong(p, "bitrate", g_can_bitrate);
        int rms = cast(int)jLong(p, "restart_ms", g_can_restart_ms);
        string act = jStr(p, "action", "up");
        JSONValue res = controlOrConfigureCanBus(iface, bk, br, rms, act);
        scanLiveLinuxHardware(true);
        rebuildCachedStateAndTelemetry();
        return HttpResponse.jsonVal(res);
    }

    if (req.path == "/api/hal/io/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string ch = jStr(p, "point", jStr(p, "channel")).strip().toUpper();
        synchronized (g_hal_mutex) {
            HalIoPoint[] kept;
            foreach (pt; g_io_points) if (pt.point != ch) kept ~= pt;
            g_io_points = kept;
        }
        execActiveSql(format("DELETE FROM hal_io_points WHERE point=%s;", sqlQuote(ch)));
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hal_io"] = buildHalIoJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/allocation/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rtype = jStr(p, "resource_type", "GPIO_PIN").strip();
        string ident = jStr(p, "identifier").strip();
        string role = jStr(p, "assigned_role").strip();
        string notes = jStr(p, "notes").strip();
        if (ident.length > 0) {
            execActiveSql(format(
                "INSERT OR REPLACE INTO sys_allocations (resource_type, identifier, assigned_role, notes) VALUES (%s, %s, %s, %s);",
                sqlQuote(rtype), sqlQuote(ident), sqlQuote(role), sqlQuote(notes)
            ));
            hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
            rebuildCachedStateAndTelemetry();
        }
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/allocation/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        long aid = jLong(p, "id", 0);
        execActiveSql(format("DELETE FROM sys_allocations WHERE id=%d;", aid));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/hal/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        HalPrimitive hp;
        hp.name = jStr(p, "name").strip();
        hp.lang = jStr(p, "lang", "DLANG").toUpper();
        if (hp.lang != "CPP") hp.lang = "DLANG";
        hp.hw_target = jStr(p, "hw_target", "KARBON_300");
        hp.signature = jStr(p, "signature", "()");
        hp.code = jStr(p, "code");
        hp.description = jStr(p, "description");
        auto compRes = compileHalPrimitiveSo(hp);
        synchronized (g_hal_mutex) {
            bool found = false;
            for (size_t i = 0; i < g_hal_primitives.length; i++) {
                if (g_hal_primitives[i].name == hp.name) {
                    if (g_hal_primitives[i].dl_handle !is null && g_hal_primitives[i].dl_handle !is hp.dl_handle) {
                        retireDlHandle(g_hal_primitives[i].dl_handle, g_hal_primitives[i].so_path);
                    }
                    g_hal_primitives[i] = hp;
                    found = true;
                    break;
                }
            }
            if (!found) g_hal_primitives ~= hp;
        }
        synchronized (g_db_mutex) {
            saveHalPrimitiveRow(g_db, hp);
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.jsonVal(compRes);
    }

    if ((req.path == "/api/hal/test" || req.path == "/api/hal/compile_so") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string hname = jStr(p, "name").strip();
        JSONValue res = parseJSON(`{"ok":false,"error":"HAL primitive not found"}`);
        HalPrimitive savedHp;
        bool hasHp = false;
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_hal_primitives.length; i++) {
                if (g_hal_primitives[i].name == hname) {
                    if ("code" in p) g_hal_primitives[i].code = jStr(p, "code");
                    if ("lang" in p) g_hal_primitives[i].lang = jStr(p, "lang");
                    savedHp = g_hal_primitives[i];
                    savedHp.dl_handle = null;
                    hasHp = true;
                    break;
                }
            }
        }
        if (hasHp) {
            // F-18: Invoke ldc2 compilation OUTSIDE g_hal_mutex so cyclic backplane scans never block
            res = compileHalPrimitiveSo(savedHp);
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_hal_primitives.length; i++) {
                    if (g_hal_primitives[i].name == hname) {
                        if (g_hal_primitives[i].dl_handle !is null && g_hal_primitives[i].dl_handle !is savedHp.dl_handle) {
                            retireDlHandle(g_hal_primitives[i].dl_handle, g_hal_primitives[i].so_path);
                        }
                        g_hal_primitives[i] = savedHp;
                        break;
                    }
                }
            }
            synchronized (g_db_mutex) {
                saveHalPrimitiveRow(g_db, savedHp);
            }
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.jsonVal(res);
    }

    if (req.path == "/api/hal/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string hname = jStr(p, "name").strip();
        synchronized (g_hal_mutex) {
            HalPrimitive[] kept;
            foreach (hp; g_hal_primitives) {
                if (hp.name != hname) {
                    kept ~= hp;
                } else if (hp.dl_handle !is null) {
                    retireDlHandle(hp.dl_handle, hp.so_path);
                }
            }
            g_hal_primitives = kept;
        }
        execActiveSql(format("DELETE FROM hal_primitives WHERE name=%s;", sqlQuote(hname)));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }


    if ((req.path == "/api/hal/nic_roles" || req.path == "/api/network/nic_roles" || req.path == "/api/fleet/nic_roles") &&
        (req.method == "GET" || req.method == "HEAD")) {
        auto nics = enumeratePhysicalNicsJson(true);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["nic_roles"] = nics;
        r["physical_nics"] = nics;
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/network/nic_roles" || req.path == "/api/network/interfaces/configure" ||
         req.path == "/api/network/wg_mode" || req.path == "/api/fleet/nic_roles" ||
         req.path == "/api/hal/nic_roles" || req.path == "/api/fleet/wg_mode" ||
         req.path == "/api/hal/wg_mode") && req.method == "POST") {
        import core.sys.posix.unistd : geteuid;
        import hal.hal_mech_mini : refreshMechMiniDedicatedNics, triggerMechMiniDiscoveryProbe;

        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        auto p = parseBodyJson(req);

        struct PendingNicRole {
            string ifname;
            string role;
            string cidr;
        }
        PendingNicRole[] pendingUpdates;

        if ("setup_fieldbus_iface" in p && p["setup_fieldbus_iface"].type == JSONType.string) {
            string fbIf = p["setup_fieldbus_iface"].str.strip();
            string fbCidr = jStr(p, "setup_fieldbus_cidr", "192.168.77.1/24").strip();
            pendingUpdates ~= PendingNicRole(fbIf, "DEDICATED_LOCAL_IO", fbCidr);
        } else if (("ifname" in p || "interface" in p || "name" in p || "iface" in p) && "role" in p) {
            string singleIf = jStr(p, "ifname", jStr(p, "interface", jStr(p, "name", jStr(p, "iface")))).strip();
            string singleRole = normalizeNicPortRole(jStr(p, "role", "UNASSIGNED"));
            string singleCidr = jStr(p, "ipv4_cidr", jStr(p, "cidr", "")).strip();
            if (singleIf.length > 0) {
                pendingUpdates ~= PendingNicRole(singleIf, singleRole, singleCidr);
            }
        } else if (("nic_roles" in p && p["nic_roles"].type == JSONType.object) ||
                   ("roles" in p && p["roles"].type == JSONType.object)) {
            auto srcObj = ("nic_roles" in p && p["nic_roles"].type == JSONType.object) ? p["nic_roles"] : p["roles"];
            foreach (ifk, rv; srcObj.object) {
                string cleanIf = ifk.strip();
                if (cleanIf.length == 0) continue;
                if (rv.type == JSONType.string) {
                    pendingUpdates ~= PendingNicRole(cleanIf, normalizeNicPortRole(rv.str), "");
                } else if (rv.type == JSONType.object) {
                    pendingUpdates ~= PendingNicRole(
                        cleanIf,
                        normalizeNicPortRole(jStr(rv, "role", "UNASSIGNED")),
                        jStr(rv, "ipv4_cidr", jStr(rv, "cidr", "")).strip()
                    );
                }
            }
        }

        bool osApplied = true;
        string osOutput = "";
        bool touchedDedicatedIo = false;

        if (pendingUpdates.length > 0) {
            // Order UNASSIGNED teardowns BEFORE DEDICATED_LOCAL_IO / MACHINE_LAN assignments so freed subnets (.77.1/24) are immediately reusable
            sort!((a, b) => (a.role == "UNASSIGNED" ? 0 : 1) < (b.role == "UNASSIGNED" ? 0 : 1))(pendingUpdates);

            auto curNics = enumeratePhysicalNicsJson(true);
            bool[string] lockedMap;
            if (curNics.type == JSONType.array) {
                foreach (n; curNics.array) {
                    if (n.type != JSONType.object) continue;
                    string nm = jStr(n, "ifname", jStr(n, "name")).strip();
                    if (nm.length == 0) continue;
                    lockedMap[nm] = jBool(n, "locked", false);
                }
            }

            // Pre-validate all requested interfaces & anti-lockout before mutating OS state
            foreach (ref u; pendingUpdates) {
                if (!isPhysicalWiredEthernetNic(u.ifname)) {
                    return HttpResponse.json(format(`{"ok":false,"error":"Invalid or virtual/wireless interface '%s' (physical wired Ethernet NIC required)"}`, u.ifname), 400);
                }
                if (lockedMap.get(u.ifname, false) && u.role != "WAN_UPLINK") {
                    return HttpResponse.json(format(`{"ok":false,"error":"Anti-Lockout Guard: Interface %s carries the active WAN / management uplink and is locked to WAN_UPLINK."}`, u.ifname), 400);
                }
            }

            // Authoritatively apply & verify each role on the OS via applyNicRole()
            foreach (ref u; pendingUpdates) {
                string appliedCidr = "";
                string stepOut     = "";
                string errMsg      = "";
                if (!applyNicRole(g_db, g_db_mutex, WORKSPACE_ROOT, u.ifname, u.role, u.cidr, appliedCidr, stepOut, errMsg)) {
                    invalidatePhysicalNicsCache();
                    refreshFieldIoRawIfIndicesCache();
                    refreshMechMiniDedicatedNics();
                    scanLiveLinuxHardware(true);
                    rebuildCachedStateAndTelemetry();

                    JSONValue errJ = parseJSON("{}");
                    errJ["ok"]            = JSONValue(false);
                    errJ["os_applied"]    = JSONValue(false);
                    errJ["error"]         = JSONValue(errMsg.length ? errMsg : ("Failed to apply role on " ~ u.ifname));
                    if (stepOut.length > 0) errJ["output"] = JSONValue(stepOut);
                    errJ["nic_roles"]     = enumeratePhysicalNicsJson(true);
                    errJ["physical_nics"] = errJ["nic_roles"];
                    return HttpResponse.jsonVal(errJ, 400);
                }
                u.cidr = appliedCidr;
                if (stepOut.length > 0) {
                    osOutput = osOutput.length > 0 ? (osOutput ~ "\n" ~ stepOut) : stepOut;
                }
                if (u.role == "DEDICATED_LOCAL_IO") touchedDedicatedIo = true;
            }

            invalidatePhysicalNicsCache();
            refreshFieldIoRawIfIndicesCache();
            refreshMechMiniDedicatedNics();
            if (touchedDedicatedIo) {
                triggerMechMiniDiscoveryProbe(false);
            }
            scanLiveLinuxHardware(true);
        }

        if ("wg_enabled" in p || "enabled" in p || "mode" in p || "wg_mode" in p) {
            bool nextWg = g_wg_enabled;
            if ("wg_enabled" in p) nextWg = jBool(p, "wg_enabled", g_wg_enabled);
            else if ("enabled" in p) nextWg = jBool(p, "enabled", g_wg_enabled);
            else if ("mode" in p || "wg_mode" in p) {
                string m = jStr(p, "mode", jStr(p, "wg_mode")).strip().toUpper();
                nextWg = (m != "BENCH_BYPASS" && m != "FALSE" && m != "0");
            }
            g_wg_enabled = nextWg;
            synchronized (g_db_mutex) {
                if (g_db !is null) setSysKv(g_db, "wg_enabled", g_wg_enabled ? "true" : "false");
            }
        }
        if ("wg_ip" in p) {
            string newWgIp = jStr(p, "wg_ip").strip();
            g_wg_ip = newWgIp;
            synchronized (g_db_mutex) {
                if (g_db !is null) setSysKv(g_db, "wg_ip", g_wg_ip);
            }
        }
        string wgDiag = "";
        bool wgOk = true;
        if ("wg_enabled" in p || "enabled" in p || "mode" in p || "wg_mode" in p || "wg_ip" in p) {
            wgOk = applyWireGuardMeshConfig(wgDiag);
            rpcClearAllPeerBackoffs();
        }
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["os_applied"] = JSONValue(osApplied);
        if (osOutput.length > 0) r["output"] = JSONValue(osOutput);
        r["wg_enabled"] = JSONValue(g_wg_enabled);
        r["wg_ip"] = JSONValue(g_wg_ip);
        r["wg_public_key"] = JSONValue(g_wg_public_key);
        r["wg_ok"] = JSONValue(wgOk);
        r["wg_status"] = JSONValue(wgDiag);
        r["nic_roles"] = enumeratePhysicalNicsJson(true);
        r["physical_nics"] = r["nic_roles"];
        return HttpResponse.jsonVal(r);
    }


    if (req.path == "/api/devices/hardware_matrix" || req.path == "/api/devices/scan_hardware" || req.path == "/api/hal/scan_hardware") {
        JSONValue hw = scanLiveLinuxHardware(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["system_hw"] = hw;
        return HttpResponse.jsonVal(r);
    }


    // Fleet RPC routes
    if ((req.path == "/api/rpc/gvl" || req.path == "/api/rpc/gvl/get" || req.path == "/api/rpc/gvl/set" ||
         req.path == "/api/fleet/rpc/gvl" || req.path == "/api/fleet/rpc/gvl/get" || req.path == "/api/fleet/rpc/gvl/set") && (req.method == "POST" || req.method == "GET")) {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetRpcRequest(req, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }

        auto p = req.method == "POST" ? parseBodyJson(req) : parseJSON("{}");
        bool hasValField = ("value" in p) !is null || ("val" in p) !is null || ("value" in req.queryParams) !is null || ("val" in req.queryParams) !is null;
        string defaultAct = req.path.endsWith("/set") ? "set" : (req.path.endsWith("/get") ? "get" : ((req.method == "POST" && hasValField) ? "set" : "get"));
        string act = jStr(p, "action", ("action" in req.queryParams) ? req.queryParams["action"] : defaultAct).toLower();
        string gname = jStr(p, "name", jStr(p, "global", jStr(p, "key", ("name" in req.queryParams) ? req.queryParams["name"] : ""))).strip();

        // If GET /api/rpc/gvl (with no name) or action == "list": return only unlocked globals (read_only or read_write)
        if (act == "list" || (req.method == "GET" && gname.length == 0)) {
            JSONValue[] unlockedArr;
            if (g_mech_shm !is null) {
                synchronized (g_gvl_mutex) {
                    auto rwm = ensureGlobalMetaRwMutex();
                    if (rwm !is null) rwm.reader.lock();
                    scope(exit) if (rwm !is null) rwm.reader.unlock();
                    uint count = g_mech_shm.header.num_globals;
                    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                    char[240] sbuf;
                    for (uint i = 0; i < count; i++) {
                        if (g_global_meta[i].name.length == 0) continue;
                        string acc = normalizeAccessScope(g_global_meta[i].access_scope);
                        if (acc == "private") continue;
                        shmReadSlotStr(&g_mech_shm.globals[i], sbuf.ptr, sbuf.sizeof);
                        JSONValue gi = parseJSON("{}");
                        gi["name"] = JSONValue(g_global_meta[i].name);
                        gi["family"] = JSONValue(normalizeFamilyStr(g_global_meta[i].family));
                        gi["var_type"] = JSONValue(g_global_meta[i].var_type_str);
                        gi["value"] = JSONValue(fromStringz(sbuf.ptr).idup);
                        gi["access_scope"] = JSONValue(acc);
                        unlockedArr ~= gi;
                    }
                }
            }
            JSONValue lr = parseJSON("{}");
            lr["ok"] = JSONValue(true);
            lr["globals"] = JSONValue(unlockedArr);
            return HttpResponse.jsonVal(lr);
        }

        string famName;
        string varName;
        splitGlobalPath(gname, famName, varName);
        int idx = famName.length ? getGlobalSlotIndexStrict(famName, varName) : getGlobalSlotIndex(varName);
        if (idx < 0) idx = getGlobalSlotIndex(gname);

        if (act == "set" || act == "write" || req.path.endsWith("/set")) {
            if (req.method != "POST") {
                return HttpResponse.json(`{"ok":false,"error_code":"METHOD_NOT_ALLOWED","error":"POST required for GVL set/write"}`, 405);
            }
            if (idx < 0) {
                return HttpResponse.json(format(`{"ok":false,"error":"Global variable '%s' does not exist or is not unlocked for External Read/Write in Inspector"}`, gname), 403);
            }
            string acc = normalizeAccessScope(getGlobalMetaSnapshot(idx).access_scope);
            if (acc != "read_write") {
                JSONValue rej = parseJSON("{}");
                rej["ok"] = JSONValue(false);
                rej["error"] = JSONValue("Global variable is not unlocked for External Read/Write in Inspector");
                rej["name"] = JSONValue(varName.length ? varName : gname);
                rej["access_scope"] = JSONValue(acc);
                return HttpResponse.jsonVal(rej, 403);
            }
            string valStr = jStr(p, "value", jStr(p, "val", ("value" in req.queryParams) ? req.queryParams["value"] : (("val" in req.queryParams) ? req.queryParams["val"] : "")));
            setGlobalValueFromString(gname, valStr);
            invalidateCachedStateAndTelemetry();
        } else {
            if (idx < 0) {
                JSONValue nf = parseJSON("{}");
                nf["ok"] = JSONValue(false);
                nf["error"] = JSONValue("Unknown global: " ~ gname);
                nf["name"] = JSONValue(varName.length ? varName : gname);
                return HttpResponse.jsonVal(nf, 404);
            }
            string acc = normalizeAccessScope(getGlobalMetaSnapshot(idx).access_scope);
            if (acc == "private") {
                JSONValue rej = parseJSON("{}");
                rej["ok"] = JSONValue(false);
                rej["error"] = JSONValue("Global variable is locked to Local Private access in Inspector");
                rej["name"] = JSONValue(varName.length ? varName : gname);
                rej["access_scope"] = JSONValue("private");
                return HttpResponse.jsonVal(rej, 403);
            }
        }

        string val = "";
        if (idx >= 0 && g_mech_shm !is null) {
            char[240] sbuf;
            shmReadSlotStr(&g_mech_shm.globals[idx], sbuf.ptr, sbuf.sizeof);
            val = fromStringz(sbuf.ptr).idup;
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(idx >= 0);
        r["name"] = JSONValue(varName.length ? varName : gname);
        if (idx >= 0 && idx < cast(int)g_global_meta.length) {
            auto rpcMeta = getGlobalMetaSnapshot(idx);
            r["family"] = JSONValue(rpcMeta.family);
            r["var_type"] = JSONValue(rpcMeta.var_type_str);
            r["access_scope"] = JSONValue(normalizeAccessScope(rpcMeta.access_scope));
        }
        r["value"] = JSONValue(val);
        r["val"] = JSONValue(val);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/rpc/call" || req.path == "/api/rpc/block" ||
         req.path == "/api/fleet/rpc/call" || req.path == "/api/fleet/rpc/block") && req.method == "POST") {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetRpcRequest(req, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }

        auto p = parseBodyJson(req);
        string bname = jStr(p, "block", jStr(p, "block_name", jStr(p, "name"))).strip();
        string targs = jStr(p, "test_args", jStr(p, "args"));
        int incomingDepth = cast(int)jLong(p, "rpc_depth", 0);
        if (incomingDepth > 1) {
            return HttpResponse.json(`{"ok":true,"output":"RPC_RECURSION_GUARD","status":"OK"}`);
        }

        bool foundBlk = false;
        bool remoteAllowed = false;
        synchronized (g_block_mutex) {
            foreach (ref b; g_blocks) {
                if (b.name.toLower() == bname.toLower()) {
                    foundBlk = true;
                    remoteAllowed = b.allow_remote_rpc;
                    break;
                }
            }
        }
        if (!foundBlk) {
            return HttpResponse.json(format(`{"ok":false,"error":"Function Block not found: %s"}`, bname), 404);
        }
        if (!remoteAllowed) {
            return HttpResponse.json(`{"ok":false,"error":"Block is locked to Local Execution only"}`, 403);
        }

        int savedDepth = t_rpc_call_depth;
        t_rpc_call_depth = incomingDepth > 0 ? incomingDepth : 1;
        scope(exit) t_rpc_call_depth = savedDepth;
        auto res = executeBlockByName(bname, targs, null, false);
        return HttpResponse.jsonVal(res, ("ok" in res && res["ok"].type == JSONType.true_) ? 200 : 400);
    }

    if (req.path == "/api/rpc/status") {
        string authErr;
        int authCode = 401;
        bool authed = isAuthenticatedFleetRpcRequest(req, authErr, authCode);
        return HttpResponse.jsonVal(parseJSON(format(
            `{"ok":true,"hostname":%s,"runtime":"Native Dlang LDC2","plc_running":true,"authenticated":%s}`,
            JSONValue(getHostNameStr()).toString(),
            authed ? "true" : "false"
        )));
    }

    if (req.path == "/api/rpc/peer_test" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string target = jStr(p, "target", jStr(p, "peer", "127.0.0.1:12000")).strip();
        string act = jStr(p, "action", "call").strip().toLower();
        ulong t0 = monotonicNs();

        if (act == "set_global" || act == "get_global") {
            string gname = jStr(p, "name", jStr(p, "global")).strip();
            string gval = jStr(p, "value");
            JSONValue gReq = parseJSON("{}");
            gReq["action"] = JSONValue(act == "set_global" ? "set" : "get");
            gReq["name"] = JSONValue(gname);
            if (act == "set_global") gReq["value"] = JSONValue(gval);
            string respBody = performRpcHttpPost(target, "/api/rpc/gvl", gReq.toString(), RPC_CALL_IO_TIMEOUT_MS);
            double latMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
            latMs = cast(long)(latMs * 100.0 + 0.5) / 100.0;
            if (respBody.length == 0) {
                return HttpResponse.json(format(`{"ok":false,"error":"No response from peer %s","latency_ms":%g}`, target, latMs), 502);
            }
            try {
                auto rj = parseJSON(respBody);
                rj["latency_ms"] = JSONValue(latMs);
                rj["target"] = JSONValue(target);
                return HttpResponse.jsonVal(rj);
            } catch (Exception) {
                return HttpResponse.json(format(`{"ok":false,"error":"Invalid JSON from peer","raw":%s,"latency_ms":%g}`, JSONValue(respBody).toString(), latMs), 502);
            }
        }

        string bname = jStr(p, "block", "thermostat_ctrl").strip();
        string targs = jStr(p, "test_args", jStr(p, "args", ""));
        JSONValue cReq = parseJSON("{}");
        cReq["block"] = JSONValue(bname);
        cReq["test_args"] = JSONValue(targs);
        cReq["rpc_depth"] = JSONValue(1);
        string respBody = performRpcHttpPost(target, "/api/rpc/call", cReq.toString(), RPC_CALL_IO_TIMEOUT_MS);
        double latMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        latMs = cast(long)(latMs * 100.0 + 0.5) / 100.0;
        JSONValue r = parseJSON("{}");
        r["target"] = JSONValue(target);
        r["block"] = JSONValue(bname);
        r["latency_ms"] = JSONValue(latMs);
        if (respBody.length == 0) {
            r["ok"] = JSONValue(false);
            r["error"] = JSONValue("No response from peer " ~ target);
            return HttpResponse.jsonVal(r, 502);
        }
        try {
            auto rj = parseJSON(respBody);
            bool ok = ("ok" in rj && rj["ok"].type == JSONType.true_);
            r["ok"] = JSONValue(ok);
            if ("output" in rj) r["output"] = rj["output"];
            if ("error" in rj) r["error"] = rj["error"];
            return HttpResponse.jsonVal(r);
        } catch (Exception) {
            r["ok"] = JSONValue(true);
            r["output"] = JSONValue(respBody);
            return HttpResponse.jsonVal(r);
        }
    }


    matched = false;
    return HttpResponse.init;
}
