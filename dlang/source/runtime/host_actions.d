module runtime.host_actions;

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.sys.posix.unistd : fork, execve, geteuid, setuid, setgid, chdir, close, dup2, _exit, pid_t, uid_t, gid_t;
import core.sys.posix.sys.wait : waitpid;
import core.sys.posix.pwd : getpwuid, passwd;
import core.sys.posix.fcntl : open, O_RDWR;
import std.algorithm : sort;
import std.conv : to;
import std.file : exists, readText, isFile, dirEntries, SpanMode;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.process : execute, spawnProcess, Config, environment;
static import std.stdio;
import std.string : strip, split, splitLines, toLower, toUpper, startsWith, indexOf, fromStringz, toStringz;

import shm_gvl;
import runtime.so_compiler : LogicBlock, ParamSpecItem;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText;

private extern(C) int initgroups(const char* user, gid_t group) nothrow @nogc;

struct GraphicalSeatSession {
    bool   found = false;
    string sessionId = "";
    uint   uid = 0;
    uint   gid = 0;
    string username = "";
    string homeDir = "/tmp";
    string sessionType = "";     // "wayland" | "x11"
    string seat = "seat0";
    string state = "";
    string xdgRuntimeDir = "";
    string dbusSessionBusAddress = "";
    string display = "";
    string waylandDisplay = "";
}

struct HostActionDispatchRecord {
    string blockName;
    string resolvedTarget;
    string[] argv;
    string[string] envVars;
    GraphicalSeatSession seatSession;
    bool dryRun = false;
    int exitCode = 0;
    string detail = "";
}

__gshared bool g_host_action_dry_run = false;
__gshared string g_host_action_fake_systemd_dir = "";
__gshared string g_host_action_fake_run_user_dir = "";
__gshared HostActionDispatchRecord g_last_host_action_dispatch;
__gshared Mutex g_host_action_mutex;

private Mutex ensureHostActionMutex() nothrow {
    if (g_host_action_mutex !is null) return g_host_action_mutex;
    try {
        synchronized {
            if (g_host_action_mutex is null) g_host_action_mutex = new Mutex();
        }
    } catch (Throwable) {}
    return g_host_action_mutex;
}

void ensureHostActionTablesOnDb(sqlite3* db) {
    if (db is null) return;
    execSql(db, `
CREATE TABLE IF NOT EXISTS host_url_presets (
    preset_key TEXT PRIMARY KEY,
    target_url TEXT NOT NULL,
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS host_app_allowlist (
    app_key TEXT PRIMARY KEY,
    exec_path TEXT NOT NULL,
    args_json TEXT NOT NULL DEFAULT '[]',
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);`);

    // Idempotently seed curated workstation presets & allowlist
    execSql(db, `INSERT OR IGNORE INTO host_url_presets (preset_key, target_url, spoken_alias, description) VALUES
        ('youtube', 'https://www.youtube.com', 'youtube|open youtube|video', 'Open YouTube in active desktop browser'),
        ('studio_hmi', 'http://127.0.0.1:12001', 'operator hmi|web hmi|hmi', 'Open local Mech-Studio Operator Web HMI'),
        ('studio_ide', 'http://127.0.0.1:12000', 'studio ide|control plane|cockpit', 'Open local Mech-Studio Engineering IDE');`);

    execSql(db, `INSERT OR IGNORE INTO host_app_allowlist (app_key, exec_path, args_json, spoken_alias, description) VALUES
        ('terminal', '/usr/bin/x-terminal-emulator', '[]', 'terminal|console', 'Launch desktop terminal emulator'),
        ('files', '/usr/bin/xdg-open', '["."]', 'files|file manager', 'Launch desktop file manager'),
        ('calculator', '/usr/bin/gnome-calculator', '[]', 'calculator|calc', 'Launch desktop calculator'),
        ('browser', '/usr/bin/xdg-open', '["https://www.youtube.com"]', 'browser|web browser', 'Launch default desktop web browser');`);
}

