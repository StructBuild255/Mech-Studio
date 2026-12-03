module runtime.axis_supervisor;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicFence, cas, MemoryOrder;
import core.volatile : volatileLoad;
import core.stdc.math : fabs, llround;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.string : strip, toUpper, toLower, toStringz, fromStringz, indexOf;

import shm_layout;
import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText, getSysKv, setSysKv, g_families, FamilyDef;
import runtime.so_compiler : g_block_mutex;
import runtime.sdk_codegen : sanitizeFamilyIdent;
import runtime.rt_sync : RtPiMutex;
import mech.abi.motion;

extern(C) int sched_yield() nothrow @nogc;

// ============================================================================
// Declarative Setpoint-Chasing Axis Supervisor (g.AXIS.<NAME>)
// Zero PLCopen rising-edge boilerplate, zero CNC/G-code planners, and strictly
// @nogc nothrow inside cyclic ingress() / egress() scan passes.
// ============================================================================

enum AxisMode : int {
    Disabled      = 0,
    PositionChase = 1,
    VelocityChase = 2,
    HomeSearch    = 3,
}

enum PullInState : ubyte {
    Idle         = 0,
    Overshooting = 1,
    PullingIn    = 2,
}

enum HomeState : ubyte {
    Idle      = 0,
    SeekFast  = 1,
    BackOff   = 2,
    LatchSlow = 3,
    Done      = 4,
}

enum AxisDriveMode : ubyte {
    Cia402      = 0,
    Valve2Coil  = 1,
    ValvePropAo = 2,
    MotorPwmDir = 3,
}

enum size_t MAX_SUPERVISED_AXES            = 16;
enum int    AXIS_FAULT_COMM_LOSS           = 0xFF01;
enum int    AXIS_FAULT_SHM_DEAD_WRITER     = 0xFF08;
enum int    AXIS_FAULT_RT_REQUIREMENTS     = 0xFF09;
enum int    AXIS_FAULT_NATIVE_MEM_TRAP     = 0xFF0A;
enum int    AXIS_FAULT_MASTER_AXIS         = 0xFF20;
enum int    AXIS_FAULT_VALVE_STALL         = 0xFF30;
enum int    AXIS_FAULT_FEEDBACK_STALE      = 0xFF31;
enum int    AXIS_FAULT_MOTOR_SLIP          = 0xFF32;
enum int    AXIS_FAULT_MOTOR_RUNAWAY       = 0xFF33;
enum int    AXIS_FAULT_SENSOR_CHATTER      = 0xFF34;

static immutable string[26] AXIS_BLACKBOARD_SUFFIXES = [
    "Enable","FaultReset","ManualLease","Mode","TargetPos","TargetVel",
    "ProfileVel","ProfileAccel","ProfileDecel","NudgeDelta",
    "JogFwd","JogRev","MoveAbs",
    "ActualPos","ActualVel","AtTarget","InPos","IsBusy","IsEnabled","IsHomed",
    "IsFaulted","FaultCode","HomeSwitch","LimNeg","LimPos","EStop"
];

string normalizeAxisDriveModeStr(string raw) pure nothrow @safe {
    if (raw.length == 0) return "CIA402";
    char[24] up = 0;
    size_t n = 0;
    foreach (char c; raw) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (n >= up.length) break;
        up[n++] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    const(char)[] s = up[0 .. n];
    if (s == "VALVE_2COIL" || s == "VALVE2COIL" || s == "2COIL") return "VALVE_2COIL";
    if (s == "VALVE_PROP_AO" || s == "VALVEPROPAO" || s == "PROP_AO") return "VALVE_PROP_AO";
    if (s == "MOTOR_PWM_DIR" || s == "MOTORPWMDIR" || s == "PWM_DIR" || s == "DC_PWM") return "MOTOR_PWM_DIR";
    return "CIA402";
}

AxisDriveMode parseAxisDriveModeEnum(string raw) pure nothrow @safe {
    string m = normalizeAxisDriveModeStr(raw);
    if (m == "VALVE_2COIL")   return AxisDriveMode.Valve2Coil;
    if (m == "VALVE_PROP_AO") return AxisDriveMode.ValvePropAo;
    if (m == "MOTOR_PWM_DIR") return AxisDriveMode.MotorPwmDir;
    return AxisDriveMode.Cia402;
}

struct AxisConfigRow {
    // Identity & Channel
    string name             = "BACKSTOP";
    int    enabled_cfg      = 1;
    int    motion_axis_idx  = 0;
    string units            = "in";
    // Kinematic Scaling
    double pulses_per_unit  = 10000.0;
    int    invert_dir       = 0;
    double in_pos_deadband  = 0.002;
    // Single-Direction Backlash Pull-In
    int    pull_in_dir      = 0;
    double pull_in_dist     = 0.25;
    // Soft Travel Envelope & Dynamic Ceilings
    double soft_min         = 0.0;
    double soft_max         = 96.0;
    double default_vel      = 2.0;
    double max_vel          = 10.0;
    double default_accel    = 10.0;
    double max_accel        = 50.0;
    double default_decel    = 10.0;
    double max_decel        = 50.0;
    // Cross-Bus Hardware Limit Pin Bindings
    string pin_home_tag     = "";
    int    pin_home_invert  = 0;
    string pin_lim_neg_tag  = "";
    int    pin_lim_neg_invert = 0;
    string pin_lim_pos_tag  = "";
    int    pin_lim_pos_invert = 0;
    string pin_estop_tag    = "";
    int    pin_estop_invert = 0;
    // Homing Configuration
    int    require_homing   = 0;
    int    home_dir         = -1;
    double home_search_vel  = 0.75;
    double home_latch_vel   = 0.15;
    double home_offset      = 0.0;
    // Mechanical Ratio Calculator & Drive Metadata (v1.3.0 Patchbay)
    double drive_steps_per_rev = 10000.0;
    double gear_ratio_num      = 1.0;
    double gear_ratio_den      = 1.0;
    double lead_per_rev        = 1.0;
    int    motor_current_ma    = 0;
    int    mech_calc_enabled   = 0;
    // Wave 2 Multi-Bus & Electronic Gearing (Master-Slave Ratio)
    string bus_id              = "ECAT";
    string follow_master_axis  = "";
    double follow_ratio_num    = 1.0;
    double follow_ratio_den    = 1.0;
    // Wave 2.3 Cross-Bus Fluid-Valve + Linear Encoder Modes
    string drive_mode          = "CIA402";
    string pos_feedback_tag    = "";
    double pos_feedback_scale  = 1.0;
    double pos_feedback_offset = 0.0;
    string extend_out_tag      = "";
    string retract_out_tag     = "";
    string fast_out_tag        = "";
    string prop_out_tag        = "";
    double in_pos_band         = 0.015;
    double approach_window     = 0.250;
    int    stall_timeout_ms    = 2000;
    double prop_kp             = 25.0;
    // Wave 2.4 Single-Writer Ownership & Uncoupled MOTOR_PWM_DIR Linear Axis Mode
    string owner_block         = "";
    string pwm_out_tag         = "";
    string fwd_out_tag         = "";
    string rev_out_tag         = "";
    string brake_out_tag       = "";
    double min_pwm_pct         = 12.0;
    double max_pwm_pct         = 100.0;
    int    dir_deadtime_ms     = 25;
}

/// Deterministic Mechanical Ratio Calculator:
/// `pulses_per_unit = (drive_steps_per_rev * (gear_ratio_num / gear_ratio_den)) / lead_per_rev`
/// Rejects NaN, Inf, or `<= 0` on any factor or denominator.
bool computeMechanicalPulsesPerUnit(
    double driveStepsPerRev,
    double gearRatioNum,
    double gearRatioDen,
    double leadPerRev,
    out double outPulsesPerUnit,
    out string errMsg
) pure nothrow @safe {
    outPulsesPerUnit = 0.0;
    errMsg = "";
    if (!supIsFinite(driveStepsPerRev) || driveStepsPerRev <= 0.0) {
        errMsg = "drive_steps_per_rev must be > 0";
        return false;
    }
    if (!supIsFinite(gearRatioNum) || gearRatioNum <= 0.0) {
        errMsg = "gear_ratio_num must be > 0";
        return false;
    }
    if (!supIsFinite(gearRatioDen) || gearRatioDen <= 0.0) {
        errMsg = "gear_ratio_den must be > 0";
        return false;
    }
    if (!supIsFinite(leadPerRev) || leadPerRev <= 0.0) {
        errMsg = "lead_per_rev must be > 0";
        return false;
    }
    double ppu = (driveStepsPerRev * (gearRatioNum / gearRatioDen)) / leadPerRev;
    if (!supIsFinite(ppu) || ppu <= 1e-9) {
        errMsg = "computed pulses_per_unit must be finite and > 0";
        return false;
    }
    outPulsesPerUnit = ppu;
    return true;
}

/// Pre-allocated fixed-size configuration record (zero heap slices on the RT path).
struct AxisConfigFixed {
    char[48] name = 0;
    size_t   nameLen = 0;
    bool     enabled_cfg = true;
    int      motion_axis_idx = 0;
    char[16] units = 0;

    double pulses_per_unit = 10000.0;
    int    invert_dir      = 0;
    double in_pos_deadband = 0.002;

    int    pull_in_dir     = 0;
    double pull_in_dist    = 0.25;

    double soft_min        = 0.0;
    double soft_max        = 96.0;
    double default_vel     = 2.0;
    double max_vel         = 10.0;
    double default_accel   = 10.0;
    double max_accel       = 50.0;
    double default_decel   = 10.0;
    double max_decel       = 50.0;

    char[80] pin_home_ref     = 0;
    size_t   pin_home_len     = 0;
    bool     pin_home_invert  = false;

    char[80] pin_lim_neg_ref  = 0;
    size_t   pin_lim_neg_len  = 0;
    bool     pin_lim_neg_invert = false;

    char[80] pin_lim_pos_ref  = 0;
    size_t   pin_lim_pos_len  = 0;
    bool     pin_lim_pos_invert = false;

    char[80] pin_estop_ref    = 0;
    size_t   pin_estop_len    = 0;
    bool     pin_estop_invert = false;

    bool   require_homing  = false;
    int    home_dir        = -1;
    double home_search_vel = 0.75;
    double home_latch_vel  = 0.15;
    double home_offset     = 0.0;

    char[16] bus_id            = 0;
    size_t   bus_id_len        = 0;
    char[48] follow_master     = 0;
    size_t   follow_master_len = 0;
    double   follow_ratio_num  = 1.0;
    double   follow_ratio_den  = 1.0;

    AxisDriveMode drive_mode          = AxisDriveMode.Cia402;
    char[80]      pos_feedback_ref    = 0;
    size_t        pos_feedback_len    = 0;
    double        pos_feedback_scale  = 1.0;
    double        pos_feedback_offset = 0.0;
    char[80]      extend_out_ref      = 0;
    size_t        extend_out_len      = 0;
    char[80]      retract_out_ref     = 0;
    size_t        retract_out_len     = 0;
    char[80]      fast_out_ref        = 0;
    size_t        fast_out_len        = 0;
    char[80]      prop_out_ref        = 0;
    size_t        prop_out_len        = 0;
    double        in_pos_band         = 0.015;
    double        approach_window     = 0.250;
    int           stall_timeout_ms    = 2000;
    double        prop_kp             = 25.0;
    char[80]      pwm_out_ref         = 0;
    size_t        pwm_out_len         = 0;
    char[80]      fwd_out_ref         = 0;
    size_t        fwd_out_len         = 0;
    char[80]      rev_out_ref         = 0;
    size_t        rev_out_len         = 0;
    char[80]      brake_out_ref       = 0;
    size_t        brake_out_len       = 0;
    double        min_pwm_pct         = 12.0;
    double        max_pwm_pct         = 100.0;
    int           dir_deadtime_ms     = 25;
}

/// Direct slot indices for underlying `g.MOTION.AXIS<idx>.*` channel.
struct MotionChannelSlots {
    int sEcatBusUp      = -1;
    int sEcatHeartbeat  = -1;
    int sEcatSlaveCount = -1;
    int sManualLease    = -1;
    int sEnable         = -1;
    int sFaultReset     = -1;
    int sJogFwd         = -1;
    int sJogRev         = -1;
    int sMoveAbs        = -1;
    int sHome           = -1;
    int sQuickStop      = -1;
    int sMode           = -1;
    int sTargetPos      = -1;
    int sJogVel         = -1;
    int sProfileVel     = -1;
    int sAccel          = -1;
    int sDecel          = -1;

    int sStatusword     = -1;
    int sReady          = -1;
    int sEnabled        = -1;
    int sFault          = -1;
    int sTargetReached  = -1;
    int sErrorCode      = -1;
    int sActualPos      = -1;
    int sActualVel      = -1;
}

/// Direct slot indices for `g.AXIS.<NAME>.*` blackboard slots.
struct AxisBlackboardSlots {
    // 13 Writable Command / Setpoint Fields
    int sEnable       = -1;
    int sFaultReset   = -1;
    int sManualLease  = -1;
    int sMode         = -1;
    int sTargetPos    = -1;
    int sTargetVel    = -1;
    int sProfileVel   = -1;
    int sProfileAccel = -1;
    int sProfileDecel = -1;
    int sNudgeDelta   = -1;
    int sJogFwd       = -1;
    int sJogRev       = -1;
    int sMoveAbs      = -1;

    // 13 Read-Only Telemetry Fields
    int sActualPos    = -1;
    int sActualVel    = -1;
    int sAtTarget     = -1;
    int sInPos        = -1;
    int sIsBusy       = -1;
    int sIsEnabled    = -1;
    int sIsHomed      = -1;
    int sIsFaulted    = -1;
    int sFaultCode    = -1;
    int sHomeSwitch   = -1;
    int sLimNeg       = -1;
    int sLimPos       = -1;
    int sEStop        = -1;
}

struct AxisPinSlots {
    int sPinHome     = -1;
    int sPinLimNeg   = -1;
    int sPinLimPos   = -1;
    int sPinEStop    = -1;
    int sPosFeedback = -1;
    int sExtendOut   = -1;
    int sRetractOut  = -1;
    int sFastOut     = -1;
    int sPropOut     = -1;
    int sPwmOut      = -1;
    int sFwdOut      = -1;
    int sRevOut      = -1;
    int sBrakeOut    = -1;
}

struct SupervisedAxis {
    AxisConfigFixed     cfg;
    MotionChannelSlots  mot;
    AxisBlackboardSlots ax;
    AxisPinSlots        pins;
    uint                resolvedSchemaGen = uint.max;
    const(void)*        resolvedShmPtr    = null;

    // Runtime state (pre-allocated, strictly @nogc nothrow)
    double      zeroPulseOffset          = 0.0;
    PullInState pullInState              = PullInState.Idle;
    HomeState   homeState                = HomeState.Idle;
    int         homeSettleScans          = 0;
    bool        isHomed                  = false;
    bool        supervisorEngaged        = false;
    bool        hasGoalTarget            = false;
    double      goalTargetPos            = 0.0;
    double      overshootTargetPos       = 0.0;
    bool        hasDispatchedPulseTarget = false;
    long        lastDispatchedPulses     = 0;
    int         lastMotionMode           = 0;
    int         prevCmdMode              = 0;

    // IEC 60204-1 Fieldbus Auto-Recovery, Heartbeat Lease & Slave Reboot Homing Guards
    bool        prevBusUp                = false;
    bool        hasSeenBusUp             = false;
    bool        hasSeenEcatHeartbeat     = false;
    bool        wasArmed                 = false;
    bool        commFaultLatched         = false;
    bool        prevAxisFaultReset       = false;
    bool        prevMotFaultReset        = false;
    bool        prevManualLease          = false;
    uint        lastSeenBootGen          = 0;
    bool        hasSeenBootGen           = false;
    uint        lastSeenDisarmGen        = 0;
    bool        hasSeenDisarmGen         = false;
    uint        lastSeenPackedTxGen      = 0;

    // Clutched Electronic Gearing (FollowAxis) & Master Fault Propagation
    bool        gearClutchEngaged        = false;
    bool        gearMasterSawEnabled     = false;
    double      gearMasterAnchorPos      = 0.0;
    double      gearSlaveAnchorPos       = 0.0;
    double      gearLastCmdPos           = 0.0;
    bool        masterFaultLatched       = false;
    uint        gearMasterBootGen        = 0;
    bool        gearHasMasterBoot        = false;
    ulong       lastEgressNs             = 0;
    ulong       lastMasterPosSampleNs    = 0;

    // Wave 2.3 Cross-Bus Valve + Linear Encoder Supervision State
    bool        valveArmed               = false;
    bool        prevValveCmdEnable       = false;
    bool        stallFaultLatched        = false;
    bool        feedbackFaultLatched     = false;
    bool        slipFaultLatched         = false;
    bool        runawayFaultLatched      = false;
    bool        chatterFaultLatched      = false;

    // Contact-bounce holdoff & 500 Hz chatter fault detector (@nogc pre-allocated)
    ubyte       limNegHoldScans          = 0;
    ubyte       limPosHoldScans          = 0;
    ubyte       homeStableHighScans      = 0;
    ubyte       homeStableLowScans       = 4;
    bool        homeFiltered             = false;
    bool        prevRawHomeSw            = false;
    bool        prevRawLimNeg            = false;
    bool        prevRawLimPos            = false;
    bool        hasSwitchHistory         = false;
    ubyte       switchEdgeWindowScans    = 0;
    ubyte       switchEdgeCount          = 0;
    bool        stallActive              = false;
    int         stallDir                 = 0;
    double      stallBestPos             = 0.0;
    ulong       stallLastProgressNs      = 0;
    bool        hasPrevValvePos          = false;
    double      prevValvePos             = 0.0;
    double      prevValveVel             = 0.0;
    ulong       prevValvePosNs           = 0;
    int         activeMotorDir           = 0;
    ulong       dirDeadtimeUntilNs       = 0;
}

struct ValveAxisSimSnap {
    bool          used          = false;
    AxisDriveMode driveMode     = AxisDriveMode.Cia402;
    char[80]      fbRef         = 0;
    size_t        fbLen         = 0;
    double        fbScale       = 1.0;
    double        fbOffset      = 0.0;
    int           invertDir     = 0;
    char[80]      extRef        = 0;
    size_t        extLen        = 0;
    char[80]      retRef        = 0;
    size_t        retLen        = 0;
    char[80]      fastRef       = 0;
    size_t        fastLen       = 0;
    char[80]      propRef       = 0;
    size_t        propLen       = 0;
    char[80]      pwmRef        = 0;
    size_t        pwmLen        = 0;
    char[80]      fwdRef        = 0;
    size_t        fwdLen        = 0;
    char[80]      revRef        = 0;
    size_t        revLen        = 0;
    char[80]      brakeRef      = 0;
    size_t        brakeLen      = 0;
    double        minPwmPct     = 12.0;
    double        maxPwmPct     = 100.0;
    double        maxVel        = 10.0;
    double        defaultVel    = 2.0;
    double        homeLatchVel  = 0.15;
    double        softMin       = 0.0;
    double        softMax       = 96.0;
}

struct AxisMotionBindingSnap {
    bool     used       = false;
    char[48] name       = 0;
    size_t   nameLen    = 0;
    char[16] busId      = 0;
    size_t   busLen     = 0;
    int      motionIdx  = -1;
}

private __gshared RtPiMutex g_axis_sup_mutex;
private __gshared SupervisedAxis[MAX_SUPERVISED_AXES] g_supervised_axes;
private __gshared uint g_supervised_axis_count = 0;
private shared uint g_sup_binding_seq = 0;
private __gshared AxisMotionBindingSnap[MAX_SUPERVISED_AXES] g_sup_binding_snaps;
private shared uint g_valve_sim_snap_seq = 0;
private __gshared ValveAxisSimSnap[MAX_SUPERVISED_AXES] g_valve_sim_snaps;

uint readValveAxisSimSnapsNogc(ref ValveAxisSimSnap[MAX_SUPERVISED_AXES] outArr) nothrow @nogc {
    for (int retry = 0; retry < 8; ++retry) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_valve_sim_snap_seq);
        if ((s1 & 1U) != 0U) continue;
        uint cnt = 0;
        for (size_t i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            outArr[i] = g_valve_sim_snaps[i];
            if (outArr[i].used) cnt = cast(uint)(i + 1);
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_valve_sim_snap_seq);
        if (s1 == s2) return cnt;
    }
    return 0;
}

bool getSupervisedAxisMotionBindingNogc(
    const(char)[] axisName,
    ref char[16] outBusId,
    out size_t outBusLen,
    out int outMotionIdx
) nothrow @nogc {
    outBusLen = 0;
    outMotionIdx = -1;
    if (axisName.length == 0) return false;
    for (int retry = 0; retry < 8; ++retry) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_sup_binding_seq);
        if ((s1 & 1U) != 0U) continue;
        bool found = false;
        char[16] tmpBus = 0;
        size_t tmpLen = 0;
        int tmpIdx = -1;
        for (size_t i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            if (!g_sup_binding_snaps[i].used) continue;
            const(char)[] nm = g_sup_binding_snaps[i].name[0 .. g_sup_binding_snaps[i].nameLen];
            if (shmAsciiEqualsCI(nm, axisName)) {
                tmpLen = g_sup_binding_snaps[i].busLen;
                if (tmpLen > 0) memcpy(tmpBus.ptr, g_sup_binding_snaps[i].busId.ptr, tmpLen);
                tmpIdx = g_sup_binding_snaps[i].motionIdx;
                found = true;
                break;
            }
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_sup_binding_seq);
        if (s1 == s2) {
            if (!found) return false;
            outBusId = tmpBus;
            outBusLen = tmpLen;
            outMotionIdx = tmpIdx;
            return true;
        }
    }
    return false;
}

private void acquireAxisSupLock() nothrow @nogc {
    g_axis_sup_mutex.lock();
}

private void releaseAxisSupLock() nothrow @nogc {
    g_axis_sup_mutex.unlock();
}

package void lockAxisSupervisor() nothrow @nogc {
    acquireAxisSupLock();
}

package void unlockAxisSupervisor() nothrow @nogc {
    releaseAxisSupLock();
}

package bool axisSupLockHasPrioInherit() nothrow @nogc {
    return g_axis_sup_mutex.hasPriorityInheritance();
}

bool hasAnyArmedSupervisedAxis() nothrow @nogc {
    MechShmLayout* shm = g_mech_shm;
    if (shm is null) return false;
    acquireAxisSupLock();
    scope(exit) releaseAxisSupLock();
    uint count = g_supervised_axis_count;
    if (count > MAX_SUPERVISED_AXES) count = cast(uint)MAX_SUPERVISED_AXES;
    for (uint i = 0; i < count; ++i) {
        auto sa = &g_supervised_axes[i];
        if (!sa.cfg.enabled_cfg || (sa.cfg.drive_mode == AxisDriveMode.Cia402 && sa.cfg.motion_axis_idx < 0)) continue;
        refreshAxisSlotsIfSchemaChanged(shm, *sa);
        if (sa.valveArmed || supReadBool(shm, sa.ax.sEnable) || supReadBool(shm, sa.ax.sIsEnabled) ||
            supReadBool(shm, sa.mot.sEnable) || supReadBool(shm, sa.mot.sEnabled)) {
            return true;
        }
    }
    return false;
}

void disarmAllSupervisedAxes() nothrow @nogc {
    MechShmLayout* shm = g_mech_shm;
    if (shm is null) return;
    acquireAxisSupLock();
    scope(exit) releaseAxisSupLock();
    ulong nowNs = monotonicNs();
    uint count = g_supervised_axis_count;
    if (count > MAX_SUPERVISED_AXES) count = cast(uint)MAX_SUPERVISED_AXES;
    for (uint i = 0; i < count; ++i) {
        auto sa = &g_supervised_axes[i];
        refreshAxisSlotsIfSchemaChanged(shm, *sa);
        supWriteBool(shm, sa.ax.sEnable,     false, nowNs);
        supWriteInt (shm, sa.ax.sMode,       AxisMode.Disabled, nowNs);
        supWriteBool(shm, sa.ax.sJogFwd,     false, nowNs);
        supWriteBool(shm, sa.ax.sJogRev,     false, nowNs);
        supWriteBool(shm, sa.ax.sMoveAbs,    false, nowNs);
        supWriteBool(shm, sa.ax.sIsEnabled,  false, nowNs);
        supWriteBool(shm, sa.mot.sEnable,    false, nowNs);
        supWriteBool(shm, sa.mot.sJogFwd,    false, nowNs);
        supWriteBool(shm, sa.mot.sJogRev,    false, nowNs);
        supWriteBool(shm, sa.mot.sMoveAbs,   false, nowNs);
        supWriteBool(shm, sa.mot.sHome,      false, nowNs);
        if (sa.cfg.drive_mode != AxisDriveMode.Cia402) {
            if (sa.pins.sExtendOut  >= 0) supWriteBool (shm, sa.pins.sExtendOut,  false, nowNs);
            if (sa.pins.sRetractOut >= 0) supWriteBool (shm, sa.pins.sRetractOut, false, nowNs);
            if (sa.pins.sFastOut    >= 0) supWriteBool (shm, sa.pins.sFastOut,    false, nowNs);
            if (sa.pins.sPropOut    >= 0) supWriteFloat(shm, sa.pins.sPropOut,    0.0,   nowNs);
            if (sa.pins.sPwmOut     >= 0) supWriteFloat(shm, sa.pins.sPwmOut,     0.0,   nowNs);
            if (sa.pins.sFwdOut     >= 0) supWriteBool (shm, sa.pins.sFwdOut,     false, nowNs);
            if (sa.pins.sRevOut     >= 0) supWriteBool (shm, sa.pins.sRevOut,     false, nowNs);
            if (sa.pins.sBrakeOut   >= 0) supWriteBool (shm, sa.pins.sBrakeOut,   false, nowNs);
        }
        sa.wasArmed            = false;
        sa.valveArmed          = false;
        sa.prevValveCmdEnable  = false;
        sa.stallActive         = false;
        sa.activeMotorDir      = 0;
        sa.dirDeadtimeUntilNs  = 0;
        sa.gearClutchEngaged   = false;
        sa.pullInState         = PullInState.Idle;
        sa.homeState           = HomeState.Idle;
    }
}

// ============================================================================
// Pure @nogc nothrow Arithmetic & Seqlock Slot Helpers
// ============================================================================

private bool supIsFinite(double x) pure nothrow @nogc @safe {
    return isFinite(x);
}

private long supSafeCastDoubleToLong(double v) pure nothrow @nogc @safe {
    if (!supIsFinite(v)) return 0L;
    if (v >= 4.5e18) return 4_500_000_000_000_000_000L;
    if (v <= -4.5e18) return -4_500_000_000_000_000L;
    return cast(long)v;
}

private long supClampPulseTarget(double v) nothrow @nogc {
    if (!supIsFinite(v)) return 0L;
    if (v >= 2_147_483_647.0) return 2_147_483_647L;
    if (v <= -2_147_483_648.0) return -2_147_483_648L;
    return cast(long)llround(v);
}

private double supClamp(double v, double lo, double hi) pure nothrow @nogc @safe {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

private double supClampDynamic(double val, double defVal, double maxVal) pure nothrow @nogc @safe {
    double hi = (supIsFinite(maxVal) && maxVal > 0.0) ? maxVal : 10.0;
    double df = (supIsFinite(defVal) && defVal > 0.0) ? (defVal <= hi ? defVal : hi) : hi;
    if (!supIsFinite(val) || val <= 0.0) return df;
    if (val > hi) return hi;
    return val;
}

private double supReadFloat(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    double v = 0.0;
    const ShmReadStatus st = shmReadSlotFloatEx(&shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return 0.0;
    }
    return (st == ShmReadStatus.ok && supIsFinite(v)) ? v : 0.0;
}

private long supReadInt(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    long v = 0;
    const ShmReadStatus st = shmReadSlotIntEx(&shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return 0;
    }
    return (st == ShmReadStatus.ok) ? v : 0;
}

private bool supReadBool(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return false;
    int v = 0;
    const ShmReadStatus st = shmReadSlotBoolEx(&shm.globals[idx], v);
    if (st == ShmReadStatus.deadWriterOddSeq) {
        latchShmDeadWriterAndSafeZeroNogc(idx);
        return false;
    }
    return (st == ShmReadStatus.ok && v != 0);
}

private struct AxisEgressCmdBundle {
    bool   cmdEnable      = false;
    bool   cmdFaultReset  = false;
    bool   effManualLease = false;
    int    cmdMode        = AxisMode.Disabled;
    double cmdTargetPos   = 0.0;
    double cmdTargetVel   = 0.0;
    double cmdProfVel     = 0.0;
    double cmdProfAcc     = 0.0;
    double cmdProfDec     = 0.0;
    double cmdNudge       = 0.0;
    bool   cmdJogFwd      = false;
    bool   cmdJogRev      = false;
    bool   cmdMoveAbs     = false;
}

/// Snapshot all multi-parameter axis command fields atomically across both `AxisCmdTransactionTable`
/// and `shm.globals[sa.ax.sMode].aux_u32` odd/even transaction fence (`0` torn `(op_mode, target_pos)` pairs).
private bool snapshotAxisCommandBundleNogc(
    MechShmLayout* shm,
    ref SupervisedAxis sa,
    ulong nowNs,
    out AxisEgressCmdBundle outB
) nothrow @nogc {
    outB = AxisEgressCmdBundle.init;
    if (shm is null) return false;

    import runtime.rt_sync : AxisCmdSnapshot, readAxisCmdTransaction, readShmAxisCommandTxGen;
    import core.atomic : pause;

    AxisCmdSnapshot packedTx;
    if (sa.cfg.nameLen > 0 && readAxisCmdTransaction(sa.cfg.name[0 .. sa.cfg.nameLen], packedTx)) {
        if (packedTx.cmd_gen != 0U && packedTx.cmd_gen != sa.lastSeenPackedTxGen) {
            sa.lastSeenPackedTxGen = packedTx.cmd_gen;
            supWriteInt  (shm, sa.ax.sMode,         packedTx.op_mode,         nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,    packedTx.target_pos,      nowNs);
            supWriteFloat(shm, sa.ax.sTargetVel,    packedTx.target_vel,      nowNs);
            if (packedTx.profile_vel > 0.0) supWriteFloat(shm, sa.ax.sProfileVel,   packedTx.profile_vel, nowNs);
            if (packedTx.accel > 0.0)       supWriteFloat(shm, sa.ax.sProfileAccel, packedTx.accel,       nowNs);
            if (packedTx.decel > 0.0)       supWriteFloat(shm, sa.ax.sProfileDecel, packedTx.decel,       nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta,   packedTx.nudge_delta,     nowNs);
            supWriteBool (shm, sa.ax.sEnable,       packedTx.enable != 0,     nowNs);
            supWriteBool (shm, sa.ax.sJogFwd,       packedTx.jog_fwd != 0,    nowNs);
            supWriteBool (shm, sa.ax.sJogRev,       packedTx.jog_rev != 0,    nowNs);
            supWriteBool (shm, sa.ax.sMoveAbs,      packedTx.move_abs != 0,   nowNs);
            supWriteBool (shm, sa.ax.sFaultReset,   packedTx.fault_reset != 0,nowNs);
        }
    }

    ulong oddFirstNs = 0UL;
    uint  stuckOddGen = 0U;
    uint  sameOddSpins = 0U;
    for (uint attempt = 0; attempt < 8192U; ++attempt) {
        const uint g1 = readShmAxisCommandTxGen(shm, sa.ax.sMode);
        if ((g1 & 1U) != 0U) {
            if (sameOddSpins == 0U || g1 != stuckOddGen) {
                stuckOddGen  = g1;
                sameOddSpins = 1U;
                oddFirstNs   = 0UL;
            } else {
                sameOddSpins++;
                if ((sameOddSpins & 63U) == 0U) {
                    const ulong curNs = monotonicNs();
                    if (oddFirstNs == 0UL) {
                        oddFirstNs = curNs;
                    } else if (curNs > oddFirstNs && (curNs - oddFirstNs) >= SHM_DEAD_WRITER_READ_TIMEOUT_NS) {
                        latchShmDeadWriterAndSafeZeroNogc(sa.ax.sMode);
                        outB = AxisEgressCmdBundle.init;
                        return false;
                    }
                }
            }
            pause();
            continue;
        }
        sameOddSpins = 0U;

        AxisEgressCmdBundle b;
        b.cmdEnable      = supReadBool (shm, sa.ax.sEnable);
        b.cmdFaultReset  = supReadBool (shm, sa.ax.sFaultReset);
        b.effManualLease = supReadBool (shm, sa.ax.sManualLease) || supReadBool(shm, sa.mot.sManualLease);
        b.cmdMode        = cast(int)supReadInt(shm, sa.ax.sMode);
        b.cmdTargetPos   = supReadFloat(shm, sa.ax.sTargetPos);
        b.cmdTargetVel   = supReadFloat(shm, sa.ax.sTargetVel);
        b.cmdProfVel     = supReadFloat(shm, sa.ax.sProfileVel);
        b.cmdProfAcc     = supReadFloat(shm, sa.ax.sProfileAccel);
        b.cmdProfDec     = supReadFloat(shm, sa.ax.sProfileDecel);
        b.cmdNudge       = supReadFloat(shm, sa.ax.sNudgeDelta);
        b.cmdJogFwd      = supReadBool (shm, sa.ax.sJogFwd);
        b.cmdJogRev      = supReadBool (shm, sa.ax.sJogRev);
        b.cmdMoveAbs     = supReadBool (shm, sa.ax.sMoveAbs);

        atomicFence!(MemoryOrder.acq)();
        const uint g2 = readShmAxisCommandTxGen(shm, sa.ax.sMode);
        if (g1 == g2) {
            outB = b;
            return true;
        }
        pause();
    }
    return false;
}

private uint supReadSlotPad1(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0U;
    return shmReadSlotAuxU32(&shm.globals[idx]);
}

private bool supReadHeartbeatSlot(MechShmLayout* shm, int idx, out long seqVal, out ulong updNs, out ubyte qual) nothrow @nogc {
    seqVal = 0;
    updNs  = 0;
    qual   = GVL_QUALITY_STALE;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return false;
    const(ShmVarSlot)* slot = &shm.globals[idx];
    for (uint attempt = 0; attempt < 16U; ++attempt) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) continue;
        long  iv = cast(long)volatileLoad(cast(ulong*)&slot.int_val);
        ulong un = volatileLoad(cast(ulong*)&slot.updated_ns);
        ubyte qv = volatileLoad(cast(ubyte*)&slot.quality);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            seqVal = iv;
            updNs  = un;
            qual   = qv;
            return true;
        }
    }
    return false;
}

