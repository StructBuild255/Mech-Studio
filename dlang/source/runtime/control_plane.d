module runtime.control_plane;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp, atomicFence, MemoryOrder;
import core.stdc.math : fabs;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import std.algorithm : sort;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.string : strip, toLower, toUpper, startsWith, indexOf, split, fromStringz, toStringz;

import shm_layout;
import shm_gvl;
import mech.abi.motion : formatBusAxisFullTag;
import runtime.rt_sync : RtPiMutex;
import runtime.axis_supervisor : AxisMode, sanitizeAxisConfigIdent, getSupervisedAxisMotionBindingNogc, AXIS_BLACKBOARD_SUFFIXES;
import runtime.equipment_bundles : BundleKind, sanitizeBundleIdent, CYL_BLACKBOARD_SUFFIXES, MOVER_BLACKBOARD_SUFFIXES, LOOP_BLACKBOARD_SUFFIXES;
import hal.hal_core : halClearDirtyOutputBitNogc, g_io_points, g_hal_mutex, parsePointPinIndex;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText;

// ============================================================================
// Mech-Studio 1.4.0 Declarative Control-Plane Engine:
//   1. Cause-and-Effect Safety Interlock Matrix (safety_interlocks)
//   2. Tabular State Sequence Runner (fsm_machines / fsm_states / fsm_transitions)
//   3. Zero-Mystery Plain-English Spotlight (ShmFsmSpotlight[16])
//   4. Lock-Free Black-Box Flight Recorder (ShmFlightRing -> SQLite flight_recorder)
//   5. Lock-Free 8-Channel 1 kHz MechScope Oscilloscope (ShmMechScope)
// Zero CNC/G-code bloat; 100% @nogc nothrow on the cyclic RT scan loop.
// ============================================================================

alias MECH_MAX_FSM_SPOTLIGHTS       = MECH_MAX_FSM_MACHINES;
enum size_t MAX_SAFETY_INTERLOCKS   = 128;
enum size_t MAX_FSM_MACHINES        = MECH_MAX_FSM_MACHINES; // 16
enum size_t MAX_STATES_PER_FSM      = 64;
enum size_t MAX_TRANSITIONS_PER_FSM = 128;
enum size_t MAX_ENTRY_ACTIONS       = 8;
enum size_t MAX_PENDING_PULSES      = 32;

// CMP_OP_EQ (0) .. CMP_OP_FAULT (7) are imported from mech.abi.shm via shm_layout
enum ubyte CMP_OP_ALWAYS = 8;             // unconditional once dwell_min_ms met

enum ubyte ACT_OP_NONE          = 0;
enum ubyte ACT_OP_SET           = 1;
enum ubyte ACT_OP_PULSE         = 2;
enum ubyte ACT_OP_AXIS_HOME     = 3;
enum ubyte ACT_OP_AXIS_MOVE_ABS = 4;
enum ubyte ACT_OP_AXIS_MOVE_REL = 5;
enum ubyte ACT_OP_AXIS_STOP     = 6;
enum ubyte ACT_OP_PID_ENABLE    = 7;

enum ubyte EFFECT_KIND_SLOT         = 0;
enum ubyte EFFECT_KIND_AXIS_ENABLE  = 1;
enum ubyte EFFECT_KIND_AXIS_MOTION  = 2;
enum ubyte EFFECT_KIND_BUNDLE_CYL   = 3;
enum ubyte EFFECT_KIND_BUNDLE_MOVER = 4;
enum ubyte EFFECT_KIND_BUNDLE_LOOP  = 5;

struct RtInterlockRow {
    long     id          = 0;
    bool     enabled     = true;
    char[48] name        = 0;
    size_t   nameLen     = 0;
    char[80] causeTag    = 0;
    size_t   causeTagLen = 0;
    ubyte    causeOp     = CMP_OP_EQ;
    double   causeVal    = 1.0;
    char[80] effectTag   = 0;
    size_t   effectTagLen = 0;
    ubyte    effectKind  = EFFECT_KIND_SLOT;
    char[48] effectAxis  = 0;
    size_t   effectAxisLen = 0;
    double   safeVal     = 0.0;
    bool     latchOnTrip = false;
    char[96] message     = 0;
    size_t   msgLen      = 0;
    int      sortOrder   = 0;

    // Resolved ShmVarSlot indices (updated when schema_gen changes)
    int causeSlot       = -1;
    int effectSlot      = -1;
    int axisEnableSlot  = -1;
    int axisModeSlot    = -1;
    int axisTgtVelSlot  = -1;
    int axisActualSlot  = -1;
    int axisTgtPosSlot  = -1;
    int doHeaderPinIdx  = -1;
    int aoHeaderPinIdx  = -1;
    int motEnableSlot   = -1;
    int motJogFwdSlot   = -1;
    int motJogRevSlot   = -1;
    int motMoveAbsSlot  = -1;
    int motModeSlot     = -1;

    // Runtime trip state
    bool currentlyTripped = false;
    bool latched          = false;
    double lastCauseActual = 0.0;
}

struct RtEntryAction {
    ubyte    op          = ACT_OP_NONE;
    char[80] targetTag   = 0;
    size_t   targetLen   = 0;
    char[48] axisName    = 0;
    size_t   axisNameLen = 0;
    bool     valIsTag    = false;
    double   constVal    = 0.0;
    char[80] srcTag      = 0;
    size_t   srcTagLen   = 0;
    uint     pulseMs     = 100;

    // Resolved slots
    int targetSlot     = -1;
    int srcSlot        = -1;
    int axisEnableSlot = -1;
    int axisModeSlot   = -1;
    int axisTgtPosSlot = -1;
    int axisNudgeSlot  = -1;
    int axisTgtVelSlot = -1;
}

struct RtFsmState {
    char[32] stateName         = 0;
    size_t   stateNameLen      = 0;
    int      stateId           = 0;
    bool     isFaultState      = false;
    uint     dwellMinMs        = 0;
    uint     timeoutMs         = 5000;
    int      timeoutStateIdx   = -1;
    char[32] timeoutStateName  = 0;
    size_t   timeoutStateLen   = 0;
    char[96] timeoutMsg        = 0;
    size_t   timeoutMsgLen     = 0;
    uint     actionCount       = 0;
    RtEntryAction[MAX_ENTRY_ACTIONS] actions;
}

struct RtFsmTransition {
    long     id          = 0;
    int      fromIdx     = -1;
    int      toIdx       = -1;
    int      priority    = 10;
    ubyte    condOp      = CMP_OP_EQ;
    double   condVal     = 1.0;
    char[80] condTag     = 0;
    size_t   condTagLen  = 0;
    bool     hasCond2    = false;
    ubyte    cond2Op     = CMP_OP_EQ;
    double   cond2Val    = 1.0;
    char[80] cond2Tag    = 0;
    size_t   cond2TagLen = 0;
    char[64] note        = 0;
    size_t   noteLen     = 0;

    int condSlot  = -1;
    int cond2Slot = -1;
}

struct PendingPulse {
    bool   active    = false;
    int    slotIdx   = -1;
    ulong  expireNs  = 0;
}

struct RtFsmMachine {
    bool     used         = false;
    bool     enabled      = true;
    char[32] name         = 0;
    size_t   nameLen      = 0;
    char[32] taskName     = 0;
    size_t   taskNameLen  = 0;
    int      initialIdx   = 0;
    int      faultIdx     = -1;
    char[80] resetTag     = 0;
    size_t   resetTagLen  = 0;
    char[80] startTag     = 0;
    size_t   startTagLen  = 0;
    char[80] stopTag      = 0;
    size_t   stopTagLen   = 0;
    char[96] description  = 0;
    size_t   descLen      = 0;

    int resetSlot = -1;
    int startSlot = -1;
    int stopSlot  = -1;

    uint stateCount = 0;
    RtFsmState[MAX_STATES_PER_FSM] states;

    uint transCount = 0;
    RtFsmTransition[MAX_TRANSITIONS_PER_FSM] transitions;

    // Runtime execution state
    bool  initialized            = false;
    int   activeIdx              = 0;
    ulong stateEnteredNs         = 0;
    bool  prevResetVal           = false;
    bool  prevStartVal           = false;
    bool  prevStopVal            = false;
    bool  latchedTimeoutFault    = false;
    bool  idleArmedForLevelTrans = true;
    uint  faultCode              = 0;
    char[128] lastBanner         = 0;

    shared uint cmdStartReq = 0;
    shared uint cmdStopReq  = 0;
    shared uint cmdResetReq = 0;

    PendingPulse[MAX_PENDING_PULSES] pulses;
}

struct ScopeRuntimeTracker {
    uint   boundCfgGen   = uint.max;
    uint   decimCounter  = 0;
    uint   prefillCount  = 0;
    uint   postRemaining = 0;
    float  prevTrigVal   = 0.0f;
    bool   hasPrevTrig   = false;
    bool   prevFaultStat = false;
    shared uint forceTrigReq = 0;

    // Double-buffered last triggered capture for NORMAL mode
    bool     hasNormalCapture = false;
    uint     normWriteIdx     = 0;
    uint     normTrigIdx      = 0;
    ulong    normSampleCount  = 0;
    ulong    normTrigTsNs     = 0;
    uint     normPrePct       = 50;
    uint     normDecimate     = 1;
    int[MECH_SCOPE_CHANNELS] normSlotIndices = -1;
    float[MECH_SCOPE_SAMPLES][MECH_SCOPE_CHANNELS] normSamples;
}

struct AxisInterlockClampSnap {
    bool     used        = false;
    char[48] axisName    = 0;
    size_t   axisLen     = 0;
    bool     blockEnable = false;
    bool     blockMotion = false;
}

struct BundleInterlockClampSnap {
    bool     used       = false;
    ubyte    effectKind = 0;
    char[48] bundleName = 0;
    size_t   bundleLen  = 0;
}

private __gshared RtPiMutex g_cp_lock;
private __gshared RtPiMutex g_scope_lock;
private __gshared RtInterlockRow[MAX_SAFETY_INTERLOCKS] g_rt_interlocks;
private __gshared uint g_rt_interlock_count = 0;
private __gshared RtFsmMachine[MAX_FSM_MACHINES] g_rt_machines;
private __gshared uint g_rt_machine_count = 0;
private __gshared uint g_cp_resolved_schema_gen = uint.max;
private __gshared uint g_scope_resolved_schema_gen = uint.max;
private __gshared bool g_any_interlock_tripped_live = false;
private __gshared bool g_any_fsm_fault_live = false;
private __gshared uint g_flushed_flight_seq = 0;
shared ulong g_flight_sql_error_count = 0;
private __gshared ScopeRuntimeTracker g_scope_rt;
private __gshared string[MECH_SCOPE_CHANNELS] g_scope_chan_tags;
private __gshared char[80][MECH_SCOPE_CHANNELS] g_scope_chan_tag_bufs;
private __gshared size_t[MECH_SCOPE_CHANNELS] g_scope_chan_tag_lens;
private shared uint g_axis_il_snap_seq = 0;
private __gshared AxisInterlockClampSnap[MAX_SAFETY_INTERLOCKS] g_axis_il_snaps;
private __gshared uint g_axis_il_snap_count = 0;
private shared uint g_bundle_il_snap_seq = 0;
private __gshared BundleInterlockClampSnap[MAX_SAFETY_INTERLOCKS] g_bundle_il_snaps;
private __gshared uint g_bundle_il_snap_count = 0;

void onControlPlaneShmCompacted() nothrow {
    g_cp_resolved_schema_gen    = uint.max;
    g_scope_resolved_schema_gen = uint.max;
    g_flushed_flight_seq        = 0;
}

bool isEquipmentBundleInterlockTrippedNogc(
    BundleKind kind,
    const(char)[] bundleName
) nothrow @nogc {
    if (bundleName.length == 0) return false;
    ubyte wantKind = (kind == BundleKind.Cylinder) ? EFFECT_KIND_BUNDLE_CYL
        : ((kind == BundleKind.PrimeMover) ? EFFECT_KIND_BUNDLE_MOVER : EFFECT_KIND_BUNDLE_LOOP);
    for (int retry = 0; retry < 8; ++retry) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_bundle_il_snap_seq);
        if ((s1 & 1U) != 0U) continue;
        bool hit = false;
        uint cnt = g_bundle_il_snap_count;
        if (cnt > MAX_SAFETY_INTERLOCKS) cnt = cast(uint)MAX_SAFETY_INTERLOCKS;
        for (uint i = 0; i < cnt; ++i) {
            if (!g_bundle_il_snaps[i].used || g_bundle_il_snaps[i].effectKind != wantKind) continue;
            const(char)[] nm = g_bundle_il_snaps[i].bundleName[0 .. g_bundle_il_snaps[i].bundleLen];
            if (shmAsciiEqualsCI(nm, bundleName)) {
                hit = true;
                break;
            }
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_bundle_il_snap_seq);
        if (s1 == s2) return hit;
    }
    return false;
}

bool isSupervisedAxisInterlockTrippedNogc(
    const(char)[] axisName,
    out bool blockEnable,
    out bool blockMotion
) nothrow @nogc {
    blockEnable = false;
    blockMotion = false;
    if (axisName.length == 0) return false;
    for (int retry = 0; retry < 8; ++retry) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_axis_il_snap_seq);
        if ((s1 & 1U) != 0U) continue;
        bool bEn = false;
        bool bMo = false;
        uint cnt = g_axis_il_snap_count;
        if (cnt > MAX_SAFETY_INTERLOCKS) cnt = cast(uint)MAX_SAFETY_INTERLOCKS;
        for (uint i = 0; i < cnt; ++i) {
            if (!g_axis_il_snaps[i].used) continue;
            const(char)[] nm = g_axis_il_snaps[i].axisName[0 .. g_axis_il_snaps[i].axisLen];
            if (shmAsciiEqualsCI(nm, axisName)) {
                if (g_axis_il_snaps[i].blockEnable) bEn = true;
                if (g_axis_il_snaps[i].blockMotion) bMo = true;
            }
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_axis_il_snap_seq);
        if (s1 == s2) {
            blockEnable = bEn;
            blockMotion = bMo;
            return bEn || bMo;
        }
    }
    return false;
}

private void rebuildAxisInterlockSnapsLocked() nothrow @nogc {
    uint s0 = atomicLoad!(MemoryOrder.acq)(g_axis_il_snap_seq) & ~1U;
    atomicStore!(MemoryOrder.rel)(g_axis_il_snap_seq, s0 + 1U);
    uint b0 = atomicLoad!(MemoryOrder.acq)(g_bundle_il_snap_seq) & ~1U;
    atomicStore!(MemoryOrder.rel)(g_bundle_il_snap_seq, b0 + 1U);
    atomicFence!(MemoryOrder.acq)();
    uint axSnapCnt = 0;
    uint bnSnapCnt = 0;
    uint count = g_rt_interlock_count;
    if (count > MAX_SAFETY_INTERLOCKS) count = cast(uint)MAX_SAFETY_INTERLOCKS;
    for (uint i = 0; i < count; ++i) {
        const(RtInterlockRow)* r = &g_rt_interlocks[i];
        if (!r.enabled || !(r.currentlyTripped || r.latched) || r.effectAxisLen == 0) continue;
        if (r.effectKind == EFFECT_KIND_AXIS_ENABLE && axSnapCnt < MAX_SAFETY_INTERLOCKS) {
            AxisInterlockClampSnap s;
            s.used        = true;
            s.axisName    = r.effectAxis;
            s.axisLen     = r.effectAxisLen;
            s.blockEnable = (fabs(r.safeVal) <= 0.5);
            s.blockMotion = true;
            g_axis_il_snaps[axSnapCnt++] = s;
        } else if (r.effectKind == EFFECT_KIND_AXIS_MOTION && axSnapCnt < MAX_SAFETY_INTERLOCKS) {
            AxisInterlockClampSnap s;
            s.used        = true;
            s.axisName    = r.effectAxis;
            s.axisLen     = r.effectAxisLen;
            s.blockEnable = false;
            s.blockMotion = true;
            g_axis_il_snaps[axSnapCnt++] = s;
        } else if (r.effectKind >= EFFECT_KIND_BUNDLE_CYL && r.effectKind <= EFFECT_KIND_BUNDLE_LOOP &&
                   fabs(r.safeVal) <= 0.5 && bnSnapCnt < MAX_SAFETY_INTERLOCKS) {
            BundleInterlockClampSnap bs;
            bs.used       = true;
            bs.effectKind = r.effectKind;
            bs.bundleName = r.effectAxis;
            bs.bundleLen  = r.effectAxisLen;
            g_bundle_il_snaps[bnSnapCnt++] = bs;
        }
    }
    g_axis_il_snap_count   = axSnapCnt;
    g_bundle_il_snap_count = bnSnapCnt;
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(g_axis_il_snap_seq,   s0 + 2U);
    atomicStore!(MemoryOrder.rel)(g_bundle_il_snap_seq, b0 + 2U);
}

// ============================================================================
// Pure @nogc nothrow String & Comparison Helpers
// ============================================================================

pragma(inline, true)
private bool cpIsFinite(double x) pure nothrow @nogc @trusted {
    ulong bits = *cast(const(ulong)*)&x;
    return (bits & 0x7FF0_0000_0000_0000UL) != 0x7FF0_0000_0000_0000UL;
}

pragma(inline, true)
private long cpSafeLong(double v) pure nothrow @nogc @safe {
    if (!cpIsFinite(v)) return 0L;
    if (v >= 4.5e18) return 4_500_000_000_000_000_000L;
    if (v <= -4.5e18) return -4_500_000_000_000_000L;
    return cast(long)v;
}

private size_t copyBufStr(size_t N)(ref char[N] dst, const(char)[] src) pure nothrow @nogc {
    memset(dst.ptr, 0, N);
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    for (size_t i = 0; i < n; ++i) dst[i] = src[i];
    dst[n] = 0;
    return n;
}

