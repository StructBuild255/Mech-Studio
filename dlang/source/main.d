module main;

import core.thread : Thread;
import core.time : dur;
import core.atomic : atomicLoad, atomicStore;
import core.sys.posix.signal : signal, SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIG_IGN;
import core.sys.posix.unistd : _exit;
import std.stdio : writeln, writefln, stdout;
import std.file : thisExePath, exists, isDir, chdir;
import std.path : dirName;
import std.string : strip;
import std.conv : to;

import shm_gvl;
import control_loops;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import runtime.so_compiler, runtime.sdk_codegen, runtime.sandbox_exec, net.peer_rpc_client;
import scheduler;
import webapp_hmi;
import process_mapper;
import storage.schema_migrate, storage.cartridge_hydrate, storage.snapshot_vault, storage.historian_outbox;
import net.http_core, net.auth_rbac, net.routes_hmi_webapp, net.routes_studio, net.routes_hal_mesh, net.routes_devices_db, net.routes_fleet;
import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import runtime.blackbox : initBlackbox, recordBlackboxEvent, BlackboxEventType, BlackboxSeverity;
import runtime.selftest : runSelfTestSuite;
import hmi.peer_shadow_worker : startPeerHmiShadowWorker;
import net.routes_hmi_webapp : tickServerHmiPulseReleases;

public import shm_gvl : g_shutdown_requested;
private extern(C) int malloc_trim(size_t pad) nothrow @nogc;

extern(C) void handleGracefulShutdownSignal(int sig) nothrow @nogc {
    atomicStore(g_shutdown_requested, true);
}