private void supWriteFloat(MechShmLayout* shm, int idx, double val, ulong nowNs) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    if (!supIsFinite(val)) val = 0.0;
    double cur = shmReadSlotFloat(slot);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == val) return;
    shmBeginSlotWrite(slot);
    slot.num_val    = val;
    slot.int_val    = supSafeCastDoubleToLong(val);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.15g", val);
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void supWriteInt(MechShmLayout* shm, int idx, long val, ulong nowNs) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    long cur = shmReadSlotInt(slot);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == val) return;
    shmBeginSlotWrite(slot);
    slot.int_val    = val;
    slot.num_val    = cast(double)val;
    snprintf(slot.str_val.ptr, slot.str_val.length, "%lld", cast(long)val);
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void supWriteBool(MechShmLayout* shm, int idx, bool val, ulong nowNs) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    int b = val ? 1 : 0;
    int cur = shmReadSlotBool(slot);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == b) return;
    shmBeginSlotWrite(slot);
    slot.int_val    = b;
    slot.num_val    = b ? 1.0 : 0.0;
    const(char)* bs = b ? "true" : "false";
    size_t blen     = b ? 4 : 5;
    memcpy(slot.str_val.ptr, bs, blen);
    slot.str_val[blen] = 0;
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

/// True when `(family, name)` is one of the 12 read-only `g.AXIS.<NAME>.*` telemetry fields
/// owned exclusively by `AxisSupervisor` (blocks external HTTP/script/HMI writes).
bool isAxisSupervisorTelemetryGlobal(string family, string name) nothrow {
    string fam = normalizeFamilyStr(family);
    if (fam != "AXIS") return false;
    string low;
    try { low = name.strip().toLower(); } catch (Exception) { low = name; }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. low.length) {
        if (low[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)low.length) return false;
    string sfx = low[cast(size_t)(dot + 1) .. $];
    return sfx == "actualpos"  || sfx == "actualvel" || sfx == "attarget"  || sfx == "inpos" ||
           sfx == "isbusy"     || sfx == "isenabled" || sfx == "ishomed"   ||
           sfx == "isfaulted"  || sfx == "faultcode" || sfx == "homeswitch"||
           sfx == "limneg"     || sfx == "limpos"    || sfx == "estop";
}

// ============================================================================
// @nogc nothrow Schema-Gen Slot Re-Resolution (Runs Only When schema_gen Changes)
// ============================================================================

private bool supStartsWithCI(const(char)[] str, const(char)[] pfx) nothrow @nogc {
    if (str.length < pfx.length) return false;
    return shmAsciiEqualsCI(str[0 .. pfx.length], pfx);
}

private bool supSlotMatchesPfxSfxNogc(
    const(MechShmLayout)* shm,
    uint count,
    int slotIdx,
    const(char)[] expectedFam,
    const(char)[] pfx,
    const(char)[] sfx
) nothrow @nogc {
    if (slotIdx < 0 || cast(uint)slotIdx >= count) return false;
    const(ShmVarSlot)* sl = &shm.globals[slotIdx];
    const(char)[] sf = shmFixedCStrSlice(sl.family);
    if (!shmAsciiEqualsCI(sf, expectedFam)) return false;
    const(char)[] sn = shmFixedCStrSlice(sl.name);
    if (sn.length != pfx.length + sfx.length) return false;
    return shmAsciiEqualsCI(sn[0 .. pfx.length], pfx) && shmAsciiEqualsCI(sn[pfx.length .. $], sfx);
}

private void supSplitTagSliceNogc(const(char)[] raw, out const(char)[] fam, out const(char)[] nm) pure nothrow @nogc {
    fam = null;
    nm  = null;
    const(char)[] q = raw;
    while (q.length > 0 && (q[0] == ' ' || q[0] == '\t')) q = q[1 .. $];
    if (q.length > 2 && (q[0] == 'g' || q[0] == 'G') && q[1] == '.') q = q[2 .. $];
    foreach (i; 0 .. q.length) {
        if (q[i] == ' ' || q[i] == '(' || q[i] == '\t') { q = q[0 .. i]; break; }
    }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. q.length) {
        if (q[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    if (dot > 0) {
        fam = q[0 .. cast(size_t)dot];
        nm  = q[cast(size_t)dot + 1 .. $];
    } else {
        nm = q;
    }
}

private bool supPinSlotStillValidNogc(const(MechShmLayout)* shm, uint count, size_t refLen, const(char)[] rawRef, int slotIdx) nothrow @nogc {
    if (refLen == 0) return slotIdx == -1;
    if (slotIdx < 0 || cast(uint)slotIdx >= count) return false;
    const(char)[] fam, nm;
    supSplitTagSliceNogc(rawRef[0 .. refLen], fam, nm);
    if (nm.length == 0) return false;
    const(ShmVarSlot)* sl = &shm.globals[slotIdx];
    const(char)[] sn = shmFixedCStrSlice(sl.name);
    if (!shmAsciiEqualsCI(sn, nm)) return false;
    if (fam !is null) {
        const(char)[] sf = shmFixedCStrSlice(sl.family);
        bool isGen = (sf.length == 0 || shmAsciiEqualsCI(sf, "GENERAL"));
        if (!shmAsciiEqualsCI(sf, fam) && !isGen) return false;
    }
    return true;
}

private int supResolvePinSlotFastNogc(const(MechShmLayout)* shm, uint count, size_t refLen, const(char)[] rawRef) nothrow @nogc {
    if (refLen == 0) return -1;
    const(char)[] q = rawRef[0 .. refLen];
    const(char)[] fam, nm;
    supSplitTagSliceNogc(q, fam, nm);
    if (fam !is null && nm.length > 0 && nm.length < 48) {
        for (uint i = 0; i < count; ++i) {
            const(char)[] sn = shmFixedCStrSlice(shm.globals[i].name);
            if (sn.length == nm.length && shmAsciiEqualsCI(sn, nm)) {
                const(char)[] sf = shmFixedCStrSlice(shm.globals[i].family);
                if (shmAsciiEqualsCI(sf, fam)) return cast(int)i;
            }
        }
    }
    return shmFindSlotBySlice(shm, q, true);
}

private void supAssignAxisBlackboardSlotNogc(ref AxisBlackboardSlots ax, const(char)[] sfx, int idx) nothrow @nogc {
    switch (sfx.length) {
        case 4:
            if (shmAsciiEqualsCI(sfx, "Mode")) ax.sMode = idx;
            break;
        case 5:
            if (shmAsciiEqualsCI(sfx, "InPos"))      ax.sInPos = idx;
            else if (shmAsciiEqualsCI(sfx, "EStop")) ax.sEStop = idx;
            break;
        case 6:
            if (shmAsciiEqualsCI(sfx, "Enable"))      ax.sEnable = idx;
            else if (shmAsciiEqualsCI(sfx, "JogFwd")) ax.sJogFwd = idx;
            else if (shmAsciiEqualsCI(sfx, "JogRev")) ax.sJogRev = idx;
            else if (shmAsciiEqualsCI(sfx, "IsBusy")) ax.sIsBusy = idx;
            else if (shmAsciiEqualsCI(sfx, "LimNeg")) ax.sLimNeg = idx;
            else if (shmAsciiEqualsCI(sfx, "LimPos")) ax.sLimPos = idx;
            break;
        case 7:
            if (shmAsciiEqualsCI(sfx, "MoveAbs"))      ax.sMoveAbs = idx;
            else if (shmAsciiEqualsCI(sfx, "IsHomed")) ax.sIsHomed = idx;
            break;
        case 8:
            if (shmAsciiEqualsCI(sfx, "AtTarget")) ax.sAtTarget = idx;
            break;
        case 9:
            if (shmAsciiEqualsCI(sfx, "TargetPos"))      ax.sTargetPos = idx;
            else if (shmAsciiEqualsCI(sfx, "TargetVel")) ax.sTargetVel = idx;
            else if (shmAsciiEqualsCI(sfx, "ActualPos")) ax.sActualPos = idx;
            else if (shmAsciiEqualsCI(sfx, "ActualVel")) ax.sActualVel = idx;
            else if (shmAsciiEqualsCI(sfx, "IsEnabled")) ax.sIsEnabled = idx;
            else if (shmAsciiEqualsCI(sfx, "IsFaulted")) ax.sIsFaulted = idx;
            else if (shmAsciiEqualsCI(sfx, "FaultCode")) ax.sFaultCode = idx;
            break;
        case 10:
            if (shmAsciiEqualsCI(sfx, "FaultReset"))      ax.sFaultReset = idx;
            else if (shmAsciiEqualsCI(sfx, "ProfileVel")) ax.sProfileVel = idx;
            else if (shmAsciiEqualsCI(sfx, "NudgeDelta")) ax.sNudgeDelta = idx;
            else if (shmAsciiEqualsCI(sfx, "HomeSwitch")) ax.sHomeSwitch = idx;
            break;
        case 11:
            if (shmAsciiEqualsCI(sfx, "ManualLease")) ax.sManualLease = idx;
            break;
        case 12:
            if (shmAsciiEqualsCI(sfx, "ProfileAccel"))      ax.sProfileAccel = idx;
            else if (shmAsciiEqualsCI(sfx, "ProfileDecel")) ax.sProfileDecel = idx;
            break;
        default:
            break;
    }
}

private void supAssignMotionAxisSlotNogc(ref MotionChannelSlots mot, const(char)[] sfx, int idx) nothrow @nogc {
    switch (sfx.length) {
        case 4:
            if (shmAsciiEqualsCI(sfx, "Home"))      mot.sHome = idx;
            else if (shmAsciiEqualsCI(sfx, "Mode")) mot.sMode = idx;
            break;
        case 5:
            if (shmAsciiEqualsCI(sfx, "Accel"))       mot.sAccel = idx;
            else if (shmAsciiEqualsCI(sfx, "Decel"))  mot.sDecel = idx;
            else if (shmAsciiEqualsCI(sfx, "Ready"))  mot.sReady = idx;
            else if (shmAsciiEqualsCI(sfx, "Fault"))  mot.sFault = idx;
            break;
        case 6:
            if (shmAsciiEqualsCI(sfx, "Enable"))      mot.sEnable = idx;
            else if (shmAsciiEqualsCI(sfx, "JogFwd")) mot.sJogFwd = idx;
            else if (shmAsciiEqualsCI(sfx, "JogRev")) mot.sJogRev = idx;
            else if (shmAsciiEqualsCI(sfx, "JogVel")) mot.sJogVel = idx;
            break;
        case 7:
            if (shmAsciiEqualsCI(sfx, "MoveAbs"))      mot.sMoveAbs = idx;
            else if (shmAsciiEqualsCI(sfx, "Enabled")) mot.sEnabled = idx;
            break;
        case 9:
            if (shmAsciiEqualsCI(sfx, "QuickStop"))      mot.sQuickStop = idx;
            else if (shmAsciiEqualsCI(sfx, "TargetPos")) mot.sTargetPos = idx;
            else if (shmAsciiEqualsCI(sfx, "ErrorCode")) mot.sErrorCode = idx;
            else if (shmAsciiEqualsCI(sfx, "ActualPos")) mot.sActualPos = idx;
            else if (shmAsciiEqualsCI(sfx, "ActualVel")) mot.sActualVel = idx;
            break;
        case 10:
            if (shmAsciiEqualsCI(sfx, "FaultReset"))      mot.sFaultReset = idx;
            else if (shmAsciiEqualsCI(sfx, "ProfileVel")) mot.sProfileVel = idx;
            else if (shmAsciiEqualsCI(sfx, "Statusword")) mot.sStatusword = idx;
            break;
        case 11:
            if (shmAsciiEqualsCI(sfx, "ManualLease")) axMotManual(mot, idx);
            break;
        case 13:
            if (shmAsciiEqualsCI(sfx, "TargetReached")) mot.sTargetReached = idx;
            break;
        default:
            break;
    }
}

private void axMotManual(ref MotionChannelSlots mot, int idx) pure nothrow @nogc {
    mot.sManualLease = idx;
}

private bool verifyAxisSlotsStillValidNogc(
    const(MechShmLayout)* shm,
    uint count,
    const ref SupervisedAxis sa,
    const(char)[] axPfx,
    bool needMotion,
    const(char)[] busPfx,
    const(char)[] motPfx
) nothrow @nogc {
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sEnable,       "AXIS", axPfx, "Enable"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sFaultReset,   "AXIS", axPfx, "FaultReset"))   return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sManualLease,  "AXIS", axPfx, "ManualLease"))  return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sMode,         "AXIS", axPfx, "Mode"))         return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sTargetPos,    "AXIS", axPfx, "TargetPos"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sTargetVel,    "AXIS", axPfx, "TargetVel"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sProfileVel,   "AXIS", axPfx, "ProfileVel"))   return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sProfileAccel, "AXIS", axPfx, "ProfileAccel")) return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sProfileDecel, "AXIS", axPfx, "ProfileDecel")) return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sNudgeDelta,   "AXIS", axPfx, "NudgeDelta"))   return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sJogFwd,       "AXIS", axPfx, "JogFwd"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sJogRev,       "AXIS", axPfx, "JogRev"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sMoveAbs,      "AXIS", axPfx, "MoveAbs"))      return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sActualPos,    "AXIS", axPfx, "ActualPos"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sActualVel,    "AXIS", axPfx, "ActualVel"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sAtTarget,     "AXIS", axPfx, "AtTarget"))     return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sInPos,        "AXIS", axPfx, "InPos"))        return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sIsBusy,       "AXIS", axPfx, "IsBusy"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sIsEnabled,    "AXIS", axPfx, "IsEnabled"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sIsHomed,      "AXIS", axPfx, "IsHomed"))      return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sIsFaulted,    "AXIS", axPfx, "IsFaulted"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sFaultCode,    "AXIS", axPfx, "FaultCode"))    return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sHomeSwitch,   "AXIS", axPfx, "HomeSwitch"))   return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sLimNeg,       "AXIS", axPfx, "LimNeg"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sLimPos,       "AXIS", axPfx, "LimPos"))       return false;
    if (!supSlotMatchesPfxSfxNogc(shm, count, sa.ax.sEStop,        "AXIS", axPfx, "EStop"))        return false;

    if (needMotion) {
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sEcatBusUp,      "MOTION", busPfx, BUS_SUFFIX_BUS_UP))      return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sEcatHeartbeat,  "MOTION", busPfx, BUS_SUFFIX_HEARTBEAT))   return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sEcatSlaveCount, "MOTION", busPfx, BUS_SUFFIX_SLAVE_COUNT)) return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sManualLease,    "MOTION", motPfx, "ManualLease"))   return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sEnable,         "MOTION", motPfx, "Enable"))        return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sFaultReset,     "MOTION", motPfx, "FaultReset"))    return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sJogFwd,         "MOTION", motPfx, "JogFwd"))        return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sJogRev,         "MOTION", motPfx, "JogRev"))        return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sMoveAbs,        "MOTION", motPfx, "MoveAbs"))       return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sHome,           "MOTION", motPfx, "Home"))          return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sQuickStop,      "MOTION", motPfx, "QuickStop"))     return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sMode,           "MOTION", motPfx, "Mode"))          return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sTargetPos,      "MOTION", motPfx, "TargetPos"))     return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sJogVel,         "MOTION", motPfx, "JogVel"))        return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sProfileVel,     "MOTION", motPfx, "ProfileVel"))    return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sAccel,          "MOTION", motPfx, "Accel"))         return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sDecel,          "MOTION", motPfx, "Decel"))         return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sStatusword,     "MOTION", motPfx, "Statusword"))    return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sReady,          "MOTION", motPfx, "Ready"))         return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sEnabled,        "MOTION", motPfx, "Enabled"))       return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sFault,          "MOTION", motPfx, "Fault"))         return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sTargetReached,  "MOTION", motPfx, "TargetReached")) return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sErrorCode,      "MOTION", motPfx, "ErrorCode"))     return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sActualPos,      "MOTION", motPfx, "ActualPos"))     return false;
        if (!supSlotMatchesPfxSfxNogc(shm, count, sa.mot.sActualVel,      "MOTION", motPfx, "ActualVel"))     return false;
    }

    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pin_home_len,     sa.cfg.pin_home_ref[],     sa.pins.sPinHome))     return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pin_lim_neg_len,  sa.cfg.pin_lim_neg_ref[],  sa.pins.sPinLimNeg))  return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pin_lim_pos_len,  sa.cfg.pin_lim_pos_ref[],  sa.pins.sPinLimPos))  return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pin_estop_len,    sa.cfg.pin_estop_ref[],    sa.pins.sPinEStop))    return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pos_feedback_len, sa.cfg.pos_feedback_ref[], sa.pins.sPosFeedback)) return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.extend_out_len,   sa.cfg.extend_out_ref[],   sa.pins.sExtendOut))   return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.retract_out_len,  sa.cfg.retract_out_ref[],  sa.pins.sRetractOut))  return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.fast_out_len,     sa.cfg.fast_out_ref[],     sa.pins.sFastOut))     return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.prop_out_len,     sa.cfg.prop_out_ref[],     sa.pins.sPropOut))     return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.pwm_out_len,      sa.cfg.pwm_out_ref[],      sa.pins.sPwmOut))      return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.fwd_out_len,      sa.cfg.fwd_out_ref[],      sa.pins.sFwdOut))      return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.rev_out_len,      sa.cfg.rev_out_ref[],      sa.pins.sRevOut))      return false;
    if (!supPinSlotStillValidNogc(shm, count, sa.cfg.brake_out_len,    sa.cfg.brake_out_ref[],    sa.pins.sBrakeOut))    return false;
    return true;
}

/// Two-tier `@nogc nothrow` slot resolver:
///  - Tier 1 (`O(1)`, `< 0.5 us`): Direct array-index verification when `schema_gen` bumped via append without moving slots.
///  - Tier 2 (`O(num_globals)`, `< 6 us`): Single streaming pass over `shm.globals` binding all `AXIS.*` and (for `Cia402` only) `MOTION.*` channels at once.
private void refreshAxisSlotsIfSchemaChanged(MechShmLayout* shm, ref SupervisedAxis sa) nothrow @nogc {
    if (shm is null) return;
    const uint curGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (sa.resolvedShmPtr is shm && sa.resolvedSchemaGen == curGen) return;

    uint count = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;

    const(char)[] axName = sa.cfg.name[0 .. sa.cfg.nameLen];
    char[52] axPfxBuf = 0;
    size_t axPfxLen = 0;
    foreach (c; axName) {
        if (axPfxLen + 2 >= axPfxBuf.length) break;
        axPfxBuf[axPfxLen++] = c;
    }
    axPfxBuf[axPfxLen++] = '.';
    const(char)[] axPfx = axPfxBuf[0 .. axPfxLen];

    const bool needMotion = (sa.cfg.drive_mode == AxisDriveMode.Cia402) &&
                            (sa.cfg.motion_axis_idx >= 0 && sa.cfg.motion_axis_idx <= 99);
    char[48] busPfxBuf = 0;
    char[48] motPfxBuf = 0;
    size_t busPfxLen = 0;
    size_t motPfxLen = 0;
    if (needMotion) {
        const(char)[] busId = sa.cfg.bus_id_len > 0 ? sa.cfg.bus_id[0 .. sa.cfg.bus_id_len] : "ECAT";
        busPfxLen = formatMotionBusShortName(busPfxBuf, busId, "");
        motPfxLen = formatBusAxisShortName(motPfxBuf, busId, cast(uint)sa.cfg.motion_axis_idx, "");
    }
    const(char)[] busPfx = busPfxBuf[0 .. busPfxLen];
    const(char)[] motPfx = motPfxBuf[0 .. motPfxLen];

    if (sa.resolvedShmPtr is shm && sa.resolvedSchemaGen != uint.max) {
        if (verifyAxisSlotsStillValidNogc(shm, count, sa, axPfx, needMotion, busPfx, motPfx)) {
            sa.resolvedSchemaGen = curGen;
            return;
        }
    }

    sa.ax  = AxisBlackboardSlots.init;
    sa.mot = MotionChannelSlots.init;

    for (uint i = 0; i < count; ++i) {
        const(ShmVarSlot)* sl = &shm.globals[i];
        const(char)[] sn = shmFixedCStrSlice(sl.name);
        if (sn.length == 0) continue;
        const(char)[] sf = shmFixedCStrSlice(sl.family);
        if (shmAsciiEqualsCI(sf, "AXIS")) {
            if (sn.length > axPfxLen && supStartsWithCI(sn, axPfx)) {
                supAssignAxisBlackboardSlotNogc(sa.ax, sn[axPfxLen .. $], cast(int)i);
            }
        } else if (needMotion && shmAsciiEqualsCI(sf, "MOTION")) {
            if (busPfxLen > 0 && sn.length > busPfxLen && supStartsWithCI(sn, busPfx)) {
                const(char)[] bsfx = sn[busPfxLen .. $];
                if (shmAsciiEqualsCI(bsfx, BUS_SUFFIX_BUS_UP))           sa.mot.sEcatBusUp      = cast(int)i;
                else if (shmAsciiEqualsCI(bsfx, BUS_SUFFIX_HEARTBEAT))   sa.mot.sEcatHeartbeat  = cast(int)i;
                else if (shmAsciiEqualsCI(bsfx, BUS_SUFFIX_SLAVE_COUNT)) sa.mot.sEcatSlaveCount = cast(int)i;
            }
            if (motPfxLen > 0 && sn.length > motPfxLen && supStartsWithCI(sn, motPfx)) {
                supAssignMotionAxisSlotNogc(sa.mot, sn[motPfxLen .. $], cast(int)i);
            }
        }
    }

    sa.pins.sPinHome     = supResolvePinSlotFastNogc(shm, count, sa.cfg.pin_home_len,     sa.cfg.pin_home_ref[]);
    sa.pins.sPinLimNeg   = supResolvePinSlotFastNogc(shm, count, sa.cfg.pin_lim_neg_len,  sa.cfg.pin_lim_neg_ref[]);
    sa.pins.sPinLimPos   = supResolvePinSlotFastNogc(shm, count, sa.cfg.pin_lim_pos_len,  sa.cfg.pin_lim_pos_ref[]);
    sa.pins.sPinEStop    = supResolvePinSlotFastNogc(shm, count, sa.cfg.pin_estop_len,    sa.cfg.pin_estop_ref[]);
    sa.pins.sPosFeedback = supResolvePinSlotFastNogc(shm, count, sa.cfg.pos_feedback_len, sa.cfg.pos_feedback_ref[]);
    sa.pins.sExtendOut   = supResolvePinSlotFastNogc(shm, count, sa.cfg.extend_out_len,   sa.cfg.extend_out_ref[]);
    sa.pins.sRetractOut  = supResolvePinSlotFastNogc(shm, count, sa.cfg.retract_out_len,  sa.cfg.retract_out_ref[]);
    sa.pins.sFastOut     = supResolvePinSlotFastNogc(shm, count, sa.cfg.fast_out_len,     sa.cfg.fast_out_ref[]);
    sa.pins.sPropOut     = supResolvePinSlotFastNogc(shm, count, sa.cfg.prop_out_len,     sa.cfg.prop_out_ref[]);
    sa.pins.sPwmOut      = supResolvePinSlotFastNogc(shm, count, sa.cfg.pwm_out_len,      sa.cfg.pwm_out_ref[]);
    sa.pins.sFwdOut      = supResolvePinSlotFastNogc(shm, count, sa.cfg.fwd_out_len,      sa.cfg.fwd_out_ref[]);
    sa.pins.sRevOut      = supResolvePinSlotFastNogc(shm, count, sa.cfg.rev_out_len,      sa.cfg.rev_out_ref[]);
    sa.pins.sBrakeOut    = supResolvePinSlotFastNogc(shm, count, sa.cfg.brake_out_len,    sa.cfg.brake_out_ref[]);

    sa.resolvedShmPtr    = shm;
    sa.resolvedSchemaGen = curGen;
}

/// Wraparound-safe unsigned monotonic elapsed delta across `ulong.max -> 0` (`0` negative deltas).
ulong supElapsedNsWrapSafe(ulong nowNs, ulong startNs) pure nothrow @nogc @safe {
    if (startNs == 0UL) return 0UL;
    const ulong diff = nowNs - startNs;
    return (diff < (1UL << 63)) ? diff : 0UL;
}

/// Fast-attack (`0 ms` trip) / `4`-scan (`4 ms`) release holdoff on `LimNeg`/`LimPos`,
/// `3`-scan contact-bounce filter on `HomeSwitch`, and `>= 8` edges / `32` scans (`> 125 Hz`) chatter latch (`0xFF34`).
private void filterAxisSwitchInputsNogc(
    ref SupervisedAxis sa,
    ref bool ioHomeSw,
    ref bool ioLimNeg,
    ref bool ioLimPos,
    bool advanceScanCounters
) nothrow @nogc {
    const bool rawH = ioHomeSw;
    const bool rawN = ioLimNeg;
    const bool rawP = ioLimPos;

    if (advanceScanCounters) {
        if (!sa.hasSwitchHistory) {
            sa.hasSwitchHistory   = true;
            sa.prevRawHomeSw      = rawH;
            sa.prevRawLimNeg      = rawN;
            sa.prevRawLimPos      = rawP;
            sa.homeFiltered       = rawH;
            sa.homeStableHighScans = rawH ? 4 : 0;
            sa.homeStableLowScans  = rawH ? 0 : 4;
        } else {
            uint edgesThisScan = 0U;
            if (rawH != sa.prevRawHomeSw) edgesThisScan++;
            if (rawN != sa.prevRawLimNeg) edgesThisScan++;
            if (rawP != sa.prevRawLimPos) edgesThisScan++;
            sa.prevRawHomeSw = rawH;
            sa.prevRawLimNeg = rawN;
            sa.prevRawLimPos = rawP;

            if (edgesThisScan > 0U) {
                uint nextCnt = cast(uint)sa.switchEdgeCount + edgesThisScan;
                sa.switchEdgeCount = nextCnt > 255U ? 255 : cast(ubyte)nextCnt;
            }
            sa.switchEdgeWindowScans++;
            if (sa.switchEdgeCount >= 8) {
                sa.chatterFaultLatched = true;
            }
            if (sa.switchEdgeWindowScans >= 32) {
                sa.switchEdgeWindowScans = 0;
                sa.switchEdgeCount       = 0;
            }
        }

        // Fast-attack (`0 ms`) / `4`-scan release holdoff on directional travel limits
        if (rawN) sa.limNegHoldScans = 4;
        else if (sa.limNegHoldScans > 0) sa.limNegHoldScans--;

        if (rawP) sa.limPosHoldScans = 4;
        else if (sa.limPosHoldScans > 0) sa.limPosHoldScans--;

        // Fast-attack (`0 ms`) / `4`-scan release holdoff on HomeSwitch (zero 500 Hz chatter, zero overtravel)
        if (rawH) {
            sa.homeFiltered       = true;
            sa.homeStableHighScans = 4;
            sa.homeStableLowScans  = 0;
        } else {
            sa.homeStableHighScans = 0;
            if (sa.homeStableLowScans < 10) sa.homeStableLowScans++;
            if (sa.homeStableLowScans >= 4) sa.homeFiltered = false;
        }
    } else {
        // Egress pass within same scan: immediate fast-attack if limit/home tripped mid-scan!
        if (rawN) sa.limNegHoldScans = 4;
        if (rawP) sa.limPosHoldScans = 4;
        if (rawH) {
            sa.homeFiltered      = true;
            sa.homeStableLowScans = 0;
        }
    }

    // Simultaneous opposing travel limits active (impossible physical state / broken NC harness) -> latch safe!
    if (rawN && rawP && sa.cfg.pin_lim_neg_len > 0 && sa.cfg.pin_lim_pos_len > 0) {
        sa.chatterFaultLatched = true;
    }

    ioLimNeg = rawN || (sa.limNegHoldScans > 0);
    ioLimPos = rawP || (sa.limPosHoldScans > 0);
    ioHomeSw = (sa.cfg.pin_home_len > 0 && sa.hasSwitchHistory) ? sa.homeFiltered : rawH;
}