ubyte parseCompareOpCode(string raw) pure nothrow @safe {
    string s;
    foreach (char c; raw) {
        if (c != ' ' && c != '\t' && c != '\r' && c != '\n') {
            s ~= (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
        }
    }
    if (s == "==" || s == "=" || s == "EQ") return CMP_OP_EQ;
    if (s == "!=" || s == "<>" || s == "NE") return CMP_OP_NE;
    if (s == "<"  || s == "LT") return CMP_OP_LT;
    if (s == "<=" || s == "LE") return CMP_OP_LE;
    if (s == ">"  || s == "GT") return CMP_OP_GT;
    if (s == ">=" || s == "GE") return CMP_OP_GE;
    if (s == "STALE") return CMP_OP_STALE;
    if (s == "FAULT") return CMP_OP_FAULT;
    if (s == "ALWAYS" || s == "TRUE" || s.length == 0) return CMP_OP_ALWAYS;
    return CMP_OP_EQ;
}

const(char)[] compareOpSymbolNogc(ubyte op) pure nothrow @nogc @safe {
    switch (op) {
        case CMP_OP_EQ:     return "==";
        case CMP_OP_NE:     return "!=";
        case CMP_OP_LT:     return "<";
        case CMP_OP_LE:     return "<=";
        case CMP_OP_GT:     return ">";
        case CMP_OP_GE:     return ">=";
        case CMP_OP_STALE:  return "STALE";
        case CMP_OP_FAULT:  return "FAULT";
        case CMP_OP_ALWAYS: return "ALWAYS";
        default:            return "==";
    }
}

bool isValidCompareOpStr(string raw, bool allowAlways = false) pure nothrow @safe {
    string u;
    foreach (char c; raw) {
        if (c != ' ' && c != '\t') u ~= (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    if (allowAlways && (u.length == 0 || u == "ALWAYS" || u == "TRUE")) return true;
    return u == "==" || u == "!=" || u == "<" || u == "<=" || u == ">" || u == ">=" || u == "STALE" || u == "FAULT";
}

ubyte parseActionOpCode(string raw) pure nothrow @safe {
    string u;
    foreach (char c; raw) {
        if (c != ' ' && c != '\t') u ~= (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    if (u == "SET")           return ACT_OP_SET;
    if (u == "PULSE")         return ACT_OP_PULSE;
    if (u == "AXIS_HOME")     return ACT_OP_AXIS_HOME;
    if (u == "AXIS_MOVE_ABS") return ACT_OP_AXIS_MOVE_ABS;
    if (u == "AXIS_MOVE_REL") return ACT_OP_AXIS_MOVE_REL;
    if (u == "AXIS_STOP")     return ACT_OP_AXIS_STOP;
    if (u == "PID_ENABLE")    return ACT_OP_PID_ENABLE;
    return ACT_OP_NONE;
}

private double cpReadSlotNum(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    const(ShmVarSlot)* slot = &shm.globals[idx];
    if (slot.var_type == GVL_TYPE_BOOL) return shmReadSlotBool(slot) != 0 ? 1.0 : 0.0;
    if (slot.var_type == GVL_TYPE_INT)  return cast(double)shmReadSlotInt(slot);
    double v = shmReadSlotFloat(slot);
    return cpIsFinite(v) ? v : 0.0;
}

private void cpWriteSlotNum(MechShmLayout* shm, int idx, double val, ulong nowNs, bool bypassForce = false) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (!bypassForce && atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    if (!cpIsFinite(val)) val = 0.0;

    if (slot.var_type == GVL_TYPE_BOOL) {
        bool b = fabs(val) > 0.5;
        int iv = b ? 1 : 0;
        if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && shmReadSlotBool(slot) == iv) return;
        shmBeginSlotWrite(slot);
        slot.int_val    = iv;
        slot.num_val    = b ? 1.0 : 0.0;
        shmCopyFixedStr(slot.str_val, b ? "true" : "false");
        slot.quality    = GVL_QUALITY_GOOD;
        slot.updated_ns = nowNs;
        slot.dirty      = 1;
        shmEndSlotWrite(slot);
    } else if (slot.var_type == GVL_TYPE_INT) {
        long iv = cpSafeLong(val);
        if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && shmReadSlotInt(slot) == iv) return;
        char[48] tmp = 0;
        int n = snprintf(tmp.ptr, tmp.length, "%lld", cast(long)iv);
        shmBeginSlotWrite(slot);
        slot.int_val    = iv;
        slot.num_val    = cast(double)iv;
        if (n > 0) shmCopyFixedStr(slot.str_val, tmp[0 .. cast(size_t)n]);
        slot.quality    = GVL_QUALITY_GOOD;
        slot.updated_ns = nowNs;
        slot.dirty      = 1;
        shmEndSlotWrite(slot);
    } else {
        double cur = shmReadSlotFloat(slot);
        if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && fabs(cur - val) <= 1e-12) return;
        char[48] tmp = 0;
        int n = snprintf(tmp.ptr, tmp.length, "%.15g", val);
        shmBeginSlotWrite(slot);
        slot.num_val    = val;
        slot.int_val    = cpSafeLong(val);
        if (n > 0) shmCopyFixedStr(slot.str_val, tmp[0 .. cast(size_t)n]);
        slot.quality    = GVL_QUALITY_GOOD;
        slot.updated_ns = nowNs;
        slot.dirty      = 1;
        shmEndSlotWrite(slot);
    }
}

private bool evalConditionNogc(
    MechShmLayout* shm,
    int slotIdx,
    ubyte op,
    double targetVal,
    ulong nowNs,
    out double actualOut
) nothrow @nogc {
    actualOut = 0.0;
    if (op == CMP_OP_ALWAYS) return true;
    if (shm is null || slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) {
        return (op == CMP_OP_STALE);
    }
    const(ShmVarSlot)* slot = &shm.globals[slotIdx];
    actualOut = cpReadSlotNum(shm, slotIdx);
    ubyte qual = slot.quality;

    switch (op) {
        case CMP_OP_EQ:
            return fabs(actualOut - targetVal) <= 1e-6;
        case CMP_OP_NE:
            return fabs(actualOut - targetVal) > 1e-6;
        case CMP_OP_LT:
            return actualOut < targetVal;
        case CMP_OP_LE:
            return actualOut <= targetVal + 1e-9;
        case CMP_OP_GT:
            return actualOut > targetVal;
        case CMP_OP_GE:
            return actualOut >= targetVal - 1e-9;
        case CMP_OP_STALE: {
            if (qual == GVL_QUALITY_STALE) return true;
            if (targetVal > 0.0 && slot.updated_ns > 0 && nowNs > slot.updated_ns) {
                ulong maxAgeNs = cast(ulong)(targetVal * 1_000_000.0);
                if (maxAgeNs > 0 && (nowNs - slot.updated_ns) > maxAgeNs) return true;
            }
            return false;
        }
        case CMP_OP_FAULT:
            return (qual == GVL_QUALITY_FAULT) || (fabs(actualOut) > 0.5);
        default:
            return false;
    }
}

/// Fail-closed interlock cause evaluation: unresolved slot (< 0) or GVL_QUALITY_STALE / GVL_QUALITY_FAULT
/// ALWAYS returns true (TRIPPED / FAIL-SAFE) per IEC 60204-1!
private bool evalInterlockCauseNogc(
    MechShmLayout* shm,
    int slotIdx,
    ubyte op,
    double targetVal,
    ulong nowNs,
    out double actualOut
) nothrow @nogc {
    actualOut = 0.0;
    if (shm is null || slotIdx < 0 || slotIdx >= cast(int)MECH_MAX_GLOBALS) {
        return true; // FAIL-CLOSED on missing/unresolved tag!
    }
    const(ShmVarSlot)* slot = &shm.globals[slotIdx];
    actualOut = cpReadSlotNum(shm, slotIdx);
    ubyte qual = slot.quality;
    if (qual == GVL_QUALITY_STALE || qual == GVL_QUALITY_FAULT) {
        return true; // FAIL-CLOSED on stale or faulted sensor tag!
    }
    return evalConditionNogc(shm, slotIdx, op, targetVal, nowNs, actualOut);
}

private int findAxisSubSlotNogc(MechShmLayout* shm, const(char)[] axisName, const(char)[] sfx) nothrow @nogc {
    if (shm is null || axisName.length == 0) return -1;
    char[80] buf = 0;
    enum string kPfx = "AXIS.";
    size_t p = 0;
    foreach (c; kPfx) buf[p++] = c;
    foreach (c; axisName) {
        if (p + 2 >= buf.length) break;
        buf[p++] = c;
    }
    buf[p++] = '.';
    foreach (c; sfx) {
        if (p + 1 >= buf.length) break;
        buf[p++] = c;
    }
    return shmFindSlotBySlice(shm, buf[0 .. p], false);
}

private void refreshControlPlaneSlotsLocked(MechShmLayout* shm) nothrow @nogc {
    if (shm is null) return;
    uint curGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (g_cp_resolved_schema_gen == curGen) return;

    for (uint i = 0; i < g_rt_interlock_count; ++i) {
        auto r = &g_rt_interlocks[i];
        r.causeSlot  = r.causeTagLen  > 0 ? shmFindSlotBySlice(shm, r.causeTag[0 .. r.causeTagLen], true)   : -1;
        r.effectSlot = r.effectTagLen > 0 ? shmFindSlotBySlice(shm, r.effectTag[0 .. r.effectTagLen], true) : -1;
        if (r.effectAxisLen > 0 && (r.effectKind == EFFECT_KIND_AXIS_ENABLE || r.effectKind == EFFECT_KIND_AXIS_MOTION)) {
            const(char)[] axNm = r.effectAxis[0 .. r.effectAxisLen];
            r.axisEnableSlot = findAxisSubSlotNogc(shm, axNm, "Enable");
            r.axisModeSlot   = findAxisSubSlotNogc(shm, axNm, "Mode");
            r.axisTgtVelSlot = findAxisSubSlotNogc(shm, axNm, "TargetVel");
            r.axisActualSlot = findAxisSubSlotNogc(shm, axNm, "ActualPos");
            r.axisTgtPosSlot = findAxisSubSlotNogc(shm, axNm, "TargetPos");

            char[16] bBuf = 0;
            size_t bLen = 0;
            int mIdx = -1;
            if (getSupervisedAxisMotionBindingNogc(axNm, bBuf, bLen, mIdx) && mIdx >= 0 && mIdx <= 99) {
                const(char)[] busSlice = bLen > 0 ? bBuf[0 .. bLen] : "ECAT";
                char[64] tBuf = 0;
                size_t tn;
                tn = formatBusAxisFullTag(tBuf, busSlice, cast(uint)mIdx, "Enable");
                r.motEnableSlot  = tn > 0 ? shmFindSlotBySlice(shm, tBuf[0 .. tn], false) : -1;
                tn = formatBusAxisFullTag(tBuf, busSlice, cast(uint)mIdx, "JogFwd");
                r.motJogFwdSlot  = tn > 0 ? shmFindSlotBySlice(shm, tBuf[0 .. tn], false) : -1;
                tn = formatBusAxisFullTag(tBuf, busSlice, cast(uint)mIdx, "JogRev");
                r.motJogRevSlot  = tn > 0 ? shmFindSlotBySlice(shm, tBuf[0 .. tn], false) : -1;
                tn = formatBusAxisFullTag(tBuf, busSlice, cast(uint)mIdx, "MoveAbs");
                r.motMoveAbsSlot = tn > 0 ? shmFindSlotBySlice(shm, tBuf[0 .. tn], false) : -1;
                tn = formatBusAxisFullTag(tBuf, busSlice, cast(uint)mIdx, "Mode");
                r.motModeSlot    = tn > 0 ? shmFindSlotBySlice(shm, tBuf[0 .. tn], false) : -1;
            } else {
                r.motEnableSlot = r.motJogFwdSlot = r.motJogRevSlot = r.motMoveAbsSlot = r.motModeSlot = -1;
            }
        }
    }

    for (uint m = 0; m < g_rt_machine_count; ++m) {
        auto mc = &g_rt_machines[m];
        if (!mc.used) continue;
        mc.resetSlot = mc.resetTagLen > 0 ? shmFindSlotBySlice(shm, mc.resetTag[0 .. mc.resetTagLen], true) : -1;
        mc.startSlot = mc.startTagLen > 0 ? shmFindSlotBySlice(shm, mc.startTag[0 .. mc.startTagLen], true) : -1;
        mc.stopSlot  = mc.stopTagLen  > 0 ? shmFindSlotBySlice(shm, mc.stopTag[0 .. mc.stopTagLen], true)   : -1;

        for (uint s = 0; s < mc.stateCount; ++s) {
            auto st = &mc.states[s];
            for (uint a = 0; a < st.actionCount; ++a) {
                auto act = &st.actions[a];
                act.targetSlot = act.targetLen > 0 ? shmFindSlotBySlice(shm, act.targetTag[0 .. act.targetLen], true) : -1;
                act.srcSlot    = (act.valIsTag && act.srcTagLen > 0) ? shmFindSlotBySlice(shm, act.srcTag[0 .. act.srcTagLen], true) : -1;
                if (act.axisNameLen > 0) {
                    const(char)[] axNm = act.axisName[0 .. act.axisNameLen];
                    act.axisEnableSlot = findAxisSubSlotNogc(shm, axNm, "Enable");
                    act.axisModeSlot   = findAxisSubSlotNogc(shm, axNm, "Mode");
                    act.axisTgtPosSlot = findAxisSubSlotNogc(shm, axNm, "TargetPos");
                    act.axisNudgeSlot  = findAxisSubSlotNogc(shm, axNm, "NudgeDelta");
                    act.axisTgtVelSlot = findAxisSubSlotNogc(shm, axNm, "TargetVel");
                }
            }
        }

        for (uint t = 0; t < mc.transCount; ++t) {
            auto tr = &mc.transitions[t];
            tr.condSlot  = tr.condTagLen  > 0 ? shmFindSlotBySlice(shm, tr.condTag[0 .. tr.condTagLen], true)   : -1;
            tr.cond2Slot = tr.cond2TagLen > 0 ? shmFindSlotBySlice(shm, tr.cond2Tag[0 .. tr.cond2TagLen], true) : -1;
        }
    }

    g_cp_resolved_schema_gen = curGen;
}

private void registerPulseNogc(ref RtFsmMachine mc, int slotIdx, ulong expireNs) nothrow @nogc {
    if (slotIdx < 0) return;
    for (size_t i = 0; i < MAX_PENDING_PULSES; ++i) {
        if (!mc.pulses[i].active || mc.pulses[i].slotIdx == slotIdx) {
            mc.pulses[i].active   = true;
            mc.pulses[i].slotIdx  = slotIdx;
            mc.pulses[i].expireNs = expireNs;
            return;
        }
    }
}

private void servicePendingPulsesNogc(MechShmLayout* shm, ref RtFsmMachine mc, ulong nowNs) nothrow @nogc {
    for (size_t i = 0; i < MAX_PENDING_PULSES; ++i) {
        if (mc.pulses[i].active && nowNs >= mc.pulses[i].expireNs) {
            cpWriteSlotNum(shm, mc.pulses[i].slotIdx, 0.0, nowNs);
            mc.pulses[i].active = false;
        }
    }
}

private void executeStateEntryActionsNogc(MechShmLayout* shm, ref RtFsmMachine mc, const ref RtFsmState st, ulong nowNs) nothrow @nogc {
    for (uint a = 0; a < st.actionCount; ++a) {
        const(RtEntryAction)* act = &st.actions[a];
        double val = act.valIsTag ? cpReadSlotNum(shm, act.srcSlot) : act.constVal;
        switch (act.op) {
            case ACT_OP_SET:
            case ACT_OP_PID_ENABLE:
                cpWriteSlotNum(shm, act.targetSlot, val, nowNs);
                break;
            case ACT_OP_PULSE: {
                double pVal = (fabs(val) > 1e-9) ? val : 1.0;
                cpWriteSlotNum(shm, act.targetSlot, pVal, nowNs);
                ulong durNs = cast(ulong)(act.pulseMs > 0 ? act.pulseMs : 100U) * 1_000_000UL;
                registerPulseNogc(mc, act.targetSlot, nowNs + durNs);
                break;
            }
            case ACT_OP_AXIS_HOME: {
                import runtime.rt_sync : beginShmAxisCommandTx, commitShmAxisCommandTx;
                uint txOdd = beginShmAxisCommandTx(shm, act.axisModeSlot);
                scope(exit) commitShmAxisCommandTx(shm, act.axisModeSlot, txOdd);
                cpWriteSlotNum(shm, act.axisModeSlot, cast(double)AxisMode.HomeSearch, nowNs);
                cpWriteSlotNum(shm, act.axisEnableSlot, 1.0, nowNs);
                break;
            }
            case ACT_OP_AXIS_MOVE_ABS: {
                import runtime.rt_sync : beginShmAxisCommandTx, commitShmAxisCommandTx;
                uint txOdd = beginShmAxisCommandTx(shm, act.axisModeSlot);
                scope(exit) commitShmAxisCommandTx(shm, act.axisModeSlot, txOdd);
                cpWriteSlotNum(shm, act.axisTgtPosSlot, val, nowNs);
                cpWriteSlotNum(shm, act.axisModeSlot, cast(double)AxisMode.PositionChase, nowNs);
                cpWriteSlotNum(shm, act.axisEnableSlot, 1.0, nowNs);
                break;
            }
            case ACT_OP_AXIS_MOVE_REL: {
                import runtime.rt_sync : beginShmAxisCommandTx, commitShmAxisCommandTx;
                uint txOdd = beginShmAxisCommandTx(shm, act.axisModeSlot);
                scope(exit) commitShmAxisCommandTx(shm, act.axisModeSlot, txOdd);
                cpWriteSlotNum(shm, act.axisNudgeSlot, val, nowNs);
                cpWriteSlotNum(shm, act.axisModeSlot, cast(double)AxisMode.PositionChase, nowNs);
                cpWriteSlotNum(shm, act.axisEnableSlot, 1.0, nowNs);
                break;
            }
            case ACT_OP_AXIS_STOP: {
                import runtime.rt_sync : beginShmAxisCommandTx, commitShmAxisCommandTx;
                uint txOdd = beginShmAxisCommandTx(shm, act.axisModeSlot);
                scope(exit) commitShmAxisCommandTx(shm, act.axisModeSlot, txOdd);
                cpWriteSlotNum(shm, act.axisTgtVelSlot, 0.0, nowNs);
                cpWriteSlotNum(shm, act.axisModeSlot, cast(double)AxisMode.Disabled, nowNs);
                if (fabs(val + 1.0) <= 1e-6) {
                    cpWriteSlotNum(shm, act.axisEnableSlot, 0.0, nowNs);
                }
                break;
            }
            default:
                break;
        }
    }
}

private void transitionMachineToStateNogc(
    MechShmLayout* shm,
    ushort mIdx,
    ref RtFsmMachine mc,
    int nextIdx,
    ushort eventKind,
    int trigSlotIdx,
    uint faultCode,
    double trigVal,
    const(char)[] labelSlice,
    ulong nowNs
) nothrow @nogc {
    if (nextIdx < 0 || cast(uint)nextIdx >= mc.stateCount) return;
    int prevStateId = (mc.activeIdx >= 0 && cast(uint)mc.activeIdx < mc.stateCount)
        ? mc.states[mc.activeIdx].stateId
        : 0;
    int nextStateId = mc.states[nextIdx].stateId;

    mc.activeIdx      = nextIdx;
    mc.stateEnteredNs = nowNs;
    mc.faultCode      = faultCode;

    executeStateEntryActionsNogc(shm, mc, mc.states[nextIdx], nowNs);

    const(char)[] lbl = labelSlice.length > 0
        ? labelSlice
        : mc.states[nextIdx].stateName[0 .. mc.states[nextIdx].stateNameLen];
    shmPushFlightEvent(&shm.flight_ring, nowNs, mIdx, eventKind, prevStateId, nextStateId, trigSlotIdx, faultCode, trigVal, lbl);
}

private void publishSpotlightFieldsNogc(
    ShmFsmSpotlight* dst,
    uint active,
    const(char)[] machineName,
    const(char)[] stateName,
    int stateId,
    uint mode,
    uint dwellMs,
    uint timeoutMs,
    int blockerSlotIdx,
    ubyte compareOp,
    double expectedVal,
    double actualVal,
    uint faultCode,
    const(char)[] bannerText
) nothrow @nogc {
    FsmSpotlightSnapshot snap;
    snap.active           = active;
    copyBufStr(snap.machine_name, machineName);
    copyBufStr(snap.state_name, stateName);
    snap.state_id         = stateId;
    snap.mode             = mode;
    snap.dwell_ms         = dwellMs;
    snap.timeout_ms       = timeoutMs;
    snap.blocker_slot_idx = blockerSlotIdx;
    snap.compare_op       = compareOp;
    snap.expected_val     = expectedVal;
    snap.actual_val       = actualVal;
    snap.fault_code       = faultCode;
    copyBufStr(snap.banner_text, bannerText);
    shmWriteFsmSpotlight(dst, snap);
}

private bool matchesTaskFilterNogc(const(char)[] machineTask, const(char)[] activeTask) nothrow @nogc {
    if (activeTask.length == 0 || machineTask.length == 0) return true;
    if (shmAsciiEqualsCI(machineTask, "*") || shmAsciiEqualsCI(machineTask, "ALL")) return true;
    return shmAsciiEqualsCI(machineTask, activeTask);
}

// ============================================================================
// Stage 2 of RT Scan: Tabular State Sequence Runner (@nogc nothrow)
// ============================================================================

void stepFsmRunner(MechShmLayout* shm, ulong nowNs, const(char)[] activeTaskName = "") nothrow @nogc {
    if (shm is null) return;

    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();

    refreshControlPlaneSlotsLocked(shm);

    bool anyFault = false;
    uint count = g_rt_machine_count;
    if (count > MAX_FSM_MACHINES) count = cast(uint)MAX_FSM_MACHINES;

    for (uint m = 0; m < count; ++m) {
        auto mc = &g_rt_machines[m];
        if (!mc.used || !mc.enabled || mc.stateCount == 0) {
            shm.fsm_spotlights[m].active = 0U;
            continue;
        }
        if (!matchesTaskFilterNogc(mc.taskName[0 .. mc.taskNameLen], activeTaskName)) {
            continue;
        }

        servicePendingPulsesNogc(shm, *mc, nowNs);

        if (!mc.initialized) {
            mc.activeIdx      = (mc.initialIdx >= 0 && cast(uint)mc.initialIdx < mc.stateCount) ? mc.initialIdx : 0;
            mc.stateEnteredNs = nowNs;
            mc.faultCode      = 0;
            mc.initialized    = true;
            executeStateEntryActionsNogc(shm, *mc, mc.states[mc.activeIdx], nowNs);
        }

        bool apiStart = atomicLoad!(MemoryOrder.acq)(mc.cmdStartReq) != 0U;
        bool apiStop  = atomicLoad!(MemoryOrder.acq)(mc.cmdStopReq)  != 0U;
        bool apiReset = atomicLoad!(MemoryOrder.acq)(mc.cmdResetReq) != 0U;
        if (apiStart) atomicStore!(MemoryOrder.rel)(mc.cmdStartReq, 0U);
        if (apiStop)  atomicStore!(MemoryOrder.rel)(mc.cmdStopReq,  0U);
        if (apiReset) atomicStore!(MemoryOrder.rel)(mc.cmdResetReq, 0U);

        bool rawReset = mc.resetSlot >= 0 ? (cpReadSlotNum(shm, mc.resetSlot) > 0.5) : false;
        bool rawStart = mc.startSlot >= 0 ? (cpReadSlotNum(shm, mc.startSlot) > 0.5) : false;
        bool rawStop  = mc.stopSlot  >= 0 ? (cpReadSlotNum(shm, mc.stopSlot)  > 0.5) : false;

        bool resetEdge = apiReset || (rawReset && !mc.prevResetVal);
        bool startEdge = apiStart || (rawStart && !mc.prevStartVal);
        bool stopHigh  = apiStop  || rawStop; // IEC 60204-1 §9.2.5.3: Stop is level-dominant!

        // IEC 60204-1 §9.2.5.4: Reset shall never initiate motion on the same scan!
        if (resetEdge) startEdge = false;

        mc.prevResetVal = rawReset;
        mc.prevStartVal = rawStart;
        mc.prevStopVal  = rawStop;

        const(RtFsmState)* curSt = &mc.states[mc.activeIdx];

        if (curSt.isFaultState || mc.latchedTimeoutFault) {
            if (resetEdge && !stopHigh) {
                mc.latchedTimeoutFault    = false;
                mc.faultCode              = 0U;
                mc.idleArmedForLevelTrans = false;
                int initIdx = (mc.initialIdx >= 0 && cast(uint)mc.initialIdx < mc.stateCount) ? mc.initialIdx : 0;
                transitionMachineToStateNogc(shm, cast(ushort)m, *mc, initIdx, FLIGHT_EVT_TRANSITION, mc.resetSlot, 0U, 1.0, "RESET->IDLE", nowNs);
                curSt = &mc.states[mc.activeIdx];
            }
        } else if (stopHigh && mc.activeIdx != mc.initialIdx) {
            mc.idleArmedForLevelTrans = false;
            int initIdx = (mc.initialIdx >= 0 && cast(uint)mc.initialIdx < mc.stateCount) ? mc.initialIdx : 0;
            transitionMachineToStateNogc(shm, cast(ushort)m, *mc, initIdx, FLIGHT_EVT_TRANSITION, mc.stopSlot, 0U, 1.0, "STOP->IDLE", nowNs);
            curSt = &mc.states[mc.activeIdx];
        }

        uint dwellMs = (nowNs > mc.stateEnteredNs) ? cast(uint)((nowNs - mc.stateEnteredNs) / 1_000_000UL) : 0U;

        int    blockerSlot  = -1;
        ubyte  blockerOp    = CMP_OP_EQ;
        double blockerExp   = 0.0;
        double blockerAct   = 0.0;
        int    blockerToIdx = -1;
        const(char)[] blockerTagSlice = "";

        if (!curSt.isFaultState && !mc.latchedTimeoutFault) {
            bool canLeaveIdle = true;
            if (stopHigh) {
                // Level-dominant Stop holds FSM in IDLE and blocks all outgoing transitions
                canLeaveIdle    = false;
                blockerSlot     = mc.stopSlot;
                blockerOp       = CMP_OP_EQ;
                blockerExp      = 0.0;
                blockerAct      = 1.0;
                blockerTagSlice = mc.stopTagLen > 0 ? mc.stopTag[0 .. mc.stopTagLen] : "STOP";
            } else if (curSt.stateId == 0) {
                if (mc.startTagLen > 0) {
                    // IEC 60204-1: Require clean 0 -> 1 rising edge on start_tag to leave IDLE!
                    if (!startEdge) {
                        canLeaveIdle    = false;
                        blockerSlot     = mc.startSlot;
                        blockerOp       = CMP_OP_EQ;
                        blockerExp      = 1.0;
                        blockerAct      = rawStart ? 1.0 : 0.0;
                        blockerTagSlice = mc.startTag[0 .. mc.startTagLen];
                    }
                } else if (!mc.idleArmedForLevelTrans && !apiStart) {
                    // Returned to IDLE via Stop or Fault-Reset without explicit start_tag:
                    // require outgoing level guard conditions from IDLE to drop false for >=1 scan before re-arming!
                    bool anyHeldGuardTrue = false;
                    for (uint t = 0; t < mc.transCount; ++t) {
                        const(RtFsmTransition)* tr = &mc.transitions[t];
                        if (tr.fromIdx != mc.activeIdx || tr.condOp == CMP_OP_ALWAYS) continue;
                        double d1 = 0.0;
                        if (evalConditionNogc(shm, tr.condSlot, tr.condOp, tr.condVal, nowNs, d1)) {
                            anyHeldGuardTrue = true;
                            blockerSlot     = tr.condSlot;
                            blockerOp       = tr.condOp;
                            blockerExp      = tr.condVal;
                            blockerAct      = d1;
                            blockerToIdx    = tr.toIdx;
                            blockerTagSlice = tr.condTag[0 .. tr.condTagLen];
                            break;
                        }
                    }
                    if (!anyHeldGuardTrue) {
                        mc.idleArmedForLevelTrans = true;
                    } else {
                        canLeaveIdle = false;
                    }
                }
            }

            bool transitioned = false;
            if (canLeaveIdle && dwellMs >= curSt.dwellMinMs) {
                for (uint t = 0; t < mc.transCount; ++t) {
                    const(RtFsmTransition)* tr = &mc.transitions[t];
                    if (tr.fromIdx != mc.activeIdx) continue;
                    // In IDLE (stateId==0) without start_tag, don't auto-loop on empty condition unless apiStart was pressed
                    if (curSt.stateId == 0 && mc.startTagLen == 0 && tr.condOp == CMP_OP_ALWAYS && !apiStart) {
                        blockerToIdx    = tr.toIdx;
                        blockerTagSlice = "START";
                        blockerOp       = CMP_OP_EQ;
                        blockerExp      = 1.0;
                        blockerAct      = 0.0;
                        continue;
                    }

                    double act1 = 0.0;
                    bool ok1 = (curSt.stateId == 0 && apiStart && mc.startSlot >= 0 && tr.condSlot == mc.startSlot)
                        ? true
                        : evalConditionNogc(shm, tr.condSlot, tr.condOp, tr.condVal, nowNs, act1);
                    if (!ok1) {
                        if (blockerTagSlice.length == 0) {
                            blockerSlot     = tr.condSlot;
                            blockerOp       = tr.condOp;
                            blockerExp      = tr.condVal;
                            blockerAct      = act1;
                            blockerToIdx    = tr.toIdx;
                            blockerTagSlice = tr.condTag[0 .. tr.condTagLen];
                        }
                        continue;
                    }
                    if (tr.hasCond2) {
                        double act2 = 0.0;
                        bool ok2 = evalConditionNogc(shm, tr.cond2Slot, tr.cond2Op, tr.cond2Val, nowNs, act2);
                        if (!ok2) {
                            if (blockerTagSlice.length == 0) {
                                blockerSlot     = tr.cond2Slot;
                                blockerOp       = tr.cond2Op;
                                blockerExp      = tr.cond2Val;
                                blockerAct      = act2;
                                blockerToIdx    = tr.toIdx;
                                blockerTagSlice = tr.cond2Tag[0 .. tr.cond2TagLen];
                            }
                            continue;
                        }
                    }

                    transitionMachineToStateNogc(
                        shm,
                        cast(ushort)m,
                        *mc,
                        tr.toIdx,
                        FLIGHT_EVT_TRANSITION,
                        tr.condSlot,
                        0U,
                        act1,
                        mc.states[tr.toIdx].stateName[0 .. mc.states[tr.toIdx].stateNameLen],
                        nowNs
                    );
                    transitioned = true;
                    break;
                }
            }

            // Mandatory timeout_ms -> timeout_fault_state enforcement on all active non-IDLE states!
            curSt = &mc.states[mc.activeIdx];
            dwellMs = (nowNs > mc.stateEnteredNs) ? cast(uint)((nowNs - mc.stateEnteredNs) / 1_000_000UL) : 0U;
            if (!transitioned && !curSt.isFaultState && !mc.latchedTimeoutFault && curSt.stateId != 0 && curSt.timeoutMs > 0 && dwellMs >= curSt.timeoutMs) {
                int fIdx = curSt.timeoutStateIdx >= 0 ? curSt.timeoutStateIdx : mc.faultIdx;
                uint fCode = cast(uint)(0xE100 + (curSt.stateId & 0xFF));
                char[128] fBanner = 0;
                const(char)[] stNm = curSt.stateName[0 .. curSt.stateNameLen];
                if (curSt.timeoutMsgLen > 0) {
                    const(char)[] uMsg = curSt.timeoutMsg[0 .. curSt.timeoutMsgLen];
                    snprintf(fBanner.ptr, fBanner.length, "FAULT [%.*s]: %.*s (%.1fs timeout)",
                        cast(int)stNm.length, stNm.ptr, cast(int)uMsg.length, uMsg.ptr, cast(double)curSt.timeoutMs / 1000.0);
                } else if (blockerTagSlice.length > 0) {
                    const(char)[] opSym = compareOpSymbolNogc(blockerOp);
                    snprintf(fBanner.ptr, fBanner.length, "FAULT [%.*s]: Timeout (%.1fs) waiting for %.*s %.*s %.4g (actual %.4g)",
                        cast(int)stNm.length, stNm.ptr,
                        cast(double)curSt.timeoutMs / 1000.0,
                        cast(int)blockerTagSlice.length, blockerTagSlice.ptr,
                        cast(int)opSym.length, opSym.ptr,
                        blockerExp, blockerAct);
                } else {
                    snprintf(fBanner.ptr, fBanner.length, "FAULT [%.*s]: State timeout after %.1fs",
                        cast(int)stNm.length, stNm.ptr, cast(double)curSt.timeoutMs / 1000.0);
                }
                copyBufStr(mc.lastBanner, shmFixedCStrSlice(fBanner));

                if (fIdx >= 0 && cast(uint)fIdx < mc.stateCount) {
                    transitionMachineToStateNogc(
                        shm, cast(ushort)m, *mc, fIdx, FLIGHT_EVT_TIMEOUT_FAULT,
                        blockerSlot, fCode, blockerAct, "TIMEOUT_FAULT", nowNs
                    );
                } else {
                    // Latch internal timeout fault so ShmFlightRing records TIMEOUT_FAULT once (never 1 kHz flood!)
                    mc.latchedTimeoutFault = true;
                    mc.faultCode = fCode;
                    shmPushFlightEvent(&shm.flight_ring, nowNs, cast(ushort)m, FLIGHT_EVT_TIMEOUT_FAULT, curSt.stateId, -1, blockerSlot, fCode, blockerAct, "TIMEOUT_FAULT");
                }
            }
        }

        // Compose live Zero-Mystery Spotlight entry
        curSt = &mc.states[mc.activeIdx];
        dwellMs = (nowNs > mc.stateEnteredNs) ? cast(uint)((nowNs - mc.stateEnteredNs) / 1_000_000UL) : 0U;
        const(char)[] mcNm = mc.name[0 .. mc.nameLen];
        const(char)[] stNm = curSt.stateName[0 .. curSt.stateNameLen];
        char[128] banner = 0;
        uint mode = FSM_MODE_IDLE;

        if (curSt.isFaultState || mc.latchedTimeoutFault || mc.faultCode != 0) {
            anyFault = true;
            mode = FSM_MODE_FAULT;
            const(char)[] saved = shmFixedCStrSlice(mc.lastBanner);
            if (saved.length > 0) {
                copyBufStr(banner, saved);
            } else {
                snprintf(banner.ptr, banner.length, "FAULT [%.*s // %.*s]: Machine fault latched — press Reset once clear",
                    cast(int)mcNm.length, mcNm.ptr, cast(int)stNm.length, stNm.ptr);
            }
        } else if (curSt.stateId == 0) {
            mode = FSM_MODE_IDLE;
            snprintf(banner.ptr, banner.length, "IDLE [%.*s]: Ready in %.*s",
                cast(int)mcNm.length, mcNm.ptr, cast(int)stNm.length, stNm.ptr);
        } else if (dwellMs >= 200U && blockerTagSlice.length > 0) {
            mode = FSM_MODE_WAITING;
            const(char)[] nextNm = (blockerToIdx >= 0 && cast(uint)blockerToIdx < mc.stateCount)
                ? mc.states[blockerToIdx].stateName[0 .. mc.states[blockerToIdx].stateNameLen]
                : "NEXT";
            const(char)[] opSym = compareOpSymbolNogc(blockerOp);
            snprintf(
                banner.ptr, banner.length,
                "WAITING [%.*s -> %.*s]: %.*s %.*s %.4g (actual %.4g) — %.1fs / %.1fs",
                cast(int)stNm.length, stNm.ptr,
                cast(int)nextNm.length, nextNm.ptr,
                cast(int)blockerTagSlice.length, blockerTagSlice.ptr,
                cast(int)opSym.length, opSym.ptr,
                blockerExp, blockerAct,
                cast(double)dwellMs / 1000.0,
                cast(double)curSt.timeoutMs / 1000.0
            );
        } else {
            mode = FSM_MODE_RUNNING;
            snprintf(
                banner.ptr, banner.length,
                "RUNNING [%.*s // %.*s]: %.1fs / %.1fs",
                cast(int)mcNm.length, mcNm.ptr,
                cast(int)stNm.length, stNm.ptr,
                cast(double)dwellMs / 1000.0,
                cast(double)curSt.timeoutMs / 1000.0
            );
        }

        publishSpotlightFieldsNogc(
            &shm.fsm_spotlights[m],
            1U,
            mcNm,
            stNm,
            curSt.stateId,
            mode,
            dwellMs,
            curSt.timeoutMs,
            blockerSlot,
            blockerOp,
            blockerExp,
            blockerAct,
            mc.faultCode,
            shmFixedCStrSlice(banner)
        );
    }

    g_any_fsm_fault_live = anyFault;
}

// ============================================================================
// Stage 3 of RT Scan: Cause-and-Effect Safety Interlocks (@nogc nothrow)
// Runs AFTER all FSM & User Logic Blocks and IMMEDIATELY BEFORE Axis/HAL Egress!
// ============================================================================

/// Force all configured FSM machines into IDLE and cancel pending pulses (used on SIM -> LIVE_HW transition).
void resetAllFsmMachinesToIdleNogc(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();
    uint count = g_rt_machine_count;
    if (count > MAX_FSM_MACHINES) count = cast(uint)MAX_FSM_MACHINES;
    for (uint m = 0; m < count; ++m) {
        auto mc = &g_rt_machines[m];
        if (!mc.used) continue;
        for (size_t p = 0; p < MAX_PENDING_PULSES; ++p) {
            if (mc.pulses[p].active && shm !is null && mc.pulses[p].slotIdx >= 0) {
                cpWriteSlotNum(shm, mc.pulses[p].slotIdx, 0.0, nowNs);
            }
            mc.pulses[p].active = false;
        }
        int initIdx = (mc.initialIdx >= 0 && cast(uint)mc.initialIdx < mc.stateCount) ? mc.initialIdx : 0;
        mc.activeIdx              = initIdx;
        mc.stateEnteredNs         = nowNs;
        mc.faultCode              = 0U;
        mc.latchedTimeoutFault    = false;
        mc.idleArmedForLevelTrans = false;
        atomicStore!(MemoryOrder.rel)(mc.cmdStartReq, 0U);
        atomicStore!(MemoryOrder.rel)(mc.cmdStopReq,  0U);
        atomicStore!(MemoryOrder.rel)(mc.cmdResetReq, 0U);
    }
    g_any_fsm_fault_live = false;
}

void stepSafetyInterlocks(MechShmLayout* shm, ulong nowNs) nothrow @nogc {
    if (shm is null) return;

    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();

    refreshControlPlaneSlotsLocked(shm);

    uint count = g_rt_interlock_count;
    if (count > MAX_SAFETY_INTERLOCKS) count = cast(uint)MAX_SAFETY_INTERLOCKS;

    bool anyTripped = false;
    int firstTrippedIdx = -1;
    uint axSnapCnt = 0;
    uint bnSnapCnt = 0;

    uint s0 = atomicLoad!(MemoryOrder.acq)(g_axis_il_snap_seq);
    atomicStore!(MemoryOrder.rel)(g_axis_il_snap_seq, s0 + 1U);
    uint b0 = atomicLoad!(MemoryOrder.acq)(g_bundle_il_snap_seq);
    atomicStore!(MemoryOrder.rel)(g_bundle_il_snap_seq, b0 + 1U);

    for (uint i = 0; i < count; ++i) {
        auto r = &g_rt_interlocks[i];
        if (!r.enabled) {
            r.currentlyTripped = false;
            continue;
        }

        double actualVal = 0.0;
        bool causeActive = evalInterlockCauseNogc(shm, r.causeSlot, r.causeOp, r.causeVal, nowNs, actualVal);
        r.lastCauseActual = actualVal;

        if (causeActive && r.latchOnTrip) {
            r.latched = true;
        }

        bool tripped = causeActive || r.latched;
        if (tripped) {
            anyTripped = true;
            if (firstTrippedIdx < 0) firstTrippedIdx = cast(int)i;

            if (!r.currentlyTripped) {
                r.currentlyTripped = true;
                atomicOp!"+="(shm.header.interlock_trip_count, 1U);
                shmPushFlightEvent(
                    &shm.flight_ring,
                    nowNs,
                    0,
                    FLIGHT_EVT_INTERLOCK_TRIP,
                    0,
                    1,
                    r.causeSlot,
                    cast(uint)(r.id > 0 ? r.id : (i + 1)),
                    actualVal,
                    r.name[0 .. r.nameLen]
                );
            }

            // Hard-clamp inhibited target to safe_val (bypasses even forced/user writes for safety!)
            if (r.effectSlot >= 0) {
                cpWriteSlotNum(shm, r.effectSlot, r.safeVal, nowNs, true);
            }
            if (r.doHeaderPinIdx >= 0 && r.doHeaderPinIdx < 64) {
                int safeDo = (fabs(r.safeVal) > 0.5) ? 1 : 0;
                shm.header.do_state[r.doHeaderPinIdx] = safeDo;
                halClearDirtyOutputBitNogc(r.doHeaderPinIdx, -1);
            }
            if (r.aoHeaderPinIdx >= 0 && r.aoHeaderPinIdx < 29) {
                double safeAo = cpIsFinite(r.safeVal) ? r.safeVal : 0.0;
                shm.header.ao_val[r.aoHeaderPinIdx] = safeAo;
                halClearDirtyOutputBitNogc(-1, r.aoHeaderPinIdx);
            }
            if (r.effectKind == EFFECT_KIND_AXIS_ENABLE) {
                cpWriteSlotNum(shm, r.axisEnableSlot, r.safeVal, nowNs, true);
                cpWriteSlotNum(shm, r.axisTgtVelSlot, 0.0, nowNs, true);
                if (fabs(r.safeVal) <= 0.5) {
                    cpWriteSlotNum(shm, r.motEnableSlot,  0.0, nowNs, true);
                    cpWriteSlotNum(shm, r.motJogFwdSlot,  0.0, nowNs, true);
                    cpWriteSlotNum(shm, r.motJogRevSlot,  0.0, nowNs, true);
                    cpWriteSlotNum(shm, r.motMoveAbsSlot, 0.0, nowNs, true);
                }
                if (r.effectAxisLen > 0 && axSnapCnt < MAX_SAFETY_INTERLOCKS) {
                    AxisInterlockClampSnap s;
                    s.used        = true;
                    s.axisName    = r.effectAxis;
                    s.axisLen     = r.effectAxisLen;
                    s.blockEnable = (fabs(r.safeVal) <= 0.5);
                    s.blockMotion = true;
                    g_axis_il_snaps[axSnapCnt++] = s;
                }
            } else if (r.effectKind == EFFECT_KIND_AXIS_MOTION) {
                cpWriteSlotNum(shm, r.axisTgtVelSlot, 0.0, nowNs, true);
                cpWriteSlotNum(shm, r.axisModeSlot, cast(double)AxisMode.Disabled, nowNs, true);
                if (r.axisActualSlot >= 0 && r.axisTgtPosSlot >= 0) {
                    double curPos = cpReadSlotNum(shm, r.axisActualSlot);
                    cpWriteSlotNum(shm, r.axisTgtPosSlot, curPos, nowNs, true);
                }
                cpWriteSlotNum(shm, r.motJogFwdSlot,  0.0, nowNs, true);
                cpWriteSlotNum(shm, r.motJogRevSlot,  0.0, nowNs, true);
                cpWriteSlotNum(shm, r.motMoveAbsSlot, 0.0, nowNs, true);
                if (r.effectAxisLen > 0 && axSnapCnt < MAX_SAFETY_INTERLOCKS) {
                    AxisInterlockClampSnap s;
                    s.used        = true;
                    s.axisName    = r.effectAxis;
                    s.axisLen     = r.effectAxisLen;
                    s.blockEnable = false;
                    s.blockMotion = true;
                    g_axis_il_snaps[axSnapCnt++] = s;
                }
            } else if (r.effectKind >= EFFECT_KIND_BUNDLE_CYL && r.effectKind <= EFFECT_KIND_BUNDLE_LOOP) {
                if (r.effectAxisLen > 0 && fabs(r.safeVal) <= 0.5 && bnSnapCnt < MAX_SAFETY_INTERLOCKS) {
                    BundleInterlockClampSnap bs;
                    bs.used       = true;
                    bs.effectKind = r.effectKind;
                    bs.bundleName = r.effectAxis;
                    bs.bundleLen  = r.effectAxisLen;
                    g_bundle_il_snaps[bnSnapCnt++] = bs;
                }
            }
        } else {
            r.currentlyTripped = false;
        }
    }

    g_axis_il_snap_count   = axSnapCnt;
    g_bundle_il_snap_count = bnSnapCnt;
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(g_axis_il_snap_seq,   s0 + 2U);
    atomicStore!(MemoryOrder.rel)(g_bundle_il_snap_seq, b0 + 2U);

    g_any_interlock_tripped_live = anyTripped;

    // Publish dedicated safety interlock spotlight on reserved slot [15] when tripped
    enum size_t kInterlockSpotlightSlot = MECH_MAX_FSM_SPOTLIGHTS - 1;
    if (anyTripped && firstTrippedIdx >= 0) {
        const(RtInterlockRow)* tr = &g_rt_interlocks[firstTrippedIdx];
        char[128] ibuf = 0;
        if (tr.msgLen > 0) {
            const(char)[] mSlice = tr.message[0 .. tr.msgLen];
            snprintf(ibuf.ptr, ibuf.length, "INHIBITED: %.*s", cast(int)mSlice.length, mSlice.ptr);
        } else {
            const(char)[] cTag = tr.causeTag[0 .. tr.causeTagLen];
            const(char)[] opS  = compareOpSymbolNogc(tr.causeOp);
            const(char)[] eTag = tr.effectTag[0 .. tr.effectTagLen];
            snprintf(ibuf.ptr, ibuf.length, "INHIBITED: %.*s clamped to %.4g (%.*s %.*s %.4g)",
                cast(int)eTag.length, eTag.ptr, tr.safeVal,
                cast(int)cTag.length, cTag.ptr,
                cast(int)opS.length, opS.ptr, tr.causeVal);
        }
        publishSpotlightFieldsNogc(
            &shm.fsm_spotlights[kInterlockSpotlightSlot],
            1U,
            "SAFETY_INTERLOCK",
            tr.name[0 .. tr.nameLen],
            cast(int)tr.id,
            FSM_MODE_INHIBITED,
            0U,
            0U,
            tr.causeSlot,
            tr.causeOp,
            tr.causeVal,
            tr.lastCauseActual,
            cast(uint)(tr.id > 0 ? tr.id : 1),
            shmFixedCStrSlice(ibuf)
        );
    } else if (g_rt_machine_count <= kInterlockSpotlightSlot) {
        shm.fsm_spotlights[kInterlockSpotlightSlot].active = 0U;
    }
}

// ============================================================================
// Stage 5 of RT Scan: Lock-Free 8-Channel 1 kHz MechScope Sampler (@nogc nothrow)
// ============================================================================

void stepMechScopeSample(MechShmLayout* shm, ulong nowNs, bool externalFaultActive = false) nothrow @nogc {
    if (shm is null) return;

    g_scope_lock.lock();
    scope(exit) g_scope_lock.unlock();

    ShmMechScope* sc = &shm.mech_scope;

    uint curSchemaGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (g_scope_resolved_schema_gen != curSchemaGen) {
        for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
            size_t tLen = g_scope_chan_tag_lens[c];
            if (tLen > 0) {
                sc.slot_indices[c] = shmFindSlotBySlice(shm, g_scope_chan_tag_bufs[c][0 .. tLen], true);
            } else if (sc.slot_indices[c] >= cast(int)atomicLoad!(MemoryOrder.acq)(shm.header.num_globals)) {
                sc.slot_indices[c] = -1;
            }
        }
        g_scope_resolved_schema_gen = curSchemaGen;
    }

    uint cfgGen = atomicLoad!(MemoryOrder.acq)(sc.cfg_gen);
    if (g_scope_rt.boundCfgGen != cfgGen) {
        g_scope_rt.boundCfgGen   = cfgGen;
        g_scope_rt.decimCounter  = 0;
        g_scope_rt.prefillCount  = 0;
        g_scope_rt.postRemaining = 0;
        g_scope_rt.hasPrevTrig   = false;
        if (sc.armed != 0U) {
            atomicStore!(MemoryOrder.rel)(sc.state,
                sc.trigger_mode == SCOPE_TRIG_FREE_RUN ? SCOPE_STATE_ARMED : SCOPE_STATE_PREFILL);
        } else {
            atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_IDLE);
        }
    }

    if (sc.armed == 0U) {
        if (atomicLoad!(MemoryOrder.acq)(sc.state) != SCOPE_STATE_CAPTURED) {
            atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_IDLE);
        }
        return;
    }

    uint decim = sc.decimate;
    if (decim < 1U) decim = 1U;
    if (decim > 100U) decim = 100U;

    g_scope_rt.decimCounter++;
    if (g_scope_rt.decimCounter < decim) return;
    g_scope_rt.decimCounter = 0;

    uint wIdx = atomicLoad!(MemoryOrder.acq)(sc.write_idx) & (MECH_SCOPE_SAMPLES - 1U);

    for (size_t ch = 0; ch < MECH_SCOPE_CHANNELS; ++ch) {
        int slotIdx = sc.slot_indices[ch];
        float v = 0.0f;
        if (slotIdx >= 0 && slotIdx < cast(int)MECH_MAX_GLOBALS) {
            if (shm.globals[slotIdx].var_type == GVL_TYPE_INT) {
                long iv = shmReadSlotInt(&shm.globals[slotIdx]);
                if (iv > 16_777_216L || iv < -16_777_216L) {
                    iv = iv % 10_000_000L;
                }
                v = cast(float)iv;
            } else {
                v = cast(float)cpReadSlotNum(shm, slotIdx);
            }
        }
        sc.samples[ch][wIdx] = v;
    }

    uint nextW = (wIdx + 1U) & (MECH_SCOPE_SAMPLES - 1U);
    atomicStore!(MemoryOrder.rel)(sc.write_idx, nextW);
    sc.sample_count++;

    uint prePct = sc.pre_trigger_pct;
    if (prePct < 10U) prePct = 10U;
    if (prePct > 90U) prePct = 90U;
    uint preSamples = cast(uint)((MECH_SCOPE_SAMPLES * prePct) / 100U);
    if (preSamples < 1U) preSamples = 1U;
    if (preSamples >= MECH_SCOPE_SAMPLES) preSamples = cast(uint)MECH_SCOPE_SAMPLES - 1U;
    uint postSamples = cast(uint)MECH_SCOPE_SAMPLES - preSamples;

    uint tChan = (sc.trigger_chan >= 0 && sc.trigger_chan < cast(int)MECH_SCOPE_CHANNELS)
        ? cast(uint)sc.trigger_chan
        : 0U;
    float curTrigVal = sc.samples[tChan][wIdx];
    float trigLvl    = cast(float)sc.trigger_level;
    bool  faultNow   = externalFaultActive || g_any_interlock_tripped_live || g_any_fsm_fault_live;
    bool  forceNow   = atomicLoad!(MemoryOrder.acq)(g_scope_rt.forceTrigReq) != 0U;
    if (forceNow) atomicStore!(MemoryOrder.rel)(g_scope_rt.forceTrigReq, 0U);

    uint curState = atomicLoad!(MemoryOrder.acq)(sc.state);
    if (sc.trigger_mode == SCOPE_TRIG_FREE_RUN) {
        if (curState != SCOPE_STATE_ARMED) {
            atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_ARMED);
        }
        atomicStore!(MemoryOrder.rel)(sc.trig_idx, wIdx);
        sc.trig_ts_ns = nowNs;
    } else if (curState == SCOPE_STATE_IDLE) {
        g_scope_rt.prefillCount = 1U;
        atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_PREFILL);
    } else if (curState == SCOPE_STATE_PREFILL) {
        g_scope_rt.prefillCount++;
        if (g_scope_rt.prefillCount >= preSamples) {
            atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_ARMED);
        }
    } else if (curState == SCOPE_STATE_ARMED) {
        bool fired = forceNow;
        if (!fired) {
            switch (sc.trigger_edge) {
                case SCOPE_EDGE_RISING:
                    fired = g_scope_rt.hasPrevTrig && (g_scope_rt.prevTrigVal < trigLvl) && (curTrigVal >= trigLvl);
                    break;
                case SCOPE_EDGE_FALLING:
                    fired = g_scope_rt.hasPrevTrig && (g_scope_rt.prevTrigVal > trigLvl) && (curTrigVal <= trigLvl);
                    break;
                case SCOPE_EDGE_ABOVE:
                    fired = (curTrigVal > trigLvl);
                    break;
                case SCOPE_EDGE_BELOW:
                    fired = (curTrigVal < trigLvl);
                    break;
                case SCOPE_EDGE_ON_FAULT:
                    fired = faultNow && !g_scope_rt.prevFaultStat;
                    break;
                default:
                    break;
            }
        }
        if (fired) {
            atomicStore!(MemoryOrder.rel)(sc.trig_idx, wIdx);
            sc.trig_ts_ns = nowNs;
            if (postSamples <= 1U) {
                if (sc.trigger_mode == SCOPE_TRIG_SINGLE) {
                    sc.armed = 0U;
                    atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_CAPTURED);
                } else {
                    snapshotNormalCaptureNogc(sc, nextW, wIdx, nowNs, prePct, decim);
                    g_scope_rt.prefillCount = 0U;
                    atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_PREFILL);
                }
            } else {
                g_scope_rt.postRemaining = postSamples - 1U;
                atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_POSTFILL);
            }
        }
    } else if (curState == SCOPE_STATE_POSTFILL) {
        if (g_scope_rt.postRemaining > 1U) {
            g_scope_rt.postRemaining--;
        } else {
            g_scope_rt.postRemaining = 0U;
            if (sc.trigger_mode == SCOPE_TRIG_SINGLE) {
                sc.armed = 0U;
                atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_CAPTURED);
            } else {
                uint tIdx = atomicLoad!(MemoryOrder.acq)(sc.trig_idx);
                snapshotNormalCaptureNogc(sc, nextW, tIdx, sc.trig_ts_ns, prePct, decim);
                g_scope_rt.prefillCount = 0U;
                atomicStore!(MemoryOrder.rel)(sc.state, SCOPE_STATE_PREFILL);
            }
        }
    }

    g_scope_rt.prevTrigVal   = curTrigVal;
    g_scope_rt.hasPrevTrig   = true;
    g_scope_rt.prevFaultStat = faultNow;
}

