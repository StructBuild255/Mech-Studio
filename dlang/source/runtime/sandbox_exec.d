module runtime.sandbox_exec;

import core.sys.posix.dlfcn;
import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL, O_NONBLOCK;
static import core.sys.posix.unistd;
import core.sys.posix.unistd : posixCloseFd = close;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.stdc.fenv : fenv_t, fegetenv, fesetenv, feclearexcept, FE_ALL_EXCEPT;
import core.stdc.time : time_t, time;
import core.time : dur;
import core.stdc.string : strlen;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, splitLines, startsWith, endsWith, indexOf, replace, join;
import std.conv : to;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, read, remove, dirEntries, SpanMode;
import std.process : execute, executeShell;
import std.regex : regex, matchAll;
import std.math : fabs, isNaN;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption, SocketShutdown;
import shm_gvl;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import control_loops;
import storage.schema_migrate : g_devices, g_devices_mutex, g_device_serial_mutex, ensureDevicesMutex, g_ai_models, g_ai_mutex, ensureAiMutex, g_families, FamilyDef, DeviceDef;
import scheduler : g_tasks, g_task_mutex, parseOwnedFamiliesList, resetTaskWatchdogForBlock;
import runtime.so_compiler;
import runtime.sdk_codegen;
import runtime.blackbox : recordBlackboxEvent, BlackboxEventType, BlackboxSeverity;
import runtime.job_queue : pollQueueShmCommands;
import net.peer_rpc_client;

// Thread-local execution stdout & arguments for the currently executing block
string t_block_stdout;
string[string] t_block_named_args;
string[] t_block_pos_args;
int t_rpc_call_depth = 0;

// Thread-local Fault-Isolation Sandbox state (catches SIGFPE, SIGSEGV, SIGBUS, SIGILL, and Watchdog SIGUSR2)
import core.sys.posix.signal : sigaction_t, sigaction, sigemptyset, siginfo_t, SA_SIGINFO, SA_NODEFER, SIGFPE, SIGSEGV, SIGBUS, SIGILL, SIGUSR2, signal, SIG_DFL, raise;
import core.sys.posix.setjmp : sigjmp_buf;

extern(C) int __sigsetjmp(void* env, int savemask) nothrow @nogc;
extern(C) void siglongjmp(void* env, int val) nothrow @nogc;

class WatchdogTimeoutError : Error {
    this() pure nothrow @nogc @safe {
        super("WATCHDOG_TIMEOUT");
    }
}
__gshared WatchdogTimeoutError g_watchdog_timeout_err = new WatchdogTimeoutError();

export extern(C) int mech_watchdog_poll() nothrow @nogc {
    return (tls_in_block_exec && tls_watchdog_expired && tls_sdk_critical_depth == 0) ? 1 : 0;
}

export extern(C) void mech_check_watchdog() {
    if (mech_watchdog_poll() != 0) {
        if (g_watchdog_timeout_err is null) {
            g_watchdog_timeout_err = new WatchdogTimeoutError();
        }
        throw g_watchdog_timeout_err;
    }
}

// Irreversible Tainted-Memory Hardware Fault Latch (FAULT_NATIVE_MEM_TRAP)
// Set when SIGSEGV/SIGBUS/SIGFPE/SIGILL traps during an in-process native .so call;
// permanently blocks physical actuation and RUN mode until a clean daemon restart.
__gshared shared(bool)  g_native_mem_trap_latched = false;
__gshared shared(int)   g_native_mem_trap_sig     = 0;
__gshared shared(ulong) g_native_mem_trap_addr    = 0UL;
private bool            tls_in_managed_so_exec    = false;
private ulong           tls_fault_si_addr         = 0UL;

bool isNativeMemTrapLatched() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_native_mem_trap_latched);
}

int getNativeMemTrapSignal() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_native_mem_trap_sig);
}

ulong getNativeMemTrapAddr() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_native_mem_trap_addr);
}

