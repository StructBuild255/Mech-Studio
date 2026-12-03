module runtime.autonomous_rules;

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.stdc.time : time, time_t, tm;
import core.sys.posix.time : localtime_r;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : fabs, isFinite;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, toStringz;

import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText;
import net.http_core : setGlobalValueFromString, invalidateCachedStateAndTelemetry;

struct AutonomousRule {
    string rule_id;
    string rule_name;
    string rule_kind         = "SCHEDULE_WINDOW"; // "SCHEDULE_WINDOW" | "TAG_CONDITION"
    int    day_mask          = 127;               // bit 0..6 = Sun..Sat
    int    start_minute      = 0;                 // 0..1439
    int    end_minute        = 0;                 // 0..1439 (start > end wraps midnight)
    string cond_tag          = "";
    string cond_op           = "==";
    double cond_val          = 1.0;
    string target_tag        = "";
    string on_value          = "true";
    string off_value         = "false";
    bool   enabled           = true;
    string source_node       = "";
    int    last_applied_state = -1;               // -1 = unasserted (boot/new), 0 = off, 1 = on
    string updated_at        = "";
}

__gshared AutonomousRule[] g_autonomous_rules;
__gshared Mutex g_autonomous_rules_mutex;

private Mutex ensureAutonomousRulesMutex() nothrow {
    if (g_autonomous_rules_mutex !is null) return g_autonomous_rules_mutex;
    try {
        synchronized {
            if (g_autonomous_rules_mutex is null) g_autonomous_rules_mutex = new Mutex();
        }
    } catch (Throwable) {}
    return g_autonomous_rules_mutex;
}

void ensureAutonomousRulesTableOnDb(sqlite3* db) {
    if (db is null) return;
    execSql(db, `
CREATE TABLE IF NOT EXISTS autonomous_rules (
    rule_id TEXT PRIMARY KEY,
    rule_name TEXT NOT NULL DEFAULT '',
    rule_kind TEXT NOT NULL DEFAULT 'SCHEDULE_WINDOW',
    day_mask INTEGER NOT NULL DEFAULT 127,
    start_minute INTEGER NOT NULL DEFAULT 0,
    end_minute INTEGER NOT NULL DEFAULT 0,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    target_tag TEXT NOT NULL,
    on_value TEXT NOT NULL DEFAULT 'true',
    off_value TEXT NOT NULL DEFAULT 'false',
    enabled INTEGER NOT NULL DEFAULT 1,
    source_node TEXT NOT NULL DEFAULT '',
    last_applied_state INTEGER NOT NULL DEFAULT -1,
    updated_at TEXT NOT NULL DEFAULT ''
);`);
}

/// Pure @nogc level-window evaluator supporting intraday [start, end), 24-hour (start == end),
/// and overnight midnight-wrapping windows (start > end, e.g. 22:00..06:00).
bool isScheduleWindowActive(int dayMask, int startMinute, int endMinute, int tmWday, int minuteOfDay) pure nothrow @nogc {
    int mask = dayMask & 0x7F;
    if (mask == 0) return false;
    if (tmWday < 0 || tmWday > 6) tmWday = ((tmWday % 7) + 7) % 7;
    if (minuteOfDay < 0) minuteOfDay = 0;
    if (minuteOfDay > 1439) minuteOfDay = 1439;
    if (startMinute < 0) startMinute = 0;
    if (startMinute > 1439) startMinute = 1439;
    if (endMinute < 0) endMinute = 0;
    if (endMinute > 1439) endMinute = 1439;

    if (startMinute == endMinute) {
        return ((mask >> tmWday) & 1) != 0;
    }
    if (startMinute < endMinute) {
        bool dayMatch = ((mask >> tmWday) & 1) != 0;
        return dayMatch && (minuteOfDay >= startMinute) && (minuteOfDay < endMinute);
    }
    // Midnight wrap: e.g. Friday 22:00 .. Saturday 06:00 with day_mask = FRI
    bool eveMatch = (((mask >> tmWday) & 1) != 0) && (minuteOfDay >= startMinute);
    int prevWday = (tmWday + 6) % 7;
    bool mornMatch = (((mask >> prevWday) & 1) != 0) && (minuteOfDay < endMinute);
    return eveMatch || mornMatch;
}

