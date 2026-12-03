module net.routes_control_plane;

import etc.c.sqlite3;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.string : strip, toUpper, toLower, toStringz, fromStringz;

import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText;
import runtime.control_plane;
import runtime.sim_backplane : isSimModeActive, setSimModeChecked, injectSimSignal;
import runtime.axis_supervisor : hydrateAxisSupervisorFromDb, listAxisConfigsFromDb;
import net.http_core;
import net.auth_rbac;

private alias jFloat = jDouble;

private bool requireRole(JSONValue currentUser, int minRank, out HttpResponse denied) {
    if (currentUser.type != JSONType.object || ("role" !in currentUser)) {
        // Local API token / unauthenticated loopback when UI login disabled already passed top-level RBAC gate
        return true;
    }
    int rank = studioRoleRank(jStr(currentUser, "role"));
    if (rank < minRank) {
        denied = HttpResponse.json(`{"ok":false,"error":"Insufficient role privilege"}`, 403);
        return false;
    }
    return true;
}

private bool execCpSqlChecked(sqlite3* db, string sql, out string errOut) {
    errOut = "";
    if (db is null) { errOut = "Database unavailable"; return false; }
    char* em = null;
    int rc = sqlite3_exec(db, sql.toStringz(), null, null, &em);
    if (em !is null) {
        errOut = cast(string)fromStringz(em).idup;
        sqlite3_free(em);
    }
    return rc == SQLITE_OK;
}

private void bindCpText(sqlite3_stmt* st, int idx, string s) {
    sqlite3_bind_text(st, idx, s.length ? s.ptr : "".ptr, cast(int)s.length, SQLITE_TRANSIENT);
}

struct ControlPlaneStageResult {
    bool     ok = true;
    string   error = "";
    string[] diffs;
    string[] warnings;
    JSONValue interlocks;
    JSONValue machines;
    JSONValue states;
    JSONValue transitions;
}

