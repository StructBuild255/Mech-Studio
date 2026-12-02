module hal.sdk_data_ml;

import core.sys.posix.unistd;
import core.sys.posix.fcntl;
import core.sys.posix.termios;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.sys.socket;
import core.sys.posix.netinet.in_;
import core.sys.posix.arpa.inet : inet_addr;
import core.sys.posix.time : timespec, clock_gettime, CLOCK_MONOTONIC, clockid_t, time_t, time, tm, localtime_r;
import core.stdc.string : memcpy, memset, strlen, strncpy, strncmp;
import core.stdc.stdio : snprintf, fprintf, fflush, stderr;
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR, ENODEV, EBADF, EIO;
import core.thread : Thread;
import core.time : msecs;
import core.sync.mutex : Mutex;
import core.atomic : atomicOp, atomicExchange, atomicLoad, atomicStore, cas;
import core.sys.posix.sched : sched_yield;
import core.sys.posix.sys.uio : iovec;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, startsWith, endsWith, indexOf, join, replace;
import std.conv : to;
import std.math : sqrt, log, log2, pow, fabs, isNaN, fmin, fmax, ceil;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, getSize, readText, dirEntries, SpanMode, isDir, remove, readLink, copy;
import std.path : baseName, buildPath, dirName, buildNormalizedPath;
import std.process : execute, executeShell, pipeShell, Redirect;
import core.sys.posix.dlfcn : dlopen, dlsym, dlclose, RTLD_NOW, RTLD_LOCAL;
import shm_gvl;
import runtime.so_compiler : mechLdcSharedFlags, retireDlHandle, nextSoBuildSeq, removeCompileScratchFiles;
import runtime.blackbox : BlackboxEventType, BlackboxSeverity, recordBlackboxEvent;

import hal.hal_core;
import hal.hal_serial_modbus;
import hal.hal_can_i2c;

// =========================================================================
// PERSISTENT-STATE SDK HELPERS: risingEdge, fallingEdge, ton/holdFor, every, smooth
// =========================================================================

struct MechSdkStateSlot {
    char[96] key;
    bool used;
    bool edge_seeded;
    int prev_state;
    ulong timer_start_ns;
    bool timer_running;
    ulong last_every_ns;
    bool smooth_seeded;
    double smooth_val;
    bool hyst_seeded;
    int hyst_state;
    bool pid_seeded;
    ulong pid_last_ns;
    double pid_integral;
    double pid_prev_err;
}

__gshared MechSdkStateSlot[512] g_sdk_state_slots;
__gshared PiMutex g_sdk_state_mutex;

package void lockSdkState() nothrow @nogc {
    enterSdkCritical();
    g_sdk_state_mutex.lock();
}

package void unlockSdkState() nothrow @nogc {
    g_sdk_state_mutex.unlock();
    exitSdkCritical();
}

package MechSdkStateSlot* getOrAllocSdkSlot(const(char)* keyPtr) nothrow @nogc {
    if (keyPtr is null) keyPtr = "default";
    for (size_t i = 0; i < g_sdk_state_slots.length; i++) {
        if (g_sdk_state_slots[i].used && strncmp(g_sdk_state_slots[i].key.ptr, keyPtr, 95) == 0) {
            return &g_sdk_state_slots[i];
        }
    }
    for (size_t i = 0; i < g_sdk_state_slots.length; i++) {
        if (!g_sdk_state_slots[i].used) {
            memset(&g_sdk_state_slots[i], 0, MechSdkStateSlot.sizeof);
            size_t len = strlen(keyPtr);
            if (len > 95) len = 95;
            memcpy(g_sdk_state_slots[i].key.ptr, keyPtr, len);
            g_sdk_state_slots[i].key[len] = 0;
            g_sdk_state_slots[i].used = true;
            return &g_sdk_state_slots[i];
        }
    }
    return &g_sdk_state_slots[0];
}

export extern(C) int mech_sdk_rising_edge(const(char)* key, int cond) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    int cur = (cond != 0) ? 1 : 0;
    if (!slot.edge_seeded) {
        slot.edge_seeded = true;
        slot.prev_state = 0;
    }
    int fired = (slot.prev_state == 0 && cur == 1) ? 1 : 0;
    slot.prev_state = cur;
    return fired;
}

export extern(C) int mech_sdk_falling_edge(const(char)* key, int cond) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    int cur = (cond != 0) ? 1 : 0;
    if (!slot.edge_seeded) {
        slot.edge_seeded = true;
        slot.prev_state = cur;
        return 0;
    }
    int fired = (slot.prev_state == 1 && cur == 0) ? 1 : 0;
    slot.prev_state = cur;
    return fired;
}

export extern(C) int mech_sdk_ton(const(char)* key, int cond, long delay_ms) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    if (cond == 0) {
        slot.timer_running = false;
        slot.timer_start_ns = 0;
        return 0;
    }
    if (delay_ms <= 0) return 1;
    ulong nowNs = monotonicNs();
    if (!slot.timer_running) {
        slot.timer_running = true;
        slot.timer_start_ns = nowNs;
        return 0;
    }
    ulong reqNs = cast(ulong)delay_ms * 1_000_000UL;
    return (nowNs >= slot.timer_start_ns && (nowNs - slot.timer_start_ns) >= reqNs) ? 1 : 0;
}

export extern(C) int mech_sdk_tof(const(char)* key, int cond, long delay_ms) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    if (cond != 0) {
        slot.timer_running = false;
        slot.timer_start_ns = 0;
        slot.prev_state = 1;
        return 1;
    }
    if (delay_ms <= 0) {
        slot.prev_state = 0;
        return 0;
    }
    ulong nowNs = monotonicNs();
    if (slot.prev_state == 1) {
        slot.prev_state = 0;
        slot.timer_running = true;
        slot.timer_start_ns = nowNs;
        return 1;
    }
    if (slot.timer_running) {
        ulong reqNs = cast(ulong)delay_ms * 1_000_000UL;
        if (nowNs >= slot.timer_start_ns && (nowNs - slot.timer_start_ns) < reqNs) {
            return 1;
        }
        slot.timer_running = false;
    }
    return 0;
}

export extern(C) int mech_sdk_pulse(const(char)* key, int cond, long duration_ms) nothrow @nogc {
    if (duration_ms <= 0) return 0;
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    ulong nowNs = monotonicNs();
    ulong reqNs = cast(ulong)duration_ms * 1_000_000UL;
    if (slot.timer_running) {
        if (nowNs >= slot.timer_start_ns && (nowNs - slot.timer_start_ns) < reqNs) {
            slot.prev_state = (cond != 0) ? 1 : 0;
            return 1;
        }
        slot.timer_running = false;
    }
    if (cond != 0 && slot.prev_state == 0) {
        slot.timer_running = true;
        slot.timer_start_ns = nowNs;
        slot.prev_state = 1;
        return 1;
    }
    slot.prev_state = (cond != 0) ? 1 : 0;
    return 0;
}

export extern(C) int mech_sdk_every(const(char)* key, long interval_ms) nothrow @nogc {
    if (interval_ms <= 0) return 1;
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    ulong nowNs = monotonicNs();
    ulong reqNs = cast(ulong)interval_ms * 1_000_000UL;
    if (slot.last_every_ns == 0 || (nowNs >= slot.last_every_ns && (nowNs - slot.last_every_ns) >= reqNs)) {
        slot.last_every_ns = nowNs;
        return 1;
    }
    return 0;
}

export extern(C) double mech_sdk_smooth(const(char)* key, double rawVal, double alpha) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    if (alpha < 0.0) alpha = 0.0;
    if (alpha > 1.0) alpha = 1.0;
    if (!slot.smooth_seeded) {
        slot.smooth_seeded = true;
        slot.smooth_val = rawVal;
        return rawVal;
    }
    slot.smooth_val = alpha * rawVal + (1.0 - alpha) * slot.smooth_val;
    return slot.smooth_val;
}

export extern(C) int mech_sdk_hysteresis(const(char)* key, double pv, double setpoint, double deadband) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    if (deadband < 0.0) deadband = -deadband;
    if (!slot.hyst_seeded) {
        slot.hyst_seeded = true;
        slot.hyst_state = (pv <= setpoint - deadband) ? 1 : 0;
    } else {
        if (pv <= setpoint - deadband) {
            slot.hyst_state = 1;
        } else if (pv >= setpoint + deadband) {
            slot.hyst_state = 0;
        }
    }
    return slot.hyst_state;
}

