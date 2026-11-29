module runtime.rt_sync;

import core.atomic : atomicLoad, atomicStore, atomicOp, cas, MemoryOrder;
import core.stdc.errno : EINTR;
import core.sys.posix.pthread : pthread_mutex_t, pthread_mutexattr_t,
    pthread_mutexattr_init, pthread_mutexattr_destroy, pthread_mutexattr_settype,
    pthread_mutex_init, pthread_mutex_destroy, pthread_mutex_lock,
    pthread_mutex_trylock, pthread_mutex_unlock, PTHREAD_MUTEX_RECURSIVE;
import core.sys.posix.sched : sched_yield;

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
