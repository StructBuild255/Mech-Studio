module hmi.widget_spec;

import core.atomic : atomicLoad, atomicStore, atomicExchange, atomicFence, MemoryOrder;
import core.volatile : volatileLoad, volatileStore;
import core.stdc.string : memset, memcpy, strlen;
import core.stdc.stdlib : strtod, strtol;
import core.sys.posix.fcntl : open, O_RDWR, O_RDONLY, O_CREAT;
import core.sys.posix.unistd : close, ftruncate;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, fstat, fchmod;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC;
import core.sys.posix.strings : strncasecmp;
import std.conv : octal, to;
import std.string : strip, toLower, toUpper, startsWith, endsWith, indexOf, split, toStringz;
import std.json;

import shm_layout;

enum int PEER_SHADOW_O_CLOEXEC          = 0x80000;
enum int MECH_HMI_O_NOFOLLOW            = 0x20000;
enum ulong MECH_HMI_PREVIEW_LEASE_NS    = 3_000_000_000UL; // 3 seconds

__gshared string g_hmi_run_dir_override = "";

string resolveMechHmiRunDir() nothrow {
    import std.process : environment;
    import std.file : exists, isDir, mkdirRecurse;
    import std.path : buildPath, buildNormalizedPath;
    import core.sys.posix.unistd : access, W_OK, X_OK, geteuid;
    import core.sys.posix.sys.stat : lstat, stat_t, S_IFMT, S_IFDIR, mkdir, chmod;
    try {
        if (g_hmi_run_dir_override.length > 0) {
            if (!exists(g_hmi_run_dir_override)) {
                mkdirRecurse(g_hmi_run_dir_override);
                chmod(g_hmi_run_dir_override.toStringz(), octal!700);
            }
            return g_hmi_run_dir_override;
        }
        string envRun = environment.get("MECH_HMI_RUN_DIR", "").strip();
        if (envRun.length > 0) {
            string normRun = buildNormalizedPath(envRun);
            if (!exists(normRun)) {
                mkdirRecurse(normRun);
                chmod(normRun.toStringz(), octal!750);
            }
            return normRun;
        }
        if (!exists("/run/mech")) {
            mkdir("/run/mech", octal!750);
        }
        stat_t st;
        if (lstat("/run/mech", &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR &&
            (st.st_mode & octal!2) == 0 && access("/run/mech", W_OK | X_OK) == 0) {
            return "/run/mech";
        }
        string envDd = environment.get("MECH_DATA_DIR", "").strip();
        if (envDd.length > 0) {
            string ddRun = buildPath(buildNormalizedPath(envDd), "run");
            if (!exists(ddRun)) {
                mkdirRecurse(ddRun);
                chmod(ddRun.toStringz(), octal!700);
            }
            return ddRun;
        }
        if (exists("/var/lib/mech/mech-studio") && access("/var/lib/mech/mech-studio", W_OK | X_OK) == 0) {
            string varRun = "/var/lib/mech/mech-studio/run";
            if (!exists(varRun)) {
                mkdirRecurse(varRun);
                chmod(varRun.toStringz(), octal!750);
            }
            return varRun;
        }
        import std.format : format;
        string uidRun = format("/tmp/mech_hmi_run_%u", cast(uint)geteuid());
        if (!exists(uidRun)) {
            mkdir(uidRun.toStringz(), octal!700);
        }
        if (lstat(uidRun.toStringz(), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == geteuid()) {
            chmod(uidRun.toStringz(), octal!700);
            return uidRun;
        }
    } catch (Throwable) {}
    return "/run/mech";
}

string mechHmiFramePath() nothrow        { try { return resolveMechHmiRunDir() ~ "/mech_hmi_frame.png"; } catch (Throwable) { return "/run/mech/mech_hmi_frame.png"; } }
string mechHmiFrameTmpPath() nothrow     { try { return resolveMechHmiRunDir() ~ "/mech_hmi_frame.tmp.png"; } catch (Throwable) { return "/run/mech/mech_hmi_frame.tmp.png"; } }
string mechHmiClickPath() nothrow        { try { return resolveMechHmiRunDir() ~ "/mech_hmi_click.json"; } catch (Throwable) { return "/run/mech/mech_hmi_click.json"; } }
string mechHmiStatePath() nothrow        { try { return resolveMechHmiRunDir() ~ "/mech_hmi_state.json"; } catch (Throwable) { return "/run/mech/mech_hmi_state.json"; } }
string mechHmiPidPath() nothrow          { try { return resolveMechHmiRunDir() ~ "/mech_hmi.pid"; } catch (Throwable) { return "/run/mech/mech_hmi.pid"; } }
string mechHmiLogPath() nothrow          { try { return resolveMechHmiRunDir() ~ "/mech_hmi.log"; } catch (Throwable) { return "/run/mech/mech_hmi.log"; } }
string mechHmiBgTmpPath() nothrow        { try { return resolveMechHmiRunDir() ~ "/mech_hmi_bg.png"; } catch (Throwable) { return "/run/mech/mech_hmi_bg.png"; } }
string mechHmiPreviewLeasePath() nothrow { try { return resolveMechHmiRunDir() ~ "/mech_hmi_preview.lease"; } catch (Throwable) { return "/run/mech/mech_hmi_preview.lease"; } }

enum string MECH_PEER_SHADOW_SHM_PATH   = "/dev/shm/mech_peer_shadow";
enum uint MECH_PEER_SHADOW_MAGIC        = 0x4D505348; // "MPSH"
enum uint MECH_PEER_SHADOW_VERSION      = 1;
enum size_t MAX_PEER_SHADOW_SLOTS       = 256;
enum ulong PEER_SHADOW_STALE_MS         = 3000;

struct PeerShadowSlot {
    shared(uint) seq;           // 0..4    seqlock counter (odd = write in progress)
    shared(ubyte) write_lock;   // 4..5    writer spinlock
    ubyte used;                 // 5..6    1 = active slot
    ubyte online;               // 6..7    1 = peer online on last poll
    ubyte b_val;                // 7..8    boolean value (0 or 1)
    double f_val;               // 8..16   numeric float64 value
    long i_val;                 // 16..24  numeric int64 value
    ulong updated_mono_ms;      // 24..32  CLOCK_MONOTONIC ms of last valid sample
    ulong polled_mono_ms;       // 32..40  CLOCK_MONOTONIC ms of last poll attempt
    char[48] peer_name;         // 40..88  peer node name
    char[64] tag_name;          // 88..152 remote GVL tag name (FAMILY.name or bare name)
    char[160] val_str;          // 152..312 string value
    ubyte[8] _pad;              // 312..320 pad to 320 bytes
}
static assert(PeerShadowSlot.sizeof == 320, "PeerShadowSlot must be 320 bytes");
static assert(PeerShadowSlot.alignof == 8, "PeerShadowSlot must be 8-byte aligned");

struct PeerShadowHeader {
    uint magic;
    uint version_;
    shared(uint) slot_count;
    uint _pad0;
    shared(ulong) poll_cycle_count;
    ubyte[40] _reserved;
}
static assert(PeerShadowHeader.sizeof == 64, "PeerShadowHeader must be 64 bytes");

struct MechPeerShadowImage {
    PeerShadowHeader header;
    PeerShadowSlot[MAX_PEER_SHADOW_SLOTS] slots;
}

struct PeerShadowSnapshot {
    bool found;
    bool online;
    bool stale;
    ulong age_ms;
    ulong updated_mono_ms;
    double f_val;
    long i_val;
    bool b_val;
    string val_str;
}

__gshared MechPeerShadowImage* g_peer_tag_shadow = null;
__gshared string g_peer_shadow_active_path = MECH_PEER_SHADOW_SHM_PATH;

pragma(inline, true)
ulong peerShadowMonoMs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return cast(ulong)ts.tv_sec * 1000UL + cast(ulong)(ts.tv_nsec / 1_000_000L);
    }
    return 0;
}