private void snapshotNormalCaptureNogc(
    const(ShmMechScope)* sc,
    uint wIdx,
    uint tIdx,
    ulong trigTs,
    uint prePct,
    uint decim
) nothrow @nogc {
    g_scope_rt.normWriteIdx    = wIdx;
    g_scope_rt.normTrigIdx     = tIdx;
    g_scope_rt.normSampleCount = sc.sample_count;
    g_scope_rt.normTrigTsNs    = trigTs;
    g_scope_rt.normPrePct      = prePct;
    g_scope_rt.normDecimate    = decim;
    for (size_t ch = 0; ch < MECH_SCOPE_CHANNELS; ++ch) {
        g_scope_rt.normSlotIndices[ch] = sc.slot_indices[ch];
        memcpy(g_scope_rt.normSamples[ch].ptr, sc.samples[ch].ptr, MECH_SCOPE_SAMPLES * float.sizeof);
    }
    g_scope_rt.hasNormalCapture = true;
}

static assert(__traits(compiles, () nothrow @nogc {
    stepFsmRunner(null, 0UL, "");
    stepSafetyInterlocks(null, 0UL);
    stepMechScopeSample(null, 0UL, false);
}));

// ============================================================================
// SQLite Schema, Hydration, Validation, Stage Diff & Flight Recorder Persistence
// ============================================================================

