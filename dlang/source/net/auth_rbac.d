module net.auth_rbac;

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
import std.digest.sha : sha256Of, SHA256, toHexString;
import std.digest.hmac : HMAC;
import core.stdc.time : time;

import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import shm_gvl;
import control_loops;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import scheduler;
import webapp_hmi;
import process_mapper;
import storage.schema_migrate, storage.cartridge_hydrate, storage.snapshot_vault, storage.historian_outbox;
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

enum ulong STUDIO_SESSION_TTL_MS = 7UL * 24UL * 3600UL * 1000UL;
enum ulong LOGIN_RATE_WINDOW_MS  = 60_000UL;
enum int   LOGIN_RATE_MAX_FAILS  = 8;
enum size_t MAX_LOGIN_ATTEMPT_IPS = 1024;

struct LoginAttemptWindow {
    int count = 0;
    ulong window_start_mono_ms = 0;
    ulong blocked_until_mono_ms = 0;
}
__gshared LoginAttemptWindow[string] g_login_attempts;

void enforceLoginAttemptsCapLocked(ulong nowMs) nothrow {
    try {
        if (g_login_attempts.length < MAX_LOGIN_ATTEMPT_IPS) return;
        string[] expired;
        foreach (k, v; g_login_attempts) {
            if (v.blocked_until_mono_ms <= nowMs && (nowMs >= v.window_start_mono_ms && (nowMs - v.window_start_mono_ms) > LOGIN_RATE_WINDOW_MS)) {
                expired ~= k;
            }
        }
        foreach (ek; expired) g_login_attempts.remove(ek);
        while (g_login_attempts.length >= MAX_LOGIN_ATTEMPT_IPS) {
            string oldestKey = "";
            ulong oldestTs = ulong.max;
            foreach (k, v; g_login_attempts) {
                if (v.window_start_mono_ms < oldestTs || oldestKey.length == 0) {
                    oldestTs = v.window_start_mono_ms;
                    oldestKey = k;
                }
            }
            if (oldestKey.length == 0) break;
            g_login_attempts.remove(oldestKey);
        }
    } catch (Throwable) {}
}

string normalizeStudioRole(string rawRole) {
    string r = rawRole.strip().toUpper();
    if (r.length == 0 || r == "NONE" || r == "UNAUTHENTICATED") return "NONE";
    if (r == "PROPOSER" || r == "ROLE_PROPOSER" || r == "AGENT_PROPOSER") return "ROLE_PROPOSER";
    if (r == "BOB_EXEC") return "BOB_EXEC";
    if (r == "ADMIN" || r == "ADMINISTRATOR") return "ADMIN";
    if (r == "ENGINEER" || r == "ENG") return "ENGINEER";
    if (r == "OPERATOR" || r == "OP") return "OPERATOR";
    if (r == "READONLY" || r == "READ_ONLY" || r == "VIEWER" || r == "GUEST") return "READONLY";
    return "OPERATOR";
}

bool isLoopbackPeerIp(string ip) pure nothrow @nogc {
    size_t s = 0, e = ip.length;
    while (s < e && (ip[s] == ' ' || ip[s] == '\t' || ip[s] == '\r' || ip[s] == '\n')) s++;
    while (e > s && (ip[e - 1] == ' ' || ip[e - 1] == '\t' || ip[e - 1] == '\r' || ip[e - 1] == '\n')) e--;
    string clean = ip[s .. e];
    if (clean == "127.0.0.1" || clean == "::1") return true;
    static immutable string v4Mapped = "::ffff:127.0.0.1";
    if (clean.length != v4Mapped.length) return false;
    foreach (i, char c; clean) {
        char lc = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
        if (lc != v4Mapped[i]) return false;
    }
    return true;
}

int studioRoleRank(string rawRole) {
    string r = normalizeStudioRole(rawRole);
    if (r == "ADMIN") return ROLE_ADMIN;
    if (r == "ENGINEER") return ROLE_ENGINEER;
    if (r == "OPERATOR") return ROLE_OPERATOR;
    if (r == "READONLY") return ROLE_READONLY;
    return ROLE_NONE;
}

int requiredRoleForStudioRoute(string method, string path) {
    if ((method == "GET" || method == "HEAD") &&
        (path == "/api/hal/nic_roles" || path == "/api/network/nic_roles" || path == "/api/fleet/nic_roles")) {
        return ROLE_READONLY;
    }
    if (path.startsWith("/api/agent/")) {
        return ROLE_ADMIN;
    }
    if (path.startsWith("/api/admin/") || path.startsWith("/api/terminal/") ||
        path.startsWith("/api/git/") || path == "/api/system/git_remote" ||
        path == "/api/system/update" || path == "/api/system/check_update" ||
        path == "/api/system/restart" || path == "/api/fleet/ota" ||
        path == "/api/fleet/enroll" || path == "/api/fleet/sync_peers" ||
        path == "/api/fleet/plc_control" || path == "/api/fleet/snapshot/deploy" ||
        path == "/api/fleet/snapshot/export" || path == "/api/cartridge/export_json" ||
        path == "/api/cartridge/import_json" || path == "/api/cartridge/delete" ||
        path == "/api/cartridge/upload" || path == "/api/cartridge/dir" ||
        path == "/api/cartridge/download" || path == "/api/cartridge/export_sqlite" ||
        path == "/api/cartridge/mount" || path == "/api/cartridge/create" ||
        path == "/api/cartridge/provision_thermostat" || path == "/api/appliance/provision" ||
        path == "/api/auth/local_token" || path.startsWith("/api/network/") ||
        path.startsWith("/api/hal/sniffer") || path.startsWith("/api/sniffer") ||
        path == "/api/fleet/nic_roles" || path == "/api/fleet/wg_mode" ||
        path == "/api/hal/nic_roles" || path == "/api/hal/wg_mode" ||
        path == "/api/hal/initialize" || path == "/api/hal/io/provision_target" ||
        path == "/api/hal/can_control" || path == "/api/patchbay/scan" ||
        path == "/api/ai/dispatch" || path == "/api/ai/run" ||
        path == "/api/snapon/service" || path.startsWith("/api/snapon/ethercat") ||
        path == "/api/cpp_package/save" || path == "/api/cpp_package/install_sys" ||
        path == "/api/cpp_package/delete" || path == "/api/cpp_package/uninstall_sys" ||
        path == "/api/package/add" || path == "/api/package/delete" || path == "/api/packages/save" ||
        path == "/api/hal/profile/save" || path == "/api/hal/profile/import" || path == "/api/hal/profile/delete" ||
        path == "/api/hal/primitive/save" || path == "/api/hal/save" ||
        path == "/api/hal/test" || path == "/api/hal/compile_so" || path == "/api/hal/delete") {
        return ROLE_ADMIN;
    }
    if (path == "/api/diagnostics/blackbox" && (method == "GET" || method == "HEAD")) {
        return ROLE_READONLY;
    }
    if (method == "GET" || method == "HEAD") {
        return ROLE_READONLY;
    }
    if (path == "/api/auth/portal" || path == "/api/auth/logout" ||
        path == "/api/gvl/set" || path == "/api/globals/set" || path == "/api/global/set" ||
        path == "/api/hmi/action" || path == "/api/hmi/launch" || path == "/api/hmi/toggle" ||
        path == "/api/scheduler/toggle" || path == "/api/engine/toggle" ||
        path == "/api/blocks/execute" ||
        path == "/api/block/run" || path == "/api/flight_recorder/capture" ||
        path == "/api/mech_mini/safe_off" || path == "/api/mechlink/safe_off" ||
        path == "/api/mechlink/rpc" ||
        path == "/api/process/trigger" || path == "/api/process/control" ||
        path == "/api/queue" || path.startsWith("/api/queue/") ||
        path == "/api/sim/mode" || path == "/api/sim/inject" ||
        path == "/api/control-plane/interlock/reset" || path == "/api/control-plane/fsm/command" ||
        path == "/api/scope/config" || path == "/api/scope/arm") {
        return ROLE_OPERATOR;
    }
    return ROLE_ENGINEER;
}

private void insertStudioSessionLocked(SessionRecord sr) {
    ulong nowMs = nowMonoMs();
    if (sr.created_mono_ms == 0) sr.created_mono_ms = nowMs;
    sr.last_seen_mono_ms = nowMs;
    if (sr.expires_mono_ms == 0) sr.expires_mono_ms = nowMs + STUDIO_SESSION_TTL_MS;

    // Purge expired sessions first
    SessionRecord[] active;
    active.reserve(g_sessions.length + 1);
    foreach (ref existing; g_sessions) {
        if (existing.expires_mono_ms > 0 && nowMs >= existing.expires_mono_ms) continue;
        if (constantTimeEquals(existing.token, sr.token)) continue;
        active ~= existing;
    }
    while (active.length >= MAX_STUDIO_SESSIONS) {
        size_t oldestIdx = 0;
        ulong oldestSeen = active[0].last_seen_mono_ms;
        for (size_t i = 1; i < active.length; i++) {
            if (active[i].last_seen_mono_ms < oldestSeen) {
                oldestSeen = active[i].last_seen_mono_ms;
                oldestIdx = i;
            }
        }
        if (oldestIdx + 1 < active.length) {
            active = active[0 .. oldestIdx] ~ active[oldestIdx + 1 .. $];
        } else {
            active = active[0 .. oldestIdx];
        }
    }
    active ~= sr;
    g_sessions = active;
}

bool lookupStudioSession(string tok, out string usernameOut, out string roleOut) {
    usernameOut = "";
    roleOut = "";
    if (tok.length < 16) return false;
    ulong nowMs = nowMonoMs();
    synchronized (ensureAuthMutex()) {
        for (size_t i = 0; i < g_sessions.length; i++) {
            if (g_sessions[i].token.length >= 16 && constantTimeEquals(g_sessions[i].token, tok)) {
                if (g_sessions[i].expires_mono_ms > 0 && nowMs >= g_sessions[i].expires_mono_ms) {
                    g_sessions = g_sessions[0 .. i] ~ g_sessions[i + 1 .. $];
                    return false;
                }
                g_sessions[i].last_seen_mono_ms = nowMs;
                if (g_sessions[i].expires_mono_ms > 0) {
                    g_sessions[i].expires_mono_ms = nowMs + STUDIO_SESSION_TTL_MS;
                }
                usernameOut = g_sessions[i].username;
                roleOut = normalizeStudioRole(g_sessions[i].role);
                return true;
            }
        }
    }
    return false;
}

