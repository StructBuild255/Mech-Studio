module mech.abi.intercom;

import core.stdc.math : sqrtf;
import core.stdc.string : memcpy, memset, strlen;

version (LittleEndian) {} else {
    static assert(false, "Mech-ABI intercom wire protocol requires a little-endian target (x86_64 / aarch64).");
}

// ============================================================================
// Canonical UDP :51999 Hub-and-Spoke Intercom Wire Contract
// ============================================================================
enum ushort INTERCOM_UDP_PORT = 51999;
enum ushort INTERCOM_MAGIC    = 0x4150; // 'AP'
enum ubyte  INTERCOM_VERSION  = 1;
enum ubyte  HUB_NODE_ID       = 0;      // Strict hub identity (beltpacks reject node_id != 0)

// Backward-compatible aliases for Mech-Com & Mech-Mobile DSP loops
alias APAROID_UDP_PORT = INTERCOM_UDP_PORT;
alias APAROID_MAGIC    = INTERCOM_MAGIC;
alias APAROID_VERSION  = INTERCOM_VERSION;

enum ubyte PKT_AUDIO_OPUS    = 0x01;
enum ubyte PKT_TEXT_UTF8     = 0x02;
enum ubyte PKT_HEARTBEAT     = 0x03;
enum ubyte PKT_CANDIDATE_RPC = 0x04; // Structured candidate-tag RPC envelope

/// Logical packet channel multiplexing (pure intercom vs optional external BOB socket tap).
enum ubyte PKT_CHANNEL_CREW_INTERCOM  = 0x01; // Crew Mix-Minus Intercom
enum ubyte PKT_CHANNEL_BOB_PLUGIN_TAP = 0x02; // Reserved for external BOB plugin socket tap (no-op when unplugged)
alias CREW_INTERCOM  = PKT_CHANNEL_CREW_INTERCOM;
alias BOB_PLUGIN_TAP = PKT_CHANNEL_BOB_PLUGIN_TAP;

enum ubyte FLAG_MUTED           = 1u << 0; // bit0: beltpack mic TX muted
enum ubyte FLAG_PREFILTERED_DSP = 1u << 1; // bit1: 3-stage voice pipe applied on beltpack
enum ubyte FLAG_PTT_BOB         = 1u << 2; // bit2: operator PTT addressing voice/command engine
enum ubyte FLAG_RX_MUTED        = 1u << 3; // bit3: beltpack earcup channel RX muted

enum ubyte HUB_FLAG_INTERCOM_ACTIVE = 1u << 0;

enum int INTERCOM_SAMPLE_RATE    = 48_000;
enum int INTERCOM_SUBFRAME_SAMPS = 480;   // 10 ms @ 48 kHz (RNNoise & Pulse fragment)
enum int INTERCOM_PACKET_SAMPS   = 960;   // 20 ms @ 48 kHz (Opus VoIP packet)
enum int INTERCOM_OPUS_BITRATE   = 48_000;
enum int INTERCOM_MAX_OPUS_BYTES = 512;
enum int INTERCOM_MAX_UDP_PACKET = 1024;
enum int INTERCOM_MAX_PEERS      = 16;    // Concurrent beltpack slots across talk groups
enum int INTERCOM_CHANNEL_GROUPS = 4;     // CH 01 .. CH 04 walkie-talkie talk groups

alias APAROID_SAMPLE_RATE    = INTERCOM_SAMPLE_RATE;
alias APAROID_SUBFRAME_SAMPS = INTERCOM_SUBFRAME_SAMPS;
alias APAROID_PACKET_SAMPS   = INTERCOM_PACKET_SAMPS;
alias APAROID_OPUS_BITRATE   = INTERCOM_OPUS_BITRATE;
alias APAROID_MAX_OPUS_BYTES = INTERCOM_MAX_OPUS_BYTES;
alias APAROID_MAX_UDP_PACKET = INTERCOM_MAX_UDP_PACKET;
alias APAROID_MAX_PEERS      = INTERCOM_MAX_PEERS;
alias APAROID_CHANNEL_GROUPS = INTERCOM_CHANNEL_GROUPS;