void ensureControlPlaneTablesOnDb(sqlite3* db) {
    if (db is null) return;
    execSql(db, `
CREATE TABLE IF NOT EXISTS safety_interlocks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL UNIQUE,
    enabled INTEGER NOT NULL DEFAULT 1,
    cause_tag TEXT NOT NULL,
    cause_op TEXT NOT NULL DEFAULT '==',
    cause_val REAL NOT NULL DEFAULT 1.0,
    effect_target TEXT NOT NULL,
    safe_val REAL NOT NULL DEFAULT 0.0,
    latch_on_trip INTEGER NOT NULL DEFAULT 0,
    message TEXT NOT NULL DEFAULT '',
    sort_order INTEGER NOT NULL DEFAULT 0
);`);

    execSql(db, `
CREATE TABLE IF NOT EXISTS fsm_machines (
    name TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    task_name TEXT NOT NULL DEFAULT 'MAIN',
    initial_state TEXT NOT NULL DEFAULT 'IDLE',
    fault_state TEXT NOT NULL DEFAULT 'FAULT',
    reset_tag TEXT NOT NULL DEFAULT '',
    start_tag TEXT NOT NULL DEFAULT '',
    stop_tag TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);`);

    execSql(db, `
CREATE TABLE IF NOT EXISTS fsm_states (
    machine_name TEXT NOT NULL,
    state_name TEXT NOT NULL,
    state_id INTEGER NOT NULL DEFAULT 0,
    is_fault_state INTEGER NOT NULL DEFAULT 0,
    entry_actions_json TEXT NOT NULL DEFAULT '[]',
    dwell_min_ms INTEGER NOT NULL DEFAULT 0,
    timeout_ms INTEGER NOT NULL DEFAULT 5000,
    timeout_fault_state TEXT NOT NULL DEFAULT 'FAULT',
    timeout_msg TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (machine_name, state_name),
    CHECK (is_fault_state = 1 OR state_id = 0 OR timeout_ms > 0)
);`);

    execSql(db, `
CREATE TABLE IF NOT EXISTS fsm_transitions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    machine_name TEXT NOT NULL,
    from_state TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 10,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    cond2_tag TEXT NOT NULL DEFAULT '',
    cond2_op TEXT NOT NULL DEFAULT '==',
    cond2_val REAL NOT NULL DEFAULT 1.0,
    to_state TEXT NOT NULL,
    note TEXT NOT NULL DEFAULT ''
);`);

    execSql(db, `
CREATE TABLE IF NOT EXISTS fsm_flight_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    seq INTEGER NOT NULL,
    ts_ns INTEGER NOT NULL,
    wall_time TEXT NOT NULL DEFAULT '',
    machine_name TEXT NOT NULL DEFAULT '',
    event_kind INTEGER NOT NULL DEFAULT 0,
    from_state INTEGER NOT NULL DEFAULT 0,
    to_state INTEGER NOT NULL DEFAULT 0,
    trigger_tag TEXT NOT NULL DEFAULT '',
    fault_code INTEGER NOT NULL DEFAULT 0,
    trigger_val REAL NOT NULL DEFAULT 0.0,
    label TEXT NOT NULL DEFAULT ''
);`);

    // Idempotent schema repair (P0-07): if a Wave 2 starter DB created a 12-column `flight_recorder` table
    // with a `seq` column instead of the legacy 5-column blackbox table, migrate its rows into `fsm_flight_log`
    // and restore the canonical 5-column `flight_recorder` table so both subsystems persist cleanly!
    bool legacyCollision = false;
    {
        sqlite3_stmt* ti = null;
        if (sqlite3_prepare_v2(db, "PRAGMA table_info(flight_recorder);", -1, &ti, null) == SQLITE_OK && ti !is null) {
            scope(exit) sqlite3_finalize(ti);
            while (sqlite3_step(ti) == SQLITE_ROW) {
                if (colText(ti, 1).strip().toLower() == "seq") {
                    legacyCollision = true;
                    break;
                }
            }
        }
    }
    if (legacyCollision) {
        execSql(db, "INSERT INTO fsm_flight_log (seq, ts_ns, wall_time, machine_name, event_kind, from_state, to_state, trigger_tag, fault_code, trigger_val, label) SELECT seq, ts_ns, wall_time, machine_name, event_kind, from_state, to_state, trigger_tag, fault_code, trigger_val, label FROM flight_recorder;");
        execSql(db, "DROP TABLE flight_recorder;");
        execSql(db, "CREATE TABLE IF NOT EXISTS flight_recorder (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT, fault_source TEXT, fault_message TEXT, snapshot_json TEXT);");
    }
}