void deleteStudioSession(string tok) {
    if (tok.length == 0) return;
    synchronized (ensureAuthMutex()) {
        SessionRecord[] kept;
        foreach (ref s; g_sessions) {
            if (!constantTimeEquals(s.token, tok)) {
                kept ~= s;
            }
        }
        g_sessions = kept;
    }
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            sqlite3_stmt* stmt = null;
            if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_sessions WHERE token=?1;", -1, &stmt, null) == SQLITE_OK) {
                sqlite3_bind_text(stmt, 1, tok.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(stmt);
                sqlite3_finalize(stmt);
            }
        }
    }
}

JSONValue resolveCurrentUser(string token) {
    initHttpServerState();
    JSONValue u = parseJSON(`{"username":"","role":"NONE","theme":"dark","locked":0}`);
    string cleanTok = token.strip();
    if (cleanTok.length > 0) {
        if (g_local_api_token.length >= 16 && constantTimeEquals(cleanTok, g_local_api_token)) {
            u["username"] = JSONValue("admin");
            u["role"] = JSONValue("ADMIN");
            return u;
        }
        if (g_bob_api_token.length >= 16 && constantTimeEquals(cleanTok, g_bob_api_token)) {
            u["username"] = JSONValue("mech-bob");
            u["role"] = JSONValue("BOB_EXEC");
            return u;
        }
        if (g_agent_api_token.length >= 16 && constantTimeEquals(cleanTok, g_agent_api_token)) {
            u["username"] = JSONValue("mech-agent");
            u["role"] = JSONValue("ROLE_PROPOSER");
            return u;
        }
        if (g_manager_token.strip().length >= 16 && constantTimeEquals(cleanTok, g_manager_token.strip())) {
            u["username"] = JSONValue("mech_manager");
            u["role"] = JSONValue("ADMIN");
            return u;
        }
        string sUser, sRole;
        if (lookupStudioSession(cleanTok, sUser, sRole)) {
            u["username"] = JSONValue(sUser);
            u["role"] = JSONValue(sRole);
            synchronized (ensureAuthMutex()) {
                foreach (ref ur; g_users) {
                    if (ur.username.toLower() == sUser.toLower()) {
                        u["theme"] = JSONValue(ur.theme.length ? ur.theme : "dark");
                        u["locked"] = JSONValue(ur.locked);
                        break;
                    }
                }
            }
            return u;
        }
        synchronized (ensureAuthMutex()) {
            foreach (ref ak; g_api_keys) {
                string kt = ak.key_token.strip();
                if (kt.length >= 16 && kt != "dev_bypass" && constantTimeEquals(kt, cleanTok)) {
                    u["username"] = JSONValue("apikey:" ~ ak.name);
                    u["role"] = JSONValue(normalizeStudioRole(ak.role));
                    return u;
                }
            }
        }
    }
    return u;
}

string generateSessionToken() {
    ubyte[24] rnd;
    bool ok = false;
    try {
        import core.sys.posix.fcntl : open, O_RDONLY;
        int fd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
        if (fd >= 0) {
            scope(exit) close(fd);
            ptrdiff_t n = read(fd, rnd.ptr, rnd.length);
            if (n == rnd.length) ok = true;
        }
    } catch (Exception) {}
    if (!ok) {
        auto h = sha256Of(format("%s:%d", nowTimeStr(), monotonicNs()));
        rnd[0 .. 24] = h[0 .. 24];
    }
    char[] hex = new char[](48);
    immutable string digits = "0123456789abcdef";
    foreach (i, b; rnd) {
        hex[i * 2]     = digits[(b >> 4) & 0xF];
        hex[i * 2 + 1] = digits[b & 0xF];
    }
    return "mech_sid_" ~ hex.idup;
}

bool isUiLoginRequired() {
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            string reqLogin = getSysKv(g_db, "require_ui_login", "true").strip().toLower();
            return !(reqLogin == "false" || reqLogin == "0");
        }
    }
    return true;
}

string createOrGetAutoUiSession() {
    initHttpServerState();
    ulong nowMs = nowMonoMs();
    synchronized (ensureAuthMutex()) {
        for (size_t i = 0; i < g_sessions.length; i++) {
            if (g_sessions[i].username == "admin" && g_sessions[i].token.startsWith("mech_sid_")) {
                if (g_sessions[i].expires_mono_ms == 0 || nowMs < g_sessions[i].expires_mono_ms) {
                    g_sessions[i].last_seen_mono_ms = nowMs;
                    if (g_sessions[i].expires_mono_ms > 0) {
                        g_sessions[i].expires_mono_ms = nowMs + STUDIO_SESSION_TTL_MS;
                    }
                    return g_sessions[i].token;
                }
            }
        }
        SessionRecord sr;
        sr.token = generateSessionToken();
        sr.username = "admin";
        sr.role = "ADMIN";
        sr.created_at = nowTimeStr();
        sr.created_mono_ms = nowMs;
        sr.last_seen_mono_ms = nowMs;
        sr.expires_mono_ms = nowMs + STUDIO_SESSION_TTL_MS;
        insertStudioSessionLocked(sr);
        return sr.token;
    }
}

JSONValue authenticateUserLogin(string username, string password, string clientIp = "", out int outHttpStatus) {
    outHttpStatus = 401;
    initHttpServerState();
    string ipKey = clientIp.strip().length ? clientIp.strip() : "unknown";
    ulong nowMs = nowMonoMs();

    synchronized (ensureAuthMutex()) {
        if (auto lw = ipKey in g_login_attempts) {
            if (lw.blocked_until_mono_ms > nowMs) {
                outHttpStatus = 429;
                return parseJSON(`{"ok":false,"error":"Too many failed login attempts. Try again in 60 seconds."}`);
            }
            if (nowMs - lw.window_start_mono_ms > LOGIN_RATE_WINDOW_MS) {
                g_login_attempts.remove(ipKey);
            }
        }
    }

    string un = username.strip();
    if (un.length == 0 || password.length == 0) {
        return parseJSON(`{"ok":false,"error":"Username and password are required"}`);
    }

    bool userFound = false;
    size_t userIdx = 0;
    UserRecord targetUser;
    synchronized (ensureAuthMutex()) {
        for (size_t i = 0; i < g_users.length; i++) {
            if (g_users[i].username.toLower() == un.toLower()) {
                userFound = true;
                userIdx = i;
                targetUser = g_users[i];
                break;
            }
        }
    }

    if (!userFound) {
        synchronized (ensureAuthMutex()) {
            auto w = ipKey in g_login_attempts;
            if (w is null) {
                enforceLoginAttemptsCapLocked(nowMs);
                g_login_attempts[ipKey] = LoginAttemptWindow(1, nowMs, 0);
            } else {
                w.count++;
                if (w.count >= LOGIN_RATE_MAX_FAILS) w.blocked_until_mono_ms = nowMs + LOGIN_RATE_WINDOW_MS;
            }
        }
        appendSecurityAuditLog(un, "LOGIN_FAILED", "Unknown username from " ~ ipKey);
        return parseJSON(`{"ok":false,"error":"Invalid username or password"}`);
    }

    if (targetUser.locked != 0) {
        outHttpStatus = 403;
        appendSecurityAuditLog(targetUser.username, "LOGIN_LOCKED", "Rejected login for locked user from " ~ ipKey);
        return parseJSON(`{"ok":false,"error":"Account is locked"}`);
    }

    bool needsUpgrade = false;
    bool passOk = verifyUserPassword(password, targetUser.password_hash, targetUser.salt, needsUpgrade);
    if (!passOk) {
        int newFails = 1;
        int newLocked = 0;
        synchronized (ensureAuthMutex()) {
            auto w = ipKey in g_login_attempts;
            if (w is null) {
                enforceLoginAttemptsCapLocked(nowMs);
                g_login_attempts[ipKey] = LoginAttemptWindow(1, nowMs, 0);
            } else {
                w.count++;
                if (w.count >= LOGIN_RATE_MAX_FAILS) w.blocked_until_mono_ms = nowMs + LOGIN_RATE_WINDOW_MS;
            }
            if (userIdx < g_users.length && g_users[userIdx].username == targetUser.username) {
                g_users[userIdx].failed_attempts++;
                newFails = g_users[userIdx].failed_attempts;
                int maxAtt = g_users[userIdx].max_attempts > 0 ? g_users[userIdx].max_attempts : 5;
                if (newFails >= maxAtt) {
                    g_users[userIdx].locked = 1;
                    newLocked = 1;
                }
            }
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE sys_users SET failed_attempts=?1, locked=?2 WHERE username=?3;", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_int(st, 1, newFails);
                    sqlite3_bind_int(st, 2, newLocked);
                    sqlite3_bind_text(st, 3, targetUser.username.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                }
            }
        }
        invalidateCachedStateAndTelemetry();
        appendSecurityAuditLog(targetUser.username, newLocked ? "ACCOUNT_LOCKED" : "LOGIN_FAILED", "Invalid password from " ~ ipKey);
        return parseJSON(`{"ok":false,"error":"Invalid username or password"}`);
    }

    string loginTs = nowTimeStr();
    string upgradedSalt = targetUser.salt;
    string upgradedHash = targetUser.password_hash;
    if (needsUpgrade) {
        upgradedHash = hashUserPasswordPbkdf2(password, upgradedSalt);
    }

    synchronized (ensureAuthMutex()) {
        g_login_attempts.remove(ipKey);
        if (userIdx < g_users.length && g_users[userIdx].username == targetUser.username) {
            g_users[userIdx].failed_attempts = 0;
            g_users[userIdx].last_login = loginTs;
            if (needsUpgrade) {
                g_users[userIdx].password_hash = upgradedHash;
                g_users[userIdx].salt = upgradedSalt;
            }
        }
    }
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "UPDATE sys_users SET password_hash=?1, salt=?2, failed_attempts=0, last_login=?3 WHERE username=?4;", -1, &st, null) == SQLITE_OK) {
                sqlite3_bind_text(st, 1, upgradedHash.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, upgradedSalt.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, loginTs.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, targetUser.username.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(st);
                sqlite3_finalize(st);
            }
        }
    }

    string normRole = normalizeStudioRole(targetUser.role);
    string theme = targetUser.theme.length ? targetUser.theme : "dark";
    string token = generateSessionToken();
    SessionRecord sr;
    sr.token = token;
    sr.username = targetUser.username;
    sr.role = normRole;
    sr.created_at = loginTs;
    sr.created_mono_ms = nowMs;
    sr.last_seen_mono_ms = nowMs;
    sr.expires_mono_ms = nowMs + STUDIO_SESSION_TTL_MS;
    synchronized (ensureAuthMutex()) {
        insertStudioSessionLocked(sr);
    }

    appendSecurityAuditLog(targetUser.username, "LOGIN_OK", "Authenticated Studio session (" ~ normRole ~ ") from " ~ ipKey);
    invalidateCachedStateAndTelemetry();

    outHttpStatus = 200;
    JSONValue res = parseJSON("{}");
    res["ok"] = JSONValue(true);
    res["token"] = JSONValue(token);
    JSONValue u = parseJSON("{}");
    u["username"] = JSONValue(targetUser.username);
    u["role"] = JSONValue(normRole);
    u["theme"] = JSONValue(theme);
    u["locked"] = JSONValue(0);
    res["user"] = u;
    return res;
}


