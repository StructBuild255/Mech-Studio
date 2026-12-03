module hal.hal_can_i2c;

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
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR, ENODEV, EBADF, EIO, ENXIO;
import core.thread : Thread;
import core.time : msecs;
import core.sync.mutex : Mutex;
import core.atomic : atomicOp, atomicExchange, atomicLoad, atomicStore, atomicFence, cas, MemoryOrder;
import core.stdc.stdlib : getenv;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, fstat;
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
import hal.sdk_data_ml;

// =========================================================================
// PHASE 1: BARE-METAL AD5593R SILICON BACKPLANE STATE MACHINE
// (Dell Edge Gateway 3001 — /dev/i2c-2 @ 0x10)
// =========================================================================

enum uint I2C_SLAVE = 0x0703;

enum ubyte REG_NOP          = 0x00;
enum ubyte REG_ADC_SEQ      = 0x02;
enum ubyte REG_GEN_CTRL     = 0x03;
enum ubyte REG_ADC_CONFIG   = 0x04;
enum ubyte REG_DAC_CONFIG   = 0x05;
enum ubyte REG_PULLDOWN     = 0x06;
enum ubyte REG_LDAC_MODE    = 0x07;
enum ubyte REG_GPIO_OUT_EN  = 0x08;
enum ubyte REG_GPIO_SET     = 0x09;
enum ubyte REG_GPIO_IN      = 0x0A;
enum ubyte REG_PD_REF_CTRL  = 0x0B;
enum ubyte REG_OPEN_DRAIN   = 0x0C;
enum ubyte REG_THREE_STATE  = 0x0D;
enum ubyte REG_SW_RESET     = 0x0F;

struct Ad5593rBackplane {
    string i2c_bus = "/dev/i2c-2";
    ubyte slave_addr = 0x10;
    int fd = -1;
    bool hw_online = false;
    bool gain_2x = true;                // true = 2xVREF (0.000V - 5.000V), false = 1xVREF (0.000V - 2.500V)
    ushort reg_pd_ref_ctrl = 0x0200;    // CRITICAL FIX: Bit 9 (EN_REF) = 1 -> Internal 2.50V VREF Enabled!
    ushort reg_gen_ctrl = 0x0130;       // CRITICAL FIX: Bit 8 (ADC_BUF_EN) | Bit 5 (ADC 2xVREF) | Bit 4 (DAC 2xVREF)
    ushort shadowAdc = 0x0003;          // IO_0, IO_1 AnalogIn
    ushort shadowDac = 0x000C;          // IO_2, IO_3 AnalogOut
    ushort shadowPullDown = 0x0000;     // REG_PULLDOWN (0x06)
    ushort shadowOutEn = 0x0030;        // IO_4, IO_5 DigitalOut
    ushort shadowOutState = 0x0000;     // REG_GPIO_SET (0x09)
    ushort shadowGpioIn = 0x00C0;       // IO_6, IO_7 DigitalIn
    ushort[8] shadowDacRaw = [0, 0, 0, 0, 0, 0, 0, 0];
    ushort[8] lastAdcRaw = [2048, 1024, 0, 0, 0, 0, 0, 0];
    double[8] lastAdcVolts = [2.50, 1.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
    string[8] pinModes = [
        "AnalogIn", "AnalogIn", "AnalogOut", "AnalogOut",
        "DigitalOut", "DigitalOut", "DigitalIn", "DigitalIn"
    ];
    ulong i2c_tx_count = 0;
    ulong i2c_rx_count = 0;
    string last_status = "INITIALIZED (VREF=0x0200 2.50V INT, GEN_CTRL=0x0130 0-5.000V)";
    string last_init_ts = "";
}

__gshared Ad5593rBackplane g_ad5593r;
__gshared int i2cFd = -1;
__gshared ushort shadowAdc = 0x0003;
__gshared ushort shadowDac = 0x000C;
__gshared ushort shadowOutEn = 0x0030;
__gshared ushort shadowOutState = 0x0000;

public import mech.abi.io_shm;

struct MechIoPinSnapshot {
    ubyte mode;
    ubyte span_mode;
    ubyte quality;
    ubyte di_val;
    ubyte do_actual;
    ushort ai_raw;
    ushort ao_raw;
    double ai_volts;
    double ao_volts_actual;
    double safe_val;
    char[32] alias_name;
}

__gshared MechIoShm* g_mech_io_shm    = null;
__gshared int        g_mech_io_shm_fd = -1;
__gshared int[8]     g_last_shm_do_cmd = [-1, -1, -1, -1, -1, -1, -1, -1];
__gshared double[8]  g_last_shm_ao_cmd = [-1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0];

private const(char)* resolveMechIoShmPathC() nothrow @nogc {
    const(char)* envP = getenv("MECH_IO_SHM_PATH");
    if (envP !is null && envP[0] != 0) return envP;
    return "/dev/shm/mech_io\0".ptr;
}

bool attachMechIoShm() nothrow @nogc {
    if (g_mech_io_shm !is null) {
        if (g_mech_io_shm.magic == MECH_IO_SHM_MAGIC && g_mech_io_shm.version_num == MECH_IO_SHM_VERSION) {
            return true;
        }
        munmap(g_mech_io_shm, MechIoShm.sizeof);
        g_mech_io_shm = null;
        if (g_mech_io_shm_fd >= 0) {
            core.sys.posix.unistd.close(g_mech_io_shm_fd);
            g_mech_io_shm_fd = -1;
        }
    }

    int fd = core.sys.posix.fcntl.open(resolveMechIoShmPathC(), O_RDWR | LINUX_O_CLOEXEC);
    if (fd < 0) return false;
    setFdCloexec(fd);

    stat_t st;
    if (fstat(fd, &st) != 0 || st.st_size < cast(typeof(st.st_size))MechIoShm.sizeof) {
        core.sys.posix.unistd.close(fd);
        return false;
    }

    void* ptr = mmap(null, MechIoShm.sizeof, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED || ptr is null) {
        core.sys.posix.unistd.close(fd);
        return false;
    }

    auto candidate = cast(MechIoShm*)ptr;
    if (candidate.magic != MECH_IO_SHM_MAGIC || candidate.version_num != MECH_IO_SHM_VERSION) {
        munmap(ptr, MechIoShm.sizeof);
        core.sys.posix.unistd.close(fd);
        return false;
    }

    // Close any direct I2C descriptor immediately so mech-driverd owns /dev/i2c-2 exclusively
    if (i2cFd >= 0) {
        core.sys.posix.unistd.close(i2cFd);
        i2cFd = -1;
    }
    g_ad5593r.fd = -1;
    g_mech_io_shm_fd = fd;
    g_mech_io_shm = candidate;
    return true;
}

bool isMechIoShmActive() nothrow @nogc {
    return attachMechIoShm();
}

/// Zero-syscall, async-signal-safe (`@nogc nothrow`) check whether `/dev/shm/mech_io` is already mapped.
/// Never invokes `getenv()`, `open()`, `fstat()`, or `mmap()` on the 1 kHz real-time or signal-handler path.
bool isMechIoShmMappedFastNogc() nothrow @nogc {
    return g_mech_io_shm !is null &&
           g_mech_io_shm.magic == MECH_IO_SHM_MAGIC &&
           g_mech_io_shm.version_num == MECH_IO_SHM_VERSION;
}

enum ulong MECH_IO_SHM_STALE_TIMEOUT_NS = 500_000_000UL; // 500 ms dead-man lease for mech-driverd

bool readMechIoPinSnapshot(int pin, out MechIoPinSnapshot snap) nothrow @nogc {
    snap = MechIoPinSnapshot.init;
    if (!attachMechIoShm() || pin < 0 || pin > 7) return false;
    size_t idx = cast(size_t)pin;
    ulong hbNs = 0UL;
    for (int spin = 0; spin < 16; spin++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_mech_io_shm.seq);
        if ((s1 & 1U) != 0) continue;
        hbNs                 = g_mech_io_shm.heartbeat_ns;
        snap.mode            = g_mech_io_shm.pins[idx].mode;
        snap.span_mode       = g_mech_io_shm.pins[idx].span_mode;
        snap.quality         = g_mech_io_shm.pins[idx].quality;
        snap.di_val          = g_mech_io_shm.pins[idx].di_val;
        snap.do_actual       = g_mech_io_shm.pins[idx].do_actual;
        snap.ai_raw          = g_mech_io_shm.pins[idx].ai_raw;
        snap.ao_raw          = g_mech_io_shm.pins[idx].ao_raw;
        snap.ai_volts        = g_mech_io_shm.pins[idx].ai_volts;
        snap.ao_volts_actual = g_mech_io_shm.pins[idx].ao_volts_actual;
        snap.safe_val        = g_mech_io_shm.pins[idx].safe_val;
        memcpy(snap.alias_name.ptr, g_mech_io_shm.pins[idx].alias_name.ptr, 32);
        atomicFence!(MemoryOrder.acq)();
        uint s2 = atomicLoad!(MemoryOrder.acq)(g_mech_io_shm.seq);
        if (s1 == s2) {
            const ulong nowNs = monotonicNs();
            if (hbNs != 0UL && nowNs > hbNs && (nowNs - hbNs) > MECH_IO_SHM_STALE_TIMEOUT_NS) {
                snap.quality = GVL_QUALITY_STALE;
                atomicOp!"+="(g_mech_io_shm.safe_off_req, 1U);
            }
            return true;
        }
    }
    return false;
}

double ad5593PinSpanMax(int pin) nothrow @nogc {
    MechIoPinSnapshot snap;
    if (readMechIoPinSnapshot(pin, snap)) {
        return (snap.span_mode == PIN_SPAN_2V5) ? 2.5 : 5.0;
    }
    return ad5593VrefMax();
}

int ad5593GetPinSafeDo(int pin, int fallback) nothrow @nogc {
    MechIoPinSnapshot snap;
    if (readMechIoPinSnapshot(pin, snap)) {
        return snap.safe_val >= 0.5 ? 1 : 0;
    }
    return fallback;
}

double ad5593GetPinSafeAo(int pin, double fallback) nothrow @nogc {
    MechIoPinSnapshot snap;
    if (readMechIoPinSnapshot(pin, snap)) {
        double vmax = (snap.span_mode == PIN_SPAN_2V5) ? 2.5 : 5.0;
        double sv = snap.safe_val;
        if (sv < 0.0) sv = 0.0;
        if (sv > vmax) sv = vmax;
        return sv;
    }
    return fallback;
}

shared ulong g_sim_suppressed_gpio_tx = 0;
shared ulong g_sim_suppressed_can_tx  = 0;

pragma(inline, true)
private bool halCanI2cSimActive() nothrow @nogc {
    return g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U;
}

void setMechIoSimSafeHold(bool simActive) nothrow @nogc {
    if (!attachMechIoShm()) return;
    if (simActive) {
        if (atomicLoad!(MemoryOrder.acq)(g_mech_io_shm.safe_off_req) == 0U) {
            for (int p = 0; p < 8; p++) {
                MechIoPinSnapshot snap;
                if (readMechIoPinSnapshot(p, snap)) {
                    g_last_shm_do_cmd[p] = snap.safe_val >= 0.5 ? 1 : 0;
                    g_last_shm_ao_cmd[p] = snap.safe_val;
                }
            }
        }
        atomicStore!(MemoryOrder.rel)(g_mech_io_shm.safe_off_req, 1U);
    } else if (!g_hal_outputs_safe_locked) {
        atomicStore!(MemoryOrder.rel)(g_mech_io_shm.safe_off_req, 0U);
    }
}

void triggerMechIoSafeOff() nothrow @nogc {
    if (!attachMechIoShm()) return;
    for (int p = 0; p < 8; p++) {
        MechIoPinSnapshot snap;
        if (readMechIoPinSnapshot(p, snap)) {
            g_last_shm_do_cmd[p] = snap.safe_val >= 0.5 ? 1 : 0;
            g_last_shm_ao_cmd[p] = snap.safe_val;
        }
    }
    atomicOp!"+="(g_mech_io_shm.safe_off_req, 1U);
}

/// Zero-syscall 1 kHz RT helper: updates `safe_off_req` only if `/dev/shm/mech_io` is already mapped.
void setMechIoSimSafeHoldFastNogc(bool simActive) nothrow @nogc {
    if (!isMechIoShmMappedFastNogc()) return;
    if (simActive) {
        atomicStore!(MemoryOrder.rel)(g_mech_io_shm.safe_off_req, 1U);
    } else if (!g_hal_outputs_safe_locked) {
        atomicStore!(MemoryOrder.rel)(g_mech_io_shm.safe_off_req, 0U);
    }
}

/// Async-signal-safe, zero-syscall emergency safe-off request on an already-mapped `/dev/shm/mech_io`.
void triggerMechIoSafeOffFastNogc() nothrow @nogc {
    if (!isMechIoShmMappedFastNogc()) return;
    atomicOp!"+="(g_mech_io_shm.safe_off_req, 1U);
}

double ad5593VrefMax() nothrow @nogc {
    return g_ad5593r.gain_2x ? 5.0 : 2.5;
}

struct PinManager {
    static bool initialize(const(char)* busPath = "/dev/i2c-2", ubyte slaveAddr = 0x10, bool gain2x = true) nothrow @nogc {
        if (i2cFd >= 0) {
            close(i2cFd);
            i2cFd = -1;
        }
        g_ad5593r.fd = -1;
        g_ad5593r.hw_online = false;
        g_ad5593r.slave_addr = slaveAddr;
        g_ad5593r.gain_2x = gain2x;
        g_ad5593r.reg_pd_ref_ctrl = 0x0200; // Bit 9 (EN_REF) = 1 -> Internal 2.50V VREF Enabled
        g_ad5593r.reg_gen_ctrl = gain2x ? 0x0130 : 0x0100; // ADC_BUF_EN | ADC_RANGE_2X | DAC_RANGE_2X

        // Zero-contention path: when mech-driverd owns /dev/i2c-2 via /dev/shm/mech_io, never open /dev/i2c-2
        if (attachMechIoShm()) {
            g_ad5593r.hw_online = true;
            for (int p = 0; p < 8; p++) {
                g_last_shm_do_cmd[p] = -1;
                g_last_shm_ao_cmd[p] = -1.0;
                MechIoPinSnapshot snap;
                if (readMechIoPinSnapshot(p, snap)) {
                    if (snap.mode == PIN_MODE_AI) g_ad5593r.pinModes[p] = "AnalogIn";
                    else if (snap.mode == PIN_MODE_AO) g_ad5593r.pinModes[p] = "AnalogOut";
                    else if (snap.mode == PIN_MODE_DI) g_ad5593r.pinModes[p] = "DigitalIn";
                    else if (snap.mode == PIN_MODE_DO) g_ad5593r.pinModes[p] = "DigitalOut";
                }
            }
            return true;
        }

        int fd = open(busPath !is null ? busPath : "/dev/i2c-2\0".ptr, O_RDWR | LINUX_O_CLOEXEC);
        if (fd >= 0) {
            setFdCloexec(fd);
            if (ioctl(fd, I2C_SLAVE, cast(int)slaveAddr) >= 0) {
                i2cFd = fd;
                g_ad5593r.fd = fd;
            } else {
                close(fd);
            }
        }

        bool okRef = writeReg16(REG_PD_REF_CTRL, g_ad5593r.reg_pd_ref_ctrl);
        bool okGen = writeReg16(REG_GEN_CTRL, g_ad5593r.reg_gen_ctrl);
        g_ad5593r.hw_online = (i2cFd >= 0 && okRef && okGen);

        // Zero mode/output configuration registers before applying pin modes
        writeReg16(REG_ADC_CONFIG,  0x0000);
        writeReg16(REG_DAC_CONFIG,  0x0000);
        writeReg16(REG_PULLDOWN,    0x0000);
        writeReg16(REG_OPEN_DRAIN,  0x0000);
        writeReg16(REG_THREE_STATE, 0x0000);
        writeReg16(REG_GPIO_OUT_EN, 0x0000);
        writeReg16(REG_GPIO_SET,    0x0000);
        return g_ad5593r.hw_online;
    }

    static bool writeReg16(ubyte reg, ushort val) nothrow @nogc {
        if (g_mech_io_shm !is null) return true;
        g_ad5593r.i2c_tx_count++;
        int fd = i2cFd >= 0 ? i2cFd : g_ad5593r.fd;
        if (fd < 0) return false;
        ubyte[3] buf;
        buf[0] = reg;
        buf[1] = cast(ubyte)((val >> 8) & 0xFF);
        buf[2] = cast(ubyte)(val & 0xFF);
        ssize_t n = core.sys.posix.unistd.write(fd, buf.ptr, 3);
        return n == 3;
    }

    static bool writeDac(ubyte pin, ushort val) nothrow @nogc {
        ubyte p = cast(ubyte)(pin & 0x07);
        ushort clamped = cast(ushort)(val & 0x0FFF);
        g_ad5593r.shadowDacRaw[p] = clamped;
        return writeReg16(cast(ubyte)(0x10 + p), clamped);
    }

    static ushort readConfigReg(ubyte reg) nothrow @nogc {
        g_ad5593r.i2c_rx_count++;
        int fd = i2cFd >= 0 ? i2cFd : g_ad5593r.fd;
        if (fd < 0) return 0;
        ubyte ptr = cast(ubyte)(0x70 | (reg & 0x0F));
        if (core.sys.posix.unistd.write(fd, &ptr, 1) != 1) return 0;
        ubyte[2] buf = [0, 0];
        if (core.sys.posix.unistd.read(fd, buf.ptr, 2) != 2) return 0;
        return cast(ushort)((cast(ushort)buf[0] << 8) | cast(ushort)buf[1]);
    }

    static ushort readAdc(int pin) nothrow @nogc {
        int p = pin & 0x07;
        g_ad5593r.i2c_rx_count++;
        int fd = i2cFd >= 0 ? i2cFd : g_ad5593r.fd;
        writeReg16(REG_ADC_SEQ, cast(ushort)(0x0200 | (1 << p)));
        if (fd < 0) return g_ad5593r.lastAdcRaw[p];
        ubyte adcPtr = 0x40;
        if (core.sys.posix.unistd.write(fd, &adcPtr, 1) != 1) return g_ad5593r.lastAdcRaw[p];
        // Mandatory dummy 2-byte read
        ubyte[2] dummy = [0, 0];
        core.sys.posix.unistd.read(fd, dummy.ptr, 2);
        // Second 2-byte read returns active 12-bit conversion result
        ubyte[2] buf = [0, 0];
        if (core.sys.posix.unistd.read(fd, buf.ptr, 2) != 2) return g_ad5593r.lastAdcRaw[p];
        return cast(ushort)(((cast(ushort)buf[0] & 0x0F) << 8) | cast(ushort)buf[1]);
    }

