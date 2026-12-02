// @hal_profile: {"id":"PANASONIC_FZ_G1","title":"Panasonic Toughpad FZ-G1 MK5 (Bezel A1/A2 • Vol/Rot/Home • Battery/AC • Sunlight Backlight • USB Arduino)","di_count":7,"do_count":4,"ai_count":2,"ao_count":1,"sdk_snippets":[{"label":"digitalRead(0)","code":"digitalRead(0)","desc":"Read Front Bezel A1 Pad (DI_0)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"digitalRead(1)","code":"digitalRead(1)","desc":"Read Front Bezel A2 Pad (DI_1)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"analogRead(0)","code":"analogRead(0)","desc":"Read Battery Capacity % (AI_0)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"usb0.readLine()","code":"usb0.readLine()","desc":"Read Line from USB Arduino (/dev/ttyACM1)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"screen.brightness(80.0);","code":"screen.brightness(80.0);","desc":"Set Sunlight Display Backlight (0-100%)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"screen.on();","code":"screen.on();","desc":"Wake Toughpad Display","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"screen.off();","code":"screen.off();","desc":"Stealth Blank Display Cutoff","group":"TOUGHPAD BEZEL & TELEMETRY"}]}
module hal_Panasonic_Toughpad_FZG1;

// =============================================================================
// MECH STUDIO — PANASONIC TOUGHPAD FZ-G1 MK5 HARDWARE ABSTRACTION MODULE
// Target Appliance : Panasonic Toughpad FZ-G1 (FZG1-5 / MAT0019 / i8042)
// Digital Inputs   :
//   DI_0 (A1_PAD)      -> KEY_PROG1 (148) / KEY_F13 (183) / KEY_F1 (59) / KEY_MACRO1 (656)
//   DI_1 (A2_PAD)      -> KEY_PROG2 (149) / KEY_F14 (184) / KEY_F2 (60) / KEY_MACRO2 (657)
//   DI_2 (VOL_UP)      -> KEY_VOLUMEUP (115)
//   DI_3 (VOL_DOWN)    -> KEY_VOLUMEDOWN (114)
//   DI_4 (ROTATE_LOCK) -> KEY_ROTATE_LOCK_TOGGLE (241) / KEY_F15 (185) / KEY_DIRECTION (153) / KEY_MACRO3 (658)
//   DI_5 (HOME_BTN)    -> KEY_LEFTMETA (125) / KEY_HOMEPAGE (172)
//   DI_6 (AC_ONLINE)   -> /sys/class/power_supply/AC/online (or ACAD / ADP1)
// Digital Outputs  :
//   DO_0 -> Stealth Mode Blank / Backlight Cutoff (/sys/class/backlight/intel_backlight/bl_power)
//   DO_1 -> Toughpad Eco / Status Control
//   DO_2 -> Fleet Peer Trigger 0
//   DO_3 -> Fleet Peer Trigger 1
// Analog Inputs    :
//   AI_0 (BATTERY_PCT) -> /sys/class/power_supply/BAT1/capacity (fallback BAT0/capacity, 0.0-100.0%)
//   AI_1 (CPU_TEMP_C)  -> /sys/class/thermal/thermal_zone0/temp / 1000.0 (°C)
// Analog Outputs   :
//   AO_0 (BACKLIGHT_PCT) -> /sys/class/backlight/intel_backlight/brightness (0.0-100.0% scaled by max_brightness)
// =============================================================================

import core.stdc.stdio : snprintf;
import core.stdc.string : strstr;
import core.stdc.errno : errno, ENODEV, EBADF, EIO;
import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.sys.posix.fcntl : open, O_RDONLY, O_NONBLOCK;
import core.sys.posix.unistd : read, close, ssize_t;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.time : clock_gettime, nanosleep, CLOCK_MONOTONIC, timespec;
import core.sys.posix.pthread : pthread_t, pthread_create, pthread_join;
import hal_common;

private enum ulong EVIOCGKEY_96 = 0x80604518UL; // _IOC(_IOC_READ, 'E', 0x18, 96) -> keycodes 0..767
private enum ushort EV_KEY_TYPE = 1;
private enum ulong KEY_LATCH_HOLD_NS = 150_000_000UL; // 150 ms minimum hold latch for ACPI pulse keys

struct Fzg1InputEvent {
    long tv_sec;
    long tv_usec;
    ushort type;
    ushort code;
    int value;
}

