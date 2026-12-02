module control_loops;

import core.sync.mutex : Mutex;
import std.string : fromStringz, toStringz, strip, toUpper, toLower;
import std.conv : to;
import std.math : pow, fabs, isNaN, isFinite, fmin, fmax;
import std.json;
import std.format : format;
import shm_gvl;

struct CurveWaypoint {
    double t = 0.0;
    double y = 70.0;
    string curve = "LINEAR";
    double exp = 2.0;
    string label = "Stage";
}

struct ControlCard {
    string card_id;
    string name;
    string card_type = "PID"; // PROFILE_CURVE, PID, RAMP, SSR_PWM, HYSTERESIS
    string description;
    string unit = "°F";
    bool enabled = true;
    string pv_global = "temp_f";
    string sp_global = "target_temp_f";
    string out_global = "heater_active";
    string time_unit = "HOURS";
    string waypoints_json = "[]";
    CurveWaypoint[] waypoints;
    double assurance_max_dev = 5.0;
    string run_state = "STOPPED"; // RUNNING, PAUSED, STOPPED, COMPLETED
    double elapsed_sec = 0.0;
    double kp = 3.5;
    double ki = 0.2;
    double kd = 0.5;
    string direction = "REVERSE"; // REVERSE or DIRECT
    double out_min = 0.0;
    double out_max = 100.0;
    double deadband = 0.5;
    double rise_rate_per_sec = 1.5;
    double fall_rate_per_sec = 1.5;
    string curve_mode = "LINEAR";
    double window_sec = 10.0;
    double min_on_sec = 2.0;
    double min_off_sec = 2.0;
    double min_dwell_sec = 2.0;
    double last_pv = 72.0;
    double last_sp = 72.0;
    double last_output = 0.0;
    string updated_at = "";

    // Runtime transient state
    ulong last_eval_ns = 0;
    double integral_sum = 0.0;
    double prev_err = 0.0;
    bool prev_err_valid = false;
    double prev_pv = double.nan;
    bool prev_pv_valid = false;
    int coil_state = 0;
    ulong last_switch_ns = 0;
    ulong window_start_ns = 0;
    bool deviation_hold = false;
    string active_stage = "Ready";
    double pct_complete = 0.0;
    double current_t_unit = 0.0;
    double total_t_unit = 10.0;
    bool dirty = false;

    // Cached integer GVL slot handles (refreshed only when g_mech_shm.header.schema_gen changes)
    int pv_slot_idx = -2;
    int sp_slot_idx = -2;
    int out_slot_idx = -2;
    uint slot_schema_gen = 0;
}

__gshared ControlCard[] g_controllers;
__gshared Mutex g_ctrl_mutex;

private const(char)[] trimAsciiSlice(const(char)[] s) nothrow @nogc {
    size_t a = 0;
    size_t b = s.length;
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) a++;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) b--;
    return s[a .. b];
}

string sanitizeCtrlTagName(string raw) nothrow {
    const(char)[] s = trimAsciiSlice(raw);
    if (s.length > 2 && (s[0] == 'g' || s[0] == 'G') && s[1] == '.') {
        s = trimAsciiSlice(s[2 .. $]);
    }
    foreach (i; 0 .. s.length) {
        if (s[i] == ' ' || s[i] == '(' || s[i] == '\t') {
            s = s[0 .. i];
            break;
        }
    }
    return s.idup;
}

private int resolveCtrlTagSlot(const(char)[] raw) nothrow @nogc {
    if (g_mech_shm is null) return -1;
    const(char)[] s = trimAsciiSlice(raw);
    if (s.length == 0) return -1;
    if (s.length > 2 && (s[0] == 'g' || s[0] == 'G') && s[1] == '.') {
        s = trimAsciiSlice(s[2 .. $]);
    }
    foreach (i; 0 .. s.length) {
        if (s[i] == ' ' || s[i] == '(' || s[i] == '\t') {
            s = s[0 .. i];
            break;
        }
    }
    if (s.length == 0) return -1;
    bool hasDot = false;
    foreach (ch; s) {
        if (ch == '.') { hasDot = true; break; }
    }
    return shmFindSlotBySlice(g_mech_shm, s, !hasDot);
}

private void ensureCardSlotCache(ref ControlCard c) nothrow @nogc {
    if (g_mech_shm is null) return;
    uint curGen = g_mech_shm.header.schema_gen;
    if (c.slot_schema_gen == curGen && c.pv_slot_idx != -2) return;
    c.pv_slot_idx  = c.pv_global.length  ? resolveCtrlTagSlot(c.pv_global)  : -1;
    c.sp_slot_idx  = c.sp_global.length  ? resolveCtrlTagSlot(c.sp_global)  : -1;
    c.out_slot_idx = c.out_global.length ? resolveCtrlTagSlot(c.out_global) : -1;
    c.slot_schema_gen = curGen;
}

