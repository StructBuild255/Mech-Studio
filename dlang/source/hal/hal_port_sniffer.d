module hal.hal_port_sniffer;

/*
 * ============================================================================
 * Live Port Debugger & Wire Sniffer (`hal_port_sniffer.d`)
 * ============================================================================
 * Zero-allocation (@nogc nothrow hot-path) pre-allocated RAM ring buffer for
 * inspecting raw Serial (RS-232/422/485/USB-CDC) and UDP (:12077 MechLink tap
 * or arbitrary UDP port) frames in real time with side-by-side HEX + ASCII and
 * +Δms inter-frame gap timing. Consumes zero CPU/disk when stopped.
 * ============================================================================
 */

import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, dur;
import core.stdc.string : memcpy, memset, strlen;
import core.stdc.stdio : snprintf;
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR;
import core.sys.posix.unistd : posixClose = close, posixRead = read, posixWrite = write;
import core.sys.posix.fcntl : open, fcntl, O_RDWR, O_NOCTTY, O_NONBLOCK, F_GETFD, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL;
import core.sys.posix.poll : pollfd, poll, POLLIN;
import core.sys.posix.termios;
import core.sys.posix.sys.socket;
import core.sys.posix.netinet.in_;
import core.sys.posix.arpa.inet : inet_addr, inet_ntoa;

import std.conv : to;
import std.format : format;
import std.json;
import std.string : strip, toUpper, toLower, startsWith, indexOf, toStringz, fromStringz;

import hal.mechlink_proto;

enum size_t SNIFFER_RING_CAP   = 256;
enum size_t SNIFFER_MAX_BYTES  = 512;

enum ubyte SNIFFER_MODE_NONE        = 0;
enum ubyte SNIFFER_MODE_SERIAL      = 1;
enum ubyte SNIFFER_MODE_UDP_12077   = 2;
enum ubyte SNIFFER_MODE_UDP_SOCKET  = 3;

struct SnifferFrame {
    ulong     seq;
    ulong     mono_ns;
    double    delta_ms;
    ubyte     is_tx;         // 0 = RX, 1 = TX
    ushort    raw_len;       // Original packet/chunk length
    ushort    cap_len;       // Captured bytes (<= SNIFFER_MAX_BYTES)
    char[40]  peer;
    char[32]  note;
    ubyte[SNIFFER_MAX_BYTES] data;
}

private __gshared Mutex         g_sniffer_mutex;
private __gshared Mutex         g_sniffer_ctrl_mutex;
private __gshared shared(bool)  g_sniffer_active    = false;
private __gshared shared(ubyte) g_sniffer_mode      = SNIFFER_MODE_NONE;
private __gshared int          g_sniffer_fd        = -1;
private __gshared Thread       g_sniffer_thread    = null;

private __gshared string       g_sniffer_target    = "";
private __gshared char[128]    g_sniffer_serial_c  = 0;
private __gshared int          g_sniffer_baud      = 115200;
private __gshared string       g_sniffer_framing   = "8N1";
private __gshared ushort       g_sniffer_udp_port  = 0;

private __gshared SnifferFrame[SNIFFER_RING_CAP] g_sniffer_ring;
private __gshared size_t       g_sniffer_head      = 0;
private __gshared size_t       g_sniffer_count     = 0;
private __gshared ulong        g_sniffer_next_seq  = 1;
private __gshared ulong        g_sniffer_last_ns   = 0;
private __gshared ulong        g_sniffer_rx_frames = 0;
private __gshared ulong        g_sniffer_tx_frames = 0;
private __gshared ulong        g_sniffer_rx_bytes  = 0;
private __gshared ulong        g_sniffer_tx_bytes  = 0;

void ensurePortSnifferMutex() nothrow {
    if (g_sniffer_mutex is null || g_sniffer_ctrl_mutex is null) {
        try {
            synchronized {
                if (g_sniffer_mutex is null) g_sniffer_mutex = new Mutex();
                if (g_sniffer_ctrl_mutex is null) g_sniffer_ctrl_mutex = new Mutex();
            }
        } catch (Throwable) {}
    }
}