pragma(inline, true)
private void copyShadowFixed(size_t N)(ref char[N] dst, const(char)[] src) nothrow @nogc {
    memset(dst.ptr, 0, N);
    if (src.length == 0) return;
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    memcpy(dst.ptr, src.ptr, n);
    dst[n] = '\0';
}

pragma(inline, true)
private bool fixedEqualsIgnoreCase(size_t N)(const ref char[N] buf, const(char)[] target) nothrow @nogc {
    size_t blen = strlen(buf.ptr);
    if (blen != target.length) return false;
    if (blen == 0) return true;
    return strncasecmp(buf.ptr, target.ptr, blen) == 0;
}

bool initPeerShadowWriter(string shmPath = MECH_PEER_SHADOW_SHM_PATH) nothrow {
    try {
        if (g_peer_tag_shadow !is null && g_peer_shadow_active_path == shmPath) return true;
        if (g_peer_tag_shadow !is null) {
            munmap(g_peer_tag_shadow, MechPeerShadowImage.sizeof);
            g_peer_tag_shadow = null;
        }
        int fd = open(shmPath.toStringz(), O_RDWR | O_CREAT | PEER_SHADOW_O_CLOEXEC, octal!600);
        if (fd < 0) return false;
        fchmod(fd, octal!600);
        if (ftruncate(fd, cast(long)MechPeerShadowImage.sizeof) != 0) {
            close(fd);
            return false;
        }
        void* ptr = mmap(null, MechPeerShadowImage.sizeof, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (ptr == MAP_FAILED || ptr is null) return false;
        auto img = cast(MechPeerShadowImage*)ptr;
        if (img.header.magic != MECH_PEER_SHADOW_MAGIC || img.header.version_ != MECH_PEER_SHADOW_VERSION) {
            memset(img, 0, MechPeerShadowImage.sizeof);
            img.header.version_ = MECH_PEER_SHADOW_VERSION;
            atomicStore(img.header.slot_count, 0U);
            atomicStore(img.header.poll_cycle_count, 0UL);
            atomicFence();
            img.header.magic = MECH_PEER_SHADOW_MAGIC;
        }
        g_peer_tag_shadow = img;
        g_peer_shadow_active_path = shmPath;
        return true;
    } catch (Throwable) {
        return false;
    }
}

MechPeerShadowImage* attachPeerShadowReader(string shmPath = MECH_PEER_SHADOW_SHM_PATH) nothrow @nogc {
    int fd = open(shmPath.ptr, O_RDONLY | PEER_SHADOW_O_CLOEXEC, 0);
    if (fd < 0) return null;
    stat_t st;
    if (fstat(fd, &st) != 0 || cast(size_t)st.st_size < MechPeerShadowImage.sizeof) {
        close(fd);
        return null;
    }
    void* ptr = mmap(null, MechPeerShadowImage.sizeof, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED || ptr is null) return null;
    auto img = cast(MechPeerShadowImage*)ptr;
    if (img.header.magic != MECH_PEER_SHADOW_MAGIC || img.header.version_ != MECH_PEER_SHADOW_VERSION) {
        munmap(ptr, MechPeerShadowImage.sizeof);
        return null;
    }
    return img;
}

pragma(inline, true)
private void lockPeerShadowSlot(PeerShadowSlot* slot) nothrow @nogc {
    while (atomicExchange(&slot.write_lock, cast(ubyte)1) != 0) {}
    uint s = volatileLoad(cast(uint*)&slot.seq);
    volatileStore(cast(uint*)&slot.seq, s + 1U);
    atomicFence();
}

pragma(inline, true)
private void unlockPeerShadowSlot(PeerShadowSlot* slot) nothrow @nogc {
    atomicFence();
    uint s = volatileLoad(cast(uint*)&slot.seq);
    volatileStore(cast(uint*)&slot.seq, s + 1U);
    atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)0);
}

