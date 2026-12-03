module runtime.equipment_bundles;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicFence, MemoryOrder;
import core.volatile : volatileLoad;
import core.stdc.math : fabs, llround;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset, strlen;
import std.conv : to;
import std.format : format;
import std.json;
import std.math : isFinite;
import std.string : strip, toUpper, toLower, toStringz;

import shm_layout;
import shm_gvl;
import storage.schema_migrate : g_db, g_db_mutex, execSql, colText, g_families, FamilyDef;
import runtime.so_compiler : g_block_mutex;
import runtime.sdk_codegen : sanitizeFamilyIdent;
import runtime.rt_sync : RtPiMutex;

// ============================================================================
// Wave 2.3: Deterministic 1 kHz Equipment Object Bundles Engine
//   - CYLINDER   -> g.CYL.<NAME>.*   (SINGLE_SOLENOID | DOUBLE_SOLENOID)
//   - PRIMEMOVER -> g.MOVER.<NAME>.* (IC_ENGINE [Honda iGX800] | VFD_MOTOR)
//   - LOOP       -> g.LOOP.<NAME>.*  (SSR_PWM_DO | ANALOG_AO)
// Strictly @nogc nothrow inside bundleSupervisorIngress / bundleSupervisorEgress.
// ============================================================================

enum size_t MECH_MAX_EQUIPMENT_BUNDLES = 64;

enum BundleKind : ubyte {
    Cylinder   = 0,
    PrimeMover = 1,
    Loop       = 2,
}

enum CylSubMode : ubyte {
    SingleSolenoid = 0,
    DoubleSolenoid = 1,
}

enum CylSafeState : ubyte {
    Retract = 0,
    Release = 1,
    Hold    = 2,
}

enum MoverSubMode : ubyte {
    IcEngine = 0,
    VfdMotor = 1,
}

enum MoverState : int {
    Off      = 0,
    PreStart = 1,
    Cranking = 2,
    Warmup   = 3,
    Running  = 4,
    Cooldown = 5,
    Fault    = 6,
}

enum LoopSubMode : ubyte {
    SsrPwmDo = 0,
    AnalogAo = 1,
}

enum int CYL_FAULT_DUAL_SENSOR     = 1;
enum int CYL_FAULT_EXTEND_TIMEOUT  = 2;
enum int CYL_FAULT_RETRACT_TIMEOUT = 3;
enum int CYL_FAULT_PERMISSIVE_LOST = 4;

enum int MOVER_FAULT_LOW_OIL       = 10;
enum int MOVER_FAULT_OVERTEMP      = 11;
enum int MOVER_FAULT_CRANK_NOSTART = 12;
enum int MOVER_FAULT_EXT_DRIVE     = 13;
enum int MOVER_FAULT_RPM_STALE     = 14;

enum int LOOP_FAULT_SENSOR         = 20;
enum int LOOP_FAULT_HIGH_LIMIT     = 21;

static immutable string[9] CYL_BLACKBOARD_SUFFIXES = [
    "CmdExtend", "CmdRetract", "FaultReset",
    "IsExtended", "IsRetracted", "IsMoving", "StrokeMs", "Fault", "FaultCode"
];

static immutable string[9] MOVER_BLACKBOARD_SUFFIXES = [
    "CmdRun", "TargetRpm", "FaultReset",
    "State", "ActualRpm", "AtSpeed", "Temp", "Fault", "FaultCode"
];

static immutable string[11] LOOP_BLACKBOARD_SUFFIXES = [
    "Enable", "Setpoint", "Kp", "Ki", "Kd", "FaultReset",
    "ActualPv", "OutputPct", "InBand", "Fault", "FaultCode"
];

struct EquipmentBundleRow {
    long   id          = 0;
    string bundle_name = "";
    string bundle_kind = "CYLINDER";
    string sub_mode    = "";
    string sheet_name  = "Main Sheet";
    double canvas_x    = 760.0;
    double canvas_y    = 140.0;
    string pins_json   = "{}";
    string params_json = "{}";
    int    enabled     = 1;
    string owner_block = "";
}

string sanitizeOwnerBlockIdent(string raw) pure nothrow @safe {
    size_t a = 0, b = raw.length;
    while (a < b && (raw[a] == ' ' || raw[a] == '\t' || raw[a] == '\r' || raw[a] == '\n')) ++a;
    while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t' || raw[b - 1] == '\r' || raw[b - 1] == '\n')) --b;
    string s = raw[a .. b];
    if (s.length >= 6) {
        char[6] up6;
        foreach (i; 0 .. 6) up6[i] = (s[i] >= 'a' && s[i] <= 'z') ? cast(char)(s[i] - 32) : s[i];
        if (up6 == "BLOCK:") s = s[6 .. $];
    }
    if (s == "ANY" || s == "any" || s == "NONE" || s == "none" || s == "*") return "";
    char[] buf;
    foreach (char c; s) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        } else if (c == '-' || c == ' ') {
            buf ~= '_';
        }
    }
    return buf.idup;
}

string normalizeCylinderAliasPair(string raw) pure nothrow @safe {
    char[] up;
    foreach (char c; raw) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (c == '-' || c == '/') up ~= '_';
        else if (c >= 'a' && c <= 'z') up ~= cast(char)(c - 32);
        else up ~= c;
    }
    string u = up.idup;
    if (u == "OPEN_CLOSE" || u == "OPENCLOSE")     return "OPEN_CLOSE";
    if (u == "LOCK_UNLOCK" || u == "LOCKUNLOCK")   return "LOCK_UNLOCK";
    if (u == "CLAMP_UNCLAMP" || u == "CLAMPUNCLAMP") return "CLAMP_UNCLAMP";
    return "NONE";
}

void extractCylinderAliasConfig(string paramsJson, out string outAliasPair, out bool outExtendIsPrimary) {
    outAliasPair       = "NONE";
    outExtendIsPrimary = true;
    if (paramsJson.strip().length == 0) return;
    try {
        auto p = parseJSON(paramsJson);
        if (p.type == JSONType.object) {
            outAliasPair       = normalizeCylinderAliasPair(ebJsonStr(p, "alias_pair", "NONE"));
            outExtendIsPrimary = ebJsonBool(p, "extend_is_primary", true);
        }
    } catch (Exception) {}
}

struct BundlePinFixed {
    char[80] tagRef = 0;
    size_t   tagLen = 0;
    bool     invert = false;
    int      slot   = -1;
}

struct EquipmentBundleFixed {
    char[48]   name    = 0;
    size_t     nameLen = 0;
    BundleKind kind    = BundleKind.Cylinder;
    ubyte      subMode = 0;
    bool       enabled = true;

    // Cylinder parameters
    bool         cylHoldCoil       = true;
    int          cylPulseMs        = 250;
    int          cylStrokeTimeoutMs= 3000;
    int          cylConfirmDwellMs = 250;
    CylSafeState cylSafeState      = CylSafeState.Retract;
    int          cylSimStrokeMs    = 250;

    // PrimeMover parameters (Honda iGX800 defaults)
    double moverCrankDisengageRpm = 650.0;
    int    moverPreStartMs        = 300;
    int    moverMaxCrankMs        = 4000;
    double moverIdleRpm           = 1400.0;
    double moverMinRpm            = 1400.0;
    double moverMaxRpm            = 3600.0;
    int    moverWarmupMs          = 1000;
    int    moverOilGraceMs        = 1500;
    int    moverCooldownMs        = 0;
    double moverMaxTemp           = 125.0;
    double moverRpmBandTol        = 75.0;
    double moverSlewRpmPerSec     = 2500.0;
    int    moverRunConfirmMs      = 500;

    // Loop parameters
    int    loopSampleMs       = 50;
    int    loopPwmPeriodMs    = 1000;
    double loopBandTol        = 1.0;
    double loopSensorMinFault = -50.0;
    double loopSensorMaxFault = 600.0;
    double loopHighLimitTrip  = 500.0;
    double loopOutMin         = 0.0;
    double loopOutMax         = 100.0;
    bool   loopReverseActing  = false;
}

struct SupervisedBundle {
    EquipmentBundleFixed cfg;
    uint                 resolvedSchemaGen = uint.max;
    const(void)*         resolvedShmPtr    = null;

    // Hardware Pin Slots (max 7 pins across any bundle kind)
    // Cylinder:   0=extend_do, 1=retract_do, 2=extended_di, 3=retracted_di, 4=permissive_di
    // PrimeMover: 0=run_do, 1=crank_do, 2=rpm_cmd_out, 3=rpm_actual_in, 4=oil_ok_di, 5=temp_in, 6=fault_di
    // Loop:       0=pv_in, 1=mv_out_ao, 2=ssr_out_do, 3=enable_di
    BundlePinFixed[7] pins;

    // Published GVL Blackboard Slots
    // Cylinder:   0=CmdExtend, 1=CmdRetract, 2=FaultReset, 3=IsExtended, 4=IsRetracted, 5=IsMoving, 6=StrokeMs, 7=Fault, 8=FaultCode
    // PrimeMover: 0=CmdRun, 1=TargetRpm, 2=FaultReset, 3=State, 4=ActualRpm, 5=AtSpeed, 6=Temp, 7=Fault, 8=FaultCode
    // Loop:       0=Enable, 1=Setpoint, 2=Kp, 3=Ki, 4=Kd, 5=FaultReset, 6=ActualPv, 7=OutputPct, 8=InBand, 9=Fault, 10=FaultCode
    int[12] gvlSlots = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1];

    // Shared Fault State
    bool prevFaultReset = false;
    int  faultCode      = 0;

    // Cylinder Runtime State
    int   cylActiveDir    = 0;   // +1 extending/extended, -1 retracting/retracted, 0 idle/released
    bool  cylConfirmed    = false;
    ulong cylMoveStartNs  = 0;
    long  cylLastStrokeMs = 0;
    bool  cylLastExtCoil  = false;
    bool  cylLastRetCoil  = false;

    // PrimeMover Runtime State
    MoverState moverState          = MoverState.Off;
    bool       moverPrevCmdRun     = false;
    ulong      moverStateStartNs   = 0;
    ulong      moverFireStartNs    = 0;
    ulong      moverLastStepNs     = 0;
    bool       moverSawOilHealthy  = false;
    double     moverCurrentCmdRpm  = 0.0;

    // Loop Runtime State
    bool   loopPrevEnable       = false;
    ulong  loopLastSampleNs     = 0;
    ulong  loopPwmWindowStartNs = 0;
    double loopIntegral         = 0.0;
    double loopPrevPv           = 0.0;
    bool   loopHasPrevPv        = false;
    double loopOutputPct        = 0.0;
}

struct BundleSimPinSnap {
    char[80] tagRef = 0;
    size_t   tagLen = 0;
    bool     invert = false;
}

struct EquipmentBundleSimSnap {
    bool                 used            = false;
    BundleKind           kind            = BundleKind.Cylinder;
    ubyte                subMode         = 0;
    char[48]             name            = 0;
    size_t               nameLen         = 0;
    BundleSimPinSnap[7]  pins;
    int                  cylSimStrokeMs  = 250;
    double               moverIdleRpm    = 1400.0;
    double               moverMinRpm     = 1400.0;
    double               moverMaxRpm     = 3600.0;
    double               moverSlewRpmSec = 2500.0;
    bool                 loopReverse     = false;
}

private __gshared RtPiMutex g_bundle_mutex;
private __gshared SupervisedBundle[MECH_MAX_EQUIPMENT_BUNDLES] g_bundles;
private __gshared uint g_bundle_count = 0;

private shared uint g_bundle_sim_seq = 0;
private __gshared EquipmentBundleSimSnap[MECH_MAX_EQUIPMENT_BUNDLES] g_bundle_sim_snaps;

void initEquipmentBundlesSync() nothrow @nogc {
    g_bundle_mutex.initialize(false);
}

bool bundleLockHasPrioInherit() nothrow @nogc {
    return g_bundle_mutex.hasPriorityInheritance();
}

uint readEquipmentBundleSimSnapsNogc(ref EquipmentBundleSimSnap[MECH_MAX_EQUIPMENT_BUNDLES] outArr) nothrow @nogc {
    for (int retry = 0; retry < 8; ++retry) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_bundle_sim_seq);
        if ((s1 & 1U) != 0U) continue;
        uint cnt = 0;
        for (size_t i = 0; i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
            outArr[i] = g_bundle_sim_snaps[i];
            if (outArr[i].used) cnt = cast(uint)(i + 1);
        }
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_bundle_sim_seq);
        if (s1 == s2) return cnt;
    }
    return 0;
}

// ============================================================================
// Pure @nogc nothrow Helpers
// ============================================================================

private bool ebIsFinite(double x) pure nothrow @nogc @safe {
    return isFinite(x);
}

private double ebClamp(double v, double lo, double hi) pure nothrow @nogc @safe {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

private long ebSafeDoubleToLong(double v) pure nothrow @nogc @safe {
    if (!ebIsFinite(v)) return 0L;
    if (v >= 4.5e18) return 4_500_000_000_000_000_000L;
    if (v <= -4.5e18) return -4_500_000_000_000_000L;
    return cast(long)v;
}

private double ebReadFloat(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0.0;
    double v = shmReadSlotFloat(&shm.globals[idx]);
    return ebIsFinite(v) ? v : 0.0;
}

private long ebReadInt(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return 0;
    return shmReadSlotInt(&shm.globals[idx]);
}

private bool ebReadBool(MechShmLayout* shm, int idx) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return false;
    return shmReadSlotBool(&shm.globals[idx]) != 0;
}

private void ebReadNumericChecked(MechShmLayout* shm, int idx, out double val, out bool ok) nothrow @nogc {
    val = 0.0;
    ok  = false;
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    const(ShmVarSlot)* slot = &shm.globals[idx];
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
            if (!ebIsFinite(v)) return;
            val = v;
            ok  = true;
            return;
        }
    }
}

private void ebReadBoolPinChecked(MechShmLayout* shm, const ref BundlePinFixed pin, out bool val, out bool ok) nothrow @nogc {
    val = false;
    ok  = false;
    if (pin.tagLen == 0) {
        ok = true;
        return;
    }
    if (shm is null || pin.slot < 0 || pin.slot >= cast(int)MECH_MAX_GLOBALS) return;
    const(ShmVarSlot)* slot = &shm.globals[pin.slot];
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
            bool raw = (vt == GVL_TYPE_FLOAT) ? (ebIsFinite(nv) && fabs(nv) > 0.5) : (iv != 0);
            val = pin.invert ? !raw : raw;
            ok  = true;
            return;
        }
    }
}

