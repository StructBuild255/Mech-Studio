# Security Policy & Hardening Guide

## 1. Authentication & Initial Credentials (`<data_dir>/.initial_admin_credentials`)

- **No Default Hardcoded Passwords:** On first startup against a brand-new SQLite cartridge, `mech_studio_server` generates a cryptographically random initial `admin` password via `/dev/urandom`, hashes it with salted **PBKDF2-HMAC-SHA256**, enables `require_ui_login = true`, and writes the initial credentials strictly `0600` (owner-read/write only) to:
  ```text
  <data_dir>/.initial_admin_credentials
  ```
- **Password Rotation:** Change the initial `admin` password via the **Users & Access** modal (`/api/auth/portal`), which enforces verification of `current_password` before accepting any update, then delete `.initial_admin_credentials` if desired.
- **Session & API Token Security:**
  - Browser sessions use `HttpOnly; SameSite=Strict; Path=/` cookies (`mech_sid`), automatically appending `; Secure` whenever `X-Forwarded-Proto: https` is present behind a TLS reverse proxy.
  - Loopback-only passwordless UI auto-login (`require_ui_login = false`) is strictly restricted to loopback peers (`127.0.0.1` / `::1`); remote LAN/WAN peers must always authenticate.
  - Automation and `Mech-Manager` API integrations authenticate via `X-Mech-Token` or `Authorization: Bearer <token>` scoped to explicit RBAC roles (`ADMIN`, `ENGINEER`, `OPERATOR`, `READONLY`, `PEER_RPC`).

## 2. Role-Based Access Control (RBAC) & `:12001` Operator Web HMI

- **Port `:12000` (Engineering IDE & Control API):** Requires authentication for all endpoints except static login assets and zero-secret `/api/fleet/discover` health metadata. Code compilation (`.so` Function Blocks), OS NIC provisioning, cartridge restore, and Admin Terminal execution require `ADMIN` / `ENGINEER` privileges.
- **Port `:12001` (Operator Web HMI):** Enforces `g_webapp.enabled` and `g_webapp.auth_mode` across all state, action, and `/api/queue/*` endpoints. Operator HMI tag writes (`/api/gvl/set`, `/api/hmi/action`) are restricted strictly to tags explicitly bound on active HMI widgets (`isTagWritableByHmiConfig`) without cross-family wildcards.

## 3. Mandatory Physical NIC / VLAN Separation for `MechLink v1` (`UDP :12077`)

- `MechLink v1` (`UDP :12077`, `ML_MAGIC = 0x4B4C`, CRC-16/CCITT-FALSE, monotonic sequence numbers, `session_id32` lease fencing, and hardware fail-safe watchdogs) is an deterministic real-time industrial I/O fieldbus protocol designed **exclusively for physically isolated point-to-point or dedicated VLAN Ethernet links** (`DEDICATED_LOCAL_IO`, e.g. `192.168.77.1/24` or `192.168.78.1/24`).
- **Never bridge or expose `UDP :12077` onto untrusted corporate LANs, Wi-Fi networks, or the public internet:**
  1. `mech_studio_server` binds `MechLink` sockets strictly to interfaces explicitly assigned the `DEDICATED_LOCAL_IO` role (`SO_BINDTODEVICE` / `IP_PKTINFO` ingress interface verification) and drops any `UDP :12077` datagram arriving on `WAN_UPLINK` or unassigned interfaces.
  2. `scripts/setup_fieldbus_nic.sh` and `hal_serial_modbus.d` dynamically inspect the host's active default-route interface (`ip route` / `/proc/net/route` + `getifaddrs`) and refuse to assign `DEDICATED_LOCAL_IO` or overlapping subnets onto any active WAN/LAN management uplink or WireGuard mesh (`mech0`, `10.77.0.0/24`).
- For multi-site or cross-subnet PLC-to-PLC telemetry and RPC, always use the authenticated **WireGuard `mech0`** control mesh (`10.77.0.0/24`) with pairwise `PEER_RPC` tokens.

## 4. Shared-Memory & Compiler Scratch Isolation

- Runtime Function Block and HAL `.so` compilation runs inside `/dev/shm/mech_build` (or `/dev/shm/mech_build_<uid>`) verified with `lstat()` to be a non-symlink directory owned by `geteuid()` with `0700` permissions prior to compilation or `dlopen()`.
- Shared-memory segments (`/dev/shm/mech_gvl`, `/dev/shm/mech_blackbox`, `/dev/shm/mech_peer_shadow`) and SQLite databases (`*.sqlite*`) are created and enforced at `0600` permissions.

## 5. Reporting Security Issues

Please report security vulnerabilities privately to **StructBuild255** (`structbuild255@proton.me` • [https://github.com/StructBuild255](https://github.com/StructBuild255)) prior to public disclosure, including reproduction steps, affected component/version, and network topology context.
