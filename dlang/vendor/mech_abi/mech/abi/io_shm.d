module mech.abi.io_shm;

// ==============================================================================
// MechIoShm v2 — Naturally 8-Byte Aligned Lock-Free Shared Memory I/O Contract
// Canonical single source of truth shared between Mech-Driver (mech-driverd)
// and Mech-Studio (hal_can_i2c.d & Dell_Edge_Gateway_3001.d).
// ==============================================================================

version (LittleEndian) {} else {
    static assert(false, "Mech-ABI /dev/shm/mech_io requires a little-endian target (x86_64 / aarch64).");
}

enum uint MECH_IO_SHM_MAGIC    = 0x4D494F32U; // "MIO2"
enum uint MECH_IO_SHM_VERSION  = 2U;
enum string MECH_IO_SHM_PATH   = "/dev/shm/mech_io";
enum string MECH_IO_JSON_PATH  = "/dev/shm/mech_io.json";
enum size_t MECH_IO_PIN_SLOTS    = 8;
enum size_t MECH_IO_SERIAL_SLOTS = 2;

enum ubyte PIN_MODE_AI       = 0;
enum ubyte PIN_MODE_AO       = 1;
enum ubyte PIN_MODE_DI       = 2;
enum ubyte PIN_MODE_DO       = 3;
enum ubyte PIN_MODE_DISABLED = 255;

enum ubyte PIN_SPAN_5V0 = 0; // 0.000V .. 5.000V (2xVREF)
enum ubyte PIN_SPAN_2V5 = 1; // 0.000V .. 2.500V (1xVREF)

enum ubyte IO_QUALITY_BAD       = 0;
enum ubyte IO_QUALITY_GOOD      = 1;
enum ubyte IO_QUALITY_SIMULATED = 2;

align(8) struct MechIoPinSlot {
    ubyte pin_number;          // 0   (1..8 Dell Edge Gateway 3001 terminal pin)
    ubyte ad5593_channel;      // 1   (0..7 AD5593R silicon channel)
    ubyte mode;                // 2   (PIN_MODE_AI..PIN_MODE_DO)
    ubyte span_mode;           // 3   (PIN_SPAN_5V0 or PIN_SPAN_2V5)
    ubyte quality;             // 4   (0=BAD, 1=GOOD, 2=SIMULATED)
    ubyte di_val;              // 5   (0 or 1)
    ubyte do_actual;           // 6   (0 or 1 confirmed output state)
    ubyte reserved0;           // 7
    ushort ai_raw;             // 8   (0..4095 12-bit ADC raw counts)
    ushort ao_raw;             // 10  (0..4095 12-bit DAC raw counts)
    shared int do_cmd;         // 12  (0 or 1 commanded output state)
    double ai_volts;           // 16  (0.000 .. 5.000V)
    double ao_volts_actual;    // 24  (0.000 .. 5.000V)
    double safe_val;           // 32  (0/1 for DO, 0.0..5.0V for AO)
    double ao_volts_cmd;       // 40  (commanded AO volts)
    shared uint cmd_gen;       // 48  (incremented atomically by Mech-Studio on write)
    shared uint cmd_ack;       // 52  (set to cmd_gen by mech-driverd once applied)
    char[32] alias_name;       // 56..88 (validated [a-zA-Z0-9_]+ signal alias)
}
static assert(MechIoPinSlot.sizeof == 88);
static assert(MechIoPinSlot.sizeof % 8 == 0);
static assert(MechIoPinSlot.do_cmd.offsetof == 12);
static assert(MechIoPinSlot.ai_volts.offsetof == 16);
static assert(MechIoPinSlot.cmd_gen.offsetof == 48);
static assert(MechIoPinSlot.alias_name.offsetof == 56);

align(8) struct MechSerialSlot {
    ubyte port_index;          // 0   (1=COM1, 2=COM2)
    ubyte mode;                // 1   (0=RS-232, 1=RS-485)
    ubyte rs485_term;          // 2
    ubyte ready;               // 3   (1 if configured_ok)
    uint baud_rate;            // 4   (9600..115200)
    char[64] device_symlink;   // 8..72  ("/dev/mech_serial1")
    char[64] kernel_tty;       // 72..136 ("/dev/ttyS0")
}
static assert(MechSerialSlot.sizeof == 136);
static assert(MechSerialSlot.sizeof % 8 == 0);
static assert(MechSerialSlot.device_symlink.offsetof == 8);

align(8) struct MechIoShm {
    uint magic;                // 0   (0x4D494F32 "MIO2")
    uint version_num;          // 4   (2)
    shared uint seq;           // 8   (seqlock: odd=writing, even=consistent)
    uint cycle_us;             // 12  (scanIntervalMs * 1000)
    ulong heartbeat_ns;        // 16  (CLOCK_MONOTONIC nanoseconds)
    ulong scan_cycles;         // 24  (completed I/O scan cycles)
    ulong i2c_errors;          // 32  (cumulative I2C transfer errors)
    ubyte ad5593_online;       // 40  (1=live silicon on /dev/i2c-2@0x10, 0=sim)
    ubyte i2c_bus_num;         // 41  (2)
    ubyte i2c_addr;            // 42  (0x10)
    ubyte safe_state_active;   // 43  (1 when safe_off asserted, 0 on normal cmd)
    shared uint safe_off_req;  // 44  (bumped atomically by Mech-Studio on FAULT/SAFE_MODE/PAUSED)
    shared uint safe_off_ack;  // 48  (set to safe_off_req by mech-driverd after asserting safe_val)
    uint reserved_hdr;         // 52
    char[32] node_name;        // 56..88  (e.g. "edge-02")
    char[32] profile_id;       // 88..120 ("DELL_GATEWAY_3001")
    MechIoPinSlot[8] pins;     // 120..824 (8 x 88 = 704 bytes)
    MechSerialSlot[2] serials; // 824..1096 (2 x 136 = 272 bytes)
}
static assert(MechIoShm.sizeof == 1096);
static assert(MechIoShm.sizeof % 8 == 0);
static assert(MechIoShm.heartbeat_ns.offsetof == 16);
static assert(MechIoShm.safe_off_req.offsetof == 44);
static assert(MechIoShm.pins.offsetof == 120);
static assert(MechIoShm.serials.offsetof == 824);
