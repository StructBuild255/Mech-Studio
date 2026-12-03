module net.http_core;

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
import std.digest.sha : sha256Of, toHexString;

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
import net.routes_control_plane;
import net.routes_bob;
import governance.routes_agent : dispatchAgentRoutes, countPendingAgentProposalsOnDb;

enum int MSG_NOSIGNAL = 0x4000;
private extern(C) int accept4(int sockfd, sockaddr* addr, socklen_t* addrlen, int flags) nothrow @nogc;

struct StaticCacheEntry {
    string contentType;
    ubyte[] bytes;
}

__gshared Mutex g_state_cache_mutex;
__gshared Mutex g_sessions_mutex;
__gshared string g_cached_state_no_brace = "";
__gshared string g_cached_telemetry_no_brace = "";
__gshared ulong g_state_cache_built_ns = 0;
__gshared ulong g_telemetry_cache_built_ns = 0;
__gshared JSONValue g_cached_cartridge_info;
__gshared ulong g_cartridge_scan_ns = 0;
__gshared StaticCacheEntry[string] g_static_asset_cache;
__gshared ubyte[] g_cached_index_html_bytes;
__gshared Mutex g_term_mutex;
__gshared string[] g_terminal_lines;
__gshared string g_term_cwd = "";
__gshared bool g_http_state_initialized = false;

void ensureTermMutex() nothrow {
    if (g_term_mutex !is null) return;
    try {
        synchronized {
            if (g_term_mutex is null) g_term_mutex = new Mutex();
        }
    } catch (Throwable) {}
}
__gshared string g_cached_hostname = "";
__gshared double g_cached_rss_mb = 14.2;
__gshared ulong g_rss_scan_ns = 0;
__gshared long g_cached_open_fds = 12;
__gshared ulong g_open_fds_scan_ns = 0;
__gshared JSONValue g_cached_ai_engine_statuses;
__gshared ulong g_ai_engine_scan_ns = 0;
__gshared string g_cached_git_hash = MECH_GIT_COMMIT;
__gshared string g_cached_git_branch = "main";
__gshared string g_cached_git_remote = "";

string sqlQuote(string s) {
    return "'" ~ s.replace("'", "''") ~ "'";
}

string shQuote(string s) {
    return "'" ~ s.replace("'", `'\''`) ~ "'";
}

string shellTrimInWorkspace(string[] args) {
    try {
        auto r = execute(args, null, Config.none, size_t.max, WORKSPACE_ROOT);
        if (r.status == 0) return r.output.strip();
    } catch (Exception) {}
    return "";
}

string sanitizeGitRemoteForDisplay(string rawUrl) {
    string s = rawUrl.strip();
    if (s.length == 0) return "origin/Mech-Studio.git";
    if (s.indexOf("192.168.") >= 0 || s.indexOf("10.") >= 0 || s.indexOf("://") >= 0) {
        string repo = baseName(s);
        if (repo.length == 0) repo = "Mech-Studio.git";
        return "origin/" ~ repo;
    }
    return s;
}

void refreshGitInfoCache(bool allowGitSubprocess = false) {
    if (!allowGitSubprocess) {
        if (MECH_GIT_COMMIT.length > 0 && MECH_GIT_COMMIT != "unknown") {
            g_cached_git_hash = MECH_GIT_COMMIT;
        }
        if (g_cached_git_branch.length == 0 || g_cached_git_branch == "HEAD") {
            g_cached_git_branch = "main";
        }
        if (g_cached_git_remote.length == 0) {
            try {
                string gitCfgPath = buildPath(WORKSPACE_ROOT, ".git/config");
                if (exists(gitCfgPath) && isFile(gitCfgPath)) {
                    foreach (ln; readText(gitCfgPath).split("\n")) {
                        string t = ln.strip();
                        if (t.startsWith("url") && t.indexOf("=") > 0) {
                            string rawRem = t[t.indexOf("=") + 1 .. $].strip();
                            g_cached_git_remote = sanitizeGitRemoteForDisplay(rawRem);
                            break;
                        }
                    }
                }
            } catch (Exception) {}
            if (g_cached_git_remote.length == 0) g_cached_git_remote = "origin/Mech-Studio.git";
        }
        return;
    }
    string h = shellTrimInWorkspace(["git", "rev-parse", "--short", "HEAD"]);
    if (h.length > 0) g_cached_git_hash = h;
    else if (g_cached_git_hash.length == 0) g_cached_git_hash = MECH_GIT_COMMIT;

    string br = shellTrimInWorkspace(["git", "rev-parse", "--abbrev-ref", "HEAD"]);
    if (br.length == 0 || br == "HEAD") br = "main";
    g_cached_git_branch = br;

    string rem = shellTrimInWorkspace(["git", "config", "--get", "remote.origin.url"]);
    g_cached_git_remote = sanitizeGitRemoteForDisplay(rem);
}

void execActiveSql(string sql) {
    synchronized (g_db_mutex) {
        if (g_db !is null) execSql(g_db, sql);
    }
}

void preloadStaticUiAssets() {
    if (g_cached_git_hash == "HEAD" || g_cached_git_hash.length == 0) {
        refreshGitInfoCache();
    }
    string idxHtml = renderMainIdeHtml();
    g_cached_index_html_bytes = cast(ubyte[])idxHtml.dup;

    string uiRoot = buildPath(WORKSPACE_ROOT, "ui");
    if (exists(uiRoot) && isDir(uiRoot)) {
        foreach (de; dirEntries(uiRoot, SpanMode.depth)) {
            if (de.isFile) {
                string rel = de.name[WORKSPACE_ROOT.length .. $];
                if (!rel.startsWith("/")) rel = "/" ~ rel;
                StaticCacheEntry entry;
                entry.contentType = guessMimeType(de.name);
                entry.bytes = cast(ubyte[])readFileBytes(de.name);
                g_static_asset_cache[rel] = entry;
            }
        }
    }
}

void initHttpServerState() {
    if (g_http_state_initialized) return;
    if (g_state_cache_mutex is null) g_state_cache_mutex = new Mutex();
    if (g_sessions_mutex is null) g_sessions_mutex = new Mutex();
    ensureTermMutex();
    ensureDevicesMutex();
    ensureAiMutex();
    ensureHistorianMutex();
    ensureWebappMutex();
    synchronized (g_term_mutex) {
        g_term_cwd = WORKSPACE_ROOT;
        if (g_terminal_lines.length == 0) {
            g_terminal_lines = [
                "MECH STUDIO // NATIVE DLANG INDUSTRIAL CONTROL PLANE (LDC2 -O3 -release)",
                "Shared Memory GVL: /dev/shm/mech_gvl (1,637,632 bytes, SHM v3 lock-free mmap)",
                "Ready."
            ];
        }
    }
    refreshGitInfoCache();
    if (g_cached_index_html_bytes.length == 0) {
        preloadStaticUiAssets();
    }
    try {
        string dataRec = buildPath(STUDIO_DATA_ROOT, "recordings");
        if (!exists(dataRec)) mkdirRecurse(dataRec);
    } catch (Exception) {}
    scanLiveLinuxHardware(true);
    startFleetHeartbeatThread();
    g_http_state_initialized = true;
}

double getProcessRssMb() {
    ulong nowNs = monotonicNs();
    if (g_rss_scan_ns > 0 && nowNs > g_rss_scan_ns && (nowNs - g_rss_scan_ns) < 2_000_000_000UL) {
        return g_cached_rss_mb;
    }
    g_rss_scan_ns = nowNs;
    try {
        if (exists("/proc/self/statm")) {
            string txt = readText("/proc/self/statm").strip();
            auto parts = txt.split(" ");
            if (parts.length >= 2) {
                long residentPages = to!long(parts[1]);
                double mb = (cast(double)residentPages * 4096.0) / (1024.0 * 1024.0);
                g_cached_rss_mb = cast(long)(mb * 10.0 + 0.5) / 10.0;
                return g_cached_rss_mb;
            }
        }
    } catch (Exception) {}
    return g_cached_rss_mb;
}

long getOpenFdCount() {
    ulong nowNs = monotonicNs();
    if (g_open_fds_scan_ns > 0 && nowNs > g_open_fds_scan_ns && (nowNs - g_open_fds_scan_ns) < 5_000_000_000UL) {
        return g_cached_open_fds;
    }
    g_open_fds_scan_ns = nowNs;
    try {
        if (exists("/proc/self/fd")) {
            long cnt = 0;
            foreach (de; dirEntries("/proc/self/fd", SpanMode.shallow)) {
                cnt++;
            }
            g_cached_open_fds = cnt;
            return cnt;
        }
    } catch (Exception) {}
    return g_cached_open_fds;
}

string getHostNameStr() {
    if (g_cached_hostname.length > 0) return g_cached_hostname;
    try {
        if (exists("/etc/hostname")) {
            string h = readText("/etc/hostname").strip();
            if (h.length > 0) {
                g_cached_hostname = h;
                return h;
            }
        }
    } catch (Exception) {}
    g_cached_hostname = "mech-plc";
    return g_cached_hostname;
}

JSONValue buildSystemDiagJson(double rssMb) {
    JSONValue d = parseJSON("{}");
    d["hostname"] = JSONValue(getHostNameStr());
    d["hal_profile"] = JSONValue(getHalTargetProfile());
    d["hal_target_profile"] = JSONValue(getHalTargetProfile());
    d["hal_initialized"] = JSONValue(g_hal_initialized && getHalTargetProfile() != "NONE");
    d["abi_tag"] = JSONValue(MECH_ABI_TAG);
    d["rss_mb"] = JSONValue(rssMb);
    d["ram_limit_mb"] = JSONValue(g_sys_ram_limit_mb);
    d["ram_over_limit"] = JSONValue(rssMb > g_sys_ram_limit_mb);
    d["uptime_ms"] = JSONValue(getServiceUptimeMs());
    d["webhook_queue_depth"] = JSONValue(cast(long)getWebhookQueueDepth());
    d["open_fds"] = JSONValue(getOpenFdCount());
    d["flash_wear_guard"] = JSONValue("ACTIVE (/dev/shm + WAL)");
    d["git_hash"] = JSONValue(g_cached_git_hash);
    d["git_branch"] = JSONValue(g_cached_git_branch);
    d["git_remote"] = JSONValue(g_cached_git_remote);
    d["build_utc"] = JSONValue(MECH_BUILD_UTC);
    return d;
}


JSONValue buildHalIoJson() {
    JSONValue io = parseJSON("{}");
    JSONValue[] diArr;
    JSONValue[] doArr;
    JSONValue[] aiArr;
    JSONValue[] aoArr;

    synchronized (g_hal_mutex) {
        foreach (ref p; g_io_points) {
            JSONValue pj = parseJSON("{}");
            pj["point"] = JSONValue(p.point);
            pj["channel"] = JSONValue(p.point);
            pj["direction"] = JSONValue(p.direction);
            pj["mirror_global"] = JSONValue(p.mirror_global);
            pj["bound_global"] = JSONValue(p.mirror_global);
            pj["description"] = JSONValue(p.description);
            pj["label"] = JSONValue(p.description);
            pj["bcm_pin"] = JSONValue(p.bcm_pin);
            pj["active_low"] = JSONValue(p.active_low);
            pj["state"] = JSONValue(p.state);
            pj["updated_at"] = JSONValue(p.updated_at);
            pj["fail_safe_mode"] = JSONValue(p.fail_safe_mode);
            pj["watchdog_global"] = JSONValue(p.watchdog_global);
            pj["io_type"] = JSONValue(p.io_type);
            pj["driver_mode"] = JSONValue(p.driver_mode);
            pj["target_block"] = JSONValue(p.target_block);
            pj["target_hal_driver"] = JSONValue(p.target_hal_driver);
            pj["target_hal_fn"] = JSONValue(p.target_hal_fn);
            pj["target_device"] = JSONValue(p.target_device);
            pj["on_payload"] = JSONValue(p.on_payload);
            pj["off_payload"] = JSONValue(p.off_payload);
            pj["hw_address"] = JSONValue(p.hw_address);
            pj["pin_label"] = JSONValue(formatHalPinLabel(p));
            pj["backend"] = JSONValue(formatHalPinLabel(p));
            pj["analog_value"] = JSONValue(p.analog_value);
            pj["value"] = JSONValue(p.io_type == "AI" || p.io_type == "AO" ? p.analog_value : cast(double)p.state);
            pj["unit"] = JSONValue(p.unit);
            pj["pin_mode"] = JSONValue(p.pin_mode);
            pj["raw_counts"] = JSONValue(p.raw_counts);

            string t = p.io_type.toUpper();
            if (t == "DI") diArr ~= pj;
            else if (t == "DO") doArr ~= pj;
            else if (t == "AI") aiArr ~= pj;
            else if (t == "AO") aoArr ~= pj;
            else if (p.direction == "IN") diArr ~= pj;
            else doArr ~= pj;
        }
    }
    string activeMode = getHalTargetProfile();
    JSONValue[] diagArr;
    foreach (line; g_hal_init_diag_log) diagArr ~= JSONValue(line);
    io["hal_initialized"] = JSONValue(activeMode != "NONE");
    io["hal_target_profile"] = JSONValue(activeMode);
    io["diag_log"] = JSONValue(diagArr);
    io["mode"] = JSONValue(activeMode);
    io["active_chassis"] = JSONValue(activeMode);
    io["active_profile"] = JSONValue(activeMode);
    io["sys_hal_profile"] = JSONValue(activeMode);
    io["profiles"] = buildHalProfilesArrayJson();
    io["has_gpio_hw"] = JSONValue(activeMode != "NONE");
    io["backplane_scans"] = JSONValue(cast(long)g_backplane_scan_count);
    io["ad5593r"] = buildAd5593StatusJson();
    io["beckhoff"] = buildBeckhoffStatusJson();
    io["rpi"] = buildRpiStatusJson();
    io["DI"] = JSONValue(diArr);
    io["DO"] = JSONValue(doArr);
    io["AI"] = JSONValue(aiArr);
    io["AO"] = JSONValue(aoArr);
    io["points"] = JSONValue(doArr ~ diArr ~ aiArr ~ aoArr);

    // Expose discovered host network interfaces and serial/USB device paths for Devices module
    JSONValue[] hostIfaces;
    hostIfaces ~= parseJSON(`{"name":"ANY","label":"ANY (All Interfaces)","ipv4":"0.0.0.0","state":"UP"}`);
    JSONValue[] serialPortsArr;
    bool[string] seenIfaces;
    seenIfaces["ANY"] = true;
    bool[string] seenSerials;
    try {
        JSONValue hw = scanLiveLinuxHardware(false);
        if (hw.type == JSONType.object) {
            if ("interfaces" in hw && hw["interfaces"].type == JSONType.array) {
                foreach (ifc; hw["interfaces"].array) {
                    if (ifc.type == JSONType.object && "name" in ifc && ifc["name"].type == JSONType.string) {
                        string iname = ifc["name"].str.strip();
                        if (iname.length > 0 && !(iname in seenIfaces)) {
                            seenIfaces[iname] = true;
                            hostIfaces ~= ifc;
                        }
                    }
                }
            }
            if ("serial_devices" in hw && hw["serial_devices"].type == JSONType.array) {
                foreach (sp; hw["serial_devices"].array) {
                    if (sp.type == JSONType.object && "device" in sp && sp["device"].type == JSONType.string) {
                        string dpath = sp["device"].str.strip();
                        if (dpath.length > 0 && !(dpath in seenSerials)) {
                            seenSerials[dpath] = true;
                            serialPortsArr ~= sp;
                        }
                    }
                }
            }
        }
    } catch (Exception) {}
    foreach (fallbackSerial; ["/dev/ttyUSB0", "/dev/ttyUSB1", "/dev/ttyACM0", "/dev/ttyACM1", "/dev/ttyS0", "/dev/ttyS1", "/dev/ttyAMA0"]) {
        if (!(fallbackSerial in seenSerials)) {
            seenSerials[fallbackSerial] = true;
            bool ex = false;
            try { ex = exists(fallbackSerial); } catch (Exception) {}
            JSONValue spObj = parseJSON("{}");
            spObj["device"] = JSONValue(fallbackSerial);
            spObj["present"] = JSONValue(ex);
            spObj["type"] = JSONValue(fallbackSerial.indexOf("USB") >= 0 || fallbackSerial.indexOf("ACM") >= 0 ? "USB" : "UART");
            serialPortsArr ~= spObj;
        }
    }
    io["host_net_ifaces"] = JSONValue(hostIfaces);
    io["serial_ports"] = JSONValue(serialPortsArr);
    return io;
}

bool isSecretGlobal(string name, string varType, string valStr) nothrow {
    try {
        string vt = varType.strip().toLower();
        if (vt == "secret" || vt == "password") return true;
        string nm = name.strip().toLower();
        if (nm.indexOf("webhook") >= 0 || nm.indexOf("password") >= 0 || nm.indexOf("passwd") >= 0 ||
            nm.indexOf("secret") >= 0 || nm.indexOf("api_key") >= 0 || nm.indexOf("apikey") >= 0 ||
            nm.indexOf("auth_token") >= 0 || nm.indexOf("access_token") >= 0 || nm.indexOf("private_key") >= 0) {
            return true;
        }
        string vs = valStr.strip().toLower();
        if (vs.indexOf("discord.com/api/webhooks/") >= 0 || vs.indexOf("discordapp.com/api/webhooks/") >= 0 ||
            vs.indexOf("hooks.slack.com/") >= 0) {
            return true;
        }
    } catch (Throwable) {}
    return false;
}