private static immutable string[16] PRECOMPUTED_STAGE_LABELS = [
    "Stage 1", "Stage 2", "Stage 3", "Stage 4",
    "Stage 5", "Stage 6", "Stage 7", "Stage 8",
    "Stage 9", "Stage 10", "Stage 11", "Stage 12",
    "Stage 13", "Stage 14", "Stage 15", "Stage 16"
];

void initControlLoops() {
    if (g_ctrl_mutex is null) {
        g_ctrl_mutex = newPiMutex();
    }
}

private double safeFinite(double v, double fallback = 0.0) nothrow @nogc {
    return isFinite(v) ? v : fallback;
}

double timeUnitFactorSec(string tu) nothrow @nogc {
    if (tu.length >= 3 && (tu[0] == 'D' || tu[0] == 'd')) return 86400.0;
    if (tu.length >= 1 && (tu[0] == 'H' || tu[0] == 'h')) return 3600.0;
    if (tu.length >= 1 && (tu[0] == 'M' || tu[0] == 'm')) return 60.0;
    return 1.0;
}

double evalSegmentMath(double y0, double y1, double u, const(char)[] curveType, double exp) nothrow @nogc {
    double uc = u < 0.0 ? 0.0 : (u > 1.0 ? 1.0 : u);
    double k = exp < 0.1 ? 0.1 : (exp > 10.0 ? 10.0 : exp);
    if (curveType.length >= 4 && (curveType[0] == 'S' || curveType[0] == 's') && (curveType[1] == 'T' || curveType[1] == 't')) {
        // STEP
        return uc >= 1.0 ? y1 : y0;
    }
    if (curveType.length >= 6 && (curveType[0] == 'P' || curveType[0] == 'p') && (curveType[5] == 'I' || curveType[5] == 'i')) {
        // POLY_IN
        return y0 + (y1 - y0) * pow(uc, k);
    }
    if (curveType.length >= 6 && (curveType[0] == 'P' || curveType[0] == 'p') && (curveType[5] == 'O' || curveType[5] == 'o')) {
        // POLY_OUT
        return y0 + (y1 - y0) * (1.0 - pow(1.0 - uc, k));
    }
    if (curveType.length >= 2 && (curveType[0] == 'S' || curveType[0] == 's') && curveType[1] == '_') {
        // S_CURVE
        return y0 + (y1 - y0) * (3.0 * uc * uc - 2.0 * uc * uc * uc);
    }
    return y0 + (y1 - y0) * uc;
}

CurveWaypoint[] parseWaypointsJson(string rawJson) {
    CurveWaypoint[] res;
    if (rawJson.strip().length == 0) return res;
    try {
        auto j = parseJSON(rawJson);
        if (j.type == JSONType.array) {
            foreach (el; j.array) {
                if (el.type != JSONType.object) continue;
                CurveWaypoint wp;
                if ("t" in el) {
                    if (el["t"].type == JSONType.float_) wp.t = el["t"].floating;
                    else if (el["t"].type == JSONType.integer) wp.t = cast(double)el["t"].integer;
                    else if (el["t"].type == JSONType.uinteger) wp.t = cast(double)el["t"].uinteger;
                }
                if ("y" in el) {
                    if (el["y"].type == JSONType.float_) wp.y = el["y"].floating;
                    else if (el["y"].type == JSONType.integer) wp.y = cast(double)el["y"].integer;
                    else if (el["y"].type == JSONType.uinteger) wp.y = cast(double)el["y"].uinteger;
                }
                if ("curve" in el && el["curve"].type == JSONType.string) wp.curve = el["curve"].str.toUpper();
                if ("exp" in el) {
                    if (el["exp"].type == JSONType.float_) wp.exp = el["exp"].floating;
                    else if (el["exp"].type == JSONType.integer) wp.exp = cast(double)el["exp"].integer;
                }
                if ("label" in el && el["label"].type == JSONType.string) wp.label = el["label"].str;
                res ~= wp;
            }
        }
    } catch (Exception) {}
    return res;
}

string serializeWaypointsJson(const CurveWaypoint[] wps) {
    JSONValue[] arr;
    foreach (wp; wps) {
        JSONValue o = parseJSON("{}");
        o["t"] = JSONValue(wp.t);
        o["y"] = JSONValue(wp.y);
        o["curve"] = JSONValue(wp.curve);
        o["exp"] = JSONValue(wp.exp);
        o["label"] = JSONValue(wp.label);
        arr ~= o;
    }
    return JSONValue(arr).toString();
}

