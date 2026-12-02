module runtime.rt_sync;

import core.atomic : atomicLoad, atomicStore, atomicOp, atomicFence, cas, pause, MemoryOrder;
import core.volatile : volatileLoad, volatileStore;
import core.stdc.string : memcpy, memset, strncmp;
import core.stdc.errno : EINTR;
import core.sys.posix.pthread : pthread_mutex_t, pthread_mutexattr_t,
    pthread_mutexattr_init, pthread_mutexattr_destroy, pthread_mutexattr_settype,
    pthread_mutex_init, pthread_mutex_destroy, pthread_mutex_lock,
    pthread_mutex_trylock, pthread_mutex_unlock, PTHREAD_MUTEX_RECURSIVE;
import core.sys.posix.sched : sched_yield;
import shm_layout : MechShmLayout, ShmVarSlot, MECH_MAX_GLOBALS, shmVolatileStoreDouble, shmVolatileStoreInt;

extern (C) nothrow @nogc {
    int pthread_mutexattr_setprotocol(pthread_mutexattr_t* attr, int protocol);
    int pthread_mutexattr_getprotocol(const(pthread_mutexattr_t)* attr, int* protocol);
}

enum int LINUX_PTHREAD_PRIO_NONE    = 0;
enum int LINUX_PTHREAD_PRIO_INHERIT = 1;
enum int LINUX_PTHREAD_PRIO_PROTECT = 2;

/// Zero-allocation (@nogc nothrow) POSIX priority-inheriting mutex (`PTHREAD_PRIO_INHERIT`).
/// Safe to acquire from unregistered `createLowLevelThread` `SCHED_FIFO` real-time scan loops
/// without GC involvement, spin-waiting, or force-steal lock corruption.
struct RtPiMutex {
    private pthread_mutex_t _mtx;
    private shared uint _initState = 0; // 0 = uninit, 1 = initializing, 2 = ready
    private shared uint _prioInheritActive = 0;
    private shared uint _recursive = 0;
    private shared ulong _lockErrors = 0;

    void initialize(bool recursive = false) nothrow @nogc {
        uint st = atomicLoad!(MemoryOrder.acq)(_initState);
        if (st == 2U) return;
        if (cas(&_initState, 0U, 1U)) {
            atomicStore!(MemoryOrder.rel)(_recursive, recursive ? 1U : 0U);
            pthread_mutexattr_t attr;
            bool ok = false;
            bool pi = false;
            if (pthread_mutexattr_init(&attr) == 0) {
                if (recursive) {
                    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
                }
                if (pthread_mutexattr_setprotocol(&attr, LINUX_PTHREAD_PRIO_INHERIT) == 0) {
                    int proto = 0;
                    if (pthread_mutexattr_getprotocol(&attr, &proto) == 0 && proto == LINUX_PTHREAD_PRIO_INHERIT) {
                        pi = true;
                    }
                    if (pthread_mutex_init(&_mtx, &attr) == 0) {
                        ok = true;
                    }
                }
                pthread_mutexattr_destroy(&attr);
            }
            if (!ok) {
                pi = false;
                pthread_mutexattr_t fb;
                if (pthread_mutexattr_init(&fb) == 0) {
                    if (recursive) {
                        pthread_mutexattr_settype(&fb, PTHREAD_MUTEX_RECURSIVE);
                    }
                    pthread_mutex_init(&_mtx, &fb);
                    pthread_mutexattr_destroy(&fb);
                } else {
                    pthread_mutex_init(&_mtx, null);
                }
            }
            atomicStore!(MemoryOrder.rel)(_prioInheritActive, pi ? 1U : 0U);
            atomicStore!(MemoryOrder.rel)(_initState, 2U);
            return;
        }
        while (atomicLoad!(MemoryOrder.acq)(_initState) != 2U) {
            sched_yield();
        }
    }

    pragma(inline, true)
    private void ensureReady() nothrow @nogc {
        if (atomicLoad!(MemoryOrder.acq)(_initState) != 2U) {
            initialize(atomicLoad!(MemoryOrder.acq)(_recursive) != 0U);
        }
    }

    void lock() nothrow @nogc {
        ensureReady();
        for (;;) {
            int rc = pthread_mutex_lock(&_mtx);
            if (rc == 0) return;
            if (rc == EINTR) continue;
            atomicOp!"+="(_lockErrors, 1UL);
            return;
        }
    }

    bool tryLock() nothrow @nogc {
        ensureReady();
        return pthread_mutex_trylock(&_mtx) == 0;
    }

    void unlock() nothrow @nogc {
        if (pthread_mutex_unlock(&_mtx) != 0) {
            atomicOp!"+="(_lockErrors, 1UL);
        }
    }

    bool hasPriorityInheritance() const nothrow @nogc {
        return atomicLoad!(MemoryOrder.acq)(_prioInheritActive) != 0U;
    }

    ulong lockErrorCount() const nothrow @nogc {
        return atomicLoad!(MemoryOrder.acq)(_lockErrors);
    }
}

