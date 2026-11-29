# Patchbay Equipment Object Bundles & High-Level Dlang SDK (`Mech-Studio 1.6.0`)

**Canonical Runtime:** `Mech-Studio >= 1.6.0`  
**Shared-Memory ABI:** `/dev/shm/mech_gvl` v3 (`MECH_MAX_GLOBALS = 4,096`, `MECH_SHM_TOTAL_BYTES = 1,637,632` — **frozen**)  
**1 kHz Spine Budget:** `@nogc nothrow` on unregistered `LowLevelRtTaskContext` threads (`RtPiMutex` with `PTHREAD_PRIO_INHERIT`)

---

## 1. Architectural Vision — The 3-Layer Machine Control Model

Wave 2.3 turns the **Hardware Patchbay** into a universal cross-bus hardware compiler so physical wiring, 1 kHz closed-loop supervision, and application sequence logic stay cleanly separated:

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ LAYER 1: HARDWARE PATCHBAY (Cross-Bus Hardware Compiler)                     │
│   Left-Hand Physical Buses               Right-Hand Logical Equipment        │
│   • EtherCAT (CiA 402 / ECR60)    ───┐   • Axis       (AXIS.<NAME>.*)        │
│   • MechLink-P1AM (UDP :12077)    ───┼──►• Cylinder   (CYL.<NAME>.*)         │
│   • SocketCAN / J1939 (can0)      ───┤   • PrimeMover (MOVER.<NAME>.*)       │
│   • RS-232 / RS-485 Modbus        ───┤   • Loop       (LOOP.<NAME>.*)        │
│   • Mech-Mini / Onboard HAL GPIO  ───┘                                       │
├──────────────────────────────────────────────────────────────────────────────┤
│ LAYER 2: PURE-INTENT DLANG & C++ SDK (`g.bundles.<Name>`)                    │
│   g.bundles.MainPack.start();            // Zero bus, pin, coil, or          │
│   g.bundles.MainPack.setRpm(3400.0);     // Modbus register plumbing in      │
│   g.bundles.Clamp.extend();              // user Function Blocks!            │
│   g.bundles.HydRam.moveTo(14.250, 2.0);                                      │
│   g.bundles.Zone1.enable(185.0);                                             │
├──────────────────────────────────────────────────────────────────────────────┤
│ LAYER 3: GVL BACKPLANE, SAFETY INTERLOCKS, TABULAR FSM & MECHSCOPE           │
│   • All bundle command & telemetry fields publish as standard ShmVarSlot     │
│     globals inside /dev/shm/mech_gvl (zero Mech-ABI changes).                │
│   • Stage 3 Safety Interlocks override CYL.*, MOVER.*, LOOP.*, and AXIS.*    │
│     directly before Stage 4 hardware egress.                                 │
│   • SIM DRY-RUN (sim_mode == 1) integrates virtual plant physics for every   │
│     bundle while physical 24V/48V outputs remain clamped safe-off.           │
└──────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. 1 kHz Real-Time Scan Pipeline (`RT_CONTROL_SPINE`)

Every cyclic scan in `LowLevelRtTaskContext.run` and `runSingleTaskCycle` (`scheduler.d`) executes in strict deterministic order:

1. **Stage 0 — `stepSimBackplaneIngress` (`sim_backplane.d`)**: When `sim_mode == 1`, integrates virtual hydraulic/pneumatic cylinders, linear encoders, `iGX800` cranking/RPM dynamics, and first-order thermal/pressure loops into un-injected feedback slots.
2. **Stage 1 — `axisSupervisorIngress` & `bundleSupervisorIngress`**:
   - Evaluates seqlock-protected feedback slots (`ActualPos`, reed switches, `ActualRpm`, `oil_ok_di`, `Temp`, `ActualPv`) and `GVL_QUALITY_STALE` / `GVL_QUALITY_FAULT` health bits.
   - Immediately cuts starter crank (`crank_do = 0`) on the exact scan `ActualRpm >= crank_disengage_rpm` (`< 1 ms` starter protection) and latches sensor/oil/overtemp faults before user logic runs.
3. **Stage 2 — User Native `.so` Function Blocks & Tabular FSM (`control_plane.d`)**:
   - Executes compiled Dlang/C++ blocks calling `g.bundles.<Name>.*` (`@nogc nothrow` direct `ShmVarSlot` reads/writes).
4. **Stage 3 — `stepSafetyInterlocks` (`control_plane.d`)**:
   - Evaluates continuous safety rules; tripped interlocks targeting `AXIS.<NAME>.*`, `CYL.<NAME>.*`, `MOVER.<NAME>.*`, or `LOOP.<NAME>.*` publish lock-free clamp bits via `BundleInterlockClampSnap` seqlock.
5. **Stage 4 — `axisSupervisorEgress`, `bundleSupervisorEgress` & `stepSimBackplaneEgress`**:
   - Computes final valve/coil/starter/SSR outputs, enforces Stage 3 safety interlock overrides, and updates telemetry slots (`InPos`, `IsExtended`, `AtSpeed`, `InBand`, `FaultCode`) prior to fieldbus sync.

---

