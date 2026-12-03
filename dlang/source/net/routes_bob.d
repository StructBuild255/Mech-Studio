module net.routes_bob;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import std.string : strip, split, indexOf, startsWith, endsWith, toLower, toUpper, fromStringz, toStringz;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.algorithm : max;
import std.digest.sha : sha256Of, toHexString;

import shm_gvl;
import scheduler : g_cyclic_enabled, g_safe_mode;
import runtime.so_compiler;
import runtime.sandbox_exec;
import runtime.axis_supervisor : isAxisSupervisorTelemetryGlobal, buildAxesListJson;
import runtime.equipment_bundles : isEquipmentBundleTelemetryGlobal;
import runtime.host_actions : getBuiltinHostActionBlocks, findBuiltinHostActionBlock,
    buildHostUrlPresetsJson, buildHostAppAllowlistJson;
import runtime.autonomous_rules : AutonomousRule, listAutonomousRulesJson,
    upsertAutonomousRule, deleteAutonomousRuleById;
import storage.schema_migrate;
import storage.snapshot_vault;
import net.http_core;
import net.auth_rbac;
import net.routes_hmi_webapp : scheduleServerHmiPulseRelease;

enum ulong BOB_REMOTE_DEADMAN_LEASE_NS = 250_000_000UL; // 250 ms

__gshared shared(ulong) g_bob_remote_lease_until_ns = 0;
__gshared shared(bool)  g_bob_remote_motion_latched = false;

void refreshBobRemoteDeadmanLease(ulong ttlNs = BOB_REMOTE_DEADMAN_LEASE_NS) nothrow @nogc {
    ulong nowNs = monotonicNs();
    atomicStore!(MemoryOrder.rel)(g_bob_remote_lease_until_ns, nowNs + ttlNs);
}

bool isBobRemoteDeadmanLeaseActive() nothrow @nogc {
    ulong untilNs = atomicLoad!(MemoryOrder.acq)(g_bob_remote_lease_until_ns);
    if (untilNs == 0) return false;
    return monotonicNs() <= untilNs;
}

void tickBobRemoteDeadmanLease() nothrow {
    if (!atomicLoad!(MemoryOrder.acq)(g_bob_remote_motion_latched)) return;
    if (isBobRemoteDeadmanLeaseActive()) return;
    atomicStore!(MemoryOrder.rel)(g_bob_remote_motion_latched, false);
    try {
        if (g_mech_shm is null) return;
        int[] clearSlots;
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
                if (fam != "AXIS" && !(fam == "MOTION" && nm.toUpper().startsWith("AXIS"))) continue;
                string low = nm.toLower();
                if (low.endsWith(".jogfwd") || low.endsWith(".jogrev") || low == "jogfwd" || low == "jogrev") {
                    clearSlots ~= cast(int)i;
                }
            }
        }
        foreach (sidx; clearSlots) {
            mech_gvl_set_bool_slot(sidx, 0);
        }
    } catch (Throwable) {}
}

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

private JSONValue buildSafetyContractsManifestJson() {
    JSONValue[] arr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "SELECT id, name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, message FROM safety_interlocks WHERE enabled != 0 ORDER BY sort_order ASC, id ASC;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    JSONValue c = parseJSON("{}");
                    string effTgt = colText(st, 6);
                    c["id"]            = JSONValue(sqlite3_column_int64(st, 0));
                    c["name"]          = JSONValue(colText(st, 1));
                    c["enabled"]       = JSONValue(sqlite3_column_int(st, 2) != 0);
                    c["cause_tag"]     = JSONValue(colText(st, 3));
                    c["cause_op"]      = JSONValue(colText(st, 4));
                    c["cause_val"]     = JSONValue(sqlite3_column_double(st, 5));
                    c["effect_target"] = JSONValue(effTgt);
                    c["effect_tag"]    = JSONValue(effTgt);
                    c["safe_val"]      = JSONValue(sqlite3_column_double(st, 7));
                    c["message"]       = JSONValue(colText(st, 8));
                    arr ~= c;
                }
            }
        }
    }
    return JSONValue(arr);
}

