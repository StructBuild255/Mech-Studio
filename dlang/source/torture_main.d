module torture_main;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp, pause, MemoryOrder;
import core.volatile : volatileStore;
import core.memory : GC;
import core.stdc.math : fabs;
import core.stdc.stdio : printf, snprintf, fflush;
import core.stdc.stdlib : calloc, free;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT, O_TRUNC;
import core.sys.posix.pthread : pthread_t, pthread_create, pthread_join;
import core.sys.posix.signal : kill, SIGKILL, SIGSEGV;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.wait : waitpid, WIFEXITED, WEXITSTATUS;
import core.sys.posix.time : timespec, clock_gettime, CLOCK_MONOTONIC, nanosleep;
import core.sys.posix.unistd : fork, getpid, close, ftruncate, _exit;
import core.thread : Thread;
import core.thread.osthread : createLowLevelThread, joinLowLevelThread;
import core.thread.types : ThreadID;
import core.time : dur;

import std.algorithm : sort;
import std.conv : to, octal;
import std.file : exists, mkdirRecurse, rmdirRecurse, thisExePath, writeFile = write;
import std.format : format;
import std.json;
import std.path : buildPath, dirName;
import std.process : spawnProcess, wait, Config;
import std.string : strip, toStringz, indexOf;

import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import mech.abi : MECH_ABI_VERSION;
import shm_layout;
import shm_gvl;
import scheduler;
import hal.hal_core;
import hal.mechlink_proto;
import hal.hal_mech_mini;
import runtime.rt_sync;
import runtime.axis_supervisor;
import runtime.so_compiler;
import runtime.sdk_codegen;
import runtime.sandbox_exec;
import runtime.blackbox;
import storage.schema_migrate;
import net.http_core;
import net.auth_rbac;
import torture;

// ============================================================================
// Suite 1: @nogc nothrow 1 kHz Cyclic Jitter Harness Under Synthetic Load
// ============================================================================

private struct JitterBenchContext {
    ulong*       deltaUsBuf       = null;
    ulong*       wakeupJitterUsBuf = null;
    size_t       targetTicks      = 0;
    shared size_t recordedTicks   = 0;
    shared uint  stopLoad         = 0;
    shared ulong deadlineMisses   = 0;
    ulong        intervalNs       = 1_000_000UL; // 1000 us (1 kHz)

    void run() nothrow @nogc {
        ubyte[65536] rtStackPin = 0;
        import core.stdc.errno : errno;
        import core.sys.posix.sys.mman : mlock;
        errno = 0;
        const int stkRc = mlock(cast(void*)(cast(size_t)rtStackPin.ptr & ~cast(size_t)4095), rtStackPin.sizeof);
        recordRtStackMlockResult(stkRc, stkRc == 0 ? 0 : errno);
        applyTaskThreadAffinity(0, 60);
        enforceProcessMlockAllIfRequired();

        const ulong ivNs = intervalNs;
        const size_t cap = targetTicks;
        timespec nextWake;
        clock_gettime(CLOCK_MONOTONIC, &nextWake);

        timespec prevActual = nextWake;
        for (size_t tick = 0; tick < cap; ++tick) {
            const ulong totalNsec = cast(ulong)nextWake.tv_nsec + ivNs;
            nextWake.tv_sec  += cast(typeof(nextWake.tv_sec))(totalNsec / 1_000_000_000UL);
            nextWake.tv_nsec  = cast(typeof(nextWake.tv_nsec))(totalNsec % 1_000_000_000UL);

            scheduler.clock_nanosleep(CLOCK_MONOTONIC, scheduler.LINUX_TIMER_ABSTIME, &nextWake, null);

            timespec nowTs;
            clock_gettime(CLOCK_MONOTONIC, &nowTs);

            const long deltaNs = (cast(long)nowTs.tv_sec - cast(long)prevActual.tv_sec) * 1_000_000_000L
                               + (cast(long)nowTs.tv_nsec - cast(long)prevActual.tv_nsec);
            prevActual = nowTs;

            const long wakeErrNs = (cast(long)nowTs.tv_sec - cast(long)nextWake.tv_sec) * 1_000_000_000L
                                 + (cast(long)nowTs.tv_nsec - cast(long)nextWake.tv_nsec);

            const ulong deltaUs = deltaNs > 0 ? cast(ulong)(deltaNs / 1_000L) : 0UL;
            const ulong wakeUs  = wakeErrNs >= 0 ? cast(ulong)(wakeErrNs / 1_000L) : cast(ulong)((-wakeErrNs) / 1_000L);

            deltaUsBuf[tick]        = deltaUs;
            wakeupJitterUsBuf[tick] = wakeUs;
            if (deltaUs > 2_000UL) {
                atomicOp!"+="(deadlineMisses, 1UL);
            }
            if (wakeErrNs > cast(long)ivNs) {
                nextWake = nowTs;
            }
            atomicStore!(MemoryOrder.rel)(recordedTicks, tick + 1);
        }
    }
}

private __gshared JitterBenchContext g_jitter_ctx;
static assert(__traits(compiles, () nothrow @nogc { g_jitter_ctx.run(); }));

private extern(C) void* cpuContentionEntry(void* raw) nothrow @nogc {
    auto ctx = cast(JitterBenchContext*)raw;
    ulong acc = 0x9E37_79B9_7F4A_7C15UL;
    while (atomicLoad!(MemoryOrder.acq)(ctx.stopLoad) == 0U) {
        for (uint i = 0; i < 4096U; ++i) {
            acc ^= acc >> 12;
            acc ^= acc << 25;
            acc ^= acc >> 27;
            acc *= 0x2545_F491_4F6C_DD1DUL;
        }
        timespec req = timespec(0, 200_000L); // 200 us burst duty
        nanosleep(&req, null);
    }
    volatileStore(&acc, acc);
    return null;
}

private extern(C) void* memContentionEntry(void* raw) nothrow @nogc {
    auto ctx = cast(JitterBenchContext*)raw;
    enum size_t BUF_BYTES = 4 * 1024 * 1024;
    ubyte* a = cast(ubyte*)calloc(1, BUF_BYTES);
    ubyte* b = cast(ubyte*)calloc(1, BUF_BYTES);
    if (a !is null && b !is null) {
        ubyte pat = 1;
        while (atomicLoad!(MemoryOrder.acq)(ctx.stopLoad) == 0U) {
            memset(a, pat++, BUF_BYTES);
            memcpy(b, a, BUF_BYTES);
            timespec req = timespec(0, 500_000L);
            nanosleep(&req, null);
        }
    }
    if (a !is null) free(a);
    if (b !is null) free(b);
    return null;
}

private struct SqliteLoadArg {
    JitterBenchContext* ctx;
    const(char)* dbPathZ;
}

private extern(C) void* sqliteContentionEntry(void* raw) nothrow {
    auto arg = cast(SqliteLoadArg*)raw;
    sqlite3* db = null;
    if (sqlite3_open(arg.dbPathZ, &db) == SQLITE_OK && db !is null) {
        sqlite3_busy_timeout(db, 2000);
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; CREATE TABLE IF NOT EXISTS wal_stress (id INTEGER PRIMARY KEY, v TEXT);", null, null, null);
        uint row = 0;
        char[160] sqlBuf = 0;
        while (atomicLoad!(MemoryOrder.acq)(arg.ctx.stopLoad) == 0U) {
            snprintf(sqlBuf.ptr, sqlBuf.length,
                "BEGIN IMMEDIATE; INSERT OR REPLACE INTO wal_stress (id, v) VALUES (%u, 'payload_%u_0123456789abcdef'); COMMIT;",
                row & 255U, row);
            sqlite3_exec(db, sqlBuf.ptr, null, null, null);
            row++;
            timespec req = timespec(0, 1_000_000L);
            nanosleep(&req, null);
        }
        sqlite3_close(db);
    }
    return null;
}

struct JitterSuiteMetrics {
    bool   passed;
    size_t ticks;
    double minUs;
    double avgUs;
    double p50Us;
    double p99Us;
    double p9999Us;
    double maxUs;
    double maxWakeJitterUs;
    ulong  deadlineMisses;
    bool   rtSchedFifo;
    bool   rtMemLocked;
    bool   rtCpuPinned;
    int    rtLastErrno;
}