LogicBlock[] getBuiltinHostActionBlocks() {
    LogicBlock[] list;

    {
        LogicBlock b;
        b.block_id            = "builtin_host_open_url";
        b.name                = "Open_URL";
        b.block_type          = "HOST_ACTION";
        b.family              = "HOST";
        b.category            = "HOST";
        b.params_spec         = "target:str=youtube";
        b.params              = b.params_spec;
        b.params_json         = `[{"name":"target","var_type":"str","default_val":"youtube","description":"Named URL preset key in host_url_presets (e.g. youtube, studio_hmi)"}]`;
        b.enabled             = true;
        b.description         = "Open a curated named URL preset on the active local seat0 desktop session";
        b.bob_exposure        = "BOB_CALLABLE";
        b.bob_min_tier        = 1;
        b.bob_require_confirm = false;
        b.bob_spoken_alias    = "open url|open youtube|launch youtube|open website|open studio hmi";
        b.execution_class     = "HOST_ACTION";
        list ~= b;
    }
    {
        LogicBlock b;
        b.block_id            = "builtin_host_launch_app";
        b.name                = "Launch_Desktop_App";
        b.block_type          = "HOST_ACTION";
        b.family              = "HOST";
        b.category            = "HOST";
        b.params_spec         = "app:str=terminal";
        b.params              = b.params_spec;
        b.params_json         = `[{"name":"app","var_type":"str","default_val":"terminal","description":"Curated application key in host_app_allowlist"}]`;
        b.enabled             = true;
        b.description         = "Launch a curated desktop application from host_app_allowlist on seat0";
        b.bob_exposure        = "BOB_CALLABLE";
        b.bob_min_tier        = 1;
        b.bob_require_confirm = false;
        b.bob_spoken_alias    = "launch desktop app|launch app|open app|open terminal|open calculator";
        b.execution_class     = "HOST_ACTION";
        list ~= b;
    }
    {
        LogicBlock b;
        b.block_id            = "builtin_host_lock_session";
        b.name                = "Lock_Desktop_Session";
        b.block_type          = "HOST_ACTION";
        b.family              = "HOST";
        b.category            = "HOST";
        b.params_spec         = "";
        b.params              = "";
        b.params_json         = `[]`;
        b.enabled             = true;
        b.description         = "Lock the active local graphical desktop session on seat0";
        b.bob_exposure        = "BOB_CALLABLE";
        b.bob_min_tier        = 1;
        b.bob_require_confirm = false;
        b.bob_spoken_alias    = "lock desktop|lock screen|lock session|lock workstation";
        b.execution_class     = "HOST_ACTION";
        list ~= b;
    }
    {
        LogicBlock b;
        b.block_id            = "builtin_host_audio_mute";
        b.name                = "Set_System_Audio_Mute";
        b.block_type          = "HOST_ACTION";
        b.family              = "HOST";
        b.category            = "HOST";
        b.params_spec         = "mute:bool=true";
        b.params              = b.params_spec;
        b.params_json         = `[{"name":"mute","var_type":"bool","default_val":"true","description":"true to mute desktop audio sink, false to unmute"}]`;
        b.enabled             = true;
        b.description         = "Mute or unmute the active local seat0 desktop audio sink";
        b.bob_exposure        = "BOB_CALLABLE";
        b.bob_min_tier        = 1;
        b.bob_require_confirm = false;
        b.bob_spoken_alias    = "mute audio|unmute audio|mute system audio|unmute system audio|set system audio mute";
        b.execution_class     = "HOST_ACTION";
        list ~= b;
    }
    return list;
}

bool findBuiltinHostActionBlock(string idOrName, out LogicBlock outBlk) {
    string q = idOrName.strip().toLower();
    if (q.length == 0) return false;
    foreach (b; getBuiltinHostActionBlocks()) {
        if (b.name.toLower() == q || b.block_id.toLower() == q) {
            outBlk = b;
            return true;
        }
    }
    return false;
}

JSONValue buildHostUrlPresetsJson() {
    JSONValue[] arr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureHostActionTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "SELECT preset_key, target_url, spoken_alias, description FROM host_url_presets ORDER BY preset_key ASC;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    JSONValue o = parseJSON("{}");
                    o["preset_key"]   = JSONValue(colText(st, 0));
                    o["target_url"]   = JSONValue(colText(st, 1));
                    o["spoken_alias"] = JSONValue(colText(st, 2));
                    o["description"]  = JSONValue(colText(st, 3));
                    arr ~= o;
                }
            }
        }
    }
    return JSONValue(arr);
}