export extern(C) double mech_sdk_pid(const(char)* key, double pv, double sp, double kp, double ki, double kd, double out_min, double out_max) nothrow @nogc {
    lockSdkState();
    scope(exit) unlockSdkState();
    auto slot = getOrAllocSdkSlot(key);
    if (out_max < out_min) {
        double tmp = out_min;
        out_min = out_max;
        out_max = tmp;
    }
    ulong nowNs = monotonicNs();
    double err = sp - pv;
    double dtSec = 0.1;
    if (!slot.pid_seeded) {
        slot.pid_seeded = true;
        slot.pid_last_ns = nowNs;
        slot.pid_integral = 0.0;
        slot.pid_prev_err = err;
    } else {
        if (nowNs > slot.pid_last_ns) {
            dtSec = cast(double)(nowNs - slot.pid_last_ns) / 1_000_000_000.0;
            if (dtSec <= 0.0001) dtSec = 0.0001;
            if (dtSec > 10.0) dtSec = 10.0;
        }
        slot.pid_last_ns = nowNs;
    }
    double pTerm = kp * err;
    slot.pid_integral += ki * err * dtSec;
    if (slot.pid_integral > out_max) slot.pid_integral = out_max;
    if (slot.pid_integral < out_min) slot.pid_integral = out_min;
    double dTerm = (dtSec > 0.0) ? (kd * (err - slot.pid_prev_err) / dtSec) : 0.0;
    slot.pid_prev_err = err;
    double outVal = pTerm + slot.pid_integral + dTerm;
    if (outVal > out_max) outVal = out_max;
    if (outVal < out_min) outVal = out_min;
    return outVal;
}

// =========================================================================
// NATIVE LOOKUP TABLES (lut), ROLLING ARRAYS (arr), DATAFRAMES (df) &
// PURE-DLANG ISOLATION FOREST ANOMALY DETECTOR (ml)
// =========================================================================

struct LutPoint {
    double x;
    double y;
}

struct MechSignalArray {
    string name;
    double[1024] buf;
    int start_idx = 0;
    int count = 0;
    int max_len = 256;
    bool seeded = false;
}

struct MechDataFrame {
    string name;
    string family = "GENERAL";
    int max_rows = 256;
    string[] col_names;
    string[] col_types;
    double[][2048] rows;
    string[][2048] str_rows;
    int start_idx = 0;
    int row_count = 0;
    string description = "";
    string updated_at = "";
    bool dirty = false;
}

struct ITreeNode {
    int split_col = -1; // -1 = leaf node
    double split_val = 0.0;
    int left = -1;
    int right = -1;
    int leaf_size = 0;
    double col_min = 0.0;
    double col_max = 0.0;
}

struct IsolationForestModel {
    string df_name;
    string[] col_names;
    int sample_size = 256;
    ITreeNode[][] trees;
    string updated_at;
    bool dirty = false;
}

__gshared Mutex g_data_prim_mutex;
__gshared MechSignalArray[] g_signal_arrays;
__gshared MechDataFrame[] g_dataframes;
__gshared IsolationForestModel[] g_iforest_models;
__gshared ulong g_iforest_rng_state = 0x853C49E6748FEA9BUL;

void ensureDataPrimMutex() nothrow {
    if (g_data_prim_mutex is null) {
        try { g_data_prim_mutex = new Mutex(); } catch (Throwable) {}
    }
}

package ulong nextXorShift64() nothrow @nogc {
    ulong x = g_iforest_rng_state;
    if (x == 0) x = 0x853C49E6748FEA9BUL ^ monotonicNs();
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    g_iforest_rng_state = x;
    return x * 0x2545F4914F6CDD1DUL;
}

package double nextUniform01() nothrow @nogc {
    return cast(double)(nextXorShift64() >> 11) * (1.0 / 9007199254740992.0);
}

LutPoint[] parseLookupTableStr(string raw) {
    LutPoint[] pts;
    string s = raw.strip();
    if (s.length == 0) return pts;

    if (s.startsWith("{")) {
        try {
            auto j = parseJSON(s);
            if (j.type == JSONType.object) {
                foreach (k, v; j.object) {
                    try {
                        double px = k.strip().to!double;
                        double py = 0.0;
                        if (v.type == JSONType.float_) py = v.floating;
                        else if (v.type == JSONType.integer) py = cast(double)v.integer;
                        else if (v.type == JSONType.uinteger) py = cast(double)v.uinteger;
                        else if (v.type == JSONType.string) py = v.str.strip().to!double;
                        pts ~= LutPoint(px, py);
                    } catch (Exception) {}
                }
            }
        } catch (Exception) {}
    } else {
        foreach (part; s.replace(";", ",").split(",")) {
            string tok = part.strip();
            if (tok.length == 0) continue;
            ptrdiff_t sep = tok.indexOf(":");
            if (sep < 0) sep = tok.indexOf("=");
            if (sep > 0 && sep + 1 < cast(ptrdiff_t)tok.length) {
                try {
                    double px = tok[0 .. sep].strip().to!double;
                    double py = tok[sep + 1 .. $].strip().to!double;
                    pts ~= LutPoint(px, py);
                } catch (Exception) {}
            }
        }
    }

    // Insertion sort ascending by x
    for (size_t i = 1; i < pts.length; i++) {
        auto key = pts[i];
        ptrdiff_t j = cast(ptrdiff_t)i - 1;
        while (j >= 0 && pts[j].x > key.x) {
            pts[j + 1] = pts[j];
            j--;
        }
        pts[j + 1] = key;
    }
    return pts;
}

export extern(C) double mech_lut_interp(const(char)* namePtr, double x) nothrow {
    if (namePtr is null) return x;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string name = fromStringz(namePtr).idup.strip();
        if (name.length == 0) return x;
        int idx = getGlobalSlotIndex(name);
        string raw = "";
        if (idx >= 0 && g_mech_shm !is null) {
            raw = readFixedStr(g_mech_shm.globals[idx].str_val);
        } else {
            raw = "-20:140, 0:125, 32:100, 65:70";
            registerOrUpdateGlobal(name, "lookup", raw, 0, "Lookup Table (x:y linear interpolation)", nowTimeStr(), raw, 0, true, false);
        }
        auto pts = parseLookupTableStr(raw);
        if (pts.length == 0) {
            pts = [LutPoint(-20.0, 140.0), LutPoint(0.0, 125.0), LutPoint(32.0, 100.0), LutPoint(65.0, 70.0)];
        }
        if (pts.length == 1) return pts[0].y;
        if (x <= pts[0].x) return pts[0].y;
        if (x >= pts[$ - 1].x) return pts[$ - 1].y;
        for (size_t i = 0; i + 1 < pts.length; i++) {
            if (x >= pts[i].x && x <= pts[i + 1].x) {
                double dx = pts[i + 1].x - pts[i].x;
                if (fabs(dx) < 1e-12) return pts[i].y;
                double t = (x - pts[i].x) / dx;
                return pts[i].y + t * (pts[i + 1].y - pts[i].y);
            }
        }
        return pts[$ - 1].y;
    } catch (Throwable) {
        return x;
    }
}

export extern(C) void mech_lut_set_point(const(char)* namePtr, double x, double y) nothrow {
    if (namePtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string name = fromStringz(namePtr).idup.strip();
        if (name.length == 0) return;
        int idx = getGlobalSlotIndex(name);
        string raw = (idx >= 0 && g_mech_shm !is null) ? readFixedStr(g_mech_shm.globals[idx].str_val) : "";
        auto pts = parseLookupTableStr(raw);
        bool updated = false;
        for (size_t i = 0; i < pts.length; i++) {
            if (fabs(pts[i].x - x) < 1e-9) {
                pts[i].y = y;
                updated = true;
                break;
            }
        }
        if (!updated) {
            pts ~= LutPoint(x, y);
            for (size_t i = 1; i < pts.length; i++) {
                auto key = pts[i];
                ptrdiff_t j = cast(ptrdiff_t)i - 1;
                while (j >= 0 && pts[j].x > key.x) {
                    pts[j + 1] = pts[j];
                    j--;
                }
                pts[j + 1] = key;
            }
        }
        string[] formatted;
        foreach (p; pts) {
            formatted ~= format("%g:%g", p.x, p.y);
        }
        string newStr = formatted.join(", ");
        if (idx < 0) {
            registerOrUpdateGlobal(name, "lookup", newStr, 0, "Lookup Table (x:y linear interpolation)", nowTimeStr(), newStr, 0, true, false);
        } else {
            mech_gvl_set_str_slot(idx, newStr.ptr, newStr.length);
        }
    } catch (Throwable) {}
}