private void ebWriteFloat(MechShmLayout* shm, int idx, double val, ulong nowNs) nothrow @nogc {
    if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
    auto slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    if (!ebIsFinite(val)) val = 0.0;
    double cur = shmReadSlotFloat(slot);
    if (slot.quality == GVL_QUALITY_GOOD && slot.str_val[0] != 0 && cur == val) return;
    shmBeginSlotWrite(slot);
    slot.num_val    = val;
    slot.int_val    = ebSafeDoubleToLong(val);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.6g", val);
    slot.updated_ns = nowNs;
    slot.quality    = GVL_QUALITY_GOOD;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void ebWriteInt(MechShmLayout* shm, int idx, long val, ulong nowNs) nothrow @nogc {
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

private void ebWriteBool(MechShmLayout* shm, int idx, bool val, ulong nowNs) nothrow @nogc {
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

private void ebWriteBoolPin(MechShmLayout* shm, const ref BundlePinFixed pin, bool logicalOn, ulong nowNs) nothrow @nogc {
    if (pin.tagLen == 0 || pin.slot < 0) return;
    bool physVal = pin.invert ? !logicalOn : logicalOn;
    ebWriteBool(shm, pin.slot, physVal, nowNs);
}

private const(char)[] bundleFamilySlice(BundleKind kind) pure nothrow @nogc @safe {
    final switch (kind) {
        case BundleKind.Cylinder:   return "CYL";
        case BundleKind.PrimeMover: return "MOVER";
        case BundleKind.Loop:       return "LOOP";
    }
}

private size_t ebSuffixCountForKind(BundleKind kind) pure nothrow @nogc @safe {
    final switch (kind) {
        case BundleKind.Cylinder:   return CYL_BLACKBOARD_SUFFIXES.length;
        case BundleKind.PrimeMover: return MOVER_BLACKBOARD_SUFFIXES.length;
        case BundleKind.Loop:       return LOOP_BLACKBOARD_SUFFIXES.length;
    }
}

private const(char)[] ebGetSuffixAt(BundleKind kind, size_t idx) pure nothrow @nogc @safe {
    final switch (kind) {
        case BundleKind.Cylinder:   return CYL_BLACKBOARD_SUFFIXES[idx];
        case BundleKind.PrimeMover: return MOVER_BLACKBOARD_SUFFIXES[idx];
        case BundleKind.Loop:       return LOOP_BLACKBOARD_SUFFIXES[idx];
    }
}

private bool ebVerifySlotsStillValidNogc(const(MechShmLayout)* shm, uint count, const ref SupervisedBundle sb, const(char)[] fam, const(char)[] bPfx) nothrow @nogc {
    const size_t nSfx = ebSuffixCountForKind(sb.cfg.kind);
    for (size_t k = 0; k < nSfx; ++k) {
        const int sIdx = sb.gvlSlots[k];
        if (sIdx < 0 || cast(uint)sIdx >= count) return false;
        const(ShmVarSlot)* sl = &shm.globals[sIdx];
        if (!shmAsciiEqualsCI(shmFixedCStrSlice(sl.family), fam)) return false;
        const(char)[] sn  = shmFixedCStrSlice(sl.name);
        const(char)[] sfx = ebGetSuffixAt(sb.cfg.kind, k);
        if (sn.length != bPfx.length + sfx.length) return false;
        if (!shmAsciiEqualsCI(sn[0 .. bPfx.length], bPfx) || !shmAsciiEqualsCI(sn[bPfx.length .. $], sfx)) return false;
    }
    for (size_t p = 0; p < sb.pins.length; ++p) {
        const size_t tLen = sb.pins[p].tagLen;
        const int    pSlot= sb.pins[p].slot;
        if (tLen == 0) {
            if (pSlot != -1) return false;
            continue;
        }
        if (pSlot < 0 || cast(uint)pSlot >= count) return false;
        const(char)[] q = sb.pins[p].tagRef[0 .. tLen];
        ptrdiff_t dot = -1;
        foreach (i; 0 .. q.length) {
            if (q[i] == '.') { dot = cast(ptrdiff_t)i; break; }
        }
        const(char)[] qFam = dot > 0 ? q[0 .. cast(size_t)dot] : null;
        const(char)[] qNm  = dot > 0 ? q[cast(size_t)dot + 1 .. $] : q;
        const(ShmVarSlot)* sl = &shm.globals[pSlot];
        if (!shmAsciiEqualsCI(shmFixedCStrSlice(sl.name), qNm)) return false;
        if (qFam !is null) {
            const(char)[] sf = shmFixedCStrSlice(sl.family);
            bool isGen = (sf.length == 0 || shmAsciiEqualsCI(sf, "GENERAL"));
            if (!shmAsciiEqualsCI(sf, qFam) && !isGen) return false;
        }
    }
    return true;
}

/// Two-tier `@nogc nothrow` bundle slot resolver (`O(1)` verification on append, single-pass `O(num_globals)` on cold/compaction).
private void refreshBundleSlotsIfSchemaChanged(MechShmLayout* shm, ref SupervisedBundle sb) nothrow @nogc {
    if (shm is null) return;
    const uint curGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    if (sb.resolvedShmPtr is shm && sb.resolvedSchemaGen == curGen) return;

    uint count = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;

    const(char)[] fam = bundleFamilySlice(sb.cfg.kind);
    const(char)[] bnm = sb.cfg.name[0 .. sb.cfg.nameLen];
    char[52] bPfxBuf = 0;
    size_t bPfxLen = 0;
    foreach (c; bnm) {
        if (bPfxLen + 2 >= bPfxBuf.length) break;
        bPfxBuf[bPfxLen++] = c;
    }
    bPfxBuf[bPfxLen++] = '.';
    const(char)[] bPfx = bPfxBuf[0 .. bPfxLen];

    if (sb.resolvedShmPtr is shm && sb.resolvedSchemaGen != uint.max) {
        if (ebVerifySlotsStillValidNogc(shm, count, sb, fam, bPfx)) {
            sb.resolvedSchemaGen = curGen;
            return;
        }
    }

    const size_t nSfx = ebSuffixCountForKind(sb.cfg.kind);
    for (size_t k = 0; k < sb.gvlSlots.length; ++k) sb.gvlSlots[k] = -1;

    for (uint i = 0; i < count; ++i) {
        const(ShmVarSlot)* sl = &shm.globals[i];
        const(char)[] sn = shmFixedCStrSlice(sl.name);
        if (sn.length <= bPfxLen) continue;
        if (!shmAsciiEqualsCI(shmFixedCStrSlice(sl.family), fam)) continue;
        if (!shmAsciiEqualsCI(sn[0 .. bPfxLen], bPfx)) continue;
        const(char)[] sfx = sn[bPfxLen .. $];
        for (size_t k = 0; k < nSfx; ++k) {
            if (shmAsciiEqualsCI(sfx, ebGetSuffixAt(sb.cfg.kind, k))) {
                sb.gvlSlots[k] = cast(int)i;
                break;
            }
        }
    }

    for (size_t p = 0; p < sb.pins.length; ++p) {
        if (sb.pins[p].tagLen == 0) {
            sb.pins[p].slot = -1;
            continue;
        }
        const(char)[] q = sb.pins[p].tagRef[0 .. sb.pins[p].tagLen];
        int hit = -1;
        ptrdiff_t dot = -1;
        foreach (idx; 0 .. q.length) {
            if (q[idx] == '.') { dot = cast(ptrdiff_t)idx; break; }
        }
        if (dot > 0) {
            const(char)[] qFam = q[0 .. cast(size_t)dot];
            const(char)[] qNm  = q[cast(size_t)dot + 1 .. $];
            for (uint i = 0; i < count; ++i) {
                const(char)[] sn = shmFixedCStrSlice(shm.globals[i].name);
                if (sn.length == qNm.length && shmAsciiEqualsCI(sn, qNm) &&
                    shmAsciiEqualsCI(shmFixedCStrSlice(shm.globals[i].family), qFam)) {
                    hit = cast(int)i;
                    break;
                }
            }
        }
        sb.pins[p].slot = hit >= 0 ? hit : shmFindSlotBySlice(shm, q, true);
    }

    sb.resolvedShmPtr    = shm;
    sb.resolvedSchemaGen = curGen;
}

// ============================================================================
// Armed State & SIM_DRY_RUN -> LIVE_HW Bumpless Disarm
// ============================================================================

bool hasAnyArmedEquipmentBundle() nothrow @nogc {
    MechShmLayout* shm = g_mech_shm;
    if (shm is null) return false;
    g_bundle_mutex.lock();
    scope(exit) g_bundle_mutex.unlock();

    uint count = g_bundle_count;
    if (count > MECH_MAX_EQUIPMENT_BUNDLES) count = cast(uint)MECH_MAX_EQUIPMENT_BUNDLES;
    for (uint i = 0; i < count; ++i) {
        auto sb = &g_bundles[i];
        if (!sb.cfg.enabled) continue;
        refreshBundleSlotsIfSchemaChanged(shm, *sb);
        final switch (sb.cfg.kind) {
            case BundleKind.Cylinder:
                if (ebReadBool(shm, sb.gvlSlots[0]) || ebReadBool(shm, sb.gvlSlots[1])) return true;
                break;
            case BundleKind.PrimeMover:
                if (ebReadBool(shm, sb.gvlSlots[0]) ||
                    (sb.moverState != MoverState.Off && sb.moverState != MoverState.Fault)) return true;
                break;
            case BundleKind.Loop:
                if (ebReadBool(shm, sb.gvlSlots[0]) || sb.loopOutputPct > 0.0) return true;
                break;
        }
    }
    return false;
}

void disarmAllEquipmentBundles() nothrow @nogc {
    MechShmLayout* shm = g_mech_shm;
    if (shm is null) return;
    g_bundle_mutex.lock();
    scope(exit) g_bundle_mutex.unlock();

    ulong nowNs = monotonicNs();
    uint count = g_bundle_count;
    if (count > MECH_MAX_EQUIPMENT_BUNDLES) count = cast(uint)MECH_MAX_EQUIPMENT_BUNDLES;
    for (uint i = 0; i < count; ++i) {
        auto sb = &g_bundles[i];
        refreshBundleSlotsIfSchemaChanged(shm, *sb);
        final switch (sb.cfg.kind) {
            case BundleKind.Cylinder:
                ebWriteBool(shm, sb.gvlSlots[0], false, nowNs); // CmdExtend = 0
                ebWriteBool(shm, sb.gvlSlots[1], false, nowNs); // CmdRetract = 0
                ebWriteBool(shm, sb.gvlSlots[5], false, nowNs); // IsMoving = 0
                ebWriteBoolPin(shm, sb.pins[0], false, nowNs);
                ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                sb.cylActiveDir   = 0;
                sb.cylConfirmed   = false;
                sb.cylLastExtCoil = false;
                sb.cylLastRetCoil = false;
                break;
            case BundleKind.PrimeMover:
                ebWriteBool (shm, sb.gvlSlots[0], false,          nowNs); // CmdRun = 0
                ebWriteInt  (shm, sb.gvlSlots[3], MoverState.Off, nowNs); // State = OFF
                ebWriteBool (shm, sb.gvlSlots[5], false,          nowNs); // AtSpeed = 0
                ebWriteBoolPin(shm, sb.pins[0], false, nowNs);            // run_do = 0
                ebWriteBoolPin(shm, sb.pins[1], false, nowNs);            // crank_do = 0
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, 0.0, nowNs);
                }
                sb.moverState         = MoverState.Off;
                sb.moverPrevCmdRun    = ebReadBool(shm, sb.gvlSlots[0]);
                sb.moverSawOilHealthy = false;
                sb.moverCurrentCmdRpm = 0.0;
                break;
            case BundleKind.Loop:
                ebWriteBool (shm, sb.gvlSlots[0], false, nowNs); // Enable = 0
                ebWriteFloat(shm, sb.gvlSlots[7], 0.0,   nowNs); // OutputPct = 0
                ebWriteBool (shm, sb.gvlSlots[8], false, nowNs); // InBand = 0
                if (sb.pins[1].tagLen > 0 && sb.pins[1].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[1].slot, 0.0, nowNs);
                }
                ebWriteBoolPin(shm, sb.pins[2], false, nowNs);
                sb.loopPrevEnable = false;
                sb.loopIntegral   = 0.0;
                sb.loopHasPrevPv  = false;
                sb.loopOutputPct  = 0.0;
                break;
        }
    }
}

bool isEquipmentBundleTelemetryGlobal(string family, string name) nothrow {
    string fam = normalizeFamilyStr(family);
    if (fam != "CYL" && fam != "MOVER" && fam != "LOOP") return false;
    string low;
    try { low = name.strip().toLower(); } catch (Exception) { low = name; }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. low.length) {
        if (low[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)low.length) return false;
    string sfx = low[cast(size_t)(dot + 1) .. $];
    if (fam == "CYL") {
        return sfx == "isextended" || sfx == "isretracted" || sfx == "ismoving" ||
               sfx == "strokems"   || sfx == "fault"       || sfx == "faultcode";
    }
    if (fam == "MOVER") {
        return sfx == "state" || sfx == "actualrpm" || sfx == "atspeed" ||
               sfx == "temp"  || sfx == "fault"     || sfx == "faultcode";
    }
    return sfx == "actualpv" || sfx == "outputpct" || sfx == "inband" ||
           sfx == "fault"    || sfx == "faultcode";
}

// ============================================================================
// 1. CYLINDER Supervision (@nogc nothrow)
// ============================================================================