void evaluateCurveAtTime(ref ControlCard c, double tUnit, out double targetY, out string stageLbl, out string segCurve) {
    if (c.waypoints.length == 0) {
        targetY = c.last_sp;
        stageLbl = "Idle";
        segCurve = "LINEAR";
        c.total_t_unit = 10.0;
        c.current_t_unit = 0.0;
        c.pct_complete = 0.0;
        return;
    }
    auto first = c.waypoints[0];
    auto last = c.waypoints[$ - 1];
    double totT = last.t > 1e-6 ? last.t : 1.0;
    double clampedT = tUnit < 0.0 ? 0.0 : (tUnit > totT ? totT : tUnit);
    c.total_t_unit = totT;
    c.current_t_unit = clampedT;
    c.pct_complete = fmin(100.0, fmax(0.0, (clampedT / totT) * 100.0));

    if (c.waypoints.length == 1 || clampedT <= first.t) {
        targetY = first.y;
        stageLbl = first.label.length ? first.label : "Stage 1";
        segCurve = first.curve;
        return;
    }
    if (clampedT >= last.t) {
        targetY = last.y;
        stageLbl = last.label.length ? last.label : "Final Stage";
        segCurve = last.curve;
        return;
    }
    for (size_t i = 0; i + 1 < c.waypoints.length; i++) {
        auto w0 = c.waypoints[i];
        auto w1 = c.waypoints[i + 1];
        if (clampedT <= w1.t || i + 2 == c.waypoints.length) {
            double span = w1.t - w0.t;
            double u = span > 1e-9 ? (clampedT - w0.t) / span : 1.0;
            string crv = w0.curve.length ? w0.curve : "LINEAR";
            double ex = w0.exp > 0 ? w0.exp : 2.0;
            if (crv == "LINEAR" && c.waypoints.length == 2 && w1.curve.length && w1.curve != "LINEAR") {
                crv = w1.curve;
                ex = w1.exp > 0 ? w1.exp : 2.0;
            }
            targetY = evalSegmentMath(w0.y, w1.y, u, crv, ex);
            if (w0.label.length) stageLbl = w0.label;
            else if (w1.label.length) stageLbl = w1.label;
            else if (i < PRECOMPUTED_STAGE_LABELS.length) stageLbl = PRECOMPUTED_STAGE_LABELS[i];
            else stageLbl = format("Stage %d", i + 1);
            segCurve = crv;
            return;
        }
    }
    targetY = last.y;
    stageLbl = last.label;
    segCurve = last.curve;
}

double stepProfileCard(const(char)[] cardId, double pvVal, const(char)[] cmd = "", double seekT = double.nan) {
    initControlLoops();
    const(char)[] idClean = trimAsciiSlice(cardId);
    const(char)[] cmdClean = trimAsciiSlice(cmd);
    synchronized (g_ctrl_mutex) {
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (g_controllers[i].card_id == idClean) {
                auto c = &g_controllers[i];
                ensureCardSlotCache(*c);
                ulong nowNs = monotonicNs();
                double dt = 0.0;
                if (c.last_eval_ns > 0 && nowNs > c.last_eval_ns) {
                    dt = cast(double)(nowNs - c.last_eval_ns) / 1_000_000_000.0;
                    if (dt > 60.0) dt = 1.0;
                }
                c.last_eval_ns = nowNs;

                double unitSec = timeUnitFactorSec(c.time_unit);
                if (shmAsciiEqualsCI(cmdClean, "START")) {
                    c.run_state = "RUNNING";
                    c.dirty = true;
                } else if (shmAsciiEqualsCI(cmdClean, "PAUSE")) {
                    c.run_state = "PAUSED";
                    c.dirty = true;
                } else if (shmAsciiEqualsCI(cmdClean, "RESET")) {
                    c.run_state = "STOPPED";
                    c.elapsed_sec = 0.0;
                    c.deviation_hold = false;
                    c.dirty = true;
                } else if (shmAsciiEqualsCI(cmdClean, "SEEK") && !isNaN(seekT)) {
                    c.elapsed_sec = fmax(0.0, seekT * unitSec);
                    c.dirty = true;
                }

                if (!isNaN(pvVal)) {
                    c.last_pv = pvVal;
                } else if (c.pv_slot_idx >= 0) {
                    c.last_pv = mech_gvl_get_float_slot(c.pv_slot_idx);
                } else if (c.pv_global.length) {
                    int resolvedIdx = resolveCtrlTagSlot(c.pv_global);
                    c.pv_slot_idx = resolvedIdx;
                    c.last_pv = resolvedIdx >= 0 ? mech_gvl_get_float_slot(resolvedIdx) : 0.0;
                }

                double curTUnit = c.elapsed_sec / unitSec;
                double tgt = 0.0;
                string stg, crv;
                evaluateCurveAtTime(*c, curTUnit, tgt, stg, crv);

                if (c.run_state == "RUNNING" && dt > 0.0) {
                    if (c.assurance_max_dev > 0.0 && fabs(c.last_pv - tgt) > c.assurance_max_dev) {
                        c.deviation_hold = true;
                    } else {
                        c.deviation_hold = false;
                        c.elapsed_sec += dt;
                        curTUnit = c.elapsed_sec / unitSec;
                        evaluateCurveAtTime(*c, curTUnit, tgt, stg, crv);
                        if (curTUnit >= c.total_t_unit) {
                            c.run_state = "COMPLETED";
                        }
                        c.dirty = true;
                    }
                } else {
                    c.deviation_hold = false;
                }

                c.active_stage = stg;
                c.last_sp = tgt;
                c.last_output = tgt;
                c.updated_at = nowTimeStr();
                return tgt;
            }
        }
    }
    return 72.0;
}