private void ensureTagExistsForControlPlane(string rawTag, string defaultType = "bool", string defaultVal = "false") {
    string t = rawTag.strip();
    if (t.length == 0 || t.toUpper() == "ALWAYS" || t.toUpper() == "TRUE") return;
    string up = t.toUpper();
    if (up.startsWith("AXIS.")) {
        auto parts = t.split(".");
        if (parts.length == 2) return; // bare AXIS.<NAME> reference
        if (parts.length == 3 && parts[2].toUpper() == "MOVE") return; // virtual AXIS.<NAME>.Move alias
    }
    if (getGlobalSlotIndex(t) >= 0) return;
    string fam, nm;
    splitGlobalPath(t, fam, nm);
    if (nm.length == 0) return;
    registerOrUpdateGlobal(nm, defaultType, defaultVal, 0, "Control-Plane tag", "", defaultVal, 0, false, false, fam, "read_write");
}

private void resolveHeaderPinForInterlockEffect(string rawTarget, out int outDoPin, out int outAoPin) nothrow {
    outDoPin = -1;
    outAoPin = -1;
    try {
        string clean = rawTarget.strip();
        if (clean.length == 0) return;
        string norm = normalizeCanonicalGlobalRef(clean);
        string up = clean.toUpper();
        if (up.startsWith("G.")) up = up[2 .. $];

        bool pOut = false, pAna = false;
        string pointCand = up;
        if (up.startsWith("DO.") && up.length > 3) pointCand = "DO_" ~ up[3 .. $];
        else if (up.startsWith("AO.") && up.length > 3) pointCand = "AO_" ~ up[3 .. $];
        int directPin = parsePointPinIndex(pointCand, pOut, pAna);
        if (directPin >= 0 && pOut) {
            if (!pAna && directPin < 64) outDoPin = directPin;
            else if (pAna && directPin < 29) outAoPin = directPin;
        }

        if (g_hal_mutex !is null) {
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_io_points.length; ++i) {
                    auto pt = &g_io_points[i];
                    bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
                    if (!isOut) continue;
                    string ptMirror = normalizeCanonicalGlobalRef(pt.mirror_global);
                    if ((ptMirror.length > 0 && ptMirror.toUpper() == norm.toUpper()) ||
                        pt.point.toUpper() == up || pt.point.toUpper() == pointCand) {
                        bool dOut, dAna;
                        int pIdx = parsePointPinIndex(pt.point, dOut, dAna);
                        bool isAna = (pt.io_type == "AO" || pt.pin_mode == "AnalogOut");
                        if (!isAna && pIdx >= 0 && pIdx < 64) outDoPin = pIdx;
                        else if (isAna && pIdx >= 0 && pIdx < 29) outAoPin = pIdx;
                        break;
                    }
                }
            }
        }
    } catch (Throwable) {}
}

private void classifyEffectTarget(string rawTarget, ref RtInterlockRow row) {
    string t = rawTarget.strip();
    if (t.toUpper().startsWith("G.")) t = t[2 .. $].strip();
    copyBufStr(row.effectTag, t);
    row.effectTagLen = t.length < (row.effectTag.length - 1) ? t.length : (row.effectTag.length - 1);
    row.effectKind = EFFECT_KIND_SLOT;
    row.effectAxisLen = 0;
    resolveHeaderPinForInterlockEffect(t, row.doHeaderPinIdx, row.aoHeaderPinIdx);

    string up = t.toUpper();
    if (up.startsWith("AXIS.")) {
        auto parts = t.split(".");
        if (parts.length >= 2) {
            string axNm = sanitizeAxisConfigIdent(parts[1]);
            row.effectAxisLen = copyBufStr(row.effectAxis, axNm);
            if (parts.length == 2 || parts[2].toUpper() == "ENABLE") {
                row.effectKind = EFFECT_KIND_AXIS_ENABLE;
            } else {
                string sfx = parts[2].toUpper();
                if (sfx == "MOVE" || sfx == "MOVEABS" || sfx == "JOGFWD" || sfx == "JOGREV" || sfx == "TARGETVEL" || sfx == "TARGETPOS") {
                    row.effectKind = EFFECT_KIND_AXIS_MOTION;
                }
            }
        }
    } else if (up.startsWith("CYL.") || up.startsWith("MOVER.") || up.startsWith("LOOP.")) {
        auto parts = t.split(".");
        if (parts.length >= 2) {
            string bNm = sanitizeBundleIdent(parts[1]);
            row.effectAxisLen = copyBufStr(row.effectAxis, bNm);
            string sfx = parts.length >= 3 ? parts[2].toUpper() : "";
            if (up.startsWith("CYL.")) {
                if (parts.length == 2 || sfx == "CMDEXTEND" || sfx == "CMDRETRACT" || sfx == "SAFE" || sfx == "ENABLE") {
                    row.effectKind = EFFECT_KIND_BUNDLE_CYL;
                }
            } else if (up.startsWith("MOVER.")) {
                if (parts.length == 2 || sfx == "CMDRUN" || sfx == "TARGETRPM" || sfx == "SAFE" || sfx == "ENABLE") {
                    row.effectKind = EFFECT_KIND_BUNDLE_MOVER;
                }
            } else if (up.startsWith("LOOP.")) {
                if (parts.length == 2 || sfx == "ENABLE" || sfx == "SETPOINT" || sfx == "SAFE") {
                    row.effectKind = EFFECT_KIND_BUNDLE_LOOP;
                }
            }
        }
    }
}

bool validateEntryActionsJson(string rawJson, out string errMsg) {
    errMsg = "";
    string trimmed = rawJson.strip();
    if (trimmed.length == 0 || trimmed == "[]") return true;
    JSONValue j;
    try {
        j = parseJSON(trimmed);
    } catch (Exception ex) {
        errMsg = "Invalid entry_actions_json syntax: " ~ ex.msg;
        return false;
    }
    if (j.type != JSONType.array) {
        errMsg = "entry_actions_json must be a JSON array";
        return false;
    }
    if (j.array.length > MAX_ENTRY_ACTIONS) {
        errMsg = format("entry_actions_json exceeds MAX_ENTRY_ACTIONS (%d)", cast(int)MAX_ENTRY_ACTIONS);
        return false;
    }
    foreach (idx, item; j.array) {
        if (item.type != JSONType.object) {
            errMsg = format("entry_actions_json item #%d must be an object", cast(int)idx + 1);
            return false;
        }
        string opStr = ("action_op" in item && item["action_op"].type == JSONType.string) ? item["action_op"].str : "SET";
        if (parseActionOpCode(opStr) == ACT_OP_NONE) {
            errMsg = format("entry_actions_json item #%d has unknown action_op '%s'", cast(int)idx + 1, opStr);
            return false;
        }
        string tgt = ("target_tag" in item && item["target_tag"].type == JSONType.string) ? item["target_tag"].str.strip() : "";
        if (tgt.length == 0) {
            errMsg = format("entry_actions_json item #%d requires target_tag", cast(int)idx + 1);
            return false;
        }
    }
    return true;
}

