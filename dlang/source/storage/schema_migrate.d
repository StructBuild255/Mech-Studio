module storage.schema_migrate;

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
import std.file : exists, readText, write, copy, remove, dirEntries, SpanMode, getSize, isDir, mkdirRecurse, thisExePath, getcwd;
import std.path : baseName, dirName, buildPath, buildNormalizedPath;
import std.digest.sha : sha1Of, sha256Of, SHA256, toHexString;
import std.digest.hmac : HMAC;
import std.process : execute, executeShell, pipeProcess, Redirect, wait, environment;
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
import storage.cartridge_hydrate;
import storage.snapshot_vault;
import storage.historian_outbox;

enum string MECH_STUDIO_VERSION      = "1.9.2";
enum string DEFAULT_STUDIO_CONF_PATH = "/etc/mech/studio.conf";

__gshared string g_exec_root_override = "";
__gshared string g_workspace_root_cached = "";
__gshared int    g_apt_repo_configured_override = -1; // -1 = auto, 0 = false, 1 = true
__gshared string g_apt_sources_dir_override     = "";

@property string WORKSPACE_ROOT() nothrow {
    if (g_exec_root_override.length > 0) return g_exec_root_override;
    if (g_workspace_root_cached.length > 0) return g_workspace_root_cached;
    try {
        string resolved = "";
        string envWs = environment.get("MECH_EXEC_ROOT", environment.get("MECH_WORKSPACE_ROOT", "")).strip();
        if (envWs.length > 0 && exists(envWs)) {
            resolved = buildNormalizedPath(envWs);
        }
        if (resolved.length == 0) {
            try {
                string exeDir = buildNormalizedPath(dirName(thisExePath()));
                if (exists(buildPath(exeDir, "ui")) || exists(buildPath(exeDir, "hal_build")) ||
                    exists(buildPath(exeDir, "dlang")) || exists(buildPath(exeDir, "mech_studio.sqlite"))) {
                    resolved = exeDir;
                }
            } catch (Exception) {}
        }
        if (resolved.length == 0) {
            try {
                string cwd = buildNormalizedPath(getcwd());
                if (exists(buildPath(cwd, "ui")) || exists(buildPath(cwd, "hal_build")) ||
                    exists(buildPath(cwd, "dlang")) || exists(buildPath(cwd, "mech_studio.sqlite"))) {
                    resolved = cwd;
                }
            } catch (Exception) {}
        }
        if (resolved.length == 0) {
            if (exists("/usr/lib/mech/mech-studio/ui")) resolved = "/usr/lib/mech/mech-studio";
            else if (exists("/opt/Mech-Studio")) resolved = "/opt/Mech-Studio";
            else if (exists("/opt/MechStudio")) resolved = "/opt/MechStudio";
            else {
                try { resolved = buildNormalizedPath(dirName(thisExePath())); } catch (Exception) {}
            }
        }
        if (resolved.length == 0) resolved = "/opt/MechStudio";
        g_workspace_root_cached = resolved;
        return resolved;
    } catch (Throwable) {
        return "/opt/MechStudio";
    }
}

__gshared string g_data_dir_override = "";
__gshared string g_starter_cartridge_path = "";

@property string STUDIO_DATA_ROOT() nothrow {
    return g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT;
}

@property string CONNECTOR_DATA_DIR() nothrow {
    try {
        if (g_data_dir_override.length > 0) return buildPath(g_data_dir_override, "data");
        return buildPath(WORKSPACE_ROOT, "data");
    }
    catch (Throwable) { return WORKSPACE_ROOT ~ "/data"; }
}

@property string CARTRIDGE_PIN_FILE() nothrow {
    try {
        if (g_data_dir_override.length > 0) return buildPath(g_data_dir_override, ".mech_cartridge.json");
        return buildPath(WORKSPACE_ROOT, ".mech_cartridge.json");
    }
    catch (Throwable) { return WORKSPACE_ROOT ~ "/.mech_cartridge.json"; }
}

__gshared string g_active_cartridge_path = "";
__gshared string g_custom_cartridge_dir = "";

void initWorkspacePaths() nothrow {
    try {
        if (g_data_dir_override.length == 0) {
            string envDd = environment.get("MECH_DATA_DIR", "").strip();
            if (envDd.length > 0) {
                mkdirRecurse(envDd);
                g_data_dir_override = buildNormalizedPath(envDd);
            }
        } else {
            mkdirRecurse(g_data_dir_override);
        }
        string envBd = environment.get("MECH_BUILD_DIR", "").strip();
        if (envBd.length > 0) {
            g_mech_build_dir = buildNormalizedPath(envBd);
        }
        string envSc = environment.get("MECH_STARTER_CARTRIDGE", "").strip();
        if (envSc.length > 0) {
            g_starter_cartridge_path = buildNormalizedPath(envSc);
        }
        string baseRoot = g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT;
        g_hal_cache_dir = buildPath(baseRoot, "hal_cache");
        if (g_data_dir_override.length > 0) {
            import hmi.widget_spec : g_hmi_run_dir_override;
            g_hmi_run_dir_override = buildPath(g_data_dir_override, "run");
        }
        if (g_active_cartridge_path.length == 0) {
            g_active_cartridge_path = buildPath(baseRoot, "mech_studio.sqlite");
        }
        if (g_custom_cartridge_dir.length == 0) {
            g_custom_cartridge_dir = baseRoot;
        }
    } catch (Throwable) {}
}

bool parseStudioConfigFile(string confPath, ref ushort mainPort, ref ushort webPort, ref int mlPort) nothrow {
    try {
        if (confPath.length == 0 || !exists(confPath)) return false;
        string raw = readText(confPath);
        foreach (line; raw.split("\n")) {
            string s = line.strip();
            if (s.length == 0 || s[0] == '#' || s[0] == ';') continue;
            auto eq = s.indexOf("=");
            if (eq <= 0) continue;
            string k = s[0 .. eq].strip().toLower();
            string v = s[eq + 1 .. $].strip();
            if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
                v = v[1 .. $ - 1].strip();
            }
            if (v.length == 0) continue;
            switch (k) {
                case "mech_exec_root":
                case "exec_root":
                case "workspace_root":
                    g_exec_root_override = buildNormalizedPath(v);
                    g_workspace_root_cached = "";
                    break;
                case "mech_data_dir":
                case "data_dir":
                    g_data_dir_override = buildNormalizedPath(v);
                    g_active_cartridge_path = "";
                    g_custom_cartridge_dir = "";
                    break;
                case "mech_build_dir":
                case "build_dir":
                    g_mech_build_dir = buildNormalizedPath(v);
                    break;
                case "mech_shm_path":
                case "shm_path":
                    g_shm_path_override = v;
                    break;
                case "mech_starter_cartridge":
                case "starter_cartridge":
                    g_starter_cartridge_path = buildNormalizedPath(v);
                    break;
                case "mech_studio_port":
                case "port":
                case "studio_port":
                    try { mainPort = to!ushort(v); } catch (Exception) {}
                    break;
                case "mech_webapp_port":
                case "webapp_port":
                case "hmi_port":
                    try { webPort = to!ushort(v); } catch (Exception) {}
                    break;
                case "mech_mechlink_port":
                case "mechlink_port":
                    try { mlPort = to!int(v); } catch (Exception) {}
                    break;
                case "apt_repo_configured":
                case "mech_apt_repo_configured": {
                    string vl = v.toLower();
                    g_apt_repo_configured_override = (vl == "1" || vl == "true" || vl == "yes" || vl == "on") ? 1 : 0;
                    break;
                }
                case "mech_require_rt":
                case "require_rt": {
                    import scheduler : setRequireRtMode;
                    string vl = v.toLower();
                    setRequireRtMode(vl == "1" || vl == "true" || vl == "yes" || vl == "on");
                    break;
                }
                default:
                    break;
            }
        }
        initWorkspacePaths();
        return true;
    } catch (Throwable) {
        return false;
    }
}

bool isAptRepoConfigured() nothrow {
    if (g_apt_repo_configured_override == 1) return true;
    if (g_apt_repo_configured_override == 0) return false;
    try {
        string confPath = DEFAULT_STUDIO_CONF_PATH;
        if (exists(confPath)) {
            foreach (line; readText(confPath).split("\n")) {
                string s = line.strip();
                if (s.length == 0 || s[0] == '#' || s[0] == ';') continue;
                auto eq = s.indexOf("=");
                if (eq <= 0) continue;
                string k = s[0 .. eq].strip().toLower();
                if (k == "apt_repo_configured" || k == "mech_apt_repo_configured") {
                    string v = s[eq + 1 .. $].strip();
                    if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
                        v = v[1 .. $ - 1].strip();
                    }
                    string vl = v.toLower();
                    return (vl == "1" || vl == "true" || vl == "yes" || vl == "on");
                }
            }
        }
        string aptDir = g_apt_sources_dir_override.length > 0 ? g_apt_sources_dir_override : "/etc/apt/sources.list.d";
        if (aptDir.length > 0 && exists(aptDir) && isDir(aptDir)) {
            foreach (de; dirEntries(aptDir, SpanMode.shallow)) {
                string bn = baseName(de.name).toLower();
                if (bn.indexOf("mech") >= 0 && (bn.endsWith(".list") || bn.endsWith(".sources"))) {
                    return true;
                }
            }
        }
    } catch (Throwable) {}
    return false;
}

bool ensureStarterCartridgeIfMissing(string targetPath = "", string blueprintPath = "") nothrow {
    try {
        string dst = targetPath.length > 0 ? targetPath : g_active_cartridge_path;
        if (dst.length == 0 || exists(dst)) return false;
        string src = blueprintPath.length > 0 ? blueprintPath : g_starter_cartridge_path;
        if (src.length == 0 && g_data_dir_override.length > 0 && exists("/usr/share/mech/cartridges/studio-base.sqlite")) {
            src = "/usr/share/mech/cartridges/studio-base.sqlite";
        }
        if (src.length == 0 || !exists(src)) return false;
        string parent = dirName(dst);
        if (parent.length > 0 && !exists(parent)) mkdirRecurse(parent);
        string tmpDst = dst ~ ".seed_tmp";
        copy(src, tmpDst);
        chmod(tmpDst.toStringz(), octal!600);
        if (rename(tmpDst.toStringz(), dst.toStringz()) != 0) {
            try { if (exists(tmpDst)) remove(tmpDst); } catch (Exception) {}
            return false;
        }
        enforceStrictSqlitePerms(dst);
        return true;
    } catch (Throwable) {
        return false;
    }
}
__gshared sqlite3* g_db = null;
__gshared Mutex g_db_mutex;
__gshared Mutex g_devices_mutex;
__gshared Mutex g_device_serial_mutex;
__gshared Mutex g_ai_mutex;
__gshared Mutex g_historian_mutex;
__gshared Mutex g_historian_io_mutex;
__gshared Mutex g_auth_mutex;
__gshared Mutex g_audit_mutex;
__gshared sqlite3* g_historian_db = null;
__gshared string g_historian_db_path = "";
__gshared sqlite3_stmt* g_historian_ins_stmt = null;
__gshared string g_historian_ins_table = "";
__gshared sqlite3*[string] g_outbox_sqlite_handles;


void initCoreSync() {
    initWorkspacePaths();
    import net.http_core : g_state_cache_mutex, g_sessions_mutex, g_term_mutex;
    if (g_service_boot_mono_ns == 0) g_service_boot_mono_ns = monotonicNs();
    if (g_gvl_mutex is null) g_gvl_mutex = newPiMutex();
    import core.sync.condition : Condition;
    if (g_watcher_q_mutex is null) g_watcher_q_mutex = new Mutex();
    if (g_watcher_q_cond is null) g_watcher_q_cond = new Condition(g_watcher_q_mutex);
    ensureGlobalMetaRwMutex();
    if (g_db_mutex is null) g_db_mutex = new Mutex();
    if (g_device_serial_mutex is null) g_device_serial_mutex = new Mutex();
    if (g_auth_mutex is null) g_auth_mutex = new Mutex();
    if (g_audit_mutex is null) g_audit_mutex = new Mutex();
    if (g_historian_io_mutex is null) g_historian_io_mutex = new Mutex();
    ensureDevicesMutex();
    ensureAiMutex();
    ensureHistorianMutex();
    ensureDbOutboxMutex();
    ensureWebhookQueueMutex();
    ensureWebappMutex();
    import runtime.job_queue : ensureQueueMutex;
    ensureQueueMutex();
    import hal.hal_mech_mini : ensureMechMiniMutex;
    import hal.hal_mechlink : ensureMechLinkMutex;
    import hal.hal_port_sniffer : ensurePortSnifferMutex;
    import hal.hal_parport : ensureParportMutex;
    import hal.hal_comedi : ensureComediMutex;
    import hal.hal_mech_driver_net : ensureMechDriverNetMutex;
    ensureMechMiniMutex();
    ensureMechLinkMutex();
    ensurePortSnifferMutex();
    ensureParportMutex();
    ensureComediMutex();
    ensureMechDriverNetMutex();
    if (g_hmi_mutex is null) g_hmi_mutex = new Mutex();
    ensureProcessMapperMutex();
    ensureDataPrimMutex();
    if (g_discord_mutex is null) g_discord_mutex = new Mutex();
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
    ensureHalMutex();
    ensureRpcPeerMutex();
    if (g_block_mutex is null) g_block_mutex = newPiMutex();
    if (g_compile_mutex is null) g_compile_mutex = newPiMutex();
    if (g_retire_mutex is null) g_retire_mutex = newPiMutex();
    if (g_task_mutex is null) g_task_mutex = newPiMutex();
    if (g_ctrl_mutex is null) g_ctrl_mutex = newPiMutex();
    if (g_state_cache_mutex is null) g_state_cache_mutex = new Mutex();
    if (g_sessions_mutex is null) g_sessions_mutex = new Mutex();
    if (g_term_mutex is null) g_term_mutex = new Mutex();
    import runtime.equipment_bundles : initEquipmentBundlesSync;
    initEquipmentBundlesSync();
}

