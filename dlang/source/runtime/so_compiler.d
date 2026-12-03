module runtime.so_compiler;

import core.sys.posix.dlfcn;
import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL, O_NONBLOCK;
static import core.sys.posix.unistd;
import core.sys.posix.unistd : posixCloseFd = close;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import core.sync.mutex : Mutex;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.stdc.fenv : fenv_t, fegetenv, fesetenv, feclearexcept, FE_ALL_EXCEPT;
import core.stdc.time : time_t, time;
import core.time : dur;
import core.stdc.string : strlen;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, splitLines, startsWith, endsWith, indexOf, replace, join;
import std.conv : to;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, read, remove, dirEntries, SpanMode;
import std.process : pipe, spawnProcess, wait, Config;
import std.stdio : stdin;
import std.regex : regex, matchAll;
import std.math : fabs, isNaN;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption, SocketShutdown;
import shm_gvl;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import control_loops;
import storage.schema_migrate : g_devices, g_devices_mutex, g_device_serial_mutex, ensureDevicesMutex, g_ai_models, g_ai_mutex, ensureAiMutex, g_families, FamilyDef, DeviceDef;
import scheduler : g_tasks, g_task_mutex, parseOwnedFamiliesList, resetTaskWatchdogForBlock;
import runtime.sdk_codegen;
import runtime.sandbox_exec;

public import shm_gvl : g_mech_build_dir, MECH_BUILD_DIR, ensureSecureMechBuildDir;

version (X86_64) {
    version (CRuntime_Musl) {
        enum string MECH_ABI_TAG = "x86_64_musl";
    } else {
        enum string MECH_ABI_TAG = "x86_64_glibc";
    }
} else version (AArch64) {
    version (CRuntime_Musl) {
        enum string MECH_ABI_TAG = "aarch64_musl";
    } else {
        enum string MECH_ABI_TAG = "aarch64_glibc";
    }
} else version (ARM) {
    enum string MECH_ABI_TAG = "arm_32";
} else {
    enum string MECH_ABI_TAG = "generic_linux";
}

__gshared int g_has_shared_phobos_cached = -1;

bool hasSharedPhobosLdc() {
    if (g_has_shared_phobos_cached >= 0) {
        return g_has_shared_phobos_cached == 1;
    }
    string[] candidates = [
        "/usr/lib/x86_64-linux-gnu/libphobos2-ldc-shared.so",
        "/usr/lib/aarch64-linux-gnu/libphobos2-ldc-shared.so",
        "/usr/lib/arm-linux-gnueabihf/libphobos2-ldc-shared.so",
        "/usr/lib/libphobos2-ldc-shared.so",
        "/usr/local/lib/libphobos2-ldc-shared.so",
        "/lib/libphobos2-ldc-shared.so"
    ];
    foreach (p; candidates) {
        if (exists(p)) {
            g_has_shared_phobos_cached = 1;
            return true;
        }
    }
    g_has_shared_phobos_cached = 0;
    return false;
}

string mechLdcSharedFlags() {
    string cpuFlag = "";
    string optFlag = "-O3";
    version (X86_64) {
        cpuFlag = " -mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt";
    } else version (AArch64) {
        optFlag = "-O1";
        try {
            if (exists("/proc/device-tree/model")) {
                string dt = cast(string)read("/proc/device-tree/model");
                if (dt.indexOf("Raspberry Pi 3") >= 0) {
                    cpuFlag = " -mcpu=cortex-a53";
                }
            }
        } catch (Exception) {}
    } else version (ARM) {
        // Omit -mcpu=native on 32-bit ARM
        cpuFlag = "";
        optFlag = "-O1";
    }
    string phobosFlag = hasSharedPhobosLdc() ? " -link-defaultlib-shared" : "";
    return format("%s -release -boundscheck=on%s -shared%s --relocation-model=pic", optFlag, cpuFlag, phobosFlag);
}

string mechLdcBlockFlags() {
    string cpuFlag = "";
    version (X86_64) {
        cpuFlag = " -mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt";
    }
    string phobosFlag = hasSharedPhobosLdc() ? " -link-defaultlib-shared" : "";
    return format("-O1 -boundscheck=on%s -shared%s --relocation-model=pic", cpuFlag, phobosFlag);
}

alias BlockEntryFn = extern(C) int function();

struct ParamSpecItem {
    string name;
    string var_type = "float"; // float, int, str, bool
    string default_val = "";
    string test_val = "";
    string description = "";
}

struct LogicBlock {
    string block_id = "";
    string name;
    string block_type = "DLANG"; // DLANG, DLANG_HEADER, CPP, CPP_HEADER, SHELL, SQL, JSON, JS, HTML, CSS
    string family = "GENERAL";
    string category = "GENERAL";
    string parent_block = "";
    string params_spec = "";
    string params = "";
    string params_json = "[]";
    string task_name = "NONE";
    int task_order = 10;
    string trigger_mode = "NONE";
    bool enabled = true;
    string description = "";
    string code = "";
    int current_rev = 1;
    string last_author = "admin";
    string last_run = "NEVER";
    string last_status = "IDLE";
    string last_output = "";
    double last_duration_ms = 0.0;
    long run_count = 0;
    ubyte[] compiled_blob;
    string abi_tag = "";
    string compiled_sig = ""; // SHA-256 of computeBlockCompileSignature() when compiled_blob was built
    bool allow_remote_rpc = false;
    bool faulted = false;
    string last_error = "";
    string bob_exposure = "EXCLUDED"; // "EXCLUDED" | "BOB_CALLABLE"
    int bob_min_tier = 1;             // clamped 1..2 (1=L1_OPERATOR, 2=L2_COMMAND)
    bool bob_require_confirm = false; // 5s Say-Go handshake
    string bob_spoken_alias = "";     // pipe-delimited or single spoken trigger phrase
    string execution_class = "MACHINE_ACTUATION"; // "MACHINE_ACTUATION" | "HOST_ACTION"

    // Runtime compiled state
    void* dl_handle = null;
    BlockEntryFn entry_fn = null;
    shared(int)* active_calls = null;
    string so_path = "";
    string compiled_code_hash = "";
    uint compiled_schema_gen = 0;
    uint build_gen = 0;
    bool dirty_telemetry = false;
    bool blob_dirty = false;
}

struct BlockRevision {
    long id;
    string block_name;
    int rev_num;
    string author;
    string timestamp;
    string commit_msg;
    string code;
}

__gshared LogicBlock[] g_blocks;
__gshared BlockRevision[] g_revisions;
__gshared long g_next_rev_id = 1;
__gshared Mutex g_block_mutex;
__gshared Mutex g_compile_mutex;
__gshared uint g_sdk_schema_gen = uint.max;
shared ulong g_block_id_seq = 1;

/// Advance /dev/shm/mech_gvl header.schema_gen when B.O.B. exposure metadata changes
/// so bobd re-syncs /api/bob/manifest immediately on its 10 Hz SHM poll, WITHOUT
/// invalidating cached .so handles or triggering ldc2 recompilation.
void bumpBobManifestSchemaGenOnly() nothrow {
    if (g_mech_shm is null) return;
    try {
        import core.atomic : atomicLoad, atomicOp, MemoryOrder;
        import runtime.sdk_codegen : g_sdk_schema_sig;
        uint prevGen = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        uint nextGen = atomicOp!"+="(*cast(shared(uint)*)&g_mech_shm.header.schema_gen, 1U);
        string oldGenTok = format("gen=%u", prevGen);
        string newGenTok = format("gen=%u", nextGen);
        if (g_sdk_schema_gen == prevGen) {
            g_sdk_schema_gen = nextGen;
            if (g_sdk_schema_sig.length > 0) {
                g_sdk_schema_sig = g_sdk_schema_sig.replace(oldGenTok, newGenTok);
            }
        }
        if (g_synced_shm_schema_gen == prevGen) g_synced_shm_schema_gen = nextGen;
        if (g_block_mutex !is null) {
            synchronized (g_block_mutex) {
                for (size_t i = 0; i < g_blocks.length; i++) {
                    if (g_blocks[i].compiled_schema_gen == prevGen) {
                        g_blocks[i].compiled_schema_gen = nextGen;
                        if (g_blocks[i].compiled_code_hash.length > 0) {
                            g_blocks[i].compiled_code_hash = g_blocks[i].compiled_code_hash.replace(oldGenTok, newGenTok);
                            g_blocks[i].compiled_sig = compileSigDigest(g_blocks[i].compiled_code_hash);
                        }
                    }
                }
            }
        }
    } catch (Throwable) {}
}

string generateBlockId() nothrow {
    try {
        import core.atomic : atomicOp;
        ulong seq = atomicOp!"+="(g_block_id_seq, 1UL);
        ulong ns = monotonicNs();
        ulong mix = (ns ^ (seq * 0x9E3779B97F4A7C15UL)) + 0xBF58476D1CE4E5B9UL;
        mix = (mix ^ (mix >> 30)) * 0xBF58476D1CE4E5B9UL;
        mix = (mix ^ (mix >> 27)) * 0x94D049BB133111EBUL;
        mix = mix ^ (mix >> 31);
        return format("blk_%016x", mix);
    } catch (Throwable) {
        return "blk_fallback";
    }
}

string ensureBlockId(ref LogicBlock b) nothrow {
    try {
        if (b.block_id.strip().length == 0) {
            b.block_id = generateBlockId();
        }
        return b.block_id;
    } catch (Throwable) {
        return b.block_id;
    }
}

