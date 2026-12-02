module scheduler;

import core.thread : Thread;
import core.thread.osthread : createLowLevelThread, joinLowLevelThread;
import core.thread.threadbase : findLowLevelThread;
import core.thread.types : ThreadID;
import core.time : dur;
import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.sync.mutex : Mutex;
import core.stdc.errno : errno;
import core.stdc.math : fabs;
import core.stdc.string : memset, strlen;
import core.stdc.time : time_t, time;
import core.sys.posix.time : timespec, clock_gettime, CLOCK_MONOTONIC, clockid_t;
import core.sys.posix.unistd : sysconf, _SC_NPROCESSORS_ONLN;
import core.sys.posix.pthread : pthread_t, pthread_self, pthread_kill, pthread_setschedparam;
import core.sys.posix.sched : sched_param, SCHED_FIFO, SCHED_OTHER;
import core.sys.posix.sys.mman : mlock, mlockall, MCL_CURRENT, MCL_FUTURE;
import core.sys.posix.signal : SIGUSR2;
import std.string : strip, toUpper, toLower, split, join;
import std.algorithm : sort;
import std.conv : to;
import std.json;
import std.format : format;
import std.math : fmax;
import shm_gvl;
import runtime.so_compiler;
import runtime.sdk_codegen;
import runtime.sandbox_exec;
import hal.hal_core;
import hal.hal_parport : halParportFastIngressNogc;
import hal.hal_comedi : halComediFastIngressNogc;
import hal.hal_mech_driver_net : halMechDriverNetFastIngressNogc;
import runtime.blackbox : recordBlackboxEvent, BlackboxEventType, BlackboxSeverity;
import runtime.axis_supervisor : axisSupervisorIngress, axisSupervisorEgress;
import runtime.equipment_bundles : bundleSupervisorIngress, bundleSupervisorEgress;
import runtime.control_plane : stepFsmRunner, stepSafetyInterlocks, stepMechScopeSample, flushFlightRingToSqlite;
import runtime.sim_backplane : isSimModeActive, stepSimBackplaneIngress, stepSimBackplaneEgress;
import runtime.job_queue : pollQueueShmCommands, pollQueueShmCommandsRtNogc;

enum int LINUX_TIMER_ABSTIME = 1;
enum int LINUX_PRIO_PROCESS  = 0;
extern(C) int clock_nanosleep(clockid_t clock_id, int flags, const(timespec)* request, timespec* remain) nothrow @nogc;
extern(C) long syscall(long number, ...) nothrow @nogc;
extern(C) int sched_getcpu() nothrow @nogc;
extern(C) int sched_setaffinity(int pid, size_t cpusetsize, const(ulong)* mask) nothrow @nogc;
extern(C) int setpriority(int which, uint who, int prio) nothrow @nogc;

int getHostCpuCoreCount() nothrow @nogc {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) return 1;
    if (n > 64) return 64;
    return cast(int)n;
}

// Explicit OS Real-Time Resource State (populated from actual syscall return codes + errno)
shared bool g_rt_mem_locked   = false;
shared bool g_rt_sched_fifo   = false;
shared bool g_rt_cpu_pinned   = false;
shared int  g_rt_last_errno   = 0;
shared bool g_require_rt      = false;
shared bool g_rt_shm_locked   = false;
shared bool g_rt_stack_locked = false;
shared bool g_rt_mlockall_ok  = false;
shared bool g_rt_probe_done   = false;

private void refreshRtMemLockedFlag() nothrow @nogc {
    const bool reqRt  = atomicLoad!(MemoryOrder.acq)(g_require_rt);
    const bool shmOk  = atomicLoad!(MemoryOrder.acq)(g_rt_shm_locked);
    const bool stkOk  = atomicLoad!(MemoryOrder.acq)(g_rt_stack_locked);
    const bool allOk  = atomicLoad!(MemoryOrder.acq)(g_rt_mlockall_ok);
    const bool locked = reqRt ? (allOk && shmOk) : (shmOk && stkOk);
    atomicStore!(MemoryOrder.rel)(g_rt_mem_locked, locked);
}

void recordRtShmMlockResult(int rc, int err) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_rt_shm_locked, rc == 0);
    if (rc != 0 && err != 0) {
        atomicStore!(MemoryOrder.rel)(g_rt_last_errno, err);
    }
    refreshRtMemLockedFlag();
}

void recordRtStackMlockResult(int rc, int err) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_rt_stack_locked, rc == 0);
    if (rc != 0 && err != 0) {
        atomicStore!(MemoryOrder.rel)(g_rt_last_errno, err);
    }
    refreshRtMemLockedFlag();
}

pragma(crt_constructor)
extern(C) private void registerSchedulerShmHooksCrt() nothrow @nogc {
    g_on_shm_mlock_result_cb = &recordRtShmMlockResult;
}

bool enforceProcessMlockAllIfRequired() nothrow @nogc {
    if (!atomicLoad!(MemoryOrder.acq)(g_require_rt)) {
        refreshRtMemLockedFlag();
        return true;
    }
    errno = 0;
    const int rc = mlockall(MCL_CURRENT | MCL_FUTURE);
    const int err = (rc == 0) ? 0 : errno;
    atomicStore!(MemoryOrder.rel)(g_rt_mlockall_ok, rc == 0);
    if (rc != 0 && err != 0) {
        atomicStore!(MemoryOrder.rel)(g_rt_last_errno, err);
    }
    refreshRtMemLockedFlag();
    return rc == 0;
}

