// @hal_profile: {"id":"DELL_GATEWAY_3001","title":"Dell Edge Gateway 3001 (AD5593R 8x 12-Bit Multi-Mode AI/AO/DIO • Dual GbE • RS-232/485)","di_count":8,"do_count":8,"ai_count":8,"ao_count":8,"sdk_snippets":[{"label":"analogRead(0) // AD5593R IO_0 ADC","code":"analogRead(0)","desc":"Read 12-Bit ADC Voltage (0.000V-5.000V) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"},{"label":"analogWrite(2, 2.50); // AD5593R IO_2 DAC","code":"analogWrite(2, 2.50);","desc":"Write 12-Bit DAC Voltage (0.000V-5.000V) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"},{"label":"digitalRead(6) // AD5593R IO_6 DI","code":"digitalRead(6)","desc":"Read Digital Input (0/1) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"},{"label":"digitalWrite(4, 1); // AD5593R IO_4 DO","code":"digitalWrite(4, 1);","desc":"Write Digital Output (0/1) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"}]}
module hal_Dell_Edge_Gateway_3001;

import core.atomic : atomicLoad, atomicStore, atomicOp, atomicFence, MemoryOrder;
import core.stdc.stdlib : getenv;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.fcntl : open, O_RDWR;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, fstat;
import core.sys.posix.unistd : read, write, close;
import hal_common;

alias String = string;

// ============================================================================
// 1. SHARED 8-CHANNEL MechIoShm v2 CONTRACT (/dev/shm/mech_io)
//    mech-driverd owns /dev/i2c-2 @ 0x10 exclusively when running;
//    Dell_Edge_Gateway_3001.d attaches to /dev/shm/mech_io with zero I2C
//    contention and falls back to direct I2C only if /dev/shm/mech_io is absent.
// ============================================================================
enum uint MECH_IO_SHM_MAGIC   = 0x4D494F32U; // "MIO2"
enum uint MECH_IO_SHM_VERSION = 2U;
enum string DEFAULT_SHM_PATH  = "/dev/shm/mech_io\0";

enum ubyte PIN_MODE_AI       = 0;
enum ubyte PIN_MODE_AO       = 1;
enum ubyte PIN_MODE_DI       = 2;
enum ubyte PIN_MODE_DO       = 3;
enum ubyte PIN_MODE_DISABLED = 255;

enum ubyte PIN_SPAN_5V0 = 0; // 0.000V .. 5.000V (2xVREF)
enum ubyte PIN_SPAN_2V5 = 1; // 0.000V .. 2.500V (1xVREF)

struct MechIoPinSlot {
    ubyte pin_number;          // 0   (1..8)
    ubyte ad5593_channel;      // 1   (0..7)
    ubyte mode;                // 2   (PIN_MODE_AI..PIN_MODE_DO)
    ubyte span_mode;           // 3   (PIN_SPAN_5V0 or PIN_SPAN_2V5)
    ubyte quality;             // 4   (0=BAD, 1=GOOD, 2=SIMULATED)
    ubyte di_val;              // 5   (0 or 1)
    ubyte do_actual;           // 6   (0 or 1)
    ubyte reserved0;           // 7
    ushort ai_raw;             // 8   (0..4095)
    ushort ao_raw;             // 10  (0..4095)
    shared int do_cmd;         // 12  (0 or 1)
    double ai_volts;           // 16  (0.000 .. 5.000V)
    double ao_volts_actual;    // 24  (0.000 .. 5.000V)
    double safe_val;           // 32  (0/1 for DO, 0.0..5.0V for AO)
    double ao_volts_cmd;       // 40  (commanded AO volts)
    shared uint cmd_gen;       // 48  (incremented with release ordering on write)
    shared uint cmd_ack;       // 52  (set to cmd_gen by mech-driverd when applied)
    char[32] alias_name;       // 56..88
}
static assert(MechIoPinSlot.sizeof == 88);
static assert(MechIoPinSlot.sizeof % 8 == 0);