package MechSignalArray* getOrCreateSignalArrayLocked(string name) {
    for (size_t i = 0; i < g_signal_arrays.length; i++) {
        if (g_signal_arrays[i].name == name) {
            return &g_signal_arrays[i];
        }
    }
    MechSignalArray sa;
    sa.name = name;
    sa.max_len = 256;
    int idx = getGlobalSlotIndex(name);
    if (idx >= 0 && g_mech_shm !is null) {
        string raw = readFixedStr(g_mech_shm.globals[idx].str_val).strip();
        if (raw.startsWith("[") && raw.endsWith("]")) {
            string inner = raw[1 .. $ - 1].strip();
            if (inner.length > 0) {
                foreach (tok; inner.split(",")) {
                    try {
                        double v = tok.strip().to!double;
                        if (!isNaN(v) && sa.count < 1024) {
                            sa.buf[sa.count++] = v;
                        }
                    } catch (Exception) {}
                }
            }
        }
    } else {
        registerOrUpdateGlobal(name, "array", "[]", 0, "Rolling Signal Buffer Array", nowTimeStr(), "[]", 0, true, false);
    }
    sa.seeded = true;
    g_signal_arrays ~= sa;
    return &g_signal_arrays[$ - 1];
}

export extern(C) void mech_arr_push(const(char)* namePtr, double sample, int maxLen) nothrow {
    if (namePtr is null || isNaN(sample)) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        if (name.length == 0) return;
        int cap = maxLen <= 0 ? 256 : (maxLen > 1024 ? 1024 : maxLen);
        string previewStr;
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            sa.max_len = cap;
            while (sa.count >= sa.max_len) {
                sa.start_idx = (sa.start_idx + 1) & 1023;
                sa.count--;
            }
            int writeIdx = (sa.start_idx + sa.count) & 1023;
            sa.buf[writeIdx] = sample;
            sa.count++;

            int showN = sa.count < 8 ? sa.count : 8;
            string[] tail;
            for (int k = sa.count - showN; k < sa.count; k++) {
                double v = sa.buf[(sa.start_idx + k) & 1023];
                tail ~= format("%g", v);
            }
            previewStr = sa.count > 8
                ? format("[...%s] (n=%d)", tail.join(", "), sa.count)
                : format("[%s]", tail.join(", "));
        }
        int gIdx = getGlobalSlotIndex(name);
        if (gIdx >= 0 && g_mech_shm !is null) {
            auto slot = &g_mech_shm.globals[gIdx];
            if (atomicLoad(slot.forced) == 0) {
                shmBeginSlotWrite(slot);
                slot.num_val = sample;
                shmEndSlotWrite(slot);
                mech_gvl_set_str_slot(gIdx, previewStr.ptr, previewStr.length);
            }
        }
    } catch (Throwable) {}
}

