module hal.hal_serial_modbus;

import etc.c.sqlite3;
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
import hal.hal_can_i2c;
import hal.sdk_data_ml;

// =========================================================================
// KARBON 300 STM32 MCU NATIVE POSIX SERIAL DRIVER (Firmware v2.1.5.3+)
// Auto-discovers /dev/ttyACM0 vs /dev/ttyACM1 via raw 7-byte "version" probe
// =========================================================================

__gshared int g_karbon_mcu_fd = -1;
__gshared string g_karbon_mcu_dev = "";
__gshared string g_karbon_mcu_version = "";
__gshared string g_karbon_can_dev = "/dev/ttyACM0";
__gshared ubyte g_karbon_last_do_mask = 0xFF; // 0xFF forces initial write on startup
__gshared ulong g_karbon_last_probe_ns = 0;
__gshared shared(bool) g_karbon_probe_running = false;
__gshared ulong g_karbon_last_do_tx_ns = 0;
__gshared ulong g_karbon_last_di_poll_ns = 0;
__gshared char[512] g_karbon_rx_accum = 0;
__gshared size_t g_karbon_rx_accum_len = 0;

export extern(C) int mech_get_karbon_mcu_fd() nothrow @nogc {
    return atomicLoad(*cast(shared int*)&g_karbon_mcu_fd);
}

void parseKarbonMcuToken(const(char)[] tok) nothrow @nogc {
    if (g_mech_shm is null || tok.length == 0) return;
    // Strip leading/trailing whitespace, '<', '>', '#', '\r', '\n'
    size_t s = 0;
    size_t e = tok.length;
    while (s < e && (tok[s] == ' ' || tok[s] == '\t' || tok[s] == '\r' || tok[s] == '\n' || tok[s] == '<' || tok[s] == '>' || tok[s] == '#')) s++;
    while (e > s && (tok[e - 1] == ' ' || tok[e - 1] == '\t' || tok[e - 1] == '\r' || tok[e - 1] == '\n' || tok[e - 1] == '<' || tok[e - 1] == '>' || tok[e - 1] == '#')) e--;
    auto clean = tok[s .. e];
    if (clean.length == 8) {
        bool allBin = true;
        for (size_t i = 0; i < 8; i++) {
            if (clean[i] != '0' && clean[i] != '1') {
                allBin = false;
                break;
            }
        }
        if (allBin) {
            // 8-character binary string from dio-state: I3 I2 I1 I0 O3 O2 O1 O0
            g_mech_shm.header.di_state[3] = (clean[0] == '1') ? 1 : 0;
            g_mech_shm.header.di_state[2] = (clean[1] == '1') ? 1 : 0;
            g_mech_shm.header.di_state[1] = (clean[2] == '1') ? 1 : 0;
            g_mech_shm.header.di_state[0] = (clean[3] == '1') ? 1 : 0;
        }
    }
}

void safeCloseSerialFd(ref int fd) nothrow @nogc {
    if (fd < 0) return;
    termios tio;
    memset(&tio, 0, tio.sizeof);
    if (tcgetattr(fd, &tio) == 0) {
        tio.c_iflag &= ~(IXON | IXOFF | LINUX_IXANY);
        tio.c_cflag |= CLOCAL;
        tio.c_cflag &= ~(HUPCL | 0x80000000U); // Clear HUPCL (preserve Arduino DTR) & CRTSCTS
        tio.c_cc[VMIN] = 0;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }
    tcflush(fd, LINUX_TCIOFLUSH);
    close(fd);
    fd = -1;
}

void drainAndParseKarbonMcuRx() nothrow @nogc {
    if (g_karbon_mcu_fd < 0) return;
    char[256] rxBuf;
    for (int iter = 0; iter < 8; iter++) {
        ssize_t n = core.sys.posix.unistd.read(g_karbon_mcu_fd, rxBuf.ptr, rxBuf.length);
        if (n > 0) {
            for (ssize_t i = 0; i < n; i++) {
                char c = rxBuf[i];
                if (c == '\r' || c == '\n' || c == ' ' || c == '<' || c == '>') {
                    if (g_karbon_rx_accum_len > 0) {
                        parseKarbonMcuToken(g_karbon_rx_accum[0 .. g_karbon_rx_accum_len]);
                        g_karbon_rx_accum_len = 0;
                    }
                } else {
                    if (g_karbon_rx_accum_len < g_karbon_rx_accum.length - 1) {
                        g_karbon_rx_accum[g_karbon_rx_accum_len++] = c;
                    } else {
                        g_karbon_rx_accum_len = 0;
                    }
                }
            }
            // Also check if accumulator currently holds an exact 8-bit binary string without trailing newline
            if (g_karbon_rx_accum_len == 8) {
                bool is8 = true;
                for (size_t k = 0; k < 8; k++) {
                    if (g_karbon_rx_accum[k] != '0' && g_karbon_rx_accum[k] != '1') {
                        is8 = false;
                        break;
                    }
                }
                if (is8) {
                    parseKarbonMcuToken(g_karbon_rx_accum[0 .. 8]);
                    g_karbon_rx_accum_len = 0;
                }
            }
        } else {
            if (n < 0) {
                int err = errno;
                if (err != EAGAIN && err != EWOULDBLOCK && err != EINTR) {
                    safeCloseSerialFd(g_karbon_mcu_fd);
                    g_karbon_rx_accum_len = 0;
                }
            } else if (serialFdHungUp(g_karbon_mcu_fd)) {
                // MCU USB link hung up: release so discoverKarbonMcuPort() can re-probe
                safeCloseSerialFd(g_karbon_mcu_fd);
                g_karbon_rx_accum_len = 0;
            }
            break;
        }
    }
}

int discoverKarbonMcuPort(bool forceImmediate = false) nothrow {
    version (ARM) { return -1; }
    version (AArch64) { return -1; }
    if (core.sys.posix.unistd.access("/proc/device-tree/model\0".ptr, F_OK) == 0) {
        return -1; // Never probe Raspberry Pi / ARM device-tree serial ports as Karbon 300 MCU
    }
    if (g_hal_io_mode != "KARBON_300" && g_hal_io_mode != "ONLOGIC_KARBON_300") {
        return -1;
    }
    import hal.hal_mech_mini : isMechMiniUsbPaused, isMechMiniUsbPathClaimedC;
    if (isMechMiniUsbPaused()) return -1;
    int curFd = atomicLoad(*cast(shared int*)&g_karbon_mcu_fd);
    if (curFd >= 0) return curFd;
    ulong nowNs = monotonicNs();
    if (!forceImmediate && g_karbon_last_probe_ns > 0 && nowNs > g_karbon_last_probe_ns &&
        (nowNs - g_karbon_last_probe_ns) < 3_000_000_000UL) {
        return -1;
    }
    g_karbon_last_probe_ns = nowNs;

    static immutable string[4] candidates = [
        "/dev/ttyACM0",
        "/dev/ttyACM1",
        "/dev/ttyACM2",
        "/dev/ttyACM3"
    ];

    // Probe outside g_hal_mutex so 150ms STM32 reply wait NEVER stalls cyclic tasks or HTTP handlers.
    foreach (devPath; candidates) {
        char[32] cPath = 0;
        memcpy(cPath.ptr, devPath.ptr, devPath.length);
        cPath[devPath.length] = 0;
        if (core.sys.posix.unistd.access(cPath.ptr, F_OK) != 0) continue;
        if (isNonKarbonExternalUsbAcm(cPath.ptr)) continue;
        {
            import hal.hal_port_sniffer : isPortSnifferHoldingSerialC;
            if (isPortSnifferHoldingSerialC(cPath.ptr)) continue;
        }
        if (isMechMiniUsbPathClaimedC(cPath.ptr)) continue;
        bool heldByGeneric = false;
        for (int si = 0; si < 4; si++) {
            g_serial_ports[si].busy_mutex.lock();
            scope(exit) g_serial_ports[si].busy_mutex.unlock();
            if (g_serial_ports[si].fd < 0) continue;
            size_t ol = strlen(g_serial_ports[si].open_path.ptr);
            if (ol > 0 && cStrEqualsPath(cPath.ptr, g_serial_ports[si].open_path[0 .. ol])) {
                heldByGeneric = true;
                break;
            }
        }
        if (heldByGeneric) continue;

        int fd = open(cPath.ptr, O_RDWR | O_NOCTTY | O_NONBLOCK | LINUX_O_CLOEXEC);
        if (fd < 0) continue;
        setFdCloexec(fd);

        termios tio;
        memset(&tio, 0, tio.sizeof);
        if (tcgetattr(fd, &tio) == 0) {
            tio.c_iflag = IXON | IXOFF;
            tio.c_oflag = 0;
            tio.c_lflag = 0;
            tio.c_cflag = (CS8 | CREAD | CLOCAL | LINUX_B115200) & ~HUPCL;
            cfsetispeed(&tio, LINUX_B115200);
            cfsetospeed(&tio, LINUX_B115200);
            tcsetattr(fd, TCSANOW, &tio);
        }
        int mcs = 0;
        if (ioctl(fd, 0x5415 /* TIOCMGET */, &mcs) == 0) {
            if ((mcs & (0x002 | 0x004)) != (0x002 | 0x004)) {
                mcs |= 0x002 /* TIOCM_DTR */ | 0x004 /* TIOCM_RTS */;
                ioctl(fd, 0x5418 /* TIOCMSET */, &mcs);
            }
        }
        tcflush(fd, LINUX_TCIOFLUSH);

        // Drain any stale bytes before probing
        char[256] drainBuf;
        while (core.sys.posix.unistd.read(fd, drainBuf.ptr, drainBuf.length) > 0) {}

        // Write raw 7-byte ASCII string "version" (NO trailing \r or \n)
        enum string verCmd = "version";
        core.sys.posix.unistd.write(fd, verCmd.ptr, 7);

        // Wait 150 ms for STM32 MCU reply (runs outside g_hal_mutex on init/background thread only)
        try { Thread.sleep(150.msecs); } catch (Throwable) {}

        char[256] rxBuf = 0;
        size_t totalRead = 0;
        while (totalRead < 255) {
            ssize_t n = core.sys.posix.unistd.read(fd, rxBuf.ptr + totalRead, 255 - totalRead);
            if (n <= 0) break;
            totalRead += cast(size_t)n;
        }

        bool hasLt = false;
        bool hasGt = false;
        for (size_t i = 0; i < totalRead; i++) {
            if (rxBuf[i] == '<') hasLt = true;
            if (rxBuf[i] == '>') hasGt = true;
        }

        if (hasLt && hasGt) {
            string parsedVer = "<v2.1.5.3>";
            try {
                string rawReply = rxBuf[0 .. totalRead].idup.strip();
                ptrdiff_t ltIdx = rawReply.indexOf('<');
                ptrdiff_t gtIdx = rawReply.indexOf('>');
                if (ltIdx >= 0 && gtIdx > ltIdx) {
                    parsedVer = rawReply[ltIdx .. gtIdx + 1];
                } else {
                    parsedVer = rawReply;
                }
            } catch (Throwable) {}

            int assignedFd = -1;
            try {
                if (g_hal_mutex !is null) {
                    synchronized (g_hal_mutex) {
                        if (g_karbon_mcu_fd < 0 && (g_hal_io_mode == "KARBON_300" || g_hal_io_mode == "ONLOGIC_KARBON_300")) {
                            atomicStore(*cast(shared int*)&g_karbon_mcu_fd, fd);
                            g_karbon_mcu_dev = devPath;
                            g_karbon_mcu_version = parsedVer;
                            g_karbon_can_dev = (devPath == "/dev/ttyACM1") ? "/dev/ttyACM0" : "/dev/ttyACM1";
                            g_karbon_last_do_mask = 0xFF;
                            g_karbon_rx_accum_len = 0;
                            assignedFd = fd;
                        }
                    }
                } else {
                    atomicStore(*cast(shared int*)&g_karbon_mcu_fd, fd);
                    g_karbon_mcu_dev = devPath;
                    g_karbon_mcu_version = parsedVer;
                    g_karbon_can_dev = (devPath == "/dev/ttyACM1") ? "/dev/ttyACM0" : "/dev/ttyACM1";
                    g_karbon_last_do_mask = 0xFF;
                    g_karbon_rx_accum_len = 0;
                    assignedFd = fd;
                }
            } catch (Throwable) {}

            if (assignedFd < 0) {
                safeCloseSerialFd(fd);
                return atomicLoad(*cast(shared int*)&g_karbon_mcu_fd);
            }
            fprintf(stderr, "[HAL] KARBON_300 auto-discovered STM32 MCU terminal on %.*s: %.*s (CAN port=%.*s)\n",
                cast(int)g_karbon_mcu_dev.length, g_karbon_mcu_dev.ptr,
                cast(int)g_karbon_mcu_version.length, g_karbon_mcu_version.ptr,
                cast(int)g_karbon_can_dev.length, g_karbon_can_dev.ptr);
            fflush(stderr);
            return assignedFd;
        } else {
            // Not the MCU terminal port (e.g. CAN bus port) — flush & close safely without blocking
            safeCloseSerialFd(fd);
        }
    }
    return -1;
}

void triggerAsyncKarbonMcuProbe() nothrow {
    if (atomicLoad(*cast(shared int*)&g_karbon_mcu_fd) >= 0) return;
    ulong nowNs = monotonicNs();
    if (g_karbon_last_probe_ns > 0 && nowNs > g_karbon_last_probe_ns &&
        (nowNs - g_karbon_last_probe_ns) < 3_000_000_000UL) {
        return;
    }
    if (!cas(&g_karbon_probe_running, false, true)) return;
    try {
        auto thr = new Thread({
            scope(exit) atomicStore(g_karbon_probe_running, false);
            discoverKarbonMcuPort(true);
        });
        thr.isDaemon = true;
        thr.start();
    } catch (Throwable) {
        atomicStore(g_karbon_probe_running, false);
    }
}


// =========================================================================
// PERSISTENT NON-BLOCKING SERIAL UART ENGINE (serial0, serial1, serial_acm0)
// =========================================================================

enum speed_t LINUX_B57600  = 0x1001;
enum speed_t LINUX_B115200 = 0x1002;
enum speed_t LINUX_B230400 = 0x1003;
enum speed_t LINUX_B460800 = 0x1004;
enum speed_t LINUX_B921600 = 0x1007;
enum tcflag_t LINUX_IXANY  = 0x0000800;
enum int LINUX_TCIOFLUSH   = 2;








speed_t baudToTermiosSpeed(int baud) nothrow @nogc {
    switch (baud) {
        case 9600:   return B9600;
        case 19200:  return B19200;
        case 38400:  return B38400;
        case 57600:  return LINUX_B57600;
        case 115200: return LINUX_B115200;
        case 230400: return LINUX_B230400;
        case 460800: return LINUX_B460800;
        case 921600: return LINUX_B921600;
        default:     return LINUX_B115200;
    }
}

import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR, EIO, ENODEV, ENXIO, EBADF;

enum uint LINUX_TIOCMGET = 0x5415;
enum uint LINUX_TIOCMSET = 0x5418;
enum int  LINUX_TIOCM_DTR = 0x002;
enum int  LINUX_TIOCM_RTS = 0x004;

enum uint TIOCSRS485 = 0x542F;
enum uint SER_RS485_ENABLED        = (1U << 0);
enum uint SER_RS485_RTS_ON_SEND    = (1U << 1);
enum uint SER_RS485_RTS_AFTER_SEND = (1U << 2);

struct serial_rs485 {
    uint flags;
    uint delay_rts_before_send;
    uint delay_rts_after_send;
    uint[5] padding;
}

