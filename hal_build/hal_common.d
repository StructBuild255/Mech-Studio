module hal_common;

// =============================================================================
// MECH STUDIO — SHARED PLUGGABLE BOARD HAL POSIX HELPERS (hal_build/hal_common.d)
// Zero-allocation (@nogc nothrow) POSIX termios UART, sysfs, <linux/gpio.h>
// character-device GPIO, and Linux SocketCAN (AF_CAN=29) primitives shared by
// standalone board cartridges in hal_build/*.d (`ldc2 -shared -I=hal_build`).
// =============================================================================

import core.sys.posix.unistd : read, write, close, ssize_t;
import core.sys.posix.fcntl : open, fcntl, O_RDONLY, O_WRONLY, O_RDWR, O_NOCTTY, O_NONBLOCK, F_GETFD, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.termios;
import core.sys.posix.sys.socket : socket, bind, sockaddr, SOCK_RAW;

version (CRuntime_Musl) {
    static if (!__traits(compiles, &tcgetattr)) {
        extern(C) nothrow @nogc {
            int tcgetattr(int, termios*);
            int tcsetattr(int, int, const scope termios*);
            int tcdrain(int);
            int tcflush(int, int);
            int cfsetispeed(termios*, speed_t);
            int cfsetospeed(termios*, speed_t);
        }
    }
}
import core.stdc.string : memset, memcpy, strlen, strncpy;
import core.stdc.stdlib : strtol;

enum int HIGH = 1;
enum int LOW  = 0;
enum int ON   = 1;
enum int OFF  = 0;

enum int O_CLOEXEC_LINUX    = 0x80000;
enum int SOCK_CLOEXEC_LINUX = 0x80000;

// Extended Linux <bits/termios-baud.h> constants
enum speed_t HAL_B57600  = 0x1001;
enum speed_t HAL_B115200 = 0x1002;
enum speed_t HAL_B230400 = 0x1003;
enum speed_t HAL_B460800 = 0x1004;
enum speed_t HAL_B921600 = 0x1007;

pragma(inline, true)
void halSetCloexec(int fd) nothrow @nogc {
    if (fd < 0) return;
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl >= 0) fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
}

// -----------------------------------------------------------------------------
// 1. Non-Blocking Sysfs Integer / String Helpers
// -----------------------------------------------------------------------------
long halReadSysfsLong(const(char)* path, long fallback) nothrow @nogc {
    if (path is null) return fallback;
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC_LINUX);
    if (fd < 0) return fallback;
    char[64] buf = 0;
    ssize_t n = read(fd, buf.ptr, buf.length - 1);
    close(fd);
    if (n <= 0) return fallback;
    buf[cast(size_t)n] = 0;
    char* endPtr = null;
    long v = strtol(buf.ptr, &endPtr, 10);
    if (endPtr == buf.ptr) return fallback;
    return v;
}

bool halWriteSysfsStr(const(char)* path, const(char)* val) nothrow @nogc {
    if (path is null || val is null) return false;
    int fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC_LINUX);
    if (fd < 0) return false;
    size_t len = strlen(val);
    ssize_t n = write(fd, val, len);
    close(fd);
    return n == cast(ssize_t)len;
}

// -----------------------------------------------------------------------------
// 2. Persistent Non-Blocking POSIX termios 8N1 UART Helper
// -----------------------------------------------------------------------------
speed_t halBaudToSpeed(int baud) nothrow @nogc {
    switch (baud) {
        case 9600:   return B9600;
        case 19200:  return B19200;
        case 38400:  return B38400;
        case 57600:  return HAL_B57600;
        case 115200: return HAL_B115200;
        case 230400: return HAL_B230400;
        case 460800: return HAL_B460800;
        case 921600: return HAL_B921600;
        default:     return HAL_B115200;
    }
}

int halOpenUart8N1(const(char)* devPath, int baud = 115200) nothrow @nogc {
    if (devPath is null) return -1;
    int fd = open(devPath, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC_LINUX);
    if (fd < 0) return -1;
    halSetCloexec(fd);

    termios tio;
    memset(&tio, 0, termios.sizeof);
    tcgetattr(fd, &tio);

    speed_t spd = halBaudToSpeed(baud);
    cfsetispeed(&tio, spd);
    cfsetospeed(&tio, spd);

    tio.c_cflag = (tio.c_cflag & ~CSIZE) | CS8 | CLOCAL | CREAD;
    tio.c_cflag &= ~(PARENB | PARODD | CSTOPB | HUPCL);
    tio.c_iflag = IGNPAR;
    tio.c_oflag = 0;
    tio.c_lflag = 0;
    tcflush(fd, TCIFLUSH);
    tcsetattr(fd, TCSANOW, &tio);
    return fd;
}