bool isPortSnifferHoldingSerialC(const(char)* path) nothrow @nogc {
    if (path is null || path[0] == 0) return false;
    if (!atomicLoad(g_sniffer_active) || atomicLoad(g_sniffer_mode) != SNIFFER_MODE_SERIAL) return false;
    size_t sl = strlen(g_sniffer_serial_c.ptr);
    if (sl == 0 || strlen(path) != sl) return false;
    for (size_t i = 0; i < sl; i++) {
        if (g_sniffer_serial_c[i] != path[i]) return false;
    }
    return true;
}

private ulong snifferNowMonoNs() nothrow @nogc {
    return cast(ulong)MonoTime.currTime.ticks * 1_000_000_000UL / cast(ulong)MonoTime.ticksPerSecond;
}

private void copyCSliceFixed(char[] dst, const(char)[] src) pure nothrow @nogc {
    foreach (ref c; dst) c = '\0';
    if (dst.length == 0 || src.length == 0) return;
    size_t n = src.length < (dst.length - 1) ? src.length : (dst.length - 1);
    for (size_t i = 0; i < n; i++) dst[i] = src[i];
}

private const(char)[] decodeWireNote(const(ubyte)[] raw) nothrow @nogc {
    if (raw.length >= 4 && raw[0] == 0x4D && raw[1] == 0x4C && raw[2] == 1) {
        switch (raw[3]) {
            case ML_OP_HELLO:          return "ML HELLO";
            case ML_OP_WHOAMI_REQ:     return "ML WHOAMI_REQ";
            case ML_OP_MANIFEST_REQ:   return "ML MANIFEST_REQ";
            case ML_OP_MANIFEST_RESP:  return "ML MANIFEST_RESP";
            case ML_OP_ASSIGN_IP:      return "ML ASSIGN_IP";
            case ML_OP_ASSIGN_IP_ACK:  return "ML ASSIGN_IP_ACK";
            case ML_OP_CONFIGURE:      return "ML CONFIGURE";
            case ML_OP_CONFIGURE_ACK:  return "ML CONFIGURE_ACK";
            case ML_OP_CYCLE_OUT:      return "ML CYCLE_OUT";
            case ML_OP_CYCLE_IN:       return "ML CYCLE_IN";
            case ML_OP_SAFE_OFF:       return "ML SAFE_OFF";
            case ML_OP_SAFE_OFF_ACK:   return "ML SAFE_OFF_ACK";
            case ML_OP_RPC_CALL:       return "ML RPC_CALL";
            case ML_OP_RPC_RESP:       return "ML RPC_RESP";
            case ML_OP_BURST_CHUNK:    return "ML BURST_CHUNK";
            default:                   return "ML FRAME";
        }
    }
    if (raw.length >= 4 && raw[0] == 0x4D && raw[1] == 0x4D && raw[2] == 1) {
        switch (raw[3]) {
            case 0x01: return "MM HELLO";
            case 0x02: return "MM WHOAMI_REQ";
            case 0x03: return "MM WHOAMI_ACK";
            case 0x04: return "MM PIN_CONFIG";
            case 0x05: return "MM PIN_CFG_ACK";
            case 0x06: return "MM IO_EXCHANGE";
            case 0x07: return "MM IO_ACK";
            case 0x08: return "MM SAFE_OFF";
            case 0x09: return "MM SAFE_OFF_ACK";
            case 0x0A: return "MM ASSIGN_IP";
            default:   return "MM FRAME";
        }
    }
    return "";
}

/// Zero-allocation (@nogc nothrow) ring-buffer append. Must hold `g_sniffer_mutex`.
private void appendFrameLocked(
    bool isTx,
    const(ubyte)[] bytes,
    const(char)[] peerStr,
    const(char)[] noteStr
) nothrow @nogc {
    ulong nowNs = snifferNowMonoNs();
    double dMs  = 0.0;
    if (g_sniffer_last_ns > 0 && nowNs >= g_sniffer_last_ns) {
        dMs = cast(double)(nowNs - g_sniffer_last_ns) / 1_000_000.0;
    }
    g_sniffer_last_ns = nowNs;

    size_t idx = g_sniffer_head;
    g_sniffer_head = (g_sniffer_head + 1) % SNIFFER_RING_CAP;
    if (g_sniffer_count < SNIFFER_RING_CAP) g_sniffer_count++;

    auto slot = &g_sniffer_ring[idx];
    slot.seq      = g_sniffer_next_seq++;
    slot.mono_ns  = nowNs;
    slot.delta_ms = dMs;
    slot.is_tx    = isTx ? 1 : 0;
    slot.raw_len  = cast(ushort)(bytes.length > 65535 ? 65535 : bytes.length);
    size_t cap    = bytes.length < SNIFFER_MAX_BYTES ? bytes.length : SNIFFER_MAX_BYTES;
    slot.cap_len  = cast(ushort)cap;
    if (cap > 0) {
        memcpy(slot.data.ptr, bytes.ptr, cap);
    }
    copyCSliceFixed(slot.peer[], peerStr);
    const(char)[] autoNote = noteStr.length > 0 ? noteStr : decodeWireNote(bytes);
    copyCSliceFixed(slot.note[], autoNote);

    if (isTx) {
        g_sniffer_tx_frames++;
        g_sniffer_tx_bytes += bytes.length;
    } else {
        g_sniffer_rx_frames++;
        g_sniffer_rx_bytes += bytes.length;
    }
}

