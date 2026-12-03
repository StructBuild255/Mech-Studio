module mech.abi.shm;

import core.atomic : atomicLoad, atomicStore, atomicOp, atomicFence, cas, pause, MemoryOrder;
import core.volatile : volatileLoad, volatileStore;
import core.stdc.string : memcpy, memset, strlen, strncmp;

version (LittleEndian) {} else {
    static assert(false, "Mech-ABI /dev/shm/mech_gvl requires a little-endian target (x86_64 / aarch64).");
}

private struct ShmTimespec {
    long tv_sec;
    long tv_nsec;
}
static assert(ShmTimespec.sizeof == 16, "LP64 timespec layout mismatch");
private enum int SHM_CLOCK_MONOTONIC = 1;

extern(C) int sched_yield() nothrow @nogc;
extern(C) int clock_gettime(int clk_id, ShmTimespec* tp) nothrow @nogc;
extern(C) int nanosleep(const(ShmTimespec)* req, ShmTimespec* rem) nothrow @nogc;

private ulong shmMonotonicNs() nothrow @nogc {
    ShmTimespec ts = ShmTimespec(0, 0);
    if (clock_gettime(SHM_CLOCK_MONOTONIC, &ts) == 0 && ts.tv_sec >= 0) {
        return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
    }
    return 0UL;
}

private void shmSleep10Us() nothrow @nogc {
    ShmTimespec req = ShmTimespec(0, 10_000L);
    nanosleep(&req, null);
}

enum string DEFAULT_MECH_GVL_PATH = "/dev/shm/mech_gvl";

enum int LINUX_O_CLOEXEC    = 0x80000;
enum int LINUX_SOCK_CLOEXEC = 0x80000;

enum uint MECH_SHM_MAGIC   = 0x4D454348; // "MECH"
enum uint SHM_GVL_VERSION  = 3;
alias MECH_SHM_VERSION     = SHM_GVL_VERSION;

enum size_t MECH_MAX_GLOBALS      = 4096;
enum size_t MECH_MAX_TASKS        = 64;
enum size_t MECH_MAX_FSM_MACHINES = 16;
enum size_t MECH_FLIGHT_RING_CAP  = 256;
enum size_t MECH_SCOPE_CHANNELS   = 8;
enum size_t MECH_SCOPE_SAMPLES    = 4096;

enum uint SIM_MODE_LIVE_HW     = 0;
enum uint SIM_MODE_DRY_RUN     = 1;

enum ubyte GVL_TYPE_FLOAT = 0;
enum ubyte GVL_TYPE_INT   = 1;
enum ubyte GVL_TYPE_BOOL  = 2;
enum ubyte GVL_TYPE_STR   = 3;

enum ubyte GVL_QUALITY_GOOD  = 0;
enum ubyte GVL_QUALITY_STALE = 1;
enum ubyte GVL_QUALITY_FAULT = 2;

/// Explicit seqlock & SHM header read outcome for deterministic safe-state latching.
enum ShmReadStatus : ubyte {
    ok               = 0, /// Tear-free even sequence snapshot verified
    retryExhausted   = 1, /// Writer kept advancing sequence across all bounded retries
    deadWriterOddSeq = 2, /// Sequence remained frozen on the same odd value past dead-writer timeout
    badHeader        = 3, /// Null pointer or invalid SHM header (magic/version/total_bytes/slot_bytes)
}

// ShmFsmSpotlight mode values
enum uint FSM_MODE_IDLE      = 0;
enum uint FSM_MODE_RUNNING   = 1;
enum uint FSM_MODE_WAITING   = 2;
enum uint FSM_MODE_FAULT     = 3;
enum uint FSM_MODE_INHIBITED = 4;

// Condition / Interlock comparison opcodes
enum ubyte CMP_OP_EQ    = 0; // ==
enum ubyte CMP_OP_NE    = 1; // !=
enum ubyte CMP_OP_LT    = 2; // <
enum ubyte CMP_OP_LE    = 3; // <=
enum ubyte CMP_OP_GT    = 4; // >
enum ubyte CMP_OP_GE    = 5; // >=
enum ubyte CMP_OP_STALE = 6; // STALE
enum ubyte CMP_OP_FAULT = 7; // FAULT

// ShmFlightEntry event_kind values
enum ushort FLIGHT_EVT_TRANSITION     = 1;
enum ushort FLIGHT_EVT_TIMEOUT_FAULT  = 2;
enum ushort FLIGHT_EVT_INTERLOCK_TRIP = 3;
enum ushort FLIGHT_EVT_SIM_TOGGLE     = 4;

// ShmMechScope trigger & state constants
enum uint SCOPE_TRIG_FREE_RUN = 0;
enum uint SCOPE_TRIG_NORMAL   = 1;
enum uint SCOPE_TRIG_SINGLE   = 2;

enum uint SCOPE_EDGE_RISING   = 0;
enum uint SCOPE_EDGE_FALLING  = 1;
enum uint SCOPE_EDGE_ABOVE    = 2;
enum uint SCOPE_EDGE_BELOW    = 3;
enum uint SCOPE_EDGE_ON_FAULT = 4;

enum uint SCOPE_STATE_IDLE     = 0;
enum uint SCOPE_STATE_PREFILL  = 1;
enum uint SCOPE_STATE_ARMED    = 2;
enum uint SCOPE_STATE_POSTFILL = 3;
enum uint SCOPE_STATE_CAPTURED = 4;

// ============================================================================
// Dead-Man Heartbeat Lease & Canonical COM.* Sidecar Tag Contract
// ============================================================================
enum string COM_FAMILY                        = "COM";
enum uint   COM_DEFAULT_HEARTBEAT_INTERVAL_MS = 100;   // 10 Hz sidecar lease tick
enum uint   COM_DEFAULT_LEASE_TIMEOUT_MS      = 1_000; // 1.0 s PLC stale threshold
enum ulong  COM_DEFAULT_LEASE_TIMEOUT_NS      = 1_000_000_000UL;
enum uint   COM_DEFAULT_PEER_TIMEOUT_MS       = 3_000; // 3.0 s beltpack UDP timeout
enum ulong  COM_DEFAULT_PEER_TIMEOUT_NS       = 3_000_000_000UL;

enum string COM_TAG_BP1_ONLINE      = "COM.beltpack_1_online";
enum string COM_TAG_BP2_ONLINE      = "COM.beltpack_2_online";
enum string COM_TAG_BP1_MIC_MUTED   = "COM.beltpack_1_mic_muted";
enum string COM_TAG_BP2_MIC_MUTED   = "COM.beltpack_2_mic_muted";
enum string COM_TAG_BP1_RX_MUTED    = "COM.beltpack_1_rx_muted";
enum string COM_TAG_BP2_RX_MUTED    = "COM.beltpack_2_rx_muted";
enum string COM_TAG_PTT_ACTIVE      = "COM.ptt_active";
enum string COM_TAG_LAST_TRANSCRIPT = "COM.last_transcript";
enum string COM_TAG_CANDIDATE_VALUE = "COM.candidate_value";
enum string COM_TAG_HEARTBEAT       = "COM.heartbeat";
enum string COM_TAG_ONLINE_HEADSETS = "COM.online_headsets";

struct SidecarTagSpec {
    string family;
    string name;
    string fullKey;
    ubyte  varType;
}