extern(C) void mechBlockFaultSignalHandler(int sig, siginfo_t* info, void* ucontext) nothrow @nogc {
    cast(void)ucontext;
    if (sig == SIGUSR2) {
        // Cooperative watchdog interruption: NEVER siglongjmp from SIGUSR2 (prevents stranding GC/malloc/Mutex locks)
        if (tls_in_block_exec) {
            tls_watchdog_expired = true;
        }
        return;
    }
    if (tls_in_block_exec) {
        tls_in_block_exec = false;
        tls_fault_sig = sig;
        const ulong fAddr = (info !is null) ? cast(ulong)info.si_addr : 0UL;
        tls_fault_si_addr = fAddr;
        if (tls_in_managed_so_exec) {
            tls_in_managed_so_exec = false;
            atomicStore!(MemoryOrder.rel)(g_native_mem_trap_sig, sig);
            atomicStore!(MemoryOrder.rel)(g_native_mem_trap_addr, fAddr);
            atomicStore!(MemoryOrder.rel)(g_native_mem_trap_latched, true);
            safeZeroShmOutputsImmediateNogc();
        }
        siglongjmp(tls_fault_jmp.ptr, sig != 0 ? sig : 1);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

void installBlockFaultSignalHandlers() nothrow {
    try {
        sigaction_t sa;
        sa.sa_sigaction = &mechBlockFaultSignalHandler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_SIGINFO | SA_NODEFER;
        sigaction(SIGFPE,  &sa, null);
        sigaction(SIGSEGV, &sa, null);
        sigaction(SIGBUS,  &sa, null);
        sigaction(SIGILL,  &sa, null);
        sigaction(SIGUSR2, &sa, null);
    } catch (Throwable) {}
}

string describeFaultSignal(int sig) nothrow {
    switch (sig) {
        case SIGFPE:  return "RUNTIME FAULT: SIGFPE (Divide by Zero / Arithmetic Exception)";
        case SIGSEGV: return "RUNTIME FAULT: SIGSEGV (Null or Invalid Pointer Dereference)";
        case SIGBUS:  return "RUNTIME FAULT: SIGBUS (Bus Error / Unaligned Memory Access)";
        case SIGILL:  return "RUNTIME FAULT: SIGILL (Illegal Hardware Instruction)";
        case SIGUSR2: return "WATCHDOG OVERRUN FAULT: Block exceeded task watchdog limit (infinite loop interrupted)";
        default:
            try { return format("RUNTIME FAULT: Signal %d", sig); } catch (Throwable) { return "RUNTIME FAULT: Hardware Signal"; }
    }
}

void initBlockCompiler() {
    installBlockFaultSignalHandlers();
    if (g_block_mutex is null) {
        g_block_mutex = newPiMutex();
    }
    if (g_compile_mutex is null) {
        g_compile_mutex = newPiMutex();
    }
    if (g_retire_mutex is null) {
        g_retire_mutex = newPiMutex();
    }
    if (g_rpc_peer_mutex is null) {
        g_rpc_peer_mutex = newPiMutex();
    }
    try { ensureSecureMechBuildDir(); } catch (Exception) {}
    purgeStaleBlockBuildArtifacts();
    try { generateMechSdkFiles(true); } catch (Exception) {}
    g_watcher_dispatch_fn = &onWatcherTriggerBlock;
    g_dio_block_cb = &onDioTriggerBlock;
}

void onWatcherTriggerBlock(string blockName, string reason) {
    try {
        addLog("INFO", blockName, reason);
        executeBlockByName(blockName, "", null, false);
    } catch (Exception) {}
}

void onDioTriggerBlock(string blockName, string channelId, int state) {
    try {
        string[string] kw;
        kw["channel_id"] = channelId;
        kw["state"] = state.to!string;
        executeBlockByName(blockName, "", kw, false);
    } catch (Exception) {}
}


// =========================================================================
// EXTERN(C) RUNTIME HELPERS FOR COMPILED BLOCKS
// =========================================================================

export extern(C) void mech_block_print(const(char)* msg) nothrow {
    if (msg is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string s = fromStringz(msg).idup;
        if (t_block_stdout.length > 0) {
            t_block_stdout ~= "\n" ~ s;
        } else {
            t_block_stdout = s;
        }
    } catch (Throwable) {}
}

export extern(C) int mech_arg_has(const(char)* name) nothrow {
    if (name is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string nm = fromStringz(name).idup;
        if (auto p = nm in t_block_named_args) {
            return (*p).strip().length > 0 ? 1 : 0;
        }
    } catch (Throwable) {}
    return 0;
}

export extern(C) double mech_arg_float(const(char)* name, int posIdx, double defVal) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        if (name !is null) {
            string nm = fromStringz(name).idup;
            if (auto p = nm in t_block_named_args) {
                string v = (*p).strip();
                if (v.length > 0) return v.to!double;
            }
        }
        if (posIdx >= 0 && posIdx < cast(int)t_block_pos_args.length) {
            string v = t_block_pos_args[posIdx].strip();
            if (v.length > 0) return v.to!double;
        }
    } catch (Throwable) {}
    return defVal;
}

export extern(C) long mech_arg_int(const(char)* name, int posIdx, long defVal) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        if (name !is null) {
            string nm = fromStringz(name).idup;
            if (auto p = nm in t_block_named_args) {
                string v = (*p).strip();
                if (v.length > 0) return cast(long)v.to!double;
            }
        }
        if (posIdx >= 0 && posIdx < cast(int)t_block_pos_args.length) {
            string v = t_block_pos_args[posIdx].strip();
            if (v.length > 0) return cast(long)v.to!double;
        }
    } catch (Throwable) {}
    return defVal;
}

export extern(C) const(char)* mech_arg_str(const(char)* name, int posIdx, const(char)* defVal) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        if (name !is null) {
            string nm = fromStringz(name).idup;
            if (auto p = nm in t_block_named_args) {
                string v = (*p).strip();
                if (v.length >= 2 && ((v[0] == '\'' && v[$-1] == '\'') || (v[0] == '"' && v[$-1] == '"'))) {
                    v = v[1 .. $-1];
                }
                if (v.length > 0) return v.toStringz();
            }
        }
        if (posIdx >= 0 && posIdx < cast(int)t_block_pos_args.length) {
            string v = t_block_pos_args[posIdx].strip();
            if (v.length >= 2 && ((v[0] == '\'' && v[$-1] == '\'') || (v[0] == '"' && v[$-1] == '"'))) {
                v = v[1 .. $-1];
            }
            if (v.length > 0) return v.toStringz();
        }
    } catch (Throwable) {}
    return defVal !is null ? defVal : "";
}

export extern(C) int mech_call_block(const(char)* blockName) nothrow {
    if (blockName is null) return -1;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string nm = fromStringz(blockName).idup;
        auto res = executeBlockByName(nm, "", null, true);
        if ("output" in res && res["output"].type == JSONType.string) {
            string innerOut = res["output"].str;
            if (innerOut.length > 0 && innerOut != "OK") {
                if (t_block_stdout.length > 0) {
                    t_block_stdout ~= "\n" ~ innerOut;
                } else {
                    t_block_stdout = innerOut;
                }
            }
        }
        return ("ok" in res && res["ok"].type == JSONType.true_) ? 0 : -1;
    } catch (Throwable) {
        return -1;
    }
}