/// Public zero-allocation tap called by `:12077` UDP transceiver when active.
void snifferTapUdp12077(
    bool isTx,
    const(ubyte)[] rawFrame,
    uint peerIpv4Be,
    ushort peerPort,
    const(char)[] ifName
) nothrow @nogc {
    if (!atomicLoad(g_sniffer_active)) return;
    if (atomicLoad(g_sniffer_mode) != SNIFFER_MODE_UDP_12077) return;
    if (g_sniffer_mutex is null || rawFrame.length == 0) return;

    ubyte[4] b;
    memcpy(b.ptr, &peerIpv4Be, 4);
    char[40] peerBuf = 0;
    if (ifName.length > 0) {
        int ilen = cast(int)(ifName.length > 12 ? 12 : ifName.length);
        snprintf(peerBuf.ptr, peerBuf.length, "%.*s %u.%u.%u.%u:%u",
                 ilen, ifName.ptr, cast(uint)b[0], cast(uint)b[1], cast(uint)b[2], cast(uint)b[3], cast(uint)peerPort);
    } else {
        snprintf(peerBuf.ptr, peerBuf.length, "%u.%u.%u.%u:%u",
                 cast(uint)b[0], cast(uint)b[1], cast(uint)b[2], cast(uint)b[3], cast(uint)peerPort);
    }
    size_t plen = strlen(peerBuf.ptr);

    g_sniffer_mutex.lock_nothrow();
    scope(exit) g_sniffer_mutex.unlock_nothrow();
    appendFrameLocked(isTx, rawFrame, peerBuf[0 .. plen], "");
}

/// Direct ring-buffer record helper (used by selftests and internal taps).
void snifferRecordFrameRaw(bool isTx, const(ubyte)[] bytes, const(char)[] peer, const(char)[] note = "") nothrow {
    ensurePortSnifferMutex();
    if (g_sniffer_mutex is null) return;
    g_sniffer_mutex.lock_nothrow();
    scope(exit) g_sniffer_mutex.unlock_nothrow();
    appendFrameLocked(isTx, bytes, peer, note);
}

private speed_t baudToLinuxSpeed(int baud) pure nothrow @nogc {
    // Linux asm-generic/termbits.h CBAUD constants
    switch (baud) {
        case 9600:   return cast(speed_t)0x0000000D; // B9600
        case 19200:  return cast(speed_t)0x0000000E; // B19200
        case 38400:  return cast(speed_t)0x0000000F; // B38400
        case 57600:  return cast(speed_t)0x00001001; // B57600
        case 230400: return cast(speed_t)0x00001003; // B230400
        case 460800: return cast(speed_t)0x00001004; // B460800
        case 921600: return cast(speed_t)0x00001007; // B921600
        default:     return cast(speed_t)0x00001002; // B115200
    }
}

