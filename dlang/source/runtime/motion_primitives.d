module runtime.motion_primitives;

version (Have_mech_abi) {
    import mech.abi.motion;
    static assert(MOTION_FAMILY == "MOTION");
    static assert(ECAT_TAG_BUS_UP == "MOTION.ECAT.BusUp");
    static assert(AXIS_SUFFIX_ENABLE == "Enable");
    static assert(AXIS_SUFFIX_FAULT_RESET == "FaultReset");
    static assert(AXIS_SUFFIX_JOG_FWD == "JogFwd");
    static assert(AXIS_SUFFIX_JOG_REV == "JogRev");
    static assert(AXIS_SUFFIX_MOVE_ABS == "MoveAbs");
    static assert(AXIS_SUFFIX_HOME == "Home");
    static assert(AXIS_SUFFIX_QUICK_STOP == "QuickStop");
    static assert(AXIS_SUFFIX_MODE == "Mode");
    static assert(AXIS_SUFFIX_TARGET_POS == "TargetPos");
    static assert(AXIS_SUFFIX_JOG_VEL == "JogVel");
    static assert(AXIS_SUFFIX_PROFILE_VEL == "ProfileVel");
    static assert(AXIS_SUFFIX_ACCEL == "Accel");
    static assert(AXIS_SUFFIX_DECEL == "Decel");
    static assert(AXIS_SUFFIX_DOUT_MASK == "DoutMask");
    static assert(AXIS_SUFFIX_OUT1_CMD == "Out1Cmd");
    static assert(AXIS_SUFFIX_OUT2_CMD == "Out2Cmd");
    static assert(AXIS_SUFFIX_READY == "Ready");
    static assert(AXIS_SUFFIX_ENABLED == "Enabled");
    static assert(AXIS_SUFFIX_FAULT == "Fault");
    static assert(AXIS_SUFFIX_TARGET_REACHED == "TargetReached");
    static assert(AXIS_SUFFIX_ERROR_CODE == "ErrorCode");
    static assert(AXIS_SUFFIX_ACTUAL_POS == "ActualPos");
    static assert(AXIS_SUFFIX_ACTUAL_VEL == "ActualVel");
    static assert(AXIS_SUFFIX_DIN_MASK == "DinMask");
    static assert(AXIS_SUFFIX_IN3 == "In3");
    static assert(AXIS_SUFFIX_IN6 == "In6");
    static assert(AXIS_SUFFIX_OUT1 == "Out1");
    static assert(AXIS_SUFFIX_OUT2 == "Out2");
    static assert(AXIS_SUFFIX_MANUAL_LEASE == "ManualLease");
    static assert(AXIS_SUFFIX_STATUSWORD == "Statusword");
} else version (Require_mech_abi) {
    static assert(false, "Require_mech_abi enabled, but mech.abi.motion was not provided");
}

