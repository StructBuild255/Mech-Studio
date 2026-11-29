module runtime.job_queue;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicFetchAdd, MemoryOrder;
import core.sync.mutex : Mutex;
import core.sys.posix.time : clock_gettime, CLOCK_REALTIME, timespec;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.string : strip, toUpper, toLower, toStringz, fromStringz, split, indexOf;

import shm_layout;
import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText;

__gshared Mutex g_queue_cmd_mutex;
private shared ulong g_queue_revision = 1;

private __gshared int g_q_slot_active_id    = -1;
private __gshared int g_q_slot_target_pos   = -1;
private __gshared int g_q_slot_qty_req      = -1;
private __gshared int g_q_slot_qty_done     = -1;
private __gshared int g_q_slot_has_active   = -1;
private __gshared int g_q_slot_cmd_complete = -1;
private __gshared int g_q_slot_cmd_next     = -1;
private __gshared int g_q_slot_job_code     = -1;
private __gshared int g_q_slot_part_name    = -1;

private __gshared bool g_prev_cmd_complete = false;
private __gshared bool g_prev_cmd_next     = false;

void ensureQueueMutex() nothrow {
    if (g_queue_cmd_mutex is null) {
        try { g_queue_cmd_mutex = new Mutex(); } catch (Throwable) {}
    }
}

ulong getQueueRevision() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_queue_revision);
}

private ulong bumpQueueRevision() nothrow @nogc {
    return atomicFetchAdd!(MemoryOrder.acq_rel)(g_queue_revision, 1UL) + 1UL;
}

long queueWallClockMs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        return cast(long)ts.tv_sec * 1000L + cast(long)(ts.tv_nsec / 1_000_000L);
    }
    return 0;
}

struct QueueRowSnapshot {
    long id = 0;
    string job_code = "";
    long seq_order = 0;
    string part_name = "";
    double target_pos = 0.0;
    long qty_req = 1;
    long qty_done = 0;
    string status = "PENDING";
    string notes = "";
    long updated_ms = 0;
}

private string normalizeQueueStatus(string raw) pure {
    string u = raw.strip().toUpper();
    if (u == "ACTIVE" || u == "RUNNING" || u == "IN_PROGRESS") return "ACTIVE";
    if (u == "DONE" || u == "COMPLETE" || u == "COMPLETED") return "DONE";
    return "PENDING";
}

private string sanitizeBarcodeText(string raw) pure {
    char[] buf;
    foreach (char c; raw) {
        if (c >= 0x20 && c != 0x7F) buf ~= c;
    }
    return (cast(string)buf).strip();
}

void ensureQueueTablesOnDb(sqlite3* db) {
    if (db is null) return;
    enum string ddl = `
CREATE TABLE IF NOT EXISTS job_queue (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_code TEXT,
    seq_order INTEGER,
    part_name TEXT,
    target_pos REAL DEFAULT 0.0,
    qty_req INTEGER DEFAULT 1,
    qty_done INTEGER DEFAULT 0,
    status TEXT DEFAULT 'PENDING',
    notes TEXT DEFAULT '',
    updated_ms INTEGER
);
CREATE INDEX IF NOT EXISTS idx_job_queue_seq ON job_queue(seq_order, id);
CREATE TABLE IF NOT EXISTS job_queue_presets (
    job_code TEXT PRIMARY KEY,
    title TEXT DEFAULT '',
    items_json TEXT DEFAULT '[]',
    updated_ms INTEGER
);
`;
    execSql(db, ddl);

    // Seed built-in shop-floor barcode presets if table is empty
    long presetCount = 0;
    sqlite3_stmt* cntStmt = null;
    if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM job_queue_presets;", -1, &cntStmt, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(cntStmt);
        if (sqlite3_step(cntStmt) == SQLITE_ROW) {
            presetCount = sqlite3_column_int64(cntStmt, 0);
        }
    }
    if (presetCount == 0) {
        long nowMs = queueWallClockMs();
        upsertQueuePresetOnDb(
            db,
            "JOB-101",
            "Frame & Crossmember Cut Batch",
            `[{"part_name":"Frame Upright","target_pos":64.375,"qty_req":4,"notes":"2x2x0.125 Tube"},` ~
            `{"part_name":"Top Crossbar","target_pos":38.5,"qty_req":2,"notes":"90 deg square"},` ~
            `{"part_name":"Gusset Brace","target_pos":14.25,"qty_req":8,"notes":"45 deg miter"}]`,
            nowMs
        );
        upsertQueuePresetOnDb(
            db,
            "JOB-102",
            "Conveyor Rail Kit",
            `[{"part_name":"Side Rail LH","target_pos":96.0,"qty_req":2,"notes":"C-Channel"},` ~
            `{"part_name":"Side Rail RH","target_pos":96.0,"qty_req":2,"notes":"C-Channel"},` ~
            `{"part_name":"Drive Roller Mount","target_pos":18.75,"qty_req":4,"notes":"Deburr ends"}]`,
            nowMs
        );
    }
}