private bool resolveHardwarePin(MechShmLayout* shm, size_t refLen, int slotIdx, bool invertPolarity) nothrow @nogc {
    if (refLen == 0) return false; // Unconfigured pin -> inactive
    bool rawVal = (slotIdx >= 0) ? supReadBool(shm, slotIdx) : false;
    return invertPolarity ? !rawVal : rawVal;
}

private void getScalingFactors(const ref AxisConfigFixed cfg, out double ppu, out double dirSign) pure nothrow @nogc @safe {
    ppu = (supIsFinite(cfg.pulses_per_unit) && fabs(cfg.pulses_per_unit) > 1e-9)
        ? fabs(cfg.pulses_per_unit)
        : 10000.0;
    double invSign = (cfg.invert_dir != 0) ? -1.0 : 1.0;
    double ppuSign = (cfg.pulses_per_unit < 0.0) ? -1.0 : 1.0;
    dirSign = invSign * ppuSign;
}

/// Immediately halt motion in a forbidden engineering direction (`forbiddenSign < 0` for LimNeg, `> 0` for LimPos).
private void enforceDirectionalChannelHalt(MechShmLayout* shm, ref SupervisedAxis sa, double rawPos, double dirSign, int forbiddenSign, ulong nowNs) nothrow @nogc {
    // JogFwd moves rawPos positively -> engDelta = +dirSign; JogRev moves rawPos negatively -> engDelta = -dirSign
    if (forbiddenSign < 0) {
        // Halt negative engineering motion
        if (dirSign > 0.0) {
            if (supReadBool(shm, sa.mot.sJogRev)) supWriteBool(shm, sa.mot.sJogRev, false, nowNs);
        } else {
            if (supReadBool(shm, sa.mot.sJogFwd)) supWriteBool(shm, sa.mot.sJogFwd, false, nowNs);
        }
        double curRawTgt = supReadFloat(shm, sa.mot.sTargetPos);
        if (((curRawTgt - rawPos) * dirSign) < 0.0 && supReadInt(shm, sa.mot.sMode) == CIA402_MODE_PP) {
            long holdPulses = supClampPulseTarget(rawPos);
            supWriteFloat(shm, sa.mot.sTargetPos, cast(double)holdPulses, nowNs);
            sa.lastDispatchedPulses = holdPulses;
            sa.hasDispatchedPulseTarget = true;
        }
    } else if (forbiddenSign > 0) {
        // Halt positive engineering motion
        if (dirSign > 0.0) {
            if (supReadBool(shm, sa.mot.sJogFwd)) supWriteBool(shm, sa.mot.sJogFwd, false, nowNs);
        } else {
            if (supReadBool(shm, sa.mot.sJogRev)) supWriteBool(shm, sa.mot.sJogRev, false, nowNs);
        }
        double curRawTgt = supReadFloat(shm, sa.mot.sTargetPos);
        if (((curRawTgt - rawPos) * dirSign) > 0.0 && supReadInt(shm, sa.mot.sMode) == CIA402_MODE_PP) {
            long holdPulses = supClampPulseTarget(rawPos);
            supWriteFloat(shm, sa.mot.sTargetPos, cast(double)holdPulses, nowNs);
            sa.lastDispatchedPulses = holdPulses;
            sa.hasDispatchedPulseTarget = true;
        }
    }
}

/// IEC 60204-1 Fieldbus Transport, Heartbeat Lease & Slave Reboot Guard (@nogc nothrow):
/// 1. Requires BOTH `MOTION.ECAT.BusUp == true` AND `MOTION.ECAT.Heartbeat` fresh within `250 ms` (`GVL_QUALITY_GOOD`).
/// 2. Tracks per-slave `Ready._pad1` (`boot_gen`) and bus-level `SlaveCount._pad1` (`disarm_gen`).
/// 3. On stale heartbeat, `boot_gen` change, `disarm_gen` change, or armed `!busUp`, latches `0xFF01`,
///    invalidates `isHomed` (on `boot_gen` change), and forces BOTH `AXIS.<NAME>.Enable = false` and
///    `MOTION.AXIS<idx>.Enable = false` until `busUp == true` and an explicit `FaultReset` rising edge.
private void stepAxisBusAndBootGuards(MechShmLayout* shm, ref SupervisedAxis sa, ulong nowNs, out bool busUp) nothrow @nogc {
    if (sa.cfg.motion_axis_idx < 0) {
        busUp = false;
        sa.wasArmed = false;
        if (supReadBool(shm, sa.ax.sEnable)) {
            supWriteBool(shm, sa.ax.sEnable, false, nowNs);
        }
        return;
    }
    bool rawBusUp  = (sa.mot.sEcatBusUp >= 0) ? supReadBool(shm, sa.mot.sEcatBusUp) : true;
    bool hbExpired = false;
    if (sa.mot.sEcatHeartbeat >= 0) {
        long  hbSeq  = 0;
        ulong hbUpd  = 0;
        ubyte hbQual = GVL_QUALITY_STALE;
        if (supReadHeartbeatSlot(shm, sa.mot.sEcatHeartbeat, hbSeq, hbUpd, hbQual)) {
            if (hbSeq > 0 || hbUpd > 0UL) {
                sa.hasSeenEcatHeartbeat = true;
            }
            if (sa.hasSeenEcatHeartbeat) {
                bool hbFresh = (hbQual == GVL_QUALITY_GOOD) &&
                               (hbUpd > 0UL) &&
                               (supElapsedNsWrapSafe(nowNs, hbUpd) <= 250_000_000UL);
                if (!hbFresh) hbExpired = true;
            }
        }
    }
    busUp = rawBusUp && !hbExpired;

    uint curBootGen     = supReadSlotPad1(shm, sa.mot.sReady);
    bool bootGenChanged = false;
    if (curBootGen != 0U) {
        if (!sa.hasSeenBootGen) {
            sa.lastSeenBootGen = curBootGen;
            sa.hasSeenBootGen  = true;
        } else if (curBootGen != sa.lastSeenBootGen) {
            sa.lastSeenBootGen          = curBootGen;
            sa.isHomed                  = false;
            sa.zeroPulseOffset          = 0.0;
            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasDispatchedPulseTarget = false;
            bootGenChanged              = true;
        }
    }

    uint curDisarmGen     = supReadSlotPad1(shm, sa.mot.sEcatSlaveCount);
    bool disarmGenChanged = false;
    if (curDisarmGen != 0U) {
        if (!sa.hasSeenDisarmGen) {
            sa.lastSeenDisarmGen = curDisarmGen;
            sa.hasSeenDisarmGen  = true;
        } else if (curDisarmGen != sa.lastSeenDisarmGen) {
            sa.lastSeenDisarmGen        = curDisarmGen;
            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasDispatchedPulseTarget = false;
            disarmGenChanged            = true;
        }
    }

    bool cmdEnable      = supReadBool(shm, sa.ax.sEnable);
    bool cmdFaultReset  = supReadBool(shm, sa.ax.sFaultReset);
    bool motEnable      = supReadBool(shm, sa.mot.sEnable);
    bool motFaultReset  = supReadBool(shm, sa.mot.sFaultReset);
    bool effManualLease = supReadBool(shm, sa.ax.sManualLease) || supReadBool(shm, sa.mot.sManualLease);

    bool frRising     = cmdFaultReset && !sa.prevAxisFaultReset;
    bool motFrRising  = motFaultReset && !sa.prevMotFaultReset;
    bool anyFrRising  = frRising || motFrRising;
    bool manualRising = effManualLease && !sa.prevManualLease;
    sa.prevAxisFaultReset = cmdFaultReset;
    sa.prevMotFaultReset  = motFaultReset;
    sa.prevManualLease    = effManualLease;

    sa.prevBusUp    = busUp;
    sa.hasSeenBusUp = true;

    if (bootGenChanged || disarmGenChanged) {
        bool wasActive       = sa.supervisorEngaged || cmdEnable || sa.wasArmed;
        sa.supervisorEngaged = wasActive;
        sa.commFaultLatched  = wasActive || motEnable || sa.commFaultLatched;
        sa.gearClutchEngaged = false;
        sa.wasArmed          = false;
        supWriteBool(shm, sa.ax.sEnable,  false, nowNs);
        supWriteBool(shm, sa.mot.sEnable, false, nowNs);
    } else if (!busUp) {
        if (cmdEnable || sa.wasArmed) {
            sa.supervisorEngaged = true;
            sa.commFaultLatched  = true;
            sa.gearClutchEngaged = false;
            sa.wasArmed          = false;
            supWriteBool(shm, sa.ax.sEnable,  false, nowNs);
            supWriteBool(shm, sa.mot.sEnable, false, nowNs);
        } else if (motEnable) {
            sa.commFaultLatched  = true;
            sa.gearClutchEngaged = false;
            supWriteBool(shm, sa.mot.sEnable, false, nowNs);
        } else if (sa.supervisorEngaged) {
            supWriteBool(shm, sa.mot.sEnable, false, nowNs);
        }
    } else if (sa.commFaultLatched || sa.masterFaultLatched || sa.chatterFaultLatched) {
        if ((anyFrRising || manualRising) && sa.switchEdgeCount == 0) {
            sa.commFaultLatched    = false;
            sa.masterFaultLatched  = false;
            sa.chatterFaultLatched = false;
            sa.wasArmed            = false;
            if (!effManualLease && cmdEnable) {
                supWriteBool(shm, sa.ax.sEnable,  false, nowNs);
                supWriteBool(shm, sa.mot.sEnable, false, nowNs);
            }
        } else {
            if (cmdEnable) {
                supWriteBool(shm, sa.ax.sEnable, false, nowNs);
            }
            if (!effManualLease) {
                supWriteBool(shm, sa.mot.sEnable, false, nowNs);
            }
        }
    } else {
        sa.wasArmed = cmdEnable;
    }
}

// ============================================================================
// Wave 2.3: Cross-Bus Fluid-Valve + Linear Scale Helpers (@nogc nothrow)
// ============================================================================

private void readValveFeedbackSlot(MechShmLayout* shm, int slotIdx, out double rawVal, out bool ok) nothrow @nogc {
    rawVal = 0.0;
    ok     = false;
    if (shm is null || slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) return;
    const(ShmVarSlot)* slot = &shm.globals[slotIdx];
    for (uint attempt = 0; attempt < 16U; ++attempt) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) continue;
        ubyte  qv = volatileLoad(cast(ubyte*)&slot.quality);
        ubyte  vt = volatileLoad(cast(ubyte*)&slot.var_type);
        ulong  nvBits = volatileLoad(cast(ulong*)&slot.num_val);
        double nv = *cast(double*)&nvBits;
        long   iv = cast(long)volatileLoad(cast(ulong*)&slot.int_val);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            if (qv != GVL_QUALITY_GOOD) return;
            double v = (vt == GVL_TYPE_INT || vt == GVL_TYPE_BOOL) ? cast(double)iv : nv;
            if (!supIsFinite(v)) return;
            rawVal = v;
            ok     = true;
            return;
        }
    }
}

private double computeValveRawScaled(const ref SupervisedAxis sa, double rawFb) pure nothrow @nogc @safe {
    double scale  = (supIsFinite(sa.cfg.pos_feedback_scale) && fabs(sa.cfg.pos_feedback_scale) > 1e-12)
        ? sa.cfg.pos_feedback_scale
        : 1.0;
    double offset = supIsFinite(sa.cfg.pos_feedback_offset) ? sa.cfg.pos_feedback_offset : 0.0;
    double dSign  = (sa.cfg.invert_dir != 0) ? -1.0 : 1.0;
    double v      = (rawFb * scale + offset) * dSign;
    return supIsFinite(v) ? v : 0.0;
}

private void writeValveOutputsOff(MechShmLayout* shm, ref SupervisedAxis sa, ulong nowNs) nothrow @nogc {
    if (sa.pins.sExtendOut  >= 0) supWriteBool (shm, sa.pins.sExtendOut,  false, nowNs);
    if (sa.pins.sRetractOut >= 0) supWriteBool (shm, sa.pins.sRetractOut, false, nowNs);
    if (sa.pins.sFastOut    >= 0) supWriteBool (shm, sa.pins.sFastOut,    false, nowNs);
    if (sa.pins.sPropOut    >= 0) supWriteFloat(shm, sa.pins.sPropOut,    0.0,   nowNs);
    if (sa.pins.sPwmOut     >= 0) supWriteFloat(shm, sa.pins.sPwmOut,     0.0,   nowNs);
    if (sa.pins.sFwdOut     >= 0) supWriteBool (shm, sa.pins.sFwdOut,     false, nowNs);
    if (sa.pins.sRevOut     >= 0) supWriteBool (shm, sa.pins.sRevOut,     false, nowNs);
    if (sa.pins.sBrakeOut   >= 0) supWriteBool (shm, sa.pins.sBrakeOut,   false, nowNs);
    sa.stallActive    = false;
    sa.stallDir       = 0;
    sa.activeMotorDir = 0;
}

/// Drive uncoupled `MOTOR_PWM_DIR` outputs with H-bridge/contactor `dir_deadtime_ms` protection
/// and smooth `approach_window` stiction-floor (`min_pwm_pct`) creep. Returns true when actively driving!
private bool writeMotorPwmDirOutputs(
    MechShmLayout* shm,
    ref SupervisedAxis sa,
    int engMoveDir,
    double dutyPct,
    ulong nowNs
) nothrow @nogc {
    int hwDir = (sa.cfg.invert_dir != 0) ? -engMoveDir : engMoveDir;
    if (hwDir == 0 || !supIsFinite(dutyPct) || dutyPct <= 0.0) {
        writeValveOutputsOff(shm, sa, nowNs);
        return false;
    }

    // Enforce dir_deadtime_ms (0% PWM & both Fwd/Rev OFF) whenever commanded direction reverses!
    if (sa.activeMotorDir != 0 && hwDir != sa.activeMotorDir) {
        int dtMs = sa.cfg.dir_deadtime_ms > 0 ? sa.cfg.dir_deadtime_ms : 0;
        sa.dirDeadtimeUntilNs = (dtMs > 0) ? (nowNs + cast(ulong)dtMs * 1_000_000UL) : nowNs;
        sa.activeMotorDir     = 0;
        sa.stallActive        = false;
        sa.stallDir           = 0;
    }

    if (nowNs < sa.dirDeadtimeUntilNs) {
        if (sa.pins.sPwmOut >= 0) supWriteFloat(shm, sa.pins.sPwmOut, 0.0,   nowNs);
        if (sa.pins.sFwdOut >= 0) supWriteBool (shm, sa.pins.sFwdOut, false, nowNs);
        if (sa.pins.sRevOut >= 0) supWriteBool (shm, sa.pins.sRevOut, false, nowNs);
        sa.stallActive = false;
        sa.stallDir    = 0;
        return false;
    }

    double minPct = supClamp(supIsFinite(sa.cfg.min_pwm_pct) ? sa.cfg.min_pwm_pct : 12.0, 0.0, 100.0);
    double maxPct = supClamp(supIsFinite(sa.cfg.max_pwm_pct) ? sa.cfg.max_pwm_pct : 100.0, minPct, 100.0);
    double outPct = supClamp(dutyPct, minPct, maxPct);

    sa.activeMotorDir = hwDir;
    if (sa.pins.sBrakeOut >= 0) supWriteBool(shm, sa.pins.sBrakeOut, true, nowNs);
    if (hwDir > 0) {
        if (sa.pins.sRevOut >= 0) supWriteBool(shm, sa.pins.sRevOut, false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sFwdOut >= 0) supWriteBool(shm, sa.pins.sFwdOut, true,  nowNs);
    } else {
        if (sa.pins.sFwdOut >= 0) supWriteBool(shm, sa.pins.sFwdOut, false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sRevOut >= 0) supWriteBool(shm, sa.pins.sRevOut, true,  nowNs);
    }
    if (sa.pins.sPwmOut >= 0) supWriteFloat(shm, sa.pins.sPwmOut, outPct, nowNs);
    return true;
}

private void tripMotorPwmAxisFault(MechShmLayout* shm, ref SupervisedAxis sa, int faultCode, double actualPos, ulong nowNs) nothrow @nogc {
    writeValveOutputsOff(shm, sa, nowNs);
    if (faultCode == AXIS_FAULT_MOTOR_RUNAWAY) sa.runawayFaultLatched = true;
    else                                       sa.slipFaultLatched    = true;
    sa.valveArmed = false;
    supWriteBool (shm, sa.ax.sEnable,     false,     nowNs);
    sa.prevValveCmdEnable = supReadBool(shm, sa.ax.sEnable);
    supWriteBool (shm, sa.ax.sJogFwd,     false,     nowNs);
    supWriteBool (shm, sa.ax.sJogRev,     false,     nowNs);
    supWriteBool (shm, sa.ax.sMoveAbs,    false,     nowNs);
    supWriteBool (shm, sa.ax.sIsEnabled,  false,     nowNs);
    supWriteBool (shm, sa.ax.sIsFaulted,  true,      nowNs);
    supWriteInt  (shm, sa.ax.sFaultCode,  faultCode, nowNs);
    supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
    supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
    supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
    supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
    supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);
    sa.pullInState   = PullInState.Idle;
    sa.homeState     = HomeState.Idle;
    sa.hasGoalTarget = true;
    sa.goalTargetPos = actualPos;
    sa.prevCmdMode   = AxisMode.Disabled;
}

/// Snapped-Chain / Slipping-Sprocket (`0xFF32`) & Runaway / Inverted-Encoder (`0xFF33`) Watchdog
/// evaluated at 1 kHz while `MOTOR_PWM_DIR` is actively driven outside `in_pos_band` after reversal deadtime.
private bool checkMotorPwmWatchdog(
    MechShmLayout* shm,
    ref SupervisedAxis sa,
    bool activelyDriven,
    int moveDir,
    double actualPos,
    double inBand,
    ulong nowNs
) nothrow @nogc {
    if (!activelyDriven || moveDir == 0) {
        sa.stallActive = false;
        sa.stallDir    = 0;
        return false;
    }
    double minAdv = 0.25 * inBand;
    if (!supIsFinite(minAdv) || minAdv < 1e-5) minAdv = 1e-5;
    if (!sa.stallActive || sa.stallDir != moveDir) {
        sa.stallActive         = true;
        sa.stallDir            = moveDir;
        sa.stallBestPos        = actualPos;
        sa.stallLastProgressNs = nowNs;
        return false;
    }

    double adv = (actualPos - sa.stallBestPos) * cast(double)moveDir;
    if (adv >= minAdv) {
        sa.stallBestPos        = actualPos;
        sa.stallLastProgressNs = nowNs;
        return false;
    }

    // 1. Runaway / Inverted Motor or Encoder check: moving monotonically AWAY from target > max(2*in_pos_band, 0.25)
    double wrongWay = (sa.stallBestPos - actualPos) * cast(double)moveDir;
    double runawayThresh = (2.0 * inBand > 0.25) ? (2.0 * inBand) : 0.25;
    if (wrongWay > runawayThresh) {
        tripMotorPwmAxisFault(shm, sa, AXIS_FAULT_MOTOR_RUNAWAY, actualPos, nowNs);
        return true;
    }

    // 2. Snapped-Chain / Slipping-Sprocket Stall Watchdog
    int effStallMs = sa.cfg.stall_timeout_ms;
    if (effStallMs > 0) {
        ulong timeoutNs = cast(ulong)effStallMs * 1_000_000UL;
        if (supElapsedNsWrapSafe(nowNs, sa.stallLastProgressNs) >= timeoutNs) {
            tripMotorPwmAxisFault(shm, sa, AXIS_FAULT_MOTOR_SLIP, actualPos, nowNs);
            return true;
        }
    }
    return false;
}

private void writeValve2CoilOutputs(MechShmLayout* shm, ref SupervisedAxis sa, int engDir, bool fast, ulong nowNs) nothrow @nogc {
    int coilDir = (sa.cfg.invert_dir != 0) ? -engDir : engDir;
    if (coilDir == 0) {
        writeValveOutputsOff(shm, sa, nowNs);
        return;
    }
    if (sa.pins.sPropOut >= 0) supWriteFloat(shm, sa.pins.sPropOut, 0.0, nowNs);
    if (coilDir > 0) {
        if (sa.pins.sRetractOut >= 0) supWriteBool(shm, sa.pins.sRetractOut, false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sExtendOut  >= 0) supWriteBool(shm, sa.pins.sExtendOut,  true,  nowNs);
        if (sa.pins.sFastOut    >= 0) supWriteBool(shm, sa.pins.sFastOut,    fast,  nowNs);
    } else {
        if (sa.pins.sExtendOut  >= 0) supWriteBool(shm, sa.pins.sExtendOut,  false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sRetractOut >= 0) supWriteBool(shm, sa.pins.sRetractOut, true,  nowNs);
        if (sa.pins.sFastOut    >= 0) supWriteBool(shm, sa.pins.sFastOut,    fast,  nowNs);
    }
}