JSONValue buildHostAppAllowlistJson() {
    JSONValue[] arr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureHostActionTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "SELECT app_key, spoken_alias, description FROM host_app_allowlist ORDER BY app_key ASC;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    JSONValue o = parseJSON("{}");
                    o["app_key"]      = JSONValue(colText(st, 0));
                    o["spoken_alias"] = JSONValue(colText(st, 1));
                    o["description"]  = JSONValue(colText(st, 2));
                    arr ~= o;
                }
            }
        }
    }
    return JSONValue(arr);
}

private bool isSafeHttpUrl(string u) pure nothrow @nogc {
    if (u.length < 10 || u.length > 1024) return false;
    bool httpOk = (u.length >= 7 && u[0 .. 7] == "http://") ||
                  (u.length >= 8 && u[0 .. 8] == "https://");
    if (!httpOk) return false;
    foreach (char c; u) {
        if (c <= ' ' || c == '"' || c == '\'' || c == '`' || c == ';' || c == '|' || c == '&' || c == '$' || c == '\n' || c == '\r') {
            return false;
        }
    }
    return true;
}

bool resolveNamedUrlPreset(string rawKey, out string outUrl, out string errMsg) {
    outUrl = "";
    errMsg = "";
    string key = rawKey.strip().toLower();
    if (key.length == 0) key = "youtube";
    if (key == "youtube.com" || key == "www.youtube.com" || key == "you tube") key = "youtube";
    if (key == "hmi" || key == "web hmi" || key == "operator hmi") key = "studio_hmi";
    if (key == "ide" || key == "cockpit" || key == "studio") key = "studio_ide";

    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureHostActionTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "SELECT target_url FROM host_url_presets WHERE lower(preset_key)=?1 LIMIT 1;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) == SQLITE_ROW) {
                    outUrl = colText(st, 0).strip();
                }
            }
        }
    }
    // Fallback built-in defaults if DB was not initialized
    if (outUrl.length == 0) {
        if (key == "youtube") outUrl = "https://www.youtube.com";
        else if (key == "studio_hmi") outUrl = "http://127.0.0.1:12001";
        else if (key == "studio_ide") outUrl = "http://127.0.0.1:12000";
    }
    if (outUrl.length == 0) {
        errMsg = "Unknown URL preset '" ~ rawKey ~ "' (must match a curated host_url_presets entry)";
        return false;
    }
    if (!isSafeHttpUrl(outUrl)) {
        errMsg = "Preset URL rejected by scheme/character safety filter";
        outUrl = "";
        return false;
    }
    return true;
}

bool resolveAllowlistedDesktopApp(string rawAppKey, out string outExecPath, out string[] outArgs, out string errMsg) {
    outExecPath = "";
    outArgs = [];
    errMsg = "";
    string key = rawAppKey.strip().toLower();
    if (key.length == 0) {
        errMsg = "Desktop app key is required";
        return false;
    }
    string argsJson = "[]";
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            ensureHostActionTablesOnDb(g_db);
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "SELECT exec_path, args_json FROM host_app_allowlist WHERE lower(app_key)=?1 LIMIT 1;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) == SQLITE_ROW) {
                    outExecPath = colText(st, 0).strip();
                    argsJson = colText(st, 1).strip();
                }
            }
        }
    }
    if (outExecPath.length == 0) {
        errMsg = "Desktop application '" ~ rawAppKey ~ "' is not in host_app_allowlist";
        return false;
    }
    if (!outExecPath.startsWith("/")) {
        errMsg = "Allowlist executable must be an absolute path";
        return false;
    }
    if (argsJson.length > 0) {
        try {
            auto ja = parseJSON(argsJson);
            if (ja.type == JSONType.array) {
                foreach (el; ja.array) {
                    if (el.type == JSONType.string) outArgs ~= el.str;
                }
            }
        } catch (Exception) {}
    }
    return true;
}