private JSONValue logicBlockToCallableManifestJson(const ref LogicBlock b) {
    string bt = normalizeBlockType(b.block_type);
    string execCls = normalizeBlockExecutionClass(
        bt == "HOST_ACTION" ? "HOST_ACTION" : b.execution_class
    );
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
    bObj["id"]                  = JSONValue(b.block_id.length ? b.block_id : ("blk_" ~ b.name));
    bObj["name"]                = JSONValue(b.name);
    bObj["family"]              = JSONValue(normalizeFamilyStr(b.family));
    bObj["block_type"]          = JSONValue(bt);
    bObj["execution_class"]     = JSONValue(execCls);
    bObj["description"]         = JSONValue(b.description);
    bObj["bob_min_tier"]        = JSONValue(clampBlockBobMinTier(b.bob_min_tier));
    bObj["bob_require_confirm"] = JSONValue(b.bob_require_confirm);
    bObj["bob_spoken_alias"]    = JSONValue(b.bob_spoken_alias);
    bObj["parameters"]          = JSONValue(paramArr);
    return bObj;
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
    bool[string] seenBlockLower;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (!b.enabled) continue;
            string bt = normalizeBlockType(b.block_type);
            if (bt != "DLANG" && bt != "CPP" && bt != "HOST_ACTION") continue;
            string bobExp = normalizeBlockBobExposure(b.bob_exposure);
            if (bobExp != "BOB_CALLABLE") continue;
            seenBlockLower[b.name.toLower()] = true;
            callableBlocks ~= logicBlockToCallableManifestJson(b);
        }
    }
    // Include built-in curated HOST_ACTION blocks unless overridden by user logic_blocks
    foreach (hb; getBuiltinHostActionBlocks()) {
        if ((hb.name.toLower() in seenBlockLower) is null) {
            callableBlocks ~= logicBlockToCallableManifestJson(hb);
        }
    }

    JSONValue axesRoot = buildAxesListJson();
    JSONValue axesArr = ("axes" in axesRoot) ? axesRoot["axes"] : parseJSON("[]");

    JSONValue root = parseJSON("{}");
    root["ok"]               = JSONValue(true);
    root["station_id"]       = JSONValue(getLocalStationId());
    root["station_alias"]    = JSONValue(getLocalStationAlias());
    root["studio_version"]   = JSONValue(MECH_STUDIO_VERSION);
    root["schema_gen"]       = JSONValue(cast(long)curGen);
    root["exposed_globals"]  = JSONValue(exposedGlobals);
    root["callable_blocks"]  = JSONValue(callableBlocks);
    root["url_presets"]      = buildHostUrlPresetsJson();
    root["app_allowlist"]    = buildHostAppAllowlistJson();
    root["axes"]             = axesArr;
    root["safety_contracts"] = buildSafetyContractsManifestJson();
    return root;
}