void main(string[] args) {
    initCoreSync();

    for (size_t i = 1; i < args.length; i++) {
        if (args[i] == "--version") {
            import storage.schema_migrate : MECH_STUDIO_VERSION;
            writefln("mech_studio_server %s (commit=%s, built=%s, shm_v%u=%uB)",
                MECH_STUDIO_VERSION, MECH_GIT_COMMIT, MECH_BUILD_UTC, SHM_GVL_VERSION, cast(uint)MECH_SHM_TOTAL_BYTES);
            _exit(0);
        } else if (args[i] == "--selftest") {
            _exit(runSelfTestSuite());
        } else if (args[i] == "--cli-passwd") {
            import storage.cli_admin_tools : runCliPasswd;
            _exit(runCliPasswd(args[i + 1 .. $]));
        } else if (args[i] == "--cli-migrate-opt") {
            import storage.cli_admin_tools : runCliMigrateOptStudio;
            _exit(runCliMigrateOptStudio(args[i + 1 .. $]));
        } else if (args[i] == "--cli-stamp-motion-bench") {
            import storage.cli_admin_tools : runCliStampMotionBench;
            _exit(runCliStampMotionBench(args[i + 1 .. $]));
        }
    }

    signal(SIGTERM, &handleGracefulShutdownSignal);
    signal(SIGINT, &handleGracefulShutdownSignal);
    // Pass 3: update.sh / the update API fall back to `pkill -HUP`; treat it as a graceful stop
    // so the fail-safe output path below also runs on that restart route.
    signal(SIGHUP, &handleGracefulShutdownSignal);
    // Audit Pass 2: The MariaDB wire client (db.d sockWriteExact) uses write(2) on TCP sockets
    // without MSG_NOSIGNAL. A server-side RST mid-write raised SIGPIPE whose default action
    // terminates the ENTIRE control process. Ignore it process-wide; EPIPE is handled inline.
    signal(SIGPIPE, SIG_IGN);

    ushort mainPort = 12000;
    ushort webappPortOverride = 0;
    int mechlinkPort = 12077;
    bool safeMode = false;
    bool pairPinMode = false;

    import std.process : environment;
    import std.file : mkdirRecurse;
    import std.path : buildNormalizedPath;
    import std.string : startsWith;
    import storage.schema_migrate : DEFAULT_STUDIO_CONF_PATH, g_data_dir_override, g_active_cartridge_path,
        g_custom_cartridge_dir, initWorkspacePaths, parseStudioConfigFile;

    string confPath = "";
    try { confPath = environment.get("MECH_STUDIO_CONF", "").strip(); } catch (Exception) {}
    for (size_t i = 1; i < args.length; i++) {
        if (args[i] == "--config" && i + 1 < args.length) {
            confPath = args[++i].strip();
        }
    }
    if (confPath.length == 0) {
        try {
            string exeDir = buildNormalizedPath(dirName(thisExePath()));
            if (exeDir.startsWith("/usr/lib/mech/") && exists(DEFAULT_STUDIO_CONF_PATH)) {
                confPath = DEFAULT_STUDIO_CONF_PATH;
            }
        } catch (Exception) {}
    }
    if (confPath.length > 0) {
        parseStudioConfigFile(confPath, mainPort, webappPortOverride, mechlinkPort);
    }

    try {
        string envPort = environment.get("MECH_STUDIO_PORT", "").strip();
        if (envPort.length > 0) mainPort = to!ushort(envPort);
    } catch (Exception) {}
    try {
        string envWebPort = environment.get("MECH_WEBAPP_PORT", "").strip();
        if (envWebPort.length > 0) webappPortOverride = to!ushort(envWebPort);
    } catch (Exception) {}
    try {
        string envMlPort = environment.get("MECH_MECHLINK_PORT", "").strip();
        if (envMlPort.length > 0) mechlinkPort = to!int(envMlPort);
    } catch (Exception) {}
    try {
        import std.string : toLower;
        string envReqRt = environment.get("MECH_REQUIRE_RT", "").strip().toLower();
        if (envReqRt.length > 0) {
            setRequireRtMode(envReqRt == "1" || envReqRt == "true" || envReqRt == "yes" || envReqRt == "on");
        }
    } catch (Exception) {}
    initWorkspacePaths();

    for (size_t i = 1; i < args.length; i++) {
        if (args[i] == "--config" && i + 1 < args.length) {
            ++i;
        } else if (args[i] == "--safe") {
            safeMode = true;
        } else if (args[i] == "--require-rt") {
            setRequireRtMode(true);
        } else if (args[i] == "--no-require-rt") {
            setRequireRtMode(false);
        } else if (args[i] == "--pair-pin") {
            pairPinMode = true;
        } else if (args[i] == "--port" && i + 1 < args.length) {
            try { mainPort = to!ushort(args[++i]); } catch (Exception) {}
        } else if (args[i] == "--webapp-port" && i + 1 < args.length) {
            try { webappPortOverride = to!ushort(args[++i]); } catch (Exception) {}
        } else if (args[i] == "--mechlink-port" && i + 1 < args.length) {
            try { mechlinkPort = to!int(args[++i]); } catch (Exception) {}
        } else if (args[i] == "--data-dir" && i + 1 < args.length) {
            try {
                string dd = args[++i].strip();
                if (dd.length > 0) {
                    mkdirRecurse(dd);
                    g_data_dir_override = buildNormalizedPath(dd);
                    g_active_cartridge_path = "";
                    g_custom_cartridge_dir = "";
                    initWorkspacePaths();
                }
            } catch (Exception) {}
        }
    }

    if (pairPinMode) {
        import etc.c.sqlite3 : sqlite3, sqlite3_open, sqlite3_close, sqlite3_busy_timeout, SQLITE_OK;
        import std.string : toStringz;
        import storage.schema_migrate : initSchemaOnDb, ensureStarterCartridgeIfMissing, getSysKv,
            loadCartridgePinFile, detectCleanHostSlug;
        import net.auth_rbac : generateStudioBobPairingPinOnDb;
        loadCartridgePinFile();
        ensureStarterCartridgeIfMissing();
        sqlite3* pinDb = null;
        if (sqlite3_open(g_active_cartridge_path.toStringz(), &pinDb) != SQLITE_OK || pinDb is null) {
            writefln("[FATAL] Failed to open SQLite cartridge at %s", g_active_cartridge_path);
            _exit(1);
        }
        sqlite3_busy_timeout(pinDb, 5000);
        initSchemaOnDb(pinDb);
        string pin6 = generateStudioBobPairingPinOnDb(pinDb, 300);
        string stId = getSysKv(pinDb, "node_uuid", "studio-local").strip();
        string stAlias = getSysKv(pinDb, "station_alias", getSysKv(pinDb, "node_name", "")).strip();
        if (stAlias.length == 0) stAlias = detectCleanHostSlug();
        sqlite3_close(pinDb);
        if (pin6.length != 6) {
            writeln("[FATAL] Failed to generate 6-digit pairing PIN");
            _exit(1);
        }
        writefln("============================================================");
        writefln("  MECH-STUDIO MAGISTRATE PAIRING PIN (One-Time, 5 min TTL)");
        writefln("  Station Alias : %s (%s)", stAlias, stId);
        writefln("  6-Digit PIN   : %s", pin6);
        writefln("  Pair Command  : mech-bob pair %s <host>:%d --pin %s", stAlias, mainPort, pin6);
        writefln("============================================================");
        stdout.flush();
        _exit(0);
    }

    string baseDir = WORKSPACE_ROOT;
    try { if (exists(baseDir) && isDir(baseDir)) chdir(baseDir); } catch (Exception) {}

    g_safe_mode = safeMode;
    if (safeMode) g_cyclic_enabled = false;

    initBlackbox();
    recordBlackboxEvent(
        BlackboxEventType.BOOT_INIT,
        safeMode ? BlackboxSeverity.WARN : BlackboxSeverity.INFO,
        "mech_studio_server",
        safeMode ? ("BOOT_SAFE_MODE commit=" ~ MECH_GIT_COMMIT) : ("BOOT_NORMAL commit=" ~ MECH_GIT_COMMIT)
    );

    writefln("[MECH STUDIO] Booting Native Dlang Control Plane in %s (port :%d, safe=%s, commit=%s, built=%s)",
        baseDir, mainPort, safeMode, MECH_GIT_COMMIT, MECH_BUILD_UTC);
    stdout.flush();

    // 1. Initialize Lock-Free Shared Memory GVL (/dev/shm/mech_gvl)
    if (!initShmGvl(false)) {
        recordBlackboxEvent(BlackboxEventType.BOOT_INIT, BlackboxSeverity.CRITICAL, "mech_gvl", "FATAL: Failed to map /dev/shm/mech_gvl");
        writeln("[FATAL] Failed to map /dev/shm/mech_gvl");
        return;
    }

    // 2. Initialize Subsystems
    initControlLoops();
    initHalIo();
    {
        import hal.hal_mech_driver_net : startMechDriverNetBackgroundWorker;
        startMechDriverNetBackgroundWorker();
    }
    initBlockCompiler();
    initScheduler();
    initWebAppAndHmi();

    // 3. Initialize & Hydrate Active SQLite Cartridge
    initDatabaseEngine();
    recordBlackboxEvent(
        BlackboxEventType.PLC_STATE_CHANGE,
        g_safe_mode ? BlackboxSeverity.WARN : BlackboxSeverity.INFO,
        g_safe_mode ? "SAFE_MODE" : (g_cyclic_enabled ? "RUN" : "PAUSED"),
        "Initial PLC cyclic state post-hydration"
    );

    // 3a. Start Asynchronous Peer Shadow Tag Poller (/dev/shm/mech_peer_shadow)
    startPeerHmiShadowWorker();

    // 3b. Start Pure-Ethernet MechLink v1 & Mech-Mini Discovery Transceiver on UDP :12077 (background USB probing disabled)
    if (mechlinkPort > 0 && mechlinkPort <= 65535) {
        startMechMiniService(cast(ushort)mechlinkPort, false);
    }

    // 3c. Start 20ms TwinCAT-Style Hardware Operational Backplane Scan Thread
    startBackplaneScanThread();

    // 3c. Initialize & Start 50ms Visual Process Mapper Bucket-Brigade Engine
    initProcessMapper();
    startProcessMapperThread();

    // 4. Compile Native Function Blocks & Launch Real-Time Task Threads
    enforceProcessMlockAllIfRequired();
    syncAllTaskThreads();
    for (int w = 0; w < 10 && !atomicLoad(g_rt_probe_done); ++w) {
        Thread.sleep(dur!"msecs"(4));
    }
    {
        bool rtFifo = atomicLoad(g_rt_sched_fifo);
        bool rtMem  = atomicLoad(g_rt_mem_locked);
        bool rtPin  = atomicLoad(g_rt_cpu_pinned);
        int  rtErr  = atomicLoad(g_rt_last_errno);
        bool reqRt  = isRequireRtMode();
        if (rtFifo && rtMem) {
            writefln("[RT-OK] Real-time spine active (SCHED_FIFO=true, rt_mem_locked=true, rt_cpu_pinned=%s, rt_last_errno=%d)",
                rtPin, rtErr);
        } else if (reqRt) {
            writefln("[RT-FAULT] MECH_REQUIRE_RT=true: OS real-time guarantees unmet (rt_sched_fifo=%s, rt_mem_locked=%s, rt_cpu_pinned=%s, rt_last_errno=%d) — refusing physical RUN and MACHINE_ACTUATION!",
                rtFifo, rtMem, rtPin, rtErr);
            setPlcCyclicState(false, false, "RT_REQUIREMENTS_UNMET");
        } else {
            writefln("[RT-DEGRADED] Running SCHED_OTHER without locked pages (rt_sched_fifo=%s, rt_mem_locked=%s, rt_cpu_pinned=%s, rt_last_errno=%d) — HOST_ACTION and SIM_MODE remain active",
                rtFifo, rtMem, rtPin, rtErr);
        }
        stdout.flush();
    }

    // 5. Pre-build RAM JSON Snapshot for <1.0ms GET /api/state
    initHttpServerState();
    rebuildCachedStateAndTelemetry();

    // 6. Start HTTP Listeners (:12000 Main IDE + :12001 Web HMI Portal)
    ushort webPort = webappPortOverride > 0
        ? webappPortOverride
        : cast(ushort)(g_webapp.port > 0 ? g_webapp.port : 12001);
    startHttpListenerThread(mainPort, false);
    startHttpListenerThread(webPort, true);

    writefln("[MECH STUDIO] Native Dlang Server READY on 0.0.0.0:%d and Web HMI on 0.0.0.0:%d", mainPort, webPort);
    stdout.flush();

    // 7. Background Maintenance, 500ms RAM Cache Refresher, Flight Recorder, Historian & 3.0s SQLite Batch Flusher Loop
    ulong tickIter = 0;
    bool prevEffectiveRun = (g_cyclic_enabled && !g_safe_mode);

    while (!atomicLoad(g_shutdown_requested)) {
        Thread.sleep(dur!"msecs"(500));
        tickIter++;

        bool curEffectiveRun = (g_cyclic_enabled && !g_safe_mode);
        if (prevEffectiveRun && !curEffectiveRun) {
            try {
                if (g_safe_mode) {
                    halForceSafeOutputs("SAFE_MODE_TRANSITION");
                } else if (g_safe_outputs_on_pause) {
                    halForceSafeOutputs("PAUSE_TRANSITION");
                }
            } catch (Throwable) {}
        }
        prevEffectiveRun = curEffectiveRun;

        try {
            import runtime.job_queue : pollQueueShmCommands;
            import runtime.control_plane : flushFlightRingToSqlite;
            import runtime.autonomous_rules : evaluateAutonomousRulesTick1Hz;
            import net.routes_bob : tickBobRemoteDeadmanLease;
            flushPendingHalSafeZeroEvents();
            tickServerHmiPulseReleases();
            tickBobRemoteDeadmanLease();
            pollQueueShmCommands();
            if (tickIter % 2 == 0) {
                evaluateAutonomousRulesTick1Hz();
                flushFlightRingToSqlite(g_db);
                updateHostTelemetryInRam();
                recordFlightTick();
                flushDirtyDataFramesShmSnapshot();
            }
            rebuildCachedStateAndTelemetry();
        } catch (Throwable) {}

        // Every 3.0 seconds (6 * 500ms): batch-flush dirty retentive GVL tags, task telemetry, block stats, and logs to SQLite
        if (tickIter % 6 == 0) {
            try {
                flushDirtyRuntimeToSqlite();
            } catch (Throwable) {}
        }

        // Every 30.0 seconds (60 * 500ms): dlclose()+unlink retired Function Block .so handles & compact GC/glibc arenas
        if (tickIter % 60 == 0) {
            try {
                sweepRetiredDlHandles();
            } catch (Throwable) {}
            try {
                import core.memory : GC;
                GC.collect();
                GC.minimize();
                malloc_trim(0);
            } catch (Throwable) {}
        }

        // Every 15.0 seconds (30 * 500ms): verify and persist all RETAINED globals to SQLite
        if (tickIter % 30 == 0) {
            try {
                persistRetainedGlobalsToSqlite();
            } catch (Throwable) {}
        }

        // Every 5.0 seconds (10 * 500ms): Auto-Historian periodic snapshot
        if (tickIter % 10 == 0 && g_historian.enabled) {
            try {
                logHistorianBatch();
            } catch (Throwable) {}
        }
    }

    // ---------------------------------------------------------------------
    // Pass 3: Graceful shutdown fail-safe sequence (systemctl stop/restart, SIGINT, SIGHUP).
    // 1. Stop new Master Task scans and wait (<= 1 s) for in-flight scans to leave their .so code.
    // 2. Drive every DO/relay to its fail-safe state on the real hardware and freeze output writes,
    //    so a heater relay is never left energized while the controller is down.
    // 3. Persist retentive globals and runtime telemetry.
    // ---------------------------------------------------------------------
    writeln("[MECH STUDIO] Graceful shutdown: stopping task scans, de-energizing outputs...");
    stdout.flush();
    g_cyclic_enabled = false;
    try { quiesceAllTaskThreads(); } catch (Throwable) {}
    for (int w = 0; w < 50; w++) {
        bool anyRunning = false;
        try {
            synchronized (g_task_mutex) {
                foreach (ref t; g_tasks) {
                    if (t.is_running) { anyRunning = true; break; }
                }
            }
        } catch (Throwable) {}
        if (!anyRunning) break;
        Thread.sleep(dur!"msecs"(20));
    }
    try {
        unloadAllBlockSos();
        forceAllOutputsSafeOff();
        stopPortSniffer();
        stopMechMiniService();
        flushDirtyDataFramesShmSnapshot();
    } catch (Throwable) {}

    try {
        import runtime.control_plane : flushFlightRingToSqlite;
        flushFlightRingToSqlite(g_db);
        persistRetainedGlobalsToSqlite();
        flushDirtyRuntimeToSqlite();
    } catch (Throwable) {}
    recordBlackboxEvent(
        BlackboxEventType.SHUTDOWN_CLEAN,
        BlackboxSeverity.INFO,
        "mech_studio_server",
        "Graceful shutdown complete (outputs safe, retentive state persisted)"
    );
    writeln("[MECH STUDIO] Shutdown complete (outputs safe, retentive state persisted).");
    stdout.flush();
    _exit(0);
}