    static void syncPin(int pin, string mode, string targetStr, out string currentVal) {
        if (pin < 0 || pin > 7) {
            currentVal = "ERR_PIN";
            return;
        }
        ushort bit = cast(ushort)(1 << pin);
        g_ad5593r.pinModes[pin] = mode;

        if (mode == "DigitalOut") {
            if ((shadowAdc & bit) != 0) { shadowAdc &= ~bit; g_ad5593r.shadowAdc = shadowAdc; writeReg16(REG_ADC_CONFIG, shadowAdc); }
            if ((shadowDac & bit) != 0) { shadowDac &= ~bit; g_ad5593r.shadowDac = shadowDac; writeReg16(REG_DAC_CONFIG, shadowDac); }
            if ((shadowOutEn & bit) == 0) { shadowOutEn |= bit; g_ad5593r.shadowOutEn = shadowOutEn; writeReg16(REG_GPIO_OUT_EN, shadowOutEn); }

            string t = targetStr.strip().toLower();
            bool high = (t == "1" || t == "true" || t == "high" || t == "on");
            ad5593WriteGpioPin(pin, high ? 1 : 0);
            currentVal = high ? "1" : "0";
        } else if (mode == "DigitalIn") {
            if ((shadowAdc & bit) != 0) { shadowAdc &= ~bit; g_ad5593r.shadowAdc = shadowAdc; writeReg16(REG_ADC_CONFIG, shadowAdc); }
            if ((shadowDac & bit) != 0) { shadowDac &= ~bit; g_ad5593r.shadowDac = shadowDac; writeReg16(REG_DAC_CONFIG, shadowDac); }
            if ((shadowOutEn & bit) != 0) { shadowOutEn &= ~bit; g_ad5593r.shadowOutEn = shadowOutEn; writeReg16(REG_GPIO_OUT_EN, shadowOutEn); }

            int st = ad5593ReadGpioPin(pin, 0);
            currentVal = st ? "1" : "0";
        } else if (mode == "AnalogIn") {
            if ((shadowOutEn & bit) != 0) { shadowOutEn &= ~bit; g_ad5593r.shadowOutEn = shadowOutEn; writeReg16(REG_GPIO_OUT_EN, shadowOutEn); }
            if ((shadowDac & bit) != 0) { shadowDac &= ~bit; g_ad5593r.shadowDac = shadowDac; writeReg16(REG_DAC_CONFIG, shadowDac); }
            if ((shadowAdc & bit) == 0) { shadowAdc |= bit; g_ad5593r.shadowAdc = shadowAdc; writeReg16(REG_ADC_CONFIG, shadowAdc); }

            double scaledV = 0.0;
            ad5593ReadAdcPin(pin, 0.0, scaledV);
            currentVal = format("%.3f", scaledV);
        } else if (mode == "AnalogOut") {
            if ((shadowOutEn & bit) != 0) { shadowOutEn &= ~bit; g_ad5593r.shadowOutEn = shadowOutEn; writeReg16(REG_GPIO_OUT_EN, shadowOutEn); }
            if ((shadowAdc & bit) != 0) { shadowAdc &= ~bit; g_ad5593r.shadowAdc = shadowAdc; writeReg16(REG_ADC_CONFIG, shadowAdc); }
            if ((shadowDac & bit) == 0) { shadowDac |= bit; g_ad5593r.shadowDac = shadowDac; writeReg16(REG_DAC_CONFIG, shadowDac); }

            double v = 0.0;
            try { v = to!double(targetStr.strip()); } catch (Exception) { v = 0.0; }
            ad5593WriteDacPin(pin, v);
            currentVal = format("%.3f", v);
        } else {
            if ((shadowAdc & bit) != 0) { shadowAdc &= ~bit; g_ad5593r.shadowAdc = shadowAdc; writeReg16(REG_ADC_CONFIG, shadowAdc); }
            if ((shadowDac & bit) != 0) { shadowDac &= ~bit; g_ad5593r.shadowDac = shadowDac; writeReg16(REG_DAC_CONFIG, shadowDac); }
            if ((shadowOutEn & bit) != 0) { shadowOutEn &= ~bit; g_ad5593r.shadowOutEn = shadowOutEn; writeReg16(REG_GPIO_OUT_EN, shadowOutEn); }
            currentVal = "DISABLED";
        }
    }
}

bool ad5593WriteReg(ubyte reg, ushort val) nothrow @nogc {
    return PinManager.writeReg16(reg, val);
}

bool ad5593ReadWord(ubyte ptrByte, out ushort wordOut) nothrow @nogc {
    wordOut = 0;
    g_ad5593r.i2c_rx_count++;
    int fd = i2cFd >= 0 ? i2cFd : g_ad5593r.fd;
    if (fd < 0) return false;
    ubyte p = ptrByte;
    if (core.sys.posix.unistd.write(fd, &p, 1) != 1) return false;
    ubyte[2] dummy = [0, 0];
    // Perform mandatory dummy 2-byte read followed by second 2-byte read
    core.sys.posix.unistd.read(fd, dummy.ptr, 2);
    ubyte[2] buf = [0, 0];
    if (core.sys.posix.unistd.read(fd, buf.ptr, 2) != 2) return false;
    wordOut = cast(ushort)((cast(ushort)buf[0] << 8) | cast(ushort)buf[1]);
    return true;
}

void syncAd5593ShadowMasks(bool forceWriteAll = false) nothrow @nogc {
    ushort newAdc = 0;
    ushort newDac = 0;
    ushort newOutEn = 0;
    ushort newPullDown = 0;

    for (int pin = 0; pin < 8; pin++) {
        ushort bit = cast(ushort)(1 << pin);
        string m = g_ad5593r.pinModes[pin];
        if (m == "AnalogIn") {
            newAdc |= bit;
        } else if (m == "AnalogOut") {
            newDac |= bit;
        } else if (m == "DigitalOut") {
            newOutEn |= bit;
        } else if (m == "DigitalIn") {
            // Digital input: no pull-down by default, input read via REG_GPIO_IN (0x0A)
        } else {
            // Disabled: weak 85k pulldown enabled
            newPullDown |= bit;
        }
    }

    if (forceWriteAll || newPullDown != g_ad5593r.shadowPullDown) {
        g_ad5593r.shadowPullDown = newPullDown;
        PinManager.writeReg16(REG_PULLDOWN, newPullDown);
    }
    if (forceWriteAll || newOutEn != g_ad5593r.shadowOutEn) {
        g_ad5593r.shadowOutEn = newOutEn;
        shadowOutEn = newOutEn;
        PinManager.writeReg16(REG_GPIO_OUT_EN, newOutEn);
    }
    if (forceWriteAll || newDac != g_ad5593r.shadowDac) {
        g_ad5593r.shadowDac = newDac;
        shadowDac = newDac;
        PinManager.writeReg16(REG_DAC_CONFIG, newDac);
    }
    if (forceWriteAll || newAdc != g_ad5593r.shadowAdc) {
        g_ad5593r.shadowAdc = newAdc;
        shadowAdc = newAdc;
        PinManager.writeReg16(REG_ADC_CONFIG, newAdc);
    }
}

void initAd5593rHardware(string busPath = "", bool gain2x = true) {
    synchronized (g_hal_mutex) {
        if (busPath.strip().length > 0) {
            g_ad5593r.i2c_bus = busPath.strip();
        }
        PinManager.initialize(g_ad5593r.i2c_bus.toStringz(), g_ad5593r.slave_addr, gain2x);
        syncAd5593ShadowMasks(true);
        if (g_mech_io_shm is null) {
            PinManager.writeReg16(REG_GPIO_SET, g_ad5593r.shadowOutState);
        }
        g_ad5593r.last_init_ts = nowTimeStr();
        if (g_mech_io_shm !is null) {
            g_ad5593r.last_status = format(
                "MECH_IO_SHM_ONLINE (/dev/shm/mech_io • mech-driverd hw=%s • 8ch zero-contention)",
                g_mech_io_shm.ad5593_online ? "ONLINE" : "SIM"
            );
        } else {
            g_ad5593r.last_status = format(
                "%s // bus=%s addr=0x%02X PD_REF=0x%04X GEN_CTRL=0x%04X range=0-%.2fV",
                g_ad5593r.hw_online ? "SILICON_ONLINE" : "SHADOW_BACKPLANE_ACTIVE",
                g_ad5593r.i2c_bus, g_ad5593r.slave_addr,
                g_ad5593r.reg_pd_ref_ctrl, g_ad5593r.reg_gen_ctrl,
                ad5593VrefMax()
            );
        }
    }
}

ushort ad5593ReadAdcPin(int pin, double fallbackVolts, out double scaledVolts) nothrow @nogc {
    int p = pin & 0x07;
    MechIoPinSnapshot snap;
    if (readMechIoPinSnapshot(p, snap)) {
        ushort counts = snap.ai_raw;
        scaledVolts = snap.ai_volts;
        g_ad5593r.lastAdcRaw[p] = counts;
        g_ad5593r.lastAdcVolts[p] = scaledVolts;
        return counts;
    }

    double vmax = ad5593VrefMax();
    ushort counts = 0;
    if (g_ad5593r.hw_online) {
        counts = PinManager.readAdc(p);
        scaledVolts = (cast(double)counts / 4095.0) * vmax;
    } else {
        PinManager.writeReg16(REG_ADC_SEQ, cast(ushort)(0x0200 | (1 << p)));
        double v = fallbackVolts;
        if (v < 0.0) v = 0.0;
        if (v > vmax) v = vmax;
        counts = cast(ushort)((v / vmax) * 4095.0 + 0.5);
        if (counts > 4095) counts = 4095;
        scaledVolts = (cast(double)counts / 4095.0) * vmax;
    }
    scaledVolts = cast(long)(scaledVolts * 1000.0 + 0.5) / 1000.0;
    g_ad5593r.lastAdcRaw[p] = counts;
    g_ad5593r.lastAdcVolts[p] = scaledVolts;
    return counts;
}

void ad5593WriteDacPin(int pin, double volts, int rawOverride = -1) nothrow @nogc {
    if (halCanI2cSimActive()) {
        setMechIoSimSafeHold(true);
        atomicOp!"+="(g_sim_suppressed_gpio_tx, 1UL);
        return;
    }
    int p = pin & 0x07;
    if (attachMechIoShm()) {
        double spanMax = (g_mech_io_shm.pins[p].span_mode == PIN_SPAN_2V5) ? 2.5 : 5.0;
        double v = volts;
        if (rawOverride >= 0) {
            int rc = rawOverride > 4095 ? 4095 : rawOverride;
            v = (cast(double)rc / 4095.0) * spanMax;
        }
        if (v < 0.0) v = 0.0;
        if (v > spanMax) v = spanMax;
        ushort counts = cast(ushort)((v / spanMax) * 4095.0 + 0.5);
        if (counts > 4095) counts = 4095;
        g_ad5593r.shadowDacRaw[p] = counts;
        double diff = v - g_last_shm_ao_cmd[p];
        if (diff < 0.0) diff = -diff;
        if (g_last_shm_ao_cmd[p] < 0.0 || diff > 0.0005) {
            g_last_shm_ao_cmd[p] = v;
            ulong bits = *cast(const ulong*)&v;
            atomicStore!(MemoryOrder.raw)(*cast(shared ulong*)&g_mech_io_shm.pins[p].ao_volts_cmd, bits);
            atomicOp!"+="(g_mech_io_shm.pins[p].cmd_gen, 1U);
        }
        return;
    }

    double vmax = ad5593VrefMax();
    ushort counts = 0;
    if (rawOverride >= 0) {
        counts = cast(ushort)(rawOverride > 4095 ? 4095 : rawOverride);
    } else {
        double v = volts;
        if (v < 0.0) v = 0.0;
        if (v > vmax) v = vmax;
        counts = cast(ushort)((v / vmax) * 4095.0 + 0.5);
        if (counts > 4095) counts = 4095;
    }
    PinManager.writeDac(cast(ubyte)p, counts);
}

void ad5593WriteGpioPin(int pin, int state) nothrow @nogc {
    if (halCanI2cSimActive()) {
        setMechIoSimSafeHold(true);
        atomicOp!"+="(g_sim_suppressed_gpio_tx, 1UL);
        return;
    }
    int p = pin & 0x07;
    ushort bit = cast(ushort)(1 << p);
    int clean = state != 0 ? 1 : 0;
    if (attachMechIoShm()) {
        if (clean != 0) g_ad5593r.shadowOutState |= bit;
        else            g_ad5593r.shadowOutState &= cast(ushort)(~bit);
        shadowOutState = g_ad5593r.shadowOutState;
        if (g_last_shm_do_cmd[p] != clean) {
            g_last_shm_do_cmd[p] = clean;
            atomicStore!(MemoryOrder.raw)(g_mech_io_shm.pins[p].do_cmd, clean);
            atomicOp!"+="(g_mech_io_shm.pins[p].cmd_gen, 1U);
        }
        return;
    }

    ushort nextState = clean != 0
        ? cast(ushort)(g_ad5593r.shadowOutState | bit)
        : cast(ushort)(g_ad5593r.shadowOutState & ~bit);
    if (nextState != g_ad5593r.shadowOutState) {
        g_ad5593r.shadowOutState = nextState;
        shadowOutState = nextState;
        PinManager.writeReg16(REG_GPIO_SET, nextState);
    }
}

int ad5593ReadGpioPin(int pin, int fallbackState) nothrow @nogc {
    int p = pin & 0x07;
    ushort bit = cast(ushort)(1 << p);
    MechIoPinSnapshot snap;
    if (readMechIoPinSnapshot(p, snap)) {
        int val = snap.di_val != 0 ? 1 : 0;
        if (val != 0) g_ad5593r.shadowGpioIn |= bit;
        else          g_ad5593r.shadowGpioIn &= cast(ushort)(~bit);
        return val;
    }

    if (g_ad5593r.hw_online) {
        ushort wordIn = PinManager.readConfigReg(REG_GPIO_IN);
        g_ad5593r.shadowGpioIn = cast(ushort)(wordIn & 0x00FF);
        return (g_ad5593r.shadowGpioIn & bit) != 0 ? 1 : 0;
    }
    if (fallbackState != 0) g_ad5593r.shadowGpioIn |= bit;
    else g_ad5593r.shadowGpioIn &= ~bit;
    return fallbackState != 0 ? 1 : 0;
}

void forceSafeState() nothrow {
    try {
        struct MirrorReset { string name; bool isFloat; double fVal; int bVal; }
        MirrorReset[] resets;
        synchronized (g_hal_mutex) {
            bool shmOk = isMechIoShmActive();
            if (shmOk) {
                triggerMechIoSafeOff();
                g_ad5593r.last_status = "SAFE_STATE_FORCED (/dev/shm/mech_io SAFE_VAL ASSERTED)";
            } else {
                g_ad5593r.shadowOutState = 0x0000;
                g_ad5593r.shadowOutEn = 0x0000;
                g_ad5593r.shadowDac = 0x0000;
                for (int i = 0; i < 8; i++) {
                    g_ad5593r.shadowDacRaw[i] = 0;
                    ad5593WriteReg(cast(ubyte)(0x10 | i), 0x0000);
                }
                ad5593WriteReg(REG_GPIO_SET, 0x0000);
                ad5593WriteReg(REG_GPIO_OUT_EN, 0x0000);
                ad5593WriteReg(REG_DAC_CONFIG, 0x0000);
                g_ad5593r.last_status = "SAFE_STATE_FORCED (ALL OUTPUTS ZEROED)";
            }

            for (size_t i = 0; i < g_io_points.length; i++) {
                if (g_io_points[i].direction == "OUT") {
                    bool dummyOut, dummyAna;
                    int pinIdx = parsePointPinIndex(g_io_points[i].point, dummyOut, dummyAna);
                    if (g_io_points[i].io_type == "AO") {
                        double sv = (shmOk && pinIdx >= 0 && pinIdx < 8) ? ad5593GetPinSafeAo(pinIdx, 0.0) : 0.0;
                        double vmax = (pinIdx >= 0 && pinIdx < 8) ? ad5593PinSpanMax(pinIdx) : 5.0;
                        g_io_points[i].analog_value = sv;
                        g_io_points[i].raw_counts = cast(int)((sv / vmax) * 4095.0 + 0.5);
                        g_io_points[i].state = g_io_points[i].raw_counts > 0 ? 1 : 0;
                        g_io_points[i].dirty = true;
                        if (g_mech_shm !is null && pinIdx >= 0 && pinIdx < 29) g_mech_shm.header.ao_val[pinIdx] = sv;
                        if (g_io_points[i].mirror_global.length > 0) {
                            resets ~= MirrorReset(g_io_points[i].mirror_global, true, sv, 0);
                        }
                    } else {
                        int sd = (shmOk && pinIdx >= 0 && pinIdx < 8)
                            ? ad5593GetPinSafeDo(pinIdx, g_io_points[i].fail_safe_mode == "FORCE_ON" ? 1 : 0)
                            : (g_io_points[i].fail_safe_mode == "FORCE_ON" ? 1 : 0);
                        g_io_points[i].state = sd;
                        g_io_points[i].analog_value = sd ? 1.0 : 0.0;
                        g_io_points[i].raw_counts = sd ? 4095 : 0;
                        g_io_points[i].dirty = true;
                        if (g_mech_shm !is null && pinIdx >= 0 && pinIdx < 64) g_mech_shm.header.do_state[pinIdx] = sd;
                        if (g_io_points[i].mirror_global.length > 0) {
                            resets ~= MirrorReset(g_io_points[i].mirror_global, false, 0.0, sd);
                        }
                    }
                }
            }
        }
        foreach (r; resets) {
            if (r.isFloat) mech_gvl_set_float(r.name.toStringz(), r.fVal);
            else           mech_gvl_set_bool(r.name.toStringz(), r.bVal);
        }
    } catch (Throwable) {}
}

JSONValue buildAd5593StatusJson() {
    JSONValue j = parseJSON("{}");
    synchronized (g_hal_mutex) {
        j["i2c_bus"] = JSONValue(g_ad5593r.i2c_bus);
        j["slave_addr"] = JSONValue(format("0x%02X", g_ad5593r.slave_addr));
        j["hw_online"] = JSONValue(g_ad5593r.hw_online);
        j["gain_2x"] = JSONValue(g_ad5593r.gain_2x);
        j["vref_max"] = JSONValue(ad5593VrefMax());
        j["reg_pd_ref_ctrl"] = JSONValue(format("0x%04X", g_ad5593r.reg_pd_ref_ctrl));
        j["reg_gen_ctrl"] = JSONValue(format("0x%04X", g_ad5593r.reg_gen_ctrl));
        j["shadow_adc"] = JSONValue(format("0x%04X", g_ad5593r.shadowAdc));
        j["shadow_dac"] = JSONValue(format("0x%04X", g_ad5593r.shadowDac));
        j["shadow_pulldown"] = JSONValue(format("0x%04X", g_ad5593r.shadowPullDown));
        j["shadow_out_en"] = JSONValue(format("0x%04X", g_ad5593r.shadowOutEn));
        j["shadow_out_state"] = JSONValue(format("0x%04X", g_ad5593r.shadowOutState));
        j["shadow_gpio_in"] = JSONValue(format("0x%04X", g_ad5593r.shadowGpioIn));
        j["i2c_tx_count"] = JSONValue(cast(long)g_ad5593r.i2c_tx_count);
        j["i2c_rx_count"] = JSONValue(cast(long)g_ad5593r.i2c_rx_count);
        j["last_status"] = JSONValue(g_ad5593r.last_status);
        j["last_init_ts"] = JSONValue(g_ad5593r.last_init_ts);
        JSONValue[] modes;
        foreach (m; g_ad5593r.pinModes) modes ~= JSONValue(m);
        j["pin_modes"] = JSONValue(modes);
    }
    return j;
}


