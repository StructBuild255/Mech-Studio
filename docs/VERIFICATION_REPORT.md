# Mech-Studio v1.8.0 & Mech-ABI v0.5.4 — Automated Verification & Torture Report

**Status:** PASS (6 / 6 Proof Suites Passed)  
**Runtime Version:** `Mech-Studio v1.8.0` (Vendored `Mech-ABI v0.5.4`, `/dev/shm/mech_gvl` GVL v3 = `1,637,632` B)  
**Target ISA Gate:** Intel Goldmont `SSE4.2` (`-mcpu=goldmont -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt`, `0` forbidden instructions)  
**Command Executed:** `./bin/mech-torture --soak 3600 --report-md docs/VERIFICATION_REPORT.md`  
**Total Wall-Clock Duration:** `3601.27 s`

---

## Reproducible Methodology

Every benchmark and fault-injection proof in this report is executed by the standalone `bin/mech-torture` binary inside an ephemeral `/tmp/mech_torture_<pid>_<ns>` workspace without touching live host state:

```sh
./build.sh
./mech_studio_server --selftest
./bin/mech-torture --ci
./bin/mech-torture --soak 10 --report-md docs/VERIFICATION_REPORT.md
```

1. **Cyclic `1 kHz` Jitter Under Contention:** Executes an unregistered `@nogc nothrow` `createLowLevelThread` `1000 us` loop (`clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`) concurrently against three synthetic load threads (64-bit xorshift CPU burn, `4 MB` streaming `memset`/`memcpy` memory contention, and continuous SQLite WAL `BEGIN IMMEDIATE ... COMMIT` disk transactions).
2. **Dead-Writer Seqlock `SIGKILL` Recovery:** Forks a real child writer process on `MAP_SHARED` `MechShmLayout`, freezes `ShmVarSlot.seq` on an odd sequence value mid-update, delivers `SIGKILL`, and measures exact reader recovery latency to `ShmReadStatus.deadWriterOddSeq` + `safeZeroOutputs()` + `0xFF08` supervisor fault latch.
3. **Motion Command Atomicity Hammer:** Runs two concurrent `@nogc nothrow` writer threads committing `100,000` multi-parameter `AxisCmdSnapshot` updates (`PositionChase` vs. `VelocityChase` invariants) while two concurrent supervisor reader threads verify `0` torn `(op_mode, target_pos, profile_vel, accel, decel)` tuples.
4. **Hostile `COBS/CRC-16` & Fieldbus Fault Fuzzing:** Feeds `100,000` deterministic bit-flipped, truncated, oversize, and zero-injected `MechLink` frames into `@nogc nothrow` `mlValidateCobsFrame` (`0` GC bytes allocated), followed by `CiA 402` encoder-break (`0x7300`), following-error (`0x8611`), and `> 250 ms` cable-pull timeout verification.
5. **Isolated Subprocess Native `.so` `SIGSEGV` Containment:** Verifies compiler argument hardening and active-`RUN` `.so` lockout, then forks an isolated child process that executes a faulting `MACHINE_ACTUATION` `.so` (`volatileStore(cast(uint*)0xDEADUL, 42U)`) and proves immediate `safeZeroOutputs()`, `blackbox` crash forensics, and irreversible `FAULT_NATIVE_MEM_TRAP` latching.
6. **`HMAC-SHA256` Replay & RBAC Penetration Check:** Exercises `:12000` Magistrate `HMAC-SHA256` and `Fleet RPC` endpoints against replayed nonces (`4,096`-slot `@nogc` ring), `> +-30 s` timestamp skew, mutated request bodies, HTTP `GET` state-mutation smuggling (`405`), and unprivileged `READONLY`/`ENGINEER` writes (`401`/`403`).

---

## Summary Scorecard