private int openSnifferSerialPort(string path, int baud, string framing, out string errMsg) {
    errMsg = "";
    if (!path.startsWith("/dev/tty")) {
        errMsg = "Serial path must start with /dev/tty*";
        return -1;
    }
    import hal.hal_serial_modbus : isKarbonSmcSerialPath, isSerialPathReserved;
    if (isKarbonSmcSerialPath(path)) {
        errMsg = "Refusing to open internal OnLogic Karbon SMC port (" ~ path ~ ")";
        return -1;
    }
    if (isSerialPathReserved(path.toStringz(), -1)) {
        errMsg = "Serial port " ~ path ~ " is currently reserved by an active HAL driver";
        return -1;
    }

    int fd = open(path.toStringz(), O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) {
        errMsg = "Failed to open " ~ path ~ " (errno=" ~ to!string(errno) ~ ")";
        return -1;
    }

    int fdFlags = fcntl(fd, F_GETFD, 0);
    if (fdFlags >= 0) fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC);

    termios tio;
    memset(&tio, 0, tio.sizeof);
    if (tcgetattr(fd, &tio) == 0) {
        tio.c_iflag &= ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON | IXOFF | IXANY);
        tio.c_oflag &= ~OPOST;
        tio.c_lflag &= ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
        tio.c_cflag &= ~(CSIZE | PARENB | PARODD | CSTOPB | HUPCL);

        string fUp = framing.strip().toUpper();
        uint csize = CS8;
        if (fUp.startsWith("7")) csize = CS7;
        tio.c_cflag |= (csize | CREAD | CLOCAL);
        if (fUp.length >= 2) {
            if (fUp[1] == 'E') tio.c_cflag |= PARENB;
            else if (fUp[1] == 'O') tio.c_cflag |= (PARENB | PARODD);
        }
        if (fUp.length >= 3 && fUp[2] == '2') {
            tio.c_cflag |= CSTOPB;
        }

        speed_t spd = baudToLinuxSpeed(baud);
        cfsetispeed(&tio, spd);
        cfsetospeed(&tio, spd);
        tio.c_cc[VMIN]  = 0;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }
    return fd;
}

void stopPortSniffer() {
    ensurePortSnifferMutex();
    synchronized (g_sniffer_ctrl_mutex) {
        Thread thToJoin = null;
        synchronized (g_sniffer_mutex) {
            atomicStore(g_sniffer_active, false);
            thToJoin = g_sniffer_thread;
            g_sniffer_thread = null;
        }
        if (thToJoin !is null) {
            try { thToJoin.join(false); } catch (Throwable) {}
        }
        synchronized (g_sniffer_mutex) {
            if (g_sniffer_fd >= 0) {
                posixClose(g_sniffer_fd);
                g_sniffer_fd = -1;
            }
            g_sniffer_serial_c[0] = 0;
            atomicStore(g_sniffer_mode, SNIFFER_MODE_NONE);
        }
    }
}

void clearPortSniffer() {
    ensurePortSnifferMutex();
    synchronized (g_sniffer_mutex) {
        g_sniffer_head      = 0;
        g_sniffer_count     = 0;
        g_sniffer_last_ns   = 0;
        g_sniffer_rx_frames = 0;
        g_sniffer_tx_frames = 0;
        g_sniffer_rx_bytes  = 0;
        g_sniffer_tx_bytes  = 0;
    }
}

