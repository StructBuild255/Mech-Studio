module hmi_raylib;

import core.stdc.stdlib : exit;
import core.stdc.stdio : rename;
import core.stdc.string : strlen;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, MAP_SHARED, MAP_PRIVATE, MAP_FIXED, MAP_ANON, MAP_FAILED;
import core.sys.posix.sys.stat : stat, fstat, stat_t, chmod, fchmod;
import core.sys.posix.sys.types : off_t, ino_t;
import core.sys.posix.fcntl : open, O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC;
import core.sys.posix.signal : sigaction_t, sigaction, sigemptyset, siginfo_t, SIGBUS, SA_SIGINFO, SA_NODEFER;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC;
import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.sys.posix.netinet.in_;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.arpa.inet : inet_addr;
import core.sys.posix.unistd : close, write, read, getpid;
import std.stdio : writeln, writefln;
import std.string : strip, toLower, toUpper, toStringz, indexOf, split;
import std.algorithm.searching : startsWith;
import std.conv : to, octal;
import std.json;
import std.format : format;
import std.math : cos, sin, PI, fmin, fmax, fabs, round, isNaN, isFinite;
import std.file : writeFile = write, exists, readText, remove;

import shm_layout;
import shm_gvl;
import hmi.widget_spec;

__gshared string g_local_auth_token = "";
__gshared MechPeerShadowImage* g_peer_shadow_client = null;
__gshared shared(bool) g_hmi_shutting_down = false;

string resolveHmiWorkspaceRoot() {
    import std.file : thisExePath, getcwd;
    import std.path : dirName, buildNormalizedPath, buildPath;
    import std.process : environment;
    try {
        string envWs = environment.get("MECH_WORKSPACE_ROOT", "").strip();
        if (envWs.length > 0 && exists(envWs)) return buildNormalizedPath(envWs);
    } catch (Exception) {}
    try {
        string exeDir = buildNormalizedPath(dirName(thisExePath()));
        if (exists(buildPath(exeDir, "ui")) || exists(buildPath(exeDir, "hal_build")) ||
            exists(buildPath(exeDir, ".local_api_token")) || exists(buildPath(exeDir, "mech_studio_server"))) {
            return exeDir;
        }
    } catch (Exception) {}
    if (exists("/opt/Mech-Studio")) return "/opt/Mech-Studio";
    if (exists("/opt/MechStudio")) return "/opt/MechStudio";
    try { return buildNormalizedPath(getcwd()); } catch (Exception) { return "."; }
}

void loadLocalHmiAuthToken() {
    if (g_local_auth_token.length > 0) return;
    import std.process : environment;
    string envDd = "";
    try { envDd = environment.get("MECH_DATA_DIR", "").strip(); } catch (Exception) {}
    string ws = resolveHmiWorkspaceRoot();
    string[] cands;
    if (envDd.length > 0) cands ~= envDd ~ "/.local_api_token";
    cands ~= [
        "/var/lib/mech/mech-studio/.local_api_token",
        ws ~ "/.local_api_token",
        ".local_api_token",
        "/opt/Mech-Studio/.local_api_token",
        "/opt/MechStudio/.local_api_token"
    ];
    foreach (p; cands) {
        try {
            if (exists(p)) {
                string t = readText(p).strip();
                if (t.length >= 16) {
                    g_local_auth_token = t;
                    return;
                }
            }
        } catch (Exception) {}
    }
}

void ensurePeerShadowClient() nothrow @nogc {
    if (g_peer_shadow_client !is null) {
        if (g_peer_shadow_client.header.magic == MECH_PEER_SHADOW_MAGIC) return;
        munmap(g_peer_shadow_client, MechPeerShadowImage.sizeof);
        g_peer_shadow_client = null;
    }
    g_peer_shadow_client = attachPeerShadowReader(MECH_PEER_SHADOW_SHM_PATH);
}

__gshared string g_shm_active_path = "";
__gshared ino_t  g_shm_mapped_ino  = 0;
__gshared shared(bool) g_shm_sigbus_tripped = false;
__gshared bool   g_flight_drawer_open = false;

extern(C) void handleHmiShmSigbus(int sig, siginfo_t* info, void* uctx) nothrow @nogc {
    auto cur = g_mech_shm;
    if (cur !is null && info !is null) {
        size_t base = cast(size_t)cur;
        size_t addr = cast(size_t)info.si_addr;
        if (addr >= base && addr < base + MECH_SHM_TOTAL_BYTES) {
            void* z = mmap(cur, MECH_SHM_TOTAL_BYTES, PROT_READ, MAP_PRIVATE | MAP_FIXED | MAP_ANON, -1, 0);
            if (z !is MAP_FAILED) {
                atomicStore!(MemoryOrder.rel)(g_shm_sigbus_tripped, true);
                return;
            }
        }
    }
    import core.sys.posix.unistd : _exit;
    _exit(128 + sig);
}

void installHmiSigbusGuard() nothrow @nogc {
    sigaction_t sa;
    sigemptyset(&sa.sa_mask);
    sa.sa_sigaction = &handleHmiShmSigbus;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigaction(SIGBUS, &sa, null);
}

ulong hmiMonoNs() nothrow @nogc {
    timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
    }
    return 0;
}

bool isHmiPreviewLeaseActive() nothrow {
    try {
        string lp = mechHmiPreviewLeasePath();
        int fd = open(lp.toStringz(), O_RDONLY | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0);
        if (fd < 0) return false;
        scope(exit) close(fd);
        char[64] buf = 0;
        auto n = read(fd, buf.ptr, buf.sizeof - 1);
        if (n <= 0) return false;
        ulong leaseNs = 0;
        for (ptrdiff_t i = 0; i < n; ++i) {
            char c = buf[i];
            if (c >= '0' && c <= '9') {
                leaseNs = leaseNs * 10UL + cast(ulong)(c - '0');
            } else if (leaseNs > 0) {
                break;
            }
        }
        if (leaseNs == 0) return false;
        ulong nowNs = hmiMonoNs();
        return nowNs >= leaseNs && (nowNs - leaseNs) <= MECH_HMI_PREVIEW_LEASE_NS;
    } catch (Throwable) {
        return false;
    }
}

private bool writeAtomicHmiRunFile(string path, const(ubyte)[] data, int modeBits = octal!600) nothrow {
    try {
        string tmpPath = path ~ ".tmp";
        int fd = open(tmpPath.toStringz(),
            O_WRONLY | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, modeBits);
        if (fd < 0) return false;
        fchmod(fd, modeBits);
        size_t off = 0;
        while (off < data.length) {
            auto wn = write(fd, data.ptr + off, data.length - off);
            if (wn <= 0) break;
            off += cast(size_t)wn;
        }
        close(fd);
        if (off != data.length) return false;
        return rename(tmpPath.toStringz(), path.toStringz()) == 0;
    } catch (Throwable) {
        return false;
    }
}

void attachMechShmClient() {
    import std.process : environment;
    loadLocalHmiAuthToken();
    atomicStore!(MemoryOrder.rel)(g_shm_sigbus_tripped, false);
    string shmPath = "/dev/shm/mech_gvl";
    try {
        string envShm = environment.get("MECH_SHM_PATH", "").strip();
        if (envShm.length > 0) shmPath = envShm;
    } catch (Exception) {}

    string openedPath = shmPath;
    int fd = open(shmPath.toStringz(), O_RDONLY | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0);
    if (fd < 0 && shmPath == "/dev/shm/mech_gvl") {
        import core.sys.posix.unistd : geteuid;
        string alt = format("/dev/shm/mech_gvl_%u", cast(uint)geteuid());
        fd = open(alt.toStringz(), O_RDONLY | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0);
        if (fd >= 0) openedPath = alt;
    }
    if (fd >= 0) {
        scope(exit) close(fd);
        stat_t st;
        if (fstat(fd, &st) == 0 && st.st_size >= cast(off_t)MECH_SHM_TOTAL_BYTES) {
            void* ptr = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ, MAP_SHARED, fd, 0);
            if (ptr !is MAP_FAILED && ptr !is null) {
                auto cand = cast(MechShmLayout*)ptr;
                if (cand.header.magic == MECH_SHM_MAGIC && cand.header.version_ == SHM_GVL_VERSION) {
                    if (g_mech_shm !is null) {
                        munmap(g_mech_shm, MECH_SHM_TOTAL_BYTES);
                    }
                    g_mech_shm = cand;
                    g_shm_active_path = openedPath;
                    g_shm_mapped_ino  = st.st_ino;
                } else {
                    munmap(ptr, MECH_SHM_TOTAL_BYTES);
                }
            }
        }
    }
    ensurePeerShadowClient();
}

void syncMechShmClientAttachment() {
    if (atomicLoad!(MemoryOrder.acq)(g_shm_sigbus_tripped) || g_mech_shm is null || g_shm_active_path.length == 0) {
        if (g_mech_shm !is null) {
            munmap(g_mech_shm, MECH_SHM_TOTAL_BYTES);
            g_mech_shm = null;
            g_shm_mapped_ino = 0;
        }
        attachMechShmClient();
        return;
    }
    stat_t st;
    if (stat(g_shm_active_path.toStringz(), &st) != 0 ||
        st.st_ino != g_shm_mapped_ino ||
        st.st_size < cast(off_t)MECH_SHM_TOTAL_BYTES ||
        g_mech_shm.header.magic != MECH_SHM_MAGIC ||
        g_mech_shm.header.version_ != SHM_GVL_VERSION) {
        munmap(g_mech_shm, MECH_SHM_TOTAL_BYTES);
        g_mech_shm = null;
        g_shm_mapped_ino = 0;
        attachMechShmClient();
    }
}

/// Strict FAMILY.name resolution via ShmVarSlot.family; bare names allow unique/GENERAL lookup.
/// Never falls back from one rack/family onto another rack's bare tag (F-13).
int shmFindSlot(string rawName) {
    if (g_mech_shm is null || rawName.length == 0) return -1;
    string s = rawName.strip();
    if (s.length > 2 && (s[0 .. 2] == "g." || s[0 .. 2] == "G.")) {
        s = s[2 .. $].strip();
    }
    foreach (i, ch; s) {
        if (ch == ' ' || ch == '(' || ch == '\t') {
            s = s[0 .. i];
            break;
        }
    }
    if (s.length == 0) return -1;
    bool hasDot = (s.indexOf(".") > 0);
    return shmFindSlotBySlice(g_mech_shm, s, !hasDot);
}

alias findShmSlotByName = shmFindSlot;

bool isClientSlotReadOnlyOrForced(string rawName) {
    if (g_mech_shm is null || rawName.length == 0) return false;
    string pNode, pTag;
    if (parsePeerTagBinding(rawName, pNode, pTag)) return false;
    int idx = shmFindSlot(rawName);
    if (idx < 0) return false;
    auto slot = &g_mech_shm.globals[idx];
    return slot.read_only != 0 || atomicLoad!(MemoryOrder.acq)(slot.forced) != 0;
}

string formatHmiTagLabel(string rawTag) {
    string s = rawTag.strip();
    if (s.length == 0) return "";
    if (s.toLower().startsWith("peer:")) return s;
    if (s.length > 2 && (s[0 .. 2] == "g." || s[0 .. 2] == "G.")) return "g." ~ s[2 .. $].strip();
    return "g." ~ s;
}

extern(C) @nogc nothrow {
    struct Vector2 {
        float x;
        float y;
    }

    struct Rectangle {
        float x;
        float y;
        float width;
        float height;
    }

    struct Color {
        ubyte r;
        ubyte g;
        ubyte b;
        ubyte a;
    }

    struct Camera2D {
        Vector2 offset;
        Vector2 target;
        float rotation;
        float zoom;
    }

    struct Texture2D {
        uint id;
        int width;
        int height;
        int mipmaps;
        int format;
    }

    struct GlyphInfo;

    struct Font {
        int baseSize;
        int glyphCount;
        int glyphPadding;
        Texture2D texture;
        Rectangle* recs;
        GlyphInfo* glyphs;
    }

    enum int FLAG_VSYNC_HINT         = 0x00000040;
    enum int FLAG_WINDOW_RESIZABLE   = 0x00000004;
    enum int MOUSE_BUTTON_LEFT       = 0;
    enum int LOG_WARNING             = 4;
    enum int TEXTURE_FILTER_BILINEAR = 1;

    void SetConfigFlags(uint flags);
    void SetTraceLogLevel(int logLevel);
    void InitWindow(int width, int height, const(char)* title);
    void CloseWindow();
    bool WindowShouldClose();
    bool IsWindowReady();
    void SetTargetFPS(int fps);
    void SetWindowSize(int width, int height);
    int GetScreenWidth();
    int GetScreenHeight();

    void BeginDrawing();
    void EndDrawing();
    void ClearBackground(Color color);
    void BeginMode2D(Camera2D camera);
    void EndMode2D();
    Vector2 GetScreenToWorld2D(Vector2 position, Camera2D camera);

    void DrawRectangle(int posX, int posY, int width, int height, Color color);
    void DrawRectangleRec(Rectangle rec, Color color);
    void DrawRectangleLinesEx(Rectangle rec, float lineThick, Color color);
    void DrawCircle(int centerX, int centerY, float radius, Color color);
    void DrawCircleLines(int centerX, int centerY, float radius, Color color);
    void DrawLineEx(Vector2 startPos, Vector2 endPos, float thick, Color color);
    void DrawRing(Vector2 center, float innerRadius, float outerRadius, float startAngle, float endAngle, int segments, Color color);
    void DrawText(const(char)* text, int posX, int posY, int fontSize, Color color);
    int MeasureText(const(char)* text, int fontSize);

    Font LoadFontEx(const(char)* fileName, int fontSize, int* codepoints, int codepointCount);
    Font GetFontDefault();
    Texture2D LoadTexture(const(char)* fileName);
    void UnloadTexture(Texture2D texture);
    void SetTextureFilter(Texture2D texture, int filter);
    void DrawTexturePro(Texture2D texture, Rectangle source, Rectangle dest, Vector2 origin, float rotation, Color tint);
    void DrawTextEx(Font font, const(char)* text, Vector2 position, float fontSize, float spacing, Color tint);
    Vector2 MeasureTextEx(Font font, const(char)* text, float fontSize, float spacing);
    struct Image {
        void* data;
        int width;
        int height;
        int mipmaps;
        int format;
    }
    Image LoadImageFromScreen();
    void UnloadImage(Image image);
    ubyte* ExportImageToMemory(Image image, const(char)* fileType, int* fileSize);
    void MemFree(void* ptr);

    Vector2 GetMousePosition();
    bool IsMouseButtonPressed(int button);
    bool IsMouseButtonDown(int button);
    bool CheckCollisionPointRec(Vector2 point, Rectangle rec);

    enum KEY_ESCAPE = 256;
    enum KEY_ENTER = 257;
    enum KEY_BACKSPACE = 259;
    enum KEY_KP_ENTER = 335;
    int GetCharPressed();
    bool IsKeyPressed(int key);
    float GetMouseWheelMove();
}

struct HmiZone {
    string label;
    double min_val = 0;
    double max_val = 100;
    string color = "#3fb950";
}

struct HmiWidget {
    string id;
    string type;
    int tab_index = 0;
    string label;
    string watch_global;
    string write_global;
    string unit;
    string sub_label_mode = "PCT";
    string sub_label_text = "";
    int title_font_size = 12;
    int value_font_size = 16;
    int sub_font_size = 10;
    double min_val = 0;
    double max_val = 100;
    double warn_val = 80;
    double step_val = 1.0;
    int precision = -1;
    int pulse_ms = 0;
    string release_value = "0";
    string axis_name = "";
    int motion_axis_idx = 0;
    bool require_homing = false;
    float x = 20;
    float y = 55;
    float w = 200;
    float h = 95;
    string color = "#58a6ff";
    string on_label = "ON";
    string off_label = "OFF";
    string on_color = "#3fb950";
    string off_color = "#48566a";
    string on_value = "1";
    string off_value = "0";
    string set_value = "1";
    string hand_val = "1";
    string off_val = "0";
    string auto_val = "2";
    string target_block;
    string on_target_block;
    string off_target_block;
    string hand_target_block;
    string auto_target_block;
    string inc_target_block;
    string dec_target_block;
    string[] options;
    int history_len = 60;
    bool auto_scale_y = true;
    float line_width = 2.5f;
    string ok_text = "";
    string fault_text = "";
    bool show_controls = true;
    bool barcode_scan = true;
    HmiZone[] zones;
    int state = 0;
    bool has_state = false;
}

struct HmiQueueItem {
    long id = 0;
    string job_code;
    int seq_order = 0;
    string part_name;
    double target_pos = 0.0;
    int qty_req = 1;
    int qty_done = 0;
    string status = "PENDING";
    string notes;
}

struct HmiHttpJob {
    string method;
    string path;
    string bodyStr;
}

__gshared Mutex g_async_mutex;
__gshared HmiHttpJob[] g_http_jobs;
__gshared string g_pending_raw_hmi_json = "";
__gshared string g_pending_raw_queue_json = "";
__gshared shared(bool) g_has_job_table_widget = false;
__gshared string g_queue_job_code = "";
__gshared long g_queue_active_id = 0;
__gshared int g_queue_total_rows = 0;
__gshared int g_queue_done_rows = 0;
__gshared HmiQueueItem[] g_queue_items;
__gshared int[string] g_job_table_scroll;
__gshared string g_barcode_buf = "";
__gshared ulong g_barcode_last_char_ms = 0;

__gshared string g_window_title = "MECH STUDIO // OPERATOR HMI";
__gshared int g_base_w = 800;
__gshared int g_base_h = 480;
__gshared string g_orientation = "NORMAL";
__gshared int g_rotation_deg = 0;
__gshared string g_bg_color = "#0d1117";
__gshared string g_bg_style = "blueprint";
__gshared string g_bg_image = "";
__gshared int g_bg_opacity = 100;
__gshared double g_grid_opacity = 0.45;
__gshared Texture2D g_bg_tex;
__gshared bool g_has_bg_tex = false;
__gshared string g_loaded_bg_image = "";
__gshared int g_active_tab = 0;
__gshared string[] g_tabs = ["MAIN OPS", "I/O & RELAYS", "DEVICE DIAG"];

__gshared HmiWidget[] g_widgets;
__gshared bool[string] g_local_toggle_state;
__gshared double[string] g_local_num_state;
__gshared string[string] g_local_str_state;
__gshared ulong[string] g_local_override_until_ms;
__gshared ulong[string] g_armed_until_ms;
__gshared double[][string] g_sparkline_history;
__gshared string g_open_dropdown_id = "";
__gshared string g_active_slider_id = "";

__gshared string g_last_cfg_sig = "";
__gshared string g_toast_msg = "";
__gshared int g_toast_frames = 0;
__gshared Color g_toast_col = Color(63, 185, 80, 255);
__gshared string g_last_clicked_widget = "";
__gshared string g_last_triggered_block = "";
__gshared Vector2 g_last_raw_click = Vector2(0, 0);
__gshared Vector2 g_last_world_click = Vector2(0, 0);
__gshared Font g_font;
__gshared bool g_has_font = false;