bool isResolvableInterlockTag(sqlite3* db, string rawTag, bool isEffect, out string errReason) {
    errReason = "";
    string t = rawTag.strip();
    if (t.length == 0) {
        errReason = "Empty tag name";
        return false;
    }
    if (t.toUpper().startsWith("G.")) t = t[2 .. $].strip();
    string up = t.toUpper();

    if (up.startsWith("AXIS.")) {
        auto parts = t.split(".");
        if (parts.length < 2 || parts.length > 3) {
            errReason = "Invalid AXIS tag syntax '" ~ rawTag ~ "'";
            return false;
        }
        string axNm = sanitizeAxisConfigIdent(parts[1]);
        bool axisExists = false;
        if (db !is null) {
            sqlite3_stmt* ast = null;
            if (sqlite3_prepare_v2(db, "SELECT 1 FROM axis_config WHERE upper(name) = upper(?1) LIMIT 1;", -1, &ast, null) == SQLITE_OK && ast !is null) {
                scope(exit) sqlite3_finalize(ast);
                sqlite3_bind_text(ast, 1, axNm.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(ast) == SQLITE_ROW) axisExists = true;
            }
        }
        if (!axisExists && getGlobalSlotIndex("AXIS." ~ axNm ~ ".Enable") >= 0) {
            axisExists = true;
        }
        if (!axisExists) {
            errReason = "Unknown supervised axis '" ~ axNm ~ "' in '" ~ rawTag ~ "'";
            return false;
        }
        if (parts.length == 2) {
            if (!isEffect) {
                errReason = "Interlock cause_tag '" ~ rawTag ~ "' must specify an AXIS.<NAME>.<Field> sub-tag";
                return false;
            }
            return true;
        }
        string sfx = parts[2].toUpper();
        if (isEffect && sfx == "MOVE") return true;
        if (getGlobalSlotIndex("AXIS." ~ axNm ~ "." ~ parts[2]) >= 0) return true;
        foreach (vf; AXIS_BLACKBOARD_SUFFIXES) {
            if (sfx == vf.toUpper()) return true;
        }
        errReason = "Unknown AXIS field '" ~ parts[2] ~ "' in '" ~ rawTag ~ "'";
        return false;
    }

    if (up.startsWith("CYL.") || up.startsWith("MOVER.") || up.startsWith("LOOP.")) {
        auto parts = t.split(".");
        if (parts.length < 2 || parts.length > 3) {
            errReason = "Invalid Equipment Bundle tag syntax '" ~ rawTag ~ "'";
            return false;
        }
        string fam = parts[0].toUpper();
        string bNm = sanitizeBundleIdent(parts[1]);
        string dbKind = (fam == "CYL") ? "CYLINDER" : ((fam == "MOVER") ? "PRIMEMOVER" : "LOOP");
        string probeField = (fam == "CYL") ? "CmdExtend" : ((fam == "MOVER") ? "CmdRun" : "Enable");
        bool bundleExists = false;
        if (db !is null) {
            sqlite3_stmt* bst = null;
            if (sqlite3_prepare_v2(db, "SELECT 1 FROM equipment_bundles WHERE lower(bundle_name)=lower(?1) AND upper(bundle_kind)=?2 LIMIT 1;", -1, &bst, null) == SQLITE_OK && bst !is null) {
                scope(exit) sqlite3_finalize(bst);
                sqlite3_bind_text(bst, 1, bNm.toStringz(),    -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(bst, 2, dbKind.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(bst) == SQLITE_ROW) bundleExists = true;
            }
        }
        if (!bundleExists && getGlobalSlotIndex(fam ~ "." ~ bNm ~ "." ~ probeField) >= 0) {
            bundleExists = true;
        }
        if (!bundleExists) {
            errReason = "Unknown equipment bundle '" ~ fam ~ "." ~ bNm ~ "' in '" ~ rawTag ~ "'";
            return false;
        }
        if (parts.length == 2) {
            if (!isEffect) {
                errReason = "Interlock cause_tag '" ~ rawTag ~ "' must specify a " ~ fam ~ ".<NAME>.<Field> sub-tag";
                return false;
            }
            return true;
        }
        string sfx = parts[2].toUpper();
        if (isEffect && (sfx == "SAFE" || sfx == "ENABLE")) return true;
        if (getGlobalSlotIndex(fam ~ "." ~ bNm ~ "." ~ parts[2]) >= 0) return true;
        if (fam == "CYL") {
            foreach (vf; CYL_BLACKBOARD_SUFFIXES) if (sfx == vf.toUpper()) return true;
        } else if (fam == "MOVER") {
            foreach (vf; MOVER_BLACKBOARD_SUFFIXES) if (sfx == vf.toUpper()) return true;
        } else {
            foreach (vf; LOOP_BLACKBOARD_SUFFIXES) if (sfx == vf.toUpper()) return true;
        }
        errReason = "Unknown " ~ fam ~ " bundle field '" ~ parts[2] ~ "' in '" ~ rawTag ~ "'";
        return false;
    }

    if (isEffect) {
        int doPin = -1, aoPin = -1;
        resolveHeaderPinForInterlockEffect(t, doPin, aoPin);
        if (doPin >= 0 || aoPin >= 0) return true;
    }

    if (getGlobalSlotIndex(t) >= 0) return true;

    if (db !is null) {
        string fam, nm;
        splitGlobalPath(t, fam, nm);
        sqlite3_stmt* gst = null;
        if (fam.length > 0) {
            if (sqlite3_prepare_v2(db, "SELECT 1 FROM sys_globals WHERE upper(family)=upper(?1) AND upper(name)=upper(?2) LIMIT 1;", -1, &gst, null) == SQLITE_OK && gst !is null) {
                scope(exit) sqlite3_finalize(gst);
                sqlite3_bind_text(gst, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(gst, 2, nm.toStringz(),  -1, SQLITE_TRANSIENT);
                if (sqlite3_step(gst) == SQLITE_ROW) return true;
            }
        } else {
            if (sqlite3_prepare_v2(db, "SELECT 1 FROM sys_globals WHERE upper(name)=upper(?1) LIMIT 1;", -1, &gst, null) == SQLITE_OK && gst !is null) {
                scope(exit) sqlite3_finalize(gst);
                sqlite3_bind_text(gst, 1, nm.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(gst) == SQLITE_ROW) return true;
            }
        }
    }

    errReason = "Unresolved tag '" ~ rawTag ~ "' (safety_interlocks never auto-create missing tags; create the tag in GVL first)";
    return false;
}

private void parseEntryActionsIntoState(string rawJson, ref RtFsmState st) {
    st.actionCount = 0;
    string trimmed = rawJson.strip();
    if (trimmed.length == 0 || trimmed == "[]") return;
    try {
        JSONValue j = parseJSON(trimmed);
        if (j.type != JSONType.array) return;
        foreach (item; j.array) {
            if (item.type != JSONType.object || st.actionCount >= MAX_ENTRY_ACTIONS) break;
            string opStr = ("action_op" in item && item["action_op"].type == JSONType.string) ? item["action_op"].str : "SET";
            ubyte opCode = parseActionOpCode(opStr);
            if (opCode == ACT_OP_NONE) continue;

            string tgt = ("target_tag" in item && item["target_tag"].type == JSONType.string) ? item["target_tag"].str.strip() : "";
            string vot = "";
            if ("value_or_tag" in item) {
                auto v = item["value_or_tag"];
                if (v.type == JSONType.string) vot = v.str.strip();
                else if (v.type == JSONType.integer) vot = to!string(v.integer);
                else if (v.type == JSONType.float_) vot = format("%.9g", v.floating);
                else if (v.type == JSONType.true_) vot = "1";
                else if (v.type == JSONType.false_) vot = "0";
            }

            RtEntryAction act;
            act.op = opCode;
            act.targetLen = copyBufStr(act.targetTag, tgt);
            if ("pulse_ms" in item && item["pulse_ms"].type == JSONType.integer && item["pulse_ms"].integer > 0) {
                act.pulseMs = cast(uint)item["pulse_ms"].integer;
            }

            if (opCode == ACT_OP_AXIS_HOME || opCode == ACT_OP_AXIS_MOVE_ABS || opCode == ACT_OP_AXIS_MOVE_REL || opCode == ACT_OP_AXIS_STOP) {
                string axClean = tgt;
                if (axClean.toUpper().startsWith("AXIS.")) {
                    auto pts = axClean.split(".");
                    if (pts.length >= 2) axClean = pts[1];
                }
                axClean = sanitizeAxisConfigIdent(axClean);
                act.axisNameLen = copyBufStr(act.axisName, axClean);
            } else if (tgt.length > 0) {
                ensureTagExistsForControlPlane(tgt, "float", "0");
            }

            string lowVot = vot.toLower();
            if (lowVot == "true" || lowVot == "on") {
                act.constVal = 1.0;
            } else if (lowVot == "false" || lowVot == "off" || lowVot.length == 0) {
                act.constVal = 0.0;
            } else if (lowVot == "disarm") {
                act.constVal = -1.0;
            } else {
                try {
                    double dv = vot.to!double;
                    act.constVal = isFinite(dv) ? dv : 0.0;
                    act.valIsTag = false;
                } catch (Exception) {
                    act.valIsTag = true;
                    act.srcTagLen = copyBufStr(act.srcTag, vot);
                    ensureTagExistsForControlPlane(vot, "float", "0");
                }
            }
            st.actions[st.actionCount++] = act;
        }
    } catch (Exception) {}
}

void hydrateControlPlaneFromDb(sqlite3* db) {
    if (db is null) return;
    g_on_shm_schema_compacted_cb = &onControlPlaneShmCompacted;
    ensureControlPlaneTablesOnDb(db);

    RtInterlockRow[] loadedInterlocks;
    {
        sqlite3_stmt* st = null;
        enum string sql = "SELECT id, name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message, sort_order FROM safety_interlocks ORDER BY sort_order ASC, id ASC;";
        if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            while (sqlite3_step(st) == SQLITE_ROW && loadedInterlocks.length < MAX_SAFETY_INTERLOCKS) {
                RtInterlockRow r;
                r.id          = sqlite3_column_int64(st, 0);
                string nm     = colText(st, 1).strip();
                r.nameLen     = copyBufStr(r.name, nm);
                r.enabled     = sqlite3_column_int(st, 2) != 0;
                string cTag   = colText(st, 3).strip();
                r.causeTagLen = copyBufStr(r.causeTag, cTag);
                r.causeOp     = parseCompareOpCode(colText(st, 4));
                double cv     = sqlite3_column_double(st, 5);
                r.causeVal    = isFinite(cv) ? cv : 0.0;
                string eTgt   = colText(st, 6).strip();
                classifyEffectTarget(eTgt, r);
                double sv     = sqlite3_column_double(st, 7);
                r.safeVal     = isFinite(sv) ? sv : 0.0;
                r.latchOnTrip = sqlite3_column_int(st, 8) != 0;
                string msg    = colText(st, 9).strip();
                r.msgLen      = copyBufStr(r.message, msg);
                r.sortOrder   = sqlite3_column_int(st, 10);

                // P0-02: NEVER auto-create missing cause_tag or effect_target in safety_interlocks!
                loadedInterlocks ~= r;
            }
        }
    }

    struct RawMachine {
        string name, taskName, initSt, faultSt, resetTag, startTag, stopTag, desc;
        bool enabled;
    }
    RawMachine[] rawMachines;
    {
        sqlite3_stmt* st = null;
        enum string sql = "SELECT name, enabled, task_name, initial_state, fault_state, reset_tag, start_tag, stop_tag, description FROM fsm_machines ORDER BY rowid ASC;";
        if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) == SQLITE_OK && st !is null) {
            scope(exit) sqlite3_finalize(st);
            while (sqlite3_step(st) == SQLITE_ROW && rawMachines.length < MAX_FSM_MACHINES) {
                RawMachine rm;
                rm.name     = colText(st, 0).strip();
                rm.enabled  = sqlite3_column_int(st, 1) != 0;
                rm.taskName = colText(st, 2).strip();
                rm.initSt   = colText(st, 3).strip();
                rm.faultSt  = colText(st, 4).strip();
                rm.resetTag = colText(st, 5).strip();
                rm.startTag = colText(st, 6).strip();
                rm.stopTag  = colText(st, 7).strip();
                rm.desc     = colText(st, 8).strip();
                if (rm.resetTag.length) ensureTagExistsForControlPlane(rm.resetTag, "bool", "false");
                if (rm.startTag.length) ensureTagExistsForControlPlane(rm.startTag, "bool", "false");
                if (rm.stopTag.length)  ensureTagExistsForControlPlane(rm.stopTag,  "bool", "false");
                rawMachines ~= rm;
            }
        }
    }

    RtFsmMachine[] builtMachines;
    foreach (rm; rawMachines) {
        RtFsmMachine mc;
        mc.used        = true;
        mc.enabled     = rm.enabled;
        mc.nameLen     = copyBufStr(mc.name, rm.name);
        mc.taskNameLen = copyBufStr(mc.taskName, rm.taskName);
        mc.resetTagLen = copyBufStr(mc.resetTag, rm.resetTag);
        mc.startTagLen = copyBufStr(mc.startTag, rm.startTag);
        mc.stopTagLen  = copyBufStr(mc.stopTag,  rm.stopTag);
        mc.descLen     = copyBufStr(mc.description, rm.desc);

        // Load states
        int[string] stateIdxByUpper;
        {
            sqlite3_stmt* st = null;
            enum string sSql = "SELECT state_name, state_id, is_fault_state, entry_actions_json, dwell_min_ms, timeout_ms, timeout_fault_state, timeout_msg FROM fsm_states WHERE machine_name = ?1 ORDER BY state_id ASC, rowid ASC;";
            if (sqlite3_prepare_v2(db, sSql.toStringz(), -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, rm.name.ptr, cast(int)rm.name.length, SQLITE_STATIC);
                while (sqlite3_step(st) == SQLITE_ROW && mc.stateCount < MAX_STATES_PER_FSM) {
                    RtFsmState fs;
                    string sNm          = colText(st, 0).strip();
                    fs.stateNameLen     = copyBufStr(fs.stateName, sNm);
                    fs.stateId          = sqlite3_column_int(st, 1);
                    fs.isFaultState     = sqlite3_column_int(st, 2) != 0;
                    string actJson      = colText(st, 3);
                    int dwell           = sqlite3_column_type(st, 4) == SQLITE_INTEGER ? sqlite3_column_int(st, 4) : 0;
                    int tout            = sqlite3_column_type(st, 5) == SQLITE_INTEGER ? sqlite3_column_int(st, 5) : 0;
                    string tfSt         = colText(st, 6).strip();
                    string tMsg         = colText(st, 7).strip();
                    fs.dwellMinMs       = dwell > 0 ? cast(uint)dwell : 0U;
                    fs.timeoutMs        = tout  > 0 ? cast(uint)tout  : 0U;
                    fs.timeoutStateLen  = copyBufStr(fs.timeoutStateName, tfSt);
                    fs.timeoutMsgLen    = copyBufStr(fs.timeoutMsg, tMsg);
                    parseEntryActionsIntoState(actJson, fs);

                    int idx = cast(int)mc.stateCount;
                    stateIdxByUpper[sNm.toUpper()] = idx;
                    mc.states[mc.stateCount++] = fs;
                }
            }
        }

        mc.initialIdx = (rm.initSt.toUpper() in stateIdxByUpper) ? stateIdxByUpper[rm.initSt.toUpper()] : 0;
        mc.faultIdx   = (rm.faultSt.toUpper() in stateIdxByUpper) ? stateIdxByUpper[rm.faultSt.toUpper()] : -1;
        for (uint s = 0; s < mc.stateCount; ++s) {
            string tfUp = mc.states[s].timeoutStateName[0 .. mc.states[s].timeoutStateLen].idup.toUpper();
            if (auto p = tfUp in stateIdxByUpper) {
                mc.states[s].timeoutStateIdx = *p;
            } else {
                mc.states[s].timeoutStateIdx = mc.faultIdx;
            }
        }

        // Load priority-ordered transitions
        {
            sqlite3_stmt* st = null;
            enum string tSql = "SELECT id, from_state, priority, cond_tag, cond_op, cond_val, cond2_tag, cond2_op, cond2_val, to_state, note FROM fsm_transitions WHERE machine_name = ?1 ORDER BY priority ASC, id ASC;";
            if (sqlite3_prepare_v2(db, tSql.toStringz(), -1, &st, null) == SQLITE_OK && st !is null) {
                scope(exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, rm.name.ptr, cast(int)rm.name.length, SQLITE_STATIC);
                while (sqlite3_step(st) == SQLITE_ROW && mc.transCount < MAX_TRANSITIONS_PER_FSM) {
                    string fSt = colText(st, 1).strip().toUpper();
                    string tSt = colText(st, 9).strip().toUpper();
                    auto pFrom = fSt in stateIdxByUpper;
                    auto pTo   = tSt in stateIdxByUpper;
                    if (pFrom is null || pTo is null) continue;

                    RtFsmTransition tr;
                    tr.id          = sqlite3_column_int64(st, 0);
                    tr.fromIdx     = *pFrom;
                    tr.toIdx       = *pTo;
                    tr.priority    = sqlite3_column_int(st, 2);
                    string c1Tag   = colText(st, 3).strip();
                    string c1Op    = colText(st, 4).strip();
                    double c1Val   = sqlite3_column_double(st, 5);
                    string c2Tag   = colText(st, 6).strip();
                    string c2Op    = colText(st, 7).strip();
                    double c2Val   = sqlite3_column_double(st, 8);
                    string nt      = colText(st, 10).strip();

                    tr.condTagLen  = copyBufStr(tr.condTag, c1Tag);
                    tr.condOp      = (c1Tag.length == 0 || c1Tag.toUpper() == "ALWAYS") ? CMP_OP_ALWAYS : parseCompareOpCode(c1Op);
                    tr.condVal     = isFinite(c1Val) ? c1Val : 0.0;
                    tr.hasCond2    = c2Tag.length > 0;
                    tr.cond2TagLen = copyBufStr(tr.cond2Tag, c2Tag);
                    tr.cond2Op     = parseCompareOpCode(c2Op);
                    tr.cond2Val    = isFinite(c2Val) ? c2Val : 0.0;
                    tr.noteLen     = copyBufStr(tr.note, nt);

                    if (c1Tag.length) ensureTagExistsForControlPlane(c1Tag, "float", "0");
                    if (c2Tag.length) ensureTagExistsForControlPlane(c2Tag, "float", "0");
                    mc.transitions[mc.transCount++] = tr;
                }
            }
        }

        builtMachines ~= mc;
    }

    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();

    // P0-02: Preserve active latched interlock state across re-deploys on matching interlock names!
    for (size_t li = 0; li < loadedInterlocks.length; ++li) {
        if (!loadedInterlocks[li].enabled) continue;
        const(char)[] newNm = loadedInterlocks[li].name[0 .. loadedInterlocks[li].nameLen];
        for (uint oi = 0; oi < g_rt_interlock_count && oi < MAX_SAFETY_INTERLOCKS; ++oi) {
            const(RtInterlockRow)* prev = &g_rt_interlocks[oi];
            if (prev.latched && shmAsciiEqualsCI(prev.name[0 .. prev.nameLen], newNm)) {
                loadedInterlocks[li].latched          = true;
                loadedInterlocks[li].currentlyTripped = true;
                break;
            }
        }
    }

    // Preserve runtime execution state on unchanged initialized FSMs so interlock-only deploys do not re-fire IDLE actions!
    for (size_t mi = 0; mi < builtMachines.length; ++mi) {
        const(char)[] newM = builtMachines[mi].name[0 .. builtMachines[mi].nameLen];
        for (uint om = 0; om < g_rt_machine_count && om < MAX_FSM_MACHINES; ++om) {
            const(RtFsmMachine)* prev = &g_rt_machines[om];
            if (prev.used && prev.initialized && shmAsciiEqualsCI(prev.name[0 .. prev.nameLen], newM)) {
                if (prev.activeIdx >= 0 && cast(uint)prev.activeIdx < prev.stateCount) {
                    const(char)[] prevStNm = prev.states[prev.activeIdx].stateName[0 .. prev.states[prev.activeIdx].stateNameLen];
                    for (uint ns = 0; ns < builtMachines[mi].stateCount; ++ns) {
                        if (shmAsciiEqualsCI(builtMachines[mi].states[ns].stateName[0 .. builtMachines[mi].states[ns].stateNameLen], prevStNm)) {
                            builtMachines[mi].initialized            = true;
                            builtMachines[mi].activeIdx              = cast(int)ns;
                            builtMachines[mi].stateEnteredNs         = prev.stateEnteredNs;
                            builtMachines[mi].prevResetVal           = prev.prevResetVal;
                            builtMachines[mi].prevStartVal           = prev.prevStartVal;
                            builtMachines[mi].prevStopVal            = prev.prevStopVal;
                            builtMachines[mi].latchedTimeoutFault    = prev.latchedTimeoutFault;
                            builtMachines[mi].idleArmedForLevelTrans = prev.idleArmedForLevelTrans;
                            builtMachines[mi].faultCode              = prev.faultCode;
                            builtMachines[mi].lastBanner             = prev.lastBanner;
                            break;
                        }
                    }
                }
                break;
            }
        }
    }

    g_rt_interlock_count = cast(uint)loadedInterlocks.length;
    for (uint i = 0; i < MAX_SAFETY_INTERLOCKS; ++i) {
        if (i < loadedInterlocks.length) g_rt_interlocks[i] = loadedInterlocks[i];
        else g_rt_interlocks[i] = RtInterlockRow.init;
    }

    g_rt_machine_count = cast(uint)builtMachines.length;
    for (uint m = 0; m < MAX_FSM_MACHINES; ++m) {
        if (m < builtMachines.length) g_rt_machines[m] = builtMachines[m];
        else g_rt_machines[m] = RtFsmMachine.init;
    }

    g_cp_resolved_schema_gen = uint.max;
    rebuildAxisInterlockSnapsLocked();
    if (g_mech_shm !is null) {
        for (size_t s = 0; s < MECH_MAX_FSM_SPOTLIGHTS; ++s) {
            g_mech_shm.fsm_spotlights[s].active = 0U;
        }
        refreshControlPlaneSlotsLocked(g_mech_shm);
        ensureDefaultMechScopeChannel();
    }
}

/// Returns true (and sets outErr) if any currently active FSM in RAM is running mid-sequence (not in IDLE or FAULT).
bool hasActiveNonIdleNonFaultFsm(out string outErr) {
    outErr = "";
    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();
    for (uint m = 0; m < g_rt_machine_count && m < MAX_FSM_MACHINES; ++m) {
        const(RtFsmMachine)* mc = &g_rt_machines[m];
        if (!mc.used || !mc.enabled || !mc.initialized || mc.stateCount == 0) continue;
        if (mc.activeIdx < 0 || cast(uint)mc.activeIdx >= mc.stateCount) continue;
        const(RtFsmState)* st = &mc.states[mc.activeIdx];
        if (st.stateId != 0 && !st.isFaultState && !mc.latchedTimeoutFault) {
            string mNm = mc.name[0 .. mc.nameLen].idup;
            string sNm = st.stateName[0 .. st.stateNameLen].idup;
            outErr = "Cannot redeploy FSM '" ~ mNm ~ "' while active in state '" ~ sNm ~ "' (stop to IDLE or FAULT first)";
            return true;
        }
    }
    return false;
}

/// Clear latched interlocks whose cause condition is no longer active. Returns count cleared.
int resetClearedLatchedInterlocks() nothrow @nogc {
    if (g_mech_shm is null) return 0;
    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();

    refreshControlPlaneSlotsLocked(g_mech_shm);
    ulong nowNs = monotonicNs();
    int cleared = 0;
    for (uint i = 0; i < g_rt_interlock_count; ++i) {
        auto r = &g_rt_interlocks[i];
        if (!r.latched) continue;
        double dummy = 0.0;
        bool stillActive = evalInterlockCauseNogc(g_mech_shm, r.causeSlot, r.causeOp, r.causeVal, nowNs, dummy);
        if (!stillActive) {
            r.latched = false;
            r.currentlyTripped = false;
            cleared++;
        }
    }
    if (cleared > 0) {
        rebuildAxisInterlockSnapsLocked();
    }
    return cleared;
}

/// Queue an operator/API start/stop/reset command onto a named FSM machine.
bool triggerFsmMachineCommand(string machineName, string cmd, out string errMsg) {
    errMsg = "";
    string cleanM = machineName.strip();
    string cleanC = cmd.strip().toLower();
    if (cleanM.length == 0) { errMsg = "Missing machine name"; return false; }

    g_cp_lock.lock();
    scope(exit) g_cp_lock.unlock();

    for (uint m = 0; m < g_rt_machine_count; ++m) {
        auto mc = &g_rt_machines[m];
        if (!mc.used) continue;
        if (shmAsciiEqualsCI(mc.name[0 .. mc.nameLen], cleanM)) {
            if (cleanC == "start")      atomicStore!(MemoryOrder.rel)(mc.cmdStartReq, 1U);
            else if (cleanC == "stop")  atomicStore!(MemoryOrder.rel)(mc.cmdStopReq,  1U);
            else if (cleanC == "reset") atomicStore!(MemoryOrder.rel)(mc.cmdResetReq, 1U);
            else {
                errMsg = "Unknown command (expected start, stop, or reset)";
                return false;
            }
            return true;
        }
    }
    errMsg = "FSM machine not found: " ~ cleanM;
    return false;
}

/// Flush newly recorded `ShmFlightRing` events to SQLite `fsm_flight_log` off the RT thread.
void flushFlightRingToSqlite(sqlite3* db) nothrow {
    MechShmLayout* shm = g_mech_shm;
    if (db is null || shm is null) return;
    try {
        uint headSeq = atomicLoad!(MemoryOrder.acq)(shm.flight_ring.head_seq);
        if (headSeq < g_flushed_flight_seq && (g_flushed_flight_seq - headSeq) < 0x8000_0000U) {
            g_flushed_flight_seq = 0;
        }
        if (headSeq == g_flushed_flight_seq) return;
        ensureControlPlaneTablesOnDb(db);
        uint delta = headSeq - g_flushed_flight_seq;
        if (delta > MECH_FLIGHT_RING_CAP) {
            g_flushed_flight_seq = headSeq - cast(uint)MECH_FLIGHT_RING_CAP;
        }

        sqlite3_stmt* st = null;
        enum string insSql = "INSERT INTO fsm_flight_log (seq, ts_ns, wall_time, machine_name, event_kind, from_state, to_state, trigger_tag, fault_code, trigger_val, label) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);";
        if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &st, null) != SQLITE_OK || st is null) {
            atomicOp!"+="(g_flight_sql_error_count, 1UL);
            return;
        }
        scope(exit) sqlite3_finalize(st);

        string wallNow = nowTimeStr();
        uint maxGuard = cast(uint)MECH_FLIGHT_RING_CAP;
        while (g_flushed_flight_seq != headSeq && maxGuard-- > 0) {
            if (g_mech_shm !is shm) break;
            uint nextSeq = g_flushed_flight_seq + 1U;
            FlightEntrySnapshot ev;
            if (shmReadFlightEntry(&shm.flight_ring, nextSeq, ev)) {
                string mName = "";
                if (ev.machine_idx < g_rt_machine_count && g_rt_machines[ev.machine_idx].used) {
                    mName = g_rt_machines[ev.machine_idx].name[0 .. g_rt_machines[ev.machine_idx].nameLen].idup;
                }
                string trigTag = "";
                if (ev.trigger_slot_idx >= 0 && ev.trigger_slot_idx < cast(int)MECH_MAX_GLOBALS) {
                    string f = readFixedStr(shm.globals[ev.trigger_slot_idx].family);
                    string n = readFixedStr(shm.globals[ev.trigger_slot_idx].name);
                    trigTag = (f.length && f != "GENERAL") ? (f ~ "." ~ n) : n;
                }
                string lbl = readFixedStr(ev.label);

                sqlite3_reset(st);
                sqlite3_clear_bindings(st);
                sqlite3_bind_int64(st, 1, cast(long)nextSeq);
                sqlite3_bind_int64(st, 2, cast(long)ev.ts_ns);
                sqlite3_bind_text(st, 3, wallNow.ptr, cast(int)wallNow.length, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, mName.ptr, cast(int)mName.length, SQLITE_TRANSIENT);
                sqlite3_bind_int(st, 5, cast(int)ev.event_kind);
                sqlite3_bind_int(st, 6, ev.from_state);
                sqlite3_bind_int(st, 7, ev.to_state);
                sqlite3_bind_text(st, 8, trigTag.ptr, cast(int)trigTag.length, SQLITE_TRANSIENT);
                sqlite3_bind_int64(st, 9, cast(long)ev.fault_code);
                sqlite3_bind_double(st, 10, isFinite(ev.trigger_val) ? ev.trigger_val : 0.0);
                sqlite3_bind_text(st, 11, lbl.ptr, cast(int)lbl.length, SQLITE_TRANSIENT);
                if (sqlite3_step(st) != SQLITE_DONE) {
                    atomicOp!"+="(g_flight_sql_error_count, 1UL);
                }
            }
            g_flushed_flight_seq = nextSeq;
        }
        execSql(db, "DELETE FROM fsm_flight_log WHERE id NOT IN (SELECT id FROM fsm_flight_log ORDER BY id DESC LIMIT 2000);");
    } catch (Throwable) {
        atomicOp!"+="(g_flight_sql_error_count, 1UL);
    }
}