// ============================================================================
// Shared @nogc nothrow Motion & Control Primitives (FB_PID + FB_Axis)
// Mixed directly into Mech-Studio runtime AND emitted verbatim into mech_sdk.d
// ============================================================================
enum string MECH_SDK_MOTION_PRIMITIVES_D = q{
pragma(mangle, "mech_gvl_find_slot")      private extern(C) int    _mp_find_slot(const(char)* name) nothrow @nogc;
pragma(mangle, "mech_gvl_get_float_slot") private extern(C) double _mp_get_float_slot(int idx) nothrow @nogc;
pragma(mangle, "mech_gvl_set_float_slot") private extern(C) void   _mp_set_float_slot(int idx, double val) nothrow @nogc;
pragma(mangle, "mech_gvl_get_int_slot")   private extern(C) long   _mp_get_int_slot(int idx) nothrow @nogc;
pragma(mangle, "mech_gvl_set_int_slot")   private extern(C) void   _mp_set_int_slot(int idx, long val) nothrow @nogc;
pragma(mangle, "mech_gvl_get_bool_slot")  private extern(C) int    _mp_get_bool_slot(int idx) nothrow @nogc;
pragma(mangle, "mech_gvl_set_bool_slot")  private extern(C) void   _mp_set_bool_slot(int idx, int val) nothrow @nogc;
pragma(mangle, "mech_axis_tx_begin")      private extern(C) uint   _mp_axis_tx_begin(int modeSlotIdx) nothrow @nogc;
pragma(mangle, "mech_axis_tx_commit")     private extern(C) void   _mp_axis_tx_commit(int modeSlotIdx, uint oddToken) nothrow @nogc;

private bool _mpIsFinite(double x) pure nothrow @nogc @safe {
    return (x == x) && ((x - x) == 0.0);
}

private double _mpAbs(double x) pure nothrow @nogc @safe {
    return x < 0.0 ? -x : x;
}

private void _mpReleaseFence() nothrow @nogc {
    import core.atomic : atomicFence, MemoryOrder;
    atomicFence!(MemoryOrder.rel)();
}

private double _mpClamp(double v, double lo, double hi) pure nothrow @nogc @safe {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/// Deterministic @nogc nothrow PID Function Block suitable for DC motor + encoder
/// loops (e.g. P1AM-200 wiper-motor actuator), velocity/position trim, and thermal loops.
/// Features symmetric deadband, derivative-on-measurement (zero setpoint kick),
/// dynamic integral anti-windup within [OutMin, OutMax], and bumpless manual/auto transfer.
struct FB_PID {
    double Kp            = 1.0;
    double Ki            = 0.0;
    double Kd            = 0.0;
    double SampleTimeSec = 0.01;
    double Deadband      = 0.0;
    double OutMin        = -100.0;
    double OutMax        = 100.0;
    double ManualOut     = 0.0;
    bool   Enable        = true;

    double Output         = 0.0;
    double Error          = 0.0;
    double IntegralTerm   = 0.0;
    double DerivativeTerm = 0.0;
    bool   Saturated      = false;

    private double _prevPv    = 0.0;
    private bool   _hasPrevPv = false;
    private bool   _inManual  = false;

    this(double kp, double ki, double kd,
         double sampleTimeSec = 0.01,
         double outMin = -100.0,
         double outMax = 100.0,
         double deadband = 0.0) pure nothrow @nogc @safe {
        this.Kp            = kp;
        this.Ki            = ki;
        this.Kd            = kd;
        this.SampleTimeSec = sampleTimeSec;
        this.OutMin        = outMin;
        this.OutMax        = outMax;
        this.Deadband      = deadband;
        this.Enable        = true;
    }

    void reset(double initialOut = 0.0) pure nothrow @nogc @safe {
        double lo = OutMin <= OutMax ? OutMin : OutMax;
        double hi = OutMin <= OutMax ? OutMax : OutMin;
        double initClamped = _mpIsFinite(initialOut) ? _mpClamp(initialOut, lo, hi) : 0.0;
        Output         = initClamped;
        Error          = 0.0;
        IntegralTerm   = 0.0;
        DerivativeTerm = 0.0;
        Saturated      = false;
        _prevPv        = 0.0;
        _hasPrevPv     = false;
        _inManual      = false;
    }

    double step(double setpoint, double measurement, bool enable, double manualOut) pure nothrow @nogc @safe {
        double lo = OutMin <= OutMax ? OutMin : OutMax;
        double hi = OutMin <= OutMax ? OutMax : OutMin;
        double sp = _mpIsFinite(setpoint) ? setpoint : 0.0;
        double pv = _mpIsFinite(measurement) ? measurement : 0.0;
        double man = _mpIsFinite(manualOut) ? _mpClamp(manualOut, lo, hi) : _mpClamp(0.0, lo, hi);

        if (!enable) {
            Output         = man;
            IntegralTerm   = man;
            DerivativeTerm = 0.0;
            Error          = 0.0;
            Saturated      = false;
            _prevPv        = pv;
            _hasPrevPv     = true;
            _inManual      = true;
            return Output;
        }

        double dt = (_mpIsFinite(SampleTimeSec) && SampleTimeSec >= 1e-6) ? SampleTimeSec : 1e-6;
        double db = (_mpIsFinite(Deadband) && Deadband > 0.0) ? Deadband : 0.0;
        double rawErr = sp - pv;
        double effErr = (db > 0.0 && _mpAbs(rawErr) <= db) ? 0.0 : rawErr;
        Error = effErr;

        double kp = _mpIsFinite(Kp) ? Kp : 0.0;
        double ki = _mpIsFinite(Ki) ? Ki : 0.0;
        double kd = _mpIsFinite(Kd) ? Kd : 0.0;
        double pTerm = kp * effErr;

        if (_inManual) {
            // Bumpless manual-to-auto transition: match previous tracked output on the switch scan
            _prevPv    = pv;
            _hasPrevPv = true;
            _inManual  = false;
            DerivativeTerm = 0.0;
            if (ki != 0.0) {
                IntegralTerm = Output - pTerm;
                Output = _mpClamp(pTerm + IntegralTerm, lo, hi);
                Saturated = (Output <= lo || Output >= hi);
                return Output;
            } else {
                IntegralTerm = 0.0;
            }
        }

        if (_hasPrevPv && kd != 0.0) {
            DerivativeTerm = -kd * (pv - _prevPv) / dt;
        } else {
            DerivativeTerm = 0.0;
        }
        _prevPv    = pv;
        _hasPrevPv = true;

        double candI = (ki != 0.0) ? (IntegralTerm + ki * effErr * dt) : 0.0;
        double unsat = pTerm + candI + DerivativeTerm;

        if (unsat > hi) {
            Output    = hi;
            Saturated = true;
            if (ki != 0.0) {
                if (candI < IntegralTerm) IntegralTerm = candI;
                double maxI = hi - pTerm;
                if (IntegralTerm > maxI && maxI >= 0.0) IntegralTerm = maxI;
            } else {
                IntegralTerm = 0.0;
            }
        } else if (unsat < lo) {
            Output    = lo;
            Saturated = true;
            if (ki != 0.0) {
                if (candI > IntegralTerm) IntegralTerm = candI;
                double minI = lo - pTerm;
                if (IntegralTerm < minI && minI <= 0.0) IntegralTerm = minI;
            } else {
                IntegralTerm = 0.0;
            }
        } else {
            IntegralTerm = candI;
            Output       = unsat;
            Saturated    = false;
        }

        return Output;
    }

    double step(double setpoint, double measurement) pure nothrow @nogc @safe {
        return step(setpoint, measurement, this.Enable, this.ManualOut);
    }
}

private const(char)* _mpFormatAxisTagZ(ref char[64] buf, uint axisIdx, const(char)[] suffix) pure nothrow @nogc {
    enum string pfx = "MOTION.AXIS";
    size_t pos = 0;
    buf[0 .. pfx.length] = pfx[];
    pos = pfx.length;

    char[12] digits;
    size_t nd = 0;
    uint v = axisIdx;
    if (v == 0) {
        digits[0] = '0';
        nd = 1;
    } else {
        while (v > 0 && nd < digits.length) {
            digits[nd++] = cast(char)('0' + (v % 10));
            v /= 10;
        }
    }
    for (size_t i = 0; i < nd && pos + 1 < buf.length; ++i) {
        buf[pos++] = digits[nd - 1 - i];
    }
    if (pos + 1 < buf.length) buf[pos++] = '.';
    size_t rem = (buf.length - 1) - pos;
    size_t n = suffix.length < rem ? suffix.length : rem;
    for (size_t i = 0; i < n; ++i) buf[pos + i] = suffix[i];
    pos += n;
    buf[pos] = '\0';
    return buf.ptr;
}

/// Deterministic @nogc nothrow High-Level Motion Axis Wrapper binding to
/// MOTION.AXIS<n>.* tags in /dev/shm/mech_gvl (driven by mech-ethercat CiA 402
/// or any compliant MOTION.AXIS<n>.* actuator driver).
struct FB_Axis {
    uint axisIndex = 0;

    // Live status outputs updated by poll()
    bool   BusUp         = false;
    bool   ManualLease   = false;
    bool   Ready         = false;
    bool   Enabled       = false;
    bool   Fault         = false;
    bool   TargetReached = false;
    long   Statusword    = 0;
    long   ErrorCode     = 0;
    double ActualPos     = 0.0;
    double ActualVel     = 0.0;
    long   DinMask       = 0;
    bool   In3           = false;
    bool   In4           = false;
    bool   In5           = false;
    bool   In6           = false;
    bool   Out1          = false;
    bool   Out2          = false;

    // Cached SHM slot indices (-1 = unbound, resolved lazily @nogc)
    private int _sBusUp       = -1;
    private int _sManualLease = -1;
    private int _sEnable      = -1;
    private int _sFaultReset  = -1;
    private int _sJogFwd      = -1;
    private int _sJogRev      = -1;
    private int _sMoveAbs     = -1;
    private int _sHome        = -1;
    private int _sQuickStop   = -1;
    private int _sMode        = -1;
    private int _sTargetPos   = -1;
    private int _sJogVel      = -1;
    private int _sProfileVel  = -1;
    private int _sAccel       = -1;
    private int _sDecel       = -1;
    private int _sDoutMask    = -1;
    private int _sOut1Cmd     = -1;
    private int _sOut2Cmd     = -1;

    private int _sStatusword  = -1;
    private int _sReady       = -1;
    private int _sEnabled     = -1;
    private int _sFault       = -1;
    private int _sTargetReach = -1;
    private int _sErrorCode   = -1;
    private int _sActualPos   = -1;
    private int _sActualVel   = -1;
    private int _sDinMask     = -1;
    private int _sIn3         = -1;
    private int _sIn4         = -1;
    private int _sIn5         = -1;
    private int _sIn6         = -1;
    private int _sOut1        = -1;
    private int _sOut2        = -1;

    private ubyte _pulseFaultReset = 0;
    private ubyte _pulseMoveAbs    = 0;
    private ubyte _pulseHome       = 0;

    this(uint axisIdx) nothrow @nogc {
        bind(axisIdx);
        poll();
    }

    private int _findAxisSlot(const(char)[] suffix) nothrow @nogc {
        char[64] buf = 0;
        return _mp_find_slot(_mpFormatAxisTagZ(buf, axisIndex, suffix));
    }

    bool bind(uint axisIdx = 0) nothrow @nogc {
        axisIndex     = axisIdx;
        _sBusUp       = _mp_find_slot("MOTION.ECAT.BusUp");
        _sManualLease = _findAxisSlot("ManualLease");
        _sEnable      = _findAxisSlot("Enable");
        _sFaultReset  = _findAxisSlot("FaultReset");
        _sJogFwd      = _findAxisSlot("JogFwd");
        _sJogRev      = _findAxisSlot("JogRev");
        _sMoveAbs     = _findAxisSlot("MoveAbs");
        _sHome        = _findAxisSlot("Home");
        _sQuickStop   = _findAxisSlot("QuickStop");
        _sMode        = _findAxisSlot("Mode");
        _sTargetPos   = _findAxisSlot("TargetPos");
        _sJogVel      = _findAxisSlot("JogVel");
        _sProfileVel  = _findAxisSlot("ProfileVel");
        _sAccel       = _findAxisSlot("Accel");
        _sDecel       = _findAxisSlot("Decel");
        _sDoutMask    = _findAxisSlot("DoutMask");
        _sOut1Cmd     = _findAxisSlot("Out1Cmd");
        _sOut2Cmd     = _findAxisSlot("Out2Cmd");

        _sStatusword  = _findAxisSlot("Statusword");
        _sReady       = _findAxisSlot("Ready");
        _sEnabled     = _findAxisSlot("Enabled");
        _sFault       = _findAxisSlot("Fault");
        _sTargetReach = _findAxisSlot("TargetReached");
        _sErrorCode   = _findAxisSlot("ErrorCode");
        _sActualPos   = _findAxisSlot("ActualPos");
        _sActualVel   = _findAxisSlot("ActualVel");
        _sDinMask     = _findAxisSlot("DinMask");
        _sIn3         = _findAxisSlot("In3");
        _sIn4         = _findAxisSlot("In4");
        _sIn5         = _findAxisSlot("In5");
        _sIn6         = _findAxisSlot("In6");
        _sOut1        = _findAxisSlot("Out1");
        _sOut2        = _findAxisSlot("Out2");
        return (_sEnable >= 0 && _sActualPos >= 0);
    }

    @property bool isBound() const pure nothrow @nogc @safe {
        return (_sEnable >= 0 && _sActualPos >= 0);
    }

    private void _ensureBound() nothrow @nogc {
        if (_sEnable < 0 || _sActualPos < 0) {
            bind(axisIndex);
        }
        if (_sManualLease < 0) {
            _sManualLease = _findAxisSlot("ManualLease");
        }
    }

    private bool _yieldToManual() nothrow @nogc {
        _ensureBound();
        ManualLease = (_sManualLease >= 0) ? (_mp_get_bool_slot(_sManualLease) != 0) : false;
        return ManualLease;
    }

    void poll() nothrow @nogc {
        _ensureBound();
        ManualLease   = (_sManualLease >= 0) ? (_mp_get_bool_slot(_sManualLease) != 0) : false;

        if (ManualLease) {
            // Yield all cyclic command writes cleanly while manual bench override is active
            _pulseFaultReset = 0;
            _pulseMoveAbs    = 0;
            _pulseHome       = 0;
        } else {
            // Auto-release one-shot rising-edge command triggers after 1 full poll interval
            if (_pulseFaultReset > 0) {
                _pulseFaultReset--;
                if (_pulseFaultReset == 0 && _sFaultReset >= 0) _mp_set_bool_slot(_sFaultReset, 0);
            }
            if (_pulseMoveAbs > 0) {
                _pulseMoveAbs--;
                if (_pulseMoveAbs == 0 && _sMoveAbs >= 0) _mp_set_bool_slot(_sMoveAbs, 0);
            }
            if (_pulseHome > 0) {
                _pulseHome--;
                if (_pulseHome == 0 && _sHome >= 0) _mp_set_bool_slot(_sHome, 0);
            }
        }

        BusUp         = (_sBusUp >= 0)       ? (_mp_get_bool_slot(_sBusUp) != 0)       : false;
        Statusword    = (_sStatusword >= 0)  ? _mp_get_int_slot(_sStatusword)          : 0;
        Ready         = (_sReady >= 0)       ? (_mp_get_bool_slot(_sReady) != 0)       : false;
        Enabled       = (_sEnabled >= 0)     ? (_mp_get_bool_slot(_sEnabled) != 0)     : false;
        Fault         = (_sFault >= 0)       ? (_mp_get_bool_slot(_sFault) != 0)       : false;
        TargetReached = (_sTargetReach >= 0) ? (_mp_get_bool_slot(_sTargetReach) != 0) : false;
        ErrorCode     = (_sErrorCode >= 0)   ? _mp_get_int_slot(_sErrorCode)           : 0;
        ActualPos     = (_sActualPos >= 0)   ? _mp_get_float_slot(_sActualPos)         : 0.0;
        ActualVel     = (_sActualVel >= 0)   ? _mp_get_float_slot(_sActualVel)         : 0.0;
        DinMask       = (_sDinMask >= 0)     ? _mp_get_int_slot(_sDinMask)             : 0;
        In3           = (_sIn3 >= 0)         ? (_mp_get_bool_slot(_sIn3) != 0)         : false;
        In4           = (_sIn4 >= 0)         ? (_mp_get_bool_slot(_sIn4) != 0)         : false;
        In5           = (_sIn5 >= 0)         ? (_mp_get_bool_slot(_sIn5) != 0)         : false;
        In6           = (_sIn6 >= 0)         ? (_mp_get_bool_slot(_sIn6) != 0)         : false;
        Out1          = (_sOut1 >= 0)        ? (_mp_get_bool_slot(_sOut1) != 0)        : false;
        Out2          = (_sOut2 >= 0)        ? (_mp_get_bool_slot(_sOut2) != 0)        : false;
    }

    void enable(bool en = true) nothrow @nogc {
        if (_yieldToManual()) return;
        if (en && _sQuickStop >= 0) _mp_set_bool_slot(_sQuickStop, 0);
        if (!en) {
            if (_sJogFwd >= 0)  _mp_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0)  _mp_set_bool_slot(_sJogRev, 0);
            if (_sMoveAbs >= 0) _mp_set_bool_slot(_sMoveAbs, 0);
            _pulseMoveAbs = 0;
        }
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, en ? 1 : 0);
    }

    void resetFault() nothrow @nogc {
        if (_yieldToManual()) return;
        if (_sFaultReset >= 0) {
            _mp_set_bool_slot(_sFaultReset, 1);
            _pulseFaultReset = 2;
        }
    }