// =========================================================================
// PANASONIC TOUGHPAD FZ-G1 NON-BLOCKING LINUX EVDEV BEZEL BUTTON SCANNER
// =========================================================================
package enum int FZG1_O_CLOEXEC = 0x80000;
package enum ulong FZG1_EVIOCGKEY_96 = 0x80604518UL; // _IOC(_IOC_READ, 'E', 0x18, 96) -> keycodes 0..767
package enum ushort FZG1_EV_KEY = 1;
package enum ulong FZG1_LATCH_NS = 150_000_000UL;

package struct Fzg1EvdevEvent {
    long tv_sec;
    long tv_usec;
    ushort type;
    ushort code;
    int value;
}

package __gshared bool       g_fzg1_evdev_opened = false;
package __gshared shared(bool) g_fzg1_evdev_need_rescan = true;
package __gshared shared(bool) g_tablet_bg_thread_started = false;
package __gshared int[16]    g_fzg1_evdev_fds = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1];
package __gshared ubyte[768] g_fzg1_evdev_held = 0;
package __gshared ulong[6]   g_fzg1_evdev_latch_ns = 0;
package __gshared ubyte[7]   g_fzg1_evdev_di = [0, 0, 0, 0, 0, 0, 1];
package __gshared shared(ubyte) g_tablet_ac_online = 1;
package __gshared shared(ubyte) g_tablet_bat0_present = 1;
package __gshared shared(ubyte) g_tablet_bat1_present = 1;
package __gshared shared(int)   g_tablet_bat0_pct_x10 = 850;
package __gshared shared(int)   g_tablet_bat1_pct_x10 = 980;
package __gshared shared(int)   g_tablet_bus_mv = 11400;
package __gshared shared(int)   g_tablet_temp_mc = 40000;
package __gshared int           g_last_hw_stealth_blank = -1;
package __gshared int           g_last_hw_aux_do1 = -1;
package __gshared double        g_last_hw_backlight_pct = -1.0;
__gshared char[128]          g_preferred_usb_serial_dev = 0;

package bool fzg1IsButtonEventNode(int idx) nothrow @nogc {
    import core.stdc.string : strstr;
    char[96] namePath = 0;
    snprintf(namePath.ptr, namePath.length, "/sys/class/input/event%d/device/name", idx);
    int fd = open(namePath.ptr, O_RDONLY | O_NONBLOCK | FZG1_O_CLOEXEC);
    if (fd < 0) return true;
    char[128] buf = 0;
    ssize_t n = core.sys.posix.unistd.read(fd, buf.ptr, buf.length - 1);
    core.sys.posix.unistd.close(fd);
    if (n <= 0) return true;
    buf[cast(size_t)n] = 0;
    if (strstr(buf.ptr, "eGalax") !is null) return false;
    if (strstr(buf.ptr, "Touch") !is null) return false;
    if (strstr(buf.ptr, "Wacom") !is null) return false;
    if (strstr(buf.ptr, "HDA Intel") !is null) return false;
    if (strstr(buf.ptr, "PC Speaker") !is null) return false;
    return true;
}

package int fzg1MapKeyToDi(ushort code) nothrow @nogc {
    if (code == 148 || code == 183 || code == 59 || code == 656) return 0; // DI_0: A1_PAD
    if (code == 149 || code == 184 || code == 60 || code == 657) return 1; // DI_1: A2_PAD
    if (code == 115) return 2;                                             // DI_2: VOL_UP
    if (code == 114) return 3;                                             // DI_3: VOL_DOWN
    if (code == 241 || code == 185 || code == 153 || code == 658) return 4;// DI_4: ROTATE_LOCK
    if (code == 125 || code == 172) return 5;                              // DI_5: HOME_BTN
    return -1;
}

package bool fzg1KeyBit(const(ubyte)* bits, uint code) nothrow @nogc {
    if (bits is null || code >= 768) return false;
    return ((bits[code >> 3] >> (code & 7)) & 1) != 0;
}

package void fzg1RefreshEvdevNodesBg() nothrow @nogc {
    for (int i = 0; i < 16; i++) {
        int curFd = atomicLoad(*cast(shared int*)&g_fzg1_evdev_fds[i]);
        if (curFd >= 0) continue;
        if (!fzg1IsButtonEventNode(i)) continue;
        char[48] devPath = 0;
        snprintf(devPath.ptr, devPath.length, "/dev/input/event%d", i);
        int fd = open(devPath.ptr, O_RDONLY | O_NONBLOCK | FZG1_O_CLOEXEC);
        if (fd >= 0) {
            setFdCloexec(fd);
            atomicStore(*cast(shared int*)&g_fzg1_evdev_fds[i], fd);
        }
    }
    g_fzg1_evdev_opened = true;
}

package void pollRuggedTabletSysfsOnceBg() nothrow @nogc {
    long ac = lat7212ReadSysfsLong("/sys/class/power_supply/AC/online\0".ptr, -1);
    if (ac < 0) ac = lat7212ReadSysfsLong("/sys/class/power_supply/ACAD/online\0".ptr, -1);
    if (ac < 0) ac = lat7212ReadSysfsLong("/sys/class/power_supply/ADP1/online\0".ptr, -1);
    if (ac >= 0) atomicStore(g_tablet_ac_online, cast(ubyte)(ac != 0 ? 1 : 0));

    long bp0 = lat7212ReadSysfsLong("/sys/class/power_supply/BAT0/present\0".ptr, -1);
    if (bp0 >= 0) atomicStore(g_tablet_bat0_present, cast(ubyte)(bp0 != 0 ? 1 : 0));
    long bp1 = lat7212ReadSysfsLong("/sys/class/power_supply/BAT1/present\0".ptr, -1);
    if (bp1 >= 0) atomicStore(g_tablet_bat1_present, cast(ubyte)(bp1 != 0 ? 1 : 0));

    long cap1 = lat7212ReadSysfsLong("/sys/class/power_supply/BAT1/capacity\0".ptr, -1);
    long cap0 = lat7212ReadSysfsLong("/sys/class/power_supply/BAT0/capacity\0".ptr, -1);
    if (cap0 >= 0) atomicStore(g_tablet_bat0_pct_x10, cast(int)(cap0 * 10));
    if (cap1 >= 0) atomicStore(g_tablet_bat1_pct_x10, cast(int)(cap1 * 10));
    else if (cap0 >= 0) atomicStore(g_tablet_bat1_pct_x10, cast(int)(cap0 * 10));

    long uv = lat7212ReadSysfsLong("/sys/class/power_supply/BAT0/voltage_now\0".ptr, -1);
    if (uv <= 0) uv = lat7212ReadSysfsLong("/sys/class/power_supply/BAT1/voltage_now\0".ptr, -1);
    if (uv > 0) atomicStore(g_tablet_bus_mv, cast(int)(uv / 1000));

    long mc = lat7212ReadSysfsLong("/sys/class/thermal/thermal_zone0/temp\0".ptr, -1);
    if (mc > 0) atomicStore(g_tablet_temp_mc, cast(int)mc);

    if (atomicLoad(g_fzg1_evdev_need_rescan) || !g_fzg1_evdev_opened) {
        atomicStore(g_fzg1_evdev_need_rescan, false);
        fzg1RefreshEvdevNodesBg();
    }
}

void ensureRuggedTabletBgThread() nothrow {
    if (atomicLoad(g_tablet_bg_thread_started)) return;
    if (!cas(&g_tablet_bg_thread_started, false, true)) return;
    try {
        auto thr = new Thread({
            while (true) {
                try {
                    if (g_hal_initialized && (g_hal_io_mode == "PANASONIC_FZ_G1" || g_hal_io_mode == "DELL_LATITUDE_7212")) {
                        pollRuggedTabletSysfsOnceBg();
                    }
                } catch (Throwable) {}
                try { Thread.sleep(2000.msecs); } catch (Throwable) {}
            }
        });
        thr.isDaemon = true;
        thr.start();
    } catch (Throwable) {
        atomicStore(g_tablet_bg_thread_started, false);
    }
}

void fzg1ScanEvdevAndSysfs() nothrow @nogc {
    ulong nowNs = monotonicNs();
    ubyte[96] ioctlBits = 0;
    for (int i = 0; i < 16; i++) {
        int fd = atomicLoad(*cast(shared int*)&g_fzg1_evdev_fds[i]);
        if (fd < 0) continue;
        bool deadFd = false;
        for (int evIter = 0; evIter < 64; evIter++) {
            Fzg1EvdevEvent ev;
            ssize_t n = core.sys.posix.unistd.read(fd, &ev, Fzg1EvdevEvent.sizeof);
            if (n < cast(ssize_t)Fzg1EvdevEvent.sizeof) {
                if (n < 0) {
                    int err = errno;
                    if (err == ENODEV || err == EBADF || err == EIO || err == ENXIO) {
                        deadFd = true;
                    }
                }
                break;
            }
            if (ev.type == FZG1_EV_KEY && ev.code < 768) {
                if (ev.value == 1 || ev.value == 2) {
                    g_fzg1_evdev_held[ev.code] = 1;
                    int ch = fzg1MapKeyToDi(ev.code);
                    if (ch >= 0 && ch < 6) g_fzg1_evdev_latch_ns[ch] = nowNs + FZG1_LATCH_NS;
                } else if (ev.value == 0) {
                    g_fzg1_evdev_held[ev.code] = 0;
                }
            }
        }
        if (deadFd) {
            if (cas(cast(shared int*)&g_fzg1_evdev_fds[i], fd, -1)) {
                core.sys.posix.unistd.close(fd);
            }
            atomicStore(g_fzg1_evdev_need_rescan, true);
            continue;
        }
        ubyte[96] kbits = 0;
        if (ioctl(fd, FZG1_EVIOCGKEY_96, kbits.ptr) >= 0) {
            for (size_t b = 0; b < 96; b++) ioctlBits[b] |= kbits[b];
        } else {
            int err = errno;
            if (err == ENODEV || err == EBADF || err == EIO || err == ENXIO) {
                if (cas(cast(shared int*)&g_fzg1_evdev_fds[i], fd, -1)) {
                    core.sys.posix.unistd.close(fd);
                }
                atomicStore(g_fzg1_evdev_need_rescan, true);
            }
        }
    }

    static immutable ushort[4] c0 = [148, 183, 59, 656];
    static immutable ushort[4] c1 = [149, 184, 60, 657];
    static immutable ushort[1] c2 = [115];
    static immutable ushort[1] c3 = [114];
    static immutable ushort[4] c4 = [241, 185, 153, 658];
    static immutable ushort[2] c5 = [125, 172];

    bool b0 = (nowNs < g_fzg1_evdev_latch_ns[0]);
    foreach (c; c0) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b0 = true;
    g_fzg1_evdev_di[0] = b0 ? 1 : 0;

    bool b1 = (nowNs < g_fzg1_evdev_latch_ns[1]);
    foreach (c; c1) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b1 = true;
    g_fzg1_evdev_di[1] = b1 ? 1 : 0;

    bool b2 = (nowNs < g_fzg1_evdev_latch_ns[2]);
    foreach (c; c2) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b2 = true;
    g_fzg1_evdev_di[2] = b2 ? 1 : 0;

    bool b3 = (nowNs < g_fzg1_evdev_latch_ns[3]);
    foreach (c; c3) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b3 = true;
    g_fzg1_evdev_di[3] = b3 ? 1 : 0;

    bool b4 = (nowNs < g_fzg1_evdev_latch_ns[4]);
    foreach (c; c4) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b4 = true;
    g_fzg1_evdev_di[4] = b4 ? 1 : 0;

    bool b5 = (nowNs < g_fzg1_evdev_latch_ns[5]);
    foreach (c; c5) if (fzg1KeyBit(ioctlBits.ptr, c) || g_fzg1_evdev_held[c] != 0) b5 = true;
    g_fzg1_evdev_di[5] = b5 ? 1 : 0;

    g_fzg1_evdev_di[6] = atomicLoad(g_tablet_ac_online) != 0 ? 1 : 0;

    if (g_mech_shm !is null) {
        for (int i = 0; i < 7; i++) {
            g_mech_shm.header.di_state[i] = g_fzg1_evdev_di[i];
        }
    }
}

export extern(C) void mech_hal_pin_mode(int pin, int mode) nothrow @nogc {
    if (pin < 0 || pin >= 8) return;
    if (mode == 0 || mode == 2) g_ad5593r.pinModes[pin] = "DigitalIn";
    else if (mode == 1) g_ad5593r.pinModes[pin] = "DigitalOut";
    else if (mode == 3) g_ad5593r.pinModes[pin] = "AnalogIn";
    else if (mode == 4) g_ad5593r.pinModes[pin] = "AnalogOut";
}

long lat7212ReadSysfsLong(const(char)* path, long fallback) nothrow @nogc {
    if (path is null) return fallback;
    int fd = open(path, O_RDONLY | O_NONBLOCK | LINUX_O_CLOEXEC);
    if (fd < 0) return fallback;
    setFdCloexec(fd);
    char[64] buf;
    ssize_t n = core.sys.posix.unistd.read(fd, buf.ptr, buf.sizeof - 1);
    core.sys.posix.unistd.close(fd);
    if (n <= 0) return fallback;
    buf[n] = 0;

    long val = 0;
    bool neg = false;
    bool hasDigits = false;
    for (ssize_t i = 0; i < n; i++) {
        char c = buf[i];
        if (c == '-' && !hasDigits) {
            neg = true;
        } else if (c >= '0' && c <= '9') {
            val = val * 10 + (c - '0');
            hasDigits = true;
        } else if (hasDigits) {
            break;
        }
    }
    if (!hasDigits) return fallback;
    return neg ? -val : val;
}

bool lat7212WriteSysfsStr(const(char)* path, const(char)* val) nothrow @nogc {
    if (path is null || val is null) return false;
    int fd = open(path, O_WRONLY | O_NONBLOCK | LINUX_O_CLOEXEC);
    if (fd < 0) return false;
    setFdCloexec(fd);
    size_t len = strlen(val);
    ssize_t written = core.sys.posix.unistd.write(fd, val, len);
    core.sys.posix.unistd.close(fd);
    return written == cast(ssize_t)len;
}

void lat7212SetStealthBlank(int state) nothrow @nogc {
    const(char)* payload = state != 0 ? "4\n\0".ptr : "0\n\0".ptr;
    lat7212WriteSysfsStr("/sys/class/backlight/intel_backlight/bl_power\0".ptr, payload);
}

void lat7212SetBacklightPct(double pct) nothrow @nogc {
    double clamped = pct;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    long maxBr = lat7212ReadSysfsLong("/sys/class/backlight/intel_backlight/max_brightness\0".ptr, -1);
    if (maxBr <= 0) return;
    long scaled = cast(long)((clamped / 100.0) * cast(double)maxBr + 0.5);
    if (scaled < 0) scaled = 0;
    if (scaled > maxBr) scaled = maxBr;
    char[32] buf;
    int n = snprintf(buf.ptr, buf.sizeof, "%lld\n", cast(long)scaled);
    if (n > 0) {
        lat7212WriteSysfsStr("/sys/class/backlight/intel_backlight/brightness\0".ptr, buf.ptr);
    }
}

// =========================================================================
// RASPBERRY PI 3 / 4 / 5 / CM4 / CM5 NATIVE <linux/gpio.h> & /dev/gpiomem DRIVER
// Zero external dependencies (no libgpiod / wiringPi). Supports:
//   - Linux GPIO v1 Character Device ioctls (0xB401, 0xB403, 0xB408, 0xB409, 0xB40A)
//   - Auto-discovery of pinctrl-rp1 (Pi 5), pinctrl-bcm2711 (Pi 4/CM4), pinctrl-bcm2835 (Pi 3)
//   - 40-Pin BCM Header (14×DI default bank, 10×DO default bank, dynamic per-pin mode/bias)
//   - Asynchronous 1-Wire DS18B20 (/sys/bus/w1/devices/28-*/w1_slave -> AI_1..4 °F)
//   - I2C-1 (/dev/i2c-1) ADS1115 (0x48) & AD5593R (0x10/0x11) -> AI_5..8 V
//   - Hardware PWM (/sys/class/pwm/pwmchip*) -> AO_0..1 (0-100%)
//   - Pi SoC Thermal (/sys/class/thermal/thermal_zone0/temp) -> AI_0 (°C)
// =========================================================================

enum uint GPIO_GET_CHIPINFO_IOCTL          = 0x8044B401U;
enum uint GPIO_GET_CHIPINFO_IOCTL_SHORT    = 0xB401U;
enum uint GPIO_GET_LINEHANDLE_IOCTL        = 0xC16CB403U;
enum uint GPIO_GET_LINEHANDLE_IOCTL_SHORT  = 0xB403U;
enum uint GPIOHANDLE_GET_LINE_VALUES_IOCTL = 0xC040B408U;
enum uint GPIOHANDLE_GET_LINE_VALUES_SHORT = 0xB408U;
enum uint GPIOHANDLE_SET_LINE_VALUES_IOCTL = 0xC040B409U;
enum uint GPIOHANDLE_SET_LINE_VALUES_SHORT = 0xB409U;
enum uint GPIOHANDLE_SET_CONFIG_IOCTL      = 0xC054B40AU;
enum uint GPIOHANDLE_SET_CONFIG_SHORT      = 0xB40AU;

enum uint GPIOHANDLE_REQUEST_INPUT          = (1U << 0); // 0x01
enum uint GPIOHANDLE_REQUEST_OUTPUT         = (1U << 1); // 0x02
enum uint GPIOHANDLE_REQUEST_ACTIVE_LOW     = (1U << 2); // 0x04
enum uint GPIOHANDLE_REQUEST_OPEN_DRAIN     = (1U << 3); // 0x08
enum uint GPIOHANDLE_REQUEST_OPEN_SOURCE    = (1U << 4); // 0x10
enum uint GPIOHANDLE_REQUEST_BIAS_PULL_UP   = (1U << 5); // 0x20
enum uint GPIOHANDLE_REQUEST_BIAS_PULL_DOWN = (1U << 6); // 0x40
enum uint GPIOHANDLE_REQUEST_BIAS_DISABLE   = (1U << 7); // 0x80

struct LinuxGpioChipInfo {
    char[32] name;
    char[32] label;
    uint     lines;
}

struct LinuxGpioHandleRequest {
    uint[64]  lineoffsets;
    uint      flags;
    ubyte[64] default_values;
    char[32]  consumer_label;
    uint      lines;
    int       fd;
}

struct LinuxGpioHandleData {
    ubyte[64] values;
}

struct LinuxGpioHandleConfig {
    uint      flags;
    ubyte[64] default_values;
    uint[4]   padding;
}

enum int RPI_PIN_MODE_IN_PULLUP   = 0;
enum int RPI_PIN_MODE_IN_PULLDOWN = 1;
enum int RPI_PIN_MODE_IN_FLOAT    = 2;
enum int RPI_PIN_MODE_OUT         = 3;
enum int RPI_PIN_MODE_ALT_I2C     = 4;

static immutable int[14] RPI_DEFAULT_DI_BCM = [4, 17, 27, 22, 5, 6, 13, 19, 26, 14, 15, 18, 23, 24];
static immutable int[10] RPI_DEFAULT_DO_BCM = [25, 8, 7, 1, 12, 16, 20, 21, 9, 10];