private string inferRuleValueVarType(string v) {
    string low = v.strip().toLower();
    if (low == "true" || low == "false" || low == "on" || low == "off") return "bool";
    try {
        if (low.indexOf('.') >= 0) {
            to!double(low);
            return "float";
        }
        to!long(low);
        return "int";
    } catch (Exception) {}
    return "str";
}

private string normalizeRuleValueForType(string rawVal, string varType) {
    string s = rawVal.strip();
    string low = s.toLower();
    if (varType == "bool") {
        return (low == "true" || low == "1" || low == "on" || low == "yes") ? "true" : "false";
    }
    return s;
}

string ensureRuleTargetGlobalExists(string rawTag, string onVal, string offVal, sqlite3* explicitDb = null) {
    string clean = rawTag.strip();
    if (clean.length > 2 && (clean[0 .. 2] == "g." || clean[0 .. 2] == "G.")) {
        clean = clean[2 .. $].strip();
    }
    if (clean.length == 0) return "";

    string fam, var;
    splitGlobalPath(clean, fam, var);
    int idx = -1;
    if (fam.length > 0 && var.length > 0) {
        idx = getGlobalSlotIndexStrict(fam, var);
    } else if (var.length > 0) {
        idx = getGlobalSlotIndex(var);
        if (idx >= 0) {
            auto m = getGlobalMetaSnapshot(idx);
            fam = normalizeFamilyStr(m.family);
            var = m.name.length ? m.name : var;
        } else {
            fam = "GENERAL";
        }
    }
    if (fam.length == 0) fam = "GENERAL";
    string canonKey = fam ~ "." ~ var;

    if (idx < 0 && g_mech_shm !is null) {
        string vt = inferRuleValueVarType(onVal);
        string initVal = normalizeRuleValueForType(offVal, vt);
        string nowTs = nowTimeStr();
        registerOrUpdateGlobal(
            var,
            vt,
            initVal,
            1,
            "Autonomous Rule Target Tag",
            nowTs,
            initVal,
            0,
            false,
            true,
            fam,
            "private",
            "ANY",
            "BOB_WRITABLE",
            2
        );
        auto insertOnDb = (sqlite3* dbConn) {
            if (dbConn is null) return;
            sqlite3_stmt* ins = null;
            enum string sql = "INSERT OR IGNORE INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) VALUES (?1, ?2, ?3, 1, 'Autonomous Rule Target Tag', ?4, ?3, 0, ?5, 'private', 'ANY', 'BOB_WRITABLE', 2);";
            if (sqlite3_prepare_v2(dbConn, sql.toStringz(), -1, &ins, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(ins);
                sqlite3_bind_text(ins, 1, var.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, vt.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, initVal.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, nowTs.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, fam.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
        };
        if (explicitDb !is null) {
            insertOnDb(explicitDb);
        } else {
            synchronized (g_db_mutex) {
                insertOnDb(g_db);
            }
        }
    }
    return canonKey;
}

void hydrateAutonomousRulesFromDb(sqlite3* db) {
    if (db is null) return;
    ensureAutonomousRulesTableOnDb(db);
    AutonomousRule[] loaded;
    sqlite3_stmt* st = null;
    enum string sql = "SELECT rule_id, rule_name, rule_kind, day_mask, start_minute, end_minute, cond_tag, cond_op, cond_val, target_tag, on_value, off_value, enabled, source_node, updated_at FROM autonomous_rules ORDER BY rule_id ASC;";
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(st);
        while (sqlite3_step(st) == SQLITE_ROW) {
            AutonomousRule r;
            r.rule_id            = colText(st, 0).strip();
            r.rule_name          = colText(st, 1).strip();
            r.rule_kind          = colText(st, 2).strip().toUpper();
            if (r.rule_kind != "TAG_CONDITION") r.rule_kind = "SCHEDULE_WINDOW";
            r.day_mask           = sqlite3_column_int(st, 3) & 0x7F;
            r.start_minute       = sqlite3_column_int(st, 4);
            r.end_minute         = sqlite3_column_int(st, 5);
            r.cond_tag           = colText(st, 6).strip();
            r.cond_op            = colText(st, 7).strip();
            r.cond_val           = sqlite3_column_double(st, 8);
            r.target_tag         = colText(st, 9).strip();
            r.on_value           = colText(st, 10).strip();
            r.off_value          = colText(st, 11).strip();
            r.enabled            = sqlite3_column_int(st, 12) != 0;
            r.source_node        = colText(st, 13).strip();
            r.updated_at         = colText(st, 14).strip();
            // Always initialize RAM state to -1 on boot/hydrate so power recovery immediately asserts current window state!
            r.last_applied_state = -1;
            if (r.rule_id.length > 0 && r.target_tag.length > 0) {
                loaded ~= r;
            }
        }
    }
    foreach (ref r; loaded) {
        r.target_tag = ensureRuleTargetGlobalExists(r.target_tag, r.on_value, r.off_value, db);
    }
    auto m = ensureAutonomousRulesMutex();
    if (m !is null) {
        synchronized (m) { g_autonomous_rules = loaded; }
    } else {
        g_autonomous_rules = loaded;
    }
}

private bool evalTagCondition(string rawTag, string op, double rhs) {
    if (g_mech_shm is null || rawTag.length == 0) return false;
    string clean = rawTag.strip();
    if (clean.length > 2 && (clean[0 .. 2] == "g." || clean[0 .. 2] == "G.")) clean = clean[2 .. $].strip();
    string fam, var;
    splitGlobalPath(clean, fam, var);
    int idx = (fam.length > 0 && var.length > 0) ? getGlobalSlotIndexStrict(fam, var) : getGlobalSlotIndex(var);
    if (idx < 0) return false;

    double numVal = 0.0;
    long intVal = 0;
    char[240] sbuf;
    shmReadSlotSnapshot(&g_mech_shm.globals[idx], numVal, intVal, sbuf);
    string vt = getGlobalMetaSnapshot(idx).var_type_str;
    double lhs = (vt == "float") ? numVal : cast(double)intVal;
    if (!isFinite(lhs)) lhs = 0.0;

    switch (op.strip()) {
        case "==": case "=": return fabs(lhs - rhs) <= 1e-6;
        case "!=": case "<>": return fabs(lhs - rhs) > 1e-6;
        case ">":  return lhs > rhs;
        case ">=": return lhs >= rhs;
        case "<":  return lhs < rhs;
        case "<=": return lhs <= rhs;
        default:   return fabs(lhs - rhs) <= 1e-6;
    }
}

int evaluateAutonomousRulesForLocalTime(int tmWday, int minuteOfDay, bool forceReassert = false) {
    if (g_mech_shm is null) return 0;
    auto m = ensureAutonomousRulesMutex();
    if (m is null) return 0;

    struct PendingAssertion {
        string ruleId;
        string targetTag;
        string valStr;
        int newState;
    }
    PendingAssertion[] updates;

    synchronized (m) {
        for (size_t i = 0; i < g_autonomous_rules.length; i++) {
            auto r = &g_autonomous_rules[i];
            if (!r.enabled || r.target_tag.length == 0) continue;

            bool active = false;
            if (r.rule_kind == "TAG_CONDITION") {
                active = evalTagCondition(r.cond_tag, r.cond_op, r.cond_val);
            } else {
                active = isScheduleWindowActive(r.day_mask, r.start_minute, r.end_minute, tmWday, minuteOfDay);
            }

            int desired = active ? 1 : 0;
            if (forceReassert || r.last_applied_state != desired) {
                r.last_applied_state = desired;
                string rawVal = active ? r.on_value : r.off_value;
                updates ~= PendingAssertion(r.rule_id, r.target_tag, rawVal, desired);
            }
        }
    }

    foreach (ref u; updates) {
        string fam, var;
        splitGlobalPath(u.targetTag, fam, var);
        int idx = (fam.length > 0 && var.length > 0) ? getGlobalSlotIndexStrict(fam, var) : getGlobalSlotIndex(u.targetTag);
        string vt = (idx >= 0) ? getGlobalMetaSnapshot(idx).var_type_str : inferRuleValueVarType(u.valStr);
        string normVal = normalizeRuleValueForType(u.valStr, vt);
        setGlobalValueFromString(u.targetTag, normVal);

        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE autonomous_rules SET last_applied_state=?1 WHERE rule_id=?2;", -1, &st, null) == SQLITE_OK) {
                    scope(exit) sqlite3_finalize(st);
                    sqlite3_bind_int(st, 1, u.newState);
                    sqlite3_bind_text(st, 2, u.ruleId.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                }
            }
        }
    }
    if (updates.length > 0) {
        import net.http_core : invalidateCachedStateAndTelemetry;
        invalidateCachedStateAndTelemetry();
    }
    return cast(int)updates.length;
}