void upsertQueuePresetOnDb(sqlite3* db, string jobCode, string title, string itemsJson, long nowMs = 0) {
    if (db is null) return;
    string cleanCode = sanitizeBarcodeText(jobCode);
    if (cleanCode.length == 0) return;
    if (nowMs <= 0) nowMs = queueWallClockMs();
    sqlite3_stmt* stmt = null;
    enum string sql = `INSERT INTO job_queue_presets (job_code, title, items_json, updated_ms)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(job_code) DO UPDATE SET
            title = CASE WHEN length(excluded.title) > 0 THEN excluded.title ELSE job_queue_presets.title END,
            items_json = excluded.items_json,
            updated_ms = excluded.updated_ms;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(stmt);
        sqlite3_bind_text(stmt, 1, cleanCode.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, title.strip().toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, itemsJson.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(stmt, 4, nowMs);
        sqlite3_step(stmt);
    }
}

private void refreshCachedQueueSlots() {
    g_q_slot_active_id    = getGlobalSlotIndexStrict("QUEUE", "active_id");
    g_q_slot_target_pos   = getGlobalSlotIndexStrict("QUEUE", "target_pos");
    g_q_slot_qty_req      = getGlobalSlotIndexStrict("QUEUE", "qty_req");
    g_q_slot_qty_done     = getGlobalSlotIndexStrict("QUEUE", "qty_done");
    g_q_slot_has_active   = getGlobalSlotIndexStrict("QUEUE", "has_active");
    g_q_slot_cmd_complete = getGlobalSlotIndexStrict("QUEUE", "cmd_complete");
    g_q_slot_cmd_next     = getGlobalSlotIndexStrict("QUEUE", "cmd_next");
    g_q_slot_job_code     = getGlobalSlotIndexStrict("QUEUE", "job_code");
    g_q_slot_part_name    = getGlobalSlotIndexStrict("QUEUE", "part_name");
}

/// Ensure built-in `QUEUE` family (`g.queue.*`) exists in `/dev/shm` and `sys_globals`.
void ensureQueueGlobalsInShm(sqlite3* db = null) {
    if (g_mech_shm is null) return;
    if (db is null) db = g_db;

    if (db !is null) {
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('QUEUE', 'ERP / Barcode Cut-List & Job Queue');");
    }

    static immutable string[5][9] queueTags = [
        ["active_id",    "int",   "0",     "Active job_queue row ID (0 = none)",                       "read_only"],
        ["target_pos",   "float", "0.0",   "Active cut/step target position",                          "read_only"],
        ["qty_req",      "int",   "0",     "Active row required quantity",                             "read_only"],
        ["qty_done",     "int",   "0",     "Active row completed quantity",                            "read_only"],
        ["has_active",   "bool",  "false", "True when an ACTIVE row is selected in job_queue",         "read_only"],
        ["cmd_complete", "bool",  "false", "Rising-edge trigger: increment qty_done & auto-advance",   "read_write"],
        ["cmd_next",     "bool",  "false", "Rising-edge trigger: advance to next PENDING row",         "read_write"],
        ["job_code",     "str",   "",      "Current cut-list / job batch code",                        "read_only"],
        ["part_name",    "str",   "",      "Active cut/step part description",                         "read_only"],
    ];

    string ts = nowTimeStr();
    foreach (tag; queueTags) {
        string vname = tag[0];
        string vtype = tag[1];
        string defVal = tag[2];
        string desc = tag[3];
        string scopeStr = tag[4];

        int slot = getGlobalSlotIndexStrict("QUEUE", vname);
        if (slot < 0) {
            slot = registerOrUpdateGlobal(vname, vtype, defVal, 0, desc, ts, defVal, 0, false, true, "QUEUE", scopeStr);
        }
        if (db !is null) {
            sqlite3_stmt* ins = null;
            enum string insSql = `INSERT OR IGNORE INTO sys_globals
                (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope)
                VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, 'QUEUE', ?6);`;
            if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &ins, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(ins);
                sqlite3_bind_text(ins, 1, vname.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, vtype.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, defVal.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, desc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, ts.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 6, scopeStr.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
            if (slot >= 0) {
                markGlobalMetaInDb(slot, true);
            }
        }
    }

    refreshCachedQueueSlots();
    if (g_q_slot_cmd_complete >= 0) {
        g_prev_cmd_complete = (mech_gvl_get_bool_slot(g_q_slot_cmd_complete) != 0);
    }
    if (g_q_slot_cmd_next >= 0) {
        g_prev_cmd_next = (mech_gvl_get_bool_slot(g_q_slot_cmd_next) != 0);
    }
}

/// Synchronize `/dev/shm` `g.queue.*` slots with the current `job_queue` state in SQLite.
void syncQueueStateToShm(sqlite3* db = null) {
    if (g_mech_shm is null) return;
    if (db is null) db = g_db;
    if (g_q_slot_active_id < 0 || g_q_slot_target_pos < 0 || g_q_slot_cmd_complete < 0 ||
        getGlobalSlotIndexStrict("QUEUE", "active_id") != g_q_slot_active_id) {
        ensureQueueGlobalsInShm(db);
    }

    bool hasActive = false;
    QueueRowSnapshot activeRow;
    string fallbackJobCode = "";

    if (db !is null) {
        sqlite3_stmt* stmt = null;
        enum string qSql = `SELECT id, COALESCE(job_code,''), COALESCE(seq_order,0), COALESCE(part_name,''),
                                   COALESCE(target_pos,0.0), COALESCE(qty_req,1), COALESCE(qty_done,0),
                                   COALESCE(status,'PENDING'), COALESCE(notes,''), COALESCE(updated_ms,0)
                            FROM job_queue
                            ORDER BY CASE WHEN upper(status)='ACTIVE' THEN 0 ELSE 1 END, seq_order ASC, id ASC
                            LIMIT 1;`;
        if (sqlite3_prepare_v2(db, qSql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                string st = normalizeQueueStatus(colText(stmt, 7));
                fallbackJobCode = colText(stmt, 1);
                if (st == "ACTIVE") {
                    hasActive = true;
                    activeRow.id = sqlite3_column_int64(stmt, 0);
                    activeRow.job_code = fallbackJobCode;
                    activeRow.seq_order = sqlite3_column_int64(stmt, 2);
                    activeRow.part_name = colText(stmt, 3);
                    activeRow.target_pos = sqlite3_column_double(stmt, 4);
                    if (!isFinite(activeRow.target_pos)) activeRow.target_pos = 0.0;
                    activeRow.qty_req = sqlite3_column_int64(stmt, 5);
                    activeRow.qty_done = sqlite3_column_int64(stmt, 6);
                    activeRow.status = st;
                    activeRow.notes = colText(stmt, 8);
                    activeRow.updated_ms = sqlite3_column_int64(stmt, 9);
                }
            }
        }
    }

    if (g_q_slot_active_id >= 0)  mech_gvl_set_int_slot(g_q_slot_active_id, hasActive ? activeRow.id : 0);
    if (g_q_slot_target_pos >= 0) mech_gvl_set_float_slot(g_q_slot_target_pos, hasActive ? activeRow.target_pos : 0.0);
    if (g_q_slot_qty_req >= 0)    mech_gvl_set_int_slot(g_q_slot_qty_req, hasActive ? activeRow.qty_req : 0);
    if (g_q_slot_qty_done >= 0)   mech_gvl_set_int_slot(g_q_slot_qty_done, hasActive ? activeRow.qty_done : 0);
    if (g_q_slot_has_active >= 0) mech_gvl_set_bool_slot(g_q_slot_has_active, hasActive ? 1 : 0);
    if (g_q_slot_job_code >= 0) {
        string jc = hasActive ? activeRow.job_code : fallbackJobCode;
        mech_gvl_set_str_slot(g_q_slot_job_code, jc.toStringz(), jc.length);
    }
    if (g_q_slot_part_name >= 0) {
        string pn = hasActive ? activeRow.part_name : "";
        mech_gvl_set_str_slot(g_q_slot_part_name, pn.toStringz(), pn.length);
    }
}

private void ensureSingleActiveRowOnDb(sqlite3* db, bool activateFirstPendingIfNone, long nowMs) {
    if (db is null) return;
    long keepActiveId = 0;
    long[] extraActiveIds;
    {
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id FROM job_queue WHERE upper(status)='ACTIVE' ORDER BY seq_order ASC, id ASC;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                long rid = sqlite3_column_int64(stmt, 0);
                if (keepActiveId == 0) keepActiveId = rid;
                else extraActiveIds ~= rid;
            }
        }
    }
    foreach (eid; extraActiveIds) {
        sqlite3_stmt* uStmt = null;
        if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status = CASE WHEN qty_done >= qty_req THEN 'DONE' ELSE 'PENDING' END, updated_ms = ?1 WHERE id = ?2;", -1, &uStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(uStmt);
            sqlite3_bind_int64(uStmt, 1, nowMs);
            sqlite3_bind_int64(uStmt, 2, eid);
            sqlite3_step(uStmt);
        }
    }

    if (keepActiveId == 0 && activateFirstPendingIfNone) {
        long nextPendingId = 0;
        sqlite3_stmt* pStmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id FROM job_queue WHERE upper(status)='PENDING' ORDER BY seq_order ASC, id ASC LIMIT 1;", -1, &pStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(pStmt);
            if (sqlite3_step(pStmt) == SQLITE_ROW) {
                nextPendingId = sqlite3_column_int64(pStmt, 0);
            }
        }
        if (nextPendingId > 0) {
            sqlite3_stmt* aStmt = null;
            if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status='ACTIVE', updated_ms=?1 WHERE id=?2;", -1, &aStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(aStmt);
                sqlite3_bind_int64(aStmt, 1, nowMs);
                sqlite3_bind_int64(aStmt, 2, nextPendingId);
                sqlite3_step(aStmt);
            }
        }
    }
}

private JSONValue rowToJson(const ref QueueRowSnapshot r) {
    JSONValue j = parseJSON("{}");
    j["id"] = JSONValue(r.id);
    j["job_code"] = JSONValue(r.job_code);
    j["seq_order"] = JSONValue(r.seq_order);
    j["part_name"] = JSONValue(r.part_name);
    j["target_pos"] = JSONValue(isFinite(r.target_pos) ? r.target_pos : 0.0);
    j["qty_req"] = JSONValue(r.qty_req);
    j["qty_done"] = JSONValue(r.qty_done);
    j["status"] = JSONValue(r.status);
    j["notes"] = JSONValue(r.notes);
    j["updated_ms"] = JSONValue(r.updated_ms);
    return j;
}

JSONValue buildQueueStateJsonOnDb(sqlite3* db) {
    JSONValue res = parseJSON("{}");
    res["ok"] = JSONValue(true);
    res["queue_rev"] = JSONValue(cast(long)getQueueRevision());

    QueueRowSnapshot[] rows;
    bool hasActive = false;
    QueueRowSnapshot activeRow;
    string jobCode = "";
    long pendingCnt = 0;
    long activeCnt = 0;
    long doneCnt = 0;
    long qtyReqTotal = 0;
    long qtyDoneTotal = 0;

    if (db !is null) {
        sqlite3_stmt* stmt = null;
        enum string sql = `SELECT id, COALESCE(job_code,''), COALESCE(seq_order,0), COALESCE(part_name,''),
                                  COALESCE(target_pos,0.0), COALESCE(qty_req,1), COALESCE(qty_done,0),
                                  COALESCE(status,'PENDING'), COALESCE(notes,''), COALESCE(updated_ms,0)
                           FROM job_queue
                           ORDER BY seq_order ASC, id ASC;`;
        if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                QueueRowSnapshot r;
                r.id = sqlite3_column_int64(stmt, 0);
                r.job_code = colText(stmt, 1);
                r.seq_order = sqlite3_column_int64(stmt, 2);
                r.part_name = colText(stmt, 3);
                r.target_pos = sqlite3_column_double(stmt, 4);
                if (!isFinite(r.target_pos)) r.target_pos = 0.0;
                r.qty_req = sqlite3_column_int64(stmt, 5);
                if (r.qty_req < 1) r.qty_req = 1;
                r.qty_done = sqlite3_column_int64(stmt, 6);
                if (r.qty_done < 0) r.qty_done = 0;
                r.status = normalizeQueueStatus(colText(stmt, 7));
                r.notes = colText(stmt, 8);
                r.updated_ms = sqlite3_column_int64(stmt, 9);

                if (jobCode.length == 0 && r.job_code.length > 0) jobCode = r.job_code;
                if (r.status == "ACTIVE") {
                    activeCnt++;
                    if (!hasActive) {
                        hasActive = true;
                        activeRow = r;
                        if (r.job_code.length > 0) jobCode = r.job_code;
                    }
                } else if (r.status == "DONE") {
                    doneCnt++;
                } else {
                    pendingCnt++;
                }
                qtyReqTotal += r.qty_req;
                qtyDoneTotal += r.qty_done;
                rows ~= r;
            }
        }
    }

    JSONValue[] itemsJson;
    itemsJson.reserve(rows.length);
    foreach (ref r; rows) {
        itemsJson ~= rowToJson(r);
    }

    JSONValue[] presetsJson;
    if (db !is null) {
        sqlite3_stmt* pStmt = null;
        if (sqlite3_prepare_v2(db, "SELECT job_code, COALESCE(title,''), COALESCE(updated_ms,0) FROM job_queue_presets ORDER BY job_code ASC LIMIT 64;", -1, &pStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(pStmt);
            while (sqlite3_step(pStmt) == SQLITE_ROW) {
                JSONValue pj = parseJSON("{}");
                pj["job_code"] = JSONValue(colText(pStmt, 0));
                pj["title"] = JSONValue(colText(pStmt, 1));
                pj["updated_ms"] = JSONValue(sqlite3_column_int64(pStmt, 2));
                presetsJson ~= pj;
            }
        }
    }

    res["job_code"] = JSONValue(jobCode);
    res["has_active"] = JSONValue(hasActive);
    res["active_id"] = JSONValue(hasActive ? activeRow.id : 0L);
    res["target_pos"] = JSONValue(hasActive ? activeRow.target_pos : 0.0);
    res["active"] = hasActive ? rowToJson(activeRow) : JSONValue(null);

    JSONValue summary = parseJSON("{}");
    summary["total"] = JSONValue(cast(long)rows.length);
    summary["pending"] = JSONValue(pendingCnt);
    summary["active"] = JSONValue(activeCnt);
    summary["done"] = JSONValue(doneCnt);
    summary["qty_req_total"] = JSONValue(qtyReqTotal);
    summary["qty_done_total"] = JSONValue(qtyDoneTotal);
    res["summary"] = summary;
    res["items"] = JSONValue(itemsJson);
    res["presets"] = JSONValue(presetsJson);
    return res;
}

JSONValue getQueueStateJson() {
    synchronized (g_db_mutex) {
        return buildQueueStateJsonOnDb(g_db);
    }
}

private double jsonNumOr(const ref JSONValue obj, string key, double defVal = 0.0) {
    if (obj.type != JSONType.object) return defVal;
    auto p = key in obj.object;
    if (p is null) return defVal;
    try {
        if (p.type == JSONType.float_) return isFinite(p.floating) ? p.floating : defVal;
        if (p.type == JSONType.integer) return cast(double)p.integer;
        if (p.type == JSONType.uinteger) return cast(double)p.uinteger;
        if (p.type == JSONType.string) {
            double v = p.str.strip().to!double;
            return isFinite(v) ? v : defVal;
        }
    } catch (Exception) {}
    return defVal;
}

private long jsonLongOr(const ref JSONValue obj, string key, long defVal = 0) {
    if (obj.type != JSONType.object) return defVal;
    auto p = key in obj.object;
    if (p is null) return defVal;
    try {
        if (p.type == JSONType.integer) return p.integer;
        if (p.type == JSONType.uinteger) return cast(long)p.uinteger;
        if (p.type == JSONType.float_) return isFinite(p.floating) ? cast(long)p.floating : defVal;
        if (p.type == JSONType.string) return p.str.strip().to!long;
    } catch (Exception) {}
    return defVal;
}

private string jsonStrOr(const ref JSONValue obj, string key, string defVal = "") {
    if (obj.type != JSONType.object) return defVal;
    auto p = key in obj.object;
    if (p is null) return defVal;
    if (p.type == JSONType.string) return p.str;
    return defVal;
}

private bool jsonBoolOr(const ref JSONValue obj, string key, bool defVal = false) {
    if (obj.type != JSONType.object) return defVal;
    auto p = key in obj.object;
    if (p is null) return defVal;
    if (p.type == JSONType.true_) return true;
    if (p.type == JSONType.false_) return false;
    if (p.type == JSONType.integer) return p.integer != 0;
    if (p.type == JSONType.string) {
        string s = p.str.strip().toLower();
        if (s == "1" || s == "true" || s == "yes" || s == "on") return true;
        if (s == "0" || s == "false" || s == "no" || s == "off") return false;
    }
    return defVal;
}

JSONValue loadQueueBatchOnDb(
    sqlite3* db,
    string jobCode,
    JSONValue itemsVal,
    bool replaceRows = true,
    bool savePreset = true,
    string presetTitle = "",
    out int httpStatus
) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    if (itemsVal.type != JSONType.array || itemsVal.array.length == 0) {
        httpStatus = 400;
        return parseJSON(`{"ok":false,"error":"Queue load requires a non-empty 'items' array"}`);
    }

    ensureQueueTablesOnDb(db);
    string cleanJob = sanitizeBarcodeText(jobCode);
    if (cleanJob.length == 0) cleanJob = "BATCH-1";
    long nowMs = queueWallClockMs();

    execSql(db, "BEGIN IMMEDIATE;");
    bool committed = false;
    scope(exit) {
        if (!committed) execSql(db, "ROLLBACK;");
    }

    if (replaceRows) {
        execSql(db, "DELETE FROM job_queue;");
    }

    long baseSeq = 0;
    if (!replaceRows) {
        sqlite3_stmt* maxStmt = null;
        if (sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(seq_order), 0) FROM job_queue;", -1, &maxStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(maxStmt);
            if (sqlite3_step(maxStmt) == SQLITE_ROW) {
                baseSeq = sqlite3_column_int64(maxStmt, 0);
            }
        }
    }

    sqlite3_stmt* ins = null;
    enum string insSql = `INSERT INTO job_queue
        (job_code, seq_order, part_name, target_pos, qty_req, qty_done, status, notes, updated_ms)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);`;
    if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &ins, null) != SQLITE_OK) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Failed to prepare job_queue insert"}`);
    }
    scope(exit) if (ins !is null) sqlite3_finalize(ins);

    JSONValue[] normalizedPresetItems;
    foreach (idx, ref rawItem; itemsVal.array) {
        if (rawItem.type != JSONType.object) continue;
        string partName = jsonStrOr(rawItem, "part_name", jsonStrOr(rawItem, "part", jsonStrOr(rawItem, "name", format("Step %d", idx + 1)))).strip();
        if (partName.length == 0) partName = format("Step %d", idx + 1);
        double targetPos = jsonNumOr(rawItem, "target_pos", jsonNumOr(rawItem, "target", jsonNumOr(rawItem, "length", 0.0)));
        if (!isFinite(targetPos)) targetPos = 0.0;
        long qtyReq = jsonLongOr(rawItem, "qty_req", jsonLongOr(rawItem, "qty", 1));
        if (qtyReq < 1) qtyReq = 1;
        long qtyDone = jsonLongOr(rawItem, "qty_done", 0);
        if (qtyDone < 0) qtyDone = 0;
        string notes = jsonStrOr(rawItem, "notes", "").strip();
        long seqOrder = jsonLongOr(rawItem, "seq_order", baseSeq + cast(long)idx + 1);
        string st = (qtyDone >= qtyReq) ? "DONE" : "PENDING";

        sqlite3_reset(ins);
        sqlite3_clear_bindings(ins);
        sqlite3_bind_text(ins, 1, cleanJob.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(ins, 2, seqOrder);
        sqlite3_bind_text(ins, 3, partName.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_double(ins, 4, targetPos);
        sqlite3_bind_int64(ins, 5, qtyReq);
        sqlite3_bind_int64(ins, 6, qtyDone);
        sqlite3_bind_text(ins, 7, st.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(ins, 8, notes.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(ins, 9, nowMs);
        sqlite3_step(ins);

        JSONValue pi = parseJSON("{}");
        pi["part_name"] = JSONValue(partName);
        pi["target_pos"] = JSONValue(targetPos);
        pi["qty_req"] = JSONValue(qtyReq);
        if (notes.length > 0) pi["notes"] = JSONValue(notes);
        normalizedPresetItems ~= pi;
    }

    if (normalizedPresetItems.length == 0) {
        httpStatus = 400;
        return parseJSON(`{"ok":false,"error":"No valid cut/step objects in 'items'"}`);
    }

    ensureSingleActiveRowOnDb(db, true, nowMs);

    if (savePreset && cleanJob.length > 0) {
        upsertQueuePresetOnDb(db, cleanJob, presetTitle, JSONValue(normalizedPresetItems).toString(), nowMs);
    }

    execSql(db, "COMMIT;");
    committed = true;

    bumpQueueRevision();
    syncQueueStateToShm(db);
    return buildQueueStateJsonOnDb(db);
}

/// Parse inline barcode syntax `JOB-900:Upright@64.375x4,Crossbar@38.5x2` if scanned directly from a 2D/Code128 label.
private bool tryParseInlineBarcodeItems(string barcode, out string jobCode, out JSONValue itemsArr) {
    auto colonIdx = barcode.indexOf(":");
    if (colonIdx <= 0 || colonIdx + 1 >= cast(ptrdiff_t)barcode.length) return false;
    jobCode = barcode[0 .. cast(size_t)colonIdx].strip();
    string rest = barcode[cast(size_t)colonIdx + 1 .. $].strip();
    if (jobCode.length == 0 || rest.length == 0) return false;

    JSONValue[] parsed;
    foreach (seg; rest.split(",")) {
        string s = seg.strip();
        if (s.length == 0) continue;
        auto atIdx = s.indexOf("@");
        if (atIdx <= 0 || atIdx + 1 >= cast(ptrdiff_t)s.length) continue;
        string pName = s[0 .. cast(size_t)atIdx].strip();
        string spec = s[cast(size_t)atIdx + 1 .. $].strip();
        double pos = 0.0;
        long qty = 1;
        ptrdiff_t xIdx = spec.indexOf("x");
        if (xIdx < 0) xIdx = spec.indexOf("X");
        try {
            if (xIdx > 0) {
                pos = spec[0 .. cast(size_t)xIdx].strip().to!double;
                if (xIdx + 1 < cast(ptrdiff_t)spec.length) {
                    qty = spec[cast(size_t)xIdx + 1 .. $].strip().to!long;
                }
            } else {
                pos = spec.to!double;
            }
        } catch (Exception) {
            continue;
        }
        if (qty < 1) qty = 1;
        JSONValue item = parseJSON("{}");
        item["part_name"] = JSONValue(pName);
        item["target_pos"] = JSONValue(isFinite(pos) ? pos : 0.0);
        item["qty_req"] = JSONValue(qty);
        parsed ~= item;
    }
    if (parsed.length == 0) return false;
    itemsArr = JSONValue(parsed);
    return true;
}

JSONValue scanQueueBarcodeOnDb(sqlite3* db, string rawBarcode, out int httpStatus) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    ensureQueueTablesOnDb(db);

    string code = sanitizeBarcodeText(rawBarcode);
    if (code.length == 0) {
        httpStatus = 400;
        return parseJSON(`{"ok":false,"error":"Empty barcode string"}`);
    }

    string matchedCode = "";
    string itemsJson = "";
    {
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT job_code, items_json FROM job_queue_presets WHERE upper(job_code) = upper(?1) LIMIT 1;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            sqlite3_bind_text(stmt, 1, code.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                matchedCode = colText(stmt, 0);
                itemsJson = colText(stmt, 1);
            }
        }
    }

    if (matchedCode.length > 0 && itemsJson.length > 0) {
        JSONValue parsedItems;
        try {
            parsedItems = parseJSON(itemsJson);
        } catch (Exception) {
            httpStatus = 500;
            return parseJSON(`{"ok":false,"error":"Stored barcode preset contains invalid JSON"}`);
        }
        return loadQueueBatchOnDb(db, matchedCode, parsedItems, true, false, "", httpStatus);
    }

    string inlineJob;
    JSONValue inlineItems;
    if (tryParseInlineBarcodeItems(code, inlineJob, inlineItems)) {
        return loadQueueBatchOnDb(db, inlineJob, inlineItems, true, true, "Scanned Barcode Batch", httpStatus);
    }

    httpStatus = 404;
    JSONValue err = parseJSON("{}");
    err["ok"] = JSONValue(false);
    err["error"] = JSONValue(format("Unknown job barcode '%s' (no preset found)", code));
    err["barcode"] = JSONValue(code);
    return err;
}

JSONValue selectQueueRowOnDb(sqlite3* db, long rowId, out int httpStatus) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    if (rowId <= 0) {
        httpStatus = 400;
        return parseJSON(`{"ok":false,"error":"Valid row 'id' (> 0) required"}`);
    }

    ensureQueueTablesOnDb(db);
    long nowMs = queueWallClockMs();

    execSql(db, "BEGIN IMMEDIATE;");
    bool committed = false;
    scope(exit) {
        if (!committed) execSql(db, "ROLLBACK;");
    }

    bool existsRow = false;
    {
        sqlite3_stmt* chk = null;
        if (sqlite3_prepare_v2(db, "SELECT id FROM job_queue WHERE id = ?1;", -1, &chk, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(chk);
            sqlite3_bind_int64(chk, 1, rowId);
            if (sqlite3_step(chk) == SQLITE_ROW) existsRow = true;
        }
    }
    if (!existsRow) {
        httpStatus = 404;
        return parseJSON(`{"ok":false,"error":"Queue row not found"}`);
    }

    {
        sqlite3_stmt* demote = null;
        enum string dSql = `UPDATE job_queue
            SET status = CASE WHEN qty_done >= qty_req THEN 'DONE' ELSE 'PENDING' END,
                updated_ms = ?1
            WHERE upper(status) = 'ACTIVE' AND id != ?2;`;
        if (sqlite3_prepare_v2(db, dSql.toStringz(), -1, &demote, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(demote);
            sqlite3_bind_int64(demote, 1, nowMs);
            sqlite3_bind_int64(demote, 2, rowId);
            sqlite3_step(demote);
        }
    }
    {
        sqlite3_stmt* act = null;
        if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status = 'ACTIVE', updated_ms = ?1 WHERE id = ?2;", -1, &act, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(act);
            sqlite3_bind_int64(act, 1, nowMs);
            sqlite3_bind_int64(act, 2, rowId);
            sqlite3_step(act);
        }
    }

    execSql(db, "COMMIT;");
    committed = true;

    bumpQueueRevision();
    syncQueueStateToShm(db);
    return buildQueueStateJsonOnDb(db);
}

private long findNextPendingRowAfterOnDb(sqlite3* db, long curSeq, long curId) {
    long nextId = 0;
    {
        sqlite3_stmt* stmt = null;
        enum string fwdSql = `SELECT id FROM job_queue
            WHERE upper(status) = 'PENDING' AND id != ?2
              AND (seq_order > ?1 OR (seq_order = ?1 AND id > ?2))
            ORDER BY seq_order ASC, id ASC LIMIT 1;`;
        if (sqlite3_prepare_v2(db, fwdSql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            sqlite3_bind_int64(stmt, 1, curSeq);
            sqlite3_bind_int64(stmt, 2, curId);
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                nextId = sqlite3_column_int64(stmt, 0);
            }
        }
    }
    if (nextId == 0) {
        sqlite3_stmt* wStmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id FROM job_queue WHERE upper(status) = 'PENDING' AND id != ?1 ORDER BY seq_order ASC, id ASC LIMIT 1;", -1, &wStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(wStmt);
            sqlite3_bind_int64(wStmt, 1, curId);
            if (sqlite3_step(wStmt) == SQLITE_ROW) {
                nextId = sqlite3_column_int64(wStmt, 0);
            }
        }
    }
    return nextId;
}

