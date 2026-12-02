module net.routes_studio;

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

HttpResponse handleBlockRunRequest(ref HttpRequest req, bool isDedicatedWebPort, bool isFullStudioAdmin) {
    if (req.method != "POST") {
        return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
    }
    auto p = parseBodyJson(req);
    string bname = jStr(p, "name", jStr(p, "block")).strip().toLower().replace(" ", "_");
    string reqBlockId = jStr(p, "block_id", jStr(p, "uid")).strip();
    string prevName = jStr(p, "prev_name", jStr(p, "original_name", jStr(p, "orig_name"))).strip().toLower().replace(" ", "_");

    if (!isDedicatedWebPort && isFullStudioAdmin) {
        if (prevName.length > 0 && bname.length > 0 && prevName != bname) {
            bool didRename = false;
            LogicBlock movedBlk;
            synchronized (g_block_mutex) {
                ptrdiff_t prevIdx = -1;
                ptrdiff_t newIdx = -1;
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].name.toLower() == prevName) prevIdx = cast(ptrdiff_t)i;
                    if (g_blocks[i].name.toLower() == bname) newIdx = cast(ptrdiff_t)i;
                }
                if (prevIdx >= 0 && newIdx < 0) {
                    g_blocks[prevIdx].name = bname;
                    if (g_blocks[prevIdx].dl_handle !is null) {
                        retireDlHandle(g_blocks[prevIdx].dl_handle, g_blocks[prevIdx].so_path, g_blocks[prevIdx].active_calls);
                        g_blocks[prevIdx].dl_handle = null;
                        g_blocks[prevIdx].active_calls = null;
                    }
                    g_blocks[prevIdx].entry_fn = null;
                    g_blocks[prevIdx].so_path = "";
                    g_blocks[prevIdx].compiled_code_hash = "";
                    g_blocks[prevIdx].compiled_sig = "";
                    g_blocks[prevIdx].compiled_blob = [];
                    movedBlk = g_blocks[prevIdx];
                    didRename = true;
                    bumpScheduleGen();
                } else if (prevIdx >= 0 && newIdx >= 0) {
                    if (g_blocks[prevIdx].dl_handle !is null) {
                        retireDlHandle(g_blocks[prevIdx].dl_handle, g_blocks[prevIdx].so_path, g_blocks[prevIdx].active_calls);
                    }
                    LogicBlock[] kept;
                    for (size_t i = 0; i < g_blocks.length; i++) {
                        if (cast(ptrdiff_t)i != prevIdx) kept ~= g_blocks[i];
                    }
                    g_blocks = kept;
                    bumpScheduleGen();
                    for (size_t i = 0; i < g_blocks.length; i++) {
                        if (g_blocks[i].name.toLower() == bname) { movedBlk = g_blocks[i]; break; }
                    }
                    didRename = true;
                }
            }
            if (didRename) {
                saveBlockToDb(movedBlk, prevName);
                execActiveSql(format("DELETE FROM logic_blocks WHERE lower(name)=lower(%s) AND lower(name)!=lower(%s);", sqlQuote(prevName), sqlQuote(bname)));
                cascadeBlockRename(prevName, bname);
                syncAllTaskThreads();
            }
        }
        if (reqBlockId.length > 0) {
            synchronized (g_block_mutex) {
                bool matchedByName = false;
                string idResolvedName = "";
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].name.toLower() == bname) matchedByName = true;
                    if (g_blocks[i].block_id == reqBlockId) idResolvedName = g_blocks[i].name;
                }
                if (!matchedByName && idResolvedName.length > 0) {
                    bname = idResolvedName;
                }
            }
        }
    }

    if (bname.length == 0) {
        return HttpResponse.json(`{"ok":false,"error":"Missing block name"}`, 400);
    }

    bool forceRemoteRpc = ("remote_rpc" in p && jBool(p, "remote_rpc", false));
    if (isDedicatedWebPort || forceRemoteRpc || !isFullStudioAdmin) {
        if (!isDedicatedWebPort && !isFullStudioAdmin) {
            string authErr;
            int authCode = 403;
            if (!isAuthenticatedFleetRpcRequest(req, authErr, authCode)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        }
        bool allowed = false;
        if (isDedicatedWebPort) {
            allowed = !forceRemoteRpc && isBlockBoundInHmi(bname);
        } else {
            synchronized (g_block_mutex) {
                foreach (ref b; g_blocks) {
                    if (b.name.toLower() == bname) {
                        allowed = b.allow_remote_rpc;
                        break;
                    }
                }
            }
        }
        if (!allowed) {
            return HttpResponse.json(`{"ok":false,"error":"Block is locked to Local Execution only"}`, 403);
        }
    }

    string testArgs = jStr(p, "test_args");
    string[string] kw;
    if ("kwargs" in p && p["kwargs"].type == JSONType.object) {
        foreach (k, v; p["kwargs"].object) kw[k] = v.type == JSONType.string ? v.str : v.toString();
    }
    if ("inputs" in p && p["inputs"].type == JSONType.object) {
        foreach (k, v; p["inputs"].object) kw[k] = v.type == JSONType.string ? v.str : v.toString();
    }
    auto res = executeBlockByName(bname, testArgs, kw, false);
    invalidateCachedStateAndTelemetry();
    return HttpResponse.jsonVal(res, ("ok" in res && res["ok"].type == JSONType.true_) ? 200 : 400);
}

