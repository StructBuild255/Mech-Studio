module runtime.sdk_codegen;

import core.sys.posix.dlfcn;
import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL, O_NONBLOCK;
static import core.sys.posix.unistd;
import core.sys.posix.unistd : posixCloseFd = close;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import core.sync.mutex : Mutex;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.stdc.fenv : fenv_t, fegetenv, fesetenv, feclearexcept, FE_ALL_EXCEPT;
import core.stdc.time : time_t, time;
import core.time : dur;
import core.stdc.string : strlen;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, splitLines, startsWith, endsWith, indexOf, replace, join;
import std.conv : to;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, read, remove, rename, dirEntries, SpanMode;
import std.process : execute, executeShell;
import std.regex : regex, matchAll;
import std.math : fabs, isNaN;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption, SocketShutdown;
import shm_gvl;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import control_loops;
import storage.schema_migrate : g_devices, g_devices_mutex, g_device_serial_mutex, ensureDevicesMutex, g_ai_models, g_ai_mutex, ensureAiMutex, g_families, FamilyDef, DeviceDef;
import scheduler : g_tasks, g_task_mutex, parseOwnedFamiliesList, resetTaskWatchdogForBlock;
import runtime.so_compiler;
import runtime.motion_primitives : MECH_SDK_MOTION_PRIMITIVES_D, MECH_SDK_MOTION_PRIMITIVES_HPP;

// =========================================================================
// AUTO-GENERATOR FOR /dev/shm/mech_build/mech_sdk.d & mech_sdk.hpp
// =========================================================================

bool isReservedSdkMember(string name) {
    switch (name) {
        case "get":
        case "set":
        case "get_int":
        case "set_int":
        case "get_float":
        case "set_float":
        case "get_bool":
        case "set_bool":
        case "get_str":
        case "set_str":
        case "sizeof":
        case "init":
        case "stringof":
        case "length":
        case "ptr":
        case "dup":
        case "idup":
        case "opDispatch":
        case "peer":
        case "bundles":
        case "BUNDLES":
        // Dlang / C++ reserved lowercase keywords (e.g. family `DO` -> `do`, `IN` -> `in`, `OUT` -> `out`)
        case "abstract": case "alias": case "align": case "asm": case "assert": case "auto":
        case "body": case "bool": case "break": case "byte": case "case": case "cast":
        case "catch": case "cdouble": case "cent": case "cfloat": case "char": case "class":
        case "const": case "continue": case "creal": case "dchar": case "debug": case "default":
        case "delegate": case "delete": case "deprecated": case "do": case "double": case "else":
        case "enum": case "export": case "extern": case "false": case "final": case "finally":
        case "float": case "for": case "foreach": case "foreach_reverse": case "function":
        case "goto": case "idouble": case "if": case "ifloat": case "immutable": case "import":
        case "in": case "inout": case "int": case "interface": case "invariant": case "ireal":
        case "is": case "lazy": case "long": case "macro": case "mixin": case "module":
        case "new": case "nothrow": case "null": case "out": case "override": case "package":
        case "pragma": case "private": case "protected": case "public": case "pure": case "real":
        case "ref": case "return": case "scope": case "shared": case "short": case "static":
        case "struct": case "super": case "switch": case "synchronized": case "template":
        case "this": case "throw": case "true": case "try": case "typeid": case "typeof":
        case "ubyte": case "ucent": case "uint": case "ulong": case "union": case "unittest":
        case "ushort": case "version": case "void": case "wchar": case "while": case "with":
            return true;
        default:
            return false;
    }
}

string sanitizeFamilyIdent(string fam) nothrow {
    char[] buf;
    foreach (char c; fam) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        } else if (c == ' ' || c == '-' || c == '.') {
            buf ~= '_';
        }
    }
    if (buf.length == 0) return "GENERAL";
    if (buf[0] >= '0' && buf[0] <= '9') buf = "_" ~ buf;
    return cast(string)buf;
}

string sanitizeSdkPropIdent(string raw) pure nothrow {
    char[] buf;
    foreach (char c; raw) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        } else if (c == '.' || c == '-' || c == ' ' || c == '/') {
            buf ~= '_';
        }
    }
    if (buf.length == 0) return "";
    if (buf[0] >= '0' && buf[0] <= '9') buf = "_" ~ buf;
    return cast(string)buf;
}

bool isKnownFamilyIdentifier(string ident) {
    string up = sanitizeFamilyIdent(ident).toUpper();
    if (up == "GENERAL" || up == "SYSTEM" || up == "QUEUE") return true;
    synchronized (g_block_mutex) {
        foreach (ref f; g_families) {
            if (sanitizeFamilyIdent(f.name).toUpper() == up) return true;
        }
    }
    synchronized (g_gvl_mutex) {
        ensureGlobalMetaRwMutex();
        g_global_meta_rwmutex.reader.lock();
        scope(exit) g_global_meta_rwmutex.reader.unlock();
        if (g_mech_shm !is null) {
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            for (uint i = 0; i < count; i++) {
                if (g_global_meta[i].name.length > 0 && sanitizeFamilyIdent(g_global_meta[i].family).toUpper() == up) {
                    return true;
                }
            }
        }
    }
    return false;
}

void inferAndAutoRegisterGlobal(string code, string vname, string famName = "GENERAL") {
    if (vname.length == 0 || isReservedSdkMember(vname)) return;
    string cleanFam = sanitizeFamilyIdent(famName).toUpper();
    if (cleanFam.length == 0) cleanFam = "GENERAL";
    if (cleanFam == "GENERAL" && isKnownFamilyIdentifier(vname)) return;
    if (cleanFam != "GENERAL") {
        synchronized (g_block_mutex) {
            bool famFound = false;
            foreach (ref f; g_families) {
                if (sanitizeFamilyIdent(f.name).toUpper() == cleanFam) { famFound = true; break; }
            }
            if (!famFound) {
                import core.atomic : atomicOp;
                g_families ~= FamilyDef(cleanFam, "");
                if (g_mech_shm !is null) atomicOp!"+="(g_mech_shm.header.schema_gen, 1U);
            }
        }
    }
    // Pass 3: (family, name) identity. g.<family>.<var> is satisfied only by <FAMILY>.<var> or a
    // GENERAL-only <var> (legacy shared namespace) -- never by the same name in ANOTHER family.
    // Flat g.<var> is satisfied by the name in any family (if it is ambiguous the SDK omits the
    // flat property and compilation fails with a clear "Unknown Global Variable" error).
    bool alreadyDefined = (cleanFam != "GENERAL")
        ? (getGlobalSlotIndex(cleanFam ~ "." ~ vname) >= 0)
        : globalNameExistsInAnyFamily(vname);
    if (!alreadyDefined && cleanFam != "GENERAL" && g_mech_shm !is null) {
        string lowTarget = sanitizeSdkPropIdent(vname).toLower();
        synchronized (g_gvl_mutex) {
            ensureGlobalMetaRwMutex();
            g_global_meta_rwmutex.reader.lock();
            scope(exit) g_global_meta_rwmutex.reader.unlock();
            uint count = g_mech_shm.header.num_globals;
            if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
            for (uint i = 0; i < count; i++) {
                if (g_global_meta[i].name.length == 0) continue;
                if (sanitizeFamilyIdent(g_global_meta[i].family).toUpper() == cleanFam &&
                    sanitizeSdkPropIdent(g_global_meta[i].name).toLower() == lowTarget) {
                    alreadyDefined = true;
                    break;
                }
            }
        }
    }
    if (!alreadyDefined) {
        string inferredType = "float";
        string initVal = "0.0";
        auto timeUseRe = regex(`((?:timeIs|timeBetween|timeWindow)\s*\([^)]*\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\b|\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\s*=\s*(clockTime|clockTimeSec|timeNow)\s*\(|\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\s*=\s*"\d{1,2}:\d{2}(:\d{2})?")`, "i");
        auto dateUseRe = regex(`(dateIs\s*\(\s*g\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\b|\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\s*=\s*clockDate\s*\(|\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\s*=\s*"\d{4}-\d{2}-\d{2}")`, "i");
        auto strAssignRe = regex(`\bg\.(?:[a-zA-Z0-9_]+\.)?` ~ vname ~ `\s*=\s*"`, "i");
        if (!matchAll(code, timeUseRe).empty) {
            inferredType = "time";
            initVal = "08:00";
        } else if (!matchAll(code, dateUseRe).empty) {
            inferredType = "date";
            initVal = todayIsoDateStr();
        } else if (!matchAll(code, strAssignRe).empty) {
            inferredType = "str";
            initVal = "";
        }
        registerOrUpdateGlobal(vname, inferredType, initVal, 0, "Auto-registered SHM Volatile by Dlang Block Compiler", nowTimeStr(), initVal, 0, true, false, cleanFam);
    }
}

void scanAndAutoRegisterGlobals(string code) {
    if (code.length == 0) return;
    try {
        bool[string] hierFamilies;
        // 0. 3-level hierarchical `g.<family>.<sub>.<field>` references (e.g. g.AXIS.BACKSTOP.TargetPos)
        auto hier3Re = regex(`\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\.([a-zA-Z_][a-zA-Z0-9_]*)\.([a-zA-Z_][a-zA-Z0-9_]*)\b(?!\s*[\.\(])`);
        foreach (m; matchAll(code, hier3Re)) {
            string famPart = m[1];
            string subPart = m[2];
            string fldPart = m[3];
            if (isReservedSdkMember(famPart) || isReservedSdkMember(subPart) || isReservedSdkMember(fldPart)) continue;
            hierFamilies[famPart.toLower()] = true;
            string upFam = famPart.toUpper();
            if (upFam != "AXIS" && upFam != "MOTION" && upFam != "COM" &&
                upFam != "CYL" && upFam != "MOVER" && upFam != "LOOP" && upFam != "BUNDLES") {
                inferAndAutoRegisterGlobal(code, subPart ~ "." ~ fldPart, famPart);
            }
        }
        // 1. Hierarchical `g.<family>.<variable>` references (excluding 3-level paths and method calls)
        auto hierRe = regex(`\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\.([a-zA-Z_][a-zA-Z0-9_]*)\b(?!\s*[\.\(])`);
        foreach (m; matchAll(code, hierRe)) {
            string famPart = m[1];
            string varPart = m[2];
            if (famPart.toUpper() == "BUNDLES") {
                hierFamilies[famPart.toLower()] = true;
                continue;
            }
            if (isReservedSdkMember(famPart) || isReservedSdkMember(varPart)) continue;
            // If famPart is already a global variable and not a known family, do not treat it as a family
            if (getGlobalSlotIndex(famPart) >= 0 && !isKnownFamilyIdentifier(famPart)) continue;
            hierFamilies[famPart.toLower()] = true;
            inferAndAutoRegisterGlobal(code, varPart, famPart);
        }
        // 2. Flat `g.<variable>` references (not followed by `.` or `(`)
        auto flatRe = regex(`\bg\.([a-zA-Z_][a-zA-Z0-9_]*)\b(?!\s*[\.\(])`);
        foreach (m; matchAll(code, flatRe)) {
            string vname = m[1];
            if (vname.toLower() in hierFamilies) continue;
            inferAndAutoRegisterGlobal(code, vname, "GENERAL");
        }
    } catch (Exception) {}
}

void emitSharedHeaderFiles() {
    bumpScheduleGen();
    try { ensureSecureMechBuildDir(); } catch (Exception) { return; }
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            string bt = normalizeBlockType(b.block_type);
            if (bt == "DLANG_HEADER") {
                string modName = b.name.strip().toLower();
                string hPath = format("%s/%s.d", MECH_BUILD_DIR, modName);
                string content = b.code;
                if (!content.strip().startsWith("module ")) {
                    content = format("module %s;\npublic import mech_sdk;\n\n%s\n", modName, b.code);
                }
                try { write(hPath, content); } catch (Exception) {}
            } else if (bt == "CPP_HEADER") {
                string hPath = format("%s/%s.hpp", MECH_BUILD_DIR, b.name.strip().toLower());
                string content = "#pragma once\n" ~ b.code ~ "\n";
                try { write(hPath, content); } catch (Exception) {}
            }
        }
    }
}

__gshared string g_sdk_schema_sig = "";

string computeSdkSchemaSignature() {
    if (g_mech_shm is null) return "";
    string[] parts;
    parts ~= "sdk_rev=plc_sdk_v19";
    parts ~= format("gen=%u", g_mech_shm.header.schema_gen);
    {
        import storage.schema_migrate : g_db, g_db_mutex;
        import runtime.axis_supervisor : loadAxisConfigsFromDb;
        import runtime.equipment_bundles : loadEquipmentBundlesFromDb, extractCylinderAliasConfig;
        if (g_db_mutex !is null) {
            synchronized (g_db_mutex) {
                if (g_db !is null) {
                    foreach (ref ax; loadAxisConfigsFromDb(g_db)) {
                        parts ~= format("BA:%s:%s:%d:%s", ax.name, ax.drive_mode, ax.enabled_cfg, ax.owner_block);
                    }
                    foreach (ref eb; loadEquipmentBundlesFromDb(g_db)) {
                        string ap; bool extPri;
                        extractCylinderAliasConfig(eb.params_json, ap, extPri);
                        parts ~= format("BE:%s:%s:%s:%d:%s:%s:%d",
                            eb.bundle_name, eb.bundle_kind, eb.sub_mode, eb.enabled, eb.owner_block, ap, extPri ? 1 : 0);
                    }
                }
            }
        }
    }
    synchronized (g_block_mutex) {
        foreach (ref f; g_families) {
            parts ~= "F:" ~ sanitizeFamilyIdent(f.name).toUpper();
        }
    }
    synchronized (g_gvl_mutex) {
        ensureGlobalMetaRwMutex();
        g_global_meta_rwmutex.reader.lock();
        scope(exit) g_global_meta_rwmutex.reader.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        for (uint i = 0; i < count; i++) {
            if (g_global_meta[i].name.strip().length == 0) continue;
            parts ~= format("G:%u:%s:%s:%u:%u:%s",
                i,
                sanitizeFamilyIdent(g_global_meta[i].family).toUpper(),
                g_global_meta[i].name.strip(),
                cast(uint)g_mech_shm.globals[i].var_type,
                cast(uint)g_mech_shm.globals[i].read_only,
                normalizeWriterOwnerStr(g_global_meta[i].writer_owner));
        }
    }
    return parts.join("|");
}