static immutable SidecarTagSpec[11] COM_OWNED_TAGS = [
    SidecarTagSpec("COM", "beltpack_1_online",    COM_TAG_BP1_ONLINE,      GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "beltpack_2_online",    COM_TAG_BP2_ONLINE,      GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "beltpack_1_mic_muted", COM_TAG_BP1_MIC_MUTED,   GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "beltpack_2_mic_muted", COM_TAG_BP2_MIC_MUTED,   GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "beltpack_1_rx_muted",  COM_TAG_BP1_RX_MUTED,    GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "beltpack_2_rx_muted",  COM_TAG_BP2_RX_MUTED,    GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "ptt_active",           COM_TAG_PTT_ACTIVE,      GVL_TYPE_BOOL),
    SidecarTagSpec("COM", "last_transcript",      COM_TAG_LAST_TRANSCRIPT, GVL_TYPE_STR),
    SidecarTagSpec("COM", "candidate_value",      COM_TAG_CANDIDATE_VALUE, GVL_TYPE_FLOAT),
    SidecarTagSpec("COM", "heartbeat",            COM_TAG_HEARTBEAT,       GVL_TYPE_INT),
    SidecarTagSpec("COM", "online_headsets",      COM_TAG_ONLINE_HEADSETS, GVL_TYPE_INT),
];

// ============================================================================
// Exact Mech-ABI v3 /dev/shm/mech_gvl Binary Layout (1,637,632 bytes)
// ============================================================================

/// Shared memory header (1,024 bytes, explicit 8-byte alignment).
align(8) struct ShmHeader {
    uint magic;                         // 0..4      (0x4D454348 "MECH")
    uint version_;                      // 4..8      (SHM_GVL_VERSION == 3)
    shared(uint) num_globals;           // 8..12     (<= 4096, updated atomically)
    shared(uint) schema_gen;            // 12..16    (updated atomically on slot layout change)
    ulong engine_heartbeat_ns;          // 16..24
    int[64] di_state;                   // 24..280   (256 B)
    int[64] do_state;                   // 280..536  (256 B)
    double[29] ai_val;                  // 536..768  (232 B)
    double[29] ao_val;                  // 768..1000 (232 B)
    shared(uint) sim_mode;              // 1000..1004 (0=LIVE_HW, 1=SIM_DRY_RUN)
    shared(uint) interlock_trip_count;  // 1004..1008
    uint total_bytes;                   // 1008..1012 (MECH_SHM_TOTAL_BYTES == 1,637,632)
    uint slot_bytes;                    // 1012..1016 (ShmVarSlot.sizeof == 360)
    ubyte[8] reserved;                  // 1016..1024 (8 B)
}
alias MechShmHeader = ShmHeader;

static assert(ShmHeader.sizeof == 1024);
static assert(ShmHeader.sizeof % 8 == 0);
static assert(ShmHeader.magic.offsetof == 0);
static assert(ShmHeader.version_.offsetof == 4);
static assert(ShmHeader.num_globals.offsetof == 8);
static assert(ShmHeader.schema_gen.offsetof == 12);
static assert(ShmHeader.engine_heartbeat_ns.offsetof == 16);
static assert(ShmHeader.di_state.offsetof == 24);
static assert(ShmHeader.do_state.offsetof == 280);
static assert(ShmHeader.ai_val.offsetof == 536);
static assert(ShmHeader.ao_val.offsetof == 768);
static assert(ShmHeader.sim_mode.offsetof == 1000);
static assert(ShmHeader.interlock_trip_count.offsetof == 1004);
static assert(ShmHeader.total_bytes.offsetof == 1008);
static assert(ShmHeader.slot_bytes.offsetof == 1012);
static assert(ShmHeader.reserved.offsetof == 1016);

/// Per-variable GVL slot (360 bytes, explicit 8-byte alignment).
align(8) struct ShmVarSlot {
    char[48] name;                 // 0..48
    char[32] family;               // 48..80   (e.g. "GENERAL", "COM", "MOTION", "AXIS")
    ubyte var_type;                // 80       (0=FLOAT, 1=INT, 2=BOOL, 3=STR)
    ubyte dirty;                   // 81       (1 if modified since last SQLite flush)
    ubyte quality;                 // 82       (0=GOOD, 1=STALE, 2=FAULT)
    ubyte persistent;              // 83       (1 if retentive)
    shared(ubyte) write_lock;      // 84       (per-slot CAS writer lock)
    shared(ubyte) forced;          // 85       (1 if forced — blocks sidecar/logic writes)
    ubyte is_time_str;             // 86       (1 if normalized HH:MM[:SS] string global)
    ubyte read_only;               // 87       (1 if access_scope == "read_only")
    shared(uint) seq;              // 88..92   (seqlock counter: odd=writing, even=idle)
    shared(uint) aux_u32;          // 92..96   (first-class sidecar metadata: boot_gen, disarm_gen, mode_disp, raw_din)
    double num_val;                // 96..104
    long int_val;                  // 104..112
    ulong updated_ns;              // 112..120
    char[240] str_val;             // 120..360
}
alias MechGlobalSlot = ShmVarSlot;

static assert(ShmVarSlot.sizeof == 360);
static assert(ShmVarSlot.sizeof % 8 == 0);
static assert(ShmVarSlot.name.offsetof == 0);
static assert(ShmVarSlot.family.offsetof == 48);
static assert(ShmVarSlot.var_type.offsetof == 80);
static assert(ShmVarSlot.dirty.offsetof == 81);
static assert(ShmVarSlot.quality.offsetof == 82);
static assert(ShmVarSlot.persistent.offsetof == 83);
static assert(ShmVarSlot.write_lock.offsetof == 84);
static assert(ShmVarSlot.forced.offsetof == 85);
static assert(ShmVarSlot.is_time_str.offsetof == 86);
static assert(ShmVarSlot.read_only.offsetof == 87);
static assert(ShmVarSlot.seq.offsetof == 88);
static assert(ShmVarSlot.aux_u32.offsetof == 92);
static assert(ShmVarSlot.num_val.offsetof == 96);
static assert(ShmVarSlot.int_val.offsetof == 104);
static assert(ShmVarSlot.updated_ns.offsetof == 112);
static assert(ShmVarSlot.str_val.offsetof == 120);
static assert(ShmVarSlot.str_val.sizeof == 240);

/// Per-task RT telemetry slot (160 bytes, explicit 8-byte alignment).
align(8) struct ShmTaskSlot {
    char[48] task_name;            // 0..48
    uint active;                   // 48..52
    uint interval_ms;              // 52..56
    ulong cycle_count;             // 56..64
    double last_cycle_ms;          // 64..72
    double max_cycle_ms;           // 72..80
    ulong last_run_ns;             // 80..88
    int status_code;               // 88..92
    int os_tid;                    // 92..96
    double last_cycle_us;          // 96..104
    double max_cycle_us;           // 104..112
    double jitter_us;              // 112..120
    double max_jitter_us;          // 120..128
    ulong overrun_count;           // 128..136
    char[24] last_err;             // 136..160
}
alias MechTaskSlot = ShmTaskSlot;

static assert(ShmTaskSlot.sizeof == 160);
static assert(ShmTaskSlot.sizeof % 8 == 0);
static assert(ShmTaskSlot.task_name.offsetof == 0);
static assert(ShmTaskSlot.active.offsetof == 48);
static assert(ShmTaskSlot.cycle_count.offsetof == 56);
static assert(ShmTaskSlot.last_cycle_us.offsetof == 96);
static assert(ShmTaskSlot.max_cycle_us.offsetof == 104);
static assert(ShmTaskSlot.jitter_us.offsetof == 112);
static assert(ShmTaskSlot.max_jitter_us.offsetof == 120);
static assert(ShmTaskSlot.overrun_count.offsetof == 128);
static assert(ShmTaskSlot.last_err.offsetof == 136);