double evalProfileCardAtSec(const(char)[] cardId, double elapsedSec) {
    initControlLoops();
    const(char)[] idClean = trimAsciiSlice(cardId);
    synchronized (g_ctrl_mutex) {
        ptrdiff_t matchIdx = -1;
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (g_controllers[i].card_id == idClean || g_controllers[i].name == idClean) {
                matchIdx = cast(ptrdiff_t)i;
                break;
            }
        }
        if (matchIdx < 0) {
            for (size_t i = 0; i < g_controllers.length; i++) {
                if (shmAsciiEqualsCI(g_controllers[i].card_type, "PROFILE_CURVE")) {
                    matchIdx = cast(ptrdiff_t)i;
                    break;
                }
            }
        }
        if (matchIdx >= 0) {
            auto c = &g_controllers[matchIdx];
            c.elapsed_sec = fmax(0.0, elapsedSec);
            double unitSec = timeUnitFactorSec(c.time_unit);
            double curTUnit = c.elapsed_sec / unitSec;
            double tgt = 0.0;
            string stg, crv;
            evaluateCurveAtTime(*c, curTUnit, tgt, stg, crv);
            c.active_stage = stg;
            c.last_sp = tgt;
            c.last_output = tgt;
            c.updated_at = nowTimeStr();
            c.dirty = true;
            return tgt;
        }
    }
    return 72.0 + (elapsedSec > 0.0 ? fmin(93.0, elapsedSec * 1.5) : 0.0);
}

private ControlCard* getOrCreatePidCardLocked(const(char)[] cardId) {
    const(char)[] cleanSlice = trimAsciiSlice(cardId);
    if (cleanSlice.length == 0) cleanSlice = "default_pid";
    for (size_t i = 0; i < g_controllers.length; i++) {
        if (g_controllers[i].card_id == cleanSlice || g_controllers[i].name == cleanSlice) {
            return &g_controllers[i];
        }
    }
    string cleanId = cleanSlice.idup;
    ControlCard nc;
    nc.card_id = cleanId;
    nc.name = cleanId;
    nc.card_type = "PID";
    nc.pv_global = "";
    nc.sp_global = "";
    nc.out_global = "";
    nc.kp = 1.5;
    nc.ki = 0.5;
    nc.kd = 0.1;
    nc.direction = "REVERSE";
    nc.out_min = 0.0;
    nc.out_max = 100.0;
    nc.deadband = 0.0;
    nc.updated_at = nowTimeStr();
    nc.dirty = true;
    g_controllers ~= nc;
    return &g_controllers[$ - 1];
}