void applySerialRs485Mode(int fd, string modeStr) nothrow @nogc {
    if (fd < 0) return;
    serial_rs485 rs485conf;
    memset(&rs485conf, 0, rs485conf.sizeof);
    bool isRs485 = (modeStr.length >= 6 &&
        (modeStr[0 .. 6] == "RS-485" || modeStr[0 .. 6] == "rs-485")) ||
        (modeStr.length >= 5 && (modeStr[0 .. 5] == "RS485" || modeStr[0 .. 5] == "rs485"));
    if (isRs485) {
        rs485conf.flags = SER_RS485_ENABLED | SER_RS485_RTS_ON_SEND;
        ioctl(fd, TIOCSRS485, &rs485conf);
    } else if (modeStr.length >= 6 && (modeStr[0 .. 6] == "RS-232" || modeStr[0 .. 6] == "rs-232")) {
        rs485conf.flags = 0;
        ioctl(fd, TIOCSRS485, &rs485conf);
    }
}

void configureSerialDeviceFd(int fd, int baud, string framing, string commMethod, bool dtrResetOnOpen = false) nothrow @nogc {
    if (fd < 0) return;
    setFdCloexec(fd);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

    termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        speed_t sp = baudToTermiosSpeed(baud > 0 ? baud : 115200);
        cfsetispeed(&tio, sp);
        cfsetospeed(&tio, sp);
        tio.c_cflag &= ~(CSIZE | PARENB | PARODD | CSTOPB | HUPCL | 0x80000000U);
        tio.c_cflag |= CLOCAL | CREAD;
        if (dtrResetOnOpen) {
            tio.c_cflag |= HUPCL;
        }
        if (framing.length >= 3 && framing[0] == '7' && (framing[1] == 'E' || framing[1] == 'e')) {
            tio.c_cflag |= CS7 | PARENB;
        } else if (framing.length >= 3 && framing[0] == '8' && (framing[1] == 'E' || framing[1] == 'e')) {
            tio.c_cflag |= CS8 | PARENB;
        } else if (framing.length >= 3 && framing[0] == '8' && (framing[1] == 'O' || framing[1] == 'o')) {
            tio.c_cflag |= CS8 | PARENB | PARODD;
        } else if (framing.length >= 3 && framing[0] == '8' && framing[2] == '2') {
            tio.c_cflag |= CS8 | CSTOPB;
        } else {
            tio.c_cflag |= CS8;
        }
        tio.c_iflag &= ~(IXON | IXOFF | LINUX_IXANY | ICRNL | INLCR | IGNCR);
        tio.c_lflag &= ~(ICANON | ECHO | ECHOE | ISIG);
        tio.c_oflag &= ~OPOST;
        tio.c_cc[VMIN] = 0;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }
    int mcs = 0;
    if (ioctl(fd, LINUX_TIOCMGET, &mcs) == 0) {
        if (dtrResetOnOpen) {
            mcs &= ~LINUX_TIOCM_DTR;
            ioctl(fd, LINUX_TIOCMSET, &mcs);
            mcs |= LINUX_TIOCM_DTR | LINUX_TIOCM_RTS;
            ioctl(fd, LINUX_TIOCMSET, &mcs);
        } else if ((mcs & (LINUX_TIOCM_DTR | LINUX_TIOCM_RTS)) != (LINUX_TIOCM_DTR | LINUX_TIOCM_RTS)) {
            mcs |= LINUX_TIOCM_DTR | LINUX_TIOCM_RTS;
            ioctl(fd, LINUX_TIOCMSET, &mcs);
        }
    }
    applySerialRs485Mode(fd, commMethod);
}

int openAndConfigureSerialFd(const(char)* devPath, int baud, string framing = "8N1", string commMethod = "RS-232", bool dtrResetOnOpen = false) nothrow @nogc {
    if (devPath is null || devPath[0] == 0) return -1;
    int fd = open(devPath, O_RDWR | O_NOCTTY | O_NONBLOCK | LINUX_O_CLOEXEC);
    if (fd < 0) return -1;
    configureSerialDeviceFd(fd, baud, framing, commMethod, dtrResetOnOpen);
    return fd;
}

import core.sys.posix.poll : pollfd, poll, POLLIN, POLLHUP, POLLERR, POLLNVAL;

enum ulong SERIAL_REOPEN_THROTTLE_NS = 1_000_000_000UL; // 1000 ms hotplug reconnect throttle

__gshared char[64][8] g_internal_excluded_ttys;
__gshared size_t g_internal_excluded_tty_count = 0;