    void jog(double vel) nothrow @nogc {
        if (_yieldToManual()) return;
        if (!_mpIsFinite(vel)) vel = 0.0;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sMoveAbs >= 0)   _mp_set_bool_slot(_sMoveAbs, 0);
        if (_sQuickStop >= 0) _mp_set_bool_slot(_sQuickStop, 0);
        _pulseMoveAbs = 0;
        if (_sMode >= 0) _mp_set_int_slot(_sMode, 3); // CiA 402 PV
        if (vel > 0.0) {
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
            if (_sJogVel >= 0) _mp_set_float_slot(_sJogVel, vel);
            _mpReleaseFence();
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 1);
        } else if (vel < 0.0) {
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
            if (_sJogVel >= 0) _mp_set_float_slot(_sJogVel, -vel);
            _mpReleaseFence();
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 1);
        } else {
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
            if (_sJogVel >= 0) _mp_set_float_slot(_sJogVel, 0.0);
        }
    }

    void moveTo(double pos, double vel) nothrow @nogc {
        if (_yieldToManual()) return;
        if (!_mpIsFinite(pos)) return;
        double v = _mpIsFinite(vel) ? _mpAbs(vel) : 0.0;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0)    _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)    _mp_set_bool_slot(_sJogRev, 0);
        if (_sQuickStop >= 0) _mp_set_bool_slot(_sQuickStop, 0);
        if (v > 0.0 && _sProfileVel >= 0) _mp_set_float_slot(_sProfileVel, v);
        if (_sTargetPos >= 0) _mp_set_float_slot(_sTargetPos, pos);
        _mpReleaseFence();
        if (_sMode >= 0)      _mp_set_int_slot(_sMode, 1); // CiA 402 PP
        _mpReleaseFence();
        if (_sMoveAbs >= 0) {
            _mp_set_bool_slot(_sMoveAbs, 1);
            _pulseMoveAbs = 2;
        }
    }

    void home() nothrow @nogc {
        if (_yieldToManual()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0)    _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)    _mp_set_bool_slot(_sJogRev, 0);
        if (_sQuickStop >= 0) _mp_set_bool_slot(_sQuickStop, 0);
        if (_sMode >= 0)      _mp_set_int_slot(_sMode, 6); // CiA 402 HM
        if (_sHome >= 0) {
            _mp_set_bool_slot(_sHome, 1);
            _pulseHome = 2;
        }
    }

    void stop(bool quickStop = false) nothrow @nogc {
        if (_yieldToManual()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0)  _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)  _mp_set_bool_slot(_sJogRev, 0);
        if (_sMoveAbs >= 0) _mp_set_bool_slot(_sMoveAbs, 0);
        if (_sHome >= 0)    _mp_set_bool_slot(_sHome, 0);
        _pulseMoveAbs = 0;
        _pulseHome    = 0;
        if (_sQuickStop >= 0) _mp_set_bool_slot(_sQuickStop, quickStop ? 1 : 0);
    }

    void setOutputs(bool out1, bool out2) nothrow @nogc {
        if (_yieldToManual()) return;
        if (_sOut1Cmd >= 0)  _mp_set_bool_slot(_sOut1Cmd, out1 ? 1 : 0);
        if (_sOut2Cmd >= 0)  _mp_set_bool_slot(_sOut2Cmd, out2 ? 1 : 0);
        if (_sDoutMask >= 0) _mp_set_int_slot(_sDoutMask, (out1 ? 1 : 0) | (out2 ? 2 : 0));
    }

    void setDynamics(double accel, double decel) nothrow @nogc {
        if (_yieldToManual()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_mpIsFinite(accel) && accel > 0.0 && _sAccel >= 0) _mp_set_float_slot(_sAccel, accel);
        if (_mpIsFinite(decel) && decel > 0.0 && _sDecel >= 0) _mp_set_float_slot(_sDecel, decel);
    }
}

/// Declarative AxisSupervisor mode constants for `g.AXIS.<NAME>.Mode`.
enum AxisMode : int {
    Disabled      = 0,
    PositionChase = 1,
    VelocityChase = 2,
    HomeSearch    = 3,
}

private const(char)* _mpFormatNamedBundleTagZ(ref char[96] buf, const(char)[] fam, const(char)[] bName, const(char)[] sfx) pure nothrow @nogc {
    size_t p = 0;
    for (size_t i = 0; i < fam.length && p + 3 < buf.length; ++i) buf[p++] = fam[i];
    buf[p++] = '.';
    for (size_t i = 0; i < bName.length && p + 2 < buf.length; ++i) buf[p++] = bName[i];
    buf[p++] = '.';
    for (size_t i = 0; i < sfx.length && p + 1 < buf.length; ++i) buf[p++] = sfx[i];
    buf[p] = '\0';
    return buf.ptr;
}

/// High-level @nogc nothrow Supervised Axis Bundle Wrapper (`g.bundles.<AxisName>` -> `AXIS.<NAME>.*`).
/// Works identically across CiA 402 EtherCAT servos, 2-coil hydraulic directional valves, and 4-20mA/±10V proportional valves.
struct FB_BundleAxis {
    int _sEnable       = -1;
    int _sFaultReset   = -1;
    int _sManualLease  = -1;
    int _sMode         = -1;
    int _sTargetPos    = -1;
    int _sTargetVel    = -1;
    int _sProfileVel   = -1;
    int _sProfileAccel = -1;
    int _sProfileDecel = -1;
    int _sNudgeDelta   = -1;
    int _sJogFwd       = -1;
    int _sJogRev       = -1;
    int _sMoveAbs      = -1;
    int _sActualPos    = -1;
    int _sActualVel    = -1;
    int _sAtTarget     = -1;
    int _sInPos        = -1;
    int _sIsBusy       = -1;
    int _sIsEnabled    = -1;
    int _sIsHomed      = -1;
    int _sIsFaulted    = -1;
    int _sFaultCode    = -1;

    this(int sEn, int sFr, int sMl, int sMd, int sTp, int sTv, int sPv, int sPa, int sPd,
         int sNd, int sJf, int sJr, int sMa, int sAp, int sAv, int sAt, int sIp, int sIb,
         int sIe, int sIh, int sIf, int sFc) pure nothrow @nogc @safe {
        _sEnable = sEn; _sFaultReset = sFr; _sManualLease = sMl; _sMode = sMd;
        _sTargetPos = sTp; _sTargetVel = sTv; _sProfileVel = sPv; _sProfileAccel = sPa; _sProfileDecel = sPd;
        _sNudgeDelta = sNd; _sJogFwd = sJf; _sJogRev = sJr; _sMoveAbs = sMa;
        _sActualPos = sAp; _sActualVel = sAv; _sAtTarget = sAt; _sInPos = sIp; _sIsBusy = sIb;
        _sIsEnabled = sIe; _sIsHomed = sIh; _sIsFaulted = sIf; _sFaultCode = sFc;
    }

    this(const(char)[] axisName) nothrow @nogc {
        bind(axisName);
    }

    bool bind(const(char)[] axisName) nothrow @nogc {
        char[96] buf = 0;
        _sEnable       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "Enable"));
        _sFaultReset   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "FaultReset"));
        _sManualLease  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ManualLease"));
        _sMode         = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "Mode"));
        _sTargetPos    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "TargetPos"));
        _sTargetVel    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "TargetVel"));
        _sProfileVel   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ProfileVel"));
        _sProfileAccel = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ProfileAccel"));
        _sProfileDecel = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ProfileDecel"));
        _sNudgeDelta   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "NudgeDelta"));
        _sJogFwd       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "JogFwd"));
        _sJogRev       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "JogRev"));
        _sMoveAbs      = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "MoveAbs"));
        _sActualPos    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ActualPos"));
        _sActualVel    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "ActualVel"));
        _sAtTarget     = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "AtTarget"));
        _sInPos        = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "InPos"));
        _sIsBusy       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "IsBusy"));
        _sIsEnabled    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "IsEnabled"));
        _sIsHomed      = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "IsHomed"));
        _sIsFaulted    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "IsFaulted"));
        _sFaultCode    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "AXIS", axisName, "FaultCode"));
        return (_sEnable >= 0 && _sActualPos >= 0);
    }

    bool manualLease() const nothrow @nogc {
        return (_sManualLease >= 0) && (_mp_get_bool_slot(_sManualLease) != 0);
    }

    bool isFaulted() const nothrow @nogc {
        return (_sIsFaulted >= 0) && (_mp_get_bool_slot(_sIsFaulted) != 0);
    }

    void enable(bool en = true) const nothrow @nogc {
        if (manualLease()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (!en) {
            if (_sJogFwd >= 0)  _mp_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0)  _mp_set_bool_slot(_sJogRev, 0);
            if (_sMoveAbs >= 0) _mp_set_bool_slot(_sMoveAbs, 0);
            if (_sMode >= 0)    _mp_set_int_slot(_sMode, AxisMode.Disabled);
        }
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, en ? 1 : 0);
    }

    void disable() const nothrow @nogc { enable(false); }

    void moveTo(double pos, double vel = 0.0) const nothrow @nogc {
        if (manualLease() || !_mpIsFinite(pos) || isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
        if (_mpIsFinite(vel) && _mpAbs(vel) > 0.0 && _sProfileVel >= 0) {
            _mp_set_float_slot(_sProfileVel, _mpAbs(vel));
        }
        if (_sTargetPos >= 0) _mp_set_float_slot(_sTargetPos, pos);
        _mpReleaseFence();
        if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.PositionChase);
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
    }

    void nudge(double delta) const nothrow @nogc {
        if (manualLease() || !_mpIsFinite(delta) || delta == 0.0 || isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0)     _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)     _mp_set_bool_slot(_sJogRev, 0);
        if (_sMode >= 0)       _mp_set_int_slot(_sMode, AxisMode.PositionChase);
        if (_sEnable >= 0)     _mp_set_bool_slot(_sEnable, 1);
        if (_sNudgeDelta >= 0) _mp_set_float_slot(_sNudgeDelta, delta);
    }

    void jog(double vel) const nothrow @nogc {
        if (manualLease()) return;
        if (!_mpIsFinite(vel)) vel = 0.0;
        if (vel != 0.0 && isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sTargetVel >= 0) _mp_set_float_slot(_sTargetVel, vel);
        if (vel > 0.0) {
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
            _mpReleaseFence();
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 1);
            if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.VelocityChase);
            if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
        } else if (vel < 0.0) {
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
            _mpReleaseFence();
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 1);
            if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.VelocityChase);
            if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
        } else {
            if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
            if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.Disabled);
        }
    }

    void jogFwd(double vel = 0.0) const nothrow @nogc {
        if (manualLease() || isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_mpIsFinite(vel) && vel > 0.0 && _sTargetVel >= 0) _mp_set_float_slot(_sTargetVel, vel);
        if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
        _mpReleaseFence();
        if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 1);
        if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.VelocityChase);
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
    }

    void jogRev(double vel = 0.0) const nothrow @nogc {
        if (manualLease() || isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_mpIsFinite(vel) && vel > 0.0 && _sTargetVel >= 0) _mp_set_float_slot(_sTargetVel, -vel);
        if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
        _mpReleaseFence();
        if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 1);
        if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.VelocityChase);
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
    }

    void home() const nothrow @nogc {
        if (manualLease() || isFaulted()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0) _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) _mp_set_bool_slot(_sJogRev, 0);
        if (_sMode >= 0)   _mp_set_int_slot(_sMode, AxisMode.HomeSearch);
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
    }

    void stop() const nothrow @nogc {
        if (manualLease()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_sJogFwd >= 0)    _mp_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)    _mp_set_bool_slot(_sJogRev, 0);
        if (_sMoveAbs >= 0)   _mp_set_bool_slot(_sMoveAbs, 0);
        if (_sTargetVel >= 0) _mp_set_float_slot(_sTargetVel, 0.0);
        if (_sMode >= 0)      _mp_set_int_slot(_sMode, AxisMode.Disabled);
    }

    void resetFault() const nothrow @nogc {
        if (manualLease()) return;
        if (_sFaultReset >= 0) _mp_set_bool_slot(_sFaultReset, 1);
    }

    void setDynamics(double accel, double decel) const nothrow @nogc {
        if (manualLease()) return;
        uint txOdd = _mp_axis_tx_begin(_sMode);
        scope(exit) _mp_axis_tx_commit(_sMode, txOdd);
        if (_mpIsFinite(accel) && accel > 0.0 && _sProfileAccel >= 0) _mp_set_float_slot(_sProfileAccel, accel);
        if (_mpIsFinite(decel) && decel > 0.0 && _sProfileDecel >= 0) _mp_set_float_slot(_sProfileDecel, decel);
    }

    @property double actualPos()  const nothrow @nogc { return (_sActualPos >= 0) ? _mp_get_float_slot(_sActualPos) : 0.0; }
    @property double actualVel()  const nothrow @nogc { return (_sActualVel >= 0) ? _mp_get_float_slot(_sActualVel) : 0.0; }
    @property double targetPos()  const nothrow @nogc { return (_sTargetPos >= 0) ? _mp_get_float_slot(_sTargetPos) : 0.0; }
    @property bool   inPos()      const nothrow @nogc { return (_sInPos >= 0) ? (_mp_get_bool_slot(_sInPos) != 0) : atTarget(); }
    @property bool   inPosition() const nothrow @nogc { return inPos(); }
    @property bool   atTarget()   const nothrow @nogc { return (_sAtTarget >= 0) && (_mp_get_bool_slot(_sAtTarget) != 0); }
    @property bool   isBusy()     const nothrow @nogc { return (_sIsBusy >= 0) && (_mp_get_bool_slot(_sIsBusy) != 0); }
    @property bool   isMoving()   const nothrow @nogc { return isBusy(); }
    @property bool   isEnabled()  const nothrow @nogc { return (_sIsEnabled >= 0) && (_mp_get_bool_slot(_sIsEnabled) != 0); }
    @property bool   isHomed()    const nothrow @nogc { return (_sIsHomed >= 0) && (_mp_get_bool_slot(_sIsHomed) != 0); }
    @property bool   fault()      const nothrow @nogc { return isFaulted(); }
    @property long   faultCode()  const nothrow @nogc { return (_sFaultCode >= 0) ? _mp_get_int_slot(_sFaultCode) : 0; }
}