private void driveCylinderSafeState(MechShmLayout* shm, ref SupervisedBundle sb, bool forceRelease, ulong nowNs) nothrow @nogc {
    bool extCoil = false;
    bool retCoil = false;
    if (!forceRelease) {
        final switch (sb.cfg.cylSafeState) {
            case CylSafeState.Release:
                extCoil = false;
                retCoil = false;
                break;
            case CylSafeState.Retract:
                extCoil = false;
                retCoil = (sb.cfg.subMode == CylSubMode.DoubleSolenoid);
                break;
            case CylSafeState.Hold:
                if (sb.cfg.subMode == CylSubMode.SingleSolenoid) {
                    extCoil = sb.cylLastExtCoil;
                    retCoil = false;
                } else {
                    // 3-position closed-center double-solenoid traps fluid with both coils OFF
                    extCoil = false;
                    retCoil = false;
                }
                break;
        }
    }
    if (extCoil) {
        ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
    } else if (retCoil) {
        ebWriteBoolPin(shm, sb.pins[0], false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        ebWriteBoolPin(shm, sb.pins[1], true,  nowNs);
    } else {
        ebWriteBoolPin(shm, sb.pins[0], false, nowNs);
        ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
    }
    sb.cylLastExtCoil = extCoil;
    sb.cylLastRetCoil = retCoil;
}

/// Wraparound-safe unsigned monotonic elapsed nanoseconds across `ulong.max -> 0` (`0` negative deltas).
ulong ebElapsedNsWrapSafe(ulong nowNs, ulong startNs) pure nothrow @nogc @safe {
    if (startNs == 0UL) return 0UL;
    const ulong diff = nowNs - startNs;
    return (diff < (1UL << 63)) ? diff : 0UL;
}

private void stepCylinderBundle(MechShmLayout* shm, ref SupervisedBundle sb, ulong nowNs, bool isEgress) nothrow @nogc {
    bool hasExtDi  = (sb.pins[2].tagLen > 0);
    bool hasRetDi  = (sb.pins[3].tagLen > 0);
    bool hasPermDi = (sb.pins[4].tagLen > 0);

    bool extDi = false, extDiOk = false;
    bool retDi = false, retDiOk = false;
    bool permDi = true, permDiOk = true;
    ebReadBoolPinChecked(shm, sb.pins[2], extDi, extDiOk);
    ebReadBoolPinChecked(shm, sb.pins[3], retDi, retDiOk);
    if (hasPermDi) ebReadBoolPinChecked(shm, sb.pins[4], permDi, permDiOk);

    bool extSensorActive = hasExtDi && extDiOk && extDi;
    bool retSensorActive = hasRetDi && retDiOk && retDi;
    bool permHealthy     = !hasPermDi || (permDiOk && permDi);

    bool cmdFaultReset = ebReadBool(shm, sb.gvlSlots[2]);
    bool frRising      = cmdFaultReset && !sb.prevFaultReset;
    sb.prevFaultReset  = cmdFaultReset;

    bool dualConflict = extSensorActive && retSensorActive;
    if (sb.faultCode != 0 && frRising && !dualConflict && permHealthy) {
        sb.faultCode = 0;
        ebWriteBool(shm, sb.gvlSlots[2], false, nowNs);
        sb.prevFaultReset = false;
    }

    // Dual end-sensor conflict check (both switches simultaneously active)
    if (dualConflict) {
        sb.faultCode    = CYL_FAULT_DUAL_SENSOR;
        sb.cylActiveDir = 0;
        sb.cylConfirmed = false;
        ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
        ebWriteBool(shm, sb.gvlSlots[1], false, nowNs);
        driveCylinderSafeState(shm, sb, true, nowNs);
    }

    if (!isEgress) {
        // Ingress pass: publish fresh sensor & fault telemetry before user Function Blocks execute
        bool isExt = (sb.faultCode == 0) && (hasExtDi ? (extSensorActive && !retSensorActive) : (sb.cylActiveDir > 0 && sb.cylConfirmed));
        bool isRet = (sb.faultCode == 0) && (hasRetDi ? (retSensorActive && !extSensorActive) : (sb.cylActiveDir < 0 && sb.cylConfirmed));
        bool isMov = (sb.faultCode == 0) && (sb.cylActiveDir != 0 && !sb.cylConfirmed);
        ebWriteBool(shm, sb.gvlSlots[3], isExt,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[4], isRet,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[5], isMov,              nowNs);
        ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
        ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,  nowNs);
        ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,       nowNs);
        return;
    }

    // Safety Interlock Override (Stage 4: overrides user Function Block commands!)
    {
        import runtime.control_plane : isEquipmentBundleInterlockTrippedNogc;
        if (isEquipmentBundleInterlockTrippedNogc(BundleKind.Cylinder, sb.cfg.name[0 .. sb.cfg.nameLen])) {
            ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
            ebWriteBool(shm, sb.gvlSlots[1], false, nowNs);
            sb.cylActiveDir = 0;
            sb.cylConfirmed = false;
            // Safe-off: de-energize extend_do, drive retract_do only if DOUBLE_SOLENOID + RETRACT safe_state
            driveCylinderSafeState(shm, sb, sb.cfg.cylSafeState == CylSafeState.Hold, nowNs);
            bool isExt = hasExtDi && extSensorActive && !retSensorActive;
            bool isRet = hasRetDi && retSensorActive && !extSensorActive;
            ebWriteBool(shm, sb.gvlSlots[3], isExt,              nowNs);
            ebWriteBool(shm, sb.gvlSlots[4], isRet,              nowNs);
            ebWriteBool(shm, sb.gvlSlots[5], false,              nowNs);
            ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
            ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,  nowNs);
            ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,       nowNs);
            return;
        }
    }

    bool cmdExt = ebReadBool(shm, sb.gvlSlots[0]);
    bool cmdRet = ebReadBool(shm, sb.gvlSlots[1]);

    // Permissive / air-pressure lost check
    if (!permHealthy && (cmdExt || cmdRet || sb.cylActiveDir != 0)) {
        sb.faultCode    = CYL_FAULT_PERMISSIVE_LOST;
        sb.cylActiveDir = 0;
        sb.cylConfirmed = false;
        ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
        ebWriteBool(shm, sb.gvlSlots[1], false, nowNs);
        driveCylinderSafeState(shm, sb, false, nowNs);
    }

    if (sb.faultCode != 0) {
        if (cmdExt) ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
        if (cmdRet) ebWriteBool(shm, sb.gvlSlots[1], false, nowNs);
        driveCylinderSafeState(shm, sb, sb.faultCode == CYL_FAULT_DUAL_SENSOR, nowNs);
        ebWriteBool(shm, sb.gvlSlots[3], false,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[4], false,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[5], false,              nowNs);
        ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
        ebWriteBool(shm, sb.gvlSlots[7], true,               nowNs);
        ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,       nowNs);
        return;
    }

    int desiredDir = 0;
    if (cmdExt && !cmdRet) {
        desiredDir = 1;
    } else if (cmdRet && !cmdExt) {
        desiredDir = -1;
    } else if (sb.cfg.subMode == CylSubMode.SingleSolenoid && sb.cylActiveDir > 0) {
        // Single-solenoid spring return when CmdExtend drops to 0
        desiredDir = -1;
    } else if (sb.cfg.subMode == CylSubMode.DoubleSolenoid && !cmdExt && !cmdRet) {
        desiredDir = 0;
    }

    if (desiredDir == 0) {
        sb.cylActiveDir   = 0;
        sb.cylConfirmed   = false;
        sb.cylLastExtCoil = false;
        sb.cylLastRetCoil = false;
        ebWriteBoolPin(shm, sb.pins[0], false, nowNs);
        ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
        bool isExt = hasExtDi ? (extSensorActive && !retSensorActive) : false;
        bool isRet = hasRetDi ? (retSensorActive && !extSensorActive) : true;
        ebWriteBool(shm, sb.gvlSlots[3], isExt,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[4], isRet,              nowNs);
        ebWriteBool(shm, sb.gvlSlots[5], false,              nowNs);
        ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
        ebWriteBool(shm, sb.gvlSlots[7], false,              nowNs);
        ebWriteInt (shm, sb.gvlSlots[8], 0,                  nowNs);
        return;
    }

    if (desiredDir != sb.cylActiveDir) {
        sb.cylActiveDir   = desiredDir;
        sb.cylConfirmed   = false;
        sb.cylMoveStartNs = nowNs;
    }

    long elapsedMs = cast(long)(ebElapsedNsWrapSafe(nowNs, sb.cylMoveStartNs) / 1_000_000UL);

    bool sensorArrived = false;
    bool hasTargetDi   = false;
    if (desiredDir > 0) {
        hasTargetDi   = hasExtDi;
        sensorArrived = hasExtDi
            ? (extSensorActive && !retSensorActive)
            : (elapsedMs >= sb.cfg.cylConfirmDwellMs && !retSensorActive);
    } else {
        hasTargetDi   = hasRetDi;
        sensorArrived = hasRetDi
            ? (retSensorActive && !extSensorActive)
            : (elapsedMs >= sb.cfg.cylConfirmDwellMs && !extSensorActive);
    }

    if (sensorArrived) {
        if (!sb.cylConfirmed) {
            sb.cylConfirmed    = true;
            sb.cylLastStrokeMs = elapsedMs;
        }
    } else {
        // If sensor dropped out after confirmation or still traveling: check stroke timeout
        if (sb.cylConfirmed) {
            sb.cylConfirmed   = false;
            sb.cylMoveStartNs = nowNs;
            elapsedMs         = 0;
        }
        sb.cylLastStrokeMs = elapsedMs;
        if (hasTargetDi && sb.cfg.cylStrokeTimeoutMs > 0 && elapsedMs >= sb.cfg.cylStrokeTimeoutMs) {
            sb.faultCode    = (desiredDir > 0) ? CYL_FAULT_EXTEND_TIMEOUT : CYL_FAULT_RETRACT_TIMEOUT;
            sb.cylActiveDir = 0;
            sb.cylConfirmed = false;
            ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
            ebWriteBool(shm, sb.gvlSlots[1], false, nowNs);
            driveCylinderSafeState(shm, sb, false, nowNs);
            ebWriteBool(shm, sb.gvlSlots[3], false,              nowNs);
            ebWriteBool(shm, sb.gvlSlots[4], false,              nowNs);
            ebWriteBool(shm, sb.gvlSlots[5], false,              nowNs);
            ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
            ebWriteBool(shm, sb.gvlSlots[7], true,               nowNs);
            ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,       nowNs);
            return;
        }
    }

    // Drive physical solenoid coils (supporting hold_coil == false detent pulse_ms)
    bool pulseDone = (!sb.cfg.cylHoldCoil && sb.cfg.subMode == CylSubMode.DoubleSolenoid &&
                      sb.cylConfirmed && elapsedMs >= sb.cfg.cylPulseMs);
    if (desiredDir > 0) {
        bool extOn = !pulseDone;
        ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        ebWriteBoolPin(shm, sb.pins[0], extOn, nowNs);
        sb.cylLastExtCoil = extOn;
        sb.cylLastRetCoil = false;
    } else {
        bool retOn = (sb.cfg.subMode == CylSubMode.DoubleSolenoid) && !pulseDone;
        ebWriteBoolPin(shm, sb.pins[0], false, nowNs);
        atomicFence!(MemoryOrder.rel)();
        ebWriteBoolPin(shm, sb.pins[1], retOn, nowNs);
        sb.cylLastExtCoil = false;
        sb.cylLastRetCoil = retOn;
    }

    bool isExt = (desiredDir > 0) && sb.cylConfirmed;
    bool isRet = (desiredDir < 0) && sb.cylConfirmed;
    bool isMov = !sb.cylConfirmed;
    ebWriteBool(shm, sb.gvlSlots[3], isExt,              nowNs);
    ebWriteBool(shm, sb.gvlSlots[4], isRet,              nowNs);
    ebWriteBool(shm, sb.gvlSlots[5], isMov,              nowNs);
    ebWriteInt (shm, sb.gvlSlots[6], sb.cylLastStrokeMs, nowNs);
    ebWriteBool(shm, sb.gvlSlots[7], false,              nowNs);
    ebWriteInt (shm, sb.gvlSlots[8], 0,                  nowNs);
}

// ============================================================================
// 2. PRIMEMOVER Supervision — IC_ENGINE (Honda iGX800) & VFD_MOTOR (@nogc nothrow)
// ============================================================================

private void killPrimeMoverOutputs(MechShmLayout* shm, ref SupervisedBundle sb, ulong nowNs) nothrow @nogc {
    ebWriteBoolPin(shm, sb.pins[1], false, nowNs); // crank_do = 0 FIRST
    ebWriteBoolPin(shm, sb.pins[0], false, nowNs); // run_do = 0
    if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
        ebWriteFloat(shm, sb.pins[2].slot, 0.0, nowNs);
    }
    sb.moverCurrentCmdRpm = 0.0;
}

private void latchPrimeMoverFault(MechShmLayout* shm, ref SupervisedBundle sb, int fCode, ulong nowNs) nothrow @nogc {
    killPrimeMoverOutputs(shm, sb, nowNs);
    sb.faultCode          = fCode;
    sb.moverState         = MoverState.Fault;
    sb.moverSawOilHealthy = false;
    ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
    sb.moverPrevCmdRun    = ebReadBool(shm, sb.gvlSlots[0]);
    ebWriteInt (shm, sb.gvlSlots[3], MoverState.Fault, nowNs);
    ebWriteBool(shm, sb.gvlSlots[5], false,            nowNs);
    ebWriteBool(shm, sb.gvlSlots[7], true,             nowNs);
    ebWriteInt (shm, sb.gvlSlots[8], fCode,            nowNs);
}