void setRequireRtMode(bool requireRt) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_require_rt, requireRt);
    if (requireRt) {
        enforceProcessMlockAllIfRequired();
    } else {
        refreshRtMemLockedFlag();
    }
}

bool isRequireRtMode() nothrow @nogc {
    return atomicLoad!(MemoryOrder.acq)(g_require_rt);
}

bool isRtExecutionPermittedForLiveHw(const(MechShmLayout)* shm = null) nothrow @nogc {
    if (!atomicLoad!(MemoryOrder.acq)(g_require_rt)) return true;
    const(MechShmLayout)* targetShm = shm !is null ? shm : g_mech_shm;
    if (isSimModeActive(targetShm)) return true;
    return atomicLoad!(MemoryOrder.acq)(g_rt_sched_fifo) &&
           atomicLoad!(MemoryOrder.acq)(g_rt_mem_locked);
}

void applyTaskThreadAffinity(int targetCore, int rtPriority = 60) nothrow @nogc {
    ulong[16] mask = 0; // 128 bytes = 1024 bits (glibc cpu_set_t size)
    int numCores = getHostCpuCoreCount();
    if (targetCore >= 0 && targetCore < numCores && targetCore < 64) {
        mask[0] = (1UL << targetCore);
    } else {
        mask[0] = (numCores >= 64) ? ~0UL : ((1UL << numCores) - 1UL);
    }
    errno = 0;
    const int affRc = sched_setaffinity(0, mask.sizeof, mask.ptr);
    if (affRc == 0) {
        atomicStore!(MemoryOrder.rel)(g_rt_cpu_pinned, true);
    } else {
        const int affErr = errno;
        atomicStore!(MemoryOrder.rel)(g_rt_cpu_pinned, false);
        if (affErr != 0) atomicStore!(MemoryOrder.rel)(g_rt_last_errno, affErr);
    }

    sched_param sp;
    if (rtPriority > 0) {
        // Unregistered @nogc createLowLevelThread: SCHED_FIFO (pthread_setschedparam returns positive errno directly!)
        sp.sched_priority = rtPriority;
        const int fifoRc = pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
        if (fifoRc == 0) {
            atomicStore!(MemoryOrder.rel)(g_rt_sched_fifo, true);
        } else {
            atomicStore!(MemoryOrder.rel)(g_rt_sched_fifo, false);
            atomicStore!(MemoryOrder.rel)(g_rt_last_errno, fifoRc);
            sp.sched_priority = 0;
            pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
            setpriority(LINUX_PRIO_PROCESS, 0U, -5);
        }
        atomicStore!(MemoryOrder.rel)(g_rt_probe_done, true);
    } else {
        // Legacy GC-registered `new Thread` JIT task: NEVER elevate to SCHED_FIFO 60 (P1-01)!
        sp.sched_priority = 0;
        const int othRc = pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
        if (othRc != 0) atomicStore!(MemoryOrder.rel)(g_rt_last_errno, othRc);
        errno = 0;
        setpriority(LINUX_PRIO_PROCESS, 0U, -5);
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
shared int g_cyclic_hal_sync_owners = 0;
__gshared bool g_watchdog_monitor_started = false;
__gshared int g_loop_ticks_slot = -2;
__gshared uint g_loop_ticks_schema_gen = uint.max;

bool hasActiveCyclicHalSyncOwner() nothrow @nogc {
    return g_cyclic_enabled && !g_safe_mode && atomicLoad(g_cyclic_hal_sync_owners) > 0;
}

// ============================================================================
// Unregistered @nogc nothrow Low-Level RT Cyclic Task Contexts (SCHED_FIFO 60)
// Immune to D GC SIGUSR1/SIGRTMIN stop-the-world pauses.
// ============================================================================

struct LowLevelRtTaskContext {
    char[48]     taskName          = 0;
    size_t       taskNameLen       = 0;
    shared uint  active            = 0;
    shared uint  stopReq           = 0;
    shared uint  isPrimarySpine    = 0;
    shared int   shmSlot           = -1;
    shared int   targetCore        = -1;
    shared ulong intervalNs        = 1_000_000UL;
    shared bool  startedOnLowLevel = false;
    shared ulong completedCycles   = 0;
    ThreadID     tid               = ThreadID.init;

    void run() nothrow @nogc {
        ubyte[65536] rtStackPin = 0;
        errno = 0;
        const int stkLockRc = mlock(cast(void*)(cast(size_t)rtStackPin.ptr & ~cast(size_t)4095), rtStackPin.sizeof);
        atomicStore!(MemoryOrder.rel)(g_rt_stack_locked, stkLockRc == 0);
        if (stkLockRc != 0) {
            const int stkErr = errno;
            if (stkErr != 0) atomicStore!(MemoryOrder.rel)(g_rt_last_errno, stkErr);
        }
        refreshRtMemLockedFlag();
        atomicStore!(MemoryOrder.rel)(startedOnLowLevel, findLowLevelThread(pthread_self()));
        int desiredCore = atomicLoad!(MemoryOrder.acq)(targetCore);
        applyTaskThreadAffinity(desiredCore, 60);

        int osTid = getLinuxKernelTid();
        int slot  = atomicLoad!(MemoryOrder.acq)(shmSlot);
        if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
            g_mech_shm.tasks[slot].os_tid = osTid;
            atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&g_mech_shm.tasks[slot].last_run_ns, monotonicNs());
            atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.tasks[slot].active, 1U);
        }

        const(char)[] tSlice = taskName[0 .. taskNameLen];
        timespec nextWake;
        clock_gettime(CLOCK_MONOTONIC, &nextWake);

        while (g_scheduler_running && atomicLoad!(MemoryOrder.acq)(stopReq) == 0U) {
            ulong ivNs = atomicLoad!(MemoryOrder.acq)(intervalNs);
            if (ivNs < 250_000UL) ivNs = 1_000_000UL;

            ulong totalNsec = cast(ulong)nextWake.tv_nsec + ivNs;
            nextWake.tv_sec += cast(typeof(nextWake.tv_sec))(totalNsec / 1_000_000_000UL);
            nextWake.tv_nsec = cast(typeof(nextWake.tv_nsec))(totalNsec % 1_000_000_000UL);

            // Sleep in <= 25ms chunks so quiesceAllTaskThreads joins rapidly even on slow cyclic periods
            enum ulong MAX_CHUNK_NS = 25_000_000UL;
            while (g_scheduler_running && atomicLoad!(MemoryOrder.acq)(stopReq) == 0U) {
                timespec preTs;
                clock_gettime(CLOCK_MONOTONIC, &preTs);
                ulong preNs  = cast(ulong)preTs.tv_sec * 1_000_000_000UL + cast(ulong)preTs.tv_nsec;
                ulong wakeNs = cast(ulong)nextWake.tv_sec * 1_000_000_000UL + cast(ulong)nextWake.tv_nsec;
                if (preNs >= wakeNs) break;
                ulong remNs = wakeNs - preNs;
                if (remNs <= MAX_CHUNK_NS) {
                    clock_nanosleep(CLOCK_MONOTONIC, LINUX_TIMER_ABSTIME, &nextWake, null);
                    break;
                } else {
                    ulong stepNs = preNs + MAX_CHUNK_NS;
                    timespec stepWake;
                    stepWake.tv_sec  = cast(typeof(stepWake.tv_sec))(stepNs / 1_000_000_000UL);
                    stepWake.tv_nsec = cast(typeof(stepWake.tv_nsec))(stepNs % 1_000_000_000UL);
                    clock_nanosleep(CLOCK_MONOTONIC, LINUX_TIMER_ABSTIME, &stepWake, null);
                }
            }
            if (!g_scheduler_running || atomicLoad!(MemoryOrder.acq)(stopReq) != 0U) break;

            timespec wakeActual;
            clock_gettime(CLOCK_MONOTONIC, &wakeActual);
            long diffNs = (cast(long)wakeActual.tv_sec - cast(long)nextWake.tv_sec) * 1_000_000_000L
                        + (cast(long)wakeActual.tv_nsec - cast(long)nextWake.tv_nsec);
            double jitterUs = diffNs > 0 ? (cast(double)diffNs / 1000.0) : fabs(cast(double)diffNs / 1000.0);
            if (diffNs > cast(long)ivNs) {
                // Clamp forward on scheduling stall to avoid catch-up bursts
                nextWake = wakeActual;
            }

            if (g_cyclic_enabled && !g_safe_mode && g_mech_shm !is null) {
                MechShmLayout* shm = g_mech_shm;
                ulong t0 = monotonicNs();
                double dtSec = cast(double)ivNs / 1_000_000_000.0;

                // Canonical 5-Stage Deterministic Scan Pipeline (@nogc nothrow):
                // 1. HAL/Sim Ingress, AxisSupervisor Ingress & EquipmentBundles Ingress
                if (isSimModeActive(shm)) {
                    stepSimBackplaneIngress(shm, t0);
                } else {
                    halParportFastIngressNogc(shm, t0);
                    halComediFastIngressNogc(shm, t0);
                }
                halMechDriverNetFastIngressNogc(shm, t0);
                axisSupervisorIngress();
                bundleSupervisorIngress(shm, t0);

                // 2. Tabular FSM Runner
                stepFsmRunner(shm, t0, tSlice);

                // 3. Cause-and-Effect Safety Interlocks (final hard-inhibit before outputs!)
                ulong tIl = monotonicNs();
                stepSafetyInterlocks(shm, tIl);

                // 4. AxisSupervisor & EquipmentBundles Egress, Fast @nogc SHM I/O Sync & Sim Egress + Lock-Free Queue Edge Latch
                axisSupervisorEgress();
                bundleSupervisorEgress(shm, monotonicNs());
                mech_hal_sync_fast_shm(shm);
                if (isSimModeActive(shm)) {
                    stepSimBackplaneEgress(shm, monotonicNs(), dtSec);
                }
                pollQueueShmCommandsRtNogc();

                // 5. Single-Owner 1 kHz MechScope Sample & Dead-Man engine_heartbeat_ns Lease
                ulong t1 = monotonicNs();
                bool primarySpine = (atomicLoad!(MemoryOrder.acq)(isPrimarySpine) != 0U);
                if (primarySpine) {
                    stepMechScopeSample(shm, t1, false);
                }

                ulong cycNs  = (t1 >= t0) ? (t1 - t0) : 0UL;
                double durUs = cast(double)cycNs / 1000.0;
                double durMs = cast(double)cycNs / 1_000_000.0;

                atomicOp!"+="(*cast(shared(ulong)*)&g_tick_count, 1UL);

                if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS) {
                    auto ts = &shm.tasks[slot];
                    ts.cycle_count++;
                    ts.last_cycle_us = durUs;
                    ts.last_cycle_ms = durMs;
                    if (durUs > ts.max_cycle_us) ts.max_cycle_us = durUs;
                    if (durMs > ts.max_cycle_ms) ts.max_cycle_ms = durMs;
                    ts.jitter_us = jitterUs;
                    if (jitterUs > ts.max_jitter_us) ts.max_jitter_us = jitterUs;
                    if (cycNs > ivNs) ts.overrun_count++;
                    atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&ts.last_run_ns, t1);
                    ts.status_code = 0;
                    ts.os_tid      = osTid;
                }

                // P0-04: Stamp engine_heartbeat_ns strictly inside primary RT_CONTROL_SPINE, gated on
                // verifying that every other active PlcTask updated its last_run_ns within max(250 ms, 3 * interval)!
                if (primarySpine && allActivePlcTasksFreshNogc(shm, t1, slot)) {
                    atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&shm.header.engine_heartbeat_ns, t1);
                }
                atomicOp!"+="(completedCycles, 1UL);
            }
        }

        if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
            atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.tasks[slot].active, 0U);
        }
        atomicStore!(MemoryOrder.rel)(active, 0U);
    }
}

