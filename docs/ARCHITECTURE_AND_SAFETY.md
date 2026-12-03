# Mech-Studio v1.8.0 & Mech-ABI v0.5.4 — Architecture, Real-Time Guarantees & Machine Safety Specification

This document defines the binary backplane contract, memory-ordering invariants, real-time OS lifecycle, native plugin containment model, wire/network security boundaries, and mandatory hardware safety separation for `Mech-Studio v1.8.0` and `Mech-ABI v0.5.4`.

---

## 1. GVL v3 Seqlock Memory-Ordering & Writer-Ownership Contract

### 1.1 Exact Binary Layout (`/dev/shm/mech_gvl`, `1,637,632` Bytes)
`Mech-Studio` Core is the sole lifecycle creator of `/dev/shm/mech_gvl` (`MechShmLayout`, `SHM_GVL_VERSION == 3`). All layout sizes and field offsets are enforced at compile time on both `x86_64` and `aarch64`:

| Region | Offset Range | Size (Bytes) | Contract |
| :--- | :--- | ---: | :--- |
| `ShmHeader` | `0 .. 1,024` | `1,024` | `magic = 0x4D454348` (`0..4`), `version_ = 3` (`4..8`), `num_globals` (`8..12`), `schema_gen` (`12..16`), `engine_heartbeat_ns` (`16..24`), process image (`24..1000`), `sim_mode` (`1000..1004`), `interlock_trip_count` (`1004..1008`), `total_bytes = 1,637,632` (`1008..1012`), `slot_bytes = 360` (`1012..1016`), `reserved` (`1016..1024`) |
| `ShmVarSlot[4096]` | `1,024 .. 1,475,584` | `1,474,560` | `4,096` slots × `360 B` (`8-byte` aligned): `name[48]`, `family[32]`, flags (`80..88`), `seq` (`88..92`), `aux_u32` (`92..96`), `num_val` (`96..104`), `int_val` (`104..112`), `updated_ns` (`112..120`), `str_val[240]` (`120..360`) |
| `ShmTaskSlot[64]` | `1,475,584 .. 1,485,824` | `10,240` | Cyclic task execution telemetry, `os_tid`, `jitter_us`, `max_jitter_us`, `overrun_count` |
| `ShmFsmSpotlight[16]` | `1,485,824 .. 1,489,920` | `4,096` | Seqlocked active state-machine diagnostic banners |
| `ShmFlightRing` | `1,489,920 .. 1,506,368` | `16,448` | `256`-entry lock-free transition/fault ring buffer |
| `ShmMechScope` | `1,506,368 .. 1,637,632` | `131,264` | `8 × 4,096` `1 kHz` waveform capture ring |

On `mmap()` attach, `shmValidateAttach()` strictly verifies pointer 8-byte alignment, mapped file size `>= 1,637,632`, `magic == 0x4D454348`, `version_ == 3`, `total_bytes == 1,637,632`, `slot_bytes == 360`, and `num_globals <= 4096`, returning `ShmReadStatus.badHeader` on any mismatch.

### 1.2 Explicit Acquire/Release Fence Protocol & `uint.max` Wraparound
Every `ShmVarSlot` update follows strict C11/D atomic seqlock ordering:
1. **Writer Entry (`shmBeginSlotWrite`):** Acquires per-slot `write_lock` via `cas(&slot.write_lock, 0, 1)` (with `1,024` CPU `pause()` spins before yielding; never force-steals from a live preempted writer). Loads `cur = atomicLoad!(MemoryOrder.acq)(slot.seq)`, computes `odd = (cur & 1) ? cur : (cur + 1)`, stores `atomicStore!(MemoryOrder.rel)(slot.seq, odd)`, and issues `atomicFence!(MemoryOrder.seq)()` plus compiler memory clobber so payload stores cannot hoist above the odd transition.
2. **Writer Exit (`shmEndSlotWrite`):** Issues compiler memory clobber plus `atomicFence!(MemoryOrder.rel)()`, stores `even = odd + 1` with `MemoryOrder.rel`, and releases `write_lock = 0` with `MemoryOrder.rel`. Because $2^{32}$ is even, unsigned wraparound (`0xFFFF_FFFE -> 0xFFFF_FFFF -> 0x0000_0000 -> 0x0000_0001`) preserves odd/even write-in-progress parity without discontinuity.
3. **Reader Snapshot (`shmReadSlot*Ex`):** Loads `s1 = atomicLoad!(MemoryOrder.acq)(slot.seq)`. When `s1` is even, performs `volatileLoad` of payload words, issues compiler memory clobber + `atomicFence!(MemoryOrder.acq)()`, and verifies `s2 = atomicLoad!(MemoryOrder.acq)(slot.seq) == s1`.