// -------------------------------------------------------------------------
// Audit Pass 2: Time-based deferred dlclose() retirement.
// The previous 8-slot ring dlclose()d a handle as soon as 8 newer handles were
// retired. invalidateCompiledBlocksForSchemaChange("") retires EVERY block at
// once, so with > 8 blocks it unmapped .so code pages that Master Task threads
// were still executing (copied entry_fn outside g_block_mutex) -> SIGSEGV.
// Handles are now only dlclose()d after DL_RETIRE_GRACE_NS has elapsed, and
// the backing /dev/shm .so file is unlinked at the same time (tmpfs RAM leak).
// -------------------------------------------------------------------------
struct RetiredDlHandle {
    void* handle;
    string so_path;
    ulong retired_ns;
    shared(int)* active_calls;
}
enum ulong DL_RETIRE_GRACE_NS = 120_000_000_000UL; // 120 s >> worst-case scan time
__gshared RetiredDlHandle[] g_retired_dl;
__gshared Mutex g_retire_mutex;
__gshared ulong g_so_build_seq = 0; // Process-wide unique .so build sequence (guarded by g_retire_mutex)

/// Returns a process-wide unique sequence number for .so / wrapper file names so that a
/// re-hydrate (which resets LogicBlock.build_gen to 0) can never overwrite (O_TRUNC) a
/// .so file that is still mmap()ed by this process (SIGBUS on next instruction fetch).
ulong nextSoBuildSeq() nothrow {
    try {
        if (g_retire_mutex !is null) {
            synchronized (g_retire_mutex) {
                return ++g_so_build_seq;
            }
        }
    } catch (Throwable) {}
    return ++g_so_build_seq;
}

void retireDlHandle(void* h, string soPath = "", shared(int)* activeCalls = null) nothrow {
    if (h is null) return;
    try {
        if (g_retire_mutex is null) return; // Never dlclose without bookkeeping (leak > crash)
        synchronized (g_retire_mutex) {
            foreach (ref r; g_retired_dl) {
                if (r.handle is h) return;
            }
            g_retired_dl ~= RetiredDlHandle(h, soPath, monotonicNs(), activeCalls);
        }
    } catch (Throwable) {}
    sweepRetiredDlHandles();
}

/// dlclose() + unlink every retired handle whose grace period has expired AND has zero active calls.
/// Called on every retire and periodically from the main maintenance loop.
void sweepRetiredDlHandles() nothrow {
    try {
        if (g_retire_mutex is null) return;
        RetiredDlHandle[] expired;
        ulong nowNs = monotonicNs();
        synchronized (g_retire_mutex) {
            if (g_retired_dl.length == 0) return;
            RetiredDlHandle[] kept;
            foreach (r; g_retired_dl) {
                bool graceDone = (nowNs > r.retired_ns && nowNs - r.retired_ns >= DL_RETIRE_GRACE_NS);
                bool noActive = (r.active_calls is null || atomicLoad(*r.active_calls) <= 0);
                if (graceDone && noActive) expired ~= r;
                else kept ~= r;
            }
            g_retired_dl = kept;
        }
        foreach (r; expired) {
            dlclose(r.handle);
            if (r.so_path.length > 0) {
                try { if (exists(r.so_path)) remove(r.so_path); } catch (Throwable) {}
            }
        }
    } catch (Throwable) {}
}

void unloadAllBlockSos() nothrow {
    try {
        if (g_block_mutex is null) return;
        synchronized (g_block_mutex) {
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].dl_handle !is null) {
                    retireDlHandle(g_blocks[i].dl_handle, g_blocks[i].so_path, g_blocks[i].active_calls);
                    g_blocks[i].dl_handle = null;
                }
                g_blocks[i].entry_fn = null;
                g_blocks[i].active_calls = null;
                g_blocks[i].compiled_code_hash = "";
                g_blocks[i].compiled_schema_gen = 0;
                g_blocks[i].so_path = "";
            }
        }
    } catch (Throwable) {}
}

/// Remove stale libblock_* / wrap_* artifacts left in /dev/shm/mech_build by a previous
/// process instance (service restart without reboot). Safe at boot: nothing is mapped yet.
void purgeStaleBlockBuildArtifacts() nothrow {
    try {
        if (!exists(MECH_BUILD_DIR)) return;
        foreach (de; dirEntries(MECH_BUILD_DIR, SpanMode.shallow)) {
            import std.path : baseName;
            string bn = baseName(de.name);
            if (bn.startsWith("libblock_") || bn.startsWith("wrap_") ||
                bn.startsWith("libhal_") || bn.startsWith("libhalprim_") ||
                bn.startsWith("hal_profile_") || bn.startsWith("halprim_")) {
                try { remove(de.name); } catch (Throwable) {}
            }
        }
    } catch (Throwable) {}
}

/// Hex SHA-256 digest of a compile signature (persisted next to compiled_blob).
string compileSigDigest(string sig) nothrow {
    try {
        import std.digest.sha : sha256Of;
        import std.digest : toHexString;
        return toHexString(sha256Of(sig)).idup;
    } catch (Throwable) {
        return "";
    }
}

// Compile-failure backoff so a broken block assigned to a 10 ms task does not
// fork ldc2 on every scan forever (CPU starvation + /dev/shm litter).
enum ulong COMPILE_FAIL_BACKOFF_NS = 30_000_000_000UL;
struct CompileFailRecord {
    string sig_digest;
    string err;
    ulong failed_ns;
}
__gshared CompileFailRecord[string] g_compile_failures; // guarded by g_compile_mutex

void invalidateCompiledBlocksForSchemaChange(string affectedGlobal = "") {
    if (g_block_mutex is null) return;
    string cleanVar = affectedGlobal.strip();
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (cleanVar.length > 0 && g_blocks[i].code.indexOf(cleanVar) < 0) {
                continue;
            }
            if (g_blocks[i].dl_handle !is null) {
                retireDlHandle(g_blocks[i].dl_handle, g_blocks[i].so_path, g_blocks[i].active_calls);
                g_blocks[i].dl_handle = null;
            }
            g_blocks[i].entry_fn = null;
            g_blocks[i].active_calls = null;
            g_blocks[i].compiled_code_hash = "";
            g_blocks[i].compiled_schema_gen = 0;
            g_blocks[i].so_path = "";
        }
    }
}


string normalizeBlockType(string raw) {
    string u = raw.strip().toUpper();
    switch (u) {
        case "PYTHON":
        case "PYTHON3":
        case "PY":
        case "DLANG":
        case "D":
            return "DLANG";
        case "D_HEADER":
        case "DLANG_HEADER":
        case "DI":
            return "DLANG_HEADER";
        case "CPP":
        case "C++":
        case "C":
            return "CPP";
        case "CPP_HEADER":
        case "C_HEADER":
        case "HPP":
        case "H":
            return "CPP_HEADER";
        case "SHELL":
        case "SH":
        case "BASH":
            return "SHELL";
        case "SQL":
        case "SQLITE":
            return "SQL";
        case "JSON":
            return "JSON";
        case "JS":
        case "JAVASCRIPT":
        case "CLIENT_JS":
            return "JS";
        case "HTML":
            return "HTML";
        case "CSS":
            return "CSS";
        case "HOST_ACTION":
            return "HOST_ACTION";
        default:
            return "DLANG";
    }
}