struct RpiHeaderPinMeta {
    int    phys_pin;
    int    bcm_pin;
    string name;
    string role;
    string default_channel;
}

static immutable RpiHeaderPinMeta[40] RPI_HEADER_40_TABLE = [
    RpiHeaderPinMeta(1,  -1, "3.3V DC Power",         "3V3",      ""),
    RpiHeaderPinMeta(2,  -1, "5.0V DC Power",         "5V",       ""),
    RpiHeaderPinMeta(3,   2, "GPIO 2 (I2C1 SDA)",     "I2C1",     "I2C1_SDA"),
    RpiHeaderPinMeta(4,  -1, "5.0V DC Power",         "5V",       ""),
    RpiHeaderPinMeta(5,   3, "GPIO 3 (I2C1 SCL)",     "I2C1",     "I2C1_SCL"),
    RpiHeaderPinMeta(6,  -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(7,   4, "GPIO 4 (1-Wire / GP0)", "1WIRE",    "DI_0"),
    RpiHeaderPinMeta(8,  14, "GPIO 14 (UART TXD0)",   "GPIO_IN",  "DI_9"),
    RpiHeaderPinMeta(9,  -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(10, 15, "GPIO 15 (UART RXD0)",   "GPIO_IN",  "DI_10"),
    RpiHeaderPinMeta(11, 17, "GPIO 17 (Gen GPIO)",    "GPIO_IN",  "DI_1"),
    RpiHeaderPinMeta(12, 18, "GPIO 18 (PCM_CLK/PWM0)","GPIO_IN",  "DI_11"),
    RpiHeaderPinMeta(13, 27, "GPIO 27 (Gen GPIO)",    "GPIO_IN",  "DI_2"),
    RpiHeaderPinMeta(14, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(15, 22, "GPIO 22 (Gen GPIO)",    "GPIO_IN",  "DI_3"),
    RpiHeaderPinMeta(16, 23, "GPIO 23 (Gen GPIO)",    "GPIO_IN",  "DI_12"),
    RpiHeaderPinMeta(17, -1, "3.3V DC Power",         "3V3",      ""),
    RpiHeaderPinMeta(18, 24, "GPIO 24 (Gen GPIO)",    "GPIO_IN",  "DI_13"),
    RpiHeaderPinMeta(19, 10, "GPIO 10 (SPI0 MOSI)",   "GPIO_OUT", "DO_9"),
    RpiHeaderPinMeta(20, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(21,  9, "GPIO 9 (SPI0 MISO)",    "GPIO_OUT", "DO_8"),
    RpiHeaderPinMeta(22, 25, "GPIO 25 (Relay Out 0)", "GPIO_OUT", "DO_0"),
    RpiHeaderPinMeta(23, 11, "GPIO 11 (SPI0 SCLK)",   "GPIO_IN",  "SPI0_SCLK"),
    RpiHeaderPinMeta(24,  8, "GPIO 8 (SPI0 CE0)",     "GPIO_OUT", "DO_1"),
    RpiHeaderPinMeta(25, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(26,  7, "GPIO 7 (SPI0 CE1)",     "GPIO_OUT", "DO_2"),
    RpiHeaderPinMeta(27,  0, "GPIO 0 (HAT ID_SD)",    "EEPROM",   "ID_SD"),
    RpiHeaderPinMeta(28,  1, "GPIO 1 (HAT ID_SC)",    "GPIO_OUT", "DO_3"),
    RpiHeaderPinMeta(29,  5, "GPIO 5 (Gen GPIO)",     "GPIO_IN",  "DI_4"),
    RpiHeaderPinMeta(30, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(31,  6, "GPIO 6 (Gen GPIO)",     "GPIO_IN",  "DI_5"),
    RpiHeaderPinMeta(32, 12, "GPIO 12 (PWM0 Out)",    "GPIO_OUT", "DO_4"),
    RpiHeaderPinMeta(33, 13, "GPIO 13 (PWM1 In)",     "GPIO_IN",  "DI_6"),
    RpiHeaderPinMeta(34, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(35, 19, "GPIO 19 (PCM_FS)",      "GPIO_IN",  "DI_7"),
    RpiHeaderPinMeta(36, 16, "GPIO 16 (Gen Out)",     "GPIO_OUT", "DO_5"),
    RpiHeaderPinMeta(37, 26, "GPIO 26 (Gen GPIO)",    "GPIO_IN",  "DI_8"),
    RpiHeaderPinMeta(38, 20, "GPIO 20 (PCM_DIN)",     "GPIO_OUT", "DO_6"),
    RpiHeaderPinMeta(39, -1, "Ground (0V)",           "GND",      ""),
    RpiHeaderPinMeta(40, 21, "GPIO 21 (PCM_DOUT)",    "GPIO_OUT", "DO_7")
];

struct RpiHalState {
    bool      initialized = false;
    string    rpi_mode = "SIMULATED"; // HARDWARE_GPIOCHIP, HARDWARE_GPIOMEM, HARDWARE_SYSFS, SIMULATED
    string    board_model = "Raspberry Pi 5 Model B Rev 1.0 (Simulated 40-Pin J8)";
    string    chip_dev = "/dev/gpiochip4";
    string    chip_label = "pinctrl-rp1";
    uint      chip_lines = 54;
    int       chip_fd = -1;
    int       gpiomem_fd = -1;
    int       i2c1_fd = -1;
    bool      i2c1_bus_present = false;
    bool      ads1115_online = false;
    bool      ad5593r_online = false;
    string    pwm_chip_path = "/sys/class/pwm/pwmchip0";
    bool      pwm_hw_online = false;
    double[2] pwm_duty_pct = [0.0, 0.0];
    double    soc_temp_c = 42.5;
    int[28]   bcm_line_fd = [
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
    ];
    uint[28]  bcm_flags;
    ubyte[28] bcm_state;
    int[28]   bcm_mode_code;
    int[28]   bcm_di_idx;
    int[28]   bcm_do_idx;
    int       w1_sensor_count = 2;
    string[4] w1_sensor_ids = ["28-01204f8a9c01", "28-01204f8a9c02", "", ""];
    double[4] w1_temp_f = [68.5, 124.2, 0.0, 0.0];
    double[4] i2c_adc_v = [3.30, 2.50, 1.65, 0.85];
    ulong     last_thermal_poll_ns = 0;
    ulong     last_i2c_poll_ns = 0;
}

__gshared RpiHalState g_rpi;
__gshared bool g_rpi_w1_thread_started = false;
__gshared ubyte[64] g_rpi_bcm_cfg; // legacy sysfs fallback cache

string rpiModeCodeToString(int code) nothrow @nogc {
    switch (code) {
        case RPI_PIN_MODE_IN_PULLUP:   return "IN_PULLUP";
        case RPI_PIN_MODE_IN_PULLDOWN: return "IN_PULLDOWN";
        case RPI_PIN_MODE_IN_FLOAT:    return "IN_FLOAT";
        case RPI_PIN_MODE_OUT:         return "OUT";
        case RPI_PIN_MODE_ALT_I2C:     return "ALT_I2C";
        default:                       return "IN_PULLUP";
    }
}

int rpiParseModeString(const(char)[] raw) nothrow @nogc {
    if (raw.length == 0) return RPI_PIN_MODE_IN_PULLUP;
    // Match OUT / OUTPUT / DigitalOut
    if (raw.length >= 3 && (raw[0] == 'O' || raw[0] == 'o') && (raw[1] == 'U' || raw[1] == 'u')) {
        return RPI_PIN_MODE_OUT;
    }
    if (raw.length >= 10 && (raw[7] == 'O' || raw[7] == 'o')) {
        return RPI_PIN_MODE_OUT;
    }
    // Match IN_PULLDOWN / PULLDOWN / IN_PD
    for (size_t i = 0; i + 1 < raw.length; i++) {
        if ((raw[i] == 'D' || raw[i] == 'd') && (raw[i + 1] == 'O' || raw[i + 1] == 'o')) {
            return RPI_PIN_MODE_IN_PULLDOWN;
        }
        if ((raw[i] == 'P' || raw[i] == 'p') && (raw[i + 1] == 'D' || raw[i + 1] == 'd')) {
            return RPI_PIN_MODE_IN_PULLDOWN;
        }
        if ((raw[i] == 'F' || raw[i] == 'f') && (raw[i + 1] == 'L' || raw[i + 1] == 'l')) {
            return RPI_PIN_MODE_IN_FLOAT;
        }
    }
    return RPI_PIN_MODE_IN_PULLUP;
}

uint rpiModeCodeToIoctlFlags(int modeCode) nothrow @nogc {
    if (modeCode == RPI_PIN_MODE_OUT) {
        return GPIOHANDLE_REQUEST_OUTPUT;
    }
    if (modeCode == RPI_PIN_MODE_IN_PULLDOWN) {
        return GPIOHANDLE_REQUEST_INPUT | GPIOHANDLE_REQUEST_BIAS_PULL_DOWN;
    }
    if (modeCode == RPI_PIN_MODE_IN_FLOAT) {
        return GPIOHANDLE_REQUEST_INPUT | GPIOHANDLE_REQUEST_BIAS_DISABLE;
    }
    return GPIOHANDLE_REQUEST_INPUT | GPIOHANDLE_REQUEST_BIAS_PULL_UP;
}

void closeAllRpiFdsLocked() nothrow @nogc {
    for (int bcm = 0; bcm < 28; bcm++) {
        if (g_rpi.bcm_line_fd[bcm] >= 0) {
            close(g_rpi.bcm_line_fd[bcm]);
            g_rpi.bcm_line_fd[bcm] = -1;
        }
    }
    if (g_rpi.chip_fd >= 0) {
        close(g_rpi.chip_fd);
        g_rpi.chip_fd = -1;
    }
    if (g_rpi.gpiomem_fd >= 0) {
        close(g_rpi.gpiomem_fd);
        g_rpi.gpiomem_fd = -1;
    }
    if (g_rpi.i2c1_fd >= 0) {
        close(g_rpi.i2c1_fd);
        g_rpi.i2c1_fd = -1;
    }
    g_rpi_bcm_cfg[] = 0;
}

bool rpiEnsureSysfsBcmPinConfigured(int bcmPin, bool isOutput) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28) return false;
    if (core.sys.posix.unistd.access("/sys/class/gpio/export\0".ptr, F_OK) != 0) {
        return false;
    }
    ubyte targetMode = isOutput ? 2 : 1;
    if (g_rpi_bcm_cfg[bcmPin] == targetMode) return true;

    char[96] dirPath;
    snprintf(dirPath.ptr, dirPath.sizeof, "/sys/class/gpio/gpio%d/direction", bcmPin);
    if (core.sys.posix.unistd.access(dirPath.ptr, F_OK) != 0) {
        char[16] pinStr;
        snprintf(pinStr.ptr, pinStr.sizeof, "%d\n", bcmPin);
        lat7212WriteSysfsStr("/sys/class/gpio/export\0".ptr, pinStr.ptr);
    }
    if (lat7212WriteSysfsStr(dirPath.ptr, isOutput ? "out\n\0".ptr : "in\n\0".ptr)) {
        g_rpi_bcm_cfg[bcmPin] = targetMode;
        return true;
    }
    return false;
}

bool rpiConfigureBcmPinLocked(int bcmPin, int modeCode, int defaultVal) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28) return false;
    g_rpi.bcm_mode_code[bcmPin] = modeCode;
    if (modeCode == RPI_PIN_MODE_ALT_I2C) {
        if (g_rpi.bcm_line_fd[bcmPin] >= 0) {
            close(g_rpi.bcm_line_fd[bcmPin]);
            g_rpi.bcm_line_fd[bcmPin] = -1;
        }
        g_rpi.bcm_state[bcmPin] = 1;
        return true;
    }

    uint reqFlags = rpiModeCodeToIoctlFlags(modeCode);
    g_rpi.bcm_flags[bcmPin] = reqFlags;

    if (g_rpi.chip_fd >= 0) {
        int curFd = g_rpi.bcm_line_fd[bcmPin];
        if (curFd >= 0) {
            LinuxGpioHandleConfig cfg;
            memset(&cfg, 0, cfg.sizeof);
            cfg.flags = reqFlags;
            cfg.default_values[0] = defaultVal != 0 ? 1 : 0;
            int rc = ioctl(curFd, GPIOHANDLE_SET_CONFIG_IOCTL, &cfg);
            if (rc < 0) rc = ioctl(curFd, GPIOHANDLE_SET_CONFIG_SHORT, &cfg);
            if (rc == 0) {
                if (modeCode == RPI_PIN_MODE_OUT) {
                    g_rpi.bcm_state[bcmPin] = defaultVal != 0 ? 1 : 0;
                }
                return true;
            }
            close(curFd);
            g_rpi.bcm_line_fd[bcmPin] = -1;
        }

        LinuxGpioHandleRequest req;
        memset(&req, 0, req.sizeof);
        req.lineoffsets[0] = cast(uint)bcmPin;
        req.flags = reqFlags;
        req.default_values[0] = defaultVal != 0 ? 1 : 0;
        snprintf(req.consumer_label.ptr, req.consumer_label.sizeof, "mech_bcm_%d", bcmPin);
        req.lines = 1;
        req.fd = -1;

        int rc = ioctl(g_rpi.chip_fd, GPIO_GET_LINEHANDLE_IOCTL, &req);
        if (rc < 0) rc = ioctl(g_rpi.chip_fd, GPIO_GET_LINEHANDLE_IOCTL_SHORT, &req);
        if (rc < 0 || req.fd < 0) {
            // Kernel < 5.5 fallback without bias flags
            req.flags = (modeCode == RPI_PIN_MODE_OUT) ? GPIOHANDLE_REQUEST_OUTPUT : GPIOHANDLE_REQUEST_INPUT;
            req.fd = -1;
            rc = ioctl(g_rpi.chip_fd, GPIO_GET_LINEHANDLE_IOCTL, &req);
            if (rc < 0) rc = ioctl(g_rpi.chip_fd, GPIO_GET_LINEHANDLE_IOCTL_SHORT, &req);
        }
        if (rc == 0 && req.fd >= 0) {
            setFdCloexec(req.fd);
            g_rpi.bcm_line_fd[bcmPin] = req.fd;
            if (modeCode == RPI_PIN_MODE_OUT) {
                g_rpi.bcm_state[bcmPin] = defaultVal != 0 ? 1 : 0;
            }
            return true;
        }
    }

    if (g_rpi.rpi_mode == "HARDWARE_SYSFS") {
        rpiEnsureSysfsBcmPinConfigured(bcmPin, modeCode == RPI_PIN_MODE_OUT);
    }

    if (modeCode == RPI_PIN_MODE_OUT) {
        g_rpi.bcm_state[bcmPin] = defaultVal != 0 ? 1 : 0;
    } else if (modeCode == RPI_PIN_MODE_IN_PULLUP) {
        g_rpi.bcm_state[bcmPin] = 1;
    } else if (modeCode == RPI_PIN_MODE_IN_PULLDOWN) {
        g_rpi.bcm_state[bcmPin] = 0;
    }
    return true;
}

void rpiWriteBcmPin(int bcmPin, int state) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28) return;
    if (halCanI2cSimActive()) {
        atomicOp!"+="(g_sim_suppressed_gpio_tx, 1UL);
        return;
    }
    ubyte desired = state != 0 ? 1 : 0;
    if (g_rpi.bcm_mode_code[bcmPin] != RPI_PIN_MODE_OUT) {
        rpiConfigureBcmPinLocked(bcmPin, RPI_PIN_MODE_OUT, desired);
    }
    int lineFd = g_rpi.bcm_line_fd[bcmPin];
    if (lineFd >= 0) {
        LinuxGpioHandleData data;
        memset(&data, 0, data.sizeof);
        data.values[0] = desired;
        int rc = ioctl(lineFd, GPIOHANDLE_SET_LINE_VALUES_IOCTL, &data);
        if (rc < 0) ioctl(lineFd, GPIOHANDLE_SET_LINE_VALUES_SHORT, &data);
    } else if (g_rpi.rpi_mode == "HARDWARE_SYSFS") {
        if (rpiEnsureSysfsBcmPinConfigured(bcmPin, true)) {
            char[96] valPath;
            snprintf(valPath.ptr, valPath.sizeof, "/sys/class/gpio/gpio%d/value", bcmPin);
            lat7212WriteSysfsStr(valPath.ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
        }
    }
    g_rpi.bcm_state[bcmPin] = desired;
}

int rpiReadBcmPin(int bcmPin, int fallbackState) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28) return fallbackState;
    int lineFd = g_rpi.bcm_line_fd[bcmPin];
    if (lineFd >= 0) {
        LinuxGpioHandleData data;
        memset(&data, 0, data.sizeof);
        int rc = ioctl(lineFd, GPIOHANDLE_GET_LINE_VALUES_IOCTL, &data);
        if (rc < 0) rc = ioctl(lineFd, GPIOHANDLE_GET_LINE_VALUES_SHORT, &data);
        if (rc == 0) {
            ubyte v = data.values[0] != 0 ? 1 : 0;
            g_rpi.bcm_state[bcmPin] = v;
            return v;
        }
    } else if (g_rpi.rpi_mode == "HARDWARE_SYSFS") {
        if (rpiEnsureSysfsBcmPinConfigured(bcmPin, false)) {
            char[96] valPath;
            snprintf(valPath.ptr, valPath.sizeof, "/sys/class/gpio/gpio%d/value", bcmPin);
            long v = lat7212ReadSysfsLong(valPath.ptr, -1);
            if (v >= 0) {
                ubyte b = v != 0 ? 1 : 0;
                g_rpi.bcm_state[bcmPin] = b;
                return b;
            }
        }
    }
    return g_rpi.bcm_state[bcmPin];
}

void rpiApplyHardwarePwmDuty(int ch, double dutyPct) nothrow @nogc {
    if (ch < 0 || ch >= 2) return;
    if (halCanI2cSimActive()) {
        atomicOp!"+="(g_sim_suppressed_gpio_tx, 1UL);
        return;
    }
    double clamped = isNaN(dutyPct) ? 0.0 : dutyPct;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    g_rpi.pwm_duty_pct[ch] = clamped;
    if (!g_rpi.pwm_hw_online || g_rpi.pwm_chip_path.length == 0) return;

    // 1 kHz default PWM period = 1,000,000 ns
    enum long PERIOD_NS = 1_000_000L;
    long dutyNs = cast(long)((clamped / 100.0) * cast(double)PERIOD_NS + 0.5);
    if (dutyNs < 0) dutyNs = 0;
    if (dutyNs > PERIOD_NS) dutyNs = PERIOD_NS;

    char[160] pathBuf;
    char[32] valBuf;
    size_t cpLen = g_rpi.pwm_chip_path.length < 96 ? g_rpi.pwm_chip_path.length : 96;
    char[100] chipZ = 0;
    memcpy(chipZ.ptr, g_rpi.pwm_chip_path.ptr, cpLen);
    chipZ[cpLen] = 0;

    snprintf(pathBuf.ptr, pathBuf.sizeof, "%s/pwm%d/period", chipZ.ptr, ch);
    if (core.sys.posix.unistd.access(pathBuf.ptr, F_OK) != 0) {
        char[160] expPath;
        snprintf(expPath.ptr, expPath.sizeof, "%s/export", chipZ.ptr);
        snprintf(valBuf.ptr, valBuf.sizeof, "%d\n", ch);
        lat7212WriteSysfsStr(expPath.ptr, valBuf.ptr);
    }
    snprintf(valBuf.ptr, valBuf.sizeof, "%lld\n", PERIOD_NS);
    lat7212WriteSysfsStr(pathBuf.ptr, valBuf.ptr);

    snprintf(pathBuf.ptr, pathBuf.sizeof, "%s/pwm%d/duty_cycle", chipZ.ptr, ch);
    snprintf(valBuf.ptr, valBuf.sizeof, "%lld\n", dutyNs);
    lat7212WriteSysfsStr(pathBuf.ptr, valBuf.ptr);

    snprintf(pathBuf.ptr, pathBuf.sizeof, "%s/pwm%d/enable", chipZ.ptr, ch);
    lat7212WriteSysfsStr(pathBuf.ptr, dutyNs > 0 ? "1\n\0".ptr : "0\n\0".ptr);
}

