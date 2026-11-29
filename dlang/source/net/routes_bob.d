module net.routes_bob;

import core.atomic : atomicLoad, MemoryOrder;
import std.string : strip, split, indexOf, startsWith, endsWith, toLower, toUpper, fromStringz, toStringz;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.algorithm : max;

import shm_gvl;
import runtime.so_compiler;
import runtime.sandbox_exec;
import runtime.axis_supervisor : isAxisSupervisorTelemetryGlobal;
import runtime.equipment_bundles : isEquipmentBundleTelemetryGlobal;
import storage.schema_migrate;
import storage.snapshot_vault;
import net.http_core;
import net.auth_rbac;
import net.routes_hmi_webapp : scheduleServerHmiPulseRelease;

private string jsonValToGvlString(JSONValue jv, out string inferredVt) {
    inferredVt = "str";
    if (jv.type == JSONType.true_) {
        inferredVt = "bool";
        return "true";
    }
    if (jv.type == JSONType.false_) {
        inferredVt = "bool";
        return "false";
    }
    if (jv.type == JSONType.integer) {
        inferredVt = "int";
        return to!string(jv.integer);
    }
    if (jv.type == JSONType.uinteger) {
        inferredVt = "int";
        return to!string(jv.uinteger);
    }
    if (jv.type == JSONType.float_) {
        inferredVt = "float";
        double dv = isFinite(jv.floating) ? jv.floating : 0.0;
        return format("%.15g", dv);
    }
    if (jv.type == JSONType.string) {
        string s = jv.str;
        string low = s.strip().toLower();
        if (low == "true" || low == "false") {
            inferredVt = "bool";
        } else {
            try {
                if (s.indexOf(".") >= 0) {
                    to!double(s.strip());
                    inferredVt = "float";
                } else {
                    to!long(s.strip());
                    inferredVt = "int";
                }
            } catch (Exception) {}
        }
        return s;
    }
    return jv.toString();
}

private int resolveBobGlobalSlot(string rawTag, out string canonFam, out string canonName) {
    canonFam = "";
    canonName = "";
    string clean = rawTag.strip();
    if (clean.length > 2 && (clean[0 .. 2] == "g." || clean[0 .. 2] == "G.")) {
        clean = clean[2 .. $].strip();
    }
    if (clean.length == 0) return -1;
    string fam, var;
    splitGlobalPath(clean, fam, var);
    int idx = -1;
    if (fam.length > 0 && var.length > 0) {
        idx = getGlobalSlotIndexStrict(fam, var);
        if (idx < 0) {
            // Fallback in case a GENERAL global itself contains a dot
            idx = getGlobalSlotIndexStrict("GENERAL", clean);
        }
    } else if (var.length > 0) {
        if (isAmbiguousBareGlobalName(var)) return -1;
        idx = getGlobalSlotIndex(var);
    }
    if (idx >= 0) {
        auto m = getGlobalMetaSnapshot(idx);
        canonFam = normalizeFamilyStr(m.family);
        canonName = m.name.length ? m.name : var;
    }
    return idx;
}