/// Per-machine live FSM / Interlock spotlight slot (256 bytes = 4 cache lines).
align(8) struct ShmFsmSpotlight {
    shared(uint) seq;              // 0..4     (seqlock: odd=writing, even=idle)
    uint active;                   // 4..8     (1 when machine active / spotlight populated)
    char[32] machine_name;         // 8..40
    char[32] state_name;           // 40..72
    int state_id;                  // 72..76
    uint mode;                     // 76..80   (0=IDLE, 1=RUNNING, 2=WAITING, 3=FAULT, 4=INHIBITED)
    uint dwell_ms;                 // 80..84
    uint timeout_ms;               // 84..88
    int blocker_slot_idx;          // 88..92   (-1 if none)
    ubyte compare_op;              // 92       (CMP_OP_*)
    ubyte[3] _pad0;                // 93..96
    double expected_val;           // 96..104
    double actual_val;             // 104..112
    uint fault_code;               // 112..116
    uint _pad1;                    // 116..120
    char[128] banner_text;         // 120..248 (plain-English live explanation)
    ubyte[8] reserved;             // 248..256
}

static assert(ShmFsmSpotlight.sizeof == 256);
static assert(ShmFsmSpotlight.sizeof % 64 == 0);
static assert(ShmFsmSpotlight.seq.offsetof == 0);
static assert(ShmFsmSpotlight.machine_name.offsetof == 8);
static assert(ShmFsmSpotlight.state_name.offsetof == 40);
static assert(ShmFsmSpotlight.state_id.offsetof == 72);
static assert(ShmFsmSpotlight.mode.offsetof == 76);
static assert(ShmFsmSpotlight.blocker_slot_idx.offsetof == 88);
static assert(ShmFsmSpotlight.compare_op.offsetof == 92);
static assert(ShmFsmSpotlight.expected_val.offsetof == 96);
static assert(ShmFsmSpotlight.actual_val.offsetof == 104);
static assert(ShmFsmSpotlight.fault_code.offsetof == 112);
static assert(ShmFsmSpotlight.banner_text.offsetof == 120);

/// Single lock-free flight-recorder ring entry (exact 64 bytes = 1 cache line).
align(8) struct ShmFlightEntry {
    ulong ts_ns;                   // 0..8
    ushort machine_idx;            // 8..10
    ushort event_kind;             // 10..12   (FLIGHT_EVT_*)
    int from_state;                // 12..16
    int to_state;                  // 16..20
    int trigger_slot_idx;          // 20..24
    uint fault_code;               // 24..28
    shared(uint) entry_seq;        // 28..32   (odd=writing, matching seq=valid)
    double trigger_val;            // 32..40
    char[24] label;                // 40..64
}

static assert(ShmFlightEntry.sizeof == 64);
static assert(ShmFlightEntry.ts_ns.offsetof == 0);
static assert(ShmFlightEntry.machine_idx.offsetof == 8);
static assert(ShmFlightEntry.event_kind.offsetof == 10);
static assert(ShmFlightEntry.from_state.offsetof == 12);
static assert(ShmFlightEntry.to_state.offsetof == 16);
static assert(ShmFlightEntry.trigger_slot_idx.offsetof == 20);
static assert(ShmFlightEntry.fault_code.offsetof == 24);
static assert(ShmFlightEntry.entry_seq.offsetof == 28);
static assert(ShmFlightEntry.trigger_val.offsetof == 32);
static assert(ShmFlightEntry.label.offsetof == 40);

/// Lock-free 256-event flight recorder ring buffer (16,448 bytes).
align(8) struct ShmFlightRing {
    shared(uint) head_seq;                        // 0..4   (monotonic event counter)
    ubyte[60] _pad0;                              // 4..64  (cache-line isolation)
    ShmFlightEntry[MECH_FLIGHT_RING_CAP] entries; // 64..16448 (256 x 64 B)
}

static assert(ShmFlightRing.sizeof == 16_448);
static assert(ShmFlightRing.sizeof % 64 == 0);
static assert(ShmFlightRing.head_seq.offsetof == 0);
static assert(ShmFlightRing.entries.offsetof == 64);

/// Lock-free 8-channel x 4096-sample 1 kHz oscilloscope block (131,264 bytes).
align(8) struct ShmMechScope {
    // Config cache lines (0..128, written by UI/API)
    shared(uint) cfg_gen;          // 0..4
    shared(uint) armed;            // 4..8     (1 = request arm/re-arm)
    uint trigger_mode;             // 8..12    (0=FREE_RUN, 1=NORMAL, 2=SINGLE)
    uint trigger_edge;             // 12..16   (0=RISING, 1=FALLING, 2=ABOVE, 3=BELOW, 4=ON_FAULT)
    int trigger_chan;              // 16..20   (0..7)
    uint pre_trigger_pct;          // 20..24   (10..90)
    double trigger_level;          // 24..32
    uint decimate;                 // 32..36   (1..100, default 1 = 1 kHz)
    uint _pad_cfg;                 // 36..40
    int[8] slot_indices;           // 40..72   (-1 = unused)
    ubyte[56] _pad_cfg_tail;       // 72..128

    // RT state cache line (128..192, written by RT scan)
    shared(uint) state;            // 128..132 (0=IDLE, 1=PREFILL, 2=ARMED, 3=POSTFILL, 4=CAPTURED)
    shared(uint) write_idx;        // 132..136 (0..4095)
    shared(uint) trig_idx;         // 136..140 (0..4095)
    uint post_remaining;           // 140..144
    ulong sample_count;            // 144..152
    ulong trig_ts_ns;              // 152..160
    ubyte[32] _pad_state_tail;     // 160..192

    // Waveform ring (192..131264, 8 channels x 4096 float32 samples = 131,072 B)
    float[MECH_SCOPE_SAMPLES][MECH_SCOPE_CHANNELS] samples;
}

static assert(ShmMechScope.sizeof == 131_264);
static assert(ShmMechScope.sizeof % 64 == 0);
static assert(ShmMechScope.cfg_gen.offsetof == 0);
static assert(ShmMechScope.trigger_level.offsetof == 24);
static assert(ShmMechScope.slot_indices.offsetof == 40);
static assert(ShmMechScope.state.offsetof == 128);
static assert(ShmMechScope.sample_count.offsetof == 144);
static assert(ShmMechScope.samples.offsetof == 192);
static assert(ShmMechScope.samples.sizeof == 131_072);

/// Complete `/dev/shm/mech_gvl` v3 shared memory image (1,637,632 bytes).
align(8) struct MechShmLayout {
    ShmHeader header;                                        // 0..1024
    ShmVarSlot[MECH_MAX_GLOBALS] globals;                    // 1024..1475584
    ShmTaskSlot[MECH_MAX_TASKS] tasks;                       // 1475584..1485824
    ShmFsmSpotlight[MECH_MAX_FSM_MACHINES] fsm_spotlights;   // 1485824..1489920
    ShmFlightRing flight_ring;                               // 1489920..1506368
    ShmMechScope mech_scope;                                 // 1506368..1637632
}
alias ShmLayout = MechShmLayout;
enum size_t MECH_SHM_TOTAL_BYTES = MechShmLayout.sizeof;

static assert(MechShmLayout.globals.offsetof == 1024);
static assert(MechShmLayout.tasks.offsetof == 1_475_584);
static assert(MechShmLayout.fsm_spotlights.offsetof == 1_485_824);
static assert(MechShmLayout.flight_ring.offsetof == 1_489_920);
static assert(MechShmLayout.mech_scope.offsetof == 1_506_368);
static assert(MECH_SHM_TOTAL_BYTES == 1_637_632);
static assert(MECH_SHM_TOTAL_BYTES % 64 == 0);

