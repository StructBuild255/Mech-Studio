# Mech Studio (`v1.9.1`)

**Native Dlang/C++17 Industrial Edge PLC, Hardware Control Plane, Dual Raylib/Web Touchscreen HMI & Fleet Mesh Appliance (`Mech-Studio v1.9.1` / `Mech-ABI v0.5.4`)**

Mech Studio is a deterministic, self-contained industrial automation and hardware control appliance engineered in pure native **Dlang (`ldc2 -O3`)** and **C++17** for Linux SBCs and rugged x86_64/ARM64 industrial PCs (OnLogic Karbon 300, Panasonic Toughpad FZ-G1, Dell Edge Gateway, Raspberry Pi 4/5).

---

## Architecture Highlights

1. **Deterministic Control & Shared-Memory Runtime**
   - **Native Function Blocks (`dlang/source/runtime/`):** Native `ldc2 -O3 -shared` Dlang (`.d`) and `g++ -O3 -shared` C++17 (`.cpp`) Function Blocks loaded via `dlopen()` with signal-trapped (`sigsetjmp`/`siglongjmp` + `feclearexcept`) fault sandboxing and cooperative nanosecond watchdogs.
   - **Lock-Free Shared-Memory GVL (`/dev/shm/mech_gvl`):** 8-byte aligned seqlock Global Variable List (`Mech-ABI v0.5.4`, `/dev/shm/mech_gvl` v3, `4,096` slots, `1,637,632 B`, vendored in `dlang/vendor/mech_abi/` with SHA-256 manifest and compile-time `static assert(MECH_ABI_VERSION == "0.5.4")` pin) with bounded `250 us` dead-writer recovery (`ShmReadStatus.deadWriterOddSeq` -> `safeZeroOutputs()`), transactional multi-parameter axis handoffs, scoped `FAMILY.name` resolution, `forced` bit guards, SQLite WAL retention, and deterministic Reactive Edge Watchers.
   - **Master Tasks & Closed-Loop Control:** `CLOCK_MONOTONIC` microsecond cyclic scheduler, PID controllers with auto-tune, piecewise lookup curves, SSR/PWM duty cycle generators, and multi-stage Lead/Lag rotators.
   - **Flight Recorder (`/dev/shm/mech_blackbox`) & `--selftest` OTA Gate:** Persistent 256 KB lock-free shared-memory flight recorder capturing scan jitter spikes, signal traps, watchdog trips, HAL `safe_off` transitions, and `mech0` peer transitions across restarts, paired with `./mech_studio_server --selftest` pre-deployment verification.

2. **Dual-HMI Parity & Pluggable Hardware I/O**
   - **Dual Native Raylib (`mech_hmi`) + Web (`:12001`) HMI (`dlang/source/hmi/`):** Identical industrial widget rendering (`custom_hoa_switch`, `custom_alarm_banner`, `custom_sparkline`, `gui_dropdown_box`, `gui_readout`, `gui_status_readout`, `gui_check_box`, gauges, tanks, sliders, 2-step armed buttons), portrait touch hitbox inflation (`>= 44 px`), atomic `/dev/shm/mech_hmi_frame.png` mirror capture, and asynchronous `/dev/shm/mech_peer_shadow` (`peer:<node>:<tag>`) mesh tag synchronization.
   - **Pluggable Board HAL (`dlang/source/hal/` & `hal_build/`):** Single-source-of-truth native `.so` board profiles (`ONLOGIC_KARBON_300`, `PANASONIC_FZ_G1`, `DELL_GATEWAY_3001`, `DELL_LATITUDE_7212`, `GENERIC_LINUX_X86`, `RPI_40PIN_BCM`, `VIRTUAL_SIM`), POSIX UART/Modbus RTU, SocketCAN, I2C/SPI, and GPIO chardev/sysfs drivers.