private void parseScalarShadowVal(const(char)[] sVal, out double fOut, out long iOut, out ubyte bOut) nothrow @nogc {
    fOut = 0.0;
    iOut = 0;
    bOut = 0;
    if (sVal.length == 0) return;

    char[96] tmp;
    size_t n = sVal.length < 95 ? sVal.length : 95;
    memcpy(tmp.ptr, sVal.ptr, n);
    tmp[n] = '\0';

    if ((n == 4 && strncasecmp(tmp.ptr, "true", 4) == 0) ||
        (n == 2 && strncasecmp(tmp.ptr, "on", 2) == 0)) {
        fOut = 1.0;
        iOut = 1;
        bOut = 1;
        return;
    }
    if ((n == 5 && strncasecmp(tmp.ptr, "false", 5) == 0) ||
        (n == 3 && strncasecmp(tmp.ptr, "off", 3) == 0)) {
        return;
    }

    char* endPtr = null;
    double dv = strtod(tmp.ptr, &endPtr);
    if (endPtr !is tmp.ptr) {
        fOut = dv;
        iOut = cast(long)dv;
        bOut = (dv != 0.0) ? 1 : 0;
    }
}

void upsertPeerShadowEntry(
    MechPeerShadowImage* img,
    const(char)[] peerName,
    const(char)[] tagName,
    const(char)[] valStr,
    bool isOnline
) nothrow @nogc {
    if (img is null || img.header.magic != MECH_PEER_SHADOW_MAGIC) return;
    if (peerName.length == 0 || tagName.length == 0) return;

    ulong nowMs = peerShadowMonoMs();
    uint count = atomicLoad!(MemoryOrder.acq)(img.header.slot_count);
    if (count > MAX_PEER_SHADOW_SLOTS) count = cast(uint)MAX_PEER_SHADOW_SLOTS;

    PeerShadowSlot* target = null;
    for (uint i = 0; i < count; i++) {
        auto sl = &img.slots[i];
        if (sl.used != 0 && fixedEqualsIgnoreCase(sl.peer_name, peerName) && fixedEqualsIgnoreCase(sl.tag_name, tagName)) {
            target = sl;
            break;
        }
    }

    if (target is null) {
        if (count >= MAX_PEER_SHADOW_SLOTS) return;
        target = &img.slots[count];
        lockPeerShadowSlot(target);
        copyShadowFixed(target.peer_name, peerName);
        copyShadowFixed(target.tag_name, tagName);
        target.used = 1;
        target.online = isOnline ? 1 : 0;
        target.polled_mono_ms = nowMs;
        if (isOnline) {
            double fv; long iv; ubyte bv;
            parseScalarShadowVal(valStr, fv, iv, bv);
            target.f_val = fv;
            target.i_val = iv;
            target.b_val = bv;
            copyShadowFixed(target.val_str, valStr);
            target.updated_mono_ms = nowMs;
        }
        unlockPeerShadowSlot(target);
        atomicStore!(MemoryOrder.rel)(img.header.slot_count, count + 1U);
        return;
    }

    lockPeerShadowSlot(target);
    target.online = isOnline ? 1 : 0;
    target.polled_mono_ms = nowMs;
    if (isOnline) {
        double fv; long iv; ubyte bv;
        parseScalarShadowVal(valStr, fv, iv, bv);
        target.f_val = fv;
        target.i_val = iv;
        target.b_val = bv;
        copyShadowFixed(target.val_str, valStr);
        target.updated_mono_ms = nowMs;
    }
    unlockPeerShadowSlot(target);
}