// ============================================================================
// Rich Live JSON Builders for `:12000` Sequence/Interlock UI & MechScope
// ============================================================================

JSONValue buildControlPlaneLiveStateJson(sqlite3* db) {
    JSONValue root = parseJSON("{}");
    root["ok"] = JSONValue(true);

    bool simOn = false;
    uint tripCount = 0;
    if (g_mech_shm !is null) {
        simOn     = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U;
        tripCount = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.interlock_trip_count);
    }
    root["sim_mode"]             = JSONValue(simOn);
    root["interlock_trip_count"] = JSONValue(cast(long)tripCount);
    {
        import scheduler : g_rt_mem_locked, g_rt_sched_fifo, g_rt_cpu_pinned, g_rt_last_errno, isRequireRtMode;
        import runtime.sandbox_exec : isNativeMemTrapLatched;
        import shm_gvl : isShmDeadWriterFaultLatched;
        root["rt_mem_locked"]              = JSONValue(atomicLoad!(MemoryOrder.acq)(g_rt_mem_locked));
        root["rt_sched_fifo"]              = JSONValue(atomicLoad!(MemoryOrder.acq)(g_rt_sched_fifo));
        root["rt_cpu_pinned"]              = JSONValue(atomicLoad!(MemoryOrder.acq)(g_rt_cpu_pinned));
        root["rt_last_errno"]              = JSONValue(atomicLoad!(MemoryOrder.acq)(g_rt_last_errno));
        root["rt_require_rt"]              = JSONValue(isRequireRtMode());
        root["native_mem_trap_latched"]    = JSONValue(isNativeMemTrapLatched());
        root["shm_dead_writer_fault"]      = JSONValue(isShmDeadWriterFaultLatched());
    }

    // Snapshot runtime live interlock & FSM telemetry under g_cp_lock
    struct LiveIlSnap { string name; bool tripped; bool latched; double actual; }
    LiveIlSnap[string] liveIlMap;

    struct LiveMcSnap { int activeStateId; string activeStateName; uint dwellMs; uint timeoutMs; uint faultCode; }
    LiveMcSnap[string] liveMcMap;

    {
        g_cp_lock.lock();
        scope(exit) g_cp_lock.unlock();
        ulong nowNs = monotonicNs();
        for (uint i = 0; i < g_rt_interlock_count; ++i) {
            const(RtInterlockRow)* r = &g_rt_interlocks[i];
            string nm = r.name[0 .. r.nameLen].idup;
            liveIlMap[nm] = LiveIlSnap(nm, r.currentlyTripped, r.latched, r.lastCauseActual);
        }
        for (uint m = 0; m < g_rt_machine_count; ++m) {
            const(RtFsmMachine)* mc = &g_rt_machines[m];
            if (!mc.used || mc.stateCount == 0) continue;
            string mNm = mc.name[0 .. mc.nameLen].idup;
            const(RtFsmState)* st = &mc.states[mc.activeIdx];
            uint dw = (mc.initialized && nowNs > mc.stateEnteredNs) ? cast(uint)((nowNs - mc.stateEnteredNs) / 1_000_000UL) : 0U;
            liveMcMap[mNm] = LiveMcSnap(st.stateId, st.stateName[0 .. st.stateNameLen].idup, dw, st.timeoutMs, mc.faultCode);
        }
    }

    // Load SQLite configuration rows merged with live status
    JSONValue[] ilArr;
    JSONValue[] mcArr;
    JSONValue[] stArr;
    JSONValue[] trArr;

    if (db !is null) {
        ensureControlPlaneTablesOnDb(db);
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT id, name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message, sort_order FROM safety_interlocks ORDER BY sort_order ASC, id ASC;", -1, &stmt, null) == SQLITE_OK && stmt !is null) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                JSONValue o = parseJSON("{}");
                string nm = colText(stmt, 1);
                o["id"]            = JSONValue(sqlite3_column_int64(stmt, 0));
                o["name"]          = JSONValue(nm);
                o["enabled"]       = JSONValue(sqlite3_column_int(stmt, 2) != 0);
                o["cause_tag"]     = JSONValue(colText(stmt, 3));
                o["cause_op"]      = JSONValue(colText(stmt, 4));
                double cv          = sqlite3_column_double(stmt, 5);
                o["cause_val"]     = JSONValue(isFinite(cv) ? cv : 0.0);
                o["effect_target"] = JSONValue(colText(stmt, 6));
                double sv          = sqlite3_column_double(stmt, 7);
                o["safe_val"]      = JSONValue(isFinite(sv) ? sv : 0.0);
                o["latch_on_trip"] = JSONValue(sqlite3_column_int(stmt, 8) != 0);
                o["message"]       = JSONValue(colText(stmt, 9));
                o["sort_order"]    = JSONValue(sqlite3_column_int(stmt, 10));
                if (auto p = nm in liveIlMap) {
                    o["tripped"]      = JSONValue(p.tripped);
                    o["latched"]      = JSONValue(p.latched);
                    o["cause_actual"] = JSONValue(isFinite(p.actual) ? p.actual : 0.0);
                } else {
                    o["tripped"]      = JSONValue(false);
                    o["latched"]      = JSONValue(false);
                    o["cause_actual"] = JSONValue(0.0);
                }
                ilArr ~= o;
            }
        }

        if (sqlite3_prepare_v2(db, "SELECT name, enabled, task_name, initial_state, fault_state, reset_tag, start_tag, stop_tag, description FROM fsm_machines ORDER BY rowid ASC;", -1, &stmt, null) == SQLITE_OK && stmt !is null) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                JSONValue o = parseJSON("{}");
                string nm = colText(stmt, 0);
                o["name"]          = JSONValue(nm);
                o["enabled"]       = JSONValue(sqlite3_column_int(stmt, 1) != 0);
                o["task_name"]     = JSONValue(colText(stmt, 2));
                o["initial_state"] = JSONValue(colText(stmt, 3));
                o["fault_state"]   = JSONValue(colText(stmt, 4));
                o["reset_tag"]     = JSONValue(colText(stmt, 5));
                o["start_tag"]     = JSONValue(colText(stmt, 6));
                o["stop_tag"]      = JSONValue(colText(stmt, 7));
                o["description"]   = JSONValue(colText(stmt, 8));
                if (auto p = nm in liveMcMap) {
                    o["active_state_id"]   = JSONValue(p.activeStateId);
                    o["active_state_name"] = JSONValue(p.activeStateName);
                    o["dwell_ms"]          = JSONValue(cast(long)p.dwellMs);
                    o["timeout_ms"]        = JSONValue(cast(long)p.timeoutMs);
                    o["fault_code"]        = JSONValue(cast(long)p.faultCode);
                } else {
                    o["active_state_id"]   = JSONValue(0);
                    o["active_state_name"] = JSONValue(colText(stmt, 3));
                    o["dwell_ms"]          = JSONValue(0);
                    o["timeout_ms"]        = JSONValue(0);
                    o["fault_code"]        = JSONValue(0);
                }
                mcArr ~= o;
            }
        }

        if (sqlite3_prepare_v2(db, "SELECT machine_name, state_name, state_id, is_fault_state, entry_actions_json, dwell_min_ms, timeout_ms, timeout_fault_state, timeout_msg FROM fsm_states ORDER BY machine_name ASC, state_id ASC;", -1, &stmt, null) == SQLITE_OK && stmt !is null) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                JSONValue o = parseJSON("{}");
                o["machine_name"]        = JSONValue(colText(stmt, 0));
                o["state_name"]          = JSONValue(colText(stmt, 1));
                o["state_id"]            = JSONValue(sqlite3_column_int(stmt, 2));
                o["is_fault_state"]      = JSONValue(sqlite3_column_int(stmt, 3) != 0);
                string aj                = colText(stmt, 4);
                o["entry_actions_json"]  = JSONValue(aj);
                try { o["entry_actions"] = parseJSON(aj.length ? aj : "[]"); } catch (Exception) { o["entry_actions"] = parseJSON("[]"); }
                o["dwell_min_ms"]        = JSONValue(sqlite3_column_int(stmt, 5));
                o["timeout_ms"]          = JSONValue(sqlite3_column_int(stmt, 6));
                o["timeout_fault_state"] = JSONValue(colText(stmt, 7));
                o["timeout_msg"]         = JSONValue(colText(stmt, 8));
                stArr ~= o;
            }
        }

        if (sqlite3_prepare_v2(db, "SELECT id, machine_name, from_state, priority, cond_tag, cond_op, cond_val, cond2_tag, cond2_op, cond2_val, to_state, note FROM fsm_transitions ORDER BY machine_name ASC, priority ASC, id ASC;", -1, &stmt, null) == SQLITE_OK && stmt !is null) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                JSONValue o = parseJSON("{}");
                o["id"]           = JSONValue(sqlite3_column_int64(stmt, 0));
                o["machine_name"] = JSONValue(colText(stmt, 1));
                o["from_state"]   = JSONValue(colText(stmt, 2));
                o["priority"]     = JSONValue(sqlite3_column_int(stmt, 3));
                o["cond_tag"]     = JSONValue(colText(stmt, 4));
                o["cond_op"]      = JSONValue(colText(stmt, 5));
                double c1v        = sqlite3_column_double(stmt, 6);
                o["cond_val"]     = JSONValue(isFinite(c1v) ? c1v : 0.0);
                o["cond2_tag"]    = JSONValue(colText(stmt, 7));
                o["cond2_op"]     = JSONValue(colText(stmt, 8));
                double c2v        = sqlite3_column_double(stmt, 9);
                o["cond2_val"]    = JSONValue(isFinite(c2v) ? c2v : 0.0);
                o["to_state"]     = JSONValue(colText(stmt, 10));
                o["note"]         = JSONValue(colText(stmt, 11));
                trArr ~= o;
            }
        }
    }

    root["safety_interlocks"] = JSONValue(ilArr);
    root["fsm_machines"]      = JSONValue(mcArr);
    root["fsm_states"]        = JSONValue(stArr);
    root["fsm_transitions"]   = JSONValue(trArr);

    // Live ShmFsmSpotlight banners & ShmFlightRing recent 64 entries directly from /dev/shm/mech_gvl
    JSONValue[] spotArr;
    JSONValue[] flightArr;
    if (g_mech_shm !is null) {
        for (size_t s = 0; s < MECH_MAX_FSM_SPOTLIGHTS; ++s) {
            FsmSpotlightSnapshot sp;
            if (!shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[s], sp) || sp.active == 0U) continue;
            JSONValue so = parseJSON("{}");
            so["slot"]             = JSONValue(cast(long)s);
            so["machine_name"]     = JSONValue(readFixedStr(sp.machine_name));
            so["state_name"]       = JSONValue(readFixedStr(sp.state_name));
            so["state_id"]         = JSONValue(sp.state_id);
            so["mode"]             = JSONValue(cast(long)sp.mode);
            so["dwell_ms"]         = JSONValue(cast(long)sp.dwell_ms);
            so["timeout_ms"]       = JSONValue(cast(long)sp.timeout_ms);
            so["blocker_slot_idx"] = JSONValue(sp.blocker_slot_idx);
            so["compare_op"]       = JSONValue(compareOpSymbolNogc(sp.compare_op).idup);
            so["expected_val"]     = JSONValue(isFinite(sp.expected_val) ? sp.expected_val : 0.0);
            so["actual_val"]       = JSONValue(isFinite(sp.actual_val) ? sp.actual_val : 0.0);
            so["fault_code"]       = JSONValue(cast(long)sp.fault_code);
            so["banner_text"]      = JSONValue(readFixedStr(sp.banner_text));
            spotArr ~= so;
        }

        uint head = atomicLoad!(MemoryOrder.acq)(g_mech_shm.flight_ring.head_seq);
        uint countEv = head < MECH_FLIGHT_RING_CAP ? head : cast(uint)MECH_FLIGHT_RING_CAP;
        if (countEv > 64U) countEv = 64U;
        for (uint k = 0; k < countEv; ++k) {
            uint seqNum = head - k;
            FlightEntrySnapshot ev;
            if (!shmReadFlightEntry(&g_mech_shm.flight_ring, seqNum, ev)) continue;
            JSONValue eo = parseJSON("{}");
            eo["seq"]              = JSONValue(cast(long)seqNum);
            eo["ts_ns"]            = JSONValue(cast(long)ev.ts_ns);
            eo["machine_idx"]      = JSONValue(cast(long)ev.machine_idx);
            eo["event_kind"]       = JSONValue(cast(long)ev.event_kind);
            string kindStr = "TRANSITION";
            if (ev.event_kind == FLIGHT_EVT_TIMEOUT_FAULT)  kindStr = "TIMEOUT_FAULT";
            else if (ev.event_kind == FLIGHT_EVT_INTERLOCK_TRIP) kindStr = "INTERLOCK_TRIP";
            else if (ev.event_kind == FLIGHT_EVT_SIM_TOGGLE)     kindStr = "SIM_TOGGLE";
            eo["event_kind_label"] = JSONValue(kindStr);
            eo["from_state"]       = JSONValue(ev.from_state);
            eo["to_state"]         = JSONValue(ev.to_state);
            eo["trigger_slot_idx"] = JSONValue(ev.trigger_slot_idx);
            string trigTag = "";
            if (ev.trigger_slot_idx >= 0 && ev.trigger_slot_idx < cast(int)MECH_MAX_GLOBALS) {
                string f = readFixedStr(g_mech_shm.globals[ev.trigger_slot_idx].family);
                string n = readFixedStr(g_mech_shm.globals[ev.trigger_slot_idx].name);
                trigTag = (f.length && f != "GENERAL") ? (f ~ "." ~ n) : n;
            }
            eo["trigger_tag"]      = JSONValue(trigTag);
            eo["fault_code"]       = JSONValue(cast(long)ev.fault_code);
            eo["trigger_val"]      = JSONValue(isFinite(ev.trigger_val) ? ev.trigger_val : 0.0);
            eo["label"]            = JSONValue(readFixedStr(ev.label));
            flightArr ~= eo;
        }
    }
    if (flightArr.length == 0 && db !is null) {
        sqlite3_stmt* fst = null;
        if (sqlite3_prepare_v2(db, "SELECT seq, ts_ns, wall_time, machine_name, event_kind, from_state, to_state, trigger_tag, fault_code, trigger_val, label FROM fsm_flight_log ORDER BY id DESC LIMIT 64;", -1, &fst, null) == SQLITE_OK && fst !is null) {
            scope(exit) sqlite3_finalize(fst);
            while (sqlite3_step(fst) == SQLITE_ROW) {
                JSONValue eo = parseJSON("{}");
                eo["seq"]         = JSONValue(sqlite3_column_int64(fst, 0));
                eo["ts_ns"]       = JSONValue(sqlite3_column_int64(fst, 1));
                eo["wall_time"]   = JSONValue(colText(fst, 2));
                eo["machine_name"]= JSONValue(colText(fst, 3));
                int ek            = sqlite3_column_int(fst, 4);
                eo["event_kind"]  = JSONValue(ek);
                string kindStr = "TRANSITION";
                if (ek == FLIGHT_EVT_TIMEOUT_FAULT)  kindStr = "TIMEOUT_FAULT";
                else if (ek == FLIGHT_EVT_INTERLOCK_TRIP) kindStr = "INTERLOCK_TRIP";
                else if (ek == FLIGHT_EVT_SIM_TOGGLE)     kindStr = "SIM_TOGGLE";
                eo["event_kind_label"] = JSONValue(kindStr);
                eo["from_state"]  = JSONValue(sqlite3_column_int(fst, 5));
                eo["to_state"]    = JSONValue(sqlite3_column_int(fst, 6));
                eo["trigger_tag"] = JSONValue(colText(fst, 7));
                eo["fault_code"]  = JSONValue(sqlite3_column_int64(fst, 8));
                double tv         = sqlite3_column_double(fst, 9);
                eo["trigger_val"] = JSONValue(isFinite(tv) ? tv : 0.0);
                eo["label"]       = JSONValue(colText(fst, 10));
                flightArr ~= eo;
            }
        }
    }
    root["spotlights"]    = JSONValue(spotArr);
    root["flight_events"] = JSONValue(flightArr);
    root["fsm_flight_log_sql_errors"] = JSONValue(cast(long)atomicLoad!(MemoryOrder.acq)(g_flight_sql_error_count));
    return root;
}

// ============================================================================
// MechScope Configuration, Arming & Ordered Waveform Snapshot JSON
// ============================================================================