private void writeValvePropAoOutputs(MechShmLayout* shm, ref SupervisedAxis sa, double engPct, double velCeilPct, bool fast, ulong nowNs) nothrow @nogc {
    double ceilPct = supClamp(velCeilPct, 2.0, 100.0);
    double signedPct = (sa.cfg.invert_dir != 0) ? -engPct : engPct;
    if (!supIsFinite(signedPct) || fabs(signedPct) <= 1e-6) {
        writeValveOutputsOff(shm, sa, nowNs);
        return;
    }
    signedPct = supClamp(signedPct, -ceilPct, ceilPct);
    if (signedPct > 0.0) {
        if (sa.pins.sRetractOut >= 0) supWriteBool(shm, sa.pins.sRetractOut, false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sExtendOut  >= 0) supWriteBool(shm, sa.pins.sExtendOut,  true,  nowNs);
    } else {
        if (sa.pins.sExtendOut  >= 0) supWriteBool(shm, sa.pins.sExtendOut,  false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        if (sa.pins.sRetractOut >= 0) supWriteBool(shm, sa.pins.sRetractOut, true,  nowNs);
    }
    if (sa.pins.sFastOut >= 0) supWriteBool (shm, sa.pins.sFastOut, fast,      nowNs);
    if (sa.pins.sPropOut >= 0) supWriteFloat(shm, sa.pins.sPropOut, signedPct, nowNs);
}

private bool checkValveStallWatchdog(MechShmLayout* shm, ref SupervisedAxis sa, int moveDir, double actualPos, double inBand, ulong nowNs) nothrow @nogc {
    if (moveDir == 0 || sa.cfg.stall_timeout_ms <= 0) {
        sa.stallActive = false;
        sa.stallDir    = 0;
        return false;
    }
    double minAdv = 0.25 * inBand;
    if (!supIsFinite(minAdv) || minAdv < 1e-6) minAdv = 1e-6;
    if (!sa.stallActive || sa.stallDir != moveDir) {
        sa.stallActive         = true;
        sa.stallDir            = moveDir;
        sa.stallBestPos        = actualPos;
        sa.stallLastProgressNs = nowNs;
        return false;
    }
    double adv = (actualPos - sa.stallBestPos) * cast(double)moveDir;
    if (adv >= minAdv) {
        sa.stallBestPos        = actualPos;
        sa.stallLastProgressNs = nowNs;
        return false;
    }
    ulong timeoutNs = cast(ulong)sa.cfg.stall_timeout_ms * 1_000_000UL;
    if (supElapsedNsWrapSafe(nowNs, sa.stallLastProgressNs) >= timeoutNs) {
        writeValveOutputsOff(shm, sa, nowNs);
        sa.stallFaultLatched   = true;
        sa.valveArmed          = false;
        supWriteBool(shm, sa.ax.sEnable, false, nowNs);
        sa.prevValveCmdEnable  = supReadBool(shm, sa.ax.sEnable);
        supWriteBool(shm, sa.ax.sJogFwd,  false, nowNs);
        supWriteBool(shm, sa.ax.sJogRev,  false, nowNs);
        supWriteBool(shm, sa.ax.sMoveAbs, false, nowNs);
        supWriteBool (shm, sa.ax.sIsEnabled, false,                  nowNs);
        supWriteBool (shm, sa.ax.sIsFaulted, true,                   nowNs);
        supWriteInt  (shm, sa.ax.sFaultCode, AXIS_FAULT_VALVE_STALL, nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos, actualPos,              nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta,0.0,                    nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,  false,                  nowNs);
        supWriteBool (shm, sa.ax.sInPos,     false,                  nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,    false,                  nowNs);
        sa.pullInState   = PullInState.Idle;
        sa.homeState     = HomeState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
        sa.prevCmdMode   = AxisMode.Disabled;
        return true;
    }
    return false;
}

private void stepValveAxisGuards(MechShmLayout* shm, ref SupervisedAxis sa, bool fbOk, bool estop, ulong nowNs) nothrow @nogc {
    bool cmdEnable     = supReadBool(shm, sa.ax.sEnable);
    bool cmdFaultReset = supReadBool(shm, sa.ax.sFaultReset);
    bool frRising      = cmdFaultReset && !sa.prevAxisFaultReset;
    sa.prevAxisFaultReset = cmdFaultReset;

    if (estop) {
        writeValveOutputsOff(shm, sa, nowNs);
        sa.valveArmed = false;
        if (cmdEnable) supWriteBool(shm, sa.ax.sEnable, false, nowNs);
        sa.prevValveCmdEnable = supReadBool(shm, sa.ax.sEnable);
        return;
    }

    if ((sa.stallFaultLatched || sa.slipFaultLatched || sa.runawayFaultLatched || sa.feedbackFaultLatched || sa.masterFaultLatched || sa.chatterFaultLatched) && frRising && fbOk && sa.switchEdgeCount == 0) {
        sa.stallFaultLatched    = false;
        sa.slipFaultLatched     = false;
        sa.runawayFaultLatched  = false;
        sa.feedbackFaultLatched = false;
        sa.masterFaultLatched   = false;
        sa.chatterFaultLatched  = false;
        supWriteBool(shm, sa.ax.sFaultReset, false, nowNs);
        sa.prevAxisFaultReset   = false;
    }

    if ((cmdEnable || sa.valveArmed) && !fbOk) {
        writeValveOutputsOff(shm, sa, nowNs);
        sa.feedbackFaultLatched = true;
        sa.valveArmed           = false;
        sa.gearClutchEngaged    = false;
        supWriteBool(shm, sa.ax.sEnable, false, nowNs);
        sa.prevValveCmdEnable   = supReadBool(shm, sa.ax.sEnable);
        return;
    }

    if (sa.stallFaultLatched || sa.slipFaultLatched || sa.runawayFaultLatched || sa.feedbackFaultLatched || sa.masterFaultLatched || sa.chatterFaultLatched) {
        writeValveOutputsOff(shm, sa, nowNs);
        sa.valveArmed = false;
        if (cmdEnable) supWriteBool(shm, sa.ax.sEnable, false, nowNs);
        sa.prevValveCmdEnable = supReadBool(shm, sa.ax.sEnable);
        return;
    }

    if (!cmdEnable) {
        if (sa.valveArmed) writeValveOutputsOff(shm, sa, nowNs);
        sa.valveArmed         = false;
        sa.prevValveCmdEnable = false;
    } else if (!sa.prevValveCmdEnable) {
        // IEC 60204-1 rising-edge 0 -> 1 arming
        sa.valveArmed         = true;
        sa.prevValveCmdEnable = true;
    }
}

private void stepValveAxisIngress(MechShmLayout* shm, ref SupervisedAxis sa, ulong nowNs) nothrow @nogc {
    double rawFb = 0.0;
    bool   fbOk  = false;
    if (sa.cfg.pos_feedback_len > 0) {
        readValveFeedbackSlot(shm, sa.pins.sPosFeedback, rawFb, fbOk);
    }

    bool homeSw = resolveHardwarePin(shm, sa.cfg.pin_home_len,    sa.pins.sPinHome,   sa.cfg.pin_home_invert);
    bool limNeg = resolveHardwarePin(shm, sa.cfg.pin_lim_neg_len, sa.pins.sPinLimNeg, sa.cfg.pin_lim_neg_invert);
    bool limPos = resolveHardwarePin(shm, sa.cfg.pin_lim_pos_len, sa.pins.sPinLimPos, sa.cfg.pin_lim_pos_invert);
    bool estop  = resolveHardwarePin(shm, sa.cfg.pin_estop_len,   sa.pins.sPinEStop,  sa.cfg.pin_estop_invert);
    filterAxisSwitchInputsNogc(sa, homeSw, limNeg, limPos, true);

    stepValveAxisGuards(shm, sa, fbOk, estop, nowNs);

    if (!supIsFinite(sa.zeroPulseOffset)) sa.zeroPulseOffset = 0.0;
    double actualPos = fbOk ? (computeValveRawScaled(sa, rawFb) - sa.zeroPulseOffset) : sa.prevValvePos;
    if (!supIsFinite(actualPos)) actualPos = 0.0;

    double actualVel = sa.prevValveVel;
    if (fbOk) {
        if (sa.hasPrevValvePos && sa.prevValvePosNs > 0UL && nowNs > sa.prevValvePosNs) {
            double dt = cast(double)(nowNs - sa.prevValvePosNs) / 1_000_000_000.0;
            if (dt >= 0.0002) {
                double instVel = (actualPos - sa.prevValvePos) / dt;
                if (supIsFinite(instVel)) {
                    actualVel = 0.35 * instVel + 0.65 * sa.prevValveVel;
                }
                sa.prevValvePos   = actualPos;
                sa.prevValveVel   = actualVel;
                sa.prevValvePosNs = nowNs;
            }
        } else {
            sa.hasPrevValvePos = true;
            sa.prevValvePos    = actualPos;
            sa.prevValveVel    = 0.0;
            sa.prevValvePosNs  = nowNs;
            actualVel          = 0.0;
        }
    } else {
        actualVel       = 0.0;
        sa.prevValveVel = 0.0;
    }

    bool isFaulted = estop || sa.chatterFaultLatched || sa.feedbackFaultLatched || sa.runawayFaultLatched || sa.slipFaultLatched || sa.stallFaultLatched || sa.masterFaultLatched;
    int  faultCode = estop ? -2
        : (sa.chatterFaultLatched  ? AXIS_FAULT_SENSOR_CHATTER
        : (sa.feedbackFaultLatched ? AXIS_FAULT_FEEDBACK_STALE
        : (sa.runawayFaultLatched  ? AXIS_FAULT_MOTOR_RUNAWAY
        : (sa.slipFaultLatched     ? AXIS_FAULT_MOTOR_SLIP
        : (sa.stallFaultLatched    ? AXIS_FAULT_VALVE_STALL
        : (sa.masterFaultLatched   ? AXIS_FAULT_MASTER_AXIS : 0))))));
    bool isEnabled = sa.valveArmed && !isFaulted && fbOk;

    supWriteFloat(shm, sa.ax.sActualPos,  actualPos,  nowNs);
    supWriteFloat(shm, sa.ax.sActualVel,  actualVel,  nowNs);
    supWriteBool (shm, sa.ax.sIsEnabled,  isEnabled,  nowNs);
    supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
    supWriteBool (shm, sa.ax.sIsFaulted,  isFaulted,  nowNs);
    supWriteInt  (shm, sa.ax.sFaultCode,  faultCode,  nowNs);
    supWriteBool (shm, sa.ax.sHomeSwitch, homeSw,     nowNs);
    supWriteBool (shm, sa.ax.sLimNeg,     limNeg,     nowNs);
    supWriteBool (shm, sa.ax.sLimPos,     limPos,     nowNs);
    supWriteBool (shm, sa.ax.sEStop,      estop,      nowNs);

    if (estop) {
        writeValveOutputsOff(shm, sa, nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
        supWriteFloat(shm, sa.ax.sTargetVel,  0.0,       nowNs);
        supWriteBool (shm, sa.ax.sJogFwd,     false,     nowNs);
        supWriteBool (shm, sa.ax.sJogRev,     false,     nowNs);
        supWriteBool (shm, sa.ax.sMoveAbs,    false,     nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
        supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);
        sa.pullInState   = PullInState.Idle;
        sa.homeState     = HomeState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
        return;
    }

    if (limNeg) {
        if (supReadBool(shm, sa.ax.sJogRev)) supWriteBool(shm, sa.ax.sJogRev, false, nowNs);
        double curTgt = supReadFloat(shm, sa.ax.sTargetPos);
        if (curTgt < actualPos) {
            supWriteFloat(shm, sa.ax.sTargetPos, actualPos, nowNs);
            sa.goalTargetPos = actualPos;
        }
        if (supReadFloat(shm, sa.ax.sTargetVel) < 0.0) supWriteFloat(shm, sa.ax.sTargetVel, 0.0, nowNs);
    }
    if (limPos) {
        if (supReadBool(shm, sa.ax.sJogFwd)) supWriteBool(shm, sa.ax.sJogFwd, false, nowNs);
        double curTgt = supReadFloat(shm, sa.ax.sTargetPos);
        if (curTgt > actualPos) {
            supWriteFloat(shm, sa.ax.sTargetPos, actualPos, nowNs);
            sa.goalTargetPos = actualPos;
        }
        if (supReadFloat(shm, sa.ax.sTargetVel) > 0.0) supWriteFloat(shm, sa.ax.sTargetVel, 0.0, nowNs);
    }

    bool cmdEnable      = supReadBool(shm, sa.ax.sEnable);
    bool effManualLease = supReadBool(shm, sa.ax.sManualLease);
    int  cmdMode        = cast(int)supReadInt(shm, sa.ax.sMode);
    bool cmdMoveAbs     = supReadBool(shm, sa.ax.sMoveAbs);

    bool preservePendingMove = fbOk && cmdEnable && isEnabled && !isFaulted && !effManualLease &&
                               (cmdMode == AxisMode.PositionChase || cmdMoveAbs ||
                                (sa.cfg.follow_master_len > 0 && cmdMode != AxisMode.HomeSearch)) &&
                               (!sa.cfg.require_homing || sa.isHomed);
    if (!preservePendingMove) {
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
        sa.pullInState   = PullInState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
    }
}

private bool checkFollowMasterHealthy(MechShmLayout* shm, ref SupervisedAxis sa, uint selfIdx, uint count, double dtSec, out double mActPos, out bool masterEnablingHandshake, out uint curMasterBootGen, out bool masterHasBootGen, out double gearDtSec) nothrow @nogc {
    mActPos                 = 0.0;
    masterEnablingHandshake = false;
    curMasterBootGen        = 0U;
    masterHasBootGen        = false;
    gearDtSec               = dtSec;

    const(char)[] masterNm = sa.cfg.follow_master[0 .. sa.cfg.follow_master_len];
    int masterIdx = -1;
    for (uint m = 0; m < count; ++m) {
        if (m == selfIdx) continue;
        if (g_supervised_axes[m].cfg.enabled_cfg &&
            shmAsciiEqualsCI(g_supervised_axes[m].cfg.name[0 .. g_supervised_axes[m].cfg.nameLen], masterNm)) {
            masterIdx = cast(int)m;
            break;
        }
    }
    if (masterIdx < 0) return false;

    auto ma = &g_supervised_axes[masterIdx];
    refreshAxisSlotsIfSchemaChanged(shm, *ma);
    bool mEstop   = resolveHardwarePin(shm, ma.cfg.pin_estop_len, ma.pins.sPinEStop, ma.cfg.pin_estop_invert);
    bool mHomedOk = (!ma.cfg.require_homing || ma.isHomed);

    if (ma.cfg.drive_mode != AxisDriveMode.Cia402) {
        double mRawFb = 0.0;
        bool   mFbOk  = false;
        if (ma.cfg.pos_feedback_len > 0) readValveFeedbackSlot(shm, ma.pins.sPosFeedback, mRawFb, mFbOk);
        bool mDrvFl = !mFbOk || ma.stallFaultLatched || ma.feedbackFaultLatched || ma.masterFaultLatched;
        bool mCmdEn = supReadBool(shm, ma.ax.sEnable);
        bool mDrvEn = ma.valveArmed && mCmdEn && mFbOk;
        if (!mDrvFl && !mEstop && mHomedOk && mDrvEn) {
            double mOff = supIsFinite(ma.zeroPulseOffset) ? ma.zeroPulseOffset : 0.0;
            mActPos = computeValveRawScaled(*ma, mRawFb) - mOff;
            if (supIsFinite(mActPos)) {
                sa.gearMasterSawEnabled = true;
                return true;
            }
        }
        return false;
    }

    bool mBusUp   = (ma.mot.sEcatBusUp >= 0) ? supReadBool(shm, ma.mot.sEcatBusUp) : true;
    bool mCmdEn   = supReadBool(shm, ma.ax.sEnable) || supReadBool(shm, ma.mot.sEnable);
    bool mDrvEn   = mBusUp && supReadBool(shm, ma.mot.sEnabled);
    bool mDrvFl   = !mBusUp || supReadBool(shm, ma.mot.sFault) || ma.commFaultLatched || ma.masterFaultLatched;
    bool mPosQualOk = (ma.mot.sActualPos >= 0 && ma.mot.sActualPos < cast(int)MECH_MAX_GLOBALS &&
                       shm.globals[ma.mot.sActualPos].quality == GVL_QUALITY_GOOD);
    curMasterBootGen = supReadSlotPad1(shm, ma.mot.sReady);
    masterHasBootGen = ma.hasSeenBootGen || (curMasterBootGen != 0U);
    bool mBootStable = (!sa.gearClutchEngaged || !sa.gearHasMasterBoot || curMasterBootGen == sa.gearMasterBootGen);

    if (ma.mot.sActualPos >= 0 && ma.mot.sActualPos < cast(int)MECH_MAX_GLOBALS) {
        ulong mSampleNs = shm.globals[ma.mot.sActualPos].updated_ns;
        if (sa.lastMasterPosSampleNs > 0UL && mSampleNs > sa.lastMasterPosSampleNs) {
            double mDt = cast(double)(mSampleNs - sa.lastMasterPosSampleNs) / 1_000_000_000.0;
            if (mDt > gearDtSec && mDt <= 0.1) gearDtSec = mDt;
        }
        if (mSampleNs > 0UL) sa.lastMasterPosSampleNs = mSampleNs;
    }

    if (mBusUp && !mDrvFl && !mEstop && mPosQualOk && mHomedOk && mBootStable) {
        double mPpu, mDir;
        getScalingFactors(ma.cfg, mPpu, mDir);
        double mRawPos = supReadFloat(shm, ma.mot.sActualPos);
        double mOff    = supIsFinite(ma.zeroPulseOffset) ? ma.zeroPulseOffset : 0.0;
        mActPos = ((mRawPos - mOff) * mDir) / mPpu;
        if (supIsFinite(mActPos)) {
            if (mDrvEn) {
                sa.gearMasterSawEnabled = true;
                return true;
            } else if (mCmdEn && !sa.gearMasterSawEnabled) {
                masterEnablingHandshake = true;
                return true;
            }
        }
    }
    return false;
}

private void stepValveAxisEgress(MechShmLayout* shm, ref SupervisedAxis sa, uint selfIdx, uint count, ulong nowNs) nothrow @nogc {
    double rawFb = 0.0;
    bool   fbOk  = false;
    if (sa.cfg.pos_feedback_len > 0) {
        readValveFeedbackSlot(shm, sa.pins.sPosFeedback, rawFb, fbOk);
    }

    bool homeSw = resolveHardwarePin(shm, sa.cfg.pin_home_len,    sa.pins.sPinHome,   sa.cfg.pin_home_invert);
    bool limNeg = resolveHardwarePin(shm, sa.cfg.pin_lim_neg_len, sa.pins.sPinLimNeg, sa.cfg.pin_lim_neg_invert);
    bool limPos = resolveHardwarePin(shm, sa.cfg.pin_lim_pos_len, sa.pins.sPinLimPos, sa.cfg.pin_lim_pos_invert);
    bool estop  = resolveHardwarePin(shm, sa.cfg.pin_estop_len,   sa.pins.sPinEStop,  sa.cfg.pin_estop_invert);
    filterAxisSwitchInputsNogc(sa, homeSw, limNeg, limPos, false);

    stepValveAxisGuards(shm, sa, fbOk, estop, nowNs);

    if (!supIsFinite(sa.zeroPulseOffset)) sa.zeroPulseOffset = 0.0;
    double rawScaled = fbOk ? computeValveRawScaled(sa, rawFb) : (sa.prevValvePos + sa.zeroPulseOffset);
    double actualPos = fbOk ? (rawScaled - sa.zeroPulseOffset) : sa.prevValvePos;
    if (!supIsFinite(actualPos)) actualPos = 0.0;
    double actualVel = fbOk ? sa.prevValveVel : 0.0;

    double dtSec = 0.001;
    if (sa.lastEgressNs > 0UL && nowNs > sa.lastEgressNs) {
        dtSec = cast(double)(nowNs - sa.lastEgressNs) / 1_000_000_000.0;
        if (dtSec < 0.00025) dtSec = 0.00025;
        if (dtSec > 0.05)    dtSec = 0.05;
    }
    sa.lastEgressNs = nowNs;

    bool isFaulted = estop || sa.chatterFaultLatched || sa.feedbackFaultLatched || sa.runawayFaultLatched || sa.slipFaultLatched || sa.stallFaultLatched || sa.masterFaultLatched;
    int  faultCode = estop ? -2
        : (sa.chatterFaultLatched  ? AXIS_FAULT_SENSOR_CHATTER
        : (sa.feedbackFaultLatched ? AXIS_FAULT_FEEDBACK_STALE
        : (sa.runawayFaultLatched  ? AXIS_FAULT_MOTOR_RUNAWAY
        : (sa.slipFaultLatched     ? AXIS_FAULT_MOTOR_SLIP
        : (sa.stallFaultLatched    ? AXIS_FAULT_VALVE_STALL
        : (sa.masterFaultLatched   ? AXIS_FAULT_MASTER_AXIS : 0))))));
    bool isEnabled = sa.valveArmed && !isFaulted && fbOk;

    supWriteFloat(shm, sa.ax.sActualPos,  actualPos,  nowNs);
    supWriteFloat(shm, sa.ax.sActualVel,  actualVel,  nowNs);
    supWriteBool (shm, sa.ax.sIsEnabled,  isEnabled,  nowNs);
    supWriteBool (shm, sa.ax.sIsFaulted,  isFaulted,  nowNs);
    supWriteInt  (shm, sa.ax.sFaultCode,  faultCode,  nowNs);
    supWriteBool (shm, sa.ax.sHomeSwitch, homeSw,     nowNs);
    supWriteBool (shm, sa.ax.sLimNeg,     limNeg,     nowNs);
    supWriteBool (shm, sa.ax.sLimPos,     limPos,     nowNs);
    supWriteBool (shm, sa.ax.sEStop,      estop,      nowNs);

    {
        import runtime.sandbox_exec : isNativeMemTrapLatched;
        import scheduler : isRtExecutionPermittedForLiveHw;
        const bool memTrap  = isNativeMemTrapLatched();
        const bool deadWr   = isShmDeadWriterFaultLatched();
        const bool rtDenied = !isRtExecutionPermittedForLiveHw(shm);
        if (memTrap || deadWr || rtDenied) {
            const int fCode = memTrap ? AXIS_FAULT_NATIVE_MEM_TRAP
                            : (deadWr ? AXIS_FAULT_SHM_DEAD_WRITER : AXIS_FAULT_RT_REQUIREMENTS);
            writeValveOutputsOff(shm, sa, nowNs);
            sa.valveArmed = false;
            supWriteBool(shm, sa.ax.sEnable,    false, nowNs);
            supWriteBool(shm, sa.ax.sIsEnabled, false, nowNs);
            supWriteBool(shm, sa.ax.sIsFaulted, true,  nowNs);
            supWriteInt (shm, sa.ax.sFaultCode, fCode, nowNs);
            return;
        }
    }

    AxisEgressCmdBundle cmdSnap;
    if (!snapshotAxisCommandBundleNogc(shm, sa, nowNs, cmdSnap)) {
        writeValveOutputsOff(shm, sa, nowNs);
        sa.valveArmed = false;
        supWriteBool(shm, sa.ax.sEnable,    false, nowNs);
        supWriteBool(shm, sa.ax.sIsEnabled, false, nowNs);
        supWriteBool(shm, sa.ax.sIsFaulted, true,  nowNs);
        supWriteInt (shm, sa.ax.sFaultCode, AXIS_FAULT_SHM_DEAD_WRITER, nowNs);
        return;
    }
    bool   cmdEnable      = cmdSnap.cmdEnable;
    bool   effManualLease = cmdSnap.effManualLease;
    int    cmdMode        = cmdSnap.cmdMode;
    double cmdTargetPos   = cmdSnap.cmdTargetPos;
    double cmdTargetVel   = cmdSnap.cmdTargetVel;
    double cmdProfVel     = cmdSnap.cmdProfVel;
    double cmdProfAcc     = cmdSnap.cmdProfAcc;
    double cmdProfDec     = cmdSnap.cmdProfDec;
    double cmdNudge       = cmdSnap.cmdNudge;
    bool   cmdJogFwd      = cmdSnap.cmdJogFwd;
    bool   cmdJogRev      = cmdSnap.cmdJogRev;
    bool   cmdMoveAbs     = cmdSnap.cmdMoveAbs;

    double effVel = supClampDynamic(cmdProfVel, sa.cfg.default_vel,   sa.cfg.max_vel);
    double effAcc = supClampDynamic(cmdProfAcc, sa.cfg.default_accel, sa.cfg.max_accel);
    double effDec = supClampDynamic(cmdProfDec, sa.cfg.default_decel, sa.cfg.max_decel);
    supWriteFloat(shm, sa.ax.sProfileVel,   effVel, nowNs);
    supWriteFloat(shm, sa.ax.sProfileAccel, effAcc, nowNs);
    supWriteFloat(shm, sa.ax.sProfileDecel, effDec, nowNs);

    double maxVelLim = (supIsFinite(sa.cfg.max_vel) && sa.cfg.max_vel > 0.0) ? sa.cfg.max_vel : 10.0;
    double velCeilPct = supClamp((effVel / maxVelLim) * 100.0, 5.0, 100.0);
    if (!supIsFinite(cmdTargetVel)) cmdTargetVel = 0.0;
    cmdTargetVel = supClamp(cmdTargetVel, -maxVelLim, maxVelLim);

    if (cmdMoveAbs) {
        supWriteBool(shm, sa.ax.sMoveAbs, false, nowNs);
        cmdMode = AxisMode.PositionChase;
        supWriteInt(shm, sa.ax.sMode, cmdMode, nowNs);
    }
    if (cmdJogFwd != cmdJogRev) {
        double jMag = (fabs(cmdTargetVel) > 1e-6) ? fabs(cmdTargetVel) : effVel;
        cmdTargetVel = cmdJogFwd ? jMag : -jMag;
        cmdMode      = AxisMode.VelocityChase;
    } else if (cmdJogFwd && cmdJogRev) {
        cmdTargetVel = 0.0;
        cmdMode      = AxisMode.VelocityChase;
    }

    double softLo = (sa.cfg.soft_min <= sa.cfg.soft_max) ? sa.cfg.soft_min : sa.cfg.soft_max;
    double softHi = (sa.cfg.soft_min <= sa.cfg.soft_max) ? sa.cfg.soft_max : sa.cfg.soft_min;
    double inBand = (supIsFinite(sa.cfg.in_pos_band) && sa.cfg.in_pos_band > 0.0) ? sa.cfg.in_pos_band : 0.015;
    double appWin = (supIsFinite(sa.cfg.approach_window) && sa.cfg.approach_window > inBand)
        ? sa.cfg.approach_window
        : inBand;

    // 0. Cause-and-Effect Safety Interlock Override
    {
        import runtime.control_plane : isSupervisedAxisInterlockTrippedNogc;
        bool ilBlockEnable = false;
        bool ilBlockMotion = false;
        if (isSupervisedAxisInterlockTrippedNogc(sa.cfg.name[0 .. sa.cfg.nameLen], ilBlockEnable, ilBlockMotion)) {
            writeValveOutputsOff(shm, sa, nowNs);
            sa.gearClutchEngaged = false;
            if (ilBlockEnable) {
                sa.valveArmed = false;
                supWriteBool(shm, sa.ax.sEnable, false, nowNs);
                sa.prevValveCmdEnable = supReadBool(shm, sa.ax.sEnable);
                supWriteBool(shm, sa.ax.sIsEnabled, false, nowNs);
            }
            supWriteBool (shm, sa.ax.sJogFwd,     false,     nowNs);
            supWriteBool (shm, sa.ax.sJogRev,     false,     nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sTargetVel,  0.0,       nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed,nowNs);
            sa.pullInState   = PullInState.Idle;
            sa.homeState     = HomeState.Idle;
            sa.hasGoalTarget = true;
            sa.goalTargetPos = actualPos;
            sa.prevCmdMode   = AxisMode.Disabled;
            return;
        }
    }

    // Clutched Electronic Gearing (FollowAxis) across ANY bus!
    if (sa.cfg.follow_master_len == 0 || !isEnabled || isFaulted ||
        effManualLease || cmdMode == AxisMode.HomeSearch || (sa.cfg.require_homing && !sa.isHomed)) {
        sa.gearClutchEngaged    = false;
        sa.gearMasterSawEnabled = false;
    } else {
        double mActPos = 0.0;
        bool   mHandshake = false;
        uint   mBootGen   = 0U;
        bool   mHasBoot   = false;
        double gearDtSec  = dtSec;
        if (!checkFollowMasterHealthy(shm, sa, selfIdx, count, dtSec, mActPos, mHandshake, mBootGen, mHasBoot, gearDtSec)) {
            writeValveOutputsOff(shm, sa, nowNs);
            sa.masterFaultLatched   = true;
            sa.gearClutchEngaged    = false;
            sa.gearMasterSawEnabled = false;
            sa.valveArmed           = false;
            supWriteBool(shm, sa.ax.sEnable, false, nowNs);
            sa.prevValveCmdEnable   = supReadBool(shm, sa.ax.sEnable);
            supWriteBool (shm, sa.ax.sIsEnabled,  false,                  nowNs);
            supWriteBool (shm, sa.ax.sIsFaulted,  true,                   nowNs);
            supWriteInt  (shm, sa.ax.sFaultCode,  AXIS_FAULT_MASTER_AXIS, nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,              nowNs);
            supWriteFloat(shm, sa.ax.sTargetVel,  0.0,                    nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,                    nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,                  nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,                  nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,                  nowNs);
            sa.pullInState   = PullInState.Idle;
            sa.homeState     = HomeState.Idle;
            sa.hasGoalTarget = true;
            sa.goalTargetPos = actualPos;
            sa.prevCmdMode   = AxisMode.Disabled;
            return;
        }

        double rDen = (supIsFinite(sa.cfg.follow_ratio_den) && fabs(sa.cfg.follow_ratio_den) > 1e-9)
            ? sa.cfg.follow_ratio_den
            : 1.0;
        double rNum = supIsFinite(sa.cfg.follow_ratio_num) ? sa.cfg.follow_ratio_num : 1.0;
        if (!sa.gearClutchEngaged) {
            sa.gearClutchEngaged   = true;
            sa.gearMasterAnchorPos = mActPos;
            sa.gearSlaveAnchorPos  = actualPos;
            sa.gearLastCmdPos      = actualPos;
            sa.gearMasterBootGen   = mBootGen;
            sa.gearHasMasterBoot   = mHasBoot;
        }
        double desiredGearPos = mHandshake
            ? sa.gearSlaveAnchorPos
            : (sa.gearSlaveAnchorPos + (mActPos - sa.gearMasterAnchorPos) * (rNum / rDen));
        double maxStep = maxVelLim * gearDtSec;
        if (maxStep > 0.0) {
            double stepDelta = desiredGearPos - sa.gearLastCmdPos;
            if (stepDelta > maxStep)       desiredGearPos = sa.gearLastCmdPos + maxStep;
            else if (stepDelta < -maxStep) desiredGearPos = sa.gearLastCmdPos - maxStep;
        }
        desiredGearPos = supClamp(desiredGearPos, softLo, softHi);
        if (limNeg && desiredGearPos < actualPos) desiredGearPos = actualPos;
        if (limPos && desiredGearPos > actualPos) desiredGearPos = actualPos;

        sa.gearLastCmdPos = desiredGearPos;
        cmdTargetPos      = desiredGearPos;
        cmdNudge          = 0.0;
        cmdMode           = AxisMode.PositionChase;
    }

    if (estop || effManualLease || !cmdEnable || !isEnabled || isFaulted) {
        if (!effManualLease) writeValveOutputsOff(shm, sa, nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
        supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
        supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
        sa.pullInState   = PullInState.Idle;
        sa.homeState     = HomeState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
        sa.prevCmdMode   = AxisMode.Disabled;
        return;
    }

    // Mode 0: Disabled (armed, coils off, bumpless tracking)
    if (cmdMode == AxisMode.Disabled) {
        writeValveOutputsOff(shm, sa, nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
        supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
        supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
        sa.pullInState   = PullInState.Idle;
        sa.homeState     = HomeState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
        sa.prevCmdMode   = cmdMode;
        return;
    }

    // Mode 2: VelocityChase / JogFwd / JogRev
    if (cmdMode == AxisMode.VelocityChase) {
        sa.pullInState   = PullInState.Idle;
        sa.homeState     = HomeState.Idle;
        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;

        double vCmd = cmdTargetVel;
        if (limNeg && vCmd < 0.0) {
            vCmd = 0.0;
            if (supReadBool(shm, sa.ax.sJogRev)) supWriteBool(shm, sa.ax.sJogRev, false, nowNs);
        }
        if (limPos && vCmd > 0.0) {
            vCmd = 0.0;
            if (supReadBool(shm, sa.ax.sJogFwd)) supWriteBool(shm, sa.ax.sJogFwd, false, nowNs);
        }
        if (!sa.cfg.require_homing || sa.isHomed) {
            if (actualPos <= softLo && vCmd < 0.0) vCmd = 0.0;
            if (actualPos >= softHi && vCmd > 0.0) vCmd = 0.0;
        }
        supWriteFloat(shm, sa.ax.sTargetVel,  vCmd,      nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);

        int jDir = (fabs(vCmd) <= 1e-6) ? 0 : ((vCmd > 0.0) ? 1 : -1);
        bool nearSoft = (!sa.cfg.require_homing || sa.isHomed) &&
                        ((jDir > 0 && (softHi - actualPos) <= appWin) ||
                         (jDir < 0 && (actualPos - softLo) <= appWin));
        bool jFast = (jDir != 0) && !nearSoft && (fabs(vCmd) > sa.cfg.home_latch_vel * 1.5);

        if (sa.cfg.drive_mode == AxisDriveMode.Valve2Coil) {
            writeValve2CoilOutputs(shm, sa, jDir, jFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, jDir, actualPos, inBand, nowNs)) return;
        } else if (sa.cfg.drive_mode == AxisDriveMode.MotorPwmDir) {
            double minPct = supClamp(sa.cfg.min_pwm_pct, 0.0, 100.0);
            double maxPct = supClamp(sa.cfg.max_pwm_pct, minPct, 100.0);
            double duty   = (jDir == 0) ? 0.0 : (nearSoft ? minPct : supClamp((fabs(vCmd) / maxVelLim) * maxPct, minPct, maxPct));
            bool driven   = writeMotorPwmDirOutputs(shm, sa, jDir, duty, nowNs);
            if (checkMotorPwmWatchdog(shm, sa, driven, jDir, actualPos, inBand, nowNs)) return;
        } else {
            double pct = (jDir == 0) ? 0.0 : ((vCmd / maxVelLim) * 100.0);
            writeValvePropAoOutputs(shm, sa, pct, velCeilPct, jFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, jDir, actualPos, inBand, nowNs)) return;
        }

        supWriteBool(shm, sa.ax.sAtTarget, false,           nowNs);
        supWriteBool(shm, sa.ax.sInPos,    false,           nowNs);
        supWriteBool(shm, sa.ax.sIsBusy,   (jDir != 0),     nowNs);
        supWriteBool(shm, sa.ax.sIsHomed,  sa.isHomed,      nowNs);
        sa.prevCmdMode = cmdMode;
        return;
    }

    // Mode 3: Two-stage HomeSearch (SeekFast via fast_out_tag -> BackOff/LatchSlow creep)
    if (cmdMode == AxisMode.HomeSearch) {
        sa.pullInState = PullInState.Idle;
        int    hDir    = (sa.cfg.home_dir >= 0) ? 1 : -1;
        double vSearch = supClampDynamic(sa.cfg.home_search_vel, 0.75, maxVelLim);
        double vLatch  = supClampDynamic(sa.cfg.home_latch_vel,  0.15, maxVelLim);

        if (sa.prevCmdMode != AxisMode.HomeSearch) {
            sa.homeSettleScans = 0;
            if (sa.cfg.pin_home_len == 0) {
                double zOff = rawScaled - sa.cfg.home_offset;
                sa.zeroPulseOffset = supIsFinite(zOff) ? zOff : 0.0;
                actualPos          = supIsFinite(zOff) ? sa.cfg.home_offset : rawScaled;
                sa.prevValvePos    = actualPos;
                sa.isHomed         = supIsFinite(zOff);
                sa.homeState       = HomeState.Done;
            } else {
                sa.isHomed   = false;
                sa.homeState = homeSw ? HomeState.BackOff : HomeState.SeekFast;
            }
        }

        int    moveDir  = 0;
        bool   useFast  = false;
        double vHomeEng = 0.0;
        if (sa.homeState == HomeState.SeekFast) {
            bool hitSearchLim = (hDir < 0) ? limNeg : limPos;
            if (homeSw || hitSearchLim) {
                sa.homeState       = HomeState.BackOff;
                sa.homeSettleScans = 0;
            } else {
                moveDir  = hDir;
                useFast  = true;
                vHomeEng = cast(double)hDir * vSearch;
            }
        } else if (sa.homeState == HomeState.BackOff) {
            bool hitBackLim = (hDir < 0) ? limPos : limNeg;
            if (!homeSw) {
                sa.homeSettleScans++;
                if (sa.homeSettleScans >= 2) {
                    sa.homeState       = HomeState.LatchSlow;
                    sa.homeSettleScans = 0;
                } else {
                    moveDir  = -hDir;
                    useFast  = false;
                    vHomeEng = -cast(double)hDir * vLatch;
                }
            } else if (!hitBackLim) {
                sa.homeSettleScans = 0;
                moveDir  = -hDir;
                useFast  = false;
                vHomeEng = -cast(double)hDir * vLatch;
            }
        } else if (sa.homeState == HomeState.LatchSlow) {
            bool hitSearchLim = (hDir < 0) ? limNeg : limPos;
            if (homeSw) {
                double zOff = rawScaled - sa.cfg.home_offset;
                sa.zeroPulseOffset = supIsFinite(zOff) ? zOff : 0.0;
                actualPos          = supIsFinite(zOff) ? sa.cfg.home_offset : rawScaled;
                sa.prevValvePos    = actualPos;
                sa.isHomed         = supIsFinite(zOff);
                sa.homeState       = HomeState.Done;
            } else if (!hitSearchLim) {
                moveDir  = hDir;
                useFast  = false;
                vHomeEng = cast(double)hDir * vLatch;
            }
        }

        if (sa.cfg.drive_mode == AxisDriveMode.Valve2Coil) {
            writeValve2CoilOutputs(shm, sa, moveDir, useFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, moveDir, actualPos, inBand, nowNs)) return;
        } else if (sa.cfg.drive_mode == AxisDriveMode.MotorPwmDir) {
            double minPct = supClamp(sa.cfg.min_pwm_pct, 0.0, 100.0);
            double maxPct = supClamp(sa.cfg.max_pwm_pct, minPct, 100.0);
            double duty   = (moveDir == 0) ? 0.0 : (useFast ? supClamp((fabs(vHomeEng) / maxVelLim) * maxPct, minPct, maxPct) : minPct);
            bool driven   = writeMotorPwmDirOutputs(shm, sa, moveDir, duty, nowNs);
            if (checkMotorPwmWatchdog(shm, sa, driven, moveDir, actualPos, inBand, nowNs)) return;
        } else {
            double pct = (moveDir == 0) ? 0.0 : ((vHomeEng / maxVelLim) * 100.0);
            writeValvePropAoOutputs(shm, sa, pct, velCeilPct, useFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, moveDir, actualPos, inBand, nowNs)) return;
        }

        sa.hasGoalTarget = true;
        sa.goalTargetPos = actualPos;
        supWriteFloat(shm, sa.ax.sActualPos,  actualPos,  nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
        supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
        supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,     (sa.homeState != HomeState.Done && sa.homeState != HomeState.Idle), nowNs);
        sa.prevCmdMode = cmdMode;
        return;
    }

    // Mode 1: PositionChase (Two-stage approach_window + in_pos_band anti-chatter deadband)
    if (cmdMode == AxisMode.PositionChase) {
        sa.homeState = HomeState.Idle;
        if (sa.cfg.require_homing && !sa.isHomed) {
            writeValveOutputsOff(shm, sa, nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
            sa.pullInState   = PullInState.Idle;
            sa.hasGoalTarget = true;
            sa.goalTargetPos = actualPos;
            sa.prevCmdMode   = cmdMode;
            return;
        }

        if (supIsFinite(cmdNudge) && fabs(cmdNudge) > 0.0) {
            cmdTargetPos += cmdNudge;
            cmdNudge = 0.0;
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0, nowNs);
        }
        if (!supIsFinite(cmdTargetPos)) cmdTargetPos = actualPos;
        cmdTargetPos = supClamp(cmdTargetPos, softLo, softHi);
        if (limNeg && cmdTargetPos < actualPos) cmdTargetPos = actualPos;
        if (limPos && cmdTargetPos > actualPos) cmdTargetPos = actualPos;
        supWriteFloat(shm, sa.ax.sTargetPos, cmdTargetPos, nowNs);

        sa.hasGoalTarget = true;
        sa.goalTargetPos = cmdTargetPos;

        double err = cmdTargetPos - actualPos;
        if (fabs(err) <= inBand) {
            // Inside in_pos_band: turn BOTH coils OFF and set InPos = 1 (zero chatter!)
            writeValveOutputsOff(shm, sa, nowNs);
            supWriteBool(shm, sa.ax.sAtTarget, true,       nowNs);
            supWriteBool(shm, sa.ax.sInPos,    true,       nowNs);
            supWriteBool(shm, sa.ax.sIsBusy,   false,      nowNs);
            supWriteBool(shm, sa.ax.sIsHomed,  sa.isHomed, nowNs);
            sa.prevCmdMode = cmdMode;
            return;
        }

        int  moveDir = (err > 0.0) ? 1 : -1;
        bool useFast = (fabs(err) > appWin);
        if (sa.cfg.drive_mode == AxisDriveMode.Valve2Coil) {
            writeValve2CoilOutputs(shm, sa, moveDir, useFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, moveDir, actualPos, inBand, nowNs)) return;
        } else if (sa.cfg.drive_mode == AxisDriveMode.MotorPwmDir) {
            double minPct = supClamp(sa.cfg.min_pwm_pct, 0.0, 100.0);
            double maxPct = supClamp(sa.cfg.max_pwm_pct, minPct, 100.0);
            double topPct = supClamp(maxPct * (velCeilPct / 100.0), minPct, maxPct);
            double duty   = topPct;
            if (appWin > inBand && fabs(err) < appWin) {
                double frac = (fabs(err) - inBand) / (appWin - inBand);
                duty = minPct + supClamp(frac, 0.0, 1.0) * (topPct - minPct);
            }
            bool driven = writeMotorPwmDirOutputs(shm, sa, moveDir, duty, nowNs);
            if (checkMotorPwmWatchdog(shm, sa, driven, moveDir, actualPos, inBand, nowNs)) return;
        } else {
            double kp = (supIsFinite(sa.cfg.prop_kp) && sa.cfg.prop_kp > 0.0) ? sa.cfg.prop_kp : 25.0;
            writeValvePropAoOutputs(shm, sa, err * kp, velCeilPct, useFast, nowNs);
            if (checkValveStallWatchdog(shm, sa, moveDir, actualPos, inBand, nowNs)) return;
        }

        supWriteBool(shm, sa.ax.sAtTarget, false,      nowNs);
        supWriteBool(shm, sa.ax.sInPos,    false,      nowNs);
        supWriteBool(shm, sa.ax.sIsBusy,   true,       nowNs);
        supWriteBool(shm, sa.ax.sIsHomed,  sa.isHomed, nowNs);
        sa.prevCmdMode = cmdMode;
        return;
    }

    writeValveOutputsOff(shm, sa, nowNs);
    supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
    supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
    supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
    supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
    supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
    supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
    sa.prevCmdMode = cmdMode;
}

