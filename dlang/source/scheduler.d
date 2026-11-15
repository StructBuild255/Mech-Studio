module scheduler;

import core.thread : Thread;
import core.time : dur;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.sync.mutex : Mutex;
import core.stdc.time : time_t, time;
import core.sys.posix.time : timespec, clock_gettime, CLOCK_MONOTONIC, clockid_t;
import core.sys.posix.unistd : sysconf, _SC_NPROCESSORS_ONLN;
import core.sys.posix.pthread : pthread_t, pthread_self, pthread_kill, pthread_setschedparam;
import core.sys.posix.sched : sched_param, SCHED_FIFO, SCHED_OTHER;
import core.sys.posix.sys.mman : mlockall, MCL_CURRENT, MCL_FUTURE;
import core.sys.posix.signal : SIGUSR2;
import std.string : strip, toUpper, toLower, split, join;
import std.algorithm : sort;
import std.conv : to;
import std.json;
import std.format : format;
import std.math : fmax;
import shm_gvl;
import block_compiler;
import hal_io;
import runtime.blackbox : recordBlackboxEvent, BlackboxEventType, BlackboxSeverity;

enum int LINUX_TIMER_ABSTIME = 1;
extern(C) int clock_nanosleep(clockid_t clock_id, int flags, const(timespec)* request, timespec* remain) nothrow @nogc;
extern(C) long syscall(long number, ...) nothrow @nogc;
extern(C) int sched_getcpu() nothrow @nogc;
extern(C) int sched_setaffinity(int pid, size_t cpusetsize, const(ulong)* mask) nothrow @nogc;

int getHostCpuCoreCount() nothrow @nogc {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) return 1;
    if (n > 64) return 64;
    return cast(int)n;
}

void applyTaskThreadAffinity(int targetCore) nothrow @nogc {
    ulong[16] mask = 0; // 128 bytes = 1024 bits (glibc cpu_set_t size)
    int numCores = getHostCpuCoreCount();
    if (targetCore >= 0 && targetCore < numCores && targetCore < 64) {
        mask[0] = (1UL << targetCore);
        sched_setaffinity(0, mask.sizeof, mask.ptr);
        // Attempt real-time memory lock + SCHED_FIFO priority (graceful fallback if unprivileged)
        mlockall(MCL_CURRENT | MCL_FUTURE);
        sched_param sp;
        sp.sched_priority = 50;
        pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
    } else {
        mask[0] = (numCores >= 64) ? ~0UL : ((1UL << numCores) - 1UL);
        sched_setaffinity(0, mask.sizeof, mask.ptr);
        sched_param sp;
        sp.sched_priority = 0;
        pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
    }
}

string normalizeOwnedFamiliesCsv(string raw) {
    string[] parts;
    bool[string] seen;
    foreach (tok; raw.split(",")) {
        string clean = sanitizeFamilyIdent(tok.strip()).toUpper();
        if (clean.length == 0) continue;
        if (clean !in seen) {
            seen[clean] = true;
            parts ~= clean;
        }
    }
    return parts.join(",");
}

string[] parseOwnedFamiliesList(string raw) {
    string[] parts;
    bool[string] seen;
    foreach (tok; raw.split(",")) {
        string clean = sanitizeFamilyIdent(tok.strip()).toUpper();
        if (clean.length == 0) continue;
        if (clean !in seen) {
            seen[clean] = true;
            parts ~= clean;
        }
    }
    return parts;
}

int getLinuxKernelTid() nothrow @nogc {
    version (X86_64) {
        enum long SYS_gettid = 186;
        return cast(int)syscall(SYS_gettid);
    } else version (AArch64) {
        enum long SYS_gettid = 178;
        return cast(int)syscall(SYS_gettid);
    } else version (ARM) {
        enum long SYS_gettid = 224;
        return cast(int)syscall(SYS_gettid);
    } else {
        return 0;
    }
}