/// Default field hotspot hub IPv4 (10.78.0.1) in host byte order (0x0A4E0001).
enum uint   DEFAULT_HUB_IPV4_HOST_ORDER = 0x0A4E0001u;
enum string DEFAULT_HUB_IPV4_STR        = "10.78.0.1";

/// Packed 14-byte little-endian UDP wire header (port 51999).
align(1) struct IntercomPacketHeader {
align(1):
    ushort magic         = INTERCOM_MAGIC;
    ubyte  version_      = INTERCOM_VERSION;
    ubyte  pkt_type      = PKT_HEARTBEAT;
    ubyte  node_id       = 1; // 0 = Hub; 1..254 = Spoke Beltpack unit ID
    ubyte  channel_group = 1; // Crew talk-group channel (1..4 = CH 01..CH 04)
    ubyte  pkt_channel   = PKT_CHANNEL_CREW_INTERCOM; // 0x01 = CREW_INTERCOM; 0x02 = BOB_PLUGIN_TAP
    ubyte  flags         = 0;
    ushort seq           = 0;
    ushort rms_q15       = 0;
    ushort payload_len   = 0;
}
alias AparoidPacketHeader = IntercomPacketHeader;

static assert(IntercomPacketHeader.sizeof == 14);
static assert(IntercomPacketHeader.magic.offsetof == 0);
static assert(IntercomPacketHeader.version_.offsetof == 2);
static assert(IntercomPacketHeader.pkt_type.offsetof == 3);
static assert(IntercomPacketHeader.node_id.offsetof == 4);
static assert(IntercomPacketHeader.channel_group.offsetof == 5);
static assert(IntercomPacketHeader.pkt_channel.offsetof == 6);
static assert(IntercomPacketHeader.flags.offsetof == 7);
static assert(IntercomPacketHeader.seq.offsetof == 8);
static assert(IntercomPacketHeader.rms_q15.offsetof == 10);
static assert(IntercomPacketHeader.payload_len.offsetof == 12);

/// 12-byte payload carried inside PKT_HEARTBEAT packets for sub-ms RTT & peer count telemetry.
align(1) struct IntercomHeartbeatPayload {
align(1):
    ulong  origin_mono_us = 0; // Echoed verbatim by hub so beltpack computes exact RTT
    ubyte  active_peers   = 0; // Populated by hub: count of active beltpacks on channel
    ubyte  hub_flags      = 0; // Bit0 = HUB_FLAG_INTERCOM_ACTIVE
    ushort reserved       = 0;
}
alias AparoidHeartbeatPayload = IntercomHeartbeatPayload;

static assert(IntercomHeartbeatPayload.sizeof == 12);
static assert(IntercomHeartbeatPayload.origin_mono_us.offsetof == 0);
static assert(IntercomHeartbeatPayload.active_peers.offsetof == 8);
static assert(IntercomHeartbeatPayload.hub_flags.offsetof == 9);
static assert(IntercomHeartbeatPayload.reserved.offsetof == 10);

/// 304-byte advisory candidate-tag RPC envelope (`PKT_CANDIDATE_RPC = 0x04`).
/// Carries operator/STT setpoint candidates to Mech-Com -> `COM.candidate_value` / `COM.last_transcript`
/// without mutating foreign PLC actuators directly.
align(1) struct IntercomCandidateRpcEnvelope {
align(1):
    uint      request_id     = 0;   // 0..4
    ubyte     origin_node_id = 0;   // 4
    ubyte     channel_group  = 1;   // 5
    ubyte     value_type     = 0;   // 6 (0=FLOAT, 1=INT, 2=BOOL, 3=STR)
    ubyte     flags          = 0;   // 7
    double    candidate_num  = 0.0; // 8..16
    char[48]  target_tag     = 0;   // 16..64  (e.g. "COM.candidate_value")
    char[240] utterance      = 0;   // 64..304 (UTF-8 transcript, NUL-terminated)
}