string extractBobHeaderToken(ref HttpRequest req) {
    if (auto p = "x-mech-bob-token" in req.headers) {
        return (*p).strip();
    }
    return "";
}

bool isAuthenticatedBobExecToken(ref HttpRequest req) {
    if (g_bob_api_token.length == 0) {
        synchronized (g_db_mutex) {
            if (g_bob_api_token.length == 0) ensureBobApiToken(g_db);
        }
    }
    if (g_bob_api_token.length < 16) return false;
    string bobHdr = extractBobHeaderToken(req);
    if (bobHdr.length > 0) {
        return isLoopbackPeerIp(req.clientIp) && constantTimeEquals(bobHdr, g_bob_api_token);
    }
    string apiTok = extractRequestApiToken(req);
    if (apiTok.length > 0 && constantTimeEquals(apiTok, g_bob_api_token)) {
        return isLoopbackPeerIp(req.clientIp);
    }
    return false;
}

string extractAgentHeaderToken(ref HttpRequest req) {
    if (auto p = "x-mech-agent-token" in req.headers) {
        return (*p).strip();
    }
    return "";
}

bool isAuthenticatedAgentToken(ref HttpRequest req) {
    if (g_agent_api_token.length == 0) {
        synchronized (g_db_mutex) {
            if (g_agent_api_token.length == 0) ensureAgentApiToken(g_db);
        }
    }
    if (g_agent_api_token.length < 16) return false;
    string agHdr = extractAgentHeaderToken(req);
    if (agHdr.length > 0) {
        return isLoopbackPeerIp(req.clientIp) && constantTimeEquals(agHdr, g_agent_api_token);
    }
    string apiTok = extractRequestApiToken(req);
    if (apiTok.length > 0 && constantTimeEquals(apiTok, g_agent_api_token)) {
        return isLoopbackPeerIp(req.clientIp);
    }
    return false;
}

/// Strict allowlist for `ROLE_PROPOSER`: ONLY topology, incidents, listing/viewing proposals, and staging a new proposal.
bool isPermittedProposerRoute(string method, string path) pure nothrow @safe {
    if (method == "GET" || method == "HEAD") {
        if (path == "/api/agent/topology" ||
            path == "/api/agent/incidents" ||
            path == "/api/agent/proposals") {
            return true;
        }
        enum string pfx = "/api/agent/proposals/";
        if (path.length > pfx.length && path[0 .. pfx.length] == pfx) {
            string tail = path[pfx.length .. $];
            foreach (char c; tail) {
                if (c == '/') return false; // Blocks /approve, /reject, or nested actions!
            }
            return true;
        }
        return false;
    }
    if (method == "POST" && path == "/api/agent/proposals") {
        return true;
    }
    return false;
}

enum long BOB_HMAC_MAX_SKEW_SEC   = 30;
enum long BOB_NONCE_TTL_SEC       = 65;
enum size_t MAX_FIXED_NONCE_RING  = 4096;

/// Pre-allocated @nogc nothrow replay cache slot (zero heap strings, constant memory footprint).
struct FixedNonceCacheEntry {
    char[64] principal = 0;
    ubyte    principalLen = 0;
    char[96] nonce = 0;
    ubyte    nonceLen = 0;
    long     seenEpoch = 0;
}

import runtime.rt_sync : RtPiMutex;

struct FixedNonceReplayRing {
    FixedNonceCacheEntry[MAX_FIXED_NONCE_RING] slots;
    size_t cursor = 0;
    RtPiMutex mtx;

    bool checkAndInsert(const(char)[] principal, const(char)[] nonce, long nowEpoch) nothrow @nogc {
        if (principal.length == 0 || principal.length > 63 || nonce.length < 8 || nonce.length > 95) {
            return false;
        }
        mtx.lock();
        scope(exit) mtx.unlock();

        import core.stdc.string : memcmp, memcpy;
        for (size_t i = 0; i < MAX_FIXED_NONCE_RING; ++i) {
            const auto e = &slots[i];
            if (e.seenEpoch <= 0) continue;
            const long age = (nowEpoch >= e.seenEpoch) ? (nowEpoch - e.seenEpoch) : (e.seenEpoch - nowEpoch);
            if (age > BOB_NONCE_TTL_SEC) continue;
            if (e.principalLen == principal.length && e.nonceLen == nonce.length &&
                memcmp(e.principal.ptr, principal.ptr, principal.length) == 0 &&
                memcmp(e.nonce.ptr, nonce.ptr, nonce.length) == 0) {
                return false;
            }
        }
        const size_t idx = cursor & (MAX_FIXED_NONCE_RING - 1U);
        cursor++;
        auto dst = &slots[idx];
        memset(dst.principal.ptr, 0, dst.principal.length);
        memcpy(dst.principal.ptr, principal.ptr, principal.length);
        dst.principalLen = cast(ubyte)principal.length;
        memset(dst.nonce.ptr, 0, dst.nonce.length);
        memcpy(dst.nonce.ptr, nonce.ptr, nonce.length);
        dst.nonceLen = cast(ubyte)nonce.length;
        dst.seenEpoch = nowEpoch;
        return true;
    }

    void clearForTest() nothrow @nogc {
        mtx.lock();
        scope(exit) mtx.unlock();
        foreach (ref s; slots) s = FixedNonceCacheEntry.init;
        cursor = 0;
    }
}

__gshared FixedNonceReplayRing g_bob_nonce_ring;
__gshared FixedNonceReplayRing g_fleet_rpc_nonce_ring;
__gshared long g_bob_hmac_now_epoch_override = 0;

long currentBobAuthEpoch() nothrow @nogc {
    if (g_bob_hmac_now_epoch_override > 0) return g_bob_hmac_now_epoch_override;
    return cast(long)time(null);
}

bool decodeHexSecret32(string hexStr, out ubyte[32] outKey) pure nothrow @nogc {
    string s = hexStr;
    size_t a = 0, b = s.length;
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
    auto clean = s[a .. b];
    if (clean.length != 64) return false;
    for (size_t i = 0; i < 32; ++i) {
        int hi = -1, lo = -1;
        char c0 = clean[i * 2];
        char c1 = clean[i * 2 + 1];
        if (c0 >= '0' && c0 <= '9') hi = c0 - '0';
        else if (c0 >= 'a' && c0 <= 'f') hi = 10 + (c0 - 'a');
        else if (c0 >= 'A' && c0 <= 'F') hi = 10 + (c0 - 'A');
        if (c1 >= '0' && c1 <= '9') lo = c1 - '0';
        else if (c1 >= 'a' && c1 <= 'f') lo = 10 + (c1 - 'a');
        else if (c1 >= 'A' && c1 <= 'F') lo = 10 + (c1 - 'A');
        if (hi < 0 || lo < 0) return false;
        outKey[i] = cast(ubyte)((hi << 4) | lo);
    }
    return true;
}

string computeBobHmacSha256Hex(const ref ubyte[32] secretKey, string canonicalPayload) {
    auto hm = HMAC!SHA256(secretKey[]);
    hm.put(cast(const(ubyte)[])canonicalPayload);
    auto dig = hm.finish();
    return toHexString(dig).idup.toLower();
}

string computeBobRequestSignatureHex(
    const ref ubyte[32] secretKey,
    string method,
    string fullPath,
    string tsStr,
    string nonceStr,
    const(ubyte)[] bodyBytes
) {
    string bodyHash = toHexString(sha256Of(bodyBytes)).idup.toLower();
    string canon = method.toUpper() ~ "\n" ~ fullPath ~ "\n" ~ tsStr ~ "\n" ~ nonceStr ~ "\n" ~ bodyHash;
    return computeBobHmacSha256Hex(secretKey, canon);
}

string computeStudioResponseSignatureHex(
    const ref ubyte[32] secretKey,
    int statusCode,
    string studioTsStr,
    string reqNonceStr,
    const(ubyte)[] respBodyBytes
) {
    string bodyHash = toHexString(sha256Of(respBodyBytes)).idup.toLower();
    string canon = to!string(statusCode) ~ "\n" ~ studioTsStr ~ "\n" ~ reqNonceStr ~ "\n" ~ bodyHash;
    return computeBobHmacSha256Hex(secretKey, canon);
}

string getLocalStationId() {
    string id = "";
    synchronized (g_db_mutex) {
        if (g_db !is null) id = getSysKv(g_db, "node_uuid", "").strip();
    }
    return id.length > 0 ? id : "studio-local";
}

string getLocalStationAlias() {
    string aliasName = "";
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            aliasName = getSysKv(g_db, "station_alias", "").strip();
            if (aliasName.length == 0) aliasName = getSysKv(g_db, "node_name", "").strip();
        }
    }
    if (aliasName.length == 0) aliasName = detectCleanHostSlug();
    return aliasName.length > 0 ? aliasName : "studio";
}

