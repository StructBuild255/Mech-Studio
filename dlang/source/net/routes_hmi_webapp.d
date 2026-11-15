module net.routes_hmi_webapp;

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
import hal_io;
import block_compiler;
import scheduler;
import webapp_hmi;
import process_mapper;
import db;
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


bool isGlobalBoundInHmi(string gname) {
    synchronized (g_hmi_mutex) {
        return isTagBoundInHmiConfig(g_hmi_cfg, gname);
    }
}

bool isGlobalWritableByHmiWidget(string gname) {
    string rawTrim = gname.strip();
    if (rawTrim.length == 0) return false;
    bool isPeer = rawTrim.toLower().startsWith("peer:");
    string effectiveCheckName = rawTrim;
    if (!isPeer) {
        string fn, vn;
        splitGlobalPath(rawTrim, fn, vn);
        int slot = -1;
        if (fn.length > 0) {
            slot = getGlobalSlotIndexStrict(fn, vn);
        } else {
            slot = getGlobalSlotIndexStrict("GENERAL", vn);
            if (slot >= 0) {
                effectiveCheckName = "GENERAL." ~ vn;
            } else {
                // Allow unambiguous single-slot match ONLY if exactly one slot owns `vn` and the widget itself was configured bare
                int matchCount = 0;
                int singleSlot = -1;
                string singleFam = "";
                uint totalSlots = g_mech_shm !is null ? g_mech_shm.header.num_globals : 0;
                if (totalSlots > g_global_meta.length) totalSlots = cast(uint)g_global_meta.length;
                for (uint i = 0; i < totalSlots; i++) {
                    auto gm = getGlobalMetaSnapshot(cast(int)i);
                    if (gm.name.toLower() == vn.toLower()) {
                        matchCount++;
                        singleSlot = cast(int)i;
                        singleFam = gm.family;
                    }
                }
                if (matchCount == 1) {
                    slot = singleSlot;
                    // Keep effectiveCheckName bare so ONLY a bare widget (not a scoped widget on another family) can match
                    effectiveCheckName = vn;
                }
            }
        }
        if (slot < 0 || slot >= cast(int)g_global_meta.length) return false;
        if (g_mech_shm !is null && g_mech_shm.globals[slot].read_only != 0) return false;
        string sc = normalizeAccessScope(getGlobalMetaSnapshot(slot).access_scope);
        if (sc != "read_write") return false;
    }
    synchronized (g_hmi_mutex) {
        return isTagWritableByHmiConfig(g_hmi_cfg, effectiveCheckName);
    }
}

bool isQueueBoundInHmi() {
    synchronized (g_hmi_mutex) {
        return isQueueWidgetBoundInHmiConfig(g_hmi_cfg);
    }
}

bool isBlockBoundInHmi(string bname) {
    synchronized (g_hmi_mutex) {
        return isBlockBoundInHmiConfig(g_hmi_cfg, bname);
    }
}

HttpResponse serveHmiFramePng() {
    if (exists(MECH_HMI_FRAME_SHM_PATH) && isFile(MECH_HMI_FRAME_SHM_PATH)) {
        try {
            HttpResponse r;
            r.status = 200;
            r.contentType = "image/png";
            r.bodyBytes = cast(ubyte[])readFileBytes(MECH_HMI_FRAME_SHM_PATH);
            return r;
        } catch (Exception) {}
    }
    return HttpResponse.json(`{"ok":false,"error":"No Raylib frame available"}`, 404);
}

HttpResponse serveHmiScreensJson() {
    JSONValue h;
    synchronized (g_hmi_mutex) {
        normalizeHmiConfig(g_hmi_cfg);
        h = g_hmi_cfg;
    }
    JSONValue copyH = parseJSON(h.toString());
    copyH["full_code"] = JSONValue(generateRaylibPythonCode());
    JSONValue r = parseJSON("{}");
    r["ok"] = JSONValue(true);
    r["hmi"] = copyH;
    r["screens"] = JSONValue([copyH]);
    return HttpResponse.jsonVal(r);
}

JSONValue buildBridgeLiveStateJson(bool includePrivateGlobals = false) {
    JSONValue gtAll;
    buildGlobalsArrayAndTelemetry(gtAll);
    JSONValue gt = parseJSON("{}");
    JSONValue gmap = parseJSON("{}");
    if (gtAll.type == JSONType.object) {
        foreach (k, v; gtAll.object) {
            if (!includePrivateGlobals) {
                int idx = getGlobalSlotIndex(k);
                if (idx >= 0 && idx < cast(int)g_global_meta.length) {
                    string acc = normalizeAccessScope(getGlobalMetaSnapshot(idx).access_scope);
                    if (acc == "private" && !isGlobalBoundInHmi(k)) {
                        continue;
                    }
                }
            }
            gt[k] = v;
            if ("live_value" in v) gmap[k] = v["live_value"];
        }
    }
    string hmiOri = "NORMAL";
    long hmiRot = 0;
    JSONValue hmiLite = parseJSON("{}");
    string[] peerHmiTags;
    synchronized (g_hmi_mutex) {
        if (g_hmi_cfg.type == JSONType.object) {
            if ("orientation" in g_hmi_cfg && g_hmi_cfg["orientation"].type == JSONType.string) hmiOri = g_hmi_cfg["orientation"].str;
            if ("rotation" in g_hmi_cfg && g_hmi_cfg["rotation"].type == JSONType.integer) hmiRot = g_hmi_cfg["rotation"].integer;
            foreach (k, v; g_hmi_cfg.object) {
                if (k == "full_code" || k == "custom_code") continue;
                hmiLite[k] = v;
            }
            if ("widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                foreach (w; g_hmi_cfg["widgets"].array) {
                    if (w.type != JSONType.object) continue;
                    foreach (gk; ["bind_global", "bound_global", "write_global", "target_global", "watch_global"]) {
                        string gv = jStr(w, gk).strip();
                        if (gv.toLower().startsWith("peer:")) peerHmiTags ~= gv;
                    }
                }
            }
        }
    }
    // Non-blocking <50 us read from g_peer_tag_shadow (/dev/shm/mech_peer_shadow) — ZERO inline network calls!
    foreach (ptag; peerHmiTags) {
        if (ptag in gmap) continue;
        string pNode, pVar;
        if (parsePeerTagBinding(ptag, pNode, pVar)) {
            PeerShadowSnapshot snap = lookupPeerShadow(pNode, pVar);
            bool isStale = (!snap.found || snap.stale || !snap.online);
            string sVal = snap.found ? snap.val_str : "";
            gmap[ptag] = JSONValue(sVal);
            JSONValue pgt = parseJSON("{}");
            pgt["value"] = JSONValue(sVal);
            pgt["live_value"] = JSONValue(sVal);
            pgt["stale"] = JSONValue(isStale);
            pgt["age_ms"] = JSONValue(cast(long)snap.age_ms);
            pgt["online"] = JSONValue(snap.online);
            pgt["quality"] = JSONValue(isStale ? "STALE" : "GOOD");
            gt[ptag] = pgt;
        }
    }
    JSONValue r = parseJSON("{}");
    r["ok"] = JSONValue(true);
    r["globals_map"] = gmap;
    r["globals_telemetry"] = gt;
    r["hmi_orientation"] = JSONValue(hmiOri);
    r["hmi_rotation"] = JSONValue(hmiRot);
    r["hmi_cfg"] = hmiLite;
    r["tick_count"] = JSONValue(cast(long)g_tick_count);
    {
        import runtime.job_queue : getQueueRevision;
        r["queue_rev"] = JSONValue(cast(long)getQueueRevision());
    }
    r["cyclic_enabled"] = JSONValue(g_cyclic_enabled);
    return r;
}