private int resolveDeviceSerialPortIdx(string devId, out string devPath, out int baud) nothrow {
    devPath = "/dev/ttyUSB0";
    baud = 115200;
    try {
        string clean = devId.strip();
        string low = clean.toLower();
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            foreach (ref d; g_devices) {
                if (d.name.strip().toLower() == low) {
                    if (d.address.strip().length > 0) devPath = d.address.strip();
                    if (d.baud_rate > 0) baud = d.baud_rate;
                    else if (d.port > 300) baud = d.port;
                    break;
                }
            }
        }
        if (clean.startsWith("/dev/")) devPath = clean;
    } catch (Throwable) {}
    if (devPath.indexOf("ttyACM1") >= 0) return 3;
    if (devPath.indexOf("ttyACM0") >= 0) return 2;
    if (devPath.indexOf("ttyS1") >= 0 || devPath.indexOf("ttyUSB1") >= 0) return 1;
    return 0;
}

export extern(C) int mech_device_serial_send(const(char)* devId, const(char)* payload) nothrow {
    if (devId is null || payload is null) return 0;
    if (g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U) {
        atomicOp!"+="(g_sim_suppressed_serial_tx, 1UL);
        return 0;
    }
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string idStr = fromStringz(devId).idup.strip();
        string dataStr = fromStringz(payload).idup;
        ensureDevicesMutex();
        synchronized (g_device_serial_mutex) {
            int sfd = -1;
            ptrdiff_t foundIdx = -1;
            synchronized (g_devices_mutex) {
                for (size_t i = 0; i < g_devices.length; i++) {
                    if (g_devices[i].name.strip().toLower() == idStr.toLower()) {
                        foundIdx = cast(ptrdiff_t)i;
                        sfd = g_devices[i].serial_fd;
                        break;
                    }
                }
            }
            if (foundIdx >= 0 && sfd >= 0) {
                if (serialFdHungUp(sfd)) {
                    posixCloseFd(sfd);
                    synchronized (g_devices_mutex) {
                        if (cast(size_t)foundIdx < g_devices.length && g_devices[cast(size_t)foundIdx].serial_fd == sfd) {
                            g_devices[cast(size_t)foundIdx].serial_fd = -1;
                            g_devices[cast(size_t)foundIdx].serial_inode = 0;
                            g_devices[cast(size_t)foundIdx].online = false;
                            g_devices[cast(size_t)foundIdx].consec_failures++;
                            g_devices[cast(size_t)foundIdx].last_status = "RECONNECTING";
                        }
                    }
                } else {
                    auto nw = core.sys.posix.unistd.write(sfd, dataStr.ptr, dataStr.length);
                    if (nw < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        posixCloseFd(sfd);
                        synchronized (g_devices_mutex) {
                            if (cast(size_t)foundIdx < g_devices.length && g_devices[cast(size_t)foundIdx].serial_fd == sfd) {
                                g_devices[cast(size_t)foundIdx].serial_fd = -1;
                                g_devices[cast(size_t)foundIdx].serial_inode = 0;
                                g_devices[cast(size_t)foundIdx].online = false;
                                g_devices[cast(size_t)foundIdx].consec_failures++;
                                g_devices[cast(size_t)foundIdx].last_status = "RECONNECTING";
                            }
                        }
                    } else {
                        string ts0 = nowTimeStr();
                        synchronized (g_devices_mutex) {
                            if (cast(size_t)foundIdx < g_devices.length) {
                                g_devices[cast(size_t)foundIdx].online = true;
                                g_devices[cast(size_t)foundIdx].last_seen_ms = monotonicNs() / 1_000_000UL;
                                g_devices[cast(size_t)foundIdx].consec_failures = 0;
                                g_devices[cast(size_t)foundIdx].last_raw_frame = "TX: " ~ dataStr.strip();
                                g_devices[cast(size_t)foundIdx].last_frame_ts = ts0;
                                g_devices[cast(size_t)foundIdx].last_status = "ONLINE";
                            }
                        }
                        return nw > 0 ? cast(int)nw : cast(int)dataStr.length;
                    }
                }
            }
        }
        string devPath;
        int baud;
        int portIdx = resolveDeviceSerialPortIdx(idStr, devPath, baud);
        mech_serial_begin(portIdx, baud, devPath.toStringz());
        int n = mech_serial_write(portIdx, dataStr.ptr, dataStr.length);
        string ts = nowTimeStr();
        synchronized (g_devices_mutex) {
            for (size_t i = 0; i < g_devices.length; i++) {
                if (g_devices[i].name.strip().toLower() == idStr.toLower()) {
                    g_devices[i].last_raw_frame = "TX: " ~ dataStr.strip();
                    g_devices[i].last_frame_ts = ts;
                    if (g_serial_ports[portIdx].fd >= 0) {
                        g_devices[i].online = true;
                        g_devices[i].last_seen_ms = monotonicNs() / 1_000_000UL;
                        g_devices[i].consec_failures = 0;
                        g_devices[i].last_status = "ONLINE";
                    }
                    break;
                }
            }
        }
        return n;
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) const(char)* mech_device_serial_read_line(const(char)* devId) nothrow {
    if (devId is null) return "";
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string idStr = fromStringz(devId).idup.strip();
        string devPath;
        int baud;
        int portIdx = resolveDeviceSerialPortIdx(idStr, devPath, baud);
        mech_serial_begin(portIdx, baud, devPath.toStringz());
        auto p = mech_serial_read_line(portIdx);
        string line = (p !is null) ? fromStringz(p).idup : "";
        if (line.length > 0) {
            string ts = nowTimeStr();
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                for (size_t i = 0; i < g_devices.length; i++) {
                    if (g_devices[i].name.strip().toLower() == idStr.toLower()) {
                        g_devices[i].last_raw_frame = "RX: " ~ line.strip();
                        g_devices[i].last_frame_ts = ts;
                        g_devices[i].last_status = "ONLINE";
                        break;
                    }
                }
            }
        }
        return line.toStringz();
    } catch (Throwable) {
        return "".toStringz();
    }
}