package bool cStrContainsFold(const(char)* haystack, const(char)* needle) nothrow @nogc {
    if (haystack is null || needle is null || needle[0] == 0) return false;
    size_t nlen = strlen(needle);
    size_t hlen = strlen(haystack);
    if (hlen < nlen) return false;
    for (size_t i = 0; i + nlen <= hlen; i++) {
        bool match = true;
        for (size_t j = 0; j < nlen; j++) {
            char c1 = haystack[i + j];
            char c2 = needle[j];
            if (c1 >= 'A' && c1 <= 'Z') c1 += 32;
            if (c2 >= 'A' && c2 <= 'Z') c2 += 32;
            if (c1 != c2) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Audit Pass 2: USB CDC-ACM / FTDI unplug detection.
/// With VMIN=0/VTIME=0 a hung-up tty returns read() == 0 forever, exactly like "no data",
/// so the old code never closed the descriptor: the port stayed dead until a service
/// restart, and the replugged device re-enumerated as the NEXT minor (ttyACM1) because the
/// stale fd still pinned ttyACM0. poll() reports POLLHUP/POLLERR/POLLNVAL on a hung-up tty.
bool serialFdHungUp(int fd) nothrow @nogc {
    if (fd < 0) return false;
    pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, 0);
    if (pr < 0) {
        int err = errno;
        return (err != EINTR && err != EAGAIN);
    }
    return (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) != 0;
}

package bool cStrEqualsPath(const(char)* a, const(char)[] b) nothrow @nogc {
    if (a is null) return false;
    size_t la = strlen(a);
    if (la != b.length || la == 0) return false;
    return strncmp(a, b.ptr, la) == 0;
}

/// True if `/dev/serial/by-id` maps `cPath` to a known external USB peripheral (e.g. P1AM-200,
/// Controllino, Arduino, FTDI) rather than OnLogic's internal `1fc9_00a3` STM32 SMC.
package bool isNonKarbonExternalUsbAcm(const(char)* cPath) nothrow @nogc {
    import core.sys.posix.dirent : DIR, dirent, opendir, readdir, closedir;
    import core.sys.posix.unistd : readlink;
    if (cPath is null || cPath[0] == 0) return false;
    DIR* dir = opendir("/dev/serial/by-id");
    if (dir is null) return false;
    scope(exit) closedir(dir);

    while (true) {
        dirent* ent = readdir(dir);
        if (ent is null) break;
        const(char)* dname = ent.d_name.ptr;
        if (dname[0] == '.') continue;

        char[320] linkPath = 0;
        snprintf(linkPath.ptr, linkPath.length, "/dev/serial/by-id/%s", dname);
        char[256] targetBuf = 0;
        ssize_t rlen = readlink(linkPath.ptr, targetBuf.ptr, targetBuf.length - 1);
        if (rlen <= 0) continue;
        targetBuf[cast(size_t)rlen] = 0;

        const(char)* basePtr = targetBuf.ptr;
        for (size_t i = 0; i < cast(size_t)rlen; i++) {
            if (targetBuf[i] == '/') basePtr = targetBuf.ptr + i + 1;
        }
        if (basePtr[0] == 0) continue;

        char[128] devNode = 0;
        snprintf(devNode.ptr, devNode.length, "/dev/%s", basePtr);
        size_t dl = strlen(devNode.ptr);
        if (dl > 0 && cStrEqualsPath(cPath, devNode[0 .. dl])) {
            if (!cStrContainsFold(dname, "1fc9_00a3")) {
                return true;
            }
        }
    }
    return false;
}

/// True if `devPath` is the OnLogic Karbon 300 internal STM32 SMC or internal GPS/WWAN node.
bool isKarbonSmcSerialPath(string devPath) nothrow {
    import core.sys.posix.dirent : DIR, dirent, opendir, readdir, closedir;
    import core.sys.posix.unistd : readlink;
    if (devPath.length == 0) return false;
    if (g_karbon_mcu_dev.length > 0 && devPath == g_karbon_mcu_dev) return true;
    for (size_t k = 0; k < g_internal_excluded_tty_count; k++) {
        size_t el = strlen(g_internal_excluded_ttys[k].ptr);
        if (el == devPath.length && strncmp(g_internal_excluded_ttys[k].ptr, devPath.ptr, el) == 0) {
            return true;
        }
    }
    DIR* dir = opendir("/dev/serial/by-id");
    if (dir is null) return false;
    scope(exit) closedir(dir);

    while (true) {
        dirent* ent = readdir(dir);
        if (ent is null) break;
        const(char)* dname = ent.d_name.ptr;
        if (dname[0] == '.') continue;
        if (!cStrContainsFold(dname, "1fc9_00a3") &&
            !cStrContainsFold(dname, "u-blox") &&
            !cStrContainsFold(dname, "ublox") &&
            !cStrContainsFold(dname, "sierra_wireless")) {
            continue;
        }
        char[320] linkPath = 0;
        snprintf(linkPath.ptr, linkPath.length, "/dev/serial/by-id/%s", dname);
        char[256] targetBuf = 0;
        ssize_t rlen = readlink(linkPath.ptr, targetBuf.ptr, targetBuf.length - 1);
        if (rlen <= 0) continue;
        targetBuf[cast(size_t)rlen] = 0;

        const(char)* basePtr = targetBuf.ptr;
        for (size_t i = 0; i < cast(size_t)rlen; i++) {
            if (targetBuf[i] == '/') basePtr = targetBuf.ptr + i + 1;
        }
        if (basePtr[0] == 0) continue;
        char[128] devNode = 0;
        snprintf(devNode.ptr, devNode.length, "/dev/%s", basePtr);
        size_t dl = strlen(devNode.ptr);
        if (dl == devPath.length && strncmp(devNode.ptr, devPath.ptr, dl) == 0) {
            return true;
        }
    }
    return false;
}

/// Dynamically scans /dev/serial/by-id (@nogc nothrow) to discover external USB serial
/// peripherals (Arduino, FTDI, CP210x, CH340) and exclude internal GPS/WWAN nodes (u-blox, Sierra).
void refreshPreferredUsbSerialDev() nothrow @nogc {
    import core.sys.posix.dirent : DIR, dirent, opendir, readdir, closedir;
    import core.sys.posix.unistd : readlink;
    DIR* dir = opendir("/dev/serial/by-id");
    if (dir is null) return;
    g_internal_excluded_tty_count = 0;
    for (size_t i = 0; i < g_internal_excluded_ttys.length; i++) {
        g_internal_excluded_ttys[i][0] = 0;
    }
    char[128] bestExt = 0;

    while (true) {
        dirent* ent = readdir(dir);
        if (ent is null) break;
        const(char)* dname = ent.d_name.ptr;
        if (dname[0] == '.') continue;

        char[320] linkPath = 0;
        snprintf(linkPath.ptr, linkPath.length, "/dev/serial/by-id/%s", dname);
        char[256] targetBuf = 0;
        ssize_t rlen = readlink(linkPath.ptr, targetBuf.ptr, targetBuf.length - 1);
        if (rlen <= 0) continue;
        targetBuf[cast(size_t)rlen] = 0;

        const(char)* basePtr = targetBuf.ptr;
        for (size_t i = 0; i < cast(size_t)rlen; i++) {
            if (targetBuf[i] == '/') basePtr = targetBuf.ptr + i + 1;
        }
        if (basePtr[0] == 0) continue;

        char[128] devNode = 0;
        snprintf(devNode.ptr, devNode.length, "/dev/%s", basePtr);
        if (core.sys.posix.unistd.access(devNode.ptr, F_OK) != 0) continue;

        if (cStrContainsFold(dname, "u-blox") || cStrContainsFold(dname, "ublox") ||
            cStrContainsFold(dname, "sierra_wireless") || cStrContainsFold(dname, "1fc9_00a3")) {
            if (g_internal_excluded_tty_count < g_internal_excluded_ttys.length) {
                size_t dl = strlen(devNode.ptr);
                if (dl >= g_internal_excluded_ttys[0].length) dl = g_internal_excluded_ttys[0].length - 1;
                memcpy(g_internal_excluded_ttys[g_internal_excluded_tty_count].ptr, devNode.ptr, dl);
                g_internal_excluded_ttys[g_internal_excluded_tty_count][dl] = 0;
                g_internal_excluded_tty_count++;
            }
            continue;
        }

        if (g_karbon_mcu_dev.length > 0 && cStrEqualsPath(devNode.ptr, g_karbon_mcu_dev)) {
            continue;
        }

        {
            import hal.hal_mech_mini : isMechMiniUsbPathClaimedC;
            if (isMechMiniUsbPathClaimedC(devNode.ptr)) {
                continue;
            }
        }

        // Never auto-select MCU programming USB ports (P1AM, Controllino, Opta, Arduino) as generic serial fallback!
        if (cStrContainsFold(dname, "facts_engineering") ||
            cStrContainsFold(dname, "p1am") ||
            cStrContainsFold(dname, "1354_") ||
            cStrContainsFold(dname, "controllino") ||
            cStrContainsFold(dname, "opta") ||
            cStrContainsFold(dname, "arduino")) {
            continue;
        }

        if (bestExt[0] == 0) {
            memcpy(bestExt.ptr, devNode.ptr, devNode.length);
        }
    }
    closedir(dir);

    memset(g_preferred_usb_serial_dev.ptr, 0, g_preferred_usb_serial_dev.length);
    if (bestExt[0] != 0) {
        memcpy(g_preferred_usb_serial_dev.ptr, bestExt.ptr, bestExt.length);
    }
}

/// True if `path` is currently held by another generic serial port, claimed by a Mech-Mini
/// USB COBS stream/slot, is the Karbon 300 STM32 MCU terminal node, or is an internal modem/SMC node.
bool isSerialPathReserved(const(char)* path, int exceptIdx) nothrow @nogc {
    if (path is null || path[0] == 0) return false;
    for (int i = 0; i < 4; i++) {
        if (i == exceptIdx) continue;
        if (g_serial_ports[i].fd >= 0) {
            size_t ol = strlen(g_serial_ports[i].open_path.ptr);
            if (ol > 0 && cStrEqualsPath(path, g_serial_ports[i].open_path[0 .. ol])) return true;
        }
    }
    if (g_karbon_mcu_dev.length > 0 && cStrEqualsPath(path, g_karbon_mcu_dev)) return true;
    for (size_t k = 0; k < g_internal_excluded_tty_count; k++) {
        size_t el = strlen(g_internal_excluded_ttys[k].ptr);
        if (el > 0 && cStrEqualsPath(path, g_internal_excluded_ttys[k][0 .. el])) return true;
    }
    {
        import hal.hal_port_sniffer : isPortSnifferHoldingSerialC;
        if (isPortSnifferHoldingSerialC(path)) return true;
    }
    {
        import hal.hal_mech_mini : isMechMiniUsbPaused, isMechMiniUsbPathClaimedC;
        if (isMechMiniUsbPathClaimedC(path)) return true;
        if (isMechMiniUsbPaused() && (strncmp(path, "/dev/ttyACM", 11) == 0 || strncmp(path, "/dev/ttyUSB", 11) == 0)) {
            return true;
        }
    }
    return false;
}

/// Evict a specific tty path from generic user serial ports (with ~HUPCL) once claimed by Mech-Mini.
int evictGenericSerialPortPath(string targetPath) nothrow @nogc {
    if (targetPath.length == 0) return 0;
    int closed = 0;
    for (int i = 0; i < 4; i++) {
        auto sp = &g_serial_ports[i];
        sp.busy_mutex.lock();
        scope(exit) sp.busy_mutex.unlock();
        if (sp.fd >= 0) {
            size_t ol = strlen(sp.open_path.ptr);
            if (ol == targetPath.length && strncmp(sp.open_path.ptr, targetPath.ptr, ol) == 0) {
                termios tio;
                if (tcgetattr(sp.fd, &tio) == 0) {
                    tio.c_cflag &= ~HUPCL;
                    tcsetattr(sp.fd, TCSANOW, &tio);
                }
                closeGenericSerialPort(i, false);
                closed++;
            }
        }
    }
    if (strlen(g_preferred_usb_serial_dev.ptr) == targetPath.length &&
        strncmp(g_preferred_usb_serial_dev.ptr, targetPath.ptr, targetPath.length) == 0) {
        memset(g_preferred_usb_serial_dev.ptr, 0, g_preferred_usb_serial_dev.length);
    }
    return closed;
}

/// Close all non-Karbon /dev/ttyACM* and /dev/ttyUSB* generic descriptors during POST /api/mech_mini/usb_pause.
int closeNonKarbonUsbSerialPortsForPause() nothrow @nogc {
    int closed = 0;
    for (int i = 0; i < 4; i++) {
        auto sp = &g_serial_ports[i];
        sp.busy_mutex.lock();
        scope(exit) sp.busy_mutex.unlock();
        if (sp.fd >= 0) {
            size_t ol = strlen(sp.open_path.ptr);
            if (ol > 0 && (strncmp(sp.open_path.ptr, "/dev/ttyACM", 11) == 0 || strncmp(sp.open_path.ptr, "/dev/ttyUSB", 11) == 0)) {
                if (g_karbon_mcu_dev.length > 0 && cStrEqualsPath(sp.open_path.ptr, g_karbon_mcu_dev)) {
                    continue;
                }
                termios tio;
                if (tcgetattr(sp.fd, &tio) == 0) {
                    tio.c_cflag &= ~HUPCL;
                    tcsetattr(sp.fd, TCSANOW, &tio);
                }
                closeGenericSerialPort(i, false);
                closed++;
            }
        }
    }
    return closed;
}

void closeGenericSerialPort(int portIdx, bool countReconnect) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return;
    auto sp = &g_serial_ports[portIdx];
    if (sp.fd >= 0) {
        safeCloseSerialFd(sp.fd);
        if (countReconnect) sp.reconnect_count++;
    }
    sp.open_path[0] = 0;
    sp.rx_len = 0;
    sp.rx_Accum[0] = 0;
    sp.discard_first_fragment = false;
}

/// Background 50ms check so unplugged USB serial descriptors are closed immediately
/// even if the PLC scan task runs at 1 Hz or is paused, allowing Linux udev to reuse /dev/ttyACM0.
void checkSerialPortsHotplugState() nothrow @nogc {
    for (int i = 0; i < 4; i++) {
        auto sp = &g_serial_ports[i];
        if (sp.fd < 0) continue;
        if (!sp.busy_mutex.tryLock()) continue;
        scope(exit) sp.busy_mutex.unlock();
        if (sp.fd >= 0) {
            bool gone = (sp.open_path[0] != 0 && core.sys.posix.unistd.access(sp.open_path.ptr, F_OK) != 0);
            if (gone || serialFdHungUp(sp.fd)) {
                closeGenericSerialPort(i, true);
            }
        }
    }
}

export extern(C) void mech_serial_close(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    auto sp = &g_serial_ports[portIdx];
    sp.busy_mutex.lock();
    scope(exit) sp.busy_mutex.unlock();
    closeGenericSerialPort(portIdx, false);
}

export extern(C) int mech_serial_is_open(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return 0;
    return g_serial_ports[portIdx].fd >= 0 ? 1 : 0;
}

export extern(C) ulong mech_serial_reconnect_count(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return 0;
    return g_serial_ports[portIdx].reconnect_count;
}

export extern(C) const(char)* mech_serial_open_path(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return "";
    return g_serial_ports[portIdx].open_path.ptr;
}

package int mechSerialBeginLocked(int portIdx, int baud, const(char)* customDev) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return -1;
    auto sp = &g_serial_ports[portIdx];
    bool hasCustomDev = (customDev !is null && customDev[0] != 0);
    if (hasCustomDev) {
        size_t cl = strlen(customDev);
        if (cl >= sp.custom_dev.length) cl = sp.custom_dev.length - 1;
        memcpy(sp.custom_dev.ptr, customDev, cl);
        sp.custom_dev[cl] = 0;
    }
    if (baud > 0 && baud != sp.baud) {
        sp.baud = baud;
        if (sp.fd >= 0) {
            closeGenericSerialPort(portIdx, false);
        }
    }
    if (sp.fd >= 0) {
        // Verify the open descriptor hasn't been unplugged before returning fast-path
        bool gone = (sp.open_path[0] != 0 && core.sys.posix.unistd.access(sp.open_path.ptr, F_OK) != 0);
        if (gone || serialFdHungUp(sp.fd)) {
            closeGenericSerialPort(portIdx, true);
        } else {
            return sp.fd;
        }
    }

    // Reopen throttle: an unplugged port polled from a tight task must not storm open() (1000 ms)
    ulong nowNs = monotonicNs();
    if (sp.last_open_attempt_ns > 0 && nowNs > sp.last_open_attempt_ns &&
        (nowNs - sp.last_open_attempt_ns) < SERIAL_REOPEN_THROTTLE_NS) {
        return -1;
    }
    sp.last_open_attempt_ns = nowNs;

    // Refresh /dev/serial/by-id symlinks on reconnect attempt so re-enumerated USB ports are found
    refreshPreferredUsbSerialDev();

    int fd = -1;
    char[256] openedPath = 0;
    const(char)* reqDev = hasCustomDev ? customDev : (sp.custom_dev[0] != 0 ? sp.custom_dev.ptr : null);
    if (reqDev !is null && reqDev[0] != 0 &&
        core.sys.posix.unistd.access(reqDev, F_OK) == 0 &&
        !isSerialPathReserved(reqDev, portIdx)) {
        fd = open(reqDev, O_RDWR | O_NOCTTY | O_NONBLOCK | FZG1_O_CLOEXEC);
        if (fd >= 0) {
            size_t cl = strlen(reqDev);
            if (cl > openedPath.length - 1) cl = openedPath.length - 1;
            memcpy(openedPath.ptr, reqDev, cl);
            openedPath[cl] = 0;
        }
    }
    // Prefer auto-discovered Arduino / external USB serial device
    if (fd < 0 && g_preferred_usb_serial_dev[0] != 0 &&
        core.sys.posix.unistd.access(g_preferred_usb_serial_dev.ptr, F_OK) == 0 &&
        !isSerialPathReserved(g_preferred_usb_serial_dev.ptr, portIdx)) {
        fd = open(g_preferred_usb_serial_dev.ptr, O_RDWR | O_NOCTTY | O_NONBLOCK | FZG1_O_CLOEXEC);
        if (fd >= 0) {
            size_t cl = strlen(g_preferred_usb_serial_dev.ptr);
            if (cl > openedPath.length - 1) cl = openedPath.length - 1;
            memcpy(openedPath.ptr, g_preferred_usb_serial_dev.ptr, cl);
            openedPath[cl] = 0;
        }
    }
    // Configured dev_path if present and not excluded
    if (fd < 0 && sp.dev_path.length > 0 && sp.dev_path.length < 255) {
        char[256] cfgBuf = 0;
        memcpy(cfgBuf.ptr, sp.dev_path.ptr, sp.dev_path.length);
        cfgBuf[sp.dev_path.length] = 0;
        if (core.sys.posix.unistd.access(cfgBuf.ptr, F_OK) == 0 &&
            !isSerialPathReserved(cfgBuf.ptr, portIdx)) {
            fd = open(cfgBuf.ptr, O_RDWR | O_NOCTTY | O_NONBLOCK | FZG1_O_CLOEXEC);
            if (fd >= 0) openedPath = cfgBuf;
        }
    }
    if (fd < 0) {
        // Multi-node fallback: scan /dev/ttyACM0..3 and /dev/ttyUSB0..3 in order
        static immutable const(char)*[8] usbCandidates = [
            "/dev/ttyACM0", "/dev/ttyACM1", "/dev/ttyACM2", "/dev/ttyACM3",
            "/dev/ttyUSB0", "/dev/ttyUSB1", "/dev/ttyUSB2", "/dev/ttyUSB3"
        ];
        static immutable const(char)*[10] uartCandidates = [
            "/dev/ttyACM0", "/dev/ttyACM1", "/dev/ttyACM2", "/dev/ttyACM3",
            "/dev/ttyUSB0", "/dev/ttyUSB1", "/dev/ttyUSB2", "/dev/ttyUSB3",
            "/dev/ttyS0", "/dev/ttyS1"
        ];
        if (portIdx >= 2) {
            for (size_t i = 0; i < usbCandidates.length; i++) {
                if (core.sys.posix.unistd.access(usbCandidates[i], F_OK) != 0) continue;
                if (isSerialPathReserved(usbCandidates[i], portIdx)) continue;
                fd = open(usbCandidates[i], O_RDWR | O_NOCTTY | O_NONBLOCK | FZG1_O_CLOEXEC);
                if (fd >= 0) {
                    size_t cl = strlen(usbCandidates[i]);
                    memcpy(openedPath.ptr, usbCandidates[i], cl);
                    openedPath[cl] = 0;
                    break;
                }
            }
        } else {
            for (size_t i = 0; i < uartCandidates.length; i++) {
                if (core.sys.posix.unistd.access(uartCandidates[i], F_OK) != 0) continue;
                if (isSerialPathReserved(uartCandidates[i], portIdx)) continue;
                fd = open(uartCandidates[i], O_RDWR | O_NOCTTY | O_NONBLOCK | FZG1_O_CLOEXEC);
                if (fd >= 0) {
                    size_t cl = strlen(uartCandidates[i]);
                    memcpy(openedPath.ptr, uartCandidates[i], cl);
                    openedPath[cl] = 0;
                    break;
                }
            }
        }
    }

    if (fd >= 0) {
        setFdCloexec(fd);
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

        termios tio;
        if (tcgetattr(fd, &tio) == 0) {
            speed_t spd = baudToTermiosSpeed(sp.baud > 0 ? sp.baud : 115200);
            cfsetispeed(&tio, spd);
            cfsetospeed(&tio, spd);
            tio.c_cflag = (tio.c_cflag & ~CSIZE) | CS8 | CLOCAL | CREAD;
            tio.c_cflag &= ~(PARENB | CSTOPB | HUPCL | 0x80000000U /* CRTSCTS */);
            if (sp.dtr_reset_on_open) tio.c_cflag |= HUPCL;
            tio.c_iflag &= ~(IXON | IXOFF | LINUX_IXANY | ICRNL | INLCR | IGNCR | BRKINT | INPCK | ISTRIP);
            tio.c_lflag &= ~(ICANON | ECHO | ECHOE | ISIG | IEXTEN);
            tio.c_oflag &= ~OPOST;
            tio.c_cc[VMIN] = 0;
            tio.c_cc[VTIME] = 0;
            tcsetattr(fd, TCSANOW, &tio);
        }
        int mcs = 0;
        if (ioctl(fd, LINUX_TIOCMGET, &mcs) == 0) {
            if (sp.dtr_reset_on_open) {
                mcs &= ~LINUX_TIOCM_DTR;
                ioctl(fd, LINUX_TIOCMSET, &mcs);
                mcs |= LINUX_TIOCM_DTR | LINUX_TIOCM_RTS;
                ioctl(fd, LINUX_TIOCMSET, &mcs);
            } else if ((mcs & (LINUX_TIOCM_DTR | LINUX_TIOCM_RTS)) != (LINUX_TIOCM_DTR | LINUX_TIOCM_RTS)) {
                mcs |= LINUX_TIOCM_DTR | LINUX_TIOCM_RTS;
                ioctl(fd, LINUX_TIOCMSET, &mcs);
            }
        }
        if (portIdx < 2) {
            applySerialRs485Mode(fd, sp.electrical_mode);
        }
        sp.fd = fd;
        sp.open_path = openedPath;
        sp.rx_len = 0;
        sp.rx_Accum[0] = 0;
        sp.discard_first_fragment = true;
    }
    return sp.fd;
}

export extern(C) int mech_serial_begin(int portIdx, int baud, const(char)* customDev) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return -1;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    auto sp = &g_serial_ports[portIdx];
    sp.busy_mutex.lock();
    scope(exit) sp.busy_mutex.unlock();
    return mechSerialBeginLocked(portIdx, baud, customDev);
}

shared ulong g_sim_suppressed_serial_tx = 0;
shared ulong g_sim_suppressed_udp_tx    = 0;

pragma(inline, true)
private bool halSerialModbusSimActive() nothrow @nogc {
    import core.atomic : MemoryOrder;
    return g_mech_shm !is null && atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U;
}

export extern(C) int mech_serial_write(int portIdx, const(char)* data, size_t len) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4 || data is null) return -1;
    if (len == 0) return 0;
    if (halSerialModbusSimActive()) {
        atomicOp!"+="(g_sim_suppressed_serial_tx, 1UL);
        return 0;
    }
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    auto sp = &g_serial_ports[portIdx];
    sp.busy_mutex.lock();
    scope(exit) sp.busy_mutex.unlock();
    sp.tx_count++;
    if (sp.fd >= 0) {
        bool gone = (sp.open_path[0] != 0 && core.sys.posix.unistd.access(sp.open_path.ptr, F_OK) != 0);
        if (gone || serialFdHungUp(sp.fd)) {
            closeGenericSerialPort(portIdx, true);
        }
    }
    if (sp.fd < 0) {
        const(char)* cdev = sp.custom_dev[0] != 0 ? sp.custom_dev.ptr : null;
        mechSerialBeginLocked(portIdx, sp.baud, cdev);
    }
    if (sp.fd < 0) {
        return -1;
    }
    ssize_t n = core.sys.posix.unistd.write(sp.fd, data, len);
    if (n >= 0) {
        return cast(int)n;
    }
    int err = errno;
    if (err == EAGAIN || err == EWOULDBLOCK || err == EINTR) {
        return 0;
    }
    closeGenericSerialPort(portIdx, true);
    return -1;
}