JSONValue configureMechScope(JSONValue bodyJson, out string errMsg) {
    errMsg = "";
    if (g_mech_shm is null) {
        errMsg = "Shared memory backplane unavailable";
        return parseJSON(`{"ok":false}`);
    }
    ShmMechScope* sc = &g_mech_shm.mech_scope;

    if ("trigger_mode" in bodyJson) {
        auto tm = bodyJson["trigger_mode"];
        uint mVal = SCOPE_TRIG_FREE_RUN;
        if (tm.type == JSONType.integer) mVal = cast(uint)tm.integer;
        else if (tm.type == JSONType.string) {
            string s = tm.str.strip().toUpper();
            if (s == "NORMAL")      mVal = SCOPE_TRIG_NORMAL;
            else if (s == "SINGLE") mVal = SCOPE_TRIG_SINGLE;
            else                    mVal = SCOPE_TRIG_FREE_RUN;
        }
        if (mVal > SCOPE_TRIG_SINGLE) mVal = SCOPE_TRIG_SINGLE;
        sc.trigger_mode = mVal;
    }

    if ("trigger_edge" in bodyJson) {
        auto te = bodyJson["trigger_edge"];
        uint eVal = SCOPE_EDGE_RISING;
        if (te.type == JSONType.integer) eVal = cast(uint)te.integer;
        else if (te.type == JSONType.string) {
            string s = te.str.strip().toUpper();
            if (s == "FALLING")       eVal = SCOPE_EDGE_FALLING;
            else if (s == "ABOVE")    eVal = SCOPE_EDGE_ABOVE;
            else if (s == "BELOW")    eVal = SCOPE_EDGE_BELOW;
            else if (s == "ON_FAULT") eVal = SCOPE_EDGE_ON_FAULT;
            else                      eVal = SCOPE_EDGE_RISING;
        }
        if (eVal > SCOPE_EDGE_ON_FAULT) eVal = SCOPE_EDGE_ON_FAULT;
        sc.trigger_edge = eVal;
    }

    if ("trigger_chan" in bodyJson && bodyJson["trigger_chan"].type == JSONType.integer) {
        int ch = cast(int)bodyJson["trigger_chan"].integer;
        if (ch < 0) ch = 0;
        if (ch >= cast(int)MECH_SCOPE_CHANNELS) ch = cast(int)MECH_SCOPE_CHANNELS - 1;
        sc.trigger_chan = ch;
    }

    if ("trigger_level" in bodyJson) {
        auto tl = bodyJson["trigger_level"];
        double lv = 0.0;
        if (tl.type == JSONType.float_) lv = tl.floating;
        else if (tl.type == JSONType.integer) lv = cast(double)tl.integer;
        sc.trigger_level = isFinite(lv) ? lv : 0.0;
    }

    if ("pre_trigger_pct" in bodyJson && bodyJson["pre_trigger_pct"].type == JSONType.integer) {
        int pct = cast(int)bodyJson["pre_trigger_pct"].integer;
        if (pct < 10) pct = 10;
        if (pct > 90) pct = 90;
        sc.pre_trigger_pct = cast(uint)pct;
    } else if (sc.pre_trigger_pct < 10U || sc.pre_trigger_pct > 90U) {
        sc.pre_trigger_pct = 50U;
    }

    if ("decimate" in bodyJson && bodyJson["decimate"].type == JSONType.integer) {
        int dec = cast(int)bodyJson["decimate"].integer;
        if (dec < 1) dec = 1;
        if (dec > 100) dec = 100;
        sc.decimate = cast(uint)dec;
    } else if (sc.decimate < 1U || sc.decimate > 100U) {
        sc.decimate = 1U;
    }

    if ("channels" in bodyJson && bodyJson["channels"].type == JSONType.array) {
        auto arr = bodyJson["channels"].array;
        g_scope_lock.lock();
        scope(exit) g_scope_lock.unlock();
        for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
            if (c < arr.length) {
                if (arr[c].type == JSONType.string) {
                    string t = arr[c].str.strip();
                    g_scope_chan_tags[c]     = t;
                    g_scope_chan_tag_lens[c] = copyBufStr(g_scope_chan_tag_bufs[c], t);
                    sc.slot_indices[c]       = t.length > 0 ? getGlobalSlotIndex(t) : -1;
                } else if (arr[c].type == JSONType.integer) {
                    int idx = cast(int)arr[c].integer;
                    g_scope_chan_tags[c]     = "";
                    g_scope_chan_tag_lens[c] = 0;
                    memset(g_scope_chan_tag_bufs[c].ptr, 0, g_scope_chan_tag_bufs[c].length);
                    sc.slot_indices[c] = (idx >= 0 && idx < cast(int)MECH_MAX_GLOBALS) ? idx : -1;
                } else {
                    g_scope_chan_tags[c]     = "";
                    g_scope_chan_tag_lens[c] = 0;
                    memset(g_scope_chan_tag_bufs[c].ptr, 0, g_scope_chan_tag_bufs[c].length);
                    sc.slot_indices[c]       = -1;
                }
            } else {
                g_scope_chan_tags[c]     = "";
                g_scope_chan_tag_lens[c] = 0;
                memset(g_scope_chan_tag_bufs[c].ptr, 0, g_scope_chan_tag_bufs[c].length);
                sc.slot_indices[c]       = -1;
            }
        }
        g_scope_resolved_schema_gen = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.schema_gen);
    } else if ("slot_indices" in bodyJson && bodyJson["slot_indices"].type == JSONType.array) {
        auto arr = bodyJson["slot_indices"].array;
        g_scope_lock.lock();
        scope(exit) g_scope_lock.unlock();
        for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
            g_scope_chan_tags[c]     = "";
            g_scope_chan_tag_lens[c] = 0;
            memset(g_scope_chan_tag_bufs[c].ptr, 0, g_scope_chan_tag_bufs[c].length);
            if (c < arr.length && arr[c].type == JSONType.integer) {
                int idx = cast(int)arr[c].integer;
                sc.slot_indices[c] = (idx >= 0 && idx < cast(int)MECH_MAX_GLOBALS) ? idx : -1;
            } else {
                sc.slot_indices[c] = -1;
            }
        }
        g_scope_resolved_schema_gen = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.schema_gen);
    }

    if ("armed" in bodyJson) {
        bool arm = (bodyJson["armed"].type == JSONType.true_) ||
                   (bodyJson["armed"].type == JSONType.integer && bodyJson["armed"].integer != 0);
        sc.armed = arm ? 1U : 0U;
    }

    atomicOp!"+="(sc.cfg_gen, 1U);
    return buildMechScopeConfigJson();
}

JSONValue armMechScope(bool arm, bool forceTrigger = false) {
    if (g_mech_shm is null) return parseJSON(`{"ok":false,"error":"SHM unavailable"}`);
    ShmMechScope* sc = &g_mech_shm.mech_scope;
    if (sc.decimate < 1U || sc.decimate > 100U) sc.decimate = 1U;
    if (sc.pre_trigger_pct < 10U || sc.pre_trigger_pct > 90U) sc.pre_trigger_pct = 50U;
    sc.armed = arm ? 1U : 0U;
    if (arm) {
        g_scope_rt.hasNormalCapture = false;
        atomicOp!"+="(sc.cfg_gen, 1U);
    }
    if (forceTrigger) {
        atomicStore!(MemoryOrder.rel)(g_scope_rt.forceTrigReq, 1U);
    }
    return buildMechScopeConfigJson();
}

/// Auto-initialize MechScope to Free Run (`0`) with CH 0 bound to the first available dynamic
/// signal (`MOTION.AXIS0.ActualPos` -> `MOTION.ECAT.Heartbeat` -> `SYSTEM.plc_ready`) and
/// CH 1..7 set to `-1` (unassigned) whenever no user scope config has been saved (`cfg_gen == 0`).
void ensureDefaultMechScopeChannel() nothrow {
    if (g_mech_shm is null) return;
    ShmMechScope* sc = &g_mech_shm.mech_scope;
    if (atomicLoad!(MemoryOrder.acq)(sc.cfg_gen) != 0U) return;

    string bestTag = "";
    int bestSlot = -1;
    try {
        int sMot0 = getGlobalSlotIndex("MOTION.AXIS0.ActualPos");
        if (sMot0 >= 0) {
            bestSlot = sMot0;
            bestTag  = "MOTION.AXIS0.ActualPos";
        }
        if (bestSlot < 0) {
            uint cnt = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.num_globals);
            if (cnt > MECH_MAX_GLOBALS) cnt = cast(uint)MECH_MAX_GLOBALS;
            for (uint i = 0; i < cnt; ++i) {
                string f = readFixedStr(g_mech_shm.globals[i].family);
                string n = readFixedStr(g_mech_shm.globals[i].name);
                if (f == "AXIS" && n.length > 10 && n[$ - 10 .. $] == ".ActualPos") {
                    bestSlot = cast(int)i;
                    bestTag  = "AXIS." ~ n;
                    break;
                }
            }
        }
        if (bestSlot < 0) {
            int sHb = getGlobalSlotIndex("MOTION.ECAT.Heartbeat");
            if (sHb >= 0) {
                bestSlot = sHb;
                bestTag  = "MOTION.ECAT.Heartbeat";
            }
        }
        if (bestSlot < 0) {
            int sRdy = getGlobalSlotIndex("SYSTEM.plc_ready");
            if (sRdy >= 0) {
                bestSlot = sRdy;
                bestTag  = "SYSTEM.plc_ready";
            }
        }
    } catch (Throwable) {}

    g_scope_lock.lock();
    scope(exit) g_scope_lock.unlock();
    if (atomicLoad!(MemoryOrder.acq)(sc.cfg_gen) != 0U) return;

    sc.trigger_mode = SCOPE_TRIG_FREE_RUN;
    sc.armed        = 1U;
    if (sc.pre_trigger_pct < 10U || sc.pre_trigger_pct > 90U) sc.pre_trigger_pct = 50U;
    if (sc.decimate < 1U || sc.decimate > 100U) sc.decimate = 1U;

    sc.slot_indices[0]       = bestSlot;
    g_scope_chan_tags[0]     = bestTag;
    g_scope_chan_tag_lens[0] = copyBufStr(g_scope_chan_tag_bufs[0], bestTag);
    for (size_t c = 1; c < MECH_SCOPE_CHANNELS; ++c) {
        sc.slot_indices[c]       = -1;
        g_scope_chan_tags[c]     = "";
        g_scope_chan_tag_lens[c] = 0;
        memset(g_scope_chan_tag_bufs[c].ptr, 0, g_scope_chan_tag_bufs[c].length);
    }
    g_scope_resolved_schema_gen = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.schema_gen);
}

JSONValue buildMechScopeConfigJson() {
    JSONValue r = parseJSON("{}");
    if (g_mech_shm is null) {
        r["ok"] = JSONValue(false);
        return r;
    }
    ensureDefaultMechScopeChannel();
    ShmMechScope* sc = &g_mech_shm.mech_scope;
    r["ok"]              = JSONValue(true);
    r["cfg_gen"]         = JSONValue(cast(long)atomicLoad!(MemoryOrder.acq)(sc.cfg_gen));
    r["armed"]           = JSONValue(sc.armed != 0U);
    r["state"]           = JSONValue(cast(long)atomicLoad!(MemoryOrder.acq)(sc.state));
    r["trigger_mode"]    = JSONValue(cast(long)sc.trigger_mode);
    r["trigger_edge"]    = JSONValue(cast(long)sc.trigger_edge);
    r["trigger_chan"]    = JSONValue(sc.trigger_chan);
    r["trigger_level"]   = JSONValue(isFinite(sc.trigger_level) ? sc.trigger_level : 0.0);
    r["pre_trigger_pct"] = JSONValue(cast(long)(sc.pre_trigger_pct > 0 ? sc.pre_trigger_pct : 50U));
    r["decimate"]        = JSONValue(cast(long)(sc.decimate > 0 ? sc.decimate : 1U));
    JSONValue[] slots;
    JSONValue[] tags;
    for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
        int sIdx = sc.slot_indices[c];
        slots ~= JSONValue(sIdx);
        string tName = g_scope_chan_tags[c];
        if (tName.length == 0 && sIdx >= 0 && sIdx < cast(int)MECH_MAX_GLOBALS) {
            string f = readFixedStr(g_mech_shm.globals[sIdx].family);
            string n = readFixedStr(g_mech_shm.globals[sIdx].name);
            tName = (f.length && f != "GENERAL") ? (f ~ "." ~ n) : n;
        }
        tags ~= JSONValue(tName);
    }
    r["slot_indices"] = JSONValue(slots);
    r["channels"]     = JSONValue(tags);
    return r;
}

JSONValue buildMechScopeSnapshotJson(int maxPoints = 4096, string sinceToken = "") {
    JSONValue r = parseJSON("{}");
    if (g_mech_shm is null) {
        r["ok"] = JSONValue(false);
        return r;
    }
    ensureDefaultMechScopeChannel();
    ShmMechScope* sc = &g_mech_shm.mech_scope;

    // Tear-free snapshot copy under g_scope_lock (< 20 us memcpy, never formatting JSON under RT lock!)
    uint cfgGen, st, wIdx, tIdx, decim, prePct, trigMode, trigEdge;
    int  trigChan;
    bool armed;
    double trigLevel;
    ulong totalSamp, trigTsNs;
    int[MECH_SCOPE_CHANNELS] snapSlotIndices;
    float[][MECH_SCOPE_CHANNELS] chBufs;
    size_t allocCap = (maxPoints > 64 && cast(size_t)maxPoints < MECH_SCOPE_SAMPLES)
        ? cast(size_t)maxPoints
        : MECH_SCOPE_SAMPLES;
    for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
        chBufs[c] = new float[](allocCap);
    }
    size_t validLen = 0;
    uint startIdx = 0;

    {
        g_scope_lock.lock();
        scope(exit) g_scope_lock.unlock();

        cfgGen   = atomicLoad!(MemoryOrder.acq)(sc.cfg_gen);
        st       = atomicLoad!(MemoryOrder.acq)(sc.state);
        bool useNorm = (sc.trigger_mode == SCOPE_TRIG_NORMAL && g_scope_rt.hasNormalCapture);
        if (useNorm) st = SCOPE_STATE_CAPTURED;

        armed     = (sc.armed != 0U);
        trigMode  = sc.trigger_mode;
        trigEdge  = sc.trigger_edge;
        trigChan  = sc.trigger_chan;
        trigLevel = sc.trigger_level;
        wIdx      = useNorm ? g_scope_rt.normWriteIdx    : (atomicLoad!(MemoryOrder.acq)(sc.write_idx) & (MECH_SCOPE_SAMPLES - 1U));
        tIdx      = useNorm ? g_scope_rt.normTrigIdx     : (atomicLoad!(MemoryOrder.acq)(sc.trig_idx)  & (MECH_SCOPE_SAMPLES - 1U));
        totalSamp = useNorm ? g_scope_rt.normSampleCount : sc.sample_count;
        trigTsNs  = useNorm ? g_scope_rt.normTrigTsNs    : sc.trig_ts_ns;
        decim     = useNorm ? g_scope_rt.normDecimate    : (sc.decimate >= 1U ? sc.decimate : 1U);
        prePct    = useNorm ? g_scope_rt.normPrePct      : (sc.pre_trigger_pct >= 10U ? sc.pre_trigger_pct : 50U);

        char[96] tokBuf = 0;
        int tokLen = snprintf(tokBuf.ptr, tokBuf.length, "%u:%u:%llu:%llu",
            cfgGen, st, cast(ulong)totalSamp, cast(ulong)trigTsNs);
        const(char)[] curTokSlice = tokLen > 0 ? tokBuf[0 .. cast(size_t)tokLen] : "";
        if (sinceToken.length > 0 && curTokSlice == sinceToken) {
            r["ok"]           = JSONValue(true);
            r["unchanged"]    = JSONValue(true);
            r["sync_token"]   = JSONValue(sinceToken);
            r["state"]        = JSONValue(cast(long)st);
            r["armed"]        = JSONValue(armed);
            r["sample_count"] = JSONValue(cast(long)totalSamp);
            r["trig_ts_ns"]   = JSONValue(cast(long)trigTsNs);
            return r;
        }

        validLen = totalSamp < MECH_SCOPE_SAMPLES ? cast(size_t)totalSamp : MECH_SCOPE_SAMPLES;
        if (validLen > allocCap) validLen = allocCap;
        startIdx = (totalSamp >= MECH_SCOPE_SAMPLES)
            ? ((wIdx + cast(uint)(MECH_SCOPE_SAMPLES - validLen)) & (MECH_SCOPE_SAMPLES - 1U))
            : 0U;

        for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
            int sIdx = useNorm ? g_scope_rt.normSlotIndices[c] : sc.slot_indices[c];
            snapSlotIndices[c] = sIdx;
            if (sIdx >= 0 && validLen > 0) {
                const(float)* srcPtr = useNorm ? g_scope_rt.normSamples[c].ptr : sc.samples[c].ptr;
                for (size_t k = 0; k < validLen; ++k) {
                    uint rIdx = (startIdx + cast(uint)k) & (MECH_SCOPE_SAMPLES - 1U);
                    chBufs[c][k] = srcPtr[rIdx];
                }
            }
            chBufs[c] = chBufs[c][0 .. (sIdx >= 0 ? validLen : 0)];
        }
    }

    string syncToken = format("%u:%u:%u:%u", cfgGen, st, cast(ulong)totalSamp, cast(ulong)trigTsNs);
    int trigOffsetInOut = -1;
    if (validLen > 0) {
        uint rel = (tIdx - startIdx) & (MECH_SCOPE_SAMPLES - 1U);
        if (rel < validLen) trigOffsetInOut = cast(int)rel;
    }

    r["ok"]              = JSONValue(true);
    r["unchanged"]       = JSONValue(false);
    r["sync_token"]      = JSONValue(syncToken);
    r["state"]           = JSONValue(cast(long)st);
    r["armed"]           = JSONValue(armed);
    r["trigger_mode"]    = JSONValue(cast(long)trigMode);
    r["trigger_edge"]    = JSONValue(cast(long)trigEdge);
    r["trigger_chan"]    = JSONValue(trigChan);
    r["trigger_level"]   = JSONValue(isFinite(trigLevel) ? trigLevel : 0.0);
    r["pre_trigger_pct"] = JSONValue(cast(long)prePct);
    r["decimate"]        = JSONValue(cast(long)decim);
    r["sample_rate_hz"]  = JSONValue(1000.0 / cast(double)decim);
    r["dt_ms"]           = JSONValue(cast(double)decim);
    r["sample_count"]    = JSONValue(cast(long)totalSamp);
    r["window_samples"]  = JSONValue(cast(long)validLen);
    r["trig_offset_idx"] = JSONValue(trigOffsetInOut);
    r["trig_ts_ns"]      = JSONValue(cast(long)trigTsNs);

    JSONValue[] chList;
    for (size_t c = 0; c < MECH_SCOPE_CHANNELS; ++c) {
        int sIdx = snapSlotIndices[c];
        JSONValue co = parseJSON("{}");
        co["channel"]  = JSONValue(cast(long)c);
        co["slot_idx"] = JSONValue(sIdx);
        string tName = g_scope_chan_tags[c];
        if (tName.length == 0 && sIdx >= 0 && sIdx < cast(int)MECH_MAX_GLOBALS) {
            string f = readFixedStr(g_mech_shm.globals[sIdx].family);
            string n = readFixedStr(g_mech_shm.globals[sIdx].name);
            tName = (f.length && f != "GENERAL") ? (f ~ "." ~ n) : n;
        }
        co["tag"] = JSONValue(tName);

        JSONValue[] dataArr;
        if (sIdx >= 0 && chBufs[c].length > 0) {
            dataArr.length = chBufs[c].length;
            for (size_t k = 0; k < chBufs[c].length; ++k) {
                float fv  = chBufs[c][k];
                double dv = isFinite(fv) ? cast(double)fv : 0.0;
                dataArr[k] = JSONValue(dv);
            }
        }
        co["samples"] = JSONValue(dataArr);
        chList ~= co;
    }
    r["waveforms"] = JSONValue(chList);
    return r;
}