### 1.3 Bounded Dead-Writer Recovery & Transactional Motion Commits
- **Dead-Writer Timeout (`ShmReadStatus.deadWriterOddSeq`):** A reader never spins unboundedly or stalls on `nanosleep()` if an external writer process is terminated via `SIGKILL` mid-update (`seq` frozen odd). `ShmOddSpinTracker` uses CPU `pause()` instructions and checks `CLOCK_MONOTONIC` every `64` spins: if `s1` remains frozen on the exact same odd sequence with zero `updated_ns` progress past `SHM_DEAD_WRITER_READ_TIMEOUT_NS` (`250 us`), the reader zeroes its output buffer and returns `ShmReadStatus.deadWriterOddSeq`. `shm_gvl.d` immediately invokes `safeZeroOutputs()`, fences the faulted slot (`GVL_QUALITY_FAULT`), and latches supervisor fault `0xFF08` (`AXIS_FAULT_SHM_DEAD_WRITER`).
- **Single-Writer Ownership & Atomic Axis Transactions:** Sidecar processes (`mech-ethercat`, `mech-comd`, `mech-historian`, `mech-driverd`) write exclusively to their owned tag namespaces (`MOTION.*`, `COM.*`, `MechIoShm`) while respecting `slot.forced`. Multi-parameter axis commands (`op_mode`, `target_pos`, `target_vel`, `profile_vel`, `accel`, `decel`, `enable`) are committed atomically via `AxisCmdTransactionTable` (`runtime/rt_sync.d`) and `AXIS.<NAME>.Mode.aux_u32` odd/even transaction fencing so `axis_supervisor.d` never pairs a new `op_mode` with a previous scan's `target_pos`.

---

## 2. Cyclic Execution & Real-Time Capability Lifecycle

### 2.1 Unregistered `@nogc nothrow` Cyclic Spine
Deterministic `1 kHz` (`1000 us`) control scans execute on unregistered POSIX threads created via `createLowLevelThread` (`scheduler.d`), isolating cyclic execution from D garbage-collector stop-the-world signals:
1. **Stage 1 — Ingress:** Fieldbus/HAL fast ingress, `axisSupervisorIngress`, `bundleSupervisorIngress`, and dry-run plant ingress (`SIM_MODE_DRY_RUN`).
2. **Stage 2 — Control Logic:** Declarative `stepFsmRunner` state machines and task-assigned Function Blocks.
3. **Stage 3 — Safety Interlocks:** Cause-and-effect `stepSafetyInterlocks` overriding upstream logic commands immediately prior to egress.
4. **Stage 4 — Egress:** `axisSupervisorEgress`, `bundleSupervisorEgress`, and `mech_hal_sync_io`.
5. **Stage 5 — Telemetry & Scope:** `1 kHz` `ShmMechScope` ring capture and monotonic `engine_heartbeat_ns` update.

### 2.2 OS Real-Time Resource Inspection & `--require-rt` Policy
`Mech-Studio` inspects and records exact OS return codes and `errno` values across all real-time syscalls, exposing them in startup logs, `GET /api/control-plane/state`, `GET /api/state`, and `GET /api/telemetry`:
- `rt_mem_locked`: Result of `mlock()` on `/dev/shm/mech_gvl` + `64 KB` RT stack (and `mlockall(MCL_CURRENT | MCL_FUTURE)` when `MECH_REQUIRE_RT=true`).
- `rt_sched_fifo`: Result of `pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp)` (capturing positive POSIX return codes such as `EPERM = 1`).
- `rt_cpu_pinned`: Result of `sched_setaffinity()`.
- `rt_last_errno`: Last non-zero syscall error observed during RT setup.