// ============================================================================
// Lock-Free Seqlock v3 Primitives (@nogc nothrow)
// ============================================================================

void shmCopyFixedStr(size_t N)(ref char[N] dst, const(char)[] src) nothrow @nogc {
    size_t len = src.length < (N - 1) ? src.length : (N - 1);
    if (len > 0) {
        memcpy(dst.ptr, src.ptr, len);
    }
    memset(dst.ptr + len, 0, N - len);
}

bool shmAsciiEqualsCI(const(char)[] a, const(char)[] b) nothrow @nogc {
    if (a.length != b.length) return false;
    foreach (i; 0 .. a.length) {
        char x = a[i];
        char y = b[i];
        if (x >= 'a' && x <= 'z') x = cast(char)(x - 32);
        if (y >= 'a' && y <= 'z') y = cast(char)(y - 32);
        if (x != y) return false;
    }
    return true;
}

const(char)[] shmFixedCStrSlice(size_t N)(const ref char[N] buf) nothrow @nogc {
    size_t len = 0;
    while (len < N && buf[len] != 0) len++;
    return buf[0 .. len];
}

uint shmReadSlotAuxU32(const(ShmVarSlot)* slot) nothrow @nogc {
    if (slot is null) return 0U;
    return atomicLoad!(MemoryOrder.acq)(slot.aux_u32);
}

void shmWriteSlotAuxU32(ShmVarSlot* slot, uint val) nothrow @nogc {
    if (slot is null) return;
    atomicStore!(MemoryOrder.rel)(slot.aux_u32, val);
}

/// Stamp canonical GVL v3 header metadata (`version_`, `total_bytes`, `slot_bytes`, then release-fenced `magic`).
void shmStampHeaderMetadata(ShmHeader* hdr) nothrow @nogc {
    if (hdr is null) return;
    volatileStore(&hdr.version_, SHM_GVL_VERSION);
    volatileStore(&hdr.total_bytes, cast(uint)MECH_SHM_TOTAL_BYTES);
    volatileStore(&hdr.slot_bytes, cast(uint)ShmVarSlot.sizeof);
    atomicFence!(MemoryOrder.rel)();
    volatileStore(&hdr.magic, MECH_SHM_MAGIC);
    atomicFence!(MemoryOrder.seq)();
}

/// Validate SHM header invariants (`magic`, `version_`, `total_bytes`, `slot_bytes`, `num_globals`).
/// When `strictSizes == true` (default for `mmap` attach), `total_bytes` and `slot_bytes` must be non-zero exact matches.
ShmReadStatus shmValidateHeader(
    const(ShmHeader)* hdr,
    size_t mappedBytes = MECH_SHM_TOTAL_BYTES,
    bool strictSizes = true
) nothrow @nogc {
    if (hdr is null || mappedBytes < MECH_SHM_TOTAL_BYTES) {
        return ShmReadStatus.badHeader;
    }
    const uint magic = volatileLoad(cast(uint*)&hdr.magic);
    atomicFence!(MemoryOrder.acq)();
    const uint ver   = volatileLoad(cast(uint*)&hdr.version_);
    const uint totB  = volatileLoad(cast(uint*)&hdr.total_bytes);
    const uint slotB = volatileLoad(cast(uint*)&hdr.slot_bytes);
    const uint ng    = atomicLoad!(MemoryOrder.acq)(hdr.num_globals);

    if (magic != MECH_SHM_MAGIC || ver != SHM_GVL_VERSION || ng > MECH_MAX_GLOBALS) {
        return ShmReadStatus.badHeader;
    }
    if (strictSizes) {
        if (totB != cast(uint)MECH_SHM_TOTAL_BYTES || slotB != cast(uint)ShmVarSlot.sizeof) {
            return ShmReadStatus.badHeader;
        }
    } else {
        if ((totB != 0U && totB != cast(uint)MECH_SHM_TOTAL_BYTES) ||
            (slotB != 0U && slotB != cast(uint)ShmVarSlot.sizeof)) {
            return ShmReadStatus.badHeader;
        }
    }
    return ShmReadStatus.ok;
}

/// Validate a mapped `/dev/shm/mech_gvl` base pointer and byte length on process attach.
ShmReadStatus shmValidateAttach(
    const(void)* basePtr,
    size_t mappedBytes,
    bool strictSizes = true
) nothrow @nogc {
    if (basePtr is null || (cast(size_t)basePtr & 7U) != 0U) {
        return ShmReadStatus.badHeader;
    }
    return shmValidateHeader(cast(const(ShmHeader)*)basePtr, mappedBytes, strictSizes);
}

/// Acquire per-slot atomic writer lock (`cas` -> 1,024 `pause()` spins -> 10 us `nanosleep` yield).
/// Never force-steals from a preempted live writer; recovers only if a dead writer stalls > 50 ms.
enum ulong SHM_DEAD_WRITER_RECOVERY_NS     = 50_000_000UL;
/// Bounded reader timeout when `seq` stays frozen on an odd number (`250 us`, zero `nanosleep` stalls).
enum ulong SHM_DEAD_WRITER_READ_TIMEOUT_NS = 250_000UL;
enum uint  SHM_READ_MAX_ATTEMPTS           = 8_192U;
private enum uint SHM_ODD_TIME_CHECK_MASK  = 63U;
private enum uint SHM_ODD_HARD_SPIN_CAP    = 262_144U;

void shmBeginSlotWrite(ShmVarSlot* slot) nothrow @nogc {
    if (slot is null) return;
    if (!cas(&slot.write_lock, cast(ubyte)0, cast(ubyte)1)) {
        bool acquired = false;
        for (uint s = 0; s < 1024U; ++s) {
            pause();
            if (cas(&slot.write_lock, cast(ubyte)0, cast(ubyte)1)) {
                acquired = true;
                break;
            }
        }
        if (!acquired) {
            const ulong t0 = shmMonotonicNs();
            uint sleepIters = 0;
            while (!cas(&slot.write_lock, cast(ubyte)0, cast(ubyte)1)) {
                shmSleep10Us();
                sleepIters++;
                const ulong nowNs = shmMonotonicNs();
                const bool deadTimedOut = (t0 != 0UL && nowNs > t0)
                    ? ((nowNs - t0) >= SHM_DEAD_WRITER_RECOVERY_NS)
                    : (sleepIters >= 5000U);
                if (deadTimedOut) {
                    atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)1);
                    uint curStuck = atomicLoad!(MemoryOrder.acq)(slot.seq);
                    if ((curStuck & 1U) != 0) {
                        atomicStore!(MemoryOrder.rel)(slot.seq, cast(uint)(curStuck + 1U));
                    }
                    break;
                }
            }
        }
    }
    // Unsigned wraparound safety: 0xFFFF_FFFE (even) + 1 -> 0xFFFF_FFFF (odd); + 1 -> 0x0000_0000 (even).
    uint cur = atomicLoad!(MemoryOrder.acq)(slot.seq);
    uint odd = (cur & 1U) != 0 ? cur : cast(uint)(cur + 1U);
    atomicStore!(MemoryOrder.rel)(slot.seq, odd);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) {
        asm nothrow @nogc { "" : : : "memory"; }
    }
}

