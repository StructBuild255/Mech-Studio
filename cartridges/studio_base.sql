-- Sanitized Mech-Studio v1.2 Starter Cartridge Blueprint (studio_base.sql)
-- Compiled deterministically into /usr/share/mech/cartridges/studio-base.sqlite
-- during scripts/build_deb.sh. Contains ZERO live tokens, passwords, or WireGuard keys;
-- Mech-Studio generates fresh 0600 CSPRNG .local_api_token and .initial_admin_credentials on first boot.

PRAGMA journal_mode = DELETE;
PRAGMA synchronous = FULL;

CREATE TABLE IF NOT EXISTS sys_kv (
    key TEXT PRIMARY KEY,
    val TEXT,
    value TEXT,
    updated_at TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sys_families (
    name TEXT PRIMARY KEY,
    description TEXT
);

CREATE TABLE IF NOT EXISTS sys_globals (
    name TEXT NOT NULL,
    var_type TEXT,
    value_str TEXT,
    persistent INTEGER DEFAULT 1,
    description TEXT,
    updated_at TEXT,
    initial_value TEXT DEFAULT '',
    stale_timeout_ms INTEGER DEFAULT 0,
    family TEXT NOT NULL DEFAULT 'GENERAL',
    access_scope TEXT DEFAULT 'private',
    writer_owner TEXT NOT NULL DEFAULT 'ANY',
    bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED',
    bob_min_tier INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (family, name)
);

CREATE TABLE IF NOT EXISTS plc_tasks (
    task_name TEXT PRIMARY KEY,
    interval_ms REAL,
    display_unit TEXT DEFAULT 'ms',
    schedule_at TEXT DEFAULT '06:00 AM',
    priority INTEGER DEFAULT 10,
    enabled INTEGER DEFAULT 1,
    description TEXT DEFAULT '',
    last_cycle_ms REAL DEFAULT 0.0,
    cycle_count INTEGER DEFAULT 0,
    last_run TEXT DEFAULT 'NEVER',
    max_consec_faults INTEGER DEFAULT 3,
    consec_faults INTEGER DEFAULT 0,
    on_fault_block TEXT DEFAULT 'NONE',
    overrun_count INTEGER DEFAULT 0,
    status TEXT DEFAULT 'READY',
    cpu_core INTEGER DEFAULT -1,
    owned_families TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS logic_blocks (
    name TEXT PRIMARY KEY,
    block_type TEXT DEFAULT 'DLANG',
    family TEXT DEFAULT 'GENERAL',
    category TEXT DEFAULT 'GENERAL',
    parent_block TEXT DEFAULT '',
    params_spec TEXT DEFAULT '',
    task_name TEXT DEFAULT 'NONE',
    task_order INTEGER DEFAULT 10,
    trigger_mode TEXT DEFAULT 'NONE',
    enabled INTEGER DEFAULT 1,
    description TEXT DEFAULT '',
    code TEXT DEFAULT '',
    current_rev INTEGER DEFAULT 1,
    last_author TEXT DEFAULT 'admin',
    last_run TEXT DEFAULT '',
    last_status TEXT DEFAULT 'READY',
    last_output TEXT DEFAULT '',
    last_duration_ms REAL DEFAULT 0.0,
    run_count INTEGER DEFAULT 0,
    params_json TEXT DEFAULT '[]',
    compiled_blob BLOB,
    abi_tag TEXT DEFAULT '',
    params TEXT DEFAULT '',
    compiled_sig TEXT DEFAULT '',
    block_id TEXT DEFAULT '',
    allow_remote_rpc INTEGER DEFAULT 0,
    faulted INTEGER DEFAULT 0,
    last_error TEXT DEFAULT '',
    bob_exposure TEXT NOT NULL DEFAULT 'EXCLUDED',
    bob_min_tier INTEGER NOT NULL DEFAULT 1,
    bob_require_confirm INTEGER NOT NULL DEFAULT 0,
    bob_spoken_alias TEXT NOT NULL DEFAULT '',
    execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION'
);

CREATE TABLE IF NOT EXISTS sys_users (
    username TEXT PRIMARY KEY,
    password_hash TEXT,
    salt TEXT,
    role TEXT DEFAULT 'OPERATOR',
    theme TEXT DEFAULT 'dark',
    created_at TEXT,
    last_login TEXT,
    failed_attempts INTEGER DEFAULT 0,
    max_attempts INTEGER DEFAULT 5,
    locked INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS sys_devices (
    name TEXT PRIMARY KEY,
    protocol TEXT,
    address TEXT,
    port INTEGER,
    api_key TEXT DEFAULT '',
    headers_json TEXT DEFAULT '{}',
    description TEXT DEFAULT '',
    last_status TEXT DEFAULT 'READY'
);

CREATE TABLE IF NOT EXISTS axis_config (
    name TEXT PRIMARY KEY,
    enabled_cfg INTEGER NOT NULL DEFAULT 1,
    motion_axis_idx INTEGER NOT NULL DEFAULT 0,
    units TEXT NOT NULL DEFAULT 'in',
    pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
    invert_dir INTEGER NOT NULL DEFAULT 0,
    in_pos_deadband REAL NOT NULL DEFAULT 0.002,
    pull_in_dir INTEGER NOT NULL DEFAULT 0,
    pull_in_dist REAL NOT NULL DEFAULT 0.25,
    soft_min REAL NOT NULL DEFAULT 0.0,
    soft_max REAL NOT NULL DEFAULT 96.0,
    default_vel REAL NOT NULL DEFAULT 2.0,
    max_vel REAL NOT NULL DEFAULT 10.0,
    default_accel REAL NOT NULL DEFAULT 10.0,
    max_accel REAL NOT NULL DEFAULT 50.0,
    default_decel REAL NOT NULL DEFAULT 10.0,
    max_decel REAL NOT NULL DEFAULT 50.0,
    pin_home_tag TEXT NOT NULL DEFAULT '',
    pin_home_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_neg_tag TEXT NOT NULL DEFAULT '',
    pin_lim_neg_invert INTEGER NOT NULL DEFAULT 0,
    pin_lim_pos_tag TEXT NOT NULL DEFAULT '',
    pin_lim_pos_invert INTEGER NOT NULL DEFAULT 0,
    pin_estop_tag TEXT NOT NULL DEFAULT '',
    pin_estop_invert INTEGER NOT NULL DEFAULT 0,
    require_homing INTEGER NOT NULL DEFAULT 0,
    home_dir INTEGER NOT NULL DEFAULT -1,
    home_search_vel REAL NOT NULL DEFAULT 0.75,
    home_latch_vel REAL NOT NULL DEFAULT 0.15,
    home_offset REAL NOT NULL DEFAULT 0.0,
    drive_steps_per_rev REAL NOT NULL DEFAULT 10000.0,
    gear_ratio_num REAL NOT NULL DEFAULT 1.0,
    gear_ratio_den REAL NOT NULL DEFAULT 1.0,
    lead_per_rev REAL NOT NULL DEFAULT 1.0,
    motor_current_ma INTEGER NOT NULL DEFAULT 0,
    mech_calc_enabled INTEGER NOT NULL DEFAULT 0,
    bus_id TEXT NOT NULL DEFAULT 'ECAT',
    follow_master_axis TEXT NOT NULL DEFAULT '',
    follow_ratio_num REAL NOT NULL DEFAULT 1.0,
    follow_ratio_den REAL NOT NULL DEFAULT 1.0,
    drive_mode TEXT NOT NULL DEFAULT 'CIA402',
    pos_feedback_tag TEXT NOT NULL DEFAULT '',
    pos_feedback_scale REAL NOT NULL DEFAULT 1.0,
    pos_feedback_offset REAL NOT NULL DEFAULT 0.0,
    extend_out_tag TEXT NOT NULL DEFAULT '',
    retract_out_tag TEXT NOT NULL DEFAULT '',
    fast_out_tag TEXT NOT NULL DEFAULT '',
    prop_out_tag TEXT NOT NULL DEFAULT '',
    in_pos_band REAL NOT NULL DEFAULT 0.015,
    approach_window REAL NOT NULL DEFAULT 0.250,
    stall_timeout_ms INTEGER NOT NULL DEFAULT 2000,
    prop_kp REAL NOT NULL DEFAULT 25.0,
    owner_block TEXT NOT NULL DEFAULT '',
    pwm_out_tag TEXT NOT NULL DEFAULT '',
    fwd_out_tag TEXT NOT NULL DEFAULT '',
    rev_out_tag TEXT NOT NULL DEFAULT '',
    brake_out_tag TEXT NOT NULL DEFAULT '',
    min_pwm_pct REAL NOT NULL DEFAULT 12.0,
    max_pwm_pct REAL NOT NULL DEFAULT 100.0,
    dir_deadtime_ms INTEGER NOT NULL DEFAULT 25
);

CREATE TABLE IF NOT EXISTS equipment_bundles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    bundle_name TEXT NOT NULL UNIQUE,
    bundle_kind TEXT NOT NULL,
    sub_mode TEXT NOT NULL DEFAULT '',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet',
    canvas_x REAL NOT NULL DEFAULT 760,
    canvas_y REAL NOT NULL DEFAULT 140,
    pins_json TEXT NOT NULL DEFAULT '{}',
    params_json TEXT NOT NULL DEFAULT '{}',
    enabled INTEGER NOT NULL DEFAULT 1,
    owner_block TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS safety_interlocks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL UNIQUE,
    enabled INTEGER NOT NULL DEFAULT 1,
    cause_tag TEXT NOT NULL,
    cause_op TEXT NOT NULL DEFAULT '==',
    cause_val REAL NOT NULL DEFAULT 1.0,
    effect_target TEXT NOT NULL,
    safe_val REAL NOT NULL DEFAULT 0.0,
    latch_on_trip INTEGER NOT NULL DEFAULT 0,
    message TEXT NOT NULL DEFAULT '',
    sort_order INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS fsm_machines (
    name TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    task_name TEXT NOT NULL DEFAULT '',
    initial_state TEXT NOT NULL DEFAULT 'IDLE',
    fault_state TEXT NOT NULL DEFAULT 'FAULT',
    reset_tag TEXT NOT NULL DEFAULT '',
    start_tag TEXT NOT NULL DEFAULT '',
    stop_tag TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS fsm_states (
    machine_name TEXT NOT NULL,
    state_name TEXT NOT NULL,
    state_id INTEGER NOT NULL DEFAULT 0,
    is_fault_state INTEGER NOT NULL DEFAULT 0,
    entry_actions_json TEXT NOT NULL DEFAULT '[]',
    dwell_min_ms INTEGER NOT NULL DEFAULT 0,
    timeout_ms INTEGER NOT NULL DEFAULT 5000,
    timeout_fault_state TEXT NOT NULL DEFAULT 'FAULT',
    timeout_msg TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (machine_name, state_name),
    CHECK (is_fault_state = 1 OR state_id = 0 OR timeout_ms > 0)
);

CREATE TABLE IF NOT EXISTS fsm_transitions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    machine_name TEXT NOT NULL,
    from_state TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 10,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    cond2_tag TEXT NOT NULL DEFAULT '',
    cond2_op TEXT NOT NULL DEFAULT '==',
    cond2_val REAL NOT NULL DEFAULT 1.0,
    to_state TEXT NOT NULL,
    note TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS flight_recorder (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp TEXT,
    fault_source TEXT,
    fault_message TEXT,
    snapshot_json TEXT
);

CREATE TABLE IF NOT EXISTS fsm_flight_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    seq INTEGER NOT NULL DEFAULT 0,
    ts_ns INTEGER NOT NULL DEFAULT 0,
    wall_time TEXT NOT NULL DEFAULT '',
    machine_name TEXT NOT NULL DEFAULT '',
    event_kind INTEGER NOT NULL DEFAULT 0,
    from_state INTEGER NOT NULL DEFAULT 0,
    to_state INTEGER NOT NULL DEFAULT 0,
    trigger_tag TEXT NOT NULL DEFAULT '',
    fault_code INTEGER NOT NULL DEFAULT 0,
    trigger_val REAL NOT NULL DEFAULT 0.0,
    label TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS patchbay_nodes (
    node_id TEXT PRIMARY KEY,
    node_type TEXT NOT NULL,
    pos_x REAL NOT NULL,
    pos_y REAL NOT NULL,
    meta_json TEXT NOT NULL DEFAULT '{}',
    sheet_name TEXT NOT NULL DEFAULT 'Main Sheet'
);

CREATE TABLE IF NOT EXISTS bob_paired_nodes (
    node_id TEXT PRIMARY KEY,
    node_alias TEXT NOT NULL DEFAULT '',
    hmac_secret_hex TEXT NOT NULL,
    paired_at TEXT NOT NULL DEFAULT '',
    last_seen_ms INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS host_url_presets (
    preset_key TEXT PRIMARY KEY,
    target_url TEXT NOT NULL,
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS host_app_allowlist (
    app_key TEXT PRIMARY KEY,
    exec_path TEXT NOT NULL,
    args_json TEXT NOT NULL DEFAULT '[]',
    spoken_alias TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS autonomous_rules (
    rule_id TEXT PRIMARY KEY,
    rule_name TEXT NOT NULL DEFAULT '',
    rule_kind TEXT NOT NULL DEFAULT 'SCHEDULE_WINDOW',
    day_mask INTEGER NOT NULL DEFAULT 127,
    start_minute INTEGER NOT NULL DEFAULT 0,
    end_minute INTEGER NOT NULL DEFAULT 0,
    cond_tag TEXT NOT NULL DEFAULT '',
    cond_op TEXT NOT NULL DEFAULT '==',
    cond_val REAL NOT NULL DEFAULT 1.0,
    target_tag TEXT NOT NULL,
    on_value TEXT NOT NULL DEFAULT 'true',
    off_value TEXT NOT NULL DEFAULT 'false',
    enabled INTEGER NOT NULL DEFAULT 1,
    source_node TEXT NOT NULL DEFAULT '',
    last_applied_state INTEGER NOT NULL DEFAULT -1,
    updated_at TEXT NOT NULL DEFAULT ''
);

INSERT OR IGNORE INTO host_url_presets (preset_key, target_url, spoken_alias, description) VALUES
    ('youtube', 'https://www.youtube.com', 'youtube|open youtube|video', 'Open YouTube in active desktop browser'),
    ('studio_hmi', 'http://127.0.0.1:12001', 'operator hmi|web hmi|hmi', 'Open local Mech-Studio Operator Web HMI'),
    ('studio_ide', 'http://127.0.0.1:12000', 'studio ide|control plane|cockpit', 'Open local Mech-Studio Engineering IDE');

INSERT OR IGNORE INTO host_app_allowlist (app_key, exec_path, args_json, spoken_alias, description) VALUES
    ('terminal', '/usr/bin/x-terminal-emulator', '[]', 'terminal|console', 'Launch desktop terminal emulator'),
    ('files', '/usr/bin/xdg-open', '["."]', 'files|file manager', 'Launch desktop file manager'),
    ('calculator', '/usr/bin/gnome-calculator', '[]', 'calculator|calc', 'Launch desktop calculator'),
    ('browser', '/usr/bin/xdg-open', '["https://www.youtube.com"]', 'browser|web browser', 'Launch default desktop web browser');

INSERT INTO axis_config (name, enabled_cfg, motion_axis_idx, units, pulses_per_unit, invert_dir, in_pos_deadband, pull_in_dir, pull_in_dist, soft_min, soft_max, default_vel, max_vel, default_accel, max_accel, default_decel, max_decel) VALUES
    ('BACKSTOP', 1, 0, 'in', 10000.0, 0, 0.002, 0, 0.25, 0.0, 96.0, 2.0, 10.0, 10.0, 50.0, 10.0, 50.0);

INSERT INTO sys_kv (key, val, value) VALUES
    ('cartridge_blueprint', 'studio-base-v1.4.0', 'studio-base-v1.4.0'),
    ('schema_format', 'MECH_STUDIO_FHS_V1_2', 'MECH_STUDIO_FHS_V1_2'),
    ('phase4_clean_scrub_v1', '1', '1'),
    ('phase5_clean_scrub_v2', '1', '1'),
    ('pass3_demo_proc_scrub_v2', '1', '1'),
    ('axis_config_seeded_v1', '1', '1');

INSERT INTO sys_families (name, description) VALUES
    ('GENERAL', 'Default application global tag family'),
    ('SYSTEM', 'Core PLC runtime telemetry & diagnostics'),
    ('AXIS', 'Declarative Setpoint-Chasing Axis Supervisor tags');

INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope) VALUES
    ('plc_ready', 'bool', 'true', 1, 'Starter blueprint readiness flag', '00:00:00', 'true', 0, 'SYSTEM', 'read_only');

VACUUM;