// ============================================================================
// PHASE 4.1: Deterministic Top-of-Scan Ingress Pass (@nogc nothrow)
// ============================================================================

void axisSupervisorIngress(MechShmLayout* shm = null, ulong nowNs = 0UL) nothrow @nogc {
    if (shm is null) shm = g_mech_shm;
    if (shm is null) return;

    ulong scanNowNs = (nowNs != 0UL) ? nowNs : monotonicNs();
    {
        import runtime.patchbay : patchbayScanDigitalInputEdges;
        patchbayScanDigitalInputEdges(shm, scanNowNs);
    }

    acquireAxisSupLock();
    scope(exit) releaseAxisSupLock();

    nowNs = scanNowNs;
    uint count = g_supervised_axis_count;
    if (count > MAX_SUPERVISED_AXES) count = cast(uint)MAX_SUPERVISED_AXES;

    for (uint i = 0; i < count; ++i) {
        auto sa = &g_supervised_axes[i];
        if (!sa.cfg.enabled_cfg) continue;

        refreshAxisSlotsIfSchemaChanged(shm, *sa);

        if (sa.cfg.drive_mode != AxisDriveMode.Cia402) {
            stepValveAxisIngress(shm, *sa, nowNs);
            continue;
        }

        bool busUp = true;
        stepAxisBusAndBootGuards(shm, *sa, nowNs, busUp);

        double ppu, dirSign;
        getScalingFactors(sa.cfg, ppu, dirSign);

        // 1. Scale raw pulse feedback into engineering units
        if (!supIsFinite(sa.zeroPulseOffset)) sa.zeroPulseOffset = 0.0;
        double rawPos    = supReadFloat(shm, sa.mot.sActualPos);
        double rawVel    = supReadFloat(shm, sa.mot.sActualVel);
        double actualPos = ((rawPos - sa.zeroPulseOffset) * dirSign) / ppu;
        double actualVel = (rawVel * dirSign) / ppu;
        if (!supIsFinite(actualPos)) actualPos = 0.0;
        if (!supIsFinite(actualVel)) actualVel = 0.0;

        // 2. Read pre-resolved cross-bus hardware limit pins and apply active-low invert polarity + bounce/chatter filter
        bool homeSw = resolveHardwarePin(shm, sa.cfg.pin_home_len,    sa.pins.sPinHome,   sa.cfg.pin_home_invert);
        bool limNeg = resolveHardwarePin(shm, sa.cfg.pin_lim_neg_len, sa.pins.sPinLimNeg, sa.cfg.pin_lim_neg_invert);
        bool limPos = resolveHardwarePin(shm, sa.cfg.pin_lim_pos_len, sa.pins.sPinLimPos, sa.cfg.pin_lim_pos_invert);
        bool estop  = resolveHardwarePin(shm, sa.cfg.pin_estop_len,   sa.pins.sPinEStop,  sa.cfg.pin_estop_invert);
        filterAxisSwitchInputsNogc(*sa, homeSw, limNeg, limPos, true);

        bool drvEnabled = busUp && supReadBool(shm, sa.mot.sEnabled);
        bool hwDrvFault = busUp && supReadBool(shm, sa.mot.sFault);
        int  drvErrCode = busUp ? cast(int)supReadInt(shm, sa.mot.sErrorCode) : 0;

        bool isEnabled = drvEnabled && !estop && !sa.commFaultLatched && !sa.masterFaultLatched && !sa.chatterFaultLatched;
        bool isFaulted = estop || hwDrvFault || sa.commFaultLatched || sa.masterFaultLatched || sa.chatterFaultLatched;
        int  faultCode = estop ? -2 : (hwDrvFault ? (drvErrCode != 0 ? drvErrCode : -1)
                        : (sa.chatterFaultLatched ? AXIS_FAULT_SENSOR_CHATTER
                        : (sa.commFaultLatched ? AXIS_FAULT_COMM_LOSS
                        : (sa.masterFaultLatched ? AXIS_FAULT_MASTER_AXIS : 0))));

        supWriteFloat(shm, sa.ax.sActualPos,  actualPos,   nowNs);
        supWriteFloat(shm, sa.ax.sActualVel,  actualVel,   nowNs);
        supWriteBool (shm, sa.ax.sIsEnabled,  isEnabled,   nowNs);
        supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed,  nowNs);
        supWriteBool (shm, sa.ax.sIsFaulted,  isFaulted,   nowNs);
        supWriteInt  (shm, sa.ax.sFaultCode,  faultCode,   nowNs);
        supWriteBool (shm, sa.ax.sHomeSwitch, homeSw,      nowNs);
        supWriteBool (shm, sa.ax.sLimNeg,     limNeg,      nowNs);
        supWriteBool (shm, sa.ax.sLimPos,     limPos,      nowNs);
        supWriteBool (shm, sa.ax.sEStop,      estop,       nowNs);

        // 3. Directional Hardware Interlocks
        if (estop) {
            supWriteBool(shm, sa.mot.sEnable,    false, nowNs);
            supWriteBool(shm, sa.mot.sQuickStop, true,  nowNs);
            supWriteBool(shm, sa.mot.sJogFwd,    false, nowNs);
            supWriteBool(shm, sa.mot.sJogRev,    false, nowNs);
            supWriteBool(shm, sa.mot.sMoveAbs,   false, nowNs);
            supWriteBool(shm, sa.mot.sHome,      false, nowNs);

            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sTargetVel,  0.0,       nowNs);
            supWriteBool (shm, sa.ax.sJogFwd,     false,     nowNs);
            supWriteBool (shm, sa.ax.sJogRev,     false,     nowNs);
            supWriteBool (shm, sa.ax.sMoveAbs,    false,     nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
            continue;
        }

        if (limNeg) {
            enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, -1, nowNs);
            if (supReadBool(shm, sa.ax.sJogRev)) supWriteBool(shm, sa.ax.sJogRev, false, nowNs);
            double curTgt = supReadFloat(shm, sa.ax.sTargetPos);
            if (curTgt < actualPos) {
                supWriteFloat(shm, sa.ax.sTargetPos, actualPos, nowNs);
                sa.goalTargetPos = actualPos;
            }
            double curVel = supReadFloat(shm, sa.ax.sTargetVel);
            if (curVel < 0.0) {
                supWriteFloat(shm, sa.ax.sTargetVel, 0.0, nowNs);
            }
        }
        if (limPos) {
            enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, +1, nowNs);
            if (supReadBool(shm, sa.ax.sJogFwd)) supWriteBool(shm, sa.ax.sJogFwd, false, nowNs);
            double curTgt = supReadFloat(shm, sa.ax.sTargetPos);
            if (curTgt > actualPos) {
                supWriteFloat(shm, sa.ax.sTargetPos, actualPos, nowNs);
                sa.goalTargetPos = actualPos;
            }
            double curVel = supReadFloat(shm, sa.ax.sTargetVel);
            if (curVel > 0.0) {
                supWriteFloat(shm, sa.ax.sTargetVel, 0.0, nowNs);
            }
        }

        // 4. Bumpless Transfer (Anti-Lunge):
        // Whenever !busUp, !Enable, !IsEnabled, IsFaulted, ManualLease == true, Mode != PositionChase,
        // or (require_homing && !IsHomed), continuously overwrite TargetPos = ActualPos,
        // set NudgeDelta = 0.0, and reset any active backlash pull-in state.
        bool cmdEnable      = supReadBool(shm, sa.ax.sEnable);
        bool effManualLease = supReadBool(shm, sa.ax.sManualLease) || supReadBool(shm, sa.mot.sManualLease);
        int  cmdMode        = cast(int)supReadInt(shm, sa.ax.sMode);
        bool cmdMoveAbs     = supReadBool(shm, sa.ax.sMoveAbs);

        bool preservePendingMove = busUp && cmdEnable && !isFaulted && !effManualLease &&
                                   (cmdMode == AxisMode.PositionChase || cmdMoveAbs || (sa.cfg.follow_master_len > 0 && cmdMode != AxisMode.HomeSearch)) &&
                                   (!sa.cfg.require_homing || sa.isHomed);

        if (!preservePendingMove && (!busUp || !cmdEnable || !isEnabled || isFaulted || effManualLease ||
            cmdMode != AxisMode.PositionChase || (sa.cfg.require_homing && !sa.isHomed))) {
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            sa.pullInState              = PullInState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
        }
    }
}

// ============================================================================
// PHASE 4.3: Deterministic Bottom-of-Scan Egress Pass (@nogc nothrow)
// ============================================================================

void axisSupervisorEgress(MechShmLayout* shm = null, ulong nowNs = 0UL) nothrow @nogc {
    if (shm is null) shm = g_mech_shm;
    if (shm is null) return;

    acquireAxisSupLock();
    scope(exit) releaseAxisSupLock();

    if (nowNs == 0UL) nowNs = monotonicNs();
    uint count = g_supervised_axis_count;
    if (count > MAX_SUPERVISED_AXES) count = cast(uint)MAX_SUPERVISED_AXES;

    for (uint i = 0; i < count; ++i) {
        auto sa = &g_supervised_axes[i];
        if (!sa.cfg.enabled_cfg) continue;

        refreshAxisSlotsIfSchemaChanged(shm, *sa);

        if (sa.cfg.drive_mode != AxisDriveMode.Cia402) {
            stepValveAxisEgress(shm, *sa, i, count, nowNs);
            continue;
        }

        bool busUp = true;
        stepAxisBusAndBootGuards(shm, *sa, nowNs, busUp);

        double ppu, dirSign;
        getScalingFactors(sa.cfg, ppu, dirSign);

        if (!supIsFinite(sa.zeroPulseOffset)) sa.zeroPulseOffset = 0.0;
        double rawPos    = supReadFloat(shm, sa.mot.sActualPos);
        double rawVel    = supReadFloat(shm, sa.mot.sActualVel);
        double actualPos = ((rawPos - sa.zeroPulseOffset) * dirSign) / ppu;
        double actualVel = (rawVel * dirSign) / ppu;
        if (!supIsFinite(actualPos)) actualPos = 0.0;
        if (!supIsFinite(actualVel)) actualVel = 0.0;

        bool homeSw = resolveHardwarePin(shm, sa.cfg.pin_home_len,    sa.pins.sPinHome,   sa.cfg.pin_home_invert);
        bool limNeg = resolveHardwarePin(shm, sa.cfg.pin_lim_neg_len, sa.pins.sPinLimNeg, sa.cfg.pin_lim_neg_invert);
        bool limPos = resolveHardwarePin(shm, sa.cfg.pin_lim_pos_len, sa.pins.sPinLimPos, sa.cfg.pin_lim_pos_invert);
        bool estop  = resolveHardwarePin(shm, sa.cfg.pin_estop_len,   sa.pins.sPinEStop,  sa.cfg.pin_estop_invert);
        filterAxisSwitchInputsNogc(*sa, homeSw, limNeg, limPos, false);

        bool drvEnabled       = busUp && supReadBool(shm, sa.mot.sEnabled);
        bool hwDrvFault       = busUp && supReadBool(shm, sa.mot.sFault);
        bool drvTargetReached = busUp && supReadBool(shm, sa.mot.sTargetReached);
        int  drvErrCode       = busUp ? cast(int)supReadInt(shm, sa.mot.sErrorCode) : 0;

        bool isEnabled = drvEnabled && !estop && !sa.commFaultLatched && !sa.masterFaultLatched && !sa.chatterFaultLatched;
        bool isFaulted = estop || hwDrvFault || sa.commFaultLatched || sa.masterFaultLatched || sa.chatterFaultLatched;
        int  faultCode = estop ? -2 : (hwDrvFault ? (drvErrCode != 0 ? drvErrCode : -1)
                        : (sa.chatterFaultLatched ? AXIS_FAULT_SENSOR_CHATTER
                        : (sa.commFaultLatched ? AXIS_FAULT_COMM_LOSS
                        : (sa.masterFaultLatched ? AXIS_FAULT_MASTER_AXIS : 0))));

        supWriteFloat(shm, sa.ax.sActualPos,  actualPos,  nowNs);
        supWriteFloat(shm, sa.ax.sActualVel,  actualVel,  nowNs);
        supWriteBool (shm, sa.ax.sIsEnabled,  isEnabled,  nowNs);
        supWriteBool (shm, sa.ax.sIsFaulted,  isFaulted,  nowNs);
        supWriteInt  (shm, sa.ax.sFaultCode,  faultCode,  nowNs);
        supWriteBool (shm, sa.ax.sHomeSwitch, homeSw,     nowNs);
        supWriteBool (shm, sa.ax.sLimNeg,     limNeg,     nowNs);
        supWriteBool (shm, sa.ax.sLimPos,     limPos,     nowNs);
        supWriteBool (shm, sa.ax.sEStop,      estop,      nowNs);

        double dtSec = 0.001;
        if (sa.lastEgressNs > 0UL && nowNs > sa.lastEgressNs) {
            dtSec = cast(double)(nowNs - sa.lastEgressNs) / 1_000_000_000.0;
            if (dtSec < 0.00025) dtSec = 0.00025;
            if (dtSec > 0.05)    dtSec = 0.05;
        }
        sa.lastEgressNs = nowNs;

        // Enforce tainted-memory latch, dead-writer latch, and MECH_REQUIRE_RT physical actuation lockout
        {
            import runtime.sandbox_exec : isNativeMemTrapLatched;
            import scheduler : isRtExecutionPermittedForLiveHw;
            const bool memTrap  = isNativeMemTrapLatched();
            const bool deadWr   = isShmDeadWriterFaultLatched();
            const bool rtDenied = !isRtExecutionPermittedForLiveHw(shm);
            if (memTrap || deadWr || rtDenied) {
                const int fCode = memTrap ? AXIS_FAULT_NATIVE_MEM_TRAP
                                : (deadWr ? AXIS_FAULT_SHM_DEAD_WRITER : AXIS_FAULT_RT_REQUIREMENTS);
                sa.wasArmed = false;
                sa.gearClutchEngaged = false;
                supWriteBool (shm, sa.ax.sEnable,     false, nowNs);
                supWriteBool (shm, sa.ax.sIsEnabled,  false, nowNs);
                supWriteBool (shm, sa.ax.sIsFaulted,  true,  nowNs);
                supWriteInt  (shm, sa.ax.sFaultCode,  fCode, nowNs);
                supWriteBool (shm, sa.mot.sEnable,    false, nowNs);
                supWriteBool (shm, sa.mot.sJogFwd,    false, nowNs);
                supWriteBool (shm, sa.mot.sJogRev,    false, nowNs);
                supWriteBool (shm, sa.mot.sMoveAbs,   false, nowNs);
                supWriteBool (shm, sa.mot.sHome,      false, nowNs);
                continue;
            }
        }

        // Read writable command / setpoint fields atomically via multi-parameter transaction snapshot
        AxisEgressCmdBundle cmdSnap;
        if (!snapshotAxisCommandBundleNogc(shm, *sa, nowNs, cmdSnap)) {
            sa.wasArmed = false;
            supWriteBool (shm, sa.ax.sEnable,     false,                      nowNs);
            supWriteBool (shm, sa.ax.sIsEnabled,  false,                      nowNs);
            supWriteBool (shm, sa.ax.sIsFaulted,  true,                       nowNs);
            supWriteInt  (shm, sa.ax.sFaultCode,  AXIS_FAULT_SHM_DEAD_WRITER, nowNs);
            supWriteBool (shm, sa.mot.sEnable,    false,                      nowNs);
            continue;
        }
        bool   cmdEnable      = cmdSnap.cmdEnable;
        bool   cmdFaultReset  = cmdSnap.cmdFaultReset;
        bool   effManualLease = cmdSnap.effManualLease;
        int    cmdMode        = cmdSnap.cmdMode;
        double cmdTargetPos   = cmdSnap.cmdTargetPos;
        double cmdTargetVel   = cmdSnap.cmdTargetVel;
        double cmdProfVel     = cmdSnap.cmdProfVel;
        double cmdProfAcc     = cmdSnap.cmdProfAcc;
        double cmdProfDec     = cmdSnap.cmdProfDec;
        double cmdNudge       = cmdSnap.cmdNudge;
        bool   cmdJogFwd      = cmdSnap.cmdJogFwd;
        bool   cmdJogRev      = cmdSnap.cmdJogRev;
        bool   cmdMoveAbs     = cmdSnap.cmdMoveAbs;

        if (cmdEnable || cmdFaultReset || cmdMode != AxisMode.Disabled || cmdJogFwd || cmdJogRev || cmdMoveAbs) {
            sa.supervisorEngaged = true;
        }

        // Dynamic parameter ceilings (substitute default_* if <= 0, clamp to [0, max_*])
        double effVel = supClampDynamic(cmdProfVel, sa.cfg.default_vel,   sa.cfg.max_vel);
        double effAcc = supClampDynamic(cmdProfAcc, sa.cfg.default_accel, sa.cfg.max_accel);
        double effDec = supClampDynamic(cmdProfDec, sa.cfg.default_decel, sa.cfg.max_decel);
        supWriteFloat(shm, sa.ax.sProfileVel,   effVel, nowNs);
        supWriteFloat(shm, sa.ax.sProfileAccel, effAcc, nowNs);
        supWriteFloat(shm, sa.ax.sProfileDecel, effDec, nowNs);

        double maxVelLim = (supIsFinite(sa.cfg.max_vel) && sa.cfg.max_vel > 0.0) ? sa.cfg.max_vel : 10.0;
        if (!supIsFinite(cmdTargetVel)) cmdTargetVel = 0.0;
        cmdTargetVel = supClamp(cmdTargetVel, -maxVelLim, maxVelLim);

        if (cmdMoveAbs) {
            supWriteBool(shm, sa.ax.sMoveAbs, false, nowNs);
            cmdMode = AxisMode.PositionChase;
            supWriteInt(shm, sa.ax.sMode, cmdMode, nowNs);
        }
        if (cmdJogFwd != cmdJogRev) {
            double jMag = (fabs(cmdTargetVel) > 1e-6) ? fabs(cmdTargetVel) : effVel;
            cmdTargetVel = cmdJogFwd ? jMag : -jMag;
            cmdMode      = AxisMode.VelocityChase;
        } else if (cmdJogFwd && cmdJogRev) {
            cmdTargetVel = 0.0;
            cmdMode      = AxisMode.VelocityChase;
        }

        double softLo = (sa.cfg.soft_min <= sa.cfg.soft_max) ? sa.cfg.soft_min : sa.cfg.soft_max;
        double softHi = (sa.cfg.soft_min <= sa.cfg.soft_max) ? sa.cfg.soft_max : sa.cfg.soft_min;
        double deadband = (supIsFinite(sa.cfg.in_pos_deadband) && sa.cfg.in_pos_deadband > 0.0)
            ? sa.cfg.in_pos_deadband
            : 0.002;

        // 0. Cause-and-Effect Safety Interlock Override (overrides ManualLease AND raw MOTION.* commands!)
        {
            import runtime.control_plane : isSupervisedAxisInterlockTrippedNogc;
            bool ilBlockEnable = false;
            bool ilBlockMotion = false;
            if (isSupervisedAxisInterlockTrippedNogc(sa.cfg.name[0 .. sa.cfg.nameLen], ilBlockEnable, ilBlockMotion)) {
                sa.gearClutchEngaged = false;
                if (ilBlockEnable) {
                    cmdEnable = false;
                    supWriteBool(shm, sa.ax.sEnable,  false, nowNs);
                    supWriteBool(shm, sa.mot.sEnable, false, nowNs);
                }
                supWriteBool (shm, sa.mot.sJogFwd,    false,     nowNs);
                supWriteBool (shm, sa.mot.sJogRev,    false,     nowNs);
                supWriteFloat(shm, sa.mot.sJogVel,    0.0,       nowNs);
                supWriteBool (shm, sa.mot.sMoveAbs,   false,     nowNs);
                supWriteBool (shm, sa.mot.sHome,      false,     nowNs);
                supWriteFloat(shm, sa.mot.sTargetPos, cast(double)supClampPulseTarget(rawPos), nowNs);
                supWriteBool (shm, sa.ax.sJogFwd,     false,     nowNs);
                supWriteBool (shm, sa.ax.sJogRev,     false,     nowNs);
                supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
                supWriteFloat(shm, sa.ax.sTargetVel,  0.0,       nowNs);
                supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
                supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
                supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
                supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);
                supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed,nowNs);
                sa.pullInState              = PullInState.Idle;
                sa.homeState                = HomeState.Idle;
                sa.hasGoalTarget            = true;
                sa.goalTargetPos            = actualPos;
                sa.hasDispatchedPulseTarget = false;
                sa.prevCmdMode              = AxisMode.Disabled;
                continue;
            }
        }

        // Master-Slave Clutched Electronic Gearing (@nogc nothrow):
        // Disengage relative clutch whenever slave is disarmed, faulted, under ManualLease, homing, or unhomed.
        if (sa.cfg.follow_master_len == 0 || !busUp || !cmdEnable || isFaulted ||
            effManualLease || cmdMode == AxisMode.HomeSearch || (sa.cfg.require_homing && !sa.isHomed)) {
            sa.gearClutchEngaged    = false;
            sa.gearMasterSawEnabled = false;
        } else {
            double mActPos = 0.0;
            bool masterEnablingHandshake = false;
            uint curMasterBootGen = 0U;
            bool masterHasBootGen = false;
            double gearDtSec = dtSec;
            bool masterHealthy = checkFollowMasterHealthy(
                shm, *sa, i, count, dtSec, mActPos, masterEnablingHandshake, curMasterBootGen, masterHasBootGen, gearDtSec
            );

            if (!masterHealthy) {
                // Master axis faulted, disarmed, unhomed, stale, or rebooted -> immediately drop slave Enable & latch 0xFF20!
                sa.masterFaultLatched       = true;
                sa.gearClutchEngaged        = false;
                sa.gearMasterSawEnabled     = false;
                sa.wasArmed                 = false;
                sa.pullInState              = PullInState.Idle;
                sa.homeState                = HomeState.Idle;
                sa.hasGoalTarget            = true;
                sa.goalTargetPos            = actualPos;
                sa.hasDispatchedPulseTarget = false;
                sa.prevCmdMode              = AxisMode.Disabled;

                supWriteBool (shm, sa.ax.sEnable,     false,                  nowNs);
                supWriteBool (shm, sa.ax.sIsEnabled,  false,                  nowNs);
                supWriteBool (shm, sa.ax.sIsFaulted,  true,                   nowNs);
                supWriteInt  (shm, sa.ax.sFaultCode,  AXIS_FAULT_MASTER_AXIS, nowNs);
                supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,              nowNs);
                supWriteFloat(shm, sa.ax.sTargetVel,  0.0,                    nowNs);
                supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,                    nowNs);
                supWriteBool (shm, sa.ax.sAtTarget,   false,                  nowNs);
                supWriteBool (shm, sa.ax.sInPos,      false,                  nowNs);
                supWriteBool (shm, sa.ax.sIsBusy,     false,                  nowNs);

                supWriteBool (shm, sa.mot.sEnable,    false,                  nowNs);
                supWriteBool (shm, sa.mot.sJogFwd,    false,                  nowNs);
                supWriteBool (shm, sa.mot.sJogRev,    false,                  nowNs);
                supWriteFloat(shm, sa.mot.sJogVel,    0.0,                    nowNs);
                supWriteBool (shm, sa.mot.sMoveAbs,   false,                  nowNs);
                supWriteBool (shm, sa.mot.sHome,      false,                  nowNs);
                supWriteFloat(shm, sa.mot.sTargetPos, cast(double)supClampPulseTarget(rawPos), nowNs);
                continue;
            }

            double rDen = (supIsFinite(sa.cfg.follow_ratio_den) && fabs(sa.cfg.follow_ratio_den) > 1e-9)
                ? sa.cfg.follow_ratio_den
                : 1.0;
            double rNum = supIsFinite(sa.cfg.follow_ratio_num) ? sa.cfg.follow_ratio_num : 1.0;

            if (!sa.gearClutchEngaged) {
                sa.gearClutchEngaged   = true;
                sa.gearMasterAnchorPos = mActPos;
                sa.gearSlaveAnchorPos  = actualPos;
                sa.gearLastCmdPos      = actualPos;
                sa.gearMasterBootGen   = curMasterBootGen;
                sa.gearHasMasterBoot   = masterHasBootGen;
            }

            double desiredGearPos = masterEnablingHandshake
                ? sa.gearSlaveAnchorPos
                : (sa.gearSlaveAnchorPos + (mActPos - sa.gearMasterAnchorPos) * (rNum / rDen));
            double maxStep = maxVelLim * gearDtSec;
            if (maxStep > 0.0) {
                double stepDelta = desiredGearPos - sa.gearLastCmdPos;
                if (stepDelta > maxStep)       desiredGearPos = sa.gearLastCmdPos + maxStep;
                else if (stepDelta < -maxStep) desiredGearPos = sa.gearLastCmdPos - maxStep;
            }
            desiredGearPos = supClamp(desiredGearPos, softLo, softHi);
            if (limNeg && desiredGearPos < actualPos) desiredGearPos = actualPos;
            if (limPos && desiredGearPos > actualPos) desiredGearPos = actualPos;

            sa.gearLastCmdPos    = desiredGearPos;
            cmdTargetPos         = desiredGearPos;
            cmdNudge             = 0.0;
            cmdMode              = AxisMode.PositionChase;
            sa.supervisorEngaged = true;
        }

        // 1. E-Stop Interlock (highest priority, overrides ManualLease as well)
        if (estop) {
            supWriteBool (shm, sa.mot.sEnable,    false,     nowNs);
            supWriteBool (shm, sa.mot.sQuickStop, true,      nowNs);
            supWriteBool (shm, sa.mot.sJogFwd,    false,     nowNs);
            supWriteBool (shm, sa.mot.sJogRev,    false,     nowNs);
            supWriteBool (shm, sa.mot.sMoveAbs,   false,     nowNs);
            supWriteBool (shm, sa.mot.sHome,      false,     nowNs);

            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            supWriteFloat(shm, sa.ax.sTargetVel,  0.0,       nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,     nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed,nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
            sa.prevCmdMode              = AxisMode.Disabled;
            continue;
        }

        // 2. Manual Lease Arbitration: yield g.MOTION.AXIS<idx> to manual UI/pendant while syncing TargetPos = ActualPos
        if (effManualLease) {
            if (limNeg) enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, -1, nowNs);
            if (limPos) enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, +1, nowNs);

            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     busUp && fabs(actualVel) > 1e-6, nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
            sa.lastMotionMode           = 0;
            sa.prevCmdMode              = AxisMode.Disabled;
            continue;
        }

        // 3. Unengaged Standby: preserve raw :12001 bench channel until g.AXIS.<NAME> is engaged
        if (!sa.supervisorEngaged) {
            if (limNeg) enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, -1, nowNs);
            if (limPos) enforceDirectionalChannelHalt(shm, *sa, rawPos, dirSign, +1, nowNs);

            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,     nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,     nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     isEnabled && (!drvTargetReached || fabs(actualVel) > 1e-6), nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
            sa.prevCmdMode              = AxisMode.Disabled;
            continue;
        }

        // 4. Engaged Supervisor Ownership of g.MOTION.AXIS<idx>
        supWriteBool (shm, sa.mot.sFaultReset, busUp ? cmdFaultReset : false,             nowNs);
        supWriteBool (shm, sa.mot.sEnable,     (busUp && !isFaulted) ? cmdEnable : false, nowNs);
        supWriteBool (shm, sa.mot.sQuickStop,  false,                                     nowNs);
        supWriteFloat(shm, sa.mot.sProfileVel, effVel * ppu,                              nowNs);
        supWriteFloat(shm, sa.mot.sAccel,      effAcc * ppu,                              nowNs);
        supWriteFloat(shm, sa.mot.sDecel,      effDec * ppu,                              nowNs);

        // Bus Offline, Disarmed, Faulted, or Still Enabling (0x06 -> 0x07 -> 0x0F): enforce Bumpless Transfer
        if (!busUp || !cmdEnable || isFaulted || !isEnabled) {
            long holdPulses = supClampPulseTarget(rawPos);
            supWriteBool (shm, sa.mot.sJogFwd,    false,                   nowNs);
            supWriteBool (shm, sa.mot.sJogRev,    false,                   nowNs);
            supWriteBool (shm, sa.mot.sMoveAbs,   false,                   nowNs);
            supWriteBool (shm, sa.mot.sHome,      false,                   nowNs);
            supWriteFloat(shm, sa.mot.sTargetPos, cast(double)holdPulses,  nowNs);

            // Preserve a newly commanded PositionChase target across the 1..3 ms CiA 402 enable handshake
            // when busUp && cmdEnable && !isFaulted && (!require_homing || isHomed); otherwise reseed to actualPos!
            bool preservePendingMove = busUp && cmdEnable && !isFaulted &&
                                       cmdMode == AxisMode.PositionChase &&
                                       (!sa.cfg.require_homing || sa.isHomed) &&
                                       supIsFinite(cmdTargetPos);
            double heldEngTgt = preservePendingMove ? supClamp(cmdTargetPos, softLo, softHi) : actualPos;

            supWriteFloat(shm, sa.ax.sTargetPos,  heldEngTgt, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     preservePendingMove, nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = heldEngTgt;
            sa.hasDispatchedPulseTarget = false;
            sa.lastMotionMode           = 0;
            sa.prevCmdMode              = preservePendingMove ? cmdMode : AxisMode.Disabled;
            continue;
        }

        // Mode 0: Disabled (servo holding torque enabled, motion idle, bumpless tracking)
        if (cmdMode == AxisMode.Disabled) {
            supWriteBool (shm, sa.mot.sJogFwd,  false,          nowNs);
            supWriteBool (shm, sa.mot.sJogRev,  false,          nowNs);
            supWriteFloat(shm, sa.mot.sJogVel,  0.0,            nowNs);
            supWriteBool (shm, sa.mot.sMoveAbs, false,          nowNs);
            supWriteBool (shm, sa.mot.sHome,    false,          nowNs);
            supWriteInt  (shm, sa.mot.sMode,    CIA402_MODE_PV, nowNs);

            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);

            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;
            sa.hasDispatchedPulseTarget = false;
            sa.lastMotionMode           = CIA402_MODE_PV;
            sa.prevCmdMode              = cmdMode;
            continue;
        }

        // Mode 2: VelocityChase (signed TargetVel in engineering units/s)
        if (cmdMode == AxisMode.VelocityChase) {
            sa.pullInState              = PullInState.Idle;
            sa.homeState                = HomeState.Idle;
            sa.hasDispatchedPulseTarget = false;
            sa.hasGoalTarget            = true;
            sa.goalTargetPos            = actualPos;

            double vCmd = cmdTargetVel;
            if (limNeg && vCmd < 0.0) vCmd = 0.0;
            if (limPos && vCmd > 0.0) vCmd = 0.0;
            if (!sa.cfg.require_homing || sa.isHomed) {
                if (actualPos <= softLo && vCmd < 0.0) vCmd = 0.0;
                if (actualPos >= softHi && vCmd > 0.0) vCmd = 0.0;
            }
            supWriteFloat(shm, sa.ax.sTargetVel,  vCmd,      nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos, nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,       nowNs);

            double rawVelCmd = vCmd * ppu * dirSign;
            if (!supIsFinite(rawVelCmd)) rawVelCmd = 0.0;
            supWriteBool(shm, sa.mot.sMoveAbs, false,          nowNs);
            supWriteBool(shm, sa.mot.sHome,    false,          nowNs);
            supWriteInt (shm, sa.mot.sMode,    CIA402_MODE_PV, nowNs);
            /* Ordered bundle: clear opposing direction FIRST, update sJogVel, fence, then assert active jog */
            if (fabs(rawVelCmd) <= 0.5) {
                supWriteBool (shm, sa.mot.sJogFwd, false, nowNs);
                supWriteBool (shm, sa.mot.sJogRev, false, nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, 0.0,   nowNs);
            } else if (rawVelCmd > 0.0) {
                supWriteBool (shm, sa.mot.sJogRev, false,                                        nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, supClamp(fabs(rawVelCmd), 1.0, 2_147_483_647.0), nowNs);
                atomicFence!(MemoryOrder.rel)();
                supWriteBool (shm, sa.mot.sJogFwd, true,                                         nowNs);
            } else {
                supWriteBool (shm, sa.mot.sJogFwd, false,                                        nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, supClamp(fabs(rawVelCmd), 1.0, 2_147_483_647.0), nowNs);
                atomicFence!(MemoryOrder.rel)();
                supWriteBool (shm, sa.mot.sJogRev, true,                                         nowNs);
            }

            supWriteBool(shm, sa.ax.sAtTarget, false, nowNs);
            supWriteBool(shm, sa.ax.sInPos,    false, nowNs);
            supWriteBool(shm, sa.ax.sIsBusy,   (fabs(vCmd) > 1e-9 || fabs(actualVel) > 1e-6), nowNs);
            supWriteBool(shm, sa.ax.sIsHomed,  sa.isHomed, nowNs);

            sa.lastMotionMode = CIA402_MODE_PV;
            sa.prevCmdMode    = cmdMode;
            continue;
        }

        // Mode 3: HomeSearch (SeekFast -> BackOff -> LatchSlow against cross-bus pin_home_tag, or bench zero)
        if (cmdMode == AxisMode.HomeSearch) {
            sa.pullInState              = PullInState.Idle;
            sa.hasDispatchedPulseTarget = false;

            double hDir    = (sa.cfg.home_dir >= 0) ? 1.0 : -1.0;
            double vSearch = supClampDynamic(sa.cfg.home_search_vel, 0.75, maxVelLim);
            double vLatch  = supClampDynamic(sa.cfg.home_latch_vel,  0.15, maxVelLim);

            if (sa.prevCmdMode != AxisMode.HomeSearch) {
                sa.homeSettleScans = 0;
                if (sa.cfg.pin_home_len == 0) {
                    // Bench / switchless immediate calibration at home_offset
                    double zOff = rawPos - (sa.cfg.home_offset * ppu * dirSign);
                    sa.zeroPulseOffset = supIsFinite(zOff) ? zOff : 0.0;
                    actualPos          = supIsFinite(zOff) ? sa.cfg.home_offset : (rawPos * dirSign / ppu);
                    sa.isHomed         = supIsFinite(zOff);
                    sa.homeState       = HomeState.Done;
                } else {
                    sa.isHomed   = false;
                    sa.homeState = homeSw ? HomeState.BackOff : HomeState.SeekFast;
                }
            }

            double vHomeEng = 0.0;
            if (sa.homeState == HomeState.SeekFast) {
                bool hitSearchLim = (hDir < 0.0) ? limNeg : limPos;
                if (homeSw || hitSearchLim) {
                    sa.homeState       = HomeState.BackOff;
                    sa.homeSettleScans = 0;
                    vHomeEng           = 0.0;
                } else {
                    vHomeEng = hDir * vSearch;
                }
            } else if (sa.homeState == HomeState.BackOff) {
                bool hitBackLim = (hDir < 0.0) ? limPos : limNeg;
                if (!homeSw) {
                    sa.homeSettleScans++;
                    if (sa.homeSettleScans >= 2) {
                        sa.homeState       = HomeState.LatchSlow;
                        sa.homeSettleScans = 0;
                        vHomeEng           = 0.0;
                    } else {
                        vHomeEng = -hDir * vLatch;
                    }
                } else if (!hitBackLim) {
                    sa.homeSettleScans = 0;
                    vHomeEng = -hDir * vLatch;
                }
            } else if (sa.homeState == HomeState.LatchSlow) {
                bool hitSearchLim = (hDir < 0.0) ? limNeg : limPos;
                if (homeSw) {
                    double zOff = rawPos - (sa.cfg.home_offset * ppu * dirSign);
                    sa.zeroPulseOffset = supIsFinite(zOff) ? zOff : 0.0;
                    actualPos          = supIsFinite(zOff) ? sa.cfg.home_offset : (rawPos * dirSign / ppu);
                    sa.isHomed         = supIsFinite(zOff);
                    sa.homeState       = HomeState.Done;
                    vHomeEng           = 0.0;
                } else if (!hitSearchLim) {
                    vHomeEng = hDir * vLatch;
                } else {
                    vHomeEng = 0.0;
                }
            } else {
                vHomeEng = 0.0;
            }

            double rawHomeVel = vHomeEng * ppu * dirSign;
            if (!supIsFinite(rawHomeVel)) rawHomeVel = 0.0;
            supWriteBool(shm, sa.mot.sMoveAbs, false,          nowNs);
            supWriteBool(shm, sa.mot.sHome,    false,          nowNs);
            supWriteInt (shm, sa.mot.sMode,    CIA402_MODE_PV, nowNs);
            if (fabs(rawHomeVel) <= 0.5) {
                supWriteBool (shm, sa.mot.sJogFwd, false, nowNs);
                supWriteBool (shm, sa.mot.sJogRev, false, nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, 0.0,   nowNs);
            } else if (rawHomeVel > 0.0) {
                supWriteBool (shm, sa.mot.sJogRev, false,                                         nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, supClamp(fabs(rawHomeVel), 1.0, 2_147_483_647.0), nowNs);
                atomicFence!(MemoryOrder.rel)();
                supWriteBool (shm, sa.mot.sJogFwd, true,                                          nowNs);
            } else {
                supWriteBool (shm, sa.mot.sJogFwd, false,                                         nowNs);
                supWriteFloat(shm, sa.mot.sJogVel, supClamp(fabs(rawHomeVel), 1.0, 2_147_483_647.0), nowNs);
                atomicFence!(MemoryOrder.rel)();
                supWriteBool (shm, sa.mot.sJogRev, true,                                          nowNs);
            }

            sa.hasGoalTarget = true;
            sa.goalTargetPos = actualPos;
            supWriteFloat(shm, sa.ax.sActualPos,  actualPos,  nowNs);
            supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
            supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
            supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);
            supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
            supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
            supWriteBool (shm, sa.ax.sIsBusy,     (sa.homeState != HomeState.Done && sa.homeState != HomeState.Idle), nowNs);

            sa.lastMotionMode = CIA402_MODE_PV;
            sa.prevCmdMode    = cmdMode;
            continue;
        }

        // Mode 1: PositionChase (Declarative Setpoint-Chasing)
        if (cmdMode == AxisMode.PositionChase) {
            sa.homeState = HomeState.Idle;

            // Block PositionChase until homed if require_homing == 1
            if (sa.cfg.require_homing && !sa.isHomed) {
                supWriteBool (shm, sa.mot.sJogFwd,  false,          nowNs);
                supWriteBool (shm, sa.mot.sJogRev,  false,          nowNs);
                supWriteFloat(shm, sa.mot.sJogVel,  0.0,            nowNs);
                supWriteBool (shm, sa.mot.sMoveAbs, false,          nowNs);
                supWriteBool (shm, sa.mot.sHome,    false,          nowNs);
                supWriteInt  (shm, sa.mot.sMode,    CIA402_MODE_PV, nowNs);

                supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,  nowNs);
                supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,        nowNs);
                supWriteBool (shm, sa.ax.sAtTarget,   false,      nowNs);
                supWriteBool (shm, sa.ax.sInPos,      false,      nowNs);
                supWriteBool (shm, sa.ax.sIsBusy,     false,      nowNs);
                supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed, nowNs);

                sa.pullInState              = PullInState.Idle;
                sa.hasGoalTarget            = true;
                sa.goalTargetPos            = actualPos;
                sa.hasDispatchedPulseTarget = false;
                sa.lastMotionMode           = CIA402_MODE_PV;
                sa.prevCmdMode              = cmdMode;
                continue;
            }

            // (a) Atomic Nudge Folding: consume NudgeDelta and clear to 0.0 in one scan
            if (supIsFinite(cmdNudge) && fabs(cmdNudge) > 0.0) {
                cmdTargetPos += cmdNudge;
                cmdNudge = 0.0;
                supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0, nowNs);
            }

            // (b) Soft Travel Envelope & Directional Hardware Limit Clamping
            if (!supIsFinite(cmdTargetPos)) cmdTargetPos = actualPos;
            cmdTargetPos = supClamp(cmdTargetPos, softLo, softHi);
            if (limNeg && cmdTargetPos < actualPos) cmdTargetPos = actualPos;
            if (limPos && cmdTargetPos > actualPos) cmdTargetPos = actualPos;
            supWriteFloat(shm, sa.ax.sTargetPos, cmdTargetPos, nowNs);

            // (c) Single-Direction Backlash Pull-In State Machine
            int    pullDir          = (sa.cfg.pull_in_dir < 0) ? -1 : ((sa.cfg.pull_in_dir > 0) ? 1 : 0);
            double pullDist         = (supIsFinite(sa.cfg.pull_in_dist) && sa.cfg.pull_in_dist > 0.0) ? sa.cfg.pull_in_dist : 0.0;
            bool   pullBlockedByLim = (pullDir < 0 && limNeg) || (pullDir > 0 && limPos);
            bool   pullCfg          = (pullDir != 0) && (pullDist > deadband) && !pullBlockedByLim;

            bool goalChanged = !sa.hasGoalTarget || (fabs(cmdTargetPos - sa.goalTargetPos) > 1e-9);
            sa.hasGoalTarget = true;
            sa.goalTargetPos = cmdTargetPos;

            if (!pullCfg) {
                sa.pullInState = PullInState.Idle;
            } else if (sa.pullInState == PullInState.Idle) {
                if (goalChanged && ((cmdTargetPos - actualPos) * cast(double)pullDir) < -deadband) {
                    double ov = supClamp(cmdTargetPos - cast(double)pullDir * pullDist, softLo, softHi);
                    if (limNeg && ov < actualPos) ov = actualPos;
                    if (limPos && ov > actualPos) ov = actualPos;
                    if (fabs(ov - cmdTargetPos) > deadband) {
                        sa.pullInState        = PullInState.Overshooting;
                        sa.overshootTargetPos = ov;
                    }
                }
            } else if (sa.pullInState == PullInState.Overshooting) {
                if (goalChanged) {
                    if (((cmdTargetPos - actualPos) * cast(double)pullDir) < -deadband) {
                        double ov = supClamp(cmdTargetPos - cast(double)pullDir * pullDist, softLo, softHi);
                        if (limNeg && ov < actualPos) ov = actualPos;
                        if (limPos && ov > actualPos) ov = actualPos;
                        if (fabs(ov - cmdTargetPos) > deadband) {
                            sa.overshootTargetPos = ov;
                        } else {
                            sa.pullInState = PullInState.Idle;
                        }
                    } else {
                        // Already on the pull-in approach side of the updated TargetPos -> pull straight in!
                        sa.pullInState = PullInState.PullingIn;
                    }
                }
                if (sa.pullInState == PullInState.Overshooting) {
                    long ovPulses = supClampPulseTarget(sa.zeroPulseOffset + sa.overshootTargetPos * ppu * dirSign);
                    bool ovDispatchedPreviously = sa.hasDispatchedPulseTarget &&
                                                  (sa.lastMotionMode == CIA402_MODE_PP) &&
                                                  (sa.lastDispatchedPulses == ovPulses);
                    if (ovDispatchedPreviously && drvTargetReached && fabs(actualPos - sa.overshootTargetPos) <= deadband) {
                        sa.pullInState = PullInState.PullingIn;
                    }
                }
            } else if (sa.pullInState == PullInState.PullingIn) {
                if (goalChanged && ((cmdTargetPos - actualPos) * cast(double)pullDir) < -deadband) {
                    double ov = supClamp(cmdTargetPos - cast(double)pullDir * pullDist, softLo, softHi);
                    if (limNeg && ov < actualPos) ov = actualPos;
                    if (limPos && ov > actualPos) ov = actualPos;
                    if (fabs(ov - cmdTargetPos) > deadband) {
                        sa.pullInState        = PullInState.Overshooting;
                        sa.overshootTargetPos = ov;
                    }
                }
            }

            double legTargetPos = (sa.pullInState == PullInState.Overshooting)
                ? sa.overshootTargetPos
                : cmdTargetPos;
            if (limNeg && legTargetPos < actualPos) legTargetPos = actualPos;
            if (limPos && legTargetPos > actualPos) legTargetPos = actualPos;

            long desiredPulses = supClampPulseTarget(sa.zeroPulseOffset + legTargetPos * ppu * dirSign);
            bool newPulseTargetThisScan = !sa.hasDispatchedPulseTarget ||
                                          (sa.lastMotionMode != CIA402_MODE_PP) ||
                                          (desiredPulses != sa.lastDispatchedPulses);

            // Settle PullingIn -> Idle once final target was already active and drive arrived within deadband
            if (sa.pullInState == PullInState.PullingIn &&
                !newPulseTargetThisScan &&
                drvTargetReached &&
                fabs(cmdTargetPos - actualPos) <= deadband) {
                sa.pullInState = PullInState.Idle;
            }

            // Ordered bundle dispatch to g.MOTION.AXIS<idx>: write sTargetPos BEFORE sMode = CIA402_MODE_PP!
            supWriteBool (shm, sa.mot.sJogFwd,    false,                      nowNs);
            supWriteBool (shm, sa.mot.sJogRev,    false,                      nowNs);
            supWriteBool (shm, sa.mot.sMoveAbs,   false,                      nowNs);
            supWriteBool (shm, sa.mot.sHome,      false,                      nowNs);
            supWriteFloat(shm, sa.mot.sTargetPos, cast(double)desiredPulses,  nowNs);
            atomicFence!(MemoryOrder.rel)();
            supWriteInt  (shm, sa.mot.sMode,      CIA402_MODE_PP,             nowNs);

            sa.hasDispatchedPulseTarget = true;
            sa.lastDispatchedPulses     = desiredPulses;
            sa.lastMotionMode           = CIA402_MODE_PP;

            // (d) Eliminate the "One-Scan Lie":
            // AtTarget is true ONLY when Mode == PositionChase, IsEnabled, !IsFaulted,
            // pull_in_state == Idle, no new pulse target is being dispatched on this scan,
            // underlying drive TargetReached is true, and fabs(TargetPos - ActualPos) <= in_pos_deadband.
            bool atTarget = isEnabled &&
                            !isFaulted &&
                            (sa.pullInState == PullInState.Idle) &&
                            !newPulseTargetThisScan &&
                            drvTargetReached &&
                            (fabs(cmdTargetPos - actualPos) <= deadband);
            bool isBusy = !atTarget;

            supWriteBool(shm, sa.ax.sAtTarget, atTarget,   nowNs);
            supWriteBool(shm, sa.ax.sInPos,    atTarget,   nowNs);
            supWriteBool(shm, sa.ax.sIsBusy,   isBusy,     nowNs);
            supWriteBool(shm, sa.ax.sIsHomed,  sa.isHomed, nowNs);

            sa.prevCmdMode = cmdMode;
            continue;
        }

        // Unknown Mode fallback -> hold stationary safely
        supWriteInt  (shm, sa.mot.sMode,      CIA402_MODE_PV, nowNs);
        supWriteBool (shm, sa.mot.sJogFwd,    false,          nowNs);
        supWriteBool (shm, sa.mot.sJogRev,    false,          nowNs);
        supWriteFloat(shm, sa.mot.sJogVel,    0.0,            nowNs);
        supWriteFloat(shm, sa.ax.sTargetPos,  actualPos,      nowNs);
        supWriteFloat(shm, sa.ax.sNudgeDelta, 0.0,            nowNs);
        supWriteBool (shm, sa.ax.sAtTarget,   false,          nowNs);
        supWriteBool (shm, sa.ax.sInPos,      false,          nowNs);
        supWriteBool (shm, sa.ax.sIsBusy,     false,          nowNs);
        supWriteBool (shm, sa.ax.sIsHomed,    sa.isHomed,     nowNs);
        sa.pullInState              = PullInState.Idle;
        sa.hasDispatchedPulseTarget = false;
        sa.prevCmdMode              = cmdMode;
    }
}

