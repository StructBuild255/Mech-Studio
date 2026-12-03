module storage.cli_admin_tools;

import etc.c.sqlite3;
import core.stdc.stdio : rename;
import core.sys.posix.fcntl : open, O_WRONLY, O_CREAT, O_TRUNC;
import core.sys.posix.grp : getgrnam;
import core.sys.posix.pwd : getpwnam;
import core.sys.posix.sys.stat : stat_t, stat, chmod, fchmod;
import core.sys.posix.unistd : close, write, fsync, geteuid, getpid, chown, fchown, uid_t, gid_t;
import std.conv : to, octal;
import std.datetime : Clock, SysTime;
import std.file : exists, isFile, isDir, mkdirRecurse, read, readText, remove, rmdirRecurse, thisExePath;
import std.format : format;
import std.path : buildPath, buildNormalizedPath, dirName;
import std.process : spawnProcess, wait, Config;
import std.stdio : writeln, writefln, stderr, stdout;
import std.string : strip, split, splitLines, startsWith, indexOf, join, toLower, toStringz, fromStringz;

import shm_gvl : monotonicNs, LINUX_O_CLOEXEC;
import storage.schema_migrate : PBKDF2_ITERATIONS, pbkdf2HmacSha256Hex, decodeHexBytes,
    generateCsprngHex, WORKSPACE_ROOT;

private void safeRemoveTree(string p) nothrow {
    try {
        if (p.length > 0 && exists(p)) rmdirRecurse(p);
    } catch (Throwable) {}
}

private string utcIsoStampStr() {
    auto u = Clock.currTime().toUTC();
    return format("%04d-%02d-%02d %02d:%02d:%02d UTC", u.year, cast(int)u.month, u.day, u.hour, u.minute, u.second);
}

private string localHmsStr() {
    auto t = Clock.currTime();
    return format("%02d:%02d:%02d", t.hour, t.minute, t.second);
}

private string hashPasswdWithSalt(string password, string saltHexIn, out string saltHexOut) {
    saltHexOut = saltHexIn.length > 0 ? saltHexIn.toLower() : generateCsprngHex(16).toLower();
    ubyte[] saltBytes = decodeHexBytes(saltHexOut);
    string dkHex = pbkdf2HmacSha256Hex(password, saltBytes, PBKDF2_ITERATIONS);
    return format("pbkdf2_sha256$%u$%s$%s", PBKDF2_ITERATIONS, saltHexOut, dkHex);
}

private bool atomicWriteModeFile(string path, const(ubyte)[] data, uint modeOctal, bool chownRootMech = false, bool chownMechUser = false) {
    try {
        string parent = dirName(buildNormalizedPath(path));
        if (parent.length > 0 && !exists(parent)) {
            mkdirRecurse(parent);
        }
        string tmpPath = path ~ ".cli_tmp";
        int fd = open(tmpPath.toStringz(), O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, modeOctal);
        if (fd < 0) return false;
        fchmod(fd, modeOctal);
        if (geteuid() == 0) {
            if (chownRootMech) {
                auto gr = getgrnam("mech");
                if (gr !is null) fchown(fd, 0, gr.gr_gid);
            } else if (chownMechUser) {
                auto pw = getpwnam("mech-studio");
                if (pw is null) pw = getpwnam("mech");
                auto gr = getgrnam("mech");
                if (pw !is null) {
                    fchown(fd, pw.pw_uid, gr !is null ? gr.gr_gid : pw.pw_gid);
                }
            }
        }
        size_t off = 0;
        while (off < data.length) {
            auto n = write(fd, data.ptr + off, data.length - off);
            if (n <= 0) break;
            off += cast(size_t)n;
        }
        fsync(fd);
        close(fd);
        if (off != data.length) {
            try { remove(tmpPath); } catch (Exception) {}
            return false;
        }
        chmod(tmpPath.toStringz(), modeOctal);
        if (rename(tmpPath.toStringz(), path.toStringz()) != 0) {
            try { remove(tmpPath); } catch (Exception) {}
            return false;
        }
        chmod(path.toStringz(), modeOctal);
        return true;
    } catch (Throwable) {
        return false;
    }
}

private void chownDbIfRoot(string dbPath) {
    if (geteuid() != 0) return;
    auto pw = getpwnam("mech-studio");
    if (pw is null) pw = getpwnam("mech");
    auto gr = getgrnam("mech");
    if (pw !is null) {
        chown(dbPath.toStringz(), pw.pw_uid, gr !is null ? gr.gr_gid : pw.pw_gid);
    }
}

private string colStr(sqlite3_stmt* st, int col) {
    auto p = sqlite3_column_text(st, col);
    if (p is null) return "";
    return fromStringz(cast(const(char)*)p).idup;
}