struct MechSerialSlot {
    ubyte port_index;          // 0   (1=COM1, 2=COM2)
    ubyte mode;                // 1
    ubyte rs485_term;          // 2
    ubyte ready;               // 3
    uint baud_rate;            // 4
    char[64] device_symlink;   // 8..72
    char[64] kernel_tty;       // 72..136
}
static assert(MechSerialSlot.sizeof == 136);
static assert(MechSerialSlot.sizeof % 8 == 0);

struct MechIoShm {
    uint magic;                // 0
    uint version_num;          // 4
    shared uint seq;           // 8   (seqlock: odd=writing, even=consistent)
    uint cycle_us;             // 12
    ulong heartbeat_ns;        // 16
    ulong scan_cycles;         // 24
    ulong i2c_errors;          // 32
    ubyte ad5593_online;       // 40
    ubyte i2c_bus_num;         // 41
    ubyte i2c_addr;            // 42
    ubyte safe_state_active;   // 43
    shared uint safe_off_req;  // 44  (bumped atomically on FAULT / SAFE_MODE / PAUSED)
    shared uint safe_off_ack;  // 48  (acknowledged by mech-driverd after asserting safe_val)
    uint reserved_hdr;         // 52
    char[32] node_name;        // 56..88
    char[32] profile_id;       // 88..120
    MechIoPinSlot[8] pins;     // 120..824
    MechSerialSlot[2] serials; // 824..1096
}
static assert(MechIoShm.sizeof == 1096);
static assert(MechIoShm.sizeof % 8 == 0);

struct PinSnap {
    ubyte mode;
    ubyte span_mode;
    ubyte di_val;
    ubyte do_actual;
    ushort ai_raw;
    ushort ao_raw;
    double ai_volts;
    double ao_volts_actual;
    double safe_val;
}

__gshared MechIoShm* g_ioShm    = null;
__gshared int        g_ioShmFd  = -1;
__gshared int[8]     g_lastScanDo = [-1, -1, -1, -1, -1, -1, -1, -1];
__gshared double[8]  g_lastScanAo = [-1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0];

// ============================================================================
// 2. FALLBACK BAREMETAL I2C STATE MACHINE (USED ONLY IF /dev/shm/mech_io ABSENT)
// ============================================================================
enum uint  I2C_SLAVE         = 0x0703;
enum ubyte AD5593R_ADDR      = 0x10;
enum string DEFAULT_I2C_BUS  = "/dev/i2c-2\0";

enum ubyte REG_ADC_SEQ       = 0x02;
enum ubyte REG_GEN_CTRL      = 0x03;
enum ubyte REG_ADC_CONFIG    = 0x04;
enum ubyte REG_DAC_CONFIG    = 0x05;
enum ubyte REG_PULLDOWN      = 0x06;
enum ubyte REG_GPIO_OUT_EN   = 0x08;
enum ubyte REG_GPIO_SET      = 0x09;
enum ubyte REG_GPIO_IN       = 0x0A;
enum ubyte REG_PD_REF_CTRL   = 0x0B;
enum ubyte REG_OPEN_DRAIN    = 0x0C;
enum ubyte REG_THREE_STATE   = 0x0D;

enum ushort PD_EN_REF        = 0x0200;
enum ushort GEN_ADC_BUF_EN   = 0x0100;
enum ushort GEN_ADC_RANGE_2X = 0x0020;
enum ushort GEN_DAC_RANGE_2X = 0x0010;

__gshared int    g_i2cFd          = -1;
__gshared bool   g_ad5593Init     = false;
__gshared double g_vrefMaxVolts   = 5.0;
__gshared ushort g_shadowAdc      = 0x0000;
__gshared ushort g_shadowDac      = 0x0000;
__gshared ushort g_shadowOutEn    = 0x0000;
__gshared ushort g_shadowOutState = 0x0000;

private const(char)* resolveShmPath() nothrow @nogc {
    const(char)* envPath = getenv("MECH_IO_SHM_PATH");
    if (envPath !is null && envPath[0] != 0) return envPath;
    return DEFAULT_SHM_PATH.ptr;
}

