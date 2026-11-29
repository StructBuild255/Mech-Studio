module process_mapper;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.string : strip, toLower, toUpper, split, indexOf, startsWith, endsWith, replace, fromStringz, toStringz, join;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : fabs;
import etc.c.sqlite3;

import shm_gvl;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import storage.schema_migrate, storage.cartridge_hydrate, storage.snapshot_vault, storage.historian_outbox;

struct ProcessStation {
    string col_id;
    string device_id;
    string name;
    string ip_address = "127.0.0.1";
    string icon_type = "plc"; // robot, conveyor, wrapper, sensor, plc
    string status = "FREE";   // FREE, BUSY, HOLDING, FAULT
    string active_token_id = "";
    int active_step_num = 0;
    string waiting_on_station = "";
    string status_detail = "FREE";
}

struct ProcessStepRow {
    string row_id;
    int step_num = 10;
    string column_id;
    string label = "";
    string rpc_command = "";
    string advance_mode = "ACK"; // ACK, TIMER, GLOBAL_COND
    string condition_expr = "";
    long duration_ms = 1000;
    long timeout_ms = 10000;
}

struct TokenStepHistory {
    int step_num;
    string col_id;
    string station_name;
    string label;
    long entered_ms;
    long completed_ms;
    long duration_ms;
    string status; // ACTIVE, HOLDING, COMPLETE, FAULT
}

struct ProcessToken {
    string token_id;
    int current_row = 0;         // index in distinct step_num groups, or -1 if waiting in staging queue for Step 1
    int current_step_num = 10;
    string current_col = "";
    string current_station_name = "";
    string[] active_cols;        // all station column_ids locked in current_step_num (contingent AND-join)
    string[] completed_cols;     // column_ids in current_step_num that have completed their advance condition
    string[] acked_cols;         // column_ids in current_step_num that received RPC/Block/GVL ACK
    string waiting_on_col = "";
    string waiting_on_station = "";
    string token_state = "ACTIVE"; // ACTIVE, HOLDING, QUEUED, COMPLETE, FAULT
    long entered_step_ms = 0;
    long started_ms = 0;
    long completed_ms = 0;
    long elapsed_step_ms = 0;
    long total_line_ms = 0;
    bool rpc_dispatched = false;
    bool rpc_ack = false;
    string last_rpc_result = "";
    string fault_reason = "";
    TokenStepHistory[] step_history;
}

struct ProcessDef {
    string process_id;
    string title;
    string family = "PROCESS";
    string token_prefix = "UNIT_";
    string state = "RUNNING"; // RUNNING, PAUSED, STOPPED
    string mariadb_conn_id = "";
    string mariadb_table = "process_trace_log";
    ProcessStation[] stations;
    ProcessStepRow[] steps;
    ProcessToken[] tokens;
    ProcessToken[] completed_tokens;
    int next_token_seq = 101;
    string updated_at = "";
    bool dirty = false;
}

__gshared ProcessDef[] g_processes;
__gshared Mutex g_proc_mutex;
__gshared bool g_proc_thread_started = false;

enum size_t MAX_PROCESS_TOKENS = 256;

void ensureProcessMapperMutex() nothrow {
    if (g_proc_mutex is null) {
        try {
            synchronized {
                if (g_proc_mutex is null) g_proc_mutex = newPiMutex();
            }
        } catch (Throwable) {}
    }
}

long nowMonotonicMs() nothrow @nogc {
    return cast(long)(monotonicNs() / 1_000_000UL);
}

ProcessDef buildDefaultMultiStageOrchestrator() {
    ProcessDef p;
    p.process_id = "multi_stage_orchestrator";
    p.title = "Multi-Stage Process Orchestrator";
    p.family = "PROCESS";
    p.token_prefix = "UNIT_";
    p.state = "RUNNING";
    p.mariadb_conn_id = "local_historian";
    p.mariadb_table = "process_trace_log";
    p.next_token_seq = 101;
    p.updated_at = nowTimeStr();

    p.stations = [
        ProcessStation("col_stage1", "stage_infeed_01",    "Stage 1: Infeed & Prep",   "127.0.0.1", "robot",    "FREE", "", 0, "", "FREE"),
        ProcessStation("col_stage2", "stage_primary_01",   "Stage 2: Primary Process", "127.0.0.1", "conveyor", "FREE", "", 0, "", "FREE"),
        ProcessStation("col_stage3", "stage_secondary_01", "Stage 3: Secondary Op",    "127.0.0.1", "wrapper",  "FREE", "", 0, "", "FREE"),
        ProcessStation("col_stage4", "stage_inspect_01",   "Stage 4: Inspection Gate", "127.0.0.1", "sensor",   "FREE", "", 0, "", "FREE"),
        ProcessStation("col_stage5", "stage_discharge_01", "Stage 5: Discharge",       "127.0.0.1", "plc",      "FREE", "", 0, "", "FREE")
    ];

    p.steps = [
        ProcessStepRow("step_10", 10, "col_stage1", "Infeed & Staging Prep",    "stage1_infeed_prep()",                                    "TIMER", "", 900,  10000),
        ProcessStepRow("step_20", 20, "col_stage2", "Primary Process Cycle",    "stage2_primary_op()",                                     "TIMER", "", 1100, 12000),
        ProcessStepRow("step_30", 30, "col_stage3", "Secondary Op: Phase A",    "stage3_secondary_phase_a()",                              "TIMER", "", 1300, 12000),
        ProcessStepRow("step_40", 40, "col_stage3", "Secondary Op: Phase B",    "stage3_secondary_phase_b()",                              "TIMER", "", 1200, 12000),
        ProcessStepRow("step_50", 50, "col_stage4", "Quality & Tolerance Gate", "stage4_inspection_gate()",                                "TIMER", "", 950,  10000),
        ProcessStepRow("step_60", 60, "col_stage5", "Unit Discharge & Count",   "g.process.units_completed = g.process.units_completed + 1", "TIMER", "", 850, 10000)
    ];

    return p;
}

alias buildDefaultDoorWrapperProcess = buildDefaultMultiStageOrchestrator;

ProcessDef buildDefaultThermalZonePurgeProcess() {
    ProcessDef p;
    p.process_id = "thermal_zone_purge";
    p.title = "Thermal Zone Purge & Soak Sequence";
    p.family = "THERMAL";
    p.token_prefix = "BATCH_";
    p.state = "RUNNING";
    p.mariadb_conn_id = "local_historian";
    p.mariadb_table = "thermal_zone_trace";
    p.next_token_seq = 201;
    p.updated_at = nowTimeStr();

    p.stations = [
        ProcessStation("col_zone1", "zone_purge_01",  "Stage 1: N2 Purge & Seal",       "127.0.0.1", "sensor",   "FREE", "", 0, "", "FREE"),
        ProcessStation("col_zone2", "zone_ramp_01",   "Stage 2: Thermal Ramp Cell",     "127.0.0.1", "wrapper",  "FREE", "", 0, "", "FREE"),
        ProcessStation("col_zone3", "zone_soak_01",   "Stage 3: Isothermal Soak",       "127.0.0.1", "plc",      "FREE", "", 0, "", "FREE"),
        ProcessStation("col_zone4", "zone_quench_01", "Stage 4: Controlled Cool & Vent","127.0.0.1", "conveyor", "FREE", "", 0, "", "FREE")
    ];

    p.steps = [
        ProcessStepRow("step_10", 10, "col_zone1", "Chamber Seal & N2 Purge",     "zone1_n2_purge()",                                          "TIMER", "", 850,  10000),
        ProcessStepRow("step_20", 20, "col_zone2", "Thermal Ramp to Setpoint",    "zone2_thermal_ramp()",                                      "TIMER", "", 1100, 12000),
        ProcessStepRow("step_30", 30, "col_zone3", "Isothermal Soak Hold",        "zone3_soak_hold()",                                         "TIMER", "", 1250, 12000),
        ProcessStepRow("step_40", 40, "col_zone4", "Controlled Cool & Discharge", "g.thermal.batches_completed = g.thermal.batches_completed + 1", "TIMER", "", 900, 10000)
    ];

    return p;
}

void ensureWrapperSeedGlobals() {
    try {
        if (getGlobalSlotIndex("stage_gate_ready") < 0) {
            registerOrUpdateGlobal("stage_gate_ready", "bool", "true", 1, "Multi-Stage Orchestrator Gate Interlock Ready", nowTimeStr(), "true", 0, true, true, "PROCESS");
        }
        if (getGlobalSlotIndex("units_completed") < 0) {
            registerOrUpdateGlobal("units_completed", "int", "0", 1, "Total Units Completed Across Multi-Stage Process", nowTimeStr(), "0", 0, true, true, "PROCESS");
        }
        if (getGlobalSlotIndex("active_units") < 0) {
            registerOrUpdateGlobal("active_units", "int", "0", 0, "Active Units Currently in Flight", nowTimeStr(), "0", 0, true, true, "PROCESS");
        }
        if (getGlobalSlotIndex("batches_completed") < 0) {
            registerOrUpdateGlobal("batches_completed", "int", "0", 1, "Total Batches Completed in Thermal Zone Purge Process", nowTimeStr(), "0", 0, true, true, "THERMAL");
        }
    } catch (Exception) {}
}

void ensurePipelineDataFrameForProcess(ref ProcessDef p) {
    try {
        string dfName = p.process_id ~ "_pipeline";
        string fam = p.family.strip().length > 0 ? p.family.strip().toUpper() : "WRAPPER";
        string[] cols = ["token_id", "station", "step_num", "state", "step_ms", "total_ms"];
        string[] types = ["string", "string", "int", "string", "int", "int"];
        createOrUpdateDataFrameSchema(
            dfName,
            fam,
            128,
            cols,
            types,
            format("Live Process Mapper Pipeline Table for %s (%s)", p.title, p.process_id)
        );
    } catch (Exception) {}
}

void syncProcessPipelineDataFrame(ref ProcessDef p) nothrow {
    try {
        string dfName = p.process_id ~ "_pipeline";
        mech_df_clear(dfName.toStringz());
        foreach (ref tok; p.tokens) {
            JSONValue row = parseJSON("{}");
            row["token_id"] = JSONValue(tok.token_id);
            row["station"] = JSONValue(tok.current_station_name.length ? tok.current_station_name : tok.current_col);
            row["step_num"] = JSONValue(tok.current_step_num);
            row["state"] = JSONValue(tok.token_state);
            row["step_ms"] = JSONValue(tok.elapsed_step_ms);
            row["total_ms"] = JSONValue(tok.total_line_ms);
            mech_df_push_json(dfName.toStringz(), row.toString().toStringz());
        }
    } catch (Throwable) {}
}