| # | Proof Suite | Key Invariant Verified | Measured Metric | Result |
| :-: | :--- | :--- | :--- | :-: |
| 1 | Cyclic `1 kHz` Scheduler Jitter | `@nogc nothrow` `1000 us` scan under CPU + RAM + SQLite WAL load | `p50 = 999.0 us`, `p99 = 1052.0 us`, `max = 2004.0 us` | **PASS** |
| 2 | Dead-Writer Seqlock `SIGKILL` | `deadWriterOddSeq` + `safeZeroOutputs()` in `< 2000 us` (`0` hangs) | `541.7 us` recovery | **PASS** |
| 3 | Motion Command Atomicity | `100,000` contended multi-field commits (`0` torn pairs) | `100000` commits / `0` torn | **PASS** |
| 4 | Hostile `COBS/CRC-16` & `CiA 402` Fuzz | `100,000` hostile frames (`0` GC allocs) + `0x7300`/`0x8611`/cable-pull safe-zero | `100000 / 100000` rejected (`113.5 ms`) | **PASS** |
| 5 | Subprocess `.so` `SIGSEGV` Fault Trap | `safeZeroOutputs()` + `blackbox` forensics + permanent `FAULT_NATIVE_MEM_TRAP` | Exit `0` (`848.8 ms`) | **PASS** |
| 6 | `HMAC-SHA256` Replay & RBAC | `+-30 s` skew, `4,096`-nonce `@nogc` ring, `401/403/405` route gates | `14 / 14` blocked (`124.9 ms`) | **PASS** |

---

## Suite 1 — Cyclic `1 kHz` (`1000 us`) Latency & OS Real-Time Telemetry

| Parameter | Measured Value | Notes |
| :--- | :--- | :--- |
| Total Cyclic Ticks | `3600000` | `3600 s` continuous `1 kHz` run under 3-way synthetic load |
| Minimum Scan Delta | `60.0 us` | Target period = `1000.0 us` |
| Average Scan Delta | `999.50 us` | Steady-state mean across `3599999` intervals |
| Median (`p50`) Scan Delta | `999.0 us` | 50th percentile |
| `p99` Scan Delta | `1052.0 us` | 99th percentile under SQLite WAL + memory pressure |
| `p99.99` Scan Delta | `1156.0 us` | 99.99th percentile tail |
| Maximum Scan Delta | `2004.0 us` | Worst-case observed interval (`max_wake_jitter = 1040.0 us`) |
| Deadline Misses (`> 2000 us`) | `1` | Bounded forward-clamping (`0` catch-up bursts) |
| Active OS RT State | `rt_sched_fifo=true`, `rt_mem_locked=true`, `rt_cpu_pinned=true`, `rt_last_errno=0` | Captured directly from `pthread_setschedparam` / `mlock` / `sched_setaffinity` |

---

## Suites 2–6 — Determinism, Containment & Protocol Security Proofs

- **Suite 2 (Dead-Writer `SIGKILL`):** Child process killed via `SIGKILL` while holding `ShmVarSlot.write_lock = 1` and odd `seq`. Reader exited spin loop via `ShmReadStatus.deadWriterOddSeq`, fenced the faulted slot (`GVL_QUALITY_FAULT`), latched `g_shm_dead_writer_fault_latched`, and zeroed `do_state[]`/`ao_val[]` in **`541.7 us`** (`< 2000 us` hard requirement).
- **Suite 3 (Transactional Motion Handoff):** `100000` multi-parameter axis commands committed across 2 concurrent threads while 2 reader threads verified `108149` snapshots with **`0`** torn `(op_mode, target_pos)` pairs (`14.9 ms`).
- **Suite 4 (`@nogc` `COBS/CRC-16` & `CiA 402` Safe-Zero):** `100000 / 100000` hostile frames deterministically rejected with `0` GC heap allocations; `CiA 402` faults `0x7300` (encoder break) and `0x8611` (following error) plus `> 250 ms` fieldbus heartbeat loss immediately dropped `MOTION.AXIS0.Enable = 0` and drove outputs to `0`.
- **Suite 5 (Isolated Subprocess `.so` `SIGSEGV` Trap):** Confirmed compiler flag rejection (`-fplugin`, `@file`, `-Wl,-init`, `..`), active-`RUN` `.so` lockout (`SO_LOCKOUT_ACTIVE_RUN`), and forked `SIGSEGV` containment (`safeZeroOutputs()` + `blackbox` `CRITICAL` forensics + permanent `FAULT_NATIVE_MEM_TRAP` refusal of `RUN` and `MACHINE_ACTUATION`).
- **Suite 6 (`HMAC-SHA256` Replay & RBAC):** `14 / 14` penetration vectors deterministically blocked (`401 BOB_NONCE_REPLAY`, `401 BOB_HMAC_EXPIRED`, `401 BOB_HMAC_INVALID`, `401 FLEET_RPC_*`, `405 METHOD_NOT_ALLOWED`, `403` RBAC privilege escalation).