extern(C) export bool dell3001_attachShm() nothrow @nogc {
    if (g_ioShm !is null) {
        if (g_ioShm.magic == MECH_IO_SHM_MAGIC && g_ioShm.version_num == MECH_IO_SHM_VERSION) {
            return true;
        }
        munmap(g_ioShm, MechIoShm.sizeof);
        g_ioShm = null;
        if (g_ioShmFd >= 0) { close(g_ioShmFd); g_ioShmFd = -1; }
    }

    int fd = open(resolveShmPath(), O_RDWR | O_CLOEXEC_LINUX);
    if (fd < 0) return false;
    halSetCloexec(fd);

    stat_t st;
    if (fstat(fd, &st) != 0 || st.st_size < cast(typeof(st.st_size))MechIoShm.sizeof) {
        close(fd);
        return false;
    }

    void* ptr = mmap(null, MechIoShm.sizeof, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED || ptr is null) {
        close(fd);
        return false;
    }

    auto candidate = cast(MechIoShm*)ptr;
    if (candidate.magic != MECH_IO_SHM_MAGIC || candidate.version_num != MECH_IO_SHM_VERSION) {
        munmap(ptr, MechIoShm.sizeof);
        close(fd);
        return false;
    }

    // Release any fallback I2C handle so mech-driverd retains exclusive ownership
    if (g_i2cFd >= 0) {
        close(g_i2cFd);
        g_i2cFd = -1;
        g_ad5593Init = false;
    }

    g_ioShmFd = fd;
    g_ioShm = candidate;
    return true;
}

private void readShmAllPins(ref PinSnap[8] snaps) nothrow @nogc {
    if (g_ioShm is null) return;
    for (int attempt = 0; attempt < 16; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_ioShm.seq);
        if ((s1 & 1U) != 0) continue;
        for (size_t i = 0; i < 8; i++) {
            snaps[i].mode            = g_ioShm.pins[i].mode;
            snaps[i].span_mode       = g_ioShm.pins[i].span_mode;
            snaps[i].di_val          = g_ioShm.pins[i].di_val;
            snaps[i].do_actual       = g_ioShm.pins[i].do_actual;
            snaps[i].ai_raw          = g_ioShm.pins[i].ai_raw;
            snaps[i].ao_raw          = g_ioShm.pins[i].ao_raw;
            snaps[i].ai_volts        = g_ioShm.pins[i].ai_volts;
            snaps[i].ao_volts_actual = g_ioShm.pins[i].ao_volts_actual;
            snaps[i].safe_val        = g_ioShm.pins[i].safe_val;
        }
        atomicFence();
        uint s2 = atomicLoad!(MemoryOrder.raw)(g_ioShm.seq);
        if (s1 == s2) return;
    }
    for (size_t i = 0; i < 8; i++) {
        snaps[i].mode            = g_ioShm.pins[i].mode;
        snaps[i].span_mode       = g_ioShm.pins[i].span_mode;
        snaps[i].di_val          = g_ioShm.pins[i].di_val;
        snaps[i].do_actual       = g_ioShm.pins[i].do_actual;
        snaps[i].ai_raw          = g_ioShm.pins[i].ai_raw;
        snaps[i].ao_raw          = g_ioShm.pins[i].ao_raw;
        snaps[i].ai_volts        = g_ioShm.pins[i].ai_volts;
        snaps[i].ao_volts_actual = g_ioShm.pins[i].ao_volts_actual;
        snaps[i].safe_val        = g_ioShm.pins[i].safe_val;
    }
}

private PinSnap readShmSinglePin(int pin) nothrow @nogc {
    PinSnap snap;
    if (g_ioShm is null || pin < 0 || pin > 7) return snap;
    size_t idx = cast(size_t)pin;
    for (int attempt = 0; attempt < 16; attempt++) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(g_ioShm.seq);
        if ((s1 & 1U) != 0) continue;
        snap.mode            = g_ioShm.pins[idx].mode;
        snap.span_mode       = g_ioShm.pins[idx].span_mode;
        snap.di_val          = g_ioShm.pins[idx].di_val;
        snap.do_actual       = g_ioShm.pins[idx].do_actual;
        snap.ai_raw          = g_ioShm.pins[idx].ai_raw;
        snap.ao_raw          = g_ioShm.pins[idx].ao_raw;
        snap.ai_volts        = g_ioShm.pins[idx].ai_volts;
        snap.ao_volts_actual = g_ioShm.pins[idx].ao_volts_actual;
        snap.safe_val        = g_ioShm.pins[idx].safe_val;
        atomicFence();
        uint s2 = atomicLoad!(MemoryOrder.raw)(g_ioShm.seq);
        if (s1 == s2) return snap;
    }
    return snap;
}