bool tryServeWebAppVirtualFile(string reqPath, out HttpResponse resp) {
    string rawJson;
    ensureWebappMutex();
    synchronized (g_webapp_mutex) {
        rawJson = g_webapp.files_json.strip();
    }
    if (rawJson.length <= 2) return false;
    try {
        auto fj = parseJSON(rawJson);
        if (fj.type != JSONType.object) return false;
        string[] candidates = [reqPath];
        if (reqPath.startsWith("/app/") && reqPath.length > 5) {
            candidates ~= reqPath[4 .. $];
            candidates ~= reqPath[5 .. $];
        } else if (reqPath.startsWith("/") && reqPath.length > 1) {
            candidates ~= reqPath[1 .. $];
            candidates ~= "/app" ~ reqPath;
        }
        foreach (cand; candidates) {
            if (auto valPtr = cand in fj.object) {
                string content = (valPtr.type == JSONType.string) ? valPtr.str : valPtr.toString();
                resp.status = 200;
                resp.contentType = guessMimeType(cand);
                resp.bodyBytes = cast(ubyte[])content.dup;
                return true;
            }
        }
    } catch (Exception) {}
    return false;
}

HttpResponse handleBridgeAndPortalRoute(ref HttpRequest req, bool isDedicatedWebPort) {
    ensureWebappMutex();
    bool webappEnabled = true;
    string webappAuthMode = "OPEN";
    synchronized (g_webapp_mutex) {
        g_webapp.request_count++;
        g_webapp.last_client_ip = req.clientIp;
        webappEnabled = g_webapp.enabled;
        webappAuthMode = g_webapp.auth_mode.strip().toUpper();
    }

    if (isDedicatedWebPort && !webappEnabled) {
        return HttpResponse.json(`{"ok":false,"error":"Web Operator Portal (:12001) is disabled"}`, 403);
    }

    if (req.method != "GET" && req.method != "HEAD" && req.method != "OPTIONS" && isCrossSiteCsrfRequest(req)) {
        return HttpResponse.json(`{"ok":false,"error":"Blocked cross-origin CSRF request"}`, 403);
    }

    bool webappRequiresRbac = isDedicatedWebPort && webappAuthMode.length > 0 && webappAuthMode != "OPEN";
    if (webappRequiresRbac) {
        int portalRole = (req.method == "GET" || req.method == "HEAD" || req.method == "OPTIONS") ? ROLE_READONLY : ROLE_OPERATOR;
        string portalErr;
        int portalCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, false, portalErr, portalCode, portalRole)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(portalErr).toString()), portalCode);
        }
    }

    string dummyErr;
    int dummyCode = 200;
    bool isFullStudioAdmin = !isDedicatedWebPort && isAuthenticatedFleetOrLocalSession(req, true, dummyErr, dummyCode);

    if (req.path == "/_mech/bridge.js") {
        HttpResponse r;
        r.status = 200;
        r.contentType = "application/javascript; charset=utf-8";
        r.bodyBytes = cast(ubyte[])generateMechBridgeJs().dup;
        return r;
    }
    if (req.path == "/_mech/state" || req.path == "/api/webapp/public_state") {
        if (!isDedicatedWebPort && !isFullStudioAdmin) {
            string authErr;
            int authCode = 401;
            if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        }
        return HttpResponse.jsonVal(buildBridgeLiveStateJson(isFullStudioAdmin));
    }
    if (req.path == "/_mech/gvl/set" || req.path == "/api/gvl/set" || req.path == "/api/globals/set" || req.path == "/api/global/set") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        if (!isDedicatedWebPort && !isFullStudioAdmin) {
            string authErr;
            int authCode = 401;
            if (!isAuthenticatedFleetRpcRequest(req, authErr, authCode)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        }
        string dummyWriteErr;
        int dummyWriteCode = 200;
        bool hasOperatorStudioAuth = !isDedicatedWebPort && (isFullStudioAdmin || isAuthenticatedFleetOrLocalSession(req, false, dummyWriteErr, dummyWriteCode, ROLE_OPERATOR));
        auto canWriteGlobal = (string gname) {
            if (hasOperatorStudioAuth) return true;
            if (isDedicatedWebPort) {
                return isGlobalWritableByHmiWidget(gname);
            }
            string fn, vn;
            splitGlobalPath(gname, fn, vn);
            int slot = fn.length ? getGlobalSlotIndexStrict(fn, vn) : getGlobalSlotIndex(vn);
            if (slot < 0) slot = getGlobalSlotIndex(gname);
            if (slot >= 0 && slot < cast(int)g_global_meta.length) {
                return normalizeAccessScope(getGlobalMetaSnapshot(slot).access_scope) == "read_write";
            }
            return false;
        };
        auto p = parseBodyJson(req);
        if ("values" in p && p["values"].type == JSONType.object) {
            foreach (k, v; p["values"].object) {
                if (!canWriteGlobal(k)) {
                    return HttpResponse.json(format(`{"ok":false,"error":"Global '%s' is not unlocked for external or HMI write access"}`, k), 403);
                }
            }
            foreach (k, v; p["values"].object) {
                string vs = v.type == JSONType.string ? v.str : v.toString();
                setGlobalValueFromString(k, vs);
            }
            mech_hal_sync_io();
            return HttpResponse.json(`{"ok":true}`);
        }
        string name = jStr(p, "name");
        string valStr = jStr(p, "value");
        if (name.length == 0) return HttpResponse.json(`{"ok":false,"error":"Missing global name"}`, 400);
        if (!canWriteGlobal(name)) {
            return HttpResponse.json(format(`{"ok":false,"error":"Global '%s' is not unlocked for external or HMI write access"}`, name), 403);
        }
        setGlobalValueFromString(name, valStr);
        mech_hal_sync_io();
        int idx = getGlobalSlotIndex(name);
        string curVal = valStr;
        if (idx >= 0 && g_mech_shm !is null) {
            char[240] sbuf;
            shmReadSlotStr(&g_mech_shm.globals[idx], sbuf.ptr, sbuf.sizeof);
            curVal = fromStringz(sbuf.ptr).idup;
        }
        JSONValue res = parseJSON("{}");
        res["ok"] = JSONValue(true);
        res["name"] = JSONValue(name);
        res["value"] = JSONValue(curVal);
        return HttpResponse.jsonVal(res);
    }
    if (req.path == "/api/hmi/frame.png" && req.method == "GET") {
        return serveHmiFramePng();
    }
    if ((req.path == "/api/hmi" || req.path == "/api/hmi/screens") && req.method == "GET") {
        return serveHmiScreensJson();
    }
    if (req.path == "/_mech/call" || req.path == "/api/blocks/execute" || req.path == "/api/block/run") {
        return handleBlockRunRequest(req, isDedicatedWebPort, isFullStudioAdmin);
    }
    if (req.path == "/api/queue" || req.path.startsWith("/api/queue/") ||
        req.path == "/_mech/queue" || req.path.startsWith("/_mech/queue/")) {
        int reqRole = (req.method == "GET" || req.method == "HEAD") ? ROLE_READONLY : ROLE_OPERATOR;
        if (!isDedicatedWebPort && !isFullStudioAdmin) {
            string authErr;
            int authCode = 401;
            if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode, reqRole)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        } else if (isDedicatedWebPort && req.method != "GET" && req.method != "HEAD") {
            string qAuthErr;
            int qAuthCode = 401;
            bool hasQueueOpAuth = isAuthenticatedFleetOrLocalSession(req, false, qAuthErr, qAuthCode, ROLE_OPERATOR);
            if (!hasQueueOpAuth && !isQueueBoundInHmi()) {
                return HttpResponse.json(`{"ok":false,"error":"Job queue mutations on :12001 require an active HMI job_table widget or OPERATOR authentication"}`, 403);
            }
        }
        string subAct = "";
        if (req.path.startsWith("/api/queue/")) subAct = req.path["/api/queue/".length .. $];
        else if (req.path.startsWith("/_mech/queue/")) subAct = req.path["/_mech/queue/".length .. $];

        import runtime.job_queue : handleQueueHttpPayload;
        int qStatus = 200;
        JSONValue qBody = (req.method == "POST") ? parseBodyJson(req) : JSONValue.init;
        JSONValue qRes = handleQueueHttpPayload(subAct, req.method, qBody, qStatus);
        if (req.method == "POST" && qStatus == 200) {
            invalidateCachedStateAndTelemetry();
        }
        return HttpResponse.jsonVal(qRes, qStatus);
    }
    if (req.path == "/_mech/hmi/action" || req.path == "/api/hmi/action") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"POST required"}`, 405);
        }
        if (!isDedicatedWebPort && !isFullStudioAdmin) {
            string authErr;
            int authCode = 401;
            if (!isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
            }
        }
        auto p = parseBodyJson(req);
        string act = jStr(p, "action").strip().toLower();
        string wid = jStr(p, "id").strip();
        JSONValue wObj = parseJSON("{}");
        if (wid.length > 0) {
            synchronized (g_hmi_mutex) {
                if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                    foreach (w; g_hmi_cfg["widgets"].array) {
                        if (w.type == JSONType.object && jStr(w, "id") == wid) {
                            wObj = w;
                            break;
                        }
                    }
                }
            }
        }
        if (wObj.type == JSONType.object && wObj.object.length == 0 && isFullStudioAdmin && "widget" in p && p["widget"].type == JSONType.object) {
            wObj = p["widget"];
            if (wid.length == 0) wid = jStr(wObj, "id").strip();
        }

        bool explicitWriteGlobal = (jStr(p, "bind_global", jStr(p, "bound_global", jStr(p, "name"))).strip().length > 0)
            || (wObj.type == JSONType.object && jStr(wObj, "write_global").strip().length > 0);
        string gname = jStr(p, "bind_global", jStr(p, "bound_global", jStr(p, "name"))).strip();
        if (gname.length == 0 && wObj.type == JSONType.object) {
            gname = jStr(wObj, "write_global", jStr(wObj, "watch_global", jStr(wObj, "bind_global", jStr(wObj, "bound_global")))).strip();
        }
        bool skipBlock = jBool(p, "skip_block", false);
        string valStr = ("value" in p)
            ? (p["value"].type == JSONType.string ? p["value"].str : p["value"].toString())
            : jStr(p, "action_val");
        string toggleState = jStr(p, "toggle_state").strip().toUpper();
        string blkToRun = "";
        if (!skipBlock) {
            blkToRun = jStr(p, "target_block", jStr(p, "block", jStr(p, "action_val"))).strip();
            if (blkToRun.length == 0 && wObj.type == JSONType.object) {
                blkToRun = resolveHmiWidgetTargetBlock(wObj, valStr, toggleState, jStr(p, "hoa_pos"));
            }
        }
        string dummyActErr;
        int dummyActCode = 200;
        bool hasOperatorHmiAuth = !isDedicatedWebPort && (isFullStudioAdmin || isAuthenticatedFleetOrLocalSession(req, false, dummyActErr, dummyActCode, ROLE_OPERATOR));
        if (gname.length > 0 && !gname.toLower().startsWith("peer:")) {
            string fnChk, vnChk;
            splitGlobalPath(gname, fnChk, vnChk);
            int resolvedSlot = fnChk.length ? getGlobalSlotIndexStrict(fnChk, vnChk) : getGlobalSlotIndex(vnChk);
            if (resolvedSlot < 0 && (fnChk.length == 0 || fnChk == "GENERAL")) resolvedSlot = getGlobalSlotIndex(gname);
            if (resolvedSlot >= 0 && g_mech_shm !is null && g_mech_shm.globals[resolvedSlot].read_only != 0) {
                if (!explicitWriteGlobal && blkToRun.length > 0 && act != "toggle_global" && act != "step_global") {
                    gname = "";
                } else {
                    return HttpResponse.json(format(`{"ok":false,"error":"Global '%s' is a read-only hardware input channel"}`, gname), 403);
                }
            }
            if (gname.length > 0 && !hasOperatorHmiAuth) {
                bool gAllowed = isDedicatedWebPort ? isGlobalWritableByHmiWidget(gname) : false;
                if (!gAllowed && !isDedicatedWebPort && resolvedSlot >= 0 && resolvedSlot < cast(int)g_global_meta.length) {
                    gAllowed = (normalizeAccessScope(getGlobalMetaSnapshot(resolvedSlot).access_scope) == "read_write");
                }
                if (!gAllowed) {
                    return HttpResponse.json(format(`{"ok":false,"error":"Global '%s' is not bound to an interactive HMI input widget with read_write access_scope"}`, gname), 403);
                }
            }
        }

        if (wid.length > 0 && (toggleState.length > 0 || ("value" in p))) {
            synchronized (g_hmi_mutex) {
                if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                    foreach (ref w; g_hmi_cfg["widgets"].array) {
                        if (w.type == JSONType.object && jStr(w, "id") == wid) {
                            if (toggleState == "ON") w["state"] = JSONValue(1);
                            else if (toggleState == "OFF") w["state"] = JSONValue(0);
                            else w["state"] = JSONValue(valStr);
                            break;
                        }
                    }
                }
            }
        }

        if (gname.toLower().startsWith("peer:")) {
            if (!hasOperatorHmiAuth && !isGlobalWritableByHmiWidget(gname)) {
                return HttpResponse.json(`{"ok":false,"error":"Peer tag is not bound to an interactive HMI input widget"}`, 403);
            }
            string pNode, pVar;
            if (parsePeerTagBinding(gname, pNode, pVar)) {
                PeerShadowSnapshot curSnap = lookupPeerShadow(pNode, pVar);
                string nextWriteStr = valStr;
                bool doWrite = false;
                if (act == "toggle_global") {
                    double cur = curSnap.found ? curSnap.f_val : mech_dev_rpc_get_float(pNode.toStringz(), pVar.toStringz());
                    nextWriteStr = (cur != 0.0 ? "false" : "true");
                    doWrite = true;
                } else if (act == "step_global") {
                    double stepVal = jDouble(p, "step", 1.0);
                    double cur = curSnap.found ? curSnap.f_val : mech_dev_rpc_get_float(pNode.toStringz(), pVar.toStringz());
                    nextWriteStr = format("%g", cur + stepVal);
                    doWrite = true;
                } else if ("value" in p || valStr.length > 0) {
                    doWrite = true;
                }
                if (doWrite) {
                    mech_dev_rpc_set_global(pNode.toStringz(), pVar.toStringz(), nextWriteStr.toStringz());
                    bool writeOk = (mech_dev_rpc_last_ok() != 0);
                    if (writeOk && g_peer_tag_shadow !is null) {
                        upsertPeerShadowEntry(g_peer_tag_shadow, pNode, pVar, nextWriteStr, true);
                    }
                }
            }
        } else if (act == "toggle_global" && gname.length > 0) {
            int cur = mech_gvl_get_bool(gname.toStringz());
            mech_gvl_set_bool(gname.toStringz(), cur ? 0 : 1);
        } else if (act == "step_global" && gname.length > 0) {
            double stepVal = jDouble(p, "step", 1.0);
            double cur = mech_gvl_get_float(gname.toStringz());
            setGlobalValueFromString(gname, format("%g", cur + stepVal));
        } else if (gname.length > 0 && ("value" in p || valStr.length > 0)) {
            setGlobalValueFromString(gname, valStr);
        }

        JSONValue res = parseJSON(`{"ok":true}`);
        if (blkToRun.length > 0) {
            if (!isFullStudioAdmin) {
                bool bAllowed = isBlockBoundInHmi(blkToRun);
                if (!bAllowed && !blkToRun.toLower().startsWith("peer:")) {
                    synchronized (g_block_mutex) {
                        foreach (ref b; g_blocks) {
                            if (b.name.toLower() == blkToRun.toLower()) {
                                bAllowed = b.allow_remote_rpc;
                                break;
                            }
                        }
                    }
                }
                if (!bAllowed) {
                    return HttpResponse.json(format(`{"ok":false,"error":"Block '%s' is not bound to an HMI widget or unlocked for remote RPC"}`, blkToRun), 403);
                }
            }
            if (blkToRun.toLower().startsWith("peer:")) {
                string rem = blkToRun[5 .. $].strip();
                auto cIdx = rem.indexOf(":");
                if (cIdx > 0) {
                    string pNode = rem[0 .. cIdx].strip();
                    string pFn   = rem[cIdx + 1 .. $].strip();
                    string pArgs = jStr(p, "block_args");
                    auto pParen = pFn.indexOf("(");
                    if (pParen > 0 && pFn.endsWith(")")) {
                        if (pArgs.length == 0) pArgs = pFn[pParen + 1 .. $ - 1].strip();
                        pFn = pFn[0 .. pParen].strip();
                    }
                    auto cRes = mech_dev_rpc_call(pNode.toStringz(), pFn.toStringz(), pArgs.toStringz());
                    string rStr = cRes !is null ? fromStringz(cRes).idup : "";
                    res["executed_block"] = JSONValue(blkToRun);
                    res["peer_rpc_output"] = JSONValue(rStr);
                }
            } else {
                auto bRes = executeBlockByName(blkToRun, jStr(p, "block_args"), null, false);
                res["executed_block"] = JSONValue(blkToRun);
                res["block_result"] = bRes;
            }
        }
        mech_hal_sync_io();
        invalidateCachedStateAndTelemetry();
        return HttpResponse.jsonVal(res);
    }

    // Serve Web Portal CSS & JS Assets
    if (req.path == "/app/style.css" || req.path == "/style.css" || req.path == "/app/styles.css" || req.path == "/styles.css") {
        HttpResponse r;
        r.status = 200;
        r.contentType = "text/css; charset=utf-8";
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            r.bodyBytes = cast(ubyte[])g_webapp.css_code.dup;
        }
        return r;
    }
    if (req.path == "/app/app.js" || req.path == "/app.js") {
        HttpResponse r;
        r.status = 200;
        r.contentType = "application/javascript; charset=utf-8";
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            r.bodyBytes = cast(ubyte[])g_webapp.js_code.dup;
        }
        return r;
    }

    // Serve Modular Web Asset Function Blocks (/_mech/block/* and /app/blocks/*)
    if (req.path.startsWith("/_mech/block/") || req.path.startsWith("/app/blocks/")) {
        string sub = req.path.startsWith("/_mech/block/")
            ? req.path["/_mech/block/".length .. $]
            : req.path["/app/blocks/".length .. $];
        sub = sub.strip();
        string extType = "";
        string bname = sub;
        if (sub.toLower().endsWith(".css")) {
            extType = "CSS";
            bname = sub[0 .. $ - 4];
        } else if (sub.toLower().endsWith(".js")) {
            extType = "JS";
            bname = sub[0 .. $ - 3];
        } else if (sub.toLower().endsWith(".html")) {
            extType = "HTML";
            bname = sub[0 .. $ - 5];
        }
        bname = bname.strip().toLower();
        bool found = false;
        string codeBody = "";
        string bt = "";
        synchronized (g_block_mutex) {
            foreach (ref b; g_blocks) {
                if (b.name.toLower() == bname) {
                    bt = normalizeBlockType(b.block_type);
                    if (extType.length == 0 || bt == extType || bt == "JS" || bt == "CSS" || bt == "HTML") {
                        found = true;
                        codeBody = b.code;
                        break;
                    }
                }
            }
        }
        if (!found) {
            return HttpResponse.json(`{"ok":false,"error":"Web asset block not found"}`, 404);
        }
        string effType = extType.length ? extType : bt;
        string mime = "text/plain; charset=utf-8";
        if (effType == "CSS") mime = "text/css; charset=utf-8";
        else if (effType == "JS") mime = "application/javascript; charset=utf-8";
        else if (effType == "HTML") mime = "text/html; charset=utf-8";
        HttpResponse r;
        r.status = 200;
        r.contentType = mime;
        r.bodyBytes = cast(ubyte[])codeBody.dup;
        return r;
    }

    // Serve Virtual Files from g_webapp.files_json
    HttpResponse vfResp;
    if (tryServeWebAppVirtualFile(req.path, vfResp)) {
        return vfResp;
    }

    // Serve Web HMI or Custom HTML App
    string forceMode = ("mode" in req.queryParams) ? req.queryParams["mode"].toUpper() : "";
    if (forceMode == "CANVAS_WEB_HMI") {
        return HttpResponse.html(renderCanvasWebHmiHtml());
    } else if (forceMode == "CUSTOM_HTML_APP") {
        return HttpResponse.html(renderCustomHtmlApp());
    }
    return HttpResponse.html(renderActiveWebPortalHtml());
}


HttpResponse dispatchHmiWebAppRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    if (req.path == "/api/hmi/frame.png" && req.method == "GET") {
        return serveHmiFramePng();
    }
    if ((req.path == "/api/hmi" || req.path == "/api/hmi/screens") && req.method == "GET") {
        return serveHmiScreensJson();
    }
    if (req.path == "/api/hmi/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if (p.type == JSONType.object) {
            string prevOri = "NORMAL";
            long prevRot = 0;
            synchronized (g_hmi_mutex) {
                if (g_hmi_cfg.type == JSONType.object) {
                    prevOri = jStr(g_hmi_cfg, "orientation", "NORMAL").strip().toUpper();
                    prevRot = jLong(g_hmi_cfg, "rotation", 0);
                }
            }
            if ("rotation" in p && "orientation" in p) {
                long reqRot = jLong(p, "rotation", 0);
                string reqOri = jStr(p, "orientation", "").strip().toUpper();
                if (reqRot != prevRot && reqOri == prevOri) {
                    p.object.remove("orientation");
                }
            }
        }
        normalizeHmiConfig(p);
        synchronized (g_hmi_mutex) {
            g_hmi_cfg = p;
        }
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            g_webapp.enabled = true;
        }
        synchronized (g_db_mutex) {
            saveHmiConfigRow(g_db, p);
        }
        notifyPeerShadowConfigUpdated();
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["hmi"] = p;
        r["full_code"] = JSONValue(generateRaylibPythonCode());
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hmi/upload_bg" && req.method == "POST") {
        import std.base64 : Base64;
        string rawName = "hmi_bg.png";
        ubyte[] imgBytes;
        auto p = parseBodyJson(req);
        if (p.type == JSONType.object && ("data" in p || "base64" in p)) {
            rawName = jStr(p, "filename", jStr(p, "name", "hmi_bg.png")).strip();
            string b64 = jStr(p, "data", jStr(p, "base64", "")).strip();
            auto commaIdx = b64.indexOf(",");
            if (commaIdx >= 0 && b64[0 .. commaIdx].indexOf("base64") >= 0) {
                b64 = b64[commaIdx + 1 .. $];
            }
            char[] cleanB64;
            cleanB64.reserve(b64.length);
            foreach (char c; b64) {
                if (c != '\r' && c != '\n' && c != ' ' && c != '\t') cleanB64 ~= c;
            }
            try {
                imgBytes = Base64.decode(cast(string)cleanB64);
            } catch (Exception e) {
                return HttpResponse.json(`{"ok":false,"error":"Invalid base64 image payload"}`, 400);
            }
        } else if (req.rawBody.length > 0) {
            imgBytes = req.rawBody.dup;
            if ("name" in req.queryParams) rawName = req.queryParams["name"];
        }
        if (imgBytes.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Empty image payload"}`, 400);
        }
        char[] san;
        foreach (char c; baseName(rawName)) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
                san ~= c;
            } else {
                san ~= '_';
            }
        }
        string safeName = san.length > 0 ? cast(string)san : "hmi_bg.png";
        string lowName = safeName.toLower();
        if (!lowName.endsWith(".png") && !lowName.endsWith(".jpg") && !lowName.endsWith(".jpeg") && !lowName.endsWith(".bmp")) {
            safeName ~= ".png";
        }
        string assetsDir = buildPath(WORKSPACE_ROOT, "web/hmi_assets");
        try {
            mkdirRecurse(assetsDir);
            string destPath = buildPath(assetsDir, safeName);
            writeFile(destPath, imgBytes);
        } catch (Exception e) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(e.msg).toString()), 500);
        }
        string relUrl = "/hmi_assets/" ~ safeName;
        JSONValue hCfg;
        synchronized (g_hmi_mutex) {
            normalizeHmiConfig(g_hmi_cfg);
            g_hmi_cfg["bg_image"] = JSONValue(relUrl);
            hCfg = g_hmi_cfg;
        }
        synchronized (g_db_mutex) {
            saveHmiConfigRow(g_db, hCfg);
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["filename"] = JSONValue(safeName);
        r["url"] = JSONValue(relUrl);
        r["bg_image"] = JSONValue(relUrl);
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hmi/preview_code" && req.method == "POST") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["full_code"] = JSONValue(generateRaylibPythonCode());
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hmi/toggle" || req.path == "/api/hmi/launch") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"Method Not Allowed (use POST)"}`, 405);
        }
        auto p = parseBodyJson(req);
        string act = jStr(p, "action", req.path == "/api/hmi/launch" ? "launch" : "toggle").strip().toLower();
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            g_webapp.enabled = true;
        }

        string binPath = "";
        string wsBin = buildPath(WORKSPACE_ROOT, "mech_hmi");
        if (exists(wsBin) && isFile(wsBin)) binPath = wsBin;
        else if (exists("/opt/Mech-Studio/mech_hmi") && isFile("/opt/Mech-Studio/mech_hmi")) binPath = "/opt/Mech-Studio/mech_hmi";
        else if (exists("/opt/MechStudio/mech_hmi") && isFile("/opt/MechStudio/mech_hmi")) binPath = "/opt/MechStudio/mech_hmi";

        string displayStr = "";
        if (exists("/tmp/.X11-unix/X0")) displayStr = ":0";
        else if (exists("/tmp/.X11-unix/X1")) displayStr = ":1";

        string runtimeDir = "";
        string waylandDisp = "";
        if (exists("/run/user/1000") && isDir("/run/user/1000")) {
            runtimeDir = "/run/user/1000";
        } else if (exists("/run/user") && isDir("/run/user")) {
            try {
                foreach (de; dirEntries("/run/user", SpanMode.shallow)) {
                    if (de.isDir) { runtimeDir = de.name; break; }
                }
            } catch (Exception) {}
        }
        if (runtimeDir.length > 0) {
            if (exists(buildPath(runtimeDir, "wayland-0"))) waylandDisp = "wayland-0";
            else if (exists(buildPath(runtimeDir, "wayland-1"))) waylandDisp = "wayland-1";
        }

        string desktopUser = "";
        string desktopHome = "";
        import core.sys.posix.pwd : getpwuid, passwd;
        import core.sys.posix.unistd : geteuid;
        if (runtimeDir.length > 0) {
            string uidStr = baseName(runtimeDir);
            try {
                uint rtUid = to!uint(uidStr);
                passwd* pw = getpwuid(rtUid);
                if (pw !is null) {
                    if (pw.pw_name !is null) desktopUser = fromStringz(pw.pw_name).idup.strip();
                    if (pw.pw_dir !is null) desktopHome = fromStringz(pw.pw_dir).idup.strip();
                }
            } catch (Exception) {}
        }
        string ownerHome = "";
        import std.process : environment;
        try {
            passwd* selfPw = getpwuid(geteuid());
            if (selfPw !is null && selfPw.pw_dir !is null) {
                ownerHome = fromStringz(selfPw.pw_dir).idup.strip();
            }
        } catch (Exception) {}
        if (ownerHome.length == 0) {
            try { ownerHome = environment.get("HOME", "").strip(); } catch (Exception) {}
        }

        string xauthPath = "";
        try {
            string envXa = environment.get("XAUTHORITY", "").strip();
            if (envXa.length > 0 && exists(envXa) && isFile(envXa)) xauthPath = envXa;
        } catch (Exception) {}
        if (xauthPath.length == 0 && runtimeDir.length > 0 && exists(runtimeDir) && isDir(runtimeDir)) {
            try {
                foreach (de; dirEntries(runtimeDir, SpanMode.shallow)) {
                    string base = baseName(de.name);
                    if (base.startsWith(".mutter-Xwaylandauth") || base.startsWith("xauth_") || base == "Xauthority") {
                        if (exists(de.name) && isFile(de.name)) {
                            xauthPath = de.name;
                            break;
                        }
                    }
                }
            } catch (Exception) {}
        }
        if (xauthPath.length == 0 && runtimeDir.length > 0 && exists(buildPath(runtimeDir, "gdm/Xauthority"))) {
            xauthPath = buildPath(runtimeDir, "gdm/Xauthority");
        }
        if (xauthPath.length == 0) {
            try {
                auto psRes = executeShell("ps -eo args 2>/dev/null | grep -E 'Xwayland|Xorg' | grep -oE '\\-auth [^ ]+' | head -n 1 | awk '{print $2}'");
                string cand = psRes.output.strip();
                if (cand.length > 0 && exists(cand) && isFile(cand)) xauthPath = cand;
            } catch (Exception) {}
        }
        if (xauthPath.length == 0 && desktopHome.length > 0) {
            string cand = buildPath(desktopHome, ".Xauthority");
            if (exists(cand) && isFile(cand)) xauthPath = cand;
        }
        if (xauthPath.length == 0 && ownerHome.length > 0) {
            string cand = buildPath(ownerHome, ".Xauthority");
            if (exists(cand) && isFile(cand)) xauthPath = cand;
        }
        if (xauthPath.length == 0 && exists("/var/run/lightdm/root/:0")) {
            xauthPath = "/var/run/lightdm/root/:0";
        }
        if (xauthPath.length == 0 && exists("/root/.Xauthority")) {
            xauthPath = "/root/.Xauthority";
        }

        bool safeDesktopUser = desktopUser.length > 0;
        foreach (char c; desktopUser) {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.')) {
                safeDesktopUser = false;
                break;
            }
        }
        if (!safeDesktopUser) desktopUser = "";

        bool hasDisplay = (displayStr.length > 0 || waylandDisp.length > 0);
        bool hasNativeBin = (binPath.length > 0);

        if (g_hmi_pid > 0 && !exists(format("/proc/%d", g_hmi_pid))) {
            g_hmi_pid = 0;
            g_hmi_running = false;
        }

        string launchLog = "";
        bool launchedNative = false;

        if (act == "stop" || (act == "toggle" && g_hmi_running)) {
            executeShell("pkill -f '/mech_hmi' >/dev/null 2>&1 || true");
            try { if (exists("/dev/shm/mech_hmi.pid")) remove("/dev/shm/mech_hmi.pid"); } catch (Exception) {}
            g_hmi_pid = 0;
            g_hmi_running = false;
        } else {
            if (hasDisplay && hasNativeBin) {
                executeShell("pkill -f '/mech_hmi' >/dev/null 2>&1 || true");
                Thread.sleep(dur!"msecs"(80));

                string envVars = "";
                if (displayStr.length > 0) envVars ~= "DISPLAY=" ~ displayStr ~ " ";
                if (runtimeDir.length > 0) {
                    envVars ~= "XDG_RUNTIME_DIR=" ~ runtimeDir ~ " ";
                    if (exists(buildPath(runtimeDir, "bus"))) {
                        envVars ~= "DBUS_SESSION_BUS_ADDRESS=unix:path=" ~ buildPath(runtimeDir, "bus") ~ " ";
                    }
                }
                if (waylandDisp.length > 0) envVars ~= "WAYLAND_DISPLAY=" ~ waylandDisp ~ " ";
                if (xauthPath.length > 0) envVars ~= "XAUTHORITY=" ~ shQuote(xauthPath) ~ " ";

                if (displayStr.length > 0) {
                    string xhostCmd = envVars ~ "xhost +SI:localuser:root >/dev/null 2>&1 || true";
                    if (desktopUser.length > 0 && desktopUser != "root") {
                        xhostCmd ~= "; " ~ envVars ~ "xhost +SI:localuser:" ~ shQuote(desktopUser) ~ " >/dev/null 2>&1 || true";
                    }
                    executeShell(xhostCmd);
                }

                string spawnCmd;
                if (geteuid() == 0 && desktopUser.length > 0 && desktopUser != "root" && exists("/usr/sbin/runuser")) {
                    spawnCmd = format("nohup /usr/sbin/runuser -u %s -- env %s %s >/dev/shm/mech_hmi.log 2>&1 & echo $! > /dev/shm/mech_hmi.pid", shQuote(desktopUser), envVars, shQuote(binPath));
                } else {
                    spawnCmd = format("nohup env %s %s >/dev/shm/mech_hmi.log 2>&1 & echo $! > /dev/shm/mech_hmi.pid", envVars, shQuote(binPath));
                }
                executeShell(spawnCmd);
                Thread.sleep(dur!"msecs"(280));

                int pid = 0;
                if (exists("/dev/shm/mech_hmi.pid")) {
                    try { pid = to!int(readText("/dev/shm/mech_hmi.pid").strip()); } catch (Exception) {}
                }
                if (pid > 0 && exists(format("/proc/%d", pid))) {
                    g_hmi_pid = pid;
                    g_hmi_running = true;
                    launchedNative = true;
                } else {
                    g_hmi_pid = 0;
                    g_hmi_running = true;
                }
                if (exists("/dev/shm/mech_hmi.log")) {
                    try { launchLog = readText("/dev/shm/mech_hmi.log").strip(); } catch (Exception) {}
                }
            } else {
                g_hmi_pid = 0;
                g_hmi_running = true;
            }
        }

        bool wappEn = true;
        int wappPort = 12001;
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            wappEn = g_webapp.enabled;
            wappPort = g_webapp.port;
        }
        invalidateCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["running"] = JSONValue(g_hmi_running);
        r["pid"] = JSONValue(g_hmi_pid);
        r["launched_native"] = JSONValue(launchedNative);
        r["launched_web"] = JSONValue(true);
        r["web_running"] = JSONValue(wappEn);
        r["port"] = JSONValue(wappPort);
        r["web_url"] = JSONValue(format(":%d", wappPort));
        r["display_attached"] = JSONValue(hasDisplay);
        r["display"] = JSONValue(displayStr);
        r["xauthority"] = JSONValue(xauthPath);
        r["native_binary"] = JSONValue(hasNativeBin);
        r["log"] = JSONValue(launchLog);
        r["status_badge"] = JSONValue(g_hmi_running
            ? (launchedNative ? format("RUNNING [PID %d]", g_hmi_pid) : format("WEB PORTAL (:%d)", wappPort))
            : "STOPPED");
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/hmi/monitors") {
        bool hasDsi = exists("/sys/class/drm/card1-DSI-1") || exists("/sys/class/drm/card0-DSI-1");
        if (hasDsi) {
            return HttpResponse.json(`{"ok":true,"monitors":[{"id":0,"name":"DSI-1","width":800,"height":480}]}`);
        }
        return HttpResponse.json(`{"ok":true,"monitors":[{"id":0,"name":"HDMI-0","width":1024,"height":600}]}`);
    }

    if (req.path == "/api/hmi/status") {
        JSONValue gt;
        buildGlobalsArrayAndTelemetry(gt);
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        JSONValue tele = parseJSON("{}");
        tele["running"] = JSONValue(g_hmi_running);
        tele["fps"] = JSONValue(60);
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            tele["web_running"] = JSONValue(g_webapp.enabled);
            tele["web_port"] = JSONValue(g_webapp.port);
        }
        r["telemetry"] = tele;
        r["globals_values"] = gt;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/state" || req.path == "/api/webapp") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["webapp"] = buildWebAppStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/save" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string sqlSave;
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            if ("title" in p) g_webapp.title = jStr(p, "title", g_webapp.title);
            if ("port" in p) g_webapp.port = cast(int)jLong(p, "port", g_webapp.port);
            if ("serve_mode" in p) g_webapp.serve_mode = jStr(p, "serve_mode", g_webapp.serve_mode).toUpper();
            if ("auth_mode" in p) g_webapp.auth_mode = jStr(p, "auth_mode", g_webapp.auth_mode);
            if ("poll_ms" in p) g_webapp.poll_ms = cast(int)jLong(p, "poll_ms", g_webapp.poll_ms);
            if ("active_tab" in p) g_webapp.active_tab = cast(int)jLong(p, "active_tab", g_webapp.active_tab);
            if ("html_code" in p) g_webapp.html_code = jStr(p, "html_code", g_webapp.html_code);
            if ("css_code" in p) g_webapp.css_code = jStr(p, "css_code", g_webapp.css_code);
            if ("js_code" in p) g_webapp.js_code = jStr(p, "js_code", g_webapp.js_code);
            if ("files_json" in p) {
                g_webapp.files_json = p["files_json"].type == JSONType.string ? p["files_json"].str : p["files_json"].toString();
            }
            g_webapp.updated_at = nowTimeStr();
            sqlSave = format(
                "INSERT OR REPLACE INTO sys_webapps (app_id, title, port, enabled, serve_mode, auth_mode, poll_ms, active_tab, html_code, css_code, js_code, files_json, updated_at) VALUES (%s, %s, %d, %d, %s, %s, %d, %d, %s, %s, %s, %s, %s);",
                sqlQuote(g_webapp.app_id), sqlQuote(g_webapp.title), g_webapp.port, g_webapp.enabled ? 1 : 0,
                sqlQuote(g_webapp.serve_mode), sqlQuote(g_webapp.auth_mode), g_webapp.poll_ms, g_webapp.active_tab,
                sqlQuote(g_webapp.html_code), sqlQuote(g_webapp.css_code), sqlQuote(g_webapp.js_code),
                sqlQuote(g_webapp.files_json), sqlQuote(g_webapp.updated_at)
            );
        }
        execActiveSql(sqlSave);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["webapp"] = buildWebAppStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/control" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string act = jStr(p, "action", "start").toLower();
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            g_webapp.enabled = (act != "stop");
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["webapp"] = buildWebAppStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/preview_html" && req.method == "POST") {
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["preview_html"] = JSONValue(renderCanvasWebHmiHtml());
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/export_bundle") {
        string defaultMode;
        ensureWebappMutex();
        synchronized (g_webapp_mutex) { defaultMode = g_webapp.serve_mode.toUpper(); }
        string mode = ("mode" in req.queryParams) ? req.queryParams["mode"].toUpper() : defaultMode;
        string bundleHtml = (mode == "CANVAS_WEB_HMI") ? renderCanvasWebHmiHtml() : renderCustomHtmlApp();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["filename"] = JSONValue(mode == "CANVAS_WEB_HMI" ? "mech_canvas_hmi_bundle.html" : "mech_custom_webapp_bundle.html");
        r["bundle_html"] = JSONValue(bundleHtml);
        r["webapp"] = buildWebAppStatusJson();
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/webapp/import_bundle" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string sqlSave;
        ensureWebappMutex();
        synchronized (g_webapp_mutex) {
            if ("bundle_html" in p) {
                g_webapp.html_code = jStr(p, "bundle_html", g_webapp.html_code);
            }
            if ("serve_mode" in p) {
                g_webapp.serve_mode = jStr(p, "serve_mode", g_webapp.serve_mode).toUpper();
            }
            if ("port" in p) {
                g_webapp.port = cast(int)jLong(p, "port", g_webapp.port);
            }
            if ("webapp" in p && p["webapp"].type == JSONType.object) {
                auto w = p["webapp"];
                if ("html_code" in w) g_webapp.html_code = jStr(w, "html_code", g_webapp.html_code);
                if ("css_code" in w) g_webapp.css_code = jStr(w, "css_code", g_webapp.css_code);
                if ("js_code" in w) g_webapp.js_code = jStr(w, "js_code", g_webapp.js_code);
                if ("files_json" in w) g_webapp.files_json = w["files_json"].type == JSONType.string ? w["files_json"].str : w["files_json"].toString();
                if ("serve_mode" in w) g_webapp.serve_mode = jStr(w, "serve_mode", g_webapp.serve_mode).toUpper();
            }
            g_webapp.updated_at = nowTimeStr();
            sqlSave = format(
                "INSERT OR REPLACE INTO sys_webapps (app_id, title, port, enabled, serve_mode, auth_mode, poll_ms, active_tab, html_code, css_code, js_code, files_json, updated_at) VALUES (%s, %s, %d, %d, %s, %s, %d, %d, %s, %s, %s, %s, %s);",
                sqlQuote(g_webapp.app_id), sqlQuote(g_webapp.title), g_webapp.port, g_webapp.enabled ? 1 : 0,
                sqlQuote(g_webapp.serve_mode), sqlQuote(g_webapp.auth_mode), g_webapp.poll_ms, g_webapp.active_tab,
                sqlQuote(g_webapp.html_code), sqlQuote(g_webapp.css_code), sqlQuote(g_webapp.js_code),
                sqlQuote(g_webapp.files_json), sqlQuote(g_webapp.updated_at)
            );
        }
        execActiveSql(sqlSave);
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["webapp"] = buildWebAppStatusJson();
        return HttpResponse.jsonVal(r);
    }


    matched = false;
    return HttpResponse.init;
}
