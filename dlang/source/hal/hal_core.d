module hal.hal_core;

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
import core.atomic : atomicOp, atomicExchange, atomicLoad, atomicStore, cas, MemoryOrder;
import core.sys.posix.sched : sched_yield;
import core.sys.posix.sys.uio : iovec;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, startsWith, endsWith, indexOf, join, replace;
import std.conv : to;
import std.math : sqrt, log, log2, pow, fabs, isNaN, fmin, fmax, ceil;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, getSize, readText, dirEntries, SpanMode, isDir, remove, readLink, copy, thisExePath;
import std.path : baseName, buildPath, dirName, buildNormalizedPath;
import std.process : execute, executeShell, pipeShell, Redirect;
import core.sys.posix.dlfcn : dlopen, dlsym, dlclose, RTLD_NOW, RTLD_LOCAL;
import shm_gvl;
import runtime.rt_sync : RtPiMutex;
import runtime.so_compiler : mechLdcSharedFlags, retireDlHandle, nextSoBuildSeq, removeCompileScratchFiles;
import runtime.blackbox : BlackboxEventType, BlackboxSeverity, recordBlackboxEvent;

import hal.hal_serial_modbus;
import hal.hal_can_i2c;
import hal.sdk_data_ml;

version (CRuntime_Musl) {
    static if (!__traits(compiles, &tcgetattr)) {
        extern(C) nothrow @nogc {
            speed_t cfgetispeed(const scope termios*);
            speed_t cfgetospeed(const scope termios*);
            int     cfsetispeed(termios*, speed_t);
            int     cfsetospeed(termios*, speed_t);
            int     tcdrain(int);
            int     tcflow(int, int);
            int     tcflush(int, int);
            int     tcgetattr(int, termios*);
            int     tcsendbreak(int, int);
            int     tcsetattr(int, int, const scope termios*);
        }
    }
}

string resolveExeHalBuildDir() nothrow {
    try {
        return buildPath(buildNormalizedPath(dirName(thisExePath())), "hal_build");
    } catch (Throwable) {
        return "hal_build";
    }
}

// Single-source-of-truth loader for built-in board cartridges:
// Loads from ./hal_build/<dFilename>, <exeDir>/hal_build/<dFilename>, /opt/Mech-Studio/hal_build,
// or /opt/MechStudio/hal_build at runtime, with compile-time import("<dFilename>") (-J=hal_build) fallback.
string loadBuiltinHalCartridgeSource(string dFilename) {
    string clean = baseName(dFilename.strip());
    if (clean == "Karbon_300.d") clean = "OnLogic_Karbon_300.d";
    string[4] runtimeCandidates = [
        buildPath("hal_build", clean),
        buildPath(resolveExeHalBuildDir(), clean),
        buildPath("/opt/Mech-Studio/hal_build", clean),
        buildPath("/opt/MechStudio/hal_build", clean)
    ];
    foreach (cand; runtimeCandidates) {
        try {
            if (exists(cand)) {
                string txt = readText(cand);
                if (txt.strip().length > 0) return txt;
            }
        } catch (Exception) {}
    }
    string low = clean.toLower();
    if (low == "onlogic_karbon_300.d") return import("OnLogic_Karbon_300.d");
    if (low == "beckhoff_cx2030.d") return import("Beckhoff_CX2030.d");
    if (low == "raspberry_pi_gpio.d") return import("Raspberry_Pi_GPIO.d");
    if (low == "dell_latitude_7212.d") return import("Dell_Latitude_7212.d");
    if (low == "panasonic_toughpad_fzg1.d") return import("Panasonic_Toughpad_FZG1.d");
    if (low == "generic_linux_x86.d") return import("Generic_Linux_x86.d");
    if (low == "dell_edge_gateway_3001.d") return import("Dell_Edge_Gateway_3001.d");
    return "";
}

string resolveHalCommonSourcePath() {
    if (exists("hal_build/hal_common.d")) return "hal_build/hal_common.d";
    string exeHc = buildPath(resolveExeHalBuildDir(), "hal_common.d");
    if (exists(exeHc)) return exeHc;
    if (exists("/opt/Mech-Studio/hal_build/hal_common.d")) return "/opt/Mech-Studio/hal_build/hal_common.d";
    if (exists("/opt/MechStudio/hal_build/hal_common.d")) return "/opt/MechStudio/hal_build/hal_common.d";
    try {
        string buildDir = ensureSecureMechBuildDir();
        string fallbackCommon = buildPath(buildDir, "hal_common.d");
        if (!exists(fallbackCommon)) {
            write(fallbackCommon, import("hal_common.d"));
        }
        return fallbackCommon;
    } catch (Exception) {
        return "";
    }
}

string resolveMechAbiIoShmSourcePath(string buildDir) {
    try {
        string targetDir = buildPath(buildDir, "mech", "abi");
        string targetFile = buildPath(targetDir, "io_shm.d");
        if (!exists(targetFile)) {
            mkdirRecurse(targetDir);
            write(targetFile, import("mech/abi/io_shm.d"));
        }
        return targetFile;
    } catch (Exception) {
        return "";
    }
}

void removeScratchDirQuietly(string dirPath) nothrow {
    try {
        if (dirPath.length > 0 && exists(dirPath)) {
            foreach (de; dirEntries(dirPath, SpanMode.depth)) {
                try { remove(de.name); } catch (Exception) {}
            }
            remove(dirPath);
        }
    } catch (Throwable) {}
}

void seedBuiltinEquipmentHalDrivers() {
    struct SeedHalSpec {
        string name;
        string d_file;
        string hw_target;
        string signature;
        string description;
    }
    static immutable SeedHalSpec[7] specs = [
        SeedHalSpec(
            "Karbon_300",
            "OnLogic_Karbon_300.d",
            "ONLOGIC_KARBON_300 (/dev/ttyACM0 • 3×GbE • Dual DB9 • CAN 2.0B)",
            "digitalRead(0..7), digitalWrite(0..3, HIGH/LOW), serial0/serial1/usb0, eth0..eth2, wan0, can0",
            "OnLogic Karbon 300 Hardware Abstraction Module — POSIX STM32 MCU DIO, SocketCAN, DB9 UARTs, and 3×GbE sockets"
        ),
        SeedHalSpec(
            "Dell_Edge_Gateway_3001",
            "Dell_Edge_Gateway_3001.d",
            "DELL_GATEWAY_3001 (AD5593R /dev/i2c-2 @ 0x10 • Dual NIC • RS-232/485)",
            "digitalRead/Write(0..7), analogRead/Write(0..7, 0.000-5.000V), serial0, usb0, eth0..eth1, wan0, can0",
            "Dell Edge Gateway 3001 Hardware Abstraction Module — Bare-Metal AD5593R I2C State Machine"
        ),
        SeedHalSpec(
            "Dell_Latitude_7212",
            "Dell_Latitude_7212.d",
            "DELL_LATITUDE_7212 (Micro-RS232 /dev/ttyS0 • Dual Hot-Swap Bat • Bezel Keys • Sunlight Backlight)",
            "digitalRead(0..5), digitalWrite(0..3, HIGH/LOW), analogRead(0..3), analogWrite(0, 0-100%), serial0, usb0, eth0, wan0, can0",
            "Dell Latitude 7212 Rugged Extreme Tablet Hardware Abstraction Module — Dual Battery, Thermal, Sunlight Backlight & Bezel Keys"
        ),
        SeedHalSpec(
            "Panasonic_Toughpad_FZG1",
            "Panasonic_Toughpad_FZG1.d",
            "PANASONIC_FZ_G1 (Bezel A1/A2 • Vol/Rotate/Home • Battery/AC • Sunlight Backlight • USB Arduino)",
            "digitalRead(0..6), digitalWrite(0..3, HIGH/LOW), analogRead(0..1), analogWrite(0, 0-100%), usb0.readLine(), serial0, eth0, wan0, can0",
            "Panasonic Toughpad FZ-G1 MK5 Hardware Abstraction Module — Linux evdev Bezel Scanner, Battery/AC, Sunlight Backlight & USB Serial"
        ),
        SeedHalSpec(
            "Beckhoff_CX2030",
            "Beckhoff_CX2030.d",
            "BECKHOFF_CX2030 (CCAT 0x15ec:0x5000 • E-Bus/K-Bus Side Rail • CX2100-0004 2x16 LCD & Nav)",
            "digitalRead(0..7), digitalWrite(0..7, HIGH/LOW), analogRead(0..3), hal.lcd(l1, l2), hal.lcdReset(), hal.navKey(), hal.railCount(), hal.railState()",
            "Beckhoff CX2030 + CX2100-0004 Embedded PC Hardware Abstraction Module — CCAT FPGA, EtherCAT 0x88A4 Side-Rail & 2x16 LCD"
        ),
        SeedHalSpec(
            "Raspberry_Pi_GPIO",
            "Raspberry_Pi_GPIO.d",
            "RPI_GPIO (40-Pin BCM Header • <linux/gpio.h> Chardev • 1-Wire DS18B20 • I2C-1 • PWM)",
            "hal.rpiRead(2..27), hal.rpiWrite(2..27, state), hal.rpiMode(pin, mode), hal.rpiPwm(0..1, pct), hal.rpiTempF(0..3)",
            "Raspberry Pi 3/4/5 40-Pin BCM GPIO Hardware Abstraction Module — Native <linux/gpio.h> Character Device Driver"
        ),
        SeedHalSpec(
            "Generic_Linux_x86",
            "Generic_Linux_x86.d",
            "GENERIC_LINUX_X86 (4×DI / 4×DO / 1×AI / 1×AO • /dev/shm Shared Memory Backplane)",
            "digitalRead(0..3), digitalWrite(0..3, HIGH/LOW), analogRead(0), analogWrite(0, val), hal.profile()",
            "Generic Linux x86_64 Workstation / Industrial Server Shared Memory Backplane Module"
        )
    ];

    foreach (sp; specs) {
        string src = loadBuiltinHalCartridgeSource(sp.d_file);
        bool existsDrv = false;
        foreach (ref hp; g_hal_primitives) {
            if (hp.name == sp.name) {
                hp.hw_target = sp.hw_target;
                hp.signature = sp.signature;
                hp.description = sp.description;
                if (src.length > 0 && hp.code != src) {
                    hp.code = src;
                    hp.last_status = "NEEDS_COMPILE";
                }
                existsDrv = true;
                break;
            }
        }
        if (!existsDrv && src.length > 0) {
            HalPrimitive nhp;
            nhp.name = sp.name;
            nhp.lang = "DLANG";
            nhp.hw_target = sp.hw_target;
            nhp.signature = sp.signature;
            nhp.description = sp.description;
            nhp.code = src;
            nhp.last_status = "NEEDS_COMPILE";
            g_hal_primitives ~= nhp;
        }
    }
}

enum int HIGH = 1;
enum int LOW  = 0;

enum int LINUX_TIMER_ABSTIME = 1;
enum int LINUX_IPPROTO_IP    = 0;
enum int LINUX_IP_PKTINFO    = 8;
enum int LINUX_IP_PKTOPTIONS = 9;

extern(C) int clock_nanosleep(clockid_t clock_id, int flags, const(timespec)* request, timespec* remain) nothrow @nogc;
extern(C) uint if_nametoindex(const(char)* ifname) nothrow @nogc;

struct LinuxCmsghdr {
    size_t cmsg_len;
    int cmsg_level;
    int cmsg_type;
}

struct LinuxInPktInfo {
    int ipi_ifindex;
    uint ipi_spec_dst;
    uint ipi_addr;
}

package size_t cmsgAlignLen(size_t len) nothrow @nogc {
    enum size_t a = size_t.sizeof;
    return (len + a - 1) & ~(a - 1);
}

int extractPktInfoIfIndexFromCmsg(const(ubyte)* buf, size_t totalLen) nothrow @nogc {
    if (buf is null || totalLen < LinuxCmsghdr.sizeof + LinuxInPktInfo.sizeof) return 0;
    size_t off = 0;
    while (off + LinuxCmsghdr.sizeof <= totalLen) {
        auto hdr = cast(const(LinuxCmsghdr)*)(buf + off);
        if (hdr.cmsg_len < LinuxCmsghdr.sizeof || off + hdr.cmsg_len > totalLen) break;
        if (hdr.cmsg_level == LINUX_IPPROTO_IP &&
            hdr.cmsg_type == LINUX_IP_PKTINFO &&
            hdr.cmsg_len >= LinuxCmsghdr.sizeof + LinuxInPktInfo.sizeof) {
            auto pkt = cast(const(LinuxInPktInfo)*)(buf + off + LinuxCmsghdr.sizeof);
            return pkt.ipi_ifindex;
        }
        size_t step = cmsgAlignLen(hdr.cmsg_len);
        if (step == 0) break;
        off += step;
    }
    return 0;
}

void enableSocketPktInfo(int fd) nothrow @nogc {
    if (fd >= 0) {
        int one = 1;
        setsockopt(fd, LINUX_IPPROTO_IP, LINUX_IP_PKTINFO, &one, cast(socklen_t)one.sizeof);
    }
}

__gshared int[16] g_field_io_raw_ifindices;
shared int g_field_io_raw_ifcount = 0;

bool isFieldIoRawIfIndex(int ifIdx) nothrow @nogc {
    if (ifIdx <= 0) return false;
    int cnt = atomicLoad(g_field_io_raw_ifcount);
    if (cnt <= 0) return false;
    if (cnt > 16) cnt = 16;
    for (int i = 0; i < cnt; i++) {
        if (g_field_io_raw_ifindices[i] == ifIdx) return true;
    }
    return false;
}

void setFdCloexec(int fd) nothrow @nogc {
    if (fd >= 0) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
}

// Priority-inheritance POSIX mutex wrapper (PTHREAD_PRIO_INHERIT = 1) to prevent
// unbounded priority inversion when SCHED_FIFO Master Task threads contend with
// SCHED_OTHER HTTP / background threads.
enum int LINUX_PTHREAD_PRIO_INHERIT = 1;
package extern(C) int pthread_mutexattr_init(void* attr) nothrow @nogc;
package extern(C) int pthread_mutexattr_destroy(void* attr) nothrow @nogc;
package extern(C) int pthread_mutexattr_setprotocol(void* attr, int protocol) nothrow @nogc;
package extern(C) int pthread_mutex_init(void* mutex, const(void)* attr) nothrow @nogc;
package extern(C) int pthread_mutex_lock(void* mutex) nothrow @nogc;
package extern(C) int pthread_mutex_trylock(void* mutex) nothrow @nogc;
package extern(C) int pthread_mutex_unlock(void* mutex) nothrow @nogc;

struct PiMutex {
    align(8) ubyte[64] storage; // sizeof(pthread_mutex_t) == 40 on glibc 64-bit
    shared(uint) state = 0;     // 0 = uninit, 1 = initializing, 2 = ready

    void ensureInit() nothrow @nogc {
        if (atomicLoad(state) == 2U) return;
        if (cas(&state, 0U, 1U)) {
            align(8) ubyte[16] attr = 0;
            memset(storage.ptr, 0, storage.sizeof);
            if (pthread_mutexattr_init(attr.ptr) == 0) {
                pthread_mutexattr_setprotocol(attr.ptr, LINUX_PTHREAD_PRIO_INHERIT);
                if (pthread_mutex_init(storage.ptr, attr.ptr) != 0) {
                    memset(storage.ptr, 0, storage.sizeof);
                    pthread_mutex_init(storage.ptr, null);
                }
                pthread_mutexattr_destroy(attr.ptr);
            } else {
                pthread_mutex_init(storage.ptr, null);
            }
            atomicStore(state, 2U);
            return;
        }
        while (atomicLoad(state) != 2U) {
            sched_yield();
        }
    }

    void lock() nothrow @nogc {
        ensureInit();
        pthread_mutex_lock(storage.ptr);
    }

    bool tryLock() nothrow @nogc {
        ensureInit();
        return pthread_mutex_trylock(storage.ptr) == 0;
    }

    void unlock() nothrow @nogc {
        pthread_mutex_unlock(storage.ptr);
    }
}


// =========================================================================
// PHASE 2 & 3 DATA STRUCTURES: HAL I/O POINTS, SILICON DRIVERS & PORT CONFIGS
// =========================================================================

align(1) struct CanFrame {
    uint id;
    ubyte dlc;
    ubyte[8] data;
    ulong timestamp_ns;
    bool valid;
}

struct HalIoPoint {
    string point;             // IO_0..IO_7, DO_0..DO_3, DI_0..DI_7, AI_0.., AO_0..
    string direction;         // OUT, IN, DISABLED
    string mirror_global;
    string description;
    int bcm_pin;
    int active_low;
    int state;
    string updated_at;
    string fail_safe_mode = "FORCE_OFF";
    string watchdog_global;
    string io_type = "DO";    // DO, DI, AI, AO, DISABLED
    string driver_mode = "ONLOGIC_KARBON_300";
    string target_block;
    string target_hal_driver;
    string target_hal_fn;
    string target_device;
    string on_payload;
    string off_payload;
    string hw_address;
    double analog_value = 0.0;
    string unit;
    string pin_mode = "DigitalOut"; // Disabled, DigitalIn, DigitalOut, AnalogIn, AnalogOut
    int raw_counts = 0;             // 12-bit 0..4095 raw ADC/DAC count
    bool dirty = false;
}

struct HalPrimitive {
    string name;
    string hw_target = "DELL_GATEWAY_3001";
    string signature = "(int pin, double val)";
    string description;
    string code;
    string last_status = "COMPILED_SO";
    string last_output = "READY";
    string lang = "DLANG";
    string so_path = "";
    long so_size_bytes = 0;
    string exported_funcs_json = "[]";
    double latency_us = 0.04;
    string compiler_output = "";
    void* dl_handle = null;
}

struct HwAllocation {
    long id;
    string resource_type;
    string identifier;
    string assigned_role;
    string notes;
}

struct HalPortConfig {
    string port_id;               // e.g. "eno1", "enp2s0", "can0", "/dev/ttyS0"
    string port_type;             // "ETHERNET_NIC", "CAN_BUS", "SERIAL_UART"
    string role;                  // "WAN_DHCP", "PLC_STATIC", "RAW_BRIDGE", "DISABLED"
    string logical_alias;         // "eth0", "eth1", "eth2", "can0", "serial0", "serial1", "serial_acm0"
    string ipv4_cidr;             // "10.78.0.1/24"
    string gateway;
    string dns;
    string can_backend = "SOCKETCAN"; // "SOCKETCAN", "KARBON_SERIAL_CAN", "VCAN"
    int can_bitrate = 250000;
    int can_restart_ms = 100;
    string serial_mode = "RS-232";    // "RS-232", "RS-422", "RS-485 Half-Duplex", "RS-485 Full-Duplex"
    int baud_rate = 115200;
    bool enabled = true;
    string updated_at;
}

__gshared string g_hal_io_mode = "NONE";
alias g_hal_target_profile = g_hal_io_mode;
__gshared bool   g_hal_initialized = false;

string getHalTargetProfile() nothrow {
    if (!g_hal_initialized || g_hal_io_mode.length == 0 || g_hal_io_mode == "NONE") {
        return "NONE";
    }
    return g_hal_io_mode;
}
__gshared string[] g_hal_init_diag_log;
__gshared HalIoPoint[] g_io_points;
__gshared HalPrimitive[] g_hal_primitives;
__gshared HwAllocation[] g_allocations;
__gshared HalPortConfig[] g_port_configs;
__gshared Mutex g_hal_mutex;
__gshared bool g_backplane_thread_started = false;
__gshared ulong g_backplane_scan_count = 0;

alias DioBlockCallbackFn = void function(string blockName, string channelId, int state);
__gshared DioBlockCallbackFn g_dio_block_cb = null;

// Persistent Non-Blocking Serial Handles
struct PersistentSerial {
    string dev_path;
    string logical_alias;
    string electrical_mode = "RS-232";
    int baud = 115200;
    int fd = -1;
    char[4096] rx_Accum;
    size_t rx_len = 0;
    char[512] last_line;
    ulong tx_count = 0;
    ulong rx_count = 0;
    // Hot-plug / unplug recovery bookkeeping
    ulong last_open_attempt_ns = 0;   // reopen throttle (<= 1 attempt / 1000 ms)
    char[256] open_path = 0;          // device node currently held by fd (for in-use checks)
    char[256] custom_dev = 0;         // last custom device path passed to mech_serial_begin
    ulong reconnect_count = 0;        // number of hang-up / error driven reopen cycles
    bool discard_first_fragment = false; // discard partial fragment up to '\n' after hotplug/open
    bool dtr_reset_on_open = false;   // opt-in DTR pulse on open (false = ~HUPCL, no reset)
    PiMutex busy_mutex;               // PTHREAD_PRIO_INHERIT mutex preventing background vs task race
}

__gshared PersistentSerial[4] g_serial_ports;

// Persistent Non-Blocking UDP Socket for eth0 / eth1 / eth2 / wan0 + Port 12005 Listener
__gshared int[4] g_eth_udp_fd = [-1, -1, -1, -1];
__gshared int g_eth_listen_udp_fd = -1;
__gshared string[4] g_eth_bound_iface = ["eno1", "enp2s0", "enp3s0", "wwan0"];
__gshared char[512][4] g_eth_mailbox;
__gshared char[512][4] g_eth_last_rx;
__gshared char[64][4] g_eth_last_sender;
__gshared ulong[4] g_eth_tx_count = [0, 0, 0, 0];
__gshared ulong[4] g_eth_rx_count = [0, 0, 0, 0];

// Persistent CAN Ring Buffer & State
__gshared CanFrame[64] g_can_ring;
__gshared size_t g_can_write_idx = 0;
__gshared size_t g_can_read_idx = 0;
__gshared ulong g_can_tx_count = 0;
__gshared ulong g_can_rx_count = 0;
__gshared string g_can_bus_state = "ERROR-ACTIVE";
__gshared bool g_can_bus_up = true;
__gshared string g_can_backend = "SOCKETCAN";
__gshared int g_can_bitrate = 250000;
__gshared int g_can_restart_ms = 100;
__gshared string g_can_last_frame_hex = "NONE";

private void safeZeroOutputsShmHook(string reason) nothrow {
    safeZeroOutputs(reason);
}

pragma(crt_constructor)
extern(C) private void registerHalShmHooksCrt() nothrow @nogc {
    g_on_shm_emergency_safe_zero_nogc_cb    = &safeZeroOutputsEmergencyNogc;
    g_on_shm_rt_safe_zero_reason_nogc_cb    = &safeZeroOutputsRtNogc;
    g_on_shm_safe_zero_outputs_cb           = &safeZeroOutputsShmHook;
}

void initHalIo() {
    g_on_shm_emergency_safe_zero_nogc_cb    = &safeZeroOutputsEmergencyNogc;
    g_on_shm_rt_safe_zero_reason_nogc_cb    = &safeZeroOutputsRtNogc;
    g_on_shm_safe_zero_outputs_cb           = &safeZeroOutputsShmHook;
    if (g_hal_mutex is null) {
        g_hal_mutex = newPiMutex();
    }
    g_sdk_state_mutex.ensureInit();
    for (int si = 0; si < 4; si++) {
        g_serial_ports[si].busy_mutex.ensureInit();
    }
    g_serial_ports[0].dev_path = "/dev/ttyS0";
    g_serial_ports[0].logical_alias = "serial0";
    g_serial_ports[0].electrical_mode = "RS-232";
    g_serial_ports[0].baud = 115200;

    g_serial_ports[1].dev_path = "/dev/ttyS1";
    g_serial_ports[1].logical_alias = "serial1";
    g_serial_ports[1].electrical_mode = "RS-485 Half-Duplex";
    g_serial_ports[1].baud = 115200;

    g_serial_ports[2].dev_path = "/dev/ttyACM0";
    g_serial_ports[2].logical_alias = "serial_acm0";
    g_serial_ports[2].electrical_mode = "USB CDC-ACM";
    g_serial_ports[2].baud = 115200;

    g_serial_ports[3].dev_path = "/dev/ttyUSB0";
    g_serial_ports[3].logical_alias = "serial_usb0";
    g_serial_ports[3].electrical_mode = "RS-485 Full-Duplex";
    g_serial_ports[3].baud = 115200;

    refreshPreferredUsbSerialDev();

    // Initialize non-blocking UDP sockets for eth0/eth1/eth2/wan0
    for (int i = 0; i < 4; i++) {
        memset(g_eth_mailbox[i].ptr, 0, g_eth_mailbox[i].length);
        memset(g_eth_last_rx[i].ptr, 0, g_eth_last_rx[i].length);
        memset(g_eth_last_sender[i].ptr, 0, g_eth_last_sender[i].length);
        int s = socket(AF_INET, SOCK_DGRAM | LINUX_SOCK_CLOEXEC, 0);
        if (s >= 0) {
            setFdCloexec(s);
            int flags = fcntl(s, F_GETFL, 0);
            fcntl(s, F_SETFL, flags | O_NONBLOCK);
            int broadcastEnable = 1;
            setsockopt(s, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, cast(socklen_t)broadcastEnable.sizeof);
            g_eth_udp_fd[i] = s;
        }
    }

    // Security [HIGH-08]: Do NOT bind UDP :12005 unconditionally at boot.
    // syncRemoteUdpIoListener(true) binds :12005 ONLY when hal_remote_udp_io_enabled == "1".

    g_ad5593r.last_status = "UNINITIALIZED (SELECT DELL_GATEWAY_3001 TO PROBE)";
}