string generateStudioBobPairingPinOnDb(sqlite3* db, int ttlSec = 300) {
    if (db is null) return "";
    string rndHex = generateCsprngHexBytes(8);
    ulong v = 0;
    foreach (char c; rndHex) {
        uint nib = (c >= '0' && c <= '9') ? cast(uint)(c - '0') : cast(uint)(10 + (c - 'a'));
        v = (v << 4) | nib;
    }
    uint pinNum = cast(uint)(100_000U + (v % 900_000UL));
    string pinStr = format("%06u", pinNum);
    string pinHash = toHexString(sha256Of(pinStr)).idup.toLower();
    long expEpoch = currentBobAuthEpoch() + (ttlSec > 0 ? ttlSec : 300);

    JSONValue st = parseJSON("{}");
    st["pin_sha256"]    = JSONValue(pinHash);
    st["expires_epoch"] = JSONValue(expEpoch);
    st["attempts"]      = JSONValue(0);
    setSysKv(db, "bob_pair_pin_state", st.toString());
    return pinStr;
}

string generateStudioBobPairingPin(int ttlSec = 300) {
    synchronized (g_db_mutex) {
        if (g_db is null) return "";
        return generateStudioBobPairingPinOnDb(g_db, ttlSec);
    }
}

private bool lookupPairedBobNodeSecret(string nodeId, out string outSecretHex) {
    outSecretHex = "";
    if (nodeId.length == 0 || nodeId.length > 96) return false;
    synchronized (g_db_mutex) {
        if (g_db is null) return false;
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(g_db, "SELECT hmac_secret_hex FROM bob_paired_nodes WHERE node_id=?1 LIMIT 1;", -1, &st, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(st);
            sqlite3_bind_text(st, 1, nodeId.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(st) == SQLITE_ROW) {
                outSecretHex = colText(st, 0).strip();
            }
        }
    }
    return outSecretHex.length == 64;
}

private void touchPairedBobNodeSeen(string nodeId) nothrow {
    try {
        long nowMs = cast(long)(monotonicNs() / 1_000_000UL);
        synchronized (g_db_mutex) {
            if (g_db is null) return;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db, "UPDATE bob_paired_nodes SET last_seen_ms=?1 WHERE node_id=?2;", -1, &st, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_int64(st, 1, nowMs);
                sqlite3_bind_text(st, 2, nodeId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(st);
            }
        }
    } catch (Throwable) {}
}

bool checkAndInsertBobNonce(const(char)[] nodeId, const(char)[] nonce, long nowEpoch) nothrow @nogc {
    return g_bob_nonce_ring.checkAndInsert(nodeId, nonce, nowEpoch);
}

bool checkAndInsertFleetRpcNonce(const(char)[] principal, const(char)[] nonce, long nowEpoch) nothrow @nogc {
    return g_fleet_rpc_nonce_ring.checkAndInsert(principal, nonce, nowEpoch);
}

string computeFleetRpcSignatureHex(
    string sharedToken,
    string method,
    string fullPath,
    string tsStr,
    string nonceStr,
    const(ubyte)[] bodyBytes
) {
    auto keyHash = sha256Of(cast(const(ubyte)[])sharedToken);
    ubyte[32] keyBytes = keyHash;
    string bodyHash = toHexString(sha256Of(bodyBytes)).idup.toLower();
    string canon = method.toUpper() ~ "\n" ~ fullPath ~ "\n" ~ tsStr ~ "\n" ~ nonceStr ~ "\n" ~ bodyHash;
    return computeBobHmacSha256Hex(keyBytes, canon);
}

/// Verify `HMAC-SHA256` signature, `+-30s` timestamp window, and `@nogc` fixed-ring nonce replay protection on Fleet RPC.
bool verifyFleetRpcHmacAndReplay(
    ref HttpRequest req,
    string sharedToken,
    out string errCode,
    out string errMsg
) {
    errCode = "";
    errMsg = "";
    string tsStr    = ("x-mech-rpc-ts" in req.headers)    ? req.headers["x-mech-rpc-ts"].strip()    : "";
    string nonceStr = ("x-mech-rpc-nonce" in req.headers) ? req.headers["x-mech-rpc-nonce"].strip() : "";
    string hmacStr  = ("x-mech-rpc-hmac" in req.headers)  ? req.headers["x-mech-rpc-hmac"].strip().toLower() : "";

    if (sharedToken.length < 16 || tsStr.length == 0 || nonceStr.length < 8 || nonceStr.length > 95 || hmacStr.length != 64) {
        errCode = "FLEET_RPC_HMAC_INVALID";
        errMsg  = "Missing or malformed X-Mech-Rpc-Ts/Nonce/Hmac headers";
        return false;
    }
    long reqEpoch = 0;
    try {
        reqEpoch = to!long(tsStr);
    } catch (Exception) {
        errCode = "FLEET_RPC_HMAC_INVALID";
        errMsg  = "Invalid X-Mech-Rpc-Ts epoch integer";
        return false;
    }
    long nowEpoch = currentBobAuthEpoch();
    long diff = nowEpoch >= reqEpoch ? (nowEpoch - reqEpoch) : (reqEpoch - nowEpoch);
    if (diff > BOB_HMAC_MAX_SKEW_SEC) {
        errCode = "FLEET_RPC_HMAC_EXPIRED";
        errMsg  = "X-Mech-Rpc-Ts outside +-30s replay window";
        return false;
    }
    string fullPath = req.query.length > 0 ? (req.path ~ "?" ~ req.query) : req.path;
    const(ubyte)[] bodyBytes = req.rawBody.length > 0 ? req.rawBody : cast(const(ubyte)[])req.bodyStr;
    string expectedSig = computeFleetRpcSignatureHex(sharedToken, req.method, fullPath, tsStr, nonceStr, bodyBytes);
    if (!constantTimeEquals(hmacStr, expectedSig)) {
        errCode = "FLEET_RPC_HMAC_INVALID";
        errMsg  = "Fleet RPC HMAC-SHA256 signature verification failed";
        return false;
    }
    string principal = sharedToken.length <= 24 ? sharedToken : sharedToken[0 .. 24];
    if (!checkAndInsertFleetRpcNonce(principal, nonceStr, nowEpoch)) {
        errCode = "FLEET_RPC_NONCE_REPLAY";
        errMsg  = "Replayed X-Mech-Rpc-Nonce rejected";
        return false;
    }
    return true;
}

void attachStudioMutualHmacHeaders(ref HttpResponse resp, string secretHex, string reqNonce) {
    ubyte[32] keyBytes;
    if (!decodeHexSecret32(secretHex, keyBytes)) return;
    string tsStr = to!string(currentBobAuthEpoch());
    string sig = computeStudioResponseSignatureHex(keyBytes, resp.status, tsStr, reqNonce, resp.bodyBytes);
    resp.extraHeaders["X-Studio-Node"] = getLocalStationId();
    resp.extraHeaders["X-Studio-Ts"]   = tsStr;
    resp.extraHeaders["X-Studio-Hmac"] = sig;
}