private __gshared LowLevelRtTaskContext[MECH_MAX_TASKS] g_ll_rt_tasks;
private __gshared LowLevelRtTaskContext g_ll_control_spine;

bool isTaskRunningOnLowLevelThread(string taskName) nothrow @nogc {
    for (size_t i = 0; i < MECH_MAX_TASKS; ++i) {
        if (atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[i].active) == 0U) continue;
        const(char)[] nm = g_ll_rt_tasks[i].taskName[0 .. g_ll_rt_tasks[i].taskNameLen];
        if (eqTaskName(cast(string)nm, taskName)) {
            return atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[i].startedOnLowLevel);
        }
    }
    if (eqTaskName("RT_CONTROL_SPINE", taskName) && atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.active) != 0U) {
        return atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.startedOnLowLevel);
    }
    return false;
}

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

bool hasActiveCyclicTaskThreadsNogc() nothrow @nogc {
    if (!g_scheduler_running) return false;
    if (atomicLoad!(MemoryOrder.acq)(g_active_task_threads) > 0) return true;
    if (atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.active) != 0U) return true;
    for (size_t i = 0; i < MECH_MAX_TASKS; ++i) {
        if (atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[i].active) != 0U) return true;
    }
    return false;
}

bool trySetPlcCyclicState(
    bool cyclicEnabled,
    bool safeMode,
    out string rejectCode,
    out string rejectReason,
    string reason = "STATE_TRANSITION"
) nothrow {
    rejectCode = "";
    rejectReason = "";

    if (isNativeMemTrapLatched()) {
        if (cyclicEnabled || !safeMode) {
            g_cyclic_enabled = false;
            g_safe_mode = true;
            rejectCode = "FAULT_NATIVE_MEM_TRAP";
            rejectReason = "Process memory tainted by synchronous native .so signal; restart daemon before leaving SAFE_MODE";
            recordBlackboxEvent(
                BlackboxEventType.PLC_STATE_CHANGE,
                BlackboxSeverity.CRITICAL,
                "SAFE_MODE_LOCKED",
                "FAULT_NATIVE_MEM_TRAP_REFUSED_RUN"
            );
            return false;
        }
    }

    if (cyclicEnabled && !safeMode && !isRtExecutionPermittedForLiveHw(g_mech_shm)) {
        g_cyclic_enabled = false;
        rejectCode = "RT_REQUIREMENTS_UNMET";
        rejectReason = "MECH_REQUIRE_RT=true: refusing physical RUN because SCHED_FIFO or mlockall failed";
        recordBlackboxEvent(
            BlackboxEventType.PLC_STATE_CHANGE,
            BlackboxSeverity.FAULT,
            "PAUSED",
            "RT_REQUIREMENTS_UNMET"
        );
        return false;
    }

    bool prevCyclic = g_cyclic_enabled;
    bool prevSafe = g_safe_mode;
    bool wasRunning = (prevCyclic && !prevSafe);
    g_cyclic_enabled = cyclicEnabled;
    g_safe_mode = safeMode;
    bool nowRunning = (g_cyclic_enabled && !g_safe_mode);
    if (!wasRunning && nowRunning) {
        bumpSdkScanResetGen();
    }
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
    return true;
}