string defaultDlangThermostatBlockCode(string blockName) {
    if (blockName == "serial_poller") {
        return `// Polls USB/Serial environmental sensor frame (JSON telemetry over /dev/ttyACM0)
// and updates g.temp_f, g.humidity, g.dewpoint_f, g.heat_index_f, g.pressure_hpa, and g.pressure_inhg.
serial_acm0.begin(baud);
string line = serial_acm0.readLine();
if (line.length > 2 && line[0] == '{') {
    try {
        auto j = parseJSON(line);
        if ("temperature_f" in j) g.temp_f = j["temperature_f"].floating;
        if ("humidity" in j) g.humidity = j["humidity"].floating;
        if ("dewpoint_f" in j) g.dewpoint_f = j["dewpoint_f"].floating;
        if ("heat_index_f" in j) g.heat_index_f = j["heat_index_f"].floating;
        if ("pressure_hpa" in j) g.pressure_hpa = j["pressure_hpa"].floating;
        if ("pressure_inhg" in j) g.pressure_inhg = j["pressure_inhg"].floating;
    } catch (Exception e) {}
}
if (g.temp_f <= 0.0) g.temp_f = 72.4;
if (g.humidity <= 0.0) g.humidity = 45.2;
if (g.dewpoint_f <= 0.0) g.dewpoint_f = 50.1;
if (g.heat_index_f <= 0.0) g.heat_index_f = g.temp_f;
if (g.pressure_hpa <= 0.0) g.pressure_hpa = 1013.2;
if (g.pressure_inhg <= 0.0) g.pressure_inhg = 29.92;
mech_print(format("Temp: %.2fF | RH: %.1f%% | Dew: %.2fF | Baro: %.2f inHg",
    g.temp_f, g.humidity, g.dewpoint_f, g.pressure_inhg));
`;
    }
    if (blockName == "thermostat_ctrl") {
        return `// thermostat_ctrl - H-O-A heater control with 1.0 F hysteresis deadband + high/low limit alarms
if (mech_arg_has("target_temp_f")) g.target_temp_f = target_temp_f;
if (mech_arg_has("heater_mode")) g.heater_mode = heater_mode;
double db = deadband_f > 0.0 ? deadband_f : 1.0;

long mode = g.heater_mode; // 2 = AUTO, 1 = HAND, 0 = OFF
double target = g.target_temp_f > 0.0 ? g.target_temp_f : 70.0;
double hi_lim = g.upper_limit > 0.0 ? g.upper_limit : 80.0;
double lo_lim = g.lower_limit > 0.0 ? g.lower_limit : 65.0;
double temp = g.temp_f;
bool active = g.heater_active != 0;

if (mode == 0) {
    active = false;
} else if (mode == 1) {
    active = true;
} else if (temp <= target - db) {
    active = true;
} else if (temp >= target + db) {
    active = false;
}

bool hi_alarm = (temp >= hi_lim);
bool lo_alarm = (temp <= lo_lim);

g.heater_active = active ? 1 : 0;
g.high_temp_alarm = hi_alarm ? 1 : 0;
g.low_temp_alarm = lo_alarm ? 1 : 0;

string mode_txt = (mode == 0) ? "OFF" : ((mode == 1) ? "HAND" : "AUTO");
string msg;
if (hi_alarm) {
    msg = format("HIGH TEMP ALARM %.1fF >= %.1fF%s", temp, hi_lim, mode == 1 ? " - HEATER IN HAND" : "");
} else if (lo_alarm) {
    msg = format("LOW TEMP ALARM %.1fF <= %.1fF", temp, lo_lim);
} else {
    msg = format("OK - %s | %.1fF / SP %.1fF | HEAT %s", mode_txt, temp, target, active ? "ON" : "OFF");
}
g.fault_msg = msg;
hal.sync_io();
mech_print(msg);
`;
    }
    if (blockName == "karbon_dio_ctrl") {
        return `// Callback block for pluggable FUNCTION_BLOCK DIO driver mode
int st = state != 0 ? 1 : 0;
g.last_dio_cb = format("%s:%d", channel_id, st);
mech_print(format("[KARBON_DIO] %s -> %d", channel_id, st));
`;
    }
    return `// Native Dlang Function Block
g.loop_ticks = g.loop_ticks + 1;
mech_print(format("[%s] Executed tick #%d", "` ~ blockName ~ `", g.loop_ticks));
`;
}

bool looksLikeLegacyPythonCode(string code) {
    string s = code.strip();
    if (s.startsWith("import os") || s.startsWith("def ") || s.indexOf("isinstance(params, dict)") >= 0 || s.indexOf("elif ") >= 0 || s.indexOf("except Exception") >= 0 || s.indexOf("f'{channel_id}") >= 0) {
        return true;
    }
    return false;
}


// =========================================================================
// PARAMETER SPEC PARSER
// =========================================================================

ParamSpecItem[] parseBlockParamItems(string specStr, string jsonStr) {
    ParamSpecItem[] items;
    if (jsonStr.strip().startsWith("[")) {
        try {
            auto j = parseJSON(jsonStr);
            if (j.type == JSONType.array && j.array.length > 0) {
                foreach (el; j.array) {
                    if (el.type != JSONType.object) continue;
                    ParamSpecItem it;
                    if ("name" in el && el["name"].type == JSONType.string) it.name = el["name"].str.strip();
                    if (it.name.length == 0) continue;
                    if ("var_type" in el && el["var_type"].type == JSONType.string) it.var_type = el["var_type"].str.toLower();
                    else if ("type" in el && el["type"].type == JSONType.string) it.var_type = el["type"].str.toLower();
                    if ("default_val" in el && el["default_val"].type == JSONType.string) it.default_val = el["default_val"].str;
                    else if ("default" in el && el["default"].type == JSONType.string) it.default_val = el["default"].str;
                    items ~= it;
                }
                if (items.length > 0) return items;
            }
        } catch (Exception) {}
    }

    string s = specStr.strip();
    if (s.startsWith("(") && s.endsWith(")")) s = s[1 .. $-1].strip();
    if (s.length == 0) return items;
    foreach (part; s.split(",")) {
        string pt = part.strip();
        if (pt.length == 0) continue;
        ParamSpecItem it;
        if (pt.indexOf("=") >= 0) {
            auto eqIdx = pt.indexOf("=");
            it.default_val = pt[eqIdx + 1 .. $].strip();
            pt = pt[0 .. eqIdx].strip();
            if (it.default_val.length >= 2 && ((it.default_val[0] == '\'' && it.default_val[$-1] == '\'') || (it.default_val[0] == '"' && it.default_val[$-1] == '"'))) {
                it.default_val = it.default_val[1 .. $-1];
                it.var_type = "str";
            }
        }
        if (pt.indexOf(":") >= 0) {
            auto cIdx = pt.indexOf(":");
            it.name = pt[0 .. cIdx].strip();
            it.var_type = pt[cIdx + 1 .. $].strip().toLower();
        } else {
            auto toks = pt.split();
            if (toks.length >= 2) {
                it.var_type = toks[0].toLower();
                it.name = toks[$-1].strip();
            } else {
                it.name = pt;
                if (it.var_type.length == 0) {
                    try {
                        cast(void)it.default_val.to!long;
                        it.var_type = "int";
                    } catch (Exception) {
                        try {
                            cast(void)it.default_val.to!double;
                            it.var_type = "float";
                        } catch (Exception) {
                            it.var_type = "str";
                        }
                    }
                }
            }
        }
        if (it.name.length > 0) items ~= it;
    }
    return items;
}


// =========================================================================
// DLANG & C++ SHARED LIBRARY (.so) COMPILER & HOT-RELOAD ENGINE
// =========================================================================

string[string] getReadOnlyFamiliesForBlock(const ref LogicBlock b) {
    string[string] roMap;
    if (g_task_mutex is null) return roMap;
    string blkTask = b.task_name.strip().toUpper();
    bool[string] myOwned;
    synchronized (g_task_mutex) {
        foreach (ref t; g_tasks) {
            if (t.task_name.strip().toUpper() == blkTask) {
                foreach (fam; parseOwnedFamiliesList(t.owned_families)) {
                    myOwned[fam] = true;
                }
            }
        }
        foreach (ref t; g_tasks) {
            string tName = t.task_name.strip().toUpper();
            if (tName.length == 0 || tName == blkTask) continue;
            foreach (fam; parseOwnedFamiliesList(t.owned_families)) {
                if (fam.length > 0 && (fam !in myOwned)) {
                    roMap[fam] = t.task_name;
                }
            }
        }
    }
    return roMap;
}