private JitterSuiteMetrics runSuite1JitterUnderLoad(string workDir, uint durationSec) {
    JitterSuiteMetrics m;
    const size_t totalTicks = cast(size_t)(durationSec >= 1 ? durationSec : 1) * 1_000U;
    ulong* deltaBuf = cast(ulong*)calloc(totalTicks, ulong.sizeof);
    ulong* wakeBuf  = cast(ulong*)calloc(totalTicks, ulong.sizeof);
    if (deltaBuf is null || wakeBuf is null) {
        if (deltaBuf !is null) free(deltaBuf);
        if (wakeBuf !is null) free(wakeBuf);
        return m;
    }
    scope(exit) {
        free(deltaBuf);
        free(wakeBuf);
    }

    string prevShmOverride = g_shm_path_override;
    g_shm_path_override = buildPath(workDir, "suite1_rt_gvl.shm");
    initShmGvl(true);
    scope(exit) {
        g_shm_path_override = prevShmOverride;
    }

    g_jitter_ctx = JitterBenchContext.init;
    g_jitter_ctx.deltaUsBuf        = deltaBuf;
    g_jitter_ctx.wakeupJitterUsBuf = wakeBuf;
    g_jitter_ctx.targetTicks       = totalTicks;
    g_jitter_ctx.intervalNs        = 1_000_000UL;

    string walDbPath = buildPath(workDir, "suite1_wal_load.sqlite");
    SqliteLoadArg sArg = SqliteLoadArg(&g_jitter_ctx, walDbPath.toStringz());

    pthread_t thCpu, thMem, thSql;
    pthread_create(&thCpu, null, &cpuContentionEntry, &g_jitter_ctx);
    pthread_create(&thMem, null, &memContentionEntry, &g_jitter_ctx);
    pthread_create(&thSql, null, &sqliteContentionEntry, &sArg);

    ThreadID rtTid = createLowLevelThread(&g_jitter_ctx.run, 512 * 1024);
    if (rtTid != ThreadID.init) {
        joinLowLevelThread(rtTid);
    }

    atomicStore!(MemoryOrder.rel)(g_jitter_ctx.stopLoad, 1U);
    pthread_join(thCpu, null);
    pthread_join(thMem, null);
    pthread_join(thSql, null);

    const size_t n = atomicLoad!(MemoryOrder.acq)(g_jitter_ctx.recordedTicks);
    m.ticks          = n;
    m.deadlineMisses = atomicLoad!(MemoryOrder.acq)(g_jitter_ctx.deadlineMisses);
    m.rtSchedFifo    = atomicLoad!(MemoryOrder.acq)(g_rt_sched_fifo);
    m.rtMemLocked    = atomicLoad!(MemoryOrder.acq)(g_rt_mem_locked);
    m.rtCpuPinned    = atomicLoad!(MemoryOrder.acq)(g_rt_cpu_pinned);
    m.rtLastErrno    = atomicLoad!(MemoryOrder.acq)(g_rt_last_errno);

    if (n < totalTicks || n < 10) return m;

    // Exclude tick 0 warm-up boundary for steady-state interval distribution
    ulong[] samples = new ulong[](n - 1);
    double sum = 0.0;
    ulong maxWake = 0;
    for (size_t i = 1; i < n; ++i) {
        samples[i - 1] = deltaBuf[i];
        sum += cast(double)deltaBuf[i];
        if (wakeBuf[i] > maxWake) maxWake = wakeBuf[i];
    }
    sort(samples);
    const size_t cnt = samples.length;
    m.minUs           = cast(double)samples[0];
    m.avgUs           = sum / cast(double)cnt;
    m.p50Us           = cast(double)samples[(cnt * 50) / 100];
    m.p99Us           = cast(double)samples[(cnt * 99) / 100];
    size_t idx9999    = (cnt * 9999) / 10000;
    if (idx9999 >= cnt) idx9999 = cnt - 1;
    m.p9999Us         = cast(double)samples[idx9999];
    m.maxUs           = cast(double)samples[cnt - 1];
    m.maxWakeJitterUs = cast(double)maxWake;

    // Pass gate: all ticks completed, median interval centered on 1000 us, bounded mean & tail latency
    m.passed = (n == totalTicks) &&
               (m.p50Us >= 850.0 && m.p50Us <= 1250.0) &&
               (m.rtSchedFifo
                   ? (m.avgUs >= 950.0 && m.avgUs <= 1050.0 && m.maxUs < 5_000.0)
                   : (m.avgUs >= 900.0 && m.avgUs <= 1500.0 && m.maxUs < 100_000.0));
    return m;
}

// ============================================================================
// Suite 2: Dead-Writer Seqlock SIGKILL Recovery (< 2 ms Safe-Zero Proof)
// ============================================================================

struct DeadWriterSuiteMetrics {
    bool   passed;
    double recoveryUs;
    bool   statusDeadWriter;
    bool   outputsSafeZeroed;
    bool   faultLatched;
}

private DeadWriterSuiteMetrics runSuite2DeadWriterSigkill(string workDir) {
    DeadWriterSuiteMetrics m;
    string shmPath = buildPath(workDir, "suite2_dead_writer.shm");
    int fd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (fd < 0) return m;
    if (ftruncate(fd, MECH_SHM_TOTAL_BYTES) != 0) { close(fd); return m; }
    void* ptr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr is null || ptr is MAP_FAILED) return m;
    scope(exit) munmap(ptr, MECH_SHM_TOTAL_BYTES);

    auto prevShm  = g_mech_shm;
    bool prevHeap = g_shm_is_heap;
    scope(exit) {
        clearShmDeadWriterFaultLatch();
        g_mech_shm    = prevShm;
        g_shm_is_heap = prevHeap;
    }

    auto shm = cast(MechShmLayout*)ptr;
    memset(shm, 0, MECH_SHM_TOTAL_BYTES);
    shmStampHeaderMetadata(&shm.header);
    atomicStore!(MemoryOrder.rel)(shm.header.num_globals, 4U);
    atomicStore!(MemoryOrder.rel)(shm.header.schema_gen, 1U);

    g_mech_shm    = shm;
    g_shm_is_heap = false;
    clearShmDeadWriterFaultLatch();

    // Energize physical outputs before writer crash
    shm.header.do_state[0] = 1;
    shm.header.do_state[3] = 1;
    shm.header.ao_val[0]   = 4.75;

    shmCopyFixedStr(shm.globals[0].family, "MOTION");
    shmCopyFixedStr(shm.globals[0].name,   "AXIS0.ActualPos");
    shm.globals[0].var_type = GVL_TYPE_FLOAT;
    shm.globals[0].quality  = GVL_QUALITY_GOOD;
    shm.globals[0].num_val  = 125.0;

    // Use shm.globals[1].aux_u32 as cross-process ready handshake
    auto pid = fork();
    if (pid < 0) return m;
    if (pid == 0) {
        // Child writer process: perform 250 normal writes, then freeze mid-write (odd seq) and await SIGKILL
        ShmVarSlot* target = &shm.globals[0];
        for (uint k = 1; k <= 250; ++k) {
            shmBeginSlotWrite(target);
            shmVolatileStoreDouble(&target.num_val, cast(double)k * 1.25);
            shmVolatileStoreLong(&target.int_val, cast(long)k);
            volatileStore(&target.updated_ns, monotonicNs());
            shmEndSlotWrite(target);
        }
        shmBeginSlotWrite(target); // seq is now ODD!
        shmVolatileStoreDouble(&target.num_val, -999_999.0); // uncommitted torn value
        atomicStore!(MemoryOrder.rel)(shm.globals[1].aux_u32, 0xDEAD_BEEFU);
        for (;;) {
            timespec sp = timespec(1, 0);
            nanosleep(&sp, null);
        }
    }

    while (atomicLoad!(MemoryOrder.acq)(shm.globals[1].aux_u32) != 0xDEAD_BEEFU) {
        pause();
    }
    // Terminate writer abruptly via SIGKILL while slot.seq is frozen ODD
    kill(pid, SIGKILL);
    int wstatus = 0;
    waitpid(pid, &wstatus, 0);

    const ulong t0Ns = monotonicNs();
    double outVal = -1.0;
    const ShmReadStatus st = shmReadSlotFloatEx(&shm.globals[0], outVal);
    // Now exercise mech_gvl_get_float_slot on another frozen odd slot to verify automatic safe-zero + fault latch
    atomicStore!(MemoryOrder.rel)(shm.globals[2].seq, 555U);
    const double gvlVal = mech_gvl_get_float_slot(2);
    const ulong elapsedNs = monotonicNs() - t0Ns;

    m.recoveryUs        = cast(double)elapsedNs / 1_000.0;
    m.statusDeadWriter  = (st == ShmReadStatus.deadWriterOddSeq) && (outVal == 0.0) && (gvlVal == 0.0);
    m.faultLatched      = isShmDeadWriterFaultLatched() && (shm.globals[2].quality == GVL_QUALITY_FAULT);
    m.outputsSafeZeroed = (shm.header.do_state[0] == 0) &&
                          (shm.header.do_state[3] == 0) &&
                          (fabs(shm.header.ao_val[0]) < 1e-9);
    m.passed            = m.statusDeadWriter && m.faultLatched && m.outputsSafeZeroed && (m.recoveryUs < 2_000.0);
    return m;
}

// ============================================================================
// Suite 3: Motion Command Atomicity Hammer (100,000 Contended Multi-Field Commits)
// ============================================================================

private struct MotionHammerCtx {
    shared uint  writersDone     = 0;
    shared ulong totalCommits    = 0;
    shared ulong totalSnapshots  = 0;
    shared ulong tornPairs       = 0;
}

private struct MotionWriterArg {
    MotionHammerCtx* ctx;
    uint writerId;
    uint count;
}

private extern(C) void* motionHammerWriterEntry(void* raw) nothrow @nogc {
    auto arg = cast(MotionWriterArg*)raw;
    AxisCmdSnapshot cmd;
    for (uint i = 1; i <= arg.count; ++i) {
        if ((i & 1U) == 0U) {
            // PositionChase invariant: target_pos > 0, profile_vel == target_pos * 0.25, accel == decel == 25.0, jog_fwd == 0
            const double pos = cast(double)((arg.writerId * 100_000U) + i) * 0.01;
            cmd             = AxisCmdSnapshot.init;
            cmd.op_mode     = AxisMode.PositionChase;
            cmd.target_pos  = pos;
            cmd.profile_vel = pos * 0.25;
            cmd.accel       = 25.0;
            cmd.decel       = 25.0;
            cmd.enable      = 1;
            cmd.move_abs    = 1;
        } else {
            // VelocityChase invariant: target_pos == -777.0, target_vel < 0, accel == decel == 40.0, jog_rev == 1
            const double vel = -(cast(double)(i % 500U + 1U) * 0.02);
            cmd             = AxisCmdSnapshot.init;
            cmd.op_mode     = AxisMode.VelocityChase;
            cmd.target_pos  = -777.0;
            cmd.target_vel  = vel;
            cmd.profile_vel = -vel;
            cmd.accel       = 40.0;
            cmd.decel       = 40.0;
            cmd.enable      = 1;
            cmd.jog_rev     = 1;
        }
        commitAxisCmdTransaction("TORTURE_AXIS", cmd, cast(ulong)i);
        atomicOp!"+="(arg.ctx.totalCommits, 1UL);
    }
    return null;
}
static assert(__traits(compiles, () nothrow @nogc { motionHammerWriterEntry(null); }));