private JSONValue buildBobManifestJson() {
    updateGlobalQualities();
    uint curGen = 0;
    JSONValue[] exposedGlobals;
    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            syncExternalShmSlotsLocked();
            curGen = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
            auto rwm = ensureGlobalMetaRwMutex();
            if (rwm !is null) rwm.reader.lock();
            scope(exit) if (rwm !is null) rwm.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            char[240] sbuf;
            for (uint i = 0; i < count; i++) {
                string nm = g_global_meta[i].name;
                if (nm.length == 0) continue;
                string bobExp = normalizeGlobalBobExposure(g_global_meta[i].bob_exposure);
                if (bobExp != "BOB_READABLE" && bobExp != "BOB_WRITABLE") continue;

                auto slot = &g_mech_shm.globals[i];
                string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(slot.var_type);
                double snapNum = 0.0;
                long snapInt = 0;
                shmReadSlotSnapshot(slot, snapNum, snapInt, sbuf);
                string strVal = fromStringz(sbuf.ptr).idup;
                bool secret = isSecretGlobal(nm, vt, strVal);
                if (secret) {
                    // Never expose secret globals as writable or leak their value
                    bobExp = "BOB_READABLE";
                }
                JSONValue liveVal;
                if (secret) liveVal = JSONValue("***REDACTED***");
                else if (vt == "float") liveVal = JSONValue(isFinite(snapNum) ? snapNum : 0.0);
                else if (vt == "int") liveVal = JSONValue(snapInt);
                else if (vt == "bool") liveVal = JSONValue(snapInt != 0);
                else liveVal = JSONValue(strVal);

                string fam = normalizeFamilyStr(g_global_meta[i].family);
                JSONValue gObj = parseJSON("{}");
                gObj["key"]          = JSONValue(fam ~ "." ~ nm);
                gObj["family"]       = JSONValue(fam);
                gObj["name"]         = JSONValue(nm);
                gObj["var_type"]     = JSONValue(vt);
                gObj["bob_exposure"] = JSONValue(bobExp);
                gObj["bob_min_tier"] = JSONValue(clampGlobalBobMinTier(g_global_meta[i].bob_min_tier));
                gObj["description"]  = JSONValue(g_global_meta[i].description);
                gObj["live_value"]   = liveVal;
                exposedGlobals ~= gObj;
            }
        }
    }

    JSONValue[] callableBlocks;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (!b.enabled) continue;
            string bt = normalizeBlockType(b.block_type);
            if (bt != "DLANG" && bt != "CPP") continue;
            string bobExp = normalizeBlockBobExposure(b.bob_exposure);
            if (bobExp != "BOB_CALLABLE") continue;

            JSONValue[] paramArr;
            auto pItems = parseBlockParamItems(b.params_spec.length ? b.params_spec : b.params, b.params_json);
            foreach (pi; pItems) {
                JSONValue pj = parseJSON("{}");
                pj["name"]        = JSONValue(pi.name);
                pj["var_type"]    = JSONValue(pi.var_type.length ? pi.var_type : "float");
                pj["default_val"] = JSONValue(pi.default_val);
                pj["description"] = JSONValue(pi.description);
                paramArr ~= pj;
            }

            JSONValue bObj = parseJSON("{}");
            bObj["name"]                = JSONValue(b.name);
            bObj["family"]              = JSONValue(normalizeFamilyStr(b.family));
            bObj["block_type"]          = JSONValue(bt);
            bObj["description"]         = JSONValue(b.description);
            bObj["bob_min_tier"]        = JSONValue(clampBlockBobMinTier(b.bob_min_tier));
            bObj["bob_require_confirm"] = JSONValue(b.bob_require_confirm);
            bObj["bob_spoken_alias"]    = JSONValue(b.bob_spoken_alias);
            bObj["parameters"]          = JSONValue(paramArr);
            callableBlocks ~= bObj;
        }
    }

    JSONValue root = parseJSON("{}");
    root["ok"]               = JSONValue(true);
    root["studio_version"]   = JSONValue(MECH_STUDIO_VERSION);
    root["schema_gen"]       = JSONValue(cast(long)curGen);
    root["exposed_globals"]  = JSONValue(exposedGlobals);
    root["callable_blocks"]  = JSONValue(callableBlocks);
    return root;
}

