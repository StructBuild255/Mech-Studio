module runtime.sim_backplane;

import core.atomic : atomicLoad, atomicStore, atomicOp, MemoryOrder;
import core.stdc.math : fabs, fmin, fmax, llround;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset;
import std.conv : to;
import std.json;
import std.math : isFinite;
import std.string : strip, toLower, toUpper, startsWith, fromStringz;

import shm_layout;
import shm_gvl;
import mech.abi.motion;
import runtime.rt_sync : RtPiMutex;
import runtime.axis_supervisor : AxisDriveMode, MAX_SUPERVISED_AXES, ValveAxisSimSnap, readValveAxisSimSnapsNogc;
import runtime.equipment_bundles : MECH_MAX_EQUIPMENT_BUNDLES, BundleKind, CylSubMode, MoverSubMode, EquipmentBundleSimSnap, readEquipmentBundleSimSnapsNogc;

// ============================================================================
// Pre-Flight Virtual Backplane (SIM_MODE, ShmHeader.sim_mode == 1)
// Allows full dry-run verification of State Sequences, Safety Interlocks,
// Homing, Electronic Gearing, and Cut-Lists with physical 24V/48V outputs
// clamped strictly safe-off.
// ============================================================================

enum size_t SIM_MAX_BUSES        = 4;
enum size_t SIM_AXES_PER_BUS     = 8;
enum size_t SIM_TOTAL_CHAN_SLOTS = SIM_MAX_BUSES * SIM_AXES_PER_BUS; // 32 channels

private static immutable string[SIM_MAX_BUSES] SIM_BUS_IDS = [
    MOTION_BUS_ECAT,
    MOTION_BUS_CAN0,
    MOTION_BUS_RS485,
    MOTION_BUS_EPL,
];

struct SimBusHealthSlots {
    int sBusUp      = -1;
    int sHeartbeat  = -1;
    int sSlaveCount = -1;
    long hbSeq      = 0;
}

struct SimAxisChan {
    uint busIdx  = 0;
    uint axisIdx = 0;

    // Command slots (written by AxisSupervisor / bench UI)
    int sEnable     = -1;
    int sFaultReset = -1;
    int sQuickStop  = -1;
    int sJogFwd     = -1;
    int sJogRev     = -1;
    int sMoveAbs    = -1;
    int sHome       = -1;
    int sMode       = -1;
    int sTargetPos  = -1;
    int sJogVel     = -1;
    int sProfileVel = -1;
    int sAccel      = -1;
    int sDecel      = -1;
    int sOut1Cmd    = -1;
    int sOut2Cmd    = -1;
    int sDoutMask   = -1;

    // Feedback slots (written by SimBackplane while sim_mode == 1)
    int sStatusword    = -1;
    int sReady         = -1;
    int sEnabled       = -1;
    int sFault         = -1;
    int sTargetReached = -1;
    int sErrorCode     = -1;
    int sActualPos     = -1;
    int sActualVel     = -1;
    int sOut1          = -1;
    int sOut2          = -1;

    // Closed-loop physics state (@nogc)
    bool   seeded        = false;
    bool   prevHomeCmd   = false;
    bool   prevFaultRst  = false;
    bool   injectedFault = false;
    int    injectedErr   = 0;
    uint   simBootGen    = 0x514D_0001U;
    double actualPos     = 0.0;
    double actualVel     = 0.0;
}

struct SimValvePlantState {
    bool   seeded = false;
    double engPos = 0.0;
    double engVel = 0.0;
}

struct SimBundlePlantState {
    bool   seeded  = false;
    double cylPos  = 0.0; // 0.0 = retracted, 1.0 = extended
    double rpm     = 0.0;
    double temp    = 28.0;
    double loopPv  = 22.0;
}

private __gshared RtPiMutex g_sim_mutex;
private __gshared SimBusHealthSlots[SIM_MAX_BUSES] g_sim_buses;
private __gshared SimAxisChan[SIM_TOTAL_CHAN_SLOTS] g_sim_chans;
private __gshared SimValvePlantState[MAX_SUPERVISED_AXES] g_sim_valve_plants;
private __gshared SimBundlePlantState[MECH_MAX_EQUIPMENT_BUNDLES] g_sim_bundle_plants;
private __gshared uint g_sim_resolved_schema_gen = uint.max;
private __gshared ulong g_sim_last_step_ns = 0;

pragma(inline, true)
bool isSimModeActive(const(MechShmLayout)* shm = null) nothrow @nogc {
    const(MechShmLayout)* s = shm !is null ? shm : g_mech_shm;
    if (s is null) return false;
    return atomicLoad!(MemoryOrder.acq)(s.header.sim_mode) != 0U;
}

pragma(inline, true)
private bool simIsFinite(double x) pure nothrow @nogc @trusted {
    ulong bits = *cast(const(ulong)*)&x;
    return (bits & 0x7FF0_0000_0000_0000UL) != 0x7FF0_0000_0000_0000UL;
}

pragma(inline, true)
private long simSafeLong(double v) pure nothrow @nogc @safe {
    if (!simIsFinite(v)) return 0L;
    if (v >= 4.5e18) return 4_500_000_000_000_000_000L;
    if (v <= -4.5e18) return -4_500_000_000_000_000L;
    return cast(long)v;
}

private double simReadFloat(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    double v = shmReadSlotFloat(&shm.globals[idx]);
    return simIsFinite(v) ? v : 0.0;
}

private long simReadInt(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0L;
    return shmReadSlotInt(&shm.globals[idx]);
}

private bool simReadBool(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return false;
    return shmReadSlotBool(&shm.globals[idx]) != 0;
}

private void simWriteFloatSlot(MechShmLayout* shm, int idx, double val, ulong nowNs) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    if (!simIsFinite(val)) val = 0.0;
    double cur = shmReadSlotFloat(slot);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && fabs(cur - val) <= 1e-12) return;
    shmBeginSlotWrite(slot);
    slot.num_val    = val;
    slot.int_val    = simSafeLong(val);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.6g", val);
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void simWriteIntSlot(MechShmLayout* shm, int idx, long val, ulong nowNs, uint auxVal = 0U, bool writeAux = false) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    long cur = shmReadSlotInt(slot);
    uint curAux = atomicLoad!(MemoryOrder.acq)(slot.aux_u32);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == val && (!writeAux || curAux == auxVal)) {
        shmBeginSlotWrite(slot);
        slot.updated_ns = nowNs;
        shmEndSlotWrite(slot);
        return;
    }
    shmBeginSlotWrite(slot);
    slot.int_val    = val;
    slot.num_val    = cast(double)val;
    if (writeAux) atomicStore!(MemoryOrder.rel)(slot.aux_u32, auxVal);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%lld", cast(long)val);
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void simWriteBoolSlot(MechShmLayout* shm, int idx, bool val, ulong nowNs, uint auxVal = 0U, bool writeAux = false) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    int iv = val ? 1 : 0;
    int cur = shmReadSlotBool(slot);
    uint curAux = atomicLoad!(MemoryOrder.acq)(slot.aux_u32);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == iv && (!writeAux || curAux == auxVal)) return;
    shmBeginSlotWrite(slot);
    slot.int_val    = iv;
    slot.num_val    = val ? 1.0 : 0.0;
    if (writeAux) atomicStore!(MemoryOrder.rel)(slot.aux_u32, auxVal);
    shmCopyFixedStr(slot.str_val, val ? "true" : "false");
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private int findBusHealthSlotNogc(MechShmLayout* shm, const(char)[] busId, const(char)[] field) nothrow @nogc {
    char[64] buf = 0;
    size_t n = formatMotionBusHealthTag(buf, busId, field);
    return n > 0 ? shmFindSlotBySlice(shm, buf[0 .. n], false) : -1;
}

private int findBusAxisSlotNogc(MechShmLayout* shm, const(char)[] busId, uint axisIdx, const(char)[] sfx) nothrow @nogc {
    char[64] buf = 0;
    size_t n = formatBusAxisFullTag(buf, busId, axisIdx, sfx);
    return n > 0 ? shmFindSlotBySlice(shm, buf[0 .. n], false) : -1;
}