private void postShmDoCmd(int pin, int state) nothrow @nogc {
    if (g_ioShm is null || pin < 0 || pin > 7) return;
    size_t idx = cast(size_t)pin;
    int clean = state != 0 ? 1 : 0;
    atomicStore!(MemoryOrder.raw)(g_ioShm.pins[idx].do_cmd, clean);
    atomicOp!"+="(g_ioShm.pins[idx].cmd_gen, 1U);
}

private void postShmAoCmd(int pin, double voltsOrCounts) nothrow @nogc {
    if (g_ioShm is null || pin < 0 || pin > 7) return;
    size_t idx = cast(size_t)pin;
    double spanMax = (g_ioShm.pins[idx].span_mode == PIN_SPAN_2V5) ? 2.5 : 5.0;
    double v = voltsOrCounts;
    if (v > 5.0001) {
        // Interpret raw 12-bit counts (> 5.0) proportionally to the channel span
        double c = v > 4095.0 ? 4095.0 : v;
        v = (c / 4095.0) * spanMax;
    }
    if (v < 0.0) v = 0.0;
    if (v > spanMax) v = spanMax;
    ulong bits = *cast(const ulong*)&v;
    atomicStore!(MemoryOrder.raw)(*cast(shared ulong*)&g_ioShm.pins[idx].ao_volts_cmd, bits);
    atomicOp!"+="(g_ioShm.pins[idx].cmd_gen, 1U);
}

extern(C) export bool dell3001_writeReg16(ubyte reg, ushort val) nothrow @nogc {
    if (g_ioShm !is null) return false;
    if (g_i2cFd < 0) return false;
    ubyte[3] buf;
    buf[0] = reg;
    buf[1] = cast(ubyte)((val >> 8) & 0xFF);
    buf[2] = cast(ubyte)(val & 0xFF);
    return write(g_i2cFd, buf.ptr, 3) == 3;
}

extern(C) export int dell3001_readConfigReg(ubyte reg) nothrow @nogc {
    if (g_ioShm !is null) return -1;
    if (g_i2cFd < 0) return -1;
    ubyte pointerByte = cast(ubyte)(0x70 | (reg & 0x0F));
    if (write(g_i2cFd, &pointerByte, 1) != 1) return -1;
    ubyte[2] buf;
    if (read(g_i2cFd, buf.ptr, 2) != 2) return -1;
    return (cast(int)buf[0] << 8) | cast(int)buf[1];
}

extern(C) export bool dell3001_init(const(char)* i2cBusPath = DEFAULT_I2C_BUS.ptr, bool range5V = true) nothrow @nogc {
    // Prefer zero-contention /dev/shm/mech_io whenever mech-driverd is active
    if (dell3001_attachShm()) return true;

    if (g_ad5593Init && g_i2cFd >= 0) return true;
    g_i2cFd = open(i2cBusPath !is null ? i2cBusPath : DEFAULT_I2C_BUS.ptr, O_RDWR | O_CLOEXEC_LINUX);
    if (g_i2cFd < 0) return false;
    halSetCloexec(g_i2cFd);
    if (ioctl(g_i2cFd, I2C_SLAVE, AD5593R_ADDR) < 0) {
        close(g_i2cFd);
        g_i2cFd = -1;
        return false;
    }

    dell3001_writeReg16(REG_PD_REF_CTRL, PD_EN_REF);
    if (range5V) {
        g_vrefMaxVolts = 5.0;
        dell3001_writeReg16(REG_GEN_CTRL, GEN_ADC_BUF_EN | GEN_ADC_RANGE_2X | GEN_DAC_RANGE_2X);
    } else {
        g_vrefMaxVolts = 2.5;
        dell3001_writeReg16(REG_GEN_CTRL, GEN_ADC_BUF_EN);
    }

    g_shadowAdc      = 0x0000; dell3001_writeReg16(REG_ADC_CONFIG,  0x0000);
    g_shadowDac      = 0x0000; dell3001_writeReg16(REG_DAC_CONFIG,  0x0000);
    g_shadowOutEn    = 0x0000; dell3001_writeReg16(REG_GPIO_OUT_EN, 0x0000);
    g_shadowOutState = 0x0000; dell3001_writeReg16(REG_GPIO_SET,    0x0000);
    dell3001_writeReg16(REG_PULLDOWN,    0x00FF);
    dell3001_writeReg16(REG_OPEN_DRAIN,  0x0000);
    dell3001_writeReg16(REG_THREE_STATE, 0x0000);

    g_ad5593Init = true;
    return true;
}