private JSONValue buildBobCompactTelemetryJson() {
    refreshBobRemoteDeadmanLease();
    uint curGen = 0;
    ulong hbNs = monotonicNs();
    bool hasEcatBusTag = false;
    bool ecatBusUp = false;
    JSONValue exposedVals = parseJSON("{}");

    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            syncExternalShmSlotsLocked();
            curGen = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
            hbNs = atomicLoad!(MemoryOrder.acq)(*cast(const shared(ulong)*)&g_mech_shm.header.engine_heartbeat_ns);
            if (hbNs == 0) hbNs = monotonicNs();
            auto rwm = ensureGlobalMetaRwMutex();
            if (rwm !is null) rwm.reader.lock();
            scope(exit) if (rwm !is null) rwm.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            char[240] sbuf;
            for (uint i = 0; i < count; i++) {
                string nm = g_global_meta[i].name;
                if (nm.length == 0) continue;
                string fam = normalizeFamilyStr(g_global_meta[i].family);
                auto slot = &g_mech_shm.globals[i];
                double snapNum = 0.0;
                long snapInt = 0;
                shmReadSlotSnapshot(slot, snapNum, snapInt, sbuf);
                if (fam == "MOTION" && nm.toUpper() == "ECAT.BUSUP") {
                    hasEcatBusTag = true;
                    ecatBusUp = (snapInt != 0);
                }
                string bobExp = normalizeGlobalBobExposure(g_global_meta[i].bob_exposure);
                if (bobExp != "BOB_READABLE" && bobExp != "BOB_WRITABLE") continue;
                string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(slot.var_type);
                string strVal = fromStringz(sbuf.ptr).idup;
                if (isSecretGlobal(nm, vt, strVal)) continue;
                string key = fam ~ "." ~ nm;
                if (vt == "float") exposedVals[key] = JSONValue(isFinite(snapNum) ? snapNum : 0.0);
                else if (vt == "int") exposedVals[key] = JSONValue(snapInt);
                else if (vt == "bool") exposedVals[key] = JSONValue(snapInt != 0);
                else exposedVals[key] = JSONValue(strVal);
            }
        }
    }

    JSONValue root = parseJSON("{}");
    root["ok"]                  = JSONValue(true);
    root["station_id"]          = JSONValue(getLocalStationId());
    root["station_alias"]       = JSONValue(getLocalStationAlias());
    root["lease_ttl_ms"]        = JSONValue(250);
    root["lease_active"]        = JSONValue(true);
    root["has_ecat_bus"]        = JSONValue(hasEcatBusTag);
    root["ecat_bus_up"]         = JSONValue(ecatBusUp);
    root["cyclic_running"]      = JSONValue(g_cyclic_enabled && !g_safe_mode);
    root["safe_mode"]           = JSONValue(g_safe_mode);
    root["schema_gen"]          = JSONValue(cast(long)curGen);
    root["engine_heartbeat_ns"] = JSONValue(cast(long)hbNs);
    root["exposed_values"]      = exposedVals;
    return root;
}