bool readPeerShadowConsistent(
    const(MechPeerShadowImage)* img,
    const(char)[] peerName,
    const(char)[] tagName,
    out PeerShadowSlot outSlot
) nothrow @nogc {
    if (img is null || img.header.magic != MECH_PEER_SHADOW_MAGIC) return false;
    if (peerName.length == 0 || tagName.length == 0) return false;

    uint count = atomicLoad!(MemoryOrder.acq)(img.header.slot_count);
    if (count > MAX_PEER_SHADOW_SLOTS) count = cast(uint)MAX_PEER_SHADOW_SLOTS;

    for (uint i = 0; i < count; i++) {
        auto sl = &img.slots[i];
        if (sl.used == 0) continue;
        if (!fixedEqualsIgnoreCase(sl.peer_name, peerName)) continue;
        if (!fixedEqualsIgnoreCase(sl.tag_name, tagName)) continue;

        for (int attempt = 0; attempt < 16; attempt++) {
            uint s1 = volatileLoad(cast(uint*)&sl.seq);
            if ((s1 & 1U) != 0) continue;
            atomicFence();
            memcpy(&outSlot, sl, PeerShadowSlot.sizeof);
            atomicFence();
            uint s2 = volatileLoad(cast(uint*)&sl.seq);
            if (s1 == s2) return true;
        }
        return false;
    }
    return false;
}

PeerShadowSnapshot lookupPeerShadow(string peerName, string tagName, const(MechPeerShadowImage)* customImg = null) {
    PeerShadowSnapshot res;
    const(MechPeerShadowImage)* img = customImg !is null ? customImg : g_peer_tag_shadow;
    PeerShadowSlot sl;
    if (!readPeerShadowConsistent(img, peerName, tagName, sl)) {
        res.found = false;
        res.online = false;
        res.stale = true;
        res.age_ms = 999_999;
        return res;
    }
    ulong nowMs = peerShadowMonoMs();
    ulong ageMs = (sl.updated_mono_ms > 0 && nowMs >= sl.updated_mono_ms)
        ? (nowMs - sl.updated_mono_ms)
        : 999_999;
    size_t vlen = strlen(sl.val_str.ptr);
    if (vlen >= sl.val_str.length) vlen = sl.val_str.length - 1;

    res.found = true;
    res.online = (sl.online != 0);
    res.updated_mono_ms = sl.updated_mono_ms;
    res.age_ms = ageMs;
    res.stale = (!res.online || sl.updated_mono_ms == 0 || ageMs > PEER_SHADOW_STALE_MS);
    res.f_val = sl.f_val;
    res.i_val = sl.i_val;
    res.b_val = (sl.b_val != 0);
    res.val_str = sl.val_str[0 .. vlen].idup;
    return res;
}