export extern(C) const(char)* mech_ai_ask(const(char)* profileId, const(char)* prompt) nothrow {
    if (prompt is null) return "";
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string pid = profileId !is null ? fromStringz(profileId).idup.strip() : "alert_dispatcher";
        string cleanPid = pid.toLower();
        if (cleanPid.startsWith("ai_")) cleanPid = cleanPid[3 .. $];
        string prStr = fromStringz(prompt).idup.strip();

        string endpoint = "http://127.0.0.1:11434";
        string modelId = "llama3.2";
        string sysPrompt = "Industrial Edge AI Assistant.";
        string watchCsv = "temp_f,target_temp_f,heater_active";
        string outGlob = "";
        ptrdiff_t foundIdx = -1;

        ensureAiMutex();
        synchronized (g_ai_mutex) {
            for (size_t i = 0; i < g_ai_models.length; i++) {
                string mname = g_ai_models[i].name.strip().toLower();
                if (mname == pid.toLower() || mname == cleanPid) {
                    foundIdx = cast(ptrdiff_t)i;
                    endpoint = g_ai_models[i].endpoint.strip();
                    modelId = g_ai_models[i].model_id.strip();
                    sysPrompt = g_ai_models[i].system_prompt.strip();
                    watchCsv = g_ai_models[i].watch_globals.strip();
                    outGlob = g_ai_models[i].output_global.strip();
                    break;
                }
            }
            if (foundIdx < 0 && g_ai_models.length > 0) {
                foundIdx = 0;
                endpoint = g_ai_models[0].endpoint.strip();
                modelId = g_ai_models[0].model_id.strip();
                sysPrompt = g_ai_models[0].system_prompt.strip();
                watchCsv = g_ai_models[0].watch_globals.strip();
                outGlob = g_ai_models[0].output_global.strip();
            }
        }

        string[] ctxParts;
        foreach (tag; watchCsv.split(",")) {
            string t = tag.strip();
            if (t.length == 0) continue;
            int idx = getGlobalSlotIndex(t);
            if (idx >= 0 && g_mech_shm !is null) {
                char[256] sbuf = 0;
                shmReadSlotStr(&g_mech_shm.globals[idx], sbuf.ptr, sbuf.sizeof);
                ctxParts ~= format("%s=%s", t, fromStringz(sbuf.ptr));
            }
        }
        string ctxSummary = ctxParts.join(", ");

        string reply = "";
        try {
            JSONValue reqJson = parseJSON("{}");
            reqJson["model"] = JSONValue(modelId.length ? modelId : "llama3.2");
            reqJson["prompt"] = JSONValue(format("%s\nLive GVL Telemetry: [%s]\nPrompt: %s", sysPrompt, ctxSummary, prStr));
            reqJson["stream"] = JSONValue(false);
            // Preserve the historical 1.5 s budget for local LLM endpoints (not fleet peers)
            string resp = performRpcHttpPost(endpoint.length ? endpoint : "http://127.0.0.1:11434", "/api/generate", reqJson.toString(), 1500, 1500);
            if (resp.length > 0) {
                auto j = parseJSON(resp);
                if ("response" in j && j["response"].type == JSONType.string) {
                    reply = j["response"].str.strip();
                }
            }
        } catch (Exception) {}

        if (reply.length == 0) {
            reply = format("OK [%s]: %s (%s)", modelId.length ? modelId : "edge_ai", prStr, ctxSummary.length ? ctxSummary : "GVL nominal");
        }

        synchronized (g_ai_mutex) {
            if (foundIdx >= 0 && foundIdx < cast(ptrdiff_t)g_ai_models.length) {
                g_ai_models[foundIdx].last_output = reply;
                g_ai_models[foundIdx].sample_count++;
            }
        }
        if (outGlob.length > 0) {
            mech_gvl_set_str(outGlob.toStringz(), reply.toStringz());
        }
        return reply.toStringz();
    } catch (Throwable) {
        return "AI_ERR".toStringz();
    }
}


void parseTestArgsString(string rawArgs, ref LogicBlock b, ref string[string] namedOut, ref string[] posOut) {
    string clean = rawArgs.strip();
    if (clean.length == 0) return;
    foreach (part; clean.split(",")) {
        string p = part.strip();
        if (p.length == 0) continue;
        auto eqIdx = p.indexOf("=");
        if (eqIdx > 0) {
            string k = p[0 .. eqIdx].strip();
            string v = p[eqIdx + 1 .. $].strip();
            namedOut[k] = v;
        } else {
            posOut ~= p;
        }
    }
}