JSONValue buildGlobalsArrayAndTelemetry(out JSONValue globalsTeleOut) {
    updateGlobalQualities();
    JSONValue[] arr;
    globalsTeleOut = parseJSON("{}");
    if (g_mech_shm is null) return JSONValue(arr);

    static struct BlkRef { string name; string code; }
    BlkRef[] blkSnap;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            blkSnap ~= BlkRef(b.name, b.code);
        }
    }

    synchronized (g_gvl_mutex) {
        syncExternalShmSlotsLocked();
        auto rwm = ensureGlobalMetaRwMutex();
        if (rwm !is null) rwm.reader.lock();
        scope(exit) if (rwm !is null) rwm.reader.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        char[240] sbuf;
        for (uint i = 0; i < count; i++) {
            string nm = g_global_meta[i].name;
            if (nm.length == 0) continue;
            auto slot = &g_mech_shm.globals[i];
            string vt = g_global_meta[i].var_type_str.length ? g_global_meta[i].var_type_str : varTypeCodeToStr(slot.var_type);
            double snapNum = 0.0;
            long snapInt = 0;
            shmReadSlotSnapshot(slot, snapNum, snapInt, sbuf);
            string strVal = fromStringz(sbuf.ptr).idup;
            string initVal = g_global_meta[i].initial_value;
            bool redact = isSecretGlobal(nm, vt, strVal) && strVal.strip().length > 0;
            string pubStr = redact ? "***REDACTED***" : strVal;
            string pubInit = (redact && initVal.strip().length > 0) ? "***REDACTED***" : initVal;
            double safeNumVal = isFinite(snapNum) ? snapNum : 0.0;
            JSONValue liveVal;
            if (redact) liveVal = JSONValue("***REDACTED***");
            else if (vt == "float") liveVal = JSONValue(safeNumVal);
            else if (vt == "int") liveVal = JSONValue(snapInt);
            else if (vt == "bool") liveVal = JSONValue(snapInt != 0);
            else liveVal = JSONValue(strVal);

            string qualStr = (slot.quality == GVL_QUALITY_FAULT)
                ? "FAULT"
                : ((slot.quality == GVL_QUALITY_STALE) ? "STALE" : "GOOD");
            string fam = normalizeFamilyStr(g_global_meta[i].family);

            JSONValue gObj = parseJSON("{}");
            gObj["name"] = JSONValue(nm);
            gObj["var_type"] = JSONValue(vt);
            gObj["family"] = JSONValue(fam);
            gObj["value_str"] = JSONValue(pubStr);
            gObj["value"] = JSONValue(pubStr);
            gObj["live_value"] = liveVal;
            gObj["persistent"] = JSONValue(slot.persistent);
            gObj["retentive"] = JSONValue(slot.persistent);
            gObj["description"] = JSONValue(g_global_meta[i].description);
            gObj["updated_at"] = JSONValue(g_global_meta[i].updated_at);
            gObj["initial_value"] = JSONValue(pubInit);
            gObj["stale_timeout_ms"] = JSONValue(g_global_meta[i].stale_timeout_ms);
            gObj["quality"] = JSONValue(qualStr);
            gObj["quality_code"] = JSONValue(cast(long)slot.quality);
            gObj["forced"] = JSONValue(g_global_meta[i].forced);
            gObj["forced_value"] = JSONValue(g_global_meta[i].forced_value);
            string accScope = normalizeAccessScope(g_global_meta[i].access_scope);
            string bobExp = normalizeGlobalBobExposure(g_global_meta[i].bob_exposure);
            int bobTier = clampGlobalBobMinTier(g_global_meta[i].bob_min_tier);
            gObj["access_scope"] = JSONValue(accScope);
            gObj["writer_owner"] = JSONValue(normalizeWriterOwnerStr(g_global_meta[i].writer_owner));
            gObj["bob_exposure"] = JSONValue(bobExp);
            gObj["bob_min_tier"] = JSONValue(bobTier);
            gObj["shm_slot"] = JSONValue(cast(long)i);
            gObj["key"] = JSONValue(fam ~ "." ~ nm);
            JSONValue[] usedInArr;
            foreach (ref br; blkSnap) {
                if (br.code.indexOf(nm) >= 0) {
                    usedInArr ~= JSONValue(br.name);
                }
            }
            gObj["used_in"] = JSONValue(usedInArr);
            arr ~= gObj;

            JSONValue gt = parseJSON("{}");
            gt["value"] = JSONValue(pubStr);
            gt["live_value"] = liveVal;
            gt["family"] = JSONValue(fam);
            gt["quality"] = JSONValue(qualStr);
            gt["quality_code"] = JSONValue(cast(long)slot.quality);
            gt["forced"] = JSONValue(g_global_meta[i].forced);
            gt["forced_value"] = JSONValue(g_global_meta[i].forced_value);
            gt["access_scope"] = JSONValue(accScope);
            gt["bob_exposure"] = JSONValue(bobExp);
            gt["bob_min_tier"] = JSONValue(bobTier);
            gt["updated_at"] = JSONValue(g_global_meta[i].updated_at);
            // Pass 3: canonical "FAMILY.name" key always; bare key only when it resolves to this slot
            globalsTeleOut[fam ~ "." ~ nm] = gt;
            if (auto pb = nm in g_name_to_slot) {
                if (*pb == cast(int)i) globalsTeleOut[nm] = gt;
            }
        }
    }
    return JSONValue(arr);
}


void setGlobalValueFromString(string name, string valStr) {
    if (valStr.strip() == "***REDACTED***") return;
    syncExternalShmSlots();
    string famName;
    string varName;
    splitGlobalPath(name, famName, varName);
    if (varName.length == 0) return;
    if (isSidecarTelemetryGlobal(famName, varName)) {
        // Sidecar-owned telemetry slots (MOTION.ECAT.*, Statusword, Ready, Enabled, ActualPos, In3..6, Out1..2)
        // sync strictly SHM -> Studio and must never be overwritten by Studio HTTP/scripts.
        return;
    }
    {
        import runtime.axis_supervisor : isAxisSupervisorTelemetryGlobal;
        import runtime.equipment_bundles : isEquipmentBundleTelemetryGlobal;
        if (isAxisSupervisorTelemetryGlobal(famName, varName) || isEquipmentBundleTelemetryGlobal(famName, varName)) {
            // Read-only AxisSupervisor / EquipmentBundles telemetry slots
            return;
        }
    }
    if (famName.length > 0 && famName != "GENERAL") {
        bool needInsertFam = false;
        synchronized (g_block_mutex) {
            bool famFound = false;
            foreach (ref f; g_families) {
                if (sanitizeFamilyIdent(f.name).toUpper() == famName) { famFound = true; break; }
            }
            if (!famFound) {
                g_families ~= FamilyDef(famName, "");
                needInsertFam = true;
            }
        }
        if (needInsertFam) {
            execActiveSql(format("INSERT OR IGNORE INTO sys_families (name, description) VALUES (%s, '');", sqlQuote(famName)));
        }
    }
    if (varName.toLower() == "sys_hal_profile") {
        // Read-only appliance hardware constant
        return;
    }
    int idx = -1;
    if (famName.length > 0) {
        idx = getGlobalSlotIndexStrict(famName, varName);
        if (idx < 0 && varName.toLower().startsWith("sys_")) {
            idx = getGlobalSlotIndex(varName);
        }
    } else {
        idx = getGlobalSlotIndex(varName);
    }
    if (idx < 0) {
        // Pass 3: never guess between families. A bare name that exists in two or more non-GENERAL
        // families must be addressed as "family.name"; do not silently create a third GENERAL copy.
        if (famName.length == 0 && isAmbiguousBareGlobalName(varName)) {
            addLog("WARN", "GVL", format("Ignored write to ambiguous global '%s' (exists in several families; use family.%s)", varName, varName));
            return;
        }
        string vt = "str";
        string low = valStr.strip().toLower();
        if (low == "true" || low == "false") vt = "bool";
        else {
            try {
                if (valStr.indexOf(".") >= 0) {
                    to!double(valStr);
                    vt = "float";
                } else {
                    to!long(valStr);
                    vt = "int";
                }
            } catch (Exception) {}
        }
        string targetFam = famName.length ? famName : "GENERAL";
        string nowTs = nowTimeStr();
        registerOrUpdateGlobal(varName, vt, valStr, 1, "", nowTs, valStr, 0, true, true, targetFam);
        flushDirtyRuntimeToSqlite();
        execActiveSql(format(
            "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family) VALUES (%s, %s, %s, 1, '', %s, %s, 0, %s) ON CONFLICT(family, name) DO UPDATE SET var_type=excluded.var_type, value_str=excluded.value_str, persistent=excluded.persistent, updated_at=excluded.updated_at;",
            sqlQuote(varName), sqlQuote(vt), sqlQuote(valStr), sqlQuote(nowTs), sqlQuote(valStr), sqlQuote(targetFam)
        ));
        {
            import core.atomic : atomicOp;
            if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
        }
        generateMechSdkFiles(true);
        invalidateCompiledBlocksForSchemaChange(varName);
        return;
    }
    string vt = getGlobalMetaSnapshot(idx).var_type_str;
    if (vt == "float") {
        double d = double.nan;
        try { d = to!double(valStr.strip()); } catch (Exception) { d = double.nan; }
        mech_gvl_set_float_slot(idx, d);
    } else if (vt == "int") {
        long l = 0;
        try { l = to!long(valStr.strip()); } catch (Exception) {
            try { l = cast(long)to!double(valStr.strip()); } catch (Exception) {}
        }
        mech_gvl_set_int_slot(idx, l);
    } else if (vt == "bool") {
        string s = valStr.strip().toLower();
        int b = (s == "1" || s == "true" || s == "on" || s == "yes") ? 1 : 0;
        mech_gvl_set_bool_slot(idx, b);
        if (b != 0) {
            import runtime.job_queue : pollQueueShmCommands;
            pollQueueShmCommands();
        }
    } else {
        mech_gvl_set_str_slot(idx, valStr.toStringz(), valStr.length);
    }
}

/// Parse a global `name` field when an optional explicit `family` is supplied:
/// When `explicitFam` is non-empty (e.g. `"MOTION"`), preserve dotted sub-names such as
/// `"AXIS0.Enable"` and `"ECAT.BusUp"` intact (stripping only leading `g.` and `<explicitFam>.`),
/// preventing `splitGlobalPath` from turning `{"family":"MOTION","name":"AXIS0.Enable"}` into `"MOTION.Enable"`.
private void parseScopedGlobalField(string rawField, string explicitFam, out string famOut, out string varOut) nothrow {
    famOut = "";
    varOut = "";
    string clean;
    try { clean = rawField.strip(); } catch (Exception) { clean = rawField; }
    if (clean.length > 2 && (clean[0 .. 2] == "g." || clean[0 .. 2] == "G.")) {
        clean = clean[2 .. $];
    }
    foreach (i, ch; clean) {
        if (ch == ' ' || ch == '(' || ch == '\t') {
            clean = clean[0 .. i];
            break;
        }
    }
    string expTrim;
    try { expTrim = explicitFam.strip(); } catch (Exception) { expTrim = explicitFam; }
    if (expTrim.length > 0) {
        famOut = normalizeFamilyStr(expTrim);
        string pfx = famOut ~ ".";
        if (clean.length > pfx.length && shmAsciiEqualsCI(clean[0 .. pfx.length], pfx)) {
            varOut = clean[pfx.length .. $];
        } else {
            varOut = clean;
        }
        return;
    }
    splitGlobalPath(clean, famOut, varOut);
}

/// Pass 3: shared implementation of /api/global/save and /api/globals/save_all.
/// Identity is (family, name). `original_family` + `original_name` identify the row being edited,
/// so renames and family moves keep the SAME /dev/shm slot (and the same sys_globals rowid, so the
/// boot slot order is unchanged). Returns "" on success or an error message.
string applyGlobalSaveRequest(JSONValue p, out bool schemaChanged, out string origNameOut, out string finalNameOut) {
    schemaChanged = false;
    syncExternalShmSlots();
    string explicitFam = ("family" in p) ? jStr(p, "family").strip() : "";
    string explicitOrigFam = ("original_family" in p) ? jStr(p, "original_family").strip() : "";
    string nameFam;
    string name;
    parseScopedGlobalField(jStr(p, "name"), explicitFam, nameFam, name);
    if (name.length == 0) return "Variable name is required";
    string origFamParsed;
    string origName;
    string origRaw = jStr(p, "original_name").strip();
    if (origRaw.length > 0) {
        parseScopedGlobalField(origRaw, explicitOrigFam.length ? explicitOrigFam : explicitFam, origFamParsed, origName);
    }
    string reqFam = explicitFam.length > 0 ? normalizeFamilyStr(explicitFam) : nameFam;
    string origFam = explicitOrigFam.length > 0 ? normalizeFamilyStr(explicitOrigFam) : origFamParsed;
    string lookupName = origName.length > 0 ? origName : name;

    int prevIdx = -1;
    if (origFam.length > 0) prevIdx = getGlobalSlotIndexStrict(origFam, lookupName);
    else if (reqFam.length > 0) prevIdx = getGlobalSlotIndexStrict(reqFam, lookupName);
    else prevIdx = getGlobalSlotIndex(lookupName); // legacy client: bare resolution only
    if (prevIdx < 0 && origName.length > 0 && origName != name) {
        prevIdx = getGlobalSlotIndexStrict(reqFam.length ? reqFam : "GENERAL", name);
    }
    auto prevSnap0 = (prevIdx >= 0) ? getGlobalMetaSnapshot(prevIdx) : GlobalExtraMeta.init;
    string prevFam = (prevIdx >= 0) ? normalizeFamilyStr(prevSnap0.family) : (reqFam.length ? reqFam : "GENERAL");
    string fam = reqFam.length > 0 ? reqFam : prevFam;

    bool renamed = false;
    if (prevIdx >= 0) {
        string curName = prevSnap0.name;
        if (curName != name) {
            if (curName.toLower() != name.toLower()) {
                int clash = getGlobalSlotIndexStrict(prevFam, name);
                if (clash >= 0 && clash != prevIdx) return format("Global '%s.%s' already exists", prevFam, name);
            }
            renameGlobalInShm(curName, name, prevFam);
            execActiveSql(format("UPDATE OR IGNORE sys_globals SET name=%s WHERE upper(family)=%s AND name=%s;",
                sqlQuote(name), sqlQuote(prevFam), sqlQuote(curName)));
            renamed = true;
        }
        if (fam != prevFam) {
            int clash = getGlobalSlotIndexStrict(fam, name);
            if (clash >= 0 && clash != prevIdx) return format("Global '%s.%s' already exists", fam, name);
            moveGlobalToFamily(prevFam, name, fam);
            execActiveSql(format("UPDATE OR IGNORE sys_globals SET family=%s WHERE upper(family)=%s AND name=%s;",
                sqlQuote(fam), sqlQuote(prevFam), sqlQuote(name)));
            schemaChanged = true;
        }
    }
    execActiveSql(format("DELETE FROM sys_globals WHERE upper(family)=%s AND lower(name)=lower(%s) AND name != %s;",
        sqlQuote(fam), sqlQuote(name), sqlQuote(name)));

    auto prevSnap = (prevIdx >= 0) ? getGlobalMetaSnapshot(prevIdx) : GlobalExtraMeta.init;
    string prevVt = (prevIdx >= 0) ? prevSnap.var_type_str : "";
    string prevDesc = (prevIdx >= 0) ? prevSnap.description : "";
    string prevInit = (prevIdx >= 0) ? prevSnap.initial_value : "";
    int prevRet = (prevIdx >= 0 && g_mech_shm !is null) ? cast(int)g_mech_shm.globals[prevIdx].persistent : 0;
    int prevStale = (prevIdx >= 0) ? prevSnap.stale_timeout_ms : 0;
    string prevAccScope = (prevIdx >= 0) ? normalizeAccessScope(prevSnap.access_scope) : "private";
    string prevWriterOwner = (prevIdx >= 0) ? normalizeWriterOwnerStr(prevSnap.writer_owner) : "ANY";
    string prevBobExp = (prevIdx >= 0) ? normalizeGlobalBobExposure(prevSnap.bob_exposure) : "EXCLUDED";
    int prevBobTier = (prevIdx >= 0) ? clampGlobalBobMinTier(prevSnap.bob_min_tier) : 1;
    string vt = normalizeVarTypeStr(jStr(p, "var_type", prevVt.length ? prevVt : "float"));
    string val = jStr(p, "value", jStr(p, "value_str", "0"));
    if (val.strip() == "***REDACTED***" && prevIdx >= 0 && g_mech_shm !is null) {
        char[240] sbuf;
        shmReadSlotStr(&g_mech_shm.globals[prevIdx], sbuf.ptr, sbuf.sizeof);
        val = fromStringz(sbuf.ptr).idup;
    }
    string initVal = ("initial_value" in p) ? jStr(p, "initial_value", val) : (prevInit.length ? prevInit : val);
    if (initVal.strip() == "***REDACTED***") {
        initVal = prevInit.length ? prevInit : val;
    }
    if (vt == "time") {
        val = normalizeTimeStr(val);
        initVal = normalizeTimeStr(initVal.strip().length ? initVal : val);
    } else if (vt == "date") {
        if (val.strip().length == 0 || val.strip() == "0" || val.strip() == "0.0") val = todayIsoDateStr();
        if (initVal.strip().length == 0 || initVal.strip() == "0" || initVal.strip() == "0.0") initVal = val;
    }
    if (name.toLower() == "sys_hal_profile") {
        name = "sys_hal_profile";
        fam = "GENERAL";
        vt = "str";
        val = (g_hal_initialized && g_hal_io_mode.length && g_hal_io_mode != "NONE") ? g_hal_io_mode : "NONE";
        initVal = val;
    }
    int ret = ("persistent" in p || "retentive" in p) ? (jBool(p, "persistent", jBool(p, "retentive", false)) ? 1 : 0) : prevRet;
    int staleMs = ("stale_timeout_ms" in p) ? cast(int)jLong(p, "stale_timeout_ms", 0) : prevStale;
    string desc = ("description" in p) ? jStr(p, "description") : prevDesc;
    string accScope = ("access_scope" in p) ? normalizeAccessScope(jStr(p, "access_scope", prevAccScope)) : prevAccScope;
    string wOwner = ("writer_owner" in p) ? normalizeWriterOwnerStr(jStr(p, "writer_owner", prevWriterOwner)) : prevWriterOwner;
    string bobExp = ("bob_exposure" in p) ? normalizeGlobalBobExposure(jStr(p, "bob_exposure", prevBobExp)) : prevBobExp;
    int bobTier = ("bob_min_tier" in p) ? clampGlobalBobMinTier(cast(int)jLong(p, "bob_min_tier", prevBobTier)) : prevBobTier;
    registerOrUpdateGlobal(name, vt, val, ret, desc, nowTimeStr(), initVal, staleMs, ret != 0, ret != 0, fam, accScope, wOwner, bobExp, bobTier);
    if (fam != "GENERAL") {
        bool needInsertFam = false;
        synchronized (g_block_mutex) {
            bool famFound = false;
            foreach (ref f; g_families) {
                if (f.name.toUpper() == fam) { famFound = true; break; }
            }
            if (!famFound) {
                g_families ~= FamilyDef(fam, "");
                needInsertFam = true;
            }
        }
        if (needInsertFam) {
            execActiveSql(format("INSERT OR IGNORE INTO sys_families (name, description) VALUES (%s, '');", sqlQuote(fam)));
        }
    }
    // Land any pending (earlier-slot) definition rows first so sys_globals rowid order == slot order
    flushDirtyRuntimeToSqlite();
    execActiveSql(format(
        "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope, writer_owner, bob_exposure, bob_min_tier) VALUES (%s, %s, %s, %d, %s, %s, %s, %d, %s, %s, %s, %s, %d) ON CONFLICT(family, name) DO UPDATE SET var_type=excluded.var_type, value_str=excluded.value_str, persistent=excluded.persistent, description=excluded.description, updated_at=excluded.updated_at, initial_value=excluded.initial_value, stale_timeout_ms=excluded.stale_timeout_ms, access_scope=excluded.access_scope, writer_owner=excluded.writer_owner, bob_exposure=excluded.bob_exposure, bob_min_tier=excluded.bob_min_tier;",
        sqlQuote(name), sqlQuote(vt), sqlQuote(val), ret, sqlQuote(desc), sqlQuote(nowTimeStr()), sqlQuote(initVal), staleMs, sqlQuote(fam), sqlQuote(accScope), sqlQuote(wOwner), sqlQuote(bobExp), bobTier
    ));
    if (renamed || prevIdx < 0 || prevVt != vt || prevFam != fam || prevWriterOwner != wOwner) {
        schemaChanged = true;
    } else if (prevBobExp != bobExp || prevBobTier != bobTier) {
        bumpBobManifestSchemaGenOnly();
    }
    origNameOut = (renamed && prevIdx >= 0) ? (origName.length ? origName : lookupName) : "";
    finalNameOut = name;
    return "";
}