// ============================================================================
// Shared Scoped Tag & Widget Specification Helpers
// ============================================================================

string normalizeCleanTagName(string raw) {
    string s = raw.strip();
    if (s.startsWith("g.") || s.startsWith("G.")) s = s[2 .. $].strip();
    return s.toLower();
}

bool parsePeerTagBinding(string raw, out string peerName, out string tagName) {
    peerName = "";
    tagName = "";
    string s = raw.strip();
    if (s.length <= 5) return false;
    if (s[0 .. 5].toLower() != "peer:") return false;
    string rem = s[5 .. $].strip();
    auto cIdx = rem.indexOf(":");
    if (cIdx <= 0) return false;
    peerName = rem[0 .. cIdx].strip();
    tagName = rem[cIdx + 1 .. $].strip();
    if (tagName.startsWith("g.") || tagName.startsWith("G.")) {
        tagName = tagName[2 .. $].strip();
    }
    return (peerName.length > 0 && tagName.length > 0);
}

void splitScopedTagName(string raw, out string famName, out string varName) {
    string s = raw.strip();
    if (s.startsWith("g.") || s.startsWith("G.")) s = s[2 .. $].strip();
    auto dot = s.indexOf(".");
    if (dot > 0 && dot + 1 < s.length) {
        famName = s[0 .. dot].strip();
        varName = s[dot + 1 .. $].strip();
    } else {
        famName = "";
        varName = s;
    }
}

bool isInteractiveHmiWidgetType(string rawType) {
    string wt = rawType.strip().toLower();
    switch (wt) {
        case "gui_button", "button_cmd", "custom_commit_btn", "custom_estop",
             "gui_toggle", "gui_toggle_slider", "toggle_switch", "gui_latch_btn",
             "gui_check_box", "gui_checkbox", "custom_hoa_switch", "gui_switch",
             "gui_slider", "gui_slider_bar", "slider_sp", "gui_knob",
             "gui_spinner", "setpoint_nudge", "gui_numberbox", "gui_number_box", "gui_value_box",
             "gui_textbox", "gui_text_box",
             "gui_dropdownbox", "gui_dropdown_box", "gui_combo_box",
             "job_table", "custom_job_table", "table":
            return true;
        default:
            return false;
    }
}

private string specJStr(const ref JSONValue obj, string key, string def = "") {
    if (obj.type != JSONType.object) return def;
    if (auto p = key in obj) {
        if (p.type == JSONType.string) return p.str;
        if (p.type == JSONType.integer) return to!string(p.integer);
        if (p.type == JSONType.uinteger) return to!string(p.uinteger);
        if (p.type == JSONType.float_) return to!string(p.floating);
        if (p.type == JSONType.true_) return "true";
        if (p.type == JSONType.false_) return "false";
    }
    return def;
}

bool isTagBoundInHmiConfig(const ref JSONValue hmiCfg, string gname) {
    string clean = normalizeCleanTagName(gname);
    if (clean.length == 0) return false;
    bool isPeer = clean.startsWith("peer:");
    string famName, varName;
    if (!isPeer) splitScopedTagName(clean, famName, varName);
    string shortVar = varName.toLower();

    if (hmiCfg.type != JSONType.object) return false;
    auto pw = "widgets" in hmiCfg;
    if (pw is null || pw.type != JSONType.array) return false;

    static immutable string[5] bindKeys = ["bind_global", "bound_global", "write_global", "target_global", "watch_global"];
    foreach (w; pw.array) {
        if (w.type != JSONType.object) continue;
        foreach (gk; bindKeys) {
            string gv = normalizeCleanTagName(specJStr(w, gk));
            if (gv.length == 0) continue;
            if (gv == clean) return true;
            if (!isPeer && !gv.startsWith("peer:") && shortVar.length > 0) {
                if (gv == shortVar) return true;
                string wf, wv;
                splitScopedTagName(gv, wf, wv);
                if (wv.toLower() == shortVar && (famName.length == 0 || wf.length == 0 || wf.toLower() == famName.toLower())) {
                    return true;
                }
            }
        }
    }
    return false;
}

