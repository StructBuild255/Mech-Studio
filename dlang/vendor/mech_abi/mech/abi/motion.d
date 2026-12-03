module mech.abi.motion;

// ============================================================================
// Canonical Mech-ABI v0.5.0 Multi-Bus Motion & CiA 402 Tag Contract
// MIT-licensed shared boundary between Mech-EtherCAT, CAN/RS485/EPL sidecars,
// and Mech-Studio. Preserves 100% seamless compatibility with MOTION.AXIS0..7
// when bus_id == "ECAT" (default) while supporting MOTION.<BUS>.* namespaces.
// ============================================================================

enum string MOTION_FAMILY      = "MOTION";
enum string MOTION_BUS_ECAT    = "ECAT";
enum string MOTION_BUS_CAN0    = "CAN0";
enum string MOTION_BUS_RS485   = "RS485";
enum string MOTION_BUS_EPL     = "EPL";
enum size_t MOTION_MAX_AXES    = 8;

static immutable string[4] MOTION_STANDARD_BUSES = [
    MOTION_BUS_ECAT,
    MOTION_BUS_CAN0,
    MOTION_BUS_RS485,
    MOTION_BUS_EPL,
];

// CiA 402 Modes of Operation (CoE 0x6060 / 0x6061)
enum byte CIA402_MODE_NONE = 0;
enum byte CIA402_MODE_PP   = 1; // Profile Position
enum byte CIA402_MODE_PV   = 3; // Profile Velocity
enum byte CIA402_MODE_HM   = 6; // Homing
enum byte CIA402_MODE_CSP  = 8; // Cyclic Synchronous Position

// CiA 402 Controlword (CoE 0x6040) Commands & Bits
enum ushort CIA402_CW_DISABLE_VOLTAGE    = 0x0000;
enum ushort CIA402_CW_QUICK_STOP         = 0x0002;
enum ushort CIA402_CW_SHUTDOWN           = 0x0006;
enum ushort CIA402_CW_SWITCH_ON          = 0x0007;
enum ushort CIA402_CW_ENABLE_OPERATION   = 0x000F;
enum ushort CIA402_CW_FAULT_RESET        = 0x0080;
enum ushort CIA402_CW_BIT_NEW_SETPOINT   = (1u << 4); // 0x0010 (PP/HM start)
enum ushort CIA402_CW_BIT_CHANGE_IMMED   = (1u << 5); // 0x0020 (PP immediate)
enum ushort CIA402_CW_BIT_HALT           = (1u << 8); // 0x0100

// CiA 402 Statusword (CoE 0x6041) Masks & States
enum ushort CIA402_SW_MASK_NOT_READY     = 0x004F;
enum ushort CIA402_SW_MASK_STD           = 0x006F;
enum ushort CIA402_SW_SWITCH_ON_DISABLED = 0x0040;
enum ushort CIA402_SW_READY_TO_SWITCH_ON = 0x0021;
enum ushort CIA402_SW_SWITCHED_ON        = 0x0023;
enum ushort CIA402_SW_OPERATION_ENABLED  = 0x0027;
enum ushort CIA402_SW_QUICK_STOP_ACTIVE  = 0x0007;
enum ushort CIA402_SW_BIT_FAULT          = (1u << 3);  // 0x0008
enum ushort CIA402_SW_BIT_TARGET_REACHED = (1u << 10); // 0x0400
enum ushort CIA402_SW_BIT_SETPOINT_ACK   = (1u << 12); // 0x1000

// Bus Health Suffixes under MOTION.<BUS>.<Suffix>
enum string BUS_SUFFIX_HEARTBEAT       = "Heartbeat";
enum string BUS_SUFFIX_BUS_UP          = "BusUp";
enum string BUS_SUFFIX_SLAVE_COUNT     = "SlaveCount";
enum string BUS_SUFFIX_WKC_EXPECTED    = "WkcExpected";
enum string BUS_SUFFIX_WKC_ACTUAL      = "WkcActual";
enum string BUS_SUFFIX_CYCLE_JITTER_US = "CycleJitterUs";

// EtherCAT Master Default Bus Telemetry Tags (MOTION.ECAT.*)
enum string ECAT_TAG_HEARTBEAT       = "MOTION.ECAT.Heartbeat";
enum string ECAT_TAG_BUS_UP          = "MOTION.ECAT.BusUp";
enum string ECAT_TAG_SLAVE_COUNT     = "MOTION.ECAT.SlaveCount";
enum string ECAT_TAG_WKC_EXPECTED    = "MOTION.ECAT.WkcExpected";
enum string ECAT_TAG_WKC_ACTUAL      = "MOTION.ECAT.WkcActual";
enum string ECAT_TAG_CYCLE_JITTER_US = "MOTION.ECAT.CycleJitterUs";