package int mechSerialAvailableLocked(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return 0;
    auto sp = &g_serial_ports[portIdx];
    if (sp.fd >= 0) {
        bool gone = (sp.open_path[0] != 0 && core.sys.posix.unistd.access(sp.open_path.ptr, F_OK) != 0);
        if (gone || serialFdHungUp(sp.fd)) {
            closeGenericSerialPort(portIdx, true);
        }
    }
    if (sp.fd < 0) {
        const(char)* cdev = sp.custom_dev[0] != 0 ? sp.custom_dev.ptr : null;
        mechSerialBeginLocked(portIdx, sp.baud, cdev);
    }
    if (sp.fd >= 0) {
        for (int iter = 0; iter < 32; iter++) {
            pollfd pfd;
            pfd.fd = sp.fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, 0);
            if (pr < 0) {
                int err = errno;
                if (err != EINTR && err != EAGAIN) {
                    closeGenericSerialPort(portIdx, true);
                }
                break;
            }
            if ((pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) != 0) {
                closeGenericSerialPort(portIdx, true);
                break;
            }
            if (pr == 0 || (pfd.revents & POLLIN) == 0) {
                break;
            }

            char[256] tmp;
            ssize_t n = core.sys.posix.unistd.read(sp.fd, tmp.ptr, tmp.length);
            if (n > 0) {
                size_t got = cast(size_t)n;
                if (sp.rx_len + got >= sp.rx_Accum.length) {
                    // Keep the newest half of the buffer if overflow occurs
                    if (sp.rx_len > 1024) {
                        size_t keep = 1024;
                        size_t drop = sp.rx_len - keep;
                        for (size_t i = 0; i < keep; i++) {
                            sp.rx_Accum[i] = sp.rx_Accum[drop + i];
                        }
                        sp.rx_len = keep;
                        sp.rx_Accum[sp.rx_len] = 0;
                    } else {
                        sp.rx_len = 0;
                        sp.rx_Accum[0] = 0;
                    }
                }
                size_t space = sp.rx_Accum.length - 1 - sp.rx_len;
                size_t toCopy = (got < space) ? got : space;
                if (toCopy > 0) {
                    memcpy(sp.rx_Accum.ptr + sp.rx_len, tmp.ptr, toCopy);
                    sp.rx_len += toCopy;
                    sp.rx_Accum[sp.rx_len] = 0;
                }
                if (sp.discard_first_fragment && sp.rx_len > 0) {
                    ptrdiff_t firstNl = -1;
                    ptrdiff_t secondNl = -1;
                    for (size_t i = 0; i < sp.rx_len; i++) {
                        if (sp.rx_Accum[i] == '\n') {
                            if (firstNl < 0) firstNl = cast(ptrdiff_t)i;
                            else { secondNl = cast(ptrdiff_t)i; break; }
                        }
                    }
                    if (firstNl >= 0) {
                        size_t s = 0;
                        while (s < cast(size_t)firstNl && (sp.rx_Accum[s] == ' ' || sp.rx_Accum[s] == '\t' || sp.rx_Accum[s] == '\r')) s++;
                        size_t e = cast(size_t)firstNl;
                        while (e > s && (sp.rx_Accum[e - 1] == ' ' || sp.rx_Accum[e - 1] == '\t' || sp.rx_Accum[e - 1] == '\r')) e--;
                        bool looksCompleteJson = (e > s + 1 && sp.rx_Accum[s] == '{' && sp.rx_Accum[e - 1] == '}');
                        if (!looksCompleteJson || secondNl >= 0) {
                            size_t cut = cast(size_t)firstNl + 1;
                            while (cut < sp.rx_len && (sp.rx_Accum[cut] == '\r' || sp.rx_Accum[cut] == '\n')) {
                                cut++;
                            }
                            size_t rem = sp.rx_len - cut;
                            for (size_t i = 0; i < rem; i++) {
                                sp.rx_Accum[i] = sp.rx_Accum[cut + i];
                            }
                            sp.rx_len = rem;
                            sp.rx_Accum[sp.rx_len] = 0;
                        }
                        sp.discard_first_fragment = false;
                    }
                }
            } else if (n == 0) {
                // EOF when poll() indicated POLLIN readable -> USB serial device unplugged
                closeGenericSerialPort(portIdx, true);
                break;
            } else {
                int err = errno;
                if (err != EAGAIN && err != EWOULDBLOCK && err != EINTR) {
                    // EIO, ENODEV, ENXIO, EBADF -> close fd immediately so kernel releases /dev/ttyACMx
                    closeGenericSerialPort(portIdx, true);
                }
                break;
            }
        }
    }
    return cast(int)sp.rx_len;
}

export extern(C) int mech_serial_available(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    auto sp = &g_serial_ports[portIdx];
    sp.busy_mutex.lock();
    scope(exit) sp.busy_mutex.unlock();
    return mechSerialAvailableLocked(portIdx);
}

export extern(C) const(char)* mech_serial_read_line(int portIdx) nothrow @nogc {
    if (portIdx < 0 || portIdx >= 4) return "";
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    auto sp = &g_serial_ports[portIdx];
    sp.busy_mutex.lock();
    scope(exit) sp.busy_mutex.unlock();
    mechSerialAvailableLocked(portIdx);
    memset(sp.last_line.ptr, 0, sp.last_line.length);
    if (sp.rx_len == 0) {
        return sp.last_line.ptr;
    }

    // Find the last newline/CR in rx_Accum so we return the most recent complete line
    ptrdiff_t lastTerm = -1;
    for (ptrdiff_t i = cast(ptrdiff_t)sp.rx_len - 1; i >= 0; i--) {
        char c = sp.rx_Accum[cast(size_t)i];
        if (c == '\n' || c == '\r') {
            lastTerm = i;
            break;
        }
    }

    if (lastTerm < 0) {
        // No complete newline-terminated frame yet; return "" immediately (< 0.1 ms)
        if (sp.rx_len >= sp.rx_Accum.length - 2) {
            sp.rx_len = 0;
            sp.rx_Accum[0] = 0;
        }
        return sp.last_line.ptr;
    }

    // Walk backwards from lastTerm to extract the most recent non-empty line
    ptrdiff_t lineEnd = lastTerm;
    while (lineEnd >= 0) {
        while (lineEnd >= 0 && (sp.rx_Accum[cast(size_t)lineEnd] == '\n' || sp.rx_Accum[cast(size_t)lineEnd] == '\r')) {
            lineEnd--;
        }
        if (lineEnd < 0) break;
        ptrdiff_t lineStart = lineEnd;
        while (lineStart > 0 && sp.rx_Accum[cast(size_t)(lineStart - 1)] != '\n' && sp.rx_Accum[cast(size_t)(lineStart - 1)] != '\r') {
            lineStart--;
        }
        size_t len = cast(size_t)(lineEnd - lineStart + 1);
        if (len > 0) {
            size_t copyLen = len < (sp.last_line.length - 1) ? len : (sp.last_line.length - 1);
            memcpy(sp.last_line.ptr, sp.rx_Accum.ptr + cast(size_t)lineStart, copyLen);
            sp.last_line[copyLen] = 0;
            sp.rx_count++;
            break;
        }
    }

    // Retain only any trailing partial bytes after lastTerm for the next scan cycle
    size_t nextStart = cast(size_t)lastTerm + 1;
    while (nextStart < sp.rx_len && (sp.rx_Accum[nextStart] == '\n' || sp.rx_Accum[nextStart] == '\r')) {
        nextStart++;
    }
    if (nextStart < sp.rx_len) {
        size_t rem = sp.rx_len - nextStart;
        for (size_t i = 0; i < rem; i++) {
            sp.rx_Accum[i] = sp.rx_Accum[nextStart + i];
        }
        sp.rx_len = rem;
        sp.rx_Accum[sp.rx_len] = 0;
    } else {
        sp.rx_len = 0;
        sp.rx_Accum[0] = 0;
    }
    return sp.last_line.ptr;
}

// =========================================================================
// PERSISTENT NON-BLOCKING ETHERNET & WAN SOCKETS (eth0, eth1, eth2, wan0)
// =========================================================================

bool isRemoteUdpIoListenerActive() nothrow @nogc {
    return atomicLoad(g_eth_listen_udp_fd) >= 0;
}

void syncRemoteUdpIoListener(bool enable) nothrow {
    try {
        if (g_hal_mutex is null) g_hal_mutex = newPiMutex();
        synchronized (g_hal_mutex) {
            if (!enable) {
                int oldFd = atomicExchange(&g_eth_listen_udp_fd, -1);
                if (oldFd >= 0) close(oldFd);
                return;
            }
            if (g_eth_listen_udp_fd >= 0) return;
            int ls = socket(AF_INET, SOCK_DGRAM | LINUX_SOCK_CLOEXEC, 0);
            if (ls >= 0) {
                setFdCloexec(ls);
                int reuse = 1;
                setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &reuse, cast(socklen_t)reuse.sizeof);
                enableSocketPktInfo(ls);
                int flags = fcntl(ls, F_GETFL, 0);
                fcntl(ls, F_SETFL, flags | O_NONBLOCK);
                sockaddr_in bindAddr;
                memset(&bindAddr, 0, bindAddr.sizeof);
                bindAddr.sin_family = AF_INET;
                bindAddr.sin_port = htons(12005);
                bindAddr.sin_addr.s_addr = INADDR_ANY;
                if (bind(ls, cast(sockaddr*)&bindAddr, cast(socklen_t)bindAddr.sizeof) == 0) {
                    atomicStore(*cast(shared int*)&g_eth_listen_udp_fd, ls);
                } else {
                    close(ls);
                }
            }
        }
    } catch (Throwable) {}
}

void pollEthListener12005() nothrow @nogc {
    int fd = atomicLoad(*cast(shared int*)&g_eth_listen_udp_fd);
    if (fd < 0) return;
    for (int iter = 0; iter < 8; iter++) {
        char[512] buf;
        ubyte[64] cmsgBuf;
        sockaddr_in srcAddr;
        memset(&srcAddr, 0, srcAddr.sizeof);
        iovec iov;
        iov.iov_base = buf.ptr;
        iov.iov_len = buf.length - 1;
        msghdr msg;
        memset(&msg, 0, msg.sizeof);
        msg.msg_name = &srcAddr;
        msg.msg_namelen = cast(socklen_t)srcAddr.sizeof;
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cmsgBuf.ptr;
        msg.msg_controllen = cmsgBuf.length;
        ssize_t n = recvmsg(fd, &msg, 0);
        if (n <= 0) break;
        int ingressIfIdx = extractPktInfoIfIndexFromCmsg(cmsgBuf.ptr, cast(size_t)msg.msg_controllen);
        if (ingressIfIdx > 0 && isFieldIoRawIfIndex(ingressIfIdx)) {
            continue;
        }
        buf[n] = 0;
        uint ipHost = ntohl(srcAddr.sin_addr.s_addr);
        ushort srcPort = ntohs(srcAddr.sin_port);
        char[64] senderBuf;
        snprintf(senderBuf.ptr, senderBuf.length, "%u.%u.%u.%u:%u",
            (ipHost >> 24) & 0xFF,
            (ipHost >> 16) & 0xFF,
            (ipHost >> 8) & 0xFF,
            ipHost & 0xFF,
            cast(uint)srcPort);
        for (int i = 0; i < 4; i++) {
            memcpy(g_eth_mailbox[i].ptr, buf.ptr, cast(size_t)n + 1);
            memcpy(g_eth_last_sender[i].ptr, senderBuf.ptr, senderBuf.length);
        }
        g_eth_rx_count[0]++;
    }
}

export extern(C) int mech_eth_send_udp(int nicIdx, const(char)* ipStr, ushort port, const(char)* payload, size_t len) nothrow @nogc {
    if (halSerialModbusSimActive()) {
        atomicOp!"+="(g_sim_suppressed_udp_tx, 1UL);
        return 0;
    }
    int idx = (nicIdx >= 0 && nicIdx < 4) ? nicIdx : 0;
    g_eth_tx_count[idx]++;
    int fd = g_eth_udp_fd[idx];
    if (fd < 0 || ipStr is null || payload is null || len == 0) return 0;

    sockaddr_in addr;
    memset(&addr, 0, addr.sizeof);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = inet_addr(ipStr);
    ssize_t sent = sendto(fd, payload, len, 0, cast(sockaddr*)&addr, cast(socklen_t)addr.sizeof);
    return sent > 0 ? cast(int)sent : 0;
}

export extern(C) int mech_eth_send(int nicIdx, const(char)* targetAddr, const(char)* payload, size_t len) nothrow @nogc {
    if (targetAddr is null || payload is null || len == 0) return 0;
    char[64] ipBuf;
    memset(ipBuf.ptr, 0, ipBuf.length);
    ushort port = 12005; // Default peer-to-peer Mech Studio UDP command port
    size_t tlen = strlen(targetAddr);
    size_t colonPos = tlen;
    for (size_t i = 0; i < tlen; i++) {
        if (targetAddr[i] == ':') {
            colonPos = i;
            break;
        }
    }
    size_t ipLen = colonPos < (ipBuf.length - 1) ? colonPos : (ipBuf.length - 1);
    memcpy(ipBuf.ptr, targetAddr, ipLen);
    ipBuf[ipLen] = 0;
    if (colonPos + 1 < tlen) {
        uint p = 0;
        for (size_t i = colonPos + 1; i < tlen; i++) {
            char c = targetAddr[i];
            if (c >= '0' && c <= '9') p = p * 10 + (c - '0');
        }
        if (p > 0 && p <= 65535) port = cast(ushort)p;
    }
    return mech_eth_send_udp(nicIdx, ipBuf.ptr, port, payload, len);
}

export extern(C) const(char)* mech_eth_read(int nicIdx) nothrow @nogc {
    int idx = (nicIdx >= 0 && nicIdx < 4) ? nicIdx : 0;
    pollEthListener12005();
    int fd = g_eth_udp_fd[idx];
    memset(g_eth_last_rx[idx].ptr, 0, g_eth_last_rx[idx].length);
    if (fd >= 0) {
        ssize_t n = recv(fd, g_eth_last_rx[idx].ptr, g_eth_last_rx[idx].length - 1, 0);
        if (n > 0) {
            g_eth_last_rx[idx][n] = 0;
            g_eth_rx_count[idx]++;
            return g_eth_last_rx[idx].ptr;
        }
    }
    if (g_eth_mailbox[idx][0] != 0) {
        memcpy(g_eth_last_rx[idx].ptr, g_eth_mailbox[idx].ptr, g_eth_last_rx[idx].length);
        g_eth_mailbox[idx][0] = 0; // Consume mailbox slot
    }
    return g_eth_last_rx[idx].ptr;
}

export extern(C) const(char)* mech_eth_last_sender(int nicIdx) nothrow @nogc {
    int idx = (nicIdx >= 0 && nicIdx < 4) ? nicIdx : 0;
    pollEthListener12005();
    return g_eth_last_sender[idx].ptr;
}