private __gshared bool          g_fzg1_evdev_init = false;
private __gshared shared(int)[16] g_fzg1_evdev_fds = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1];
private __gshared shared(int)   g_fzg1_evdev_rescan_req = 0;
private __gshared ubyte[768]    g_fzg1_key_held = 0;
private __gshared ulong[6]      g_fzg1_di_latch_ns = 0;
private __gshared ubyte[7]      g_fzg1_di_shadow = [0, 0, 0, 0, 0, 0, 1];
private __gshared ubyte[4]      g_fzg1_do_shadow = [0, 0, 0, 0];
private __gshared double[2]     g_fzg1_ai_shadow = [98.0, 40.0];
private __gshared double        g_fzg1_ao_backlight = 80.0;

// 0.5 Hz background SMBus/ACPI cache so mech_board_scan() never blocks on sysfs opens
private __gshared shared(int)   g_fzg1_cached_ac      = 1;
private __gshared shared(long)  g_fzg1_cached_bat_x10 = 980;   // 98.0% * 10
private __gshared shared(long)  g_fzg1_cached_temp_mc = 40000; // 40.0°C * 1000
private __gshared shared(int)   g_fzg1_bg_running     = 0;
private __gshared shared(int)   g_fzg1_bg_stop        = 0;
private __gshared pthread_t     g_fzg1_bg_tid;

private ulong fzg1MonotonicNs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
    }
    return 0;
}

private void fzg1SetCloexec(int fd) nothrow @nogc {
    halSetCloexec(fd);
}

private long fzg1ReadSysfsLong(const(char)* path, long fallback) nothrow @nogc {
    return halReadSysfsLong(path, fallback);
}

private bool fzg1WriteSysfsStr(const(char)* path, const(char)* val) nothrow @nogc {
    return halWriteSysfsStr(path, val);
}

private bool fzg1ShouldOpenEventNode(int idx) nothrow @nogc {
    char[96] namePath = 0;
    snprintf(namePath.ptr, namePath.length, "/sys/class/input/event%d/device/name", idx);
    int fd = open(namePath.ptr, O_RDONLY | O_NONBLOCK | O_CLOEXEC_LINUX);
    if (fd < 0) return true;
    char[128] buf = 0;
    ssize_t n = read(fd, buf.ptr, buf.length - 1);
    close(fd);
    if (n <= 0) return true;
    buf[cast(size_t)n] = 0;
    // Skip high-rate touch/pen/audio-jack nodes so we only poll button/hotkey/keyboard nodes
    if (strstr(buf.ptr, "eGalax") !is null) return false;
    if (strstr(buf.ptr, "Touch") !is null) return false;
    if (strstr(buf.ptr, "Wacom") !is null) return false;
    if (strstr(buf.ptr, "HDA Intel") !is null) return false;
    if (strstr(buf.ptr, "PC Speaker") !is null) return false;
    return true;
}

private void fzg1OpenMissingEvdevNodes() nothrow @nogc {
    for (int i = 0; i < 16; i++) {
        if (atomicLoad!(MemoryOrder.acq)(g_fzg1_evdev_fds[i]) >= 0) continue;
        if (!fzg1ShouldOpenEventNode(i)) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], -1);
            continue;
        }
        char[48] devPath = 0;
        snprintf(devPath.ptr, devPath.length, "/dev/input/event%d", i);
        int fd = open(devPath.ptr, O_RDONLY | O_NONBLOCK | O_CLOEXEC_LINUX);
        if (fd >= 0) {
            fzg1SetCloexec(fd);
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], fd);
        } else {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], -1);
        }
    }
}

private void fzg1EnsureEvdevOpen() nothrow @nogc {
    if (g_fzg1_evdev_init) return;
    g_fzg1_evdev_init = true;
    fzg1OpenMissingEvdevNodes();
}