enum uint I2C_SLAVE_FORCE = 0x0706U;

void ensureHalMutex() {
    if (g_hal_mutex is null) g_hal_mutex = newPiMutex();
}

void rpiPollI2c1AnalogLocked() nothrow @nogc {
    if (g_rpi.i2c1_fd < 0) return;
    if (g_rpi.ads1115_online) {
        // Read 4 single-ended channels on ADS1115 (0x48) if present
        if (ioctl(g_rpi.i2c1_fd, I2C_SLAVE_FORCE, 0x48) == 0) {
            for (int ch = 0; ch < 4; ch++) {
                // Config register 0x01: OS=1, MUX=100+ch (AIN0..3 vs GND), PGA=001 (+/-4.096V), MODE=1 (single), DR=100 (128SPS)
                ushort cfg = cast(ushort)(0xC183U | ((ch & 3) << 12));
                ubyte[3] tx = [0x01, cast(ubyte)(cfg >> 8), cast(ubyte)(cfg & 0xFF)];
                if (core.sys.posix.unistd.write(g_rpi.i2c1_fd, tx.ptr, 3) == 3) {
                    ubyte reg0 = 0x00;
                    if (core.sys.posix.unistd.write(g_rpi.i2c1_fd, &reg0, 1) == 1) {
                        ubyte[2] rx = 0;
                        if (core.sys.posix.unistd.read(g_rpi.i2c1_fd, rx.ptr, 2) == 2) {
                            short raw = cast(short)((cast(ushort)rx[0] << 8) | rx[1]);
                            if (raw < 0) raw = 0;
                            double volts = (cast(double)raw / 32767.0) * 4.096;
                            g_rpi.i2c_adc_v[ch] = volts;
                        }
                    }
                }
            }
        }
    }
}

void startRpiOneWireThread() {
    if (g_rpi_w1_thread_started) return;
    g_rpi_w1_thread_started = true;
    auto thr = new Thread({
        while (true) {
            try {
                if (g_hal_initialized && g_hal_io_mode == "RPI_GPIO") {
                    string w1Dir = "/sys/bus/w1/devices";
                    if (exists(w1Dir) && isDir(w1Dir)) {
                        string[] foundIds;
                        double[] foundTempsF;
                        foreach (de; dirEntries(w1Dir, "28-*", SpanMode.shallow)) {
                            if (foundIds.length >= 4) break;
                            string id = baseName(de.name);
                            string slavePath = buildPath(de.name, "w1_slave");
                            if (exists(slavePath)) {
                                string txt = readText(slavePath);
                                if (txt.indexOf("YES") >= 0) {
                                    auto tIdx = txt.indexOf("t=");
                                    if (tIdx >= 0) {
                                        string milliStr = txt[tIdx + 2 .. $].strip();
                                        try {
                                            double cVal = to!double(milliStr) / 1000.0;
                                            double fVal = (cVal * 9.0 / 5.0) + 32.0;
                                            foundIds ~= id;
                                            foundTempsF ~= fVal;
                                        } catch (Exception) {}
                                    }
                                }
                            }
                        }
                        long rpiMc = lat7212ReadSysfsLong("/sys/class/thermal/thermal_zone0/temp\0".ptr, -1);
                        if (rpiMc > 0 && g_hal_mutex !is null) {
                            synchronized (g_hal_mutex) {
                                g_rpi.soc_temp_c = cast(double)rpiMc / 1000.0;
                            }
                        }
                        if (foundIds.length > 0 && g_hal_mutex !is null) {
                            synchronized (g_hal_mutex) {
                                g_rpi.w1_sensor_count = cast(int)foundIds.length;
                                for (int i = 0; i < 4; i++) {
                                    if (i < cast(int)foundIds.length) {
                                        g_rpi.w1_sensor_ids[i] = foundIds[i];
                                        g_rpi.w1_temp_f[i] = foundTempsF[i];
                                        if (g_mech_shm !is null) {
                                            g_mech_shm.header.ai_val[1 + i] = foundTempsF[i];
                                        }
                                    } else {
                                        g_rpi.w1_sensor_ids[i] = "";
                                        g_rpi.w1_temp_f[i] = 0.0;
                                    }
                                }
                            }
                        }
                    }
                }
            } catch (Throwable) {}
            try { Thread.sleep(2000.msecs); } catch (Throwable) {}
        }
    });
    thr.isDaemon = true;
    thr.start();
}

void discoverRpiHardware(bool resetDefaults = true) {
    ensureHalMutex();
    synchronized (g_hal_mutex) {
        closeAllRpiFdsLocked();

        if (resetDefaults) {
            for (int b = 0; b < 28; b++) {
                g_rpi.bcm_di_idx[b] = -1;
                g_rpi.bcm_do_idx[b] = -1;
                g_rpi.bcm_mode_code[b] = RPI_PIN_MODE_IN_PULLUP;
                g_rpi.bcm_state[b] = 1;
            }
            g_rpi.bcm_mode_code[2] = RPI_PIN_MODE_ALT_I2C;
            g_rpi.bcm_mode_code[3] = RPI_PIN_MODE_ALT_I2C;
            for (int i = 0; i < 14; i++) {
                int bcm = RPI_DEFAULT_DI_BCM[i];
                g_rpi.bcm_di_idx[bcm] = i;
                g_rpi.bcm_mode_code[bcm] = (i < 4) ? RPI_PIN_MODE_IN_PULLUP : RPI_PIN_MODE_IN_PULLDOWN;
                g_rpi.bcm_state[bcm] = (i < 4) ? 1 : 0;
            }
            for (int i = 0; i < 10; i++) {
                int bcm = RPI_DEFAULT_DO_BCM[i];
                g_rpi.bcm_do_idx[bcm] = i;
                g_rpi.bcm_mode_code[bcm] = RPI_PIN_MODE_OUT;
                g_rpi.bcm_state[bcm] = 0;
            }
            g_rpi.pwm_duty_pct[0] = 0.0;
            g_rpi.pwm_duty_pct[1] = 0.0;
            g_rpi.w1_sensor_count = 2;
            g_rpi.w1_sensor_ids = ["28-01204f8a9c01", "28-01204f8a9c02", "", ""];
            g_rpi.w1_temp_f = [68.5, 124.2, 0.0, 0.0];
            g_rpi.i2c_adc_v = [3.30, 2.50, 1.65, 0.85];
        }

        // 1. Identify Raspberry Pi board model from /proc/device-tree/model
        string dtModel = readSysFileTrim("/proc/device-tree/model", "");
        bool isRealPi = (dtModel.toLower().indexOf("raspberry pi") >= 0);
        if (isRealPi) {
            g_rpi.board_model = dtModel;
        } else {
            g_rpi.board_model = "Raspberry Pi 5 Model B Rev 1.0 (Simulated 40-Pin J8)";
        }

        // 2. Scan /dev/gpiochip0..8 with GPIO_GET_CHIPINFO_IOCTL (0x8044B401 / 0xB401)
        int matchedFd = -1;
        string matchedDev = "";
        string matchedLabel = "";
        uint matchedLines = 0;

        for (int c = 0; c <= 8; c++) {
            string devPath = format("/dev/gpiochip%d", c);
            int fd = open(devPath.toStringz(), O_RDONLY | O_NONBLOCK | LINUX_O_CLOEXEC);
            if (fd < 0) fd = open(devPath.toStringz(), O_RDWR | O_NONBLOCK | LINUX_O_CLOEXEC);
            if (fd < 0) continue;

            LinuxGpioChipInfo cinfo;
            memset(&cinfo, 0, cinfo.sizeof);
            int rc = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL, &cinfo);
            if (rc < 0) rc = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL_SHORT, &cinfo);
            if (rc == 0) {
                string lbl = fromStringz(cinfo.label.ptr).idup.strip();
                string lblLow = lbl.toLower();
                if (lblLow.indexOf("pinctrl-rp1") >= 0 ||
                    lblLow.indexOf("pinctrl-bcm2711") >= 0 ||
                    lblLow.indexOf("pinctrl-bcm2835") >= 0 ||
                    lblLow.indexOf("brcm,bcm") >= 0 ||
                    (isRealPi && matchedFd < 0 && cinfo.lines >= 28)) {
                    matchedFd = fd;
                    matchedDev = devPath;
                    matchedLabel = lbl.length ? lbl : "gpiochip";
                    matchedLines = cinfo.lines;
                    break;
                }
            }
            close(fd);
        }

        if (matchedFd >= 0) {
            setFdCloexec(matchedFd);
            g_rpi.chip_fd = matchedFd;
            g_rpi.chip_dev = matchedDev;
            g_rpi.chip_label = matchedLabel;
            g_rpi.chip_lines = matchedLines;
            g_rpi.rpi_mode = "HARDWARE_GPIOCHIP";
        } else if (exists("/dev/gpiomem")) {
            int gmFd = open("/dev/gpiomem\0".ptr, O_RDWR | O_SYNC | LINUX_O_CLOEXEC);
            if (gmFd >= 0) {
                setFdCloexec(gmFd);
                g_rpi.gpiomem_fd = gmFd;
                g_rpi.chip_dev = "/dev/gpiomem";
                g_rpi.chip_label = "bcm2835-gpiomem";
                g_rpi.chip_lines = 54;
                g_rpi.rpi_mode = "HARDWARE_GPIOMEM";
            }
        } else if (isRealPi && exists("/sys/class/gpio/export")) {
            g_rpi.chip_dev = "/sys/class/gpio";
            g_rpi.chip_label = "sysfs-gpio";
            g_rpi.chip_lines = 54;
            g_rpi.rpi_mode = "HARDWARE_SYSFS";
        } else {
            g_rpi.chip_dev = "/dev/gpiochip4 (sim)";
            g_rpi.chip_label = "pinctrl-rp1 (Simulated)";
            g_rpi.chip_lines = 54;
            g_rpi.rpi_mode = "SIMULATED";
        }

        // 3. Configure all 26 usable BCM pins (BCM 0..27)
        for (int bcm = 0; bcm < 28; bcm++) {
            rpiConfigureBcmPinLocked(bcm, g_rpi.bcm_mode_code[bcm], g_rpi.bcm_state[bcm]);
        }

        // 4. Probe /dev/i2c-1 (BCM 2 SDA / BCM 3 SCL) for ADS1115 (0x48) & AD5593R (0x10/0x11)
        g_rpi.i2c1_bus_present = exists("/dev/i2c-1");
        g_rpi.ads1115_online = false;
        g_rpi.ad5593r_online = false;
        if (isRealPi && g_rpi.i2c1_bus_present) {
            int iFd = open("/dev/i2c-1\0".ptr, O_RDWR | O_NONBLOCK | LINUX_O_CLOEXEC);
            if (iFd >= 0) {
                setFdCloexec(iFd);
                g_rpi.i2c1_fd = iFd;
                if (ioctl(iFd, I2C_SLAVE_FORCE, 0x48) == 0) {
                    ubyte reg0 = 0x00;
                    if (core.sys.posix.unistd.write(iFd, &reg0, 1) == 1) {
                        g_rpi.ads1115_online = true;
                    }
                }
                if (ioctl(iFd, I2C_SLAVE_FORCE, 0x10) == 0) {
                    ubyte reg0 = 0x00;
                    if (core.sys.posix.unistd.write(iFd, &reg0, 1) == 1) {
                        g_rpi.ad5593r_online = true;
                    }
                }
            }
        }

        // 5. Probe /sys/class/pwm/pwmchip* for Hardware PWM
        g_rpi.pwm_hw_online = false;
        g_rpi.pwm_chip_path = "/sys/class/pwm/pwmchip0";
        try {
            if (exists("/sys/class/pwm") && isDir("/sys/class/pwm")) {
                foreach (de; dirEntries("/sys/class/pwm", "pwmchip*", SpanMode.shallow)) {
                    g_rpi.pwm_chip_path = de.name;
                    g_rpi.pwm_hw_online = true;
                    break;
                }
            }
        } catch (Exception) {}

        // 6. Read initial SoC core temperature (/sys/class/thermal/thermal_zone0/temp)
        long mc = lat7212ReadSysfsLong("/sys/class/thermal/thermal_zone0/temp\0".ptr, -1);
        if (mc > 0) {
            g_rpi.soc_temp_c = cast(double)mc / 1000.0;
        } else {
            g_rpi.soc_temp_c = 42.5;
        }

        g_rpi.initialized = true;
    }
    startRpiOneWireThread();
}

void rpiCyclicExchange() nothrow @nogc {
    if (g_mech_shm is null) return;
    ulong nowNs = monotonicNs();

    // 1. Sync DO_0..DO_9 -> BCM output pins
    for (int bcm = 0; bcm < 28; bcm++) {
        int doIdx = g_rpi.bcm_do_idx[bcm];
        if (doIdx >= 0 && doIdx < 64 && g_rpi.bcm_mode_code[bcm] == RPI_PIN_MODE_OUT) {
            int desired = g_mech_shm.header.do_state[doIdx] != 0 ? 1 : 0;
            if (desired != g_rpi.bcm_state[bcm] || g_rpi.bcm_line_fd[bcm] >= 0) {
                rpiWriteBcmPin(bcm, desired);
            }
        }
    }

    // 2. Sync BCM input pins -> DI_0..DI_13
    for (int bcm = 0; bcm < 28; bcm++) {
        int diIdx = g_rpi.bcm_di_idx[bcm];
        if (diIdx >= 0 && diIdx < 64 && g_rpi.bcm_mode_code[bcm] != RPI_PIN_MODE_OUT) {
            int st = rpiReadBcmPin(bcm, g_rpi.bcm_state[bcm]);
            g_mech_shm.header.di_state[diIdx] = st != 0 ? 1 : 0;
        }
    }

    // 3. Publish cached Pi SoC thermal -> AI_0 (°C) (updated asynchronously by 0.5 Hz background thread)
    g_mech_shm.header.ai_val[0] = g_rpi.soc_temp_c;

    // 4. Sync 1-Wire DS18B20 temperatures -> AI_1..4 (°F)
    for (int s = 0; s < 4; s++) {
        g_mech_shm.header.ai_val[1 + s] = g_rpi.w1_temp_f[s];
    }

    // 5. Poll I2C-1 ADS1115/AD5593R every 250 ms -> AI_5..8 (V)
    if (g_rpi.i2c1_fd >= 0 && (g_rpi.last_i2c_poll_ns == 0 || (nowNs > g_rpi.last_i2c_poll_ns && (nowNs - g_rpi.last_i2c_poll_ns) >= 250_000_000UL))) {
        g_rpi.last_i2c_poll_ns = nowNs;
        rpiPollI2c1AnalogLocked();
    }
    for (int a = 0; a < 4; a++) {
        g_mech_shm.header.ai_val[5 + a] = g_rpi.i2c_adc_v[a];
    }

    // 6. Sync AO_0..1 -> Hardware PWM duty cycle (0-100%)
    for (int p = 0; p < 2; p++) {
        double desiredPct = g_mech_shm.header.ao_val[p];
        if (desiredPct != g_rpi.pwm_duty_pct[p]) {
            rpiApplyHardwarePwmDuty(p, desiredPct);
        }
    }
}

void rpiForceSafeOffLocked() nothrow @nogc {
    for (int bcm = 0; bcm < 28; bcm++) {
        if (g_rpi.bcm_mode_code[bcm] == RPI_PIN_MODE_OUT || g_rpi.bcm_do_idx[bcm] >= 0) {
            rpiWriteBcmPin(bcm, 0);
        }
    }
    rpiApplyHardwarePwmDuty(0, 0.0);
    rpiApplyHardwarePwmDuty(1, 0.0);
    if (g_mech_shm !is null) {
        g_mech_shm.header.ao_val[0] = 0.0;
        g_mech_shm.header.ao_val[1] = 0.0;
    }
}

// =========================================================================
// DLANG SDK EXTERN(C) HOOKS FOR RASPBERRY PI 40-PIN HEADER (hal.rpi*)
// =========================================================================

export extern(C) int mech_hal_rpi_read(int bcmPin) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28) return 0;
    return rpiReadBcmPin(bcmPin, g_rpi.bcm_state[bcmPin]);
}

export extern(C) void mech_hal_rpi_write(int bcmPin, int state) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28 || g_hal_outputs_safe_locked) return;
    int desired = state != 0 ? 1 : 0;
    rpiWriteBcmPin(bcmPin, desired);
    int doIdx = g_rpi.bcm_do_idx[bcmPin];
    if (doIdx >= 0 && doIdx < 64 && g_mech_shm !is null) {
        g_mech_shm.header.do_state[doIdx] = desired;
        atomicOp!"|="(g_hal_do_dirty_mask, (1UL << doIdx));
    }
    int diIdx = g_rpi.bcm_di_idx[bcmPin];
    if (diIdx >= 0 && diIdx < 64 && g_mech_shm !is null) {
        g_mech_shm.header.di_state[diIdx] = desired;
    }
}

export extern(C) int mech_hal_rpi_mode(int bcmPin, const(char)* modePtr) nothrow @nogc {
    if (bcmPin < 0 || bcmPin >= 28 || modePtr is null) return -1;
    size_t len = strlen(modePtr);
    int modeCode = rpiParseModeString(modePtr[0 .. len]);
    rpiConfigureBcmPinLocked(bcmPin, modeCode, g_rpi.bcm_state[bcmPin]);
    return modeCode;
}

export extern(C) void mech_hal_rpi_pwm(int channel, double dutyPct) nothrow @nogc {
    if (channel < 0 || channel >= 2 || g_hal_outputs_safe_locked) return;
    double clamped = isNaN(dutyPct) ? 0.0 : dutyPct;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    rpiApplyHardwarePwmDuty(channel, clamped);
    if (g_mech_shm !is null) {
        g_mech_shm.header.ao_val[channel] = clamped;
        atomicOp!"|="(g_hal_ao_dirty_mask, (1U << channel));
    }
}

export extern(C) double mech_hal_rpi_temp_f(int sensorIdx) nothrow @nogc {
    if (sensorIdx < 0 || sensorIdx >= 4) return 0.0;
    if (g_mech_shm !is null) {
        double v = g_mech_shm.header.ai_val[1 + sensorIdx];
        if (!isNaN(v) && v != 0.0) return v;
    }
    return g_rpi.w1_temp_f[sensorIdx];
}

