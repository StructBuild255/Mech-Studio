// @hal_profile: {"id":"ONLOGIC_KARBON_300","title":"OnLogic Karbon 300 Rugged Edge Computer (STM32 /dev/ttyACM0 • 8x DI / 4x DO • Dual DB9 • 3x GbE • CAN 2.0B)","di_count":8,"do_count":4,"ai_count":1,"ao_count":0,"sdk_snippets":[{"label":"analogRead(0) // Karbon VIN (9-36V)","code":"analogRead(0)","desc":"Read Karbon 300 DC Supply Voltage (9-36VDC)","group":"KARBON 300 POWER & IGNITION"},{"label":"digitalRead(6) // Ignition Sense","code":"digitalRead(6)","desc":"Read Karbon 300 Automotive Ignition Sense (DI_6)","group":"KARBON 300 POWER & IGNITION"}]}
module hal_Karbon_300;

import core.sys.posix.unistd : read, write, close, ssize_t;
import core.sys.posix.termios : tcdrain;
import core.stdc.string : memset, memcpy;
import core.stdc.stdio  : snprintf;
import hal_common;

alias String = string;

extern(C) int mech_get_karbon_mcu_fd() nothrow @nogc;

__gshared PosixSerialPort g_karbonMcu; // /dev/ttyACM0 (STM32 DIO / CAN)
__gshared PosixSerialPort g_serial0;   // /dev/ttyS0   (DB9 COM1)
__gshared PosixSerialPort g_serial1;   // /dev/ttyS1   (DB9 COM2)
__gshared PosixSerialPort g_usb0;      // /dev/ttyUSB0

__gshared ubyte g_karbonDiMask = 0x00;
__gshared ubyte g_karbonDoMask = 0x00;