private void refreshSimSlotsLocked(MechShmLayout* shm) nothrow @nogc {
    uint curGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (g_sim_resolved_schema_gen == curGen) return;

    for (size_t b = 0; b < SIM_MAX_BUSES; ++b) {
        string busId = SIM_BUS_IDS[b];
        g_sim_buses[b].sBusUp      = findBusHealthSlotNogc(shm, busId, BUS_SUFFIX_BUS_UP);
        g_sim_buses[b].sHeartbeat  = findBusHealthSlotNogc(shm, busId, BUS_SUFFIX_HEARTBEAT);
        g_sim_buses[b].sSlaveCount = findBusHealthSlotNogc(shm, busId, BUS_SUFFIX_SLAVE_COUNT);

        for (uint a = 0; a < SIM_AXES_PER_BUS; ++a) {
            size_t idx = b * SIM_AXES_PER_BUS + a;
            auto ch = &g_sim_chans[idx];
            ch.busIdx        = cast(uint)b;
            ch.axisIdx       = a;
            ch.sEnable       = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ENABLE);
            ch.sFaultReset   = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_FAULT_RESET);
            ch.sQuickStop    = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_QUICK_STOP);
            ch.sJogFwd       = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_JOG_FWD);
            ch.sJogRev       = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_JOG_REV);
            ch.sMoveAbs      = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_MOVE_ABS);
            ch.sHome         = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_HOME);
            ch.sMode         = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_MODE);
            ch.sTargetPos    = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_TARGET_POS);
            ch.sJogVel       = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_JOG_VEL);
            ch.sProfileVel   = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_PROFILE_VEL);
            ch.sAccel        = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ACCEL);
            ch.sDecel        = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_DECEL);
            ch.sOut1Cmd      = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_OUT1_CMD);
            ch.sOut2Cmd      = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_OUT2_CMD);
            ch.sDoutMask     = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_DOUT_MASK);

            ch.sStatusword    = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_STATUSWORD);
            ch.sReady         = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_READY);
            ch.sEnabled       = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ENABLED);
            ch.sFault         = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_FAULT);
            ch.sTargetReached = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_TARGET_REACHED);
            ch.sErrorCode     = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ERROR_CODE);
            ch.sActualPos     = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ACTUAL_POS);
            ch.sActualVel     = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_ACTUAL_VEL);
            ch.sOut1          = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_OUT1);
            ch.sOut2          = findBusAxisSlotNogc(shm, busId, a, AXIS_SUFFIX_OUT2);

            if (!ch.seeded && ch.sActualPos >= 0) {
                ch.actualPos  = simReadFloat(shm, ch.sActualPos);
                ch.actualVel  = 0.0;
                ch.simBootGen = 0x514D_0100U + cast(uint)idx;
                ch.seeded     = true;
            }
        }
    }
    g_sim_resolved_schema_gen = curGen;
}

/// Top-of-scan virtual bus heartbeat & feedback refresh (@nogc nothrow).
void stepSimBackplaneIngress(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null || !isSimModeActive(shm)) return;

    g_sim_mutex.lock();
    scope(exit) g_sim_mutex.unlock();

    refreshSimSlotsLocked(shm);

    for (size_t b = 0; b < SIM_MAX_BUSES; ++b) {
        auto bs = &g_sim_buses[b];
        int activeSlaves = 0;
        for (uint a = 0; a < SIM_AXES_PER_BUS; ++a) {
            auto ch = &g_sim_chans[b * SIM_AXES_PER_BUS + a];
            if (ch.sEnable >= 0 || ch.sActualPos >= 0) activeSlaves++;
        }
        if (bs.sBusUp >= 0)      simWriteBoolSlot(shm, bs.sBusUp, true, nowNs);
        if (bs.sHeartbeat >= 0) {
            bs.hbSeq++;
            simWriteIntSlot(shm, bs.sHeartbeat, bs.hbSeq, nowNs);
        }
        if (bs.sSlaveCount >= 0) {
            uint curDisarm = shmReadSlotAuxU32(&shm.globals[bs.sSlaveCount]);
            if (curDisarm == 0U) curDisarm = 1U;
            simWriteIntSlot(shm, bs.sSlaveCount, activeSlaves > 0 ? activeSlaves : 1, nowNs, curDisarm, true);
        }
    }

    // Seed initial healthy virtual sensors for configured Equipment Bundles on SIM_MODE entry
    EquipmentBundleSimSnap[MECH_MAX_EQUIPMENT_BUNDLES] bSnaps;
    uint bCnt = readEquipmentBundleSimSnapsNogc(bSnaps);
    for (uint i = 0; i < bCnt && i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
        if (!bSnaps[i].used) continue;
        auto ps = &g_sim_bundle_plants[i];
        if (bSnaps[i].kind == BundleKind.Cylinder && !ps.seeded) {
            ps.seeded = true;
            ps.cylPos = 0.0;
            simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[2].tagRef[0 .. bSnaps[i].pins[2].tagLen], bSnaps[i].pins[2].invert, false, nowNs);
            simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[3].tagRef[0 .. bSnaps[i].pins[3].tagLen], bSnaps[i].pins[3].invert, true,  nowNs);
        } else if (bSnaps[i].kind == BundleKind.PrimeMover) {
            if (!ps.seeded) {
                ps.seeded = true;
                ps.rpm    = 0.0;
                ps.temp   = 65.0;
                simWriteVirtualFloatPinIfUninjected(shm, bSnaps[i].pins[5].tagRef[0 .. bSnaps[i].pins[5].tagLen], ps.temp, nowNs);
            }
            // Hold oil_ok_di healthy unless a fault is injected in Sim panel
            simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[4].tagRef[0 .. bSnaps[i].pins[4].tagLen], bSnaps[i].pins[4].invert, true, nowNs);
        } else if (bSnaps[i].kind == BundleKind.Loop && !ps.seeded) {
            int pvSlot = bSnaps[i].pins[0].tagLen > 0
                ? shmFindSlotBySlice(shm, bSnaps[i].pins[0].tagRef[0 .. bSnaps[i].pins[0].tagLen], true)
                : -1;
            double curPv = (pvSlot >= 0) ? simReadFloat(shm, pvSlot) : 0.0;
            ps.loopPv = (fabs(curPv) > 1e-6) ? curPv : 22.0;
            ps.seeded = true;
            simWriteVirtualFloatSlotIfUninjected(shm, pvSlot, ps.loopPv, nowNs);
        }
    }
}

private bool isSlotSimOverriddenNogc(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return true;
    if (g_sim_injected_slots[idx]) return true;
    const(ShmVarSlot)* sl = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(sl.forced) != 0) return true;
    if (sl.quality != GVL_QUALITY_GOOD) return true;
    return false;
}

private void simWriteVirtualFloatSlotIfUninjected(MechShmLayout* shm, int idx, double val, ulong nowNs) nothrow @nogc {
    if (isSlotSimOverriddenNogc(shm, idx)) return;
    simWriteFloatSlot(shm, idx, val, nowNs);
}

private void simWriteVirtualFloatPinIfUninjected(MechShmLayout* shm, const(char)[] tagRef, double val, ulong nowNs) nothrow @nogc {
    if (tagRef.length == 0) return;
    int idx = shmFindSlotBySlice(shm, tagRef, true);
    simWriteVirtualFloatSlotIfUninjected(shm, idx, val, nowNs);
}

private void simWriteVirtualBoolPinIfUninjected(MechShmLayout* shm, const(char)[] tagRef, bool invert, bool logicalVal, ulong nowNs) nothrow @nogc {
    if (tagRef.length == 0) return;
    int idx = shmFindSlotBySlice(shm, tagRef, true);
    if (isSlotSimOverriddenNogc(shm, idx)) return;
    simWriteBoolSlot(shm, idx, invert ? !logicalVal : logicalVal, nowNs);
}