private void populateSeatRuntimeEnv(ref GraphicalSeatSession sess, string runUserRoot) {
    if (sess.uid > 0 && sess.username.length == 0) {
        try {
            passwd* pw = getpwuid(cast(uid_t)sess.uid);
            if (pw !is null) {
                if (pw.pw_name !is null) sess.username = fromStringz(pw.pw_name).idup;
                sess.gid = cast(uint)pw.pw_gid;
                if (pw.pw_dir !is null) sess.homeDir = fromStringz(pw.pw_dir).idup;
            }
        } catch (Exception) {}
    }
    if (sess.gid == 0 && sess.uid > 0) sess.gid = sess.uid;
    string rtDir = buildPath(runUserRoot, to!string(sess.uid));
    sess.xdgRuntimeDir = rtDir;
    sess.dbusSessionBusAddress = "unix:path=" ~ buildPath(rtDir, "bus");

    if (sess.waylandDisplay.length == 0) {
        try {
            if (exists(buildPath(rtDir, "wayland-0"))) {
                sess.waylandDisplay = "wayland-0";
            } else if (exists(buildPath(rtDir, "wayland-1"))) {
                sess.waylandDisplay = "wayland-1";
            } else if (exists(rtDir)) {
                foreach (de; dirEntries(rtDir, "wayland-*", SpanMode.shallow)) {
                    string base = de.name[rtDir.length .. $];
                    while (base.length > 0 && base[0] == '/') base = base[1 .. $];
                    if (base.indexOf(".lock") < 0 && base.length > 0) {
                        sess.waylandDisplay = base;
                        break;
                    }
                }
            }
        } catch (Exception) {}
    }
    if (sess.display.length == 0) {
        if (sess.sessionType == "x11" || exists("/tmp/.X11-unix/X0")) {
            sess.display = ":0";
        }
    }
}

private string[string] parseSystemdEnvFile(string path) {
    string[string] kv;
    try {
        if (!exists(path) || !isFile(path)) return kv;
        foreach (rawLine; readText(path).splitLines()) {
            string ln = rawLine.strip();
            if (ln.length == 0 || ln[0] == '#') continue;
            ptrdiff_t eq = ln.indexOf('=');
            if (eq <= 0) continue;
            kv[ln[0 .. cast(size_t)eq].strip()] = ln[cast(size_t)eq + 1 .. $].strip();
        }
    } catch (Exception) {}
    return kv;
}