static assert(IntercomCandidateRpcEnvelope.sizeof == 304);
static assert(IntercomCandidateRpcEnvelope.request_id.offsetof == 0);
static assert(IntercomCandidateRpcEnvelope.candidate_num.offsetof == 8);
static assert(IntercomCandidateRpcEnvelope.target_tag.offsetof == 16);
static assert(IntercomCandidateRpcEnvelope.utterance.offsetof == 64);

/// Populate an advisory `IntercomCandidateRpcEnvelope` cleanly without GC allocation.
void buildCandidateRpcEnvelope(
    ref IntercomCandidateRpcEnvelope envOut,
    uint reqId,
    ubyte nodeId,
    ubyte chanGroup,
    double candVal,
    const(char)[] targetTag,
    const(char)[] text
) @nogc nothrow {
    memset(&envOut, 0, IntercomCandidateRpcEnvelope.sizeof);
    envOut.request_id     = reqId;
    envOut.origin_node_id = nodeId;
    envOut.channel_group  = (chanGroup >= 1 && chanGroup <= INTERCOM_CHANNEL_GROUPS) ? chanGroup : 1;
    envOut.value_type     = 0;
    envOut.candidate_num  = candVal;

    size_t tLen = targetTag.length < 47 ? targetTag.length : 47;
    if (tLen > 0) memcpy(envOut.target_tag.ptr, targetTag.ptr, tLen);

    size_t uLen = text.length < 239 ? text.length : 239;
    if (uLen > 0) memcpy(envOut.utterance.ptr, text.ptr, uLen);
}

/// Extract the first ASCII floating-point number from a transcript buffer (`@nogc nothrow`).
bool extractFirstFloat(const(char)* s, size_t len, out double valOut) @nogc nothrow pure {
    valOut = 0.0;
    if (s is null || len == 0) return false;
    for (size_t i = 0; i < len; ++i) {
        char c = s[i];
        bool neg = false;
        if ((c == '-' || c == '+') && i + 1 < len && s[i + 1] >= '0' && s[i + 1] <= '9') {
            neg = (c == '-');
            i++;
            c = s[i];
        }
        if (c >= '0' && c <= '9') {
            double acc = 0.0;
            while (i < len && s[i] >= '0' && s[i] <= '9') {
                acc = acc * 10.0 + cast(double)(s[i] - '0');
                i++;
            }
            if (i < len && s[i] == '.') {
                i++;
                double frac = 0.1;
                while (i < len && s[i] >= '0' && s[i] <= '9') {
                    acc += cast(double)(s[i] - '0') * frac;
                    frac *= 0.1;
                    i++;
                }
            }
            valOut = neg ? -acc : acc;
            return true;
        }
    }
    return false;
}

/// Parse a beltpack node name such as `"mech-mobile-01"`, `"mech-mobile-02"`, or `"2"` into `1..254`.
ubyte parseBeltpackIdString(const(char)[] raw) @nogc nothrow pure {
    if (raw.length == 0) return 0;
    // Extract trailing decimal digits (supports both "2" and "mech-mobile-02")
    size_t end = raw.length;
    while (end > 0 && (raw[end - 1] == ' ' || raw[end - 1] == '\t' || raw[end - 1] == '\r' || raw[end - 1] == '\n')) {
        end--;
    }
    if (end == 0) return 0;
    size_t pos = end;
    while (pos > 0 && raw[pos - 1] >= '0' && raw[pos - 1] <= '9') {
        pos--;
    }
    if (pos == end) return 0;
    uint val = 0;
    for (size_t i = pos; i < end; ++i) {
        val = val * 10u + cast(uint)(raw[i] - '0');
        if (val > 254u) return 0;
    }
    return (val >= 1u && val <= 254u) ? cast(ubyte)val : 0;
}

/// Compute clean RMS in Q15 (0..32767) from a mono float buffer without GC allocation.
ushort computeRmsQ15(const(float)* samples, size_t count) @nogc nothrow {
    if (samples is null || count == 0) return 0;
    double sumSq = 0.0;
    for (size_t i = 0; i < count; ++i) {
        double v = cast(double)samples[i];
        sumSq += v * v;
    }
    float rms = sqrtf(cast(float)(sumSq / cast(double)count));
    if (!(rms > 0.0f)) return 0;
    if (rms >= 1.0f) return 32767;
    int q15 = cast(int)(rms * 32767.0f + 0.5f);
    if (q15 < 0) q15 = 0;
    if (q15 > 32767) q15 = 32767;
    return cast(ushort)q15;
}

