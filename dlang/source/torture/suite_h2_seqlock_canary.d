module torture.suite_h2_seqlock_canary;

import core.atomic : atomicLoad, atomicStore, atomicOp, pause, MemoryOrder;
import core.stdc.math : fabs;
import core.stdc.stdio : snprintf;
import core.stdc.string : memset;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT, O_TRUNC;
import core.sys.posix.pthread : pthread_t, pthread_create, pthread_join;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : fchmod;
import core.sys.posix.time : timespec, nanosleep;
import core.sys.posix.unistd : close, ftruncate, getpid, unlink;
import core.volatile : volatileStore;
import std.conv : octal;

import shm_layout;
import shm_gvl;
import runtime.rt_sync : AxisCmdSnapshot, commitAxisCmdTransaction, readAxisCmdTransaction, resetAxisCmdTransactionsForTest;
import runtime.axis_supervisor : AxisMode;

enum ulong CANARY_PAT_A_U64 = 0xAAAA_AAAA_AAAA_AAAAUL;
enum ulong CANARY_PAT_B_U64 = 0x5555_5555_5555_5555UL;
enum uint  CANARY_GEN_A_U32 = 0xAAAA_AAAAU;
enum uint  CANARY_GEN_B_U32 = 0x5555_5555U;
enum double CANARY_NUM_A    =  170170.5;
enum double CANARY_NUM_B    = -85085.25;

struct H2CanarySeqlockMetrics {
    bool   passed;
    ulong  writerCycles;
    ulong  readerSnapshots;
    ulong  tornSlotReads;
    ulong  tornAxisReads;
    ulong  corruptSchemaGen;
    uint   writerDeadlocks;
    double elapsedMs = 0.0;
}

private struct CanarySharedCtx {
    MechShmLayout* shm             = null;
    uint           targetCycles    = 200_000U;
    shared ulong   completedCycles = 0UL;
    shared uint    writerFinished  = 0U;
    shared uint    abortDeadlock   = 0U;
    shared ulong   readerSnapshots = 0UL;
    shared ulong   tornSlotReads   = 0UL;
    shared ulong   tornAxisReads   = 0UL;
    shared ulong   corruptGenReads = 0UL;
}

private extern(C) void* canaryWriterEntry(void* raw) nothrow @nogc {
    auto ctx = cast(CanarySharedCtx*)raw;
    auto shm = ctx.shm;
    if (shm is null) return null;

    ShmVarSlot* slot = &shm.globals[0];
    AxisCmdSnapshot cmd;

    for (uint c = 0U; c < ctx.targetCycles; ++c) {
        if (atomicLoad!(MemoryOrder.acq)(ctx.abortDeadlock) != 0U) break;
        const bool isA = ((c & 1U) == 0U);
        const ulong pat64 = isA ? CANARY_PAT_A_U64 : CANARY_PAT_B_U64;
        const uint  gen32 = isA ? CANARY_GEN_A_U32 : CANARY_GEN_B_U32;
        const double numV = isA ? CANARY_NUM_A     : CANARY_NUM_B;
        const char   ch   = isA ? cast(char)0xAA   : cast(char)0x55;

        // 1. Multi-word GVL ShmVarSlot seqlock update
        shmBeginSlotWrite(slot);
        shmVolatileStoreLong(&slot.int_val, cast(long)pat64);
        shmVolatileStoreDouble(&slot.num_val, numV);
        for (size_t k = 0; k < 32; ++k) {
            volatileStore(cast(ubyte*)&slot.str_val[k], cast(ubyte)ch);
        }
        volatileStore(cast(ubyte*)&slot.str_val[32], cast(ubyte)0);
        volatileStore(&slot.updated_ns, pat64);
        volatileStore(&slot.quality, GVL_QUALITY_GOOD);
        shmEndSlotWrite(slot);

        // 2. Multi-word AxisCmdSnapshot transactional commit
        cmd = AxisCmdSnapshot.init;
        if (isA) {
            cmd.op_mode     = AxisMode.PositionChase;
            cmd.target_pos  = CANARY_NUM_A;
            cmd.target_vel  = CANARY_NUM_A * 0.5;
            cmd.profile_vel = CANARY_NUM_A * 0.25;
            cmd.accel       = 170.0;
            cmd.decel       = 170.0;
            cmd.enable      = 1;
            cmd.move_abs    = 1;
            cmd.jog_rev     = 0;
        } else {
            cmd.op_mode     = AxisMode.VelocityChase;
            cmd.target_pos  = CANARY_NUM_B;
            cmd.target_vel  = CANARY_NUM_B * 0.5;
            cmd.profile_vel = -CANARY_NUM_B * 0.25;
            cmd.accel       = 85.0;
            cmd.decel       = 85.0;
            cmd.enable      = 0;
            cmd.move_abs    = 0;
            cmd.jog_rev     = 1;
        }
        commitAxisCmdTransaction("CANARY_AXIS", cmd, pat64);

        // 3. Atomic header schema_gen flip between 0xAAAAAAAA and 0x55555555
        atomicStore!(MemoryOrder.rel)(shm.header.schema_gen, gen32);

        atomicStore!(MemoryOrder.rel)(ctx.completedCycles, cast(ulong)(c + 1U));
    }

    atomicStore!(MemoryOrder.rel)(ctx.writerFinished, 1U);
    return null;
}
static assert(__traits(compiles, () nothrow @nogc { canaryWriterEntry(null); }));