/// Advance `seq` to even and release per-slot atomic writer lock with release semantics.
void shmEndSlotWrite(ShmVarSlot* slot) nothrow @nogc {
    if (slot is null) return;
    version (LDC) {
        asm nothrow @nogc { "" : : : "memory"; }
    }
    atomicFence!(MemoryOrder.rel)();
    uint cur = atomicLoad!(MemoryOrder.acq)(slot.seq);
    uint even = (cur & 1U) != 0 ? cast(uint)(cur + 1U) : cast(uint)(cur + 2U);
    atomicStore!(MemoryOrder.rel)(slot.seq, even);
    atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)0);
}

/// Fence a slot left in an odd sequence by a `SIGKILL`ed writer after latching safe-zero state.
/// Marks `quality = GVL_QUALITY_FAULT`, restores even `seq` parity, and clears `write_lock`.
void shmFenceDeadWriterSlot(ShmVarSlot* slot, ulong nowNs = 0UL) nothrow @nogc {
    if (slot is null) return;
    volatileStore(&slot.quality, GVL_QUALITY_FAULT);
    if (nowNs != 0UL) {
        volatileStore(&slot.updated_ns, nowNs);
    }
    version (LDC) {
        asm nothrow @nogc { "" : : : "memory"; }
    }
    atomicFence!(MemoryOrder.rel)();
    uint cur = atomicLoad!(MemoryOrder.acq)(slot.seq);
    if ((cur & 1U) != 0) {
        atomicStore!(MemoryOrder.rel)(slot.seq, cast(uint)(cur + 1U));
    }
    atomicStore!(MemoryOrder.rel)(slot.write_lock, cast(ubyte)0);
}

void shmVolatileStoreDouble(double* p, double v) nothrow @nogc {
    ulong bits = *cast(const(ulong)*)&v;
    volatileStore(cast(ulong*)p, bits);
}

void shmVolatileStoreLong(long* p, long v) nothrow @nogc {
    volatileStore(cast(ulong*)p, cast(ulong)v);
}

void shmVolatileStoreInt(int* p, int v) nothrow @nogc {
    volatileStore(cast(uint*)p, cast(uint)v);
}

private double shmVolatileLoadDouble(const(double)* p) nothrow @nogc {
    ulong bits = volatileLoad(cast(ulong*)p);
    return *cast(double*)&bits;
}

private long shmVolatileLoadLong(const(long)* p) nothrow @nogc {
    return cast(long)volatileLoad(cast(ulong*)p);
}

private void shmVolatileCopyStr240(const(ShmVarSlot)* slot, ref ulong[30] wordsOut) nothrow @nogc {
    const(ulong)* srcWords = cast(const(ulong)*)slot.str_val.ptr;
    foreach (w; 0 .. 30) {
        wordsOut[w] = volatileLoad(cast(ulong*)(srcWords + w));
    }
}

/// Tracks reader spins on an odd sequence value to distinguish active contention from a `SIGKILL`ed writer.
private struct ShmOddSpinTracker {
    uint  stuckSeq         = 0;
    uint  sameOddSpins     = 0;
    ulong firstOddNs       = 0;
    ulong initialUpdatedNs = 0;

    /// Returns `true` if `s1` remained frozen on the exact same odd value past `timeoutNs` with zero progress.
    bool observeOdd(
        uint s1,
        const(ulong)* updatedNsPtr,
        ulong timeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
    ) nothrow @nogc {
        if (sameOddSpins == 0U || s1 != stuckSeq) {
            stuckSeq         = s1;
            sameOddSpins     = 1U;
            firstOddNs       = (timeoutNs == 0UL) ? 1UL : 0UL;
            initialUpdatedNs = (updatedNsPtr !is null) ? volatileLoad(cast(ulong*)updatedNsPtr) : 0UL;
            pause();
            return timeoutNs == 0UL;
        }
        sameOddSpins++;
        pause();
        if ((sameOddSpins & 255U) == 0U) {
            // Cooperative yield (~200 ns, never nanosleep) lets a same-core preempted writer finish.
            sched_yield();
        }
        if ((sameOddSpins & SHM_ODD_TIME_CHECK_MASK) == 0U) {
            const ulong curUpd = (updatedNsPtr !is null) ? volatileLoad(cast(ulong*)updatedNsPtr) : 0UL;
            if (curUpd != initialUpdatedNs) {
                initialUpdatedNs = curUpd;
                firstOddNs       = shmMonotonicNs();
                return false;
            }
            const ulong nowNs = shmMonotonicNs();
            if (firstOddNs == 0UL) {
                firstOddNs = nowNs;
            } else if (nowNs > firstOddNs && (nowNs - firstOddNs) >= timeoutNs) {
                return true;
            }
        }
        return sameOddSpins >= SHM_ODD_HARD_SPIN_CAP;
    }

    void resetEven() nothrow @nogc {
        sameOddSpins = 0U;
        firstOddNs   = 0UL;
    }
}

ShmReadStatus shmReadSlotFloatEx(
    const(ShmVarSlot)* slot,
    out double valOut,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    valOut = 0.0;
    if (slot is null) return ShmReadStatus.badHeader;
    ShmOddSpinTracker oddTracker;
    uint transitions = 0U;
    while (transitions < SHM_READ_MAX_ATTEMPTS) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) {
            const uint prevOdd = oddTracker.stuckSeq;
            const bool hadOdd  = oddTracker.sameOddSpins > 0U;
            if (oddTracker.observeOdd(s1, &slot.updated_ns, deadWriterTimeoutNs)) {
                valOut = 0.0;
                return ShmReadStatus.deadWriterOddSeq;
            }
            if (!hadOdd || s1 != prevOdd) transitions++;
            continue;
        }
        oddTracker.resetEven();
        const double v = shmVolatileLoadDouble(&slot.num_val);
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            valOut = v;
            return ShmReadStatus.ok;
        }
        transitions++;
        pause();
    }
    valOut = 0.0;
    return ShmReadStatus.retryExhausted;
}

bool shmTryReadSlotFloat(const(ShmVarSlot)* slot, out double valOut) nothrow @nogc {
    return shmReadSlotFloatEx(slot, valOut) == ShmReadStatus.ok;
}

double shmReadSlotFloat(const(ShmVarSlot)* slot) nothrow @nogc {
    double v = 0.0;
    return (shmReadSlotFloatEx(slot, v) == ShmReadStatus.ok) ? v : 0.0;
}

ShmReadStatus shmReadSlotIntEx(
    const(ShmVarSlot)* slot,
    out long valOut,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    valOut = 0;
    if (slot is null) return ShmReadStatus.badHeader;
    ShmOddSpinTracker oddTracker;
    uint transitions = 0U;
    while (transitions < SHM_READ_MAX_ATTEMPTS) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) {
            const uint prevOdd = oddTracker.stuckSeq;
            const bool hadOdd  = oddTracker.sameOddSpins > 0U;
            if (oddTracker.observeOdd(s1, &slot.updated_ns, deadWriterTimeoutNs)) {
                valOut = 0;
                return ShmReadStatus.deadWriterOddSeq;
            }
            if (!hadOdd || s1 != prevOdd) transitions++;
            continue;
        }
        oddTracker.resetEven();
        const long v = shmVolatileLoadLong(&slot.int_val);
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            valOut = v;
            return ShmReadStatus.ok;
        }
        transitions++;
        pause();
    }
    valOut = 0;
    return ShmReadStatus.retryExhausted;
}

bool shmTryReadSlotInt(const(ShmVarSlot)* slot, out long valOut) nothrow @nogc {
    return shmReadSlotIntEx(slot, valOut) == ShmReadStatus.ok;
}