JSONValue completeActiveQueueRowOnDb(sqlite3* db, long deltaQty, out int httpStatus) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    if (deltaQty < 1) deltaQty = 1;

    ensureQueueTablesOnDb(db);
    long nowMs = queueWallClockMs();

    execSql(db, "BEGIN IMMEDIATE;");
    bool committed = false;
    scope(exit) {
        if (!committed) execSql(db, "ROLLBACK;");
    }

    ensureSingleActiveRowOnDb(db, true, nowMs);

    long activeId = 0;
    long curSeq = 0;
    long qtyReq = 1;
    long qtyDone = 0;
    {
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id, COALESCE(seq_order,0), COALESCE(qty_req,1), COALESCE(qty_done,0) FROM job_queue WHERE upper(status)='ACTIVE' ORDER BY seq_order ASC, id ASC LIMIT 1;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                activeId = sqlite3_column_int64(stmt, 0);
                curSeq = sqlite3_column_int64(stmt, 1);
                qtyReq = sqlite3_column_int64(stmt, 2);
                qtyDone = sqlite3_column_int64(stmt, 3);
            }
        }
    }

    bool rowCompleted = false;
    long nextActiveId = activeId;
    if (activeId > 0) {
        if (qtyReq < 1) qtyReq = 1;
        long nextDone = qtyDone + deltaQty;
        if (nextDone >= qtyReq) {
            rowCompleted = true;
            sqlite3_stmt* uStmt = null;
            if (sqlite3_prepare_v2(db, "UPDATE job_queue SET qty_done = ?1, status = 'DONE', updated_ms = ?2 WHERE id = ?3;", -1, &uStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(uStmt);
                sqlite3_bind_int64(uStmt, 1, nextDone);
                sqlite3_bind_int64(uStmt, 2, nowMs);
                sqlite3_bind_int64(uStmt, 3, activeId);
                sqlite3_step(uStmt);
            }
            nextActiveId = findNextPendingRowAfterOnDb(db, curSeq, activeId);
            if (nextActiveId > 0) {
                sqlite3_stmt* aStmt = null;
                if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status = 'ACTIVE', updated_ms = ?1 WHERE id = ?2;", -1, &aStmt, null) == SQLITE_OK) {
                    scope(exit) sqlite3_finalize(aStmt);
                    sqlite3_bind_int64(aStmt, 1, nowMs);
                    sqlite3_bind_int64(aStmt, 2, nextActiveId);
                    sqlite3_step(aStmt);
                }
            }
        } else {
            sqlite3_stmt* uStmt = null;
            if (sqlite3_prepare_v2(db, "UPDATE job_queue SET qty_done = ?1, status = 'ACTIVE', updated_ms = ?2 WHERE id = ?3;", -1, &uStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(uStmt);
                sqlite3_bind_int64(uStmt, 1, nextDone);
                sqlite3_bind_int64(uStmt, 2, nowMs);
                sqlite3_bind_int64(uStmt, 3, activeId);
                sqlite3_step(uStmt);
            }
        }
    }

    execSql(db, "COMMIT;");
    committed = true;

    bumpQueueRevision();
    syncQueueStateToShm(db);
    JSONValue state = buildQueueStateJsonOnDb(db);
    state["completed_row_id"] = JSONValue(rowCompleted ? activeId : 0L);
    state["advanced"] = JSONValue(rowCompleted);
    return state;
}