JSONValue scanLiveLinuxHardware(bool forceRefresh = false) {
    ulong nowNs = monotonicNs();
    if (!forceRefresh && g_cached_system_hw.type == JSONType.object) {
        // Fast RAM-only telemetry refresh (zero subshells spawned inside 250ms loop)
        g_cached_system_hw["gpio_mode"] = JSONValue("TWINCAT_BACKPLANE (" ~ g_hal_io_mode ~ ")");
        g_cached_system_hw["active_chassis"] = JSONValue(g_hal_io_mode);
        g_cached_system_hw["ad5593r"] = buildAd5593StatusJson();
        g_cached_system_hw["beckhoff"] = buildBeckhoffStatusJson();
        g_cached_system_hw["rpi"] = buildRpiStatusJson();

        JSONValue[] canArr;
        JSONValue c0 = parseJSON("{}");
        c0["name"] = JSONValue("can0");
        c0["label"] = JSONValue("CAN 2.0B / J1939 Controller (can0)");
        c0["backend"] = JSONValue(g_can_backend);
        c0["bitrate"] = JSONValue(g_can_bitrate);
        c0["restart_ms"] = JSONValue(g_can_restart_ms);
        c0["state"] = JSONValue(g_can_bus_up ? g_can_bus_state : "DOWN");
        c0["bus_up"] = JSONValue(g_can_bus_up);
        c0["tx_count"] = JSONValue(cast(long)g_can_tx_count);
        c0["rx_count"] = JSONValue(cast(long)g_can_rx_count);
        c0["last_frame"] = JSONValue(g_can_last_frame_hex);
        c0["logical_alias"] = JSONValue("can0");
        canArr ~= c0;
        g_cached_system_hw["can_controllers"] = JSONValue(canArr);
        return g_cached_system_hw;
    }

    JSONValue hw = parseJSON("{}");
    string vendor = readSysFileTrim("/sys/devices/virtual/dmi/id/sys_vendor", "");
    string prod = readSysFileTrim("/sys/devices/virtual/dmi/id/product_name", "");
    string dtModel = readSysFileTrim("/proc/device-tree/model", "");
    string host = readSysFileTrim("/etc/hostname", "mech-plc");
    string boardModel = dtModel.length ? dtModel : ((vendor ~ " " ~ prod).strip());
    if (boardModel.length == 0) boardModel = "OnLogic Karbon 300 / Industrial Linux Host";
    else boardModel = boardModel ~ " (" ~ host ~ ")";

    string arch = "x86_64";
    try {
        auto u = executeShell("uname -m 2>/dev/null");
        if (u.status == 0 && u.output.strip().length > 0) arch = u.output.strip();
    } catch (Exception) {}

    hw["board_model"] = JSONValue(boardModel);
    hw["hostname"] = JSONValue(host);
    hw["cpu_arch"] = JSONValue(arch);
    hw["gpio_mode"] = JSONValue("TWINCAT_BACKPLANE (" ~ g_hal_io_mode ~ ")");
    hw["active_chassis"] = JSONValue(g_hal_io_mode);
    hw["ad5593r"] = buildAd5593StatusJson();
    hw["beckhoff"] = buildBeckhoffStatusJson();
    hw["rpi"] = buildRpiStatusJson();

    // 1. Scan Network Interfaces (/sys/class/net/* + ip -o -4 addr)
    JSONValue[] ifArr;
    string[][string] nicIps;
    try {
        auto ipProc = executeShell("/usr/sbin/ip -o -4 addr show 2>/dev/null || /sbin/ip -o -4 addr show 2>/dev/null || ip -o -4 addr show 2>/dev/null");
        if (ipProc.status == 0) {
            foreach (line; ipProc.output.split("\n")) {
                auto parts = line.strip().split();
                if (parts.length >= 4) {
                    string ifName = parts[1];
                    string cidr = parts[3];
                    auto sl = cidr.indexOf("/");
                    string ipOnly = sl > 0 ? cidr[0 .. sl] : cidr;
                    nicIps[ifName] ~= ipOnly;
                }
            }
        }
    } catch (Exception) {}

    bool[string] seenNics;
    try {
        if (exists("/sys/class/net")) {
            foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
                string name = baseName(de.name);
                if (name == "lo") continue;
                seenNics[name] = true;
                string mac = readSysFileTrim(buildPath(de.name, "address"), "none");
                string oper = readSysFileTrim(buildPath(de.name, "operstate"), "up").toUpper();
                string spdRaw = readSysFileTrim(buildPath(de.name, "speed"), "");
                string spdLabel = (spdRaw.length > 0 && spdRaw != "-1") ? (spdRaw ~ " Mbps") : "1000 Mbps";
                string state = (oper == "UP" || oper == "UNKNOWN") ? "UP" : oper;
                JSONValue nic = parseJSON("{}");
                nic["name"] = JSONValue(name);
                string lbl = name ~ " — Industrial Ethernet Jack";
                string logicalAlias = "eth0";
                string role = "WAN_DHCP";
                string cidr = "";
                if (name.startsWith("enp3") || name == "eth1") { logicalAlias = "eth1"; role = "PLC_STATIC"; }
                else if (name.startsWith("enp4") || name == "eth2") { logicalAlias = "eth2"; role = "RAW_BRIDGE"; }
                else if (name.startsWith("wl") || name == "wlan0") { logicalAlias = "eth0"; lbl = name ~ " — Rugged 802.11ac Wi-Fi Uplink"; }
                else if (name.startsWith("ww") || name == "wwan0") { logicalAlias = "wan0"; lbl = name ~ " — LTE / Mobile WAN Modem"; }
                else if (name.startsWith("usb")) { logicalAlias = "usb0"; lbl = name ~ " — Rugged Dock / USB Network"; }

                if (g_hal_mutex !is null) {
                    synchronized (g_hal_mutex) {
                        foreach (ref pc; g_port_configs) {
                            if (pc.port_id == name && pc.port_type == "ETHERNET_NIC") {
                                if (pc.role.length > 0) role = pc.role;
                                if (pc.logical_alias.length > 0) logicalAlias = pc.logical_alias;
                                if (pc.ipv4_cidr.length > 0) cidr = pc.ipv4_cidr;
                                break;
                            }
                        }
                    }
                } else {
                    foreach (ref pc; g_port_configs) {
                        if (pc.port_id == name && pc.port_type == "ETHERNET_NIC") {
                            if (pc.role.length > 0) role = pc.role;
                            if (pc.logical_alias.length > 0) logicalAlias = pc.logical_alias;
                            if (pc.ipv4_cidr.length > 0) cidr = pc.ipv4_cidr;
                            break;
                        }
                    }
                }

                JSONValue[] ipsJson;
                if (auto pIps = name in nicIps) {
                    foreach (ip; *pIps) ipsJson ~= JSONValue(ip);
                    if (cidr.length == 0 && (*pIps).length > 0) cidr = (*pIps)[0] ~ "/24";
                }
                nic["label"] = JSONValue(lbl);
                nic["ips"] = JSONValue(ipsJson);
                nic["ipv4_cidr"] = JSONValue(cidr);
                nic["mac"] = JSONValue(mac);
                nic["state"] = JSONValue(state);
                nic["speed"] = JSONValue(spdLabel);
                nic["role"] = JSONValue(role);
                nic["logical_alias"] = JSONValue(logicalAlias);
                ifArr ~= nic;
            }
        }
    } catch (Exception) {}

    hw["physical_nics"] = enumeratePhysicalNicsJson();
    {
        import storage.schema_migrate : g_wg_public_key, g_wg_ip, g_wg_listen_port, g_wg_enabled;
        JSONValue wgObj = parseJSON("{}");
        wgObj["public_key"] = JSONValue(g_wg_public_key);
        wgObj["wg_ip"] = JSONValue(g_wg_ip);
        wgObj["listen_port"] = JSONValue(g_wg_listen_port);
        wgObj["enabled"] = JSONValue(g_wg_enabled);
        wgObj["mode"] = JSONValue(g_wg_enabled ? "ENABLED" : "BENCH_BYPASS");
        bool mech0Up = exists("/sys/class/net/mech0");
        wgObj["mech0_up"] = JSONValue(mech0Up);
        hw["wireguard"] = wgObj;
    }

    // Ensure 3 configurable Ethernet Jacks (enp2s0/eth0, enp3s0/eth1, enp4s0/eth2) are always available for multi-NIC industrial chassis
    string[4][] stdNics = [
        ["enp2s0", "Karbon / Gateway Port 1 (WAN / Uplink)", "eth0", "WAN_DHCP"],
        ["enp3s0", "Karbon / Gateway Port 2 (PLC & Servo Subnet)", "eth1", "PLC_STATIC"],
        ["enp4s0", "Karbon / Gateway Port 3 (Isolated Fieldbus Bridge)", "eth2", "RAW_BRIDGE"]
    ];
    foreach (sn; stdNics) {
        if (sn[0] !in seenNics && ifArr.length < 3) {
            string role = sn[3];
            string logicalAlias = sn[2];
            string cidr = sn[2] == "eth1" ? "10.78.0.1/24" : (sn[2] == "eth2" ? "192.168.50.1/24" : "DHCP");
            if (g_hal_mutex !is null) {
                synchronized (g_hal_mutex) {
                    foreach (ref pc; g_port_configs) {
                        if (pc.port_id == sn[0] && pc.port_type == "ETHERNET_NIC") {
                            if (pc.role.length > 0) role = pc.role;
                            if (pc.logical_alias.length > 0) logicalAlias = pc.logical_alias;
                            if (pc.ipv4_cidr.length > 0) cidr = pc.ipv4_cidr;
                            break;
                        }
                    }
                }
            } else {
                foreach (ref pc; g_port_configs) {
                    if (pc.port_id == sn[0] && pc.port_type == "ETHERNET_NIC") {
                        if (pc.role.length > 0) role = pc.role;
                        if (pc.logical_alias.length > 0) logicalAlias = pc.logical_alias;
                        if (pc.ipv4_cidr.length > 0) cidr = pc.ipv4_cidr;
                        break;
                    }
                }
            }
            JSONValue nic = parseJSON("{}");
            nic["name"] = JSONValue(sn[0]);
            nic["label"] = JSONValue(sn[1]);
            JSONValue[] ips = [JSONValue(cidr)];
            nic["ips"] = JSONValue(ips);
            nic["ipv4_cidr"] = JSONValue(cidr);
            nic["mac"] = JSONValue("00:30:18:A4:B2:0" ~ sn[2][$ - 1 .. $]);
            nic["state"] = JSONValue(role == "DISABLED" ? "DOWN" : "UP");
            nic["speed"] = JSONValue("1000 Mbps");
            nic["role"] = JSONValue(role);
            nic["logical_alias"] = JSONValue(logicalAlias);
            ifArr ~= nic;
        }
    }
    hw["interfaces"] = JSONValue(ifArr);

    // 2. Dedicated CAN Bus Controllers Section (Always visible in Hardware Matrix!)
    JSONValue[] canArr;
    {
        JSONValue c0 = parseJSON("{}");
        c0["name"] = JSONValue("can0");
        c0["label"] = JSONValue("CAN 2.0B / J1939 Controller (can0)");
        c0["backend"] = JSONValue(g_can_backend);
        c0["bitrate"] = JSONValue(g_can_bitrate);
        c0["restart_ms"] = JSONValue(g_can_restart_ms);
        c0["state"] = JSONValue(g_can_bus_up ? g_can_bus_state : "DOWN");
        c0["bus_up"] = JSONValue(g_can_bus_up);
        c0["tx_count"] = JSONValue(cast(long)g_can_tx_count);
        c0["rx_count"] = JSONValue(cast(long)g_can_rx_count);
        c0["last_frame"] = JSONValue(g_can_last_frame_hex);
        c0["logical_alias"] = JSONValue("can0");
        canArr ~= c0;
    }
    hw["can_controllers"] = JSONValue(canArr);

    // 3. Scan Serial & UART Ports (/dev/ttyACM*, /dev/ttyUSB*, /dev/ttyS*)
    JSONValue[] serArr;
    string[string] byIdLabels;
    try {
        if (exists("/dev/serial/by-id") && isDir("/dev/serial/by-id")) {
            string bestExt = "";
            foreach (de; dirEntries("/dev/serial/by-id", SpanMode.shallow)) {
                string base = baseName(de.name);
                string nm = base.toLower();
                try {
                    string resolved = buildNormalizedPath(dirName(de.name), readLink(de.name));
                    byIdLabels[resolved] = base ~ " (" ~ resolved ~ ")";
                    if (nm.indexOf("u-blox") < 0 && nm.indexOf("ublox") < 0 && nm.indexOf("sierra_wireless") < 0 && exists(resolved)) {
                        if (nm.indexOf("arduino") >= 0 || bestExt.length == 0) {
                            bestExt = resolved;
                        }
                    }
                } catch (Exception) {}
            }
            if (bestExt.length > 0 && bestExt.length < g_preferred_usb_serial_dev.length - 1) {
                memset(g_preferred_usb_serial_dev.ptr, 0, g_preferred_usb_serial_dev.length);
                memcpy(g_preferred_usb_serial_dev.ptr, bestExt.ptr, bestExt.length);
            }
        }
    } catch (Exception) {}

    refreshPreferredUsbSerialDev();
    string[4][] candidateSerials = [
        ["/dev/ttyS0",   "COM1 DB9 Multi-Mode UART (/dev/ttyS0)",           "RS-232",             "serial0"],
        ["/dev/ttyS1",   "COM2 DB9 Industrial Fieldbus UART (/dev/ttyS1)",  "RS-485 Half-Duplex", "serial1"],
        ["/dev/ttyACM0", "Karbon 300 STM32 / USB-CDC 0 (/dev/ttyACM0)",     "USB CDC-ACM",        "serial_acm0"],
        ["/dev/ttyACM1", "USB-CDC Serial Peripheral 1 (/dev/ttyACM1)",      "USB CDC-ACM",        "usb0"],
        ["/dev/ttyACM2", "USB-CDC Serial Peripheral 2 (/dev/ttyACM2)",      "USB CDC-ACM",        "usb0"],
        ["/dev/ttyACM3", "USB-CDC Serial Peripheral 3 (/dev/ttyACM3)",      "USB CDC-ACM",        "usb0"],
        ["/dev/ttyUSB0", "FTDI / OBDLink Industrial Adapter 0 (/dev/ttyUSB0)","RS-485 Full-Duplex","serial_usb0"],
        ["/dev/ttyUSB1", "USB-UART Serial Adapter 1 (/dev/ttyUSB1)",        "RS-232",             "serial_usb0"],
        ["/dev/ttyUSB2", "USB-UART Serial Adapter 2 (/dev/ttyUSB2)",        "RS-232",             "serial_usb0"],
        ["/dev/ttyUSB3", "USB-UART Serial Adapter 3 (/dev/ttyUSB3)",        "RS-232",             "serial_usb0"]
    ];
    foreach (c; candidateSerials) {
        if (exists(c[0]) || c[0] == "/dev/ttyS0" || c[0] == "/dev/ttyS1" || c[0] == "/dev/ttyACM0") {
            int baud = 115200;
            string mode = c[2];
            string aliasName = c[3];
            string lbl = (c[0] in byIdLabels) ? byIdLabels[c[0]] : c[1];
            if (g_hal_mutex !is null) {
                synchronized (g_hal_mutex) {
                    foreach (ref pc; g_port_configs) {
                        if (pc.port_id == c[0] && pc.port_type == "SERIAL_UART") {
                            if (pc.baud_rate > 0) baud = pc.baud_rate;
                            if (pc.serial_mode.length > 0) mode = pc.serial_mode;
                            if (pc.logical_alias.length > 0) aliasName = pc.logical_alias;
                            break;
                        }
                    }
                }
            } else {
                foreach (ref pc; g_port_configs) {
                    if (pc.port_id == c[0] && pc.port_type == "SERIAL_UART") {
                        if (pc.baud_rate > 0) baud = pc.baud_rate;
                        if (pc.serial_mode.length > 0) mode = pc.serial_mode;
                        if (pc.logical_alias.length > 0) aliasName = pc.logical_alias;
                        break;
                    }
                }
            }
            bool isOpenHere = false;
            ulong reconCount = 0;
            for (int spIdx = 0; spIdx < 4; spIdx++) {
                string op = fromStringz(g_serial_ports[spIdx].open_path.ptr).idup;
                if (g_serial_ports[spIdx].fd >= 0 && op == c[0]) {
                    isOpenHere = true;
                    reconCount = g_serial_ports[spIdx].reconnect_count;
                    break;
                }
            }
            JSONValue s = parseJSON("{}");
            s["dev"] = JSONValue(c[0]);
            s["label"] = JSONValue(lbl);
            s["type"] = JSONValue(mode);
            s["serial_mode"] = JSONValue(mode);
            s["baud"] = JSONValue(baud);
            s["logical_alias"] = JSONValue(aliasName);
            s["connected"] = JSONValue(exists(c[0]));
            s["active_open"] = JSONValue(isOpenHere);
            s["reconnect_count"] = JSONValue(cast(long)reconCount);
            serArr ~= s;
        }
    }
    hw["serial_devices"] = JSONValue(serArr);

    // 4. Scan USB Peripherals (/sys/bus/usb/devices/*)
    JSONValue[] usbArr;
    try {
        if (exists("/sys/bus/usb/devices")) {
            foreach (de; dirEntries("/sys/bus/usb/devices", SpanMode.shallow)) {
                string vidPath = buildPath(de.name, "idVendor");
                string pidPath = buildPath(de.name, "idProduct");
                if (!exists(vidPath) || !exists(pidPath)) continue;
                string vid = readSysFileTrim(vidPath, "");
                string pid = readSysFileTrim(pidPath, "");
                if (vid.length == 0 || pid.length == 0) continue;
                string mfg = readSysFileTrim(buildPath(de.name, "manufacturer"), "");
                string prd = readSysFileTrim(buildPath(de.name, "product"), "");
                string spd = readSysFileTrim(buildPath(de.name, "speed"), "");
                string busNum = readSysFileTrim(buildPath(de.name, "busnum"), "1");
                string devNum = readSysFileTrim(buildPath(de.name, "devnum"), "1");

                string prodName = (mfg ~ " " ~ prd).strip();
                if (prodName.length == 0) prodName = format("USB Device %s:%s", vid, pid);
                JSONValue u = parseJSON("{}");
                u["dev"] = JSONValue(format("usb:%s:%s (Bus %s Dev %s)", vid, pid, busNum, devNum));
                u["product"] = JSONValue(prodName);
                u["vid_pid"] = JSONValue(format("%s:%s", vid, pid));
                u["speed"] = JSONValue(spd.length ? (spd ~ " Mbps") : "");
                usbArr ~= u;
            }
        }
    } catch (Exception) {}
    hw["usb_devices"] = JSONValue(usbArr);

    // 5. Scan Active Listening TCP Sockets (ss -tlnp)
    JSONValue[] portArr;
    bool[int] seenPorts;
    try {
        auto ssProc = executeShell("ss -tlnp 2>/dev/null || ss -tln 2>/dev/null");
        if (ssProc.status == 0) {
            foreach (line; ssProc.output.split("\n")) {
                string ln = line.strip();
                if (!ln.startsWith("LISTEN")) continue;
                auto parts = ln.split();
                if (parts.length < 4) continue;
                string localAddr = parts[3];
                auto lastColon = localAddr.length;
                for (ptrdiff_t i = cast(ptrdiff_t)localAddr.length - 1; i >= 0; i--) {
                    if (localAddr[i] == ':') { lastColon = cast(size_t)i; break; }
                }
                if (lastColon >= localAddr.length) continue;
                string addrPart = localAddr[0 .. lastColon];
                string portPart = localAddr[lastColon + 1 .. $];
                int portNum = 0;
                try { portNum = to!int(portPart); } catch (Exception) { continue; }
                if (portNum <= 0 || (portNum in seenPorts)) continue;
                seenPorts[portNum] = true;

                string procName = "";
                auto q1 = ln.indexOf("((\"");
                if (q1 >= 0) {
                    auto q2 = ln[q1 + 3 .. $].indexOf("\"");
                    if (q2 >= 0) procName = ln[q1 + 3 .. q1 + 3 + q2];
                }
                string lbl = format("TCP Service :%d", portNum);
                if (portNum == 12000) { lbl = "Mech Studio IDE & Native Control Plane"; procName = "mech_studio_server"; }
                else if (portNum == 12001) { lbl = "Mech Studio Live Web HMI Portal"; procName = "mech_studio_server"; }
                else if (portNum == 11434) { lbl = "Ollama Local Edge LLM Engine"; if (procName.length == 0) procName = "ollama"; }
                else if (portNum == 3306) { lbl = "MariaDB / MySQL Historian Server"; if (procName.length == 0) procName = "mariadbd"; }
                else if (portNum == 22) { lbl = "OpenSSH Remote Management"; if (procName.length == 0) procName = "sshd"; }
                else if (portNum == 502) { lbl = "Modbus TCP Field Server"; }

                JSONValue pj = parseJSON("{}");
                pj["port"] = JSONValue(portNum);
                pj["address"] = JSONValue(addrPart == "*" ? "0.0.0.0" : addrPart);
                pj["label"] = JSONValue(lbl);
                pj["process"] = JSONValue(procName);
                portArr ~= pj;
            }
        }
    } catch (Exception) {}
    hw["listening_ports"] = JSONValue(portArr);

    JSONValue[] portCfgArr;
    HalPortConfig[] portCfgSnap;
    if (g_hal_mutex !is null) {
        synchronized (g_hal_mutex) {
            portCfgSnap = g_port_configs.dup;
        }
    } else {
        portCfgSnap = g_port_configs.dup;
    }
    foreach (ref pc; portCfgSnap) {
        JSONValue cj = parseJSON("{}");
        cj["port_id"] = JSONValue(pc.port_id);
        cj["port_type"] = JSONValue(pc.port_type);
        cj["role"] = JSONValue(pc.role);
        cj["logical_alias"] = JSONValue(pc.logical_alias);
        cj["ipv4_cidr"] = JSONValue(pc.ipv4_cidr);
        cj["gateway"] = JSONValue(pc.gateway);
        cj["dns"] = JSONValue(pc.dns);
        cj["can_backend"] = JSONValue(pc.can_backend);
        cj["can_bitrate"] = JSONValue(pc.can_bitrate);
        cj["can_restart_ms"] = JSONValue(pc.can_restart_ms);
        cj["serial_mode"] = JSONValue(pc.serial_mode);
        cj["baud_rate"] = JSONValue(pc.baud_rate);
        cj["enabled"] = JSONValue(pc.enabled ? 1 : 0);
        portCfgArr ~= cj;
    }
    hw["port_configs"] = JSONValue(portCfgArr);
    {
        import hal.hal_parport : scanParportDevicesJson;
        import hal.hal_comedi : scanComediDevicesJson;
        import hal.hal_mech_driver_net : discoverMechDriverNetNodesJson;
        hw["parport_devices"]        = scanParportDevicesJson();
        hw["comedi_devices"]         = scanComediDevicesJson();
        hw["mech_driver_edge_nodes"] = discoverMechDriverNetNodesJson("", 20);
    }

    g_cached_system_hw = hw;
    g_system_hw_scan_ns = nowNs;
    return hw;
}