bool startPortSniffer(
    string modeStr,
    string targetPath,
    int baudRate,
    string framing,
    ushort udpPort,
    out string errMsg,
    bool resetBuffer = true
) {
    ensurePortSnifferMutex();
    synchronized (g_sniffer_ctrl_mutex) {
        bool wasRunning = false;
        synchronized (g_sniffer_mutex) {
            wasRunning = atomicLoad(g_sniffer_active) || g_sniffer_thread !is null || g_sniffer_fd >= 0;
        }
        if (wasRunning) stopPortSniffer();
        if (resetBuffer) clearPortSniffer();

        string m = modeStr.strip().toUpper();
        if (m == "UDP_12077" || m == "MECHLINK" || m == "UDP") {
            if (udpPort != 0 && udpPort != 12077) {
                errMsg = "UDP sniffer is restricted strictly to MechLink fieldbus port 12077";
                return false;
            }
            synchronized (g_sniffer_mutex) {
                g_sniffer_target   = "UDP :12077 (MechLink Wire Tap)";
                g_sniffer_udp_port = 12077;
                atomicStore(g_sniffer_mode, SNIFFER_MODE_UDP_12077);
                atomicStore(g_sniffer_active, true);
            }
            errMsg = "";
            return true;
        }

        // Default: SERIAL mode
        int cleanBaud = baudRate > 0 ? baudRate : 115200;
        string cleanFraming = framing.strip().length > 0 ? framing.strip().toUpper() : "8N1";
        int sfd = openSnifferSerialPort(targetPath.strip(), cleanBaud, cleanFraming, errMsg);
        if (sfd < 0) return false;

        string peerFixed = targetPath.strip();
        Thread sth;
        synchronized (g_sniffer_mutex) {
            if (atomicLoad(g_sniffer_active)) {
                posixClose(sfd);
                errMsg = "Port sniffer already running";
                return false;
            }
            g_sniffer_fd       = sfd;
            g_sniffer_target   = peerFixed;
            copyCSliceFixed(g_sniffer_serial_c[], peerFixed);
            g_sniffer_baud     = cleanBaud;
            g_sniffer_framing  = cleanFraming;
            g_sniffer_udp_port = 0;
            atomicStore(g_sniffer_mode, SNIFFER_MODE_SERIAL);
            atomicStore(g_sniffer_active, true);
            sth = new Thread({
                ubyte[SNIFFER_MAX_BYTES] accum;
                size_t accumLen = 0;
                ubyte[256] chunk;
                while (atomicLoad(g_sniffer_active)) {
                    int curFd = -1;
                    synchronized (g_sniffer_mutex) { curFd = g_sniffer_fd; }
                    if (curFd < 0) break;

                    pollfd pfd;
                    pfd.fd     = curFd;
                    pfd.events = POLLIN;
                    int waitMs = accumLen > 0 ? 4 : 25; // 4 ms inter-character silence flushes RTU/ASCII frame
                    int pr = poll(&pfd, 1, waitMs);
                    if (!atomicLoad(g_sniffer_active)) break;

                    if (pr > 0 && (pfd.revents & POLLIN) != 0) {
                        auto n = posixRead(curFd, chunk.ptr, chunk.length);
                        if (n > 0) {
                            size_t off = 0;
                            size_t got = cast(size_t)n;
                            while (off < got) {
                                size_t space = SNIFFER_MAX_BYTES - accumLen;
                                size_t copyN = (got - off) < space ? (got - off) : space;
                                memcpy(accum.ptr + accumLen, chunk.ptr + off, copyN);
                                accumLen += copyN;
                                off += copyN;
                                if (accumLen == SNIFFER_MAX_BYTES) {
                                    g_sniffer_mutex.lock_nothrow();
                                    appendFrameLocked(false, accum[0 .. accumLen], peerFixed, "SERIAL RX");
                                    g_sniffer_mutex.unlock_nothrow();
                                    accumLen = 0;
                                }
                            }
                        }
                    } else if (accumLen > 0) {
                        g_sniffer_mutex.lock_nothrow();
                        appendFrameLocked(false, accum[0 .. accumLen], peerFixed, "SERIAL RX");
                        g_sniffer_mutex.unlock_nothrow();
                        accumLen = 0;
                    }
                }
                if (accumLen > 0) {
                    g_sniffer_mutex.lock_nothrow();
                    appendFrameLocked(false, accum[0 .. accumLen], peerFixed, "SERIAL RX");
                    g_sniffer_mutex.unlock_nothrow();
                }
            });
            sth.isDaemon = true;
            g_sniffer_thread = sth;
        }
        sth.start();
        return true;
    }
}

private int hexNibble(char c) pure nothrow @nogc {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

bool parseSnifferPayload(string formatMode, string payload, out ubyte[] outBytes, out string errMsg) {
    outBytes = [];
    errMsg   = "";
    string fmt = formatMode.strip().toUpper();
    if (fmt == "HEX") {
        int hi = -1;
        foreach (char c; payload) {
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == ':' || c == '-') continue;
            int nib = hexNibble(c);
            if (nib < 0) {
                errMsg = "Invalid hex character in payload";
                return false;
            }
            if (hi < 0) {
                hi = nib;
            } else {
                outBytes ~= cast(ubyte)((hi << 4) | nib);
                hi = -1;
            }
        }
        if (hi >= 0) {
            errMsg = "Odd number of hex nibbles in payload";
            return false;
        }
        if (outBytes.length == 0) {
            errMsg = "Empty hex payload";
            return false;
        }
        return true;
    }

    // ASCII mode with \r, \n, \t, \xHH escape sequences
    for (size_t i = 0; i < payload.length; i++) {
        char c = payload[i];
        if (c == '\\' && i + 1 < payload.length) {
            char nx = payload[i + 1];
            if (nx == 'r') { outBytes ~= '\r'; i++; continue; }
            if (nx == 'n') { outBytes ~= '\n'; i++; continue; }
            if (nx == 't') { outBytes ~= '\t'; i++; continue; }
            if (nx == '\\') { outBytes ~= '\\'; i++; continue; }
            if ((nx == 'x' || nx == 'X') && i + 3 < payload.length) {
                int h1 = hexNibble(payload[i + 2]);
                int h2 = hexNibble(payload[i + 3]);
                if (h1 >= 0 && h2 >= 0) {
                    outBytes ~= cast(ubyte)((h1 << 4) | h2);
                    i += 3;
                    continue;
                }
            }
        }
        outBytes ~= cast(ubyte)c;
    }
    if (outBytes.length == 0) {
        errMsg = "Empty payload";
        return false;
    }
    return true;
}