JSONValue advanceNextQueueRowOnDb(sqlite3* db, out int httpStatus) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    ensureQueueTablesOnDb(db);
    long nowMs = queueWallClockMs();

    execSql(db, "BEGIN IMMEDIATE;");
    bool committed = false;
    scope(exit) {
        if (!committed) execSql(db, "ROLLBACK;");
    }

    long curId = 0;
    long curSeq = 0;
    {
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id, COALESCE(seq_order,0) FROM job_queue WHERE upper(status)='ACTIVE' ORDER BY seq_order ASC, id ASC LIMIT 1;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                curId = sqlite3_column_int64(stmt, 0);
                curSeq = sqlite3_column_int64(stmt, 1);
            }
        }
    }

    long nextId = findNextPendingRowAfterOnDb(db, curSeq, curId);
    if (nextId > 0) {
        if (curId > 0) {
            sqlite3_stmt* dStmt = null;
            if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status = CASE WHEN qty_done >= qty_req THEN 'DONE' ELSE 'PENDING' END, updated_ms = ?1 WHERE id = ?2;", -1, &dStmt, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(dStmt);
                sqlite3_bind_int64(dStmt, 1, nowMs);
                sqlite3_bind_int64(dStmt, 2, curId);
                sqlite3_step(dStmt);
            }
        }
        sqlite3_stmt* aStmt = null;
        if (sqlite3_prepare_v2(db, "UPDATE job_queue SET status = 'ACTIVE', updated_ms = ?1 WHERE id = ?2;", -1, &aStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(aStmt);
            sqlite3_bind_int64(aStmt, 1, nowMs);
            sqlite3_bind_int64(aStmt, 2, nextId);
            sqlite3_step(aStmt);
        }
    } else if (curId == 0) {
        ensureSingleActiveRowOnDb(db, true, nowMs);
    }

    execSql(db, "COMMIT;");
    committed = true;

    bumpQueueRevision();
    syncQueueStateToShm(db);
    return buildQueueStateJsonOnDb(db);
}