/// Resolve the active local graphical session on seat0 via /run/systemd/seats/seat0
/// + /run/systemd/sessions/* with loginctl CLI fallback when running under systemd.
GraphicalSeatSession resolveActiveGraphicalSeat0Session(
    string systemdDirOverride = "",
    string runUserDirOverride = "",
    bool allowLoginctlCli = true
) {
    string sysdRoot = systemdDirOverride.length > 0 ? systemdDirOverride
        : (g_host_action_fake_systemd_dir.length > 0 ? g_host_action_fake_systemd_dir : "/run/systemd");
    string runUserRoot = runUserDirOverride.length > 0 ? runUserDirOverride
        : (g_host_action_fake_run_user_dir.length > 0 ? g_host_action_fake_run_user_dir : "/run/user");

    GraphicalSeatSession best;

    // 1. Fast zero-subprocess inspection of /run/systemd/seats/seat0 & /run/systemd/sessions/*
    string seat0Path = buildPath(sysdRoot, "seats", "seat0");
    string sessionsDir = buildPath(sysdRoot, "sessions");
    string[] candidateSids;
    if (exists(seat0Path)) {
        auto seatKv = parseSystemdEnvFile(seat0Path);
        if (auto pAct = "ACTIVE" in seatKv) {
            if ((*pAct).length > 0) candidateSids ~= *pAct;
        }
        if (auto pList = "SESSIONS" in seatKv) {
            foreach (tok; (*pList).split()) {
                string t = tok.strip();
                if (t.length > 0) candidateSids ~= t;
            }
        }
    }
    if (candidateSids.length == 0 && exists(sessionsDir)) {
        try {
            foreach (de; dirEntries(sessionsDir, SpanMode.shallow)) {
                string nm = de.name[sessionsDir.length .. $];
                while (nm.length > 0 && nm[0] == '/') nm = nm[1 .. $];
                if (nm.length > 0 && nm.indexOf(".ref") < 0) candidateSids ~= nm;
            }
            sort(candidateSids);
        } catch (Exception) {}
    }

    GraphicalSeatSession fallbackOnline;
    foreach (sid; candidateSids) {
        string sPath = buildPath(sessionsDir, sid);
        if (!exists(sPath)) continue;
        auto skv = parseSystemdEnvFile(sPath);
        string seat = ("SEAT" in skv) ? skv["SEAT"] : "";
        if (seat.length > 0 && seat != "seat0") continue;
        string stype = ("TYPE" in skv) ? skv["TYPE"].toLower() : "";
        string sclass = ("CLASS" in skv) ? skv["CLASS"].toLower() : "user";
        if (sclass == "greeter" || sclass == "manager" || sclass == "background") continue;
        bool isGraphical = (stype == "wayland" || stype == "x11" || stype == "mir");
        if (!isGraphical) continue;

        uint uidVal = 0;
        try {
            if ("UID" in skv) uidVal = to!uint(skv["UID"]);
        } catch (Exception) { continue; }

        GraphicalSeatSession cand;
        cand.found       = true;
        cand.sessionId   = sid;
        cand.uid         = uidVal;
        cand.username    = ("USER" in skv) ? skv["USER"] : "";
        cand.sessionType = stype;
        cand.seat        = seat.length ? seat : "seat0";
        cand.state       = ("STATE" in skv) ? skv["STATE"].toLower() : "";
        cand.display     = ("DISPLAY" in skv) ? skv["DISPLAY"] : "";
        populateSeatRuntimeEnv(cand, runUserRoot);

        if (cand.state == "active") {
            return cand;
        }
        if (!fallbackOnline.found) {
            fallbackOnline = cand;
        }
    }
    if (fallbackOnline.found) return fallbackOnline;

    // 2. Fallback to `loginctl` CLI if permitted
    if (allowLoginctlCli && systemdDirOverride.length == 0 && g_host_action_fake_systemd_dir.length == 0) {
        try {
            auto ls = execute(["loginctl", "list-sessions", "--no-legend"]);
            if (ls.status == 0) {
                foreach (ln; ls.output.splitLines()) {
                    auto cols = ln.strip().split();
                    if (cols.length < 3) continue;
                    string sid = cols[0].strip();
                    auto sh = execute([
                        "loginctl", "show-session", sid,
                        "-p", "User", "-p", "Name", "-p", "Seat",
                        "-p", "State", "-p", "Type", "-p", "Class", "-p", "Display"
                    ]);
                    if (sh.status != 0) continue;
                    string[string] pkv;
                    foreach (pln; sh.output.splitLines()) {
                        ptrdiff_t eq = pln.indexOf('=');
                        if (eq > 0) pkv[pln[0 .. cast(size_t)eq].strip()] = pln[cast(size_t)eq + 1 .. $].strip();
                    }
                    string seat = ("Seat" in pkv) ? pkv["Seat"] : "";
                    if (seat.length > 0 && seat != "seat0") continue;
                    string stype = ("Type" in pkv) ? pkv["Type"].toLower() : "";
                    string sclass = ("Class" in pkv) ? pkv["Class"].toLower() : "user";
                    if (sclass == "greeter") continue;
                    if (stype != "wayland" && stype != "x11" && stype != "mir") continue;
                    uint uidVal = 0;
                    try { uidVal = to!uint(pkv["User"]); } catch (Exception) { continue; }

                    GraphicalSeatSession cand;
                    cand.found       = true;
                    cand.sessionId   = sid;
                    cand.uid         = uidVal;
                    cand.username    = ("Name" in pkv) ? pkv["Name"] : "";
                    cand.sessionType = stype;
                    cand.seat        = seat.length ? seat : "seat0";
                    cand.state       = ("State" in pkv) ? pkv["State"].toLower() : "";
                    cand.display     = ("Display" in pkv) ? pkv["Display"] : "";
                    populateSeatRuntimeEnv(cand, runUserRoot);
                    if (cand.state == "active") return cand;
                    if (!best.found) best = cand;
                }
            }
        } catch (Exception) {}
    }

    if (best.found) return best;

    // 3. Fallback to current process environment if launched directly inside a user desktop session
    try {
        string disp = environment.get("DISPLAY", "");
        string wdisp = environment.get("WAYLAND_DISPLAY", "");
        if (disp.length > 0 || wdisp.length > 0) {
            best.found = true;
            best.uid = cast(uint)geteuid();
            best.display = disp;
            best.waylandDisplay = wdisp;
            best.sessionType = wdisp.length > 0 ? "wayland" : "x11";
            populateSeatRuntimeEnv(best, runUserRoot);
        }
    } catch (Exception) {}

    return best;
}