struct PlcTask {
    string task_name;
    double interval_ms = 1000.0;
    string display_unit = "sec";
    string schedule_at = "06:00 AM";
    int priority = 10;
    bool enabled = true;
    string description = "";
    double last_cycle_ms = 0.0;
    double last_cycle_us = 0.0;
    double max_cycle_ms = 0.0;
    long cycle_count = 0;
    string last_run = "NEVER";
    int max_consec_faults = 3;
    int consec_faults = 0;
    string on_fault_block = "NONE";
    int overrun_count = 0;
    int exceed_count = 0;
    int cpu_core = -1;
    int active_core = 0;
    string thread_state = "IDLE";
    string owned_families = "";
    string status = "READY";
    int shm_slot = -1;
    int os_tid = 0;
    uint generation = 0;
    bool thread_active = false;
    bool is_running = false;
    bool dirty_telemetry = false;
    ulong exec_start_ns = 0;
    ulong last_wd_signal_ns = 0;
    bool wd_3x_emergency_tripped = false;
    ulong last_jitter_bb_ns = 0;
    pthread_t exec_pthread;
    string active_block_name = "";
}

__gshared PlcTask[] g_tasks;
__gshared Mutex g_task_mutex;
__gshared bool g_cyclic_enabled = true;
__gshared bool g_safe_mode = false;
__gshared ulong g_tick_count = 0;
__gshared bool g_scheduler_running = false;

// Audit Pass 2: Process-wide monotonically increasing task-thread generation.
// Previously each PlcTask.generation restarted at 0 whenever g_tasks was rebuilt
// (hydrateFromActiveDb, task delete+recreate). A still-sleeping old thread whose
// expectedGen happened to equal the new thread's generation kept running ->
// two OS threads scanning the same Master Task. Must be called under g_task_mutex.
__gshared uint g_task_generation_seq = 0;
shared int g_active_task_threads = 0;
__gshared bool g_watchdog_monitor_started = false;
__gshared int g_loop_ticks_slot = -2;
__gshared uint g_loop_ticks_schema_gen = uint.max;

private time_t _t_sched_now_sec = 0;
private string _t_sched_now_str = "00:00:00";

private string schedulerCachedNowTimeStr() {
    time_t cur = time(null);
    if (cur == _t_sched_now_sec && _t_sched_now_str.length > 0) {
        return _t_sched_now_str;
    }
    _t_sched_now_sec = cur;
    _t_sched_now_str = nowTimeStr();
    return _t_sched_now_str;
}

void setPlcCyclicState(bool cyclicEnabled, bool safeMode, string reason = "STATE_TRANSITION") nothrow {
    bool prevCyclic = g_cyclic_enabled;
    bool prevSafe = g_safe_mode;
    bool wasRunning = (prevCyclic && !prevSafe);
    g_cyclic_enabled = cyclicEnabled;
    g_safe_mode = safeMode;
    bool nowRunning = (g_cyclic_enabled && !g_safe_mode);
    if (prevCyclic != cyclicEnabled || prevSafe != safeMode) {
        string stLabel = safeMode ? "SAFE_MODE" : (cyclicEnabled ? "RUN" : "PAUSED");
        recordBlackboxEvent(
            BlackboxEventType.PLC_STATE_CHANGE,
            safeMode ? BlackboxSeverity.CRITICAL : BlackboxSeverity.INFO,
            stLabel,
            reason
        );
    }
    if (wasRunning && !nowRunning) {
        if (g_safe_mode) {
            halForceSafeOutputs(reason.length ? reason : "SAFE_MODE");
        } else if (g_safe_outputs_on_pause) {
            halForceSafeOutputs(reason.length ? reason : "SCHEDULER_PAUSE");
        }
    }
}

uint nextTaskGeneration() nothrow @nogc {
    return ++g_task_generation_seq;
}