double stepPidCard(const(char)[] cardId, double pv, double sp, double dtOverride = 0.0) {
    initControlLoops();
    synchronized (g_ctrl_mutex) {
        auto c = getOrCreatePidCardLocked(cardId);
        ensureCardSlotCache(*c);
        ulong nowNs = monotonicNs();

        double outMin = isFinite(c.out_min) ? c.out_min : 0.0;
        double outMax = isFinite(c.out_max) ? c.out_max : 100.0;
        if (outMin > outMax) {
            double tmp = outMin;
            outMin = outMax;
            outMax = tmp;
        }
        double safeOff = (outMin <= 0.0 && outMax >= 0.0) ? 0.0 : outMin;
        if (!isFinite(pv) || !isFinite(sp)) {
            c.last_output = safeOff;
            c.updated_at = nowTimeStr();
            c.dirty = true;
            return safeOff;
        }

        // F-25: Freeze integral accumulation (anti-windup) and hold safe output when PV sensor slot is STALE or FAULT
        bool pvFaultOrStale = false;
        if (c.pv_slot_idx >= 0 && g_mech_shm !is null && c.pv_slot_idx < cast(int)MECH_MAX_GLOBALS) {
            ubyte q = g_mech_shm.globals[c.pv_slot_idx].quality;
            if (q == GVL_QUALITY_STALE || q == GVL_QUALITY_FAULT) pvFaultOrStale = true;
        }
        if (!pvFaultOrStale && c.pv_global.length > 0 && c.pv_slot_idx >= 0 && isGlobalStale(c.pv_global)) {
            pvFaultOrStale = true;
        }
        if (pvFaultOrStale) {
            c.prev_err_valid = false;
            c.last_eval_ns = nowNs;
            c.last_pv = pv;
            c.last_sp = sp;
            c.last_output = safeOff;
            c.updated_at = nowTimeStr();
            c.dirty = true;
            return safeOff;
        }

        double kp = (isFinite(c.kp) && c.kp >= 0.0) ? fmin(1e6, c.kp) : 0.0;
        double ki = (isFinite(c.ki) && c.ki >= 0.0) ? fmin(1e6, c.ki) : 0.0;
        double kd = (isFinite(c.kd) && c.kd >= 0.0) ? fmin(1e6, c.kd) : 0.0;
        double db = (isFinite(c.deadband) && c.deadband > 0.0) ? c.deadband : 0.0;
        if (!isFinite(c.integral_sum)) c.integral_sum = 0.0;
        if (!isFinite(c.prev_err)) {
            c.prev_err = 0.0;
            c.prev_err_valid = false;
        }

        double err = shmAsciiEqualsCI(c.direction, "DIRECT") ? (pv - sp) : (sp - pv);
        if (db > 0.0 && fabs(err) <= db) {
            err = 0.0;
        }

        double dt = 0.0;
        if (isFinite(dtOverride) && dtOverride > 0.0) {
            dt = fmin(60.0, dtOverride);
            if (!c.prev_err_valid) {
                c.prev_err = err;
                c.prev_err_valid = true;
                c.prev_pv = pv;
                c.prev_pv_valid = true;
            }
            c.last_eval_ns = nowNs;
        } else if (c.last_eval_ns == 0 || !c.prev_err_valid || (nowNs > c.last_eval_ns && (nowNs - c.last_eval_ns) > 10_000_000_000UL)) {
            c.last_eval_ns = nowNs;
            c.prev_err = err;
            c.prev_err_valid = true;
            c.prev_pv = pv;
            c.prev_pv_valid = true;
            dt = 0.0;
        } else {
            if (nowNs > c.last_eval_ns) {
                dt = fmin(60.0, cast(double)(nowNs - c.last_eval_ns) / 1_000_000_000.0);
            }
            c.last_eval_ns = nowNs;
        }

        double pTerm = kp * err;
        if (ki > 0.0) {
            c.integral_sum += err * dt * ki;
        }
        if (c.integral_sum > outMax) c.integral_sum = outMax;
        if (c.integral_sum < outMin) c.integral_sum = outMin;

        double dTerm = (c.prev_err_valid && dt > 1e-6) ? (((err - c.prev_err) / dt) * kd) : 0.0;
        if (!isFinite(dTerm)) dTerm = 0.0;
        c.prev_err = err;
        c.prev_err_valid = true;
        c.prev_pv = pv;
        c.prev_pv_valid = true;

        double outVal = pTerm + c.integral_sum + dTerm;
        if (!isFinite(outVal)) outVal = safeOff;
        if (outVal > outMax) outVal = outMax;
        if (outVal < outMin) outVal = outMin;

        c.last_pv = pv;
        c.last_sp = sp;
        c.last_output = outVal;
        c.updated_at = nowTimeStr();
        c.dirty = true;
        return outVal;
    }
}

double stepRampCard(const(char)[] cardId, double target, double dtOverride = 0.0, double initVal = double.nan) {
    if (!isFinite(target)) return isFinite(initVal) ? initVal : 0.0;
    initControlLoops();
    const(char)[] idClean = trimAsciiSlice(cardId);
    synchronized (g_ctrl_mutex) {
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (g_controllers[i].card_id == idClean) {
                auto c = &g_controllers[i];
                ensureCardSlotCache(*c);
                ulong nowNs = monotonicNs();
                double dt = isFinite(dtOverride) ? dtOverride : 0.0;
                if (dt <= 0.0) {
                    if (c.last_eval_ns > 0 && nowNs > c.last_eval_ns) {
                        dt = cast(double)(nowNs - c.last_eval_ns) / 1_000_000_000.0;
                    }
                    if (dt <= 0.0 || dt > 30.0) dt = 0.1;
                }
                if ((c.last_eval_ns == 0 || !isFinite(c.last_output)) && isFinite(initVal)) {
                    c.last_output = initVal;
                } else if (!isFinite(c.last_output)) {
                    c.last_output = target;
                }
                c.last_eval_ns = nowNs;

                double cur = c.last_output;
                double diff = target - cur;
                double maxRise = fmax(0.001, safeFinite(c.rise_rate_per_sec, 1.5)) * dt;
                double maxFall = fmax(0.001, safeFinite(c.fall_rate_per_sec, 1.5)) * dt;
                double nextVal = target;
                if (diff > maxRise) nextVal = cur + maxRise;
                else if (diff < -maxFall) nextVal = cur - maxFall;

                c.last_pv = cur;
                c.last_sp = target;
                c.last_output = nextVal;
                c.updated_at = nowTimeStr();
                c.dirty = true;
                return nextVal;
            }
        }
    }
    return target;
}