private bool simReadPinBoolLogicalNogc(MechShmLayout* shm, const(char)[] tagRef, bool invert) nothrow @nogc {
    if (tagRef.length == 0) return false;
    int idx = shmFindSlotBySlice(shm, tagRef, true);
    if (idx < 0) return false;
    bool raw = simReadBool(shm, idx);
    return invert ? !raw : raw;
}

private int simFindBundleFieldSlotNogc(MechShmLayout* shm, const(char)[] fam, const(char)[] bName, const(char)[] sfx) nothrow @nogc {
    char[96] buf = 0;
    size_t p = 0;
    foreach (c; fam)   { if (p + 3 >= buf.length) break; buf[p++] = c; }
    buf[p++] = '.';
    foreach (c; bName) { if (p + 2 >= buf.length) break; buf[p++] = c; }
    buf[p++] = '.';
    foreach (c; sfx)   { if (p + 1 >= buf.length) break; buf[p++] = c; }
    return shmFindSlotBySlice(shm, buf[0 .. p], false);
}

/// Bottom-of-scan closed-loop virtual servo physics integration (@nogc nothrow).
void stepSimBackplaneEgress(MechShmLayout* shm, ulong nowNs, double fallbackDtSec = 0.001) nothrow @nogc {
    if (shm is null || !isSimModeActive(shm)) return;

    g_sim_mutex.lock();
    scope(exit) g_sim_mutex.unlock();

    refreshSimSlotsLocked(shm);

    double dt = fallbackDtSec;
    if (g_sim_last_step_ns > 0 && nowNs > g_sim_last_step_ns) {
        dt = cast(double)(nowNs - g_sim_last_step_ns) / 1_000_000_000.0;
    }
    g_sim_last_step_ns = nowNs;
    if (!simIsFinite(dt) || dt < 0.0002) dt = 0.001;
    if (dt > 0.05) dt = 0.05;

    for (size_t i = 0; i < SIM_TOTAL_CHAN_SLOTS; ++i) {
        auto ch = &g_sim_chans[i];
        if (ch.sEnable < 0 && ch.sActualPos < 0) continue;

        bool cmdEnable    = simReadBool(shm, ch.sEnable);
        bool cmdFaultRst  = simReadBool(shm, ch.sFaultReset);
        bool cmdQuickStop = simReadBool(shm, ch.sQuickStop);
        bool cmdJogFwd    = simReadBool(shm, ch.sJogFwd);
        bool cmdJogRev    = simReadBool(shm, ch.sJogRev);
        bool cmdHome      = simReadBool(shm, ch.sHome);
        long reqMode      = simReadInt(shm, ch.sMode);
        double targetPos  = simReadFloat(shm, ch.sTargetPos);
        double jogVel     = fabs(simReadFloat(shm, ch.sJogVel));
        double profVel    = fabs(simReadFloat(shm, ch.sProfileVel));
        double accel      = fabs(simReadFloat(shm, ch.sAccel));
        double decel      = fabs(simReadFloat(shm, ch.sDecel));

        if (jogVel  < 1.0) jogVel  = 20_000.0;
        if (profVel < 1.0) profVel = 50_000.0;
        if (accel   < 1.0) accel   = 250_000.0;
        if (decel   < 1.0) decel   = 250_000.0;

        if (cmdFaultRst && !ch.prevFaultRst) {
            ch.injectedFault = false;
            ch.injectedErr   = 0;
        }
        ch.prevFaultRst = cmdFaultRst;

        bool homeRising = cmdHome && !ch.prevHomeCmd;
        ch.prevHomeCmd  = cmdHome;

        bool isFault   = ch.injectedFault;
        bool isReady   = !isFault;
        bool isEnabled = isReady && cmdEnable && !cmdQuickStop;
        bool tr        = false;
        int  modeDisp  = cast(int)(reqMode != 0 ? reqMode : CIA402_MODE_PV);

        if (!isEnabled) {
            // Decelerate smoothly to stop when disarmed or QuickStop asserted
            double maxDv = decel * dt;
            if (fabs(ch.actualVel) <= maxDv) ch.actualVel = 0.0;
            else ch.actualVel -= (ch.actualVel > 0.0 ? maxDv : -maxDv);
            ch.actualPos += ch.actualVel * dt;
        } else if (homeRising || reqMode == CIA402_MODE_HM) {
            modeDisp     = CIA402_MODE_HM;
            ch.actualPos = 0.0;
            ch.actualVel = 0.0;
            tr           = true;
        } else if ((cmdJogFwd && !cmdJogRev) || (cmdJogRev && !cmdJogFwd) || reqMode == CIA402_MODE_PV) {
            modeDisp = CIA402_MODE_PV;
            double desVel = 0.0;
            if (cmdJogFwd && !cmdJogRev) desVel = jogVel;
            else if (cmdJogRev && !cmdJogFwd) desVel = -jogVel;
            double rate = (fabs(desVel) >= fabs(ch.actualVel)) ? accel : decel;
            double dv = desVel - ch.actualVel;
            double maxDv = rate * dt;
            if (fabs(dv) <= maxDv) ch.actualVel = desVel;
            else ch.actualVel += (dv > 0.0 ? maxDv : -maxDv);
            ch.actualPos += ch.actualVel * dt;
            tr = (fabs(desVel) < 1e-3 && fabs(ch.actualVel) < 1.0);
        } else {
            // Profile Position (PP = 1) or CSP (8): exact non-overshooting trapezoidal step
            modeDisp = (reqMode == CIA402_MODE_CSP) ? CIA402_MODE_CSP : CIA402_MODE_PP;
            double err = targetPos - ch.actualPos;
            double maxStep = profVel * dt;
            if (fabs(err) <= fmax(0.5, maxStep)) {
                ch.actualVel = (dt > 0.0) ? (err / dt) : 0.0;
                ch.actualPos = targetPos;
                ch.actualVel = 0.0;
                tr = true;
            } else {
                double dir = err > 0.0 ? 1.0 : -1.0;
                double stopVel = fmin(profVel, fabs(err) / dt);
                double desVel  = dir * stopVel;
                double dv      = desVel - ch.actualVel;
                double maxDv   = accel * dt;
                if (fabs(dv) <= maxDv) ch.actualVel = desVel;
                else ch.actualVel += (dv > 0.0 ? maxDv : -maxDv);
                double step = ch.actualVel * dt;
                if (fabs(step) > fabs(err)) {
                    ch.actualPos = targetPos;
                    ch.actualVel = 0.0;
                    tr = true;
                } else {
                    ch.actualPos += step;
                    tr = (fabs(targetPos - ch.actualPos) <= 0.5);
                }
            }
        }

        ushort sw = isFault
            ? cast(ushort)CIA402_SW_BIT_FAULT
            : (cmdQuickStop
                ? CIA402_SW_QUICK_STOP_ACTIVE
                : (isEnabled
                    ? cast(ushort)(CIA402_SW_OPERATION_ENABLED | 0x0010 | (tr ? CIA402_SW_BIT_TARGET_REACHED : 0))
                    : cast(ushort)(CIA402_SW_READY_TO_SWITCH_ON | 0x0010)));

        bool o1 = simReadBool(shm, ch.sOut1Cmd) || ((simReadInt(shm, ch.sDoutMask) & 0x01) != 0);
        bool o2 = simReadBool(shm, ch.sOut2Cmd) || ((simReadInt(shm, ch.sDoutMask) & 0x02) != 0);

        simWriteIntSlot  (shm, ch.sStatusword,    cast(long)sw,                   nowNs, cast(uint)(cast(ubyte)modeDisp), true);
        simWriteBoolSlot (shm, ch.sReady,         isReady,                        nowNs, ch.simBootGen, true);
        simWriteBoolSlot (shm, ch.sEnabled,       isEnabled,                      nowNs);
        simWriteBoolSlot (shm, ch.sFault,         isFault,                        nowNs);
        simWriteBoolSlot (shm, ch.sTargetReached, tr,                             nowNs);
        simWriteIntSlot  (shm, ch.sErrorCode,     isFault ? ch.injectedErr : 0L,  nowNs);
        simWriteFloatSlot(shm, ch.sActualPos,     ch.actualPos,                   nowNs);
        simWriteFloatSlot(shm, ch.sActualVel,     ch.actualVel,                   nowNs);
        simWriteBoolSlot (shm, ch.sOut1,          o1,                             nowNs);
        simWriteBoolSlot (shm, ch.sOut2,          o2,                             nowNs);
    }

    // ------------------------------------------------------------------------
    // Wave 2.3 Closed-Loop Plant Physics for Valve Axes & Equipment Bundles
    // ------------------------------------------------------------------------

    // A. Cross-Bus Fluid-Valve Axes (VALVE_2COIL & VALVE_PROP_AO)
    ValveAxisSimSnap[MAX_SUPERVISED_AXES] vSnaps;
    uint vCnt = readValveAxisSimSnapsNogc(vSnaps);
    for (uint i = 0; i < vCnt && i < MAX_SUPERVISED_AXES; ++i) {
        if (!vSnaps[i].used || vSnaps[i].fbLen == 0) continue;
        int sFb = shmFindSlotBySlice(shm, vSnaps[i].fbRef[0 .. vSnaps[i].fbLen], true);
        if (sFb < 0) continue;

        double scale = (simIsFinite(vSnaps[i].fbScale) && fabs(vSnaps[i].fbScale) > 1e-12) ? vSnaps[i].fbScale : 1.0;
        double off   = simIsFinite(vSnaps[i].fbOffset) ? vSnaps[i].fbOffset : 0.0;
        double dSign = (vSnaps[i].invertDir != 0) ? -1.0 : 1.0;

        auto vp = &g_sim_valve_plants[i];
        if (!vp.seeded) {
            double seedScale = (vSnaps[i].driveMode == AxisDriveMode.MotorPwmDir) ? fabs(scale) : scale;
            if (!isSlotSimOverriddenNogc(shm, sFb)) {
                double rawNow = simReadFloat(shm, sFb);
                vp.engPos = (rawNow * seedScale + off) * dSign;
            } else {
                vp.engPos = 0.0;
            }
            vp.engVel = 0.0;
            vp.seeded = true;
        }
        if (isSlotSimOverriddenNogc(shm, sFb)) {
            vp.engVel = 0.0;
            continue;
        }

        double maxV = (simIsFinite(vSnaps[i].maxVel) && vSnaps[i].maxVel > 0.0) ? vSnaps[i].maxVel : 6.0;
        double creepV = fmax((simIsFinite(vSnaps[i].homeLatchVel) && vSnaps[i].homeLatchVel > 0.0) ? vSnaps[i].homeLatchVel : 0.15, 0.18 * maxV);

        bool extOn  = vSnaps[i].extLen  > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].extRef[0 .. vSnaps[i].extLen],   false) : false;
        bool retOn  = vSnaps[i].retLen  > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].retRef[0 .. vSnaps[i].retLen],   false) : false;
        bool fastOn = vSnaps[i].fastLen > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].fastRef[0 .. vSnaps[i].fastLen], false) : true;

        double engVel = 0.0;
        if (vSnaps[i].driveMode == AxisDriveMode.Valve2Coil) {
            int coilDir = (extOn && !retOn) ? 1 : ((retOn && !extOn) ? -1 : 0);
            int engDir  = (vSnaps[i].invertDir != 0) ? -coilDir : coilDir;
            engVel = cast(double)engDir * (fastOn ? maxV : creepV);
        } else if (vSnaps[i].driveMode == AxisDriveMode.ValvePropAo) {
            int sProp = vSnaps[i].propLen > 0 ? shmFindSlotBySlice(shm, vSnaps[i].propRef[0 .. vSnaps[i].propLen], true) : -1;
            double pct = (sProp >= 0) ? simReadFloat(shm, sProp) : 0.0;
            if (pct > 100.0)  pct = 100.0;
            if (pct < -100.0) pct = -100.0;
            engVel = (pct / 100.0) * maxV * dSign;
        } else if (vSnaps[i].driveMode == AxisDriveMode.MotorPwmDir) {
            int sPwm   = vSnaps[i].pwmLen   > 0 ? shmFindSlotBySlice(shm, vSnaps[i].pwmRef[0 .. vSnaps[i].pwmLen], true)     : -1;
            bool fwdOn = vSnaps[i].fwdLen   > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].fwdRef[0 .. vSnaps[i].fwdLen], false) : false;
            bool revOn = vSnaps[i].revLen   > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].revRef[0 .. vSnaps[i].revLen], false) : false;
            bool brkRel= vSnaps[i].brakeLen > 0 ? simReadPinBoolLogicalNogc(shm, vSnaps[i].brakeRef[0 .. vSnaps[i].brakeLen], false) : true;
            double pwmPct = (sPwm >= 0) ? simReadFloat(shm, sPwm) : 0.0;
            if (pwmPct < 0.0)   pwmPct = 0.0;
            if (pwmPct > 100.0) pwmPct = 100.0;

            double minFloor = simIsFinite(vSnaps[i].minPwmPct) ? fmax(0.0, vSnaps[i].minPwmPct) : 12.0;
            double stiction = minFloor * 0.80;
            int bridgeDir   = (fwdOn && !revOn) ? 1 : ((revOn && !fwdOn) ? -1 : 0);

            double targetV = 0.0;
            if (bridgeDir != 0 && brkRel && pwmPct >= stiction) {
                double span = fmax(1.0, 100.0 - stiction);
                double eff  = fmax(0.08, (pwmPct - stiction * 0.5) / span);
                if (eff > 1.0) eff = 1.0;
                int physDir = (vSnaps[i].invertDir != 0) ? -bridgeDir : bridgeDir;
                targetV = cast(double)physDir * eff * maxV;
                double alpha = fmin(1.0, dt / 0.018);
                vp.engVel += (targetV - vp.engVel) * alpha;
            } else {
                // Mechanical gearbox stiction + electromagnetic brake stop
                double alphaStop = fmin(1.0, dt / 0.003);
                vp.engVel += (0.0 - vp.engVel) * alphaStop;
                if (fabs(vp.engVel) < 1e-4) vp.engVel = 0.0;
            }

            if (fabs(vp.engVel) > 1e-9) {
                double lo = fmin(vSnaps[i].softMin, vSnaps[i].softMax) - 5.0;
                double hi = fmax(vSnaps[i].softMin, vSnaps[i].softMax) + 5.0;
                vp.engPos = fmin(hi, fmax(lo, vp.engPos + vp.engVel * dt));
                // Use fabs(scale) so negative pos_feedback_scale in SIM genuinely simulates inverted encoder polarity!
                double rawScaleMag = fabs(scale) > 1e-12 ? fabs(scale) : 1.0;
                double rawOut = ((vp.engPos * dSign) - off) / rawScaleMag;
                simWriteVirtualFloatSlotIfUninjected(shm, sFb, rawOut, nowNs);
            }
            continue;
        }

        if (fabs(engVel) > 1e-9) {
            double lo = fmin(vSnaps[i].softMin, vSnaps[i].softMax) - 2.0;
            double hi = fmax(vSnaps[i].softMin, vSnaps[i].softMax) + 2.0;
            vp.engPos = fmin(hi, fmax(lo, vp.engPos + engVel * dt));
            double rawOut = ((vp.engPos * dSign) - off) / scale;
            simWriteVirtualFloatSlotIfUninjected(shm, sFb, rawOut, nowNs);
        }
    }

    // B. Equipment Bundles (CYLINDER, PRIMEMOVER, LOOP)
    EquipmentBundleSimSnap[MECH_MAX_EQUIPMENT_BUNDLES] bSnaps;
    uint bCnt = readEquipmentBundleSimSnapsNogc(bSnaps);
    for (uint i = 0; i < bCnt && i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
        if (!bSnaps[i].used) continue;
        auto ps = &g_sim_bundle_plants[i];
        const(char)[] bNm = bSnaps[i].name[0 .. bSnaps[i].nameLen];

        final switch (bSnaps[i].kind) {
            case BundleKind.Cylinder: {
                if (!ps.seeded) { ps.seeded = true; ps.cylPos = 0.0; }
                bool extCoil = simReadPinBoolLogicalNogc(shm, bSnaps[i].pins[0].tagRef[0 .. bSnaps[i].pins[0].tagLen], bSnaps[i].pins[0].invert);
                bool retCoil = simReadPinBoolLogicalNogc(shm, bSnaps[i].pins[1].tagRef[0 .. bSnaps[i].pins[1].tagLen], bSnaps[i].pins[1].invert);
                // If coils are unwired in Patchbay, also follow logical CmdExtend/CmdRetract in SIM_MODE!
                if (bSnaps[i].pins[0].tagLen == 0) {
                    int sCmdExt = simFindBundleFieldSlotNogc(shm, "CYL", bNm, "CmdExtend");
                    extCoil = simReadBool(shm, sCmdExt);
                }
                if (bSnaps[i].pins[1].tagLen == 0 && bSnaps[i].subMode == CylSubMode.DoubleSolenoid) {
                    int sCmdRet = simFindBundleFieldSlotNogc(shm, "CYL", bNm, "CmdRetract");
                    retCoil = simReadBool(shm, sCmdRet);
                }

                double strokeSec = fmax(0.020, cast(double)bSnaps[i].cylSimStrokeMs / 1000.0);
                double rate = 0.0;
                if (bSnaps[i].subMode == CylSubMode.SingleSolenoid) {
                    rate = extCoil ? (1.0 / strokeSec) : (-1.0 / strokeSec);
                } else {
                    if (extCoil && !retCoil)      rate =  1.0 / strokeSec;
                    else if (retCoil && !extCoil) rate = -1.0 / strokeSec;
                }
                ps.cylPos = fmin(1.0, fmax(0.0, ps.cylPos + rate * dt));
                simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[2].tagRef[0 .. bSnaps[i].pins[2].tagLen], bSnaps[i].pins[2].invert, ps.cylPos >= 0.999, nowNs);
                simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[3].tagRef[0 .. bSnaps[i].pins[3].tagLen], bSnaps[i].pins[3].invert, ps.cylPos <= 0.001, nowNs);
                break;
            }

            case BundleKind.PrimeMover: {
                if (!ps.seeded) { ps.seeded = true; ps.rpm = 0.0; ps.temp = 65.0; }
                bool runOn   = simReadPinBoolLogicalNogc(shm, bSnaps[i].pins[0].tagRef[0 .. bSnaps[i].pins[0].tagLen], bSnaps[i].pins[0].invert);
                bool crankOn = simReadPinBoolLogicalNogc(shm, bSnaps[i].pins[1].tagRef[0 .. bSnaps[i].pins[1].tagLen], bSnaps[i].pins[1].invert);
                int sState   = simFindBundleFieldSlotNogc(shm, "MOVER", bNm, "State");
                long mvState = simReadInt(shm, sState);
                if (bSnaps[i].pins[0].tagLen == 0) {
                    runOn = (mvState >= 1 && mvState <= 5);
                }
                if (bSnaps[i].pins[1].tagLen == 0) {
                    crankOn = (mvState == 2);
                }

                // Hold oil_ok_di healthy unless injected in Sim panel
                simWriteVirtualBoolPinIfUninjected(shm, bSnaps[i].pins[4].tagRef[0 .. bSnaps[i].pins[4].tagLen], bSnaps[i].pins[4].invert, true, nowNs);

                double cmdRpm = 0.0;
                if (bSnaps[i].pins[2].tagLen > 0) {
                    int sRpmOut = shmFindSlotBySlice(shm, bSnaps[i].pins[2].tagRef[0 .. bSnaps[i].pins[2].tagLen], true);
                    if (sRpmOut >= 0) cmdRpm = simReadFloat(shm, sRpmOut);
                }
                if (cmdRpm <= 0.0 && runOn) {
                    int sTgtRpm = simFindBundleFieldSlotNogc(shm, "MOVER", bNm, "TargetRpm");
                    cmdRpm = (mvState == 4 && sTgtRpm >= 0) ? simReadFloat(shm, sTgtRpm) : bSnaps[i].moverIdleRpm;
                }

                if (crankOn && runOn && ps.rpm < 800.0) {
                    // Ramp 0 -> 800 RPM in 350 ms (~2285.7 RPM/s) so starter disengagement at 650 RPM tests cleanly!
                    ps.rpm = fmin(800.0, ps.rpm + (800.0 / 0.350) * dt);
                } else if (runOn && (ps.rpm >= 600.0 || bSnaps[i].subMode == MoverSubMode.VfdMotor)) {
                    double tgt = fmin(bSnaps[i].moverMaxRpm, fmax(bSnaps[i].moverMinRpm, cmdRpm > 0.0 ? cmdRpm : bSnaps[i].moverIdleRpm));
                    double slew = fmax(bSnaps[i].moverSlewRpmSec, 3500.0) * dt;
                    double diff = tgt - ps.rpm;
                    if (fabs(diff) <= slew) ps.rpm = tgt;
                    else ps.rpm += (diff > 0.0 ? slew : -slew);
                    ps.temp = fmin(82.0, ps.temp + 4.0 * dt);
                } else {
                    ps.rpm  = fmax(0.0, ps.rpm - 4500.0 * dt);
                    ps.temp = fmax(30.0, ps.temp - 2.0 * dt);
                }

                simWriteVirtualFloatPinIfUninjected(shm, bSnaps[i].pins[3].tagRef[0 .. bSnaps[i].pins[3].tagLen], ps.rpm,  nowNs);
                simWriteVirtualFloatPinIfUninjected(shm, bSnaps[i].pins[5].tagRef[0 .. bSnaps[i].pins[5].tagLen], ps.temp, nowNs);
                break;
            }

            case BundleKind.Loop: {
                int sPv = bSnaps[i].pins[0].tagLen > 0
                    ? shmFindSlotBySlice(shm, bSnaps[i].pins[0].tagRef[0 .. bSnaps[i].pins[0].tagLen], true)
                    : -1;
                if (sPv < 0) break;
                if (!ps.seeded) {
                    if (!isSlotSimOverriddenNogc(shm, sPv)) {
                        double cur = simReadFloat(shm, sPv);
                        ps.loopPv = (fabs(cur) > 1e-6) ? cur : 22.0;
                    } else {
                        ps.loopPv = 22.0;
                    }
                    ps.seeded = true;
                }
                if (isSlotSimOverriddenNogc(shm, sPv)) break;
                int sEn     = simFindBundleFieldSlotNogc(shm, "LOOP", bNm, "Enable");
                int sOutPct = simFindBundleFieldSlotNogc(shm, "LOOP", bNm, "OutputPct");
                double duty = (simReadBool(shm, sEn) && sOutPct >= 0) ? (simReadFloat(shm, sOutPct) / 100.0) : 0.0;
                duty = fmin(1.0, fmax(0.0, duty));

                // First-order thermal/pressure plant: ambient 22.0, gain +/-250.0, tau = 0.80 s
                double ambient = bSnaps[i].loopReverse ? 120.0 : 22.0;
                double gain    = bSnaps[i].loopReverse ? -110.0 : 250.0;
                double steady  = ambient + gain * duty;
                ps.loopPv += ((steady - ps.loopPv) / 0.80) * dt;
                simWriteVirtualFloatSlotIfUninjected(shm, sPv, ps.loopPv, nowNs);
                break;
            }
        }
    }
}