private string[string] buildDesktopUserEnvMap(const ref GraphicalSeatSession sess) {
    string[string] envMap;
    envMap["HOME"]                    = sess.homeDir.length ? sess.homeDir : "/tmp";
    envMap["USER"]                    = sess.username.length ? sess.username : to!string(sess.uid);
    envMap["LOGNAME"]                 = envMap["USER"];
    envMap["PATH"]                    = "/usr/local/bin:/usr/bin:/bin";
    envMap["XDG_RUNTIME_DIR"]         = sess.xdgRuntimeDir;
    envMap["DBUS_SESSION_BUS_ADDRESS"] = sess.dbusSessionBusAddress;
    envMap["PULSE_RUNTIME_PATH"]      = buildPath(sess.xdgRuntimeDir, "pulse");
    if (sess.display.length > 0) {
        envMap["DISPLAY"] = sess.display;
    }
    if (sess.waylandDisplay.length > 0) {
        envMap["WAYLAND_DISPLAY"] = sess.waylandDisplay;
    }
    return envMap;
}

private bool dispatchInGraphicalSeatSession(
    string blockName,
    string resolvedTarget,
    string[] argv,
    const ref GraphicalSeatSession sess,
    out string detailOut
) {
    detailOut = "";
    if (argv.length == 0 || argv[0].length == 0) {
        detailOut = "Empty argv for HOST_ACTION";
        return false;
    }
    auto envMap = buildDesktopUserEnvMap(sess);

    HostActionDispatchRecord rec;
    rec.blockName      = blockName;
    rec.resolvedTarget = resolvedTarget;
    rec.argv           = argv.dup;
    rec.envVars        = envMap;
    rec.seatSession    = sess;
    rec.dryRun         = g_host_action_dry_run;

    if (g_host_action_dry_run) {
        rec.exitCode = 0;
        rec.detail   = format("DRY_RUN ok (uid=%u seat=%s session=%s target=%s)",
            sess.uid, sess.seat, sess.sessionId, resolvedTarget);
        detailOut = rec.detail;
        auto m = ensureHostActionMutex();
        if (m !is null) synchronized (m) { g_last_host_action_dispatch = rec; }
        else g_last_host_action_dispatch = rec;
        return true;
    }

    if (!sess.found) {
        detailOut = "No active local graphical desktop session found on seat0";
        rec.exitCode = 1;
        rec.detail = detailOut;
        auto m = ensureHostActionMutex();
        if (m !is null) synchronized (m) { g_last_host_action_dispatch = rec; }
        return false;
    }

    uint curEuid = cast(uint)geteuid();
    bool ok = false;

    if (curEuid == 0 && sess.uid > 0) {
        // Root -> drop privileges cleanly to active seat0 desktop user via double-fork + execve (zero shell)
        const(char)* binZ = argv[0].toStringz();
        const(char)*[] cArgv;
        foreach (a; argv) cArgv ~= a.toStringz();
        cArgv ~= null;

        string[] envStrings;
        foreach (k, v; envMap) envStrings ~= k ~ "=" ~ v;
        const(char)*[] cEnvp;
        foreach (es; envStrings) cEnvp ~= es.toStringz();
        cEnvp ~= null;

        const(char)* userZ = sess.username.length ? sess.username.toStringz() : null;
        const(char)* homeZ = (sess.homeDir.length ? sess.homeDir : "/tmp").toStringz();
        gid_t targetGid = cast(gid_t)sess.gid;
        uid_t targetUid = cast(uid_t)sess.uid;

        pid_t pid = fork();
        if (pid == 0) {
            int devNull = open("/dev/null", O_RDWR);
            if (devNull >= 0) {
                dup2(devNull, 0);
                dup2(devNull, 1);
                dup2(devNull, 2);
                if (devNull > 2) close(devNull);
            }
            if (userZ !is null) {
                initgroups(userZ, targetGid);
            }
            if (setgid(targetGid) != 0) _exit(126);
            if (setuid(targetUid) != 0) _exit(126);
            chdir(homeZ);

            pid_t grand = fork();
            if (grand < 0) _exit(127);
            if (grand > 0) _exit(0); // intermediate child exits immediately (reaped below)

            execve(binZ, cArgv.ptr, cEnvp.ptr);
            _exit(127);
        } else if (pid > 0) {
            int status = 0;
            waitpid(pid, &status, 0);
            ok = (status == 0);
            detailOut = ok
                ? format("Dispatched %s on seat0 session %s (uid=%u): %s", blockName, sess.sessionId, sess.uid, resolvedTarget)
                : format("Privilege-dropped launch failed (status=%d)", status);
        } else {
            detailOut = "fork() failed for seat0 privilege drop";
        }
    } else if (curEuid == sess.uid) {
        try {
            auto devNullIn  = std.stdio.File("/dev/null", "r");
            auto devNullOut = std.stdio.File("/dev/null", "w");
            spawnProcess(argv, devNullIn, devNullOut, devNullOut, envMap, Config.detached,
                sess.homeDir.length ? sess.homeDir : "/tmp");
            ok = true;
            detailOut = format("Dispatched %s in local user session (uid=%u): %s", blockName, sess.uid, resolvedTarget);
        } catch (Exception e) {
            detailOut = "Failed spawning desktop action: " ~ e.msg;
        }
    } else {
        // Non-root service account (e.g. User=mech-studio): bridge to user systemd manager on seat0
        try {
            string[] sysdCmd = [
                "systemd-run",
                format("--machine=%u@.host", sess.uid),
                "--user",
                "--collect",
                "--quiet"
            ];
            foreach (k, v; envMap) {
                if (k == "DISPLAY" || k == "WAYLAND_DISPLAY" || k == "XDG_RUNTIME_DIR" || k == "DBUS_SESSION_BUS_ADDRESS") {
                    sysdCmd ~= "--setenv=" ~ k ~ "=" ~ v;
                }
            }
            sysdCmd ~= "--";
            sysdCmd ~= argv;
            auto r = execute(sysdCmd);
            if (r.status == 0) {
                ok = true;
                detailOut = format("Dispatched %s via systemd-run user bridge (uid=%u): %s", blockName, sess.uid, resolvedTarget);
            } else {
                // Fallback to non-interactive sudo -n -u #<uid>
                string[] sudoCmd = ["sudo", "-n", format("-u#%u", sess.uid), "env"];
                foreach (k, v; envMap) sudoCmd ~= k ~ "=" ~ v;
                sudoCmd ~= "--";
                sudoCmd ~= argv;
                auto sr = execute(sudoCmd);
                ok = (sr.status == 0);
                detailOut = ok
                    ? format("Dispatched %s via sudo seat0 bridge (uid=%u): %s", blockName, sess.uid, resolvedTarget)
                    : ("Service-to-seat0 bridge denied (grant polkit/sudoers for mech-studio or run with seat bridge): " ~ r.output.strip());
            }
        } catch (Exception e) {
            detailOut = "Service-to-seat0 dispatch error: " ~ e.msg;
        }
    }

    rec.exitCode = ok ? 0 : 1;
    rec.detail   = detailOut;
    auto m = ensureHostActionMutex();
    if (m !is null) synchronized (m) { g_last_host_action_dispatch = rec; }
    return ok;
}