private bool doesHmiWidgetTagMatchForWrite(string gv, string clean, bool isPeer, string famName, string shortVar) {
    if (gv.length == 0) return false;
    if (isPeer || gv.startsWith("peer:")) {
        return gv == clean;
    }
    if (shortVar.length == 0) return gv == clean;

    string wf, wv;
    splitScopedTagName(gv, wf, wv);
    if (wv.toLower() != shortVar) return false;

    string reqFam = famName.toLower();
    string widFam = wf.toLower();
    if (reqFam.length > 0 && widFam.length > 0) {
        return reqFam == widFam;
    }
    if (widFam.length == 0 && reqFam.length > 0) {
        // Bare widget tag only falls back to GENERAL.<tag>, never cross-family racks
        return reqFam == "general";
    }
    if (reqFam.length == 0 && widFam.length > 0) {
        // Bare request tag only matches GENERAL.<tag> (scoped non-GENERAL requires explicit scope or unambiguous single-slot resolution)
        return widFam == "general";
    }
    return true;
}

bool isTagWritableByHmiConfig(const ref JSONValue hmiCfg, string gname) {
    string clean = normalizeCleanTagName(gname);
    if (clean.length == 0) return false;
    bool isPeer = clean.startsWith("peer:");
    string famName, varName;
    if (!isPeer) splitScopedTagName(clean, famName, varName);
    string shortVar = varName.toLower();

    if (hmiCfg.type != JSONType.object) return false;
    auto pw = "widgets" in hmiCfg;
    if (pw is null || pw.type != JSONType.array) return false;

    static immutable string[4] writeKeys = ["write_global", "target_global", "bind_global", "bound_global"];
    foreach (w; pw.array) {
        if (w.type != JSONType.object) continue;
        if (!isInteractiveHmiWidgetType(specJStr(w, "type"))) continue;

        bool hasExplicitTarget = false;
        foreach (gk; writeKeys) {
            string gv = normalizeCleanTagName(specJStr(w, gk));
            if (gv.length == 0) continue;
            hasExplicitTarget = true;
            if (doesHmiWidgetTagMatchForWrite(gv, clean, isPeer, famName, shortVar)) {
                return true;
            }
        }
        if (!hasExplicitTarget) {
            string gv = normalizeCleanTagName(specJStr(w, "watch_global"));
            if (doesHmiWidgetTagMatchForWrite(gv, clean, isPeer, famName, shortVar)) {
                return true;
            }
        }
    }
    return false;
}

bool isQueueWidgetBoundInHmiConfig(const ref JSONValue hmiCfg) {
    if (hmiCfg.type != JSONType.object) return false;
    auto pw = "widgets" in hmiCfg;
    if (pw is null || pw.type != JSONType.array) return false;
    foreach (w; pw.array) {
        if (w.type != JSONType.object) continue;
        string wt = specJStr(w, "type").strip().toLower();
        if (wt == "job_table" || wt == "custom_job_table" || wt == "table") return true;
    }
    return false;
}

bool isBlockBoundInHmiConfig(const ref JSONValue hmiCfg, string bname) {
    string clean = bname.strip().toLower();
    if (clean.length == 0) return false;
    auto pIdx = clean.indexOf("(");
    if (pIdx > 0) clean = clean[0 .. pIdx].strip();

    if (hmiCfg.type != JSONType.object) return false;
    auto pw = "widgets" in hmiCfg;
    if (pw is null || pw.type != JSONType.array) return false;

    static immutable string[11] blockKeys = [
        "target_block", "on_target_block", "off_target_block",
        "hand_target_block", "auto_target_block",
        "inc_target_block", "dec_target_block",
        "on_block", "off_block", "block", "action_val"
    ];
    foreach (w; pw.array) {
        if (w.type != JSONType.object) continue;
        foreach (bk; blockKeys) {
            string bv = specJStr(w, bk).strip().toLower();
            if (bv.length == 0) continue;
            auto bp = bv.indexOf("(");
            if (bp > 0) bv = bv[0 .. bp].strip();
            if (bv == clean) return true;
        }
    }
    return false;
}

