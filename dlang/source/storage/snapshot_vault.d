module storage.snapshot_vault;

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import core.stdc.string : strlen, memcpy;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, startsWith, endsWith, indexOf, replace, join;
import std.conv : to, octal;
import std.math : isFinite;
import std.json;
import std.format : format;
import std.file : exists, readText, write, copy, remove, dirEntries, SpanMode, getSize, isDir, mkdirRecurse;
import std.path : baseName, dirName, buildPath, buildNormalizedPath;
import std.digest.sha : sha1Of, sha256Of, SHA256, toHexString;
import std.digest.hmac : HMAC;
import std.process : execute, executeShell, pipeProcess, Redirect, wait;
import core.stdc.stdio : rename;
import core.sys.posix.strings : strncasecmp;
import core.sys.posix.fcntl : open, fcntl, F_SETFD, FD_CLOEXEC, O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC, F_GETFL, F_SETFL, O_RDWR, O_NOCTTY, O_NONBLOCK;
import core.sys.posix.sys.stat : chmod, fchmod, stat_t, stat;
import core.sys.posix.sys.socket;
import core.sys.posix.netinet.in_;
import core.sys.posix.arpa.inet : inet_addr, inet_pton;
import core.sys.posix.netdb : gethostbyname;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT, POLLERR, POLLHUP, POLLNVAL;
import core.sys.posix.unistd : posixClose = close, posixRead = read, posixWrite = write, posixFsync = fsync;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import shm_gvl;
import control_loops;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import scheduler;
import webapp_hmi;
import process_mapper;
import storage.schema_migrate;
import storage.cartridge_hydrate;
import storage.historian_outbox;

bool sqliteBackupConnToFile(sqlite3* srcDb, string destPath, out string errOut) {
    errOut = "";
    if (srcDb is null || destPath.strip().length == 0) {
        errOut = "Invalid source DB or destination path";
        return false;
    }
    string tmpPath = destPath ~ ".bak_tmp";
    try {
        if (exists(tmpPath)) remove(tmpPath);
        if (exists(tmpPath ~ "-wal")) remove(tmpPath ~ "-wal");
        if (exists(tmpPath ~ "-shm")) remove(tmpPath ~ "-shm");
    } catch (Exception) {}

    int preFd = open(tmpPath.toStringz(), O_CREAT | O_WRONLY | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (preFd < 0) {
        errOut = "Cannot create backup staging file";
        return false;
    }
    fchmod(preFd, octal!600);
    posixClose(preFd);

    sqlite3* dstDb = null;
    if (sqlite3_open(tmpPath.toStringz(), &dstDb) != SQLITE_OK || dstDb is null) {
        if (dstDb !is null) sqlite3_close(dstDb);
        try { if (exists(tmpPath)) remove(tmpPath); } catch (Exception) {}
        errOut = "sqlite3_open failed on backup staging file";
        return false;
    }

    execSql(dstDb, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;");
    sqlite3_backup* pBak = sqlite3_backup_init(dstDb, "main", srcDb, "main");
    if (pBak is null) {
        auto ep = sqlite3_errmsg(dstDb);
        errOut = ep !is null ? fromStringz(ep).idup : "sqlite3_backup_init failed";
        sqlite3_close(dstDb);
        try { if (exists(tmpPath)) remove(tmpPath); } catch (Exception) {}
        return false;
    }
    int stepRc = sqlite3_backup_step(pBak, -1);
    int finRc  = sqlite3_backup_finish(pBak);
    sqlite3_close(dstDb);

    if (stepRc != SQLITE_DONE || finRc != SQLITE_OK) {
        try { if (exists(tmpPath)) remove(tmpPath); } catch (Exception) {}
        errOut = format("SQLite online backup failed (step=%d, finish=%d)", stepRc, finRc);
        return false;
    }

    int syncFd = open(tmpPath.toStringz(), O_RDONLY | LINUX_O_CLOEXEC);
    if (syncFd >= 0) {
        posixFsync(syncFd);
        posixClose(syncFd);
    }
    chmod(tmpPath.toStringz(), octal!600);
    if (rename(tmpPath.toStringz(), destPath.toStringz()) != 0) {
        try { if (exists(tmpPath)) remove(tmpPath); } catch (Exception) {}
        errOut = "Atomic rename of SQLite backup failed";
        return false;
    }
    enforceStrictSqlitePerms(destPath);
    return true;
}

bool sqliteBackupActiveDbToFile(string destPath, out string errOut) {
    errOut = "";
    if (g_db_mutex is null) {
        errOut = "DB mutex uninitialized";
        return false;
    }
    synchronized (g_db_mutex) {
        if (g_db is null) {
            errOut = "Active cartridge DB not open";
            return false;
        }
        return sqliteBackupConnToFile(g_db, destPath, errOut);
    }
}

bool sqliteRestoreFileToActiveDb(string srcPath, out string errOut) {
    errOut = "";
    if (!exists(srcPath)) {
        errOut = "Backup file does not exist: " ~ srcPath;
        return false;
    }
    if (g_db_mutex is null) {
        errOut = "DB mutex uninitialized";
        return false;
    }
    synchronized (g_db_mutex) {
        if (g_db is null) {
            errOut = "Active cartridge DB not open";
            return false;
        }
        sqlite3* srcDb = null;
        if (sqlite3_open_v2(srcPath.toStringz(), &srcDb, SQLITE_OPEN_READONLY, null) != SQLITE_OK || srcDb is null) {
            if (srcDb !is null) sqlite3_close(srcDb);
            errOut = "Failed to open backup SQLite file";
            return false;
        }
        scope(exit) sqlite3_close(srcDb);
        sqlite3_backup* pBak = sqlite3_backup_init(g_db, "main", srcDb, "main");
        if (pBak is null) {
            errOut = "sqlite3_backup_init restore failed";
            return false;
        }
        int stepRc = sqlite3_backup_step(pBak, -1);
        int finRc  = sqlite3_backup_finish(pBak);
        if (stepRc != SQLITE_DONE || finRc != SQLITE_OK) {
            errOut = format("SQLite restore failed (step=%d, finish=%d)", stepRc, finRc);
            return false;
        }
        enforceStrictSqlitePerms(g_active_cartridge_path);
        return true;
    }
}

/// Strict SQLite header + `PRAGMA quick_check` validation (read-only, zero file mutation).
bool isSqliteCartridgeHealthy(string dbPath) nothrow {
    try {
        if (dbPath.length == 0 || !exists(dbPath) || isDir(dbPath)) return false;
        ulong sz = getSize(dbPath);
        if (sz < 100UL) return false;

        int fd = open(dbPath.toStringz(), O_RDONLY | LINUX_O_CLOEXEC);
        if (fd < 0) return false;
        ubyte[16] hdr = 0;
        auto nRead = posixRead(fd, hdr.ptr, hdr.length);
        posixClose(fd);
        if (nRead != 16) return false;
        static immutable ubyte[16] SQLITE3_MAGIC = cast(immutable(ubyte)[16])"SQLite format 3\0";
        for (size_t i = 0; i < 16; ++i) {
            if (hdr[i] != SQLITE3_MAGIC[i]) return false;
        }

        sqlite3* db = null;
        if (sqlite3_open_v2(dbPath.toStringz(), &db, SQLITE_OPEN_READONLY, null) != SQLITE_OK || db is null) {
            if (db !is null) sqlite3_close(db);
            return false;
        }
        scope(exit) sqlite3_close(db);
        sqlite3_busy_timeout(db, 2_000);

        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &st, null) != SQLITE_OK || st is null) {
            return false;
        }
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) != SQLITE_ROW) return false;
        auto pTxt = sqlite3_column_text(st, 0);
        if (pTxt is null) return false;
        string chk = fromStringz(cast(const(char)*)pTxt).idup.strip().toLower();
        return chk == "ok";
    } catch (Throwable) {
        return false;
    }
}