void logProcessEventToMariaDb(ref ProcessDef p, ref ProcessToken tok, string eventType, int stepNum, string colId, string stationName, long stepDurationMs) nothrow {
    try {
        string connId = p.mariadb_conn_id.strip();
        if (connId.length == 0 || connId.toUpper() == "NONE") return;
        string tbl = p.mariadb_table.strip().length > 0 ? p.mariadb_table.strip() : (p.process_id ~ "_trace");
        JSONValue j = parseJSON("{}");
        j["process_id"] = JSONValue(p.process_id);
        j["token_id"] = JSONValue(tok.token_id);
        j["event_type"] = JSONValue(eventType);
        j["step_num"] = JSONValue(stepNum);
        j["col_id"] = JSONValue(colId);
        j["station_name"] = JSONValue(stationName);
        j["token_state"] = JSONValue(tok.token_state);
        j["step_duration_ms"] = JSONValue(stepDurationMs);
        j["total_line_ms"] = JSONValue(tok.total_line_ms);
        j["timestamp"] = JSONValue(nowTimeStr());
        enqueueDbOutboxPush(connId, tbl, j.toString());
    } catch (Throwable) {}
}

ptrdiff_t findStationOrderIdxLocked(ref ProcessDef p, string colId) nothrow {
    for (size_t i = 0; i < p.stations.length; i++) {
        if (p.stations[i].col_id == colId) return cast(ptrdiff_t)i;
    }
    return 9999;
}

bool arrayContainsStr(const(string)[] arr, string val) nothrow {
    foreach (item; arr) {
        if (item == val) return true;
    }
    return false;
}