private void fzg1PollSysfsTelemetryOnce() nothrow @nogc {
    long ac = fzg1ReadSysfsLong("/sys/class/power_supply/AC/online\0".ptr, -1);
    if (ac < 0) ac = fzg1ReadSysfsLong("/sys/class/power_supply/ACAD/online\0".ptr, -1);
    if (ac < 0) ac = fzg1ReadSysfsLong("/sys/class/power_supply/ADP1/online\0".ptr, -1);
    if (ac >= 0) {
        int st = ac != 0 ? 1 : 0;
        atomicStore!(MemoryOrder.rel)(g_fzg1_cached_ac, st);
        g_fzg1_di_shadow[6] = cast(ubyte)st;
    }

    long cap = fzg1ReadSysfsLong("/sys/class/power_supply/BAT1/capacity\0".ptr, -1);
    if (cap < 0) cap = fzg1ReadSysfsLong("/sys/class/power_supply/BAT0/capacity\0".ptr, -1);
    if (cap >= 0) {
        if (cap < 0) cap = 0;
        if (cap > 100) cap = 100;
        atomicStore!(MemoryOrder.rel)(g_fzg1_cached_bat_x10, cap * 10L);
        g_fzg1_ai_shadow[0] = cast(double)cap;
    }

    long mc = fzg1ReadSysfsLong("/sys/class/thermal/thermal_zone0/temp\0".ptr, -1);
    if (mc > 0) {
        atomicStore!(MemoryOrder.rel)(g_fzg1_cached_temp_mc, mc);
        g_fzg1_ai_shadow[1] = cast(double)mc / 1000.0;
    }
}

private extern(C) void* fzg1BgPollThreadEntry(void* arg) nothrow @nogc {
    while (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_stop) == 0) {
        fzg1PollSysfsTelemetryOnce();
        if (atomicLoad!(MemoryOrder.acq)(g_fzg1_evdev_rescan_req) != 0) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_rescan_req, 0);
            fzg1OpenMissingEvdevNodes();
        }
        // Sleep 2.0 seconds (0.5 Hz) in 50 ms slices so mech_board_deinit() joins promptly
        for (int sl = 0; sl < 40; sl++) {
            if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_stop) != 0) break;
            if (atomicLoad!(MemoryOrder.acq)(g_fzg1_evdev_rescan_req) != 0) break;
            timespec req;
            req.tv_sec = 0;
            req.tv_nsec = 50_000_000L;
            nanosleep(&req, null);
        }
    }
    return null;
}

private int fzg1CodeToDiChannel(ushort code) nothrow @nogc {
    // DI_0 (A1_PAD): KEY_PROG1 (148), KEY_F13 (183), KEY_F1 (59), KEY_MACRO1 (656)
    if (code == 148 || code == 183 || code == 59 || code == 656) return 0;
    // DI_1 (A2_PAD): KEY_PROG2 (149), KEY_F14 (184), KEY_F2 (60), KEY_MACRO2 (657)
    if (code == 149 || code == 184 || code == 60 || code == 657) return 1;
    // DI_2 (VOL_UP): KEY_VOLUMEUP (115)
    if (code == 115) return 2;
    // DI_3 (VOL_DOWN): KEY_VOLUMEDOWN (114)
    if (code == 114) return 3;
    // DI_4 (ROTATE_LOCK): KEY_ROTATE_LOCK_TOGGLE (241), KEY_F15 (185), KEY_DIRECTION (153), KEY_MACRO3 (658)
    if (code == 241 || code == 185 || code == 153 || code == 658) return 4;
    // DI_5 (HOME_BTN): KEY_LEFTMETA (125), KEY_HOMEPAGE (172)
    if (code == 125 || code == 172) return 5;
    return -1;
}

private bool fzg1BitSet(const(ubyte)* bits, uint keyCode) nothrow @nogc {
    if (bits is null || keyCode >= 768) return false;
    return ((bits[keyCode >> 3] >> (keyCode & 7)) & 1) != 0;
}