// ============================================================================
// libopus & libpulse-simple C ABI Bindings (@nogc nothrow)
// ============================================================================
extern (C) @nogc nothrow {
    struct OpusEncoder;
    struct OpusDecoder;

    enum int OPUS_OK                    = 0;
    enum int OPUS_APPLICATION_VOIP      = 2048;
    enum int OPUS_SIGNAL_VOICE          = 3001;

    enum int OPUS_SET_APPLICATION_REQUEST      = 4000;
    enum int OPUS_SET_BITRATE_REQUEST          = 4002;
    enum int OPUS_SET_VBR_REQUEST              = 4006;
    enum int OPUS_SET_COMPLEXITY_REQUEST       = 4010;
    enum int OPUS_SET_INBAND_FEC_REQUEST       = 4012;
    enum int OPUS_SET_PACKET_LOSS_PERC_REQUEST = 4014;
    enum int OPUS_SET_DTX_REQUEST              = 4016;
    enum int OPUS_SET_SIGNAL_REQUEST           = 4024;

    int opus_encoder_get_size(int channels);
    OpusEncoder* opus_encoder_create(int Fs, int channels, int application, int* error);
    int opus_encoder_init(OpusEncoder* st, int Fs, int channels, int application);
    int opus_encode_float(OpusEncoder* st, const(float)* pcm, int frame_size, ubyte* data, int max_data_bytes);
    void opus_encoder_destroy(OpusEncoder* st);
    int opus_encoder_ctl(OpusEncoder* st, int request, ...);

    int opus_decoder_get_size(int channels);
    OpusDecoder* opus_decoder_create(int Fs, int channels, int* error);
    int opus_decoder_init(OpusDecoder* st, int Fs, int channels);
    int opus_decode_float(OpusDecoder* st, const(ubyte)* data, int len, float* pcm, int frame_size, int decode_fec);
    void opus_decoder_destroy(OpusDecoder* st);
}

bool configureVoipOpusEncoder(OpusEncoder* enc) @nogc nothrow {
    if (enc is null) return false;
    opus_encoder_ctl(enc, OPUS_SET_BITRATE_REQUEST,          cast(int)INTERCOM_OPUS_BITRATE);
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL_REQUEST,           cast(int)OPUS_SIGNAL_VOICE);
    opus_encoder_ctl(enc, OPUS_SET_VBR_REQUEST,              cast(int)1);
    opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY_REQUEST,       cast(int)8);
    opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC_REQUEST,       cast(int)1);
    opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC_REQUEST, cast(int)10);
    return true;
}

extern (C) @nogc nothrow {
    struct pa_simple;
    struct pa_proplist;
    struct pa_channel_map {
        ubyte channels;
        int[32] map;
    }

    enum int PA_STREAM_PLAYBACK = 1;
    enum int PA_STREAM_RECORD   = 2;

    enum int PA_SAMPLE_S16LE     = 3;
    enum int PA_SAMPLE_FLOAT32LE = 5;

    struct pa_sample_spec {
        int format;
        uint rate;
        ubyte channels;
    }

    struct pa_buffer_attr {
        uint maxlength;
        uint tlength;
        uint prebuf;
        uint minreq;
        uint fragsize;
    }

    pa_simple* pa_simple_new(
        const(char)* server,
        const(char)* name,
        int dir,
        const(char)* dev,
        const(char)* stream_name,
        const(pa_sample_spec)* ss,
        const(pa_channel_map)* map,
        const(pa_buffer_attr)* attr,
        int* error
    );

    void pa_simple_free(pa_simple* s);
    int pa_simple_write(pa_simple* s, const(void)* data, size_t bytes, int* error);
    int pa_simple_read(pa_simple* s, void* data, size_t bytes, int* error);
    int pa_simple_drain(pa_simple* s, int* error);
    int pa_simple_flush(pa_simple* s, int* error);
    const(char)* pa_strerror(int error);
}