int stepSsrCard(const(char)[] cardId, double dutyPct) {
    const(char)[] idClean = trimAsciiSlice(cardId);
    if (!isFinite(dutyPct)) {
        initControlLoops();
        synchronized (g_ctrl_mutex) {
            for (size_t i = 0; i < g_controllers.length; i++) {
                if (g_controllers[i].card_id == idClean) {
                    g_controllers[i].coil_state = 0;
                    g_controllers[i].last_pv = 0.0;
                    g_controllers[i].last_output = 0.0;
                    g_controllers[i].updated_at = nowTimeStr();
                    g_controllers[i].dirty = true;
                    break;
                }
            }
        }
        return 0;
    }
    initControlLoops();
    synchronized (g_ctrl_mutex) {
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (g_controllers[i].card_id == idClean) {
                auto c = &g_controllers[i];
                ensureCardSlotCache(*c);
                ulong nowNs = monotonicNs();
                if (c.window_start_ns == 0) {
                    c.window_start_ns = nowNs;
                    c.last_switch_ns = nowNs;
                }
                double winSec = fmax(0.5, safeFinite(c.window_sec, 10.0));
                double clampedDuty = fmin(100.0, fmax(0.0, dutyPct));
                double elapsedWin = cast(double)(nowNs - c.window_start_ns) / 1_000_000_000.0;
                if (elapsedWin >= winSec) {
                    c.window_start_ns = nowNs;
                    elapsedWin = 0.0;
                }
                double onTime = winSec * (clampedDuty / 100.0);
                int desired = (elapsedWin < onTime && clampedDuty > 0.0) ? 1 : 0;
                double sinceSwitch = cast(double)(nowNs - c.last_switch_ns) / 1_000_000_000.0;
                if (desired != c.coil_state) {
                    if (c.coil_state == 1 && sinceSwitch < safeFinite(c.min_on_sec, 0.0)) {
                        desired = 1;
                    } else if (c.coil_state == 0 && sinceSwitch < safeFinite(c.min_off_sec, 0.0)) {
                        desired = 0;
                    } else {
                        c.coil_state = desired;
                        c.last_switch_ns = nowNs;
                    }
                }
                c.last_pv = clampedDuty;
                c.last_output = c.coil_state;
                c.updated_at = nowTimeStr();
                c.dirty = true;
                return c.coil_state;
            }
        }
    }
    return dutyPct >= 50.0 ? 1 : 0;
}

int stepHysteresisCard(const(char)[] cardId, double pv, double sp) {
    const(char)[] idClean = trimAsciiSlice(cardId);
    if (!isFinite(pv) || !isFinite(sp)) {
        initControlLoops();
        synchronized (g_ctrl_mutex) {
            for (size_t i = 0; i < g_controllers.length; i++) {
                if (g_controllers[i].card_id == idClean || g_controllers[i].name == idClean) {
                    g_controllers[i].coil_state = 0;
                    g_controllers[i].last_output = 0.0;
                    g_controllers[i].updated_at = nowTimeStr();
                    g_controllers[i].dirty = true;
                }
            }
        }
        return 0;
    }
    initControlLoops();
    synchronized (g_ctrl_mutex) {
        for (size_t i = 0; i < g_controllers.length; i++) {
            if (g_controllers[i].card_id == idClean || g_controllers[i].name == idClean) {
                auto c = &g_controllers[i];
                ensureCardSlotCache(*c);
                ulong nowNs = monotonicNs();
                if (c.last_switch_ns == 0) c.last_switch_ns = nowNs;
                double db = fmax(0.0, safeFinite(c.deadband, 0.0));
                int desired = c.coil_state;
                if (shmAsciiEqualsCI(c.direction, "DIRECT")) {
                    // Cooling
                    if (pv >= sp + db) desired = 1;
                    else if (pv <= sp - db) desired = 0;
                } else {
                    // Heating (REVERSE)
                    if (pv <= sp - db) desired = 1;
                    else if (pv >= sp + db) desired = 0;
                }
                double sinceSwitch = cast(double)(nowNs - c.last_switch_ns) / 1_000_000_000.0;
                if (desired != c.coil_state && sinceSwitch >= safeFinite(c.min_dwell_sec, 0.0)) {
                    c.coil_state = desired;
                    c.last_switch_ns = nowNs;
                }
                c.last_pv = pv;
                c.last_sp = sp;
                c.last_output = c.coil_state;
                c.updated_at = nowTimeStr();
                c.dirty = true;
                return c.coil_state;
            }
        }
    }
    return pv < sp ? 1 : 0;
}