private void fzg1PollEvdevButtons() nothrow @nogc {
    if (!g_fzg1_evdev_init) {
        if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) != 0) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_rescan_req, 1);
            g_fzg1_evdev_init = true;
        } else {
            fzg1EnsureEvdevOpen();
        }
    }
    ulong nowNs = fzg1MonotonicNs();
    ubyte[96] ioctlAccum = 0;

    for (int i = 0; i < 16; i++) {
        int fd = atomicLoad!(MemoryOrder.acq)(g_fzg1_evdev_fds[i]);
        if (fd < 0) continue;

        bool disconnected = false;
        // 1. Drain queued input_event structs for instant edge & key-state tracking
        for (int evIter = 0; evIter < 64; evIter++) {
            Fzg1InputEvent ev;
            ssize_t n = read(fd, &ev, Fzg1InputEvent.sizeof);
            if (n < 0) {
                int err = errno;
                if (err == ENODEV || err == EBADF || err == EIO) {
                    disconnected = true;
                }
                break;
            }
            if (n < cast(ssize_t)Fzg1InputEvent.sizeof) break;
            if (ev.type == EV_KEY_TYPE && ev.code < 768) {
                if (ev.value == 1 || ev.value == 2) {
                    g_fzg1_key_held[ev.code] = 1;
                    int ch = fzg1CodeToDiChannel(ev.code);
                    if (ch >= 0 && ch < 6) {
                        g_fzg1_di_latch_ns[ch] = nowNs + KEY_LATCH_HOLD_NS;
                    }
                } else if (ev.value == 0) {
                    g_fzg1_key_held[ev.code] = 0;
                }
            }
        }

        if (disconnected) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], -1);
            close(fd);
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_rescan_req, 1);
            continue;
        }

        // 2. Query live kernel key bitmap via EVIOCGKEY (works even when screen is locked/blanked)
        ubyte[96] kbits = 0;
        if (ioctl(fd, EVIOCGKEY_96, kbits.ptr) >= 0) {
            for (size_t b = 0; b < 96; b++) {
                ioctlAccum[b] |= kbits[b];
            }
        } else if (errno == ENODEV || errno == EBADF) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], -1);
            close(fd);
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_rescan_req, 1);
        }
    }

    // Evaluate DI_0 .. DI_5 from (EVIOCGKEY || event held || 150ms pulse latch)
    static immutable ushort[4] di0Codes = [148, 183, 59, 656];
    static immutable ushort[4] di1Codes = [149, 184, 60, 657];
    static immutable ushort[1] di2Codes = [115];
    static immutable ushort[1] di3Codes = [114];
    static immutable ushort[4] di4Codes = [241, 185, 153, 658];
    static immutable ushort[2] di5Codes = [125, 172];

    bool d0 = (nowNs < g_fzg1_di_latch_ns[0]);
    foreach (c; di0Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d0 = true;
    g_fzg1_di_shadow[0] = d0 ? 1 : 0;

    bool d1 = (nowNs < g_fzg1_di_latch_ns[1]);
    foreach (c; di1Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d1 = true;
    g_fzg1_di_shadow[1] = d1 ? 1 : 0;

    bool d2 = (nowNs < g_fzg1_di_latch_ns[2]);
    foreach (c; di2Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d2 = true;
    g_fzg1_di_shadow[2] = d2 ? 1 : 0;

    bool d3 = (nowNs < g_fzg1_di_latch_ns[3]);
    foreach (c; di3Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d3 = true;
    g_fzg1_di_shadow[3] = d3 ? 1 : 0;

    bool d4 = (nowNs < g_fzg1_di_latch_ns[4]);
    foreach (c; di4Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d4 = true;
    g_fzg1_di_shadow[4] = d4 ? 1 : 0;

    bool d5 = (nowNs < g_fzg1_di_latch_ns[5]);
    foreach (c; di5Codes) if (fzg1BitSet(ioctlAccum.ptr, c) || g_fzg1_key_held[c] != 0) d5 = true;
    g_fzg1_di_shadow[5] = d5 ? 1 : 0;
}

extern(C) export int fzg1_get_ac_online() nothrow @nogc {
    if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) != 0) {
        return atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_ac);
    }
    fzg1PollSysfsTelemetryOnce();
    return atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_ac);
}

extern(C) export double fzg1_get_battery_pct() nothrow @nogc {
    if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) != 0) {
        return cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_bat_x10) / 10.0;
    }
    fzg1PollSysfsTelemetryOnce();
    return cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_bat_x10) / 10.0;
}

extern(C) export double fzg1_get_cpu_temp_c() nothrow @nogc {
    if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) != 0) {
        return cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_temp_mc) / 1000.0;
    }
    fzg1PollSysfsTelemetryOnce();
    return cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_temp_mc) / 1000.0;
}

extern(C) export int fzg1_set_backlight_pct(double pct) nothrow @nogc {
    double clamped = pct;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    g_fzg1_ao_backlight = clamped;

    long maxBr = fzg1ReadSysfsLong("/sys/class/backlight/intel_backlight/max_brightness\0".ptr, -1);
    if (maxBr > 0) {
        long target = cast(long)((clamped / 100.0) * cast(double)maxBr + 0.5);
        if (target < 0) target = 0;
        if (target > maxBr) target = maxBr;
        char[32] buf = 0;
        int n = snprintf(buf.ptr, buf.length, "%ld\n", target);
        if (n > 0) {
            fzg1WriteSysfsStr("/sys/class/backlight/intel_backlight/brightness\0".ptr, buf.ptr);
        }
    }
    return 1;
}