extern(C) export void dell3001_forceSafeState() nothrow @nogc {
    if (dell3001_attachShm()) {
        PinSnap[8] snaps;
        readShmAllPins(snaps);
        for (size_t ch = 0; ch < 8; ch++) {
            g_lastScanDo[ch] = snaps[ch].safe_val >= 0.5 ? 1 : 0;
            g_lastScanAo[ch] = snaps[ch].safe_val;
        }
        atomicOp!"+="(g_ioShm.safe_off_req, 1U);
        return;
    }

    g_shadowOutState = 0x0000;
    g_shadowOutEn    = 0x0000;
    g_shadowDac      = 0x0000;
    g_shadowAdc      = 0x0000;
    if (g_i2cFd < 0) return;
    for (ubyte ch = 0; ch < 8; ch++) {
        dell3001_writeReg16(cast(ubyte)(0x10 + ch), 0x0000);
    }
    dell3001_writeReg16(REG_GPIO_SET,    0x0000);
    dell3001_writeReg16(REG_GPIO_OUT_EN, 0x0000);
    dell3001_writeReg16(REG_DAC_CONFIG,  0x0000);
    dell3001_writeReg16(REG_ADC_CONFIG,  0x0000);
}

extern(C) export bool dell3001_digitalWrite(int pin, int state) nothrow @nogc {
    if (pin < 0 || pin > 7) return false;
    if (dell3001_attachShm()) {
        int clean = state != 0 ? 1 : 0;
        g_lastScanDo[pin] = clean;
        postShmDoCmd(pin, clean);
        return true;
    }

    if (!g_ad5593Init) dell3001_init();
    if (g_i2cFd < 0) return false;

    ushort mask    = cast(ushort)(1 << pin);
    ushort invMask = cast(ushort)(~mask);

    if ((g_shadowOutEn & mask) == 0) {
        g_shadowAdc   &= invMask; dell3001_writeReg16(REG_ADC_CONFIG,  g_shadowAdc);
        g_shadowDac   &= invMask; dell3001_writeReg16(REG_DAC_CONFIG,  g_shadowDac);
        g_shadowOutEn |= mask;    dell3001_writeReg16(REG_GPIO_OUT_EN, g_shadowOutEn);
    }

    if (state != 0) g_shadowOutState |= mask;
    else            g_shadowOutState &= invMask;

    return dell3001_writeReg16(REG_GPIO_SET, g_shadowOutState);
}