private void stepPrimeMoverBundle(MechShmLayout* shm, ref SupervisedBundle sb, ulong nowNs, bool isEgress) nothrow @nogc {
    bool rpmWired  = (sb.pins[3].tagLen > 0);
    bool oilWired  = (sb.pins[4].tagLen > 0);
    bool tempWired = (sb.pins[5].tagLen > 0);
    bool fltWired  = (sb.pins[6].tagLen > 0);

    double actualRpm = 0.0; bool rpmOk  = true;
    double tempVal   = 0.0; bool tempOk = true;
    bool   oilOk     = true; bool oilQualOk = true;
    bool   extFlt    = false; bool fltQualOk = true;

    if (rpmWired)  ebReadNumericChecked(shm, sb.pins[3].slot, actualRpm, rpmOk);
    if (tempWired) ebReadNumericChecked(shm, sb.pins[5].slot, tempVal,   tempOk);
    if (oilWired)  ebReadBoolPinChecked(shm, sb.pins[4],      oilOk,     oilQualOk);
    if (fltWired)  ebReadBoolPinChecked(shm, sb.pins[6],      extFlt,    fltQualOk);

    if (!rpmOk || actualRpm < 0.0) actualRpm = 0.0;
    bool oilHealthy = !oilWired || (oilQualOk && oilOk);
    bool drvFaulted = fltWired && (!fltQualOk || extFlt);

    // HARD STARTER PROTECTION INVARIANT (Evaluated on BOTH Ingress & Egress!):
    // Never allow crank_do to remain energized once ActualRpm >= crank_disengage_rpm!
    if (rpmWired && rpmOk && actualRpm >= sb.cfg.moverCrankDisengageRpm) {
        ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
        if (sb.moverState == MoverState.Cranking) {
            sb.moverFireStartNs   = nowNs;
            sb.moverStateStartNs  = nowNs;
            sb.moverSawOilHealthy = (oilWired && oilHealthy);
            sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
            sb.moverState         = (sb.cfg.moverWarmupMs > 0) ? MoverState.Warmup : MoverState.Running;
        }
    }

    bool activeState = (sb.moverState != MoverState.Off && sb.moverState != MoverState.Fault);

    // Immediate telemetry/safety kills on BOTH Ingress & Egress while running/starting
    if (activeState) {
        if (drvFaulted) {
            ebWriteFloat(shm, sb.gvlSlots[4], actualRpm, nowNs);
            ebWriteFloat(shm, sb.gvlSlots[6], tempVal,   nowNs);
            latchPrimeMoverFault(shm, sb, MOVER_FAULT_EXT_DRIVE, nowNs);
            return;
        }
        if (tempWired && (!tempOk || tempVal >= sb.cfg.moverMaxTemp)) {
            ebWriteFloat(shm, sb.gvlSlots[4], actualRpm, nowNs);
            ebWriteFloat(shm, sb.gvlSlots[6], tempVal,   nowNs);
            latchPrimeMoverFault(shm, sb, MOVER_FAULT_OVERTEMP, nowNs);
            return;
        }
        if (rpmWired && !rpmOk) {
            ebWriteFloat(shm, sb.gvlSlots[4], 0.0,     nowNs);
            ebWriteFloat(shm, sb.gvlSlots[6], tempVal, nowNs);
            latchPrimeMoverFault(shm, sb, MOVER_FAULT_RPM_STALE, nowNs);
            return;
        }
        if (oilWired && (sb.moverState == MoverState.Warmup ||
                         sb.moverState == MoverState.Running ||
                         sb.moverState == MoverState.Cooldown)) {
            if (oilHealthy) sb.moverSawOilHealthy = true;
            ulong graceNs = cast(ulong)(sb.cfg.moverOilGraceMs > 0 ? sb.cfg.moverOilGraceMs : 0) * 1_000_000UL;
            bool pastGrace = (sb.moverFireStartNs > 0UL &&
                              ebElapsedNsWrapSafe(nowNs, sb.moverFireStartNs) >= graceNs);
            if (!oilHealthy && (sb.moverSawOilHealthy || pastGrace || sb.cfg.subMode == MoverSubMode.VfdMotor)) {
                ebWriteFloat(shm, sb.gvlSlots[4], actualRpm, nowNs);
                ebWriteFloat(shm, sb.gvlSlots[6], tempVal,   nowNs);
                latchPrimeMoverFault(shm, sb, MOVER_FAULT_LOW_OIL, nowNs);
                return;
            }
        }
    }

    ebWriteFloat(shm, sb.gvlSlots[4], actualRpm, nowNs);
    ebWriteFloat(shm, sb.gvlSlots[6], tempVal,   nowNs);

    if (!isEgress) {
        ebWriteInt (shm, sb.gvlSlots[3], cast(int)sb.moverState, nowNs);
        ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,      nowNs);
        ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,           nowNs);
        return;
    }

    double dtSec = 0.001;
    if (sb.moverLastStepNs > 0UL && nowNs > sb.moverLastStepNs) {
        dtSec = cast(double)(nowNs - sb.moverLastStepNs) / 1_000_000_000.0;
        if (dtSec < 0.00025) dtSec = 0.00025;
        if (dtSec > 0.05)    dtSec = 0.05;
    }
    sb.moverLastStepNs = nowNs;

    // Safety Interlock Override
    {
        import runtime.control_plane : isEquipmentBundleInterlockTrippedNogc;
        if (isEquipmentBundleInterlockTrippedNogc(BundleKind.PrimeMover, sb.cfg.name[0 .. sb.cfg.nameLen])) {
            killPrimeMoverOutputs(shm, sb, nowNs);
            ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
            sb.moverPrevCmdRun    = ebReadBool(shm, sb.gvlSlots[0]);
            sb.moverSawOilHealthy = false;
            if (sb.moverState != MoverState.Fault) sb.moverState = MoverState.Off;
            ebWriteInt (shm, sb.gvlSlots[3], cast(int)sb.moverState, nowNs);
            ebWriteBool(shm, sb.gvlSlots[5], false,                  nowNs);
            ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,      nowNs);
            ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,           nowNs);
            return;
        }
    }

    bool cmdFaultReset = ebReadBool(shm, sb.gvlSlots[2]);
    bool frRising      = cmdFaultReset && !sb.prevFaultReset;
    sb.prevFaultReset  = cmdFaultReset;

    if (sb.moverState == MoverState.Fault) {
        killPrimeMoverOutputs(shm, sb, nowNs);
        bool cmdRunNow = ebReadBool(shm, sb.gvlSlots[0]);
        if (cmdRunNow) ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
        sb.moverPrevCmdRun = ebReadBool(shm, sb.gvlSlots[0]);

        bool canClear = !drvFaulted && (!tempWired || (tempOk && tempVal < sb.cfg.moverMaxTemp));
        if (frRising && canClear) {
            sb.faultCode       = 0;
            sb.moverState      = MoverState.Off;
            ebWriteBool(shm, sb.gvlSlots[2], false, nowNs);
            sb.prevFaultReset  = false;
        }
        ebWriteInt (shm, sb.gvlSlots[3], cast(int)sb.moverState, nowNs);
        ebWriteBool(shm, sb.gvlSlots[5], false,                  nowNs);
        ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,      nowNs);
        ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,           nowNs);
        return;
    }

    bool cmdRun    = ebReadBool(shm, sb.gvlSlots[0]);
    bool runRising = cmdRun && !sb.moverPrevCmdRun;
    sb.moverPrevCmdRun = cmdRun;

    double rawTgtRpm = ebReadFloat(shm, sb.gvlSlots[1]);
    double loRpm = (sb.cfg.moverMinRpm <= sb.cfg.moverMaxRpm) ? sb.cfg.moverMinRpm : sb.cfg.moverMaxRpm;
    double hiRpm = (sb.cfg.moverMinRpm <= sb.cfg.moverMaxRpm) ? sb.cfg.moverMaxRpm : sb.cfg.moverMinRpm;
    double clampedTargetRpm = ebClamp(rawTgtRpm > 0.0 ? rawTgtRpm : sb.cfg.moverIdleRpm, loRpm, hiRpm);

    long stateElapsedMs = cast(long)(ebElapsedNsWrapSafe(nowNs, sb.moverStateStartNs) / 1_000_000UL);

    bool atSpeed = false;

    final switch (sb.moverState) {
        case MoverState.Off:
            killPrimeMoverOutputs(shm, sb, nowNs);
            if (runRising) {
                sb.moverStateStartNs  = nowNs;
                sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
                if (sb.cfg.subMode == MoverSubMode.VfdMotor) {
                    if (oilWired && !oilHealthy) {
                        latchPrimeMoverFault(shm, sb, MOVER_FAULT_LOW_OIL, nowNs);
                        return;
                    }
                    sb.moverFireStartNs   = nowNs;
                    sb.moverSawOilHealthy = oilHealthy;
                    sb.moverState         = (sb.cfg.moverWarmupMs > 0) ? MoverState.Warmup : MoverState.Running;
                    ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                } else if (rpmWired && rpmOk && actualRpm >= sb.cfg.moverCrankDisengageRpm) {
                    // Engine already spinning >= crank_disengage_rpm -> NEVER energize starter!
                    sb.moverFireStartNs   = nowNs;
                    sb.moverSawOilHealthy = (oilWired && oilHealthy);
                    sb.moverState         = (sb.cfg.moverWarmupMs > 0) ? MoverState.Warmup : MoverState.Running;
                    ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                    ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
                } else if (sb.cfg.moverPreStartMs > 0) {
                    sb.moverState = MoverState.PreStart;
                    ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                    ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
                } else {
                    sb.moverState = MoverState.Cranking;
                    ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                    ebWriteBoolPin(shm, sb.pins[1], true, nowNs);
                }
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.moverCurrentCmdRpm, nowNs);
                }
            }
            break;

        case MoverState.PreStart:
            if (!cmdRun) {
                sb.moverState = MoverState.Off;
                killPrimeMoverOutputs(shm, sb, nowNs);
            } else if (rpmWired && rpmOk && actualRpm >= sb.cfg.moverCrankDisengageRpm) {
                ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
                sb.moverFireStartNs   = nowNs;
                sb.moverStateStartNs  = nowNs;
                sb.moverSawOilHealthy = (oilWired && oilHealthy);
                sb.moverState         = (sb.cfg.moverWarmupMs > 0) ? MoverState.Warmup : MoverState.Running;
            } else if (stateElapsedMs >= sb.cfg.moverPreStartMs) {
                sb.moverState        = MoverState.Cranking;
                sb.moverStateStartNs = nowNs;
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                ebWriteBoolPin(shm, sb.pins[1], true, nowNs);
            } else {
                ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
            }
            if (sb.moverState != MoverState.Off && sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                ebWriteFloat(shm, sb.pins[2].slot, sb.cfg.moverIdleRpm, nowNs);
            }
            break;

        case MoverState.Cranking:
            if (!cmdRun) {
                sb.moverState = MoverState.Off;
                killPrimeMoverOutputs(shm, sb, nowNs);
            } else if ((rpmWired && rpmOk && actualRpm >= sb.cfg.moverCrankDisengageRpm) ||
                       (!rpmWired && stateElapsedMs >= sb.cfg.moverRunConfirmMs)) {
                // Starter protection: drop crank_do = 0 immediately!
                ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
                ebWriteBoolPin(shm, sb.pins[0], true,  nowNs);
                sb.moverFireStartNs   = nowNs;
                sb.moverStateStartNs  = nowNs;
                sb.moverSawOilHealthy = (oilWired && oilHealthy);
                sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
                sb.moverState         = (sb.cfg.moverWarmupMs > 0) ? MoverState.Warmup : MoverState.Running;
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.moverCurrentCmdRpm, nowNs);
                }
            } else if (sb.cfg.moverMaxCrankMs > 0 && stateElapsedMs >= sb.cfg.moverMaxCrankMs) {
                latchPrimeMoverFault(shm, sb, MOVER_FAULT_CRANK_NOSTART, nowNs);
                return;
            } else {
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                ebWriteBoolPin(shm, sb.pins[1], true, nowNs);
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.cfg.moverIdleRpm, nowNs);
                }
            }
            break;

        case MoverState.Warmup:
            ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
            if (!cmdRun) {
                if (sb.cfg.moverCooldownMs > 0) {
                    sb.moverState        = MoverState.Cooldown;
                    sb.moverStateStartNs = nowNs;
                    ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                } else {
                    sb.moverState = MoverState.Off;
                    killPrimeMoverOutputs(shm, sb, nowNs);
                }
            } else if (stateElapsedMs >= sb.cfg.moverWarmupMs) {
                sb.moverState        = MoverState.Running;
                sb.moverStateStartNs = nowNs;
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
            } else {
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.moverCurrentCmdRpm, nowNs);
                }
            }
            break;

        case MoverState.Running:
            ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
            if (!cmdRun) {
                if (sb.cfg.moverCooldownMs > 0) {
                    sb.moverState        = MoverState.Cooldown;
                    sb.moverStateStartNs = nowNs;
                    ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                } else {
                    sb.moverState = MoverState.Off;
                    killPrimeMoverOutputs(shm, sb, nowNs);
                }
            } else {
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                if (sb.cfg.moverSlewRpmPerSec > 0.0) {
                    double maxStep = sb.cfg.moverSlewRpmPerSec * dtSec;
                    double diff    = clampedTargetRpm - sb.moverCurrentCmdRpm;
                    if (fabs(diff) <= maxStep) sb.moverCurrentCmdRpm = clampedTargetRpm;
                    else sb.moverCurrentCmdRpm += (diff > 0.0 ? maxStep : -maxStep);
                } else {
                    sb.moverCurrentCmdRpm = clampedTargetRpm;
                }
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.moverCurrentCmdRpm, nowNs);
                }
                if (rpmWired) {
                    atSpeed = (fabs(actualRpm - clampedTargetRpm) <= sb.cfg.moverRpmBandTol);
                } else {
                    atSpeed = (fabs(sb.moverCurrentCmdRpm - clampedTargetRpm) <= 1.0) &&
                              (stateElapsedMs >= sb.cfg.moverRunConfirmMs);
                }
            }
            break;

        case MoverState.Cooldown:
            ebWriteBoolPin(shm, sb.pins[1], false, nowNs);
            if (runRising) {
                sb.moverState        = MoverState.Running;
                sb.moverStateStartNs = nowNs;
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
            } else if (stateElapsedMs >= sb.cfg.moverCooldownMs) {
                sb.moverState = MoverState.Off;
                killPrimeMoverOutputs(shm, sb, nowNs);
            } else {
                ebWriteBoolPin(shm, sb.pins[0], true, nowNs);
                if (sb.cfg.moverSlewRpmPerSec > 0.0) {
                    double maxStep = sb.cfg.moverSlewRpmPerSec * dtSec;
                    double diff    = sb.cfg.moverIdleRpm - sb.moverCurrentCmdRpm;
                    if (fabs(diff) <= maxStep) sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
                    else sb.moverCurrentCmdRpm += (diff > 0.0 ? maxStep : -maxStep);
                } else {
                    sb.moverCurrentCmdRpm = sb.cfg.moverIdleRpm;
                }
                if (sb.pins[2].tagLen > 0 && sb.pins[2].slot >= 0) {
                    ebWriteFloat(shm, sb.pins[2].slot, sb.moverCurrentCmdRpm, nowNs);
                }
            }
            break;

        case MoverState.Fault:
            killPrimeMoverOutputs(shm, sb, nowNs);
            break;
    }

    ebWriteInt (shm, sb.gvlSlots[3], cast(int)sb.moverState, nowNs);
    ebWriteBool(shm, sb.gvlSlots[5], atSpeed,                nowNs);
    ebWriteBool(shm, sb.gvlSlots[7], sb.faultCode != 0,      nowNs);
    ebWriteInt (shm, sb.gvlSlots[8], sb.faultCode,           nowNs);
}

// ============================================================================
// 3. LOOP Supervision — Anti-Windup PID + Time-Proportioning SSR (@nogc nothrow)
// ============================================================================