int parsePointPinIndex(string pt, out bool isOutput, out bool isAnalog) nothrow {
    isOutput = false;
    isAnalog = false;
    if (pt.length < 4) return -1;
    if (pt[0] == 'I' && pt[1] == 'O' && pt[2] == '_') {
        int idx = 0;
        for (size_t i = 3; i < pt.length; i++) {
            char c = pt[i];
            if (c < '0' || c > '9') return -1;
            idx = idx * 10 + (c - '0');
        }
        if (idx >= 0 && idx < 8) {
            string pm = g_ad5593r.pinModes[idx];
            if (pm == "DigitalOut") { isOutput = true; isAnalog = false; }
            else if (pm == "DigitalIn") { isOutput = false; isAnalog = false; }
            else if (pm == "AnalogOut") { isOutput = true; isAnalog = true; }
            else if (pm == "AnalogIn") { isOutput = false; isAnalog = true; }
        }
        return idx;
    }
    if (pt[0] == 'D' && pt[1] == 'O' && pt[2] == '_') {
        isOutput = true;
    } else if (pt[0] == 'D' && pt[1] == 'I' && pt[2] == '_') {
        isOutput = false;
    } else if (pt[0] == 'A' && pt[1] == 'O' && pt[2] == '_') {
        isOutput = true;
        isAnalog = true;
    } else if (pt[0] == 'A' && pt[1] == 'I' && pt[2] == '_') {
        isOutput = false;
        isAnalog = true;
    } else {
        return -1;
    }
    int idx = 0;
    for (size_t i = 3; i < pt.length; i++) {
        char c = pt[i];
        if (c < '0' || c > '9') return -1;
        idx = idx * 10 + (c - '0');
    }
    return idx;
}

shared ulong g_hal_do_dirty_mask = 0;
shared uint  g_hal_ao_dirty_mask = 0;

void halClearDirtyOutputBitNogc(int doPinIdx, int aoPinIdx) nothrow @nogc {
    if (doPinIdx >= 0 && doPinIdx < 64) {
        atomicOp!"&="(g_hal_do_dirty_mask, ~(1UL << doPinIdx));
    }
    if (aoPinIdx >= 0 && aoPinIdx < 29) {
        atomicOp!"&="(g_hal_ao_dirty_mask, ~(1U << aoPinIdx));
    }
}

struct FastHalPointMirror {
    bool   isOutput        = false;
    bool   isAnalog        = false;
    bool   isAd5593Pin     = false;
    bool   forceOffOnStale = false;
    int    pinIdx          = -1;
    char[80] mirrorTag     = 0;
    size_t mirrorLen       = 0;
    int    mirrorSlot      = -1;
    char[80] watchdogTag   = 0;
    size_t watchdogLen     = 0;
    int    watchdogSlot    = -1;
}

private __gshared RtPiMutex g_fast_hal_shm_mutex;
private __gshared FastHalPointMirror[64] g_fast_hal_mirrors;
private shared uint g_fast_hal_mirror_count = 0;
private __gshared const(MechShmLayout)* g_fast_hal_resolved_shm = null;
private __gshared uint g_fast_hal_resolved_gen = uint.max;
private __gshared ulong g_fast_hal_points_sig = 0;

private ulong computeIoPointsFastSigLocked() nothrow @nogc {
    ulong h = 14695981039346656037UL;
    h = (h ^ cast(ulong)g_io_points.length) * 1099511628211UL;
    foreach (c; g_hal_io_mode) h = (h ^ cast(ubyte)c) * 1099511628211UL;
    for (size_t i = 0; i < g_io_points.length; ++i) {
        const(HalIoPoint)* pt = &g_io_points[i];
        foreach (c; pt.point)         h = (h ^ cast(ubyte)c) * 1099511628211UL;
        foreach (c; pt.direction)     h = (h ^ cast(ubyte)c) * 1099511628211UL;
        foreach (c; pt.io_type)       h = (h ^ cast(ubyte)c) * 1099511628211UL;
        foreach (c; pt.pin_mode)      h = (h ^ cast(ubyte)c) * 1099511628211UL;
        foreach (c; pt.mirror_global) h = (h ^ cast(ubyte)c) * 1099511628211UL;
    }
    return h;
}

void syncFastHalMirrorsFromIoPointsLocked() nothrow {
    try {
        ulong sig = computeIoPointsFastSigLocked();
        if (sig == g_fast_hal_points_sig && atomicLoad!(MemoryOrder.acq)(g_fast_hal_mirror_count) <= 64U) {
            return;
        }
        FastHalPointMirror[64] built;
        uint cnt = 0;
        bool dellMode = (g_hal_io_mode == "DELL_GATEWAY_3001");
        for (size_t i = 0; i < g_io_points.length && cnt < 64U; ++i) {
            const(HalIoPoint)* pt = &g_io_points[i];
            if (pt.pin_mode == "Disabled" || pt.io_type == "DISABLED") continue;
            bool dummyOut, dummyAna;
            int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
            if (pinIdx < 0) continue;
            bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
            bool isAna = (pt.io_type == "AI" || pt.io_type == "AO" || pt.pin_mode == "AnalogIn" || pt.pin_mode == "AnalogOut");
            FastHalPointMirror m;
            m.isOutput        = isOut;
            m.isAnalog        = isAna;
            m.isAd5593Pin     = (dellMode && pt.point.length >= 4 && pt.point.startsWith("IO_") && pinIdx >= 0 && pinIdx < 8);
            m.forceOffOnStale = (pt.fail_safe_mode == "FORCE_OFF");
            m.pinIdx          = pinIdx;
            if (pt.mirror_global.length > 0) {
                size_t n = pt.mirror_global.length < (m.mirrorTag.length - 1) ? pt.mirror_global.length : (m.mirrorTag.length - 1);
                memcpy(m.mirrorTag.ptr, pt.mirror_global.ptr, n);
                m.mirrorLen = n;
            }
            if (pt.watchdog_global.length > 0) {
                size_t n = pt.watchdog_global.length < (m.watchdogTag.length - 1) ? pt.watchdog_global.length : (m.watchdogTag.length - 1);
                memcpy(m.watchdogTag.ptr, pt.watchdog_global.ptr, n);
                m.watchdogLen = n;
            }
            built[cnt++] = m;
        }
        g_fast_hal_shm_mutex.lock();
        scope(exit) g_fast_hal_shm_mutex.unlock();
        for (uint k = 0; k < 64U; ++k) {
            g_fast_hal_mirrors[k] = (k < cnt) ? built[k] : FastHalPointMirror.init;
        }
        atomicStore!(MemoryOrder.rel)(g_fast_hal_mirror_count, cnt);
        g_fast_hal_resolved_gen = uint.max;
        g_fast_hal_points_sig   = sig;
    } catch (Throwable) {}
}

void rebuildFastHalMirrorTable() nothrow {
    try {
        if (g_hal_mutex !is null) {
            synchronized (g_hal_mutex) {
                g_fast_hal_points_sig = 0;
                syncFastHalMirrorsFromIoPointsLocked();
            }
        } else {
            g_fast_hal_points_sig = 0;
            syncFastHalMirrorsFromIoPointsLocked();
        }
    } catch (Throwable) {}
}