bool eqBlockNameAscii(string a, string b) nothrow @nogc {
    size_t aStart = 0, aEnd = a.length;
    while (aStart < aEnd && (a[aStart] == ' ' || a[aStart] == '\t' || a[aStart] == '\r' || a[aStart] == '\n')) aStart++;
    while (aEnd > aStart && (a[aEnd - 1] == ' ' || a[aEnd - 1] == '\t' || a[aEnd - 1] == '\r' || a[aEnd - 1] == '\n')) aEnd--;
    size_t bStart = 0, bEnd = b.length;
    while (bStart < bEnd && (b[bStart] == ' ' || b[bStart] == '\t' || b[bStart] == '\r' || b[bStart] == '\n')) bStart++;
    while (bEnd > bStart && (b[bEnd - 1] == ' ' || b[bEnd - 1] == '\t' || b[bEnd - 1] == '\r' || b[bEnd - 1] == '\n')) bEnd--;
    size_t len = aEnd - aStart;
    if (len != (bEnd - bStart)) return false;
    for (size_t i = 0; i < len; i++) {
        char ca = a[aStart + i];
        char cb = b[bStart + i];
        if (ca >= 'a' && ca <= 'z') ca -= 32;
        if (cb >= 'a' && cb <= 'z') cb -= 32;
        if (ca != cb) return false;
    }
    return true;
}

__gshared JSONValue g_cyclic_ok_json;
__gshared bool g_cyclic_ok_json_ready = false;

JSONValue getCyclicOkJson() {
    if (!g_cyclic_ok_json_ready) {
        synchronized (g_block_mutex) {
            if (!g_cyclic_ok_json_ready) {
                JSONValue o = parseJSON("{}");
                o["ok"] = JSONValue(true);
                o["faulted"] = JSONValue(false);
                o["output"] = JSONValue("OK");
                o["stdout"] = JSONValue("OK");
                g_cyclic_ok_json = o;
                g_cyclic_ok_json_ready = true;
            }
        }
    }
    return g_cyclic_ok_json;
}

void syncBlockRuntimeToGlobalArray(const ref LogicBlock b, bool syncCompiledHandles, bool incrementRunCount) {
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (g_blocks[i].name == b.name || eqBlockNameAscii(g_blocks[i].name, b.name)) {
                if (syncCompiledHandles) {
                    g_blocks[i].dl_handle = cast(void*)b.dl_handle;
                    g_blocks[i].entry_fn = b.entry_fn;
                    g_blocks[i].active_calls = cast(shared(int)*)b.active_calls;
                    g_blocks[i].so_path = b.so_path;
                    g_blocks[i].compiled_code_hash = b.compiled_code_hash;
                    g_blocks[i].compiled_schema_gen = b.compiled_schema_gen;
                    g_blocks[i].compiled_blob = b.compiled_blob.dup;
                    g_blocks[i].compiled_sig = b.compiled_sig;
                    g_blocks[i].abi_tag = b.abi_tag;
                    g_blocks[i].build_gen = b.build_gen;
                    g_blocks[i].blob_dirty = b.blob_dirty;
                }
                if (incrementRunCount) {
                    g_blocks[i].run_count++;
                }
                g_blocks[i].last_duration_ms = b.last_duration_ms;
                g_blocks[i].last_run = b.last_run;
                g_blocks[i].last_status = b.last_status;
                g_blocks[i].last_output = b.last_output;
                g_blocks[i].faulted = b.faulted;
                g_blocks[i].last_error = b.last_error;
                g_blocks[i].dirty_telemetry = true;
                break;
            }
        }
    }
}

private time_t _t_cyclic_now_sec = 0;
private string _t_cyclic_now_str = "00:00:00";

private string cyclicNowTimeStr() {
    time_t cur = time(null);
    if (cur == _t_cyclic_now_sec && _t_cyclic_now_str.length > 0) {
        return _t_cyclic_now_str;
    }
    _t_cyclic_now_sec = cur;
    _t_cyclic_now_str = nowTimeStr();
    return _t_cyclic_now_str;
}

private __gshared bool[string] g_async_recomp_inflight;
private __gshared Mutex g_async_recomp_mutex;

private void requestAsyncBlockRecompile(string blockName) nothrow {
    if (blockName.length == 0) return;
    string lockCode, lockErr;
    if (!canCompileOrLoadNativeSo(lockCode, lockErr)) return;
    try {
        if (g_async_recomp_mutex is null) g_async_recomp_mutex = new Mutex();
        synchronized (g_async_recomp_mutex) {
            if ((blockName in g_async_recomp_inflight) !is null && g_async_recomp_inflight[blockName]) {
                return;
            }
            g_async_recomp_inflight[blockName] = true;
        }
        string targetName = blockName;
        auto thr = new Thread({
            try {
                string recheckCode, recheckErr;
                if (canCompileOrLoadNativeSo(recheckCode, recheckErr)) {
                    generateMechSdkFiles(false);
                    LogicBlock blkSnap;
                    bool foundBlk = false;
                    synchronized (g_block_mutex) {
                        for (size_t i = 0; i < g_blocks.length; ++i) {
                            if (g_blocks[i].name == targetName) {
                                blkSnap = g_blocks[i];
                                foundBlk = true;
                                break;
                            }
                        }
                    }
                    if (foundBlk) {
                        string compErr;
                        compileNativeBlock(blkSnap, compErr);
                    }
                }
            } catch (Throwable) {}
            try {
                synchronized (g_async_recomp_mutex) {
                    g_async_recomp_inflight[targetName] = false;
                }
            } catch (Throwable) {}
        });
        thr.isDaemon = true;
        thr.start();
    } catch (Throwable) {}
}