/// Inflate interactive touch hitboxes to >= 44 physical pixels when letterbox scale < 0.75
pragma(inline, true)
Rectangle touchHitRect(Rectangle r, float uniScale) nothrow @nogc {
    if (uniScale <= 0.05f || uniScale >= 0.75f) return r;
    float minWorld = 44.0f / uniScale;
    float nw = r.width < minWorld ? minWorld : r.width;
    float nh = r.height < minWorld ? minWorld : r.height;
    float cx = r.x + r.width * 0.5f;
    float cy = r.y + r.height * 0.5f;
    return Rectangle(cx - nw * 0.5f, cy - nh * 0.5f, nw, nh);
}

string stripHmiTabPrefix(string raw, size_t idx = 0) {
    string s = raw.strip();
    size_t colonPos = 0;
    bool hasDigits = false;
    while (colonPos < s.length && s[colonPos] >= '0' && s[colonPos] <= '9') {
        hasDigits = true;
        colonPos++;
    }
    while (colonPos < s.length && (s[colonPos] == ' ' || s[colonPos] == '\t')) {
        colonPos++;
    }
    if (hasDigits && colonPos < s.length && s[colonPos] == ':') {
        s = s[colonPos + 1 .. $].strip();
    }
    if (s.length == 0) return format("SCREEN %d", idx + 1);
    return s;
}

void initCrispFont() {
    string[] candidates = [
        "/usr/share/fonts/truetype/noto/NotoSansMono-Bold.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
        "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
        "/usr/share/fonts/truetype/lato/Lato-Bold.ttf"
    ];
    foreach (fp; candidates) {
        try {
            if (exists(fp)) {
                g_font = LoadFontEx(fp.toStringz(), 48, null, 250);
                if (g_font.texture.id != 0) {
                    SetTextureFilter(g_font.texture, TEXTURE_FILTER_BILINEAR);
                    g_has_font = true;
                    writefln("[HMI] Loaded TrueType font: %s", fp);
                    return;
                }
            }
        } catch (Exception) {}
    }
}

int measureTextPx(string txt, int fontSize) {
    if (txt.length == 0) return 0;
    if (g_has_font) {
        Vector2 v = MeasureTextEx(g_font, txt.toStringz(), cast(float)fontSize, 0.8f);
        return cast(int)(v.x + 0.5f);
    }
    return MeasureText(txt.toStringz(), fontSize);
}

void drawTextPx(string txt, float x, float y, int fontSize, Color col) {
    if (txt.length == 0) return;
    if (g_has_font) {
        DrawTextEx(g_font, txt.toStringz(), Vector2(x, y), cast(float)fontSize, 0.8f, col);
    } else {
        DrawText(txt.toStringz(), cast(int)x, cast(int)y, fontSize, col);
    }
}

void writeHmiDiagState() {
    try {
        JSONValue st = parseJSON("{}");
        st["pid"] = JSONValue(cast(long)getpid());
        st["orientation"] = JSONValue(g_orientation);
        st["rotation"] = JSONValue(cast(long)g_rotation_deg);
        st["base_w"] = JSONValue(cast(long)g_base_w);
        st["base_h"] = JSONValue(cast(long)g_base_h);
        st["active_tab"] = JSONValue(cast(long)g_active_tab);
        st["widget_count"] = JSONValue(cast(long)g_widgets.length);
        st["last_clicked_widget"] = JSONValue(g_last_clicked_widget);
        st["last_triggered_block"] = JSONValue(g_last_triggered_block);
        st["last_raw_x"] = JSONValue(g_last_raw_click.x);
        st["last_raw_y"] = JSONValue(g_last_raw_click.y);
        st["last_world_x"] = JSONValue(g_last_world_click.x);
        st["last_world_y"] = JSONValue(g_last_world_click.y);
        string outStr = st.toString() ~ "\n";
        writeAtomicHmiRunFile(mechHmiStatePath(), cast(const(ubyte)[])outStr, octal!600);
    } catch (Exception) {}
}

Color hexToColor(string hex, Color fallback = Color(88, 166, 255, 255)) {
    string s = hex.strip();
    if (s.length == 0) return fallback;
    string up = s.toUpper();
    if (up == "CYAN" || up == "BLUE") return Color(88, 166, 255, 255);
    if (up == "GREEN") return Color(63, 185, 80, 255);
    if (up == "AMBER") return Color(210, 153, 34, 255);
    if (up == "CORAL" || up == "RED") return Color(248, 81, 73, 255);
    if (up == "PURPLE") return Color(210, 168, 255, 255);
    if (s[0] == '#') s = s[1 .. $];
    if (s.length >= 6) {
        try {
            ubyte r = to!ubyte(s[0 .. 2], 16);
            ubyte g = to!ubyte(s[2 .. 4], 16);
            ubyte b = to!ubyte(s[4 .. 6], 16);
            return Color(r, g, b, 255);
        } catch (Exception) {}
    }
    return fallback;
}

Color withAlpha(Color c, ubyte a) {
    return Color(c.r, c.g, c.b, a);
}

string httpRequestLocal(string method, string path, string bodyStr = "") {
    int sock = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
    if (sock < 0) return "";
    scope(exit) close(sock);

    int one = 1;
    setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, cast(socklen_t)one.sizeof);

    timeval tv;
    tv.tv_sec = 1;
    tv.tv_usec = 500_000;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t)tv.sizeof);
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t)tv.sizeof);

    sockaddr_in addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(12000);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");

    if (connect(sock, cast(sockaddr*)&addr, addr.sizeof) < 0) {
        return "";
    }

    loadLocalHmiAuthToken();
    string authHdr = g_local_auth_token.length > 0 ? format("X-Mech-Token: %s\r\n", g_local_auth_token) : "";
    string req = format("%s %s HTTP/1.1\r\nHost: 127.0.0.1:12000\r\n%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
        method, path, authHdr, bodyStr.length, bodyStr);
    const(char)* ptr = req.ptr;
    size_t rem = req.length;
    while (rem > 0) {
        auto w = write(sock, ptr, rem);
        if (w <= 0) break;
        ptr += w;
        rem -= w;
    }

    char[8192] buf;
    char[] resp;
    while (true) {
        auto n = read(sock, buf.ptr, buf.length);
        if (n <= 0) break;
        resp ~= buf[0 .. n];
    }
    string full = cast(string)resp;
    auto idx = full.indexOf("\r\n\r\n");
    if (idx >= 0) return full[idx + 4 .. $];
    return "";
}

ubyte[] httpFetchBytesLocal(string relPath) {
    if (relPath.length == 0 || relPath.indexOf("://") >= 0 || relPath.startsWith("//") ||
        relPath.indexOf("\r") >= 0 || relPath.indexOf("\n") >= 0) {
        return null;
    }
    string normPath = relPath[0] == '/' ? relPath : ("/" ~ relPath);
    int sock = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
    if (sock < 0) return null;
    scope(exit) close(sock);

    timeval tv;
    tv.tv_sec = 2;
    tv.tv_usec = 0;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t)tv.sizeof);
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t)tv.sizeof);

    sockaddr_in addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(12000);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (connect(sock, cast(sockaddr*)&addr, addr.sizeof) < 0) return null;

    loadLocalHmiAuthToken();
    string authHdr = g_local_auth_token.length > 0 ? format("X-Mech-Token: %s\r\n", g_local_auth_token) : "";
    string req = format("GET %s HTTP/1.1\r\nHost: 127.0.0.1:12000\r\n%sConnection: close\r\n\r\n", normPath, authHdr);
    const(char)* ptr = req.ptr;
    size_t rem = req.length;
    while (rem > 0) {
        auto w = write(sock, ptr, rem);
        if (w <= 0) break;
        ptr += w;
        rem -= w;
    }

    enum size_t MAX_BG_BYTES = 8 * 1024 * 1024;
    ubyte[8192] buf;
    ubyte[] resp;
    while (resp.length < MAX_BG_BYTES) {
        auto n = read(sock, buf.ptr, buf.length);
        if (n <= 0) break;
        resp ~= buf[0 .. n];
    }
    string hdrProbe = cast(string)resp;
    auto idx = hdrProbe.indexOf("\r\n\r\n");
    if (idx < 0) return null;
    string statusLine = hdrProbe[0 .. idx];
    if (!statusLine.startsWith("HTTP/1.1 200") && !statusLine.startsWith("HTTP/1.0 200")) return null;
    return resp[cast(size_t)idx + 4 .. $];
}

void enqueueHmiHttpJob(string method, string path, string bodyStr) {
    if (g_async_mutex is null) return;
    synchronized (g_async_mutex) {
        if (g_http_jobs.length < 128) {
            g_http_jobs ~= HmiHttpJob(method, path, bodyStr);
        }
    }
}

private void hmiAsyncWorkerLoop() {
    ulong iter = 0;
    while (!atomicLoad(g_hmi_shutting_down)) {
        HmiHttpJob[] batch;
        synchronized (g_async_mutex) {
            if (g_http_jobs.length > 0) {
                batch = g_http_jobs;
                g_http_jobs = [];
            }
        }
        foreach (ref jb; batch) {
            try {
                string resp = httpRequestLocal(jb.method, jb.path, jb.bodyStr);
                if (resp.length > 0 && jb.path.indexOf("/api/queue") == 0) {
                    synchronized (g_async_mutex) {
                        g_pending_raw_queue_json = resp;
                    }
                }
            } catch (Throwable) {}
        }
        iter++;
        // Poll job queue state asynchronously every ~300ms when a job_table widget is configured
        if (iter % 15 == 2 && atomicLoad(g_has_job_table_widget)) {
            try {
                string qRaw = httpRequestLocal("GET", "/api/queue");
                if (qRaw.length > 0) {
                    synchronized (g_async_mutex) {
                        g_pending_raw_queue_json = qRaw;
                    }
                }
            } catch (Throwable) {}
        }
        // Poll layout updates asynchronously every ~800ms off the 60 FPS thread
        if (iter % 40 == 0) {
            try {
                string raw = httpRequestLocal("GET", "/api/hmi");
                if (raw.length > 0) {
                    synchronized (g_async_mutex) {
                        g_pending_raw_hmi_json = raw;
                    }
                }
            } catch (Throwable) {}
        }
        Thread.sleep(dur!"msecs"(20));
    }
}

string jStr(JSONValue obj, string key, string defVal = "") {
    if (obj.type != JSONType.object || key !in obj) return defVal;
    auto v = obj[key];
    if (v.type == JSONType.string) return v.str;
    if (v.type == JSONType.integer) return to!string(v.integer);
    if (v.type == JSONType.uinteger) return to!string(v.uinteger);
    if (v.type == JSONType.float_) return format("%g", v.floating);
    if (v.type == JSONType.true_) return "true";
    if (v.type == JSONType.false_) return "false";
    return defVal;
}

double jNum(JSONValue obj, string key, double defVal = 0.0) {
    if (obj.type != JSONType.object || key !in obj) return defVal;
    auto v = obj[key];
    if (v.type == JSONType.integer) return cast(double)v.integer;
    if (v.type == JSONType.uinteger) return cast(double)v.uinteger;
    if (v.type == JSONType.float_) return v.floating;
    if (v.type == JSONType.string) {
        try { return to!double(v.str.strip()); } catch (Exception) {}
    }
    return defVal;
}

bool jBoolVal(JSONValue obj, string key, bool defVal = false) {
    if (obj.type != JSONType.object || key !in obj) return defVal;
    auto v = obj[key];
    if (v.type == JSONType.true_) return true;
    if (v.type == JSONType.false_) return false;
    if (v.type == JSONType.integer) return v.integer != 0;
    if (v.type == JSONType.string) {
        string s = v.str.strip().toLower();
        return s == "true" || s == "1" || s == "yes";
    }
    return defVal;
}

void applyRawHmiConfigJson(string raw) {
    if (raw.length == 0) return;
    try {
        auto root = parseJSON(raw);
        if (root.type != JSONType.object || "hmi" !in root) return;
        auto h = root["hmi"];
        if (h.type != JSONType.object) return;

        JSONValue sigCopy = parseJSON(h.toString());
        if (sigCopy.type == JSONType.object && "full_code" in sigCopy) {
            sigCopy.object.remove("full_code");
        }
        string sig = sigCopy.toString();
        if (sig == g_last_cfg_sig) return;
        g_last_cfg_sig = sig;

        g_window_title = jStr(h, "title", "MECH STUDIO // OPERATOR HMI");
        g_base_w = cast(int)jNum(h, "base_w", 800);
        g_base_h = cast(int)jNum(h, "base_h", 480);
        if (g_base_w < 320) g_base_w = 800;
        if (g_base_h < 240) g_base_h = 480;
        g_bg_color = jStr(h, "bg_color", "#0d1117");
        g_bg_style = jStr(h, "bg_style", "blueprint").strip().toLower();
        g_bg_image = jStr(h, "bg_image", "").strip();
        g_bg_opacity = cast(int)jNum(h, "bg_opacity", 100);
        g_grid_opacity = jNum(h, "grid_opacity", 0.45);

        string oriRaw = jStr(h, "orientation", "").strip().toUpper();
        int rotRaw = cast(int)jNum(h, "rotation", -1);
        if (oriRaw == "INVERTED" || oriRaw == "90" || oriRaw == "UPSIDE_DOWN") {
            g_orientation = "INVERTED";
            g_rotation_deg = 180;
        } else if (oriRaw == "LEFT" || oriRaw == "180" || oriRaw == "PORTRAIT") {
            g_orientation = "LEFT";
            g_rotation_deg = 0;
        } else if (oriRaw == "RIGHT" || oriRaw == "270" || oriRaw == "PORTRAIT_INVERTED") {
            g_orientation = "RIGHT";
            g_rotation_deg = 180;
        } else if (oriRaw == "NORMAL" || oriRaw == "0") {
            g_orientation = "NORMAL";
            g_rotation_deg = 0;
        } else if (rotRaw == 90 || rotRaw == 180 || rotRaw == 270 || rotRaw == 0) {
            g_orientation = (rotRaw == 90) ? "INVERTED" : ((rotRaw == 180) ? "LEFT" : ((rotRaw == 270) ? "RIGHT" : "NORMAL"));
            g_rotation_deg = (rotRaw == 90 || rotRaw == 270) ? 180 : 0;
        } else {
            g_orientation = "NORMAL";
            g_rotation_deg = 0;
        }
        bool isVert = (g_orientation == "LEFT" || g_orientation == "RIGHT");
        if (isVert && g_base_w > g_base_h) {
            int tmp = g_base_w; g_base_w = g_base_h; g_base_h = tmp;
        } else if (!isVert && g_base_w < g_base_h) {
            int tmp = g_base_w; g_base_w = g_base_h; g_base_h = tmp;
        }

        if ("tabs" in h && h["tabs"].type == JSONType.array && h["tabs"].array.length > 0) {
            string[] nextTabs;
            foreach (idx, t; h["tabs"].array) {
                if (t.type == JSONType.string) nextTabs ~= stripHmiTabPrefix(t.str, idx);
                else if (t.type == JSONType.object) nextTabs ~= stripHmiTabPrefix(jStr(t, "title", jStr(t, "name", format("SCREEN %d", idx + 1))), idx);
            }
            if (nextTabs.length > 0) g_tabs = nextTabs;
        }
        if (g_active_tab >= cast(int)g_tabs.length) g_active_tab = 0;

        if ("widgets" in h && h["widgets"].type == JSONType.array) {
            HmiWidget[] nextW;
            foreach (idx, wj; h["widgets"].array) {
                if (wj.type != JSONType.object) continue;
                HmiWidget w;
                w.id = jStr(wj, "id", format("w_%d", idx + 1));
                w.type = jStr(wj, "type", "custom_readout").strip().toLower();
                w.tab_index = cast(int)jNum(wj, "tab_index", 0);
                w.label = jStr(wj, "label", jStr(wj, "title", w.id));
                if ("watch_global" in wj) {
                    w.watch_global = jStr(wj, "watch_global", "").strip();
                } else {
                    w.watch_global = jStr(wj, "bind_global", jStr(wj, "bound_global", "")).strip();
                }
                if ("write_global" in wj) {
                    w.write_global = jStr(wj, "write_global", "").strip();
                } else {
                    w.write_global = "";
                }
                w.unit = jStr(wj, "unit", "");
                w.sub_label_mode = jStr(wj, "sub_label_mode", "PCT");
                w.sub_label_text = jStr(wj, "sub_label_text", "");
                w.x = cast(float)jNum(wj, "x", 20);
                w.y = cast(float)jNum(wj, "y", 55);
                w.w = cast(float)jNum(wj, "w", 200);
                w.h = cast(float)jNum(wj, "h", 95);
                int defTitleFs = (w.type.indexOf("tank") >= 0) ? 11 : (w.type == "gui_spinner" ? 10 : 12);
                int defValFs = (w.type.indexOf("readout") >= 0) ? cast(int)fmax(16.0, fmin(32.0, w.h * 0.36)) : (w.type == "gui_spinner" ? 16 : 13);
                w.title_font_size = cast(int)jNum(wj, "title_font_size", jNum(wj, "font_size", defTitleFs));
                w.value_font_size = cast(int)jNum(wj, "value_font_size", defValFs);
                w.sub_font_size = cast(int)jNum(wj, "sub_font_size", 10);
                w.min_val = jNum(wj, "min_val", 0);
                w.max_val = jNum(wj, "max_val", 100);
                w.warn_val = jNum(wj, "warn_val", 80);
                w.step_val = jNum(wj, "step_val", jNum(wj, "step", 1.0));
                w.precision = ("decimals" in wj)
                    ? cast(int)jNum(wj, "decimals", -1)
                    : (("precision" in wj) ? cast(int)jNum(wj, "precision", -1) : -1);
                w.pulse_ms = cast(int)jNum(wj, "pulse_ms", 0);
                w.release_value = jStr(wj, "release_value", jStr(wj, "off_value", jStr(wj, "off_val", "0")));
                w.axis_name = jStr(wj, "axis_name", "").strip().toUpper();
                w.motion_axis_idx = cast(int)jNum(wj, "motion_axis_idx", 0);
                w.require_homing = jBoolVal(wj, "require_homing", false);
                w.color = jStr(wj, "color", "#58a6ff");
                w.on_label = jStr(wj, "on_label", "ON");
                w.off_label = jStr(wj, "off_label", "OFF");
                w.on_color = jStr(wj, "on_color", w.type == "gui_latch_btn" ? "#10b981" : "#3fb950");
                w.off_color = jStr(wj, "off_color", w.type == "gui_latch_btn" ? "#1e293b" : "#48566a");
                w.on_value = jStr(wj, "on_value", jStr(wj, "on_val", "1"));
                w.off_value = jStr(wj, "off_value", jStr(wj, "off_val", "0"));
                w.set_value = jStr(wj, "set_value", jStr(wj, "cmd_val", "1"));
                w.hand_val = jStr(wj, "hand_val", "1");
                w.off_val = jStr(wj, "off_val", "0");
                w.auto_val = jStr(wj, "auto_val", "2");
                w.target_block = jStr(wj, "target_block").strip();
                w.on_target_block = jStr(wj, "on_target_block", jStr(wj, "on_block", w.target_block)).strip();
                w.off_target_block = jStr(wj, "off_target_block", jStr(wj, "off_block", w.target_block)).strip();
                w.hand_target_block = jStr(wj, "hand_target_block", w.target_block).strip();
                w.auto_target_block = jStr(wj, "auto_target_block", w.target_block).strip();
                w.inc_target_block = jStr(wj, "inc_target_block", w.target_block).strip();
                w.dec_target_block = jStr(wj, "dec_target_block", w.target_block).strip();
                w.options = parseDropdownOptions(wj);
                w.history_len = cast(int)fmax(5.0, fmin(600.0, jNum(wj, "history_len", 60)));
                w.auto_scale_y = jBoolVal(wj, "auto_scale_y", true);
                w.line_width = cast(float)fmax(1.0, fmin(8.0, jNum(wj, "line_width", 2.5)));
                w.ok_text = jStr(wj, "ok_text", "");
                w.fault_text = jStr(wj, "fault_text", "");
                w.show_controls = jBoolVal(wj, "show_controls", true);
                w.barcode_scan = jBoolVal(wj, "barcode_scan", true);
                if ("zones" in wj && wj["zones"].type == JSONType.array) {
                    foreach (zj; wj["zones"].array) {
                        if (zj.type != JSONType.object) continue;
                        HmiZone hz;
                        hz.label = jStr(zj, "label", "ZONE");
                        hz.min_val = jNum(zj, "min", w.min_val);
                        hz.max_val = jNum(zj, "max", w.max_val);
                        hz.color = jStr(zj, "color", "#3fb950");
                        w.zones ~= hz;
                    }
                }
                if ("state" in wj) {
                    w.has_state = true;
                    string stStr = jStr(wj, "state", "0").toLower();
                    w.state = (stStr == "1" || stStr == "true" || stStr == "on") ? 1 : 0;
                    if (w.id !in g_local_toggle_state) {
                        g_local_toggle_state[w.id] = (w.state != 0);
                    }
                }
                nextW ~= w;
            }
            bool hasJobTbl = false;
            foreach (ref cw; nextW) {
                if (cw.type == "job_table" || cw.type == "custom_job_table" || cw.type == "table") {
                    hasJobTbl = true;
                    break;
                }
            }
            atomicStore(g_has_job_table_widget, hasJobTbl);
            g_widgets = nextW;
        }
        writeHmiDiagState();
    } catch (Exception) {}
}