private string[] writeCredentialsFiles(string username, string password, string dbPath, string etcCredsPath) {
    string[] written;
    string body = format(
        "# Mech-Studio Local Web IDE (:12000) Admin Credentials\n" ~
        "# Rotate anytime with: sudo mech-studio-passwd %s <new-password>\n" ~
        "username=%s\npassword=%s\nupdated_at=%s\n",
        username, username, password, utcIsoStampStr()
    );
    const(ubyte)[] raw = cast(const(ubyte)[])body;

    string dbDir = dirName(buildNormalizedPath(dbPath));
    if (dbDir.length > 0 && exists(dbDir) && isDir(dbDir)) {
        string localCred = buildPath(dbDir, ".initial_admin_credentials");
        if (atomicWriteModeFile(localCred, raw, octal!600, false, true)) {
            written ~= localCred;
        }
    }
    if (etcCredsPath.length > 0) {
        if (atomicWriteModeFile(etcCredsPath, raw, octal!640, true, false)) {
            written ~= etcCredsPath;
        }
    }
    return written;
}

// ============================================================================
// 1. mech-studio-passwd (--cli-passwd)
// ============================================================================

int setStudioAdminPasswordOnDb(
    string username,
    string password,
    string dbPath = "/var/lib/mech/mech-studio/mech_studio.sqlite",
    string etcCredsPath = "/etc/mech/studio-admin.credentials",
    bool restartService = true
) {
    string cleanUser = username.strip();
    if (cleanUser.length == 0) {
        stderr.writeln("[mech-studio-passwd] ERROR: username cannot be empty.");
        return 1;
    }
    if (password.length < 4) {
        stderr.writeln("[mech-studio-passwd] ERROR: password must be at least 4 characters.");
        return 1;
    }
    if (!exists(dbPath) || !isFile(dbPath)) {
        stderr.writefln("[mech-studio-passwd] ERROR: database not found: %s", dbPath);
        return 1;
    }

    string saltHex;
    string pwHash = hashPasswdWithSalt(password, "", saltHex);
    string nowStr = localHmsStr();

    sqlite3* db = null;
    if (sqlite3_open(dbPath.toStringz(), &db) != SQLITE_OK || db is null) {
        if (db !is null) sqlite3_close(db);
        stderr.writefln("[mech-studio-passwd] ERROR: failed to open database: %s", dbPath);
        return 1;
    }
    sqlite3_busy_timeout(db, 10_000);
    scope(exit) sqlite3_close(db);

    sqlite3_exec(db, `CREATE TABLE IF NOT EXISTS sys_users (
        username TEXT PRIMARY KEY,
        password_hash TEXT,
        salt TEXT,
        role TEXT DEFAULT 'OPERATOR',
        theme TEXT DEFAULT 'dark',
        created_at TEXT,
        last_login TEXT,
        failed_attempts INTEGER DEFAULT 0,
        max_attempts INTEGER DEFAULT 5,
        locked INTEGER DEFAULT 0
    );`, null, null, null);
    sqlite3_exec(db, `CREATE TABLE IF NOT EXISTS sys_kv (
        key TEXT PRIMARY KEY,
        val TEXT
    );`, null, null, null);

    bool userExists = false;
    {
        sqlite3_stmt* chk = null;
        if (sqlite3_prepare_v2(db, "SELECT username FROM sys_users WHERE username = ?1;", -1, &chk, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(chk);
            sqlite3_bind_text(chk, 1, cleanUser.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(chk) == SQLITE_ROW) userExists = true;
        }
    }

    if (userExists) {
        sqlite3_stmt* up = null;
        if (sqlite3_prepare_v2(db,
            "UPDATE sys_users SET password_hash=?1, salt=?2, role='ADMIN', failed_attempts=0, locked=0 WHERE username=?3;",
            -1, &up, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(up);
            sqlite3_bind_text(up, 1, pwHash.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(up, 2, saltHex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(up, 3, cleanUser.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(up);
        }
    } else {
        sqlite3_stmt* ins = null;
        if (sqlite3_prepare_v2(db,
            "INSERT INTO sys_users (username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked) VALUES (?1, ?2, ?3, 'ADMIN', 'dark', ?4, ?4, 0, 5, 0);",
            -1, &ins, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(ins);
            sqlite3_bind_text(ins, 1, cleanUser.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(ins, 2, pwHash.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(ins, 3, saltHex.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(ins, 4, nowStr.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(ins);
        }
    }

    {
        sqlite3_stmt* kv = null;
        if (sqlite3_prepare_v2(db, "INSERT INTO sys_kv (key, val) VALUES ('require_ui_login', 'true') ON CONFLICT(key) DO UPDATE SET val='true';", -1, &kv, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(kv);
            sqlite3_step(kv);
        }
    }

    chmod(dbPath.toStringz(), octal!600);
    chownDbIfRoot(dbPath);
    string[] written = writeCredentialsFiles(cleanUser, password, dbPath, etcCredsPath);

    bool restarted = false;
    if (restartService && exists("/run/systemd/system") && isDir("/run/systemd/system")) {
        try {
            auto pid = spawnProcess(["systemctl", "try-restart", "mech-studio.service"], null, Config.none);
            restarted = (wait(pid) == 0);
        } catch (Exception) {}
    }

    writefln("[mech-studio-passwd] Updated ADMIN user '%s' in %s (unlocked, PBKDF2-SHA256 100k).", cleanUser, dbPath);
    foreach (p; written) {
        writefln("  Credentials saved -> %s", p);
    }
    if (restartService) {
        writefln("  Service reload    -> %s", restarted ? "mech-studio.service restarted" : "skipped (service not active)");
    }
    stdout.flush();
    return 0;
}

private int runPasswdSelfTest() {
    string fixedSalt = "00112233445566778899aabbccddeeff";
    string s1;
    string h1 = hashPasswdWithSalt("bench_pass_2026", fixedSalt, s1);
    if (s1 != fixedSalt) return 1;
    auto parts = h1.split("$");
    if (parts.length != 4 || parts[0] != "pbkdf2_sha256" || parts[1] != "100000" || parts[2] != fixedSalt || parts[3].length != 64) {
        return 1;
    }

    string tmp = format("/tmp/mech_passwd_selftest_%u_%u", cast(uint)getpid(), monotonicNs());
    mkdirRecurse(buildPath(tmp, "var"));
    scope(exit) safeRemoveTree(tmp);

    string dbPath  = buildPath(tmp, "var", "mech_studio.sqlite");
    string etcCred = buildPath(tmp, "etc", "studio-admin.credentials");
    {
        sqlite3* c = null;
        if (sqlite3_open(dbPath.toStringz(), &c) != SQLITE_OK || c is null) return 1;
        scope(exit) sqlite3_close(c);
        sqlite3_exec(c, "CREATE TABLE sys_users (username TEXT PRIMARY KEY, password_hash TEXT, salt TEXT, role TEXT, theme TEXT, created_at TEXT, last_login TEXT, failed_attempts INTEGER, max_attempts INTEGER, locked INTEGER);", null, null, null);
        sqlite3_exec(c, "INSERT INTO sys_users VALUES ('admin', 'old', 'oldsalt', 'OPERATOR', 'dark', '00:00:00', '00:00:00', 5, 5, 1);", null, null, null);
    }

    if (setStudioAdminPasswordOnDb("admin", "NewBenchSecret42!", dbPath, etcCred, false) != 0) return 1;

    {
        sqlite3* chk = null;
        if (sqlite3_open(dbPath.toStringz(), &chk) != SQLITE_OK || chk is null) return 1;
        scope(exit) sqlite3_close(chk);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(chk, "SELECT password_hash, salt, role, failed_attempts, locked FROM sys_users WHERE username='admin';", -1, &st, null) != SQLITE_OK) return 1;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) != SQLITE_ROW) return 1;
        string pwh  = colStr(st, 0);
        string salt = colStr(st, 1);
        string role = colStr(st, 2);
        int fa      = sqlite3_column_int(st, 3);
        int lck     = sqlite3_column_int(st, 4);
        if (!pwh.startsWith("pbkdf2_sha256$100000$") || salt.length != 32 || role != "ADMIN" || fa != 0 || lck != 0) return 1;
    }

    stat_t stEtc, stLoc;
    string localCred = buildPath(dirName(dbPath), ".initial_admin_credentials");
    if (!exists(etcCred) || stat(etcCred.toStringz(), &stEtc) != 0 || (stEtc.st_mode & octal!777) != octal!640) return 1;
    if (!exists(localCred) || stat(localCred.toStringz(), &stLoc) != 0 || (stLoc.st_mode & octal!777) != octal!600) return 1;
    string txt = readText(etcCred);
    if (txt.indexOf("username=admin") < 0 || txt.indexOf("password=NewBenchSecret42!") < 0) return 1;

    writeln("[PASS] mech-studio-passwd --selftest verified PBKDF2-SHA256 hash, unlock & 0640/0600 credentials.");
    stdout.flush();
    return 0;
}

int runCliPasswd(string[] args) {
    string dbPath       = "/var/lib/mech/mech-studio/mech_studio.sqlite";
    string credsFile    = "/etc/mech/studio-admin.credentials";
    bool generate       = false;
    bool noRestart      = false;
    bool selfTest       = false;
    string[] positional;

    for (size_t i = 0; i < args.length; ++i) {
        string a = args[i];
        if (a == "--selftest") {
            selfTest = true;
        } else if (a == "--generate") {
            generate = true;
        } else if (a == "--no-restart") {
            noRestart = true;
        } else if (a == "--db" && i + 1 < args.length) {
            dbPath = args[++i];
        } else if (a == "--creds-file" && i + 1 < args.length) {
            credsFile = args[++i];
        } else if (a == "-h" || a == "--help") {
            writeln("Usage: mech-studio-passwd [username] <new_password> [--db <path>] [--creds-file <path>] [--generate] [--no-restart] [--selftest]");
            return 0;
        } else {
            positional ~= a;
        }
    }

    if (selfTest) return runPasswdSelfTest();

    string username = "admin";
    string password = "";
    if (positional.length == 1) {
        if (generate) {
            username = positional[0];
            password = "mech_" ~ generateCsprngHex(10);
        } else {
            password = positional[0];
        }
    } else if (positional.length >= 2) {
        username = positional[0];
        password = positional[1];
    } else if (generate) {
        password = "mech_" ~ generateCsprngHex(10);
    } else {
        stderr.writeln("Usage: mech-studio-passwd [username] <new_password> [--db <path>] [--creds-file <path>] [--generate] [--no-restart]");
        return 1;
    }

    return setStudioAdminPasswordOnDb(username, password, dbPath, credsFile, !noRestart);
}

// ============================================================================
// 2. migrate-opt-studio (--cli-migrate-opt)
// ============================================================================

private bool isUntouchedStarterDb(string dbPath) {
    if (!exists(dbPath)) return true;
    sqlite3* db = null;
    if (sqlite3_open_v2(dbPath.toStringz(), &db, SQLITE_OPEN_READONLY, null) != SQLITE_OK || db is null) {
        if (db !is null) sqlite3_close(db);
        return false;
    }
    scope(exit) sqlite3_close(db);
    sqlite3_busy_timeout(db, 5_000);

    string bp = "";
    {
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT val FROM sys_kv WHERE key='cartridge_blueprint';", -1, &st, null) != SQLITE_OK) return false;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) == SQLITE_ROW) bp = colStr(st, 0);
    }
    if (!bp.startsWith("studio-base-")) return false;

    foreach (tbl; ["sys_users", "logic_blocks"]) {
        sqlite3_stmt* st = null;
        string sql = "SELECT COUNT(*) FROM " ~ tbl ~ ";";
        if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) == SQLITE_ROW && sqlite3_column_int(st, 0) > 0) return false;
    }
    return true;
}

private bool checkpointAndBackupSqliteFile(string srcDb, string dstDb) {
    string parent = dirName(buildNormalizedPath(dstDb));
    if (parent.length > 0 && !exists(parent)) mkdirRecurse(parent);
    string tmpDst = dstDb ~ ".mig_tmp";
    foreach (p; [tmpDst, tmpDst ~ "-wal", tmpDst ~ "-shm"]) {
        if (exists(p)) { try { remove(p); } catch (Exception) {} }
    }

    sqlite3* sConn = null;
    if (sqlite3_open_v2(srcDb.toStringz(), &sConn, SQLITE_OPEN_READWRITE, null) == SQLITE_OK && sConn !is null) {
        sqlite3_busy_timeout(sConn, 10_000);
        sqlite3_exec(sConn, "PRAGMA wal_checkpoint(TRUNCATE);", null, null, null);
    } else {
        if (sConn !is null) { sqlite3_close(sConn); sConn = null; }
        if (sqlite3_open_v2(srcDb.toStringz(), &sConn, SQLITE_OPEN_READONLY, null) != SQLITE_OK || sConn is null) {
            if (sConn !is null) sqlite3_close(sConn);
            return false;
        }
        sqlite3_busy_timeout(sConn, 10_000);
    }
    scope(exit) sqlite3_close(sConn);

    int fd = open(tmpDst.toStringz(), O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (fd < 0) return false;
    fchmod(fd, octal!600);
    close(fd);

    sqlite3* dConn = null;
    if (sqlite3_open(tmpDst.toStringz(), &dConn) != SQLITE_OK || dConn is null) {
        if (dConn !is null) sqlite3_close(dConn);
        return false;
    }
    {
        scope(exit) sqlite3_close(dConn);
        sqlite3_busy_timeout(dConn, 10_000);
        auto pBak = sqlite3_backup_init(dConn, "main", sConn, "main");
        if (pBak is null) return false;
        int brc = sqlite3_backup_step(pBak, -1);
        int frc = sqlite3_backup_finish(pBak);
        if (brc != SQLITE_DONE || frc != SQLITE_OK) return false;
        sqlite3_exec(dConn, "PRAGMA journal_mode=WAL;", null, null, null);
    }

    chmod(tmpDst.toStringz(), octal!600);
    if (rename(tmpDst.toStringz(), dstDb.toStringz()) != 0) return false;
    chmod(dstDb.toStringz(), octal!600);
    chownDbIfRoot(dstDb);
    return true;
}

private int migrateOptStudioDir(string srcDirIn, string dstDir, bool force, bool dryRun) {
    string srcDir = srcDirIn;
    string srcDb  = buildPath(srcDir, "mech_studio.sqlite");
    if (!exists(srcDb) || !isFile(srcDb)) {
        string alt = "/opt/MechStudio/mech_studio.sqlite";
        if (srcDir == "/opt/Mech-Studio" && exists(alt) && isFile(alt)) {
            srcDir = "/opt/MechStudio";
            srcDb  = alt;
        } else {
            stderr.writefln("[SKIP] Source database not found at %s", srcDb);
            return 1;
        }
    }

    string dstDb = buildPath(dstDir, "mech_studio.sqlite");
    if (exists(dstDb) && !force) {
        if (!isUntouchedStarterDb(dstDb)) {
            stat_t sSt, dSt;
            bool newer = (stat(srcDb.toStringz(), &sSt) == 0 && stat(dstDb.toStringz(), &dSt) == 0 && dSt.st_mtime >= sSt.st_mtime);
            writefln("[SAFE-SKIP] Target %s is %s; refusing overwrite without --force.",
                dstDb, newer ? "newer than source" : "already populated");
            stdout.flush();
            return 0;
        }
    }

    if (dryRun) {
        writefln("[DRY-RUN] Would checkpoint & backup %s -> %s (0600) + migrate .local_api_token", srcDb, dstDb);
        stdout.flush();
        return 0;
    }

    mkdirRecurse(dstDir);
    chmod(dstDir.toStringz(), octal!750);
    if (!checkpointAndBackupSqliteFile(srcDb, dstDb)) {
        stderr.writefln("[FAIL] SQLite backup %s -> %s failed", srcDb, dstDb);
        return 1;
    }

    string[] copied;
    foreach (secName; [".local_api_token", ".initial_admin_credentials", ".mech_cartridge.json"]) {
        string sf = buildPath(srcDir, secName);
        string df = buildPath(dstDir, secName);
        if (exists(sf) && isFile(sf)) {
            auto bytes = cast(const(ubyte)[])read(sf);
            if (atomicWriteModeFile(df, bytes, octal!600, false, true)) {
                copied ~= secName;
            }
        }
    }

    writefln("[OK] Migrated %s -> %s (secrets=%s)", srcDb, dstDb, copied.length ? copied.join(",") : "none");
    stdout.flush();
    return 0;
}

private int runMigrateOptSelfTest() {
    string tmp = format("/tmp/migrate-opt-studio-%u-%u", cast(uint)getpid(), monotonicNs());
    string srcDir = buildPath(tmp, "opt_studio");
    string dstDir = buildPath(tmp, "var_studio");
    mkdirRecurse(srcDir);
    mkdirRecurse(dstDir);
    scope(exit) safeRemoveTree(tmp);

    string srcDb = buildPath(srcDir, "mech_studio.sqlite");
    {
        sqlite3* c = null;
        if (sqlite3_open(srcDb.toStringz(), &c) != SQLITE_OK || c is null) return 1;
        scope(exit) sqlite3_close(c);
        sqlite3_exec(c, "PRAGMA journal_mode=WAL; CREATE TABLE sys_kv (key TEXT PRIMARY KEY, val TEXT); CREATE TABLE sys_users (username TEXT PRIMARY KEY); CREATE TABLE logic_blocks (name TEXT PRIMARY KEY); INSERT INTO sys_kv VALUES ('site_name', 'edge_cockpit'); INSERT INTO sys_users VALUES ('admin');", null, null, null);
    }
    string tokPath = buildPath(srcDir, ".local_api_token");
    atomicWriteModeFile(tokPath, cast(const(ubyte)[])"0123456789abcdef0123456789abcdef\n", octal!600);

    if (migrateOptStudioDir(srcDir, dstDir, false, false) != 0) return 1;
    string dstDb  = buildPath(dstDir, "mech_studio.sqlite");
    string dstTok = buildPath(dstDir, ".local_api_token");
    stat_t stDb, stTok;
    if (!exists(dstDb) || !exists(dstTok)) return 1;
    if (stat(dstDb.toStringz(), &stDb) != 0 || (stDb.st_mode & octal!777) != octal!600) return 1;
    if (stat(dstTok.toStringz(), &stTok) != 0 || (stTok.st_mode & octal!777) != octal!600) return 1;

    {
        sqlite3* dc = null;
        if (sqlite3_open(dstDb.toStringz(), &dc) != SQLITE_OK || dc is null) return 1;
        scope(exit) sqlite3_close(dc);
        sqlite3_exec(dc, "UPDATE sys_kv SET val='newer_target_edit' WHERE key='site_name';", null, null, null);
    }

    if (migrateOptStudioDir(srcDir, dstDir, false, false) != 0) return 1;
    {
        sqlite3* dc = null;
        if (sqlite3_open(dstDb.toStringz(), &dc) != SQLITE_OK || dc is null) return 1;
        scope(exit) sqlite3_close(dc);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(dc, "SELECT val FROM sys_kv WHERE key='site_name';", -1, &st, null) != SQLITE_OK) return 1;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) != SQLITE_ROW || colStr(st, 0) != "newer_target_edit") return 1;
    }

    if (migrateOptStudioDir(srcDir, dstDir, true, false) != 0) return 1;
    {
        sqlite3* dc = null;
        if (sqlite3_open(dstDb.toStringz(), &dc) != SQLITE_OK || dc is null) return 1;
        scope(exit) sqlite3_close(dc);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(dc, "SELECT val FROM sys_kv WHERE key='site_name';", -1, &st, null) != SQLITE_OK) return 1;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) != SQLITE_ROW || colStr(st, 0) != "edge_cockpit") return 1;
    }

    writeln("[PASS] migrate-opt-studio --selftest | WAL checkpoint+backup=OK | 0600 perms=OK | no-clobber guard=OK");
    stdout.flush();
    return 0;
}

int runCliMigrateOptStudio(string[] args) {
    string srcDir = "/opt/Mech-Studio";
    string dstDir = "/var/lib/mech/mech-studio";
    bool force    = false;
    bool dryRun   = false;
    bool selfTest = false;

    for (size_t i = 0; i < args.length; ++i) {
        string a = args[i];
        if (a == "--selftest") selfTest = true;
        else if (a == "--force") force = true;
        else if (a == "--dry-run") dryRun = true;
        else if (a == "--source-dir" && i + 1 < args.length) srcDir = args[++i];
        else if (a == "--target-dir" && i + 1 < args.length) dstDir = args[++i];
        else if (a == "-h" || a == "--help") {
            writeln("Usage: migrate-opt-studio [--source-dir <dir>] [--target-dir <dir>] [--force] [--dry-run] [--selftest]");
            return 0;
        }
    }
    if (selfTest) return runMigrateOptSelfTest();
    return migrateOptStudioDir(srcDir, dstDir, force, dryRun);
}

// ============================================================================
// 3. stamp-motion-bench (--cli-stamp-motion-bench)
// ============================================================================

private struct PreservedUserRow {
    string username;
    string password_hash;
    string salt;
    string role;
    string theme;
    string created_at;
    string last_login;
    int    failed_attempts;
    int    max_attempts;
    int    locked;
}

private bool isUntouchedStarterOrMotionDb(string dbPath) {
    if (!exists(dbPath)) return true;
    sqlite3* db = null;
    if (sqlite3_open_v2(dbPath.toStringz(), &db, SQLITE_OPEN_READONLY, null) != SQLITE_OK || db is null) {
        if (db !is null) sqlite3_close(db);
        return false;
    }
    scope(exit) sqlite3_close(db);
    sqlite3_busy_timeout(db, 5_000);

    string bp = "";
    {
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT val FROM sys_kv WHERE key='cartridge_blueprint';", -1, &st, null) != SQLITE_OK) return false;
        scope(exit) sqlite3_finalize(st);
        if (sqlite3_step(st) == SQLITE_ROW) bp = colStr(st, 0);
    }
    if (bp.startsWith("studio-base-")) {
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM logic_blocks;", -1, &st, null) != SQLITE_OK) return false;
        scope(exit) sqlite3_finalize(st);
        return (sqlite3_step(st) == SQLITE_ROW && sqlite3_column_int(st, 0) == 0);
    }
    if (bp.startsWith("motion-bench-")) return true;
    return false;
}

private PreservedUserRow[] harvestExistingUsers(string dbPath) {
    PreservedUserRow[] rows;
    if (!exists(dbPath)) return rows;
    sqlite3* db = null;
    if (sqlite3_open_v2(dbPath.toStringz(), &db, SQLITE_OPEN_READONLY, null) != SQLITE_OK || db is null) {
        if (db !is null) sqlite3_close(db);
        return rows;
    }
    scope(exit) sqlite3_close(db);
    sqlite3_busy_timeout(db, 5_000);

    sqlite3_stmt* st = null;
    if (sqlite3_prepare_v2(db,
        "SELECT username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked FROM sys_users;",
        -1, &st, null) != SQLITE_OK) {
        return rows;
    }
    scope(exit) sqlite3_finalize(st);
    while (sqlite3_step(st) == SQLITE_ROW) {
        rows ~= PreservedUserRow(
            colStr(st, 0), colStr(st, 1), colStr(st, 2), colStr(st, 3), colStr(st, 4),
            colStr(st, 5), colStr(st, 6), sqlite3_column_int(st, 7), sqlite3_column_int(st, 8), sqlite3_column_int(st, 9)
        );
    }
    return rows;
}

private string readExistingCredPassword(string[] paths) {
    foreach (p; paths) {
        if (p.length == 0 || !exists(p) || !isFile(p)) continue;
        try {
            foreach (ln; readText(p).splitLines()) {
                string s = ln.strip();
                if (s.startsWith("password=")) {
                    string pw = s["password=".length .. $].strip();
                    if (pw.length >= 4) return pw;
                }
            }
        } catch (Exception) {}
    }
    return "";
}

int stampMotionBenchCartridge(string srcDb, string dstDb, bool force = false, string etcCredsFile = "/etc/mech/studio-admin.credentials") {
    if (!exists(srcDb) || !isFile(srcDb)) {
        stderr.writefln("[stamp-motion-bench] ERROR: Blueprint not found: %s", srcDb);
        return 1;
    }
    if (exists(dstDb) && !force && !isUntouchedStarterOrMotionDb(dstDb)) {
        stderr.writefln("[stamp-motion-bench] REFUSED: %s contains custom site logic. Pass --force to overwrite.", dstDb);
        return 2;
    }

    auto preserved = harvestExistingUsers(dstDb);
    string dstDir = dirName(buildNormalizedPath(dstDb));
    if (dstDir.length > 0 && !exists(dstDir)) mkdirRecurse(dstDir);

    string seededPw = "";
    if (preserved.length == 0) {
        seededPw = readExistingCredPassword([etcCredsFile, buildPath(dstDir, ".initial_admin_credentials")]);
        if (seededPw.length == 0) seededPw = "mech_" ~ generateCsprngHex(12);
        string saltHex;
        string pwHash = hashPasswdWithSalt(seededPw, "", saltHex);
        string nowT = localHmsStr();
        preserved ~= PreservedUserRow("admin", pwHash, saltHex, "ADMIN", "dark", nowT, nowT, 0, 5, 0);
    }

    string tmpDst = dstDb ~ ".stamp_tmp";
    foreach (p; [tmpDst, tmpDst ~ "-wal", tmpDst ~ "-shm"]) {
        if (exists(p)) { try { remove(p); } catch (Exception) {} }
    }

    sqlite3* sConn = null;
    if (sqlite3_open_v2(srcDb.toStringz(), &sConn, SQLITE_OPEN_READONLY, null) != SQLITE_OK || sConn is null) {
        if (sConn !is null) sqlite3_close(sConn);
        return 1;
    }
    scope(exit) sqlite3_close(sConn);

    int fd = open(tmpDst.toStringz(), O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (fd < 0) return 1;
    fchmod(fd, octal!600);
    close(fd);

    sqlite3* dConn = null;
    if (sqlite3_open(tmpDst.toStringz(), &dConn) != SQLITE_OK || dConn is null) {
        if (dConn !is null) sqlite3_close(dConn);
        return 1;
    }
    {
        scope(exit) sqlite3_close(dConn);
        sqlite3_busy_timeout(dConn, 10_000);
        auto pBak = sqlite3_backup_init(dConn, "main", sConn, "main");
        if (pBak is null) return 1;
        int brc = sqlite3_backup_step(pBak, -1);
        int frc = sqlite3_backup_finish(pBak);
        if (brc != SQLITE_DONE || frc != SQLITE_OK) return 1;

        foreach (ref u; preserved) {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(dConn,
                "INSERT OR REPLACE INTO sys_users (username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);",
                -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, u.username.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, u.password_hash.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, u.salt.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, u.role.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 5, u.theme.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 6, u.created_at.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 7, u.last_login.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(st, 8, u.failed_attempts);
                sqlite3_bind_int(st, 9, u.max_attempts);
                sqlite3_bind_int(st, 10, u.locked);
                sqlite3_step(st);
            }
        }
        sqlite3_exec(dConn, "PRAGMA journal_mode=WAL;", null, null, null);
    }

    foreach (ext; ["-wal", "-shm"]) {
        if (exists(dstDb ~ ext)) { try { remove(dstDb ~ ext); } catch (Exception) {} }
    }
    chmod(tmpDst.toStringz(), octal!600);
    if (rename(tmpDst.toStringz(), dstDb.toStringz()) != 0) return 1;
    chmod(dstDb.toStringz(), octal!600);
    chownDbIfRoot(dstDb);

    if (seededPw.length > 0) {
        auto written = writeCredentialsFiles("admin", seededPw, dstDb, etcCredsFile);
        writefln("[stamp-motion-bench] Stamped %s -> %s (seeded initial 'admin' user).", srcDb, dstDb);
        if (written.length > 0) {
            writefln("[stamp-motion-bench] :12000 login credentials written to: %s", written.join(", "));
        }
        writeln("[stamp-motion-bench] Tip: set a custom password anytime via: sudo mech-studio-passwd admin <password>");
    } else {
        writefln("[stamp-motion-bench] Stamped %s -> %s (preserved %d user(s)).", srcDb, dstDb, preserved.length);
    }
    stdout.flush();
    return 0;
}

private int runStampMotionBenchSelfTest(string repoHint) {
    string[] candRoots = [repoHint, WORKSPACE_ROOT, "."];
    try { candRoots ~= dirName(thisExePath()); candRoots ~= dirName(dirName(thisExePath())); } catch (Exception) {}

    string sqlPath = "";
    string baseSql = "";
    foreach (r; candRoots) {
        if (r.length == 0) continue;
        string m = buildPath(r, "cartridges", "motion_bench.sql");
        string b = buildPath(r, "cartridges", "studio_base.sql");
        if (exists(m) && exists(b)) {
            sqlPath = m;
            baseSql = b;
            break;
        }
    }
    if (sqlPath.length == 0) {
        stderr.writeln("[FAIL] Missing motion_bench.sql or studio_base.sql");
        return 1;
    }

    string tmp = format("/tmp/stamp_motion_selftest_%u_%u", cast(uint)getpid(), monotonicNs());
    string motionDb = buildPath(tmp, "motion-bench.sqlite");
    string liveDb   = buildPath(tmp, "var", "mech_studio.sqlite");
    string freshDb  = buildPath(tmp, "fresh", "mech_studio.sqlite");
    string etcCred  = buildPath(tmp, "etc", "studio-admin.credentials");
    mkdirRecurse(dirName(liveDb));
    scope(exit) safeRemoveTree(tmp);

    {
        sqlite3* c1 = null;
        if (sqlite3_open(motionDb.toStringz(), &c1) != SQLITE_OK || c1 is null) return 1;
        scope(exit) sqlite3_close(c1);
        if (sqlite3_exec(c1, readText(sqlPath).toStringz(), null, null, null) != SQLITE_OK) return 1;
    }

    if (stampMotionBenchCartridge(motionDb, freshDb, false, etcCred) != 0) return 1;
    {
        sqlite3* fchk = null;
        if (sqlite3_open(freshDb.toStringz(), &fchk) != SQLITE_OK || fchk is null) return 1;
        scope(exit) sqlite3_close(fchk);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(fchk, "SELECT password_hash, role FROM sys_users WHERE username='admin';", -1, &st, null) != SQLITE_OK) return 1;
        if (sqlite3_step(st) != SQLITE_ROW || !colStr(st, 0).startsWith("pbkdf2_sha256$100000$") || colStr(st, 1) != "ADMIN") {
            sqlite3_finalize(st);
            return 1;
        }
        sqlite3_finalize(st);

        if (sqlite3_prepare_v2(fchk, "SELECT config_json, widgets_json FROM sys_hmi WHERE id=1;", -1, &st, null) != SQLITE_OK) return 1;
        if (sqlite3_step(st) != SQLITE_ROW) { sqlite3_finalize(st); return 1; }
        string fcj = colStr(st, 0);
        string fwj = colStr(st, 1);
        sqlite3_finalize(st);
        if (fcj != "" || fwj.indexOf("CHAMBER TEMP") >= 0 || fwj.indexOf("SERVO ENABLE") < 0) return 1;
    }
    stat_t stEtc;
    if (!exists(etcCred) || stat(etcCred.toStringz(), &stEtc) != 0 || (stEtc.st_mode & octal!777) != octal!640) return 1;

    {
        sqlite3* c2 = null;
        if (sqlite3_open(liveDb.toStringz(), &c2) != SQLITE_OK || c2 is null) return 1;
        scope(exit) sqlite3_close(c2);
        if (sqlite3_exec(c2, readText(baseSql).toStringz(), null, null, null) != SQLITE_OK) return 1;
        sqlite3_exec(c2, "INSERT INTO sys_users (username, password_hash, salt, role) VALUES ('admin', 'hash123', 'salt123', 'ADMIN');", null, null, null);
    }

    if (stampMotionBenchCartridge(motionDb, liveDb, false, etcCred) != 0) return 1;
    {
        sqlite3* chk = null;
        if (sqlite3_open(liveDb.toStringz(), &chk) != SQLITE_OK || chk is null) return 1;
        scope(exit) sqlite3_close(chk);
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(chk, "SELECT val FROM sys_kv WHERE key='cartridge_blueprint';", -1, &st, null) != SQLITE_OK) return 1;
        if (sqlite3_step(st) != SQLITE_ROW || colStr(st, 0) != "motion-bench-v1.4.0") { sqlite3_finalize(st); return 1; }
        sqlite3_finalize(st);

        if (sqlite3_prepare_v2(chk, "SELECT password_hash FROM sys_users WHERE username='admin';", -1, &st, null) != SQLITE_OK) return 1;
        if (sqlite3_step(st) != SQLITE_ROW || colStr(st, 0) != "hash123") { sqlite3_finalize(st); return 1; }
        sqlite3_finalize(st);

        sqlite3_exec(chk, "UPDATE sys_kv SET val='custom-site-v1' WHERE key='cartridge_blueprint';", null, null, null);
    }

    if (stampMotionBenchCartridge(motionDb, liveDb, false, etcCred) != 2) return 1;
    if (stampMotionBenchCartridge(motionDb, liveDb, true, etcCred) != 0) return 1;

    writeln("[PASS] stamp-motion-bench --selftest verified blueprint stamping, zero-Thermostat check & admin seeding.");
    stdout.flush();
    return 0;
}

int runCliStampMotionBench(string[] args) {
    string srcDb     = "/usr/share/mech/cartridges/motion-bench.sqlite";
    string dstDb     = "/var/lib/mech/mech-studio/mech_studio.sqlite";
    string credsFile = "/etc/mech/studio-admin.credentials";
    string repoHint  = "";
    bool force       = false;
    bool selfTest    = false;

    for (size_t i = 0; i < args.length; ++i) {
        string a = args[i];
        if (a == "--selftest") selfTest = true;
        else if (a == "--force") force = true;
        else if (a == "--src" && i + 1 < args.length) srcDb = args[++i];
        else if (a == "--dst" && i + 1 < args.length) dstDb = args[++i];
        else if (a == "--creds-file" && i + 1 < args.length) credsFile = args[++i];
        else if (a == "--repo-root" && i + 1 < args.length) repoHint = args[++i];
        else if (a == "-h" || a == "--help") {
            writeln("Usage: stamp-motion-bench [--src <path>] [--dst <path>] [--creds-file <path>] [--force] [--selftest]");
            return 0;
        }
    }
    if (selfTest) return runStampMotionBenchSelfTest(repoHint);
    return stampMotionBenchCartridge(srcDb, dstDb, force, credsFile);
}