struct NicRoleRecord {
    string ifname;
    string role = "UNASSIGNED";
    string ipv4_cidr = "";
    string updated_at = "";
}

private extern(C) {
    struct NicLinuxIfaddrs {
        NicLinuxIfaddrs* ifa_next;
        char*            ifa_name;
        uint             ifa_flags;
        sockaddr*        ifa_addr;
        sockaddr*        ifa_netmask;
        sockaddr*        ifa_ifu;
        void*            ifa_data;
    }
    int getifaddrs(NicLinuxIfaddrs** ifap) nothrow @nogc;
    void freeifaddrs(NicLinuxIfaddrs* ifa) nothrow @nogc;
}

string normalizeNicPortRole(string rawRole) pure {
    string r = rawRole.strip().toUpper();
    if (r == "WAN_UPLINK" || r == "UPSTREAM_WAN" || r == "MESH_CARRIER" || r == "WAN") {
        return "WAN_UPLINK";
    }
    if (r == "MACHINE_LAN" || r == "LAN") {
        return "MACHINE_LAN";
    }
    if (r == "DEDICATED_LOCAL_IO" || r == "FIELD_IO_RAW" || r == "LOCAL_IO") {
        return "DEDICATED_LOCAL_IO";
    }
    return "UNASSIGNED";
}

bool isPhysicalWiredEthernetNic(string name) {
    string clean = name.strip();
    if (clean.length == 0 || clean.length > 15) return false;
    string lo = clean.toLower();
    if (lo == "lo" || lo.startsWith("mech") || lo.startsWith("wg") ||
        lo.startsWith("tailscale") || lo.startsWith("docker") || lo.startsWith("br") ||
        lo.startsWith("veth") || lo.startsWith("tun") || lo.startsWith("tap") ||
        lo.startsWith("virbr") || lo.startsWith("wlan") || lo.startsWith("wlp") ||
        lo.startsWith("wwan") || lo.startsWith("wwp") || lo.startsWith("can") ||
        lo.startsWith("vcan") || lo.startsWith("slcan") || lo.startsWith("sit") ||
        lo.startsWith("ip6tnl")) {
        return false;
    }
    string sysDir = buildPath("/sys/class/net", clean);
    if (!exists(sysDir)) return false;
    if (readSysFileTrim(buildPath(sysDir, "type"), "") != "1") return false;
    if (!exists(buildPath(sysDir, "device"))) return false;
    if (exists(buildPath(sysDir, "wireless")) || exists(buildPath(sysDir, "phy80211"))) return false;
    return true;
}

bool isPhysicalNicName(string name) {
    return isPhysicalWiredEthernetNic(name);
}

bool[string] readDefaultRouteIfaces() {
    bool[string] res;
    try {
        if (exists("/proc/net/route")) {
            string txt = readText("/proc/net/route");
            bool first = true;
            foreach (line; txt.split("\n")) {
                if (first) { first = false; continue; }
                auto parts = line.strip().split();
                if (parts.length >= 2 && parts[1] == "00000000") {
                    res[parts[0]] = true;
                }
            }
        }
    } catch (Exception) {}
    return res;
}

private int countIpv4PrefixBits(uint maskHost) pure nothrow @nogc {
    int bits = 0;
    for (int b = 31; b >= 0; b--) {
        if ((maskHost & (1U << b)) != 0) bits++;
        else break;
    }
    return (bits > 0 && bits <= 32) ? bits : 24;
}

void collectLiveIpv4ByIface(ref string[][string] outIps, ref string[][string] outCidrs) {
    NicLinuxIfaddrs* head = null;
    if (getifaddrs(&head) == 0 && head !is null) {
        scope(exit) freeifaddrs(head);
        for (auto cur = head; cur !is null; cur = cur.ifa_next) {
            if (cur.ifa_name is null || cur.ifa_addr is null) continue;
            if (cur.ifa_addr.sa_family != AF_INET) continue;
            string ifName = fromStringz(cur.ifa_name).idup;
            uint ipHost = ntohl((cast(sockaddr_in*)cur.ifa_addr).sin_addr.s_addr);
            string ipStr = format("%u.%u.%u.%u",
                (ipHost >> 24) & 0xFF, (ipHost >> 16) & 0xFF, (ipHost >> 8) & 0xFF, ipHost & 0xFF);
            int pfx = 24;
            if (cur.ifa_netmask !is null && cur.ifa_netmask.sa_family == AF_INET) {
                uint maskHost = ntohl((cast(sockaddr_in*)cur.ifa_netmask).sin_addr.s_addr);
                pfx = countIpv4PrefixBits(maskHost);
            }
            outIps[ifName] ~= ipStr;
            outCidrs[ifName] ~= format("%s/%d", ipStr, pfx);
        }
    }
}

bool parseIpv4CidrHost(string cidrOrIp, out uint ipHost, out uint maskHost) pure nothrow {
    ipHost = 0;
    maskHost = 0xFFFFFFFFU;
    try {
        string clean = cidrOrIp.strip();
        if (clean.length == 0) return false;
        int pfx = 32;
        auto slash = clean.indexOf("/");
        string ipPart = clean;
        if (slash >= 0) {
            ipPart = clean[0 .. slash].strip();
            string pfxPart = clean[slash + 1 .. $].strip();
            if (pfxPart.length == 0) return false;
            pfx = to!int(pfxPart);
            if (pfx < 0 || pfx > 32) return false;
        }
        auto octs = ipPart.split(".");
        if (octs.length != 4) return false;
        uint acc = 0;
        foreach (o; octs) {
            if (o.length == 0) return false;
            int v = to!int(o);
            if (v < 0 || v > 255) return false;
            acc = (acc << 8) | cast(uint)v;
        }
        ipHost = acc;
        maskHost = (pfx == 0) ? 0U : (pfx >= 32 ? 0xFFFFFFFFU : (0xFFFFFFFFU << (32 - pfx)));
        return true;
    } catch (Exception) {
        return false;
    }
}

bool ipv4CidrsOverlap(string cidrA, string cidrB) pure nothrow {
    uint ipA = 0, maskA = 0, ipB = 0, maskB = 0;
    if (!parseIpv4CidrHost(cidrA, ipA, maskA)) return false;
    if (!parseIpv4CidrHost(cidrB, ipB, maskB)) return false;
    uint commonMask = maskA & maskB;
    return (ipA & commonMask) == (ipB & commonMask);
}

bool isReservedOrWanOverlappingCidr(string candidateCidr, const(string)[] activeWanCidrs) pure nothrow {
    if (ipv4CidrsOverlap(candidateCidr, "127.0.0.0/8")) return true;
    if (ipv4CidrsOverlap(candidateCidr, "10.77.0.0/24")) return true;
    foreach (wc; activeWanCidrs) {
        if (ipv4CidrsOverlap(candidateCidr, wc)) return true;
    }
    return false;
}

string[] detectActiveWanCidrs() {
    auto defRouteIfs = readDefaultRouteIfaces();
    string[][string] liveIps;
    string[][string] liveCidrs;
    collectLiveIpv4ByIface(liveIps, liveCidrs);
    string[] wanCidrs;
    foreach (ifn, _; defRouteIfs) {
        if (auto pCidrs = ifn in liveCidrs) {
            foreach (c; *pCidrs) wanCidrs ~= c;
        }
    }
    return wanCidrs;
}

bool isWanProtectedNic(string ifName, const(string)[] liveIps, const bool[string] defRouteIfs, const(string)[] activeWanCidrs = null) {
    if ((ifName in defRouteIfs) !is null) return true;
    const(string)[] wanList = activeWanCidrs.length > 0 ? activeWanCidrs : detectActiveWanCidrs();
    foreach (ip; liveIps) {
        string cand = ip.indexOf("/") >= 0 ? ip : (ip ~ "/24");
        if (isReservedOrWanOverlappingCidr(cand, wanList)) return true;
    }
    return false;
}

__gshared Mutex g_physical_nics_mutex;
__gshared NicRoleRecord[string] g_nic_role_records;
__gshared JSONValue g_cached_physical_nics_json;
__gshared ulong g_physical_nics_scan_ns = 0;

NicRoleRecord[] getConfiguredNicRoleRecordsSnapshot() nothrow {
    NicRoleRecord[] snap;
    try {
        if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
        synchronized (g_physical_nics_mutex) {
            foreach (k, v; g_nic_role_records) {
                snap ~= v;
            }
        }
    } catch (Throwable) {}
    return snap;
}

string getConfiguredNicRole(string ifName) {
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
    synchronized (g_physical_nics_mutex) {
        if (auto p = ifName in g_nic_role_records) {
            return normalizeNicPortRole(p.role);
        }
    }
    import storage.schema_migrate : g_nic_roles_json;
    try {
        if (g_nic_roles_json.strip().length > 1) {
            auto j = parseJSON(g_nic_roles_json);
            if (j.type == JSONType.object && ifName in j && j[ifName].type == JSONType.string) {
                return normalizeNicPortRole(j[ifName].str);
            }
        }
    } catch (Exception) {}
    return "UNASSIGNED";
}

bool isUnassignedPhysicalWiredNic(string ifName) nothrow {
    try {
        string clean = ifName.strip();
        if (clean.length == 0 || !isPhysicalWiredEthernetNic(clean)) return false;
        if (getConfiguredNicRole(clean) != "UNASSIGNED") return false;
        auto defIfs = readDefaultRouteIfaces();
        if ((clean in defIfs) !is null) return false;
        string[][string] liveIps;
        string[][string] liveCidrs;
        collectLiveIpv4ByIface(liveIps, liveCidrs);
        string[] ips = (clean in liveIps) ? liveIps[clean] : [];
        if (isWanProtectedNic(clean, ips, defIfs)) return false;
        return true;
    } catch (Throwable) {
        return false;
    }
}