static assert(__traits(compiles, () nothrow @nogc {
    stepSimBackplaneIngress(null, 0UL);
    stepSimBackplaneEgress(null, 0UL, 0.001);
}));

// ============================================================================
// Non-RT Control Helpers for /api/sim/mode & /api/sim/inject
// ============================================================================

/// Ensure default `MOTION.ECAT.*` + `MOTION.AXIS<idx>.*` (or multi-bus) SHM slots exist
/// when entering SIM_MODE on a pure software workstation without `mech-ethercat` running.
void ensureSimMotionSlotsForConfiguredAxes() {
    if (g_mech_shm is null) return;
    import runtime.axis_supervisor : listAxisConfigsFromDb;
    import storage.schema_migrate : g_db, g_db_mutex;

    struct BusAx { string busId; int axIdx; }
    BusAx[] pairs;
    pairs ~= BusAx("ECAT", 0);

    if (g_db_mutex !is null) {
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                import runtime.equipment_bundles : loadEquipmentBundlesFromDb, pinKeysForBundleKind, parseBundlePinSpec;
                foreach (row; listAxisConfigsFromDb(g_db)) {
                    if (row.drive_mode == "CIA402" && row.motion_axis_idx >= 0 && row.motion_axis_idx < 8) {
                        string bid = row.bus_id.strip().length ? row.bus_id.strip().toUpper() : "ECAT";
                        pairs ~= BusAx(bid, row.motion_axis_idx);
                    }
                    // Ensure cross-bus valve/motor/feedback pin tags exist for SIM_MODE dry-run
                    string[2][9] vPins = [
                        [row.pos_feedback_tag, "float"],
                        [row.extend_out_tag,   "bool"],
                        [row.retract_out_tag,  "bool"],
                        [row.fast_out_tag,     "bool"],
                        [row.prop_out_tag,     "float"],
                        [row.pwm_out_tag,      "float"],
                        [row.fwd_out_tag,      "bool"],
                        [row.rev_out_tag,      "bool"],
                        [row.brake_out_tag,    "bool"],
                    ];
                    foreach (vp; vPins) {
                        string tg = vp[0].strip();
                        if (tg.length > 0 && getGlobalSlotIndex(tg) < 0) {
                            string pf, pn;
                            splitGlobalPath(tg, pf, pn);
                            if (pn.length > 0) {
                                string dv = (vp[1] == "bool") ? "false" : "0";
                                registerOrUpdateGlobal(pn, vp[1], dv, 0, "Virtual SIM valve pin", "", dv, 0, false, false, pf, "read_write");
                            }
                        }
                    }
                }
                foreach (eb; loadEquipmentBundlesFromDb(g_db)) {
                    JSONValue pj = parseJSON("{}");
                    try { pj = parseJSON(eb.pins_json); } catch (Exception) {}
                    foreach (pk; pinKeysForBundleKind(eb.bundle_kind)) {
                        string tg; bool inv;
                        parseBundlePinSpec(pj, pk, tg, inv);
                        if (tg.length > 0 && getGlobalSlotIndex(tg) < 0) {
                            string pf, pn;
                            splitGlobalPath(tg, pf, pn);
                            if (pn.length > 0) {
                                bool isBoolPin = (pk.length >= 3 && (pk[$ - 3 .. $] == "_do" || pk[$ - 3 .. $] == "_di"));
                                string vt = isBoolPin ? "bool" : "float";
                                string dv = isBoolPin ? "false" : "0";
                                registerOrUpdateGlobal(pn, vt, dv, 0, "Virtual SIM bundle pin", "", dv, 0, false, false, pf, "read_write");
                            }
                        }
                    }
                }
            }
        }
    }

    auto regMotion = (string shortNm, string vt, string defVal, string scopeStr) {
        if (getGlobalSlotIndexStrict("MOTION", shortNm) < 0) {
            registerOrUpdateGlobal(shortNm, vt, defVal, 0, "Simulated Motion Slot", "", defVal, 0, false, false, "MOTION", scopeStr);
        }
    };

    bool[string] seenBuses;
    bool[string] seenAxes;
    char[48] buf = 0;

    foreach (pa; pairs) {
        if (pa.busId !in seenBuses) {
            seenBuses[pa.busId] = true;
            size_t n1 = formatMotionBusShortName(buf, pa.busId, BUS_SUFFIX_BUS_UP);
            regMotion(buf[0 .. n1].idup, "bool", "true", "read_only");
            size_t n2 = formatMotionBusShortName(buf, pa.busId, BUS_SUFFIX_HEARTBEAT);
            regMotion(buf[0 .. n2].idup, "int", "1", "read_only");
            size_t n3 = formatMotionBusShortName(buf, pa.busId, BUS_SUFFIX_SLAVE_COUNT);
            regMotion(buf[0 .. n3].idup, "int", "1", "read_only");
        }
        string key = pa.busId ~ ":" ~ to!string(pa.axIdx);
        if (key in seenAxes) continue;
        seenAxes[key] = true;

        auto mkSfx = (string sfx, string vt, string defVal, string sc) {
            size_t n = formatBusAxisShortName(buf, pa.busId, cast(uint)pa.axIdx, sfx);
            regMotion(buf[0 .. n].idup, vt, defVal, sc);
        };
        mkSfx(AXIS_SUFFIX_MANUAL_LEASE,   "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_ENABLE,         "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_FAULT_RESET,    "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_JOG_FWD,        "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_JOG_REV,        "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_MOVE_ABS,       "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_HOME,           "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_QUICK_STOP,     "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_MODE,           "int",   "3",      "read_write");
        mkSfx(AXIS_SUFFIX_TARGET_POS,     "float", "0",      "read_write");
        mkSfx(AXIS_SUFFIX_JOG_VEL,        "float", "20000",  "read_write");
        mkSfx(AXIS_SUFFIX_PROFILE_VEL,    "float", "50000",  "read_write");
        mkSfx(AXIS_SUFFIX_ACCEL,          "float", "250000", "read_write");
        mkSfx(AXIS_SUFFIX_DECEL,          "float", "250000", "read_write");
        mkSfx(AXIS_SUFFIX_DOUT_MASK,      "int",   "0",      "read_write");
        mkSfx(AXIS_SUFFIX_OUT1_CMD,       "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_OUT2_CMD,       "bool",  "false",  "read_write");
        mkSfx(AXIS_SUFFIX_STATUSWORD,     "int",   "561",    "read_only");
        mkSfx(AXIS_SUFFIX_READY,          "bool",  "true",   "read_only");
        mkSfx(AXIS_SUFFIX_ENABLED,        "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_FAULT,          "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_TARGET_REACHED, "bool",  "true",   "read_only");
        mkSfx(AXIS_SUFFIX_ERROR_CODE,     "int",   "0",      "read_only");
        mkSfx(AXIS_SUFFIX_ACTUAL_POS,     "float", "0",      "read_only");
        mkSfx(AXIS_SUFFIX_ACTUAL_VEL,     "float", "0",      "read_only");
        mkSfx(AXIS_SUFFIX_DIN_MASK,       "int",   "0",      "read_only");
        mkSfx(AXIS_SUFFIX_IN3,            "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_IN4,            "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_IN5,            "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_IN6,            "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_OUT1,           "bool",  "false",  "read_only");
        mkSfx(AXIS_SUFFIX_OUT2,           "bool",  "false",  "read_only");
    }
}