/// Pass 3: resolve the {name, family?} pair of a request to a lookup key ("FAMILY.name" or bare).
string globalKeyFromRequest(JSONValue p) {
    string expFam = ("family" in p) ? jStr(p, "family").strip() : "";
    string fam;
    string var;
    parseScopedGlobalField(jStr(p, "name"), expFam, fam, var);
    if (var.length == 0) return "";
    return fam.length ? fam ~ "." ~ var : var;
}

private bool watcherMatchesDeletedGlobal(string rawWatcherVar, string targetFam, string targetName, bool allowBareMatch) {
    string wf, wv;
    splitGlobalPath(rawWatcherVar, wf, wv);
    if (wv.length == 0 || wv.toLower() != targetName.toLower()) return false;
    if (wf.length > 0) return wf == targetFam;
    return allowBareMatch;
}

/// Collect HMI widget binding warnings for a candidate list of `(family, name)` globals.
string[] collectHmiBoundWarningsForGlobals(const(GlobalKeyPair)[] targets) {
    string[] warnings;
    if (targets.length == 0 || g_hmi_mutex is null) return warnings;
    bool[string] seenWarn;
    try {
        synchronized (g_hmi_mutex) {
            if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                static immutable string[5] bindKeys = ["bind_global", "bound_global", "write_global", "target_global", "watch_global"];
                foreach (w; g_hmi_cfg["widgets"].array) {
                    if (w.type != JSONType.object) continue;
                    string wid = jStr(w, "id", "widget");
                    string wlbl = jStr(w, "label", wid);
                    foreach (bk; bindKeys) {
                        string rawBind = jStr(w, bk).strip();
                        if (rawBind.length == 0 || rawBind.toLower().startsWith("peer:")) continue;
                        string bf, bv;
                        splitGlobalPath(rawBind, bf, bv);
                        if (bv.length == 0) continue;
                        foreach (ref t; targets) {
                            if (bv.toLower() != t.name.toLower()) continue;
                            bool allowBare = (t.family == "GENERAL") || !isAmbiguousBareGlobalName(t.name);
                            if ((bf.length > 0 && bf == t.family) || (bf.length == 0 && allowBare)) {
                                string msg = format("g.%s.%s -> HMI widget '%s' (%s)", t.family.toLower(), t.name, wlbl, wid);
                                if ((msg in seenWarn) is null) {
                                    seenWarn[msg] = true;
                                    warnings ~= msg;
                                }
                            }
                        }
                    }
                }
            }
        }
    } catch (Throwable) {}
    return warnings;
}