private void writeNicRoleRowLocked(sqlite3* db, const ref NicRoleRecord rec) {
    if (db is null || rec.ifname.length == 0) return;
    sqlite3_stmt* st = null;
    enum string sql = `INSERT INTO nic_roles (ifname, role, ipv4_cidr, updated_at)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(ifname) DO UPDATE SET
            role = excluded.role,
            ipv4_cidr = excluded.ipv4_cidr,
            updated_at = excluded.updated_at;`;
    if (sqlite3_prepare_v2(db, sql.toStringz(), -1, &st, null) == SQLITE_OK) {
        scope(exit) sqlite3_finalize(st);
        sqlite3_bind_text(st, 1, rec.ifname.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 2, rec.role.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 3, rec.ipv4_cidr.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 4, rec.updated_at.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_step(st);
    }
}

private void syncLegacyNicRolesSysKvLocked(sqlite3* db, const NicRoleRecord[string] mapSnap) {
    import storage.schema_migrate : g_nic_roles_json, setSysKv;
    try {
        JSONValue j = parseJSON("{}");
        foreach (k, v; mapSnap) {
            j[k] = JSONValue(v.role);
        }
        g_nic_roles_json = j.toString();
        if (db !is null) {
            setSysKv(db, "nic_roles", g_nic_roles_json);
        }
    } catch (Exception) {}
}

/// Hydrates and auto-seeds physical NIC roles from SQLite `nic_roles` + live kernel interfaces.
/// Caller MUST hold `g_db_mutex` when `db !is null`.
void hydrateNicRolesFromDbLocked(sqlite3* db) {
    import storage.schema_migrate : execSql, colText, g_nic_roles_json;
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();

    NicRoleRecord[string] loaded;
    if (db !is null) {
        execSql(db, "CREATE TABLE IF NOT EXISTS nic_roles (ifname TEXT PRIMARY KEY, role TEXT NOT NULL DEFAULT 'UNASSIGNED', ipv4_cidr TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL DEFAULT '');");
        sqlite3_stmt* stmt = null;
        if (sqlite3_prepare_v2(db, "SELECT ifname, role, ipv4_cidr, updated_at FROM nic_roles;", -1, &stmt, null) == SQLITE_OK) {
            scope(exit) sqlite3_finalize(stmt);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                string ifn = colText(stmt, 0).strip();
                if (ifn.length == 0) continue;
                NicRoleRecord r;
                r.ifname     = ifn;
                r.role       = normalizeNicPortRole(colText(stmt, 1));
                r.ipv4_cidr  = colText(stmt, 2).strip();
                r.updated_at = colText(stmt, 3).strip();
                loaded[ifn]  = r;
            }
        }
    }

    // Migrate any legacy sys_kv.nic_roles entries (e.g. FIELD_IO_RAW -> DEDICATED_LOCAL_IO) not yet in nic_roles
    try {
        if (g_nic_roles_json.strip().length > 2) {
            auto lj = parseJSON(g_nic_roles_json);
            if (lj.type == JSONType.object) {
                foreach (ifn, rv; lj.object) {
                    if ((ifn in loaded) is null && rv.type == JSONType.string && isPhysicalWiredEthernetNic(ifn)) {
                        string nr = normalizeNicPortRole(rv.str);
                        if (nr == "DEDICATED_LOCAL_IO" || nr == "MACHINE_LAN") {
                            loaded[ifn] = NicRoleRecord(ifn, nr, "", nowTimeStr());
                        }
                    }
                }
            }
        }
    } catch (Exception) {}

    string[][string] liveIps;
    string[][string] liveCidrs;
    collectLiveIpv4ByIface(liveIps, liveCidrs);
    auto defRouteIfs = readDefaultRouteIfaces();
    string tsNow = nowTimeStr();

    try {
        if (exists("/sys/class/net")) {
            string[] names;
            foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
                string nm = baseName(de.name);
                if (isPhysicalWiredEthernetNic(nm)) names ~= nm;
            }
            import std.algorithm : sort;
            names.sort();
            foreach (nm; names) {
                string[] ipsForNic = (nm in liveIps) ? liveIps[nm] : [];
                string liveCidr = (nm in liveCidrs && liveCidrs[nm].length > 0) ? liveCidrs[nm][0] : "";
                bool wanLocked = isWanProtectedNic(nm, ipsForNic, defRouteIfs);

                if (wanLocked) {
                    auto prev = nm in loaded;
                    if (prev is null || prev.role != "WAN_UPLINK" || (liveCidr.length > 0 && prev.ipv4_cidr != liveCidr)) {
                        NicRoleRecord rec = NicRoleRecord(nm, "WAN_UPLINK", liveCidr, tsNow);
                        loaded[nm] = rec;
                        writeNicRoleRowLocked(db, rec);
                    }
                } else if (auto existing = nm in loaded) {
                    // Never allow a stale WAN_UPLINK tag to stay stuck on a non-uplink port unless explicitly WAN
                    if (existing.role == "DEDICATED_LOCAL_IO" && existing.ipv4_cidr.length == 0) {
                        existing.ipv4_cidr = liveCidr.length > 0 ? liveCidr : "192.168.77.1/24";
                        existing.updated_at = tsNow;
                        writeNicRoleRowLocked(db, *existing);
                    } else if (existing.role == "MACHINE_LAN" && existing.ipv4_cidr.length == 0) {
                        existing.ipv4_cidr = liveCidr.length > 0 ? liveCidr : "192.168.50.1/24";
                        existing.updated_at = tsNow;
                        writeNicRoleRowLocked(db, *existing);
                    }
                } else {
                    // Auto-seed newly discovered physical Ethernet NIC from its live subnet
                    string seededRole = "UNASSIGNED";
                    string seededCidr = "";
                    if (liveCidr.startsWith("192.168.77.") || liveCidr.startsWith("192.168.78.")) {
                        seededRole = "DEDICATED_LOCAL_IO";
                        seededCidr = liveCidr;
                    } else if (liveCidr.startsWith("192.168.50.")) {
                        seededRole = "MACHINE_LAN";
                        seededCidr = liveCidr;
                    }
                    NicRoleRecord rec = NicRoleRecord(nm, seededRole, seededCidr, tsNow);
                    loaded[nm] = rec;
                    writeNicRoleRowLocked(db, rec);
                }
            }
        }
    } catch (Exception) {}

    synchronized (g_physical_nics_mutex) {
        g_nic_role_records = loaded;
        g_physical_nics_scan_ns = 0;
    }
    syncLegacyNicRolesSysKvLocked(db, loaded);
}

/// Persists an explicit operator NIC role update. Caller MUST hold `g_db_mutex` when `db !is null`.
void upsertNicRoleRecordOnDbLocked(sqlite3* db, NicRoleRecord rec) {
    import storage.schema_migrate : execSql;
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
    rec.role = normalizeNicPortRole(rec.role);
    if (rec.updated_at.length == 0) rec.updated_at = nowTimeStr();

    if (db !is null) {
        execSql(db, "CREATE TABLE IF NOT EXISTS nic_roles (ifname TEXT PRIMARY KEY, role TEXT NOT NULL DEFAULT 'UNASSIGNED', ipv4_cidr TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL DEFAULT '');");
        writeNicRoleRowLocked(db, rec);
    }

    NicRoleRecord[string] snap;
    synchronized (g_physical_nics_mutex) {
        g_nic_role_records[rec.ifname] = rec;
        foreach (k, v; g_nic_role_records) snap[k] = v;
        g_physical_nics_scan_ns = 0;
    }
    syncLegacyNicRolesSysKvLocked(db, snap);
}

void invalidatePhysicalNicsCache() nothrow {
    try {
        if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
        synchronized (g_physical_nics_mutex) {
            g_physical_nics_scan_ns = 0;
        }
    } catch (Throwable) {}
}

private string ipv4FromCidr(string cidr) {
    string s = cidr.strip();
    auto sl = s.indexOf("/");
    return (sl > 0) ? s[0 .. sl].strip() : s;
}

private string ipv4Prefix24(string ipOrCidr) {
    string ip = ipv4FromCidr(ipOrCidr);
    auto parts = ip.split(".");
    if (parts.length == 4 && parts[0].length > 0 && parts[1].length > 0 && parts[2].length > 0 && parts[3].length > 0) {
        return parts[0] ~ "." ~ parts[1] ~ "." ~ parts[2] ~ ".";
    }
    return "";
}

private bool isManagedFieldbusIp(string ipOrCidr) {
    string ip = ipv4FromCidr(ipOrCidr);
    return ip.startsWith("192.168.77.") || ip.startsWith("192.168.78.") || ip.startsWith("192.168.50.");
}

private string resolveFieldbusScriptPath(string workspaceRoot) {
    enum string fhsLibexecPath = "/usr/lib/mech/mech-studio/scripts/setup_fieldbus_nic.sh";
    enum string isolatedLibexecPath = "/usr/local/libexec/mech-studio/setup_fieldbus_nic.sh";
    if (exists(fhsLibexecPath)) {
        return fhsLibexecPath;
    }
    if (exists(isolatedLibexecPath)) {
        return isolatedLibexecPath;
    }
    string[] candidates;
    if (workspaceRoot.length > 0) {
        candidates ~= buildPath(workspaceRoot, "scripts/setup_fieldbus_nic.sh");
    }
    candidates ~= "/opt/MechStudio/scripts/setup_fieldbus_nic.sh";
    candidates ~= "/opt/Mech-Studio/scripts/setup_fieldbus_nic.sh";
    foreach (c; candidates) {
        if (c.length > 0 && exists(c)) return c;
    }
    return isolatedLibexecPath;
}

private bool runFieldbusScriptCmd(string scriptPath, string[] scriptArgs, out string outTrim, out int exitStatus) {
    outTrim = "";
    exitStatus = -1;
    if (!exists(scriptPath)) {
        outTrim = "Fieldbus helper script not found at " ~ scriptPath;
        return false;
    }
    bool isRoot = (geteuid() == 0);
    // Invoke exact executable path (NEVER `sudo -n /bin/sh ...`) so `/etc/sudoers.d/mech-fieldbus-nic` matches strictly.
    string[] cmd = isRoot ? ([scriptPath] ~ scriptArgs) : (["sudo", "-n", scriptPath] ~ scriptArgs);
    try {
        auto res = execute(cmd);
        exitStatus = res.status;
        outTrim = res.output.strip();
        return (res.status == 0);
    } catch (Exception ex) {
        outTrim = ex.msg;
        return false;
    }
}

/// Restores persisted `DEDICATED_LOCAL_IO` / `MACHINE_LAN` OS IPv4 bindings on daemon startup after an OS reboot.
void restorePersistedFieldbusNicsAtStartup(string workspaceRoot) {
    try {
        string scriptPath = resolveFieldbusScriptPath(workspaceRoot);
        if (!exists(scriptPath)) return;

        auto recs = getConfiguredNicRoleRecordsSnapshot();
        if (recs.length == 0) return;

        string[][string] liveIps;
        string[][string] liveCidrs;
        collectLiveIpv4ByIface(liveIps, liveCidrs);
        auto defRouteIfs = readDefaultRouteIfaces();
        bool anyChanged = false;

        foreach (rec; recs) {
            string role = normalizeNicPortRole(rec.role);
            if (role != "DEDICATED_LOCAL_IO" && role != "MACHINE_LAN") continue;
            if (!isPhysicalWiredEthernetNic(rec.ifname)) continue;
            string[] curIps = (rec.ifname in liveIps) ? liveIps[rec.ifname] : [];
            if (isWanProtectedNic(rec.ifname, curIps, defRouteIfs)) continue;

            string expectedIp = ipv4FromCidr(rec.ipv4_cidr);
            if (expectedIp.length == 0) continue;
            bool bound = false;
            foreach (lip; curIps) {
                if (lip == expectedIp) { bound = true; break; }
            }
            if (!bound) {
                string outTrim;
                int code = 0;
                if (runFieldbusScriptCmd(scriptPath, [rec.ifname, rec.ipv4_cidr, role], outTrim, code)) {
                    anyChanged = true;
                }
            }
        }
        if (anyChanged) invalidatePhysicalNicsCache();
    } catch (Exception) {}
}