bool sendPortSnifferTx(
    string formatMode,
    string payload,
    string destIp,
    ushort destPort,
    out string errMsg
) {
    ensurePortSnifferMutex();
    ubyte[] raw;
    if (!parseSnifferPayload(formatMode, payload, raw, errMsg)) return false;

    if (!atomicLoad(g_sniffer_active)) {
        errMsg = "Sniffer is not active; start sniffer first";
        return false;
    }

    ubyte mode = atomicLoad(g_sniffer_mode);
    if (mode == SNIFFER_MODE_SERIAL) {
        int fd = -1;
        string tgt;
        synchronized (g_sniffer_mutex) {
            fd  = g_sniffer_fd;
            tgt = g_sniffer_target;
        }
        if (fd < 0) {
            errMsg = "Serial port is not open";
            return false;
        }
        auto wr = posixWrite(fd, raw.ptr, raw.length);
        if (wr != cast(ptrdiff_t)raw.length) {
            errMsg = "Serial write failed";
            return false;
        }
        synchronized (g_sniffer_mutex) {
            appendFrameLocked(true, raw, tgt, "MANUAL TX");
        }
        return true;
    }

    if (mode == SNIFFER_MODE_UDP_SOCKET || mode == SNIFFER_MODE_UDP_12077) {
        import hal.hal_mech_mini : getDedicatedIoNicsSnapshot, sendMechLinkBroadcastOrUnicast;
        ushort dp = destPort > 0 ? destPort : 12077;
        if (dp != 12077) {
            errMsg = "Sniffer UDP transmit is restricted strictly to MechLink port 12077";
            return false;
        }
        auto nics = getDedicatedIoNicsSnapshot();
        if (nics.length == 0) {
            errMsg = "No active DEDICATED_LOCAL_IO interface available for :12077 TX";
            return false;
        }
        string dip = destIp.strip().length > 0 ? destIp.strip() : "255.255.255.255";
        if (dip != "255.255.255.255") {
            uint addrBe = inet_addr(dip.toStringz());
            if (addrBe == 0 || addrBe == 0xFFFFFFFFU) {
                errMsg = "Invalid target IPv4 address for fieldbus :12077 TX";
                return false;
            }
            uint hostOrd = ntohl(addrBe);
            ubyte firstOct = cast(ubyte)((hostOrd >> 24) & 0xFF);
            ubyte secondOct = cast(ubyte)((hostOrd >> 16) & 0xFF);
            ubyte thirdOct = cast(ubyte)((hostOrd >> 8) & 0xFF);
            if (firstOct == 127 || firstOct == 0 || firstOct >= 224 ||
                (firstOct == 169 && secondOct == 254) ||
                (firstOct == 10 && secondOct == 77 && thirdOct == 0)) {
                errMsg = "Target IP rejected: loopback, mesh, multicast, and link-local destinations are prohibited";
                return false;
            }
            bool matchedDedicatedSubnet = false;
            foreach (ref nic; nics) {
                if (nic.netmask_be != 0 && (addrBe & nic.netmask_be) == nic.subnet_be) {
                    if (addrBe == nic.host_ipv4_be) {
                        errMsg = "Target IP rejected: cannot inject packets to local host interface IP";
                        return false;
                    }
                    matchedDedicatedSubnet = true;
                    break;
                }
                if (nic.bcast_be != 0 && addrBe == nic.bcast_be) {
                    matchedDedicatedSubnet = true;
                    break;
                }
            }
            if (!matchedDedicatedSubnet) {
                errMsg = "Target IP is outside bound DEDICATED_LOCAL_IO subnet(s)";
                return false;
            }
        }
        if (!sendMechLinkBroadcastOrUnicast("", dip, 12077, raw)) {
            errMsg = "No active DEDICATED_LOCAL_IO interface available for :12077 TX";
            return false;
        }
        return true;
    }

    errMsg = "Unsupported sniffer mode";
    return false;
}