JSONValue executeBlockRef(ref LogicBlock b, string testArgsStr = "", string[string] kwOverrides = null, bool fromCyclicTask = false) {
    string bt = normalizeBlockType(b.block_type);
    ulong t0 = monotonicNs();

    string savedStdout = t_block_stdout;
    string[string] savedNamedArgs = t_block_named_args;
    string[] savedPosArgs = t_block_pos_args;
    scope(exit) {
        t_block_stdout = savedStdout;
        t_block_named_args = savedNamedArgs;
        t_block_pos_args = savedPosArgs;
    }

    t_block_stdout = "";
    t_block_named_args = null;
    t_block_pos_args = null;

    if (testArgsStr.length > 0) {
        parseTestArgsString(testArgsStr, b, t_block_named_args, t_block_pos_args);
    }
    if (kwOverrides !is null) {
        foreach (k, v; kwOverrides) {
            t_block_named_args[k] = v;
        }
    }

    if (bt == "DLANG" || bt == "CPP") {
        const bool isMachineActuation = (normalizeBlockExecutionClass(b.execution_class) != "HOST_ACTION");
        if (isMachineActuation && isNativeMemTrapLatched()) {
            JSONValue res = parseJSON("{}");
            res["ok"]          = JSONValue(false);
            res["faulted"]     = JSONValue(true);
            res["disarmed"]    = JSONValue(true);
            res["error_code"]  = JSONValue("FAULT_NATIVE_MEM_TRAP");
            res["error"]       = JSONValue("FAULT_NATIVE_MEM_TRAP: Process memory tainted by native .so signal; physical actuation permanently blocked until restart");
            res["duration_ms"] = JSONValue(0.0);
            return res;
        }
        {
            import scheduler : isRtExecutionPermittedForLiveHw;
            if (isMachineActuation && !isRtExecutionPermittedForLiveHw(g_mech_shm)) {
                JSONValue res = parseJSON("{}");
                res["ok"]          = JSONValue(false);
                res["faulted"]     = JSONValue(true);
                res["disarmed"]    = JSONValue(true);
                res["error_code"]  = JSONValue("RT_REQUIREMENTS_UNMET");
                res["error"]       = JSONValue("MECH_REQUIRE_RT=true: physical MACHINE_ACTUATION blocked because SCHED_FIFO or mlockall failed");
                res["duration_ms"] = JSONValue(0.0);
                return res;
            }
        }

        // Auto-disarm faulted blocks during cyclic Master Task scans until cleared or recompiled
        if (fromCyclicTask && b.faulted) {
            JSONValue res = parseJSON("{}");
            string disarmedErr = b.last_error.length ? b.last_error : "RUNTIME FAULT: Block disarmed until cleared";
            res["ok"] = JSONValue(false);
            res["faulted"] = JSONValue(true);
            res["disarmed"] = JSONValue(true);
            res["error"] = JSONValue(disarmedErr);
            res["duration_ms"] = JSONValue(0.0);
            return res;
        }

        bool freshlyCompiled = false;
        if (b.entry_fn is null || (g_mech_shm !is null && b.compiled_schema_gen != atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.schema_gen))) {
            if (fromCyclicTask) {
                // NEVER spawn ldc2/g++ subprocess compilation inside a cyclic RT scan!
                // Queue background off-thread recompile and skip this single scan cleanly.
                requestAsyncBlockRecompile(b.name);
                JSONValue res = parseJSON("{}");
                res["ok"]          = JSONValue(false);
                res["disarmed"]    = JSONValue(true);
                res["recompiling"] = JSONValue(true);
                res["error"]       = JSONValue("Deferred off-thread .so recompile queued");
                res["duration_ms"] = JSONValue(0.0);
                return res;
            }
            string compErr;
            if (!compileNativeBlock(b, compErr)) {
                double durErr = cast(double)(monotonicNs() - t0) / 1_000_000.0;
                b.last_duration_ms = durErr;
                b.last_status = "FAULT";
                b.last_output = compErr;
                b.last_error = compErr;
                b.faulted = true;
                b.last_run = nowTimeStr();
                b.dirty_telemetry = true;
                syncBlockRuntimeToGlobalArray(b, false, false);
                JSONValue res = parseJSON("{}");
                res["ok"] = JSONValue(false);
                res["faulted"] = JSONValue(true);
                res["error"] = JSONValue(compErr);
                res["duration_ms"] = JSONValue(durErr);
                return res;
            }
            freshlyCompiled = true;
        }

        BlockEntryFn fn = b.entry_fn;
        shared(int)* ac = b.active_calls;
        if (ac !is null) atomicOp!"+="(*ac, 1);
        scope(exit) { if (ac !is null) atomicOp!"-="(*ac, 1); }

        ulong tExec0 = monotonicNs();
        int rc = 1;
        {
            bool prevInExec = tls_in_block_exec;
            bool prevManagedSo = tls_in_managed_so_exec;
            int prevFaultSig = tls_fault_sig;
            ulong prevSiAddr = tls_fault_si_addr;
            sigjmp_buf prevJmp = tls_fault_jmp;
            int prevCritDepth = tls_sdk_critical_depth;
            fenv_t savedFenv;
            feclearexcept(FE_ALL_EXCEPT);
            fegetenv(&savedFenv);
            tls_sdk_critical_depth = 0;
            if (!prevInExec) tls_watchdog_expired = false;
            scope(exit) {
                fesetenv(&savedFenv);
                feclearexcept(FE_ALL_EXCEPT);
                tls_in_block_exec = prevInExec;
                tls_in_managed_so_exec = prevManagedSo;
                tls_fault_sig = prevFaultSig;
                tls_fault_si_addr = prevSiAddr;
                tls_fault_jmp = prevJmp;
                tls_sdk_critical_depth = prevCritDepth;
                if (!prevInExec) tls_watchdog_expired = false;
            }
            tls_fault_sig = 0;
            tls_fault_si_addr = 0UL;
            int jmpSig = __sigsetjmp(tls_fault_jmp.ptr, 1);
            if (jmpSig == 0) {
                tls_in_block_exec = true;
                tls_in_managed_so_exec = true;
                try {
                    rc = fn();
                    tls_in_managed_so_exec = false;
                    tls_in_block_exec = false;
                    if (rc == -9992) {
                        t_block_stdout = describeFaultSignal(SIGUSR2);
                        recordBlackboxEvent(BlackboxEventType.WATCHDOG_COOP_TRIP, BlackboxSeverity.FAULT,
                            b.name, t_block_stdout, -1, (monotonicNs() - tExec0) / 1000UL, SIGUSR2);
                        rc = 1;
                    }
                } catch (WatchdogTimeoutError) {
                    tls_in_managed_so_exec = false;
                    tls_in_block_exec = false;
                    t_block_stdout = describeFaultSignal(SIGUSR2);
                    recordBlackboxEvent(BlackboxEventType.WATCHDOG_COOP_TRIP, BlackboxSeverity.FAULT,
                        b.name, t_block_stdout, -1, (monotonicNs() - tExec0) / 1000UL, SIGUSR2);
                    rc = 1;
                } catch (Throwable e) {
                    tls_in_managed_so_exec = false;
                    tls_in_block_exec = false;
                    if (tls_watchdog_expired || e.msg == "WATCHDOG_TIMEOUT") {
                        t_block_stdout = describeFaultSignal(SIGUSR2);
                        recordBlackboxEvent(BlackboxEventType.WATCHDOG_COOP_TRIP, BlackboxSeverity.FAULT,
                            b.name, t_block_stdout, -1, (monotonicNs() - tExec0) / 1000UL, SIGUSR2);
                    } else {
                        t_block_stdout = "RUNTIME FAULT: " ~ e.classinfo.name ~ " (" ~ e.msg ~ ")";
                    }
                    rc = 1;
                }
            } else {
                tls_in_managed_so_exec = false;
                tls_in_block_exec = false;
                fesetenv(&savedFenv);
                feclearexcept(FE_ALL_EXCEPT);
                atomicStore!(MemoryOrder.rel)(g_native_mem_trap_latched, true);
                safeZeroOutputs("FAULT_NATIVE_MEM_TRAP");
                import scheduler : setPlcCyclicState;
                setPlcCyclicState(false, true, "FAULT_NATIVE_MEM_TRAP");
                string forensics = format("FAULT_NATIVE_MEM_TRAP: %s [block=%s sig=%d si_addr=0x%x] — emergency safeZeroOutputs executed & actuation permanently latched",
                    describeFaultSignal(jmpSig), b.name, jmpSig, tls_fault_si_addr);
                t_block_stdout = forensics;
                recordBlackboxEvent(BlackboxEventType.BLOCK_SIGNAL_TRAP, BlackboxSeverity.CRITICAL,
                    b.name, forensics, -1, (monotonicNs() - tExec0) / 1000UL, jmpSig);
                rc = 1;
            }
        }
        ulong t1 = monotonicNs();
        double durMs = cast(double)(t1 - tExec0) / 1_000_000.0;
        // Round to 3 decimal places
        durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;

        b.run_count++;
        b.last_duration_ms = durMs;
        b.last_run = fromCyclicTask ? cyclicNowTimeStr() : nowTimeStr();
        b.dirty_telemetry = true;

        if (rc == 0) {
            b.faulted = false;
            b.last_error = "";
            b.last_status = "OK";
            b.last_output = t_block_stdout.length > 0 ? t_block_stdout : "OK";
            syncBlockRuntimeToGlobalArray(b, freshlyCompiled, true);
            resetTaskWatchdogForBlock(b.name, b.task_name, b.family, durMs);
            if (fromCyclicTask && t_block_stdout.length == 0) {
                return getCyclicOkJson();
            }
            if (!fromCyclicTask) {
                addLog("INFO", b.name, format("Executed %s() in %.3f ms -> %s", b.name, durMs, b.last_output));
            }
            JSONValue res = parseJSON("{}");
            res["ok"] = JSONValue(true);
            res["faulted"] = JSONValue(false);
            res["output"] = JSONValue(b.last_output);
            res["stdout"] = JSONValue(b.last_output);
            res["duration_ms"] = JSONValue(durMs);
            return res;
        } else {
            string faultReason = t_block_stdout.length ? t_block_stdout : "RUNTIME FAULT: Block returned non-zero status";
            b.faulted = true;
            b.last_error = faultReason;
            b.last_status = "FAULT";
            b.last_output = faultReason;
            syncBlockRuntimeToGlobalArray(b, freshlyCompiled, true);
            addLog("FAULT", b.name, faultReason);
            triggerFlightFreeze(b.name, faultReason);
            JSONValue res = parseJSON("{}");
            res["ok"] = JSONValue(false);
            res["faulted"] = JSONValue(true);
            res["error"] = JSONValue(faultReason);
            res["duration_ms"] = JSONValue(durMs);
            return res;
        }
    } else if (bt == "HOST_ACTION") {
        import runtime.host_actions : executeHostActionBlock;
        auto res = executeHostActionBlock(b.name, t_block_named_args);
        double durMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;
        bool ok = ("ok" in res) ? (res["ok"].type == JSONType.true_) : false;
        string outStr = ("output" in res && res["output"].type == JSONType.string) ? res["output"].str : "";
        b.run_count++;
        b.last_duration_ms = durMs;
        b.last_run = nowTimeStr();
        b.last_status = ok ? "OK" : "FAULT";
        b.last_output = outStr;
        b.dirty_telemetry = true;
        syncBlockRuntimeToGlobalArray(b, false, true);
        res["duration_ms"] = JSONValue(durMs);
        return res;
    } else if (bt == "SHELL") {
        JSONValue res = parseJSON("{}");
        auto proc = executeShell(b.code);
        double durMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;
        b.run_count++;
        b.last_duration_ms = durMs;
        b.last_run = nowTimeStr();
        b.last_status = (proc.status == 0) ? "OK" : "FAULT";
        b.last_output = proc.output.strip();
        b.dirty_telemetry = true;
        syncBlockRuntimeToGlobalArray(b, false, true);
        res["ok"] = JSONValue(proc.status == 0);
        res["output"] = JSONValue(b.last_output);
        if (proc.status != 0) res["error"] = JSONValue(b.last_output);
        res["duration_ms"] = JSONValue(durMs);
        return res;
    } else if (bt == "CSS" || bt == "JS" || bt == "HTML") {
        JSONValue res = parseJSON("{}");
        double durMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;
        b.run_count++;
        b.last_duration_ms = durMs;
        b.last_run = nowTimeStr();
        b.last_status = "OK";
        b.last_output = format("Web asset block saved and live at /_mech/block/%s", b.name);
        b.dirty_telemetry = true;
        syncBlockRuntimeToGlobalArray(b, false, true);
        res["ok"] = JSONValue(true);
        res["compiled"] = JSONValue(true);
        res["output"] = JSONValue(b.last_output);
        res["duration_ms"] = JSONValue(durMs);
        return res;
    } else {
        JSONValue res = parseJSON("{}");
        double durMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        b.run_count++;
        b.last_duration_ms = durMs;
        b.last_run = nowTimeStr();
        b.last_status = "OK";
        b.last_output = b.code;
        b.dirty_telemetry = true;
        syncBlockRuntimeToGlobalArray(b, false, true);
        res["ok"] = JSONValue(true);
        res["output"] = JSONValue(b.last_output);
        res["duration_ms"] = JSONValue(durMs);
        return res;
    }
}