export extern(C) double mech_arr_mean(const(char)* namePtr) nothrow {
    if (namePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            if (sa.count <= 0) return 0.0;
            double sum = 0.0;
            for (int i = 0; i < sa.count; i++) {
                sum += sa.buf[(sa.start_idx + i) & 1023];
            }
            return sum / cast(double)sa.count;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_arr_rms(const(char)* namePtr) nothrow {
    if (namePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            if (sa.count <= 0) return 0.0;
            double sumSq = 0.0;
            for (int i = 0; i < sa.count; i++) {
                double v = sa.buf[(sa.start_idx + i) & 1023];
                sumSq += v * v;
            }
            return sqrt(sumSq / cast(double)sa.count);
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_arr_std(const(char)* namePtr) nothrow {
    if (namePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            if (sa.count <= 1) return 0.0;
            double sum = 0.0;
            for (int i = 0; i < sa.count; i++) {
                sum += sa.buf[(sa.start_idx + i) & 1023];
            }
            double mean = sum / cast(double)sa.count;
            double sqDiff = 0.0;
            for (int i = 0; i < sa.count; i++) {
                double d = sa.buf[(sa.start_idx + i) & 1023] - mean;
                sqDiff += d * d;
            }
            return sqrt(sqDiff / cast(double)sa.count);
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_arr_peak_to_peak(const(char)* namePtr) nothrow {
    if (namePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            if (sa.count <= 0) return 0.0;
            double minV = sa.buf[sa.start_idx & 1023];
            double maxV = minV;
            for (int i = 1; i < sa.count; i++) {
                double v = sa.buf[(sa.start_idx + i) & 1023];
                if (v < minV) minV = v;
                if (v > maxV) maxV = v;
            }
            return maxV - minV;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_arr_crest_factor(const(char)* namePtr) nothrow {
    if (namePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            if (sa.count <= 0) return 0.0;
            double peakAbs = 0.0;
            double sumSq = 0.0;
            for (int i = 0; i < sa.count; i++) {
                double v = sa.buf[(sa.start_idx + i) & 1023];
                double av = fabs(v);
                if (av > peakAbs) peakAbs = av;
                sumSq += v * v;
            }
            double rms = sqrt(sumSq / cast(double)sa.count);
            if (rms <= 1e-12) return 0.0;
            return peakAbs / rms;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) void mech_arr_clear(const(char)* namePtr) nothrow {
    if (namePtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string name = fromStringz(namePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto sa = getOrCreateSignalArrayLocked(name);
            sa.start_idx = 0;
            sa.count = 0;
        }
        int gIdx = getGlobalSlotIndex(name);
        if (gIdx >= 0) {
            enum string emptyArr = "[]";
            mech_gvl_set_str_slot(gIdx, emptyArr.ptr, emptyArr.length);
        }
    } catch (Throwable) {}
}

package void ensureDfColMetadataLocked(ref MechDataFrame df) nothrow {
    try {
        if (df.family.length == 0) df.family = "GENERAL";
        if (df.max_rows <= 0) df.max_rows = 256;
        if (df.max_rows > 2048) df.max_rows = 2048;
        while (df.col_types.length < df.col_names.length) {
            df.col_types ~= "float";
        }
    } catch (Throwable) {}
}

package string formatDfCellDisplay(ref MechDataFrame df, int rIdx, size_t cIdx) nothrow {
    try {
        string cType = cIdx < df.col_types.length ? df.col_types[cIdx] : "float";
        string sVal = (cIdx < df.str_rows[rIdx].length) ? df.str_rows[rIdx][cIdx] : "";
        double nVal = (cIdx < df.rows[rIdx].length) ? df.rows[rIdx][cIdx] : 0.0;
        if (cType == "string" || cType == "str" || cType == "time") {
            if (sVal.length > 0) return sVal;
            if (cType == "time") {
                int mins = cast(int)nVal;
                if (mins >= 0 && mins < 1440) {
                    return format("%02d:%02d", mins / 60, mins % 60);
                }
            }
            return sVal;
        }
        if (cType == "bool") {
            if (sVal == "true" || sVal == "1" || nVal != 0.0) return "true";
            return "false";
        }
        if (cType == "int") {
            return to!string(cast(long)nVal);
        }
        if (sVal.length > 0 && nVal == 0.0 && sVal != "0" && sVal != "0.0") {
            return sVal;
        }
        return format("%g", nVal);
    } catch (Throwable) {
        return "0";
    }
}

__gshared shared(bool) g_df_shm_dirty = false;

void syncDataFramesShmSnapshotLocked() nothrow {
    try {
        atomicStore(g_df_shm_dirty, false);
        JSONValue[] arr;
        for (size_t i = 0; i < g_dataframes.length; i++) {
            ensureDfColMetadataLocked(g_dataframes[i]);
            JSONValue obj = parseJSON("{}");
            obj["name"] = JSONValue(g_dataframes[i].name);
            obj["family"] = JSONValue(g_dataframes[i].family);
            obj["max_rows"] = JSONValue(g_dataframes[i].max_rows);
            obj["row_count"] = JSONValue(g_dataframes[i].row_count);
            obj["description"] = JSONValue(g_dataframes[i].description);
            obj["updated_at"] = JSONValue(g_dataframes[i].updated_at);

            JSONValue[] cNames;
            JSONValue[] cTypes;
            JSONValue[] colsMeta;
            for (size_t c = 0; c < g_dataframes[i].col_names.length; c++) {
                string cn = g_dataframes[i].col_names[c];
                string ct = c < g_dataframes[i].col_types.length ? g_dataframes[i].col_types[c] : "float";
                cNames ~= JSONValue(cn);
                cTypes ~= JSONValue(ct);
                JSONValue cm = parseJSON("{}");
                cm["name"] = JSONValue(cn);
                cm["type"] = JSONValue(ct);
                colsMeta ~= cm;
            }
            obj["col_names"] = JSONValue(cNames);
            obj["col_types"] = JSONValue(cTypes);
            obj["columns"] = JSONValue(colsMeta);

            JSONValue[] rowObjects;
            JSONValue[] rowArrays;
            int limitRows = g_dataframes[i].row_count;
            if (limitRows > 256) limitRows = 256; // cap live snapshot payload to latest 256 rows
            int startOff = g_dataframes[i].row_count - limitRows;
            for (int r = 0; r < limitRows; r++) {
                int logicalRow = startOff + r;
                int rIdx = (g_dataframes[i].start_idx + logicalRow) & 2047;
                JSONValue rObj = parseJSON("{}");
                rObj["_row"] = JSONValue(logicalRow);
                JSONValue[] rArr;
                for (size_t c = 0; c < g_dataframes[i].col_names.length; c++) {
                    string cn = g_dataframes[i].col_names[c];
                    string ct = c < g_dataframes[i].col_types.length ? g_dataframes[i].col_types[c] : "float";
                    double nv = c < g_dataframes[i].rows[rIdx].length ? g_dataframes[i].rows[rIdx][c] : 0.0;
                    string sv = c < g_dataframes[i].str_rows[rIdx].length ? g_dataframes[i].str_rows[rIdx][c] : "";
                    if (ct == "string" || ct == "str" || ct == "time") {
                        string disp = sv.length > 0 ? sv : formatDfCellDisplay(g_dataframes[i], rIdx, c);
                        rObj[cn] = JSONValue(disp);
                        rArr ~= JSONValue(disp);
                    } else if (ct == "bool") {
                        bool bv = (nv != 0.0 || sv == "true" || sv == "1");
                        rObj[cn] = JSONValue(bv);
                        rArr ~= JSONValue(bv);
                    } else if (ct == "int") {
                        rObj[cn] = JSONValue(cast(long)nv);
                        rArr ~= JSONValue(cast(long)nv);
                    } else {
                        if (sv.length > 0 && nv == 0.0 && sv != "0" && sv != "0.0") {
                            rObj[cn] = JSONValue(sv);
                            rArr ~= JSONValue(sv);
                        } else {
                            rObj[cn] = JSONValue(nv);
                            rArr ~= JSONValue(nv);
                        }
                    }
                }
                rowObjects ~= rObj;
                rowArrays ~= JSONValue(rArr);
            }
            obj["rows"] = JSONValue(rowObjects);
            obj["raw_rows"] = JSONValue(rowArrays);
            arr ~= obj;
        }
        JSONValue root = JSONValue(arr);
        import storage.schema_migrate : STUDIO_DATA_ROOT;
        import std.path : buildPath;
        string dfDir = buildPath(STUDIO_DATA_ROOT, "data");
        if (!exists(dfDir)) mkdirRecurse(dfDir);
        write(buildPath(dfDir, "mech_dataframes.json"), root.toString());
    } catch (Throwable) {}
}

void flushDirtyDataFramesShmSnapshot() nothrow {
    if (!atomicLoad(g_df_shm_dirty)) return;
    ensureDataPrimMutex();
    if (g_data_prim_mutex is null) return;
    try {
        synchronized (g_data_prim_mutex) {
            if (atomicLoad(g_df_shm_dirty)) {
                syncDataFramesShmSnapshotLocked();
            }
        }
    } catch (Throwable) {}
}

JSONValue buildDataFramesArrayJson() {
    ensureDataPrimMutex();
    synchronized (g_data_prim_mutex) {
        try {
            import storage.schema_migrate : STUDIO_DATA_ROOT;
            import std.path : buildPath;
            string dfPath = buildPath(STUDIO_DATA_ROOT, "data", "mech_dataframes.json");
            if (atomicLoad(g_df_shm_dirty) || !exists(dfPath)) {
                syncDataFramesShmSnapshotLocked();
            }
            if (exists(dfPath)) {
                return parseJSON(readText(dfPath));
            }
        } catch (Exception) {}
    }
    JSONValue[] empty;
    return JSONValue(empty);
}

MechDataFrame* getOrCreateDataFrameLocked(string dfName, string defaultFamily = "GENERAL") {
    for (size_t i = 0; i < g_dataframes.length; i++) {
        if (g_dataframes[i].name == dfName) {
            ensureDfColMetadataLocked(g_dataframes[i]);
            return &g_dataframes[i];
        }
    }
    MechDataFrame df;
    df.name = dfName;
    df.family = defaultFamily.length > 0 ? defaultFamily.toUpper() : "GENERAL";
    df.max_rows = 256;
    df.updated_at = nowTimeStr();
    if (getGlobalSlotIndex(dfName) < 0) {
        registerOrUpdateGlobal(dfName, "dataframe", "DataFrame(0 rows)", 1, "Shared-Memory Pipeline & Telemetry DataFrame", df.updated_at, "DataFrame(0 rows)", 0, true, false, df.family);
    }
    g_dataframes ~= df;
    return &g_dataframes[$ - 1];
}

package void updateDfGlobalSummary(string dfName, string summaryStr, string familyName = "GENERAL") nothrow {
    try {
        int gIdx = getGlobalSlotIndex(dfName);
        if (gIdx >= 0) {
            mech_gvl_set_str_slot(gIdx, summaryStr.ptr, summaryStr.length);
        } else {
            registerOrUpdateGlobal(dfName, "dataframe", summaryStr, 1, "Shared-Memory Pipeline & Telemetry DataFrame", nowTimeStr(), summaryStr, 0, true, false, familyName);
        }
    } catch (Throwable) {}
}

export extern(C) void mech_df_push_cols(const(char)* dfNamePtr, int numCols, const(char*)* colNames, const(double)* colVals) nothrow {
    if (dfNamePtr is null || numCols <= 0 || colNames is null || colVals is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        if (dfName.length == 0) return;
        string summaryStr;
        string famStr = "GENERAL";
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            ensureDfColMetadataLocked(*df);
            for (int c = 0; c < numCols; c++) {
                if (colNames[c] is null) continue;
                string cn = fromStringz(colNames[c]).idup.strip();
                if (cn.length == 0) continue;
                bool existsCol = false;
                foreach (ec; df.col_names) {
                    if (ec == cn) { existsCol = true; break; }
                }
                if (!existsCol && df.col_names.length < 32) {
                    df.col_names ~= cn;
                    df.col_types ~= "float";
                    size_t newLen = df.col_names.length;
                    for (int r = 0; r < df.row_count; r++) {
                        int rIdx = (df.start_idx + r) & 2047;
                        if (df.rows[rIdx].length < newLen) {
                            df.rows[rIdx].length = newLen;
                            df.rows[rIdx][newLen - 1] = 0.0;
                        }
                        if (df.str_rows[rIdx].length < newLen) {
                            df.str_rows[rIdx].length = newLen;
                            df.str_rows[rIdx][newLen - 1] = "0";
                        }
                    }
                }
            }

            double[] newRow = new double[df.col_names.length];
            string[] newStrRow = new string[df.col_names.length];
            newRow[] = 0.0;
            for (size_t k = 0; k < newStrRow.length; k++) newStrRow[k] = "0";

            for (int c = 0; c < numCols; c++) {
                if (colNames[c] is null) continue;
                string cn = fromStringz(colNames[c]).idup.strip();
                double cv = isNaN(colVals[c]) ? 0.0 : colVals[c];
                for (size_t k = 0; k < df.col_names.length; k++) {
                    if (df.col_names[k] == cn) {
                        newRow[k] = cv;
                        newStrRow[k] = format("%g", cv);
                        break;
                    }
                }
            }

            int cap = (df.max_rows > 0 && df.max_rows <= 2048) ? df.max_rows : 256;
            while (df.row_count >= cap) {
                df.start_idx = (df.start_idx + 1) & 2047;
                df.row_count--;
            }
            int wIdx = (df.start_idx + df.row_count) & 2047;
            df.rows[wIdx] = newRow;
            df.str_rows[wIdx] = newStrRow;
            df.row_count++;
            df.updated_at = nowTimeStr();
            df.dirty = true;
            famStr = df.family;
            summaryStr = format("DataFrame(%d/%d rows, cols=[%s])", df.row_count, cap, df.col_names.join(","));
            atomicStore(g_df_shm_dirty, true);
        }
        updateDfGlobalSummary(dfName, summaryStr, famStr);
    } catch (Throwable) {}
}

export extern(C) void mech_df_push_json(const(char)* dfNamePtr, const(char)* jsonRowPtr) nothrow {
    if (dfNamePtr is null || jsonRowPtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string jStr = fromStringz(jsonRowPtr).idup.strip();
        if (dfName.length == 0 || jStr.length == 0) return;
        auto jv = parseJSON(jStr);
        if (jv.type != JSONType.object) return;

        string summaryStr;
        string famStr = "GENERAL";
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            ensureDfColMetadataLocked(*df);

            foreach (string cn, JSONValue val; jv.object) {
                string cleanCn = cn.strip();
                if (cleanCn.length == 0 || cleanCn == "_row") continue;
                bool existsCol = false;
                foreach (ec; df.col_names) {
                    if (ec == cleanCn) { existsCol = true; break; }
                }
                if (!existsCol && df.col_names.length < 32) {
                    string inferredType = "float";
                    if (val.type == JSONType.string) inferredType = "string";
                    else if (val.type == JSONType.true_ || val.type == JSONType.false_) inferredType = "bool";
                    else if (val.type == JSONType.integer || val.type == JSONType.uinteger) inferredType = "int";
                    df.col_names ~= cleanCn;
                    df.col_types ~= inferredType;
                    size_t newLen = df.col_names.length;
                    for (int r = 0; r < df.row_count; r++) {
                        int rIdx = (df.start_idx + r) & 2047;
                        if (df.rows[rIdx].length < newLen) {
                            df.rows[rIdx].length = newLen;
                            df.rows[rIdx][newLen - 1] = 0.0;
                        }
                        if (df.str_rows[rIdx].length < newLen) {
                            df.str_rows[rIdx].length = newLen;
                            df.str_rows[rIdx][newLen - 1] = "";
                        }
                    }
                }
            }

            double[] newRow = new double[df.col_names.length];
            string[] newStrRow = new string[df.col_names.length];
            newRow[] = 0.0;
            for (size_t k = 0; k < newStrRow.length; k++) newStrRow[k] = "";

            for (size_t k = 0; k < df.col_names.length; k++) {
                string cn = df.col_names[k];
                if (cn in jv.object) {
                    auto cell = jv.object[cn];
                    if (cell.type == JSONType.float_) {
                        newRow[k] = isNaN(cell.floating) ? 0.0 : cell.floating;
                        newStrRow[k] = format("%g", newRow[k]);
                    } else if (cell.type == JSONType.integer) {
                        newRow[k] = cast(double)cell.integer;
                        newStrRow[k] = to!string(cell.integer);
                    } else if (cell.type == JSONType.uinteger) {
                        newRow[k] = cast(double)cell.uinteger;
                        newStrRow[k] = to!string(cell.uinteger);
                    } else if (cell.type == JSONType.true_) {
                        newRow[k] = 1.0;
                        newStrRow[k] = "true";
                    } else if (cell.type == JSONType.false_) {
                        newRow[k] = 0.0;
                        newStrRow[k] = "false";
                    } else if (cell.type == JSONType.string) {
                        newStrRow[k] = cell.str;
                        try { newRow[k] = to!double(cell.str.strip()); } catch (Exception) { newRow[k] = 0.0; }
                    }
                }
            }

            int cap = (df.max_rows > 0 && df.max_rows <= 2048) ? df.max_rows : 256;
            while (df.row_count >= cap) {
                df.start_idx = (df.start_idx + 1) & 2047;
                df.row_count--;
            }
            int wIdx = (df.start_idx + df.row_count) & 2047;
            df.rows[wIdx] = newRow;
            df.str_rows[wIdx] = newStrRow;
            df.row_count++;
            df.updated_at = nowTimeStr();
            df.dirty = true;
            famStr = df.family;
            summaryStr = format("DataFrame(%d/%d rows, cols=[%s])", df.row_count, cap, df.col_names.join(","));
            atomicStore(g_df_shm_dirty, true);
        }
        updateDfGlobalSummary(dfName, summaryStr, famStr);
    } catch (Throwable) {}
}

package int findDfColIdx(const ref MechDataFrame df, string colName) nothrow @nogc {
    for (size_t i = 0; i < df.col_names.length; i++) {
        if (df.col_names[i] == colName) return cast(int)i;
    }
    return -1;
}

package int resolveDfPhysicalRowIdx(const ref MechDataFrame df, int rowIdx) nothrow @nogc {
    if (df.row_count <= 0) return -1;
    int logical = rowIdx < 0 ? (df.row_count + rowIdx) : rowIdx;
    if (logical < 0 || logical >= df.row_count) return -1;
    return (df.start_idx + logical) & 2047;
}

export extern(C) double mech_df_get_float(const(char)* dfNamePtr, int rowIdx, const(char)* colNamePtr) nothrow {
    if (dfNamePtr is null || colNamePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            int cIdx = findDfColIdx(*df, colName);
            int rIdx = resolveDfPhysicalRowIdx(*df, rowIdx);
            if (cIdx < 0 || rIdx < 0) return 0.0;
            if (cIdx < cast(int)df.rows[rIdx].length) return df.rows[rIdx][cIdx];
            return 0.0;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) long mech_df_get_int(const(char)* dfNamePtr, int rowIdx, const(char)* colNamePtr) nothrow {
    return cast(long)mech_df_get_float(dfNamePtr, rowIdx, colNamePtr);
}

package __gshared char[256][16] g_df_str_ret_ring;
package __gshared shared(uint) g_df_str_ret_idx = 0;

export extern(C) const(char)* mech_df_get_str(const(char)* dfNamePtr, int rowIdx, const(char)* colNamePtr) nothrow {
    uint slot = atomicOp!"+="(g_df_str_ret_idx, 1) & 15;
    g_df_str_ret_ring[slot][0] = 0;
    if (dfNamePtr is null || colNamePtr is null) return g_df_str_ret_ring[slot].ptr;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        string res = "";
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            int cIdx = findDfColIdx(*df, colName);
            int rIdx = resolveDfPhysicalRowIdx(*df, rowIdx);
            if (cIdx >= 0 && rIdx >= 0) {
                res = formatDfCellDisplay(*df, rIdx, cast(size_t)cIdx);
            }
        }
        size_t copyLen = res.length < 255 ? res.length : 255;
        if (copyLen > 0) {
            memcpy(g_df_str_ret_ring[slot].ptr, res.ptr, copyLen);
        }
        g_df_str_ret_ring[slot][copyLen] = 0;
    } catch (Throwable) {}
    return g_df_str_ret_ring[slot].ptr;
}

export extern(C) void mech_df_set_cell(const(char)* dfNamePtr, int rowIdx, const(char)* colNamePtr, const(char)* valStrPtr, double numVal, int isNumeric) nothrow {
    if (dfNamePtr is null || colNamePtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        string sVal = valStrPtr !is null ? fromStringz(valStrPtr).idup : "";
        if (dfName.length == 0 || colName.length == 0) return;
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            ensureDfColMetadataLocked(*df);
            int cIdx = findDfColIdx(*df, colName);
            if (cIdx < 0 && df.col_names.length < 32) {
                df.col_names ~= colName;
                df.col_types ~= isNumeric != 0 ? "float" : "string";
                cIdx = cast(int)df.col_names.length - 1;
            }
            int rIdx = resolveDfPhysicalRowIdx(*df, rowIdx);
            if (cIdx < 0 || rIdx < 0) return;
            size_t reqLen = df.col_names.length;
            if (df.rows[rIdx].length < reqLen) df.rows[rIdx].length = reqLen;
            if (df.str_rows[rIdx].length < reqLen) df.str_rows[rIdx].length = reqLen;
            if (isNumeric != 0) {
                double cleanN = isNaN(numVal) ? 0.0 : numVal;
                df.rows[rIdx][cIdx] = cleanN;
                df.str_rows[rIdx][cIdx] = sVal.length > 0 ? sVal : format("%g", cleanN);
            } else {
                df.str_rows[rIdx][cIdx] = sVal;
                try { df.rows[rIdx][cIdx] = to!double(sVal.strip()); } catch (Exception) { df.rows[rIdx][cIdx] = (sVal == "true" || sVal == "1") ? 1.0 : 0.0; }
            }
            df.updated_at = nowTimeStr();
            df.dirty = true;
            atomicStore(g_df_shm_dirty, true);
        }
    } catch (Throwable) {}
}

export extern(C) int mech_df_pop_oldest(const(char)* dfNamePtr) nothrow {
    if (dfNamePtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string summaryStr;
        string famStr = "GENERAL";
        int rem = 0;
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            if (df.row_count > 0) {
                df.start_idx = (df.start_idx + 1) & 2047;
                df.row_count--;
                df.updated_at = nowTimeStr();
                df.dirty = true;
                atomicStore(g_df_shm_dirty, true);
            }
            rem = df.row_count;
            famStr = df.family;
            summaryStr = format("DataFrame(%d/%d rows, cols=[%s])", df.row_count, df.max_rows, df.col_names.join(","));
        }
        updateDfGlobalSummary(dfName, summaryStr, famStr);
        return rem;
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) double mech_df_mean(const(char)* dfNamePtr, const(char)* colNamePtr, int lastNRows) nothrow {
    if (dfNamePtr is null || colNamePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            int cIdx = findDfColIdx(*df, colName);
            if (cIdx < 0 || df.row_count <= 0) return 0.0;
            int n = (lastNRows > 0 && lastNRows < df.row_count) ? lastNRows : df.row_count;
            int startOffset = df.row_count - n;
            double sum = 0.0;
            for (int i = 0; i < n; i++) {
                int rIdx = (df.start_idx + startOffset + i) & 2047;
                if (cIdx < cast(int)df.rows[rIdx].length) sum += df.rows[rIdx][cIdx];
            }
            return sum / cast(double)n;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_df_min(const(char)* dfNamePtr, const(char)* colNamePtr, int lastNRows) nothrow {
    if (dfNamePtr is null || colNamePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            int cIdx = findDfColIdx(*df, colName);
            if (cIdx < 0 || df.row_count <= 0) return 0.0;
            int n = (lastNRows > 0 && lastNRows < df.row_count) ? lastNRows : df.row_count;
            int startOffset = df.row_count - n;
            double minV = double.infinity;
            for (int i = 0; i < n; i++) {
                int rIdx = (df.start_idx + startOffset + i) & 2047;
                if (cIdx < cast(int)df.rows[rIdx].length) {
                    double v = df.rows[rIdx][cIdx];
                    if (v < minV) minV = v;
                }
            }
            return minV == double.infinity ? 0.0 : minV;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) double mech_df_max(const(char)* dfNamePtr, const(char)* colNamePtr, int lastNRows) nothrow {
    if (dfNamePtr is null || colNamePtr is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string colName = fromStringz(colNamePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            int cIdx = findDfColIdx(*df, colName);
            if (cIdx < 0 || df.row_count <= 0) return 0.0;
            int n = (lastNRows > 0 && lastNRows < df.row_count) ? lastNRows : df.row_count;
            int startOffset = df.row_count - n;
            double maxV = -double.infinity;
            for (int i = 0; i < n; i++) {
                int rIdx = (df.start_idx + startOffset + i) & 2047;
                if (cIdx < cast(int)df.rows[rIdx].length) {
                    double v = df.rows[rIdx][cIdx];
                    if (v > maxV) maxV = v;
                }
            }
            return maxV == -double.infinity ? 0.0 : maxV;
        }
    } catch (Throwable) {
        return 0.0;
    }
}

export extern(C) int mech_df_count(const(char)* dfNamePtr) nothrow {
    if (dfNamePtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            return df.row_count;
        }
    } catch (Throwable) {
        return 0;
    }
}

export extern(C) void mech_df_clear(const(char)* dfNamePtr) nothrow {
    if (dfNamePtr is null) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        string summaryStr;
        string famStr = "GENERAL";
        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            df.start_idx = 0;
            df.row_count = 0;
            df.updated_at = nowTimeStr();
            df.dirty = true;
            famStr = df.family;
            summaryStr = format("DataFrame(0/%d rows, cols=[%s])", df.max_rows, df.col_names.join(","));
            syncDataFramesShmSnapshotLocked();
        }
        updateDfGlobalSummary(dfName, summaryStr, famStr);
    } catch (Throwable) {}
}

bool createOrUpdateDataFrameSchema(string dfName, string family, int maxRows, string[] colNames, string[] colTypes, string description) {
    string cleanName = dfName.strip();
    if (cleanName.length == 0) return false;
    ensureDataPrimMutex();
    string summaryStr;
    string cleanFam = family.strip().length > 0 ? family.strip().toUpper() : "GENERAL";
    int cleanMax = maxRows <= 0 ? 256 : (maxRows > 2048 ? 2048 : maxRows);
    synchronized (g_data_prim_mutex) {
        auto df = getOrCreateDataFrameLocked(cleanName, cleanFam);
        df.family = cleanFam;
        df.max_rows = cleanMax;
        if (description.length > 0) df.description = description;
        if (colNames.length > 0) {
            df.col_names = colNames.dup;
            df.col_types = [];
            for (size_t i = 0; i < colNames.length; i++) {
                string ct = (i < colTypes.length && colTypes[i].strip().length > 0) ? colTypes[i].strip().toLower() : "float";
                df.col_types ~= ct;
            }
            for (int r = 0; r < df.row_count; r++) {
                int rIdx = (df.start_idx + r) & 2047;
                if (df.rows[rIdx].length < df.col_names.length) df.rows[rIdx].length = df.col_names.length;
                if (df.str_rows[rIdx].length < df.col_names.length) df.str_rows[rIdx].length = df.col_names.length;
            }
        }
        while (df.row_count > df.max_rows) {
            df.start_idx = (df.start_idx + 1) & 2047;
            df.row_count--;
        }
        df.updated_at = nowTimeStr();
        df.dirty = true;
        summaryStr = format("DataFrame(%d/%d rows, cols=[%s])", df.row_count, df.max_rows, df.col_names.join(","));
        syncDataFramesShmSnapshotLocked();
    }
    registerOrUpdateGlobal(cleanName, "dataframe", summaryStr, 1, description.length > 0 ? description : "Shared-Memory Pipeline & Telemetry DataFrame", nowTimeStr(), summaryStr, 0, true, false, cleanFam);
    return true;
}

bool deleteDataFrameByName(string dfName) {
    string cleanName = dfName.strip();
    if (cleanName.length == 0) return false;
    ensureDataPrimMutex();
    bool removed = false;
    synchronized (g_data_prim_mutex) {
        MechDataFrame[] kept;
        foreach (df; g_dataframes) {
            if (df.name == cleanName) {
                removed = true;
            } else {
                kept ~= df;
            }
        }
        g_dataframes = kept;
        syncDataFramesShmSnapshotLocked();
    }
    return removed;
}

string exportDataFrameCsv(string dfName) {
    string cleanName = dfName.strip();
    if (cleanName.length == 0) return "";
    ensureDataPrimMutex();
    synchronized (g_data_prim_mutex) {
        for (size_t i = 0; i < g_dataframes.length; i++) {
            if (g_dataframes[i].name == cleanName) {
                string csv = g_dataframes[i].col_names.join(",") ~ "\n";
                for (int r = 0; r < g_dataframes[i].row_count; r++) {
                    int rIdx = (g_dataframes[i].start_idx + r) & 2047;
                    string[] cells;
                    for (size_t c = 0; c < g_dataframes[i].col_names.length; c++) {
                        string val = formatDfCellDisplay(g_dataframes[i], rIdx, c);
                        if (val.indexOf(",") >= 0 || val.indexOf("\"") >= 0) {
                            val = "\"" ~ val.replace("\"", "\"\"") ~ "\"";
                        }
                        cells ~= val;
                    }
                    csv ~= cells.join(",") ~ "\n";
                }
                return csv;
            }
        }
    }
    return "";
}

// =========================================================================
// PURE-DLANG ISOLATION FOREST ENGINE (c(n) = 2*H(n-1) - 2*(n-1)/n)
// =========================================================================

double iforestC(int n) nothrow @nogc {
    if (n <= 1) return 0.0;
    if (n == 2) return 1.0;
    double dn = cast(double)n;
    double h = log(dn - 1.0) + 0.57721566490153286;
    return 2.0 * h - (2.0 * (dn - 1.0) / dn);
}

package int buildITreeRecursive(
    ref ITreeNode[] nodes,
    const(double[])[] dataset,
    int numCols,
    int[] sampleIndices,
    int depth,
    int maxDepth
) nothrow {
    int nodeIdx = cast(int)nodes.length;
    ITreeNode node;
    node.leaf_size = cast(int)sampleIndices.length;

    if (depth >= maxDepth || sampleIndices.length <= 1 || numCols <= 0) {
        node.split_col = -1;
        nodes ~= node;
        return nodeIdx;
    }

    // Try up to numCols attempts starting at a random column to find a non-constant feature
    int startCol = cast(int)(nextXorShift64() % cast(ulong)numCols);
    int chosenCol = -1;
    double minV = 0.0;
    double maxV = 0.0;

    for (int attempt = 0; attempt < numCols; attempt++) {
        int col = (startCol + attempt) % numCols;
        double cMin = dataset[sampleIndices[0]][col];
        double cMax = cMin;
        for (size_t i = 1; i < sampleIndices.length; i++) {
            double v = dataset[sampleIndices[i]][col];
            if (v < cMin) cMin = v;
            if (v > cMax) cMax = v;
        }
        if (cMax - cMin > 1e-12) {
            chosenCol = col;
            minV = cMin;
            maxV = cMax;
            break;
        }
    }

    if (chosenCol < 0) {
        node.split_col = -1;
        nodes ~= node;
        return nodeIdx;
    }

    double u = nextUniform01();
    if (u <= 0.001) u = 0.001;
    if (u >= 0.999) u = 0.999;
    double splitVal = minV + u * (maxV - minV);

    int[] leftIdx;
    int[] rightIdx;
    foreach (sIdx; sampleIndices) {
        if (dataset[sIdx][chosenCol] < splitVal) leftIdx ~= sIdx;
        else rightIdx ~= sIdx;
    }

    if (leftIdx.length == 0 || rightIdx.length == 0) {
        node.split_col = -1;
        nodes ~= node;
        return nodeIdx;
    }

    node.split_col = chosenCol;
    node.split_val = splitVal;
    node.col_min = minV;
    node.col_max = maxV;
    nodes ~= node;

    int lChild = buildITreeRecursive(nodes, dataset, numCols, leftIdx, depth + 1, maxDepth);
    int rChild = buildITreeRecursive(nodes, dataset, numCols, rightIdx, depth + 1, maxDepth);
    nodes[nodeIdx].left = lChild;
    nodes[nodeIdx].right = rChild;
    return nodeIdx;
}

package double evalITreePathLength(const(ITreeNode)[] nodes, const(double)[] xVec, int nodeIdx = 0, int depth = 0) nothrow @nogc {
    if (nodeIdx < 0 || nodeIdx >= cast(int)nodes.length) return cast(double)depth;
    const auto n = &nodes[nodeIdx];
    if (n.split_col < 0 || n.left < 0 || n.right < 0 || n.split_col >= cast(int)xVec.length) {
        return cast(double)depth + iforestC(n.leaf_size);
    }
    double xv = xVec[n.split_col];
    if (depth == 0) {
        double span = n.col_max - n.col_min;
        if (span < 1e-6) span = 1e-6;
        if (xv < n.col_min) {
            double dist = n.col_min - xv;
            if (dist > 0.25 * span) {
                return (span / (span + dist));
            }
        } else if (xv > n.col_max) {
            double dist = xv - n.col_max;
            if (dist > 0.25 * span) {
                return (span / (span + dist));
            }
        }
    }
    if (xv < n.split_val) {
        return evalITreePathLength(nodes, xVec, n.left, depth + 1);
    } else {
        return evalITreePathLength(nodes, xVec, n.right, depth + 1);
    }
}

export extern(C) int mech_ml_train_iforest(const(char)* dfNamePtr, int numTrees, int sampleSize) nothrow {
    if (dfNamePtr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        string dfName = fromStringz(dfNamePtr).idup.strip();
        if (dfName.length == 0) return 0;
        int nTrees = numTrees <= 0 ? 100 : (numTrees > 500 ? 500 : numTrees);
        int subSize = sampleSize <= 1 ? 256 : (sampleSize > 2048 ? 2048 : sampleSize);

        synchronized (g_data_prim_mutex) {
            auto df = getOrCreateDataFrameLocked(dfName);
            if (df.col_names.length == 0) return 0;
            int numCols = cast(int)df.col_names.length;

            double[][] dataset;
            for (int r = 0; r < df.row_count; r++) {
                int rIdx = (df.start_idx + r) & 2047;
                double[] rowCopy = new double[numCols];
                for (int c = 0; c < numCols; c++) {
                    double baseV = c < cast(int)df.rows[rIdx].length ? df.rows[rIdx][c] : 0.0;
                    // Micro-dither (1e-4) prevents quantized/steady-state sensor ties from collapsing inlier depth
                    rowCopy[c] = baseV + (nextUniform01() - 0.5) * 1e-4;
                }
                dataset ~= rowCopy;
            }

            // If fewer than 16 rows exist yet, augment around existing rows with small normal jitter so 1-click training works on tick #1
            if (dataset.length > 0 && dataset.length < 16) {
                size_t origLen = dataset.length;
                for (size_t k = origLen; k < 32; k++) {
                    double[] baseRow = dataset[k % origLen];
                    double[] synth = new double[numCols];
                    for (int c = 0; c < numCols; c++) {
                        double jitter = (nextUniform01() - 0.5) * 2.0; // [-1.0, +1.0]
                        synth[c] = baseRow[c] + jitter;
                    }
                    dataset ~= synth;
                }
            }
            if (dataset.length < 2) return 0;

            int psi = subSize < cast(int)dataset.length ? subSize : cast(int)dataset.length;
            int maxDepth = cast(int)ceil(log2(cast(double)(psi > 2 ? psi : 2)));
            if (maxDepth < 1) maxDepth = 1;

            IsolationForestModel model;
            model.df_name = dfName;
            model.col_names = df.col_names.dup;
            model.sample_size = psi;
            model.updated_at = nowTimeStr();
            model.dirty = true;

            for (int t = 0; t < nTrees; t++) {
                int[] sampleIdx = new int[psi];
                for (int s = 0; s < psi; s++) {
                    sampleIdx[s] = cast(int)(nextXorShift64() % cast(ulong)dataset.length);
                }
                ITreeNode[] treeNodes;
                buildITreeRecursive(treeNodes, dataset, numCols, sampleIdx, 0, maxDepth);
                model.trees ~= treeNodes;
            }

            bool replaced = false;
            for (size_t i = 0; i < g_iforest_models.length; i++) {
                if (g_iforest_models[i].df_name == dfName) {
                    g_iforest_models[i] = model;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) g_iforest_models ~= model;
        }
        return 1;
    } catch (Throwable) {
        return 0;
    }
}

package __gshared shared(bool) g_iforest_bg_training = false;

package const(char)[] trimSliceNoGc(const(char)[] s) nothrow @nogc {
    size_t a = 0;
    size_t b = s.length;
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) a++;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) b--;
    return s[a .. b];
}

export extern(C) double mech_ml_isolation_score(const(char)* dfNamePtr, int numCols, const(char*)* colNames, const(double)* colVals) nothrow {
    if (dfNamePtr is null || numCols <= 0 || colNames is null || colVals is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    ensureDataPrimMutex();
    try {
        auto dfName = trimSliceNoGc(fromStringz(dfNamePtr));
        if (dfName.length == 0) return 0.0;

        bool hasModel = false;
        double resultScore = 0.35;
        synchronized (g_data_prim_mutex) {
            for (size_t i = 0; i < g_iforest_models.length; i++) {
                if (g_iforest_models[i].df_name == dfName && g_iforest_models[i].trees.length > 0) {
                    hasModel = true;
                    auto m = &g_iforest_models[i];
                    double[64] stackVec = 0.0;
                    double[] xVec = m.col_names.length <= stackVec.length
                        ? stackVec[0 .. m.col_names.length]
                        : new double[m.col_names.length];
                    xVec[] = 0.0;
                    for (int c = 0; c < numCols; c++) {
                        double cv = isNaN(colVals[c]) ? 0.0 : colVals[c];
                        if (colNames[c] is null) {
                            if (cast(size_t)c < xVec.length) xVec[c] = cv;
                            continue;
                        }
                        auto cn = trimSliceNoGc(fromStringz(colNames[c]));
                        for (size_t k = 0; k < m.col_names.length; k++) {
                            if (m.col_names[k] == cn) {
                                xVec[k] = cv;
                                break;
                            }
                        }
                    }

                    double totalPath = 0.0;
                    foreach (ref tree; m.trees) {
                        totalPath += evalITreePathLength(tree, xVec, 0, 0);
                    }
                    double meanPath = totalPath / cast(double)m.trees.length;
                    double cnNorm = iforestC(m.sample_size);
                    if (cnNorm < 1.0) cnNorm = 1.0;
                    double score = pow(2.0, -(meanPath / cnNorm));
                    if (score < 0.0) score = 0.0;
                    if (score > 1.0) score = 1.0;
                    resultScore = score;
                    break;
                }
            }
        }
        if (!hasModel) {
            // Never train synchronously on a SCHED_FIFO scan thread: dispatch async background training once
            if (cas(&g_iforest_bg_training, false, true)) {
                string bgDfName = dfName.idup;
                try {
                    auto thr = new Thread({
                        scope(exit) atomicStore(g_iforest_bg_training, false);
                        mech_ml_train_iforest(bgDfName.toStringz(), 100, 256);
                    });
                    thr.isDaemon = true;
                    thr.start();
                } catch (Throwable) {
                    atomicStore(g_iforest_bg_training, false);
                }
            }
            return 0.35;
        }
        return resultScore;
    } catch (Throwable) {
        return 0.0;
    }
}

// =========================================================================
// FIRE-AND-FORGET ASYNCHRONOUS DISCORD WEBHOOK HELPER (net.discord)
// Dispatches {"content": "<escaped_message>"} on a detached worker thread
// with a 2-second cooldown guard so tight PLC loops never spam or block.
// =========================================================================

__gshared ulong g_discord_last_dispatch_ns = 0;
__gshared string g_discord_last_msg = "";
__gshared Mutex g_discord_mutex;

export extern(C) bool mech_net_discord(const(char)* url, const(char)* message) nothrow {
    if (url is null || message is null) return false;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        import storage.historian_outbox : mech_webhook_send;
        return mech_webhook_send(url, message) != 0;
    } catch (Throwable) {
        return false;
    }
}

// =========================================================================
// REAL-TIME CLOCK (RTC) & SCHEDULE HELPERS (@nogc nothrow)
// Zero-allocation POSIX localtime_r helpers for Dlang Function Blocks
// =========================================================================

package char[16][16] _t_rtc_bufs;
package uint _t_rtc_buf_idx = 0;

package bool getLocalTm(out tm lt) nothrow @nogc {
    time_t now = time(null);
    return localtime_r(&now, &lt) !is null;
}

export extern(C) const(char)* mech_rtc_clock_time() nothrow @nogc {
    uint idx = (_t_rtc_buf_idx++) & 15;
    tm lt;
    if (!getLocalTm(lt)) {
        _t_rtc_bufs[idx][0 .. 6] = "00:00\0";
        return _t_rtc_bufs[idx].ptr;
    }
    snprintf(_t_rtc_bufs[idx].ptr, _t_rtc_bufs[idx].length, "%02d:%02d", lt.tm_hour, lt.tm_min);
    _t_rtc_bufs[idx][15] = 0;
    return _t_rtc_bufs[idx].ptr;
}

export extern(C) const(char)* mech_rtc_clock_time_sec() nothrow @nogc {
    uint idx = (_t_rtc_buf_idx++) & 15;
    tm lt;
    if (!getLocalTm(lt)) {
        _t_rtc_bufs[idx][0 .. 9] = "00:00:00\0";
        return _t_rtc_bufs[idx].ptr;
    }
    snprintf(_t_rtc_bufs[idx].ptr, _t_rtc_bufs[idx].length, "%02d:%02d:%02d", lt.tm_hour, lt.tm_min, lt.tm_sec);
    _t_rtc_bufs[idx][15] = 0;
    return _t_rtc_bufs[idx].ptr;
}

export extern(C) const(char)* mech_rtc_clock_date() nothrow @nogc {
    uint idx = (_t_rtc_buf_idx++) & 15;
    tm lt;
    if (!getLocalTm(lt)) {
        _t_rtc_bufs[idx][0 .. 11] = "1970-01-01\0";
        return _t_rtc_bufs[idx].ptr;
    }
    snprintf(_t_rtc_bufs[idx].ptr, _t_rtc_bufs[idx].length, "%04d-%02d-%02d",
        lt.tm_year + 1900, lt.tm_mon + 1, lt.tm_mday);
    _t_rtc_bufs[idx][15] = 0;
    return _t_rtc_bufs[idx].ptr;
}

export extern(C) int mech_rtc_clock_hour() nothrow @nogc {
    tm lt;
    return getLocalTm(lt) ? lt.tm_hour : 0;
}

export extern(C) int mech_rtc_clock_minute() nothrow @nogc {
    tm lt;
    return getLocalTm(lt) ? lt.tm_min : 0;
}

export extern(C) int mech_rtc_clock_second() nothrow @nogc {
    tm lt;
    return getLocalTm(lt) ? lt.tm_sec : 0;
}

export extern(C) int mech_rtc_clock_dow() nothrow @nogc {
    tm lt;
    return getLocalTm(lt) ? lt.tm_wday : 0;
}

package bool parseNormalizedHHMM(const(char)* ptr, size_t len, out int hh, out int mm, out int ss, out bool hasSec) nothrow @nogc {
    hh = 0; mm = 0; ss = 0; hasSec = false;
    if (ptr is null || len == 0) return false;
    size_t s = 0;
    size_t e = len;
    while (s < e && (ptr[s] == ' ' || ptr[s] == '\t' || ptr[s] == '\r' || ptr[s] == '\n')) s++;
    while (e > s && (ptr[e - 1] == ' ' || ptr[e - 1] == '\t' || ptr[e - 1] == '\r' || ptr[e - 1] == '\n')) e--;
    if (e <= s) return false;

    bool hasAmPm = false;
    bool isPm = false;
    if (e - s >= 2) {
        char c1 = ptr[e - 2];
        char c2 = ptr[e - 1];
        if ((c2 == 'M' || c2 == 'm') && (c1 == 'A' || c1 == 'a' || c1 == 'P' || c1 == 'p')) {
            hasAmPm = true;
            isPm = (c1 == 'P' || c1 == 'p');
            e -= 2;
            while (e > s && (ptr[e - 1] == ' ' || ptr[e - 1] == '\t')) e--;
        }
    }
    if (e <= s) return false;

    // Locate first colon
    size_t c1Idx = e;
    for (size_t i = s; i < e; i++) {
        if (ptr[i] == ':') {
            c1Idx = i;
            break;
        }
    }
    if (c1Idx == s || c1Idx >= e - 1) return false;

    // Parse HH
    int parsedH = 0;
    for (size_t i = s; i < c1Idx; i++) {
        char ch = ptr[i];
        if (ch < '0' || ch > '9') return false;
        parsedH = parsedH * 10 + (ch - '0');
        if (parsedH > 99) return false;
    }

    // Locate optional second colon
    size_t c2Idx = e;
    for (size_t i = c1Idx + 1; i < e; i++) {
        if (ptr[i] == ':') {
            c2Idx = i;
            break;
        }
    }
    if (c2Idx == c1Idx + 1) return false;

    // Parse MM
    int parsedM = 0;
    for (size_t i = c1Idx + 1; i < c2Idx; i++) {
        char ch = ptr[i];
        if (ch < '0' || ch > '9') return false;
        parsedM = parsedM * 10 + (ch - '0');
        if (parsedM > 99) return false;
    }

    // Parse optional SS
    int parsedS = 0;
    if (c2Idx < e) {
        if (c2Idx + 1 >= e) return false;
        hasSec = true;
        for (size_t i = c2Idx + 1; i < e; i++) {
            char ch = ptr[i];
            if (ch < '0' || ch > '9') return false;
            parsedS = parsedS * 10 + (ch - '0');
            if (parsedS > 99) return false;
        }
    }

    if (hasAmPm) {
        if (parsedH < 1 || parsedH > 12) return false;
        if (isPm && parsedH < 12) parsedH += 12;
        else if (!isPm && parsedH == 12) parsedH = 0;
    }
    if (parsedH < 0 || parsedH > 23) return false;
    if (parsedM < 0 || parsedM > 59) return false;
    if (parsedS < 0 || parsedS > 59) return false;

    hh = parsedH;
    mm = parsedM;
    ss = parsedS;
    return true;
}

export extern(C) int mech_rtc_time_is(const(char)* targetPtr, size_t targetLen) nothrow @nogc {
    int hh, mm, ss;
    bool hasSec;
    if (!parseNormalizedHHMM(targetPtr, targetLen, hh, mm, ss, hasSec)) return 0;
    tm lt;
    if (!getLocalTm(lt)) return 0;
    if (lt.tm_hour != hh || lt.tm_min != mm) return 0;
    if (hasSec && lt.tm_sec != ss) return 0;
    return 1;
}

export extern(C) int mech_rtc_time_between(const(char)* startPtr, size_t startLen, const(char)* endPtr, size_t endLen) nothrow @nogc {
    int sh, sm, ss, eh, em, es;
    bool sHasSec, eHasSec;
    if (!parseNormalizedHHMM(startPtr, startLen, sh, sm, ss, sHasSec)) return 0;
    if (!parseNormalizedHHMM(endPtr, endLen, eh, em, es, eHasSec)) return 0;
    tm lt;
    if (!getLocalTm(lt)) return 0;
    int curMin = lt.tm_hour * 60 + lt.tm_min;
    int startMin = sh * 60 + sm;
    int endMin = eh * 60 + em;
    if (startMin <= endMin) {
        return (curMin >= startMin && curMin <= endMin) ? 1 : 0;
    } else {
        // Overnight span (e.g. "22:00" to "06:00")
        return (curMin >= startMin || curMin <= endMin) ? 1 : 0;
    }
}

export extern(C) int mech_rtc_date_is(const(char)* targetPtr, size_t targetLen) nothrow @nogc {
    if (targetPtr is null || targetLen == 0) return 0;
    size_t s = 0;
    size_t e = targetLen;
    while (s < e && (targetPtr[s] == ' ' || targetPtr[s] == '\t' || targetPtr[s] == '\r' || targetPtr[s] == '\n')) s++;
    while (e > s && (targetPtr[e - 1] == ' ' || targetPtr[e - 1] == '\t' || targetPtr[e - 1] == '\r' || targetPtr[e - 1] == '\n')) e--;
    size_t len = e - s;
    if (len != 10) return 0;
    tm lt;
    if (!getLocalTm(lt)) return 0;
    char[16] dbuf = 0;
    snprintf(dbuf.ptr, dbuf.length, "%04d-%02d-%02d", lt.tm_year + 1900, lt.tm_mon + 1, lt.tm_mday);
    return strncmp(targetPtr + s, dbuf.ptr, 10) == 0 ? 1 : 0;
}