void spawnTaskWatchdogMonitor() {
    if (g_watchdog_monitor_started) return;
    g_watchdog_monitor_started = true;
    auto wt = new Thread({
        detachCurrentThread();
        while (true) {
            try {
                Thread.sleep(dur!"msecs"(50));
                {
                    import runtime.job_queue : pollQueueShmCommands;
                    pollQueueShmCommands();
                }
                if (g_task_mutex is null) continue;
                ulong nowNs = monotonicNs();
                bool trigger3xEmergency = false;
                string emergencyTask = "";
                string emergencyBlock = "";
                double emergencyElapsedMs = 0.0;
                synchronized (g_task_mutex) {
                    for (size_t i = 0; i < g_tasks.length; i++) {
                        auto t = &g_tasks[i];
                        if (!t.is_running || t.exec_start_ns == 0 || nowNs <= t.exec_start_ns) continue;
                        double limitMs = t.interval_ms * 5.0;
                        if (limitMs < 1000.0) limitMs = 1000.0;
                        ulong limitNs = cast(ulong)(limitMs * 1_000_000.0);
                        ulong elapsedNs = nowNs - t.exec_start_ns;
                        if (elapsedNs >= 3UL * limitNs && !t.wd_3x_emergency_tripped) {
                            t.wd_3x_emergency_tripped = true;
                            t.status = "FAULT";
                            t.thread_state = "FAULT";
                            t.dirty_telemetry = true;
                            trigger3xEmergency = true;
                            emergencyTask = t.task_name;
                            emergencyBlock = t.active_block_name;
                            emergencyElapsedMs = cast(double)elapsedNs / 1_000_000.0;
                        }
                        if (elapsedNs > limitNs) {
                            if (t.last_wd_signal_ns == 0 || (nowNs > t.last_wd_signal_ns && nowNs - t.last_wd_signal_ns >= limitNs)) {
                                t.overrun_count++;
                                t.exceed_count = t.overrun_count;
                                t.status = "FAULT";
                                t.thread_state = "FAULT";
                                t.dirty_telemetry = true;
                                t.last_wd_signal_ns = nowNs;
                                recordBlackboxEvent(
                                    BlackboxEventType.WATCHDOG_COOP_TRIP,
                                    BlackboxSeverity.FAULT,
                                    t.task_name,
                                    t.active_block_name.length ? t.active_block_name : "TASK_WATCHDOG_OVERRUN",
                                    t.shm_slot,
                                    elapsedNs / 1000UL,
                                    SIGUSR2
                                );
                                if (t.exec_pthread != pthread_t.init) {
                                    pthread_kill(t.exec_pthread, SIGUSR2);
                                }
                            }
                        }
                    }
                }
                if (trigger3xEmergency) {
                    g_safe_mode = true;
                    g_cyclic_enabled = false;
                    recordBlackboxEvent(
                        BlackboxEventType.WATCHDOG_EMERG_TRIP,
                        BlackboxSeverity.CRITICAL,
                        emergencyTask,
                        emergencyBlock.length ? emergencyBlock : "WATCHDOG_3X_EMERGENCY",
                        -1,
                        cast(ulong)(emergencyElapsedMs * 1000.0),
                        SIGUSR2
                    );
                    recordBlackboxEvent(
                        BlackboxEventType.PLC_STATE_CHANGE,
                        BlackboxSeverity.CRITICAL,
                        "SAFE_MODE",
                        "WATCHDOG_3X_EMERGENCY"
                    );
                    halForceSafeOutputs("WATCHDOG_3X_EMERGENCY");
                    addLog("FAULT", emergencyTask, format(
                        "CRITICAL WATCHDOG 3X OVERRUN (%.0f ms in block '%s'): Forced hardware SAFE_MODE & de-energized all physical outputs",
                        emergencyElapsedMs, emergencyBlock.length ? emergencyBlock : "unknown"));
                }
            } catch (Throwable) {}
        }
    });
    wt.isDaemon = true;
    wt.start();
}

void initScheduler() {
    if (g_task_mutex is null) {
        g_task_mutex = newPiMutex();
    }
    spawnTaskWatchdogMonitor();
}

/// Stop and quiesce all cyclic PLC task threads before mutating `g_blocks` or replacing `g_db` (`F-07`).
void quiesceAllTaskThreads() {
    initScheduler();
    g_scheduler_running = false;
    bumpScheduleGen();
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            g_tasks[i].generation = nextTaskGeneration();
        }
    }
    for (int waitIter = 0; waitIter < 120; waitIter++) {
        bool anyBusy = (atomicLoad(g_active_task_threads) > 0);
        if (!anyBusy) {
            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.is_running || t.thread_active) {
                        anyBusy = true;
                        break;
                    }
                }
            }
        }
        if (!anyBusy) break;
        Thread.sleep(dur!"msecs"(5));
    }
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            g_tasks[i].thread_active = false;
            g_tasks[i].os_tid = 0;
            if (g_tasks[i].status != "FAULT") {
                g_tasks[i].thread_state = "IDLE";
            }
        }
    }
}