private void killLoopOutputs(MechShmLayout* shm, ref SupervisedBundle sb, ulong nowNs) nothrow @nogc {
    sb.loopOutputPct = 0.0;
    sb.loopIntegral  = 0.0;
    sb.loopHasPrevPv = false;
    if (sb.pins[1].tagLen > 0 && sb.pins[1].slot >= 0) {
        ebWriteFloat(shm, sb.pins[1].slot, 0.0, nowNs);
    }
    ebWriteBoolPin(shm, sb.pins[2], false, nowNs);
    ebWriteFloat(shm, sb.gvlSlots[7], 0.0,   nowNs);
    ebWriteBool (shm, sb.gvlSlots[8], false, nowNs);
}

private void stepLoopBundle(MechShmLayout* shm, ref SupervisedBundle sb, ulong nowNs, bool isEgress) nothrow @nogc {
    bool pvWired   = (sb.pins[0].tagLen > 0);
    bool enDiWired = (sb.pins[3].tagLen > 0);

    double pvVal = 0.0;
    bool   pvOk  = false;
    if (pvWired) ebReadNumericChecked(shm, sb.pins[0].slot, pvVal, pvOk);

    bool enDiVal = true, enDiOk = true;
    if (enDiWired) ebReadBoolPinChecked(shm, sb.pins[3], enDiVal, enDiOk);
    bool hwPermOk = !enDiWired || (enDiOk && enDiVal);

    bool sensorInRange = pvWired && pvOk &&
                         (pvVal >= sb.cfg.loopSensorMinFault) &&
                         (pvVal <= sb.cfg.loopSensorMaxFault);
    bool overHighLimit = pvWired && pvOk && (pvVal >= sb.cfg.loopHighLimitTrip);

    if (pvWired && pvOk) {
        ebWriteFloat(shm, sb.gvlSlots[6], pvVal, nowNs);
    }

    bool cmdEnable     = ebReadBool(shm, sb.gvlSlots[0]);
    bool cmdFaultReset = ebReadBool(shm, sb.gvlSlots[5]);
    bool frRising      = cmdFaultReset && !sb.prevFaultReset;
    sb.prevFaultReset  = cmdFaultReset;

    if (sb.faultCode != 0 && frRising && sensorInRange && !overHighLimit) {
        sb.faultCode      = 0;
        ebWriteBool(shm, sb.gvlSlots[5], false, nowNs);
        sb.prevFaultReset = false;
    }

    if (cmdEnable || sb.loopPrevEnable) {
        if (!sensorInRange) {
            sb.faultCode      = LOOP_FAULT_SENSOR;
            sb.loopPrevEnable = false;
            killLoopOutputs(shm, sb, nowNs);
            ebWriteBool(shm, sb.gvlSlots[0], false,         nowNs);
            ebWriteBool(shm, sb.gvlSlots[9], true,          nowNs);
            ebWriteInt (shm, sb.gvlSlots[10], sb.faultCode, nowNs);
            return;
        }
        if (overHighLimit) {
            sb.faultCode      = LOOP_FAULT_HIGH_LIMIT;
            sb.loopPrevEnable = false;
            killLoopOutputs(shm, sb, nowNs);
            ebWriteBool(shm, sb.gvlSlots[0], false,         nowNs);
            ebWriteBool(shm, sb.gvlSlots[9], true,          nowNs);
            ebWriteInt (shm, sb.gvlSlots[10], sb.faultCode, nowNs);
            return;
        }
    }

    if (!isEgress) {
        ebWriteBool(shm, sb.gvlSlots[9],  sb.faultCode != 0, nowNs);
        ebWriteInt (shm, sb.gvlSlots[10], sb.faultCode,      nowNs);
        return;
    }

    // Safety Interlock Override
    {
        import runtime.control_plane : isEquipmentBundleInterlockTrippedNogc;
        if (isEquipmentBundleInterlockTrippedNogc(BundleKind.Loop, sb.cfg.name[0 .. sb.cfg.nameLen])) {
            sb.loopPrevEnable = false;
            killLoopOutputs(shm, sb, nowNs);
            ebWriteBool(shm, sb.gvlSlots[0],  false,             nowNs);
            ebWriteBool(shm, sb.gvlSlots[9],  sb.faultCode != 0, nowNs);
            ebWriteInt (shm, sb.gvlSlots[10], sb.faultCode,      nowNs);
            return;
        }
    }

    if (sb.faultCode != 0 || !cmdEnable || !hwPermOk) {
        if (sb.faultCode != 0 && cmdEnable) {
            ebWriteBool(shm, sb.gvlSlots[0], false, nowNs);
        }
        sb.loopPrevEnable = false;
        killLoopOutputs(shm, sb, nowNs);
        ebWriteBool(shm, sb.gvlSlots[9],  sb.faultCode != 0, nowNs);
        ebWriteInt (shm, sb.gvlSlots[10], sb.faultCode,      nowNs);
        return;
    }

    double sp = ebReadFloat(shm, sb.gvlSlots[1]);
    double kp = ebReadFloat(shm, sb.gvlSlots[2]);
    double ki = ebReadFloat(shm, sb.gvlSlots[3]);
    double kd = ebReadFloat(shm, sb.gvlSlots[4]);
    if (kp < 0.0) kp = 0.0;
    if (ki < 0.0) ki = 0.0;
    if (kd < 0.0) kd = 0.0;

    int sampleMs = sb.cfg.loopSampleMs;
    if (sampleMs < 10)   sampleMs = 10;
    if (sampleMs > 1000) sampleMs = 1000;
    ulong sampleNs = cast(ulong)sampleMs * 1_000_000UL;

    bool justEnabled = !sb.loopPrevEnable;
    sb.loopPrevEnable = true;

    if (justEnabled) {
        sb.loopPwmWindowStartNs = nowNs;
        sb.loopLastSampleNs     = 0;
        sb.loopIntegral         = 0.0;
        sb.loopPrevPv           = pvVal;
        sb.loopHasPrevPv        = true;
    }

    if (justEnabled || sb.loopLastSampleNs == 0UL ||
        ebElapsedNsWrapSafe(nowNs, sb.loopLastSampleNs) >= sampleNs) {
        double dt = (sb.loopLastSampleNs > 0UL && ebElapsedNsWrapSafe(nowNs, sb.loopLastSampleNs) > 0UL)
            ? (cast(double)ebElapsedNsWrapSafe(nowNs, sb.loopLastSampleNs) / 1_000_000_000.0)
            : (cast(double)sampleMs / 1000.0);
        if (dt < 0.001) dt = 0.001;
        if (dt > 2.0)   dt = 2.0;
        sb.loopLastSampleNs = nowNs;

        double lo = ebClamp(sb.cfg.loopOutMin <= sb.cfg.loopOutMax ? sb.cfg.loopOutMin : sb.cfg.loopOutMax, 0.0, 100.0);
        double hi = ebClamp(sb.cfg.loopOutMin <= sb.cfg.loopOutMax ? sb.cfg.loopOutMax : sb.cfg.loopOutMin, 0.0, 100.0);
        double err   = sb.cfg.loopReverseActing ? (pvVal - sp) : (sp - pvVal);
        double pTerm = kp * err;
        double dTerm = (sb.loopHasPrevPv && kd > 0.0 && !justEnabled)
            ? ((sb.cfg.loopReverseActing ? 1.0 : -1.0) * kd * (pvVal - sb.loopPrevPv) / dt)
            : 0.0;
        sb.loopPrevPv    = pvVal;
        sb.loopHasPrevPv = true;

        double candI = (ki > 0.0) ? (sb.loopIntegral + ki * err * dt) : 0.0;
        double unsat = pTerm + candI + dTerm;
        if (unsat > hi) {
            sb.loopOutputPct = hi;
            if (ki > 0.0) {
                if (candI < sb.loopIntegral) sb.loopIntegral = candI;
                double maxI = hi - pTerm;
                if (sb.loopIntegral > maxI && maxI >= 0.0) sb.loopIntegral = maxI;
            } else {
                sb.loopIntegral = 0.0;
            }
        } else if (unsat < lo) {
            sb.loopOutputPct = lo;
            if (ki > 0.0) {
                if (candI > sb.loopIntegral) sb.loopIntegral = candI;
                double minI = lo - pTerm;
                if (sb.loopIntegral < minI && minI <= 0.0) sb.loopIntegral = minI;
            } else {
                sb.loopIntegral = 0.0;
            }
        } else {
            sb.loopIntegral  = candI;
            sb.loopOutputPct = unsat;
        }
    }

    double outPct = ebClamp(sb.loopOutputPct, 0.0, 100.0);
    bool   inBand = (fabs(sp - pvVal) <= sb.cfg.loopBandTol);

    if (sb.pins[1].tagLen > 0 && sb.pins[1].slot >= 0) {
        ebWriteFloat(shm, sb.pins[1].slot, outPct, nowNs);
    }

    if (sb.pins[2].tagLen > 0) {
        int periodMs = sb.cfg.loopPwmPeriodMs;
        if (periodMs < 50)    periodMs = 50;
        if (periodMs > 60000) periodMs = 60000;
        ulong periodNs = cast(ulong)periodMs * 1_000_000UL;
        if (sb.loopPwmWindowStartNs == 0UL || nowNs < sb.loopPwmWindowStartNs ||
            (nowNs - sb.loopPwmWindowStartNs) >= periodNs) {
            sb.loopPwmWindowStartNs = nowNs;
        }
        ulong elapsedNs = nowNs - sb.loopPwmWindowStartNs;
        double dutyFrac = outPct / 100.0;
        bool ssrOn = (dutyFrac >= 0.999)
            ? true
            : ((dutyFrac <= 0.001) ? false : (elapsedNs < cast(ulong)(dutyFrac * cast(double)periodNs)));
        ebWriteBoolPin(shm, sb.pins[2], ssrOn, nowNs);
    }

    ebWriteFloat(shm, sb.gvlSlots[7],  outPct, nowNs);
    ebWriteBool (shm, sb.gvlSlots[8],  inBand, nowNs);
    ebWriteBool (shm, sb.gvlSlots[9],  false,  nowNs);
    ebWriteInt  (shm, sb.gvlSlots[10], 0,      nowNs);
}

// ============================================================================
// Public 1 kHz Spine Entrypoints (@nogc nothrow)
// ============================================================================

void bundleSupervisorIngress(MechShmLayout* shm = null, ulong nowNs = 0UL) nothrow @nogc {
    if (shm is null) shm = g_mech_shm;
    if (shm is null) return;
    if (nowNs == 0UL) nowNs = monotonicNs();

    g_bundle_mutex.lock();
    scope(exit) g_bundle_mutex.unlock();

    uint count = g_bundle_count;
    if (count > MECH_MAX_EQUIPMENT_BUNDLES) count = cast(uint)MECH_MAX_EQUIPMENT_BUNDLES;
    for (uint i = 0; i < count; ++i) {
        auto sb = &g_bundles[i];
        if (!sb.cfg.enabled) continue;
        refreshBundleSlotsIfSchemaChanged(shm, *sb);
        final switch (sb.cfg.kind) {
            case BundleKind.Cylinder:   stepCylinderBundle(shm, *sb, nowNs, false);   break;
            case BundleKind.PrimeMover: stepPrimeMoverBundle(shm, *sb, nowNs, false); break;
            case BundleKind.Loop:       stepLoopBundle(shm, *sb, nowNs, false);       break;
        }
    }
}

void bundleSupervisorEgress(MechShmLayout* shm = null, ulong nowNs = 0UL) nothrow @nogc {
    if (shm is null) shm = g_mech_shm;
    if (shm is null) return;
    if (nowNs == 0UL) nowNs = monotonicNs();

    {
        import runtime.sandbox_exec : isNativeMemTrapLatched;
        import shm_gvl : isShmDeadWriterFaultLatched;
        import scheduler : isRtExecutionPermittedForLiveHw;
        if (isNativeMemTrapLatched() || isShmDeadWriterFaultLatched() || !isRtExecutionPermittedForLiveHw(shm)) {
            disarmAllEquipmentBundles();
            return;
        }
    }

    g_bundle_mutex.lock();
    scope(exit) g_bundle_mutex.unlock();

    uint count = g_bundle_count;
    if (count > MECH_MAX_EQUIPMENT_BUNDLES) count = cast(uint)MECH_MAX_EQUIPMENT_BUNDLES;
    for (uint i = 0; i < count; ++i) {
        auto sb = &g_bundles[i];
        if (!sb.cfg.enabled) continue;
        refreshBundleSlotsIfSchemaChanged(shm, *sb);
        final switch (sb.cfg.kind) {
            case BundleKind.Cylinder:   stepCylinderBundle(shm, *sb, nowNs, true);   break;
            case BundleKind.PrimeMover: stepPrimeMoverBundle(shm, *sb, nowNs, true); break;
            case BundleKind.Loop:       stepLoopBundle(shm, *sb, nowNs, true);       break;
        }
    }
}

static assert(__traits(compiles, () nothrow @nogc {
    bundleSupervisorIngress(null, 0UL);
    bundleSupervisorEgress(null, 0UL);
}));

// ============================================================================
// SQLite DDL, Normalization, JSON Parsing & SHM Hydration
// ============================================================================

string sanitizeBundleIdent(string raw) pure nothrow {
    char[] buf;
    foreach (char c; raw) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        } else if (c == '-' || c == ' ') {
            if (buf.length > 0 && buf[$ - 1] != '_') buf ~= '_';
        }
    }
    if (buf.length > 0 && buf[0] >= '0' && buf[0] <= '9') {
        buf = ('B' ~ buf);
    }
    if (buf.length > 28) buf = buf[0 .. 28];
    return cast(string)buf;
}

string normalizeBundleKindStr(string raw) pure nothrow @safe {
    char[20] up = 0;
    size_t n = 0;
    foreach (char c; raw) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '-' || c == '_') continue;
        if (n >= up.length) break;
        up[n++] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    const(char)[] s = up[0 .. n];
    if (s == "PRIMEMOVER" || s == "MOVER" || s == "ENGINE" || s == "VFDMOTOR") return "PRIMEMOVER";
    if (s == "LOOP" || s == "PIDLOOP" || s == "PROCESSLOOP") return "LOOP";
    return "CYLINDER";
}

BundleKind parseBundleKindEnum(string raw) pure nothrow @safe {
    string k = normalizeBundleKindStr(raw);
    if (k == "PRIMEMOVER") return BundleKind.PrimeMover;
    if (k == "LOOP")       return BundleKind.Loop;
    return BundleKind.Cylinder;
}