string resolveHmiWidgetTargetBlock(const ref JSONValue wObj, string valStr, string toggleState = "", string hoaPos = "") {
    if (wObj.type != JSONType.object) return "";
    string wt = specJStr(wObj, "type").strip().toLower();
    if (wt == "custom_hoa_switch") {
        string posUp = hoaPos.strip().toUpper();
        string handVal = specJStr(wObj, "hand_val", "1").strip();
        string offVal  = specJStr(wObj, "off_val", "0").strip();
        string autoVal = specJStr(wObj, "auto_val", "2").strip();
        if (posUp == "HAND" || (posUp.length == 0 && valStr.strip() == handVal)) {
            return specJStr(wObj, "hand_target_block", specJStr(wObj, "target_block")).strip();
        }
        if (posUp == "OFF" || (posUp.length == 0 && valStr.strip() == offVal)) {
            return specJStr(wObj, "off_target_block", specJStr(wObj, "target_block")).strip();
        }
        if (posUp == "AUTO" || (posUp.length == 0 && valStr.strip() == autoVal)) {
            return specJStr(wObj, "auto_target_block", specJStr(wObj, "target_block")).strip();
        }
        return specJStr(wObj, "target_block").strip();
    }
    if (wt == "gui_toggle" || wt == "gui_toggle_slider" || wt == "gui_check_box" || wt == "gui_checkbox" || wt == "toggle_switch" || wt == "gui_latch_btn") {
        string onVal = specJStr(wObj, "on_value", specJStr(wObj, "on_val", "1"));
        bool isOn = (toggleState == "ON") || (toggleState.length == 0 && (valStr == onVal || valStr == "1" || valStr.toLower() == "true"));
        if (isOn) return specJStr(wObj, "on_target_block", specJStr(wObj, "on_block", specJStr(wObj, "target_block"))).strip();
        return specJStr(wObj, "off_target_block", specJStr(wObj, "off_block", specJStr(wObj, "target_block"))).strip();
    }
    return specJStr(wObj, "target_block", specJStr(wObj, "on_target_block", specJStr(wObj, "on_block"))).strip();
}

string[] parseDropdownOptions(const ref JSONValue wObj) {
    string[] opts;
    if (wObj.type == JSONType.object) {
        if (auto po = "options" in wObj) {
            if (po.type == JSONType.array) {
                foreach (el; po.array) {
                    string s = el.type == JSONType.string ? el.str.strip() : el.toString().strip();
                    if (s.length > 0) opts ~= s;
                }
            } else if (po.type == JSONType.string) {
                string raw = po.str;
                foreach (part; raw.split(";")) {
                    foreach (sub; part.split(",")) {
                        string t = sub.strip();
                        if (t.length > 0) opts ~= t;
                    }
                }
            }
        }
        if (opts.length == 0) {
            string rawCsv = specJStr(wObj, "options_csv", specJStr(wObj, "items", ""));
            foreach (part; rawCsv.split(";")) {
                foreach (sub; part.split(",")) {
                    string t = sub.strip();
                    if (t.length > 0) opts ~= t;
                }
            }
        }
    }
    if (opts.length == 0) {
        opts = ["OFF", "HAND", "AUTO"];
    }
    return opts;
}

void evaluateAlarmBannerState(string rawVal, double numVal, bool boolVal, string okText, string faultText, out bool isActive, out string bannerMsg) {
    string trimmed = rawVal.strip();
    string up = trimmed.toUpper();
    if (trimmed.length == 0 || up == "0" || up == "0.0" || up == "FALSE" || up == "OFF" || up == "OK" || up == "NONE" || up == "NOMINAL" || up == "NORMAL" || up == "CLEAR") {
        isActive = false;
    } else if (boolVal || numVal != 0.0) {
        isActive = true;
    } else {
        // Non-empty fault message string (e.g. "OVER_TEMP_TRIP")
        isActive = true;
    }

    if (isActive) {
        if (faultText.strip().length > 0) bannerMsg = faultText.strip();
        else if (trimmed.length > 0 && up != "1" && up != "TRUE") bannerMsg = trimmed;
        else bannerMsg = "ACTIVE ALARM / FAULT DETECTED";
    } else {
        bannerMsg = okText.strip().length > 0 ? okText.strip() : "SYSTEM NOMINAL — NO ACTIVE ALARMS";
    }
}