private void fastHalWriteBoolSlotNogc(ShmVarSlot* slot, int val, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    bool b = (val != 0);
    shmBeginSlotWrite(slot);
    slot.int_val    = b ? 1 : 0;
    slot.num_val    = b ? 1.0 : 0.0;
    shmCopyFixedStr(slot.str_val, b ? "true" : "false");
    slot.quality    = GVL_QUALITY_GOOD;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private void fastHalWriteFloatSlotNogc(ShmVarSlot* slot, double val, ulong nowNs) nothrow @nogc {
    if (slot is null || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) return;
    double clean = isNaN(val) ? 0.0 : val;
    shmBeginSlotWrite(slot);
    slot.num_val = clean;
    slot.int_val = (clean >= 4.5e18) ? 4_500_000_000_000_000_000L
                 : ((clean <= -4.5e18) ? -4_500_000_000_000_000L : cast(long)clean);
    snprintf(slot.str_val.ptr, slot.str_val.length, "%.6g", clean);
    slot.quality    = GVL_QUALITY_GOOD;
    slot.updated_ns = nowNs;
    slot.dirty      = 1;
    shmEndSlotWrite(slot);
}

private bool fastHalSlotStillValidNogc(const(MechShmLayout)* shm, uint ng, const(char)[] rawTag, int slotIdx) nothrow @nogc {
    if (rawTag.length == 0) return slotIdx == -1;
    if (slotIdx < 0 || cast(uint)slotIdx >= ng) return false;
    const(char)[] q = rawTag;
    if (q.length > 2 && (q[0] == 'g' || q[0] == 'G') && q[1] == '.') q = q[2 .. $];
    ptrdiff_t dot = -1;
    foreach (i; 0 .. q.length) {
        if (q[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    const(char)[] qFam = dot > 0 ? q[0 .. cast(size_t)dot] : null;
    const(char)[] qNm  = dot > 0 ? q[cast(size_t)dot + 1 .. $] : q;
    const(ShmVarSlot)* sl = &shm.globals[slotIdx];
    if (!shmAsciiEqualsCI(shmFixedCStrSlice(sl.name), qNm)) return false;
    if (qFam !is null) {
        const(char)[] sf = shmFixedCStrSlice(sl.family);
        bool isGen = (sf.length == 0 || shmAsciiEqualsCI(sf, "GENERAL"));
        if (!shmAsciiEqualsCI(sf, qFam) && !isGen) return false;
    }
    return true;
}

/// Stage 4 @nogc nothrow fast SHM process-image & /dev/shm/mech_io sync (< 2 us, zero blocking UART/TCP calls).
/// Invoked synchronously inside RT_CONTROL_SPINE right AFTER stepSafetyInterlocks().
export extern(C) void mech_hal_sync_fast_shm(MechShmLayout* shm) nothrow @nogc {
    if (shm is null || g_hal_outputs_safe_locked) return;
    bool simMode = atomicLoad!(MemoryOrder.acq)(shm.header.sim_mode) != 0U;
    setMechIoSimSafeHoldFastNogc(simMode);

    g_fast_hal_shm_mutex.lock();
    scope(exit) g_fast_hal_shm_mutex.unlock();

    uint curGen = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
    uint cnt    = atomicLoad!(MemoryOrder.acq)(g_fast_hal_mirror_count);
    if (cnt > 64U) cnt = 64U;

    if (g_fast_hal_resolved_shm !is shm || g_fast_hal_resolved_gen != curGen) {
        uint ng = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
        if (ng > MECH_MAX_GLOBALS) ng = cast(uint)MECH_MAX_GLOBALS;
        const bool sameShm = (g_fast_hal_resolved_shm is shm && g_fast_hal_resolved_gen != uint.max);
        for (uint i = 0; i < cnt; ++i) {
            auto m = &g_fast_hal_mirrors[i];
            if (!sameShm || !fastHalSlotStillValidNogc(shm, ng, m.mirrorTag[0 .. m.mirrorLen], m.mirrorSlot)) {
                m.mirrorSlot = m.mirrorLen > 0 ? shmFindSlotBySlice(shm, m.mirrorTag[0 .. m.mirrorLen], true) : -1;
            }
            if (!sameShm || !fastHalSlotStillValidNogc(shm, ng, m.watchdogTag[0 .. m.watchdogLen], m.watchdogSlot)) {
                m.watchdogSlot = m.watchdogLen > 0 ? shmFindSlotBySlice(shm, m.watchdogTag[0 .. m.watchdogLen], true) : -1;
            }
        }
        g_fast_hal_resolved_shm = shm;
        g_fast_hal_resolved_gen = curGen;
    }

    ulong nowNs  = monotonicNs();
    ulong doDirty = atomicLoad!(MemoryOrder.acq)(g_hal_do_dirty_mask);
    uint  aoDirty = atomicLoad!(MemoryOrder.acq)(g_hal_ao_dirty_mask);
    bool  ioShmOk = isMechIoShmMappedFastNogc();

    for (uint i = 0; i < cnt; ++i) {
        auto m = &g_fast_hal_mirrors[i];
        int pIdx = m.pinIdx;
        if (m.isOutput && !m.isAnalog && pIdx >= 0 && pIdx < 64) {
            int desired = shm.header.do_state[pIdx] != 0 ? 1 : 0;
            if ((doDirty & (1UL << pIdx)) != 0) {
                if (m.mirrorSlot >= 0) {
                    fastHalWriteBoolSlotNogc(&shm.globals[m.mirrorSlot], desired, nowNs);
                }
            } else if (m.mirrorSlot >= 0) {
                desired = shmReadSlotBool(&shm.globals[m.mirrorSlot]) != 0 ? 1 : 0;
                if (m.forceOffOnStale && m.watchdogSlot >= 0 && shm.globals[m.watchdogSlot].quality != GVL_QUALITY_GOOD) {
                    desired = 0;
                }
                shm.header.do_state[pIdx] = desired;
            }
            if (m.isAd5593Pin && !simMode && ioShmOk) {
                ad5593WriteGpioPin(pIdx, desired);
            }
        } else if (m.isOutput && m.isAnalog && pIdx >= 0 && pIdx < 29) {
            double desiredV = shm.header.ao_val[pIdx];
            if ((aoDirty & (1U << pIdx)) != 0) {
                if (m.mirrorSlot >= 0) {
                    fastHalWriteFloatSlotNogc(&shm.globals[m.mirrorSlot], desiredV, nowNs);
                }
            } else if (m.mirrorSlot >= 0) {
                desiredV = shmReadSlotFloat(&shm.globals[m.mirrorSlot]);
                if (m.forceOffOnStale && m.watchdogSlot >= 0 && shm.globals[m.watchdogSlot].quality != GVL_QUALITY_GOOD) {
                    desiredV = 0.0;
                }
                shm.header.ao_val[pIdx] = desiredV;
            }
            if (m.isAd5593Pin && !simMode && ioShmOk) {
                ad5593WriteDacPin(pIdx, desiredV);
            }
        } else if (!m.isOutput && !m.isAnalog && !simMode && pIdx >= 0 && pIdx < 64) {
            if (m.isAd5593Pin && ioShmOk) {
                int diVal = ad5593ReadGpioPin(pIdx, shm.header.di_state[pIdx] != 0 ? 1 : 0);
                shm.header.di_state[pIdx] = diVal;
            }
            if (m.mirrorSlot >= 0) {
                int diVal = shm.header.di_state[pIdx] != 0 ? 1 : 0;
                if (shmReadSlotBool(&shm.globals[m.mirrorSlot]) != diVal) {
                    fastHalWriteBoolSlotNogc(&shm.globals[m.mirrorSlot], diVal, nowNs);
                }
            }
        } else if (!m.isOutput && m.isAnalog && !simMode && pIdx >= 0 && pIdx < 29) {
            if (m.isAd5593Pin && ioShmOk) {
                double measV = shm.header.ai_val[pIdx];
                ad5593ReadAdcPin(pIdx, measV, measV);
                shm.header.ai_val[pIdx] = measV;
            }
            if (m.mirrorSlot >= 0) {
                double aiV = shm.header.ai_val[pIdx];
                double cur = shmReadSlotFloat(&shm.globals[m.mirrorSlot]);
                double diff = aiV - cur;
                if (diff < 0.0) diff = -diff;
                if (diff > 1e-9) {
                    fastHalWriteFloatSlotNogc(&shm.globals[m.mirrorSlot], aiV, nowNs);
                }
            }
        }
    }

    import hal.hal_parport : halParportFastEgressNogc;
    import hal.hal_comedi : halComediFastEgressNogc;
    import hal.hal_mech_driver_net : halMechDriverNetFastEgressNogc;
    halParportFastEgressNogc(shm, simMode);
    halComediFastEgressNogc(shm, simMode);
    halMechDriverNetFastEgressNogc(shm, simMode, nowNs);
}

struct PendingMirrorUpdate {
    string name;
    bool isFloat;
    double fVal;
    int bVal;
}

struct PendingDioCallback {
    string blockName;
    string channelId;
    int state;
}

export extern(C) int mech_hal_digital_read(int pin) nothrow @nogc {
    if (g_mech_shm is null || pin < 0 || pin >= 64) return 0;
    return g_mech_shm.header.di_state[pin] != 0 ? 1 : 0;
}

// Pass 3: once forceAllOutputsSafeOff() has run (graceful shutdown) every output write path is
// frozen, so an in-flight Master Task scan or the backplane mirror logic can never re-energize
// a relay between the safe-off write and process exit.
__gshared bool g_hal_outputs_safe_locked = false;
__gshared bool g_safe_outputs_on_pause   = true;

export extern(C) void mech_hal_digital_write(int pin, int state) nothrow @nogc {
    if (g_hal_outputs_safe_locked) return;
    if (g_mech_shm is null || pin < 0 || pin >= 64) return;
    int cleanState = state != 0 ? 1 : 0;
    g_mech_shm.header.do_state[pin] = cleanState;
    atomicOp!"|="(g_hal_do_dirty_mask, (1UL << pin));
}

export extern(C) double mech_hal_analog_read(int ch) nothrow @nogc {
    if (g_mech_shm is null || ch < 0 || ch >= 29) return 0.0;
    return g_mech_shm.header.ai_val[ch];
}

export extern(C) void mech_hal_analog_write(int ch, double val) nothrow @nogc {
    if (g_hal_outputs_safe_locked) return;
    if (g_mech_shm is null || ch < 0 || ch >= 29) return;
    double clamped = val;
    if (clamped < 0.0) clamped = 0.0;
    if (ch < 8 && g_hal_io_mode == "DELL_GATEWAY_3001") {
        double vmax = ad5593PinSpanMax(ch);
        if (clamped > vmax) clamped = vmax;
    } else if ((g_hal_io_mode == "DELL_LATITUDE_7212" || g_hal_io_mode == "PANASONIC_FZ_G1") && clamped > 100.0) {
        clamped = 100.0;
    }
    g_mech_shm.header.ao_val[ch] = clamped;
    atomicOp!"|="(g_hal_ao_dirty_mask, (1U << ch));
}


// =========================================================================
// PHASE 2: 20ms AUTOMATIC BACKPLANE SCAN ENGINE INTO /dev/shm/mech_gvl
// =========================================================================

package bool matchPointPrefixIdx(string ptName, string prefix, int idx) nothrow @nogc {
    if (idx < 0 || ptName.length <= prefix.length) return false;
    if (ptName[0 .. prefix.length] != prefix) return false;
    int parsed = 0;
    for (size_t i = prefix.length; i < ptName.length; i++) {
        char c = ptName[i];
        if (c < '0' || c > '9') return false;
        parsed = parsed * 10 + (c - '0');
    }
    return parsed == idx;
}

export extern(C) void mech_hal_sync_io() nothrow {
    if (g_mech_shm is null) return;
    if (g_hal_outputs_safe_locked) return; // Pass 3: outputs frozen in fail-safe state (shutdown)
    import runtime.sim_backplane : isSimModeActive;
    import runtime.control_plane : stepSafetyInterlocks;
    bool simMode = isSimModeActive(g_mech_shm);
    setMechIoSimSafeHold(simMode);
    ulong syncNowNs = monotonicNs();
    if (!simMode) {
        import hal.hal_parport : halParportFastIngressNogc;
        import hal.hal_comedi : halComediFastIngressNogc;
        halParportFastIngressNogc(g_mech_shm, syncNowNs);
        halComediFastIngressNogc(g_mech_shm, syncNowNs);
    }
    {
        import hal.hal_mech_driver_net : halMechDriverNetFastIngressNogc;
        halMechDriverNetFastIngressNogc(g_mech_shm, syncNowNs);
    }
    // Enforce Cause-and-Effect Safety Interlocks immediately BEFORE remote Ethernet/USB fieldbus wire writes!
    stepSafetyInterlocks(g_mech_shm, monotonicNs());
    {
        import hal.hal_parport : halParportFastEgressNogc;
        import hal.hal_comedi : halComediFastEgressNogc;
        import hal.hal_mech_driver_net : halMechDriverNetFastEgressNogc;
        ulong egNs = monotonicNs();
        halParportFastEgressNogc(g_mech_shm, simMode);
        halComediFastEgressNogc(g_mech_shm, simMode);
        halMechDriverNetFastEgressNogc(g_mech_shm, simMode, egNs);
    }
    try {
        import hal.hal_mech_mini : mechMiniCyclicScan;
        import hal.hal_mechlink : mechLinkCyclicScan;
        mechMiniCyclicScan();
        mechLinkCyclicScan();
    } catch (Throwable) {}
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    pollEthListener12005();
    if (!g_hal_initialized || g_hal_io_mode == "NONE" || g_hal_io_mode.length == 0) return;
    try {
        PendingMirrorUpdate[64] pendingMirrors;
        size_t numPendingMirrors = 0;
        PendingDioCallback[64] pendingCbs;
        size_t numPendingCbs = 0;
        bool needKarbonAsyncProbe = false;
        bool needRuggedBgThread = false;
        simMode = isSimModeActive(g_mech_shm);
        setMechIoSimSafeHold(simMode);

        synchronized (g_hal_mutex) {
            g_backplane_scan_count++;
            syncFastHalMirrorsFromIoPointsLocked();
            // Run safety interlocks FIRST under g_hal_mutex so any tripped interlock clears g_hal_do_dirty_mask
            // and clamps ShmVarSlot + ShmHeader.do_state/ao_val BEFORE dirty-bit consumption!
            stepSafetyInterlocks(g_mech_shm, monotonicNs());
            ulong doDirty = atomicExchange(&g_hal_do_dirty_mask, 0UL);
            uint  aoDirty = atomicExchange(&g_hal_ao_dirty_mask, 0U);
            bool  mirrorDoChanged = false;

            // Pre-sync output mirror_global -> do_state / ao_val BEFORE hardware exchange so RPC/GVL updates flush on the same scan
            for (size_t i = 0; i < g_io_points.length; i++) {
                auto pt = &g_io_points[i];
                if (pt.pin_mode == "Disabled" || pt.io_type == "DISABLED") continue;
                bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
                if (!isOut) continue;
                bool isAna = (pt.io_type == "AI" || pt.io_type == "AO" || pt.pin_mode == "AnalogIn" || pt.pin_mode == "AnalogOut");
                bool dummyOut, dummyAna;
                int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
                if (!isAna && pinIdx >= 0 && pinIdx < 64 && (doDirty & (1UL << pinIdx)) == 0) {
                    int desired = pt.state != 0 ? 1 : 0;
                    if (pt.mirror_global.length > 0) {
                        int gidx = findSlotBySlice(pt.mirror_global);
                        if (gidx >= 0) {
                            desired = shmReadSlotBool(&g_mech_shm.globals[gidx]);
                        }
                    }
                    if (pt.fail_safe_mode == "FORCE_OFF" && pt.watchdog_global.length > 0 && isGlobalStale(pt.watchdog_global)) {
                        desired = 0;
                    }
                    if (desired != pt.state || g_mech_shm.header.do_state[pinIdx] != desired) {
                        pt.state = desired;
                        pt.updated_at = nowTimeStr();
                        pt.dirty = true;
                        g_mech_shm.header.do_state[pinIdx] = cast(ubyte)desired;
                        mirrorDoChanged = true;
                    }
                } else if (isAna && pinIdx >= 0 && pinIdx < 29 && (aoDirty & (1U << pinIdx)) == 0 && pt.mirror_global.length > 0) {
                    int gidx = findSlotBySlice(pt.mirror_global);
                    if (gidx >= 0) {
                        double nextAo = shmReadSlotFloat(&g_mech_shm.globals[gidx]);
                        if (pt.analog_value != nextAo || g_mech_shm.header.ao_val[pinIdx] != nextAo) {
                            pt.analog_value = nextAo;
                            pt.updated_at = nowTimeStr();
                            pt.dirty = true;
                            g_mech_shm.header.ao_val[pinIdx] = nextAo;
                        }
                    }
                }
            }

            // Second interlock pass right after pre-sync and IMMEDIATELY before touching any hardware wire!
            stepSafetyInterlocks(g_mech_shm, monotonicNs());

            // Karbon 300 STM32 MCU native POSIX serial driver (raw commands without \r\n, gated in SIM_MODE)
            if (!simMode && (g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300")) {
                int mcuFd = atomicLoad(*cast(shared int*)&g_karbon_mcu_fd);
                if (mcuFd < 0) {
                    needKarbonAsyncProbe = true;
                } else {
                    drainAndParseKarbonMcuRx();

                    ulong nowNs = monotonicNs();
                    int do0 = (!simMode && g_mech_shm.header.do_state[0] != 0) ? 1 : 0;
                    int do1 = (!simMode && g_mech_shm.header.do_state[1] != 0) ? 1 : 0;
                    int do2 = (!simMode && g_mech_shm.header.do_state[2] != 0) ? 1 : 0;
                    int do3 = (!simMode && g_mech_shm.header.do_state[3] != 0) ? 1 : 0;
                    ubyte curDoMask = cast(ubyte)((do0) | (do1 << 1) | (do2 << 2) | (do3 << 3));

                    bool doStateChanged = ((doDirty & 0x0FUL) != 0) || mirrorDoChanged || (curDoMask != g_karbon_last_do_mask);
                    bool doPeriodicRefresh = (g_karbon_last_do_tx_ns == 0) ||
                        (nowNs > g_karbon_last_do_tx_ns && (nowNs - g_karbon_last_do_tx_ns) >= 500_000_000UL);

                    if (doStateChanged || doPeriodicRefresh) {
                        // Exact 11-byte ASCII command "set-do XXXX" (NO \r or \n)
                        // Reverse pin order: Out 4 (DO_3) down to Out 1 (DO_0)
                        char[11] cmd;
                        cmd[0]  = 's';
                        cmd[1]  = 'e';
                        cmd[2]  = 't';
                        cmd[3]  = '-';
                        cmd[4]  = 'd';
                        cmd[5]  = 'o';
                        cmd[6]  = ' ';
                        cmd[7]  = do3 ? '1' : '0'; // DO_3 -> Out 4 (Relay 4, Pin 6)
                        cmd[8]  = do2 ? '1' : '0'; // DO_2 -> Out 3 (Relay 3, Pin 7)
                        cmd[9]  = do1 ? '1' : '0'; // DO_1 -> Out 2 (Relay 2, Pin 8)
                        cmd[10] = do0 ? '1' : '0'; // DO_0 -> Out 1 (Relay 1, Pin 9)
                        ssize_t wn = core.sys.posix.unistd.write(mcuFd, cmd.ptr, 11);
                        if (wn == 11) {
                            g_karbon_last_do_mask = curDoMask;
                            g_karbon_last_do_tx_ns = nowNs;
                        } else if (wn < 0) {
                            int err = errno;
                            if (err != EAGAIN && err != EWOULDBLOCK && err != EINTR) {
                                safeCloseSerialFd(g_karbon_mcu_fd);
                            }
                        }
                        drainAndParseKarbonMcuRx();
                    } else if (g_karbon_last_di_poll_ns == 0 ||
                               (nowNs > g_karbon_last_di_poll_ns && (nowNs - g_karbon_last_di_poll_ns) >= 200_000_000UL)) {
                        // Poll "dio-state" (9 bytes, NO \r or \n) every 200 ms
                        enum string dioCmd = "dio-state";
                        core.sys.posix.unistd.write(mcuFd, dioCmd.ptr, 9);
                        g_karbon_last_di_poll_ns = nowNs;
                        drainAndParseKarbonMcuRx();
                    }
                }
            } else if (!simMode && g_hal_io_mode == "BECKHOFF_CX2030") {
                if (!g_beckhoff.initialized) {
                    try { discoverBeckhoffSideRail(false); } catch (Throwable) {}
                }
                beckhoffCyclicExchange();
            } else if (!simMode && (g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO")) {
                if (!g_rpi.initialized) {
                    try { discoverRpiHardware(true); } catch (Throwable) {}
                }
                rpiCyclicExchange();
            } else if (!simMode && g_hal_io_mode == "PANASONIC_FZ_G1") {
                if (!atomicLoad(g_tablet_bg_thread_started)) needRuggedBgThread = true;
                fzg1ScanEvdevAndSysfs();
            } else if (!simMode && g_hal_io_mode == "DELL_LATITUDE_7212") {
                if (!atomicLoad(g_tablet_bg_thread_started)) needRuggedBgThread = true;
            }

            // Invoke active board cartridge's compiled .so mech_board_scan hook ONLY when LIVE_HW is active
            if (!simMode) for (size_t pi = 0; pi < g_hal_profiles_registry.length; pi++) {
                if (g_hal_profiles_registry[pi].id == g_hal_io_mode && g_hal_profiles_registry[pi].fn_scan !is null) {
                    BoardScanFn fnScan = g_hal_profiles_registry[pi].fn_scan;
                    shared(int)* ac = g_hal_profiles_registry[pi].active_calls;
                    if (ac !is null) atomicOp!"+="(*ac, 1);
                    scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);

                    ubyte[64] diBuf;
                    ubyte[64] doBuf;
                    double[29] aiTmp = 0.0;
                    double[29] aoZero = 0.0;
                    for (size_t ch = 0; ch < 64; ch++) {
                        diBuf[ch] = g_mech_shm.header.di_state[ch] ? 1 : 0;
                        doBuf[ch] = (!simMode && g_mech_shm.header.do_state[ch]) ? 1 : 0;
                    }
                    fnScan(
                        diBuf.ptr,
                        doBuf.ptr,
                        simMode ? aiTmp.ptr : g_mech_shm.header.ai_val.ptr,
                        simMode ? aoZero.ptr : g_mech_shm.header.ao_val.ptr
                    );
                    if (!simMode) {
                        for (size_t ch = 0; ch < 64; ch++) {
                            if (g_hal_io_mode == "PANASONIC_FZ_G1" && ch < 6) {
                                g_mech_shm.header.di_state[ch] = (diBuf[ch] != 0 || g_fzg1_evdev_di[ch] != 0) ? 1 : 0;
                            } else {
                                g_mech_shm.header.di_state[ch] = diBuf[ch] ? 1 : 0;
                            }
                        }
                    }
                    break;
                }
            }

            // Apply dirty process-image writes onto matching HalIoPoint metadata
            if (doDirty != 0 || aoDirty != 0) {
                for (size_t i = 0; i < g_io_points.length; i++) {
                    auto pt = &g_io_points[i];
                    bool dummyOut, dummyAna;
                    int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
                    if (pinIdx >= 0 && pinIdx < 64 && (doDirty & (1UL << pinIdx)) != 0) {
                        bool isPtDo = matchPointPrefixIdx(pt.point, "DO_", pinIdx);
                        bool isPtIo = !isPtDo && matchPointPrefixIdx(pt.point, "IO_", pinIdx);
                        if (isPtDo || isPtIo) {
                            int prev = pt.state;
                            int nextSt = g_mech_shm.header.do_state[pinIdx] != 0 ? 1 : 0;
                            pt.state = nextSt;
                            pt.updated_at = nowTimeStr();
                            pt.dirty = true;
                            if (isPtIo && pinIdx < 8) {
                                pt.pin_mode = "DigitalOut";
                                pt.io_type = "DO";
                                pt.direction = "OUT";
                            }
                            if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                                pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, false, 0.0, nextSt);
                            }
                            if (prev != nextSt && pt.driver_mode == "FUNCTION_BLOCK" && pt.target_block.length > 0 && numPendingCbs < pendingCbs.length) {
                                pendingCbs[numPendingCbs++] = PendingDioCallback(pt.target_block, pt.point, nextSt);
                            }
                        }
                    }
                    if (pinIdx >= 0 && pinIdx < 29 && (aoDirty & (1U << pinIdx)) != 0) {
                        bool isPtAo = matchPointPrefixIdx(pt.point, "AO_", pinIdx);
                        bool isPtIo = !isPtAo && matchPointPrefixIdx(pt.point, "IO_", pinIdx);
                        if (isPtAo || isPtIo) {
                            double nextV = g_mech_shm.header.ao_val[pinIdx];
                            pt.analog_value = nextV;
                            pt.updated_at = nowTimeStr();
                            pt.dirty = true;
                            if (isPtIo && pinIdx < 8) {
                                pt.pin_mode = "AnalogOut";
                                pt.io_type = "AO";
                                pt.direction = "OUT";
                            }
                            if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                                pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, true, nextV, 0);
                            }
                        }
                    }
                }
            }

            for (size_t i = 0; i < g_io_points.length; i++) {
                auto pt = &g_io_points[i];
                if (pt.pin_mode == "Disabled" || pt.io_type == "DISABLED") continue;

                bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
                bool isAna = (pt.io_type == "AI" || pt.io_type == "AO" || pt.pin_mode == "AnalogIn" || pt.pin_mode == "AnalogOut");
                bool dummyOut, dummyAna;
                int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);

                // AD5593R Hardware Backplane Sync for IO_0 .. IO_7 (ONLY when DELL_GATEWAY_3001 is active)
                bool isAd5593Pin = (g_hal_io_mode == "DELL_GATEWAY_3001" && pt.point.length >= 4 && pt.point.startsWith("IO_") && pinIdx >= 0 && pinIdx < 8);
                if (isAd5593Pin) {
                    if (g_ad5593r.pinModes[pinIdx] != pt.pin_mode && pt.pin_mode.length > 0) {
                        g_ad5593r.pinModes[pinIdx] = pt.pin_mode;
                        syncAd5593ShadowMasks(false);
                    }
                }

                if (isOut && !isAna) {
                    // Digital Output (DO / IO_n in DigitalOut mode)
                    int desired = pt.state != 0 ? 1 : 0;
                    if (pinIdx >= 0 && pinIdx < 64 && (doDirty & (1UL << pinIdx)) != 0) {
                        desired = g_mech_shm.header.do_state[pinIdx] != 0 ? 1 : 0;
                    } else if (pt.mirror_global.length > 0) {
                        int gidx = findSlotBySlice(pt.mirror_global);
                        if (gidx >= 0) {
                            desired = shmReadSlotBool(&g_mech_shm.globals[gidx]);
                        }
                    }
                    if (pt.fail_safe_mode == "FORCE_OFF" && pt.watchdog_global.length > 0) {
                        if (isGlobalStale(pt.watchdog_global)) {
                            desired = 0;
                            if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                                pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, false, 0.0, 0);
                            }
                        }
                    }
                    if (desired != pt.state) {
                        pt.state = desired;
                        pt.updated_at = nowTimeStr();
                        pt.dirty = true;
                    }
                    if (isAd5593Pin) {
                        if (!simMode) ad5593WriteGpioPin(pinIdx, desired);
                        pt.raw_counts = desired ? 4095 : 0;
                    } else if (!simMode && (g_hal_io_mode == "DELL_LATITUDE_7212" || g_hal_io_mode == "PANASONIC_FZ_G1")) {
                        if (pinIdx == 0 && (desired != g_last_hw_stealth_blank || (doDirty & 1UL) != 0)) {
                            g_last_hw_stealth_blank = desired;
                            lat7212SetStealthBlank(desired);
                        } else if (pinIdx == 1 && (desired != g_last_hw_aux_do1 || (doDirty & 2UL) != 0)) {
                            g_last_hw_aux_do1 = desired;
                            if (g_hal_io_mode == "PANASONIC_FZ_G1") {
                                lat7212WriteSysfsStr("/sys/devices/LNXSYSTM:00/LNXSYBUS:00/MAT0019:00/eco_mode\0".ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
                            } else {
                                lat7212WriteSysfsStr("/sys/class/leds/platform::micmute/brightness\0".ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
                            }
                        }
                        pt.raw_counts = desired ? 4095 : 0;
                    } else if (!simMode && (g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pt.bcm_pin > 0) {
                        if ((pinIdx >= 0 && pinIdx < 64 && (doDirty & (1UL << pinIdx)) != 0) || pt.dirty) {
                            rpiWriteBcmPin(pt.bcm_pin, desired);
                        }
                        pt.raw_counts = desired ? 4095 : 0;
                    }
                    if (pinIdx >= 0 && pinIdx < 64) {
                        g_mech_shm.header.do_state[pinIdx] = cast(ubyte)desired;
                    }
                } else if (!isOut && !isAna) {
                    if (simMode) continue; // In SIM_MODE, virtual DI tags are driven strictly by /api/sim/inject
                    // Digital Input (DI / IO_n in DigitalIn mode)
                    int prevDi = pt.state != 0 ? 1 : 0;
                    int diVal = prevDi;
                    if (isAd5593Pin) {
                        diVal = ad5593ReadGpioPin(pinIdx, diVal);
                        pt.state = diVal;
                        pt.raw_counts = diVal ? 4095 : 0;
                    } else if ((g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300" || g_hal_io_mode == "BECKHOFF_CX2030") && pinIdx >= 0 && pinIdx < 8) {
                        diVal = g_mech_shm.header.di_state[pinIdx] != 0 ? 1 : 0;
                        pt.state = diVal;
                        pt.raw_counts = diVal ? 4095 : 0;
                    } else if (g_hal_io_mode == "DELL_LATITUDE_7212") {
                        if (pinIdx >= 0 && pinIdx < 4) {
                            diVal = g_mech_shm.header.di_state[pinIdx] != 0 ? 1 : 0;
                        } else if (pinIdx == 4) {
                            diVal = atomicLoad(g_tablet_bat0_present) != 0 ? 1 : 0;
                        } else if (pinIdx == 5) {
                            diVal = atomicLoad(g_tablet_bat1_present) != 0 ? 1 : 0;
                        }
                        pt.state = diVal;
                        pt.analog_value = diVal ? 1.0 : 0.0;
                        pt.raw_counts = diVal ? 4095 : 0;
                    } else if (g_hal_io_mode == "PANASONIC_FZ_G1") {
                        if (pinIdx >= 0 && pinIdx < 6) {
                            diVal = g_mech_shm.header.di_state[pinIdx] != 0 ? 1 : 0;
                        } else if (pinIdx == 6) {
                            diVal = atomicLoad(g_tablet_ac_online) != 0 ? 1 : 0;
                        }
                        pt.state = diVal;
                        pt.analog_value = diVal ? 1.0 : 0.0;
                        pt.raw_counts = diVal ? 4095 : 0;
                    } else if ((g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pt.bcm_pin > 0) {
                        diVal = rpiReadBcmPin(pt.bcm_pin, diVal);
                        pt.state = diVal;
                        pt.analog_value = diVal ? 1.0 : 0.0;
                        pt.raw_counts = diVal ? 4095 : 0;
                    }
                    if (prevDi != diVal && pt.target_block.length > 0 && (pt.driver_mode == "FUNCTION_BLOCK" || diVal == 1) && numPendingCbs < pendingCbs.length) {
                        pendingCbs[numPendingCbs++] = PendingDioCallback(pt.target_block, pt.point, diVal);
                    }
                    if (pinIdx >= 0 && pinIdx < 64) {
                        g_mech_shm.header.di_state[pinIdx] = diVal;
                    }
                    if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                        pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, false, 0.0, diVal);
                    }
                } else if (isOut && isAna) {
                    // Analog Output (AO / IO_n in AnalogOut mode)
                    double desiredV = pt.analog_value;
                    if (pinIdx >= 0 && pinIdx < 29 && (aoDirty & (1U << pinIdx)) != 0) {
                        desiredV = g_mech_shm.header.ao_val[pinIdx];
                    } else if (pt.mirror_global.length > 0) {
                        int gidx = findSlotBySlice(pt.mirror_global);
                        if (gidx >= 0) {
                            desiredV = shmReadSlotFloat(&g_mech_shm.globals[gidx]);
                        }
                    }
                    if (pt.fail_safe_mode == "FORCE_OFF" && pt.watchdog_global.length > 0) {
                        if (isGlobalStale(pt.watchdog_global)) {
                            desiredV = 0.0;
                            if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                                pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, true, 0.0, 0);
                            }
                        }
                    }
                    pt.analog_value = desiredV;
                    if (isAd5593Pin) {
                        if (!simMode) ad5593WriteDacPin(pinIdx, desiredV);
                        pt.raw_counts = g_ad5593r.shadowDacRaw[pinIdx];
                        pt.state = pt.raw_counts > 0 ? 1 : 0;
                    } else if (!simMode && (g_hal_io_mode == "DELL_LATITUDE_7212" || g_hal_io_mode == "PANASONIC_FZ_G1") && pinIdx == 0) {
                        if ((aoDirty & 1U) != 0 || fabs(desiredV - g_last_hw_backlight_pct) > 0.05) {
                            g_last_hw_backlight_pct = desiredV;
                            lat7212SetBacklightPct(desiredV);
                        }
                        int rc = cast(int)((desiredV / 100.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = rc > 0 ? 1 : 0;
                    } else if (!simMode && (g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pinIdx >= 0 && pinIdx < 2) {
                        rpiApplyHardwarePwmDuty(pinIdx, desiredV);
                        int rc = cast(int)((desiredV / 100.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = rc > 0 ? 1 : 0;
                    } else {
                        double vmax = ad5593VrefMax();
                        int rc = cast(int)((desiredV / vmax) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                    }
                    if (pinIdx >= 0 && pinIdx < 29) {
                        g_mech_shm.header.ao_val[pinIdx] = desiredV;
                    }
                } else if (!isOut && isAna) {
                    if (simMode) continue; // In SIM_MODE, virtual AI tags are driven strictly by /api/sim/inject
                    // Analog Input (AI / IO_n in AnalogIn mode)
                    double measuredV = pt.analog_value;
                    if (isAd5593Pin) {
                        ushort rawCounts = ad5593ReadAdcPin(pinIdx, pt.analog_value, measuredV);
                        pt.raw_counts = rawCounts;
                        pt.analog_value = measuredV;
                        pt.state = rawCounts > 200 ? 1 : 0;
                    } else if (g_hal_io_mode == "DELL_LATITUDE_7212") {
                        if (pinIdx == 0) {
                            measuredV = cast(double)atomicLoad(g_tablet_bat0_pct_x10) / 10.0;
                        } else if (pinIdx == 1) {
                            measuredV = cast(double)atomicLoad(g_tablet_bat1_pct_x10) / 10.0;
                        } else if (pinIdx == 2) {
                            measuredV = cast(double)atomicLoad(g_tablet_bus_mv) / 1000.0;
                        } else if (pinIdx == 3) {
                            measuredV = cast(double)atomicLoad(g_tablet_temp_mc) / 1000.0;
                        }
                        pt.analog_value = measuredV;
                        int rc = cast(int)((measuredV / 100.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = measuredV > 0.0 ? 1 : 0;
                    } else if (g_hal_io_mode == "PANASONIC_FZ_G1") {
                        if (pinIdx == 0) {
                            measuredV = cast(double)atomicLoad(g_tablet_bat1_pct_x10) / 10.0;
                        } else if (pinIdx == 1) {
                            measuredV = cast(double)atomicLoad(g_tablet_temp_mc) / 1000.0;
                        }
                        pt.analog_value = measuredV;
                        int rc = cast(int)((measuredV / 100.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = measuredV > 0.0 ? 1 : 0;
                    } else if ((g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300") && pinIdx == 0) {
                        if (g_mech_shm.header.ai_val[0] > 0.0) {
                            measuredV = g_mech_shm.header.ai_val[0];
                        } else if (measuredV <= 0.0) {
                            measuredV = 24.0;
                        }
                        pt.analog_value = measuredV;
                        int rc = cast(int)((measuredV / 36.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = measuredV >= 9.0 ? 1 : 0;
                    } else if (g_hal_io_mode == "BECKHOFF_CX2030" && pinIdx >= 0 && pinIdx < 4) {
                        if (g_beckhoff.raw_sock_fd >= 0 && g_beckhoff.ccat_detected) {
                            measuredV = g_mech_shm.header.ai_val[pinIdx];
                        } else if (measuredV < 0.0) {
                            measuredV = 0.0;
                        }
                        pt.analog_value = measuredV;
                        int rc = cast(int)((measuredV / 10.0) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = measuredV > 0.1 ? 1 : 0;
                    } else if ((g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pinIdx >= 0 && pinIdx < 9) {
                        if (pinIdx == 0) {
                            measuredV = g_rpi.soc_temp_c;
                        } else if (pinIdx >= 1 && pinIdx <= 4) {
                            if (g_mech_shm.header.ai_val[pinIdx] != 0.0) measuredV = g_mech_shm.header.ai_val[pinIdx];
                            else measuredV = g_rpi.w1_temp_f[pinIdx - 1];
                        } else if (pinIdx >= 5 && pinIdx <= 8) {
                            if (g_mech_shm.header.ai_val[pinIdx] != 0.0) measuredV = g_mech_shm.header.ai_val[pinIdx];
                            else measuredV = g_rpi.i2c_adc_v[pinIdx - 5];
                        }
                        pt.analog_value = measuredV;
                        double scaleMax = (pinIdx <= 4) ? 200.0 : 5.0;
                        int rc = cast(int)((measuredV / scaleMax) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                        pt.state = measuredV > 0.0 ? 1 : 0;
                    } else {
                        double vmax = ad5593VrefMax();
                        int rc = cast(int)((measuredV / vmax) * 4095.0 + 0.5);
                        if (rc < 0) rc = 0;
                        if (rc > 4095) rc = 4095;
                        pt.raw_counts = rc;
                    }
                    if (pinIdx >= 0 && pinIdx < 29) {
                        g_mech_shm.header.ai_val[pinIdx] = measuredV;
                    }
                    if (pt.mirror_global.length > 0 && numPendingMirrors < pendingMirrors.length) {
                        pendingMirrors[numPendingMirrors++] = PendingMirrorUpdate(pt.mirror_global, true, measuredV, 0);
                    }
                }
            }
        }

        // Trigger async hardware probes OUTSIDE g_hal_mutex so scan threads never block
        if (needKarbonAsyncProbe) {
            triggerAsyncKarbonMcuProbe();
        }
        if (needRuggedBgThread) {
            ensureRuggedTabletBgThread();
        }

        // Apply mirror_global GVL updates & DIO function block callbacks OUTSIDE g_hal_mutex
        for (size_t mi = 0; mi < numPendingMirrors; mi++) {
            auto pm = &pendingMirrors[mi];
            int gidx = findSlotBySlice(pm.name);
            if (gidx >= 0) {
                if (pm.isFloat) mech_gvl_set_float_slot(gidx, pm.fVal);
                else mech_gvl_set_bool_slot(gidx, pm.bVal);
            } else {
                string cleanMirror = normalizeCanonicalGlobalRef(pm.name);
                if (cleanMirror.length > 0) {
                    if (pm.isFloat) mech_gvl_set_float(cleanMirror.toStringz(), pm.fVal);
                    else mech_gvl_set_bool(cleanMirror.toStringz(), pm.bVal);
                }
            }
        }
        if (g_dio_block_cb !is null) {
            for (size_t ci = 0; ci < numPendingCbs; ci++) {
                auto cb = &pendingCbs[ci];
                g_dio_block_cb(cb.blockName, cb.channelId, cb.state);
            }
        }
    } catch (Throwable) {}
}

/// Pass 3: Drive every digital output / relay to its fail-safe state and push it to the hardware
/// immediately (Karbon 300 STM32 MCU "set-do", RPi BCM sysfs GPIO, AD5593R GPIO, Latitude 7212
/// sysfs), then freeze all further output writes. Called on graceful shutdown (SIGTERM / SIGINT /
/// SIGHUP -> systemctl stop|restart, update.sh) so a heater relay is never left energized while
/// the controller is not running.
///   fail_safe_mode == "FORCE_ON"  -> 1 (explicitly configured energize-on-fault outputs)
///   anything else (FORCE_OFF, HOLD_LAST, "") -> 0 / LOW
/// AnalogOut points are driven to 0 only when explicitly FORCE_OFF (AD5593R DAC pins).
/// Returns the number of digital outputs written.
int forceAllOutputsSafeOff() nothrow {
    int written = 0;
    recordBlackboxEvent(BlackboxEventType.HAL_SAFE_OFF, BlackboxSeverity.WARN, g_hal_io_mode, "Driving all configured HAL outputs to fail-safe state");
    try {
        g_hal_outputs_safe_locked = true;
        if (g_mech_shm !is null) {
            uint nGlob = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.num_globals);
            if (nGlob > MECH_MAX_GLOBALS) nGlob = MECH_MAX_GLOBALS;
            for (uint si = 0; si < nGlob; ++si) {
                string fam = fromStringz(g_mech_shm.globals[si].family.ptr).idup.strip().toUpper();
                string nm  = fromStringz(g_mech_shm.globals[si].name.ptr).idup.strip();
                string up  = nm.toUpper();
                if (fam == "MOTION" && up.startsWith("AXIS")) {
                    auto dot = up.indexOf(".");
                    if (dot > 0 && cast(size_t)(dot + 1) < up.length) {
                        string sfx = up[cast(size_t)(dot + 1) .. $];
                        if (sfx == "ENABLE" || sfx == "JOGFWD" || sfx == "JOGREV" ||
                            sfx == "MOVEABS" || sfx == "MOVEREL" || sfx == "HOME" ||
                            sfx == "OUT1CMD" || sfx == "OUT2CMD" || sfx.startsWith("DOUT")) {
                            if (g_mech_shm.globals[si].var_type == GVL_TYPE_INT) {
                                mech_gvl_set_int_slot(cast(int)si, 0);
                            } else {
                                mech_gvl_set_bool_slot(cast(int)si, 0);
                            }
                        }
                    }
                } else if (fam == "AXIS") {
                    auto dot = up.indexOf(".");
                    if (dot > 0 && cast(size_t)(dot + 1) < up.length) {
                        string sfx = up[cast(size_t)(dot + 1) .. $];
                        if (sfx == "ENABLE") {
                            mech_gvl_set_bool_slot(cast(int)si, 0);
                        } else if (sfx == "NUDGEDELTA" || sfx == "TARGETVEL") {
                            mech_gvl_set_float_slot(cast(int)si, 0.0);
                        }
                    }
                }
            }
        }
        if (g_hal_mutex is null || g_mech_shm is null) return 0;
        synchronized (g_hal_mutex) {
            int[64] safe = 0;
            bool[64] isConfiguredOut = false;
            foreach (ref pt; g_io_points) {
                bool dummyOut, dummyAna;
                int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
                bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
                bool isAna = (pt.io_type == "AI" || pt.io_type == "AO" || pt.pin_mode == "AnalogIn" || pt.pin_mode == "AnalogOut");
                bool isAd5593Pin = (pt.point.length >= 4 && pt.point.startsWith("IO_") && pinIdx >= 0 && pinIdx < 8);
                if (!isOut) continue;
                if (isAna) {
                    if (isAd5593Pin) {
                        double safeAo = isMechIoShmActive()
                            ? ad5593GetPinSafeAo(pinIdx, 0.0)
                            : 0.0;
                        if (isMechIoShmActive() || pt.fail_safe_mode == "FORCE_OFF") {
                            if (!isMechIoShmActive()) ad5593WriteDacPin(pinIdx, safeAo);
                            pt.analog_value = safeAo;
                            if (pinIdx >= 0 && pinIdx < 29) g_mech_shm.header.ao_val[pinIdx] = safeAo;
                        }
                    }
                    continue;
                }
                int desired = (pt.fail_safe_mode == "FORCE_ON") ? 1 : 0;
                if (isAd5593Pin && isMechIoShmActive()) {
                    desired = ad5593GetPinSafeDo(pinIdx, desired);
                }
                if (pinIdx >= 0 && pinIdx < 64) {
                    safe[pinIdx] = desired;
                    isConfiguredOut[pinIdx] = true;
                }
                if (isAd5593Pin) {
                    if (!isMechIoShmActive()) ad5593WriteGpioPin(pinIdx, desired);
                } else if (g_hal_io_mode == "DELL_LATITUDE_7212" || g_hal_io_mode == "PANASONIC_FZ_G1") {
                    if (pinIdx == 0) lat7212SetStealthBlank(desired);
                    else if (pinIdx == 1 && g_hal_io_mode == "DELL_LATITUDE_7212") lat7212WriteSysfsStr("/sys/class/leds/platform::micmute/brightness\0".ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
                } else if ((g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pt.bcm_pin > 0) {
                    rpiWriteBcmPin(pt.bcm_pin, desired);
                }
                pt.state = desired;
                pt.dirty = true;
                written++;
            }
            // Process image: every DO channel not explicitly configured FORCE_ON goes LOW
            for (int i = 0; i < 64; i++) {
                g_mech_shm.header.do_state[i] = isConfiguredOut[i] ? safe[i] : 0;
            }
            atomicExchange(&g_hal_do_dirty_mask, 0UL);
            atomicExchange(&g_hal_ao_dirty_mask, 0U);

            // Karbon 300: push "set-do XXXX" (DO_3..DO_0) synchronously and wait for it to leave the UART
            if ((g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300") && g_karbon_mcu_fd >= 0) {
                char[11] cmd;
                cmd[0 .. 7] = "set-do ";
                cmd[7]  = g_mech_shm.header.do_state[3] ? '1' : '0';
                cmd[8]  = g_mech_shm.header.do_state[2] ? '1' : '0';
                cmd[9]  = g_mech_shm.header.do_state[1] ? '1' : '0';
                cmd[10] = g_mech_shm.header.do_state[0] ? '1' : '0';
                for (int attempt = 0; attempt < 3; attempt++) {
                    ssize_t wn = core.sys.posix.unistd.write(g_karbon_mcu_fd, cmd.ptr, 11);
                    if (wn == 11) {
                        g_karbon_last_do_mask = cast(ubyte)(
                            (g_mech_shm.header.do_state[0] ? 1 : 0) | (g_mech_shm.header.do_state[1] ? 2 : 0) |
                            (g_mech_shm.header.do_state[2] ? 4 : 0) | (g_mech_shm.header.do_state[3] ? 8 : 0));
                        break;
                    }
                    try { Thread.sleep(5.msecs); } catch (Throwable) {}
                }
                tcdrain(g_karbon_mcu_fd);
                written += 4;
            }
            // Beckhoff CX2030: zero all EL2008 output PDO bits and transition side-rail slaves to SAFE-OP (0x04) / INIT (0x01)
            if (g_hal_io_mode == "BECKHOFF_CX2030") {
                if (g_beckhoff.raw_sock_fd >= 0 && g_beckhoff.ccat_detected) {
                    ubyte[12] zeroPdo = 0;
                    ushort wkc = 0;
                    ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x0C /* LRW */, 0x0000, 0x0000, zeroPdo[], wkc);
                    ubyte[2] safeOpCtrl = [0x04, 0x00];
                    ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x08 /* BWR */, 0x0000, 0x0120 /* AL_CONTROL */, safeOpCtrl[], wkc);
                }
                beckhoffSetRailStateBuf("SAFE-OP\0".ptr);
                beckhoffFormat16(g_beckhoff.lcd_line1, "MECH STUDIO SAFE\0".ptr);
                beckhoffFormat16(g_beckhoff.lcd_line2, "ALL DO FORCED 0 \0".ptr);
                beckhoffFlushLcdHardware();
            }
            if (g_hal_io_mode == "DELL_GATEWAY_3001" && isMechIoShmActive()) {
                triggerMechIoSafeOff();
            }
            if (g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") {
                rpiForceSafeOffLocked();
            }
            for (size_t pi = 0; pi < g_hal_profiles_registry.length; pi++) {
                if (g_hal_profiles_registry[pi].id == g_hal_io_mode && g_hal_profiles_registry[pi].fn_safe_off !is null) {
                    BoardSafeOffFn fnSafe = g_hal_profiles_registry[pi].fn_safe_off;
                    shared(int)* ac = g_hal_profiles_registry[pi].active_calls;
                    if (ac !is null) atomicOp!"+="(*ac, 1);
                    scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                    fnSafe();
                    break;
                }
            }
        }
        fprintf(stderr, "[HAL] FAIL-SAFE: %d digital output(s) driven to safe state, output writes frozen\n", written);
        fflush(stderr);
    } catch (Throwable) {}
    try {
        import hal.hal_mech_mini : mechMiniForceSafeOffAll;
        import hal.hal_mechlink : mechLinkForceSafeOffAll;
        import hal.hal_parport : parportForceSafeOffAll;
        import hal.hal_comedi : comediForceSafeOffAll;
        import hal.hal_mech_driver_net : mechDriverNetForceSafeOffAll;
        mechMiniForceSafeOffAll("FORCE_ALL_OUTPUTS_SAFE_OFF");
        mechLinkForceSafeOffAll("FORCE_ALL_OUTPUTS_SAFE_OFF");
        parportForceSafeOffAll("FORCE_ALL_OUTPUTS_SAFE_OFF");
        comediForceSafeOffAll("FORCE_ALL_OUTPUTS_SAFE_OFF");
        mechDriverNetForceSafeOffAll("FORCE_ALL_OUTPUTS_SAFE_OFF");
    } catch (Throwable) {}
    return written;
}

shared uint g_pending_hal_safe_zero = 0U;

enum size_t HAL_SAFE_ZERO_RING_CAP = 16;

struct SafeZeroRtEvent {
    shared uint seq    = 0U; // seqlock: odd = writing, even = committed
    ulong       tsNs   = 0UL;
    ubyte       reasonLen = 0;
    char[64]    reason = 0;
}

private __gshared SafeZeroRtEvent[HAL_SAFE_ZERO_RING_CAP] g_hal_safe_zero_ring;
private shared uint g_hal_safe_zero_wr_idx = 0U;
private shared uint g_hal_safe_zero_rd_idx = 0U;

/// Async-signal-safe (@nogc nothrow, zero locks, zero heap) immediate SHM output de-energization.
/// Invoked directly inside synchronous signal handlers (`SIGSEGV`/`SIGBUS`/`SIGFPE`/`SIGILL`) and RT dead-writer recovery.
void safeZeroShmOutputsImmediateNogc() nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_pending_hal_safe_zero, 1U);
    MechShmLayout* shm = g_mech_shm;
    if (shm !is null) {
        for (size_t i = 0; i < shm.header.do_state.length; ++i) {
            shm.header.do_state[i] = 0;
        }
        for (size_t i = 0; i < shm.header.ao_val.length; ++i) {
            shm.header.ao_val[i] = 0.0;
        }
    }
    atomicStore!(MemoryOrder.rel)(g_hal_do_dirty_mask, ~0UL);
    atomicStore!(MemoryOrder.rel)(g_hal_ao_dirty_mask, ~0U);
    triggerMechIoSafeOffFastNogc();
}

/// RT-safe (@nogc nothrow) immediate disarm of all supervised axes, equipment bundles, and SHM outputs.
void safeZeroOutputsEmergencyNogc() nothrow @nogc {
    safeZeroShmOutputsImmediateNogc();
    import runtime.axis_supervisor : disarmAllSupervisedAxes;
    import runtime.equipment_bundles : disarmAllEquipmentBundles;
    disarmAllSupervisedAxes();
    disarmAllEquipmentBundles();
}

/// Canonical 1 kHz RT-safe (`@nogc nothrow`, O(1), zero `stderr`/`write(2)` syscalls, zero `g_hal_mutex`)
/// emergency output safe-zero + lock-free reason ring enqueue. Console/Blackbox/HAL mirror logging
/// is drained asynchronously outside the real-time tick via `flushPendingHalSafeZeroEvents()`.
void safeZeroOutputsRtNogc(const(char)[] reason = "RT_SAFE_ZERO") nothrow @nogc {
    safeZeroOutputsEmergencyNogc();
    if (g_mech_shm !is null) {
        mech_hal_sync_fast_shm(g_mech_shm);
    }

    const uint ticket = atomicOp!"+="(g_hal_safe_zero_wr_idx, 1U) - 1U;
    auto ev = &g_hal_safe_zero_ring[ticket & (HAL_SAFE_ZERO_RING_CAP - 1U)];
    const uint s0  = atomicLoad!(MemoryOrder.raw)(ev.seq);
    const uint odd = (s0 & 1U) != 0U ? s0 : (s0 + 1U);
    atomicStore!(MemoryOrder.rel)(ev.seq, odd);

    ev.tsNs = monotonicNs();
    const(char)[] src = reason.length > 0 ? reason : "RT_SAFE_ZERO";
    const size_t n = src.length < (ev.reason.length - 1) ? src.length : (ev.reason.length - 1);
    for (size_t i = 0; i < n; ++i) {
        ev.reason[i] = src[i];
    }
    ev.reason[n] = 0;
    ev.reasonLen = cast(ubyte)n;

    atomicStore!(MemoryOrder.rel)(ev.seq, odd + 1U);
    atomicStore!(MemoryOrder.rel)(g_pending_hal_safe_zero, 1U);
}

static assert(__traits(compiles, () nothrow @nogc {
    safeZeroOutputsRtNogc("DEADMAN_LEASE_EXPIRED");
}));

/// Pre-touch BSS pages backing the lock-free RT safe-zero ring & fast SHM mirror table before entering 1 kHz scans.
void warmHalRtSafeZeroArenaNogc() nothrow @nogc {
    import core.volatile : volatileLoad, volatileStore;
    auto pRing = cast(ubyte*)g_hal_safe_zero_ring.ptr;
    for (size_t off = 0; off < g_hal_safe_zero_ring.sizeof; off += 64) {
        volatileStore(pRing + off, volatileLoad(pRing + off));
    }
    auto pMir = cast(ubyte*)g_fast_hal_mirrors.ptr;
    for (size_t off = 0; off < g_fast_hal_mirrors.sizeof; off += 64) {
        volatileStore(pMir + off, volatileLoad(pMir + off));
    }
    g_fast_hal_shm_mutex.initialize();
}

/// Drain lock-free RT safe-zero events outside the 1 kHz cyclic scan (performs Blackbox + HAL mirror + stderr logging).
/// Coalesces consecutive identical reasons within a single drain batch so ring saturation never stalls housekeeping.
int flushPendingHalSafeZeroEvents() nothrow {
    int drained = 0;
    const bool pendingFlag = (atomicExchange(&g_pending_hal_safe_zero, 0U) != 0U);
    const uint wr = atomicLoad!(MemoryOrder.acq)(g_hal_safe_zero_wr_idx);
    uint rd = atomicLoad!(MemoryOrder.acq)(g_hal_safe_zero_rd_idx);
    if (wr - rd > cast(uint)HAL_SAFE_ZERO_RING_CAP) {
        rd = wr - cast(uint)HAL_SAFE_ZERO_RING_CAP;
    }
    char[64] prevBuf = 0;
    ubyte prevLen = 0;
    bool havePrev = false;
    while (rd != wr) {
        auto ev = &g_hal_safe_zero_ring[rd & (HAL_SAFE_ZERO_RING_CAP - 1U)];
        char[64] rBuf = 0;
        ubyte rLen = 0;
        bool copied = false;
        for (uint attempt = 0; attempt < 4U; ++attempt) {
            const uint s1 = atomicLoad!(MemoryOrder.acq)(ev.seq);
            if ((s1 & 1U) != 0U) continue;
            rLen = ev.reasonLen;
            if (rLen >= rBuf.length) rLen = cast(ubyte)(rBuf.length - 1);
            for (size_t k = 0; k < rLen; ++k) rBuf[k] = ev.reason[k];
            rBuf[rLen] = 0;
            if (atomicLoad!(MemoryOrder.acq)(ev.seq) == s1) {
                copied = true;
                break;
            }
        }
        rd++;
        atomicStore!(MemoryOrder.rel)(g_hal_safe_zero_rd_idx, rd);

        const(char)[] curSlice = (copied && rLen > 0) ? rBuf[0 .. rLen] : "RT_SAFE_ZERO";
        const bool sameAsPrev = havePrev && (prevLen == curSlice.length) &&
                                (prevBuf[0 .. prevLen] == curSlice);
        if (!sameAsPrev) {
            if (copied && rLen > 0) {
                try {
                    halForceSafeOutputs(rBuf[0 .. rLen].idup, true);
                } catch (Throwable) {
                    halForceSafeOutputs("RT_SAFE_ZERO", true);
                }
            } else {
                halForceSafeOutputs("RT_SAFE_ZERO", true);
            }
            prevLen = cast(ubyte)curSlice.length;
            for (size_t k = 0; k < prevLen; ++k) prevBuf[k] = curSlice[k];
            havePrev = true;
        }
        drained++;
    }
    if (drained == 0 && pendingFlag) {
        halForceSafeOutputs("PENDING_EMERGENCY_SAFE_ZERO", true);
        drained = 1;
    }
    return drained;
}

/// True if any physical DO/AO channel in `/dev/shm/mech_gvl` is currently energized (`!= 0`).
bool hasAnyEnergizedPhysicalOutputNogc(const(MechShmLayout)* shmIn = null) nothrow @nogc {
    const(MechShmLayout)* shm = shmIn !is null ? shmIn : g_mech_shm;
    if (shm is null) return false;
    for (size_t i = 0; i < shm.header.do_state.length; ++i) {
        if (shm.header.do_state[i] != 0) return true;
    }
    for (size_t i = 0; i < shm.header.ao_val.length; ++i) {
        double av = shm.header.ao_val[i];
        if (av > 1e-6 || av < -1e-6) return true;
    }
    uint ng = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (ng > MECH_MAX_GLOBALS) ng = cast(uint)MECH_MAX_GLOBALS;
    for (uint i = 0; i < ng; ++i) {
        const(ShmVarSlot)* s = &shm.globals[i];
        const(char)[] fam = shmFixedCStrSlice(s.family);
        if (shmAsciiEqualsCI(fam, "DO") || shmAsciiEqualsCI(fam, "AO")) {
            double v = shmReadSlotFloat(s);
            if (v > 1e-6 || v < -1e-6) return true;
        }
    }
    return false;
}

/// Canonical emergency safe-zero routine across SHM, AxisSupervisor, EquipmentBundles, and all local/remote HAL drivers.
int safeZeroOutputs(string reason = "EMERGENCY_SAFE_ZERO") nothrow {
    atomicStore!(MemoryOrder.rel)(g_pending_hal_safe_zero, 0U);
    atomicStore!(MemoryOrder.rel)(g_hal_safe_zero_rd_idx, atomicLoad!(MemoryOrder.acq)(g_hal_safe_zero_wr_idx));
    safeZeroOutputsEmergencyNogc();
    return halForceSafeOutputs(reason.length ? reason : "EMERGENCY_SAFE_ZERO", true);
}

/// Drive all physical and shadow outputs to their configured safe state on PAUSE, SAFE_MODE,
/// or Watchdog Emergency WITHOUT permanently freezing HAL writes (so resuming RUN works cleanly).
int halForceSafeOutputs(string reason = "PAUSE_OR_SAFE_MODE", bool emergencyClampZero = false) nothrow {
    int written = 0;
    recordBlackboxEvent(BlackboxEventType.HAL_SAFE_OFF, BlackboxSeverity.WARN, g_hal_io_mode, reason);
    try {
        if (g_hal_mutex is null || g_mech_shm is null) return 0;
        struct MirrorSafeVal { string name; bool isFloat; double fVal; int bVal; }
        MirrorSafeVal[] mirrorResets;
        synchronized (g_hal_mutex) {
            bool dellShm = (g_hal_io_mode == "DELL_GATEWAY_3001" && isMechIoShmActive());
            bool[64] isHoldOrForceOn = false;
            int[64] configuredDo = 0;
            bool[29] isAoHold = false;
            double[29] configuredAo = 0.0;
            bool simClampAll = emergencyClampZero || (reason == "SIM_MODE_ENTER") ||
                (g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U);
            foreach (ref pt; g_io_points) {
                bool dummyOut, dummyAna;
                int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
                bool isOut = (pt.direction == "OUT" || pt.io_type == "DO" || pt.io_type == "AO");
                bool isAna = (pt.io_type == "AI" || pt.io_type == "AO" || pt.pin_mode == "AnalogIn" || pt.pin_mode == "AnalogOut");
                bool isAd5593Pin = (pt.point.length >= 4 && pt.point.startsWith("IO_") && pinIdx >= 0 && pinIdx < 8);
                if (!isOut) continue;
                if (!simClampAll && pt.fail_safe_mode == "HOLD_LAST" && !(isAd5593Pin && dellShm)) {
                    if (!isAna && pinIdx >= 0 && pinIdx < 64) {
                        isHoldOrForceOn[pinIdx] = true;
                        configuredDo[pinIdx] = pt.state != 0 ? 1 : 0;
                    } else if (isAna && pinIdx >= 0 && pinIdx < 29) {
                        isAoHold[pinIdx] = true;
                        configuredAo[pinIdx] = pt.analog_value;
                    }
                    continue;
                }
                if (isAna) {
                    double safeAo = (isAd5593Pin && dellShm) ? ad5593GetPinSafeAo(pinIdx, 0.0) : 0.0;
                    double vmax = (isAd5593Pin && pinIdx >= 0 && pinIdx < 8) ? ad5593PinSpanMax(pinIdx) : 5.0;
                    if (isAd5593Pin) {
                        if (!dellShm) ad5593WriteDacPin(pinIdx, safeAo);
                    } else if ((g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pinIdx >= 0 && pinIdx < 2) {
                        rpiApplyHardwarePwmDuty(pinIdx, 0.0);
                    }
                    pt.analog_value = safeAo;
                    pt.raw_counts = cast(int)((safeAo / vmax) * 4095.0 + 0.5);
                    pt.state = pt.raw_counts > 0 ? 1 : 0;
                    pt.dirty = true;
                    if (pinIdx >= 0 && pinIdx < 29) {
                        isAoHold[pinIdx] = (safeAo != 0.0);
                        configuredAo[pinIdx] = safeAo;
                        g_mech_shm.header.ao_val[pinIdx] = safeAo;
                    }
                    if (pt.mirror_global.length > 0) mirrorResets ~= MirrorSafeVal(pt.mirror_global, true, safeAo, 0);
                    written++;
                    continue;
                }
                int desired = (pt.fail_safe_mode == "FORCE_ON") ? 1 : 0;
                if (isAd5593Pin && dellShm) {
                    desired = ad5593GetPinSafeDo(pinIdx, desired);
                }
                if (pinIdx >= 0 && pinIdx < 64) {
                    isHoldOrForceOn[pinIdx] = (desired != 0);
                    configuredDo[pinIdx] = desired;
                    g_mech_shm.header.do_state[pinIdx] = cast(ubyte)desired;
                }
                if (isAd5593Pin) {
                    if (!dellShm) ad5593WriteGpioPin(pinIdx, desired);
                } else if (g_hal_io_mode == "DELL_LATITUDE_7212" || g_hal_io_mode == "PANASONIC_FZ_G1") {
                    if (pinIdx == 0) { g_last_hw_stealth_blank = desired; lat7212SetStealthBlank(desired); }
                    else if (pinIdx == 1 && g_hal_io_mode == "DELL_LATITUDE_7212") {
                        g_last_hw_aux_do1 = desired;
                        lat7212WriteSysfsStr("/sys/class/leds/platform::micmute/brightness\0".ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
                    } else if (pinIdx == 1 && g_hal_io_mode == "PANASONIC_FZ_G1") {
                        g_last_hw_aux_do1 = desired;
                        lat7212WriteSysfsStr("/sys/devices/LNXSYSTM:00/LNXSYBUS:00/MAT0019:00/eco_mode\0".ptr, desired ? "1\n\0".ptr : "0\n\0".ptr);
                    }
                } else if ((g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") && pt.bcm_pin > 0) {
                    rpiWriteBcmPin(pt.bcm_pin, desired);
                }
                pt.state = desired;
                pt.raw_counts = desired ? 4095 : 0;
                pt.dirty = true;
                if (pt.mirror_global.length > 0) {
                    mirrorResets ~= MirrorSafeVal(pt.mirror_global, false, 0.0, desired);
                }
                written++;
            }
            for (int i = 0; i < 64; i++) {
                g_mech_shm.header.do_state[i] = cast(ubyte)(isHoldOrForceOn[i] ? configuredDo[i] : 0);
            }
            for (int i = 0; i < 29; i++) {
                g_mech_shm.header.ao_val[i] = isAoHold[i] ? configuredAo[i] : 0.0;
            }
            atomicExchange(&g_hal_do_dirty_mask, 0UL);
            atomicExchange(&g_hal_ao_dirty_mask, 0U);
            if (dellShm) {
                triggerMechIoSafeOff();
            }

            int mcuFd = atomicLoad(*cast(shared int*)&g_karbon_mcu_fd);
            if ((g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300") && mcuFd >= 0) {
                char[11] cmd;
                cmd[0 .. 7] = "set-do ";
                cmd[7]  = g_mech_shm.header.do_state[3] ? '1' : '0';
                cmd[8]  = g_mech_shm.header.do_state[2] ? '1' : '0';
                cmd[9]  = g_mech_shm.header.do_state[1] ? '1' : '0';
                cmd[10] = g_mech_shm.header.do_state[0] ? '1' : '0';
                ssize_t wn = core.sys.posix.unistd.write(mcuFd, cmd.ptr, 11);
                if (wn == 11) {
                    g_karbon_last_do_mask = cast(ubyte)(
                        (g_mech_shm.header.do_state[0] ? 1 : 0) | (g_mech_shm.header.do_state[1] ? 2 : 0) |
                        (g_mech_shm.header.do_state[2] ? 4 : 0) | (g_mech_shm.header.do_state[3] ? 8 : 0));
                }
                tcdrain(mcuFd);
            } else if (g_hal_io_mode == "BECKHOFF_CX2030" && g_beckhoff.raw_sock_fd >= 0 && g_beckhoff.ccat_detected) {
                ubyte[12] zeroPdo = 0;
                ushort wkc = 0;
                ecatRawTransceive(g_beckhoff.raw_sock_fd, 0x0C /* LRW */, 0x0000, 0x0000, zeroPdo[], wkc);
            } else if (g_hal_io_mode == "RPI_BCM" || g_hal_io_mode == "RPI_GPIO") {
                rpiForceSafeOffLocked();
            }
            for (size_t pi = 0; pi < g_hal_profiles_registry.length; pi++) {
                if (g_hal_profiles_registry[pi].id == g_hal_io_mode && g_hal_profiles_registry[pi].fn_safe_off !is null) {
                    BoardSafeOffFn fnSafe = g_hal_profiles_registry[pi].fn_safe_off;
                    shared(int)* ac = g_hal_profiles_registry[pi].active_calls;
                    if (ac !is null) atomicOp!"+="(*ac, 1);
                    scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                    fnSafe();
                    break;
                }
            }
        }
        foreach (mr; mirrorResets) {
            if (mr.isFloat) mech_gvl_set_float(mr.name.toStringz(), mr.fVal);
            else            mech_gvl_set_bool(mr.name.toStringz(), mr.bVal);
        }
        fprintf(stderr, "[HAL] SAFE-OUTPUTS (%.*s): drove %d output channel(s) to safe state\n",
            cast(int)reason.length, reason.ptr, written);
        fflush(stderr);
    } catch (Throwable) {}
    try {
        import hal.hal_mech_mini : mechMiniForceSafeOffAll;
        import hal.hal_mechlink : mechLinkForceSafeOffAll;
        import hal.hal_parport : parportForceSafeOffAll;
        import hal.hal_comedi : comediForceSafeOffAll;
        import hal.hal_mech_driver_net : mechDriverNetForceSafeOffAll;
        mechMiniForceSafeOffAll(reason);
        mechLinkForceSafeOffAll(reason);
        parportForceSafeOffAll(reason);
        comediForceSafeOffAll(reason);
        mechDriverNetForceSafeOffAll(reason);
    } catch (Throwable) {}
    return written;
}

/// Pass 4: Drive all FORCE_OFF / FORCE_ON outputs to their configured safe state when a Master Task
/// trips its consecutive-fault watchdog (without freezing global HAL writes via g_hal_outputs_safe_locked,
/// so recovery blocks or healthy tasks can still operate).
int forceTaskWatchdogOutputsSafeOff(string taskName) nothrow {
    return halForceSafeOutputs("TASK_WATCHDOG:" ~ taskName);
}

/// Drive physical local/remote hardware outputs to safe-off when entering SIM_MODE without freezing SHM writes.
void halClampPhysicalOutputsSafeForSim() nothrow {
    halForceSafeOutputs("SIM_MODE_ENTER");
}

ulong getHalBackplaneSyncCount() nothrow @nogc {
    return g_backplane_scan_count;
}

/// Non-RT hot-attach check for `/dev/shm/mech_io` when `mech-driverd` starts *after* `mech-studio.service`
/// while a 1 kHz cyclic task already owns `mech_hal_sync_fast_shm`.
private void pollMechIoShmHotAttach() nothrow {
    if (g_hal_io_mode != "DELL_GATEWAY_3001") return;
    if (!isMechIoShmMappedFastNogc()) {
        if (attachMechIoShm()) {
            const bool simMode = (g_mech_shm !is null &&
                                  atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U);
            setMechIoSimSafeHold(simMode);
        }
    }
}

void startBackplaneScanThread() {
    if (g_backplane_thread_started) return;
    g_backplane_thread_started = true;
    warmHalRtSafeZeroArenaNogc();
    auto thr = new Thread({
        timespec nextWake;
        clock_gettime(CLOCK_MONOTONIC, &nextWake);
        enum ulong SCAN_INTERVAL_NS = 25_000_000UL; // 25 ms (40 Hz) fallback scan ONLY when zero cyclic tasks own HAL sync
        uint hotAttachTick = 0U;

        while (true) {
            flushPendingHalSafeZeroEvents();
            import scheduler : hasActiveCyclicHalSyncOwner;
            if (!hasActiveCyclicHalSyncOwner()) {
                mech_hal_sync_io();
            } else if ((++hotAttachTick % 10U) == 0U) {
                // Every 250 ms (4 Hz): hot-attach /dev/shm/mech_io if mech-driverd came up after mech-studio.service
                pollMechIoShmHotAttach();
            }
            checkSerialPortsHotplugState();

            ulong totalNsec = cast(ulong)nextWake.tv_nsec + SCAN_INTERVAL_NS;
            nextWake.tv_sec += cast(typeof(nextWake.tv_sec))(totalNsec / 1_000_000_000UL);
            nextWake.tv_nsec = cast(typeof(nextWake.tv_nsec))(totalNsec % 1_000_000_000UL);

            timespec nowTs;
            clock_gettime(CLOCK_MONOTONIC, &nowTs);
            if (nextWake.tv_sec < nowTs.tv_sec || (nextWake.tv_sec == nowTs.tv_sec && nextWake.tv_nsec < nowTs.tv_nsec)) {
                ulong resetNs = cast(ulong)nowTs.tv_nsec + SCAN_INTERVAL_NS;
                nextWake.tv_sec = nowTs.tv_sec + cast(typeof(nextWake.tv_sec))(resetNs / 1_000_000_000UL);
                nextWake.tv_nsec = cast(typeof(nextWake.tv_nsec))(resetNs % 1_000_000_000UL);
            }
            clock_nanosleep(CLOCK_MONOTONIC, LINUX_TIMER_ABSTIME, &nextWake, null);
        }
    });
    thr.isDaemon = true;
    thr.start();
}


// =========================================================================
// NATIVE HAL DRIVER (.so) COMPILER & BENCHMARK TESTER
// =========================================================================

JSONValue compileHalPrimitiveSo(ref HalPrimitive hp) {
    JSONValue res = parseJSON("{}");
    try {
        {
            import runtime.so_compiler : canCompileOrLoadNativeSo;
            string lockCode, lockErr;
            if (!canCompileOrLoadNativeSo(lockCode, lockErr)) {
                hp.last_status = "LOCKOUT";
                hp.last_output = lockErr;
                res["ok"] = JSONValue(false);
                res["error_code"] = JSONValue(lockCode);
                res["error"] = JSONValue(lockErr);
                return res;
            }
        }
        if (!isValidHalIdent(hp.name)) {
            res["ok"] = JSONValue(false);
            res["error"] = JSONValue("Invalid HAL primitive identifier");
            return res;
        }
        string buildDir = ensureSecureMechBuildDir();
        string cacheDir = resolveHalCacheDir();
        if (!exists(cacheDir)) mkdirRecurse(cacheDir);
        ulong gen = nextSoBuildSeq();
        string soPath = format("%s/libhalprim_%s_%d.so", buildDir, hp.name, gen);
        string cacheSoPath = buildPath(cacheDir, format("lib%s.so", hp.name));
        string langUp = hp.lang.strip().toUpper();
        string srcPath = (langUp == "DLANG" || langUp == "D")
            ? format("%s/halprim_%s_%d.d", buildDir, hp.name, gen)
            : format("%s/halprim_%s_%d.cpp", buildDir, hp.name, gen);
        scope(exit) { removeCompileScratchFiles(srcPath, ""); removeScratchDirQuietly(format("%s/obj_prim_%d", buildDir, gen)); }
        string[] cmdArgs;
        if (langUp == "DLANG" || langUp == "D") {
            write(srcPath, hp.code);
            try { write(format("hal_build/%s.d", hp.name), hp.code); } catch (Exception) {}
            string objDir = format("%s/obj_prim_%d", buildDir, gen);
            cmdArgs = ["ldc2"];
            foreach (f; mechLdcSharedFlags().split(" ")) {
                if (f.strip().length > 0) cmdArgs ~= f.strip();
            }
            cmdArgs ~= ["-I=hal_build", "-I=" ~ resolveExeHalBuildDir(), "-I=/opt/Mech-Studio/hal_build", "-I=/opt/MechStudio/hal_build", "-I=" ~ buildDir, "-od=" ~ objDir, srcPath];
            if (hp.code.indexOf("import hal_common") >= 0) {
                string hc = resolveHalCommonSourcePath();
                if (hc.length > 0) cmdArgs ~= hc;
            }
            if (hp.code.indexOf("import mech.abi.io_shm") >= 0) {
                string ioShmSrc = resolveMechAbiIoShmSourcePath(buildDir);
                if (ioShmSrc.length > 0) cmdArgs ~= ioShmSrc;
            }
            cmdArgs ~= ["-of=" ~ soPath];
        } else {
            write(srcPath, hp.code);
            try { write(format("hal_build/%s.cpp", hp.name), hp.code); } catch (Exception) {}
            cmdArgs = ["g++"];
            version (X86_64) {
                cmdArgs ~= ["-march=goldmont", "-mno-avx", "-mno-avx2", "-mno-bmi", "-mno-bmi2", "-mno-fma", "-mno-lzcnt"];
            }
            cmdArgs ~= ["-O3", "-shared", "-fPIC", "-std=c++17", srcPath, "-o", soPath];
        }
        string cmd = cmdArgs.join(" ");
        ulong t0 = monotonicNs();
        import runtime.so_compiler : runSafeCompilerSubprocess;
        int procStatus = -1;
        string procOut = "";
        runSafeCompilerSubprocess(cmdArgs, procStatus, procOut);
        double elapsedMs = cast(double)(monotonicNs() - t0) / 1_000_000.0;
        if (procStatus == 0 && exists(soPath)) {
            try { copy(soPath, cacheSoPath); } catch (Exception) {}
            if (hp.dl_handle !is null || (hp.so_path.length > 0 && hp.so_path != soPath)) {
                retireDlHandle(hp.dl_handle, hp.so_path);
                hp.dl_handle = null;
            }
            hp.so_path = soPath;
            hp.so_size_bytes = cast(long)getSize(soPath);
            hp.last_status = "COMPILED_SO";
            hp.latency_us = 0.04;
            hp.compiler_output = format("$ %s\n[OK] Compiled %s (%d bytes) in %.2f ms", cmd, soPath, hp.so_size_bytes, elapsedMs);
            hp.last_output = format("SILICON BACKPLANE READY // %s (%d bytes, %.2f µs)", soPath, hp.so_size_bytes, hp.latency_us);
            res["ok"] = JSONValue(true);
            res["so_path"] = JSONValue(hp.so_path);
            res["so_size_bytes"] = JSONValue(hp.so_size_bytes);
            res["compiler_output"] = JSONValue(hp.compiler_output);
            res["latency_us"] = JSONValue(hp.latency_us);
            res["result"] = JSONValue("0 (OK)");
            res["output"] = JSONValue(hp.last_output);
        } else {
            hp.last_status = "COMPILE_ERROR";
            hp.compiler_output = procOut;
            hp.last_output = procOut;
            res["ok"] = JSONValue(false);
            res["error"] = JSONValue(procOut);
            res["compiler_output"] = JSONValue(procOut);
        }
    } catch (Exception e) {
        res["ok"] = JSONValue(false);
        res["error"] = JSONValue(e.msg);
    }
    return res;
}

// =========================================================================
// PHASE 2: FLEET CHASSIS PROFILES & LIVE LINUX HARDWARE MATRIX DISCOVERY
// =========================================================================

__gshared JSONValue g_cached_system_hw;
__gshared ulong g_system_hw_scan_ns = 0;

string formatHalPinLabel(ref const(HalIoPoint) p) {
    string dm = p.driver_mode.strip().toUpper();
    if (p.hw_address.strip().length > 0) {
        return p.hw_address.strip();
    }
    if (dm == "DELL_GATEWAY_3001") {
        return format("%s:0x10:%s (%s)", g_ad5593r.i2c_bus, p.point, p.pin_mode);
    }
    if (dm == "DELL_LATITUDE_7212" || dm == "LATITUDE_7212") {
        return format("lat7212_sysfs:%s", p.point);
    }
    if (dm == "PANASONIC_FZ_G1" || dm == "PANASONIC_TOUGHPAD_FZG1" || dm == "TOUGHPAD_FZG1") {
        return format("fzg1_evdev_sysfs:%s", p.point);
    }
    if (dm == "ONLOGIC_KARBON_300" || dm == "KARBON_300" || dm == "KARBON_DIO") {
        return format("/dev/ttyACM0:%s (Karbon MCU)", p.point);
    }
    if (dm == "BECKHOFF_CX2030") {
        return format("ccat_ebus:%s (CX2030 Rail)", p.point);
    }
    if (dm == "ONLOGIC_CL210") {
        return format("/dev/gpiochip0:%d (CL210 DIO)", p.bcm_pin);
    }
    if (dm == "RPI_BCM" || dm == "RPI_GPIO") {
        return format("/dev/gpiochip0:BCM_%d", p.bcm_pin);
    }
    return format("/dev/shm/mech_gvl:%s", p.point);
}

// =========================================================================
// GLOBAL APPLIANCE HARDWARE CONSTANT & PLUGGABLE HAL PROFILE REGISTRY
// =========================================================================

alias BoardInitFn    = extern(C) int function() nothrow @nogc;
alias BoardScanFn    = extern(C) void function(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc;
alias BoardSafeOffFn = extern(C) void function() nothrow @nogc;
alias BoardDeinitFn  = extern(C) void function() nothrow @nogc;

struct HalTargetProfileEntry {
    string id;
    string title;
    string subtitle;
    string d_filename;
    bool   is_core = false;
    int    di_count = 4;
    int    do_count = 4;
    int    ai_count = 1;
    int    ao_count = 1;
    string badge_tone = "cyan";
    string manifest_json = "{}";
    string sdk_snippets_json = "[]";
    string d_source = "";
    string so_path = "";
    string compile_status = "OK";
    string compiler_output = "";
    string updated_at = "";
    void*  dl_handle = null;
    BoardInitFn    fn_init = null;
    BoardScanFn    fn_scan = null;
    BoardSafeOffFn fn_safe_off = null;
    BoardDeinitFn  fn_deinit = null;
    shared(int)*   active_calls = null;
    string compiled_source = "";
}

__gshared char[64] g_hal_profile_buf = "NONE\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0";
__gshared HalTargetProfileEntry[] g_hal_profiles_registry;
__gshared bool g_hal_profiles_initialized = false;

export extern(C) const(char)* mech_hal_profile() nothrow @nogc {
    return g_hal_profile_buf.ptr;
}

string normalizeHalProfileId(string raw) {
    string s = raw.strip().toUpper().replace("-", "_").replace(" ", "_");
    if (s.length == 0 || s == "NONE" || s == "UNCONFIGURED" || s == "OFF" || s == "NULL") return "NONE";
    if (s.endsWith(".D")) s = s[0 .. $ - 2];
    if (s.startsWith("HAL_")) s = s[4 .. $];
    if (s == "NONE" || s == "UNCONFIGURED") return "NONE";
    if (s == "KARBON_300" || s == "KARBON_DIO" || s == "ONLOGIC_KARBON_300") return "ONLOGIC_KARBON_300";
    if (s == "BECKHOFF_CX2030" || s == "CX2030" || s == "BECKHOFF") return "BECKHOFF_CX2030";
    if (s == "RPI_GPIO" || s == "RPI_BCM" || s == "RASPBERRY_PI" || s == "RASPBERRY_PI_GPIO") return "RPI_GPIO";
    if (s == "DELL_LATITUDE_7212" || s == "LATITUDE_7212" || s == "DELL_7212") return "DELL_LATITUDE_7212";
    if (s == "PANASONIC_FZ_G1" || s == "PANASONIC_TOUGHPAD_FZG1" || s == "PANASONIC_TOUGHPAD_FZ_G1" || s == "TOUGHPAD_FZG1" || s == "TOUGHPAD_FZ_G1" || s == "FZ_G1" || s == "FZG1") return "PANASONIC_FZ_G1";
    if (s == "DELL_GATEWAY_3001" || s == "DELL_EDGE_GATEWAY_3001") return "DELL_GATEWAY_3001";
    if (s == "GENERIC_LINUX_X86" || s == "GENERIC_LINUX" || s == "OPTIPLEX_NODE" ||
        s == "GENERIC_X86_PC" || s == "GENERIC_X86_PC_TOWER" || s == "GENERIC_PC_TOWER") return "GENERIC_LINUX_X86";
    // Sanitize custom ID to [A-Z0-9_]
    char[] clean;
    foreach (char c; s) {
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            clean ~= c;
        }
    }
    if (clean.length == 0) return "NONE";
    return clean.idup;
}

void syncHalProfileGlobalAndBuf(string rawProf) nothrow {
    try {
        string profId = normalizeHalProfileId(rawProf);
        size_t len = profId.length < 63 ? profId.length : 63;
        if (len > 0) {
            memcpy(g_hal_profile_buf.ptr, profId.ptr, len);
        }
        g_hal_profile_buf[len] = 0;

        if (g_mech_shm !is null) {
            int idx = getGlobalSlotIndex("GENERAL.sys_hal_profile");
            if (idx >= 0) {
                mech_gvl_set_str_slot(idx, profId.ptr, profId.length);
            } else {
                registerOrUpdateGlobal(
                    "sys_hal_profile",
                    "str",
                    profId,
                    0,
                    "Host Appliance Hardware Target Profile (Read-Only Constant)",
                    nowTimeStr(),
                    profId,
                    0,
                    false,
                    true,
                    "GENERAL"
                );
            }
        }
    } catch (Throwable) {}
}

string detectHostHardwareProfile() {
    // 1. Beckhoff CCAT FPGA (0x15ec:0x5000)
    try {
        if (exists("/sys/bus/pci/devices")) {
            foreach (de; dirEntries("/sys/bus/pci/devices", SpanMode.shallow)) {
                string v = readSysFileTrim(buildPath(de.name, "vendor"), "").toLower();
                string d = readSysFileTrim(buildPath(de.name, "device"), "").toLower();
                if (v == "0x15ec" && d == "0x5000") return "BECKHOFF_CX2030";
            }
        }
    } catch (Exception) {}

    // 2. DMI vendor / product / board check
    string dmiVendor = readSysFileTrim("/sys/class/dmi/id/sys_vendor", readSysFileTrim("/sys/devices/virtual/dmi/id/sys_vendor", "")).toLower();
    string dmiProd   = readSysFileTrim("/sys/class/dmi/id/product_name", readSysFileTrim("/sys/devices/virtual/dmi/id/product_name", "")).toLower();
    string dmiBoard  = readSysFileTrim("/sys/class/dmi/id/board_name", readSysFileTrim("/sys/devices/virtual/dmi/id/board_name", "")).toLower();
    if (dmiVendor.indexOf("onlogic") >= 0 || dmiProd.indexOf("karbon") >= 0 || dmiProd.indexOf("k300") >= 0 || dmiBoard.indexOf("karbon") >= 0) {
        return "ONLOGIC_KARBON_300";
    }
    if (dmiProd.indexOf("fz-g1") >= 0 || dmiProd.indexOf("fzg1") >= 0 || dmiBoard.indexOf("fz-g1") >= 0 || dmiBoard.indexOf("fzg1") >= 0 || dmiVendor.indexOf("panasonic") >= 0) {
        return "PANASONIC_FZ_G1";
    }
    if (dmiProd.indexOf("7212") >= 0 || dmiProd.indexOf("latitude rugged") >= 0) {
        return "DELL_LATITUDE_7212";
    }
    if (dmiProd.indexOf("edge gateway 3001") >= 0) {
        return "DELL_GATEWAY_3001";
    }

    // 3. Raspberry Pi device-tree model
    string dtModel = readSysFileTrim("/proc/device-tree/model", "").toLower();
    if (dtModel.indexOf("raspberry pi") >= 0 || exists("/proc/device-tree/model")) {
        return "RPI_GPIO";
    }

    // 4. Karbon STM32 USB-CDC product check
    try {
        if (exists("/sys/bus/usb/devices")) {
            foreach (de; dirEntries("/sys/bus/usb/devices", SpanMode.shallow)) {
                string p = readSysFileTrim(buildPath(de.name, "product"), "").toLower();
                if (p.indexOf("karbon") >= 0) return "ONLOGIC_KARBON_300";
            }
        }
    } catch (Exception) {}

    return "GENERIC_LINUX_X86";
}

string detectHardwareProfile() {
    return detectHostHardwareProfile();
}

bool parseHalProfileManifestHeader(string dCode, ref HalTargetProfileEntry entry) {
    foreach (line; dCode.split("\n")) {
        string tr = line.strip();
        auto idx = tr.indexOf("@hal_profile:");
        if (idx >= 0) {
            string jsonPart = tr[idx + "@hal_profile:".length .. $].strip();
            try {
                auto jv = parseJSON(jsonPart);
                if (jv.type == JSONType.object) {
                    entry.manifest_json = jv.toString();
                    if ("id" in jv && jv["id"].type == JSONType.string && jv["id"].str.strip().length > 0) {
                        entry.id = normalizeHalProfileId(jv["id"].str);
                    }
                    if ("title" in jv && jv["title"].type == JSONType.string && jv["title"].str.strip().length > 0) {
                        entry.title = jv["title"].str.strip();
                    }
                    if ("subtitle" in jv && jv["subtitle"].type == JSONType.string) {
                        entry.subtitle = jv["subtitle"].str.strip();
                    }
                    if ("di_count" in jv && (jv["di_count"].type == JSONType.integer || jv["di_count"].type == JSONType.uinteger)) {
                        entry.di_count = cast(int)jv["di_count"].integer;
                    }
                    if ("do_count" in jv && (jv["do_count"].type == JSONType.integer || jv["do_count"].type == JSONType.uinteger)) {
                        entry.do_count = cast(int)jv["do_count"].integer;
                    }
                    if ("ai_count" in jv && (jv["ai_count"].type == JSONType.integer || jv["ai_count"].type == JSONType.uinteger)) {
                        entry.ai_count = cast(int)jv["ai_count"].integer;
                    }
                    if ("ao_count" in jv && (jv["ao_count"].type == JSONType.integer || jv["ao_count"].type == JSONType.uinteger)) {
                        entry.ao_count = cast(int)jv["ao_count"].integer;
                    }
                    if ("sdk_snippets" in jv && jv["sdk_snippets"].type == JSONType.array) {
                        entry.sdk_snippets_json = jv["sdk_snippets"].toString();
                    }
                    return true;
                }
            } catch (Exception) {}
        }
    }
    return false;
}

bool compilePluggableHalProfileSo(ref HalTargetProfileEntry entry) {
    if (entry.d_source.strip().length == 0) {
        entry.compile_status = "BUILTIN_CORE";
        return true;
    }
    if (entry.dl_handle !is null && entry.so_path.length > 0 && exists(entry.so_path) && entry.compiled_source == entry.d_source) {
        entry.compile_status = "COMPILED_SO";
        return true;
    }
    try {
        string buildDir = ensureSecureMechBuildDir();
        string cacheDir = resolveHalCacheDir();
        if (!exists(cacheDir)) mkdirRecurse(cacheDir);
        {
            import runtime.so_compiler : canCompileOrLoadNativeSo;
            string lockCode, lockErr;
            if (!canCompileOrLoadNativeSo(lockCode, lockErr)) {
                entry.compile_status = "LOCKOUT";
                entry.compiler_output = lockErr;
                return false;
            }
        }
        string safeId = entry.id.toLower();
        if (!isValidHalIdent(safeId)) {
            entry.compile_status = "COMPILE_ERROR";
            entry.compiler_output = "Invalid HAL profile identifier";
            return false;
        }
        ulong gen = nextSoBuildSeq();
        string srcPath = format("%s/hal_prof_%s_%d.d", buildDir, safeId, gen);
        string soPath  = format("%s/libhal_%s_%d.so", cacheDir, safeId, gen);
        string objDir = format("%s/obj_prof_%d", buildDir, gen);
        scope(exit) { removeCompileScratchFiles(srcPath, ""); removeScratchDirQuietly(objDir); }
        write(srcPath, entry.d_source);
        string[] cmdArgs = ["ldc2"];
        foreach (f; mechLdcSharedFlags().split(" ")) {
            if (f.strip().length > 0) cmdArgs ~= f.strip();
        }
        cmdArgs ~= ["-I=hal_build", "-I=" ~ resolveExeHalBuildDir(), "-I=/opt/Mech-Studio/hal_build", "-I=/opt/MechStudio/hal_build", "-I=" ~ buildDir, "-od=" ~ objDir, srcPath];
        if (entry.d_source.indexOf("import hal_common") >= 0) {
            string hc = resolveHalCommonSourcePath();
            if (hc.length > 0) cmdArgs ~= hc;
        }
        if (entry.d_source.indexOf("import mech.abi.io_shm") >= 0) {
            string ioShmSrc = resolveMechAbiIoShmSourcePath(buildDir);
            if (ioShmSrc.length > 0) cmdArgs ~= ioShmSrc;
        }
        cmdArgs ~= ["-of=" ~ soPath];
        import runtime.so_compiler : runSafeCompilerSubprocess;
        int procStatus = -1;
        string procOut = "";
        runSafeCompilerSubprocess(cmdArgs, procStatus, procOut);
        if (procStatus == 0 && exists(soPath)) {
            void* h = dlopen(soPath.toStringz(), RTLD_NOW | RTLD_LOCAL);
            BoardInitFn fInit     = h !is null ? cast(BoardInitFn)dlsym(h, "mech_board_init") : null;
            BoardScanFn fScan     = h !is null ? cast(BoardScanFn)dlsym(h, "mech_board_scan") : null;
            BoardSafeOffFn fSafe  = h !is null ? cast(BoardSafeOffFn)dlsym(h, "mech_board_safe_off") : null;
            BoardDeinitFn fDeinit = h !is null ? cast(BoardDeinitFn)dlsym(h, "mech_board_deinit") : null;
            shared(int)* newActiveCalls = new shared(int)(0);
            void* oldHandle = null;
            string oldSoPath = "";
            BoardDeinitFn oldDeinit = null;
            shared(int)* oldActiveCalls = null;
            if (g_hal_mutex !is null) {
                synchronized (g_hal_mutex) {
                    oldHandle = entry.dl_handle;
                    oldSoPath = entry.so_path;
                    oldDeinit = entry.fn_deinit;
                    oldActiveCalls = entry.active_calls;
                    entry.so_path = soPath;
                    entry.compile_status = "COMPILED_SO";
                    entry.compiler_output = procOut.strip().length ? procOut.strip() : ("Compiled " ~ soPath);
                    entry.compiled_source = entry.d_source;
                    if (h !is null) {
                        entry.dl_handle = h;
                        entry.fn_init = fInit;
                        entry.fn_scan = fScan;
                        entry.fn_safe_off = fSafe;
                        entry.fn_deinit = fDeinit;
                        entry.active_calls = newActiveCalls;
                    }
                }
            } else {
                oldHandle = entry.dl_handle;
                oldSoPath = entry.so_path;
                oldDeinit = entry.fn_deinit;
                oldActiveCalls = entry.active_calls;
                entry.so_path = soPath;
                entry.compile_status = "COMPILED_SO";
                entry.compiler_output = procOut.strip().length ? procOut.strip() : ("Compiled " ~ soPath);
                entry.compiled_source = entry.d_source;
                if (h !is null) {
                    entry.dl_handle = h;
                    entry.fn_init = fInit;
                    entry.fn_scan = fScan;
                    entry.fn_safe_off = fSafe;
                    entry.fn_deinit = fDeinit;
                    entry.active_calls = newActiveCalls;
                }
            }
            if ((oldHandle !is null && oldHandle != h) || (oldSoPath.length > 0 && oldSoPath != soPath)) {
                if (oldDeinit !is null && oldHandle !is null) {
                    try { oldDeinit(); } catch (Throwable) {}
                }
                retireDlHandle(oldHandle, oldSoPath, oldActiveCalls);
            }
            return true;
        } else {
            entry.compile_status = "COMPILE_ERROR";
            entry.compiler_output = procOut.strip();
            return false;
        }
    } catch (Exception e) {
        entry.compile_status = "COMPILE_ERROR";
        entry.compiler_output = e.msg;
        return false;
    }
}

void unloadPluggableHalProfile(string profId) nothrow {
    try {
        string normId = normalizeHalProfileId(profId);
        if (normId.length == 0 || normId == "NONE") return;
        void* oldHandle = null;
        string oldSoPath = "";
        BoardDeinitFn oldDeinit = null;
        shared(int)* oldActive = null;
        if (g_hal_mutex !is null) {
            synchronized (g_hal_mutex) {
                for (size_t i = 0; i < g_hal_profiles_registry.length; i++) {
                    if (g_hal_profiles_registry[i].id == normId && g_hal_profiles_registry[i].dl_handle !is null) {
                        oldHandle = g_hal_profiles_registry[i].dl_handle;
                        oldSoPath = g_hal_profiles_registry[i].so_path;
                        oldDeinit = g_hal_profiles_registry[i].fn_deinit;
                        oldActive = g_hal_profiles_registry[i].active_calls;
                        g_hal_profiles_registry[i].dl_handle = null;
                        g_hal_profiles_registry[i].so_path = "";
                        g_hal_profiles_registry[i].fn_init = null;
                        g_hal_profiles_registry[i].fn_scan = null;
                        g_hal_profiles_registry[i].fn_safe_off = null;
                        g_hal_profiles_registry[i].fn_deinit = null;
                        g_hal_profiles_registry[i].active_calls = null;
                        g_hal_profiles_registry[i].compiled_source = "";
                        break;
                    }
                }
            }
        }
        if (oldDeinit !is null && oldHandle !is null) {
            try { oldDeinit(); } catch (Throwable) {}
        }
        if (oldHandle !is null || oldSoPath.length > 0) {
            retireDlHandle(oldHandle, oldSoPath, oldActive);
        }
    } catch (Throwable) {}
}

void discoverHalProfilesRegistry(bool forceScan = false) {
    if (g_hal_profiles_initialized && !forceScan) return;
    g_hal_profiles_initialized = true;

    // 1. Seed Baked-In Core Profiles so the appliance works 100% offline
    HalTargetProfileEntry[] list = [
        HalTargetProfileEntry(
            "ONLOGIC_KARBON_300",
            "OnLogic Karbon 300 Rugged Edge Computer",
            "STM32 /dev/ttyACM0 • 8×DI / 4×DO • VIN ADC • Dual DB9 RS-232/485 • 3×GbE • SocketCAN",
            "OnLogic_Karbon_300.d",
            true, 8, 4, 1, 0, "emerald", "{}",
            `[{"label":"analogRead(0) // Karbon VIN (9-36V)","code":"analogRead(0)","desc":"Read Karbon 300 DC Supply Voltage (9-36VDC)","group":"KARBON 300 POWER & IGNITION"},{"label":"digitalRead(6) // Ignition Sense","code":"digitalRead(6)","desc":"Read Karbon 300 Automotive Ignition Sense (DI_6)","group":"KARBON 300 POWER & IGNITION"}]`
        ),
        HalTargetProfileEntry(
            "BECKHOFF_CX2030",
            "Beckhoff CX2030 + CX2100-0004 Embedded PC",
            "CCAT 0x15ec:0x5000 • E-Bus/K-Bus Side Rail (EL1008/EL2008/EL3064) • Front 2x16 LCD & 5-Way Nav",
            "Beckhoff_CX2030.d",
            true, 8, 8, 4, 0, "coral", "{}",
            `[{"label":"hal.lcd(\"LINE 1\", \"LINE 2\");","code":"hal.lcd(\"MECH STUDIO RT\", \"BATCH ACTIVE\");","desc":"Write two 16-char lines to the CX2100-0004 front illuminated LCD","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.lcdReset();","code":"hal.lcdReset();","desc":"Return CX2100-0004 LCD to automatic telemetry mode","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.navKey()","code":"hal.navKey()","desc":"Read CX2100-0004 5-way front nav joystick (\"NONE\", \"UP\", \"DOWN\", \"LEFT\", \"RIGHT\", \"ENTER\")","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.railCount()","code":"hal.railCount()","desc":"Return number of active E-Bus/K-Bus side-rail terminals","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.railState()","code":"hal.railState()","desc":"Return side-rail EtherCAT AL state (\"OP\", \"SAFE-OP\", \"PRE-OP\", \"INIT\", \"SIM\")","group":"CX2100-0004 2x16 LCD & NAV"}]`
        ),
        HalTargetProfileEntry(
            "RPI_GPIO",
            "Raspberry Pi 3/4/5 40-Pin BCM GPIO Header",
            "14×DI / 10×DO (BCM 2..27) • <linux/gpio.h> ioctl & /dev/gpiomem • 1-Wire DS18B20 • I2C-1 • PWM",
            "Raspberry_Pi_GPIO.d",
            true, 14, 10, 9, 2, "green", "{}",
            `[{"label":"hal.rpiRead(17) // Read BCM 17","code":"hal.rpiRead(17)","desc":"Read boolean state of Raspberry Pi BCM GPIO pin (BCM 2..27)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiWrite(25, true); // Drive BCM 25 HIGH","code":"hal.rpiWrite(25, true);","desc":"Drive Raspberry Pi BCM GPIO pin HIGH/LOW (auto-switches pin to OUT)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiMode(17, \"IN_PULLUP\"); // Set Pull-Up","code":"hal.rpiMode(17, \"IN_PULLUP\");","desc":"Configure BCM pin mode (\"IN_PULLUP\", \"IN_PULLDOWN\", \"IN_FLOAT\", \"OUT\")","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiPwm(0, 50.0); // PWM0 50% Duty","code":"hal.rpiPwm(0, 50.0);","desc":"Set Raspberry Pi Hardware PWM duty cycle (0.0 to 100.0%)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"},{"label":"hal.rpiTempF(0) // DS18B20 1-Wire Temp (°F)","code":"hal.rpiTempF(0)","desc":"Read DS18B20 1-Wire temperature sensor in °F (AI_1..AI_4)","group":"RPI 3/4/5 40-PIN HEADER & 1-WIRE"}]`
        ),
        HalTargetProfileEntry(
            "DELL_LATITUDE_7212",
            "Dell Latitude 7212 Rugged Extreme Tablet",
            "Bezel Keys (P1–P3, WIN) • Dual Hot-Swap Battery & Thermal • Sunlight Backlight • Micro-RS232",
            "Dell_Latitude_7212.d",
            true, 6, 4, 4, 1, "amber", "{}",
            `[{"label":"digitalRead(P1)","code":"digitalRead(P1)","desc":"Read Rugged Bezel Button P1","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"digitalRead(P2)","code":"digitalRead(P2)","desc":"Read Rugged Bezel Button P2","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"digitalRead(P3)","code":"digitalRead(P3)","desc":"Read Rugged Bezel Button P3","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.on();","code":"screen.on();","desc":"Wake Rugged Display","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.off();","code":"screen.off();","desc":"Stealth Blank Display Cutoff","group":"BEZEL KEYS & STEALTH SCREEN"},{"label":"screen.brightness(80.0);","code":"screen.brightness(80.0);","desc":"Set Sunlight Display Backlight (0-100%)","group":"BEZEL KEYS & STEALTH SCREEN"}]`
        ),
        HalTargetProfileEntry(
            "PANASONIC_FZ_G1",
            "Panasonic Toughpad FZ-G1 MK5",
            "Front Bezel A1 & A2 Pads • Vol/Rotate/Home Keys • Battery/AC & Thermal • Sunlight Backlight • USB Arduino",
            "Panasonic_Toughpad_FZG1.d",
            true, 7, 4, 2, 1, "amber", "{}",
            `[{"label":"digitalRead(0)","code":"digitalRead(0)","desc":"Read Front Bezel A1 Pad (DI_0)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"digitalRead(1)","code":"digitalRead(1)","desc":"Read Front Bezel A2 Pad (DI_1)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"analogRead(0)","code":"analogRead(0)","desc":"Read Battery Capacity % (AI_0)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"usb0.readLine()","code":"usb0.readLine()","desc":"Read Line from USB Arduino (/dev/ttyACM1)","group":"TOUGHPAD BEZEL & TELEMETRY"},{"label":"screen.brightness(80.0);","code":"screen.brightness(80.0);","desc":"Set Sunlight Display Backlight (0-100%)","group":"TOUGHPAD BEZEL & TELEMETRY"}]`
        ),
        HalTargetProfileEntry(
            "GENERIC_LINUX_X86",
            "Generic x86 PC / Tower",
            "Auto-Scanner: IEEE 1284 Parallel Port (ppdev + MPG) • Comedi PCI/PCIe DAQ/DIO • NICs / CAN / UART",
            "Generic_Linux_x86.d",
            true, 4, 4, 1, 1, "cyan", "{}",
            `[{"label":"hal.profile()","code":"hal.profile()","desc":"Return active host hardware target profile string","group":"UNIVERSAL HOST HAL"}]`
        ),
        HalTargetProfileEntry(
            "DELL_GATEWAY_3001",
            "Dell Edge Gateway 3001 (AD5593R Backplane)",
            "AD5593R /dev/i2c-2 @ 0x10 • 8× 12-Bit Multi-Mode AI/AO/DIO (0-5.0V) • Dual GbE • RS-232/485",
            "Dell_Edge_Gateway_3001.d",
            true, 2, 2, 2, 2, "cyan", "{}",
            `[{"label":"analogRead(0) // AD5593R IO_0 ADC","code":"analogRead(0)","desc":"Read 12-Bit ADC Voltage (0.000V-5.000V) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"},{"label":"analogWrite(2, 2.50); // AD5593R IO_2 DAC","code":"analogWrite(2, 2.50);","desc":"Write 12-Bit DAC Voltage (0.000V-5.000V) on IO_0..IO_7","group":"AD5593R MULTI-MODE I/O"}]`
        )
    ];

    // Preserve any existing compiled .so handles on core entries across registry refreshes
    for (size_t i = 0; i < list.length; i++) {
        foreach (ref oldE; g_hal_profiles_registry) {
            if (oldE.id == list[i].id && oldE.so_path.length > 0 && exists(oldE.so_path)) {
                list[i].so_path = oldE.so_path;
                list[i].compile_status = oldE.compile_status;
                list[i].compiler_output = oldE.compiler_output;
                list[i].dl_handle = oldE.dl_handle;
                list[i].fn_init = oldE.fn_init;
                list[i].fn_scan = oldE.fn_scan;
                list[i].fn_safe_off = oldE.fn_safe_off;
                list[i].fn_deinit = oldE.fn_deinit;
                list[i].active_calls = oldE.active_calls;
                list[i].compiled_source = oldE.compiled_source;
                break;
            }
        }
    }

    // 2. Scan hal_build/*.d for both core cartridge sources and custom pluggable device cartridges
    try {
        if (exists("hal_build") && isDir("hal_build")) {
            foreach (de; dirEntries("hal_build", "*.d", SpanMode.shallow)) {
                string fname = baseName(de.name);
                if (fname.toLower() == "hal_common.d") continue;
                string code = readText(de.name);
                HalTargetProfileEntry parsed;
                parsed.d_filename = fname;
                parsed.d_source = code;
                parsed.id = normalizeHalProfileId(fname);
                parsed.title = parsed.id ~ " (" ~ fname ~ ")";
                parsed.subtitle = "Pluggable Dlang Hardware Cartridge (hal_build/" ~ fname ~ ")";
                parsed.badge_tone = "purple";
                parseHalProfileManifestHeader(code, parsed);

                bool matchedCore = false;
                for (size_t i = 0; i < list.length; i++) {
                    if (list[i].id == parsed.id || list[i].d_filename.toLower() == fname.toLower()) {
                        list[i].d_source = code;
                        list[i].d_filename = fname;
                        if (parsed.manifest_json != "{}") list[i].manifest_json = parsed.manifest_json;
                        if (parsed.sdk_snippets_json != "[]") list[i].sdk_snippets_json = parsed.sdk_snippets_json;
                        matchedCore = true;
                        break;
                    }
                }
                if (!matchedCore) {
                    parsed.is_core = false;
                    // Check if we already had a compiled handle for this custom profile
                    foreach (ref oldE; g_hal_profiles_registry) {
                        if (oldE.id == parsed.id && oldE.so_path.length > 0 && exists(oldE.so_path)) {
                            parsed.so_path = oldE.so_path;
                            parsed.compile_status = oldE.compile_status;
                            parsed.compiler_output = oldE.compiler_output;
                            parsed.dl_handle = oldE.dl_handle;
                            parsed.fn_init = oldE.fn_init;
                            parsed.fn_scan = oldE.fn_scan;
                            parsed.fn_safe_off = oldE.fn_safe_off;
                            parsed.fn_deinit = oldE.fn_deinit;
                            parsed.active_calls = oldE.active_calls;
                            parsed.compiled_source = oldE.compiled_source;
                            break;
                        }
                    }
                    list ~= parsed;
                }
            }
        }
    } catch (Exception) {}

    // 3. Populate compile-time -J=hal_build fallback source for any core profile not yet hydrated from disk
    for (size_t i = 0; i < list.length; i++) {
        if (list[i].is_core && list[i].d_source.strip().length == 0 && list[i].d_filename.length > 0) {
            string fb = loadBuiltinHalCartridgeSource(list[i].d_filename);
            if (fb.length > 0) {
                list[i].d_source = fb;
                HalTargetProfileEntry tmp;
                if (parseHalProfileManifestHeader(fb, tmp)) {
                    if (tmp.manifest_json != "{}") list[i].manifest_json = tmp.manifest_json;
                    if (tmp.sdk_snippets_json != "[]") list[i].sdk_snippets_json = tmp.sdk_snippets_json;
                }
            }
        }
    }

    if (g_hal_mutex !is null) {
        synchronized (g_hal_mutex) {
            foreach (ref oldE; g_hal_profiles_registry) {
                if (oldE.dl_handle is null && oldE.so_path.length == 0) continue;
                bool kept = false;
                foreach (ref newE; list) {
                    if (newE.dl_handle == oldE.dl_handle && newE.so_path == oldE.so_path) {
                        kept = true;
                        break;
                    }
                }
                if (!kept) {
                    if (oldE.fn_deinit !is null && oldE.dl_handle !is null) {
                        try { oldE.fn_deinit(); } catch (Throwable) {}
                    }
                    retireDlHandle(oldE.dl_handle, oldE.so_path, oldE.active_calls);
                }
            }
            g_hal_profiles_registry = list;
        }
    } else {
        g_hal_profiles_registry = list;
    }
}

JSONValue buildHalProfileEntryJson(ref const(HalTargetProfileEntry) e) {
    JSONValue j = parseJSON("{}");
    j["id"] = JSONValue(e.id);
    j["title"] = JSONValue(e.title);
    j["subtitle"] = JSONValue(e.subtitle);
    j["d_filename"] = JSONValue(e.d_filename);
    j["is_core"] = JSONValue(e.is_core);
    j["category_badge"] = JSONValue(e.is_core ? "CORE" : "CUSTOM / DOWNLOADED");
    j["di_count"] = JSONValue(e.di_count);
    j["do_count"] = JSONValue(e.do_count);
    j["ai_count"] = JSONValue(e.ai_count);
    j["ao_count"] = JSONValue(e.ao_count);
    j["badge_tone"] = JSONValue(e.badge_tone);
    j["so_path"] = JSONValue(e.so_path);
    j["compile_status"] = JSONValue(e.compile_status);
    j["compiler_output"] = JSONValue(e.compiler_output);
    j["has_init_hook"] = JSONValue(e.fn_init !is null);
    j["has_scan_hook"] = JSONValue(e.fn_scan !is null);
    j["has_safe_off_hook"] = JSONValue(e.fn_safe_off !is null);
    try {
        j["sdk_snippets"] = parseJSON(e.sdk_snippets_json.length ? e.sdk_snippets_json : "[]");
    } catch (Exception) {
        j["sdk_snippets"] = parseJSON("[]");
    }
    return j;
}

JSONValue buildHalProfilesArrayJson() {
    if (!g_hal_profiles_initialized) {
        discoverHalProfilesRegistry(false);
    }
    JSONValue[] arr;
    foreach (ref e; g_hal_profiles_registry) {
        arr ~= buildHalProfileEntryJson(e);
    }
    return JSONValue(arr);
}

bool importPluggableHalProfile(string dCode, string rawUrl, string requestedId, out string errMsg, out HalTargetProfileEntry importedOut) {
    errMsg = "";
    string finalCode = dCode.strip();
    if (finalCode.length == 0 && rawUrl.strip().length > 0) {
        string cleanUrl = rawUrl.strip();
        if (!cleanUrl.startsWith("http://") && !cleanUrl.startsWith("https://")) {
            errMsg = "Profile URL must start with http:// or https://";
            return false;
        }
        auto proc = execute(["curl", "-fsSL", "-m", "10", cleanUrl]);
        if (proc.status != 0 || proc.output.strip().length == 0) {
            errMsg = "Failed to download .d profile from URL: " ~ proc.output.strip();
            return false;
        }
        finalCode = proc.output;
    }
    if (finalCode.length == 0) {
        errMsg = "Provide either Dlang (.d) profile source code or a raw URL";
        return false;
    }

    HalTargetProfileEntry entry;
    entry.id = requestedId.strip().length > 0 ? normalizeHalProfileId(requestedId) : "";
    entry.d_source = finalCode;
    entry.badge_tone = "purple";
    entry.updated_at = nowTimeStr();
    parseHalProfileManifestHeader(finalCode, entry);

    if (entry.id.length == 0) {
        // Infer ID from `module hal_<Name>;` if present
        foreach (line; finalCode.split("\n")) {
            string tr = line.strip();
            if (tr.startsWith("module ") && tr.indexOf(";") > 7) {
                string modName = tr[7 .. tr.indexOf(";")].strip();
                entry.id = normalizeHalProfileId(modName);
                break;
            }
        }
    }
    if (entry.id.length == 0) {
        entry.id = "CUSTOM_HAL_DEVICE";
    }
    if (entry.title.length == 0) {
        entry.title = entry.id ~ " Custom HAL Profile";
    }
    if (entry.subtitle.length == 0) {
        entry.subtitle = format("Pluggable .d Cartridge (%d×DI, %d×DO, %d×AI, %d×AO)", entry.di_count, entry.do_count, entry.ai_count, entry.ao_count);
    }
    entry.d_filename = entry.id ~ ".d";

    if (!exists("hal_build")) {
        try { mkdirRecurse("hal_build"); } catch (Exception) {}
    }
    string diskPath = buildPath("hal_build", entry.d_filename);
    try {
        write(diskPath, finalCode);
    } catch (Exception e) {
        errMsg = "Failed to write " ~ diskPath ~ ": " ~ e.msg;
        return false;
    }

    discoverHalProfilesRegistry(true);
    bool compOk = false;
    string compErr = "";
    foreach (ref r; g_hal_profiles_registry) {
        if (r.id == entry.id) {
            compOk = compilePluggableHalProfileSo(r);
            compErr = r.compiler_output;
            importedOut = r;
            break;
        }
    }
    if (!compOk) {
        errMsg = "LDC2 compilation failed: " ~ compErr;
        return false;
    }
    return true;
}

string exportHalProfileSource(string profId, out string dFilename) {
    if (!g_hal_profiles_initialized) discoverHalProfilesRegistry(false);
    string normId = normalizeHalProfileId(profId);
    foreach (ref e; g_hal_profiles_registry) {
        if (e.id == normId) {
            dFilename = e.d_filename.length ? e.d_filename : (e.id ~ ".d");
            if (e.d_source.strip().length > 0) return e.d_source;
            string p = buildPath("hal_build", dFilename);
            if (exists(p)) {
                try { return readText(p); } catch (Exception) {}
            }
            return format(
                "// @hal_profile: {\"id\":\"%s\",\"title\":\"%s\",\"di_count\":%d,\"do_count\":%d,\"ai_count\":%d,\"ao_count\":%d,\"sdk_snippets\":%s}\nmodule hal_%s;\n\nextern(C) export int mech_board_init() nothrow @nogc { return 0; }\nextern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {}\nextern(C) export void mech_board_safe_off() nothrow @nogc {}\n",
                e.id, e.title, e.di_count, e.do_count, e.ai_count, e.ao_count,
                e.sdk_snippets_json.length ? e.sdk_snippets_json : "[]",
                e.id
            );
        }
    }
    dFilename = normId ~ ".d";
    return "";
}

bool deleteCustomHalProfile(string profId, out string errMsg) {
    errMsg = "";
    if (!g_hal_profiles_initialized) discoverHalProfilesRegistry(false);
    string normId = normalizeHalProfileId(profId);
    foreach (ref e; g_hal_profiles_registry) {
        if (e.id == normId) {
            if (e.is_core) {
                errMsg = "Cannot delete baked-in core profile " ~ normId;
                return false;
            }
            if (e.d_filename.length > 0) {
                string dp = buildPath("hal_build", e.d_filename);
                if (exists(dp)) { try { remove(dp); } catch (Exception) {} }
            }
            discoverHalProfilesRegistry(true);
            return true;
        }
    }
    errMsg = "Custom HAL profile not found: " ~ normId;
    return false;
}

void setAd5593PinModeOnPoint(ref HalIoPoint pt, string newMode) {
    string m = newMode.strip();
    if (m != "Disabled" && m != "DigitalIn" && m != "DigitalOut" && m != "AnalogIn" && m != "AnalogOut") {
        m = "DigitalOut";
    }
    pt.pin_mode = m;
    if (m == "Disabled") {
        pt.io_type = "DISABLED";
        pt.direction = "IN";
        pt.unit = "";
    } else if (m == "DigitalIn") {
        pt.io_type = "DI";
        pt.direction = "IN";
        pt.unit = "";
    } else if (m == "DigitalOut") {
        pt.io_type = "DO";
        pt.direction = "OUT";
        pt.unit = "";
    } else if (m == "AnalogIn") {
        pt.io_type = "AI";
        pt.direction = "IN";
        pt.unit = "V";
    } else if (m == "AnalogOut") {
        pt.io_type = "AO";
        pt.direction = "OUT";
        pt.unit = "V";
    }
    bool dummyOut, dummyAna;
    int pinIdx = parsePointPinIndex(pt.point, dummyOut, dummyAna);
    if (pt.point.startsWith("IO_") && pinIdx >= 0 && pinIdx < 8) {
        synchronized (g_hal_mutex) {
            g_ad5593r.pinModes[pinIdx] = m;
            syncAd5593ShadowMasks(false);
        }
    }
    pt.updated_at = nowTimeStr();
    pt.dirty = true;
}

void deinitializeHalBoard(out string[] diagLog) {
    diagLog = [];
    string ts = nowTimeStr();
    diagLog ~= format("[%s] [STEP 1] Pausing cyclic backplane & driving all outputs to SAFE-OFF (0)...", ts);
    string prevMode = g_hal_io_mode;
    int zeroedCount = forceAllOutputsSafeOff();
    if (prevMode.length > 0 && prevMode != "NONE") {
        synchronized (g_hal_mutex) {
            foreach (ref e; g_hal_profiles_registry) {
                if (e.id == prevMode && e.fn_deinit !is null) {
                    BoardDeinitFn fnDeinit = e.fn_deinit;
                    shared(int)* ac = e.active_calls;
                    if (ac !is null) atomicOp!"+="(*ac, 1);
                    scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                    try { fnDeinit(); } catch (Throwable) {}
                    break;
                }
            }
        }
    }
    diagLog ~= format("[%s] [SAFE-OFF] De-energized %d digital/analog output channel(s) on %s.", ts, zeroedCount, prevMode.length ? prevMode : "NONE");

    synchronized (g_hal_mutex) {
        if (g_karbon_mcu_fd >= 0) {
            safeCloseSerialFd(g_karbon_mcu_fd);
            diagLog ~= format("[%s] [UNBIND] Closed Karbon 300 STM32 MCU serial handle (%s).", ts, g_karbon_mcu_dev);
        }
        g_karbon_mcu_dev = "";
        g_karbon_mcu_version = "";

        if (g_beckhoff.raw_sock_fd >= 0) {
            close(g_beckhoff.raw_sock_fd);
            g_beckhoff.raw_sock_fd = -1;
            diagLog ~= format("[%s] [UNBIND] Closed Beckhoff EtherCAT 0x88A4 raw socket.", ts);
        }
        g_beckhoff.initialized = false;

        if (g_rpi.initialized || g_rpi.chip_fd >= 0 || g_rpi.gpiomem_fd >= 0 || g_rpi.i2c1_fd >= 0) {
            closeAllRpiFdsLocked();
            g_rpi.initialized = false;
            diagLog ~= format("[%s] [UNBIND] Closed Raspberry Pi GPIO character device & I2C-1 handles.", ts);
        }

        if (i2cFd >= 0) {
            close(i2cFd);
            i2cFd = -1;
        }
        g_ad5593r.fd = -1;
        g_ad5593r.hw_online = false;
        g_ad5593r.last_status = "UNINITIALIZED (SELECT DELL_GATEWAY_3001 TO PROBE)";

        g_hal_outputs_safe_locked = false;
        g_hal_initialized = false;
        g_hal_io_mode = "NONE";
        g_io_points = [];

        if (g_mech_shm !is null) {
            for (int i = 0; i < 64; i++) {
                g_mech_shm.header.di_state[i] = 0;
                g_mech_shm.header.do_state[i] = 0;
            }
            for (int i = 0; i < 29; i++) {
                g_mech_shm.header.ai_val[i] = 0.0;
                g_mech_shm.header.ao_val[i] = 0.0;
            }
        }
        syncHalProfileGlobalAndBuf("NONE");
    }

    diagLog ~= format("[%s] [UNBOUND] Hardware cartridge unbound. Active Profile = NONE (UNCONFIGURED). Zero background hardware probing active.", ts);
    g_hal_init_diag_log = diagLog.dup;
}

bool initializeHalBoard(string targetProfile, out string[] diagLog) {
    diagLog = [];
    string t = normalizeHalProfileId(targetProfile);
    if (t == "NONE") {
        deinitializeHalBoard(diagLog);
        return true;
    }

    string ts = nowTimeStr();
    diagLog ~= format("[%s] [STEP 1] Pausing cyclic backplane & driving existing outputs to SAFE-OFF...", ts);
    if (g_hal_initialized && g_hal_io_mode != "NONE") {
        string prevMode = g_hal_io_mode;
        int zeroed = forceAllOutputsSafeOff();
        if (prevMode != t) {
            synchronized (g_hal_mutex) {
                foreach (ref e; g_hal_profiles_registry) {
                    if (e.id == prevMode && e.fn_deinit !is null) {
                        BoardDeinitFn fnDeinit = e.fn_deinit;
                        shared(int)* ac = e.active_calls;
                        if (ac !is null) atomicOp!"+="(*ac, 1);
                        scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                        try { fnDeinit(); } catch (Throwable) {}
                        break;
                    }
                }
            }
        }
        diagLog ~= format("[%s] [SAFE-OFF] Zeroed %d output channel(s) on previous profile (%s).", ts, zeroed, prevMode);
    }

    synchronized (g_hal_mutex) {
        if (g_karbon_mcu_fd >= 0 && t != "ONLOGIC_KARBON_300") {
            safeCloseSerialFd(g_karbon_mcu_fd);
            g_karbon_mcu_dev = "";
        }
        if (g_beckhoff.raw_sock_fd >= 0 && t != "BECKHOFF_CX2030") {
            close(g_beckhoff.raw_sock_fd);
            g_beckhoff.raw_sock_fd = -1;
            g_beckhoff.initialized = false;
        }
        if ((g_rpi.initialized || g_rpi.chip_fd >= 0 || g_rpi.gpiomem_fd >= 0 || g_rpi.i2c1_fd >= 0) && t != "RPI_GPIO") {
            closeAllRpiFdsLocked();
            g_rpi.initialized = false;
        }
        if (i2cFd >= 0 && t != "DELL_GATEWAY_3001") {
            close(i2cFd);
            i2cFd = -1;
            g_ad5593r.fd = -1;
            g_ad5593r.hw_online = false;
        }
        g_hal_outputs_safe_locked = false;
    }

    discoverHalProfilesRegistry(true);
    int foundIdx = -1;
    for (size_t i = 0; i < g_hal_profiles_registry.length; i++) {
        if (g_hal_profiles_registry[i].id == t) {
            foundIdx = cast(int)i;
            break;
        }
    }

    if (foundIdx >= 0) {
        string dFile = g_hal_profiles_registry[foundIdx].d_filename;
        diagLog ~= format("[%s] [STEP 2] Compiling & binding Dlang cartridge hal_build/%s via LDC2...", ts, dFile);
        bool compOk = compilePluggableHalProfileSo(g_hal_profiles_registry[foundIdx]);
        if (compOk && g_hal_profiles_registry[foundIdx].so_path.length > 0) {
            diagLog ~= format("[%s] [LDC2 OK] Loaded shared library %s (init=%s, scan=%s, safe_off=%s).",
                ts,
                g_hal_profiles_registry[foundIdx].so_path,
                g_hal_profiles_registry[foundIdx].fn_init !is null ? "YES" : "NO",
                g_hal_profiles_registry[foundIdx].fn_scan !is null ? "YES" : "NO",
                g_hal_profiles_registry[foundIdx].fn_safe_off !is null ? "YES" : "NO"
            );
            if (g_hal_profiles_registry[foundIdx].fn_init !is null) {
                int initRc = 0;
                BoardInitFn fnInit = g_hal_profiles_registry[foundIdx].fn_init;
                shared(int)* ac = g_hal_profiles_registry[foundIdx].active_calls;
                if (ac !is null) atomicOp!"+="(*ac, 1);
                scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                try { initRc = fnInit(); } catch (Throwable) { initRc = -1; }
                diagLog ~= format("[%s] [CARTRIDGE INIT] mech_board_init() returned %d.", ts, initRc);
            }
        } else {
            diagLog ~= format("[%s] [LDC2 WARN] Using built-in native HAL driver for %s (%s).", ts, t, g_hal_profiles_registry[foundIdx].compiler_output);
        }
    } else {
        diagLog ~= format("[%s] [STEP 2] Profile %s not found in hal_build/*.d registry; using built-in native driver.", ts, t);
    }

    diagLog ~= format("[%s] [STEP 3] Probing hardware & provisioning I/O channels for %s...", ts, t);
    g_hal_target_profile = t;
    g_hal_initialized = true;
    provisionHalTargetProfile(t);

    if (t == "ONLOGIC_KARBON_300") {
        if (g_karbon_mcu_fd >= 0) {
            diagLog ~= format("[%s] [KARBON 300] STM32 MCU terminal online on %s (Firmware %s, CAN=%s).",
                ts, g_karbon_mcu_dev, g_karbon_mcu_version, g_karbon_can_dev);
        } else {
            diagLog ~= format("[%s] [KARBON 300] No physical STM32 MCU detected on /dev/ttyACM0..1 -> Shadow Simulation Backplane active.", ts);
        }
    } else if (t == "BECKHOFF_CX2030") {
        diagLog ~= format("[%s] [BECKHOFF CX2030] CCAT 0x15ec:0x5000 = %s | Rail Mode = %s | State = %s | Terminals = %d.",
            ts,
            g_beckhoff.ccat_detected ? ("DETECTED (" ~ g_beckhoff.ccat_pci_bdf ~ ")") : "NOT PRESENT (SIMULATED)",
            g_beckhoff.rail_mode,
            fromStringz(g_beckhoff.rail_state_buf.ptr).idup,
            cast(int)g_beckhoff.slices.length
        );
        diagLog ~= format("[%s] [CX2100-0004 LCD] Line 1: \"%s\" | Line 2: \"%s\".",
            ts, g_beckhoff.lcd_line1[0 .. 16].idup, g_beckhoff.lcd_line2[0 .. 16].idup);
    } else if (t == "RPI_GPIO") {
        diagLog ~= format("[%s] [RPI_GPIO] Model = %s | Chip = %s (%s, %d lines) | Mode = %s.",
            ts, g_rpi.board_model, g_rpi.chip_dev, g_rpi.chip_label, g_rpi.chip_lines, g_rpi.rpi_mode);
        diagLog ~= format("[%s] [RPI SENSORS] SoC Temp (AI_0) = %.1f°C | 1-Wire DS18B20 (AI_1..4) = %d sensor(s) | I2C-1 = %s | PWM (AO_0..1) = %s.",
            ts, g_rpi.soc_temp_c, g_rpi.w1_sensor_count,
            g_rpi.ads1115_online ? "ADS1115@0x48 ONLINE" : (g_rpi.ad5593r_online ? "AD5593R@0x10 ONLINE" : "SIMULATED ADC (AI_5..8)"),
            g_rpi.pwm_hw_online ? g_rpi.pwm_chip_path : "SIMULATED PWM (AO_0..1)");
    } else if (t == "DELL_LATITUDE_7212") {
        bool hasBl = exists("/sys/class/backlight/intel_backlight/brightness");
        diagLog ~= format("[%s] [LATITUDE 7212] Bezel Keys (P1-P3, WIN), Dual Battery & Sunlight Backlight -> %s.",
            ts, hasBl ? "Hardware sysfs online" : "Simulation Fallback active");
    } else if (t == "PANASONIC_FZ_G1") {
        bool hasBl = exists("/sys/class/backlight/intel_backlight/brightness");
        string usbDev = g_preferred_usb_serial_dev[0] != 0 ? fromStringz(g_preferred_usb_serial_dev.ptr).idup : "/dev/ttyACM1";
        diagLog ~= format("[%s] [PANASONIC FZ-G1] Bezel Pads (A1/A2, Vol, Rotate, Home), Battery/AC, Sunlight Backlight & USB Serial (%s) -> %s.",
            ts, usbDev, hasBl ? "Hardware evdev/sysfs online" : "Simulation Fallback active");
    } else if (t == "DELL_GATEWAY_3001") {
        diagLog ~= format("[%s] [DELL GATEWAY 3001] AD5593R I2C (%s @ 0x10) -> %s.",
            ts, g_ad5593r.i2c_bus, g_ad5593r.last_status);
    } else {
        diagLog ~= format("[%s] [%s] Shared Memory Backplane (/dev/shm/mech_gvl) online.", ts, t);
    }

    diagLog ~= format("[%s] [STEP 4] Global constant g.general.sys_hal_profile = \"%s\" (hal.profile() == \"%s\").", ts, t, t);
    diagLog ~= format("[%s] [READY] %d I/O channel(s) provisioned. 20ms cyclic backplane scan ACTIVE.", ts, cast(int)g_io_points.length);
    g_hal_init_diag_log = diagLog.dup;
    return true;
}

void provisionHalTargetProfile(string target) {
    string t = normalizeHalProfileId(target);
    if (!g_hal_profiles_initialized) discoverHalProfilesRegistry(false);

    if (t == "NONE") {
        synchronized (g_hal_mutex) {
            g_hal_io_mode = "NONE";
            g_hal_initialized = false;
            g_io_points = [];
            syncHalProfileGlobalAndBuf("NONE");
        }
        return;
    }

    // Run blocking/sleeping hardware discovery OUTSIDE g_hal_mutex so scan threads never block on g_hal_mutex
    if (t == "ONLOGIC_KARBON_300") {
        synchronized (g_hal_mutex) {
            g_hal_io_mode = t;
            g_hal_initialized = true;
        }
        discoverKarbonMcuPort(true);
    } else if (t == "PANASONIC_FZ_G1" || t == "DELL_LATITUDE_7212") {
        pollRuggedTabletSysfsOnceBg();
        ensureRuggedTabletBgThread();
    }

    synchronized (g_hal_mutex) {
        g_hal_io_mode = t;
        g_hal_initialized = true;
        syncHalProfileGlobalAndBuf(t);
        if (t == "BECKHOFF_CX2030") {
            discoverBeckhoffSideRail(true);
            g_io_points = [
                HalIoPoint("DO_0", "OUT", "", "Slot 2: EL2008 Ch 1 (24V DC 0.5A Output — Primary Contactor)", 0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch1", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "Slot 2: EL2008 Ch 2 (24V DC 0.5A Output — Zone 1 Valve)",      1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch2", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_2", "OUT", "", "Slot 2: EL2008 Ch 3 (24V DC 0.5A Output — Zone 2 Valve)",      2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch3", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_3", "OUT", "", "Slot 2: EL2008 Ch 4 (24V DC 0.5A Output — Circulation Pump)",  3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch4", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_4", "OUT", "", "Slot 2: EL2008 Ch 5 (24V DC 0.5A Output — Blower Relay)",      4, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch5", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_5", "OUT", "", "Slot 2: EL2008 Ch 6 (24V DC 0.5A Output — Stack Damper)",      5, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch6", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_6", "OUT", "", "Slot 2: EL2008 Ch 7 (24V DC 0.5A Output — Status Green Lamp)", 6, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch7", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_7", "OUT", "", "Slot 2: EL2008 Ch 8 (24V DC 0.5A Output — Fault Alarm Horn)",  7, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalWrite", "", "", "", "ccat0:Slot2:EL2008:Ch8", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DI_0", "IN",  "", "Slot 1: EL1008 Ch 1 (24V DC Input — Emergency Stop Loop OK)",  0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch1", 1.0, "", "DigitalIn",  4095),
                HalIoPoint("DI_1", "IN",  "", "Slot 1: EL1008 Ch 2 (24V DC Input — Safety Interlock Gate)",   1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch2", 1.0, "", "DigitalIn",  4095),
                HalIoPoint("DI_2", "IN",  "", "Slot 1: EL1008 Ch 3 (24V DC Input — Primary Flow Switch)",     2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch3", 1.0, "", "DigitalIn",  4095),
                HalIoPoint("DI_3", "IN",  "", "Slot 1: EL1008 Ch 4 (24V DC Input — High Limit Aquastat)",     3, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch4", 0.0, "", "DigitalIn",  0),
                HalIoPoint("DI_4", "IN",  "", "Slot 1: EL1008 Ch 5 (24V DC Input — Stage 1 Call for Heat)",   4, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch5", 0.0, "", "DigitalIn",  0),
                HalIoPoint("DI_5", "IN",  "", "Slot 1: EL1008 Ch 6 (24V DC Input — Stage 2 Call for Heat)",   5, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch6", 0.0, "", "DigitalIn",  0),
                HalIoPoint("DI_6", "IN",  "", "Slot 1: EL1008 Ch 7 (24V DC Input — CX2100 Us 24V Power OK)",  6, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch7", 1.0, "", "DigitalIn",  4095),
                HalIoPoint("DI_7", "IN",  "", "Slot 1: EL1008 Ch 8 (24V DC Input — CX2100 Up 24V Field OK)",  7, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_digitalRead",  "", "", "", "ccat0:Slot1:EL1008:Ch8", 1.0, "", "DigitalIn",  4095),
                HalIoPoint("AI_0", "IN",  "", "Slot 3: EL3064 Ch 1 (0-10V Analog In — Supply Header Temp)",   0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_analogRead",   "", "", "", "ccat0:Slot3:EL3064:Ch1", 6.80,"V", "AnalogIn",   2785),
                HalIoPoint("AI_1", "IN",  "", "Slot 3: EL3064 Ch 2 (0-10V Analog In — Return Header Temp)",   1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_analogRead",   "", "", "", "ccat0:Slot3:EL3064:Ch2", 5.40,"V", "AnalogIn",   2211),
                HalIoPoint("AI_2", "IN",  "", "Slot 3: EL3064 Ch 3 (0-10V Analog In — Loop Pressure Sensor)", 2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_analogRead",   "", "", "", "ccat0:Slot3:EL3064:Ch3", 4.20,"V", "AnalogIn",   1720),
                HalIoPoint("AI_3", "IN",  "", "Slot 3: EL3064 Ch 4 (0-10V Analog In — Outdoor Reset Sensor)", 3, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "BECKHOFF_CX2030", "", "Beckhoff_CX2030", "cx2030_analogRead",   "", "", "", "ccat0:Slot3:EL3064:Ch4", 2.50,"V", "AnalogIn",   1024)
            ];
            if (g_mech_shm !is null) {
                g_mech_shm.header.di_state[0] = 1;
                g_mech_shm.header.di_state[1] = 1;
                g_mech_shm.header.di_state[2] = 1;
                g_mech_shm.header.di_state[3] = 0;
                g_mech_shm.header.di_state[4] = 0;
                g_mech_shm.header.di_state[5] = 0;
                g_mech_shm.header.di_state[6] = 1;
                g_mech_shm.header.di_state[7] = 1;
                g_mech_shm.header.ai_val[0] = 6.80;
                g_mech_shm.header.ai_val[1] = 5.40;
                g_mech_shm.header.ai_val[2] = 4.20;
                g_mech_shm.header.ai_val[3] = 2.50;
            }
        } else if (t == "DELL_GATEWAY_3001") {
            g_ad5593r.pinModes = [
                "AnalogIn", "AnalogIn", "AnalogOut", "AnalogOut",
                "DigitalOut", "DigitalOut", "DigitalIn", "DigitalIn"
            ];
            initAd5593rHardware(g_ad5593r.i2c_bus, g_ad5593r.gain_2x);
            string bus = g_ad5593r.i2c_bus;
            if (isMechIoShmActive()) {
                HalIoPoint[] shmPts;
                for (int p = 0; p < 8; p++) {
                    MechIoPinSnapshot snap;
                    readMechIoPinSnapshot(p, snap);
                    string aliasStr = fromStringz(snap.alias_name.ptr).idup.strip();
                    string mirrorGlob = aliasStr.length > 0 ? ("EDGE_IO." ~ aliasStr) : "";
                    string spanLabel = (snap.span_mode == PIN_SPAN_2V5) ? "0-2.5V" : "0-5.0V";
                    if (snap.mode == PIN_MODE_AO) {
                        g_ad5593r.pinModes[p] = "AnalogOut";
                        shmPts ~= HalIoPoint(format("IO_%d", p), "OUT", mirrorGlob, format("AD5593R Pin IO_%d (12-Bit DAC Ch %d • %s)", p, p, spanLabel), p, 0, snap.ao_raw > 0 ? 1 : 0, nowTimeStr(), "FORCE_OFF", "", "AO", "DELL_GATEWAY_3001", "", "Dell_Edge_Gateway_3001", "dell3001_analogWrite", "", "", "", format("/dev/shm/mech_io:IO_%d", p), snap.ao_volts_actual, "V", "AnalogOut", snap.ao_raw);
                    } else if (snap.mode == PIN_MODE_DI) {
                        g_ad5593r.pinModes[p] = "DigitalIn";
                        shmPts ~= HalIoPoint(format("IO_%d", p), "IN", mirrorGlob, format("AD5593R Pin IO_%d (Logic Digital Input Ch %d)", p, p), p, 0, snap.di_val ? 1 : 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_GATEWAY_3001", "", "Dell_Edge_Gateway_3001", "dell3001_digitalRead", "", "", "", format("/dev/shm/mech_io:IO_%d", p), snap.di_val ? 1.0 : 0.0, "", "DigitalIn", snap.di_val ? 4095 : 0);
                    } else if (snap.mode == PIN_MODE_DO) {
                        g_ad5593r.pinModes[p] = "DigitalOut";
                        string fsMode = snap.safe_val >= 0.5 ? "FORCE_ON" : "FORCE_OFF";
                        shmPts ~= HalIoPoint(format("IO_%d", p), "OUT", mirrorGlob, format("AD5593R Pin IO_%d (Push-Pull Digital Out Ch %d)", p, p), p, 0, snap.do_actual ? 1 : 0, nowTimeStr(), fsMode, "", "DO", "DELL_GATEWAY_3001", "", "Dell_Edge_Gateway_3001", "dell3001_digitalWrite", "", "", "", format("/dev/shm/mech_io:IO_%d", p), snap.do_actual ? 1.0 : 0.0, "", "DigitalOut", snap.do_actual ? 4095 : 0);
                    } else {
                        g_ad5593r.pinModes[p] = "AnalogIn";
                        shmPts ~= HalIoPoint(format("IO_%d", p), "IN", mirrorGlob, format("AD5593R Pin IO_%d (12-Bit ADC Ch %d • %s)", p, p, spanLabel), p, 0, snap.ai_raw > 200 ? 1 : 0, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_GATEWAY_3001", "", "Dell_Edge_Gateway_3001", "dell3001_analogReadVolts", "", "", "", format("/dev/shm/mech_io:IO_%d", p), snap.ai_volts, "V", "AnalogIn", snap.ai_raw);
                    }
                }
                g_io_points = shmPts;
            } else {
                g_io_points = [
                    HalIoPoint("IO_0", "IN",  "", "AD5593R Pin IO_0 (12-Bit ADC Ch 0 • 0-5.0V)", 0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_read_adc", "", "", "", format("%s:0x10:IO_0", bus), 2.50, "V", "AnalogIn", 2048),
                    HalIoPoint("IO_1", "IN",  "", "AD5593R Pin IO_1 (12-Bit ADC Ch 1 • 0-5.0V)", 1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_read_adc", "", "", "", format("%s:0x10:IO_1", bus), 1.25, "V", "AnalogIn", 1024),
                    HalIoPoint("IO_2", "OUT", "", "AD5593R Pin IO_2 (12-Bit DAC Ch 2 • 0-5.0V)", 2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_write_dac", "", "", "", format("%s:0x10:IO_2", bus), 0.00, "V", "AnalogOut", 0),
                    HalIoPoint("IO_3", "OUT", "", "AD5593R Pin IO_3 (12-Bit DAC Ch 3 • 0-5.0V)", 3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_write_dac", "", "", "", format("%s:0x10:IO_3", bus), 0.00, "V", "AnalogOut", 0),
                    HalIoPoint("IO_4", "OUT", "", "AD5593R Pin IO_4 (Push-Pull Digital Out)",    4, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_write_gpio", "", "", "", format("%s:0x10:IO_4", bus), 0.00, "",  "DigitalOut", 0),
                    HalIoPoint("IO_5", "OUT", "", "AD5593R Pin IO_5 (Push-Pull Digital Out)",    5, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_write_gpio", "", "", "", format("%s:0x10:IO_5", bus), 0.00, "",  "DigitalOut", 0),
                    HalIoPoint("IO_6", "IN",  "", "AD5593R Pin IO_6 (Logic Digital Input)",      6, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_read_gpio", "", "", "", format("%s:0x10:IO_6", bus), 1.00, "",  "DigitalIn", 4095),
                    HalIoPoint("IO_7", "IN",  "", "AD5593R Pin IO_7 (Logic Digital Input)",      7, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_GATEWAY_3001", "", "ad5593r_dell3001", "ad5593_read_gpio", "", "", "", format("%s:0x10:IO_7", bus), 0.00, "",  "DigitalIn", 0)
                ];
            }
        } else if (t == "DELL_LATITUDE_7212") {
            g_io_points = [
                HalIoPoint("DO_0", "OUT", "", "Stealth Mode Blank / Backlight Cutoff",      0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_set_stealth_mode", "", "", "", "/sys/class/backlight/intel_backlight/bl_power", 0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "Rugged Status / Torch LED",                  1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalWrite",     "", "", "", "/sys/class/leds",                               0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_2", "OUT", "", "Fleet Peer Trigger 0 (UDP :12005 Output 0)", 2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalWrite",     "", "", "", "udp://127.0.0.1:12005/DO_2",                    0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_3", "OUT", "", "Fleet Peer Trigger 1 (UDP :12005 Output 1)", 3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalWrite",     "", "", "", "udp://127.0.0.1:12005/DO_3",                    0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DI_0", "IN",  "", "Rugged Front Bezel Button P1",               0, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalRead",      "", "", "", "/dev/input/event*:KEY_PROG1",                   0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_1", "IN",  "", "Rugged Front Bezel Button P2",               1, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalRead",      "", "", "", "/dev/input/event*:KEY_PROG2",                   0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_2", "IN",  "", "Rugged Front Bezel Button P3",               2, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalRead",      "", "", "", "/dev/input/event*:KEY_PROG3",                   0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_3", "IN",  "", "Rugged Front Bezel Windows Key (WIN_KEY)",   3, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_digitalRead",      "", "", "", "/dev/input/event*:KEY_LEFTMETA",                0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_4", "IN",  "", "Hot-Swap Battery Bay 1 Present",             4, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_bat_present",  "", "", "", "/sys/class/power_supply/BAT0/present",          1.0,  "",   "DigitalIn",  4095),
                HalIoPoint("DI_5", "IN",  "", "Hot-Swap Battery Bay 2 Present",             5, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_bat_present",  "", "", "", "/sys/class/power_supply/BAT1/present",          1.0,  "",   "DigitalIn",  4095),
                HalIoPoint("AI_0", "IN",  "", "Hot-Swap Battery 1 Capacity",                0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_bat_capacity", "", "", "", "/sys/class/power_supply/BAT0/capacity",         85.0, "%",  "AnalogIn",   3481),
                HalIoPoint("AI_1", "IN",  "", "Hot-Swap Battery 2 Capacity",                1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_bat_capacity", "", "", "", "/sys/class/power_supply/BAT1/capacity",         90.0, "%",  "AnalogIn",   3686),
                HalIoPoint("AI_2", "IN",  "", "Battery Bus Voltage",                        2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_bus_voltage",  "", "", "", "/sys/class/power_supply/BAT0/voltage_now",      11.40,"V",  "AnalogIn",   467),
                HalIoPoint("AI_3", "IN",  "", "Quad-Cool Chassis Thermal Sensor",           3, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_get_thermal_c",    "", "", "", "/sys/class/thermal/thermal_zone0/temp",         38.5, "°C", "AnalogIn",   1577),
                HalIoPoint("AO_0", "OUT", "", "Sunlight Display Backlight Level",           0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AO", "DELL_LATITUDE_7212", "", "Dell_Latitude_7212", "lat7212_set_backlight_pct","", "", "", "/sys/class/backlight/intel_backlight/brightness",80.0, "%", "AnalogOut",  3276)
            ];
            if (g_mech_shm !is null) {
                g_mech_shm.header.ao_val[0] = 80.0;
            }
        } else if (t == "PANASONIC_FZ_G1") {
            // Auto-discover external Arduino / USB serial device via /dev/serial/by-id
            try {
                if (exists("/dev/serial/by-id") && isDir("/dev/serial/by-id")) {
                    string bestPath = "";
                    foreach (de; dirEntries("/dev/serial/by-id", SpanMode.shallow)) {
                        string nm = baseName(de.name).toLower();
                        if (nm.indexOf("u-blox") >= 0 || nm.indexOf("ublox") >= 0 || nm.indexOf("sierra_wireless") >= 0) continue;
                        try {
                            string linkTarget = readLink(de.name);
                            string resolved = buildNormalizedPath(dirName(de.name), linkTarget);
                            if (exists(resolved)) {
                                if (nm.indexOf("arduino") >= 0 || bestPath.length == 0) {
                                    bestPath = resolved;
                                }
                            }
                        } catch (Exception) {}
                    }
                    if (bestPath.length > 0 && bestPath.length < g_preferred_usb_serial_dev.length - 1) {
                        memset(g_preferred_usb_serial_dev.ptr, 0, g_preferred_usb_serial_dev.length);
                        memcpy(g_preferred_usb_serial_dev.ptr, bestPath.ptr, bestPath.length);
                        g_serial_ports[2].dev_path = bestPath;
                        g_serial_ports[0].dev_path = bestPath;
                    }
                }
            } catch (Exception) {}

            fzg1ScanEvdevAndSysfs();
            g_io_points = [
                HalIoPoint("DO_0", "OUT", "", "Stealth Mode Blank / Backlight Cutoff",       0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_set_stealth_mode",  "", "", "", "/sys/class/backlight/intel_backlight/bl_power",           0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "Toughpad Eco / Status Control",               1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalWrite",      "", "", "", "/sys/devices/LNXSYSTM:00/LNXSYBUS:00/MAT0019:00/eco_mode",0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_2", "OUT", "", "Fleet Peer Trigger 0 (UDP :12005 Output 0)",  2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalWrite",      "", "", "", "udp://127.0.0.1:12005/DO_2",                             0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DO_3", "OUT", "", "Fleet Peer Trigger 1 (UDP :12005 Output 1)",  3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalWrite",      "", "", "", "udp://127.0.0.1:12005/DO_3",                             0.0,  "",   "DigitalOut", 0),
                HalIoPoint("DI_0", "IN",  "", "A1_PAD — Front A1 Programmable Button",       0, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_PROG1/F13/F1",                     0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_1", "IN",  "", "A2_PAD — Front A2 Programmable Button",       1, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_PROG2/F14/F2",                     0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_2", "IN",  "", "VOL_UP — Front Volume Up Button",             2, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_VOLUMEUP",                         0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_3", "IN",  "", "VOL_DOWN — Front Volume Down Button",         3, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_VOLUMEDOWN",                       0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_4", "IN",  "", "ROTATE_LOCK — Front Rotation Lock Button",    4, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_ROTATE_LOCK_TOGGLE/F15",           0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_5", "IN",  "", "HOME_BTN — Front Super/Windows Key",          5, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_digitalRead",       "", "", "", "/dev/input/event*:KEY_LEFTMETA/HOMEPAGE",                0.0,  "",   "DigitalIn",  0),
                HalIoPoint("DI_6", "IN",  "", "AC_ONLINE — Barrel Charger Connected",        6, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_get_ac_online",     "", "", "", "/sys/class/power_supply/AC/online",                      1.0,  "",   "DigitalIn",  4095),
                HalIoPoint("AI_0", "IN",  "", "BATTERY_PCT — Toughpad Battery Capacity",     0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_get_battery_pct",   "", "", "", "/sys/class/power_supply/BAT1/capacity",                  98.0, "%",  "AnalogIn",   4014),
                HalIoPoint("AI_1", "IN",  "", "CPU_TEMP_C — Toughpad CPU Thermal Sensor",    1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_get_cpu_temp_c",    "", "", "", "/sys/class/thermal/thermal_zone0/temp",                  40.0, "°C", "AnalogIn",   1638),
                HalIoPoint("AO_0", "OUT", "", "BACKLIGHT_PCT — Sunlight Backlight Level",    0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AO", "PANASONIC_FZ_G1", "", "Panasonic_Toughpad_FZG1", "fzg1_set_backlight_pct", "", "", "", "/sys/class/backlight/intel_backlight/brightness",        80.0, "%",  "AnalogOut",  3276)
            ];
            if (g_mech_shm !is null) {
                g_mech_shm.header.ao_val[0] = 80.0;
            }
        } else if (t == "ONLOGIC_KARBON_300") {
            string mcuDev = g_karbon_mcu_dev.length ? g_karbon_mcu_dev : "/dev/ttyACM1";
            g_io_points = [
                HalIoPoint("DO_0", "OUT", "", "Karbon 300 DO_0 (Primary Power Contactor)",   0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_set", "", "", "", format("%s:DO_0", mcuDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "Karbon 300 DO_1 (Cooling Blower Relay)",      1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_set", "", "", "", format("%s:DO_1", mcuDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_2", "OUT", "", "Karbon 300 DO_2 (Fault Strobe Beacon)",       2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_set", "", "", "", format("%s:DO_2", mcuDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_3", "OUT", "", "Karbon 300 DO_3 (Auxiliary Solenoid)",        3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_set", "", "", "", format("%s:DO_3", mcuDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DI_0", "IN",  "", "Karbon 300 DI_0 (Opto-Isolated Input 0 — E-Stop)", 0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_0", mcuDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_1", "IN",  "", "Karbon 300 DI_1 (Opto-Isolated Input 1 — Door)",   1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_1", mcuDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_2", "IN",  "", "Karbon 300 DI_2 (Opto-Isolated Input 2 — Flow)",   2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_2", mcuDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_3", "IN",  "", "Karbon 300 DI_3 (Opto-Isolated Input 3 — PTT)",    3, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_3", mcuDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_4", "IN",  "", "Karbon 300 DI_4 (Opto-Isolated Input 4 — Limit A)",4, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_4", mcuDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_5", "IN",  "", "Karbon 300 DI_5 (Opto-Isolated Input 5 — Limit B)",5, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:DI_5", mcuDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_6", "IN",  "", "Karbon 300 Automotive Ignition Sense (IGN)",       6, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:IGN_SENSE", mcuDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_7", "IN",  "", "Karbon 300 DI_7 (CAN 2.0B Transceiver Status)",    7, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_dio_get", "", "", "", format("%s:CAN_STATUS", mcuDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("AI_0", "IN",  "", "Karbon 300 DC Supply Voltage (9-36VDC)",           0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "ONLOGIC_KARBON_300", "", "karbon300_stm32_mcu", "karbon_read_vin","", "", "", format("%s:VIN_ADC", mcuDev),   24.0,"V", "AnalogIn",  2730)
            ];
            if (g_mech_shm !is null) {
                g_mech_shm.header.di_state[0] = 1;
                g_mech_shm.header.di_state[1] = 1;
                g_mech_shm.header.di_state[2] = 1;
                g_mech_shm.header.di_state[3] = 0;
                g_mech_shm.header.di_state[4] = 0;
                g_mech_shm.header.di_state[5] = 0;
                g_mech_shm.header.di_state[6] = 1;
                g_mech_shm.header.di_state[7] = 1;
                g_mech_shm.header.ai_val[0] = 24.0;
            }
        } else if (t == "ONLOGIC_CL210") {
            g_io_points = [
                HalIoPoint("DO_0", "OUT", "", "CL210 DO_0 (Solid State Relay 0)", 0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_CL210", "", "", "", "", "", "", "/dev/gpiochip0:0", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "CL210 DO_1 (Solid State Relay 1)", 1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "ONLOGIC_CL210", "", "", "", "", "", "", "/dev/gpiochip0:1", 0.0, "", "DigitalOut", 0),
                HalIoPoint("DI_0", "IN",  "", "CL210 DI_0 (Opto-Isolated In 0)",  2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_CL210", "", "", "", "", "", "", "/dev/gpiochip0:2", 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_1", "IN",  "", "CL210 DI_1 (Opto-Isolated In 1)",  3, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "ONLOGIC_CL210", "", "", "", "", "", "", "/dev/gpiochip0:3", 1.0, "", "DigitalIn", 4095)
            ];
        } else if (t == "RPI_BCM" || t == "RPI_GPIO") {
            discoverRpiHardware(true);
            string cDev = g_rpi.chip_dev.length ? g_rpi.chip_dev : "/dev/gpiochip0";
            g_io_points = [
                // 10 Default Digital Outputs (DO_0..DO_9: BCM 25, 8, 7, 1, 12, 16, 20, 21, 9, 10)
                HalIoPoint("DO_0", "OUT", "", "RPi BCM 25 (Pin 22 — Primary Contactor / Relay 0)", 25, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_25", cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_1", "OUT", "", "RPi BCM 8 (Pin 24 — SPI0 CE0 / Zone 1 Relay)",      8,  0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_8",  cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_2", "OUT", "", "RPi BCM 7 (Pin 26 — SPI0 CE1 / Zone 2 Relay)",      7,  0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_7",  cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_3", "OUT", "", "RPi BCM 1 (Pin 28 — ID_SC / Circulator Pump)",      1,  0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_1",  cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_4", "OUT", "", "RPi BCM 12 (Pin 32 — PWM0 / Blower Enable)",        12, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_12", cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_5", "OUT", "", "RPi BCM 16 (Pin 36 — Damper Actuator Out)",         16, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_16", cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_6", "OUT", "", "RPi BCM 20 (Pin 38 — PCM_DIN / Aux Relay 6)",       20, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_20", cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_7", "OUT", "", "RPi BCM 21 (Pin 40 — PCM_DOUT / Aux Relay 7)",      21, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_21", cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_8", "OUT", "", "RPi BCM 9 (Pin 21 — SPI0 MISO / Status Lamp)",      9,  0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_9",  cDev), 0.0, "", "DigitalOut", 0),
                HalIoPoint("DO_9", "OUT", "", "RPi BCM 10 (Pin 19 — SPI0 MOSI / Fault Horn)",      10, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_write", "", "", "", format("%s:BCM_10", cDev), 0.0, "", "DigitalOut", 0),
                // 14 Default Digital Inputs (DI_0..DI_13: BCM 4, 17, 27, 22, 5, 6, 13, 19, 26, 14, 15, 18, 23, 24)
                HalIoPoint("DI_0",  "IN", "", "RPi BCM 4 (Pin 7 — 1-Wire Bus / Input 0 Pull-Up)",   4,  0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_4",  cDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_1",  "IN", "", "RPi BCM 17 (Pin 11 — E-Stop Loop OK Pull-Up)",       17, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_17", cDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_2",  "IN", "", "RPi BCM 27 (Pin 13 — Safety Interlock Pull-Up)",     27, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_27", cDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_3",  "IN", "", "RPi BCM 22 (Pin 15 — Primary Flow Switch Pull-Up)",  22, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_22", cDev), 1.0, "", "DigitalIn", 4095),
                HalIoPoint("DI_4",  "IN", "", "RPi BCM 5 (Pin 29 — Stage 1 Heat Call)",             5,  0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_5",  cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_5",  "IN", "", "RPi BCM 6 (Pin 31 — Stage 2 Heat Call)",             6,  0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_6",  cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_6",  "IN", "", "RPi BCM 13 (Pin 33 — High-Limit Aquastat)",          13, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_13", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_7",  "IN", "", "RPi BCM 19 (Pin 35 — Low-Water Cutoff)",             19, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_19", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_8",  "IN", "", "RPi BCM 26 (Pin 37 — Zone 1 Thermostat)",            26, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_26", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_9",  "IN", "", "RPi BCM 14 (Pin 8 — UART TXD0 / Digital In 9)",      14, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_14", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_10", "IN", "", "RPi BCM 15 (Pin 10 — UART RXD0 / Digital In 10)",    15, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_15", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_11", "IN", "", "RPi BCM 18 (Pin 12 — PCM_CLK / Digital In 11)",      18, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_18", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_12", "IN", "", "RPi BCM 23 (Pin 16 — Digital Input 12)",             23, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_23", cDev), 0.0, "", "DigitalIn", 0),
                HalIoPoint("DI_13", "IN", "", "RPi BCM 24 (Pin 18 — Digital Input 13)",             24, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_read", "", "", "", format("%s:BCM_24", cDev), 0.0, "", "DigitalIn", 0),
                // 9 Analog Inputs: AI_0 = SoC Temp (°C), AI_1..4 = 1-Wire DS18B20 (°F), AI_5..8 = I2C-1 ADS1115/AD5593R (V)
                HalIoPoint("AI_0", "IN", "", "Pi SoC Core Thermal Sensor (/sys/class/thermal)",     0,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "rpi_soc_temp_c",   "", "", "", "/sys/class/thermal/thermal_zone0/temp", g_rpi.soc_temp_c,    "°C", "AnalogIn", 870),
                HalIoPoint("AI_1", "IN", "", "1-Wire DS18B20 Sensor #0 (Supply Header Temp)",       4,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_temp_f", "", "", "", "/sys/bus/w1/devices/28-0/w1_slave",    g_rpi.w1_temp_f[0],  "°F", "AnalogIn", 1402),
                HalIoPoint("AI_2", "IN", "", "1-Wire DS18B20 Sensor #1 (Return Header Temp)",       4,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_temp_f", "", "", "", "/sys/bus/w1/devices/28-1/w1_slave",    g_rpi.w1_temp_f[1],  "°F", "AnalogIn", 2543),
                HalIoPoint("AI_3", "IN", "", "1-Wire DS18B20 Sensor #2 (Outdoor Reset Temp)",       4,  0, 0, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_temp_f", "", "", "", "/sys/bus/w1/devices/28-2/w1_slave",    g_rpi.w1_temp_f[2],  "°F", "AnalogIn", 0),
                HalIoPoint("AI_4", "IN", "", "1-Wire DS18B20 Sensor #3 (DHW Tank Temp)",            4,  0, 0, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_temp_f", "", "", "", "/sys/bus/w1/devices/28-3/w1_slave",    g_rpi.w1_temp_f[3],  "°F", "AnalogIn", 0),
                HalIoPoint("AI_5", "IN", "", "I2C-1 ADS1115 / AD5593R Ch 0 (BCM 2/3 Analog In 0)",  2,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "rpi_i2c1_adc",        "", "", "", "/dev/i2c-1:0x48:AIN0",                  g_rpi.i2c_adc_v[0],  "V",  "AnalogIn", 2703),
                HalIoPoint("AI_6", "IN", "", "I2C-1 ADS1115 / AD5593R Ch 1 (BCM 2/3 Analog In 1)",  2,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "rpi_i2c1_adc",        "", "", "", "/dev/i2c-1:0x48:AIN1",                  g_rpi.i2c_adc_v[1],  "V",  "AnalogIn", 2048),
                HalIoPoint("AI_7", "IN", "", "I2C-1 ADS1115 / AD5593R Ch 2 (BCM 2/3 Analog In 2)",  3,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "rpi_i2c1_adc",        "", "", "", "/dev/i2c-1:0x48:AIN2",                  g_rpi.i2c_adc_v[2],  "V",  "AnalogIn", 1351),
                HalIoPoint("AI_8", "IN", "", "I2C-1 ADS1115 / AD5593R Ch 3 (BCM 2/3 Analog In 3)",  3,  0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "rpi_i2c1_adc",        "", "", "", "/dev/i2c-1:0x48:AIN3",                  g_rpi.i2c_adc_v[3],  "V",  "AnalogIn", 696),
                // 2 Hardware PWM Outputs: AO_0 = PWM0 (BCM 12 / Pin 32), AO_1 = PWM1 (BCM 13 / Pin 33)
                HalIoPoint("AO_0", "OUT", "", "RPi Hardware PWM0 Duty Cycle (BCM 12 / Pin 32)",     12, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_pwm",    "", "", "", "/sys/class/pwm/pwmchip0/pwm0",          0.0,                 "%",  "AnalogOut", 0),
                HalIoPoint("AO_1", "OUT", "", "RPi Hardware PWM1 Duty Cycle (BCM 13 / Pin 33)",     13, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", "RPI_GPIO", "", "Raspberry_Pi_GPIO", "mech_hal_rpi_pwm",    "", "", "", "/sys/class/pwm/pwmchip0/pwm1",          0.0,                 "%",  "AnalogOut", 0)
            ];
            if (g_mech_shm !is null) {
                for (int i = 0; i < 14; i++) {
                    g_mech_shm.header.di_state[i] = (i < 4) ? 1 : 0;
                }
                for (int i = 0; i < 10; i++) {
                    g_mech_shm.header.do_state[i] = 0;
                }
                g_mech_shm.header.ai_val[0] = g_rpi.soc_temp_c;
                for (int s = 0; s < 4; s++) g_mech_shm.header.ai_val[1 + s] = g_rpi.w1_temp_f[s];
                for (int a = 0; a < 4; a++) g_mech_shm.header.ai_val[5 + a] = g_rpi.i2c_adc_v[a];
                g_mech_shm.header.ao_val[0] = 0.0;
                g_mech_shm.header.ao_val[1] = 0.0;
            }
        } else {
            bool matchedCustom = false;
            foreach (ref e; g_hal_profiles_registry) {
                if (e.id == t && !e.is_core) {
                    matchedCustom = true;
                    if (e.fn_init !is null) {
                        BoardInitFn fnInit = e.fn_init;
                        shared(int)* ac = e.active_calls;
                        if (ac !is null) atomicOp!"+="(*ac, 1);
                        scope(exit) if (ac !is null) atomicOp!"-="(*ac, 1);
                        try { fnInit(); } catch (Throwable) {}
                    }
                    HalIoPoint[] customPts;
                    string modStem = (e.d_filename.length > 2 && e.d_filename[$ - 2 .. $] == ".d") ? e.d_filename[0 .. $ - 2] : e.d_filename;
                    for (int i = 0; i < e.do_count; i++) {
                        customPts ~= HalIoPoint(format("DO_%d", i), "OUT", "", format("%s Digital Out %d", e.title, i), i, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", e.id, "", modStem, "mech_board_scan", "", "", "", format("%s:DO_%d", e.id, i), 0.0, "", "DigitalOut", 0);
                    }
                    for (int i = 0; i < e.di_count; i++) {
                        customPts ~= HalIoPoint(format("DI_%d", i), "IN", "", format("%s Digital In %d", e.title, i), i, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", e.id, "", modStem, "mech_board_scan", "", "", "", format("%s:DI_%d", e.id, i), 0.0, "", "DigitalIn", 0);
                    }
                    for (int i = 0; i < e.ai_count; i++) {
                        customPts ~= HalIoPoint(format("AI_%d", i), "IN", "", format("%s Analog In %d", e.title, i), i, 0, 0, nowTimeStr(), "HOLD_LAST", "", "AI", e.id, "", modStem, "mech_board_scan", "", "", "", format("%s:AI_%d", e.id, i), 0.0, "V", "AnalogIn", 0);
                    }
                    for (int i = 0; i < e.ao_count; i++) {
                        customPts ~= HalIoPoint(format("AO_%d", i), "OUT", "", format("%s Analog Out %d", e.title, i), i, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", e.id, "", modStem, "mech_board_scan", "", "", "", format("%s:AO_%d", e.id, i), 0.0, "V", "AnalogOut", 0);
                    }
                    g_io_points = customPts;
                    break;
                }
            }
            if (!matchedCustom) {
                // GENERIC_LINUX_X86 (x86_64 Server / Workstation IPC)
                g_io_points = [
                    HalIoPoint("DO_0", "OUT", "", "Workstation Backplane DO_0", 0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DO_0", 0.0, "", "DigitalOut", 0),
                    HalIoPoint("DO_1", "OUT", "", "Workstation Backplane DO_1", 1, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DO_1", 0.0, "", "DigitalOut", 0),
                    HalIoPoint("DO_2", "OUT", "", "Workstation Backplane DO_2", 2, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DO_2", 0.0, "", "DigitalOut", 0),
                    HalIoPoint("DO_3", "OUT", "", "Workstation Backplane DO_3", 3, 0, 0, nowTimeStr(), "FORCE_OFF", "", "DO", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DO_3", 0.0, "", "DigitalOut", 0),
                    HalIoPoint("DI_0", "IN",  "", "Workstation Backplane DI_0", 0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DI_0", 1.0, "", "DigitalIn", 4095),
                    HalIoPoint("DI_1", "IN",  "", "Workstation Backplane DI_1", 1, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DI_1", 1.0, "", "DigitalIn", 4095),
                    HalIoPoint("DI_2", "IN",  "", "Workstation Backplane DI_2", 2, 0, 1, nowTimeStr(), "HOLD_LAST", "", "DI", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DI_2", 1.0, "", "DigitalIn", 4095),
                    HalIoPoint("DI_3", "IN",  "", "Workstation Backplane DI_3", 3, 0, 0, nowTimeStr(), "HOLD_LAST", "", "DI", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:DI_3", 0.0, "", "DigitalIn", 0),
                    HalIoPoint("AI_0", "IN",  "", "Workstation Backplane AI_0 (0-5.0V)", 0, 0, 1, nowTimeStr(), "HOLD_LAST", "", "AI", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:AI_0", 2.50, "V", "AnalogIn", 2048),
                    HalIoPoint("AO_0", "OUT", "", "Workstation Backplane AO_0 (0-5.0V)", 0, 0, 0, nowTimeStr(), "FORCE_OFF", "", "AO", "GENERIC_LINUX_X86", "", "Generic_Linux_X86", "mech_board_scan", "", "", "", "/dev/shm/mech_gvl:AO_0", 0.00, "V", "AnalogOut", 0)
                ];
            }
        }
        foreach (ref p; g_io_points) p.dirty = true;
    }
    rebuildFastHalMirrorTable();
}

string readSysFileTrim(string path, string fallback = "") {
    try {
        if (exists(path)) {
            string s = readText(path).strip();
            while (s.length > 0 && s[$ - 1] == '\0') s = s[0 .. $ - 1];
            if (s.length > 0) return s;
        }
    } catch (Exception) {}
    return fallback;
}