long shmReadSlotInt(const(ShmVarSlot)* slot) nothrow @nogc {
    long v = 0;
    return (shmReadSlotIntEx(slot, v) == ShmReadStatus.ok) ? v : 0;
}

ShmReadStatus shmReadSlotBoolEx(
    const(ShmVarSlot)* slot,
    out int valOut,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    long iv = 0;
    const ShmReadStatus st = shmReadSlotIntEx(slot, iv, deadWriterTimeoutNs);
    if (st != ShmReadStatus.ok) {
        valOut = 0;
        return st;
    }
    valOut = (iv != 0) ? 1 : 0;
    return ShmReadStatus.ok;
}

bool shmTryReadSlotBool(const(ShmVarSlot)* slot, out int valOut) nothrow @nogc {
    return shmReadSlotBoolEx(slot, valOut) == ShmReadStatus.ok;
}

int shmReadSlotBool(const(ShmVarSlot)* slot) nothrow @nogc {
    int bv = 0;
    return (shmReadSlotBoolEx(slot, bv) == ShmReadStatus.ok) ? bv : 0;
}

ShmReadStatus shmReadSlotStrEx(
    const(ShmVarSlot)* slot,
    char* dst,
    size_t dstCap,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    if (dst is null || dstCap == 0) return ShmReadStatus.badHeader;
    dst[0] = 0;
    if (slot is null) return ShmReadStatus.badHeader;
    size_t copyMax = dstCap - 1;
    if (copyMax > slot.str_val.length) copyMax = slot.str_val.length;
    ulong[30] tmpWords = void;
    ShmOddSpinTracker oddTracker;
    uint transitions = 0U;
    while (transitions < SHM_READ_MAX_ATTEMPTS) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) {
            const uint prevOdd = oddTracker.stuckSeq;
            const bool hadOdd  = oddTracker.sameOddSpins > 0U;
            if (oddTracker.observeOdd(s1, &slot.updated_ns, deadWriterTimeoutNs)) {
                memset(dst, 0, copyMax + 1);
                return ShmReadStatus.deadWriterOddSeq;
            }
            if (!hadOdd || s1 != prevOdd) transitions++;
            continue;
        }
        oddTracker.resetEven();
        shmVolatileCopyStr240(slot, tmpWords);
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            memcpy(dst, tmpWords.ptr, copyMax);
            dst[copyMax] = 0;
            return ShmReadStatus.ok;
        }
        transitions++;
        pause();
    }
    memset(dst, 0, copyMax + 1);
    return ShmReadStatus.retryExhausted;
}

bool shmTryReadSlotStr(const(ShmVarSlot)* slot, char* dst, size_t dstCap) nothrow @nogc {
    return shmReadSlotStrEx(slot, dst, dstCap) == ShmReadStatus.ok;
}

void shmReadSlotStr(const(ShmVarSlot)* slot, char* dst, size_t dstCap) nothrow @nogc {
    shmReadSlotStrEx(slot, dst, dstCap);
}

/// Consistent snapshot of numeric + string payload with explicit `ShmReadStatus` outcome.
ShmReadStatus shmReadSlotSnapshotEx(
    const(ShmVarSlot)* slot,
    out double numOut,
    out long intOut,
    ref char[240] strOut,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    numOut = 0.0;
    intOut = 0;
    memset(strOut.ptr, 0, strOut.sizeof);
    if (slot is null) return ShmReadStatus.badHeader;
    ulong[30] tmpWords = void;
    ShmOddSpinTracker oddTracker;
    uint transitions = 0U;
    while (transitions < SHM_READ_MAX_ATTEMPTS) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1U) != 0U) {
            const uint prevOdd = oddTracker.stuckSeq;
            const bool hadOdd  = oddTracker.sameOddSpins > 0U;
            if (oddTracker.observeOdd(s1, &slot.updated_ns, deadWriterTimeoutNs)) {
                numOut = 0.0;
                intOut = 0;
                memset(strOut.ptr, 0, strOut.sizeof);
                return ShmReadStatus.deadWriterOddSeq;
            }
            if (!hadOdd || s1 != prevOdd) transitions++;
            continue;
        }
        oddTracker.resetEven();
        const double nv = shmVolatileLoadDouble(&slot.num_val);
        const long   iv = shmVolatileLoadLong(&slot.int_val);
        shmVolatileCopyStr240(slot, tmpWords);
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) {
            numOut = nv;
            intOut = iv;
            memcpy(strOut.ptr, tmpWords.ptr, 240);
            strOut[239] = 0;
            return ShmReadStatus.ok;
        }
        transitions++;
        pause();
    }
    numOut = 0.0;
    intOut = 0;
    memset(strOut.ptr, 0, strOut.sizeof);
    return ShmReadStatus.retryExhausted;
}

/// Header-validated slot snapshot reader returning `badHeader` if header or `slotIdx` is invalid.
ShmReadStatus shmReadGlobalSnapshotEx(
    const(MechShmLayout)* shm,
    size_t slotIdx,
    out double numOut,
    out long intOut,
    ref char[240] strOut,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    numOut = 0.0;
    intOut = 0;
    memset(strOut.ptr, 0, strOut.sizeof);
    if (shm is null) return ShmReadStatus.badHeader;
    const ShmReadStatus hst = shmValidateHeader(&shm.header, MECH_SHM_TOTAL_BYTES, false);
    if (hst != ShmReadStatus.ok) return hst;
    const uint ng = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (slotIdx >= ng || slotIdx >= MECH_MAX_GLOBALS) return ShmReadStatus.badHeader;
    return shmReadSlotSnapshotEx(&shm.globals[slotIdx], numOut, intOut, strOut, deadWriterTimeoutNs);
}

bool shmTryReadSlotSnapshot(const(ShmVarSlot)* slot, out double numOut, out long intOut, ref char[240] strOut) nothrow @nogc {
    return shmReadSlotSnapshotEx(slot, numOut, intOut, strOut) == ShmReadStatus.ok;
}

void shmReadSlotSnapshot(const(ShmVarSlot)* slot, out double numOut, out long intOut, ref char[240] strOut) nothrow @nogc {
    shmReadSlotSnapshotEx(slot, numOut, intOut, strOut);
}

/// Non-shared snapshot struct for reading `ShmFsmSpotlight` cleanly via seqlock.
struct FsmSpotlightSnapshot {
    uint active;
    char[32] machine_name = 0;
    char[32] state_name   = 0;
    int state_id;
    uint mode;
    uint dwell_ms;
    uint timeout_ms;
    int blocker_slot_idx  = -1;
    ubyte compare_op;
    double expected_val   = 0.0;
    double actual_val     = 0.0;
    uint fault_code;
    char[128] banner_text = 0;
}

/// Publish `FsmSpotlightSnapshot` into `ShmFsmSpotlight` using single-writer seqlock.
void shmWriteFsmSpotlight(ShmFsmSpotlight* dst, const ref FsmSpotlightSnapshot snap) nothrow @nogc {
    if (dst is null) return;
    uint cur = atomicLoad!(MemoryOrder.acq)(dst.seq);
    uint odd = (cur & 1U) != 0 ? cur : cast(uint)(cur + 1U);
    atomicStore!(MemoryOrder.rel)(dst.seq, odd);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }

    volatileStore(&dst.active,              snap.active);
    memcpy(dst.machine_name.ptr,            snap.machine_name.ptr, 32);
    memcpy(dst.state_name.ptr,              snap.state_name.ptr,   32);
    shmVolatileStoreInt(&dst.state_id,      snap.state_id);
    volatileStore(&dst.mode,                snap.mode);
    volatileStore(&dst.dwell_ms,            snap.dwell_ms);
    volatileStore(&dst.timeout_ms,          snap.timeout_ms);
    shmVolatileStoreInt(&dst.blocker_slot_idx, snap.blocker_slot_idx);
    volatileStore(&dst.compare_op,          snap.compare_op);
    shmVolatileStoreDouble(&dst.expected_val, snap.expected_val);
    shmVolatileStoreDouble(&dst.actual_val,   snap.actual_val);
    volatileStore(&dst.fault_code,          snap.fault_code);
    memcpy(dst.banner_text.ptr,             snap.banner_text.ptr,  128);

    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(dst.seq, cast(uint)(odd + 1U));
}