## 3. Cross-Bus Latency, Two-Stage Valve Feathering & Fail-Closed Quality Rules

### 3.1 Cross-Bus Fluid-Valve Positioning (`VALVE_2COIL` & `VALVE_PROP_AO`)
When a directional hydraulic/pneumatic valve is driven on one bus (e.g. `MechLink` 24V DO) while a linear encoder or magnetostrictive scale reports on another bus (e.g. `SocketCAN` or `RS-485` at `2..10 ms` update intervals), naive bang-bang control overshoots and chatters. `AxisSupervisor` solves this deterministically:

- **Two-Stage Approach Window (`approach_window`, default `0.250` units)**:
  - Outside `|TargetPos - ActualPos| > approach_window`, both the directional coil (`extend_out_tag` or `retract_out_tag`) and high-flow coil (`fast_out_tag`) assert.
  - Inside `in_pos_band < |err| <= approach_window`, `fast_out_tag` drops to `0` so the cylinder feathers into target at slow/creep speed, absorbing cross-bus transport latency without overshoot.
- **Anti-Chatter Deadband (`in_pos_band`, default `0.015` units)**:
  - Inside `|err| <= in_pos_band`, **both** `extend_out_tag` and `retract_out_tag` turn `OFF` (`prop_out_tag = 0.0` in `VALVE_PROP_AO`), `AtTarget = 1`, and `InPos = 1`.
- **Monotonic Stall Watchdog (`stall_timeout_ms`, default `2000 ms`)**:
  - While driving outside `in_pos_band`, if `ActualPos` fails to advance toward target by at least `0.25 * in_pos_band` within `stall_timeout_ms`, all valve outputs shut off and `FaultCode = 0xFF30` (`"VALVE STALL / NO MOTION"`) latches.

### 3.2 Fail-Closed `GVL_QUALITY_STALE` & `GVL_QUALITY_FAULT` Invariants
Every bundle treats stale dead-man leases (`GVL_QUALITY_STALE`), hardware fault quality (`GVL_QUALITY_FAULT`), and `NaN`/`Inf` analog readings as immediate fail-safe trips:

| Bundle Kind | Monitored Input(s) | Stale / Wire-Break / Limit Action | Latched `FaultCode` |
| :--- | :--- | :--- | :--- |
| **`Axis` (`VALVE_*`)** | `pos_feedback_tag` | Drop `Extend`/`Retract`/`Fast`/`Prop` outputs, disarm axis | `0xFF31` (`ENCODER / FEEDBACK STALE`) |
| **`Axis` (`VALVE_*`)** | Motion progress vs `stall_timeout_ms` | Drop all valve outputs, disarm axis | `0xFF30` (`VALVE STALL / NO MOTION`) |
| **`Cylinder`** | `extended_di` + `retracted_di` simultaneously `1` | Drive coils to `safe_state` (`RETRACT` / `RELEASE` / `HOLD`) | `1` (`DUAL END-SENSOR CONFLICT`) |
| **`Cylinder`** | End reed fails within `stroke_timeout_ms` | Drive coils to `safe_state` | `2` (`EXTEND TIMEOUT`) / `3` (`RETRACT TIMEOUT`) |
| **`Cylinder`** | `permissive_di == 0` or `STALE`/`FAULT` | Block actuation, drive coils to `safe_state` | `4` (`PERMISSIVE / PRESSURE LOST`) |
| **`PrimeMover`** | `oil_ok_di == 0` or `STALE` after `oil_grace_ms` | Immediate `run_do = 0`, `crank_do = 0`, `rpm_cmd_out = 0` | `10` (`LOW OIL / NOT READY`) |
| **`PrimeMover`** | `temp_in >= max_temp` or `STALE`/`FAULT` | Immediate ignition/VFD kill | `11` (`OVERTEMP`) |
| **`PrimeMover`** | `ActualRpm < crank_disengage_rpm` after `max_crank_ms` | Drop `crank_do = 0` & `run_do = 0` | `12` (`CRANK NO-START`) |
| **`PrimeMover`** | `fault_di == 1` or `STALE`/`FAULT` | Immediate ignition/VFD kill | `13` (`ECU / VFD FAULT`) |
| **`PrimeMover`** | `rpm_actual_in` `STALE`/`FAULT` while active | Immediate ignition/VFD kill | `14` (`RPM FEEDBACK STALE`) |
| **`Loop`** | `pv_in` `STALE`/`FAULT`/`!isFinite` or outside `[sensor_min_fault..sensor_max_fault]` | Force `OutputPct = 0`, `ssr_out_do = 0`, `mv_out_ao = 0`, `Enable = 0` | `20` (`SENSOR FAULT`) |
| **`Loop`** | `ActualPv >= high_limit_trip` | Force `OutputPct = 0`, `ssr_out_do = 0`, `mv_out_ao = 0`, `Enable = 0` | `21` (`HIGH LIMIT TRIP`) |

---

## 4. Canonical GVL Tag & SDK Reference