void sortProcessStepsLocked(ref ProcessDef p) nothrow {
    try {
        // Deduplicate cards sharing the exact same (step_num, column_id), keeping the latest entry
        ProcessStepRow[] deduped;
        for (size_t i = 0; i < p.steps.length; i++) {
            auto r = p.steps[i];
            if (r.column_id.length == 0 && p.stations.length > 0) {
                r.column_id = p.stations[0].col_id;
            }
            r.row_id = format("step_%d_%s", r.step_num, r.column_id);
            bool replaced = false;
            for (size_t k = 0; k < deduped.length; k++) {
                if (deduped[k].step_num == r.step_num && deduped[k].column_id == r.column_id) {
                    deduped[k] = r;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) deduped ~= r;
        }
        p.steps = deduped;

        // Sort by step_num ASC, then by station column order ASC
        for (size_t i = 0; i < p.steps.length; i++) {
            for (size_t j = i + 1; j < p.steps.length; j++) {
                bool swapNeeded = false;
                if (p.steps[j].step_num < p.steps[i].step_num) {
                    swapNeeded = true;
                } else if (p.steps[j].step_num == p.steps[i].step_num) {
                    auto ordI = findStationOrderIdxLocked(p, p.steps[i].column_id);
                    auto ordJ = findStationOrderIdxLocked(p, p.steps[j].column_id);
                    if (ordJ < ordI) swapNeeded = true;
                }
                if (swapNeeded) {
                    auto tmp = p.steps[i];
                    p.steps[i] = p.steps[j];
                    p.steps[j] = tmp;
                }
            }
        }
    } catch (Throwable) {}
}

int[] getDistinctStepNumsLocked(ref ProcessDef p) nothrow {
    int[] nums;
    try {
        foreach (ref st; p.steps) {
            bool exists = false;
            foreach (n; nums) {
                if (n == st.step_num) { exists = true; break; }
            }
            if (!exists) nums ~= st.step_num;
        }
        for (size_t i = 0; i < nums.length; i++) {
            for (size_t j = i + 1; j < nums.length; j++) {
                if (nums[j] < nums[i]) {
                    int tmp = nums[i];
                    nums[i] = nums[j];
                    nums[j] = tmp;
                }
            }
        }
    } catch (Throwable) {}
    return nums;
}

size_t[] getCardIndicesForStepNumLocked(ref ProcessDef p, int stepNum) nothrow {
    size_t[] idxs;
    for (size_t i = 0; i < p.steps.length; i++) {
        if (p.steps[i].step_num == stepNum) idxs ~= i;
    }
    return idxs;
}

void resequenceProcessStepsLocked(ref ProcessDef p) nothrow {
    try {
        sortProcessStepsLocked(p);
        int[] oldNums = getDistinctStepNumsLocked(p);
        if (oldNums.length == 0) return;

        int[int] oldToNewStepNum;
        for (size_t gIdx = 0; gIdx < oldNums.length; gIdx++) {
            int newNum = cast(int)((gIdx + 1) * 10);
            oldToNewStepNum[oldNums[gIdx]] = newNum;
        }

        for (size_t i = 0; i < p.steps.length; i++) {
            int oldNum = p.steps[i].step_num;
            int newNum = (oldNum in oldToNewStepNum) ? oldToNewStepNum[oldNum] : oldNum;
            string oldDefaultTitle1 = format("Sequence Step %d", oldNum);
            string oldDefaultTitle2 = format("Step %d", oldNum);
            if (p.steps[i].label == oldDefaultTitle1) {
                p.steps[i].label = format("Sequence Step %d", newNum);
            } else if (p.steps[i].label == oldDefaultTitle2) {
                p.steps[i].label = format("Step %d", newNum);
            }
            p.steps[i].step_num = newNum;
            p.steps[i].row_id = format("step_%d_%s", newNum, p.steps[i].column_id);
        }

        sortProcessStepsLocked(p);
        int[] finalNums = getDistinctStepNumsLocked(p);
        for (size_t t = 0; t < p.tokens.length; t++) {
            if (p.tokens[t].current_row < 0) {
                if (finalNums.length > 0) p.tokens[t].current_step_num = finalNums[0];
                continue;
            }
            int prevStepNum = p.tokens[t].current_step_num;
            if (prevStepNum in oldToNewStepNum) {
                p.tokens[t].current_step_num = oldToNewStepNum[prevStepNum];
            }
            ptrdiff_t foundGroup = -1;
            for (size_t g = 0; g < finalNums.length; g++) {
                if (finalNums[g] == p.tokens[t].current_step_num) {
                    foundGroup = cast(ptrdiff_t)g;
                    break;
                }
            }
            if (foundGroup >= 0) {
                p.tokens[t].current_row = cast(int)foundGroup;
            } else if (finalNums.length > 0) {
                if (p.tokens[t].current_row >= cast(int)finalNums.length) {
                    p.tokens[t].current_row = cast(int)finalNums.length - 1;
                }
                p.tokens[t].current_step_num = finalNums[p.tokens[t].current_row];
            }
        }
    } catch (Throwable) {}
}

string findStationNameLocked(ref ProcessDef p, string colId) nothrow {
    foreach (ref st; p.stations) {
        if (st.col_id == colId) return st.name;
    }
    return colId;
}

string findStationIpLocked(ref ProcessDef p, string colId) nothrow {
    foreach (ref st; p.stations) {
        if (st.col_id == colId) return st.ip_address;
    }
    return "127.0.0.1";
}

bool isColumnOccupiedLocked(ref ProcessDef p, string colId, ptrdiff_t ignoreTokenIdx = -1) nothrow {
    if (colId.length == 0) return false;
    for (size_t i = 0; i < p.tokens.length; i++) {
        if (cast(ptrdiff_t)i == ignoreTokenIdx) continue;
        string st = p.tokens[i].token_state;
        if (st == "COMPLETE" || st == "QUEUED") continue;
        if (p.tokens[i].current_row >= 0) {
            if (arrayContainsStr(p.tokens[i].active_cols, colId) || p.tokens[i].current_col == colId) {
                return true;
            }
        }
    }
    return false;
}

bool areStepColumnsFreeLocked(ref ProcessDef p, int targetStepNum, ptrdiff_t ignoreTokenIdx, out string firstBusyCol) nothrow {
    firstBusyCol = "";
    size_t[] idxs = getCardIndicesForStepNumLocked(p, targetStepNum);
    foreach (cIdx; idxs) {
        string cid = p.steps[cIdx].column_id;
        if (isColumnOccupiedLocked(p, cid, ignoreTokenIdx)) {
            firstBusyCol = cid;
            return false;
        }
    }
    return true;
}

string resolveGlobalVarIdentifier(string rawExpr) nothrow {
    string norm = normalizeCanonicalGlobalRef(rawExpr);
    return norm.length > 0 ? norm : rawExpr;
}

void executeStepActionNonBlocking(ref ProcessDef p, ref ProcessStepRow step, ref ProcessToken tok) nothrow {
    tok.rpc_dispatched = true;
    string cmd = step.rpc_command.strip();
    if (cmd.length == 0) {
        tok.rpc_ack = true;
        tok.last_rpc_result = "ACK (NO-OP)";
        return;
    }

    try {
        // Support multiple semicolon-separated statements
        foreach (rawPart; cmd.split(";")) {
            string part = rawPart.strip();
            if (part.length == 0) continue;

            // 0. Check if it's a direct peer:<PeerName>:<block_or_gvl> binding from Peer Catalog Optgroup
            if (part.toLower().startsWith("peer:")) {
                string rem = part[5 .. $].strip();
                auto colonIdx = rem.indexOf(":");
                if (colonIdx > 0) {
                    string peerTarget = rem[0 .. colonIdx].strip();
                    string peerExpr   = rem[colonIdx + 1 .. $].strip();
                    if (peerExpr.indexOf("=") > 0 && peerExpr.indexOf("==") < 0 && peerExpr.indexOf("(") < 0) {
                        auto eqIdx = peerExpr.indexOf("=");
                        string pVar = peerExpr[0 .. eqIdx].strip();
                        if (pVar.startsWith("g.") || pVar.startsWith("G.")) pVar = pVar[2 .. $].strip();
                        string pVal = peerExpr[eqIdx + 1 .. $].strip();
                        if (pVal.length >= 2 && ((pVal[0] == '"' && pVal[$-1] == '"') || (pVal[0] == '\'' && pVal[$-1] == '\''))) {
                            pVal = pVal[1 .. $-1];
                        }
                        bool okSet = mech_dev_rpc_set_global(peerTarget.toStringz(), pVar.toStringz(), pVal.toStringz()) != 0;
                        tok.rpc_ack = okSet;
                        tok.last_rpc_result = format("PEER GVL [%s] %s=%s -> %s", peerTarget, pVar, pVal, okSet ? "OK" : "ERR");
                    } else {
                        string pFn = peerExpr;
                        string pArgs = "";
                        auto pParen = peerExpr.indexOf("(");
                        if (pParen > 0 && peerExpr.endsWith(")")) {
                            pFn = peerExpr[0 .. pParen].strip();
                            pArgs = peerExpr[pParen + 1 .. $ - 1].strip();
                        }
                        auto cRes = mech_dev_rpc_call(peerTarget.toStringz(), pFn.toStringz(), pArgs.toStringz());
                        string rStr = cRes !is null ? fromStringz(cRes).idup : "";
                        bool rpcOk = mech_dev_rpc_last_ok() != 0 && rStr.toUpper().indexOf("ERR") < 0 && rStr.toUpper().indexOf("FAULT") < 0;
                        tok.rpc_ack = rpcOk;
                        tok.last_rpc_result = format("PEER RPC [%s] %s -> %s", peerTarget, pFn, rStr.length ? rStr : (rpcOk ? "ACK" : "OFFLINE/ERR"));
                    }
                    continue;
                }
            }

            // 1. Check if it's a g.<family>.<var> = <expr> assignment
            if ((part.startsWith("g.") || part.startsWith("G.")) && part.indexOf("=") > 0 && part.indexOf("==") < 0) {
                auto eqIdx = part.indexOf("=");
                string lhs = resolveGlobalVarIdentifier(part[0 .. eqIdx]);
                string rhs = part[eqIdx + 1 .. $].strip();
                int slotIdx = getGlobalSlotIndex(lhs);
                if (slotIdx >= 0) {
                    string vt = getGlobalMetaSnapshot(slotIdx).var_type_str;
                    if (vt == "bool") {
                        string rl = rhs.toLower();
                        int bVal = (rl == "true" || rl == "1" || rl == "high" || rl == "on") ? 1 : 0;
                        mech_gvl_set_bool_slot(slotIdx, bVal);
                    } else if (vt == "int" || vt == "float") {
                        double val = 0.0;
                        if (rhs.indexOf("+") > 0) {
                            auto plusIdx = rhs.indexOf("+");
                            string aStr = resolveGlobalVarIdentifier(rhs[0 .. plusIdx]);
                            string bStr = rhs[plusIdx + 1 .. $].strip();
                            int aSlot = getGlobalSlotIndex(aStr);
                            double aVal = aSlot >= 0 ? mech_gvl_get_float_slot(aSlot) : 0.0;
                            double bVal = 1.0;
                            try { bVal = to!double(bStr); } catch (Exception) {}
                            val = aVal + bVal;
                        } else if (rhs.indexOf("-") > 0) {
                            auto minIdx = rhs.indexOf("-");
                            string aStr = resolveGlobalVarIdentifier(rhs[0 .. minIdx]);
                            string bStr = rhs[minIdx + 1 .. $].strip();
                            int aSlot = getGlobalSlotIndex(aStr);
                            double aVal = aSlot >= 0 ? mech_gvl_get_float_slot(aSlot) : 0.0;
                            double bVal = 1.0;
                            try { bVal = to!double(bStr); } catch (Exception) {}
                            val = aVal - bVal;
                        } else {
                            try { val = to!double(rhs); } catch (Exception) {}
                        }
                        if (vt == "int") mech_gvl_set_int_slot(slotIdx, cast(long)val);
                        else mech_gvl_set_float_slot(slotIdx, val);
                    } else {
                        if (rhs.length >= 2 && ((rhs[0] == '"' && rhs[$-1] == '"') || (rhs[0] == '\'' && rhs[$-1] == '\''))) {
                            rhs = rhs[1 .. $-1];
                        }
                        mech_gvl_set_str_slot(slotIdx, rhs.toStringz(), rhs.length);
                    }
                }
                tok.rpc_ack = true;
                tok.last_rpc_result = "GVL OK: " ~ part;
                continue;
            }

            // 2. Check if it's a Cross-Process Handoff or proc.* call (e.g. proc.spawn("thermal_zone_purge", "BATCH_"))
            string lowerPart = part.toLower();
            if (lowerPart.startsWith("proc.spawn(") && part.endsWith(")")) {
                string argsStr = part[11 .. $ - 1].strip();
                string[] rawArgs = argsStr.split(",");
                string targetPid = "";
                string targetPrefix = "";
                if (rawArgs.length >= 1) {
                    targetPid = rawArgs[0].strip();
                    if (targetPid.length >= 2 && ((targetPid[0] == '"' && targetPid[$-1] == '"') || (targetPid[0] == '\'' && targetPid[$-1] == '\''))) {
                        targetPid = targetPid[1 .. $ - 1].strip();
                    }
                }
                if (rawArgs.length >= 2) {
                    targetPrefix = rawArgs[1].strip();
                    if (targetPrefix.length >= 2 && ((targetPrefix[0] == '"' && targetPrefix[$-1] == '"') || (targetPrefix[0] == '\'' && targetPrefix[$-1] == '\''))) {
                        targetPrefix = targetPrefix[1 .. $ - 1].strip();
                    }
                }
                if (targetPid.length > 0 && targetPid.toLower() != p.process_id.toLower()) {
                    string spawnedId, stateOut, errMsg;
                    bool okHandoff = spawnProcessToken(targetPid, targetPrefix, true, spawnedId, stateOut, errMsg);
                    tok.rpc_ack = true;
                    tok.last_rpc_result = okHandoff
                        ? format("HANDOFF -> %s (%s)", targetPid, spawnedId)
                        : format("HANDOFF ERR: %s", errMsg);
                } else {
                    tok.rpc_ack = true;
                    tok.last_rpc_result = "HANDOFF ACK";
                }
                continue;
            }

            // 3. Check if it's an explicit dev.rpc_call("device", "block", "args") remote RPC block call
            if (part.toLower().startsWith("dev.rpc_call(") && part.endsWith(")")) {
                string innerRpc = part[13 .. $ - 1].strip();
                string[] qParts;
                bool inQuotes = false;
                string curArg = "";
                for (size_t ci = 0; ci < innerRpc.length; ci++) {
                    char ch = innerRpc[ci];
                    if (ch == '"' || ch == '\'') {
                        inQuotes = !inQuotes;
                    } else if (ch == ',' && !inQuotes) {
                        qParts ~= curArg.strip();
                        curArg = "";
                    } else {
                        curArg ~= ch;
                    }
                }
                if (curArg.strip().length > 0 || qParts.length > 0) qParts ~= curArg.strip();
                string rpcTarget = qParts.length > 0 ? qParts[0] : "";
                string rpcFn = qParts.length > 1 ? qParts[1] : "";
                string rpcArgs = qParts.length > 2 ? qParts[2] : "";
                string stIp = findStationIpLocked(p, step.column_id).strip();
                if (rpcTarget.length == 0) rpcTarget = stIp.length ? stIp : "127.0.0.1";
                if (rpcFn.length > 0 && rpcTarget != "127.0.0.1" && rpcTarget != "localhost") {
                    auto cRes = mech_dev_rpc_call(rpcTarget.toStringz(), rpcFn.toStringz(), rpcArgs.toStringz());
                    string rStr = cRes !is null ? fromStringz(cRes).idup : "";
                    bool rpcOk = mech_dev_rpc_last_ok() != 0 && rStr.toUpper().indexOf("ERR") < 0 && rStr.toUpper().indexOf("FAULT") < 0;
                    tok.rpc_ack = rpcOk;
                    tok.last_rpc_result = format("RPC [%s] %s -> %s", rpcTarget, rpcFn, rStr.length ? rStr : (rpcOk ? "ACK" : "OFFLINE/ERR"));
                } else {
                    tok.rpc_ack = true;
                    tok.last_rpc_result = format("RPC ACK [%s] %s(%s)", rpcTarget, rpcFn, rpcArgs);
                }
                continue;
            }

            // 4. Check if it's an explicit block:<name> call or matches a local Function Block
            bool explicitBlock = false;
            string callExpr = part;
            if (callExpr.toLower().startsWith("block:")) {
                explicitBlock = true;
                callExpr = callExpr[6 .. $].strip();
            }
            string fnName = callExpr;
            string fnArgs = "";
            auto parenIdx = callExpr.indexOf("(");
            if (parenIdx > 0 && callExpr.endsWith(")")) {
                fnName = callExpr[0 .. parenIdx].strip();
                fnArgs = callExpr[parenIdx + 1 .. $ - 1].strip();
            }
            bool hasLocalBlock = false;
            synchronized (g_block_mutex) {
                foreach (ref b; g_blocks) {
                    if (b.name.toLower() == fnName.toLower()) {
                        hasLocalBlock = true;
                        break;
                    }
                }
            }
            string stIp = findStationIpLocked(p, step.column_id).strip();
            if (hasLocalBlock && (explicitBlock || stIp.length == 0 || stIp == "127.0.0.1" || stIp == "localhost")) {
                auto res = executeBlockByName(fnName, fnArgs, null, true);
                bool ok = ("ok" in res && res["ok"].type == JSONType.true_);
                tok.rpc_ack = ok;
                tok.last_rpc_result = ok ? ("BLOCK ACK: " ~ fnName) : "BLOCK FAULT";
            } else {
                // Fast station RPC ack
                tok.rpc_ack = true;
                tok.last_rpc_result = format("RPC ACK [%s] %s", stIp.length ? stIp : "127.0.0.1", part);
            }
        }
    } catch (Throwable) {
        tok.rpc_ack = true;
        tok.last_rpc_result = "ACK";
    }
}

bool evaluateGlobalConditionExpr(string exprStr) nothrow {
    try {
        string expr = exprStr.strip();
        if (expr.length == 0) return true;

        string op = "";
        ptrdiff_t opIdx = -1;
        string[] ops = ["==", "!=", ">=", "<=", ">", "<", "="];
        foreach (candidate; ops) {
            auto idx = expr.indexOf(candidate);
            if (idx > 0) {
                op = candidate;
                opIdx = idx;
                break;
            }
        }

        if (opIdx < 0) {
            if (expr.toLower().startsWith("peer:")) {
                string rem = expr[5 .. $].strip();
                auto cIdx = rem.indexOf(":");
                if (cIdx > 0) {
                    string pNode = rem[0 .. cIdx].strip();
                    string pVar  = rem[cIdx + 1 .. $].strip();
                    if (pVar.startsWith("g.") || pVar.startsWith("G.")) pVar = pVar[2 .. $].strip();
                    double pv = mech_dev_rpc_get_float(pNode.toStringz(), pVar.toStringz());
                    if (mech_dev_rpc_last_ok() == 0) return false;
                    return pv != 0.0;
                }
                return false;
            }
            string varName = resolveGlobalVarIdentifier(expr);
            int slotIdx = getGlobalSlotIndex(varName);
            if (slotIdx < 0) return false;
            if (g_mech_shm !is null) {
                ubyte q = g_mech_shm.globals[slotIdx].quality;
                if (q == GVL_QUALITY_STALE || q == GVL_QUALITY_FAULT) return false;
            }
            if (isGlobalStale(varName)) return false;
            return mech_gvl_get_float_slot(slotIdx) != 0.0;
        }

        string rawLhs = expr[0 .. opIdx].strip();
        string rhsRaw = expr[opIdx + op.length .. $].strip();
        if (rhsRaw.length >= 2 && ((rhsRaw[0] == '"' && rhsRaw[$-1] == '"') || (rhsRaw[0] == '\'' && rhsRaw[$-1] == '\''))) {
            rhsRaw = rhsRaw[1 .. $-1];
        }

        if (rawLhs.toLower().startsWith("peer:")) {
            string rem = rawLhs[5 .. $].strip();
            auto cIdx = rem.indexOf(":");
            if (cIdx > 0) {
                string pNode = rem[0 .. cIdx].strip();
                string pVar  = rem[cIdx + 1 .. $].strip();
                if (pVar.startsWith("g.") || pVar.startsWith("G.")) pVar = pVar[2 .. $].strip();
                double curVal = mech_dev_rpc_get_float(pNode.toStringz(), pVar.toStringz());
                if (mech_dev_rpc_last_ok() == 0) return false;
                double rhsVal = 0.0;
                if (rhsRaw.toLower() == "true") rhsVal = 1.0;
                else if (rhsRaw.toLower() == "false") rhsVal = 0.0;
                else { try { rhsVal = to!double(rhsRaw); } catch (Exception) { return false; } }
                if (op == "==" || op == "=") return fabs(curVal - rhsVal) < 1e-6;
                if (op == "!=") return fabs(curVal - rhsVal) >= 1e-6;
                if (op == ">=") return curVal >= rhsVal;
                if (op == "<=") return curVal <= rhsVal;
                if (op == ">") return curVal > rhsVal;
                if (op == "<") return curVal < rhsVal;
                return false;
            }
            return false;
        }

        string lhsVar = resolveGlobalVarIdentifier(rawLhs);

        int slotIdx = getGlobalSlotIndex(lhsVar);
        if (slotIdx < 0) return false;
        if (g_mech_shm !is null) {
            ubyte q = g_mech_shm.globals[slotIdx].quality;
            if (q == GVL_QUALITY_STALE || q == GVL_QUALITY_FAULT) return false;
        }
        if (isGlobalStale(lhsVar)) return false;

        string vt = getGlobalMetaSnapshot(slotIdx).var_type_str;
        if (vt == "bool") {
            bool curB = mech_gvl_get_bool_slot(slotIdx) != 0;
            string rl = rhsRaw.toLower();
            bool targetB = !(rl == "false" || rl == "0" || rl == "off" || rl == "low");
            if (op == "!=") return curB != targetB;
            return curB == targetB;
        }
        if (vt == "str" || vt == "time") {
            auto pStr = mech_gvl_get_str_slot(slotIdx);
            string curS = pStr !is null ? fromStringz(pStr).idup.strip() : "";
            if (op == "!=") return curS != rhsRaw;
            if (op == ">=") return curS >= rhsRaw;
            if (op == "<=") return curS <= rhsRaw;
            if (op == ">") return curS > rhsRaw;
            if (op == "<") return curS < rhsRaw;
            return curS == rhsRaw;
        }

        double curVal = mech_gvl_get_float_slot(slotIdx);
        double rhsVal = 0.0;
        if (rhsRaw.toLower() == "true") rhsVal = 1.0;
        else if (rhsRaw.toLower() == "false") rhsVal = 0.0;
        else {
            try { rhsVal = to!double(rhsRaw); } catch (Exception) { return false; }
        }

        if (op == "==" || op == "=") return fabs(curVal - rhsVal) < 1e-6;
        if (op == "!=") return fabs(curVal - rhsVal) >= 1e-6;
        if (op == ">=") return curVal >= rhsVal;
        if (op == "<=") return curVal <= rhsVal;
        if (op == ">") return curVal > rhsVal;
        if (op == "<") return curVal < rhsVal;
        return false;
    } catch (Throwable) {
        return false;
    }
}

bool isStepCompleteForToken(ref ProcessStepRow step, ref ProcessToken tok, long nowMs) {
    long elapsed = nowMs >= tok.entered_step_ms ? (nowMs - tok.entered_step_ms) : 0;
    tok.elapsed_step_ms = elapsed;
    long minDwell = step.duration_ms > 0 ? step.duration_ms : 600;

    string mode = step.advance_mode.strip().toUpper();
    if (mode == "TIMER") {
        long targetMs = step.duration_ms > 0 ? step.duration_ms : 1000;
        return elapsed >= targetMs;
    }
    if (mode == "GLOBAL_COND") {
        string cond = step.condition_expr.strip();
        if (cond.length == 0) cond = step.rpc_command.strip();
        if (elapsed < minDwell) return false;
        return evaluateGlobalConditionExpr(cond);
    }
    // Default: "ACK"
    bool hasAck = tok.rpc_ack || arrayContainsStr(tok.acked_cols, step.column_id);
    return hasAck && (elapsed >= minDwell);
}

void refreshStationStatusesLocked(ref ProcessDef p) {
    for (size_t s = 0; s < p.stations.length; s++) {
        p.stations[s].status = "FREE";
        p.stations[s].active_token_id = "";
        p.stations[s].active_step_num = 0;
        p.stations[s].waiting_on_station = "";
        p.stations[s].status_detail = "FREE";
    }

    foreach (ref tok; p.tokens) {
        if (tok.current_row < 0 || tok.token_state == "COMPLETE" || tok.token_state == "QUEUED") continue;
        string[] lockedCols = tok.active_cols.length > 0 ? tok.active_cols : (tok.current_col.length > 0 ? [tok.current_col] : []);
        for (size_t s = 0; s < p.stations.length; s++) {
            string cid = p.stations[s].col_id;
            if (arrayContainsStr(lockedCols, cid)) {
                p.stations[s].active_token_id = tok.token_id;
                p.stations[s].active_step_num = tok.current_step_num;
                if (tok.token_state == "FAULT") {
                    p.stations[s].status = "FAULT";
                    p.stations[s].status_detail = format("FAULT • %s (%s)", tok.token_id, tok.fault_reason.length ? tok.fault_reason : "TIMEOUT");
                } else if (tok.token_state == "HOLDING") {
                    p.stations[s].status = "HOLDING";
                    string waitName = tok.waiting_on_station.length ? tok.waiting_on_station : "Downstream";
                    p.stations[s].waiting_on_station = waitName;
                    p.stations[s].status_detail = format("HOLDING • %s (Waiting on %s)", tok.token_id, waitName);
                } else {
                    p.stations[s].status = "BUSY";
                    if (lockedCols.length > 1 && arrayContainsStr(tok.completed_cols, cid)) {
                        p.stations[s].status_detail = format("SYNC WAIT • %s", tok.token_id);
                    } else {
                        p.stations[s].status_detail = format("BUSY • %s", tok.token_id);
                    }
                }
            }
        }
    }

    try {
        int activeCnt = 0;
        foreach (ref proc; g_processes) {
            activeCnt += cast(int)proc.tokens.length;
        }
        int slotIdx = getGlobalSlotIndex("active_units");
        if (slotIdx >= 0) {
            mech_gvl_set_int_slot(slotIdx, activeCnt);
        }
    } catch (Throwable) {}
}

void enterStepGroupLocked(ref ProcessDef p, ref ProcessToken tok, int groupIdx, long nowMs) {
    int[] stepNums = getDistinctStepNumsLocked(p);
    if (groupIdx < 0 || groupIdx >= cast(int)stepNums.length) return;
    int stepNum = stepNums[groupIdx];
    size_t[] cardIdxs = getCardIndicesForStepNumLocked(p, stepNum);
    if (cardIdxs.length == 0) return;

    tok.current_row = groupIdx;
    tok.current_step_num = stepNum;
    tok.active_cols = [];
    tok.completed_cols = [];
    tok.acked_cols = [];
    string[] stNames;
    foreach (cIdx; cardIdxs) {
        string cid = p.steps[cIdx].column_id;
        if (!arrayContainsStr(tok.active_cols, cid)) {
            tok.active_cols ~= cid;
            stNames ~= findStationNameLocked(p, cid);
        }
    }
    tok.current_col = tok.active_cols.length > 0 ? tok.active_cols[0] : p.steps[cardIdxs[0]].column_id;
    tok.current_station_name = stNames.length > 1
        ? format("%s (%d Contingent)", stNames.join(" + "), stNames.length)
        : (stNames.length == 1 ? stNames[0] : tok.current_col);
    tok.waiting_on_col = "";
    tok.waiting_on_station = "";
    tok.token_state = "ACTIVE";
    tok.entered_step_ms = nowMs;
    tok.elapsed_step_ms = 0;
    tok.rpc_dispatched = true;
    tok.rpc_ack = false;
    tok.fault_reason = "";

    foreach (cIdx; cardIdxs) {
        auto card = &p.steps[cIdx];
        TokenStepHistory h;
        h.step_num = card.step_num;
        h.col_id = card.column_id;
        h.station_name = findStationNameLocked(p, card.column_id);
        h.label = card.label.length ? card.label : card.rpc_command;
        h.entered_ms = nowMs;
        h.completed_ms = 0;
        h.duration_ms = 0;
        h.status = "ACTIVE";
        tok.step_history ~= h;

        tok.rpc_ack = false;
        executeStepActionNonBlocking(p, *card, tok);
        if (tok.rpc_ack && !arrayContainsStr(tok.acked_cols, card.column_id)) {
            tok.acked_cols ~= card.column_id;
        }
    }
    tok.rpc_ack = (tok.acked_cols.length >= cardIdxs.length);
}

alias enterStepLocked = enterStepGroupLocked;

void completeHistoryEntryForColLocked(ref ProcessToken tok, int stepNum, string colId, long nowMs, string finalStatus) {
    for (ptrdiff_t i = cast(ptrdiff_t)tok.step_history.length - 1; i >= 0; i--) {
        if (tok.step_history[i].step_num == stepNum && (colId.length == 0 || tok.step_history[i].col_id == colId)) {
            if (tok.step_history[i].status == "COMPLETE" && finalStatus == "COMPLETE") continue;
            tok.step_history[i].completed_ms = nowMs;
            tok.step_history[i].duration_ms = nowMs >= tok.step_history[i].entered_ms
                ? (nowMs - tok.step_history[i].entered_ms)
                : tok.elapsed_step_ms;
            tok.step_history[i].status = finalStatus;
            if (colId.length > 0) break;
        }
    }
}

void completeCurrentHistoryEntryLocked(ref ProcessToken tok, long nowMs, string finalStatus) {
    completeHistoryEntryForColLocked(tok, tok.current_step_num, "", nowMs, finalStatus);
}

void tickProcessDefLocked(ref ProcessDef p, long nowMs) {
    if (p.state != "RUNNING") {
        refreshStationStatusesLocked(p);
        return;
    }
    if (p.steps.length == 0 || p.stations.length == 0) return;

    int[] stepNums = getDistinctStepNumsLocked(p);
    if (stepNums.length == 0) return;

    bool anyChanged = false;

    // 1. Update elapsed timers on all in-flight tokens
    for (size_t i = 0; i < p.tokens.length; i++) {
        p.tokens[i].total_line_ms = nowMs >= p.tokens[i].started_ms ? (nowMs - p.tokens[i].started_ms) : 0;
        if (p.tokens[i].current_row >= 0) {
            p.tokens[i].elapsed_step_ms = nowMs >= p.tokens[i].entered_step_ms ? (nowMs - p.tokens[i].entered_step_ms) : 0;
            for (size_t hIdx = 0; hIdx < p.tokens[i].step_history.length; hIdx++) {
                if (p.tokens[i].step_history[hIdx].step_num == p.tokens[i].current_step_num &&
                    p.tokens[i].step_history[hIdx].status == "ACTIVE") {
                    p.tokens[i].step_history[hIdx].duration_ms = p.tokens[i].elapsed_step_ms;
                }
            }
        }
    }

    // 2. Process tokens in downstream-first order (highest current_row first, then oldest token first)
    // so downstream stations release their column mutex before upstream HOLDING tokens check availability.
    size_t[] order;
    for (size_t i = 0; i < p.tokens.length; i++) order ~= i;
    for (size_t i = 0; i < order.length; i++) {
        for (size_t j = i + 1; j < order.length; j++) {
            auto a = &p.tokens[order[i]];
            auto b = &p.tokens[order[j]];
            if (b.current_row > a.current_row || (b.current_row == a.current_row && b.started_ms < a.started_ms)) {
                size_t tmp = order[i];
                order[i] = order[j];
                order[j] = tmp;
            }
        }
    }

    for (size_t oi = 0; oi < order.length; oi++) {
        size_t idx = order[oi];
        if (idx >= p.tokens.length) continue;
        auto tok = &p.tokens[idx];

        if (tok.token_state == "COMPLETE" || tok.token_state == "FAULT") continue;

        // If token is in the staging queue waiting for Step 1's columns to become FREE:
        if (tok.current_row < 0) {
            int firstStepNum = stepNums[0];
            string busyCol;
            if (areStepColumnsFreeLocked(p, firstStepNum, cast(ptrdiff_t)idx, busyCol)) {
                enterStepGroupLocked(p, *tok, 0, nowMs);
                anyChanged = true;
            } else {
                tok.token_state = "QUEUED";
                tok.waiting_on_col = busyCol;
                tok.waiting_on_station = findStationNameLocked(p, busyCol);
            }
            continue;
        }

        // Resolve current step group index
        int groupIdx = tok.current_row;
        for (size_t g = 0; g < stepNums.length; g++) {
            if (stepNums[g] == tok.current_step_num) {
                groupIdx = cast(int)g;
                break;
            }
        }
        if (groupIdx < 0 || groupIdx >= cast(int)stepNums.length) continue;
        tok.current_row = groupIdx;
        int curStepNum = stepNums[groupIdx];
        size_t[] cardIdxs = getCardIndicesForStepNumLocked(p, curStepNum);
        if (cardIdxs.length == 0) continue;

        // Evaluate contingent cards in curStepNum (AND-join across all cards in this step_num)
        // First pass: mark any cards that have completed in this tick
        foreach (cIdx; cardIdxs) {
            auto card = &p.steps[cIdx];
            if (arrayContainsStr(tok.completed_cols, card.column_id)) continue;
            if (isStepCompleteForToken(*card, *tok, nowMs)) {
                tok.completed_cols ~= card.column_id;
                completeHistoryEntryForColLocked(*tok, curStepNum, card.column_id, nowMs, "COMPLETE");
                anyChanged = true;
            }
        }
        // Second pass: check if any incomplete contingent card has timed out
        bool faulted = false;
        foreach (cIdx; cardIdxs) {
            auto card = &p.steps[cIdx];
            if (arrayContainsStr(tok.completed_cols, card.column_id)) continue;
            if (card.timeout_ms > 0 && tok.elapsed_step_ms >= card.timeout_ms) {
                tok.token_state = "FAULT";
                tok.fault_reason = format("Step %d [%s] timeout (%d ms)", card.step_num, card.column_id, card.timeout_ms);
                completeHistoryEntryForColLocked(*tok, curStepNum, card.column_id, nowMs, "FAULT");
                // Release already-completed sibling stations in a multi-column contingent step so healthy columns return to FREE
                if (tok.completed_cols.length > 0 && tok.active_cols.length > 1) {
                    string[] remainingFaultCols;
                    foreach (ac; tok.active_cols) {
                        if (!arrayContainsStr(tok.completed_cols, ac)) {
                            remainingFaultCols ~= ac;
                        }
                    }
                    if (remainingFaultCols.length > 0) {
                        tok.active_cols = remainingFaultCols;
                        tok.current_col = remainingFaultCols[0];
                        tok.current_station_name = findStationNameLocked(p, remainingFaultCols[0]);
                    }
                }
                logProcessEventToMariaDb(p, *tok, "STEP_FAULT", card.step_num, card.column_id, findStationNameLocked(p, card.column_id), tok.elapsed_step_ms);
                anyChanged = true;
                faulted = true;
                break;
            }
        }
        if (faulted) continue;

        // AND-Join: wait until ALL contingent cards in curStepNum have completed
        if (tok.completed_cols.length < cardIdxs.length) {
            continue;
        }

        // All contingent cards in curStepNum are complete! Check if this was the final row in the sequence
        int nextGroupIdx = groupIdx + 1;
        if (nextGroupIdx >= cast(int)stepNums.length) {
            long stepDur = tok.elapsed_step_ms;
            completeCurrentHistoryEntryLocked(*tok, nowMs, "COMPLETE");
            tok.token_state = "COMPLETE";
            tok.completed_ms = nowMs;
            tok.total_line_ms = nowMs >= tok.started_ms ? (nowMs - tok.started_ms) : stepDur;
            foreach (cIdx; cardIdxs) {
                auto card = &p.steps[cIdx];
                logProcessEventToMariaDb(p, *tok, "STEP_COMPLETE", card.step_num, card.column_id, findStationNameLocked(p, card.column_id), stepDur);
            }
            logProcessEventToMariaDb(p, *tok, "LINE_COMPLETE", curStepNum, tok.current_col, tok.current_station_name, tok.total_line_ms);
            anyChanged = true;
            continue;
        }

        // Check if ALL required columns of nextStepNum are FREE (ignoring columns already held by this token)
        int nextStepNum = stepNums[nextGroupIdx];
        string busyCol;
        if (areStepColumnsFreeLocked(p, nextStepNum, cast(ptrdiff_t)idx, busyCol)) {
            long stepDur = tok.elapsed_step_ms;
            completeCurrentHistoryEntryLocked(*tok, nowMs, "COMPLETE");
            foreach (cIdx; cardIdxs) {
                auto card = &p.steps[cIdx];
                logProcessEventToMariaDb(p, *tok, "STEP_COMPLETE", card.step_num, card.column_id, findStationNameLocked(p, card.column_id), stepDur);
            }
            enterStepGroupLocked(p, *tok, nextGroupIdx, nowMs);
            anyChanged = true;
        } else {
            // At least one target column in nextStepNum is BUSY -> enter HOLDING (amber) on all current active_cols
            if (tok.token_state != "HOLDING" || tok.waiting_on_col != busyCol) {
                tok.token_state = "HOLDING";
                tok.waiting_on_col = busyCol;
                tok.waiting_on_station = findStationNameLocked(p, busyCol);
                for (size_t hIdx = 0; hIdx < tok.step_history.length; hIdx++) {
                    if (tok.step_history[hIdx].step_num == curStepNum) {
                        tok.step_history[hIdx].status = "HOLDING";
                    }
                }
                anyChanged = true;
            }
        }
    }

    // 3. Move completed tokens to completed_tokens history (keep last 25), and bound active/fault/queued tokens <= 256 (F-28)
    ProcessToken[] stillActive;
    foreach (tok; p.tokens) {
        if (tok.token_state == "COMPLETE") {
            p.completed_tokens = tok ~ p.completed_tokens;
            if (p.completed_tokens.length > 25) {
                p.completed_tokens = p.completed_tokens[0 .. 25];
            }
            anyChanged = true;
        } else {
            stillActive ~= tok;
        }
    }
    while (stillActive.length > MAX_PROCESS_TOKENS) {
        ptrdiff_t evictIdx = -1;
        for (size_t i = 0; i < stillActive.length; i++) {
            if (stillActive[i].token_state == "FAULT") { evictIdx = cast(ptrdiff_t)i; break; }
        }
        if (evictIdx < 0) {
            for (size_t i = 0; i < stillActive.length; i++) {
                if (stillActive[i].token_state == "QUEUED") { evictIdx = cast(ptrdiff_t)i; break; }
            }
        }
        if (evictIdx < 0) break;
        auto evicted = stillActive[evictIdx];
        p.completed_tokens = evicted ~ p.completed_tokens;
        if (p.completed_tokens.length > 25) p.completed_tokens = p.completed_tokens[0 .. 25];
        stillActive = stillActive[0 .. evictIdx] ~ stillActive[evictIdx + 1 .. $];
        anyChanged = true;
    }
    p.tokens = stillActive;

    refreshStationStatusesLocked(p);
    if (anyChanged) {
        syncProcessPipelineDataFrame(p);
        p.updated_at = nowTimeStr();
    }
}

void initProcessMapper() {
    ensureProcessMapperMutex();
    synchronized (g_proc_mutex) {
        for (size_t i = 0; i < g_processes.length; i++) {
            sortProcessStepsLocked(g_processes[i]);
            refreshStationStatusesLocked(g_processes[i]);
            ensurePipelineDataFrameForProcess(g_processes[i]);
            syncProcessPipelineDataFrame(g_processes[i]);
        }
    }
}

ProcessDef loadDemoProcessTemplate(string templateId = "multi_stage_orchestrator") {
    ensureProcessMapperMutex();
    string tid = templateId.strip().toLower();
    ProcessDef demoProc;
    if (tid == "thermal_zone_purge") {
        demoProc = buildDefaultThermalZonePurgeProcess();
        try {
            if (getGlobalSlotIndex("THERMAL.batches_completed") < 0) {
                registerOrUpdateGlobal("batches_completed", "int", "0", 1, "Total Batches Completed in Thermal Zone Purge Process", nowTimeStr(), "0", 0, true, true, "THERMAL");
            }
        } catch (Exception) {}
    } else {
        demoProc = buildDefaultMultiStageOrchestrator();
        try {
            if (getGlobalSlotIndex("PROCESS.stage_gate_ready") < 0) {
                registerOrUpdateGlobal("stage_gate_ready", "bool", "true", 1, "Multi-Stage Orchestrator Gate Interlock Ready", nowTimeStr(), "true", 0, true, true, "PROCESS");
            }
            if (getGlobalSlotIndex("PROCESS.units_completed") < 0) {
                registerOrUpdateGlobal("units_completed", "int", "0", 1, "Total Units Completed Across Multi-Stage Process", nowTimeStr(), "0", 0, true, true, "PROCESS");
            }
            if (getGlobalSlotIndex("PROCESS.active_units") < 0) {
                registerOrUpdateGlobal("active_units", "int", "0", 0, "Active Units Currently in Flight", nowTimeStr(), "0", 0, true, true, "PROCESS");
            }
        } catch (Exception) {}
    }
    synchronized (g_proc_mutex) {
        sortProcessStepsLocked(demoProc);
        refreshStationStatusesLocked(demoProc);
        ensurePipelineDataFrameForProcess(demoProc);
        syncProcessPipelineDataFrame(demoProc);
        bool replaced = false;
        for (size_t i = 0; i < g_processes.length; i++) {
            if (g_processes[i].process_id == demoProc.process_id) {
                g_processes[i] = demoProc;
                replaced = true;
                break;
            }
        }
        if (!replaced) g_processes ~= demoProc;
    }
    persistProcessDefToSqlite(demoProc);
    return demoProc;
}

void startProcessMapperThread() {
    ensureProcessMapperMutex();
    if (g_proc_thread_started) return;
    g_proc_thread_started = true;
    auto t = new Thread({
        while (true) {
            try {
                long nowMs = nowMonotonicMs();
                synchronized (g_proc_mutex) {
                    for (size_t i = 0; i < g_processes.length; i++) {
                        tickProcessDefLocked(g_processes[i], nowMs);
                    }
                }
            } catch (Throwable) {}
            try { Thread.sleep(dur!"msecs"(50)); } catch (Throwable) {}
        }
    });
    t.isDaemon = true;
    t.start();
}

// =========================================================================
// PUBLIC API & SDK OPERATIONS
// =========================================================================

bool spawnProcessToken(string processId, string requestedTokenId, bool queueIfFirstBusy, out string spawnedIdOut, out string stateOut, out string errMsg) nothrow {
    ensureProcessMapperMutex();
    spawnedIdOut = "";
    stateOut = "";
    errMsg = "";
    try {
        string pid = processId.strip();
        if (pid.length == 0) pid = "multi_stage_orchestrator";
        long nowMs = nowMonotonicMs();

        synchronized (g_proc_mutex) {
            ptrdiff_t pIdx = -1;
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower()) {
                    pIdx = cast(ptrdiff_t)i;
                    break;
                }
            }
            if (pIdx < 0 && g_processes.length > 0 && (pid == "multi_stage_orchestrator" || pid == "door_wrapper_line")) {
                pIdx = 0;
            }
            if (pIdx < 0) {
                errMsg = "Process '" ~ pid ~ "' not found";
                return false;
            }

            auto p = &g_processes[pIdx];
            sortProcessStepsLocked(*p);
            int[] stepNums = getDistinctStepNumsLocked(*p);
            if (stepNums.length == 0) {
                errMsg = "Process '" ~ p.process_id ~ "' has no sequence steps";
                return false;
            }

            string tid = requestedTokenId.strip();
            bool hasTrailingDigits = false;
            if (tid.length > 0) {
                char lastCh = tid[$ - 1];
                hasTrailingDigits = (lastCh >= '0' && lastCh <= '9');
            }
            if (tid.length == 0) {
                string pfx = p.token_prefix.strip();
                if (pfx.length == 0) pfx = "UNIT_";
                if (!pfx.endsWith("_") && !pfx.endsWith("-")) pfx ~= "_";
                tid = format("%s%d", pfx, p.next_token_seq++);
            } else if (tid.endsWith("_") || tid.endsWith("-") || !hasTrailingDigits) {
                string pfx = tid;
                if (!pfx.endsWith("_") && !pfx.endsWith("-")) pfx ~= "_";
                tid = format("%s%d", pfx, p.next_token_seq++);
            } else {
                // Ensure unique token_id if already in flight
                foreach (ref existing; p.tokens) {
                    if (existing.token_id.toLower() == tid.toLower()) {
                        tid = format("%s_%d", tid, p.next_token_seq++);
                        break;
                    }
                }
            }

            int firstStepNum = stepNums[0];
            string busyCol;
            bool firstFree = areStepColumnsFreeLocked(*p, firstStepNum, -1, busyCol);

            if (!firstFree && !queueIfFirstBusy) {
                errMsg = format("First station '%s' is currently occupied", findStationNameLocked(*p, busyCol));
                return false;
            }

            while (p.tokens.length >= MAX_PROCESS_TOKENS) {
                ptrdiff_t faultIdx = -1;
                for (size_t i = 0; i < p.tokens.length; i++) {
                    if (p.tokens[i].token_state == "FAULT") { faultIdx = cast(ptrdiff_t)i; break; }
                }
                if (faultIdx >= 0) {
                    auto evicted = p.tokens[faultIdx];
                    p.completed_tokens = evicted ~ p.completed_tokens;
                    if (p.completed_tokens.length > 25) p.completed_tokens = p.completed_tokens[0 .. 25];
                    p.tokens = p.tokens[0 .. faultIdx] ~ p.tokens[faultIdx + 1 .. $];
                } else {
                    errMsg = format("Process '%s' token queue is at capacity (%d)", p.process_id, MAX_PROCESS_TOKENS);
                    return false;
                }
            }

            // Ensure process is RUNNING when spawning from UI if it was STOPPED
            if (p.state == "STOPPED") {
                p.state = "RUNNING";
            }

            ProcessToken tok;
            tok.token_id = tid;
            tok.started_ms = nowMs;
            tok.entered_step_ms = nowMs;

            if (firstFree) {
                enterStepGroupLocked(*p, tok, 0, nowMs);
            } else {
                tok.current_row = -1;
                tok.current_step_num = firstStepNum;
                tok.current_col = "STAGING_QUEUE";
                tok.current_station_name = "Infeed Staging Queue";
                tok.waiting_on_col = busyCol;
                tok.waiting_on_station = findStationNameLocked(*p, busyCol);
                tok.token_state = "QUEUED";
                tok.last_rpc_result = "Queued for " ~ tok.waiting_on_station;
            }

            p.tokens ~= tok;
            spawnedIdOut = tok.token_id;
            stateOut = tok.token_state;
            refreshStationStatusesLocked(*p);
            syncProcessPipelineDataFrame(*p);
            logProcessEventToMariaDb(*p, tok, "TOKEN_SPAWN", tok.current_step_num, tok.current_col, tok.current_station_name, 0);
            p.updated_at = nowTimeStr();
            return true;
        }
    } catch (Throwable) {
        errMsg = "Failed to spawn token";
        return false;
    }
}