private __gshared bool[MECH_MAX_GLOBALS] g_sim_injected_slots;

bool setSimModeChecked(bool enableSim, bool disarmFirst, out string errMsg, out int httpStatus) {
    errMsg = "";
    httpStatus = 200;
    if (g_mech_shm is null) {
        errMsg = "Shared memory backplane is not initialized";
        httpStatus = 500;
        return false;
    }

    bool curSim = isSimModeActive(g_mech_shm);
    if (curSim == enableSim) {
        if (enableSim) ensureSimMotionSlotsForConfiguredAxes();
        return true;
    }

    import runtime.axis_supervisor : hasAnyArmedSupervisedAxis, disarmAllSupervisedAxes;
    import runtime.equipment_bundles : hasAnyArmedEquipmentBundle, disarmAllEquipmentBundles;
    if (hasAnyArmedSupervisedAxis() || hasAnyArmedEquipmentBundle()) {
        if (!disarmFirst) {
            errMsg = "Cannot toggle SIM_MODE while an axis or equipment bundle is armed. Disarm first or pass disarm_first=true.";
            httpStatus = 409;
            return false;
        }
        disarmAllSupervisedAxes();
        disarmAllEquipmentBundles();
    }

    ulong nowNs = monotonicNs();
    bumpSdkScanResetGen();
    if (enableSim) {
        // Drive physical hardware outputs safe-off BEFORE switching SHM into SIM_DRY_RUN
        import hal.hal_core : halClampPhysicalOutputsSafeForSim;
        import hal.hal_can_i2c : triggerMechIoSafeOff, setMechIoSimSafeHold;
        atomicStore!(MemoryOrder.rel)(g_mech_shm.header.sim_mode, SIM_MODE_DRY_RUN);
        halClampPhysicalOutputsSafeForSim();
        triggerMechIoSafeOff();
        setMechIoSimSafeHold(true);

        ensureSimMotionSlotsForConfiguredAxes();

        g_sim_mutex.lock();
        g_sim_resolved_schema_gen = uint.max;
        for (size_t i = 0; i < MECH_MAX_GLOBALS; ++i) {
            g_sim_injected_slots[i] = false;
        }
        for (size_t i = 0; i < SIM_TOTAL_CHAN_SLOTS; ++i) {
            g_sim_chans[i].seeded        = false;
            g_sim_chans[i].injectedFault = false;
            g_sim_chans[i].injectedErr   = 0;
            g_sim_chans[i].actualVel     = 0.0;
        }
        for (size_t i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            g_sim_valve_plants[i] = SimValvePlantState.init;
        }
        for (size_t i = 0; i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
            g_sim_bundle_plants[i] = SimBundlePlantState.init;
        }
        g_sim_last_step_ns = nowNs;
        g_sim_mutex.unlock();

        stepSimBackplaneIngress(g_mech_shm, nowNs);
        stepSimBackplaneEgress(g_mech_shm, nowNs, 0.001);
        shmPushFlightEvent(&g_mech_shm.flight_ring, nowNs, 0, FLIGHT_EVT_SIM_TOGGLE, 0, 1, -1, 0, 1.0, "SIM_DRY_RUN ON");
    } else {
        // Bumpless SIM_DRY_RUN -> LIVE_HW transition (P0-06):
        // 1) Disarm all axes and force all FSM machines to IDLE
        // 2) Zero all non-retentive DO.*, AO.*, ShmHeader.do_state[], ShmHeader.ao_val[], and virtual injected inputs
        // 3) Clear AXIS.*.{Enable,JogFwd,JogRev,MoveAbs,MoveRel,NudgeDelta,TargetVel,Mode}
        // 4) Mark MOTION.* slots GVL_QUALITY_STALE until real bus sidecars refresh them
        import runtime.control_plane : resetAllFsmMachinesToIdleNogc;
        import hal.hal_core : g_hal_do_dirty_mask, g_hal_ao_dirty_mask, g_io_points, g_hal_mutex;
        import hal.hal_can_i2c : setMechIoSimSafeHold;
        import core.atomic : atomicExchange;
        import std.string : indexOf, endsWith;

        disarmAllSupervisedAxes();
        disarmAllEquipmentBundles();
        resetAllFsmMachinesToIdleNogc(g_mech_shm, nowNs);

        for (size_t ch = 0; ch < 64; ++ch) g_mech_shm.header.do_state[ch] = 0;
        for (size_t ch = 0; ch < 29; ++ch) g_mech_shm.header.ao_val[ch]   = 0.0;
        atomicExchange(&g_hal_do_dirty_mask, 0UL);
        atomicExchange(&g_hal_ao_dirty_mask, 0U);

        bool[string] halOutMirrors;
        if (g_hal_mutex !is null) {
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_io_points.length; ++i) {
                    bool isOut = (g_io_points[i].direction == "OUT" || g_io_points[i].io_type == "DO" || g_io_points[i].io_type == "AO");
                    if (isOut) {
                        g_io_points[i].state = 0;
                        g_io_points[i].analog_value = 0.0;
                        string mNorm = normalizeCanonicalGlobalRef(g_io_points[i].mirror_global).toUpper();
                        if (mNorm.length > 0) halOutMirrors[mNorm] = true;
                    }
                }
            }
        }

        uint nGlob = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.num_globals);
        if (nGlob > MECH_MAX_GLOBALS) nGlob = MECH_MAX_GLOBALS;
        for (uint si = 0; si < nGlob; ++si) {
            ShmVarSlot* sl = &g_mech_shm.globals[si];
            string fam = readFixedStr(sl.family).strip().toUpper();
            string nm  = readFixedStr(sl.name).strip();
            string up  = nm.toUpper();
            string fullUp = (fam.length > 0 && fam != "GENERAL") ? (fam ~ "." ~ up) : up;

            bool isInjected = g_sim_injected_slots[si];
            g_sim_injected_slots[si] = false;

            bool isDoOrAo = (fam == "DO" || fam == "AO" || up.startsWith("DO.") || up.startsWith("AO.") ||
                             up.startsWith("DO_") || up.startsWith("AO_") || (fullUp in halOutMirrors) !is null);

            if ((isDoOrAo || isInjected) && sl.persistent == 0) {
                shmBeginSlotWrite(sl);
                sl.int_val = 0;
                sl.num_val = 0.0;
                shmCopyFixedStr(sl.str_val, (sl.var_type == GVL_TYPE_BOOL) ? "false" : "0");
                sl.updated_ns = nowNs;
                shmEndSlotWrite(sl);
                continue;
            }

            if (fam == "AXIS") {
                auto dot = up.indexOf(".");
                if (dot > 0 && cast(size_t)(dot + 1) < up.length) {
                    string sfx = up[cast(size_t)(dot + 1) .. $];
                    if (sfx == "ENABLE" || sfx == "JOGFWD" || sfx == "JOGREV" ||
                        sfx == "MOVEABS" || sfx == "MOVEREL" || sfx == "NUDGEDELTA" ||
                        sfx == "TARGETVEL" || sfx == "MODE") {
                        shmBeginSlotWrite(sl);
                        sl.int_val = 0;
                        sl.num_val = 0.0;
                        shmCopyFixedStr(sl.str_val, (sl.var_type == GVL_TYPE_BOOL) ? "false" : "0");
                        sl.updated_ns = nowNs;
                        shmEndSlotWrite(sl);
                    }
                }
            } else if (fam == "CYL" || fam == "MOVER" || fam == "LOOP") {
                auto dot = up.indexOf(".");
                if (dot > 0 && cast(size_t)(dot + 1) < up.length) {
                    string sfx = up[cast(size_t)(dot + 1) .. $];
                    if ((fam == "CYL"   && (sfx == "CMDEXTEND" || sfx == "CMDRETRACT")) ||
                        (fam == "MOVER" && sfx == "CMDRUN") ||
                        (fam == "LOOP"  && (sfx == "ENABLE" || sfx == "OUTPUTPCT"))) {
                        shmBeginSlotWrite(sl);
                        sl.int_val = 0;
                        sl.num_val = 0.0;
                        shmCopyFixedStr(sl.str_val, (sl.var_type == GVL_TYPE_BOOL) ? "false" : "0");
                        sl.updated_ns = nowNs;
                        shmEndSlotWrite(sl);
                    }
                }
            } else if (fam == "MOTION") {
                shmBeginSlotWrite(sl);
                if (up.endsWith(".ENABLE") || up.endsWith(".JOGFWD") || up.endsWith(".JOGREV") ||
                    up.endsWith(".MOVEABS") || up.endsWith(".MOVEREL") || up.endsWith(".HOME") ||
                    up.endsWith(".BUSUP") || up == "ECAT.BUSUP") {
                    sl.int_val = 0;
                    sl.num_val = 0.0;
                    shmCopyFixedStr(sl.str_val, (sl.var_type == GVL_TYPE_BOOL) ? "false" : "0");
                }
                sl.quality = GVL_QUALITY_STALE;
                shmEndSlotWrite(sl);
            }
        }

        g_sim_mutex.lock();
        for (size_t i = 0; i < SIM_TOTAL_CHAN_SLOTS; ++i) {
            g_sim_chans[i].seeded        = false;
            g_sim_chans[i].injectedFault = false;
            g_sim_chans[i].injectedErr   = 0;
            g_sim_chans[i].actualVel     = 0.0;
        }
        for (size_t i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            g_sim_valve_plants[i] = SimValvePlantState.init;
        }
        for (size_t i = 0; i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
            g_sim_bundle_plants[i] = SimBundlePlantState.init;
        }
        g_sim_mutex.unlock();

        atomicStore!(MemoryOrder.rel)(g_mech_shm.header.sim_mode, SIM_MODE_LIVE_HW);
        setMechIoSimSafeHold(false);
        shmPushFlightEvent(&g_mech_shm.flight_ring, nowNs, 0, FLIGHT_EVT_SIM_TOGGLE, 1, 0, -1, 0, 0.0, "LIVE_HW ON");
    }
    return true;
}

