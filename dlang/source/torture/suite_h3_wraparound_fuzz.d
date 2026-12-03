module torture.suite_h3_wraparound_fuzz;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.string : memcpy, memset;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT, O_TRUNC;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : fchmod;
import core.sys.posix.unistd : close, ftruncate, getpid, unlink;
import core.volatile : volatileStore;
import std.conv : octal;
import std.file : mkdirRecurse;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.path : buildPath;
import std.string : toStringz;

import shm_layout;
import shm_gvl;
import hal.mechlink_proto;
import runtime.axis_supervisor;
import runtime.equipment_bundles;
import storage.schema_migrate;
import net.http_core : setGlobalValueFromString;

struct H3WrapAndFuzzMetrics {
    bool   passed;
    uint   wrapSteps;
    uint   negativeDeltas;
    uint   falseTimeoutLatches;
    uint   prngInputsTested;
    uint   nanInfLeaks;
    double maxWrapScanUs = 0.0;
    double elapsedMs     = 0.0;
}

private ulong stepSplitMix64(ref ulong state) pure nothrow @nogc @safe {
    state += 0x9E37_79B9_7F4A_7C15UL;
    ulong z = state;
    z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL;
    z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL;
    return z ^ (z >> 31);
}

private double bitsToDouble(ulong bits) pure nothrow @nogc {
    double outVal = 0.0;
    memcpy(&outVal, &bits, double.sizeof);
    return outVal;
}