private void parseKarbonDioToken(const(char)[] tok) nothrow @nogc {
    size_t s = 0;
    size_t e = tok.length;
    while (s < e && (tok[s] == ' ' || tok[s] == '\t' || tok[s] == '\r' || tok[s] == '\n' || tok[s] == '<' || tok[s] == '>' || tok[s] == '#')) s++;
    while (e > s && (tok[e - 1] == ' ' || tok[e - 1] == '\t' || tok[e - 1] == '\r' || tok[e - 1] == '\n' || tok[e - 1] == '<' || tok[e - 1] == '>' || tok[e - 1] == '#')) e--;
    const(char)[] clean = tok[s .. e];
    if (clean.length == 0) return;

    // 1. STM32 Karbon 8-bit binary DIO response: I3 I2 I1 I0 O3 O2 O1 O0
    if (clean.length == 8) {
        bool allBin = true;
        foreach (c; clean) {
            if (c != '0' && c != '1') { allBin = false; break; }
        }
        if (allBin) {
            ubyte nextMask = g_karbonDiMask & 0xF0;
            if (clean[3] == '1') nextMask |= 0x01; // DI_0
            if (clean[2] == '1') nextMask |= 0x02; // DI_1
            if (clean[1] == '1') nextMask |= 0x04; // DI_2
            if (clean[0] == '1') nextMask |= 0x08; // DI_3
            g_karbonDiMask = nextMask;
            return;
        }
    }

    // 2. 4-bit binary DI token: I3 I2 I1 I0
    if (clean.length == 4) {
        bool allBin4 = true;
        foreach (c; clean) {
            if (c != '0' && c != '1') { allBin4 = false; break; }
        }
        if (allBin4) {
            ubyte nextMask = g_karbonDiMask & 0xF0;
            if (clean[3] == '1') nextMask |= 0x01;
            if (clean[2] == '1') nextMask |= 0x02;
            if (clean[1] == '1') nextMask |= 0x04;
            if (clean[0] == '1') nextMask |= 0x08;
            g_karbonDiMask = nextMask;
            return;
        }
    }

    // 3. Hex bitmask token (0xHH)
    if (clean.length >= 3 && clean[0] == '0' && (clean[1] == 'x' || clean[1] == 'X')) {
        uint hv = 0;
        bool okHex = true;
        for (size_t i = 2; i < clean.length; i++) {
            char c = clean[i];
            uint d = 0;
            if (c >= '0' && c <= '9') d = cast(uint)(c - '0');
            else if (c >= 'a' && c <= 'f') d = cast(uint)(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') d = cast(uint)(c - 'A' + 10);
            else { okHex = false; break; }
            hv = (hv << 4) | d;
        }
        if (okHex) {
            g_karbonDiMask = cast(ubyte)(hv & 0xFF);
        }
    }
}

private void drainAndParseLocalKarbonRx() nothrow @nogc {
    if (g_karbonMcu.fd < 0) return;
    char[128] buf;
    int n = g_karbonMcu.pollRx(buf.ptr, cast(int)buf.sizeof);
    if (n <= 0) return;
    for (int i = 0; i < n; i++) {
        char c = buf[i];
        if (c == '\r' || c == '\n' || c == ' ' || c == '<' || c == '>') {
            if (g_karbonMcu.rxLen > 0) {
                parseKarbonDioToken(g_karbonMcu.rxBuf[0 .. cast(size_t)g_karbonMcu.rxLen]);
                g_karbonMcu.rxLen = 0;
            }
        } else if (g_karbonMcu.rxLen < cast(int)g_karbonMcu.rxBuf.length - 1) {
            g_karbonMcu.rxBuf[cast(size_t)g_karbonMcu.rxLen++] = c;
            if (g_karbonMcu.rxLen == 8) {
                bool is8 = true;
                for (int k = 0; k < 8; k++) {
                    char kc = g_karbonMcu.rxBuf[cast(size_t)k];
                    if (kc != '0' && kc != '1') { is8 = false; break; }
                }
                if (is8) {
                    parseKarbonDioToken(g_karbonMcu.rxBuf[0 .. 8]);
                    g_karbonMcu.rxLen = 0;
                }
            }
        } else {
            g_karbonMcu.rxLen = 0;
        }
    }
}

extern(C) export bool karbon300_initMcu(const(char)* acmPath = "/dev/ttyACM0\0".ptr) nothrow @nogc {
    if (mech_get_karbon_mcu_fd() >= 0) return true;
    return g_karbonMcu.openPort(acmPath, 115200);
}

extern(C) export bool karbon300_digitalWrite(int pin, int state) nothrow @nogc {
    if (pin < 0 || pin > 3) return false;
    if (g_karbonMcu.fd < 0 && mech_get_karbon_mcu_fd() < 0) karbon300_initMcu();

    if (state != 0) g_karbonDoMask |= cast(ubyte)(1 << pin);
    else            g_karbonDoMask &= cast(ubyte)~(1 << pin);

    int mcuFd = g_karbonMcu.fd >= 0 ? g_karbonMcu.fd : mech_get_karbon_mcu_fd();
    if (mcuFd >= 0) {
        char[32] cmd;
        int n = snprintf(cmd.ptr, cmd.sizeof, "set-do %d %d\r\n", pin, state != 0 ? 1 : 0);
        if (n > 0) write(mcuFd, cmd.ptr, cast(size_t)n);
    }
    return true;
}

extern(C) export int karbon300_digitalRead(int pin) nothrow @nogc {
    if (pin < 0 || pin > 7) return 0;
    if (g_karbonMcu.fd < 0 && mech_get_karbon_mcu_fd() < 0) karbon300_initMcu();

    if (g_karbonMcu.fd >= 0) {
        enum string dioReq = "dio\r\n";
        g_karbonMcu.sendRaw(dioReq.ptr, dioReq.length);
        drainAndParseLocalKarbonRx();
    }
    return (g_karbonDiMask >> pin) & 0x01;
}

// ============================================================================
// 2. NATIVE LINUX SOCKETCAN (AF_CAN = 29) + ARBITRATION-ID SHADOW TABLE
// ============================================================================
__gshared int g_canFd = -1;
__gshared CanFrameRaw[256] g_canShadow;
__gshared bool[256]        g_canShadowValid;
__gshared CanFrameRaw      g_lastCanFrame;
__gshared bool             g_lastCanValid = false;

extern(C) export bool karbon300_initCan(const(char)* ifName = "can0\0".ptr) nothrow @nogc {
    if (g_canFd >= 0) return true;
    int s = halCanOpenRaw(ifName);
    if (s < 0) return false;
    g_canFd = s;
    return true;
}

extern(C) export bool karbon300_canSend(uint canId, const(ubyte)* payload, ubyte dlc) nothrow @nogc {
    if (g_canFd < 0) karbon300_initCan();
    CanFrameRaw frame;
    memset(&frame, 0, frame.sizeof);
    frame.can_id  = (canId > 0x7FF) ? (canId | CAN_EFF_FLAG) : canId;
    frame.can_dlc = dlc > 8 ? 8 : dlc;
    if (payload !is null && frame.can_dlc > 0) {
        memcpy(frame.data.ptr, payload, frame.can_dlc);
    }

    // Always update local shadow cache so loopback/diagnostics see it immediately
    uint slot = canId & 0xFF;
    g_canShadow[slot]      = frame;
    g_canShadowValid[slot] = true;
    g_lastCanFrame         = frame;
    g_lastCanValid         = true;

    if (g_canFd < 0) return false;
    return write(g_canFd, &frame, CanFrameRaw.sizeof) == CanFrameRaw.sizeof;
}

extern(C) export void karbon300_canDrainRx() nothrow @nogc {
    if (g_canFd < 0) karbon300_initCan();
    if (g_canFd < 0) return;

    CanFrameRaw frame;
    // Drain up to 32 queued frames per call into the shadow table
    for (int i = 0; i < 32; i++) {
        ssize_t n = read(g_canFd, &frame, CanFrameRaw.sizeof);
        if (n != CanFrameRaw.sizeof) break;
        uint cleanId = frame.can_id & CAN_EFF_MASK;
        frame.can_id = cleanId;
        uint slot    = cleanId & 0xFF;
        g_canShadow[slot]      = frame;
        g_canShadowValid[slot] = true;
        g_lastCanFrame         = frame;
        g_lastCanValid         = true;
    }
}

extern(C) export int mech_board_init() nothrow @nogc {
    return 0;
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
    if (g_karbonMcu.fd >= 0) {
        // Standalone cartridge UART mode: poll DIO response and sync DI_0..DI_3 + changed DO_0..DO_3
        drainAndParseLocalKarbonRx();
        if (di_state !is null) {
            for (int i = 0; i < 4; i++) {
                di_state[i] = cast(ubyte)((g_karbonDiMask >> i) & 0x01);
            }
        }
        if (do_state !is null) {
            for (int i = 0; i < 4; i++) {
                int desired = do_state[i] != 0 ? 1 : 0;
                int cur = (g_karbonDoMask >> i) & 0x01;
                if (desired != cur) {
                    karbon300_digitalWrite(i, desired);
                }
            }
        }
    } else {
        // Host hal_io.d owns g_karbon_mcu_fd: mirror live process-image state into shadow masks without clobbering DI
        if (di_state !is null) {
            ubyte dm = 0;
            for (int i = 0; i < 8; i++) {
                if (di_state[i] != 0) dm |= cast(ubyte)(1 << i);
            }
            g_karbonDiMask = dm;
        }
        if (do_state !is null) {
            ubyte om = 0;
            for (int i = 0; i < 4; i++) {
                if (do_state[i] != 0) om |= cast(ubyte)(1 << i);
            }
            g_karbonDoMask = om;
        }
    }
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    g_karbonDoMask = 0x00;
    int mcuFd = g_karbonMcu.fd >= 0 ? g_karbonMcu.fd : mech_get_karbon_mcu_fd();
    if (mcuFd >= 0) {
        enum string batchSafeCmd = "set-do 0000";
        write(mcuFd, batchSafeCmd.ptr, batchSafeCmd.length);
        static immutable string[4] chSafeCmds = [
            "set-do 0 0\r\n",
            "set-do 1 0\r\n",
            "set-do 2 0\r\n",
            "set-do 3 0\r\n"
        ];
        foreach (sc; chSafeCmds) {
            write(mcuFd, sc.ptr, sc.length);
        }
        tcdrain(mcuFd);
    }
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    g_karbonMcu.closePort();
    g_serial0.closePort();
    g_serial1.closePort();
    g_usb0.closePort();
    if (g_canFd >= 0) {
        close(g_canFd);
        g_canFd = -1;
    }
}