bool isProcessStationFree(string processId, string colOrStationName) nothrow {
    ensureProcessMapperMutex();
    try {
        string pid = processId.strip();
        string q = colOrStationName.strip().toLower();
        synchronized (g_proc_mutex) {
            foreach (ref p; g_processes) {
                if (p.process_id.toLower() == pid.toLower() || (g_processes.length == 1 && (pid == "multi_stage_orchestrator" || pid == "door_wrapper_line"))) {
                    foreach (ref st; p.stations) {
                        if (st.col_id.toLower() == q || st.name.toLower() == q || st.device_id.toLower() == q) {
                            return !isColumnOccupiedLocked(p, st.col_id, -1);
                        }
                    }
                    return !isColumnOccupiedLocked(p, colOrStationName.strip(), -1);
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

int getProcessActiveTokenCount(string processId) nothrow {
    ensureProcessMapperMutex();
    try {
        string pid = processId.strip();
        synchronized (g_proc_mutex) {
            foreach (ref p; g_processes) {
                if (p.process_id.toLower() == pid.toLower() || (g_processes.length == 1 && (pid == "multi_stage_orchestrator" || pid == "door_wrapper_line"))) {
                    return cast(int)p.tokens.length;
                }
            }
        }
    } catch (Throwable) {}
    return 0;
}

bool controlProcessState(string processId, string action) nothrow {
    ensureProcessMapperMutex();
    try {
        string pid = processId.strip();
        string act = action.strip().toUpper();
        long nowMs = nowMonotonicMs();
        synchronized (g_proc_mutex) {
            for (size_t i = 0; i < g_processes.length; i++) {
                if (g_processes[i].process_id.toLower() == pid.toLower() || (g_processes.length == 1 && (pid == "multi_stage_orchestrator" || pid == "door_wrapper_line"))) {
                    auto p = &g_processes[i];
                    if (act == "START" || act == "RESUME" || act == "RUN" || act == "RUNNING") {
                        p.state = "RUNNING";
                        // Clear any faulted tokens back to active timer start on resume
                        for (size_t t = 0; t < p.tokens.length; t++) {
                            if (p.tokens[t].token_state == "FAULT") {
                                p.tokens[t].token_state = "ACTIVE";
                                p.tokens[t].entered_step_ms = nowMs;
                                p.tokens[t].fault_reason = "";
                            }
                        }
                    } else if (act == "PAUSE" || act == "PAUSED") {
                        p.state = "PAUSED";
                    } else if (act == "RESET" || act == "STOP" || act == "CLEAR") {
                        p.tokens = [];
                        if (act == "STOP") p.state = "STOPPED";
                        else p.state = "RUNNING";
                    }
                    refreshStationStatusesLocked(*p);
                    syncProcessPipelineDataFrame(*p);
                    p.updated_at = nowTimeStr();
                    p.dirty = true;
                    return true;
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

// =========================================================================
// EXTERN(C) SDK ENTRY POINTS FOR mech_sdk.d (proc.*)
// =========================================================================

export extern(C) int mech_proc_spawn(const(char)* processIdPtr, const(char)* tokenIdPtr) nothrow {
    if (processIdPtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string pid = fromStringz(processIdPtr).idup;
        string tid = tokenIdPtr !is null ? fromStringz(tokenIdPtr).idup : "";
        string spawnedId, stateOut, errMsg;
        return spawnProcessToken(pid, tid, true, spawnedId, stateOut, errMsg) ? 1 : 0;
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) int mech_proc_is_station_free(const(char)* processIdPtr, const(char)* colIdPtr) nothrow {
    if (processIdPtr is null || colIdPtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string pid = fromStringz(processIdPtr).idup;
        string cid = fromStringz(colIdPtr).idup;
        return isProcessStationFree(pid, cid) ? 1 : 0;
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) int mech_proc_active_count(const(char)* processIdPtr) nothrow {
    if (processIdPtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string pid = fromStringz(processIdPtr).idup;
        return getProcessActiveTokenCount(pid);
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) void mech_proc_pause(const(char)* processIdPtr) nothrow {
    if (processIdPtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        controlProcessState(fromStringz(processIdPtr).idup, "PAUSE");
    } catch (Throwable) {}
}

export extern(C) void mech_proc_resume(const(char)* processIdPtr) nothrow {
    if (processIdPtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        controlProcessState(fromStringz(processIdPtr).idup, "RESUME");
    } catch (Throwable) {}
}

export extern(C) void mech_proc_reset(const(char)* processIdPtr) nothrow {
    if (processIdPtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        controlProcessState(fromStringz(processIdPtr).idup, "RESET");
    } catch (Throwable) {}
}

// =========================================================================
// JSON SERIALIZATION & SQLITE PERSISTENCE
// =========================================================================

JSONValue buildProcessTokenJson(const ref ProcessToken tok) {
    JSONValue tj = parseJSON("{}");
    tj["token_id"] = JSONValue(tok.token_id);
    tj["current_row"] = JSONValue(tok.current_row);
    tj["current_step_num"] = JSONValue(tok.current_step_num);
    tj["current_col"] = JSONValue(tok.current_col);
    tj["current_col_id"] = JSONValue(tok.current_col);
    tj["current_station_name"] = JSONValue(tok.current_station_name);
    JSONValue[] actCols;
    foreach (c; tok.active_cols) actCols ~= JSONValue(c);
    if (actCols.length == 0 && tok.current_col.length > 0 && tok.current_row >= 0) {
        actCols ~= JSONValue(tok.current_col);
    }
    tj["active_cols"] = JSONValue(actCols);
    JSONValue[] compCols;
    foreach (c; tok.completed_cols) compCols ~= JSONValue(c);
    tj["completed_cols"] = JSONValue(compCols);
    JSONValue[] ackCols;
    foreach (c; tok.acked_cols) ackCols ~= JSONValue(c);
    tj["acked_cols"] = JSONValue(ackCols);
    tj["waiting_on_col"] = JSONValue(tok.waiting_on_col);
    tj["waiting_on_station"] = JSONValue(tok.waiting_on_station);
    tj["token_state"] = JSONValue(tok.token_state);
    tj["state"] = JSONValue(tok.token_state);
    tj["entered_step_ms"] = JSONValue(tok.entered_step_ms);
    tj["started_ms"] = JSONValue(tok.started_ms);
    tj["completed_ms"] = JSONValue(tok.completed_ms);
    tj["elapsed_step_ms"] = JSONValue(tok.elapsed_step_ms);
    tj["total_line_ms"] = JSONValue(tok.total_line_ms);
    tj["rpc_ack"] = JSONValue(tok.rpc_ack);
    tj["last_rpc_result"] = JSONValue(tok.last_rpc_result);
    tj["fault_reason"] = JSONValue(tok.fault_reason);

    JSONValue[] histArr;
    foreach (ref h; tok.step_history) {
        JSONValue hj = parseJSON("{}");
        hj["step_num"] = JSONValue(h.step_num);
        hj["col_id"] = JSONValue(h.col_id);
        hj["station_name"] = JSONValue(h.station_name);
        hj["label"] = JSONValue(h.label);
        hj["title"] = JSONValue(h.label);
        hj["entered_ms"] = JSONValue(h.entered_ms);
        hj["completed_ms"] = JSONValue(h.completed_ms);
        hj["duration_ms"] = JSONValue(h.duration_ms);
        hj["status"] = JSONValue(h.status);
        histArr ~= hj;
    }
    tj["step_history"] = JSONValue(histArr);
    tj["history"] = JSONValue(histArr);
    return tj;
}

JSONValue buildProcessDefJson(ref ProcessDef p) {
    JSONValue pj = parseJSON("{}");
    pj["process_id"] = JSONValue(p.process_id);
    pj["title"] = JSONValue(p.title);
    pj["family"] = JSONValue(p.family);
    pj["token_prefix"] = JSONValue(p.token_prefix.length ? p.token_prefix : "UNIT_");
    pj["state"] = JSONValue(p.state);
    pj["mariadb_conn_id"] = JSONValue(p.mariadb_conn_id);
    pj["mariadb_table"] = JSONValue(p.mariadb_table);
    pj["pipeline_df"] = JSONValue(p.process_id ~ "_pipeline");
    pj["next_token_seq"] = JSONValue(p.next_token_seq);
    pj["updated_at"] = JSONValue(p.updated_at);

    JSONValue[] stArr;
    foreach (ref st; p.stations) {
        JSONValue sj = parseJSON("{}");
        sj["col_id"] = JSONValue(st.col_id);
        sj["device_id"] = JSONValue(st.device_id);
        sj["name"] = JSONValue(st.name);
        sj["ip_address"] = JSONValue(st.ip_address);
        sj["icon_type"] = JSONValue(st.icon_type);
        sj["status"] = JSONValue(st.status);
        sj["active_token_id"] = JSONValue(st.active_token_id);
        sj["active_step_num"] = JSONValue(st.active_step_num);
        sj["waiting_on_station"] = JSONValue(st.waiting_on_station);
        sj["status_detail"] = JSONValue(st.status_detail);
        stArr ~= sj;
    }
    pj["stations"] = JSONValue(stArr);
    pj["columns"] = JSONValue(stArr);

    JSONValue[] stepArr;
    foreach (ref r; p.steps) {
        JSONValue rj = parseJSON("{}");
        rj["row_id"] = JSONValue(r.row_id);
        rj["step_num"] = JSONValue(r.step_num);
        rj["column_id"] = JSONValue(r.column_id);
        rj["label"] = JSONValue(r.label);
        rj["title"] = JSONValue(r.label);
        rj["rpc_command"] = JSONValue(r.rpc_command);
        rj["advance_mode"] = JSONValue(r.advance_mode);
        rj["condition_expr"] = JSONValue(r.condition_expr);
        rj["duration_ms"] = JSONValue(r.duration_ms);
        rj["timeout_ms"] = JSONValue(r.timeout_ms);
        stepArr ~= rj;
    }
    pj["steps"] = JSONValue(stepArr);
    pj["rows"] = JSONValue(stepArr);

    int[] stepNums = getDistinctStepNumsLocked(p);
    JSONValue[] groupArr;
    foreach (gIdx, sNum; stepNums) {
        size_t[] cIdxs = getCardIndicesForStepNumLocked(p, sNum);
        JSONValue gj = parseJSON("{}");
        gj["step_num"] = JSONValue(sNum);
        gj["group_index"] = JSONValue(cast(long)gIdx);
        gj["is_contingent"] = JSONValue(cIdxs.length > 1);
        JSONValue[] gCols;
        JSONValue[] gCards;
        foreach (ci; cIdxs) {
            auto r = &p.steps[ci];
            gCols ~= JSONValue(r.column_id);
            JSONValue rj = parseJSON("{}");
            rj["row_id"] = JSONValue(r.row_id);
            rj["step_num"] = JSONValue(r.step_num);
            rj["column_id"] = JSONValue(r.column_id);
            rj["label"] = JSONValue(r.label);
            rj["title"] = JSONValue(r.label);
            rj["rpc_command"] = JSONValue(r.rpc_command);
            rj["advance_mode"] = JSONValue(r.advance_mode);
            rj["condition_expr"] = JSONValue(r.condition_expr);
            rj["duration_ms"] = JSONValue(r.duration_ms);
            rj["timeout_ms"] = JSONValue(r.timeout_ms);
            gCards ~= rj;
        }
        gj["columns"] = JSONValue(gCols);
        gj["cards"] = JSONValue(gCards);
        groupArr ~= gj;
    }
    pj["step_groups"] = JSONValue(groupArr);

    JSONValue[] tokArr;
    foreach (ref tok; p.tokens) {
        tokArr ~= buildProcessTokenJson(tok);
    }
    pj["tokens"] = JSONValue(tokArr);
    pj["active_tokens"] = JSONValue(tokArr);

    JSONValue[] compArr;
    foreach (ref ctok; p.completed_tokens) {
        compArr ~= buildProcessTokenJson(ctok);
    }
    pj["completed_tokens"] = JSONValue(compArr);
    pj["active_count"] = JSONValue(cast(long)p.tokens.length);
    pj["completed_count"] = JSONValue(cast(long)p.completed_tokens.length);
    return pj;
}

JSONValue buildProcessesArrayJson() {
    ensureProcessMapperMutex();
    JSONValue[] arr;
    synchronized (g_proc_mutex) {
        foreach (ref p; g_processes) {
            arr ~= buildProcessDefJson(p);
        }
    }
    return JSONValue(arr);
}

ProcessDef parseProcessDefFromJson(JSONValue j) {
    ProcessDef p;
    if (j.type != JSONType.object) return buildDefaultMultiStageOrchestrator();
    if ("process_id" in j && j["process_id"].type == JSONType.string) p.process_id = j["process_id"].str.strip();
    if (p.process_id.length == 0) p.process_id = "multi_stage_orchestrator";
    if ("title" in j && j["title"].type == JSONType.string) p.title = j["title"].str.strip();
    if (p.title.length == 0) p.title = p.process_id;
    if ("family" in j && j["family"].type == JSONType.string) p.family = j["family"].str.strip().toUpper();
    if (p.family.length == 0) p.family = "PROCESS";
    if ("token_prefix" in j && j["token_prefix"].type == JSONType.string) p.token_prefix = j["token_prefix"].str.strip().toUpper();
    if (p.token_prefix.length == 0) p.token_prefix = "UNIT_";
    if ("state" in j && j["state"].type == JSONType.string) p.state = j["state"].str.strip().toUpper();
    if (p.state != "RUNNING" && p.state != "PAUSED" && p.state != "STOPPED") p.state = "RUNNING";
    if ("mariadb_conn_id" in j && j["mariadb_conn_id"].type == JSONType.string) p.mariadb_conn_id = j["mariadb_conn_id"].str.strip();
    if ("mariadb_table" in j && j["mariadb_table"].type == JSONType.string) p.mariadb_table = j["mariadb_table"].str.strip();
    if (p.mariadb_table.length == 0) p.mariadb_table = p.process_id ~ "_trace";
    p.updated_at = nowTimeStr();

    string stKey = ("stations" in j && j["stations"].type == JSONType.array) ? "stations" : (("columns" in j && j["columns"].type == JSONType.array) ? "columns" : "");
    if (stKey.length > 0) {
        foreach (idx, sj; j[stKey].array) {
            if (sj.type != JSONType.object) continue;
            ProcessStation st;
            if ("col_id" in sj && sj["col_id"].type == JSONType.string) st.col_id = sj["col_id"].str.strip();
            if (st.col_id.length == 0) st.col_id = format("col_%d", idx + 1);
            if ("device_id" in sj && sj["device_id"].type == JSONType.string) st.device_id = sj["device_id"].str.strip();
            if ("name" in sj && sj["name"].type == JSONType.string) st.name = sj["name"].str.strip();
            if (st.name.length == 0) st.name = st.col_id;
            if ("ip_address" in sj && sj["ip_address"].type == JSONType.string) st.ip_address = sj["ip_address"].str.strip();
            if (st.ip_address.length == 0) st.ip_address = "127.0.0.1";
            if ("icon_type" in sj && sj["icon_type"].type == JSONType.string) st.icon_type = sj["icon_type"].str.strip().toLower();
            if (st.icon_type.length == 0) st.icon_type = "plc";
            p.stations ~= st;
        }
    }

    string stepKey = ("steps" in j && j["steps"].type == JSONType.array) ? "steps" : (("rows" in j && j["rows"].type == JSONType.array) ? "rows" : "");
    if (stepKey.length > 0) {
        foreach (idx, rj; j[stepKey].array) {
            if (rj.type != JSONType.object) continue;
            ProcessStepRow r;
            if ("step_num" in rj) {
                if (rj["step_num"].type == JSONType.integer) r.step_num = cast(int)rj["step_num"].integer;
                else if (rj["step_num"].type == JSONType.string) {
                    try { r.step_num = to!int(rj["step_num"].str.strip()); } catch (Exception) { r.step_num = cast(int)((idx + 1) * 10); }
                }
            } else {
                r.step_num = cast(int)((idx + 1) * 10);
            }
            if ("row_id" in rj && rj["row_id"].type == JSONType.string) r.row_id = rj["row_id"].str.strip();
            if (r.row_id.length == 0) r.row_id = format("step_%d", r.step_num);
            if ("column_id" in rj && rj["column_id"].type == JSONType.string) r.column_id = rj["column_id"].str.strip();
            if (r.column_id.length == 0 && p.stations.length > 0) r.column_id = p.stations[0].col_id;
            if ("label" in rj && rj["label"].type == JSONType.string) r.label = rj["label"].str.strip();
            if (r.label.length == 0 && "title" in rj && rj["title"].type == JSONType.string) r.label = rj["title"].str.strip();
            if ("rpc_command" in rj && rj["rpc_command"].type == JSONType.string) r.rpc_command = rj["rpc_command"].str.strip();
            if ("advance_mode" in rj && rj["advance_mode"].type == JSONType.string) r.advance_mode = rj["advance_mode"].str.strip().toUpper();
            if (r.advance_mode != "ACK" && r.advance_mode != "TIMER" && r.advance_mode != "GLOBAL_COND") r.advance_mode = "ACK";
            if ("condition_expr" in rj && rj["condition_expr"].type == JSONType.string) r.condition_expr = rj["condition_expr"].str.strip();
            if ("duration_ms" in rj) {
                if (rj["duration_ms"].type == JSONType.integer) r.duration_ms = rj["duration_ms"].integer;
                else if (rj["duration_ms"].type == JSONType.string) {
                    try { r.duration_ms = to!long(rj["duration_ms"].str.strip()); } catch (Exception) { r.duration_ms = 1000; }
                }
            }
            if ("timeout_ms" in rj) {
                if (rj["timeout_ms"].type == JSONType.integer) r.timeout_ms = rj["timeout_ms"].integer;
                else if (rj["timeout_ms"].type == JSONType.string) {
                    try { r.timeout_ms = to!long(rj["timeout_ms"].str.strip()); } catch (Exception) { r.timeout_ms = 10000; }
                }
            }
            p.steps ~= r;
        }
    }

    sortProcessStepsLocked(p);
    return p;
}

void persistProcessDefOnConn(sqlite3* dbConn, ref ProcessDef p) {
    if (dbConn is null) return;
    try {
        sqlite3_exec(dbConn, "ALTER TABLE sys_processes ADD COLUMN token_prefix TEXT DEFAULT 'UNIT_';", null, null, null);
        JSONValue pj = buildProcessDefJson(p);
        string stationsJson = pj["stations"].toString();
        string stepsJson = pj["steps"].toString();
        string pfx = p.token_prefix.strip().length ? p.token_prefix.strip() : "UNIT_";

        sqlite3_stmt* stmt = null;
        string sql = "INSERT OR REPLACE INTO sys_processes (process_id, title, family, state, mariadb_conn_id, mariadb_table, stations_json, steps_json, updated_at, token_prefix) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);";
        if (sqlite3_prepare_v2(dbConn, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, p.process_id.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 2, p.title.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 3, p.family.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 4, p.state.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 5, p.mariadb_conn_id.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 6, p.mariadb_table.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 7, stationsJson.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 8, stepsJson.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 9, p.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 10, pfx.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(stmt);
            sqlite3_finalize(stmt);
        }
    } catch (Exception) {}
}

void persistProcessDefToSqlite(ref ProcessDef p) {
    try {
        synchronized (g_db_mutex) {
            if (g_db is null) return;
            persistProcessDefOnConn(g_db, p);
        }
    } catch (Exception) {}
}

void hydrateProcessesFromSqlite(sqlite3* dbConn) {
    ensureProcessMapperMutex();
    if (dbConn is null) {
        initProcessMapper();
        return;
    }

    sqlite3_exec(dbConn, "ALTER TABLE sys_processes ADD COLUMN token_prefix TEXT DEFAULT 'UNIT_';", null, null, null);

    ProcessDef[] loaded;
    sqlite3_stmt* stmt = null;
    string sql = "SELECT process_id, title, family, state, mariadb_conn_id, mariadb_table, stations_json, steps_json, updated_at, token_prefix FROM sys_processes ORDER BY process_id ASC;";
    if (sqlite3_prepare_v2(dbConn, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            try {
                JSONValue j = parseJSON("{}");
                j["process_id"] = JSONValue(colText(stmt, 0));
                j["title"] = JSONValue(colText(stmt, 1));
                j["family"] = JSONValue(colText(stmt, 2));
                j["state"] = JSONValue(colText(stmt, 3));
                j["mariadb_conn_id"] = JSONValue(colText(stmt, 4));
                j["mariadb_table"] = JSONValue(colText(stmt, 5));
                string stStr = colText(stmt, 6);
                string spStr = colText(stmt, 7);
                string pfxStr = colText(stmt, 9);
                if (pfxStr.length > 0) j["token_prefix"] = JSONValue(pfxStr);
                try { j["stations"] = parseJSON(stStr.length ? stStr : "[]"); } catch (Exception) { j["stations"] = parseJSON("[]"); }
                try { j["steps"] = parseJSON(spStr.length ? spStr : "[]"); } catch (Exception) { j["steps"] = parseJSON("[]"); }
                ProcessDef pd = parseProcessDefFromJson(j);
                pd.updated_at = colText(stmt, 8);
                loaded ~= pd;
            } catch (Exception) {}
        }
        sqlite3_finalize(stmt);
    }

    synchronized (g_proc_mutex) {
        g_processes = loaded;
        for (size_t i = 0; i < g_processes.length; i++) {
            sortProcessStepsLocked(g_processes[i]);
            refreshStationStatusesLocked(g_processes[i]);
            ensurePipelineDataFrameForProcess(g_processes[i]);
            syncProcessPipelineDataFrame(g_processes[i]);
        }
    }
}