void resetTaskWatchdogForBlock(string blockName, string taskName, string family, double cleanDurationMs = -1.0) nothrow {
    try {
        initScheduler();
        string upTask = taskName.strip().toUpper();
        string upFam = sanitizeFamilyIdent(family.strip()).toUpper();
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                auto t = &g_tasks[i];
                bool matches = (upTask.length > 0 && t.task_name.strip().toUpper() == upTask);
                if (!matches && upFam.length > 0 && upFam != "GENERAL") {
                    foreach (of; parseOwnedFamiliesList(t.owned_families)) {
                        if (of == upFam) { matches = true; break; }
                    }
                }
                if (!matches) continue;
                if (t.status == "FAULT" || t.consec_faults > 0 || t.thread_state == "FAULT") {
                    t.consec_faults = 0;
                    t.status = "OK";
                    t.thread_state = (t.enabled && g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                    t.dirty_telemetry = true;
                    if (cleanDurationMs >= 0.0) {
                        t.last_cycle_ms = cleanDurationMs;
                        t.last_cycle_us = cast(long)(cleanDurationMs * 100000.0 + 0.5) / 100.0;
                        t.max_cycle_ms = cleanDurationMs;
                        t.last_run = nowTimeStr();
                    } else if (t.max_cycle_ms > 1000.0) {
                        t.max_cycle_ms = 0.0;
                    }
                    if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                        auto ts = &g_mech_shm.tasks[t.shm_slot];
                        ts.status_code = 0;
                        ts.last_err[0] = 0;
                        if (cleanDurationMs >= 0.0) {
                            ts.last_cycle_ms = t.last_cycle_ms;
                            ts.last_cycle_us = t.last_cycle_us;
                            ts.max_cycle_ms = t.max_cycle_ms;
                        }
                    }
                }
            }
        }
    } catch (Throwable) {}
}

// Thread-local cache of sorted block names per task, rebuilt only when g_schedule_gen changes ([HIGH-11])
string[][string] tls_task_blocks_cache;
ulong[string] tls_task_blocks_gen;