3. **Data, Fleet Mesh & Security (`dlang/source/net/` & `dlang/source/storage/`)**
   - **WireGuard `mech0` Fleet Mesh & Pairwise RPC:** Authenticated peer-to-peer `dev.rpc_*` GVL/block calls over `mech0` using pairwise least-privilege tokens.
   - **Database Historian & Cartridge Vault:** SQLite `sqlite3_backup` snapshot staging, local WAL historian + PostgreSQL/MariaDB/Valkey outbox failover, and portable `.mech_cartridge.json` machine cartridges.
   - **RBAC & Security Audit:** Salted PBKDF2-HMAC-SHA256 role-based access control (`ADMIN`, `ENGINEER`, `OPERATOR`, `READONLY`, `PEER_RPC`, `ROLE_PROPOSER`) and strict file-mode hygiene (`0600`/`0640` secrets/databases/shm segments).
   - **Agentic Governance Layer (`/api/agent/*` & `mech-studio-agent`):** Zero-Python/zero-Node native Dlang `ROLE_PROPOSER` Machine-Twin Graph (`GET /api/agent/topology`, `GET /api/agent/incidents`), synchronous 3-Gate Verification Pipeline (**Gate A** Goldmont `@nogc` `.so` sandbox + `objdump -d`, **Gate B** `@nogc` ROBDD formal safety prover with immutable factory contracts, **Gate C** isolated Shadow-SHM `1 kHz` `<= 250 us` dry-run), human-governed standstill-checked `APPROVE` (`.bak` snapshot + atomic SQLite transaction) / `ROLLBACK`, and standalone `mech-studio-agent` CLI + `--mcp` JSON-RPC 2.0 stdio server.

---

## Quick Start & Standalone Build

`Mech-Studio` vendors `Mech-ABI v0.5.4` directly under `dlang/vendor/mech_abi/`, so a single `git clone` or GitHub `Mech-Studio-main.zip` archive compiles out of the box with zero sibling repository checkouts required.

### Standalone Build & Verification (No Root Required)
```bash
git clone https://github.com/StructBuild255/Mech-Studio.git
cd Mech-Studio
./build.sh
./mech_studio_server --selftest
./bin/mech-torture --ci
./bin/mech-torture --hostile
```
*(In a multi-repo developer workspace where `../Mech-ABI` is checked out alongside `Mech-Studio`, run `./build_mech_dlang.sh --sync-abi` whenever `Mech-ABI` bumps, or override with `MECH_ABI_DIR=/path/to/Mech-ABI`.)*

### Appliance System Install (`systemd` / `OpenRC`)
```bash
git clone https://github.com/StructBuild255/Mech-Studio.git /opt/Mech-Studio
cd /opt/Mech-Studio
chmod +x install.sh build.sh build_mech_dlang.sh update.sh
sudo ./install.sh
```

- **Studio IDE:** `http://127.0.0.1:12000` (initial `admin` password written `0600` to `<data_dir>/.initial_admin_credentials` on first boot)
- **Operator Web HMI:** `http://127.0.0.1:12001`
- **Pre-OTA Self-Test & Torture Suite:** `./mech_studio_server --selftest`, `./bin/mech-torture --ci` & `./bin/mech-torture --hostile`
- **Architecture & Safety Specification:** See [`docs/ARCHITECTURE_AND_SAFETY.md`](docs/ARCHITECTURE_AND_SAFETY.md)
- **Automated Verification & Torture Report:** See [`docs/VERIFICATION_REPORT.md`](docs/VERIFICATION_REPORT.md)
- **Flight Recorder Diagnostics:** `GET /api/diagnostics/blackbox`
- **Security Policy:** See [`SECURITY.md`](SECURITY.md)

---

## COPYRIGHT & LICENSING

Copyright (c) 2026 StructBuild255. All rights reserved.

Licensed under the GNU General Public License v3.0 (GPL-3.0).
See the [`LICENSE`](LICENSE) file in the repository root for the full license text (and [`NOTICE`](NOTICE)).

Separate commercial OEM licensing and integration inquiries:
StructBuild255 <structbuild255@proton.me>
[https://github.com/StructBuild255](https://github.com/StructBuild255)