HttpResponse dispatchStudioRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    // Fast path for GET /api/state and GET /api/telemetry
    if (req.path == "/api/state" && req.method == "GET") {
        HttpResponse r = HttpResponse.json(getFastStateJsonString(currentUser));
        if (!isUiLoginRequired() && isLoopbackPeerIp(req.clientIp) && !isValidSessionToken(extractSessionCookie(req))) {
            r.extraHeaders["Set-Cookie"] = formatStudioSessionCookie(req, createOrGetAutoUiSession(), false);
        }
        return r;
    }
    if (req.path == "/api/telemetry" && req.method == "GET") {
        HttpResponse r = HttpResponse.json(getFastTelemetryJsonString(currentUser));
        if (!isUiLoginRequired() && isLoopbackPeerIp(req.clientIp) && !isValidSessionToken(extractSessionCookie(req))) {
            r.extraHeaders["Set-Cookie"] = formatStudioSessionCookie(req, createOrGetAutoUiSession(), false);
        }
        return r;
    }

    // Charter, License & AI Manifest
    if (req.path == "/api/charter") {
        string cp = buildPath(WORKSPACE_ROOT, "CHARTER.txt");
        if (!exists(cp)) cp = buildPath(WORKSPACE_ROOT, "archive/legacy_cleanup/CHARTER.txt");
        string txt = exists(cp) ? readText(cp) : "Mech Studio Industrial Edge Control Plane.";
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["charter"] = JSONValue(txt);
        return HttpResponse.jsonVal(r);
    }
    if (req.path == "/api/license") {
        string lp = buildPath(WORKSPACE_ROOT, "LICENSE");
        string txt = exists(lp) ? readText(lp) : "GNU General Public License v3.0 (GPLv3).";
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["license"] = JSONValue(txt);
        return HttpResponse.jsonVal(r);
    }
    if (req.path == "/api/ai/manifest") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["manifest"] = JSONValue("# MECH STUDIO NATIVE DLANG MANIFEST\nRuntime: /dev/shm/mech_gvl (LDC2 -O3 -release)");
        return HttpResponse.jsonVal(r);
    }

    // Engine & Scheduler routes
    if (req.path == "/api/scheduler/toggle" || req.path == "/api/engine/toggle") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        auto p = parseBodyJson(req);
        bool nextCyclic = !g_cyclic_enabled;
        if ("cyclic_enabled" in p) {
            nextCyclic = jBool(p, "cyclic_enabled", nextCyclic);
        } else if ("running" in p) {
            nextCyclic = jBool(p, "running", nextCyclic);
        } else if ("enabled" in p) {
            nextCyclic = jBool(p, "enabled", nextCyclic);
        }
        bool nextSafeMode = g_safe_mode;
        if ("safe_mode" in p) {
            nextSafeMode = jBool(p, "safe_mode", nextSafeMode);
        } else if (nextCyclic) {
            nextSafeMode = false;
        }
        string rejCode, rejReason;
        if (!trySetPlcCyclicState(nextCyclic, nextSafeMode, rejCode, rejReason, nextSafeMode ? "SCHEDULER_SAFE_MODE" : "SCHEDULER_PAUSE")) {
            rebuildCachedStateAndTelemetry();
            JSONValue rej = parseJSON("{}");
            rej["ok"] = JSONValue(false);
            rej["error_code"] = JSONValue(rejCode);
            rej["error"] = JSONValue(rejReason);
            rej["cyclic_enabled"] = JSONValue(g_cyclic_enabled);
            rej["plc_running"] = JSONValue(g_cyclic_enabled && !g_safe_mode);
            rej["safe_mode"] = JSONValue(g_safe_mode);
            return HttpResponse.jsonVal(rej, 409);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cyclic_enabled"] = JSONValue(g_cyclic_enabled);
        r["plc_running"] = JSONValue(g_cyclic_enabled && !g_safe_mode);
        r["safe_mode"] = JSONValue(g_safe_mode);
        r["safe_outputs_on_pause"] = JSONValue(g_safe_outputs_on_pause);
        return HttpResponse.jsonVal(r);
    }
    if (req.path == "/api/system/restart") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        flushDirtyDataFramesShmSnapshot();
        flushDirtyRuntimeToSqlite();
        syncAllTaskThreads();
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }
    if (req.path == "/api/logs/clear") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        synchronized (g_gvl_mutex) { g_logs = []; }
        execActiveSql("DELETE FROM execution_logs;");
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // Function Block & Family routes
    if ((req.path == "/api/block/save" || req.path == "/api/blocks/save") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string bname = jStr(p, "name").strip().toLower().replace(" ", "_");
        if (bname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Block name is required"}`, 400);
        string reqBlockId = jStr(p, "block_id", jStr(p, "uid")).strip();
        string prevName = jStr(p, "prev_name", jStr(p, "original_name", jStr(p, "orig_name"))).strip().toLower().replace(" ", "_");
        string bt = normalizeBlockType(jStr(p, "block_type", "DLANG"));
        if (bt == "DLANG" || bt == "DLANG_HEADER" || bt == "CPP" || bt == "CPP_HEADER" || bt == "SHELL") {
            if (studioRoleRank(jStr(currentUser, "role", "NONE")) < ROLE_ADMIN) {
                return HttpResponse.json(`{"ok":false,"error":"Saving native D/C++/Shell code blocks requires ADMIN role"}`, 403);
            }
        }
        if (bt == "DLANG" || bt == "DLANG_HEADER" || bt == "CPP" || bt == "CPP_HEADER") {
            string lockCode, lockErr;
            if (!canCompileOrLoadNativeSo(lockCode, lockErr)) {
                JSONValue rej = parseJSON("{}");
                rej["ok"] = JSONValue(false);
                rej["error_code"] = JSONValue(lockCode);
                rej["error"] = JSONValue(lockErr);
                return HttpResponse.jsonVal(rej, 409);
            }
        }

        LogicBlock blk;
        bool existedBefore = false;
        string oldName = "";
        synchronized (g_block_mutex) {
            ptrdiff_t foundIdx = -1;
            if (reqBlockId.length > 0) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].block_id == reqBlockId) {
                        foundIdx = cast(ptrdiff_t)i;
                        break;
                    }
                }
            }
            if (foundIdx < 0 && prevName.length > 0) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].name.toLower() == prevName) {
                        foundIdx = cast(ptrdiff_t)i;
                        break;
                    }
                }
            }
            if (foundIdx < 0) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].name.toLower() == bname) {
                        foundIdx = cast(ptrdiff_t)i;
                        break;
                    }
                }
            }
            if (foundIdx >= 0) {
                blk = g_blocks[foundIdx];
                existedBefore = true;
                oldName = blk.name;
            }
        }
        if (prevName.length > 0 && prevName != bname && oldName.toLower() == bname) {
            oldName = prevName;
        }
        if (blk.block_id.strip().length == 0) {
            blk.block_id = reqBlockId.length > 0 ? reqBlockId : generateBlockId();
        }
        bool isRenamed = (oldName.length > 0 && oldName.toLower() != bname.toLower())
            || (prevName.length > 0 && prevName != bname);
        if (isRenamed) {
            if (blk.dl_handle !is null) {
                retireDlHandle(blk.dl_handle, blk.so_path, blk.active_calls);
                blk.dl_handle = null;
                blk.active_calls = null;
            }
            blk.entry_fn = null;
            blk.so_path = "";
            blk.compiled_code_hash = "";
            blk.compiled_sig = "";
            blk.compiled_blob = [];
        }
        string prevCode = blk.code;
        string prevSpec = blk.params_spec;
        string prevPJson = blk.params_json;
        string prevBt = normalizeBlockType(blk.block_type);
        bool prevEnabled = blk.enabled;
        string prevBobExp = normalizeBlockBobExposure(blk.bob_exposure);
        int prevBobTier = clampBlockBobMinTier(blk.bob_min_tier);
        bool prevBobCfm = blk.bob_require_confirm;
        string prevBobAlias = blk.bob_spoken_alias;
        string prevExecCls = normalizeBlockExecutionClass(blk.execution_class);

        blk.name = bname;
        blk.block_type = bt;
        blk.family = jStr(p, "family", blk.family.length ? blk.family : "GENERAL").toUpper();
        blk.category = blk.family;
        blk.parent_block = jStr(p, "parent_block", blk.parent_block);
        blk.params_spec = jStr(p, "params_spec", jStr(p, "params", blk.params_spec));
        blk.params = blk.params_spec;
        if ("params_json" in p) {
            blk.params_json = p["params_json"].type == JSONType.string ? p["params_json"].str : p["params_json"].toString();
        } else if (blk.params_json.length == 0) {
            blk.params_json = "[]";
        }
        blk.task_name = jStr(p, "task_name", blk.task_name.length ? blk.task_name : "NONE").toUpper();
        blk.task_order = cast(int)jLong(p, "task_order", blk.task_order > 0 ? blk.task_order : 10);
        blk.trigger_mode = jStr(p, "trigger_mode", "PERIODIC");
        blk.enabled = jBool(p, "enabled", true);
        if ("allow_remote_rpc" in p) {
            blk.allow_remote_rpc = jBool(p, "allow_remote_rpc", blk.allow_remote_rpc);
        }
        if ("bob_exposure" in p) {
            blk.bob_exposure = normalizeBlockBobExposure(jStr(p, "bob_exposure", prevBobExp));
        } else {
            blk.bob_exposure = existedBefore ? prevBobExp : "EXCLUDED";
        }
        if ("bob_min_tier" in p) {
            blk.bob_min_tier = clampBlockBobMinTier(cast(int)jLong(p, "bob_min_tier", prevBobTier));
        } else {
            blk.bob_min_tier = existedBefore ? prevBobTier : 1;
        }
        if ("bob_require_confirm" in p) {
            blk.bob_require_confirm = jBool(p, "bob_require_confirm", prevBobCfm);
        } else {
            blk.bob_require_confirm = existedBefore ? prevBobCfm : false;
        }
        if ("bob_spoken_alias" in p) {
            blk.bob_spoken_alias = jStr(p, "bob_spoken_alias").strip();
        } else {
            blk.bob_spoken_alias = existedBefore ? prevBobAlias : "";
        }
        if ("execution_class" in p) {
            blk.execution_class = normalizeBlockExecutionClass(jStr(p, "execution_class", prevExecCls));
        } else {
            blk.execution_class = existedBefore ? prevExecCls : (bt == "HOST_ACTION" ? "HOST_ACTION" : "MACHINE_ACTUATION");
        }
        blk.description = jStr(p, "description", blk.description);
        blk.code = jStr(p, "code", blk.code);
        blk.faulted = false;
        blk.last_error = "";
        if (!existedBefore || isRenamed || blk.code.strip() != prevCode.strip() || blk.params_spec.strip() != prevSpec.strip() || blk.params_json.strip() != prevPJson.strip() || bt != prevBt) {
            blk.current_rev++;
        }

        // If this is a shared header block, update g_blocks first so emitSharedHeaderFiles writes it
        if (bt == "DLANG_HEADER" || bt == "CPP_HEADER") {
            synchronized (g_block_mutex) {
                LogicBlock[] nextBlocks;
                bool placed = false;
                for (size_t i = 0; i < g_blocks.length; i++) {
                    bool match = (blk.block_id.length > 0 && g_blocks[i].block_id == blk.block_id)
                        || (oldName.length > 0 && g_blocks[i].name.toLower() == oldName.toLower())
                        || (prevName.length > 0 && g_blocks[i].name.toLower() == prevName)
                        || (g_blocks[i].name.toLower() == bname);
                    if (match) {
                        if (g_blocks[i].dl_handle !is null && g_blocks[i].dl_handle !is blk.dl_handle) {
                            retireDlHandle(g_blocks[i].dl_handle, g_blocks[i].so_path, g_blocks[i].active_calls);
                        }
                        if (!placed) {
                            nextBlocks ~= blk;
                            placed = true;
                        }
                    } else {
                        nextBlocks ~= g_blocks[i];
                    }
                }
                if (!placed) nextBlocks ~= blk;
                g_blocks = nextBlocks;
                emitSharedHeaderFiles();
            }
        }

        string compErr;
        bool compOk = compileNativeBlock(blk, compErr, true);
        synchronized (g_block_mutex) {
            LogicBlock[] nextBlocks;
            bool placed = false;
            for (size_t i = 0; i < g_blocks.length; i++) {
                bool match = (blk.block_id.length > 0 && g_blocks[i].block_id == blk.block_id)
                    || (oldName.length > 0 && g_blocks[i].name.toLower() == oldName.toLower())
                    || (prevName.length > 0 && g_blocks[i].name.toLower() == prevName)
                    || (g_blocks[i].name.toLower() == bname);
                if (match) {
                    if (g_blocks[i].dl_handle !is null && g_blocks[i].dl_handle !is blk.dl_handle) {
                        retireDlHandle(g_blocks[i].dl_handle, g_blocks[i].so_path, g_blocks[i].active_calls);
                    }
                    if (!placed) {
                        nextBlocks ~= blk;
                        placed = true;
                    }
                } else {
                    nextBlocks ~= g_blocks[i];
                }
            }
            if (!placed) nextBlocks ~= blk;
            g_blocks = nextBlocks;
            bumpScheduleGen();
            if (blk.family != "GENERAL" && blk.family.length > 0) {
                bool famFound = false;
                foreach (ref f; g_families) {
                    if (f.name.toUpper() == blk.family) { famFound = true; break; }
                }
                if (!famFound) {
                    g_families ~= FamilyDef(blk.family, "");
                }
            }
        }
        if (blk.family != "GENERAL" && blk.family.length > 0) {
            execActiveSql(format("INSERT OR IGNORE INTO sys_families (name, description) VALUES (%s, '');", sqlQuote(blk.family)));
        }
        string dbOldName = (oldName.length > 0 && oldName.toLower() != bname) ? oldName : prevName;
        saveBlockToDb(blk, dbOldName);
        if (!existedBefore || isRenamed || blk.enabled != prevEnabled ||
            blk.bob_exposure != prevBobExp || blk.bob_min_tier != prevBobTier ||
            blk.bob_require_confirm != prevBobCfm || blk.bob_spoken_alias != prevBobAlias ||
            blk.execution_class != prevExecCls ||
            blk.params_spec.strip() != prevSpec.strip() || blk.params_json.strip() != prevPJson.strip()) {
            bumpBobManifestSchemaGenOnly();
        }
        if (isRenamed && dbOldName.length > 0 && dbOldName.toLower() != bname) {
            execActiveSql(format("DELETE FROM logic_blocks WHERE lower(name)=lower(%s) AND lower(name)!=lower(%s);", sqlQuote(dbOldName), sqlQuote(bname)));
            cascadeBlockRename(dbOldName, bname);
            syncAllTaskThreads();
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();

        JSONValue res = parseJSON("{}");
        res["ok"] = JSONValue(compOk);
        res["compiled"] = JSONValue(compOk);
        res["block_id"] = JSONValue(blk.block_id);
        res["old_name"] = JSONValue(dbOldName);
        res["renamed"] = JSONValue(isRenamed);
        res["output"] = JSONValue(blk.last_output.length > 0 ? blk.last_output : "OK");
        res["block"] = buildBlockJson(blk);
        if (!compOk) res["error"] = JSONValue(compErr);
        return HttpResponse.jsonVal(res, compOk ? 200 : 400);
    }

    if (req.path == "/api/block/clear_fault" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string bname = jStr(p, "name", jStr(p, "block_name")).strip().toLower();
        string reqBlockId = jStr(p, "block_id").strip();
        string tname = jStr(p, "task_name").strip().toUpper();
        long clearedCount = 0;
        synchronized (g_block_mutex) {
            for (size_t i = 0; i < g_blocks.length; i++) {
                bool match = (bname == "*" || bname == "all")
                    || (reqBlockId.length > 0 && g_blocks[i].block_id == reqBlockId)
                    || (bname.length > 0 && g_blocks[i].name.toLower() == bname)
                    || (tname.length > 0 && g_blocks[i].task_name.toUpper() == tname && g_blocks[i].faulted);
                if (match) {
                    g_blocks[i].faulted = false;
                    g_blocks[i].last_error = "";
                    g_blocks[i].last_status = "OK";
                    g_blocks[i].last_output = "OK (Fault Cleared)";
                    g_blocks[i].dirty_telemetry = true;
                    resetTaskWatchdogForBlock(g_blocks[i].name, g_blocks[i].task_name, g_blocks[i].family, 0.0);
                    clearedCount++;
                }
            }
        }
        if (tname.length > 0) {
            resetTaskWatchdogForBlock("", tname, "", 0.0);
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cleared_count"] = JSONValue(clearedCount);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/block/run") {
        string adminErr;
        int adminCode = 200;
        bool isLocalStudioAdmin = isAuthenticatedFleetOrLocalSession(req, true, adminErr, adminCode);
        return handleBlockRunRequest(req, false, isLocalStudioAdmin);
    }
    if (req.path == "/api/block/delete" && req.method == "POST") {
        {
            string lockCode, lockErr;
            if (!canCompileOrLoadNativeSo(lockCode, lockErr)) {
                JSONValue rej = parseJSON("{}");
                rej["ok"] = JSONValue(false);
                rej["error_code"] = JSONValue(lockCode);
                rej["error"] = JSONValue(lockErr);
                return HttpResponse.jsonVal(rej, 409);
            }
        }
        auto p = parseBodyJson(req);
        string bname = jStr(p, "name").strip().toLower();
        string reqBlockId = jStr(p, "block_id").strip();
        string deletedName = bname;
        synchronized (g_block_mutex) {
            LogicBlock[] kept;
            foreach (b; g_blocks) {
                bool match = (reqBlockId.length > 0 && b.block_id == reqBlockId) || (bname.length > 0 && b.name.toLower() == bname);
                if (!match) {
                    kept ~= b;
                } else {
                    deletedName = b.name;
                    if (b.dl_handle !is null) {
                        // Audit Pass 2: deferred dlclose + unlink (previously leaked the handle and .so in tmpfs)
                        retireDlHandle(b.dl_handle, b.so_path, b.active_calls);
                    }
                }
            }
            g_blocks = kept;
            bumpScheduleGen();
            emitSharedHeaderFiles();
        }
        if (reqBlockId.length > 0) {
            execActiveSql(format("DELETE FROM logic_blocks WHERE block_id=%s OR lower(name)=lower(%s);", sqlQuote(reqBlockId), sqlQuote(deletedName)));
        } else {
            execActiveSql(format("DELETE FROM logic_blocks WHERE lower(name)=lower(%s);", sqlQuote(deletedName)));
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/block/assign_task" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string bname = jStr(p, "name", jStr(p, "block_name")).strip().toLower();
        string tname = jStr(p, "task_name", "NONE").strip().toUpper();
        LogicBlock savedBlk;
        bool doSave = false;
        synchronized (g_block_mutex) {
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].name.toLower() == bname) {
                    g_blocks[i].task_name = tname;
                    if ("task_order" in p) g_blocks[i].task_order = cast(int)jLong(p, "task_order", g_blocks[i].task_order);
                    if ("enabled" in p) g_blocks[i].enabled = jBool(p, "enabled", g_blocks[i].enabled);
                    savedBlk = g_blocks[i];
                    doSave = true;
                    bumpScheduleGen();
                    break;
                }
            }
        }
        if (doSave) saveBlockToDb(savedBlk);
        syncAllTaskThreads();
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/task/grid_row" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string action = jStr(p, "action", "assign").strip().toLower();
        string tname = jStr(p, "task_name", "NONE").strip().toUpper();
        string bname = jStr(p, "block_name", jStr(p, "name")).strip().toLower();
        string oldBname = jStr(p, "old_block_name").strip().toLower();
        int torder = cast(int)jLong(p, "task_order", 10);
        bool en = jBool(p, "enabled", true);

        if (bname.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"block_name is required"}`, 400);
        }

        bool found = false;
        LogicBlock[] toSave;
        synchronized (g_block_mutex) {
            if (oldBname.length > 0 && oldBname != bname) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].name.toLower() == oldBname) {
                        g_blocks[i].task_name = "NONE";
                        toSave ~= g_blocks[i];
                        break;
                    }
                }
            }
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].name.toLower() == bname) {
                    if (action == "unassign" || action == "remove") {
                        g_blocks[i].task_name = "NONE";
                    } else {
                        g_blocks[i].task_name = tname.length ? tname : "NONE";
                        if ("task_order" in p) g_blocks[i].task_order = torder;
                        if ("enabled" in p) g_blocks[i].enabled = en;
                    }
                    toSave ~= g_blocks[i];
                    found = true;
                    break;
                }
            }
            if (toSave.length > 0) bumpScheduleGen();
        }
        foreach (ref sb; toSave) saveBlockToDb(sb);
        if (!found) {
            return HttpResponse.json(`{"ok":false,"error":"Function Block not found"}`, 404);
        }
        syncAllTaskThreads();
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/block/reorder" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if ("orders" in p && p["orders"].type == JSONType.array) {
            LogicBlock[] toSave;
            synchronized (g_block_mutex) {
                foreach (item; p["orders"].array) {
                    string bn = jStr(item, "name").toLower();
                    int ord = cast(int)jLong(item, "task_order", 10);
                    for (size_t i = 0; i < g_blocks.length; i++) {
                        if (g_blocks[i].name.toLower() == bn) {
                            g_blocks[i].task_order = ord;
                            toSave ~= g_blocks[i];
                            break;
                        }
                    }
                }
                if (toSave.length > 0) bumpScheduleGen();
            }
            foreach (ref sb; toSave) saveBlockToDb(sb);
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/blocks/backtest" || req.path == "/api/block/backtest") {
        auto p = parseBodyJson(req);
        int steps = cast(int)jLong(p, "limit", jLong(p, "steps", 60));
        if (steps <= 0 || steps > 500) steps = 60;
        JSONValue[] frames;
        for (int i = 0; i < steps; i++) {
            JSONValue fr = parseJSON("{}");
            fr["step"] = JSONValue(i);
            double t = cast(double)i;
            double pv = 70.0 + 5.0 * sin(t * 0.15);
            double sp = 72.0;
            fr["temp_f"] = JSONValue(pv);
            fr["target_temp_f"] = JSONValue(sp);
            fr["heater_active"] = JSONValue(pv < sp ? 1 : 0);
            frames ~= fr;
        }
        JSONValue res = parseJSON("{}");
        res["ok"] = JSONValue(true);
        res["steps"] = JSONValue(steps);
        res["frames"] = JSONValue(frames);
        return HttpResponse.jsonVal(res);
    }

    if ((req.path == "/api/family/save" || req.path == "/api/family/rename" ||
         req.path == "/api/device/group/save" || req.path == "/api/device/group/rename") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rawName = jStr(p, "name", jStr(p, "new_name", jStr(p, "group_name"))).strip();
        if (rawName.length == 0) return HttpResponse.json(`{"ok":false,"error":"Group / Family name required"}`, 400);
        string fname = normalizeFamilyStr(rawName);
        string origName = jStr(p, "original_name", jStr(p, "old_name")).strip().toUpper().replace(" ", "_");
        string desc = jStr(p, "description");
        bool isRename = (origName.length > 0 && origName != "GENERAL" && origName != fname);

        synchronized (g_block_mutex) {
            if (isRename) {
                if (desc.length == 0) {
                    foreach (ef; g_families) {
                        if (ef.name.toUpper() == origName && ef.description.length > 0) {
                            desc = ef.description;
                            break;
                        }
                    }
                }
                FamilyDef[] kept;
                foreach (ef; g_families) {
                    if (ef.name.toUpper() != origName) kept ~= ef;
                }
                g_families = kept;
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].family.toUpper() == origName) {
                        g_blocks[i].family = fname;
                        g_blocks[i].category = fname;
                    }
                }
            }
            FamilyDef fam = FamilyDef(fname, desc);
            bool found = false;
            for (size_t i = 0; i < g_families.length; i++) {
                if (g_families[i].name.toUpper() == fname) { g_families[i] = fam; found = true; break; }
            }
            if (!found && fname != "GENERAL") g_families ~= fam;
        }
        if (isRename) {
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                for (size_t i = 0; i < g_devices.length; i++) {
                    if (g_devices[i].group_name.toUpper() == origName) {
                        g_devices[i].group_name = fname;
                    }
                }
            }
            relabelGlobalFamily(origName, fname); // Pass 3: keeps slots, skips (family, name) clashes
            execActiveSql(format("DELETE FROM sys_families WHERE upper(name)=%s;", sqlQuote(origName)));
            execActiveSql(format("UPDATE logic_blocks SET family=%s, category=%s WHERE upper(family)=%s;", sqlQuote(fname), sqlQuote(fname), sqlQuote(origName)));
            execActiveSql(format("UPDATE OR IGNORE sys_globals SET family=%s WHERE upper(family)=%s;", sqlQuote(fname), sqlQuote(origName)));
            execActiveSql(format("UPDATE sys_devices SET group_name=%s WHERE upper(group_name)=%s;", sqlQuote(fname), sqlQuote(origName)));
        }
        if (fname != "GENERAL" || desc.length > 0) {
            execActiveSql(format("INSERT OR REPLACE INTO sys_families (name, description) VALUES (%s, %s);", sqlQuote(fname), sqlQuote(desc)));
        }
        {
            import core.atomic : atomicOp;
            if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["name"] = JSONValue(fname);
        r["original_name"] = JSONValue(origName);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/family/delete" || req.path == "/api/device/group/delete") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string fname = jStr(p, "name", jStr(p, "group_name")).strip().toUpper().replace(" ", "_");
        if (fname.length == 0 || fname == "GENERAL") {
            return HttpResponse.json(`{"ok":false,"error":"Cannot delete GENERAL group/family"}`, 400);
        }
        synchronized (g_block_mutex) {
            FamilyDef[] kept;
            foreach (f; g_families) if (f.name.toUpper() != fname) kept ~= f;
            g_families = kept;
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].family.toUpper() == fname) {
                    g_blocks[i].family = "GENERAL";
                    g_blocks[i].category = "GENERAL";
                }
            }
        }
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            for (size_t i = 0; i < g_devices.length; i++) {
                if (g_devices[i].group_name.toUpper() == fname) {
                    g_devices[i].group_name = "GENERAL";
                }
            }
        }
        relabelGlobalFamily(fname, "GENERAL"); // Pass 3: same-name clashes stay in their family
        execActiveSql(format("DELETE FROM sys_families WHERE upper(name)=%s;", sqlQuote(fname)));
        execActiveSql(format("UPDATE logic_blocks SET family='GENERAL', category='GENERAL' WHERE upper(family)=%s;", sqlQuote(fname)));
        execActiveSql(format("UPDATE OR IGNORE sys_globals SET family='GENERAL' WHERE upper(family)=%s;", sqlQuote(fname)));
        execActiveSql(format("UPDATE sys_devices SET group_name='GENERAL' WHERE upper(group_name)=%s;", sqlQuote(fname)));
        {
            import core.atomic : atomicOp;
            if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // GVL Globals & Watchers routes
    if ((req.path == "/api/global/save" || req.path == "/api/globals/save" || req.path == "/api/gvl/save") && req.method == "POST") {
        auto p = parseBodyJson(req);
        bool schemaChanged;
        string origN;
        string finalN;
        string err = applyGlobalSaveRequest(p, schemaChanged, origN, finalN);
        if (err.length > 0) {
            JSONValue e = parseJSON("{}");
            e["ok"] = JSONValue(false);
            e["error"] = JSONValue(err);
            return HttpResponse.jsonVal(e, 400);
        }
        if (schemaChanged) {
            import core.atomic : atomicOp;
            if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
            generateMechSdkFiles(true);
            if (origN.length > 0 && origN != finalN) invalidateCompiledBlocksForSchemaChange(origN);
            invalidateCompiledBlocksForSchemaChange(finalN);
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue dummyTele;
        JSONValue resp = parseJSON("{}");
        resp["ok"] = JSONValue(true);
        resp["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
        JSONValue[] fams;
        synchronized (g_block_mutex) {
            foreach (f; g_families) {
                JSONValue fj = parseJSON("{}");
                fj["name"] = JSONValue(f.name);
                fj["description"] = JSONValue(f.description);
                fams ~= fj;
            }
        }
        resp["families"] = JSONValue(fams);
        return HttpResponse.jsonVal(resp);
    }

    if ((req.path == "/api/globals/save_all" || req.path == "/api/global/save_all" || req.path == "/api/gvl/save_all") && req.method == "POST") {
        auto bodyJson = parseBodyJson(req);
        JSONValue[] rows;
        if (bodyJson.type == JSONType.array) {
            rows = bodyJson.array;
        } else if (bodyJson.type == JSONType.object && "globals" in bodyJson && bodyJson["globals"].type == JSONType.array) {
            rows = bodyJson["globals"].array;
        }
        int savedCount = 0;
        bool anySchemaChanged = false;
        string[] errors;
        foreach (ref p; rows) {
            if (p.type != JSONType.object) continue;
            bool schemaChanged;
            string origN;
            string finalN;
            string err = applyGlobalSaveRequest(p, schemaChanged, origN, finalN);
            if (err.length > 0) { errors ~= err; continue; }
            if (schemaChanged) anySchemaChanged = true;
            savedCount++;
        }
        if (anySchemaChanged) {
            import core.atomic : atomicOp;
            if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
            generateMechSdkFiles(true);
            invalidateCompiledBlocksForSchemaChange();
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue dummyTele;
        JSONValue resp = parseJSON("{}");
        resp["ok"] = JSONValue(errors.length == 0);
        resp["saved"] = JSONValue(savedCount);
        resp["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
        JSONValue[] fams;
        synchronized (g_block_mutex) {
            foreach (f; g_families) {
                JSONValue fj = parseJSON("{}");
                fj["name"] = JSONValue(f.name);
                fj["description"] = JSONValue(f.description);
                fams ~= fj;
            }
        }
        resp["families"] = JSONValue(fams);
        if (errors.length > 0) resp["error"] = JSONValue(errors.join("; "));
        return HttpResponse.jsonVal(resp);
    }

    if ((req.path == "/api/global/family_access_scope" || req.path == "/api/globals/family_access_scope" || req.path == "/api/gvl/family_access_scope") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rawFam = jStr(p, "family", "GENERAL").strip().toUpper();
        string accScope = normalizeAccessScope(jStr(p, "access_scope", "private"));
        bool allFams = (rawFam == "ALL" || rawFam == "*");
        string normFam = allFams ? "ALL" : normalizeFamilyStr(rawFam);
        int updatedCount = 0;
        if (g_mech_shm !is null) {
            synchronized (g_gvl_mutex) {
                auto rwm = ensureGlobalMetaRwMutex();
                if (rwm !is null) rwm.writer.lock();
                scope(exit) if (rwm !is null) rwm.writer.unlock();
                uint count = g_mech_shm.header.num_globals;
                if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                for (uint i = 0; i < count; i++) {
                    if (g_global_meta[i].name.length == 0) continue;
                    string gFam = normalizeFamilyStr(g_global_meta[i].family);
                    if (allFams || gFam == normFam) {
                        g_global_meta[i].access_scope = accScope;
                        g_mech_shm.globals[i].read_only = (accScope == "read_only") ? 1 : 0;
                        updatedCount++;
                    }
                }
            }
        }
        if (allFams) {
            execActiveSql(format("UPDATE sys_globals SET access_scope=%s;", sqlQuote(accScope)));
        } else {
            execActiveSql(format("UPDATE sys_globals SET access_scope=%s WHERE upper(family)=%s;", sqlQuote(accScope), sqlQuote(normFam)));
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue dummyTele;
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["family"] = JSONValue(normFam);
        r["access_scope"] = JSONValue(accScope);
        r["updated"] = JSONValue(updatedCount);
        r["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/global/family_bob_exposure" || req.path == "/api/globals/family_bob_exposure" || req.path == "/api/gvl/family_bob_exposure") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string rawFam = jStr(p, "family", "GENERAL").strip().toUpper();
        string bobExp = normalizeGlobalBobExposure(jStr(p, "bob_exposure", "EXCLUDED"));
        bool hasTier = ("bob_min_tier" in p) !is null;
        int bobTier = clampGlobalBobMinTier(cast(int)jLong(p, "bob_min_tier", 1));
        bool allFams = (rawFam == "ALL" || rawFam == "*");
        string normFam = allFams ? "ALL" : normalizeFamilyStr(rawFam);
        int updatedCount = 0;
        if (g_mech_shm !is null) {
            synchronized (g_gvl_mutex) {
                auto rwm = ensureGlobalMetaRwMutex();
                if (rwm !is null) rwm.writer.lock();
                scope(exit) if (rwm !is null) rwm.writer.unlock();
                uint count = g_mech_shm.header.num_globals;
                if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                for (uint i = 0; i < count; i++) {
                    if (g_global_meta[i].name.length == 0) continue;
                    string gFam = normalizeFamilyStr(g_global_meta[i].family);
                    if (allFams || gFam == normFam) {
                        g_global_meta[i].bob_exposure = bobExp;
                        if (hasTier) g_global_meta[i].bob_min_tier = bobTier;
                        updatedCount++;
                    }
                }
            }
        }
        if (allFams) {
            if (hasTier) {
                execActiveSql(format("UPDATE sys_globals SET bob_exposure=%s, bob_min_tier=%d;", sqlQuote(bobExp), bobTier));
            } else {
                execActiveSql(format("UPDATE sys_globals SET bob_exposure=%s;", sqlQuote(bobExp)));
            }
        } else {
            if (hasTier) {
                execActiveSql(format("UPDATE sys_globals SET bob_exposure=%s, bob_min_tier=%d WHERE upper(family)=%s;", sqlQuote(bobExp), bobTier, sqlQuote(normFam)));
            } else {
                execActiveSql(format("UPDATE sys_globals SET bob_exposure=%s WHERE upper(family)=%s;", sqlQuote(bobExp), sqlQuote(normFam)));
            }
        }
        if (updatedCount > 0) {
            bumpBobManifestSchemaGenOnly();
        }
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        JSONValue dummyTele;
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["family"] = JSONValue(normFam);
        r["bob_exposure"] = JSONValue(bobExp);
        if (hasTier) r["bob_min_tier"] = JSONValue(bobTier);
        r["updated"] = JSONValue(updatedCount);
        r["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/globals/force" || req.path == "/api/global/force" || req.path == "/api/gvl/force") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string name = globalKeyFromRequest(p);
        if (name.length == 0) return HttpResponse.json(`{"ok":false,"error":"Variable name is required"}`, 400);
        int idx = getGlobalSlotIndex(name);
        if (idx < 0) return HttpResponse.json(`{"ok":false,"error":"Global variable not found (ambiguous names need a family)"}`, 404);
        auto preForceMeta = getGlobalMetaSnapshot(idx);
        bool nextForced = ("forced" in p) ? jBool(p, "forced", true) : !preForceMeta.forced;
        bool hasVal = ("value" in p) || ("value_str" in p) || ("forced_value" in p);
        string valStr = jStr(p, "value", jStr(p, "value_str", jStr(p, "forced_value")));
        setGlobalForceState(name, nextForced, valStr, hasVal);
        flushDirtyRuntimeToSqlite();
        rebuildCachedStateAndTelemetry();
        auto postForceMeta = getGlobalMetaSnapshot(idx);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["name"] = JSONValue(postForceMeta.name);
        r["forced"] = JSONValue(postForceMeta.forced);
        r["forced_value"] = JSONValue(postForceMeta.forced_value);
        return HttpResponse.jsonVal(r);
    }

    if ((req.path == "/api/globals/unforce_all" || req.path == "/api/global/unforce_all" || req.path == "/api/gvl/unforce_all") && req.method == "POST") {
        int cleared = unforceAllGlobals();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["cleared"] = JSONValue(cleared);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/global/reset_initial" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string name = globalKeyFromRequest(p);
        int idx = name.length ? getGlobalSlotIndex(name) : -1;
        if (idx >= 0) {
            string initVal = g_global_meta[idx].initial_value;
            setGlobalValueFromString(canonicalGlobalKey(g_global_meta[idx].family, g_global_meta[idx].name), initVal);
        } else if (g_mech_shm !is null) {
            uint count = g_mech_shm.header.num_globals;
            for (uint i = 0; i < count && i < MECH_MAX_GLOBALS; i++) {
                if (g_global_meta[i].name.length > 0 && g_global_meta[i].initial_value.length > 0) {
                    setGlobalValueFromString(canonicalGlobalKey(g_global_meta[i].family, g_global_meta[i].name), g_global_meta[i].initial_value);
                }
            }
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if ((req.path == "/api/global/delete" || req.path == "/api/globals/delete" || req.path == "/api/gvl/delete") && req.method == "POST") {
        if (studioRoleRank(jStr(currentUser, "role")) < ROLE_ENGINEER) {
            return HttpResponse.json(`{"ok":false,"error":"Insufficient role for global deletion"}`, 403);
        }
        auto p = parseBodyJson(req);
        string gkey = globalKeyFromRequest(p);
        int delIdx = gkey.length ? getGlobalSlotIndex(gkey) : -1;
        if (delIdx < 0) {
            return HttpResponse.json(`{"ok":false,"error":"Global variable not found (ambiguous names need a family)"}`, 404);
        }
        auto snapMeta = getGlobalMetaSnapshot(delIdx);
        string delFam = normalizeFamilyStr(snapMeta.family);
        string delName = snapMeta.name;
        if (isReservedSystemGlobal(delFam, delName)) {
            return HttpResponse.json(`{"ok":false,"error":"Reserved system telemetry globals cannot be deleted"}`, 400);
        }
        GlobalKeyPair[1] singleTarget;
        singleTarget[0] = GlobalKeyPair(delFam, delName);
        string[] emptySkip;
        JSONValue delRes = executeAtomicBulkGlobalDelete(singleTarget[], emptySkip, false);
        int status = ("ok" in delRes && delRes["ok"].type == JSONType.false_) ? 500 : 200;
        return HttpResponse.jsonVal(delRes, status);
    }

    if ((req.path == "/api/globals/bulk_delete" || req.path == "/api/global/bulk_delete" || req.path == "/api/gvl/bulk_delete") &&
        (req.method == "POST" || req.method == "DELETE")) {
        if (studioRoleRank(jStr(currentUser, "role")) < ROLE_ENGINEER) {
            return HttpResponse.json(`{"ok":false,"error":"Insufficient role for bulk global deletion"}`, 403);
        }
        auto p = parseBodyJson(req);
        bool previewOnly = (p.type == JSONType.object) && (jBool(p, "preview", false) || jBool(p, "dry_run", false));

        JSONValue[] rawArr;
        if (p.type == JSONType.array) {
            rawArr = p.array;
        } else if (p.type == JSONType.object) {
            if ("items" in p && p["items"].type == JSONType.array) rawArr = p["items"].array;
            else if ("globals" in p && p["globals"].type == JSONType.array) rawArr = p["globals"].array;
            else if ("names" in p && p["names"].type == JSONType.array) rawArr = p["names"].array;
            else if ("ids" in p && p["ids"].type == JSONType.array) rawArr = p["ids"].array;
        }

        GlobalKeyPair[] candidates;
        string[] preSkipped;
        candidates.reserve(rawArr.length);
        foreach (ref item; rawArr) {
            if (item.type == JSONType.string) {
                string s = item.str.strip();
                if (s.length == 0) continue;
                string fParsed, vParsed;
                splitGlobalPath(s, fParsed, vParsed);
                if (vParsed.length == 0) { preSkipped ~= s ~ " (invalid)"; continue; }
                candidates ~= GlobalKeyPair(fParsed, vParsed);
            } else if (item.type == JSONType.object) {
                string rawN = jStr(item, "name", jStr(item, "id", jStr(item, "key"))).strip();
                string rawF = jStr(item, "family").strip();
                string fParsed, vParsed;
                splitGlobalPath(rawN, fParsed, vParsed);
                string finalF = rawF.length > 0 ? normalizeFamilyStr(rawF) : fParsed;
                if (vParsed.length == 0) {
                    if (rawN.length > 0) preSkipped ~= rawN ~ " (invalid)";
                    continue;
                }
                candidates ~= GlobalKeyPair(finalF, vParsed);
            }
        }

        JSONValue delRes = executeAtomicBulkGlobalDelete(candidates, preSkipped, previewOnly);
        int status = ("ok" in delRes && delRes["ok"].type == JSONType.false_) ? 500 : 200;
        return HttpResponse.jsonVal(delRes, status);
    }

    if (req.path == "/api/watcher/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        WatcherRuntime w;
        w.id = jLong(p, "id", Clock.currTime().toUnixTime());
        w.name = jStr(p, "name", "watcher_" ~ to!string(w.id));
        w.var_name = jStr(p, "var_name");
        w.condition = jStr(p, "condition", "ON_CHANGE").toUpper();
        w.threshold = jStr(p, "threshold", "0");
        w.target_block = jStr(p, "target_block");
        w.enabled = jBool(p, "enabled", true);
        w.last_triggered = "NEVER";
        execActiveSql(format(
            "INSERT OR REPLACE INTO sys_watchers (name, var_name, condition, threshold, target_block, enabled, trigger_count, last_triggered) VALUES (%s, %s, %s, %s, %s, %d, 0, 'NEVER');",
            sqlQuote(w.name), sqlQuote(w.var_name), sqlQuote(w.condition), sqlQuote(w.threshold), sqlQuote(w.target_block), w.enabled ? 1 : 0
        ));
        synchronized (g_gvl_mutex) {
            bool found = false;
            for (size_t i = 0; i < g_watchers.length; i++) {
                if (g_watchers[i].name == w.name) {
                    g_watchers[i] = w;
                    found = true;
                    break;
                }
            }
            if (!found) g_watchers ~= w;
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/watcher/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        long wid = jLong(p, "id", 0);
        synchronized (g_gvl_mutex) {
            WatcherRuntime[] kept;
            foreach (w; g_watchers) if (w.id != wid) kept ~= w;
            g_watchers = kept;
        }
        execActiveSql(format("DELETE FROM sys_watchers WHERE id=%d;", wid));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // Master PLC Tasks routes
    if (req.path == "/api/task/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tname = jStr(p, "task_name").strip().toUpper().replace(" ", "_");
        string origName = jStr(p, "original_name").strip().toUpper().replace(" ", "_");
        if (tname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Task name required"}`, 400);

        double ivMs = jDouble(p, "interval_ms", 0.0);
        string unit = jStr(p, "display_unit", "sec").toLower();
        if (ivMs <= 0.0 && "rate_val" in p) {
            double rv = jDouble(p, "rate_val", 1.0);
            if (unit == "ms") ivMs = rv;
            else if (unit == "min") ivMs = rv * 60000.0;
            else if (unit == "hr") ivMs = rv * 3600000.0;
            else ivMs = rv * 1000.0;
        }
        if (ivMs < 1.0) ivMs = 1000.0;

        bool hasCpuCore = ("cpu_core" in p) !is null;
        int parsedCpuCore = hasCpuCore ? cast(int)jLong(p, "cpu_core", -1) : -1;
        if (parsedCpuCore < -1) parsedCpuCore = -1;

        bool hasOwnedFamilies = (("owned_families" in p) !is null) || (("owned_families_list" in p) !is null);
        string parsedOwnedFamilies = "";
        if (auto pOf = "owned_families_list" in p) {
            if (pOf.type == JSONType.array) {
                string[] parts;
                foreach (ref item; pOf.array) {
                    if (item.type == JSONType.string) parts ~= item.str;
                }
                parsedOwnedFamilies = normalizeOwnedFamiliesCsv(parts.join(","));
            } else if (pOf.type == JSONType.string) {
                parsedOwnedFamilies = normalizeOwnedFamiliesCsv(pOf.str);
            }
        } else if (auto pOf2 = "owned_families" in p) {
            if (pOf2.type == JSONType.array) {
                string[] parts;
                foreach (ref item; pOf2.array) {
                    if (item.type == JSONType.string) parts ~= item.str;
                }
                parsedOwnedFamilies = normalizeOwnedFamiliesCsv(parts.join(","));
            } else {
                parsedOwnedFamilies = normalizeOwnedFamiliesCsv(jStr(p, "owned_families", ""));
            }
        }

        PlcTask tk;
        tk.task_name = tname;
        tk.interval_ms = ivMs;
        tk.display_unit = unit;
        tk.schedule_at = jStr(p, "schedule_at", "06:00 AM");
        tk.priority = cast(int)jLong(p, "priority", 10);
        tk.enabled = jBool(p, "enabled", true);
        tk.description = jStr(p, "description");
        tk.max_consec_faults = cast(int)jLong(p, "max_consec_faults", 3);
        tk.on_fault_block = jStr(p, "on_fault_block", "NONE");
        tk.status = "OK";
        tk.cpu_core = parsedCpuCore;
        tk.owned_families = parsedOwnedFamilies;

        bool ownedFamiliesChanged = false;
        synchronized (g_task_mutex) {
            if (origName.length > 0 && origName != tname) {
                PlcTask[] kept;
                foreach (ref oldTk; g_tasks) {
                    if (oldTk.task_name == origName) {
                        oldTk.generation++;
                        oldTk.thread_active = false;
                        tk.cycle_count = oldTk.cycle_count;
                        tk.last_cycle_ms = oldTk.last_cycle_ms;
                        tk.max_cycle_ms = oldTk.max_cycle_ms;
                        tk.last_run = oldTk.last_run;
                        tk.exceed_count = oldTk.exceed_count;
                        tk.active_core = oldTk.active_core;
                        tk.thread_state = oldTk.thread_state;
                        if (!hasCpuCore) tk.cpu_core = oldTk.cpu_core;
                        if (!hasOwnedFamilies) tk.owned_families = oldTk.owned_families;
                        if (tk.owned_families != oldTk.owned_families || oldTk.owned_families.length > 0) {
                            ownedFamiliesChanged = true;
                        }
                    } else {
                        kept ~= oldTk;
                    }
                }
                g_tasks = kept;
            }
            bool found = false;
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (g_tasks[i].task_name == tname) {
                    tk.cycle_count = g_tasks[i].cycle_count;
                    tk.last_cycle_ms = g_tasks[i].last_cycle_ms;
                    tk.max_cycle_ms = g_tasks[i].max_cycle_ms;
                    tk.last_run = g_tasks[i].last_run;
                    tk.exceed_count = g_tasks[i].exceed_count;
                    tk.overrun_count = 0;
                    tk.consec_faults = 0;
                    tk.generation = g_tasks[i].generation;
                    tk.thread_active = g_tasks[i].thread_active;
                    tk.os_tid = g_tasks[i].os_tid;
                    tk.active_core = g_tasks[i].active_core;
                    tk.thread_state = g_tasks[i].thread_state;
                    if (!hasCpuCore) tk.cpu_core = g_tasks[i].cpu_core;
                    if (!hasOwnedFamilies) tk.owned_families = g_tasks[i].owned_families;
                    if (tk.owned_families != g_tasks[i].owned_families) {
                        ownedFamiliesChanged = true;
                    }
                    g_tasks[i] = tk;
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (tk.owned_families.length > 0) ownedFamiliesChanged = true;
                g_tasks ~= tk;
            }
            bumpScheduleGen();
        }
        if (origName.length > 0 && origName != tname) {
            execActiveSql(format("DELETE FROM plc_tasks WHERE upper(task_name)=upper(%s);", sqlQuote(origName)));
            synchronized (g_block_mutex) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].task_name.toUpper() == origName) {
                        g_blocks[i].task_name = tname;
                    }
                }
                bumpScheduleGen();
            }
            execActiveSql(format("UPDATE logic_blocks SET task_name=%s WHERE upper(task_name)=upper(%s);", sqlQuote(tname), sqlQuote(origName)));
        }
        saveTaskToDb(tk);
        if (ownedFamiliesChanged) {
            generateMechSdkFiles(true);
            invalidateCompiledBlocksForSchemaChange();
        }
        syncAllTaskThreads();
        rebuildCachedStateAndTelemetry();
        JSONValue resp = buildTaskJson(tk);
        resp["ok"] = JSONValue(true);
        return HttpResponse.json(resp.toString());
    }

    if (req.path == "/api/task/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tname = jStr(p, "task_name").strip().toUpper();
        bool hadOwnedFamilies = false;
        synchronized (g_task_mutex) {
            PlcTask[] kept;
            foreach (ref t; g_tasks) {
                if (t.task_name == tname) {
                    t.generation++;
                    t.thread_active = false;
                    if (t.owned_families.length > 0) hadOwnedFamilies = true;
                } else {
                    kept ~= t;
                }
            }
            g_tasks = kept;
            bumpScheduleGen();
        }
        execActiveSql(format("DELETE FROM plc_tasks WHERE task_name=%s;", sqlQuote(tname)));
        if (hadOwnedFamilies) {
            invalidateCompiledBlocksForSchemaChange();
        }
        syncAllTaskThreads();
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if ((req.path == "/api/task/run" || req.path == "/api/task/run_now") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tname = jStr(p, "task_name").strip().toUpper();
        runSingleTaskCycle(tname);
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/task/toggle" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tname = jStr(p, "task_name").strip().toUpper();
        PlcTask savedTk;
        bool doSaveTk = false;
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (g_tasks[i].task_name == tname) {
                    g_tasks[i].enabled = !g_tasks[i].enabled;
                    savedTk = g_tasks[i];
                    doSaveTk = true;
                    bumpScheduleGen();
                    break;
                }
            }
        }
        if (doSaveTk) saveTaskToDb(savedTk);
        syncAllTaskThreads();
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/task/reset_watchdog" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tname = jStr(p, "task_name").strip().toUpper();
        string[] tasksToStep;
        PlcTask[] tasksToSave;
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (tname.length == 0 || tname == "*" || tname == "ALL" || g_tasks[i].task_name.strip().toUpper() == tname) {
                    g_tasks[i].consec_faults = 0;
                    g_tasks[i].overrun_count = 0;
                    g_tasks[i].exceed_count = 0;
                    g_tasks[i].max_cycle_ms = 0.0;
                    g_tasks[i].status = "OK";
                    g_tasks[i].thread_state = (g_tasks[i].enabled && g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                    if (g_tasks[i].shm_slot >= 0 && g_tasks[i].shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                        g_mech_shm.tasks[g_tasks[i].shm_slot].status_code = 0;
                        g_mech_shm.tasks[g_tasks[i].shm_slot].last_err[0] = 0;
                    }
                    tasksToSave ~= g_tasks[i];
                    if (g_tasks[i].enabled && g_cyclic_enabled && !g_safe_mode) {
                        tasksToStep ~= g_tasks[i].task_name;
                    }
                    if (tname.length > 0 && tname != "*" && tname != "ALL") break;
                }
            }
        }
        foreach (ref tk; tasksToSave) saveTaskToDb(tk);
        foreach (tn; tasksToStep) {
            try { runSingleTaskCycle(tn); } catch (Throwable) {}
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // PID & Control Loops routes
    if (req.path == "/api/control/state") {
        JSONValue[] arr;
        JSONValue tele = parseJSON("{}");
        synchronized (g_ctrl_mutex) {
            foreach (ref c; g_controllers) {
                arr ~= buildControlCardJson(c);
                tele[c.card_id] = buildControlCardRuntimeJson(c);
            }
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["controllers"] = JSONValue(arr);
        r["controllers_telemetry"] = tele;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/control/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cid = jStr(p, "card_id", jStr(p, "name")).strip().toLower().replace(" ", "_");
        if (cid.length == 0) return HttpResponse.json(`{"ok":false,"error":"Controller card_id is required"}`, 400);

        ControlCard c;
        synchronized (g_ctrl_mutex) {
            foreach (ref ex; g_controllers) {
                if (ex.card_id == cid) { c = ex; break; }
            }
        }
        c.card_id = cid;
        c.name = jStr(p, "name", cid);
        c.card_type = jStr(p, "card_type", "PID").toUpper();
        c.description = jStr(p, "description", c.description);
        c.unit = jStr(p, "unit", c.unit);
        c.enabled = jBool(p, "enabled", true);
        c.pv_global = sanitizeCtrlTagName(jStr(p, "pv_global", c.pv_global));
        c.sp_global = sanitizeCtrlTagName(jStr(p, "sp_global", c.sp_global));
        c.out_global = sanitizeCtrlTagName(jStr(p, "out_global", c.out_global));
        c.pv_slot_idx = -2;
        c.sp_slot_idx = -2;
        c.out_slot_idx = -2;
        c.slot_schema_gen = 0;
        c.time_unit = jStr(p, "time_unit", c.time_unit.length ? c.time_unit : "HOURS");
        if ("waypoints" in p && p["waypoints"].type == JSONType.array) {
            c.waypoints_json = p["waypoints"].toString();
        } else if ("waypoints_json" in p) {
            c.waypoints_json = jStr(p, "waypoints_json", "[]");
        }
        c.waypoints = parseWaypointsJson(c.waypoints_json);
        c.assurance_max_dev = jDouble(p, "assurance_max_dev", c.assurance_max_dev);
        c.kp = jDouble(p, "kp", c.kp);
        c.ki = jDouble(p, "ki", c.ki);
        c.kd = jDouble(p, "kd", c.kd);
        c.direction = jStr(p, "direction", c.direction.length ? c.direction : "DIRECT");
        c.out_min = jDouble(p, "out_min", c.out_min);
        c.out_max = jDouble(p, "out_max", c.out_max);
        c.deadband = jDouble(p, "deadband", c.deadband);
        c.rise_rate_per_sec = jDouble(p, "rise_rate_per_sec", c.rise_rate_per_sec);
        c.fall_rate_per_sec = jDouble(p, "fall_rate_per_sec", c.fall_rate_per_sec);
        c.curve_mode = jStr(p, "curve_mode", c.curve_mode.length ? c.curve_mode : "LINEAR");
        c.window_sec = jDouble(p, "window_sec", c.window_sec);
        c.min_on_sec = jDouble(p, "min_on_sec", c.min_on_sec);
        c.min_off_sec = jDouble(p, "min_off_sec", c.min_off_sec);
        c.min_dwell_sec = jDouble(p, "min_dwell_sec", c.min_dwell_sec);
        c.updated_at = nowTimeStr();

        synchronized (g_ctrl_mutex) {
            bool found = false;
            for (size_t i = 0; i < g_controllers.length; i++) {
                if (g_controllers[i].card_id == cid) {
                    g_controllers[i] = c;
                    found = true;
                    break;
                }
            }
            if (!found) g_controllers ~= c;
        }
        saveControlCardToDb(c);
        rebuildCachedStateAndTelemetry();

        JSONValue res = parseJSON("{}");
        res["ok"] = JSONValue(true);
        res["controller"] = buildControlCardJson(c);
        return HttpResponse.jsonVal(res);
    }

    if (req.path == "/api/control/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cid = jStr(p, "card_id");
        synchronized (g_ctrl_mutex) {
            ControlCard[] kept;
            foreach (c; g_controllers) if (c.card_id != cid) kept ~= c;
            g_controllers = kept;
        }
        execActiveSql(format("DELETE FROM sys_controllers WHERE card_id=%s;", sqlQuote(cid)));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/control/cmd" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cid = jStr(p, "card_id");
        string cmd = jStr(p, "cmd", "START");
        double seekT = jDouble(p, "seek_t", 0.0);
        stepProfileCard(cid, double.nan, cmd, seekT);
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/control/eval" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cid = jStr(p, "card_id");
        double pv = jDouble(p, "pv", 72.0);
        double sp = jDouble(p, "sp", 75.0);
        double outVal = stepPidCard(cid, pv, sp, 0.1);
        JSONValue rt = parseJSON("{}");
        synchronized (g_ctrl_mutex) {
            for (size_t i = 0; i < g_controllers.length; i++) {
                if (g_controllers[i].card_id == cid) {
                    rt = buildControlCardRuntimeJson(g_controllers[i]);
                    break;
                }
            }
        }
        JSONValue res = parseJSON("{}");
        res["ok"] = JSONValue(true);
        res["output"] = JSONValue(outVal);
        res["runtime"] = rt;
        return HttpResponse.jsonVal(res);
    }


    if ((req.path == "/api/cpp_package/save" || req.path == "/api/cpp_package/install_sys") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cname = jStr(p, "name", jStr(p, "sys_pkg")).strip();
        string hdrs = jStr(p, "headers_csv");
        string libs = jStr(p, "libs_flags");
        string spkg = jStr(p, "sys_pkg", cname);
        int en = jBool(p, "enabled", true) ? 1 : 0;
        string desc = jStr(p, "description");
        if (cname.length > 0) {
            execActiveSql(format(
                "INSERT OR REPLACE INTO sys_cpp_packages (name, headers_csv, libs_flags, sys_pkg, enabled, status, description) VALUES (%s, %s, %s, %s, %d, 'READY', %s);",
                sqlQuote(cname), sqlQuote(hdrs), sqlQuote(libs), sqlQuote(spkg), en, sqlQuote(desc)
            ));
            hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
            rebuildCachedStateAndTelemetry();
        }
        return HttpResponse.json(`{"ok":true}`);
    }

    if ((req.path == "/api/cpp_package/delete" || req.path == "/api/cpp_package/uninstall_sys") && req.method == "POST") {
        auto p = parseBodyJson(req);
        long id = jLong(p, "id", 0);
        string cname = jStr(p, "name", jStr(p, "sys_pkg")).strip();
        if (id > 0) execActiveSql(format("DELETE FROM sys_cpp_packages WHERE rowid=%d;", id));
        else if (cname.length > 0) execActiveSql(format("DELETE FROM sys_cpp_packages WHERE name=%s OR sys_pkg=%s;", sqlQuote(cname), sqlQuote(cname)));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // Terminal Exec route
    if (req.path == "/api/terminal/exec" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string cmd = jStr(p, "cmd").strip();
        ensureTermMutex();
        if (cmd.length > 0) {
            string cwdSnap;
            synchronized (g_term_mutex) {
                g_terminal_lines ~= ("$ " ~ cmd);
                cwdSnap = g_term_cwd;
            }
            if (cwdSnap.strip().length == 0 || !exists(cwdSnap)) {
                cwdSnap = WORKSPACE_ROOT;
            }
            string innerShell = "cd " ~ shQuote(cwdSnap) ~ " && " ~ cmd;
            string[] execArgs;
            if (exists("/usr/bin/timeout") || exists("/bin/timeout")) {
                execArgs = ["timeout", "-k", "2", "30s", "/bin/sh", "-c", innerShell ~ " 2>&1"];
            } else {
                execArgs = ["/bin/sh", "-c", innerShell ~ " 2>&1"];
            }
            auto proc = execute(execArgs);
            synchronized (g_term_mutex) {
                foreach (line; proc.output.split("\n")) {
                    if (line.length > 0) g_terminal_lines ~= line;
                }
                if (proc.status == 124 || proc.status == 137) {
                    g_terminal_lines ~= "[WARN] Command timed out after 30s limit.";
                }
                if (g_terminal_lines.length > 100) {
                    g_terminal_lines = g_terminal_lines[$ - 100 .. $];
                }
            }
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        JSONValue[] tl;
        synchronized (g_term_mutex) {
            foreach (line; g_terminal_lines) tl ~= JSONValue(line);
        }
        r["terminal_lines"] = JSONValue(tl);
        return HttpResponse.jsonVal(r);
    }


    // Edge AI & ML routes
    if (req.path == "/api/ai/tools") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["tools"] = buildAiToolsArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/ai/pull" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string act = jStr(p, "action", "check").toLower();
        string eng = jStr(p, "engine_type", "OLLAMA_LLM");
        string modelId = jStr(p, "model_id", "llama3.2");
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["statuses"] = buildAiEngineStatusesJson();
        r["message"] = JSONValue(format("Verified %s (%s) — Native Dlang & Linux runtime active", eng, act == "pull_ollama" ? modelId : act));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/ai/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string aname = jStr(p, "name").strip();
        if (aname.length == 0) return HttpResponse.json(`{"ok":false,"error":"AI profile name required"}`, 400);
        string origName = jStr(p, "original_name").strip();
        if (origName.length > 0 && origName.toLower() != aname.toLower()) {
            execActiveSql(format("DELETE FROM sys_ai_models WHERE lower(name)=lower(%s);", sqlQuote(origName)));
        }
        string etype = jStr(p, "engine_type", "OLLAMA_LLM");
        string ep = jStr(p, "endpoint", "http://127.0.0.1:11434");
        string mid = jStr(p, "model_id", "llama3.2");
        string akey = jStr(p, "api_key", "");
        if (akey.strip() == "***REDACTED***") {
            ensureAiMutex();
            synchronized (g_ai_mutex) {
                foreach (ref am; g_ai_models) {
                    if (am.name.toLower() == aname.toLower() || (origName.length > 0 && am.name.toLower() == origName.toLower())) {
                        akey = am.api_key;
                        break;
                    }
                }
            }
        }
        string sprompt = jStr(p, "system_prompt", "");
        string wglob = jStr(p, "watch_globals", "");
        string oglob = jStr(p, "output_global", "NONE");
        string tfam = jStr(p, "tool_family", "ALL");
        execActiveSql(format(
            "INSERT OR REPLACE INTO sys_ai_models (name, engine_type, endpoint, model_id, api_key, system_prompt, watch_globals, output_global, last_output, sample_count, model_blob_json, tool_family) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, 'READY', 0, '{}', %s);",
            sqlQuote(aname), sqlQuote(etype), sqlQuote(ep), sqlQuote(mid), sqlQuote(akey),
            sqlQuote(sprompt), sqlQuote(wglob), sqlQuote(oglob), sqlQuote(tfam)
        ));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/ai/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string aname = jStr(p, "name").strip();
        if (aname.length > 0) {
            execActiveSql(format("DELETE FROM sys_ai_models WHERE lower(name)=lower(%s);", sqlQuote(aname)));
            hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
            generateMechSdkFiles(true);
            rebuildCachedStateAndTelemetry();
        }
        return HttpResponse.json(`{"ok":true}`);
    }

    if ((req.path == "/api/ai/dispatch" || req.path == "/api/ai/run") && req.method == "POST") {
        auto p = parseBodyJson(req);
        string profName = jStr(p, "name", "alert_dispatcher");
        string cmdText = jStr(p, "command", jStr(p, "prompt", "Check current sensor reading")).strip();
        ulong t0 = monotonicNs();
        JSONValue[] toolCalls;

        // Deterministic natural-language / operator tool-call parser + Function Block dispatcher
        string lowCmd = cmdText.toLower();
        if (lowCmd.indexOf("target_temp_f") >= 0 || lowCmd.indexOf("target temperature") >= 0) {
            foreach (tok; lowCmd.split()) {
                string cleanTok = tok.strip();
                try {
                    double v = cleanTok.to!double;
                    if (v >= 30.0 && v <= 250.0) {
                        setGlobalValueFromString("target_temp_f", format("%g", v));
                        JSONValue tc = parseJSON("{}");
                        tc["tool"] = JSONValue("g.target_temp_f");
                        tc["badge"] = JSONValue(format("[GVL_WRITE -> g.target_temp_f = %g]", v));
                        tc["latency_ms"] = JSONValue(0.05);
                        JSONValue argsObj = parseJSON("{}");
                        argsObj["target_temp_f"] = JSONValue(v);
                        tc["arguments"] = argsObj;
                        tc["output"] = JSONValue(format("g.target_temp_f updated to %g", v));
                        toolCalls ~= tc;
                        break;
                    }
                } catch (Exception) {}
            }
        }

        string[] blockNames;
        synchronized (g_block_mutex) {
            foreach (ref b; g_blocks) blockNames ~= b.name;
        }
        foreach (bn; blockNames) {
            if (lowCmd.indexOf(bn.toLower()) >= 0) {
                ulong bt0 = monotonicNs();
                auto bRes = executeBlockByName(bn, "", null, false);
                double bMs = cast(double)(monotonicNs() - bt0) / 1_000_000.0;
                bMs = cast(long)(bMs * 100.0 + 0.5) / 100.0;
                JSONValue tc = parseJSON("{}");
                tc["tool"] = JSONValue(bn);
                tc["badge"] = JSONValue(format("[TOOL_CALL -> %s()]", bn));
                tc["latency_ms"] = JSONValue(bMs);
                tc["arguments"] = parseJSON("{}");
                tc["output"] = ("output" in bRes) ? bRes["output"] : JSONValue("OK");
                toolCalls ~= tc;
            }
        }

        const(char)* aiReplyPtr = mech_ai_ask(profName.toStringz(), cmdText.toStringz());
        string aiReply = aiReplyPtr !is null ? fromStringz(aiReplyPtr).idup : "OK";
        double totalMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        totalMs = cast(long)(totalMs * 100.0 + 0.5) / 100.0;

        JSONValue trace = parseJSON("{}");
        trace["ok"] = JSONValue(true);
        trace["profile"] = JSONValue(profName);
        trace["command"] = JSONValue(cmdText);
        trace["engine_mode"] = JSONValue("NATIVE_DLANG_DISPATCH");
        trace["latency_ms"] = JSONValue(totalMs);
        trace["reply"] = JSONValue(aiReply);
        trace["tool_calls"] = JSONValue(toolCalls);

        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["trace"] = trace;
        r["result"] = trace;
        return HttpResponse.jsonVal(r);
    }


    // Engineering Notes routes
    if (req.path == "/api/note/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string scopeStr = jStr(p, "scope", "GLOBAL");
        string targetStr = jStr(p, "target_name", "SYSTEM");
        string authorStr = jStr(p, "author", "admin");
        string contentStr = jStr(p, "content");
        if (contentStr.length > 0) {
            execActiveSql(format(
                "INSERT INTO sys_notes (scope, target_name, author, timestamp, content) VALUES (%s, %s, %s, %s, %s);",
                sqlQuote(scopeStr), sqlQuote(targetStr), sqlQuote(authorStr), sqlQuote(nowTimeStr()), sqlQuote(contentStr)
            ));
        }
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/note/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        long nid = jLong(p, "id", 0);
        if (nid > 0) execActiveSql(format("DELETE FROM sys_notes WHERE id=%d;", nid));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // GPS & Geofences routes
    if ((req.path == "/api/gps/config" || req.path == "/api/gps/sim_step") && req.method == "POST") {
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/gps/geofence/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string gname = jStr(p, "name", "geofence_1").strip();
        double clat = jDouble(p, "center_lat", 0.0);
        double clon = jDouble(p, "center_lon", 0.0);
        double rval = jDouble(p, "radius", jDouble(p, "radius_val", 500.0));
        string runit = jStr(p, "unit", jStr(p, "radius_unit", "ft"));
        double rm = (runit == "ft") ? (rval * 0.3048) : rval;
        string onEnt = jStr(p, "on_enter_block", "NONE");
        string onEx = jStr(p, "on_exit_block", "NONE");
        int en = jBool(p, "enabled", true) ? 1 : 0;
        execActiveSql(format(
            "INSERT OR REPLACE INTO sys_geofences (name, center_lat, center_lon, radius_m, radius_unit, radius_val, on_enter_block, on_exit_block, enabled, inside_state, trigger_count, last_event) VALUES (%s, %g, %g, %g, %s, %g, %s, %s, %d, 0, 0, 'NEVER');",
            sqlQuote(gname), clat, clon, rm, sqlQuote(runit), rval, sqlQuote(onEnt), sqlQuote(onEx), en
        ));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/gps/geofence/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        long gid = jLong(p, "id", 0);
        string gname = jStr(p, "name");
        if (gid > 0) execActiveSql(format("DELETE FROM sys_geofences WHERE id=%d;", gid));
        else if (gname.length > 0) execActiveSql(format("DELETE FROM sys_geofences WHERE name=%s;", sqlQuote(gname)));
        hydrateFromActiveDb(false); // Audit Pass 2: config-only reload (never reset live GVL/blocks/tasks)
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // =====================================================================
    // VISUAL PROCESS MAPPER (MULTI-STATION BUCKET-BRIGADE ORCHESTRATOR)
    // =====================================================================

    if (req.path == "/api/processes" && req.method == "GET") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id").strip();
        if (pid.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"process_id is required"}`, 400);
        }
        ensureProcessMapperMutex();
        ProcessDef savedDef;
        synchronized (g_proc_mutex) {
            ptrdiff_t foundIdx = -1;
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    foundIdx = cast(ptrdiff_t)i;
                    break;
                }
            }
            if (foundIdx >= 0) {
                auto cur = &g_processes[foundIdx];
                string newTitle = jStr(p, "title").strip();
                if (newTitle.length > 0) cur.title = newTitle;
                string newFam = jStr(p, "family").strip().toUpper();
                if (newFam.length > 0) cur.family = newFam;
                string newPfx = jStr(p, "token_prefix").strip().toUpper();
                if (newPfx.length > 0) cur.token_prefix = newPfx;
                string newState = jStr(p, "state").strip().toUpper();
                if (newState == "RUNNING" || newState == "PAUSED" || newState == "STOPPED") cur.state = newState;
                if ("mariadb_conn_id" in p) cur.mariadb_conn_id = jStr(p, "mariadb_conn_id").strip();
                if ("mariadb_table" in p) {
                    string mt = jStr(p, "mariadb_table").strip();
                    cur.mariadb_table = mt.length > 0 ? mt : (cur.process_id ~ "_trace");
                }
                if (("stations" in p && p["stations"].type == JSONType.array) || ("columns" in p && p["columns"].type == JSONType.array)) {
                    auto parsed = parseProcessDefFromJson(p);
                    cur.stations = parsed.stations;
                }
                if (("steps" in p && p["steps"].type == JSONType.array) || ("rows" in p && p["rows"].type == JSONType.array)) {
                    auto parsed = parseProcessDefFromJson(p);
                    cur.steps = parsed.steps;
                }
                sortProcessStepsLocked(*cur);
                refreshStationStatusesLocked(*cur);
                ensurePipelineDataFrameForProcess(*cur);
                syncProcessPipelineDataFrame(*cur);
                cur.updated_at = nowTimeStr();
                savedDef = *cur;
            } else {
                ProcessDef np = parseProcessDefFromJson(p);
                if (np.stations.length == 0) {
                    auto defTemplate = buildDefaultDoorWrapperProcess();
                    np.stations = defTemplate.stations.dup;
                    if (np.steps.length == 0) np.steps = defTemplate.steps.dup;
                }
                sortProcessStepsLocked(np);
                refreshStationStatusesLocked(np);
                ensurePipelineDataFrameForProcess(np);
                syncProcessPipelineDataFrame(np);
                g_processes ~= np;
                savedDef = np;
            }
        }
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["process"] = buildProcessDefJson(savedDef);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/load_demo" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string tid = jStr(p, "template_id", "multi_stage_orchestrator").strip();
        ProcessDef demoDef = loadDemoProcessTemplate(tid);
        flushDirtyRuntimeToSqlite();
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["process"] = buildProcessDefJson(demoDef);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id").strip();
        if (pid.length == 0) return HttpResponse.json(`{"ok":false,"error":"process_id is required"}`, 400);
        ensureProcessMapperMutex();
        string delFam = "";
        synchronized (g_proc_mutex) {
            ProcessDef[] kept;
            foreach (pr; g_processes) {
                if (pr.process_id.toLower() == pid.toLower()) {
                    delFam = pr.family.strip().toUpper();
                } else {
                    kept ~= pr;
                }
            }
            g_processes = kept;
        }
        string dfName = pid ~ "_pipeline";
        deleteDataFrameByName(dfName);
        deleteGlobalFromShm(dfName, delFam);
        deleteGlobalFromShm(dfName, "");
        execActiveSql(format("DELETE FROM sys_processes WHERE lower(process_id)=lower(%s);", sqlQuote(pid)));
        execActiveSql(format("DELETE FROM sys_dataframes WHERE lower(name)=lower(%s);", sqlQuote(dfName)));
        execActiveSql(format("DELETE FROM sys_globals WHERE lower(name)=lower(%s);", sqlQuote(dfName)));
        string lowPid = pid.toLower();
        if (lowPid == "multi_stage_orchestrator") {
            foreach (gn; ["stage_gate_ready", "units_completed", "active_units"]) {
                deleteGlobalFromShm(gn, "PROCESS");
                deleteGlobalFromShm(gn, "");
                execActiveSql(format("DELETE FROM sys_globals WHERE lower(name)=lower(%s);", sqlQuote(gn)));
            }
        } else if (lowPid == "thermal_zone_purge") {
            deleteGlobalFromShm("batches_completed", "THERMAL");
            deleteGlobalFromShm("batches_completed", "");
            execActiveSql("DELETE FROM sys_globals WHERE lower(name)='batches_completed';");
        } else if (lowPid == "door_wrapper_line") {
            foreach (gn; ["photo_eye", "doors_completed"]) {
                deleteGlobalFromShm(gn, "WRAPPER");
                deleteGlobalFromShm(gn, "");
                execActiveSql(format("DELETE FROM sys_globals WHERE lower(name)=lower(%s);", sqlQuote(gn)));
            }
        }
        if (delFam.length > 0 && delFam != "GENERAL") {
            bool famUsed = false;
            synchronized (g_proc_mutex) {
                foreach (ref pr; g_processes) {
                    if (pr.family.strip().toUpper() == delFam) { famUsed = true; break; }
                }
            }
            if (!famUsed) {
                synchronized (g_block_mutex) {
                    foreach (ref b; g_blocks) {
                        if (b.family.strip().toUpper() == delFam) { famUsed = true; break; }
                    }
                }
            }
            if (!famUsed && g_mech_shm !is null) {
                synchronized (g_gvl_mutex) {
                    auto rwm = ensureGlobalMetaRwMutex();
                    if (rwm !is null) rwm.reader.lock();
                    scope(exit) if (rwm !is null) rwm.reader.unlock();
                    uint count = g_mech_shm.header.num_globals;
                    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                    for (uint i = 0; i < count; i++) {
                        if (g_global_meta[i].name.length > 0 && normalizeFamilyStr(g_global_meta[i].family) == delFam) {
                            famUsed = true;
                            break;
                        }
                    }
                }
            }
            if (!famUsed) {
                synchronized (g_block_mutex) {
                    FamilyDef[] keptFams;
                    foreach (f; g_families) {
                        if (f.name.strip().toUpper() != delFam) keptFams ~= f;
                    }
                    g_families = keptFams;
                }
                execActiveSql(format("DELETE FROM sys_families WHERE upper(name)=%s;", sqlQuote(delFam)));
            }
        }
        generateMechSdkFiles(true);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/control" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "door_wrapper_line").strip();
        string action = jStr(p, "action", "RESUME").strip().toUpper();
        bool ok = controlProcessState(pid, action);
        if (!ok) {
            return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        }
        // Audit Pass 2: copy under g_proc_mutex, persist AFTER releasing it.
        // persistProcessDefToSqlite takes g_db_mutex; hydrateFromActiveDb holds g_db_mutex and
        // then takes g_proc_mutex -> proc->db here + db->proc there was an ABBA deadlock.
        ProcessDef ctlSnapshot;
        bool ctlFound = false;
        synchronized (g_proc_mutex) {
            foreach (ref pr; g_processes) {
                if (pr.process_id.toLower() == pid.toLower()) {
                    ctlSnapshot = pr;
                    // Element-wise copies so the 50 ms tick thread cannot mutate rows mid-serialize
                    ctlSnapshot.stations = pr.stations.dup;
                    ctlSnapshot.steps = pr.steps.dup;
                    ctlSnapshot.tokens = pr.tokens.dup;
                    ctlSnapshot.completed_tokens = pr.completed_tokens.dup;
                    ctlFound = true;
                    break;
                }
            }
        }
        if (ctlFound) persistProcessDefToSqlite(ctlSnapshot);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/spawn" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "door_wrapper_line").strip();
        string tid = jStr(p, "token_id", "").strip();
        bool queueIfBusy = jBool(p, "queue_if_busy", true);
        string spawnedId, stateOut, errMsg;
        bool ok = spawnProcessToken(pid, tid, queueIfBusy, spawnedId, stateOut, errMsg);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(ok);
        if (!ok) r["error"] = JSONValue(errMsg);
        r["token_id"] = JSONValue(spawnedId);
        r["token_state"] = JSONValue(stateOut);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r, ok ? 200 : 400);
    }

    if (req.path == "/api/process/station/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "door_wrapper_line").strip();
        string colId = jStr(p, "col_id").strip();
        string devId = jStr(p, "device_id").strip();
        string stName = jStr(p, "name").strip();
        string ipAddr = jStr(p, "ip_address", "127.0.0.1").strip();
        string iconType = jStr(p, "icon_type", "plc").strip().toLower();
        if (stName.length == 0) stName = devId.length ? devId : "Station";
        if (colId.length == 0) {
            string slug = "";
            foreach (char c; stName.toLower()) {
                if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) slug ~= c;
                else if (slug.length == 0 || slug[$-1] != '_') slug ~= '_';
            }
            colId = "col_" ~ (slug.length > 0 ? slug : "station");
        }
        ensureProcessMapperMutex();
        ProcessDef savedDef;
        bool found = false;
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    found = true;
                    auto pr = &g_processes[i];
                    bool updated = false;
                    for (size_t s = 0; s < pr.stations.length; s++) {
                        if (pr.stations[s].col_id == colId) {
                            pr.stations[s].device_id = devId;
                            pr.stations[s].name = stName;
                            pr.stations[s].ip_address = ipAddr.length ? ipAddr : "127.0.0.1";
                            pr.stations[s].icon_type = iconType.length ? iconType : "plc";
                            updated = true;
                            break;
                        }
                    }
                    if (!updated) {
                        ProcessStation ns;
                        ns.col_id = colId;
                        ns.device_id = devId;
                        ns.name = stName;
                        ns.ip_address = ipAddr.length ? ipAddr : "127.0.0.1";
                        ns.icon_type = iconType.length ? iconType : "plc";
                        ns.status = "FREE";
                        ns.status_detail = "FREE";
                        pr.stations ~= ns;
                    }
                    refreshStationStatusesLocked(*pr);
                    pr.updated_at = nowTimeStr();
                    savedDef = *pr;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/station/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "door_wrapper_line").strip();
        string colId = jStr(p, "col_id").strip();
        ensureProcessMapperMutex();
        ProcessDef savedDef;
        bool found = false;
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    found = true;
                    auto pr = &g_processes[i];
                    ProcessStation[] keptSt;
                    foreach (st; pr.stations) {
                        if (st.col_id != colId) keptSt ~= st;
                    }
                    pr.stations = keptSt;
                    refreshStationStatusesLocked(*pr);
                    pr.updated_at = nowTimeStr();
                    savedDef = *pr;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/step/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "multi_stage_orchestrator").strip();
        int stepNum = cast(int)jLong(p, "step_num", 10);
        int origStepNum = cast(int)jLong(p, "orig_step_num", stepNum);
        string colId = jStr(p, "column_id").strip();
        string origColId = jStr(p, "orig_column_id", colId).strip();
        bool isEdit = jBool(p, "is_edit", false);
        string rowId = jStr(p, "row_id").strip();
        string label = jStr(p, "label").strip();
        if (label.length == 0) label = jStr(p, "title").strip();
        string rpcCmd = jStr(p, "rpc_command").strip();
        string advMode = jStr(p, "advance_mode", "TIMER").strip().toUpper();
        if (advMode != "ACK" && advMode != "TIMER" && advMode != "GLOBAL_COND") advMode = "TIMER";
        string condExpr = jStr(p, "condition_expr").strip();
        long durMs = jLong(p, "duration_ms", 1000);
        long toMs = jLong(p, "timeout_ms", 10000);

        ensureProcessMapperMutex();
        ProcessDef savedDef;
        bool found = false;
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    found = true;
                    auto pr = &g_processes[i];
                    if (colId.length == 0 && pr.stations.length > 0) colId = pr.stations[0].col_id;
                    if (origColId.length == 0) origColId = colId;
                    rowId = format("step_%d_%s", stepNum, colId);

                    bool updated = false;
                    for (size_t rIdx = 0; rIdx < pr.steps.length; rIdx++) {
                        bool matchExisting = false;
                        if (isEdit) {
                            matchExisting = (pr.steps[rIdx].step_num == origStepNum && pr.steps[rIdx].column_id == origColId);
                        } else {
                            matchExisting = (pr.steps[rIdx].step_num == stepNum && pr.steps[rIdx].column_id == colId);
                        }
                        if (matchExisting) {
                            pr.steps[rIdx].row_id = rowId;
                            pr.steps[rIdx].step_num = stepNum;
                            pr.steps[rIdx].column_id = colId;
                            pr.steps[rIdx].label = label;
                            pr.steps[rIdx].rpc_command = rpcCmd;
                            pr.steps[rIdx].advance_mode = advMode;
                            pr.steps[rIdx].condition_expr = condExpr;
                            pr.steps[rIdx].duration_ms = durMs;
                            pr.steps[rIdx].timeout_ms = toMs;
                            updated = true;
                            break;
                        }
                    }
                    if (!updated) {
                        ProcessStepRow nr;
                        nr.row_id = rowId;
                        nr.step_num = stepNum;
                        nr.column_id = colId;
                        nr.label = label;
                        nr.rpc_command = rpcCmd;
                        nr.advance_mode = advMode;
                        nr.condition_expr = condExpr;
                        nr.duration_ms = durMs;
                        nr.timeout_ms = toMs;
                        pr.steps ~= nr;
                    }
                    sortProcessStepsLocked(*pr);
                    refreshStationStatusesLocked(*pr);
                    pr.updated_at = nowTimeStr();
                    savedDef = *pr;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/step/delete" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "multi_stage_orchestrator").strip();
        string rowId = jStr(p, "row_id").strip();
        long stepNum = jLong(p, "step_num", -1);
        string colId = jStr(p, "column_id").strip();
        bool reseq = jBool(p, "resequence", false);
        ensureProcessMapperMutex();
        ProcessDef savedDef;
        bool found = false;
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    found = true;
                    auto pr = &g_processes[i];
                    ProcessStepRow[] keptSteps;
                    foreach (st; pr.steps) {
                        if (colId.length > 0 && stepNum >= 0) {
                            if (st.step_num == stepNum && st.column_id == colId) continue;
                        } else if (rowId.length > 0 && st.row_id == rowId) {
                            continue;
                        } else if (colId.length == 0 && stepNum >= 0 && st.step_num == stepNum) {
                            continue;
                        }
                        keptSteps ~= st;
                    }
                    pr.steps = keptSteps;
                    if (reseq || (stepNum >= 0 && getCardIndicesForStepNumLocked(*pr, cast(int)stepNum).length == 0)) {
                        resequenceProcessStepsLocked(*pr);
                    } else {
                        sortProcessStepsLocked(*pr);
                    }
                    refreshStationStatusesLocked(*pr);
                    pr.updated_at = nowTimeStr();
                    savedDef = *pr;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/process/reorder" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string pid = jStr(p, "process_id", "multi_stage_orchestrator").strip();
        string action = jStr(p, "action", "move_card").strip().toLower();
        int srcStep = cast(int)jLong(p, "src_step_num", -1);
        string srcCol = jStr(p, "src_col_id", jStr(p, "src_column_id")).strip();
        int dstStep = cast(int)jLong(p, "target_step_num", jLong(p, "dst_step_num", -1));
        string dstCol = jStr(p, "target_col_id", jStr(p, "dst_col_id", jStr(p, "target_column_id"))).strip();
        int insertIdx = cast(int)jLong(p, "insert_index", -1);
        bool isCopy = (action == "copy_card") || jBool(p, "copy", false);

        ensureProcessMapperMutex();
        ProcessDef savedDef;
        bool found = false;
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    found = true;
                    auto pr = &g_processes[i];
                    sortProcessStepsLocked(*pr);

                    if (action == "reorder_stations" || action == "move_station") {
                        if ("col_ids" in p && p["col_ids"].type == JSONType.array) {
                            ProcessStation[] reordered;
                            foreach (cidVal; p["col_ids"].array) {
                                if (cidVal.type != JSONType.string) continue;
                                string cid = cidVal.str.strip();
                                foreach (st; pr.stations) {
                                    if (st.col_id == cid) { reordered ~= st; break; }
                                }
                            }
                            foreach (st; pr.stations) {
                                bool seen = false;
                                foreach (rSt; reordered) {
                                    if (rSt.col_id == st.col_id) { seen = true; break; }
                                }
                                if (!seen) reordered ~= st;
                            }
                            if (reordered.length == pr.stations.length) pr.stations = reordered;
                        } else if (srcCol.length > 0) {
                            ptrdiff_t sIdx = -1;
                            ptrdiff_t dIdx = -1;
                            for (size_t s = 0; s < pr.stations.length; s++) {
                                if (pr.stations[s].col_id == srcCol) sIdx = cast(ptrdiff_t)s;
                                if (dstCol.length > 0 && pr.stations[s].col_id == dstCol) dIdx = cast(ptrdiff_t)s;
                            }
                            if (dIdx < 0 && insertIdx >= 0) dIdx = insertIdx;
                            if (sIdx >= 0 && dIdx >= 0 && sIdx != dIdx) {
                                auto movingSt = pr.stations[sIdx];
                                ProcessStation[] without;
                                for (size_t s = 0; s < pr.stations.length; s++) {
                                    if (cast(ptrdiff_t)s != sIdx) without ~= pr.stations[s];
                                }
                                if (dIdx > cast(ptrdiff_t)without.length) dIdx = cast(ptrdiff_t)without.length;
                                pr.stations = without[0 .. dIdx] ~ [movingSt] ~ without[dIdx .. $];
                            }
                        }
                        sortProcessStepsLocked(*pr);
                    } else if (action == "insert_card_between") {
                        ptrdiff_t srcCardIdx = -1;
                        for (size_t k = 0; k < pr.steps.length; k++) {
                            if (pr.steps[k].step_num == srcStep && pr.steps[k].column_id == srcCol) {
                                srcCardIdx = cast(ptrdiff_t)k;
                                break;
                            }
                        }
                        if (srcCardIdx >= 0) {
                            ProcessStepRow movingCard = pr.steps[srcCardIdx];
                            if (dstCol.length > 0) movingCard.column_id = dstCol;

                            int[] stepNums = getDistinctStepNumsLocked(*pr);
                            ProcessStepRow[][] groups;
                            foreach (sNum; stepNums) {
                                ProcessStepRow[] grp;
                                foreach (st; pr.steps) {
                                    if (st.step_num == sNum) {
                                        if (!isCopy && st.step_num == srcStep && st.column_id == srcCol) continue;
                                        grp ~= st;
                                    }
                                }
                                groups ~= grp;
                            }

                            ProcessStepRow[][] cleanGroups;
                            int targetIns = insertIdx < 0 ? cast(int)groups.length : insertIdx;
                            for (size_t g = 0; g < groups.length; g++) {
                                if (groups[g].length == 0) {
                                    if (cast(int)g < targetIns) targetIns--;
                                    continue;
                                }
                                cleanGroups ~= groups[g];
                            }
                            if (targetIns < 0) targetIns = 0;
                            if (targetIns > cast(int)cleanGroups.length) targetIns = cast(int)cleanGroups.length;

                            ProcessStepRow[][] finalGroups = cleanGroups[0 .. targetIns] ~ [[movingCard]] ~ cleanGroups[targetIns .. $];
                            ProcessStepRow[] rebuilt;
                            foreach (gIdx, ref grp; finalGroups) {
                                int newNum = cast(int)((gIdx + 1) * 10);
                                foreach (card; grp) {
                                    card.step_num = newNum;
                                    card.row_id = format("step_%d_%s", newNum, card.column_id);
                                    rebuilt ~= card;
                                }
                            }
                            pr.steps = rebuilt;
                            resequenceProcessStepsLocked(*pr);
                        }
                    } else if (action == "move_row" || action == "insert_row_between") {
                        int[] stepNums = getDistinctStepNumsLocked(*pr);
                        ptrdiff_t srcG = -1;
                        ptrdiff_t dstG = -1;
                        ProcessStepRow[][] groups;
                        foreach (gIdx, sNum; stepNums) {
                            if (sNum == srcStep) srcG = cast(ptrdiff_t)gIdx;
                            if (sNum == dstStep) dstG = cast(ptrdiff_t)gIdx;
                            ProcessStepRow[] grp;
                            foreach (st; pr.steps) {
                                if (st.step_num == sNum) grp ~= st;
                            }
                            groups ~= grp;
                        }
                        if (srcG >= 0 && srcG < cast(ptrdiff_t)groups.length) {
                            ProcessStepRow[] movingGrp = groups[srcG].dup;
                            ProcessStepRow[][] without;
                            if (isCopy) {
                                without = groups.dup;
                            } else {
                                for (size_t g = 0; g < groups.length; g++) {
                                    if (cast(ptrdiff_t)g != srcG) without ~= groups[g];
                                }
                            }
                            ptrdiff_t targetIns = insertIdx;
                            if (targetIns >= 0) {
                                if (!isCopy && srcG < targetIns) targetIns--;
                            } else if (dstG >= 0) {
                                targetIns = dstG;
                            } else {
                                targetIns = cast(ptrdiff_t)without.length;
                            }
                            if (targetIns < 0) targetIns = 0;
                            if (targetIns > cast(ptrdiff_t)without.length) targetIns = cast(ptrdiff_t)without.length;

                            ProcessStepRow[][] finalGroups = without[0 .. targetIns] ~ [movingGrp] ~ without[targetIns .. $];
                            ProcessStepRow[] rebuilt;
                            foreach (gIdx, ref grp; finalGroups) {
                                int newNum = cast(int)((gIdx + 1) * 10);
                                foreach (card; grp) {
                                    card.step_num = newNum;
                                    card.row_id = format("step_%d_%s", newNum, card.column_id);
                                    rebuilt ~= card;
                                }
                            }
                            pr.steps = rebuilt;
                            resequenceProcessStepsLocked(*pr);
                        }
                    } else {
                        // Default: move_card or copy_card between cells (srcStep, srcCol) -> (dstStep, dstCol)
                        if (dstCol.length == 0) dstCol = srcCol;
                        if (dstStep <= 0) dstStep = srcStep;
                        ptrdiff_t srcIdx = -1;
                        ptrdiff_t dstIdx = -1;
                        for (size_t k = 0; k < pr.steps.length; k++) {
                            if (pr.steps[k].step_num == srcStep && pr.steps[k].column_id == srcCol) {
                                srcIdx = cast(ptrdiff_t)k;
                            }
                            if (pr.steps[k].step_num == dstStep && pr.steps[k].column_id == dstCol) {
                                dstIdx = cast(ptrdiff_t)k;
                            }
                        }
                        if (srcIdx >= 0 && !(srcStep == dstStep && srcCol == dstCol && !isCopy)) {
                            if (isCopy) {
                                ProcessStepRow cloned = pr.steps[srcIdx];
                                cloned.step_num = dstStep;
                                cloned.column_id = dstCol;
                                cloned.row_id = format("step_%d_%s", dstStep, dstCol);
                                if (dstIdx >= 0) {
                                    pr.steps[dstIdx] = cloned;
                                } else {
                                    pr.steps ~= cloned;
                                }
                                sortProcessStepsLocked(*pr);
                            } else {
                                if (dstIdx >= 0) {
                                    // Occupied cell -> swap the two cards!
                                    pr.steps[srcIdx].step_num = dstStep;
                                    pr.steps[srcIdx].column_id = dstCol;
                                    pr.steps[srcIdx].row_id = format("step_%d_%s", dstStep, dstCol);
                                    pr.steps[dstIdx].step_num = srcStep;
                                    pr.steps[dstIdx].column_id = srcCol;
                                    pr.steps[dstIdx].row_id = format("step_%d_%s", srcStep, srcCol);
                                    sortProcessStepsLocked(*pr);
                                } else {
                                    // Empty cell -> move card to (dstStep, dstCol)
                                    pr.steps[srcIdx].step_num = dstStep;
                                    pr.steps[srcIdx].column_id = dstCol;
                                    pr.steps[srcIdx].row_id = format("step_%d_%s", dstStep, dstCol);
                                    sortProcessStepsLocked(*pr);
                                    if (getCardIndicesForStepNumLocked(*pr, srcStep).length == 0) {
                                        resequenceProcessStepsLocked(*pr);
                                    }
                                }
                            }
                        }
                    }

                    refreshStationStatusesLocked(*pr);
                    syncProcessPipelineDataFrame(*pr);
                    pr.updated_at = nowTimeStr();
                    savedDef = *pr;
                    break;
                }
            }
        }
        if (!found) return HttpResponse.json(`{"ok":false,"error":"Process not found"}`, 404);
        persistProcessDefToSqlite(savedDef);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["process"] = buildProcessDefJson(savedDef);
        r["processes"] = buildProcessesArrayJson();
        return HttpResponse.jsonVal(r);
    }


    matched = false;
    return HttpResponse.init;
}