/// Validate proposed Control-Plane tables (`safety_interlocks`, `fsm_machines`, `fsm_states`, `fsm_transitions`)
/// and compute human-readable row-by-row diffs against the active SQLite database before deploying.
ControlPlaneStageResult compileControlPlaneStageDiff(sqlite3* db, JSONValue bodyJson) {
    ControlPlaneStageResult res;
    if (bodyJson.type != JSONType.object) {
        res.ok = false;
        res.error = "Expected JSON object payload";
        return res;
    }

    ensureControlPlaneTablesOnDb(db);
    JSONValue cur = buildControlPlaneLiveStateJson(db);

    bool[string] oldIlMap;
    string[string] oldIlSummary;
    if ("safety_interlocks" in cur && cur["safety_interlocks"].type == JSONType.array) {
        foreach (item; cur["safety_interlocks"].array) {
            string nm = jStr(item, "name");
            oldIlMap[nm] = true;
            oldIlSummary[nm] = format("%s %s %g -> %s = %g (latch=%d, en=%d)",
                jStr(item, "cause_tag"), jStr(item, "cause_op", "=="), jFloat(item, "cause_val", 1.0),
                jStr(item, "effect_target"), jFloat(item, "safe_val", 0.0),
                jBool(item, "latch_on_trip") ? 1 : 0, jBool(item, "enabled", true) ? 1 : 0);
        }
    }

    if ("safety_interlocks" in bodyJson && bodyJson["safety_interlocks"].type == JSONType.array) {
        res.interlocks = bodyJson["safety_interlocks"];
        bool[string] seenNames;
        foreach (idx, item; res.interlocks.array) {
            if (item.type != JSONType.object) continue;
            string nm = jStr(item, "name").strip();
            string cTag = jStr(item, "cause_tag").strip();
            string cOp  = jStr(item, "cause_op", "==").strip();
            string eTgt = jStr(item, "effect_target").strip();
            if (nm.length == 0) {
                res.ok = false;
                res.error = format("Interlock row #%d is missing 'name'", cast(int)idx + 1);
                return res;
            }
            if (nm in seenNames) {
                res.ok = false;
                res.error = "Duplicate safety interlock name: " ~ nm;
                return res;
            }
            seenNames[nm] = true;
            if (cTag.length == 0 || eTgt.length == 0) {
                res.ok = false;
                res.error = "Interlock '" ~ nm ~ "' requires both cause_tag and effect_target";
                return res;
            }
            if (!isValidCompareOpStr(cOp, false)) {
                res.ok = false;
                res.error = "Interlock '" ~ nm ~ "' has invalid cause_op: " ~ cOp;
                return res;
            }
            string tagErr;
            if (!isResolvableInterlockTag(db, cTag, false, tagErr)) {
                res.ok = false;
                res.error = "Interlock '" ~ nm ~ "' invalid cause_tag: " ~ tagErr;
                return res;
            }
            if (!isResolvableInterlockTag(db, eTgt, true, tagErr)) {
                res.ok = false;
                res.error = "Interlock '" ~ nm ~ "' invalid effect_target: " ~ tagErr;
                return res;
            }
            string newSum = format("%s %s %g -> %s = %g (latch=%d, en=%d)",
                cTag, cOp, jFloat(item, "cause_val", 1.0),
                eTgt, jFloat(item, "safe_val", 0.0),
                jBool(item, "latch_on_trip") ? 1 : 0, jBool(item, "enabled", true) ? 1 : 0);
            if (nm !in oldIlMap) {
                res.diffs ~= "[+ INTERLOCK] " ~ nm ~ ": " ~ newSum;
            } else if (oldIlSummary[nm] != newSum) {
                res.diffs ~= "[~ INTERLOCK] " ~ nm ~ ": " ~ oldIlSummary[nm] ~ "  ==>  " ~ newSum;
            }
        }
        foreach (oldNm, _; oldIlMap) {
            if (oldNm !in seenNames) {
                res.diffs ~= "[- INTERLOCK] " ~ oldNm ~ " (removed)";
            }
        }
    }

    // Validate FSM Machines, States & Transitions
    bool[string] validMachines;
    if ("fsm_machines" in bodyJson && bodyJson["fsm_machines"].type == JSONType.array) {
        res.machines = bodyJson["fsm_machines"];
        bool[string] oldMc;
        if ("fsm_machines" in cur && cur["fsm_machines"].type == JSONType.array) {
            foreach (m; cur["fsm_machines"].array) oldMc[jStr(m, "name")] = true;
        }
        foreach (m; res.machines.array) {
            string nm = jStr(m, "name").strip();
            if (nm.length == 0) {
                res.ok = false;
                res.error = "fsm_machines entry is missing 'name'";
                return res;
            }
            validMachines[nm] = true;
            if (nm !in oldMc) {
                res.diffs ~= "[+ MACHINE] " ~ nm ~ " (init=" ~ jStr(m, "initial_state", "IDLE") ~ ", fault=" ~ jStr(m, "fault_state", "FAULT") ~ ")";
            }
        }
        foreach (oldNm, _; oldMc) {
            if (oldNm !in validMachines) res.diffs ~= "[- MACHINE] " ~ oldNm ~ " (removed)";
        }
    }

    bool[string] validMachineStates;
    if ("fsm_states" in bodyJson && bodyJson["fsm_states"].type == JSONType.array) {
        res.states = bodyJson["fsm_states"];
        string[string] oldStSum;
        if ("fsm_states" in cur && cur["fsm_states"].type == JSONType.array) {
            foreach (s; cur["fsm_states"].array) {
                string k = jStr(s, "machine_name") ~ "::" ~ jStr(s, "state_name");
                oldStSum[k] = format("id=%d fault=%d timeout=%dms actions=%s",
                    cast(int)jLong(s, "state_id", 0), jBool(s, "is_fault_state") ? 1 : 0,
                    cast(int)jLong(s, "timeout_ms", 5000), jStr(s, "entry_actions_json", "[]"));
            }
        }
        int[string] zeroStateCountByMachine;
        bool[string] faultStatesByMachine;
        foreach (s; res.states.array) {
            if (s.type != JSONType.object) {
                res.ok = false;
                res.error = "fsm_states entries must be JSON objects";
                return res;
            }
            string mNm = jStr(s, "machine_name").strip();
            string sNm = jStr(s, "state_name").strip();
            if ("state_id" in s) {
                auto sidVal = s["state_id"];
                if (sidVal.type == JSONType.string) {
                    try { cast(void)sidVal.str.strip().to!int; }
                    catch (Exception) {
                        res.ok = false;
                        res.error = format("State '%s.%s' has non-integer state_id '%s'", mNm, sNm, sidVal.str);
                        return res;
                    }
                } else if (sidVal.type != JSONType.integer && sidVal.type != JSONType.uinteger) {
                    res.ok = false;
                    res.error = format("State '%s.%s' state_id must be an integer", mNm, sNm);
                    return res;
                }
            }
            int sId    = cast(int)jLong(s, "state_id", 0);
            bool isFlt = jBool(s, "is_fault_state", false);
            int toutMs = (isFlt || sId == 0) ? 0 : 5000;
            if ("timeout_ms" in s) {
                auto tv = s["timeout_ms"];
                if (tv.type == JSONType.integer) toutMs = cast(int)tv.integer;
                else if (tv.type == JSONType.uinteger) toutMs = cast(int)tv.uinteger;
                else if (tv.type == JSONType.string) {
                    try { toutMs = tv.str.strip().to!int; }
                    catch (Exception) {
                        res.ok = false;
                        res.error = format("State '%s.%s' has non-integer timeout_ms '%s'", mNm, sNm, tv.str);
                        return res;
                    }
                } else {
                    res.ok = false;
                    res.error = format("State '%s.%s' timeout_ms must be an integer", mNm, sNm);
                    return res;
                }
            }
            if (mNm.length == 0 || sNm.length == 0) {
                res.ok = false;
                res.error = "fsm_states entry requires machine_name and state_name";
                return res;
            }
            if (sId == 0 && !isFlt) {
                string mUp = mNm.toUpper();
                int zc = (mUp in zeroStateCountByMachine) ? (zeroStateCountByMachine[mUp] + 1) : 1;
                zeroStateCountByMachine[mUp] = zc;
                if (zc > 1) {
                    res.ok = false;
                    res.error = format("Machine '%s' cannot declare multiple IDLE states with state_id == 0", mNm);
                    return res;
                }
            }
            if (isFlt) {
                faultStatesByMachine[mNm.toUpper() ~ "::" ~ sNm.toUpper()] = true;
            }
            if (!isFlt && sId != 0 && toutMs <= 0) {
                res.ok = false;
                res.error = format("State '%s.%s' (state_id=%d) must declare a positive integer timeout_ms > 0", mNm, sNm, sId);
                return res;
            }
            string actJson = "[]";
            if ("entry_actions" in s) {
                if (s["entry_actions"].type != JSONType.array) {
                    res.ok = false;
                    res.error = format("State '%s.%s' entry_actions must be a JSON array", mNm, sNm);
                    return res;
                }
                actJson = s["entry_actions"].toString();
            } else {
                actJson = jStr(s, "entry_actions_json", "[]");
            }
            string actErr;
            if (!validateEntryActionsJson(actJson, actErr)) {
                res.ok = false;
                res.error = format("State '%s.%s' invalid entry_actions_json: %s", mNm, sNm, actErr);
                return res;
            }
            string key = mNm ~ "::" ~ sNm;
            validMachineStates[key] = true;
            string nSum = format("id=%d fault=%d timeout=%dms actions=%s", sId, isFlt ? 1 : 0, toutMs, actJson);
            if (key !in oldStSum) {
                res.diffs ~= "[+ STATE] " ~ mNm ~ "." ~ sNm ~ " (" ~ nSum ~ ")";
            } else if (oldStSum[key] != nSum) {
                res.diffs ~= "[~ STATE] " ~ mNm ~ "." ~ sNm ~ ": " ~ oldStSum[key] ~ "  ==>  " ~ nSum;
            }
        }
        // Verify every non-IDLE, non-fault state resolves timeout_fault_state to a valid fault state in that machine!
        string[string] machineFaultDefault;
        if ("fsm_machines" in bodyJson && bodyJson["fsm_machines"].type == JSONType.array) {
            foreach (m; bodyJson["fsm_machines"].array) {
                if (m.type == JSONType.object) {
                    machineFaultDefault[jStr(m, "name").strip().toUpper()] = jStr(m, "fault_state", "FAULT").strip().toUpper();
                }
            }
        } else if ("fsm_machines" in cur && cur["fsm_machines"].type == JSONType.array) {
            foreach (m; cur["fsm_machines"].array) {
                if (m.type == JSONType.object) {
                    machineFaultDefault[jStr(m, "name").strip().toUpper()] = jStr(m, "fault_state", "FAULT").strip().toUpper();
                }
            }
        }
        foreach (s; res.states.array) {
            string mNm  = jStr(s, "machine_name").strip();
            string sNm  = jStr(s, "state_name").strip();
            int sId     = cast(int)jLong(s, "state_id", 0);
            bool isFlt  = jBool(s, "is_fault_state", false);
            if (isFlt || sId == 0) continue;
            string mUp  = mNm.toUpper();
            string tfUp = jStr(s, "timeout_fault_state").strip().toUpper();
            if (tfUp.length == 0 && (mUp in machineFaultDefault)) tfUp = machineFaultDefault[mUp];
            if (tfUp.length == 0 || ((mUp ~ "::" ~ tfUp) !in faultStatesByMachine)) {
                res.ok = false;
                res.error = format("State '%s.%s' timeout_fault_state '%s' does not match an is_fault_state=1 state in '%s'", mNm, sNm, tfUp, mNm);
                return res;
            }
        }
        foreach (oldK, _; oldStSum) {
            if (oldK !in validMachineStates) res.diffs ~= "[- STATE] " ~ oldK ~ " (removed)";
        }
    }

    if ("fsm_transitions" in bodyJson && bodyJson["fsm_transitions"].type == JSONType.array) {
        res.transitions = bodyJson["fsm_transitions"];
        long oldTrCnt = ("fsm_transitions" in cur && cur["fsm_transitions"].type == JSONType.array)
            ? cast(long)cur["fsm_transitions"].array.length
            : 0;
        foreach (idx, t; res.transitions.array) {
            string mNm  = jStr(t, "machine_name").strip();
            string fSt  = jStr(t, "from_state").strip();
            string tSt  = jStr(t, "to_state").strip();
            string cOp  = jStr(t, "cond_op", "==").strip();
            if (mNm.length == 0 || fSt.length == 0 || tSt.length == 0) {
                res.ok = false;
                res.error = format("Transition #%d requires machine_name, from_state, and to_state", cast(int)idx + 1);
                return res;
            }
            if (!isValidCompareOpStr(cOp, true)) {
                res.ok = false;
                res.error = format("Transition '%s: %s -> %s' has invalid cond_op '%s'", mNm, fSt, tSt, cOp);
                return res;
            }
        }
        if (cast(long)res.transitions.array.length != oldTrCnt) {
            res.diffs ~= format("[~ TRANSITIONS] %d -> %d configured guard row(s)", oldTrCnt, cast(long)res.transitions.array.length);
        }
    }

    if (res.diffs.length == 0) {
        res.warnings ~= "No structural differences detected against active Control-Plane tables.";
    }
    return res;
}