bool eqTaskName(string a, string b) nothrow @nogc {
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

void runSingleTaskCycle(string taskName) {
    initScheduler();
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            if (eqTaskName(g_tasks[i].task_name, taskName)) {
                if (g_tasks[i].is_running) {
                    // Previous scan is still executing — skip overlapping execution
                    g_tasks[i].overrun_count++;
                    g_tasks[i].exceed_count = g_tasks[i].overrun_count;
                    g_tasks[i].dirty_telemetry = true;
                    return;
                }
                g_tasks[i].is_running = true;
                g_tasks[i].thread_state = "RUNNING";
                break;
            }
        }
    }
    scope(exit) {
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (eqTaskName(g_tasks[i].task_name, taskName)) {
                    g_tasks[i].is_running = false;
                    g_tasks[i].exec_start_ns = 0;
                    g_tasks[i].last_wd_signal_ns = 0;
                    g_tasks[i].wd_3x_emergency_tripped = false;
                    g_tasks[i].active_block_name = "";
                    break;
                }
            }
        }
    }

    ulong t0 = monotonicNs();
    bool anyFault = false;
    string faultMsg = "";
    int curCore = sched_getcpu();
    if (curCore < 0) curCore = 0;

    // Gather names of blocks assigned to this task sorted by task_order (cached per thread until g_schedule_gen changes)
    ulong curSchedGen = getScheduleGen();
    string[] blkNames;
    auto pCachedGen = taskName in tls_task_blocks_gen;
    if (pCachedGen !is null && *pCachedGen == curSchedGen) {
        if (auto pCachedList = taskName in tls_task_blocks_cache) {
            blkNames = *pCachedList;
        }
    } else {
        string upperTaskName = taskName.strip().toUpper();
        synchronized (g_block_mutex) {
            struct OrderPair { int order; string name; }
            OrderPair[] pairs;
            for (size_t i = 0; i < g_blocks.length; i++) {
                if (g_blocks[i].enabled && eqTaskName(g_blocks[i].task_name, upperTaskName)) {
                    pairs ~= OrderPair(g_blocks[i].task_order, g_blocks[i].name);
                }
            }
            pairs.sort!((a, b) => a.order != b.order ? a.order < b.order : a.name < b.name);
            foreach (p; pairs) blkNames ~= p.name;
        }
        tls_task_blocks_cache[taskName] = blkNames;
        tls_task_blocks_gen[taskName] = curSchedGen;
    }

    pthread_t selfPt = pthread_self();
    foreach (bName; blkNames) {
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (eqTaskName(g_tasks[i].task_name, taskName)) {
                    g_tasks[i].exec_start_ns = monotonicNs();
                    g_tasks[i].last_wd_signal_ns = 0;
                    g_tasks[i].wd_3x_emergency_tripped = false;
                    g_tasks[i].exec_pthread = selfPt;
                    g_tasks[i].active_block_name = bName;
                    break;
                }
            }
        }
        try {
            auto res = executeBlockByName(bName, "", null, true);
            if ("ok" in res && res["ok"].type == JSONType.false_) {
                bool isDisarmed = ("disarmed" in res && res["disarmed"].type == JSONType.true_);
                if (!isDisarmed) {
                    anyFault = true;
                    if ("error" in res && res["error"].type == JSONType.string) {
                        faultMsg = res["error"].str;
                    }
                }
            }
        } catch (Throwable e) {
            anyFault = true;
            faultMsg = e.msg.length ? e.msg : "Unhandled block panic";
        }
        synchronized (g_task_mutex) {
            for (size_t i = 0; i < g_tasks.length; i++) {
                if (eqTaskName(g_tasks[i].task_name, taskName)) {
                    g_tasks[i].exec_start_ns = 0;
                    g_tasks[i].last_wd_signal_ns = 0;
                    g_tasks[i].wd_3x_emergency_tripped = false;
                    g_tasks[i].active_block_name = "";
                    break;
                }
            }
        }
    }

    // Sync HAL I/O after scan (GVL watcher triggers are dispatched asynchronously by shm_gvl worker thread)
    mech_hal_sync_io();

    ulong t1 = monotonicNs();
    double durUs = cast(double)(t1 - t0) / 1_000.0;
    durUs = cast(long)(durUs * 100.0 + 0.5) / 100.0;
    double durMs = cast(double)(t1 - t0) / 1_000_000.0;
    durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;

    g_tick_count++;
    if (g_mech_shm !is null) {
        uint curGen = atomicLoad(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        int loopTicksIdx = g_loop_ticks_slot;
        if (loopTicksIdx == -2 || g_loop_ticks_schema_gen != curGen) {
            loopTicksIdx = getGlobalSlotIndex("loop_ticks");
            g_loop_ticks_slot = loopTicksIdx;
            g_loop_ticks_schema_gen = curGen;
        }
        if (loopTicksIdx >= 0) {
            mech_gvl_set_int_slot(loopTicksIdx, cast(long)g_tick_count);
        }
        g_mech_shm.header.engine_heartbeat_ns = t1;
    }

    string faultRecoveryBlock = "";
    bool watchdogTripped = false;
    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            if (eqTaskName(g_tasks[i].task_name, taskName)) {
                auto t = &g_tasks[i];
                t.cycle_count++;
                t.last_cycle_ms = durMs;
                t.last_cycle_us = durUs;
                if (durMs > t.max_cycle_ms) t.max_cycle_ms = durMs;
                t.last_run = schedulerCachedNowTimeStr();
                t.active_core = curCore;
                t.dirty_telemetry = true;
                if (t.interval_ms > 0 && durMs > t.interval_ms * 0.5) {
                    if (t.last_jitter_bb_ns == 0 || (t1 > t.last_jitter_bb_ns && t1 - t.last_jitter_bb_ns >= 1_000_000_000UL)) {
                        t.last_jitter_bb_ns = t1;
                        recordBlackboxEvent(
                            BlackboxEventType.SCAN_JITTER_SPIKE,
                            durMs > t.interval_ms ? BlackboxSeverity.FAULT : BlackboxSeverity.WARN,
                            t.task_name,
                            "SCAN_DURATION_SPIKE",
                            t.shm_slot,
                            cast(ulong)durUs,
                            cast(int)t.interval_ms
                        );
                    }
                }
                if (durMs > t.interval_ms && t.interval_ms > 0) {
                    t.overrun_count++;
                }
                t.exceed_count = t.overrun_count;
                if (anyFault) {
                    t.consec_faults++;
                    t.status = "FAULT";
                    t.thread_state = "FAULT";
                    if (t.max_consec_faults > 0 && t.consec_faults >= t.max_consec_faults) {
                        watchdogTripped = true;
                        if (t.on_fault_block.length > 0 && t.on_fault_block.toUpper() != "NONE") {
                            faultRecoveryBlock = t.on_fault_block;
                        }
                        if (t.consec_faults == t.max_consec_faults) {
                            recordBlackboxEvent(
                                BlackboxEventType.WATCHDOG_EMERG_TRIP,
                                BlackboxSeverity.FAULT,
                                t.task_name,
                                faultMsg.length ? faultMsg : "MAX_CONSEC_FAULTS_TRIPPED",
                                t.shm_slot,
                                cast(ulong)durUs,
                                t.consec_faults
                            );
                            addLog("FAULT", t.task_name, format("Watchdog tripped (%d/%d consecutive faults) -> Safe-Off outputs%s: %s",
                                t.consec_faults, t.max_consec_faults,
                                faultRecoveryBlock.length > 0 ? " & triggering " ~ faultRecoveryBlock : "",
                                faultMsg));
                        }
                    }
                } else {
                    t.consec_faults = 0;
                    t.status = "OK";
                    t.thread_state = (t.enabled && g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                }

                if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                    auto ts = &g_mech_shm.tasks[t.shm_slot];
                    ts.cycle_count = cast(ulong)t.cycle_count;
                    ts.last_cycle_ms = durMs;
                    ts.last_cycle_us = durUs;
                    ts.max_cycle_ms = t.max_cycle_ms;
                    ts.last_run_ns = t1;
                    ts.status_code = watchdogTripped ? 2 : (anyFault ? 1 : 0);
                    if (t.os_tid > 0) ts.os_tid = t.os_tid;
                    if (anyFault && faultMsg.length > 0) {
                        copyStrToFixed(ts.last_err, faultMsg);
                    }
                }
                break;
            }
        }
    }

    if (watchdogTripped) {
        forceTaskWatchdogOutputsSafeOff(taskName);
    }
    if (faultRecoveryBlock.length > 0) {
        try {
            executeBlockByName(faultRecoveryBlock, "", null, true);
            mech_hal_sync_io();
        } catch (Throwable) {}
    }
    {
        import runtime.job_queue : pollQueueShmCommands;
        pollQueueShmCommands();
    }
}