JSONValue clearQueueRowsOnDb(sqlite3* db, string mode, out int httpStatus) {
    httpStatus = 200;
    if (db is null) {
        httpStatus = 500;
        return parseJSON(`{"ok":false,"error":"Database not open"}`);
    }
    ensureQueueTablesOnDb(db);
    long nowMs = queueWallClockMs();
    string cleanMode = mode.strip().toLower();

    execSql(db, "BEGIN IMMEDIATE;");
    bool committed = false;
    scope(exit) {
        if (!committed) execSql(db, "ROLLBACK;");
    }

    if (cleanMode == "done" || cleanMode == "completed") {
        execSql(db, "DELETE FROM job_queue WHERE upper(status) = 'DONE';");
        ensureSingleActiveRowOnDb(db, true, nowMs);
    } else {
        execSql(db, "DELETE FROM job_queue;");
    }

    execSql(db, "COMMIT;");
    committed = true;

    bumpQueueRevision();
    syncQueueStateToShm(db);
    return buildQueueStateJsonOnDb(db);
}

JSONValue handleQueueHttpPayload(string subAction, string method, JSONValue bodyJson, out int httpStatus) {
    httpStatus = 200;
    string act = subAction.strip().toLower();

    if (act == "" || act == "status" || act == "list") {
        if (method != "GET") {
            httpStatus = 405;
            return parseJSON(`{"ok":false,"error":"GET required"}`);
        }
        synchronized (g_db_mutex) {
            return buildQueueStateJsonOnDb(g_db);
        }
    }

    if (method != "POST") {
        httpStatus = 405;
        return parseJSON(`{"ok":false,"error":"POST required"}`);
    }

    if (act == "load") {
        string jobCode = jsonStrOr(bodyJson, "job_code", jsonStrOr(bodyJson, "code", "BATCH-1"));
        bool replaceRows = jsonBoolOr(bodyJson, "replace", true);
        bool savePreset = jsonBoolOr(bodyJson, "save_preset", true);
        string title = jsonStrOr(bodyJson, "title", "");
        JSONValue itemsVal = ("items" in bodyJson && bodyJson.type == JSONType.object) ? bodyJson["items"] : JSONValue.init;
        synchronized (g_db_mutex) {
            return loadQueueBatchOnDb(g_db, jobCode, itemsVal, replaceRows, savePreset, title, httpStatus);
        }
    }

    if (act == "scan") {
        string barcode = jsonStrOr(bodyJson, "barcode", jsonStrOr(bodyJson, "job_code", jsonStrOr(bodyJson, "code", "")));
        synchronized (g_db_mutex) {
            return scanQueueBarcodeOnDb(g_db, barcode, httpStatus);
        }
    }

    if (act == "select") {
        long rowId = jsonLongOr(bodyJson, "id", jsonLongOr(bodyJson, "row_id", 0));
        synchronized (g_db_mutex) {
            return selectQueueRowOnDb(g_db, rowId, httpStatus);
        }
    }

    if (act == "complete") {
        string inlineAct = jsonStrOr(bodyJson, "action", "").strip().toLower();
        if (inlineAct == "next") {
            synchronized (g_db_mutex) {
                return advanceNextQueueRowOnDb(g_db, httpStatus);
            }
        }
        long delta = jsonLongOr(bodyJson, "qty", jsonLongOr(bodyJson, "delta", 1));
        synchronized (g_db_mutex) {
            return completeActiveQueueRowOnDb(g_db, delta, httpStatus);
        }
    }

    if (act == "next") {
        synchronized (g_db_mutex) {
            return advanceNextQueueRowOnDb(g_db, httpStatus);
        }
    }

    if (act == "clear") {
        string mode = jsonStrOr(bodyJson, "mode", jsonBoolOr(bodyJson, "completed_only", false) ? "done" : "all");
        synchronized (g_db_mutex) {
            return clearQueueRowsOnDb(g_db, mode, httpStatus);
        }
    }

    if (act == "delete") {
        long rowId = jsonLongOr(bodyJson, "id", jsonLongOr(bodyJson, "row_id", 0));
        if (rowId <= 0) {
            httpStatus = 400;
            return parseJSON(`{"ok":false,"error":"Valid queue row id is required"}`);
        }
        synchronized (g_db_mutex) {
            if (g_db is null) {
                httpStatus = 500;
                return parseJSON(`{"ok":false,"error":"Database not open"}`);
            }
            ensureQueueTablesOnDb(g_db);
            long nowMs = queueWallClockMs();
            sqlite3_stmt* delSt = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM job_queue WHERE id = ?1;", -1, &delSt, null) == SQLITE_OK && delSt !is null) {
                sqlite3_bind_int64(delSt, 1, rowId);
                sqlite3_step(delSt);
                sqlite3_finalize(delSt);
            }
            ensureSingleActiveRowOnDb(g_db, true, nowMs);
            bumpQueueRevision();
            syncQueueStateToShm(g_db);
            return buildQueueStateJsonOnDb(g_db);
        }
    }

    if (act == "sample" || act == "seed_sample") {
        string jobCode = jsonStrOr(bodyJson, "job_code", "JOB-SAMPLE");
        string title   = jsonStrOr(bodyJson, "title", "Shop Fractional Sample Cut-List (1/16 in)");
        JSONValue sampleItems = parseJSON(`[
            {"part_name":"Frame Upright A","target_pos":64.0625,"qty_req":4,"notes":"1/16 in precision"},
            {"part_name":"Header Crossbar","target_pos":36.1875,"qty_req":2,"notes":"3/16 in precision"},
            {"part_name":"Mullion Stile","target_pos":24.5,"qty_req":6,"notes":"Standard mullion"},
            {"part_name":"Glazing Bead","target_pos":12.4375,"qty_req":8,"notes":"7/16 in precision"}
        ]`);
        synchronized (g_db_mutex) {
            return loadQueueBatchOnDb(g_db, jobCode, sampleItems, true, true, title, httpStatus);
        }
    }

    httpStatus = 404;
    return parseJSON(`{"ok":false,"error":"Unknown queue endpoint"}`);
}