/// Authoritatively applies an Ethernet Port Role on the OS via `scripts/setup_fieldbus_nic.sh`,
/// tears down conflicting/duplicate fieldbus subnets on other non-WAN physical NICs first,
/// verifies live kernel `getifaddrs()` state, and persists to SQLite ONLY after OS verification passes.
bool applyNicRole(
    sqlite3* db,
    Mutex dbMutex,
    string workspaceRoot,
    string ifnameRaw,
    string requestedRole,
    string requestedCidr,
    out string appliedCidr,
    out string osOutput,
    out string errMsg
) {
    string ifname = ifnameRaw.strip();
    string role   = normalizeNicPortRole(requestedRole);
    appliedCidr   = requestedCidr.strip();
    osOutput      = "";
    errMsg        = "";

    if (!isPhysicalWiredEthernetNic(ifname)) {
        errMsg = format("Invalid or virtual/wireless interface '%s' (physical wired Ethernet NIC required)", ifname);
        return false;
    }

    string[][string] liveIps;
    string[][string] liveCidrs;
    collectLiveIpv4ByIface(liveIps, liveCidrs);
    auto defRouteIfs = readDefaultRouteIfaces();

    string[] curNicIps = (ifname in liveIps) ? liveIps[ifname] : [];
    string curLiveCidr = (ifname in liveCidrs && liveCidrs[ifname].length > 0) ? liveCidrs[ifname][0] : "";
    bool locked = isWanProtectedNic(ifname, curNicIps, defRouteIfs);

    if (locked && role != "WAN_UPLINK") {
        errMsg = format("Anti-Lockout Guard: Interface %s carries the active WAN / management uplink and is locked to WAN_UPLINK.", ifname);
        return false;
    }

    NicRoleRecord[string] roleSnap;
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
    synchronized (g_physical_nics_mutex) {
        foreach (k, v; g_nic_role_records) roleSnap[k] = v;
    }

    if (locked && role == "WAN_UPLINK") {
        appliedCidr = curLiveCidr.length > 0 ? curLiveCidr : appliedCidr;
        if (curNicIps.length == 0) {
            errMsg = format("WAN_UPLINK interface %s has no live OS IPv4 address.", ifname);
            return false;
        }
        NicRoleRecord rec = NicRoleRecord(ifname, "WAN_UPLINK", appliedCidr, nowTimeStr());
        if (dbMutex !is null) {
            synchronized (dbMutex) { upsertNicRoleRecordOnDbLocked(db, rec); }
        } else {
            upsertNicRoleRecordOnDbLocked(db, rec);
        }
        invalidatePhysicalNicsCache();
        return true;
    }

    if (role == "UNASSIGNED" || role == "WAN_UPLINK") {
        appliedCidr = "";
    } else if (role == "DEDICATED_LOCAL_IO") {
        if (appliedCidr.length == 0) {
            import hal.hal_mech_mini : hasOnlineAdoptedMechMiniOnIface;
            import hal.hal_mechlink : hasOnlineAdoptedMechLinkOnIface;
            bool targetCarrierUp = (readSysFileTrim(buildPath("/sys/class/net", ifname, "carrier"), "0") == "1");
            bool subnet77TakenElsewhere = false;
            foreach (otherIf, otherRec; roleSnap) {
                if (otherIf == ifname) continue;
                if (normalizeNicPortRole(otherRec.role) == "DEDICATED_LOCAL_IO" &&
                    otherRec.ipv4_cidr.startsWith("192.168.77.")) {
                    string[] otherLiveIps = (otherIf in liveIps) ? liveIps[otherIf] : [];
                    bool otherIsWan = isWanProtectedNic(otherIf, otherLiveIps, defRouteIfs);
                    bool otherNoCarrier = (readSysFileTrim(buildPath("/sys/class/net", otherIf, "carrier"), "0") == "0");
                    // Dead-Port .77.1/24 Reclamation: if target port is LINK UP and the port holding .77.1/24
                    // has NO CARRIER and zero online adopted boards, automatically reclaim primary 192.168.77.1/24!
                    if (targetCarrierUp && !otherIsWan && otherNoCarrier &&
                        !hasOnlineAdoptedMechMiniOnIface(otherIf) && !hasOnlineAdoptedMechLinkOnIface(otherIf)) {
                        continue;
                    }
                    subnet77TakenElsewhere = true;
                    break;
                }
            }
            appliedCidr = subnet77TakenElsewhere ? "192.168.78.1/24" : "192.168.77.1/24";
        }
    } else if (role == "MACHINE_LAN") {
        if (appliedCidr.length == 0) {
            string prev = (ifname in roleSnap) ? roleSnap[ifname].ipv4_cidr.strip() : "";
            appliedCidr = (prev.length > 0 && !prev.startsWith("192.168.77.") && !prev.startsWith("192.168.78."))
                ? prev
                : "192.168.50.1/24";
        }
    }

    if (role == "DEDICATED_LOCAL_IO" || role == "MACHINE_LAN") {
        bool validCidr = (appliedCidr.length >= 9 && appliedCidr.length <= 18 && appliedCidr.indexOf("/") > 0);
        foreach (char c; appliedCidr) {
            if (!((c >= '0' && c <= '9') || c == '.' || c == '/')) validCidr = false;
        }
        if (!validCidr || ipv4Prefix24(appliedCidr).length == 0) {
            errMsg = format("Invalid IPv4 CIDR '%s' for %s", appliedCidr, ifname);
            return false;
        }
        auto activeWanCidrs = detectActiveWanCidrs();
        if (isReservedOrWanOverlappingCidr(appliedCidr, activeWanCidrs)) {
            errMsg = format("Subnet %s conflicts with active WAN Uplink / WireGuard Mesh", appliedCidr);
            return false;
        }
    }

    string scriptPath = resolveFieldbusScriptPath(workspaceRoot);
    string targetIp = ipv4FromCidr(appliedCidr);
    string targetPrefix24 = ipv4Prefix24(appliedCidr);

    // Step 1: Tear down duplicate targetPrefix24 subnet or stale UNASSIGNED fieldbus IPs on other non-WAN wired NICs first
    if ((role == "DEDICATED_LOCAL_IO" || role == "MACHINE_LAN") && targetPrefix24.length > 0 && exists("/sys/class/net")) {
        foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
            string otherIf = baseName(de.name);
            if (otherIf == ifname || !isPhysicalWiredEthernetNic(otherIf)) continue;
            string[] otherLiveIps = (otherIf in liveIps) ? liveIps[otherIf] : [];
            if (isWanProtectedNic(otherIf, otherLiveIps, defRouteIfs)) continue;

            string otherDbRole = (otherIf in roleSnap) ? normalizeNicPortRole(roleSnap[otherIf].role) : "UNASSIGNED";
            string otherDbCidr = (otherIf in roleSnap) ? roleSnap[otherIf].ipv4_cidr.strip() : "";

            bool hasDuplicateSubnet = otherDbCidr.startsWith(targetPrefix24);
            bool hasStaleUnassignedIp = false;
            foreach (lip; otherLiveIps) {
                if (lip.startsWith(targetPrefix24)) hasDuplicateSubnet = true;
                if (otherDbRole == "UNASSIGNED" && isManagedFieldbusIp(lip)) hasStaleUnassignedIp = true;
            }

            if (hasDuplicateSubnet || hasStaleUnassignedIp) {
                string tdOut;
                int tdCode = 0;
                if (!runFieldbusScriptCmd(scriptPath, [otherIf, "--unassign"], tdOut, tdCode)) {
                    errMsg = format("Failed to tear down conflicting subnet %s0/24 on %s before assigning %s (exit %d): %s",
                                    targetPrefix24, otherIf, ifname, tdCode,
                                    tdOut.length ? tdOut : "sudo/permission error running setup_fieldbus_nic.sh");
                    invalidatePhysicalNicsCache();
                    return false;
                }
                if (tdOut.length > 0) {
                    osOutput = osOutput.length > 0 ? (osOutput ~ "\n" ~ tdOut) : tdOut;
                }
                if (hasDuplicateSubnet || otherDbRole == "UNASSIGNED") {
                    NicRoleRecord clearedRec = NicRoleRecord(otherIf, "UNASSIGNED", "", nowTimeStr());
                    if (dbMutex !is null) {
                        synchronized (dbMutex) { upsertNicRoleRecordOnDbLocked(db, clearedRec); }
                    } else {
                        upsertNicRoleRecordOnDbLocked(db, clearedRec);
                    }
                }
            }
        }
    }

    // Step 2: Run `setup_fieldbus_nic.sh` on `ifname`
    string[] scriptArgs = (role == "UNASSIGNED" || role == "WAN_UPLINK")
        ? [ifname, "--unassign"]
        : [ifname, appliedCidr, role];
    string stepOut;
    int stepCode = 0;
    if (!runFieldbusScriptCmd(scriptPath, scriptArgs, stepOut, stepCode)) {
        errMsg = format("Failed to apply role %s on %s (exit %d): %s",
                        role, ifname, stepCode,
                        stepOut.length ? stepOut : "permission denied running setup_fieldbus_nic.sh (verify /etc/sudoers.d/mech-fieldbus-nic)");
        invalidatePhysicalNicsCache();
        return false;
    }
    if (stepOut.length > 0) {
        osOutput = osOutput.length > 0 ? (osOutput ~ "\n" ~ stepOut) : stepOut;
    }

    // Step 3: Re-read live OS `getifaddrs()` (`collectLiveIpv4ByIface`) to hard-verify the IP change took effect
    bool verified = false;
    string[] observedIps;
    for (int attempt = 0; attempt < 6; attempt++) {
        if (attempt > 0) Thread.sleep(40.msecs);
        string[][string] afterIps;
        string[][string] afterCidrs;
        collectLiveIpv4ByIface(afterIps, afterCidrs);
        observedIps = (ifname in afterIps) ? afterIps[ifname] : [];

        if (role == "DEDICATED_LOCAL_IO" || role == "MACHINE_LAN") {
            foreach (lip; observedIps) {
                if (lip == targetIp) {
                    verified = true;
                    break;
                }
            }
        } else {
            bool anyFieldbusLeft = false;
            foreach (lip; observedIps) {
                if (isManagedFieldbusIp(lip)) {
                    anyFieldbusLeft = true;
                    break;
                }
            }
            verified = !anyFieldbusLeft;
        }
        if (verified) break;
    }

    if (!verified) {
        if (role == "DEDICATED_LOCAL_IO" || role == "MACHINE_LAN") {
            errMsg = format("OS IPv4 verification failed: %s is NOT bound on %s after setup_fieldbus_nic.sh (live IPs: [%s])",
                            targetIp, ifname, observedIps.join(", "));
        } else {
            errMsg = format("OS IPv4 teardown verification failed on %s: fieldbus IP still present [%s]",
                            ifname, observedIps.join(", "));
        }
        invalidatePhysicalNicsCache();
        return false;
    }

    // Step 4: Persist verified role to SQLite `nic_roles`
    NicRoleRecord finalRec = NicRoleRecord(ifname, role, appliedCidr, nowTimeStr());
    if (dbMutex !is null) {
        synchronized (dbMutex) { upsertNicRoleRecordOnDbLocked(db, finalRec); }
    } else {
        upsertNicRoleRecordOnDbLocked(db, finalRec);
    }
    invalidatePhysicalNicsCache();
    return true;
}

JSONValue enumeratePhysicalNicsJson(bool forceRefresh = false) {
    if (g_physical_nics_mutex is null) g_physical_nics_mutex = new Mutex();
    ulong nowNs = monotonicNs();
    if (!forceRefresh) {
        synchronized (g_physical_nics_mutex) {
            if (g_physical_nics_scan_ns > 0 && nowNs >= g_physical_nics_scan_ns &&
                (nowNs - g_physical_nics_scan_ns) < 5_000_000_000UL &&
                g_cached_physical_nics_json.type == JSONType.array) {
                return g_cached_physical_nics_json;
            }
        }
    }

    NicRoleRecord[string] roleSnap;
    synchronized (g_physical_nics_mutex) {
        foreach (k, v; g_nic_role_records) roleSnap[k] = v;
    }

    string[][string] nicIps;
    string[][string] nicCidrs;
    collectLiveIpv4ByIface(nicIps, nicCidrs);
    auto defRouteIfs = readDefaultRouteIfaces();

    JSONValue[] arr;
    try {
        if (exists("/sys/class/net")) {
            string[] names;
            foreach (de; dirEntries("/sys/class/net", SpanMode.shallow)) {
                string nm = baseName(de.name);
                if (isPhysicalWiredEthernetNic(nm)) names ~= nm;
            }
            import std.algorithm : sort;
            names.sort();
            foreach (name; names) {
                string sysDir  = buildPath("/sys/class/net", name);
                string mac     = readSysFileTrim(buildPath(sysDir, "address"), "none");
                string oper    = readSysFileTrim(buildPath(sysDir, "operstate"), "down").toLower();
                string carrier = readSysFileTrim(buildPath(sysDir, "carrier"), "0");
                string speedRaw = readSysFileTrim(buildPath(sysDir, "speed"), "");
                string speedLbl = (speedRaw.length > 0 && speedRaw != "-1") ? (speedRaw ~ " Mbps") : "";
                bool linkUp    = (carrier == "1" || oper == "up");
                string state   = (oper == "up" || (oper == "unknown" && carrier == "1")) ? "up" : "down";

                string ipv4 = "";
                string liveCidr = "";
                JSONValue[] ipsJ;
                string[] liveIpList;
                if (auto p = name in nicIps) {
                    liveIpList = *p;
                    if (liveIpList.length > 0) ipv4 = liveIpList[0];
                    foreach (ip; liveIpList) ipsJ ~= JSONValue(ip);
                }
                if (auto pc = name in nicCidrs) {
                    if ((*pc).length > 0) liveCidr = (*pc)[0];
                }

                bool locked = isWanProtectedNic(name, liveIpList, defRouteIfs);
                string role = "UNASSIGNED";
                string cfgCidr = "";
                string updatedAt = "";

                if (auto rec = name in roleSnap) {
                    role      = normalizeNicPortRole(rec.role);
                    cfgCidr   = rec.ipv4_cidr;
                    updatedAt = rec.updated_at;
                } else if (liveCidr.startsWith("192.168.77.") || liveCidr.startsWith("192.168.78.")) {
                    role    = "DEDICATED_LOCAL_IO";
                    cfgCidr = liveCidr;
                } else if (liveCidr.startsWith("192.168.50.")) {
                    role    = "MACHINE_LAN";
                    cfgCidr = liveCidr;
                }

                if (locked) {
                    role = "WAN_UPLINK";
                    if (liveCidr.length > 0) cfgCidr = liveCidr;
                } else if (role == "UNASSIGNED") {
                    cfgCidr = "";
                } else if (cfgCidr.length == 0) {
                    cfgCidr = liveCidr.length > 0
                        ? liveCidr
                        : (role == "DEDICATED_LOCAL_IO" ? "192.168.77.1/24" : "192.168.50.1/24");
                }

                uint ifIdx = if_nametoindex(name.toStringz());
                string expectedIp = ipv4FromCidr(cfgCidr);
                bool osIpBound = true;
                if (role == "DEDICATED_LOCAL_IO" || role == "MACHINE_LAN") {
                    osIpBound = false;
                    if (expectedIp.length > 0) {
                        foreach (lip; liveIpList) {
                            if (lip == expectedIp) { osIpBound = true; break; }
                        }
                    }
                } else if (role == "WAN_UPLINK") {
                    osIpBound = (liveIpList.length > 0);
                }

                JSONValue item = parseJSON("{}");
                item["ifname"]      = JSONValue(name);
                item["name"]        = JSONValue(name);
                item["iface"]       = JSONValue(name);
                item["ifindex"]     = JSONValue(cast(long)ifIdx);
                item["role"]        = JSONValue(role);
                item["locked"]      = JSONValue(locked);
                item["ipv4_cidr"]   = JSONValue(cfgCidr);
                item["expected_ip"] = JSONValue(expectedIp);
                item["os_ip_bound"] = JSONValue(osIpBound);
                item["live_cidr"]   = JSONValue(liveCidr);
                item["ipv4"]        = JSONValue(ipv4);
                item["ips"]         = JSONValue(ipsJ);
                item["mac"]         = JSONValue(mac);
                item["operstate"]   = JSONValue(oper);
                item["carrier"]     = JSONValue(carrier == "1" ? 1 : 0);
                item["link_up"]     = JSONValue(linkUp);
                item["state"]       = JSONValue(state);
                item["speed"]       = JSONValue(speedLbl);
                item["updated_at"]  = JSONValue(updatedAt);
                arr ~= item;
            }
        }
    } catch (Exception) {}
    JSONValue res = JSONValue(arr);
    synchronized (g_physical_nics_mutex) {
        g_cached_physical_nics_json = res;
        g_physical_nics_scan_ns = nowNs;
    }
    return res;
}

void refreshFieldIoRawIfIndicesCache() nothrow {
    import storage.schema_migrate : g_nic_roles_json;
    try {
        int cnt = 0;
        int[16] tmp;
        bool[int] seenIdx;

        if (g_physical_nics_mutex !is null) {
            synchronized (g_physical_nics_mutex) {
                foreach (ifName, rec; g_nic_role_records) {
                    if (rec.role == "DEDICATED_LOCAL_IO" || rec.role == "FIELD_IO_RAW") {
                        uint idx = if_nametoindex(ifName.strip().toStringz());
                        if (idx > 0 && cnt < 16 && (cast(int)idx in seenIdx) is null) {
                            seenIdx[cast(int)idx] = true;
                            tmp[cnt++] = cast(int)idx;
                        }
                    }
                }
            }
        }

        string raw = g_nic_roles_json;
        if (raw.length > 2 && (raw.indexOf("FIELD_IO_RAW") >= 0 || raw.indexOf("DEDICATED_LOCAL_IO") >= 0)) {
            auto j = parseJSON(raw);
            if (j.type == JSONType.object) {
                foreach (ifName, roleVal; j.object) {
                    if (roleVal.type == JSONType.string) {
                        string ru = roleVal.str.strip().toUpper();
                        if (ru == "FIELD_IO_RAW" || ru == "DEDICATED_LOCAL_IO") {
                            uint idx = if_nametoindex(ifName.strip().toStringz());
                            if (idx > 0 && cnt < 16 && (cast(int)idx in seenIdx) is null) {
                                seenIdx[cast(int)idx] = true;
                                tmp[cnt++] = cast(int)idx;
                            }
                        }
                    }
                }
            }
        }
        atomicStore(g_field_io_raw_ifcount, 0);
        for (int i = 0; i < cnt; i++) {
            g_field_io_raw_ifindices[i] = tmp[i];
        }
        atomicStore(g_field_io_raw_ifcount, cnt);
    } catch (Throwable) {
        atomicStore(g_field_io_raw_ifcount, 0);
    }
}

bool isAcceptedSocketOnFieldIoRaw(int sockFd, string fallbackLocalIp = "") nothrow {
    if (sockFd < 0) return false;
    try {
        if (atomicLoad(g_field_io_raw_ifcount) > 0) {
            ubyte[64] optBuf;
            socklen_t optLen = cast(socklen_t)optBuf.length;
            if (getsockopt(sockFd, LINUX_IPPROTO_IP, LINUX_IP_PKTOPTIONS, optBuf.ptr, &optLen) == 0 && optLen > 0) {
                int ifIdx = extractPktInfoIfIndexFromCmsg(optBuf.ptr, cast(size_t)optLen);
                if (ifIdx > 0 && isFieldIoRawIfIndex(ifIdx)) {
                    return true;
                }
            }
        }
        if (fallbackLocalIp.length > 0 && isLocalIpFieldIoRaw(fallbackLocalIp)) {
            return true;
        }
    } catch (Throwable) {}
    return false;
}

bool isLocalIpFieldIoRaw(string localIp) {
    string cleanIp = localIp.strip();
    if (cleanIp.length == 0 || cleanIp == "127.0.0.1" || cleanIp == "::1" || cleanIp.startsWith("10.77.0.")) {
        return false;
    }
    if (atomicLoad(g_field_io_raw_ifcount) <= 0) {
        return false;
    }
    if (cleanIp.startsWith("::ffff:")) cleanIp = cleanIp[7 .. $];
    try {
        auto nics = enumeratePhysicalNicsJson(false);
        if (nics.type == JSONType.array) {
            foreach (n; nics.array) {
                if (n.type != JSONType.object) continue;
                string role = ("role" in n && n["role"].type == JSONType.string) ? n["role"].str : "UNASSIGNED";
                if (role != "DEDICATED_LOCAL_IO" && role != "FIELD_IO_RAW") continue;
                if ("ipv4" in n && n["ipv4"].type == JSONType.string && n["ipv4"].str == cleanIp) return true;
                if ("ips" in n && n["ips"].type == JSONType.array) {
                    foreach (ipEl; n["ips"].array) {
                        if (ipEl.type == JSONType.string && ipEl.str == cleanIp) return true;
                    }
                }
            }
        }
    } catch (Exception) {}
    return false;
}