string normalizeBundleSubModeStr(string kindStr, string rawSub) pure nothrow @safe {
    string k = normalizeBundleKindStr(kindStr);
    char[24] up = 0;
    size_t n = 0;
    foreach (char c; rawSub) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (n >= up.length) break;
        up[n++] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
    }
    const(char)[] s = up[0 .. n];
    if (k == "CYLINDER") {
        if (s == "DOUBLE_SOLENOID" || s == "DOUBLESOLENOID" || s == "DOUBLE") return "DOUBLE_SOLENOID";
        return "SINGLE_SOLENOID";
    }
    if (k == "PRIMEMOVER") {
        if (s == "VFD_MOTOR" || s == "VFDMOTOR" || s == "VFD") return "VFD_MOTOR";
        return "IC_ENGINE";
    }
    if (s == "ANALOG_AO" || s == "ANALOGAO" || s == "ANALOG") return "ANALOG_AO";
    return "SSR_PWM_DO";
}

string bundleFamilyForKind(string kindStr) pure nothrow @safe {
    string k = normalizeBundleKindStr(kindStr);
    if (k == "PRIMEMOVER") return "MOVER";
    if (k == "LOOP")       return "LOOP";
    return "CYL";
}

void ensureEquipmentBundlesTableOnDb(sqlite3* db) {
    if (db is null) return;
    enum string ddl = `
CREATE TABLE IF NOT EXISTS equipment_bundles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    bundle_name TEXT NOT NULL UNIQUE,
    bundle_kind TEXT NOT NULL,
    sub_mode TEXT NOT NULL DEFAULT '',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet',
    canvas_x REAL NOT NULL DEFAULT 760,
    canvas_y REAL NOT NULL DEFAULT 140,
    pins_json TEXT NOT NULL DEFAULT '{}',
    params_json TEXT NOT NULL DEFAULT '{}',
    enabled INTEGER NOT NULL DEFAULT 1,
    owner_block TEXT NOT NULL DEFAULT ''
);`;
    execSql(db, ddl);
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN sub_mode TEXT NOT NULL DEFAULT '';");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN sheet_name TEXT NOT NULL DEFAULT 'Main Sheet';");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN canvas_x REAL NOT NULL DEFAULT 760;");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN canvas_y REAL NOT NULL DEFAULT 140;");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN pins_json TEXT NOT NULL DEFAULT '{}';");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN params_json TEXT NOT NULL DEFAULT '{}';");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1;");
    execSql(db, "ALTER TABLE equipment_bundles ADD COLUMN owner_block TEXT NOT NULL DEFAULT '';");
}