private enum size_t QUEUE_SPSC_CAP = 64; // power of 2
private enum ubyte  QUEUE_CMD_COMPLETE = 1;
private enum ubyte  QUEUE_CMD_NEXT     = 2;

private __gshared ubyte[QUEUE_SPSC_CAP] g_queue_spsc_ring;
private shared uint g_queue_spsc_head = 0;
private shared uint g_queue_spsc_tail = 0;

private void clearQueueCmdSlotNogc(int slotIdx, ulong nowNs) nothrow @nogc {
    if (g_mech_shm is null || slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &g_mech_shm.globals[slotIdx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    shmBeginSlotWrite(slot);
    slot.int_val    = 0;
    slot.num_val    = 0.0;
    shmCopyFixedStr(slot.str_val, "false");
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

/// Strictly @nogc nothrow RT-safe rising-edge latch for `QUEUE.cmd_complete` & `QUEUE.cmd_next`.
/// Enqueues command tokens into a lock-free SPSC ring drained asynchronously off the RT thread.
void pollQueueShmCommandsRtNogc() nothrow @nogc {
    if (g_mech_shm is null) return;
    int sComp = g_q_slot_cmd_complete;
    int sNext = g_q_slot_cmd_next;
    if (sComp < 0 && sNext < 0) return;

    bool rawComp = (sComp >= 0 && sComp < cast(int)MECH_MAX_GLOBALS)
        ? (shmReadSlotBool(&g_mech_shm.globals[sComp]) != 0)
        : false;
    bool rawNext = (sNext >= 0 && sNext < cast(int)MECH_MAX_GLOBALS)
        ? (shmReadSlotBool(&g_mech_shm.globals[sNext]) != 0)
        : false;

    if (!rawComp && !rawNext && !g_prev_cmd_complete && !g_prev_cmd_next) {
        return;
    }

    bool fireComp = (rawComp && !g_prev_cmd_complete);
    bool fireNext = (!fireComp && rawNext && !g_prev_cmd_next);
    ulong nowNs   = monotonicNs();

    if (fireComp && sComp >= 0) {
        clearQueueCmdSlotNogc(sComp, nowNs);
        rawComp = false;
    }
    if (fireNext && sNext >= 0) {
        clearQueueCmdSlotNogc(sNext, nowNs);
        rawNext = false;
    }

    g_prev_cmd_complete = rawComp;
    g_prev_cmd_next     = rawNext;

    if (fireComp || fireNext) {
        uint head = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_head);
        uint tail = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_tail);
        if ((head - tail) < QUEUE_SPSC_CAP) {
            g_queue_spsc_ring[head & (QUEUE_SPSC_CAP - 1U)] = fireComp ? QUEUE_CMD_COMPLETE : QUEUE_CMD_NEXT;
            atomicStore!(MemoryOrder.rel)(g_queue_spsc_head, head + 1U);
        }
    }
}

/// Non-RT persistence consumer: latches any pending SHM edges and drains the SPSC command ring to SQLite.
void pollQueueShmCommands(sqlite3* dbOverride = null) nothrow {
    pollQueueShmCommandsRtNogc();
    uint tail = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_tail);
    uint head = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_head);
    if (tail == head) return;

    ensureQueueMutex();
    if (g_queue_cmd_mutex is null) return;

    try {
        synchronized (g_queue_cmd_mutex) {
            while (true) {
                uint curTail = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_tail);
                uint curHead = atomicLoad!(MemoryOrder.acq)(g_queue_spsc_head);
                if (curTail == curHead) break;
                ubyte cmd = g_queue_spsc_ring[curTail & (QUEUE_SPSC_CAP - 1U)];
                atomicStore!(MemoryOrder.rel)(g_queue_spsc_tail, curTail + 1U);

                int dummyStatus = 200;
                if (dbOverride !is null) {
                    if (cmd == QUEUE_CMD_COMPLETE) completeActiveQueueRowOnDb(dbOverride, 1, dummyStatus);
                    else if (cmd == QUEUE_CMD_NEXT) advanceNextQueueRowOnDb(dbOverride, dummyStatus);
                } else if (g_db_mutex !is null) {
                    synchronized (g_db_mutex) {
                        if (g_db !is null) {
                            if (cmd == QUEUE_CMD_COMPLETE) completeActiveQueueRowOnDb(g_db, 1, dummyStatus);
                            else if (cmd == QUEUE_CMD_NEXT) advanceNextQueueRowOnDb(g_db, dummyStatus);
                        }
                    }
                }
            }
        }
    } catch (Throwable) {}
}