extern(C) export int dell3001_digitalRead(int pin) nothrow @nogc {
    if (pin < 0 || pin > 7) return 0;
    if (dell3001_attachShm()) {
        PinSnap s = readShmSinglePin(pin);
        if (s.mode == PIN_MODE_DO) return s.do_actual != 0 ? 1 : 0;
        if (s.mode == PIN_MODE_AI) return s.ai_raw > 200 ? 1 : 0;
        return s.di_val != 0 ? 1 : 0;
    }

    if (!g_ad5593Init) dell3001_init();
    if (g_i2cFd < 0) return 0;

    ushort mask    = cast(ushort)(1 << pin);
    ushort invMask = cast(ushort)(~mask);

    if ((g_shadowOutEn & mask) != 0 || (g_shadowAdc & mask) != 0 || (g_shadowDac & mask) != 0) {
        g_shadowOutEn &= invMask; dell3001_writeReg16(REG_GPIO_OUT_EN, g_shadowOutEn);
        g_shadowAdc   &= invMask; dell3001_writeReg16(REG_ADC_CONFIG,  g_shadowAdc);
        g_shadowDac   &= invMask; dell3001_writeReg16(REG_DAC_CONFIG,  g_shadowDac);
    }

    int regVal = dell3001_readConfigReg(REG_GPIO_IN);
    if (regVal < 0) return 0;
    return (regVal >> pin) & 0x01;
}

extern(C) export int dell3001_analogReadRaw(int pin) nothrow @nogc {
    if (pin < 0 || pin > 7) return -1;
    if (dell3001_attachShm()) {
        PinSnap s = readShmSinglePin(pin);
        if (s.mode == PIN_MODE_AO) return cast(int)s.ao_raw;
        return cast(int)s.ai_raw;
    }

    if (!g_ad5593Init) dell3001_init();
    if (g_i2cFd < 0) return -1;

    ushort mask    = cast(ushort)(1 << pin);
    ushort invMask = cast(ushort)(~mask);

    if ((g_shadowAdc & mask) == 0) {
        g_shadowOutEn &= invMask; dell3001_writeReg16(REG_GPIO_OUT_EN, g_shadowOutEn);
        g_shadowDac   &= invMask; dell3001_writeReg16(REG_DAC_CONFIG,  g_shadowDac);
        g_shadowAdc   |= mask;    dell3001_writeReg16(REG_ADC_CONFIG,  g_shadowAdc);
    }

    if (!dell3001_writeReg16(REG_ADC_SEQ, cast(ushort)(0x0200 | mask))) return -1;

    ubyte pointerByte = 0x40;
    if (write(g_i2cFd, &pointerByte, 1) != 1) return -1;

    ubyte[2] buf;
    if (read(g_i2cFd, buf.ptr, 2) != 2) return -1; // Mandatory dummy read
    if (read(g_i2cFd, buf.ptr, 2) != 2) return -1; // Live 12-bit conversion read

    return ((cast(int)buf[0] & 0x0F) << 8) | cast(int)buf[1];
}

extern(C) export double dell3001_analogReadVolts(int pin) nothrow @nogc {
    if (pin < 0 || pin > 7) return 0.0;
    if (dell3001_attachShm()) {
        PinSnap s = readShmSinglePin(pin);
        if (s.mode == PIN_MODE_AO) return s.ao_volts_actual;
        return s.ai_volts;
    }

    int raw = dell3001_analogReadRaw(pin);
    if (raw < 0) return 0.0;
    return (cast(double)raw / 4095.0) * g_vrefMaxVolts;
}

extern(C) export bool dell3001_analogWrite(int pin, double val) nothrow @nogc {
    if (pin < 0 || pin > 7) return false;
    if (dell3001_attachShm()) {
        g_lastScanAo[pin] = val;
        postShmAoCmd(pin, val);
        return true;
    }

    if (!g_ad5593Init) dell3001_init();
    if (g_i2cFd < 0) return false;

    ushort mask    = cast(ushort)(1 << pin);
    ushort invMask = cast(ushort)(~mask);

    if ((g_shadowDac & mask) == 0) {
        g_shadowOutEn &= invMask; dell3001_writeReg16(REG_GPIO_OUT_EN, g_shadowOutEn);
        g_shadowAdc   &= invMask; dell3001_writeReg16(REG_ADC_CONFIG,  g_shadowAdc);
        g_shadowDac   |= mask;    dell3001_writeReg16(REG_DAC_CONFIG,  g_shadowDac);
    }

    int counts = 0;
    if (val <= g_vrefMaxVolts && val >= 0.0) {
        counts = cast(int)((val / g_vrefMaxVolts) * 4095.0 + 0.5);
    } else {
        counts = cast(int)(val + 0.5);
    }
    if (counts < 0)    counts = 0;
    if (counts > 4095) counts = 4095;

    ubyte dacReg = cast(ubyte)(0x10 + pin);
    return dell3001_writeReg16(dacReg, cast(ushort)(counts & 0x0FFF));
}