void setPlcCyclicState(bool cyclicEnabled, bool safeMode, string reason = "STATE_TRANSITION") nothrow {
    string dummyCode, dummyReason;
    trySetPlcCyclicState(cyclicEnabled, safeMode, dummyCode, dummyReason, reason);
}

uint nextTaskGeneration() nothrow @nogc {
    return ++g_task_generation_seq;
}

bool allActivePlcTasksFreshNogc(const(MechShmLayout)* shm, ulong nowNs, int selfSlot = -1) nothrow @nogc {
    if (shm is null || g_safe_mode) return false;
    for (int k = 0; k < cast(int)MECH_MAX_TASKS; ++k) {
        if (k == selfSlot) continue;
        const(ShmTaskSlot)* ts = &shm.tasks[k];
        if (atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&ts.active) == 0U) continue;
        ulong lastNs = atomicLoad!(MemoryOrder.acq)(*cast(const shared(ulong)*)&ts.last_run_ns);
        if (lastNs == 0UL) continue;
        ulong ivNs = cast(ulong)(ts.interval_ms > 0U ? ts.interval_ms : 1U) * 1_000_000UL;
        ulong maxStaleNs = (3UL * ivNs > 250_000_000UL) ? (3UL * ivNs) : 250_000_000UL;
        if (nowNs > lastNs && (nowNs - lastNs) > maxStaleNs) {
            return false;
        }
    }
    return true;
}