// Compile-time enforcement of strict real-time @nogc nothrow discipline
static assert(__traits(compiles, () nothrow @nogc {
    axisSupervisorIngress();
    axisSupervisorEgress();
}));

// ============================================================================
// PHASE 2 & PHASE 3: SQLite `axis_config` Schema, Seeding, & SHM Hydration
// ============================================================================

string sanitizeAxisConfigIdent(string raw) pure nothrow {
    char[] buf;
    foreach (char c; raw) {
        if (c >= 'a' && c <= 'z') buf ~= cast(char)(c - 32);
        else if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') buf ~= c;
    }
    if (buf.length > 0 && buf[0] >= '0' && buf[0] <= '9') {
        buf = ('A' ~ buf);
    }
    if (buf.length > 28) buf = buf[0 .. 28];
    return cast(string)buf;
}

void ensureAxisConfigTableOnDb(sqlite3* db) {
    if (db is null) return;
    enum string ddl = `
CREATE TABLE IF NOT EXISTS axis_config (
    name TEXT PRIMARY KEY,
    enabled_cfg INTEGER NOT NULL DEFAULT 1,
    motion_axis_idx INTEGER NOT NULL DEFAULT 0,
    units TEXT NOT NULL DEFAULT 'in',
    pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
    invert_dir INTEGER NOT NULL DEFAULT 0,
    in_pos_deadband REAL NOT NULL DEFAULT 0.002,
    pull_in_dir INTEGER NOT NULL DEFAULT 0,
    pull_in_dist REAL NOT NULL DEFAULT 0.25,
    soft_min REAL NOT NULL DEFAULT 0.0,
    soft_max REAL NOT NULL DEFAULT 96.0,
    default_vel REAL NOT NULL DEFAULT 2.0,
    max_vel REAL NOT NULL DEFAULT 10.0,
    default_accel REAL NOT NULL DEFAULT 10.0,
    max_accel REAL NOT NULL DEFAULT 50.0,
    default_decel REAL NOT NULL DEFAULT 10.0,
    max_decel REAL NOT NULL DEFAULT 50.0,
    pin_home_tag TEXT NOT NULL DEFAULT '',
    pin_home_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_neg_tag TEXT NOT NULL DEFAULT '',
    pin_lim_neg_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_pos_tag TEXT NOT NULL DEFAULT '',
    pin_lim_pos_invert INTEGER NOT NULL DEFAULT 0,
    pin_estop_tag TEXT NOT NULL DEFAULT '',
    pin_estop_invert INTEGER NOT NULL DEFAULT 0,
    require_homing INTEGER NOT NULL DEFAULT 0,
    home_dir INTEGER NOT NULL DEFAULT -1,
    home_search_vel REAL NOT NULL DEFAULT 0.75,
    home_latch_vel REAL NOT NULL DEFAULT 0.15,
    home_offset REAL NOT NULL DEFAULT 0.0,
    drive_steps_per_rev REAL NOT NULL DEFAULT 10000.0,
    gear_ratio_num REAL NOT NULL DEFAULT 1.0,
    gear_ratio_den REAL NOT NULL DEFAULT 1.0,
    lead_per_rev REAL NOT NULL DEFAULT 1.0,
    motor_current_ma INTEGER NOT NULL DEFAULT 0,
    mech_calc_enabled INTEGER NOT NULL DEFAULT 0,
    bus_id TEXT NOT NULL DEFAULT 'ECAT',
    follow_master_axis TEXT NOT NULL DEFAULT '',
    follow_ratio_num REAL NOT NULL DEFAULT 1.0,
    follow_ratio_den REAL NOT NULL DEFAULT 1.0,
    drive_mode TEXT NOT NULL DEFAULT 'CIA402',
    pos_feedback_tag TEXT NOT NULL DEFAULT '',
    pos_feedback_scale REAL NOT NULL DEFAULT 1.0,
    pos_feedback_offset REAL NOT NULL DEFAULT 0.0,
    extend_out_tag TEXT NOT NULL DEFAULT '',
    retract_out_tag TEXT NOT NULL DEFAULT '',
    fast_out_tag TEXT NOT NULL DEFAULT '',
    prop_out_tag TEXT NOT NULL DEFAULT '',
    in_pos_band REAL NOT NULL DEFAULT 0.015,
    approach_window REAL NOT NULL DEFAULT 0.250,
    stall_timeout_ms INTEGER NOT NULL DEFAULT 2000,
    prop_kp REAL NOT NULL DEFAULT 25.0,
    owner_block TEXT NOT NULL DEFAULT '',
    pwm_out_tag TEXT NOT NULL DEFAULT '',
    fwd_out_tag TEXT NOT NULL DEFAULT '',
    rev_out_tag TEXT NOT NULL DEFAULT '',
    brake_out_tag TEXT NOT NULL DEFAULT '',
    min_pwm_pct REAL NOT NULL DEFAULT 12.0,
    max_pwm_pct REAL NOT NULL DEFAULT 100.0,
    dir_deadtime_ms INTEGER NOT NULL DEFAULT 25
);
`;
    execSql(db, ddl);

    // Forward-migration column guards for older cartridges
    execSql(db, "ALTER TABLE axis_config ADD COLUMN enabled_cfg INTEGER NOT NULL DEFAULT 1;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN motion_axis_idx INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN units TEXT NOT NULL DEFAULT 'in';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pulses_per_unit REAL NOT NULL DEFAULT 10000.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN invert_dir INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN in_pos_deadband REAL NOT NULL DEFAULT 0.002;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pull_in_dir INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pull_in_dist REAL NOT NULL DEFAULT 0.25;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN soft_min REAL NOT NULL DEFAULT 0.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN soft_max REAL NOT NULL DEFAULT 96.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN default_vel REAL NOT NULL DEFAULT 2.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN max_vel REAL NOT NULL DEFAULT 10.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN default_accel REAL NOT NULL DEFAULT 10.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN max_accel REAL NOT NULL DEFAULT 50.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN default_decel REAL NOT NULL DEFAULT 10.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN max_decel REAL NOT NULL DEFAULT 50.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_home_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_home_invert INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_lim_neg_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_lim_neg_invert INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_lim_pos_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_lim_pos_invert INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_estop_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pin_estop_invert INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN require_homing INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN home_dir INTEGER NOT NULL DEFAULT -1;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN home_search_vel REAL NOT NULL DEFAULT 0.75;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN home_latch_vel REAL NOT NULL DEFAULT 0.15;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN home_offset REAL NOT NULL DEFAULT 0.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN drive_steps_per_rev REAL NOT NULL DEFAULT 10000.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN gear_ratio_num REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN gear_ratio_den REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN lead_per_rev REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN motor_current_ma INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN mech_calc_enabled INTEGER NOT NULL DEFAULT 0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN bus_id TEXT NOT NULL DEFAULT 'ECAT';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN follow_master_axis TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN follow_ratio_num REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN follow_ratio_den REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN drive_mode TEXT NOT NULL DEFAULT 'CIA402';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pos_feedback_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pos_feedback_scale REAL NOT NULL DEFAULT 1.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pos_feedback_offset REAL NOT NULL DEFAULT 0.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN extend_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN retract_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN fast_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN prop_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN in_pos_band REAL NOT NULL DEFAULT 0.015;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN approach_window REAL NOT NULL DEFAULT 0.250;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN stall_timeout_ms INTEGER NOT NULL DEFAULT 2000;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN prop_kp REAL NOT NULL DEFAULT 25.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN owner_block TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN pwm_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN fwd_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN rev_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN brake_out_tag TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN min_pwm_pct REAL NOT NULL DEFAULT 12.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN max_pwm_pct REAL NOT NULL DEFAULT 100.0;");
    execSql(db, "ALTER TABLE axis_config ADD COLUMN dir_deadtime_ms INTEGER NOT NULL DEFAULT 25;");

    execSql(db, `
CREATE TABLE IF NOT EXISTS patchbay_nodes (
    node_id TEXT PRIMARY KEY,
    node_type TEXT NOT NULL,
    pos_x REAL NOT NULL,
    pos_y REAL NOT NULL,
    meta_json TEXT NOT NULL DEFAULT '{}',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet'
);`);
    execSql(db, "ALTER TABLE patchbay_nodes ADD COLUMN sheet_name TEXT NOT NULL DEFAULT 'Main Sheet';");
    execSql(db, "UPDATE patchbay_nodes SET sheet_name='Main Sheet' WHERE sheet_name IS NULL OR trim(sheet_name)='';");

    // Seed default 'BACKSTOP' row bound to motion_axis_idx = 0 when initializing a default/bench cartridge if empty
    long rowCount = 0;
    sqlite3_stmt* cntStmt = null;
    if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM axis_config;", -1, &cntStmt, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(cntStmt);
        if (sqlite3_step(cntStmt) == SQLITE_ROW) {
            rowCount = sqlite3_column_int64(cntStmt, 0);
        }
    }
    if (rowCount == 0 && getSysKv(db, "axis_config_seeded_v1", "") != "1") {
        setSysKv(db, "axis_config_seeded_v1", "1");
        AxisConfigRow defRow;
        defRow.name = "BACKSTOP";
        defRow.motion_axis_idx = 0;
        string dummyErr;
        upsertAxisConfigOnDb(db, defRow, dummyErr, false);
    }
}