private void formatHexAndAscii(const(ubyte)[] data, out string hexOut, out string asciiOut) {
    static immutable char[16] HEX = "0123456789ABCDEF";
    char[] hbuf;
    char[] abuf;
    hbuf.reserve(data.length * 3);
    abuf.reserve(data.length);
    foreach (i, b; data) {
        if (i > 0) hbuf ~= ' ';
        hbuf ~= HEX[(b >> 4) & 0x0F];
        hbuf ~= HEX[b & 0x0F];
        abuf ~= (b >= 32 && b <= 126) ? cast(char)b : '.';
    }
    hexOut   = cast(string)hbuf;
    asciiOut = cast(string)abuf;
}

JSONValue readPortSnifferJson(ulong sinceSeq = 0) {
    ensurePortSnifferMutex();
    JSONValue r = parseJSON("{}");

    bool active = atomicLoad(g_sniffer_active);
    ubyte mode  = atomicLoad(g_sniffer_mode);
    string modeStr = "STOPPED";
    if (active) {
        if (mode == SNIFFER_MODE_SERIAL) modeStr = "SERIAL";
        else if (mode == SNIFFER_MODE_UDP_12077) modeStr = "UDP_12077";
        else if (mode == SNIFFER_MODE_UDP_SOCKET) modeStr = "UDP";
    }

    SnifferFrame[] snap;
    string tgt;
    int baud;
    string frm;
    ushort uport;
    ulong rxF, txF, rxB, txB, latestSeq;

    synchronized (g_sniffer_mutex) {
        tgt       = g_sniffer_target;
        baud      = g_sniffer_baud;
        frm       = g_sniffer_framing;
        uport     = g_sniffer_udp_port;
        rxF       = g_sniffer_rx_frames;
        txF       = g_sniffer_tx_frames;
        rxB       = g_sniffer_rx_bytes;
        txB       = g_sniffer_tx_bytes;
        latestSeq = g_sniffer_next_seq > 0 ? g_sniffer_next_seq - 1 : 0;

        if (g_sniffer_count > 0) {
            size_t oldest = (g_sniffer_head + SNIFFER_RING_CAP - g_sniffer_count) % SNIFFER_RING_CAP;
            for (size_t i = 0; i < g_sniffer_count; i++) {
                size_t idx = (oldest + i) % SNIFFER_RING_CAP;
                if (g_sniffer_ring[idx].seq > sinceSeq) {
                    snap ~= g_sniffer_ring[idx];
                }
            }
        }
    }

    r["ok"]         = JSONValue(true);
    r["active"]     = JSONValue(active);
    r["mode"]       = JSONValue(modeStr);
    r["target"]     = JSONValue(tgt);
    r["baud_rate"]  = JSONValue(baud);
    r["framing"]    = JSONValue(frm);
    r["udp_port"]   = JSONValue(cast(long)uport);
    r["rx_frames"]  = JSONValue(cast(long)rxF);
    r["tx_frames"]  = JSONValue(cast(long)txF);
    r["rx_bytes"]   = JSONValue(cast(long)rxB);
    r["tx_bytes"]   = JSONValue(cast(long)txB);
    r["latest_seq"] = JSONValue(cast(long)latestSeq);

    JSONValue[] framesArr;
    framesArr.reserve(snap.length);
    foreach (ref sf; snap) {
        string hexStr, ascStr;
        formatHexAndAscii(sf.data[0 .. sf.cap_len], hexStr, ascStr);
        JSONValue jf = parseJSON("{}");
        jf["seq"]      = JSONValue(cast(long)sf.seq);
        jf["dir"]      = JSONValue(sf.is_tx != 0 ? "TX" : "RX");
        jf["delta_ms"] = JSONValue(cast(long)(sf.delta_ms * 100.0 + 0.5) / 100.0);
        jf["len"]      = JSONValue(cast(long)sf.raw_len);
        jf["cap_len"]  = JSONValue(cast(long)sf.cap_len);
        jf["peer"]     = JSONValue(mlFixedStrToString(sf.peer[]));
        jf["note"]     = JSONValue(mlFixedStrToString(sf.note[]));
        jf["hex"]      = JSONValue(hexStr);
        jf["ascii"]    = JSONValue(ascStr);
        framesArr ~= jf;
    }
    r["frames"] = JSONValue(framesArr);
    return r;
}