void spawnTaskThread(string taskName, uint expectedGen) {
    atomicOp!"+="(g_active_task_threads, 1);
    auto thr = new Thread({
        detachCurrentThread(); // task threads exit on disable/resync: release pthread stack
        scope(exit) {
            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.task_name == taskName && t.generation == expectedGen) {
                        t.thread_active = false;
                        t.os_tid = 0;
                        t.thread_state = "IDLE";
                        break;
                    }
                }
            }
            atomicOp!"-="(g_active_task_threads, 1);
        }

        int tid = getLinuxKernelTid();
        int appliedCore = -999;
        synchronized (g_task_mutex) {
            foreach (ref t; g_tasks) {
                if (t.task_name == taskName && t.generation == expectedGen) {
                    t.os_tid = tid;
                    t.thread_state = (g_cyclic_enabled && !g_safe_mode && t.enabled) ? "RUNNING" : "IDLE";
                    if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                        g_mech_shm.tasks[t.shm_slot].os_tid = tid;
                    }
                    break;
                }
            }
        }

        timespec nextWake;
        clock_gettime(CLOCK_MONOTONIC, &nextWake);

        while (g_scheduler_running) {
            bool stillValid = false;
            bool taskEnabled = false;
            int desiredCore = -1;
            ulong intervalNs = 1_000_000_000UL;

            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.task_name == taskName && t.generation == expectedGen) {
                        stillValid = true;
                        taskEnabled = t.enabled;
                        desiredCore = t.cpu_core;
                        double ms = t.interval_ms >= 1.0 ? t.interval_ms : 1.0;
                        intervalNs = cast(ulong)(ms * 1_000_000.0);
                        break;
                    }
                }
            }
            if (!stillValid || !taskEnabled) break;

            if (desiredCore != appliedCore) {
                applyTaskThreadAffinity(desiredCore);
                appliedCore = desiredCore;
            }
            int curCore = sched_getcpu();
            if (curCore < 0) curCore = (desiredCore >= 0 ? desiredCore : 0);
            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.task_name == taskName && t.generation == expectedGen) {
                        t.active_core = curCore;
                        if (t.status != "FAULT") {
                            t.thread_state = (g_cyclic_enabled && !g_safe_mode && t.enabled) ? "RUNNING" : "IDLE";
                        }
                        break;
                    }
                }
            }

            if (g_cyclic_enabled && !g_safe_mode && taskEnabled) {
                try {
                    runSingleTaskCycle(taskName);
                } catch (Throwable) {}
            }

            // Advance nextWake by intervalNs with zero drift
            ulong totalNsec = cast(ulong)nextWake.tv_nsec + intervalNs;
            nextWake.tv_sec += cast(typeof(nextWake.tv_sec))(totalNsec / 1_000_000_000UL);
            nextWake.tv_nsec = cast(typeof(nextWake.tv_nsec))(totalNsec % 1_000_000_000UL);

            // If nextWake fell behind current monotonic clock (e.g. after pause), resync
            timespec nowTs;
            clock_gettime(CLOCK_MONOTONIC, &nowTs);
            if (nextWake.tv_sec < nowTs.tv_sec || (nextWake.tv_sec == nowTs.tv_sec && nextWake.tv_nsec < nowTs.tv_nsec)) {
                ulong resetNs = cast(ulong)nowTs.tv_nsec + intervalNs;
                nextWake.tv_sec = nowTs.tv_sec + cast(typeof(nextWake.tv_sec))(resetNs / 1_000_000_000UL);
                nextWake.tv_nsec = cast(typeof(nextWake.tv_nsec))(resetNs % 1_000_000_000UL);
            }

            // Sleep in <= 50ms chunks so disabled/quiesced tasks exit rapidly
            enum ulong MAX_CHUNK_NS = 50_000_000UL;
            while (g_scheduler_running) {
                clock_gettime(CLOCK_MONOTONIC, &nowTs);
                ulong nowTotalNs = cast(ulong)nowTs.tv_sec * 1_000_000_000UL + cast(ulong)nowTs.tv_nsec;
                ulong wakeTotalNs = cast(ulong)nextWake.tv_sec * 1_000_000_000UL + cast(ulong)nextWake.tv_nsec;
                if (nowTotalNs >= wakeTotalNs) break;

                ulong remNs = wakeTotalNs - nowTotalNs;
                if (remNs <= MAX_CHUNK_NS) {
                    clock_nanosleep(CLOCK_MONOTONIC, LINUX_TIMER_ABSTIME, &nextWake, null);
                    timespec postTs;
                    if (clock_gettime(CLOCK_MONOTONIC, &postTs) == 0 && intervalNs > 0) {
                        ulong postNs = cast(ulong)postTs.tv_sec * 1_000_000_000UL + cast(ulong)postTs.tv_nsec;
                        if (postNs > wakeTotalNs && (postNs - wakeTotalNs) > (intervalNs / 2UL)) {
                            ulong jitterUs = (postNs - wakeTotalNs) / 1000UL;
                            recordBlackboxEvent(
                                BlackboxEventType.SCAN_JITTER_SPIKE,
                                BlackboxSeverity.WARN,
                                taskName,
                                "WAKEUP_SCHED_JITTER",
                                -1,
                                jitterUs,
                                cast(int)(intervalNs / 1_000_000UL)
                            );
                        }
                    }
                    break;
                } else {
                    ulong stepTotalNs = nowTotalNs + MAX_CHUNK_NS;
                    timespec stepWake;
                    stepWake.tv_sec = cast(typeof(stepWake.tv_sec))(stepTotalNs / 1_000_000_000UL);
                    stepWake.tv_nsec = cast(typeof(stepWake.tv_nsec))(stepTotalNs % 1_000_000_000UL);
                    clock_nanosleep(CLOCK_MONOTONIC, LINUX_TIMER_ABSTIME, &stepWake, null);

                    bool keepWaiting = false;
                    synchronized (g_task_mutex) {
                        foreach (ref t; g_tasks) {
                            if (t.task_name == taskName && t.generation == expectedGen && t.enabled) {
                                keepWaiting = true;
                                break;
                            }
                        }
                    }
                    if (!keepWaiting) break;
                }
            }
        }
    });
    thr.isDaemon = true;
    thr.start();
}