private extern(C) void* canaryReaderEntry(void* raw) nothrow @nogc {
    auto ctx = cast(CanarySharedCtx*)raw;
    auto shm = ctx.shm;
    if (shm is null) return null;

    const(ShmVarSlot)* slot = &shm.globals[0];
    double nv = 0.0;
    long   iv = 0;
    char[240] sv = 0;
    AxisCmdSnapshot axSnap;

    while (atomicLoad!(MemoryOrder.acq)(ctx.writerFinished) == 0U &&
           atomicLoad!(MemoryOrder.acq)(ctx.abortDeadlock) == 0U) {
        // 1. Validate schema_gen observation
        const uint gObs = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
        if (gObs != CANARY_GEN_A_U32 && gObs != CANARY_GEN_B_U32) {
            atomicOp!"+="(ctx.corruptGenReads, 1UL);
        }

        // 2. Validate multi-word ShmVarSlot snapshot (int_val + num_val + 32-byte str_val)
        const ShmReadStatus st = shmReadSlotSnapshotEx(slot, nv, iv, sv);
        if (st == ShmReadStatus.ok) {
            atomicOp!"+="(ctx.readerSnapshots, 1UL);
            const ulong uiv = cast(ulong)iv;
            if (uiv == CANARY_PAT_A_U64) {
                bool ok = (fabs(nv - CANARY_NUM_A) < 1e-9) && (cast(ubyte)sv[32] == 0U);
                for (size_t k = 0; k < 32 && ok; ++k) {
                    if (cast(ubyte)sv[k] != 0xAAU) ok = false;
                }
                if (!ok) atomicOp!"+="(ctx.tornSlotReads, 1UL);
            } else if (uiv == CANARY_PAT_B_U64) {
                bool ok = (fabs(nv - CANARY_NUM_B) < 1e-9) && (cast(ubyte)sv[32] == 0U);
                for (size_t k = 0; k < 32 && ok; ++k) {
                    if (cast(ubyte)sv[k] != 0x55U) ok = false;
                }
                if (!ok) atomicOp!"+="(ctx.tornSlotReads, 1UL);
            } else {
                atomicOp!"+="(ctx.tornSlotReads, 1UL);
            }
        }

        // 3. Validate multi-word AxisCmdSnapshot transaction
        if (readAxisCmdTransaction("CANARY_AXIS", axSnap)) {
            if (axSnap.op_mode == AxisMode.PositionChase) {
                if (fabs(axSnap.target_pos - CANARY_NUM_A) > 1e-9 ||
                    fabs(axSnap.target_vel - (CANARY_NUM_A * 0.5)) > 1e-9 ||
                    fabs(axSnap.profile_vel - (CANARY_NUM_A * 0.25)) > 1e-9 ||
                    fabs(axSnap.accel - 170.0) > 1e-9 ||
                    axSnap.enable != 1 || axSnap.move_abs != 1 || axSnap.jog_rev != 0) {
                    atomicOp!"+="(ctx.tornAxisReads, 1UL);
                }
            } else if (axSnap.op_mode == AxisMode.VelocityChase) {
                if (fabs(axSnap.target_pos - CANARY_NUM_B) > 1e-9 ||
                    fabs(axSnap.target_vel - (CANARY_NUM_B * 0.5)) > 1e-9 ||
                    fabs(axSnap.profile_vel - (-CANARY_NUM_B * 0.25)) > 1e-9 ||
                    fabs(axSnap.accel - 85.0) > 1e-9 ||
                    axSnap.enable != 0 || axSnap.move_abs != 0 || axSnap.jog_rev != 1) {
                    atomicOp!"+="(ctx.tornAxisReads, 1UL);
                }
            } else {
                atomicOp!"+="(ctx.tornAxisReads, 1UL);
            }
        }
    }
    return null;
}
static assert(__traits(compiles, () nothrow @nogc { canaryReaderEntry(null); }));

