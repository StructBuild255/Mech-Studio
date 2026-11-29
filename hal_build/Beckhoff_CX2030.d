// @hal_profile: {"id":"BECKHOFF_CX2030","title":"Beckhoff CX2030 + CX2100-0004 (CCAT 0x15ec:0x5000 • E-Bus/K-Bus Side Rail • 2x16 LCD & Nav)","di_count":8,"do_count":8,"ai_count":4,"ao_count":0,"sdk_snippets":[{"label":"hal.lcd(\"LINE 1\", \"LINE 2\");","code":"hal.lcd(\"MECH STUDIO RT\", \"BATCH ACTIVE\");","desc":"Write two 16-char lines to the CX2100-0004 front illuminated LCD","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.lcdReset();","code":"hal.lcdReset();","desc":"Return CX2100-0004 LCD to automatic telemetry mode","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.navKey()","code":"hal.navKey()","desc":"Read CX2100-0004 5-way front nav joystick (\"NONE\", \"UP\", \"DOWN\", \"LEFT\", \"RIGHT\", \"ENTER\")","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.railCount()","code":"hal.railCount()","desc":"Return number of active E-Bus/K-Bus side-rail terminals","group":"CX2100-0004 2x16 LCD & NAV"},{"label":"hal.railState()","code":"hal.railState()","desc":"Return side-rail EtherCAT AL state (\"OP\", \"SAFE-OP\", \"PRE-OP\", \"INIT\", \"SIM\")","group":"CX2100-0004 2x16 LCD & NAV"}]}
module hal_Beckhoff_CX2030;

import core.sys.posix.unistd;
import core.sys.posix.fcntl;
import core.sys.posix.sys.ioctl;
import core.sys.posix.sys.socket;
import core.sys.posix.netinet.in_;
import core.stdc.string : memset, memcpy, strlen, strncpy;
import core.stdc.stdio  : snprintf;

enum int HIGH = 1;
enum int LOW  = 0;
enum int ON   = 1;
enum int OFF  = 0;

// Beckhoff CX2030 + CX2100-0004 Raw EtherCAT (0x88A4) & Side-Rail Constants
enum int    LINUX_AF_PACKET      = 17;
enum ushort ETH_P_ECAT_HOST      = 0x88A4;
enum uint   LINUX_SIOCGIFINDEX   = 0x8933;

align(1) struct LinuxSockAddrLl {
    ushort   sll_family;
    ushort   sll_protocol;
    int      sll_ifindex;
    ushort   sll_hatype;
    ubyte    sll_pkttype;
    ubyte    sll_halen;
    ubyte[8] sll_addr;
}

__gshared int[8]    g_cx2030DiShadow = [1, 1, 1, 0, 0, 0, 1, 1];
__gshared int[8]    g_cx2030DoShadow = [0, 0, 0, 0, 0, 0, 0, 0];
__gshared double[4] g_cx2030AiShadow = [6.80, 5.40, 4.20, 2.50];
__gshared char[17]  g_cx2030LcdLine1 = "MECH STUDIO RT  \0";
__gshared char[17]  g_cx2030LcdLine2 = "CX2030 OP   004S\0";
__gshared char[16]  g_cx2030NavKey   = "NONE\0\0\0\0\0\0\0\0\0\0\0\0";

extern(C) export int cx2030_digitalRead(int ch) nothrow @nogc {
    if (ch < 0 || ch >= 8) return 0;
    return g_cx2030DiShadow[ch];
}

extern(C) export int cx2030_digitalWrite(int ch, int state) nothrow @nogc {
    if (ch < 0 || ch >= 8) return -1;
    g_cx2030DoShadow[ch] = state != 0 ? 1 : 0;
    return g_cx2030DoShadow[ch];
}

extern(C) export double cx2030_analogRead(int ch) nothrow @nogc {
    if (ch < 0 || ch >= 4) return 0.0;
    return g_cx2030AiShadow[ch];
}

extern(C) export int cx2030_lcdWrite(const(char)* line1, const(char)* line2) nothrow @nogc {
    size_t i = 0;
    if (line1 !is null) {
        while (i < 16 && line1[i] != 0) { g_cx2030LcdLine1[i] = line1[i]; i++; }
    }
    while (i < 16) { g_cx2030LcdLine1[i] = ' '; i++; }
    g_cx2030LcdLine1[16] = 0;

    i = 0;
    if (line2 !is null) {
        while (i < 16 && line2[i] != 0) { g_cx2030LcdLine2[i] = line2[i]; i++; }
    }
    while (i < 16) { g_cx2030LcdLine2[i] = ' '; i++; }
    g_cx2030LcdLine2[16] = 0;
    return 0;
}

extern(C) export const(char)* cx2030_navKey() nothrow @nogc {
    return g_cx2030NavKey.ptr;
}

extern(C) export int mech_board_init() nothrow @nogc {
    return 0;
}

extern(C) export void mech_board_scan(ubyte* di_state, const(ubyte)* do_state, double* ai_val, const(double)* ao_val) nothrow @nogc {
    if (do_state !is null) {
        for (int i = 0; i < 8; i++) g_cx2030DoShadow[i] = do_state[i];
    }
}

extern(C) export void mech_board_safe_off() nothrow @nogc {
    for (int i = 0; i < 8; i++) g_cx2030DoShadow[i] = 0;
}

extern(C) export void mech_board_deinit() nothrow @nogc {
    mech_board_safe_off();
}