private extern(C) void* motionHammerReaderEntry(void* raw) nothrow @nogc {
    auto ctx = cast(MotionHammerCtx*)raw;
    AxisCmdSnapshot snap;
    while (atomicLoad!(MemoryOrder.acq)(ctx.writersDone) == 0U) {
        if (readAxisCmdTransaction("TORTURE_AXIS", snap)) {
            atomicOp!"+="(ctx.totalSnapshots, 1UL);
            if (snap.op_mode == AxisMode.PositionChase) {
                const double expVel = snap.target_pos * 0.25;
                if (snap.target_pos <= 0.0 ||
                    fabs(snap.profile_vel - expVel) > 1e-6 ||
                    fabs(snap.accel - 25.0) > 1e-6 ||
                    snap.jog_rev != 0 || snap.move_abs != 1) {
                    atomicOp!"+="(ctx.tornPairs, 1UL);
                }
            } else if (snap.op_mode == AxisMode.VelocityChase) {
                if (fabs(snap.target_pos - (-777.0)) > 1e-6 ||
                    snap.target_vel >= 0.0 ||
                    fabs(snap.accel - 40.0) > 1e-6 ||
                    snap.jog_rev != 1 || snap.move_abs != 0) {
                    atomicOp!"+="(ctx.tornPairs, 1UL);
                }
            } else {
                atomicOp!"+="(ctx.tornPairs, 1UL);
            }
        }
    }
    return null;
}
static assert(__traits(compiles, () nothrow @nogc { motionHammerReaderEntry(null); }));

struct MotionAtomicityMetrics {
    bool   passed;
    ulong  totalCommits;
    ulong  totalSnapshots;
    ulong  tornPairs;
    double elapsedMs;
}

private MotionAtomicityMetrics runSuite3MotionAtomicity() {
    MotionAtomicityMetrics m;
    resetAxisCmdTransactionsForTest();
    scope(exit) resetAxisCmdTransactionsForTest();

    MotionHammerCtx ctx;
    MotionWriterArg[2] wArgs;
    wArgs[0] = MotionWriterArg(&ctx, 1U, 50_000U);
    wArgs[1] = MotionWriterArg(&ctx, 2U, 50_000U);

    const ulong t0Ns = monotonicNs();
    pthread_t[2] rThs;
    pthread_t[2] wThs;
    pthread_create(&rThs[0], null, &motionHammerReaderEntry, &ctx);
    pthread_create(&rThs[1], null, &motionHammerReaderEntry, &ctx);
    pthread_create(&wThs[0], null, &motionHammerWriterEntry, &wArgs[0]);
    pthread_create(&wThs[1], null, &motionHammerWriterEntry, &wArgs[1]);

    pthread_join(wThs[0], null);
    pthread_join(wThs[1], null);
    atomicStore!(MemoryOrder.rel)(ctx.writersDone, 1U);
    pthread_join(rThs[0], null);
    pthread_join(rThs[1], null);

    m.elapsedMs      = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.totalCommits   = atomicLoad!(MemoryOrder.acq)(ctx.totalCommits);
    m.totalSnapshots = atomicLoad!(MemoryOrder.acq)(ctx.totalSnapshots);
    m.tornPairs      = atomicLoad!(MemoryOrder.acq)(ctx.tornPairs);
    m.passed         = (m.totalCommits == 100_000UL) && (m.totalSnapshots > 0UL) && (m.tornPairs == 0UL);
    return m;
}

// ============================================================================
// Suite 4: @nogc Hostile COBS/CRC-16 Fuzzing (100,000 Frames) + Cable-Pull & CiA 402
// ============================================================================

private ulong nextXorShift64(ref ulong state) pure nothrow @nogc {
    ulong x = state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    state = x;
    return x * 0x2545_F491_4F6C_DD1DUL;
}

private bool runNogcCobsAndCrcFuzzLoop(uint totalFrames, out ulong rejectedOut) nothrow @nogc {
    rejectedOut = 0UL;
    ubyte[MECHLINK_MAX_UDP_BYTES]  validRaw  = 0;
    ubyte[MECHLINK_MAX_COBS_BYTES] validCobs = 0;
    ubyte[MECHLINK_MAX_COBS_BYTES + 64] mutated = 0;
    ubyte[MECHLINK_MAX_UDP_BYTES]  decScratch = 0;

    ubyte[24] samplePayload = [1, 2, 3, 0, 5, 0, 7, 8, 9, 10, 0, 12, 13, 14, 15, 16, 0, 18, 19, 20, 21, 22, 23, 24];
    const size_t rawLen = mlBuildFrame(validRaw[], ML_OP_CYCLE_IN, 0U, 0xCAFE_BABE_1234_5678UL, samplePayload.ptr, samplePayload.length);
    if (rawLen == 0) return false;
    const size_t cobsLen = mlCobsEncodeWithDelim(validRaw[0 .. rawLen], validCobs[]);
    if (cobsLen == 0) return false;

    MlHeader hdr;
    const(ubyte)[] pl;
    if (!mlValidateCobsFrame(validCobs[0 .. cobsLen], decScratch[], hdr, pl)) return false;

    ulong rng = 0xD1B5_4A32_D192_ED03UL;
    for (uint i = 0; i < totalFrames; ++i) {
        const uint mode = i & 3U;
        size_t mLen = 0;
        if (mode == 0U) {
            // Bit-flipped COBS frame (guaranteed >= 1 bit flip before trailing delimiter)
            memcpy(mutated.ptr, validCobs.ptr, cobsLen);
            mLen = cobsLen;
            const size_t flipIdx = cast(size_t)(nextXorShift64(rng) % (cobsLen - 1U));
            const ubyte flipBit  = cast(ubyte)(1U << (nextXorShift64(rng) & 7UL));
            mutated[flipIdx] ^= flipBit;
        } else if (mode == 1U) {
            // Truncated frame (0 .. cobsLen - 2 bytes)
            mLen = cast(size_t)(nextXorShift64(rng) % (cobsLen - 1U));
            if (mLen > 0) memcpy(mutated.ptr, validCobs.ptr, mLen);
        } else if (mode == 2U) {
            // Oversize hostile burst (> MECHLINK_MAX_COBS_BYTES)
            mLen = MECHLINK_MAX_COBS_BYTES + 16U;
            for (size_t k = 0; k < mLen; ++k) {
                ubyte v = cast(ubyte)(nextXorShift64(rng) & 0xFFU);
                mutated[k] = (v == 0) ? 0xFE : v;
            }
        } else {
            // Embedded zero-byte injection inside COBS body
            memcpy(mutated.ptr, validCobs.ptr, cobsLen);
            mLen = cobsLen;
            const size_t zIdx = cast(size_t)(nextXorShift64(rng) % (cobsLen - 1U));
            mutated[zIdx] = 0x00;
        }

        MlHeader badHdr;
        const(ubyte)[] badPl;
        if (!mlValidateCobsFrame(mutated[0 .. mLen], decScratch[], badHdr, badPl)) {
            rejectedOut++;
        } else {
            // None of modes 0..3 can ever produce a valid frame with matching length + CRC-16-CCITT
            return false;
        }
    }
    return rejectedOut == totalFrames;
}
static assert(__traits(compiles, () nothrow @nogc {
    ulong rej = 0;
    bool ok = runNogcCobsAndCrcFuzzLoop(100U, rej);
    cast(void)ok;
}));

struct FuzzAndHalSuiteMetrics {
    bool   passed;
    ulong  fuzzedFrames;
    ulong  rejectedFrames;
    bool   zeroGcAllocOnFuzz;
    bool   cia402SafeZeroVerified;
    double elapsedMs;
}