// Per-Axis Suffixes under MOTION.[<BUS>.]AXIS<n>.<Suffix>
enum string AXIS_SUFFIX_ENABLE         = "Enable";
enum string AXIS_SUFFIX_FAULT_RESET    = "FaultReset";
enum string AXIS_SUFFIX_JOG_FWD        = "JogFwd";
enum string AXIS_SUFFIX_JOG_REV        = "JogRev";
enum string AXIS_SUFFIX_MOVE_ABS       = "MoveAbs";
enum string AXIS_SUFFIX_HOME           = "Home";
enum string AXIS_SUFFIX_QUICK_STOP     = "QuickStop";
enum string AXIS_SUFFIX_MODE           = "Mode";
enum string AXIS_SUFFIX_TARGET_POS     = "TargetPos";
enum string AXIS_SUFFIX_JOG_VEL        = "JogVel";
enum string AXIS_SUFFIX_PROFILE_VEL    = "ProfileVel";
enum string AXIS_SUFFIX_ACCEL          = "Accel";
enum string AXIS_SUFFIX_DECEL          = "Decel";
enum string AXIS_SUFFIX_DOUT_MASK      = "DoutMask";
enum string AXIS_SUFFIX_OUT1_CMD       = "Out1Cmd";
enum string AXIS_SUFFIX_OUT2_CMD       = "Out2Cmd";
enum string AXIS_SUFFIX_MANUAL_LEASE   = "ManualLease";

enum string AXIS_SUFFIX_STATUSWORD     = "Statusword";
enum string AXIS_SUFFIX_READY          = "Ready";
enum string AXIS_SUFFIX_ENABLED        = "Enabled";
enum string AXIS_SUFFIX_FAULT          = "Fault";
enum string AXIS_SUFFIX_TARGET_REACHED = "TargetReached";
enum string AXIS_SUFFIX_ERROR_CODE     = "ErrorCode";
enum string AXIS_SUFFIX_ACTUAL_POS     = "ActualPos";
enum string AXIS_SUFFIX_ACTUAL_VEL     = "ActualVel";
enum string AXIS_SUFFIX_DIN_MASK       = "DinMask";
enum string AXIS_SUFFIX_IN3            = "In3";
enum string AXIS_SUFFIX_IN4            = "In4";
enum string AXIS_SUFFIX_IN5            = "In5";
enum string AXIS_SUFFIX_IN6            = "In6";
enum string AXIS_SUFFIX_OUT1           = "Out1";
enum string AXIS_SUFFIX_OUT2           = "Out2";

/// True when `busId` is empty or case-insensitively equals `"ECAT"`.
bool isDefaultEcatBus(const(char)[] busId) @nogc nothrow pure {
    size_t a = 0;
    size_t b = busId.length;
    while (a < b && (busId[a] == ' ' || busId[a] == '\t')) a++;
    while (b > a && (busId[b - 1] == ' ' || busId[b - 1] == '\t')) b--;
    auto s = busId[a .. b];
    if (s.length == 0) return true;
    if (s.length != 4) return false;
    char c0 = (s[0] >= 'a' && s[0] <= 'z') ? cast(char)(s[0] - 32) : s[0];
    char c1 = (s[1] >= 'a' && s[1] <= 'z') ? cast(char)(s[1] - 32) : s[1];
    char c2 = (s[2] >= 'a' && s[2] <= 'z') ? cast(char)(s[2] - 32) : s[2];
    char c3 = (s[3] >= 'a' && s[3] <= 'z') ? cast(char)(s[3] - 32) : s[3];
    return c0 == 'E' && c1 == 'C' && c2 == 'A' && c3 == 'T';
}

/// Sanitize `busId` uppercase into `outBus` (defaults to `"ECAT"` if empty).
size_t normalizeMotionBusId(ref char[16] outBus, const(char)[] busId) @nogc nothrow pure {
    foreach (ref c; outBus) c = 0;
    size_t p = 0;
    foreach (ch; busId) {
        char u = ch;
        if (u >= 'a' && u <= 'z') u = cast(char)(u - 32);
        if ((u >= 'A' && u <= 'Z') || (u >= '0' && u <= '9') || u == '_') {
            if (p + 1 < outBus.length) outBus[p++] = u;
        }
    }
    if (p == 0) {
        outBus[0] = 'E'; outBus[1] = 'C'; outBus[2] = 'A'; outBus[3] = 'T';
        return 4;
    }
    return p;
}

/// Format `"<BUS>.<suffix>"` into `outBuf` (short name under `MOTION` family).
size_t formatMotionBusShortName(ref char[48] outBuf, const(char)[] busId, const(char)[] suffix) @nogc nothrow pure {
    foreach (ref c; outBuf) c = 0;
    char[16] cleanBus = 0;
    size_t bl = normalizeMotionBusId(cleanBus, busId);
    size_t p = 0;
    for (size_t i = 0; i < bl && p + 1 < outBuf.length; ++i) outBuf[p++] = cleanBus[i];
    if (p + 1 < outBuf.length) outBuf[p++] = '.';
    for (size_t i = 0; i < suffix.length && p + 1 < outBuf.length; ++i) outBuf[p++] = suffix[i];
    outBuf[p] = 0;
    return p;
}