private bool hasActivePrimaryLowLevelSpineNogc() nothrow @nogc {
    if (atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.active) != 0U &&
        atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.isPrimarySpine) != 0U) {
        return true;
    }
    for (size_t i = 0; i < MECH_MAX_TASKS; ++i) {
        if (atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[i].active) != 0U &&
            atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[i].isPrimarySpine) != 0U) {
            return true;
        }
    }
    return false;
}

void spawnTaskWatchdogMonitor() {
    if (g_watchdog_monitor_started) return;
    g_watchdog_monitor_started = true;
    auto wt = new Thread(function () {
        detachCurrentThread();
        while (true) {
            try {
                Thread.sleep(dur!"msecs"(50));
                MechShmLayout* monShm = g_mech_shm;
                if (monShm !is null && g_scheduler_running) {
                    /* P0-04: NEVER stamp engine_heartbeat_ns from SCHED_OTHER watchdog thread!
                     * Only keep Patchbay physical switch-tap edge capture active here. */
                    ulong hbNowNs = monotonicNs();
                    import runtime.patchbay : patchbayScanDigitalInputEdges;
                    patchbayScanDigitalInputEdges(monShm, hbNowNs);
                }
                if (g_scheduler_running) {
                    import net.routes_hmi_webapp : tickServerHmiPulseReleases;
                    tickServerHmiPulseReleases();
                    pollQueueShmCommands();
                    import storage.schema_migrate : g_db, g_db_mutex;
                    if (g_db_mutex !is null) {
                        synchronized (g_db_mutex) {
                            if (g_db !is null) flushFlightRingToSqlite(g_db);
                        }
                    }
                }
                if (g_task_mutex is null) continue;
                // Sync ShmTaskSlot telemetry from unregistered low-level RT threads back to PlcTask metadata
                if (monShm !is null && g_scheduler_running) {
                    synchronized (g_task_mutex) {
                        for (size_t i = 0; i < g_tasks.length; i++) {
                            auto t = &g_tasks[i];
                            if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS &&
                                atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[t.shm_slot].active) != 0U) {
                                const(ShmTaskSlot)* ts = &monShm.tasks[t.shm_slot];
                                t.cycle_count   = cast(long)ts.cycle_count;
                                t.last_cycle_us = ts.last_cycle_us;
                                t.last_cycle_ms = ts.last_cycle_ms;
                                t.max_cycle_ms  = ts.max_cycle_ms;
                                t.overrun_count = cast(int)ts.overrun_count;
                                t.exceed_count  = t.overrun_count;
                                t.os_tid        = ts.os_tid;
                                t.status        = "OK";
                                t.thread_state  = (t.enabled && g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                            }
                        }
                    }
                }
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
    }, cast(size_t)(512 * 1024));
    wt.isDaemon = true;
    wt.start();
}

void initScheduler() {
    g_on_shm_mlock_result_cb = &recordRtShmMlockResult;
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

    // Signal and join all unregistered createLowLevelThread RT tasks cleanly
    for (size_t i = 0; i < MECH_MAX_TASKS; ++i) {
        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[i].stopReq, 1U);
    }
    atomicStore!(MemoryOrder.rel)(g_ll_control_spine.stopReq, 1U);

    for (size_t i = 0; i < MECH_MAX_TASKS; ++i) {
        if (g_ll_rt_tasks[i].tid != ThreadID.init) {
            joinLowLevelThread(g_ll_rt_tasks[i].tid);
            g_ll_rt_tasks[i].tid = ThreadID.init;
            atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[i].active, 0U);
        }
    }
    if (g_ll_control_spine.tid != ThreadID.init) {
        joinLowLevelThread(g_ll_control_spine.tid);
        g_ll_control_spine.tid = ThreadID.init;
        atomicStore!(MemoryOrder.rel)(g_ll_control_spine.active, 0U);
    }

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

private const(char)[] trimAsciiNogc(const(char)[] s) pure nothrow @nogc {
    size_t a = 0, b = s.length;
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) a++;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) b--;
    return s[a .. b];
}