static assert(__traits(compiles, () nothrow @nogc {
    __gshared RtPiMutex m;
    m.initialize(false);
    m.lock();
    m.unlock();
}));

// ============================================================================
// Packed @nogc Transactional Axis Command Handoff & SHM Multi-Slot Fence
// Prevents AxisSupervisor from ever observing a new op_mode paired with a
// previous cycle's target_pos / velocity / accel / decel under contention.
// ============================================================================

enum size_t MAX_AXIS_CMD_TX_SLOTS = 64;

align(8) struct AxisCmdSnapshot {
    uint     cmd_gen     = 0;
    int      op_mode     = 0;
    double   target_pos  = 0.0;
    double   target_vel  = 0.0;
    double   profile_vel = 0.0;
    double   accel       = 0.0;
    double   decel       = 0.0;
    double   nudge_delta = 0.0;
    ubyte    enable      = 0;
    ubyte    jog_fwd     = 0;
    ubyte    jog_rev     = 0;
    ubyte    move_abs    = 0;
    ubyte    fault_reset = 0;
    ubyte[3] reserved    = 0;
}
static assert(AxisCmdSnapshot.sizeof == 64);

align(64) struct AxisCmdTxSlot {
    char[48]        axis_key   = 0;
    shared(ubyte)   used       = 0;
    shared(ubyte)   write_lock = 0;
    ubyte[2]        _pad0      = 0;
    shared(uint)    seq        = 0; // odd = writing, even = committed
    ulong           updated_ns = 0;
    AxisCmdSnapshot snap;
}

private __gshared AxisCmdTxSlot[MAX_AXIS_CMD_TX_SLOTS] g_axis_cmd_tx_slots;
private __gshared shared(ubyte)[64] g_shm_axis_tx_locks = 0;

private void acquireTinySpinLock(shared(ubyte)* lk) nothrow @nogc {
    if (lk is null) return;
    if (cas(lk, cast(ubyte)0, cast(ubyte)1)) return;
    for (uint s = 0; s < 4096U; ++s) {
        pause();
        if (cas(lk, cast(ubyte)0, cast(ubyte)1)) return;
        if ((s & 255U) == 255U) sched_yield();
    }
    while (!cas(lk, cast(ubyte)0, cast(ubyte)1)) {
        sched_yield();
    }
}

private void releaseTinySpinLock(shared(ubyte)* lk) nothrow @nogc {
    if (lk is null) return;
    atomicStore!(MemoryOrder.rel)(*lk, cast(ubyte)0);
}

private int findOrAllocAxisTxSlot(const(char)[] axisKey, bool createIfMissing) nothrow @nogc {
    if (axisKey.length == 0 || axisKey.length >= 48) return -1;
    for (size_t i = 0; i < MAX_AXIS_CMD_TX_SLOTS; ++i) {
        if (atomicLoad!(MemoryOrder.acq)(g_axis_cmd_tx_slots[i].used) == 0) continue;
        if (strncmp(g_axis_cmd_tx_slots[i].axis_key.ptr, axisKey.ptr, axisKey.length) == 0 &&
            g_axis_cmd_tx_slots[i].axis_key[axisKey.length] == 0) {
            return cast(int)i;
        }
    }
    if (!createIfMissing) return -1;
    for (size_t i = 0; i < MAX_AXIS_CMD_TX_SLOTS; ++i) {
        if (cas(&g_axis_cmd_tx_slots[i].used, cast(ubyte)0, cast(ubyte)1)) {
            memset(g_axis_cmd_tx_slots[i].axis_key.ptr, 0, 48);
            memcpy(g_axis_cmd_tx_slots[i].axis_key.ptr, axisKey.ptr, axisKey.length);
            atomicFence!(MemoryOrder.rel)();
            atomicStore!(MemoryOrder.rel)(g_axis_cmd_tx_slots[i].used, cast(ubyte)2);
            return cast(int)i;
        }
    }
    return -1;
}