struct PosixSerialPort {
    int       fd = -1;
    char[64]  devPath;
    int       baudRate = 115200;
    char[512] rxBuf;
    int       rxLen = 0;

    bool openPort(const(char)* path, int baud = 115200) nothrow @nogc {
        if (fd >= 0) return true;
        fd = halOpenUart8N1(path, baud);
        if (fd < 0) return false;
        baudRate = baud;
        return true;
    }

    void closePort() nothrow @nogc {
        if (fd >= 0) {
            close(fd);
            fd = -1;
        }
        rxLen = 0;
    }

    int sendRaw(const(char)* data, size_t len) nothrow @nogc {
        if (fd < 0 || data is null || len == 0) return -1;
        return cast(int)write(fd, data, len);
    }

    int pollRx(char* outBuf, int maxLen) nothrow @nogc {
        if (fd < 0 || outBuf is null || maxLen <= 1) return 0;
        ssize_t n = read(fd, outBuf, cast(size_t)(maxLen - 1));
        if (n <= 0) {
            outBuf[0] = 0;
            return 0;
        }
        outBuf[n] = 0;
        return cast(int)n;
    }
}

// -----------------------------------------------------------------------------
// 3. Linux <linux/gpio.h> Character Device GPIO ABI
// -----------------------------------------------------------------------------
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

enum uint GPIOHANDLE_REQUEST_INPUT          = (1U << 0);
enum uint GPIOHANDLE_REQUEST_OUTPUT         = (1U << 1);
enum uint GPIOHANDLE_REQUEST_BIAS_PULL_UP   = (1U << 5);
enum uint GPIOHANDLE_REQUEST_BIAS_PULL_DOWN = (1U << 6);
enum uint GPIOHANDLE_REQUEST_BIAS_DISABLE   = (1U << 7);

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

int halGpioGetValues(int lineFd, ref LinuxGpioHandleData hdata) nothrow @nogc {
    if (lineFd < 0) return -1;
    int rc = ioctl(lineFd, GPIOHANDLE_GET_LINE_VALUES_IOCTL, &hdata);
    if (rc < 0) rc = ioctl(lineFd, GPIOHANDLE_GET_LINE_VALUES_SHORT, &hdata);
    return rc;
}

int halGpioSetValues(int lineFd, ref LinuxGpioHandleData hdata) nothrow @nogc {
    if (lineFd < 0) return -1;
    int rc = ioctl(lineFd, GPIOHANDLE_SET_LINE_VALUES_IOCTL, &hdata);
    if (rc < 0) rc = ioctl(lineFd, GPIOHANDLE_SET_LINE_VALUES_SHORT, &hdata);
    return rc;
}

// -----------------------------------------------------------------------------
// 4. Native Linux SocketCAN (AF_CAN = 29) Primitives
// -----------------------------------------------------------------------------
enum int  AF_CAN_LINUX       = 29;
enum int  PF_CAN_LINUX       = 29;
enum int  CAN_RAW_PROTO      = 1;
enum uint SIOCGIFINDEX_IOCTL = 0x8933;
enum uint CAN_EFF_FLAG       = 0x80000000U;
enum uint CAN_EFF_MASK       = 0x1FFFFFFFU;

struct CanFrameRaw {
    uint     can_id;
    ubyte    can_dlc;
    ubyte    __pad;
    ubyte    __res0;
    ubyte    __res1;
    ubyte[8] data;
}

struct SockAddrCan {
    ushort can_family;
    int    can_ifindex;
    uint   rx_id;
    uint   tx_id;
}

struct IfReqCan {
    char[16]  ifr_name;
    int       ifr_ifindex;
    ubyte[20] __pad;
}

int halCanOpenRaw(const(char)* ifName) nothrow @nogc {
    if (ifName is null) return -1;
    int s = socket(PF_CAN_LINUX, SOCK_RAW | SOCK_CLOEXEC_LINUX, CAN_RAW_PROTO);
    if (s < 0) return -1;
    halSetCloexec(s);

    IfReqCan ifr;
    memset(&ifr, 0, ifr.sizeof);
    strncpy(ifr.ifr_name.ptr, ifName, 15);
    if (ioctl(s, SIOCGIFINDEX_IOCTL, &ifr) < 0) {
        close(s);
        return -1;
    }

    int flags = fcntl(s, F_GETFL, 0);
    if (flags >= 0) fcntl(s, F_SETFL, flags | O_NONBLOCK);

    SockAddrCan addr;
    memset(&addr, 0, addr.sizeof);
    addr.can_family  = AF_CAN_LINUX;
    addr.can_ifindex = ifr.ifr_ifindex;
    if (bind(s, cast(sockaddr*)&addr, addr.sizeof) < 0) {
        close(s);
        return -1;
    }
    return s;
}