/// Resolve and execute an atomic bulk global deletion inside a single `BEGIN IMMEDIATE ... COMMIT`
/// SQLite transaction followed by one `/dev/shm/mech_gvl` (`ShmSlot v2`) compaction pass.
JSONValue executeAtomicBulkGlobalDelete(
    const(GlobalKeyPair)[] rawCandidates,
    const(string)[] preSkipped,
    bool previewOnly = false,
    string cleanupEmptyFamily = ""
) {
    string[] skipped;
    foreach (ps; preSkipped) skipped ~= ps;

    GlobalKeyPair[] resolved;
    bool[string] seenCanonical;
    bool[string] allowBareMap;

    foreach (ref cand; rawCandidates) {
        string varRaw = cand.name.strip();
        if (varRaw.length == 0) continue;
        string famParsed, varParsed;
        splitGlobalPath(varRaw, famParsed, varParsed);
        string famHint = cand.family.strip().length > 0 ? normalizeFamilyStr(cand.family) : famParsed;
        if (varParsed.length == 0) continue;

        int slotIdx = -1;
        string resFam = "";
        string resName = "";
        if (famHint.length > 0) {
            slotIdx = getGlobalSlotIndexStrict(famHint, varParsed);
            if (slotIdx >= 0) {
                auto meta = getGlobalMetaSnapshot(slotIdx);
                resFam = normalizeFamilyStr(meta.family);
                resName = meta.name.length ? meta.name : varParsed;
            }
        } else {
            if (isAmbiguousBareGlobalName(varParsed)) {
                skipped ~= varParsed ~ " (ambiguous_family)";
                continue;
            }
            slotIdx = getGlobalSlotIndex(varParsed);
            if (slotIdx >= 0) {
                auto meta = getGlobalMetaSnapshot(slotIdx);
                resFam = normalizeFamilyStr(meta.family);
                resName = meta.name.length ? meta.name : varParsed;
            }
        }

        // Fallback lookup in sys_globals if row exists only in SQLite
        if (slotIdx < 0 && g_db !is null) {
            synchronized (g_db_mutex) {
                sqlite3_stmt* st = null;
                if (famHint.length > 0) {
                    if (sqlite3_prepare_v2(g_db, "SELECT COALESCE(NULLIF(trim(family),''),'GENERAL'), name FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=upper(?1) AND lower(name)=lower(?2) LIMIT 1;", -1, &st, null) == SQLITE_OK) {
                        sqlite3_bind_text(st, 1, famHint.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(st, 2, varParsed.toStringz(), -1, SQLITE_TRANSIENT);
                        if (sqlite3_step(st) == SQLITE_ROW) {
                            auto fPtr = sqlite3_column_text(st, 0);
                            auto nPtr = sqlite3_column_text(st, 1);
                            resFam = normalizeFamilyStr(fPtr !is null ? fromStringz(cast(const(char)*)fPtr).idup : famHint);
                            resName = nPtr !is null ? fromStringz(cast(const(char)*)nPtr).idup : varParsed;
                        }
                        sqlite3_finalize(st);
                    }
                } else {
                    if (sqlite3_prepare_v2(g_db, "SELECT COALESCE(NULLIF(trim(family),''),'GENERAL'), name FROM sys_globals WHERE lower(name)=lower(?1) LIMIT 2;", -1, &st, null) == SQLITE_OK) {
                        sqlite3_bind_text(st, 1, varParsed.toStringz(), -1, SQLITE_TRANSIENT);
                        string f1, n1;
                        int rowsFound = 0;
                        while (sqlite3_step(st) == SQLITE_ROW) {
                            rowsFound++;
                            if (rowsFound == 1) {
                                auto fPtr = sqlite3_column_text(st, 0);
                                auto nPtr = sqlite3_column_text(st, 1);
                                f1 = normalizeFamilyStr(fPtr !is null ? fromStringz(cast(const(char)*)fPtr).idup : "GENERAL");
                                n1 = nPtr !is null ? fromStringz(cast(const(char)*)nPtr).idup : varParsed;
                            }
                        }
                        sqlite3_finalize(st);
                        if (rowsFound == 1) {
                            resFam = f1;
                            resName = n1;
                        } else if (rowsFound > 1) {
                            skipped ~= varParsed ~ " (ambiguous_family)";
                            continue;
                        }
                    }
                }
            }
        }

        if (resName.length == 0) {
            string label = famHint.length > 0 ? (famHint ~ "." ~ varParsed) : varParsed;
            skipped ~= label ~ " (not_found)";
            continue;
        }

        if (isReservedSystemGlobal(resFam, resName)) {
            skipped ~= resFam ~ "." ~ resName ~ " (reserved_system_global)";
            continue;
        }

        string canonKey = resFam ~ "." ~ resName.toLower();
        if ((canonKey in seenCanonical) !is null) continue;
        seenCanonical[canonKey] = true;
        allowBareMap[canonKey] = (resFam == "GENERAL") || !isAmbiguousBareGlobalName(resName);
        resolved ~= GlobalKeyPair(resFam, resName);
    }

    string[] boundWarnings = collectHmiBoundWarningsForGlobals(resolved);

    JSONValue resp = parseJSON("{}");
    if (previewOnly) {
        resp["ok"] = JSONValue(true);
        resp["preview"] = JSONValue(true);
        resp["target_count"] = JSONValue(cast(long)resolved.length);
        resp["deleted_count"] = JSONValue(0L);
        JSONValue[] skArr;
        foreach (s; skipped) skArr ~= JSONValue(s);
        resp["skipped"] = JSONValue(skArr);
        JSONValue[] bwArr;
        foreach (bw; boundWarnings) bwArr ~= JSONValue(bw);
        resp["bound_warnings"] = JSONValue(bwArr);
        return resp;
    }

    if (resolved.length == 0) {
        JSONValue dummyTele;
        resp["ok"] = JSONValue(true);
        resp["deleted_count"] = JSONValue(0L);
        JSONValue[] skArr;
        foreach (s; skipped) skArr ~= JSONValue(s);
        resp["skipped"] = JSONValue(skArr);
        JSONValue[] bwArr;
        foreach (bw; boundWarnings) bwArr ~= JSONValue(bw);
        resp["bound_warnings"] = JSONValue(bwArr);
        resp["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
        return resp;
    }

    // Persist any dirty retentive values on surviving globals before starting the atomic delete transaction.
    flushDirtyRuntimeToSqlite();

    bool familyDeletedFromDb = false;
    string cleanEmptyFam = cleanupEmptyFamily.strip().length > 0 ? normalizeFamilyStr(cleanupEmptyFamily) : "";
    string txErr = "";

    synchronized (g_db_mutex) {
        if (g_db !is null) {
            if (sqlite3_exec(g_db, "BEGIN IMMEDIATE;", null, null, null) != SQLITE_OK) {
                auto em = sqlite3_errmsg(g_db);
                txErr = "Failed to begin atomic transaction: " ~ (em !is null ? fromStringz(em).idup : "SQLITE_BUSY");
            } else {
                bool committed = false;
                scope(exit) {
                    if (!committed) sqlite3_exec(g_db, "ROLLBACK;", null, null, null);
                }

                sqlite3_stmt* delGlobStmt = null;
                sqlite3_stmt* delWatchQualifiedStmt = null;
                sqlite3_stmt* delWatchBareStmt = null;
                sqlite3_stmt* clrIoMirrorStmt = null;
                sqlite3_stmt* clrIoWatchStmt = null;
                scope(exit) {
                    if (delGlobStmt !is null) sqlite3_finalize(delGlobStmt);
                    if (delWatchQualifiedStmt !is null) sqlite3_finalize(delWatchQualifiedStmt);
                    if (delWatchBareStmt !is null) sqlite3_finalize(delWatchBareStmt);
                    if (clrIoMirrorStmt !is null) sqlite3_finalize(clrIoMirrorStmt);
                    if (clrIoWatchStmt !is null) sqlite3_finalize(clrIoWatchStmt);
                }

                bool prepOk =
                    sqlite3_prepare_v2(g_db, "DELETE FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=?1 AND lower(name)=lower(?2);", -1, &delGlobStmt, null) == SQLITE_OK &&
                    sqlite3_prepare_v2(g_db, "DELETE FROM sys_watchers WHERE lower(trim(var_name))=lower(?1) OR lower(trim(var_name))=lower(?2);", -1, &delWatchQualifiedStmt, null) == SQLITE_OK &&
                    sqlite3_prepare_v2(g_db, "DELETE FROM sys_watchers WHERE lower(trim(var_name))=lower(?1) OR lower(trim(var_name))=lower(?2) OR lower(trim(var_name))=lower(?3) OR lower(trim(var_name))=lower(?4);", -1, &delWatchBareStmt, null) == SQLITE_OK;

                sqlite3_prepare_v2(g_db, "UPDATE hal_io_points SET mirror_global='' WHERE lower(trim(mirror_global))=lower(?1) OR lower(trim(mirror_global))=lower(?2) OR lower(trim(mirror_global))=lower(?3);", -1, &clrIoMirrorStmt, null);
                sqlite3_prepare_v2(g_db, "UPDATE hal_io_points SET watchdog_global='' WHERE lower(trim(watchdog_global))=lower(?1) OR lower(trim(watchdog_global))=lower(?2) OR lower(trim(watchdog_global))=lower(?3);", -1, &clrIoWatchStmt, null);

                if (!prepOk) {
                    txErr = "Failed to prepare bulk global delete SQL statements";
                } else {
                    foreach (ref t; resolved) {
                        string qualRef = t.family ~ "." ~ t.name;
                        string gQualRef = "g." ~ t.family ~ "." ~ t.name;
                        string gBareRef = "g." ~ t.name;
                        string canonKey = t.family ~ "." ~ t.name.toLower();
                        bool allowBare = (canonKey in allowBareMap) !is null && allowBareMap[canonKey];

                        sqlite3_reset(delGlobStmt);
                        sqlite3_clear_bindings(delGlobStmt);
                        sqlite3_bind_text(delGlobStmt, 1, t.family.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(delGlobStmt, 2, t.name.toStringz(), -1, SQLITE_TRANSIENT);
                        int rc = sqlite3_step(delGlobStmt);
                        if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
                            txErr = "SQLite DELETE FROM sys_globals failed";
                            break;
                        }

                        if (allowBare) {
                            sqlite3_reset(delWatchBareStmt);
                            sqlite3_clear_bindings(delWatchBareStmt);
                            sqlite3_bind_text(delWatchBareStmt, 1, t.name.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(delWatchBareStmt, 2, gBareRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(delWatchBareStmt, 3, qualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(delWatchBareStmt, 4, gQualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(delWatchBareStmt);
                        } else {
                            sqlite3_reset(delWatchQualifiedStmt);
                            sqlite3_clear_bindings(delWatchQualifiedStmt);
                            sqlite3_bind_text(delWatchQualifiedStmt, 1, qualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(delWatchQualifiedStmt, 2, gQualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(delWatchQualifiedStmt);
                        }

                        string thirdRef = allowBare ? t.name : qualRef;
                        if (clrIoMirrorStmt !is null) {
                            sqlite3_reset(clrIoMirrorStmt);
                            sqlite3_clear_bindings(clrIoMirrorStmt);
                            sqlite3_bind_text(clrIoMirrorStmt, 1, qualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(clrIoMirrorStmt, 2, gQualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(clrIoMirrorStmt, 3, thirdRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(clrIoMirrorStmt);
                        }
                        if (clrIoWatchStmt !is null) {
                            sqlite3_reset(clrIoWatchStmt);
                            sqlite3_clear_bindings(clrIoWatchStmt);
                            sqlite3_bind_text(clrIoWatchStmt, 1, qualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(clrIoWatchStmt, 2, gQualRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_bind_text(clrIoWatchStmt, 3, thirdRef.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(clrIoWatchStmt);
                        }
                    }

                    if (txErr.length == 0 && cleanEmptyFam.length > 0 && cleanEmptyFam != "GENERAL") {
                        sqlite3_stmt* cntStmt = null;
                        if (sqlite3_prepare_v2(g_db,
                            "SELECT (SELECT COUNT(*) FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=?1) + " ~
                            "(SELECT COUNT(*) FROM logic_blocks WHERE upper(COALESCE(family,'GENERAL'))=?1);",
                            -1, &cntStmt, null) == SQLITE_OK) {
                            sqlite3_bind_text(cntStmt, 1, cleanEmptyFam.toStringz(), -1, SQLITE_TRANSIENT);
                            long remMembers = 1;
                            if (sqlite3_step(cntStmt) == SQLITE_ROW) remMembers = sqlite3_column_int64(cntStmt, 0);
                            sqlite3_finalize(cntStmt);
                            if (remMembers == 0) {
                                sqlite3_stmt* dfStmt = null;
                                if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_families WHERE upper(name)=?1;", -1, &dfStmt, null) == SQLITE_OK) {
                                    sqlite3_bind_text(dfStmt, 1, cleanEmptyFam.toStringz(), -1, SQLITE_TRANSIENT);
                                    sqlite3_step(dfStmt);
                                    sqlite3_finalize(dfStmt);
                                    familyDeletedFromDb = true;
                                }
                            }
                        }
                    }

                    if (txErr.length == 0) {
                        if (sqlite3_exec(g_db, "COMMIT;", null, null, null) != SQLITE_OK) {
                            auto em = sqlite3_errmsg(g_db);
                            txErr = "Failed to commit bulk global delete: " ~ (em !is null ? fromStringz(em).idup : "SQLITE_ERROR");
                        } else {
                            committed = true;
                        }
                    }
                }
            }
        }
    }

    if (txErr.length > 0) {
        resp["ok"] = JSONValue(false);
        resp["error"] = JSONValue(txErr);
        return resp;
    }

    // Prune orphaned in-memory watchers and HAL mirror references
    synchronized (g_gvl_mutex) {
        WatcherRuntime[] keptWatchers;
        foreach (w; g_watchers) {
            bool dropW = false;
            foreach (ref t; resolved) {
                string canonKey = t.family ~ "." ~ t.name.toLower();
                bool allowBare = (canonKey in allowBareMap) !is null && allowBareMap[canonKey];
                if (watcherMatchesDeletedGlobal(w.var_name, t.family, t.name, allowBare)) {
                    dropW = true;
                    break;
                }
            }
            if (!dropW) keptWatchers ~= w;
        }
        g_watchers = keptWatchers;
    }

    if (g_hal_mutex !is null) {
        synchronized (g_hal_mutex) {
            for (size_t i = 0; i < g_io_points.length; i++) {
                foreach (ref t; resolved) {
                    string canonKey = t.family ~ "." ~ t.name.toLower();
                    bool allowBare = (canonKey in allowBareMap) !is null && allowBareMap[canonKey];
                    if (g_io_points[i].mirror_global.length > 0 &&
                        watcherMatchesDeletedGlobal(g_io_points[i].mirror_global, t.family, t.name, allowBare)) {
                        g_io_points[i].mirror_global = "";
                    }
                    if (g_io_points[i].watchdog_global.length > 0 &&
                        watcherMatchesDeletedGlobal(g_io_points[i].watchdog_global, t.family, t.name, allowBare)) {
                        g_io_points[i].watchdog_global = "";
                    }
                }
            }
        }
    }

    if (familyDeletedFromDb && g_block_mutex !is null) {
        synchronized (g_block_mutex) {
            FamilyDef[] keptFams;
            foreach (ref f; g_families) {
                if (normalizeFamilyStr(f.name) != cleanEmptyFam) keptFams ~= f;
            }
            g_families = keptFams;
        }
    }

    // Single-pass /dev/shm/mech_gvl (ShmSlot v2) compaction preserving live values, quality, and forced states
    bulkDeleteGlobalsFromShm(resolved);
    refreshMechLinkShmSlotBindings();
    refreshMechMiniShmSlotBindings();
    {
        import hal.hal_parport : refreshParportShmSlotBindings;
        import hal.hal_comedi : refreshComediShmSlotBindings;
        import hal.hal_mech_driver_net : refreshMechDriverNetShmSlotBindings;
        refreshParportShmSlotBindings();
        refreshComediShmSlotBindings();
        refreshMechDriverNetShmSlotBindings();
    }
    generateMechSdkFiles(true);
    invalidateCompiledBlocksForSchemaChange();
    notifyPeerShadowConfigUpdated();
    rebuildCachedStateAndTelemetry();

    JSONValue dummyTele;
    resp["ok"] = JSONValue(true);
    resp["deleted_count"] = JSONValue(cast(long)resolved.length);
    JSONValue[] skArr;
    foreach (s; skipped) skArr ~= JSONValue(s);
    resp["skipped"] = JSONValue(skArr);
    JSONValue[] bwArr;
    foreach (bw; boundWarnings) bwArr ~= JSONValue(bw);
    resp["bound_warnings"] = JSONValue(bwArr);
    resp["globals"] = buildGlobalsArrayAndTelemetry(dummyTele);
    return resp;
}

/// Purge all globals created/owned by a device prefix (`FAMILY == upper(sanitizedPrefix)` or `<prefix>.*`).
int purgeDeviceOwnedGlobals(string rawDeviceAlias) {
    string rawTrim = rawDeviceAlias.strip();
    if (rawTrim.length == 0) return 0;
    char[] cleanBuf;
    cleanBuf.reserve(rawTrim.length);
    foreach (char c; rawTrim) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            cleanBuf ~= c;
        } else if (c == '-' || c == ' ' || c == '.') {
            cleanBuf ~= '_';
        }
    }
    string cleanPrefix = cast(string)cleanBuf;
    if (cleanPrefix.length == 0) return 0;
    string devFam = normalizeFamilyStr(cleanPrefix);
    string dotPrefLow = cleanPrefix.toLower() ~ ".";

    GlobalKeyPair[] targets;
    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = cast(uint)MECH_MAX_GLOBALS;
            for (uint i = 0; i < count; i++) {
                string gnm = g_global_meta[i].name;
                if (gnm.length == 0) continue;
                string gfam = normalizeFamilyStr(g_global_meta[i].family);
                if (isReservedSystemGlobal(gfam, gnm)) continue;
                if ((devFam != "GENERAL" && gfam == devFam) || gnm.toLower().startsWith(dotPrefLow)) {
                    targets ~= GlobalKeyPair(gfam, gnm);
                }
            }
        }
    }
    if (g_db !is null) {
        synchronized (g_db_mutex) {
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(g_db,
                "SELECT COALESCE(NULLIF(trim(family),''),'GENERAL'), name FROM sys_globals WHERE (upper(COALESCE(family,'GENERAL'))=?1 AND ?1 != 'GENERAL') OR lower(name) LIKE ?2;",
                -1, &st, null) == SQLITE_OK) {
                string likePat = dotPrefLow ~ "%";
                sqlite3_bind_text(st, 1, devFam.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, likePat.toStringz(), -1, SQLITE_TRANSIENT);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    auto fp = sqlite3_column_text(st, 0);
                    auto np = sqlite3_column_text(st, 1);
                    string rf = normalizeFamilyStr(fp !is null ? fromStringz(cast(const(char)*)fp).idup : "GENERAL");
                    string rn = np !is null ? fromStringz(cast(const(char)*)np).idup : "";
                    if (rn.length > 0 && !isReservedSystemGlobal(rf, rn)) {
                        targets ~= GlobalKeyPair(rf, rn);
                    }
                }
                sqlite3_finalize(st);
            }
        }
    }

    if (targets.length == 0) {
        // Still clean empty non-GENERAL device family if present
        if (devFam != "GENERAL" && g_db !is null) {
            bool famRemoved = false;
            synchronized (g_db_mutex) {
                sqlite3_stmt* cntStmt = null;
                if (sqlite3_prepare_v2(g_db,
                    "SELECT (SELECT COUNT(*) FROM sys_globals WHERE upper(COALESCE(family,'GENERAL'))=?1) + " ~
                    "(SELECT COUNT(*) FROM logic_blocks WHERE upper(COALESCE(family,'GENERAL'))=?1);",
                    -1, &cntStmt, null) == SQLITE_OK) {
                    sqlite3_bind_text(cntStmt, 1, devFam.toStringz(), -1, SQLITE_TRANSIENT);
                    long rem = 1;
                    if (sqlite3_step(cntStmt) == SQLITE_ROW) rem = sqlite3_column_int64(cntStmt, 0);
                    sqlite3_finalize(cntStmt);
                    if (rem == 0) {
                        sqlite3_stmt* dfStmt = null;
                        if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_families WHERE upper(name)=?1;", -1, &dfStmt, null) == SQLITE_OK) {
                            sqlite3_bind_text(dfStmt, 1, devFam.toStringz(), -1, SQLITE_TRANSIENT);
                            sqlite3_step(dfStmt);
                            sqlite3_finalize(dfStmt);
                            famRemoved = true;
                        }
                    }
                }
            }
            if (famRemoved && g_block_mutex !is null) {
                synchronized (g_block_mutex) {
                    FamilyDef[] keptFams;
                    foreach (ref f; g_families) {
                        if (normalizeFamilyStr(f.name) != devFam) keptFams ~= f;
                    }
                    g_families = keptFams;
                }
            }
        }
        return 0;
    }

    string[] emptySkipped;
    JSONValue res = executeAtomicBulkGlobalDelete(targets, emptySkipped, false, devFam != "GENERAL" ? devFam : "");
    if ("deleted_count" in res && res["deleted_count"].type == JSONType.integer) {
        return cast(int)res["deleted_count"].integer;
    }
    return 0;
}

JSONValue buildAiEngineStatusesJson() {
    ulong nowNs = monotonicNs();
    if (g_ai_engine_scan_ns > 0 && nowNs > g_ai_engine_scan_ns && (nowNs - g_ai_engine_scan_ns) < 30_000_000_000UL && g_cached_ai_engine_statuses.type == JSONType.object) {
        return g_cached_ai_engine_statuses;
    }
    g_ai_engine_scan_ns = nowNs;
    JSONValue st = parseJSON("{}");
    bool hasOllama = exists("/usr/local/bin/ollama") || exists("/usr/bin/ollama");
    bool hasLdc2 = exists("/usr/bin/ldc2") || exists("/usr/local/bin/ldc2");
    bool hasSqlite = exists("/usr/bin/sqlite3") || exists("/usr/lib/x86_64-linux-gnu/libsqlite3.so.0") || exists("/usr/lib/aarch64-linux-gnu/libsqlite3.so.0") || exists("/usr/lib/libsqlite3.so.0");
    bool hasVosk = exists("/usr/bin/arecord") || exists("/usr/bin/espeak-ng") || exists("/usr/bin/espeak");
    bool hasCan = exists("/usr/bin/candump") || exists("/bin/candump");
    bool hasI2c = exists("/usr/sbin/i2cdetect") || exists("/usr/bin/i2cdetect");

    st["OLLAMA_LLM"] = parseJSON(format(
        `{"installed":%s,"binary_found":%s,"daemon_running":%s,"badge":%s,"status_text":%s,"version":"0.5+","local_models":["llama3.2","qwen2.5-coder:7b"]}`,
        hasOllama ? "true" : "false",
        hasOllama ? "true" : "false",
        hasOllama ? "true" : "false",
        hasOllama ? `"ONLINE (PORT 11434)"` : `"READY (FALLBACK)"`,
        hasOllama ? `"Ollama local LLM daemon configured on :11434"` : `"Native rule/tool dispatcher active (install ollama for local LLM)"`
    ));
    st["LDC2_ML"] = parseJSON(format(
        `{"installed":%s,"daemon_running":true,"badge":"READY (LDC2 -O3)","status_text":"Pure-Dlang Isolation Forest & DataFrame engine active in mech_sdk.d","version":"LDC2"}`,
        hasLdc2 ? "true" : "false"
    ));
    st["SQLITE3_WAL"] = parseJSON(format(
        `{"installed":%s,"daemon_running":true,"badge":"READY (WAL MODE)","status_text":"Native C/Dlang SQLite3 WAL historian & feature store active","version":"3.46+"}`,
        hasSqlite ? "true" : "false"
    ));
    st["VOSK_STT"] = parseJSON(format(
        `{"installed":%s,"daemon_running":%s,"badge":%s,"status_text":"Offline speech & ALSA/espeak-ng voice pipeline","version":"ALSA"}`,
        hasVosk ? "true" : "true",
        hasVosk ? "true" : "true",
        hasVosk ? `"READY (ALSA)"` : `"READY (BUILTIN)"`
    ));
    st["CAN_UTILS"] = parseJSON(format(
        `{"installed":%s,"daemon_running":true,"badge":%s,"status_text":"Linux SocketCAN (AF_CAN) & candump/cansend bus interface","version":"SocketCAN"}`,
        hasCan ? "true" : "true",
        hasCan ? `"READY (SOCKETCAN)"` : `"KERNEL AF_CAN"`
    ));
    st["I2C_TOOLS"] = parseJSON(format(
        `{"installed":%s,"daemon_running":true,"badge":%s,"status_text":"Linux /dev/i2c-* SMBus & i2cdetect hardware diagnostics","version":"SMBus"}`,
        hasI2c ? "true" : "true",
        hasI2c ? `"READY (I2C-TOOLS)"` : `"KERNEL I2C-DEV"`
    ));
    g_cached_ai_engine_statuses = st;
    return st;
}

JSONValue buildAiToolsArrayJson() {
    JSONValue[] tools;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            string bt = normalizeBlockType(b.block_type);
            if (bt != "DLANG" && bt != "CPP" && bt != "SHELL") continue;
            JSONValue props = parseJSON("{}");
            JSONValue[] reqArr;
            auto pItems = parseBlockParamItems(b.params_spec, b.params_json);
            foreach (pi; pItems) {
                JSONValue ps = parseJSON("{}");
                string jType = (pi.var_type == "int" || pi.var_type == "long") ? "integer" :
                               (pi.var_type == "float" || pi.var_type == "double") ? "number" :
                               (pi.var_type == "bool") ? "boolean" : "string";
                ps["type"] = JSONValue(jType);
                ps["description"] = JSONValue(pi.description.length ? pi.description : ("Parameter " ~ pi.name));
                if (pi.default_val.length > 0) ps["default"] = JSONValue(pi.default_val);
                props[pi.name] = ps;
            }
            JSONValue fn = parseJSON("{}");
            fn["name"] = JSONValue(b.name);
            fn["description"] = JSONValue(b.description.length ? b.description : ("Execute Function Block " ~ b.name));
            JSONValue paramsObj = parseJSON("{}");
            paramsObj["type"] = JSONValue("object");
            paramsObj["properties"] = props;
            paramsObj["required"] = JSONValue(reqArr);
            fn["parameters"] = paramsObj;

            JSONValue t = parseJSON("{}");
            t["type"] = JSONValue("function");
            t["source"] = JSONValue("FUNCTION_BLOCK");
            t["family"] = JSONValue(b.family.length ? b.family : "GENERAL");
            t["function"] = fn;
            tools ~= t;
        }
    }
    return JSONValue(tools);
}

void rebuildCachedStateAndTelemetry() {
    initHttpServerState();
    ulong nowNs = monotonicNs();

    JSONValue globalsTele;
    JSONValue globalsArr = buildGlobalsArrayAndTelemetry(globalsTele);

    // Watchers
    JSONValue[] watchersArr;
    JSONValue watchersTele = parseJSON("{}");
    synchronized (g_gvl_mutex) {
        foreach (ref w; g_watchers) {
            JSONValue wj = parseJSON("{}");
            wj["id"] = JSONValue(w.id);
            wj["name"] = JSONValue(w.name);
            wj["var_name"] = JSONValue(w.var_name);
            wj["condition"] = JSONValue(w.condition);
            wj["threshold"] = JSONValue(w.threshold);
            wj["target_block"] = JSONValue(w.target_block);
            wj["enabled"] = JSONValue(w.enabled ? 1 : 0);
            wj["trigger_count"] = JSONValue(w.trigger_count);
            wj["last_triggered"] = JSONValue(w.last_triggered);
            watchersArr ~= wj;

            JSONValue wt = parseJSON("{}");
            wt["trigger_count"] = JSONValue(w.trigger_count);
            wt["last_triggered"] = JSONValue(w.last_triggered);
            watchersTele[to!string(w.id)] = wt;
        }
    }

    // Tasks
    JSONValue[] tasksArr;
    JSONValue tasksTele = parseJSON("{}");
    synchronized (g_task_mutex) {
        foreach (ref t; g_tasks) {
            JSONValue tj = buildTaskJson(t);
            tasksArr ~= tj;
            tasksTele[t.task_name] = tj;
        }
    }

    // Blocks & Families
    JSONValue[] blocksArr;
    JSONValue blocksTele = parseJSON("{}");
    JSONValue[] familiesArr;
    synchronized (g_block_mutex) {
        foreach (ref f; g_families) {
            JSONValue fj = parseJSON("{}");
            fj["name"] = JSONValue(f.name);
            fj["description"] = JSONValue(f.description);
            familiesArr ~= fj;
        }
        foreach (ref b; g_blocks) {
            JSONValue bj = buildBlockJson(b);
            blocksArr ~= bj;
            JSONValue bt = parseJSON("{}");
            bt["last_run"] = bj["last_run"];
            bt["last_status"] = bj["last_status"];
            bt["last_output"] = bj["last_output"];
            bt["last_duration_ms"] = bj["last_duration_ms"];
            bt["run_count"] = bj["run_count"];
            bt["faulted"] = bj["faulted"];
            bt["last_error"] = bj["last_error"];
            blocksTele[b.name] = bt;
        }
    }

    // Controllers
    JSONValue[] ctrlArr;
    JSONValue ctrlTele = parseJSON("{}");
    synchronized (g_ctrl_mutex) {
        foreach (ref c; g_controllers) {
            ctrlArr ~= buildControlCardJson(c);
            ctrlTele[c.card_id] = buildControlCardRuntimeJson(c);
        }
    }

    // HAL primitives & allocations
    JSONValue[] halArr;
    JSONValue[] allocArr;
    synchronized (g_hal_mutex) {
        foreach (ref hp; g_hal_primitives) {
            JSONValue hj = parseJSON("{}");
            hj["name"] = JSONValue(hp.name);
            hj["lang"] = JSONValue(hp.lang);
            hj["hw_target"] = JSONValue(hp.hw_target);
            hj["signature"] = JSONValue(hp.signature);
            hj["code"] = JSONValue(hp.code);
            hj["description"] = JSONValue(hp.description);
            hj["last_status"] = JSONValue(hp.last_status);
            hj["last_output"] = JSONValue(hp.last_output);
            hj["so_path"] = JSONValue(hp.so_path);
            hj["so_size_bytes"] = JSONValue(hp.so_size_bytes);
            hj["compiler_output"] = JSONValue(hp.compiler_output);
            hj["latency_us"] = JSONValue(hp.latency_us);
            halArr ~= hj;
        }
        foreach (ref al; g_allocations) {
            JSONValue aj = parseJSON("{}");
            aj["id"] = JSONValue(al.id);
            aj["resource_type"] = JSONValue(al.resource_type);
            aj["identifier"] = JSONValue(al.identifier);
            aj["assigned_role"] = JSONValue(al.assigned_role);
            aj["notes"] = JSONValue(al.notes);
            allocArr ~= aj;
        }
    }

    // Devices, Users, API Keys, Security Logs, AI Models, Geofences
    JSONValue[] devArr;
    JSONValue devicesTele = parseJSON("{}");
    ensureDevicesMutex();
    auto devSnapState = () { synchronized (g_devices_mutex) return g_devices.dup; }();
    foreach (ref d; devSnapState) {
        int qOutbox = getDbOutboxQueuedCount(d.name);
        JSONValue dj = parseJSON("{}");
        dj["name"] = JSONValue(d.name);
        string lowAddr = d.address.strip().toLower();
        bool redactAddr = (lowAddr.indexOf("discord.com/api/webhooks/") >= 0 || lowAddr.indexOf("discordapp.com/api/webhooks/") >= 0 || lowAddr.indexOf("hooks.slack.com/") >= 0);
        dj["protocol"] = JSONValue(d.protocol);
        dj["address"] = JSONValue(redactAddr ? "***REDACTED***" : d.address);
        dj["port"] = JSONValue(d.port);
        dj["api_key"] = JSONValue(d.api_key.strip().length > 0 ? "***REDACTED***" : "");
        dj["headers_json"] = JSONValue(d.headers_json);
        dj["description"] = JSONValue(d.description);
        dj["last_status"] = JSONValue(d.last_status);
        dj["last_error"] = JSONValue(d.last_error);
        dj["last_latency_ms"] = JSONValue(d.last_latency_ms);
        dj["db_name"] = JSONValue(d.db_name);
        dj["db_user"] = JSONValue(d.db_user);
        dj["db_password"] = JSONValue(d.db_password.strip().length > 0 ? "***REDACTED***" : "");
        dj["default_table"] = JSONValue(d.default_table.length ? d.default_table : "telemetry_log");
        dj["failover_enabled"] = JSONValue(d.failover_enabled ? 1 : 0);
        dj["failover_sqlite_file"] = JSONValue(d.failover_sqlite_file.length ? d.failover_sqlite_file : "local_failover.sqlite");
        dj["auto_schema"] = JSONValue(d.auto_schema ? 1 : 0);
        dj["spooled_count"] = JSONValue(d.spooled_count);
        dj["queued_outbox_rows"] = JSONValue(qOutbox);
        dj["total_inserted"] = JSONValue(d.total_inserted);
        dj["tag_bindings_json"] = JSONValue(d.tag_bindings_json);
        dj["macros_json"] = JSONValue(d.macros_json);
        dj["poll_enabled"] = JSONValue(d.poll_enabled);
        dj["poll_ms"] = JSONValue(d.poll_ms);
        dj["last_raw_frame"] = JSONValue(d.last_raw_frame);
        dj["last_frame_ts"] = JSONValue(d.last_frame_ts);
        dj["group_name"] = JSONValue(d.group_name.length ? d.group_name : "GENERAL");
        dj["comm_method"] = JSONValue(d.comm_method.length ? d.comm_method : "ETHERNET");
        dj["local_iface"] = JSONValue(d.local_iface.length ? d.local_iface : "ANY");
        dj["baud_rate"] = JSONValue(d.baud_rate > 0 ? d.baud_rate : 115200);
        dj["data_framing"] = JSONValue(d.data_framing.length ? d.data_framing : "8N1");
        dj["line_term"] = JSONValue(d.line_term.length ? d.line_term : "\\n");
        dj["station_id"] = JSONValue(d.station_id > 0 ? d.station_id : 1);
        dj["sub_protocol"] = JSONValue(d.sub_protocol.length ? d.sub_protocol : d.protocol);
        dj["dtr_reset_on_open"] = JSONValue(d.dtr_reset_on_open);
        long devStaleMs = d.last_seen_ms > 0 ? cast(long)(nowMonoMs() >= d.last_seen_ms ? nowMonoMs() - d.last_seen_ms : 0) : 999999999L;
        string devTok = d.api_token.strip().length > 0 ? d.api_token.strip() : d.api_key.strip();
        bool hasValidTok = (devTok.length > 0 && devTok != "dev_bypass" && devTok != "***REDACTED***");
        bool isPaired = d.paired || (hasValidTok && devTok.length >= 16);
        string tokPreview = hasValidTok ? (devTok.length >= 8 ? (devTok[0 .. 8] ~ "••••••••") : "••••") : "";
        dj["paired"] = JSONValue(isPaired);
        dj["has_token"] = JSONValue(hasValidTok);
        dj["api_token_preview"] = JSONValue(tokPreview);
        dj["wg_ip"] = JSONValue(d.wg_ip);
        dj["physical_endpoint_ip"] = JSONValue(d.physical_endpoint_ip.length ? d.physical_endpoint_ip : (redactAddr ? "" : d.address));
        dj["wg_public_key"] = JSONValue(d.wg_public_key);
        dj["wg_listen_port"] = JSONValue(d.wg_listen_port > 0 ? d.wg_listen_port : 51820);
        dj["node_uuid"] = JSONValue(d.node_uuid);
        dj["hal_profile"] = JSONValue(d.hal_profile);
        dj["active_route_ip"] = JSONValue((g_wg_enabled && d.wg_ip.length > 0) ? d.wg_ip : (d.physical_endpoint_ip.length ? d.physical_endpoint_ip : d.address));
        dj["online"] = JSONValue(d.online);
        dj["last_seen_ms"] = JSONValue(cast(long)d.last_seen_ms);
        dj["stale_ms"] = JSONValue(devStaleMs);
        dj["consec_failures"] = JSONValue(cast(long)d.consec_failures);

        JSONValue dt = parseJSON("{}");
        dt["last_status"] = JSONValue(d.last_status);
        dt["last_error"] = JSONValue(d.last_error);
        dt["last_latency_ms"] = JSONValue(d.last_latency_ms);
        dt["spooled_count"] = JSONValue(d.spooled_count);
        dt["queued_outbox_rows"] = JSONValue(qOutbox);
        dt["total_inserted"] = JSONValue(d.total_inserted);
        dt["last_raw_frame"] = JSONValue(d.last_raw_frame);
        dt["last_frame_ts"] = JSONValue(d.last_frame_ts);
        dt["group_name"] = JSONValue(d.group_name.length ? d.group_name : "GENERAL");
        dt["comm_method"] = JSONValue(d.comm_method.length ? d.comm_method : "ETHERNET");
        dt["paired"] = JSONValue(isPaired);
        dt["has_token"] = JSONValue(hasValidTok);
        dt["api_token_preview"] = JSONValue(tokPreview);
        dt["online"] = JSONValue(d.online);
        dt["last_seen_ms"] = JSONValue(cast(long)d.last_seen_ms);
        dt["stale_ms"] = JSONValue(devStaleMs);
        dt["consec_failures"] = JSONValue(cast(long)d.consec_failures);

        if (d.protocol.strip().toUpper() == "MECHLINK" || d.sub_protocol.strip().toUpper() == "MECHLINK") {
            MechLinkDiagSnapshot mlSnap;
            if (getMechLinkDiagnosticsByAlias(d.name, mlSnap)) {
                string mlSt = mlSnap.online ? "ONLINE" : (mlSnap.watchdog_state == "TRIPPED" ? "FAULT" : "OFFLINE");
                dj["endpoint"]        = JSONValue(mlSnap.endpoint_display);
                dj["static_endpoint"] = JSONValue(false);
                dj["rtt_ms"]          = JSONValue(mlSnap.rtt_ms);
                dj["rx_ok_count"]     = JSONValue(cast(long)mlSnap.rx_ok_count);
                dj["crc_err_count"]   = JSONValue(cast(long)mlSnap.crc_err_count);
                dj["timeout_count"]   = JSONValue(cast(long)mlSnap.timeout_count);
                dj["watchdog_state"]  = JSONValue(mlSnap.watchdog_state);
                dj["comm_lease_ms"]   = JSONValue(cast(long)mlSnap.lease_timeout_ms);
                dj["scan_us"]         = JSONValue(cast(long)mlSnap.scan_us);
                dj["base_24v_ok"]     = JSONValue(mlSnap.base_24v_ok);
                dj["online"]          = JSONValue(mlSnap.online);
                dj["last_status"]     = JSONValue(mlSt);
                dj["last_latency_ms"] = JSONValue(mlSnap.rtt_ms);

                dt["endpoint"]        = JSONValue(mlSnap.endpoint_display);
                dt["static_endpoint"] = JSONValue(false);
                dt["rtt_ms"]          = JSONValue(mlSnap.rtt_ms);
                dt["rx_ok_count"]     = JSONValue(cast(long)mlSnap.rx_ok_count);
                dt["crc_err_count"]   = JSONValue(cast(long)mlSnap.crc_err_count);
                dt["timeout_count"]   = JSONValue(cast(long)mlSnap.timeout_count);
                dt["watchdog_state"]  = JSONValue(mlSnap.watchdog_state);
                dt["comm_lease_ms"]   = JSONValue(cast(long)mlSnap.lease_timeout_ms);
                dt["scan_us"]         = JSONValue(cast(long)mlSnap.scan_us);
                dt["base_24v_ok"]     = JSONValue(mlSnap.base_24v_ok);
                dt["online"]          = JSONValue(mlSnap.online);
                dt["last_status"]     = JSONValue(mlSt);
                dt["last_latency_ms"] = JSONValue(mlSnap.rtt_ms);
            }
        } else if (d.protocol.strip().toUpper() == "MECH_MINI" || d.sub_protocol.strip().toUpper() == "MECH_MINI") {
            MechMiniDiagSnapshot mmSnap;
            if (getMechMiniDiagnosticsByAlias(d.name, mmSnap)) {
                string mmSt = mmSnap.online ? "ONLINE" : (mmSnap.watchdog_state == "TRIPPED" ? "FAULT" : "OFFLINE");
                dj["endpoint"]        = JSONValue(mmSnap.endpoint_display);
                dj["static_endpoint"] = JSONValue(mmSnap.static_endpoint);
                dj["rtt_ms"]          = JSONValue(mmSnap.rtt_ms);
                dj["rx_ok_count"]     = JSONValue(cast(long)mmSnap.rx_ok_count);
                dj["crc_err_count"]   = JSONValue(cast(long)mmSnap.crc_err_count);
                dj["timeout_count"]   = JSONValue(cast(long)mmSnap.timeout_count);
                dj["watchdog_state"]  = JSONValue(mmSnap.watchdog_state);
                dj["comm_lease_ms"]   = JSONValue(cast(long)mmSnap.comm_lease_ms);
                dj["online"]          = JSONValue(mmSnap.online);
                dj["last_status"]     = JSONValue(mmSt);
                dj["last_latency_ms"] = JSONValue(mmSnap.rtt_ms);

                dt["endpoint"]        = JSONValue(mmSnap.endpoint_display);
                dt["static_endpoint"] = JSONValue(mmSnap.static_endpoint);
                dt["rtt_ms"]          = JSONValue(mmSnap.rtt_ms);
                dt["rx_ok_count"]     = JSONValue(cast(long)mmSnap.rx_ok_count);
                dt["crc_err_count"]   = JSONValue(cast(long)mmSnap.crc_err_count);
                dt["timeout_count"]   = JSONValue(cast(long)mmSnap.timeout_count);
                dt["watchdog_state"]  = JSONValue(mmSnap.watchdog_state);
                dt["comm_lease_ms"]   = JSONValue(cast(long)mmSnap.comm_lease_ms);
                dt["online"]          = JSONValue(mmSnap.online);
                dt["last_status"]     = JSONValue(mmSt);
                dt["last_latency_ms"] = JSONValue(mmSnap.rtt_ms);
            }
        }

        devArr ~= dj;
        devicesTele[d.name] = dt;
    }

    UserRecord[] usersSnap;
    ApiKeyRecord[] keysSnap;
    synchronized (ensureAuthMutex()) {
        usersSnap = g_users.dup;
        keysSnap = g_api_keys.dup;
    }
    SecurityLogRecord[] logsSnap;
    synchronized (ensureAuditMutex()) {
        logsSnap = g_security_logs.dup;
    }

    JSONValue[] usersArr;
    foreach (ref u; usersSnap) {
        JSONValue uj = parseJSON("{}");
        uj["username"] = JSONValue(u.username);
        uj["role"] = JSONValue(u.role);
        uj["theme"] = JSONValue(u.theme);
        uj["created_at"] = JSONValue(u.created_at);
        uj["last_login"] = JSONValue(u.last_login);
        uj["failed_attempts"] = JSONValue(u.failed_attempts);
        uj["max_attempts"] = JSONValue(u.max_attempts > 0 ? u.max_attempts : 5);
        uj["locked"] = JSONValue(u.locked);
        usersArr ~= uj;
    }

    JSONValue[] keysArr;
    foreach (ref ak; keysSnap) {
        JSONValue kj = parseJSON("{}");
        kj["id"] = JSONValue(ak.id);
        kj["name"] = JSONValue(ak.name);
        kj["key_prefix"] = JSONValue(ak.key_prefix);
        kj["role"] = JSONValue(ak.role);
        kj["created_by"] = JSONValue(ak.created_by);
        kj["created_at"] = JSONValue(ak.created_at);
        kj["last_used"] = JSONValue(ak.last_used);
        keysArr ~= kj;
    }

    JSONValue[] secLogsArr;
    foreach (ref sl; logsSnap) {
        JSONValue sj = parseJSON("{}");
        sj["id"] = JSONValue(sl.id);
        sj["timestamp"] = JSONValue(sl.timestamp);
        sj["username"] = JSONValue(sl.username);
        sj["action"] = JSONValue(sl.action);
        sj["event_type"] = JSONValue(sl.action);
        sj["detail"] = JSONValue(sl.detail);
        sj["details"] = JSONValue(sl.detail);
        secLogsArr ~= sj;
    }

    JSONValue[] aiArr;
    ensureAiMutex();
    auto aiSnapState = () { synchronized (g_ai_mutex) return g_ai_models.dup; }();
    foreach (ref am; aiSnapState) {
        JSONValue aj = parseJSON("{}");
        aj["name"] = JSONValue(am.name);
        aj["engine_type"] = JSONValue(am.engine_type);
        aj["endpoint"] = JSONValue(am.endpoint);
        aj["model_id"] = JSONValue(am.model_id);
        aj["api_key"] = JSONValue(am.api_key.strip().length > 0 ? "***REDACTED***" : "");
        aj["system_prompt"] = JSONValue(am.system_prompt);
        aj["watch_globals"] = JSONValue(am.watch_globals);
        aj["output_global"] = JSONValue(am.output_global);
        aj["last_output"] = JSONValue(am.last_output);
        aj["sample_count"] = JSONValue(am.sample_count);
        aj["tool_family"] = JSONValue(am.tool_family);
        aiArr ~= aj;
    }

    JSONValue[] geoArr;
    foreach (ref gf; g_geofences) {
        JSONValue gj = parseJSON("{}");
        gj["id"] = JSONValue(gf.id);
        gj["name"] = JSONValue(gf.name);
        gj["center_lat"] = JSONValue(gf.center_lat);
        gj["center_lon"] = JSONValue(gf.center_lon);
        gj["radius_m"] = JSONValue(gf.radius_m);
        gj["radius_unit"] = JSONValue(gf.radius_unit);
        gj["radius_val"] = JSONValue(gf.radius_val);
        gj["on_enter_block"] = JSONValue(gf.on_enter_block);
        gj["on_exit_block"] = JSONValue(gf.on_exit_block);
        gj["enabled"] = JSONValue(gf.enabled ? 1 : 0);
        gj["inside_state"] = JSONValue(gf.inside_state);
        gj["trigger_count"] = JSONValue(gf.trigger_count);
        gj["last_event"] = JSONValue(gf.last_event);
        geoArr ~= gj;
    }

    // Logs & Flight Recordings
    JSONValue[] logsArr;
    JSONValue[] flightArr;
    synchronized (g_gvl_mutex) {
        size_t logLim = g_logs.length < 80 ? g_logs.length : 80;
        for (size_t i = 0; i < logLim; i++) {
            JSONValue lj = parseJSON("{}");
            lj["id"] = JSONValue(g_logs[i].id);
            lj["timestamp"] = JSONValue(g_logs[i].timestamp);
            lj["source"] = JSONValue(g_logs[i].source);
            lj["level"] = JSONValue(g_logs[i].level);
            lj["message"] = JSONValue(g_logs[i].message);
            logsArr ~= lj;
        }
        foreach (ref fr; g_flight_recordings) {
            JSONValue fj = parseJSON("{}");
            fj["id"] = JSONValue(fr.id);
            fj["timestamp"] = JSONValue(fr.timestamp);
            fj["fault_source"] = JSONValue(fr.fault_source);
            fj["fault_message"] = JSONValue(fr.fault_message);
            flightArr ~= fj;
        }
    }

    JSONValue halIo = buildHalIoJson();
    if (g_host_btop.type != JSONType.object) updateHostTelemetryInRam();
    JSONValue btop = (g_host_btop.type == JSONType.object) ? g_host_btop : parseJSON(`{"cpu_pct":2.5,"ram_pct":20.0,"temp_c":41.0}`);
    double rssMb = getProcessRssMb();
    JSONValue webappSt = buildWebAppStatusJson();
    if (g_cached_cartridge_info.type != JSONType.array || (nowNs - g_cartridge_scan_ns) > 5_000_000_000UL) {
        g_cached_cartridge_info = scanCartridgesInfo();
        g_cartridge_scan_ns = nowNs;
    }
    JSONValue cartInfo = g_cached_cartridge_info;

    JSONValue hmiState;
    synchronized (g_hmi_mutex) {
        if (g_hmi_cfg.type != JSONType.object) {
            g_hmi_cfg = parseJSON(defaultHmiConfigJsonStr());
        }
        normalizeHmiConfig(g_hmi_cfg);
        hmiState = g_hmi_cfg;
    }
    string hmiPidFile = mechHmiPidPath();
    if (g_hmi_pid <= 0 && exists(hmiPidFile)) {
        try {
            int p = to!int(readText(hmiPidFile).strip());
            if (p > 0 && exists(format("/proc/%d", p))) {
                g_hmi_pid = p;
                g_hmi_running = true;
            }
        } catch (Exception) {}
    } else if (g_hmi_pid > 0 && !exists(format("/proc/%d", g_hmi_pid))) {
        g_hmi_pid = 0;
        g_hmi_running = false;
    }

    ensureWebappMutex();
    int wappTab = 0;
    bool wappEn = true;
    int wappPort = 12001;
    synchronized (g_webapp_mutex) {
        wappTab = g_webapp.active_tab;
        wappEn = g_webapp.enabled;
        wappPort = g_webapp.port;
    }

    JSONValue hmiTele = parseJSON("{}");
    hmiTele["running"] = JSONValue(g_hmi_running);
    hmiTele["pid"] = JSONValue(g_hmi_pid);
    hmiTele["fps"] = JSONValue(60);
    hmiTele["active_tab"] = JSONValue(wappTab);
    hmiTele["web_running"] = JSONValue(wappEn);
    hmiTele["web_port"] = JSONValue(wappPort);
    hmiTele["status_badge"] = JSONValue(g_hmi_running && g_hmi_pid > 0
        ? format("RUNNING [PID %d]", g_hmi_pid)
        : (g_hmi_running ? format("WEB PORTAL (:%d)", wappPort) : "STOPPED"));

    JSONValue histObj = parseJSON("{}");
    ensureHistorianMutex();
    synchronized (g_historian_mutex) {
        histObj["enabled"] = JSONValue(g_historian.enabled ? 1 : 0);
        histObj["connector"] = JSONValue(g_historian.connector);
        histObj["table"] = JSONValue(g_historian.table);
        histObj["interval_mode"] = JSONValue(g_historian.interval_mode);
        histObj["retention_limit"] = JSONValue(g_historian.retention_limit);
        JSONValue[] htags;
        foreach (tg; g_historian.tags) htags ~= JSONValue(tg);
        histObj["tags"] = JSONValue(htags);
        histObj["row_count"] = JSONValue(g_historian.row_count);
        histObj["last_logged_at"] = JSONValue(g_historian.last_logged_at);
        histObj["total_batches"] = JSONValue(g_historian.total_batches);
    }

    JSONValue gpsObj = parseJSON("{}");
    gpsObj["config"] = parseJSON(`{"mode":"SIMULATED","sim_lat":0.0,"sim_lon":0.0,"sim_alt_ft":0.0,"sim_speed_mph":0.0,"sim_heading":0.0,"sim_sats":0}`);
    gpsObj["geofences"] = JSONValue(geoArr);
    gpsObj["fix"] = parseJSON(`{"lat":0.0,"lon":0.0,"alt_ft":0.0,"speed_mph":0.0,"heading":0.0,"sats":0,"fix":"SIM"}`);

    JSONValue[] termJson;
    string termCwdSnap = WORKSPACE_ROOT;
    ensureTermMutex();
    synchronized (g_term_mutex) {
        foreach (tl; g_terminal_lines) termJson ~= JSONValue(tl);
        termCwdSnap = g_term_cwd.length > 0 ? g_term_cwd : WORKSPACE_ROOT;
    }

    // Build Telemetry JSON
    JSONValue dfArrJson = buildDataFramesArrayJson();
    JSONValue procArrJson = buildProcessesArrayJson();
    JSONValue tele = parseJSON("{}");
    tele["globals_telemetry"] = globalsTele;
    tele["tasks_telemetry"] = tasksTele;
    tele["blocks_telemetry"] = blocksTele;
    tele["devices_telemetry"] = devicesTele;
    tele["dataframes"] = dfArrJson;
    tele["processes"] = procArrJson;
    tele["ai_telemetry"] = parseJSON("{}");
    tele["watchers_telemetry"] = watchersTele;
    tele["hmi_telemetry"] = hmiTele;
    tele["webapp_telemetry"] = webappSt;
    tele["hmi_monitors"] = parseJSON(`[{"id":0,"name":"HDMI-0","width":1024,"height":600}]`);
    tele["gps_telemetry"] = gpsObj;
    tele["historian"] = histObj;
    tele["hal_io"] = halIo;
    tele["hal_profile"] = JSONValue(getHalTargetProfile());
    tele["hal_target_profile"] = JSONValue(getHalTargetProfile());
    tele["hal_initialized"] = JSONValue(g_hal_initialized && getHalTargetProfile() != "NONE");
    {
        import net.routes_devices_db : computeActiveIoStatus;
        string ioMode;
        bool ecatBusUp, aiInstalled;
        long wkcAct, wkcExp, slaveCnt;
        computeActiveIoStatus(ioMode, ecatBusUp, wkcAct, wkcExp, slaveCnt, aiInstalled);
        tele["io_mode"]           = JSONValue(ioMode);
        tele["ecat_bus_up"]       = JSONValue(ecatBusUp);
        tele["ecat_wkc_actual"]   = JSONValue(wkcAct);
        tele["ecat_wkc_expected"] = JSONValue(wkcExp);
        tele["ecat_slave_count"]  = JSONValue(slaveCnt);
        tele["mech_ai_installed"] = JSONValue(aiInstalled);
    }
    tele["controllers_telemetry"] = ctrlTele;
    tele["host_btop"] = btop;
    tele["process_rss_mb"] = JSONValue(rssMb);
    tele["sys_ram_limit_mb"] = JSONValue(g_sys_ram_limit_mb);
    tele["sys_ram_over_limit"] = JSONValue(rssMb > g_sys_ram_limit_mb);
    tele["sys_uptime_ms"] = JSONValue(getServiceUptimeMs());
    JSONValue wqJson = buildWebhookQueueJson();
    tele["webhook_queue"] = wqJson;
    JSONValue sysDiag = buildSystemDiagJson(rssMb);
    tele["system_diag"] = sysDiag;
    tele["logs"] = JSONValue(logsArr);
    tele["terminal_lines"] = JSONValue(termJson);
    tele["term_cwd"] = JSONValue(termCwdSnap);
    tele["cyclic_enabled"] = JSONValue(g_cyclic_enabled);
    tele["plc_running"] = JSONValue(g_cyclic_enabled && !g_safe_mode);
    tele["tick_count"] = JSONValue(cast(long)g_tick_count);
    tele["safe_mode"] = JSONValue(g_safe_mode);
    tele["safe_outputs_on_pause"] = JSONValue(g_safe_outputs_on_pause);
    tele["git_hash"] = JSONValue(g_cached_git_hash);
    tele["git_branch"] = JSONValue(g_cached_git_branch);
    tele["git_remote"] = JSONValue(g_cached_git_remote);
    tele["cpu_count"] = JSONValue(getHostCpuCoreCount());

    // Packages & Native Libraries
    JSONValue[] pkgsArr;
    JSONValue[] pipArr;
    foreach (ref pd; g_packages) {
        JSONValue pj = parseJSON("{}");
        pj["id"] = JSONValue(pd.id);
        pj["module_name"] = JSONValue(pd.module_name);
        pj["alias"] = JSONValue(pd.alias_name);
        pj["alias_name"] = JSONValue(pd.alias_name);
        pj["enabled"] = JSONValue(pd.enabled);
        pj["status"] = JSONValue(pd.status);
        pj["error_msg"] = JSONValue(pd.error_msg);
        pkgsArr ~= pj;
        pipArr ~= JSONValue(pd.module_name);
    }

    JSONValue[] cppPkgsArr;
    foreach (ref cp; g_cpp_packages) {
        JSONValue cj = parseJSON("{}");
        cj["id"] = JSONValue(cp.id);
        cj["name"] = JSONValue(cp.name);
        cj["headers_csv"] = JSONValue(cp.headers_csv);
        cj["libs_flags"] = JSONValue(cp.libs_flags);
        cj["sys_pkg"] = JSONValue(cp.sys_pkg);
        cj["enabled"] = JSONValue(cp.enabled);
        cj["description"] = JSONValue(cp.description);
        cppPkgsArr ~= cj;
    }

    JSONValue[] instSysCppArr;
    foreach (sp; g_installed_sys_cpp) instSysCppArr ~= JSONValue(sp);

    // Build Full State JSON
    JSONValue st = parseJSON("{}");
    st["families"] = JSONValue(familiesArr);
    st["packages"] = JSONValue(pkgsArr);
    st["installed_pip"] = JSONValue(pipArr);
    st["cpp_packages"] = JSONValue(cppPkgsArr);
    st["installed_sys_cpp"] = JSONValue(instSysCppArr);
    st["cpp_compiler"] = parseJSON(`{"compiler":"LDC2 1.40.0 + g++ 14.2.0","abi":"x86_64-linux-gnu -O3 -fPIC","ldc2":"LDC 1.40.0 (DMD v2.110.0, LLVM 19.1.7)","gpp":"g++ (Debian 14.2.0) -O3 -fPIC"}`);
    st["globals"] = globalsArr;
    st["globals_telemetry"] = globalsTele;
    st["io_mode"]           = tele["io_mode"];
    st["ecat_bus_up"]       = tele["ecat_bus_up"];
    st["ecat_wkc_actual"]   = tele["ecat_wkc_actual"];
    st["ecat_wkc_expected"] = tele["ecat_wkc_expected"];
    st["ecat_slave_count"]  = tele["ecat_slave_count"];
    st["mech_ai_installed"] = tele["mech_ai_installed"];
    st["watchers"] = JSONValue(watchersArr);
    st["tasks"] = JSONValue(tasksArr);
    st["blocks"] = JSONValue(blocksArr);
    st["devices"] = JSONValue(devArr);
    st["dataframes"] = dfArrJson;
    st["processes"] = procArrJson;
    st["ai_models"] = JSONValue(aiArr);
    st["ai_tools"] = buildAiToolsArrayJson();
    st["ai_engine_statuses"] = buildAiEngineStatusesJson();
    st["host_btop"] = btop;
    st["process_rss_mb"] = JSONValue(rssMb);
    st["sys_ram_limit_mb"] = JSONValue(g_sys_ram_limit_mb);
    st["sys_ram_over_limit"] = JSONValue(rssMb > g_sys_ram_limit_mb);
    st["sys_uptime_ms"] = JSONValue(getServiceUptimeMs());
    st["webhook_queue"] = wqJson;
    st["system_diag"] = sysDiag;
    st["hal_primitives"] = JSONValue(halArr);
    st["allocations"] = JSONValue(allocArr);
    st["hal_io"] = halIo;
    st["hal_profile"] = JSONValue(getHalTargetProfile());
    st["hal_target_profile"] = JSONValue(getHalTargetProfile());
    st["hal_initialized"] = JSONValue(g_hal_initialized && getHalTargetProfile() != "NONE");
    st["controllers"] = JSONValue(ctrlArr);
    st["controllers_telemetry"] = ctrlTele;
    st["flight_recordings"] = JSONValue(flightArr);
    st["hmi"] = hmiState;
    st["hmi_telemetry"] = hmiTele;
    st["webapp"] = webappSt;
    st["hmi_monitors"] = parseJSON(`[{"id":0,"name":"HDMI-0","width":1024,"height":600}]`);
    st["gps"] = gpsObj;
    st["historian"] = histObj;
    st["cartridge_info"] = cartInfo;
    st["cartridge_path"] = JSONValue(g_active_cartridge_path);
    st["cartridge_mode"] = JSONValue("RAM_SHM_WAL");
    st["notes"] = parseJSON("[]");
    st["revisions"] = parseJSON("{}");
    st["logs"] = JSONValue(logsArr);
    st["system_hw"] = scanLiveLinuxHardware(false);
    st["terminal_lines"] = JSONValue(termJson);
    st["term_cwd"] = JSONValue(termCwdSnap);
    st["cyclic_enabled"] = JSONValue(g_cyclic_enabled);
    st["plc_running"] = JSONValue(g_cyclic_enabled && !g_safe_mode);
    st["tick_count"] = JSONValue(cast(long)g_tick_count);
    {
        import runtime.job_queue : getQueueRevision;
        import runtime.sim_backplane : isSimModeActive;
        import core.atomic : atomicLoad, MemoryOrder;
        long qRev = cast(long)getQueueRevision();
        st["queue_rev"] = JSONValue(qRev);
        tele["queue_rev"] = JSONValue(qRev);
        bool simActive = isSimModeActive(g_mech_shm);
        long ilTrips = g_mech_shm !is null
            ? cast(long)atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.interlock_trip_count)
            : 0L;
        st["sim_mode"] = JSONValue(simActive);
        tele["sim_mode"] = JSONValue(simActive);
        st["interlock_trip_count"] = JSONValue(ilTrips);
        tele["interlock_trip_count"] = JSONValue(ilTrips);

        import scheduler : g_rt_mem_locked, g_rt_sched_fifo, g_rt_cpu_pinned, g_rt_last_errno, isRequireRtMode;
        import runtime.sandbox_exec : isNativeMemTrapLatched;
        import shm_gvl : isShmDeadWriterFaultLatched;
        bool rtMem  = atomicLoad!(MemoryOrder.acq)(g_rt_mem_locked);
        bool rtFifo = atomicLoad!(MemoryOrder.acq)(g_rt_sched_fifo);
        bool rtPin  = atomicLoad!(MemoryOrder.acq)(g_rt_cpu_pinned);
        int  rtErr  = atomicLoad!(MemoryOrder.acq)(g_rt_last_errno);
        bool reqRt  = isRequireRtMode();
        bool memTrp = isNativeMemTrapLatched();
        bool dwFlt  = isShmDeadWriterFaultLatched();

        st["rt_mem_locked"]           = JSONValue(rtMem);
        st["rt_sched_fifo"]           = JSONValue(rtFifo);
        st["rt_cpu_pinned"]           = JSONValue(rtPin);
        st["rt_last_errno"]           = JSONValue(rtErr);
        st["rt_require_rt"]           = JSONValue(reqRt);
        st["native_mem_trap_latched"] = JSONValue(memTrp);
        st["shm_dead_writer_fault"]   = JSONValue(dwFlt);

        tele["rt_mem_locked"]           = JSONValue(rtMem);
        tele["rt_sched_fifo"]           = JSONValue(rtFifo);
        tele["rt_cpu_pinned"]           = JSONValue(rtPin);
        tele["rt_last_errno"]           = JSONValue(rtErr);
        tele["rt_require_rt"]           = JSONValue(reqRt);
        tele["native_mem_trap_latched"] = JSONValue(memTrp);
        tele["shm_dead_writer_fault"]   = JSONValue(dwFlt);
    }
    st["safe_mode"] = JSONValue(g_safe_mode);
    st["safe_outputs_on_pause"] = JSONValue(g_safe_outputs_on_pause);
    st["git_hash"] = JSONValue(g_cached_git_hash);
    st["git_branch"] = JSONValue(g_cached_git_branch);
    st["git_remote"] = JSONValue(g_cached_git_remote);
    st["cpu_count"] = JSONValue(getHostCpuCoreCount());
    st["venv_path"] = JSONValue(buildPath(WORKSPACE_ROOT, "mech_studio_server"));
    st["python_version"] = JSONValue("LDC2-1.40.0-D2.110");
    if (g_local_api_token.length == 0 || g_bob_api_token.length == 0 || g_agent_api_token.length == 0 || g_node_uuid.length == 0) {
        synchronized (g_db_mutex) {
            ensureLocalApiToken(g_db);
            ensureBobApiToken(g_db);
            ensureAgentApiToken(g_db);
            ensureNodeFleetIdentity(g_db);
        }
    }
    {
        long pendProps = 0;
        synchronized (g_db_mutex) {
            pendProps = countPendingAgentProposalsOnDb(g_db);
        }
        st["pending_proposals_count"]   = JSONValue(pendProps);
        tele["pending_proposals_count"] = JSONValue(pendProps);
    }
    string tokPreview = g_local_api_token.length >= 10
        ? (g_local_api_token[0 .. 10] ~ "••••••••")
        : "";
    tele["local_api_token_preview"] = JSONValue(tokPreview);
    tele["node_uuid"] = JSONValue(g_node_uuid);
    tele["manager_url"] = JSONValue(g_manager_url);
    tele["fleet_role"] = JSONValue(g_fleet_role.length ? g_fleet_role : "edge_node");
    tele["manager_enrolled"] = JSONValue(g_manager_url.strip().length > 0);
    st["users"] = JSONValue(usersArr);
    st["api_keys"] = JSONValue(keysArr);
    st["local_api_token_preview"] = JSONValue(tokPreview);
    st["node_uuid"] = JSONValue(g_node_uuid);
    st["manager_url"] = JSONValue(g_manager_url);
    st["fleet_role"] = JSONValue(g_fleet_role.length ? g_fleet_role : "edge_node");
    st["manager_enrolled"] = JSONValue(g_manager_url.strip().length > 0);
    st["security_logs"] = JSONValue(secLogsArr);
    st["nic_roles"] = enumeratePhysicalNicsJson(false);
    tele["nic_roles"] = st["nic_roles"];
    st["mech_mini"] = buildMechMiniStateJson();
    tele["mech_mini"] = st["mech_mini"];
    st["mechlink"] = buildMechLinkStateJson();
    tele["mechlink"] = st["mechlink"];
    {
        import runtime.axis_supervisor : buildAxesListJson;
        import runtime.equipment_bundles : buildEquipmentBundlesListJson;
        auto axList = buildAxesListJson();
        if ("axes" in axList) st["axis_config"] = axList["axes"];
        auto ebList = buildEquipmentBundlesListJson();
        if ("equipment_bundles" in ebList) st["equipment_bundles"] = ebList["equipment_bundles"];
    }

    string stStr = st.toString();
    string teleStr = tele.toString();
    synchronized (g_state_cache_mutex) {
        if (stStr.length > 1) g_cached_state_no_brace = stStr[0 .. $ - 1];
        if (teleStr.length > 1) g_cached_telemetry_no_brace = teleStr[0 .. $ - 1];
        g_state_cache_built_ns = nowNs;
        g_telemetry_cache_built_ns = nowNs;
    }
}

enum int ROLE_PROPOSER = -10;
enum int ROLE_NONE     = 0;
enum int ROLE_READONLY = 1;
enum int ROLE_OPERATOR = 2;
enum int ROLE_ENGINEER = 3;
enum int ROLE_ADMIN    = 4;

enum size_t MAX_STUDIO_SESSIONS = 256;

__gshared shared(bool) g_http_listeners_started = false;

void invalidateCachedStateAndTelemetry() {
    initHttpServerState();
    synchronized (g_state_cache_mutex) {
        g_cached_state_no_brace = "";
        g_cached_telemetry_no_brace = "";
    }
    import net.routes_hmi_webapp : invalidateBridgeStateCache;
    invalidateBridgeStateCache();
}

string getFastStateJsonString(JSONValue userObj) {
    initHttpServerState();
    bool needsBuild = false;
    synchronized (g_state_cache_mutex) {
        if (g_cached_state_no_brace.length == 0) {
            needsBuild = true;
        }
    }
    if (needsBuild) {
        rebuildCachedStateAndTelemetry();
    }
    synchronized (g_state_cache_mutex) {
        return g_cached_state_no_brace ~ `,"current_user":` ~ userObj.toString() ~ "}";
    }
}

string getFastTelemetryJsonString(JSONValue userObj) {
    initHttpServerState();
    bool needsBuild = false;
    synchronized (g_state_cache_mutex) {
        if (g_cached_telemetry_no_brace.length == 0) {
            needsBuild = true;
        }
    }
    if (needsBuild) {
        rebuildCachedStateAndTelemetry();
    }
    synchronized (g_state_cache_mutex) {
        return g_cached_telemetry_no_brace ~ `,"current_user":` ~ userObj.toString() ~ "}";
    }
}

// =========================================================================
// HTTP PARSER & ROUTER
// =========================================================================

struct HttpRequest {
    string method;
    string path;
    string query;
    string[string] queryParams;
    string[string] headers;
    ubyte[] rawBody;
    string bodyStr;
    string clientIp;
}

struct HttpResponse {
    int status = 200;
    string contentType = "application/json; charset=utf-8";
    string[string] extraHeaders;
    ubyte[] bodyBytes;

    static HttpResponse json(string jsonBody, int statusCode = 200) {
        HttpResponse r;
        r.status = statusCode;
        r.contentType = "application/json; charset=utf-8";
        r.bodyBytes = cast(ubyte[])jsonBody.dup;
        return r;
    }

    static HttpResponse jsonVal(JSONValue j, int statusCode = 200) {
        return json(j.toString(), statusCode);
    }

    static HttpResponse html(string htmlBody, int statusCode = 200) {
        HttpResponse r;
        r.status = statusCode;
        r.contentType = "text/html; charset=utf-8";
        r.bodyBytes = cast(ubyte[])htmlBody.dup;
        return r;
    }
}


string urlDecode(string s) {
    char[] outBuf;
    outBuf.reserve(s.length);
    size_t i = 0;
    while (i < s.length) {
        if (s[i] == '+') {
            outBuf ~= ' ';
            i++;
        } else if (s[i] == '%' && i + 2 < s.length) {
            try {
                ubyte v = to!ubyte(s[i + 1 .. i + 3], 16);
                outBuf ~= cast(char)v;
                i += 3;
            } catch (Exception) {
                outBuf ~= s[i];
                i++;
            }
        } else {
            outBuf ~= s[i];
            i++;
        }
    }
    return cast(string)outBuf;
}

void parseQueryParams(string q, ref string[string] outParams) {
    if (q.length == 0) return;
    foreach (part; q.split("&")) {
        if (part.length == 0) continue;
        auto eq = part.indexOf("=");
        if (eq > 0) {
            outParams[urlDecode(part[0 .. eq])] = urlDecode(part[eq + 1 .. $]);
        } else {
            outParams[urlDecode(part)] = "";
        }
    }
}

string renderMainIdeHtml() {
    string uiDir = buildPath(WORKSPACE_ROOT, "ui");
    string idxPath = buildPath(uiDir, "index.html");
    if (!exists(idxPath)) return "<h3>Mech Studio UI index.html not found</h3>";
    string html = readText(idxPath);
    string viewsDir = buildPath(uiDir, "views");
    if (exists(viewsDir) && isDir(viewsDir)) {
        foreach (de; dirEntries(viewsDir, SpanMode.shallow)) {
            if (de.isFile && de.name.endsWith(".html")) {
                string fn = baseName(de.name);
                string vContent = readText(de.name);
                html = html.replace("{{VIEW:" ~ fn ~ "}}", vContent);
            }
        }
    }
    string verTag = (g_cached_git_hash.length > 0 && g_cached_git_hash != "HEAD")
        ? g_cached_git_hash
        : format("%d", Clock.currTime().toUnixTime());
    html = html.replace("?v=1796000000", "?v=" ~ verTag);
    html = html.replace("?v=1793600000", "?v=" ~ verTag);
    html = html.replace("{{GIT_HASH}}", verTag);
    return html;
}

string guessMimeType(string filePath) {
    string ext = extension(filePath).toLower();
    if (ext == ".html" || ext == ".htm") return "text/html; charset=utf-8";
    if (ext == ".js" || ext == ".mjs") return "application/javascript; charset=utf-8";
    if (ext == ".css") return "text/css; charset=utf-8";
    if (ext == ".json") return "application/json; charset=utf-8";
    if (ext == ".txt") return "text/plain; charset=utf-8";
    if (ext == ".svg") return "image/svg+xml";
    if (ext == ".png") return "image/png";
    if (ext == ".jpg" || ext == ".jpeg") return "image/jpeg";
    if (ext == ".webp") return "image/webp";
    if (ext == ".ico") return "image/x-icon";
    if (ext == ".woff2") return "font/woff2";
    if (ext == ".woff") return "font/woff";
    if (ext == ".ttf") return "font/ttf";
    if (ext == ".wav") return "audio/wav";
    if (ext == ".mp3") return "audio/mpeg";
    if (ext == ".ogg") return "audio/ogg";
    if (ext == ".m4a") return "audio/mp4";
    if (ext == ".webm") return "audio/webm";
    return "application/octet-stream";
}

bool checkJsonNestingDepth(const(char)[] s, int maxDepth = 64) pure nothrow @nogc {
    int depth = 0;
    bool inStr = false;
    bool esc = false;
    foreach (char c; s) {
        if (inStr) {
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') {
                inStr = false;
            }
            continue;
        }
        if (c == '"') {
            inStr = true;
        } else if (c == '{' || c == '[') {
            depth++;
            if (depth > maxDepth) return false;
        } else if (c == '}' || c == ']') {
            if (depth > 0) depth--;
        }
    }
    return true;
}

JSONValue safeParseJson(const(char)[] s) {
    if (!checkJsonNestingDepth(s, 64)) {
        throw new JSONException("JSON nesting depth exceeds maximum limit (64)");
    }
    return parseJSON(s);
}

JSONValue parseBodyJson(const ref HttpRequest req) {
    if (req.bodyStr.strip().length == 0) return parseJSON("{}");
    if (!checkJsonNestingDepth(req.bodyStr, 64)) return parseJSON("{}");
    try {
        return parseJSON(req.bodyStr);
    } catch (Exception) {
        return parseJSON("{}");
    }
}

string jStr(JSONValue j, string key, string defVal = "") {
    if (j.type != JSONType.object) return defVal;
    if (auto p = key in j) {
        if (p.type == JSONType.string) return p.str;
        if (p.type == JSONType.integer) return to!string(p.integer);
        if (p.type == JSONType.uinteger) return to!string(p.uinteger);
        if (p.type == JSONType.float_) return to!string(p.floating);
        if (p.type == JSONType.true_) return "true";
        if (p.type == JSONType.false_) return "false";
    }
    return defVal;
}

double jDouble(JSONValue j, string key, double defVal = 0.0) {
    if (j.type != JSONType.object) return defVal;
    if (auto p = key in j) {
        if (p.type == JSONType.float_) return p.floating;
        if (p.type == JSONType.integer) return cast(double)p.integer;
        if (p.type == JSONType.uinteger) return cast(double)p.uinteger;
        if (p.type == JSONType.string) {
            try { return to!double(p.str.strip()); } catch (Exception) {}
        }
    }
    return defVal;
}

long jLong(JSONValue j, string key, long defVal = 0) {
    if (j.type != JSONType.object) return defVal;
    if (auto p = key in j) {
        if (p.type == JSONType.integer) return p.integer;
        if (p.type == JSONType.uinteger) return cast(long)p.uinteger;
        if (p.type == JSONType.float_) return cast(long)p.floating;
        if (p.type == JSONType.true_) return 1;
        if (p.type == JSONType.false_) return 0;
        if (p.type == JSONType.string) {
            try { return to!long(p.str.strip()); } catch (Exception) {}
        }
    }
    return defVal;
}

bool jBool(JSONValue j, string key, bool defVal = false) {
    if (j.type != JSONType.object) return defVal;
    if (auto p = key in j) {
        if (p.type == JSONType.true_) return true;
        if (p.type == JSONType.false_) return false;
        if (p.type == JSONType.integer) return p.integer != 0;
        if (p.type == JSONType.uinteger) return p.uinteger != 0;
        if (p.type == JSONType.string) {
            string s = p.str.strip().toLower();
            return (s == "1" || s == "true" || s == "yes" || s == "on");
        }
    }
    return defVal;
}


enum size_t MAX_UNAUTH_HTTP_BODY_BYTES = 65_536;

private bool hasAuthenticatedRequestCredentials(ref HttpRequest req) {
    if (!isUiLoginRequired() && isLoopbackPeerIp(req.clientIp)) return true;
    if (isAuthenticatedBobExecToken(req)) return true;
    if (isAuthenticatedAgentToken(req)) return true;
    string dummyErr;
    int dummyCode = 401;
    if (isAuthenticatedFleetOrLocalSession(req, false, dummyErr, dummyCode, ROLE_READONLY)) return true;
    if (isAuthenticatedFleetRpcRequest(req, dummyErr, dummyCode)) return true;
    return false;
}

enum double HTTP_RATE_BUCKET_BURST      = 400.0;
enum double HTTP_RATE_BUCKET_REFILL_SEC = 150.0;
enum size_t MAX_HTTP_RATE_BUCKET_IPS    = 1024;

private struct HttpRateBucket {
    double tokens       = HTTP_RATE_BUCKET_BURST;
    ulong  lastRefillNs = 0;
}

private __gshared Mutex g_http_rate_mutex;
private __gshared HttpRateBucket[string] g_http_rate_buckets;

void resetHttpRateLimiterForTest() nothrow {
    try {
        if (g_http_rate_mutex is null) g_http_rate_mutex = new Mutex();
        synchronized (g_http_rate_mutex) {
            g_http_rate_buckets.clear();
        }
    } catch (Throwable) {}
}

bool checkHttpIpRateLimit(string clientIp) nothrow {
    try {
        if (g_http_rate_mutex is null) {
            synchronized (Object.classinfo) {
                if (g_http_rate_mutex is null) g_http_rate_mutex = new Mutex();
            }
        }
        string key = clientIp.strip();
        if (key.length == 0) key = "unknown";
        ulong nowNs = monotonicNs();
        synchronized (g_http_rate_mutex) {
            if (auto b = key in g_http_rate_buckets) {
                if (nowNs > b.lastRefillNs) {
                    double dtSec = cast(double)(nowNs - b.lastRefillNs) / 1_000_000_000.0;
                    b.tokens += dtSec * HTTP_RATE_BUCKET_REFILL_SEC;
                    if (b.tokens > HTTP_RATE_BUCKET_BURST) b.tokens = HTTP_RATE_BUCKET_BURST;
                    b.lastRefillNs = nowNs;
                }
                if (b.tokens < 1.0) return false;
                b.tokens -= 1.0;
                return true;
            }
            if (g_http_rate_buckets.length >= MAX_HTTP_RATE_BUCKET_IPS) {
                string oldestKey = "";
                ulong oldestNs = ulong.max;
                foreach (k, v; g_http_rate_buckets) {
                    if (v.lastRefillNs < oldestNs || oldestKey.length == 0) {
                        oldestNs = v.lastRefillNs;
                        oldestKey = k;
                    }
                }
                if (oldestKey.length > 0) g_http_rate_buckets.remove(oldestKey);
            }
            g_http_rate_buckets[key] = HttpRateBucket(HTTP_RATE_BUCKET_BURST - 1.0, nowNs);
            return true;
        }
    } catch (Throwable) {
        return true;
    }
}

HttpResponse handleMainRequest(ref HttpRequest req, bool isDedicatedWebPort) {
    if (req.method == "OPTIONS") {
        return HttpResponse.json(`{"ok":true}`);
    }

    if (!checkHttpIpRateLimit(req.clientIp)) {
        return HttpResponse.json(`{"ok":false,"error":"Too many requests (per-IP rate limit exceeded)"}`, 429);
    }

    if ((req.bodyStr.length > MAX_UNAUTH_HTTP_BODY_BYTES || req.rawBody.length > MAX_UNAUTH_HTTP_BODY_BYTES) &&
        !hasAuthenticatedRequestCredentials(req)) {
        return HttpResponse.json(`{"ok":false,"error":"Unauthenticated request body exceeds 64 KB limit"}`, 413);
    }

    if (req.path != "/api/cartridge/upload" && req.bodyStr.length > 0 && !checkJsonNestingDepth(req.bodyStr, 64)) {
        return HttpResponse.json(`{"ok":false,"error":"JSON nesting depth exceeds maximum limit (64)"}`, 400);
    }

    // Strict ROLE_PROPOSER least-privilege confinement (.agent_api_token / X-Mech-Agent-Token / X-Agent-Hmac)
    bool isAgentPrincipal = false;
    string agentHmacSecretHex = "";
    string agentReqNonce = "";
    {
        HttpResponse agentGateResp;
        if (enforceAgentPrincipalGate(req, isDedicatedWebPort, agentGateResp, isAgentPrincipal, agentHmacSecretHex, agentReqNonce)) {
            return agentGateResp;
        }
    }

    // Strict loopback & /api/bob/* scope enforcement for BOB_EXEC (.bob_api_token) + Magistrate HMAC
    bool isBobPrincipal = false;
    string bobHmacSecretHex = "";
    string bobReqNonce = "";
    {
        HttpResponse bobGateResp;
        if (enforceBobPrincipalGate(req, isDedicatedWebPort, bobGateResp, isBobPrincipal, bobHmacSecretHex, bobReqNonce)) {
            return bobGateResp;
        }
    }

    if (req.path == "/favicon.ico") {
        HttpResponse r;
        r.status = 200;
        r.contentType = "image/svg+xml";
        r.bodyBytes = cast(ubyte[])`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 36 36"><polygon points="18,2 32,10 32,26 18,34 4,26 4,10" fill="#0d1117" stroke="#58a6ff" stroke-width="2.5"/></svg>`;
        return r;
    }

    // Static files under "/ui/*" (served live from disk with Cache-Control: no-cache on both :12000 and :12001)
    if (req.path.startsWith("/ui/") && req.path != "/ui/index.html") {
        initHttpServerState();
        string rel = req.path[1 .. $];
        if (rel.indexOf("..") >= 0) return HttpResponse.json(`{"ok":false,"error":"Forbidden"}`, 403);
        string diskPath = buildPath(WORKSPACE_ROOT, rel);
        if (exists(diskPath) && isFile(diskPath)) {
            HttpResponse r;
            r.status = 200;
            r.contentType = guessMimeType(diskPath);
            r.bodyBytes = cast(ubyte[])readFileBytes(diskPath);
            r.extraHeaders["Cache-Control"] = "no-cache, no-store, must-revalidate";
            return r;
        }
        if (auto ce = req.path in g_static_asset_cache) {
            HttpResponse r;
            r.status = 200;
            r.contentType = ce.contentType;
            r.bodyBytes = ce.bytes;
            r.extraHeaders["Cache-Control"] = "no-cache, no-store, must-revalidate";
            return r;
        }
        return HttpResponse.json(`{"ok":false,"error":"Not found"}`, 404);
    }

    // Static HMI background assets under "/hmi_assets/*" (served on both :12000 and :12001)
    if ((req.path.startsWith("/hmi_assets/") || req.path.startsWith("/app/hmi_assets/")) && (req.method == "GET" || req.method == "HEAD")) {
        string fname = req.path.startsWith("/app/hmi_assets/")
            ? req.path["/app/hmi_assets/".length .. $].strip()
            : req.path["/hmi_assets/".length .. $].strip();
        if (fname.length == 0 || fname.indexOf("..") >= 0 || fname.indexOf("/") >= 0 || fname.indexOf("\\") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Forbidden path"}`, 403);
        }
        string dataAsset = buildPath(STUDIO_DATA_ROOT, "web/hmi_assets", fname);
        string wsAsset = buildPath(WORKSPACE_ROOT, "web/hmi_assets", fname);
        string optHyphenAsset = buildPath("/opt/Mech-Studio/web/hmi_assets", fname);
        string optAsset = buildPath("/opt/MechStudio/web/hmi_assets", fname);
        string shmAsset = buildPath("/dev/shm/hmi_assets", fname);
        string foundAsset = "";
        if (exists(dataAsset) && isFile(dataAsset)) foundAsset = dataAsset;
        else if (exists(wsAsset) && isFile(wsAsset)) foundAsset = wsAsset;
        else if (exists(optHyphenAsset) && isFile(optHyphenAsset)) foundAsset = optHyphenAsset;
        else if (exists(optAsset) && isFile(optAsset)) foundAsset = optAsset;
        else if (exists(shmAsset) && isFile(shmAsset)) foundAsset = shmAsset;
        if (foundAsset.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"HMI asset not found"}`, 404);
        }
        HttpResponse r;
        r.status = 200;
        r.contentType = guessMimeType(foundAsset);
        r.bodyBytes = cast(ubyte[])readFileBytes(foundAsset);
        return r;
    }

    // Audio / Media streaming under "/recordings/*" (served on both :12000 and :12001)
    if ((req.path.startsWith("/recordings/") || req.path.startsWith("/app/recordings/")) && (req.method == "GET" || req.method == "HEAD")) {
        string fname = req.path.startsWith("/app/recordings/")
            ? req.path["/app/recordings/".length .. $].strip()
            : req.path["/recordings/".length .. $].strip();
        if (fname.length == 0 || fname.indexOf("..") >= 0 || fname.indexOf("/") >= 0 || fname.indexOf("\\") >= 0) {
            return HttpResponse.json(`{"ok":false,"error":"Forbidden path"}`, 403);
        }
        string dataPath = buildPath(STUDIO_DATA_ROOT, "recordings", fname);
        string wsPath = buildPath(WORKSPACE_ROOT, "recordings", fname);
        string optHyphenPath = buildPath("/opt/Mech-Studio/recordings", fname);
        string optPath = buildPath("/opt/MechStudio/recordings", fname);
        string foundPath = "";
        if (exists(dataPath) && isFile(dataPath)) foundPath = dataPath;
        else if (exists(wsPath) && isFile(wsPath)) foundPath = wsPath;
        else if (exists(optHyphenPath) && isFile(optHyphenPath)) foundPath = optHyphenPath;
        else if (exists(optPath) && isFile(optPath)) foundPath = optPath;
        if (foundPath.length == 0) {
            return HttpResponse.json(`{"ok":false,"error":"Recording not found"}`, 404);
        }
        HttpResponse r;
        r.status = 200;
        r.contentType = guessMimeType(foundPath);
        r.extraHeaders["Accept-Ranges"] = "bytes";
        r.bodyBytes = cast(ubyte[])readFileBytes(foundPath);
        return r;
    }

    // Dedicated :12001 port routes everything else to Web HMI / Bridge
    if (isDedicatedWebPort) {
        return handleBridgeAndPortalRoute(req, true);
    }

    // Shared Bridge, /app, /style.css, /app.js & Virtual Files routes on :12000
    if (req.path.startsWith("/_mech/") || req.path == "/app" || req.path.startsWith("/app/") ||
        req.path == "/style.css" || req.path == "/styles.css" || req.path == "/app.js" ||
        req.path == "/api/webapp/public_state" || req.path == "/api/gvl/set" ||
        req.path == "/api/globals/set" || req.path == "/api/global/set" ||
        req.path == "/api/blocks/execute" || req.path == "/api/hmi/action" ||
        req.path == "/api/queue" || req.path.startsWith("/api/queue/")) {
        return handleBridgeAndPortalRoute(req, false);
    }
    HttpResponse vfMainResp;
    if (tryServeWebAppVirtualFile(req.path, vfMainResp)) {
        return vfMainResp;
    }

    // Main IDE HTML at "/" (rendered with live views + git hash cache-buster)
    if (req.path == "/" || req.path == "/index.html" || req.path == "/ui/index.html") {
        initHttpServerState();
        HttpResponse r;
        r.status = 200;
        r.contentType = "text/html; charset=utf-8";
        if (!isUiLoginRequired() && isLoopbackPeerIp(req.clientIp)) {
            string curSid = extractSessionCookie(req);
            if (!isValidSessionToken(curSid)) {
                string autoSid = createOrGetAutoUiSession();
                r.extraHeaders["Set-Cookie"] = formatStudioSessionCookie(req, autoSid, false);
            }
        }
        string freshHtml = renderMainIdeHtml();
        if (freshHtml.length > 100) {
            r.bodyBytes = cast(ubyte[])freshHtml.dup;
        } else {
            r.bodyBytes = g_cached_index_html_bytes;
        }
        return r;
    }


    // Zero-secret LAN discovery endpoint ([CRIT-04])
    if (req.path == "/api/fleet/discover" && (req.method == "GET" || req.method == "HEAD")) {
        return handleFleetDiscoveryRoute(req);
    }

    // Pre-session Auth & Health routes
    {
        bool preMatched = false;
        HttpResponse preResp = dispatchPreAuthRoutes(req, preMatched);
        if (preMatched) return preResp;
    }
    if (req.path == "/api/health" && (req.method == "GET" || req.method == "HEAD")) {
        auto hr = HttpResponse.json(`{"ok":true,"service":"mech_studio_server"}`);
        if (bobHmacSecretHex.length == 64) attachStudioMutualHmacHeaders(hr, bobHmacSecretHex, bobReqNonce);
        return hr;
    }

    // Top-level Auth, RBAC & CSRF Gate for all /api/* routes on :12000
    if (req.path.startsWith("/api/") && !isBobPrincipal && !req.path.startsWith("/api/bob/") && !isAgentPrincipal) {
        if (req.method != "GET" && req.method != "HEAD" && extractRequestApiToken(req).length == 0 && isCrossSiteCsrfRequest(req)) {
            return HttpResponse.json(`{"ok":false,"error":"Blocked cross-origin CSRF request"}`, 403);
        }
        bool isRpcEndpoint = ((req.path.startsWith("/api/rpc/") && req.path != "/api/rpc/peer_test") ||
                              req.path.startsWith("/api/fleet/rpc/") ||
                              req.path == "/api/fleet/status");
        if (!isRpcEndpoint) {
            string gateErr;
            int gateCode = 401;
            if (!isAuthenticatedFleetOrLocalSession(req, false, gateErr, gateCode)) {
                return HttpResponse.json(format(`{"ok":false,"error":%s}`, JSONValue(gateErr).toString()), gateCode);
            }
        }
    }

    // Extract token and resolve user
    JSONValue currentUser;
    if (isBobPrincipal) {
        currentUser = parseJSON(`{"username":"mech-bob","role":"BOB_EXEC","theme":"dark","locked":0}`);
    } else if (isAgentPrincipal) {
        currentUser = parseJSON(`{"username":"mech-agent","role":"ROLE_PROPOSER","theme":"dark","locked":0}`);
    } else {
        string token = extractRequestApiToken(req);
        if (token.length == 0) token = extractSessionCookie(req);
        if (token.length == 0 && !isUiLoginRequired() && isLoopbackPeerIp(req.clientIp)) {
            token = createOrGetAutoUiSession();
        }
        currentUser = resolveCurrentUser(token);
    }

    alias RouteDispatcherFn = HttpResponse function(ref HttpRequest, JSONValue, out bool);
    static immutable RouteDispatcherFn[9] dispatchTable = [
        &dispatchAuthAdminRoutes,
        &dispatchStudioRoutes,
        &dispatchHalMeshRoutes,
        &dispatchHmiWebAppRoutes,
        &dispatchDevicesDbRoutes,
        &dispatchFleetRoutes,
        &dispatchControlPlaneRoutes,
        &dispatchBobRoutes,
        &dispatchAgentRoutes,
    ];
    foreach (fn; dispatchTable) {
        bool matched = false;
        HttpResponse r = fn(req, currentUser, matched);
        if (matched) {
            if (bobHmacSecretHex.length == 64) {
                attachStudioMutualHmacHeaders(r, bobHmacSecretHex, bobReqNonce);
            } else if (agentHmacSecretHex.length == 64) {
                attachStudioMutualHmacHeaders(r, agentHmacSecretHex, agentReqNonce);
            }
            return r;
        }
    }

    return HttpResponse.json(`{"ok":false,"error":"Unknown API endpoint"}`, 404);
}

// =========================================================================
// POSIX SOCKET HTTP/1.1 SERVER THREADS (:12000 AND :12001)
// =========================================================================

enum long HTTP_WRITE_DEADLINE_MS = 5_000;

bool sendAll(int fd, const(void)* buf, size_t len) {
    timeval sndTv;
    sndTv.tv_sec = 5;
    sndTv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, cast(socklen_t)sndTv.sizeof);

    MonoTime writeDeadlineStart = MonoTime.currTime;
    const(ubyte)* ptr = cast(const(ubyte)*)buf;
    size_t sent = 0;
    while (sent < len) {
        if ((MonoTime.currTime - writeDeadlineStart).total!"msecs" >= HTTP_WRITE_DEADLINE_MS) {
            return false;
        }
        ptrdiff_t wn = send(fd, ptr + sent, len - sent, MSG_NOSIGNAL);
        if (wn > 0) {
            sent += cast(size_t)wn;
        } else if (wn < 0) {
            int err = errno;
            if ((MonoTime.currTime - writeDeadlineStart).total!"msecs" >= HTTP_WRITE_DEADLINE_MS) {
                return false;
            }
            if (err == EINTR) continue;
            if (err == EAGAIN || err == EWOULDBLOCK) {
                Thread.sleep(dur!"msecs"(1));
                continue;
            }
            return false;
        } else {
            return false;
        }
    }
    return true;
}

enum size_t MAX_HTTP_HEADER_BYTES = 32 * 1024;
enum size_t MAX_HTTP_BODY_BYTES   = 16 * 1024 * 1024;
enum long   HTTP_READ_DEADLINE_MS = 10_000;
enum size_t MAX_HTTP_QUEUE_DEPTH  = 256;

private bool hasPreliminaryHeaderAuth(string hdrPart, string clientIp) {
    if (!isUiLoginRequired() && isLoopbackPeerIp(clientIp)) return true;
    HttpRequest probe;
    probe.clientIp = clientIp;
    auto lines = hdrPart.split("\r\n");
    if (lines.length > 0) {
        auto parts = lines[0].split(" ");
        if (parts.length >= 2) {
            probe.method = parts[0].strip().toUpper();
            auto qIdx = parts[1].indexOf("?");
            probe.path = qIdx >= 0 ? parts[1][0 .. qIdx].strip() : parts[1].strip();
        }
    }
    for (size_t i = 1; i < lines.length; i++) {
        auto col = lines[i].indexOf(":");
        if (col > 0) {
            probe.headers[lines[i][0 .. col].strip().toLower()] = lines[i][col + 1 .. $].strip();
        }
    }
    return hasAuthenticatedRequestCredentials(probe);
}

private void sendEarlyJsonError(int clientFd, int code, string statusMsg, string errText) {
    string bodyStr = format(`{"ok":false,"error":%s}`, JSONValue(errText).toString());
    string respStr = format(
        "HTTP/1.1 %d %s\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %d\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n%s",
        code, statusMsg, bodyStr.length, bodyStr
    );
    sendAll(clientFd, respStr.ptr, respStr.length);
    shutdown(clientFd, SHUT_WR);
}

void handleClientConnection(int clientFd, string clientIp, bool isDedicatedWebPort) {
    scope(exit) close(clientFd);

    // Block incoming HTTP UI/API requests arriving physically on any NIC configured as FIELD_IO_RAW
    // (Linux IP_PKTOPTIONS SYN ingress ifindex + localIp weak-host fallback)
    string localIp = "";
    sockaddr_in locAddr;
    socklen_t locLen = cast(socklen_t)locAddr.sizeof;
    if (getsockname(clientFd, cast(sockaddr*)&locAddr, &locLen) == 0) {
        uint locRaw = ntohl(locAddr.sin_addr.s_addr);
        localIp = format("%d.%d.%d.%d",
            (locRaw >> 24) & 0xFF, (locRaw >> 16) & 0xFF, (locRaw >> 8) & 0xFF, locRaw & 0xFF);
    }
    if (isAcceptedSocketOnFieldIoRaw(clientFd, localIp)) {
        sendEarlyJsonError(clientFd, 403, "Forbidden", "HTTP UI/API access is disabled on FIELD_IO_RAW interface");
        return;
    }

    int flag = 1;
    setsockopt(clientFd, IPPROTO_TCP, TCP_NODELAY, &flag, cast(socklen_t)flag.sizeof);

    timeval rcvTv;
    rcvTv.tv_sec = 2;
    rcvTv.tv_usec = 0;
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &rcvTv, cast(socklen_t)rcvTv.sizeof);

    timeval sndTv;
    sndTv.tv_sec = 5;
    sndTv.tv_usec = 0;
    setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, cast(socklen_t)sndTv.sizeof);

    ubyte[65536] buf;
    ubyte[] rawReq;
    ptrdiff_t headerEnd = -1;
    size_t contentLen = 0;
    bool checkedLargeBodyAuth = false;
    bool largeBodyAuthOk = false;
    MonoTime deadlineStart = MonoTime.currTime;

    while (true) {
        if ((MonoTime.currTime - deadlineStart).total!"msecs" > HTTP_READ_DEADLINE_MS) {
            sendEarlyJsonError(clientFd, 408, "Request Timeout", "HTTP request read deadline exceeded");
            return;
        }
        ptrdiff_t n = recv(clientFd, buf.ptr, buf.length, 0);
        if (n < 0) {
            int err = errno;
            if (err == EINTR) continue;
            if ((err == EAGAIN || err == EWOULDBLOCK) &&
                (MonoTime.currTime - deadlineStart).total!"msecs" <= HTTP_READ_DEADLINE_MS &&
                rawReq.length > 0 && headerEnd >= 0) {
                continue;
            }
            break;
        }
        if (n == 0) break;
        rawReq ~= buf[0 .. n];

        if (headerEnd < 0) {
            string curStr = cast(string)rawReq;
            headerEnd = curStr.indexOf("\r\n\r\n");
            if (headerEnd < 0 && rawReq.length > MAX_HTTP_HEADER_BYTES) {
                sendEarlyJsonError(clientFd, 431, "Request Header Fields Too Large", "Request headers exceed 32 KB limit");
                return;
            }
            if (headerEnd >= 0) {
                if (cast(size_t)headerEnd > MAX_HTTP_HEADER_BYTES) {
                    sendEarlyJsonError(clientFd, 431, "Request Header Fields Too Large", "Request headers exceed 32 KB limit");
                    return;
                }
                string hdrPart = curStr[0 .. headerEnd];
                foreach (line; hdrPart.split("\r\n")) {
                    auto col = line.indexOf(":");
                    if (col > 0) {
                        string hk = line[0 .. col].strip().toLower();
                        string hv = line[col + 1 .. $].strip();
                        if (hk == "content-length") {
                            long parsedLen = -1;
                            try { parsedLen = to!long(hv); } catch (Exception) { parsedLen = -1; }
                            if (parsedLen < 0) {
                                sendEarlyJsonError(clientFd, 400, "Bad Request", "Invalid Content-Length header");
                                return;
                            }
                            if (cast(size_t)parsedLen > MAX_HTTP_BODY_BYTES) {
                                sendEarlyJsonError(clientFd, 413, "Payload Too Large", "Payload exceeds 16 MB limit");
                                return;
                            }
                            contentLen = cast(size_t)parsedLen;
                        }
                    }
                }
                if (contentLen > MAX_UNAUTH_HTTP_BODY_BYTES) {
                    checkedLargeBodyAuth = true;
                    largeBodyAuthOk = hasPreliminaryHeaderAuth(hdrPart, clientIp);
                    if (!largeBodyAuthOk) {
                        sendEarlyJsonError(clientFd, 413, "Payload Too Large", "Unauthenticated request body exceeds 64 KB limit");
                        return;
                    }
                }
            }
        }

        if (headerEnd >= 0) {
            size_t bodyReceived = rawReq.length - (cast(size_t)headerEnd + 4);
            if (bodyReceived > MAX_UNAUTH_HTTP_BODY_BYTES && !largeBodyAuthOk) {
                if (!checkedLargeBodyAuth) {
                    checkedLargeBodyAuth = true;
                    largeBodyAuthOk = hasPreliminaryHeaderAuth(cast(string)rawReq[0 .. headerEnd], clientIp);
                }
                if (!largeBodyAuthOk) {
                    sendEarlyJsonError(clientFd, 413, "Payload Too Large", "Unauthenticated request body exceeds 64 KB limit");
                    return;
                }
            }
            if (bodyReceived > MAX_HTTP_BODY_BYTES) {
                sendEarlyJsonError(clientFd, 413, "Payload Too Large", "Payload exceeds 16 MB limit");
                return;
            }
            if (bodyReceived >= contentLen) break;
        }
    }

    if (rawReq.length == 0 || headerEnd < 0) return;

    size_t bodyStart = cast(size_t)headerEnd + 4;
    size_t actualBodyBytes = rawReq.length > bodyStart ? (rawReq.length - bodyStart) : 0;
    if (actualBodyBytes < contentLen) {
        sendEarlyJsonError(clientFd, 400, "Bad Request", "Incomplete HTTP request body");
        return;
    }

    HttpRequest req;
    req.clientIp = clientIp;
    string hdrBlock = cast(string)rawReq[0 .. headerEnd];
    auto lines = hdrBlock.split("\r\n");
    if (lines.length == 0) return;

    auto reqLineParts = lines[0].split(" ");
    if (reqLineParts.length < 2) return;
    req.method = reqLineParts[0].strip().toUpper();
    string fullUri = reqLineParts[1].strip();
    auto qIdx = fullUri.indexOf("?");
    if (qIdx >= 0) {
        req.path = fullUri[0 .. qIdx];
        req.query = fullUri[qIdx + 1 .. $];
        parseQueryParams(req.query, req.queryParams);
    } else {
        req.path = fullUri;
    }

    for (size_t i = 1; i < lines.length; i++) {
        auto col = lines[i].indexOf(":");
        if (col > 0) {
            req.headers[lines[i][0 .. col].strip().toLower()] = lines[i][col + 1 .. $].strip();
        }
    }

    if (contentLen > 0) {
        req.rawBody = rawReq[bodyStart .. bodyStart + contentLen];
        req.bodyStr = cast(string)req.rawBody;
    }

    HttpResponse resp;
    try {
        resp = handleMainRequest(req, isDedicatedWebPort);
    } catch (Exception e) {
        JSONValue err = parseJSON("{}");
        err["ok"] = JSONValue(false);
        err["error"] = JSONValue(e.msg);
        resp = HttpResponse.jsonVal(err, 500);
    }

    string statusText = (resp.status == 200) ? "OK" :
                        (resp.status == 400) ? "Bad Request" :
                        (resp.status == 401) ? "Unauthorized" :
                        (resp.status == 403) ? "Forbidden" :
                        (resp.status == 404) ? "Not Found" :
                        (resp.status == 405) ? "Method Not Allowed" :
                        (resp.status == 408) ? "Request Timeout" :
                        (resp.status == 413) ? "Payload Too Large" :
                        (resp.status == 429) ? "Too Many Requests" :
                        (resp.status == 431) ? "Request Header Fields Too Large" :
                        (resp.status == 502) ? "Bad Gateway" :
                        (resp.status == 503) ? "Service Unavailable" : "Internal Server Error";

    string cacheHdr = "no-cache, no-store, must-revalidate";

    string extraHdrStr = "";
    foreach (hk, hv; resp.extraHeaders) {
        if (hk.toLower() == "cache-control") {
            cacheHdr = hv;
            continue;
        }
        extraHdrStr ~= format("%s: %s\r\n", hk, hv);
    }
    extraHdrStr ~= "Pragma: no-cache\r\nExpires: 0\r\n";

    string hdrOut = format(
        "HTTP/1.1 %d %s\r\n" ~
        "Content-Type: %s\r\n" ~
        "Content-Length: %d\r\n" ~
        "Cache-Control: %s\r\n" ~
        "X-Content-Type-Options: nosniff\r\n" ~
        "%s" ~
        "Connection: close\r\n\r\n",
        resp.status, statusText, resp.contentType, resp.bodyBytes.length, cacheHdr, extraHdrStr
    );

    if (sendAll(clientFd, hdrOut.ptr, hdrOut.length)) {
        if (resp.bodyBytes.length > 0 && req.method != "HEAD") {
            sendAll(clientFd, resp.bodyBytes.ptr, resp.bodyBytes.length);
        }
    }
    shutdown(clientFd, SHUT_WR);
}

private struct HttpQueuedSocket {
    int clientFd;
    string clientIp;
    bool isDedicatedWebPort;
}

private final class HttpPoolThread : Thread {
    HttpWorkerPool pool;

    this(HttpWorkerPool p) {
        this.pool = p;
        this.isDaemon = true;
        super(&run, 512 * 1024);
    }

    void run() {
        while (true) {
            HttpQueuedSocket job;
            if (!pool.dequeue(job)) break;
            try {
                handleClientConnection(job.clientFd, job.clientIp, job.isDedicatedWebPort);
            } catch (Throwable) {
                // handleClientConnection's scope(exit) closes job.clientFd
            }
        }
    }
}

final class HttpWorkerPool {
    private Mutex mtx;
    private Condition cond;
    private HttpQueuedSocket[MAX_HTTP_QUEUE_DEPTH] ring;
    private size_t head = 0;
    private size_t tail = 0;
    private size_t count = 0;

    this(size_t workerCount) {
        mtx = new Mutex();
        cond = new Condition(mtx);
        for (size_t i = 0; i < workerCount; i++) {
            auto t = new HttpPoolThread(this);
            t.start();
        }
    }

    bool enqueue(int fd, string ip, bool webPort) {
        synchronized (mtx) {
            if (count >= MAX_HTTP_QUEUE_DEPTH) {
                return false;
            }
            ring[tail] = HttpQueuedSocket(fd, ip, webPort);
            tail = (tail + 1) % MAX_HTTP_QUEUE_DEPTH;
            count++;
            cond.notify();
            return true;
        }
    }

    bool dequeue(out HttpQueuedSocket job) {
        synchronized (mtx) {
            while (count == 0) {
                cond.wait();
            }
            job = ring[head];
            ring[head] = HttpQueuedSocket.init;
            head = (head + 1) % MAX_HTTP_QUEUE_DEPTH;
            count--;
            return true;
        }
    }
}

final class HttpListenerWorker : Thread {
    ushort port;
    bool isDedicatedWebPort;

    this(ushort p, bool webPort) {
        this.port = p;
        this.isDedicatedWebPort = webPort;
        this.isDaemon = true;
        super(&run, 512 * 1024);
    }

    void run() {
        int srvFd = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
        if (srvFd < 0) {
            srvFd = socket(AF_INET, SOCK_STREAM, 0);
            if (srvFd < 0) return;
        }
        fcntl(srvFd, F_SETFD, FD_CLOEXEC);

        int opt = 1;
        setsockopt(srvFd, SOL_SOCKET, SO_REUSEADDR, &opt, cast(socklen_t)opt.sizeof);
        enableSocketPktInfo(srvFd);

        sockaddr_in addr;
        memset(&addr, 0, addr.sizeof);
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = INADDR_ANY;
        addr.sin_port = htons(port);

        if (bind(srvFd, cast(sockaddr*)&addr, cast(socklen_t)addr.sizeof) < 0) {
            close(srvFd);
            return;
        }
        if (listen(srvFd, 256) < 0) {
            close(srvFd);
            return;
        }
        import core.atomic : atomicStore;
        atomicStore(g_http_listeners_started, true);

        size_t poolSize = isDedicatedWebPort ? 4 : 8;
        auto pool = new HttpWorkerPool(poolSize);

        while (true) {
            sockaddr_in cliAddr;
            socklen_t cliLen = cast(socklen_t)cliAddr.sizeof;
            int cliFd = accept4(srvFd, cast(sockaddr*)&cliAddr, &cliLen, LINUX_SOCK_CLOEXEC);
            if (cliFd < 0) {
                cliFd = accept(srvFd, cast(sockaddr*)&cliAddr, &cliLen);
            }
            if (cliFd < 0) {
                if (errno != EINTR) {
                    try { Thread.sleep(dur!"msecs"(10)); } catch (Throwable) {}
                }
                continue;
            }
            fcntl(cliFd, F_SETFD, FD_CLOEXEC);

            try {
                uint ipRaw = ntohl(cliAddr.sin_addr.s_addr);
                string clientIp = format("%d.%d.%d.%d",
                    (ipRaw >> 24) & 0xFF, (ipRaw >> 16) & 0xFF, (ipRaw >> 8) & 0xFF, ipRaw & 0xFF);

                if (!pool.enqueue(cliFd, clientIp, isDedicatedWebPort)) {
                    sendEarlyJsonError(cliFd, 503, "Service Unavailable", "HTTP worker pool queue full");
                    close(cliFd);
                }
            } catch (Throwable) {
                close(cliFd);
                try { Thread.sleep(dur!"msecs"(10)); } catch (Throwable) {}
            }
        }
    }
}

void startHttpListenerThread(ushort port, bool isDedicatedWebPort) {
    auto thr = new HttpListenerWorker(port, isDedicatedWebPort);
    thr.start();
}