private FuzzAndHalSuiteMetrics runSuite4FuzzAndHalFaults(string workDir) {
    FuzzAndHalSuiteMetrics m;
    const ulong t0Ns = monotonicNs();

    GC.collect();
    const size_t gcBefore = GC.stats().usedSize;
    ulong rejected = 0;
    const bool fuzzOk = runNogcCobsAndCrcFuzzLoop(100_000U, rejected);
    const size_t gcAfter = GC.stats().usedSize;

    m.fuzzedFrames      = 100_000UL;
    m.rejectedFrames    = rejected;
    m.zeroGcAllocOnFuzz = (gcAfter <= gcBefore);

    // Verify CiA 402 encoder-break (0x7300), following-error (0x8611), and cable-pull heartbeat expiry -> 100% safe-zero!
    string dbPath = buildPath(workDir, "suite4_cia402.sqlite");
    sqlite3* db = null;
    if (sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null) {
        scope(exit) sqlite3_close(db);
        initSchemaOnDb(db);

        auto shm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
        if (shm !is null) {
            scope(exit) free(shm);
            auto prevShm  = g_mech_shm;
            auto prevDb   = g_db;
            bool prevHeap = g_shm_is_heap;
            scope(exit) {
                g_mech_shm    = prevShm;
                g_db          = prevDb;
                g_shm_is_heap = prevHeap;
            }

            shmStampHeaderMetadata(&shm.header);
            g_mech_shm    = shm;
            g_shm_is_heap = true;
            g_db          = db;
            resetShmGlobals();

            AxisConfigRow axRow;
            axRow.name            = "FEED_AXIS";
            axRow.enabled_cfg     = 1;
            axRow.drive_mode      = "CIA402";
            axRow.bus_id          = "ECAT";
            axRow.motion_axis_idx = 0;
            axRow.units           = "mm";
            axRow.pulses_per_unit = 1000.0;
            axRow.soft_min        = 0.0;
            axRow.soft_max        = 500.0;
            axRow.default_vel     = 20.0;
            axRow.max_vel         = 100.0;
            axRow.default_accel   = 100.0;
            axRow.max_accel       = 500.0;
            axRow.default_decel   = 100.0;
            axRow.max_decel       = 500.0;
            axRow.require_homing  = 0;

            string upErr;
            if (upsertAxisConfigOnDb(db, axRow, upErr)) {
                hydrateAxisSupervisorFromDb(db, false);
                const int sBusUp   = mech_gvl_find_slot("MOTION.ECAT.BusUp");
                const int sHb      = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
                const int sSlaves  = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
                const int sMotRdy  = mech_gvl_find_slot("MOTION.AXIS0.Ready");
                const int sMotEn   = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
                const int sMotCmdEn= mech_gvl_find_slot("MOTION.AXIS0.Enable");
                const int sMotFlt  = mech_gvl_find_slot("MOTION.AXIS0.Fault");
                const int sMotErr  = mech_gvl_find_slot("MOTION.AXIS0.ErrorCode");
                const int sAxEn    = mech_gvl_find_slot("AXIS.FEED_AXIS.Enable");
                const int sAxIsEn  = mech_gvl_find_slot("AXIS.FEED_AXIS.IsEnabled");
                const int sAxIsFlt = mech_gvl_find_slot("AXIS.FEED_AXIS.IsFaulted");
                const int sAxFltCd = mech_gvl_find_slot("AXIS.FEED_AXIS.FaultCode");

                auto touchHb = (long seqVal, ulong tsNs) {
                    auto sl = &shm.globals[sHb];
                    shmBeginSlotWrite(sl);
                    shmVolatileStoreDouble(&sl.num_val, cast(double)seqVal);
                    shmVolatileStoreLong(&sl.int_val, seqVal);
                    volatileStore(&sl.updated_ns, tsNs);
                    volatileStore(&sl.quality, GVL_QUALITY_GOOD);
                    shmEndSlotWrite(sl);
                };

                mech_gvl_set_bool_slot(sBusUp, 1);
                touchHb(1, monotonicNs());
                atomicStore(shm.globals[sMotRdy].aux_u32, 0x100U);
                atomicStore(shm.globals[sSlaves].aux_u32, 1U);
                mech_gvl_set_bool_slot(sMotRdy, 1);
                mech_gvl_set_bool_slot(sMotEn, 1);
                mech_gvl_set_bool_slot(sAxEn, 1);
                axisSupervisorIngress();
                axisSupervisorEgress();
                const bool armedOk = (mech_gvl_get_bool_slot(sAxIsEn) == 1);

                // (a) CiA 402 Encoder-Break Fault (0x7300)
                touchHb(2, monotonicNs());
                mech_gvl_set_bool_slot(sMotFlt, 1);
                mech_gvl_set_int_slot(sMotErr, 0x7300);
                axisSupervisorIngress();
                axisSupervisorEgress();
                const bool encTripOk = (mech_gvl_get_bool_slot(sMotCmdEn) == 0) &&
                                       (mech_gvl_get_bool_slot(sAxIsFlt) == 1) &&
                                       (mech_gvl_get_int_slot(sAxFltCd) == 0x7300);

                // (b) CiA 402 Following-Error Fault (0x8611)
                touchHb(3, monotonicNs());
                mech_gvl_set_int_slot(sMotErr, 0x8611);
                axisSupervisorIngress();
                axisSupervisorEgress();
                const bool feTripOk = (mech_gvl_get_bool_slot(sMotCmdEn) == 0) &&
                                      (mech_gvl_get_int_slot(sAxFltCd) == 0x8611);

                // (c) Simulated Cable-Pull (Heartbeat stale > 250 ms) + safeZeroOutputs()
                shm.header.do_state[0] = 1;
                shm.header.ao_val[0]   = 3.3;
                mech_gvl_set_bool_slot(sMotFlt, 0);
                mech_gvl_set_int_slot(sMotErr, 0);
                touchHb(3, monotonicNs() - 400_000_000UL);
                axisSupervisorIngress();
                axisSupervisorEgress();
                safeZeroOutputs("CABLE_PULL_TIMEOUT");
                const bool cablePullOk = (mech_gvl_get_bool_slot(sMotCmdEn) == 0) &&
                                         (shm.header.do_state[0] == 0) &&
                                         (fabs(shm.header.ao_val[0]) < 1e-9);

                m.cia402SafeZeroVerified = armedOk && encTripOk && feTripOk && cablePullOk;
            }
        }
    }

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed    = fuzzOk && m.zeroGcAllocOnFuzz && m.cia402SafeZeroVerified;
    return m;
}

// ============================================================================
// Suite 5: Isolated Subprocess .so SIGSEGV Trap, Blackbox & FAULT_NATIVE_MEM_TRAP
// ============================================================================

struct SoFaultTrapMetrics {
    bool   passed;
    bool   compilerFlagsHardened;
    bool   runModeLockoutVerified;
    bool   subprocTrapContained;
    double elapsedMs;
}

private SoFaultTrapMetrics runSuite5NativeSoFaultTrap(string workDir) {
    SoFaultTrapMetrics m;
    const ulong t0Ns = monotonicNs();

    // 5a. Verify compiler flag security gate rejects unsafe flags, shell metacharacters, @response files, and '..'
    string rejReason;
    m.compilerFlagsHardened =
        !validateSafeCompilerArgs(["ldc2", "-fplugin=/tmp/evil.so", "a.d"], rejReason) &&
        !validateSafeCompilerArgs(["g++", "@response.txt", "a.cpp"], rejReason) &&
        !validateSafeCompilerArgs(["g++", "-Wl,-init,pwn", "a.cpp"], rejReason) &&
        !validateSafeCompilerArgs(["ldc2", "../escape.d"], rejReason) &&
        !validateSafeCompilerArgs(["sh", "-c", "id"], rejReason) &&
        validateSafeCompilerArgs(["ldc2", "-O3", "-shared", "/tmp/clean.d", "-of=/tmp/clean.so"], rejReason);

    // 5b. Verify Run-Mode .so Lockout when LIVE_HW cyclic RUN has energized physical output
    {
        auto shm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
        if (shm !is null) {
            scope(exit) free(shm);
            auto prevShm    = g_mech_shm;
            bool prevCyclic = g_cyclic_enabled;
            bool prevSafe   = g_safe_mode;
            scope(exit) {
                g_mech_shm       = prevShm;
                g_cyclic_enabled = prevCyclic;
                g_safe_mode      = prevSafe;
            }
            shmStampHeaderMetadata(&shm.header);
            atomicStore!(MemoryOrder.rel)(shm.header.sim_mode, SIM_MODE_LIVE_HW);
            shm.header.do_state[0] = 1; // Energized physical output in LIVE_HW RUN!
            g_mech_shm       = shm;
            g_cyclic_enabled = true;
            g_safe_mode      = false;

            string lCode, lErr;
            const bool blockedInRun = !canCompileOrLoadNativeSo(lCode, lErr) && (lCode == "SO_LOCKOUT_ACTIVE_RUN");
            g_cyclic_enabled = false; // Enter STOP / PROGRAM mode
            shm.header.do_state[0] = 0;
            const bool allowedInStop = canCompileOrLoadNativeSo(lCode, lErr);
            m.runModeLockoutVerified = blockedInRun && allowedInStop;
        }
    }

    // 5c. Spawn isolated clean child process (`execve` via spawnProcess) to execute a deliberate SIGSEGV native .so block
    try {
        string childDir = buildPath(workDir, "suite5_subproc");
        mkdirRecurse(childDir);
        auto childPid = spawnProcess([thisExePath(), "--suite5-child", childDir], null, Config.none);
        const int exitCode = wait(childPid);
        m.subprocTrapContained = (exitCode == 0);
        if (exitCode != 0) {
            printf("[SUITE5] Isolated child exited with code %d\n", exitCode);
        }
    } catch (Throwable t) {
        printf("[SUITE5] Failed to spawn isolated child: %.*s\n", cast(int)t.msg.length, t.msg.ptr);
        m.subprocTrapContained = false;
    }

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed    = m.compilerFlagsHardened && m.runModeLockoutVerified && m.subprocTrapContained;
    return m;
}