void applyRawQueueJson(string raw) {
    if (raw.length == 0) return;
    try {
        auto root = parseJSON(raw);
        if (root.type != JSONType.object) return;
        if ("ok" in root && root["ok"].type == JSONType.false_) return;
        g_queue_job_code = jStr(root, "job_code", "");
        g_queue_active_id = cast(long)jNum(root, "active_id", 0);
        int sumTotal = cast(int)jNum(root, "total_rows", 0);
        int sumDone = cast(int)jNum(root, "done_rows", 0);
        if ("summary" in root && root["summary"].type == JSONType.object) {
            auto sm = root["summary"];
            sumTotal = cast(int)jNum(sm, "total", sumTotal);
            sumDone = cast(int)jNum(sm, "done", sumDone);
        }
        HmiQueueItem[] items;
        int countedDone = 0;
        if ("items" in root && root["items"].type == JSONType.array) {
            foreach (ij; root["items"].array) {
                if (ij.type != JSONType.object) continue;
                HmiQueueItem qi;
                qi.id = cast(long)jNum(ij, "id", 0);
                qi.job_code = jStr(ij, "job_code", g_queue_job_code);
                qi.seq_order = cast(int)jNum(ij, "seq_order", cast(double)(items.length + 1));
                qi.part_name = jStr(ij, "part_name", "");
                qi.target_pos = jNum(ij, "target_pos", 0.0);
                qi.qty_req = cast(int)fmax(1.0, jNum(ij, "qty_req", 1.0));
                qi.qty_done = cast(int)fmax(0.0, jNum(ij, "qty_done", 0.0));
                qi.status = jStr(ij, "status", "PENDING").toUpper();
                qi.notes = jStr(ij, "notes", "");
                if (qi.status == "DONE") countedDone++;
                items ~= qi;
            }
        }
        g_queue_items = items;
        g_queue_total_rows = sumTotal > 0 ? sumTotal : cast(int)items.length;
        g_queue_done_rows = sumDone > 0 ? sumDone : countedDone;
    } catch (Exception) {}
}

void reloadQueueFromServerSync() {
    string raw = httpRequestLocal("GET", "/api/queue");
    if (raw.length > 0) applyRawQueueJson(raw);
}

void reloadHmiConfigFromServerSync() {
    string raw = httpRequestLocal("GET", "/api/hmi");
    if (raw.length > 0) applyRawHmiConfigJson(raw);
    if (atomicLoad(g_has_job_table_widget)) reloadQueueFromServerSync();
}

private bool hasActiveLocalOverride(string wid) {
    if (auto pu = wid in g_local_override_until_ms) {
        if (peerShadowMonoMs() < *pu) return true;
    }
    return false;
}

ubyte getWidgetQualityCode(ref HmiWidget w) {
    string gname = w.watch_global.length ? w.watch_global : w.write_global;
    if (gname.length == 0) return GVL_QUALITY_GOOD;
    string pNode, pTag;
    if (parsePeerTagBinding(gname, pNode, pTag)) {
        ensurePeerShadowClient();
        auto snap = lookupPeerShadow(pNode, pTag, g_peer_shadow_client);
        return (!snap.found || snap.stale || !snap.online) ? GVL_QUALITY_STALE : GVL_QUALITY_GOOD;
    }
    if (g_mech_shm !is null) {
        int idx = shmFindSlot(gname);
        if (idx >= 0) {
            ubyte q = g_mech_shm.globals[idx].quality;
            if (q == GVL_QUALITY_FAULT) return GVL_QUALITY_FAULT;
            if (q == GVL_QUALITY_STALE) return GVL_QUALITY_STALE;
        }
    }
    return GVL_QUALITY_GOOD;
}

bool isWidgetPeerStale(ref HmiWidget w) {
    return getWidgetQualityCode(w) != GVL_QUALITY_GOOD;
}

bool readWidgetBool(ref HmiWidget w) {
    if (hasActiveLocalOverride(w.id)) {
        if (auto p = w.id in g_local_toggle_state) return *p;
    }
    string gname = w.watch_global.length ? w.watch_global : w.write_global;
    string pNode, pTag;
    if (parsePeerTagBinding(gname, pNode, pTag)) {
        ensurePeerShadowClient();
        auto snap = lookupPeerShadow(pNode, pTag, g_peer_shadow_client);
        if (snap.found && snap.updated_mono_ms > 0) {
            if (snap.val_str == w.on_value) return true;
            return snap.b_val || snap.f_val > 0.0;
        }
    } else if (gname.length > 0 && g_mech_shm !is null) {
        int idx = shmFindSlot(gname);
        if (idx >= 0) {
            auto slot = &g_mech_shm.globals[idx];
            return shmReadSlotBool(slot) != 0 || shmReadSlotFloat(slot) > 0.0;
        }
    }
    if (auto p = w.id in g_local_toggle_state) return *p;
    if (w.has_state) return w.state != 0;
    return false;
}

double readWidgetNum(ref HmiWidget w) {
    if (hasActiveLocalOverride(w.id)) {
        if (auto p = w.id in g_local_num_state) return *p;
    }
    string gname = w.watch_global.length ? w.watch_global : w.write_global;
    string pNode, pTag;
    if (parsePeerTagBinding(gname, pNode, pTag)) {
        ensurePeerShadowClient();
        auto snap = lookupPeerShadow(pNode, pTag, g_peer_shadow_client);
        if (snap.found && snap.updated_mono_ms > 0) return snap.f_val;
    } else if (gname.length > 0 && g_mech_shm !is null) {
        int idx = shmFindSlot(gname);
        if (idx >= 0) {
            return shmReadSlotFloat(&g_mech_shm.globals[idx]);
        }
    }
    if (auto p = w.id in g_local_num_state) return *p;
    return 0.0;
}

private int inferRaylibWidgetDecimals(const ref HmiWidget w) pure nothrow @nogc {
    if (w.precision >= 0) {
        return w.precision > 6 ? 6 : w.precision;
    }
    if (w.step_val > 0.0 && w.step_val == w.step_val) {
        double a = fabs(w.step_val);
        for (int d = 0; d <= 6; ++d) {
            double scale = 1.0;
            for (int k = 0; k < d; ++k) scale *= 10.0;
            double scaled = a * scale;
            if (fabs(scaled - round(scaled)) < 1e-6) return d;
        }
        return 6;
    }
    return -1;
}

private string formatRaylibWidgetNum(double nv, const ref HmiWidget w) {
    if (!(nv == nv)) return "--";
    int expDec = inferRaylibWidgetDecimals(w);
    int maxDec = expDec >= 0 ? (expDec > 6 ? expDec : 6) : 6;
    double scale = 1.0;
    for (int k = 0; k < maxDec; ++k) scale *= 10.0;
    double q = round(nv * scale) / scale;
    if (fabs(q) < 1e-12) q = 0.0;
    string s = format("%.*f", maxDec, q);
    int minKeep = expDec > 0 ? expDec : 0;
    auto dot = s.indexOf(".");
    if (dot >= 0) {
        size_t endPos = s.length;
        while (endPos > cast(size_t)dot + 1 + cast(size_t)minKeep && s[endPos - 1] == '0') {
            endPos--;
        }
        if (endPos == cast(size_t)dot + 1) endPos = cast(size_t)dot;
        s = s[0 .. endPos];
    }
    return s == "-0" ? "0" : s;
}

string readWidgetStr(ref HmiWidget w) {
    if (hasActiveLocalOverride(w.id)) {
        if (auto ps = w.id in g_local_str_state) return *ps;
    }
    string gname = w.watch_global.length ? w.watch_global : w.write_global;
    string pNode, pTag;
    if (parsePeerTagBinding(gname, pNode, pTag)) {
        ensurePeerShadowClient();
        auto snap = lookupPeerShadow(pNode, pTag, g_peer_shadow_client);
        if (snap.found && snap.updated_mono_ms > 0) {
            return snap.val_str.length > 0 ? snap.val_str : format("%g", snap.f_val);
        }
        if (auto ps = w.id in g_local_str_state) return *ps;
        return "--";
    } else if (gname.length > 0 && g_mech_shm !is null) {
        int idx = shmFindSlot(gname);
        if (idx >= 0) {
            auto slot = &g_mech_shm.globals[idx];
            if (slot.var_type == GVL_TYPE_FLOAT || slot.var_type == GVL_TYPE_INT) {
                double nv = shmReadSlotFloat(slot);
                return formatRaylibWidgetNum(nv, w);
            }
            char[240] sbuf = 0;
            shmReadSlotStr(slot, sbuf.ptr, sbuf.length);
            return readFixedStr(sbuf);
        }
    }
    if (auto ps = w.id in g_local_str_state) return *ps;
    if (auto p = w.id in g_local_num_state) {
        double nv = *p;
        return formatRaylibWidgetNum(nv, w);
    }
    return "0";
}

Color widgetEffectiveColor(ref HmiWidget w, double val, out string activeZoneLabel) {
    activeZoneLabel = "";
    foreach (ref z; w.zones) {
        if (val >= z.min_val && val <= z.max_val) {
            activeZoneLabel = z.label;
            return hexToColor(z.color);
        }
    }
    if (w.warn_val > w.min_val && w.warn_val < w.max_val && val >= w.warn_val) {
        return Color(255, 123, 114, 255);
    }
    return hexToColor(w.color);
}

string formatTickVal(double v) {
    return (fabs(v - round(v)) < 0.05) ? format("%.0f", round(v)) : format("%.1f", v);
}

void showToast(string msg, Color col = Color(63, 185, 80, 255)) {
    g_toast_msg = msg;
    g_toast_col = col;
    g_toast_frames = 150;
}

private void dispatchWidgetActionAsync(ref HmiWidget w, string valStr, string blk, string toggleState = "", string hoaPos = "") {
    string writeG = w.write_global.length ? w.write_global : w.watch_global;
    if (writeG.length > 0 && isClientSlotReadOnlyOrForced(writeG)) {
        if (w.write_global.length == 0 && blk.length > 0) {
            // Button watching a read-only input channel while triggering a block: execute block only
            writeG = "";
        } else {
            g_local_override_until_ms.remove(w.id);
            showToast(format("BLOCKED: %s is read-only / forced", formatHmiTagLabel(writeG)), Color(255, 123, 114, 255));
            return;
        }
    }
    // Route writable tag mutations through /api/hmi/action so server-side seqlock + GVL Watchers fire reliably,
    // while keeping a short optimistic local UI window for 60 FPS responsiveness (F-13).
    if (writeG.length > 0) {
        g_local_override_until_ms[w.id] = peerShadowMonoMs() + 450;
        g_local_str_state[w.id] = valStr;
        try { g_local_num_state[w.id] = to!double(valStr); } catch (Exception) {}
    }

    g_last_clicked_widget = w.id;
    g_last_triggered_block = blk;
    writeHmiDiagState();

    JSONValue actPayload = parseJSON("{}");
    actPayload["id"] = JSONValue(w.id);
    if (writeG.length > 0) actPayload["bind_global"] = JSONValue(writeG);
    actPayload["value"] = JSONValue(valStr);
    if (toggleState.length > 0) actPayload["toggle_state"] = JSONValue(toggleState);
    if (hoaPos.length > 0) actPayload["hoa_pos"] = JSONValue(hoaPos);
    if (blk.length > 0) actPayload["target_block"] = JSONValue(blk);
    actPayload["skip_block"] = JSONValue(false);
    enqueueHmiHttpJob("POST", "/api/hmi/action", actPayload.toString());
}

void triggerToggleWidget(ref HmiWidget w) {
    string candG = w.write_global.length ? w.write_global : w.watch_global;
    if (candG.length > 0 && isClientSlotReadOnlyOrForced(candG) && (w.write_global.length > 0 || (w.on_target_block.length == 0 && w.off_target_block.length == 0))) {
        showToast(format("BLOCKED: %s is read-only / forced", formatHmiTagLabel(candG)), Color(255, 123, 114, 255));
        return;
    }
    bool nextOn = !readWidgetBool(w);
    g_local_toggle_state[w.id] = nextOn;
    w.state = nextOn ? 1 : 0;
    w.has_state = true;

    string valStr = nextOn ? w.on_value : w.off_value;
    string blk = nextOn ? w.on_target_block : w.off_target_block;
    dispatchWidgetActionAsync(w, valStr, blk, nextOn ? "ON" : "OFF");

    if (blk.length > 0) {
        showToast(format("%s -> %s()", nextOn ? "ON" : "OFF", blk),
            nextOn ? hexToColor(w.on_color, Color(63, 185, 80, 255)) : Color(88, 166, 255, 255));
    } else {
        showToast(format("%s: %s", w.label, nextOn ? "ON" : "OFF"),
            nextOn ? hexToColor(w.on_color, Color(63, 185, 80, 255)) : Color(139, 148, 158, 255));
    }
}

struct PendingPulseRelease {
    string widgetId;
    string writeGlobal;
    string releaseVal;
    ulong  dueMonoMs;
}
__gshared PendingPulseRelease[] g_pending_pulse_releases;

void tickPendingPulseReleases() {
    if (g_pending_pulse_releases.length == 0) return;
    ulong nowMs = peerShadowMonoMs();
    PendingPulseRelease[] remaining;
    foreach (ref pr; g_pending_pulse_releases) {
        if (nowMs >= pr.dueMonoMs) {
            g_local_override_until_ms[pr.widgetId] = nowMs + 350;
            g_local_str_state[pr.widgetId] = pr.releaseVal;
            try { g_local_num_state[pr.widgetId] = to!double(pr.releaseVal); } catch (Exception) {}
            JSONValue relPayload = parseJSON("{}");
            relPayload["id"] = JSONValue(pr.widgetId);
            if (pr.writeGlobal.length > 0) relPayload["bind_global"] = JSONValue(pr.writeGlobal);
            relPayload["value"] = JSONValue(pr.releaseVal);
            relPayload["skip_block"] = JSONValue(true);
            enqueueHmiHttpJob("POST", "/api/hmi/action", relPayload.toString());
        } else {
            remaining ~= pr;
        }
    }
    g_pending_pulse_releases = remaining;
}

void triggerButtonWidget(ref HmiWidget w) {
    string blk = w.target_block.length ? w.target_block : w.on_target_block;
    dispatchWidgetActionAsync(w, w.set_value, blk);
    if (w.pulse_ms > 0) {
        string writeG = w.write_global.length ? w.write_global : w.watch_global;
        if (writeG.length > 0 && !isClientSlotReadOnlyOrForced(writeG)) {
            ulong holdMs = cast(ulong)(w.pulse_ms < 150 ? 150 : w.pulse_ms);
            ulong dueMs = peerShadowMonoMs() + holdMs;
            bool updated = false;
            foreach (ref pr; g_pending_pulse_releases) {
                if (pr.widgetId == w.id) {
                    pr.writeGlobal = writeG;
                    pr.releaseVal  = w.release_value;
                    pr.dueMonoMs   = dueMs;
                    updated = true;
                    break;
                }
            }
            if (!updated) {
                g_pending_pulse_releases ~= PendingPulseRelease(w.id, writeG, w.release_value, dueMs);
            }
        }
    }
    if (blk.length > 0) {
        showToast(format("EXEC %s()", blk), hexToColor(w.color));
    } else {
        showToast(format("CMD %s", w.label), hexToColor(w.color));
    }
}

void triggerHoaWidget(ref HmiWidget w, int posIdx) {
    string[3] posNames = ["HAND", "OFF", "AUTO"];
    string[3] posVals  = [w.hand_val, w.off_val, w.auto_val];
    string[3] posBlks  = [w.hand_target_block, w.off_target_block, w.auto_target_block];
    Color[3] posCols   = [Color(210, 153, 34, 255), Color(255, 123, 114, 255), Color(63, 185, 80, 255)];

    int idx = posIdx < 0 ? 0 : (posIdx > 2 ? 2 : posIdx);
    string valStr = posVals[idx];
    string blk = posBlks[idx];
    dispatchWidgetActionAsync(w, valStr, blk, "", posNames[idx]);
    showToast(format("%s -> %s (%s)", w.label, posNames[idx], valStr), posCols[idx]);
}

void triggerDropdownSelection(ref HmiWidget w, string chosenVal) {
    dispatchWidgetActionAsync(w, chosenVal, w.target_block);
    showToast(format("%s = %s", w.label, chosenVal), hexToColor(w.color));
}

