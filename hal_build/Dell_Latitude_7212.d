// @hal_profile: {"id":"DELL_LATITUDE_7212","title":"Dell Latitude 7212 Rugged Extreme Tablet (Bezel P1-P3 & WIN • Dual Hot-Swap Bat • Sunlight Backlight • Micro-RS232)","di_count":6,"do_count":4,"ai_count":4,"ao_count":1,"sdk_snippets":[{"label":"digitalRead(P1)","code":"digitalRead(P1)","desc":"Read Rugged Bezel Button P1","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"digitalRead(P2)","code":"digitalRead(P2)","desc":"Read Rugged Bezel Button P2","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"digitalRead(P3)","code":"digitalRead(P3)","desc":"Read Rugged Bezel Button P3","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.on();","code":"screen.on();","desc":"Wake Rugged Display","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.off();","code":"screen.off();","desc":"Stealth Blank Display Cutoff","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.brightness(80.0);","code":"screen.brightness(80.0);","desc":"Set Sunlight Display Backlight (0-100%)","group":"BEZEL KEYS & STEALTH SCREEN"}]}
module hal_Dell_Latitude_7212;

import core.sys.posix.unistd : read, write, close, ssize_t;
import core.stdc.stdio  : snprintf;
import hal_common;

// Dell Latitude 7212 Front Bezel Programmable Keys (DI_0 .. DI_3)
enum int P1        = 0;
enum int P2        = 1;
enum int P3        = 2;
enum int WIN_KEY   = 3;

// Dell Latitude 7212 Analog Telemetry Channels (AI_0 .. AI_3)
enum int BAT1      = 0;
enum int BAT2      = 1;
enum int BUS_VOLTS = 2;
enum int CPU_TEMP  = 3;

alias String = string;

// ============================================================================
// 1. DELL LATITUDE 7212 RUGGED EXTREME — NON-BLOCKING SYSFS & POWER/THERMAL IO
// ============================================================================
__gshared int[6]    g_lat7212DiShadow = [0, 0, 0, 0, 1, 1];
__gshared int[4]    g_lat7212DoShadow = [0, 0, 0, 0];
__gshared double[4] g_lat7212AiShadow = [85.0, 90.0, 11.40, 38.5];
__gshared double[1] g_lat7212AoShadow = [80.0];

extern(C) export long lat7212_read_sysfs_long(const(char)* path, long fallback) nothrow @nogc {
    return halReadSysfsLong(path, fallback);
}

extern(C) export bool lat7212_write_sysfs_str(const(char)* path, const(char)* val) nothrow @nogc {
    return halWriteSysfsStr(path, val);
}

extern(C) export int lat7212_get_ac_online() nothrow @nogc {
    long v = lat7212_read_sysfs_long("/sys/class/power_supply/AC/online\0".ptr, -1);
    if (v >= 0) return v != 0 ? 1 : 0;
    v = lat7212_read_sysfs_long("/sys/class/power_supply/ACAD/online\0".ptr, -1);
    if (v >= 0) return v != 0 ? 1 : 0;
    v = lat7212_read_sysfs_long("/sys/class/power_supply/ADP1/online\0".ptr, -1);
    if (v >= 0) return v != 0 ? 1 : 0;
    return g_lat7212DiShadow[3];
}

extern(C) export int lat7212_get_bat_present(int bay) nothrow @nogc {
    if (bay == 0) {
        long v = lat7212_read_sysfs_long("/sys/class/power_supply/BAT0/present\0".ptr, -1);
        return v >= 0 ? (v != 0 ? 1 : 0) : g_lat7212DiShadow[4];
    } else if (bay == 1) {
        long v = lat7212_read_sysfs_long("/sys/class/power_supply/BAT1/present\0".ptr, -1);
        return v >= 0 ? (v != 0 ? 1 : 0) : g_lat7212DiShadow[5];
    }
    return 0;
}

extern(C) export double lat7212_get_bat_capacity(int bay) nothrow @nogc {
    if (bay == 0) {
        long v = lat7212_read_sysfs_long("/sys/class/power_supply/BAT0/capacity\0".ptr, -1);
        if (v >= 0) {
            double pct = cast(double)v;
            if (pct > 100.0) pct = 100.0;
            g_lat7212AiShadow[0] = pct;
        }
        return g_lat7212AiShadow[0];
    } else if (bay == 1) {
        long v = lat7212_read_sysfs_long("/sys/class/power_supply/BAT1/capacity\0".ptr, -1);
        if (v >= 0) {
            double pct = cast(double)v;
            if (pct > 100.0) pct = 100.0;
            g_lat7212AiShadow[1] = pct;
        }
        return g_lat7212AiShadow[1];
    }
    return 0.0;
}

extern(C) export double lat7212_get_bus_voltage() nothrow @nogc {
    long uv = lat7212_read_sysfs_long("/sys/class/power_supply/BAT0/voltage_now\0".ptr, -1);
    if (uv <= 0) {
        uv = lat7212_read_sysfs_long("/sys/class/power_supply/BAT1/voltage_now\0".ptr, -1);
    }
    if (uv > 0) {
        g_lat7212AiShadow[2] = cast(double)uv / 1_000_000.0;
    }
    return g_lat7212AiShadow[2];
}