JSONValue deployControlPlanePayload(sqlite3* db, JSONValue bodyJson, out int httpStatus) {
    httpStatus = 200;
    bool mutatingFsm = ("fsm_machines" in bodyJson) || ("fsm_states" in bodyJson) || ("fsm_transitions" in bodyJson);
    if (mutatingFsm) {
        import runtime.axis_supervisor : hasAnyArmedSupervisedAxis;
        bool forceDeploy = (bodyJson.type == JSONType.object) && jBool(bodyJson, "force", false);
        string activeFsmErr;
        if (hasActiveNonIdleNonFaultFsm(activeFsmErr) && (!forceDeploy || hasAnyArmedSupervisedAxis())) {
            httpStatus = 409;
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(activeFsmErr);
            return err;
        }
    }
    auto stage = compileControlPlaneStageDiff(db, bodyJson);
    if (!stage.ok) {
        httpStatus = 400;
        JSONValue err = parseJSON("{}");
        err["ok"]    = JSONValue(false);
        err["error"] = JSONValue(stage.error);
        return err;
    }

    string sqlErr;
    synchronized (g_db_mutex) {
        if (db is null) {
            httpStatus = 500;
            return parseJSON(`{"ok":false,"error":"Database is not open"}`);
        }
        ensureControlPlaneTablesOnDb(db);
        if (!execCpSqlChecked(db, "BEGIN IMMEDIATE TRANSACTION;", sqlErr)) {
            httpStatus = 500;
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue("BEGIN IMMEDIATE failed: " ~ sqlErr);
            return err;
        }

        try {
            if ("safety_interlocks" in bodyJson && bodyJson["safety_interlocks"].type == JSONType.array) {
                if (!execCpSqlChecked(db, "DELETE FROM safety_interlocks;", sqlErr)) {
                    throw new Exception(sqlErr);
                }
                sqlite3_stmt* st = null;
                enum string iSql = "INSERT INTO safety_interlocks (name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message, sort_order) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);";
                if (sqlite3_prepare_v2(db, iSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
                    throw new Exception("prepare safety_interlocks failed");
                }
                scope(exit) sqlite3_finalize(st);
                foreach (idx, item; bodyJson["safety_interlocks"].array) {
                    if (item.type != JSONType.object) continue;
                    sqlite3_reset(st);
                    sqlite3_clear_bindings(st);
                    bindCpText(st, 1, jStr(item, "name").strip());
                    sqlite3_bind_int(st, 2, jBool(item, "enabled", true) ? 1 : 0);
                    bindCpText(st, 3, jStr(item, "cause_tag").strip());
                    bindCpText(st, 4, jStr(item, "cause_op", "==").strip());
                    sqlite3_bind_double(st, 5, jFloat(item, "cause_val", 1.0));
                    bindCpText(st, 6, jStr(item, "effect_target").strip());
                    sqlite3_bind_double(st, 7, jFloat(item, "safe_val", 0.0));
                    sqlite3_bind_int(st, 8, jBool(item, "latch_on_trip", false) ? 1 : 0);
                    bindCpText(st, 9, jStr(item, "message").strip());
                    sqlite3_bind_int(st, 10, cast(int)jLong(item, "sort_order", cast(long)idx));
                    if (sqlite3_step(st) != SQLITE_DONE) {
                        throw new Exception(cast(string)fromStringz(sqlite3_errmsg(db)).idup);
                    }
                }
            }

            if ("fsm_machines" in bodyJson && bodyJson["fsm_machines"].type == JSONType.array) {
                if (!execCpSqlChecked(db, "DELETE FROM fsm_machines;", sqlErr)) throw new Exception(sqlErr);
                sqlite3_stmt* st = null;
                enum string mSql = "INSERT INTO fsm_machines (name, enabled, task_name, initial_state, fault_state, reset_tag, start_tag, stop_tag, description) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);";
                if (sqlite3_prepare_v2(db, mSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
                    throw new Exception("prepare fsm_machines failed");
                }
                scope(exit) sqlite3_finalize(st);
                foreach (item; bodyJson["fsm_machines"].array) {
                    if (item.type != JSONType.object) continue;
                    sqlite3_reset(st);
                    sqlite3_clear_bindings(st);
                    bindCpText(st, 1, jStr(item, "name").strip());
                    sqlite3_bind_int(st, 2, jBool(item, "enabled", true) ? 1 : 0);
                    bindCpText(st, 3, jStr(item, "task_name", "MAIN").strip());
                    bindCpText(st, 4, jStr(item, "initial_state", "IDLE").strip());
                    bindCpText(st, 5, jStr(item, "fault_state", "FAULT").strip());
                    bindCpText(st, 6, jStr(item, "reset_tag").strip());
                    bindCpText(st, 7, jStr(item, "start_tag").strip());
                    bindCpText(st, 8, jStr(item, "stop_tag").strip());
                    bindCpText(st, 9, jStr(item, "description").strip());
                    if (sqlite3_step(st) != SQLITE_DONE) {
                        throw new Exception(cast(string)fromStringz(sqlite3_errmsg(db)).idup);
                    }
                }
            }

            if ("fsm_states" in bodyJson && bodyJson["fsm_states"].type == JSONType.array) {
                if (!execCpSqlChecked(db, "DELETE FROM fsm_states;", sqlErr)) throw new Exception(sqlErr);
                sqlite3_stmt* st = null;
                enum string sSql = "INSERT INTO fsm_states (machine_name, state_name, state_id, is_fault_state, entry_actions_json, dwell_min_ms, timeout_ms, timeout_fault_state, timeout_msg) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);";
                if (sqlite3_prepare_v2(db, sSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
                    throw new Exception("prepare fsm_states failed");
                }
                scope(exit) sqlite3_finalize(st);
                foreach (item; bodyJson["fsm_states"].array) {
                    if (item.type != JSONType.object) continue;
                    string actJson = "[]";
                    if ("entry_actions" in item && item["entry_actions"].type == JSONType.array) {
                        actJson = item["entry_actions"].toString();
                    } else {
                        actJson = jStr(item, "entry_actions_json", "[]");
                    }
                    int sId   = cast(int)jLong(item, "state_id", 0);
                    bool isFl = jBool(item, "is_fault_state", false);
                    int tout  = cast(int)jLong(item, "timeout_ms", (isFl || sId == 0) ? 0 : 5000);
                    sqlite3_reset(st);
                    sqlite3_clear_bindings(st);
                    bindCpText(st, 1, jStr(item, "machine_name").strip());
                    bindCpText(st, 2, jStr(item, "state_name").strip());
                    sqlite3_bind_int(st, 3, sId);
                    sqlite3_bind_int(st, 4, isFl ? 1 : 0);
                    bindCpText(st, 5, actJson);
                    sqlite3_bind_int(st, 6, cast(int)jLong(item, "dwell_min_ms", 0));
                    sqlite3_bind_int(st, 7, tout);
                    bindCpText(st, 8, jStr(item, "timeout_fault_state", "FAULT").strip());
                    bindCpText(st, 9, jStr(item, "timeout_msg").strip());
                    if (sqlite3_step(st) != SQLITE_DONE) {
                        throw new Exception(cast(string)fromStringz(sqlite3_errmsg(db)).idup);
                    }
                }
            }

            if ("fsm_transitions" in bodyJson && bodyJson["fsm_transitions"].type == JSONType.array) {
                if (!execCpSqlChecked(db, "DELETE FROM fsm_transitions;", sqlErr)) throw new Exception(sqlErr);
                sqlite3_stmt* st = null;
                enum string tSql = "INSERT INTO fsm_transitions (machine_name, from_state, priority, cond_tag, cond_op, cond_val, cond2_tag, cond2_op, cond2_val, to_state, note) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);";
                if (sqlite3_prepare_v2(db, tSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
                    throw new Exception("prepare fsm_transitions failed");
                }
                scope(exit) sqlite3_finalize(st);
                foreach (idx, item; bodyJson["fsm_transitions"].array) {
                    if (item.type != JSONType.object) continue;
                    sqlite3_reset(st);
                    sqlite3_clear_bindings(st);
                    bindCpText(st, 1, jStr(item, "machine_name").strip());
                    bindCpText(st, 2, jStr(item, "from_state").strip());
                    sqlite3_bind_int(st, 3, cast(int)jLong(item, "priority", cast(long)((idx + 1) * 10)));
                    bindCpText(st, 4, jStr(item, "cond_tag").strip());
                    bindCpText(st, 5, jStr(item, "cond_op", "==").strip());
                    sqlite3_bind_double(st, 6, jFloat(item, "cond_val", 1.0));
                    bindCpText(st, 7, jStr(item, "cond2_tag").strip());
                    bindCpText(st, 8, jStr(item, "cond2_op", "==").strip());
                    sqlite3_bind_double(st, 9, jFloat(item, "cond2_val", 1.0));
                    bindCpText(st, 10, jStr(item, "to_state").strip());
                    bindCpText(st, 11, jStr(item, "note").strip());
                    if (sqlite3_step(st) != SQLITE_DONE) {
                        throw new Exception(cast(string)fromStringz(sqlite3_errmsg(db)).idup);
                    }
                }
            }

            if (!execCpSqlChecked(db, "COMMIT;", sqlErr)) {
                throw new Exception("COMMIT failed: " ~ sqlErr);
            }
        } catch (Exception ex) {
            string dummy;
            execCpSqlChecked(db, "ROLLBACK;", dummy);
            httpStatus = 400;
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(ex.msg);
            return err;
        }
    }

    hydrateControlPlaneFromDb(db);
    import runtime.sdk_codegen : generateMechSdkFiles;
    try { generateMechSdkFiles(false); } catch (Exception) {}

    JSONValue outJson = buildControlPlaneLiveStateJson(db);
    JSONValue[] diffArr;
    foreach (d; stage.diffs) diffArr ~= JSONValue(d);
    outJson["diffs"] = JSONValue(diffArr);
    return outJson;
}

HttpResponse dispatchControlPlaneRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;

    // 1. Pre-Flight Virtual Backplane (SIM_MODE)
    if (req.path == "/api/sim/mode") {
        if (req.method == "GET") {
            JSONValue r = parseJSON("{}");
            r["ok"]       = JSONValue(true);
            r["sim_mode"] = JSONValue(isSimModeActive());
            return HttpResponse.json(r.toString());
        }
        if (req.method == "POST") {
            HttpResponse denied;
            if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
            JSONValue bodyJson;
            try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
            catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
            bool wantSim     = jBool(bodyJson, "sim_mode", false);
            bool disarmFirst = jBool(bodyJson, "disarm_first", false);
            string errMsg;
            int stCode = 200;
            if (!setSimModeChecked(wantSim, disarmFirst, errMsg, stCode)) {
                JSONValue err = parseJSON("{}");
                err["ok"]    = JSONValue(false);
                err["error"] = JSONValue(errMsg);
                return HttpResponse.json(err.toString(), stCode);
            }
            JSONValue r = parseJSON("{}");
            r["ok"]       = JSONValue(true);
            r["sim_mode"] = JSONValue(isSimModeActive());
            return HttpResponse.json(r.toString());
        }
    }

    if (req.path == "/api/sim/inject" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }

        if (jBool(bodyJson, "clear_all", false)) {
            import runtime.sim_backplane : clearAllSimInjections;
            clearAllSimInjections();
            return HttpResponse.json(`{"ok":true,"cleared_all":true}`);
        }

        if ("signals" in bodyJson && bodyJson["signals"].type == JSONType.array) {
            int count = 0;
            foreach (item; bodyJson["signals"].array) {
                if (item.type != JSONType.object) continue;
                string tag = jStr(item, "tag");
                string qual = jStr(item, "quality");
                JSONValue val = ("value" in item) ? item["value"] : JSONValue(0);
                string em;
                int slotIdx = -1;
                if (!injectSimSignal(tag, val, em, slotIdx, qual)) {
                    JSONValue err = parseJSON("{}");
                    err["ok"]    = JSONValue(false);
                    err["error"] = JSONValue(em);
                    return HttpResponse.json(err.toString(), 400);
                }
                count++;
            }
            return HttpResponse.json(format(`{"ok":true,"injected":%d}`, count));
        }

        string tag = jStr(bodyJson, "tag");
        string qual = jStr(bodyJson, "quality");
        JSONValue val = ("value" in bodyJson) ? bodyJson["value"] : JSONValue(0);
        string errMsg;
        int slotIdx = -1;
        if (!injectSimSignal(tag, val, errMsg, slotIdx, qual)) {
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(errMsg);
            return HttpResponse.json(err.toString(), 400);
        }
        return HttpResponse.json(format(`{"ok":true,"slot_idx":%d}`, slotIdx));
    }

    // 2. Declarative Control-Plane State, Stage Diff, Deploy & Commands
    if (req.path == "/api/control-plane/state" && req.method == "GET") {
        JSONValue st;
        synchronized (g_db_mutex) {
            st = buildControlPlaneLiveStateJson(g_db);
        }
        return HttpResponse.json(st.toString());
    }

    if (req.path == "/api/control-plane/stage" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_ENGINEER, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }

        ControlPlaneStageResult sr;
        synchronized (g_db_mutex) {
            sr = compileControlPlaneStageDiff(g_db, bodyJson);
        }
        JSONValue r = parseJSON("{}");
        r["ok"] = JSONValue(sr.ok);
        if (!sr.ok) {
            r["error"] = JSONValue(sr.error);
            return HttpResponse.json(r.toString(), 400);
        }
        JSONValue[] dArr, wArr;
        foreach (d; sr.diffs)    dArr ~= JSONValue(d);
        foreach (w; sr.warnings) wArr ~= JSONValue(w);
        r["diffs"]    = JSONValue(dArr);
        r["warnings"] = JSONValue(wArr);
        return HttpResponse.json(r.toString());
    }

    if (req.path == "/api/control-plane/deploy" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_ENGINEER, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }

        int stCode = 200;
        JSONValue outJson = deployControlPlanePayload(g_db, bodyJson, stCode);
        return HttpResponse.json(outJson.toString(), stCode);
    }

    if (req.path == "/api/control-plane/interlock/reset" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
        int cleared = resetClearedLatchedInterlocks();
        return HttpResponse.json(format(`{"ok":true,"cleared":%d}`, cleared));
    }

    if (req.path == "/api/control-plane/fsm/command" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
        string mc  = jStr(bodyJson, "machine", jStr(bodyJson, "machine_name"));
        string cmd = jStr(bodyJson, "command");
        string errMsg;
        if (!triggerFsmMachineCommand(mc, cmd, errMsg)) {
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(errMsg);
            return HttpResponse.json(err.toString(), 400);
        }
        return HttpResponse.json(`{"ok":true}`);
    }

    // 3. 1 kHz MechScope Oscilloscope Endpoints
    if (req.path == "/api/scope/config") {
        if (req.method == "GET") {
            return HttpResponse.json(buildMechScopeConfigJson().toString());
        }
        if (req.method == "POST") {
            HttpResponse denied;
            if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
            JSONValue bodyJson;
            try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
            catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
            string errMsg;
            JSONValue cfg = configureMechScope(bodyJson, errMsg);
            if (errMsg.length > 0) {
                JSONValue err = parseJSON("{}");
                err["ok"]    = JSONValue(false);
                err["error"] = JSONValue(errMsg);
                return HttpResponse.json(err.toString(), 400);
            }
            return HttpResponse.json(cfg.toString());
        }
    }

    if (req.path == "/api/scope/arm" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_OPERATOR, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
        bool arm   = jBool(bodyJson, "armed", true);
        bool force = jBool(bodyJson, "force_trigger", false);
        return HttpResponse.json(armMechScope(arm, force).toString());
    }

    if (req.path == "/api/scope/snapshot" && req.method == "GET") {
        int maxPts = 4096;
        if (auto p = "max_points" in req.queryParams) {
            try { maxPts = (*p).to!int; } catch (Exception) {}
        }
        string sinceTok = "";
        if (auto st = "since_token" in req.queryParams) sinceTok = (*st).strip();
        else if (auto sg = "since_gen" in req.queryParams) sinceTok = (*sg).strip();
        return HttpResponse.json(buildMechScopeSnapshotJson(maxPts, sinceTok).toString());
    }

    // 4. Equipment Bundles Direct CRUD Endpoints (/api/equipment_bundles)
    if (req.path == "/api/equipment_bundles" && req.method == "GET") {
        import runtime.equipment_bundles : buildEquipmentBundlesListJson;
        return HttpResponse.json(buildEquipmentBundlesListJson().toString());
    }
    if ((req.path == "/api/equipment_bundles" || req.path == "/api/equipment_bundles/save") && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_ENGINEER, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
        import runtime.equipment_bundles : saveEquipmentBundleAndHydrate, buildEquipmentBundlesListJson;
        string errMsg;
        if (!saveEquipmentBundleAndHydrate(bodyJson, errMsg)) {
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(errMsg);
            return HttpResponse.json(err.toString(), 400);
        }
        invalidateCachedStateAndTelemetry();
        return HttpResponse.json(buildEquipmentBundlesListJson().toString());
    }
    if (req.path == "/api/equipment_bundles/delete" && req.method == "POST") {
        HttpResponse denied;
        if (!requireRole(currentUser, ROLE_ENGINEER, denied)) return denied;
        JSONValue bodyJson;
        try { bodyJson = parseJSON(req.bodyStr.length ? req.bodyStr : "{}"); }
        catch (Exception) { return HttpResponse.json(`{"ok":false,"error":"Invalid JSON"}`, 400); }
        string bName = jStr(bodyJson, "bundle_name", jStr(bodyJson, "name"));
        import runtime.equipment_bundles : deleteEquipmentBundleAndHydrate, buildEquipmentBundlesListJson;
        string errMsg;
        if (!deleteEquipmentBundleAndHydrate(bName, errMsg)) {
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(errMsg);
            return HttpResponse.json(err.toString(), 400);
        }
        invalidateCachedStateAndTelemetry();
        return HttpResponse.json(buildEquipmentBundlesListJson().toString());
    }

    matched = false;
    return HttpResponse.json(`{"ok":false}`, 404);
}