/// Tear-free seqlock read of `ShmFsmSpotlight` with bounded dead-writer timeout.
ShmReadStatus shmReadFsmSpotlightEx(
    const(ShmFsmSpotlight)* src,
    out FsmSpotlightSnapshot outSnap,
    ulong deadWriterTimeoutNs = SHM_DEAD_WRITER_READ_TIMEOUT_NS
) nothrow @nogc {
    outSnap = FsmSpotlightSnapshot.init;
    if (src is null) return ShmReadStatus.badHeader;
    ulong[31] rawWords = void; // bytes 4..252 (248 bytes = 31 x 8B)
    ShmOddSpinTracker oddTracker;
    uint transitions = 0U;
    while (transitions < SHM_READ_MAX_ATTEMPTS) {
        const uint s1 = atomicLoad!(MemoryOrder.acq)(src.seq);
        if ((s1 & 1U) != 0U) {
            const uint prevOdd = oddTracker.stuckSeq;
            const bool hadOdd  = oddTracker.sameOddSpins > 0U;
            if (oddTracker.observeOdd(s1, null, deadWriterTimeoutNs)) {
                outSnap = FsmSpotlightSnapshot.init;
                return ShmReadStatus.deadWriterOddSeq;
            }
            if (!hadOdd || s1 != prevOdd) transitions++;
            continue;
        }
        oddTracker.resetEven();
        const uint act = volatileLoad(cast(uint*)&src.active);
        const(ulong)* wp = cast(const(ulong)*)(cast(const(ubyte)*)src + 8);
        foreach (k; 0 .. 30) {
            rawWords[k] = volatileLoad(cast(ulong*)(wp + k));
        }
        version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
        atomicFence!(MemoryOrder.acq)();
        const uint s2 = atomicLoad!(MemoryOrder.acq)(src.seq);
        if (s1 == s2) {
            outSnap.active = act;
            const(ubyte)* bp = cast(const(ubyte)*)rawWords.ptr;
            memcpy(outSnap.machine_name.ptr, bp + 0,   32);
            memcpy(outSnap.state_name.ptr,   bp + 32,  32);
            outSnap.state_id         = *cast(const(int)*)(bp + 64);
            outSnap.mode             = *cast(const(uint)*)(bp + 68);
            outSnap.dwell_ms         = *cast(const(uint)*)(bp + 72);
            outSnap.timeout_ms       = *cast(const(uint)*)(bp + 76);
            outSnap.blocker_slot_idx = *cast(const(int)*)(bp + 80);
            outSnap.compare_op       = *(bp + 84);
            outSnap.expected_val     = *cast(const(double)*)(bp + 88);
            outSnap.actual_val       = *cast(const(double)*)(bp + 96);
            outSnap.fault_code       = *cast(const(uint)*)(bp + 104);
            memcpy(outSnap.banner_text.ptr,  bp + 112, 128);
            outSnap.machine_name[31] = 0;
            outSnap.state_name[31]   = 0;
            outSnap.banner_text[127] = 0;
            return ShmReadStatus.ok;
        }
        transitions++;
        pause();
    }
    outSnap = FsmSpotlightSnapshot.init;
    return ShmReadStatus.retryExhausted;
}

bool shmReadFsmSpotlight(const(ShmFsmSpotlight)* src, out FsmSpotlightSnapshot outSnap) nothrow @nogc {
    return shmReadFsmSpotlightEx(src, outSnap) == ShmReadStatus.ok;
}

/// Non-shared snapshot of a `ShmFlightEntry`.
struct FlightEntrySnapshot {
    uint seq;
    ulong ts_ns;
    ushort machine_idx;
    ushort event_kind;
    int from_state;
    int to_state;
    int trigger_slot_idx;
    uint fault_code;
    double trigger_val = 0.0;
    char[24] label     = 0;
}

/// Lock-free append to `ShmFlightRing` (safe across RT scan + sim mode toggle).
uint shmPushFlightEvent(
    ShmFlightRing* ring,
    ulong tsNs,
    ushort machineIdx,
    ushort eventKind,
    int fromState,
    int toState,
    int triggerSlotIdx,
    uint faultCode,
    double triggerVal,
    const(char)[] labelStr
) nothrow @nogc {
    if (ring is null) return 0U;
    uint seqNum = atomicOp!"+="(ring.head_seq, 1U); // 1-based monotonic sequence
    if (seqNum == 0U) {
        seqNum = atomicOp!"+="(ring.head_seq, 1U);
    }
    size_t idx = cast(size_t)((seqNum - 1U) & (MECH_FLIGHT_RING_CAP - 1U));
    ShmFlightEntry* dst = &ring.entries[idx];

    // Mark odd in-progress token, write fields, publish even token
    uint oddTok  = (seqNum << 1) | 1U;
    uint evenTok = (seqNum << 1);
    atomicStore!(MemoryOrder.rel)(dst.entry_seq, oddTok);
    atomicFence!(MemoryOrder.seq)();
    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }

    volatileStore(&dst.ts_ns,                  tsNs);
    volatileStore(&dst.machine_idx,            machineIdx);
    volatileStore(&dst.event_kind,             eventKind);
    shmVolatileStoreInt(&dst.from_state,       fromState);
    shmVolatileStoreInt(&dst.to_state,         toState);
    shmVolatileStoreInt(&dst.trigger_slot_idx, triggerSlotIdx);
    volatileStore(&dst.fault_code,             faultCode);
    shmVolatileStoreDouble(&dst.trigger_val,   triggerVal);
    shmCopyFixedStr(dst.label, labelStr);

    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    atomicFence!(MemoryOrder.rel)();
    atomicStore!(MemoryOrder.rel)(dst.entry_seq, evenTok);
    return seqNum;
}

/// Read flight event for 1-based `seqNum` if still resident in the 256-slot ring (unsigned wraparound safe).
bool shmReadFlightEntry(const(ShmFlightRing)* ring, uint seqNum, out FlightEntrySnapshot outEv) nothrow @nogc {
    outEv = FlightEntrySnapshot.init;
    if (ring is null || seqNum == 0U) return false;
    uint head = atomicLoad!(MemoryOrder.acq)(ring.head_seq);
    if (cast(uint)(head - seqNum) >= MECH_FLIGHT_RING_CAP) return false;

    size_t idx = cast(size_t)((seqNum - 1U) & (MECH_FLIGHT_RING_CAP - 1U));
    const(ShmFlightEntry)* src = &ring.entries[idx];
    uint expectedTok = (seqNum << 1);

    uint t1 = atomicLoad!(MemoryOrder.acq)(src.entry_seq);
    if (t1 != expectedTok) return false;

    outEv.seq              = seqNum;
    outEv.ts_ns            = volatileLoad(cast(ulong*)&src.ts_ns);
    outEv.machine_idx      = volatileLoad(cast(ushort*)&src.machine_idx);
    outEv.event_kind       = volatileLoad(cast(ushort*)&src.event_kind);
    outEv.from_state       = cast(int)volatileLoad(cast(uint*)&src.from_state);
    outEv.to_state         = cast(int)volatileLoad(cast(uint*)&src.to_state);
    outEv.trigger_slot_idx = cast(int)volatileLoad(cast(uint*)&src.trigger_slot_idx);
    outEv.fault_code       = volatileLoad(cast(uint*)&src.fault_code);
    outEv.trigger_val      = shmVolatileLoadDouble(&src.trigger_val);
    const(ulong)* lp = cast(const(ulong)*)src.label.ptr;
    ulong[3] lwords = void;
    foreach (w; 0 .. 3) lwords[w] = volatileLoad(cast(ulong*)(lp + w));
    memcpy(outEv.label.ptr, lwords.ptr, 24);
    outEv.label[23] = 0;

    version (LDC) { asm nothrow @nogc { "" : : : "memory"; } }
    atomicFence!(MemoryOrder.acq)();
    uint t2 = atomicLoad!(MemoryOrder.acq)(src.entry_seq);
    return t2 == expectedTok;
}