JSONValue executeBlockByName(string blockName, string testArgsStr = "", string[string] kwOverrides = null, bool fromCyclicTask = false) {
    LogicBlock localBlk;
    bool found = false;
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            if (g_blocks[i].name == blockName || eqBlockNameAscii(g_blocks[i].name, blockName)) {
                localBlk = g_blocks[i];
                found = true;
                break;
            }
        }
    }
    if (!found) {
        import runtime.host_actions : findBuiltinHostActionBlock, executeHostActionBlock;
        LogicBlock hostBlk;
        if (findBuiltinHostActionBlock(blockName, hostBlk)) {
            ulong tHost0 = monotonicNs();
            auto res = executeHostActionBlock(hostBlk.name, kwOverrides);
            double durMs = cast(double)(monotonicNs() - tHost0) / 1_000_000.0;
            durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;
            res["duration_ms"] = JSONValue(durMs);
            return res;
        }
        JSONValue err = parseJSON("{}");
        err["ok"] = JSONValue(false);
        err["error"] = JSONValue("Function Block not found: " ~ blockName);
        return err;
    }
    auto res = executeBlockRef(localBlk, testArgsStr, kwOverrides, fromCyclicTask);
    if (!fromCyclicTask) {
        pollQueueShmCommands();
    }
    return res;
}