export extern(C) int mech_rpi_read(int bcmPin) nothrow @nogc { return mech_hal_rpi_read(bcmPin); }
export extern(C) void mech_rpi_write(int bcmPin, int state) nothrow @nogc { mech_hal_rpi_write(bcmPin, state); }
export extern(C) int mech_rpi_mode(int bcmPin, const(char)* modePtr) nothrow @nogc { return mech_hal_rpi_mode(bcmPin, modePtr); }
export extern(C) void mech_rpi_pwm(int channel, double dutyPct) nothrow @nogc { mech_hal_rpi_pwm(channel, dutyPct); }
export extern(C) double mech_rpi_temp_f(int sensorIdx) nothrow @nogc { return mech_hal_rpi_temp_f(sensorIdx); }

JSONValue buildRpiStatusJson() {
    JSONValue j = parseJSON("{}");
    ensureHalMutex();
    synchronized (g_hal_mutex) {
        j["initialized"] = JSONValue(g_rpi.initialized);
        j["rpi_mode"] = JSONValue(g_rpi.rpi_mode);
        j["board_model"] = JSONValue(g_rpi.board_model);
        j["chip_dev"] = JSONValue(g_rpi.chip_dev);
        j["chip_label"] = JSONValue(g_rpi.chip_label);
        j["chip_lines"] = JSONValue(cast(long)g_rpi.chip_lines);
        j["soc_temp_c"] = JSONValue(g_rpi.soc_temp_c);
        j["soc_temp_f"] = JSONValue((g_rpi.soc_temp_c * 9.0 / 5.0) + 32.0);
        j["i2c1_bus_present"] = JSONValue(g_rpi.i2c1_bus_present);
        j["ads1115_online"] = JSONValue(g_rpi.ads1115_online);
        j["ad5593r_online"] = JSONValue(g_rpi.ad5593r_online);
        j["pwm_chip_path"] = JSONValue(g_rpi.pwm_chip_path);
        j["pwm_hw_online"] = JSONValue(g_rpi.pwm_hw_online);

        JSONValue[] pwmArr;
        for (int p = 0; p < 2; p++) {
            JSONValue pj = parseJSON("{}");
            pj["channel"] = JSONValue(p);
            pj["ao_point"] = JSONValue(format("AO_%d", p));
            pj["bcm_pin"] = JSONValue(p == 0 ? 12 : 13);
            pj["phys_pin"] = JSONValue(p == 0 ? 32 : 33);
            pj["duty_pct"] = JSONValue(g_rpi.pwm_duty_pct[p]);
            pwmArr ~= pj;
        }
        j["pwm_channels"] = JSONValue(pwmArr);

        JSONValue[] w1Arr;
        for (int s = 0; s < 4; s++) {
            JSONValue sj = parseJSON("{}");
            sj["index"] = JSONValue(s);
            sj["ai_point"] = JSONValue(format("AI_%d", 1 + s));
            sj["sensor_id"] = JSONValue(g_rpi.w1_sensor_ids[s]);
            sj["online"] = JSONValue(g_rpi.w1_sensor_ids[s].length > 0);
            sj["temp_f"] = JSONValue(g_rpi.w1_temp_f[s]);
            sj["temp_c"] = JSONValue(g_rpi.w1_sensor_ids[s].length > 0 ? ((g_rpi.w1_temp_f[s] - 32.0) * 5.0 / 9.0) : 0.0);
            w1Arr ~= sj;
        }
        j["w1_sensors"] = JSONValue(w1Arr);

        JSONValue[] i2cArr;
        for (int a = 0; a < 4; a++) {
            JSONValue aj = parseJSON("{}");
            aj["channel"] = JSONValue(a);
            aj["ai_point"] = JSONValue(format("AI_%d", 5 + a));
            aj["volts"] = JSONValue(g_rpi.i2c_adc_v[a]);
            i2cArr ~= aj;
        }
        j["i2c_adc"] = JSONValue(i2cArr);

        JSONValue[] pinsArr;
        foreach (ref meta; RPI_HEADER_40_TABLE) {
            JSONValue pj = parseJSON("{}");
            pj["phys_pin"] = JSONValue(meta.phys_pin);
            pj["bcm_pin"] = JSONValue(meta.bcm_pin);
            pj["name"] = JSONValue(meta.name);
            int bcm = meta.bcm_pin;
            if (bcm >= 0 && bcm < 28) {
                int mCode = g_rpi.bcm_mode_code[bcm];
                string mStr = rpiModeCodeToString(mCode);
                int st = g_rpi.bcm_state[bcm] != 0 ? 1 : 0;
                int diIdx = g_rpi.bcm_di_idx[bcm];
                int doIdx = g_rpi.bcm_do_idx[bcm];
                string chName = meta.default_channel;
                if (mCode == RPI_PIN_MODE_OUT && doIdx >= 0) chName = format("DO_%d", doIdx);
                else if (mCode != RPI_PIN_MODE_OUT && diIdx >= 0) chName = format("DI_%d", diIdx);

                string badgeRole = meta.role;
                if (mCode == RPI_PIN_MODE_OUT) badgeRole = "GPIO_OUT";
                else if (mCode == RPI_PIN_MODE_ALT_I2C) badgeRole = "I2C1";
                else if (bcm == 4) badgeRole = "1WIRE";
                else badgeRole = "GPIO_IN";

                pj["role"] = JSONValue(badgeRole);
                pj["mode"] = JSONValue(mStr);
                pj["state"] = JSONValue(st);
                pj["mapped_channel"] = JSONValue(chName);
                pj["di_idx"] = JSONValue(diIdx);
                pj["do_idx"] = JSONValue(doIdx);
                pj["configurable"] = JSONValue(true);
            } else {
                pj["role"] = JSONValue(meta.role);
                pj["mode"] = JSONValue(meta.role);
                pj["state"] = JSONValue(meta.role == "3V3" || meta.role == "5V" ? 1 : 0);
                pj["mapped_channel"] = JSONValue("");
                pj["di_idx"] = JSONValue(-1);
                pj["do_idx"] = JSONValue(-1);
                pj["configurable"] = JSONValue(false);
            }
            pinsArr ~= pj;
        }
        j["pins"] = JSONValue(pinsArr);
    }
    return j;
}

JSONValue setRpiPinFromApi(int bcmPin, int physPin, string newMode, int requestedState, bool hasState, bool toggleState) {
    JSONValue res = parseJSON("{}");
    ensureHalMutex();
    synchronized (g_hal_mutex) {
        int bcm = bcmPin;
        if ((bcm < 0 || bcm >= 28) && physPin >= 1 && physPin <= 40) {
            bcm = RPI_HEADER_40_TABLE[physPin - 1].bcm_pin;
        }
        if (bcm < 0 || bcm >= 28) {
            res["ok"] = JSONValue(false);
            res["error"] = JSONValue("Pin is a fixed power/ground rail and cannot be reconfigured.");
            return res;
        }

        if (newMode.strip().length > 0) {
            string mUp = newMode.strip().toUpper();
            int mCode = RPI_PIN_MODE_IN_PULLUP;
            if (mUp == "ALT_I2C" || mUp == "I2C") mCode = RPI_PIN_MODE_ALT_I2C;
            else mCode = rpiParseModeString(mUp);
            rpiConfigureBcmPinLocked(bcm, mCode, g_rpi.bcm_state[bcm]);

            // Sync corresponding HalIoPoint metadata if mapped
            foreach (ref pt; g_io_points) {
                if (pt.bcm_pin == bcm) {
                    if (mCode == RPI_PIN_MODE_OUT) {
                        pt.direction = "OUT";
                        pt.io_type = "DO";
                        pt.pin_mode = "DigitalOut";
                    } else {
                        pt.direction = "IN";
                        pt.io_type = "DI";
                        pt.pin_mode = "DigitalIn";
                    }
                    pt.updated_at = nowTimeStr();
                    pt.dirty = true;
                }
            }
        }

        int nextState = g_rpi.bcm_state[bcm] != 0 ? 1 : 0;
        if (toggleState) {
            nextState = nextState ? 0 : 1;
        } else if (hasState) {
            nextState = requestedState != 0 ? 1 : 0;
        }

        if (toggleState || hasState) {
            if (g_rpi.bcm_mode_code[bcm] == RPI_PIN_MODE_OUT) {
                rpiWriteBcmPin(bcm, nextState);
            } else {
                // In simulation or input test mode, allow toggling simulated input state
                g_rpi.bcm_state[bcm] = cast(ubyte)nextState;
            }
            int doIdx = g_rpi.bcm_do_idx[bcm];
            if (doIdx >= 0 && doIdx < 64 && g_mech_shm !is null) {
                g_mech_shm.header.do_state[doIdx] = nextState;
                atomicOp!"|="(g_hal_do_dirty_mask, (1UL << doIdx));
            }
            int diIdx = g_rpi.bcm_di_idx[bcm];
            if (diIdx >= 0 && diIdx < 64 && g_mech_shm !is null) {
                g_mech_shm.header.di_state[diIdx] = nextState;
            }
            foreach (ref pt; g_io_points) {
                if (pt.bcm_pin == bcm) {
                    pt.state = nextState;
                    pt.analog_value = nextState ? 1.0 : 0.0;
                    pt.raw_counts = nextState ? 4095 : 0;
                    pt.updated_at = nowTimeStr();
                    pt.dirty = true;
                }
            }
        }

        res["ok"] = JSONValue(true);
        res["bcm_pin"] = JSONValue(bcm);
        res["mode"] = JSONValue(rpiModeCodeToString(g_rpi.bcm_mode_code[bcm]));
        res["state"] = JSONValue(cast(long)g_rpi.bcm_state[bcm]);
    }
    res["rpi"] = buildRpiStatusJson();
    return res;
}


// =========================================================================
// BECKHOFF CX2030 + CX2100-0004 NATIVE CCAT (0x15ec:0x5000) &
// RAW ETHERCAT (0x88A4) SIDE-RAIL ENGINE + 2x16 LCD & 5-WAY NAV JOYSTICK
// =========================================================================

enum int    LINUX_AF_PACKET      = 17;
enum ushort ETH_P_ECAT_HOST      = 0x88A4;

align(1) struct LinuxSockAddrLl {
    ushort   sll_family;
    ushort   sll_protocol;
    int      sll_ifindex;
    ushort   sll_hatype;
    ubyte    sll_pkttype;
    ubyte    sll_halen;
    ubyte[8] sll_addr;
}

struct BeckhoffSlice {
    int    slot;
    string model;
    string desc;
    string bus_type;       // "PSU", "E-BUS", "K-BUS"
    uint   vendor_id = 0x00000002;
    uint   product_code = 0;
    string al_state = "OP"; // "OP", "SAFE-OP", "PRE-OP", "INIT"
    int    di_ch_count = 0;
    int    do_ch_count = 0;
    int    ai_ch_count = 0;
    int    ao_ch_count = 0;
    int    di_shm_start = -1;
    int    do_shm_start = -1;
    int    ai_shm_start = -1;
    int    ao_shm_start = -1;
}

struct BeckhoffCx2030State {
    bool   initialized = false;
    bool   ccat_detected = false;
    string ccat_pci_bdf = "";
    string ccat_bar0 = "";
    string ccat_bar2 = "";
    string ecat_iface = "";
    string ecat_mac = "";
    int    raw_sock_fd = -1;
    int    ecat_ifindex = -1;
    string rail_mode = "SIMULATED"; // "HARDWARE_CCAT" or "SIMULATED"
    char[12] rail_state_buf = "SIM\0\0\0\0\0\0\0\0\0";
    char[17] lcd_line1 = "MECH STUDIO RT  \0";
    char[17] lcd_line2 = "CX2030 OP   004S\0";
    char[17] last_hw_lcd1 = 0;
    char[17] last_hw_lcd2 = 0;
    bool   lcd_backlight = true;
    bool   lcd_custom_override = false;
    int    lcd_auto_page = 0;
    char[16] nav_key_buf = "NONE\0\0\0\0\0\0\0\0\0\0\0\0";
    ulong  nav_key_ts_ns = 0;
    bool   pwr_led = true;
    bool   tc_led = true;
    bool   hdd_led = false;
    bool   fb1_led = true;
    bool   fb2_led = false;
    bool   us24_led = true;
    bool   up24_led = true;
    bool   la_led = true;
    bool   kbus_run_led = true;
    bool   kbus_err_led = false;
    ulong  ecat_tx_frames = 0;
    ulong  ecat_rx_frames = 0;
    ulong  last_lcd_update_ns = 0;
    string last_scan_ts = "";
    BeckhoffSlice[] slices;
}

__gshared BeckhoffCx2030State g_beckhoff;

void beckhoffFormat16(ref char[17] dst, const(char)* src) nothrow @nogc {
    size_t i = 0;
    if (src !is null) {
        while (i < 16 && src[i] != 0 && src[i] != '\r' && src[i] != '\n') {
            dst[i] = src[i];
            i++;
        }
    }
    while (i < 16) {
        dst[i] = ' ';
        i++;
    }
    dst[16] = 0;
}

void beckhoffSetRailStateBuf(const(char)* st) nothrow @nogc {
    memset(g_beckhoff.rail_state_buf.ptr, 0, g_beckhoff.rail_state_buf.sizeof);
    if (st is null) {
        memcpy(g_beckhoff.rail_state_buf.ptr, "SIM\0".ptr, 4);
        return;
    }
    size_t n = strlen(st);
    if (n > 11) n = 11;
    memcpy(g_beckhoff.rail_state_buf.ptr, st, n);
    g_beckhoff.rail_state_buf[n] = 0;
}

void beckhoffFlushLcdHardware() nothrow @nogc {
    bool changed = (strncmp(g_beckhoff.lcd_line1.ptr, g_beckhoff.last_hw_lcd1.ptr, 16) != 0) ||
                   (strncmp(g_beckhoff.lcd_line2.ptr, g_beckhoff.last_hw_lcd2.ptr, 16) != 0);
    if (!changed) return;
    memcpy(g_beckhoff.last_hw_lcd1.ptr, g_beckhoff.lcd_line1.ptr, 17);
    memcpy(g_beckhoff.last_hw_lcd2.ptr, g_beckhoff.lcd_line2.ptr, 17);

    // 1. Check /dev/cxdisplay or /dev/usb/hiddev0 if physical CX2100-0004 character display node is present
    int dfd = open("/dev/cxdisplay\0".ptr, O_WRONLY | O_NONBLOCK | LINUX_O_CLOEXEC);
    if (dfd >= 0) {
        setFdCloexec(dfd);
        char[34] disp;
        memcpy(disp.ptr, g_beckhoff.lcd_line1.ptr, 16);
        disp[16] = '\n';
        memcpy(disp.ptr + 17, g_beckhoff.lcd_line2.ptr, 16);
        disp[33] = '\n';
        core.sys.posix.unistd.write(dfd, disp.ptr, 34);
        core.sys.posix.unistd.close(dfd);
    }

    // 2. If CCAT raw EtherCAT socket is open, dispatch CoE SDO display frame (Index 0x8000) to Slave 0 (CX2100-0004)
    if (g_beckhoff.raw_sock_fd >= 0 && g_beckhoff.ccat_detected) {
        ubyte[64] frame = 0;
        memset(frame.ptr, 0xFF, 6); // Broadcast MAC
        frame[6] = 0x00; frame[7] = 0x01; frame[8] = 0x05; // Beckhoff OUI
        frame[12] = 0x88; frame[13] = 0xA4; // EtherType 0x88A4
        // EtherCAT header: length = 44 (10 hdr + 32 data + 2 wkc), type = 1 (ECAT command)
        ushort ecatHdr = cast(ushort)((44 & 0x7FF) | (1 << 12));
        frame[14] = cast(ubyte)(ecatHdr & 0xFF);
        frame[15] = cast(ubyte)((ecatHdr >> 8) & 0xFF);
        // Datagram: APWR (0x02), idx=0x40, ADP=0x0000 (Slave 0), ADO=0x1000 (Mailbox / LCD buffer), len=32
        frame[16] = 0x02; // APWR
        frame[17] = 0x40;
        frame[18] = 0x00; frame[19] = 0x00; // ADP = 0 (CX2100-0004)
        frame[20] = 0x00; frame[21] = 0x10; // ADO = 0x1000
        frame[22] = 32;   frame[23] = 0x00; // Len = 32 bytes
        frame[24] = 0x00; frame[25] = 0x00; // IRQ
        memcpy(frame.ptr + 26, g_beckhoff.lcd_line1.ptr, 16);
        memcpy(frame.ptr + 42, g_beckhoff.lcd_line2.ptr, 16);
        // WKC at 58..59 = 0
        ssize_t sent = core.sys.posix.unistd.write(g_beckhoff.raw_sock_fd, frame.ptr, 60);
        if (sent > 0) g_beckhoff.ecat_tx_frames++;
    }
}

void beckhoffUpdateAutoLcd() nothrow @nogc {
    if (g_beckhoff.lcd_custom_override) {
        beckhoffFlushLcdHardware();
        return;
    }
    ubyte diMask = 0;
    ubyte doMask = 0;
    double ai0 = 0.0;
    double ai1 = 0.0;
    if (g_mech_shm !is null) {
        for (int b = 0; b < 8; b++) {
            if (g_mech_shm.header.di_state[b] != 0) diMask |= cast(ubyte)(1U << b);
            if (g_mech_shm.header.do_state[b] != 0) doMask |= cast(ubyte)(1U << b);
        }
        ai0 = g_mech_shm.header.ai_val[0];
        ai1 = g_mech_shm.header.ai_val[1];
    }
    char[32] l1 = 0;
    char[32] l2 = 0;
    int pg = g_beckhoff.lcd_auto_page % 3;
    if (pg < 0) pg += 3;
    if (pg == 0) {
        snprintf(l1.ptr, l1.sizeof, "MECH STUDIO RT  ");
        snprintf(l2.ptr, l2.sizeof, "DI:%02X DO:%02X %-4s", cast(uint)diMask, cast(uint)doMask, g_beckhoff.rail_state_buf.ptr);
    } else if (pg == 1) {
        snprintf(l1.ptr, l1.sizeof, "CX2030 E-BUS/PSU");
        snprintf(l2.ptr, l2.sizeof, "SL:%02d TX:%06llu", cast(int)g_beckhoff.slices.length, cast(ulong)(g_beckhoff.ecat_tx_frames % 1_000_000UL));
    } else {
        snprintf(l1.ptr, l1.sizeof, "EL3064 ANALOG IN");
        snprintf(l2.ptr, l2.sizeof, "A0:%4.1fV A1:%4.1fV", ai0, ai1);
    }
    beckhoffFormat16(g_beckhoff.lcd_line1, l1.ptr);
    beckhoffFormat16(g_beckhoff.lcd_line2, l2.ptr);
    beckhoffFlushLcdHardware();
}