void clearAllSimInjections() nothrow @nogc {
    g_sim_mutex.lock();
    scope(exit) g_sim_mutex.unlock();
    memset(g_sim_injected_slots.ptr, 0, g_sim_injected_slots.sizeof);
    if (g_mech_shm !is null) {
        uint nG = g_mech_shm.header.num_globals;
        if (nG > MECH_MAX_GLOBALS) nG = cast(uint)MECH_MAX_GLOBALS;
        for (uint i = 0; i < nG; ++i) {
            auto slot = &g_mech_shm.globals[i];
            if (slot.quality != GVL_QUALITY_GOOD) {
                shmBeginSlotWrite(slot);
                slot.quality = GVL_QUALITY_GOOD;
                shmEndSlotWrite(slot);
            }
        }
    }
}

/// Inject a virtual DI, AI, E-stop, or drive fault signal into `/dev/shm/mech_gvl` while `SIM_MODE == 1`.
bool injectSimSignal(string rawTag, JSONValue valJson, out string errMsg, out int outSlotIdx, string qualityOverride = "") {
    errMsg = "";
    outSlotIdx = -1;
    if (g_mech_shm is null) {
        errMsg = "Shared memory backplane unavailable";
        return false;
    }
    if (!isSimModeActive(g_mech_shm)) {
        errMsg = "Signal injection is only permitted when SIM_MODE (SIM DRY-RUN) is active";
        return false;
    }
    string cleanTag = rawTag.strip();
    if (cleanTag.length == 0) {
        errMsg = "Missing 'tag' name";
        return false;
    }

    // Support virtual drive fault injection via synthetic tag "SIM.AXIS0.Fault"
    string upTag = cleanTag.toUpper();
    if (upTag.startsWith("SIM.AXIS") && upTag.length >= 14) {
        int aIdx = cleanTag[8] - '0';
        if (aIdx >= 0 && aIdx < 8) {
            bool faultOn = (valJson.type == JSONType.true_) ||
                           (valJson.type == JSONType.integer && valJson.integer != 0) ||
                           (valJson.type == JSONType.float_ && valJson.floating != 0.0);
            int errCode = (valJson.type == JSONType.integer && valJson.integer > 1) ? cast(int)valJson.integer : 0x7305;
            g_sim_mutex.lock();
            g_sim_chans[aIdx].injectedFault = faultOn;
            g_sim_chans[aIdx].injectedErr   = faultOn ? errCode : 0;
            g_sim_mutex.unlock();
            return true;
        }
    }

    int idx = getGlobalSlotIndex(cleanTag);
    if (idx < 0) {
        string fam, nm;
        splitGlobalPath(cleanTag, fam, nm);
        if (nm.length == 0) {
            errMsg = "Invalid tag path: " ~ cleanTag;
            return false;
        }
        string vt = "bool";
        string initStr = "false";
        if (valJson.type == JSONType.float_) {
            vt = "float";
            initStr = "0";
        } else if (valJson.type == JSONType.integer && valJson.integer != 0 && valJson.integer != 1) {
            vt = "int";
            initStr = "0";
        } else if (valJson.type == JSONType.string) {
            string s = valJson.str.strip().toLower();
            if (s != "true" && s != "false" && s != "0" && s != "1") {
                try {
                    double d = s.to!double;
                    cast(void)d;
                    vt = "float";
                    initStr = "0";
                } catch (Exception) {
                    vt = "str";
                    initStr = "";
                }
            }
        }
        idx = registerOrUpdateGlobal(nm, vt, initStr, 0, "Virtual SIM signal", "", initStr, 0, false, false, fam, "read_write");
        if (idx < 0) {
            errMsg = "Failed to allocate SHM slot for " ~ cleanTag;
            return false;
        }
    }

    outSlotIdx = idx;
    auto slot = &g_mech_shm.globals[idx];
    ulong nowNs = monotonicNs();

    double fVal = 0.0;
    long   iVal = 0;
    string sVal = "0";
    if (valJson.type == JSONType.true_) {
        fVal = 1.0; iVal = 1; sVal = "true";
    } else if (valJson.type == JSONType.false_) {
        fVal = 0.0; iVal = 0; sVal = "false";
    } else if (valJson.type == JSONType.integer) {
        iVal = valJson.integer;
        fVal = cast(double)iVal;
        sVal = (slot.var_type == GVL_TYPE_BOOL) ? (iVal != 0 ? "true" : "false") : to!string(iVal);
    } else if (valJson.type == JSONType.uinteger) {
        iVal = cast(long)valJson.uinteger;
        fVal = cast(double)iVal;
        sVal = (slot.var_type == GVL_TYPE_BOOL) ? (iVal != 0 ? "true" : "false") : to!string(iVal);
    } else if (valJson.type == JSONType.float_) {
        fVal = isFinite(valJson.floating) ? valJson.floating : 0.0;
        iVal = simSafeLong(fVal);
        sVal = (slot.var_type == GVL_TYPE_BOOL) ? (fVal != 0.0 ? "true" : "false") : to!string(fVal);
    } else if (valJson.type == JSONType.string) {
        string raw = valJson.str.strip();
        string low = raw.toLower();
        if (low == "true" || low == "on" || low == "yes") {
            fVal = 1.0; iVal = 1; sVal = "true";
        } else if (low == "false" || low == "off" || low == "no") {
            fVal = 0.0; iVal = 0; sVal = "false";
        } else {
            try {
                fVal = raw.to!double;
                if (!isFinite(fVal)) fVal = 0.0;
                iVal = simSafeLong(fVal);
            } catch (Exception) {
                fVal = 0.0; iVal = 0;
            }
            sVal = (slot.var_type == GVL_TYPE_BOOL) ? (iVal != 0 ? "true" : "false") : raw;
        }
    }

    shmBeginSlotWrite(slot);
    if (slot.var_type == GVL_TYPE_BOOL) {
        bool b = (iVal != 0 || fabs(fVal) > 1e-9);
        slot.int_val = b ? 1 : 0;
        slot.num_val = b ? 1.0 : 0.0;
        shmCopyFixedStr(slot.str_val, b ? "true" : "false");
    } else if (slot.var_type == GVL_TYPE_INT) {
        slot.int_val = iVal;
        slot.num_val = cast(double)iVal;
        shmCopyFixedStr(slot.str_val, sVal);
    } else if (slot.var_type == GVL_TYPE_FLOAT) {
        slot.num_val = fVal;
        slot.int_val = iVal;
        shmCopyFixedStr(slot.str_val, sVal);
    } else {
        slot.num_val = fVal;
        slot.int_val = iVal;
        shmCopyFixedStr(slot.str_val, sVal);
    }
    ubyte qVal = GVL_QUALITY_GOOD;
    string qUp = qualityOverride.strip().toUpper();
    if (qUp == "STALE") qVal = GVL_QUALITY_STALE;
    else if (qUp == "FAULT") qVal = GVL_QUALITY_FAULT;

    slot.quality    = qVal;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
    if (idx >= 0 && idx < cast(int)MECH_MAX_GLOBALS) {
        g_sim_injected_slots[idx] = true;
    }
    return true;
}