/// Atomically publish a complete multi-parameter axis command bundle with release-ordered generation counter.
uint commitAxisCmdTransaction(const(char)[] axisKey, const ref AxisCmdSnapshot cmd, ulong nowNs = 0UL) nothrow @nogc {
    int idx = findOrAllocAxisTxSlot(axisKey, true);
    if (idx < 0) return 0U;
    AxisCmdTxSlot* slot = &g_axis_cmd_tx_slots[idx];
    while (atomicLoad!(MemoryOrder.acq)(slot.used) < 2) pause();

    acquireTinySpinLock(&slot.write_lock);
    uint curSeq = atomicLoad!(MemoryOrder.acq)(slot.seq);
    uint oddSeq = (curSeq & 1U) != 0U ? curSeq : cast(uint)(curSeq + 1U);
    atomicStore!(MemoryOrder.rel)(slot.seq, oddSeq);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }

    uint nextGen = slot.snap.cmd_gen + 1U;
    if (nextGen == 0U) nextGen = 1U;
    volatileStore(&slot.snap.cmd_gen,          nextGen);
    shmVolatileStoreInt(&slot.snap.op_mode,    cmd.op_mode);
    shmVolatileStoreDouble(&slot.snap.target_pos,  cmd.target_pos);
    shmVolatileStoreDouble(&slot.snap.target_vel,  cmd.target_vel);
    shmVolatileStoreDouble(&slot.snap.profile_vel, cmd.profile_vel);
    shmVolatileStoreDouble(&slot.snap.accel,       cmd.accel);
    shmVolatileStoreDouble(&slot.snap.decel,       cmd.decel);
    shmVolatileStoreDouble(&slot.snap.nudge_delta, cmd.nudge_delta);
    volatileStore(&slot.snap.enable,           cmd.enable);
    volatileStore(&slot.snap.jog_fwd,          cmd.jog_fwd);
    volatileStore(&slot.snap.jog_rev,          cmd.jog_rev);
    volatileStore(&slot.snap.move_abs,         cmd.move_abs);
    volatileStore(&slot.snap.fault_reset,      cmd.fault_reset);
    volatileStore(&slot.updated_ns,            nowNs);

    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(slot.seq, cast(uint)(oddSeq + 1U));
    releaseTinySpinLock(&slot.write_lock);
    return nextGen;
}

/// Tear-free acquire-fenced read of a committed `AxisCmdSnapshot` (0 torn `(op_mode, target_pos)` pairs).
bool readAxisCmdTransaction(const(char)[] axisKey, out AxisCmdSnapshot outCmd) nothrow @nogc {
    outCmd = AxisCmdSnapshot.init;
    int idx = findOrAllocAxisTxSlot(axisKey, false);
    if (idx < 0) return false;
    const(AxisCmdTxSlot)* slot = &g_axis_cmd_tx_slots[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.used) < 2) return false;

    ulong[8] rawWords = void;
    for (uint attempt = 0; attempt < 8192U; ++attempt) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) {
            pause();
            if ((attempt & 255U) == 255U) sched_yield();
            continue;
        }
        const(ulong)* wp = cast(const(ulong)*)&slot.snap;
        foreach (k; 0 .. 8) {
            rawWords[k] = volatileLoad(cast(ulong*)(wp + k));
        }
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            memcpy(&outCmd, rawWords.ptr, AxisCmdSnapshot.sizeof);
            return outCmd.cmd_gen != 0U;
        }
        pause();
    }
    outCmd = AxisCmdSnapshot.init;
    return false;
}

void resetAxisCmdTransactionsForTest() nothrow @nogc {
    foreach (ref s; g_axis_cmd_tx_slots) {
        atomicStore!(MemoryOrder.rel)(s.used, cast(ubyte)0);
        atomicStore!(MemoryOrder.rel)(s.write_lock, cast(ubyte)0);
        atomicStore!(MemoryOrder.rel)(s.seq, 0U);
        s.snap = AxisCmdSnapshot.init;
    }
}

/// Begin an atomic multi-slot SHM axis command transaction fenced on `shm.globals[modeSlotIdx].aux_u32`.
uint beginShmAxisCommandTx(MechShmLayout* shm, int modeSlotIdx) nothrow @nogc {
    if (shm is null || modeSlotIdx < 0 || modeSlotIdx >= cast(int)MECH_MAX_GLOBALS) return 0U;
    acquireTinySpinLock(&g_shm_axis_tx_locks[cast(size_t)modeSlotIdx & 63U]);
    ShmVarSlot* mSlot = &shm.globals[modeSlotIdx];
    uint cur = atomicLoad!(MemoryOrder.acq)(mSlot.aux_u32);
    uint odd = (cur & 1U) != 0U ? cur : cast(uint)(cur + 1U);
    atomicStore!(MemoryOrder.rel)(mSlot.aux_u32, odd);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    return odd;
}

/// Commit an atomic multi-slot SHM axis command transaction fenced on `shm.globals[modeSlotIdx].aux_u32`.
void commitShmAxisCommandTx(MechShmLayout* shm, int modeSlotIdx, uint oddToken) nothrow @nogc {
    if (shm is null || modeSlotIdx < 0 || modeSlotIdx >= cast(int)MECH_MAX_GLOBALS || oddToken == 0U) return;
    ShmVarSlot* mSlot = &shm.globals[modeSlotIdx];
    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(mSlot.aux_u32, cast(uint)(oddToken + 1U));
    releaseTinySpinLock(&g_shm_axis_tx_locks[cast(size_t)modeSlotIdx & 63U]);
}

uint readShmAxisCommandTxGen(const(MechShmLayout)* shm, int modeSlotIdx) nothrow @nogc {
    if (shm is null || modeSlotIdx < 0 || modeSlotIdx >= cast(int)MECH_MAX_GLOBALS) return 0U;
    return atomicLoad!(MemoryOrder.acq)(shm.globals[modeSlotIdx].aux_u32);
}