JSONValue buildBlockJson(const ref LogicBlock b) {
    JSONValue o = parseJSON("{}");
    o["block_id"] = JSONValue(b.block_id.length ? b.block_id : ("blk_" ~ b.name));
    o["name"] = JSONValue(b.name);
    o["block_type"] = JSONValue(normalizeBlockType(b.block_type));
    o["family"] = JSONValue(b.family.length ? b.family : "GENERAL");
    o["category"] = JSONValue(b.category.length ? b.category : "GENERAL");
    o["parent_block"] = JSONValue(b.parent_block);
    o["params_spec"] = JSONValue(b.params_spec);
    o["params"] = JSONValue(b.params.length ? b.params : b.params_spec);
    o["params_json"] = JSONValue(b.params_json.length ? b.params_json : "[]");
    o["task_name"] = JSONValue(b.task_name.length ? b.task_name : "NONE");
    o["task_order"] = JSONValue(b.task_order);
    o["trigger_mode"] = JSONValue(b.trigger_mode);
    o["enabled"] = JSONValue(b.enabled ? 1 : 0);
    o["description"] = JSONValue(b.description);
    o["code"] = JSONValue(b.code);
    o["current_rev"] = JSONValue(b.current_rev);
    o["last_author"] = JSONValue(b.last_author);
    o["last_run"] = JSONValue(b.last_run);
    o["last_status"] = JSONValue(b.last_status);
    o["last_output"] = JSONValue(b.last_output);
    o["last_duration_ms"] = JSONValue(b.last_duration_ms);
    o["run_count"] = JSONValue(b.run_count);
    o["abi_tag"] = JSONValue(b.abi_tag);
    o["allow_remote_rpc"] = JSONValue(b.allow_remote_rpc);
    o["faulted"] = JSONValue(b.faulted);
    o["last_error"] = JSONValue(b.last_error);
    o["bob_exposure"] = JSONValue(normalizeBlockBobExposure(b.bob_exposure));
    o["bob_min_tier"] = JSONValue(clampBlockBobMinTier(b.bob_min_tier));
    o["bob_require_confirm"] = JSONValue(b.bob_require_confirm);
    o["bob_spoken_alias"] = JSONValue(b.bob_spoken_alias);
    o["execution_class"] = JSONValue(normalizeBlockExecutionClass(b.execution_class));
    return o;
}