void triggerSpinnerStep(ref HmiWidget w, int dir) {
    double cur = readWidgetNum(w);
    double step = w.step_val > 0 ? w.step_val : 1.0;
    int dec = inferRaylibWidgetDecimals(w);
    if (dec < 6) dec = 6;
    double qScale = 1.0;
    for (int k = 0; k < dec; ++k) qScale *= 10.0;
    double next = fmax(w.min_val, fmin(w.max_val, round((cur + dir * step) * qScale) / qScale));
    if (fabs(next) < 1e-12) next = 0.0;
    g_local_num_state[w.id] = next;
    string valStr = formatRaylibWidgetNum(next, w);
    g_local_str_state[w.id] = valStr;
    string blk = dir > 0 ? w.inc_target_block : w.dec_target_block;
    dispatchWidgetActionAsync(w, valStr, blk);
    showToast(format("%s = %s %s", w.label, valStr, w.unit), hexToColor(w.color));
}

void drawTextClipped(string txt, int x, int y, int maxW, int fontSize, Color col) {
    if (txt.length == 0 || maxW <= 4) return;
    string s = txt;
    int fs = fontSize;
    while (fs > 9 && measureTextPx(s, fs) > maxW) {
        fs--;
    }
    while (s.length > 3 && measureTextPx(s, fs) > maxW) {
        s = s[0 .. $ - 1];
    }
    drawTextPx(s, cast(float)x, cast(float)y, fs, col);
}

void drawTextRight(string txt, int rightX, int y, int maxW, int fontSize, Color col) {
    if (txt.length == 0 || maxW <= 4) return;
    string s = txt;
    int fs = fontSize;
    while (fs > 8 && measureTextPx(s, fs) > maxW) {
        fs--;
    }
    while (s.length > 2 && measureTextPx(s, fs) > maxW) {
        s = s[0 .. $ - 1];
    }
    int tw = measureTextPx(s, fs);
    drawTextPx(s, cast(float)(rightX - tw), cast(float)y, fs, col);
}

void drawTextCentered(string txt, float cx, float cy, int maxW, int fontSize, Color col) {
    if (txt.length == 0 || maxW <= 4) return;
    string s = txt;
    int fs = fontSize;
    while (fs > 9 && measureTextPx(s, fs) > maxW) {
        fs--;
    }
    while (s.length > 2 && measureTextPx(s, fs) > maxW) {
        s = s[0 .. $ - 1];
    }
    int tw = measureTextPx(s, fs);
    drawTextPx(s, cx - tw * 0.5f, cy - fs * 0.5f, fs, col);
}

void drawStalePeerBadge(float rightX, float topY, ubyte qual = GVL_QUALITY_STALE) {
    bool isFault = (qual == GVL_QUALITY_FAULT);
    Rectangle sb = Rectangle(rightX - 42.0f, topY, 40.0f, 14.0f);
    DrawRectangleRec(sb, isFault ? Color(58, 16, 20, 245) : Color(45, 29, 12, 240));
    Color fg = isFault ? Color(255, 123, 114, 255) : Color(210, 153, 34, 255);
    DrawRectangleLinesEx(sb, 1.0f, fg);
    drawTextCentered(isFault ? "FAULT" : "STALE", sb.x + sb.width * 0.5f, sb.y + 7.0f, 36, 8, fg);
}

void syncBgTexture() {
    if (g_bg_image == g_loaded_bg_image) return;
    if (g_has_bg_tex && g_bg_tex.id != 0) {
        UnloadTexture(g_bg_tex);
        g_bg_tex = Texture2D.init;
        g_has_bg_tex = false;
    }
    g_loaded_bg_image = g_bg_image;
    if (g_bg_image.length == 0) return;

    // Security [P0-08]: External http(s):// URLs and curl are strictly forbidden so X-Mech-Token
    // can NEVER leave 127.0.0.1. Only local assets or loopback 127.0.0.1:12000 paths are loaded.
    if (g_bg_image.indexOf("://") >= 0 || g_bg_image.startsWith("//")) {
        return;
    }

    string diskPath = "";
    if (g_bg_image.indexOf("/hmi_assets/") >= 0) {
        auto idx = g_bg_image.indexOf("/hmi_assets/");
        string fname = g_bg_image[idx + "/hmi_assets/".length .. $].strip();
        if (fname.length > 0 && fname.indexOf("..") < 0 && fname.indexOf("/") < 0 && fname.indexOf("\\") < 0) {
            string varCand = "/var/lib/mech/mech-studio/web/hmi_assets/" ~ fname;
            string wsCand = resolveHmiWorkspaceRoot() ~ "/web/hmi_assets/" ~ fname;
            string optHyphenCand = "/opt/Mech-Studio/web/hmi_assets/" ~ fname;
            string optCand = "/opt/MechStudio/web/hmi_assets/" ~ fname;
            if (exists(varCand)) diskPath = varCand;
            else if (exists(wsCand)) diskPath = wsCand;
            else if (exists(optHyphenCand)) diskPath = optHyphenCand;
            else if (exists(optCand)) diskPath = optCand;
        }
    }

    if (diskPath.length == 0) {
        try {
            ubyte[] bgBytes = httpFetchBytesLocal(g_bg_image);
            if (bgBytes.length > 0) {
                string tmpBg = mechHmiBgTmpPath();
                if (writeAtomicHmiRunFile(tmpBg, bgBytes, octal!600)) {
                    diskPath = tmpBg;
                }
            }
        } catch (Exception) {}
    }

    if (diskPath.length > 0 && exists(diskPath)) {
        g_bg_tex = LoadTexture(diskPath.toStringz());
        if (g_bg_tex.id != 0) {
            SetTextureFilter(g_bg_tex, TEXTURE_FILTER_BILINEAR);
            g_has_bg_tex = true;
        }
    }
}