string buildTaskSingleWriterGuardCode(const ref LogicBlock b) {
    auto roFams = getReadOnlyFamiliesForBlock(b);
    if (roFams.length == 0 || g_mech_shm is null) return "";

    auto appendGetterAndGuard = (ref string dst, string vname, uint slotIdx, ubyte vt, string famName, string ownerTask) {
        string errMsg = format("Single-Writer Violation: Family '%s' is exclusively owned by Master Task '%s'; block '%s' (in task '%s') has read-only access to 'g.%s.%s'.",
            famName, ownerTask, b.name, b.task_name.length ? b.task_name : "NONE", famName.toLower(), vname);
        if (vt == GVL_TYPE_STR) {
            dst ~= format(`
    @property string %s()() nothrow @nogc {
        auto p = mech_gvl_get_str_slot(%d);
        if (p is null) return "";
        return cast(string)p[0 .. strlen(p)];
    }
    @property void %s(T)(T v) { static assert(false, "%s"); }
`, vname, slotIdx, vname, errMsg);
        } else if (vt == GVL_TYPE_INT) {
            dst ~= format(`
    @property long %s()() nothrow @nogc { return mech_gvl_get_int_slot(%d); }
    @property void %s(T)(T v) { static assert(false, "%s"); }
`, vname, slotIdx, vname, errMsg);
        } else if (vt == GVL_TYPE_BOOL) {
            dst ~= format(`
    @property bool %s()() nothrow @nogc { return mech_gvl_get_bool_slot(%d) != 0; }
    @property void %s(T)(T v) { static assert(false, "%s"); }
`, vname, slotIdx, vname, errMsg);
        } else {
            dst ~= format(`
    @property double %s()() nothrow @nogc { return mech_gvl_get_float_slot(%d); }
    @property void %s(T)(T v) { static assert(false, "%s"); }
`, vname, slotIdx, vname, errMsg);
        }
    };

    string guardCode = "\n// Compile-time Single-Writer Guardrails for Master Task Owned Families\n";
    synchronized (g_gvl_mutex) {
        ensureGlobalMetaRwMutex();
        g_global_meta_rwmutex.reader.lock();
        scope(exit) g_global_meta_rwmutex.reader.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;

        foreach (fid, ownerTask; roFams) {
            guardCode ~= format("private struct _MechReadOnlyFamily_%s {\n", fid);
            bool[string] famEmitted;
            // Pass 3: pass 0 = globals of THIS family, pass 1 = GENERAL fallback (never other families)
            foreach (pass; 0 .. 2) {
                for (uint i = 0; i < count; i++) {
                    string vname = g_global_meta[i].name.strip();
                    if (vname.length == 0 || isReservedSdkMember(vname) || (vname in famEmitted)) continue;
                    string gfamRo = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
                    if (pass == 0 && gfamRo != fid) continue;
                    if (pass == 1 && gfamRo != "GENERAL") continue;
                    if (pass == 1 && (vname.toLower() in famEmitted)) continue;
                    famEmitted[vname] = true;
                    appendGetterAndGuard(guardCode, vname, i, g_mech_shm.globals[i].var_type, fid, ownerTask);
                    string lowV = vname.toLower();
                    if (lowV != vname && !isReservedSdkMember(lowV) && (lowV !in famEmitted)) {
                        famEmitted[lowV] = true;
                        appendGetterAndGuard(guardCode, lowV, i, g_mech_shm.globals[i].var_type, fid, ownerTask);
                    }
                }
            }
            guardCode ~= `
    @property auto opDispatch(string member)() nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            return mixin("this." ~ low);
        } else {
            static assert(false, "Unknown Global Variable: g." ~ member);
        }
    }
    @property void opDispatch(string member, Val)(Val v) {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            mixin("this." ~ low ~ " = v;");
        } else {
            static assert(false, "Unknown Global Variable: g." ~ member);
        }
    }
}
`;
        }

        guardCode ~= "private struct _MechTaskGuardedGvl {\n    MechGvlAccessor _base;\n    alias _base this;\n";
        bool[string] topEmitted;
        foreach (fid, ownerTask; roFams) {
            string lowFid = fid.toLower();
            if (!isReservedSdkMember(lowFid) && (lowFid !in topEmitted)) {
                topEmitted[lowFid] = true;
                guardCode ~= format("    @property _MechReadOnlyFamily_%s %s()() nothrow @nogc { return _MechReadOnlyFamily_%s(); }\n", fid, lowFid, fid);
            }
            if (!isReservedSdkMember(fid) && (fid !in topEmitted)) {
                topEmitted[fid] = true;
                guardCode ~= format("    @property _MechReadOnlyFamily_%s %s()() nothrow @nogc { return _MechReadOnlyFamily_%s(); }\n", fid, fid, fid);
            }
        }
        for (uint i = 0; i < count; i++) {
            string vname = g_global_meta[i].name.strip();
            if (vname.length == 0 || isReservedSdkMember(vname)) continue;
            string gfam = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
            auto pBareRo = vname in g_name_to_slot;
            if (pBareRo is null || *pBareRo != cast(int)i) continue; // Pass 3: flat alias only if unambiguous
            if (auto pOwner = gfam in roFams) {
                if (vname !in topEmitted) {
                    topEmitted[vname] = true;
                    appendGetterAndGuard(guardCode, vname, i, g_mech_shm.globals[i].var_type, gfam, *pOwner);
                }
                string lowV = vname.toLower();
                if (lowV != vname && !isReservedSdkMember(lowV) && (lowV !in topEmitted)) {
                    topEmitted[lowV] = true;
                    appendGetterAndGuard(guardCode, lowV, i, g_mech_shm.globals[i].var_type, gfam, *pOwner);
                }
            }
        }
        guardCode ~= "}\nprivate enum g = _MechTaskGuardedGvl();\n";
    }
    return guardCode;
}