### 4.1 `Axis` (`AXIS.<NAME>.*` -> `FB_BundleAxis g.bundles.<Name>`)
- **Blackboard Slots (26):** `Enable`, `FaultReset`, `ManualLease`, `Mode`, `TargetPos`, `TargetVel`, `ProfileVel`, `ProfileAccel`, `ProfileDecel`, `NudgeDelta`, `JogFwd`, `JogRev`, `MoveAbs`, `ActualPos`, `ActualVel`, `AtTarget`, `InPos`, `IsBusy`, `IsEnabled`, `IsHomed`, `IsFaulted`, `FaultCode`, `HomeSwitch`, `LimNeg`, `LimPos`, `EStop`.
- **Dlang / C++ SDK Methods:** `.enable()`, `.disable()`, `.moveTo(pos, vel)`, `.jogFwd(active, vel)`, `.jogRev(active, vel)`, `.home()`, `.stop()`, `.resetFault()`, `.pos()`, `.vel()`, `.inPos()`, `.busy()`, `.homed()`, `.enabled()`, `.faulted()`, `.faultCode()`.

### 4.2 `Cylinder` (`CYL.<NAME>.*` -> `FB_Cylinder g.bundles.<Name>`)
- **Sub-Modes:** `'SINGLE_SOLENOID'`, `'DOUBLE_SOLENOID'` (`hold_coil`, `pulse_ms`, `stroke_timeout_ms`, `confirm_dwell_ms`, `safe_state`).
- **Pins:** `extend_do`, `retract_do`, `extended_di`, `retracted_di`, `permissive_di` (each `{ "tag": "...", "invert": bool }`).
- **Blackboard Slots (9):** `CmdExtend`, `CmdRetract`, `FaultReset`, `IsExtended`, `IsRetracted`, `IsMoving`, `StrokeMs`, `Fault`, `FaultCode`.
- **Dlang / C++ SDK Methods:** `.extend()`, `.retract()`, `.release()`, `.resetFault()`, `.isExtended()`, `.isRetracted()`, `.isMoving()`, `.strokeMs()`, `.faulted()`, `.faultCode()`.

### 4.3 `PrimeMover` (`MOVER.<NAME>.*` -> `FB_PrimeMover g.bundles.<Name>`)
- **Sub-Modes:** `'IC_ENGINE'` (e.g. Honda `iGX800`: `pre_start_ms = 300`, `crank_disengage_rpm = 650`, `max_crank_ms = 4000`, `idle_rpm = 1400`, `warmup_ms = 1000`, `oil_grace_ms = 1500`) and `'VFD_MOTOR'`.
- **IEC 60204-1 Anti-Lunge:** Requires a clean `0 -> 1` rising edge on `CmdRun` after boot, fault, E-Stop, or `SIM_DRY_RUN -> LIVE_HW` transition; never energizes `crank_do` when `ActualRpm >= crank_disengage_rpm`.
- **Pins:** `run_do`, `crank_do`, `rpm_cmd_out`, `rpm_actual_in`, `oil_ok_di`, `temp_in`, `fault_di`.
- **Blackboard Slots (9):** `CmdRun`, `TargetRpm`, `FaultReset`, `State` (`0=OFF..6=FAULT`), `ActualRpm`, `AtSpeed`, `Temp`, `Fault`, `FaultCode`.
- **Dlang / C++ SDK Methods:** `.start()`, `.stop()`, `.setRpm(rpm)`, `.resetFault()`, `.state()`, `.rpm()`, `.targetRpm()`, `.temp()`, `.isRunning()`, `.atSpeed()`, `.faulted()`, `.faultCode()`.

### 4.4 `Loop` (`LOOP.<NAME>.*` -> `FB_Loop g.bundles.<Name>`)
- **Sub-Modes:** `'SSR_PWM_DO'` (time-proportioning window `pwm_period_ms`) and `'ANALOG_AO'`.
- **Pins:** `pv_in`, `mv_out_ao`, `ssr_out_do`, `enable_di`.
- **Blackboard Slots (11):** `Enable`, `Setpoint`, `Kp`, `Ki`, `Kd`, `FaultReset`, `ActualPv`, `OutputPct`, `InBand`, `Fault`, `FaultCode`.
- **Dlang / C++ SDK Methods:** `.enable(sp)`, `.disable()`, `.setpoint(sp)`, `.setTunings(kp, ki, kd)`, `.resetFault()`, `.pv()`, `.sp()`, `.outputPct()`, `.enabled()`, `.inBand()`, `.faulted()`, `.faultCode()`.

---

## 5. Cartridge Portability & Deterministic SHA-256 Digest

- Both `axis_config` (including all 12 Wave 2.3 valve/encoder columns) and `equipment_bundles` export and import cleanly inside `.mech_cartridge.json`.
- When importing with `"preserve_hardware": true`, local machine pin bindings (`pins_json` on `equipment_bundles` and valve/switch pin tags on `axis_config`) are preserved while supervision parameters, kinematics, and Function Blocks upgrade atomically.
- `computeCartridgeSha256` canonicalizes `pins_json` and `params_json` deterministically (`"eb"` digest section) while excluding dynamic `CYL.*`, `MOVER.*`, and `LOOP.*` runtime slots from `sys_globals`, guaranteeing bit-identical SHA-256 parity across export -> fresh-node import round-trips.