H3WrapAndFuzzMetrics runHostileSuiteH3WraparoundAndFuzz(string workDir, uint prngCount = 50_000U) {
    H3WrapAndFuzzMetrics m;
    const ulong t0Ns = monotonicNs();

    string subDir  = buildPath(workDir, "suite_h3");
    mkdirRecurse(subDir);
    string dbPath  = buildPath(subDir, "h3_wrap_fuzz.sqlite");
    string shmPath = format("/dev/shm/mech_torture_%u_h3", cast(uint)getpid());

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (shmFd < 0) return m;
    fchmod(shmFd, octal!600);
    if (ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) != 0) {
        close(shmFd);
        unlink(shmPath.toStringz());
        return m;
    }
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    if (shmMapped is null || shmMapped is MAP_FAILED) {
        unlink(shmPath.toStringz());
        return m;
    }

    auto     prevShm     = g_mech_shm;
    bool     prevHeap    = g_shm_is_heap;
    sqlite3* prevDb      = g_db;
    string   prevWorkOvr = g_selftest_work_dir;
    string   prevDataOvr = g_data_dir_override;

    sqlite3* db = null;
    if (sqlite3_open(dbPath.toStringz(), &db) != SQLITE_OK || db is null) {
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
        return m;
    }

    scope(exit) {
        if (db !is null) {
            execSql(db, "DELETE FROM axis_config; DELETE FROM equipment_bundles;");
            hydrateAxisSupervisorFromDb(db, false);
            hydrateEquipmentBundlesFromDb(db, false);
        }
        resetShmGlobals();
        g_data_dir_override = prevDataOvr;
        g_selftest_work_dir = prevWorkOvr;
        g_db                = prevDb;
        g_mech_shm          = prevShm;
        g_shm_is_heap       = prevHeap;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
    }

    auto shm = cast(MechShmLayout*)shmMapped;
    memset(shm, 0, MECH_SHM_TOTAL_BYTES);
    shmStampHeaderMetadata(&shm.header);
    atomicStore!(MemoryOrder.rel)(shm.header.schema_gen, 1U);

    g_mech_shm          = shm;
    g_shm_is_heap       = false;
    g_db                = db;
    g_selftest_work_dir = subDir;
    g_data_dir_override = subDir;
    initWorkspacePaths();
    resetShmGlobals();
    initSchemaOnDb(db);

    // Seed dedicated fuzz GVL slots + cylinder hardware pins
    const int sFuzzFloat = registerOrUpdateGlobal("fuzz_float", "float", "0.0",   0, "", "00:00:00", "0.0",   0, false, true, "DIAG");
    const int sFuzzInt   = registerOrUpdateGlobal("fuzz_int",   "int",   "0",     0, "", "00:00:00", "0",     0, false, true, "DIAG");
    const int sFuzzBool  = registerOrUpdateGlobal("fuzz_bool",  "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DIAG");
    const int sWrapSeq   = registerOrUpdateGlobal("wrap_seq",   "int",   "0",     0, "", "00:00:00", "0",     0, false, true, "DIAG");
    registerOrUpdateGlobal("WRAP_CYL_EXT_DO", "bool", "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    registerOrUpdateGlobal("WRAP_CYL_RET_DO", "bool", "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    registerOrUpdateGlobal("WRAP_CYL_EXT_DI", "bool", "false", 0, "", "00:00:00", "false", 0, false, true, "DI");
    registerOrUpdateGlobal("WRAP_CYL_RET_DI", "bool", "false", 0, "", "00:00:00", "false", 0, false, true, "DI");

    // Seed supervised CIA402 axis (`WRAP_AXIS`) + supervised DOUBLE_SOLENOID cylinder (`WRAP_CYL`, 800 ms timeout)
    AxisConfigRow axRow;
    axRow.name            = "WRAP_AXIS";
    axRow.enabled_cfg     = 1;
    axRow.drive_mode      = "CIA402";
    axRow.bus_id          = "ECAT";
    axRow.motion_axis_idx = 0;
    axRow.units           = "mm";
    axRow.pulses_per_unit = 1000.0;
    axRow.soft_min        = -500.0;
    axRow.soft_max        = 500.0;
    axRow.default_vel     = 25.0;
    axRow.max_vel         = 120.0;
    axRow.default_accel   = 100.0;
    axRow.max_accel       = 500.0;
    axRow.default_decel   = 100.0;
    axRow.max_decel       = 500.0;
    axRow.require_homing  = 0;

    string upErr;
    if (!upsertAxisConfigOnDb(db, axRow, upErr)) return m;
    hydrateAxisSupervisorFromDb(db, false);

    EquipmentBundleRow cylRow;
    cylRow.bundle_name = "WRAP_CYL";
    cylRow.bundle_kind = "CYLINDER";
    cylRow.sub_mode    = "DOUBLE_SOLENOID";
    cylRow.enabled     = 1;
    cylRow.pins_json   = `{"extend_do":"DO.WRAP_CYL_EXT_DO","retract_do":"DO.WRAP_CYL_RET_DO","extended_di":"DI.WRAP_CYL_EXT_DI","retracted_di":"DI.WRAP_CYL_RET_DI"}`;
    cylRow.params_json = `{"stroke_timeout_ms":800,"hold_coil":true,"safe_state":"RELEASE"}`;
    if (!upsertEquipmentBundleOnDb(db, cylRow, upErr)) return m;
    hydrateEquipmentBundlesFromDb(db, false);

    // ========================================================================
    // 1. Monotonic Tick / Microsecond / Nanosecond & ushort Sequence Wraparound
    //    Start at `(max - 100)` and step 500 cycles across integer wraparound!
    // ========================================================================
    const int sBusUp     = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    const int sHb        = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    const int sSlaves    = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
    const int sMotRdy    = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    const int sMotEn     = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
    const int sAxEn      = mech_gvl_find_slot("AXIS.WRAP_AXIS.Enable");
    const int sAxMode    = mech_gvl_find_slot("AXIS.WRAP_AXIS.Mode");
    const int sAxTgtPos  = mech_gvl_find_slot("AXIS.WRAP_AXIS.TargetPos");
    const int sAxTgtVel  = mech_gvl_find_slot("AXIS.WRAP_AXIS.TargetVel");
    const int sAxProfVel = mech_gvl_find_slot("AXIS.WRAP_AXIS.ProfileVel");
    const int sAxNudge   = mech_gvl_find_slot("AXIS.WRAP_AXIS.NudgeDelta");
    const int sAxIsEn    = mech_gvl_find_slot("AXIS.WRAP_AXIS.IsEnabled");
    const int sAxIsFlt   = mech_gvl_find_slot("AXIS.WRAP_AXIS.IsFaulted");
    const int sCylExtCmd = mech_gvl_find_slot("CYL.WRAP_CYL.CmdExtend");
    const int sCylFlt    = mech_gvl_find_slot("CYL.WRAP_CYL.Fault");
    const int sCylStroke = mech_gvl_find_slot("CYL.WRAP_CYL.StrokeMs");

    auto stampHbAt = (long seqVal, ulong tsNs) nothrow @nogc {
        auto sl = &shm.globals[sHb];
        shmBeginSlotWrite(sl);
        shmVolatileStoreDouble(&sl.num_val, cast(double)seqVal);
        shmVolatileStoreLong(&sl.int_val, seqVal);
        volatileStore(&sl.updated_ns, tsNs);
        volatileStore(&sl.quality, GVL_QUALITY_GOOD);
        shmEndSlotWrite(sl);
    };

    // Seed timers 100 steps (`100 ms` = `100,000 us` = `100,000,000 ns`) before `ulong.max`
    // (offset by `500,000 ns` so `nowNs` never lands on `0UL` sentinel).
    const ulong startNs = ulong.max - 100_500_000UL;
    ulong  curNs        = startNs;
    ulong  prevNs       = startNs;
    ulong  curUs        = ulong.max - 100UL;
    ulong  prevUs       = curUs;
    uint   curTick32    = uint.max - 100U;
    uint   prevTick32   = curTick32;
    ushort curFrameSeq  = cast(ushort)(ushort.max - 100U);
    ushort prevFrameSeq = curFrameSeq;

    // Seed seqlock `seq` on `sWrapSeq` at even `(uint.max - 201U)` so 500 writes (+2 per write = +1000) cross `uint.max -> 0`
    atomicStore!(MemoryOrder.rel)(shm.globals[sWrapSeq].seq, (uint.max - 201U) & ~1U);

    mech_gvl_set_bool_slot(sBusUp, 1);
    atomicStore!(MemoryOrder.rel)(shm.globals[sMotRdy].aux_u32, 0x100U);
    atomicStore!(MemoryOrder.rel)(shm.globals[sSlaves].aux_u32, 1U);
    mech_gvl_set_bool_slot(sMotRdy, 1);
    mech_gvl_set_bool_slot(sMotEn,  1);
    stampHbAt(1, curNs);
    mech_gvl_set_bool_slot(sAxEn,   1);
    mech_gvl_set_int_slot(sAxMode,  AxisMode.PositionChase);
    mech_gvl_set_float_slot(sAxTgtPos, 12.5);
    mech_gvl_set_bool_slot(sCylExtCmd, 1);

    axisSupervisorIngress(shm, curNs);
    axisSupervisorEgress(shm, curNs);
    bundleSupervisorIngress(shm, curNs);
    bundleSupervisorEgress(shm, curNs);

    ubyte[MECHLINK_MAX_UDP_BYTES]  rawFrame   = 0;
    ubyte[MECHLINK_MAX_COBS_BYTES] cobsFrame  = 0;
    ubyte[MECHLINK_MAX_UDP_BYTES]  decScratch = 0;
    ubyte[8]                       plBytes    = [0x11, 0x22, 0x00, 0x44, 0x55, 0x00, 0x77, 0x88];
    bool cobsSeqAllValid = true;

    const uint totalWrapSteps = 500U;
    for (uint step = 1U; step <= totalWrapSteps; ++step) {
        const ulong stepT0 = monotonicNs();

        // Advance all wraparound counters by 1 cycle (`1 ms` / `1 us` / `1 tick` / `1 frame`)
        curNs       += 1_000_000UL;
        curUs       += 1UL;
        curTick32   += 1U;
        curFrameSeq  = cast(ushort)(curFrameSeq + 1U);

        // Verify unsigned wrap-safe elapsed deltas (`0` negative deltas across wraparound!)
        const ulong dNs  = supElapsedNsWrapSafe(curNs, prevNs);
        const ulong dEb  = ebElapsedNsWrapSafe(curNs, prevNs);
        const ulong dCum = ebElapsedNsWrapSafe(curNs, startNs);
        const ulong dUs  = curUs - prevUs;
        const uint  dT32 = curTick32 - prevTick32;
        const ushort dSq = cast(ushort)(curFrameSeq - prevFrameSeq);

        if (dNs != 1_000_000UL || dEb != 1_000_000UL ||
            dCum != cast(ulong)step * 1_000_000UL ||
            dUs != 1UL || dT32 != 1U || dSq != 1U) {
            m.negativeDeltas++;
        }

        // Exercise seqlock write/read across `uint.max -> 0`
        {
            auto wSlot = &shm.globals[sWrapSeq];
            shmBeginSlotWrite(wSlot);
            shmVolatileStoreLong(&wSlot.int_val, cast(long)step);
            shmVolatileStoreDouble(&wSlot.num_val, cast(double)step);
            volatileStore(&wSlot.updated_ns, curNs);
            volatileStore(&wSlot.quality, GVL_QUALITY_GOOD);
            shmEndSlotWrite(wSlot);

            long rdIv = -1;
            const ShmReadStatus rst = shmReadSlotIntEx(wSlot, rdIv);
            const uint obsSeq = atomicLoad!(MemoryOrder.acq)(wSlot.seq);
            if (rst != ShmReadStatus.ok || rdIv != cast(long)step || (obsSeq & 1U) != 0U) {
                m.falseTimeoutLatches++;
            }
        }

        // Exercise MechLink COBS + CRC-16 frame sequence across `65535 -> 0`
        {
            const size_t rLen = mlBuildFrame(rawFrame[], ML_OP_CYCLE_IN, curFrameSeq, curUs, plBytes.ptr, plBytes.length);
            const size_t cLen = rLen > 0 ? mlCobsEncodeWithDelim(rawFrame[0 .. rLen], cobsFrame[]) : 0;
            MlHeader hdr;
            const(ubyte)[] decPl;
            if (cLen == 0 || !mlValidateCobsFrame(cobsFrame[0 .. cLen], decScratch[], hdr, decPl) ||
                hdr.flags != curFrameSeq || hdr.uid64 != curUs) {
                cobsSeqAllValid = false;
            }
        }

        // Refresh fieldbus heartbeat every 20 ms (`<= 250 ms` deadman lease) across `ulong.max -> 0`
        if ((step % 20U) == 0U || (curNs < prevNs)) {
            stampHbAt(cast(long)(step + 1U), curNs);
        }

        axisSupervisorIngress(shm, curNs);
        axisSupervisorEgress(shm, curNs);
        bundleSupervisorIngress(shm, curNs);
        bundleSupervisorEgress(shm, curNs);

        const long strokeMs = mech_gvl_get_int_slot(sCylStroke);
        if (strokeMs < 0L || strokeMs > 600L) {
            m.negativeDeltas++;
        }
        if (mech_gvl_get_bool_slot(sAxIsFlt) != 0 ||
            mech_gvl_get_bool_slot(sAxIsEn) != 1 ||
            mech_gvl_get_bool_slot(sCylFlt) != 0) {
            m.falseTimeoutLatches++;
        }

        prevNs       = curNs;
        prevUs       = curUs;
        prevTick32   = curTick32;
        prevFrameSeq = curFrameSeq;
        m.wrapSteps++;

        const double stepUs = cast(double)(monotonicNs() - stepT0) / 1_000.0;
        if (stepUs > m.maxWrapScanUs) m.maxWrapScanUs = stepUs;
    }

    // ========================================================================
    // 2. 50,000 Seeded PRNG Edge-Case Numeric & Parameter Fuzzing
    //    (`int.min`, `int.max`, `NaN`, `+-Inf`, subnormals, extreme bounds)
    // ========================================================================
    static immutable double[20] EDGE_DOUBLES = [
        0.0,
        -0.0,
        double.nan,
        -double.nan,
        double.infinity,
        -double.infinity,
        double.max,
        -double.max,
        double.min_normal,
        -double.min_normal,
        double.min_normal * 1.0e-6,   // positive subnormal
        -double.min_normal * 1.0e-6,  // negative subnormal
        cast(double)int.min,
        cast(double)int.max,
        cast(double)long.min,
        cast(double)long.max,
        1.0e-300,
        1.0e+300,
        -1.0e+300,
        999_999_999_999.875
    ];
    static immutable long[8] EDGE_LONGS = [
        0L, -1L, 1L, cast(long)int.min, cast(long)int.max, long.min, long.max, long.max - 1L
    ];
    static immutable string[10] EDGE_STRINGS = [
        "NaN", "-NaN", "Infinity", "-Infinity", "inf", "1e9999", "-1e9999",
        "999999999999999999999999999999999", "-999999999999999999999999999999999", "99:88:77"
    ];

    // Disarm WRAP_AXIS before fuzzing command channels so supervisor exercises safe clamping without bus-fault noise
    mech_gvl_set_bool_slot(sAxEn, 0);
    axisSupervisorIngress(shm, curNs + 1_000_000UL);
    axisSupervisorEgress(shm, curNs + 1_000_000UL);

    ulong rng = 0xC0FF_EE19_1F00_DBA5UL;
    bool calcGateConsistent = true;
    for (uint i = 0U; i < prngCount; ++i) {
        const ulong r1 = stepSplitMix64(rng);
        const ulong r2 = stepSplitMix64(rng);
        const double dVal = ((i & 3U) != 0U)
            ? EDGE_DOUBLES[cast(size_t)(r1 % EDGE_DOUBLES.length)]
            : bitsToDouble(r2);
        const long lVal = ((i & 1U) == 0U)
            ? EDGE_LONGS[cast(size_t)((r1 >> 8) % EDGE_LONGS.length)]
            : cast(long)r2;

        // 2a. GVL C-ABI float/int/bool setters
        mech_gvl_set_float_slot(sFuzzFloat, dVal);
        mech_gvl_set_int_slot(sFuzzInt,     lVal);
        mech_gvl_set_bool_slot(sFuzzBool,   cast(int)(lVal & 0xFFFF_FFFFL));

        if (!isFinite(shm.globals[sFuzzFloat].num_val) ||
            !isFinite(shm.globals[sFuzzInt].num_val)   ||
            !isFinite(shm.globals[sFuzzBool].num_val)) {
            m.nanInfLeaks++;
        }

        // 2b. Mechanical ratio / unit calculator (`drive_steps_per_rev * (num / den) / lead`)
        const double stepsRev = EDGE_DOUBLES[cast(size_t)((r1 >> 16) % EDGE_DOUBLES.length)];
        const double gearNum  = dVal;
        const double gearDen  = EDGE_DOUBLES[cast(size_t)((r2 >> 11) % EDGE_DOUBLES.length)];
        const double leadRev  = ((i & 7U) == 0U) ? 0.0 : bitsToDouble(r1 ^ r2);
        double outPpu = 0.0;
        string calcErr;
        const bool calcOk = computeMechanicalPulsesPerUnit(stepsRev, gearNum, gearDen, leadRev, outPpu, calcErr);
        if (calcOk && (!isFinite(outPpu) || outPpu <= 0.0)) {
            calcGateConsistent = false;
            m.nanInfLeaks++;
        }

        // 2c. String -> GVL & parameter/axis-supervisor scaling fuzzing every 32 iterations
        if ((i & 31U) == 0U) {
            string sPay = EDGE_STRINGS[cast(size_t)(r1 % EDGE_STRINGS.length)];
            setGlobalValueFromString("DIAG.fuzz_float", sPay);
            setGlobalValueFromString("DIAG.fuzz_int",   sPay);
            cast(void)normalizeTimeStr(sPay);

            mech_gvl_set_float_slot(sAxTgtPos,  dVal);
            mech_gvl_set_float_slot(sAxTgtVel,  gearDen);
            mech_gvl_set_float_slot(sAxProfVel, stepsRev);
            mech_gvl_set_float_slot(sAxNudge,   leadRev);

            curNs += 1_000_000UL;
            stampHbAt(cast(long)(1_000U + i), curNs);
            axisSupervisorIngress(shm, curNs);
            axisSupervisorEgress(shm, curNs);

            if (!isFinite(shm.globals[sFuzzFloat].num_val) ||
                !isFinite(shm.globals[sAxTgtPos].num_val)  ||
                !isFinite(shm.globals[sAxTgtVel].num_val)  ||
                !isFinite(shm.globals[sAxProfVel].num_val)) {
                m.nanInfLeaks++;
            }
        }

        // 2d. JSON AxisConfig parser boundary fuzzing every 500 iterations
        if ((i % 500U) == 0U) {
            JSONValue aj = parseJSON("{}");
            aj["name"]            = JSONValue("FUZZ_AX");
            aj["pulses_per_unit"] = JSONValue(isFinite(dVal) ? dVal : 0.0);
            aj["soft_min"]        = JSONValue(isFinite(stepsRev) ? stepsRev : 0.0);
            aj["soft_max"]        = JSONValue(isFinite(gearDen) ? gearDen : 0.0);
            aj["follow_ratio_den"]= JSONValue(0.0);
            auto parsedRow = parseAxisConfigFromJson(aj);
            if (!isFinite(parsedRow.pulses_per_unit) || !isFinite(parsedRow.follow_ratio_den)) {
                m.nanInfLeaks++;
            }
        }

        m.prngInputsTested++;
    }

    // Final full-table SHM slot sweep: verify ZERO NaN/Inf values exist anywhere in `shm.globals`
    const uint nGlob = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    for (uint s = 0U; s < nGlob && s < MECH_MAX_GLOBALS; ++s) {
        if (!isFinite(shm.globals[s].num_val)) {
            m.nanInfLeaks++;
        }
    }

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed = (m.wrapSteps == totalWrapSteps) &&
               (m.negativeDeltas == 0U) &&
               (m.falseTimeoutLatches == 0U) &&
               cobsSeqAllValid &&
               calcGateConsistent &&
               (m.prngInputsTested == prngCount) &&
               (m.nanInfLeaks == 0U);
    return m;
}