JSONValue executeHostActionBlock(string blockName, string[string] kw) {
    JSONValue res = parseJSON("{}");
    res["execution_class"] = JSONValue("HOST_ACTION");
    string norm = blockName.strip().toLower();
    auto sess = resolveActiveGraphicalSeat0Session();

    if (norm == "open_url" || norm == "builtin_host_open_url") {
        string targetKey = "youtube";
        if (kw !is null) {
            if (auto pt = "target" in kw) targetKey = *pt;
            else if (auto pu = "url" in kw) targetKey = *pu;
            else if (auto pp = "preset" in kw) targetKey = *pp;
        }
        string resolvedUrl, errMsg;
        if (!resolveNamedUrlPreset(targetKey, resolvedUrl, errMsg)) {
            res["ok"]         = JSONValue(false);
            res["error_code"] = JSONValue("HOST_URL_PRESET_UNKNOWN");
            res["error"]      = JSONValue(errMsg);
            return res;
        }
        string detail;
        bool ok = dispatchInGraphicalSeatSession("Open_URL", resolvedUrl, ["/usr/bin/xdg-open", resolvedUrl], sess, detail);
        res["ok"]           = JSONValue(ok);
        res["resolved_url"] = JSONValue(resolvedUrl);
        res["output"]       = JSONValue(detail);
        if (!ok) res["error"] = JSONValue(detail);
        return res;
    }

    if (norm == "launch_desktop_app" || norm == "builtin_host_launch_app") {
        string appKey = "";
        if (kw !is null) {
            if (auto pa = "app" in kw) appKey = *pa;
            else if (auto pt = "target" in kw) appKey = *pt;
        }
        if (appKey.length == 0) appKey = "terminal";
        string execPath, errMsg;
        string[] extraArgs;
        if (!resolveAllowlistedDesktopApp(appKey, execPath, extraArgs, errMsg)) {
            res["ok"]         = JSONValue(false);
            res["error_code"] = JSONValue("HOST_APP_NOT_ALLOWLISTED");
            res["error"]      = JSONValue(errMsg);
            return res;
        }
        string[] argv = [execPath] ~ extraArgs;
        string detail;
        bool ok = dispatchInGraphicalSeatSession("Launch_Desktop_App", appKey, argv, sess, detail);
        res["ok"]     = JSONValue(ok);
        res["app"]    = JSONValue(appKey);
        res["output"] = JSONValue(detail);
        if (!ok) res["error"] = JSONValue(detail);
        return res;
    }

    if (norm == "lock_desktop_session" || norm == "builtin_host_lock_session") {
        string[] argv = sess.sessionId.length > 0
            ? ["/bin/loginctl", "lock-session", sess.sessionId]
            : ["/usr/bin/xdg-screensaver", "lock"];
        string detail;
        bool ok = dispatchInGraphicalSeatSession("Lock_Desktop_Session",
            sess.sessionId.length ? sess.sessionId : "seat0", argv, sess, detail);
        res["ok"]     = JSONValue(ok);
        res["output"] = JSONValue(detail);
        if (!ok) res["error"] = JSONValue(detail);
        return res;
    }

    if (norm == "set_system_audio_mute" || norm == "builtin_host_audio_mute") {
        bool mute = true;
        if (kw !is null) {
            if (auto pm = "mute" in kw) {
                string mv = (*pm).strip().toLower();
                mute = !(mv == "false" || mv == "0" || mv == "off" || mv == "no" || mv == "unmute");
            }
        }
        string flag = mute ? "1" : "0";
        string bin = exists("/usr/bin/wpctl") ? "/usr/bin/wpctl" : "/usr/bin/pactl";
        string[] argv = (bin == "/usr/bin/wpctl")
            ? [bin, "set-mute", "@DEFAULT_AUDIO_SINK@", flag]
            : [bin, "set-sink-mute", "@DEFAULT_SINK@", flag];
        string detail;
        bool ok = dispatchInGraphicalSeatSession("Set_System_Audio_Mute", mute ? "mute" : "unmute", argv, sess, detail);
        res["ok"]     = JSONValue(ok);
        res["muted"]  = JSONValue(mute);
        res["output"] = JSONValue(detail);
        if (!ok) res["error"] = JSONValue(detail);
        return res;
    }

    res["ok"]         = JSONValue(false);
    res["error_code"] = JSONValue("HOST_ACTION_UNKNOWN");
    res["error"]      = JSONValue("Unknown curated HOST_ACTION block: " ~ blockName);
    return res;
}