// =========================================================================
// EXTERN(C) ENTRY POINTS FOR NATIVE DLANG / C++ BLOCKS (curve.*, pid.*, ctrl.*)
// =========================================================================

export extern(C) double mech_curve_eval(const(char)* profileName, double elapsedSec) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = profileName !is null ? fromStringz(profileName) : "";
        return evalProfileCardAtSec(cid, elapsedSec);
    } catch (Throwable) {
        return 72.0;
    }
}

export extern(C) double mech_ctrl_profile(const(char)* cardId, double pv, const(char)* cmd) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        const(char)[] cstr = cmd !is null ? fromStringz(cmd) : "";
        return stepProfileCard(cid, pv, cstr);
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_ctrl_pid(const(char)* cardId, double pv, double sp, double dt) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        return stepPidCard(cid, pv, sp, dt);
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) void mech_ctrl_pid_tunings(const(char)* cardId, double kp, double ki, double kd) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.kp = kp;
            c.ki = ki;
            c.kd = kd;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) void mech_ctrl_pid_set_kp(const(char)* cardId, double kp) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.kp = kp;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) void mech_ctrl_pid_set_ki(const(char)* cardId, double ki) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.ki = ki;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) void mech_ctrl_pid_set_kd(const(char)* cardId, double kd) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.kd = kd;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) void mech_ctrl_pid_limits(const(char)* cardId, double minOut, double maxOut) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.out_min = minOut;
            c.out_max = maxOut;
            if (c.integral_sum > maxOut) c.integral_sum = maxOut;
            if (c.integral_sum < minOut) c.integral_sum = minOut;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) void mech_ctrl_pid_reset(const(char)* cardId) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        initControlLoops();
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        synchronized (g_ctrl_mutex) {
            auto c = getOrCreatePidCardLocked(cid);
            c.integral_sum = 0.0;
            c.prev_err = 0.0;
            c.prev_err_valid = false;
            c.prev_pv = double.nan;
            c.prev_pv_valid = false;
            c.last_eval_ns = 0;
            c.last_output = 0.0;
            c.updated_at = nowTimeStr();
            c.dirty = true;
        }
    } catch (Throwable) {}
}

export extern(C) double mech_ctrl_ramp(const(char)* cardId, double target, double dt, double initVal) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        return stepRampCard(cid, target, dt, initVal);
    } catch (Throwable) {
        return target;
    }
}

export extern(C) int mech_ctrl_ssr(const(char)* cardId, double dutyPct) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        return stepSsrCard(cid, dutyPct);
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) int mech_ctrl_hysteresis(const(char)* cardId, double pv, double sp) nothrow {
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        const(char)[] cid = cardId !is null ? fromStringz(cardId) : "";
        return stepHysteresisCard(cid, pv, sp);
    } catch (Throwable) {
        return 0;
    }
}

string formatCtrlDlangSignature(const ref ControlCard c) {
    string cid = c.card_id.length ? c.card_id : "loop_id";
    string ct = c.card_type.toUpper();
    string pvClean = sanitizeCtrlTagName(c.pv_global);
    string spClean = sanitizeCtrlTagName(c.sp_global);
    string pv = pvClean.length ? pvClean : "temp_f";
    string sp = spClean.length ? spClean : "target_temp_f";
    if (ct == "PROFILE_CURVE") return format(`curve.eval("%s", elapsedSec)`, cid);
    if (ct == "PID") return format(`pid.compute("%s", g.%s, g.%s)`, cid, pv, sp);
    if (ct == "RAMP") return format(`ctrl.ramp("%s", 165.0, 0.0, g.%s)`, cid, pv);
    if (ct == "SSR_PWM") return format(`ctrl.ssr("%s", duty)`, cid);
    return format(`ctrl.hysteresis("%s", g.%s, g.%s)`, cid, pv, sp);
}

string formatCtrlDlangSnippet(const ref ControlCard c) {
    string cid = c.card_id.length ? c.card_id : "loop_id";
    string ct = c.card_type.toUpper();
    if (ct == "PROFILE_CURVE") {
        return format(`double sp = curve.eval("%s", 10.0);`, cid);
    }
    if (ct == "PID") {
        string pvClean = sanitizeCtrlTagName(c.pv_global);
        string spClean = sanitizeCtrlTagName(c.sp_global);
        string pv = pvClean.length ? ("g." ~ pvClean) : "70.0";
        string sp = spClean.length ? ("g." ~ spClean) : "sp";
        string outClean = sanitizeCtrlTagName(c.out_global);
        if (outClean.length > 0) {
            return format(`g.%s = pid.compute("%s", %s, %s);`, outClean, cid, pv, sp);
        }
        return format(`double outPct = pid.compute("%s", %s, %s);`, cid, pv, sp);
    }
    string sig = formatCtrlDlangSignature(c);
    string outTag = sanitizeCtrlTagName(c.out_global);
    if (outTag.length > 0) {
        return format("g.%s = %s;", outTag, sig);
    }
    return format("auto out_val = %s;", sig);
}