/// 1 Hz local evaluator called from main.d maintenance loop (and immediately on boot/rule install).
int evaluateAutonomousRulesTick1Hz(time_t wallEpochOverride = 0, bool forceReassert = false) {
    time_t nowSec = (wallEpochOverride > 0) ? wallEpochOverride : time(null);
    tm localTm;
    if (localtime_r(&nowSec, &localTm) is null) return 0;
    int wday = localTm.tm_wday;
    int minOfDay = localTm.tm_hour * 60 + localTm.tm_min;
    return evaluateAutonomousRulesForLocalTime(wday, minOfDay, forceReassert);
}

JSONValue ruleToJson(const ref AutonomousRule r) {
    JSONValue o = parseJSON("{}");
    o["rule_id"]            = JSONValue(r.rule_id);
    o["rule_name"]          = JSONValue(r.rule_name);
    o["rule_kind"]          = JSONValue(r.rule_kind);
    o["day_mask"]           = JSONValue(r.day_mask);
    o["start_minute"]       = JSONValue(r.start_minute);
    o["end_minute"]         = JSONValue(r.end_minute);
    o["cond_tag"]           = JSONValue(r.cond_tag);
    o["cond_op"]            = JSONValue(r.cond_op);
    o["cond_val"]           = JSONValue(isFinite(r.cond_val) ? r.cond_val : 0.0);
    o["target_tag"]         = JSONValue(r.target_tag);
    o["on_value"]           = JSONValue(r.on_value);
    o["off_value"]          = JSONValue(r.off_value);
    o["enabled"]            = JSONValue(r.enabled);
    o["source_node"]        = JSONValue(r.source_node);
    o["last_applied_state"] = JSONValue(r.last_applied_state);
    o["updated_at"]         = JSONValue(r.updated_at);
    return o;
}