bool upsertAxisConfigOnDb(sqlite3* db, ref const(AxisConfigRow) r, out string errMsg, bool ensureTable = true) {
    errMsg = "";
    if (db is null) { errMsg = "Database unavailable"; return false; }
    if (ensureTable) ensureAxisConfigTableOnDb(db);
    string cleanName = sanitizeAxisConfigIdent(r.name);
    if (cleanName.length == 0) {
        errMsg = "Invalid axis name (use letters, digits, underscores)";
        return false;
    }

    string driveModeStr = normalizeAxisDriveModeStr(r.drive_mode);
    double effPulsesPerUnit = r.pulses_per_unit;
    int calcEn = r.mech_calc_enabled != 0 ? 1 : 0;
    double drvSpr = r.drive_steps_per_rev;
    double gNum   = r.gear_ratio_num;
    double gDen   = r.gear_ratio_den;
    double lead   = r.lead_per_rev;
    if (calcEn != 0) {
        if (!computeMechanicalPulsesPerUnit(drvSpr, gNum, gDen, lead, effPulsesPerUnit, errMsg)) {
            return false;
        }
    } else {
        if (!isFinite(drvSpr) || drvSpr <= 0.0) drvSpr = 10000.0;
        if (!isFinite(gNum)   || gNum   <= 0.0) gNum   = 1.0;
        if (!isFinite(gDen)   || gDen   <= 0.0) gDen   = 1.0;
        if (!isFinite(lead)   || lead   <= 0.0) lead   = 1.0;
    }

    if (!isFinite(effPulsesPerUnit) || fabs(effPulsesPerUnit) <= 1e-9) {
        if (driveModeStr == "CIA402") {
            errMsg = "pulses_per_unit must be non-zero";
            return false;
        }
        effPulsesPerUnit = 10000.0;
    }
    int axIdx = r.motion_axis_idx;
    if (driveModeStr != "CIA402" && axIdx < -1) axIdx = -1;
    if (axIdx < -1 || axIdx > 7) {
        errMsg = "motion_axis_idx must be -1 (unwired) or in 0..7";
        return false;
    }
    int curMa = r.motor_current_ma;
    if (curMa < 0 || curMa > 6000) {
        errMsg = "motor_current_ma must be in 0..6000";
        return false;
    }
    int pullDir = r.pull_in_dir < 0 ? -1 : (r.pull_in_dir > 0 ? 1 : 0);
    int homeDir = r.home_dir >= 0 ? 1 : -1;
    string unitsStr = r.units.strip().length > 0 ? r.units.strip() : "in";
    if (unitsStr.length > 15) unitsStr = unitsStr[0 .. 15];

    char[16] normBusBuf = 0;
    size_t normBusLen = normalizeMotionBusId(normBusBuf, r.bus_id);
    string busIdStr = normBusLen > 0 ? normBusBuf[0 .. normBusLen].idup : "ECAT";

    string followMasterStr = sanitizeAxisConfigIdent(r.follow_master_axis);
    if (followMasterStr == cleanName) {
        errMsg = "follow_master_axis cannot reference itself (" ~ cleanName ~ ")";
        return false;
    }
    double fNum = isFinite(r.follow_ratio_num) ? r.follow_ratio_num : 1.0;
    double fDen = r.follow_ratio_den;
    if (!isFinite(fDen) || fabs(fDen) <= 1e-9) {
        if (followMasterStr.length > 0) {
            errMsg = "follow_ratio_den must be non-zero";
            return false;
        }
        fDen = 1.0;
    }
    if (followMasterStr.length > 0) {
        string[string] masterGraph;
        sqlite3_stmt* gst = null;
        if (sqlite3_prepare_v2(db, "SELECT name, COALESCE(follow_master_axis, '') FROM axis_config;", -1, &gst, null) == SQLITE_OK && gst !is null) {
            scope(exit) sqlite3_finalize(gst);
            while (sqlite3_step(gst) == SQLITE_ROW) {
                string exNm = sanitizeAxisConfigIdent(colText(gst, 0));
                string exMa = sanitizeAxisConfigIdent(colText(gst, 1));
                if (exNm.length > 0) masterGraph[exNm] = exMa;
            }
        }
        if (followMasterStr !in masterGraph) {
            errMsg = "Unknown follow_master_axis '" ~ followMasterStr ~ "' (master axis must exist in axis_config)";
            return false;
        }
        masterGraph[cleanName] = followMasterStr;
        bool[string] visited;
        visited[cleanName] = true;
        string cur = followMasterStr;
        for (size_t hop = 0; hop <= MAX_SUPERVISED_AXES + 2 && cur.length > 0; ++hop) {
            if (cur in visited) {
                errMsg = "Circular electronic gearing loop detected involving '" ~ cleanName ~ "' -> '" ~ followMasterStr ~ "'";
                return false;
            }
            visited[cur] = true;
            auto pNext = cur in masterGraph;
            cur = (pNext !is null) ? *pNext : "";
        }
    }

    double fbScale  = (isFinite(r.pos_feedback_scale) && fabs(r.pos_feedback_scale) > 1e-12) ? r.pos_feedback_scale : 1.0;
    double fbOffset = isFinite(r.pos_feedback_offset) ? r.pos_feedback_offset : 0.0;
    double inBand   = (isFinite(r.in_pos_band) && r.in_pos_band > 0.0) ? r.in_pos_band : 0.015;
    double appWin   = (isFinite(r.approach_window) && r.approach_window >= 0.0) ? r.approach_window : 0.250;
    int    stallMs  = (r.stall_timeout_ms >= 0) ? r.stall_timeout_ms : ((driveModeStr == "MOTOR_PWM_DIR") ? 1000 : 2000);
    double propKp   = (isFinite(r.prop_kp) && r.prop_kp > 0.0) ? r.prop_kp : 25.0;
    double minPwm   = isFinite(r.min_pwm_pct) ? supClamp(r.min_pwm_pct, 0.0, 100.0) : 12.0;
    double maxPwm   = isFinite(r.max_pwm_pct) ? supClamp(r.max_pwm_pct, minPwm, 100.0) : 100.0;
    int    deadMs   = (r.dir_deadtime_ms >= 0 && r.dir_deadtime_ms <= 5000) ? r.dir_deadtime_ms : 25;
    import runtime.equipment_bundles : sanitizeOwnerBlockIdent;
    string cleanOwner = sanitizeOwnerBlockIdent(r.owner_block);

    enum string sql = `
INSERT INTO axis_config (
    name, enabled_cfg, motion_axis_idx, units,
    pulses_per_unit, invert_dir, in_pos_deadband,
    pull_in_dir, pull_in_dist,
    soft_min, soft_max,
    default_vel, max_vel, default_accel, max_accel, default_decel, max_decel,
    pin_home_tag, pin_home_invert,
    pin_lim_neg_tag, pin_lim_neg_invert,
    pin_lim_pos_tag, pin_lim_pos_invert,
    pin_estop_tag, pin_estop_invert,
    require_homing, home_dir, home_search_vel, home_latch_vel, home_offset,
    drive_steps_per_rev, gear_ratio_num, gear_ratio_den, lead_per_rev, motor_current_ma, mech_calc_enabled,
    bus_id, follow_master_axis, follow_ratio_num, follow_ratio_den,
    drive_mode, pos_feedback_tag, pos_feedback_scale, pos_feedback_offset,
    extend_out_tag, retract_out_tag, fast_out_tag, prop_out_tag,
    in_pos_band, approach_window, stall_timeout_ms, prop_kp,
    owner_block, pwm_out_tag, fwd_out_tag, rev_out_tag, brake_out_tag,
    min_pwm_pct, max_pwm_pct, dir_deadtime_ms
) VALUES (
    ?1, ?2, ?3, ?4,
    ?5, ?6, ?7,
    ?8, ?9,
    ?10, ?11,
    ?12, ?13, ?14, ?15, ?16, ?17,
    ?18, ?19,
    ?20, ?21,
    ?22, ?23,
    ?24, ?25,
    ?26, ?27, ?28, ?29, ?30,
    ?31, ?32, ?33, ?34, ?35, ?36,
    ?37, ?38, ?39, ?40,
    ?41, ?42, ?43, ?44,
    ?45, ?46, ?47, ?48,
    ?49, ?50, ?51, ?52,
    ?53, ?54, ?55, ?56, ?57,
    ?58, ?59, ?60
) ON CONFLICT(name) DO UPDATE SET
    enabled_cfg=excluded.enabled_cfg,
    motion_axis_idx=excluded.motion_axis_idx,
    units=excluded.units,
    pulses_per_unit=excluded.pulses_per_unit,
    invert_dir=excluded.invert_dir,
    in_pos_deadband=excluded.in_pos_deadband,
    pull_in_dir=excluded.pull_in_dir,
    pull_in_dist=excluded.pull_in_dist,
    soft_min=excluded.soft_min,
    soft_max=excluded.soft_max,
    default_vel=excluded.default_vel,
    max_vel=excluded.max_vel,
    default_accel=excluded.default_accel,
    max_accel=excluded.max_accel,
    default_decel=excluded.default_decel,
    max_decel=excluded.max_decel,
    pin_home_tag=excluded.pin_home_tag,
    pin_home_invert=excluded.pin_home_invert,
    pin_lim_neg_tag=excluded.pin_lim_neg_tag,
    pin_lim_neg_invert=excluded.pin_lim_neg_invert,
    pin_lim_pos_tag=excluded.pin_lim_pos_tag,
    pin_lim_pos_invert=excluded.pin_lim_pos_invert,
    pin_estop_tag=excluded.pin_estop_tag,
    pin_estop_invert=excluded.pin_estop_invert,
    require_homing=excluded.require_homing,
    home_dir=excluded.home_dir,
    home_search_vel=excluded.home_search_vel,
    home_latch_vel=excluded.home_latch_vel,
    home_offset=excluded.home_offset,
    drive_steps_per_rev=excluded.drive_steps_per_rev,
    gear_ratio_num=excluded.gear_ratio_num,
    gear_ratio_den=excluded.gear_ratio_den,
    lead_per_rev=excluded.lead_per_rev,
    motor_current_ma=excluded.motor_current_ma,
    mech_calc_enabled=excluded.mech_calc_enabled,
    bus_id=excluded.bus_id,
    follow_master_axis=excluded.follow_master_axis,
    follow_ratio_num=excluded.follow_ratio_num,
    follow_ratio_den=excluded.follow_ratio_den,
    drive_mode=excluded.drive_mode,
    pos_feedback_tag=excluded.pos_feedback_tag,
    pos_feedback_scale=excluded.pos_feedback_scale,
    pos_feedback_offset=excluded.pos_feedback_offset,
    extend_out_tag=excluded.extend_out_tag,
    retract_out_tag=excluded.retract_out_tag,
    fast_out_tag=excluded.fast_out_tag,
    prop_out_tag=excluded.prop_out_tag,
    in_pos_band=excluded.in_pos_band,
    approach_window=excluded.approach_window,
    stall_timeout_ms=excluded.stall_timeout_ms,
    prop_kp=excluded.prop_kp,
    owner_block=excluded.owner_block,
    pwm_out_tag=excluded.pwm_out_tag,
    fwd_out_tag=excluded.fwd_out_tag,
    rev_out_tag=excluded.rev_out_tag,
    brake_out_tag=excluded.brake_out_tag,
    min_pwm_pct=excluded.min_pwm_pct,
    max_pwm_pct=excluded.max_pwm_pct,
    dir_deadtime_ms=excluded.dir_deadtime_ms;`;

    sqlite3_stmt* stmt = null;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) != SQLITE_OK) {
        errMsg = "Failed preparing axis_config upsert";
        return false;
    }
    scope(exit) sqlite3_finalize(stmt);

    sqlite3_bind_text  (stmt, 1,  cleanName.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 2,  r.enabled_cfg != 0 ? 1 : 0);
    sqlite3_bind_int   (stmt, 3,  axIdx);
    sqlite3_bind_text  (stmt, 4,  unitsStr.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 5,  effPulsesPerUnit);
    sqlite3_bind_int   (stmt, 6,  r.invert_dir != 0 ? 1 : 0);
    sqlite3_bind_double(stmt, 7,  r.in_pos_deadband > 0.0 ? r.in_pos_deadband : 0.002);
    sqlite3_bind_int   (stmt, 8,  pullDir);
    sqlite3_bind_double(stmt, 9,  r.pull_in_dist >= 0.0 ? r.pull_in_dist : 0.25);
    sqlite3_bind_double(stmt, 10, r.soft_min);
    sqlite3_bind_double(stmt, 11, r.soft_max);
    sqlite3_bind_double(stmt, 12, r.default_vel > 0.0 ? r.default_vel : 2.0);
    sqlite3_bind_double(stmt, 13, r.max_vel > 0.0 ? r.max_vel : 10.0);
    sqlite3_bind_double(stmt, 14, r.default_accel > 0.0 ? r.default_accel : 10.0);
    sqlite3_bind_double(stmt, 15, r.max_accel > 0.0 ? r.max_accel : 50.0);
    sqlite3_bind_double(stmt, 16, r.default_decel > 0.0 ? r.default_decel : 10.0);
    sqlite3_bind_double(stmt, 17, r.max_decel > 0.0 ? r.max_decel : 50.0);
    sqlite3_bind_text  (stmt, 18, r.pin_home_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 19, r.pin_home_invert != 0 ? 1 : 0);
    sqlite3_bind_text  (stmt, 20, r.pin_lim_neg_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 21, r.pin_lim_neg_invert != 0 ? 1 : 0);
    sqlite3_bind_text  (stmt, 22, r.pin_lim_pos_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 23, r.pin_lim_pos_invert != 0 ? 1 : 0);
    sqlite3_bind_text  (stmt, 24, r.pin_estop_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 25, r.pin_estop_invert != 0 ? 1 : 0);
    sqlite3_bind_int   (stmt, 26, r.require_homing != 0 ? 1 : 0);
    sqlite3_bind_int   (stmt, 27, homeDir);
    sqlite3_bind_double(stmt, 28, r.home_search_vel > 0.0 ? r.home_search_vel : 0.75);
    sqlite3_bind_double(stmt, 29, r.home_latch_vel > 0.0 ? r.home_latch_vel : 0.15);
    sqlite3_bind_double(stmt, 30, r.home_offset);
    sqlite3_bind_double(stmt, 31, drvSpr);
    sqlite3_bind_double(stmt, 32, gNum);
    sqlite3_bind_double(stmt, 33, gDen);
    sqlite3_bind_double(stmt, 34, lead);
    sqlite3_bind_int   (stmt, 35, curMa);
    sqlite3_bind_int   (stmt, 36, calcEn);
    sqlite3_bind_text  (stmt, 37, busIdStr.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 38, followMasterStr.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 39, fNum);
    sqlite3_bind_double(stmt, 40, fDen);
    sqlite3_bind_text  (stmt, 41, driveModeStr.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 42, r.pos_feedback_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 43, fbScale);
    sqlite3_bind_double(stmt, 44, fbOffset);
    sqlite3_bind_text  (stmt, 45, r.extend_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 46, r.retract_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 47, r.fast_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 48, r.prop_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 49, inBand);
    sqlite3_bind_double(stmt, 50, appWin);
    sqlite3_bind_int   (stmt, 51, stallMs);
    sqlite3_bind_double(stmt, 52, propKp);
    sqlite3_bind_text  (stmt, 53, cleanOwner.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 54, r.pwm_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 55, r.fwd_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 56, r.rev_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 57, r.brake_out_tag.strip().toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 58, minPwm);
    sqlite3_bind_double(stmt, 59, maxPwm);
    sqlite3_bind_int   (stmt, 60, deadMs);

    if (sqlite3_step(stmt) != SQLITE_DONE) {
        errMsg = "SQLite step failed updating axis_config";
        return false;
    }
    return true;
}

alias listAxisConfigsFromDb = loadAxisConfigsFromDb;

AxisConfigRow[] loadAxisConfigsFromDb(sqlite3* db) {
    AxisConfigRow[] rows;
    if (db is null) return rows;
    ensureAxisConfigTableOnDb(db);

    enum string sql = `
SELECT name, enabled_cfg, motion_axis_idx, units,
       pulses_per_unit, invert_dir, in_pos_deadband,
       pull_in_dir, pull_in_dist,
       soft_min, soft_max,
       default_vel, max_vel, default_accel, max_accel, default_decel, max_decel,
       pin_home_tag, pin_home_invert,
       pin_lim_neg_tag, pin_lim_neg_invert,
       pin_lim_pos_tag, pin_lim_pos_invert,
       pin_estop_tag, pin_estop_invert,
       require_homing, home_dir, home_search_vel, home_latch_vel, home_offset,
       drive_steps_per_rev, gear_ratio_num, gear_ratio_den, lead_per_rev, motor_current_ma, mech_calc_enabled,
       COALESCE(bus_id, 'ECAT'), COALESCE(follow_master_axis, ''), COALESCE(follow_ratio_num, 1.0), COALESCE(follow_ratio_den, 1.0),
       COALESCE(drive_mode, 'CIA402'), COALESCE(pos_feedback_tag, ''), COALESCE(pos_feedback_scale, 1.0), COALESCE(pos_feedback_offset, 0.0),
       COALESCE(extend_out_tag, ''), COALESCE(retract_out_tag, ''), COALESCE(fast_out_tag, ''), COALESCE(prop_out_tag, ''),
       COALESCE(in_pos_band, 0.015), COALESCE(approach_window, 0.250), COALESCE(stall_timeout_ms, 2000), COALESCE(prop_kp, 25.0),
       COALESCE(owner_block, ''), COALESCE(pwm_out_tag, ''), COALESCE(fwd_out_tag, ''), COALESCE(rev_out_tag, ''), COALESCE(brake_out_tag, ''),
       COALESCE(min_pwm_pct, 12.0), COALESCE(max_pwm_pct, 100.0), COALESCE(dir_deadtime_ms, 25)
FROM axis_config
ORDER BY motion_axis_idx ASC, name ASC;`;

    sqlite3_stmt* stmt = null;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) != SQLITE_OK) return rows;
    scope(exit) sqlite3_finalize(stmt);

    while (sqlite3_step(stmt) == SQLITE_ROW) {
        AxisConfigRow r;
        r.name                = sanitizeAxisConfigIdent(colText(stmt, 0));
        if (r.name.length == 0) continue;
        r.enabled_cfg         = sqlite3_column_int(stmt, 1);
        r.motion_axis_idx     = sqlite3_column_int(stmt, 2);
        r.units               = colText(stmt, 3);
        r.pulses_per_unit     = sqlite3_column_double(stmt, 4);
        r.invert_dir          = sqlite3_column_int(stmt, 5);
        r.in_pos_deadband     = sqlite3_column_double(stmt, 6);
        r.pull_in_dir         = sqlite3_column_int(stmt, 7);
        r.pull_in_dist        = sqlite3_column_double(stmt, 8);
        r.soft_min            = sqlite3_column_double(stmt, 9);
        r.soft_max            = sqlite3_column_double(stmt, 10);
        r.default_vel         = sqlite3_column_double(stmt, 11);
        r.max_vel             = sqlite3_column_double(stmt, 12);
        r.default_accel       = sqlite3_column_double(stmt, 13);
        r.max_accel           = sqlite3_column_double(stmt, 14);
        r.default_decel       = sqlite3_column_double(stmt, 15);
        r.max_decel           = sqlite3_column_double(stmt, 16);
        r.pin_home_tag        = colText(stmt, 17);
        r.pin_home_invert     = sqlite3_column_int(stmt, 18);
        r.pin_lim_neg_tag     = colText(stmt, 19);
        r.pin_lim_neg_invert  = sqlite3_column_int(stmt, 20);
        r.pin_lim_pos_tag     = colText(stmt, 21);
        r.pin_lim_pos_invert  = sqlite3_column_int(stmt, 22);
        r.pin_estop_tag       = colText(stmt, 23);
        r.pin_estop_invert    = sqlite3_column_int(stmt, 24);
        r.require_homing      = sqlite3_column_int(stmt, 25);
        r.home_dir            = sqlite3_column_int(stmt, 26);
        r.home_search_vel     = sqlite3_column_double(stmt, 27);
        r.home_latch_vel      = sqlite3_column_double(stmt, 28);
        r.home_offset         = sqlite3_column_double(stmt, 29);
        r.drive_steps_per_rev = sqlite3_column_double(stmt, 30);
        r.gear_ratio_num      = sqlite3_column_double(stmt, 31);
        r.gear_ratio_den      = sqlite3_column_double(stmt, 32);
        r.lead_per_rev        = sqlite3_column_double(stmt, 33);
        r.motor_current_ma    = sqlite3_column_int(stmt, 34);
        r.mech_calc_enabled   = sqlite3_column_int(stmt, 35);
        r.bus_id              = colText(stmt, 36).strip().length ? colText(stmt, 36).strip().toUpper() : "ECAT";
        r.follow_master_axis  = sanitizeAxisConfigIdent(colText(stmt, 37));
        r.follow_ratio_num    = sqlite3_column_double(stmt, 38);
        r.follow_ratio_den    = sqlite3_column_double(stmt, 39);
        r.drive_mode          = normalizeAxisDriveModeStr(colText(stmt, 40));
        r.pos_feedback_tag    = colText(stmt, 41);
        r.pos_feedback_scale  = sqlite3_column_double(stmt, 42);
        r.pos_feedback_offset = sqlite3_column_double(stmt, 43);
        r.extend_out_tag      = colText(stmt, 44);
        r.retract_out_tag     = colText(stmt, 45);
        r.fast_out_tag        = colText(stmt, 46);
        r.prop_out_tag        = colText(stmt, 47);
        r.in_pos_band         = sqlite3_column_double(stmt, 48);
        r.approach_window     = sqlite3_column_double(stmt, 49);
        r.stall_timeout_ms    = sqlite3_column_int(stmt, 50);
        r.prop_kp             = sqlite3_column_double(stmt, 51);
        import runtime.equipment_bundles : sanitizeOwnerBlockIdent;
        r.owner_block         = sanitizeOwnerBlockIdent(colText(stmt, 52));
        r.pwm_out_tag         = colText(stmt, 53);
        r.fwd_out_tag         = colText(stmt, 54);
        r.rev_out_tag         = colText(stmt, 55);
        r.brake_out_tag       = colText(stmt, 56);
        r.min_pwm_pct         = sqlite3_column_double(stmt, 57);
        r.max_pwm_pct         = sqlite3_column_double(stmt, 58);
        r.dir_deadtime_ms     = sqlite3_column_int(stmt, 59);
        rows ~= r;
    }
    return rows;
}