Mutex ensureAuthMutex() nothrow {
    if (g_auth_mutex is null) {
        try {
            synchronized {
                if (g_auth_mutex is null) g_auth_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
    return g_auth_mutex;
}

Mutex ensureAuditMutex() nothrow {
    if (g_audit_mutex is null) {
        try {
            synchronized {
                if (g_audit_mutex is null) g_audit_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
    return g_audit_mutex;
}

Mutex ensureHistorianIoMutex() nothrow {
    if (g_historian_io_mutex is null) {
        try {
            synchronized {
                if (g_historian_io_mutex is null) g_historian_io_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
    return g_historian_io_mutex;
}

void ensureDevicesMutex() nothrow {
    if (g_devices_mutex is null || g_device_serial_mutex is null) {
        try {
            synchronized {
                if (g_devices_mutex is null) g_devices_mutex = new Mutex();
                if (g_device_serial_mutex is null) g_device_serial_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
}

void ensureAiMutex() nothrow {
    if (g_ai_mutex is null) {
        try {
            synchronized {
                if (g_ai_mutex is null) g_ai_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
}

void ensureHistorianMutex() nothrow {
    if (g_historian_mutex is null) {
        try {
            synchronized {
                if (g_historian_mutex is null) g_historian_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
}
__gshared string g_cached_host_ip = "";
__gshared ulong g_host_ip_scan_ns = 0;
__gshared double g_sys_ram_limit_mb = 256.0;
__gshared ulong  g_service_boot_mono_ns = 0;
__gshared double g_fast_rss_mb = 14.2;
__gshared ulong  g_fast_rss_scan_ns = 0;

ulong nowMonoMs() nothrow @nogc {
    return monotonicNs() / 1_000_000UL;
}

double getServiceUptimeMs() nothrow @nogc {
    ulong nowNs = monotonicNs();
    if (g_service_boot_mono_ns == 0 || nowNs < g_service_boot_mono_ns) {
        g_service_boot_mono_ns = nowNs;
        return 0.0;
    }
    return cast(double)((nowNs - g_service_boot_mono_ns) / 1_000_000UL);
}

double readProcessRssMbFast() nothrow @nogc {
    ulong nowNs = monotonicNs();
    if (g_fast_rss_scan_ns > 0 && nowNs > g_fast_rss_scan_ns && (nowNs - g_fast_rss_scan_ns) < 1_000_000_000UL) {
        return g_fast_rss_mb;
    }
    g_fast_rss_scan_ns = nowNs;
    import core.sys.posix.fcntl : open, O_RDONLY;
    int fd = open("/proc/self/statm", O_RDONLY | LINUX_O_CLOEXEC);
    if (fd >= 0) {
        char[128] buf = 0;
        auto n = posixRead(fd, buf.ptr, buf.length - 1);
        posixClose(fd);
        if (n > 0) {
            size_t i = 0;
            while (i < cast(size_t)n && (buf[i] == ' ' || buf[i] == '\t')) i++;
            while (i < cast(size_t)n && buf[i] >= '0' && buf[i] <= '9') i++;
            while (i < cast(size_t)n && (buf[i] == ' ' || buf[i] == '\t')) i++;
            ulong pages = 0;
            bool gotDigit = false;
            while (i < cast(size_t)n && buf[i] >= '0' && buf[i] <= '9') {
                pages = pages * 10 + cast(ulong)(buf[i] - '0');
                gotDigit = true;
                i++;
            }
            if (gotDigit && pages > 0) {
                double mb = (cast(double)pages * 4096.0) / (1024.0 * 1024.0);
                g_fast_rss_mb = cast(double)(cast(long)(mb * 10.0 + 0.5)) / 10.0;
            }
        }
    }
    return g_fast_rss_mb;
}

string detectHostPrimaryIp() {
    ulong nowNs = monotonicNs();
    if (g_cached_host_ip.length > 0 && nowNs > g_host_ip_scan_ns && (nowNs - g_host_ip_scan_ns) < 30_000_000_000UL) {
        return g_cached_host_ip;
    }
    g_host_ip_scan_ns = nowNs;
    try {
        auto res = executeShell("hostname -I 2>/dev/null | awk '{print $1}'");
        if (res.status == 0) {
            string ip = res.output.strip();
            if (ip.length >= 7) {
                g_cached_host_ip = ip;
                return ip;
            }
        }
    } catch (Exception) {}
    if (g_cached_host_ip.length == 0) g_cached_host_ip = "127.0.0.1";
    return g_cached_host_ip;
}

struct FamilyDef {
    string name;
    string description;
}

struct DeviceDef {
    string name;
    string protocol = "TCP_SOCKET";
    string address = "127.0.0.1";
    int port = 502;
    string api_key = "";
    string headers_json = "{}";
    string description = "";
    string last_status = "READY";
    double last_latency_ms = 0.0;
    string db_name = "";
    string db_user = "";
    string db_password = "";
    bool failover_enabled = true;
    string failover_sqlite_file = "local_failover.sqlite";
    bool auto_schema = true;
    int spooled_count = 0;
    string default_table = "telemetry_log";
    long total_inserted = 0;
    string last_error = "";
    string tag_bindings_json = "{}";
    int poll_enabled = 0;
    int poll_ms = 1000;
    string last_raw_frame = "";
    string last_frame_ts = "";
    string macros_json = "{}";
    string group_name = "GENERAL";
    string comm_method = "ETHERNET";
    string local_iface = "ANY";
    int baud_rate = 115200;
    string data_framing = "8N1";
    string line_term = "\\n";
    int station_id = 1;
    string sub_protocol = "";
    bool online = false;
    ulong last_seen_ms = 0;
    uint consec_failures = 0;
    int serial_fd = -1;
    ulong serial_inode = 0;
    string api_token = "";
    bool paired = false;
    string wg_ip = "";
    string physical_endpoint_ip = "";
    string wg_public_key = "";
    int wg_listen_port = 51820;
    string node_uuid = "";
    string hal_profile = "";
    bool dtr_reset_on_open = false;
}

struct UserRecord {
    string username;
    string password_hash;
    string salt;
    string role = "ADMIN";
    string theme = "dark";
    string created_at;
    string last_login;
    int failed_attempts = 0;
    int max_attempts = 5;
    int locked = 0;
}

struct SessionRecord {
    string token;
    string username;
    string role;
    string created_at;
    double expires_at = 0.0;
    ulong created_mono_ms = 0;
    ulong last_seen_mono_ms = 0;
    ulong expires_mono_ms = 0;
}

struct ApiKeyRecord {
    long id;
    string name;
    string key_prefix;
    string key_hash;
    string key_token;
    string role = "ENGINEER";
    string created_by = "admin";
    string created_at;
    string last_used = "NEVER";
}

struct SecurityLogRecord {
    long id;
    string timestamp;
    string username;
    string action;
    string detail;
}

struct GeofenceDef {
    long id;
    string name;
    double center_lat = 0.0;
    double center_lon = 0.0;
    double radius_m = 150.0;
    string radius_unit = "ft";
    double radius_val = 500.0;
    string on_enter_block = "NONE";
    string on_exit_block = "NONE";
    bool enabled = true;
    int inside_state = 0;
    long trigger_count = 0;
    string last_event = "NEVER";
}

struct AiModelDef {
    string name = "alert_dispatcher";
    string engine_type = "OLLAMA_LLM";
    string endpoint = "http://127.0.0.1:11434";
    string model_id = "llama3.2";
    string api_key = "";
    string system_prompt = "Edge AI Industrial Voice & LLM Tool Dispatcher.";
    string watch_globals = "temp_f,target_temp_f,humidity,pressure_inhg,heater_active,heater_mode,fault_msg";
    string output_global = "fault_msg";
    string last_output = "READY";
    long sample_count = 0;
    string model_blob_json = "{}";
    string tool_family = "ALL";
}

struct HistorianCfg {
    bool enabled = true;
    string connector = "local_historian";
    string table = "sensor_telemetry";
    string interval_mode = "5s";
    long retention_limit = 10000;
    string[] tags = ["temp_f", "humidity", "pressure_inhg", "heater_active"];
    long row_count = 0;
    string last_logged_at = "NEVER";
    long total_batches = 0;
}

struct PackageDef {
    long id;
    string module_name;
    string alias_name;
    int enabled = 1;
    string status = "LOADED";
    string error_msg = "";
}

struct CppPackageDef {
    long id;
    string name;
    string headers_csv;
    string libs_flags;
    string sys_pkg;
    int enabled = 1;
    string description = "";
}

__gshared FamilyDef[] g_families;
__gshared DeviceDef[] g_devices;
__gshared UserRecord[] g_users;
__gshared SessionRecord[] g_sessions;
__gshared ApiKeyRecord[] g_api_keys;
__gshared SecurityLogRecord[] g_security_logs;
alias g_audit_log = g_security_logs;

enum uint PBKDF2_ITERATIONS = 100_000;

bool constantTimeEqualsBytes(const(ubyte)[] a, const(ubyte)[] b) nothrow @nogc {
    import core.volatile : volatileLoad, volatileStore;
    size_t diff = a.length ^ b.length;
    size_t maxLen = a.length > b.length ? a.length : b.length;
    for (size_t i = 0; i < maxLen; i++) {
        ubyte ba = i < a.length ? a[i] : 0;
        ubyte bb = i < b.length ? b[i] : 0;
        diff |= cast(size_t)(ba ^ bb);
    }
    volatileStore(&diff, diff);
    return volatileLoad(&diff) == 0 && a.length > 0;
}

bool constantTimeEquals(string a, string b) nothrow @nogc {
    return constantTimeEqualsBytes(cast(const(ubyte)[])a, cast(const(ubyte)[])b);
}

string generateCsprngHex(size_t numBytes) {
    if (numBytes == 0) numBytes = 16;
    ubyte[] rnd = new ubyte[numBytes];
    bool ok = false;
    int ufd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
    if (ufd >= 0) {
        size_t got = 0;
        while (got < numBytes) {
            auto n = posixRead(ufd, rnd.ptr + got, numBytes - got);
            if (n <= 0) break;
            got += cast(size_t)n;
        }
        posixClose(ufd);
        ok = (got == numBytes);
    }
    if (!ok) {
        auto digest = sha256Of(format("%s:%d:%s", detectCleanHostSlug(), monotonicNs(), nowTimeStr()));
        for (size_t i = 0; i < numBytes; i++) rnd[i] = digest[i % digest.length];
    }
    static immutable char[16] hexDigits = "0123456789abcdef";
    char[] outChars = new char[numBytes * 2];
    for (size_t i = 0; i < numBytes; i++) {
        outChars[i * 2]     = hexDigits[(rnd[i] >> 4) & 0xF];
        outChars[i * 2 + 1] = hexDigits[rnd[i] & 0xF];
    }
    return outChars.idup;
}

private int hexNibbleVal(char c) nothrow @nogc {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

ubyte[] decodeHexBytes(string hexStr) nothrow {
    try {
        string h = hexStr.strip();
        if (h.length == 0 || (h.length % 2) != 0) return [];
        ubyte[] outBytes = new ubyte[h.length / 2];
        for (size_t i = 0; i < outBytes.length; i++) {
            int hi = hexNibbleVal(h[i * 2]);
            int lo = hexNibbleVal(h[i * 2 + 1]);
            if (hi < 0 || lo < 0) return [];
            outBytes[i] = cast(ubyte)((hi << 4) | lo);
        }
        return outBytes;
    } catch (Throwable) {
        return [];
    }
}

string pbkdf2HmacSha256Hex(string password, const(ubyte)[] saltBytes, uint iterations = PBKDF2_ITERATIONS) {
    if (iterations < 1000) iterations = PBKDF2_ITERATIONS;
    const(ubyte)[] keyBytes = cast(const(ubyte)[])password;
    ubyte[4] blockIdx = [0, 0, 0, 1];
    auto hmac = HMAC!SHA256(keyBytes);
    hmac.put(saltBytes);
    hmac.put(blockIdx[]);
    ubyte[32] u = hmac.finish();
    ubyte[32] t = u;
    for (uint iter = 1; iter < iterations; iter++) {
        auto hNext = HMAC!SHA256(keyBytes);
        hNext.put(u[]);
        u = hNext.finish();
        for (size_t b = 0; b < 32; b++) {
            t[b] ^= u[b];
        }
    }
    return toHexString(t).idup.toLower();
}

string hashUserPasswordPbkdf2(string password, out string saltHexOut) {
    saltHexOut = generateCsprngHex(16);
    ubyte[] saltBytes = decodeHexBytes(saltHexOut);
    string dkHex = pbkdf2HmacSha256Hex(password, saltBytes, PBKDF2_ITERATIONS);
    return format("pbkdf2_sha256$%u$%s$%s", PBKDF2_ITERATIONS, saltHexOut, dkHex);
}

string hashUserPasswordPbkdf2(string password) {
    string dummySalt;
    return hashUserPasswordPbkdf2(password, dummySalt);
}

bool verifyUserPassword(string password, string storedHash, string storedSalt, out bool needsUpgrade) {
    needsUpgrade = false;
    string sh = storedHash.strip();
    if (sh.length == 0 || password.length == 0) return false;
    if (sh.startsWith("pbkdf2_sha256$")) {
        auto parts = sh.split("$");
        if (parts.length == 4) {
            uint iters = PBKDF2_ITERATIONS;
            try { iters = to!uint(parts[1]); } catch (Exception) { return false; }
            if (iters < 10_000 || iters > 2_000_000) return false;
            ubyte[] saltBytes = decodeHexBytes(parts[2]);
            if (saltBytes.length < 8) return false;
            string expectedHex = parts[3].strip().toLower();
            string computedHex = pbkdf2HmacSha256Hex(password, saltBytes, iters);
            if (constantTimeEquals(computedHex, expectedHex)) {
                needsUpgrade = (iters < PBKDF2_ITERATIONS);
                return true;
            }
        }
        return false;
    }
    // Legacy 64-char hex SHA-256 migration ONLY (plaintext comparison permanently removed)
    if (sh.length == 64) {
        string expectLower = sh.toLower();
        if (storedSalt.length > 0) {
            string cand1 = toHexString(sha256Of(storedSalt ~ ":" ~ password)).idup.toLower();
            if (constantTimeEquals(cand1, expectLower)) {
                needsUpgrade = true;
                return true;
            }
            string cand2 = toHexString(sha256Of(password ~ storedSalt)).idup.toLower();
            if (constantTimeEquals(cand2, expectLower)) {
                needsUpgrade = true;
                return true;
            }
        }
        string candRaw = toHexString(sha256Of(password)).idup.toLower();
        if (constantTimeEquals(candRaw, expectLower)) {
            needsUpgrade = true;
            return true;
        }
    }
    return false;
}

void appendSecurityAuditLog(string username, string action, string detail) nothrow {
    try {
        string ts = nowTimeStr();
        string cleanUser = username.strip().length > 0 ? username.strip() : "system";
        long newId = 0;
        if (g_db_mutex !is null) {
            synchronized (g_db_mutex) {
                if (g_db !is null) {
                    sqlite3_stmt* stmt = null;
                    if (sqlite3_prepare_v2(g_db, "INSERT INTO security_logs (timestamp, username, action, detail) VALUES (?1, ?2, ?3, ?4);", -1, &stmt, null) == SQLITE_OK) {
                        sqlite3_bind_text(stmt, 1, ts.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(stmt, 2, cleanUser.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(stmt, 3, action.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(stmt, 4, detail.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(stmt);
                        sqlite3_finalize(stmt);
                        newId = sqlite3_last_insert_rowid(g_db);
                    }
                }
            }
        }
        auto amtx = ensureAuditMutex();
        if (amtx !is null) {
            synchronized (amtx) {
                if (newId <= 0) newId = cast(long)g_security_logs.length + 1;
                SecurityLogRecord rec = SecurityLogRecord(newId, ts, cleanUser, action, detail);
                if (g_security_logs.length >= 200) {
                    g_security_logs = [rec] ~ g_security_logs[0 .. 199];
                } else {
                    g_security_logs = [rec] ~ g_security_logs;
                }
            }
        }
    } catch (Throwable) {}
}


extern(C) int sqlStudioAuthorizerCallback(void* userData, int actionCode, const(char)* arg1, const(char)* arg2, const(char)* dbName, const(char)* triggerName) nothrow @nogc {
    if (actionCode == SQLITE_ATTACH || actionCode == SQLITE_DETACH || actionCode == SQLITE_PRAGMA) {
        return SQLITE_DENY;
    }
    if (dbName !is null && strncasecmp(dbName, "cartridge_db", 12) == 0) {
        return SQLITE_DENY;
    }
    if (arg1 !is null) {
        if (strncasecmp(arg1, "sys_", 4) == 0 || strncasecmp(arg1, "security_logs", 13) == 0) {
            return SQLITE_DENY;
        }
    }
    return SQLITE_OK;
}

void installSqlStudioAuthorizer(sqlite3* db) nothrow {
    if (db !is null) {
        sqlite3_set_authorizer(db, &sqlStudioAuthorizerCallback, null);
    }
}

void ensureConnectorDataDirAndMigrate() nothrow {
    try {
        if (!exists(CONNECTOR_DATA_DIR)) {
            mkdirRecurse(CONNECTOR_DATA_DIR);
        }
        chmod(CONNECTOR_DATA_DIR.toStringz(), octal!700);
        foreach (fn; ["local_historian.sqlite", "local_failover.sqlite"]) {
            string oldP = buildPath(WORKSPACE_ROOT, fn);
            string newP = buildPath(CONNECTOR_DATA_DIR, fn);
            if (exists(oldP) && !exists(newP)) {
                try {
                    copy(oldP, newP);
                    enforceStrictSqlitePerms(newP);
                } catch (Exception) {}
            } else if (exists(newP)) {
                enforceStrictSqlitePerms(newP);
            }
        }
    } catch (Throwable) {}
}

string sanitizeConnectorDataSqlitePath(string rawName, string fallbackFile = "local_historian.sqlite") nothrow {
    try {
        ensureConnectorDataDirAndMigrate();
        string base = baseName(rawName.strip());
        char[] clean;
        foreach (char c; base) {
            if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') {
                clean ~= c;
            }
        }
        string fname = clean.idup;
        while (fname.startsWith(".")) fname = fname[1 .. $];
        if (fname.length == 0) fname = fallbackFile;
        string lower = fname.toLower();
        if (!lower.endsWith(".sqlite") && !lower.endsWith(".db")) {
            fname ~= ".sqlite";
            lower = fname.toLower();
        }
        string activeBaseLower = baseName(g_active_cartridge_path).toLower();
        if (lower == "mech_studio.sqlite" || lower == "mech_studio.db" ||
            (activeBaseLower.length > 0 && lower == activeBaseLower)) {
            fname = fallbackFile;
        }
        string full = buildNormalizedPath(CONNECTOR_DATA_DIR, fname);
        string prefix = CONNECTOR_DATA_DIR ~ "/";
        if (!full.startsWith(prefix)) {
            return buildNormalizedPath(CONNECTOR_DATA_DIR, fallbackFile);
        }
        return full;
    } catch (Throwable) {
        return CONNECTOR_DATA_DIR ~ "/local_historian.sqlite";
    }
}
__gshared GeofenceDef[] g_geofences;
__gshared AiModelDef[] g_ai_models;
__gshared HistorianCfg g_historian;
__gshared PackageDef[] g_packages;
__gshared CppPackageDef[] g_cpp_packages;
__gshared string[] g_installed_sys_cpp;
__gshared JSONValue g_gps_cfg;
__gshared JSONValue g_host_btop;
__gshared JSONValue g_system_hw;
__gshared string g_local_api_token = "";
__gshared string g_bob_api_token = "";
__gshared string g_agent_api_token = "";
__gshared string g_node_uuid = "";
__gshared string g_manager_url = "";
__gshared string g_manager_token = "";
__gshared string g_fleet_role = "edge_node";
__gshared string g_wg_private_key = "";
__gshared string g_wg_public_key = "";
__gshared string g_wg_ip = "";
__gshared string g_wg_listen_port = "51820";
__gshared bool   g_wg_enabled = true;
__gshared string g_nic_roles_json = "{}";

void scanInstalledSystemPackages() {
    string[] installed;
    try {
        auto res = executeShell("dpkg-query -W -f='${Package}\\n' 2>/dev/null");
        if (res.status != 0 || res.output.strip().length == 0) {
            res = executeShell("apk info 2>/dev/null");
        }
        if (res.status == 0) {
            bool hasLdc = false;
            foreach (line; res.output.split("\n")) {
                string p = line.strip();
                if (p.length > 0) {
                    installed ~= p;
                    if (p == "ldc") hasLdc = true;
                }
            }
            if (hasLdc) installed ~= "ldc2";
        }
    } catch (Exception) {}
    g_installed_sys_cpp = installed;
}

string colText(sqlite3_stmt* stmt, int col) {
    auto p = sqlite3_column_text(stmt, col);
    if (p is null) return "";
    return fromStringz(cast(const(char)*)p).idup;
}

ubyte[] colBlob(sqlite3_stmt* stmt, int col) {
    int n = sqlite3_column_bytes(stmt, col);
    if (n <= 0) return [];
    auto p = sqlite3_column_blob(stmt, col);
    if (p is null) return [];
    ubyte[] res = new ubyte[n];
    memcpy(res.ptr, p, n);
    return res;
}

void execSql(sqlite3* db, string sql) {
    if (db is null) return;
    char* errMsg = null;
    sqlite3_exec(db, sql.toStringz(), null, null, &errMsg);
    if (errMsg !is null) {
        sqlite3_free(errMsg);
    }
}

void loadCartridgePinFile() {
    initWorkspacePaths();
    if (exists(CARTRIDGE_PIN_FILE)) {
        try {
            auto j = parseJSON(readText(CARTRIDGE_PIN_FILE));
            if ("active_path" in j && j["active_path"].type == JSONType.string) {
                string ap = j["active_path"].str.strip();
                if (ap.length > 0) {
                    if (!exists(ap) && !exists("/opt/MechStudio") && ap.startsWith("/opt/MechStudio/")) {
                        ap = buildPath(WORKSPACE_ROOT, ap["/opt/MechStudio/".length .. $]);
                    }
                    g_active_cartridge_path = ap;
                }
            }
            if ("custom_dir" in j && j["custom_dir"].type == JSONType.string) {
                string cd = j["custom_dir"].str.strip();
                if (cd.length > 0) {
                    if (!exists(cd) && cd == "/opt/MechStudio") {
                        cd = WORKSPACE_ROOT;
                    }
                    g_custom_cartridge_dir = cd;
                }
            }
        } catch (Exception) {}
    }
}

void saveCartridgePinFile() {
    try {
        JSONValue j = parseJSON("{}");
        j["active_path"] = JSONValue(g_active_cartridge_path);
        j["custom_dir"] = JSONValue(g_custom_cartridge_dir);
        write(CARTRIDGE_PIN_FILE, j.toPrettyString());
    } catch (Exception) {}
}

private bool execSqlChecked(sqlite3* db, string sql) {
    if (db is null) return false;
    char* errMsg = null;
    int rc = sqlite3_exec(db, sql.toStringz(), null, null, &errMsg);
    if (errMsg !is null) sqlite3_free(errMsg);
    return rc == SQLITE_OK;
}

/// Pass 3: rebuild a legacy `sys_globals (name TEXT PRIMARY KEY ...)` table into
/// `PRIMARY KEY (family, name)` so two families can own the same short variable name.
/// Rows are copied in rowid order, so creation order (= boot slot order) is preserved.
/// Runs once (no-op when the primary key already has two columns); all-or-nothing transaction.
void migrateSysGlobalsToFamilyKey(sqlite3* db) {
    if (db is null) return;
    long pkCols = 0;
    sqlite3_stmt* st = null;
    if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM pragma_table_info('sys_globals') WHERE pk > 0;", -1, &st, null) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) pkCols = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    if (pkCols >= 2) return;
    if (!execSqlChecked(db, "BEGIN IMMEDIATE;")) return;
    bool ok = execSqlChecked(db, "DROP TABLE IF EXISTS sys_globals_fk;")
        && execSqlChecked(db, "CREATE TABLE sys_globals_fk (name TEXT NOT NULL, var_type TEXT, value_str TEXT, persistent INTEGER DEFAULT 1, description TEXT, updated_at TEXT, initial_value TEXT DEFAULT '', stale_timeout_ms INTEGER DEFAULT 0, family TEXT NOT NULL DEFAULT 'GENERAL', access_scope TEXT DEFAULT 'private', writer_owner TEXT NOT NULL DEFAULT 'ANY', bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED', bob_min_tier INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (family, name));")
        && execSqlChecked(db, "INSERT OR IGNORE INTO sys_globals_fk (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) SELECT trim(name), var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, upper(coalesce(nullif(trim(family), ''), 'GENERAL')), coalesce(nullif(trim(access_scope), ''), 'private'), coalesce(nullif(trim(writer_owner), ''), 'ANY'), coalesce(nullif(trim(bob_exposure), ''), 'EXCLUDED'), coalesce(bob_min_tier, 1) FROM sys_globals WHERE name IS NOT NULL AND trim(name) != '' ORDER BY rowid ASC;")
        && execSqlChecked(db, "DROP VIEW IF EXISTS global_variables;")
        && execSqlChecked(db, "DROP TABLE sys_globals;")
        && execSqlChecked(db, "ALTER TABLE sys_globals_fk RENAME TO sys_globals;")
        && execSqlChecked(db, "CREATE VIEW IF NOT EXISTS global_variables AS SELECT * FROM sys_globals;");
    if (ok) {
        execSqlChecked(db, "COMMIT;");
    } else {
        execSqlChecked(db, "ROLLBACK;");
        import core.stdc.stdio : fprintf, stderr;
        fprintf(stderr, "[DB] WARNING: sys_globals (family, name) migration failed; legacy name-keyed table kept\n");
    }
}

void initSchemaOnDb(sqlite3* db) {
    if (db is null) return;
    execSql(db, "PRAGMA journal_mode=WAL;");
    execSql(db, "PRAGMA synchronous=NORMAL;");
    execSql(db, "PRAGMA temp_store=MEMORY;");
    sqlite3_busy_timeout(db, 5000);

    string schemaSql = `
CREATE TABLE IF NOT EXISTS sys_families (name TEXT PRIMARY KEY, description TEXT);
CREATE TABLE IF NOT EXISTS sys_packages (id INTEGER PRIMARY KEY AUTOINCREMENT, module_name TEXT UNIQUE, alias TEXT, status TEXT);
CREATE TABLE IF NOT EXISTS sys_cpp_packages (name TEXT PRIMARY KEY, headers_csv TEXT, libs_flags TEXT, sys_pkg TEXT, enabled INTEGER DEFAULT 1, status TEXT DEFAULT 'READY', description TEXT);
CREATE TABLE IF NOT EXISTS sys_globals (name TEXT NOT NULL, var_type TEXT, value_str TEXT, persistent INTEGER DEFAULT 1, description TEXT, updated_at TEXT, initial_value TEXT DEFAULT '', stale_timeout_ms INTEGER DEFAULT 0, family TEXT NOT NULL DEFAULT 'GENERAL', access_scope TEXT DEFAULT 'private', writer_owner TEXT NOT NULL DEFAULT 'ANY', bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED', bob_min_tier INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (family, name));
CREATE TABLE IF NOT EXISTS sys_watchers (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, var_name TEXT, condition TEXT, threshold TEXT, target_block TEXT, enabled INTEGER DEFAULT 1, trigger_count INTEGER DEFAULT 0, last_triggered TEXT);
CREATE TABLE IF NOT EXISTS plc_tasks (task_name TEXT PRIMARY KEY, interval_ms REAL, display_unit TEXT DEFAULT 'sec', schedule_at TEXT DEFAULT '06:00 AM', priority INTEGER, enabled INTEGER DEFAULT 1, description TEXT, last_cycle_ms REAL DEFAULT 0.0, cycle_count INTEGER DEFAULT 0, last_run TEXT DEFAULT 'NEVER', max_consec_faults INTEGER DEFAULT 3, consec_faults INTEGER DEFAULT 0, on_fault_block TEXT DEFAULT 'NONE', overrun_count INTEGER DEFAULT 0, status TEXT DEFAULT 'READY', cpu_core INTEGER DEFAULT -1, owned_families TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS logic_blocks (name TEXT PRIMARY KEY, block_type TEXT DEFAULT 'DLANG', family TEXT DEFAULT 'GENERAL', category TEXT DEFAULT 'GENERAL', parent_block TEXT DEFAULT '', params_spec TEXT DEFAULT '', task_name TEXT DEFAULT 'NONE', task_order INTEGER DEFAULT 10, trigger_mode TEXT DEFAULT 'NONE', enabled INTEGER DEFAULT 1, description TEXT, code TEXT, current_rev INTEGER DEFAULT 1, last_author TEXT DEFAULT 'admin', last_run TEXT, last_status TEXT, last_output TEXT, last_duration_ms REAL DEFAULT 0.0, run_count INTEGER DEFAULT 0, params_json TEXT DEFAULT '[]', compiled_blob BLOB, abi_tag TEXT DEFAULT '', params TEXT DEFAULT '', compiled_sig TEXT DEFAULT '', block_id TEXT DEFAULT '', allow_remote_rpc INTEGER DEFAULT 0, faulted INTEGER DEFAULT 0, last_error TEXT DEFAULT '', bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED', bob_min_tier INTEGER NOT NULL DEFAULT 1, bob_require_confirm INTEGER NOT NULL DEFAULT 0, bob_spoken_alias TEXT NOT NULL DEFAULT '', execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION');
CREATE TABLE IF NOT EXISTS block_revisions (id INTEGER PRIMARY KEY AUTOINCREMENT, block_name TEXT, rev_num INTEGER, author TEXT, timestamp TEXT, commit_msg TEXT, code TEXT);
CREATE TABLE IF NOT EXISTS sys_devices (name TEXT PRIMARY KEY, protocol TEXT, address TEXT, port INTEGER, api_key TEXT, headers_json TEXT, description TEXT, last_status TEXT, last_latency_ms REAL DEFAULT 0.0, db_name TEXT DEFAULT '', db_user TEXT DEFAULT '', db_password TEXT DEFAULT '', failover_enabled INTEGER DEFAULT 1, failover_sqlite_file TEXT DEFAULT 'local_failover.sqlite', auto_schema INTEGER DEFAULT 1, spooled_count INTEGER DEFAULT 0, tag_bindings_json TEXT DEFAULT '{}', poll_enabled INTEGER DEFAULT 0, poll_ms INTEGER DEFAULT 1000, last_raw_frame TEXT DEFAULT '', last_frame_ts TEXT DEFAULT '', macros_json TEXT DEFAULT '{}');
CREATE TABLE IF NOT EXISTS sys_ai_models (name TEXT PRIMARY KEY, engine_type TEXT, endpoint TEXT, model_id TEXT, api_key TEXT, system_prompt TEXT, watch_globals TEXT, output_global TEXT, last_output TEXT, sample_count INTEGER DEFAULT 0, model_blob_json TEXT DEFAULT '{}', tool_family TEXT DEFAULT 'ALL');
CREATE TABLE IF NOT EXISTS hal_primitives (name TEXT PRIMARY KEY, hw_target TEXT, signature TEXT, description TEXT, code TEXT, last_status TEXT DEFAULT 'READY', last_output TEXT, lang TEXT DEFAULT 'DLANG', so_path TEXT DEFAULT '', so_size_bytes INTEGER DEFAULT 0, exported_funcs_json TEXT DEFAULT '[]', latency_us REAL DEFAULT 0.0, compiler_output TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_allocations (id INTEGER PRIMARY KEY AUTOINCREMENT, resource_type TEXT, identifier TEXT UNIQUE, assigned_role TEXT, notes TEXT);
CREATE TABLE IF NOT EXISTS sys_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT, target_name TEXT, author TEXT, timestamp TEXT, content TEXT);
CREATE TABLE IF NOT EXISTS execution_logs (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT, level TEXT, source TEXT, message TEXT);
CREATE TABLE IF NOT EXISTS sys_users (username TEXT PRIMARY KEY, password_hash TEXT, salt TEXT, role TEXT DEFAULT 'OPERATOR', theme TEXT DEFAULT 'dark', created_at TEXT, last_login TEXT, failed_attempts INTEGER DEFAULT 0, max_attempts INTEGER DEFAULT 5, locked INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS sys_sessions (token TEXT PRIMARY KEY, username TEXT, role TEXT, created_at TEXT, expires_at REAL DEFAULT 0);
CREATE TABLE IF NOT EXISTS sys_api_keys (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, key_prefix TEXT, key_hash TEXT, role TEXT DEFAULT 'ENGINEER', created_by TEXT, created_at TEXT, last_used TEXT DEFAULT 'NEVER', key_token TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS security_logs (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT, username TEXT, action TEXT, detail TEXT);
CREATE TABLE IF NOT EXISTS sys_gps_config (id INTEGER PRIMARY KEY CHECK (id = 1), mode TEXT DEFAULT 'SIMULATED', gpsd_host TEXT DEFAULT '127.0.0.1', gpsd_port INTEGER DEFAULT 2947, serial_port TEXT DEFAULT '/dev/ttyUSB0', serial_baud INTEGER DEFAULT 9600, sim_lat REAL DEFAULT 0.0, sim_lon REAL DEFAULT 0.0, sim_alt_ft REAL DEFAULT 0.0, sim_speed_mph REAL DEFAULT 0.0, sim_heading REAL DEFAULT 0.0, sim_sats INTEGER DEFAULT 11, auto_step_sim INTEGER DEFAULT 0, poll_ms INTEGER DEFAULT 1000);
CREATE TABLE IF NOT EXISTS sys_geofences (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, center_lat REAL, center_lon REAL, radius_m REAL, radius_unit TEXT DEFAULT 'ft', radius_val REAL DEFAULT 500.0, on_enter_block TEXT DEFAULT 'NONE', on_exit_block TEXT DEFAULT 'NONE', enabled INTEGER DEFAULT 1, inside_state INTEGER DEFAULT 0, trigger_count INTEGER DEFAULT 0, last_event TEXT DEFAULT 'NEVER');
CREATE TABLE IF NOT EXISTS hal_io_points (point TEXT PRIMARY KEY, direction TEXT, mirror_global TEXT DEFAULT '', description TEXT DEFAULT '', bcm_pin INTEGER DEFAULT 0, active_low INTEGER DEFAULT 0, state INTEGER DEFAULT 0, updated_at TEXT DEFAULT '', fail_safe_mode TEXT DEFAULT 'FORCE_OFF', watchdog_global TEXT DEFAULT '', io_type TEXT DEFAULT 'DO', driver_mode TEXT DEFAULT 'VIRTUAL_HAL', target_block TEXT DEFAULT '', target_hal_driver TEXT DEFAULT '', target_hal_fn TEXT DEFAULT '', target_device TEXT DEFAULT '', on_payload TEXT DEFAULT '', off_payload TEXT DEFAULT '', hw_address TEXT DEFAULT '', analog_value REAL DEFAULT 0.0, unit TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS flight_recorder (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT, fault_source TEXT, fault_message TEXT, snapshot_json TEXT);
CREATE TABLE IF NOT EXISTS sys_hmi (id INTEGER PRIMARY KEY CHECK (id = 1), config_json TEXT, updated_at TEXT);
CREATE TABLE IF NOT EXISTS sys_controllers (card_id TEXT PRIMARY KEY, name TEXT, card_type TEXT DEFAULT 'PID', description TEXT DEFAULT '', unit TEXT DEFAULT '°F', enabled INTEGER DEFAULT 1, pv_global TEXT DEFAULT 'temp_f', sp_global TEXT DEFAULT 'target_temp_f', out_global TEXT DEFAULT 'heater_active', time_unit TEXT DEFAULT 'HOURS', waypoints_json TEXT DEFAULT '[]', assurance_max_dev REAL DEFAULT 5.0, run_state TEXT DEFAULT 'STOPPED', elapsed_sec REAL DEFAULT 0.0, kp REAL DEFAULT 2.5, ki REAL DEFAULT 0.15, kd REAL DEFAULT 0.4, direction TEXT DEFAULT 'REVERSE', out_min REAL DEFAULT 0.0, out_max REAL DEFAULT 100.0, deadband REAL DEFAULT 0.5, rise_rate_per_sec REAL DEFAULT 1.0, fall_rate_per_sec REAL DEFAULT 1.0, curve_mode TEXT DEFAULT 'LINEAR', window_sec REAL DEFAULT 10.0, min_on_sec REAL DEFAULT 2.0, min_off_sec REAL DEFAULT 2.0, min_dwell_sec REAL DEFAULT 2.0, last_pv REAL DEFAULT 72.0, last_sp REAL DEFAULT 72.0, last_output REAL DEFAULT 0.0, updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_webapps (app_id TEXT PRIMARY KEY, title TEXT DEFAULT 'MECH STUDIO // WEB OPERATOR PORTAL', port INTEGER DEFAULT 12001, enabled INTEGER DEFAULT 1, serve_mode TEXT DEFAULT 'CANVAS_WEB_HMI', auth_mode TEXT DEFAULT 'OPEN', poll_ms INTEGER DEFAULT 250, active_tab INTEGER DEFAULT 0, html_code TEXT DEFAULT '', css_code TEXT DEFAULT '', js_code TEXT DEFAULT '', files_json TEXT DEFAULT '{}', updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_hal_ports (port_id TEXT PRIMARY KEY, port_type TEXT DEFAULT 'ETHERNET_NIC', role TEXT DEFAULT '', logical_alias TEXT DEFAULT '', ipv4_cidr TEXT DEFAULT '', gateway TEXT DEFAULT '', dns TEXT DEFAULT '', can_backend TEXT DEFAULT 'SOCKETCAN', can_bitrate INTEGER DEFAULT 250000, can_restart_ms INTEGER DEFAULT 100, serial_mode TEXT DEFAULT 'RS-232', baud_rate INTEGER DEFAULT 115200, enabled INTEGER DEFAULT 1, updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_hal_profiles (id TEXT PRIMARY KEY, title TEXT DEFAULT '', d_filename TEXT DEFAULT '', d_source TEXT DEFAULT '', manifest_json TEXT DEFAULT '{}', updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_dataframes (name TEXT PRIMARY KEY, columns_json TEXT DEFAULT '[]', rows_json TEXT DEFAULT '[]', updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_iforest_models (df_name TEXT PRIMARY KEY, model_json TEXT DEFAULT '{}', updated_at TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS sensor_telemetry (id INTEGER PRIMARY KEY AUTOINCREMENT, recorded_at TEXT, source TEXT, metric TEXT, value REAL, status TEXT, unit TEXT);
CREATE TABLE IF NOT EXISTS sys_kv (key TEXT PRIMARY KEY, val TEXT);
CREATE TABLE IF NOT EXISTS nic_roles (ifname TEXT PRIMARY KEY, role TEXT NOT NULL DEFAULT 'UNASSIGNED', ipv4_cidr TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL DEFAULT '');
CREATE TABLE IF NOT EXISTS sys_processes (
    process_id TEXT PRIMARY KEY,
    title TEXT DEFAULT 'Process Line',
    family TEXT DEFAULT 'WRAPPER',
    token_prefix TEXT DEFAULT 'UNIT_',
    state TEXT DEFAULT 'RUNNING',
    mariadb_conn_id TEXT DEFAULT '',
    mariadb_table TEXT DEFAULT 'process_trace_log',
    stations_json TEXT DEFAULT '[]',
    steps_json TEXT DEFAULT '[]',
    updated_at TEXT DEFAULT ''
);
CREATE VIEW IF NOT EXISTS sys_blocks AS SELECT * FROM logic_blocks;
CREATE VIEW IF NOT EXISTS blocks AS SELECT * FROM logic_blocks;
CREATE VIEW IF NOT EXISTS function_blocks AS SELECT block_id, name, block_type, family, category, params_spec, task_name, task_order, enabled, description, current_rev, last_author, last_run, last_status, last_output, last_duration_ms, run_count FROM logic_blocks;
CREATE VIEW IF NOT EXISTS global_variables AS SELECT * FROM sys_globals;
CREATE VIEW IF NOT EXISTS sys_tasks AS SELECT * FROM plc_tasks;
CREATE VIEW IF NOT EXISTS sys_hal AS SELECT * FROM hal_primitives;
CREATE VIEW IF NOT EXISTS sys_hal_drivers AS SELECT * FROM hal_primitives;
CREATE VIEW IF NOT EXISTS sys_gps AS SELECT * FROM sys_gps_config;
CREATE VIEW IF NOT EXISTS sys_ai AS SELECT * FROM sys_ai_models;
CREATE VIEW IF NOT EXISTS sys_audit_log AS SELECT * FROM security_logs;
CREATE VIEW IF NOT EXISTS devices AS SELECT * FROM sys_devices;
`;
    execSql(db, schemaSql);
    {
        import runtime.job_queue : ensureQueueTablesOnDb;
        import runtime.axis_supervisor : ensureAxisConfigTableOnDb;
        import runtime.equipment_bundles : ensureEquipmentBundlesTableOnDb;
        ensureQueueTablesOnDb(db);
        ensureAxisConfigTableOnDb(db);
        ensureEquipmentBundlesTableOnDb(db);
        import hal.hal_mech_mini : ensureMechMiniTablesOnDb;
        import hal.hal_mechlink : ensureMechLinkTablesOnDb;
        ensureMechMiniTablesOnDb(db);
        ensureMechLinkTablesOnDb(db);
    }
    // Ensure optional columns exist on older cartridges
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN compiled_blob BLOB;");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN abi_tag TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN params TEXT DEFAULT '';");
    // Audit Pass 2: SHA-256 compile signature persisted with compiled_blob (slot-layout guard)
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN compiled_sig TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN block_id TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN allow_remote_rpc INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN faulted INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN last_error TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN bob_min_tier INTEGER NOT NULL DEFAULT 1;");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN bob_require_confirm INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN bob_spoken_alias TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE logic_blocks ADD COLUMN execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION';");
    execSql(db, "UPDATE logic_blocks SET bob_exposure='EXCLUDED' WHERE bob_exposure IS NULL OR trim(bob_exposure)='';");
    execSql(db, "UPDATE logic_blocks SET bob_min_tier=1 WHERE bob_min_tier IS NULL OR bob_min_tier < 1 OR bob_min_tier > 2;");
    execSql(db, "UPDATE logic_blocks SET execution_class='MACHINE_ACTUATION' WHERE execution_class IS NULL OR trim(execution_class)='';");
    execSql(db, "UPDATE logic_blocks SET allow_remote_rpc=1 WHERE lower(name) IN ('send_pin_on', 'send_pin_off', 'karbon_dio_ctrl');");
    execSql(db, "DROP VIEW IF EXISTS blocks; CREATE VIEW IF NOT EXISTS blocks AS SELECT * FROM logic_blocks;");
    execSql(db, "DROP VIEW IF EXISTS function_blocks; CREATE VIEW IF NOT EXISTS function_blocks AS SELECT block_id, name, block_type, family, category, params_spec, task_name, task_order, enabled, description, current_rev, last_author, last_run, last_status, last_output, last_duration_ms, run_count, allow_remote_rpc, faulted, last_error, bob_exposure, bob_min_tier, bob_require_confirm, bob_spoken_alias, execution_class FROM logic_blocks;");
    // Audit Pass 2: legacy cartridges from earlier schema versions define
    // sys_kv(key, value, updated_at). CREATE TABLE IF NOT EXISTS never altered it, so every
    // setSysKv()/getSysKv() on column `val` failed silently: the one-time destructive
    // archiveAndScrubLegacyDemoClutter() re-ran on EVERY boot (deleting all user globals,
    // watchers, HAL I/O points and the THERMOSTAT task/family/thermostat_ctrl block), and
    // hal_target_profile never persisted. Add `val` and migrate legacy `value` rows into it.
    execSql(db, "ALTER TABLE sys_kv ADD COLUMN val TEXT;");
    execSql(db, "UPDATE sys_kv SET val = value WHERE val IS NULL;");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN config_json TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN title TEXT DEFAULT 'THERMOSTAT OPERATOR DECK';");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN base_w INTEGER DEFAULT 1024;");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN base_h INTEGER DEFAULT 600;");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN tabs_json TEXT DEFAULT '[\"0: MAIN OPS\", \"1: I/O & RELAYS\", \"2: DEVICE DIAG\"]';");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN widgets_json TEXT DEFAULT '[]';");
    execSql(db, "ALTER TABLE sys_hmi ADD COLUMN layout_cleared INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE sys_packages ADD COLUMN enabled INTEGER DEFAULT 1;");
    execSql(db, "ALTER TABLE hal_io_points ADD COLUMN pin_mode TEXT DEFAULT 'DigitalOut';");
    execSql(db, "ALTER TABLE hal_io_points ADD COLUMN raw_counts INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN family TEXT DEFAULT 'GENERAL';");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN initial_value TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN stale_timeout_ms INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN access_scope TEXT DEFAULT 'private';");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN writer_owner TEXT NOT NULL DEFAULT 'ANY';");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED';");
    execSql(db, "ALTER TABLE sys_globals ADD COLUMN bob_min_tier INTEGER NOT NULL DEFAULT 1;");
    execSql(db, "UPDATE sys_globals SET family='GENERAL' WHERE family IS NULL OR trim(family)='';");
    execSql(db, "UPDATE sys_globals SET access_scope='private' WHERE access_scope IS NULL OR trim(access_scope)='';");
    execSql(db, "UPDATE sys_globals SET writer_owner='ANY' WHERE writer_owner IS NULL OR trim(writer_owner)='';");
    execSql(db, "UPDATE sys_globals SET bob_exposure='EXCLUDED' WHERE bob_exposure IS NULL OR trim(bob_exposure)='';");
    execSql(db, "UPDATE sys_globals SET bob_min_tier=1 WHERE bob_min_tier IS NULL OR bob_min_tier < 0 OR bob_min_tier > 2;");
    // Pass 3: family-qualified identity (PRIMARY KEY (family, name)), creation order preserved
    migrateSysGlobalsToFamilyKey(db);
    execSql(db, "DROP VIEW IF EXISTS global_variables; CREATE VIEW IF NOT EXISTS global_variables AS SELECT * FROM sys_globals;");
    execSql(db, "ALTER TABLE sys_processes ADD COLUMN token_prefix TEXT DEFAULT 'UNIT_';");
    // Deduplicate sys_globals case-insensitively WITHIN a family, preferring non-'int' configured globals over auto-registered 'int' globals
    execSql(db, "DELETE FROM sys_globals WHERE rowid IN (SELECT g1.rowid FROM sys_globals g1 JOIN sys_globals g2 ON upper(g1.family) = upper(g2.family) AND lower(g1.name) = lower(g2.name) AND g1.rowid != g2.rowid WHERE (lower(g1.var_type) = 'int' AND lower(g2.var_type) != 'int') OR (lower(g1.var_type) = lower(g2.var_type) AND g1.rowid < g2.rowid));");
    execSql(db, "UPDATE sys_globals SET var_type='time', value_str='08:00', initial_value='08:00' WHERE lower(name)='offtime' AND lower(var_type)='int' AND (value_str='0' OR value_str='');");
    execSql(db, "ALTER TABLE sys_dataframes ADD COLUMN family TEXT DEFAULT 'GENERAL';");
    execSql(db, "ALTER TABLE sys_dataframes ADD COLUMN max_rows INTEGER DEFAULT 256;");
    execSql(db, "ALTER TABLE sys_dataframes ADD COLUMN col_types_json TEXT DEFAULT '[]';");
    execSql(db, "ALTER TABLE sys_dataframes ADD COLUMN str_rows_json TEXT DEFAULT '[]';");
    execSql(db, "ALTER TABLE sys_dataframes ADD COLUMN description TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN last_raw_frame TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN last_frame_ts TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN macros_json TEXT DEFAULT '{}';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN default_table TEXT DEFAULT 'telemetry_log';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN total_inserted INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN last_error TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN group_name TEXT DEFAULT 'GENERAL';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN comm_method TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN local_iface TEXT DEFAULT 'ANY';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN baud_rate INTEGER DEFAULT 115200;");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN data_framing TEXT DEFAULT '8N1';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN line_term TEXT DEFAULT '\\n';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN station_id INTEGER DEFAULT 1;");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN sub_protocol TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN api_token TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN paired INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN wg_ip TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN physical_endpoint_ip TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN wg_public_key TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN wg_listen_port INTEGER DEFAULT 51820;");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN node_uuid TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN hal_profile TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE sys_devices ADD COLUMN dtr_reset_on_open INTEGER DEFAULT 0;");
    execSql(db, "UPDATE sys_devices SET api_token = api_key WHERE (api_token IS NULL OR trim(api_token)='') AND api_key IS NOT NULL AND trim(api_key)!='';");
    execSql(db, "UPDATE sys_devices SET physical_endpoint_ip = address WHERE (physical_endpoint_ip IS NULL OR trim(physical_endpoint_ip)='') AND address IS NOT NULL AND trim(address)!='' AND NOT address LIKE '10.77.0.%' AND NOT address LIKE '/dev/%';");
    execSql(db, "UPDATE sys_devices SET group_name='GENERAL' WHERE group_name IS NULL OR trim(group_name)='';");
    // Automatically migrate any legacy fleet_peers rows into unified sys_devices table
    execSql(db, "INSERT OR IGNORE INTO sys_devices (name, protocol, address, port, api_key, description, last_status, group_name, comm_method, local_iface, sub_protocol) SELECT name, 'MECH_PEER', endpoint, 12000, COALESCE(api_key, ''), COALESCE(description, 'Mech Studio Fleet Peer'), 'READY', 'GENERAL', 'ETHERNET', 'ANY', 'MECH_PEER' FROM fleet_peers;");
    execSql(db, "DROP VIEW IF EXISTS devices; CREATE VIEW IF NOT EXISTS devices AS SELECT * FROM sys_devices;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN display_unit TEXT DEFAULT 'sec';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN schedule_at TEXT DEFAULT '06:00 AM';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN priority INTEGER DEFAULT 10;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN enabled INTEGER DEFAULT 1;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN description TEXT DEFAULT '';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN last_cycle_ms REAL DEFAULT 0.0;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN cycle_count INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN last_run TEXT DEFAULT 'NEVER';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN max_consec_faults INTEGER DEFAULT 3;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN consec_faults INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN on_fault_block TEXT DEFAULT 'NONE';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN overrun_count INTEGER DEFAULT 0;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN status TEXT DEFAULT 'OK';");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN cpu_core INTEGER DEFAULT -1;");
    execSql(db, "ALTER TABLE plc_tasks ADD COLUMN owned_families TEXT DEFAULT '';");
    execSql(db, "CREATE VIEW IF NOT EXISTS settings AS SELECT key, val, val AS value FROM sys_kv;");
    {
        import runtime.axis_supervisor : ensureAxisConfigTableOnDb;
        import runtime.equipment_bundles : ensureEquipmentBundlesTableOnDb;
        import runtime.control_plane : ensureControlPlaneTablesOnDb;
        import runtime.host_actions : ensureHostActionTablesOnDb;
        import runtime.autonomous_rules : ensureAutonomousRulesTableOnDb;
        ensureAxisConfigTableOnDb(db);
        ensureEquipmentBundlesTableOnDb(db);
        ensureControlPlaneTablesOnDb(db);
        ensureHostActionTablesOnDb(db);
        ensureAutonomousRulesTableOnDb(db);
    }
    execSql(db, `CREATE TABLE IF NOT EXISTS bob_paired_nodes (
        node_id TEXT PRIMARY KEY,
        node_alias TEXT NOT NULL DEFAULT '',
        hmac_secret_hex TEXT NOT NULL,
        paired_at TEXT NOT NULL DEFAULT '',
        last_seen_ms INTEGER NOT NULL DEFAULT 0
    );`);
    ensureLocalApiToken(db);
    ensureBobApiToken(db);
    ensureAgentApiToken(db);
    ensureNodeFleetIdentity(db);
    {
        import governance.routes_agent : ensureGovernanceTablesOnDb;
        ensureGovernanceTablesOnDb(db);
    }
}

void setSysKv(sqlite3* db, string key, string val) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    string sql = "INSERT INTO sys_kv (key, val) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET val=excluded.val;";
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, val.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

string getSysKv(sqlite3* db, string key, string defVal = "") {
    if (db is null) return defVal;
    sqlite3_stmt* stmt = null;
    string res = defVal;
    if (sqlite3_prepare_v2(db, "SELECT val FROM sys_kv WHERE key=?1;", -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            res = colText(stmt, 0);
        }
        sqlite3_finalize(stmt);
    }
    return res;
}

string detectCleanHostSlug() {
    string raw = "node";
    try {
        if (exists("/etc/hostname")) {
            string h = readText("/etc/hostname").strip();
            if (h.length > 0) raw = h;
        }
    } catch (Exception) {}
    char[] clean;
    foreach (char c; raw.toLower()) {
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
            clean ~= c;
        } else if (c == '_' || c == ' ' || c == '.') {
            clean ~= '-';
        }
    }
    return clean.length > 0 ? clean.idup : "node";
}

void enforceStrictSqlitePerms(string dbPath) nothrow {
    try {
        if (dbPath.length == 0) return;
        if (exists(dbPath)) chmod(dbPath.toStringz(), octal!600);
        string walPath = dbPath ~ "-wal";
        if (exists(walPath)) chmod(walPath.toStringz(), octal!600);
        string shmPath = dbPath ~ "-shm";
        if (exists(shmPath)) chmod(shmPath.toStringz(), octal!600);
    } catch (Throwable) {}
}

bool writeStrict0600File(string path, string content) nothrow {
    try {
        string tmpPath = path ~ ".tmp";
        int fd = open(tmpPath.toStringz(), O_CREAT | O_WRONLY | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
        if (fd < 0) return false;
        fchmod(fd, octal!600);
        const(char)[] bytes = content;
        size_t written = 0;
        while (written < bytes.length) {
            auto n = posixWrite(fd, bytes.ptr + written, bytes.length - written);
            if (n <= 0) break;
            written += cast(size_t)n;
        }
        posixClose(fd);
        if (written != bytes.length) {
            try { remove(tmpPath); } catch (Throwable) {}
            return false;
        }
        if (rename(tmpPath.toStringz(), path.toStringz()) != 0) {
            try { remove(tmpPath); } catch (Throwable) {}
            return false;
        }
        chmod(path.toStringz(), octal!600);
        return true;
    } catch (Throwable) {
        return false;
    }
}

private bool writeStrictWireGuardFile(string targetPath, string content) nothrow {
    try {
        import core.sys.posix.unistd : geteuid;
        if (exists(targetPath)) {
            try {
                if (readText(targetPath) == content) return true;
            } catch (Exception) {}
        }
        try { mkdirRecurse("/etc/wireguard"); } catch (Exception) {}
        if (writeStrict0600File(targetPath, content)) {
            return true;
        }
        if (geteuid() == 0) {
            return false;
        }
    } catch (Throwable) {}
    return false;
}

__gshared bool g_wg_key_probed_once = false;

private auto runWgCmd(string[] args) {
    auto r = execute(args);
    if (r.status != 0) {
        r = execute(["sudo", "-n"] ~ args);
    }
    return r;
}

bool isValidIpv4Addr(string s) nothrow {
    try {
        string clean = s.strip();
        if (clean.length < 7 || clean.length > 15) return false;
        auto parts = clean.split(".");
        if (parts.length != 4) return false;
        foreach (p; parts) {
            if (p.length == 0 || p.length > 3) return false;
            foreach (char c; p) {
                if (c < '0' || c > '9') return false;
            }
            int v = to!int(p);
            if (v < 0 || v > 255) return false;
        }
        return true;
    } catch (Throwable) {
        return false;
    }
}

bool isValidWgPubKeyStr(string s) nothrow {
    string clean = s.strip();
    if (clean.length != 44) return false;
    if (clean[43] != '=') return false;
    for (size_t i = 0; i < 43; i++) {
        char c = clean[i];
        bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/';
        if (!ok) return false;
    }
    return true;
}

void ensureNodeFleetIdentity(sqlite3* db) {
    string uuid = getSysKv(db, "node_uuid", "").strip();
    if (uuid.length < 10 || !uuid.startsWith("mech-")) {
        string hostSlug = detectCleanHostSlug();
        ubyte[8] rnd;
        bool gotRnd = false;
        try {
            import core.sys.posix.fcntl : open, O_RDONLY;
            int ufd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
            if (ufd >= 0) {
                auto nr = posixRead(ufd, rnd.ptr, 8);
                posixClose(ufd);
                if (nr == 8) gotRnd = true;
            }
        } catch (Exception) {}
        string hex16;
        if (gotRnd) {
            char[16] hexBuf;
            static immutable char[16] hexDigits = "0123456789abcdef";
            for (size_t i = 0; i < 8; i++) {
                hexBuf[i * 2]     = hexDigits[(rnd[i] >> 4) & 0xF];
                hexBuf[i * 2 + 1] = hexDigits[rnd[i] & 0xF];
            }
            hex16 = hexBuf[].idup;
        } else {
            string seed = format("%s:%s:%d:%s", hostSlug, detectHostPrimaryIp(), monotonicNs(), g_active_cartridge_path);
            hex16 = toHexString(sha256Of(seed)).idup.toLower()[0 .. 16];
        }
        uuid = "mech-" ~ hostSlug ~ "-" ~ hex16;
        if (db !is null) {
            setSysKv(db, "node_uuid", uuid);
        }
    }
    g_node_uuid = uuid;

    string mgrUrl = getSysKv(db, "manager_url", "__MISSING__");
    if (mgrUrl == "__MISSING__") {
        mgrUrl = "";
        if (db !is null) setSysKv(db, "manager_url", "");
    }
    g_manager_url = mgrUrl.strip();

    string mgrTok = getSysKv(db, "manager_token", "__MISSING__");
    if (mgrTok == "__MISSING__") {
        mgrTok = "";
        if (db !is null) setSysKv(db, "manager_token", "");
    }
    g_manager_token = mgrTok.strip();

    string role = getSysKv(db, "fleet_role", "").strip();
    if (role.length == 0) {
        role = "edge_node";
        if (db !is null) setSysKv(db, "fleet_role", role);
    }
    g_fleet_role = role;

    // WireGuard keypair & mesh settings (probe once at startup without sudo polling spam)
    string wgPriv = getSysKv(db, "wg_private_key", "").strip();
    string wgPub  = getSysKv(db, "wg_public_key", "").strip();
    if (!isValidWgPubKeyStr(wgPriv) && !g_wg_key_probed_once) {
        g_wg_key_probed_once = true;
        wgPriv = "";
        try {
            if (exists("/etc/wireguard/mech_node.key")) {
                string rawKey = readText("/etc/wireguard/mech_node.key").strip();
                if (isValidWgPubKeyStr(rawKey)) wgPriv = rawKey;
            }
        } catch (Exception) {}
        if (!isValidWgPubKeyStr(wgPriv) && (exists("/usr/bin/wg") || exists("/bin/wg"))) {
            try {
                auto gr = execute(["wg", "genkey"]);
                if (gr.status == 0 && isValidWgPubKeyStr(gr.output.strip())) {
                    wgPriv = gr.output.strip();
                }
            } catch (Exception) {}
        }
    }
    if (isValidWgPubKeyStr(wgPriv) && !isValidWgPubKeyStr(wgPub) && (exists("/usr/bin/wg") || exists("/bin/wg"))) {
        try {
            auto pipes = pipeProcess(["wg", "pubkey"], Redirect.stdin | Redirect.stdout | Redirect.stderr);
            pipes.stdin.write(wgPriv ~ "\n");
            pipes.stdin.flush();
            pipes.stdin.close();
            string outPub = "";
            foreach (line; pipes.stdout.byLine) {
                outPub ~= line.idup;
            }
            if (wait(pipes.pid) == 0 && isValidWgPubKeyStr(outPub.strip())) {
                wgPub = outPub.strip();
            }
        } catch (Exception) {}
    }
    if (isValidWgPubKeyStr(wgPriv)) {
        if (g_wg_private_key != wgPriv) {
            g_wg_private_key = wgPriv;
            if (db !is null) setSysKv(db, "wg_private_key", wgPriv);
            import core.sys.posix.unistd : geteuid;
            if (geteuid() == 0 && exists("/etc/wireguard")) {
                writeStrictWireGuardFile("/etc/wireguard/mech_node.key", wgPriv ~ "\n");
            }
        }
    }
    if (isValidWgPubKeyStr(wgPub) && g_wg_public_key != wgPub) {
        g_wg_public_key = wgPub;
        if (db !is null) setSysKv(db, "wg_public_key", wgPub);
    }

    string wgIp = getSysKv(db, "wg_ip", "__MISSING__");
    if (wgIp == "__MISSING__") {
        wgIp = "";
        if (db !is null) setSysKv(db, "wg_ip", "");
    }
    g_wg_ip = wgIp.strip();

    string wgPort = getSysKv(db, "wg_listen_port", "").strip();
    if (wgPort.length == 0) {
        wgPort = "51820";
        if (db !is null) setSysKv(db, "wg_listen_port", wgPort);
    }
    g_wg_listen_port = wgPort;

    string wgEn = getSysKv(db, "wg_enabled", "").strip().toLower();
    if (wgEn.length == 0) {
        wgEn = "true";
        if (db !is null) setSysKv(db, "wg_enabled", "true");
    }
    g_wg_enabled = (wgEn != "false" && wgEn != "0" && wgEn != "bench_bypass");

    string nicRoles = getSysKv(db, "nic_roles", "").strip();
    if (nicRoles.length == 0) {
        nicRoles = "{}";
        if (db !is null) setSysKv(db, "nic_roles", nicRoles);
    }
    g_nic_roles_json = nicRoles;
}

bool applyWireGuardMeshConfig(ref string diagMsg) {
    try {
        if (!g_wg_enabled) {
            runWgCmd(["ip", "link", "set", "down", "dev", "mech0"]);
            diagMsg = "WireGuard BENCH_BYPASS mode active (mech0 down)";
            return true;
        }
        if (!isValidWgPubKeyStr(g_wg_private_key)) {
            diagMsg = "Missing wg_private_key";
            return false;
        }
        int listenPortNum = 51820;
        if (g_wg_listen_port.strip().length > 0) {
            int lp = -1;
            try { lp = to!int(g_wg_listen_port.strip()); } catch (Exception) { lp = -1; }
            if (lp < 1 || lp > 65535) {
                diagMsg = "Invalid wg_listen_port (must be 1..65535)";
                return false;
            }
            listenPortNum = lp;
        }
        string listenPort = to!string(listenPortNum);

        string selfWgIpClean = g_wg_ip.strip();
        auto slashIdx = selfWgIpClean.indexOf('/');
        if (slashIdx > 0) selfWgIpClean = selfWgIpClean[0 .. slashIdx];
        if (selfWgIpClean.length > 0 && !isValidIpv4Addr(selfWgIpClean)) {
            diagMsg = "Invalid wg_ip format";
            return false;
        }

        string conf = "[Interface]\n";
        conf ~= "PrivateKey = " ~ g_wg_private_key.strip() ~ "\n";
        conf ~= "ListenPort = " ~ listenPort ~ "\n\n";

        bool[string] seenPubKeys;
        ensureDevicesMutex();
        DeviceDef[] devSnap;
        synchronized (g_devices_mutex) {
            devSnap = g_devices.dup;
        }
        foreach (ref d; devSnap) {
            string pPub = d.wg_public_key.strip();
            string pWg  = d.wg_ip.strip();
            if (!isValidWgPubKeyStr(pPub) || pWg.length == 0) continue;
            if (pPub == g_wg_public_key.strip()) continue;
            auto pSlash = pWg.indexOf('/');
            string pWgHost = pSlash > 0 ? pWg[0 .. pSlash] : pWg;
            if (!isValidIpv4Addr(pWgHost)) continue;
            if (selfWgIpClean.length > 0 && pWgHost == selfWgIpClean) continue;
            if ((pPub in seenPubKeys) !is null) continue;
            seenPubKeys[pPub] = true;

            string physIp = d.physical_endpoint_ip.strip();
            if (physIp.length == 0 && !d.address.startsWith("10.77.0.") && !d.address.startsWith("/dev/")) {
                physIp = d.address.strip();
            }
            int pPort = (d.wg_listen_port > 0 && d.wg_listen_port <= 65535) ? d.wg_listen_port : 51820;

            conf ~= "[Peer]\n";
            conf ~= "PublicKey = " ~ pPub ~ "\n";
            conf ~= "AllowedIPs = " ~ pWgHost ~ "/32\n";
            if (physIp.length > 0 && isValidIpv4Addr(physIp)) {
                conf ~= format("Endpoint = %s:%d\n", physIp, pPort);
            }
            conf ~= "PersistentKeepalive = 15\n\n";
        }

        writeStrictWireGuardFile("/etc/wireguard/mech0.conf", conf);

        if (selfWgIpClean.length == 0) {
            diagMsg = "mech0.conf written (waiting for wg_ip assignment)";
            return true;
        }
        string cidr = selfWgIpClean ~ "/24";
        if (runWgCmd(["ip", "link", "show", "dev", "mech0"]).status != 0) {
            runWgCmd(["ip", "link", "add", "dev", "mech0", "type", "wireguard"]);
        }
        runWgCmd(["ip", "address", "flush", "dev", "mech0"]);
        runWgCmd(["ip", "address", "replace", cidr, "dev", "mech0"]);
        auto syncRes = runWgCmd(["wg", "syncconf", "mech0", "/etc/wireguard/mech0.conf"]);
        if (syncRes.status != 0) {
            syncRes = runWgCmd(["wg", "setconf", "mech0", "/etc/wireguard/mech0.conf"]);
        }
        auto upRes = runWgCmd(["ip", "link", "set", "up", "dev", "mech0"]);
        bool ok = (syncRes.status == 0 && upRes.status == 0);
        diagMsg = ok ? ("mech0 UP on " ~ cidr) : ("mech0 error: " ~ (syncRes.status != 0 ? syncRes.output.strip() : upRes.output.strip()));
        return ok;
    } catch (Exception e) {
        diagMsg = "Exception applying WireGuard config: " ~ e.msg;
        return false;
    }
}

__gshared string g_selftest_work_dir = "";

string ensureLocalApiToken(sqlite3* db) {
    string tok = getSysKv(db, "local_api_token", "").strip();
    if (tok.length < 32 || tok == "dev_bypass" || tok == "mech_fleet_default_key") {
        ubyte[32] rnd;
        bool gotRnd = false;
        try {
            int ufd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
            if (ufd >= 0) {
                auto nr = posixRead(ufd, rnd.ptr, 32);
                posixClose(ufd);
                if (nr == 32) gotRnd = true;
            }
        } catch (Exception) {}
        if (gotRnd) {
            char[64] hexBuf;
            static immutable char[16] hexDigits = "0123456789abcdef";
            for (size_t i = 0; i < 32; i++) {
                hexBuf[i * 2]     = hexDigits[(rnd[i] >> 4) & 0xF];
                hexBuf[i * 2 + 1] = hexDigits[rnd[i] & 0xF];
            }
            tok = hexBuf[].idup;
        } else {
            string seed = format("%s:%s:%d:%s", detectHostPrimaryIp(), nowTimeStr(), monotonicNs(), g_active_cartridge_path);
            tok = toHexString(sha256Of(seed)).idup.toLower();
        }
        if (db !is null) {
            setSysKv(db, "local_api_token", tok);
        }
    }
    g_local_api_token = tok;
    string tokDir = g_selftest_work_dir.length > 0 ? g_selftest_work_dir : (g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT);
    writeStrict0600File(buildPath(tokDir, ".local_api_token"), tok ~ "\n");
    return tok;
}

string generateCsprngHexBytes(size_t byteCount) {
    if (byteCount == 0) return "";
    ubyte[] rnd = new ubyte[](byteCount);
    bool gotRnd = false;
    try {
        int ufd = open("/dev/urandom", O_RDONLY | LINUX_O_CLOEXEC);
        if (ufd >= 0) {
            auto nr = posixRead(ufd, rnd.ptr, byteCount);
            posixClose(ufd);
            if (nr == cast(ptrdiff_t)byteCount) gotRnd = true;
        }
    } catch (Exception) {}
    if (gotRnd) {
        char[] hexBuf = new char[](byteCount * 2);
        static immutable char[16] hexDigits = "0123456789abcdef";
        for (size_t i = 0; i < byteCount; i++) {
            hexBuf[i * 2]     = hexDigits[(rnd[i] >> 4) & 0xF];
            hexBuf[i * 2 + 1] = hexDigits[rnd[i] & 0xF];
        }
        return cast(string)hexBuf;
    }
    string seed = format("bob:%s:%s:%d:%s", detectHostPrimaryIp(), nowTimeStr(), monotonicNs(), g_active_cartridge_path);
    string d = toHexString(sha256Of(seed)).idup.toLower();
    while (d.length < byteCount * 2) d ~= d;
    return d[0 .. byteCount * 2];
}

private void writeBobToken0640File(string path, string content) nothrow {
    try {
        import core.sys.posix.unistd : fchown, uid_t, gid_t;
        import core.sys.posix.grp : getgrnam;
        string parent = dirName(path);
        if (parent.length > 0 && !exists(parent)) mkdirRecurse(parent);
        string tmpPath = path ~ ".tmp";
        int fd = open(tmpPath.toStringz(), O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!640);
        if (fd < 0) return;
        fchmod(fd, octal!640);
        auto grp = getgrnam("mech");
        if (grp !is null) {
            fchown(fd, cast(uid_t)-1, grp.gr_gid);
        }
        if (content.length > 0) {
            posixWrite(fd, content.ptr, content.length);
        }
        posixFsync(fd);
        posixClose(fd);
        rename(tmpPath.toStringz(), path.toStringz());
        chmod(path.toStringz(), octal!640);
    } catch (Throwable) {}
}

string ensureBobApiToken(sqlite3* db) {
    string tok = getSysKv(db, "bob_api_token", "").strip();
    if (tok.length < 32 || !tok.startsWith("mech_bob_") || tok == g_local_api_token) {
        tok = "mech_bob_" ~ generateCsprngHexBytes(24);
        if (tok == g_local_api_token) {
            tok = "mech_bob_" ~ generateCsprngHexBytes(24);
        }
        if (db !is null) {
            setSysKv(db, "bob_api_token", tok);
        }
    }
    g_bob_api_token = tok;
    string tokDir = g_selftest_work_dir.length > 0 ? g_selftest_work_dir : (g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT);
    try {
        if (tokDir == "/var/lib/mech/mech-studio" || (g_data_dir_override.length > 0 && g_selftest_work_dir.length == 0)) {
            import core.sys.posix.unistd : chown, uid_t;
            import core.sys.posix.grp : getgrnam;
            chmod(tokDir.toStringz(), octal!750);
            auto grp = getgrnam("mech");
            if (grp !is null) {
                chown(tokDir.toStringz(), cast(uid_t)-1, grp.gr_gid);
            }
        }
        string localTokPath = buildPath(tokDir, ".local_api_token");
        if (exists(localTokPath)) chmod(localTokPath.toStringz(), octal!600);
        if (g_active_cartridge_path.length > 0 && exists(g_active_cartridge_path)) {
            enforceStrictSqlitePerms(g_active_cartridge_path);
        }
    } catch (Throwable) {}
    writeBobToken0640File(buildPath(tokDir, ".bob_api_token"), tok ~ "\n");
    return tok;
}

string ensureAgentApiToken(sqlite3* db) {
    string tok = getSysKv(db, "agent_api_token", "").strip();
    if (tok.length < 32 || !tok.startsWith("mech_agent_") || tok == g_local_api_token || tok == g_bob_api_token) {
        tok = "mech_agent_" ~ generateCsprngHexBytes(24);
        if (tok == g_local_api_token || tok == g_bob_api_token) {
            tok = "mech_agent_" ~ generateCsprngHexBytes(24);
        }
        if (db !is null) {
            setSysKv(db, "agent_api_token", tok);
        }
    }
    g_agent_api_token = tok;
    string tokDir = g_selftest_work_dir.length > 0 ? g_selftest_work_dir : (g_data_dir_override.length > 0 ? g_data_dir_override : WORKSPACE_ROOT);
    try {
        if (tokDir == "/var/lib/mech/mech-studio" || (g_data_dir_override.length > 0 && g_selftest_work_dir.length == 0)) {
            import core.sys.posix.unistd : chown, uid_t;
            import core.sys.posix.grp : getgrnam;
            chmod(tokDir.toStringz(), octal!750);
            auto grp = getgrnam("mech");
            if (grp !is null) {
                chown(tokDir.toStringz(), cast(uid_t)-1, grp.gr_gid);
            }
        }
    } catch (Throwable) {}
    writeBobToken0640File(buildPath(tokDir, ".agent_api_token"), tok ~ "\n");
    return tok;
}

void saveHalPortConfigRow(sqlite3* db, ref const(HalPortConfig) pc) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    string sql = `INSERT INTO sys_hal_ports (port_id, port_type, role, logical_alias, ipv4_cidr, gateway, dns, can_backend, can_bitrate, can_restart_ms, serial_mode, baud_rate, enabled, updated_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
ON CONFLICT(port_id) DO UPDATE SET port_type=excluded.port_type, role=excluded.role, logical_alias=excluded.logical_alias, ipv4_cidr=excluded.ipv4_cidr, gateway=excluded.gateway, dns=excluded.dns, can_backend=excluded.can_backend, can_bitrate=excluded.can_bitrate, can_restart_ms=excluded.can_restart_ms, serial_mode=excluded.serial_mode, baud_rate=excluded.baud_rate, enabled=excluded.enabled, updated_at=excluded.updated_at;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, pc.port_id.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, pc.port_type.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, pc.role.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 4, pc.logical_alias.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 5, pc.ipv4_cidr.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 6, pc.gateway.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 7, pc.dns.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 8, pc.can_backend.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 9, pc.can_bitrate);
        sqlite3_bind_int(stmt, 10, pc.can_restart_ms);
        sqlite3_bind_text(stmt, 11, pc.serial_mode.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 12, pc.baud_rate);
        sqlite3_bind_int(stmt, 13, pc.enabled);
        sqlite3_bind_text(stmt, 14, pc.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void saveHalIoPointRow(sqlite3* db, ref const(HalIoPoint) pt) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    string sql = `INSERT INTO hal_io_points (point, direction, mirror_global, description, bcm_pin, active_low, state, updated_at, fail_safe_mode, watchdog_global, io_type, driver_mode, target_block, target_hal_driver, target_hal_fn, target_device, on_payload, off_payload, hw_address, analog_value, unit, pin_mode, raw_counts)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23)
ON CONFLICT(point) DO UPDATE SET direction=excluded.direction, mirror_global=excluded.mirror_global, description=excluded.description, bcm_pin=excluded.bcm_pin, active_low=excluded.active_low, state=excluded.state, updated_at=excluded.updated_at, fail_safe_mode=excluded.fail_safe_mode, watchdog_global=excluded.watchdog_global, io_type=excluded.io_type, driver_mode=excluded.driver_mode, target_block=excluded.target_block, target_hal_driver=excluded.target_hal_driver, target_hal_fn=excluded.target_hal_fn, target_device=excluded.target_device, on_payload=excluded.on_payload, off_payload=excluded.off_payload, hw_address=excluded.hw_address, analog_value=excluded.analog_value, unit=excluded.unit, pin_mode=excluded.pin_mode, raw_counts=excluded.raw_counts;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, pt.point.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, pt.direction.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, pt.mirror_global.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 4, pt.description.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 5, pt.bcm_pin);
        sqlite3_bind_int(stmt, 6, pt.active_low);
        sqlite3_bind_int(stmt, 7, pt.state);
        sqlite3_bind_text(stmt, 8, pt.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 9, pt.fail_safe_mode.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 10, pt.watchdog_global.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 11, pt.io_type.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 12, pt.driver_mode.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 13, pt.target_block.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 14, pt.target_hal_driver.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 15, pt.target_hal_fn.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 16, pt.target_device.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 17, pt.on_payload.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 18, pt.off_payload.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 19, pt.hw_address.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_double(stmt, 20, pt.analog_value);
        sqlite3_bind_text(stmt, 21, pt.unit.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 22, pt.pin_mode.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 23, pt.raw_counts);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void saveHalPrimitiveRow(sqlite3* db, ref const(HalPrimitive) hp) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    string sql = `INSERT INTO hal_primitives (name, hw_target, signature, description, code, last_status, last_output, lang, so_path, so_size_bytes, exported_funcs_json, latency_us, compiler_output)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
ON CONFLICT(name) DO UPDATE SET hw_target=excluded.hw_target, signature=excluded.signature, description=excluded.description, code=excluded.code, last_status=excluded.last_status, last_output=excluded.last_output, lang=excluded.lang, so_path=excluded.so_path, so_size_bytes=excluded.so_size_bytes, exported_funcs_json=excluded.exported_funcs_json, latency_us=excluded.latency_us, compiler_output=excluded.compiler_output;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, hp.name.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, hp.hw_target.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, hp.signature.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 4, hp.description.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 5, hp.code.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 6, hp.last_status.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 7, hp.last_output.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 8, hp.lang.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 9, hp.so_path.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(stmt, 10, hp.so_size_bytes);
        sqlite3_bind_text(stmt, 11, hp.exported_funcs_json.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_double(stmt, 12, hp.latency_us);
        sqlite3_bind_text(stmt, 13, hp.compiler_output.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void saveHmiConfigRow(sqlite3* db, ref JSONValue cfg) {
    if (db is null) return;
    normalizeHmiConfig(cfg);
    string cj = cfg.toString();
    string title = ("title" in cfg && cfg["title"].type == JSONType.string) ? cfg["title"].str : "THERMOSTAT OPERATOR DECK";
    int baseW = ("base_w" in cfg && cfg["base_w"].type == JSONType.integer) ? cast(int)cfg["base_w"].integer : 1024;
    int baseH = ("base_h" in cfg && cfg["base_h"].type == JSONType.integer) ? cast(int)cfg["base_h"].integer : 600;
    string tabsJ = ("tabs" in cfg) ? cfg["tabs"].toString() : `["0: MAIN OPS", "1: I/O & RELAYS", "2: DEVICE DIAG"]`;
    string widgetsJ = ("widgets" in cfg) ? cfg["widgets"].toString() : "[]";
    int cleared = ("layout_cleared" in cfg && (cfg["layout_cleared"].type == JSONType.true_ || (cfg["layout_cleared"].type == JSONType.integer && cfg["layout_cleared"].integer != 0))) ? 1 : 0;
    string ts = nowTimeStr();

    sqlite3_stmt* stmt = null;
    string sql = "INSERT INTO sys_hmi (id, config_json, title, base_w, base_h, tabs_json, widgets_json, layout_cleared, updated_at) VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8) ON CONFLICT(id) DO UPDATE SET config_json=excluded.config_json, title=excluded.title, base_w=excluded.base_w, base_h=excluded.base_h, tabs_json=excluded.tabs_json, widgets_json=excluded.widgets_json, layout_cleared=excluded.layout_cleared, updated_at=excluded.updated_at;";
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, cj.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, title.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 3, baseW);
        sqlite3_bind_int(stmt, 4, baseH);
        sqlite3_bind_text(stmt, 5, tabsJ.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 6, widgetsJ.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(stmt, 7, cleared);
        sqlite3_bind_text(stmt, 8, ts.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void saveHalProfileCartridgeRow(sqlite3* db, ref const(HalTargetProfileEntry) e, string dSource) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    string sql = `INSERT INTO sys_hal_profiles (id, title, d_filename, d_source, manifest_json, updated_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6)
ON CONFLICT(id) DO UPDATE SET title=excluded.title, d_filename=excluded.d_filename, d_source=excluded.d_source, manifest_json=excluded.manifest_json, updated_at=excluded.updated_at;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, e.id.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, e.title.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 3, e.d_filename.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 4, dSource.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 5, e.manifest_json.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 6, e.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void deleteHalProfileCartridgeRow(sqlite3* db, string profId) {
    if (db is null) return;
    sqlite3_stmt* stmt = null;
    if (sqlite3_prepare_v2(db, "DELETE FROM sys_hal_profiles WHERE id=?1;", -1, &stmt, null) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, normalizeHalProfileId(profId).toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);
    }
}

void ensureSystemGlobalsInShm() {
    if (g_db is null) return;
    if (getSysKv(g_db, "_schema_seeded", "") == "1") return;

    long existingCount = 0;
    {
        sqlite3_stmt* cntStmt = null;
        if (sqlite3_prepare_v2(g_db, "SELECT COUNT(*) FROM sys_globals;", -1, &cntStmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(cntStmt);
            if (sqlite3_step(cntStmt) == SQLITE_ROW) {
                existingCount = sqlite3_column_int64(cntStmt, 0);
            }
        }
    }

    if (existingCount == 0) {
        string[2][] sysDefaults = [
            ["sys_ip", "str"],
            ["sys_hal_profile", "str"],
            ["sys_cpu_pct", "float"],
            ["sys_ram_pct", "float"],
            ["sys_temp_c", "float"],
            ["sys_disk_pct", "float"],
            ["loop_ticks", "int"]
        ];
        foreach (pair; sysDefaults) {
            if (getGlobalSlotIndex(pair[0]) < 0) {
                string defVal = (pair[0] == "sys_hal_profile") ? "NONE" : ((pair[1] == "str") ? detectHostPrimaryIp() : "0");
                registerOrUpdateGlobal(pair[0], pair[1], defVal, 0, "System telemetry tag", nowTimeStr(), defVal, 0, false, true);
                sqlite3_stmt* ins = null;
                if (sqlite3_prepare_v2(g_db, "INSERT OR IGNORE INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms) VALUES (?1, ?2, ?3, 0, 'System telemetry tag', ?4, ?3, 0);", -1, &ins, null) == SQLITE_OK) {
                    sqlite3_bind_text(ins, 1, pair[0].toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(ins, 2, pair[1].toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(ins, 3, defVal.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(ins, 4, nowTimeStr().toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(ins);
                    sqlite3_finalize(ins);
                }
            }
        }
    }
    setSysKv(g_db, "_schema_seeded", "1");
}

void syncResilienceGlobalsInShm() nothrow {
    try {
        double curRss = readProcessRssMbFast();
        double limMb = g_sys_ram_limit_mb;
        bool overLim = (curRss > limMb);
        double upMs = getServiceUptimeMs();

        int sRam = getGlobalSlotIndex("sys_ram_mb");
        if (sRam >= 0) mech_gvl_set_float_slot(sRam, curRss);
        int sLim = getGlobalSlotIndex("sys_ram_limit_mb");
        if (sLim >= 0) mech_gvl_set_float_slot(sLim, limMb);
        int sOver = getGlobalSlotIndex("sys_ram_over_limit");
        if (sOver >= 0) mech_gvl_set_bool_slot(sOver, overLim ? 1 : 0);
        int sUp = getGlobalSlotIndex("sys_uptime_ms");
        if (sUp >= 0) mech_gvl_set_float_slot(sUp, upMs);
    } catch (Throwable) {}
}

void ensureResilienceSystemGlobals() {
    if (g_db is null) return;
    string rawRamLim = getSysKv(g_db, "sys_ram_limit_mb", "256").strip();
    try {
        double parsedLim = rawRamLim.to!double;
        if (parsedLim >= 16.0 && parsedLim <= 65536.0) g_sys_ram_limit_mb = parsedLim;
    } catch (Exception) {}

    double curRss = readProcessRssMbFast();
    bool overLim = (curRss > g_sys_ram_limit_mb);
    double upMs = getServiceUptimeMs();

    string[4][] resTags = [
        ["sys_ram_mb", "float", format("%.1f", curRss), "Current Process VmRSS Memory Usage (MB)"],
        ["sys_ram_limit_mb", "float", format("%.1f", g_sys_ram_limit_mb), "Configured Soft RAM Threshold (MB)"],
        ["sys_ram_over_limit", "bool", overLim ? "true" : "false", "True when sys_ram_mb exceeds sys_ram_limit_mb"],
        ["sys_uptime_ms", "float", format("%.0f", upMs), "Monotonic Milliseconds Since Service Start"]
    ];
    foreach (t; resTags) {
        int slot = getGlobalSlotIndex(t[0]);
        if (slot < 0) {
            registerOrUpdateGlobal(t[0], t[1], t[2], 0, t[3], nowTimeStr(), t[2], 0, false, true, "GENERAL");
            sqlite3_stmt* ins = null;
            if (sqlite3_prepare_v2(g_db, "INSERT OR IGNORE INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, 'GENERAL');", -1, &ins, null) == SQLITE_OK) {
                sqlite3_bind_text(ins, 1, t[0].toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, t[1].toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, t[2].toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, t[3].toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, nowTimeStr().toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
                sqlite3_finalize(ins);
            }
            slot = getGlobalSlotIndex(t[0]);
        }
        if (slot >= 0) {
            markGlobalMetaInDb(slot, true);
        }
    }
    syncResilienceGlobalsInShm();
}

void setSysRamLimitMb(double limitMb) {
    if (!isFinite(limitMb)) limitMb = 256.0;
    if (limitMb < 16.0) limitMb = 16.0;
    if (limitMb > 65536.0) limitMb = 65536.0;
    g_sys_ram_limit_mb = limitMb;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            setSysKv(g_db, "sys_ram_limit_mb", format("%.1f", limitMb));
        }
    }
    syncResilienceGlobalsInShm();
}