/// High-level @nogc nothrow Fluid/Pneumatic Cylinder Wrapper (`g.bundles.<Name>` -> `CYL.<NAME>.*`).
struct FB_Cylinder {
    int _sCmdExtend   = -1;
    int _sCmdRetract  = -1;
    int _sFaultReset  = -1;
    int _sIsExtended  = -1;
    int _sIsRetracted = -1;
    int _sIsMoving    = -1;
    int _sStrokeMs    = -1;
    int _sFault       = -1;
    int _sFaultCode   = -1;

    this(int sCe, int sCr, int sFr, int sIe, int sIr, int sIm, int sSm, int sFl, int sFc) pure nothrow @nogc @safe {
        _sCmdExtend = sCe; _sCmdRetract = sCr; _sFaultReset = sFr;
        _sIsExtended = sIe; _sIsRetracted = sIr; _sIsMoving = sIm;
        _sStrokeMs = sSm; _sFault = sFl; _sFaultCode = sFc;
    }

    this(const(char)[] name) nothrow @nogc {
        bind(name);
    }

    bool bind(const(char)[] name) nothrow @nogc {
        char[96] buf = 0;
        _sCmdExtend   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "CmdExtend"));
        _sCmdRetract  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "CmdRetract"));
        _sFaultReset  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "FaultReset"));
        _sIsExtended  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "IsExtended"));
        _sIsRetracted = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "IsRetracted"));
        _sIsMoving    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "IsMoving"));
        _sStrokeMs    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "StrokeMs"));
        _sFault       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "Fault"));
        _sFaultCode   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "CYL", name, "FaultCode"));
        return (_sCmdExtend >= 0);
    }

    void extend() const nothrow @nogc {
        if (_sCmdRetract >= 0) _mp_set_bool_slot(_sCmdRetract, 0);
        _mpReleaseFence();
        if (_sCmdExtend >= 0)  _mp_set_bool_slot(_sCmdExtend, 1);
    }

    void retract() const nothrow @nogc {
        if (_sCmdExtend >= 0)  _mp_set_bool_slot(_sCmdExtend, 0);
        _mpReleaseFence();
        if (_sCmdRetract >= 0) _mp_set_bool_slot(_sCmdRetract, 1);
    }

    void release() const nothrow @nogc {
        if (_sCmdExtend >= 0)  _mp_set_bool_slot(_sCmdExtend, 0);
        if (_sCmdRetract >= 0) _mp_set_bool_slot(_sCmdRetract, 0);
    }

    void resetFault() const nothrow @nogc {
        if (_sFaultReset >= 0) _mp_set_bool_slot(_sFaultReset, 1);
    }

    @property bool isExtended()  const nothrow @nogc { return (_sIsExtended >= 0) && (_mp_get_bool_slot(_sIsExtended) != 0); }
    @property bool isRetracted() const nothrow @nogc { return (_sIsRetracted >= 0) && (_mp_get_bool_slot(_sIsRetracted) != 0); }
    @property bool isMoving()    const nothrow @nogc { return (_sIsMoving >= 0) && (_mp_get_bool_slot(_sIsMoving) != 0); }
    @property long strokeMs()    const nothrow @nogc { return (_sStrokeMs >= 0) ? _mp_get_int_slot(_sStrokeMs) : 0; }
    @property bool isFaulted()   const nothrow @nogc { return (_sFault >= 0) && (_mp_get_bool_slot(_sFault) != 0); }
    @property bool fault()       const nothrow @nogc { return isFaulted(); }
    @property long faultCode()   const nothrow @nogc { return (_sFaultCode >= 0) ? _mp_get_int_slot(_sFaultCode) : 0; }
}

/// High-level @nogc nothrow IC Engine / VFD PrimeMover Wrapper (`g.bundles.<Name>` -> `MOVER.<NAME>.*`).
struct FB_PrimeMover {
    int _sCmdRun    = -1;
    int _sTargetRpm = -1;
    int _sFaultReset= -1;
    int _sState     = -1;
    int _sActualRpm = -1;
    int _sAtSpeed   = -1;
    int _sTemp      = -1;
    int _sFault     = -1;
    int _sFaultCode = -1;

    this(int sCr, int sTr, int sFr, int sSt, int sAr, int sAs, int sTp, int sFl, int sFc) pure nothrow @nogc @safe {
        _sCmdRun = sCr; _sTargetRpm = sTr; _sFaultReset = sFr;
        _sState = sSt; _sActualRpm = sAr; _sAtSpeed = sAs;
        _sTemp = sTp; _sFault = sFl; _sFaultCode = sFc;
    }

    this(const(char)[] name) nothrow @nogc {
        bind(name);
    }

    bool bind(const(char)[] name) nothrow @nogc {
        char[96] buf = 0;
        _sCmdRun     = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "CmdRun"));
        _sTargetRpm  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "TargetRpm"));
        _sFaultReset = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "FaultReset"));
        _sState      = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "State"));
        _sActualRpm  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "ActualRpm"));
        _sAtSpeed    = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "AtSpeed"));
        _sTemp       = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "Temp"));
        _sFault      = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "Fault"));
        _sFaultCode  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "MOVER", name, "FaultCode"));
        return (_sCmdRun >= 0);
    }

    @property bool isFaulted() const nothrow @nogc { return (_sFault >= 0) && (_mp_get_bool_slot(_sFault) != 0); }

    void start(double rpm = double.nan) const nothrow @nogc {
        if (_mpIsFinite(rpm) && rpm > 0.0 && _sTargetRpm >= 0) {
            _mp_set_float_slot(_sTargetRpm, rpm);
        }
        if (!isFaulted() && _sCmdRun >= 0) {
            _mp_set_bool_slot(_sCmdRun, 1);
        }
    }

    void stop() const nothrow @nogc {
        if (_sCmdRun >= 0) _mp_set_bool_slot(_sCmdRun, 0);
    }

    void setRpm(double rpm) const nothrow @nogc {
        if (_mpIsFinite(rpm) && rpm >= 0.0 && _sTargetRpm >= 0) {
            _mp_set_float_slot(_sTargetRpm, rpm);
        }
    }

    void resetFault() const nothrow @nogc {
        if (_sFaultReset >= 0) _mp_set_bool_slot(_sFaultReset, 1);
    }

    @property long   state()      const nothrow @nogc { return (_sState >= 0) ? _mp_get_int_slot(_sState) : 0; }
    @property double actualRpm()  const nothrow @nogc { return (_sActualRpm >= 0) ? _mp_get_float_slot(_sActualRpm) : 0.0; }
    @property double targetRpm()  const nothrow @nogc { return (_sTargetRpm >= 0) ? _mp_get_float_slot(_sTargetRpm) : 0.0; }
    @property bool   atSpeed()    const nothrow @nogc { return (_sAtSpeed >= 0) && (_mp_get_bool_slot(_sAtSpeed) != 0); }
    @property bool   isRunning()  const nothrow @nogc { return state() == 4; }
    @property bool   isCranking() const nothrow @nogc { return state() == 2; }
    @property double temp()       const nothrow @nogc { return (_sTemp >= 0) ? _mp_get_float_slot(_sTemp) : 0.0; }
    @property bool   fault()      const nothrow @nogc { return isFaulted(); }
    @property long   faultCode()  const nothrow @nogc { return (_sFaultCode >= 0) ? _mp_get_int_slot(_sFaultCode) : 0; }
}

/// High-level @nogc nothrow Closed-Loop PID Process Zone Wrapper (`g.bundles.<Name>` -> `LOOP.<NAME>.*`).
struct FB_Loop {
    int _sEnable     = -1;
    int _sSetpoint   = -1;
    int _sKp         = -1;
    int _sKi         = -1;
    int _sKd         = -1;
    int _sFaultReset = -1;
    int _sActualPv   = -1;
    int _sOutputPct  = -1;
    int _sInBand     = -1;
    int _sFault      = -1;
    int _sFaultCode  = -1;