JSONValue buildControlCardRuntimeJson(ref ControlCard c) {
    double tgt = c.last_output;
    string stg = c.active_stage;
    string crv = "LINEAR";
    if (c.card_type.toUpper() == "PROFILE_CURVE") {
        double unitSec = timeUnitFactorSec(c.time_unit);
        evaluateCurveAtTime(c, c.elapsed_sec / unitSec, tgt, stg, crv);
        c.last_output = tgt;
        c.active_stage = stg;
    }
    JSONValue rt = parseJSON("{}");
    rt["card_id"] = JSONValue(c.card_id);
    rt["card_type"] = JSONValue(c.card_type);
    rt["run_state"] = JSONValue(c.run_state);
    rt["elapsed_sec"] = JSONValue(safeFinite(c.elapsed_sec));
    rt["current_t_unit"] = JSONValue(safeFinite(c.current_t_unit));
    rt["total_t_unit"] = JSONValue(safeFinite(c.total_t_unit, 10.0));
    rt["pct_complete"] = JSONValue(safeFinite(c.pct_complete));
    rt["current_target"] = JSONValue(safeFinite(c.last_output));
    rt["active_stage"] = JSONValue(c.active_stage);
    rt["deviation_hold"] = JSONValue(c.deviation_hold);
    rt["last_pv"] = JSONValue(safeFinite(c.last_pv));
    rt["last_sp"] = JSONValue(safeFinite(c.last_sp));
    rt["last_output"] = JSONValue(safeFinite(c.last_output));
    rt["coil_state"] = JSONValue(c.coil_state);
    rt["duty_pct"] = JSONValue(safeFinite(c.last_pv));
    rt["updated_at"] = JSONValue(c.updated_at);
    return rt;
}

JSONValue buildControlCardJson(ref ControlCard c) {
    JSONValue rt = buildControlCardRuntimeJson(c);
    JSONValue o = parseJSON("{}");
    o["card_id"] = JSONValue(c.card_id);
    o["name"] = JSONValue(c.name);
    o["card_type"] = JSONValue(c.card_type);
    o["description"] = JSONValue(c.description);
    o["unit"] = JSONValue(c.unit);
    o["enabled"] = JSONValue(c.enabled ? 1 : 0);
    o["pv_global"] = JSONValue(c.pv_global);
    o["sp_global"] = JSONValue(c.sp_global);
    o["out_global"] = JSONValue(c.out_global);
    o["time_unit"] = JSONValue(c.time_unit);
    o["waypoints_json"] = JSONValue(c.waypoints_json);
    try {
        o["waypoints"] = parseJSON(c.waypoints_json.length ? c.waypoints_json : "[]");
    } catch (Exception) {
        o["waypoints"] = parseJSON("[]");
    }
    o["assurance_max_dev"] = JSONValue(safeFinite(c.assurance_max_dev, 5.0));
    o["run_state"] = JSONValue(c.run_state);
    o["elapsed_sec"] = JSONValue(safeFinite(c.elapsed_sec));
    o["kp"] = JSONValue(safeFinite(c.kp, 1.5));
    o["ki"] = JSONValue(safeFinite(c.ki, 0.2));
    o["kd"] = JSONValue(safeFinite(c.kd, 0.1));
    o["direction"] = JSONValue(c.direction);
    o["out_min"] = JSONValue(safeFinite(c.out_min, 0.0));
    o["out_max"] = JSONValue(safeFinite(c.out_max, 100.0));
    o["deadband"] = JSONValue(safeFinite(c.deadband, 0.5));
    o["rise_rate_per_sec"] = JSONValue(safeFinite(c.rise_rate_per_sec, 1.5));
    o["fall_rate_per_sec"] = JSONValue(safeFinite(c.fall_rate_per_sec, 1.5));
    o["curve_mode"] = JSONValue(c.curve_mode);
    o["window_sec"] = JSONValue(safeFinite(c.window_sec, 10.0));
    o["min_on_sec"] = JSONValue(safeFinite(c.min_on_sec, 2.0));
    o["min_off_sec"] = JSONValue(safeFinite(c.min_off_sec, 2.0));
    o["min_dwell_sec"] = JSONValue(safeFinite(c.min_dwell_sec, 2.0));
    o["last_pv"] = JSONValue(safeFinite(c.last_pv));
    o["last_sp"] = JSONValue(safeFinite(c.last_sp));
    o["last_output"] = JSONValue(safeFinite(c.last_output));
    o["updated_at"] = JSONValue(c.updated_at);
    o["call_signature"] = JSONValue(formatCtrlDlangSignature(c));
    o["snippet"] = JSONValue(formatCtrlDlangSnippet(c));
    o["runtime"] = rt;
    return o;
}