HttpResponse dispatchBobRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    if (!req.path.startsWith("/api/bob/")) {
        matched = false;
        return HttpResponse.init;
    }
    matched = true;

    if (!isLoopbackPeerIp(req.clientIp)) {
        appendSecurityAuditLog("mech-bob", "BOB_LOOPBACK_ONLY",
            "Rejected non-loopback /api/bob/* request from " ~ req.clientIp ~ " on " ~ req.path);
        return HttpResponse.json(
            `{"ok":false,"error_code":"BOB_LOOPBACK_ONLY","error":"Endpoint /api/bob/* is restricted to loopback"}`,
            403
        );
    }

    // 1. GET /api/bob/manifest
    if (req.path == "/api/bob/manifest" && (req.method == "GET" || req.method == "HEAD")) {
        return HttpResponse.jsonVal(buildBobManifestJson());
    }

    // 2. POST /api/bob/halt (Asymmetric L0 Safety Gate — allowed at bob_tier >= 0)
    if (req.path == "/api/bob/halt" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string utterance = jStr(p, "utterance").strip();
        int clearedCount = 0;
        string[] quickStopKeys;

        if (g_mech_shm !is null) {
            syncExternalShmSlots();
            struct HaltSlotTarget {
                int idx;
                string fam;
                string nm;
                bool isQuickStop;
            }
            HaltSlotTarget[] targets;
            synchronized (g_gvl_mutex) {
                auto rwm = ensureGlobalMetaRwMutex();
                if (rwm !is null) rwm.reader.lock();
                scope(exit) if (rwm !is null) rwm.reader.unlock();
                uint count = g_mech_shm.header.num_globals;
                if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
                for (uint i = 0; i < count; i++) {
                    string nm = g_global_meta[i].name;
                    if (nm.length == 0) continue;
                    string fam = normalizeFamilyStr(g_global_meta[i].family);
                    bool inAxisScope = (fam == "AXIS") || (fam == "MOTION" && nm.toUpper().startsWith("AXIS"));
                    if (!inAxisScope) continue;

                    ptrdiff_t lastDot = -1;
                    for (ptrdiff_t k = cast(ptrdiff_t)nm.length - 1; k >= 0; --k) {
                        if (nm[cast(size_t)k] == '.') { lastDot = k; break; }
                    }
                    string leaf = (lastDot >= 0 && lastDot + 1 < cast(ptrdiff_t)nm.length)
                        ? nm[cast(size_t)(lastDot + 1) .. $].toLower()
                        : nm.toLower();
                    if (leaf == "jogfwd" || leaf == "jogrev" || leaf == "moveabs") {
                        targets ~= HaltSlotTarget(cast(int)i, fam, nm, false);
                    } else if (leaf == "quickstop") {
                        targets ~= HaltSlotTarget(cast(int)i, fam, nm, true);
                    }
                }
            }
            foreach (ref t; targets) {
                if (t.isQuickStop) {
                    mech_gvl_set_bool_slot(t.idx, 1);
                    string fullKey = t.fam ~ "." ~ t.nm;
                    quickStopKeys ~= fullKey;
                } else {
                    mech_gvl_set_bool_slot(t.idx, 0);
                }
                clearedCount++;
            }
        }
        foreach (qk; quickStopKeys) {
            scheduleServerHmiPulseRelease("bob_halt_" ~ qk, qk, "false", 250, true);
        }
        invalidateCachedStateAndTelemetry();
        appendSecurityAuditLog(
            "mech-bob",
            "BOB_HALT",
            format("Asymmetric L0 halt executed (%d motion slots updated)%s",
                clearedCount, utterance.length ? (" utter=" ~ utterance) : "")
        );
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(true);
        r["halted_slots"] = JSONValue(cast(long)clearedCount);
        return HttpResponse.jsonVal(r);
    }

    // 3. POST /api/bob/telemetry (Self-Owned BOB.* Namespace — allowed at bob_tier >= 0)
    if (req.path == "/api/bob/telemetry" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if ("values" !in p || p["values"].type != JSONType.object) {
            return HttpResponse.json(`{"ok":false,"error":"values object is required"}`, 400);
        }
        struct BobTeleItem {
            string subName;
            string vt;
            string valStr;
        }
        BobTeleItem[] items;
        foreach (string rawKey, JSONValue jv; p["values"].object) {
            string cleanKey = rawKey.strip();
            if (cleanKey.length > 2 && (cleanKey[0 .. 2] == "g." || cleanKey[0 .. 2] == "G.")) {
                cleanKey = cleanKey[2 .. $].strip();
            }
            if (cleanKey.length <= 4 || cleanKey[0 .. 4].toUpper() != "BOB.") {
                appendSecurityAuditLog("mech-bob", "BOB_DENIED_TELEMETRY",
                    "Rejected non-BOB.* telemetry key: " ~ rawKey);
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_NAMESPACE_FORBIDDEN");
                err["tag"]        = JSONValue(rawKey);
                err["error"]      = JSONValue("POST /api/bob/telemetry only permits BOB.* tags");
                return HttpResponse.jsonVal(err, 403);
            }
            string sub = cleanKey[4 .. $].strip();
            if (sub.length == 0) {
                return HttpResponse.json(`{"ok":false,"error_code":"BOB_NAMESPACE_FORBIDDEN","error":"Empty BOB.* tag name"}`, 403);
            }
            string infVt;
            string vStr = jsonValToGvlString(jv, infVt);
            items ~= BobTeleItem(sub, infVt, vStr);
        }

        if (items.length > 0) {
            bool needFam = false;
            synchronized (g_block_mutex) {
                bool found = false;
                foreach (ref f; g_families) {
                    if (f.name.toUpper() == "BOB") { found = true; break; }
                }
                if (!found) {
                    g_families ~= FamilyDef("BOB", "Mech-Bob Autonomous Executive Telemetry");
                    needFam = true;
                }
            }
            if (needFam) {
                execActiveSql("INSERT OR IGNORE INTO sys_families (name, description) VALUES ('BOB', 'Mech-Bob Autonomous Executive Telemetry');");
            }
        }

        string nowTs = nowTimeStr();
        foreach (ref it; items) {
            int idx = getGlobalSlotIndexStrict("BOB", it.subName);
            if (idx < 0) {
                registerOrUpdateGlobal(
                    it.subName,
                    it.vt,
                    it.valStr,
                    0,
                    "Mech-Bob Executive Telemetry",
                    nowTs,
                    it.valStr,
                    5000,
                    false,
                    false,
                    "BOB",
                    "read_only",
                    "HARDWARE",
                    "BOB_READABLE",
                    0
                );
            } else {
                string vt = getGlobalMetaSnapshot(idx).var_type_str;
                if (vt == "float") {
                    double dv = 0.0;
                    try { dv = to!double(it.valStr.strip()); } catch (Exception) {}
                    mech_gvl_set_float_slot(idx, isFinite(dv) ? dv : 0.0);
                } else if (vt == "int") {
                    long lv = 0;
                    try { lv = to!long(it.valStr.strip()); } catch (Exception) {
                        try { lv = cast(long)to!double(it.valStr.strip()); } catch (Exception) {}
                    }
                    mech_gvl_set_int_slot(idx, lv);
                } else if (vt == "bool") {
                    string s = it.valStr.strip().toLower();
                    mech_gvl_set_bool_slot(idx, (s == "1" || s == "true" || s == "on" || s == "yes") ? 1 : 0);
                } else {
                    mech_gvl_set_str_slot(idx, it.valStr.toStringz(), it.valStr.length);
                }
            }
        }
        invalidateCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // 4. POST /api/bob/gvl/set (Whitelisted Tag Write Gate)
    if (req.path == "/api/bob/gvl/set" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if ("values" !in p || p["values"].type != JSONType.object || p["values"].object.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"values object is required"}`, 400);
        }
        int bobTier = cast(int)jLong(p, "bob_tier", 0);
        int pulseMs = cast(int)jLong(p, "pulse_ms", 0);
        string utterance = jStr(p, "utterance").strip();

        syncExternalShmSlots();
        struct ValidatedWrite {
            int slotIdx;
            string canonKey;
            string varType;
            string valStr;
        }
        ValidatedWrite[] writes;

        // Pre-validate EVERY tag before mutating any slot
        foreach (string rawKey, JSONValue jv; p["values"].object) {
            string canonFam, canonName;
            int idx = resolveBobGlobalSlot(rawKey, canonFam, canonName);
            if (idx < 0 || g_mech_shm is null) {
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_TAG_NOT_FOUND");
                err["tag"]        = JSONValue(rawKey);
                err["error"]      = JSONValue("Global tag not found: " ~ rawKey);
                return HttpResponse.jsonVal(err, 404);
            }
            string canonKey = canonFam ~ "." ~ canonName;
            auto meta = getGlobalMetaSnapshot(idx);
            bool roSidecar = isSidecarTelemetryGlobal(canonFam, canonName) ||
                             isAxisSupervisorTelemetryGlobal(canonFam, canonName) ||
                             isEquipmentBundleTelemetryGlobal(canonFam, canonName) ||
                             canonName.toLower() == "sys_hal_profile" ||
                             g_mech_shm.globals[idx].read_only != 0;
            if (roSidecar) {
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_TAG_READ_ONLY");
                err["tag"]        = JSONValue(canonKey);
                err["error"]      = JSONValue("Global tag is read-only: " ~ canonKey);
                return HttpResponse.jsonVal(err, 403);
            }
            string bobExp = normalizeGlobalBobExposure(meta.bob_exposure);
            if (bobExp != "BOB_WRITABLE") {
                appendSecurityAuditLog("mech-bob", "BOB_DENIED_GVL",
                    format("Denied write to %s (bob_exposure=%s, tier=L%d)", canonKey, bobExp, bobTier));
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_EXPOSURE_EXCLUDED");
                err["tag"]        = JSONValue(canonKey);
                err["error"]      = JSONValue("Global tag '" ~ canonKey ~ "' is not BOB_WRITABLE (current: " ~ bobExp ~ ")");
                return HttpResponse.jsonVal(err, 403);
            }
            int reqTier = max(1, clampGlobalBobMinTier(meta.bob_min_tier));
            if (bobTier < reqTier) {
                appendSecurityAuditLog("mech-bob", "BOB_DENIED_GVL_TIER",
                    format("Insufficient tier L%d < L%d for %s", bobTier, reqTier, canonKey));
                JSONValue err = parseJSON("{}");
                err["ok"]            = JSONValue(false);
                err["error_code"]    = JSONValue("BOB_INSUFFICIENT_TIER");
                err["required_tier"] = JSONValue(reqTier);
                err["tag"]           = JSONValue(canonKey);
                err["error"]         = JSONValue(format("Tag '%s' requires physical-terminal clearance L%d", canonKey, reqTier));
                return HttpResponse.jsonVal(err, 403);
            }

            string dummyVt;
            string vStr = jsonValToGvlString(jv, dummyVt);
            writes ~= ValidatedWrite(idx, canonKey, meta.var_type_str, vStr);
        }

        // Validate optional release_tags ahead of mutation as well
        ValidatedWrite[] relTargets;
        if (pulseMs > 0) {
            if ("release_tags" in p && p["release_tags"].type == JSONType.array && p["release_tags"].array.length > 0) {
                foreach (rtItem; p["release_tags"].array) {
                    if (rtItem.type != JSONType.string) continue;
                    string rtRaw = rtItem.str.strip();
                    if (rtRaw.length == 0) continue;
                    string rf, rn;
                    int rIdx = resolveBobGlobalSlot(rtRaw, rf, rn);
                    if (rIdx < 0 || g_mech_shm is null) continue;
                    auto rMeta = getGlobalMetaSnapshot(rIdx);
                    if (normalizeGlobalBobExposure(rMeta.bob_exposure) != "BOB_WRITABLE") continue;
                    if (bobTier < max(1, clampGlobalBobMinTier(rMeta.bob_min_tier))) continue;
                    string rDef = (rMeta.var_type_str == "bool") ? "false" : "0";
                    relTargets ~= ValidatedWrite(rIdx, rf ~ "." ~ rn, rMeta.var_type_str, rDef);
                }
            } else {
                foreach (ref w; writes) {
                    string rDef = (w.varType == "bool") ? "false" : "0";
                    relTargets ~= ValidatedWrite(w.slotIdx, w.canonKey, w.varType, rDef);
                }
            }
        }

        foreach (ref w; writes) {
            setGlobalValueFromString(w.canonKey, w.valStr);
        }
        if (pulseMs > 0) {
            foreach (ref rt; relTargets) {
                scheduleServerHmiPulseRelease("bob_pulse_" ~ rt.canonKey, rt.canonKey, rt.valStr, pulseMs, true);
            }
        }
        invalidateCachedStateAndTelemetry();
        appendSecurityAuditLog("mech-bob", "BOB_GVL_SET",
            format("Updated %d tag(s) at tier=L%d%s", writes.length, bobTier,
                utterance.length ? (" utter=" ~ utterance) : ""));
        JSONValue ok = parseJSON("{}");
        ok["ok"]      = JSONValue(true);
        ok["updated"] = JSONValue(cast(long)writes.length);
        return HttpResponse.jsonVal(ok);
    }

    // 5. POST /api/bob/block/invoke (Whitelisted Function Block Execution Gate)
    if (req.path == "/api/bob/block/invoke" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string reqBlock = jStr(p, "block", jStr(p, "name")).strip();
        if (reqBlock.length == 0) {
            return HttpResponse.json(`{"ok":false,"error_code":"BOB_BLOCK_NOT_FOUND","error":"block name is required"}`, 400);
        }
        int bobTier = cast(int)jLong(p, "bob_tier", 0);
        string utterance = jStr(p, "utterance").strip();
        string testArgs = jStr(p, "test_args");
        string[string] kw;
        if ("kwargs" in p && p["kwargs"].type == JSONType.object) {
            foreach (string k, JSONValue v; p["kwargs"].object) {
                string dummyVt;
                kw[k] = jsonValToGvlString(v, dummyVt);
            }
        }

        LogicBlock foundBlk;
        bool existsBlk = false;
        synchronized (g_block_mutex) {
            foreach (ref b; g_blocks) {
                if (b.name.toLower() == reqBlock.toLower()) {
                    foundBlk = b;
                    existsBlk = true;
                    break;
                }
            }
        }
        if (!existsBlk) {
            JSONValue err = parseJSON("{}");
            err["ok"]         = JSONValue(false);
            err["error_code"] = JSONValue("BOB_BLOCK_NOT_FOUND");
            err["block"]      = JSONValue(reqBlock);
            err["error"]      = JSONValue("Function Block not found: " ~ reqBlock);
            return HttpResponse.jsonVal(err, 404);
        }
        if (!foundBlk.enabled) {
            JSONValue err = parseJSON("{}");
            err["ok"]         = JSONValue(false);
            err["error_code"] = JSONValue("BOB_BLOCK_DISABLED");
            err["block"]      = JSONValue(foundBlk.name);
            err["error"]      = JSONValue("Function Block is disabled: " ~ foundBlk.name);
            return HttpResponse.jsonVal(err, 409);
        }
        string bobExp = normalizeBlockBobExposure(foundBlk.bob_exposure);
        if (bobExp != "BOB_CALLABLE") {
            appendSecurityAuditLog("mech-bob", "BOB_DENIED_BLOCK",
                format("Denied block '%s' (bob_exposure=%s, allow_remote_rpc=%s, tier=L%d)",
                    foundBlk.name, bobExp, foundBlk.allow_remote_rpc ? "true" : "false", bobTier));
            JSONValue err = parseJSON("{}");
            err["ok"]         = JSONValue(false);
            err["error_code"] = JSONValue("BOB_EXPOSURE_EXCLUDED");
            err["block"]      = JSONValue(foundBlk.name);
            err["error"]      = JSONValue("Function Block '" ~ foundBlk.name ~ "' is not BOB_CALLABLE");
            return HttpResponse.jsonVal(err, 403);
        }
        int reqTier = max(1, clampBlockBobMinTier(foundBlk.bob_min_tier));
        if (bobTier < reqTier) {
            appendSecurityAuditLog("mech-bob", "BOB_DENIED_BLOCK_TIER",
                format("Insufficient tier L%d < L%d for block '%s'", bobTier, reqTier, foundBlk.name));
            JSONValue err = parseJSON("{}");
            err["ok"]            = JSONValue(false);
            err["error_code"]    = JSONValue("BOB_INSUFFICIENT_TIER");
            err["required_tier"] = JSONValue(reqTier);
            err["block"]         = JSONValue(foundBlk.name);
            err["error"]         = JSONValue(format("Block '%s' requires physical-terminal clearance L%d", foundBlk.name, reqTier));
            return HttpResponse.jsonVal(err, 403);
        }

        auto execRes = executeBlockByName(foundBlk.name, testArgs, kw, false);
        invalidateCachedStateAndTelemetry();
        bool execOk = ("ok" in execRes) ? (execRes["ok"].type == JSONType.true_) : true;
        string outStr = jStr(execRes, "output", jStr(execRes, "stdout", ""));
        double durMs = jDouble(execRes, "duration_ms", 0.0);

        appendSecurityAuditLog("mech-bob", "BOB_BLOCK_INVOKE",
            format("block=%s tier=L%d ok=%s dur=%.2fms%s",
                foundBlk.name, bobTier, execOk ? "true" : "false", durMs,
                utterance.length ? (" utter=" ~ utterance) : ""));

        JSONValue resp = parseJSON("{}");
        resp["ok"]          = JSONValue(execOk);
        resp["block"]       = JSONValue(foundBlk.name);
        resp["output"]      = JSONValue(outStr);
        resp["duration_ms"] = JSONValue(durMs);
        if ("error" in execRes && execRes["error"].type == JSONType.string && execRes["error"].str.length > 0) {
            resp["error"] = execRes["error"];
        }
        return HttpResponse.jsonVal(resp, execOk ? 200 : 500);
    }

    return HttpResponse.json(`{"ok":false,"error":"Unknown /api/bob/* endpoint"}`, 404);
}