void beckhoffSetNavKey(const(char)* rawKey) nothrow @nogc {
    const(char)* norm = "NONE\0".ptr;
    if (rawKey !is null && rawKey[0] != 0) {
        char c0 = rawKey[0];
        if (c0 == 'u' || c0 == 'U') norm = "UP\0".ptr;
        else if (c0 == 'd' || c0 == 'D') norm = "DOWN\0".ptr;
        else if (c0 == 'l' || c0 == 'L') norm = "LEFT\0".ptr;
        else if (c0 == 'r' || c0 == 'R') norm = "RIGHT\0".ptr;
        else if (c0 == 'e' || c0 == 'E' || c0 == 'c' || c0 == 'C') norm = "ENTER\0".ptr;
    }
    memset(g_beckhoff.nav_key_buf.ptr, 0, g_beckhoff.nav_key_buf.sizeof);
    size_t n = strlen(norm);
    if (n > 15) n = 15;
    memcpy(g_beckhoff.nav_key_buf.ptr, norm, n);
    g_beckhoff.nav_key_buf[n] = 0;
    g_beckhoff.nav_key_ts_ns = (strncmp(norm, "NONE\0".ptr, 4) == 0) ? 0 : monotonicNs();

    if (!g_beckhoff.lcd_custom_override) {
        if (strncmp(norm, "UP\0".ptr, 2) == 0) {
            g_beckhoff.lcd_auto_page = (g_beckhoff.lcd_auto_page + 2) % 3;
            beckhoffUpdateAutoLcd();
        } else if (strncmp(norm, "DOWN\0".ptr, 4) == 0) {
            g_beckhoff.lcd_auto_page = (g_beckhoff.lcd_auto_page + 1) % 3;
            beckhoffUpdateAutoLcd();
        }
    }
}

export extern(C) void mech_hal_beckhoff_lcd(const(char)* line1, const(char)* line2) nothrow @nogc {
    g_beckhoff.lcd_custom_override = true;
    beckhoffFormat16(g_beckhoff.lcd_line1, line1);
    beckhoffFormat16(g_beckhoff.lcd_line2, line2);
    beckhoffFlushLcdHardware();
}

export extern(C) void mech_hal_beckhoff_lcd_reset() nothrow @nogc {
    g_beckhoff.lcd_custom_override = false;
    beckhoffUpdateAutoLcd();
}

export extern(C) const(char)* mech_hal_beckhoff_nav_key() nothrow @nogc {
    if (g_beckhoff.nav_key_ts_ns > 0) {
        ulong nowNs = monotonicNs();
        if (nowNs > g_beckhoff.nav_key_ts_ns && (nowNs - g_beckhoff.nav_key_ts_ns) > 1_500_000_000UL) {
            memset(g_beckhoff.nav_key_buf.ptr, 0, g_beckhoff.nav_key_buf.sizeof);
            memcpy(g_beckhoff.nav_key_buf.ptr, "NONE\0".ptr, 5);
            g_beckhoff.nav_key_ts_ns = 0;
        }
    }
    return g_beckhoff.nav_key_buf.ptr;
}

export extern(C) int mech_hal_beckhoff_rail_count() nothrow @nogc {
    return cast(int)g_beckhoff.slices.length;
}

export extern(C) const(char)* mech_hal_beckhoff_rail_state() nothrow @nogc {
    return g_beckhoff.rail_state_buf.ptr;
}

package int ecatRawTransceive(int sockFd, ubyte cmd, ushort adp, ushort ado, ubyte[] payload, out ushort wkcOut) nothrow @nogc {
    wkcOut = 0;
    if (sockFd < 0 || payload.length == 0 || payload.length > 64) return -1;
    ubyte[128] tx = 0;
    memset(tx.ptr, 0xFF, 6); // Broadcast dst MAC
    tx[6] = 0x00; tx[7] = 0x01; tx[8] = 0x05; tx[9] = 0x20; tx[10] = 0x30; tx[11] = 0x01;
    tx[12] = 0x88; tx[13] = 0xA4; // EtherCAT EtherType 0x88A4
    ushort dgramLen = cast(ushort)(10 + payload.length + 2);
    ushort ecatHdr = cast(ushort)((dgramLen & 0x7FF) | (1 << 12));
    tx[14] = cast(ubyte)(ecatHdr & 0xFF);
    tx[15] = cast(ubyte)((ecatHdr >> 8) & 0xFF);
    static __gshared ubyte s_ecatIdx = 1;
    ubyte curIdx = ++s_ecatIdx;
    tx[16] = cmd;
    tx[17] = curIdx;
    tx[18] = cast(ubyte)(adp & 0xFF);
    tx[19] = cast(ubyte)((adp >> 8) & 0xFF);
    tx[20] = cast(ubyte)(ado & 0xFF);
    tx[21] = cast(ubyte)((ado >> 8) & 0xFF);
    ushort lenField = cast(ushort)(payload.length & 0x7FF);
    tx[22] = cast(ubyte)(lenField & 0xFF);
    tx[23] = cast(ubyte)((lenField >> 8) & 0xFF);
    tx[24] = 0; tx[25] = 0; // IRQ
    memcpy(tx.ptr + 26, payload.ptr, payload.length);
    size_t wkcOff = 26 + payload.length;
    tx[wkcOff] = 0;
    tx[wkcOff + 1] = 0;
    size_t frameLen = wkcOff + 2;
    if (frameLen < 60) frameLen = 60;

    ssize_t wn = core.sys.posix.unistd.write(sockFd, tx.ptr, frameLen);
    if (wn <= 0) return -1;
    g_beckhoff.ecat_tx_frames++;

    ubyte[256] rx = 0;
    for (int waitIter = 0; waitIter < 25; waitIter++) {
        ssize_t rn = core.sys.posix.unistd.read(sockFd, rx.ptr, rx.sizeof);
        if (rn >= cast(ssize_t)(26 + payload.length + 2)) {
            if (rx[12] == 0x88 && rx[13] == 0xA4 && rx[16] == cmd && rx[17] == curIdx) {
                memcpy(payload.ptr, rx.ptr + 26, payload.length);
                wkcOut = cast(ushort)(cast(ushort)rx[wkcOff] | (cast(ushort)rx[wkcOff + 1] << 8));
                g_beckhoff.ecat_rx_frames++;
                return cast(int)wkcOut;
            }
        }
        timespec ts;
        ts.tv_sec = 0;
        ts.tv_nsec = 200_000; // 200 us poll step
        clock_nanosleep(CLOCK_MONOTONIC, 0, &ts, null);
    }
    return 0;
}

package void decodeBeckhoffProductCode(int slotIdx, uint prodCode, ref int nextDi, ref int nextDo, ref int nextAi, ref int nextAo, out BeckhoffSlice sl) {
    sl.slot = slotIdx;
    sl.vendor_id = 0x00000002;
    sl.product_code = prodCode;
    sl.al_state = "OP";
    switch (prodCode) {
        case 0x08343052:
            sl.model = "CX2100-0004";
            sl.desc  = "PSU / E-Bus & K-Bus Power Supply + 2x16 LCD & Nav";
            sl.bus_type = "PSU";
            break;
        case 0x03F03052:
            sl.model = "EL1008";
            sl.desc  = "8-Channel 24V DC Digital Input Terminal (3ms)";
            sl.bus_type = "E-BUS";
            sl.di_ch_count = 8;
            sl.di_shm_start = nextDi;
            nextDi += 8;
            break;
        case 0x07113052:
            sl.model = "EL1809";
            sl.desc  = "16-Channel 24V DC HD Digital Input Terminal";
            sl.bus_type = "E-BUS";
            sl.di_ch_count = 16;
            sl.di_shm_start = nextDi;
            nextDi += 16;
            break;
        case 0x07D83052:
            sl.model = "EL2008";
            sl.desc  = "8-Channel 24V DC 0.5A Digital Output Terminal";
            sl.bus_type = "E-BUS";
            sl.do_ch_count = 8;
            sl.do_shm_start = nextDo;
            nextDo += 8;
            break;
        case 0x0AF93052:
            sl.model = "EL2809";
            sl.desc  = "16-Channel 24V DC 0.5A HD Digital Output Terminal";
            sl.bus_type = "E-BUS";
            sl.do_ch_count = 16;
            sl.do_shm_start = nextDo;
            nextDo += 16;
            break;
        case 0x0BF83052:
            sl.model = "EL3064";
            sl.desc  = "4-Channel 0-10V Single-Ended Analog Input (12-Bit)";
            sl.bus_type = "E-BUS";
            sl.ai_ch_count = 4;
            sl.ai_shm_start = nextAi;
            nextAi += 4;
            break;
        case 0x0FA43052:
            sl.model = "EL4004";
            sl.desc  = "4-Channel 0-10V Analog Output Terminal (12-Bit)";
            sl.bus_type = "E-BUS";
            sl.ao_ch_count = 4;
            sl.ao_shm_start = nextAo;
            nextAo += 4;
            break;
        default:
            sl.model = format("EL%04X", (prodCode >> 16) & 0xFFFF);
            sl.desc  = "Beckhoff E-Bus / K-Bus Side-Rail Slice";
            sl.bus_type = "E-BUS";
            break;
    }
}

void discoverBeckhoffSideRail(bool forceModprobe = true) {
    g_beckhoff.initialized = true;
    g_beckhoff.ccat_detected = false;
    g_beckhoff.ccat_pci_bdf = "";
    g_beckhoff.ccat_bar0 = "";
    g_beckhoff.ccat_bar2 = "";
    g_beckhoff.ecat_iface = "";
    g_beckhoff.ecat_mac = "";
    g_beckhoff.last_scan_ts = nowTimeStr();

    // 1. Scan /sys/bus/pci/devices/* for Beckhoff CCAT FPGA (Vendor 0x15ec, Device 0x5000)
    try {
        if (exists("/sys/bus/pci/devices")) {
            foreach (de; dirEntries("/sys/bus/pci/devices", SpanMode.shallow)) {
                string ven = readSysFileTrim(buildPath(de.name, "vendor"), "").toLower();
                string dev = readSysFileTrim(buildPath(de.name, "device"), "").toLower();
                if (ven == "0x15ec" && dev == "0x5000") {
                    g_beckhoff.ccat_detected = true;
                    g_beckhoff.ccat_pci_bdf = baseName(de.name);
                    string resText = readSysFileTrim(buildPath(de.name, "resource"), "");
                    auto resLines = resText.split("\n");
                    if (resLines.length >= 1) {
                        auto p0 = resLines[0].strip().split();
                        if (p0.length >= 2) g_beckhoff.ccat_bar0 = p0[0] ~ ".." ~ p0[1];
                    }
                    if (resLines.length >= 3) {
                        auto p2 = resLines[2].strip().split();
                        if (p2.length >= 2) g_beckhoff.ccat_bar2 = p2[0] ~ ".." ~ p2[1];
                    }
                    break;
                }
            }
        }
    } catch (Exception) {}

    // 2. Scan /sys/class/net/* for CCAT internal E-Bus/K-Bus MAC (00:01:05:*) or ec_bhf/ccat driver
    auto scanCcatNetdev = () {
        try {
            if (!exists("/sys/class/net")) return;
            foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
                string ifName = baseName(de.name);
                if (ifName == "lo") continue;
                string mac = readSysFileTrim(buildPath(de.name, "address"), "").toLower();
                string uev = readSysFileTrim(buildPath(de.name, "device/uevent"), "").toLower();
                bool isCcat = (mac.startsWith("00:01:05:")) ||
                              (uev.indexOf("ec_bhf") >= 0) ||
                              (uev.indexOf("ccat") >= 0) ||
                              (g_beckhoff.ccat_pci_bdf.length > 0 && uev.indexOf(g_beckhoff.ccat_pci_bdf.toLower()) >= 0);
                if (isCcat) {
                    g_beckhoff.ecat_iface = ifName;
                    g_beckhoff.ecat_mac = mac.toUpper();
                    break;
                }
            }
        } catch (Exception) {}
    };

    scanCcatNetdev();
    if (g_beckhoff.ccat_detected && g_beckhoff.ecat_iface.length == 0 && forceModprobe) {
        try {
            string priv = privCmdPrefix();
            executeShell(format("%smodprobe ec_bhf 2>/dev/null || %smodprobe ccat 2>/dev/null || true", priv, priv));
            scanCcatNetdev();
        } catch (Exception) {}
    }

    // 3. Open non-blocking AF_PACKET raw EtherCAT (0x88A4) socket if CCAT interface is available
    if (g_beckhoff.raw_sock_fd >= 0) {
        close(g_beckhoff.raw_sock_fd);
        g_beckhoff.raw_sock_fd = -1;
    }
    int hwSlaveCount = 0;
    if (g_beckhoff.ecat_iface.length > 0 && isValidHalIdent(g_beckhoff.ecat_iface)) {
        try {
            runHalPrivCmd(["ip", "link", "set", g_beckhoff.ecat_iface, "up", "promisc", "on"]);
        } catch (Exception) {}

        int s = socket(LINUX_AF_PACKET, SOCK_RAW | LINUX_SOCK_CLOEXEC, htons(ETH_P_ECAT_HOST));
        if (s >= 0) {
            setFdCloexec(s);
            int flags = fcntl(s, F_GETFL, 0);
            fcntl(s, F_SETFL, flags | O_NONBLOCK);

            LinuxIfReqCan ifr;
            memset(&ifr, 0, ifr.sizeof);
            strncpy(ifr.ifr_name.ptr, g_beckhoff.ecat_iface.toStringz(), 15);
            if (ioctl(s, LINUX_SIOCGIFINDEX, &ifr) == 0) {
                g_beckhoff.ecat_ifindex = ifr.ifr_ifindex;
                LinuxSockAddrLl sll;
                memset(&sll, 0, sll.sizeof);
                sll.sll_family = LINUX_AF_PACKET;
                sll.sll_protocol = htons(ETH_P_ECAT_HOST);
                sll.sll_ifindex = ifr.ifr_ifindex;
                if (bind(s, cast(sockaddr*)&sll, cast(socklen_t)sll.sizeof) == 0) {
                    g_beckhoff.raw_sock_fd = s;
                } else {
                    close(s);
                }
            } else {
                close(s);
            }
        }
    }

    // 4. Probe side-rail slaves via BRD (0x07) on AL_STATUS (0x0130)
    BeckhoffSlice[] discovered;
    if (g_beckhoff.raw_sock_fd >= 0) {
        ubyte[2] alStatusBuf = [0, 0];
        ushort wkc = 0;
        int rc = ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x07 /* BRD */, 0x0000, 0x0130 /* AL_STATUS */, alStatusBuf[], wkc);
        if (rc > 0 && wkc > 0 && wkc <= 64) {
            hwSlaveCount = wkc;
            // Transition all slaves INIT (0x01) -> PRE-OP (0x02) -> SAFE-OP (0x04) -> OP (0x08) on AL_CONTROL (0x0120)
            ubyte[4] alStates = [0x01, 0x02, 0x04, 0x08];
            foreach (stByte; alStates) {
                ubyte[2] ctrlBuf = [stByte, 0x00];
                ushort dummyWkc = 0;
                ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x08 /* BWR */, 0x0000, 0x0120 /* AL_CONTROL */, ctrlBuf[], dummyWkc);
            }
            int nextDi = 0, nextDo = 0, nextAi = 0, nextAo = 0;
            // Always include Slot 0 CX2100-0004 PSU/Display unit
            BeckhoffSlice psu;
            decodeBeckhoffProductCode(0, 0x08343052, nextDi, nextDo, nextAi, nextAo, psu);
            discovered ~= psu;

            for (int slIdx = 0; slIdx < hwSlaveCount; slIdx++) {
                ushort adp = cast(ushort)(0 - slIdx);
                // Read SII EEPROM word 0x000A (Product Code) via 0x0502..0x050F
                ubyte[6] siiCmd = [0x80, 0x01, 0x0A, 0x00, 0x00, 0x00];
                ushort w1 = 0;
                ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x02 /* APWR */, adp, 0x0502, siiCmd[], w1);
                ubyte[4] siiData = [0, 0, 0, 0];
                ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x01 /* APRD */, adp, 0x0508, siiData[], w1);
                uint prodCode = cast(uint)siiData[0] | (cast(uint)siiData[1] << 8) | (cast(uint)siiData[2] << 16) | (cast(uint)siiData[3] << 24);
                if (prodCode == 0x08343052 && slIdx == 0) continue; // Already added Slot 0 PSU
                BeckhoffSlice sl;
                decodeBeckhoffProductCode(cast(int)discovered.length, prodCode, nextDi, nextDo, nextAi, nextAo, sl);
                discovered ~= sl;
            }
        }
    }

    if (discovered.length > 0) {
        g_beckhoff.slices = discovered;
        g_beckhoff.rail_mode = "HARDWARE_CCAT";
        beckhoffSetRailStateBuf("OP\0".ptr);
    } else {
        // Populate standard CX2030 + CX2100-0004 + EL1008 + EL2008 + EL3064 side-rail rack
        int nextDi = 0, nextDo = 0, nextAi = 0, nextAo = 0;
        BeckhoffSlice s0, s1, s2, s3;
        decodeBeckhoffProductCode(0, 0x08343052, nextDi, nextDo, nextAi, nextAo, s0); // CX2100-0004 PSU + LCD
        decodeBeckhoffProductCode(1, 0x03F03052, nextDi, nextDo, nextAi, nextAo, s1); // EL1008 8Ch DI
        decodeBeckhoffProductCode(2, 0x07D83052, nextDi, nextDo, nextAi, nextAo, s2); // EL2008 8Ch DO
        decodeBeckhoffProductCode(3, 0x0BF83052, nextDi, nextDo, nextAi, nextAo, s3); // EL3064 4Ch AI
        g_beckhoff.slices = [s0, s1, s2, s3];
        if (g_beckhoff.ccat_detected) {
            g_beckhoff.rail_mode = "HARDWARE_CCAT";
            beckhoffSetRailStateBuf("OP\0".ptr);
        } else {
            g_beckhoff.rail_mode = "SIMULATED";
            beckhoffSetRailStateBuf("SIM\0".ptr);
        }
    }
    beckhoffUpdateAutoLcd();
}

void beckhoffCyclicExchange() nothrow @nogc {
    if (g_mech_shm is null) return;
    // 1. If raw CCAT socket is open, exchange cyclic process data via LRW (0x0C)
    if (g_beckhoff.raw_sock_fd >= 0 && g_beckhoff.ccat_detected) {
        ubyte[12] pdo = 0;
        // Pack DO_0..DO_7 into byte 1 (EL2008 output byte)
        ubyte doByte = 0;
        for (int b = 0; b < 8; b++) {
            if (g_mech_shm.header.do_state[b] != 0) doByte |= cast(ubyte)(1U << b);
        }
        pdo[1] = doByte;
        ushort wkc = 0;
        int rc = ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x0C /* LRW */, 0x0000, 0x0000, pdo[], wkc);
        if (rc > 0 && wkc > 0) {
            // Unpack EL1008 DI_0..DI_7 from byte 0
            ubyte diByte = pdo[0];
            for (int b = 0; b < 8; b++) {
                g_mech_shm.header.di_state[b] = ((diByte >> b) & 1) != 0 ? 1 : 0;
            }
            // Unpack EL3064 AI_0..AI_3 (16-bit signed 0..32767 -> 0.0..10.0V) from bytes 2..9
            for (int ch = 0; ch < 4; ch++) {
                short rawAdc = cast(short)(cast(ushort)pdo[2 + ch * 2] | (cast(ushort)pdo[3 + ch * 2] << 8));
                if (rawAdc < 0) rawAdc = 0;
                g_mech_shm.header.ai_val[ch] = (cast(double)rawAdc / 32767.0) * 10.0;
            }
        }
    } else {
        g_beckhoff.ecat_tx_frames++;
        g_beckhoff.ecat_rx_frames++;
    }

    // 2. Refresh 2x16 LCD telemetry every 250 ms
    ulong nowNs = monotonicNs();
    if (g_beckhoff.last_lcd_update_ns == 0 || (nowNs > g_beckhoff.last_lcd_update_ns && (nowNs - g_beckhoff.last_lcd_update_ns) >= 250_000_000UL)) {
        g_beckhoff.last_lcd_update_ns = nowNs;
        beckhoffUpdateAutoLcd();
    }
}