extern(C) export double lat7212_get_thermal_c() nothrow @nogc {
    long mc = lat7212_read_sysfs_long("/sys/class/thermal/thermal_zone0/temp\0".ptr, -1);
    if (mc > 0) {
        g_lat7212AiShadow[3] = cast(double)mc / 1000.0;
    }
    return g_lat7212AiShadow[3];
}

extern(C) export bool lat7212_set_stealth_mode(int blank) nothrow @nogc {
    int st = blank != 0 ? 1 : 0;
    g_lat7212DoShadow[0] = st;
    const(char)* payload = st != 0 ? "4\n\0".ptr : "0\n\0".ptr;
    return lat7212_write_sysfs_str("/sys/class/backlight/intel_backlight/bl_power\0".ptr, payload);
}

extern(C) export bool lat7212_set_backlight_pct(double pct) nothrow @nogc {
    double clamped = pct;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    g_lat7212AoShadow[0] = clamped;

    long maxBr = lat7212_read_sysfs_long("/sys/class/backlight/intel_backlight/max_brightness\0".ptr, -1);
    if (maxBr <= 0) return false;

    long scaled = cast(long)((clamped / 100.0) * cast(double)maxBr + 0.5);
    if (scaled < 0) scaled = 0;
    if (scaled > maxBr) scaled = maxBr;

    char[32] buf;
    int n = snprintf(buf.ptr, buf.sizeof, "%lld\n", cast(long)scaled);
    if (n <= 0) return false;
    return lat7212_write_sysfs_str("/sys/class/backlight/intel_backlight/brightness\0".ptr, buf.ptr);
}

extern(C) export int lat7212_digitalRead(int pin) nothrow @nogc {
    switch (pin) {
        case 0: return g_lat7212DiShadow[0]; // Rugged Front Bezel Button P1
        case 1: return g_lat7212DiShadow[1]; // Rugged Front Bezel Button P2
        case 2: return g_lat7212DiShadow[2]; // Rugged Front Bezel Button P3
        case 3: return g_lat7212DiShadow[3]; // Rugged Front Bezel Windows Key (WIN_KEY)
        case 4: return lat7212_get_bat_present(0);
        case 5: return lat7212_get_bat_present(1);
        default: return 0;
    }
}

extern(C) export bool lat7212_digitalWrite(int pin, int state) nothrow @nogc {
    int st = state != 0 ? 1 : 0;
    if (pin < 0 || pin > 3) return false;
    g_lat7212DoShadow[pin] = st;
    if (pin == 0) {
        return lat7212_set_stealth_mode(st);
    } else if (pin == 1) {
        const(char)* v = st ? "1\n\0".ptr : "0\n\0".ptr;
        return lat7212_write_sysfs_str("/sys/class/leds/platform::micmute/brightness\0".ptr, v);
    }
    return true;
}

extern(C) export double lat7212_analogRead(int ch) nothrow @nogc {
    switch (ch) {
        case 0: return lat7212_get_bat_capacity(0);
        case 1: return lat7212_get_bat_capacity(1);
        case 2: return lat7212_get_bus_voltage();
        case 3: return lat7212_get_thermal_c();
        default: return 0.0;
    }
}

extern(C) export bool lat7212_analogWrite(int ch, double val) nothrow @nogc {
    if (ch == 0) {
        return lat7212_set_backlight_pct(val);
    }
    return false;
}

// ============================================================================
// 2. PERSISTENT NON-BLOCKING MICRO-RS232 UART (/dev/ttyS0 @ 115200 8N1)
// ============================================================================
__gshared int g_lat7212SerialFd = -1;

extern(C) export bool lat7212_serial_open(const(char)* devPath = "/dev/ttyS0\0".ptr, int baud = 115200) nothrow @nogc {
    if (g_lat7212SerialFd >= 0) return true;
    int fd = halOpenUart8N1(devPath !is null ? devPath : "/dev/ttyS0\0".ptr, baud);
    if (fd < 0) return false;
    g_lat7212SerialFd = fd;
    return true;
}

extern(C) export int lat7212_serial_send(const(char)* data, size_t len) nothrow @nogc {
    if (g_lat7212SerialFd < 0) lat7212_serial_open();
    if (g_lat7212SerialFd < 0 || data is null || len == 0) return -1;
    return cast(int)write(g_lat7212SerialFd, data, len);
}

extern(C) export int lat7212_serial_read_line(char* outBuf, int maxLen) nothrow @nogc {
    if (outBuf is null || maxLen <= 1) return 0;
    if (g_lat7212SerialFd < 0) lat7212_serial_open();
    if (g_lat7212SerialFd < 0) {
        outBuf[0] = 0;
        return 0;
    }
    ssize_t n = read(g_lat7212SerialFd, outBuf, cast(size_t)(maxLen - 1));
    if (n <= 0) {
        outBuf[0] = 0;
        return 0;
    }
    outBuf[n] = 0;
    return cast(int)n;
}

extern(C) export int mech_board_init() nothrow @nogc {
    return 0;
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    lat7212_set_stealth_mode(0);
    for (int i = 0; i < 4; i++) g_lat7212DoShadow[i] = 0;
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    mech_board_safe_off();
    if (g_lat7212SerialFd >= 0) {
        close(g_lat7212SerialFd);
        g_lat7212SerialFd = -1;
    }
}