H2CanarySeqlockMetrics runHostileSuiteH2CanarySeqlock(uint targetCycles = 200_000U) {
    H2CanarySeqlockMetrics m;
    const ulong t0Ns = monotonicNs();

    char[96] shmPathZ = 0;
    snprintf(shmPathZ.ptr, shmPathZ.length, "/dev/shm/mech_torture_%u_h2", cast(uint)getpid());

    int fd = open(shmPathZ.ptr, O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (fd < 0) return m;
    fchmod(fd, octal!600);
    if (ftruncate(fd, MECH_SHM_TOTAL_BYTES) != 0) {
        close(fd);
        unlink(shmPathZ.ptr);
        return m;
    }
    void* ptr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr is null || ptr is MAP_FAILED) {
        unlink(shmPathZ.ptr);
        return m;
    }
    scope(exit) {
        munmap(ptr, MECH_SHM_TOTAL_BYTES);
        unlink(shmPathZ.ptr);
    }

    resetAxisCmdTransactionsForTest();
    scope(exit) resetAxisCmdTransactionsForTest();

    auto shm = cast(MechShmLayout*)ptr;
    memset(shm, 0, MECH_SHM_TOTAL_BYTES);
    shmStampHeaderMetadata(&shm.header);
    atomicStore!(MemoryOrder.rel)(shm.header.num_globals, 1U);
    atomicStore!(MemoryOrder.rel)(shm.header.schema_gen, CANARY_GEN_A_U32);

    // Seed initial coherent Pattern A before launching readers
    ShmVarSlot* slot = &shm.globals[0];
    shmCopyFixedStr(slot.family, "CANARY");
    shmCopyFixedStr(slot.name,   "MultiWordSlot");
    slot.var_type   = GVL_TYPE_FLOAT;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.int_val    = cast(long)CANARY_PAT_A_U64;
    slot.num_val    = CANARY_NUM_A;
    for (size_t k = 0; k < 32; ++k) slot.str_val[k] = cast(char)0xAA;
    slot.str_val[32] = 0;
    slot.updated_ns = CANARY_PAT_A_U64;

    CanarySharedCtx ctx;
    ctx.shm          = shm;
    ctx.targetCycles = targetCycles;

    pthread_t wTh;
    pthread_t[3] rThs;
    pthread_create(&rThs[0], null, &canaryReaderEntry, &ctx);
    pthread_create(&rThs[1], null, &canaryReaderEntry, &ctx);
    pthread_create(&rThs[2], null, &canaryReaderEntry, &ctx);
    pthread_create(&wTh,     null, &canaryWriterEntry, &ctx);

    // Watchdog monitor: fail deterministically if writer stalls > 500 ms without progress
    ulong lastProg   = 0UL;
    ulong lastProgNs = monotonicNs();
    while (atomicLoad!(MemoryOrder.acq)(ctx.writerFinished) == 0U) {
        timespec sp = timespec(0, 2_000_000L); // 2 ms poll
        nanosleep(&sp, null);
        const ulong cur = atomicLoad!(MemoryOrder.acq)(ctx.completedCycles);
        const ulong now = monotonicNs();
        if (cur != lastProg) {
            lastProg   = cur;
            lastProgNs = now;
        } else if (now > lastProgNs && (now - lastProgNs) > 500_000_000UL) {
            m.writerDeadlocks++;
            atomicStore!(MemoryOrder.rel)(ctx.abortDeadlock, 1U);
            break;
        }
    }

    pthread_join(wTh,     null);
    pthread_join(rThs[0], null);
    pthread_join(rThs[1], null);
    pthread_join(rThs[2], null);

    m.writerCycles     = atomicLoad!(MemoryOrder.acq)(ctx.completedCycles);
    m.readerSnapshots  = atomicLoad!(MemoryOrder.acq)(ctx.readerSnapshots);
    m.tornSlotReads    = atomicLoad!(MemoryOrder.acq)(ctx.tornSlotReads);
    m.tornAxisReads    = atomicLoad!(MemoryOrder.acq)(ctx.tornAxisReads);
    m.corruptSchemaGen = atomicLoad!(MemoryOrder.acq)(ctx.corruptGenReads);
    m.elapsedMs        = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;

    m.passed = (m.writerCycles == targetCycles) &&
               (m.readerSnapshots > 0UL) &&
               (m.tornSlotReads == 0UL) &&
               (m.tornAxisReads == 0UL) &&
               (m.corruptSchemaGen == 0UL) &&
               (m.writerDeadlocks == 0U);
    return m;
}