void syncAllTaskThreads() {
    initScheduler();
    g_scheduler_running = true;
    bumpScheduleGen();

    // Hydrate cached DLANG / CPP .so blobs, then eagerly precompile active blocks on SCHED_OTHER before starting SCHED_FIFO threads
    emitSharedHeaderFiles();
    generateMechSdkFiles(false);
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; i++) {
            string bt = normalizeBlockType(g_blocks[i].block_type);
            if (bt == "DLANG" || bt == "CPP") {
                if (g_blocks[i].entry_fn is null) {
                    hydrateBlockFromCachedBlob(g_blocks[i]);
                }
            }
        }
    }
    precompileAllActiveBlocks();

    synchronized (g_task_mutex) {
        for (size_t i = 0; i < g_tasks.length; i++) {
            uint ivMs = cast(uint)fmax(1.0, g_tasks[i].interval_ms);
            g_tasks[i].shm_slot = findOrAllocateTaskSlot(g_tasks[i].task_name, ivMs, g_tasks[i].enabled);
            g_tasks[i].exceed_count = g_tasks[i].overrun_count;
            if (g_tasks[i].enabled) {
                if (!g_tasks[i].thread_active) {
                    g_tasks[i].generation = nextTaskGeneration();
                    uint gen = g_tasks[i].generation;
                    g_tasks[i].thread_active = true;
                    g_tasks[i].thread_state = (g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                    spawnTaskThread(g_tasks[i].task_name, gen);
                }
            } else {
                g_tasks[i].generation = nextTaskGeneration();
                g_tasks[i].thread_active = false;
                g_tasks[i].os_tid = 0;
                g_tasks[i].thread_state = "IDLE";
            }
        }
    }
}