| Mode (`studio.conf` / CLI) | Behavior When `SCHED_FIFO` or `mlockall` Fails | Behavior When Granted (`mech-studio.service`) |
| :--- | :--- | :--- |
| `MECH_REQUIRE_RT=false` *(workstation/VM default)* | Logs `[RT-DEGRADED] Running SCHED_OTHER without locked pages (...)`; keeps simulation (`SIM_MODE_DRY_RUN`), UI, and `HOST_ACTION` blocks operational. | Logs `[RT-OK]`; runs cyclic spine at `SCHED_FIFO` priority `60` with locked pages. |
| `MECH_REQUIRE_RT=true` or `--require-rt` *(production machine controller)* | Logs `[RT-FAULT]`; refuses physical `RUN` mode (`409 RT_REQUIREMENTS_UNMET`) and disarms all `MACHINE_ACTUATION` blocks and supervised axes (`0xFF09`), while still permitting `SIM_MODE_DRY_RUN` and `HOST_ACTION`. | Enforces `mlockall(MCL_CURRENT \| MCL_FUTURE)` + `SCHED_FIFO`; logs `[RT-OK]` and enables full physical actuation. |

`packaging/mech-studio.service` configures `LimitMEMLOCK=infinity`, `LimitRTPRIO=95`, `CapabilityBoundingSet=CAP_SYS_NICE CAP_IPC_LOCK`, and `AmbientCapabilities=CAP_SYS_NICE CAP_IPC_LOCK` so non-root `mech-studio` service instances acquire real-time scheduling cleanly on industrial Linux hosts.

---

## 3. Native `.so` Trust Boundary & Tainted-Memory Latch Rules

1. **RBAC & Run-Mode Compilation Lockout:** Saving or compiling native Dlang/C++17 `.so` Function Blocks or HAL primitives requires `ROLE_ADMIN`. `canCompileOrLoadNativeSo()` forbids `.so` compilation, `dlopen()`, and hot-swapping whenever any physical motion axis is armed (`SO_LOCKOUT_AXIS_ARMED`) or the controller is in active `LIVE_HW` `RUN` mode with cyclic threads or energized outputs (`409 SO_LOCKOUT_ACTIVE_RUN`). Operators must disarm axes and place the controller in `STOP`/`PROGRAM` mode (or `SIM_MODE_DRY_RUN`) before modifying native code.
2. **Argument-Array Compiler Invocation:** `runSafeCompilerSubprocess()` (`so_compiler.d`) spawns `ldc2` and `g++` strictly via `std.process.spawnProcess` (`Config.none`) without shell interpolation. `validateSafeCompilerArgs()` rejects shell/control metacharacters, `@file` response files, `..` path traversal, and code-executing compiler/linker flags (`-fplugin`, `-plugin`, `-specs`, `-wrapper`, `-imacros`, `-include`, `-Wl,-init`, `-Wl,-fini`, `-Xlinker`, `-B`).
3. **Irreversible `FAULT_NATIVE_MEM_TRAP` Latch:** Cooperative task overruns (`SIGUSR2`) unwind cleanly at SDK checkpoints without corrupting memory. By contrast, if an in-process `.so` triggers a synchronous hardware memory/instruction fault (`SIGSEGV`, `SIGBUS`, `SIGFPE`, `SIGILL`), process memory is treated as potentially corrupted:
   - The `SA_SIGINFO` signal handler immediately zeroes `ShmHeader.do_state[]` and `ao_val[]` (`safeZeroShmOutputsImmediateNogc()`) and latches `g_native_mem_trap_latched = true` before `siglongjmp`.
   - The landing pad in `sandbox_exec.d` executes `safeZeroOutputs("FAULT_NATIVE_MEM_TRAP")`, transitions the controller into `SAFE_MODE` (`setPlcCyclicState(false, true, ...)`), and writes `CRITICAL` forensics (`block`, `sig`, `si_addr`) to `/dev/shm/mech_blackbox`.
   - `FAULT_NATIVE_MEM_TRAP` is **irreversible for the lifetime of the process**: re-entering `RUN`, compiling/loading `.so` modules, arming axes (`0xFF0A`), and executing `MACHINE_ACTUATION` blocks are permanently blocked until a clean daemon restart.