    this(int sEn, int sSp, int sKp, int sKi, int sKd, int sFr, int sPv, int sOp, int sIb, int sFl, int sFc) pure nothrow @nogc @safe {
        _sEnable = sEn; _sSetpoint = sSp; _sKp = sKp; _sKi = sKi; _sKd = sKd;
        _sFaultReset = sFr; _sActualPv = sPv; _sOutputPct = sOp; _sInBand = sIb;
        _sFault = sFl; _sFaultCode = sFc;
    }

    this(const(char)[] name) nothrow @nogc {
        bind(name);
    }

    bool bind(const(char)[] name) nothrow @nogc {
        char[96] buf = 0;
        _sEnable     = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Enable"));
        _sSetpoint   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Setpoint"));
        _sKp         = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Kp"));
        _sKi         = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Ki"));
        _sKd         = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Kd"));
        _sFaultReset = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "FaultReset"));
        _sActualPv   = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "ActualPv"));
        _sOutputPct  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "OutputPct"));
        _sInBand     = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "InBand"));
        _sFault      = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "Fault"));
        _sFaultCode  = _mp_find_slot(_mpFormatNamedBundleTagZ(buf, "LOOP", name, "FaultCode"));
        return (_sEnable >= 0);
    }

    @property bool isFaulted() const nothrow @nogc { return (_sFault >= 0) && (_mp_get_bool_slot(_sFault) != 0); }

    void enable(double sp = double.nan) const nothrow @nogc {
        if (_mpIsFinite(sp) && _sSetpoint >= 0) _mp_set_float_slot(_sSetpoint, sp);
        if (!isFaulted() && _sEnable >= 0) _mp_set_bool_slot(_sEnable, 1);
    }

    void disable() const nothrow @nogc {
        if (_sEnable >= 0) _mp_set_bool_slot(_sEnable, 0);
    }

    void setSetpoint(double sp) const nothrow @nogc {
        if (_mpIsFinite(sp) && _sSetpoint >= 0) _mp_set_float_slot(_sSetpoint, sp);
    }

    void setTarget(double sp) const nothrow @nogc {
        setSetpoint(sp);
    }

    void setTunings(double kp, double ki, double kd) const nothrow @nogc {
        if (_mpIsFinite(kp) && kp >= 0.0 && _sKp >= 0) _mp_set_float_slot(_sKp, kp);
        if (_mpIsFinite(ki) && ki >= 0.0 && _sKi >= 0) _mp_set_float_slot(_sKi, ki);
        if (_mpIsFinite(kd) && kd >= 0.0 && _sKd >= 0) _mp_set_float_slot(_sKd, kd);
    }

    void resetFault() const nothrow @nogc {
        if (_sFaultReset >= 0) _mp_set_bool_slot(_sFaultReset, 1);
    }

    @property double actualPv()  const nothrow @nogc { return (_sActualPv >= 0) ? _mp_get_float_slot(_sActualPv) : 0.0; }
    @property double actual()    const nothrow @nogc { return actualPv(); }
    @property double setpoint()  const nothrow @nogc { return (_sSetpoint >= 0) ? _mp_get_float_slot(_sSetpoint) : 0.0; }
    @property double outputPct() const nothrow @nogc { return (_sOutputPct >= 0) ? _mp_get_float_slot(_sOutputPct) : 0.0; }
    @property bool   inBand()    const nothrow @nogc { return (_sInBand >= 0) && (_mp_get_bool_slot(_sInBand) != 0); }
    @property bool   isEnabled() const nothrow @nogc { return (_sEnable >= 0) && (_mp_get_bool_slot(_sEnable) != 0); }
    @property bool   fault()     const nothrow @nogc { return isFaulted(); }
    @property long   faultCode() const nothrow @nogc { return (_sFaultCode >= 0) ? _mp_get_int_slot(_sFaultCode) : 0; }
}

/// Compile-time Single-Writer & Physical-Alias Equipment Bundle Wrappers (`g.bundles.<Name>`).
struct MechSdkAxisBundle(bool AllowWrite, string BundleName = "", string OwnerBlock = "") {
    FB_BundleAxis _inner;
    this(FB_BundleAxis b) pure nothrow @nogc @safe { _inner = b; }

    @property double actualPos()   const nothrow @nogc { return _inner.actualPos; }
    @property double actualVel()   const nothrow @nogc { return _inner.actualVel; }
    @property double targetPos()   const nothrow @nogc { return _inner.targetPos; }
    @property bool   inPos()       const nothrow @nogc { return _inner.inPos; }
    @property bool   inPosition()  const nothrow @nogc { return _inner.inPosition; }
    @property bool   atTarget()    const nothrow @nogc { return _inner.atTarget; }
    @property bool   isBusy()      const nothrow @nogc { return _inner.isBusy; }
    @property bool   isMoving()    const nothrow @nogc { return _inner.isMoving; }
    @property bool   isEnabled()   const nothrow @nogc { return _inner.isEnabled; }
    @property bool   isHomed()     const nothrow @nogc { return _inner.isHomed; }
    @property bool   isFaulted()   const nothrow @nogc { return _inner.isFaulted; }
    @property bool   fault()       const nothrow @nogc { return _inner.fault; }
    @property long   faultCode()   const nothrow @nogc { return _inner.faultCode; }
    @property bool   manualLease() const nothrow @nogc { return _inner.manualLease; }