/// Lock-free cross-process lookup accepting `"name"`, `"FAMILY.name"`, or `"g.family.name"`.
int shmFindSlotBySlice(const(MechShmLayout)* shm, const(char)[] q, bool allowGeneralFallback = true) nothrow @nogc {
    if (shm is null || q.length == 0 || q.length >= 160) return -1;
    if (shmValidateHeader(&shm.header, MECH_SHM_TOTAL_BYTES, false) != ShmReadStatus.ok) return -1;
    uint count = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
    if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;

    while (q.length > 0 && (q[0] == ' ' || q[0] == '\t')) q = q[1 .. $];
    if (q.length > 2 && (q[0] == 'g' || q[0] == 'G') && q[1] == '.') q = q[2 .. $];
    foreach (i; 0 .. q.length) {
        if (q[i] == ' ' || q[i] == '(' || q[i] == '\t') {
            q = q[0 .. i];
            break;
        }
    }
    ptrdiff_t dot = -1;
    foreach (i; 0 .. q.length) {
        if (q[i] == '.') { dot = cast(ptrdiff_t)i; break; }
    }
    const(char)[] fam = (dot > 0) ? q[0 .. cast(size_t)dot] : null;
    const(char)[] nm  = (dot > 0) ? q[cast(size_t)dot + 1 .. $] : q;
    if (nm.length == 0 || nm.length >= 48) return -1;

    int famHit = -1;
    int firstHit = -1;
    int generalHit = -1;
    int hits = 0;
    int ciFamHit = -1;
    int ciFirstHit = -1;
    int ciGeneralHit = -1;
    int ciHits = 0;

    for (uint i = 0; i < count; i++) {
        const(char)[] sn = shmFixedCStrSlice(shm.globals[i].name);
        if (sn.length == 0) continue;
        bool exactName = (sn.length == nm.length && strncmp(sn.ptr, nm.ptr, nm.length) == 0);
        bool ciName = exactName || shmAsciiEqualsCI(sn, nm);
        if (!ciName) continue;

        const(char)[] mf = shmFixedCStrSlice(shm.globals[i].family);
        bool isGeneral = (mf.length == 0 || shmAsciiEqualsCI(mf, "GENERAL"));
        bool famMatches = (fam !is null) && (shmAsciiEqualsCI(mf, fam) || (isGeneral && shmAsciiEqualsCI(fam, "GENERAL")));

        if (exactName) {
            if (famMatches && famHit < 0) famHit = cast(int)i;
            hits++;
            if (firstHit < 0) firstHit = cast(int)i;
            if (isGeneral && generalHit < 0) generalHit = cast(int)i;
        }
        if (famMatches && ciFamHit < 0) ciFamHit = cast(int)i;
        ciHits++;
        if (ciFirstHit < 0) ciFirstHit = cast(int)i;
        if (isGeneral && ciGeneralHit < 0) ciGeneralHit = cast(int)i;
    }

    if (fam !is null) {
        if (famHit >= 0) return famHit;
        if (ciFamHit >= 0) return ciFamHit;
        if (allowGeneralFallback && ciHits == 1) {
            if (generalHit >= 0) return generalHit;
            return ciGeneralHit;
        }
        return -1;
    }
    if (ciHits == 1) return (hits == 1) ? firstHit : ciFirstHit;
    return (generalHit >= 0) ? generalHit : ciGeneralHit;
}

/// Disciplined sidecar seqlock write respecting `slot.forced` and updating `quality` + `updated_ns`.
bool shmWriteSidecarSlot(
    MechShmLayout* shm,
    const(char)[] tagRef,
    double numVal,
    long intVal,
    const(char)* cStrVal,
    ulong nowNs,
    ubyte quality = GVL_QUALITY_GOOD
) nothrow @nogc {
    int idx = shmFindSlotBySlice(shm, tagRef, true);
    if (idx < 0 && tagRef.length < 48 && shm !is null &&
        shmValidateHeader(&shm.header, MECH_SHM_TOTAL_BYTES, false) == ShmReadStatus.ok) {
        uint count = atomicLoad!(MemoryOrder.acq)(shm.header.num_globals);
        if (count > MECH_MAX_GLOBALS) count = MECH_MAX_GLOBALS;
        for (uint i = 0; i < count; ++i) {
            const(char)[] sn = shmFixedCStrSlice(shm.globals[i].name);
            if (shmAsciiEqualsCI(sn, tagRef)) {
                idx = cast(int)i;
                break;
            }
        }
    }
    if (idx < 0) return false;
    ShmVarSlot* slot = &shm.globals[idx];
    if (atomicLoad!(MemoryOrder.acq)(slot.forced) != 0) {
        return false; // Never override operator-forced GVL slot
    }

    shmBeginSlotWrite(slot);
    volatileStore(&slot.quality,       quality);
    volatileStore(&slot.dirty,         cast(ubyte)1);
    volatileStore(&slot.updated_ns,    nowNs);
    shmVolatileStoreDouble(&slot.num_val, numVal);
    shmVolatileStoreLong(&slot.int_val,   intVal);
    if (cStrVal !is null) {
        memset(slot.str_val.ptr, 0, slot.str_val.sizeof);
        size_t sl = strlen(cStrVal);
        if (sl > 239) sl = 239;
        if (sl > 0) memcpy(slot.str_val.ptr, cStrVal, sl);
    }
    shmEndSlotWrite(slot);
    return true;
}

/// Evaluate whether a sidecar heartbeat slot is fresh within `leaseTimeoutNs`.
/// Returns `false` immediately if SHM header is invalid, writer is dead (`deadWriterOddSeq`), or `quality != GOOD`.
bool shmIsSidecarLeaseFresh(
    const(MechShmLayout)* shm,
    const(char)[] heartbeatTag,
    ulong nowNs,
    ulong leaseTimeoutNs = COM_DEFAULT_LEASE_TIMEOUT_NS
) nothrow @nogc {
    int idx = shmFindSlotBySlice(shm, heartbeatTag, true);
    if (idx < 0) return false;
    const(ShmVarSlot)* slot = &shm.globals[idx];
    long hbDummy = 0;
    if (shmReadSlotIntEx(slot, hbDummy) != ShmReadStatus.ok) return false;
    if (volatileLoad(cast(ubyte*)&slot.quality) != GVL_QUALITY_GOOD) return false;
    ulong ts = volatileLoad(cast(ulong*)&slot.updated_ns);
    if (ts == 0 || nowNs < ts) return false;
    return (nowNs - ts) <= leaseTimeoutNs;
}