private HttpResponse handleBobPairRoute(ref HttpRequest req) {
    auto p = parseBodyJson(req);
    string pin = jStr(p, "pin").strip();
    string bobNodeId = jStr(p, "bob_node_id", jStr(p, "node_id")).strip();
    string bobAlias = jStr(p, "bob_alias", jStr(p, "alias", bobNodeId)).strip();

    if (pin.length != 6 || bobNodeId.length == 0 || bobNodeId.length > 96) {
        return HttpResponse.json(
            `{"ok":false,"error_code":"BOB_PIN_INVALID","error":"6-digit pin and bob_node_id are required"}`,
            400
        );
    }

    long nowEpoch = currentBobAuthEpoch();
    string hmacSecretHex = "";
    string stationId = "";
    string stationAlias = "";
    int failCode = 0;
    string failErrCode = "";
    string failMsg = "";

    synchronized (g_db_mutex) {
        if (g_db is null) {
            return HttpResponse.json(`{"ok":false,"error":"SQLite cartridge unavailable"}`, 503);
        }
        string rawState = getSysKv(g_db, "bob_pair_pin_state", "").strip();
        if (rawState.length == 0) {
            failCode = 401;
            failErrCode = "BOB_PIN_NONE";
            failMsg = "No active pairing PIN (generate one via mech_studio_server --pair-pin)";
        } else {
            try {
                auto st = parseJSON(rawState);
                string pinSha = jStr(st, "pin_sha256");
                long expEpoch = jLong(st, "expires_epoch", 0);
                int attempts  = cast(int)jLong(st, "attempts", 0);

                if (nowEpoch > expEpoch) {
                    setSysKv(g_db, "bob_pair_pin_state", "");
                    failCode = 401;
                    failErrCode = "BOB_PIN_EXPIRED";
                    failMsg = "Pairing PIN expired (5 minute TTL exceeded)";
                } else if (attempts >= 5) {
                    setSysKv(g_db, "bob_pair_pin_state", "");
                    failCode = 429;
                    failErrCode = "BOB_PIN_LOCKED";
                    failMsg = "Pairing PIN invalidated after too many failed attempts";
                } else {
                    string candSha = toHexString(sha256Of(pin)).idup.toLower();
                    if (!constantTimeEquals(candSha, pinSha)) {
                        attempts++;
                        if (attempts >= 5) {
                            setSysKv(g_db, "bob_pair_pin_state", "");
                        } else {
                            st["attempts"] = JSONValue(attempts);
                            setSysKv(g_db, "bob_pair_pin_state", st.toString());
                        }
                        failCode = 401;
                        failErrCode = "BOB_PIN_INVALID";
                        failMsg = "Invalid 6-digit pairing PIN";
                    } else {
                        // Consume one-time PIN immediately and issue 256-bit station shared secret
                        setSysKv(g_db, "bob_pair_pin_state", "");
                        hmacSecretHex = generateCsprngHexBytes(32);
                        string nowStr = nowTimeStr();
                        long seenMs = cast(long)(monotonicNs() / 1_000_000UL);
                        sqlite3_stmt* ins = null;
                        enum string sql = `INSERT INTO bob_paired_nodes (node_id, node_alias, hmac_secret_hex, paired_at, last_seen_ms)
                            VALUES (?1, ?2, ?3, ?4, ?5)
                            ON CONFLICT(node_id) DO UPDATE SET node_alias=excluded.node_alias, hmac_secret_hex=excluded.hmac_secret_hex, paired_at=excluded.paired_at, last_seen_ms=excluded.last_seen_ms;`;
                        if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &ins, null) == SQLITE_OK) {
                            scope(exit) sqlite3_finalize(ins);
                            sqlite3_bind_text(ins, 1, bobNodeId.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(ins, 2, bobAlias.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(ins, 3, hmacSecretHex.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(ins, 4, nowStr.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_int64(ins, 5, seenMs);
                            sqlite3_step(ins);
                        }
                        stationId = getSysKv(g_db, "node_uuid", "studio-local").strip();
                        stationAlias = getSysKv(g_db, "station_alias", getSysKv(g_db, "node_name", "")).strip();
                    }
                }
            } catch (Exception) {
                setSysKv(g_db, "bob_pair_pin_state", "");
                failCode = 401;
                failErrCode = "BOB_PIN_INVALID";
                failMsg = "Corrupt pairing PIN state cleared";
            }
        }
    }

    if (failCode != 0) {
        appendSecurityAuditLog(bobNodeId, "BOB_PAIR_FAILED",
            format("Rejected /api/bob/pair from %s (%s)", req.clientIp, failErrCode));
        JSONValue err = parseJSON("{}");
        err["ok"]         = JSONValue(false);
        err["error_code"] = JSONValue(failErrCode);
        err["error"]      = JSONValue(failMsg);
        return HttpResponse.jsonVal(err, failCode);
    }

    if (stationAlias.length == 0) stationAlias = getLocalStationAlias();
    appendSecurityAuditLog(bobNodeId, "BOB_PAIRED",
        format("Paired Magistrate node '%s' (%s) from %s", bobNodeId, bobAlias, req.clientIp));

    JSONValue res = parseJSON("{}");
    res["ok"]             = JSONValue(true);
    res["station_id"]     = JSONValue(stationId.length ? stationId : "studio-local");
    res["station_alias"]  = JSONValue(stationAlias);
    res["studio_version"] = JSONValue(MECH_STUDIO_VERSION);
    res["bob_node_id"]    = JSONValue(bobNodeId);
    res["hmac_secret"]    = JSONValue(hmacSecretHex);
    return HttpResponse.jsonVal(res, 200);
}

private HttpResponse handleBobBlockExecCommon(ref HttpRequest req) {
    auto p = parseBodyJson(req);

    // Explicitly forbid any raw shell-command key over the network
    foreach (forbKey; ["shell", "cmd", "command", "raw_cmd", "sh"]) {
        if (forbKey in p) {
            appendSecurityAuditLog("mech-bob", "BOB_RAW_SHELL_FORBIDDEN",
                "Rejected raw shell parameter '" ~ forbKey ~ "' from " ~ req.clientIp);
            return HttpResponse.json(
                `{"ok":false,"error_code":"BOB_RAW_SHELL_FORBIDDEN","error":"Raw shell command strings are strictly prohibited; invoke registered BOB_CALLABLE blocks by ID with typed parameters"}`,
                400
            );
        }
    }

    string reqBlock = jStr(p, "block", jStr(p, "id", jStr(p, "name"))).strip();
    if (reqBlock.length == 0) {
        return HttpResponse.json(`{"ok":false,"error_code":"BOB_BLOCK_NOT_FOUND","error":"block name or id is required"}`, 400);
    }
    int bobTier = cast(int)jLong(p, "bob_tier", 1);
    if ("bob_tier" in p) {
        bobTier = cast(int)jLong(p, "bob_tier", 0);
    }
    string utterance = jStr(p, "utterance").strip();
    string testArgs = jStr(p, "test_args");

    string[string] kw;
    foreach (mapField; ["kwargs", "params", "parameters"]) {
        if (mapField in p && p[mapField].type == JSONType.object) {
            foreach (string k, JSONValue v; p[mapField].object) {
                string dummyVt;
                kw[k] = jsonValToGvlString(v, dummyVt);
            }
        }
    }

    LogicBlock foundBlk;
    bool existsBlk = false;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (b.name.toLower() == reqBlock.toLower() ||
                (b.block_id.length > 0 && b.block_id.toLower() == reqBlock.toLower())) {
                foundBlk = b;
                existsBlk = true;
                break;
            }
        }
    }
    if (!existsBlk) {
        existsBlk = findBuiltinHostActionBlock(reqBlock, foundBlk);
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

    string bt = normalizeBlockType(foundBlk.block_type);
    string execCls = normalizeBlockExecutionClass(
        bt == "HOST_ACTION" ? "HOST_ACTION" : foundBlk.execution_class
    );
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

    // Remote MACHINE_ACTUATION requires a fresh <= 250 ms telemetry/deadman lease
    bool isRemoteHmacCall = (("x-bob-hmac" in req.headers) !is null) && !isLoopbackPeerIp(req.clientIp);
    if (execCls == "MACHINE_ACTUATION" && isRemoteHmacCall && !isBobRemoteDeadmanLeaseActive()) {
        JSONValue err = parseJSON("{}");
        err["ok"]         = JSONValue(false);
        err["error_code"] = JSONValue("BOB_DEADMAN_LEASE_EXPIRED");
        err["block"]      = JSONValue(foundBlk.name);
        err["error"]      = JSONValue("Remote MACHINE_ACTUATION requires active <=250ms GET /api/bob/telemetry deadman lease");
        return HttpResponse.jsonVal(err, 409);
    }

    auto execRes = executeBlockByName(foundBlk.name, testArgs, kw, false);
    invalidateCachedStateAndTelemetry();
    bool execOk = ("ok" in execRes) ? (execRes["ok"].type == JSONType.true_) : true;
    string outStr = jStr(execRes, "output", jStr(execRes, "stdout", ""));
    double durMs = jDouble(execRes, "duration_ms", 0.0);

    appendSecurityAuditLog("mech-bob", "BOB_BLOCK_INVOKE",
        format("block=%s class=%s tier=L%d ok=%s dur=%.2fms%s",
            foundBlk.name, execCls, bobTier, execOk ? "true" : "false", durMs,
            utterance.length ? (" utter=" ~ utterance) : ""));

    JSONValue resp = parseJSON("{}");
    resp["ok"]              = JSONValue(execOk);
    resp["block"]           = JSONValue(foundBlk.name);
    resp["execution_class"] = JSONValue(execCls);
    resp["output"]          = JSONValue(outStr);
    resp["duration_ms"]     = JSONValue(durMs);
    if ("resolved_url" in execRes) resp["resolved_url"] = execRes["resolved_url"];
    if ("app" in execRes)          resp["app"]          = execRes["app"];
    if ("muted" in execRes)        resp["muted"]        = execRes["muted"];
    if ("error_code" in execRes)   resp["error_code"]   = execRes["error_code"];
    if ("error" in execRes && execRes["error"].type == JSONType.string && execRes["error"].str.length > 0) {
        resp["error"] = execRes["error"];
    }
    int httpCode = execOk ? 200 : (("error_code" in execRes) ? 400 : 500);
    return HttpResponse.jsonVal(resp, httpCode);
}

HttpResponse dispatchBobRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    if (!req.path.startsWith("/api/bob/")) {
        matched = false;
        return HttpResponse.init;
    }
    matched = true;

    // 0. POST /api/bob/pair (One-Time 6-Digit PIN -> 256-bit HMAC Shared Secret)
    if (req.path == "/api/bob/pair" && req.method == "POST") {
        return handleBobPairRoute(req);
    }

    // 1. GET /api/bob/manifest
    if (req.path == "/api/bob/manifest" && (req.method == "GET" || req.method == "HEAD")) {
        return HttpResponse.jsonVal(buildBobManifestJson());
    }

    // 2. GET /api/bob/telemetry (Compact 20 Hz Snapshot + 250 ms Deadman Lease Refresh)
    if (req.path == "/api/bob/telemetry" && (req.method == "GET" || req.method == "HEAD")) {
        return HttpResponse.jsonVal(buildBobCompactTelemetryJson());
    }

    // 3. POST /api/bob/halt (Asymmetric L0 Emergency Stop + Order 66 Motion Disarm)
    if (req.path == "/api/bob/halt" && req.method == "POST") {
        atomicStore!(MemoryOrder.rel)(g_bob_remote_lease_until_ns, 0UL);
        atomicStore!(MemoryOrder.rel)(g_bob_remote_motion_latched, false);
        auto p = parseBodyJson(req);
        string utterance = jStr(p, "utterance").strip();
        string uttLow = utterance.toLower();
        bool fullDisarm = jBool(p, "order_66", false) ||
                          jBool(p, "disarm", false) ||
                          uttLow.indexOf("order 66") >= 0 ||
                          uttLow.indexOf("order sixty six") >= 0;
        int clearedCount = 0;
        int disarmedCount = 0;
        string[] quickStopKeys;

        if (g_mech_shm !is null) {
            syncExternalShmSlots();
            struct HaltSlotTarget {
                int idx;
                string fam;
                string nm;
                bool isQuickStop;
                bool isEnable;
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
                        targets ~= HaltSlotTarget(cast(int)i, fam, nm, false, false);
                    } else if (leaf == "quickstop") {
                        targets ~= HaltSlotTarget(cast(int)i, fam, nm, true, false);
                    } else if (fullDisarm && leaf == "enable") {
                        targets ~= HaltSlotTarget(cast(int)i, fam, nm, false, true);
                    }
                }
            }
            foreach (ref t; targets) {
                if (t.isQuickStop) {
                    mech_gvl_set_bool_slot(t.idx, 1);
                    string fullKey = t.fam ~ "." ~ t.nm;
                    quickStopKeys ~= fullKey;
                } else if (t.isEnable) {
                    mech_gvl_set_bool_slot(t.idx, 0);
                    disarmedCount++;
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
            fullDisarm ? "BOB_ORDER66_HALT" : "BOB_HALT",
            format("Asymmetric L0 halt executed (%d motion slots updated, %d axes disarmed)%s",
                clearedCount, disarmedCount, utterance.length ? (" utter=" ~ utterance) : "")
        );
        JSONValue r = parseJSON("{}");
        r["ok"]            = JSONValue(true);
        r["halted_slots"]  = JSONValue(cast(long)clearedCount);
        r["disarmed_axes"] = JSONValue(cast(long)disarmedCount);
        r["order_66"]      = JSONValue(fullDisarm);
        return HttpResponse.jsonVal(r);
    }

    // 4. POST /api/bob/telemetry (Self-Owned BOB.* Namespace — allowed at bob_tier >= 0)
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

    // 5. POST /api/bob/gvl/set (Whitelisted Tag Write Gate)
    if (req.path == "/api/bob/gvl/set" && req.method == "POST") {
        auto p = parseBodyJson(req);
        if ("values" !in p || p["values"].type != JSONType.object || p["values"].object.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"values object is required"}`, 400);
        }
        int bobTier = cast(int)jLong(p, "bob_tier", 0);
        int pulseMs = cast(int)jLong(p, "pulse_ms", 0);
        string utterance = jStr(p, "utterance").strip();
        bool isRemoteHmac = (("x-bob-hmac" in req.headers) !is null) && !isLoopbackPeerIp(req.clientIp);

        syncExternalShmSlots();
        struct ValidatedWrite {
            int slotIdx;
            string canonKey;
            string varType;
            string valStr;
            bool isMotionSlot;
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

            bool isMot = (canonFam == "AXIS" || canonFam == "MOTION");
            if (isMot && isRemoteHmac && !isBobRemoteDeadmanLeaseActive()) {
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_DEADMAN_LEASE_EXPIRED");
                err["tag"]        = JSONValue(canonKey);
                err["error"]      = JSONValue("Remote motion tag write requires active <=250ms GET /api/bob/telemetry lease");
                return HttpResponse.jsonVal(err, 409);
            }

            string dummyVt;
            string vStr = jsonValToGvlString(jv, dummyVt);
            writes ~= ValidatedWrite(idx, canonKey, meta.var_type_str, vStr, isMot);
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
                    relTargets ~= ValidatedWrite(rIdx, rf ~ "." ~ rn, rMeta.var_type_str, rDef, false);
                }
            } else {
                foreach (ref w; writes) {
                    string rDef = (w.varType == "bool") ? "false" : "0";
                    relTargets ~= ValidatedWrite(w.slotIdx, w.canonKey, w.varType, rDef, false);
                }
            }
        }

        bool anyRemoteMotion = false;
        foreach (ref w; writes) {
            setGlobalValueFromString(w.canonKey, w.valStr);
            if (w.isMotionSlot && isRemoteHmac) anyRemoteMotion = true;
        }
        if (anyRemoteMotion) {
            atomicStore!(MemoryOrder.rel)(g_bob_remote_motion_latched, true);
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

    // 6. POST /api/bob/exec & POST /api/bob/block/invoke (Whitelisted Block Execution Gate)
    if ((req.path == "/api/bob/exec" || req.path == "/api/bob/block/invoke") && req.method == "POST") {
        return handleBobBlockExecCommon(req);
    }

    // 7. GET / POST / DELETE /api/bob/rules (Autonomous Local Schedule & Tag Condition Rules)
    if (req.path == "/api/bob/rules") {
        if (req.method == "GET" || req.method == "HEAD") {
            return HttpResponse.jsonVal(listAutonomousRulesJson());
        }
        if (req.method == "POST") {
            auto p = parseBodyJson(req);
            int bobTier = cast(int)jLong(p, "bob_tier", 2);
            if ("bob_tier" in p) bobTier = cast(int)jLong(p, "bob_tier", 0);
            if (bobTier < 2) {
                return HttpResponse.json(
                    `{"ok":false,"error_code":"BOB_INSUFFICIENT_TIER","required_tier":2,"error":"Installing autonomous rules requires L2 clearance"}`,
                    403
                );
            }
            AutonomousRule r;
            r.rule_id      = jStr(p, "rule_id", jStr(p, "id"));
            r.rule_name    = jStr(p, "rule_name", jStr(p, "name"));
            r.rule_kind    = jStr(p, "rule_kind", "SCHEDULE_WINDOW");
            r.day_mask     = cast(int)jLong(p, "day_mask", 127);
            r.start_minute = cast(int)jLong(p, "start_minute", 0);
            r.end_minute   = cast(int)jLong(p, "end_minute", 0);
            r.cond_tag     = jStr(p, "cond_tag");
            r.cond_op      = jStr(p, "cond_op", "==");
            r.cond_val     = jDouble(p, "cond_val", 1.0);
            r.target_tag   = jStr(p, "target_tag");
            if ("on_value" in p) {
                string dummyVt;
                r.on_value = jsonValToGvlString(p["on_value"], dummyVt);
            }
            if ("off_value" in p) {
                string dummyVt;
                r.off_value = jsonValToGvlString(p["off_value"], dummyVt);
            }
            r.enabled = jBool(p, "enabled", true);
            r.source_node = ("x-bob-node" in req.headers) ? req.headers["x-bob-node"].strip() : jStr(p, "source_node", "local-bob");

            AutonomousRule saved;
            string errMsg;
            if (!upsertAutonomousRule(r, saved, errMsg)) {
                JSONValue err = parseJSON("{}");
                err["ok"]         = JSONValue(false);
                err["error_code"] = JSONValue("BOB_RULE_INVALID");
                err["error"]      = JSONValue(errMsg);
                return HttpResponse.jsonVal(err, 400);
            }
            appendSecurityAuditLog(r.source_node, "BOB_RULE_UPSERT",
                format("Installed autonomous rule '%s' (%s -> %s, days=0x%02x %02d:%02d..%02d:%02d)",
                    saved.rule_id, saved.rule_kind, saved.target_tag, saved.day_mask,
                    saved.start_minute / 60, saved.start_minute % 60,
                    saved.end_minute / 60, saved.end_minute % 60));

            JSONValue ok = parseJSON("{}");
            ok["ok"]   = JSONValue(true);
            ok["rule"] = parseJSON(saved.target_tag.length ? "{}" : "{}");
            import runtime.autonomous_rules : ruleToJson;
            ok["rule"] = ruleToJson(saved);
            return HttpResponse.jsonVal(ok, 200);
        }
        if (req.method == "DELETE") {
            string ruleId = "";
            if (auto qid = "id" in req.queryParams) ruleId = (*qid).strip();
            else if (auto qr = "rule_id" in req.queryParams) ruleId = (*qr).strip();
            int bobTier = 2;
            if (auto qt = "bob_tier" in req.queryParams) {
                try { bobTier = to!int((*qt).strip()); } catch (Exception) { bobTier = 0; }
            }
            if (req.bodyStr.strip().length > 0) {
                auto p = parseBodyJson(req);
                if (ruleId.length == 0) ruleId = jStr(p, "rule_id", jStr(p, "id")).strip();
                if ("bob_tier" in p) bobTier = cast(int)jLong(p, "bob_tier", 0);
            }
            if (bobTier < 2) {
                return HttpResponse.json(
                    `{"ok":false,"error_code":"BOB_INSUFFICIENT_TIER","required_tier":2,"error":"Deleting autonomous rules requires L2 clearance"}`,
                    403
                );
            }
            if (ruleId.length == 0) {
                return HttpResponse.json(`{"ok":false,"error":"rule_id or ?id= query parameter is required"}`, 400);
            }
            int delCnt = 0;
            deleteAutonomousRuleById(ruleId, delCnt);
            appendSecurityAuditLog("mech-bob", "BOB_RULE_DELETE",
                format("Deleted autonomous rule '%s' (removed=%d)", ruleId, delCnt));
            JSONValue ok = parseJSON("{}");
            ok["ok"]      = JSONValue(true);
            ok["deleted"] = JSONValue(delCnt);
            return HttpResponse.jsonVal(ok, 200);
        }
    }

    return HttpResponse.json(`{"ok":false,"error":"Unknown /api/bob/* endpoint"}`, 404);
}