private double ebJsonNum(JSONValue jb, string key, double fallback) {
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

private int ebJsonInt(JSONValue jb, string key, int fallback) {
    if (jb.type != JSONType.object || (key !in jb)) return fallback;
    auto v = jb[key];
    if (v.type == JSONType.integer)  return cast(int)v.integer;
    if (v.type == JSONType.uinteger) return cast(int)v.uinteger;
    if (v.type == JSONType.true_)    return 1;
    if (v.type == JSONType.false_)   return 0;
    if (v.type == JSONType.float_) {
        if (!isFinite(v.floating)) return fallback;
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

private bool ebJsonBool(JSONValue jb, string key, bool fallback) {
    return ebJsonInt(jb, key, fallback ? 1 : 0) != 0;
}

private string ebJsonStr(JSONValue jb, string key, string fallback) {
    if (jb.type != JSONType.object || (key !in jb)) return fallback;
    auto v = jb[key];
    if (v.type == JSONType.string) return v.str;
    return fallback;
}

void parseBundlePinSpec(JSONValue pinsObj, string pinKey, out string outTag, out bool outInvert) {
    outTag    = "";
    outInvert = false;
    if (pinsObj.type != JSONType.object || (pinKey !in pinsObj)) return;
    auto pv = pinsObj[pinKey];
    if (pv.type == JSONType.string) {
        outTag = pv.str.strip();
    } else if (pv.type == JSONType.object) {
        outTag    = ebJsonStr(pv, "tag", "").strip();
        outInvert = ebJsonBool(pv, "invert", false);
    }
    if (pinKey ~ "_invert" in pinsObj) {
        outInvert = ebJsonBool(pinsObj, pinKey ~ "_invert", outInvert);
    }
}

static immutable string[] CYL_PIN_KEYS   = ["extend_do", "retract_do", "extended_di", "retracted_di", "permissive_di"];
static immutable string[] MOVER_PIN_KEYS = ["run_do", "crank_do", "rpm_cmd_out", "rpm_actual_in", "oil_ok_di", "temp_in", "fault_di"];
static immutable string[] LOOP_PIN_KEYS  = ["pv_in", "mv_out_ao", "ssr_out_do", "enable_di"];

const(string)[] pinKeysForBundleKind(string kindStr) pure nothrow @safe {
    string k = normalizeBundleKindStr(kindStr);
    if (k == "PRIMEMOVER") return MOVER_PIN_KEYS;
    if (k == "LOOP")       return LOOP_PIN_KEYS;
    return CYL_PIN_KEYS;
}

string canonicalizeBundlePinsJson(string kindStr, string rawJson) {
    JSONValue parsed = parseJSON("{}");
    if (rawJson.strip().length > 0) {
        try {
            auto j = parseJSON(rawJson);
            if (j.type == JSONType.object) parsed = j;
        } catch (Exception) {}
    }
    JSONValue clean = parseJSON("{}");
    foreach (pk; pinKeysForBundleKind(kindStr)) {
        string tg;
        bool inv;
        parseBundlePinSpec(parsed, pk, tg, inv);
        JSONValue po = parseJSON("{}");
        po["tag"]    = JSONValue(tg);
        po["invert"] = JSONValue(inv);
        clean[pk]    = po;
    }
    return clean.toString();
}

string canonicalizeBundleParamsJson(string kindStr, string subModeStr, string rawJson) {
    JSONValue p = parseJSON("{}");
    if (rawJson.strip().length > 0) {
        try {
            auto j = parseJSON(rawJson);
            if (j.type == JSONType.object) p = j;
        } catch (Exception) {}
    }
    string k   = normalizeBundleKindStr(kindStr);
    string sub = normalizeBundleSubModeStr(k, subModeStr);
    JSONValue c = parseJSON("{}");
    if (k == "CYLINDER") {
        string defSafe = (sub == "DOUBLE_SOLENOID") ? "RELEASE" : "RETRACT";
        string ss = ebJsonStr(p, "safe_state", defSafe).strip().toUpper();
        if (ss != "RETRACT" && ss != "RELEASE" && ss != "HOLD") ss = defSafe;
        string aliasPair = normalizeCylinderAliasPair(ebJsonStr(p, "alias_pair", "NONE"));
        c["hold_coil"]         = JSONValue(ebJsonBool(p, "hold_coil", true));
        c["pulse_ms"]          = JSONValue(ebJsonInt(p,  "pulse_ms", 250));
        c["stroke_timeout_ms"] = JSONValue(ebJsonInt(p,  "stroke_timeout_ms", 3000));
        c["confirm_dwell_ms"]  = JSONValue(ebJsonInt(p,  "confirm_dwell_ms", 250));
        c["safe_state"]        = JSONValue(ss);
        c["sim_stroke_ms"]     = JSONValue(ebJsonInt(p,  "sim_stroke_ms", 250));
        c["alias_pair"]        = JSONValue(aliasPair);
        c["extend_is_primary"] = JSONValue(ebJsonBool(p, "extend_is_primary", true));
    } else if (k == "PRIMEMOVER") {
        bool isVfd = (sub == "VFD_MOTOR");
        c["crank_disengage_rpm"] = JSONValue(ebJsonNum(p, "crank_disengage_rpm", 650.0));
        c["pre_start_ms"]        = JSONValue(ebJsonInt(p, "pre_start_ms", isVfd ? 0 : 300));
        c["max_crank_ms"]        = JSONValue(ebJsonInt(p, "max_crank_ms", 4000));
        c["idle_rpm"]            = JSONValue(ebJsonNum(p, "idle_rpm", isVfd ? 600.0 : 1400.0));
        c["min_rpm"]             = JSONValue(ebJsonNum(p, "min_rpm", isVfd ? 0.0 : 1400.0));
        c["max_rpm"]             = JSONValue(ebJsonNum(p, "max_rpm", 3600.0));
        c["warmup_ms"]           = JSONValue(ebJsonInt(p, "warmup_ms", isVfd ? 0 : 1000));
        c["oil_grace_ms"]        = JSONValue(ebJsonInt(p, "oil_grace_ms", isVfd ? 200 : 1500));
        c["cooldown_ms"]         = JSONValue(ebJsonInt(p, "cooldown_ms", 0));
        c["max_temp"]            = JSONValue(ebJsonNum(p, "max_temp", 125.0));
        c["rpm_band_tol"]        = JSONValue(ebJsonNum(p, "rpm_band_tol", 75.0));
        c["slew_rpm_per_sec"]    = JSONValue(ebJsonNum(p, "slew_rpm_per_sec", 2500.0));
        c["run_confirm_ms"]      = JSONValue(ebJsonInt(p, "run_confirm_ms", 500));
    } else {
        c["sample_ms"]        = JSONValue(ebJsonInt(p,  "sample_ms", 50));
        c["pwm_period_ms"]    = JSONValue(ebJsonInt(p,  "pwm_period_ms", 1000));
        c["band_tol"]         = JSONValue(ebJsonNum(p,  "band_tol", 1.0));
        c["sensor_min_fault"] = JSONValue(ebJsonNum(p,  "sensor_min_fault", -50.0));
        c["sensor_max_fault"] = JSONValue(ebJsonNum(p,  "sensor_max_fault", 600.0));
        c["high_limit_trip"]  = JSONValue(ebJsonNum(p,  "high_limit_trip", 500.0));
        c["out_min"]          = JSONValue(ebJsonNum(p,  "out_min", 0.0));
        c["out_max"]          = JSONValue(ebJsonNum(p,  "out_max", 100.0));
        c["default_setpoint"] = JSONValue(ebJsonNum(p,  "default_setpoint", 0.0));
        c["default_kp"]       = JSONValue(ebJsonNum(p,  "default_kp", 4.0));
        c["default_ki"]       = JSONValue(ebJsonNum(p,  "default_ki", 0.8));
        c["default_kd"]       = JSONValue(ebJsonNum(p,  "default_kd", 0.0));
        c["reverse_acting"]   = JSONValue(ebJsonBool(p, "reverse_acting", false));
    }
    return c.toString();
}

EquipmentBundleRow[] loadEquipmentBundlesFromDb(sqlite3* db) {
    EquipmentBundleRow[] rows;
    if (db is null) return rows;
    ensureEquipmentBundlesTableOnDb(db);

    enum string sql = `
SELECT id, bundle_name, bundle_kind, COALESCE(sub_mode, ''),
       COALESCE(sheet_name, 'Main Sheet'), COALESCE(canvas_x, 760.0), COALESCE(canvas_y, 140.0),
       COALESCE(pins_json, '{}'), COALESCE(params_json, '{}'), COALESCE(enabled, 1),
       COALESCE(owner_block, '')
FROM equipment_bundles
ORDER BY id ASC, bundle_name ASC;`;

    sqlite3_stmt* stmt = null;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) != SQLITE_OK) return rows;
    scope(exit) sqlite3_finalize(stmt);

    while (sqlite3_step(stmt) == SQLITE_ROW) {
        EquipmentBundleRow r;
        r.id          = sqlite3_column_int64(stmt, 0);
        r.bundle_name = sanitizeBundleIdent(colText(stmt, 1));
        if (r.bundle_name.length == 0) continue;
        r.bundle_kind = normalizeBundleKindStr(colText(stmt, 2));
        r.sub_mode    = normalizeBundleSubModeStr(r.bundle_kind, colText(stmt, 3));
        string sh     = colText(stmt, 4).strip();
        r.sheet_name  = sh.length > 0 ? sh : "Main Sheet";
        r.canvas_x    = sqlite3_column_double(stmt, 5);
        r.canvas_y    = sqlite3_column_double(stmt, 6);
        r.pins_json   = canonicalizeBundlePinsJson(r.bundle_kind, colText(stmt, 7));
        r.params_json = canonicalizeBundleParamsJson(r.bundle_kind, r.sub_mode, colText(stmt, 8));
        r.enabled     = sqlite3_column_int(stmt, 9) != 0 ? 1 : 0;
        r.owner_block = sanitizeOwnerBlockIdent(colText(stmt, 10));
        rows ~= r;
    }
    return rows;
}

bool upsertEquipmentBundleOnDb(sqlite3* db, ref const(EquipmentBundleRow) r, out string errMsg, bool ensureTable = true) {
    errMsg = "";
    if (db is null) { errMsg = "Database unavailable"; return false; }
    if (ensureTable) ensureEquipmentBundlesTableOnDb(db);

    string cleanName = sanitizeBundleIdent(r.bundle_name);
    if (cleanName.length == 0) {
        errMsg = "Invalid bundle_name (use letters, digits, underscores)";
        return false;
    }
    string cleanKind = normalizeBundleKindStr(r.bundle_kind);
    string cleanSub  = normalizeBundleSubModeStr(cleanKind, r.sub_mode);
    string cleanSheet = r.sheet_name.strip().length > 0 ? r.sheet_name.strip() : "Main Sheet";
    string cleanPins  = canonicalizeBundlePinsJson(cleanKind, r.pins_json);
    string cleanParams= canonicalizeBundleParamsJson(cleanKind, cleanSub, r.params_json);
    double cx = isFinite(r.canvas_x) ? r.canvas_x : 760.0;
    double cy = isFinite(r.canvas_y) ? r.canvas_y : 140.0;

    // Case-insensitive uniqueness check across equipment_bundles AND axis_config (for clean g.bundles.<Name>)
    string matchedExistingName = cleanName;
    {
        sqlite3_stmt* chk = null;
        if (sqlite3_prepare_v2(db, "SELECT bundle_name FROM equipment_bundles WHERE lower(bundle_name)=lower(?1);", -1, &chk, null) == SQLITE_OK && chk !is null) {
            scope(exit) sqlite3_finalize(chk);
            sqlite3_bind_text(chk, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
            if (sqlite3_step(chk) == SQLITE_ROW) {
                matchedExistingName = colText(chk, 0);
                // Update canonical casing if user renamed case
                if (matchedExistingName != cleanName) {
                    sqlite3_stmt* ren = null;
                    if (sqlite3_prepare_v2(db, "UPDATE equipment_bundles SET bundle_name=?1 WHERE bundle_name=?2;", -1, &ren, null) == SQLITE_OK && ren !is null) {
                        scope(exit) sqlite3_finalize(ren);
                        sqlite3_bind_text(ren, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ren, 2, matchedExistingName.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(ren);
                    }
                }
            }
        }
    }

    enum string sql = `
INSERT INTO equipment_bundles (
    bundle_name, bundle_kind, sub_mode, sheet_name, canvas_x, canvas_y, pins_json, params_json, enabled, owner_block
) VALUES (
    ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10
) ON CONFLICT(bundle_name) DO UPDATE SET
    bundle_kind=excluded.bundle_kind,
    sub_mode=excluded.sub_mode,
    sheet_name=excluded.sheet_name,
    canvas_x=excluded.canvas_x,
    canvas_y=excluded.canvas_y,
    pins_json=excluded.pins_json,
    params_json=excluded.params_json,
    enabled=excluded.enabled,
    owner_block=excluded.owner_block;`;

    sqlite3_stmt* stmt = null;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &stmt, null) != SQLITE_OK) {
        errMsg = "Failed preparing equipment_bundles upsert";
        return false;
    }
    scope(exit) sqlite3_finalize(stmt);

    string cleanOwner = sanitizeOwnerBlockIdent(r.owner_block);
    sqlite3_bind_text  (stmt, 1,  cleanName.toStringz(),   -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 2,  cleanKind.toStringz(),   -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 3,  cleanSub.toStringz(),    -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 4,  cleanSheet.toStringz(),  -1, SQLITE_TRANSIENT);
    sqlite3_bind_double(stmt, 5,  cx);
    sqlite3_bind_double(stmt, 6,  cy);
    sqlite3_bind_text  (stmt, 7,  cleanPins.toStringz(),   -1, SQLITE_TRANSIENT);
    sqlite3_bind_text  (stmt, 8,  cleanParams.toStringz(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int   (stmt, 9,  r.enabled != 0 ? 1 : 0);
    sqlite3_bind_text  (stmt, 10, cleanOwner.toStringz(),  -1, SQLITE_TRANSIENT);

    if (sqlite3_step(stmt) != SQLITE_DONE) {
        errMsg = "SQLite step failed updating equipment_bundles";
        return false;
    }
    return true;
}

void dropBundleGvlSlotsAndDbRows(sqlite3* db, string rawName, string rawKind = "") {
    string cleanName = sanitizeBundleIdent(rawName);
    if (cleanName.length == 0) return;

    string[] fams = rawKind.strip().length > 0
        ? [bundleFamilyForKind(rawKind)]
        : ["CYL", "MOVER", "LOOP"];

    GlobalKeyPair[] dropTargets;
    foreach (fam; fams) {
        if (db !is null) {
            string pfx = cleanName ~ ".%";
            sqlite3_stmt* gStmt = null;
            if (sqlite3_prepare_v2(db, "DELETE FROM sys_globals WHERE upper(family)=?1 AND lower(name) LIKE lower(?2);", -1, &gStmt, null) == SQLITE_OK && gStmt !is null) {
                sqlite3_bind_text(gStmt, 1, fam.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(gStmt, 2, pfx.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(gStmt);
                sqlite3_finalize(gStmt);
            }
        }
        if (fam == "CYL") {
            foreach (sfx; CYL_BLACKBOARD_SUFFIXES) dropTargets ~= GlobalKeyPair("CYL", cleanName ~ "." ~ sfx);
        } else if (fam == "MOVER") {
            foreach (sfx; MOVER_BLACKBOARD_SUFFIXES) dropTargets ~= GlobalKeyPair("MOVER", cleanName ~ "." ~ sfx);
        } else if (fam == "LOOP") {
            foreach (sfx; LOOP_BLACKBOARD_SUFFIXES) dropTargets ~= GlobalKeyPair("LOOP", cleanName ~ "." ~ sfx);
        }
    }
    if (dropTargets.length > 0) {
        bulkDeleteGlobalsFromShm(dropTargets);
    }
}

private void ensureBundleBlackboardSlotsRegistered(sqlite3* db, ref const(EquipmentBundleRow) r) {
    if (g_mech_shm is null) return;
    string ts  = nowTimeStr();
    string fam = bundleFamilyForKind(r.bundle_kind);
    string pfx = r.bundle_name ~ ".";

    JSONValue params = parseJSON("{}");
    try { params = parseJSON(r.params_json); } catch (Exception) {}

    struct TagSpec { string suffix; string vtype; string initVal; string accScope; string desc; }
    TagSpec[] specs;
    if (fam == "CYL") {
        specs = [
            TagSpec("CmdExtend",   "bool",  "false", "read_write", "Extend cylinder command"),
            TagSpec("CmdRetract",  "bool",  "false", "read_write", "Retract cylinder command"),
            TagSpec("FaultReset",  "bool",  "false", "read_write", "Cylinder fault reset"),
            TagSpec("IsExtended",  "bool",  "false", "read_only",  "Confirmed extended state"),
            TagSpec("IsRetracted", "bool",  "false", "read_only",  "Confirmed retracted state"),
            TagSpec("IsMoving",    "bool",  "false", "read_only",  "Stroke travel in progress"),
            TagSpec("StrokeMs",    "int",   "0",     "read_only",  "Measured or active stroke duration in ms"),
            TagSpec("Fault",       "bool",  "false", "read_only",  "Cylinder supervision fault active"),
            TagSpec("FaultCode",   "int",   "0",     "read_only",  "1=DualSensor, 2=ExtendTimeout, 3=RetractTimeout, 4=Permissive"),
        ];
    } else if (fam == "MOVER") {
        string defRpm = format("%g", ebJsonNum(params, "idle_rpm", 1400.0));
        specs = [
            TagSpec("CmdRun",     "bool",  "false", "read_write", "Prime mover run command (IEC 60204-1 rising edge)"),
            TagSpec("TargetRpm",  "float", defRpm,  "read_write", "Requested operating RPM"),
            TagSpec("FaultReset", "bool",  "false", "read_write", "Prime mover fault reset"),
            TagSpec("State",      "int",   "0",     "read_only",  "0=OFF,1=PRE_START,2=CRANKING,3=WARMUP,4=RUNNING,5=COOLDOWN,6=FAULT"),
            TagSpec("ActualRpm",  "float", "0",     "read_only",  "Live prime mover RPM"),
            TagSpec("AtSpeed",    "bool",  "false", "read_only",  "Running within rpm_band_tol of TargetRpm"),
            TagSpec("Temp",       "float", "0",     "read_only",  "Engine/drive temperature"),
            TagSpec("Fault",      "bool",  "false", "read_only",  "Prime mover fault active"),
            TagSpec("FaultCode",  "int",   "0",     "read_only",  "10=LowOil, 11=Overtemp, 12=CrankNoStart, 13=DriveFault, 14=RpmStale"),
        ];
    } else {
        string defSp = format("%g", ebJsonNum(params, "default_setpoint", 0.0));
        string defKp = format("%g", ebJsonNum(params, "default_kp", 4.0));
        string defKi = format("%g", ebJsonNum(params, "default_ki", 0.8));
        string defKd = format("%g", ebJsonNum(params, "default_kd", 0.0));
        specs = [
            TagSpec("Enable",     "bool",  "false", "read_write", "Enable closed-loop PID control"),
            TagSpec("Setpoint",   "float", defSp,   "read_write", "Process variable setpoint"),
            TagSpec("Kp",         "float", defKp,   "read_write", "Proportional gain"),
            TagSpec("Ki",         "float", defKi,   "read_write", "Integral gain (1/s)"),
            TagSpec("Kd",         "float", defKd,   "read_write", "Derivative gain (s)"),
            TagSpec("FaultReset", "bool",  "false", "read_write", "Loop fault reset"),
            TagSpec("ActualPv",   "float", "0",     "read_only",  "Live process variable"),
            TagSpec("OutputPct",  "float", "0",     "read_only",  "PID output duty [0..100%]"),
            TagSpec("InBand",     "bool",  "false", "read_only",  "ActualPv within band_tol of Setpoint"),
            TagSpec("Fault",      "bool",  "false", "read_only",  "Sensor or high-limit fault active"),
            TagSpec("FaultCode",  "int",   "0",     "read_only",  "20=SensorFault, 21=HighLimitTrip"),
        ];
    }

    foreach (ref sp; specs) {
        string vname = pfx ~ sp.suffix;
        int slot = getGlobalSlotIndexStrict(fam, vname);
        if (slot < 0) {
            slot = registerOrUpdateGlobal(
                vname, sp.vtype, sp.initVal, 0, sp.desc, ts, sp.initVal, 0, false, false, fam, sp.accScope
            );
        } else if (g_mech_shm !is null) {
            g_mech_shm.globals[slot].read_only = (sp.accScope == "read_only") ? 1 : 0;
        }
        if (db !is null) {
            sqlite3_stmt* ins = null;
            enum string insSql = `INSERT OR IGNORE INTO sys_globals
                (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope)
                VALUES (?1, ?2, ?3, 0, ?4, ?5, ?3, 0, ?6, ?7);`;
            if (sqlite3_prepare_v2(db, insSql.toStringz(), -1, &ins, null) == SQLITE_OK && ins !is null) {
                scope(exit) sqlite3_finalize(ins);
                sqlite3_bind_text(ins, 1, vname.toStringz(),       -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 2, sp.vtype.toStringz(),    -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 3, sp.initVal.toStringz(),  -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 4, sp.desc.toStringz(),     -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 5, ts.toStringz(),          -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 6, fam.toStringz(),         -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(ins, 7, sp.accScope.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(ins);
            }
            if (slot >= 0) markGlobalMetaInDb(slot, true);
        }
    }
}

private void copyNormBundlePin(string rawTag, bool inv, ref BundlePinFixed outPin) nothrow {
    memset(outPin.tagRef.ptr, 0, outPin.tagRef.length);
    outPin.tagLen = 0;
    outPin.invert = inv;
    outPin.slot   = -1;
    string norm = normalizeCanonicalGlobalRef(rawTag);
    if (norm.length == 0) return;
    size_t n = norm.length < (outPin.tagRef.length - 1) ? norm.length : (outPin.tagRef.length - 1);
    memcpy(outPin.tagRef.ptr, norm.ptr, n);
    outPin.tagRef[n] = 0;
    outPin.tagLen    = n;
}

private SupervisedBundle buildSupervisedBundleFromRow(ref const(EquipmentBundleRow) r) {
    SupervisedBundle sb;
    copyStrToFixed(sb.cfg.name, r.bundle_name);
    sb.cfg.nameLen = strlen(sb.cfg.name.ptr);
    sb.cfg.kind    = parseBundleKindEnum(r.bundle_kind);
    sb.cfg.enabled = (r.enabled != 0);

    string sub = normalizeBundleSubModeStr(r.bundle_kind, r.sub_mode);
    JSONValue pins   = parseJSON("{}");
    JSONValue params = parseJSON("{}");
    try { pins   = parseJSON(r.pins_json);   } catch (Exception) {}
    try { params = parseJSON(r.params_json); } catch (Exception) {}

    auto pKeys = pinKeysForBundleKind(r.bundle_kind);
    for (size_t i = 0; i < pKeys.length && i < sb.pins.length; ++i) {
        string tg;
        bool inv;
        parseBundlePinSpec(pins, pKeys[i], tg, inv);
        copyNormBundlePin(tg, inv, sb.pins[i]);
    }

    final switch (sb.cfg.kind) {
        case BundleKind.Cylinder:
            sb.cfg.subMode            = (sub == "DOUBLE_SOLENOID") ? CylSubMode.DoubleSolenoid : CylSubMode.SingleSolenoid;
            sb.cfg.cylHoldCoil        = ebJsonBool(params, "hold_coil", true);
            sb.cfg.cylPulseMs         = ebJsonInt(params,  "pulse_ms", 250);
            sb.cfg.cylStrokeTimeoutMs = ebJsonInt(params,  "stroke_timeout_ms", 3000);
            sb.cfg.cylConfirmDwellMs  = ebJsonInt(params,  "confirm_dwell_ms", 250);
            sb.cfg.cylSimStrokeMs     = ebJsonInt(params,  "sim_stroke_ms", 250);
            string ss = ebJsonStr(params, "safe_state",
                (sb.cfg.subMode == CylSubMode.DoubleSolenoid) ? "RELEASE" : "RETRACT").strip().toUpper();
            sb.cfg.cylSafeState = (ss == "RELEASE") ? CylSafeState.Release
                : ((ss == "HOLD") ? CylSafeState.Hold : CylSafeState.Retract);
            break;

        case BundleKind.PrimeMover:
            bool isVfd = (sub == "VFD_MOTOR");
            sb.cfg.subMode                = isVfd ? MoverSubMode.VfdMotor : MoverSubMode.IcEngine;
            sb.cfg.moverCrankDisengageRpm = ebJsonNum(params, "crank_disengage_rpm", 650.0);
            sb.cfg.moverPreStartMs        = ebJsonInt(params, "pre_start_ms", isVfd ? 0 : 300);
            sb.cfg.moverMaxCrankMs        = ebJsonInt(params, "max_crank_ms", 4000);
            sb.cfg.moverIdleRpm           = ebJsonNum(params, "idle_rpm", isVfd ? 600.0 : 1400.0);
            sb.cfg.moverMinRpm            = ebJsonNum(params, "min_rpm", isVfd ? 0.0 : 1400.0);
            sb.cfg.moverMaxRpm            = ebJsonNum(params, "max_rpm", 3600.0);
            sb.cfg.moverWarmupMs          = ebJsonInt(params, "warmup_ms", isVfd ? 0 : 1000);
            sb.cfg.moverOilGraceMs       = ebJsonInt(params, "oil_grace_ms", isVfd ? 200 : 1500);
            sb.cfg.moverCooldownMs        = ebJsonInt(params, "cooldown_ms", 0);
            sb.cfg.moverMaxTemp           = ebJsonNum(params, "max_temp", 125.0);
            sb.cfg.moverRpmBandTol        = ebJsonNum(params, "rpm_band_tol", 75.0);
            sb.cfg.moverSlewRpmPerSec     = ebJsonNum(params, "slew_rpm_per_sec", 2500.0);
            sb.cfg.moverRunConfirmMs      = ebJsonInt(params, "run_confirm_ms", 500);
            break;

        case BundleKind.Loop:
            sb.cfg.subMode            = (sub == "ANALOG_AO") ? LoopSubMode.AnalogAo : LoopSubMode.SsrPwmDo;
            sb.cfg.loopSampleMs       = ebJsonInt(params,  "sample_ms", 50);
            sb.cfg.loopPwmPeriodMs    = ebJsonInt(params,  "pwm_period_ms", 1000);
            sb.cfg.loopBandTol        = ebJsonNum(params,  "band_tol", 1.0);
            sb.cfg.loopSensorMinFault = ebJsonNum(params,  "sensor_min_fault", -50.0);
            sb.cfg.loopSensorMaxFault = ebJsonNum(params,  "sensor_max_fault", 600.0);
            sb.cfg.loopHighLimitTrip  = ebJsonNum(params,  "high_limit_trip", 500.0);
            sb.cfg.loopOutMin         = ebJsonNum(params,  "out_min", 0.0);
            sb.cfg.loopOutMax         = ebJsonNum(params,  "out_max", 100.0);
            sb.cfg.loopReverseActing  = ebJsonBool(params, "reverse_acting", false);
            break;
    }
    return sb;
}

void hydrateEquipmentBundlesFromDb(sqlite3* db = null, bool preserveRuntimeState = false) {
    if (db is null) db = g_db;
    if (db is null) return;

    EquipmentBundleRow[] rows = loadEquipmentBundlesFromDb(db);
    if (rows.length > 0) {
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('CYL', 'Supervised fluid/pneumatic cylinder bundles');");
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('MOVER', 'Supervised IC engine & VFD prime mover bundles');");
        execSql(db, "INSERT OR IGNORE INTO sys_families (name, description) VALUES ('LOOP', 'Supervised PID process loop bundles');");
        synchronized (g_block_mutex) {
            static immutable string[2][3] famDefs = [
                ["CYL",   "Supervised fluid/pneumatic cylinder bundles"],
                ["MOVER", "Supervised IC engine & VFD prime mover bundles"],
                ["LOOP",  "Supervised PID process loop bundles"],
            ];
            foreach (fd; famDefs) {
                bool found = false;
                foreach (ref f; g_families) {
                    if (sanitizeFamilyIdent(f.name).toUpper() == fd[0]) { found = true; break; }
                }
                if (!found) g_families ~= FamilyDef(fd[0], fd[1]);
            }
        }
    }

    if (g_mech_shm !is null) {
        foreach (ref r; rows) {
            ensureBundleBlackboardSlotsRegistered(db, r);
        }
    }

    SupervisedBundle[MECH_MAX_EQUIPMENT_BUNDLES] staged;
    uint stagedCount = 0;
    foreach (ref r; rows) {
        if (stagedCount >= MECH_MAX_EQUIPMENT_BUNDLES) break;
        staged[stagedCount++] = buildSupervisedBundleFromRow(r);
    }

    g_bundle_mutex.lock();
    {
        scope(exit) g_bundle_mutex.unlock();
        for (uint i = 0; i < stagedCount; ++i) {
            bool matched = false;
            if (preserveRuntimeState) {
                for (uint k = 0; k < g_bundle_count; ++k) {
                    if (g_bundles[k].cfg.kind == staged[i].cfg.kind &&
                        shmAsciiEqualsCI(g_bundles[k].cfg.name[0 .. g_bundles[k].cfg.nameLen],
                                         staged[i].cfg.name[0 .. staged[i].cfg.nameLen])) {
                        staged[i].faultCode          = g_bundles[k].faultCode;
                        staged[i].prevFaultReset     = g_bundles[k].prevFaultReset;
                        staged[i].cylActiveDir       = g_bundles[k].cylActiveDir;
                        staged[i].cylConfirmed       = g_bundles[k].cylConfirmed;
                        staged[i].cylMoveStartNs     = g_bundles[k].cylMoveStartNs;
                        staged[i].cylLastStrokeMs    = g_bundles[k].cylLastStrokeMs;
                        staged[i].cylLastExtCoil     = g_bundles[k].cylLastExtCoil;
                        staged[i].cylLastRetCoil     = g_bundles[k].cylLastRetCoil;
                        staged[i].moverState         = g_bundles[k].moverState;
                        staged[i].moverPrevCmdRun    = g_bundles[k].moverPrevCmdRun;
                        staged[i].moverStateStartNs  = g_bundles[k].moverStateStartNs;
                        staged[i].moverFireStartNs   = g_bundles[k].moverFireStartNs;
                        staged[i].moverLastStepNs    = g_bundles[k].moverLastStepNs;
                        staged[i].moverSawOilHealthy = g_bundles[k].moverSawOilHealthy;
                        staged[i].moverCurrentCmdRpm = g_bundles[k].moverCurrentCmdRpm;
                        staged[i].loopPrevEnable     = g_bundles[k].loopPrevEnable;
                        staged[i].loopLastSampleNs   = g_bundles[k].loopLastSampleNs;
                        staged[i].loopPwmWindowStartNs = g_bundles[k].loopPwmWindowStartNs;
                        staged[i].loopIntegral       = g_bundles[k].loopIntegral;
                        staged[i].loopPrevPv         = g_bundles[k].loopPrevPv;
                        staged[i].loopHasPrevPv      = g_bundles[k].loopHasPrevPv;
                        staged[i].loopOutputPct      = g_bundles[k].loopOutputPct;
                        matched = true;
                        break;
                    }
                }
            }
            if (g_mech_shm !is null) {
                refreshBundleSlotsIfSchemaChanged(g_mech_shm, staged[i]);
                if (!matched && staged[i].cfg.kind == BundleKind.PrimeMover) {
                    // IEC 60204-1 anti-lunge: require fresh 0 -> 1 rising edge if CmdRun was pre-set at boot
                    staged[i].moverPrevCmdRun = ebReadBool(g_mech_shm, staged[i].gvlSlots[0]);
                }
            }
        }

        for (size_t i = 0; i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
            g_bundles[i] = (i < stagedCount) ? staged[i] : SupervisedBundle.init;
        }
        g_bundle_count = stagedCount;

        uint s0 = atomicLoad!(MemoryOrder.acq)(g_bundle_sim_seq);
        atomicStore!(MemoryOrder.rel)(g_bundle_sim_seq, s0 + 1U);
        for (size_t i = 0; i < MECH_MAX_EQUIPMENT_BUNDLES; ++i) {
            if (i < stagedCount && staged[i].cfg.enabled) {
                EquipmentBundleSimSnap sn;
                sn.used           = true;
                sn.kind           = staged[i].cfg.kind;
                sn.subMode        = staged[i].cfg.subMode;
                sn.name           = staged[i].cfg.name;
                sn.nameLen        = staged[i].cfg.nameLen;
                for (size_t p = 0; p < 7; ++p) {
                    sn.pins[p].tagRef = staged[i].pins[p].tagRef;
                    sn.pins[p].tagLen = staged[i].pins[p].tagLen;
                    sn.pins[p].invert = staged[i].pins[p].invert;
                }
                sn.cylSimStrokeMs  = staged[i].cfg.cylSimStrokeMs > 10 ? staged[i].cfg.cylSimStrokeMs : 250;
                sn.moverIdleRpm    = staged[i].cfg.moverIdleRpm;
                sn.moverMinRpm     = staged[i].cfg.moverMinRpm;
                sn.moverMaxRpm     = staged[i].cfg.moverMaxRpm;
                sn.moverSlewRpmSec = staged[i].cfg.moverSlewRpmPerSec;
                sn.loopReverse     = staged[i].cfg.loopReverseActing;
                g_bundle_sim_snaps[i] = sn;
            } else {
                g_bundle_sim_snaps[i] = EquipmentBundleSimSnap.init;
            }
        }
        atomicFence!(MemoryOrder.rel)();
        atomicStore!(MemoryOrder.rel)(g_bundle_sim_seq, s0 + 2U);
    }

    if (g_mech_shm !is null && stagedCount > 0) {
        bundleSupervisorIngress(g_mech_shm, monotonicNs());
    }
}

JSONValue equipmentBundleRowToJson(ref const(EquipmentBundleRow) r) {
    JSONValue j = parseJSON("{}");
    j["id"]          = JSONValue(r.id);
    j["bundle_name"] = JSONValue(r.bundle_name);
    j["bundle_kind"] = JSONValue(r.bundle_kind);
    j["sub_mode"]    = JSONValue(r.sub_mode);
    j["sheet_name"]  = JSONValue(r.sheet_name.length ? r.sheet_name : "Main Sheet");
    j["canvas_x"]    = JSONValue(r.canvas_x);
    j["canvas_y"]    = JSONValue(r.canvas_y);
    j["enabled"]     = JSONValue(r.enabled != 0 ? 1 : 0);
    j["owner_block"] = JSONValue(r.owner_block);
    try { j["pins"]   = parseJSON(r.pins_json);   } catch (Exception) { j["pins"]   = parseJSON("{}"); }
    try { j["params"] = parseJSON(r.params_json); } catch (Exception) { j["params"] = parseJSON("{}"); }
    j["pins_json"]   = JSONValue(r.pins_json);
    j["params_json"] = JSONValue(r.params_json);
    return j;
}

EquipmentBundleRow parseEquipmentBundleFromJson(JSONValue jb, EquipmentBundleRow base = EquipmentBundleRow.init) {
    EquipmentBundleRow r = base;
    r.bundle_name = sanitizeBundleIdent(ebJsonStr(jb, "bundle_name", ebJsonStr(jb, "name", r.bundle_name)));
    r.bundle_kind = normalizeBundleKindStr(ebJsonStr(jb, "bundle_kind", ebJsonStr(jb, "kind", r.bundle_kind)));
    r.sub_mode    = normalizeBundleSubModeStr(r.bundle_kind, ebJsonStr(jb, "sub_mode", r.sub_mode));
    r.sheet_name  = ebJsonStr(jb, "sheet_name", r.sheet_name.length ? r.sheet_name : "Main Sheet").strip();
    if (r.sheet_name.length == 0) r.sheet_name = "Main Sheet";
    r.canvas_x    = ebJsonNum(jb, "canvas_x", ebJsonNum(jb, "pos_x", r.canvas_x));
    r.canvas_y    = ebJsonNum(jb, "canvas_y", ebJsonNum(jb, "pos_y", r.canvas_y));
    r.enabled     = ebJsonInt(jb, "enabled", r.enabled) != 0 ? 1 : 0;
    r.owner_block = sanitizeOwnerBlockIdent(ebJsonStr(jb, "owner_block", r.owner_block));

    if ("pins" in jb && jb["pins"].type == JSONType.object) {
        r.pins_json = canonicalizeBundlePinsJson(r.bundle_kind, jb["pins"].toString());
    } else if ("pins_json" in jb && jb["pins_json"].type == JSONType.string) {
        r.pins_json = canonicalizeBundlePinsJson(r.bundle_kind, jb["pins_json"].str);
    } else {
        r.pins_json = canonicalizeBundlePinsJson(r.bundle_kind, r.pins_json);
    }

    if ("params" in jb && jb["params"].type == JSONType.object) {
        r.params_json = canonicalizeBundleParamsJson(r.bundle_kind, r.sub_mode, jb["params"].toString());
    } else if ("params_json" in jb && jb["params_json"].type == JSONType.string) {
        r.params_json = canonicalizeBundleParamsJson(r.bundle_kind, r.sub_mode, jb["params_json"].str);
    } else {
        r.params_json = canonicalizeBundleParamsJson(r.bundle_kind, r.sub_mode, r.params_json);
    }
    return r;
}

JSONValue buildEquipmentBundlesListJson() {
    JSONValue root = parseJSON("{}");
    JSONValue[] arr;
    synchronized (g_db_mutex) {
        if (g_db !is null) {
            auto rows = loadEquipmentBundlesFromDb(g_db);
            foreach (ref r; rows) arr ~= equipmentBundleRowToJson(r);
        }
    }
    root["ok"]                = JSONValue(true);
    root["equipment_bundles"] = JSONValue(arr);
    return root;
}

bool saveEquipmentBundleAndHydrate(JSONValue jb, out string errMsg) {
    errMsg = "";
    synchronized (g_db_mutex) {
        if (g_db is null) { errMsg = "Active SQLite cartridge unavailable"; return false; }
        auto existing = loadEquipmentBundlesFromDb(g_db);
        string reqName = sanitizeBundleIdent(ebJsonStr(jb, "bundle_name", ebJsonStr(jb, "name", "")));
        EquipmentBundleRow base = EquipmentBundleRow.init;
        string prevKind = "";
        foreach (ref ex; existing) {
            if (ex.bundle_name.toLower() == reqName.toLower()) {
                base = ex;
                prevKind = ex.bundle_kind;
                break;
            }
        }
        auto row = parseEquipmentBundleFromJson(jb, base);
        if (prevKind.length > 0 && prevKind != row.bundle_kind) {
            dropBundleGvlSlotsAndDbRows(g_db, base.bundle_name, prevKind);
        }
        if (!upsertEquipmentBundleOnDb(g_db, row, errMsg)) return false;
        hydrateEquipmentBundlesFromDb(g_db, true);
    }
    import runtime.sdk_codegen : generateMechSdkFiles;
    generateMechSdkFiles(true);
    return true;
}

bool deleteEquipmentBundleAndHydrate(string rawName, out string errMsg) {
    errMsg = "";
    string cleanName = sanitizeBundleIdent(rawName);
    if (cleanName.length == 0) { errMsg = "Missing bundle_name"; return false; }

    synchronized (g_db_mutex) {
        if (g_db is null) { errMsg = "Active SQLite cartridge unavailable"; return false; }
        string oldKind = "";
        auto existing = loadEquipmentBundlesFromDb(g_db);
        foreach (ref ex; existing) {
            if (ex.bundle_name.toLower() == cleanName.toLower()) {
                cleanName = ex.bundle_name;
                oldKind   = ex.bundle_kind;
                break;
            }
        }
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(g_db, "DELETE FROM equipment_bundles WHERE lower(bundle_name)=lower(?1);", -1, &stmt, null) != SQLITE_OK) {
            errMsg = "Failed preparing equipment_bundles delete";
            return false;
        }
        sqlite3_bind_text(stmt, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(stmt);
        sqlite3_finalize(stmt);

        dropBundleGvlSlotsAndDbRows(g_db, cleanName, oldKind);
        hydrateEquipmentBundlesFromDb(g_db, true);
    }
    import runtime.sdk_codegen : generateMechSdkFiles;
    generateMechSdkFiles(true);
    return true;
}