/// Format `"MOTION.<BUS>.<suffix>"` (e.g. `"MOTION.ECAT.BusUp"`, `"MOTION.CAN0.Heartbeat"`).
size_t formatMotionBusHealthTag(ref char[64] outBuf, const(char)[] busId, const(char)[] suffix) @nogc nothrow pure {
    foreach (ref c; outBuf) c = 0;
    enum string pfx = "MOTION.";
    for (size_t i = 0; i < pfx.length; ++i) outBuf[i] = pfx[i];
    char[48] shortBuf = 0;
    size_t sl = formatMotionBusShortName(shortBuf, busId, suffix);
    size_t p = pfx.length;
    for (size_t i = 0; i < sl && p + 1 < outBuf.length; ++i) outBuf[p++] = shortBuf[i];
    outBuf[p] = 0;
    return p;
}

/// Format `"AXIS<axisIdx>.<suffix>"` (when `busId` is `"ECAT"`/empty) or `"<BUS>.AXIS<axisIdx>.<suffix>"` into `outBuf`.
size_t formatBusAxisShortName(ref char[48] outBuf, const(char)[] busId, uint axisIdx, const(char)[] suffix) @nogc nothrow pure {
    if (isDefaultEcatBus(busId)) {
        return formatAxisShortName(outBuf, axisIdx, suffix);
    }
    foreach (ref c; outBuf) c = 0;
    char[16] cleanBus = 0;
    size_t bl = normalizeMotionBusId(cleanBus, busId);
    size_t p = 0;
    for (size_t i = 0; i < bl && p + 1 < outBuf.length; ++i) outBuf[p++] = cleanBus[i];
    if (p + 1 < outBuf.length) outBuf[p++] = '.';
    char[48] axPart = 0;
    size_t al = formatAxisShortName(axPart, axisIdx, suffix);
    for (size_t i = 0; i < al && p + 1 < outBuf.length; ++i) outBuf[p++] = axPart[i];
    outBuf[p] = 0;
    return p;
}

/// Format `"MOTION.AXIS<axisIdx>.<suffix>"` (for `ECAT`) or `"MOTION.<BUS>.AXIS<axisIdx>.<suffix>"` (for `CAN0`/`RS485`/`EPL`).
size_t formatBusAxisFullTag(ref char[64] outBuf, const(char)[] busId, uint axisIdx, const(char)[] suffix) @nogc nothrow pure {
    if (isDefaultEcatBus(busId)) {
        return formatAxisFullTag(outBuf, axisIdx, suffix);
    }
    foreach (ref c; outBuf) c = 0;
    enum string pfx = "MOTION.";
    for (size_t i = 0; i < pfx.length; ++i) outBuf[i] = pfx[i];
    char[48] shortBuf = 0;
    size_t sl = formatBusAxisShortName(shortBuf, busId, axisIdx, suffix);
    size_t p = pfx.length;
    for (size_t i = 0; i < sl && p + 1 < outBuf.length; ++i) outBuf[p++] = shortBuf[i];
    outBuf[p] = 0;
    return p;
}

/// Format `"AXIS<axisIdx>.<suffix>"` into a caller stack buffer without GC allocation.
size_t formatAxisShortName(ref char[48] outBuf, uint axisIdx, const(char)[] suffix) @nogc nothrow pure {
    foreach (ref c; outBuf) c = 0;
    outBuf[0] = 'A';
    outBuf[1] = 'X';
    outBuf[2] = 'I';
    outBuf[3] = 'S';
    size_t p = 4;
    if (axisIdx >= 10) {
        outBuf[p++] = cast(char)('0' + ((axisIdx / 10) % 10));
    }
    outBuf[p++] = cast(char)('0' + (axisIdx % 10));
    outBuf[p++] = '.';
    size_t rem = (outBuf.length - 1) - p;
    size_t cl = suffix.length < rem ? suffix.length : rem;
    for (size_t i = 0; i < cl; ++i) {
        outBuf[p + i] = suffix[i];
    }
    outBuf[p + cl] = 0;
    return p + cl;
}

/// Format `"MOTION.AXIS<axisIdx>.<suffix>"` into a caller stack buffer without GC allocation.
size_t formatAxisFullTag(ref char[64] outBuf, uint axisIdx, const(char)[] suffix) @nogc nothrow pure {
    foreach (ref c; outBuf) c = 0;
    enum string pfx = "MOTION.";
    for (size_t i = 0; i < pfx.length; ++i) outBuf[i] = pfx[i];
    char[48] shortBuf = 0;
    size_t sl = formatAxisShortName(shortBuf, axisIdx, suffix);
    size_t rem = (outBuf.length - 1) - pfx.length;
    size_t cl = sl < rem ? sl : rem;
    for (size_t i = 0; i < cl; ++i) outBuf[pfx.length + i] = shortBuf[i];
    outBuf[pfx.length + cl] = 0;
    return pfx.length + cl;
}