JSONValue listAutonomousRulesJson() {
    JSONValue[] arr;
    auto m = ensureAutonomousRulesMutex();
    if (m !is null) {
        synchronized (m) {
            foreach (ref r; g_autonomous_rules) arr ~= ruleToJson(r);
        }
    }
    JSONValue root = parseJSON("{}");
    root["ok"]    = JSONValue(true);
    root["rules"] = JSONValue(arr);
    return root;
}

bool upsertAutonomousRule(AutonomousRule r, out AutonomousRule savedOut, out string errMsg) {
    errMsg = "";
    r.rule_id = r.rule_id.strip();
    if (r.rule_id.length == 0) {
        r.rule_id = format("rule_%x", monotonicNs() & 0xFFFFFFFFFFFFUL);
    }
    r.rule_kind = r.rule_kind.strip().toUpper();
    if (r.rule_kind != "SCHEDULE_WINDOW" && r.rule_kind != "TAG_CONDITION") {
        errMsg = "Unsupported rule_kind '" ~ r.rule_kind ~ "' (expected SCHEDULE_WINDOW or TAG_CONDITION)";
        return false;
    }
    if (r.day_mask < 0 || r.day_mask > 127) {
        errMsg = "day_mask must be in 0..127 (bits 0..6 = Sun..Sat)";
        return false;
    }
    if (r.start_minute < 0 || r.start_minute > 1439 || r.end_minute < 0 || r.end_minute > 1439) {
        errMsg = "start_minute and end_minute must be in 0..1439";
        return false;
    }
    if (r.target_tag.strip().length == 0) {
        errMsg = "target_tag is required";
        return false;
    }
    if (r.on_value.strip().length == 0) r.on_value = "true";
    if (r.off_value.strip().length == 0) r.off_value = "false";
    if (r.rule_name.strip().length == 0) r.rule_name = r.rule_id;
    r.updated_at = nowTimeStr();
    r.target_tag = ensureRuleTargetGlobalExists(r.target_tag, r.on_value, r.off_value);
    r.last_applied_state = -1; // Force immediate level evaluation on install/update!

    synchronized (g_db_mutex) {
        if (g_db is null) {
            errMsg = "Active SQLite cartridge unavailable";
            return false;
        }
        ensureAutonomousRulesTableOnDb(g_db);
        sqlite3_stmt* st = null;
        enum string sql = `INSERT INTO autonomous_rules (rule_id, rule_name, rule_kind, day_mask, start_minute, end_minute, cond_tag, cond_op, cond_val, target_tag, on_value, off_value, enabled, source_node, last_applied_state, updated_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, -1, ?15)
ON CONFLICT(rule_id) DO UPDATE SET rule_name=excluded.rule_name, rule_kind=excluded.rule_kind, day_mask=excluded.day_mask, start_minute=excluded.start_minute, end_minute=excluded.end_minute, cond_tag=excluded.cond_tag, cond_op=excluded.cond_op, cond_val=excluded.cond_val, target_tag=excluded.target_tag, on_value=excluded.on_value, off_value=excluded.off_value, enabled=excluded.enabled, source_node=excluded.source_node, last_applied_state=-1, updated_at=excluded.updated_at;`;
        if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
            errMsg = "Failed preparing autonomous_rules upsert";
            return false;
        }
        scope(exit) sqlite3_finalize(st);
        sqlite3_bind_text(st, 1, r.rule_id.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 2, r.rule_name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 3, r.rule_kind.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(st, 4, r.day_mask);
        sqlite3_bind_int(st, 5, r.start_minute);
        sqlite3_bind_int(st, 6, r.end_minute);
        sqlite3_bind_text(st, 7, r.cond_tag.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 8, r.cond_op.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_double(st, 9, isFinite(r.cond_val) ? r.cond_val : 0.0);
        sqlite3_bind_text(st, 10, r.target_tag.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 11, r.on_value.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 12, r.off_value.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(st, 13, r.enabled ? 1 : 0);
        sqlite3_bind_text(st, 14, r.source_node.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 15, r.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
        if (sqlite3_step(st) != SQLITE_DONE) {
            errMsg = "Failed writing autonomous_rules row";
            return false;
        }
    }

    auto m = ensureAutonomousRulesMutex();
    if (m !is null) {
        synchronized (m) {
            bool replaced = false;
            for (size_t i = 0; i < g_autonomous_rules.length; i++) {
                if (g_autonomous_rules[i].rule_id == r.rule_id) {
                    g_autonomous_rules[i] = r;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) g_autonomous_rules ~= r;
        }
    }
    // Immediately evaluate against current local wall clock on install
    evaluateAutonomousRulesTick1Hz();

    savedOut = r;
    if (m !is null) {
        synchronized (m) {
            foreach (ref cur; g_autonomous_rules) {
                if (cur.rule_id == r.rule_id) { savedOut = cur; break; }
            }
        }
    }
    return true;
}

bool deleteAutonomousRuleById(string ruleId, out int deletedCount) {
    deletedCount = 0;
    string id = ruleId.strip();
    if (id.length == 0) return false;

    synchronized (g_db_mutex) {
        if (g_db is null) return false;
        ensureAutonomousRulesTableOnDb(g_db);
        if (id == "*") {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM autonomous_rules;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_step(st);
                deletedCount = sqlite3_changes(g_db);
            }
        } else {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM autonomous_rules WHERE rule_id=?1;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, id.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(st);
                deletedCount = sqlite3_changes(g_db);
            }
        }
    }

    auto m = ensureAutonomousRulesMutex();
    if (m !is null) {
        synchronized (m) {
            if (id == "*") {
                g_autonomous_rules = [];
            } else {
                AutonomousRule[] kept;
                foreach (ref r; g_autonomous_rules) {
                    if (r.rule_id != id) kept ~= r;
                }
                g_autonomous_rules = kept;
            }
        }
    }
    return deletedCount > 0 || id == "*";
}