void main(string[] args) {
    installHmiSigbusGuard();
    g_async_mutex = new Mutex();
    attachMechShmClient();
    reloadHmiConfigFromServerSync();

    auto worker = new Thread(&hmiAsyncWorkerLoop);
    worker.isDaemon = true;
    worker.start();

    try {
        string pidPayload = format("%d\n", getpid());
        writeAtomicHmiRunFile(mechHmiPidPath(), cast(const(ubyte)[])pidPayload, octal!600);
    } catch (Exception) {}

    int winW = g_base_w > 0 ? g_base_w : 800;
    int winH = g_base_h > 0 ? g_base_h : 480;
    int lastBaseW = winW;
    int lastBaseH = winH;
    SetTraceLogLevel(LOG_WARNING);
    SetConfigFlags(FLAG_VSYNC_HINT | FLAG_WINDOW_RESIZABLE);
    InitWindow(winW, winH, g_window_title.toStringz());
    if (!IsWindowReady()) {
        writeln("[HMI] ERROR: Failed to initialize Raylib window on active display.");
        atomicStore(g_hmi_shutting_down, true);
        exit(1);
    }
    initCrispFont();
    SetTargetFPS(60);
    writeln("[HMI] Native Raylib HMI window active on physical display.");

    int frameCounter = 0;
    while (!WindowShouldClose()) {
        frameCounter++;
        if (frameCounter % 30 == 0) {
            syncMechShmClientAttachment();
        }
        if (g_flight_drawer_open && IsKeyPressed(KEY_ESCAPE)) {
            g_flight_drawer_open = false;
        }

        // Apply any staged layout / job queue JSON fetched by the background worker
        string stagedJson = "";
        string stagedQueueJson = "";
        synchronized (g_async_mutex) {
            if (g_pending_raw_hmi_json.length > 0) {
                stagedJson = g_pending_raw_hmi_json;
                g_pending_raw_hmi_json = "";
            }
            if (g_pending_raw_queue_json.length > 0) {
                stagedQueueJson = g_pending_raw_queue_json;
                g_pending_raw_queue_json = "";
            }
        }
        if (stagedJson.length > 0) {
            applyRawHmiConfigJson(stagedJson);
            if (g_base_w != lastBaseW || g_base_h != lastBaseH) {
                lastBaseW = g_base_w;
                lastBaseH = g_base_h;
                SetWindowSize(g_base_w, g_base_h);
            }
        }
        if (stagedQueueJson.length > 0) {
            applyRawQueueJson(stagedQueueJson);
        }
        if (g_toast_frames > 0) g_toast_frames--;

        // USB HID Keyboard-Wedge Barcode Scanner capture when an active-tab job_table allows barcode_scan
        bool activeTabBarcodeEnabled = false;
        foreach (ref bw; g_widgets) {
            if (bw.tab_index == g_active_tab && bw.barcode_scan &&
                (bw.type == "job_table" || bw.type == "custom_job_table" || bw.type == "table")) {
                activeTabBarcodeEnabled = true;
                break;
            }
        }
        if (activeTabBarcodeEnabled) {
            ulong nowMs = peerShadowMonoMs();
            int ch = GetCharPressed();
            while (ch > 0) {
                if (ch >= 32 && ch <= 126) {
                    if (g_barcode_buf.length > 0 && nowMs > g_barcode_last_char_ms + 2500) {
                        g_barcode_buf = "";
                    }
                    if (g_barcode_buf.length < 120) {
                        g_barcode_buf ~= cast(char)ch;
                    }
                    g_barcode_last_char_ms = nowMs;
                }
                ch = GetCharPressed();
            }
            if (IsKeyPressed(KEY_BACKSPACE) && g_barcode_buf.length > 0) {
                g_barcode_buf = g_barcode_buf[0 .. $ - 1];
                g_barcode_last_char_ms = nowMs;
            }
            if (IsKeyPressed(KEY_ESCAPE) && g_barcode_buf.length > 0) {
                g_barcode_buf = "";
            }
            if ((IsKeyPressed(KEY_ENTER) || IsKeyPressed(KEY_KP_ENTER)) && g_barcode_buf.strip().length > 0) {
                string code = g_barcode_buf.strip();
                g_barcode_buf = "";
                JSONValue scanPayload = parseJSON("{}");
                scanPayload["barcode"] = JSONValue(code);
                enqueueHmiHttpJob("POST", "/api/queue/scan", scanPayload.toString());
                showToast("BARCODE SCAN: " ~ code, Color(88, 166, 255, 255));
            }
        } else {
            while (GetCharPressed() > 0) {}
        }

        // Sample sparklines at ~4 Hz (every 15 frames @ 60 FPS)
        if (frameCounter % 15 == 1) {
            foreach (ref sw; g_widgets) {
                if (sw.type == "custom_sparkline") {
                    double sv = readWidgetNum(sw);
                    auto hist = sw.id in g_sparkline_history;
                    if (hist is null) {
                        g_sparkline_history[sw.id] = [sv];
                    } else {
                        (*hist) ~= sv;
                        if (cast(int)(*hist).length > sw.history_len) {
                            *hist = (*hist)[$ - sw.history_len .. $];
                        }
                    }
                }
            }
        }

        int curW = GetScreenWidth();
        int curH = GetScreenHeight();
        int baseW = g_base_w > 0 ? g_base_w : 800;
        int baseH = g_base_h > 0 ? g_base_h : 480;
        float uniScale = fmin(cast(float)curW / cast(float)baseW, cast(float)curH / cast(float)baseH);
        if (uniScale <= 0.05f) uniScale = 1.0f;

        Camera2D cam;
        cam.offset = Vector2(cast(float)curW * 0.5f, cast(float)curH * 0.5f);
        cam.target = Vector2(cast(float)baseW * 0.5f, cast(float)baseH * 0.5f);
        cam.rotation = cast(float)g_rotation_deg;
        cam.zoom = uniScale;

        tickPendingPulseReleases();
        Vector2 rawMouse = GetMousePosition();
        Vector2 worldMouse = GetScreenToWorld2D(rawMouse, cam);
        bool clicked = IsMouseButtonPressed(MOUSE_BUTTON_LEFT);
        bool mouseDown = IsMouseButtonDown(MOUSE_BUTTON_LEFT);
        if (!mouseDown) {
            g_active_slider_id = "";
        }
        if (!clicked && frameCounter % 5 == 0) {
            string clickPath = mechHmiClickPath();
            int cfd = open(clickPath.toStringz(), O_RDONLY | LINUX_O_CLOEXEC | MECH_O_NOFOLLOW, 0);
            if (cfd >= 0) {
                try {
                    char[4096] cbuf = 0;
                    auto cn = read(cfd, cbuf.ptr, cbuf.sizeof - 1);
                    close(cfd);
                    remove(clickPath);
                    if (cn > 0) {
                        auto cj = parseJSON(cast(string)cbuf[0 .. cast(size_t)cn]);
                        rawMouse.x = cast(float)jNum(cj, "screen_x", rawMouse.x);
                        rawMouse.y = cast(float)jNum(cj, "screen_y", rawMouse.y);
                        worldMouse = GetScreenToWorld2D(rawMouse, cam);
                        clicked = true;
                    }
                } catch (Exception) {
                    close(cfd);
                }
            }
        }
        if (clicked) {
            g_last_raw_click = rawMouse;
            g_last_world_click = worldMouse;
            writeHmiDiagState();
        }

        // Handle open dropdown popup click BEFORE underlying widgets intercept it
        if (clicked && g_open_dropdown_id.length > 0) {
            foreach (ref dw; g_widgets) {
                if (dw.tab_index == g_active_tab && dw.id == g_open_dropdown_id) {
                    float drx = dw.x;
                    float dry = dw.y < 66.0f ? 66.0f : dw.y;
                    float drw = dw.w;
                    float drh = dw.h;
                    float itemH = fmax(34.0f, (uniScale < 0.75f ? (44.0f / uniScale) : 34.0f));
                    float menuY = dry + drh + 2.0f;
                    if (menuY + itemH * dw.options.length > baseH) {
                        menuY = fmax(66.0f, dry - itemH * dw.options.length - 2.0f);
                    }
                    bool hitMenu = false;
                    foreach (oi, optStr; dw.options) {
                        Rectangle optRec = Rectangle(drx, menuY + cast(float)oi * itemH, drw, itemH);
                        if (CheckCollisionPointRec(worldMouse, optRec)) {
                            triggerDropdownSelection(dw, optStr);
                            g_open_dropdown_id = "";
                            clicked = false;
                            hitMenu = true;
                            break;
                        }
                    }
                    if (!hitMenu && !CheckCollisionPointRec(worldMouse, touchHitRect(Rectangle(drx, dry, drw, drh), uniScale))) {
                        g_open_dropdown_id = "";
                        clicked = false;
                    }
                    break;
                }
            }
        }

        BeginDrawing();
        ClearBackground(Color(6, 9, 14, 255));
        BeginMode2D(cam);

        syncBgTexture();

        Color stageBgCol = hexToColor(g_bg_color, Color(13, 17, 23, 255));
        DrawRectangle(0, 0, baseW, baseH, stageBgCol);
        if (g_has_bg_tex && g_bg_tex.id != 0 && g_bg_style != "solid") {
            ubyte bgAlpha = cast(ubyte)fmax(0.0, fmin(255.0, g_bg_opacity * 255.0 / 100.0));
            DrawTexturePro(
                g_bg_tex,
                Rectangle(0, 0, cast(float)g_bg_tex.width, cast(float)g_bg_tex.height),
                Rectangle(0, 0, cast(float)baseW, cast(float)baseH),
                Vector2(0, 0),
                0.0f,
                Color(255, 255, 255, bgAlpha)
            );
        }
        if (g_bg_style == "blueprint" || g_bg_style == "grid" || g_bg_style == "image_grid") {
            ubyte majA = cast(ubyte)fmax(10.0, fmin(160.0, g_grid_opacity * 120.0));
            ubyte minA = cast(ubyte)fmax(5.0, fmin(90.0, g_grid_opacity * 50.0));
            for (int gx = 0; gx <= baseW; gx += 20) {
                bool major = (gx % 100 == 0);
                DrawRectangle(gx, 64, 1, baseH - 64, Color(88, 166, 255, major ? majA : minA));
            }
            for (int gy = 64; gy <= baseH; gy += 20) {
                bool major = ((gy - 64) % 100 == 0);
                DrawRectangle(0, gy, baseW, 1, Color(88, 166, 255, major ? majA : minA));
            }
        }
        DrawRectangleLinesEx(Rectangle(0, 0, cast(float)baseW, cast(float)baseH), 2.0f, Color(48, 54, 61, 255));

        // Top Header: Tab Bar (0..38) + Persistent Zero-Mystery Spotlight Bar (38..64)
        DrawRectangle(0, 0, baseW, 64, Color(18, 23, 30, 255));
        DrawRectangle(0, 62, baseW, 2, Color(48, 54, 61, 255));

        int nTabs = cast(int)(g_tabs.length > 0 ? g_tabs.length : 1);
        int tabPad = 6;
        int tabGap = 6;
        int availTabW = baseW - tabPad * 2 - tabGap * (nTabs - 1);
        if (availTabW < nTabs * 60) availTabW = nTabs * 60;
        int tabBtnBaseW = availTabW / nTabs;
        int tx = tabPad;
        foreach (idx, tName; g_tabs) {
            string cleanTitle = stripHmiTabPrefix(tName, idx);
            int tabBtnW = (cast(int)idx == nTabs - 1) ? (baseW - tabPad - tx) : tabBtnBaseW;
            if (tabBtnW < 60) tabBtnW = 60;
            Rectangle tabRec = Rectangle(cast(float)tx, 4.0f, cast(float)tabBtnW, 31.0f);
            bool isAct = (cast(int)idx == g_active_tab);
            if (clicked && !g_flight_drawer_open && CheckCollisionPointRec(worldMouse, touchHitRect(tabRec, uniScale))) {
                g_active_tab = cast(int)idx;
                g_open_dropdown_id = "";
                clicked = false;
                writeHmiDiagState();
            }
            if (isAct) {
                DrawRectangleRec(Rectangle(tabRec.x - 1, tabRec.y - 1, tabRec.width + 2, tabRec.height + 2), Color(88, 166, 255, 45));
            }
            DrawRectangleRec(tabRec, isAct ? Color(36, 44, 56, 255) : Color(13, 17, 23, 255));
            DrawRectangleLinesEx(tabRec, isAct ? 2.0f : 1.2f, isAct ? Color(88, 166, 255, 255) : Color(48, 54, 61, 255));
            drawTextCentered(cleanTitle, tx + tabBtnW * 0.5f, 19.5f, tabBtnW - 10, 14, isAct ? Color(255, 255, 255, 255) : Color(139, 148, 158, 255));
            tx += tabBtnW + tabGap;
        }

        // Persistent 60 FPS Direct-SHM Spotlight Strip (y = 38..63)
        bool shmSimActive = false;
        uint shmFlightHead = 0;
        uint topSpotMode = FSM_MODE_IDLE;
        string topSpotText = "SPOTLIGHT NOMINAL — Ready";
        if (g_mech_shm !is null) {
            shmSimActive  = atomicLoad!(MemoryOrder.acq)(g_mech_shm.header.sim_mode) != 0U;
            shmFlightHead = atomicLoad!(MemoryOrder.acq)(g_mech_shm.flight_ring.head_seq);
            int bestRank = -1;
            for (size_t s = 0; s < MECH_MAX_FSM_MACHINES; ++s) {
                FsmSpotlightSnapshot sp;
                if (!shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[s], sp) || sp.active == 0U) continue;
                int rank = (sp.mode == FSM_MODE_INHIBITED) ? 4
                         : ((sp.mode == FSM_MODE_FAULT) ? 3
                         : ((sp.mode == FSM_MODE_WAITING) ? 2
                         : ((sp.mode == FSM_MODE_RUNNING) ? 1 : 0)));
                if (rank > bestRank) {
                    string bt = readFixedStr(sp.banner_text);
                    if (bt.length > 0) {
                        bestRank = rank;
                        topSpotMode = sp.mode;
                        topSpotText = bt;
                    }
                }
            }
        }

        Color spotBarBg = (topSpotMode == FSM_MODE_FAULT || topSpotMode == FSM_MODE_INHIBITED)
            ? Color(68, 14, 18, 255)
            : (topSpotMode == FSM_MODE_WAITING
                ? Color(58, 38, 8, 255)
                : (shmSimActive ? Color(48, 34, 8, 255) : Color(10, 15, 22, 255)));
        Color spotAccent = (topSpotMode == FSM_MODE_FAULT || topSpotMode == FSM_MODE_INHIBITED)
            ? Color(255, 123, 114, 255)
            : (topSpotMode == FSM_MODE_WAITING
                ? Color(245, 158, 11, 255)
                : (topSpotMode == FSM_MODE_RUNNING ? Color(63, 185, 80, 255) : Color(121, 192, 255, 255)));

        DrawRectangle(0, 38, baseW, 25, spotBarBg);
        DrawRectangle(0, 38, baseW, 1, Color(48, 54, 61, 255));

        // Mode Pill: LIVE HW vs SIM DRY-RUN
        float modePillW = shmSimActive ? 108.0f : 78.0f;
        Rectangle modePillRec = Rectangle(6.0f, 41.0f, modePillW, 19.0f);
        Color modeCol = shmSimActive ? Color(245, 158, 11, 255) : Color(63, 185, 80, 255);
        DrawRectangleRec(modePillRec, shmSimActive ? Color(245, 158, 11, 235) : Color(20, 68, 36, 255));
        DrawRectangleLinesEx(modePillRec, 1.2f, modeCol);
        drawTextCentered(
            shmSimActive ? "SIM DRY-RUN" : "LIVE HW",
            modePillRec.x + modePillRec.width * 0.5f,
            50.5f,
            cast(int)modePillW - 6,
            10,
            shmSimActive ? Color(10, 12, 16, 255) : Color(126, 231, 135, 255)
        );

        // One-Tap Flight Log Drawer Button on Right
        float flBtnW = 114.0f;
        Rectangle flBtnRec = Rectangle(cast(float)baseW - flBtnW - 6.0f, 41.0f, flBtnW, 19.0f);
        DrawRectangleRec(flBtnRec, g_flight_drawer_open ? Color(36, 62, 96, 255) : Color(18, 26, 38, 255));
        DrawRectangleLinesEx(flBtnRec, 1.2f, Color(88, 166, 255, 255));
        uint flDispCnt = shmFlightHead > 32U ? 32U : shmFlightHead;
        drawTextCentered(
            format("FLIGHT LOG (%u)", flDispCnt),
            flBtnRec.x + flBtnRec.width * 0.5f,
            50.5f,
            cast(int)flBtnW - 6,
            10,
            Color(121, 192, 255, 255)
        );
        if (clicked && CheckCollisionPointRec(worldMouse, touchHitRect(flBtnRec, uniScale))) {
            g_flight_drawer_open = !g_flight_drawer_open;
            clicked = false;
        }

        // Center Plain-English Spotlight Text
        int spotLeft = cast(int)(modePillRec.x + modePillRec.width + 10.0f);
        int spotMaxW = cast(int)(flBtnRec.x - cast(float)spotLeft - 8.0f);
        if (spotMaxW > 40) {
            DrawCircle(spotLeft + 4, 50, 3.5f, spotAccent);
            drawTextClipped(topSpotText, spotLeft + 13, 44, spotMaxW - 14, 12, spotAccent);
        }

        // When Flight Log Overlay Drawer is open, block click-through to underlying canvas widgets
        bool savedClickedForDrawer = false;
        if (g_flight_drawer_open && clicked) {
            savedClickedForDrawer = true;
            clicked = false;
        }

        // Render Active Tab Widgets
        foreach (ref w; g_widgets) {
            if (w.tab_index != g_active_tab) continue;

            float rx = w.x;
            float ry = w.y < 66.0f ? 66.0f : w.y;
            float rw = w.w;
            float rh = w.h;
            Rectangle wRec = Rectangle(rx, ry, rw, rh);
            Rectangle hitRec = touchHitRect(wRec, uniScale);
            Color baseCol = hexToColor(w.color);
            double val = readWidgetNum(w);
            double pct = fmax(0.0, fmin(1.0, (val - w.min_val) / fmax(1e-6, w.max_val - w.min_val)));
            string azLabel;
            Color effCol = widgetEffectiveColor(w, val, azLabel);
            string valStr = readWidgetStr(w);
            string valWithUnit = (w.unit.length > 0 && valStr != "--") ? (valStr ~ " " ~ w.unit) : valStr;
            ubyte wQual = getWidgetQualityCode(w);
            bool peerStale = (wQual != GVL_QUALITY_GOOD);

            if (w.type == "gui_group_box" || w.type == "gui_panel") {
                DrawRectangleRec(wRec, Color(22, 27, 34, 55));
                DrawRectangleLinesEx(wRec, 1.5f, baseCol);
                int badgeW = measureTextPx(w.label, w.title_font_size) + 22;
                Rectangle bRec = Rectangle(rx + 10, ry - 9, cast(float)badgeW, 18);
                DrawRectangleRec(bRec, Color(13, 17, 23, 255));
                DrawRectangleLinesEx(bRec, 1.0f, baseCol);
                drawTextCentered(w.label, bRec.x + bRec.width * 0.5f, bRec.y + 9.0f, badgeW - 6, w.title_font_size, baseCol);
            } else if (w.type == "gui_label") {
                DrawRectangle(cast(int)rx, cast(int)ry + 4, 4, cast(int)rh - 8, baseCol);
                DrawRectangle(cast(int)rx, cast(int)(ry + rh - 2), cast(int)rw, 2, baseCol);
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)(ry + (rh - w.title_font_size) * 0.5f), cast(int)rw - 14, w.title_font_size, baseCol);
            } else if (w.type == "gui_check_box" || w.type == "gui_checkbox") {
                bool isOn = readWidgetBool(w);
                Color onCol = hexToColor(w.on_color, Color(63, 185, 80, 255));

                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    triggerToggleWidget(w);
                    isOn = readWidgetBool(w);
                    clicked = false;
                }

                DrawRectangleRec(wRec, Color(22, 27, 34, 255));
                DrawRectangleLinesEx(wRec, isOn ? 2.0f : 1.5f, isOn ? onCol : Color(48, 54, 61, 255));

                float boxSz = fmax(20.0f, fmin(30.0f, rh * 0.56f));
                float bx = rx + 12.0f;
                float by = ry + (rh - boxSz) * 0.5f;
                Rectangle cbRec = Rectangle(bx, by, boxSz, boxSz);
                DrawRectangleRec(cbRec, isOn ? withAlpha(onCol, 45) : Color(7, 9, 13, 255));
                DrawRectangleLinesEx(cbRec, 2.0f, isOn ? onCol : Color(72, 86, 106, 255));
                if (isOn) {
                    Vector2 p1 = Vector2(bx + boxSz * 0.20f, by + boxSz * 0.52f);
                    Vector2 p2 = Vector2(bx + boxSz * 0.42f, by + boxSz * 0.76f);
                    Vector2 p3 = Vector2(bx + boxSz * 0.82f, by + boxSz * 0.24f);
                    DrawLineEx(p1, p2, 2.8f, onCol);
                    DrawLineEx(p2, p3, 2.8f, onCol);
                }

                int txLeft = cast(int)(bx + boxSz + 10.0f);
                int txMax = cast(int)(rx + rw - txLeft - 10.0f);
                drawTextClipped(w.label, txLeft, cast(int)(ry + rh * 0.20f), txMax, w.title_font_size, Color(230, 237, 243, 255));
                string bindG = w.watch_global.length ? w.watch_global : w.write_global;
                string subTxt = bindG.length ? formatHmiTagLabel(bindG) : (isOn ? "ENABLED" : "DISABLED");
                drawTextClipped(subTxt, txLeft, cast(int)(ry + rh * 0.58f), txMax, w.sub_font_size, Color(121, 192, 255, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 4.0f, ry + 4.0f, wQual);
            } else if (w.type == "gui_toggle" || w.type == "gui_toggle_slider" || w.type == "toggle_switch") {
                bool isOn = readWidgetBool(w);
                Color onCol = hexToColor(w.on_color, Color(63, 185, 80, 255));
                Color offCol = hexToColor(w.off_color, Color(72, 86, 106, 255));
                Color activeCol = isOn ? onCol : offCol;

                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    triggerToggleWidget(w);
                    isOn = readWidgetBool(w);
                    activeCol = isOn ? onCol : offCol;
                    clicked = false;
                }

                DrawRectangleRec(wRec, Color(22, 27, 34, 255));
                DrawRectangleLinesEx(wRec, isOn ? 2.0f : 1.5f, isOn ? onCol : Color(48, 54, 61, 255));

                float swW = fmax(54.0f, fmin(84.0f, rw * 0.35f));
                float swH = fmax(26.0f, fmin(40.0f, rh * 0.56f));
                float swX = rx + rw - swW - 10.0f;
                float swY = ry + (rh - swH) * 0.5f;

                int textMaxW = cast(int)(swX - rx - 16.0f);
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)(ry + rh * 0.22f), textMaxW, w.title_font_size, Color(230, 237, 243, 255));

                string bindG = w.watch_global.length ? w.watch_global : w.write_global;
                string subTxt = bindG.length ? formatHmiTagLabel(bindG)
                    : ((w.on_target_block.length || w.off_target_block.length)
                        ? format("ON:%s OFF:%s", w.on_target_block, w.off_target_block)
                        : "LATCH SWITCH");
                drawTextClipped(subTxt, cast(int)rx + 10, cast(int)(ry + rh * 0.58f), textMaxW, w.sub_font_size, Color(121, 192, 255, 255));

                Rectangle trackRec = Rectangle(swX, swY, swW, swH);
                DrawRectangleRec(trackRec, Color(7, 9, 13, 255));
                DrawRectangleLinesEx(trackRec, 1.5f, isOn ? onCol : Color(59, 75, 102, 255));

                float knobR = fmax(9.0f, (swH - 6.0f) * 0.5f);
                float knobCX = isOn ? (swX + swW - knobR - 4.0f) : (swX + knobR + 4.0f);
                float knobCY = swY + swH * 0.5f;
                DrawCircle(cast(int)knobCX, cast(int)knobCY, knobR, activeCol);
                DrawCircleLines(cast(int)knobCX, cast(int)knobCY, knobR, Color(255, 255, 255, 140));
                DrawCircle(cast(int)knobCX, cast(int)knobCY, 3.0f, Color(255, 255, 255, 255));

                string stTxt = isOn ? (w.on_label.length ? w.on_label : "ON") : (w.off_label.length ? w.off_label : "OFF");
                float stCX = isOn ? (swX + (swW - knobR * 2.0f) * 0.45f) : (swX + knobR * 2.0f + (swW - knobR * 2.0f) * 0.55f);
                drawTextCentered(stTxt, stCX, knobCY, 28, 10, isOn ? Color(63, 185, 80, 255) : Color(139, 148, 158, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 4.0f, ry + 4.0f, wQual);
            } else if (w.type == "custom_hoa_switch") {
                DrawRectangleRec(wRec, Color(22, 27, 34, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)ry + 5, cast(int)rw - 60, w.title_font_size, Color(139, 148, 158, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 4.0f, ry + 4.0f, wQual);

                string[3] mLabels = ["HAND", "OFF", "AUTO"];
                string[3] mVals   = [w.hand_val, w.off_val, w.auto_val];
                Color[3]  mCols   = [Color(210, 153, 34, 255), Color(255, 123, 114, 255), Color(63, 185, 80, 255)];
                float pad = 6.0f;
                float by = ry + 24.0f;
                float bh2 = fmax(24.0f, rh - 30.0f);
                float bw2 = (rw - pad * 4.0f) / 3.0f;

                string curRaw = valStr.strip();
                for (int mi = 0; mi < 3; mi++) {
                    float bx = rx + pad + cast(float)mi * (bw2 + pad);
                    Rectangle segRec = Rectangle(bx, by, bw2, bh2);
                    Rectangle segHit = segRec;
                    if (uniScale < 0.75f) {
                        float minH = 44.0f / uniScale;
                        if (segHit.height < minH) {
                            float cy = segRec.y + segRec.height * 0.5f;
                            segHit.y = cy - minH * 0.5f;
                            segHit.height = minH;
                        }
                    }
                    if (clicked && CheckCollisionPointRec(worldMouse, segHit)) {
                        triggerHoaWidget(w, mi);
                        curRaw = mVals[mi];
                        clicked = false;
                    }
                    bool sel = (curRaw == mVals[mi].strip()) ||
                               (curRaw.toUpper() == mLabels[mi]);
                    DrawRectangleRec(segRec, sel ? mCols[mi] : Color(13, 17, 23, 255));
                    DrawRectangleLinesEx(segRec, sel ? 2.0f : 1.5f, mCols[mi]);
                    drawTextCentered(mLabels[mi], bx + bw2 * 0.5f, by + bh2 * 0.5f, cast(int)bw2 - 6, w.value_font_size, sel ? Color(7, 9, 13, 255) : mCols[mi]);
                }
            } else if (w.type == "gui_dropdown_box" || w.type == "gui_dropdownbox" || w.type == "gui_combo_box") {
                bool isOpen = (g_open_dropdown_id == w.id);
                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    g_open_dropdown_id = isOpen ? "" : w.id;
                    clicked = false;
                    isOpen = (g_open_dropdown_id == w.id);
                }
                DrawRectangleRec(wRec, Color(17, 21, 28, 255));
                DrawRectangleLinesEx(wRec, isOpen ? 2.0f : 1.5f, isOpen ? Color(88, 166, 255, 255) : baseCol);
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)(ry + rh * 0.14f), cast(int)rw - 38, w.sub_font_size, Color(139, 148, 158, 255));
                string curDisp = (valStr.length > 0 && valStr != "--" && valStr != "0") ? valStr : (w.options.length > 0 ? w.options[0] : "SELECT");
                if (valStr == "0" && w.options.length > 0) {
                    foreach (o; w.options) { if (o == "0") { curDisp = "0"; break; } }
                }
                drawTextClipped(curDisp, cast(int)rx + 10, cast(int)(ry + rh * 0.50f), cast(int)rw - 38, w.value_font_size, Color(230, 237, 243, 255));
                drawTextCentered(isOpen ? "^" : "v", rx + rw - 16.0f, ry + rh * 0.52f, 20, w.value_font_size, baseCol);
                if (peerStale) drawStalePeerBadge(rx + rw - 28.0f, ry + 4.0f, wQual);
            } else if (w.type == "gui_latch_btn") {
                bool isOn = readWidgetBool(w);
                Color onCol = hexToColor(w.on_color, Color(16, 185, 129, 255));
                Color offCol = hexToColor(w.off_color, Color(30, 41, 59, 255));

                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    triggerToggleWidget(w);
                    isOn = readWidgetBool(w);
                    clicked = false;
                }

                DrawRectangleRec(wRec, Color(13, 17, 23, 255));
                DrawRectangleLinesEx(wRec, isOn ? 2.0f : 1.5f, isOn ? onCol : Color(48, 54, 61, 255));

                float hdrH = fmax(18.0f, fmin(24.0f, rh * 0.24f));
                Rectangle hdrRec = Rectangle(rx + 5.0f, ry + 5.0f, rw - 10.0f, hdrH);
                DrawRectangleRec(hdrRec, Color(8, 11, 16, 255));
                DrawRectangleLinesEx(hdrRec, 1.0f, Color(33, 38, 45, 255));
                drawTextClipped(w.label, cast(int)hdrRec.x + 6, cast(int)(hdrRec.y + (hdrH - w.title_font_size) * 0.5f), cast(int)(hdrRec.width * 0.56f), w.title_font_size, Color(230, 237, 243, 255));
                string bindG = w.watch_global.length ? w.watch_global : w.write_global;
                string subTxt = bindG.length ? formatHmiTagLabel(bindG)
                    : ((w.on_target_block.length || w.off_target_block.length)
                        ? format("ON:%s OFF:%s", w.on_target_block, w.off_target_block)
                        : "MAINTAINED");
                drawTextRight(subTxt, cast(int)(hdrRec.x + hdrRec.width - 6), cast(int)(hdrRec.y + (hdrH - 9) * 0.5f), cast(int)(hdrRec.width * 0.40f), 9, Color(121, 192, 255, 255));

                Rectangle faceRec = Rectangle(rx + 5.0f, ry + hdrH + 9.0f, rw - 10.0f, fmax(24.0f, rh - hdrH - 14.0f));
                DrawRectangleRec(faceRec, isOn ? onCol : offCol);
                DrawRectangleLinesEx(faceRec, 2.0f, isOn ? Color(255, 255, 255, 160) : Color(72, 86, 106, 255));
                DrawRectangle(cast(int)faceRec.x + 2, cast(int)faceRec.y + 2, cast(int)faceRec.width - 4, 3, Color(255, 255, 255, isOn ? 80 : 25));

                string faceLbl = isOn ? (w.on_label.length ? w.on_label : "ON") : (w.off_label.length ? w.off_label : "OFF");
                int btnFs = w.value_font_size > 14 ? w.value_font_size : 16;
                drawTextCentered(faceLbl, faceRec.x + faceRec.width * 0.5f, faceRec.y + faceRec.height * 0.5f, cast(int)faceRec.width - 14, btnFs, isOn ? Color(4, 19, 13, 255) : Color(230, 237, 243, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 8.0f, ry + hdrH + 11.0f, wQual);
            } else if (w.type == "custom_commit_btn") {
                ulong nowMs = peerShadowMonoMs();
                bool isArmed = false;
                if (auto pa = w.id in g_armed_until_ms) {
                    isArmed = (*pa > nowMs);
                }
                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    if (isArmed) {
                        g_armed_until_ms[w.id] = 0;
                        triggerButtonWidget(w);
                        isArmed = false;
                    } else {
                        g_armed_until_ms[w.id] = nowMs + 3000;
                        isArmed = true;
                        showToast(format("ARMED: %s (tap again within 3s)", w.label), Color(210, 153, 34, 255));
                    }
                    clicked = false;
                }
                DrawRectangleRec(wRec, isArmed ? Color(210, 153, 34, 255) : Color(28, 21, 12, 255));
                DrawRectangleLinesEx(wRec, 2.0f, isArmed ? Color(255, 123, 114, 255) : Color(210, 153, 34, 255));
                DrawRectangle(cast(int)rx, cast(int)ry, cast(int)rw, 4, Color(210, 153, 34, 255));
                string bt = isArmed ? "ARMED - TAP TO FIRE" : ("! " ~ w.label);
                drawTextCentered(bt, rx + rw * 0.5f, ry + rh * 0.44f, cast(int)rw - 16, w.title_font_size, isArmed ? Color(7, 9, 13, 255) : Color(230, 237, 243, 255));
                drawTextCentered(isArmed ? "CONFIRM" : "2-STEP ARM & CONFIRM", rx + rw * 0.5f, ry + rh * 0.76f, cast(int)rw - 16, w.sub_font_size, isArmed ? Color(7, 9, 13, 255) : Color(139, 148, 158, 255));
            } else if (w.type == "gui_button" || w.type == "button_cmd") {
                if (clicked && CheckCollisionPointRec(worldMouse, hitRec)) {
                    triggerButtonWidget(w);
                    clicked = false;
                }
                DrawRectangleRec(wRec, Color(26, 33, 43, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(59, 75, 102, 255));
                DrawRectangle(cast(int)(rx + rw * 0.25f), cast(int)ry + 3, cast(int)(rw * 0.5f), 3, baseCol);
                Rectangle innerRec = Rectangle(rx + 4, ry + 8, rw - 8, rh - 12);
                DrawRectangleRec(innerRec, Color(36, 45, 58, 255));
                DrawRectangleLinesEx(innerRec, 1.0f, Color(72, 86, 106, 255));
                drawTextCentered(w.label, rx + rw * 0.5f, ry + rh * 0.42f, cast(int)rw - 16, w.title_font_size, Color(230, 237, 243, 255));
                string sub = w.target_block.length ? ("-> " ~ w.target_block) : (w.watch_global.length ? formatHmiTagLabel(w.watch_global) : "PUSHBUTTON");
                drawTextCentered(sub, rx + rw * 0.5f, ry + rh * 0.74f, cast(int)rw - 16, w.sub_font_size, Color(121, 192, 255, 255));
            } else if (w.type == "gui_spinner" || w.type == "setpoint_nudge") {
                DrawRectangleRec(wRec, Color(17, 21, 28, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(59, 75, 102, 255));

                float hdrH = 18.0f;
                DrawRectangle(cast(int)rx + 1, cast(int)ry + 1, cast(int)rw - 2, cast(int)hdrH, Color(13, 17, 23, 255));
                DrawRectangle(cast(int)rx + 1, cast(int)(ry + hdrH), cast(int)rw - 2, 1, Color(33, 38, 45, 255));
                drawTextClipped(w.label, cast(int)rx + 8, cast(int)ry + 4, cast(int)(rw * 0.58f), w.title_font_size, Color(139, 148, 158, 255));
                string spTag = w.write_global.length ? formatHmiTagLabel(w.write_global) : (w.watch_global.length ? formatHmiTagLabel(w.watch_global) : "SETPOINT");
                drawTextRight(spTag, cast(int)(rx + rw - 8), cast(int)ry + 4, cast(int)(rw * 0.40f), 9, Color(121, 192, 255, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 46.0f, ry + 2.0f, wQual);

                float btnW = fmax(38.0f, fmin(48.0f, rw * 0.21f));
                float bodyY = ry + hdrH + 4.0f;
                float bodyH = fmax(20.0f, rh - hdrH - 10.0f);
                Rectangle decRec = Rectangle(rx + 4.0f, bodyY, btnW, bodyH);
                Rectangle incRec = Rectangle(rx + rw - btnW - 4.0f, bodyY, btnW, bodyH);
                Rectangle wellRec = Rectangle(rx + btnW + 8.0f, bodyY, rw - btnW * 2.0f - 16.0f, bodyH);

                if (clicked && CheckCollisionPointRec(worldMouse, touchHitRect(decRec, uniScale))) {
                    triggerSpinnerStep(w, -1);
                    val = readWidgetNum(w);
                    valStr = readWidgetStr(w);
                    valWithUnit = (w.unit.length > 0 && valStr != "--") ? (valStr ~ " " ~ w.unit) : valStr;
                    pct = fmax(0.0, fmin(1.0, (val - w.min_val) / fmax(1e-6, w.max_val - w.min_val)));
                    clicked = false;
                } else if (clicked && CheckCollisionPointRec(worldMouse, touchHitRect(incRec, uniScale))) {
                    triggerSpinnerStep(w, 1);
                    val = readWidgetNum(w);
                    valStr = readWidgetStr(w);
                    valWithUnit = (w.unit.length > 0 && valStr != "--") ? (valStr ~ " " ~ w.unit) : valStr;
                    pct = fmax(0.0, fmin(1.0, (val - w.min_val) / fmax(1e-6, w.max_val - w.min_val)));
                    clicked = false;
                }

                DrawRectangleRec(decRec, Color(36, 45, 58, 255));
                DrawRectangleLinesEx(decRec, 1.0f, Color(72, 86, 106, 255));
                drawTextCentered("-", decRec.x + decRec.width * 0.5f, bodyY + bodyH * 0.5f, cast(int)btnW - 4, 18, Color(121, 192, 255, 255));

                DrawRectangleRec(wellRec, Color(7, 9, 13, 255));
                DrawRectangleLinesEx(wellRec, 1.0f, Color(33, 38, 45, 255));
                drawTextCentered(valWithUnit, wellRec.x + wellRec.width * 0.5f, bodyY + bodyH * 0.5f, cast(int)wellRec.width - 8, w.value_font_size, baseCol);

                DrawRectangleRec(incRec, Color(36, 45, 58, 255));
                DrawRectangleLinesEx(incRec, 1.0f, Color(72, 86, 106, 255));
                drawTextCentered("+", incRec.x + incRec.width * 0.5f, bodyY + bodyH * 0.5f, cast(int)btnW - 4, 18, Color(121, 192, 255, 255));

                DrawRectangle(cast(int)rx + 1, cast(int)(ry + rh - 4), cast(int)rw - 2, 3, Color(7, 9, 13, 255));
                DrawRectangle(cast(int)rx + 1, cast(int)(ry + rh - 4), cast(int)((rw - 2) * pct), 3, baseCol);
            } else if (w.type == "gui_slider_bar" || w.type == "gui_slider" || w.type == "slider_sp") {
                if ((clicked && CheckCollisionPointRec(worldMouse, hitRec)) || (mouseDown && g_active_slider_id == w.id)) {
                    g_active_slider_id = w.id;
                    double npct = fmax(0.0, fmin(1.0, (worldMouse.x - (rx + 14.0f)) / fmax(1.0f, rw - 28.0f)));
                    double rawVal = w.min_val + npct * (w.max_val - w.min_val);
                    double step = (isFinite(w.step_val) && w.step_val > 0.0) ? w.step_val : 0.1;
                    double nv = w.min_val + round((rawVal - w.min_val) / step) * step;
                    nv = fmax(w.min_val, fmin(w.max_val, nv));
                    int dec = inferRaylibWidgetDecimals(w);
                    if (dec < 6) dec = 6;
                    double qScale = 1.0;
                    for (int k = 0; k < dec; ++k) qScale *= 10.0;
                    nv = round(nv * qScale) / qScale;
                    if (fabs(nv) < 1e-12) nv = 0.0;
                    g_local_num_state[w.id] = nv;
                    string sVal = formatRaylibWidgetNum(nv, w);
                    if (clicked || frameCounter % 6 == 0) {
                        dispatchWidgetActionAsync(w, sVal, w.target_block);
                    }
                    val = nv;
                    pct = (w.max_val > w.min_val) ? fmax(0.0, fmin(1.0, (nv - w.min_val) / (w.max_val - w.min_val))) : npct;
                    valStr = sVal;
                    valWithUnit = (w.unit.length > 0) ? (valStr ~ " " ~ w.unit) : valStr;
                    clicked = false;
                }
                DrawRectangleRec(wRec, Color(22, 27, 34, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                drawTextClipped(w.label, cast(int)rx + 12, cast(int)ry + 6, cast(int)(rw * 0.58f), w.title_font_size, Color(230, 237, 243, 255));
                drawTextRight(valWithUnit, cast(int)(rx + rw - 12), cast(int)ry + 6, cast(int)(rw * 0.38f), w.value_font_size, effCol);

                float th = fmax(8.0f, rh * 0.18f);
                float ty = ry + rh * 0.62f;
                Rectangle barBg = Rectangle(rx + 14.0f, ty, rw - 28.0f, th);
                Rectangle barFg = Rectangle(barBg.x, barBg.y, cast(float)(barBg.width * pct), barBg.height);
                DrawRectangleRec(barBg, Color(7, 9, 13, 255));
                DrawRectangleRec(barFg, effCol);
                DrawRectangleLinesEx(barBg, 1.0f, Color(48, 54, 61, 255));
                int knobX = cast(int)(barBg.x + barBg.width * pct);
                int knobY = cast(int)(ty + th * 0.5f);
                float knobR = fmax(8.0f, th * 0.90f);
                DrawCircle(knobX, knobY, knobR, Color(230, 237, 243, 255));
                DrawCircleLines(knobX, knobY, knobR, baseCol);
            } else if (w.type == "custom_alarm_banner") {
                string axSpot = w.axis_name;
                if (axSpot.length == 0 && w.watch_global.toUpper().startsWith("AXIS.")) {
                    string rest = w.watch_global[5 .. $];
                    auto dPos = rest.indexOf(".");
                    if (dPos > 0) axSpot = rest[0 .. dPos].toUpper();
                }
                if (axSpot.length > 0 && g_mech_shm !is null) {
                    auto shmBool = (string tag, bool defVal = false) {
                        int si = shmFindSlot(tag);
                        return si >= 0 ? (shmReadSlotBool(&g_mech_shm.globals[si]) != 0) : defVal;
                    };
                    auto shmNum = (string tag, double defVal = 0.0) {
                        int si = shmFindSlot(tag);
                        return si >= 0 ? shmReadSlotFloat(&g_mech_shm.globals[si]) : defVal;
                    };
                    string pfx = "AXIS." ~ axSpot ~ ".";
                    bool busUp = (w.motion_axis_idx < 0) ? false : shmBool("MOTION.ECAT.BusUp", true);
                    bool isEn = shmBool(pfx ~ "IsEnabled");
                    bool isFlt = shmBool(pfx ~ "IsFaulted");
                    long fltCode = cast(long)round(shmNum(pfx ~ "FaultCode", 0.0));
                    long swVal = w.motion_axis_idx >= 0 ? cast(long)round(shmNum(format("MOTION.AXIS%d.Statusword", w.motion_axis_idx), 0.0)) : 0;
                    bool isHomed = shmBool(pfx ~ "IsHomed");
                    double actPos = shmNum(pfx ~ "ActualPos", 0.0);
                    bool atTgt = shmBool(pfx ~ "AtTarget");
                    bool isBusy = shmBool(pfx ~ "IsBusy");
                    bool limNeg = shmBool(pfx ~ "LimNeg");
                    bool limPos = shmBool(pfx ~ "LimPos");
                    bool estop = shmBool(pfx ~ "EStop");
                    uint uCode = cast(uint)(fltCode & 0xFFFF);

                    string tone = "ok";
                    string badgeStr = "READY";
                    string bannerMsg = "READY / ARMED";

                    if (estop || fltCode == -2) {
                        tone = "fault"; badgeStr = "E-STOP";
                        bannerMsg = "E-STOP ACTIVE - Release E-Stop & press Fault Reset";
                    } else if (isFlt || fltCode != 0) {
                        tone = "fault";
                        if (uCode == 0xFF01) {
                            badgeStr = "0xFF01";
                            bannerMsg = "BUS LOSS / DISARMED - Check cable & press Fault Reset";
                        } else {
                            uint sw16 = cast(uint)(swVal & 0xFFFF);
                            string swSt = ((sw16 & 0x004F) == 0x000F) ? "CiA 402 Fault Reaction" : (((sw16 & 0x004F) == 0x0008) ? "CiA 402 Fault Latched" : "CiA 402 Fault");
                            badgeStr = format("0x%04X", uCode);
                            bannerMsg = format("0x603F=0x%04X (%s) - Press Fault Reset", uCode, swSt);
                        }
                    } else if (w.motion_axis_idx < 0) {
                        tone = "warn"; badgeStr = "UNWIRED";
                        bannerMsg = "UNWIRED - Connect Drive IN on Patchbay";
                    } else if (limNeg || limPos) {
                        tone = "warn"; badgeStr = limNeg ? "HW LIM-" : "HW LIM+";
                        bannerMsg = limNeg ? "HARDWARE LIMIT MIN - Jog + away" : "HARDWARE LIMIT MAX - Jog - away";
                    } else if (w.require_homing && !isHomed) {
                        tone = "warn"; badgeStr = "UNHOMED";
                        bannerMsg = "UNHOMED - Home required before move";
                    } else if ((w.max_val - w.min_val) > 1e-6 && (!w.require_homing || isHomed) && isEn && actPos <= w.min_val + 1e-6) {
                        tone = "warn"; badgeStr = "SOFT MIN";
                        bannerMsg = format("SOFT LIMIT MIN - At %.4g", w.min_val);
                    } else if ((w.max_val - w.min_val) > 1e-6 && (!w.require_homing || isHomed) && isEn && actPos >= w.max_val - 1e-6) {
                        tone = "warn"; badgeStr = "SOFT MAX";
                        bannerMsg = format("SOFT LIMIT MAX - At %.4g", w.max_val);
                    } else if (isEn) {
                        tone = "ok"; badgeStr = "ARMED";
                        bannerMsg = "READY / ARMED - " ~ (atTgt ? "At target position" : (isBusy ? "Motion active" : "Holding torque"));
                    } else if (!busUp) {
                        tone = "warn"; badgeStr = "STANDBY";
                        bannerMsg = "BUS STANDBY - Waiting for EtherCAT OP";
                    } else {
                        tone = "idle"; badgeStr = "SAFE";
                        bannerMsg = "SAFE / DISARMED - Toggle Torque ARMED to enable";
                    }

                    Color bgCol = tone == "fault" ? Color(45, 15, 19, 255) : (tone == "warn" ? Color(39, 29, 9, 255) : (tone == "idle" ? Color(11, 22, 38, 255) : Color(9, 25, 18, 255)));
                    Color fgCol = tone == "fault" ? Color(255, 123, 114, 255) : (tone == "warn" ? Color(240, 180, 41, 255) : (tone == "idle" ? Color(88, 166, 255, 255) : Color(63, 185, 80, 255)));
                    Color msgCol = tone == "fault" ? Color(255, 255, 255, 255) : (tone == "warn" ? Color(251, 191, 36, 255) : (tone == "idle" ? Color(121, 192, 255, 255) : Color(126, 231, 135, 255)));
                    DrawRectangleRec(wRec, bgCol);
                    DrawRectangleLinesEx(wRec, 2.0f, fgCol);
                    DrawRectangle(cast(int)rx, cast(int)ry, 5, cast(int)rh, fgCol);
                    string hdrTxt = (tone == "fault" ? "! " : "* ") ~ (w.label.length ? w.label : "LIVE DIAGNOSTICS");
                    drawTextClipped(hdrTxt, cast(int)rx + 14, cast(int)(ry + rh * 0.16f), cast(int)rw - 110, w.title_font_size, fgCol);
                    drawTextClipped(bannerMsg, cast(int)rx + 14, cast(int)(ry + rh * 0.52f), cast(int)rw - 110, w.value_font_size, msgCol);
                    drawTextRight(badgeStr, cast(int)(rx + rw - 12), cast(int)(ry + (rh - w.sub_font_size) * 0.5f), 92, w.sub_font_size + 1, fgCol);
                    if (peerStale) drawStalePeerBadge(rx + rw - 8.0f, ry + 4.0f, wQual);
                } else {
                    bool alarmActive = false;
                    string bannerMsg;
                    evaluateAlarmBannerState(valStr, val, readWidgetBool(w), w.ok_text, w.fault_text, alarmActive, bannerMsg);
                    Color bgCol = alarmActive ? Color(45, 15, 19, 255) : Color(9, 25, 18, 255);
                    Color fgCol = alarmActive ? Color(255, 123, 114, 255) : Color(63, 185, 80, 255);
                    DrawRectangleRec(wRec, bgCol);
                    DrawRectangleLinesEx(wRec, 2.0f, fgCol);
                    DrawRectangle(cast(int)rx, cast(int)ry, 5, cast(int)rh, fgCol);
                    string hdrTxt = (alarmActive ? "! " : "* ") ~ (w.label.length ? w.label : "ALARM BANNER");
                    drawTextClipped(hdrTxt, cast(int)rx + 14, cast(int)(ry + rh * 0.16f), cast(int)rw - 96, w.title_font_size, fgCol);
                    drawTextClipped(bannerMsg, cast(int)rx + 14, cast(int)(ry + rh * 0.52f), cast(int)rw - 96, w.value_font_size, alarmActive ? Color(255, 255, 255, 255) : Color(126, 231, 135, 255));
                    drawTextRight(alarmActive ? "FAULT" : "NOMINAL", cast(int)(rx + rw - 12), cast(int)(ry + (rh - w.sub_font_size) * 0.5f), 76, w.sub_font_size + 1, fgCol);
                    if (peerStale) drawStalePeerBadge(rx + rw - 8.0f, ry + 4.0f, wQual);
                }
            } else if (w.type == "custom_sparkline") {
                DrawRectangleRec(wRec, Color(7, 9, 13, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)ry + 5, cast(int)(rw * 0.58f), w.title_font_size, Color(210, 168, 255, 255));
                drawTextRight(valWithUnit, cast(int)(rx + rw - 10), cast(int)ry + 5, cast(int)(rw * 0.38f), w.value_font_size, effCol);
                if (peerStale) drawStalePeerBadge(rx + rw - 10.0f, ry + 22.0f, wQual);

                float plotX = rx + 8.0f;
                float plotY = ry + 24.0f;
                float plotW = fmax(20.0f, rw - 16.0f);
                float plotH = fmax(16.0f, rh - 32.0f);
                float[3] gridFracs = [0.25f, 0.50f, 0.75f];
                foreach (gf; gridFracs) {
                    int gy = cast(int)(plotY + plotH * gf);
                    DrawRectangle(cast(int)plotX, gy, cast(int)plotW, 1, Color(88, 166, 255, 35));
                }

                auto pHist = w.id in g_sparkline_history;
                double[] pts = (pHist !is null && (*pHist).length >= 2) ? (*pHist) : [val, val];
                double lo = w.min_val;
                double hi = w.max_val;
                if (w.auto_scale_y && pts.length >= 2) {
                    lo = pts[0];
                    hi = pts[0];
                    foreach (pv; pts) {
                        if (pv < lo) lo = pv;
                        if (pv > hi) hi = pv;
                    }
                    if (hi - lo < 1e-3) {
                        lo -= 1.0;
                        hi += 1.0;
                    } else {
                        double padY = (hi - lo) * 0.1;
                        lo -= padY;
                        hi += padY;
                    }
                }
                double spanY = fmax(1e-6, hi - lo);
                for (size_t i = 1; i < pts.length; i++) {
                    float x0 = plotX + (cast(float)(i - 1) / cast(float)(pts.length - 1)) * plotW;
                    float x1 = plotX + (cast(float)i / cast(float)(pts.length - 1)) * plotW;
                    float n0 = cast(float)fmax(0.0, fmin(1.0, (pts[i - 1] - lo) / spanY));
                    float n1 = cast(float)fmax(0.0, fmin(1.0, (pts[i] - lo) / spanY));
                    float y0 = plotY + plotH - n0 * plotH;
                    float y1 = plotY + plotH - n1 * plotH;
                    DrawLineEx(Vector2(x0, y0), Vector2(x1, y1), w.line_width, effCol);
                }
            } else if (w.type == "custom_tank_bar" || w.type == "gui_tank" || w.type == "gui_level" || w.type == "gui_bar") {
                DrawRectangleRec(wRec, Color(18, 23, 33, 255));
                DrawRectangleLinesEx(wRec, 2.0f, effCol);

                Rectangle hdrRec = Rectangle(rx + 6, ry + 6, rw - 12, 22);
                DrawRectangleRec(hdrRec, Color(8, 11, 16, 255));
                DrawRectangleLinesEx(hdrRec, 1.0f, Color(48, 54, 61, 255));
                int hdrTitleMax = azLabel.length > 0 ? cast(int)(hdrRec.width - 54) : cast(int)(hdrRec.width - 12);
                drawTextClipped(w.label, cast(int)hdrRec.x + 6, cast(int)hdrRec.y + 5, hdrTitleMax, w.title_font_size, Color(230, 237, 243, 255));
                if (azLabel.length > 0) {
                    drawTextRight(azLabel, cast(int)(hdrRec.x + hdrRec.width - 6), cast(int)hdrRec.y + 6, 46, 9, effCol);
                }

                float wellX = rx + 6.0f;
                float wellY = ry + 32.0f;
                float wellW = rw - 12.0f;
                float wellH = fmax(30.0f, rh - 62.0f);
                float scaleW = 36.0f;
                float tankLeft = wellX + scaleW;
                float tankW = fmax(20.0f, wellW - scaleW);

                Rectangle wellRec = Rectangle(wellX, wellY, wellW, wellH);
                DrawRectangleRec(wellRec, Color(7, 9, 13, 255));
                DrawRectangleLinesEx(wellRec, 1.0f, Color(48, 54, 61, 255));

                DrawRectangle(cast(int)wellX + 1, cast(int)wellY + 1, cast(int)scaleW - 1, cast(int)wellH - 2, Color(13, 17, 23, 255));
                DrawRectangle(cast(int)tankLeft, cast(int)wellY, 1, cast(int)wellH, Color(33, 38, 45, 255));

                double[5] fracs = [1.0, 0.75, 0.5, 0.25, 0.0];
                foreach (ti, f; fracs) {
                    double tv = w.min_val + (w.max_val - w.min_val) * f;
                    string tStr = "- " ~ formatTickVal(tv);
                    int ty = cast(int)(wellY + 3 + (wellH - 14) * (1.0 - f));
                    drawTextClipped(tStr, cast(int)wellX + 3, ty, cast(int)scaleW - 6, 9, Color(139, 148, 158, 255));
                }

                float fillH = cast(float)fmax(2.0, wellH * pct);
                float fillY = wellY + wellH - fillH;
                DrawRectangle(cast(int)tankLeft + 1, cast(int)fillY, cast(int)tankW - 2, cast(int)fillH, withAlpha(effCol, 185));
                DrawRectangle(cast(int)tankLeft + 1, cast(int)fillY, cast(int)tankW - 2, 2, Color(255, 255, 255, 255));

                double span = fmax(1e-6, w.max_val - w.min_val);
                if (w.zones.length > 0) {
                    foreach (ref z; w.zones) {
                        Color zc = hexToColor(z.color);
                        float bPct = cast(float)fmax(0.0, fmin(1.0, (z.min_val - w.min_val) / span));
                        float tPct = cast(float)fmax(0.0, fmin(1.0, (z.max_val - w.min_val) / span));
                        int zTopY = cast(int)(wellY + wellH * (1.0f - tPct));
                        int zBotY = cast(int)(wellY + wellH * (1.0f - bPct));
                        DrawRectangle(cast(int)tankLeft - 4, zTopY, 4, cast(int)fmax(2.0f, cast(float)(zBotY - zTopY)), zc);
                        for (int dx = cast(int)tankLeft + 2; dx < cast(int)(tankLeft + tankW - 2); dx += 8) {
                            DrawRectangle(dx, zTopY, 4, 1, withAlpha(zc, 180));
                        }
                    }
                } else if (w.warn_val > w.min_val && w.warn_val < w.max_val) {
                    float wPct = cast(float)((w.warn_val - w.min_val) / span);
                    int wyLine = cast(int)(wellY + wellH * (1.0f - wPct));
                    for (int dx = cast(int)tankLeft + 2; dx < cast(int)(tankLeft + tankW - 2); dx += 8) {
                        DrawRectangle(dx, wyLine, 4, 1, Color(255, 123, 114, 220));
                    }
                }

                double[3] rTicks = [0.75, 0.50, 0.25];
                foreach (rtp; rTicks) {
                    int rty = cast(int)(wellY + wellH * (1.0 - rtp));
                    int tw = (rtp == 0.50) ? 10 : 7;
                    DrawRectangle(cast(int)(tankLeft + tankW - tw), rty, tw, 1, Color(139, 148, 158, 200));
                    drawTextRight(format("%.0f%%", rtp * 100.0), cast(int)(tankLeft + tankW - tw - 2), rty - 4, 26, 8, Color(139, 148, 158, 200));
                }

                Rectangle botRec = Rectangle(rx + 6, ry + rh - 25, rw - 12, 20);
                DrawRectangleRec(botRec, Color(6, 8, 12, 255));
                DrawRectangleLinesEx(botRec, 1.0f, Color(33, 38, 45, 255));
                string pctTxt = w.sub_label_text.length ? w.sub_label_text : format("%.0f%%", pct * 100.0);
                drawTextClipped(pctTxt, cast(int)botRec.x + 6, cast(int)botRec.y + 4, cast(int)(botRec.width * 0.42f), w.sub_font_size, effCol);
                drawTextRight(valWithUnit, cast(int)(botRec.x + botRec.width - 6), cast(int)botRec.y + 4, cast(int)(botRec.width * 0.54f), w.value_font_size, Color(230, 237, 243, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 8.0f, ry + 34.0f, wQual);
            } else if (w.type == "custom_led" || w.type == "gui_led") {
                bool isOn = (w.watch_global.length || w.write_global.length) ? readWidgetBool(w) : true;
                DrawRectangleRec(wRec, Color(22, 27, 34, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                int cx = cast(int)(rx + 26);
                int cy = cast(int)(ry + rh * 0.5f);
                float rad = fmax(10.0f, fmin(17.0f, rh * 0.24f));
                if (isOn) DrawCircle(cx, cy, rad + 5.0f, withAlpha(baseCol, 55));
                DrawCircle(cx, cy, rad + 3.0f, Color(72, 86, 106, 255));
                DrawCircle(cx, cy, rad + 1.0f, Color(9, 13, 18, 255));
                DrawCircle(cx, cy, rad, isOn ? baseCol : Color(36, 42, 52, 255));
                DrawCircle(cx - 2, cy - 2, 3.0f, Color(255, 255, 255, isOn ? 210 : 60));
                int txLeft = cx + cast(int)rad + 12;
                drawTextClipped(w.label, txLeft, cast(int)(ry + rh * 0.24f), cast(int)(rx + rw - txLeft - 8), w.title_font_size, Color(230, 237, 243, 255));
                string sub = w.watch_global.length ? formatHmiTagLabel(w.watch_global) : "STATUS LAMP";
                drawTextClipped(sub, txLeft, cast(int)(ry + rh * 0.58f), cast(int)(rx + rw - txLeft - 8), w.sub_font_size, Color(121, 192, 255, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 4.0f, ry + 4.0f, wQual);
            } else if (w.type == "custom_speed_dial" || w.type == "gui_gauge") {
                DrawRectangleRec(wRec, Color(15, 20, 28, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                Vector2 center = Vector2(rx + rw * 0.5f, ry + rh * 0.48f);
                float rad = fmin(rw, rh) * 0.35f;
                DrawCircle(cast(int)center.x, cast(int)center.y, rad + 10.0f, Color(7, 9, 13, 255));
                DrawCircleLines(cast(int)center.x, cast(int)center.y, rad + 10.0f, Color(48, 54, 61, 255));
                DrawRing(center, rad - 7.0f, rad, 135.0f, 405.0f, 36, Color(22, 27, 34, 255));
                DrawRing(center, rad - 7.0f, rad, 135.0f, 135.0f + cast(float)(270.0 * pct), 36, effCol);
                float angRad = cast(float)((135.0 + 270.0 * pct) * PI / 180.0);
                DrawLineEx(center, Vector2(center.x + cos(angRad) * (rad - 4.0f), center.y + sin(angRad) * (rad - 4.0f)), 2.5f, Color(255, 123, 114, 255));
                DrawCircle(cast(int)center.x, cast(int)center.y, 5.0f, Color(230, 237, 243, 255));
                drawTextCentered(valWithUnit, center.x, center.y + rad * 0.55f, cast(int)rw - 20, w.value_font_size, effCol);
                drawTextCentered(w.label, rx + rw * 0.5f, ry + rh - 11.0f, cast(int)rw - 12, w.title_font_size, Color(139, 148, 158, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 6.0f, ry + 6.0f, wQual);
            } else if (w.type == "gui_progress_bar") {
                DrawRectangleRec(wRec, Color(15, 20, 28, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)ry + 6, cast(int)(rw * 0.60f), w.title_font_size, Color(230, 237, 243, 255));
                drawTextRight(valWithUnit, cast(int)(rx + rw - 10), cast(int)ry + 6, cast(int)(rw * 0.36f), w.value_font_size, effCol);
                Rectangle barBg = Rectangle(rx + 10.0f, ry + rh * 0.52f, rw - 20.0f, fmax(10.0f, rh * 0.22f));
                Rectangle barFg = Rectangle(barBg.x, barBg.y, cast(float)(barBg.width * pct), barBg.height);
                DrawRectangleRec(barBg, Color(7, 9, 13, 255));
                DrawRectangleRec(barFg, effCol);
                DrawRectangleLinesEx(barBg, 1.0f, Color(48, 54, 61, 255));
                if (peerStale) drawStalePeerBadge(rx + rw - 6.0f, ry + rh - 16.0f, wQual);
            } else if (w.type == "job_table" || w.type == "custom_job_table" || w.type == "table") {
                // Gloved-finger Job / Cut-List Queue Table Widget
                Color accentCol = hexToColor(w.color.length ? w.color : "#58a6ff");
                DrawRectangleRec(wRec, Color(10, 14, 21, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));

                float hdrH = 26.0f;
                Rectangle hdrRec = Rectangle(rx, ry, rw, hdrH);
                DrawRectangleRec(hdrRec, Color(16, 22, 33, 255));
                DrawLineEx(Vector2(rx, ry + hdrH), Vector2(rx + rw, ry + hdrH), 1.0f, Color(48, 54, 61, 255));
                DrawRectangle(cast(int)rx, cast(int)ry, 4, cast(int)hdrH, accentCol);

                string tblTitle = w.label.length ? w.label : "CUT / JOB QUEUE";
                drawTextClipped(tblTitle, cast(int)rx + 10, cast(int)ry + 6, cast(int)(rw * 0.50f), w.title_font_size, Color(230, 237, 243, 255));

                string badgeTxt = (w.barcode_scan && g_barcode_buf.length > 0)
                    ? ("SCAN: " ~ g_barcode_buf ~ "_")
                    : ((g_queue_job_code.length ? g_queue_job_code : "IDLE") ~ format("  %d/%d", g_queue_done_rows, g_queue_total_rows));
                Color badgeCol = (w.barcode_scan && g_barcode_buf.length > 0)
                    ? Color(210, 153, 34, 255)
                    : (g_queue_active_id > 0 ? Color(88, 166, 255, 255) : Color(139, 148, 158, 255));
                drawTextRight(badgeTxt, cast(int)(rx + rw - 8), cast(int)ry + 7, cast(int)(rw * 0.46f), 11, badgeCol);

                float colHdrY = ry + hdrH;
                float colHdrH = 20.0f;
                DrawRectangleRec(Rectangle(rx + 1.0f, colHdrY, rw - 2.0f, colHdrH), Color(13, 18, 26, 255));
                DrawLineEx(Vector2(rx, colHdrY + colHdrH), Vector2(rx + rw, colHdrY + colHdrH), 1.0f, Color(33, 38, 45, 255));

                float cSeqX  = rx + 8.0f;
                float cPartX = rx + fmax(32.0f, rw * 0.09f);
                float cTgtX  = rx + rw * 0.52f;
                float cQtyX  = rx + rw * 0.73f;
                float cStX   = rx + rw * 0.86f;
                drawTextClipped("#",      cast(int)cSeqX,  cast(int)colHdrY + 5, 24, 10, Color(139, 148, 158, 255));
                drawTextClipped("PART",   cast(int)cPartX, cast(int)colHdrY + 5, cast(int)(cTgtX - cPartX - 4), 10, Color(139, 148, 158, 255));
                drawTextClipped("TARGET", cast(int)cTgtX,  cast(int)colHdrY + 5, cast(int)(cQtyX - cTgtX - 4), 10, Color(139, 148, 158, 255));
                drawTextClipped("QTY",    cast(int)cQtyX,  cast(int)colHdrY + 5, cast(int)(cStX - cQtyX - 4), 10, Color(139, 148, 158, 255));
                drawTextClipped("STATE",  cast(int)cStX,   cast(int)colHdrY + 5, cast(int)(rx + rw - cStX - 6), 10, Color(139, 148, 158, 255));

                float ftrH = w.show_controls ? 38.0f : 4.0f;
                float bodyY = colHdrY + colHdrH;
                float bodyH = fmax(28.0f, rh - hdrH - colHdrH - ftrH);
                Rectangle bodyRec = Rectangle(rx + 1.0f, bodyY, rw - 2.0f, bodyH);

                float rowH = 32.0f;
                int maxVisRows = cast(int)fmax(1.0f, bodyH / rowH);
                int totalItems = cast(int)g_queue_items.length;
                int scrollOff = (w.id in g_job_table_scroll) ? g_job_table_scroll[w.id] : 0;
                int maxScroll = totalItems > maxVisRows ? (totalItems - maxVisRows) : 0;

                if (CheckCollisionPointRec(worldMouse, bodyRec)) {
                    float wheel = GetMouseWheelMove();
                    if (wheel > 0.1f) scrollOff--;
                    else if (wheel < -0.1f) scrollOff++;
                }
                if (scrollOff < 0) scrollOff = 0;
                if (scrollOff > maxScroll) scrollOff = maxScroll;
                g_job_table_scroll[w.id] = scrollOff;

                if (totalItems == 0) {
                    string emptyMsg = w.barcode_scan
                        ? "QUEUE EMPTY - SCAN BARCODE OR LOAD BATCH"
                        : "QUEUE EMPTY - AWAITING /api/queue/load";
                    drawTextCentered(emptyMsg, rx + rw * 0.5f, bodyY + bodyH * 0.5f, cast(int)rw - 24, 11, Color(110, 118, 129, 255));
                } else {
                    for (int vi = 0; vi < maxVisRows; vi++) {
                        int idx = scrollOff + vi;
                        if (idx >= totalItems) break;
                        auto it = g_queue_items[idx];
                        float rowY = bodyY + cast(float)vi * rowH;
                        if (rowY + rowH > bodyY + bodyH + 2.0f) break;
                        Rectangle rRec = Rectangle(rx + 2.0f, rowY + 1.0f, rw - 4.0f, rowH - 2.0f);

                        bool isAct = (it.status == "ACTIVE" || (g_queue_active_id > 0 && it.id == g_queue_active_id));
                        bool isDone = (it.status == "DONE");

                        Color rowBg = isAct
                            ? Color(17, 45, 74, 255)
                            : (isDone ? Color(13, 28, 20, 220) : ((idx % 2 == 0) ? Color(13, 18, 26, 255) : Color(10, 14, 21, 255)));
                        DrawRectangleRec(rRec, rowBg);
                        if (isAct) {
                            DrawRectangleLinesEx(rRec, 1.2f, Color(88, 166, 255, 255));
                            DrawRectangle(cast(int)rRec.x, cast(int)rRec.y, 4, cast(int)rRec.height, Color(88, 166, 255, 255));
                        }

                        Color txtCol = isAct
                            ? Color(240, 246, 252, 255)
                            : (isDone ? Color(126, 231, 135, 190) : Color(201, 209, 217, 255));

                        int textY = cast(int)(rowY + (rowH - 12.0f) * 0.5f);
                        drawTextClipped(format("%d", it.seq_order), cast(int)cSeqX, textY, 24, 11, txtCol);
                        drawTextClipped(it.part_name, cast(int)cPartX, textY, cast(int)(cTgtX - cPartX - 6), 12, txtCol);
                        if (isDone) {
                            int pw = cast(int)fmin(cast(float)measureTextPx(it.part_name, 12), cTgtX - cPartX - 8.0f);
                            if (pw > 4) {
                                DrawLineEx(Vector2(cPartX, rowY + rowH * 0.52f), Vector2(cPartX + pw, rowY + rowH * 0.52f), 1.2f, Color(63, 185, 80, 200));
                            }
                        }

                        string tgtStr;
                        if (!isFinite(it.target_pos)) {
                            tgtStr = "--";
                        } else {
                            double qTgt = round(it.target_pos * 1_000_000.0) / 1_000_000.0;
                            if (fabs(qTgt) < 1e-12) qTgt = 0.0;
                            tgtStr = format("%.6f", qTgt);
                            auto dotPos = tgtStr.indexOf(".");
                            if (dotPos >= 0) {
                                size_t endPos = tgtStr.length;
                                while (endPos > cast(size_t)dotPos + 2 && tgtStr[endPos - 1] == '0') {
                                    endPos--;
                                }
                                tgtStr = tgtStr[0 .. endPos];
                            }
                        }
                        if (w.unit.length > 0) tgtStr ~= " " ~ w.unit;
                        drawTextClipped(tgtStr, cast(int)cTgtX, textY, cast(int)(cQtyX - cTgtX - 6), 12,
                            isAct ? Color(121, 192, 255, 255) : txtCol);

                        drawTextClipped(format("%d/%d", it.qty_done, it.qty_req), cast(int)cQtyX, textY, cast(int)(cStX - cQtyX - 6), 11, txtCol);

                        string stBadge = isAct ? "ACTIVE" : (isDone ? "DONE" : "WAIT");
                        Color stCol = isAct ? Color(88, 166, 255, 255) : (isDone ? Color(63, 185, 80, 255) : Color(139, 148, 158, 255));
                        Rectangle stRec = Rectangle(cStX, rowY + 6.0f, fmax(34.0f, rx + rw - cStX - 6.0f), rowH - 12.0f);
                        DrawRectangleRec(stRec, withAlpha(stCol, 36));
                        DrawRectangleLinesEx(stRec, 1.0f, stCol);
                        drawTextCentered(stBadge, stRec.x + stRec.width * 0.5f, stRec.y + stRec.height * 0.5f, cast(int)stRec.width - 4, 9, stCol);

                        if (clicked && CheckCollisionPointRec(worldMouse, rRec)) {
                            g_queue_active_id = it.id;
                            JSONValue selPayload = parseJSON("{}");
                            selPayload["id"] = JSONValue(it.id);
                            enqueueHmiHttpJob("POST", "/api/queue/select", selPayload.toString());
                            showToast(format("SELECTED #%d %s", it.seq_order, it.part_name), Color(88, 166, 255, 255));
                            clicked = false;
                        }
                    }
                }

                if (w.show_controls) {
                    float ftrY = ry + rh - ftrH;
                    DrawRectangleRec(Rectangle(rx + 1.0f, ftrY, rw - 2.0f, ftrH - 1.0f), Color(13, 18, 26, 255));
                    DrawLineEx(Vector2(rx, ftrY), Vector2(rx + rw, ftrY), 1.0f, Color(48, 54, 61, 255));

                    float pad = 6.0f;
                    float btnH = ftrH - 8.0f;
                    float btnY = ftrY + 4.0f;
                    bool showScrollBtns = (maxScroll > 0);
                    float scrollW = showScrollBtns ? 72.0f : 0.0f;
                    float availW = rw - pad * 2.0f - (showScrollBtns ? (scrollW + pad) : 0.0f);
                    float compW = availW * 0.62f;
                    float nextWBtn = availW - compW - pad;

                    Rectangle compRec = Rectangle(rx + pad, btnY, compW, btnH);
                    DrawRectangleRec(compRec, Color(20, 68, 36, 255));
                    DrawRectangleLinesEx(compRec, 1.5f, Color(63, 185, 80, 255));
                    drawTextCentered("COMPLETE CUT", compRec.x + compRec.width * 0.5f, compRec.y + compRec.height * 0.5f, cast(int)compRec.width - 8, 11, Color(126, 231, 135, 255));

                    Rectangle nextRec = Rectangle(compRec.x + compRec.width + pad, btnY, nextWBtn, btnH);
                    DrawRectangleRec(nextRec, Color(20, 40, 68, 255));
                    DrawRectangleLinesEx(nextRec, 1.5f, Color(88, 166, 255, 255));
                    drawTextCentered("NEXT", nextRec.x + nextRec.width * 0.5f, nextRec.y + nextRec.height * 0.5f, cast(int)nextRec.width - 6, 11, Color(121, 192, 255, 255));

                    if (clicked && CheckCollisionPointRec(worldMouse, compRec)) {
                        enqueueHmiHttpJob("POST", "/api/queue/complete", "{}");
                        if (w.target_block.length > 0) {
                            dispatchWidgetActionAsync(w, "1", w.target_block);
                        }
                        showToast("QUEUE: COMPLETE CUT", Color(63, 185, 80, 255));
                        clicked = false;
                    } else if (clicked && CheckCollisionPointRec(worldMouse, nextRec)) {
                        enqueueHmiHttpJob("POST", "/api/queue/next", "{}");
                        showToast("QUEUE: NEXT ITEM", Color(88, 166, 255, 255));
                        clicked = false;
                    }

                    if (showScrollBtns) {
                        float sbW = (scrollW - 4.0f) * 0.5f;
                        Rectangle upRec = Rectangle(nextRec.x + nextRec.width + pad, btnY, sbW, btnH);
                        Rectangle dnRec = Rectangle(upRec.x + sbW + 4.0f, btnY, sbW, btnH);
                        DrawRectangleRec(upRec, Color(22, 27, 34, 255));
                        DrawRectangleLinesEx(upRec, 1.0f, Color(68, 76, 86, 255));
                        drawTextCentered("UP", upRec.x + upRec.width * 0.5f, upRec.y + upRec.height * 0.5f, cast(int)upRec.width - 2, 10, Color(201, 209, 217, 255));

                        DrawRectangleRec(dnRec, Color(22, 27, 34, 255));
                        DrawRectangleLinesEx(dnRec, 1.0f, Color(68, 76, 86, 255));
                        drawTextCentered("DN", dnRec.x + dnRec.width * 0.5f, dnRec.y + dnRec.height * 0.5f, cast(int)dnRec.width - 2, 10, Color(201, 209, 217, 255));

                        if (clicked && CheckCollisionPointRec(worldMouse, upRec)) {
                            g_job_table_scroll[w.id] = scrollOff > 0 ? scrollOff - 1 : 0;
                            clicked = false;
                        } else if (clicked && CheckCollisionPointRec(worldMouse, dnRec)) {
                            g_job_table_scroll[w.id] = scrollOff < maxScroll ? scrollOff + 1 : maxScroll;
                            clicked = false;
                        }
                    }
                }
            } else if (w.type == "gui_status_readout") {
                // Dedicated Status Readout Card with status dot & zone/warn pill
                bool warnHit = (w.warn_val > w.min_val && w.warn_val < w.max_val && val >= w.warn_val);
                bool isFaultQ = (wQual == GVL_QUALITY_FAULT);
                string statusBadge = isFaultQ ? "FAULT" : (peerStale ? "STALE" : (azLabel.length > 0 ? azLabel : (warnHit ? "WARN" : "NOMINAL")));
                Color badgeCol = isFaultQ ? Color(255, 123, 114, 255) : (peerStale ? Color(210, 153, 34, 255) : (warnHit ? Color(255, 123, 114, 255) : effCol));

                DrawRectangleRec(wRec, Color(11, 16, 23, 255));
                DrawRectangleLinesEx(wRec, 1.5f, badgeCol);
                DrawRectangle(cast(int)rx, cast(int)ry, 5, cast(int)rh, badgeCol);

                int hdrH = 22;
                drawTextClipped(w.label, cast(int)rx + 12, cast(int)ry + 5, cast(int)(rw * 0.60f), w.title_font_size, Color(230, 237, 243, 255));
                Rectangle pillRec = Rectangle(rx + rw - 68.0f, ry + 4.0f, 62.0f, 15.0f);
                DrawRectangleRec(pillRec, withAlpha(badgeCol, 40));
                DrawRectangleLinesEx(pillRec, 1.0f, badgeCol);
                drawTextCentered(statusBadge, pillRec.x + pillRec.width * 0.5f, pillRec.y + 7.5f, 58, 8, badgeCol);

                Rectangle wellRec = Rectangle(rx + 10.0f, ry + hdrH + 3.0f, rw - 16.0f, fmax(22.0f, rh - hdrH - 19.0f));
                DrawRectangleRec(wellRec, Color(6, 9, 14, 255));
                DrawRectangleLinesEx(wellRec, 1.0f, Color(33, 38, 45, 255));
                DrawCircle(cast(int)wellRec.x + 12, cast(int)(wellRec.y + wellRec.height * 0.5f), 5.0f, badgeCol);
                drawTextCentered(valWithUnit, wellRec.x + wellRec.width * 0.54f, wellRec.y + wellRec.height * 0.5f, cast(int)wellRec.width - 28, w.value_font_size, badgeCol);

                string rdTag = w.watch_global.length ? formatHmiTagLabel(w.watch_global) : "STATUS";
                drawTextClipped(rdTag, cast(int)rx + 12, cast(int)(ry + rh - 13), cast(int)(rw * 0.65f), 9, Color(121, 192, 255, 255));
            } else {
                // Digital Readout Card (gui_readout, custom_readout, fallback)
                DrawRectangleRec(wRec, Color(7, 9, 13, 255));
                DrawRectangleLinesEx(wRec, 1.5f, Color(48, 54, 61, 255));
                DrawRectangle(cast(int)rx, cast(int)ry, 4, cast(int)rh, effCol);

                int hdrH = w.title_font_size > 14 ? (w.title_font_size + 10) : 22;
                drawTextClipped(w.label, cast(int)rx + 10, cast(int)ry + 5, cast(int)(rw * 0.62f), w.title_font_size, Color(139, 148, 158, 255));
                string rdTag = w.watch_global.length ? formatHmiTagLabel(w.watch_global) : "TELEMETRY";
                drawTextRight(rdTag, cast(int)(rx + rw - 8), cast(int)ry + 6, cast(int)(rw * 0.35f), 10, Color(56, 189, 248, 255));
                DrawRectangle(cast(int)rx + 8, cast(int)ry + hdrH, cast(int)rw - 14, 1, Color(33, 38, 45, 255));

                float subH = 16.0f;
                Rectangle wellRec = Rectangle(rx + 8.0f, ry + hdrH + 4.0f, rw - 14.0f, fmax(22.0f, rh - hdrH - subH - 8.0f));
                DrawRectangleRec(wellRec, Color(6, 9, 14, 255));
                DrawRectangleLinesEx(wellRec, 1.0f, Color(33, 38, 45, 255));
                drawTextCentered(valWithUnit, wellRec.x + wellRec.width * 0.5f, wellRec.y + wellRec.height * 0.5f, cast(int)wellRec.width - 10, w.value_font_size, effCol);
                if (peerStale) drawStalePeerBadge(wellRec.x + wellRec.width - 2.0f, wellRec.y + 2.0f, wQual);

                bool isFaultQ = (wQual == GVL_QUALITY_FAULT);
                string subTxt = isFaultQ ? "SENSOR FAULT" : (peerStale ? "STALE SIGNAL" : (w.sub_label_text.length ? w.sub_label_text : format("%.0f%%", pct * 100.0)));
                if (w.sub_label_mode.toUpper() != "HIDE" || peerStale) {
                    drawTextClipped(subTxt, cast(int)rx + 10, cast(int)(ry + rh - 13), cast(int)(rw * 0.62f), 9, isFaultQ ? Color(255, 123, 114, 255) : (peerStale ? Color(210, 153, 34, 255) : Color(139, 148, 158, 255)));
                }
                if (w.unit.length > 0) {
                    drawTextRight(w.unit, cast(int)(rx + rw - 8), cast(int)(ry + rh - 13), cast(int)(rw * 0.32f), 9, Color(121, 192, 255, 255));
                }
            }
        }

        // Top Z-Layer Pass: Render open dropdown menu above neighboring widgets
        if (g_open_dropdown_id.length > 0) {
            foreach (ref dw; g_widgets) {
                if (dw.tab_index == g_active_tab && dw.id == g_open_dropdown_id) {
                    float drx = dw.x;
                    float dry = dw.y < 66.0f ? 66.0f : dw.y;
                    float drw = dw.w;
                    float drh = dw.h;
                    float itemH = fmax(34.0f, (uniScale < 0.75f ? (44.0f / uniScale) : 34.0f));
                    float menuY = dry + drh + 2.0f;
                    if (menuY + itemH * dw.options.length > baseH) {
                        menuY = fmax(66.0f, dry - itemH * dw.options.length - 2.0f);
                    }
                    Rectangle menuBg = Rectangle(drx, menuY, drw, itemH * cast(float)dw.options.length);
                    DrawRectangleRec(menuBg, Color(13, 17, 23, 252));
                    DrawRectangleLinesEx(menuBg, 2.0f, Color(88, 166, 255, 255));
                    string curS = readWidgetStr(dw);
                    foreach (oi, optStr; dw.options) {
                        Rectangle optRec = Rectangle(drx + 2.0f, menuY + cast(float)oi * itemH + 1.0f, drw - 4.0f, itemH - 2.0f);
                        bool sel = (optStr == curS);
                        if (sel) DrawRectangleRec(optRec, Color(36, 45, 58, 255));
                        drawTextClipped(optStr, cast(int)drx + 12, cast(int)(optRec.y + (optRec.height - dw.value_font_size) * 0.5f), cast(int)drw - 24, dw.value_font_size, sel ? Color(88, 166, 255, 255) : Color(230, 237, 243, 255));
                    }
                    break;
                }
            }
        }

        // Top Z-Layer Flight Log Overlay Drawer (last 32 timestamped transitions / faults / trips directly from ShmFlightRing)
        if (g_flight_drawer_open) {
            DrawRectangle(0, 64, baseW, baseH - 64, Color(3, 6, 10, 195));
            float dwW = fmin(cast(float)(baseW - 24), 760.0f);
            float dwH = cast(float)(baseH - 84);
            float dwX = (cast(float)baseW - dwW) * 0.5f;
            float dwY = 72.0f;
            Rectangle dwRec = Rectangle(dwX, dwY, dwW, dwH);
            DrawRectangleRec(dwRec, Color(11, 16, 23, 252));
            DrawRectangleLinesEx(dwRec, 2.0f, Color(88, 166, 255, 255));

            DrawRectangle(cast(int)dwX + 1, cast(int)dwY + 1, cast(int)dwW - 2, 32, Color(6, 9, 14, 255));
            drawTextClipped("BLACK-BOX FLIGHT LOG — LAST 32 TRANSITIONS, FAULTS & INTERLOCK TRIPS",
                cast(int)dwX + 12, cast(int)dwY + 10, cast(int)dwW - 100, 12, Color(121, 192, 255, 255));

            Rectangle closeRec = Rectangle(dwX + dwW - 76.0f, dwY + 5.0f, 68.0f, 22.0f);
            DrawRectangleRec(closeRec, Color(48, 20, 24, 255));
            DrawRectangleLinesEx(closeRec, 1.2f, Color(255, 123, 114, 255));
            drawTextCentered("CLOSE", closeRec.x + closeRec.width * 0.5f, closeRec.y + 11.0f, 60, 10, Color(255, 123, 114, 255));

            if (savedClickedForDrawer) {
                if (CheckCollisionPointRec(worldMouse, touchHitRect(closeRec, uniScale)) ||
                    !CheckCollisionPointRec(worldMouse, dwRec)) {
                    g_flight_drawer_open = false;
                }
            }

            float rowStart = dwY + 38.0f;
            float rowH = 19.0f;
            int maxRows = cast(int)((dwH - 44.0f) / rowH);
            if (maxRows > 32) maxRows = 32;

            if (g_mech_shm is null || shmFlightHead == 0U) {
                drawTextCentered("Zero flight transitions or fault trips recorded in /dev/shm/mech_gvl.",
                    dwX + dwW * 0.5f, dwY + dwH * 0.5f, cast(int)dwW - 32, 12, Color(139, 148, 158, 255));
            } else {
                uint avail = shmFlightHead < 32U ? shmFlightHead : 32U;
                if (avail > cast(uint)maxRows) avail = cast(uint)maxRows;
                for (uint k = 0; k < avail; ++k) {
                    uint seqNum = shmFlightHead - k;
                    FlightEntrySnapshot ev;
                    if (!shmReadFlightEntry(&g_mech_shm.flight_ring, seqNum, ev)) continue;

                    float ry = rowStart + cast(float)k * rowH;
                    bool isFaultEv = (ev.event_kind == FLIGHT_EVT_TIMEOUT_FAULT || ev.event_kind == FLIGHT_EVT_INTERLOCK_TRIP);
                    if (k % 2 == 0) {
                        DrawRectangle(cast(int)dwX + 4, cast(int)ry, cast(int)dwW - 8, cast(int)rowH - 1,
                            isFaultEv ? Color(68, 16, 20, 120) : Color(18, 24, 34, 140));
                    }
                    string kindLbl = (ev.event_kind == FLIGHT_EVT_TRANSITION) ? "TRANSITION"
                                   : ((ev.event_kind == FLIGHT_EVT_TIMEOUT_FAULT) ? "TIMEOUT"
                                   : ((ev.event_kind == FLIGHT_EVT_INTERLOCK_TRIP) ? "INTERLOCK"
                                   : ((ev.event_kind == FLIGHT_EVT_SIM_TOGGLE) ? "SIM_MODE" : "EVENT")));
                    Color kindCol = isFaultEv ? Color(255, 123, 114, 255)
                                  : (ev.event_kind == FLIGHT_EVT_SIM_TOGGLE ? Color(245, 158, 11, 255) : Color(63, 185, 80, 255));
                    double secMono = cast(double)ev.ts_ns / 1_000_000_000.0;
                    string lbl = readFixedStr(ev.label);
                    string lineTxt = format("#%u [%.2fs] %s: %d -> %d  %s%s",
                        seqNum,
                        secMono,
                        kindLbl,
                        ev.from_state,
                        ev.to_state,
                        lbl,
                        ev.fault_code != 0 ? format(" [0x%04X]", ev.fault_code) : "");
                    drawTextClipped(lineTxt, cast(int)dwX + 12, cast(int)ry + 3, cast(int)dwW - 24, 11, kindCol);
                }
            }
        }

        // Toast overlay
        if (g_toast_frames > 0 && g_toast_msg.length > 0) {
            int tmw = measureTextPx(g_toast_msg, 12) + 20;
            Rectangle tRec = Rectangle(cast(float)(baseW - tmw - 12), 70.0f, cast(float)tmw, 26.0f);
            DrawRectangleRec(tRec, withAlpha(g_toast_col, 225));
            DrawRectangleLinesEx(tRec, 1.5f, g_toast_col);
            drawTextCentered(g_toast_msg, tRec.x + tRec.width * 0.5f, 83.0f, tmw - 8, 12, Color(255, 255, 255, 255));
        }

        // Mask outside 0..baseW x 0..baseH
        DrawRectangle(-2000, -2000, 2000, baseH + 4000, Color(5, 7, 10, 255));
        DrawRectangle(baseW, -2000, 2000, baseH + 4000, Color(5, 7, 10, 255));
        DrawRectangle(-2000, -2000, baseW + 4000, 2000, Color(5, 7, 10, 255));
        DrawRectangle(-2000, baseH, baseW + 4000, 2000, Color(5, 7, 10, 255));
        DrawRectangleLinesEx(Rectangle(0, 0, cast(float)baseW, cast(float)baseH), 1.0f, Color(33, 38, 45, 255));

        EndMode2D();
        EndDrawing();

        // Lease-gated atomic screenshot capture in /run/mech ([P1-05], [P2-02])
        // Only run glReadPixels + PNG encode when a :12000 preview client refreshed the lease within 3 s.
        if (frameCounter % 30 == 1 && isHmiPreviewLeaseActive()) {
            Image scrImg = LoadImageFromScreen();
            if (scrImg.data !is null && scrImg.width > 0 && scrImg.height > 0) {
                int pngLen = 0;
                ubyte* pngBytes = ExportImageToMemory(scrImg, ".png", &pngLen);
                if (pngBytes !is null && pngLen > 0) {
                    string fTmp = mechHmiFrameTmpPath();
                    string fDst = mechHmiFramePath();
                    int sfd = open(fTmp.toStringz(),
                        O_WRONLY | O_CREAT | O_TRUNC | PEER_SHADOW_O_CLOEXEC | MECH_O_NOFOLLOW, octal!640);
                    if (sfd >= 0) {
                        fchmod(sfd, octal!640);
                        size_t off = 0;
                        while (off < cast(size_t)pngLen) {
                            auto wn = write(sfd, pngBytes + off, cast(size_t)pngLen - off);
                            if (wn <= 0) break;
                            off += cast(size_t)wn;
                        }
                        close(sfd);
                        if (off == cast(size_t)pngLen) {
                            rename(fTmp.toStringz(), fDst.toStringz());
                        }
                    }
                    MemFree(pngBytes);
                }
                UnloadImage(scrImg);
            }
        }
    }

    atomicStore(g_hmi_shutting_down, true);
    CloseWindow();
}