private bool _isWatchdogIdentChar(char c) pure nothrow @nogc {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

private size_t _skipWsAndComments(string s, size_t pos, bool isCpp) pure nothrow @nogc {
    size_t i = pos;
    while (i < s.length) {
        char c = s[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            i++;
            continue;
        }
        if (i + 1 < s.length && c == '/' && s[i + 1] == '/') {
            i += 2;
            while (i < s.length && s[i] != '\n') i++;
            continue;
        }
        if (i + 1 < s.length && c == '/' && s[i + 1] == '*') {
            i += 2;
            while (i + 1 < s.length && !(s[i] == '*' && s[i + 1] == '/')) i++;
            if (i + 1 < s.length) i += 2; else i = s.length;
            continue;
        }
        if (!isCpp && i + 1 < s.length && c == '/' && s[i + 1] == '+') {
            int depth = 1;
            i += 2;
            while (i + 1 < s.length && depth > 0) {
                if (s[i] == '/' && s[i + 1] == '+') { depth++; i += 2; }
                else if (s[i] == '+' && s[i + 1] == '/') { depth--; i += 2; }
                else i++;
            }
            if (depth > 0) i = s.length;
            continue;
        }
        break;
    }
    return i;
}

private size_t _skipStringOrCharLiteral(string s, size_t pos, bool isCpp) pure nothrow @nogc {
    if (pos >= s.length) return pos;
    char q = s[pos];
    if (!isCpp && q == '`') {
        size_t i = pos + 1;
        while (i < s.length && s[i] != '`') i++;
        return i < s.length ? i + 1 : s.length;
    }
    if (!isCpp && (q == 'r' || q == 'x') && pos + 1 < s.length && s[pos + 1] == '"') {
        size_t i = pos + 2;
        while (i < s.length && s[i] != '"') i++;
        return i < s.length ? i + 1 : s.length;
    }
    if (q == '"' || q == '\'') {
        size_t i = pos + 1;
        while (i < s.length) {
            if (s[i] == '\\') {
                i += (i + 1 < s.length) ? 2 : 1;
                continue;
            }
            if (s[i] == q) return i + 1;
            i++;
        }
        return s.length;
    }
    return pos + 1;
}

private size_t _findMatchingParen(string s, size_t openIdx, bool isCpp) pure nothrow @nogc {
    if (openIdx >= s.length || s[openIdx] != '(') return s.length;
    int depth = 1;
    size_t i = openIdx + 1;
    while (i < s.length && depth > 0) {
        size_t ws = _skipWsAndComments(s, i, isCpp);
        if (ws > i) { i = ws; continue; }
        if (i >= s.length) break;
        char c = s[i];
        if (c == '"' || c == '\'' || (!isCpp && c == '`') ||
            (!isCpp && (c == 'r' || c == 'x') && i + 1 < s.length && s[i + 1] == '"')) {
            i = _skipStringOrCharLiteral(s, i, isCpp);
            continue;
        }
        if (c == '(') depth++;
        else if (c == ')') {
            depth--;
            if (depth == 0) return i;
        }
        i++;
    }
    return s.length;
}

private bool _condHasBareAssign(string cond, bool isCpp) pure nothrow @nogc {
    size_t i = 0;
    while (i < cond.length) {
        size_t ws = _skipWsAndComments(cond, i, isCpp);
        if (ws > i) { i = ws; continue; }
        if (i >= cond.length) break;
        char c = cond[i];
        if (c == '"' || c == '\'' || (!isCpp && c == '`') ||
            (!isCpp && (c == 'r' || c == 'x') && i + 1 < cond.length && cond[i + 1] == '"')) {
            i = _skipStringOrCharLiteral(cond, i, isCpp);
            continue;
        }
        if (c == '=') {
            char prev = (i > 0) ? cond[i - 1] : 0;
            char next = (i + 1 < cond.length) ? cond[i + 1] : 0;
            if (prev != '=' && prev != '!' && prev != '<' && prev != '>' && next != '=' && next != '>') {
                return true;
            }
        }
        i++;
    }
    return false;
}

/// Injects cooperative `_mechCheckWatchdog();` checks into every runtime loop construct
/// (`while`, `for`, `foreach`, `foreach_reverse`, `do-while`, and `goto`) while skipping
/// comments, string/char literals, preprocessor directives, and D `static foreach`.
string injectLoopWatchdogChecks(string code, bool isCpp = false) {
    if (code.length == 0) return code;
    char[] outBuf;
    outBuf.reserve(code.length + 256);
    int braceDepth = 0;
    int[256] doBraceCount;
    int[256] doBracelessCount;
    string prevWord = "";
    char prevNonWs = 0;

    size_t i = 0;
    while (i < code.length) {
        char c = code[i];
        // Line/block/nested comments
        if (i + 1 < code.length && c == '/' && (code[i + 1] == '/' || code[i + 1] == '*' || (!isCpp && code[i + 1] == '+'))) {
            size_t nextI = _skipWsAndComments(code, i, isCpp);
            outBuf ~= code[i .. nextI];
            i = nextI;
            continue;
        }
        // Preprocessor lines in C++
        if (isCpp && c == '#' && (prevNonWs == 0 || prevNonWs == '\n' || code[i == 0 ? 0 : i - 1] == '\n' || code[i == 0 ? 0 : i - 1] == ' ' || code[i == 0 ? 0 : i - 1] == '\t')) {
            size_t j = i;
            while (j < code.length) {
                if (code[j] == '\\' && j + 1 < code.length && code[j + 1] == '\n') { j += 2; continue; }
                if (code[j] == '\n') { j++; break; }
                j++;
            }
            outBuf ~= code[i .. j];
            i = j;
            continue;
        }
        // String / char literals
        if (c == '"' || c == '\'' || (!isCpp && c == '`') ||
            (!isCpp && (c == 'r' || c == 'x') && i + 1 < code.length && code[i + 1] == '"')) {
            size_t endLit = _skipStringOrCharLiteral(code, i, isCpp);
            outBuf ~= code[i .. endLit];
            prevNonWs = '"';
            prevWord = "";
            i = endLit;
            continue;
        }
        if (c == '{') {
            if (braceDepth < 254) braceDepth++;
            outBuf ~= c;
            prevNonWs = c;
            prevWord = "";
            i++;
            continue;
        }
        if (c == '}') {
            if (braceDepth > 0) braceDepth--;
            outBuf ~= c;
            prevNonWs = c;
            prevWord = "";
            i++;
            continue;
        }
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            outBuf ~= c;
            i++;
            continue;
        }
        if (_isWatchdogIdentChar(c) && !(c >= '0' && c <= '9')) {
            size_t wEnd = i + 1;
            while (wEnd < code.length && _isWatchdogIdentChar(code[wEnd])) wEnd++;
            string word = code[i .. wEnd];
            bool memberDot = (prevNonWs == '.');

            if (!memberDot && word == "do") {
                size_t afterDo = _skipWsAndComments(code, wEnd, isCpp);
                if (afterDo < code.length && code[afterDo] == '{') {
                    doBraceCount[braceDepth]++;
                    outBuf ~= code[i .. afterDo + 1];
                    outBuf ~= " _mechCheckWatchdog();";
                    if (braceDepth < 254) braceDepth++;
                    prevNonWs = '{';
                    prevWord = "";
                    i = afterDo + 1;
                    continue;
                } else {
                    doBracelessCount[braceDepth]++;
                    outBuf ~= word;
                    prevNonWs = 'o';
                    prevWord = word;
                    i = wEnd;
                    continue;
                }
            }

            if (!memberDot && word == "while") {
                size_t openP = _skipWsAndComments(code, wEnd, isCpp);
                if (openP < code.length && code[openP] == '(') {
                    size_t closeP = _findMatchingParen(code, openP, isCpp);
                    if (closeP < code.length) {
                        size_t afterP = _skipWsAndComments(code, closeP + 1, isCpp);
                        if (afterP < code.length && code[afterP] == ';' && doBraceCount[braceDepth] > 0) {
                            doBraceCount[braceDepth]--;
                            outBuf ~= code[i .. afterP + 1];
                            prevNonWs = ';';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        if (afterP < code.length && code[afterP] == ';' && doBracelessCount[braceDepth] > 0) {
                            doBracelessCount[braceDepth]--;
                            string cond = code[openP + 1 .. closeP];
                            outBuf ~= code[i .. openP + 1];
                            outBuf ~= "_mechWdTrue() && (" ~ cond ~ ")";
                            outBuf ~= code[closeP .. afterP + 1];
                            prevNonWs = ';';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        if (afterP < code.length && code[afterP] == '{') {
                            outBuf ~= code[i .. afterP + 1];
                            outBuf ~= " _mechCheckWatchdog();";
                            if (braceDepth < 254) braceDepth++;
                            prevNonWs = '{';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        if (afterP < code.length && code[afterP] == ';') {
                            outBuf ~= code[i .. closeP + 1];
                            outBuf ~= " { _mechCheckWatchdog(); }";
                            prevNonWs = '}';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        string cond = code[openP + 1 .. closeP];
                        if (!_condHasBareAssign(cond, isCpp) && cond.strip().length > 0) {
                            outBuf ~= code[i .. openP + 1];
                            outBuf ~= "_mechWdTrue() && (" ~ cond ~ ")";
                            outBuf ~= ')';
                            prevNonWs = ')';
                            prevWord = "";
                            i = closeP + 1;
                            continue;
                        }
                    }
                }
            }

            if (!memberDot && (word == "for" || (!isCpp && prevWord != "static" && (word == "foreach" || word == "foreach_reverse")))) {
                size_t openP = _skipWsAndComments(code, wEnd, isCpp);
                if (openP < code.length && code[openP] == '(') {
                    size_t closeP = _findMatchingParen(code, openP, isCpp);
                    if (closeP < code.length) {
                        size_t afterP = _skipWsAndComments(code, closeP + 1, isCpp);
                        if (afterP < code.length && code[afterP] == '{') {
                            outBuf ~= code[i .. afterP + 1];
                            outBuf ~= " _mechCheckWatchdog();";
                            if (braceDepth < 254) braceDepth++;
                            prevNonWs = '{';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        if (afterP < code.length && code[afterP] == ';') {
                            outBuf ~= code[i .. closeP + 1];
                            outBuf ~= " { _mechCheckWatchdog(); }";
                            prevNonWs = '}';
                            prevWord = "";
                            i = afterP + 1;
                            continue;
                        }
                        if (word == "for") {
                            // Braceless `for (init; cond; step) stmt;` -> inject `_mechWdTrue()` into `cond`
                            string hdr = code[openP + 1 .. closeP];
                            ptrdiff_t s1 = -1, s2 = -1;
                            int pDepth = 0;
                            for (size_t k = 0; k < hdr.length; k++) {
                                size_t kw = _skipWsAndComments(hdr, k, isCpp);
                                if (kw > k) { k = kw - 1; continue; }
                                char hc = hdr[k];
                                if (hc == '"' || hc == '\'' || (!isCpp && hc == '`')) {
                                    k = _skipStringOrCharLiteral(hdr, k, isCpp) - 1;
                                    continue;
                                }
                                if (hc == '(' || hc == '[' || hc == '{') pDepth++;
                                else if (hc == ')' || hc == ']' || hc == '}') pDepth--;
                                else if (hc == ';' && pDepth == 0) {
                                    if (s1 < 0) s1 = cast(ptrdiff_t)k;
                                    else if (s2 < 0) { s2 = cast(ptrdiff_t)k; break; }
                                }
                            }
                            if (s1 >= 0 && s2 > s1) {
                                string initPart = hdr[0 .. cast(size_t)s1];
                                string condPart = hdr[cast(size_t)s1 + 1 .. cast(size_t)s2];
                                string stepPart = hdr[cast(size_t)s2 + 1 .. $];
                                if (condPart.strip().length == 0) {
                                    outBuf ~= code[i .. openP + 1] ~ initPart ~ "; _mechWdTrue();" ~ stepPart ~ ")";
                                    prevNonWs = ')';
                                    prevWord = "";
                                    i = closeP + 1;
                                    continue;
                                } else if (!_condHasBareAssign(condPart, isCpp)) {
                                    outBuf ~= code[i .. openP + 1] ~ initPart ~ "; _mechWdTrue() && (" ~ condPart ~ ");" ~ stepPart ~ ")";
                                    prevNonWs = ')';
                                    prevWord = "";
                                    i = closeP + 1;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }

            if (!memberDot && word == "goto" && prevWord != "asm" && prevWord != "__asm" && prevWord != "__asm__") {
                size_t semi = wEnd;
                while (semi < code.length && code[semi] != ';' && code[semi] != '{' && code[semi] != '}') semi++;
                if (semi < code.length && code[semi] == ';') {
                    outBuf ~= "{ _mechCheckWatchdog(); " ~ code[i .. semi + 1] ~ " }";
                    prevNonWs = '}';
                    prevWord = "";
                    i = semi + 1;
                    continue;
                }
            }

            outBuf ~= word;
            prevNonWs = word[$ - 1];
            prevWord = word;
            i = wEnd;
            continue;
        }

        outBuf ~= c;
        prevNonWs = c;
        if (c == ';' || c == ':' || c == ',' || c == '(' || c == ')') prevWord = "";
        i++;
    }
    return cast(string)outBuf;
}

string buildDlangWrapperSource(ref LogicBlock b, out string[] extraHeaderFiles) {
    extraHeaderFiles = [];
    string[] headerImports;
    string allHeaderCode = "";
    synchronized (g_block_mutex) {
        foreach (ref hb; g_blocks) {
            if (normalizeBlockType(hb.block_type) == "DLANG_HEADER") {
                string hName = hb.name.strip().toLower();
                if (hName.length > 0) {
                    headerImports ~= format("public import %s;", hName);
                    string hFile = format("%s/%s.d", MECH_BUILD_DIR, hName);
                    if (exists(hFile)) extraHeaderFiles ~= hFile;
                    allHeaderCode ~= "\n" ~ hb.code;
                }
            }
        }
    }

    string[] topImports;
    string[] bodyLines;
    foreach (line; b.code.splitLines()) {
        string tr = line.strip();
        if (tr.startsWith("module ")) continue;
        if (tr.startsWith("import ") && tr.endsWith(";")) {
            topImports ~= tr;
        } else if (tr.startsWith("include ") || tr.startsWith("#include ")) {
            // Convert `include "obd_utils";` to `import obd_utils;`
            string clean = tr.replace("#include", "").replace("include", "").replace(";", "").replace("\"", "").replace("'", "").replace(".d", "").replace(".di", "").strip();
            if (clean.length > 0) {
                topImports ~= format("import %s;", clean);
            }
        } else {
            bodyLines ~= line;
        }
    }

    // Conditionally import Phobos modules only when referenced by user code or headers
    string combinedSrc = b.code ~ allHeaderCode;
    auto hasAnyToken = (string[] toks) {
        foreach (tk; toks) {
            if (combinedSrc.indexOf(tk) >= 0) return true;
        }
        return false;
    };
    if (hasAnyToken(["parseJSON", "JSONValue", "JSONType", "std.json", "db.query", "db.push"])) {
        topImports = ["import std.json;"] ~ topImports;
    }
    if (hasAnyToken(["format(", "sformat(", "std.format"])) {
        topImports = ["import std.format;"] ~ topImports;
    }
    if (hasAnyToken(["to!", "std.conv"])) {
        topImports = ["import std.conv;"] ~ topImports;
    }
    if (hasAnyToken([".strip", ".toLower", ".toUpper", ".split", ".indexOf", ".startsWith", ".endsWith", ".replace", ".join", ".chomp", "toStringz", "fromStringz", "std.string"])) {
        topImports = ["import std.string;"] ~ topImports;
    }
    if (hasAnyToken(["sin(", "cos(", "tan(", "asin(", "acos(", "atan", "sqrt(", "abs(", "fabs(", "pow(", "exp(", "log(", "floor(", "ceil(", "round(", "fmin(", "fmax(", "isNaN", "PI", "std.math"])) {
        topImports = ["import std.math;"] ~ topImports;
    }
    if (hasAnyToken(["min(", "max(", "clamp(", "sort", "filter", "canFind", "countUntil", "std.algorithm"])) {
        topImports = ["import std.algorithm;"] ~ topImports;
    }
    if (hasAnyToken(["appender", ".array", "std.array"])) {
        topImports = ["import std.array;"] ~ topImports;
    }

    // Generate typed parameter local bindings
    string paramInitCode = "";
    auto pItems = parseBlockParamItems(b.params_spec.length ? b.params_spec : b.params, b.params_json);
    foreach (idx, pit; pItems) {
        string pName = pit.name.strip();
        if (pName.length == 0) continue;
        string vt = pit.var_type.toLower();
        if (vt == "int") {
            long defV = 0;
            try { defV = cast(long)pit.default_val.to!double; } catch (Exception) {}
            paramInitCode ~= format("    long %s = mech_arg_int(\"%s\", %d, %dL);\n", pName, pName, idx, defV);
        } else if (vt == "str") {
            string defS = pit.default_val.replace("\"", "\\\"");
            paramInitCode ~= format("    string %s = _mechFromStrz(mech_arg_str(\"%s\", %d, \"%s\"));\n", pName, pName, idx, defS);
        } else if (vt == "bool") {
            long defB = (pit.default_val.toLower() == "true" || pit.default_val == "1") ? 1 : 0;
            paramInitCode ~= format("    bool %s = mech_arg_int(\"%s\", %d, %dL) != 0;\n", pName, pName, idx, defB);
        } else {
            double defF = 0.0;
            try { defF = pit.default_val.to!double; } catch (Exception) {}
            paramInitCode ~= format("    double %s = mech_arg_float(\"%s\", %d, %g);\n", pName, pName, idx, defF);
        }
    }

    string guardCode = buildTaskSingleWriterGuardCode(b);
    string rawUserBody = bodyLines.join("\n");
    string userBody = injectLoopWatchdogChecks(rawUserBody, false);
    if (rawUserBody.indexOf("mech_block_entry") >= 0) {
        return format("module block_%s;\npublic import mech_sdk;\n%s\n%s\n%s\n%s\n",
            b.name, headerImports.join("\n"), topImports.join("\n"), guardCode, userBody);
    }

    return format(`module block_%s;
public import mech_sdk;
%s
%s
%s
export extern(C) int mech_block_entry() {
    try {
        _mechCheckWatchdog();
%s
%s
        return 0;
    } catch (_MechWatchdogAbort) {
        return -9992;
    } catch (Throwable e) {
        if (mech_watchdog_poll() != 0 || e.msg == "WATCHDOG_TIMEOUT") return -9992;
        mech_print("RUNTIME FAULT: " ~ e.classinfo.name ~ " (" ~ e.msg ~ ")");
        return 1;
    }
}
`, b.name, headerImports.join("\n"), topImports.join("\n"), guardCode, paramInitCode, userBody);
}

string buildCppWrapperSource(ref LogicBlock b) {
    string[] extraHeaders;
    synchronized (g_block_mutex) {
        foreach (ref hb; g_blocks) {
            if (normalizeBlockType(hb.block_type) == "CPP_HEADER") {
                extraHeaders ~= format(`#include "%s.hpp"`, hb.name.strip().toLower());
            }
        }
    }
    string checkedBody = injectLoopWatchdogChecks(b.code, true);
    if (b.code.indexOf("mech_block_entry") >= 0) {
        return format("#include \"mech_sdk.hpp\"\n%s\n%s\n", extraHeaders.join("\n"), checkedBody);
    }
    return format(`#include "mech_sdk.hpp"
%s

extern "C" int mech_block_entry() {
    try {
        _mechCheckWatchdog();
%s
        return 0;
    } catch (const _MechWatchdogAbort&) {
        return -9992;
    } catch (...) {
        if (mech_watchdog_poll() != 0) return -9992;
        mech_block_print("RUNTIME FAULT: Unhandled C++ exception");
        return 1;
    }
}
`, extraHeaders.join("\n"), checkedBody);
}

string computeBlockCompileSignature(ref LogicBlock b) {
    string bt = normalizeBlockType(b.block_type);
    string[] hdrParts;
    synchronized (g_block_mutex) {
        foreach (ref hb; g_blocks) {
            string hbt = normalizeBlockType(hb.block_type);
            if (hbt == "DLANG_HEADER" || hbt == "CPP_HEADER") {
                hdrParts ~= hb.name.strip().toLower() ~ ":" ~ hb.code.strip();
            }
        }
    }
    string[] usedGvlParts;
    if (g_mech_shm !is null) {
        synchronized (g_gvl_mutex) {
            ensureGlobalMetaRwMutex();
            g_global_meta_rwmutex.reader.lock();
            scope(exit) g_global_meta_rwmutex.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            string lowCode = b.code.toLower();
            bool usesBundles = (lowCode.indexOf("bundles.") >= 0 || lowCode.indexOf("fb_bundleaxis") >= 0 ||
                                lowCode.indexOf("fb_cylinder") >= 0 || lowCode.indexOf("fb_primemover") >= 0 ||
                                lowCode.indexOf("fb_loop") >= 0);
            for (uint i = 0; i < count; i++) {
                string gname = g_global_meta[i].name;
                string gfam  = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
                bool bundleSlotMatch = usesBundles && (gfam == "AXIS" || gfam == "CYL" || gfam == "MOVER" || gfam == "LOOP");
                if (gname.length > 0 && (bundleSlotMatch || lowCode.indexOf(gname.toLower()) >= 0)) {
                    usedGvlParts ~= format("%s:%u:%s:%s:%s", gname, i, g_global_meta[i].var_type_str, gfam, g_global_meta[i].writer_owner);
                }
            }
        }
    }
    string[] roParts;
    auto roFams = getReadOnlyFamiliesForBlock(b);
    foreach (k, v; roFams) {
        roParts ~= k ~ "->" ~ v;
    }
    string blkVerIdent = sanitizeBlockVersionIdent(b.name);
    string sdkSig      = computeSdkSchemaSignature();
    return format("%s|sdk_v20|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s",
        MECH_ABI_TAG,
        bt,
        blkVerIdent,
        sdkSig,
        b.task_name.strip().toUpper(),
        roParts.join(","),
        usedGvlParts.join(","),
        b.params_spec.strip(),
        b.params_json.strip(),
        b.code.strip(),
        hdrParts.join("||")
    );
}

private bool hasAnyRawMotionAxisArmedNogc(const(MechShmLayout)* shm) nothrow @nogc {
    if (shm is null) return false;
    import core.atomic : MemoryOrder;
    uint ng = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (ng > MECH_MAX_GLOBALS) ng = cast(uint)MECH_MAX_GLOBALS;
    for (uint i = 0; i < ng; ++i) {
        const(ShmVarSlot)* s = &shm.globals[i];
        const(char)[] fam = shmFixedCStrSlice(s.family);
        if (!shmAsciiEqualsCI(fam, "MOTION") && !shmAsciiEqualsCI(fam, "AXIS")) continue;
        const(char)[] nm = shmFixedCStrSlice(s.name);
        if (nm.length >= 7) {
            bool isEnableSuffix = false;
            if (nm.length >= 7 && shmAsciiEqualsCI(nm[$ - 7 .. $], ".Enable")) isEnableSuffix = true;
            else if (nm.length >= 8 && shmAsciiEqualsCI(nm[$ - 8 .. $], ".Enabled")) isEnableSuffix = true;
            else if (nm.length >= 10 && shmAsciiEqualsCI(nm[$ - 10 .. $], ".IsEnabled")) isEnableSuffix = true;
            if (isEnableSuffix && shmReadSlotBool(s) != 0) return true;
        }
    }
    return false;
}

/// Gate native `.so` compilation, `dlopen()`, and hot-swapping:
/// Forbidden if `FAULT_NATIVE_MEM_TRAP` is latched, if any physical motion axis is armed,
/// or if controller is in active `LIVE_HW` `RUN` mode with cyclic threads or physical outputs active.
bool canCompileOrLoadNativeSo(out string errCode, out string errReason) nothrow {
    errCode = "";
    errReason = "";
    if (isNativeMemTrapLatched()) {
        errCode = "FAULT_NATIVE_MEM_TRAP";
        errReason = "FAULT_NATIVE_MEM_TRAP: Process memory tainted by synchronous native .so signal; restart daemon";
        return false;
    }
    import runtime.sim_backplane : isSimModeActive;
    if (isSimModeActive(g_mech_shm)) {
        return true;
    }
    import runtime.axis_supervisor : hasAnyArmedSupervisedAxis;
    import runtime.equipment_bundles : hasAnyArmedEquipmentBundle;
    if (hasAnyArmedSupervisedAxis() || hasAnyArmedEquipmentBundle() || hasAnyRawMotionAxisArmedNogc(g_mech_shm)) {
        errCode = "SO_LOCKOUT_AXIS_ARMED";
        errReason = "SO_LOCKOUT_AXIS_ARMED: Native .so compile/dlopen/hot-swap forbidden while physical motion axis is armed (disarm axes & enter STOP/PROGRAM mode)";
        return false;
    }
    import scheduler : g_cyclic_enabled, g_safe_mode, hasActiveCyclicTaskThreadsNogc;
    import hal.hal_core : hasAnyEnergizedPhysicalOutputNogc;
    if (g_cyclic_enabled && !g_safe_mode &&
        (hasActiveCyclicTaskThreadsNogc() || hasAnyEnergizedPhysicalOutputNogc(g_mech_shm))) {
        errCode = "SO_LOCKOUT_ACTIVE_RUN";
        errReason = "SO_LOCKOUT_ACTIVE_RUN: Native .so compile/dlopen/hot-swap forbidden while controller is in active RUN mode with physical outputs enabled (enter STOP/PROGRAM mode first)";
        return false;
    }
    return true;
}

/// Reject shell metacharacters, response files (`@`), path traversal (`..`), and code-executing compiler plugins/link flags.
bool validateSafeCompilerArgs(const(string)[] cmdArgs, out string rejectReason) pure nothrow {
    rejectReason = "";
    if (cmdArgs.length == 0) {
        rejectReason = "Empty compiler argument vector";
        return false;
    }
    string prog = cmdArgs[0];
    bool allowedProg = (prog == "ldc2" || prog == "g++" || prog == "timeout" ||
                        prog == "/usr/bin/timeout" || prog == "/bin/timeout");
    if (!allowedProg) {
        rejectReason = "Disallowed compiler executable: " ~ prog;
        return false;
    }
    if ((prog == "timeout" || prog.endsWith("/timeout")) && cmdArgs.length >= 3) {
        string subProg = cmdArgs[2];
        if (subProg != "ldc2" && subProg != "g++") {
            rejectReason = "Disallowed compiler target under timeout: " ~ subProg;
            return false;
        }
    }
    foreach (arg; cmdArgs) {
        if (arg.length == 0) {
            rejectReason = "Empty compiler flag prohibited";
            return false;
        }
        if (arg[0] == '@') {
            rejectReason = "Response-file indirection (@file) prohibited";
            return false;
        }
        foreach (char c; arg) {
            if (c == '\0' || c == '\r' || c == '\n' || c == '`' || c == ';' || c == '|' || c == '&' || c == '$') {
                rejectReason = "Unsafe control/shell character in compiler argument";
                return false;
            }
        }
        if (arg.indexOf("..") >= 0) {
            rejectReason = "Relative path traversal ('..') prohibited in compiler argument";
            return false;
        }
        char[] lowBuf = new char[](arg.length);
        for (size_t k = 0; k < arg.length; ++k) {
            char ch = arg[k];
            lowBuf[k] = (ch >= 'A' && ch <= 'Z') ? cast(char)(ch + 32) : ch;
        }
        string low = cast(string)lowBuf;
        if (low.startsWith("-fplugin") || low.startsWith("-plugin") ||
            low.startsWith("--plugin") || low.startsWith("-specs") ||
            low.startsWith("-wrapper") || low.startsWith("-imacros") ||
            low == "-include" || low.startsWith("-include=") ||
            low.startsWith("-wl,-init") || low.startsWith("-wl,-fini") ||
            low.startsWith("-wl,--defsym") || low == "-xlinker" ||
            low.startsWith("-b/") || low == "-b") {
            rejectReason = "Unsafe compiler plugin/linker flag prohibited: " ~ arg;
            return false;
        }
    }
    return true;
}

/// Invoke `ldc2` or `g++` strictly via `spawnProcess` argument array (`Config.none`, zero `/bin/sh` interpolation).
bool runSafeCompilerSubprocess(const(string)[] cmdArgs, out int exitStatus, out string combinedOut) {
    exitStatus = -1;
    combinedOut = "";
    string badFlagReason;
    if (!validateSafeCompilerArgs(cmdArgs, badFlagReason)) {
        combinedOut = "COMPILER_SECURITY_REJECT: " ~ badFlagReason;
        return false;
    }
    auto pOut = pipe();
    auto pid = spawnProcess(cmdArgs, stdin, pOut.writeEnd, pOut.writeEnd, null, Config.none);
    pOut.writeEnd.close();
    scope(exit) pOut.readEnd.close();

    char[] accum;
    ubyte[4096] chunk = void;
    for (;;) {
        auto sl = pOut.readEnd.rawRead(chunk[]);
        if (sl.length == 0) break;
        if (accum.length < 262_144) {
            accum ~= cast(const(char)[])sl;
        }
    }
    exitStatus = wait(pid);
    combinedOut = cast(string)accum;
    return exitStatus == 0;
}

bool hydrateBlockFromCachedBlob(ref LogicBlock b) {
    string bt = normalizeBlockType(b.block_type);
    if (bt != "DLANG" && bt != "CPP") return false;
    if (b.compiled_blob.length == 0 || b.abi_tag != MECH_ABI_TAG) return false;
    string lockCode, lockErr;
    if (!canCompileOrLoadNativeSo(lockCode, lockErr)) return false;
    try {
        // Audit Pass 2: A cached .so has GVL slot indices baked into its machine code.
        // Slot indices are re-assigned on every boot (hydrate order: non-int types first,
        // then rowid), so adding/deleting a global between compile and power-cut silently
        // shifts indices and the cached block would read/write the WRONG variables
        // (e.g. drive heater_relay from a setpoint slot). Only load the blob if its
        // persisted compile signature (which encodes name:slot:type for every used
        // global, task ownership, params, code, headers) still matches exactly.
        string sig = computeBlockCompileSignature(b);
        string sigDigest = compileSigDigest(sig);
        if (b.compiled_sig.length == 0 || sigDigest.length == 0 || b.compiled_sig != sigDigest) {
            return false; // Stale/unknown layout -> force a fresh ldc2 compile on first scan
        }
        string buildDir = ensureSecureMechBuildDir();
        b.build_gen++;
        string soPath = format("%s/libblock_%s_%d.so", buildDir, b.name, nextSoBuildSeq());
        // Write to a temp file then rename(): never O_TRUNC an inode that might be mmap()ed
        string tmpPath = soPath ~ ".tmp";
        write(tmpPath, b.compiled_blob);
        import std.file : rename;
        rename(tmpPath, soPath);
        void* h = dlopen(soPath.toStringz(), RTLD_NOW | RTLD_LOCAL);
        if (h is null) {
            try { remove(soPath); } catch (Exception) {}
            return false;
        }
        auto fn = cast(BlockEntryFn)dlsym(h, "mech_block_entry");
        if (fn is null) {
            dlclose(h);
            try { remove(soPath); } catch (Exception) {}
            return false;
        }
        b.dl_handle = h;
        b.entry_fn = fn;
        b.active_calls = new shared(int)(0);
        b.so_path = soPath;
        b.compiled_code_hash = sig;
        b.compiled_schema_gen = (g_mech_shm !is null) ? g_mech_shm.header.schema_gen : 0;
        return true;
    } catch (Exception) {
        return false;
    }
}

/// Remove a compile's wrapper source and ldc2's leftover object file (libblock_X_N.o).
void removeCompileScratchFiles(string srcPath, string soPath) nothrow {
    try { if (srcPath.length > 0 && exists(srcPath)) remove(srcPath); } catch (Throwable) {}
    try {
        string objPath = soPath.length > 3 ? soPath[0 .. $ - 3] ~ ".o" : "";
        if (objPath.length > 0 && exists(objPath)) remove(objPath);
    } catch (Throwable) {}
}

bool compileNativeBlock(ref LogicBlock b, out string compileErr, bool bypassBackoff = false) {
    if (g_compile_mutex is null) g_compile_mutex = newPiMutex();
    synchronized (g_compile_mutex) {
    compileErr = "";
    string bt = normalizeBlockType(b.block_type);
    if (bt == "DLANG_HEADER" || bt == "CPP_HEADER") {
        emitSharedHeaderFiles();
        generateMechSdkFiles(true);
        invalidateCompiledBlocksForSchemaChange();
        b.last_status = "OK";
        b.last_output = format("Updated shared header %s in %s", b.name, MECH_BUILD_DIR);
        return true;
    }
    if (bt == "CSS" || bt == "JS" || bt == "HTML") {
        b.last_status = "OK";
        b.last_output = format("Web asset block saved and live at /_mech/block/%s", b.name);
        return true;
    }
    if (bt != "DLANG" && bt != "CPP") {
        return true;
    }

    {
        string lockCode, lockErr;
        if (!canCompileOrLoadNativeSo(lockCode, lockErr)) {
            compileErr = lockErr;
            b.last_status = "FAULT";
            b.last_output = lockErr;
            b.last_error  = lockErr;
            return false;
        }
    }

    scanAndAutoRegisterGlobals(b.code);
    generateMechSdkFiles(false);

    string sig = computeBlockCompileSignature(b);
    uint curSchemaGen = (g_mech_shm !is null) ? g_mech_shm.header.schema_gen : 0;
    if (b.entry_fn !is null && b.dl_handle !is null && b.so_path.length > 0 && exists(b.so_path) &&
        b.compiled_code_hash == sig && b.compiled_schema_gen == curSchemaGen) {
        b.last_status = "OK";
        if (b.last_output.length == 0) b.last_output = "OK";
        return true;
    }

    // Check if another thread already compiled this block while we waited for g_compile_mutex
    synchronized (g_block_mutex) {
        string cleanName = b.name.strip().toLower();
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (g_blocks[i].name.toLower() == cleanName) {
                if (g_blocks[i].entry_fn !is null && g_blocks[i].dl_handle !is null &&
                    g_blocks[i].so_path.length > 0 && exists(g_blocks[i].so_path) &&
                    g_blocks[i].compiled_code_hash == sig &&
                    g_blocks[i].compiled_schema_gen == curSchemaGen) {
                    b.dl_handle = g_blocks[i].dl_handle;
                    b.entry_fn = g_blocks[i].entry_fn;
                    b.active_calls = g_blocks[i].active_calls;
                    b.so_path = g_blocks[i].so_path;
                    b.compiled_code_hash = g_blocks[i].compiled_code_hash;
                    b.compiled_schema_gen = g_blocks[i].compiled_schema_gen;
                    b.compiled_blob = g_blocks[i].compiled_blob;
                    b.compiled_sig = g_blocks[i].compiled_sig;
                    b.abi_tag = g_blocks[i].abi_tag;
                    b.build_gen = g_blocks[i].build_gen;
                    b.last_status = "OK";
                    if (b.last_output.length == 0) b.last_output = "OK";
                    return true;
                }
                if (g_blocks[i].build_gen > b.build_gen) {
                    b.build_gen = g_blocks[i].build_gen;
                }
                break;
            }
        }
    }

    string sigDigest = compileSigDigest(sig);
    string failKey = b.name.strip().toLower();
    if (auto fr = bypassBackoff ? null : (failKey in g_compile_failures)) {
        ulong nowNs = monotonicNs();
        if (fr.sig_digest == sigDigest && nowNs > fr.failed_ns && nowNs - fr.failed_ns < COMPILE_FAIL_BACKOFF_NS) {
            // Same source/layout failed < 30 s ago: do not fork ldc2 again from a cyclic scan
            compileErr = fr.err;
            b.last_status = "FAULT";
            b.last_output = compileErr;
            return false;
        }
    }

    foreach (char c; b.name) {
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
        if (!ok) {
            compileErr = "Invalid function block identifier";
            return false;
        }
    }

    string buildDir;
    try {
        buildDir = ensureSecureMechBuildDir();
    } catch (Exception e) {
        compileErr = e.msg;
        b.last_status = "FAULT";
        b.last_output = compileErr;
        return false;
    }
    b.build_gen++;
    ulong gen = nextSoBuildSeq();
    string soPath = format("%s/libblock_%s_%d.so", buildDir, b.name, gen);
    string srcPath;
    // Hard wall-clock limit for the external compiler so an OOM-thrashing ldc2 on a 1 GB
    // node can never wedge g_compile_mutex (and every Master Task waiting on it) forever.
    bool hasTimeoutBin = (exists("/usr/bin/timeout") || exists("/bin/timeout"));
    string[] cmdArgs;
    if (hasTimeoutBin) cmdArgs ~= ["timeout", "300"];

    string blkVerMacro = "MECH_BLOCK_" ~ sanitizeBlockVersionIdent(b.name);
    if (bt == "DLANG") {
        string[] extraHeaderFiles;
        string wrapSrc = buildDlangWrapperSource(b, extraHeaderFiles);
        srcPath = format("%s/wrap_%s_%d.d", buildDir, b.name, gen);
        try { write(srcPath, wrapSrc); } catch (Exception e) { compileErr = e.msg; return false; }
        cmdArgs ~= "ldc2";
        foreach (f; mechLdcBlockFlags().split(" ")) {
            if (f.strip().length > 0) cmdArgs ~= f.strip();
        }
        cmdArgs ~= ["-d-version=" ~ blkVerMacro, "-i=mech_sdk", "-I=" ~ buildDir, "-od=" ~ buildDir, srcPath];
        foreach (ef; extraHeaderFiles) {
            string cleanEf = ef.strip();
            if (cleanEf.length > 0) cmdArgs ~= cleanEf;
        }
        cmdArgs ~= ("-of=" ~ soPath);
    } else {
        string wrapSrc = buildCppWrapperSource(b);
        srcPath = format("%s/wrap_%s_%d.cpp", buildDir, b.name, gen);
        try { write(srcPath, wrapSrc); } catch (Exception e) { compileErr = e.msg; return false; }
        cmdArgs ~= "g++";
        version (X86_64) {
            cmdArgs ~= ["-march=goldmont", "-mno-avx", "-mno-avx2", "-mno-bmi", "-mno-bmi2", "-mno-fma", "-mno-lzcnt"];
        }
        cmdArgs ~= ["-D" ~ blkVerMacro, "-O3", "-shared", "-fPIC", "-std=c++17", "-I" ~ buildDir, srcPath, "-o", soPath];
    }

    int procStatus = -1;
    string procOut = "";
    runSafeCompilerSubprocess(cmdArgs, procStatus, procOut);
    // Wrapper source + ldc2's leftover object (named after -of: libblock_X_N.o, ~500 KB) are only
    // useful for diagnosing a failed build; never let them accumulate in tmpfs RAM.
    scope(exit) removeCompileScratchFiles(srcPath, soPath);
    if (procStatus != 0 || !exists(soPath)) {
        compileErr = procOut.strip();
        if (procStatus == 124) compileErr = "Compiler exceeded 300 s wall-clock limit (killed). " ~ compileErr;
        b.last_status = "FAULT";
        b.last_output = compileErr;
        g_compile_failures[failKey] = CompileFailRecord(sigDigest, compileErr, monotonicNs());
        try { if (exists(soPath)) remove(soPath); } catch (Exception) {}
        addLog("FAULT", b.name, "Compilation failed: " ~ compileErr);
        return false;
    }
    g_compile_failures.remove(failKey);

    void* newHandle = dlopen(soPath.toStringz(), RTLD_NOW | RTLD_LOCAL);
    if (newHandle is null) {
        auto errPtr = dlerror();
        compileErr = errPtr !is null ? fromStringz(errPtr).idup : "dlopen failed";
        b.last_status = "FAULT";
        b.last_output = compileErr;
        g_compile_failures[failKey] = CompileFailRecord(sigDigest, compileErr, monotonicNs());
        try { remove(soPath); } catch (Exception) {}
        return false;
    }

    auto newFn = cast(BlockEntryFn)dlsym(newHandle, "mech_block_entry");
    if (newFn is null) {
        dlclose(newHandle);
        try { remove(soPath); } catch (Exception) {}
        compileErr = "dlsym(mech_block_entry) failed";
        b.last_status = "FAULT";
        b.last_output = compileErr;
        g_compile_failures[failKey] = CompileFailRecord(sigDigest, compileErr, monotonicNs());
        return false;
    }

    // Atomic hot-reload pointer swap with time-based + active_calls deferred dlclose retirement
    void* oldHandle = b.dl_handle;
    string oldSoPath = b.so_path;
    shared(int)* oldActiveCalls = b.active_calls;
    auto newActiveCalls = new shared(int)(0);
    b.active_calls = newActiveCalls;
    b.entry_fn = newFn;
    b.dl_handle = newHandle;
    if (oldHandle !is null && oldHandle !is newHandle) {
        retireDlHandle(oldHandle, oldSoPath != soPath ? oldSoPath : "", oldActiveCalls);
    }
    b.so_path = soPath;
    b.compiled_sig = sigDigest;
    b.abi_tag = MECH_ABI_TAG;
    b.compiled_code_hash = sig;
    b.compiled_schema_gen = (g_mech_shm !is null) ? g_mech_shm.header.schema_gen : 0;
    b.faulted = false;
    b.last_error = "";
    b.last_status = "OK";
    b.last_output = "OK";
    try {
        b.compiled_blob = cast(ubyte[])read(soPath);
        b.blob_dirty = true;
    } catch (Exception) {}

    // Immediately publish compiled handles to g_blocks so concurrent task scans reuse them
    syncBlockRuntimeToGlobalArray(b, true, false);
    resetTaskWatchdogForBlock(b.name, b.task_name, b.family);

    return true;
    }
}

/// Eagerly compile all enabled DLANG/CPP blocks assigned to Master Tasks or Triggers
/// on a normal SCHED_OTHER thread before cyclic SCHED_FIFO task threads start scanning.
void precompileAllActiveBlocks() {
    if (g_block_mutex is null) return;
    uint curSchemaGen = (g_mech_shm !is null) ? g_mech_shm.header.schema_gen : 0;
    LogicBlock[] toCompile;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (!b.enabled || b.faulted || (b.entry_fn !is null && b.compiled_schema_gen == curSchemaGen)) continue;
            string bt = normalizeBlockType(b.block_type);
            if (bt != "DLANG" && bt != "CPP") continue;
            string tName = b.task_name.strip().toUpper();
            string trig = b.trigger_mode.strip().toUpper();
            if ((tName.length > 0 && tName != "NONE") || (trig.length > 0 && trig != "NONE")) {
                toCompile ~= b;
            }
        }
    }
    if (toCompile.length == 0) return;
    try { generateMechSdkFiles(false); } catch (Exception) {}
    foreach (ref blk; toCompile) {
        string compErr;
        if (!compileNativeBlock(blk, compErr)) {
            blk.last_status = "FAULT";
            blk.last_output = compErr;
            blk.last_error = compErr;
            blk.faulted = true;
            blk.dirty_telemetry = true;
            syncBlockRuntimeToGlobalArray(blk, false, false);
        }
    }
}

