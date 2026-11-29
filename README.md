# Mech Studio

**Native Dlang/C++17 Industrial Edge PLC, Hardware Control Plane, Dual Raylib/Web Touchscreen HMI & Fleet Mesh Appliance**

Mech Studio is a deterministic, self-contained industrial automation and hardware control appliance engineered in pure native **Dlang (`ldc2 -O3`)** and **C++17** for Linux SBCs and rugged x86_64/ARM64 industrial PCs (OnLogic Karbon 300, Panasonic Toughpad FZ-G1, Dell Edge Gateway, Raspberry Pi 4/5).

---

## Architecture Highlights

1. **Deterministic Control & Shared-Memory Runtime**
   - **Native Function Blocks (`dlang/source/runtime/`):** Native `ldc2 -O3 -shared` Dlang (`.d`) and `g++ -O3 -shared` C++17 (`.cpp`) Function Blocks loaded via `dlopen()` with signal-trapped (`sigsetjmp`/`siglongjmp` + `feclearexcept`) fault sandboxing and cooperative nanosecond watchdogs.
   - **Lock-Free Shared-Memory GVL (`/dev/shm/mech_gvl`):** 8-byte aligned seqlock Global Variable List (`ShmVarSlot` v2) with scoped `FAMILY.name` resolution, `forced` bit guards, SQLite WAL retention, and deterministic Reactive Edge Watchers.
   - **Master Tasks & Closed-Loop Control:** `CLOCK_MONOTONIC` microsecond cyclic scheduler, PID controllers with auto-tune, piecewise lookup curves, SSR/PWM duty cycle generators, and multi-stage Lead/Lag rotators.
   - **Flight Recorder (`/dev/shm/mech_blackbox`) & `--selftest` OTA Gate:** Persistent 256 KB lock-free shared-memory flight recorder capturing scan jitter spikes, signal traps, watchdog trips, HAL `safe_off` transitions, and `mech0` peer transitions across restarts, paired with `./mech_studio_server --selftest` pre-deployment verification.

2. **Dual-HMI Parity & Pluggable Hardware I/O**
   - **Dual Native Raylib (`mech_hmi`) + Web (`:12001`) HMI (`dlang/source/hmi/`):** Identical industrial widget rendering (`custom_hoa_switch`, `custom_alarm_banner`, `custom_sparkline`, `gui_dropdown_box`, `gui_readout`, `gui_status_readout`, `gui_check_box`, gauges, tanks, sliders, 2-step armed buttons), portrait touch hitbox inflation (`>= 44 px`), atomic `/dev/shm/mech_hmi_frame.png` mirror capture, and asynchronous `/dev/shm/mech_peer_shadow` (`peer:<node>:<tag>`) mesh tag synchronization.
   - **Pluggable Board HAL (`dlang/source/hal/` & `hal_build/`):** Single-source-of-truth native `.so` board profiles (`ONLOGIC_KARBON_300`, `PANASONIC_FZ_G1`, `DELL_GATEWAY_3001`, `DELL_LATITUDE_7212`, `GENERIC_LINUX_X86`, `RPI_40PIN_BCM`, `VIRTUAL_SIM`), POSIX UART/Modbus RTU, SocketCAN, I2C/SPI, and GPIO chardev/sysfs drivers.

3. **Data, Fleet Mesh & Security (`dlang/source/net/` & `dlang/source/storage/`)**
   - **WireGuard `mech0` Fleet Mesh & Pairwise RPC:** Authenticated peer-to-peer `dev.rpc_*` GVL/block calls over `mech0` using pairwise least-privilege tokens.
   - **Database Historian & Cartridge Vault:** SQLite `sqlite3_backup` snapshot staging, local WAL historian + PostgreSQL/MariaDB/Valkey outbox failover, and portable `.mech_cartridge.json` machine cartridges.
   - **RBAC & Security Audit:** Salted PBKDF2-HMAC-SHA256 role-based access control (`ADMIN`, `ENGINEER`, `OPERATOR`, `READONLY`, `PEER_RPC`) and strict file-mode hygiene (`0600` secrets/databases/shm segments).

---

## Quick Start & Build

Clone the repository onto any Debian, Ubuntu, or Alpine Linux machine and run `install.sh` (or `./build_mech_dlang.sh` directly):

```bash
git clone https://github.com/StructBuild255/Mech-Studio.git /opt/Mech-Studio
cd /opt/Mech-Studio
chmod +x install.sh build_mech_dlang.sh update.sh
sudo ./install.sh
```

- **Studio IDE:** `http://127.0.0.1:12000` (initial `admin` password written `0600` to `<data_dir>/.initial_admin_credentials` on first boot)
- **Operator Web HMI:** `http://127.0.0.1:12001`
- **Pre-OTA Self-Test:** `./mech_studio_server --selftest`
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