// Standard SDK aliases exported directly by the cartridge
extern(C) export int digitalRead(int pin) nothrow @nogc {
    return dell3001_digitalRead(pin);
}

extern(C) export bool digitalWrite(int pin, int state) nothrow @nogc {
    return dell3001_digitalWrite(pin, state);
}

extern(C) export double analogRead(int pin) nothrow @nogc {
    return dell3001_analogReadVolts(pin);
}

extern(C) export bool analogWrite(int pin, double val) nothrow @nogc {
    return dell3001_analogWrite(pin, val);
}

extern(C) export int mech_board_init() nothrow @nogc {
    for (size_t ch = 0; ch < 8; ch++) {
        g_lastScanDo[ch] = -1;
        g_lastScanAo[ch] = -1.0;
    }
    if (dell3001_attachShm()) return 0;
    return dell3001_init() ? 0 : 0; // Return 0 even in shadow simulation if hardware absent
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
    if (dell3001_attachShm()) {
        PinSnap[8] snaps;
        readShmAllPins(snaps);
        for (size_t ch = 0; ch < 8; ch++) {
            ubyte m = snaps[ch].mode;
            if (m == PIN_MODE_DI) {
                if (di_state !is null) di_state[ch] = snaps[ch].di_val != 0 ? 1 : 0;
            } else if (m == PIN_MODE_AI) {
                if (ai_val !is null) ai_val[ch] = snaps[ch].ai_volts;
                if (di_state !is null) di_state[ch] = snaps[ch].ai_raw > 200 ? 1 : 0;
            } else if (m == PIN_MODE_DO) {
                if (do_state !is null) {
                    int desired = do_state[ch] != 0 ? 1 : 0;
                    if (desired != g_lastScanDo[ch]) {
                        g_lastScanDo[ch] = desired;
                        postShmDoCmd(cast(int)ch, desired);
                    }
                }
                if (di_state !is null) di_state[ch] = snaps[ch].do_actual != 0 ? 1 : 0;
            } else if (m == PIN_MODE_AO) {
                if (ao_val !is null) {
                    double desiredAo = ao_val[ch];
                    double diff = desiredAo - g_lastScanAo[ch];
                    if (diff < 0.0) diff = -diff;
                    if (g_lastScanAo[ch] < 0.0 || diff > 0.0005) {
                        g_lastScanAo[ch] = desiredAo;
                        postShmAoCmd(cast(int)ch, desiredAo);
                    }
                }
            }
        }
        return;
    }

    // Direct I2C fallback ONLY when /dev/shm/mech_io is absent and /dev/i2c-2 is open
    if (g_i2cFd < 0) return;
    for (int ch = 0; ch < 8; ch++) {
        ushort mask = cast(ushort)(1 << ch);
        if ((g_shadowAdc & mask) != 0 && ai_val !is null) {
            ai_val[ch] = dell3001_analogReadVolts(ch);
        } else if ((g_shadowDac & mask) != 0 && ao_val !is null) {
            dell3001_analogWrite(ch, ao_val[ch]);
        } else if ((g_shadowOutEn & mask) != 0 && do_state !is null) {
            dell3001_digitalWrite(ch, do_state[ch] != 0 ? 1 : 0);
        } else if (di_state !is null) {
            di_state[ch] = cast(ubyte)(dell3001_digitalRead(ch) != 0 ? 1 : 0);
        }
    }
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    dell3001_forceSafeState();
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    dell3001_forceSafeState();
    if (g_ioShm !is null) {
        munmap(g_ioShm, MechIoShm.sizeof);
        g_ioShm = null;
    }
    if (g_ioShmFd >= 0) {
        close(g_ioShmFd);
        g_ioShmFd = -1;
    }
    if (g_i2cFd >= 0) {
        close(g_i2cFd);
        g_i2cFd = -1;
    }
    g_ad5593Init = false;
}