/// Detect a truncated/corrupted SQLite cartridge header or B-tree and deterministically restore
/// the exact byte-for-byte image from `<dbPath>.bak` or the newest valid `.bak` in `backupFallbackDir`.
bool verifyOrRecoverCartridgeFromBak(
    string dbPath,
    string backupFallbackDir,
    out bool outRecovered,
    out string outUsedBakPath,
    out string outErr
) nothrow {
    outRecovered   = false;
    outUsedBakPath = "";
    outErr         = "";
    try {
        if (dbPath.length == 0 || !exists(dbPath)) return true;
        if (isSqliteCartridgeHealthy(dbPath)) return true;

        string[] candidates;
        string adjBak = dbPath ~ ".bak";
        if (exists(adjBak)) candidates ~= adjBak;

        if (backupFallbackDir.length > 0 && exists(backupFallbackDir) && isDir(backupFallbackDir)) {
            import std.algorithm : sort;
            string[] dirBaks;
            foreach (de; dirEntries(backupFallbackDir, SpanMode.shallow)) {
                if (!de.isDir && de.name.endsWith(".bak")) {
                    dirBaks ~= de.name;
                }
            }
            sort!"a > b"(dirBaks);
            candidates ~= dirBaks;
        }

        string chosenBak = "";
        foreach (cand; candidates) {
            if (isSqliteCartridgeHealthy(cand)) {
                chosenBak = cand;
                break;
            }
        }
        if (chosenBak.length == 0) {
            outErr = "Corrupted SQLite cartridge and no valid .bak snapshot found";
            return false;
        }

        import std.file : readBytes = read;
        auto rawImg = cast(const(ubyte)[])readBytes(chosenBak);
        if (rawImg.length < 100) {
            outErr = "Selected .bak image unexpectedly short";
            return false;
        }

        // Quarantine corrupted file and scrub stale WAL/SHM sidecars before atomic byte-exact replacement
        string corruptPath = dbPath ~ ".corrupt";
        try { if (exists(corruptPath)) remove(corruptPath); } catch (Exception) {}
        rename(dbPath.toStringz(), corruptPath.toStringz());
        foreach (sfx; ["-wal", "-shm", "-journal"]) {
            try { if (exists(dbPath ~ sfx)) remove(dbPath ~ sfx); } catch (Exception) {}
        }

        string tmpPath = dbPath ~ ".recover_tmp";
        int outFd = open(tmpPath.toStringz(), O_CREAT | O_WRONLY | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
        if (outFd < 0) {
            outErr = "Cannot open recovery staging file";
            return false;
        }
        fchmod(outFd, octal!600);
        size_t written = 0;
        while (written < rawImg.length) {
            auto nw = posixWrite(outFd, rawImg.ptr + written, rawImg.length - written);
            if (nw <= 0) {
                posixClose(outFd);
                try { remove(tmpPath); } catch (Exception) {}
                outErr = "Short write during .bak recovery";
                return false;
            }
            written += cast(size_t)nw;
        }
        posixFsync(outFd);
        posixClose(outFd);
        chmod(tmpPath.toStringz(), octal!600);
        if (rename(tmpPath.toStringz(), dbPath.toStringz()) != 0) {
            try { remove(tmpPath); } catch (Exception) {}
            outErr = "Atomic rename failed during .bak recovery";
            return false;
        }
        enforceStrictSqlitePerms(dbPath);
        outRecovered   = true;
        outUsedBakPath = chosenBak;
        return true;
    } catch (Throwable t) {
        outErr = "Exception during .bak recovery";
        return false;
    }
}


void flushDataFramesAndIForestLocked(sqlite3* db) {
    if (db is null) return;
    ensureDataPrimMutex();
    synchronized (g_data_prim_mutex) {
        for (size_t i = 0; i < g_dataframes.length; i++) {
            if (!g_dataframes[i].dirty) continue;
            try {
                JSONValue[] colsArr;
                foreach (cn; g_dataframes[i].col_names) colsArr ~= JSONValue(cn);
                JSONValue[] typesArr;
                foreach (ct; g_dataframes[i].col_types) typesArr ~= JSONValue(ct);
                JSONValue[] rowsArr;
                JSONValue[] strRowsArr;
                for (int r = 0; r < g_dataframes[i].row_count; r++) {
                    int rIdx = (g_dataframes[i].start_idx + r) & 2047;
                    JSONValue[] rCells;
                    foreach (v; g_dataframes[i].rows[rIdx]) rCells ~= JSONValue(v);
                    rowsArr ~= JSONValue(rCells);
                    JSONValue[] sCells;
                    foreach (sv; g_dataframes[i].str_rows[rIdx]) sCells ~= JSONValue(sv);
                    strRowsArr ~= JSONValue(sCells);
                }
                string colsStr = JSONValue(colsArr).toString();
                string typesStr = JSONValue(typesArr).toString();
                string rowsStr = JSONValue(rowsArr).toString();
                string strRowsStr = JSONValue(strRowsArr).toString();
                string ts = g_dataframes[i].updated_at.length > 0 ? g_dataframes[i].updated_at : nowTimeStr();
                sqlite3_stmt* stmt = null;
                string sql = "INSERT INTO sys_dataframes (name, columns_json, rows_json, updated_at, family, max_rows, col_types_json, str_rows_json, description) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) ON CONFLICT(name) DO UPDATE SET columns_json=excluded.columns_json, rows_json=excluded.rows_json, updated_at=excluded.updated_at, family=excluded.family, max_rows=excluded.max_rows, col_types_json=excluded.col_types_json, str_rows_json=excluded.str_rows_json, description=excluded.description;";
                if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                    sqlite3_bind_text(stmt, 1, g_dataframes[i].name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 2, colsStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 3, rowsStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 4, ts.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 5, g_dataframes[i].family.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(stmt, 6, g_dataframes[i].max_rows);
                    sqlite3_bind_text(stmt, 7, typesStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 8, strRowsStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 9, g_dataframes[i].description.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(stmt);
                    sqlite3_finalize(stmt);
                }
            } catch (Exception) {}
            g_dataframes[i].dirty = false;
        }

        for (size_t i = 0; i < g_iforest_models.length; i++) {
            if (!g_iforest_models[i].dirty) continue;
            try {
                JSONValue mj = parseJSON("{}");
                mj["sample_size"] = JSONValue(g_iforest_models[i].sample_size);
                JSONValue[] colsArr;
                foreach (cn; g_iforest_models[i].col_names) colsArr ~= JSONValue(cn);
                mj["col_names"] = JSONValue(colsArr);
                JSONValue[] treesArr;
                foreach (ref tree; g_iforest_models[i].trees) {
                    JSONValue[] tNodes;
                    foreach (ref n; tree) {
                        JSONValue[] nArr = [
                            JSONValue(n.split_col),
                            JSONValue(n.split_val),
                            JSONValue(n.left),
                            JSONValue(n.right),
                            JSONValue(n.leaf_size),
                            JSONValue(n.col_min),
                            JSONValue(n.col_max)
                        ];
                        tNodes ~= JSONValue(nArr);
                    }
                    treesArr ~= JSONValue(tNodes);
                }
                mj["trees"] = JSONValue(treesArr);
                string modStr = mj.toString();
                string ts = g_iforest_models[i].updated_at.length ? g_iforest_models[i].updated_at : nowTimeStr();
                sqlite3_stmt* stmt = null;
                string sql = "INSERT INTO sys_iforest_models (df_name, model_json, updated_at) VALUES (?1, ?2, ?3) ON CONFLICT(df_name) DO UPDATE SET model_json=excluded.model_json, updated_at=excluded.updated_at;";
                if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
                    sqlite3_bind_text(stmt, 1, g_iforest_models[i].df_name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 2, modStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(stmt, 3, ts.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(stmt);
                    sqlite3_finalize(stmt);
                }
            } catch (Exception) {}
            g_iforest_models[i].dirty = false;
        }
    }
}


// -------------------------------------------------------------------------
// Audit Pass 2: Lock-ordering fix for the SQLite flushers.
// The previous implementation held g_db_mutex while acquiring g_block_mutex,
// g_task_mutex and g_ctrl_mutex (db -> domain), while HTTP routes such as
// /api/block/assign_task, /api/task/grid_row, /api/block/reorder and
// /api/task/save hold a domain lock and call saveBlockToDb()/saveTaskToDb()
// (domain -> db). A Save click overlapping the 3 s flush deadlocked the main
// maintenance loop AND every Master Task thread (executeBlockByName needs
// g_block_mutex) -> relays frozen in their last state.
// Now each domain is snapshotted under its own lock (never nested inside
// g_db_mutex) and only the plain-data snapshot is written under g_db_mutex.
// -------------------------------------------------------------------------
private struct GlobalFlushRow {
    string name;
    string var_type;
    string value_str;
    int persistent;
    string description;
    string initial_value;
    int stale_timeout_ms;
    string family;
    string access_scope;
    string writer_owner;
    string bob_exposure;
    int bob_min_tier;
    bool definition_only; // Pass 3: volatile global -> insert definition row once, never update values
}

private struct BlockTeleFlushRow {
    string name;
    string last_run;
    string last_status;
    string last_output;
    double last_duration_ms;
    long run_count;
    string block_type;
    bool faulted;
    string last_error;
}

private struct BlockBlobFlushRow {
    string name;
    ubyte[] compiled_blob;
    string abi_tag;
    string compiled_sig;
    string code;
    string block_type;
}

private struct TaskFlushRow {
    string task_name;
    double last_cycle_ms;
    long cycle_count;
    string last_run;
    int consec_faults;
    int overrun_count;
    string status;
}

private struct CtrlFlushRow {
    string card_id;
    string run_state;
    double elapsed_sec;
    double last_pv;
    double last_sp;
    double last_output;
    string updated_at;
}

/// Snapshot dirty retentive globals under g_gvl_mutex. When `onlyIfChanged` is true the
/// caller is persistRetainedGlobalsToSqlite (value-compare); otherwise dirty/new flags win.
private GlobalFlushRow[] snapshotDirtyGlobalsForFlush() {
    GlobalFlushRow[] rows;
    if (g_mech_shm is null) return rows;
    synchronized (g_gvl_mutex) {
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) rwm.writer.lock();
        scope(exit) if (rwm !is null) rwm.writer.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        char[240] sbuf;
        for (uint i = 0; i < count; i++) {
            auto slot = &g_mech_shm.globals[i];
            if (slot.persistent == 0) {
                // SHM Volatile global: values stay strictly in /dev/shm/mech_gvl (zero SQLite value
                // writes). Pass 3: but its DEFINITION row is inserted once, so it hydrates at boot in
                // creation order (stable slot index) instead of being re-created at the end of the
                // slot table by the block compiler (which shifted slots and forced an ldc2 recompile).
                if (!g_global_meta[i].in_db && g_global_meta[i].name.length > 0) {
                    shmReadSlotStr(slot, sbuf.ptr, sbuf.sizeof);
                    string vDef = fromStringz(sbuf.ptr).idup;
                    rows ~= GlobalFlushRow(
                        g_global_meta[i].name,
                        g_global_meta[i].var_type_str,
                        vDef,
                        0,
                        g_global_meta[i].description,
                        g_global_meta[i].initial_value,
                        g_global_meta[i].stale_timeout_ms,
                        normalizeFamilyStr(g_global_meta[i].family),
                        normalizeAccessScope(g_global_meta[i].access_scope),
                        normalizeWriterOwnerStr(g_global_meta[i].writer_owner),
                        normalizeGlobalBobExposure(g_global_meta[i].bob_exposure),
                        clampGlobalBobMinTier(g_global_meta[i].bob_min_tier),
                        true
                    );
                    g_global_meta[i].in_db = true;
                }
                slot.dirty = 0;
                g_global_meta[i].is_new_for_db = false;
                continue;
            }
            shmReadSlotStr(slot, sbuf.ptr, sbuf.sizeof);
            string vs = fromStringz(sbuf.ptr).idup;
            if (slot.dirty == 0 && !g_global_meta[i].is_new_for_db && vs == g_global_meta[i].last_persisted_val) continue;
            rows ~= GlobalFlushRow(
                g_global_meta[i].name,
                g_global_meta[i].var_type_str,
                vs,
                slot.persistent,
                g_global_meta[i].description,
                g_global_meta[i].initial_value,
                g_global_meta[i].stale_timeout_ms,
                normalizeFamilyStr(g_global_meta[i].family),
                normalizeAccessScope(g_global_meta[i].access_scope),
                normalizeWriterOwnerStr(g_global_meta[i].writer_owner),
                normalizeGlobalBobExposure(g_global_meta[i].bob_exposure),
                clampGlobalBobMinTier(g_global_meta[i].bob_min_tier),
                false
            );
            slot.dirty = 0;
            g_global_meta[i].is_new_for_db = false;
            g_global_meta[i].in_db = true;
            g_global_meta[i].last_persisted_val = vs;
        }
    }
    return rows;
}

/// Must be called with g_db_mutex held (inside an open transaction).
private void writeGlobalFlushRowsLocked(GlobalFlushRow[] rows) {
    if (rows.length == 0 || g_db is null) return;
    sqlite3_stmt* upStmt = null;
    string sql = "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13) ON CONFLICT(family, name) DO UPDATE SET var_type=excluded.var_type, value_str=excluded.value_str, persistent=excluded.persistent, updated_at=excluded.updated_at, access_scope=excluded.access_scope, writer_owner=excluded.writer_owner, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier;";
    if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &upStmt, null) != SQLITE_OK) return;
    scope(exit) sqlite3_finalize(upStmt);
    sqlite3_stmt* defStmt = null;
    string defSql = "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13) ON CONFLICT(family, name) DO NOTHING;";
    if (sqlite3_prepare_v2(g_db, defSql.toStringz(), -1, &defStmt, null) != SQLITE_OK) defStmt = null;
    scope(exit) { if (defStmt !is null) sqlite3_finalize(defStmt); }
    string ts = nowTimeStr();
    foreach (ref r; rows) {
        if (r.name.length == 0) continue;
        string asc = normalizeAccessScope(r.access_scope);
        string wOwn = normalizeWriterOwnerStr(r.writer_owner);
        string bExp = normalizeGlobalBobExposure(r.bob_exposure);
        int bTier = clampGlobalBobMinTier(r.bob_min_tier);
        if (r.definition_only) {
            if (defStmt is null) continue;
            sqlite3_reset(defStmt);
            sqlite3_bind_text(defStmt, 1, r.name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 2, r.var_type.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 3, r.value_str.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(defStmt, 4, 0);
            sqlite3_bind_text(defStmt, 5, r.description.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 6, ts.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 7, r.initial_value.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(defStmt, 8, r.stale_timeout_ms);
            sqlite3_bind_text(defStmt, 9, r.family.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 10, asc.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 11, wOwn.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(defStmt, 12, bExp.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(defStmt, 13, bTier);
            sqlite3_step(defStmt);
            continue;
        }
        sqlite3_reset(upStmt);
        sqlite3_bind_text(upStmt, 1, r.name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 2, r.var_type.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 3, r.value_str.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(upStmt, 4, r.persistent);
        sqlite3_bind_text(upStmt, 5, r.description.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 6, ts.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 7, r.initial_value.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(upStmt, 8, r.stale_timeout_ms);
        sqlite3_bind_text(upStmt, 9, r.family.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 10, asc.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 11, wOwn.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(upStmt, 12, bExp.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(upStmt, 13, bTier);
        sqlite3_step(upStmt);
    }
}

private bool anyRetainedDataPrimDirty() {
    ensureDataPrimMutex();
    synchronized (g_data_prim_mutex) {
        foreach (ref df; g_dataframes) {
            if (df.dirty) return true;
        }
        foreach (ref m; g_iforest_models) {
            if (m.dirty) return true;
        }
    }
    return false;
}

void persistRetainedGlobalsToSqlite() {
    if (g_db is null || g_mech_shm is null) return;
    auto globRows = snapshotDirtyGlobalsForFlush();
    if (globRows.length == 0 && !anyRetainedDataPrimDirty()) return;
    synchronized (g_db_mutex) {
        if (g_db is null) return;
        execSql(g_db, "BEGIN IMMEDIATE;");
        writeGlobalFlushRowsLocked(globRows);
        flushDataFramesAndIForestLocked(g_db);
        execSql(g_db, "COMMIT;");
    }
}

void flushDirtyRuntimeToSqlite() {
    if (g_db is null || g_mech_shm is null) return;

    // Flush any deferred MechLink / Mech-Mini manifest & alias runtime syncs first (acquires their own locks -> g_db_mutex cleanly)
    {
        import hal.hal_mechlink : flushPendingMechLinkDbSync;
        import hal.hal_mech_mini : flushPendingMechMiniDbSync;
        flushPendingMechLinkDbSync(null);
        flushPendingMechMiniDbSync(null);
    }

    // Phase 1: snapshot every dirty runtime domain under its OWN lock (no nesting)
    auto globRows = snapshotDirtyGlobalsForFlush();

    BlockTeleFlushRow[] teleRows;
    BlockBlobFlushRow[] blobRows;
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (g_blocks[i].dirty_telemetry) {
                teleRows ~= BlockTeleFlushRow(g_blocks[i].name, g_blocks[i].last_run, g_blocks[i].last_status,
                    g_blocks[i].last_output, g_blocks[i].last_duration_ms, g_blocks[i].run_count,
                    normalizeBlockType(g_blocks[i].block_type), g_blocks[i].faulted, g_blocks[i].last_error);
                g_blocks[i].dirty_telemetry = false;
            }
            if (g_blocks[i].blob_dirty) {
                blobRows ~= BlockBlobFlushRow(g_blocks[i].name, g_blocks[i].compiled_blob, g_blocks[i].abi_tag,
                    g_blocks[i].compiled_sig, g_blocks[i].code, normalizeBlockType(g_blocks[i].block_type));
                g_blocks[i].blob_dirty = false;
            }
        }
    }

    TaskFlushRow[] taskRows;
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            if (!g_tasks[i].dirty_telemetry) continue;
            taskRows ~= TaskFlushRow(g_tasks[i].task_name, g_tasks[i].last_cycle_ms, g_tasks[i].cycle_count,
                g_tasks[i].last_run, g_tasks[i].consec_faults, g_tasks[i].overrun_count, g_tasks[i].status);
            g_tasks[i].dirty_telemetry = false;
        }
    }

    CtrlFlushRow[] ctrlRows;
    synchronized (g_ctrl_mutex) {
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (!g_controllers[i].dirty) continue;
            ctrlRows ~= CtrlFlushRow(g_controllers[i].card_id, g_controllers[i].run_state, g_controllers[i].elapsed_sec,
                g_controllers[i].last_pv, g_controllers[i].last_sp, g_controllers[i].last_output, g_controllers[i].updated_at);
            g_controllers[i].dirty = false;
        }
    }

    FlightRecording[] flightRows;
    synchronized (g_gvl_mutex) {
        for (size_t i = 0; i < g_flight_recordings.length; i++) {
            if (g_flight_recordings[i].synced) continue;
            flightRows ~= g_flight_recordings[i];
            g_flight_recordings[i].synced = true;
        }
    }

    // Phase 2: write the plain-data snapshot under g_db_mutex only
    synchronized (g_db_mutex) {
        if (g_db is null) return;
        execSql(g_db, "BEGIN IMMEDIATE;");

        // 1. Dirty persistent (RETAINED) globals & newly auto-registered globals
        writeGlobalFlushRowsLocked(globRows);

        // 2. Dirty block telemetry & compiled_blob (+ compile signature digest)
        if (teleRows.length > 0) {
            sqlite3_stmt* blkStmt = null;
            string sql = "UPDATE logic_blocks SET last_run=?1, last_status=?2, last_output=?3, last_duration_ms=?4, run_count=?5, block_type=?6, faulted=?7, last_error=?8 WHERE name=?9;";
            if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &blkStmt, null) == SQLITE_OK) {
                scope(exit) if (blkStmt !is null) sqlite3_finalize(blkStmt);
                foreach (ref r; teleRows) {
                    sqlite3_reset(blkStmt);
                    sqlite3_bind_text(blkStmt, 1, r.last_run.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blkStmt, 2, r.last_status.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blkStmt, 3, r.last_output.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_double(blkStmt, 4, isFinite(r.last_duration_ms) ? r.last_duration_ms : 0.0);
                    sqlite3_bind_int64(blkStmt, 5, r.run_count);
                    sqlite3_bind_text(blkStmt, 6, r.block_type.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(blkStmt, 7, r.faulted ? 1 : 0);
                    sqlite3_bind_text(blkStmt, 8, r.last_error.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blkStmt, 9, r.name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(blkStmt);
                }
            }
        }
        if (blobRows.length > 0) {
            sqlite3_stmt* blobStmt = null;
            string bsql = "UPDATE logic_blocks SET compiled_blob=?1, abi_tag=?2, code=?3, block_type=?4, compiled_sig=?5 WHERE name=?6;";
            if (sqlite3_prepare_v2(g_db, bsql.toStringz(), -1, &blobStmt, null) == SQLITE_OK) {
                scope(exit) if (blobStmt !is null) sqlite3_finalize(blobStmt);
                foreach (ref r; blobRows) {
                    sqlite3_reset(blobStmt);
                    if (r.compiled_blob.length > 0) {
                        sqlite3_bind_blob(blobStmt, 1, r.compiled_blob.ptr, cast(int)r.compiled_blob.length, SQLITE_TRANSIENT);
                    } else {
                        sqlite3_bind_null(blobStmt, 1);
                    }
                    sqlite3_bind_text(blobStmt, 2, r.abi_tag.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blobStmt, 3, r.code.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blobStmt, 4, r.block_type.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blobStmt, 5, r.compiled_sig.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(blobStmt, 6, r.name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(blobStmt);
                }
            }
        }

        // 3. Dirty task counters
        if (taskRows.length > 0) {
            sqlite3_stmt* tStmt = null;
            string sql = "UPDATE plc_tasks SET last_cycle_ms=?1, cycle_count=?2, last_run=?3, consec_faults=?4, overrun_count=?5, status=?6 WHERE task_name=?7;";
            if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &tStmt, null) == SQLITE_OK) {
                scope(exit) if (tStmt !is null) sqlite3_finalize(tStmt);
                foreach (ref r; taskRows) {
                    sqlite3_reset(tStmt);
                    sqlite3_bind_double(tStmt, 1, isFinite(r.last_cycle_ms) ? r.last_cycle_ms : 0.0);
                    sqlite3_bind_int64(tStmt, 2, r.cycle_count);
                    sqlite3_bind_text(tStmt, 3, r.last_run.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(tStmt, 4, r.consec_faults);
                    sqlite3_bind_int(tStmt, 5, r.overrun_count);
                    sqlite3_bind_text(tStmt, 6, r.status.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(tStmt, 7, r.task_name.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(tStmt);
                }
            }
        }

        // 4. Dirty control cards
        if (ctrlRows.length > 0) {
            sqlite3_stmt* cStmt = null;
            string sql = "UPDATE sys_controllers SET run_state=?1, elapsed_sec=?2, last_pv=?3, last_sp=?4, last_output=?5, updated_at=?6 WHERE card_id=?7;";
            if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &cStmt, null) == SQLITE_OK) {
                scope(exit) if (cStmt !is null) sqlite3_finalize(cStmt);
                foreach (ref r; ctrlRows) {
                    sqlite3_reset(cStmt);
                    sqlite3_bind_text(cStmt, 1, r.run_state.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_double(cStmt, 2, isFinite(r.elapsed_sec) ? r.elapsed_sec : 0.0);
                    sqlite3_bind_double(cStmt, 3, isFinite(r.last_pv) ? r.last_pv : 0.0);
                    sqlite3_bind_double(cStmt, 4, isFinite(r.last_sp) ? r.last_sp : 0.0);
                    sqlite3_bind_double(cStmt, 5, isFinite(r.last_output) ? r.last_output : 0.0);
                    sqlite3_bind_text(cStmt, 6, r.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(cStmt, 7, r.card_id.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(cStmt);
                }
            }
        }

        // 5. Dirty retained DataFrames & Isolation Forest models + legacy flight_recorder snapshots
        flushDataFramesAndIForestLocked(g_db);
        if (flightRows.length > 0) {
            sqlite3_stmt* frStmt = null;
            enum string frSql = "INSERT INTO flight_recorder (timestamp, fault_source, fault_message, snapshot_json) VALUES (?1, ?2, ?3, ?4);";
            if (sqlite3_prepare_v2(g_db, frSql.toStringz(), -1, &frStmt, null) == SQLITE_OK && frStmt !is null) {
                scope(exit) sqlite3_finalize(frStmt);
                for (ptrdiff_t fi = cast(ptrdiff_t)flightRows.length - 1; fi >= 0; --fi) {
                    auto r = &flightRows[fi];
                    string snapStr = r.snapshot_json.type != JSONType.null_ ? r.snapshot_json.toString() : "{}";
                    sqlite3_reset(frStmt);
                    sqlite3_bind_text(frStmt, 1, r.timestamp.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(frStmt, 2, r.fault_source.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(frStmt, 3, r.fault_message.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(frStmt, 4, snapStr.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(frStmt);
                }
            }
        }

        // 6. Pass 4: Periodic ring-buffer pruning & WAL checkpointing for 365-day continuous operation
        static __gshared ulong s_flush_ticks = 0;
        s_flush_ticks++;
        bool doMaint = (s_flush_ticks % 100 == 0);
        if (doMaint) {
            execSql(g_db, "DELETE FROM execution_logs WHERE id NOT IN (SELECT id FROM execution_logs ORDER BY id DESC LIMIT 1000);");
            execSql(g_db, "DELETE FROM security_logs WHERE id NOT IN (SELECT id FROM security_logs ORDER BY id DESC LIMIT 1000);");
            execSql(g_db, "DELETE FROM flight_recorder WHERE id NOT IN (SELECT id FROM flight_recorder ORDER BY id DESC LIMIT 100);");
            execSql(g_db, "DELETE FROM block_revisions WHERE id NOT IN (SELECT id FROM block_revisions ORDER BY id DESC LIMIT 2000);");
        }

        execSql(g_db, "COMMIT;");
        if (doMaint) {
            execSql(g_db, "PRAGMA wal_checkpoint(TRUNCATE);");
        }
    }
}

void saveBlockToDb(const ref LogicBlock b, string oldName = "") {
    if (g_db is null) return;
    string bid = b.block_id.strip().length > 0 ? b.block_id.strip() : generateBlockId();
    string cleanOld = oldName.strip();
    synchronized (g_db_mutex) {
        if (cleanOld.length > 0 && cleanOld.toLower() != b.name.toLower()) {
            sqlite3_stmt* dStmt = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM logic_blocks WHERE lower(name)=lower(?1) AND lower(name)!=lower(?2);", -1, &dStmt, null) == SQLITE_OK) {
                sqlite3_bind_text(dStmt, 1, cleanOld.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(dStmt, 2, b.name.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(dStmt);
                sqlite3_finalize(dStmt);
            }
            sqlite3_stmt* rStmt = null;
            if (sqlite3_prepare_v2(g_db, "UPDATE block_revisions SET block_name=?1 WHERE lower(block_name)=lower(?2);", -1, &rStmt, null) == SQLITE_OK) {
                sqlite3_bind_text(rStmt, 1, b.name.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(rStmt, 2, cleanOld.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(rStmt);
                sqlite3_finalize(rStmt);
            }
        }
        if (bid.length > 0) {
            sqlite3_stmt* idDelStmt = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM logic_blocks WHERE block_id=?1 AND lower(name)!=lower(?2);", -1, &idDelStmt, null) == SQLITE_OK) {
                sqlite3_bind_text(idDelStmt, 1, bid.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(idDelStmt, 2, b.name.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(idDelStmt);
                sqlite3_finalize(idDelStmt);
            }
        }
        sqlite3_stmt* stmt = null;
        string sql = `INSERT INTO logic_blocks (name, block_type, family, category, parent_block, params_spec, task_name, task_order, trigger_mode, enabled, description, code, current_rev, last_author, last_run, last_status, last_output, last_duration_ms, run_count, params_json, compiled_blob, abi_tag, params, compiled_sig, block_id, allow_remote_rpc, faulted, last_error, bob_exposure, bob_min_tier, bob_require_confirm, bob_spoken_alias, execution_class)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, ?33)
ON CONFLICT(name) DO UPDATE SET block_type=excluded.block_type, family=excluded.family, category=excluded.category, parent_block=excluded.parent_block, params_spec=excluded.params_spec, task_name=excluded.task_name, task_order=excluded.task_order, trigger_mode=excluded.trigger_mode, enabled=excluded.enabled, description=excluded.description, code=excluded.code, current_rev=excluded.current_rev, last_author=excluded.last_author, last_run=excluded.last_run, last_status=excluded.last_status, last_output=excluded.last_output, last_duration_ms=excluded.last_duration_ms, run_count=excluded.run_count, params_json=excluded.params_json, compiled_blob=excluded.compiled_blob, abi_tag=excluded.abi_tag, params=excluded.params, compiled_sig=excluded.compiled_sig, block_id=excluded.block_id, allow_remote_rpc=excluded.allow_remote_rpc, faulted=excluded.faulted, last_error=excluded.last_error, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier, bob_require_confirm=excluded.bob_require_confirm, bob_spoken_alias=excluded.bob_spoken_alias, execution_class=excluded.execution_class;`;
        if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, b.name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 2, normalizeBlockType(b.block_type).toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 3, b.family.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 4, b.category.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 5, b.parent_block.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 6, b.params_spec.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 7, b.task_name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 8, b.task_order);
            sqlite3_bind_text(stmt, 9, b.trigger_mode.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 10, b.enabled ? 1 : 0);
            sqlite3_bind_text(stmt, 11, b.description.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 12, b.code.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 13, b.current_rev);
            sqlite3_bind_text(stmt, 14, b.last_author.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 15, b.last_run.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 16, b.last_status.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 17, b.last_output.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 18, b.last_duration_ms);
            sqlite3_bind_int64(stmt, 19, b.run_count);
            sqlite3_bind_text(stmt, 20, b.params_json.toStringz(), -1, SQLITE_TRANSIENT);
            if (b.compiled_blob.length > 0) {
                sqlite3_bind_blob(stmt, 21, b.compiled_blob.ptr, cast(int)b.compiled_blob.length, SQLITE_TRANSIENT);
            } else {
                sqlite3_bind_null(stmt, 21);
            }
            sqlite3_bind_text(stmt, 22, b.abi_tag.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 23, b.params.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 24, b.compiled_sig.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 25, bid.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 26, b.allow_remote_rpc ? 1 : 0);
            sqlite3_bind_int(stmt, 27, b.faulted ? 1 : 0);
            sqlite3_bind_text(stmt, 28, b.last_error.toStringz(), -1, SQLITE_TRANSIENT);
            string normBobExp = normalizeBlockBobExposure(b.bob_exposure);
            sqlite3_bind_text(stmt, 29, normBobExp.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 30, clampBlockBobMinTier(b.bob_min_tier));
            sqlite3_bind_int(stmt, 31, b.bob_require_confirm ? 1 : 0);
            sqlite3_bind_text(stmt, 32, b.bob_spoken_alias.toStringz(), -1, SQLITE_TRANSIENT);
            string normExecCls = normalizeBlockExecutionClass(b.execution_class);
            sqlite3_bind_text(stmt, 33, normExecCls.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(stmt);
            sqlite3_finalize(stmt);
        }
    }
    bumpScheduleGen();
}

void cascadeBlockRename(string oldName, string newName) {
    string cleanOld = oldName.strip();
    string cleanNew = newName.strip();
    if (cleanOld.length == 0 || cleanNew.length == 0 || cleanOld.toLower() == cleanNew.toLower()) return;
    string oldLow = cleanOld.toLower();

    // 1. Update in-memory g_blocks (parent_block) and g_revisions (block_name)
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (g_blocks[i].parent_block.strip().toLower() == oldLow) {
                g_blocks[i].parent_block = cleanNew;
            }
        }
        for (size_t i = 0; i < g_revisions.length; i++) {
            if (g_revisions[i].block_name.strip().toLower() == oldLow) {
                g_revisions[i].block_name = cleanNew;
            }
        }
    }

    // 2. Update Master Tasks (on_fault_block)
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            if (g_tasks[i].on_fault_block.strip().toLower() == oldLow) {
                g_tasks[i].on_fault_block = cleanNew;
            }
        }
    }

    // 3. Update Watchers (target_block)
    synchronized (g_gvl_mutex) {
        for (size_t i = 0; i < g_watchers.length; i++) {
            if (g_watchers[i].target_block.strip().toLower() == oldLow) {
                g_watchers[i].target_block = cleanNew;
            }
        }
    }

    // 4. Update HAL I/O Points (target_block)
    synchronized (g_hal_mutex) {
        for (size_t i = 0; i < g_io_points.length; i++) {
            if (g_io_points[i].target_block.strip().toLower() == oldLow) {
                g_io_points[i].target_block = cleanNew;
            }
        }
    }

    // 5. Update Geofences (on_enter_block, on_exit_block)
    synchronized (g_db_mutex) {
        for (size_t i = 0; i < g_geofences.length; i++) {
            if (g_geofences[i].on_enter_block.strip().toLower() == oldLow) {
                g_geofences[i].on_enter_block = cleanNew;
            }
            if (g_geofences[i].on_exit_block.strip().toLower() == oldLow) {
                g_geofences[i].on_exit_block = cleanNew;
            }
        }
    }

    // 6. Update HMI widgets (target_block, on_block, off_block, fn_block, on_target_block, off_target_block, etc.)
    bool hmiChanged = false;
    JSONValue hmiSnap;
    static immutable string[12] hmiBlockKeys = [
        "target_block", "on_block", "off_block", "fn_block",
        "on_target_block", "off_target_block", "inc_target_block", "dec_target_block",
        "hand_target_block", "auto_target_block", "block_name", "action_block"
    ];
    synchronized (g_hmi_mutex) {
        try {
            if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                auto wArr = g_hmi_cfg["widgets"].array;
                for (size_t i = 0; i < wArr.length; i++) {
                    if (wArr[i].type != JSONType.object) continue;
                    foreach (k; hmiBlockKeys) {
                        if (k in wArr[i] && wArr[i][k].type == JSONType.string && wArr[i][k].str.strip().toLower() == oldLow) {
                            wArr[i][k] = JSONValue(cleanNew);
                            hmiChanged = true;
                        }
                    }
                }
                if (hmiChanged) {
                    g_hmi_cfg["widgets"] = JSONValue(wArr);
                    g_hmi_cfg["updated_at"] = JSONValue(nowTimeStr());
                    hmiSnap = g_hmi_cfg;
                }
            }
        } catch (Exception) {}
    }

    // 7. Update Process Mapper step rpc_command references
    ensureProcessMapperMutex();
    ProcessDef[] dirtyProcs;
    synchronized (g_proc_mutex) {
        for (size_t pIdx = 0; pIdx < g_processes.length; pIdx++) {
            bool procChanged = false;
            for (size_t sIdx = 0; sIdx < g_processes[pIdx].steps.length; sIdx++) {
                string cmd = g_processes[pIdx].steps[sIdx].rpc_command.strip();
                if (cmd.toLower() == oldLow) {
                    g_processes[pIdx].steps[sIdx].rpc_command = cleanNew;
                    procChanged = true;
                } else if (cmd.toLower().startsWith(oldLow ~ "(")) {
                    g_processes[pIdx].steps[sIdx].rpc_command = cleanNew ~ cmd[cleanOld.length .. $];
                    procChanged = true;
                }
            }
            if (procChanged) {
                g_processes[pIdx].updated_at = nowTimeStr();
                dirtyProcs ~= g_processes[pIdx];
            }
        }
    }
    foreach (ref dp; dirtyProcs) {
        persistProcessDefToSqlite(dp);
    }

    // 8. Persist updated references in SQLite (domain locks already released — no lock-order inversion)
    if (g_db !is null) {
        synchronized (g_db_mutex) {
            static immutable string[6] updateSqls = [
                "UPDATE logic_blocks SET parent_block=?1 WHERE lower(parent_block)=lower(?2);",
                "UPDATE plc_tasks SET on_fault_block=?1 WHERE lower(on_fault_block)=lower(?2);",
                "UPDATE sys_watchers SET target_block=?1 WHERE lower(target_block)=lower(?2);",
                "UPDATE hal_io_points SET target_block=?1 WHERE lower(target_block)=lower(?2);",
                "UPDATE sys_geofences SET on_enter_block=?1 WHERE lower(on_enter_block)=lower(?2);",
                "UPDATE sys_geofences SET on_exit_block=?1 WHERE lower(on_exit_block)=lower(?2);"
            ];
            foreach (usql; updateSqls) {
                sqlite3_stmt* uStmt = null;
                if (sqlite3_prepare_v2(g_db, usql.toStringz(), -1, &uStmt, null) == SQLITE_OK) {
                    sqlite3_bind_text(uStmt, 1, cleanNew.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(uStmt, 2, cleanOld.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(uStmt);
                    sqlite3_finalize(uStmt);
                }
            }
            if (hmiChanged) {
                saveHmiConfigRow(g_db, hmiSnap);
            }
        }
    }
    bumpScheduleGen();
}

void saveTaskToDb(const ref PlcTask t) {
    if (g_db is null) return;
    synchronized (g_db_mutex) {
        sqlite3_stmt* stmt = null;
        string sql = `INSERT INTO plc_tasks (task_name, interval_ms, display_unit, schedule_at, priority, enabled, description, last_cycle_ms, cycle_count, last_run, max_consec_faults, consec_faults, on_fault_block, overrun_count, status, cpu_core, owned_families)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)
ON CONFLICT(task_name) DO UPDATE SET interval_ms=excluded.interval_ms, display_unit=excluded.display_unit, schedule_at=excluded.schedule_at, priority=excluded.priority, enabled=excluded.enabled, description=excluded.description, last_cycle_ms=excluded.last_cycle_ms, max_consec_faults=excluded.max_consec_faults, consec_faults=excluded.consec_faults, on_fault_block=excluded.on_fault_block, overrun_count=excluded.overrun_count, status=excluded.status, cpu_core=excluded.cpu_core, owned_families=excluded.owned_families;`;
        if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, t.task_name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 2, t.interval_ms);
            sqlite3_bind_text(stmt, 3, t.display_unit.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 4, t.schedule_at.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 5, t.priority);
            sqlite3_bind_int(stmt, 6, t.enabled ? 1 : 0);
            sqlite3_bind_text(stmt, 7, t.description.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 8, t.last_cycle_ms);
            sqlite3_bind_int64(stmt, 9, t.cycle_count);
            sqlite3_bind_text(stmt, 10, t.last_run.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 11, t.max_consec_faults);
            sqlite3_bind_int(stmt, 12, t.consec_faults);
            sqlite3_bind_text(stmt, 13, t.on_fault_block.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 14, t.overrun_count);
            sqlite3_bind_text(stmt, 15, t.status.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 16, t.cpu_core);
            sqlite3_bind_text(stmt, 17, t.owned_families.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(stmt);
            sqlite3_finalize(stmt);
        }
    }
    bumpScheduleGen();
}

void saveControlCardToDb(const ref ControlCard c) {
    if (g_db is null) return;
    synchronized (g_db_mutex) {
        sqlite3_stmt* stmt = null;
        string sql = `INSERT INTO sys_controllers (card_id, name, card_type, description, unit, enabled, pv_global, sp_global, out_global, time_unit, waypoints_json, assurance_max_dev, run_state, elapsed_sec, kp, ki, kd, direction, out_min, out_max, deadband, rise_rate_per_sec, fall_rate_per_sec, curve_mode, window_sec, min_on_sec, min_off_sec, min_dwell_sec, last_pv, last_sp, last_output, updated_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32)
ON CONFLICT(card_id) DO UPDATE SET name=excluded.name, card_type=excluded.card_type, description=excluded.description, unit=excluded.unit, enabled=excluded.enabled, pv_global=excluded.pv_global, sp_global=excluded.sp_global, out_global=excluded.out_global, time_unit=excluded.time_unit, waypoints_json=excluded.waypoints_json, assurance_max_dev=excluded.assurance_max_dev, run_state=excluded.run_state, elapsed_sec=excluded.elapsed_sec, kp=excluded.kp, ki=excluded.ki, kd=excluded.kd, direction=excluded.direction, out_min=excluded.out_min, out_max=excluded.out_max, deadband=excluded.deadband, rise_rate_per_sec=excluded.rise_rate_per_sec, fall_rate_per_sec=excluded.fall_rate_per_sec, curve_mode=excluded.curve_mode, window_sec=excluded.window_sec, min_on_sec=excluded.min_on_sec, min_off_sec=excluded.min_off_sec, min_dwell_sec=excluded.min_dwell_sec, updated_at=excluded.updated_at;`;
        if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
            sqlite3_bind_text(stmt, 1, c.card_id.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 2, c.name.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 3, c.card_type.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 4, c.description.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 5, c.unit.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(stmt, 6, c.enabled ? 1 : 0);
            sqlite3_bind_text(stmt, 7, c.pv_global.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 8, c.sp_global.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 9, c.out_global.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 10, c.time_unit.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 11, c.waypoints_json.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 12, c.assurance_max_dev);
            sqlite3_bind_text(stmt, 13, c.run_state.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 14, c.elapsed_sec);
            sqlite3_bind_double(stmt, 15, c.kp);
            sqlite3_bind_double(stmt, 16, c.ki);
            sqlite3_bind_double(stmt, 17, c.kd);
            sqlite3_bind_text(stmt, 18, c.direction.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 19, c.out_min);
            sqlite3_bind_double(stmt, 20, c.out_max);
            sqlite3_bind_double(stmt, 21, c.deadband);
            sqlite3_bind_double(stmt, 22, c.rise_rate_per_sec);
            sqlite3_bind_double(stmt, 23, c.fall_rate_per_sec);
            sqlite3_bind_text(stmt, 24, c.curve_mode.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(stmt, 25, c.window_sec);
            sqlite3_bind_double(stmt, 26, c.min_on_sec);
            sqlite3_bind_double(stmt, 27, c.min_off_sec);
            sqlite3_bind_double(stmt, 28, c.min_dwell_sec);
            sqlite3_bind_double(stmt, 29, c.last_pv);
            sqlite3_bind_double(stmt, 30, c.last_sp);
            sqlite3_bind_double(stmt, 31, c.last_output);
            sqlite3_bind_text(stmt, 32, c.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(stmt);
            sqlite3_finalize(stmt);
        }
    }
    bumpScheduleGen();
}


// =========================================================================
// ENGINEER-PROGRAMMABLE SYSTEM & DEVICE HEALTH SDK EXPORTS (extern(C))
// =========================================================================

export extern(C) double mech_hal_ram_mb() nothrow @nogc {
    return readProcessRssMbFast();
}

export extern(C) double mech_hal_ram_limit_mb() nothrow @nogc {
    return g_sys_ram_limit_mb;
}

export extern(C) double mech_hal_uptime_ms() nothrow @nogc {
    return getServiceUptimeMs();
}

export extern(C) void mech_hal_safe_off() nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    forceAllOutputsSafeOff();
}

private __gshared shared(bool) g_restart_service_in_progress = false;

export extern(C) void mech_hal_restart_service() nothrow {
    import core.atomic : cas;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    // 1. Always immediately drive all physical outputs to safe 0
    forceAllOutputsSafeOff();
    if (!cas(&g_restart_service_in_progress, false, true)) return;
    try {
        g_cyclic_enabled = false;
        auto closer = new Thread({
            detachCurrentThread();
            try {
                persistRetainedGlobalsToSqlite();
                flushDirtyRuntimeToSqlite();
                synchronized (g_db_mutex) {
                    if (g_db !is null) {
                        execSql(g_db, "PRAGMA wal_checkpoint(TRUNCATE);");
                    }
                }
            } catch (Throwable) {}
            try { Thread.sleep(dur!"msecs"(150)); } catch (Throwable) {}
            import core.sys.posix.unistd : _exit;
            _exit(0);
        });
        closer.isDaemon = true;
        closer.start();
    } catch (Throwable) {}
}