---

## 4. `COBS/CRC-16` Fieldbus Integrity vs. `WireGuard`/`HMAC-SHA256` Network Security

`Mech-Studio` separates cabinet-local wire integrity from routed network authentication:

| Transport Layer | Scope & Example Topology | Integrity / Auth Mechanism | Failure / Attack Response |
| :--- | :--- | :--- | :--- |
| **`MechLink` / `Mech-Mini` (`COBS` + `CRC-16-CCITT`)** | Dedicated cabinet USB/UART serial or isolated point-to-point Ethernet I/O NIC (e.g. `192.0.2.10/24` dedicated fieldbus interface) | `@nogc nothrow` `COBS` framing (`mlCobsDecode`) + `CRC-16-CCITT` (`0x1021`) + `250 ms` monotonic hardware lease | **Error detection, NOT cryptographic authentication.** Bit-flipped, truncated, zero-injected, or oversize (`> 1,216 B`) frames are dropped with `0` heap allocations; lease expiry or cable pull marks inputs `GVL_QUALITY_STALE` and drives outputs to `safe_val` (`0`). |
| **Fleet & Magistrate RPC (`WireGuard` + `HMAC-SHA256`)** | Inter-node PLC mesh (`mech0`) and remote Magistrate executive clients (e.g. `192.0.2.50` -> `:12000`) | Mutual/request `HMAC-SHA256` over `METHOD\nPATH\nTS\nNONCE\nSHA256(BODY)` + constant-time digest check + `±30 s` skew window + `@nogc` `4,096`-slot `FixedNonceReplayRing` | Cryptographically authenticates origin and payload integrity; deterministically rejects replayed nonces (`401 *_NONCE_REPLAY`), stale timestamps (`401 *_HMAC_EXPIRED`), mutated payloads (`401 *_HMAC_INVALID`), `GET` state-mutation smuggling (`405`), and unauthorized roles (`401`/`403`). |

> **Deployment Rule:** Never expose raw `MechLink` UDP (`:12077`), EtherCAT raw sockets, or Modbus TCP onto untrusted corporate or public networks. Bind fieldbus interfaces exclusively to physically isolated cabinet NICs (`setup_fieldbus_nic.sh`).

---

## 5. Mandatory External Hardwired Machine Safety Separation

> **CRITICAL SAFETY NOTICE:** `Mech-Studio` runs on general-purpose microprocessors and Linux operating systems. It is **NOT** a safety-rated PLC (not SIL 2/3 under IEC 61508/62061, and not PL d/e under ISO 13849-1) and must **NEVER** be relied upon as the sole or primary personnel-protection barrier.

All machinery controlled by `Mech-Studio` must enforce physical, hardwired safety separation in accordance with IEC 60204-1, ISO 13849-1, and NFPA 79:
1. **Hardwired Emergency Stop & Safety Relay Chain:** Mushroom E-stop pushbuttons, guard-door interlock switches, light curtains, two-hand controls, and overtravel safety limit switches must be wired directly through positively guided safety relays or a certified safety controller that removes actuator power (`Category 0` or `Category 1` stop) independently of `Mech-Studio`, Linux, and fieldbus communication.
2. **Drive Safe Torque Off (`STO`) & Fluid Dump Valves:** Servo/VFD drives (`CiA 402` EtherCAT, stepper, PWM) must cut motor torque via hardwired dual-channel `STO` inputs, and pneumatic/hydraulic manifolds must vent stored energy via hardwired safety dump valves when the safety circuit trips.
3. **Diagnostic Feedback & Bumpless Software Disarm:** Auxiliary monitoring contacts from the external safety relay and drive `STO`/fault status should be wired into `Mech-Studio` digital inputs (`DI.*` / `AXIS.<NAME>.EStop`) so `AxisSupervisor` and `SafetyInterlocks` immediately disarm software command loops (`Enable = 0`), record flight-recorder diagnostics, and prevent unexpected restart (`require_homing` / explicit rising-edge re-arm) when the hardwired safety circuit is reset.