/// Enforce strict loopback-only isolation for local .bob_api_token, mutual HMAC-SHA256
/// verification for remote/paired Magistrate RPC, and /api/bob/* scope confinement.
/// Returns true if `gateResp` must be returned immediately to the caller.
bool enforceBobPrincipalGate(
    ref HttpRequest req,
    bool isDedicatedWebPort,
    out HttpResponse gateResp,
    out bool isBobPrincipal,
    out string outBobHmacSecretHex,
    out string outBobReqNonce
) {
    isBobPrincipal = false;
    outBobHmacSecretHex = "";
    outBobReqNonce = "";
    initHttpServerState();
    if (g_bob_api_token.length == 0) {
        synchronized (g_db_mutex) {
            if (g_bob_api_token.length == 0) ensureBobApiToken(g_db);
        }
    }

    // 1. Local loopback .bob_api_token path (strictly loopback-only)
    bool hasBobHdr = ("x-mech-bob-token" in req.headers) !is null;
    string bobHdr = hasBobHdr ? req.headers["x-mech-bob-token"].strip() : "";
    string genTok = extractRequestApiToken(req);
    bool genMatchesBob = (genTok.length > 0 && g_bob_api_token.length >= 16 && constantTimeEquals(genTok, g_bob_api_token));

    if (hasBobHdr || genMatchesBob) {
        if (!isLoopbackPeerIp(req.clientIp)) {
            appendSecurityAuditLog("mech-bob", "BOB_LOOPBACK_ONLY",
                "Rejected non-loopback BOB_EXEC token from " ~ req.clientIp ~ " on " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_LOOPBACK_ONLY","error":"BOB_EXEC token is restricted to loopback"}`,
                403
            );
            return true;
        }
        if (hasBobHdr && !(g_bob_api_token.length >= 16 && constantTimeEquals(bobHdr, g_bob_api_token))) {
            appendSecurityAuditLog("mech-bob", "BOB_AUTH_FAILED",
                "Invalid X-Mech-Bob-Token on " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_INVALID_TOKEN","error":"Invalid X-Mech-Bob-Token"}`,
                401
            );
            return true;
        }
        if (isDedicatedWebPort || (!req.path.startsWith("/api/bob/") && req.path != "/api/health")) {
            appendSecurityAuditLog("mech-bob", "BOB_SCOPE_FORBIDDEN",
                "Rejected BOB_EXEC token outside /api/bob/*: " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_SCOPE_FORBIDDEN","error":"BOB_EXEC principal is restricted exclusively to /api/bob/*"}`,
                403
            );
            return true;
        }
        isBobPrincipal = true;
        return false;
    }

    // 2. Never serve /api/bob/* on Web HMI (:12001)
    if (req.path.startsWith("/api/bob/") && isDedicatedWebPort) {
        gateResp = HttpResponse.json(
            `{"ok":false,"error_code":"BOB_SCOPE_FORBIDDEN","error":"Endpoint /api/bob/* is not served on Web HMI port"}`,
            403
        );
        return true;
    }

    // 3. One-time 6-digit PIN pairing exchange on POST /api/bob/pair (loopback or LAN/WireGuard)
    if (req.path == "/api/bob/pair" && req.method == "POST") {
        isBobPrincipal = true;
        return false;
    }

    // 4. Mutual HMAC-SHA256 Magistrate authentication (X-Bob-Node, X-Bob-Ts, X-Bob-Nonce, X-Bob-Hmac)
    bool hasAnyHmacHdr = ("x-bob-hmac" in req.headers) !is null ||
                         ("x-bob-node" in req.headers) !is null ||
                         ("x-bob-ts" in req.headers) !is null ||
                         ("x-bob-nonce" in req.headers) !is null;
    if (hasAnyHmacHdr) {
        if (isDedicatedWebPort || (!req.path.startsWith("/api/bob/") && req.path != "/api/health")) {
            appendSecurityAuditLog("mech-bob-hmac", "BOB_SCOPE_FORBIDDEN",
                "Rejected X-Bob-Hmac outside /api/bob/*: " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_SCOPE_FORBIDDEN","error":"Magistrate HMAC principal is restricted exclusively to /api/bob/*"}`,
                403
            );
            return true;
        }
        string nodeId   = ("x-bob-node" in req.headers)  ? req.headers["x-bob-node"].strip()  : "";
        string tsStr    = ("x-bob-ts" in req.headers)    ? req.headers["x-bob-ts"].strip()    : "";
        string nonceStr = ("x-bob-nonce" in req.headers) ? req.headers["x-bob-nonce"].strip() : "";
        string hmacStr  = ("x-bob-hmac" in req.headers)  ? req.headers["x-bob-hmac"].strip().toLower() : "";

        if (nodeId.length == 0 || nodeId.length > 63 || tsStr.length == 0 || nonceStr.length < 8 || nonceStr.length > 95 || hmacStr.length != 64) {
            appendSecurityAuditLog("mech-bob-hmac", "BOB_HMAC_MISSING_HEADERS",
                "Incomplete X-Bob-* HMAC headers from " ~ req.clientIp ~ " on " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_HMAC_INVALID","error":"Missing or malformed X-Bob-Node/Ts/Nonce/Hmac headers"}`,
                401
            );
            return true;
        }
        long reqEpoch = 0;
        try {
            reqEpoch = to!long(tsStr);
        } catch (Exception) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_HMAC_INVALID","error":"Invalid X-Bob-Ts epoch integer"}`,
                401
            );
            return true;
        }
        long nowEpoch = currentBobAuthEpoch();
        long diff = nowEpoch >= reqEpoch ? (nowEpoch - reqEpoch) : (reqEpoch - nowEpoch);
        if (diff > BOB_HMAC_MAX_SKEW_SEC) {
            appendSecurityAuditLog(nodeId, "BOB_HMAC_EXPIRED",
                format("Rejected skewed X-Bob-Ts (%ds skew) from %s on %s", diff, req.clientIp, req.path));
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_HMAC_EXPIRED","error":"X-Bob-Ts outside +-30s replay window"}`,
                401
            );
            return true;
        }

        string secretHex;
        ubyte[32] secretBytes;
        if (!lookupPairedBobNodeSecret(nodeId, secretHex) || !decodeHexSecret32(secretHex, secretBytes)) {
            appendSecurityAuditLog(nodeId, "BOB_NODE_UNPAIRED",
                "Rejected unknown X-Bob-Node '" ~ nodeId ~ "' from " ~ req.clientIp);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_NODE_UNPAIRED","error":"Unknown or unpaired X-Bob-Node"}`,
                401
            );
            return true;
        }

        string fullPath = req.query.length > 0 ? (req.path ~ "?" ~ req.query) : req.path;
        const(ubyte)[] bodyBytes = req.rawBody.length > 0 ? req.rawBody : cast(const(ubyte)[])req.bodyStr;
        string expectedSig = computeBobRequestSignatureHex(secretBytes, req.method, fullPath, tsStr, nonceStr, bodyBytes);
        if (!constantTimeEquals(hmacStr, expectedSig)) {
            appendSecurityAuditLog(nodeId, "BOB_HMAC_INVALID",
                "Invalid HMAC-SHA256 signature from " ~ req.clientIp ~ " on " ~ fullPath);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_HMAC_INVALID","error":"HMAC-SHA256 signature verification failed"}`,
                401
            );
            return true;
        }

        if (!checkAndInsertBobNonce(nodeId, nonceStr, nowEpoch)) {
            appendSecurityAuditLog(nodeId, "BOB_NONCE_REPLAY",
                "Rejected replayed X-Bob-Nonce from " ~ req.clientIp ~ " on " ~ fullPath);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_NONCE_REPLAY","error":"Replayed X-Bob-Nonce rejected"}`,
                401
            );
            return true;
        }

        touchPairedBobNodeSeen(nodeId);
        isBobPrincipal = true;
        outBobHmacSecretHex = secretHex;
        outBobReqNonce = nonceStr;
        return false;
    }

    if (req.path.startsWith("/api/bob/")) {
        if (!isLoopbackPeerIp(req.clientIp)) {
            appendSecurityAuditLog("anonymous", "BOB_HMAC_REQUIRED",
                "Rejected unsigned non-loopback /api/bob/* request from " ~ req.clientIp ~ ": " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"BOB_HMAC_REQUIRED","error":"Non-loopback /api/bob/* requires mutual HMAC-SHA256 headers"}`,
                401
            );
            return true;
        }
        // Allow ROLE_ADMIN local Studio sessions/tokens on loopback to inspect GET /api/bob/manifest for diagnostics
        if (req.path == "/api/bob/manifest" && (req.method == "GET" || req.method == "HEAD")) {
            string authErr;
            int authCode = 401;
            bool hasExplicitAdmin = false;
            if (genTok.length > 0 || extractSessionCookie(req).length > 0 || !isUiLoginRequired()) {
                hasExplicitAdmin = isAuthenticatedFleetOrLocalSession(req, false, authErr, authCode, ROLE_ADMIN);
            }
            if (!hasExplicitAdmin) {
                gateResp = HttpResponse.json(
                    `{"ok":false,"error_code":"BOB_ADMIN_REQUIRED","error":"GET /api/bob/manifest requires X-Mech-Bob-Token, X-Bob-Hmac, or loopback ROLE_ADMIN"}`,
                    authCode == 403 ? 403 : 401
                );
                return true;
            }
            return false;
        }
        gateResp = HttpResponse.json(
            `{"ok":false,"error_code":"BOB_TOKEN_REQUIRED","error":"Endpoint /api/bob/* requires X-Mech-Bob-Token or X-Bob-Hmac"}`,
            401
        );
        return true;
    }

    return false;
}

/// Enforce strict `ROLE_PROPOSER` least-privilege confinement (`X-Mech-Agent-Token`, `.agent_api_token`,
/// paired `X-Agent-Hmac`, or `ROLE_PROPOSER` API keys) and `ROLE_ADMIN` gating on `/api/agent/*`.
/// Returns true when `gateResp` must be returned immediately.
bool enforceAgentPrincipalGate(
    ref HttpRequest req,
    bool isDedicatedWebPort,
    out HttpResponse gateResp,
    out bool isAgentPrincipal,
    out string outAgentHmacSecretHex,
    out string outAgentReqNonce
) {
    isAgentPrincipal     = false;
    outAgentHmacSecretHex = "";
    outAgentReqNonce     = "";
    initHttpServerState();
    if (g_agent_api_token.length == 0) {
        synchronized (g_db_mutex) {
            if (g_agent_api_token.length == 0) ensureAgentApiToken(g_db);
        }
    }

    bool hasAgentHdr = ("x-mech-agent-token" in req.headers) !is null;
    string agentHdr  = hasAgentHdr ? req.headers["x-mech-agent-token"].strip() : "";
    string genTok    = extractRequestApiToken(req);
    bool genMatchesAgent = (genTok.length > 0 && g_agent_api_token.length >= 16 && constantTimeEquals(genTok, g_agent_api_token));

    bool genMatchesProposerKey = false;
    if (genTok.length >= 16 && !genMatchesAgent) {
        synchronized (ensureAuthMutex()) {
            foreach (ref ak; g_api_keys) {
                string kt = ak.key_token.strip();
                if (kt.length >= 16 && kt != "dev_bypass" && constantTimeEquals(kt, genTok)) {
                    if (normalizeStudioRole(ak.role) == "ROLE_PROPOSER") {
                        genMatchesProposerKey = true;
                    }
                    break;
                }
            }
        }
    }

    // 1. Local .agent_api_token or ROLE_PROPOSER API key path
    if (hasAgentHdr || genMatchesAgent || genMatchesProposerKey) {
        if ((hasAgentHdr || genMatchesAgent) && !isLoopbackPeerIp(req.clientIp)) {
            appendSecurityAuditLog("mech-agent", "AGENT_LOOPBACK_ONLY",
                "Rejected non-loopback .agent_api_token from " ~ req.clientIp ~ " on " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_LOOPBACK_ONLY","error":"X-Mech-Agent-Token is restricted to loopback; use paired HMAC for remote proposers"}`,
                403
            );
            return true;
        }
        if (hasAgentHdr && !(g_agent_api_token.length >= 16 && constantTimeEquals(agentHdr, g_agent_api_token))) {
            appendSecurityAuditLog("mech-agent", "AGENT_AUTH_FAILED",
                "Invalid X-Mech-Agent-Token on " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_INVALID_TOKEN","error":"Invalid X-Mech-Agent-Token"}`,
                401
            );
            return true;
        }
        if (isDedicatedWebPort || !isPermittedProposerRoute(req.method, req.path)) {
            appendSecurityAuditLog("mech-agent", "AGENT_PROPOSER_FORBIDDEN",
                "ROLE_PROPOSER blocked from non-proposer route " ~ req.method ~ " " ~ req.path);
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_PROPOSER_FORBIDDEN","error":"ROLE_PROPOSER is strictly isolated to GET /api/agent/{topology,incidents,proposals} and POST /api/agent/proposals"}`,
                403
            );
            return true;
        }
        isAgentPrincipal = true;
        return false;
    }

    // 2. Remote paired HMAC proposer headers (X-Agent-Node, X-Agent-Ts, X-Agent-Nonce, X-Agent-Hmac)
    bool hasAgentHmac = ("x-agent-hmac" in req.headers) !is null ||
                        ("x-agent-node" in req.headers) !is null ||
                        ("x-agent-ts" in req.headers) !is null ||
                        ("x-agent-nonce" in req.headers) !is null;
    if (hasAgentHmac) {
        string nodeId   = ("x-agent-node" in req.headers)  ? req.headers["x-agent-node"].strip()  : "";
        string tsStr    = ("x-agent-ts" in req.headers)    ? req.headers["x-agent-ts"].strip()    : "";
        string nonceStr = ("x-agent-nonce" in req.headers) ? req.headers["x-agent-nonce"].strip() : "";
        string hmacStr  = ("x-agent-hmac" in req.headers)  ? req.headers["x-agent-hmac"].strip().toLower() : "";

        if (nodeId.length == 0 || nodeId.length > 63 || tsStr.length == 0 || nonceStr.length < 8 || nonceStr.length > 95 || hmacStr.length != 64) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_HMAC_INVALID","error":"Missing or malformed X-Agent-Node/Ts/Nonce/Hmac headers"}`,
                401
            );
            return true;
        }
        long reqEpoch = 0;
        try { reqEpoch = to!long(tsStr); } catch (Exception) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_HMAC_INVALID","error":"Invalid X-Agent-Ts epoch integer"}`,
                401
            );
            return true;
        }
        long nowEpoch = currentBobAuthEpoch();
        long diff = nowEpoch >= reqEpoch ? (nowEpoch - reqEpoch) : (reqEpoch - nowEpoch);
        if (diff > BOB_HMAC_MAX_SKEW_SEC) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_HMAC_EXPIRED","error":"X-Agent-Ts outside +-30s replay window"}`,
                401
            );
            return true;
        }
        string secretHex;
        ubyte[32] secretBytes;
        if (!lookupPairedBobNodeSecret(nodeId, secretHex) || !decodeHexSecret32(secretHex, secretBytes)) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_NODE_UNPAIRED","error":"Unknown or unpaired X-Agent-Node"}`,
                401
            );
            return true;
        }
        string fullPath = req.query.length > 0 ? (req.path ~ "?" ~ req.query) : req.path;
        const(ubyte)[] bodyBytes = req.rawBody.length > 0 ? req.rawBody : cast(const(ubyte)[])req.bodyStr;
        string expectedSig = computeBobRequestSignatureHex(secretBytes, req.method, fullPath, tsStr, nonceStr, bodyBytes);
        if (!constantTimeEquals(hmacStr, expectedSig)) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_HMAC_INVALID","error":"HMAC-SHA256 signature verification failed"}`,
                401
            );
            return true;
        }
        if (!checkAndInsertBobNonce("agent:" ~ nodeId, nonceStr, nowEpoch)) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_NONCE_REPLAY","error":"Replayed X-Agent-Nonce rejected"}`,
                401
            );
            return true;
        }
        if (isDedicatedWebPort || !isPermittedProposerRoute(req.method, req.path)) {
            gateResp = HttpResponse.json(
                `{"ok":false,"error_code":"AGENT_PROPOSER_FORBIDDEN","error":"Remote HMAC proposer is strictly isolated to read/propose endpoints"}`,
                403
            );
            return true;
        }
        isAgentPrincipal     = true;
        outAgentHmacSecretHex = secretHex;
        outAgentReqNonce     = nonceStr;
        return false;
    }

    // 3. Never serve /api/agent/* on Web HMI (:12001)
    if (req.path.startsWith("/api/agent/") && isDedicatedWebPort) {
        gateResp = HttpResponse.json(
            `{"ok":false,"error_code":"AGENT_SCOPE_FORBIDDEN","error":"Endpoint /api/agent/* is not served on Web HMI port"}`,
            403
        );
        return true;
    }

    return false;
}

string extractRequestApiToken(ref HttpRequest req) {
    foreach (hdrKey; ["x-mech-token", "x-mech-manager-token", "x-mech-api-key", "x-api-key"]) {
        if (auto p = hdrKey in req.headers) {
            string v = (*p).strip();
            if (v.length > 0 && v != "dev_bypass") return v;
        }
    }
    if (auto pa = "authorization" in req.headers) {
        string a = (*pa).strip();
        if (a.length > 7 && a[0 .. 7].toLower() == "bearer ") {
            string v = a[7 .. $].strip();
            if (v.length > 0 && v != "dev_bypass") return v;
        }
    }
    // Security [MED-02]: URL query string ?token= / ?api_key= authentication permanently removed!
    return "";
}

string extractSessionCookie(ref HttpRequest req) {
    if (auto pc = "cookie" in req.headers) {
        foreach (part; (*pc).split(";")) {
            string kv = part.strip();
            if (kv.startsWith("mech_sid=")) {
                return kv["mech_sid=".length .. $].strip();
            }
        }
    }
    return "";
}

bool isValidSessionToken(string tok) {
    string u, r;
    return lookupStudioSession(tok, u, r);
}

bool isValidPairedPeerToken(string tok) {
    if (tok.length < 16 || tok == "dev_bypass") return false;
    ensureDevicesMutex();
    DeviceDef[] devSnap;
    synchronized (g_devices_mutex) {
        devSnap = g_devices.dup;
    }
    foreach (ref d; devSnap) {
        string pUp = d.protocol.strip().toUpper();
        string sUp = d.sub_protocol.strip().toUpper();
        if (pUp == "LOCAL_SQLITE") continue;
        if (!d.paired && pUp != "MECH_PEER" && sUp != "MECH_PEER") continue;
        string dt = d.api_token.strip();
        if (dt.length >= 16 && dt != "dev_bypass" && constantTimeEquals(dt, tok)) {
            return true;
        }
    }
    return false;
}

bool isCrossSiteCsrfRequest(ref HttpRequest req) {
    string hostStr = "";
    if (auto hostHdr = "host" in req.headers) {
        hostStr = (*hostHdr).strip().toLower();
    }
    bool verifiedSameOrigin = false;

    if (auto orig = "origin" in req.headers) {
        string o = (*orig).strip().toLower();
        if (o.length == 0 || o == "null") {
            return true; // Reject sandboxed iframe / file: / data: Origin: null
        }
        if (hostStr.length == 0) return true;
        if (o != ("http://" ~ hostStr) && o != ("https://" ~ hostStr)) {
            return true;
        }
        verifiedSameOrigin = true;
    }

    if (auto sfs = "sec-fetch-site" in req.headers) {
        string v = (*sfs).strip().toLower();
        if (v != "same-origin") {
            return true;
        }
        verifiedSameOrigin = true;
    }

    if (req.method != "GET" && req.method != "HEAD") {
        // Explicit API token headers (X-Mech-Token / Authorization: Bearer) cannot be sent
        // automatically by cross-site browser forms or no-cors requests without preflight.
        if (extractRequestApiToken(req).length > 0 || extractAgentHeaderToken(req).length > 0) {
            return false;
        }
        if (auto xrw = "x-requested-with" in req.headers) {
            if ((*xrw).strip().length > 0) {
                verifiedSameOrigin = true;
            }
        }
        // State-mutating browser/cookie requests MUST carry Origin==Host, Sec-Fetch-Site: same-origin,
        // or X-Requested-With — even on loopback 127.0.0.1 / ::1 (P2-04)!
        if (!verifiedSameOrigin) {
            return true;
        }
    }
    return false;
}

bool isSameOriginBrowserUiRequest(ref HttpRequest req) {
    if (isCrossSiteCsrfRequest(req)) return false;
    if (auto sfs = "sec-fetch-site" in req.headers) {
        if ((*sfs).strip().toLower() == "same-origin") return true;
    }
    if (auto hostHdr = "host" in req.headers) {
        string h = (*hostHdr).strip().toLower();
        if (h.length > 0) {
            if (auto orig = "origin" in req.headers) {
                string o = (*orig).strip().toLower();
                if (o == ("http://" ~ h) || o == ("https://" ~ h)) return true;
            }
            if ((req.method == "GET" || req.method == "HEAD")) {
                if (auto refH = "referer" in req.headers) {
                    string rf = (*refH).strip().toLower();
                    if (rf.startsWith("http://" ~ h ~ "/") || rf == ("http://" ~ h) ||
                        rf.startsWith("https://" ~ h ~ "/") || rf == ("https://" ~ h)) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

bool isAuthenticatedFleetRpcRequest(ref HttpRequest req, out string authError, out int statusCode) {
    authError = "";
    statusCode = 200;
    initHttpServerState();
    if (g_local_api_token.length == 0 || g_node_uuid.length == 0) {
        synchronized (g_db_mutex) {
            ensureLocalApiToken(g_db);
            ensureNodeFleetIdentity(g_db);
        }
    }
    bool isMutatingRpc = !(req.method == "GET" || req.method == "HEAD") || req.path.endsWith("/set");
    int minRpcRole = isMutatingRpc ? ROLE_OPERATOR : ROLE_READONLY;
    string tok = extractRequestApiToken(req);

    bool enforceOptionalFleetHmac(string matchedSecret) {
        bool hasRpcHmacHdr = ("x-mech-rpc-hmac" in req.headers) !is null ||
                             ("x-mech-rpc-ts" in req.headers) !is null ||
                             ("x-mech-rpc-nonce" in req.headers) !is null;
        if (!hasRpcHmacHdr) return true;
        string hCode, hErr;
        if (!verifyFleetRpcHmacAndReplay(req, matchedSecret, hCode, hErr)) {
            statusCode = 401;
            authError = hCode ~ ": " ~ hErr;
            return false;
        }
        return true;
    }
    if (tok.length == 0) {
        string sid = extractSessionCookie(req);
        string sUser, sRole;
        if (sid.length > 0 && !isCrossSiteCsrfRequest(req) && lookupStudioSession(sid, sUser, sRole)) {
            if (studioRoleRank(sRole) < minRpcRole) {
                statusCode = 403;
                authError = "Insufficient session role (" ~ sRole ~ ") for RPC mutation";
                return false;
            }
            return true;
        }
        bool hadDevBypass = false;
        if (auto pt = "x-mech-token" in req.headers) {
            if ((*pt).strip() == "dev_bypass") hadDevBypass = true;
        }
        statusCode = 401;
        authError = hadDevBypass
            ? "Rejected legacy dev_bypass token: pair peer device in Devices to sync X-Mech-Token"
            : "Missing X-Mech-Token header: pair peer device in Devices to authenticate Fleet RPC";
        return false;
    }
    if (g_local_api_token.length >= 16 && constantTimeEquals(tok, g_local_api_token)) {
        return enforceOptionalFleetHmac(g_local_api_token);
    }
    string mgrTok = g_manager_token.strip();
    if (mgrTok.length >= 16 && constantTimeEquals(tok, mgrTok)) {
        return enforceOptionalFleetHmac(mgrTok);
    }

    bool matchedKey = false;
    string matchedRole = "";
    string matchedTokVal = "";
    synchronized (ensureAuthMutex()) {
        foreach (ref ak; g_api_keys) {
            string kt = ak.key_token.strip();
            if (kt.length >= 16 && kt != "dev_bypass" && constantTimeEquals(kt, tok)) {
                matchedKey = true;
                matchedRole = normalizeStudioRole(ak.role);
                matchedTokVal = kt;
                break;
            }
        }
    }
    if (matchedKey) {
        if (studioRoleRank(matchedRole) < minRpcRole) {
            statusCode = 403;
            authError = "Insufficient API key role (" ~ matchedRole ~ ")";
            return false;
        }
        return enforceOptionalFleetHmac(matchedTokVal);
    }

    if (isValidPairedPeerToken(tok)) {
        return enforceOptionalFleetHmac(tok);
    }

    string sUser, sRole;
    if (lookupStudioSession(tok, sUser, sRole)) {
        if (studioRoleRank(sRole) < minRpcRole) {
            statusCode = 403;
            authError = "Insufficient session role (" ~ sRole ~ ")";
            return false;
        }
        return true;
    }

    statusCode = 403;
    authError = "Unauthorized X-Mech-Token: peer token does not match local node, manager, or any paired device";
    return false;
}

bool isAuthenticatedFleetOrLocalSession(ref HttpRequest req, bool requireManagerOrLocalOnly, out string authError, out int statusCode, int minRole = -1) {
    authError = "";
    statusCode = 200;
    initHttpServerState();
    if (g_local_api_token.length == 0 || g_node_uuid.length == 0) {
        synchronized (g_db_mutex) {
            ensureLocalApiToken(g_db);
            ensureNodeFleetIdentity(g_db);
        }
    }
    int reqRole = minRole >= 0 ? minRole : requiredRoleForStudioRoute(req.method, req.path);
    if (requireManagerOrLocalOnly && reqRole < ROLE_ADMIN) {
        reqRole = ROLE_ADMIN;
    }

    string tok = extractRequestApiToken(req);
    if (tok.length > 0) {
        if (g_local_api_token.length >= 16 && constantTimeEquals(tok, g_local_api_token)) return true;
        string mgrTok = g_manager_token.strip();
        if (mgrTok.length >= 16 && constantTimeEquals(tok, mgrTok)) return true;

        bool matchedKey = false;
        string keyRole = "";
        synchronized (ensureAuthMutex()) {
            foreach (ref ak; g_api_keys) {
                string kt = ak.key_token.strip();
                if (kt.length >= 16 && kt != "dev_bypass" && constantTimeEquals(kt, tok)) {
                    matchedKey = true;
                    keyRole = normalizeStudioRole(ak.role);
                    ak.last_used = nowTimeStr();
                    break;
                }
            }
        }
        if (matchedKey) {
            if (studioRoleRank(keyRole) < reqRole) {
                statusCode = 403;
                authError = "Insufficient API key role (" ~ keyRole ~ ") for " ~ req.path;
                return false;
            }
            return true;
        }

        string sUser, sRole;
        if (lookupStudioSession(tok, sUser, sRole)) {
            if (studioRoleRank(sRole) < reqRole) {
                statusCode = 403;
                authError = "Insufficient user role (" ~ sRole ~ ") for " ~ req.path;
                return false;
            }
            return true;
        }

        // Security [CRIT-06]: Paired peer tokens (isValidPairedPeerToken) are NEVER accepted here!
        statusCode = 403;
        authError = "Unauthorized X-Mech-Token (paired peer tokens are restricted to /api/rpc/* and /api/fleet/status)";
        return false;
    }

    if (req.method != "GET" && req.method != "HEAD" && isCrossSiteCsrfRequest(req)) {
        statusCode = 403;
        authError = "Blocked cross-origin CSRF request";
        return false;
    }

    string sid = extractSessionCookie(req);
    string sidUser, sidRole;
    if (sid.length > 0 && lookupStudioSession(sid, sidUser, sidRole)) {
        if (studioRoleRank(sidRole) < reqRole) {
            statusCode = 403;
            authError = "Insufficient user role (" ~ sidRole ~ ") for " ~ req.path;
            return false;
        }
        return true;
    }

    if (!isUiLoginRequired() && isLoopbackPeerIp(req.clientIp)) {
        return true;
    }

    statusCode = 401;
    authError = "Missing X-Mech-Token header or authenticated Studio session";
    return false;
}


bool isHttpsForwardedRequest(ref const(HttpRequest) req) pure {
    if (auto p = "x-forwarded-proto" in req.headers) {
        string v = (*p).strip().toLower();
        auto comma = v.indexOf(",");
        if (comma >= 0) v = v[0 .. comma].strip();
        return v == "https";
    }
    return false;
}

string formatStudioSessionCookie(ref const(HttpRequest) req, string sid, bool clear = false) {
    string sec = isHttpsForwardedRequest(req) ? "; Secure" : "";
    if (clear) {
        return "mech_sid=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0" ~ sec;
    }
    return format("mech_sid=%s; HttpOnly; SameSite=Strict; Path=/%s", sid, sec);
}

HttpResponse dispatchPreAuthRoutes(ref HttpRequest req, out bool matched) {
    matched = true;
    if (req.path == "/api/auth/login" && req.method == "POST") {
        if (isCrossSiteCsrfRequest(req)) {
            return HttpResponse.json(`{"ok":false,"error":"Blocked cross-origin CSRF request"}`, 403);
        }
        auto p = parseBodyJson(req);
        int stCode = 401;
        auto res = authenticateUserLogin(jStr(p, "username"), jStr(p, "password"), req.clientIp, stCode);
        HttpResponse r = HttpResponse.jsonVal(res, stCode);
        if (stCode == 200 && "token" in res && res["token"].type == JSONType.string) {
            r.extraHeaders["Set-Cookie"] = formatStudioSessionCookie(req, res["token"].str, false);
        }
        return r;
    }
    if (req.path == "/api/auth/logout") {
        if (req.method != "POST") {
            return HttpResponse.json(`{"ok":false,"error":"Method Not Allowed (use POST)"}`, 405);
        }
        if (isCrossSiteCsrfRequest(req)) {
            return HttpResponse.json(`{"ok":false,"error":"Blocked cross-origin CSRF request"}`, 403);
        }
        string hdrTok = extractRequestApiToken(req);
        string sidTok = extractSessionCookie(req);
        if (hdrTok.length > 0) deleteStudioSession(hdrTok);
        if (sidTok.length > 0 && sidTok != hdrTok) deleteStudioSession(sidTok);
        HttpResponse r = HttpResponse.json(`{"ok":true}`);
        r.extraHeaders["Set-Cookie"] = formatStudioSessionCookie(req, "", true);
        return r;
    }

    matched = false;
    return HttpResponse.init;
}

HttpResponse dispatchAuthAdminRoutes(ref HttpRequest req, JSONValue currentUser, out bool matched) {
    matched = true;
    // User Portal preferences & PBKDF2 password self-service (unaliased from /api/auth/logout!)
    if (req.path == "/api/auth/portal" && req.method == "POST") {
        auto p = parseBodyJson(req);
        string targetUname = jStr(currentUser, "username", "").strip();
        if (targetUname.length == 0 || targetUname.startsWith("apikey:") || targetUname == "mech_manager") {
            targetUname = "admin";
        }
        string curPass = jStr(p, "current_password");
        string newPass = jStr(p, "new_password");
        string newTheme = jStr(p, "theme", "dark").strip().toLower();
        if (newTheme != "light" && newTheme != "dark") newTheme = "dark";

        string updatedHash = "";
        string updatedSalt = "";
        bool changingPass = (newPass.length > 0);
        if (changingPass && newPass.length < 8) {
            return HttpResponse.json(`{"ok":false,"error":"New password must be at least 8 characters"}`, 400);
        }
        if (changingPass && curPass.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Current password is required to change password"}`, 403);
        }

        bool foundU = false;
        synchronized (ensureAuthMutex()) {
            for (size_t i = 0; i < g_users.length; i++) {
                if (g_users[i].username.toLower() == targetUname.toLower()) {
                    foundU = true;
                    targetUname = g_users[i].username;
                    if (changingPass) {
                        bool dummyUp;
                        if (!verifyUserPassword(curPass, g_users[i].password_hash, g_users[i].salt, dummyUp)) {
                            return HttpResponse.json(`{"ok":false,"error":"Current password is incorrect"}`, 403);
                        }
                        updatedHash = hashUserPasswordPbkdf2(newPass, updatedSalt);
                        g_users[i].password_hash = updatedHash;
                        g_users[i].salt = updatedSalt;
                    } else {
                        updatedHash = g_users[i].password_hash;
                        updatedSalt = g_users[i].salt;
                    }
                    g_users[i].theme = newTheme;
                    break;
                }
            }
        }
        if (!foundU) {
            return HttpResponse.json(`{"ok":false,"error":"User record not found"}`, 404);
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE sys_users SET password_hash=?1, salt=?2, theme=?3 WHERE username=?4;", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_text(st, 1, updatedHash.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 2, updatedSalt.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 3, newTheme.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 4, targetUname.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                }
            }
        }
        if (changingPass) {
            appendSecurityAuditLog(targetUname, "PASSWORD_UPDATED", "Updated portal PBKDF2 password");
        }
        rebuildCachedStateAndTelemetry();
        JSONValue r = parseJSON(`{"ok":true}`);
        r["theme"] = JSONValue(newTheme);
        return HttpResponse.jsonVal(r);
    }

    // ADMIN RBAC User, API Key & Security Audit Log Management Routes (/api/admin/*)
    if (req.path == "/api/admin/user/save" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        string rawUname = jStr(p, "username").strip().toLower();
        string origUname = jStr(p, "original_username").strip().toLower();
        if (rawUname.length < 2 || rawUname.length > 64) {
            return HttpResponse.json(`{"ok":false,"error":"Username must be 2..64 characters"}`, 400);
        }
        foreach (char c; rawUname) {
            if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.')) {
                return HttpResponse.json(`{"ok":false,"error":"Username may only contain [a-z0-9_.-]"}`, 400);
            }
        }
        string role = normalizeStudioRole(jStr(p, "role", "OPERATOR"));
        string theme = jStr(p, "theme", "dark").strip().toLower() == "light" ? "light" : "dark";
        int maxAtt = cast(int)jLong(p, "max_attempts", 5);
        if (maxAtt < 1) maxAtt = 5;
        int locked = jBool(p, "locked", false) ? 1 : 0;
        string newPass = jStr(p, "new_password");
        string nowTs = nowTimeStr();

        string pwHash = "";
        string pwSalt = "";
        string createdTs = nowTs;
        string lastLoginTs = "NEVER";
        int failedAtt = locked ? maxAtt : 0;

        synchronized (ensureAuthMutex()) {
            string lookup = origUname.length > 0 ? origUname : rawUname;
            bool existed = false;
            size_t existIdx = 0;
            for (size_t i = 0; i < g_users.length; i++) {
                if (g_users[i].username.toLower() == lookup) {
                    existed = true;
                    existIdx = i;
                    pwHash = g_users[i].password_hash;
                    pwSalt = g_users[i].salt;
                    createdTs = g_users[i].created_at.length ? g_users[i].created_at : nowTs;
                    lastLoginTs = g_users[i].last_login;
                    if (locked == 0) failedAtt = 0;
                    else failedAtt = g_users[i].failed_attempts;
                    break;
                }
            }
            if (!existed && newPass.length < 8) {
                return HttpResponse.json(`{"ok":false,"error":"Password (>= 8 chars) is required when creating a new user"}`, 400);
            }
            if (newPass.length > 0) {
                if (newPass.length < 8) {
                    return HttpResponse.json(`{"ok":false,"error":"New password must be at least 8 characters"}`, 400);
                }
                pwHash = hashUserPasswordPbkdf2(newPass, pwSalt);
            }
            UserRecord ur = UserRecord(rawUname, pwHash, pwSalt, role, theme, createdTs, lastLoginTs, failedAtt, maxAtt, locked);
            if (existed) {
                g_users[existIdx] = ur;
            } else {
                g_users ~= ur;
            }
        }

        synchronized (g_db_mutex) {
            if (g_db !is null) {
                if (origUname.length > 0 && origUname != rawUname) {
                    sqlite3_stmt* delSt = null;
                    if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_users WHERE lower(username)=?1;", -1, &delSt, null) == SQLITE_OK) {
                        sqlite3_bind_text(delSt, 1, origUname.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(delSt);
                        sqlite3_finalize(delSt);
                    }
                }
                sqlite3_stmt* upSt = null;
                string sql = "INSERT INTO sys_users (username, password_hash, salt, role, theme, created_at, last_login, failed_attempts, max_attempts, locked) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10) ON CONFLICT(username) DO UPDATE SET password_hash=excluded.password_hash, salt=excluded.salt, role=excluded.role, theme=excluded.theme, failed_attempts=excluded.failed_attempts, max_attempts=excluded.max_attempts, locked=excluded.locked;";
                if (sqlite3_prepare_v2(g_db, sql.toStringz(), -1, &upSt, null) == SQLITE_OK) {
                    sqlite3_bind_text(upSt, 1, rawUname.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 2, pwHash.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 3, pwSalt.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 4, role.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 5, theme.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 6, createdTs.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(upSt, 7, lastLoginTs.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(upSt, 8, failedAtt);
                    sqlite3_bind_int(upSt, 9, maxAtt);
                    sqlite3_bind_int(upSt, 10, locked);
                    sqlite3_step(upSt);
                    sqlite3_finalize(upSt);
                }
            }
        }
        appendSecurityAuditLog(actor, "USER_SAVE", format("Saved user '%s' (role=%s)", rawUname, role));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/admin/user/unlock" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        string uname = jStr(p, "username").strip().toLower();
        if (uname.length == 0) return HttpResponse.json(`{"ok":false,"error":"Missing username"}`, 400);
        synchronized (ensureAuthMutex()) {
            for (size_t i = 0; i < g_users.length; i++) {
                if (g_users[i].username.toLower() == uname) {
                    g_users[i].locked = 0;
                    g_users[i].failed_attempts = 0;
                }
            }
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "UPDATE sys_users SET locked=0, failed_attempts=0 WHERE lower(username)=?1;", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_text(st, 1, uname.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                }
            }
        }
        appendSecurityAuditLog(actor, "USER_UNLOCK", "Unlocked user '" ~ uname ~ "'");
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/admin/user/delete" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        string uname = jStr(p, "username").strip().toLower();
        if (uname.length == 0 || uname == "admin") {
            return HttpResponse.json(`{"ok":false,"error":"Primary 'admin' account cannot be deleted"}`, 400);
        }
        synchronized (ensureAuthMutex()) {
            UserRecord[] keptU;
            foreach (ref u; g_users) {
                if (u.username.toLower() != uname) keptU ~= u;
            }
            g_users = keptU;
            SessionRecord[] keptS;
            foreach (ref s; g_sessions) {
                if (s.username.toLower() != uname) keptS ~= s;
            }
            g_sessions = keptS;
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_users WHERE lower(username)=?1;", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_text(st, 1, uname.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                }
            }
        }
        appendSecurityAuditLog(actor, "USER_DELETE", "Deleted user '" ~ uname ~ "'");
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/admin/apikey/create" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        string label = jStr(p, "name").strip();
        if (label.length == 0) return HttpResponse.json(`{"ok":false,"error":"API key name is required"}`, 400);
        string role = normalizeStudioRole(jStr(p, "role", "ENGINEER"));
        string rawTok = "mech_ak_" ~ generateCsprngHex(24);
        string prefix = rawTok[0 .. 14] ~ "...";
        string kHash = toHexString(sha256Of(rawTok)).idup.toLower();
        string ts = nowTimeStr();
        long newId = 0;

        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "INSERT INTO sys_api_keys (name, key_prefix, key_hash, role, created_by, created_at, last_used, key_token) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'NEVER', ?7);", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_text(st, 1, label.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 2, prefix.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 3, kHash.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 4, role.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 5, actor.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 6, ts.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st, 7, rawTok.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                    newId = sqlite3_last_insert_rowid(g_db);
                }
            }
        }
        ApiKeyRecord ak = ApiKeyRecord(newId > 0 ? newId : cast(long)(nowMonoMs() & 0x7FFFFFFF), label, prefix, kHash, rawTok, role, actor, ts, "NEVER");
        synchronized (ensureAuthMutex()) {
            g_api_keys ~= ak;
        }
        appendSecurityAuditLog(actor, "APIKEY_CREATE", format("Created API key '%s' (role=%s)", label, role));
        rebuildCachedStateAndTelemetry();

        JSONValue r = parseJSON(`{"ok":true}`);
        JSONValue kj = parseJSON("{}");
        kj["id"] = JSONValue(ak.id);
        kj["name"] = JSONValue(ak.name);
        kj["role"] = JSONValue(ak.role);
        kj["key_prefix"] = JSONValue(ak.key_prefix);
        kj["key_token"] = JSONValue(rawTok);
        kj["created_at"] = JSONValue(ts);
        r["key"] = kj;
        return HttpResponse.jsonVal(r);
    }

    if (req.path == "/api/admin/apikey/revoke" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        long keyId = jLong(p, "id", -1);
        if (keyId <= 0) return HttpResponse.json(`{"ok":false,"error":"Invalid API key id"}`, 400);
        synchronized (ensureAuthMutex()) {
            ApiKeyRecord[] kept;
            foreach (ref ak; g_api_keys) {
                if (ak.id != keyId || ak.name == "node_local_token") kept ~= ak;
            }
            g_api_keys = kept;
        }
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sqlite3_stmt* st = null;
                if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_api_keys WHERE id=?1 AND name!='node_local_token';", -1, &st, null) == SQLITE_OK) {
                    sqlite3_bind_int64(st, 1, keyId);
                    sqlite3_step(st);
                    sqlite3_finalize(st);
                }
            }
        }
        appendSecurityAuditLog(actor, "APIKEY_REVOKE", format("Revoked API key id=%d", keyId));
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    if (req.path == "/api/admin/logs/clear" && req.method == "POST") {
        string actor = jStr(currentUser, "username", "admin");
        auto p = parseBodyJson(req);
        long keepRecent = jLong(p, "keep_recent", 0);
        if (keepRecent < 0) keepRecent = 0;
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                if (keepRecent == 0) {
                    execSql(g_db, "DELETE FROM security_logs;");
                } else {
                    sqlite3_stmt* st = null;
                    if (sqlite3_prepare_v2(g_db, "DELETE FROM security_logs WHERE id NOT IN (SELECT id FROM security_logs ORDER BY id DESC LIMIT ?1);", -1, &st, null) == SQLITE_OK) {
                        sqlite3_bind_int64(st, 1, keepRecent);
                        sqlite3_step(st);
                        sqlite3_finalize(st);
                    }
                }
            }
        }
        synchronized (ensureAuditMutex()) {
            if (keepRecent == 0 || g_security_logs.length == 0) {
                g_security_logs = [];
            } else if (cast(size_t)keepRecent < g_security_logs.length) {
                g_security_logs = g_security_logs[0 .. cast(size_t)keepRecent];
            }
        }
        appendSecurityAuditLog(actor, "AUDIT_CLEAR", "Cleared security audit logs");
        rebuildCachedStateAndTelemetry();
        return HttpResponse.json(`{"ok":true}`);
    }

    // Authenticated endpoint for copying the local node's X-Mech-Token in Studio UI
    if (req.path == "/api/auth/local_token" && (req.method == "GET" || req.method == "POST")) {
        string authErr;
        int authCode = 401;
        if (!isAuthenticatedFleetOrLocalSession(req, true, authErr, authCode)) {
            return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(authErr).toString()), authCode);
        }
        if (g_local_api_token.length == 0) {
            synchronized (g_db_mutex) { ensureLocalApiToken(g_db); }
        }
        JSONValue r = parseJSON(`{"ok":true}`);
        r["local_api_token"] = JSONValue(g_local_api_token);
        return HttpResponse.jsonVal(r);
    }


    matched = false;
    return HttpResponse.init;
}