JSONValue buildTaskJson(const ref PlcTask t) {
    JSONValue o = parseJSON("{}");
    o["task_name"] = JSONValue(t.task_name);
    o["interval_ms"] = JSONValue(t.interval_ms);
    o["display_unit"] = JSONValue(t.display_unit.length ? t.display_unit : "sec");
    o["schedule_at"] = JSONValue(t.schedule_at);
    o["priority"] = JSONValue(t.priority);
    o["enabled"] = JSONValue(t.enabled ? 1 : 0);
    o["description"] = JSONValue(t.description);
    o["last_cycle_ms"] = JSONValue(t.last_cycle_ms);
    o["last_cycle_us"] = JSONValue(t.last_cycle_us);
    o["max_cycle_ms"] = JSONValue(t.max_cycle_ms);
    o["cycle_count"] = JSONValue(t.cycle_count);
    o["last_run"] = JSONValue(t.last_run);
    o["max_consec_faults"] = JSONValue(t.max_consec_faults);
    o["consec_faults"] = JSONValue(t.consec_faults);
    o["on_fault_block"] = JSONValue(t.on_fault_block.length ? t.on_fault_block : "NONE");
    int exCount = t.exceed_count > t.overrun_count ? t.exceed_count : t.overrun_count;
    o["overrun_count"] = JSONValue(exCount);
    o["exceed_count"] = JSONValue(exCount);
    o["cpu_core"] = JSONValue(t.cpu_core);
    o["active_core"] = JSONValue(t.active_core);
    string tState = t.thread_state.length ? t.thread_state : (t.enabled && g_cyclic_enabled && !g_safe_mode ? "RUNNING" : "IDLE");
    if (t.status == "FAULT") tState = "FAULT";
    else if (!t.enabled || !g_cyclic_enabled || g_safe_mode) tState = "IDLE";
    o["thread_state"] = JSONValue(tState);
    string normOwned = normalizeOwnedFamiliesCsv(t.owned_families);
    o["owned_families"] = JSONValue(normOwned);
    JSONValue[] ownedArr;
    foreach (fam; parseOwnedFamiliesList(normOwned)) {
        ownedArr ~= JSONValue(fam);
    }
    o["owned_families_list"] = JSONValue(ownedArr);
    o["status"] = JSONValue(t.status);
    o["os_tid"] = JSONValue(t.os_tid);
    o["shm_slot"] = JSONValue(t.shm_slot);

    double ms = t.interval_ms > 0 ? t.interval_ms : 1000.0;
    string u = t.display_unit.toLower();
    double rv = ms / 1000.0;
    if (u == "ms") rv = ms;
    else if (u == "min") rv = ms / 60000.0;
    else if (u == "hr") rv = ms / 3600000.0;
    o["rate_val"] = JSONValue(rv);

    return o;
}