private bool isFamIdentCharNogc(char c) pure nothrow @nogc {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

private char toUpperAsciiNogc(char c) pure nothrow @nogc {
    return (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
}

/// Compare two family identifiers after ignoring non-[A-Za-z0-9_] characters, case-insensitively (@nogc nothrow).
private bool eqSanitizedFamilyNogc(const(char)[] rawA, const(char)[] rawB, out bool nonEmpty) pure nothrow @nogc {
    nonEmpty = false;
    const(char)[] a = trimAsciiNogc(rawA);
    const(char)[] b = trimAsciiNogc(rawB);
    size_t ia = 0, ib = 0;
    while (true) {
        while (ia < a.length && !isFamIdentCharNogc(a[ia])) ia++;
        while (ib < b.length && !isFamIdentCharNogc(b[ib])) ib++;
        bool endA = (ia >= a.length);
        bool endB = (ib >= b.length);
        if (endA && endB) return nonEmpty;
        if (endA != endB) return false;
        if (toUpperAsciiNogc(a[ia]) != toUpperAsciiNogc(b[ib])) return false;
        nonEmpty = true;
        ia++;
        ib++;
    }
}

private bool hasSanitizedFamilyCharsNogc(const(char)[] raw) pure nothrow @nogc {
    foreach (char c; raw) {
        if (isFamIdentCharNogc(c)) return true;
    }
    return false;
}

private bool csvContainsFamilyNogc(const(char)[] csv, const(char)[] targetFam) pure nothrow @nogc {
    size_t pos = 0;
    while (pos < csv.length) {
        size_t comma = pos;
        while (comma < csv.length && csv[comma] != ',') comma++;
        const(char)[] tok = csv[pos .. comma];
        bool nonEmpty = false;
        if (eqSanitizedFamilyNogc(tok, targetFam, nonEmpty) && nonEmpty) {
            return true;
        }
        pos = comma + 1;
    }
    return false;
}

void resetTaskWatchdogForBlock(string blockName, string taskName, string family, double cleanDurationMs = -1.0) nothrow @nogc {
    cast(void)blockName;
    if (g_task_mutex is null) return;
    const(char)[] cleanTask = trimAsciiNogc(taskName);
    const(char)[] cleanFam  = trimAsciiNogc(family);
    bool dummyNonEmpty = false;
    bool checkFam = hasSanitizedFamilyCharsNogc(cleanFam) &&
                    !eqSanitizedFamilyNogc(cleanFam, "GENERAL", dummyNonEmpty);

    g_task_mutex.lock_nothrow();
    scope(exit) g_task_mutex.unlock_nothrow();

    for (size_t i = 0; i < g_tasks.length; i++) {
        auto t = &g_tasks[i];
        if (t.status != "FAULT" && t.consec_faults <= 0 && t.thread_state != "FAULT") {
            continue;
        }
        bool matches = (cleanTask.length > 0 && eqTaskName(t.task_name, taskName));
        if (!matches && checkFam) {
            matches = csvContainsFamilyNogc(t.owned_families, cleanFam);
        }
        if (!matches) continue;

        t.consec_faults = 0;
        t.status = "OK";
        t.thread_state = (t.enabled && g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
        t.dirty_telemetry = true;
        if (cleanDurationMs >= 0.0) {
            t.last_cycle_ms = cleanDurationMs;
            t.last_cycle_us = cast(long)(cleanDurationMs * 100000.0 + 0.5) / 100.0;
            t.max_cycle_ms = cleanDurationMs;
            if (_t_sched_now_str.length > 0) {
                t.last_run = _t_sched_now_str;
            }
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

    // Canonical 5-Stage Deterministic Scan Pipeline:
    // Stage 1: HAL/Sim Ingress, AxisSupervisor & EquipmentBundles Ingress
    if (isSimModeActive(g_mech_shm)) {
        stepSimBackplaneIngress(g_mech_shm, t0);
    }
    axisSupervisorIngress();
    bundleSupervisorIngress(g_mech_shm, t0);

    // Stage 2: Tabular FSM Runner & User Function Blocks / Control Loops
    stepFsmRunner(g_mech_shm, t0, taskName);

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

    // Stage 3: Cause-and-Effect Safety Interlocks (final hard-inhibit before outputs!)
    stepSafetyInterlocks(g_mech_shm, monotonicNs());

    // Stage 4: AxisSupervisor & EquipmentBundles Egress, Sim/HAL Egress & Lock-Free Queue Edge Latch
    axisSupervisorEgress();
    bundleSupervisorEgress(g_mech_shm, monotonicNs());
    if (isSimModeActive(g_mech_shm)) {
        stepSimBackplaneEgress(g_mech_shm, monotonicNs());
    }
    mech_hal_sync_io();
    pollQueueShmCommandsRtNogc();

    // Stage 5: Single-Owner 1 kHz MechScope Sample (only if no low-level primary spine is running)
    ulong t1 = monotonicNs();
    bool noLowLevelSpine = !hasActivePrimaryLowLevelSpineNogc();
    if (noLowLevelSpine) {
        stepMechScopeSample(g_mech_shm, t1, anyFault);
    }
    double durUs = cast(double)(t1 - t0) / 1_000.0;
    durUs = cast(long)(durUs * 100.0 + 0.5) / 100.0;
    double durMs = cast(double)(t1 - t0) / 1_000_000.0;
    durMs = cast(long)(durMs * 1000.0 + 0.5) / 1000.0;

    ulong nextTicks = atomicOp!"+="(*cast(shared(ulong)*)&g_tick_count, 1UL);
    if (g_mech_shm !is null) {
        uint curGen = atomicLoad(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        int loopTicksIdx = g_loop_ticks_slot;
        if (loopTicksIdx == -2 || g_loop_ticks_schema_gen != curGen) {
            loopTicksIdx = getGlobalSlotIndex("loop_ticks");
            g_loop_ticks_slot = loopTicksIdx;
            g_loop_ticks_schema_gen = curGen;
        }
        if (loopTicksIdx >= 0) {
            mech_gvl_set_int_slot(loopTicksIdx, cast(long)nextTicks);
        }
        if (noLowLevelSpine && allActivePlcTasksFreshNogc(g_mech_shm, t1, -1)) {
            atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&g_mech_shm.header.engine_heartbeat_ns, t1);
        }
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
                    if (durUs > ts.max_cycle_us) ts.max_cycle_us = durUs;
                    ts.max_cycle_ms = t.max_cycle_ms;
                    ts.overrun_count = cast(ulong)t.overrun_count;
                    atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&ts.last_run_ns, t1);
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
        } catch (Throwable) {}
    }
}

void spawnTaskThread(string taskName, uint expectedGen) {
    atomicOp!"+="(g_active_task_threads, 1);
    atomicOp!"+="(g_cyclic_hal_sync_owners, 1);
    auto thr = new Thread({
        detachCurrentThread(); // task threads exit on disable/resync: release pthread stack
        scope(exit) {
            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.task_name == taskName && t.generation == expectedGen) {
                        t.thread_active = false;
                        t.os_tid = 0;
                        t.thread_state = "IDLE";
                        if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                            atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.tasks[t.shm_slot].active, 0U);
                        }
                        break;
                    }
                }
            }
            atomicOp!"-="(g_cyclic_hal_sync_owners, 1);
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
                        atomicStore!(MemoryOrder.rel)(*cast(shared(ulong)*)&g_mech_shm.tasks[t.shm_slot].last_run_ns, monotonicNs());
                        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.tasks[t.shm_slot].active, 1U);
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
                applyTaskThreadAffinity(desiredCore, 0);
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
                        double wJitterUs = postNs >= wakeTotalNs
                            ? (cast(double)(postNs - wakeTotalNs) / 1000.0)
                            : (cast(double)(wakeTotalNs - postNs) / 1000.0);
                        synchronized (g_task_mutex) {
                            foreach (ref t; g_tasks) {
                                if (t.task_name == taskName && t.generation == expectedGen &&
                                    t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                                    g_mech_shm.tasks[t.shm_slot].jitter_us = wJitterUs;
                                    if (wJitterUs > g_mech_shm.tasks[t.shm_slot].max_jitter_us) {
                                        g_mech_shm.tasks[t.shm_slot].max_jitter_us = wJitterUs;
                                    }
                                    break;
                                }
                            }
                        }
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
    }, cast(size_t)(512 * 1024));
    thr.isDaemon = true;
    thr.start();
}