void generateMechSdkFiles(bool force = false) {
    if (g_mech_shm is null) return;
    string curSdkSig = computeSdkSchemaSignature();
    if (!force && g_sdk_schema_gen == g_mech_shm.header.schema_gen && g_sdk_schema_sig == curSdkSig && exists(MECH_BUILD_DIR ~ "/mech_sdk.d")) {
        return;
    }
    try { ensureSecureMechBuildDir(); } catch (Exception) { return; }

    emitSharedHeaderFiles();

    string dCode = `module mech_sdk;

public import core.stdc.stdio : snprintf;
public import core.stdc.string : strlen, memset;
private import core.atomic : atomicOp;

alias String = string;

// Strictly __gshared (ZERO D TLS!) so unregistered createLowLevelThread 1 kHz RT scans are 100% safe
private __gshared char[256][128] _t_mech_strz_ring;
private __gshared shared(uint)   _t_mech_strz_idx = 0;

const(char)* _mechStrz()(const(char)[] s) nothrow {
    if (s.length == 0) return "";
    if (s.length < 255) {
        uint slot = (atomicOp!"+="(_t_mech_strz_idx, 1U) - 1U) & 127U;
        _t_mech_strz_ring[slot][0 .. s.length] = s[];
        _t_mech_strz_ring[slot][s.length] = 0;
        return _t_mech_strz_ring[slot].ptr;
    }
    try {
        char[] buf = new char[](s.length + 1);
        buf[0 .. s.length] = s[];
        buf[s.length] = 0;
        return buf.ptr;
    } catch (Throwable) { return ""; }
}

string _mechFromStrz()(const(char)* p) nothrow {
    if (p is null) return "";
    size_t len = strlen(p);
    if (len == 0) return "";
    try { return p[0 .. len].idup; } catch (Throwable) { return ""; }
}

string _mechValToStr(T)(T v) nothrow {
    static if (is(T == bool)) {
        return v ? "true" : "false";
    } else static if (is(T : const(char)[])) {
        try { return v.idup; } catch (Throwable) { return ""; }
    } else static if (is(T : long)) {
        char[48] buf = 0;
        int n = snprintf(buf.ptr, buf.length, "%lld", cast(long)v);
        try { return n > 0 ? buf[0 .. cast(size_t)n].idup : "0"; } catch (Throwable) { return "0"; }
    } else static if (is(T : double)) {
        char[64] buf = 0;
        int n = snprintf(buf.ptr, buf.length, "%.12g", cast(double)v);
        try { return n > 0 ? buf[0 .. cast(size_t)n].idup : "0"; } catch (Throwable) { return "0"; }
    } else {
        import std.conv : to;
        try { return v.to!string; } catch (Throwable) { return ""; }
    }
}

enum int HIGH = 1;
enum int LOW  = 0;
enum int ON   = 1;
enum int OFF  = 0;
enum int INPUT        = 0;
enum int OUTPUT       = 1;
enum int INPUT_PULLUP = 2;
enum int ANALOG_IN    = 3;
enum int ANALOG_OUT   = 4;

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

// Panasonic Toughpad FZ-G1 Front Bezel Programmable Pads & Keys (DI_0 .. DI_6)
enum int A1          = 0;
enum int A2          = 1;
enum int A1_PAD      = 0;
enum int A2_PAD      = 1;
enum int VOL_UP      = 2;
enum int VOL_DOWN    = 3;
enum int ROTATE_LOCK = 4;
enum int HOME_BTN    = 5;
enum int AC_ONLINE   = 6;

// Panasonic Toughpad FZ-G1 Analog Telemetry & Backlight Channels
enum int BATTERY_PCT   = 0;
enum int CPU_TEMP_C    = 1;
enum int BACKLIGHT_PCT = 0;

align(1) struct CanFrame {
    uint id;
    ubyte dlc;
    ubyte[8] data;
    ulong timestamp_ns;
    bool valid;

    @property bool ok()() const nothrow @nogc { return valid; }

    string str()() const nothrow {
        size_t n = dlc <= 8 ? dlc : 8;
        while (n > 0 && data[n - 1] == 0) n--;
        if (n == 0) return "";
        try { return (cast(const(char)[])data[0 .. n]).idup; } catch (Throwable) { return ""; }
    }

    ushort u16()(long offset = 0) const nothrow @nogc {
        if (offset < 0 || offset + 2 > 8) return 0;
        size_t off = cast(size_t)offset;
        return cast(ushort)((cast(ushort)data[off] << 8) | cast(ushort)data[off + 1]);
    }

    uint u32()(long offset = 0) const nothrow @nogc {
        if (offset < 0 || offset + 4 > 8) return 0;
        size_t off = cast(size_t)offset;
        return (cast(uint)data[off] << 24) | (cast(uint)data[off + 1] << 16) | (cast(uint)data[off + 2] << 8) | cast(uint)data[off + 3];
    }
}

extern(C) {
    uint   mech_sdk_get_reset_gen() nothrow @nogc;
    ulong  mech_sdk_get_scan_ns() nothrow @nogc;
    int    mech_gvl_find_slot(const(char)* name) nothrow @nogc;
    double mech_gvl_get_float_slot(int idx) nothrow @nogc;
    void   mech_gvl_set_float_slot(int idx, double val) nothrow @nogc;
    long   mech_gvl_get_int_slot(int idx) nothrow @nogc;
    void   mech_gvl_set_int_slot(int idx, long val) nothrow @nogc;
    int    mech_gvl_get_bool_slot(int idx) nothrow @nogc;
    void   mech_gvl_set_bool_slot(int idx, int val) nothrow @nogc;
    const(char)* mech_gvl_get_str_slot(int idx) nothrow @nogc;
    void   mech_gvl_set_str_slot(int idx, const(char)* s, size_t len) nothrow @nogc;

    double mech_gvl_get_float(const(char)* name) nothrow @nogc;
    void   mech_gvl_set_float(const(char)* name, double val) nothrow @nogc;
    long   mech_gvl_get_int(const(char)* name) nothrow @nogc;
    void   mech_gvl_set_int(const(char)* name, long val) nothrow @nogc;
    int    mech_gvl_get_bool(const(char)* name) nothrow @nogc;
    void   mech_gvl_set_bool(const(char)* name, int val) nothrow @nogc;
    const(char)* mech_gvl_get_str(const(char)* name) nothrow @nogc;
    void   mech_gvl_set_str(const(char)* name, const(char)* val) nothrow @nogc;

    int    mech_hal_digital_read(int pin) nothrow @nogc;
    void   mech_hal_digital_write(int pin, int state) nothrow;
    double mech_hal_analog_read(int ch) nothrow @nogc;
    void   mech_hal_analog_write(int ch, double val) nothrow @nogc;
    void   mech_hal_pin_mode(int pin, int mode) nothrow @nogc;
    void   mech_hal_sync_io() nothrow;
    const(char)* mech_hal_profile() nothrow @nogc;
    void   mech_hal_beckhoff_lcd(const(char)* line1, const(char)* line2) nothrow @nogc;
    void   mech_hal_beckhoff_lcd_reset() nothrow @nogc;
    const(char)* mech_hal_beckhoff_nav_key() nothrow @nogc;
    int    mech_hal_beckhoff_rail_count() nothrow @nogc;
    const(char)* mech_hal_beckhoff_rail_state() nothrow @nogc;
    int    mech_hal_rpi_read(int bcmPin) nothrow @nogc;
    void   mech_hal_rpi_write(int bcmPin, int state) nothrow @nogc;
    int    mech_hal_rpi_mode(int bcmPin, const(char)* modePtr) nothrow @nogc;
    void   mech_hal_rpi_pwm(int channel, double dutyPct) nothrow @nogc;
    double mech_hal_rpi_temp_f(int sensorIdx) nothrow @nogc;

    int    mech_serial_begin(int portIdx, int baud, const(char)* customDev) nothrow @nogc;
    int    mech_serial_write(int portIdx, const(char)* data, size_t len) nothrow @nogc;
    const(char)* mech_serial_read_line(int portIdx) nothrow @nogc;
    int    mech_serial_available(int portIdx) nothrow @nogc;
    void   mech_serial_close(int portIdx) nothrow @nogc;
    int    mech_serial_is_open(int portIdx) nothrow @nogc;
    ulong  mech_serial_reconnect_count(int portIdx) nothrow @nogc;
    const(char)* mech_serial_open_path(int portIdx) nothrow @nogc;

    int    mech_eth_send(int nicIdx, const(char)* targetAddr, const(char)* payload, size_t len) nothrow @nogc;
    int    mech_eth_send_udp(int nicIdx, const(char)* ipStr, ushort port, const(char)* payload, size_t len) nothrow @nogc;
    const(char)* mech_eth_read(int nicIdx) nothrow @nogc;
    const(char)* mech_eth_last_sender(int nicIdx) nothrow @nogc;

    int    mech_can_send(int busIdx, uint canId, const(ubyte)* data, size_t len) nothrow @nogc;
    CanFrame mech_can_read(int busIdx) nothrow @nogc;
    CanFrame mech_can_read_id(int busIdx, uint canId) nothrow @nogc;

    double mech_curve_eval(const(char)* profileName, double elapsedSec) nothrow;
    double mech_ctrl_profile(const(char)* cardId, double pv, const(char)* cmd) nothrow;
    double mech_ctrl_pid(const(char)* cardId, double pv, double sp, double dt) nothrow;
    void   mech_ctrl_pid_tunings(const(char)* cardId, double kp, double ki, double kd) nothrow;
    void   mech_ctrl_pid_set_kp(const(char)* cardId, double kp) nothrow;
    void   mech_ctrl_pid_set_ki(const(char)* cardId, double ki) nothrow;
    void   mech_ctrl_pid_set_kd(const(char)* cardId, double kd) nothrow;
    void   mech_ctrl_pid_limits(const(char)* cardId, double minOut, double maxOut) nothrow;
    void   mech_ctrl_pid_reset(const(char)* cardId) nothrow;
    double mech_ctrl_ramp(const(char)* cardId, double target, double dt, double initVal) nothrow;
    int    mech_ctrl_ssr(const(char)* cardId, double dutyPct) nothrow;
    int    mech_ctrl_hysteresis(const(char)* cardId, double pv, double sp) nothrow;

    int    mech_sdk_rising_edge(const(char)* key, int cond) nothrow @nogc;
    int    mech_sdk_falling_edge(const(char)* key, int cond) nothrow @nogc;
    int    mech_sdk_ton(const(char)* key, int cond, long delay_ms) nothrow @nogc;
    int    mech_sdk_tof(const(char)* key, int cond, long delay_ms) nothrow @nogc;
    int    mech_sdk_pulse(const(char)* key, int cond, long duration_ms) nothrow @nogc;
    int    mech_sdk_every(const(char)* key, long interval_ms) nothrow @nogc;
    double mech_sdk_smooth(const(char)* key, double rawVal, double alpha) nothrow @nogc;
    int    mech_sdk_hysteresis(const(char)* key, double pv, double setpoint, double deadband) nothrow @nogc;
    double mech_sdk_pid(const(char)* key, double pv, double sp, double kp, double ki, double kd, double out_min, double out_max) nothrow @nogc;

    const(char)* mech_rtc_clock_time() nothrow @nogc;
    const(char)* mech_rtc_clock_time_sec() nothrow @nogc;
    const(char)* mech_rtc_clock_date() nothrow @nogc;
    int    mech_rtc_clock_hour() nothrow @nogc;
    int    mech_rtc_clock_minute() nothrow @nogc;
    int    mech_rtc_clock_second() nothrow @nogc;
    int    mech_rtc_clock_dow() nothrow @nogc;
    int    mech_rtc_time_is(const(char)* targetPtr, size_t targetLen) nothrow @nogc;
    int    mech_rtc_time_between(const(char)* startPtr, size_t startLen, const(char)* endPtr, size_t endLen) nothrow @nogc;
    int    mech_rtc_date_is(const(char)* targetPtr, size_t targetLen) nothrow @nogc;

    double mech_lut_interp(const(char)* name, double x) nothrow;
    void   mech_lut_set_point(const(char)* name, double x, double y) nothrow;

    void   mech_arr_push(const(char)* name, double sample, int maxLen) nothrow;
    double mech_arr_mean(const(char)* name) nothrow;
    double mech_arr_rms(const(char)* name) nothrow;
    double mech_arr_std(const(char)* name) nothrow;
    double mech_arr_peak_to_peak(const(char)* name) nothrow;
    double mech_arr_crest_factor(const(char)* name) nothrow;
    void   mech_arr_clear(const(char)* name) nothrow;

    void   mech_df_push_cols(const(char)* dfName, int numCols, const(char*)* colNames, const(double)* colVals) nothrow;
    void   mech_df_push_json(const(char)* dfName, const(char)* jsonRow) nothrow;
    double mech_df_get_float(const(char)* dfName, int rowIdx, const(char)* colName) nothrow;
    long   mech_df_get_int(const(char)* dfName, int rowIdx, const(char)* colName) nothrow;
    const(char)* mech_df_get_str(const(char)* dfName, int rowIdx, const(char)* colName) nothrow;
    void   mech_df_set_cell(const(char)* dfName, int rowIdx, const(char)* colName, const(char)* valStr, double numVal, int isNumeric) nothrow;
    int    mech_df_pop_oldest(const(char)* dfName) nothrow;
    double mech_df_mean(const(char)* dfName, const(char)* colName, int lastNRows) nothrow;
    double mech_df_min(const(char)* dfName, const(char)* colName, int lastNRows) nothrow;
    double mech_df_max(const(char)* dfName, const(char)* colName, int lastNRows) nothrow;
    int    mech_df_count(const(char)* dfName) nothrow;
    void   mech_df_clear(const(char)* dfName) nothrow;

    void   mech_db_push(const(char)* connId, const(char)* tableName, const(char)* jsonPayload) nothrow;
    int    mech_db_flush_dataframe(const(char)* connId, const(char)* tableName, const(char)* dfName, int clearAfter) nothrow;
    const(char)* mech_db_query(const(char)* connId, const(char)* sqlQuery) nothrow;
    int    mech_db_exec(const(char)* connId, const(char)* sqlStmt) nothrow;

    int    mech_proc_spawn(const(char)* processId, const(char)* tokenId) nothrow;
    int    mech_proc_is_station_free(const(char)* processId, const(char)* colId) nothrow;
    int    mech_proc_active_count(const(char)* processId) nothrow;
    void   mech_proc_pause(const(char)* processId) nothrow;
    void   mech_proc_resume(const(char)* processId) nothrow;
    void   mech_proc_reset(const(char)* processId) nothrow;

    int    mech_ml_train_iforest(const(char)* dfName, int numTrees, int sampleSize) nothrow;
    double mech_ml_isolation_score(const(char)* dfName, int numCols, const(char*)* colNames, const(double)* colVals) nothrow;

    const(char)* mech_ai_ask(const(char)* profileId, const(char)* prompt) nothrow;

    void   mech_block_print(const(char)* msg) nothrow;
    int    mech_call_block(const(char)* blockName) nothrow;
    int    mech_arg_has(const(char)* name) nothrow;
    double mech_arg_float(const(char)* name, int posIdx, double defVal) nothrow;
    long   mech_arg_int(const(char)* name, int posIdx, long defVal) nothrow;
    const(char)* mech_arg_str(const(char)* name, int posIdx, const(char)* defVal) nothrow;

    const(char)* mech_dev_rpc_call(const(char)* targetNode, const(char)* blockName, const(char)* argsStr) nothrow;
    int          mech_dev_rpc_set_global(const(char)* targetNode, const(char)* varName, const(char)* valStr) nothrow;
    double       mech_dev_rpc_get_float(const(char)* targetNode, const(char)* varName) nothrow;
    const(char)* mech_dev_rpc_get_str(const(char)* targetNode, const(char)* varName) nothrow;
    int          mech_dev_rpc_last_ok() nothrow @nogc;
    int          mech_device_serial_send(const(char)* devId, const(char)* payload) nothrow;
    const(char)* mech_device_serial_read_line(const(char)* devId) nothrow;

    double       mech_hal_ram_mb() nothrow @nogc;
    double       mech_hal_ram_limit_mb() nothrow @nogc;
    double       mech_hal_uptime_ms() nothrow @nogc;
    void         mech_hal_safe_off() nothrow;
    void         mech_hal_restart_service() nothrow;
    int          mech_dev_is_online(const(char)* devId) nothrow;
    double       mech_dev_stale_ms(const(char)* devId) nothrow;
    int          mech_webhook_send(const(char)* nameOrUrl, const(char)* message) nothrow;
    int          mech_webhook_queue_depth() nothrow @nogc;
    int          mech_watchdog_poll() nothrow @nogc;
}

class _MechWatchdogAbort : Error {
    this() pure nothrow @nogc @safe {
        super("WATCHDOG_TIMEOUT");
    }
}
private __gshared _MechWatchdogAbort _g_mech_wd_abort = new _MechWatchdogAbort();

void _mechCheckWatchdog()() nothrow @nogc {
    if (mech_watchdog_poll() != 0) {
        throw _g_mech_wd_abort;
    }
}

bool _mechWdTrue()() nothrow @nogc {
    if (mech_watchdog_poll() != 0) {
        throw _g_mech_wd_abort;
    }
    return true;
}

alias mech_check_watchdog = _mechCheckWatchdog;

private int _parseHalPinStr()(string s) nothrow @nogc {
    if (s.length == 0) return 0;
    for (size_t i = 0; i < s.length; i++) {
        char c = s[i];
        if (c >= '0' && c <= '9') {
            int v = 0;
            for (size_t j = i; j < s.length; j++) {
                if (s[j] >= '0' && s[j] <= '9') v = v * 10 + (s[j] - '0');
                else break;
            }
            return v;
        }
    }
    return 0;
}

private int _parseHalPinModeStr()(string s) nothrow @nogc {
    if (s.length == 0) return 0;
    if (s.length >= 2 && (s[0] == 'O' || s[0] == 'o')) return 1; // OUTPUT
    if (s.length >= 8 && (s[0] == 'D' || s[0] == 'd') && (s[7] == 'O' || s[7] == 'o')) return 1; // DigitalOut
    if (s.length >= 7 && (s[0] == 'A' || s[0] == 'a') && (s[6] == 'I' || s[6] == 'i')) return 3; // AnalogIn
    if (s.length >= 7 && (s[0] == 'A' || s[0] == 'a') && (s[6] == 'O' || s[6] == 'o')) return 4; // AnalogOut
    return 0;
}

int digitalRead()(long pin) nothrow @nogc { return mech_hal_digital_read(cast(int)pin); }
int digitalRead()(string pinName) nothrow @nogc { return mech_hal_digital_read(_parseHalPinStr(pinName)); }
void digitalWrite()(long pin, long state) nothrow { mech_hal_digital_write(cast(int)pin, state != 0 ? 1 : 0); }
void digitalWrite()(long pin, bool state) nothrow { mech_hal_digital_write(cast(int)pin, state ? 1 : 0); }
void digitalWrite()(string pinName, long state) nothrow { mech_hal_digital_write(_parseHalPinStr(pinName), state != 0 ? 1 : 0); }
void digitalWrite()(string pinName, bool state) nothrow { mech_hal_digital_write(_parseHalPinStr(pinName), state ? 1 : 0); }
double analogRead()(long ch) nothrow @nogc { return mech_hal_analog_read(cast(int)ch); }
double analogRead()(string chName) nothrow @nogc { return mech_hal_analog_read(_parseHalPinStr(chName)); }
void analogWrite()(long ch, double val) nothrow @nogc { mech_hal_analog_write(cast(int)ch, val); }
void analogWrite()(string chName, double val) nothrow @nogc { mech_hal_analog_write(_parseHalPinStr(chName), val); }
void pinMode()(long pin, long mode) nothrow @nogc { mech_hal_pin_mode(cast(int)pin, cast(int)mode); }
void pinMode()(string pinName, long mode) nothrow @nogc { mech_hal_pin_mode(_parseHalPinStr(pinName), cast(int)mode); }
void pinMode()(long pin, string modeStr) nothrow @nogc { mech_hal_pin_mode(cast(int)pin, _parseHalPinModeStr(modeStr)); }
void pinMode()(string pinName, string modeStr) nothrow @nogc { mech_hal_pin_mode(_parseHalPinStr(pinName), _parseHalPinModeStr(modeStr)); }

struct MechScreenAccessor {
    void on()() nothrow { mech_hal_digital_write(0, 0); }
    void off()() nothrow { mech_hal_digital_write(0, 1); }
    void stealth()(long state = 1) nothrow { mech_hal_digital_write(0, state != 0 ? 1 : 0); }
    void stealth()(bool state) nothrow { mech_hal_digital_write(0, state ? 1 : 0); }
    void brightness()(double pct) nothrow @nogc { mech_hal_analog_write(0, pct); }
}
enum screen = MechScreenAccessor();

private const(char)* _formatSdkKey()(ref char[96] buf, string key, string file, int line) nothrow @nogc {
    if (key.length > 0) {
        size_t n = key.length < 95 ? key.length : 95;
        for (size_t i = 0; i < n; i++) buf[i] = key[i];
        buf[n] = 0;
        return buf.ptr;
    }
    snprintf(buf.ptr, buf.length, "%.*s:%d", cast(int)file.length, file.ptr, line);
    buf[95] = 0;
    return buf.ptr;
}

bool risingEdge()(bool cond, string key) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_rising_edge(_formatSdkKey(kbuf, key, "", 0), cond ? 1 : 0) != 0;
}
bool risingEdge()(long cond, string key) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_rising_edge(_formatSdkKey(kbuf, key, "", 0), cond != 0 ? 1 : 0) != 0;
}
bool fallingEdge()(bool cond, string key) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_falling_edge(_formatSdkKey(kbuf, key, "", 0), cond ? 1 : 0) != 0;
}
bool fallingEdge()(long cond, string key) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_falling_edge(_formatSdkKey(kbuf, key, "", 0), cond != 0 ? 1 : 0) != 0;
}
bool ton()(string name, bool cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, name, "", 0), cond ? 1 : 0, delay_ms) != 0;
}
bool ton()(string name, long cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, name, "", 0), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool ton()(bool cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, key, file, line), cond ? 1 : 0, delay_ms) != 0;
}
bool ton()(long cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, key, file, line), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool tof()(string name, bool cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_tof(_formatSdkKey(kbuf, name, "", 0), cond ? 1 : 0, delay_ms) != 0;
}
bool tof()(string name, long cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_tof(_formatSdkKey(kbuf, name, "", 0), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool tof()(bool cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_tof(_formatSdkKey(kbuf, key, file, line), cond ? 1 : 0, delay_ms) != 0;
}
bool tof()(long cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_tof(_formatSdkKey(kbuf, key, file, line), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool pulse()(string name, bool cond, long duration_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_pulse(_formatSdkKey(kbuf, name, "", 0), cond ? 1 : 0, duration_ms) != 0;
}
bool pulse()(string name, long cond, long duration_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_pulse(_formatSdkKey(kbuf, name, "", 0), cond != 0 ? 1 : 0, duration_ms) != 0;
}
bool pulse()(bool cond, long duration_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_pulse(_formatSdkKey(kbuf, key, file, line), cond ? 1 : 0, duration_ms) != 0;
}
bool pulse()(long cond, long duration_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_pulse(_formatSdkKey(kbuf, key, file, line), cond != 0 ? 1 : 0, duration_ms) != 0;
}
bool holdFor()(string name, bool cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, name, "", 0), cond ? 1 : 0, delay_ms) != 0;
}
bool holdFor()(string name, long cond, long delay_ms) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, name, "", 0), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool holdFor()(bool cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, key, file, line), cond ? 1 : 0, delay_ms) != 0;
}
bool holdFor()(long cond, long delay_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_ton(_formatSdkKey(kbuf, key, file, line), cond != 0 ? 1 : 0, delay_ms) != 0;
}
bool every()(long interval_ms, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_every(_formatSdkKey(kbuf, key, file, line), interval_ms) != 0;
}
double map()(double val, double inMin, double inMax, double outMin, double outMax) nothrow @nogc {
    double denom = inMax - inMin;
    if (denom == 0.0) return outMin;
    return outMin + ((val - inMin) / denom) * (outMax - outMin);
}
double constrain()(double val, double minVal, double maxVal) nothrow @nogc {
    double lo = minVal < maxVal ? minVal : maxVal;
    double hi = minVal < maxVal ? maxVal : minVal;
    if (val < lo) return lo;
    if (val > hi) return hi;
    return val;
}
double mapClamp()(double val, double inMin, double inMax, double outMin, double outMax) nothrow @nogc {
    return constrain(map(val, inMin, inMax, outMin, outMax), outMin, outMax);
}
double smooth()(string name, double rawVal, double alpha = 0.15) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_smooth(_formatSdkKey(kbuf, name, "", 0), rawVal, alpha);
}
double smooth()(double rawVal, double alpha = 0.15, string key = "", string file = __FILE__, int line = __LINE__) nothrow @nogc {
    char[96] kbuf = 0;
    return mech_sdk_smooth(_formatSdkKey(kbuf, key, file, line), rawVal, alpha);
}

// Real-Time Clock (RTC) & Schedule Helpers (POSIX localtime_r, @nogc nothrow)
string clockTime()() nothrow @nogc {
    auto p = mech_rtc_clock_time();
    if (p is null) return "00:00";
    return cast(string)p[0 .. strlen(p)];
}
string timeNow()() nothrow @nogc {
    return clockTime();
}
string clockTimeSec()() nothrow @nogc {
    auto p = mech_rtc_clock_time_sec();
    if (p is null) return "00:00:00";
    return cast(string)p[0 .. strlen(p)];
}
string clockDate()() nothrow @nogc {
    auto p = mech_rtc_clock_date();
    if (p is null) return "1970-01-01";
    return cast(string)p[0 .. strlen(p)];
}
int clockHour()() nothrow @nogc { return mech_rtc_clock_hour(); }
int clockMinute()() nothrow @nogc { return mech_rtc_clock_minute(); }
int clockSecond()() nothrow @nogc { return mech_rtc_clock_second(); }
int clockDayOfWeek()() nothrow @nogc { return mech_rtc_clock_dow(); }
int timeNowMinutes()() nothrow @nogc { return clockHour() * 60 + clockMinute(); }
bool timeIs()(const(char)[] targetHHMM) nothrow @nogc {
    return mech_rtc_time_is(targetHHMM.ptr, targetHHMM.length) != 0;
}
bool timeBetween()(const(char)[] startHHMM, const(char)[] endHHMM) nothrow @nogc {
    return mech_rtc_time_between(startHHMM.ptr, startHHMM.length, endHHMM.ptr, endHHMM.length) != 0;
}
private int _parseSdkTimeMinutes(T)(T val, bool forceHHMM = false) nothrow @nogc {
    static if (is(T : const(char)[])) {
        size_t s = 0;
        size_t e = val.length;
        while (s < e && (val[s] == ' ' || val[s] == '\t' || val[s] == '\r' || val[s] == '\n')) s++;
        while (e > s && (val[e - 1] == ' ' || val[e - 1] == '\t' || val[e - 1] == '\r' || val[e - 1] == '\n')) e--;
        const(char)[] clean = val[s .. e];
        if (clean.length == 0) return -1;
        ptrdiff_t colon = -1;
        for (size_t i = 0; i < clean.length; i++) {
            if (clean[i] == ':') { colon = cast(ptrdiff_t)i; break; }
        }
        if (colon > 0 && colon + 1 < cast(ptrdiff_t)clean.length) {
            int hh = 0;
            for (ptrdiff_t i = 0; i < colon; i++) {
                if (clean[i] >= '0' && clean[i] <= '9') hh = hh * 10 + (clean[i] - '0');
                else return -1;
            }
            int mm = 0;
            for (ptrdiff_t i = colon + 1; i < cast(ptrdiff_t)clean.length && clean[i] != ':'; i++) {
                if (clean[i] >= '0' && clean[i] <= '9') mm = mm * 10 + (clean[i] - '0');
                else return -1;
            }
            if (hh < 0 || hh > 23 || mm < 0 || mm > 59) return -1;
            return hh * 60 + mm;
        }
        int num = 0;
        for (size_t i = 0; i < clean.length; i++) {
            if (clean[i] >= '0' && clean[i] <= '9') num = num * 10 + (clean[i] - '0');
            else return -1;
        }
        if (forceHHMM || num >= 1440) {
            int hh = num / 100;
            int mm = num % 100;
            if (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59) return hh * 60 + mm;
        }
        return (num >= 0 && num < 1440) ? num : -1;
    } else {
        int num = cast(int)val;
        if (num < 0) return -1;
        if (forceHHMM || num >= 1440) {
            int hh = num / 100;
            int mm = num % 100;
            if (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59) return hh * 60 + mm;
        }
        return (num >= 0 && num < 1440) ? num : -1;
    }
}
bool timeWindow(T1, T2)(T1 startVal, T2 endVal) nothrow @nogc {
    static if (is(T1 : const(char)[]) && is(T2 : const(char)[])) {
        if (mech_rtc_time_between(startVal.ptr, startVal.length, endVal.ptr, endVal.length) != 0) {
            return true;
        }
    }
    bool useHHMM = false;
    static if (!is(T1 : const(char)[])) {
        if (cast(long)startVal >= 1440) useHHMM = true;
    }
    static if (!is(T2 : const(char)[])) {
        if (cast(long)endVal >= 1440) useHHMM = true;
    }
    int startMin = _parseSdkTimeMinutes(startVal, useHHMM);
    int endMin = _parseSdkTimeMinutes(endVal, useHHMM);
    if (startMin < 0 || endMin < 0) return false;
    int curMin = clockHour() * 60 + clockMinute();
    if (startMin <= endMin) {
        return (curMin >= startMin && curMin <= endMin);
    } else {
        // Overnight span (e.g. "17:00" to "08:00")
        return (curMin >= startMin || curMin <= endMin);
    }
}
bool dateIs()(const(char)[] targetYYYYMMDD) nothrow @nogc {
    return mech_rtc_date_is(targetYYYYMMDD.ptr, targetYYYYMMDD.length) != 0;
}

double jsonGetFloat()(string rawJson, string key, double fallback = 0.0) nothrow {
    if (rawJson.length == 0 || key.length == 0) return fallback;
    try {
        import std.json : parseJSON, JSONType;
        import std.string : strip;
        import std.conv : to;
        auto j = parseJSON(rawJson);
        if (j.type == JSONType.object && (key in j.object)) {
            auto v = j.object[key];
            if (v.type == JSONType.float_) return v.floating;
            if (v.type == JSONType.integer) return cast(double)v.integer;
            if (v.type == JSONType.uinteger) return cast(double)v.uinteger;
            if (v.type == JSONType.true_) return 1.0;
            if (v.type == JSONType.false_) return 0.0;
            if (v.type == JSONType.string) return v.str.strip().to!double;
        }
    } catch (Throwable) {}
    return fallback;
}

long jsonGetInt()(string rawJson, string key, long fallback = 0) nothrow {
    if (rawJson.length == 0 || key.length == 0) return fallback;
    try {
        import std.json : parseJSON, JSONType;
        import std.string : strip;
        import std.conv : to;
        auto j = parseJSON(rawJson);
        if (j.type == JSONType.object && (key in j.object)) {
            auto v = j.object[key];
            if (v.type == JSONType.integer) return v.integer;
            if (v.type == JSONType.uinteger) return cast(long)v.uinteger;
            if (v.type == JSONType.float_) return cast(long)v.floating;
            if (v.type == JSONType.true_) return 1;
            if (v.type == JSONType.false_) return 0;
            if (v.type == JSONType.string) return cast(long)v.str.strip().to!double;
        }
    } catch (Throwable) {}
    return fallback;
}

string jsonGetStr()(string rawJson, string key, string fallback = "") nothrow {
    if (rawJson.length == 0 || key.length == 0) return fallback;
    try {
        import std.json : parseJSON, JSONType;
        import std.conv : to;
        import std.format : format;
        auto j = parseJSON(rawJson);
        if (j.type == JSONType.object && (key in j.object)) {
            auto v = j.object[key];
            if (v.type == JSONType.string) return v.str;
            if (v.type == JSONType.integer) return v.integer.to!string;
            if (v.type == JSONType.uinteger) return v.uinteger.to!string;
            if (v.type == JSONType.float_) return format("%g", v.floating);
            if (v.type == JSONType.true_) return "true";
            if (v.type == JSONType.false_) return "false";
        }
    } catch (Throwable) {}
    return fallback;
}

void mech_print()(string s) nothrow {
    try { mech_block_print(_mechStrz(s)); } catch (Throwable) {}
}

void mech_log()(string s) nothrow {
    mech_print(s);
}

int call_block()(string name) nothrow {
    try { return mech_call_block(_mechStrz(name)); } catch (Throwable) { return -1; }
}

int call()(string name) nothrow {
    return call_block(name);
}

struct MechHalAccessor {
    void sync_io()() nothrow { mech_hal_sync_io(); }
    string profile()() nothrow @nogc {
        auto p = mech_hal_profile();
        if (p is null) return "GENERIC_LINUX_X86";
        return cast(string)p[0 .. strlen(p)];
    }
    void lcd()(const(char)[] line1, const(char)[] line2 = "") nothrow @nogc {
        char[17] l1 = 0;
        char[17] l2 = 0;
        size_t n1 = line1.length < 16 ? line1.length : 16;
        size_t n2 = line2.length < 16 ? line2.length : 16;
        for (size_t i = 0; i < n1; i++) l1[i] = line1[i];
        for (size_t i = 0; i < n2; i++) l2[i] = line2[i];
        mech_hal_beckhoff_lcd(l1.ptr, l2.ptr);
    }
    void lcdReset()() nothrow @nogc {
        mech_hal_beckhoff_lcd_reset();
    }
    string navKey()() nothrow @nogc {
        auto p = mech_hal_beckhoff_nav_key();
        if (p is null) return "NONE";
        return cast(string)p[0 .. strlen(p)];
    }
    int railCount()() nothrow @nogc {
        return mech_hal_beckhoff_rail_count();
    }
    string railState()() nothrow @nogc {
        auto p = mech_hal_beckhoff_rail_state();
        if (p is null) return "SIM";
        return cast(string)p[0 .. strlen(p)];
    }
    bool rpiRead()(int bcmPin) nothrow @nogc {
        return mech_hal_rpi_read(bcmPin) != 0;
    }
    void rpiWrite()(int bcmPin, bool state) nothrow @nogc {
        mech_hal_rpi_write(bcmPin, state ? 1 : 0);
    }
    void rpiWrite()(int bcmPin, long state) nothrow @nogc {
        mech_hal_rpi_write(bcmPin, state != 0 ? 1 : 0);
    }
    int rpiMode()(int bcmPin, const(char)[] mode) nothrow @nogc {
        char[32] buf = 0;
        size_t n = mode.length < 31 ? mode.length : 31;
        for (size_t i = 0; i < n; i++) buf[i] = mode[i];
        buf[n] = 0;
        return mech_hal_rpi_mode(bcmPin, buf.ptr);
    }
    void rpiPwm()(int channel, double dutyPct) nothrow @nogc {
        mech_hal_rpi_pwm(channel, dutyPct);
    }
    double rpiTempF()(int sensorIdx = 0) nothrow @nogc {
        return mech_hal_rpi_temp_f(sensorIdx);
    }
    double ramMb()() nothrow @nogc {
        return mech_hal_ram_mb();
    }
    double ramLimitMb()() nothrow @nogc {
        return mech_hal_ram_limit_mb();
    }
    double uptimeMs()() nothrow @nogc {
        return mech_hal_uptime_ms();
    }
    void safeOff()() nothrow {
        mech_hal_safe_off();
    }
    void restartService()() nothrow {
        mech_hal_restart_service();
    }
}
alias HalHelper = MechHalAccessor;
enum hal = MechHalAccessor();

struct SerialPort {
    int portIdx = 2;
    void begin()(long baud = 115200, string devPath = "") nothrow {
        if (devPath.length > 0) {
            try { mech_serial_begin(portIdx, cast(int)baud, _mechStrz(devPath)); } catch (Throwable) {}
        } else {
            mech_serial_begin(portIdx, cast(int)baud, null);
        }
    }
    void close()() nothrow @nogc { mech_serial_close(portIdx); }
    bool isOpen()() nothrow @nogc { return mech_serial_is_open(portIdx) != 0; }
    ulong reconnectCount()() nothrow @nogc { return mech_serial_reconnect_count(portIdx); }
    string devicePath()() nothrow {
        auto p = mech_serial_open_path(portIdx);
        if (p is null) return "";
        try { return _mechFromStrz(p); } catch (Throwable) { return ""; }
    }
    void send()(const(char)[] data) nothrow @nogc { mech_serial_write(portIdx, data.ptr, data.length); }
    void print()(const(char)[] data) nothrow @nogc { mech_serial_write(portIdx, data.ptr, data.length); }
    void println()(const(char)[] data) nothrow @nogc {
        mech_serial_write(portIdx, data.ptr, data.length);
        enum string nl = "\r\n";
        mech_serial_write(portIdx, nl.ptr, nl.length);
    }
    void write()(const(char)[] data) nothrow @nogc { mech_serial_write(portIdx, data.ptr, data.length); }
    string readLine()() nothrow {
        auto p = mech_serial_read_line(portIdx);
        if (p is null) return "";
        try { return _mechFromStrz(p); } catch (Throwable) { return ""; }
    }
    string read()() nothrow {
        return readLine();
    }
    int available()() nothrow @nogc { return mech_serial_available(portIdx); }
}
alias UsbSerialHelper = SerialPort;
alias SerialPortHelper = SerialPort;
enum serial0 = SerialPort(0);
enum serial1 = SerialPort(1);
enum usb0 = SerialPort(2);
enum serial_acm0 = SerialPort(2);
enum serial_usb0 = SerialPort(3);

struct MechDeviceSerialAccessor {
    int send()(string devId, string data) nothrow {
        try { return mech_device_serial_send(_mechStrz(devId), _mechStrz(data)); } catch (Throwable) { return 0; }
    }
    int write()(string devId, string data) nothrow {
        return send(devId, data);
    }
    string readLine()(string devId) nothrow {
        try {
            auto p = mech_device_serial_read_line(_mechStrz(devId));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    string read()(string devId) nothrow {
        return readLine(devId);
    }
}
enum serial = MechDeviceSerialAccessor();

struct EthInterface {
    int nicIdx;
    void send()(const(char)[] target, const(char)[] payload) nothrow @nogc {
        char[96] tbuf = 0;
        size_t n = target.length < 95 ? target.length : 95;
        for (size_t i = 0; i < n; i++) tbuf[i] = target[i];
        tbuf[n] = 0;
        mech_eth_send(nicIdx, tbuf.ptr, payload.ptr, payload.length);
    }
    void send()(const(char)[] ip, long port, const(char)[] payload) nothrow @nogc {
        sendUdp(ip, port, payload);
    }
    void sendUdp()(const(char)[] ip, long port, const(char)[] payload) nothrow @nogc {
        char[64] ibuf = 0;
        size_t n = ip.length < 63 ? ip.length : 63;
        for (size_t i = 0; i < n; i++) ibuf[i] = ip[i];
        ibuf[n] = 0;
        mech_eth_send_udp(nicIdx, ibuf.ptr, cast(ushort)port, payload.ptr, payload.length);
    }
    void sendTo()(const(ubyte)[] data, const(char)[] ip, long port) nothrow @nogc {
        sendUdp(ip, port, cast(const(char)[])data);
    }
    void sendTo()(const(char)[] data, const(char)[] ip, long port) nothrow @nogc {
        sendUdp(ip, port, data);
    }
    string read()() nothrow {
        auto p = mech_eth_read(nicIdx);
        if (p is null) return "";
        try { return _mechFromStrz(p); } catch (Throwable) { return ""; }
    }
    string lastSender()() nothrow {
        auto p = mech_eth_last_sender(nicIdx);
        if (p is null) return "";
        try { return _mechFromStrz(p); } catch (Throwable) { return ""; }
    }
}
enum eth0 = EthInterface(0);
enum eth1 = EthInterface(1);
enum eth2 = EthInterface(2);
enum wan0 = EthInterface(3);

struct CanBus {
    int busIdx;
    void send()(long canId, const(ubyte)[] data) nothrow @nogc {
        mech_can_send(busIdx, cast(uint)canId, data.ptr, data.length);
    }
    void send()(long canId, const(int)[] data) nothrow @nogc {
        ubyte[8] buf = 0;
        size_t n = data.length <= 8 ? data.length : 8;
        for (size_t i = 0; i < n; i++) buf[i] = cast(ubyte)(data[i] & 0xFF);
        mech_can_send(busIdx, cast(uint)canId, buf.ptr, n);
    }
    void send()(long canId, const(long)[] data) nothrow @nogc {
        ubyte[8] buf = 0;
        size_t n = data.length <= 8 ? data.length : 8;
        for (size_t i = 0; i < n; i++) buf[i] = cast(ubyte)(data[i] & 0xFF);
        mech_can_send(busIdx, cast(uint)canId, buf.ptr, n);
    }
    void send()(long canId, const(char)[] payload) nothrow @nogc {
        mech_can_send(busIdx, cast(uint)canId, cast(const(ubyte)*)payload.ptr, payload.length);
    }
    void write()(long canId, const(ubyte)[] data) nothrow @nogc {
        mech_can_send(busIdx, cast(uint)canId, data.ptr, data.length);
    }
    void write()(long canId, const(int)[] data) nothrow @nogc {
        send(canId, data);
    }
    void write()(long canId, const(long)[] data) nothrow @nogc {
        send(canId, data);
    }
    CanFrame read()() nothrow @nogc {
        return mech_can_read(busIdx);
    }
    CanFrame read()(long canId) nothrow @nogc {
        return mech_can_read_id(busIdx, cast(uint)canId);
    }
    bool read()(ref CanFrame f) nothrow @nogc {
        f = mech_can_read(busIdx);
        return f.valid;
    }
}
enum can0 = CanBus(0);
enum can1 = CanBus(1);

struct MechCurveAccessor {
    double eval()(string profileName, double elapsedSec) nothrow {
        try { return mech_curve_eval(_mechStrz(profileName), elapsedSec); } catch (Throwable) { return 0.0; }
    }
}
enum curve = MechCurveAccessor();

struct MechPidAccessor {
    double compute()(string pidName, double pv, double sp, double dt = 0.0) nothrow {
        try { return mech_ctrl_pid(_mechStrz(pidName), pv, sp, dt); } catch (Throwable) { return 0.0; }
    }
}
enum pid = MechPidAccessor();

struct MechCtrlAccessor {
    double profile()(string cardId, double pv = double.nan, string cmd = "") nothrow {
        try { return mech_ctrl_profile(_mechStrz(cardId), pv, _mechStrz(cmd)); } catch (Throwable) { return 0.0; }
    }
    double pid()(string cardId, double pv, double sp, double dt = 0.0) nothrow {
        try { return mech_ctrl_pid(_mechStrz(cardId), pv, sp, dt); } catch (Throwable) { return 0.0; }
    }
    void pidTunings()(string name, double kp, double ki, double kd) nothrow {
        try { mech_ctrl_pid_tunings(_mechStrz(name), kp, ki, kd); } catch (Throwable) {}
    }
    void pidSetKp()(string name, double kp) nothrow {
        try { mech_ctrl_pid_set_kp(_mechStrz(name), kp); } catch (Throwable) {}
    }
    void pidSetKi()(string name, double ki) nothrow {
        try { mech_ctrl_pid_set_ki(_mechStrz(name), ki); } catch (Throwable) {}
    }
    void pidSetKd()(string name, double kd) nothrow {
        try { mech_ctrl_pid_set_kd(_mechStrz(name), kd); } catch (Throwable) {}
    }
    void pidLimits()(string name, double minOut, double maxOut) nothrow {
        try { mech_ctrl_pid_limits(_mechStrz(name), minOut, maxOut); } catch (Throwable) {}
    }
    void pidReset()(string name) nothrow {
        try { mech_ctrl_pid_reset(_mechStrz(name)); } catch (Throwable) {}
    }
    double ramp()(string cardId, double target, double dt = 0.0, double initVal = double.nan) nothrow {
        try { return mech_ctrl_ramp(_mechStrz(cardId), target, dt, initVal); } catch (Throwable) { return target; }
    }
    int ssr()(string cardId, double dutyPct) nothrow {
        try { return mech_ctrl_ssr(_mechStrz(cardId), dutyPct); } catch (Throwable) { return 0; }
    }
    int hysteresis()(string cardId, double pv, double sp) nothrow {
        try { return mech_ctrl_hysteresis(_mechStrz(cardId), pv, sp); } catch (Throwable) { return 0; }
    }
}
enum ctrl = MechCtrlAccessor();

extern(C) bool mech_net_discord(const(char)* url, const(char)* message) nothrow;

struct MechNetAccessor {
    bool discord()(string webhookUrl, string message) nothrow {
        try { return mech_net_discord(_mechStrz(webhookUrl), _mechStrz(message)); } catch (Throwable) { return false; }
    }
}
enum net = MechNetAccessor();

struct MechLutAccessor {
    double interp()(string name, double x) nothrow {
        try { return mech_lut_interp(_mechStrz(name), x); } catch (Throwable) { return x; }
    }
    void setPoint()(string name, double x, double y) nothrow {
        try { mech_lut_set_point(_mechStrz(name), x, y); } catch (Throwable) {}
    }
}
enum lut = MechLutAccessor();

struct MechArrAccessor {
    void push()(string name, double sample, long maxLen = 256) nothrow {
        try { mech_arr_push(_mechStrz(name), sample, cast(int)maxLen); } catch (Throwable) {}
    }
    double mean()(string name) nothrow {
        try { return mech_arr_mean(_mechStrz(name)); } catch (Throwable) { return 0.0; }
    }
    double rms()(string name) nothrow {
        try { return mech_arr_rms(_mechStrz(name)); } catch (Throwable) { return 0.0; }
    }
    double std()(string name) nothrow {
        try { return mech_arr_std(_mechStrz(name)); } catch (Throwable) { return 0.0; }
    }
    double peakToPeak()(string name) nothrow {
        try { return mech_arr_peak_to_peak(_mechStrz(name)); } catch (Throwable) { return 0.0; }
    }
    double crestFactor()(string name) nothrow {
        try { return mech_arr_crest_factor(_mechStrz(name)); } catch (Throwable) { return 0.0; }
    }
    void clear()(string name) nothrow {
        try { mech_arr_clear(_mechStrz(name)); } catch (Throwable) {}
    }
}
enum arr = MechArrAccessor();

struct MechDfHandle {
    string name;
    void push()(string jsonRow) nothrow {
        try { mech_df_push_json(_mechStrz(name), _mechStrz(jsonRow)); } catch (Throwable) {}
    }
    void push()(double[string] row) nothrow {
        try {
            const(char)*[64] cnames;
            double[64] cvals;
            int n = 0;
            foreach (k, v; row) {
                if (n >= 64) break;
                cnames[n] = _mechStrz(k);
                cvals[n] = v;
                n++;
            }
            if (n > 0) mech_df_push_cols(_mechStrz(name), n, cnames.ptr, cvals.ptr);
        } catch (Throwable) {}
    }
    void push(J)(J row) nothrow if (!is(J : const(char)[]) && !is(J == double[string])) {
        try { mech_df_push_json(_mechStrz(name), _mechStrz(row.toString())); } catch (Throwable) {}
    }
    double getFloat()(long rowIdx, string colName) nothrow {
        try { return mech_df_get_float(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName)); } catch (Throwable) { return 0.0; }
    }
    long getInt()(long rowIdx, string colName) nothrow {
        try { return mech_df_get_int(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName)); } catch (Throwable) { return 0; }
    }
    string getString()(long rowIdx, string colName) nothrow {
        try {
            auto p = mech_df_get_str(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    void set(T)(long rowIdx, string colName, T val) nothrow {
        try {
            static if (is(T : const(char)[])) {
                string s = val.idup;
                mech_df_set_cell(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName), _mechStrz(s), 0.0, 0);
            } else static if (is(T == bool)) {
                string s = val ? "true" : "false";
                mech_df_set_cell(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName), _mechStrz(s), val ? 1.0 : 0.0, 1);
            } else {
                double nv = cast(double)val;
                string s = _mechValToStr(val);
                mech_df_set_cell(_mechStrz(name), cast(int)rowIdx, _mechStrz(colName), _mechStrz(s), nv, 1);
            }
        } catch (Throwable) {}
    }
    int popOldest()() nothrow {
        try { return mech_df_pop_oldest(_mechStrz(name)); } catch (Throwable) { return 0; }
    }
    int count()() nothrow {
        try { return mech_df_count(_mechStrz(name)); } catch (Throwable) { return 0; }
    }
    void clear()() nothrow {
        try { mech_df_clear(_mechStrz(name)); } catch (Throwable) {}
    }
    double mean()(string colName, long lastNRows = 0) nothrow {
        try { return mech_df_mean(_mechStrz(name), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
    double min()(string colName, long lastNRows = 0) nothrow {
        try { return mech_df_min(_mechStrz(name), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
    double max()(string colName, long lastNRows = 0) nothrow {
        try { return mech_df_max(_mechStrz(name), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
}

struct MechDfAccessor {
    MechDfHandle opCall()(string dfName) nothrow {
        return MechDfHandle(dfName);
    }
    void push()(string dfName, string jsonRow) nothrow {
        try { mech_df_push_json(_mechStrz(dfName), _mechStrz(jsonRow)); } catch (Throwable) {}
    }
    void push()(string dfName, double[string] row) nothrow {
        try {
            const(char)*[64] cnames;
            double[64] cvals;
            int n = 0;
            foreach (k, v; row) {
                if (n >= 64) break;
                cnames[n] = _mechStrz(k);
                cvals[n] = v;
                n++;
            }
            if (n > 0) {
                mech_df_push_cols(_mechStrz(dfName), n, cnames.ptr, cvals.ptr);
            }
        } catch (Throwable) {}
    }
    void push()(string dfName, string[] cols, double[] vals, long maxRows = 2048) nothrow {
        try {
            const(char)*[64] cnames;
            double[64] cvals;
            int n = 0;
            for (size_t i = 0; i < cols.length && i < vals.length && n < 64; i++) {
                cnames[n] = _mechStrz(cols[i]);
                cvals[n] = vals[i];
                n++;
            }
            if (n > 0) {
                mech_df_push_cols(_mechStrz(dfName), n, cnames.ptr, cvals.ptr);
            }
        } catch (Throwable) {}
    }
    double getFloat()(string dfName, long rowIdx, string colName) nothrow {
        try { return mech_df_get_float(_mechStrz(dfName), cast(int)rowIdx, _mechStrz(colName)); } catch (Throwable) { return 0.0; }
    }
    long getInt()(string dfName, long rowIdx, string colName) nothrow {
        try { return mech_df_get_int(_mechStrz(dfName), cast(int)rowIdx, _mechStrz(colName)); } catch (Throwable) { return 0; }
    }
    string getString()(string dfName, long rowIdx, string colName) nothrow {
        try {
            auto p = mech_df_get_str(_mechStrz(dfName), cast(int)rowIdx, _mechStrz(colName));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    void set(T)(string dfName, long rowIdx, string colName, T val) nothrow {
        MechDfHandle(dfName).set(rowIdx, colName, val);
    }
    int popOldest()(string dfName) nothrow {
        try { return mech_df_pop_oldest(_mechStrz(dfName)); } catch (Throwable) { return 0; }
    }
    double mean()(string dfName, string colName, long lastNRows = 0) nothrow {
        try { return mech_df_mean(_mechStrz(dfName), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
    double min()(string dfName, string colName, long lastNRows = 0) nothrow {
        try { return mech_df_min(_mechStrz(dfName), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
    double max()(string dfName, string colName, long lastNRows = 0) nothrow {
        try { return mech_df_max(_mechStrz(dfName), _mechStrz(colName), cast(int)lastNRows); } catch (Throwable) { return 0.0; }
    }
    int count()(string dfName) nothrow {
        try { return mech_df_count(_mechStrz(dfName)); } catch (Throwable) { return 0; }
    }
    void clear()(string dfName) nothrow {
        try { mech_df_clear(_mechStrz(dfName)); } catch (Throwable) {}
    }
}
enum df = MechDfAccessor.init;

struct MechDbAccessor {
    void push()(string connId, string tableName, string jsonPayload) nothrow {
        try { mech_db_push(_mechStrz(connId), _mechStrz(tableName), _mechStrz(jsonPayload)); } catch (Throwable) {}
    }
    void push()(string connId, string tableName, double[string] row) nothrow {
        try {
            import std.json : JSONValue, parseJSON;
            JSONValue j = parseJSON("{}");
            foreach (k, v; row) j[k] = JSONValue(v);
            mech_db_push(_mechStrz(connId), _mechStrz(tableName), _mechStrz(j.toString()));
        } catch (Throwable) {}
    }
    void push(J)(string connId, string tableName, J row) nothrow if (!is(J : const(char)[]) && !is(J == double[string])) {
        try { mech_db_push(_mechStrz(connId), _mechStrz(tableName), _mechStrz(row.toString())); } catch (Throwable) {}
    }
    int flushDataFrame()(string connId, string tableName, string dfName, bool clearAfter = true) nothrow {
        try { return mech_db_flush_dataframe(_mechStrz(connId), _mechStrz(tableName), _mechStrz(dfName), clearAfter ? 1 : 0); } catch (Throwable) { return 0; }
    }
    auto query()(string connId, string sqlQuery) nothrow {
        import std.json : JSONValue, JSONType, parseJSON;
        try {
            auto p = mech_db_query(_mechStrz(connId), _mechStrz(sqlQuery));
            if (p !is null) {
                auto j = parseJSON(_mechFromStrz(p));
                if (j.type == JSONType.array) return j.array;
            }
        } catch (Throwable) {}
        JSONValue[] empty;
        return empty;
    }
    string queryJson()(string connId, string sqlQuery) nothrow {
        try {
            auto p = mech_db_query(_mechStrz(connId), _mechStrz(sqlQuery));
            return p !is null ? _mechFromStrz(p) : "[]";
        } catch (Throwable) { return "[]"; }
    }
    bool exec()(string connId, string sqlStmt) nothrow {
        try { return mech_db_exec(_mechStrz(connId), _mechStrz(sqlStmt)) != 0; } catch (Throwable) { return false; }
    }
}
enum db = MechDbAccessor.init;

struct MechProcAccessor {
    bool spawn()(string processId, string tokenId = "") nothrow {
        try { return mech_proc_spawn(_mechStrz(processId), _mechStrz(tokenId)) != 0; } catch (Throwable) { return false; }
    }
    bool isStationFree()(string processId, string colId) nothrow {
        try { return mech_proc_is_station_free(_mechStrz(processId), _mechStrz(colId)) != 0; } catch (Throwable) { return false; }
    }
    int activeCount()(string processId) nothrow {
        try { return mech_proc_active_count(_mechStrz(processId)); } catch (Throwable) { return 0; }
    }
    void pause()(string processId) nothrow {
        try { mech_proc_pause(_mechStrz(processId)); } catch (Throwable) {}
    }
    void resume()(string processId) nothrow {
        try { mech_proc_resume(_mechStrz(processId)); } catch (Throwable) {}
    }
    void reset()(string processId) nothrow {
        try { mech_proc_reset(_mechStrz(processId)); } catch (Throwable) {}
    }
}
enum proc = MechProcAccessor.init;

struct MechMlAccessor {
    bool trainIsolationForest()(string dfName, long numTrees = 100, long sampleSize = 256) nothrow {
        try { return mech_ml_train_iforest(_mechStrz(dfName), cast(int)numTrees, cast(int)sampleSize) != 0; } catch (Throwable) { return false; }
    }
    double isolationScore()(string dfName, double[string] liveRow) nothrow {
        try {
            const(char)*[64] cnames;
            double[64] cvals;
            int n = 0;
            foreach (k, v; liveRow) {
                if (n >= 64) break;
                cnames[n] = _mechStrz(k);
                cvals[n] = v;
                n++;
            }
            if (n == 0) return 0.0;
            return mech_ml_isolation_score(_mechStrz(dfName), n, cnames.ptr, cvals.ptr);
        } catch (Throwable) { return 0.0; }
    }
    double anomalyScore()(string dfName, double[string] liveRow) nothrow {
        return isolationScore(dfName, liveRow);
    }
    double anomalyScore()(string dfName, double[] vals) nothrow {
        try {
            const(char)*[64] cnames;
            double[64] cvals;
            int n = 0;
            for (size_t i = 0; i < vals.length && n < 64; i++) {
                cnames[n] = null;
                cvals[n] = vals[i];
                n++;
            }
            if (n == 0) return 0.0;
            return mech_ml_isolation_score(_mechStrz(dfName), n, cnames.ptr, cvals.ptr);
        } catch (Throwable) { return 0.0; }
    }
}
enum ml = MechMlAccessor();

struct MechAiAccessor {
    string ask()(string profileId, string prompt) nothrow {
        try {
            auto p = mech_ai_ask(_mechStrz(profileId), _mechStrz(prompt));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
}
enum ai = MechAiAccessor();

struct MechDevRpcAccessor {
    string rpc_call()(string targetNode, string blockName, string testArgs = "") nothrow {
        try {
            auto p = mech_dev_rpc_call(_mechStrz(targetNode), _mechStrz(blockName), _mechStrz(testArgs));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    bool rpc_set_global(T)(string targetNode, string varName, T value) nothrow {
        try {
            static if (is(T == bool)) {
                string valStr = value ? "true" : "false";
            } else {
                string valStr = _mechValToStr(value);
            }
            return mech_dev_rpc_set_global(_mechStrz(targetNode), _mechStrz(varName), _mechStrz(valStr)) != 0;
        } catch (Throwable) { return false; }
    }
    double rpc_get_float()(string targetNode, string varName) nothrow {
        try {
            return mech_dev_rpc_get_float(_mechStrz(targetNode), _mechStrz(varName));
        } catch (Throwable) { return 0.0; }
    }
    double rpc_get_global()(string targetNode, string varName) nothrow {
        return rpc_get_float(targetNode, varName);
    }
    string rpc_get_str()(string targetNode, string varName) nothrow {
        try {
            auto p = mech_dev_rpc_get_str(_mechStrz(targetNode), _mechStrz(varName));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    bool push(T)(string targetNode, string varPath, T value) nothrow {
        return rpc_set_global(targetNode, varPath, value);
    }
    double getFloat()(string targetNode, string varPath) nothrow {
        return rpc_get_float(targetNode, varPath);
    }
    /// true if the most recent dev.* / peer.* call on THIS thread got a valid reply
    bool last_ok()() nothrow @nogc { return mech_dev_rpc_last_ok() != 0; }
    double rpc_get_float_or()(string targetNode, string varName, double fallback) nothrow {
        double v = rpc_get_float(targetNode, varName);
        return last_ok() ? v : fallback;
    }
    bool isOnline()(string deviceId) nothrow {
        try { return mech_dev_is_online(_mechStrz(deviceId)) != 0; } catch (Throwable) { return false; }
    }
    double staleMs()(string deviceId) nothrow {
        try { return mech_dev_stale_ms(_mechStrz(deviceId)); } catch (Throwable) { return 999999999.0; }
    }
    bool post()(string nameOrUrl, string message, string extra = "") nothrow {
        try { return mech_webhook_send(_mechStrz(nameOrUrl), _mechStrz(message)) != 0; } catch (Throwable) { return false; }
    }
    bool api_call()(string nameOrUrl, string message) nothrow {
        try { return mech_webhook_send(_mechStrz(nameOrUrl), _mechStrz(message)) != 0; } catch (Throwable) { return false; }
    }
}
alias DevHelper = MechDevRpcAccessor;
enum dev = MechDevRpcAccessor();

struct MechWebhookAccessor {
    bool send()(string name, string message) nothrow {
        try { return mech_webhook_send(_mechStrz(name), _mechStrz(message)) != 0; } catch (Throwable) { return false; }
    }
    int queueDepth()() nothrow @nogc {
        return mech_webhook_queue_depth();
    }
}
enum webhook = MechWebhookAccessor();

// Fleet RPC transport is bounded: connect <= 200 ms, GVL get/set reply <= 200 ms,
// rpc_call reply <= 1000 ms. After any failure the endpoint is skipped for 5 s
// (calls fail in ~1 us). ALWAYS check peer.lastOk() or use getFloatOr() for
// control decisions: an offline peer returns 0.0, which is NOT a valid sensor value.
struct MechPeerAccessor {
    bool push(T)(string targetNode, string varPath, T value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool set(T)(string targetNode, string varPath, T value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool setFloat()(string targetNode, string varPath, double value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool setInt()(string targetNode, string varPath, long value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool setBool()(string targetNode, string varPath, bool value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool setStr()(string targetNode, string varPath, string value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    bool setString()(string targetNode, string varPath, string value) nothrow {
        return dev.rpc_set_global(targetNode, varPath, value);
    }
    double getFloat()(string targetNode, string varPath) nothrow {
        return dev.rpc_get_float(targetNode, varPath);
    }
    double getFloatOr()(string targetNode, string varPath, double fallback) nothrow {
        double v = dev.rpc_get_float(targetNode, varPath);
        return dev.last_ok() ? v : fallback;
    }
    long getInt()(string targetNode, string varPath) nothrow {
        return cast(long)dev.rpc_get_float(targetNode, varPath);
    }
    long getIntOr()(string targetNode, string varPath, long fallback) nothrow {
        double v = dev.rpc_get_float(targetNode, varPath);
        return dev.last_ok() ? cast(long)v : fallback;
    }
    bool getBool()(string targetNode, string varPath) nothrow {
        // Single round trip: rpc_get_float() already maps "true"/"false" strings
        return dev.rpc_get_float(targetNode, varPath) != 0.0;
    }
    bool getBoolOr()(string targetNode, string varPath, bool fallback) nothrow {
        double v = dev.rpc_get_float(targetNode, varPath);
        return dev.last_ok() ? (v != 0.0) : fallback;
    }
    string getString()(string targetNode, string varPath) nothrow {
        return dev.rpc_get_str(targetNode, varPath);
    }
    string getStr()(string targetNode, string varPath) nothrow {
        return dev.rpc_get_str(targetNode, varPath);
    }
    string call()(string targetNode, string blockName, string testArgs = "") nothrow {
        return dev.rpc_call(targetNode, blockName, testArgs);
    }
    bool isOnline()(string deviceId) nothrow {
        return dev.isOnline(deviceId);
    }
    double staleMs()(string deviceId) nothrow {
        return dev.staleMs(deviceId);
    }
    bool lastOk()() nothrow @nogc { return mech_dev_rpc_last_ok() != 0; }
    bool ok()() nothrow @nogc { return mech_dev_rpc_last_ok() != 0; }
}
alias PeerHelper = MechPeerAccessor;
enum peer = MechPeerAccessor();

// Built-in Non-Blocking PLC Timer, Edge & Control Helper SDK (plc.*)
struct PlcHelper {
    bool ton(T)(string id, T input, long preset_ms) nothrow {
        try { return mech_sdk_ton(_mechStrz(id), input ? 1 : 0, preset_ms) != 0; } catch (Throwable) { return false; }
    }
    bool tof(T)(string id, T input, long preset_ms) nothrow {
        try { return mech_sdk_tof(_mechStrz(id), input ? 1 : 0, preset_ms) != 0; } catch (Throwable) { return false; }
    }
    bool tp(T)(string id, T trigger, long pulse_ms) nothrow {
        try { return mech_sdk_pulse(_mechStrz(id), trigger ? 1 : 0, pulse_ms) != 0; } catch (Throwable) { return false; }
    }
    bool r_trig(T)(string id, T clk) nothrow {
        try { return mech_sdk_rising_edge(_mechStrz(id), clk ? 1 : 0) != 0; } catch (Throwable) { return false; }
    }
    bool f_trig(T)(string id, T clk) nothrow {
        try { return mech_sdk_falling_edge(_mechStrz(id), clk ? 1 : 0) != 0; } catch (Throwable) { return false; }
    }
    bool hysteresis()(string id, double pv, double setpoint, double deadband) nothrow {
        try { return mech_sdk_hysteresis(_mechStrz(id), pv, setpoint, deadband) != 0; } catch (Throwable) { return false; }
    }
    double scale()(double raw, double in_min, double in_max, double out_min, double out_max, bool clamp = false) nothrow @nogc {
        double span = in_max - in_min;
        if (span == 0.0) return out_min;
        double ratio = (raw - in_min) / span;
        double val = out_min + ratio * (out_max - out_min);
        if (clamp) {
            double lo = out_min < out_max ? out_min : out_max;
            double hi = out_min > out_max ? out_min : out_max;
            if (val < lo) val = lo;
            if (val > hi) val = hi;
        }
        return val;
    }
    double pid()(string id, double pv, double sp, double kp, double ki, double kd, double out_min = 0.0, double out_max = 100.0) nothrow {
        try { return mech_sdk_pid(_mechStrz(id), pv, sp, kp, ki, kd, out_min, out_max); } catch (Throwable) { return 0.0; }
    }
}
enum plc = PlcHelper();

string _mechToLowerAscii()(string s) pure nothrow {
    char[] r;
    foreach (char c; s) {
        r ~= (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
    }
    return cast(string)r;
}
` ~ `
// ============================================================================
// Wave 2.4 Non-Blocking Arduino-Style Scan Timing & Edge Helpers (@nogc nothrow, ZERO D TLS)
// ============================================================================
struct TimerState {
    size_t siteId;
    ubyte  used;
    ubyte  initialized;
    ubyte  active;
    ubyte  prevSignal;
    ubyte  pulsing;
    ulong  startNs;
    ulong  untilNs;
}

private __gshared TimerState[256] _g_mech_scan_timer_table;
private __gshared uint            _g_mech_scan_timer_gen = 0U;

private TimerState* _mechResolveTimerSlot(size_t site) nothrow @nogc {
    uint curGen = mech_sdk_get_reset_gen();
    if (_g_mech_scan_timer_gen != curGen) {
        memset(_g_mech_scan_timer_table.ptr, 0, _g_mech_scan_timer_table.sizeof);
        _g_mech_scan_timer_gen = curGen;
    }
    size_t h = ((site ^ (site >> 16)) * 2654435761UL) & 255UL;
    for (size_t probe = 0; probe < 256; ++probe) {
        size_t idx = (h + probe) & 255UL;
        auto st = &_g_mech_scan_timer_table[idx];
        if (st.used == 0) {
            st.used   = 1;
            st.siteId = site;
            return st;
        }
        if (st.siteId == site) {
            return st;
        }
    }
    return &_g_mech_scan_timer_table[h];
}

/// Self-resetting non-blocking On-Delay (TON) check.
bool heldFor(bool condition, uint delayMs, size_t site = __LINE__) nothrow @nogc {
    auto st = _mechResolveTimerSlot(site ^ 0x1000_0000UL);
    if (!condition) {
        st.active  = 0;
        st.startNs = 0;
        return false;
    }
    ulong nowNs = mech_sdk_get_scan_ns();
    if (st.active == 0) {
        st.active  = 1;
        st.startNs = nowNs;
        return (delayMs == 0U);
    }
    ulong reqNs = cast(ulong)delayMs * 1_000_000UL;
    return (nowNs >= st.startNs) && ((nowNs - st.startNs) >= reqNs);
}

/// Non-blocking Rising-Edge Pulse (TP).
bool pulseFor(bool trigger, uint pulseMs, size_t site = __LINE__) nothrow @nogc {
    auto st = _mechResolveTimerSlot(site ^ 0x2000_0000UL);
    ulong nowNs = mech_sdk_get_scan_ns();
    bool prev   = (st.initialized != 0) ? (st.prevSignal != 0) : false;
    st.initialized = 1;
    st.prevSignal  = trigger ? 1 : 0;

    if (trigger && !prev && st.pulsing == 0) {
        if (pulseMs > 0U) {
            st.pulsing = 1;
            st.untilNs = nowNs + cast(ulong)pulseMs * 1_000_000UL;
        }
    }
    if (st.pulsing != 0) {
        if (nowNs < st.untilNs) {
            return true;
        }
        st.pulsing = 0;
    }
    return false;
}

/// Clean 1-scan Rising Edge detector (R_TRIG).
bool risingEdge(bool signal, size_t site = __LINE__) nothrow @nogc {
    auto st   = _mechResolveTimerSlot(site ^ 0x3000_0000UL);
    bool prev = (st.initialized != 0) ? (st.prevSignal != 0) : false;
    st.initialized = 1;
    st.prevSignal  = signal ? 1 : 0;
    return signal && !prev;
}
bool risingEdge(long signal, size_t site = __LINE__) nothrow @nogc {
    return risingEdge(signal != 0, site);
}

/// Clean 1-scan Falling Edge detector (F_TRIG).
bool fallingEdge(bool signal, size_t site = __LINE__) nothrow @nogc {
    auto st   = _mechResolveTimerSlot(site ^ 0x4000_0000UL);
    bool prev = (st.initialized != 0) ? (st.prevSignal != 0) : false;
    st.initialized = 1;
    st.prevSignal  = signal ? 1 : 0;
    return (!signal) && prev;
}
bool fallingEdge(long signal, size_t site = __LINE__) nothrow @nogc {
    return fallingEdge(signal != 0, site);
}
` ~ MECH_SDK_MOTION_PRIMITIVES_D ~ "\n";

    import runtime.axis_supervisor : isAxisSupervisorTelemetryGlobal, AxisConfigRow, loadAxisConfigsFromDb;
    import runtime.equipment_bundles : isEquipmentBundleTelemetryGlobal, EquipmentBundleRow, loadEquipmentBundlesFromDb, extractCylinderAliasConfig;
    import storage.schema_migrate : g_db, g_db_mutex;

    AxisConfigRow[] sdkAxes;
    EquipmentBundleRow[] sdkBundles;
    if (g_db_mutex !is null) {
        synchronized (g_db_mutex) {
            if (g_db !is null) {
                sdkAxes    = loadAxisConfigsFromDb(g_db);
                sdkBundles = loadEquipmentBundlesFromDb(g_db);
            }
        }
    }

    auto appendSlotProp = (ref string dst, string vname, uint slotIdx, ubyte vt, bool writable = true) {
        string rawFam = normalizeFamilyStr(g_global_meta[slotIdx].family);
        string rawNm  = g_global_meta[slotIdx].name.strip();
        string tagLbl = (rawFam == "GENERAL" || rawFam.length == 0) ? rawNm : (rawFam ~ "." ~ rawNm);
        string wOwner = normalizeWriterOwnerStr(g_global_meta[slotIdx].writer_owner);

        string setterCode = "";
        if (writable) {
            if (vt == GVL_TYPE_STR) {
                setterCode = format(`    @property void %s()(const(char)[] v) nothrow @nogc { mech_gvl_set_str_slot(%d, v.ptr, v.length); }
`, vname, slotIdx);
            } else if (vt == GVL_TYPE_INT) {
                setterCode = format(`    @property void %s()(long v) nothrow @nogc { mech_gvl_set_int_slot(%d, v); }
    @property void %s()(double v) nothrow @nogc { mech_gvl_set_int_slot(%d, cast(long)v); }
    @property void %s()(bool v) nothrow @nogc { mech_gvl_set_int_slot(%d, v ? 1 : 0); }
`, vname, slotIdx, vname, slotIdx, vname, slotIdx);
            } else if (vt == GVL_TYPE_BOOL) {
                setterCode = format(`    @property void %s()(bool v) nothrow @nogc { mech_gvl_set_bool_slot(%d, v ? 1 : 0); }
    @property void %s()(long v) nothrow @nogc { mech_gvl_set_bool_slot(%d, v != 0 ? 1 : 0); }
    @property void %s()(double v) nothrow @nogc { mech_gvl_set_bool_slot(%d, v != 0.0 ? 1 : 0); }
`, vname, slotIdx, vname, slotIdx, vname, slotIdx);
            } else {
                setterCode = format(`    @property void %s()(double v) nothrow @nogc { mech_gvl_set_float_slot(%d, v); }
    @property void %s()(long v) nothrow @nogc { mech_gvl_set_float_slot(%d, cast(double)v); }
`, vname, slotIdx, vname, slotIdx);
            }
        }

        if (vt == GVL_TYPE_STR) {
            dst ~= format(`
    @property string %s()() nothrow @nogc {
        auto p = mech_gvl_get_str_slot(%d);
        if (p is null) return "";
        return cast(string)p[0 .. strlen(p)];
    }
`, vname, slotIdx);
        } else if (vt == GVL_TYPE_INT) {
            dst ~= format(`
    @property long %s()() nothrow @nogc { return mech_gvl_get_int_slot(%d); }
`, vname, slotIdx);
        } else if (vt == GVL_TYPE_BOOL) {
            dst ~= format(`
    @property bool %s()() nothrow @nogc { return mech_gvl_get_bool_slot(%d) != 0; }
`, vname, slotIdx);
        } else {
            dst ~= format(`
    @property double %s()() nothrow @nogc { return mech_gvl_get_float_slot(%d); }
`, vname, slotIdx);
        }

        if (!writable) {
            dst ~= format(`    @property void %s(V)(V v) nothrow @nogc { static assert(false, "Single-Writer Violation: Telemetry Global '%s' is supervisor-owned and read-only."); }
`, vname, tagLbl);
        } else if (wOwner == "HMI" || wOwner == "HARDWARE") {
            dst ~= format(`    @property void %s(V)(V v) nothrow @nogc { static assert(false, "Single-Writer Violation: Global '%s' is owned by '%s' and is read-only in all Function Blocks."); }
`, vname, tagLbl, wOwner);
        } else if (wOwner.startsWith("BLOCK:")) {
            string ownerBlk = wOwner[6 .. $];
            string verId    = "MECH_BLOCK_" ~ sanitizeBlockVersionIdent(ownerBlk);
            dst ~= format("    version (%s) {\n%s    } else {\n        @property void %s(V)(V v) nothrow @nogc { static assert(false, \"Single-Writer Violation: Global '%s' is owned by '%s' and is read-only in this Function Block.\"); }\n    }\n",
                verId, setterCode, vname, tagLbl, ownerBlk);
        } else {
            dst ~= setterCode;
        }
    };

    string[] familyIdents = ["GENERAL", "SYSTEM", "QUEUE", "AXIS"];
    bool[string] seenFam;
    seenFam["GENERAL"] = true;
    seenFam["SYSTEM"] = true;
    seenFam["QUEUE"] = true;
    seenFam["AXIS"] = true;
    synchronized (g_block_mutex) {
        foreach (ref f; g_families) {
            string fid = sanitizeFamilyIdent(f.name).toUpper();
            if (fid.length > 0 && (fid !in seenFam)) {
                seenFam[fid] = true;
                familyIdents ~= fid;
            }
        }
    }

    string cppAxisStructsCode = "";
    string cppAxisFamilyField = "";
    string cppBundlesStructsCode = "";
    string cppBundlesField = "";

    synchronized (g_gvl_mutex) {
        ensureGlobalMetaRwMutex();
        g_global_meta_rwmutex.reader.lock();
        scope(exit) g_global_meta_rwmutex.reader.unlock();
        uint count = g_mech_shm.header.num_globals;
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        int[string] slotLookup;
        for (uint i = 0; i < count; i++) {
            string gn = g_global_meta[i].name.strip();
            if (gn.length == 0) continue;
            string fid = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
            if (fid.length > 0 && (fid !in seenFam)) {
                seenFam[fid] = true;
                familyIdents ~= fid;
            }
            slotLookup[fid ~ ":" ~ gn.toLower()] = cast(int)i;
        }

        // 1. Emit per-family structs `MechGvlFamily_<FAM>` (and nested `MechGvlSub_<FAM>_<SUB>` for 3-level tags like g.AXIS.BACKSTOP.TargetPos)
        foreach (fid; familyIdents) {
            string[] subOrder;
            string[string] subOrigIdent;
            bool[string] seenSub;
            for (uint i = 0; i < count; i++) {
                string rawName = g_global_meta[i].name.strip();
                string gfam = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
                if (gfam != fid) continue;
                auto dot = rawName.indexOf(".");
                if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)rawName.length) continue;
                if (rawName[cast(size_t)(dot + 1) .. $].indexOf(".") >= 0) continue;
                string subId = sanitizeSdkPropIdent(rawName[0 .. cast(size_t)dot]);
                string upSub = subId.toUpper();
                if (subId.length == 0 || isReservedSdkMember(subId) || isReservedSdkMember(upSub)) continue;
                if (upSub !in seenSub) {
                    seenSub[upSub] = true;
                    subOrder ~= upSub;
                    subOrigIdent[upSub] = subId;
                }
            }

            foreach (upSub; subOrder) {
                dCode ~= format("\nstruct MechGvlSub_%s_%s {\n", fid, upSub);
                bool[string] subEmitted;
                string cppFields = "";
                for (uint i = 0; i < count; i++) {
                    string rawName = g_global_meta[i].name.strip();
                    string gfam = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
                    if (gfam != fid) continue;
                    auto dot = rawName.indexOf(".");
                    if (dot <= 0 || dot + 1 >= cast(ptrdiff_t)rawName.length) continue;
                    if (rawName[cast(size_t)(dot + 1) .. $].indexOf(".") >= 0) continue;
                    string subId = sanitizeSdkPropIdent(rawName[0 .. cast(size_t)dot]).toUpper();
                    if (subId != upSub) continue;
                    string fldName = sanitizeSdkPropIdent(rawName[cast(size_t)(dot + 1) .. $]);
                    if (fldName.length == 0 || isReservedSdkMember(fldName) || (fldName in subEmitted)) continue;
                    bool isWritable = !(fid == "AXIS" && isAxisSupervisorTelemetryGlobal("AXIS", rawName)) &&
                                      !isEquipmentBundleTelemetryGlobal(fid, rawName);
                    subEmitted[fldName] = true;
                    ubyte vt = g_mech_shm.globals[i].var_type;
                    appendSlotProp(dCode, fldName, i, vt, isWritable);
                    string lowF = fldName.toLower();
                    if (lowF != fldName && !isReservedSdkMember(lowF) && (lowF !in subEmitted)) {
                        subEmitted[lowF] = true;
                        appendSlotProp(dCode, lowF, i, vt, isWritable);
                    }
                    string upF = fldName.toUpper();
                    if (upF != fldName && !isReservedSdkMember(upF) && (upF !in subEmitted)) {
                        subEmitted[upF] = true;
                        appendSlotProp(dCode, upF, i, vt, isWritable);
                    }
                    if (fid == "AXIS") {
                        if (vt == GVL_TYPE_INT) {
                            cppFields ~= format("    %s %s{%u};\n", isWritable ? "_MechCppIntRW" : "_MechCppIntRO", fldName, i);
                        } else if (vt == GVL_TYPE_BOOL) {
                            cppFields ~= format("    %s %s{%u};\n", isWritable ? "_MechCppBoolRW" : "_MechCppBoolRO", fldName, i);
                        } else if (vt == GVL_TYPE_FLOAT) {
                            cppFields ~= format("    %s %s{%u};\n", isWritable ? "_MechCppFloatRW" : "_MechCppFloatRO", fldName, i);
                        }
                    }
                }
                dCode ~= format(`
    @property auto opDispatch(string member)() nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            return mixin("this." ~ low);
        } else {
            static assert(false, "Unknown Global Variable: g.%s.%s." ~ member);
        }
    }
    @property void opDispatch(string member, Val)(Val v) nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            mixin("this." ~ low ~ " = v;");
        } else {
            static assert(false, "Unknown Global Variable: g.%s.%s." ~ member);
        }
    }
`, fid, upSub, fid, upSub);
                dCode ~= "}\n";
                if (fid == "AXIS" && cppFields.length > 0) {
                    cppAxisStructsCode ~= format("struct _MechCppSub_AXIS_%s {\n%s};\n", upSub, cppFields);
                }
            }

            if (fid == "AXIS") {
                string cppFamBody = "";
                foreach (upSub; subOrder) {
                    cppFamBody ~= format("    _MechCppSub_AXIS_%s %s{};\n", upSub, upSub);
                    string lowSub = upSub.toLower();
                    if (lowSub != upSub) {
                        cppFamBody ~= format("    _MechCppSub_AXIS_%s %s{};\n", upSub, lowSub);
                    }
                }
                cppAxisStructsCode ~= format("struct _MechCppFamily_AXIS {\n%s};\n", cppFamBody);
                cppAxisFamilyField = "    _MechCppFamily_AXIS AXIS{};\n    _MechCppFamily_AXIS axis{};\n";
            }

            dCode ~= format("\nstruct MechGvlFamily_%s {\n", fid);
            bool[string] famEmitted;
            foreach (upSub; subOrder) {
                string origSub = subOrigIdent[upSub];
                string lowSub = upSub.toLower();
                if (!isReservedSdkMember(origSub) && (origSub !in famEmitted)) {
                    famEmitted[origSub] = true;
                    dCode ~= format("    @property MechGvlSub_%s_%s %s()() nothrow @nogc { return MechGvlSub_%s_%s(); }\n", fid, upSub, origSub, fid, upSub);
                }
                if (!isReservedSdkMember(lowSub) && (lowSub !in famEmitted)) {
                    famEmitted[lowSub] = true;
                    dCode ~= format("    @property MechGvlSub_%s_%s %s()() nothrow @nogc { return MechGvlSub_%s_%s(); }\n", fid, upSub, lowSub, fid, upSub);
                }
                if (!isReservedSdkMember(upSub) && (upSub !in famEmitted)) {
                    famEmitted[upSub] = true;
                    dCode ~= format("    @property MechGvlSub_%s_%s %s()() nothrow @nogc { return MechGvlSub_%s_%s(); }\n", fid, upSub, upSub, fid, upSub);
                }
            }
            // Primary pass: globals assigned to this family
            for (uint i = 0; i < count; i++) {
                string rawName = g_global_meta[i].name.strip();
                string vname = sanitizeSdkPropIdent(rawName);
                if (vname.length == 0 || isReservedSdkMember(vname) || (vname in famEmitted)) continue;
                string gfam = sanitizeFamilyIdent(g_global_meta[i].family).toUpper();
                if (gfam != fid) continue;
                bool isWritable = !(fid == "AXIS" && isAxisSupervisorTelemetryGlobal("AXIS", rawName)) &&
                                  !isEquipmentBundleTelemetryGlobal(fid, rawName);
                famEmitted[vname] = true;
                appendSlotProp(dCode, vname, i, g_mech_shm.globals[i].var_type, isWritable);
                string lowV = vname.toLower();
                if (lowV != vname && !isReservedSdkMember(lowV) && (lowV !in famEmitted)) {
                    famEmitted[lowV] = true;
                    appendSlotProp(dCode, lowV, i, g_mech_shm.globals[i].var_type, isWritable);
                }
                string upV = vname.toUpper();
                if (upV != vname && !isReservedSdkMember(upV) && (upV !in famEmitted)) {
                    famEmitted[upV] = true;
                    appendSlotProp(dCode, upV, i, g_mech_shm.globals[i].var_type, isWritable);
                }
            }
            // Fallback pass (Pass 3): only GENERAL globals are reachable through another family's
            // namespace (legacy g.<family>.<generalVar>). A same-named variable of a DIFFERENT
            // family is never aliased, so g.thermostat.isActive can never bind NIGHTLIGHT's slot.
            for (uint i = 0; i < count; i++) {
                string rawName = g_global_meta[i].name.strip();
                string vname = sanitizeSdkPropIdent(rawName);
                if (vname.length == 0 || isReservedSdkMember(vname) || (vname in famEmitted)) continue;
                if (normalizeFamilyStr(g_global_meta[i].family) != "GENERAL") continue;
                if (vname.toLower() in famEmitted) continue;
                famEmitted[vname] = true;
                appendSlotProp(dCode, vname, i, g_mech_shm.globals[i].var_type);
                string lowV = vname.toLower();
                if (lowV != vname && !isReservedSdkMember(lowV) && (lowV !in famEmitted)) {
                    famEmitted[lowV] = true;
                    appendSlotProp(dCode, lowV, i, g_mech_shm.globals[i].var_type);
                }
                string upV = vname.toUpper();
                if (upV != vname && !isReservedSdkMember(upV) && (upV !in famEmitted)) {
                    famEmitted[upV] = true;
                    appendSlotProp(dCode, upV, i, g_mech_shm.globals[i].var_type);
                }
            }
            dCode ~= `
    @property auto opDispatch(string member)() nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            return mixin("this." ~ low);
        } else {
            static assert(false, "Unknown Global Variable: g." ~ member);
        }
    }
    @property void opDispatch(string member, Val)(Val v) nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            mixin("this." ~ low ~ " = v;");
        } else {
            static assert(false, "Unknown Global Variable: g." ~ member);
        }
    }
`;
            dCode ~= "}\n";
        }

        // 1b. Emit strongly typed `MechBundlesAccessor` (`g.bundles.<SanitizedName>`) for Axes & Equipment Bundles
        {
            auto lookupSlot = (string fam, string bName, string sfx) {
                string key = fam.toUpper() ~ ":" ~ (bName ~ "." ~ sfx).toLower();
                auto p = key in slotLookup;
                return p !is null ? *p : -1;
            };
            auto safeBundleMember = (string raw) {
                string id = sanitizeSdkPropIdent(raw);
                if (id.length == 0) return string.init;
                if (isReservedSdkMember(id)) id = "_" ~ id;
                return id;
            };

            dCode ~= "\nstruct MechBundlesAccessor {\n";
            bool[string] bundleEmitted;
            bool[string] cppBundleEmitted;
            string cppBundlesBody = "";

            auto emitBundlePropVariants = (
                string rawIdent,
                string ownerBlk,
                string dTypeRw,
                string dTypeRo,
                string dInnerExpr,
                string cppType,
                string cppCtorArgs
            ) {
                string origM = safeBundleMember(rawIdent);
                if (origM.length == 0) return;
                string lowM  = safeBundleMember(rawIdent.toLower());
                string upM   = safeBundleMember(rawIdent.toUpper());
                string cleanOwn = ownerBlk.strip();

                foreach (m; [origM, lowM, upM]) {
                    if (m.length > 0 && (m !in bundleEmitted)) {
                        bundleEmitted[m] = true;
                        if (cleanOwn.length == 0) {
                            dCode ~= format("    @property %s %s()() const nothrow @nogc { return %s(%s); }\n",
                                dTypeRw, m, dTypeRw, dInnerExpr);
                        } else {
                            string verId = "MECH_BLOCK_" ~ sanitizeBlockVersionIdent(cleanOwn);
                            dCode ~= format(
                                "    version (%s) {\n        @property %s %s()() const nothrow @nogc { return %s(%s); }\n    } else {\n        @property %s %s()() const nothrow @nogc { return %s(%s); }\n    }\n",
                                verId, dTypeRw, m, dTypeRw, dInnerExpr, dTypeRo, m, dTypeRo, dInnerExpr);
                        }
                    }
                }
                foreach (cm; [origM, upM, lowM]) {
                    if (cm.length > 0 && (cm !in cppBundleEmitted)) {
                        cppBundleEmitted[cm] = true;
                        cppBundlesBody ~= format("    %s %s{%s};\n", cppType, cm, cppCtorArgs);
                    }
                }
            };

            foreach (ref ax; sdkAxes) {
                string nm = ax.name;
                string own = ax.owner_block.strip();
                string args = format("%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d",
                    lookupSlot("AXIS", nm, "Enable"),
                    lookupSlot("AXIS", nm, "FaultReset"),
                    lookupSlot("AXIS", nm, "ManualLease"),
                    lookupSlot("AXIS", nm, "Mode"),
                    lookupSlot("AXIS", nm, "TargetPos"),
                    lookupSlot("AXIS", nm, "TargetVel"),
                    lookupSlot("AXIS", nm, "ProfileVel"),
                    lookupSlot("AXIS", nm, "ProfileAccel"),
                    lookupSlot("AXIS", nm, "ProfileDecel"),
                    lookupSlot("AXIS", nm, "NudgeDelta"),
                    lookupSlot("AXIS", nm, "JogFwd"),
                    lookupSlot("AXIS", nm, "JogRev"),
                    lookupSlot("AXIS", nm, "MoveAbs"),
                    lookupSlot("AXIS", nm, "ActualPos"),
                    lookupSlot("AXIS", nm, "ActualVel"),
                    lookupSlot("AXIS", nm, "AtTarget"),
                    lookupSlot("AXIS", nm, "InPos"),
                    lookupSlot("AXIS", nm, "IsBusy"),
                    lookupSlot("AXIS", nm, "IsEnabled"),
                    lookupSlot("AXIS", nm, "IsHomed"),
                    lookupSlot("AXIS", nm, "IsFaulted"),
                    lookupSlot("AXIS", nm, "FaultCode")
                );
                string dRw = format(`MechSdkAxisBundle!(true, "%s", "%s")`, nm, own);
                string dRo = format(`MechSdkAxisBundle!(false, "%s", "%s")`, nm, own);
                emitBundlePropVariants(nm, own, dRw, dRo, "FB_BundleAxis(" ~ args ~ ")", "FB_BundleAxis", args);
            }

            foreach (ref eb; sdkBundles) {
                string nm  = eb.bundle_name;
                string own = eb.owner_block.strip();
                if (eb.bundle_kind == "CYLINDER") {
                    string ap; bool extPri;
                    extractCylinderAliasConfig(eb.params_json, ap, extPri);
                    string args = format("%d,%d,%d,%d,%d,%d,%d,%d,%d",
                        lookupSlot("CYL", nm, "CmdExtend"),
                        lookupSlot("CYL", nm, "CmdRetract"),
                        lookupSlot("CYL", nm, "FaultReset"),
                        lookupSlot("CYL", nm, "IsExtended"),
                        lookupSlot("CYL", nm, "IsRetracted"),
                        lookupSlot("CYL", nm, "IsMoving"),
                        lookupSlot("CYL", nm, "StrokeMs"),
                        lookupSlot("CYL", nm, "Fault"),
                        lookupSlot("CYL", nm, "FaultCode")
                    );
                    string cppArgs = args ~ (extPri ? ",true" : ",false");
                    string dRw = format(`MechSdkCylinderBundle!(true, "%s", "%s", "%s", %s)`, nm, own, ap, extPri ? "true" : "false");
                    string dRo = format(`MechSdkCylinderBundle!(false, "%s", "%s", "%s", %s)`, nm, own, ap, extPri ? "true" : "false");
                    emitBundlePropVariants(nm, own, dRw, dRo, "FB_Cylinder(" ~ args ~ ")", "FB_Cylinder", cppArgs);
                } else if (eb.bundle_kind == "PRIMEMOVER") {
                    string args = format("%d,%d,%d,%d,%d,%d,%d,%d,%d",
                        lookupSlot("MOVER", nm, "CmdRun"),
                        lookupSlot("MOVER", nm, "TargetRpm"),
                        lookupSlot("MOVER", nm, "FaultReset"),
                        lookupSlot("MOVER", nm, "State"),
                        lookupSlot("MOVER", nm, "ActualRpm"),
                        lookupSlot("MOVER", nm, "AtSpeed"),
                        lookupSlot("MOVER", nm, "Temp"),
                        lookupSlot("MOVER", nm, "Fault"),
                        lookupSlot("MOVER", nm, "FaultCode")
                    );
                    string dRw = format(`MechSdkPrimeMoverBundle!(true, "%s", "%s")`, nm, own);
                    string dRo = format(`MechSdkPrimeMoverBundle!(false, "%s", "%s")`, nm, own);
                    emitBundlePropVariants(nm, own, dRw, dRo, "FB_PrimeMover(" ~ args ~ ")", "FB_PrimeMover", args);
                } else {
                    string args = format("%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d",
                        lookupSlot("LOOP", nm, "Enable"),
                        lookupSlot("LOOP", nm, "Setpoint"),
                        lookupSlot("LOOP", nm, "Kp"),
                        lookupSlot("LOOP", nm, "Ki"),
                        lookupSlot("LOOP", nm, "Kd"),
                        lookupSlot("LOOP", nm, "FaultReset"),
                        lookupSlot("LOOP", nm, "ActualPv"),
                        lookupSlot("LOOP", nm, "OutputPct"),
                        lookupSlot("LOOP", nm, "InBand"),
                        lookupSlot("LOOP", nm, "Fault"),
                        lookupSlot("LOOP", nm, "FaultCode")
                    );
                    string dRw = format(`MechSdkLoopBundle!(true, "%s", "%s")`, nm, own);
                    string dRo = format(`MechSdkLoopBundle!(false, "%s", "%s")`, nm, own);
                    emitBundlePropVariants(nm, own, dRw, dRo, "FB_Loop(" ~ args ~ ")", "FB_Loop", args);
                }
            }

            dCode ~= `
    @property auto opDispatch(string member)() const nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            return mixin("this." ~ low);
        } else static if (__traits(hasMember, typeof(this), "_" ~ low)) {
            return mixin("this._" ~ low);
        } else {
            static assert(false, "Unknown Equipment Bundle: g.bundles." ~ member);
        }
    }
}
`;
            cppBundlesStructsCode = format("struct _MechCppBundlesAccessor {\n%s};\n", cppBundlesBody);
            cppBundlesField = "    _MechCppBundlesAccessor bundles{};\n    _MechCppBundlesAccessor BUNDLES{};\n";
        }

        // 2. Emit `MechGvlAccessor` with `g.bundles.<Name>`, `g.<family>.<var>` sub-struct properties, and flat `g.<var>` properties
        dCode ~= `
struct MechGvlAccessor {
    @property MechBundlesAccessor bundles()() const nothrow @nogc { return MechBundlesAccessor(); }
    @property MechBundlesAccessor BUNDLES()() const nothrow @nogc { return MechBundlesAccessor(); }
    long get_int()(string name) nothrow { try { return mech_gvl_get_int(_mechStrz(name)); } catch (Throwable) { return 0; } }
    void set_int()(string name, long v) nothrow { try { mech_gvl_set_int(_mechStrz(name), v); } catch (Throwable) {} }
    double get_float()(string name) nothrow { try { return mech_gvl_get_float(_mechStrz(name)); } catch (Throwable) { return 0.0; } }
    void set_float()(string name, double v) nothrow { try { mech_gvl_set_float(_mechStrz(name), v); } catch (Throwable) {} }
    bool get_bool()(string name) nothrow { try { return mech_gvl_get_bool(_mechStrz(name)) != 0; } catch (Throwable) { return false; } }
    void set_bool()(string name, bool v) nothrow { try { mech_gvl_set_bool(_mechStrz(name), v ? 1 : 0); } catch (Throwable) {} }
    void set_bool()(string name, long v) nothrow { try { mech_gvl_set_bool(_mechStrz(name), v != 0 ? 1 : 0); } catch (Throwable) {} }
    string get_str()(string name) nothrow {
        try {
            auto p = mech_gvl_get_str(_mechStrz(name));
            return p !is null ? _mechFromStrz(p) : "";
        } catch (Throwable) { return ""; }
    }
    void set_str()(string name, string v) nothrow { try { mech_gvl_set_str(_mechStrz(name), _mechStrz(v)); } catch (Throwable) {} }
`;

        bool[string] emitted;
        foreach (fid; familyIdents) {
            string lowFid = fid.toLower();
            if (!isReservedSdkMember(lowFid) && (lowFid !in emitted)) {
                emitted[lowFid] = true;
                dCode ~= format("    @property MechGvlFamily_%s %s()() nothrow @nogc { return MechGvlFamily_%s(); }\n", fid, lowFid, fid);
            }
            if (!isReservedSdkMember(fid) && (fid !in emitted)) {
                emitted[fid] = true;
                dCode ~= format("    @property MechGvlFamily_%s %s()() nothrow @nogc { return MechGvlFamily_%s(); }\n", fid, fid, fid);
            }
        }

        for (uint i = 0; i < count; i++) {
            string rawName = g_global_meta[i].name.strip();
            string vname = sanitizeSdkPropIdent(rawName);
            if (vname.length == 0 || isReservedSdkMember(vname)) continue;
            // Pass 3: flat g.<var> only for names that resolve to THIS slot (unique, or the GENERAL one)
            auto pBare = rawName in g_name_to_slot;
            if (pBare is null || *pBare != cast(int)i) continue;
            if (vname !in emitted) {
                emitted[vname] = true;
                appendSlotProp(dCode, vname, i, g_mech_shm.globals[i].var_type);
            }
            string lowV = vname.toLower();
            if (lowV != vname && !isReservedSdkMember(lowV) && (lowV !in emitted)) {
                emitted[lowV] = true;
                appendSlotProp(dCode, lowV, i, g_mech_shm.globals[i].var_type);
            }
            string upV = vname.toUpper();
            if (upV != vname && !isReservedSdkMember(upV) && (upV !in emitted)) {
                emitted[upV] = true;
                appendSlotProp(dCode, upV, i, g_mech_shm.globals[i].var_type);
            }
        }
        dCode ~= `
    @property auto opDispatch(string member)() nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            return mixin("this." ~ low);
        } else {
            static assert(false, "Unknown Family or Global Variable: g." ~ member);
        }
    }
    @property void opDispatch(string member, Val)(Val v) nothrow @nogc {
        enum string low = _mechToLowerAscii(member);
        static if (__traits(hasMember, typeof(this), low)) {
            mixin("this." ~ low ~ " = v;");
        } else {
            static assert(false, "Unknown Global Variable: g." ~ member);
        }
    }
`;
        g_sdk_schema_gen = g_mech_shm.header.schema_gen;
        g_sdk_schema_sig = curSdkSig;
    }

    dCode ~= "}\nenum g = MechGvlAccessor();\n";

    try {
        static shared ulong s_sdk_tmp_seq = 0;
        ulong seq = atomicOp!"+="(s_sdk_tmp_seq, 1);
        string tmpD = format("%s/.mech_sdk_%d.d.tmp", MECH_BUILD_DIR, seq);
        write(tmpD, dCode);
        rename(tmpD, MECH_BUILD_DIR ~ "/mech_sdk.d");
    } catch (Exception) {
        try { write(MECH_BUILD_DIR ~ "/mech_sdk.d", dCode); } catch (Exception) {}
    }

    // Also emit C++ SDK header (/dev/shm/mech_build/mech_sdk.hpp) for CPP blocks
    string cppCode = `#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cmath>
#include <string>

#define HIGH 1
#define LOW  0

extern "C" {
    uint32_t mech_sdk_get_reset_gen();
    uint64_t mech_sdk_get_scan_ns();
    int    mech_gvl_find_slot(const char* name);
    double mech_gvl_get_float_slot(int idx);
    void   mech_gvl_set_float_slot(int idx, double val);
    int64_t mech_gvl_get_int_slot(int idx);
    void   mech_gvl_set_int_slot(int idx, int64_t val);
    int    mech_gvl_get_bool_slot(int idx);
    void   mech_gvl_set_bool_slot(int idx, int val);

    double mech_gvl_get_float(const char* name);
    void   mech_gvl_set_float(const char* name, double val);
    int64_t mech_gvl_get_int(const char* name);
    void   mech_gvl_set_int(const char* name, int64_t val);
    int    mech_gvl_get_bool(const char* name);
    void   mech_gvl_set_bool(const char* name, int val);
    const char* mech_gvl_get_str(const char* name);
    void   mech_gvl_set_str(const char* name, const char* val);

    int    mech_hal_digital_read(int pin);
    void   mech_hal_digital_write(int pin, int state);
    double mech_hal_analog_read(int ch);
    void   mech_hal_analog_write(int ch, double val);
    void   mech_hal_sync_io();

    void   mech_block_print(const char* msg);
    int    mech_call_block(const char* blockName);
    int    mech_watchdog_poll();
}

struct _MechWatchdogAbort {};
inline void _mechCheckWatchdog() {
    if (mech_watchdog_poll() != 0) throw _MechWatchdogAbort{};
}
inline bool _mechWdTrue() {
    if (mech_watchdog_poll() != 0) throw _MechWatchdogAbort{};
    return true;
}
inline void mech_check_watchdog() { _mechCheckWatchdog(); }

inline int _parseHalPinCpp(const char* s) {
    if (!s) return 0;
    for (int i = 0; s[i]; i++) {
        if (s[i] >= '0' && s[i] <= '9') {
            int v = 0;
            for (int j = i; s[j] >= '0' && s[j] <= '9'; j++) v = v * 10 + (s[j] - '0');
            return v;
        }
    }
    return 0;
}
inline int digitalRead(int64_t pin) { return mech_hal_digital_read(static_cast<int>(pin)); }
inline int digitalRead(const char* pinName) { return mech_hal_digital_read(_parseHalPinCpp(pinName)); }
inline void digitalWrite(int64_t pin, int64_t state) { mech_hal_digital_write(static_cast<int>(pin), state != 0 ? 1 : 0); }
inline void digitalWrite(int64_t pin, bool state) { mech_hal_digital_write(static_cast<int>(pin), state ? 1 : 0); }
inline void digitalWrite(const char* pinName, int64_t state) { mech_hal_digital_write(_parseHalPinCpp(pinName), state != 0 ? 1 : 0); }
inline void digitalWrite(const char* pinName, bool state) { mech_hal_digital_write(_parseHalPinCpp(pinName), state ? 1 : 0); }
inline double analogRead(int64_t ch) { return mech_hal_analog_read(static_cast<int>(ch)); }
inline double analogRead(const char* chName) { return mech_hal_analog_read(_parseHalPinCpp(chName)); }
inline void analogWrite(int64_t ch, double val) { return mech_hal_analog_write(static_cast<int>(ch), val); }
inline void analogWrite(const char* chName, double val) { return mech_hal_analog_write(_parseHalPinCpp(chName), val); }
inline void mech_print(const std::string& s) { mech_block_print(s.c_str()); }
inline int call_block(const char* name) { return mech_call_block(name); }

template<typename... Args>
inline void mech_printf(const char* fmt, Args... args) {
    char buf[1024];
    std::snprintf(buf, sizeof(buf), fmt, args...);
    mech_block_print(buf);
}

struct _MechCppFloatRW { int s; operator double() const noexcept { return mech_gvl_get_float_slot(s); } double operator=(double v) const noexcept { mech_gvl_set_float_slot(s, v); return v; } };
struct _MechCppFloatRO { int s; operator double() const noexcept { return mech_gvl_get_float_slot(s); } };
struct _MechCppIntRW   { int s; operator int64_t() const noexcept { return mech_gvl_get_int_slot(s); } int64_t operator=(int64_t v) const noexcept { mech_gvl_set_int_slot(s, v); return v; } };
struct _MechCppIntRO   { int s; operator int64_t() const noexcept { return mech_gvl_get_int_slot(s); } };
struct _MechCppBoolRW  { int s; operator bool() const noexcept { return mech_gvl_get_bool_slot(s) != 0; } bool operator=(bool v) const noexcept { mech_gvl_set_bool_slot(s, v ? 1 : 0); return v; } };
struct _MechCppBoolRO  { int s; operator bool() const noexcept { return mech_gvl_get_bool_slot(s) != 0; } };

struct _MechCppTimerState {
    std::size_t siteId;
    uint8_t used, initialized, active, prevSignal, pulsing;
    uint64_t startNs, untilNs;
};
static _MechCppTimerState _g_mech_cpp_timers[256] = {};
static uint32_t _g_mech_cpp_timer_gen = 0;
inline _MechCppTimerState* _mechCppResolveTimer(std::size_t site) noexcept {
    uint32_t g0 = mech_sdk_get_reset_gen();
    if (_g_mech_cpp_timer_gen != g0) {
        std::memset(_g_mech_cpp_timers, 0, sizeof(_g_mech_cpp_timers));
        _g_mech_cpp_timer_gen = g0;
    }
    std::size_t h = ((site ^ (site >> 16)) * 2654435761ULL) & 255ULL;
    for (std::size_t p = 0; p < 256; ++p) {
        auto* st = &_g_mech_cpp_timers[(h + p) & 255ULL];
        if (!st->used) { st->used = 1; st->siteId = site; return st; }
        if (st->siteId == site) return st;
    }
    return &_g_mech_cpp_timers[h];
}
inline bool heldFor(bool cond, uint32_t delayMs, std::size_t site = __LINE__) noexcept {
    auto* st = _mechCppResolveTimer(site ^ 0x10000000ULL);
    if (!cond) { st->active = 0; st->startNs = 0; return false; }
    uint64_t nowNs = mech_sdk_get_scan_ns();
    if (!st->active) { st->active = 1; st->startNs = nowNs; return delayMs == 0; }
    return nowNs >= st->startNs && (nowNs - st->startNs) >= static_cast<uint64_t>(delayMs) * 1000000ULL;
}
inline bool pulseFor(bool trig, uint32_t pulseMs, std::size_t site = __LINE__) noexcept {
    auto* st = _mechCppResolveTimer(site ^ 0x20000000ULL);
    uint64_t nowNs = mech_sdk_get_scan_ns();
    bool prev = st->initialized ? (st->prevSignal != 0) : false;
    st->initialized = 1; st->prevSignal = trig ? 1 : 0;
    if (trig && !prev && !st->pulsing && pulseMs > 0) { st->pulsing = 1; st->untilNs = nowNs + static_cast<uint64_t>(pulseMs) * 1000000ULL; }
    if (st->pulsing) { if (nowNs < st->untilNs) return true; st->pulsing = 0; }
    return false;
}
inline bool risingEdge(bool sig, std::size_t site = __LINE__) noexcept {
    auto* st = _mechCppResolveTimer(site ^ 0x30000000ULL);
    bool prev = st->initialized ? (st->prevSignal != 0) : false;
    st->initialized = 1; st->prevSignal = sig ? 1 : 0;
    return sig && !prev;
}
inline bool fallingEdge(bool sig, std::size_t site = __LINE__) noexcept {
    auto* st = _mechCppResolveTimer(site ^ 0x40000000ULL);
    bool prev = st->initialized ? (st->prevSignal != 0) : false;
    st->initialized = 1; st->prevSignal = sig ? 1 : 0;
    return (!sig) && prev;
}
` ~ MECH_SDK_MOTION_PRIMITIVES_HPP ~ "\n" ~ cppAxisStructsCode ~ cppBundlesStructsCode ~ `
struct MechCppGvl {
` ~ cppAxisFamilyField ~ cppBundlesField ~ `    int64_t get_int(const char* n) const { return mech_gvl_get_int(n); }
    void set_int(const char* n, int64_t v) const { mech_gvl_set_int(n, v); }
    double get_float(const char* n) const { return mech_gvl_get_float(n); }
    void set_float(const char* n, double v) const { mech_gvl_set_float(n, v); }
    bool get_bool(const char* n) const { return mech_gvl_get_bool(n) != 0; }
    void set_bool(const char* n, bool v) const { mech_gvl_set_bool(n, v ? 1 : 0); }
    std::string get_str(const char* n) const { const char* p = mech_gvl_get_str(n); return p ? std::string(p) : ""; }
    void set_str(const char* n, const std::string& v) const { mech_gvl_set_str(n, v.c_str()); }
};
static const MechCppGvl g;
`;
    try {
        static shared ulong s_hpp_tmp_seq = 0;
        ulong seq = atomicOp!"+="(s_hpp_tmp_seq, 1);
        string tmpHpp = format("%s/.mech_sdk_%d.hpp.tmp", MECH_BUILD_DIR, seq);
        write(tmpHpp, cppCode);
        rename(tmpHpp, MECH_BUILD_DIR ~ "/mech_sdk.hpp");
    } catch (Exception) {
        try { write(MECH_BUILD_DIR ~ "/mech_sdk.hpp", cppCode); } catch (Exception) {}
    }
}

