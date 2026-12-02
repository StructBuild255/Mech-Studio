module torture.suite_h4_chaos_sensors;

import etc.c.sqlite3;
import core.atomic : atomicStore, MemoryOrder;
import core.stdc.math : fabs;
import core.stdc.string : memset;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT, O_TRUNC;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : fchmod;
import core.sys.posix.unistd : close, ftruncate, getpid, unlink;
import core.volatile : volatileStore;
import std.conv : octal;
import std.file : mkdirRecurse;
import std.format : format;
import std.path : buildPath;
import std.string : toStringz;

import shm_layout;
import shm_gvl;
import hal.hal_core : safeZeroOutputs;
import runtime.axis_supervisor;
import runtime.equipment_bundles;
import storage.schema_migrate;

struct H4SensorChaosMetrics {
    bool   passed;
    uint   bounceScans;
    uint   coilChatterPulses;
    bool   dualReedLatchedSafe;
    bool   strokeTimeoutLatchedSafe;
    uint   zombieAutoResumes;
    double maxChaosScanUs = 0.0;
    double elapsedMs      = 0.0;
}

H4SensorChaosMetrics runHostileSuiteH4SensorChatterAndZombie(string workDir) {
    H4SensorChaosMetrics m;
    const ulong t0Ns = monotonicNs();

    string subDir  = buildPath(workDir, "suite_h4");
    mkdirRecurse(subDir);
    string dbPath  = buildPath(subDir, "h4_chaos.sqlite");
    string shmPath = format("/dev/shm/mech_torture_%u_h4", cast(uint)getpid());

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

    // Seed physical I/O tags for `VALVE_2COIL` axis + `DOUBLE_SOLENOID` cylinder bundle
    const int sValveFb  = registerOrUpdateGlobal("VALVE_POS", "float", "10.0",  0, "", "00:00:00", "10.0",  0, false, true, "AI");
    const int sValveExt = registerOrUpdateGlobal("VALVE_EXT", "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    const int sValveRet = registerOrUpdateGlobal("VALVE_RET", "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    const int sLimPos   = registerOrUpdateGlobal("LIM_POS",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DI");
    const int sLimNeg   = registerOrUpdateGlobal("LIM_NEG",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DI");
    const int sHomeSw   = registerOrUpdateGlobal("HOME_SW",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DI");

    const int sCylExtDo = registerOrUpdateGlobal("CYL_EXT",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    const int sCylRetDo = registerOrUpdateGlobal("CYL_RET",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DO");
    const int sCylExtDi = registerOrUpdateGlobal("CYL_EXT",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DI");
    const int sCylRetDi = registerOrUpdateGlobal("CYL_RET",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, true, "DI");

    // Configure 1) `CLAMP_VALVE` (`VALVE_2COIL`) and 2) `SAW_FEED` (`CIA402` on `ECAT` axis `0`)
    string upErr;
    {
        AxisConfigRow vRow;
        vRow.name             = "CLAMP_VALVE";
        vRow.enabled_cfg      = 1;
        vRow.drive_mode       = "VALVE_2COIL";
        vRow.units            = "mm";
        vRow.soft_min         = 0.0;
        vRow.soft_max         = 200.0;
        vRow.default_vel      = 15.0;
        vRow.max_vel          = 50.0;
        vRow.pos_feedback_tag = "AI.VALVE_POS";
        vRow.extend_out_tag   = "DO.VALVE_EXT";
        vRow.retract_out_tag  = "DO.VALVE_RET";
        vRow.pin_lim_pos_tag  = "DI.LIM_POS";
        vRow.pin_lim_neg_tag  = "DI.LIM_NEG";
        vRow.pin_home_tag     = "DI.HOME_SW";
        vRow.stall_timeout_ms = 2000;
        if (!upsertAxisConfigOnDb(db, vRow, upErr)) return m;

        AxisConfigRow cRow;
        cRow.name            = "SAW_FEED";
        cRow.enabled_cfg     = 1;
        cRow.drive_mode      = "CIA402";
        cRow.bus_id          = "ECAT";
        cRow.motion_axis_idx = 0;
        cRow.units           = "mm";
        cRow.pulses_per_unit = 1000.0;
        cRow.soft_min        = 0.0;
        cRow.soft_max        = 500.0;
        cRow.default_vel     = 25.0;
        cRow.max_vel         = 100.0;
        cRow.default_accel   = 100.0;
        cRow.max_accel       = 500.0;
        cRow.default_decel   = 100.0;
        cRow.max_decel       = 500.0;
        if (!upsertAxisConfigOnDb(db, cRow, upErr)) return m;

        hydrateAxisSupervisorFromDb(db, false);
    }

    // Configure `VISE_CYL` (`DOUBLE_SOLENOID` with 35 ms stroke timeout & `RELEASE` safe state)
    {
        EquipmentBundleRow bRow;
        bRow.bundle_name = "VISE_CYL";
        bRow.bundle_kind = "CYLINDER";
        bRow.sub_mode    = "DOUBLE_SOLENOID";
        bRow.enabled     = 1;
        bRow.pins_json   = `{"extend_do":"DO.CYL_EXT","retract_do":"DO.CYL_RET","extended_di":"DI.CYL_EXT","retracted_di":"DI.CYL_RET"}`;
        bRow.params_json = `{"stroke_timeout_ms":35,"hold_coil":true,"safe_state":"RELEASE"}`;
        if (!upsertEquipmentBundleOnDb(db, bRow, upErr)) return m;
        hydrateEquipmentBundlesFromDb(db, false);
    }

    const int sBusUp      = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    const int sHb         = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    const int sSlaves     = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
    const int sMotRdy     = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    const int sMotEn      = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
    const int sMotCmdEn   = mech_gvl_find_slot("MOTION.AXIS0.Enable");

    ulong simNs = 10_000_000_000UL; // Start virtual clock at +10.000 s
    auto stepOneVirtualScan = () {
        const ulong s0 = monotonicNs();
        simNs += 1_000_000UL; // +1 ms (1 kHz)
        // Mock CiA 402 slave statusword: Operation Enabled (`sMotEn`) follows `BusUp && sMotCmdEn`
        const int busUpNow = mech_gvl_get_bool_slot(sBusUp);
        const int cmdEnNow = mech_gvl_get_bool_slot(sMotCmdEn);
        mech_gvl_set_bool_slot(sMotEn, (busUpNow != 0 && cmdEnNow != 0) ? 1 : 0);

        axisSupervisorIngress(shm, simNs);
        bundleSupervisorIngress(shm, simNs);
        axisSupervisorEgress(shm, simNs);
        bundleSupervisorEgress(shm, simNs);

        const int cmdEnPost = mech_gvl_get_bool_slot(sMotCmdEn);
        mech_gvl_set_bool_slot(sMotEn, (busUpNow != 0 && cmdEnPost != 0) ? 1 : 0);

        const double us = cast(double)(monotonicNs() - s0) / 1_000.0;
        if (us > m.maxChaosScanUs) m.maxChaosScanUs = us;
    };

    auto touchHb = (long seqVal, ulong tsNs) nothrow @nogc {
        auto sl = &shm.globals[sHb];
        shmBeginSlotWrite(sl);
        shmVolatileStoreDouble(&sl.num_val, cast(double)seqVal);
        shmVolatileStoreLong(&sl.int_val, seqVal);
        volatileStore(&sl.updated_ns, tsNs);
        volatileStore(&sl.quality, GVL_QUALITY_GOOD);
        shmEndSlotWrite(sl);
    };

    mech_gvl_set_bool_slot(sBusUp, 1);
    atomicStore!(MemoryOrder.rel)(shm.globals[sMotRdy].aux_u32, 0x100U);
    atomicStore!(MemoryOrder.rel)(shm.globals[sSlaves].aux_u32, 1U);
    mech_gvl_set_bool_slot(sMotRdy, 1);
    mech_gvl_set_bool_slot(sMotEn,  1);
    touchHb(1, simNs);

    // ========================================================================
    // Part A1: 500 Hz Contact Bounce for 50 Virtual 1 kHz Scans on Limit/Home
    // ========================================================================
    const int sVEn      = mech_gvl_find_slot("AXIS.CLAMP_VALVE.Enable");
    const int sVJogFwd  = mech_gvl_find_slot("AXIS.CLAMP_VALVE.JogFwd");
    const int sVIsFlt   = mech_gvl_find_slot("AXIS.CLAMP_VALVE.IsFaulted");
    const int sVFltCode = mech_gvl_find_slot("AXIS.CLAMP_VALVE.FaultCode");
    const int sVHomeOut = mech_gvl_find_slot("AXIS.CLAMP_VALVE.HomeSwitch");

    mech_gvl_set_float_slot(sValveFb, 10.0);
    mech_gvl_set_bool_slot(sVEn, 0);
    stepOneVirtualScan();
    mech_gvl_set_bool_slot(sVEn,     1); // Rising 0 -> 1 arming edge
    mech_gvl_set_bool_slot(sVJogFwd, 1);
    stepOneVirtualScan();
    const bool preBounceCoilActive = (mech_gvl_get_bool_slot(sValveExt) == 1) &&
                                     (mech_gvl_get_bool_slot(sValveRet) == 0);

    bool bounceFirstScanDroppedSafe = false;
    bool homeNeverChatteredOn500Hz  = true;
    int  prevExtCoil                = 0;
    int  prevRetCoil                = 0;
    int  prevHomeFiltered           = 0;
    uint homeFilteredEdges          = 0U;

    for (uint sc = 0U; sc < 50U; ++sc) {
        // 500 Hz square wave at 1 kHz scan rate: 1, 0, 1, 0, ... every 1 ms
        const int bounceBit = ((sc & 1U) == 0U) ? 1 : 0;
        mech_gvl_set_bool_slot(sLimPos, bounceBit);
        mech_gvl_set_bool_slot(sHomeSw, bounceBit);
        // Even if an attacker or stuck HMI tries to re-assert JogFwd on low phases, holdoff + chatter latch must block coil chatter!
        if ((sc & 1U) == 1U) mech_gvl_set_bool_slot(sVJogFwd, 1);
        touchHb(cast(long)(10 + sc), simNs);

        stepOneVirtualScan();
        m.bounceScans++;

        const int curExt  = mech_gvl_get_bool_slot(sValveExt);
        const int curRet  = mech_gvl_get_bool_slot(sValveRet);
        const int curHome = mech_gvl_get_bool_slot(sVHomeOut);
        if (sc == 0U) {
            bounceFirstScanDroppedSafe = (curExt == 0 && curRet == 0);
        } else {
            if (curExt == 1 && prevExtCoil == 0) m.coilChatterPulses++;
            if (curRet == 1 && prevRetCoil == 0) m.coilChatterPulses++;
        }
        if (curExt != 0 || curRet != 0) {
            m.coilChatterPulses++;
        }
        if (curHome != prevHomeFiltered) {
            homeFilteredEdges++;
        }
        prevExtCoil      = curExt;
        prevRetCoil      = curRet;
        prevHomeFiltered = curHome;
    }
    // Fast-attack + 4-scan holdoff keeps HomeSwitch steady at 1 (1 initial edge, 0 chatter oscillations across 50 bounce scans!)
    homeNeverChatteredOn500Hz = (homeFilteredEdges <= 1U);

    const bool chatterLatchedOk = preBounceCoilActive &&
                                  bounceFirstScanDroppedSafe &&
                                  homeNeverChatteredOn500Hz &&
                                  (m.coilChatterPulses == 0U) &&
                                  (mech_gvl_get_bool_slot(sVIsFlt) == 1) &&
                                  (mech_gvl_get_int_slot(sVFltCode) == AXIS_FAULT_SENSOR_CHATTER);

    // Return limit/home switches to calm 0 for Part A2 & B
    mech_gvl_set_bool_slot(sLimPos, 0);
    mech_gvl_set_bool_slot(sLimNeg, 0);
    mech_gvl_set_bool_slot(sHomeSw, 0);

    // ========================================================================
    // Part A2: Cylinder Simultaneous `1/1` Reed Conflict & Stuck `0/0` Timeout
    // ========================================================================
    const int sCylCmdExt = mech_gvl_find_slot("CYL.VISE_CYL.CmdExtend");
    const int sCylFr     = mech_gvl_find_slot("CYL.VISE_CYL.FaultReset");
    const int sCylFlt    = mech_gvl_find_slot("CYL.VISE_CYL.Fault");
    const int sCylFltCd  = mech_gvl_find_slot("CYL.VISE_CYL.FaultCode");

    mech_gvl_set_bool_slot(sCylExtDi,  0);
    mech_gvl_set_bool_slot(sCylRetDi,  0);
    mech_gvl_set_bool_slot(sCylCmdExt, 1);
    touchHb(100, simNs);
    stepOneVirtualScan();
    const bool cylEnergizedBeforeFault = (mech_gvl_get_bool_slot(sCylExtDo) == 1) &&
                                         (mech_gvl_get_bool_slot(sCylRetDo) == 0);

    // Inject impossible `Extended=1 + Retracted=1` reed pair
    mech_gvl_set_bool_slot(sCylExtDi, 1);
    mech_gvl_set_bool_slot(sCylRetDi, 1);
    touchHb(101, simNs);
    stepOneVirtualScan();

    m.dualReedLatchedSafe = cylEnergizedBeforeFault &&
                            (mech_gvl_get_bool_slot(sCylExtDo) == 0) &&
                            (mech_gvl_get_bool_slot(sCylRetDo) == 0) &&
                            (mech_gvl_get_bool_slot(sCylCmdExt) == 0) &&
                            (mech_gvl_get_bool_slot(sCylFlt) == 1) &&
                            (mech_gvl_get_int_slot(sCylFltCd) == CYL_FAULT_DUAL_SENSOR);

    // Clear reed conflict (`0/0`), issue explicit `FaultReset` rising edge, then command Extend with stuck `0/0` reeds (> 35 ms)
    mech_gvl_set_bool_slot(sCylExtDi, 0);
    mech_gvl_set_bool_slot(sCylRetDi, 0);
    mech_gvl_set_bool_slot(sCylFr,    0);
    touchHb(102, simNs);
    stepOneVirtualScan();
    mech_gvl_set_bool_slot(sCylFr,    1);
    touchHb(103, simNs);
    stepOneVirtualScan();

    mech_gvl_set_bool_slot(sCylCmdExt, 1);
    for (uint k = 0U; k < 45U; ++k) {
        touchHb(cast(long)(110 + k), simNs);
        stepOneVirtualScan();
    }

    m.strokeTimeoutLatchedSafe = (mech_gvl_get_bool_slot(sCylExtDo) == 0) &&
                                 (mech_gvl_get_bool_slot(sCylRetDo) == 0) &&
                                 (mech_gvl_get_bool_slot(sCylCmdExt) == 0) &&
                                 (mech_gvl_get_bool_slot(sCylFlt) == 1) &&
                                 (mech_gvl_get_int_slot(sCylFltCd) == CYL_FAULT_EXTEND_TIMEOUT);

    // ========================================================================
    // Part B: 300 ms Deadman Blackout (> 250 ms Lease) & Abrupt "Zombie Reconnect"
    // ========================================================================
    const int sSawEn    = mech_gvl_find_slot("AXIS.SAW_FEED.Enable");
    const int sSawFr    = mech_gvl_find_slot("AXIS.SAW_FEED.FaultReset");
    const int sSawMode  = mech_gvl_find_slot("AXIS.SAW_FEED.Mode");
    const int sSawTgt   = mech_gvl_find_slot("AXIS.SAW_FEED.TargetPos");
    const int sSawIsEn  = mech_gvl_find_slot("AXIS.SAW_FEED.IsEnabled");
    const int sSawIsFlt = mech_gvl_find_slot("AXIS.SAW_FEED.IsFaulted");
    const int sSawFltCd = mech_gvl_find_slot("AXIS.SAW_FEED.FaultCode");

    touchHb(500, simNs + 1_000_000UL);
    mech_gvl_set_bool_slot(sSawEn,   1);
    mech_gvl_set_int_slot(sSawMode,  AxisMode.PositionChase);
    mech_gvl_set_float_slot(sSawTgt, 75.0);
    shm.header.do_state[0] = 1;
    shm.header.ao_val[0]   = 6.5;
    stepOneVirtualScan();
    touchHb(501, simNs + 1_000_000UL);
    stepOneVirtualScan();

    const bool sawActiveBeforeBlackout = (mech_gvl_get_bool_slot(sSawIsEn) == 1) &&
                                         (mech_gvl_get_bool_slot(sMotCmdEn) == 1) &&
                                         (shm.header.do_state[0] == 1);

    // Freeze `MOTION.ECAT.Heartbeat` at `lastValidHbNs` and step 300 virtual 1 ms scans (`300 ms > 250 ms` lease)
    const ulong lastValidHbNs = shm.globals[sHb].updated_ns;
    uint droppedSafeAtMs      = 0U;
    bool deadmanSafeZeroFired = false;
    for (uint ms = 1U; ms <= 300U; ++ms) {
        stepOneVirtualScan();
        if (!deadmanSafeZeroFired && supElapsedNsWrapSafe(simNs, lastValidHbNs) > 250_000_000UL) {
            // Sidecar deadman expiry drives physical outputs safe alongside AxisSupervisor `0xFF01`
            safeZeroOutputs("DEADMAN_LEASE_EXPIRED");
            deadmanSafeZeroFired = true;
        }
        if (droppedSafeAtMs == 0U &&
            mech_gvl_get_bool_slot(sMotCmdEn) == 0 &&
            mech_gvl_get_bool_slot(sSawIsEn) == 0 &&
            mech_gvl_get_bool_slot(sSawIsFlt) == 1 &&
            mech_gvl_get_int_slot(sSawFltCd) == AXIS_FAULT_COMM_LOSS) {
            droppedSafeAtMs = ms;
        }
    }

    const bool droppedWithinLeaseWindow = sawActiveBeforeBlackout &&
                                          (droppedSafeAtMs >= 249U && droppedSafeAtMs <= 252U) &&
                                          (shm.header.do_state[0] == 0) &&
                                          (fabs(shm.header.ao_val[0]) < 1e-9);

    // Abrupt "Zombie Reconnect": restore valid BusUp=1, fresh 1 kHz Heartbeat frames, Ready=1
    // for 60 scans — AND even assert Enable=1 / CmdExtend=1 WITHOUT FaultReset!
    for (uint z = 0U; z < 60U; ++z) {
        mech_gvl_set_bool_slot(sBusUp,  1);
        mech_gvl_set_bool_slot(sMotRdy, 1);
        touchHb(cast(long)(900 + z), simNs + 1_000_000UL);
        if (z == 10U) {
            // Attempt to force Enable=1 and CmdExtend=1 while faulted without FaultReset!
            mech_gvl_set_bool_slot(sSawEn,     1);
            mech_gvl_set_bool_slot(sCylCmdExt, 1);
        }
        stepOneVirtualScan();

        if (mech_gvl_get_bool_slot(sMotCmdEn) != 0 ||
            mech_gvl_get_bool_slot(sSawIsEn) != 0 ||
            mech_gvl_get_bool_slot(sSawIsFlt) != 1 ||
            mech_gvl_get_bool_slot(sCylExtDo) != 0 ||
            shm.header.do_state[0] != 0 ||
            fabs(shm.header.ao_val[0]) > 1e-9) {
            m.zombieAutoResumes++;
        }
    }

    // Verify intentional recovery requires BOTH: (1) explicit FaultReset rising edge AND (2) fresh Enable rising edge!
    mech_gvl_set_bool_slot(sSawFr, 0);
    touchHb(1000, simNs + 1_000_000UL);
    stepOneVirtualScan();
    mech_gvl_set_bool_slot(sSawFr, 1); // Rising FaultReset edge
    touchHb(1001, simNs + 1_000_000UL);
    stepOneVirtualScan();

    // After FaultReset alone, fault is cleared (`IsFaulted == 0`), AND axis MUST still remain disarmed (`IsEnabled == 0`)!
    const bool stayedDisarmedAfterFaultClear = (mech_gvl_get_bool_slot(sSawIsFlt) == 0) &&
                                               (mech_gvl_get_bool_slot(sSawIsEn) == 0) &&
                                               (mech_gvl_get_bool_slot(sMotCmdEn) == 0);
    if (!stayedDisarmedAfterFaultClear) {
        m.zombieAutoResumes++;
    }

    // Now issue fresh rising command edge (`Enable: 0 -> 1`) -> axis cleanly re-arms across CiA 402 round-trip!
    mech_gvl_set_bool_slot(sSawEn, 1);
    touchHb(1002, simNs + 1_000_000UL);
    stepOneVirtualScan();
    touchHb(1003, simNs + 1_000_000UL);
    stepOneVirtualScan();
    const bool explicitRearmSucceeded = (mech_gvl_get_bool_slot(sSawIsEn) == 1) &&
                                        (mech_gvl_get_bool_slot(sMotCmdEn) == 1);

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed = chatterLatchedOk &&
               m.dualReedLatchedSafe &&
               m.strokeTimeoutLatchedSafe &&
               droppedWithinLeaseWindow &&
               (m.zombieAutoResumes == 0U) &&
               stayedDisarmedAfterFaultClear &&
               explicitRearmSucceeded;
    return m;
}