extern(C) export int fzg1_set_stealth_mode(int state) nothrow @nogc {
    int st = state != 0 ? 1 : 0;
    g_fzg1_do_shadow[0] = cast(ubyte)st;
    const(char)* payload = st ? "4\n\0".ptr : "0\n\0".ptr;
    fzg1WriteSysfsStr("/sys/class/backlight/intel_backlight/bl_power\0".ptr, payload);
    return st;
}

extern(C) export int fzg1_digitalRead(int channel) nothrow @nogc {
    if (channel < 0 || channel >= 7) return 0;
    if (channel <= 5) {
        fzg1PollEvdevButtons();
        return g_fzg1_di_shadow[channel];
    }
    return fzg1_get_ac_online();
}

extern(C) export int fzg1_digitalWrite(int channel, int state) nothrow @nogc {
    if (channel < 0 || channel >= 4) return -1;
    int st = state != 0 ? 1 : 0;
    g_fzg1_do_shadow[channel] = cast(ubyte)st;
    if (channel == 0) {
        fzg1_set_stealth_mode(st);
    } else if (channel == 1) {
        fzg1WriteSysfsStr("/sys/devices/LNXSYSTM:00/LNXSYBUS:00/MAT0019:00/eco_mode\0".ptr, st ? "1\n\0".ptr : "0\n\0".ptr);
    }
    return st;
}

extern(C) export double fzg1_analogRead(int channel) nothrow @nogc {
    if (channel == 0) return fzg1_get_battery_pct();
    if (channel == 1) return fzg1_get_cpu_temp_c();
    return 0.0;
}

extern(C) export int fzg1_analogWrite(int channel, double val) nothrow @nogc {
    if (channel == 0) return fzg1_set_backlight_pct(val);
    return -1;
}

// =============================================================================
// STANDARD MECH STUDIO PLUGGABLE HAL CARTRIDGE ABI HOOKS
// =============================================================================

extern(C) export int mech_board_init() nothrow @nogc {
    fzg1EnsureEvdevOpen();
    fzg1PollSysfsTelemetryOnce();
    if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) == 0) {
        atomicStore!(MemoryOrder.rel)(g_fzg1_bg_stop, 0);
        if (pthread_create(&g_fzg1_bg_tid, null, &fzg1BgPollThreadEntry, null) == 0) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_bg_running, 1);
        }
    }
    return 0;
}

extern(C) export void mech_board_scan(
    ubyte* di_state,
    const(ubyte)* do_state,
    double* ai_val,
    const(double)* ao_val
) nothrow @nogc {
    fzg1PollEvdevButtons();
    if (di_state !is null) {
        for (int i = 0; i < 6; i++) {
            di_state[i] = g_fzg1_di_shadow[i];
        }
        di_state[6] = cast(ubyte)(atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_ac) != 0 ? 1 : 0);
    }
    if (do_state !is null) {
        for (int i = 0; i < 4; i++) {
            if (do_state[i] != g_fzg1_do_shadow[i]) {
                fzg1_digitalWrite(i, do_state[i]);
            }
        }
    }
    if (ai_val !is null) {
        ai_val[0] = cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_bat_x10) / 10.0;
        ai_val[1] = cast(double)atomicLoad!(MemoryOrder.acq)(g_fzg1_cached_temp_mc) / 1000.0;
    }
    if (ao_val !is null) {
        double desiredBl = ao_val[0];
        if (desiredBl >= 0.0 && desiredBl <= 100.0 && desiredBl != g_fzg1_ao_backlight) {
            fzg1_set_backlight_pct(desiredBl);
        }
    }
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    fzg1_set_stealth_mode(0);
    for (int i = 0; i < 4; i++) g_fzg1_do_shadow[i] = 0;
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    if (atomicLoad!(MemoryOrder.acq)(g_fzg1_bg_running) != 0) {
        atomicStore!(MemoryOrder.rel)(g_fzg1_bg_stop, 1);
        pthread_join(g_fzg1_bg_tid, null);
        atomicStore!(MemoryOrder.rel)(g_fzg1_bg_running, 0);
    }
    for (int i = 0; i < 16; i++) {
        int fd = atomicLoad!(MemoryOrder.acq)(g_fzg1_evdev_fds[i]);
        if (fd >= 0) {
            atomicStore!(MemoryOrder.rel)(g_fzg1_evdev_fds[i], -1);
            close(fd);
        }
    }
    g_fzg1_evdev_init = false;
}