    static if (AllowWrite) {
        void enable(bool en = true) const nothrow @nogc { _inner.enable(en); }
        void disable() const nothrow @nogc { _inner.disable(); }
        void moveTo(double pos, double vel = 0.0) const nothrow @nogc { _inner.moveTo(pos, vel); }
        void nudge(double delta) const nothrow @nogc { _inner.nudge(delta); }
        void jog(double vel) const nothrow @nogc { _inner.jog(vel); }
        void jogFwd(double vel = 0.0) const nothrow @nogc { _inner.jogFwd(vel); }
        void jogRev(double vel = 0.0) const nothrow @nogc { _inner.jogRev(vel); }
        void home() const nothrow @nogc { _inner.home(); }
        void stop() const nothrow @nogc { _inner.stop(); }
        void resetFault() const nothrow @nogc { _inner.resetFault(); }
        void setDynamics(double accel, double decel) const nothrow @nogc { _inner.setDynamics(accel, decel); }
    } else {
        enum string _swErr = "Single-Writer Violation: Equipment Bundle '" ~ BundleName ~ "' is owned by '" ~ OwnerBlock ~ "' and is read-only in this Function Block.";
        void enable(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void disable(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void moveTo(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void nudge(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void jog(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void jogFwd(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void jogRev(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void home(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void stop(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void resetFault(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void setDynamics(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
    }
}

struct MechSdkCylinderBundle(
    bool AllowWrite,
    string BundleName = "",
    string OwnerBlock = "",
    string AliasPair = "NONE",
    bool ExtendIsPrimary = true
) {
    FB_Cylinder _inner;
    this(FB_Cylinder b) pure nothrow @nogc @safe { _inner = b; }

    @property bool isExtended()  const nothrow @nogc { return _inner.isExtended; }
    @property bool isRetracted() const nothrow @nogc { return _inner.isRetracted; }
    @property bool isMoving()    const nothrow @nogc { return _inner.isMoving; }
    @property long strokeMs()    const nothrow @nogc { return _inner.strokeMs; }
    @property bool isFaulted()   const nothrow @nogc { return _inner.isFaulted; }
    @property bool fault()       const nothrow @nogc { return _inner.fault; }
    @property long faultCode()   const nothrow @nogc { return _inner.faultCode; }

    static if (AliasPair == "OPEN_CLOSE") {
        @property bool isOpen()   const nothrow @nogc { return ExtendIsPrimary ? _inner.isExtended : _inner.isRetracted; }
        @property bool isClosed() const nothrow @nogc { return ExtendIsPrimary ? _inner.isRetracted : _inner.isExtended; }
    } else static if (AliasPair == "LOCK_UNLOCK") {
        @property bool isLocked()   const nothrow @nogc { return ExtendIsPrimary ? _inner.isExtended : _inner.isRetracted; }
        @property bool isUnlocked() const nothrow @nogc { return ExtendIsPrimary ? _inner.isRetracted : _inner.isExtended; }
    } else static if (AliasPair == "CLAMP_UNCLAMP") {
        @property bool isClamped()   const nothrow @nogc { return ExtendIsPrimary ? _inner.isExtended : _inner.isRetracted; }
        @property bool isUnclamped() const nothrow @nogc { return ExtendIsPrimary ? _inner.isRetracted : _inner.isExtended; }
    }

    static if (AllowWrite) {
        void extend() const nothrow @nogc { _inner.extend(); }
        void retract() const nothrow @nogc { _inner.retract(); }
        void release() const nothrow @nogc { _inner.release(); }
        void resetFault() const nothrow @nogc { _inner.resetFault(); }

        static if (AliasPair == "OPEN_CLOSE") {
            void open()  const nothrow @nogc { if (ExtendIsPrimary) _inner.extend(); else _inner.retract(); }
            void close() const nothrow @nogc { if (ExtendIsPrimary) _inner.retract(); else _inner.extend(); }
        } else static if (AliasPair == "LOCK_UNLOCK") {
            void lock()   const nothrow @nogc { if (ExtendIsPrimary) _inner.extend(); else _inner.retract(); }
            void unlock() const nothrow @nogc { if (ExtendIsPrimary) _inner.retract(); else _inner.extend(); }
        } else static if (AliasPair == "CLAMP_UNCLAMP") {
            void clamp()   const nothrow @nogc { if (ExtendIsPrimary) _inner.extend(); else _inner.retract(); }
            void unclamp() const nothrow @nogc { if (ExtendIsPrimary) _inner.retract(); else _inner.extend(); }
        }
    } else {
        enum string _swErr = "Single-Writer Violation: Equipment Bundle '" ~ BundleName ~ "' is owned by '" ~ OwnerBlock ~ "' and is read-only in this Function Block.";
        void extend(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void retract(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void release(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void resetFault(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void open(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void close(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void lock(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void unlock(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void clamp(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void unclamp(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
    }
}

struct MechSdkPrimeMoverBundle(bool AllowWrite, string BundleName = "", string OwnerBlock = "") {
    FB_PrimeMover _inner;
    this(FB_PrimeMover b) pure nothrow @nogc @safe { _inner = b; }

    @property long   state()      const nothrow @nogc { return _inner.state; }
    @property double actualRpm()  const nothrow @nogc { return _inner.actualRpm; }
    @property double targetRpm()  const nothrow @nogc { return _inner.targetRpm; }
    @property bool   atSpeed()    const nothrow @nogc { return _inner.atSpeed; }
    @property bool   isRunning()  const nothrow @nogc { return _inner.isRunning; }
    @property bool   isCranking() const nothrow @nogc { return _inner.isCranking; }
    @property double temp()       const nothrow @nogc { return _inner.temp; }
    @property bool   isFaulted()  const nothrow @nogc { return _inner.isFaulted; }
    @property bool   fault()      const nothrow @nogc { return _inner.fault; }
    @property long   faultCode()  const nothrow @nogc { return _inner.faultCode; }

    static if (AllowWrite) {
        void start(double rpm = double.nan) const nothrow @nogc { _inner.start(rpm); }
        void stop() const nothrow @nogc { _inner.stop(); }
        void setRpm(double rpm) const nothrow @nogc { _inner.setRpm(rpm); }
        void resetFault() const nothrow @nogc { _inner.resetFault(); }
    } else {
        enum string _swErr = "Single-Writer Violation: Equipment Bundle '" ~ BundleName ~ "' is owned by '" ~ OwnerBlock ~ "' and is read-only in this Function Block.";
        void start(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void stop(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void setRpm(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void resetFault(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
    }
}

struct MechSdkLoopBundle(bool AllowWrite, string BundleName = "", string OwnerBlock = "") {
    FB_Loop _inner;
    this(FB_Loop b) pure nothrow @nogc @safe { _inner = b; }

    @property double actualPv()  const nothrow @nogc { return _inner.actualPv; }
    @property double actual()    const nothrow @nogc { return _inner.actual; }
    @property double setpoint()  const nothrow @nogc { return _inner.setpoint; }
    @property double outputPct() const nothrow @nogc { return _inner.outputPct; }
    @property bool   inBand()    const nothrow @nogc { return _inner.inBand; }
    @property bool   isEnabled() const nothrow @nogc { return _inner.isEnabled; }
    @property bool   isFaulted() const nothrow @nogc { return _inner.isFaulted; }
    @property bool   fault()     const nothrow @nogc { return _inner.fault; }
    @property long   faultCode() const nothrow @nogc { return _inner.faultCode; }

    static if (AllowWrite) {
        void enable(double sp = double.nan) const nothrow @nogc { _inner.enable(sp); }
        void disable() const nothrow @nogc { _inner.disable(); }
        void setSetpoint(double sp) const nothrow @nogc { _inner.setSetpoint(sp); }
        void setTarget(double sp) const nothrow @nogc { _inner.setTarget(sp); }
        void setTunings(double kp, double ki, double kd) const nothrow @nogc { _inner.setTunings(kp, ki, kd); }
        void resetFault() const nothrow @nogc { _inner.resetFault(); }
    } else {
        enum string _swErr = "Single-Writer Violation: Equipment Bundle '" ~ BundleName ~ "' is owned by '" ~ OwnerBlock ~ "' and is read-only in this Function Block.";
        void enable(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void disable(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void setSetpoint(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void setTarget(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void setTunings(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
        void resetFault(A...)(auto ref A) const nothrow @nogc { static assert(false, _swErr); }
    }
}
};

mixin(MECH_SDK_MOTION_PRIMITIVES_D);

// C++ header counterpart emitted into mech_sdk.hpp for CPP Function Blocks
enum string MECH_SDK_MOTION_PRIMITIVES_HPP = q{
struct FB_PID {
    double Kp = 1.0, Ki = 0.0, Kd = 0.0, SampleTimeSec = 0.01, Deadband = 0.0;
    double OutMin = -100.0, OutMax = 100.0, ManualOut = 0.0;
    bool   Enable = true;
    double Output = 0.0, Error = 0.0, IntegralTerm = 0.0, DerivativeTerm = 0.0;
    bool   Saturated = false;
    double _prevPv = 0.0;
    bool   _hasPrevPv = false, _inManual = false;

    static double _clamp(double v, double lo, double hi) noexcept {
        return v < lo ? lo : (v > hi ? hi : v);
    }

    void reset(double initialOut = 0.0) noexcept {
        double lo = OutMin <= OutMax ? OutMin : OutMax;
        double hi = OutMin <= OutMax ? OutMax : OutMin;
        Output = std::isfinite(initialOut) ? _clamp(initialOut, lo, hi) : 0.0;
        Error = IntegralTerm = DerivativeTerm = 0.0;
        Saturated = false; _prevPv = 0.0; _hasPrevPv = false; _inManual = false;
    }

    double step(double setpoint, double measurement, bool enable, double manualOut) noexcept {
        double lo = OutMin <= OutMax ? OutMin : OutMax;
        double hi = OutMin <= OutMax ? OutMax : OutMin;
        double sp = std::isfinite(setpoint) ? setpoint : 0.0;
        double pv = std::isfinite(measurement) ? measurement : 0.0;
        double man = std::isfinite(manualOut) ? _clamp(manualOut, lo, hi) : _clamp(0.0, lo, hi);
        if (!enable) {
            Output = IntegralTerm = man; DerivativeTerm = Error = 0.0; Saturated = false;
            _prevPv = pv; _hasPrevPv = true; _inManual = true;
            return Output;
        }
        double dt = (std::isfinite(SampleTimeSec) && SampleTimeSec >= 1e-6) ? SampleTimeSec : 1e-6;
        double db = (std::isfinite(Deadband) && Deadband > 0.0) ? Deadband : 0.0;
        double rawErr = sp - pv;
        double effErr = (db > 0.0 && std::fabs(rawErr) <= db) ? 0.0 : rawErr;
        Error = effErr;
        double pTerm = Kp * effErr;
        if (_inManual) {
            _prevPv = pv; _hasPrevPv = true; _inManual = false; DerivativeTerm = 0.0;
            if (Ki != 0.0) {
                IntegralTerm = Output - pTerm;
                Output = _clamp(pTerm + IntegralTerm, lo, hi);
                Saturated = (Output <= lo || Output >= hi);
                return Output;
            }
            IntegralTerm = 0.0;
        }
        DerivativeTerm = (_hasPrevPv && Kd != 0.0) ? (-Kd * (pv - _prevPv) / dt) : 0.0;
        _prevPv = pv; _hasPrevPv = true;
        double candI = (Ki != 0.0) ? (IntegralTerm + Ki * effErr * dt) : 0.0;
        double unsat = pTerm + candI + DerivativeTerm;
        if (unsat > hi) {
            Output = hi; Saturated = true;
            if (Ki != 0.0) {
                if (candI < IntegralTerm) IntegralTerm = candI;
                double maxI = hi - pTerm;
                if (IntegralTerm > maxI && maxI >= 0.0) IntegralTerm = maxI;
            } else IntegralTerm = 0.0;
        } else if (unsat < lo) {
            Output = lo; Saturated = true;
            if (Ki != 0.0) {
                if (candI > IntegralTerm) IntegralTerm = candI;
                double minI = lo - pTerm;
                if (IntegralTerm < minI && minI <= 0.0) IntegralTerm = minI;
            } else IntegralTerm = 0.0;
        } else {
            IntegralTerm = candI; Output = unsat; Saturated = false;
        }
        return Output;
    }

    double step(double setpoint, double measurement) noexcept {
        return step(setpoint, measurement, Enable, ManualOut);
    }
};

struct FB_Axis {
    unsigned axisIndex = 0;
    bool BusUp = false, ManualLease = false, Ready = false, Enabled = false, Fault = false, TargetReached = false;
    int64_t Statusword = 0, ErrorCode = 0, DinMask = 0;
    double ActualPos = 0.0, ActualVel = 0.0;
    bool In3 = false, In4 = false, In5 = false, In6 = false, Out1 = false, Out2 = false;
    int _sManualLease = -1, _sEnable = -1, _sFaultReset = -1, _sJogFwd = -1, _sJogRev = -1, _sMoveAbs = -1;
    int _sHome = -1, _sQuickStop = -1, _sMode = -1, _sTargetPos = -1, _sJogVel = -1, _sProfileVel = -1;
    int _sStatusword = -1, _sReady = -1, _sEnabled = -1, _sFault = -1, _sTargetReach = -1, _sErrorCode = -1;
    int _sActualPos = -1, _sActualVel = -1, _sDinMask = -1, _sBusUp = -1;
    int _sIn3 = -1, _sIn4 = -1, _sIn5 = -1, _sIn6 = -1, _sOut1 = -1, _sOut2 = -1;
    int _sOut1Cmd = -1, _sOut2Cmd = -1, _sDoutMask = -1;
    uint8_t _pFR = 0, _pMA = 0, _pHM = 0;

    explicit FB_Axis(unsigned idx = 0) noexcept : axisIndex(idx) { bind(idx); poll(); }

    int _find(const char* sfx) const noexcept {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "MOTION.AXIS%u.%s", axisIndex, sfx);
        return mech_gvl_find_slot(buf);
    }

    void bind(unsigned idx = 0) noexcept {
        axisIndex = idx;
        _sBusUp = mech_gvl_find_slot("MOTION.ECAT.BusUp");
        _sManualLease = _find("ManualLease");
        _sEnable = _find("Enable"); _sFaultReset = _find("FaultReset");
        _sJogFwd = _find("JogFwd"); _sJogRev = _find("JogRev");
        _sMoveAbs = _find("MoveAbs"); _sHome = _find("Home"); _sQuickStop = _find("QuickStop");
        _sMode = _find("Mode"); _sTargetPos = _find("TargetPos");
        _sJogVel = _find("JogVel"); _sProfileVel = _find("ProfileVel");
        _sOut1Cmd = _find("Out1Cmd"); _sOut2Cmd = _find("Out2Cmd"); _sDoutMask = _find("DoutMask");
        _sStatusword = _find("Statusword");
        _sReady = _find("Ready"); _sEnabled = _find("Enabled"); _sFault = _find("Fault");
        _sTargetReach = _find("TargetReached"); _sErrorCode = _find("ErrorCode");
        _sActualPos = _find("ActualPos"); _sActualVel = _find("ActualVel"); _sDinMask = _find("DinMask");
        _sIn3 = _find("In3"); _sIn4 = _find("In4"); _sIn5 = _find("In5"); _sIn6 = _find("In6");
        _sOut1 = _find("Out1"); _sOut2 = _find("Out2");
    }

    void _ensure() noexcept {
        if (_sEnable < 0 || _sActualPos < 0) bind(axisIndex);
        if (_sManualLease < 0) _sManualLease = _find("ManualLease");
    }

    bool _yieldToManual() noexcept {
        _ensure();
        ManualLease = (_sManualLease >= 0) && (mech_gvl_get_bool_slot(_sManualLease) != 0);
        return ManualLease;
    }

    void poll() noexcept {
        _ensure();
        ManualLease = (_sManualLease >= 0) && (mech_gvl_get_bool_slot(_sManualLease) != 0);
        if (ManualLease) {
            _pFR = _pMA = _pHM = 0;
        } else {
            if (_pFR > 0 && --_pFR == 0 && _sFaultReset >= 0) mech_gvl_set_bool_slot(_sFaultReset, 0);
            if (_pMA > 0 && --_pMA == 0 && _sMoveAbs >= 0)    mech_gvl_set_bool_slot(_sMoveAbs, 0);
            if (_pHM > 0 && --_pHM == 0 && _sHome >= 0)       mech_gvl_set_bool_slot(_sHome, 0);
        }
        BusUp = _sBusUp >= 0 && mech_gvl_get_bool_slot(_sBusUp) != 0;
        Statusword = _sStatusword >= 0 ? mech_gvl_get_int_slot(_sStatusword) : 0;
        Ready = _sReady >= 0 && mech_gvl_get_bool_slot(_sReady) != 0;
        Enabled = _sEnabled >= 0 && mech_gvl_get_bool_slot(_sEnabled) != 0;
        Fault = _sFault >= 0 && mech_gvl_get_bool_slot(_sFault) != 0;
        TargetReached = _sTargetReach >= 0 && mech_gvl_get_bool_slot(_sTargetReach) != 0;
        ErrorCode = _sErrorCode >= 0 ? mech_gvl_get_int_slot(_sErrorCode) : 0;
        ActualPos = _sActualPos >= 0 ? mech_gvl_get_float_slot(_sActualPos) : 0.0;
        ActualVel = _sActualVel >= 0 ? mech_gvl_get_float_slot(_sActualVel) : 0.0;
        DinMask = _sDinMask >= 0 ? mech_gvl_get_int_slot(_sDinMask) : 0;
        In3 = _sIn3 >= 0 && mech_gvl_get_bool_slot(_sIn3) != 0;
        In4 = _sIn4 >= 0 && mech_gvl_get_bool_slot(_sIn4) != 0;
        In5 = _sIn5 >= 0 && mech_gvl_get_bool_slot(_sIn5) != 0;
        In6 = _sIn6 >= 0 && mech_gvl_get_bool_slot(_sIn6) != 0;
        Out1 = _sOut1 >= 0 && mech_gvl_get_bool_slot(_sOut1) != 0;
        Out2 = _sOut2 >= 0 && mech_gvl_get_bool_slot(_sOut2) != 0;
    }

    void enable(bool en = true) noexcept {
        if (_yieldToManual()) return;
        if (en && _sQuickStop >= 0) mech_gvl_set_bool_slot(_sQuickStop, 0);
        if (!en) {
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
            if (_sMoveAbs >= 0) mech_gvl_set_bool_slot(_sMoveAbs, 0);
            _pMA = 0;
        }
        if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, en ? 1 : 0);
    }

    void resetFault() noexcept { if (_yieldToManual()) return; if (_sFaultReset >= 0) { mech_gvl_set_bool_slot(_sFaultReset, 1); _pFR = 2; } }
    void jog(double vel) noexcept {
        if (_yieldToManual()) return;
        if (!std::isfinite(vel)) vel = 0.0;
        if (_sMoveAbs >= 0) mech_gvl_set_bool_slot(_sMoveAbs, 0);
        if (_sQuickStop >= 0) mech_gvl_set_bool_slot(_sQuickStop, 0);
        _pMA = 0;
        if (_sMode >= 0) mech_gvl_set_int_slot(_sMode, 3);
        if (vel > 0.0) {
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
            if (_sJogVel >= 0) mech_gvl_set_float_slot(_sJogVel, vel);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 1);
        } else if (vel < 0.0) {
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
            if (_sJogVel >= 0) mech_gvl_set_float_slot(_sJogVel, -vel);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 1);
        } else {
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
            if (_sJogVel >= 0) mech_gvl_set_float_slot(_sJogVel, 0.0);
        }
    }
    void moveTo(double pos, double vel) noexcept {
        if (_yieldToManual()) return;
        if (!std::isfinite(pos)) return;
        double v = std::isfinite(vel) ? std::fabs(vel) : 0.0;
        if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
        if (_sQuickStop >= 0) mech_gvl_set_bool_slot(_sQuickStop, 0);
        if (v > 0.0 && _sProfileVel >= 0) mech_gvl_set_float_slot(_sProfileVel, v);
        if (_sTargetPos >= 0) mech_gvl_set_float_slot(_sTargetPos, pos);
        __atomic_thread_fence(__ATOMIC_RELEASE);
        if (_sMode >= 0) mech_gvl_set_int_slot(_sMode, 1);
        __atomic_thread_fence(__ATOMIC_RELEASE);
        if (_sMoveAbs >= 0) { mech_gvl_set_bool_slot(_sMoveAbs, 1); _pMA = 2; }
    }
    void stop(bool quickStop = false) noexcept {
        if (_yieldToManual()) return;
        if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
        if (_sMoveAbs >= 0) mech_gvl_set_bool_slot(_sMoveAbs, 0);
        if (_sHome >= 0) mech_gvl_set_bool_slot(_sHome, 0);
        _pMA = 0; _pHM = 0;
        if (_sQuickStop >= 0) mech_gvl_set_bool_slot(_sQuickStop, quickStop ? 1 : 0);
    }
};

namespace AxisMode {
    constexpr int Disabled      = 0;
    constexpr int PositionChase = 1;
    constexpr int VelocityChase = 2;
    constexpr int HomeSearch    = 3;
}

struct FB_BundleAxis {
    int _sEnable = -1, _sFaultReset = -1, _sManualLease = -1, _sMode = -1;
    int _sTargetPos = -1, _sTargetVel = -1, _sProfileVel = -1, _sProfileAccel = -1, _sProfileDecel = -1;
    int _sNudgeDelta = -1, _sJogFwd = -1, _sJogRev = -1, _sMoveAbs = -1;
    int _sActualPos = -1, _sActualVel = -1, _sAtTarget = -1, _sInPos = -1, _sIsBusy = -1;
    int _sIsEnabled = -1, _sIsHomed = -1, _sIsFaulted = -1, _sFaultCode = -1;

    constexpr FB_BundleAxis() noexcept = default;
    constexpr FB_BundleAxis(int sEn, int sFr, int sMl, int sMd, int sTp, int sTv, int sPv, int sPa, int sPd,
                            int sNd, int sJf, int sJr, int sMa, int sAp, int sAv, int sAt, int sIp, int sIb,
                            int sIe, int sIh, int sIf, int sFc) noexcept
        : _sEnable(sEn), _sFaultReset(sFr), _sManualLease(sMl), _sMode(sMd),
          _sTargetPos(sTp), _sTargetVel(sTv), _sProfileVel(sPv), _sProfileAccel(sPa), _sProfileDecel(sPd),
          _sNudgeDelta(sNd), _sJogFwd(sJf), _sJogRev(sJr), _sMoveAbs(sMa),
          _sActualPos(sAp), _sActualVel(sAv), _sAtTarget(sAt), _sInPos(sIp), _sIsBusy(sIb),
          _sIsEnabled(sIe), _sIsHomed(sIh), _sIsFaulted(sIf), _sFaultCode(sFc) {}

    bool manualLease() const noexcept { return _sManualLease >= 0 && mech_gvl_get_bool_slot(_sManualLease) != 0; }
    bool isFaulted()   const noexcept { return _sIsFaulted >= 0 && mech_gvl_get_bool_slot(_sIsFaulted) != 0; }

    void enable(bool en = true) const noexcept {
        if (manualLease()) return;
        if (!en) {
            if (_sJogFwd >= 0)  mech_gvl_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0)  mech_gvl_set_bool_slot(_sJogRev, 0);
            if (_sMoveAbs >= 0) mech_gvl_set_bool_slot(_sMoveAbs, 0);
            if (_sMode >= 0)    mech_gvl_set_int_slot(_sMode, AxisMode::Disabled);
        }
        if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, en ? 1 : 0);
    }
    void disable() const noexcept { enable(false); }

    void moveTo(double pos, double vel = 0.0) const noexcept {
        if (manualLease() || !std::isfinite(pos) || isFaulted()) return;
        if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
        if (std::isfinite(vel) && std::fabs(vel) > 0.0 && _sProfileVel >= 0) mech_gvl_set_float_slot(_sProfileVel, std::fabs(vel));
        if (_sTargetPos >= 0) mech_gvl_set_float_slot(_sTargetPos, pos);
        __atomic_thread_fence(__ATOMIC_RELEASE);
        if (_sMode >= 0)   mech_gvl_set_int_slot(_sMode, AxisMode::PositionChase);
        if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 1);
    }
    void nudge(double delta) const noexcept {
        if (manualLease() || !std::isfinite(delta) || delta == 0.0 || isFaulted()) return;
        if (_sMode >= 0)       mech_gvl_set_int_slot(_sMode, AxisMode::PositionChase);
        if (_sEnable >= 0)     mech_gvl_set_bool_slot(_sEnable, 1);
        if (_sNudgeDelta >= 0) mech_gvl_set_float_slot(_sNudgeDelta, delta);
    }
    void jog(double vel) const noexcept {
        if (manualLease()) return;
        if (!std::isfinite(vel)) vel = 0.0;
        if (vel != 0.0 && isFaulted()) return;
        if (_sTargetVel >= 0) mech_gvl_set_float_slot(_sTargetVel, vel);
        if (vel > 0.0) {
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 1);
            if (_sMode >= 0)   mech_gvl_set_int_slot(_sMode, AxisMode::VelocityChase);
            if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 1);
        } else if (vel < 0.0) {
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 1);
            if (_sMode >= 0)   mech_gvl_set_int_slot(_sMode, AxisMode::VelocityChase);
            if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 1);
        } else {
            if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
            if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
            if (_sMode >= 0)   mech_gvl_set_int_slot(_sMode, AxisMode::Disabled);
        }
    }
    void home() const noexcept {
        if (manualLease() || isFaulted()) return;
        if (_sJogFwd >= 0) mech_gvl_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0) mech_gvl_set_bool_slot(_sJogRev, 0);
        if (_sMode >= 0)   mech_gvl_set_int_slot(_sMode, AxisMode::HomeSearch);
        if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 1);
    }
    void stop() const noexcept {
        if (manualLease()) return;
        if (_sJogFwd >= 0)    mech_gvl_set_bool_slot(_sJogFwd, 0);
        if (_sJogRev >= 0)    mech_gvl_set_bool_slot(_sJogRev, 0);
        if (_sMoveAbs >= 0)   mech_gvl_set_bool_slot(_sMoveAbs, 0);
        if (_sTargetVel >= 0) mech_gvl_set_float_slot(_sTargetVel, 0.0);
        if (_sMode >= 0)      mech_gvl_set_int_slot(_sMode, AxisMode::Disabled);
    }
    void resetFault() const noexcept { if (!manualLease() && _sFaultReset >= 0) mech_gvl_set_bool_slot(_sFaultReset, 1); }

    double  actualPos()  const noexcept { return _sActualPos >= 0 ? mech_gvl_get_float_slot(_sActualPos) : 0.0; }
    double  actualVel()  const noexcept { return _sActualVel >= 0 ? mech_gvl_get_float_slot(_sActualVel) : 0.0; }
    double  targetPos()  const noexcept { return _sTargetPos >= 0 ? mech_gvl_get_float_slot(_sTargetPos) : 0.0; }
    bool    inPos()      const noexcept { return _sInPos >= 0 ? (mech_gvl_get_bool_slot(_sInPos) != 0) : atTarget(); }
    bool    inPosition() const noexcept { return inPos(); }
    bool    atTarget()   const noexcept { return _sAtTarget >= 0 && mech_gvl_get_bool_slot(_sAtTarget) != 0; }
    bool    isBusy()     const noexcept { return _sIsBusy >= 0 && mech_gvl_get_bool_slot(_sIsBusy) != 0; }
    bool    isMoving()   const noexcept { return isBusy(); }
    bool    isEnabled()  const noexcept { return _sIsEnabled >= 0 && mech_gvl_get_bool_slot(_sIsEnabled) != 0; }
    bool    isHomed()    const noexcept { return _sIsHomed >= 0 && mech_gvl_get_bool_slot(_sIsHomed) != 0; }
    bool    fault()      const noexcept { return isFaulted(); }
    int64_t faultCode()  const noexcept { return _sFaultCode >= 0 ? mech_gvl_get_int_slot(_sFaultCode) : 0; }
};

struct FB_Cylinder {
    int _sCmdExtend = -1, _sCmdRetract = -1, _sFaultReset = -1;
    int _sIsExtended = -1, _sIsRetracted = -1, _sIsMoving = -1, _sStrokeMs = -1, _sFault = -1, _sFaultCode = -1;
    bool _extPrimary = true;

    constexpr FB_Cylinder() noexcept = default;
    constexpr FB_Cylinder(int sCe, int sCr, int sFr, int sIe, int sIr, int sIm, int sSm, int sFl, int sFc, bool extPri = true) noexcept
        : _sCmdExtend(sCe), _sCmdRetract(sCr), _sFaultReset(sFr),
          _sIsExtended(sIe), _sIsRetracted(sIr), _sIsMoving(sIm), _sStrokeMs(sSm), _sFault(sFl), _sFaultCode(sFc), _extPrimary(extPri) {}

    void extend() const noexcept {
        if (_sCmdRetract >= 0) mech_gvl_set_bool_slot(_sCmdRetract, 0);
        __atomic_thread_fence(__ATOMIC_RELEASE);
        if (_sCmdExtend >= 0)  mech_gvl_set_bool_slot(_sCmdExtend, 1);
    }
    void retract() const noexcept {
        if (_sCmdExtend >= 0)  mech_gvl_set_bool_slot(_sCmdExtend, 0);
        __atomic_thread_fence(__ATOMIC_RELEASE);
        if (_sCmdRetract >= 0) mech_gvl_set_bool_slot(_sCmdRetract, 1);
    }
    void open()    const noexcept { if (_extPrimary) extend();  else retract(); }
    void close()   const noexcept { if (_extPrimary) retract(); else extend();  }
    void lock()    const noexcept { if (_extPrimary) extend();  else retract(); }
    void unlock()  const noexcept { if (_extPrimary) retract(); else extend();  }
    void clamp()   const noexcept { if (_extPrimary) extend();  else retract(); }
    void unclamp() const noexcept { if (_extPrimary) retract(); else extend();  }
    void release() const noexcept {
        if (_sCmdExtend >= 0)  mech_gvl_set_bool_slot(_sCmdExtend, 0);
        if (_sCmdRetract >= 0) mech_gvl_set_bool_slot(_sCmdRetract, 0);
    }
    void resetFault() const noexcept { if (_sFaultReset >= 0) mech_gvl_set_bool_slot(_sFaultReset, 1); }

    bool    isExtended()  const noexcept { return _sIsExtended >= 0 && mech_gvl_get_bool_slot(_sIsExtended) != 0; }
    bool    isRetracted() const noexcept { return _sIsRetracted >= 0 && mech_gvl_get_bool_slot(_sIsRetracted) != 0; }
    bool    isOpen()      const noexcept { return _extPrimary ? isExtended()  : isRetracted(); }
    bool    isClosed()    const noexcept { return _extPrimary ? isRetracted() : isExtended();  }
    bool    isLocked()    const noexcept { return _extPrimary ? isExtended()  : isRetracted(); }
    bool    isUnlocked()  const noexcept { return _extPrimary ? isRetracted() : isExtended();  }
    bool    isClamped()   const noexcept { return _extPrimary ? isExtended()  : isRetracted(); }
    bool    isUnclamped() const noexcept { return _extPrimary ? isRetracted() : isExtended();  }
    bool    isMoving()    const noexcept { return _sIsMoving >= 0 && mech_gvl_get_bool_slot(_sIsMoving) != 0; }
    int64_t strokeMs()    const noexcept { return _sStrokeMs >= 0 ? mech_gvl_get_int_slot(_sStrokeMs) : 0; }
    bool    isFaulted()   const noexcept { return _sFault >= 0 && mech_gvl_get_bool_slot(_sFault) != 0; }
    bool    fault()       const noexcept { return isFaulted(); }
    int64_t faultCode()   const noexcept { return _sFaultCode >= 0 ? mech_gvl_get_int_slot(_sFaultCode) : 0; }
};

struct FB_PrimeMover {
    int _sCmdRun = -1, _sTargetRpm = -1, _sFaultReset = -1;
    int _sState = -1, _sActualRpm = -1, _sAtSpeed = -1, _sTemp = -1, _sFault = -1, _sFaultCode = -1;

    constexpr FB_PrimeMover() noexcept = default;
    constexpr FB_PrimeMover(int sCr, int sTr, int sFr, int sSt, int sAr, int sAs, int sTp, int sFl, int sFc) noexcept
        : _sCmdRun(sCr), _sTargetRpm(sTr), _sFaultReset(sFr),
          _sState(sSt), _sActualRpm(sAr), _sAtSpeed(sAs), _sTemp(sTp), _sFault(sFl), _sFaultCode(sFc) {}

    bool isFaulted() const noexcept { return _sFault >= 0 && mech_gvl_get_bool_slot(_sFault) != 0; }
    void start() const noexcept { if (!isFaulted() && _sCmdRun >= 0) mech_gvl_set_bool_slot(_sCmdRun, 1); }
    void start(double rpm) const noexcept { setRpm(rpm); start(); }
    void stop() const noexcept { if (_sCmdRun >= 0) mech_gvl_set_bool_slot(_sCmdRun, 0); }
    void setRpm(double rpm) const noexcept { if (std::isfinite(rpm) && rpm >= 0.0 && _sTargetRpm >= 0) mech_gvl_set_float_slot(_sTargetRpm, rpm); }
    void resetFault() const noexcept { if (_sFaultReset >= 0) mech_gvl_set_bool_slot(_sFaultReset, 1); }

    int64_t state()     const noexcept { return _sState >= 0 ? mech_gvl_get_int_slot(_sState) : 0; }
    double  actualRpm() const noexcept { return _sActualRpm >= 0 ? mech_gvl_get_float_slot(_sActualRpm) : 0.0; }
    double  targetRpm() const noexcept { return _sTargetRpm >= 0 ? mech_gvl_get_float_slot(_sTargetRpm) : 0.0; }
    bool    atSpeed()   const noexcept { return _sAtSpeed >= 0 && mech_gvl_get_bool_slot(_sAtSpeed) != 0; }
    bool    isRunning() const noexcept { return state() == 4; }
    double  temp()      const noexcept { return _sTemp >= 0 ? mech_gvl_get_float_slot(_sTemp) : 0.0; }
    int64_t faultCode() const noexcept { return _sFaultCode >= 0 ? mech_gvl_get_int_slot(_sFaultCode) : 0; }
};

struct FB_Loop {
    int _sEnable = -1, _sSetpoint = -1, _sKp = -1, _sKi = -1, _sKd = -1, _sFaultReset = -1;
    int _sActualPv = -1, _sOutputPct = -1, _sInBand = -1, _sFault = -1, _sFaultCode = -1;

    constexpr FB_Loop() noexcept = default;
    constexpr FB_Loop(int sEn, int sSp, int sKp, int sKi, int sKd, int sFr, int sPv, int sOp, int sIb, int sFl, int sFc) noexcept
        : _sEnable(sEn), _sSetpoint(sSp), _sKp(sKp), _sKi(sKi), _sKd(sKd), _sFaultReset(sFr),
          _sActualPv(sPv), _sOutputPct(sOp), _sInBand(sIb), _sFault(sFl), _sFaultCode(sFc) {}

    bool isFaulted() const noexcept { return _sFault >= 0 && mech_gvl_get_bool_slot(_sFault) != 0; }
    void enable() const noexcept { if (!isFaulted() && _sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 1); }
    void enable(double sp) const noexcept { setSetpoint(sp); enable(); }
    void disable() const noexcept { if (_sEnable >= 0) mech_gvl_set_bool_slot(_sEnable, 0); }
    void setSetpoint(double sp) const noexcept { if (std::isfinite(sp) && _sSetpoint >= 0) mech_gvl_set_float_slot(_sSetpoint, sp); }
    void setTarget(double sp) const noexcept { setSetpoint(sp); }
    void setTunings(double kp, double ki, double kd) const noexcept {
        if (std::isfinite(kp) && kp >= 0.0 && _sKp >= 0) mech_gvl_set_float_slot(_sKp, kp);
        if (std::isfinite(ki) && ki >= 0.0 && _sKi >= 0) mech_gvl_set_float_slot(_sKi, ki);
        if (std::isfinite(kd) && kd >= 0.0 && _sKd >= 0) mech_gvl_set_float_slot(_sKd, kd);
    }
    void resetFault() const noexcept { if (_sFaultReset >= 0) mech_gvl_set_bool_slot(_sFaultReset, 1); }

    double  actualPv()  const noexcept { return _sActualPv >= 0 ? mech_gvl_get_float_slot(_sActualPv) : 0.0; }
    double  actual()    const noexcept { return actualPv(); }
    double  setpoint()  const noexcept { return _sSetpoint >= 0 ? mech_gvl_get_float_slot(_sSetpoint) : 0.0; }
    double  outputPct() const noexcept { return _sOutputPct >= 0 ? mech_gvl_get_float_slot(_sOutputPct) : 0.0; }
    bool    inBand()    const noexcept { return _sInBand >= 0 && mech_gvl_get_bool_slot(_sInBand) != 0; }
    bool    isEnabled() const noexcept { return _sEnable >= 0 && mech_gvl_get_bool_slot(_sEnable) != 0; }
    int64_t faultCode() const noexcept { return _sFaultCode >= 0 ? mech_gvl_get_int_slot(_sFaultCode) : 0; }
};
};