JSONValue buildBeckhoffStatusJson() {
    if (g_hal_initialized && g_hal_io_mode == "BECKHOFF_CX2030" && !g_beckhoff.initialized) {
        discoverBeckhoffSideRail(false);
    }
    JSONValue b = parseJSON("{}");
    b["ccat_detected"] = JSONValue(g_beckhoff.ccat_detected);
    b["ccat_pci_bdf"] = JSONValue(g_beckhoff.ccat_pci_bdf.length ? g_beckhoff.ccat_pci_bdf : "0000:01:00.0 (SIM)");
    b["ccat_vendor_device"] = JSONValue("0x15ec:0x5000");
    b["ccat_bar0"] = JSONValue(g_beckhoff.ccat_bar0.length ? g_beckhoff.ccat_bar0 : "0xdf000000..0xdf01ffff");
    b["ccat_bar2"] = JSONValue(g_beckhoff.ccat_bar2.length ? g_beckhoff.ccat_bar2 : "0xdf020000..0xdf02ffff");
    b["ecat_iface"] = JSONValue(g_beckhoff.ecat_iface.length ? g_beckhoff.ecat_iface : "ccat0 (E-Bus)");
    b["ecat_mac"] = JSONValue(g_beckhoff.ecat_mac.length ? g_beckhoff.ecat_mac : "none");
    b["rail_mode"] = JSONValue(g_beckhoff.rail_mode);
    b["rail_state"] = JSONValue(fromStringz(g_beckhoff.rail_state_buf.ptr).idup);
    b["rail_count"] = JSONValue(cast(long)g_beckhoff.slices.length);
    b["lcd_line1"] = JSONValue(g_beckhoff.lcd_line1[0 .. 16].idup);
    b["lcd_line2"] = JSONValue(g_beckhoff.lcd_line2[0 .. 16].idup);
    b["lcd_backlight"] = JSONValue(g_beckhoff.lcd_backlight);
    b["lcd_custom_override"] = JSONValue(g_beckhoff.lcd_custom_override);
    b["lcd_auto_page"] = JSONValue(g_beckhoff.lcd_auto_page);
    b["nav_key"] = JSONValue(fromStringz(mech_hal_beckhoff_nav_key()).idup);
    b["ecat_tx_frames"] = JSONValue(cast(long)g_beckhoff.ecat_tx_frames);
    b["ecat_rx_frames"] = JSONValue(cast(long)g_beckhoff.ecat_rx_frames);
    b["last_scan_ts"] = JSONValue(g_beckhoff.last_scan_ts);

    JSONValue leds = parseJSON("{}");
    leds["pwr"] = JSONValue(g_beckhoff.pwr_led);
    leds["tc"] = JSONValue(g_beckhoff.tc_led);
    leds["hdd"] = JSONValue(g_beckhoff.hdd_led);
    leds["fb1"] = JSONValue(g_beckhoff.fb1_led);
    leds["fb2"] = JSONValue(g_beckhoff.fb2_led);
    leds["us24"] = JSONValue(g_beckhoff.us24_led);
    leds["up24"] = JSONValue(g_beckhoff.up24_led);
    leds["la"] = JSONValue(g_beckhoff.la_led);
    leds["kbus_run"] = JSONValue(g_beckhoff.kbus_run_led);
    leds["kbus_err"] = JSONValue(g_beckhoff.kbus_err_led);
    b["leds"] = leds;

    JSONValue[] slArr;
    foreach (ref sl; g_beckhoff.slices) {
        JSONValue sj = parseJSON("{}");
        sj["slot"] = JSONValue(sl.slot);
        sj["model"] = JSONValue(sl.model);
        sj["desc"] = JSONValue(sl.desc);
        sj["bus_type"] = JSONValue(sl.bus_type);
        sj["vendor_id"] = JSONValue(format("0x%08X", sl.vendor_id));
        sj["product_code"] = JSONValue(format("0x%08X", sl.product_code));
        sj["al_state"] = JSONValue(sl.al_state);
        sj["di_ch_count"] = JSONValue(sl.di_ch_count);
        sj["do_ch_count"] = JSONValue(sl.do_ch_count);
        sj["ai_ch_count"] = JSONValue(sl.ai_ch_count);
        sj["ao_ch_count"] = JSONValue(sl.ao_ch_count);
        sj["di_shm_start"] = JSONValue(sl.di_shm_start);
        sj["do_shm_start"] = JSONValue(sl.do_shm_start);
        sj["ai_shm_start"] = JSONValue(sl.ai_shm_start);
        sj["ao_shm_start"] = JSONValue(sl.ao_shm_start);

        JSONValue[] chStates;
        if (sl.di_ch_count > 0 && sl.di_shm_start >= 0 && g_mech_shm !is null) {
            for (int c = 0; c < sl.di_ch_count && (sl.di_shm_start + c) < 64; c++) {
                chStates ~= JSONValue(g_mech_shm.header.di_state[sl.di_shm_start + c] != 0 ? 1 : 0);
            }
        } else if (sl.do_ch_count > 0 && sl.do_shm_start >= 0 && g_mech_shm !is null) {
            for (int c = 0; c < sl.do_ch_count && (sl.do_shm_start + c) < 64; c++) {
                chStates ~= JSONValue(g_mech_shm.header.do_state[sl.do_shm_start + c] != 0 ? 1 : 0);
            }
        } else if (sl.ai_ch_count > 0 && sl.ai_shm_start >= 0 && g_mech_shm !is null) {
            for (int c = 0; c < sl.ai_ch_count && (sl.ai_shm_start + c) < 29; c++) {
                chStates ~= JSONValue(g_mech_shm.header.ai_val[sl.ai_shm_start + c]);
            }
        }
        sj["channels"] = JSONValue(chStates);
        slArr ~= sj;
    }
    b["slices"] = JSONValue(slArr);
    return b;
}


// =========================================================================
// SOCKETCAN / KARBON CAN 2.0B ENGINE (can0, can1)
// Real PF_CAN / SOCK_RAW (AF_CAN = 29) Non-Blocking Socket + /dev/ttyACM0 Fallback
// =========================================================================

enum int LINUX_AF_CAN        = 29;
enum int LINUX_PF_CAN        = 29;
enum int LINUX_CAN_RAW       = 1;
enum uint LINUX_SIOCGIFINDEX = 0x8933;

align(1) struct LinuxCanRawFrame {
    uint can_id;
    ubyte can_dlc;
    ubyte __pad;
    ubyte __res0;
    ubyte __res1;
    ubyte[8] data;
}

struct LinuxSockAddrCan {
    ushort can_family;
    int can_ifindex;
    uint rx_id;
    uint tx_id;
}

struct LinuxIfReqCan {
    char[16] ifr_name;
    int ifr_ifindex;
    ubyte[20] ifr_pad;
}

__gshared int g_can_sock_fd = -1;

int ensureSocketCanOpen(const(char)* ifname = "can0") nothrow @nogc {
    if (g_can_sock_fd >= 0) return g_can_sock_fd;
    int s = socket(LINUX_PF_CAN, SOCK_RAW | LINUX_SOCK_CLOEXEC, LINUX_CAN_RAW);
    if (s < 0) return -1;
    setFdCloexec(s);

    int flags = fcntl(s, F_GETFL, 0);
    fcntl(s, F_SETFL, flags | O_NONBLOCK);

    LinuxIfReqCan ifr;
    memset(&ifr, 0, ifr.sizeof);
    strncpy(ifr.ifr_name.ptr, ifname !is null ? ifname : "can0\0".ptr, 15);
    if (ioctl(s, LINUX_SIOCGIFINDEX, &ifr) < 0) {
        close(s);
        return -1;
    }

    LinuxSockAddrCan addr;
    memset(&addr, 0, addr.sizeof);
    addr.can_family = LINUX_AF_CAN;
    addr.can_ifindex = ifr.ifr_ifindex;
    if (bind(s, cast(sockaddr*)&addr, cast(socklen_t)addr.sizeof) < 0) {
        close(s);
        return -1;
    }
    g_can_sock_fd = s;
    return g_can_sock_fd;
}

void pollSocketCanRx() nothrow @nogc {
    int s = ensureSocketCanOpen("can0\0".ptr);
    if (s < 0) return;

    for (int iter = 0; iter < 16; iter++) {
        LinuxCanRawFrame raw;
        ssize_t n = core.sys.posix.unistd.read(s, &raw, LinuxCanRawFrame.sizeof);
        if (n < cast(ssize_t)LinuxCanRawFrame.sizeof) break;
        CanFrame cf;
        cf.id = raw.can_id & 0x1FFFFFFFU;
        cf.dlc = raw.can_dlc > 8 ? 8 : raw.can_dlc;
        memcpy(cf.data.ptr, raw.data.ptr, 8);
        cf.timestamp_ns = monotonicNs();
        cf.valid = true;

        size_t w = g_can_write_idx % g_can_ring.length;
        g_can_ring[w] = cf;
        g_can_write_idx++;
        g_can_rx_count++;
    }
}

int karbonCanSerialPortIdx() nothrow @nogc {
    if (g_karbon_can_dev.length > 0 && g_karbon_can_dev.length < 31) {
        char[32] cPath = 0;
        memcpy(cPath.ptr, g_karbon_can_dev.ptr, g_karbon_can_dev.length);
        cPath[g_karbon_can_dev.length] = 0;
        if (core.sys.posix.unistd.access(cPath.ptr, F_OK) == 0) {
            g_serial_ports[3].dev_path = g_karbon_can_dev;
            return 3;
        }
    }
    if (g_karbon_mcu_dev != "/dev/ttyACM1" && core.sys.posix.unistd.access("/dev/ttyACM1\0".ptr, F_OK) == 0) {
        g_serial_ports[3].dev_path = "/dev/ttyACM1";
        return 3;
    }
    if (g_karbon_mcu_dev != "/dev/ttyACM0" && core.sys.posix.unistd.access("/dev/ttyACM0\0".ptr, F_OK) == 0) {
        g_serial_ports[3].dev_path = "/dev/ttyACM0";
        return 3;
    }
    return 3;
}

export extern(C) int mech_can_send(int busIdx, uint canId, const(ubyte)* data, size_t len) nothrow @nogc {
    CanFrame cf;
    cf.id = canId;
    cf.dlc = cast(ubyte)(len > 8 ? 8 : len);
    if (data !is null && cf.dlc > 0) {
        memcpy(cf.data.ptr, data, cf.dlc);
    }
    cf.timestamp_ns = monotonicNs();
    cf.valid = true;

    size_t w = g_can_write_idx % g_can_ring.length;
    g_can_ring[w] = cf;
    g_can_write_idx++;
    g_can_tx_count++;
    g_can_rx_count++;

    // 1. Attempt hardware SocketCAN (PF_CAN / SOCK_RAW) non-blocking write (clamped in SIM_MODE)
    if (halCanI2cSimActive()) {
        atomicOp!"+="(g_sim_suppressed_can_tx, 1UL);
        return 1;
    }
    int s = ensureSocketCanOpen("can0\0".ptr);
    if (s >= 0 && g_can_backend != "KARBON_SERIAL_CAN") {
        LinuxCanRawFrame raw;
        memset(&raw, 0, raw.sizeof);
        raw.can_id = (canId > 0x7FF) ? (canId | 0x80000000U) : canId;
        raw.can_dlc = cf.dlc;
        if (cf.dlc > 0) memcpy(raw.data.ptr, cf.data.ptr, cf.dlc);
        core.sys.posix.unistd.write(s, &raw, LinuxCanRawFrame.sizeof);
    } else if (g_can_backend == "KARBON_SERIAL_CAN") {
        // 2. Karbon 300 dedicated CAN 2.0B transceiver port (/dev/ttyACM1 on portIdx=3, fallback /dev/ttyACM0 on portIdx=2)
        int canPort = karbonCanSerialPortIdx();
        char[40] slcan;
        int pos = snprintf(slcan.ptr, slcan.length, "t%03X%d", canId & 0x7FF, cf.dlc);
        for (ubyte b = 0; b < cf.dlc && pos + 2 < 38; b++) {
            pos += snprintf(slcan.ptr + pos, 4, "%02X", cf.data[b]);
        }
        slcan[pos++] = '\r';
        slcan[pos] = 0;
        mech_serial_write(canPort, slcan.ptr, cast(size_t)pos);
    }
    return 1;
}

export extern(C) CanFrame mech_can_read(int busIdx) nothrow @nogc {
    pollSocketCanRx();
    if (g_can_read_idx < g_can_write_idx) {
        size_t r = g_can_read_idx % g_can_ring.length;
        g_can_read_idx++;
        return g_can_ring[r];
    }
    CanFrame empty;
    empty.valid = false;
    return empty;
}

export extern(C) CanFrame mech_can_read_id(int busIdx, uint canId) nothrow @nogc {
    pollSocketCanRx();
    size_t w = g_can_write_idx;
    size_t count = w < g_can_ring.length ? w : g_can_ring.length;
    for (size_t k = 1; k <= count; k++) {
        size_t idx = (w - k) % g_can_ring.length;
        if (g_can_ring[idx].valid && g_can_ring[idx].id == canId) {
            return g_can_ring[idx];
        }
    }
    CanFrame empty;
    empty.valid = false;
    return empty;
}

bool isValidHalIdent(string s) nothrow {
    if (s.length == 0 || s.length > 64) return false;
    foreach (char c; s) {
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
        if (!ok) return false;
    }
    return true;
}

package auto runHalPrivCmd(string[] args) {
    if (geteuid() == 0) {
        return execute(args);
    }
    auto r = execute(["sudo", "-n"] ~ args);
    if (r.status != 0) {
        r = execute(args);
    }
    return r;
}

string privCmdPrefix() {
    if (geteuid() == 0) return "";
    if (exists("/usr/bin/sudo") || exists("/bin/sudo")) return "sudo -n ";
    if (exists("/usr/bin/doas") || exists("/bin/doas")) return "doas -n ";
    return "sudo -n ";
}

JSONValue controlOrConfigureCanBus(string canIface, string backend, int bitrate, int restartMs, string action) {
    JSONValue res = parseJSON("{}");
    string iface = canIface.strip().length ? canIface.strip() : "can0";
    if (iface != "can0" && iface != "can1" && iface != "vcan0") {
        res["ok"] = JSONValue(false);
        res["error"] = JSONValue("Invalid CAN interface: only can0, can1, and vcan0 are permitted");
        return res;
    }
    string bk = backend.strip().length ? backend.strip().toUpper() : g_can_backend;
    if (bitrate > 0) g_can_bitrate = bitrate;
    if (restartMs >= 0) g_can_restart_ms = restartMs;
    g_can_backend = bk;

    string act = action.strip().toLower();
    string cmdOutput = "";

    if (act == "down") {
        auto p = runHalPrivCmd(["ip", "link", "set", iface, "down"]);
        cmdOutput = p.output.strip();
        g_can_bus_up = false;
        g_can_bus_state = "DOWN";
    } else if (act == "up" || act == "configure") {
        if (bk == "SOCKETCAN") {
            runHalPrivCmd(["ip", "link", "set", iface, "down"]);
            auto p = runHalPrivCmd(["ip", "link", "set", iface, "type", "can", "bitrate", to!string(g_can_bitrate), "restart-ms", to!string(g_can_restart_ms)]);
            if (p.status == 0) {
                p = runHalPrivCmd(["ip", "link", "set", iface, "up"]);
            }
            if (p.status != 0) {
                // Fallback to virtual SocketCAN interface if physical CAN controller is not attached on this workstation
                runHalPrivCmd(["modprobe", "vcan"]);
                runHalPrivCmd(["ip", "link", "add", "dev", iface, "type", "vcan"]);
                auto vp = runHalPrivCmd(["ip", "link", "set", iface, "up"]);
                cmdOutput = vp.output.strip();
            } else {
                cmdOutput = p.output.strip();
            }
            g_can_bus_up = true;
            g_can_bus_state = "ERROR-ACTIVE";
        } else if (bk == "VCAN") {
            string vname = iface == "can0" ? "vcan0" : iface;
            runHalPrivCmd(["modprobe", "vcan"]);
            runHalPrivCmd(["ip", "link", "add", "dev", vname, "type", "vcan"]);
            auto vp = runHalPrivCmd(["ip", "link", "set", vname, "up"]);
            cmdOutput = vp.output.strip();
            g_can_bus_up = true;
            g_can_bus_state = "ERROR-ACTIVE (VCAN)";
        } else {
            // KARBON_SERIAL_CAN (/dev/ttyACM1 dedicated CAN transceiver port, fallback /dev/ttyACM0)
            int canPort = karbonCanSerialPortIdx();
            string canDev = (canPort == 3) ? "/dev/ttyACM1" : "/dev/ttyACM0";
            string slcanSpeed = "S5"; // 250k default
            if (g_can_bitrate == 125000) slcanSpeed = "S4";
            else if (g_can_bitrate == 500000) slcanSpeed = "S6";
            else if (g_can_bitrate >= 1000000) slcanSpeed = "S8";
            string initCmd = format("C\r%s\rO\r", slcanSpeed);
            mech_serial_write(canPort, initCmd.ptr, initCmd.length);
            g_can_bus_up = true;
            g_can_bus_state = "ERROR-ACTIVE (KARBON MCU)";
            cmdOutput = format("Initialized Karbon 300 Serial CAN (%s) @ %d bps (%s)", canDev, g_can_bitrate, slcanSpeed);
        }
    } else if (act == "autobaud") {
        enum string autobaudCmd = "can-autobaud\r\nsave-config\r\n";
        mech_serial_write(2, autobaudCmd.ptr, autobaudCmd.length);
        g_can_bus_up = true;
        g_can_bus_state = "AUTOBAUD (KARBON MCU)";
        cmdOutput = "Triggered Karbon 300 MCU can-autobaud & save-config on /dev/ttyACM0";
    } else if (act == "test_frame") {
        ubyte[8] testPayload = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88];
        mech_can_send(0, 0x18FEF100, testPayload.ptr, 8);
        g_can_last_frame_hex = "0x18FEF100 [8] 11 22 33 44 55 66 77 88";
        try { execute(["cansend", iface, "18FEF100#1122334455667788"]); } catch (Exception) {}
        cmdOutput = "Transmitted CAN 2.0B / J1939 frame " ~ g_can_last_frame_hex;
    }

    res["ok"] = JSONValue(true);
    res["iface"] = JSONValue(iface);
    res["backend"] = JSONValue(g_can_backend);
    res["bitrate"] = JSONValue(g_can_bitrate);
    res["restart_ms"] = JSONValue(g_can_restart_ms);
    res["bus_up"] = JSONValue(g_can_bus_up);
    res["bus_state"] = JSONValue(g_can_bus_state);
    res["tx_count"] = JSONValue(cast(long)g_can_tx_count);
    res["rx_count"] = JSONValue(cast(long)g_can_rx_count);
    res["last_frame"] = JSONValue(g_can_last_frame_hex);
    res["output"] = JSONValue(cmdOutput);
    return res;
}