private void ensureMotionChannelSlotsRegistered(sqlite3* db, string busId, int axisIdx) {
    if (g_mech_shm is null || axisIdx < 0 || axisIdx > 7) return;
    string ts = nowTimeStr();
    char[16] normBus = 0;
    size_t nbLen = normalizeMotionBusId(normBus, busId);
    string cleanBus = nbLen > 0 ? normBus[0 .. nbLen].idup : "ECAT";

    static immutable string[4][6] busSpecs = [
        ["Heartbeat",     "int",   "0",     "read_only"],
        ["BusUp",         "bool",  "false", "read_only"],
        ["SlaveCount",    "int",   "0",     "read_only"],
        ["WkcExpected",   "int",   "0",     "read_only"],
        ["WkcActual",     "int",   "0",     "read_only"],
        ["CycleJitterUs", "float", "0.0",   "read_only"],
    ];
    auto ensureMotSlot = (string vname, string vtype, string defVal, string desc, string accScope) {
        int slot = getGlobalSlotIndexStrict("MOTION", vname);
        if (slot < 0) {
            slot = registerOrUpdateGlobal(vname, vtype, defVal, 0, desc, ts, defVal, 0, false, false, "MOTION", accScope);
        }
        if (db !is null) {
            sqlite3_stmt* ins = null;
            enum string insSql = `INSERT OR IGNORE INTO sys_globals
                (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope)
                VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, 'MOTION', ?6);`;
            if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &ins, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(ins);
                sqlite3_bind_text(ins, 1, vname.toStringz(),    -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, vtype.toStringz(),    -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, defVal.toStringz(),   -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, desc.toStringz(),     -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, ts.toStringz(),       -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 6, accScope.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
            if (slot >= 0) markGlobalMetaInDb(slot, true);
        }
    };

    char[48] nameBuf = 0;
    foreach (sp; busSpecs) {
        size_t n = formatMotionBusShortName(nameBuf, cleanBus, sp[0]);
        ensureMotSlot(nameBuf[0 .. n].idup, sp[1], sp[2], cleanBus ~ " bus telemetry", sp[3]);
    }

    static immutable string[4][32] axisSpecs = [
        ["ManualLease",   "bool",  "false",  "read_write"],
        ["Enable",        "bool",  "false",  "read_write"],
        ["FaultReset",    "bool",  "false",  "read_write"],
        ["JogFwd",        "bool",  "false",  "read_write"],
        ["JogRev",        "bool",  "false",  "read_write"],
        ["MoveAbs",       "bool",  "false",  "read_write"],
        ["Home",          "bool",  "false",  "read_write"],
        ["QuickStop",     "bool",  "false",  "read_write"],
        ["Mode",          "int",   "3",      "read_write"],
        ["TargetPos",     "float", "0",      "read_write"],
        ["JogVel",        "float", "2000",   "read_write"],
        ["ProfileVel",    "float", "20000",  "read_write"],
        ["Accel",         "float", "100000", "read_write"],
        ["Decel",         "float", "100000", "read_write"],
        ["DoutMask",      "int",   "0",      "read_write"],
        ["Out1Cmd",       "bool",  "false",  "read_write"],
        ["Out2Cmd",       "bool",  "false",  "read_write"],
        ["Statusword",    "int",   "0",      "read_only"],
        ["Ready",         "bool",  "false",  "read_only"],
        ["Enabled",       "bool",  "false",  "read_only"],
        ["Fault",         "bool",  "false",  "read_only"],
        ["TargetReached", "bool",  "false",  "read_only"],
        ["ErrorCode",     "int",   "0",      "read_only"],
        ["ActualPos",     "float", "0",      "read_only"],
        ["ActualVel",     "float", "0",      "read_only"],
        ["DinMask",       "int",   "0",      "read_only"],
        ["In3",           "bool",  "false",  "read_only"],
        ["In4",           "bool",  "false",  "read_only"],
        ["In5",           "bool",  "false",  "read_only"],
        ["In6",           "bool",  "false",  "read_only"],
        ["Out1",          "bool",  "false",  "read_only"],
        ["Out2",          "bool",  "false",  "read_only"],
    ];
    foreach (sp; axisSpecs) {
        size_t n = formatBusAxisShortName(nameBuf, cleanBus, cast(uint)axisIdx, sp[0]);
        ensureMotSlot(nameBuf[0 .. n].idup, sp[1], sp[2], "CiA 402 motion channel tag", sp[3]);
    }
}

private void ensureAxisBlackboardSlotsRegistered(sqlite3* db, ref const(AxisConfigRow) r) {
    if (g_mech_shm is null) return;
    string ts = nowTimeStr();
    string pfx = r.name ~ ".";

    string defVelStr = format("%g", r.default_vel > 0.0 ? r.default_vel : 2.0);
    string defAccStr = format("%g", r.default_accel > 0.0 ? r.default_accel : 10.0);
    string defDecStr = format("%g", r.default_decel > 0.0 ? r.default_decel : 10.0);

    struct TagSpec { string suffix; string vtype; string initVal; string accScope; string desc; }
    TagSpec[26] specs = [
        // 13 Writable Command / Setpoint Fields
        TagSpec("Enable",       "bool",  "false",   "read_write", "Declarative axis enable"),
        TagSpec("FaultReset",   "bool",  "false",   "read_write", "Axis fault reset"),
        TagSpec("ManualLease",  "bool",  "false",   "read_write", "Manual UI/pendant arbitration lease"),
        TagSpec("Mode",         "int",   "0",       "read_write", "0=Disabled, 1=PositionChase, 2=VelocityChase, 3=HomeSearch"),
        TagSpec("TargetPos",    "float", "0",       "read_write", "Target position in engineering units"),
        TagSpec("TargetVel",    "float", "0",       "read_write", "Signed target velocity in units/s for VelocityChase"),
        TagSpec("ProfileVel",   "float", defVelStr, "read_write", "Cruise speed in units/s for PositionChase"),
        TagSpec("ProfileAccel", "float", defAccStr, "read_write", "Profile acceleration in units/s^2"),
        TagSpec("ProfileDecel", "float", defDecStr, "read_write", "Profile deceleration in units/s^2"),
        TagSpec("NudgeDelta",   "float", "0",       "read_write", "Atomic relative nudge delta (consumed & cleared by AxisSupervisor)"),
        TagSpec("JogFwd",       "bool",  "false",   "read_write", "Positive engineering jog command"),
        TagSpec("JogRev",       "bool",  "false",   "read_write", "Negative engineering jog command"),
        TagSpec("MoveAbs",      "bool",  "false",   "read_write", "Trigger PositionChase to TargetPos"),

        // 13 Read-Only Telemetry Fields
        TagSpec("ActualPos",    "float", "0",       "read_only",  "Scaled actual position in engineering units"),
        TagSpec("ActualVel",    "float", "0",       "read_only",  "Scaled actual velocity in engineering units/s"),
        TagSpec("AtTarget",     "bool",  "false",   "read_only",  "Settled within in_pos_deadband / in_pos_band"),
        TagSpec("InPos",        "bool",  "false",   "read_only",  "Axis settled inside in-position band"),
        TagSpec("IsBusy",       "bool",  "false",   "read_only",  "Axis move, pull-in, velocity chase, or home search in progress"),
        TagSpec("IsEnabled",    "bool",  "false",   "read_only",  "Axis armed, healthy, and EStop clear"),
        TagSpec("IsHomed",      "bool",  "false",   "read_only",  "Axis home reference calibrated"),
        TagSpec("IsFaulted",    "bool",  "false",   "read_only",  "Drive/valve fault or EStop interlock active"),
        TagSpec("FaultCode",    "int",   "0",       "read_only",  "Drive CoE 0x603F error code or supervisor fault code"),
        TagSpec("HomeSwitch",   "bool",  "false",   "read_only",  "Live polarity-resolved Home switch state"),
        TagSpec("LimNeg",       "bool",  "false",   "read_only",  "Live polarity-resolved Negative limit switch state"),
        TagSpec("LimPos",       "bool",  "false",   "read_only",  "Live polarity-resolved Positive limit switch state"),
        TagSpec("EStop",        "bool",  "false",   "read_only",  "Live polarity-resolved E-Stop interlock state"),
    ];

    foreach (ref sp; specs) {
        string vname = pfx ~ sp.suffix;
        int slot = getGlobalSlotIndexStrict("AXIS", vname);
        if (slot < 0) {
            slot = registerOrUpdateGlobal(
                vname, sp.vtype, sp.initVal, 0, sp.desc, ts, sp.initVal, 0, false, false, "AXIS", sp.accScope
            );
        } else if (g_mech_shm !is null) {
            g_mech_shm.globals[slot].read_only = (sp.accScope == "read_only") ? 1 : 0;
        }
        if (db !is null) {
            sqlite3_stmt* ins = null;
            enum string insSql = `INSERT OR IGNORE INTO sys_globals
                (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope)
                VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, 'AXIS', ?6);`;
            if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &ins, null) == SQLITE_OK) {
                scope(exit) sqlite3_finalize(ins);
                sqlite3_bind_text(ins, 1, vname.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, sp.vtype.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, sp.initVal.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, sp.desc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, ts.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 6, sp.accScope.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
            if (slot >= 0) {
                markGlobalMetaInDb(slot, true);
            }
        }
    }
}

private void copyNormalizedPinRef(string rawTag, ref char[80] outBuf, out size_t outLen) nothrow {
    memset(outBuf.ptr, 0, outBuf.length);
    outLen = 0;
    string norm = normalizeCanonicalGlobalRef(rawTag);
    if (norm.length == 0) return;
    size_t n = norm.length < (outBuf.length - 1) ? norm.length : (outBuf.length - 1);
    memcpy(outBuf.ptr, norm.ptr, n);
    outBuf[n] = 0;
    outLen = n;
}

private AxisConfigFixed toFixedAxisConfig(ref const(AxisConfigRow) r) nothrow {
    AxisConfigFixed f;
    copyStrToFixed(f.name, r.name);
    f.nameLen           = strlen(f.name.ptr);
    f.enabled_cfg       = (r.enabled_cfg != 0);
    f.motion_axis_idx   = r.motion_axis_idx;
    copyStrToFixed(f.units, r.units.length ? r.units : "in");

    f.pulses_per_unit   = (isFinite(r.pulses_per_unit) && fabs(r.pulses_per_unit) > 1e-9) ? r.pulses_per_unit : 10000.0;
    f.invert_dir        = r.invert_dir != 0 ? 1 : 0;
    f.in_pos_deadband   = (isFinite(r.in_pos_deadband) && r.in_pos_deadband > 0.0) ? r.in_pos_deadband : 0.002;

    f.pull_in_dir       = r.pull_in_dir < 0 ? -1 : (r.pull_in_dir > 0 ? 1 : 0);
    f.pull_in_dist      = (isFinite(r.pull_in_dist) && r.pull_in_dist >= 0.0) ? r.pull_in_dist : 0.25;

    f.soft_min          = isFinite(r.soft_min) ? r.soft_min : 0.0;
    f.soft_max          = isFinite(r.soft_max) ? r.soft_max : 96.0;
    f.default_vel       = (isFinite(r.default_vel)   && r.default_vel   > 0.0) ? r.default_vel   : 2.0;
    f.max_vel           = (isFinite(r.max_vel)       && r.max_vel       > 0.0) ? r.max_vel       : 10.0;
    f.default_accel     = (isFinite(r.default_accel) && r.default_accel > 0.0) ? r.default_accel : 10.0;
    f.max_accel         = (isFinite(r.max_accel)     && r.max_accel     > 0.0) ? r.max_accel     : 50.0;
    f.default_decel     = (isFinite(r.default_decel) && r.default_decel > 0.0) ? r.default_decel : 10.0;
    f.max_decel         = (isFinite(r.max_decel)     && r.max_decel     > 0.0) ? r.max_decel     : 50.0;

    copyNormalizedPinRef(r.pin_home_tag,    f.pin_home_ref,    f.pin_home_len);
    f.pin_home_invert    = (r.pin_home_invert != 0);
    copyNormalizedPinRef(r.pin_lim_neg_tag, f.pin_lim_neg_ref, f.pin_lim_neg_len);
    f.pin_lim_neg_invert = (r.pin_lim_neg_invert != 0);
    copyNormalizedPinRef(r.pin_lim_pos_tag, f.pin_lim_pos_ref, f.pin_lim_pos_len);
    f.pin_lim_pos_invert = (r.pin_lim_pos_invert != 0);
    copyNormalizedPinRef(r.pin_estop_tag,   f.pin_estop_ref,   f.pin_estop_len);
    f.pin_estop_invert   = (r.pin_estop_invert != 0);

    f.require_homing  = (r.require_homing != 0);
    f.home_dir        = (r.home_dir >= 0) ? 1 : -1;
    f.home_search_vel = (isFinite(r.home_search_vel) && r.home_search_vel > 0.0) ? r.home_search_vel : 0.75;
    f.home_latch_vel  = (isFinite(r.home_latch_vel)  && r.home_latch_vel  > 0.0) ? r.home_latch_vel  : 0.15;
    f.home_offset     = isFinite(r.home_offset) ? supClamp(r.home_offset, -1_000_000.0, 1_000_000.0) : 0.0;

    f.bus_id_len = normalizeMotionBusId(f.bus_id, r.bus_id);
    copyStrToFixed(f.follow_master, sanitizeAxisConfigIdent(r.follow_master_axis));
    f.follow_master_len = strlen(f.follow_master.ptr);
    f.follow_ratio_num  = isFinite(r.follow_ratio_num) ? r.follow_ratio_num : 1.0;
    f.follow_ratio_den  = (isFinite(r.follow_ratio_den) && fabs(r.follow_ratio_den) > 1e-9) ? r.follow_ratio_den : 1.0;

    f.drive_mode          = parseAxisDriveModeEnum(r.drive_mode);
    copyNormalizedPinRef(r.pos_feedback_tag, f.pos_feedback_ref, f.pos_feedback_len);
    f.pos_feedback_scale  = (isFinite(r.pos_feedback_scale) && fabs(r.pos_feedback_scale) > 1e-12) ? r.pos_feedback_scale : 1.0;
    f.pos_feedback_offset = isFinite(r.pos_feedback_offset) ? r.pos_feedback_offset : 0.0;
    copyNormalizedPinRef(r.extend_out_tag,   f.extend_out_ref,   f.extend_out_len);
    copyNormalizedPinRef(r.retract_out_tag,  f.retract_out_ref,  f.retract_out_len);
    copyNormalizedPinRef(r.fast_out_tag,     f.fast_out_ref,     f.fast_out_len);
    copyNormalizedPinRef(r.prop_out_tag,     f.prop_out_ref,     f.prop_out_len);
    f.in_pos_band         = (isFinite(r.in_pos_band) && r.in_pos_band > 0.0) ? r.in_pos_band : 0.015;
    f.approach_window     = (isFinite(r.approach_window) && r.approach_window >= 0.0) ? r.approach_window : 0.250;
    f.stall_timeout_ms    = (r.stall_timeout_ms >= 0) ? r.stall_timeout_ms : 2000;
    f.prop_kp             = (isFinite(r.prop_kp) && r.prop_kp > 0.0) ? r.prop_kp : 25.0;
    copyNormalizedPinRef(r.pwm_out_tag,   f.pwm_out_ref,   f.pwm_out_len);
    copyNormalizedPinRef(r.fwd_out_tag,   f.fwd_out_ref,   f.fwd_out_len);
    copyNormalizedPinRef(r.rev_out_tag,   f.rev_out_ref,   f.rev_out_len);
    copyNormalizedPinRef(r.brake_out_tag, f.brake_out_ref, f.brake_out_len);
    f.min_pwm_pct         = isFinite(r.min_pwm_pct) ? supClamp(r.min_pwm_pct, 0.0, 100.0) : 12.0;
    f.max_pwm_pct         = isFinite(r.max_pwm_pct) ? supClamp(r.max_pwm_pct, f.min_pwm_pct, 100.0) : 100.0;
    f.dir_deadtime_ms     = (r.dir_deadtime_ms >= 0 && r.dir_deadtime_ms <= 5000) ? r.dir_deadtime_ms : 25;
    return f;
}

/// Hydrate all configured axes from `axis_config`, register `g.AXIS.<NAME>.*` + `g.MOTION.AXIS<idx>.*`
/// slots, and pre-resolve direct SHM slot indices once outside the cyclic scan loop.
void hydrateAxisSupervisorFromDb(sqlite3* db = null, bool preserveCalibration = false) {
    if (db is null) db = g_db;
    if (db is null) return;

    AxisConfigRow[] rows = loadAxisConfigsFromDb(db);
    if (rows.length > 0 && g_db !is null) {
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('AXIS', 'Declarative Setpoint-Chasing Axis Supervisor tags');");
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('MOTION', 'CiA 402 EtherCAT & closed-loop motion axis tags');");
    }

    if (g_mech_shm !is null) {
        foreach (ref r; rows) {
            if (r.enabled_cfg != 0 && parseAxisDriveModeEnum(r.drive_mode) == AxisDriveMode.Cia402) {
                ensureMotionChannelSlotsRegistered(db, r.bus_id, r.motion_axis_idx);
            }
            ensureAxisBlackboardSlotsRegistered(db, r);
        }
    }

    SupervisedAxis[MAX_SUPERVISED_AXES] staged;
    uint stagedCount = 0;

    acquireAxisSupLock();
    {
        scope(exit) releaseAxisSupLock();
        foreach (ref r; rows) {
            if (stagedCount >= MAX_SUPERVISED_AXES) break;
            SupervisedAxis sa;
            sa.cfg               = toFixedAxisConfig(r);
            sa.resolvedSchemaGen = uint.max;

            bool matchedPrev = false;
            if (preserveCalibration) {
                for (uint k = 0; k < g_supervised_axis_count; ++k) {
                    const(char)[] prevNm = g_supervised_axes[k].cfg.name[0 .. g_supervised_axes[k].cfg.nameLen];
                    if (prevNm == r.name &&
                        g_supervised_axes[k].cfg.drive_mode == sa.cfg.drive_mode &&
                        g_supervised_axes[k].cfg.motion_axis_idx == sa.cfg.motion_axis_idx &&
                        fabs(g_supervised_axes[k].cfg.home_offset - sa.cfg.home_offset) < 1e-9 &&
                        fabs(g_supervised_axes[k].cfg.pulses_per_unit - sa.cfg.pulses_per_unit) < 1e-9 &&
                        fabs(g_supervised_axes[k].cfg.pos_feedback_scale - sa.cfg.pos_feedback_scale) < 1e-9 &&
                        fabs(g_supervised_axes[k].cfg.pos_feedback_offset - sa.cfg.pos_feedback_offset) < 1e-9 &&
                        g_supervised_axes[k].cfg.invert_dir == sa.cfg.invert_dir) {
                        sa.zeroPulseOffset      = supIsFinite(g_supervised_axes[k].zeroPulseOffset) ? g_supervised_axes[k].zeroPulseOffset : 0.0;
                        sa.isHomed              = g_supervised_axes[k].isHomed;
                        sa.supervisorEngaged    = g_supervised_axes[k].supervisorEngaged;
                        sa.lastSeenBootGen      = g_supervised_axes[k].lastSeenBootGen;
                        sa.hasSeenBootGen       = g_supervised_axes[k].hasSeenBootGen;
                        sa.lastSeenDisarmGen    = g_supervised_axes[k].lastSeenDisarmGen;
                        sa.hasSeenDisarmGen     = g_supervised_axes[k].hasSeenDisarmGen;
                        sa.hasSeenEcatHeartbeat = g_supervised_axes[k].hasSeenEcatHeartbeat;
                        sa.commFaultLatched     = g_supervised_axes[k].commFaultLatched;
                        sa.valveArmed           = g_supervised_axes[k].valveArmed;
                        sa.prevValveCmdEnable   = g_supervised_axes[k].prevValveCmdEnable;
                        sa.stallFaultLatched    = g_supervised_axes[k].stallFaultLatched;
                        sa.slipFaultLatched     = g_supervised_axes[k].slipFaultLatched;
                        sa.runawayFaultLatched  = g_supervised_axes[k].runawayFaultLatched;
                        sa.feedbackFaultLatched = g_supervised_axes[k].feedbackFaultLatched;
                        matchedPrev             = true;
                        break;
                    }
                }
            }

            if (g_mech_shm !is null) {
                refreshAxisSlotsIfSchemaChanged(g_mech_shm, sa);
                if (!matchedPrev && sa.cfg.drive_mode != AxisDriveMode.Cia402) {
                    // IEC 60204-1 anti-lunge: require a fresh 0 -> 1 rising edge if Enable was pre-set at boot
                    sa.prevValveCmdEnable = supReadBool(g_mech_shm, sa.ax.sEnable);
                    sa.valveArmed         = false;
                }
                ulong nowNs = monotonicNs();
                if (supReadFloat(g_mech_shm, sa.ax.sProfileVel)   <= 0.0) supWriteFloat(g_mech_shm, sa.ax.sProfileVel,   sa.cfg.default_vel,   nowNs);
                if (supReadFloat(g_mech_shm, sa.ax.sProfileAccel) <= 0.0) supWriteFloat(g_mech_shm, sa.ax.sProfileAccel, sa.cfg.default_accel, nowNs);
                if (supReadFloat(g_mech_shm, sa.ax.sProfileDecel) <= 0.0) supWriteFloat(g_mech_shm, sa.ax.sProfileDecel, sa.cfg.default_decel, nowNs);
            }

            staged[stagedCount++] = sa;
        }

        for (uint i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            g_supervised_axes[i] = (i < stagedCount) ? staged[i] : SupervisedAxis.init;
        }
        g_supervised_axis_count = stagedCount;

        uint s0 = atomicLoad!(MemoryOrder.acq)(g_sup_binding_seq);
        atomicStore!(MemoryOrder.rel)(g_sup_binding_seq, s0 + 1U);
        for (uint i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            if (i < stagedCount) {
                AxisMotionBindingSnap bs;
                bs.used      = staged[i].cfg.enabled_cfg;
                bs.name      = staged[i].cfg.name;
                bs.nameLen   = staged[i].cfg.nameLen;
                bs.busId     = staged[i].cfg.bus_id;
                bs.busLen    = staged[i].cfg.bus_id_len;
                bs.motionIdx = (staged[i].cfg.drive_mode == AxisDriveMode.Cia402) ? staged[i].cfg.motion_axis_idx : -1;
                g_sup_binding_snaps[i] = bs;
            } else {
                g_sup_binding_snaps[i] = AxisMotionBindingSnap.init;
            }
        }
        atomicFence!(MemoryOrder.rel)();
        atomicStore!(MemoryOrder.rel)(g_sup_binding_seq, s0 + 2U);

        uint vs0 = atomicLoad!(MemoryOrder.acq)(g_valve_sim_snap_seq);
        atomicStore!(MemoryOrder.rel)(g_valve_sim_snap_seq, vs0 + 1U);
        for (uint i = 0; i < MAX_SUPERVISED_AXES; ++i) {
            if (i < stagedCount && staged[i].cfg.enabled_cfg && staged[i].cfg.drive_mode != AxisDriveMode.Cia402) {
                ValveAxisSimSnap vs;
                vs.used         = true;
                vs.driveMode    = staged[i].cfg.drive_mode;
                vs.fbRef        = staged[i].cfg.pos_feedback_ref;
                vs.fbLen        = staged[i].cfg.pos_feedback_len;
                vs.fbScale      = staged[i].cfg.pos_feedback_scale;
                vs.fbOffset     = staged[i].cfg.pos_feedback_offset;
                vs.invertDir    = staged[i].cfg.invert_dir;
                vs.extRef       = staged[i].cfg.extend_out_ref;
                vs.extLen       = staged[i].cfg.extend_out_len;
                vs.retRef       = staged[i].cfg.retract_out_ref;
                vs.retLen       = staged[i].cfg.retract_out_len;
                vs.fastRef      = staged[i].cfg.fast_out_ref;
                vs.fastLen      = staged[i].cfg.fast_out_len;
                vs.propRef      = staged[i].cfg.prop_out_ref;
                vs.propLen      = staged[i].cfg.prop_out_len;
                vs.pwmRef       = staged[i].cfg.pwm_out_ref;
                vs.pwmLen       = staged[i].cfg.pwm_out_len;
                vs.fwdRef       = staged[i].cfg.fwd_out_ref;
                vs.fwdLen       = staged[i].cfg.fwd_out_len;
                vs.revRef       = staged[i].cfg.rev_out_ref;
                vs.revLen       = staged[i].cfg.rev_out_len;
                vs.brakeRef     = staged[i].cfg.brake_out_ref;
                vs.brakeLen     = staged[i].cfg.brake_out_len;
                vs.minPwmPct    = staged[i].cfg.min_pwm_pct;
                vs.maxPwmPct    = staged[i].cfg.max_pwm_pct;
                vs.maxVel       = staged[i].cfg.max_vel;
                vs.defaultVel   = staged[i].cfg.default_vel;
                vs.homeLatchVel = staged[i].cfg.home_latch_vel;
                vs.softMin      = staged[i].cfg.soft_min;
                vs.softMax      = staged[i].cfg.soft_max;
                g_valve_sim_snaps[i] = vs;
            } else {
                g_valve_sim_snaps[i] = ValveAxisSimSnap.init;
            }
        }
        atomicFence!(MemoryOrder.rel)();
        atomicStore!(MemoryOrder.rel)(g_valve_sim_snap_seq, vs0 + 2U);
    }

    // Run one immediate ingress sync so ActualPos/TargetPos/Pin telemetry are populated before first scan
    if (g_mech_shm !is null && stagedCount > 0) {
        axisSupervisorIngress();
    }
}

JSONValue axisConfigRowToJson(ref const(AxisConfigRow) r) {
    JSONValue j = parseJSON("{}");
    j["name"]               = JSONValue(r.name);
    j["enabled_cfg"]        = JSONValue(r.enabled_cfg != 0 ? 1 : 0);
    j["motion_axis_idx"]    = JSONValue(r.motion_axis_idx);
    j["units"]              = JSONValue(r.units);
    j["pulses_per_unit"]    = JSONValue(r.pulses_per_unit);
    j["invert_dir"]         = JSONValue(r.invert_dir != 0 ? 1 : 0);
    j["in_pos_deadband"]    = JSONValue(r.in_pos_deadband);
    j["pull_in_dir"]        = JSONValue(r.pull_in_dir);
    j["pull_in_dist"]       = JSONValue(r.pull_in_dist);
    j["soft_min"]           = JSONValue(r.soft_min);
    j["soft_max"]           = JSONValue(r.soft_max);
    j["default_vel"]        = JSONValue(r.default_vel);
    j["max_vel"]            = JSONValue(r.max_vel);
    j["default_accel"]      = JSONValue(r.default_accel);
    j["max_accel"]          = JSONValue(r.max_accel);
    j["default_decel"]      = JSONValue(r.default_decel);
    j["max_decel"]          = JSONValue(r.max_decel);
    j["pin_home_tag"]       = JSONValue(r.pin_home_tag);
    j["pin_home_invert"]    = JSONValue(r.pin_home_invert != 0 ? 1 : 0);
    j["pin_lim_neg_tag"]    = JSONValue(r.pin_lim_neg_tag);
    j["pin_lim_neg_invert"] = JSONValue(r.pin_lim_neg_invert != 0 ? 1 : 0);
    j["pin_lim_pos_tag"]    = JSONValue(r.pin_lim_pos_tag);
    j["pin_lim_pos_invert"] = JSONValue(r.pin_lim_pos_invert != 0 ? 1 : 0);
    j["pin_estop_tag"]      = JSONValue(r.pin_estop_tag);
    j["pin_estop_invert"]   = JSONValue(r.pin_estop_invert != 0 ? 1 : 0);
    j["require_homing"]      = JSONValue(r.require_homing != 0 ? 1 : 0);
    j["home_dir"]            = JSONValue(r.home_dir);
    j["home_search_vel"]     = JSONValue(r.home_search_vel);
    j["home_latch_vel"]      = JSONValue(r.home_latch_vel);
    j["home_offset"]         = JSONValue(r.home_offset);
    j["drive_steps_per_rev"] = JSONValue(r.drive_steps_per_rev);
    j["gear_ratio_num"]      = JSONValue(r.gear_ratio_num);
    j["gear_ratio_den"]      = JSONValue(r.gear_ratio_den);
    j["lead_per_rev"]        = JSONValue(r.lead_per_rev);
    j["motor_current_ma"]    = JSONValue(r.motor_current_ma);
    j["mech_calc_enabled"]   = JSONValue(r.mech_calc_enabled != 0 ? 1 : 0);
    j["bus_id"]              = JSONValue(r.bus_id.length ? r.bus_id : "ECAT");
    j["follow_master_axis"]  = JSONValue(r.follow_master_axis);
    j["follow_ratio_num"]    = JSONValue(r.follow_ratio_num);
    j["follow_ratio_den"]    = JSONValue(r.follow_ratio_den);
    j["drive_mode"]          = JSONValue(normalizeAxisDriveModeStr(r.drive_mode));
    j["pos_feedback_tag"]    = JSONValue(r.pos_feedback_tag);
    j["pos_feedback_scale"]  = JSONValue(r.pos_feedback_scale);
    j["pos_feedback_offset"] = JSONValue(r.pos_feedback_offset);
    j["extend_out_tag"]      = JSONValue(r.extend_out_tag);
    j["retract_out_tag"]     = JSONValue(r.retract_out_tag);
    j["fast_out_tag"]        = JSONValue(r.fast_out_tag);
    j["prop_out_tag"]        = JSONValue(r.prop_out_tag);
    j["in_pos_band"]         = JSONValue(r.in_pos_band);
    j["approach_window"]     = JSONValue(r.approach_window);
    j["stall_timeout_ms"]    = JSONValue(r.stall_timeout_ms);
    j["prop_kp"]             = JSONValue(r.prop_kp);
    j["owner_block"]         = JSONValue(r.owner_block);
    j["pwm_out_tag"]         = JSONValue(r.pwm_out_tag);
    j["fwd_out_tag"]         = JSONValue(r.fwd_out_tag);
    j["rev_out_tag"]         = JSONValue(r.rev_out_tag);
    j["brake_out_tag"]       = JSONValue(r.brake_out_tag);
    j["min_pwm_pct"]         = JSONValue(r.min_pwm_pct);
    j["max_pwm_pct"]         = JSONValue(r.max_pwm_pct);
    j["dir_deadtime_ms"]     = JSONValue(r.dir_deadtime_ms);
    return j;
}

private double jsonNumOr(JSONValue jb, string key, double fallback) {
    if (jb.type != JSONType.object || (key !in jb)) return fallback;
    auto v = jb[key];
    if (v.type == JSONType.float_)   return isFinite(v.floating) ? v.floating : fallback;
    if (v.type == JSONType.integer)  return cast(double)v.integer;
    if (v.type == JSONType.uinteger) return cast(double)v.uinteger;
    if (v.type == JSONType.string) {
        try {
            double d = to!double(v.str.strip());
            return isFinite(d) ? d : fallback;
        } catch (Exception) {}
    }
    return fallback;
}

private int jsonIntOr(JSONValue jb, string key, int fallback) {
    if (jb.type != JSONType.object || (key !in jb)) return fallback;
    auto v = jb[key];
    if (v.type == JSONType.integer)  return cast(int)v.integer;
    if (v.type == JSONType.uinteger) return cast(int)v.uinteger;
    if (v.type == JSONType.true_)    return 1;
    if (v.type == JSONType.false_)   return 0;
    if (v.type == JSONType.float_) {
        if (!isFinite(v.floating)) return fallback;
        if (v.floating >= cast(double)int.max) return int.max;
        if (v.floating <= cast(double)(int.min + 1)) return int.min + 1;
        return cast(int)llround(v.floating);
    }
    if (v.type == JSONType.string) {
        string s = v.str.strip().toLower();
        if (s == "true" || s == "on" || s == "yes") return 1;
        if (s == "false" || s == "off" || s == "no") return 0;
        try { return to!int(s); } catch (Exception) {}
    }
    return fallback;
}

private string jsonStrOr(JSONValue jb, string key, string fallback) {
    if (jb.type != JSONType.object || (key !in jb)) return fallback;
    auto v = jb[key];
    if (v.type == JSONType.string) return v.str;
    return fallback;
}

AxisConfigRow parseAxisConfigFromJson(JSONValue jb, AxisConfigRow base = AxisConfigRow.init) {
    AxisConfigRow r = base;
    r.name               = sanitizeAxisConfigIdent(jsonStrOr(jb, "name", r.name));
    r.enabled_cfg        = jsonIntOr(jb, "enabled_cfg",        r.enabled_cfg);
    r.motion_axis_idx    = jsonIntOr(jb, "motion_axis_idx",    r.motion_axis_idx);
    r.units              = jsonStrOr(jb, "units",              r.units);
    r.pulses_per_unit    = jsonNumOr(jb, "pulses_per_unit",    r.pulses_per_unit);
    r.invert_dir         = jsonIntOr(jb, "invert_dir",         r.invert_dir);
    r.in_pos_deadband    = jsonNumOr(jb, "in_pos_deadband",    r.in_pos_deadband);
    r.pull_in_dir        = jsonIntOr(jb, "pull_in_dir",        r.pull_in_dir);
    r.pull_in_dist       = jsonNumOr(jb, "pull_in_dist",       r.pull_in_dist);
    r.soft_min           = jsonNumOr(jb, "soft_min",           r.soft_min);
    r.soft_max           = jsonNumOr(jb, "soft_max",           r.soft_max);
    r.default_vel        = jsonNumOr(jb, "default_vel",        r.default_vel);
    r.max_vel            = jsonNumOr(jb, "max_vel",            r.max_vel);
    r.default_accel      = jsonNumOr(jb, "default_accel",      r.default_accel);
    r.max_accel          = jsonNumOr(jb, "max_accel",          r.max_accel);
    r.default_decel      = jsonNumOr(jb, "default_decel",      r.default_decel);
    r.max_decel          = jsonNumOr(jb, "max_decel",          r.max_decel);
    r.pin_home_tag       = jsonStrOr(jb, "pin_home_tag",       r.pin_home_tag);
    r.pin_home_invert    = jsonIntOr(jb, "pin_home_invert",    r.pin_home_invert);
    r.pin_lim_neg_tag    = jsonStrOr(jb, "pin_lim_neg_tag",    r.pin_lim_neg_tag);
    r.pin_lim_neg_invert = jsonIntOr(jb, "pin_lim_neg_invert", r.pin_lim_neg_invert);
    r.pin_lim_pos_tag    = jsonStrOr(jb, "pin_lim_pos_tag",    r.pin_lim_pos_tag);
    r.pin_lim_pos_invert = jsonIntOr(jb, "pin_lim_pos_invert", r.pin_lim_pos_invert);
    r.pin_estop_tag      = jsonStrOr(jb, "pin_estop_tag",      r.pin_estop_tag);
    r.pin_estop_invert   = jsonIntOr(jb, "pin_estop_invert",   r.pin_estop_invert);
    r.require_homing      = jsonIntOr(jb, "require_homing",      r.require_homing);
    r.home_dir            = jsonIntOr(jb, "home_dir",            r.home_dir);
    r.home_search_vel     = jsonNumOr(jb, "home_search_vel",     r.home_search_vel);
    r.home_latch_vel      = jsonNumOr(jb, "home_latch_vel",      r.home_latch_vel);
    r.home_offset         = jsonNumOr(jb, "home_offset",         r.home_offset);
    r.drive_steps_per_rev = jsonNumOr(jb, "drive_steps_per_rev", r.drive_steps_per_rev);
    r.gear_ratio_num      = jsonNumOr(jb, "gear_ratio_num",      r.gear_ratio_num);
    r.gear_ratio_den      = jsonNumOr(jb, "gear_ratio_den",      r.gear_ratio_den);
    r.lead_per_rev        = jsonNumOr(jb, "lead_per_rev",        r.lead_per_rev);
    r.motor_current_ma    = jsonIntOr(jb, "motor_current_ma",    r.motor_current_ma);
    r.mech_calc_enabled   = jsonIntOr(jb, "mech_calc_enabled",   r.mech_calc_enabled);
    r.bus_id              = jsonStrOr(jb, "bus_id",              r.bus_id);
    r.follow_master_axis  = sanitizeAxisConfigIdent(jsonStrOr(jb, "follow_master_axis", r.follow_master_axis));
    r.follow_ratio_num    = jsonNumOr(jb, "follow_ratio_num",    r.follow_ratio_num);
    r.follow_ratio_den    = jsonNumOr(jb, "follow_ratio_den",    r.follow_ratio_den);
    r.drive_mode          = normalizeAxisDriveModeStr(jsonStrOr(jb, "drive_mode", r.drive_mode));
    if (r.drive_mode != "CIA402" && ("motion_axis_idx" !in jb) && base.drive_mode == "CIA402" && base.name != r.name) {
        r.motion_axis_idx = -1;
    }
    r.pos_feedback_tag    = jsonStrOr(jb, "pos_feedback_tag",    r.pos_feedback_tag);
    r.pos_feedback_scale  = jsonNumOr(jb, "pos_feedback_scale",  r.pos_feedback_scale);
    r.pos_feedback_offset = jsonNumOr(jb, "pos_feedback_offset", r.pos_feedback_offset);
    r.extend_out_tag      = jsonStrOr(jb, "extend_out_tag",      r.extend_out_tag);
    r.retract_out_tag     = jsonStrOr(jb, "retract_out_tag",     r.retract_out_tag);
    r.fast_out_tag        = jsonStrOr(jb, "fast_out_tag",        r.fast_out_tag);
    r.prop_out_tag        = jsonStrOr(jb, "prop_out_tag",        r.prop_out_tag);
    r.in_pos_band         = jsonNumOr(jb, "in_pos_band",         r.in_pos_band);
    r.approach_window     = jsonNumOr(jb, "approach_window",     r.approach_window);
    int defStall = (r.drive_mode == "MOTOR_PWM_DIR" && base.drive_mode != "MOTOR_PWM_DIR") ? 1000 : r.stall_timeout_ms;
    r.stall_timeout_ms    = jsonIntOr(jb, "stall_timeout_ms",    defStall);
    r.prop_kp             = jsonNumOr(jb, "prop_kp",             r.prop_kp);
    import runtime.equipment_bundles : sanitizeOwnerBlockIdent;
    r.owner_block         = sanitizeOwnerBlockIdent(jsonStrOr(jb, "owner_block", r.owner_block));
    r.pwm_out_tag         = jsonStrOr(jb, "pwm_out_tag",         r.pwm_out_tag);
    r.fwd_out_tag         = jsonStrOr(jb, "fwd_out_tag",         r.fwd_out_tag);
    r.rev_out_tag         = jsonStrOr(jb, "rev_out_tag",         r.rev_out_tag);
    r.brake_out_tag       = jsonStrOr(jb, "brake_out_tag",       r.brake_out_tag);
    r.min_pwm_pct         = jsonNumOr(jb, "min_pwm_pct",         r.min_pwm_pct);
    r.max_pwm_pct         = jsonNumOr(jb, "max_pwm_pct",         r.max_pwm_pct);
    r.dir_deadtime_ms     = jsonIntOr(jb, "dir_deadtime_ms",     r.dir_deadtime_ms);
    return r;
}

JSONValue buildAxesListJson() {
    JSONValue root = parseJSON("{}");
    JSONValue[] arr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            auto rows = loadAxisConfigsFromDb(g_db);
            foreach (ref r; rows) {
                arr ~= axisConfigRowToJson(r);
            }
        }
    }
    root["ok"]   = JSONValue(true);
    root["axes"] = JSONValue(arr);
    return root;
}

bool saveAxisConfigAndHydrate(JSONValue jb, out string errMsg) {
    errMsg = "";
    AxisConfigRow row;
    synchronized (g_db_mutex) {
        if (g_db is null) { errMsg = "Active SQLite cartridge unavailable"; return false; }
        auto existing = loadAxisConfigsFromDb(g_db);
        string reqName = sanitizeAxisConfigIdent(jsonStrOr(jb, "name", ""));
        AxisConfigRow base = AxisConfigRow.init;
        foreach (ref ex; existing) {
            if (ex.name == reqName) { base = ex; break; }
        }
        row = parseAxisConfigFromJson(jb, base);
        if (!upsertAxisConfigOnDb(g_db, row, errMsg)) return false;

        synchronized (g_block_mutex) {
            bool hasAxisFam = false;
            foreach (ref f; g_families) {
                if (sanitizeFamilyIdent(f.name).toUpper() == "AXIS") { hasAxisFam = true; break; }
            }
            if (!hasAxisFam) {
                g_families ~= FamilyDef("AXIS", "Declarative Setpoint-Chasing Axis Supervisor tags");
            }
        }
        hydrateAxisSupervisorFromDb(g_db, true);
    }
    import runtime.sdk_codegen : generateMechSdkFiles;
    generateMechSdkFiles(true);
    return true;
}

bool deleteAxisConfigAndHydrate(string rawName, out string errMsg) {
    errMsg = "";
    string cleanName = sanitizeAxisConfigIdent(rawName);
    if (cleanName.length == 0) { errMsg = "Missing axis name"; return false; }

    synchronized (g_db_mutex) {
        if (g_db is null) { errMsg = "Active SQLite cartridge unavailable"; return false; }
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(g_db, "DELETE FROM axis_config WHERE name=?1;", -1, &stmt, null) != SQLITE_OK) {
            errMsg = "Failed preparing axis_config delete";
            return false;
        }
        sqlite3_bind_text(stmt, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);

        string pfx = cleanName ~ ".%";
        sqlite3_stmt* gStmt = null;
        if (sqlite3_prepare_v2(g_db, "DELETE FROM sys_globals WHERE upper(family)='AXIS' AND name LIKE ?1;", -1, &gStmt, null) == SQLITE_OK) {
            sqlite3_bind_text(gStmt, 1, pfx.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(gStmt);
            sqlite3_finalize(gStmt);
        }

        // Remove all 26 AXIS.<NAME>.* slots from SHM cleanly
        GlobalKeyPair[AXIS_BLACKBOARD_SUFFIXES.length] dropTargets;
        foreach (idx, sfx; AXIS_BLACKBOARD_SUFFIXES) {
            dropTargets[idx] = GlobalKeyPair("AXIS", cleanName ~ "." ~ sfx);
        }
        bulkDeleteGlobalsFromShm(dropTargets[]);

        hydrateAxisSupervisorFromDb(g_db, true);
    }
    import runtime.sdk_codegen : generateMechSdkFiles;
    generateMechSdkFiles(true);
    return true;
}