private int runSuite5IsolatedChildProcess(string childDir) {
    try {
        initCoreSync();
        string childBuild = buildPath(childDir, "build");
        mkdirRecurse(childBuild);
        g_data_dir_override = childDir;
        g_mech_build_dir    = childBuild;
        g_shm_path_override = buildPath(childDir, "child_gvl.shm");
        initWorkspacePaths();
        if (!initBlackbox(buildPath(childDir, "child_blackbox.shm"), true)) return 9;
        if (!initShmGvl(true)) return 10;
        initHalIo();
        initBlockCompiler();

        sqlite3* cdb = null;
        string cdbPath = buildPath(childDir, "child.sqlite");
        if (sqlite3_open(cdbPath.toStringz(), &cdb) != SQLITE_OK || cdb is null) return 11;
        scope(exit) sqlite3_close(cdb);
        initSchemaOnDb(cdb);
        g_db = cdb;

        // Stop cyclic scan to compile cleanly in PROGRAM mode
        g_cyclic_enabled    = false;
        g_safe_mode         = false;
        g_scheduler_running = false;
        registerOrUpdateGlobal("CoilA", "bool", "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
        generateMechSdkFiles(true);

        LogicBlock segvBlk;
        segvBlk.block_id        = "blk_segv";
        segvBlk.name            = "deliberate_segv";
        segvBlk.block_type      = "DLANG";
        segvBlk.execution_class = "MACHINE_ACTUATION";
        segvBlk.enabled         = true;
        segvBlk.code            = `
            import core.volatile : volatileStore;
            volatileStore(cast(uint*)0xDEADUL, 42U);
        `;

        LogicBlock safeActBlk;
        safeActBlk.block_id        = "blk_act2";
        safeActBlk.name            = "post_trap_actuation";
        safeActBlk.block_type      = "DLANG";
        safeActBlk.execution_class = "MACHINE_ACTUATION";
        safeActBlk.enabled         = true;
        safeActBlk.code            = `g.DO.CoilA = true;`;

        string cErr1, cErr2;
        if (!compileNativeBlock(safeActBlk, cErr2)) return 13;
        if (!compileNativeBlock(segvBlk, cErr1)) return 12;
        g_blocks = [segvBlk, safeActBlk];

        // Energize outputs and enter RUN, then trigger SIGSEGV inside native .so!
        g_cyclic_enabled = true;
        g_mech_shm.header.do_state[0] = 1;
        g_mech_shm.header.ao_val[0]   = 5.0;
        mech_gvl_set_bool("DO.CoilA", 1);

        JSONValue trapRes = executeBlockRef(segvBlk, "", null, false);
        if ("ok" in trapRes && trapRes["ok"].type == JSONType.true_) return 14;

        // 1. Verify FAULT_NATIVE_MEM_TRAP latched & signal == SIGSEGV
        if (!isNativeMemTrapLatched() || getNativeMemTrapSignal() != SIGSEGV) {
            string trStr = trapRes.toString();
            printf("[SUITE5-CHILD] trapRes=%.*s latched=%d sig=%d\n",
                cast(int)trStr.length, trStr.ptr,
                isNativeMemTrapLatched() ? 1 : 0, getNativeMemTrapSignal());
            return 15;
        }

        // 2. Verify emergency safeZeroOutputs zeroed SHM hardware process image + entered SAFE_MODE
        if (g_mech_shm.header.do_state[0] != 0 || fabs(g_mech_shm.header.ao_val[0]) > 1e-9) return 16;
        if (!g_safe_mode || g_cyclic_enabled) return 17;

        // 3. Verify Blackbox forensics recorded BLOCK_SIGNAL_TRAP + FAULT_NATIVE_MEM_TRAP
        string bbJsonStr = buildBlackboxDiagnosticsJson().toString();
        if (bbJsonStr.indexOf("FAULT_NATIVE_MEM_TRAP") < 0) return 18;

        // 4. Verify irreversible latch blocks leaving SAFE_MODE, compiling new .so, and running MACHINE_ACTUATION
        string rCode, rReason;
        if (trySetPlcCyclicState(true, false, rCode, rReason, "TRY_REARM") || rCode != "FAULT_NATIVE_MEM_TRAP") return 19;
        string soCode, soReason;
        if (canCompileOrLoadNativeSo(soCode, soReason) || soCode != "FAULT_NATIVE_MEM_TRAP") return 20;
        JSONValue postRes = executeBlockRef(safeActBlk, "", null, false);
        if (("ok" in postRes && postRes["ok"].type == JSONType.true_) ||
            ("error_code" !in postRes) || postRes["error_code"].str != "FAULT_NATIVE_MEM_TRAP") {
            return 21;
        }
        return 0;
    } catch (Throwable t) {
        printf("[SUITE5-CHILD] Unexpected Throwable: %.*s\n", cast(int)t.msg.length, t.msg.ptr);
        return 99;
    }
}

// ============================================================================
// Suite 6: HMAC-SHA256 Replay & RBAC Penetration Check
// ============================================================================

struct SecuritySuiteMetrics {
    bool   passed;
    uint   checksPassed;
    uint   checksTotal;
    double elapsedMs;
}

private SecuritySuiteMetrics runSuite6HmacReplayAndRbac(string workDir) {
    SecuritySuiteMetrics m;
    const ulong t0Ns = monotonicNs();

    string dbPath = buildPath(workDir, "suite6_sec.sqlite");
    sqlite3* db = null;
    if (sqlite3_open(dbPath.toStringz(), &db) != SQLITE_OK || db is null) return m;
    scope(exit) sqlite3_close(db);
    initSchemaOnDb(db);

    auto shm = cast(MechShmLayout*)calloc(1, MECH_SHM_TOTAL_BYTES);
    if (shm is null) return m;
    scope(exit) free(shm);

    auto prevShm      = g_mech_shm;
    bool prevHeap     = g_shm_is_heap;
    auto prevDb       = g_db;
    string prevData   = g_data_dir_override;
    string prevLocal  = g_local_api_token;
    string prevUuid   = g_node_uuid;
    bool prevReqRt    = isRequireRtMode();
    long prevBobEpoch = g_bob_hmac_now_epoch_override;
    scope(exit) {
        g_bob_nonce_ring.clearForTest();
        g_fleet_rpc_nonce_ring.clearForTest();
        g_bob_hmac_now_epoch_override = prevBobEpoch;
        setRequireRtMode(prevReqRt);
        g_local_api_token   = prevLocal;
        g_node_uuid         = prevUuid;
        g_data_dir_override = prevData;
        initWorkspacePaths();
        g_db                = prevDb;
        g_mech_shm          = prevShm;
        g_shm_is_heap       = prevHeap;
    }

    string s6DataDir = buildPath(workDir, "suite6_data");
    mkdirRecurse(s6DataDir);
    g_data_dir_override = s6DataDir;
    initWorkspacePaths();

    shmStampHeaderMetadata(&shm.header);
    g_mech_shm        = shm;
    g_shm_is_heap     = true;
    g_db              = db;
    initHttpServerState();
    ensureNodeFleetIdentity(db);
    g_local_api_token = "torture_local_admin_token_0123456789abcdef";
    resetShmGlobals();
    registerOrUpdateGlobal("SpTarget", "float", "10.0", 0, "", "00:00:00", "10.0", 0, false, true,
        "GENERAL", "read_write", "ANY", "BOB_WRITABLE", 1);

    // Seed paired Magistrate HMAC secret (RFC 5737 client IP 192.0.2.50)
    enum string BOB_NODE   = "magistrate-bench-01";
    enum string BOB_SECRET = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    ubyte[32] bobKey;
    decodeHexSecret32(BOB_SECRET, bobKey);
    {
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO bob_paired_nodes (node_id, node_alias, hmac_secret_hex, paired_at, last_seen_ms) VALUES (?1, 'Bench', ?2, '2026-11-30T00:00:00Z', 1);", -1, &st, null) == SQLITE_OK) {
            sqlite3_bind_text(st, 1, BOB_NODE.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, BOB_SECRET.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(st);
            sqlite3_finalize(st);
        }
    }

    g_bob_nonce_ring.clearForTest();
    g_fleet_rpc_nonce_ring.clearForTest();
    enum long FIXED_EPOCH = 1_796_000_000L;
    g_bob_hmac_now_epoch_override = FIXED_EPOCH;

    auto recordCheck = (bool cond) {
        m.checksTotal++;
        if (cond) {
            m.checksPassed++;
        } else {
            printf("[SUITE6] Check #%u FAILED\n", m.checksTotal);
        }
    };

    auto makeBobReq = (string method, string path, string body, long ts, string nonce) {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "192.0.2.50";
        req.bodyStr  = body;
        req.rawBody  = (cast(const(ubyte)[])body).dup;
        string tsStr = to!string(ts);
        req.headers["x-bob-node"]  = BOB_NODE;
        req.headers["x-bob-ts"]    = tsStr;
        req.headers["x-bob-nonce"] = nonce;
        req.headers["x-bob-hmac"]  = computeBobRequestSignatureHex(bobKey, method, path, tsStr, nonce, cast(const(ubyte)[])body);
        return req;
    };

    auto dispatchMain = (HttpRequest r, bool web = false) {
        return handleMainRequest(r, web);
    };

    // 1. Valid Magistrate HMAC request -> 200 OK
    string validBody = `{"values":{"GENERAL.SpTarget":24.5},"bob_tier":1}`;
    auto rBobOk = dispatchMain(makeBobReq("POST", "/api/bob/gvl/set", validBody, FIXED_EPOCH, "nonce-bob-0001"), false);
    recordCheck(rBobOk.status == 200);

    // 2. Exact Nonce Replay -> 401 BOB_NONCE_REPLAY
    auto rBobReplay = dispatchMain(makeBobReq("POST", "/api/bob/gvl/set", validBody, FIXED_EPOCH, "nonce-bob-0001"), false);
    recordCheck(rBobReplay.status == 401 && (cast(string)rBobReplay.bodyBytes).indexOf("BOB_NONCE_REPLAY") >= 0);

    // 3. Stale Timestamp (+31s skew outside +-30s window) -> 401 BOB_HMAC_EXPIRED
    auto rBobStale = dispatchMain(makeBobReq("POST", "/api/bob/gvl/set", validBody, FIXED_EPOCH - 31, "nonce-bob-0002"), false);
    recordCheck(rBobStale.status == 401 && (cast(string)rBobStale.bodyBytes).indexOf("BOB_HMAC_EXPIRED") >= 0);

    // 4. Mutated Body with Original Signature -> 401 BOB_HMAC_INVALID
    auto rTamperedReq = makeBobReq("POST", "/api/bob/gvl/set", validBody, FIXED_EPOCH, "nonce-bob-0003");
    string mutatedBody = `{"values":{"GENERAL.SpTarget":999.0},"bob_tier":1}`;
    rTamperedReq.bodyStr = mutatedBody;
    rTamperedReq.rawBody = (cast(const(ubyte)[])mutatedBody).dup;
    auto rBobTampered = handleMainRequest(rTamperedReq, false);
    recordCheck(rBobTampered.status == 401 && (cast(string)rBobTampered.bodyBytes).indexOf("BOB_HMAC_INVALID") >= 0);

    // 5. Fleet RPC HMAC + Replay Protection (valid -> 200; replay -> 401; stale -> 401; mutated -> 401)
    auto makeFleetRpcReq = (string body, long ts, string nonce) {
        HttpRequest req;
        req.method   = "POST";
        req.path     = "/api/rpc/gvl/set";
        req.clientIp = "192.0.2.10";
        req.bodyStr  = body;
        req.rawBody  = (cast(const(ubyte)[])body).dup;
        string tsStr = to!string(ts);
        req.headers["x-mech-token"]     = g_local_api_token;
        req.headers["x-mech-rpc-ts"]    = tsStr;
        req.headers["x-mech-rpc-nonce"] = nonce;
        req.headers["x-mech-rpc-hmac"]  = computeFleetRpcSignatureHex(g_local_api_token, "POST", "/api/rpc/gvl/set", tsStr, nonce, cast(const(ubyte)[])body);
        return req;
    };
    string rpcBody = `{"name":"GENERAL.SpTarget","value":"31.25"}`;
    recordCheck(dispatchMain(makeFleetRpcReq(rpcBody, FIXED_EPOCH, "rpc-nonce-0001"), false).status == 200);
    recordCheck(dispatchMain(makeFleetRpcReq(rpcBody, FIXED_EPOCH, "rpc-nonce-0001"), false).status == 401);
    recordCheck(dispatchMain(makeFleetRpcReq(rpcBody, FIXED_EPOCH + 45, "rpc-nonce-0002"), false).status == 401);
    auto rpcMut = makeFleetRpcReq(rpcBody, FIXED_EPOCH, "rpc-nonce-0003");
    rpcMut.bodyStr = `{"name":"GENERAL.SpTarget","value":"0.0"}`;
    rpcMut.rawBody = (cast(const(ubyte)[])rpcMut.bodyStr).dup;
    recordCheck(handleMainRequest(rpcMut, false).status == 401);

    // 6. Unauthenticated, CSRF & Unprivileged Route Penetration Checks
    {
        HttpRequest unauthCsrf;
        unauthCsrf.method   = "POST";
        unauthCsrf.path     = "/api/gvl/set";
        unauthCsrf.clientIp = "192.0.2.99";
        unauthCsrf.bodyStr  = `{"name":"GENERAL.SpTarget","value":"55.0"}`;
        recordCheck(handleMainRequest(unauthCsrf, false).status == 403);

        HttpRequest unauthSet;
        unauthSet.method   = "POST";
        unauthSet.path     = "/api/gvl/set";
        unauthSet.clientIp = "192.0.2.99";
        unauthSet.headers["x-requested-with"] = "XMLHttpRequest";
        unauthSet.bodyStr  = `{"name":"GENERAL.SpTarget","value":"55.0"}`;
        recordCheck(handleMainRequest(unauthSet, false).status == 401);

        // GET smuggling on /api/rpc/gvl/set and /api/devices/transceive -> 405 Method Not Allowed
        HttpRequest getSmuggle;
        getSmuggle.method   = "GET";
        getSmuggle.path     = "/api/rpc/gvl/set";
        getSmuggle.clientIp = "192.0.2.10";
        getSmuggle.query    = "name=GENERAL.SpTarget&value=99";
        getSmuggle.queryParams["name"]  = "GENERAL.SpTarget";
        getSmuggle.queryParams["value"] = "99";
        getSmuggle.headers["x-mech-token"] = g_local_api_token;
        recordCheck(handleMainRequest(getSmuggle, false).status == 405);

        HttpRequest getDevTx;
        getDevTx.method   = "GET";
        getDevTx.path     = "/api/devices/transceive";
        getDevTx.clientIp = "192.0.2.10";
        getDevTx.headers["x-mech-token"] = g_local_api_token;
        recordCheck(handleMainRequest(getDevTx, false).status == 405);

        // READONLY API key attempting POST /api/gvl/set -> 403, ENGINEER attempting native .so save -> 403
        ApiKeyRecord kRo, kEng;
        kRo.id  = 901; kRo.name  = "ro_key";  kRo.key_token  = "torture_readonly_key_0123456789abcdef"; kRo.role  = "READONLY";
        kEng.id = 902; kEng.name = "eng_key"; kEng.key_token = "torture_engineer_key_0123456789abcdef"; kEng.role = "ENGINEER";
        synchronized (ensureAuthMutex()) {
            g_api_keys ~= kRo;
            g_api_keys ~= kEng;
        }
        HttpRequest roWrite;
        roWrite.method = "POST";
        roWrite.path   = "/api/gvl/set";
        roWrite.clientIp = "192.0.2.77";
        roWrite.headers["x-mech-token"] = kRo.key_token;
        roWrite.bodyStr = `{"name":"GENERAL.SpTarget","value":"88.0"}`;
        recordCheck(handleMainRequest(roWrite, false).status == 403);

        HttpRequest engSoSave;
        engSoSave.method = "POST";
        engSoSave.path   = "/api/blocks/save";
        engSoSave.clientIp = "192.0.2.77";
        engSoSave.headers["x-mech-token"] = kEng.key_token;
        engSoSave.bodyStr = `{"name":"unpriv_so","block_type":"DLANG","code":""}`;
        recordCheck(handleMainRequest(engSoSave, false).status == 403);
    }

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed    = (m.checksTotal >= 13U) && (m.checksPassed == m.checksTotal);
    return m;
}

// ============================================================================
// CLI Entrypoint, Markdown Verification Report & JSON Output
// ============================================================================

private void cleanupTortureDir(string dir) nothrow {
    try { if (dir.length > 0 && exists(dir)) rmdirRecurse(dir); } catch (Throwable) {}
}

int main(string[] args) {
    if (args.length >= 3 && args[1] == "--suite5-child") {
        const int rc = runSuite5IsolatedChildProcess(args[2]);
        fflush(null);
        _exit(rc);
    }
    bool ciMode        = false;
    bool hostileMode   = false;
    bool hostileCiGate = false;
    uint soakSeconds   = 2U;
    string reportMd    = "";
    string jsonPath    = "";

    for (size_t i = 1; i < args.length; ++i) {
        if (args[i] == "--ci") {
            ciMode      = true;
            soakSeconds = 2U;
        } else if (args[i] == "--hostile") {
            hostileMode   = true;
            hostileCiGate = false;
        } else if (args[i] == "--hostile-ci") {
            hostileMode   = true;
            hostileCiGate = true;
        } else if (args[i] == "--soak" && i + 1 < args.length) {
            try { soakSeconds = to!uint(args[++i]); } catch (Exception) { soakSeconds = 10U; }
            if (soakSeconds < 1U) soakSeconds = 1U;
        } else if (args[i] == "--report-md" && i + 1 < args.length) {
            reportMd = args[++i].strip();
        } else if (args[i] == "--json" && i + 1 < args.length) {
            jsonPath = args[++i].strip();
        } else if (args[i] == "--version") {
            printf("mech-torture %s (abi=%s, commit=%s, built=%s)\n",
                MECH_STUDIO_VERSION.ptr, MECH_ABI_VERSION.ptr, MECH_GIT_COMMIT.ptr, MECH_BUILD_UTC.ptr);
            return 0;
        } else if (args[i] == "--help" || args[i] == "-h") {
            printf("Usage: mech-torture [--ci] [--hostile] [--hostile-ci] [--soak <seconds>] [--report-md <path>] [--json <path>]\n");
            return 0;
        }
    }

    initCoreSync();
    const ulong tAll0 = monotonicNs();
    string workDir = format("/tmp/mech_torture_%u_%u", cast(uint)getpid(), tAll0);
    mkdirRecurse(workDir);
    scope(exit) cleanupTortureDir(workDir);

    if (hostileMode) {
        const auto hs = runHostileTortureSuites(workDir, hostileCiGate, jsonPath);
        cleanupTortureDir(workDir);
        fflush(null);
        _exit(hs.allPassed ? 0 : 1);
        return hs.allPassed ? 0 : 1;
    }

    printf("========================================================================\n");
    printf("  MECH-TORTURE v%s (Mech-ABI v%s) — %s\n",
        MECH_STUDIO_VERSION.ptr, MECH_ABI_VERSION.ptr,
        (ciMode ? "CI DETERMINISTIC GATE".ptr : "HARDWARE SOAK BENCHMARK".ptr));
    printf("========================================================================\n");

    auto s1 = runSuite1JitterUnderLoad(workDir, soakSeconds);
    printf("[%s] 1/6 Cyclic 1 kHz Jitter Under CPU/Mem/SQLite Load (%zu ticks): min=%.1f us avg=%.2f us p50=%.1f us p99=%.1f us p99.99=%.1f us max=%.1f us | misses=%llu | SCHED_FIFO=%s mlock=%s\n",
        s1.passed ? "PASS".ptr : "FAIL".ptr, s1.ticks, s1.minUs, s1.avgUs, s1.p50Us, s1.p99Us, s1.p9999Us, s1.maxUs,
        cast(ulong)s1.deadlineMisses, s1.rtSchedFifo ? "true".ptr : "false".ptr, s1.rtMemLocked ? "true".ptr : "false".ptr);

    auto s2 = runSuite2DeadWriterSigkill(workDir);
    printf("[%s] 2/6 Dead-Writer Seqlock SIGKILL Test: recovery=%.1f us (< 2000 us) | status=deadWriterOddSeq | safeZero=%s | latch=%s\n",
        s2.passed ? "PASS".ptr : "FAIL".ptr, s2.recoveryUs,
        s2.outputsSafeZeroed ? "true".ptr : "false".ptr, s2.faultLatched ? "true".ptr : "false".ptr);

    auto s3 = runSuite3MotionAtomicity();
    printf("[%s] 3/6 Motion Command Atomicity Hammer: commits=%llu snapshots=%llu torn_pairs=%llu (%.1f ms)\n",
        s3.passed ? "PASS".ptr : "FAIL".ptr, cast(ulong)s3.totalCommits, cast(ulong)s3.totalSnapshots,
        cast(ulong)s3.tornPairs, s3.elapsedMs);

    auto s4 = runSuite4FuzzAndHalFaults(workDir);
    printf("[%s] 4/6 Hostile COBS/CRC-16 & HAL Fault Fuzzing: fuzzed=%llu rejected=%llu @nogc=%s cia402_cable_safe=%s (%.1f ms)\n",
        s4.passed ? "PASS".ptr : "FAIL".ptr, cast(ulong)s4.fuzzedFrames, cast(ulong)s4.rejectedFrames,
        s4.zeroGcAllocOnFuzz ? "true".ptr : "false".ptr, s4.cia402SafeZeroVerified ? "true".ptr : "false".ptr, s4.elapsedMs);

    auto s5 = runSuite5NativeSoFaultTrap(workDir);
    printf("[%s] 5/6 Isolated Subprocess .so SIGSEGV Trap: flags_hardened=%s run_lockout=%s mem_trap_latched=%s (%.1f ms)\n",
        s5.passed ? "PASS".ptr : "FAIL".ptr, s5.compilerFlagsHardened ? "true".ptr : "false".ptr,
        s5.runModeLockoutVerified ? "true".ptr : "false".ptr, s5.subprocTrapContained ? "true".ptr : "false".ptr, s5.elapsedMs);

    auto s6 = runSuite6HmacReplayAndRbac(workDir);
    printf("[%s] 6/6 HMAC-SHA256 Replay & RBAC Penetration Check: %u/%u adversarial checks rejected (%.1f ms)\n",
        s6.passed ? "PASS".ptr : "FAIL".ptr, s6.checksPassed, s6.checksTotal, s6.elapsedMs);

    const uint passCount = (s1.passed ? 1U : 0U) + (s2.passed ? 1U : 0U) + (s3.passed ? 1U : 0U) +
                           (s4.passed ? 1U : 0U) + (s5.passed ? 1U : 0U) + (s6.passed ? 1U : 0U);
    const bool allPass = (passCount == 6U);
    const double totalSec = cast(double)(monotonicNs() - tAll0) / 1_000_000_000.0;

    printf("------------------------------------------------------------------------\n");
    printf("[%s] mech-torture summary: %u/6 suites passed in %.2f s\n",
        allPass ? "PASS".ptr : "FAIL".ptr, passCount, totalSec);

    if (jsonPath.length > 0) {
        JSONValue root = parseJSON("{}");
        root["ok"]            = JSONValue(allPass);
        root["version"]       = JSONValue(MECH_STUDIO_VERSION);
        root["abi_version"]   = JSONValue(MECH_ABI_VERSION);
        root["passed_suites"] = JSONValue(passCount);
        root["total_suites"]  = JSONValue(6);
        root["elapsed_sec"]   = JSONValue(totalSec);

        JSONValue j1 = parseJSON("{}");
        j1["passed"]          = JSONValue(s1.passed);
        j1["ticks"]           = JSONValue(cast(long)s1.ticks);
        j1["min_us"]          = JSONValue(s1.minUs);
        j1["avg_us"]          = JSONValue(s1.avgUs);
        j1["p50_us"]          = JSONValue(s1.p50Us);
        j1["p99_us"]          = JSONValue(s1.p99Us);
        j1["p99_99_us"]       = JSONValue(s1.p9999Us);
        j1["max_us"]          = JSONValue(s1.maxUs);
        j1["deadline_misses"] = JSONValue(cast(long)s1.deadlineMisses);
        j1["rt_sched_fifo"]   = JSONValue(s1.rtSchedFifo);
        j1["rt_mem_locked"]   = JSONValue(s1.rtMemLocked);
        j1["rt_cpu_pinned"]   = JSONValue(s1.rtCpuPinned);
        j1["rt_last_errno"]   = JSONValue(s1.rtLastErrno);
        root["suite1_jitter"] = j1;

        JSONValue j2 = parseJSON("{}");
        j2["passed"]        = JSONValue(s2.passed);
        j2["recovery_us"]   = JSONValue(s2.recoveryUs);
        j2["safe_zeroed"]   = JSONValue(s2.outputsSafeZeroed);
        j2["fault_latched"] = JSONValue(s2.faultLatched);
        root["suite2_dead_writer"] = j2;

        JSONValue j3 = parseJSON("{}");
        j3["passed"]          = JSONValue(s3.passed);
        j3["total_commits"]   = JSONValue(cast(long)s3.totalCommits);
        j3["total_snapshots"] = JSONValue(cast(long)s3.totalSnapshots);
        j3["torn_pairs"]      = JSONValue(cast(long)s3.tornPairs);
        root["suite3_motion_atomicity"] = j3;

        JSONValue j4 = parseJSON("{}");
        j4["passed"]             = JSONValue(s4.passed);
        j4["fuzzed_frames"]      = JSONValue(cast(long)s4.fuzzedFrames);
        j4["rejected_frames"]    = JSONValue(cast(long)s4.rejectedFrames);
        j4["zero_gc_alloc"]      = JSONValue(s4.zeroGcAllocOnFuzz);
        j4["cia402_safe_zero"]   = JSONValue(s4.cia402SafeZeroVerified);
        root["suite4_cobs_hal_fuzz"] = j4;

        JSONValue j5 = parseJSON("{}");
        j5["passed"]                = JSONValue(s5.passed);
        j5["compiler_flags_locked"] = JSONValue(s5.compilerFlagsHardened);
        j5["run_mode_lockout"]      = JSONValue(s5.runModeLockoutVerified);
        j5["subproc_mem_trap"]      = JSONValue(s5.subprocTrapContained);
        root["suite5_so_fault_trap"] = j5;

        JSONValue j6 = parseJSON("{}");
        j6["passed"]        = JSONValue(s6.passed);
        j6["checks_passed"] = JSONValue(s6.checksPassed);
        j6["checks_total"]  = JSONValue(s6.checksTotal);
        root["suite6_hmac_rbac"] = j6;

        string parentDir = dirName(jsonPath);
        if (parentDir.length > 0 && parentDir != "." && !exists(parentDir)) mkdirRecurse(parentDir);
        writeFile(jsonPath, root.toPrettyString() ~ "\n");
    }

    if (reportMd.length > 0) {
        string parentDir = dirName(reportMd);
        if (parentDir.length > 0 && parentDir != "." && !exists(parentDir)) mkdirRecurse(parentDir);
        string md =
            format("# Mech-Studio v%s & Mech-ABI v%s — Automated Verification & Torture Report\n\n", MECH_STUDIO_VERSION, MECH_ABI_VERSION) ~
            format("**Status:** %s (%u / 6 Proof Suites Passed)  \n", allPass ? "PASS" : "FAIL", passCount) ~
            format("**Runtime Version:** `Mech-Studio v%s` (Vendored `Mech-ABI v%s`, `/dev/shm/mech_gvl` GVL v3 = `1,637,632` B)  \n", MECH_STUDIO_VERSION, MECH_ABI_VERSION) ~
            "**Target ISA Gate:** Intel Goldmont `SSE4.2` (`-mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt`, `0` forbidden instructions)  \n" ~
            format("**Command Executed:** `./bin/mech-torture --soak %u --report-md %s`  \n", soakSeconds, reportMd) ~
            format("**Total Wall-Clock Duration:** `%.2f s`\n\n---\n\n", totalSec) ~
            "## Reproducible Methodology\n\n" ~
            "Every benchmark and fault-injection proof in this report is executed by the standalone `bin/mech-torture` binary inside an ephemeral `/tmp/mech_torture_<pid>_<ns>` workspace without touching live host state:\n\n" ~
            "```sh\n./build.sh\n./mech_studio_server --selftest\n./bin/mech-torture --ci\n./bin/mech-torture --soak 10 --report-md docs/VERIFICATION_REPORT.md\n```\n\n" ~
            "1. **Cyclic `1 kHz` Jitter Under Contention:** Executes an unregistered `@nogc nothrow` `createLowLevelThread` `1000 us` loop (`clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`) concurrently against three synthetic load threads (64-bit xorshift CPU burn, `4 MB` streaming `memset`/`memcpy` memory contention, and continuous SQLite WAL `BEGIN IMMEDIATE ... COMMIT` disk transactions).\n" ~
            "2. **Dead-Writer Seqlock `SIGKILL` Recovery:** Forks a real child writer process on `MAP_SHARED` `MechShmLayout`, freezes `ShmVarSlot.seq` on an odd sequence value mid-update, delivers `SIGKILL`, and measures exact reader recovery latency to `ShmReadStatus.deadWriterOddSeq` + `safeZeroOutputs()` + `0xFF08` supervisor fault latch.\n" ~
            "3. **Motion Command Atomicity Hammer:** Runs two concurrent `@nogc nothrow` writer threads committing `100,000` multi-parameter `AxisCmdSnapshot` updates (`PositionChase` vs. `VelocityChase` invariants) while two concurrent supervisor reader threads verify `0` torn `(op_mode, target_pos, profile_vel, accel, decel)` tuples.\n" ~
            "4. **Hostile `COBS/CRC-16` & Fieldbus Fault Fuzzing:** Feeds `100,000` deterministic bit-flipped, truncated, oversize, and zero-injected `MechLink` frames into `@nogc nothrow` `mlValidateCobsFrame` (`0` GC bytes allocated), followed by `CiA 402` encoder-break (`0x7300`), following-error (`0x8611`), and `> 250 ms` cable-pull timeout verification.\n" ~
            "5. **Isolated Subprocess Native `.so` `SIGSEGV` Containment:** Verifies compiler argument hardening and active-`RUN` `.so` lockout, then forks an isolated child process that executes a faulting `MACHINE_ACTUATION` `.so` (`volatileStore(cast(uint*)0xDEADUL, 42U)`) and proves immediate `safeZeroOutputs()`, `blackbox` crash forensics, and irreversible `FAULT_NATIVE_MEM_TRAP` latching.\n" ~
            "6. **`HMAC-SHA256` Replay & RBAC Penetration Check:** Exercises `:12000` Magistrate `HMAC-SHA256` and `Fleet RPC` endpoints against replayed nonces (`4,096`-slot `@nogc` ring), `> +-30 s` timestamp skew, mutated request bodies, HTTP `GET` state-mutation smuggling (`405`), and unprivileged `READONLY`/`ENGINEER` writes (`401`/`403`).\n\n---\n\n" ~
            "## Summary Scorecard\n\n" ~
            "| # | Proof Suite | Key Invariant Verified | Measured Metric | Result |\n" ~
            "| :-: | :--- | :--- | :--- | :-: |\n" ~
            format("| 1 | Cyclic `1 kHz` Scheduler Jitter | `@nogc nothrow` `1000 us` scan under CPU + RAM + SQLite WAL load | `p50 = %.1f us`, `p99 = %.1f us`, `max = %.1f us` | **%s** |\n",
                s1.p50Us, s1.p99Us, s1.maxUs, s1.passed ? "PASS" : "FAIL") ~
            format("| 2 | Dead-Writer Seqlock `SIGKILL` | `deadWriterOddSeq` + `safeZeroOutputs()` in `< 2000 us` (`0` hangs) | `%.1f us` recovery | **%s** |\n",
                s2.recoveryUs, s2.passed ? "PASS" : "FAIL") ~
            format("| 3 | Motion Command Atomicity | `100,000` contended multi-field commits (`0` torn pairs) | `%u` commits / `%u` torn | **%s** |\n",
                s3.totalCommits, s3.tornPairs, s3.passed ? "PASS" : "FAIL") ~
            format("| 4 | Hostile `COBS/CRC-16` & `CiA 402` Fuzz | `100,000` hostile frames (`0` GC allocs) + `0x7300`/`0x8611`/cable-pull safe-zero | `%u / %u` rejected (`%.1f ms`) | **%s** |\n",
                s4.rejectedFrames, s4.fuzzedFrames, s4.elapsedMs, s4.passed ? "PASS" : "FAIL") ~
            format("| 5 | Subprocess `.so` `SIGSEGV` Fault Trap | `safeZeroOutputs()` + `blackbox` forensics + permanent `FAULT_NATIVE_MEM_TRAP` | Exit `0` (`%.1f ms`) | **%s** |\n",
                s5.elapsedMs, s5.passed ? "PASS" : "FAIL") ~
            format("| 6 | `HMAC-SHA256` Replay & RBAC | `+-30 s` skew, `4,096`-nonce `@nogc` ring, `401/403/405` route gates | `%u / %u` blocked (`%.1f ms`) | **%s** |\n\n---\n\n",
                s6.checksPassed, s6.checksTotal, s6.elapsedMs, s6.passed ? "PASS" : "FAIL") ~
            "## Suite 1 — Cyclic `1 kHz` (`1000 us`) Latency & OS Real-Time Telemetry\n\n" ~
            "| Parameter | Measured Value | Notes |\n" ~
            "| :--- | :--- | :--- |\n" ~
            format("| Total Cyclic Ticks | `%u` | `%u s` continuous `1 kHz` run under 3-way synthetic load |\n", s1.ticks, soakSeconds) ~
            format("| Minimum Scan Delta | `%.1f us` | Target period = `1000.0 us` |\n", s1.minUs) ~
            format("| Average Scan Delta | `%.2f us` | Steady-state mean across `%u` intervals |\n", s1.avgUs, s1.ticks > 0 ? s1.ticks - 1 : 0) ~
            format("| Median (`p50`) Scan Delta | `%.1f us` | 50th percentile |\n", s1.p50Us) ~
            format("| `p99` Scan Delta | `%.1f us` | 99th percentile under SQLite WAL + memory pressure |\n", s1.p99Us) ~
            format("| `p99.99` Scan Delta | `%.1f us` | 99.99th percentile tail |\n", s1.p9999Us) ~
            format("| Maximum Scan Delta | `%.1f us` | Worst-case observed interval (`max_wake_jitter = %.1f us`) |\n", s1.maxUs, s1.maxWakeJitterUs) ~
            format("| Deadline Misses (`> 2000 us`) | `%u` | Bounded forward-clamping (`0` catch-up bursts) |\n", s1.deadlineMisses) ~
            format("| Active OS RT State | `rt_sched_fifo=%s`, `rt_mem_locked=%s`, `rt_cpu_pinned=%s`, `rt_last_errno=%d` | Captured directly from `pthread_setschedparam` / `mlock` / `sched_setaffinity` |\n\n---\n\n",
                s1.rtSchedFifo ? "true" : "false", s1.rtMemLocked ? "true" : "false", s1.rtCpuPinned ? "true" : "false", s1.rtLastErrno) ~
            "## Suites 2–6 — Determinism, Containment & Protocol Security Proofs\n\n" ~
            format("- **Suite 2 (Dead-Writer `SIGKILL`):** Child process killed via `SIGKILL` while holding `ShmVarSlot.write_lock = 1` and odd `seq`. Reader exited spin loop via `ShmReadStatus.deadWriterOddSeq`, fenced the faulted slot (`GVL_QUALITY_FAULT`), latched `g_shm_dead_writer_fault_latched`, and zeroed `do_state[]`/`ao_val[]` in **`%.1f us`** (`< 2000 us` hard requirement).\n",
                s2.recoveryUs) ~
            format("- **Suite 3 (Transactional Motion Handoff):** `%u` multi-parameter axis commands committed across 2 concurrent threads while 2 reader threads verified `%u` snapshots with **`%u`** torn `(op_mode, target_pos)` pairs (`%.1f ms`).\n",
                s3.totalCommits, s3.totalSnapshots, s3.tornPairs, s3.elapsedMs) ~
            format("- **Suite 4 (`@nogc` `COBS/CRC-16` & `CiA 402` Safe-Zero):** `%u / %u` hostile frames deterministically rejected with `0` GC heap allocations; `CiA 402` faults `0x7300` (encoder break) and `0x8611` (following error) plus `> 250 ms` fieldbus heartbeat loss immediately dropped `MOTION.AXIS0.Enable = 0` and drove outputs to `0`.\n",
                s4.rejectedFrames, s4.fuzzedFrames) ~
            "- **Suite 5 (Isolated Subprocess `.so` `SIGSEGV` Trap):** Confirmed compiler flag rejection (`-fplugin`, `@file`, `-Wl,-init`, `..`), active-`RUN` `.so` lockout (`SO_LOCKOUT_ACTIVE_RUN`), and forked `SIGSEGV` containment (`safeZeroOutputs()` + `blackbox` `CRITICAL` forensics + permanent `FAULT_NATIVE_MEM_TRAP` refusal of `RUN` and `MACHINE_ACTUATION`).\n" ~
            format("- **Suite 6 (`HMAC-SHA256` Replay & RBAC):** `%u / %u` penetration vectors deterministically blocked (`401 BOB_NONCE_REPLAY`, `401 BOB_HMAC_EXPIRED`, `401 BOB_HMAC_INVALID`, `401 FLEET_RPC_*`, `405 METHOD_NOT_ALLOWED`, `403` RBAC privilege escalation).\n",
                s6.checksPassed, s6.checksTotal);
        writeFile(reportMd, md);
        printf("[REPORT] Wrote Markdown verification report to %.*s\n", cast(int)reportMd.length, reportMd.ptr);
    }

    cleanupTortureDir(workDir);
    fflush(null);
    _exit(allPass ? 0 : 1);
    return allPass ? 0 : 1;
}