private bool taskHasUserJitBlocks(string taskName) {
    synchronized (g_block_mutex) {
        for (size_t i = 0; i < g_blocks.length; ++i) {
            if (g_blocks[i].enabled && eqTaskName(g_blocks[i].task_name, taskName)) {
                return true;
            }
        }
    }
    return false;
}

private void spawnLowLevelRtTask(ref LowLevelRtTaskContext ctx, string taskName, int slotIdx, int cpuCore, ulong ivNs) {
    if (ctx.tid != ThreadID.init) {
        atomicStore!(MemoryOrder.rel)(ctx.stopReq, 1U);
        joinLowLevelThread(ctx.tid);
        ctx.tid = ThreadID.init;
    }
    memset(ctx.taskName.ptr, 0, ctx.taskName.length);
    size_t n = taskName.length < (ctx.taskName.length - 1) ? taskName.length : (ctx.taskName.length - 1);
    for (size_t k = 0; k < n; ++k) ctx.taskName[k] = taskName[k];
    ctx.taskNameLen = n;
    atomicStore!(MemoryOrder.rel)(ctx.shmSlot, slotIdx);
    atomicStore!(MemoryOrder.rel)(ctx.targetCore, cpuCore);
    atomicStore!(MemoryOrder.rel)(ctx.intervalNs, ivNs);
    atomicStore!(MemoryOrder.rel)(ctx.stopReq, 0U);
    atomicStore!(MemoryOrder.rel)(ctx.startedOnLowLevel, false);
    atomicStore!(MemoryOrder.rel)(ctx.completedCycles, 0UL);
    atomicStore!(MemoryOrder.rel)(ctx.active, 1U);

    ctx.tid = createLowLevelThread(&ctx.run, 512 * 1024);
    if (ctx.tid == ThreadID.init) {
        atomicStore!(MemoryOrder.rel)(ctx.active, 0U);
    }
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

    bool hasFastLowLevelTask = false;
    int  primaryLowLevelSlot = -1;

    synchronized (g_task_mutex) {
        for (size_t k = 0; k < MECH_MAX_TASKS; ++k) {
            atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[k].isPrimarySpine, 0U);
        }
        for (size_t i = 0; i < g_tasks.length; i++) {
            uint ivMs = cast(uint)fmax(1.0, g_tasks[i].interval_ms);
            int slot  = findOrAllocateTaskSlot(g_tasks[i].task_name, ivMs, g_tasks[i].enabled);
            g_tasks[i].shm_slot     = slot;
            g_tasks[i].exceed_count = g_tasks[i].overrun_count;
            bool needsJit = taskHasUserJitBlocks(g_tasks[i].task_name);

            if (g_tasks[i].enabled) {
                if (!needsJit && slot >= 0 && slot < cast(int)MECH_MAX_TASKS) {
                    // Pure @nogc deterministic task -> run on unregistered createLowLevelThread (SCHED_FIFO prio 60)!
                    g_tasks[i].generation = nextTaskGeneration(); // stop any prior GC thread
                    double ms = g_tasks[i].interval_ms >= 0.5 ? g_tasks[i].interval_ms : 1.0;
                    ulong ivNs = cast(ulong)(ms * 1_000_000.0);
                    if (ms <= 2.0 && !hasFastLowLevelTask) {
                        hasFastLowLevelTask = true;
                        primaryLowLevelSlot = slot;
                    }
                    atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].isPrimarySpine, (primaryLowLevelSlot == slot) ? 1U : 0U);

                    if (atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[slot].active) == 0U || g_ll_rt_tasks[slot].tid == ThreadID.init) {
                        spawnLowLevelRtTask(g_ll_rt_tasks[slot], g_tasks[i].task_name, slot, g_tasks[i].cpu_core, ivNs);
                        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].isPrimarySpine, (primaryLowLevelSlot == slot) ? 1U : 0U);
                    } else {
                        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].intervalNs, ivNs);
                        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].targetCore, g_tasks[i].cpu_core);
                    }
                    g_tasks[i].thread_active = true;
                    g_tasks[i].thread_state  = (g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                } else {
                    // Task executes user JIT .so blocks -> stop any low-level slot and run on GC-attached thread
                    if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS && g_ll_rt_tasks[slot].tid != ThreadID.init) {
                        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].stopReq, 1U);
                        joinLowLevelThread(g_ll_rt_tasks[slot].tid);
                        g_ll_rt_tasks[slot].tid = ThreadID.init;
                        atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].active, 0U);
                    }
                    if (!g_tasks[i].thread_active) {
                        g_tasks[i].generation = nextTaskGeneration();
                        uint gen = g_tasks[i].generation;
                        g_tasks[i].thread_active = true;
                        g_tasks[i].thread_state = (g_cyclic_enabled && !g_safe_mode) ? "RUNNING" : "IDLE";
                        spawnTaskThread(g_tasks[i].task_name, gen);
                    }
                }
            } else {
                if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS && g_ll_rt_tasks[slot].tid != ThreadID.init) {
                    atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].stopReq, 1U);
                    joinLowLevelThread(g_ll_rt_tasks[slot].tid);
                    g_ll_rt_tasks[slot].tid = ThreadID.init;
                    atomicStore!(MemoryOrder.rel)(g_ll_rt_tasks[slot].active, 0U);
                }
                if (slot >= 0 && slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
                    atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*)&g_mech_shm.tasks[slot].active, 0U);
                }
                g_tasks[i].generation = nextTaskGeneration();
                g_tasks[i].thread_active = false;
                g_tasks[i].os_tid = 0;
                g_tasks[i].thread_state = "IDLE";
            }
        }
    }

    // Ensure dedicated 1 kHz (1 ms) unregistered RT_CONTROL_SPINE runs whenever no <=2ms low-level task is active
    if (!hasFastLowLevelTask) {
        atomicStore!(MemoryOrder.rel)(g_ll_control_spine.isPrimarySpine, 1U);
        if (atomicLoad!(MemoryOrder.acq)(g_ll_control_spine.active) == 0U || g_ll_control_spine.tid == ThreadID.init) {
            int spineSlot = findOrAllocateTaskSlot("RT_CONTROL_SPINE", 1U, true);
            spawnLowLevelRtTask(g_ll_control_spine, "RT_CONTROL_SPINE", spineSlot, -1, 1_000_000UL);
            atomicStore!(MemoryOrder.rel)(g_ll_control_spine.isPrimarySpine, 1U);
        }
    } else if (g_ll_control_spine.tid != ThreadID.init) {
        atomicStore!(MemoryOrder.rel)(g_ll_control_spine.isPrimarySpine, 0U);
        atomicStore!(MemoryOrder.rel)(g_ll_control_spine.stopReq, 1U);
        joinLowLevelThread(g_ll_control_spine.tid);
        g_ll_control_spine.tid = ThreadID.init;
        atomicStore!(MemoryOrder.rel)(g_ll_control_spine.active, 0U);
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
    if (t.shm_slot >= 0 && t.shm_slot < cast(int)MECH_MAX_TASKS && g_mech_shm !is null) {
        const(ShmTaskSlot)* ts = &g_mech_shm.tasks[t.shm_slot];
        o["max_cycle_us"]  = JSONValue(ts.max_cycle_us);
        o["jitter_us"]     = JSONValue(ts.jitter_us);
        o["max_jitter_us"] = JSONValue(ts.max_jitter_us);
        o["rt_lowlevel"]   = JSONValue(atomicLoad!(MemoryOrder.acq)(g_ll_rt_tasks[t.shm_slot].startedOnLowLevel));
    } else {
        o["max_cycle_us"]  = JSONValue(t.max_cycle_ms * 1000.0);
        o["jitter_us"]     = JSONValue(0.0);
        o["max_jitter_us"] = JSONValue(0.0);
        o["rt_lowlevel"]   = JSONValue(false);
    }

    double ms = t.interval_ms > 0 ? t.interval_ms : 1000.0;
    string u = t.display_unit.toLower();
    double rv = ms / 1000.0;
    if (u == "ms") rv = ms;
    else if (u == "min") rv = ms / 60000.0;
    else if (u == "hr") rv = ms / 3600000.0;
    o["rate_val"] = JSONValue(rv);

    return o;
}
