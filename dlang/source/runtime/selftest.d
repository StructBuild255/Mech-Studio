module runtime.selftest;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.thread : Thread;
import core.time : dur, MonoTime;
import core.stdc.fenv : fenv_t, fegetenv, fesetenv, feclearexcept, fetestexcept, feraiseexcept, FE_ALL_EXCEPT, FE_DIVBYZERO;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.dlfcn : dlopen, dlsym, dlclose, RTLD_NOW, RTLD_LOCAL;
import core.sys.posix.fcntl : open, fcntl, O_RDWR, O_CREAT, O_TRUNC, O_NONBLOCK, F_GETFL, F_SETFL;
import core.sys.posix.poll : pollfd, poll, POLLIN;
import core.sys.posix.sys.socket : socket, bind, getsockname, sendto, recvfrom, sockaddr, socklen_t, AF_INET, SOCK_DGRAM;
import core.sys.posix.netinet.in_ : sockaddr_in, htons, ntohs;
import core.sys.posix.arpa.inet : inet_addr;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, stat, fchmod;
import core.sys.posix.unistd : close, ftruncate, getpid;
import core.sys.posix.signal : SIGFPE, SIGUSR2, raise;
import core.sys.posix.setjmp : sigjmp_buf;
import std.conv : octal, to;
import std.file : exists, mkdirRecurse, rmdirRecurse, write;
import std.format : format;
import std.json;
import std.math : fabs;
import std.path : buildPath;
import std.process : execute;
import std.stdio : writeln, writefln, stderr, stdout;
import std.string : fromStringz, toStringz, strip;

import shm_gvl;
import storage.schema_migrate, storage.cartridge_hydrate, storage.snapshot_vault, storage.historian_outbox;
import webapp_hmi : g_hmi_cfg, g_hmi_mutex;
import net.http_core, net.auth_rbac, net.routes_hmi_webapp, net.routes_studio, net.routes_hal_mesh, net.routes_devices_db, net.routes_fleet;
import runtime.sandbox_exec : WatchdogTimeoutError, mech_watchdog_poll, mech_check_watchdog,
    mechBlockFaultSignalHandler, installBlockFaultSignalHandlers, __sigsetjmp;
import runtime.blackbox;
import runtime.job_queue;
import runtime.motion_primitives : FB_PID, FB_Axis;
import runtime.sdk_codegen : generateMechSdkFiles;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import scheduler : g_cyclic_enabled, g_safe_mode;

private void assertSelfTest(bool cond, lazy string msg) {
    if (!cond) {
        throw new Exception(msg);
    }
}

private void testShmSlotSeqlockAndForcedGuard(string workDir) {
    // 1a. Verify compile-time & runtime v2 struct layout invariants
    static assert(ShmVarSlot.sizeof == 360);
    static assert(ShmVarSlot.alignof == 8);
    static assert(MechShmHeader.sizeof == 1024);
    static assert(MechShmLayout.sizeof == MECH_SHM_TOTAL_BYTES);
    assertSelfTest(ShmVarSlot.sizeof == 360 && ShmVarSlot.alignof == 8, "ShmVarSlot v2 size/alignment mismatch");
    assertSelfTest(g_watcher_q_mutex !is null && g_watcher_q_cond !is null, "Watcher queue Condition not initialized by initCoreSync");

    // 1b. Map isolated MechShmLayout inside /tmp/mech_selftest_<pid> (never touches /dev/shm/mech_gvl)
    string shmTestPath = buildPath(workDir, "shm_gvl_selftest");
    int fd = open(shmTestPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(fd >= 0, "Failed to open isolated shm_gvl_selftest file");
    fchmod(fd, octal!600);
    assertSelfTest(ftruncate(fd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_selftest");

    auto prevShm = g_mech_shm;
    auto prevWatchers = g_watchers.dup;
    g_mech_shm = cast(MechShmLayout*)mapped;
    scope(exit) {
        g_watchers = prevWatchers;
        resetShmGlobals();
        g_mech_shm = prevShm;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();

    int slot0 = registerOrUpdateGlobal("temp_f", "float", "70.0", 0, "Selftest PV", "00:00:00", "70.0", 0, false, false, "THERMOSTAT", "read_write");
    int slot1 = registerOrUpdateGlobal("forced_sp", "float", "72.0", 0, "Selftest SP", "00:00:00", "72.0", 0, false, false, "THERMOSTAT", "read_write");
    assertSelfTest(slot0 == 0 && slot1 == 1, "Failed to allocate isolated SHM test slots");

    // 1c. Multi-threaded seqlock stress test (writer + reader concurrent verification)
    shared bool writerDone = false;
    shared bool tornDetected = false;
    enum int ITERS = 4000;

    auto writerThr = new Thread({
        for (int k = 1; k <= ITERS; k++) {
            string s = format("VAL_%d", k);
            auto slot = &g_mech_shm.globals[slot0];
            shmBeginSlotWrite(slot);
            slot.num_val = cast(double)k;
            slot.int_val = cast(long)k;
            shmCopyFixedStr(slot.str_val, s);
            shmEndSlotWrite(slot);
        }
        atomicStore(writerDone, true);
    });

    auto readerThr = new Thread({
        char[240] rbuf;
        while (!atomicLoad(writerDone)) {
            double fn = 0.0;
            long inum = 0;
            shmReadSlotSnapshot(&g_mech_shm.globals[slot0], fn, inum, rbuf);
            string sv = fromStringz(rbuf.ptr).idup;
            if (sv.length >= 4 && sv[0 .. 4] == "VAL_") {
                long parsed = -1;
                try { parsed = to!long(sv[4 .. $]); } catch (Exception) { parsed = -999; }
                if (parsed != inum || cast(long)fn != inum) {
                    atomicStore(tornDetected, true);
                    break;
                }
            }
        }
    });

    writerThr.start();
    readerThr.start();
    writerThr.join();
    readerThr.join();
    assertSelfTest(!atomicLoad(tornDetected), "Seqlock torn read detected under concurrent stress");
    assertSelfTest(fabs(mech_gvl_get_float("THERMOSTAT.temp_f") - cast(double)ITERS) < 1e-6, "Final seqlock float value mismatch");

    // 1d. Forced guard + forcedGlobalsCount / unforceAllGlobals pre-force restoration (F-22)
    assertSelfTest(forcedGlobalsCount() == 0, "Expected forcedGlobalsCount() == 0 initially");
    mech_gvl_set_float("THERMOSTAT.forced_sp", 64.5);
    assertSelfTest(setGlobalForceState("THERMOSTAT.forced_sp", true, "88.5", true), "setGlobalForceState(true) failed");
    assertSelfTest(forcedGlobalsCount() == 1, "Expected forcedGlobalsCount() == 1 after force");
    assertSelfTest(fabs(mech_gvl_get_float("THERMOSTAT.forced_sp") - 88.5) < 1e-6, "Forced initial value not applied");
    mech_gvl_set_float("THERMOSTAT.forced_sp", 41.0); // Must be rejected while forced!
    assertSelfTest(fabs(mech_gvl_get_float("THERMOSTAT.forced_sp") - 88.5) < 1e-6, "Forced guard failed to block runtime write");
    assertSelfTest(unforceAllGlobals() == 1 && forcedGlobalsCount() == 0, "unforceAllGlobals failed to clear forced slot");
    assertSelfTest(fabs(mech_gvl_get_float("THERMOSTAT.forced_sp") - 64.5) < 1e-6, "unforceAllGlobals did not restore pre-force value 64.5");
    mech_gvl_set_float("THERMOSTAT.forced_sp", 73.25);
    assertSelfTest(fabs(mech_gvl_get_float("THERMOSTAT.forced_sp") - 73.25) < 1e-6, "Unforced write did not succeed");

    // 1e. Wave 1 (a)+(b): STALE/FAULT preservation under updateGlobalQualities(), isGlobalStale(),
    //     atomic single-seqlock (+2) FAULT write, and watcher suppression on FAULT (F-11)
    WatcherRuntime wt;
    wt.id           = 1;
    wt.name         = "temp_hi_watch";
    wt.var_name     = "THERMOSTAT.temp_f";
    wt.condition    = "ABOVE_THRESHOLD";
    wt.threshold    = "100.0";
    wt.target_block = "NONE";
    wt.enabled      = true;
    g_watchers      = [wt];

    mech_gvl_set_float_slot(slot0, 70.0);
    assertSelfTest(g_mech_shm.globals[slot0].quality == GVL_QUALITY_GOOD && !isGlobalStale("THERMOSTAT.temp_f"),
        "Expected GOOD quality and !isGlobalStale after normal float write");

    uint seqBeforeFault = atomicLoad(g_mech_shm.globals[slot0].seq);
    mech_gvl_set_float_slot_with_quality(slot0, 9999.0, GVL_QUALITY_FAULT);
    uint seqAfterFault = atomicLoad(g_mech_shm.globals[slot0].seq);
    assertSelfTest(seqAfterFault - seqBeforeFault == 2U,
        format("Expected exact +2 single-seqlock increment on FAULT write, got +%u", seqAfterFault - seqBeforeFault));
    assertSelfTest(g_mech_shm.globals[slot0].quality == GVL_QUALITY_FAULT,
        "Expected GVL_QUALITY_FAULT after mech_gvl_set_float_slot_with_quality");
    assertSelfTest(isGlobalStale("THERMOSTAT.temp_f"),
        "isGlobalStale() must return true when quality == GVL_QUALITY_FAULT");
    assertSelfTest(g_watchers[0].trigger_count == 0,
        "Watcher falsely fired on open-wire FAULT sentinel value 9999.0!");

    // updateGlobalQualities() must NEVER overwrite GVL_QUALITY_FAULT or GVL_QUALITY_STALE when stale_timeout_ms == 0
    updateGlobalQualities();
    assertSelfTest(g_mech_shm.globals[slot0].quality == GVL_QUALITY_FAULT && isGlobalStale("THERMOSTAT.temp_f"),
        "updateGlobalQualities() overwrote GVL_QUALITY_FAULT on slot with stale_timeout_ms == 0!");

    mech_gvl_set_float_slot_with_quality(slot0, 70.0, GVL_QUALITY_STALE);
    updateGlobalQualities();
    assertSelfTest(g_mech_shm.globals[slot0].quality == GVL_QUALITY_STALE && isGlobalStale("THERMOSTAT.temp_f"),
        "updateGlobalQualities() overwrote GVL_QUALITY_STALE on slot with stale_timeout_ms == 0!");

    // Normal GOOD write clears fault/stale and fires watcher normally
    mech_gvl_set_float_slot_with_quality(slot0, 125.0, GVL_QUALITY_GOOD);
    assertSelfTest(g_mech_shm.globals[slot0].quality == GVL_QUALITY_GOOD && !isGlobalStale("THERMOSTAT.temp_f"),
        "GOOD write did not restore GVL_QUALITY_GOOD / !isGlobalStale");
    assertSelfTest(g_watchers[0].trigger_count == 1,
        "Watcher failed to fire on valid GOOD threshold crossing");
}

private void testNativeSoSigfpeTrapAndFenv(string workDir) {
    string dSrc = buildPath(workDir, "selftest_fpe.d");
    string soOut = buildPath(workDir, "libselftest_fpe.so");
    write(dSrc, q{
module selftest_fpe;
import core.stdc.fenv : feraiseexcept, FE_DIVBYZERO;
import core.sys.posix.signal : raise, SIGFPE;
export extern(C) int mech_selftest_trigger_fpe(int zeroDenom) nothrow @nogc {
    feraiseexcept(FE_DIVBYZERO);
    version (X86_64) {
        return 100 / zeroDenom;
    } else {
        raise(SIGFPE);
        return 0;
    }
}
});

    auto comp = execute([
        "ldc2", "-betterC", "-O0", "-shared", "--relocation-model=pic",
        "-od=" ~ workDir, dSrc, "-of=" ~ soOut
    ]);
    assertSelfTest(comp.status == 0 && exists(soOut), "Failed to compile selftest .so: " ~ comp.output);

    void* h = dlopen(soOut.toStringz(), RTLD_NOW | RTLD_LOCAL);
    assertSelfTest(h !is null, "dlopen failed on libselftest_fpe.so");
    scope(exit) dlclose(h);

    alias FpeFn = extern(C) int function(int) nothrow @nogc;
    auto fn = cast(FpeFn)dlsym(h, "mech_selftest_trigger_fpe");
    assertSelfTest(fn !is null, "dlsym(mech_selftest_trigger_fpe) failed");

    installBlockFaultSignalHandlers();
    fenv_t savedFenv;
    assertSelfTest(feclearexcept(FE_ALL_EXCEPT) == 0, "Initial feclearexcept failed");
    fegetenv(&savedFenv);

    bool prevInExec = tls_in_block_exec;
    int prevSig = tls_fault_sig;
    sigjmp_buf prevJmp = tls_fault_jmp;
    scope(exit) {
        tls_in_block_exec = prevInExec;
        tls_fault_sig = prevSig;
        tls_fault_jmp = prevJmp;
    }

    int caughtSig = 0;
    tls_fault_sig = 0;
    int jmpRc = __sigsetjmp(tls_fault_jmp.ptr, 1);
    if (jmpRc == 0) {
        tls_in_block_exec = true;
        int dummy = fn(0);
        tls_in_block_exec = false;
        assertSelfTest(dummy == -999999, "Division by zero did not trap with SIGFPE");
    } else {
        tls_in_block_exec = false;
        caughtSig = jmpRc;
        fesetenv(&savedFenv);
        int clrRc = feclearexcept(FE_ALL_EXCEPT);
        assertSelfTest(clrRc == 0, "feclearexcept(FE_ALL_EXCEPT) returned non-zero");
    }

    assertSelfTest(caughtSig == SIGFPE, format("Expected SIGFPE (%d), caught %d", SIGFPE, caughtSig));
    assertSelfTest(fetestexcept(FE_ALL_EXCEPT) == 0, "Floating-point sticky exceptions not clean after recovery");
}

private void testCooperativeWatchdogAbort() {
    bool prevInExec = tls_in_block_exec;
    bool prevWd = tls_watchdog_expired;
    int prevCrit = tls_sdk_critical_depth;
    scope(exit) {
        tls_in_block_exec = prevInExec;
        tls_watchdog_expired = prevWd;
        tls_sdk_critical_depth = prevCrit;
    }

    tls_in_block_exec = true;
    tls_watchdog_expired = false;
    tls_sdk_critical_depth = 0;
    assertSelfTest(mech_watchdog_poll() == 0, "Watchdog poll should be 0 before signal");
    mech_check_watchdog(); // Must not throw

    // Simulate cooperative SIGUSR2 watchdog signal handler
    mechBlockFaultSignalHandler(SIGUSR2, null, null);
    assertSelfTest(tls_watchdog_expired, "SIGUSR2 handler did not set tls_watchdog_expired");

    // Verify critical section defers cooperative unwind so mutexes/fds cannot leak
    enterSdkCritical();
    assertSelfTest(mech_watchdog_poll() == 0, "Watchdog poll must defer while tls_sdk_critical_depth > 0");
    mech_check_watchdog(); // Must not throw inside critical section
    exitSdkCritical();

    assertSelfTest(mech_watchdog_poll() == 1, "Watchdog poll must be 1 after exiting critical section");
    bool caughtTimeout = false;
    try {
        mech_check_watchdog();
    } catch (WatchdogTimeoutError) {
        caughtTimeout = true;
    }
    assertSelfTest(caughtTimeout, "mech_check_watchdog() did not throw WatchdogTimeoutError");
}

private void testAuthRbacAndHmiWritabilityMatrix(string workDir) {
    // Map isolated SHM for HMI global access_scope checks
    string shmTestPath = buildPath(workDir, "shm_rbac_selftest");
    int fd = open(shmTestPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(fd >= 0, "Failed to open shm_rbac_selftest");
    ftruncate(fd, MECH_SHM_TOTAL_BYTES);
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_rbac_selftest");

    bool prevHttpInit = g_http_state_initialized;
    string prevLocalTok = g_local_api_token;
    string prevMgrTok = g_manager_token;
    string prevUuid = g_node_uuid;
    auto prevShm = g_mech_shm;
    auto prevDevices = g_devices;
    auto prevKeys = g_api_keys;
    auto prevHmiCfg = g_hmi_cfg;

    g_http_state_initialized = true;
    g_local_api_token = "selftest_local_admin_tok_0123456789abcdef";
    g_manager_token   = "selftest_manager_tok_0123456789abcdef0000";
    g_node_uuid       = "00000000-0000-4000-8000-000000000001";
    g_mech_shm        = cast(MechShmLayout*)mapped;

    scope(exit) {
        resetShmGlobals();
        g_mech_shm = prevShm;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
        g_devices = prevDevices;
        g_api_keys = prevKeys;
        g_hmi_cfg = prevHmiCfg;
        g_local_api_token = prevLocalTok;
        g_manager_token = prevMgrTok;
        g_node_uuid = prevUuid;
        g_http_state_initialized = prevHttpInit;
    }

    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    resetShmGlobals();

    enum string PEER_TOK = "selftest_paired_peer_tok_abcdef0123456789";
    enum string RO_KEY   = "selftest_readonly_apikey_abcdef0123456789";
    enum string OP_KEY   = "selftest_operator_apikey_abcdef0123456789";

    DeviceDef peerDev;
    peerDev.name = "edge_node_01";
    peerDev.protocol = "MECH_PEER";
    peerDev.sub_protocol = "MECH_PEER";
    peerDev.address = "10.77.0.2";
    peerDev.paired = true;
    peerDev.api_token = PEER_TOK;
    g_devices = [peerDev];

    ApiKeyRecord roRec;
    roRec.name = "ro_key";
    roRec.key_token = RO_KEY;
    roRec.role = "READONLY";
    ApiKeyRecord opRec;
    opRec.name = "op_key";
    opRec.key_token = OP_KEY;
    opRec.role = "OPERATOR";
    g_api_keys = [roRec, opRec];

    static HttpRequest makeReq(string method, string path, string tok) {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = "10.77.0.3";
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        return r;
    }

    string authErr;
    int status = 0;

    // Peer token MUST pass /api/rpc/gvl, MUST fail admin & Studio session routes!
    auto rPeerRpc = makeReq("POST", "/api/rpc/gvl", PEER_TOK);
    assertSelfTest(isAuthenticatedFleetRpcRequest(rPeerRpc, authErr, status), "Paired peer token rejected on /api/rpc/gvl");

    foreach (adminPath; ["/api/fleet/ota", "/api/admin/user/save", "/api/terminal/exec", "/api/state"]) {
        auto rPeerAdmin = makeReq("POST", adminPath, PEER_TOK);
        assertSelfTest(!isAuthenticatedFleetOrLocalSession(rPeerAdmin, false, authErr, status),
            "Paired peer token must NOT pass Studio/Admin gate on " ~ adminPath);
        assertSelfTest(status == 403, "Expected HTTP 403 for peer token on " ~ adminPath);
    }

    // READONLY API key passes GET /api/diagnostics/blackbox, fails POST /api/gvl/set & /api/admin/user/save
    auto rRoDiag = makeReq("GET", "/api/diagnostics/blackbox", RO_KEY);
    assertSelfTest(isAuthenticatedFleetOrLocalSession(rRoDiag, false, authErr, status), "READONLY key failed GET /api/diagnostics/blackbox");
    auto rRoWrite = makeReq("POST", "/api/gvl/set", RO_KEY);
    assertSelfTest(!isAuthenticatedFleetOrLocalSession(rRoWrite, false, authErr, status) && status == 403, "READONLY key must fail POST /api/gvl/set");

    // OPERATOR API key passes POST /api/gvl/set, fails POST /api/system/update
    auto rOpWrite = makeReq("POST", "/api/gvl/set", OP_KEY);
    assertSelfTest(isAuthenticatedFleetOrLocalSession(rOpWrite, false, authErr, status), "OPERATOR key failed POST /api/gvl/set");
    auto rOpAdmin = makeReq("POST", "/api/system/update", OP_KEY);
    assertSelfTest(!isAuthenticatedFleetOrLocalSession(rOpAdmin, false, authErr, status) && status == 403, "OPERATOR key must fail POST /api/system/update");

    // Local node token passes admin routes
    auto rLocalAdmin = makeReq("POST", "/api/system/update", g_local_api_token);
    assertSelfTest(isAuthenticatedFleetOrLocalSession(rLocalAdmin, true, authErr, status), "Local token failed admin route");

    // HMI widget writability matrix (:12001 guard)
    registerOrUpdateGlobal("gauge_tag", "float", "50.0", 0, "", "", "50.0", 0, false, false, "THERMOSTAT", "read_write");
    registerOrUpdateGlobal("hoa_mode", "int", "2", 0, "", "", "2", 0, false, false, "THERMOSTAT", "read_write");
    registerOrUpdateGlobal("ro_setpoint", "float", "70.0", 0, "", "", "70.0", 0, false, false, "THERMOSTAT", "read_only");
    registerOrUpdateGlobal("priv_secret", "str", "xyz", 0, "", "", "xyz", 0, false, false, "THERMOSTAT", "private");

    synchronized (g_hmi_mutex) {
        g_hmi_cfg = parseJSON(`{
            "widgets": [
                {"id":"w_gauge","type":"custom_speed_dial","bind_global":"THERMOSTAT.gauge_tag"},
                {"id":"w_readout","type":"gui_readout","bind_global":"THERMOSTAT.gauge_tag"},
                {"id":"w_hoa","type":"custom_hoa_switch","bind_global":"THERMOSTAT.hoa_mode"},
                {"id":"w_ro_spin","type":"gui_spinner","bind_global":"THERMOSTAT.ro_setpoint"},
                {"id":"w_priv_btn","type":"gui_button","bind_global":"THERMOSTAT.priv_secret"},
                {"id":"w_peer_sp","type":"gui_slider_bar","bind_global":"peer:edge_node_01:THERMOSTAT.sp"},
                {"id":"w_peer_pv","type":"custom_sparkline","bind_global":"peer:edge_node_01:THERMOSTAT.pv"}
            ]
        }`);
    }

    assertSelfTest(!isGlobalWritableByHmiWidget("THERMOSTAT.gauge_tag"), "Read-only gauge must NOT unlock :12001 writes");
    assertSelfTest(isGlobalWritableByHmiWidget("THERMOSTAT.hoa_mode"), "custom_hoa_switch + read_write global must allow :12001 writes");
    assertSelfTest(!isGlobalWritableByHmiWidget("THERMOSTAT.ro_setpoint"), "read_only access_scope must block :12001 writes even on interactive spinner");
    assertSelfTest(!isGlobalWritableByHmiWidget("THERMOSTAT.priv_secret"), "private access_scope must block :12001 writes");
    assertSelfTest(isGlobalWritableByHmiWidget("peer:edge_node_01:THERMOSTAT.sp"), "Interactive peer: slider must allow :12001 writes");
    assertSelfTest(!isGlobalWritableByHmiWidget("peer:edge_node_01:THERMOSTAT.pv"), "Read-only peer: sparkline must block :12001 writes");
}

private void testSqliteBackupAndBlackboxWrap(string workDir) {
    // 5a. sqlite3_backup online snapshot staging test
    string srcPath = buildPath(workDir, "cartridge_src.sqlite");
    string snapPath = buildPath(workDir, "cartridge_snap.sqlite");

    sqlite3* srcDb = null;
    assertSelfTest(sqlite3_open(srcPath.toStringz(), &srcDb) == SQLITE_OK && srcDb !is null, "sqlite3_open failed on srcDb");
    scope(exit) { if (srcDb !is null) sqlite3_close(srcDb); }

    execSql(srcDb, "PRAGMA journal_mode=WAL; CREATE TABLE selftest_kv (k TEXT PRIMARY KEY, v TEXT);");
    execSql(srcDb, "INSERT INTO selftest_kv (k, v) VALUES ('alpha', '100'), ('beta', '200'), ('gamma', '300');");

    string bakErr;
    assertSelfTest(sqliteBackupConnToFile(srcDb, snapPath, bakErr), "sqliteBackupConnToFile failed: " ~ bakErr);
    assertSelfTest(exists(snapPath), "Snapshot file missing after sqliteBackupConnToFile");

    stat_t snapSt;
    assertSelfTest(stat(snapPath.toStringz(), &snapSt) == 0 && (snapSt.st_mode & octal!777) == octal!600,
        "Snapshot SQLite permissions must be 0600");

    sqlite3* checkDb = null;
    assertSelfTest(sqlite3_open(snapPath.toStringz(), &checkDb) == SQLITE_OK && checkDb !is null, "Failed to open staged SQLite backup");
    scope(exit) { if (checkDb !is null) sqlite3_close(checkDb); }

    sqlite3_stmt* st = null;
    long rowCnt = 0;
    if (sqlite3_prepare_v2(checkDb, "SELECT COUNT(*) FROM selftest_kv;", -1, &st, null) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) rowCnt = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    assertSelfTest(rowCnt == 3, format("Expected 3 rows in staged SQLite backup, got %d", rowCnt));

    // 5b. Blackbox 256 KB ring-buffer wraparound + restart persistence test
    auto prevBbImg = g_blackbox_img;
    string prevBbPath = g_blackbox_active_path;
    g_blackbox_img = null;
    scope(exit) {
        if (g_blackbox_img !is null) {
            munmap(g_blackbox_img, MECH_BLACKBOX_BYTES);
        }
        g_blackbox_img = prevBbImg;
        g_blackbox_active_path = prevBbPath;
    }

    string bbPath = buildPath(workDir, "mech_blackbox_selftest");
    assertSelfTest(initBlackbox(bbPath, true), "initBlackbox failed on isolated file");

    stat_t bbSt;
    assertSelfTest(stat(bbPath.toStringz(), &bbSt) == 0, "stat failed on mech_blackbox_selftest");
    assertSelfTest(cast(size_t)bbSt.st_size == MECH_BLACKBOX_BYTES, "Blackbox file size != 262144 bytes");
    assertSelfTest((bbSt.st_mode & octal!777) == octal!600, "Blackbox permissions must be 0600");

    enum ulong WRAP_EVENTS = MECH_BLACKBOX_SLOTS + 230; // 1,250 > 1,020 slots
    for (ulong i = 0; i < WRAP_EVENTS; i++) {
        string subj = format("evt_%d", i);
        ushort sev = (i % 250 == 0) ? BlackboxSeverity.FAULT : BlackboxSeverity.INFO;
        recordBlackboxEvent(BlackboxEventType.SCAN_JITTER_SPIKE, sev, subj, "wrap_test", cast(int)(i & 15), i * 10UL, 0);
    }
    assertSelfTest(atomicLoad(g_blackbox_img.header.total_events) == WRAP_EVENTS, "Blackbox total_events mismatch after wrap");

    // Simulate process restart re-attaching without clearing magic-stamped ring
    munmap(g_blackbox_img, MECH_BLACKBOX_BYTES);
    g_blackbox_img = null;
    g_blackbox_active_path = "";
    assertSelfTest(initBlackbox(bbPath, false), "initBlackbox restart re-attach failed");
    assertSelfTest(atomicLoad(g_blackbox_img.header.restart_count) == 2U, "Blackbox restart_count did not increment to 2");
    assertSelfTest(atomicLoad(g_blackbox_img.header.total_events) == WRAP_EVENTS, "Blackbox cleared history on restart");

    JSONValue diag = buildBlackboxDiagnosticsJson(8);
    assertSelfTest("ok" in diag && diag["ok"].type == JSONType.true_, "buildBlackboxDiagnosticsJson returned not ok");
    assertSelfTest(diag["events"].array.length == 8, "Expected 8 newest events from wrapped blackbox");
    assertSelfTest(diag["events"].array[0]["subject"].str == format("evt_%d", WRAP_EVENTS - 1),
        "Newest wrapped blackbox entry subject mismatch: " ~ diag["events"].array[0]["subject"].str);
}

private void testJobQueueAndShmAutoAdvance(string workDir) {
    string dbPath = buildPath(workDir, "cartridge_queue.sqlite");
    sqlite3* qDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &qDb) == SQLITE_OK && qDb !is null, "sqlite3_open failed on cartridge_queue.sqlite");
    scope(exit) { if (qDb !is null) sqlite3_close(qDb); }

    initSchemaOnDb(qDb);

    string shmQueuePath = buildPath(workDir, "shm_gvl_queue_selftest");
    int fd = open(shmQueuePath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(fd >= 0, "Failed to open shm_gvl_queue_selftest");
    fchmod(fd, octal!600);
    assertSelfTest(ftruncate(fd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_queue_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_queue_selftest");

    auto prevShm = g_mech_shm;
    auto prevWatchers = g_watchers.dup;
    g_mech_shm = cast(MechShmLayout*)mapped;
    scope(exit) {
        g_watchers = prevWatchers;
        resetShmGlobals();
        g_mech_shm = prevShm;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();

    ensureQueueGlobalsInShm(qDb);
    syncQueueStateToShm(qDb);
    assertSelfTest(mech_gvl_get_bool("QUEUE.has_active") == 0, "Empty queue must start with QUEUE.has_active == false");

    // 6a. Scan built-in barcode preset JOB-101 -> activates row 1 (Frame Upright @ 64.375, qty 4)
    int httpStatus = 0;
    JSONValue st1 = scanQueueBarcodeOnDb(qDb, "JOB-101", httpStatus);
    assertSelfTest(httpStatus == 200 && st1["ok"].type == JSONType.true_, "scanQueueBarcodeOnDb(JOB-101) failed");
    assertSelfTest(st1["summary"]["total"].integer == 3, "Expected 3 rows in JOB-101 preset");
    assertSelfTest(mech_gvl_get_bool("QUEUE.has_active") == 1, "QUEUE.has_active must be true after JOB-101 scan");
    assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 64.375) < 1e-6, "Expected QUEUE.target_pos == 64.375 on row 1");
    assertSelfTest(mech_gvl_get_int("QUEUE.qty_req") == 4 && mech_gvl_get_int("QUEUE.qty_done") == 0, "Row 1 qty_req/qty_done mismatch");

    long row2Id = st1["items"].array[1]["id"].integer;

    // 6b. Pulse QUEUE.cmd_complete 4 times -> verify reset + auto-advance to row 2 (Top Crossbar @ 38.5)
    for (int cut = 1; cut <= 4; cut++) {
        mech_gvl_set_bool("QUEUE.cmd_complete", 1);
        pollQueueShmCommands(qDb);
        assertSelfTest(mech_gvl_get_bool("QUEUE.cmd_complete") == 0, "QUEUE.cmd_complete must auto-reset after rising edge");
        if (cut < 4) {
            assertSelfTest(mech_gvl_get_int("QUEUE.qty_done") == cut, format("Expected qty_done=%d after cut %d", cut, cut));
            assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 64.375) < 1e-6, "Row 1 must stay active until qty_done == qty_req");
        } else {
            assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 38.5) < 1e-6,
                format("Expected auto-advance to 38.5 on 4th cut, got %.4f", mech_gvl_get_float("QUEUE.target_pos")));
            assertSelfTest(mech_gvl_get_int("QUEUE.qty_req") == 2 && mech_gvl_get_int("QUEUE.qty_done") == 0,
                "Row 2 qty_req/qty_done mismatch after auto-advance");
        }
    }

    // 6c. Pulse QUEUE.cmd_next -> advances to row 3 (Gusset Brace @ 14.25), then tap-select row 2 back to 38.5
    mech_gvl_set_bool("QUEUE.cmd_next", 1);
    pollQueueShmCommands(qDb);
    assertSelfTest(mech_gvl_get_bool("QUEUE.cmd_next") == 0, "QUEUE.cmd_next must auto-reset");
    assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 14.25) < 1e-6, "Expected QUEUE.target_pos == 14.25 after cmd_next");

    JSONValue selSt = selectQueueRowOnDb(qDb, row2Id, httpStatus);
    assertSelfTest(httpStatus == 200 && selSt["active_id"].integer == row2Id, "selectQueueRowOnDb failed");
    assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 38.5) < 1e-6, "Expected QUEUE.target_pos == 38.5 after row select");

    // 6d. Inline 2D barcode scan + clear
    JSONValue inlSt = scanQueueBarcodeOnDb(qDb, "JOB-909:Rail@120.25x2,Bracket@12.5x1", httpStatus);
    assertSelfTest(httpStatus == 200 && inlSt["summary"]["total"].integer == 2, "Inline barcode scan failed");
    assertSelfTest(fabs(mech_gvl_get_float("QUEUE.target_pos") - 120.25) < 1e-6, "Inline barcode active target_pos mismatch");

    clearQueueRowsOnDb(qDb, "all", httpStatus);
    assertSelfTest(httpStatus == 200 && mech_gvl_get_bool("QUEUE.has_active") == 0, "clearQueueRowsOnDb(all) must clear active state");
}

private void joinThreadQuietly(Thread t) nothrow {
    try {
        if (t !is null) t.join(false);
    } catch (Throwable) {}
}

private void testMechMiniUdpDiscoveryAdoptAndWatchdog(string workDir) {
    // 7a. Verify wire struct packing & COBS round-trip framing
    static assert(MechMiniHeader.sizeof     == 16);
    static assert(MechMiniHelloFixed.sizeof == 24);
    static assert(MechMiniSlotDesc.sizeof   == 16);
    static assert(MechMiniChanDesc.sizeof   == 12);
    static assert(MechMiniAssignIp.sizeof   == 16);
    static assert(MechMiniIoReqFixed.sizeof == 28);
    static assert(MechMiniIoAckFixed.sizeof == 28);

    ubyte[12] rawSample = [0x4D, 0x4D, 0x00, 0x01, 0x00, 0x00, 0xAA, 0x55, 0x00, 0xFF, 0x12, 0x34];
    ubyte[32] cobsEnc;
    ubyte[32] cobsDec;
    size_t encLen = mmCobsEncodeWithDelim(rawSample[], cobsEnc[]);
    assertSelfTest(encLen > rawSample.length && cobsEnc[encLen - 1] == 0x00, "COBS delimiter missing");
    foreach (b; cobsEnc[0 .. encLen - 1]) {
        assertSelfTest(b != 0x00, "COBS payload contained zero byte");
    }
    size_t decLen = mmCobsDecode(cobsEnc[0 .. encLen - 1], cobsDec[]);
    assertSelfTest(decLen == rawSample.length && cobsDec[0 .. decLen] == rawSample[], "COBS round-trip mismatch");

    // 7b. Isolated SQLite + SHM + Loopback Dedicated Local I/O service (USB probing disabled so host TTYs are untouched)
    string dbPath = buildPath(workDir, "cartridge_mech_mini.sqlite");
    sqlite3* mmDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &mmDb) == SQLITE_OK && mmDb !is null, "sqlite3_open failed on cartridge_mech_mini.sqlite");
    scope(exit) { if (mmDb !is null) sqlite3_close(mmDb); }
    initSchemaOnDb(mmDb);

    string shmMmPath = buildPath(workDir, "shm_gvl_mech_mini_selftest");
    int shmFd = open(shmMmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Failed to open shm_gvl_mech_mini_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_mech_mini_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_mech_mini_selftest");

    auto prevShm     = g_mech_shm;
    bool prevCyclic  = g_cyclic_enabled;
    bool prevSafe    = g_safe_mode;
    bool prevSop     = g_safe_outputs_on_pause;
    auto prevDevices = g_devices.dup;
    auto prevFams    = g_families.dup;

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    setMechMiniTestLoopbackIsolation(true);
    clearMechMiniRegistryForTest();
    ushort hostPort = startMechMiniService(0, false);
    assertSelfTest(hostPort > 0, "Failed to bind ephemeral localhost UDP port for Mech-Mini service");

    // 3 simulated CONTROLLINO_MAXI boards that ALL boot onto the exact same colliding provisional IP (192.168.77.197):
    //   idx 0: UID_A (Slot 1 initial -> rebooted -> replaced)
    //   idx 1: UID_B (Slot 2 outfeed_io)
    //   idx 2: UID_C (Replacement board for Slot 1)
    static immutable ulong[3] MOCK_UIDS = [
        0x1E6FBF851BC40011UL,
        0x1E6FBF851BC40057UL,
        0x1E6FBF851BC4009DUL
    ];
    uint provisionalIpBe = inet_addr("192.168.77.197");

    int[3]    mcuFds   = [-1, -1, -1];
    ushort[3] mcuPorts = [0, 0, 0];
    for (size_t i = 0; i < 3; i++) {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        assertSelfTest(fd >= 0, "Failed to create mock Controllino UDP socket");
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

        sockaddr_in bAddr;
        memset(&bAddr, 0, bAddr.sizeof);
        bAddr.sin_family      = AF_INET;
        bAddr.sin_port        = htons(0);
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(fd, cast(const(sockaddr)*)&bAddr, cast(socklen_t)bAddr.sizeof) == 0, "Failed to bind mock Controllino UDP socket");

        sockaddr_in bActual;
        socklen_t bLen = cast(socklen_t)bActual.sizeof;
        assertSelfTest(getsockname(fd, cast(sockaddr*)&bActual, &bLen) == 0, "getsockname(mcuFd) failed");
        mcuFds[i]   = fd;
        mcuPorts[i] = ntohs(bActual.sin_port);
        assertSelfTest(mcuPorts[i] > 0, "Invalid ephemeral port for mock Controllino UDP socket");
    }

    shared bool      mcuRun          = true;
    shared bool[3]   mcuEnabled      = [true, true, false]; // UID_C stays powered off until replacement step
    shared bool[3]   mcuRebootTrig   = [false, false, false];
    shared uint[3]   mcuIpv4Be       = [provisionalIpBe, provisionalIpBe, provisionalIpBe];
    shared ubyte[3]  mcuSlotId       = [0, 0, 0];
    shared ubyte[3]  mcuStatus       = [MM_STATUS_SAFE_OFF_ACTIVE, MM_STATUS_SAFE_OFF_ACTIVE, MM_STATUS_SAFE_OFF_ACTIVE];
    shared ushort[3] mcuCfgCrc       = [0, 0, 0];
    shared uint[3]   mcuPinCfgCnt    = [0, 0, 0];
    shared ulong[3]  mcuDoActual     = [0, 0, 0];
    shared int[3]    mcuStepPos      = [0, 0, 0];

    static ulong nowMsLocal() nothrow @nogc {
        ulong t   = cast(ulong)MonoTime.currTime.ticks;
        ulong tps = cast(ulong)MonoTime.ticksPerSecond;
        if (tps == 1_000_000_000UL) return t / 1_000_000UL;
        return (t / tps) * 1_000UL + ((t % tps) * 1_000UL) / tps;
    }

    // Helper building universal Controllino Maxi manifest frame (10 Relays R0-R9 + 4 Digital/Stepper D0-D3 + 2 Analog A0-A1 = 16 channels)
    size_t buildControllinoHello(size_t idx, ubyte opcode, ushort seq, ubyte[] outFrame) {
        ubyte[MECH_MINI_MAX_RAW_FRAME] pl;
        ulong uid = MOCK_UIDS[idx];
        MechMiniHelloFixed fx;
        fx.board_model   = MM_BOARD_CONTROLLINO_MAXI;
        fx.transport     = MM_TRANSPORT_ETHERNET_UDP;
        fx.fw_major      = 1;
        fx.fw_minor      = 2;
        fx.status_flags  = atomicLoad(mcuStatus[idx]);
        fx.slot_count    = 1;
        fx.channel_count = 16;
        fx.stepper_count = 1;
        fx.comm_lease_ms = 250;
        fx.config_crc16  = atomicLoad(mcuCfgCrc[idx]);
        fx.ipv4_be       = atomicLoad(mcuIpv4Be[idx]);
        fx.mac           = [0x02, 0x4D, cast(ubyte)((uid >> 24) & 0xFF), cast(ubyte)((uid >> 16) & 0xFF),
                            cast(ubyte)((uid >> 8) & 0xFF), cast(ubyte)(uid & 0xFF)];

        MechMiniSlotDesc[1] slots;
        slots[0] = MechMiniSlotDesc(0, MM_SLOT_BASE, 2, 14, 2, 0);
        mmCopyFixedStr(slots[0].model_name[], "CTRL-MAXI");

        MechMiniChanDesc[16] chans;
        for (ubyte c = 0; c < 10; c++) {
            chans[c].chan_index = c;
            chans[c].slot_index = 0;
            chans[c].sub_index  = c;
            chans[c].cap_mask   = MM_CAP_DO;
            chans[c].cur_mode   = MM_MODE_DO;
            chans[c].flags      = MM_CHFLAG_RELAY;
            mmCopyFixedStr(chans[c].term_label[], format("R%u", c));
        }
        for (ubyte c = 0; c < 4; c++) {
            ubyte ci = cast(ubyte)(10 + c);
            chans[ci].chan_index = ci;
            chans[ci].slot_index = 0;
            chans[ci].sub_index  = ci;
            chans[ci].cap_mask   = cast(ubyte)(MM_CAP_DI | MM_CAP_DO | MM_CAP_PWM_OUT | (c < 2 ? MM_CAP_STEPPER_PUL_DIR : 0));
            chans[ci].cur_mode   = (c < 2) ? MM_MODE_STEPPER_PUL_DIR : MM_MODE_DO;
            chans[ci].flags      = cast(ubyte)(MM_CHFLAG_PWM | (c < 2 ? MM_CHFLAG_STEP_CAP : 0));
            mmCopyFixedStr(chans[ci].term_label[], format("D%u", c));
        }
        for (ubyte c = 0; c < 2; c++) {
            ubyte ci = cast(ubyte)(14 + c);
            chans[ci].chan_index = ci;
            chans[ci].slot_index = 0;
            chans[ci].sub_index  = ci;
            chans[ci].cap_mask   = cast(ubyte)(MM_CAP_AI | MM_CAP_DI);
            chans[ci].cur_mode   = (c == 0) ? MM_MODE_DI : MM_MODE_AI;
            chans[ci].flags      = MM_CHFLAG_ANALOG_0_10V;
            mmCopyFixedStr(chans[ci].term_label[], format("A%u", c));
        }

        size_t off = 0;
        memcpy(pl.ptr + off, &fx, fx.sizeof); off += fx.sizeof;
        memcpy(pl.ptr + off, slots.ptr, slots.sizeof); off += slots.sizeof;
        memcpy(pl.ptr + off, chans.ptr, chans.sizeof); off += chans.sizeof;
        return mmBuildFrame(outFrame, opcode, seq, uid, pl.ptr, cast(ushort)off);
    }

    sockaddr_in hostAddr;
    memset(&hostAddr, 0, hostAddr.sizeof);
    hostAddr.sin_family      = AF_INET;
    hostAddr.sin_port        = htons(hostPort);
    hostAddr.sin_addr.s_addr = inet_addr("127.0.0.1");

    auto mcuThr = new Thread({
        ushort[3] leaseMs  = [250, 250, 250];
        ulong[3]  lastRxMs = [0, 0, 0];
        bool[3]   leased   = [false, false, false];
        ulong[3]  safeMask = [0, 0, 0];
        int[3]    stepCur  = [0, 0, 0];
        ubyte[MECH_MINI_MAX_RAW_FRAME + 32] rxBuf;
        ubyte[MECH_MINI_MAX_RAW_FRAME] txBuf;

        while (atomicLoad(mcuRun)) {
            pollfd[3] pfds;
            for (size_t i = 0; i < 3; i++) {
                pfds[i].fd     = mcuFds[i];
                pfds[i].events = POLLIN;
            }
            poll(pfds.ptr, 3, 5);
            if (!atomicLoad(mcuRun)) break;

            ulong now = nowMsLocal();
            for (size_t i = 0; i < 3; i++) {
                if (atomicLoad(mcuRebootTrig[i])) {
                    atomicStore(mcuRebootTrig[i], false);
                    leased[i]   = false;
                    safeMask[i] = 0;
                    stepCur[i]  = 0;
                    atomicStore(mcuIpv4Be[i], provisionalIpBe);
                    atomicStore(mcuSlotId[i], cast(ubyte)0);
                    atomicStore(mcuCfgCrc[i], cast(ushort)0);
                    atomicStore(mcuDoActual[i], 0UL);
                    atomicStore(mcuStepPos[i], 0);
                    atomicStore(mcuStatus[i], MM_STATUS_SAFE_OFF_ACTIVE);
                    size_t hn = buildControllinoHello(i, MM_OP_MECH_HELLO, 1, txBuf[]);
                    if (hn > 0) {
                        sendto(mcuFds[i], txBuf.ptr, hn, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof);
                    }
                }

                for (int k = 0; k < 16; k++) {
                    sockaddr_in src;
                    socklen_t srcLen = cast(socklen_t)src.sizeof;
                    auto n = recvfrom(mcuFds[i], rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&src, &srcLen);
                    if (n <= 0) break;
                    if (!atomicLoad(mcuEnabled[i])) continue;

                    MechMiniHeader hdr;
                    const(ubyte)[] pl;
                    if (!mmValidateFrame(rxBuf[0 .. cast(size_t)n], hdr, pl)) continue;
                    ulong myUid = MOCK_UIDS[i];
                    if (hdr.uid64 != 0 && hdr.uid64 != myUid) continue;

                    if (hdr.opcode == MM_OP_WHOAMI_REQ) {
                        size_t tn = buildControllinoHello(i, MM_OP_WHOAMI_ACK, hdr.seq, txBuf[]);
                        if (tn > 0) sendto(mcuFds[i], txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    } else if (hdr.opcode == MM_OP_ASSIGN_IP && hdr.uid64 == myUid && pl.length >= MechMiniAssignIp.sizeof) {
                        MechMiniAssignIp aip;
                        memcpy(&aip, pl.ptr, aip.sizeof);
                        if (aip.assigned_ipv4_be != 0) {
                            atomicStore(mcuIpv4Be[i], aip.assigned_ipv4_be);
                            atomicStore(mcuSlotId[i], aip.slot_id);
                            if (aip.comm_lease_ms >= 50) leaseMs[i] = aip.comm_lease_ms;
                            size_t tn = buildControllinoHello(i, MM_OP_WHOAMI_ACK, hdr.seq, txBuf[]);
                            if (tn > 0) sendto(mcuFds[i], txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                        }
                    } else if (hdr.opcode == MM_OP_PIN_CONFIG && pl.length >= MechMiniPinConfigFixed.sizeof) {
                        MechMiniPinConfigFixed pcf;
                        memcpy(&pcf, pl.ptr, pcf.sizeof);
                        if (pcf.comm_lease_ms >= 50) leaseMs[i] = pcf.comm_lease_ms;
                        safeMask[i] = 0;
                        size_t itemsOff = MechMiniPinConfigFixed.sizeof;
                        for (ubyte c = 0; c < pcf.channel_count && itemsOff + MechMiniPinCfgItem.sizeof <= pl.length; c++) {
                            MechMiniPinCfgItem it;
                            memcpy(&it, pl.ptr + itemsOff, it.sizeof);
                            itemsOff += it.sizeof;
                            if (it.mode == MM_MODE_DO && it.safe_val != 0) {
                                safeMask[i] |= (1UL << it.chan_index);
                            }
                        }
                        ushort crc = mmCrc16Ccitt(pl);
                        atomicStore(mcuCfgCrc[i], crc);
                        atomicStore(mcuPinCfgCnt[i], atomicLoad(mcuPinCfgCnt[i]) + 1U);
                        ubyte st = cast(ubyte)((atomicLoad(mcuStatus[i]) | MM_STATUS_CONFIGURED) & ~MM_STATUS_WATCHDOG_TRIPPED);
                        atomicStore(mcuStatus[i], st);

                        MechMiniPinConfigAck ack;
                        ack.config_crc16     = crc;
                        ack.comm_lease_ms    = leaseMs[i];
                        ack.applied_channels = pcf.channel_count;
                        ack.status_flags     = st;
                        size_t tn = mmBuildFrame(txBuf[], MM_OP_PIN_CONFIG_ACK, hdr.seq, myUid, &ack, cast(ushort)ack.sizeof);
                        sendto(mcuFds[i], txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    } else if (hdr.opcode == MM_OP_IO_EXCHANGE && pl.length >= MechMiniIoReqFixed.sizeof) {
                        MechMiniIoReqFixed req;
                        memcpy(&req, pl.ptr, req.sizeof);
                        if (req.comm_lease_ms >= 50) leaseMs[i] = req.comm_lease_ms;
                        lastRxMs[i] = now;
                        leased[i]   = true;

                        atomicStore(mcuDoActual[i], req.do_mask);
                        ubyte st = cast(ubyte)(MM_STATUS_LEASED | MM_STATUS_CONFIGURED);
                        if ((req.stepper_cmd_flags & MM_STEP_CMD_ZERO_HOME) != 0) stepCur[i] = 0;
                        if ((req.stepper_cmd_flags & MM_STEP_CMD_ENABLE) != 0) {
                            st |= MM_STATUS_STEPPER_ENABLED;
                            if (stepCur[i] < req.stepper_target) {
                                stepCur[i] += 600;
                                if (stepCur[i] > req.stepper_target) stepCur[i] = req.stepper_target;
                            } else if (stepCur[i] > req.stepper_target) {
                                stepCur[i] -= 600;
                                if (stepCur[i] < req.stepper_target) stepCur[i] = req.stepper_target;
                            }
                            if (stepCur[i] == req.stepper_target) st |= MM_STATUS_STEPPER_IN_POS;
                        }
                        atomicStore(mcuStepPos[i], stepCur[i]);
                        atomicStore(mcuStatus[i], st);

                        MechMiniIoAckFixed ack;
                        ack.di_mask         = (1UL << 14); // Terminal A0 (DI) HIGH
                        ack.do_actual_mask  = req.do_mask;
                        ack.stepper_actual  = stepCur[i];
                        ack.stepper_vel_sps = (stepCur[i] == req.stepper_target) ? 0 : 5000;
                        ack.status_flags    = st;
                        ack.ai_count        = 0;
                        ack.uptime_sec      = 42;
                        size_t tn = mmBuildFrame(txBuf[], MM_OP_IO_EXCHANGE_ACK, hdr.seq, myUid, &ack, cast(ushort)ack.sizeof);
                        sendto(mcuFds[i], txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    } else if (hdr.opcode == MM_OP_SAFE_OFF) {
                        leased[i] = false;
                        atomicStore(mcuDoActual[i], safeMask[i]);
                        ubyte st = cast(ubyte)((atomicLoad(mcuStatus[i]) & ~(MM_STATUS_LEASED | MM_STATUS_STEPPER_ENABLED)) | MM_STATUS_SAFE_OFF_ACTIVE);
                        atomicStore(mcuStatus[i], st);

                        MechMiniSafeOffAck ack;
                        ack.do_safe_mask = safeMask[i];
                        size_t tn = mmBuildFrame(txBuf[], MM_OP_SAFE_OFF_ACK, hdr.seq, myUid, &ack, cast(ushort)ack.sizeof);
                        sendto(mcuFds[i], txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    }
                }

                // Autonomous 250ms Comm-Lease Watchdog inside each simulated Controllino MCU
                if (atomicLoad(mcuEnabled[i]) && leased[i] && (now - lastRxMs[i]) > cast(ulong)leaseMs[i]) {
                    leased[i] = false;
                    atomicStore(mcuDoActual[i], safeMask[i]);
                    ubyte st = cast(ubyte)((atomicLoad(mcuStatus[i]) & ~(MM_STATUS_LEASED | MM_STATUS_STEPPER_ENABLED))
                                           | MM_STATUS_SAFE_OFF_ACTIVE | MM_STATUS_WATCHDOG_TRIPPED);
                    atomicStore(mcuStatus[i], st);
                }
            }
        }
    });
    mcuThr.isDaemon = true;
    mcuThr.start();

    scope(exit) {
        atomicStore(mcuRun, false);
        joinThreadQuietly(mcuThr);
        for (size_t i = 0; i < 3; i++) {
            if (mcuFds[i] >= 0) close(mcuFds[i]);
        }
        stopMechMiniService();
        setMechMiniTestLoopbackIsolation(false);
        clearMechMiniRegistryForTest();
        resetShmGlobals();
        g_mech_shm              = prevShm;
        g_cyclic_enabled        = prevCyclic;
        g_safe_mode             = prevSafe;
        g_safe_outputs_on_pause = prevSop;
        g_devices               = prevDevices;
        g_families              = prevFams;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    // 7c. Verify IP_PKTINFO Non-IO Port Isolation: packet arriving on non-IO interface (ifindex 999 = WAN_UPLINK) MUST be dropped!
    ubyte[MECH_MINI_MAX_RAW_FRAME] bootFrame0;
    ubyte[MECH_MINI_MAX_RAW_FRAME] bootFrame1;
    size_t bootLen0 = buildControllinoHello(0, MM_OP_MECH_HELLO, 1, bootFrame0[]);
    size_t bootLen1 = buildControllinoHello(1, MM_OP_MECH_HELLO, 1, bootFrame1[]);
    assertSelfTest(bootLen0 > 0 && bootLen1 > 0, "Failed to build mock Controllino MECH_HELLO frames");

    injectMechMiniUdpPacketWithIfIndexForTest(bootFrame0[0 .. bootLen0], "192.0.2.99", 12077, 999);
    assertSelfTest(getMechMiniDroppedNonIoPackets() == 1, "Expected non-IO interface packet (ifindex 999) to increment dropped counter");
    auto wanDropState = buildMechMiniStateJson();
    assertSelfTest(wanDropState["discovered"].array.length == 0,
        "Non-IO interface MECH_HELLO leaked into discovered list!");
    assertSelfTest(wanDropState["unassigned_port_beacons"].array.length == 0,
        "WAN_UPLINK non-IO interface (ifindex 999) must NOT appear in unassigned_port_beacons!");

    // 7c.2 Verify Unassigned Physical Port Beacon Detection (still dropped from control, surfaced in unassigned_port_beacons)
    setMechMiniTestUnassignedIfIndex(777, "enp7s0_sim");
    injectMechMiniUdpPacketWithIfIndexForTest(bootFrame0[0 .. bootLen0], "192.168.77.197", 12077, 777);
    assertSelfTest(getMechMiniDroppedNonIoPackets() == 2, "Expected unassigned port packet (ifindex 777) to still be dropped from control");
    auto unassState = buildMechMiniStateJson();
    assertSelfTest(unassState["discovered"].array.length == 0,
        "Unassigned port MECH_HELLO must NOT enter discovered staging list!");
    assertSelfTest(unassState["unassigned_port_beacons"].array.length == 1 &&
        unassState["unassigned_port_beacons"].array[0]["ifname"].str == "enp7s0_sim" &&
        unassState["unassigned_port_beacons"].array[0]["board_name"].str == "CONTROLLINO_MAXI" &&
        unassState["unassigned_port_beacons"].array[0]["uid_hex"].str == "1E6FBF851BC40011",
        "Unassigned physical port MECH_HELLO was not recorded in unassigned_port_beacons!");
    setMechMiniTestUnassignedIfIndex(777, "");

    // 7d. Multi-Board DIN-Rail Boot: UID_A & UID_B boot simultaneously at colliding 192.168.77.197 -> receive distinct staging IPs .100 & .101
    assertSelfTest(
        sendto(mcuFds[0], bootFrame0.ptr, bootLen0, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)bootLen0,
        "sendto(bootFrame0) failed"
    );
    assertSelfTest(
        sendto(mcuFds[1], bootFrame1.ptr, bootLen1, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)bootLen1,
        "sendto(bootFrame1) failed"
    );

    bool stagingAssigned = false;
    for (int w = 0; w < 40; w++) {
        uint ip0 = atomicLoad(mcuIpv4Be[0]);
        uint ip1 = atomicLoad(mcuIpv4Be[1]);
        auto stj = buildMechMiniStateJson();
        if (stj["discovered"].array.length == 2 &&
            ip0 != provisionalIpBe && ip1 != provisionalIpBe && ip0 != ip1) {
            stagingAssigned = true;
            break;
        }
        Thread.sleep(dur!"msecs"(10));
    }
    assertSelfTest(stagingAssigned,
        "Coordinator failed to assign distinct collision-free staging IPs (.100/.101) to 2 simultaneously booting boards");

    // 7e. Deterministic Slot Assignment (Slot 1 -> .11, Slot 2 -> .12) + Inline Tag Alias Rename + Independent /dev/shm Cyclic Sync
    string err;
    assertSelfTest(adoptMechMiniDevice(mmDb, "1E6FBF851BC40011", "saw_cell", err, 1), "adopt Slot 1 failed: " ~ err);
    assertSelfTest(adoptMechMiniDevice(mmDb, "1E6FBF851BC40057", "outfeed_io", err, 2), "adopt Slot 2 failed: " ~ err);

    assertSelfTest(atomicLoad(mcuIpv4Be[0]) == inet_addr("192.168.77.11") && atomicLoad(mcuSlotId[0]) == 1,
        "Slot 1 board was not assigned deterministic IP 192.168.77.11");
    assertSelfTest(atomicLoad(mcuIpv4Be[1]) == inet_addr("192.168.77.12") && atomicLoad(mcuSlotId[1]) == 2,
        "Slot 2 board was not assigned deterministic IP 192.168.77.12");
    assertSelfTest(atomicLoad(mcuPinCfgCnt[0]) >= 1U && atomicLoad(mcuPinCfgCnt[1]) >= 1U,
        "PIN_CONFIG was not pushed to both committed slots upon assignment");

    // Rename Slot 1 Relay R0 (chan 0) inline from 'r0' -> 'clamp_valve'
    assertSelfTest(configureMechMiniChannel(mmDb, "1E6FBF851BC40011", 0, "DO", 0, false, false, 0.0, 250, err, "clamp_valve"),
        "configureMechMiniChannel(tag_alias=clamp_valve) failed: " ~ err);
    assertSelfTest(getGlobalSlotIndexStrict("SAW_CELL", "clamp_valve") >= 0, "Missing renamed GVL tag SAW_CELL.clamp_valve");
    assertSelfTest(getGlobalSlotIndexStrict("OUTFEED_IO", "r0") >= 0, "Missing Slot 2 GVL tag OUTFEED_IO.r0");

    g_safe_mode      = false;
    g_cyclic_enabled = true;
    mech_gvl_set_bool("SAW_CELL.clamp_valve", 1);
    mech_gvl_set_bool("SAW_CELL.axis_enable", 1);
    mech_gvl_set_int("SAW_CELL.axis_target_steps", 1200);
    mech_gvl_set_bool("OUTFEED_IO.r0", 0);
    mech_gvl_set_bool("OUTFEED_IO.r1", 1);

    for (int cycle = 0; cycle < 10; cycle++) {
        mechMiniCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if (mech_gvl_get_int("SAW_CELL.axis_actual_steps") == 1200 &&
            (atomicLoad(mcuDoActual[0]) & 1UL) != 0 &&
            (atomicLoad(mcuDoActual[1]) & 2UL) != 0) {
            break;
        }
    }
    assertSelfTest((atomicLoad(mcuDoActual[0]) & 1UL) != 0, "Slot 1 R0 (SAW_CELL.clamp_valve) did not energize");
    assertSelfTest(atomicLoad(mcuDoActual[1]) == 2UL, "Slot 2 R1 (OUTFEED_IO.r1) did not energize independently");
    assertSelfTest(mech_gvl_get_bool("SAW_CELL.a0") == 1, "Slot 1 DI A0 did not hydrate HIGH into /dev/shm");
    assertSelfTest(mech_gvl_get_int("SAW_CELL.axis_actual_steps") == 1200 && mech_gvl_get_bool("SAW_CELL.axis_in_position") == 1,
        "Slot 1 Stepper failed to reach 1200 steps in position");

    // Verify CRC error accounting
    ubyte[MECH_MINI_MAX_RAW_FRAME] corruptFrame;
    memcpy(corruptFrame.ptr, bootFrame0.ptr, bootLen0);
    corruptFrame[bootLen0 - 1] ^= 0xFF;
    injectMechMiniRawPacketForTest(corruptFrame[0 .. bootLen0], MM_TRANSPORT_ETHERNET_UDP, "127.0.0.1", mcuPorts[0]);
    MechMiniDiagSnapshot diagSnap;
    assertSelfTest(getMechMiniDiagnosticsByAlias("saw_cell", diagSnap) && diagSnap.crc_err_count == 1,
        "Expected saw_cell crc_err_count == 1 after corrupt packet injection");

    // 7f. Stateless Power-Cycle Reboot Recovery (< 500 ms, 100% hands-free)
    ulong rebootStartMs = nowMsLocal();
    atomicStore(mcuRebootTrig[0], true); // Resets UID_A to blank SAFE_OFF at provisional 192.168.77.197 & emits MECH_HELLO
    bool recoveredUnder500ms = false;
    for (int step = 0; step < 48; step++) {
        Thread.sleep(dur!"msecs"(10));
        mechMiniCyclicScan();
        if (!atomicLoad(mcuRebootTrig[0]) &&
            atomicLoad(mcuIpv4Be[0]) == inet_addr("192.168.77.11") &&
            (atomicLoad(mcuStatus[0]) & MM_STATUS_CONFIGURED) != 0 &&
            (atomicLoad(mcuDoActual[0]) & 1UL) != 0) {
            ulong elapsedMs = nowMsLocal() - rebootStartMs;
            assertSelfTest(elapsedMs < 500, format("Stateless reboot recovery took %d ms (expected < 500 ms)", elapsedMs));
            recoveredUnder500ms = true;
            break;
        }
    }
    assertSelfTest(recoveredUnder500ms,
        "Power-cycled Slot 1 board failed to automatically recover 192.168.77.11, PIN_CONFIG, and cyclic IO_EXCHANGE in < 500 ms");

    // 7g. 1-Click Hardware Replacement (replaceMechMiniSlot): swap dead UID_A in Slot 1 with new UID_C while preserving SAW_CELL.clamp_valve!
    atomicStore(mcuEnabled[0], false); // Simulate UID_A hardware failure
    atomicStore(mcuEnabled[2], true);  // Plug in blank replacement Controllino UID_C
    ubyte[MECH_MINI_MAX_RAW_FRAME] bootFrame2;
    size_t bootLen2 = buildControllinoHello(2, MM_OP_MECH_HELLO, 1, bootFrame2[]);
    assertSelfTest(
        sendto(mcuFds[2], bootFrame2.ptr, bootLen2, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)bootLen2,
        "sendto(bootFrame2) failed"
    );
    bool uidCDiscovered = false;
    for (int w = 0; w < 30; w++) {
        auto stj = buildMechMiniStateJson();
        if (stj["discovered"].array.length == 1 && stj["discovered"].array[0]["uid_hex"].str == "1E6FBF851BC4009D") {
            uidCDiscovered = true;
            break;
        }
        Thread.sleep(dur!"msecs"(10));
    }
    assertSelfTest(uidCDiscovered, "Replacement Controllino UID_C was not discovered on Dedicated Local I/O");

    assertSelfTest(replaceMechMiniSlot(mmDb, 1, "", "1E6FBF851BC4009D", err), "replaceMechMiniSlot failed: " ~ err);
    assertSelfTest(atomicLoad(mcuIpv4Be[2]) == inet_addr("192.168.77.11") && atomicLoad(mcuSlotId[2]) == 1,
        "Replacement UID_C did not inherit Slot 1 IP 192.168.77.11");

    for (int cycle = 0; cycle < 8; cycle++) {
        mechMiniCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if ((atomicLoad(mcuDoActual[2]) & 1UL) != 0) break;
    }
    assertSelfTest((atomicLoad(mcuDoActual[2]) & 1UL) != 0,
        "Replacement UID_C did not inherit SAW_CELL.clamp_valve binding and energize R0");

    // 7h. Explicit SAFE_OFF + 250ms Comm-Lease Watchdog Drop
    mechMiniForceSafeOffAll("SELFTEST_EXPLICIT_SAFE_OFF");
    for (int w = 0; w < 20 && (atomicLoad(mcuDoActual[2]) != 0 || atomicLoad(mcuDoActual[1]) != 0); w++) Thread.sleep(dur!"msecs"(5));
    assertSelfTest(atomicLoad(mcuDoActual[2]) == 0 && atomicLoad(mcuDoActual[1]) == 0,
        "Explicit SAFE_OFF did not immediately drop all committed slots to safe state");

    mech_gvl_set_bool("SAW_CELL.clamp_valve", 1);
    for (int cycle = 0; cycle < 6; cycle++) {
        mechMiniCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if ((atomicLoad(mcuDoActual[2]) & 1UL) != 0) break;
    }
    assertSelfTest((atomicLoad(mcuDoActual[2]) & 1UL) != 0, "Slot 1 R0 failed to re-energize prior to watchdog lease test");

    Thread.sleep(dur!"msecs"(320)); // > 250ms comm_lease_ms with zero IO_EXCHANGE packets
    assertSelfTest(atomicLoad(mcuDoActual[2]) == 0, "250ms comm-lease watchdog failed to drop outputs to safe state");
    assertSelfTest((atomicLoad(mcuStatus[2]) & MM_STATUS_WATCHDOG_TRIPPED) != 0, "MCU did not latch MM_STATUS_WATCHDOG_TRIPPED");
    assertSelfTest(getMechMiniDiagnosticsByAlias("saw_cell", diagSnap) && diagSnap.watchdog_state == "TRIPPED",
        "Expected host watchdog_state == TRIPPED after 250ms lease expiry, got " ~ diagSnap.watchdog_state);

    // 7i. USB Pause Window + Deterministic Dual-Transport Priority (ETHERNET_UDP over USB_COBS within 2500 ms + USB->Ethernet Slot Promotion)
    pauseMechMiniUsbProbing(5000);
    assertSelfTest(isMechMiniUsbPaused() && getMechMiniUsbPauseRemainingMs() > 0, "Expected USB probing pause window to be active");
    pauseMechMiniUsbProbing(0);
    assertSelfTest(!isMechMiniUsbPaused() && getMechMiniUsbPauseRemainingMs() == 0, "Expected USB probing pause window to clear on pauseMs=0");

    enum ulong UID_DUAL = 0x1E6FBF851BC400EEUL;
    ubyte[MECH_MINI_MAX_RAW_FRAME] dualUsbFrame;
    ubyte[MECH_MINI_MAX_RAW_FRAME] dualEthFrame;
    {
        ubyte[MECH_MINI_MAX_RAW_FRAME] dpl;
        MechMiniHelloFixed dfx;
        dfx.board_model   = MM_BOARD_CONTROLLINO_MAXI;
        dfx.transport     = MM_TRANSPORT_USB_COBS;
        dfx.fw_major      = 1;
        dfx.fw_minor      = 3;
        dfx.status_flags  = MM_STATUS_SAFE_OFF_ACTIVE;
        dfx.slot_count    = 1;
        dfx.channel_count = 1;
        dfx.stepper_count = 0;
        dfx.comm_lease_ms = 250;
        dfx.config_crc16  = 0;
        dfx.ipv4_be       = 0;
        dfx.mac           = [0x02, 0x4D, 0x1B, 0xC4, 0x00, 0xEE];

        MechMiniSlotDesc[1] dslots;
        dslots[0] = MechMiniSlotDesc(0, MM_SLOT_BASE, 0, 1, 0, 0);
        mmCopyFixedStr(dslots[0].model_name[], "CTRL-MAXI");

        MechMiniChanDesc[1] dchans;
        dchans[0].chan_index = 0;
        dchans[0].slot_index = 0;
        dchans[0].sub_index  = 0;
        dchans[0].cap_mask   = MM_CAP_DO;
        dchans[0].cur_mode   = MM_MODE_DO;
        dchans[0].flags      = MM_CHFLAG_RELAY;
        mmCopyFixedStr(dchans[0].term_label[], "R0");

        size_t doff = 0;
        memcpy(dpl.ptr + doff, &dfx, dfx.sizeof); doff += dfx.sizeof;
        memcpy(dpl.ptr + doff, dslots.ptr, dslots.sizeof); doff += dslots.sizeof;
        memcpy(dpl.ptr + doff, dchans.ptr, dchans.sizeof); doff += dchans.sizeof;
        size_t uLen = mmBuildFrame(dualUsbFrame[], MM_OP_MECH_HELLO, 10, UID_DUAL, dpl.ptr, cast(ushort)doff);
        assertSelfTest(uLen > 0, "Failed to build dualUsbFrame");

        dfx.transport = MM_TRANSPORT_ETHERNET_UDP;
        dfx.ipv4_be   = inet_addr("192.168.77.13"); // Slot 3 deterministic IP
        memcpy(dpl.ptr, &dfx, dfx.sizeof);
        size_t eLen = mmBuildFrame(dualEthFrame[], MM_OP_MECH_HELLO, 11, UID_DUAL, dpl.ptr, cast(ushort)doff);
        assertSelfTest(eLen > 0, "Failed to build dualEthFrame");

        // 1. Discover & adopt UID_DUAL on USB_COBS as Slot 3
        injectMechMiniRawPacketForTest(dualUsbFrame[0 .. uLen], MM_TRANSPORT_USB_COBS, "/dev/ttyACM99", 0);
        assertSelfTest(adoptMechMiniDevice(mmDb, "1E6FBF851BC400EE", "usb_dual_cell", err, 3),
            "adopt Slot 3 (usb_dual_cell) failed: " ~ err);
        assertSelfTest(getMechMiniDiagnosticsByAlias("usb_dual_cell", diagSnap) &&
            diagSnap.transport == "USB_COBS" && diagSnap.endpoint == "/dev/ttyACM99",
            "Expected Slot 3 to start on USB_COBS (/dev/ttyACM99)");

        // 2. Ethernet MECH_HELLO arrives on Dedicated Local I/O -> automatically promotes Slot 3 onto ETHERNET_UDP (192.168.77.13)
        injectMechMiniRawPacketForTest(dualEthFrame[0 .. eLen], MM_TRANSPORT_ETHERNET_UDP, "127.0.0.1", 12077);
        flushPendingMechMiniDbSync(mmDb);
        assertSelfTest(getMechMiniDiagnosticsByAlias("usb_dual_cell", diagSnap) &&
            diagSnap.transport == "ETHERNET_UDP" && diagSnap.assigned_ip == "192.168.77.13" && diagSnap.io_ifname == "lo",
            "Expected Slot 3 to automatically promote from USB_COBS to ETHERNET_UDP (192.168.77.13)");

        // 3. Subsequent USB_COBS beacon within < 2500 ms MUST NOT overwrite ETHERNET_UDP!
        injectMechMiniRawPacketForTest(dualUsbFrame[0 .. uLen], MM_TRANSPORT_USB_COBS, "/dev/ttyACM99", 0);
        assertSelfTest(getMechMiniDiagnosticsByAlias("usb_dual_cell", diagSnap) &&
            diagSnap.transport == "ETHERNET_UDP" && diagSnap.assigned_ip == "192.168.77.13" && diagSnap.io_ifname == "lo",
            "USB_COBS beacon overwrote active ETHERNET_UDP transport within 2500 ms priority window!");

        // 4. Dual-connected USB fallback path remains reserved from generic serial / Karbon probes
        import hal.hal_mech_mini : isMechMiniUsbPathClaimedC, unadoptMechMiniByAlias, forceMechMiniDeviceOfflineForTest;
        import hal.hal_serial_modbus : isSerialPathReserved;
        assertSelfTest(isMechMiniUsbPathClaimedC("/dev/ttyACM99") && isSerialPathReserved("/dev/ttyACM99", -1),
            "Expected dual-connected Mech-Mini USB path /dev/ttyACM99 to remain reserved from generic serial ports");

        // 5. Releasing an offline slot MUST purge the dead record immediately (zero offline ghost in discovered)
        forceMechMiniDeviceOfflineForTest(MOCK_UIDS[0]);
        forceMechMiniDeviceOfflineForTest(UID_DUAL);
        auto preReleaseState = buildMechMiniStateJson();
        assertSelfTest(preReleaseState["discovered"].array.length == 0,
            "Expected discovered.length == 0 when unadopted boards are offline");
        unadoptMechMiniByAlias(mmDb, "usb_dual_cell");
        auto postReleaseState = buildMechMiniStateJson();
        assertSelfTest(postReleaseState["discovered"].array.length == 0,
            "Releasing an offline slot leaked an offline ghost record into discovered!");
    }
}

private void testMechLinkManifestCycleRpcAndSniffer(string workDir) {
    // 8a. Verify MechLink v1 wire struct sizes & CRC16/FNV-1a framing
    static assert(MlHeader.sizeof         == 16);
    static assert(MlHelloPayload.sizeof   == 56);
    static assert(MlSlotDesc.sizeof       == 28);
    static assert(MlChanDesc.sizeof       == 40);
    static assert(MlParamDesc.sizeof      == 84);
    static assert(MlRpcDesc.sizeof        == 80);
    static assert(MlAssignIp.sizeof       == 16);
    static assert(MlAssignIpAck.sizeof    == 12);
    static assert(MlConfigureHdr.sizeof   == 12);
    static assert(MlParamWriteItem.sizeof == 8);
    static assert(MlConfigureAck.sizeof   == 12);
    static assert(MlCycleOutHdr.sizeof    == 16);
    static assert(MlChanWrite.sizeof      == 8);
    static assert(MlCycleInHdr.sizeof     == 20);
    static assert(MlRpcCall.sizeof        == 28);
    static assert(MlRpcResp.sizeof        == 64);
    static assert(MlBurstChunkHdr.sizeof  == 20);

    ubyte[64] wfBuf;
    uint samplePayload = 0xDEADBEEFU;
    size_t wfLen = mlBuildFrame(wfBuf[], ML_OP_WHOAMI_REQ, 7, 0x5031414D32303001UL, &samplePayload, uint.sizeof);
    MlHeader wfHdr;
    const(ubyte)[] wfPl;
    assertSelfTest(wfLen == MlHeader.sizeof + uint.sizeof + MECHLINK_CRC_BYTES && mlValidateFrame(wfBuf[0 .. wfLen], wfHdr, wfPl),
        "mlBuildFrame/mlValidateFrame round-trip failed");
    wfBuf[wfLen - 1] ^= 0x55;
    assertSelfTest(!mlValidateFrame(wfBuf[0 .. wfLen], wfHdr, wfPl), "Corrupt MechLink CRC16 was not rejected");

    // 8b. Port Sniffer payload parser + Karbon SMC serial guard + live :12077 wire tap startup
    ubyte[] parsedHex;
    string snErr;
    assertSelfTest(parseSnifferPayload("HEX", "4D 4C 01 02", parsedHex, snErr) &&
        parsedHex == [0x4D, 0x4C, 0x01, 0x02], "parseSnifferPayload(HEX) failed: " ~ snErr);
    ubyte[] parsedAsc;
    assertSelfTest(parseSnifferPayload("ASCII", "IDN?\\r\\n", parsedAsc, snErr) &&
        parsedAsc.length == 6 && parsedAsc[4] == '\r' && parsedAsc[5] == '\n',
        "parseSnifferPayload(ASCII) escape handling failed");

    // Start :12077 MechLink wire tap so every RX & TX frame during this suite is recorded in the @nogc ring buffer
    assertSelfTest(startPortSniffer("UDP_12077", "", 115200, "8N1", 12077, snErr, true),
        "startPortSniffer(UDP_12077) failed: " ~ snErr);

    // 8c. Isolated SQLite + SHM + Loopback Dedicated Local I/O service
    string dbPath = buildPath(workDir, "cartridge_mechlink.sqlite");
    sqlite3* mlDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &mlDb) == SQLITE_OK && mlDb !is null,
        "sqlite3_open failed on cartridge_mechlink.sqlite");
    scope(exit) { if (mlDb !is null) sqlite3_close(mlDb); }
    initSchemaOnDb(mlDb);

    string shmMlPath = buildPath(workDir, "shm_gvl_mechlink_selftest");
    int shmFd = open(shmMlPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Failed to open shm_gvl_mechlink_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_mechlink_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_mechlink_selftest");

    auto prevShm     = g_mech_shm;
    bool prevCyclic  = g_cyclic_enabled;
    bool prevSafe    = g_safe_mode;
    bool prevSop     = g_safe_outputs_on_pause;
    auto prevDevices = g_devices.dup;
    auto prevFams    = g_families.dup;

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    setMechMiniTestLoopbackIsolation(true);
    clearMechMiniRegistryForTest();
    clearMechLinkRegistryForTest();
    ushort hostPort = startMechMiniService(0, false);
    assertSelfTest(hostPort > 0, "Failed to bind ephemeral localhost UDP port for MechLink selftest");

    int p1Fd = socket(AF_INET, SOCK_DGRAM, 0);
    assertSelfTest(p1Fd >= 0, "Failed to create mock P1AM-200 UDP socket");
    {
        int fl = fcntl(p1Fd, F_GETFL, 0);
        if (fl >= 0) fcntl(p1Fd, F_SETFL, fl | O_NONBLOCK);
        sockaddr_in bAddr;
        memset(&bAddr, 0, bAddr.sizeof);
        bAddr.sin_family      = AF_INET;
        bAddr.sin_port        = htons(0);
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(p1Fd, cast(const(sockaddr)*)&bAddr, cast(socklen_t)bAddr.sizeof) == 0,
            "Failed to bind mock P1AM-200 UDP socket");
    }
    sockaddr_in p1Actual;
    socklen_t p1Len = cast(socklen_t)p1Actual.sizeof;
    assertSelfTest(getsockname(p1Fd, cast(sockaddr*)&p1Actual, &p1Len) == 0, "getsockname(p1Fd) failed");
    ushort p1Port = ntohs(p1Actual.sin_port);

    enum ulong MOCK_P1_UID = 0x5031414D32303001UL;
    uint provIpBe = inet_addr("192.168.77.197");

    // Build mock P1AM-200 self-describing 4-section manifest:
    //   Slot 1: P1-04RTD  (ch 0: s1_rtd1 FLOAT32_IN degF, ch 1: s1_rtd2 FLOAT32_IN degF; param 0: s1_units ENUM_U8)
    //   Slot 2: P1-02HSC  (ch 2: s2_hsc1_pos INT32_IN cnt, ch 3: s2_hsc1_vel FLOAT32_IN cnt/s)
    //   Slot 3: P1-04PWM  (ch 4: s3_pwm1_duty FLOAT32_OUT %, ch 5: s3_pwm1_freq FLOAT32_OUT Hz; param 1: s3_ch1_safe_duty FLOAT32)
    //   Slot 4: P1-08TRS  (ch 6: s4_do1 BOOL_OUT)
    MlSlotDesc[4] mockSlots;
    mockSlots[0] = MlSlotDesc(1, ML_MOD_RTD, 2, 1, 0x00000401U); mlCopyFixedStr(mockSlots[0].module_name[], "P1-04RTD");
    mockSlots[1] = MlSlotDesc(2, ML_MOD_HSC, 2, 0, 0x00000501U); mlCopyFixedStr(mockSlots[1].module_name[], "P1-02HSC");
    mockSlots[2] = MlSlotDesc(3, ML_MOD_PWM, 2, 1, 0x00000601U); mlCopyFixedStr(mockSlots[2].module_name[], "P1-04PWM");
    mockSlots[3] = MlSlotDesc(4, ML_MOD_DO,  1, 0, 0x00000201U); mlCopyFixedStr(mockSlots[3].module_name[], "P1-08TRS");

    MlChanDesc[7] mockChans;
    mockChans[0] = MlChanDesc(0, 1, 1, ML_DTYPE_FLOAT32_IN,  0); mlCopyFixedStr(mockChans[0].default_name[], "s1_rtd1");      mlCopyFixedStr(mockChans[0].unit_str[], "degF");
    mockChans[1] = MlChanDesc(1, 1, 2, ML_DTYPE_FLOAT32_IN,  0); mlCopyFixedStr(mockChans[1].default_name[], "s1_rtd2");      mlCopyFixedStr(mockChans[1].unit_str[], "degF");
    mockChans[2] = MlChanDesc(2, 2, 1, ML_DTYPE_INT32_IN,    0); mlCopyFixedStr(mockChans[2].default_name[], "s2_hsc1_pos");  mlCopyFixedStr(mockChans[2].unit_str[], "cnt");
    mockChans[3] = MlChanDesc(3, 2, 1, ML_DTYPE_FLOAT32_IN,  0); mlCopyFixedStr(mockChans[3].default_name[], "s2_hsc1_vel");  mlCopyFixedStr(mockChans[3].unit_str[], "cnt/s");
    mockChans[4] = MlChanDesc(4, 3, 1, ML_DTYPE_FLOAT32_OUT, 0); mlCopyFixedStr(mockChans[4].default_name[], "s3_pwm1_duty"); mlCopyFixedStr(mockChans[4].unit_str[], "%");
    mockChans[5] = MlChanDesc(5, 3, 1, ML_DTYPE_FLOAT32_OUT, 0); mlCopyFixedStr(mockChans[5].default_name[], "s3_pwm1_freq"); mlCopyFixedStr(mockChans[5].unit_str[], "Hz");
    mockChans[6] = MlChanDesc(6, 4, 1, ML_DTYPE_BOOL_OUT,    0); mlCopyFixedStr(mockChans[6].default_name[], "s4_do1");       mlCopyFixedStr(mockChans[6].unit_str[], "");

    MlParamDesc[2] mockParams;
    mockParams[0].param_id    = 0;
    mockParams[0].slot_idx    = 1;
    mockParams[0].phys_ch     = 0;
    mockParams[0].param_type  = ML_PTYPE_ENUM_U8;
    mockParams[0].flags       = ML_PFLAG_HW_RECONFIG;
    mockParams[0].default_val = 1.0f;
    mockParams[0].min_val     = 0.0f;
    mockParams[0].max_val     = 1.0f;
    mlCopyFixedStr(mockParams[0].name[], "s1_units");
    mlCopyFixedStr(mockParams[0].unit_or_enum_csv[], "0=degC,1=degF");

    mockParams[1].param_id    = 1;
    mockParams[1].slot_idx    = 3;
    mockParams[1].phys_ch     = 1;
    mockParams[1].param_type  = ML_PTYPE_FLOAT32;
    mockParams[1].flags       = 0;
    mockParams[1].default_val = 0.0f;
    mockParams[1].min_val     = 0.0f;
    mockParams[1].max_val     = 100.0f;
    mlCopyFixedStr(mockParams[1].name[], "s3_ch1_safe_duty");
    mlCopyFixedStr(mockParams[1].unit_or_enum_csv[], "%");

    MlRpcDesc[3] mockRpcs;
    mockRpcs[0].rpc_id    = 1;
    mockRpcs[0].arg_count = 0;
    mlCopyFixedStr(mockRpcs[0].name[], "reinit_backplane");
    mlCopyFixedStr(mockRpcs[0].summary[], "Re-scan P1000 slices & refresh manifest");

    mockRpcs[1].rpc_id       = 2;
    mockRpcs[1].arg_count    = 2;
    mockRpcs[1].arg_types[0] = ML_ARG_INT32;
    mockRpcs[1].arg_types[1] = ML_ARG_INT32;
    mlCopyFixedStr(mockRpcs[1].name[], "hsc_zero");
    mlCopyFixedStr(mockRpcs[1].summary[], "Zero P1-02HSC counter (slot_idx, ch)");

    mockRpcs[2].rpc_id       = 5;
    mockRpcs[2].arg_count    = 3;
    mockRpcs[2].arg_types[0] = ML_ARG_INT32;
    mockRpcs[2].arg_types[1] = ML_ARG_INT32;
    mockRpcs[2].arg_types[2] = ML_ARG_INT32;
    mlCopyFixedStr(mockRpcs[2].name[], "capture_burst");
    mlCopyFixedStr(mockRpcs[2].summary[], "High-speed RAM waveform (chan_id, us, count)");

    uint manifestHash = 2166136261U;
    manifestHash = mlFnv1a32Update(manifestHash, mockSlots.ptr, mockSlots.sizeof);
    manifestHash = mlFnv1a32Update(manifestHash, mockChans.ptr, mockChans.sizeof);
    manifestHash = mlFnv1a32Update(manifestHash, mockParams.ptr, mockParams.sizeof);
    manifestHash = mlFnv1a32Update(manifestHash, mockRpcs.ptr, mockRpcs.sizeof);

    shared bool   p1Run           = true;
    shared uint   p1Ipv4Be        = provIpBe;
    shared ubyte  p1RackSlot      = 0;
    shared ushort p1NodeFlags     = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_SAFE_OFF_ACTIVE);
    shared uint   p1CfgGen        = 0;
    shared float  p1AppliedUnits  = 1.0f;
    shared float  p1SafeDuty      = 0.0f;
    shared float  p1PwmDutyActual = 0.0f;
    shared uint   p1Do1Actual     = 0;
    shared int    p1HscPos        = 4800;
    shared bool   p1Rtd2Burnout   = false;
    shared ulong  p1CycleOutCount = 0;
    shared uint   p1SlowRpcDelayMs = 0;

    static ulong nowMsMl() nothrow @nogc {
        ulong t   = cast(ulong)MonoTime.currTime.ticks;
        ulong tps = cast(ulong)MonoTime.ticksPerSecond;
        if (tps == 1_000_000_000UL) return t / 1_000_000UL;
        return (t / tps) * 1_000UL + ((t % tps) * 1_000UL) / tps;
    }

    size_t buildP1Hello(ushort seq, ubyte[] outFrame) {
        MlHelloPayload hp;
        mlCopyFixedStr(hp.node_model[], "P1AM-200");
        mlCopyFixedStr(hp.fw_version[], "1.0.0");
        hp.manifest_hash32  = manifestHash;
        hp.config_gen32     = atomicLoad(p1CfgGen);
        hp.current_ipv4_be  = atomicLoad(p1Ipv4Be);
        hp.slot_count       = cast(ushort)mockSlots.length;
        hp.channel_count    = cast(ushort)mockChans.length;
        hp.param_count      = cast(ushort)mockParams.length;
        hp.rpc_count        = cast(ushort)mockRpcs.length;
        hp.node_flags       = atomicLoad(p1NodeFlags);
        hp.lease_timeout_ms = 250;
        hp.mac              = [0x60, 0x52, 0xD0, 0x01, 0x02, 0x03];
        hp.rack_slot        = atomicLoad(p1RackSlot);
        hp.reserved0        = 0;
        return mlBuildFrame(outFrame, ML_OP_HELLO, seq, MOCK_P1_UID, &hp, cast(ushort)hp.sizeof);
    }

    sockaddr_in hostAddr;
    memset(&hostAddr, 0, hostAddr.sizeof);
    hostAddr.sin_family      = AF_INET;
    hostAddr.sin_port        = htons(hostPort);
    hostAddr.sin_addr.s_addr = inet_addr("127.0.0.1");

    auto p1Thr = new Thread({
        ushort leaseMs  = 250;
        ulong  lastCyMs = 0;
        bool   leased   = false;
        bool   slowRpcPending = false;
        ulong  slowRpcReadyMs = 0;
        ushort slowRpcHdrFlags = 0;
        MlRpcResp slowRpcResp;
        sockaddr_in slowRpcSrc;
        socklen_t   slowRpcSrcLen = 0;
        ubyte[MECHLINK_MAX_UDP_BYTES + 64] rxBuf;
        ubyte[MECHLINK_MAX_UDP_BYTES] txBuf;
        ubyte[MECHLINK_MAX_PAYLOAD_BYTES] plBuf;

        while (atomicLoad(p1Run)) {
            pollfd pfd;
            pfd.fd     = p1Fd;
            pfd.events = POLLIN;
            poll(&pfd, 1, 5);
            if (!atomicLoad(p1Run)) break;

            ulong now = nowMsMl();
            for (int k = 0; k < 16; k++) {
                sockaddr_in src;
                socklen_t srcLen = cast(socklen_t)src.sizeof;
                auto n = recvfrom(p1Fd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&src, &srcLen);
                if (n <= 0) break;

                MlHeader hdr;
                const(ubyte)[] pl;
                if (!mlValidateFrame(rxBuf[0 .. cast(size_t)n], hdr, pl)) continue;
                if (hdr.uid64 != 0 && hdr.uid64 != MOCK_P1_UID) continue;

                if (hdr.opcode == ML_OP_WHOAMI_REQ) {
                    size_t tn = buildP1Hello(hdr.flags, txBuf[]);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_ASSIGN_IP && pl.length >= MlAssignIp.sizeof) {
                    MlAssignIp aip;
                    memcpy(&aip, pl.ptr, aip.sizeof);
                    if (aip.assigned_ipv4_be != 0) {
                        atomicStore(p1Ipv4Be, aip.assigned_ipv4_be);
                        atomicStore(p1RackSlot, aip.rack_slot);
                        if (aip.lease_timeout_ms >= 50) leaseMs = aip.lease_timeout_ms;
                        MlAssignIpAck ack;
                        ack.active_ipv4_be   = aip.assigned_ipv4_be;
                        ack.manifest_hash32  = manifestHash;
                        ack.rack_slot        = aip.rack_slot;
                        ack.status_code      = ML_STATUS_OK;
                        ack.lease_timeout_ms = leaseMs;
                        size_t tn = mlBuildFrame(txBuf[], ML_OP_ASSIGN_IP_ACK, hdr.flags, MOCK_P1_UID, &ack, cast(ushort)ack.sizeof);
                        if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    }
                } else if (hdr.opcode == ML_OP_MANIFEST_REQ && pl.length >= MlManifestReq.sizeof) {
                    MlManifestReq req;
                    memcpy(&req, pl.ptr, req.sizeof);
                    MlManifestRespHdr rh;
                    rh.manifest_hash32 = manifestHash;
                    rh.section         = req.section;
                    rh.reserved        = 0;
                    rh.start_idx       = req.start_idx;
                    size_t off = MlManifestRespHdr.sizeof;

                    if (req.section == ML_SEC_SLOTS) {
                        rh.total_count = cast(ushort)mockSlots.length;
                        ushort cnt = req.start_idx < mockSlots.length ? cast(ushort)(mockSlots.length - req.start_idx) : 0;
                        if (cnt > req.max_items) cnt = req.max_items;
                        rh.item_count = cast(ubyte)cnt;
                        if (cnt > 0) {
                            memcpy(plBuf.ptr + off, &mockSlots[req.start_idx], cnt * MlSlotDesc.sizeof);
                            off += cnt * MlSlotDesc.sizeof;
                        }
                    } else if (req.section == ML_SEC_CHANNELS) {
                        rh.total_count = cast(ushort)mockChans.length;
                        ushort cnt = req.start_idx < mockChans.length ? cast(ushort)(mockChans.length - req.start_idx) : 0;
                        if (cnt > req.max_items) cnt = req.max_items;
                        rh.item_count = cast(ubyte)cnt;
                        if (cnt > 0) {
                            memcpy(plBuf.ptr + off, &mockChans[req.start_idx], cnt * MlChanDesc.sizeof);
                            off += cnt * MlChanDesc.sizeof;
                        }
                    } else if (req.section == ML_SEC_PARAMS) {
                        rh.total_count = cast(ushort)mockParams.length;
                        ushort cnt = req.start_idx < mockParams.length ? cast(ushort)(mockParams.length - req.start_idx) : 0;
                        if (cnt > req.max_items) cnt = req.max_items;
                        rh.item_count = cast(ubyte)cnt;
                        if (cnt > 0) {
                            memcpy(plBuf.ptr + off, &mockParams[req.start_idx], cnt * MlParamDesc.sizeof);
                            off += cnt * MlParamDesc.sizeof;
                        }
                    } else if (req.section == ML_SEC_RPCS) {
                        rh.total_count = cast(ushort)mockRpcs.length;
                        ushort cnt = req.start_idx < mockRpcs.length ? cast(ushort)(mockRpcs.length - req.start_idx) : 0;
                        if (cnt > req.max_items) cnt = req.max_items;
                        rh.item_count = cast(ubyte)cnt;
                        if (cnt > 0) {
                            memcpy(plBuf.ptr + off, &mockRpcs[req.start_idx], cnt * MlRpcDesc.sizeof);
                            off += cnt * MlRpcDesc.sizeof;
                        }
                    }
                    memcpy(plBuf.ptr, &rh, MlManifestRespHdr.sizeof);
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_MANIFEST_RESP, hdr.flags, MOCK_P1_UID, plBuf.ptr, cast(ushort)off);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CONFIGURE && pl.length >= MlConfigureHdr.sizeof) {
                    MlConfigureHdr ch;
                    memcpy(&ch, pl.ptr, ch.sizeof);
                    MlConfigureAck ack;
                    ack.config_gen32    = ch.config_gen32;
                    ack.manifest_hash32 = manifestHash;
                    if (ch.manifest_hash32 != manifestHash) {
                        ack.status_code   = ML_STATUS_HASH_MISMATCH;
                        ack.applied_count = 0;
                    } else {
                        size_t pOff = MlConfigureHdr.sizeof;
                        ushort applied = 0;
                        for (ushort pi = 0; pi < ch.item_count && pOff + MlParamWriteItem.sizeof <= pl.length; pi++) {
                            MlParamWriteItem ps;
                            memcpy(&ps, pl.ptr + pOff, ps.sizeof);
                            pOff += ps.sizeof;
                            if (ps.param_id == 0) {
                                float uv = (ps.param_type == ML_PTYPE_FLOAT32) ? mlUnpackF32(ps.raw_u32) : cast(float)mlUnpackI32(ps.raw_u32);
                                atomicStore(p1AppliedUnits, uv);
                                applied++;
                            } else if (ps.param_id == 1) {
                                atomicStore(p1SafeDuty, mlUnpackF32(ps.raw_u32));
                                applied++;
                            }
                        }
                        atomicStore(p1CfgGen, ch.config_gen32);
                        ushort nf = cast(ushort)((atomicLoad(p1NodeFlags) | ML_NODE_FLAG_CONFIGURED) & ~ML_NODE_FLAG_WATCHDOG_TRIPPED);
                        atomicStore(p1NodeFlags, nf);
                        ack.status_code   = ML_STATUS_OK;
                        ack.applied_count = applied;
                    }
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CONFIGURE_ACK, hdr.flags, MOCK_P1_UID, &ack, cast(ushort)ack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CYCLE_OUT && pl.length >= MlCycleOutHdr.sizeof) {
                    MlCycleOutHdr co;
                    memcpy(&co, pl.ptr, co.sizeof);
                    if (co.lease_timeout_ms >= 50) leaseMs = co.lease_timeout_ms;
                    lastCyMs = now;
                    leased   = true;
                    atomicOp!"+="(p1CycleOutCount, 1UL);

                    size_t wOff = MlCycleOutHdr.sizeof;
                    for (ushort wi = 0; wi < co.out_count && wOff + MlChanWrite.sizeof <= pl.length; wi++) {
                        MlChanWrite cw;
                        memcpy(&cw, pl.ptr + wOff, cw.sizeof);
                        wOff += cw.sizeof;
                        if (cw.chan_id == 4) atomicStore(p1PwmDutyActual, mlUnpackF32(cw.raw_u32));
                        else if (cw.chan_id == 6) atomicStore(p1Do1Actual, cw.raw_u32 != 0 ? 1U : 0U);
                    }

                    bool rtd2Burn = atomicLoad(p1Rtd2Burnout);
                    ushort nf = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_LEASED | ML_NODE_FLAG_CONFIGURED |
                                             (rtd2Burn ? ML_NODE_FLAG_FAULT_PRESENT : 0));
                    atomicStore(p1NodeFlags, nf);

                    enum ushort CH_CNT = 7;
                    size_t valOff   = mlCycleInValuesOffset(CH_CNT);
                    size_t totBytes = mlCycleInPayloadBytes(CH_CNT);
                    memset(plBuf.ptr, 0, totBytes);

                    MlCycleInHdr ci;
                    ci.seq32           = co.seq32;
                    ci.manifest_hash32 = manifestHash;
                    ci.scan_us         = 340;
                    ci.uptime_sec      = 120;
                    ci.node_flags      = nf;
                    ci.channel_count   = CH_CNT;
                    memcpy(plBuf.ptr, &ci, ci.sizeof);

                    ubyte* fPtr = plBuf.ptr + MlCycleInHdr.sizeof;
                    fPtr[1] = rtd2Burn ? ML_FAULT_BURNOUT : cast(ubyte)0;

                    uint[CH_CNT] rawVals;
                    float rtd1Val = (atomicLoad(p1AppliedUnits) < 0.5f) ? 22.5f : 72.5f;
                    rawVals[0] = mlPackF32(rtd1Val);
                    rawVals[1] = mlPackF32(rtd2Burn ? 9999.0f : 73.0f);
                    rawVals[2] = mlPackI32(atomicLoad(p1HscPos));
                    rawVals[3] = mlPackF32(1200.0f);
                    rawVals[4] = mlPackF32(atomicLoad(p1PwmDutyActual));
                    rawVals[5] = mlPackF32(1000.0f);
                    rawVals[6] = atomicLoad(p1Do1Actual);
                    memcpy(plBuf.ptr + valOff, rawVals.ptr, rawVals.sizeof);

                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CYCLE_IN, hdr.flags, MOCK_P1_UID, plBuf.ptr, cast(ushort)totBytes);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_SAFE_OFF) {
                    leased = false;
                    atomicStore(p1PwmDutyActual, atomicLoad(p1SafeDuty));
                    atomicStore(p1Do1Actual, 0U);
                    ushort nf = cast(ushort)((atomicLoad(p1NodeFlags) & ~ML_NODE_FLAG_LEASED) | ML_NODE_FLAG_SAFE_OFF_ACTIVE);
                    atomicStore(p1NodeFlags, nf);
                    MlSafeOffAck ack;
                    ack.node_flags      = nf;
                    ack.reserved        = 0;
                    ack.manifest_hash32 = manifestHash;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_SAFE_OFF_ACK, hdr.flags, MOCK_P1_UID, &ack, cast(ushort)ack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_RPC_CALL && pl.length >= MlRpcCall.sizeof) {
                    MlRpcCall rc;
                    memcpy(&rc, pl.ptr, rc.sizeof);
                    MlRpcResp rr;
                    rr.req_id32 = rc.req_id32;
                    rr.rpc_id   = rc.rpc_id;

                    if (rc.rpc_id == 2) {
                        atomicStore(p1HscPos, 0);
                        rr.status_code = ML_STATUS_OK;
                        rr.result_i32  = 0;
                        rr.result_f32  = 0.0f;
                        mlCopyFixedStr(rr.msg[], "HSC Ch1 zeroed");
                    } else if (rc.rpc_id == 5) {
                        ushort sampCnt = cast(ushort)mlUnpackI32(rc.args_raw[2]);
                        if (sampCnt == 0 || sampCnt > 256) sampCnt = 64;
                        uint ivUs = cast(uint)mlUnpackI32(rc.args_raw[1]);
                        if (ivUs == 0) ivUs = 100;

                        // Stream in 2 chunks to exercise multi-chunk ML_OP_BURST_CHUNK reassembly
                        ushort half = cast(ushort)(sampCnt / 2);
                        ushort[2] starts = [0, half];
                        ushort[2] counts = [half, cast(ushort)(sampCnt - half)];
                        for (size_t ci = 0; ci < 2; ci++) {
                            if (counts[ci] == 0) continue;
                            MlBurstChunkHdr bh;
                            bh.req_id32           = rc.req_id32;
                            bh.chan_id            = cast(ushort)mlUnpackI32(rc.args_raw[0]);
                            bh.total_samples      = sampCnt;
                            bh.chunk_offset       = starts[ci];
                            bh.chunk_count        = counts[ci];
                            bh.sample_interval_us = ivUs;
                            bh.actual_span_us     = sampCnt * ivUs;
                            memcpy(plBuf.ptr, &bh, bh.sizeof);
                            for (ushort si = 0; si < counts[ci]; si++) {
                                float sv = 70.0f + cast(float)(starts[ci] + si) * 0.25f;
                                memcpy(plBuf.ptr + bh.sizeof + si * float.sizeof, &sv, float.sizeof);
                            }
                            size_t bn = mlBuildFrame(txBuf[], ML_OP_BURST_CHUNK, hdr.flags, MOCK_P1_UID,
                                                     plBuf.ptr, cast(ushort)(bh.sizeof + counts[ci] * float.sizeof));
                            if (bn > 0) sendto(p1Fd, txBuf.ptr, bn, 0, cast(const(sockaddr)*)&src, srcLen);
                        }
                        rr.status_code = ML_STATUS_OK;
                        rr.result_i32  = sampCnt;
                        rr.result_f32  = cast(float)(sampCnt * ivUs) / 1000.0f;
                        mlCopyFixedStr(rr.msg[], "Captured 64-sample waveform");
                    } else {
                        rr.status_code = ML_STATUS_OK;
                        rr.result_i32  = 4;
                        rr.result_f32  = 1.0f;
                        mlCopyFixedStr(rr.msg[], "Backplane OK (4 slices, 24V OK)");
                        uint delayMs = atomicLoad(p1SlowRpcDelayMs);
                        if (delayMs > 0) {
                            slowRpcPending  = true;
                            slowRpcReadyMs  = now + cast(ulong)delayMs;
                            slowRpcHdrFlags = hdr.flags;
                            slowRpcResp     = rr;
                            slowRpcSrc      = src;
                            slowRpcSrcLen   = srcLen;
                            continue;
                        }
                    }
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_RPC_RESP, hdr.flags, MOCK_P1_UID, &rr, cast(ushort)rr.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                }
            }

            if (slowRpcPending && now >= slowRpcReadyMs) {
                slowRpcPending = false;
                size_t tn = mlBuildFrame(txBuf[], ML_OP_RPC_RESP, slowRpcHdrFlags, MOCK_P1_UID, &slowRpcResp, cast(ushort)slowRpcResp.sizeof);
                if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&slowRpcSrc, slowRpcSrcLen);
            }

            // Autonomous 250ms Dead-Man Lease Watchdog inside simulated P1AM-200
            if (leased && (now - lastCyMs) > cast(ulong)leaseMs) {
                leased = false;
                atomicStore(p1PwmDutyActual, atomicLoad(p1SafeDuty));
                atomicStore(p1Do1Actual, 0U);
                ushort nf = cast(ushort)((atomicLoad(p1NodeFlags) & ~ML_NODE_FLAG_LEASED) |
                                         ML_NODE_FLAG_SAFE_OFF_ACTIVE | ML_NODE_FLAG_WATCHDOG_TRIPPED);
                atomicStore(p1NodeFlags, nf);
            }
        }
    });
    p1Thr.isDaemon = true;
    p1Thr.start();

    scope(exit) {
        atomicStore(p1Run, false);
        joinThreadQuietly(p1Thr);
        if (p1Fd >= 0) close(p1Fd);
        stopPortSniffer();
        clearPortSniffer();
        stopMechMiniService();
        setMechMiniTestLoopbackIsolation(false);
        clearMechMiniRegistryForTest();
        clearMechLinkRegistryForTest();
        resetShmGlobals();
        g_mech_shm              = prevShm;
        g_cyclic_enabled        = prevCyclic;
        g_safe_mode             = prevSafe;
        g_safe_outputs_on_pause = prevSop;
        g_devices               = prevDevices;
        g_families              = prevFams;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    // 8d. Verify IP_PKTINFO Non-IO Port Drop & Unassigned Port Beacon Detection for MechLink v1
    ubyte[256] p1HelloBuf;
    size_t p1HelloLen = buildP1Hello(1, p1HelloBuf[]);
    assertSelfTest(p1HelloLen > 0, "Failed to build mock P1AM-200 ML_OP_HELLO");

    injectMechMiniUdpPacketWithIfIndexForTest(p1HelloBuf[0 .. p1HelloLen], "192.0.2.99", 12077, 999);
    assertSelfTest(buildMechLinkStateJson()["discovered"].array.length == 0,
        "Non-IO interface ML_OP_HELLO leaked into MechLink discovered list!");

    setMechMiniTestUnassignedIfIndex(778, "enp8s0_sim");
    injectMechMiniUdpPacketWithIfIndexForTest(p1HelloBuf[0 .. p1HelloLen], "192.168.77.197", 12077, 778);
    auto unassMl = buildMechLinkStateJson();
    assertSelfTest(unassMl["discovered"].array.length == 0 &&
        unassMl["unassigned_port_beacons"].array.length == 1 &&
        unassMl["unassigned_port_beacons"].array[0]["board_name"].str == "P1AM-200",
        "Unassigned physical port ML_OP_HELLO was not recorded in unassigned_port_beacons!");
    setMechMiniTestUnassignedIfIndex(778, "");

    // 8d-bis. Wave 1 (d): Manifest max-count & ushort overflow rejection (F-10)
    {
        ubyte[512] badBuf;
        // 1) Reject ML_OP_HELLO exceeding MECHLINK_MAX_SLOTS / CHANNELS / PARAMS / RPCS
        MlHelloPayload overHp;
        mlCopyFixedStr(overHp.node_model[], "ROGUE-NODE");
        mlCopyFixedStr(overHp.fw_version[], "9.9.9");
        overHp.manifest_hash32  = 0xCAFEBABEU;
        overHp.current_ipv4_be  = inet_addr("192.168.77.100");
        overHp.slot_count       = 17;  // > MECHLINK_MAX_SLOTS (16)
        overHp.channel_count    = 300; // > MECHLINK_MAX_CHANNELS (256)
        overHp.param_count      = 300; // > MECHLINK_MAX_PARAMS (256)
        overHp.rpc_count        = 65;  // > MECHLINK_MAX_RPCS (64)
        overHp.lease_timeout_ms = 250;
        size_t overLen = mlBuildFrame(badBuf[], ML_OP_HELLO, 1, 0xBAD0F10000000001UL, &overHp, cast(ushort)overHp.sizeof);
        injectMechMiniRawPacketForTest(badBuf[0 .. overLen], MM_TRANSPORT_ETHERNET_UDP, "192.168.77.100", 12077);
        assertSelfTest(buildMechLinkStateJson()["discovered"].array.length == 0,
            "Oversized ML_OP_HELLO (>16 slots / >256 channels) was not rejected!");

        // 2) Admit valid-count HELLO, then reject oversized total_count (65535) & oversized/wrapping chunk in ML_OP_MANIFEST_RESP
        MlHelloPayload okHp = overHp;
        okHp.slot_count    = 2;
        okHp.channel_count = 2;
        okHp.param_count   = 0;
        okHp.rpc_count     = 0;
        enum ulong ROGUE_UID2 = 0xBAD0F10000000002UL;
        size_t okLen = mlBuildFrame(badBuf[], ML_OP_HELLO, 2, ROGUE_UID2, &okHp, cast(ushort)okHp.sizeof);
        injectMechMiniRawPacketForTest(badBuf[0 .. okLen], MM_TRANSPORT_ETHERNET_UDP, "192.168.77.100", 12077);

        ubyte[MlManifestRespHdr.sizeof + 20 * MlSlotDesc.sizeof] badPl;
        memset(badPl.ptr, 0, badPl.sizeof);
        MlManifestRespHdr brh;
        brh.manifest_hash32 = 0xCAFEBABEU;
        brh.section         = ML_SEC_SLOTS;
        brh.start_idx       = 0;
        brh.total_count     = 65535; // Exceeds MECHLINK_MAX_SLOTS and triggers ushort wrap hazard if unclamped
        brh.item_count      = 1;
        memcpy(badPl.ptr, &brh, brh.sizeof);
        size_t brLen = mlBuildFrame(badBuf[], ML_OP_MANIFEST_RESP, 3, ROGUE_UID2, badPl.ptr,
                                    cast(ushort)(MlManifestRespHdr.sizeof + MlSlotDesc.sizeof));
        injectMechMiniRawPacketForTest(badBuf[0 .. brLen], MM_TRANSPORT_ETHERNET_UDP, "192.168.77.100", 12077);

        // Re-arm fetch and send 18 slot items (> MECHLINK_MAX_SLOTS = 16)
        injectMechMiniRawPacketForTest(badBuf[0 .. okLen], MM_TRANSPORT_ETHERNET_UDP, "192.168.77.100", 12077);
        brh.total_count = 16;
        brh.start_idx   = 0;
        brh.item_count  = 18;
        memcpy(badPl.ptr, &brh, brh.sizeof);
        ubyte[1024] badBigFrame;
        size_t brLen2 = mlBuildFrame(badBigFrame[], ML_OP_MANIFEST_RESP, 4, ROGUE_UID2, badPl.ptr,
                                     cast(ushort)(MlManifestRespHdr.sizeof + 18 * MlSlotDesc.sizeof));
        injectMechMiniRawPacketForTest(badBigFrame[0 .. brLen2], MM_TRANSPORT_ETHERNET_UDP, "192.168.77.100", 12077);

        auto rogueSt = buildMechLinkStateJson()["discovered"].array;
        assertSelfTest(rogueSt.length == 1 &&
            rogueSt[0]["manifest_ready"].type == JSONType.false_ &&
            rogueSt[0]["crc_err_count"].integer >= 2,
            "Oversized/overflow ML_OP_MANIFEST_RESP was not rejected by F-10 bounds guard!");
        clearMechLinkRegistryForTest();
    }

    // 8e. Boot P1AM-200 on Dedicated Local I/O -> Staging IP (.100) + Pipelined 4-Section Manifest Hydration
    assertSelfTest(
        sendto(p1Fd, p1HelloBuf.ptr, p1HelloLen, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)p1HelloLen,
        "sendto(p1HelloBuf) failed"
    );

    bool manifestHydrated = false;
    for (int w = 0; w < 60; w++) {
        drainSharedUdpSocketOnce(10);
        auto stj = buildMechLinkStateJson();
        if (stj["discovered"].array.length == 1 &&
            stj["discovered"].array[0]["manifest_ready"].type == JSONType.true_) {
            auto dn = stj["discovered"].array[0];
            assertSelfTest(dn["node_model"].str == "P1AM-200" &&
                dn["base_24v_active"].type == JSONType.true_ &&
                dn["slots"].array.length == 4 &&
                dn["channels"].array.length == 7 &&
                dn["params"].array.length == 2 &&
                dn["rpcs"].array.length == 3,
                "Discovered P1AM-200 manifest counts mismatch");
            manifestHydrated = true;
            break;
        }
        Thread.sleep(dur!"msecs"(10));
    }
    assertSelfTest(manifestHydrated, "Coordinator failed to assign staging IP and hydrate 4-section MechLink manifest");
    assertSelfTest(atomicLoad(p1Ipv4Be) == inet_addr("192.168.77.100"),
        "Expected P1AM-200 staging IP 192.168.77.100 prior to slot adoption");

    // 8f. Adopt as Slot 1 (p1am_rack -> 192.168.77.11) + Inline Tag Rename + Deterministic Cyclic Scan
    string err;
    assertSelfTest(adoptMechLinkNode(mlDb, "5031414D32303001", "p1am_rack", err, 1),
        "adoptMechLinkNode(Slot 1) failed: " ~ err);
    assertSelfTest(atomicLoad(p1Ipv4Be) == inet_addr("192.168.77.11") && atomicLoad(p1RackSlot) == 1,
        "Adopted P1AM-200 did not receive deterministic Slot 1 IP 192.168.77.11");

    // Rename channel 6 (s4_do1) -> main_contactor
    assertSelfTest(configureMechLinkChannel(mlDb, "5031414D32303001", 6, "main_contactor", false, false, 0.0, false, 0.0, 250, err),
        "configureMechLinkChannel(main_contactor) failed: " ~ err);
    assertSelfTest(getGlobalSlotIndexStrict("P1AM_RACK", "main_contactor") >= 0,
        "Renamed tag P1AM_RACK.main_contactor missing from /dev/shm/mech_gvl");

    g_safe_mode      = false;
    g_cyclic_enabled = true;
    mech_gvl_set_bool("P1AM_RACK.main_contactor", 1);
    mech_gvl_set_float("P1AM_RACK.s3_pwm1_duty", 62.5);

    for (int cyc = 0; cyc < 10; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if (atomicLoad(p1Do1Actual) == 1U && fabs(mech_gvl_get_float("P1AM_RACK.s1_rtd1") - 72.5) < 1e-3) break;
    }
    assertSelfTest(atomicLoad(p1Do1Actual) == 1U, "Slot 4 Relay DO1 (main_contactor) did not energize");
    assertSelfTest(fabs(atomicLoad(p1PwmDutyActual) - 62.5f) < 1e-3, "Slot 3 PWM1 duty did not reach 62.5%");
    assertSelfTest(fabs(mech_gvl_get_float("P1AM_RACK.s1_rtd1") - 72.5) < 1e-3, "Slot 1 RTD1 72.5 degF not hydrated in SHM");
    assertSelfTest(mech_gvl_get_int("P1AM_RACK.s2_hsc1_pos") == 4800, "Slot 2 HSC1 4800 counts not hydrated in SHM");
    assertSelfTest(mech_gvl_get_bool("P1AM_RACK.base_24v_ok") == 1 && mech_gvl_get_int("P1AM_RACK.scan_us") == 340,
        "System diagnostic tags base_24v_ok / scan_us mismatch in SHM");

    // 8g. Per-Channel Open-Wire Burnout Fault -> GVL_QUALITY_FAULT + Output Force Override
    atomicStore(p1Rtd2Burnout, true);
    for (int cyc = 0; cyc < 5; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(5));
    }
    int rtd2Slot = getGlobalSlotIndexStrict("P1AM_RACK", "s1_rtd2");
    assertSelfTest(rtd2Slot >= 0 && g_mech_shm.globals[rtd2Slot].quality == GVL_QUALITY_FAULT,
        "RTD2 ML_FAULT_BURNOUT did not mark /dev/shm/mech_gvl slot with GVL_QUALITY_FAULT");
    assertSelfTest(isGlobalStale("P1AM_RACK.s1_rtd2"),
        "isGlobalStale(P1AM_RACK.s1_rtd2) must return true when channel has ML_FAULT_BURNOUT");

    // Wave 1 (b): Verify faulted ML_OP_CYCLE_IN channel writes in ONE seqlock transaction (+2/scan, never +4/scan!)
    {
        int rtd1GoodSlot = getGlobalSlotIndexStrict("P1AM_RACK", "s1_rtd1");
        assertSelfTest(rtd1GoodSlot >= 0, "Missing P1AM_RACK.s1_rtd1 slot");
        drainSharedUdpSocketOnce(2);
        uint seqGood0  = atomicLoad(g_mech_shm.globals[rtd1GoodSlot].seq);
        uint seqFault0 = atomicLoad(g_mech_shm.globals[rtd2Slot].seq);
        mechLinkCyclicScan();
        for (int waitRx = 0; waitRx < 10; waitRx++) {
            drainSharedUdpSocketOnce(2);
            if (atomicLoad(g_mech_shm.globals[rtd1GoodSlot].seq) > seqGood0) break;
        }
        uint dGood  = atomicLoad(g_mech_shm.globals[rtd1GoodSlot].seq) - seqGood0;
        uint dFault = atomicLoad(g_mech_shm.globals[rtd2Slot].seq) - seqFault0;
        assertSelfTest(dGood == 2U && dFault == 2U,
            format("Expected exact +2 seqlock delta on both GOOD (+%u) and FAULT (+%u) channels", dGood, dFault));
    }

    // Force PWM1 duty to 25.0% while GVL tag stays 62.5%
    assertSelfTest(configureMechLinkChannel(mlDb, "5031414D32303001", 4, "", true, true, 25.0, false, 0.0, 250, err),
        "configureMechLinkChannel(force PWM=25%) failed: " ~ err);
    assertSelfTest(forcedGlobalsCount() == 1,
        "Unified SHM forcing (F-22) did not reflect MechLink channel force in forcedGlobalsCount()");
    for (int cyc = 0; cyc < 5; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(5));
    }
    assertSelfTest(fabs(atomicLoad(p1PwmDutyActual) - 25.0f) < 1e-3, "Output force override (25.0%) was not applied to ML_OP_CYCLE_OUT");

    // Wave 1 (c): Verify unforceAllGlobals() immediately releases MechLink channel force and restores pre-force 62.5% (F-22)
    assertSelfTest(unforceAllGlobals() == 1 && forcedGlobalsCount() == 0,
        "unforceAllGlobals() failed to clear MechLink forced channel");
    for (int cyc = 0; cyc < 5; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if (fabs(atomicLoad(p1PwmDutyActual) - 62.5f) < 1e-3) break;
    }
    assertSelfTest(fabs(atomicLoad(p1PwmDutyActual) - 62.5f) < 1e-3,
        "unforceAllGlobals() did not restore pre-force 62.5% PWM output on ML_OP_CYCLE_OUT");
    assertSelfTest(buildMechLinkStateJson()["adopted"][0]["channels"][4]["forced"].type == JSONType.false_,
        "buildMechLinkStateJson still reported forced=true after unforceAllGlobals()");

    // Re-apply force 25.0% for 8h check, then unforce in 8j as before
    assertSelfTest(configureMechLinkChannel(mlDb, "5031414D32303001", 4, "", true, true, 25.0, false, 0.0, 250, err),
        "Re-force PWM=25% failed: " ~ err);

    // 8h. Plane 2 Edge Slice Parameter Push (degF -> degC + safe duty 5.0%)
    double[ushort] pUpdates;
    pUpdates[0] = 0.0; // 0 = degC
    pUpdates[1] = 5.0; // 5.0% safe duty on watchdog/safe-off
    assertSelfTest(configureMechLinkParams(mlDb, "5031414D32303001", pUpdates, false, err),
        "configureMechLinkParams failed: " ~ err);
    for (int cyc = 0; cyc < 6; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(5));
        if (fabs(mech_gvl_get_float("P1AM_RACK.s1_rtd1") - 22.5) < 1e-3) break;
    }
    assertSelfTest(fabs(mech_gvl_get_float("P1AM_RACK.s1_rtd1") - 22.5) < 1e-3,
        "Edge parameter s1_units=degC did not switch RTD1 telemetry to 22.5 degC");

    // 8i. Plane 4 Async RPC + Multi-Chunk High-Speed Burst Capture (`capture_burst` & `hsc_zero`)
    JSONValue rpcResp;
    assertSelfTest(invokeMechLinkRpc("5031414D32303001", 5, [0.0, 100.0, 64.0], rpcResp, err),
        "invokeMechLinkRpc(capture_burst) failed: " ~ err);
    assertSelfTest("burst" in rpcResp &&
        rpcResp["burst"]["complete"].type == JSONType.true_ &&
        rpcResp["burst"]["samples"].array.length == 64 &&
        fabs(rpcResp["burst"]["samples"].array[0].floating - 70.0) < 1e-3 &&
        fabs(rpcResp["burst"]["samples"].array[63].floating - (70.0 + 63.0 * 0.25)) < 1e-3,
        "Multi-chunk ML_OP_BURST_CHUNK waveform assembly mismatch");

    assertSelfTest(invokeMechLinkRpc("5031414D32303001", 2, [2.0, 1.0], rpcResp, err),
        "invokeMechLinkRpc(hsc_zero) failed: " ~ err);
    for (int cyc = 0; cyc < 5; cyc++) {
        mechLinkCyclicScan();
        if (mech_gvl_get_int("P1AM_RACK.s2_hsc1_pos") == 0) break;
        Thread.sleep(dur!"msecs"(5));
    }
    assertSelfTest(mech_gvl_get_int("P1AM_RACK.s2_hsc1_pos") == 0, "hsc_zero RPC did not zero HSC1 position");

    // Wave 1 (e): Verify uninterrupted ML_OP_CYCLE_OUT emission while slow RPC (>250ms lease!) is in flight (F-05)
    {
        atomicStore(p1SlowRpcDelayMs, 320U); // 320ms > 250ms dead-man lease!
        scope(exit) atomicStore(p1SlowRpcDelayMs, 0U);

        ulong cycStart = atomicLoad(p1CycleOutCount);
        shared bool slowDone = false;
        shared bool slowOk   = false;
        string slowErrStr;
        auto rpcCallerThr = new Thread({
            JSONValue sr;
            string se;
            bool ok = invokeMechLinkRpc("5031414D32303001", 1, [], sr, se);
            if (!ok) slowErrStr = se;
            atomicStore(slowOk, ok);
            atomicStore(slowDone, true);
        });
        rpcCallerThr.start();

        for (int tick = 0; tick < 35 && !atomicLoad(slowDone); tick++) {
            mechLinkCyclicScan();
            Thread.sleep(dur!"msecs"(15));
        }
        rpcCallerThr.join();

        ulong cycSentDuringRpc = atomicLoad(p1CycleOutCount) - cycStart;
        assertSelfTest(atomicLoad(slowOk), "Slow 320ms invokeMechLinkRpc failed during cyclic scan: " ~ slowErrStr);
        assertSelfTest(cycSentDuringRpc >= 8UL,
            format("ML_OP_CYCLE_OUT blacked out while rpc_in_flight was active (only %u frames sent)!", cycSentDuringRpc));
        MechLinkDiagSnapshot duringRpcDiag;
        assertSelfTest(getMechLinkDiagnosticsByAlias("p1am_rack", duringRpcDiag) &&
            duringRpcDiag.watchdog_state == "ACTIVE_LEASE" &&
            duringRpcDiag.timeout_count == 0,
            format("Expected ACTIVE_LEASE and 0 timeouts after 320ms in-flight RPC, got state=%s timeouts=%u",
                   duringRpcDiag.watchdog_state, duringRpcDiag.timeout_count));
    }

    // 8j. 250ms Dead-Man Watchdog Expiry + Offline Ghost Purge on Release
    // Unforce PWM first so safe_val / watchdog drop is verified cleanly
    assertSelfTest(configureMechLinkChannel(mlDb, "5031414D32303001", 4, "", true, false, 0.0, false, 0.0, 250, err),
        "Unforce PWM failed: " ~ err);
    mechLinkCyclicScan();
    Thread.sleep(dur!"msecs"(320)); // > 250ms lease_timeout_ms without ML_OP_CYCLE_OUT
    assertSelfTest(atomicLoad(p1Do1Actual) == 0U && fabs(atomicLoad(p1PwmDutyActual) - 5.0f) < 1e-3,
        "250ms dead-man watchdog failed to force DO1=0 and PWM1=safe_duty(5.0%)");
    MechLinkDiagSnapshot mlDiag;
    assertSelfTest(getMechLinkDiagnosticsByAlias("p1am_rack", mlDiag) && mlDiag.watchdog_state == "TRIPPED",
        "Expected host MechLink watchdog_state == TRIPPED after 250ms lease expiry, got " ~ mlDiag.watchdog_state);

    forceMechLinkNodeOfflineForTest(MOCK_P1_UID);
    int rtd1Slot = getGlobalSlotIndexStrict("P1AM_RACK", "s1_rtd1");
    assertSelfTest(rtd1Slot >= 0 && g_mech_shm.globals[rtd1Slot].quality == GVL_QUALITY_STALE,
        "Offline MechLink node did not mark SHM input slots with GVL_QUALITY_STALE");

    unadoptMechLinkByAlias(mlDb, "p1am_rack");
    assertSelfTest(buildMechLinkStateJson()["discovered"].array.length == 0,
        "Releasing offline MechLink slot leaked an offline ghost record into discovered!");

    // 8k. Verify Live Port Sniffer Ring Buffer captured decoded RX & TX MechLink wire frames
    JSONValue snSnap = readPortSnifferJson(0);
    assertSelfTest(snSnap["active"].type == JSONType.true_ &&
        snSnap["mode"].str == "UDP_12077" &&
        snSnap["rx_frames"].integer > 5 &&
        snSnap["tx_frames"].integer > 5 &&
        snSnap["frames"].array.length > 10,
        "Port sniffer :12077 wire tap failed to record RX & TX MechLink traffic");

    bool sawCycleOut = false, sawCycleIn = false, sawBurst = false;
    foreach (fj; snSnap["frames"].array) {
        string nt = fj["note"].str;
        if (nt == "ML CYCLE_OUT") sawCycleOut = true;
        if (nt == "ML CYCLE_IN")  sawCycleIn  = true;
        if (nt == "ML BURST_CHUNK") sawBurst  = true;
        assertSelfTest(fj["hex"].str.length >= 11 && fj["ascii"].str.length >= 4,
            "Sniffer frame missing side-by-side HEX/ASCII representation");
    }
    assertSelfTest(sawCycleOut && sawCycleIn && sawBurst,
        "Port sniffer wire tap missed expected ML CYCLE_OUT / ML CYCLE_IN / ML BURST_CHUNK decoded opcodes");
}

private void testWave2SnapshotSafetyScopingAndRtDecoupling(string workDir) {
    import std.file : readText;
    import std.string : indexOf;
    import hal.hal_mechlink;
    import hal.hal_mech_mini : setMechMiniTestLoopbackIsolation, clearMechMiniRegistryForTest,
        startMechMiniService, stopMechMiniService, drainSharedUdpSocketOnce;
    import process_mapper : evaluateGlobalConditionExpr;
    import control_loops : ControlCard, g_controllers, g_ctrl_mutex, initControlLoops,
        stepPidCard, formatCtrlDlangSnippet;
    import runtime.so_compiler : LogicBlock, g_blocks, g_block_mutex, compileNativeBlock, unloadAllBlockSos,
        g_sdk_schema_gen, g_mech_build_dir;
    import runtime.sandbox_exec : executeBlockRef;
    import runtime.sdk_codegen : generateMechSdkFiles, g_sdk_schema_sig;
    import scheduler : g_tasks, g_task_mutex, quiesceAllTaskThreads;
    import net.routes_fleet : exportFleetSnapshotJson, deployFleetSnapshotJson, computeCartridgeSha256, buildCartridgeCanonicalSummary;
    import net.routes_hmi_webapp : isGlobalWritableByHmiWidget;

    string dbPath = buildPath(workDir, "cartridge_wave2.sqlite");
    sqlite3* w2Db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &w2Db) == SQLITE_OK && w2Db !is null,
        "sqlite3_open failed on cartridge_wave2.sqlite");
    initSchemaOnDb(w2Db);

    string shmW2Path = buildPath(workDir, "shm_gvl_wave2_selftest");
    int shmFd = open(shmW2Path.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Failed to open shm_gvl_wave2_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_wave2_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_wave2_selftest");

    auto prevShm         = g_mech_shm;
    auto prevDb          = g_db;
    string prevCartPath  = g_active_cartridge_path;
    bool prevCyclic      = g_cyclic_enabled;
    bool prevSafe        = g_safe_mode;
    bool prevSop         = g_safe_outputs_on_pause;
    auto prevDevices     = g_devices.dup;
    auto prevFams        = g_families.dup;
    auto prevCtrls       = g_controllers.dup;
    auto prevWatchers    = g_watchers.dup;
    uint prevSdkGen      = g_sdk_schema_gen;
    string prevSdkSig    = g_sdk_schema_sig;

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    g_db = w2Db;
    g_active_cartridge_path = dbPath;
    g_cyclic_enabled = true;
    g_safe_mode = false;
    g_safe_outputs_on_pause = true;

    setMechMiniTestLoopbackIsolation(true);
    clearMechMiniRegistryForTest();
    clearMechLinkRegistryForTest();
    ushort hostPort = startMechMiniService(0, false);
    assertSelfTest(hostPort > 0, "Failed to bind ephemeral localhost UDP port for Wave 2 selftest");

    int p1Fd = socket(AF_INET, SOCK_DGRAM, 0);
    assertSelfTest(p1Fd >= 0, "Failed to create Wave 2 mock P1AM-200 UDP socket");
    {
        int fl = fcntl(p1Fd, F_GETFL, 0);
        if (fl >= 0) fcntl(p1Fd, F_SETFL, fl | O_NONBLOCK);
        sockaddr_in bAddr;
        memset(&bAddr, 0, bAddr.sizeof);
        bAddr.sin_family      = AF_INET;
        bAddr.sin_port        = htons(0);
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(p1Fd, cast(const(sockaddr)*)&bAddr, cast(socklen_t)bAddr.sizeof) == 0,
            "Failed to bind Wave 2 mock P1AM-200 UDP socket");
    }

    shared bool p1Run = true;
    shared uint cycleOutRxCount = 0;
    shared uint lastDo1Written  = 0;

    enum ulong W2_P1_UID = 0x5732_5031_414D_0001UL;
    MlSlotDesc[2] w2Slots;
    w2Slots[0] = MlSlotDesc(1, ML_MOD_DO,  1, 0, 0x00000201U); mlCopyFixedStr(w2Slots[0].module_name[], "P1-08TD2");
    w2Slots[1] = MlSlotDesc(2, ML_MOD_RTD, 1, 1, 0x00000401U); mlCopyFixedStr(w2Slots[1].module_name[], "P1-04RTD");

    MlChanDesc[2] w2Chans;
    w2Chans[0] = MlChanDesc(0, 1, 1, ML_DTYPE_BOOL_OUT,   0); mlCopyFixedStr(w2Chans[0].default_name[], "s1_do1");  mlCopyFixedStr(w2Chans[0].unit_str[], "");
    w2Chans[1] = MlChanDesc(1, 2, 1, ML_DTYPE_FLOAT32_IN, 0); mlCopyFixedStr(w2Chans[1].default_name[], "s2_rtd1"); mlCopyFixedStr(w2Chans[1].unit_str[], "degF");

    MlParamDesc[1] w2Params;
    w2Params[0].param_id    = 0;
    w2Params[0].slot_idx    = 2;
    w2Params[0].phys_ch     = 0;
    w2Params[0].param_type  = ML_PTYPE_ENUM_U8;
    w2Params[0].default_val = 1.0f;
    w2Params[0].min_val     = 0.0f;
    w2Params[0].max_val     = 1.0f;
    mlCopyFixedStr(w2Params[0].name[], "s2_units");
    mlCopyFixedStr(w2Params[0].unit_or_enum_csv[], "0=degC,1=degF");

    uint w2Hash = 2166136261U;
    w2Hash = mlFnv1a32Update(w2Hash, w2Slots.ptr, w2Slots.sizeof);
    w2Hash = mlFnv1a32Update(w2Hash, w2Chans.ptr, w2Chans.sizeof);
    w2Hash = mlFnv1a32Update(w2Hash, w2Params.ptr, w2Params.sizeof);

    size_t buildW2Hello(ushort seq, ubyte[] outFrame) {
        MlHelloPayload hp;
        mlCopyFixedStr(hp.node_model[], "P1AM-200");
        mlCopyFixedStr(hp.fw_version[], "1.1.0");
        hp.manifest_hash32  = w2Hash;
        hp.current_ipv4_be  = inet_addr("192.168.77.11");
        hp.slot_count       = cast(ushort)w2Slots.length;
        hp.channel_count    = cast(ushort)w2Chans.length;
        hp.param_count      = cast(ushort)w2Params.length;
        hp.rpc_count        = 0;
        hp.node_flags       = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_CONFIGURED);
        hp.rack_slot        = 1;
        hp.lease_timeout_ms = 250;
        return mlBuildFrame(outFrame, ML_OP_HELLO, seq, W2_P1_UID, &hp, cast(ushort)hp.sizeof);
    }

    auto p1Thr = new Thread({
        ubyte[MECH_MINI_MAX_RAW_FRAME + 32] rxBuf;
        ubyte[MECH_MINI_MAX_RAW_FRAME] txBuf;
        ubyte[512] plBuf;
        while (atomicLoad(p1Run)) {
            pollfd pfd;
            pfd.fd     = p1Fd;
            pfd.events = POLLIN;
            poll(&pfd, 1, 2);
            if (!atomicLoad(p1Run)) break;
            for (int k = 0; k < 16; k++) {
                sockaddr_in src;
                socklen_t srcLen = cast(socklen_t)src.sizeof;
                auto n = recvfrom(p1Fd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&src, &srcLen);
                if (n <= 0) break;
                MlHeader hdr;
                const(ubyte)[] pl;
                if (!mlValidateFrame(rxBuf[0 .. cast(size_t)n], hdr, pl)) continue;
                if (hdr.uid64 != 0 && hdr.uid64 != W2_P1_UID) continue;
                if (hdr.opcode == ML_OP_WHOAMI_REQ) {
                    size_t tn = buildW2Hello(hdr.flags, txBuf[]);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_ASSIGN_IP && pl.length >= MlAssignIp.sizeof) {
                    MlAssignIp aip;
                    memcpy(&aip, pl.ptr, aip.sizeof);
                    MlAssignIpAck ack;
                    ack.active_ipv4_be   = aip.assigned_ipv4_be;
                    ack.manifest_hash32  = w2Hash;
                    ack.rack_slot        = aip.rack_slot;
                    ack.status_code      = ML_STATUS_OK;
                    ack.lease_timeout_ms = aip.lease_timeout_ms >= 50 ? aip.lease_timeout_ms : 250;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_ASSIGN_IP_ACK, hdr.flags, W2_P1_UID, &ack, cast(ushort)ack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_MANIFEST_REQ && pl.length >= MlManifestReq.sizeof) {
                    MlManifestReq req;
                    memcpy(&req, pl.ptr, req.sizeof);
                    MlManifestRespHdr rh;
                    rh.manifest_hash32 = w2Hash;
                    rh.section         = req.section;
                    rh.start_idx       = req.start_idx;
                    size_t off = MlManifestRespHdr.sizeof;
                    if (req.section == ML_SEC_SLOTS) {
                        rh.total_count = cast(ushort)w2Slots.length;
                        rh.item_count  = cast(ubyte)w2Slots.length;
                        memcpy(plBuf.ptr + off, w2Slots.ptr, w2Slots.sizeof);
                        off += w2Slots.sizeof;
                    } else if (req.section == ML_SEC_CHANNELS) {
                        rh.total_count = cast(ushort)w2Chans.length;
                        rh.item_count  = cast(ubyte)w2Chans.length;
                        memcpy(plBuf.ptr + off, w2Chans.ptr, w2Chans.sizeof);
                        off += w2Chans.sizeof;
                    } else if (req.section == ML_SEC_PARAMS) {
                        rh.total_count = cast(ushort)w2Params.length;
                        rh.item_count  = cast(ubyte)w2Params.length;
                        memcpy(plBuf.ptr + off, w2Params.ptr, w2Params.sizeof);
                        off += w2Params.sizeof;
                    } else {
                        rh.total_count = 0;
                        rh.item_count  = 0;
                    }
                    memcpy(plBuf.ptr, &rh, rh.sizeof);
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_MANIFEST_RESP, hdr.flags, W2_P1_UID, plBuf.ptr, cast(ushort)off);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CONFIGURE && pl.length >= MlConfigureHdr.sizeof) {
                    MlConfigureHdr chdr;
                    memcpy(&chdr, pl.ptr, chdr.sizeof);
                    MlConfigureAck cack;
                    cack.config_gen32    = chdr.config_gen32;
                    cack.manifest_hash32 = w2Hash;
                    cack.status_code     = ML_STATUS_OK;
                    cack.applied_count   = chdr.item_count;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CONFIGURE_ACK, hdr.flags, W2_P1_UID, &cack, cast(ushort)cack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CYCLE_OUT && pl.length >= MlCycleOutHdr.sizeof) {
                    MlCycleOutHdr co;
                    memcpy(&co, pl.ptr, co.sizeof);
                    size_t wOff = MlCycleOutHdr.sizeof;
                    for (ushort wi = 0; wi < co.out_count && wOff + MlChanWrite.sizeof <= pl.length; wi++) {
                        MlChanWrite cw;
                        memcpy(&cw, pl.ptr + wOff, cw.sizeof);
                        wOff += cw.sizeof;
                        if (cw.chan_id == 0) {
                            atomicStore(lastDo1Written, cw.raw_u32 != 0 ? 1U : 0U);
                        }
                    }
                    atomicOp!"+="(cycleOutRxCount, 1U);

                    enum ushort CH_CNT = 2;
                    size_t valOff   = mlCycleInValuesOffset(CH_CNT);
                    size_t totBytes = mlCycleInPayloadBytes(CH_CNT);
                    memset(plBuf.ptr, 0, totBytes);

                    MlCycleInHdr ci;
                    ci.seq32           = co.seq32;
                    ci.manifest_hash32 = w2Hash;
                    ci.scan_us         = 340;
                    ci.uptime_sec      = 120;
                    ci.node_flags      = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_LEASED | ML_NODE_FLAG_CONFIGURED);
                    ci.channel_count   = CH_CNT;
                    memcpy(plBuf.ptr, &ci, ci.sizeof);

                    uint[CH_CNT] rawVals;
                    rawVals[0] = atomicLoad(lastDo1Written);
                    rawVals[1] = mlPackF32(74.5f);
                    memcpy(plBuf.ptr + valOff, rawVals.ptr, rawVals.sizeof);
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CYCLE_IN, hdr.flags, W2_P1_UID, plBuf.ptr, cast(ushort)totBytes);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                }
            }
        }
    });
    p1Thr.isDaemon = true;
    p1Thr.start();

    scope(exit) {
        quiesceAllTaskThreads();
        atomicStore(p1Run, false);
        joinThreadQuietly(p1Thr);
        if (p1Fd >= 0) close(p1Fd);
        stopMechMiniService();
        setMechMiniTestLoopbackIsolation(false);
        clearMechMiniRegistryForTest();
        clearMechLinkRegistryForTest();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = null; }
        synchronized (g_task_mutex) { g_tasks = null; }
        resetShmGlobals();
        g_mech_shm              = prevShm;
        g_db                    = prevDb;
        g_active_cartridge_path = prevCartPath;
        g_cyclic_enabled        = prevCyclic;
        g_safe_mode             = prevSafe;
        g_safe_outputs_on_pause = prevSop;
        g_devices               = prevDevices;
        g_families              = prevFams;
        g_controllers           = prevCtrls;
        g_watchers              = prevWatchers;
        g_sdk_schema_gen        = prevSdkGen;
        g_sdk_schema_sig        = prevSdkSig;
        if (w2Db !is null) sqlite3_close(w2Db);
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    // 9a. Fail-Closed Process Interlocks & HAL Watchdog Tag Sanitization (F-12)
    registerOrUpdateGlobal("s1_di1", "bool", "true", 0, "Rack 1 Gate Sensor", "00:00:00", "true", 0, false, false, "P1AM_RACK", "read_only");
    assertSelfTest(normalizeCanonicalGlobalRef("g.p1am_rack.s1_di1 (bool)") == "P1AM_RACK.s1_di1",
        "normalizeCanonicalGlobalRef failed to strip 'g.' and '(bool)'");
    assertSelfTest(shmFindSlotBySlice(g_mech_shm, "g.p1am_rack.s1_di1 (bool)") >= 0,
        "shmFindSlotBySlice failed on display-formatted 'g.p1am_rack.s1_di1 (bool)'");
    assertSelfTest(evaluateGlobalConditionExpr("g.p1am_rack.s1_di1 == true"),
        "Healthy P1AM_RACK.s1_di1 == true condition should evaluate true");
    assertSelfTest(!evaluateGlobalConditionExpr("g.p1am_rack.missing_gate == true"),
        "Missing sensor tag in evaluateGlobalConditionExpr MUST fail closed (false), not true!");
    assertSelfTest(!evaluateGlobalConditionExpr("g.p1am_rack.missing_gate"),
        "Missing bare sensor tag in evaluateGlobalConditionExpr MUST fail closed (false)!");
    assertSelfTest(isGlobalStale("g.p1am_rack.missing_gate (bool)"),
        "Missing watchdog tag MUST report stale (fail-closed)!");

    int diSlot = getGlobalSlotIndexStrict("P1AM_RACK", "s1_di1");
    assertSelfTest(diSlot >= 0 && g_mech_shm.globals[diSlot].read_only == 1,
        "read_only GlobalMeta did not set ShmVarSlot.read_only = 1");
    g_mech_shm.globals[diSlot].quality = GVL_QUALITY_FAULT;
    assertSelfTest(!evaluateGlobalConditionExpr("g.p1am_rack.s1_di1 == true"),
        "GVL_QUALITY_FAULT sensor MUST fail closed (false) in evaluateGlobalConditionExpr!");
    assertSelfTest(isGlobalStale("g.p1am_rack.s1_di1 (bool)"),
        "GVL_QUALITY_FAULT sensor MUST trigger isGlobalStale == true for FORCE_OFF watchdog!");
    g_mech_shm.globals[diSlot].quality = GVL_QUALITY_STALE;
    assertSelfTest(!evaluateGlobalConditionExpr("g.p1am_rack.s1_di1 == true"),
        "GVL_QUALITY_STALE sensor MUST fail closed (false) in evaluateGlobalConditionExpr!");
    g_mech_shm.globals[diSlot].quality = GVL_QUALITY_GOOD;
    g_mech_shm.globals[diSlot].updated_ns = monotonicNs();
    assertSelfTest(!isGlobalStale("g.p1am_rack.s1_di1 (bool)"),
        "Fresh GVL_QUALITY_GOOD sensor should not be marked stale");

    // 9b. Strict Multi-Rack Scoping, read_only _IN Guard & PID Fault Anti-Windup (F-13, F-25)
    registerOrUpdateGlobal("s2_temp1", "float", "105.0", 0, "Rack 1 Temp", "00:00:00", "105.0", 0, false, false, "RACK1", "read_only");
    registerOrUpdateGlobal("s2_temp1", "float", "180.0", 0, "Rack 2 Temp", "00:00:00", "180.0", 0, false, false, "RACK2", "read_only");
    registerOrUpdateGlobal("sp_temp",  "float", "200.0", 0, "Rack 2 SP",   "00:00:00", "200.0", 0, false, false, "RACK2", "read_write");
    registerOrUpdateGlobal("ssr_duty", "float", "0.0",   0, "Rack 2 Out",  "00:00:00", "0.0",   0, false, false, "RACK2", "read_write");

    int r1Slot = shmFindSlotBySlice(g_mech_shm, "rack1.s2_temp1", false);
    int r2Slot = shmFindSlotBySlice(g_mech_shm, "rack2.s2_temp1", false);
    int r3Slot = shmFindSlotBySlice(g_mech_shm, "rack3.s2_temp1", false);
    assertSelfTest(r1Slot >= 0 && r2Slot >= 0 && r1Slot != r2Slot && r3Slot == -1,
        "Strict multi-rack shmFindSlotBySlice failed (cross-bound or missed rack family)");
    assertSelfTest(!isGlobalWritableByHmiWidget("rack1.s2_temp1"),
        "read_only hardware _IN channel must never be writable by HMI widget");

    initControlLoops();
    ControlCard pidCard;
    pidCard.card_id    = "zone2_pid";
    pidCard.name       = "Zone 2 Heater PID";
    pidCard.card_type  = "PID";
    pidCard.pv_global  = "g.rack2.s2_temp1 (float)";
    pidCard.sp_global  = "g.rack2.sp_temp";
    pidCard.out_global = "rack2.ssr_duty";
    pidCard.kp         = 1.0;
    pidCard.ki         = 2.0;
    pidCard.kd         = 0.0;
    pidCard.direction  = "REVERSE";
    pidCard.out_min    = 0.0;
    pidCard.out_max    = 100.0;
    synchronized (g_ctrl_mutex) {
        g_controllers = [pidCard];
    }
    string snippet = formatCtrlDlangSnippet(pidCard);
    assertSelfTest(snippet.indexOf("g.g.") < 0 &&
        snippet == `g.rack2.ssr_duty = pid.compute("zone2_pid", g.rack2.s2_temp1, g.rack2.sp_temp);`,
        "formatCtrlDlangSnippet produced malformed scoped PID call: " ~ snippet);

    g_mech_shm.globals[r2Slot].quality    = GVL_QUALITY_GOOD;
    g_mech_shm.globals[r2Slot].updated_ns = monotonicNs();
    double pidOutGood = stepPidCard("zone2_pid", 180.0, 200.0, 0.5);
    double accumGood  = 0.0;
    synchronized (g_ctrl_mutex) { accumGood = g_controllers[0].integral_sum; }
    assertSelfTest(pidOutGood > 20.0 && accumGood > 10.0,
        "PID failed to accumulate integral term on healthy PV");

    // Simulate RTD wire-break FAULT on RACK2.s2_temp1 -> output must drop to safe 0.0 AND integral must freeze!
    g_mech_shm.globals[r2Slot].quality = GVL_QUALITY_FAULT;
    for (int step = 0; step < 5; step++) {
        double pidOutFault = stepPidCard("zone2_pid", 180.0, 200.0, 1.0);
        assertSelfTest(fabs(pidOutFault) < 1e-9,
            "PID did not command safe output 0.0 when PV slot quality == GVL_QUALITY_FAULT");
    }
    synchronized (g_ctrl_mutex) {
        assertSelfTest(fabs(g_controllers[0].integral_sum - accumGood) < 1e-9,
            "PID integral_sum wound up while PV sensor was GVL_QUALITY_FAULT!");
    }
    g_mech_shm.globals[r2Slot].quality    = GVL_QUALITY_GOOD;
    g_mech_shm.globals[r2Slot].updated_ns = monotonicNs();

    // 9c. .so Schema-Gen Invalidation (F-14), dev.isOnline (F-23), and <6ms Immediate Output Flush (F-18)
    registerOrUpdateGlobal("probe_val", "float", "0.0", 0, "Schema Probe", "00:00:00", "0.0", 0, false, false, "GENERAL", "read_write");
    generateMechSdkFiles(true);

    LogicBlock probeBlk;
    probeBlk.name        = "w2_schema_probe";
    probeBlk.block_type  = "DLANG";
    probeBlk.code        = "g.general.probe_val = g.general.probe_val + 1.0;";
    probeBlk.last_status = "IDLE";
    string compErr;
    assertSelfTest(compileNativeBlock(probeBlk, compErr), "Initial compileNativeBlock(w2_schema_probe) failed: " ~ compErr);
    uint genBeforeHydrate = probeBlk.compiled_schema_gen;
    assertSelfTest(genBeforeHydrate == g_mech_shm.header.schema_gen, "compiled_schema_gen not recorded on initial compile");

    // Hydrate & adopt mock P1AM-200 over loopback UDP
    sockaddr_in hostAddr;
    memset(&hostAddr, 0, hostAddr.sizeof);
    hostAddr.sin_family      = AF_INET;
    hostAddr.sin_port        = htons(hostPort);
    hostAddr.sin_addr.s_addr = inet_addr("127.0.0.1");

    ubyte[256] helloBuf;
    size_t helloLen = buildW2Hello(1, helloBuf[]);
    assertSelfTest(sendto(p1Fd, helloBuf.ptr, helloLen, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)helloLen,
        "sendto(helloBuf) failed in Wave 2 selftest");

    bool w2ManifestReady = false;
    for (int w = 0; w < 60; w++) {
        drainSharedUdpSocketOnce(10);
        auto stj = buildMechLinkStateJson();
        if (stj["discovered"].array.length == 1 && stj["discovered"].array[0]["manifest_ready"].type == JSONType.true_) {
            w2ManifestReady = true;
            break;
        }
        Thread.sleep(dur!"msecs"(5));
    }
    assertSelfTest(w2ManifestReady, "Wave 2 mock P1AM-200 manifest did not reach manifest_ready");

    string adoptErr;
    assertSelfTest(adoptMechLinkNode(w2Db, "57325031414D0001", "p1am_rack", adoptErr, 1),
        "adoptMechLinkNode(p1am_rack) failed: " ~ adoptErr);
    flushPendingMechLinkDbSync();

    assertSelfTest(g_mech_shm.header.schema_gen > genBeforeHydrate,
        "Adopting P1AM-200 did not increment g_mech_shm.header.schema_gen");
    string sdkContents = readText(buildPath(g_mech_build_dir, "mech_sdk.d"));
    assertSelfTest(sdkContents.indexOf("s1_do1") >= 0 && sdkContents.indexOf("s2_rtd1") >= 0,
        "flushPendingMechLinkDbSync / adoptMechLinkNode did not regenerate mech_sdk.d with P1AM_RACK channels (F-14)");

    // Execute pre-compiled block: executeBlockRef must detect compiled_schema_gen != schema_gen and recompile automatically!
    auto execRes = executeBlockRef(probeBlk);
    assertSelfTest(execRes["ok"].type == JSONType.true_ &&
        probeBlk.compiled_schema_gen == g_mech_shm.header.schema_gen,
        "executeBlockRef failed to invalidate/recompile stale .so after schema_gen bump (F-14)");

    // Drive initial cycle so P1AM-200 enters ACTIVE_LEASE
    for (int c = 0; c < 4; c++) {
        mechLinkCyclicScan();
        for (int d = 0; d < 10; d++) {
            drainSharedUdpSocketOnce(2);
            if (atomicLoad(cycleOutRxCount) >= cast(uint)(c + 1)) break;
            Thread.sleep(dur!"msecs"(2));
        }
        if (c < 3) Thread.sleep(dur!"msecs"(7));
    }
    assertSelfTest(mech_dev_is_online("p1am_rack") == 1,
        "mech_dev_is_online(\"p1am_rack\") did not report 1 for ACTIVE_LEASE MechLink node (F-23)");
    double staleMs = mech_dev_stale_ms("p1am_rack");
    assertSelfTest(staleMs >= 0.0 && staleMs < 250.0,
        format("mech_dev_stale_ms(\"p1am_rack\") out of range: %.2f ms", staleMs));

    // Verify F-18 < 6 ms immediate output flush when P1AM_RACK.s1_do1 changes right after a scan!
    {
        import hal.hal_mechlink : setMechLinkForceRateLimitForTest;
        setMechLinkForceRateLimitForTest(true);
        scope(exit) setMechLinkForceRateLimitForTest(false);

        // (a) Two back-to-back unchanged scans (<0.1ms apart): first emits, second MUST be rate-limited (+1 total, never +2)
        bool rateLimitVerified = false;
        for (int attempt = 0; attempt < 4; attempt++) {
            Thread.sleep(dur!"msecs"(10));
            drainSharedUdpSocketOnce(2);
            uint tx0 = atomicLoad(cycleOutRxCount);
            ulong tPreNs = monotonicNs();
            mechLinkCyclicScan();
            mechLinkCyclicScan();
            ulong pairSpanNs = monotonicNs() - tPreNs;
            for (int d = 0; d < 25 && atomicLoad(cycleOutRxCount) < tx0 + 1; d++) {
                drainSharedUdpSocketOnce(2);
                Thread.sleep(dur!"msecs"(1));
            }
            Thread.sleep(dur!"msecs"(2));
            drainSharedUdpSocketOnce(1);
            if (pairSpanNs >= 5_000_000UL && attempt < 3) continue;
            rateLimitVerified = (atomicLoad(cycleOutRxCount) == tx0 + 1);
            break;
        }
        assertSelfTest(rateLimitVerified,
            "Unchanged MechLink scan within <6ms should remain rate-limited");

        // (b) Two back-to-back scans where P1AM_RACK.s1_do1 flips immediately (<0.1ms): second MUST bypass 6ms limiter (+2 total)
        Thread.sleep(dur!"msecs"(8));
        uint tx1 = atomicLoad(cycleOutRxCount);
        mechLinkCyclicScan();
        mech_gvl_set_bool("P1AM_RACK.s1_do1", 1);
        mechLinkCyclicScan();
        for (int d = 0; d < 30; d++) {
            drainSharedUdpSocketOnce(2);
            if (atomicLoad(cycleOutRxCount) >= tx1 + 2 && atomicLoad(lastDo1Written) == 1U) break;
            Thread.sleep(dur!"msecs"(1));
        }
        assertSelfTest(atomicLoad(cycleOutRxCount) == tx1 + 2 && atomicLoad(lastDo1Written) == 1U,
            "Outbound channel write within <6ms was dropped by inter-scan rate limiter instead of flushing immediately (F-18)!");
    }

    // 9d. Fleet Snapshot Export/Deploy Round-Trip with plc_tasks, hal_io, nic_roles & preserve_hardware (F-06, F-07, F-09, F-21, F-23)
    synchronized (g_db_mutex) {
        execSql(w2Db, "INSERT OR REPLACE INTO nic_roles (ifname, role, ipv4_cidr, updated_at) VALUES ('enp8s0_sim', 'DEDICATED_LOCAL_IO', '192.168.77.1/24', '12:00:00');");
        execSql(w2Db, "INSERT OR REPLACE INTO hal_io_points (point, direction, mirror_global, description, bcm_pin, active_low, state, updated_at, fail_safe_mode, watchdog_global, io_type, driver_mode, target_block, target_hal_driver, target_hal_fn, target_device, on_payload, off_payload, hw_address, analog_value, unit) VALUES ('DO_0', 'OUT', 'g.general.probe_val (float)', 'Aux Relay', 0, 0, 0, '12:00:00', 'FORCE_OFF', 'g.p1am_rack.s1_di1 (bool)', 'DO', 'VIRTUAL_HAL', '', '', '', '', '', '', '/dev/shm/mech_gvl:DO_0', 0.0, '');");
        execSql(w2Db, "INSERT OR REPLACE INTO plc_tasks (task_name, interval_ms, display_unit, priority, enabled, description, cpu_core, owned_families) VALUES ('TASK_FAST_20MS', 20.0, 'ms', 1, 0, 'Fast Scan', -1, 'GENERAL');");
        execSql(w2Db, "INSERT OR REPLACE INTO sys_processes (process_id, title, family, token_prefix, state, stations_json, steps_json, updated_at) VALUES ('w2_line', 'Wave 2 Line', 'GENERAL', 'W2_', 'STOPPED', '[]', '[]', '12:00:00');");
        execSql(w2Db, "INSERT OR REPLACE INTO logic_blocks (name, block_type, task_name, enabled, code, params_json, last_status) VALUES ('w2_schema_probe', 'DLANG', 'TASK_FAST_20MS', 1, 'g.general.probe_val = g.general.probe_val + 1.0;', '[]', 'IDLE');");
    }
    hydrateFromActiveDb(true);

    string sha1 = computeCartridgeSha256();
    assertSelfTest(sha1.length == 64, "computeCartridgeSha256 returned invalid digest");

    JSONValue snap = exportFleetSnapshotJson();
    assertSelfTest("nic_roles" in snap && snap["nic_roles"].array.length >= 1,
        "exportFleetSnapshotJson omitted nic_roles (F-21)");
    assertSelfTest("sys_devices" in snap && snap["sys_devices"].array.length >= 1,
        "exportFleetSnapshotJson omitted sys_devices (F-21)");
    assertSelfTest("mechlink_nodes" in snap && snap["mechlink_nodes"].array.length == 1,
        "exportFleetSnapshotJson omitted mechlink_nodes (F-21)");

    // Simulate deploying a peer snapshot that carries a DIFFERENT remote uid_hex and omits cpu_core on plc_tasks
    JSONValue peerSnap = parseJSON(snap.toString());
    peerSnap["mechlink_nodes"].array[0]["uid_hex"] = JSONValue("9999999999999999");
    peerSnap["mechlink_nodes"].array[0]["overrides_json"] = JSONValue(`{"params":{"0":0},"tag_aliases":{"0":"main_contactor"}}`);
    if (peerSnap["tasks"].array.length > 0 && peerSnap["tasks"].array[0].type == JSONType.object) {
        peerSnap["tasks"].array[0].object.remove("cpu_core");
    }

    // Mode 1: preserve_hardware = true (default Fleet Snapshot deploy) -> MUST keep local uid_hex 57325031414D0001!
    JSONValue depPreserve = deployFleetSnapshotJson(peerSnap, true);
    assertSelfTest(depPreserve["ok"].type == JSONType.true_,
        "deployFleetSnapshotJson(preserve_hardware=true) failed: " ~ depPreserve.toString());
    synchronized (g_task_mutex) {
        assertSelfTest(g_tasks.length == 1 && g_tasks[0].cpu_core == -1,
            "deployFleetSnapshotJson did not default missing cpu_core to -1 (F-06)");
    }
    bool sawMechLinkDev = false;
    foreach (ref dv; g_devices) {
        if (dv.name == "p1am_rack" && dv.protocol == "MECHLINK") sawMechLinkDev = true;
    }
    assertSelfTest(sawMechLinkDev, "Cartridge hydrate clobbered sys_devices protocol=MECHLINK (F-23)");

    JSONValue postPreserveSnap = exportFleetSnapshotJson();
    assertSelfTest(postPreserveSnap["mechlink_nodes"].array.length == 1 &&
        postPreserveSnap["mechlink_nodes"].array[0]["uid_hex"].str == "57325031414D0001",
        "deployFleetSnapshotJson(preserve_hardware=true) overwrote local MechLink hardware uid_hex (F-21)!");
    assertSelfTest(postPreserveSnap["mechlink_nodes"].array[0]["overrides_json"].str.indexOf("main_contactor") >= 0,
        "deployFleetSnapshotJson(preserve_hardware=true) did not overlay overrides_json by alias_name!");

    // Also verify saved_tag_aliases overlay applied to hydrated MechLink node (F-14)
    assertSelfTest(getGlobalSlotIndexStrict("P1AM_RACK", "main_contactor") >= 0,
        "hydrateMechLinkFromDb failed to overlay saved_tag_aliases onto MechLink channel!");

    // Mode 2: preserve_hardware = false (full cartridge JSON restore) -> replaces uid_hex & restores hal_io_points
    JSONValue depFull = deployFleetSnapshotJson(peerSnap, false);
    assertSelfTest(depFull["ok"].type == JSONType.true_,
        "deployFleetSnapshotJson(preserve_hardware=false) failed: " ~ depFull.toString());
    JSONValue postFullSnap = exportFleetSnapshotJson();
    assertSelfTest(postFullSnap["mechlink_nodes"].array.length == 1 &&
        postFullSnap["mechlink_nodes"].array[0]["uid_hex"].str == "9999999999999999",
        "deployFleetSnapshotJson(preserve_hardware=false) did not import snapshot uid_hex!");

    bool sawNormalizedHalIo = false;
    auto hioJson = buildHalIoJson();
    if ("points" in hioJson && hioJson["points"].type == JSONType.array) {
        foreach (ptj; hioJson["points"].array) {
            if (ptj.type == JSONType.object &&
                "point" in ptj && ptj["point"].str == "DO_0" &&
                "mirror_global" in ptj && ptj["mirror_global"].str == "GENERAL.probe_val" &&
                "watchdog_global" in ptj && ptj["watchdog_global"].str == "P1AM_RACK.s1_di1") {
                sawNormalizedHalIo = true;
            }
        }
    }
    assertSelfTest(sawNormalizedHalIo,
        "deployFleetSnapshotJson(preserve_hardware=false) did not restore & normalize hal_io_points!");

    quiesceAllTaskThreads();
}

private void testWave3SecurityRbacAndEgw3001Interop(string workDir) {
    import std.file : readText;
    import std.string : indexOf, splitLines;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex;
    import hmi.widget_spec : isTagWritableByHmiConfig;
    import net.auth_rbac : resolveCurrentUser, studioRoleRank, authenticateUserLogin, isUiLoginRequired;
    import net.routes_hmi_webapp : isGlobalWritableByHmiWidget;
    import hal.hal_port_sniffer : startPortSniffer, stopPortSniffer, sendPortSnifferTx;
    import hal.hal_mechlink;
    import hal.hal_mech_mini : setMechMiniTestLoopbackIsolation, clearMechMiniRegistryForTest,
        startMechMiniService, stopMechMiniService, drainSharedUdpSocketOnce;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;

    string dbPath = buildPath(workDir, "cartridge_wave3.sqlite");
    sqlite3* w3Db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &w3Db) == SQLITE_OK && w3Db !is null,
        "sqlite3_open failed on cartridge_wave3.sqlite");
    initSchemaOnDb(w3Db);

    string shmW3Path = buildPath(workDir, "shm_gvl_wave3_selftest");
    int shmFd = open(shmW3Path.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Failed to open shm_gvl_wave3_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_wave3_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_wave3_selftest");

    ensureWebappMutex();
    auto prevShm        = g_mech_shm;
    auto prevDb         = g_db;
    string prevCartPath = g_active_cartridge_path;
    auto prevUsers      = g_users.dup;
    auto prevSessions   = g_sessions.dup;
    auto prevKeys       = g_api_keys.dup;
    string prevLocalTok = g_local_api_token;
    string prevMgrTok   = g_manager_token;
    string prevUuid     = g_node_uuid;
    bool prevHttpInit   = g_http_state_initialized;
    auto prevDevices    = g_devices.dup;
    auto prevFams       = g_families.dup;
    auto prevWatchers   = g_watchers.dup;
    JSONValue prevHmiCfg;
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }
    bool prevWebEnabled;
    string prevWebAuthMode;
    synchronized (g_webapp_mutex) {
        prevWebEnabled  = g_webapp.enabled;
        prevWebAuthMode = g_webapp.auth_mode;
    }

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    g_db = w3Db;
    g_active_cartridge_path = dbPath;
    g_http_state_initialized = true;

    scope(exit) {
        stopPortSniffer();
        stopMechMiniService();
        setMechMiniTestLoopbackIsolation(false);
        clearMechMiniRegistryForTest();
        clearMechLinkRegistryForTest();
        quiesceAllTaskThreads();
        resetShmGlobals();
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        synchronized (g_webapp_mutex) {
            g_webapp.enabled   = prevWebEnabled;
            g_webapp.auth_mode = prevWebAuthMode;
        }
        g_users                  = prevUsers;
        g_sessions               = prevSessions;
        g_api_keys               = prevKeys;
        g_local_api_token        = prevLocalTok;
        g_manager_token          = prevMgrTok;
        g_node_uuid              = prevUuid;
        g_http_state_initialized = prevHttpInit;
        g_devices                = prevDevices;
        g_families               = prevFams;
        g_watchers               = prevWatchers;
        g_mech_shm               = prevShm;
        g_db                     = prevDb;
        g_active_cartridge_path  = prevCartPath;
        if (w3Db !is null) sqlite3_close(w3Db);
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    // -------------------------------------------------------------------------
    // 10a. F-02: resolveCurrentUser("") == ROLE_NONE, CSPRNG initial admin seed,
    //            loopback-only UI session auto-minting, & /api/auth/portal guard
    // -------------------------------------------------------------------------
    JSONValue emptyUser = resolveCurrentUser("");
    assertSelfTest(emptyUser["role"].str == "NONE" &&
        studioRoleRank(emptyUser["role"].str) == ROLE_NONE &&
        emptyUser["username"].str.length == 0,
        "resolveCurrentUser(\"\") MUST return ROLE_NONE, got: " ~ emptyUser.toString());

    JSONValue bogusUser = resolveCurrentUser("nonexistent_bogus_token_0123456789abcdef");
    assertSelfTest(bogusUser["role"].str == "NONE" &&
        studioRoleRank(bogusUser["role"].str) == ROLE_NONE,
        "resolveCurrentUser(unknown) MUST return ROLE_NONE, got: " ~ bogusUser.toString());

    // Hydrate empty cartridge -> must create 0600 .initial_admin_credentials with random password (never admin:admin)
    hydrateFromActiveDb(true);
    string credFile = buildPath(workDir, ".initial_admin_credentials");
    assertSelfTest(exists(credFile), "Brand-new cartridge hydration did not create .initial_admin_credentials (F-02)");
    stat_t credSt;
    assertSelfTest(stat(credFile.toStringz(), &credSt) == 0 && (credSt.st_mode & octal!777) == octal!600,
        ".initial_admin_credentials permissions must be 0600");
    string initAdminPass = "";
    foreach (ln; readText(credFile).splitLines()) {
        if (ln.length > 9 && ln[0 .. 9] == "password=") {
            initAdminPass = ln[9 .. $].strip();
        }
    }
    assertSelfTest(initAdminPass.length >= 24 && initAdminPass != "admin",
        "Initial admin password was not CSPRNG-seeded: " ~ initAdminPass);
    assertSelfTest(isUiLoginRequired(), "Brand-new cartridge must default require_ui_login = true (F-02)");

    int loginSt = 0;
    auto badDefaultLogin = authenticateUserLogin("admin", "admin", "127.0.0.1", loginSt);
    assertSelfTest(loginSt == 401 && badDefaultLogin["ok"].type == JSONType.false_,
        "Legacy admin:admin login succeeded on newly hydrated cartridge (F-02)!");

    auto okInitLogin = authenticateUserLogin("admin", initAdminPass, "127.0.0.1", loginSt);
    assertSelfTest(loginSt == 200 && okInitLogin["ok"].type == JSONType.true_,
        "CSPRNG .initial_admin_credentials password failed to authenticate admin");
    string adminSid = okInitLogin["token"].str;

    static HttpRequest buildHttpReq(string method, string path, string peerIp, string tok = "", string sidCookie = "", string bodyJson = "") {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = peerIp;
        r.headers["host"] = "127.0.0.1:12000";
        r.headers["origin"] = "http://127.0.0.1:12000";
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        if (sidCookie.length > 0) r.headers["cookie"] = "mech_sid=" ~ sidCookie;
        if (bodyJson.length > 0) {
            r.bodyStr = bodyJson;
            r.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return r;
    }

    // With require_ui_login = true: neither LAN nor loopback gets auto-minted session cookie
    {
        auto reqLanRoot = buildHttpReq("GET", "/", "192.0.2.55");
        auto respLanRoot = handleMainRequest(reqLanRoot, false);
        assertSelfTest(("Set-Cookie" in respLanRoot.extraHeaders) is null,
            "Non-loopback GET / auto-minted mech_sid cookie when require_ui_login=true!");
        auto reqLoopRoot = buildHttpReq("GET", "/", "127.0.0.1");
        auto respLoopRoot = handleMainRequest(reqLoopRoot, false);
        assertSelfTest(("Set-Cookie" in respLoopRoot.extraHeaders) is null,
            "Loopback GET / auto-minted mech_sid cookie despite require_ui_login=true!");
        auto reqLanState = buildHttpReq("GET", "/api/state", "192.0.2.55");
        assertSelfTest(handleMainRequest(reqLanState, false).status == 401,
            "Unauthenticated LAN GET /api/state was not rejected with 401!");
    }

    // With require_ui_login = false: ONLY loopback (127.0.0.1 / ::1 / ::ffff:127.0.0.1) may auto-mint; LAN 192.0.2.55 is STILL denied!
    synchronized (g_db_mutex) { setSysKv(w3Db, "require_ui_login", "false"); }
    assertSelfTest(!isUiLoginRequired(), "setSysKv(require_ui_login=false) did not take effect");
    {
        auto reqLanRoot2 = buildHttpReq("GET", "/", "192.0.2.55");
        auto respLanRoot2 = handleMainRequest(reqLanRoot2, false);
        assertSelfTest(("Set-Cookie" in respLanRoot2.extraHeaders) is null,
            "Non-loopback GET / auto-minted mech_sid cookie when require_ui_login=false (F-02)!");
        auto reqLanState2 = buildHttpReq("GET", "/api/state", "192.0.2.55");
        assertSelfTest(handleMainRequest(reqLanState2, false).status == 401,
            "Non-loopback unauthenticated GET /api/state bypassed auth when require_ui_login=false (F-02)!");

        foreach (lbIp; ["127.0.0.1", "::1", "::ffff:127.0.0.1"]) {
            auto reqLbRoot = buildHttpReq("GET", "/", lbIp);
            auto respLbRoot = handleMainRequest(reqLbRoot, false);
            assertSelfTest(("Set-Cookie" in respLbRoot.extraHeaders) !is null &&
                respLbRoot.extraHeaders["Set-Cookie"].indexOf("mech_sid=") >= 0,
                "Loopback GET / from " ~ lbIp ~ " failed to auto-mint local UI session when require_ui_login=false");
        }
        auto reqLbState = buildHttpReq("GET", "/api/state", "127.0.0.1");
        assertSelfTest(handleMainRequest(reqLbState, false).status == 200,
            "Loopback GET /api/state failed when require_ui_login=false");
    }
    synchronized (g_db_mutex) { setSysKv(w3Db, "require_ui_login", "true"); }

    // /api/auth/portal MUST reject password change without valid current_password
    {
        auto reqNoCur = buildHttpReq("POST", "/api/auth/portal", "192.0.2.55", "", adminSid,
            `{"new_password":"Wave3SecurePass!2026","theme":"dark"}`);
        assertSelfTest(handleMainRequest(reqNoCur, false).status == 403,
            "/api/auth/portal allowed password mutation without current_password (F-02)!");

        auto reqWrongCur = buildHttpReq("POST", "/api/auth/portal", "192.0.2.55", "", adminSid,
            `{"current_password":"wrong_current_password","new_password":"Wave3SecurePass!2026","theme":"dark"}`);
        assertSelfTest(handleMainRequest(reqWrongCur, false).status == 403,
            "/api/auth/portal allowed password mutation with wrong current_password (F-02)!");

        auto reqValidCur = buildHttpReq("POST", "/api/auth/portal", "192.0.2.55", "", adminSid,
            format(`{"current_password":%s,"new_password":"Wave3SecurePass!2026","theme":"dark"}`, JSONValue(initAdminPass).toString()));
        assertSelfTest(handleMainRequest(reqValidCur, false).status == 200,
            "/api/auth/portal rejected valid current_password update!");

        int postChangeSt = 0;
        authenticateUserLogin("admin", initAdminPass, "127.0.0.1", postChangeSt);
        assertSelfTest(postChangeSt == 401, "Old password still accepted after /api/auth/portal update!");
        authenticateUserLogin("admin", "Wave3SecurePass!2026", "127.0.0.1", postChangeSt);
        assertSelfTest(postChangeSt == 200, "New password failed after /api/auth/portal update!");
    }

    // -------------------------------------------------------------------------
    // 10b. F-20: :12001 /api/queue/* RBAC, cross-family bare widget block,
    //            ROLE_ADMIN on sniffer/export, & sniffer :12077 fieldbus TX guard
    // -------------------------------------------------------------------------
    enum string W3_RO_KEY  = "w3_readonly_apikey_0123456789abcdef012345";
    enum string W3_OP_KEY  = "w3_operator_apikey_0123456789abcdef012345";
    enum string W3_ENG_KEY = "w3_engineer_apikey_0123456789abcdef012345";
    {
        ApiKeyRecord kRo;  kRo.id = 10;  kRo.name = "w3_ro";  kRo.key_token = W3_RO_KEY;  kRo.role = "READONLY";
        ApiKeyRecord kOp;  kOp.id = 11;  kOp.name = "w3_op";  kOp.key_token = W3_OP_KEY;  kOp.role = "OPERATOR";
        ApiKeyRecord kEng; kEng.id = 12; kEng.name = "w3_eng"; kEng.key_token = W3_ENG_KEY; kEng.role = "ENGINEER";
        g_api_keys ~= [kRo, kOp, kEng];
    }

    ensureQueueGlobalsInShm(w3Db);
    registerOrUpdateGlobal("do1", "bool", "false", 0, "General DO1", "00:00:00", "false", 0, false, false, "GENERAL", "read_write");
    registerOrUpdateGlobal("do1", "bool", "false", 0, "Rack 1 DO1",  "00:00:00", "false", 0, false, false, "RACK1",   "read_write");
    registerOrUpdateGlobal("do1", "bool", "false", 0, "Rack 2 DO1",  "00:00:00", "false", 0, false, false, "RACK2",   "read_write");

    synchronized (g_hmi_mutex) {
        g_hmi_cfg = parseJSON(`{
            "widgets": [
                {"id":"w_q","type":"custom_job_queue"},
                {"id":"w_bare_do1","type":"gui_button","bind_global":"do1"}
            ]
        }`);
    }

    // Bare widget tag "do1" MUST NOT allow cross-family writes to RACK1.do1 or RACK2.do1!
    assertSelfTest(!isTagWritableByHmiConfig(g_hmi_cfg, "RACK2.do1") && !isGlobalWritableByHmiWidget("RACK2.do1"),
        "Bare widget tag 'do1' unlocked cross-family write to RACK2.do1 (F-20)!");
    assertSelfTest(!isTagWritableByHmiConfig(g_hmi_cfg, "RACK1.do1") && !isGlobalWritableByHmiWidget("RACK1.do1"),
        "Bare widget tag 'do1' unlocked cross-family write to RACK1.do1 (F-20)!");
    assertSelfTest(isTagWritableByHmiConfig(g_hmi_cfg, "GENERAL.do1") && isGlobalWritableByHmiWidget("GENERAL.do1"),
        "Bare widget tag 'do1' failed to allow GENERAL.do1 fallback");

    // :12001 /api/queue/* enforcement when g_webapp.enabled == false and when auth_mode == "RBAC"
    synchronized (g_webapp_mutex) {
        g_webapp.enabled   = false;
        g_webapp.auth_mode = "OPEN";
    }
    {
        auto qGetDisabled = buildHttpReq("GET", "/api/queue", "192.0.2.55");
        assertSelfTest(handleMainRequest(qGetDisabled, true).status == 403,
            ":12001 GET /api/queue was not blocked when g_webapp.enabled == false (F-20)!");
        auto qPostDisabled = buildHttpReq("POST", "/api/queue/scan", "192.0.2.55", "", "", `{"barcode":"JOB-101"}`);
        assertSelfTest(handleMainRequest(qPostDisabled, true).status == 403,
            ":12001 POST /api/queue/scan was not blocked when g_webapp.enabled == false (F-20)!");
    }

    synchronized (g_webapp_mutex) {
        g_webapp.enabled   = true;
        g_webapp.auth_mode = "RBAC";
    }
    {
        auto qAnonGet = buildHttpReq("GET", "/api/queue", "192.0.2.55");
        assertSelfTest(handleMainRequest(qAnonGet, true).status == 401,
            ":12001 GET /api/queue bypassed RBAC without credentials (F-20)!");
        auto qAnonScan = buildHttpReq("POST", "/api/queue/scan", "192.0.2.55", "", "", `{"barcode":"JOB-101"}`);
        assertSelfTest(handleMainRequest(qAnonScan, true).status == 401,
            ":12001 POST /api/queue/scan bypassed RBAC without credentials (F-20)!");

        auto qRoGet = buildHttpReq("GET", "/api/queue", "192.0.2.55", W3_RO_KEY);
        assertSelfTest(handleMainRequest(qRoGet, true).status == 200,
            ":12001 GET /api/queue rejected valid READONLY token!");
        auto qRoScan = buildHttpReq("POST", "/api/queue/scan", "192.0.2.55", W3_RO_KEY, "", `{"barcode":"JOB-101"}`);
        assertSelfTest(handleMainRequest(qRoScan, true).status == 403,
            ":12001 POST /api/queue/scan allowed READONLY token to mutate job queue (F-20)!");

        auto qOpScan = buildHttpReq("POST", "/api/queue/scan", "192.0.2.55", W3_OP_KEY, "", `{"barcode":"JOB-101"}`);
        assertSelfTest(handleMainRequest(qOpScan, true).status == 200,
            ":12001 POST /api/queue/scan rejected valid OPERATOR token!");
    }

    // ROLE_ADMIN required on /api/hal/sniffer/*, /api/cartridge/export_json, and /api/fleet/snapshot/export
    foreach (admEndpoint; ["/api/hal/sniffer/read", "/api/cartridge/export_json", "/api/fleet/snapshot/export"]) {
        auto engReq = buildHttpReq("GET", admEndpoint, "192.0.2.55", W3_ENG_KEY);
        assertSelfTest(handleMainRequest(engReq, false).status == 403,
            "ENGINEER token must be rejected (403) on ROLE_ADMIN route " ~ admEndpoint ~ " (F-20)!");
        auto admReq = buildHttpReq("GET", admEndpoint, "192.0.2.55", g_local_api_token);
        assertSelfTest(handleMainRequest(admReq, false).status == 200,
            "ADMIN token failed on " ~ admEndpoint);
    }
    {
        auto engSniffTx = buildHttpReq("POST", "/api/hal/sniffer/tx", "192.0.2.55", W3_ENG_KEY, "",
            `{"payload":"DE AD","hex":true,"dest_ip":"192.168.77.11","dest_port":12077}`);
        assertSelfTest(handleMainRequest(engSniffTx, false).status == 403,
            "ENGINEER token must be rejected (403) on POST /api/hal/sniffer/tx (F-20)!");
    }

    // Sniffer UDP TX must reject non-12077 ports and loopback/mesh/WAN destinations
    {
        string snErr;
        assertSelfTest(!startPortSniffer("UDP", "", 115200, "8N1", 502, snErr),
            "startPortSniffer allowed arbitrary UDP port 502 instead of :12077 (F-20)!");
        assertSelfTest(startPortSniffer("UDP_12077", "", 115200, "8N1", 12077, snErr),
            "startPortSniffer(UDP_12077) failed: " ~ snErr);

        string txErr;
        assertSelfTest(!sendPortSnifferTx("HEX", "DE AD BE EF", "192.168.77.11", 502, txErr),
            "sendPortSnifferTx allowed non-12077 UDP target port 502 (F-20)!");
        assertSelfTest(!sendPortSnifferTx("HEX", "DE AD BE EF", "127.0.0.1", 12077, txErr),
            "sendPortSnifferTx allowed loopback 127.0.0.1 injection (F-20)!");
        assertSelfTest(!sendPortSnifferTx("HEX", "DE AD BE EF", "10.77.0.2", 12077, txErr),
            "sendPortSnifferTx allowed WireGuard mesh 10.77.0.2 injection (F-20)!");
        assertSelfTest(!sendPortSnifferTx("HEX", "DE AD BE EF", "192.0.2.99", 12077, txErr),
            "sendPortSnifferTx allowed non-DEDICATED_LOCAL_IO WAN IP 192.0.2.99 injection (F-20)!");
        stopPortSniffer();
    }

    // -------------------------------------------------------------------------
    // 10c. F-26: Wire-level DELL-EGW-3001 Manifest + Safe-Val + Cyclic Frame Interop
    // -------------------------------------------------------------------------
    setMechMiniTestLoopbackIsolation(true);
    clearMechMiniRegistryForTest();
    clearMechLinkRegistryForTest();
    ushort hostPort = startMechMiniService(0, false);
    assertSelfTest(hostPort > 0, "Failed to bind ephemeral localhost UDP port for Wave 3 EGW-3001 selftest");

    int egwFd = socket(AF_INET, SOCK_DGRAM, 0);
    assertSelfTest(egwFd >= 0, "Failed to create Wave 3 mock DELL-EGW-3001 UDP socket");
    {
        int fl = fcntl(egwFd, F_GETFL, 0);
        if (fl >= 0) fcntl(egwFd, F_SETFL, fl | O_NONBLOCK);
        sockaddr_in bAddr;
        memset(&bAddr, 0, bAddr.sizeof);
        bAddr.sin_family      = AF_INET;
        bAddr.sin_port        = htons(0);
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(egwFd, cast(const(sockaddr)*)&bAddr, cast(socklen_t)bAddr.sizeof) == 0,
            "Failed to bind Wave 3 mock DELL-EGW-3001 UDP socket");
    }

    enum ulong EGW_UID = 0x4547_5733_3030_3101UL;
    MlSlotDesc[3] egwSlots;
    memset(egwSlots.ptr, 0, egwSlots.sizeof);
    egwSlots[0] = MlSlotDesc(1, ML_MOD_COMBO_AIO,   8, 16, 0xAD559301U); mlCopyFixedStr(egwSlots[0].module_name[], "EGW-AD5593R");
    egwSlots[1] = MlSlotDesc(2, ML_MOD_CPU_GATEWAY, 4,  2, 0x30010485U); mlCopyFixedStr(egwSlots[1].module_name[], "EGW-RS485");
    egwSlots[2] = MlSlotDesc(3, ML_MOD_CPU_GATEWAY, 4,  2, 0x30010232U); mlCopyFixedStr(egwSlots[2].module_name[], "EGW-RS232");

    MlChanDesc[16] egwChans;
    memset(egwChans.ptr, 0, egwChans.sizeof);
    // Slot 1: 8 AD5593R pins (AI, AI, AO, AO, DI, DI, DO, DO) — exact byte layout of mech_driverd
    static immutable ubyte[8] pinDtypes = [
        ML_DTYPE_FLOAT32_IN, ML_DTYPE_FLOAT32_IN, ML_DTYPE_FLOAT32_OUT, ML_DTYPE_FLOAT32_OUT,
        ML_DTYPE_BOOL_IN,    ML_DTYPE_BOOL_IN,    ML_DTYPE_BOOL_OUT,    ML_DTYPE_BOOL_OUT
    ];
    static immutable ubyte[8] pinFlags = [
        ML_CHFLAG_ANALOG, ML_CHFLAG_ANALOG, ML_CHFLAG_ANALOG, ML_CHFLAG_ANALOG,
        0, 0, ML_CHFLAG_RELAY, ML_CHFLAG_RELAY
    ];
    static immutable string[8] pinSuffix = ["ai", "ai", "ao", "ao", "di", "di", "do", "do"];
    for (ushort p = 0; p < 8; p++) {
        egwChans[p].chan_id   = p;
        egwChans[p].slot_idx  = 1;
        egwChans[p].phys_ch   = cast(ubyte)(p + 1);
        egwChans[p].data_type = pinDtypes[p];
        egwChans[p].flags     = pinFlags[p];
        mlCopyFixedStr(egwChans[p].default_name[], format("s1_%s%u", pinSuffix[p], p + 1));
        mlCopyFixedStr(egwChans[p].unit_str[], p < 4 ? "V" : "");
    }
    // Slot 2 & Slot 3: RS485 + RS232 UINT32_IN telemetry
    static immutable string[4] serNames = ["rx_frames", "tx_frames", "framing_errs", "last_rx_len"];
    static immutable string[4] serUnits = ["frames", "frames", "errs", "B"];
    for (ushort s = 0; s < 4; s++) {
        egwChans[8 + s].chan_id   = cast(ushort)(8 + s);
        egwChans[8 + s].slot_idx  = 2;
        egwChans[8 + s].phys_ch   = cast(ubyte)(s + 1);
        egwChans[8 + s].data_type = ML_DTYPE_UINT32_IN;
        mlCopyFixedStr(egwChans[8 + s].default_name[], "rs485_" ~ serNames[s]);
        mlCopyFixedStr(egwChans[8 + s].unit_str[], serUnits[s]);

        egwChans[12 + s].chan_id   = cast(ushort)(12 + s);
        egwChans[12 + s].slot_idx  = 3;
        egwChans[12 + s].phys_ch   = cast(ubyte)(s + 1);
        egwChans[12 + s].data_type = ML_DTYPE_UINT32_IN;
        mlCopyFixedStr(egwChans[12 + s].default_name[], "rs232_" ~ serNames[s]);
        mlCopyFixedStr(egwChans[12 + s].unit_str[], serUnits[s]);
    }

    MlParamDesc[20] egwParams;
    memset(egwParams.ptr, 0, egwParams.sizeof);
    static immutable float[8] defModes = [0.0f, 0.0f, 1.0f, 1.0f, 2.0f, 2.0f, 3.0f, 3.0f];
    for (ushort p = 0; p < 8; p++) {
        egwParams[p].param_id    = p;
        egwParams[p].slot_idx    = 1;
        egwParams[p].phys_ch     = cast(ubyte)(p + 1);
        egwParams[p].param_type  = ML_PTYPE_ENUM_U8;
        egwParams[p].flags       = ML_PFLAG_HW_RECONFIG;
        egwParams[p].default_val = defModes[p];
        egwParams[p].min_val     = 0.0f;
        egwParams[p].max_val     = 3.0f;
        mlCopyFixedStr(egwParams[p].name[], format("pin%u_mode", p + 1));
        mlCopyFixedStr(egwParams[p].unit_or_enum_csv[], "0=AI,1=AO,2=DI,3=DO");

        ushort rIdx = cast(ushort)(8 + p);
        egwParams[rIdx].param_id    = rIdx;
        egwParams[rIdx].slot_idx    = 1;
        egwParams[rIdx].phys_ch     = cast(ubyte)(p + 1);
        egwParams[rIdx].param_type  = ML_PTYPE_ENUM_U8;
        egwParams[rIdx].flags       = ML_PFLAG_HW_RECONFIG;
        egwParams[rIdx].default_val = 0.0f;
        egwParams[rIdx].min_val     = 0.0f;
        egwParams[rIdx].max_val     = 1.0f;
        mlCopyFixedStr(egwParams[rIdx].name[], format("pin%u_adc_range", p + 1));
        mlCopyFixedStr(egwParams[rIdx].unit_or_enum_csv[], "0=0-5.0V,1=0-2.5V");
    }
    egwParams[16].param_id = 16; egwParams[16].slot_idx = 2; egwParams[16].param_type = ML_PTYPE_INT32;   egwParams[16].flags = ML_PFLAG_HW_RECONFIG;
    egwParams[16].default_val = 115200.0f; egwParams[16].min_val = 9600.0f; egwParams[16].max_val = 115200.0f;
    mlCopyFixedStr(egwParams[16].name[], "rs485_baud");   mlCopyFixedStr(egwParams[16].unit_or_enum_csv[], "bps");

    egwParams[17].param_id = 17; egwParams[17].slot_idx = 2; egwParams[17].param_type = ML_PTYPE_ENUM_U8; egwParams[17].flags = ML_PFLAG_HW_RECONFIG;
    egwParams[17].default_val = 0.0f; egwParams[17].min_val = 0.0f; egwParams[17].max_val = 2.0f;
    mlCopyFixedStr(egwParams[17].name[], "rs485_parity"); mlCopyFixedStr(egwParams[17].unit_or_enum_csv[], "0=8N1,1=8E1,2=8O1");

    egwParams[18].param_id = 18; egwParams[18].slot_idx = 3; egwParams[18].param_type = ML_PTYPE_INT32;   egwParams[18].flags = ML_PFLAG_HW_RECONFIG;
    egwParams[18].default_val = 115200.0f; egwParams[18].min_val = 9600.0f; egwParams[18].max_val = 115200.0f;
    mlCopyFixedStr(egwParams[18].name[], "rs232_baud");   mlCopyFixedStr(egwParams[18].unit_or_enum_csv[], "bps");

    egwParams[19].param_id = 19; egwParams[19].slot_idx = 3; egwParams[19].param_type = ML_PTYPE_ENUM_U8; egwParams[19].flags = ML_PFLAG_HW_RECONFIG;
    egwParams[19].default_val = 0.0f; egwParams[19].min_val = 0.0f; egwParams[19].max_val = 2.0f;
    mlCopyFixedStr(egwParams[19].name[], "rs232_parity"); mlCopyFixedStr(egwParams[19].unit_or_enum_csv[], "0=8N1,1=8E1,2=8O1");

    MlRpcDesc[5] egwRpcs;
    memset(egwRpcs.ptr, 0, egwRpcs.sizeof);
    egwRpcs[0].rpc_id = 1; egwRpcs[0].arg_count = 0;
    mlCopyFixedStr(egwRpcs[0].name[], "ad5593r_reinit"); mlCopyFixedStr(egwRpcs[0].summary[], "Reinitialize AD5593R I2C bus and pin modes");

    egwRpcs[1].rpc_id = 2; egwRpcs[1].arg_count = 1; egwRpcs[1].arg_types[0] = ML_ARG_INT32;
    mlCopyFixedStr(egwRpcs[1].name[], "rs485_transact"); mlCopyFixedStr(egwRpcs[1].summary[], "Poll/transact RS-485 port (timeout_ms)");

    egwRpcs[2].rpc_id = 3; egwRpcs[2].arg_count = 1; egwRpcs[2].arg_types[0] = ML_ARG_INT32;
    mlCopyFixedStr(egwRpcs[2].name[], "rs232_transact"); mlCopyFixedStr(egwRpcs[2].summary[], "Poll/transact RS-232 port (timeout_ms)");

    egwRpcs[3].rpc_id = 4; egwRpcs[3].arg_count = 2; egwRpcs[3].arg_types[0] = ML_ARG_INT32; egwRpcs[3].arg_types[1] = ML_ARG_INT32;
    mlCopyFixedStr(egwRpcs[3].name[], "pulse_do");       mlCopyFixedStr(egwRpcs[3].summary[], "Timed DO pulse (chan, ms)");

    egwRpcs[4].rpc_id = 5; egwRpcs[4].arg_count = 3; egwRpcs[4].arg_types[0] = ML_ARG_INT32; egwRpcs[4].arg_types[1] = ML_ARG_INT32; egwRpcs[4].arg_types[2] = ML_ARG_INT32;
    mlCopyFixedStr(egwRpcs[4].name[], "capture_burst");  mlCopyFixedStr(egwRpcs[4].summary[], "Capture ADC/DI waveform (chan_id, us, count)");

    uint egwHash = 2166136261U;
    egwHash = mlFnv1a32Update(egwHash, egwSlots.ptr,  egwSlots.sizeof);
    egwHash = mlFnv1a32Update(egwHash, egwChans.ptr,  egwChans.sizeof);
    egwHash = mlFnv1a32Update(egwHash, egwParams.ptr, egwParams.sizeof);
    egwHash = mlFnv1a32Update(egwHash, egwRpcs.ptr,   egwRpcs.sizeof);
    // Exact byte-for-byte manifest hash parity with mech_driverd --selftest (0x3AE8410E)!
    assertSelfTest(egwHash == 0x3AE8410EU,
        format("DELL-EGW-3001 manifest FNV-1a hash mismatch vs mech_driverd: got 0x%08X", egwHash));

    shared bool egwRun = true;
    shared float egwLastAo3 = 0.0f;
    shared uint  egwLastDo7 = 0U;
    shared float egwSafeAo3 = 0.0f;

    size_t buildEgwHello(ushort seq, ubyte[] outFrame) {
        MlHelloPayload hp;
        mlCopyFixedStr(hp.node_model[], "DELL-EGW-3001");
        mlCopyFixedStr(hp.fw_version[], "2.1.0");
        hp.manifest_hash32  = egwHash;
        hp.current_ipv4_be  = inet_addr("192.168.77.21");
        hp.slot_count       = cast(ushort)egwSlots.length;
        hp.channel_count    = cast(ushort)egwChans.length;
        hp.param_count      = cast(ushort)egwParams.length;
        hp.rpc_count        = cast(ushort)egwRpcs.length;
        hp.node_flags       = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_CONFIGURED);
        hp.rack_slot        = 2;
        hp.lease_timeout_ms = 250;
        return mlBuildFrame(outFrame, ML_OP_HELLO, seq, EGW_UID, &hp, cast(ushort)hp.sizeof);
    }

    auto egwThr = new Thread({
        ubyte[MECHLINK_MAX_UDP_BYTES + 64] rxBuf;
        ubyte[MECHLINK_MAX_UDP_BYTES] txBuf;
        ubyte[MECHLINK_MAX_UDP_BYTES] plBuf;
        while (atomicLoad(egwRun)) {
            pollfd pfd;
            pfd.fd     = egwFd;
            pfd.events = POLLIN;
            poll(&pfd, 1, 2);
            if (!atomicLoad(egwRun)) break;
            for (int k = 0; k < 16; k++) {
                sockaddr_in src;
                socklen_t srcLen = cast(socklen_t)src.sizeof;
                auto n = recvfrom(egwFd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&src, &srcLen);
                if (n <= 0) break;
                MlHeader hdr;
                const(ubyte)[] pl;
                if (!mlValidateFrame(rxBuf[0 .. cast(size_t)n], hdr, pl)) continue;
                if (hdr.uid64 != 0 && hdr.uid64 != EGW_UID) continue;

                if (hdr.opcode == ML_OP_WHOAMI_REQ) {
                    size_t tn = buildEgwHello(hdr.flags, txBuf[]);
                    if (tn > 0) sendto(egwFd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_ASSIGN_IP && pl.length >= MlAssignIp.sizeof) {
                    MlAssignIp aip;
                    memcpy(&aip, pl.ptr, aip.sizeof);
                    MlAssignIpAck ack;
                    ack.active_ipv4_be   = aip.assigned_ipv4_be;
                    ack.manifest_hash32  = egwHash;
                    ack.rack_slot        = aip.rack_slot;
                    ack.status_code      = ML_STATUS_OK;
                    ack.lease_timeout_ms = aip.lease_timeout_ms >= 50 ? aip.lease_timeout_ms : 250;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_ASSIGN_IP_ACK, hdr.flags, EGW_UID, &ack, cast(ushort)ack.sizeof);
                    if (tn > 0) sendto(egwFd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_MANIFEST_REQ && pl.length >= MlManifestReq.sizeof) {
                    MlManifestReq req;
                    memcpy(&req, pl.ptr, req.sizeof);
                    const(ubyte)* basePtr = null;
                    size_t elemSz = 0;
                    ushort totCnt = 0;
                    if (req.section == ML_SEC_SLOTS)    { basePtr = cast(const(ubyte)*)egwSlots.ptr;  elemSz = MlSlotDesc.sizeof;  totCnt = cast(ushort)egwSlots.length; }
                    if (req.section == ML_SEC_CHANNELS) { basePtr = cast(const(ubyte)*)egwChans.ptr;  elemSz = MlChanDesc.sizeof;  totCnt = cast(ushort)egwChans.length; }
                    if (req.section == ML_SEC_PARAMS)   { basePtr = cast(const(ubyte)*)egwParams.ptr; elemSz = MlParamDesc.sizeof; totCnt = cast(ushort)egwParams.length; }
                    if (req.section == ML_SEC_RPCS)     { basePtr = cast(const(ubyte)*)egwRpcs.ptr;   elemSz = MlRpcDesc.sizeof;   totCnt = cast(ushort)egwRpcs.length; }

                    size_t maxByMtu = elemSz > 0 ? (MECHLINK_MAX_PAYLOAD_BYTES - MlManifestRespHdr.sizeof) / elemSz : 0;
                    size_t maxIt = (req.max_items > 0 && req.max_items < maxByMtu) ? req.max_items : maxByMtu;
                    ubyte cnt = 0;
                    if (req.start_idx < totCnt && elemSz > 0) {
                        size_t rem = totCnt - req.start_idx;
                        cnt = cast(ubyte)(rem < maxIt ? rem : maxIt);
                    }
                    MlManifestRespHdr rh;
                    rh.manifest_hash32 = egwHash;
                    rh.section         = req.section;
                    rh.item_count      = cnt;
                    rh.start_idx       = req.start_idx;
                    rh.total_count     = totCnt;
                    memcpy(plBuf.ptr, &rh, rh.sizeof);
                    size_t copyBytes = cast(size_t)cnt * elemSz;
                    if (copyBytes > 0 && basePtr !is null) {
                        memcpy(plBuf.ptr + rh.sizeof, basePtr + cast(size_t)req.start_idx * elemSz, copyBytes);
                    }
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_MANIFEST_RESP, hdr.flags, EGW_UID, plBuf.ptr, cast(ushort)(rh.sizeof + copyBytes));
                    if (tn > 0) sendto(egwFd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CONFIGURE && pl.length >= MlConfigureHdr.sizeof) {
                    MlConfigureHdr chdr;
                    memcpy(&chdr, pl.ptr, chdr.sizeof);
                    size_t off = MlConfigureHdr.sizeof;
                    for (ushort idx = 0; idx < chdr.item_count && off + MlParamWriteItem.sizeof <= pl.length; idx++) {
                        MlParamWriteItem wi;
                        memcpy(&wi, pl.ptr + off, wi.sizeof);
                        off += wi.sizeof;
                        if (wi.param_id == cast(ushort)(ML_SAFE_VAL_PARAM_BASE | 2U)) {
                            atomicStore(egwSafeAo3, mlUnpackF32(wi.raw_u32));
                        }
                    }
                    MlConfigureAck cack;
                    cack.config_gen32    = chdr.config_gen32;
                    cack.manifest_hash32 = egwHash;
                    cack.status_code     = ML_STATUS_OK;
                    cack.applied_count   = chdr.item_count;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CONFIGURE_ACK, hdr.flags, EGW_UID, &cack, cast(ushort)cack.sizeof);
                    if (tn > 0) sendto(egwFd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CYCLE_OUT && pl.length >= MlCycleOutHdr.sizeof) {
                    MlCycleOutHdr co;
                    memcpy(&co, pl.ptr, co.sizeof);
                    size_t wOff = MlCycleOutHdr.sizeof;
                    for (ushort wi = 0; wi < co.out_count && wOff + MlChanWrite.sizeof <= pl.length; wi++) {
                        MlChanWrite cw;
                        memcpy(&cw, pl.ptr + wOff, cw.sizeof);
                        wOff += cw.sizeof;
                        if (cw.chan_id == 2) atomicStore(egwLastAo3, mlUnpackF32(cw.raw_u32));
                        if (cw.chan_id == 6) atomicStore(egwLastDo7, cw.raw_u32 != 0 ? 1U : 0U);
                    }

                    enum ushort CH_CNT = 16;
                    size_t valOff   = mlCycleInValuesOffset(CH_CNT);
                    size_t totBytes = mlCycleInPayloadBytes(CH_CNT);
                    memset(plBuf.ptr, 0, totBytes);

                    MlCycleInHdr ci;
                    ci.seq32           = co.seq32;
                    ci.manifest_hash32 = egwHash;
                    ci.scan_us         = 190;
                    ci.uptime_sec      = 3600;
                    ci.node_flags      = cast(ushort)(ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_LEASED | ML_NODE_FLAG_CONFIGURED);
                    ci.channel_count   = CH_CNT;
                    memcpy(plBuf.ptr, &ci, ci.sizeof);

                    uint[CH_CNT] rawVals;
                    rawVals[0]  = mlPackF32(2.50f);
                    rawVals[1]  = mlPackF32(1.25f);
                    rawVals[2]  = mlPackF32(atomicLoad(egwLastAo3));
                    rawVals[4]  = 1U;
                    rawVals[6]  = atomicLoad(egwLastDo7);
                    rawVals[8]  = 42U; // rs485_rx_frames
                    rawVals[12] = 7U;  // rs232_rx_frames
                    memcpy(plBuf.ptr + valOff, rawVals.ptr, rawVals.sizeof);
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CYCLE_IN, hdr.flags, EGW_UID, plBuf.ptr, cast(ushort)totBytes);
                    if (tn > 0) sendto(egwFd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                }
            }
        }
    });
    egwThr.isDaemon = true;
    egwThr.start();
    scope(exit) {
        atomicStore(egwRun, false);
        joinThreadQuietly(egwThr);
        if (egwFd >= 0) close(egwFd);
    }

    sockaddr_in hostAddr;
    memset(&hostAddr, 0, hostAddr.sizeof);
    hostAddr.sin_family      = AF_INET;
    hostAddr.sin_port        = htons(hostPort);
    hostAddr.sin_addr.s_addr = inet_addr("127.0.0.1");

    ubyte[256] egwHello;
    size_t egwHelloLen = buildEgwHello(1, egwHello[]);
    assertSelfTest(sendto(egwFd, egwHello.ptr, egwHelloLen, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)egwHelloLen,
        "sendto(egwHello) failed in Wave 3 selftest");

    bool egwReady = false;
    for (int w = 0; w < 80; w++) {
        drainSharedUdpSocketOnce(10);
        auto stj = buildMechLinkStateJson();
        if (stj["discovered"].array.length == 1 && stj["discovered"].array[0]["manifest_ready"].type == JSONType.true_) {
            assertSelfTest(stj["discovered"][0]["node_model"].str == "DELL-EGW-3001",
                "Expected node_model == DELL-EGW-3001");
            egwReady = true;
            break;
        }
        Thread.sleep(dur!"msecs"(5));
    }
    assertSelfTest(egwReady, "DELL-EGW-3001 chunked manifest (3 slots, 16 chans, 20 params, 5 rpcs) did not reach manifest_ready (F-26)");

    string egwErr;
    assertSelfTest(adoptMechLinkNode(w3Db, "4547573330303101", "egw_node", egwErr, 2),
        "adoptMechLinkNode(DELL-EGW-3001) failed: " ~ egwErr);
    flushPendingMechLinkDbSync();

    // Push safe_val = 1.25V onto chan 2 (s1_ao3) via 0x8002 ML_OP_CONFIGURE item
    assertSelfTest(configureMechLinkChannel(w3Db, "4547573330303101", 2, "", false, false, 0.0, true, 1.25, 250, egwErr),
        "configureMechLinkChannel(s1_ao3 safe_val=1.25V) failed: " ~ egwErr);
    for (int d = 0; d < 10 && fabs(atomicLoad(egwSafeAo3) - 1.25f) >= 1e-3; d++) {
        drainSharedUdpSocketOnce(2);
        Thread.sleep(dur!"msecs"(2));
    }
    assertSelfTest(fabs(atomicLoad(egwSafeAo3) - 1.25f) < 1e-3,
        "DELL-EGW-3001 responder did not receive 0x8002 safe_val = 1.25V via ML_OP_CONFIGURE");

    // Drive cyclic I/O: write EGW_NODE.s1_ao3 = 3.75V and EGW_NODE.s1_do7 = true, verify ML_OP_CYCLE_IN telemetry
    mech_gvl_set_float("EGW_NODE.s1_ao3", 3.75);
    mech_gvl_set_bool("EGW_NODE.s1_do7", 1);
    for (int cyc = 0; cyc < 6; cyc++) {
        mechLinkCyclicScan();
        for (int d = 0; d < 10; d++) {
            drainSharedUdpSocketOnce(2);
        }
        if (fabs(mech_gvl_get_float("EGW_NODE.s1_ai1") - 2.50) < 1e-3 &&
            mech_gvl_get_int("EGW_NODE.rs485_rx_frames") == 42) {
            break;
        }
        Thread.sleep(dur!"msecs"(7));
    }
    assertSelfTest(fabs(mech_gvl_get_float("EGW_NODE.s1_ai1") - 2.50) < 1e-3 &&
        mech_gvl_get_bool("EGW_NODE.s1_di5") == 1 &&
        mech_gvl_get_int("EGW_NODE.rs485_rx_frames") == 42 &&
        mech_gvl_get_int("EGW_NODE.rs232_rx_frames") == 7,
        "DELL-EGW-3001 ML_OP_CYCLE_IN failed to populate EGW_NODE GVL slots (F-26)");
    assertSelfTest(fabs(atomicLoad(egwLastAo3) - 3.75f) < 1e-3 && atomicLoad(egwLastDo7) == 1U,
        "DELL-EGW-3001 ML_OP_CYCLE_OUT failed to deliver s1_ao3=3.75V / s1_do7=1 (F-26)");
}

private void testPreReleaseXssAndDynamicWanGuard(string workDir) {
    import std.string : indexOf;
    import core.sys.posix.unistd : geteuid, symlink;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex, renderCanvasWebHmiHtml;
    import hal.hal_serial_modbus : isReservedOrWanOverlappingCidr;
    import net.http_core : HttpRequest;
    import net.auth_rbac : formatStudioSessionCookie;
    import runtime.so_compiler : g_mech_build_dir;

    // 11a. :12001 Web HMI DOM XSS & Inline Script Breakout Sanitization (R1-SEC-01)
    ensureWebappMutex();
    string prevTitle;
    JSONValue prevHmiCfg;
    synchronized (g_webapp_mutex) {
        prevTitle = g_webapp.title;
        g_webapp.title = `XSS <svg onload=alert(1)> "Title"`;
    }
    synchronized (g_hmi_mutex) {
        prevHmiCfg = g_hmi_cfg;
        JSONValue injected = parseJSON(`{
            "id": 1,
            "title": "HMI </script><svg onload=alert(1)>",
            "base_w": 1024,
            "base_h": 600,
            "tabs": ["0: <svg onload=alert(1)>"],
            "widgets": [
                {
                    "id": "w_xss",
                    "type": "gui_status_readout",
                    "tab_index": 0,
                    "label": "<svg onload=alert(1)>",
                    "unit": "\"><img src=x onerror=alert(1)>",
                    "on_label": "<script>alert(1)</script>",
                    "off_label": "<svg onload=alert(2)>",
                    "color": "#ff0000;background:url(javascript:alert(1))",
                    "watch_global": "fault_msg",
                    "x": 10, "y": 10, "w": 200, "h": 90
                }
            ]
        }`);
        g_hmi_cfg = injected;
    }
    scope(exit) {
        synchronized (g_webapp_mutex) { g_webapp.title = prevTitle; }
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
    }

    string rendered = renderCanvasWebHmiHtml();
    assertSelfTest(rendered.indexOf("<title>XSS &lt;svg onload=alert(1)&gt; &quot;Title&quot;</title>") >= 0,
        "renderCanvasWebHmiHtml failed to HTML-escape g_webapp.title (R1-SEC-01)");
    assertSelfTest(rendered.indexOf("</script><svg onload=alert(1)>") < 0,
        "renderCanvasWebHmiHtml leaked raw </script><svg onload=alert(1)> breakout in inline HMI_CFG JSON (R1-SEC-01)");
    assertSelfTest(rendered.indexOf(`<\/script><svg onload=alert(1)>`) >= 0,
        "renderCanvasWebHmiHtml did not escape </script> to <\\/script> in inline HMI_CFG JSON (R1-SEC-01)");
    assertSelfTest(rendered.indexOf(`/^#[0-9a-fA-F]{3,8}$/`) >= 0,
        "renderCanvasWebHmiHtml missing strict hex color allowlist in resolveColor (R1-SEC-01)");
    assertSelfTest(rendered.indexOf("+ lbl +") < 0 &&
        rendered.indexOf("+ disp +") < 0 &&
        rendered.indexOf("+ sTxt +") < 0 &&
        rendered.indexOf("+ w.unit") < 0,
        "renderCanvasWebHmiHtml still contains unescaped widget label/disp/sTxt/unit DOM interpolations (R1-SEC-01)");

    // 11b. Dynamic WAN Anti-Lockout CIDR Overlap Guard (R1-SEC-07)
    string[] mockWanCidrs = [
        "10.0.0.42/24",
        "192.168.0.15/24",
        "172.16.10.5/16",
        "198.51.100.10/24"
    ];
    assertSelfTest(isReservedOrWanOverlappingCidr("10.0.0.1/24", mockWanCidrs),
        "Failed to block candidate overlapping 10.0.0.0/24 WAN subnet (R1-SEC-07)");
    assertSelfTest(isReservedOrWanOverlappingCidr("192.168.0.200/25", mockWanCidrs),
        "Failed to block candidate overlapping 192.168.0.0/24 WAN subnet (R1-SEC-07)");
    assertSelfTest(isReservedOrWanOverlappingCidr("172.16.99.1/24", mockWanCidrs),
        "Failed to block candidate subnet inside 172.16.0.0/16 WAN supernet (R1-SEC-07)");
    assertSelfTest(isReservedOrWanOverlappingCidr("198.51.100.250/24", mockWanCidrs),
        "Failed to block candidate overlapping 198.51.100.0/24 WAN subnet (R1-SEC-07)");
    assertSelfTest(isReservedOrWanOverlappingCidr("10.77.0.5/24", mockWanCidrs),
        "Failed to block reserved mech0 mesh subnet 10.77.0.0/24 (R1-SEC-07)");
    assertSelfTest(isReservedOrWanOverlappingCidr("127.0.0.1/8", mockWanCidrs),
        "Failed to block loopback subnet 127.0.0.0/8 (R1-SEC-07)");
    assertSelfTest(!isReservedOrWanOverlappingCidr("192.168.77.1/24", mockWanCidrs) &&
        !isReservedOrWanOverlappingCidr("192.168.78.1/24", mockWanCidrs) &&
        !isReservedOrWanOverlappingCidr("192.168.50.1/24", mockWanCidrs),
        "False positive blocking dedicated isolated fieldbus subnet 192.168.77/78/50.0/24 (R1-SEC-07)");

    // 11c. Secure 0700 + UID-verified build scratch directory & symlink rejection (R1-SEC-04)
    string savedBuildDir = g_mech_build_dir;
    scope(exit) { g_mech_build_dir = savedBuildDir; }

    string secBuildTarget = buildPath(workDir, "sec_build_0700");
    g_mech_build_dir = secBuildTarget;
    string verifiedDir = ensureSecureMechBuildDir();
    assertSelfTest(verifiedDir == secBuildTarget, "ensureSecureMechBuildDir did not return configured owned dir");
    stat_t stBuild;
    assertSelfTest(stat(verifiedDir.toStringz(), &stBuild) == 0 &&
        stBuild.st_uid == geteuid() &&
        (stBuild.st_mode & octal!777) == octal!700,
        "ensureSecureMechBuildDir failed to enforce 0700 permissions and geteuid() ownership (R1-SEC-04)");

    string symLinkPath = buildPath(workDir, "sec_build_symlink");
    assertSelfTest(symlink(secBuildTarget.toStringz(), symLinkPath.toStringz()) == 0,
        "Failed to create test symlink in selftest workDir");
    g_mech_build_dir = symLinkPath;
    bool rejectedSymlink = false;
    try {
        string resSym = ensureSecureMechBuildDir();
        // Either throws or falls back to a non-symlink per-UID directory
        rejectedSymlink = (resSym != symLinkPath);
    } catch (Exception) {
        rejectedSymlink = true;
    }
    assertSelfTest(rejectedSymlink, "ensureSecureMechBuildDir accepted a symlinked build directory (R1-SEC-04)!");

    // 11d. Session Cookie Secure Attribute Behind TLS Proxy (R1-SEC-08)
    HttpRequest plainReq;
    string plainCookie = formatStudioSessionCookie(plainReq, "tok_abc123", false);
    assertSelfTest(plainCookie.indexOf("HttpOnly") >= 0 && plainCookie.indexOf("SameSite=Strict") >= 0 &&
        plainCookie.indexOf("; Secure") < 0,
        "Plain HTTP session cookie unexpectedly included '; Secure' or missed HttpOnly/SameSite=Strict");

    HttpRequest tlsReq;
    tlsReq.headers["x-forwarded-proto"] = "https";
    string tlsCookie = formatStudioSessionCookie(tlsReq, "tok_abc123", false);
    assertSelfTest(tlsCookie.indexOf("; Secure") >= 0,
        "HTTPS-proxied request session cookie missing '; Secure' attribute (R1-SEC-08)");
}

private void testMechLinkOnRackAxisPositioner(string workDir) {
    import std.file : readText;
    import std.string : indexOf;
    import hal.hal_mechlink;
    import hal.hal_mech_mini : setMechMiniTestLoopbackIsolation, clearMechMiniRegistryForTest,
        startMechMiniService, stopMechMiniService, drainSharedUdpSocketOnce;
    import process_mapper : evaluateGlobalConditionExpr;
    import runtime.sdk_codegen : generateMechSdkFiles, g_sdk_schema_sig;
    import runtime.so_compiler : g_sdk_schema_gen;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;
    import net.routes_fleet : exportFleetSnapshotJson, deployFleetSnapshotJson;

    string dbPath = buildPath(workDir, "cartridge_axis_pos.sqlite");
    sqlite3* axDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &axDb) == SQLITE_OK && axDb !is null,
        "sqlite3_open failed on cartridge_axis_pos.sqlite");
    initSchemaOnDb(axDb);

    string shmPath = buildPath(workDir, "shm_gvl_axis_selftest");
    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Failed to open shm_gvl_axis_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "ftruncate failed on shm_gvl_axis_selftest");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on shm_gvl_axis_selftest");

    auto prevShm         = g_mech_shm;
    auto prevDb          = g_db;
    string prevCartPath  = g_active_cartridge_path;
    bool prevCyclic      = g_cyclic_enabled;
    bool prevSafe        = g_safe_mode;
    bool prevSop         = g_safe_outputs_on_pause;
    bool prevHttpInit    = g_http_state_initialized;
    auto prevUsers       = g_users.dup;
    auto prevSessions    = g_sessions.dup;
    auto prevKeys        = g_api_keys.dup;
    string prevLocalTok  = g_local_api_token;
    string prevMgrTok    = g_manager_token;
    string prevUuid      = g_node_uuid;
    auto prevDevices     = g_devices.dup;
    auto prevFams        = g_families.dup;
    auto prevWatchers    = g_watchers.dup;
    uint prevSdkGen      = g_sdk_schema_gen;
    string prevSdkSig    = g_sdk_schema_sig;

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    g_db                    = axDb;
    g_active_cartridge_path = dbPath;
    g_cyclic_enabled        = true;
    g_safe_mode             = false;
    g_safe_outputs_on_pause = true;
    g_http_state_initialized = true;

    scope(exit) {
        stopMechMiniService();
        setMechMiniTestLoopbackIsolation(false);
        clearMechMiniRegistryForTest();
        clearMechLinkRegistryForTest();
        quiesceAllTaskThreads();
        resetShmGlobals();
        g_users                  = prevUsers;
        g_sessions               = prevSessions;
        g_api_keys               = prevKeys;
        g_local_api_token        = prevLocalTok;
        g_manager_token          = prevMgrTok;
        g_node_uuid              = prevUuid;
        g_http_state_initialized = prevHttpInit;
        g_devices                = prevDevices;
        g_families               = prevFams;
        g_watchers               = prevWatchers;
        g_sdk_schema_gen         = prevSdkGen;
        g_sdk_schema_sig         = prevSdkSig;
        g_mech_shm               = prevShm;
        g_db                     = prevDb;
        g_active_cartridge_path  = prevCartPath;
        g_cyclic_enabled         = prevCyclic;
        g_safe_mode              = prevSafe;
        g_safe_outputs_on_pause  = prevSop;
        if (axDb !is null) sqlite3_close(axDb);
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    synchronized (g_db_mutex) {
        ensureLocalApiToken(axDb);
        ensureNodeFleetIdentity(axDb);
        execSql(axDb, "INSERT OR REPLACE INTO nic_roles (ifname, role, ipv4_cidr, updated_at) VALUES ('enp8s0_sim', 'DEDICATED_LOCAL_IO', '192.168.77.1/24', '12:00:00');");
    }
    hydrateFromActiveDb(true);

    enum string AX_RO_KEY  = "ax_readonly_apikey_0123456789abcdef0123456";
    enum string AX_OP_KEY  = "ax_operator_apikey_0123456789abcdef0123456";
    enum string AX_ENG_KEY = "ax_engineer_apikey_0123456789abcdef0123456";
    {
        ApiKeyRecord kRo;  kRo.id = 21;  kRo.name = "ax_ro";  kRo.key_token = AX_RO_KEY;  kRo.role = "READONLY";
        ApiKeyRecord kOp;  kOp.id = 22;  kOp.name = "ax_op";  kOp.key_token = AX_OP_KEY;  kOp.role = "OPERATOR";
        ApiKeyRecord kEng; kEng.id = 23; kEng.name = "ax_eng"; kEng.key_token = AX_ENG_KEY; kEng.role = "ENGINEER";
        g_api_keys ~= [kRo, kOp, kEng];
    }

    setMechMiniTestLoopbackIsolation(true);
    clearMechMiniRegistryForTest();
    clearMechLinkRegistryForTest();
    ushort hostPort = startMechMiniService(0, false);
    assertSelfTest(hostPort > 0, "Failed to bind ephemeral localhost UDP port for Axis Positioner selftest");

    int p1Fd = socket(AF_INET, SOCK_DGRAM, 0);
    assertSelfTest(p1Fd >= 0, "Failed to create mock P1AM-200 Axis Positioner UDP socket");
    {
        int fl = fcntl(p1Fd, F_GETFL, 0);
        if (fl >= 0) fcntl(p1Fd, F_SETFL, fl | O_NONBLOCK);
        sockaddr_in bAddr;
        memset(&bAddr, 0, bAddr.sizeof);
        bAddr.sin_family      = AF_INET;
        bAddr.sin_port        = htons(0);
        bAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(p1Fd, cast(const(sockaddr)*)&bAddr, cast(socklen_t)bAddr.sizeof) == 0,
            "Failed to bind mock P1AM-200 Axis Positioner UDP socket");
    }

    // Build 7 physical slices (including 2x P1-02HSC + 1x P1-04PWM) + virtual 8th slot "P1-AXIS-4CH" (ML_MOD_MOTION = 13)
    // Total params = 44 physical + 148 axis (4 * 37) = 192 params (<= MECHLINK_MAX_PARAMS = 256)
    // Total channels = 36 physical + 40 axis (4 * 10) = 76 channels (<= MECHLINK_MAX_CHANNELS = 256)
    // Output safe_val items = 8 PWM + 16 DO + 8 Axis OUT = 32 -> 192 + 32 = 224 configure items (> 146 per UDP packet!)
    enum ulong AXIS_P1_UID       = 0x5031_4158_4953_3031UL; // "P1AXIS01" (2x HSC + 1x PWM -> P1-AXIS-4CH)
    enum string AXIS_UID_HEX     = "5031415849533031";
    enum ulong NO_PWM_P1_UID     = 0x5031_4E4F_5057_4D30UL; // "P1NOPWM0" (1x HSC + DO only, 0x PWM -> 0 MOTION slots!)
    enum string NO_PWM_UID_HEX   = "50314E4F50574D30";
    enum ubyte  AXIS_COUNT       = 4;
    enum ushort PHYS_PARAM_CNT   = 44;
    enum ushort AXIS_PARAM_PER   = 37;
    enum ushort TOTAL_PARAMS     = PHYS_PARAM_CNT + AXIS_COUNT * AXIS_PARAM_PER; // 192
    enum ushort PHYS_CHANS       = 36;
    enum ushort TOTAL_CHANS      = PHYS_CHANS + AXIS_COUNT * 10; // 76 channels total
    static assert(TOTAL_PARAMS <= MECHLINK_MAX_PARAMS, "4-axis manifest exceeds MECHLINK_MAX_PARAMS");
    static assert(TOTAL_CHANS  <= MECHLINK_MAX_CHANNELS, "4-axis manifest exceeds MECHLINK_MAX_CHANNELS");

    // Secondary rack missing P1-04PWM: strict discovery gate must advertise 0 MOTION slots
    MlSlotDesc[2] noPwmSlots;
    memset(noPwmSlots.ptr, 0, noPwmSlots.sizeof);
    noPwmSlots[0] = MlSlotDesc(1, ML_MOD_HSC, 2, 4, 0x34A5A481U); mlCopyFixedStr(noPwmSlots[0].module_name[], "P1-02HSC");
    noPwmSlots[1] = MlSlotDesc(2, ML_MOD_DO,  8, 0, 0x08544432U); mlCopyFixedStr(noPwmSlots[1].module_name[], "P1-08TD2");
    MlChanDesc[10] noPwmChans;
    memset(noPwmChans.ptr, 0, noPwmChans.sizeof);
    noPwmChans[0] = MlChanDesc(0, 1, 1, ML_DTYPE_INT32_IN, ML_CHFLAG_HSC); mlCopyFixedStr(noPwmChans[0].default_name[], "s1_hsc1_pos");
    noPwmChans[1] = MlChanDesc(1, 1, 2, ML_DTYPE_INT32_IN, ML_CHFLAG_HSC); mlCopyFixedStr(noPwmChans[1].default_name[], "s1_hsc2_pos");
    for (ubyte b = 1; b <= 8; b++) {
        noPwmChans[1 + b] = MlChanDesc(cast(ushort)(1 + b), 2, b, ML_DTYPE_BOOL_OUT, 0);
        mlCopyFixedStr(noPwmChans[1 + b].default_name[], format("s2_do%u", b));
    }
    MlParamDesc[4] noPwmParams;
    memset(noPwmParams.ptr, 0, noPwmParams.sizeof);
    for (ushort p = 0; p < 4; p++) {
        noPwmParams[p].param_id   = p;
        noPwmParams[p].slot_idx   = 1;
        noPwmParams[p].phys_ch    = 1;
        noPwmParams[p].param_type = ML_PTYPE_ENUM_U8;
        mlCopyFixedStr(noPwmParams[p].name[], format("s1_hsc_cfg_%u", p));
    }
    uint noPwmHash = 2166136261U;
    noPwmHash = mlFnv1a32Update(noPwmHash, noPwmSlots.ptr,  noPwmSlots.sizeof);
    noPwmHash = mlFnv1a32Update(noPwmHash, noPwmChans.ptr,  noPwmChans.sizeof);
    noPwmHash = mlFnv1a32Update(noPwmHash, noPwmParams.ptr, noPwmParams.sizeof);

    MlSlotDesc[8] p1Slots;
    memset(p1Slots.ptr, 0, p1Slots.sizeof);
    p1Slots[0] = MlSlotDesc(1, ML_MOD_HSC,     2,   4, 0x34A5A481U); mlCopyFixedStr(p1Slots[0].module_name[], "P1-02HSC");
    p1Slots[1] = MlSlotDesc(2, ML_MOD_HSC,     2,   4, 0x34A5A481U); mlCopyFixedStr(p1Slots[1].module_name[], "P1-02HSC");
    p1Slots[2] = MlSlotDesc(3, ML_MOD_PWM,     8,   4, 0x1403F481U); mlCopyFixedStr(p1Slots[2].module_name[], "P1-04PWM");
    p1Slots[3] = MlSlotDesc(4, ML_MOD_DI,      8,   0, 0x0853494DU); mlCopyFixedStr(p1Slots[3].module_name[], "P1-08SIM");
    p1Slots[4] = MlSlotDesc(5, ML_MOD_DO,      8,   0, 0x08544432U); mlCopyFixedStr(p1Slots[4].module_name[], "P1-08TD2");
    p1Slots[5] = MlSlotDesc(6, ML_MOD_DO,      8,   0, 0x08544432U); mlCopyFixedStr(p1Slots[5].module_name[], "P1-08TD2");
    p1Slots[6] = MlSlotDesc(7, ML_MOD_THM,     0,  32, 0x0454484DU); mlCopyFixedStr(p1Slots[6].module_name[], "P1-04THM");
    p1Slots[7] = MlSlotDesc(8, ML_MOD_MOTION, 40, 148, 0x50314158U); mlCopyFixedStr(p1Slots[7].module_name[], "P1-AXIS-4CH");

    MlChanDesc[TOTAL_CHANS] p1Chans;
    memset(p1Chans.ptr, 0, p1Chans.sizeof);
    ushort cid = 0;
    // Slots 1 & 2: Two independent P1-02HSC slices (4 total HSC counter channels)
    for (ubyte hs = 1; hs <= 2; hs++) {
        for (ubyte hc = 1; hc <= 2; hc++) {
            p1Chans[cid] = MlChanDesc(cid, hs, hc, ML_DTYPE_INT32_IN, ML_CHFLAG_HSC);
            mlCopyFixedStr(p1Chans[cid].default_name[], format("s%u_hsc%u_pos", hs, hc));
            mlCopyFixedStr(p1Chans[cid].unit_str[], "cnt");
            cid++;
        }
    }
    // Slot 3: P1-04PWM (8 output channels: 4 duty + 4 freq)
    for (ubyte p = 1; p <= 4; p++) {
        p1Chans[cid] = MlChanDesc(cid, 3, p, ML_DTYPE_FLOAT32_OUT, ML_CHFLAG_PWM);
        mlCopyFixedStr(p1Chans[cid].default_name[], format("s3_pwm%u_duty", p));
        mlCopyFixedStr(p1Chans[cid].unit_str[], "%");
        cid++;
        p1Chans[cid] = MlChanDesc(cid, 3, p, ML_DTYPE_UINT32_OUT, ML_CHFLAG_PWM);
        mlCopyFixedStr(p1Chans[cid].default_name[], format("s3_pwm%u_freq", p));
        mlCopyFixedStr(p1Chans[cid].unit_str[], "Hz");
        cid++;
    }
    // Slot 4: P1-08SIM (8 BOOL_IN)
    for (ubyte d = 1; d <= 8; d++) {
        p1Chans[cid] = MlChanDesc(cid, 4, d, ML_DTYPE_BOOL_IN, 0);
        mlCopyFixedStr(p1Chans[cid].default_name[], format("s4_di%u", d));
        cid++;
    }
    // Slots 5 & 6: 16 BOOL_OUT channels
    for (ubyte sl = 5; sl <= 6; sl++) {
        for (ubyte b = 1; b <= 8; b++) {
            p1Chans[cid] = MlChanDesc(cid, sl, b, ML_DTYPE_BOOL_OUT, 0);
            mlCopyFixedStr(p1Chans[cid].default_name[], format("s%u_do%u", sl, b));
            cid++;
        }
    }
    assertSelfTest(cid == PHYS_CHANS, "Unexpected physical channel count in Axis selftest");

    // Slot 8: P1-AXIS-4CH (40 channels: 10 per axis across ax1..ax4)
    static immutable string[10] axChanSuffix = [
        "pos", "err", "duty", "state", "homed", "in_pos", "moving", "fault", "cmd_target", "cmd_trig"
    ];
    static immutable ubyte[10] axChanDtype = [
        ML_DTYPE_FLOAT32_IN, ML_DTYPE_FLOAT32_IN, ML_DTYPE_FLOAT32_IN, ML_DTYPE_INT32_IN,
        ML_DTYPE_BOOL_IN, ML_DTYPE_BOOL_IN, ML_DTYPE_BOOL_IN, ML_DTYPE_BOOL_IN,
        ML_DTYPE_FLOAT32_OUT, ML_DTYPE_UINT32_OUT
    ];
    for (ubyte axNum = 1; axNum <= AXIS_COUNT; axNum++) {
        for (size_t k = 0; k < 10; k++) {
            p1Chans[cid] = MlChanDesc(cid, 8, axNum, axChanDtype[k], 0);
            mlCopyFixedStr(p1Chans[cid].default_name[], format("ax%u_%s", axNum, axChanSuffix[k]));
            if (k == 2) mlCopyFixedStr(p1Chans[cid].unit_str[], "%");
            cid++;
        }
    }
    assertSelfTest(cid == TOTAL_CHANS, "Unexpected total channel count in Axis selftest");

    MlParamDesc[TOTAL_PARAMS] p1Params;
    memset(p1Params.ptr, 0, p1Params.sizeof);
    for (ushort p = 0; p < PHYS_PARAM_CNT; p++) {
        p1Params[p].param_id    = p;
        p1Params[p].slot_idx    = cast(ubyte)(p < 4 ? 1 : (p < 8 ? 2 : (p < 12 ? 3 : 7)));
        p1Params[p].phys_ch     = 1;
        p1Params[p].param_type  = ML_PTYPE_FLOAT32;
        p1Params[p].default_val = 1.0f;
        p1Params[p].min_val     = 0.0f;
        p1Params[p].max_val     = 10000.0f;
        mlCopyFixedStr(p1Params[p].name[], format("phys_cfg_%u", p));
        mlCopyFixedStr(p1Params[p].unit_or_enum_csv[], "u");
    }

    static struct AxPSpec {
        ubyte ptype;
        ubyte flags;
        float defV;
        float minV;
        float maxV;
        string suffix;
        string unitOrEnum;
    }
    static immutable AxPSpec[AXIS_PARAM_PER] axSpecs = [
        AxPSpec(ML_PTYPE_ENUM_U8, ML_PFLAG_HW_RECONFIG,     0.0f,        0.0f,        1.0f, "enable",           "0=Disabled,1=Enabled"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     1.0f,        1.0f,       15.0f, "hsc_slot",         "slot"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     1.0f,        1.0f,        2.0f, "hsc_ch",           "ch"),
        AxPSpec(ML_PTYPE_ENUM_U8, ML_PFLAG_HW_RECONFIG,     0.0f,        0.0f,        1.0f, "hsc_mode",         "0=Quadrature_4x,1=Step_Pulse"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "invert_enc",       "0=Normal,1=Inverted"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     3.0f,        1.0f,       15.0f, "pwm_slot",         "slot"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     1.0f,        1.0f,        4.0f, "pwm_ch",           "ch"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG, 16000.0f,      100.0f,    20000.0f, "pwm_hz",           "Hz"),
        AxPSpec(ML_PTYPE_ENUM_U8, ML_PFLAG_HW_RECONFIG,     0.0f,        0.0f,        2.0f, "dir_mode",         "0=None,1=DO_Pin,2=PWM_Slice_DIR"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     0.0f,        0.0f,       15.0f, "dir_slot",         "slot"),
        AxPSpec(ML_PTYPE_INT32,   ML_PFLAG_HW_RECONFIG,     1.0f,        1.0f,       16.0f, "dir_ch",           "ch"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "invert_dir",       "0=Normal,1=Inverted"),
        AxPSpec(ML_PTYPE_INT32,                     0,      0.0f,        0.0f,       15.0f, "home_slot",        "slot"),
        AxPSpec(ML_PTYPE_INT32,                     0,      1.0f,        1.0f,       16.0f, "home_ch",          "ch"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "home_nc",          "0=NO,1=NC"),
        AxPSpec(ML_PTYPE_INT32,                     0,      0.0f,        0.0f,       15.0f, "min_lim_slot",     "slot"),
        AxPSpec(ML_PTYPE_INT32,                     0,      1.0f,        1.0f,       16.0f, "min_lim_ch",       "ch"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "min_lim_nc",       "0=NO,1=NC"),
        AxPSpec(ML_PTYPE_INT32,                     0,      0.0f,        0.0f,       15.0f, "max_lim_slot",     "slot"),
        AxPSpec(ML_PTYPE_INT32,                     0,      1.0f,        1.0f,       16.0f, "max_lim_ch",       "ch"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "max_lim_nc",       "0=NO,1=NC"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,    400.0f,        0.0f, 10000000.0f, "steps_per_unit",   "cnt/unit"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,      0.0f, -1000000.0f,  1000000.0f, "home_pos",         "unit"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,      0.0f, -1000000.0f,  1000000.0f, "soft_min",         "unit"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     96.0f, -1000000.0f,  1000000.0f, "soft_max",         "unit"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      1.0f,        0.0f,        1.0f, "require_home",     "0=No,1=Yes"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     12.0f,        0.0f,      100.0f, "min_duty",         "%"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     85.0f,        0.0f,      100.0f, "max_duty",         "%"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,    200.0f,        1.0f,    10000.0f, "accel_rate",       "%/s"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,      2.5f,        0.0f,   100000.0f, "decel_dist",       "unit"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     0.25f,        0.0f,   100000.0f, "creep_dist",       "unit"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     15.0f,        0.0f,      100.0f, "creep_duty",       "%"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     0.01f,     0.0001f,     1000.0f, "deadband",         "unit"),
        AxPSpec(ML_PTYPE_ENUM_U8,                   0,      0.0f,        0.0f,        1.0f, "home_dir",         "0=Toward_Min,1=Toward_Max"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     25.0f,        0.0f,      100.0f, "home_duty",        "%"),
        AxPSpec(ML_PTYPE_INT32,                     0,    500.0f,        0.0f,    60000.0f, "stall_ms",         "ms"),
        AxPSpec(ML_PTYPE_FLOAT32,                   0,     0.05f,        0.0f,    10000.0f, "stall_min_travel", "unit")
    ];
    // Sequential non-overlapping defaults across Slot 1 & Slot 2 (P1-02HSC) and Slot 3 (P1-04PWM)
    for (ubyte axIdx = 0; axIdx < AXIS_COUNT; axIdx++) {
        ubyte axNum = cast(ubyte)(axIdx + 1);
        float defHscSlot = cast(float)((axIdx / 2) + 1); // ax1,ax2 -> Slot 1; ax3,ax4 -> Slot 2
        float defHscCh   = cast(float)((axIdx % 2) + 1); // 1, 2, 1, 2
        float defPwmSlot = 3.0f;                         // Slot 3 (P1-04PWM)
        float defPwmCh   = cast(float)((axIdx % 4) + 1); // 1, 2, 3, 4
        for (ushort k = 0; k < AXIS_PARAM_PER; k++) {
            ushort pid = cast(ushort)(PHYS_PARAM_CNT + axIdx * AXIS_PARAM_PER + k);
            p1Params[pid].param_id    = pid;
            p1Params[pid].slot_idx    = 8;
            p1Params[pid].phys_ch     = axNum;
            p1Params[pid].param_type  = axSpecs[k].ptype;
            p1Params[pid].flags       = axSpecs[k].flags;
            float dv = axSpecs[k].defV;
            if (k == 1) dv = defHscSlot;
            else if (k == 2) dv = defHscCh;
            else if (k == 5) dv = defPwmSlot;
            else if (k == 6) dv = defPwmCh;
            p1Params[pid].default_val = dv;
            p1Params[pid].min_val     = axSpecs[k].minV;
            p1Params[pid].max_val     = axSpecs[k].maxV;
            mlCopyFixedStr(p1Params[pid].name[], format("ax%u_%s", axNum, axSpecs[k].suffix));
            mlCopyFixedStr(p1Params[pid].unit_or_enum_csv[], axSpecs[k].unitOrEnum);
        }
    }

    MlRpcDesc[9] p1Rpcs;
    memset(p1Rpcs.ptr, 0, p1Rpcs.sizeof);
    p1Rpcs[0].rpc_id = 1; p1Rpcs[0].arg_count = 0;
    mlCopyFixedStr(p1Rpcs[0].name[], "reinit_backplane"); mlCopyFixedStr(p1Rpcs[0].summary[], "Reinitialize physical backplane");
    p1Rpcs[1].rpc_id = 2; p1Rpcs[1].arg_count = 3; p1Rpcs[1].arg_types = [ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32, 0];
    mlCopyFixedStr(p1Rpcs[1].name[], "capture_burst");    mlCopyFixedStr(p1Rpcs[1].summary[], "Capture waveform");
    p1Rpcs[2].rpc_id = 3; p1Rpcs[2].arg_count = 2; p1Rpcs[2].arg_types = [ML_ARG_INT32, ML_ARG_INT32, 0, 0];
    mlCopyFixedStr(p1Rpcs[2].name[], "pulse_output");     mlCopyFixedStr(p1Rpcs[2].summary[], "Timed DO pulse");
    p1Rpcs[3].rpc_id = 4; p1Rpcs[3].arg_count = 3; p1Rpcs[3].arg_types = [ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32, 0];
    mlCopyFixedStr(p1Rpcs[3].name[], "preset_hsc_counter"); mlCopyFixedStr(p1Rpcs[3].summary[], "Preset HSC");
    p1Rpcs[4].rpc_id = 5; p1Rpcs[4].arg_count = 4; p1Rpcs[4].arg_types = [ML_ARG_INT32, ML_ARG_FLOAT32, ML_ARG_FLOAT32, ML_ARG_INT32];
    mlCopyFixedStr(p1Rpcs[4].name[], "axis_move_to");     mlCopyFixedStr(p1Rpcs[4].summary[], "Closed-loop move");
    p1Rpcs[5].rpc_id = 6; p1Rpcs[5].arg_count = 4; p1Rpcs[5].arg_types = [ML_ARG_INT32, ML_ARG_FLOAT32, ML_ARG_INT32, ML_ARG_INT32];
    mlCopyFixedStr(p1Rpcs[5].name[], "axis_jog");         mlCopyFixedStr(p1Rpcs[5].summary[], "Bounded jog pulse");
    p1Rpcs[6].rpc_id = 7; p1Rpcs[6].arg_count = 4; p1Rpcs[6].arg_types = [ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32];
    mlCopyFixedStr(p1Rpcs[6].name[], "axis_home");        mlCopyFixedStr(p1Rpcs[6].summary[], "Home switch seek");
    p1Rpcs[7].rpc_id = 8; p1Rpcs[7].arg_count = 4; p1Rpcs[7].arg_types = [ML_ARG_INT32, ML_ARG_FLOAT32, ML_ARG_INT32, ML_ARG_INT32];
    mlCopyFixedStr(p1Rpcs[7].name[], "axis_zero_here");   mlCopyFixedStr(p1Rpcs[7].summary[], "Preset HSC & mark homed");
    p1Rpcs[8].rpc_id = 9; p1Rpcs[8].arg_count = 4; p1Rpcs[8].arg_types = [ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32, ML_ARG_INT32];
    mlCopyFixedStr(p1Rpcs[8].name[], "axis_stop_clear");  mlCopyFixedStr(p1Rpcs[8].summary[], "Immediate 0% PWM stop & clear");

    uint p1Hash = 2166136261U;
    p1Hash = mlFnv1a32Update(p1Hash, p1Slots.ptr,  p1Slots.sizeof);
    p1Hash = mlFnv1a32Update(p1Hash, p1Chans.ptr,  p1Chans.sizeof);
    p1Hash = mlFnv1a32Update(p1Hash, p1Params.ptr, p1Params.sizeof);
    p1Hash = mlFnv1a32Update(p1Hash, p1Rpcs.ptr,   p1Rpcs.sizeof);

    shared bool p1Run = true;
    shared uint cfgPktCount = 0;
    shared uint cfgItemsApplied = 0;

    // Mock on-rack 4-Axis runtime state (mirrors MechLink_P1AM/p1am_axis.h multi-module & conflict latch)
    static struct MockAxisRt {
        int    state       = 0; // 0=DISABLED, 1=IDLE, 4=CRUISE, 5=DECEL, 7=IN_POS, 8=JOG, 11=FAULT_CONFIG, 12=SAFE_OFF
        bool   homed       = false;
        bool   cfgFault    = false;
        double pos         = 0.0;
        double target      = 0.0;
        double duty        = 0.0;
        double maxDutyMove = 85.0;
        ulong  jogExpireMs = 0;
        uint   lastTrig    = 0;
        double lastCmdTgt  = 0.0;
        uint   lastCmdTrig = 0;
    }

    Object mockMtx = new Object();
    double[TOTAL_PARAMS] mockParamVals;
    for (ushort p = 0; p < TOTAL_PARAMS; p++) mockParamVals[p] = cast(double)p1Params[p].default_val;

    MockAxisRt[AXIS_COUNT] mockAxes;
    ulong  lastLeaseRxMs = 0;
    ushort activeLeaseMs = 250;
    bool   mockLeased    = false;

    double axParam(size_t axIdx, size_t off) {
        return mockParamVals[PHYS_PARAM_CNT + axIdx * AXIS_PARAM_PER + off];
    }

    void validateMockAxesLocked() {
        bool[AXIS_COUNT] invalid = false;
        for (size_t i = 0; i < AXIS_COUNT; i++) {
            if (cast(int)axParam(i, 0) != 1) continue;
            int hs = cast(int)axParam(i, 1);
            int hc = cast(int)axParam(i, 2);
            int ps = cast(int)axParam(i, 5);
            int pc = cast(int)axParam(i, 6);
            int dm = cast(int)axParam(i, 8);
            int ds = cast(int)axParam(i, 9);
            int dc = cast(int)axParam(i, 10);
            if ((hs != 1 && hs != 2) || hc < 1 || hc > 2) invalid[i] = true;
            if (ps != 3 || pc < 1 || pc > 4) invalid[i] = true;
            if (dm == 1 && ((ds != 5 && ds != 6) || dc < 1 || dc > 8)) invalid[i] = true;
            if (dm == 2 && (ds != 3 || dc < 1 || dc > 4 || (ds == ps && dc == pc))) invalid[i] = true;
            if (axParam(i, 21) <= 0.001 || axParam(i, 24) <= axParam(i, 23)) invalid[i] = true;
        }
        // Cross-axis duplicate pin conflict latch across all enabled axes
        for (size_t i = 0; i < AXIS_COUNT; i++) {
            if (cast(int)axParam(i, 0) != 1) continue;
            int hsI = cast(int)axParam(i, 1), hcI = cast(int)axParam(i, 2);
            int psI = cast(int)axParam(i, 5), pcI = cast(int)axParam(i, 6);
            int dmI = cast(int)axParam(i, 8), dsI = cast(int)axParam(i, 9), dcI = cast(int)axParam(i, 10);
            for (size_t j = i + 1; j < AXIS_COUNT; j++) {
                if (cast(int)axParam(j, 0) != 1) continue;
                int hsJ = cast(int)axParam(j, 1), hcJ = cast(int)axParam(j, 2);
                int psJ = cast(int)axParam(j, 5), pcJ = cast(int)axParam(j, 6);
                int dmJ = cast(int)axParam(j, 8), dsJ = cast(int)axParam(j, 9), dcJ = cast(int)axParam(j, 10);
                bool conflict = false;
                if (hsI == hsJ && hcI == hcJ) conflict = true;
                if (psI == psJ && pcI == pcJ) conflict = true;
                if (dmI > 0 && dmJ > 0 && dsI > 0 && dsI == dsJ && dcI == dcJ) conflict = true;
                if (dmI == 2 && dsI == psJ && dcI == pcJ) conflict = true;
                if (dmJ == 2 && dsJ == psI && dcJ == pcI) conflict = true;
                if (conflict) {
                    invalid[i] = true;
                    invalid[j] = true;
                }
            }
        }
        for (size_t i = 0; i < AXIS_COUNT; i++) {
            if (cast(int)axParam(i, 0) != 1) {
                mockAxes[i].cfgFault = false;
                mockAxes[i].state    = 0;
                mockAxes[i].duty     = 0.0;
            } else if (invalid[i]) {
                mockAxes[i].cfgFault = true;
                mockAxes[i].state    = 11; // FAULT_CONFIG
                mockAxes[i].duty     = 0.0;
            } else {
                mockAxes[i].cfgFault = false;
                if (mockAxes[i].state == 0 || mockAxes[i].state == 11) {
                    mockAxes[i].state = mockLeased ? 1 : 12;
                }
            }
        }
    }

    void stepMockAxesLocked(ulong nowMs) {
        if (mockLeased && lastLeaseRxMs > 0 && nowMs > lastLeaseRxMs && (nowMs - lastLeaseRxMs) >= cast(ulong)activeLeaseMs) {
            mockLeased = false;
        }
        validateMockAxesLocked();
        for (size_t i = 0; i < AXIS_COUNT; i++) {
            if (cast(int)axParam(i, 0) != 1 || mockAxes[i].cfgFault) continue;
            if (!mockLeased) {
                if (mockAxes[i].state != 9 && mockAxes[i].state != 10 && mockAxes[i].state != 11) {
                    mockAxes[i].state = 12; // SAFE_OFF
                }
                mockAxes[i].duty = 0.0;
                continue;
            }
            if (mockAxes[i].state == 12) mockAxes[i].state = 1;

            if (mockAxes[i].state == 8) {
                if (nowMs >= mockAxes[i].jogExpireMs) {
                    mockAxes[i].state = 1;
                    mockAxes[i].duty  = 0.0;
                } else {
                    mockAxes[i].pos += (mockAxes[i].duty >= 0.0 ? 0.08 : -0.08);
                }
                continue;
            }
            if (mockAxes[i].state >= 3 && mockAxes[i].state <= 6) {
                double db = axParam(i, 32);
                if (db <= 0.0001) db = 0.01;
                double err = mockAxes[i].target - mockAxes[i].pos;
                if (fabs(err) <= db) {
                    mockAxes[i].pos   = mockAxes[i].target;
                    mockAxes[i].duty  = 0.0;
                    mockAxes[i].state = 7; // IN_POS
                } else {
                    double stepSpan = fabs(err) > 4.0 ? 4.0 : fabs(err);
                    mockAxes[i].pos += (err > 0.0 ? stepSpan : -stepSpan);
                    double rem = mockAxes[i].target - mockAxes[i].pos;
                    if (fabs(rem) <= db) {
                        mockAxes[i].pos   = mockAxes[i].target;
                        mockAxes[i].duty  = 0.0;
                        mockAxes[i].state = 7;
                    } else {
                        mockAxes[i].duty  = rem > 0.0 ? mockAxes[i].maxDutyMove : -mockAxes[i].maxDutyMove;
                        mockAxes[i].state = fabs(rem) < 2.5 ? 5 : 4;
                    }
                }
            }
        }
    }

    size_t buildAxisHello(ushort seq, ubyte[] outFrame) {
        MlHelloPayload hp;
        mlCopyFixedStr(hp.node_model[], "P1AM-200");
        mlCopyFixedStr(hp.fw_version[], "1.2.0");
        hp.manifest_hash32  = p1Hash;
        hp.current_ipv4_be  = inet_addr("192.168.77.205");
        hp.slot_count       = cast(ushort)p1Slots.length;
        hp.channel_count    = TOTAL_CHANS;
        hp.param_count      = TOTAL_PARAMS;
        hp.rpc_count        = cast(ushort)p1Rpcs.length;
        hp.node_flags       = ML_NODE_FLAG_BASE_24V_ACTIVE;
        hp.rack_slot        = 0;
        hp.lease_timeout_ms = 250;
        return mlBuildFrame(outFrame, ML_OP_HELLO, seq, AXIS_P1_UID, &hp, cast(ushort)hp.sizeof);
    }

    size_t buildNoPwmHello(ushort seq, ubyte[] outFrame) {
        MlHelloPayload hp;
        mlCopyFixedStr(hp.node_model[], "P1AM-200");
        mlCopyFixedStr(hp.fw_version[], "1.2.0");
        hp.manifest_hash32  = noPwmHash;
        hp.current_ipv4_be  = inet_addr("192.168.77.206");
        hp.slot_count       = cast(ushort)noPwmSlots.length;
        hp.channel_count    = cast(ushort)noPwmChans.length;
        hp.param_count      = cast(ushort)noPwmParams.length;
        hp.rpc_count        = 0;
        hp.node_flags       = ML_NODE_FLAG_BASE_24V_ACTIVE;
        hp.rack_slot        = 0;
        hp.lease_timeout_ms = 250;
        return mlBuildFrame(outFrame, ML_OP_HELLO, seq, NO_PWM_P1_UID, &hp, cast(ushort)hp.sizeof);
    }

    auto p1Thr = new Thread({
        ubyte[MECHLINK_MAX_UDP_BYTES + 64] rxBuf;
        ubyte[MECHLINK_MAX_UDP_BYTES] txBuf;
        ubyte[MECHLINK_MAX_UDP_BYTES] plBuf;
        while (atomicLoad(p1Run)) {
            pollfd pfd;
            pfd.fd     = p1Fd;
            pfd.events = POLLIN;
            poll(&pfd, 1, 2);
            if (!atomicLoad(p1Run)) break;
            synchronized (mockMtx) {
                stepMockAxesLocked(nowMonoMs());
            }
            for (int k = 0; k < 16; k++) {
                sockaddr_in src;
                socklen_t srcLen = cast(socklen_t)src.sizeof;
                auto n = recvfrom(p1Fd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&src, &srcLen);
                if (n <= 0) break;
                MlHeader hdr;
                const(ubyte)[] pl;
                if (!mlValidateFrame(rxBuf[0 .. cast(size_t)n], hdr, pl)) continue;

                if (hdr.uid64 == NO_PWM_P1_UID) {
                    if (hdr.opcode == ML_OP_WHOAMI_REQ) {
                        size_t tn = buildNoPwmHello(hdr.flags, txBuf[]);
                        if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    } else if (hdr.opcode == ML_OP_ASSIGN_IP && pl.length >= MlAssignIp.sizeof) {
                        MlAssignIp aip;
                        memcpy(&aip, pl.ptr, aip.sizeof);
                        MlAssignIpAck ack;
                        ack.active_ipv4_be   = aip.assigned_ipv4_be;
                        ack.manifest_hash32  = noPwmHash;
                        ack.rack_slot        = aip.rack_slot;
                        ack.status_code      = ML_STATUS_OK;
                        ack.lease_timeout_ms = aip.lease_timeout_ms >= 50 ? aip.lease_timeout_ms : 250;
                        size_t tn = mlBuildFrame(txBuf[], ML_OP_ASSIGN_IP_ACK, hdr.flags, NO_PWM_P1_UID, &ack, cast(ushort)ack.sizeof);
                        if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    } else if (hdr.opcode == ML_OP_MANIFEST_REQ && pl.length >= MlManifestReq.sizeof) {
                        MlManifestReq req;
                        memcpy(&req, pl.ptr, req.sizeof);
                        const(ubyte)* basePtr = null;
                        size_t elemSz = 0;
                        ushort totCnt = 0;
                        if (req.section == ML_SEC_SLOTS)    { basePtr = cast(const(ubyte)*)noPwmSlots.ptr;  elemSz = MlSlotDesc.sizeof;  totCnt = cast(ushort)noPwmSlots.length; }
                        if (req.section == ML_SEC_CHANNELS) { basePtr = cast(const(ubyte)*)noPwmChans.ptr;  elemSz = MlChanDesc.sizeof;  totCnt = cast(ushort)noPwmChans.length; }
                        if (req.section == ML_SEC_PARAMS)   { basePtr = cast(const(ubyte)*)noPwmParams.ptr; elemSz = MlParamDesc.sizeof; totCnt = cast(ushort)noPwmParams.length; }
                        if (req.section == ML_SEC_RPCS)     { basePtr = null;                               elemSz = MlRpcDesc.sizeof;   totCnt = 0; }
                        size_t maxByMtu = elemSz > 0 ? (MECHLINK_MAX_PAYLOAD_BYTES - MlManifestRespHdr.sizeof) / elemSz : 0;
                        size_t maxIt = (req.max_items > 0 && req.max_items < maxByMtu) ? req.max_items : maxByMtu;
                        ubyte cnt = 0;
                        if (req.start_idx < totCnt && elemSz > 0) {
                            size_t rem = totCnt - req.start_idx;
                            cnt = cast(ubyte)(rem < maxIt ? rem : maxIt);
                        }
                        MlManifestRespHdr rh;
                        rh.manifest_hash32 = noPwmHash;
                        rh.section         = req.section;
                        rh.item_count      = cnt;
                        rh.start_idx       = req.start_idx;
                        rh.total_count     = totCnt;
                        memcpy(plBuf.ptr, &rh, rh.sizeof);
                        size_t copyBytes = cast(size_t)cnt * elemSz;
                        if (copyBytes > 0 && basePtr !is null) {
                            memcpy(plBuf.ptr + rh.sizeof, basePtr + cast(size_t)req.start_idx * elemSz, copyBytes);
                        }
                        size_t tn = mlBuildFrame(txBuf[], ML_OP_MANIFEST_RESP, hdr.flags, NO_PWM_P1_UID, plBuf.ptr, cast(ushort)(rh.sizeof + copyBytes));
                        if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                    }
                    continue;
                }
                if (hdr.uid64 != 0 && hdr.uid64 != AXIS_P1_UID) continue;

                if (hdr.opcode == ML_OP_WHOAMI_REQ) {
                    size_t tn = buildAxisHello(hdr.flags, txBuf[]);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_ASSIGN_IP && pl.length >= MlAssignIp.sizeof) {
                    MlAssignIp aip;
                    memcpy(&aip, pl.ptr, aip.sizeof);
                    MlAssignIpAck ack;
                    ack.active_ipv4_be   = aip.assigned_ipv4_be;
                    ack.manifest_hash32  = p1Hash;
                    ack.rack_slot        = aip.rack_slot;
                    ack.status_code      = ML_STATUS_OK;
                    ack.lease_timeout_ms = aip.lease_timeout_ms >= 50 ? aip.lease_timeout_ms : 250;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_ASSIGN_IP_ACK, hdr.flags, AXIS_P1_UID, &ack, cast(ushort)ack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_MANIFEST_REQ && pl.length >= MlManifestReq.sizeof) {
                    MlManifestReq req;
                    memcpy(&req, pl.ptr, req.sizeof);
                    const(ubyte)* basePtr = null;
                    size_t elemSz = 0;
                    ushort totCnt = 0;
                    if (req.section == ML_SEC_SLOTS)    { basePtr = cast(const(ubyte)*)p1Slots.ptr;  elemSz = MlSlotDesc.sizeof;  totCnt = cast(ushort)p1Slots.length; }
                    if (req.section == ML_SEC_CHANNELS) { basePtr = cast(const(ubyte)*)p1Chans.ptr;  elemSz = MlChanDesc.sizeof;  totCnt = TOTAL_CHANS; }
                    if (req.section == ML_SEC_PARAMS)   { basePtr = cast(const(ubyte)*)p1Params.ptr; elemSz = MlParamDesc.sizeof; totCnt = TOTAL_PARAMS; }
                    if (req.section == ML_SEC_RPCS)     { basePtr = cast(const(ubyte)*)p1Rpcs.ptr;   elemSz = MlRpcDesc.sizeof;   totCnt = cast(ushort)p1Rpcs.length; }

                    size_t maxByMtu = elemSz > 0 ? (MECHLINK_MAX_PAYLOAD_BYTES - MlManifestRespHdr.sizeof) / elemSz : 0;
                    size_t maxIt = (req.max_items > 0 && req.max_items < maxByMtu) ? req.max_items : maxByMtu;
                    ubyte cnt = 0;
                    if (req.start_idx < totCnt && elemSz > 0) {
                        size_t rem = totCnt - req.start_idx;
                        cnt = cast(ubyte)(rem < maxIt ? rem : maxIt);
                    }
                    MlManifestRespHdr rh;
                    rh.manifest_hash32 = p1Hash;
                    rh.section         = req.section;
                    rh.item_count      = cnt;
                    rh.start_idx       = req.start_idx;
                    rh.total_count     = totCnt;
                    memcpy(plBuf.ptr, &rh, rh.sizeof);
                    size_t copyBytes = cast(size_t)cnt * elemSz;
                    if (copyBytes > 0 && basePtr !is null) {
                        memcpy(plBuf.ptr + rh.sizeof, basePtr + cast(size_t)req.start_idx * elemSz, copyBytes);
                    }
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_MANIFEST_RESP, hdr.flags, AXIS_P1_UID, plBuf.ptr, cast(ushort)(rh.sizeof + copyBytes));
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_CONFIGURE && pl.length >= MlConfigureHdr.sizeof) {
                    MlConfigureHdr chdr;
                    memcpy(&chdr, pl.ptr, chdr.sizeof);
                    size_t off = MlConfigureHdr.sizeof;
                    ushort applied = 0;
                    synchronized (mockMtx) {
                        for (ushort idx = 0; idx < chdr.item_count && off + MlParamWriteItem.sizeof <= pl.length; idx++) {
                            MlParamWriteItem wi;
                            memcpy(&wi, pl.ptr + off, wi.sizeof);
                            off += wi.sizeof;
                            if (wi.param_id < TOTAL_PARAMS) {
                                if (wi.param_type == ML_PTYPE_FLOAT32) {
                                    mockParamVals[wi.param_id] = cast(double)mlUnpackF32(wi.raw_u32);
                                } else if (wi.param_type == ML_PTYPE_INT32) {
                                    mockParamVals[wi.param_id] = cast(double)mlUnpackI32(wi.raw_u32);
                                } else {
                                    mockParamVals[wi.param_id] = cast(double)(wi.raw_u32 & 0xFFU);
                                }
                            }
                            applied++;
                        }
                        validateMockAxesLocked();
                    }
                    atomicOp!"+="(cfgPktCount, 1U);
                    atomicOp!"+="(cfgItemsApplied, cast(uint)applied);

                    MlConfigureAck cack;
                    cack.config_gen32    = chdr.config_gen32;
                    cack.manifest_hash32 = p1Hash;
                    cack.status_code     = ML_STATUS_OK;
                    cack.applied_count   = applied;
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CONFIGURE_ACK, hdr.flags, AXIS_P1_UID, &cack, cast(ushort)cack.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_SAFE_OFF) {
                    synchronized (mockMtx) {
                        mockLeased = false;
                        for (size_t i = 0; i < AXIS_COUNT; i++) {
                            if (cast(int)axParam(i, 0) == 1 && !mockAxes[i].cfgFault) mockAxes[i].state = 12;
                            mockAxes[i].duty = 0.0;
                        }
                    }
                } else if (hdr.opcode == ML_OP_CYCLE_OUT && pl.length >= MlCycleOutHdr.sizeof) {
                    MlCycleOutHdr co;
                    memcpy(&co, pl.ptr, co.sizeof);
                    ulong nowMs = nowMonoMs();
                    double[AXIS_COUNT] cmdTgtIn = 0.0;
                    uint[AXIS_COUNT]   cmdTrigIn = 0;
                    bool[AXIS_COUNT]   sawCmdTgt = false, sawCmdTrig = false;
                    size_t wOff = MlCycleOutHdr.sizeof;
                    for (ushort wi = 0; wi < co.out_count && wOff + MlChanWrite.sizeof <= pl.length; wi++) {
                        MlChanWrite cw;
                        memcpy(&cw, pl.ptr + wOff, cw.sizeof);
                        wOff += cw.sizeof;
                        if (cw.chan_id >= PHYS_CHANS && cw.chan_id < TOTAL_CHANS) {
                            size_t rel = cw.chan_id - PHYS_CHANS;
                            size_t axIdx = rel / 10;
                            size_t chOff = rel % 10;
                            if (axIdx < AXIS_COUNT) {
                                if (chOff == 8) {
                                    cmdTgtIn[axIdx]  = cast(double)mlUnpackF32(cw.raw_u32);
                                    sawCmdTgt[axIdx] = true;
                                } else if (chOff == 9) {
                                    cmdTrigIn[axIdx]  = cw.raw_u32;
                                    sawCmdTrig[axIdx] = true;
                                }
                            }
                        }
                    }

                    uint[TOTAL_CHANS] rawVals = 0;
                    ushort nodeFlags = ML_NODE_FLAG_BASE_24V_ACTIVE | ML_NODE_FLAG_CONFIGURED;
                    synchronized (mockMtx) {
                        activeLeaseMs = co.lease_timeout_ms >= 50 ? co.lease_timeout_ms : 250;
                        if ((co.master_flags & ML_MASTER_FLAG_CYCLIC_RUN) != 0) {
                            mockLeased    = true;
                            lastLeaseRxMs = nowMs;
                            nodeFlags    |= ML_NODE_FLAG_LEASED;
                        } else {
                            mockLeased = false;
                            nodeFlags |= ML_NODE_FLAG_SAFE_OFF_ACTIVE;
                        }
                        validateMockAxesLocked();

                        for (size_t i = 0; i < AXIS_COUNT; i++) {
                            if (sawCmdTgt[i])  mockAxes[i].lastCmdTgt  = cmdTgtIn[i];
                            if (sawCmdTrig[i]) mockAxes[i].lastCmdTrig = cmdTrigIn[i];
                            if (sawCmdTrig[i]) {
                                if (cmdTrigIn[i] == 0) {
                                    mockAxes[i].lastTrig = 0;
                                } else if (cmdTrigIn[i] != mockAxes[i].lastTrig && mockLeased &&
                                           cast(int)axParam(i, 0) == 1 && !mockAxes[i].cfgFault) {
                                    mockAxes[i].lastTrig = cmdTrigIn[i];
                                    if (cmdTrigIn[i] == 1 && (!cast(bool)axParam(i, 25) || mockAxes[i].homed)) {
                                        double tgt = sawCmdTgt[i] ? cmdTgtIn[i] : mockAxes[i].target;
                                        if (tgt >= axParam(i, 23) && tgt <= axParam(i, 24)) {
                                            mockAxes[i].target      = tgt;
                                            mockAxes[i].maxDutyMove = axParam(i, 27);
                                            mockAxes[i].state       = 3; // ACCEL
                                        }
                                    } else if (cmdTrigIn[i] == 3) {
                                        mockAxes[i].pos   = sawCmdTgt[i] ? cmdTgtIn[i] : 0.0;
                                        mockAxes[i].homed = true;
                                        mockAxes[i].state = 1;
                                    } else if (cmdTrigIn[i] == 4) {
                                        mockAxes[i].duty  = 0.0;
                                        mockAxes[i].state = 1;
                                    }
                                }
                            }
                        }

                        stepMockAxesLocked(nowMs);
                        if (!mockLeased) nodeFlags |= ML_NODE_FLAG_SAFE_OFF_ACTIVE;

                        for (size_t i = 0; i < AXIS_COUNT; i++) {
                            int st = mockAxes[i].state;
                            double err = (st >= 3 && st <= 7) ? (mockAxes[i].target - mockAxes[i].pos) : 0.0;
                            bool inPos  = (st == 7);
                            bool moving = (st == 2 || st == 3 || st == 4 || st == 5 || st == 6 || st == 8);
                            bool fault  = (st == 9 || st == 10 || st == 11);

                            double scaledCnt = mockAxes[i].pos * axParam(i, 21);
                            rawVals[i] = mlPackI32(cast(int)(scaledCnt >= 0.0 ? (scaledCnt + 0.5) : (scaledCnt - 0.5)));

                            size_t cBase = PHYS_CHANS + i * 10;
                            rawVals[cBase + 0] = mlPackF32(cast(float)mockAxes[i].pos);
                            rawVals[cBase + 1] = mlPackF32(cast(float)err);
                            rawVals[cBase + 2] = mlPackF32(cast(float)mockAxes[i].duty);
                            rawVals[cBase + 3] = mlPackI32(st);
                            rawVals[cBase + 4] = mockAxes[i].homed ? 1U : 0U;
                            rawVals[cBase + 5] = inPos  ? 1U : 0U;
                            rawVals[cBase + 6] = moving ? 1U : 0U;
                            rawVals[cBase + 7] = fault  ? 1U : 0U;
                            rawVals[cBase + 8] = mlPackF32(cast(float)mockAxes[i].lastCmdTgt);
                            rawVals[cBase + 9] = mockAxes[i].lastCmdTrig;
                        }
                    }

                    size_t valOff   = mlCycleInValuesOffset(TOTAL_CHANS);
                    size_t totBytes = mlCycleInPayloadBytes(TOTAL_CHANS);
                    memset(plBuf.ptr, 0, totBytes);
                    MlCycleInHdr ci;
                    ci.seq32           = co.seq32;
                    ci.manifest_hash32 = p1Hash;
                    ci.scan_us         = 14800; // < 26,000 us 7-slice budget
                    ci.uptime_sec      = 120;
                    ci.node_flags      = nodeFlags;
                    ci.channel_count   = TOTAL_CHANS;
                    memcpy(plBuf.ptr, &ci, ci.sizeof);
                    memcpy(plBuf.ptr + valOff, rawVals.ptr, rawVals.sizeof);
                    size_t tn = mlBuildFrame(txBuf[], ML_OP_CYCLE_IN, hdr.flags, AXIS_P1_UID, plBuf.ptr, cast(ushort)totBytes);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                } else if (hdr.opcode == ML_OP_RPC_CALL && pl.length >= MlRpcCall.sizeof) {
                    MlRpcCall call;
                    memcpy(&call, pl.ptr, call.sizeof);
                    MlRpcResp resp;
                    resp.req_id32    = call.req_id32;
                    resp.rpc_id      = call.rpc_id;
                    resp.status_code = ML_STATUS_OK;

                    synchronized (mockMtx) {
                        validateMockAxesLocked();
                        int axNum = mlUnpackI32(call.args_raw[0]);
                        if (call.rpc_id >= 5 && call.rpc_id <= 9 && (axNum < 1 || axNum > AXIS_COUNT)) {
                            resp.status_code = ML_STATUS_BAD_ARGS;
                            mlCopyFixedStr(resp.msg[], "Axis index out of range");
                        } else if (call.rpc_id >= 5 && call.rpc_id <= 9) {
                            size_t axIdx = cast(size_t)(axNum - 1);
                            int en = cast(int)axParam(axIdx, 0);
                            if (call.rpc_id == 5) { // axis_move_to
                                float tgt  = mlUnpackF32(call.args_raw[1]);
                                float dOvr = mlUnpackF32(call.args_raw[2]);
                                if (en == 0) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Axis is disabled");
                                } else if (mockAxes[axIdx].cfgFault) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Axis in FAULT_CONFIG (pin conflict or scale)");
                                } else if (!mockLeased) {
                                    resp.status_code = ML_STATUS_HW_ERR;
                                    mlCopyFixedStr(resp.msg[], "Active cyclic lease required");
                                } else if (cast(int)axParam(axIdx, 25) != 0 && !mockAxes[axIdx].homed) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Axis must be homed before move_to");
                                } else if (tgt < axParam(axIdx, 23) || tgt > axParam(axIdx, 24)) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Target outside soft travel limits");
                                } else {
                                    mockAxes[axIdx].target      = cast(double)tgt;
                                    mockAxes[axIdx].maxDutyMove = dOvr > 0.0f ? cast(double)dOvr : axParam(axIdx, 27);
                                    mockAxes[axIdx].state       = 3; // ACCEL
                                    resp.result_f32             = tgt;
                                    mlCopyFixedStr(resp.msg[], "Move started");
                                }
                            } else if (call.rpc_id == 6) { // axis_jog
                                float sDuty = mlUnpackF32(call.args_raw[1]);
                                int durMs   = mlUnpackI32(call.args_raw[2]);
                                if (durMs < 50) durMs = 50;
                                if (durMs > 1000) durMs = 1000;
                                if (en == 0 || !mockLeased || mockAxes[axIdx].cfgFault) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Axis not ready for jog");
                                } else {
                                    mockAxes[axIdx].duty        = cast(double)sDuty;
                                    mockAxes[axIdx].jogExpireMs = nowMonoMs() + cast(ulong)durMs;
                                    mockAxes[axIdx].state       = 8; // JOG
                                    resp.result_i32             = durMs;
                                    mlCopyFixedStr(resp.msg[], "Jog pulse active");
                                }
                            } else if (call.rpc_id == 8) { // axis_zero_here
                                if (en == 0 || mockAxes[axIdx].cfgFault) {
                                    resp.status_code = ML_STATUS_BAD_ARGS;
                                    mlCopyFixedStr(resp.msg[], "Axis disabled or FAULT_CONFIG");
                                } else {
                                    float preset = mlUnpackF32(call.args_raw[1]);
                                    mockAxes[axIdx].pos   = cast(double)preset;
                                    mockAxes[axIdx].homed = true;
                                    mockAxes[axIdx].duty  = 0.0;
                                    mockAxes[axIdx].state = mockLeased ? 1 : 12;
                                    resp.result_f32       = preset;
                                    mlCopyFixedStr(resp.msg[], format("Axis %d preset & HOMED", axNum));
                                }
                            } else if (call.rpc_id == 9) { // axis_stop_clear
                                mockAxes[axIdx].duty = 0.0;
                                if (en == 0) mockAxes[axIdx].state = 0;
                                else if (mockAxes[axIdx].cfgFault) mockAxes[axIdx].state = 11;
                                else mockAxes[axIdx].state = mockLeased ? 1 : 12;
                                mlCopyFixedStr(resp.msg[], format("Axis %d stopped & cleared", axNum));
                            }
                        } else {
                            mlCopyFixedStr(resp.msg[], "OK");
                        }
                    }

                    size_t tn = mlBuildFrame(txBuf[], ML_OP_RPC_RESP, hdr.flags, AXIS_P1_UID, &resp, cast(ushort)resp.sizeof);
                    if (tn > 0) sendto(p1Fd, txBuf.ptr, tn, 0, cast(const(sockaddr)*)&src, srcLen);
                }
            }
        }
    });
    p1Thr.isDaemon = true;
    p1Thr.start();
    scope(exit) {
        atomicStore(p1Run, false);
        joinThreadQuietly(p1Thr);
        if (p1Fd >= 0) close(p1Fd);
    }

    sockaddr_in hostAddr;
    memset(&hostAddr, 0, hostAddr.sizeof);
    hostAddr.sin_family      = AF_INET;
    hostAddr.sin_port        = htons(hostPort);
    hostAddr.sin_addr.s_addr = inet_addr("127.0.0.1");

    // 11a. Strict HSC+PWM Discovery Gate (0 MOTION slots without PWM) + Multi-HSC/PWM "P1-AXIS-4CH" Discovery & SHM Bindings
    ubyte[256] helloPkt;
    size_t helloLen = buildAxisHello(1, helloPkt[]);
    assertSelfTest(sendto(p1Fd, helloPkt.ptr, helloLen, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)helloLen,
        "sendto(helloPkt) failed in Axis Positioner selftest");

    ubyte[256] noPwmHelloPkt;
    size_t noPwmHelloLen = buildNoPwmHello(2, noPwmHelloPkt[]);
    assertSelfTest(sendto(p1Fd, noPwmHelloPkt.ptr, noPwmHelloLen, 0, cast(const(sockaddr)*)&hostAddr, cast(socklen_t)hostAddr.sizeof) == cast(ptrdiff_t)noPwmHelloLen,
        "sendto(noPwmHelloPkt) failed in Axis Positioner selftest");

    bool manifestDone = false;
    bool noPwmManifestDone = false;
    for (int w = 0; w < 120; w++) {
        drainSharedUdpSocketOnce(10);
        auto stj = buildMechLinkStateJson();
        foreach (nd; stj["discovered"].array) {
            if (nd["uid_hex"].str == AXIS_UID_HEX && nd["manifest_ready"].type == JSONType.true_) {
                assertSelfTest(nd["slots"].array.length == 8 &&
                    nd["slots"].array[7]["slot_idx"].integer == 8 &&
                    nd["slots"].array[7]["module_name"].str == "P1-AXIS-4CH" &&
                    nd["slots"].array[7]["module_kind"].str == "MOTION" &&
                    nd["params"].array.length == TOTAL_PARAMS &&
                    nd["channels"].array.length == TOTAL_CHANS,
                    "Virtual 8th slot P1-AXIS-4CH manifest discovery mismatch: " ~ nd["slots"].array[7].toString());
                manifestDone = true;
            }
            if (nd["uid_hex"].str == NO_PWM_UID_HEX && nd["manifest_ready"].type == JSONType.true_) {
                foreach (sl; nd["slots"].array) {
                    assertSelfTest(sl["module_kind"].str != "MOTION",
                        "Rack without P1-04PWM must NOT advertise a MOTION virtual slot!");
                }
                noPwmManifestDone = true;
            }
        }
        if (manifestDone && noPwmManifestDone) break;
        Thread.sleep(dur!"msecs"(5));
    }
    assertSelfTest(manifestDone && noPwmManifestDone,
        "Timed out fetching P1-AXIS-4CH and HSC-only manifests over loopback UDP");

    string err;
    assertSelfTest(adoptMechLinkNode(axDb, AXIS_UID_HEX, "p1am_rack", err, 1),
        "adoptMechLinkNode(p1am_rack) failed: " ~ err);

    for (ubyte axNum = 1; axNum <= AXIS_COUNT; axNum++) {
        foreach (sfx; ["pos", "err", "duty", "state", "homed", "in_pos", "moving", "fault"]) {
            string axTag = format("ax%u_%s", axNum, sfx);
            int sl = getGlobalSlotIndexStrict("P1AM_RACK", axTag);
            assertSelfTest(sl >= 0 && g_mech_shm.globals[sl].read_only == 1,
                "Expected P1AM_RACK." ~ axTag ~ " bound in /dev/shm/mech_gvl as read_only input");
        }
        foreach (outSfx; ["cmd_target", "cmd_trig"]) {
            string axOutTag = format("ax%u_%s", axNum, outSfx);
            int sl = getGlobalSlotIndexStrict("P1AM_RACK", axOutTag);
            assertSelfTest(sl >= 0 && g_mech_shm.globals[sl].read_only == 0,
                "Expected P1AM_RACK." ~ axOutTag ~ " bound in /dev/shm/mech_gvl as writable cyclic output");
        }
    }
    generateMechSdkFiles(true);
    string sdkD = readText(buildPath(workDir, "mech_build", "mech_sdk.d"));
    assertSelfTest(sdkD.indexOf("ax1_pos") >= 0 && sdkD.indexOf("ax2_in_pos") >= 0 &&
        sdkD.indexOf("ax3_pos") >= 0 && sdkD.indexOf("ax4_cmd_trig") >= 0,
        "Generated mech_sdk.d omitted P1-AXIS-4CH ax1..ax4 cyclic tags!");

    // 11b. Multi-Chunk Plane 2 ML_OP_CONFIGURE (224 items > 146) across ax1..ax4 + Fleet Snapshot V2 Parity
    atomicStore(cfgPktCount, 0U);
    atomicStore(cfgItemsApplied, 0U);

    enum ushort AX1_BASE = PHYS_PARAM_CNT;
    enum ushort AX2_BASE = cast(ushort)(PHYS_PARAM_CNT + AXIS_PARAM_PER);
    enum ushort AX4_BASE = cast(ushort)(PHYS_PARAM_CNT + 3 * AXIS_PARAM_PER);

    double[ushort] axCfg;
    // Axis 1: HSC Slot 1 Ch 1, PWM Slot 3 Ch 1, DO DIR Slot 5 Ch 1
    axCfg[cast(ushort)(AX1_BASE + 0)]  = 1.0;     // ax1_enable = 1
    axCfg[cast(ushort)(AX1_BASE + 1)]  = 1.0;     // ax1_hsc_slot = 1
    axCfg[cast(ushort)(AX1_BASE + 2)]  = 1.0;     // ax1_hsc_ch = 1
    axCfg[cast(ushort)(AX1_BASE + 5)]  = 3.0;     // ax1_pwm_slot = 3
    axCfg[cast(ushort)(AX1_BASE + 6)]  = 1.0;     // ax1_pwm_ch = 1
    axCfg[cast(ushort)(AX1_BASE + 7)]  = 16000.0; // ax1_pwm_hz = 16000
    axCfg[cast(ushort)(AX1_BASE + 8)]  = 1.0;     // ax1_dir_mode = 1 (DO_Pin)
    axCfg[cast(ushort)(AX1_BASE + 9)]  = 5.0;     // ax1_dir_slot = 5
    axCfg[cast(ushort)(AX1_BASE + 10)] = 1.0;     // ax1_dir_ch = 1
    axCfg[cast(ushort)(AX1_BASE + 21)] = 500.0;   // ax1_steps_per_unit = 500.0
    axCfg[cast(ushort)(AX1_BASE + 23)] = 0.0;     // ax1_soft_min = 0.0
    axCfg[cast(ushort)(AX1_BASE + 24)] = 48.0;    // ax1_soft_max = 48.0
    axCfg[cast(ushort)(AX1_BASE + 25)] = 1.0;     // ax1_require_home = 1
    axCfg[cast(ushort)(AX1_BASE + 32)] = 0.02;    // ax1_deadband = 0.02

    // Axis 2: HSC Slot 1 Ch 2, PWM Slot 3 Ch 2, Native 0x06 PWM_Slice_DIR on Slot 3 Ch 3
    axCfg[cast(ushort)(AX2_BASE + 0)]  = 1.0;     // ax2_enable = 1
    axCfg[cast(ushort)(AX2_BASE + 1)]  = 1.0;     // ax2_hsc_slot = 1
    axCfg[cast(ushort)(AX2_BASE + 2)]  = 2.0;     // ax2_hsc_ch = 2
    axCfg[cast(ushort)(AX2_BASE + 5)]  = 3.0;     // ax2_pwm_slot = 3
    axCfg[cast(ushort)(AX2_BASE + 6)]  = 2.0;     // ax2_pwm_ch = 2
    axCfg[cast(ushort)(AX2_BASE + 8)]  = 2.0;     // ax2_dir_mode = 2 (PWM_Slice_DIR 0x06)
    axCfg[cast(ushort)(AX2_BASE + 9)]  = 3.0;     // ax2_dir_slot = 3
    axCfg[cast(ushort)(AX2_BASE + 10)] = 3.0;     // ax2_dir_ch = 3
    axCfg[cast(ushort)(AX2_BASE + 21)] = 600.0;   // ax2_steps_per_unit = 600.0
    axCfg[cast(ushort)(AX2_BASE + 23)] = 0.0;     // ax2_soft_min = 0.0
    axCfg[cast(ushort)(AX2_BASE + 24)] = 60.0;    // ax2_soft_max = 60.0
    axCfg[cast(ushort)(AX2_BASE + 25)] = 1.0;     // ax2_require_home = 1
    axCfg[cast(ushort)(AX2_BASE + 32)] = 0.02;    // ax2_deadband = 0.02

    // Axis 4 (2nd P1-02HSC Slot 2 Ch 2, PWM Slot 3 Ch 4): persist scale while disabled
    axCfg[cast(ushort)(AX4_BASE + 21)] = 800.0;   // ax4_steps_per_unit = 800.0

    assertSelfTest(configureMechLinkParams(axDb, AXIS_UID_HEX, axCfg, false, err),
        "configureMechLinkParams(Axes 1,2,4) failed: " ~ err);
    assertSelfTest(atomicLoad(cfgPktCount) >= 2U && atomicLoad(cfgItemsApplied) == 224U,
        format("Expected multi-chunk ML_OP_CONFIGURE (>=2 packets, 224 items), got pkts=%u items=%u",
               atomicLoad(cfgPktCount), atomicLoad(cfgItemsApplied)));
    synchronized (mockMtx) {
        assertSelfTest(cast(int)mockParamVals[AX2_BASE + 8] == 2 &&
            fabs(mockParamVals[AX1_BASE + 21] - 500.0) < 1e-4 &&
            fabs(mockParamVals[AX4_BASE + 21] - 800.0) < 1e-4 &&
            cast(int)mockParamVals[AX4_BASE + 1] == 2 &&
            cast(int)mockParamVals[AX4_BASE + 2] == 2,
            "Plane 2 P1-AXIS-4CH parameter round-trip values did not match on mock P1AM!");
    }

    JSONValue fleetSnap = exportFleetSnapshotJson();
    assertSelfTest("mechlink_nodes" in fleetSnap && fleetSnap["mechlink_nodes"].array.length == 1 &&
        fleetSnap["mechlink_nodes"].array[0]["overrides_json"].str.indexOf("800") >= 0,
        "exportFleetSnapshotJson omitted P1-AXIS-4CH overrides_json!");
    JSONValue depRes = deployFleetSnapshotJson(fleetSnap, true);
    assertSelfTest(depRes["ok"].type == JSONType.true_,
        "deployFleetSnapshotJson(preserve_hardware=true) failed on Axis snapshot: " ~ depRes.toString());

    for (int cyc = 0; cyc < 5; cyc++) {
        mechLinkCyclicScan();
        Thread.sleep(dur!"msecs"(4));
    }

    // 11b-2. Cross-Axis Pin-Conflict Latch -> Both Conflicting Enabled Axes Report FAULT_CONFIG (11) & PWM 0.0%
    {
        double[ushort] conflictCfg;
        conflictCfg[cast(ushort)(AX2_BASE + 6)] = 1.0; // ax2_pwm_ch = 1 -> collides with enabled ax1_pwm (Slot 3 Ch 1)!
        assertSelfTest(configureMechLinkParams(axDb, AXIS_UID_HEX, conflictCfg, false, err),
            "configureMechLinkParams(conflictCfg) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 11 &&
            mech_gvl_get_bool("P1AM_RACK.ax1_fault") == 1 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_duty")) < 1e-6 &&
            mech_gvl_get_int("P1AM_RACK.ax2_state") == 11 &&
            mech_gvl_get_bool("P1AM_RACK.ax2_fault") == 1 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax2_duty")) < 1e-6,
            format("Cross-axis PWM pin conflict did not latch FAULT_CONFIG (11) on both ax1 (%d) and ax2 (%d)!",
                   mech_gvl_get_int("P1AM_RACK.ax1_state"), mech_gvl_get_int("P1AM_RACK.ax2_state")));

        // Restore non-overlapping ax2_pwm_ch = 2 -> both axes recover cleanly to IDLE (1)
        double[ushort] resolveCfg;
        resolveCfg[cast(ushort)(AX2_BASE + 6)] = 2.0;
        assertSelfTest(configureMechLinkParams(axDb, AXIS_UID_HEX, resolveCfg, false, err),
            "configureMechLinkParams(resolveCfg) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 1 &&
            mech_gvl_get_bool("P1AM_RACK.ax1_fault") == 0 &&
            mech_gvl_get_int("P1AM_RACK.ax2_state") == 1 &&
            mech_gvl_get_bool("P1AM_RACK.ax2_fault") == 0,
            "Clearing cross-axis PWM conflict did not recover ax1 & ax2 from FAULT_CONFIG (11) to IDLE (1)!");
    }

    // 11c. RBAC + Unhomed Block + Dual-Axis (ax1 & ax2) Closed-Loop Moves + Process Mapper Interlock
    {
        ApiKeyRecord kRo;  kRo.id = 21;  kRo.name = "ax_ro";  kRo.key_token = AX_RO_KEY;  kRo.role = "READONLY";
        ApiKeyRecord kOp;  kOp.id = 22;  kOp.name = "ax_op";  kOp.key_token = AX_OP_KEY;  kRo.role = "READONLY";
        ApiKeyRecord kEng; kEng.id = 23; kEng.name = "ax_eng"; kEng.key_token = AX_ENG_KEY; kEng.role = "ENGINEER";
        kOp.role = "OPERATOR";
        synchronized (ensureAuthMutex()) {
            g_api_keys ~= [kRo, kOp, kEng];
        }
    }

    static HttpRequest makeAxReq(string path, string tok, string bodyJson) {
        HttpRequest r;
        r.method = "POST";
        r.path = path;
        r.clientIp = "192.0.2.88";
        r.headers["host"] = "127.0.0.1:12000";
        r.headers["origin"] = "http://127.0.0.1:12000";
        r.headers["x-mech-token"] = tok;
        r.bodyStr = bodyJson;
        r.rawBody = cast(ubyte[])bodyJson.dup;
        return r;
    }

    // READONLY rejected on /api/mechlink/rpc; OPERATOR rejected on /api/mechlink/configure & reinit_backplane
    {
        auto roRpc = makeAxReq("/api/mechlink/rpc", AX_RO_KEY,
            format(`{"uid_hex":"%s","rpc_name":"axis_zero_here","args":[1,0,0,0]}`, AXIS_UID_HEX));
        auto roResp = handleMainRequest(roRpc, false);
        assertSelfTest(roResp.status == 403 && (cast(string)roResp.bodyBytes).indexOf("Insufficient API key role") >= 0,
            "READONLY token must be rejected (403 Insufficient API key role) on /api/mechlink/rpc!");

        auto opCfg = makeAxReq("/api/mechlink/configure", AX_OP_KEY,
            format(`{"uid_hex":"%s","params":{"44":0}}`, AXIS_UID_HEX));
        auto opCfgResp = handleMainRequest(opCfg, false);
        assertSelfTest(opCfgResp.status == 403 && (cast(string)opCfgResp.bodyBytes).indexOf("Insufficient API key role") >= 0,
            "OPERATOR token must be rejected (403 Insufficient API key role) on /api/mechlink/configure!");

        auto opReinit = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
            format(`{"uid_hex":"%s","rpc_id":1,"args":[]}`, AXIS_UID_HEX));
        auto opReinitResp = handleMainRequest(opReinit, false);
        assertSelfTest(opReinitResp.status == 403 && (cast(string)opReinitResp.bodyBytes).indexOf("Insufficient API key role") >= 0,
            "OPERATOR token must be rejected (403 Insufficient API key role) on rpc_id=1 (reinit_backplane)!");
    }

    // Unhomed move_to MUST be blocked while ax1_require_home == 1 and ax1_homed == false
    {
        auto opMoveUnhomed = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
            format(`{"uid_hex":"%s","rpc_name":"axis_move_to","args":[1,12.5,60,0]}`, AXIS_UID_HEX));
        auto respUnhomed = handleMainRequest(opMoveUnhomed, false);
        string unhomedBody = cast(string)respUnhomed.bodyBytes;
        assertSelfTest(respUnhomed.status == 400 && unhomedBody.indexOf("homed") >= 0,
            "Unhomed axis_move_to was not rejected with 400: " ~ unhomedBody);
        assertSelfTest(!evaluateGlobalConditionExpr("g.p1am_rack.ax1_in_pos == true && g.p1am_rack.ax2_in_pos == true"),
            "Process Mapper dual-axis interlock evaluated true before homing/move!");
    }

    // OPERATOR invokes axis_zero_here on both Axis 1 & Axis 2 -> marks both HOMED
    {
        foreach (axN; [1, 2]) {
            auto opZero = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
                format(`{"uid_hex":"%s","rpc_name":"axis_zero_here","args":[%d,0.0,0,0]}`, AXIS_UID_HEX, axN));
            auto respZero = handleMainRequest(opZero, false);
            assertSelfTest(respZero.status == 200,
                format("OPERATOR axis_zero_here(ax=%d) failed: %s", axN, cast(string)respZero.bodyBytes));
        }
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_bool("P1AM_RACK.ax1_homed") == 1 &&
            mech_gvl_get_bool("P1AM_RACK.ax2_homed") == 1 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_pos")) < 1e-4 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax2_pos")) < 1e-4,
            "axis_zero_here did not set P1AM_RACK.ax1_homed/ax2_homed == true & pos == 0.0");
    }

    // Soft-limit violation (> 48.0 on Axis 1) MUST be rejected
    {
        auto opSoftLim = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
            format(`{"uid_hex":"%s","rpc_name":"axis_move_to","args":[1,62.0,60,0]}`, AXIS_UID_HEX));
        auto respSoft = handleMainRequest(opSoftLim, false);
        string softBody = cast(string)respSoft.bodyBytes;
        assertSelfTest(respSoft.status == 400 && softBody.indexOf("soft") >= 0,
            "Out-of-bounds axis_move_to(62.0 > 48.0) was not rejected: " ~ softBody);
    }

    // Simultaneous 2-Axis Closed-Loop Moves: Axis 1 -> 12.5 & Axis 2 -> 24.0 -> converge to IN_POS & unlock Process Mapper!
    {
        auto opMoveAx1 = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
            format(`{"uid_hex":"%s","rpc_name":"axis_move_to","args":[1,12.5,65.0,0]}`, AXIS_UID_HEX));
        auto respMove1 = handleMainRequest(opMoveAx1, false);
        assertSelfTest(respMove1.status == 200, "Valid OPERATOR axis_move_to(ax1 -> 12.5) failed: " ~ cast(string)respMove1.bodyBytes);

        auto opMoveAx2 = makeAxReq("/api/mechlink/rpc", AX_OP_KEY,
            format(`{"uid_hex":"%s","rpc_name":"axis_move_to","args":[2,24.0,70.0,0]}`, AXIS_UID_HEX));
        auto respMove2 = handleMainRequest(opMoveAx2, false);
        assertSelfTest(respMove2.status == 200, "Valid OPERATOR axis_move_to(ax2 -> 24.0) failed: " ~ cast(string)respMove2.bodyBytes);

        bool bothInPos = false;
        for (int step = 0; step < 20; step++) {
            mechLinkCyclicScan();
            if (mech_gvl_get_bool("P1AM_RACK.ax1_in_pos") == 1 &&
                mech_gvl_get_bool("P1AM_RACK.ax2_in_pos") == 1 &&
                fabs(mech_gvl_get_float("P1AM_RACK.ax1_pos") - 12.5) <= 0.02 &&
                fabs(mech_gvl_get_float("P1AM_RACK.ax2_pos") - 24.0) <= 0.02) {
                bothInPos = true;
                break;
            }
            Thread.sleep(dur!"msecs"(5));
        }
        assertSelfTest(bothInPos &&
            mech_gvl_get_int("P1AM_RACK.ax1_state") == 7 &&
            mech_gvl_get_int("P1AM_RACK.ax2_state") == 7 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_duty")) < 1e-4 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax2_duty")) < 1e-4,
            "Axes 1 & 2 did not both converge to state=7 (IN_POS) at 12.500 & 24.000 with 0.0% PWM!");
        assertSelfTest(evaluateGlobalConditionExpr(
            "g.p1am_rack.ax1_in_pos == true && g.p1am_rack.ax2_in_pos == true && g.p1am_rack.ax1_fault == false && g.p1am_rack.ax2_fault == false && g.p1am_rack.ax2_pos >= 23.98"),
            "Dual-axis ax1_in_pos/ax2_in_pos failed to propagate to Process Mapper evaluateGlobalConditionExpr interlock!");
    }

    // @nogc Plane 3 cyclic command trigger (ax1_cmd_target = 20.0, ax1_cmd_trig = 1 MOVE_TO)
    {
        int tgtSlot  = getGlobalSlotIndexStrict("P1AM_RACK", "ax1_cmd_target");
        int trigSlot = getGlobalSlotIndexStrict("P1AM_RACK", "ax1_cmd_trig");
        mech_gvl_set_float_slot(tgtSlot, 20.0);
        mech_gvl_set_int_slot(trigSlot, 1);

        bool cyclicReached = false;
        for (int step = 0; step < 15; step++) {
            mechLinkCyclicScan();
            if (mech_gvl_get_bool("P1AM_RACK.ax1_in_pos") == 1 &&
                fabs(mech_gvl_get_float("P1AM_RACK.ax1_pos") - 20.0) <= 0.02) {
                cyclicReached = true;
                break;
            }
            Thread.sleep(dur!"msecs"(5));
        }
        assertSelfTest(cyclicReached, "Plane 3 cyclic ax1_cmd_target/ax1_cmd_trig failed to move Axis 1 to 20.0!");
        mech_gvl_set_int_slot(trigSlot, 0);
        mechLinkCyclicScan();
    }

    // 11d. axis_jog Bounded Pulse Auto-Expiry & Immediate axis_stop_clear
    {
        JSONValue jogResp;
        assertSelfTest(invokeMechLinkRpc(AXIS_UID_HEX, 6, [1.0, 30.0, 70.0, 0.0], jogResp, err),
            "invokeMechLinkRpc(axis_jog +30%, 70ms) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 8 &&
            mech_gvl_get_bool("P1AM_RACK.ax1_moving") == 1 &&
            mech_gvl_get_float("P1AM_RACK.ax1_duty") > 20.0,
            "axis_jog did not enter state=8 (JOG) with positive duty!");

        // Keep cyclic lease alive past 70ms without refreshing axis_jog -> must auto-expire to IDLE (0% PWM)
        for (int step = 0; step < 12; step++) {
            Thread.sleep(dur!"msecs"(10));
            mechLinkCyclicScan();
        }
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 1 &&
            mech_gvl_get_bool("P1AM_RACK.ax1_moving") == 0 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_duty")) < 1e-4,
            "axis_jog pulse did not auto-expire to IDLE (0.0% PWM) after duration_ms!");

        // Start 800ms jog and immediately halt via axis_stop_clear
        assertSelfTest(invokeMechLinkRpc(AXIS_UID_HEX, 6, [1.0, -40.0, 800.0, 0.0], jogResp, err),
            "invokeMechLinkRpc(axis_jog -40%, 800ms) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 8, "Expected state=8 during 800ms jog");

        JSONValue stopResp;
        assertSelfTest(invokeMechLinkRpc(AXIS_UID_HEX, 9, [1.0, 0.0, 0.0, 0.0], stopResp, err),
            "invokeMechLinkRpc(axis_stop_clear) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_int("P1AM_RACK.ax1_state") == 1 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_duty")) < 1e-4,
            "axis_stop_clear did not immediately zero PWM duty and return to IDLE!");
    }

    // 11e. 250ms Lease-Expiry Immediate Transition of Active Axes (ax1 & ax2) to SAFE_OFF (state=12, duty=0.0%)
    {
        JSONValue mvResp;
        assertSelfTest(invokeMechLinkRpc(AXIS_UID_HEX, 5, [1.0, 45.0, 75.0, 0.0], mvResp, err),
            "invokeMechLinkRpc(axis_move_to ax1 -> 45.0) failed: " ~ err);
        assertSelfTest(invokeMechLinkRpc(AXIS_UID_HEX, 5, [2.0, 55.0, 80.0, 0.0], mvResp, err),
            "invokeMechLinkRpc(axis_move_to ax2 -> 55.0) failed: " ~ err);
        mechLinkCyclicScan();
        assertSelfTest(mech_gvl_get_bool("P1AM_RACK.ax1_moving") == 1 &&
            mech_gvl_get_bool("P1AM_RACK.ax2_moving") == 1 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax1_duty")) > 10.0 &&
            fabs(mech_gvl_get_float("P1AM_RACK.ax2_duty")) > 10.0,
            "Axes 1 & 2 were not actively moving before 250ms lease-expiry test");

        // Halt ML_OP_CYCLE_OUT renewals for > 250ms
        Thread.sleep(dur!"msecs"(290));
        mechLinkMaintenanceTick(nowMonoMs());

        synchronized (mockMtx) {
            assertSelfTest(mockAxes[0].state == 12 && fabs(mockAxes[0].duty) < 1e-6 &&
                mockAxes[1].state == 12 && fabs(mockAxes[1].duty) < 1e-6 && !mockLeased,
                format("On-rack Axes 1 & 2 failed to enter SAFE_OFF (state=12, duty=0%%) on 250ms lease expiry (got ax1=%d/%.2f ax2=%d/%.2f)!",
                       mockAxes[0].state, mockAxes[0].duty, mockAxes[1].state, mockAxes[1].duty));
        }
        MechLinkDiagSnapshot diag;
        assertSelfTest(getMechLinkDiagnosticsByAlias("p1am_rack", diag) && diag.watchdog_state == "TRIPPED",
            "Host MechLink watchdog_state did not report TRIPPED after 250ms lease expiry: " ~ diag.watchdog_state);
        assertSelfTest(mech_gvl_get_bool("P1AM_RACK.safe_off_active") == 1,
            "Host P1AM_RACK.safe_off_active did not assert true on 250ms lease expiry!");
    }
}

private void testV1ReleaseHtmlEscapeAndRouteGuard(string workDir) {
    import std.string : indexOf;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex, renderCanvasWebHmiHtml;
    import hal.hal_serial_modbus : readDefaultRouteIfaces, isReservedOrWanOverlappingCidr;

    // 13a. :12001 Web HMI 5-Char HTML Escaping (<, >, &, ", ') Across All Widget Templates
    ensureWebappMutex();
    string prevTitle;
    JSONValue prevHmiCfg;
    synchronized (g_webapp_mutex) {
        prevTitle = g_webapp.title;
        g_webapp.title = `Portal <Tag> & "Double" 'Single'`;
    }
    synchronized (g_hmi_mutex) {
        prevHmiCfg = g_hmi_cfg;
        g_hmi_cfg = parseJSON(`{
            "id": 1,
            "title": "Canvas </script><!-- <Main & \"HMI\" '1'>",
            "base_w": 1024,
            "base_h": 600,
            "tabs": ["0: Ops <A&B> \"'"],
            "widgets": [
                {"id":"w1","type":"gui_status_readout","tab_index":0,"label":"Status <S&1> \"'","unit":"<u&1>","watch_global":"st_tag"},
                {"id":"w2","type":"gui_readout","tab_index":0,"label":"Readout <R&2> \"'","unit":"'deg'","sub_label_mode":"CUSTOM","sub_label_text":"Sub <2&'\" >"},
                {"id":"w3","type":"gui_toggle","tab_index":0,"label":"Toggle <T&3>","on_label":"ON <1&'\" >","off_label":"OFF <0&'\" >"},
                {"id":"w4","type":"gui_latch_btn","tab_index":0,"label":"Latch <L&4>","on_label":"ARM <&>","off_label":"SAFE <'>"},
                {"id":"w5","type":"gui_spinner","tab_index":0,"label":"Spinner <SP&5>","unit":"\"mm\""},
                {"id":"w6","type":"gui_slider","tab_index":0,"label":"Slider <SL&6>","unit":"'%'"},
                {"id":"w7","type":"gui_gauge","tab_index":0,"label":"Gauge <G&7>","unit":"<psi&'\" >","sub_label_mode":"CUSTOM","sub_label_text":"Dial <&>"},
                {"id":"w8","type":"gui_label","tab_index":0,"label":"Header <H&8> \"'"},
                {"id":"w9","type":"custom_commit_btn","tab_index":0,"label":"Commit <C&9> \"'","target_block":"blk_run"},
                {"id":"w10","type":"gui_dropdown_box","tab_index":0,"label":"Mode <D&10>","options":["AUTO <1&'\" >","MAN </script>"]},
                {"id":"w11","type":"custom_hoa_switch","tab_index":0,"label":"HOA <11>","hand_label":"H<&>","off_label":"O<\">","auto_label":"A<'>"},
                {"id":"w12","type":"custom_alarm_banner","tab_index":0,"label":"Alm <12>","alarm_label":"! <&>","ok_label":"OK <'>","nominal_text":"Healthy <\"&'>"},
                {"id":"w13","type":"custom_tank_bar","tab_index":0,"label":"Tank <13>","unit":"L<&>","zones":[{"min":0,"max":50,"label":"Z<1&'\">","color":"#3fb950"}]},
                {"id":"w14","type":"gui_progress_bar","tab_index":0,"label":"Prog <14>","unit":"%<&>","sub_label_mode":"CUSTOM","sub_label_text":"P<'&\">"},
                {"id":"w15","type":"job_table","tab_index":0,"label":"Queue <15&'\">","unit":"in<&>"}
            ]
        }`);
    }
    scope(exit) {
        synchronized (g_webapp_mutex) { g_webapp.title = prevTitle; }
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
    }

    string html = renderCanvasWebHmiHtml();
    string expectedSafeTitle = "Portal &lt;Tag&gt; &amp; &quot;Double&quot; &#39;Single&#39;";
    assertSelfTest(html.indexOf("<title>" ~ expectedSafeTitle ~ "</title>") >= 0 &&
        html.indexOf(`<span id="hmi-title">` ~ expectedSafeTitle ~ `</span>`) >= 0,
        "Suite 13: server-rendered <title> / #hmi-title failed 5-char HTML escaping");

    // Inline script breakout protection for </script> and <!--
    assertSelfTest(html.indexOf(`<\/script><\!--`) >= 0 && html.indexOf("</script><!--") < 0,
        "Suite 13: inline HMI_CFG JSON failed to escape </script> and <!-- sequences");

    // Verify client-side escHtml covers all 5 HTML special characters (&, <, >, ", ')
    assertSelfTest(
        html.indexOf(`.replace(/&/g, '&amp;')`) >= 0 &&
        html.indexOf(`.replace(/</g, '&lt;')`) >= 0 &&
        html.indexOf(`.replace(/>/g, '&gt;')`) >= 0 &&
        html.indexOf(`.replace(/"/g, '&quot;')`) >= 0 &&
        html.indexOf(`.replace(/'/g, '&#39;')`) >= 0,
        "Suite 13: client-side escHtml() missing one or more of (&, <, >, \", ') replacements");

    // Verify every widget renderer wraps interpolated labels, values, units, on/off labels, and subtitles with escHtml(...)
    string[] requiredEscapedPatterns = [
        "const safeLbl = escHtml(lbl);",
        "const safeDisp = escHtml(disp);",
        "const safeUnit = w.unit ? escHtml(w.unit) : '';",
        "escHtml(w.on_label || 'ON')",
        "escHtml(w.off_label || 'OFF')",
        "escHtml(faceLbl)",
        "escHtml(faceTitle)",
        "escHtml(sub)",
        "escHtml(tagTxt)",
        "escHtml(subLbl)",
        "escHtml(w.unit || '%')",
        "escHtml(sTxt || '--')",
        "escHtml(subTxt)",
        "escHtml(badgeTxt)",
        "escHtml(detailTxt)",
        "escHtml(sg.label)",
        "escHtml(opt)",
        "escHtml(qr.part_name)"
    ];
    foreach (pat; requiredEscapedPatterns) {
        assertSelfTest(html.indexOf(pat) >= 0,
            "Suite 13: missing required escHtml(...) widget wrapper pattern: " ~ pat);
    }

    string[] forbiddenRawPatterns = [
        "+ lbl +", "+ disp +", "+ sTxt +", "+ w.unit +",
        "+ subTxt +", "+ faceLbl +", "+ faceTitle +", "+ badgeTxt +", "+ detailTxt +"
    ];
    foreach (bad; forbiddenRawPatterns) {
        assertSelfTest(html.indexOf(bad) < 0,
            "Suite 13: found unescaped DOM concatenation in :12001 Web HMI: " ~ bad);
    }

    // 13b. Dynamic Default-Route Subnet Protection (RFC 5737 192.0.2.x & Non-Hardcoded LAN Detection)
    auto liveDefIfaces = readDefaultRouteIfaces();
    // Ensure readDefaultRouteIfaces succeeds cleanly on any Linux host (0 or more default routes)
    assertSelfTest(liveDefIfaces.length >= 0, "Suite 13: readDefaultRouteIfaces failed");

    string[] rfc5737Wan = ["192.0.2.25/24", "203.0.113.5/24"];
    assertSelfTest(isReservedOrWanOverlappingCidr("192.0.2.1/24", rfc5737Wan),
        "Suite 13: failed to block exact overlap with RFC 5737 192.0.2.0/24 default-route subnet");
    assertSelfTest(isReservedOrWanOverlappingCidr("192.0.2.192/26", rfc5737Wan),
        "Suite 13: failed to block /26 subnet inside RFC 5737 192.0.2.0/24 default-route subnet");
    assertSelfTest(isReservedOrWanOverlappingCidr("192.0.0.1/16", rfc5737Wan),
        "Suite 13: failed to block /16 supernet enveloping RFC 5737 192.0.2.0/24 default-route subnet");
    assertSelfTest(isReservedOrWanOverlappingCidr("203.0.113.200/24", rfc5737Wan),
        "Suite 13: failed to block RFC 5737 203.0.113.0/24 overlap");

    // Prove arbitrary subnets (RFC 5737 TEST-NET-2 198.51.100.0/24) are dynamically governed by activeWanCidrs rather than hardcoded:
    assertSelfTest(!isReservedOrWanOverlappingCidr("198.51.100.50/24", rfc5737Wan),
        "Suite 13: 198.51.100.0/24 was blocked even when absent from activeWanCidrs!");
    assertSelfTest(isReservedOrWanOverlappingCidr("198.51.100.50/24", ["198.51.100.10/24"]),
        "Suite 13: 198.51.100.0/24 was not blocked when present in activeWanCidrs!");

    // Dedicated fieldbus subnets allowed; mech0 (10.77.0.0/24) and loopback (127.0.0.0/8) always reserved
    assertSelfTest(!isReservedOrWanOverlappingCidr("192.168.77.1/24", rfc5737Wan) &&
        !isReservedOrWanOverlappingCidr("192.168.78.1/24", rfc5737Wan),
        "Suite 13: isolated fieldbus CIDR 192.168.77/78.1/24 should be permitted");
    assertSelfTest(isReservedOrWanOverlappingCidr("10.77.0.1/24", rfc5737Wan) &&
        isReservedOrWanOverlappingCidr("127.0.0.1/8", rfc5737Wan),
        "Suite 13: reserved mech0 (10.77.0.0/24) or loopback (127.0.0.0/8) was not blocked");
}

private void testBulkGlobalDeleteAndDeviceCleanup(string workDir) {
    import core.atomic : MemoryOrder;
    import std.math : fabs;
    import std.string : indexOf;
    import runtime.sdk_codegen : g_sdk_schema_sig;
    import runtime.so_compiler : g_sdk_schema_gen;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;

    string dbPath = buildPath(workDir, "cartridge_bulk_delete.sqlite");
    sqlite3* bdDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &bdDb) == SQLITE_OK && bdDb !is null,
        "Suite 14: sqlite3_open failed on cartridge_bulk_delete.sqlite");
    initSchemaOnDb(bdDb);

    string shmPath = buildPath(workDir, "shm_gvl_bulk_delete_selftest");
    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0, "Suite 14: failed to open shm_gvl_bulk_delete_selftest");
    fchmod(shmFd, octal!600);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 14: ftruncate failed");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "Suite 14: mmap failed");

    auto prevShm        = g_mech_shm;
    auto prevDb         = g_db;
    string prevCartPath = g_active_cartridge_path;
    bool prevHttpInit   = g_http_state_initialized;
    auto prevUsers      = g_users.dup;
    auto prevSessions   = g_sessions.dup;
    auto prevKeys       = g_api_keys.dup;
    string prevLocalTok = g_local_api_token;
    string prevMgrTok   = g_manager_token;
    string prevUuid     = g_node_uuid;
    auto prevDevices    = g_devices.dup;
    auto prevFams       = g_families.dup;
    auto prevWatchers   = g_watchers.dup;
    auto prevHmiCfg     = g_hmi_cfg;
    uint prevSdkGen     = g_sdk_schema_gen;
    string prevSdkSig   = g_sdk_schema_sig;

    g_mech_shm = cast(MechShmLayout*)mapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.num_globals = 0;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();

    g_db                     = bdDb;
    g_active_cartridge_path  = dbPath;
    g_http_state_initialized = true;

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        g_users                  = prevUsers;
        g_sessions               = prevSessions;
        g_api_keys               = prevKeys;
        g_local_api_token        = prevLocalTok;
        g_manager_token          = prevMgrTok;
        g_node_uuid              = prevUuid;
        g_http_state_initialized = prevHttpInit;
        g_devices                = prevDevices;
        g_families               = prevFams;
        g_watchers               = prevWatchers;
        if (g_hmi_mutex !is null) {
            synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        } else {
            g_hmi_cfg = prevHmiCfg;
        }
        g_sdk_schema_gen         = prevSdkGen;
        g_sdk_schema_sig         = prevSdkSig;
        g_mech_shm               = prevShm;
        g_db                     = prevDb;
        g_active_cartridge_path  = prevCartPath;
        if (bdDb !is null) sqlite3_close(bdDb);
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    synchronized (g_db_mutex) {
        ensureLocalApiToken(bdDb);
        ensureNodeFleetIdentity(bdDb);
    }
    hydrateFromActiveDb(true);

    enum string BD_RO_KEY  = "bd_readonly_apikey_0123456789abcdef0123456";
    enum string BD_OP_KEY  = "bd_operator_apikey_0123456789abcdef0123456";
    enum string BD_ENG_KEY = "bd_engineer_apikey_0123456789abcdef0123456";
    {
        ApiKeyRecord kRo;  kRo.id = 41;  kRo.name = "bd_ro";  kRo.key_token = BD_RO_KEY;  kRo.role = "READONLY";
        ApiKeyRecord kOp;  kOp.id = 42;  kOp.name = "bd_op";  kRo.key_token = BD_OP_KEY;  kOp.role = "OPERATOR";
        ApiKeyRecord kEng; kEng.id = 43; kEng.name = "bd_eng"; kEng.key_token = BD_ENG_KEY; kEng.role = "ENGINEER";
        synchronized (ensureAuthMutex()) {
            g_api_keys ~= [kRo, kOp, kEng];
        }
    }

    static HttpResponse sendBdReq(string path, string tok, string bodyJson, string originHdr = "http://127.0.0.1:12000", string methodStr = "POST") {
        HttpRequest r;
        r.method = methodStr;
        r.path = path;
        r.clientIp = "192.0.2.77"; // RFC 5737 TEST-NET-1 non-loopback peer
        r.headers["host"] = "127.0.0.1:12000";
        if (originHdr.length > 0) r.headers["origin"] = originHdr;
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        r.bodyStr = bodyJson;
        r.rawBody = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(r, false);
    }

    // Seed first 15 prefixed globals BEFORE surviving globals, and 15 AFTER surviving globals,
    // so slot compaction shifts all surviving globals across slot boundaries!
    auto seedGlobalHelper = (string fam, string name, string vt, string val, string scopeStr) {
        JSONValue gp = parseJSON("{}");
        gp["name"] = JSONValue(name);
        gp["family"] = JSONValue(fam);
        gp["var_type"] = JSONValue(vt);
        gp["value_str"] = JSONValue(val);
        gp["initial_value"] = JSONValue(val);
        gp["persistent"] = JSONValue(1);
        gp["access_scope"] = JSONValue(scopeStr);
        bool sc;
        string oN, fN;
        string err = applyGlobalSaveRequest(gp, sc, oN, fN);
        assertSelfTest(err.length == 0, "Suite 14: failed to seed global " ~ fam ~ "." ~ name ~ ": " ~ err);
    };

    for (int i = 1; i <= 15; i++) {
        seedGlobalHelper("BENCH_RACK", format("ch_%02d", i), "float", format("%d.5", i), "read_only");
    }

    // Surviving active globals (placed in the middle of the slot array so compaction shifts them down by 15 slots)
    seedGlobalHelper("HVAC", "supply_temp_f", "float", "68.25", "read_write");
    seedGlobalHelper("HVAC", "stale_sensor",  "float", "14.5",  "private");
    seedGlobalHelper("HVAC", "forced_sp",     "float", "70.0",  "read_write");
    seedGlobalHelper("GENERAL", "batch_count",  "int", "4201",  "private");
    seedGlobalHelper("GENERAL", "recipe_label", "str", "CLEAN_ROOM_V1", "private");

    for (int i = 16; i <= 30; i++) {
        seedGlobalHelper("BENCH_RACK", format("ch_%02d", i), "int", to!string(i * 10), "read_only");
    }

    // Set live SHM values, custom quality flags, and TwinCAT force on surviving globals
    mech_gvl_set_float("HVAC.supply_temp_f", 68.25);
    int staleSlotBefore = getGlobalSlotIndexStrict("HVAC", "stale_sensor");
    assertSelfTest(staleSlotBefore >= 0, "Suite 14: missing HVAC.stale_sensor");
    mech_gvl_set_float_slot_with_quality(staleSlotBefore, 14.5, GVL_QUALITY_STALE);
    assertSelfTest(setGlobalForceState("HVAC.forced_sp", true, "79.5", true),
        "Suite 14: failed to force HVAC.forced_sp");
    mech_gvl_set_int("GENERAL.batch_count", 4201);
    mech_gvl_set_str("GENERAL.recipe_label", "CLEAN_ROOM_V1");

    // Seed watchers: one targeting BENCH_RACK.ch_05 (must be purged), one targeting HVAC.supply_temp_f (must survive)
    {
        auto wResp1 = sendBdReq("/api/watcher/save", BD_ENG_KEY,
            `{"id":9001,"name":"watch_bench_05","var_name":"g.bench_rack.ch_05","condition":"ON_CHANGE","threshold":"0","target_block":"noop_blk","enabled":true}`);
        assertSelfTest(wResp1.status == 200, "Suite 14: failed to seed watch_bench_05");
        auto wResp2 = sendBdReq("/api/watcher/save", BD_ENG_KEY,
            `{"id":9002,"name":"watch_hvac_temp","var_name":"g.hvac.supply_temp_f","condition":"ABOVE_THRESHOLD","threshold":"80","target_block":"noop_blk","enabled":true}`);
        assertSelfTest(wResp2.status == 200, "Suite 14: failed to seed watch_hvac_temp");
    }

    // Seed HMI widget bound to BENCH_RACK.ch_02 to verify bound_warnings preview
    if (g_hmi_mutex !is null) {
        synchronized (g_hmi_mutex) {
            g_hmi_cfg = parseJSON(`{"tabs":["Main"],"widgets":[{"id":"w_bench_2","label":"Bench Ch2 Readout","type":"gui_readout","bind_global":"g.bench_rack.ch_02"}]}`);
        }
    }

    // Build target array of all 30 BENCH_RACK globals + 2 reserved system globals (sys_cpu_pct, loop_ticks)
    string[] reqNames;
    for (int i = 1; i <= 30; i++) {
        reqNames ~= format("BENCH_RACK.ch_%02d", i);
    }
    reqNames ~= "GENERAL.sys_cpu_pct";
    reqNames ~= "loop_ticks";
    JSONValue bulkBodyObj = parseJSON("{}");
    JSONValue[] namesJson;
    foreach (rn; reqNames) namesJson ~= JSONValue(rn);
    bulkBodyObj["names"] = JSONValue(namesJson);
    string bulkBodyStr = bulkBodyObj.toString();

    uint countBefore = g_mech_shm.header.num_globals;

    // 14a. Verify unauthenticated, cross-origin CSRF, READONLY viewer, and OPERATOR requests are rejected cleanly
    {
        auto unauthResp = sendBdReq("/api/globals/bulk_delete", "", bulkBodyStr);
        assertSelfTest(unauthResp.status == 401 || unauthResp.status == 403,
            format("Suite 14: expected 401/403 for unauthenticated bulk_delete, got %d", unauthResp.status));

        auto csrfResp = sendBdReq("/api/globals/bulk_delete", "", bulkBodyStr, "https://untrusted.example");
        assertSelfTest(csrfResp.status == 403,
            format("Suite 14: expected 403 for cross-origin CSRF bulk_delete, got %d", csrfResp.status));

        auto viewerResp = sendBdReq("/api/globals/bulk_delete", BD_RO_KEY, bulkBodyStr);
        assertSelfTest(viewerResp.status == 403,
            format("Suite 14: expected 403 for READONLY viewer bulk_delete, got %d", viewerResp.status));

        auto opResp = sendBdReq("/api/globals/bulk_delete", BD_OP_KEY, bulkBodyStr);
        assertSelfTest(opResp.status == 403,
            format("Suite 14: expected 403 for OPERATOR bulk_delete, got %d", opResp.status));

        assertSelfTest(g_mech_shm.header.num_globals == countBefore &&
            getGlobalSlotIndexStrict("BENCH_RACK", "ch_01") >= 0 &&
            getGlobalSlotIndexStrict("BENCH_RACK", "ch_30") >= 0,
            "Suite 14: rejected auth/RBAC requests mutated GVL slots!");
    }

    // 14b. Verify preview mode reports target_count=30, reserved skips, and HMI bound_warnings without deleting
    {
        JSONValue prevPayload = parseJSON(bulkBodyStr);
        prevPayload["preview"] = JSONValue(true);
        auto prevResp = sendBdReq("/api/globals/bulk_delete", BD_ENG_KEY, prevPayload.toString());
        assertSelfTest(prevResp.status == 200, "Suite 14: preview bulk_delete failed");
        auto pj = parseJSON(cast(string)prevResp.bodyBytes);
        assertSelfTest(pj["ok"].type == JSONType.true_ &&
            pj["target_count"].integer == 30 &&
            pj["deleted_count"].integer == 0 &&
            pj["skipped"].array.length == 2 &&
            pj["bound_warnings"].array.length == 1 &&
            pj["bound_warnings"].array[0].str.indexOf("ch_02") >= 0,
            "Suite 14: preview response mismatch: " ~ (cast(string)prevResp.bodyBytes));
        assertSelfTest(g_mech_shm.header.num_globals == countBefore,
            "Suite 14: preview mode mutated num_globals!");
    }

    // 14c. Execute atomic bulk delete of all 30 BENCH_RACK globals in a single transaction + single SHM compaction pass
    uint genBeforeBulk = g_mech_shm.header.schema_gen;
    auto delResp = sendBdReq("/api/globals/bulk_delete", BD_ENG_KEY, bulkBodyStr);
    assertSelfTest(delResp.status == 200, "Suite 14: ENGINEER bulk_delete returned non-200: " ~ (cast(string)delResp.bodyBytes));
    auto dj = parseJSON(cast(string)delResp.bodyBytes);
    assertSelfTest(dj["ok"].type == JSONType.true_ &&
        dj["deleted_count"].integer == 30 &&
        dj["skipped"].array.length == 2,
        "Suite 14: unexpected bulk_delete result: " ~ (cast(string)delResp.bodyBytes));

    assertSelfTest(g_mech_shm.header.num_globals == countBefore - 30,
        format("Suite 14: expected num_globals=%u after deleting 30 tags, got %u", countBefore - 30, g_mech_shm.header.num_globals));
    assertSelfTest(g_mech_shm.header.schema_gen == genBeforeBulk + 1,
        format("Suite 14: expected single schema_gen increment (%u -> %u), got %u", genBeforeBulk, genBeforeBulk + 1, g_mech_shm.header.schema_gen));

    // Verify all 30 BENCH_RACK globals are gone from SHM, SQLite sys_globals, sys_watchers, and fleet exposed_globals
    for (int i = 1; i <= 30; i++) {
        assertSelfTest(getGlobalSlotIndexStrict("BENCH_RACK", format("ch_%02d", i)) < 0,
            format("Suite 14: BENCH_RACK.ch_%02d remained in /dev/shm/mech_gvl!", i));
    }
    synchronized (g_db_mutex) {
        sqlite3_stmt* stCnt = null;
        long remBenchDb = -1;
        if (sqlite3_prepare_v2(bdDb, "SELECT COUNT(*) FROM sys_globals WHERE upper(family)='BENCH_RACK';", -1, &stCnt, null) == SQLITE_OK) {
            if (sqlite3_step(stCnt) == SQLITE_ROW) remBenchDb = sqlite3_column_int64(stCnt, 0);
            sqlite3_finalize(stCnt);
        }
        assertSelfTest(remBenchDb == 0, format("Suite 14: %d BENCH_RACK rows remained in sys_globals!", remBenchDb));

        long remWatchBench = -1, remWatchHvac = -1;
        if (sqlite3_prepare_v2(bdDb, "SELECT COUNT(*) FROM sys_watchers WHERE name='watch_bench_05';", -1, &stCnt, null) == SQLITE_OK) {
            if (sqlite3_step(stCnt) == SQLITE_ROW) remWatchBench = sqlite3_column_int64(stCnt, 0);
            sqlite3_finalize(stCnt);
        }
        if (sqlite3_prepare_v2(bdDb, "SELECT COUNT(*) FROM sys_watchers WHERE name='watch_hvac_temp';", -1, &stCnt, null) == SQLITE_OK) {
            if (sqlite3_step(stCnt) == SQLITE_ROW) remWatchHvac = sqlite3_column_int64(stCnt, 0);
            sqlite3_finalize(stCnt);
        }
        assertSelfTest(remWatchBench == 0 && remWatchHvac == 1,
            "Suite 14: watcher cleanup mismatch after bulk_delete");
    }
    {
        auto fleetResp = sendBdReq("/api/fleet/status", g_local_api_token, "", "", "GET");
        assertSelfTest(fleetResp.status == 200, "Suite 14: GET /api/fleet/status failed");
        auto fleetJson = parseJSON(cast(string)fleetResp.bodyBytes);
        foreach (eg; fleetJson["exposed_globals"].array) {
            assertSelfTest(eg["family"].str != "BENCH_RACK",
                "Suite 14: deleted BENCH_RACK global leaked into exposed_globals!");
        }
    }

    // Verify reserved system globals and all surviving globals retained exact live SHM values, seqlock state, quality, and forces
    assertSelfTest(getGlobalSlotIndexStrict("GENERAL", "sys_cpu_pct") >= 0 &&
        getGlobalSlotIndexStrict("GENERAL", "loop_ticks") >= 0,
        "Suite 14: reserved system globals were not preserved!");

    int supIdx = getGlobalSlotIndexStrict("HVAC", "supply_temp_f");
    int stlIdx = getGlobalSlotIndexStrict("HVAC", "stale_sensor");
    int frcIdx = getGlobalSlotIndexStrict("HVAC", "forced_sp");
    int batIdx = getGlobalSlotIndexStrict("GENERAL", "batch_count");
    int recIdx = getGlobalSlotIndexStrict("GENERAL", "recipe_label");
    assertSelfTest(supIdx >= 0 && stlIdx >= 0 && frcIdx >= 0 && batIdx >= 0 && recIdx >= 0,
        "Suite 14: one or more surviving globals missing after compaction!");

    foreach (sIdx; [supIdx, stlIdx, frcIdx, batIdx, recIdx]) {
        uint seqNow = atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[sIdx].seq);
        ubyte wlNow = atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[sIdx].write_lock);
        assertSelfTest((seqNow & 1U) == 0 && wlNow == 0,
            format("Suite 14: corrupted seqlock (seq=%u, write_lock=%u) on compacted slot %d", seqNow, wlNow, sIdx));
    }

    assertSelfTest(fabs(mech_gvl_get_float("HVAC.supply_temp_f") - 68.25) < 1e-6 &&
        g_mech_shm.globals[supIdx].quality == GVL_QUALITY_GOOD,
        "Suite 14: HVAC.supply_temp_f value or GOOD quality lost after compaction!");
    assertSelfTest(fabs(mech_gvl_get_float("HVAC.stale_sensor") - 14.5) < 1e-6 &&
        g_mech_shm.globals[stlIdx].quality == GVL_QUALITY_STALE,
        "Suite 14: HVAC.stale_sensor value or STALE quality lost after compaction!");
    assertSelfTest(mech_gvl_get_int("GENERAL.batch_count") == 4201,
        "Suite 14: GENERAL.batch_count int value lost after compaction!");
    char[128] recBuf = 0;
    shmReadSlotStr(&g_mech_shm.globals[recIdx], recBuf.ptr, recBuf.length);
    assertSelfTest(fromStringz(recBuf.ptr) == "CLEAN_ROOM_V1",
        "Suite 14: GENERAL.recipe_label str value lost after compaction!");

    // Confirm TwinCAT force lock on HVAC.forced_sp survived slot shift and still blocks normal PLC writes
    assertSelfTest(atomicLoad!(MemoryOrder.acq)(g_mech_shm.globals[frcIdx].forced) == 1 &&
        getGlobalMetaSnapshot(frcIdx).forced &&
        fabs(mech_gvl_get_float("HVAC.forced_sp") - 79.5) < 1e-6,
        "Suite 14: forced flag or forced value (79.5) lost on HVAC.forced_sp!");
    mech_gvl_set_float("HVAC.forced_sp", 12.0);
    assertSelfTest(fabs(mech_gvl_get_float("HVAC.forced_sp") - 79.5) < 1e-6,
        "Suite 14: PLC write overwrote forced HVAC.forced_sp after compaction!");

    // 14d. Verify Device Removal Auto-Cleanup (delete_device_globals: true) purges <device_prefix>.* tags
    for (int i = 1; i <= 12; i++) {
        seedGlobalHelper("TEMP_RACK", format("s1_di%d", i), "bool", (i % 2 == 0) ? "true" : "false", "read_only");
    }
    synchronized (g_db_mutex) {
        execSql(bdDb, "INSERT OR REPLACE INTO sys_devices (name, protocol, address, port, description, last_status) VALUES ('temp_rack', 'MECHLINK', '192.168.77.25', 12077, 'Bench rack', 'OFFLINE');");
    }
    auto devDelResp = sendBdReq("/api/device/delete", BD_ENG_KEY,
        `{"name":"temp_rack","delete_device_globals":true}`);
    assertSelfTest(devDelResp.status == 200, "Suite 14: /api/device/delete failed");
    auto ddj = parseJSON(cast(string)devDelResp.bodyBytes);
    assertSelfTest(ddj["ok"].type == JSONType.true_ && ddj["deleted_globals_count"].integer == 12,
        "Suite 14: /api/device/delete did not purge all 12 TEMP_RACK globals: " ~ (cast(string)devDelResp.bodyBytes));
    assertSelfTest(getGlobalSlotIndexStrict("TEMP_RACK", "s1_di1") < 0 &&
        getGlobalSlotIndexStrict("TEMP_RACK", "s1_di12") < 0 &&
        fabs(mech_gvl_get_float("HVAC.supply_temp_f") - 68.25) < 1e-6,
        "Suite 14: TEMP_RACK globals remained or surviving HVAC globals were disturbed!");
}

private void testFhsStudioConfAndStarterCartridge(string workDir) {
    import core.sys.posix.sys.stat : chmod;
    import runtime.sdk_codegen : generateMechSdkFiles;
    import storage.schema_migrate : g_exec_root_override, g_workspace_root_cached, g_data_dir_override,
        g_starter_cartridge_path, g_active_cartridge_path, g_custom_cartridge_dir,
        parseStudioConfigFile, ensureStarterCartridgeIfMissing, initWorkspacePaths;

    // Verify Mech-ABI v3 binary contract invariants
    static assert(ShmHeader.sizeof == 1024);
    static assert(ShmVarSlot.sizeof == 360);
    static assert(MechShmLayout.sizeof == 1_637_632);

    string prevExecRoot = g_exec_root_override;
    string prevWsCache  = g_workspace_root_cached;
    string prevDataDir  = g_data_dir_override;
    string prevStarter  = g_starter_cartridge_path;
    string prevActiveDb = g_active_cartridge_path;
    string prevCustDir  = g_custom_cartridge_dir;
    string prevBuildDir = g_mech_build_dir;
    string prevShmPath  = g_shm_path_override;
    string prevHalCache = g_hal_cache_dir;

    string roExecDir    = buildPath(workDir, "ro_usr_lib_mech_studio");
    string varDataDir   = buildPath(workDir, "var_lib_mech_studio");
    string shmBuildDir  = buildPath(workDir, "shm_mech_build");
    string shmGvlPath   = buildPath(workDir, "shm_mech_gvl");
    string shareCartDir = buildPath(workDir, "usr_share_cartridges");
    string starterDb    = buildPath(shareCartDir, "studio-base.sqlite");
    string confFile     = buildPath(workDir, "studio.conf");

    mkdirRecurse(buildPath(roExecDir, "ui"));
    write(buildPath(roExecDir, "ui/index.html"), "<html></html>");
    mkdirRecurse(shareCartDir);
    chmod(roExecDir.toStringz(), octal!555); // Enforce strictly read-only /usr/lib/mech/mech-studio!

    scope(exit) {
        chmod(roExecDir.toStringz(), octal!755);
        g_exec_root_override     = prevExecRoot;
        g_workspace_root_cached  = prevWsCache;
        g_data_dir_override      = prevDataDir;
        g_starter_cartridge_path = prevStarter;
        g_active_cartridge_path  = prevActiveDb;
        g_custom_cartridge_dir   = prevCustDir;
        g_mech_build_dir         = prevBuildDir;
        g_shm_path_override      = prevShmPath;
        g_hal_cache_dir          = prevHalCache;
    }

    // Build a deterministic starter cartridge in shareCartDir
    {
        sqlite3* sdb = null;
        assertSelfTest(sqlite3_open(starterDb.toStringz(), &sdb) == SQLITE_OK && sdb !is null,
            "Failed to create starterDb");
        scope(exit) sqlite3_close(sdb);
        initSchemaOnDb(sdb);
        setSysKv(sdb, "cartridge_blueprint", "studio-base-v1.2.0");
    }

    write(confFile, format(
        "# FHS v1.2 studio.conf selftest\n" ~
        "MECH_EXEC_ROOT=%s\n" ~
        "MECH_DATA_DIR=%s\n" ~
        "MECH_BUILD_DIR=%s\n" ~
        "MECH_SHM_PATH=%s\n" ~
        "MECH_STARTER_CARTRIDGE=%s\n" ~
        "MECH_STUDIO_PORT=12100\n" ~
        "MECH_WEBAPP_PORT=12101\n" ~
        "MECH_MECHLINK_PORT=12177\n",
        roExecDir, varDataDir, shmBuildDir, shmGvlPath, starterDb
    ));

    ushort pMain = 12000, pWeb = 12001;
    int pMl = 12077;
    assertSelfTest(parseStudioConfigFile(confFile, pMain, pWeb, pMl), "parseStudioConfigFile returned false");
    assertSelfTest(WORKSPACE_ROOT == roExecDir, "WORKSPACE_ROOT mismatch: " ~ WORKSPACE_ROOT);
    assertSelfTest(STUDIO_DATA_ROOT == varDataDir, "STUDIO_DATA_ROOT mismatch: " ~ STUDIO_DATA_ROOT);
    assertSelfTest(g_active_cartridge_path == buildPath(varDataDir, "mech_studio.sqlite"),
        "g_active_cartridge_path mismatch: " ~ g_active_cartridge_path);
    assertSelfTest(resolveHalCacheDir() == buildPath(varDataDir, "hal_cache"),
        "resolveHalCacheDir() must point inside varDataDir");
    assertSelfTest(pMain == 12100 && pWeb == 12101 && pMl == 12177, "Port overrides in studio.conf failed");

    // Stamp starter blueprint on missing DB -> must succeed once, then refuse to overwrite existing DB!
    assertSelfTest(ensureStarterCartridgeIfMissing(), "ensureStarterCartridgeIfMissing failed on fresh data_dir");
    assertSelfTest(exists(g_active_cartridge_path), "Stamped mech_studio.sqlite missing");
    {
        sqlite3* ldb = null;
        assertSelfTest(sqlite3_open(g_active_cartridge_path.toStringz(), &ldb) == SQLITE_OK && ldb !is null,
            "Failed to open stamped mech_studio.sqlite");
        scope(exit) sqlite3_close(ldb);
        assertSelfTest(getSysKv(ldb, "cartridge_blueprint", "") == "studio-base-v1.2.0",
            "Starter blueprint sys_kv marker missing");
        setSysKv(ldb, "site_custom_marker", "LIVE_OPERATOR_EDIT");
    }
    assertSelfTest(!ensureStarterCartridgeIfMissing(),
        "ensureStarterCartridgeIfMissing must return false when live DB already exists");
    {
        sqlite3* ldb2 = null;
        assertSelfTest(sqlite3_open(g_active_cartridge_path.toStringz(), &ldb2) == SQLITE_OK && ldb2 !is null,
            "Failed to reopen live DB");
        scope(exit) sqlite3_close(ldb2);
        assertSelfTest(getSysKv(ldb2, "site_custom_marker", "") == "LIVE_OPERATOR_EDIT",
            "Starter blueprint overwrote live DB marker!");
    }

    // Verify SDK codegen writes strictly into shmBuildDir and NEVER touches 0555 roExecDir
    int fd = open(shmGvlPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(fd >= 0 && ftruncate(fd, MECH_SHM_TOTAL_BYTES) == 0, "Failed to allocate temp SHM for FHS SDK test");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on FHS temp SHM");
    auto prevShm = g_mech_shm;
    g_mech_shm = cast(MechShmLayout*)mapped;
    scope(exit) {
        resetShmGlobals();
        g_mech_shm = prevShm;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();
    registerOrUpdateGlobal("heartbeat", "int", "1", 0, "FHS test", "00:00:00", "1", 0, false, false, "SYSTEM", "read_only");

    generateMechSdkFiles(true);
    assertSelfTest(exists(buildPath(shmBuildDir, "mech_sdk.d")) && exists(buildPath(shmBuildDir, "mech_sdk.hpp")),
        "generateMechSdkFiles did not emit mech_sdk.d / mech_sdk.hpp in MECH_BUILD_DIR");
    assertSelfTest(!exists(buildPath(roExecDir, "mech_sdk.d")) && !exists(buildPath(roExecDir, "hal_cache")),
        "Runtime wrote artifacts into read-only MECH_EXEC_ROOT!");
}

private void testFbPidAndFbAxisEthercatShmIntegration(string workDir) {
    // Compile-time @nogc nothrow discipline checks on both motion primitives
    static assert(__traits(compiles, () nothrow @nogc {
        FB_PID pid = FB_PID(2.0, 1.0, 0.05, 0.01, -100.0, 100.0, 0.5);
        double u = pid.step(50.0, 10.0);
        pid.reset(u);
    }));
    static assert(__traits(compiles, () nothrow @nogc {
        FB_Axis ax;
        ax.bind(0);
        ax.poll();
        ax.enable(true);
        ax.resetFault();
        ax.jog(1500.0);
        ax.moveTo(2500.0, 5000.0);
        ax.setOutputs(true, false);
        ax.stop(false);
    }));

    // 16a. FB_PID step response, deadband, integral anti-windup, and bumpless manual/auto transfer
    {
        FB_PID pid = FB_PID(4.5, 3.5, 0.25, 0.01, -100.0, 100.0, 0.5);
        double pv = 0.0;
        double vel = 0.0;
        enum double dt = 0.01;
        enum double sp = 120.0;
        for (int k = 0; k < 500; ++k) {
            double u = pid.step(sp, pv);
            assertSelfTest(u >= -100.0 && u <= 100.0, "FB_PID violated OutMin/OutMax clamp");
            double acc = 8.0 * u - 3.0 * vel;
            vel += acc * dt;
            pv  += vel * dt;
        }
        assertSelfTest(fabs(sp - pv) <= 0.6,
            format("FB_PID step response failed to converge to setpoint 120.0 (pv=%.3f)", pv));

        // Deadband check: error inside +/-0.5 must evaluate to exact 0.0
        pid.step(120.0, 119.7);
        assertSelfTest(pid.Error == 0.0, format("FB_PID deadband failed to zero error: %.4f", pid.Error));

        // Anti-windup check: stall PV=0 against SP=500 for 200 cycles, then jump PV above SP
        FB_PID awPid = FB_PID(2.0, 40.0, 0.0, 0.02, 0.0, 100.0, 0.0);
        for (int k = 0; k < 200; ++k) {
            double u = awPid.step(500.0, 0.0);
            assertSelfTest(u == 100.0 && awPid.Saturated, "Expected saturated OutMax=100 during stall");
        }
        double uRelease = awPid.step(500.0, 505.0);
        assertSelfTest(uRelease < 100.0,
            format("FB_PID integral windup hang: output remained %.2f immediately after overshoot", uRelease));

        // Bumpless manual-to-auto check
        FB_PID bpPid = FB_PID(2.5, 5.0, 0.1, 0.01, 0.0, 100.0, 0.0);
        double uMan = bpPid.step(100.0, 60.0, false, 42.0);
        assertSelfTest(fabs(uMan - 42.0) < 1e-9, "Manual mode did not track ManualOut=42.0");
        double uAutoFirst = bpPid.step(100.0, 60.0, true, 42.0);
        assertSelfTest(fabs(uAutoFirst - 42.0) < 1e-6,
            format("Bumpless manual->auto transfer jumped from 42.0 to %.4f", uAutoFirst));
        double uAutoNext = bpPid.step(100.0, 60.0, true, 42.0);
        assertSelfTest(uAutoNext > 42.0, "Auto mode failed to integrate upward after bumpless switch");
    }

    // 16b. FB_Axis <-> MOTION.AXIS0.* SHM integration + dynamic .so SDK compilation with dotted tags
    string shmPath = buildPath(workDir, "shm_motion_suite16");
    int fd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(fd >= 0 && ftruncate(fd, MECH_SHM_TOTAL_BYTES) == 0, "Failed to allocate motion test SHM");
    void* mapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    assertSelfTest(mapped !is null && mapped !is MAP_FAILED, "mmap failed on motion test SHM");

    import runtime.so_compiler : g_mech_build_dir;
    string prevBuildDir = g_mech_build_dir;
    string motionBuildDir = buildPath(workDir, "motion_sdk_build");
    mkdirRecurse(motionBuildDir);
    g_mech_build_dir = motionBuildDir;

    auto prevShm = g_mech_shm;
    auto prevFams = g_families.dup;
    g_mech_shm = cast(MechShmLayout*)mapped;
    scope(exit) {
        g_mech_build_dir = prevBuildDir;
        g_families = prevFams;
        resetShmGlobals();
        g_mech_shm = prevShm;
        munmap(mapped, MECH_SHM_TOTAL_BYTES);
    }

    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic = MECH_SHM_MAGIC;
    g_mech_shm.header.version_ = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();
    g_families ~= FamilyDef("MOTION", "CiA 402 Motion");

    auto regM = (string nm, string vt, string initV, string sc) {
        return registerOrUpdateGlobal(nm, vt, initV, 0, "Motion selftest", "00:00:00", initV, 0, false, false, "MOTION", sc);
    };
    int sBusUp   = regM("ECAT.BusUp",          "bool",  "true",  "read_only");
    int sEn      = regM("AXIS0.Enable",        "bool",  "false", "read_write");
    int sFltRst  = regM("AXIS0.FaultReset",    "bool",  "false", "read_write");
    int sJogFwd  = regM("AXIS0.JogFwd",        "bool",  "false", "read_write");
    int sJogRev  = regM("AXIS0.JogRev",        "bool",  "false", "read_write");
    int sMoveAbs = regM("AXIS0.MoveAbs",       "bool",  "false", "read_write");
    int sHome    = regM("AXIS0.Home",          "bool",  "false", "read_write");
    int sQStop   = regM("AXIS0.QuickStop",     "bool",  "false", "read_write");
    int sMode    = regM("AXIS0.Mode",          "int",   "3",     "read_write");
    int sTgtPos  = regM("AXIS0.TargetPos",     "float", "0",     "read_write");
    int sJogVel  = regM("AXIS0.JogVel",        "float", "2000",  "read_write");
    int sProfVel = regM("AXIS0.ProfileVel",    "float", "5000",  "read_write");
    int sAccel   = regM("AXIS0.Accel",         "float", "25000", "read_write");
    int sDecel   = regM("AXIS0.Decel",         "float", "25000", "read_write");
    int sDoutMsk = regM("AXIS0.DoutMask",      "int",   "0",     "read_write");
    int sO1Cmd   = regM("AXIS0.Out1Cmd",       "bool",  "false", "read_write");
    int sO2Cmd   = regM("AXIS0.Out2Cmd",       "bool",  "false", "read_write");
    int sReady   = regM("AXIS0.Ready",         "bool",  "false", "read_only");
    int sEnabled = regM("AXIS0.Enabled",       "bool",  "false", "read_only");
    int sFault   = regM("AXIS0.Fault",         "bool",  "true",  "read_only");
    int sTgtRch  = regM("AXIS0.TargetReached", "bool",  "false", "read_only");
    int sErrCode = regM("AXIS0.ErrorCode",     "int",   "12816", "read_only");
    int sActPos  = regM("AXIS0.ActualPos",     "float", "0",     "read_only");
    int sActVel  = regM("AXIS0.ActualVel",     "float", "0",     "read_only");
    int sDinMsk  = regM("AXIS0.DinMask",       "int",   "36",    "read_only");
    int sIn3     = regM("AXIS0.In3",           "bool",  "true",  "read_only");
    int sIn4     = regM("AXIS0.In4",           "bool",  "false", "read_only");
    int sIn5     = regM("AXIS0.In5",           "bool",  "false", "read_only");
    int sIn6     = regM("AXIS0.In6",           "bool",  "true",  "read_only");
    int sOut1    = regM("AXIS0.Out1",          "bool",  "false", "read_only");
    int sOut2    = regM("AXIS0.Out2",          "bool",  "false", "read_only");
    assertSelfTest(sBusUp >= 0 && sEn >= 0 && sActPos >= 0 && sOut2 >= 0, "Failed to register MOTION.AXIS0.* slots");
    uint countBefore = g_mech_shm.header.num_globals;

    FB_Axis ax = FB_Axis(0);
    assertSelfTest(ax.isBound && ax.BusUp && ax.Fault && ax.ErrorCode == 12816 && ax.In3 && ax.In6,
        "FB_Axis initial poll failed to read fault/bus/DIO state");

    ax.resetFault();
    assertSelfTest(mech_gvl_get_bool_slot(sFltRst) == 1, "FB_Axis.resetFault() did not assert FaultReset");
    // Simulate mech-ethercat clearing fault on 0x0080 rising edge
    mech_gvl_set_bool_slot(sFault, 0);
    mech_gvl_set_int_slot(sErrCode, 0);
    mech_gvl_set_bool_slot(sReady, 1);
    ax.poll();
    ax.poll();
    assertSelfTest(mech_gvl_get_bool_slot(sFltRst) == 0 && !ax.Fault && ax.Ready,
        "FB_Axis failed to auto-release FaultReset pulse after fault clear");

    ax.enable(true);
    assertSelfTest(mech_gvl_get_bool_slot(sEn) == 1, "FB_Axis.enable(true) did not set Enable");
    mech_gvl_set_bool_slot(sEnabled, 1);
    ax.poll();
    assertSelfTest(ax.Enabled, "FB_Axis did not read Enabled=true");

    ax.jog(2400.0);
    assertSelfTest(mech_gvl_get_int_slot(sMode) == 3 && mech_gvl_get_bool_slot(sJogFwd) == 1 &&
        mech_gvl_get_bool_slot(sJogRev) == 0 && fabs(mech_gvl_get_float_slot(sJogVel) - 2400.0) < 1e-6,
        "FB_Axis.jog(+2400) failed");
    ax.jog(-1800.0);
    assertSelfTest(mech_gvl_get_bool_slot(sJogFwd) == 0 && mech_gvl_get_bool_slot(sJogRev) == 1 &&
        fabs(mech_gvl_get_float_slot(sJogVel) - 1800.0) < 1e-6,
        "FB_Axis.jog(-1800) failed");
    ax.stop();
    assertSelfTest(mech_gvl_get_bool_slot(sJogFwd) == 0 && mech_gvl_get_bool_slot(sJogRev) == 0,
        "FB_Axis.stop() failed to clear jog bits");

    ax.moveTo(3200.0, 6000.0);
    assertSelfTest(mech_gvl_get_int_slot(sMode) == 1 && mech_gvl_get_bool_slot(sMoveAbs) == 1 &&
        fabs(mech_gvl_get_float_slot(sTgtPos) - 3200.0) < 1e-6 &&
        fabs(mech_gvl_get_float_slot(sProfVel) - 6000.0) < 1e-6,
        "FB_Axis.moveTo(3200, 6000) failed");
    mech_gvl_set_float_slot(sActPos, 3200.0);
    mech_gvl_set_bool_slot(sTgtRch, 1);
    ax.poll();
    ax.poll();
    assertSelfTest(mech_gvl_get_bool_slot(sMoveAbs) == 0 && ax.TargetReached && fabs(ax.ActualPos - 3200.0) < 1e-6,
        "FB_Axis failed to observe TargetReached or release MoveAbs pulse");

    ax.setOutputs(true, false);
    assertSelfTest(mech_gvl_get_bool_slot(sO1Cmd) == 1 && mech_gvl_get_bool_slot(sO2Cmd) == 0 &&
        mech_gvl_get_int_slot(sDoutMsk) == 1, "FB_Axis.setOutputs(true, false) failed");

    // Compile and execute a dynamic .so block against generated mech_sdk.d while dotted MOTION.AXIS0.* tags exist
    import runtime.sdk_codegen : scanAndAutoRegisterGlobals;
    string userCode = "bool ok = g.motion.axis0_enable;";
    scanAndAutoRegisterGlobals(userCode);
    assertSelfTest(g_mech_shm.header.num_globals == countBefore,
        "scanAndAutoRegisterGlobals created duplicate slot for sanitized g.motion.axis0_enable!");

    generateMechSdkFiles(true);
    string sdkDPath = buildPath(motionBuildDir, "mech_sdk.d");
    assertSelfTest(exists(sdkDPath), "mech_sdk.d missing for motion .so compile test");

    string blkSrc = buildPath(motionBuildDir, "test_motion_fb.d");
    string blkSo  = buildPath(motionBuildDir, "libtest_motion_fb.so");
    write(blkSrc, q{
module test_motion_fb;
import mech_sdk;

export extern(C) int run_motion_fb_test() nothrow @nogc {
    if (!g.motion.ecat_busup) return 10;
    FB_Axis axis0 = FB_Axis(0);
    FB_PID  pid   = FB_PID(2.0, 1.0, 0.0, 0.01, -5000.0, 5000.0, 1.0);
    axis0.poll();
    double cmdVel = pid.step(4000.0, axis0.ActualPos);
    axis0.moveTo(4000.0, cmdVel > 100.0 ? cmdVel : 1000.0);
    return axis0.isBound ? 0 : 20;
}
});

    auto comp = execute([
        "ldc2", "-O1", "-shared", "--relocation-model=pic",
        "-I=" ~ motionBuildDir, "-od=" ~ motionBuildDir,
        blkSrc, sdkDPath, "-of=" ~ blkSo
    ]);
    assertSelfTest(comp.status == 0 && exists(blkSo),
        "Failed to compile dynamic motion Function Block with dotted MOTION.* SDK: " ~ comp.output);

    void* h = dlopen(blkSo.toStringz(), RTLD_NOW | RTLD_LOCAL);
    assertSelfTest(h !is null, "dlopen failed on libtest_motion_fb.so");
    scope(exit) dlclose(h);

    alias MotionTestFn = extern(C) int function() nothrow @nogc;
    auto fn = cast(MotionTestFn)dlsym(h, "run_motion_fb_test");
    assertSelfTest(fn !is null, "dlsym(run_motion_fb_test) failed");
    int rc = fn();
    assertSelfTest(rc == 0 && fabs(mech_gvl_get_float_slot(sTgtPos) - 4000.0) < 1e-6,
        format("Dynamic motion .so block failed (rc=%d, tgt=%.1f)", rc, mech_gvl_get_float_slot(sTgtPos)));
}

private string resolveSelfTestExecRoot(string fallbackCwd) {
    import std.file : thisExePath;
    import std.path : dirName, buildNormalizedPath;
    if (fallbackCwd.length > 0 && (exists(buildPath(fallbackCwd, "ui")) || exists(buildPath(fallbackCwd, "cartridges")))) {
        return fallbackCwd;
    }
    try {
        string exeDir = buildNormalizedPath(dirName(thisExePath()));
        if (exists(buildPath(exeDir, "ui")) || exists(buildPath(exeDir, "hal_build")) || exists(buildPath(exeDir, "stamp-motion-bench"))) {
            return exeDir;
        }
    } catch (Exception) {}
    if (exists("/usr/lib/mech/mech-studio/ui")) {
        return "/usr/lib/mech/mech-studio";
    }
    return fallbackCwd;
}

private bool resolveSelfTestMotionBenchDb(string dstSqlitePath, string execRoot) {
    import std.file : readText, copy;
    import std.path : buildNormalizedPath;
    string sqlCandidate = buildPath(execRoot, "cartridges/motion_bench.sql");
    if (exists(sqlCandidate)) {
        sqlite3* mdb = null;
        assertSelfTest(sqlite3_open(dstSqlitePath.toStringz(), &mdb) == SQLITE_OK && mdb !is null,
            "Failed creating temp motion-bench.sqlite");
        char* errMsg = null;
        string sqlTxt = readText(sqlCandidate);
        int sRc = sqlite3_exec(mdb, sqlTxt.toStringz(), null, null, &errMsg);
        string errStr = errMsg !is null ? fromStringz(errMsg).idup : "";
        if (errMsg !is null) sqlite3_free(errMsg);
        sqlite3_close(mdb);
        assertSelfTest(sRc == SQLITE_OK, "motion_bench.sql exec failed: " ~ errStr);
        return true;
    }
    string relShareCand = buildNormalizedPath(buildPath(execRoot, "../../../share/mech/cartridges/motion-bench.sqlite"));
    if (exists(relShareCand)) {
        copy(relShareCand, dstSqlitePath);
        return true;
    }
    if (exists("/usr/share/mech/cartridges/motion-bench.sqlite")) {
        copy("/usr/share/mech/cartridges/motion-bench.sqlite", dstSqlitePath);
        return true;
    }
    return false;
}

private string resolveSelfTestStampMotionBenchScript(string execRoot) {
    string[3] cands = [
        buildPath(execRoot, "scripts/stamp-motion-bench"),
        buildPath(execRoot, "stamp-motion-bench"),
        "/usr/lib/mech/mech-studio/stamp-motion-bench"
    ];
    foreach (c; cands) {
        if (exists(c)) return c;
    }
    return "";
}

// ============================================================================
// 17. Phase 7.2 Motion Bench :12001 HMI Hydration, Snap-On Modules & ManualLease
// ============================================================================
private void testMotionBenchHmiSnapOnAndManualLease(string workDir, string origCwd) {
    import std.file : readText, copy;
    import std.string : indexOf;
    import std.process : environment;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex, initWebAppAndHmi, g_hmi_mutex, g_hmi_cfg;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;
    import runtime.motion_primitives : FB_Axis;

    static HttpRequest buildHttpReq(string method, string path, string peerIp, string tok = "", string sidCookie = "", string bodyJson = "") {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = peerIp;
        r.headers["host"] = "127.0.0.1:12000";
        r.headers["origin"] = "http://127.0.0.1:12000";
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        if (sidCookie.length > 0) r.headers["cookie"] = "mech_sid=" ~ sidCookie;
        if (bodyJson.length > 0) {
            r.bodyStr = bodyJson;
            r.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return r;
    }

    string s17Root     = buildPath(workDir, "suite17");
    string varDir      = buildPath(s17Root, "var");
    string pkgsDir     = buildPath(s17Root, "packages.d");
    string hwDir       = buildPath(s17Root, "hardware.d");
    string ecatConf    = buildPath(s17Root, "ethercat.conf");
    string etcCreds    = buildPath(s17Root, "studio-admin.credentials");
    string stampedDb   = buildPath(varDir, "mech_studio.sqlite");
    string shmS17Path  = buildPath(s17Root, "mech_gvl_s17");
    mkdirRecurse(varDir);
    mkdirRecurse(pkgsDir);
    mkdirRecurse(hwDir);

    int shmFd = open(shmS17Path.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!664);
    assertSelfTest(shmFd >= 0, "Suite 17: failed creating mech_gvl_s17");
    fchmod(shmFd, octal!664);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 17: ftruncate failed");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 17: mmap failed");

    ensureWebappMutex();
    auto prevShm      = g_mech_shm;
    string prevDbPath = g_active_cartridge_path;
    sqlite3* prevDb   = g_db;
    string prevTok    = g_local_api_token;
    bool prevHttpInit = g_http_state_initialized;
    JSONValue prevHmiCfg;
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }

    g_mech_shm = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen  = 1;

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        if (g_db !is null && g_db !is prevDb) {
            sqlite3_close(g_db);
        }
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        g_mech_shm = prevShm;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        g_db = prevDb;
        g_active_cartridge_path = prevDbPath;
        g_local_api_token = prevTok;
        g_http_state_initialized = prevHttpInit;
        environment.remove("MECH_PACKAGES_DIR");
        environment.remove("MECH_HW_MANIFEST_DIR");
        environment.remove("MECH_ECAT_CONF_PATH");
        environment.remove("MECH_SNAPON_SKIP_SYSTEMCTL");
    }

    environment["MECH_PACKAGES_DIR"]          = pkgsDir;
    environment["MECH_HW_MANIFEST_DIR"]       = hwDir;
    environment["MECH_ECAT_CONF_PATH"]        = ecatConf;
    environment["MECH_SNAPON_SKIP_SYSTEMCTL"] = "1";

    // 17a. Build/locate motion-bench.sqlite and stamp into isolated varDir
    string srcMotionDb = buildPath(s17Root, "motion-bench.sqlite");
    if (!resolveSelfTestMotionBenchDb(srcMotionDb, origCwd)) {
        // Minimal self-contained fallback if run outside repo without /usr/share installed yet
        sqlite3* mdb = null;
        assertSelfTest(sqlite3_open(srcMotionDb.toStringz(), &mdb) == SQLITE_OK && mdb !is null,
            "Suite 17: failed creating fallback motion-bench.sqlite");
        initSchemaOnDb(mdb);
        setSysKv(mdb, "cartridge_blueprint", "motion-bench-v1.4.0");
        execSql(mdb, `INSERT OR REPLACE INTO sys_globals (name, var_type, value_str, persistent, description, family, access_scope) VALUES
            ('ECAT.BusUp','bool','false',0,'','MOTION','read_only'),
            ('ECAT.WkcActual','int','0',0,'','MOTION','read_only'),
            ('ECAT.WkcExpected','int','0',0,'','MOTION','read_only'),
            ('ECAT.SlaveCount','int','0',0,'','MOTION','read_only'),
            ('ECAT.Heartbeat','int','0',0,'','MOTION','read_only'),
            ('AXIS0.ManualLease','bool','false',0,'','MOTION','read_write'),
            ('AXIS0.Enable','bool','false',0,'','MOTION','read_write'),
            ('AXIS0.JogFwd','bool','false',0,'','MOTION','read_write'),
            ('AXIS0.JogRev','bool','false',0,'','MOTION','read_write'),
            ('AXIS0.MoveAbs','bool','false',0,'','MOTION','read_write'),
            ('AXIS0.TargetPos','float','0',0,'','MOTION','read_write'),
            ('AXIS0.JogVel','float','2000',0,'','MOTION','read_write'),
            ('AXIS0.ActualPos','float','0',0,'','MOTION','read_only'),
            ('AXIS0.Statusword','int','0',0,'','MOTION','read_only');`);
        execSql(mdb, `INSERT OR REPLACE INTO sys_hmi (id, title, base_w, base_h, tabs_json, widgets_json, config_json, layout_cleared) VALUES (
            1, 'MECH STUDIO // MOTION BENCH (ECR60 AXIS 0)', 1024, 600,
            '["AXIS 0 BENCH", "ECAT BUS & DIO"]',
            '[{"id":"w_enable","type":"gui_toggle_slider","tab_index":0,"label":"SERVO ENABLE","watch_global":"MOTION.AXIS0.Enable","write_global":"MOTION.AXIS0.Enable","x":16,"y":258,"w":240,"h":96},{"id":"w_jog_fwd","type":"gui_button","tab_index":0,"label":"JOG FWD (+)","watch_global":"MOTION.AXIS0.JogFwd","write_global":"MOTION.AXIS0.JogFwd","momentary":true},{"id":"w_act_pos","type":"custom_readout","tab_index":0,"label":"ACTUAL POSITION","watch_global":"MOTION.AXIS0.ActualPos"}]',
            '{"id":1,"title":"MECH STUDIO // MOTION BENCH (ECR60 AXIS 0)","base_w":1024,"base_h":600}', 0);`);
        sqlite3_close(mdb);
    }

    {
        import storage.cli_admin_tools : stampMotionBenchCartridge;
        int srRc = stampMotionBenchCartridge(srcMotionDb, stampedDb, true, etcCreds);
        assertSelfTest(srRc == 0, format("Suite 17: stamp-motion-bench failed (rc=%d)", srRc));
        assertSelfTest(exists(etcCreds), "Suite 17: stamp-motion-bench did not write studio-admin.credentials on 0-user DB");
    }

    // Also simulate the exact v1.2.1 bug condition (non-empty config_json lacking "widgets") to prove cartridge_hydrate.d never falls back to Thermostat!
    {
        sqlite3* tdb = null;
        assertSelfTest(sqlite3_open(stampedDb.toStringz(), &tdb) == SQLITE_OK && tdb !is null, "Suite 17: open stampedDb failed");
        execSql(tdb, `UPDATE sys_hmi SET config_json='{"id":1,"title":"MECH STUDIO // MOTION BENCH (ECR60 AXIS 0)","base_w":1024,"base_h":600}' WHERE id=1;`);
        sqlite3_close(tdb);
    }

    g_active_cartridge_path = stampedDb;
    sqlite3* s17Db = null;
    assertSelfTest(sqlite3_open(stampedDb.toStringz(), &s17Db) == SQLITE_OK && s17Db !is null, "Suite 17: open s17Db failed");
    g_db = s17Db;
    g_http_state_initialized = true;
    initSchemaOnDb(g_db);
    initWebAppAndHmi();
    resetShmGlobals();
    hydrateFromActiveDb(true);
    g_local_api_token = "s17_admin_tok_0123456789abcdef";

    static HttpResponse callHttp(HttpRequest r, bool dedicated) {
        return handleMainRequest(r, dedicated);
    }

    // 17b. Real HTTP requests on :12001 (GET / and GET /_mech/state) -> ZERO Thermostat widgets!
    {
        auto hmiHtmlResp = callHttp(buildHttpReq("GET", "/", "127.0.0.1"), true);
        assertSelfTest(hmiHtmlResp.status == 200, "Suite 17: :12001 GET / failed");
        string htmlBody = cast(string)hmiHtmlResp.bodyBytes;
        assertSelfTest(htmlBody.indexOf("SERVO ENABLE") >= 0 &&
                       htmlBody.indexOf("JOG FWD (+)") >= 0 &&
                       htmlBody.indexOf("MOTION.AXIS0.ActualPos") >= 0,
            "Suite 17: :12001 HTML missing Motion Bench Axis 0 widgets after stamp-motion-bench!");
        assertSelfTest(htmlBody.indexOf("CHAMBER TEMP") < 0 &&
                       htmlBody.indexOf("REL HUMIDITY") < 0 &&
                       htmlBody.indexOf("BAROMETER") < 0,
            "Suite 17: :12001 fell back to Thermostat widgets (CHAMBER TEMP present)!");
        assertSelfTest(htmlBody.indexOf(`id="hmi-stage-tabbar"`) >= 0 &&
                       htmlBody.indexOf("tb.onpointerdown = selectTab;") >= 0 &&
                       htmlBody.indexOf("_releaseGlobalMomentary") >= 0 &&
                       htmlBody.indexOf("data-spinner-input") >= 0 &&
                       htmlBody.indexOf("_pulsedUntil") >= 0 &&
                       htmlBody.indexOf("ZERO HERE (0x06)") >= 0 &&
                       htmlBody.indexOf("250000") >= 0,
            "Suite 17: :12001 HTML missing tabbar, pulse flash, click-to-type spinner, ZERO HERE (0x06), or 250000 speed limit!");

        // Simulate active EtherCAT bus in SHM -> verify IO: ECAT status in /_mech/state and /api/state
        int sBusUp  = mech_gvl_find_slot("MOTION.ECAT.BusUp");
        int sWkcAct = mech_gvl_find_slot("MOTION.ECAT.WkcActual");
        int sWkcExp = mech_gvl_find_slot("MOTION.ECAT.WkcExpected");
        assertSelfTest(sBusUp >= 0 && sWkcAct >= 0 && sWkcExp >= 0, "Suite 17: MOTION.ECAT.* slots missing");
        mech_gvl_set_bool_slot(sBusUp, 1);
        mech_gvl_set_int_slot(sWkcAct, 3);
        mech_gvl_set_int_slot(sWkcExp, 3);

        auto stResp = callHttp(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true);
        assertSelfTest(stResp.status == 200, "Suite 17: :12001 GET /_mech/state failed");
        auto stJson = parseJSON(cast(string)stResp.bodyBytes);
        assertSelfTest(stJson["io_mode"].str == "ECAT" &&
                       stJson["ecat_bus_up"].boolean &&
                       stJson["ecat_wkc_actual"].integer == 3 &&
                       stJson["ecat_wkc_expected"].integer == 3,
            "Suite 17: /_mech/state failed to report IO: ECAT + WKC 3/3");
        assertSelfTest(stJson["hmi_cfg"].toString().indexOf("CHAMBER TEMP") < 0 &&
                       stJson["hmi_cfg"].toString().indexOf("SERVO ENABLE") >= 0,
            "Suite 17: /_mech/state hmi_cfg missing Motion Bench widgets");

        // Verify unauthenticated :12001 write is blocked (401) by default, and authenticated widget write succeeds
        auto wrUnauthResp = callHttp(
            buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", "", "", `{"name":"MOTION.AXIS0.Enable","value":"1"}`),
            true
        );
        assertSelfTest(wrUnauthResp.status == 401,
            "Suite 17: unauthenticated :12001 POST /_mech/gvl/set was not blocked by default");

        auto wrResp = callHttp(
            buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.Enable","value":"1"}`),
            true
        );
        assertSelfTest(wrResp.status == 200 && mech_gvl_get_bool_slot(mech_gvl_find_slot("MOTION.AXIS0.Enable")) == 1,
            "Suite 17: authenticated :12001 POST /_mech/gvl/set failed on MOTION.AXIS0.Enable");
    }

    // 17c. Verify :12000 Snap-On Modules API & default hiding of uninstalled mech-ai
    write(buildPath(pkgsDir, "mech-ethercat.json"),
        `{"package":"mech-ethercat","version":"0.1.2","role":"sidecar","systemd_unit":"mech-ethercat.service","description":"CiA 402 Master"}`);
    write(buildPath(hwDir, "ethercat.json"),
        `{"subsystem":"ethercat","interface":"enp7s0","expected_wkc":3,"slaves":[{"slave_index":1,"axis_index":0,"axis_prefix":"MOTION.AXIS0","name":"ECR60","vendor_id":"0x00000A88","product_code":"0x0A880001","al_state":"OPERATIONAL","rx_pdo_bytes":27,"tx_pdo_bytes":17}]}`);

    {
        auto snapGet = callHttp(buildHttpReq("GET", "/api/snapon/modules", "127.0.0.1", g_local_api_token), false);
        assertSelfTest(snapGet.status == 200, "Suite 17: GET /api/snapon/modules failed");
        auto sj = parseJSON(cast(string)snapGet.bodyBytes);
        assertSelfTest(sj["ok"].boolean && !sj["mech_ai_installed"].boolean && sj["io_mode"].str == "ECAT",
            "Suite 17: /api/snapon/modules returned unexpected mech_ai_installed or io_mode");
        assertSelfTest(sj["hardware"]["ethercat"]["slaves"][0]["name"].str == "ECR60",
            "Suite 17: /api/snapon/modules missing ECR60 hardware manifest");

        auto snapCfg = callHttp(
            buildHttpReq("POST", "/api/snapon/ethercat/config", "127.0.0.1", g_local_api_token, "",
                `{"iface":"enp7s0","motor_current_ma":1800,"cycle_us":1000,"restart_service":false}`),
            false
        );
        assertSelfTest(snapCfg.status == 200 && exists(ecatConf),
            "Suite 17: POST /api/snapon/ethercat/config failed");
        string confWritten = readText(ecatConf);
        assertSelfTest(confWritten.indexOf("MECH_ECAT_IFACE=enp7s0") >= 0 &&
                       confWritten.indexOf("MECH_ECAT_MOTOR_CURRENT_MA=1800") >= 0,
            "Suite 17: ethercat.conf contents mismatch: " ~ confWritten);
    }

    // 17d. Verify FB_Axis ManualLease arbitration (PLC yields while MOTION.AXIS0.ManualLease == true)
    {
        int sLease  = mech_gvl_find_slot("MOTION.AXIS0.ManualLease");
        int sEn     = mech_gvl_find_slot("MOTION.AXIS0.Enable");
        int sJogFwd = mech_gvl_find_slot("MOTION.AXIS0.JogFwd");
        int sJogRev = mech_gvl_find_slot("MOTION.AXIS0.JogRev");
        int sTgt    = mech_gvl_find_slot("MOTION.AXIS0.TargetPos");
        int sSw     = mech_gvl_find_slot("MOTION.AXIS0.Statusword");
        assertSelfTest(sLease >= 0 && sSw >= 0, "Suite 17: ManualLease or Statusword slot missing");

        mech_gvl_set_int_slot(sSw, 0x0427);
        mech_gvl_set_bool_slot(sLease, 0);
        FB_Axis ax = FB_Axis(0);
        ax.poll();
        assertSelfTest(!ax.ManualLease && ax.Statusword == 0x0427, "Suite 17: FB_Axis Statusword read failed");
        ax.enable(true);
        ax.jog(2400.0);
        assertSelfTest(mech_gvl_get_bool_slot(sEn) == 1 && mech_gvl_get_bool_slot(sJogFwd) == 1,
            "Suite 17: FB_Axis should write commands when ManualLease == false");

        // Engage Manual Override: operator sets Enable=0, JogFwd=0, JogRev=1, TargetPos=1234
        mech_gvl_set_bool_slot(sLease, 1);
        mech_gvl_set_bool_slot(sEn, 0);
        mech_gvl_set_bool_slot(sJogFwd, 0);
        mech_gvl_set_bool_slot(sJogRev, 1);
        mech_gvl_set_float_slot(sTgt, 1234.0);

        ax.poll();
        assertSelfTest(ax.ManualLease, "Suite 17: FB_Axis did not detect ManualLease == true");
        ax.enable(true);
        ax.jog(9000.0);
        ax.moveTo(8888.0, 5000.0);
        ax.stop(true);
        assertSelfTest(
            mech_gvl_get_bool_slot(sEn) == 0 &&
            mech_gvl_get_bool_slot(sJogFwd) == 0 &&
            mech_gvl_get_bool_slot(sJogRev) == 1 &&
            fabs(mech_gvl_get_float_slot(sTgt) - 1234.0) < 1e-6,
            "Suite 17: FB_Axis overwrote manual operator commands while ManualLease == true!"
        );

        // Release Manual Override -> FB_Axis resumes control immediately
        mech_gvl_set_bool_slot(sLease, 0);
        ax.stop(false);
        assertSelfTest(!ax.ManualLease && mech_gvl_get_bool_slot(sJogRev) == 0,
            "Suite 17: FB_Axis failed to resume control after ManualLease == false");
    }
}

// =========================================================================
// SUITE 18: End-to-End Mech-Studio + Mock ECR60 Co-Simulation (50+ Scans)
// =========================================================================
private void testEthercatStudioCosim50Scans(string workDir, string origCwd) {
    import std.process : environment, execute;
    import std.file : readText, copy, write;
    import std.string : indexOf;
    import core.stdc.string : strlen;
    import webapp_hmi : ensureWebappMutex, initWebAppAndHmi, g_hmi_mutex, g_hmi_cfg;
    import scheduler : quiesceAllTaskThreads, runSingleTaskCycle;
    import storage.schema_migrate : initSchemaOnDb, setSysKv;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : setGlobalValueFromString, rebuildCachedStateAndTelemetry;

    static HttpRequest buildHttpReq(string method, string path, string peerIp, string tok = "", string sidCookie = "", string bodyJson = "") {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = peerIp;
        r.headers["host"] = "127.0.0.1:12000";
        r.headers["origin"] = "http://127.0.0.1:12000";
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        if (sidCookie.length > 0) r.headers["cookie"] = "mech_sid=" ~ sidCookie;
        if (bodyJson.length > 0) {
            r.bodyStr = bodyJson;
            r.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return r;
    }

    static void shmWriteSidecarSlot(MechShmLayout* shm, string tagRef, double numVal, long intVal, const(char)* cStrVal, ulong nowNs) {
        int idx = shmFindSlotBySlice(shm, tagRef, true);
        if (idx < 0) return;
        auto slot = &shm.globals[idx];
        shmBeginSlotWrite(slot);
        slot.quality    = GVL_QUALITY_GOOD;
        slot.dirty      = 1;
        slot.updated_ns = nowNs;
        slot.num_val    = numVal;
        slot.int_val    = intVal;
        if (cStrVal !is null) {
            memset(slot.str_val.ptr, 0, slot.str_val.sizeof);
            size_t sl = strlen(cStrVal);
            if (sl > 239) sl = 239;
            if (sl > 0) memcpy(slot.str_val.ptr, cStrVal, sl);
        }
        shmEndSlotWrite(slot);
    }

    string s18Root    = buildPath(workDir, "s18_cosim");
    string pkgsDir    = buildPath(s18Root, "etc/mech/packages.d");
    string hwDir      = buildPath(s18Root, "run/mech/hardware.d");
    string stampedDb  = buildPath(s18Root, "var/mech_studio.sqlite");
    string shmS18Path = buildPath(s18Root, "mech_gvl_s18");
    mkdirRecurse(pkgsDir);
    mkdirRecurse(hwDir);
    mkdirRecurse(buildPath(s18Root, "var"));

    int shmFd = open(shmS18Path.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!664);
    assertSelfTest(shmFd >= 0, "Suite 18: failed creating mech_gvl_s18");
    fchmod(shmFd, octal!664);
    assertSelfTest(ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 18: ftruncate failed");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 18: mmap failed");

    ensureWebappMutex();
    auto prevShm      = g_mech_shm;
    string prevDbPath = g_active_cartridge_path;
    sqlite3* prevDb   = g_db;
    string prevTok    = g_local_api_token;
    bool prevHttpInit = g_http_state_initialized;
    JSONValue prevHmiCfg;
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }

    g_mech_shm = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        if (g_db !is null && g_db !is prevDb) {
            sqlite3_close(g_db);
        }
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        g_mech_shm = prevShm;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        g_db = prevDb;
        g_active_cartridge_path = prevDbPath;
        g_local_api_token = prevTok;
        g_http_state_initialized = prevHttpInit;
        environment.remove("MECH_PACKAGES_DIR");
        environment.remove("MECH_HW_MANIFEST_DIR");
    }

    environment["MECH_PACKAGES_DIR"]    = pkgsDir;
    environment["MECH_HW_MANIFEST_DIR"] = hwDir;
    write(buildPath(pkgsDir, "mech-ethercat.json"),
        `{"package":"mech-ethercat","version":"0.1.3","role":"sidecar","systemd_unit":"mech-ethercat.service"}`);
    write(buildPath(hwDir, "ethercat.json"),
        `{"subsystem":"ethercat","interface":"enp8s0","expected_wkc":3,"slaves":[{"slave_index":1,"axis_index":0,"axis_prefix":"MOTION.AXIS0","name":"ECR60","vendor_id":"0x00000A88","product_code":"0x0A880001","al_state":"OPERATIONAL","rx_pdo_bytes":27,"tx_pdo_bytes":17}]}`);

    // 18a. Stamp motion-bench.sqlite & verify legacy stripped MOTION rows are scrubbed cleanly
    string srcMotionDb = buildPath(s18Root, "motion-bench.sqlite");
    assertSelfTest(resolveSelfTestMotionBenchDb(srcMotionDb, origCwd), "Suite 18: motion_bench.sql / motion-bench.sqlite not found");

    {
        import storage.cli_admin_tools : stampMotionBenchCartridge;
        int srRc = stampMotionBenchCartridge(srcMotionDb, stampedDb, true, buildPath(s18Root, "creds"));
        assertSelfTest(srRc == 0, format("Suite 18: stamp-motion-bench failed (rc=%d)", srRc));
    }

    // Inject bogus stripped rows (from the v1.2.3 bug) to prove boot scrub removes them!
    {
        sqlite3* bdb = null;
        assertSelfTest(sqlite3_open(stampedDb.toStringz(), &bdb) == SQLITE_OK && bdb !is null, "Suite 18: open stampedDb failed");
        execSql(bdb, `INSERT OR REPLACE INTO sys_globals (name, var_type, value_str, persistent, family, access_scope) VALUES
            ('Enable','bool','false',0,'MOTION','read_write'),
            ('Statusword','int','0',0,'MOTION','read_only'),
            ('BusUp','bool','false',0,'MOTION','read_only');`);
        sqlite3_close(bdb);
    }

    g_active_cartridge_path = stampedDb;
    sqlite3* s18Db = null;
    assertSelfTest(sqlite3_open(stampedDb.toStringz(), &s18Db) == SQLITE_OK && s18Db !is null, "Suite 18: open s18Db failed");
    g_db = s18Db;
    g_http_state_initialized = true;
    initSchemaOnDb(g_db);
    initWebAppAndHmi();
    resetShmGlobals();
    hydrateFromActiveDb(true);
    g_local_api_token = "s18_cosim_tok_0123456789abcdef";

    static HttpResponse callHttp18(HttpRequest r, bool dedicated) {
        return handleMainRequest(r, dedicated);
    }

    // 18b. POST /api/gvl/save_all with {"family":"MOTION","name":"AXIS0.Enable"} (shortName form!)
    //      Verify ZERO duplicate MOTION.* slots are created!
    auto saveAllResp = callHttp18(
        buildHttpReq("POST", "/api/gvl/save_all", "127.0.0.1", g_local_api_token, "",
            `{"globals":[` ~
            `{"family":"MOTION","name":"ECAT.BusUp","var_type":"bool","value_str":"false","access_scope":"read_only","persistent":0},` ~
            `{"family":"MOTION","name":"AXIS0.Enable","var_type":"bool","value_str":"false","access_scope":"read_write","persistent":0},` ~
            `{"family":"MOTION","name":"AXIS0.Out1Cmd","var_type":"bool","value_str":"false","access_scope":"read_write","persistent":0},` ~
            `{"family":"MOTION","name":"AXIS0.Statusword","var_type":"int","value_str":"0","access_scope":"read_only","persistent":0}` ~
            `]}`),
        false
    );
    assertSelfTest(saveAllResp.status == 200, "Suite 18: POST /api/gvl/save_all failed");

    int countMotionSlots() {
        uint cnt = g_mech_shm.header.num_globals;
        int mCnt = 0;
        bool[string] seenKeys;
        for (uint i = 0; i < cnt && i < MECH_MAX_GLOBALS; ++i) {
            string sf = normalizeFamilyStr(readFixedStr(g_mech_shm.globals[i].family));
            string sn = readFixedStr(g_mech_shm.globals[i].name);
            if (sf == "MOTION" && sn.length > 0) {
                assertSelfTest(sn.indexOf(".") > 0, "Suite 18: stripped duplicate MOTION slot leaked into SHM: MOTION." ~ sn);
                assertSelfTest((sn in seenKeys) is null, "Suite 18: duplicate MOTION slot in SHM: MOTION." ~ sn);
                seenKeys[sn] = true;
                mCnt++;
            }
        }
        return mCnt;
    }
    assertSelfTest(countMotionSlots() == 38, format("Suite 18: expected exactly 38 MOTION.* slots, got %d", countMotionSlots()));

    // 18c. Co-simulate Mock Rtelligent ECR60 CiA 402 slave (with realistic 2-cycle 0x6061 mode-switch latency!)
    //      + mech-ethercat v0.1.4 staged PV<->PP<->HM sequencer on the SAME g_mech_shm
    ushort mockSw = 0x1250; // Switch On Disabled
    byte mockModeDisp = 3;
    byte mockPendingMode = 3;
    int mockModeTicks = 0;
    ushort mockPrevCwInMode = 0;
    bool mockPpMoving = false;
    double mockPpTarget = 0.0;
    double mockPpVel = 20000.0;
    int mockSwitchedOnCycles = 0;
    double mockPos = 0.0;
    double mockVel = 0.0;

    long hbSeq = 0;
    int sidecarHold23 = 0;
    int sidecarSeq = 0; // 0=IDLE_PV, 1=PP_WAIT_MODE, 2=PP_WAIT_ACK, 3=PP_MOVING, 4=HM_WAIT_MODE, 5=HM_WAIT_ACK
    int sidecarSeqCycles = 0;
    double sidecarLatchedTarget = 0.0;
    bool prevMoveAbs = false, prevHome = false;
    bool prevO1 = false, prevO2 = false;
    long prevMask = 0;
    bool doutInit = false;
    uint latchedDout = 0;

    auto stepMockEcr60Sidecar = () {
        hbSeq++;
        ulong nowNs = monotonicNs();
        int sEnable = findSlotBySlice("MOTION.AXIS0.Enable");
        int sQStop  = findSlotBySlice("MOTION.AXIS0.QuickStop");
        int sJogFwd = findSlotBySlice("MOTION.AXIS0.JogFwd");
        int sJogRev = findSlotBySlice("MOTION.AXIS0.JogRev");
        int sMoveAb = findSlotBySlice("MOTION.AXIS0.MoveAbs");
        int sHome   = findSlotBySlice("MOTION.AXIS0.Home");
        int sTgtPos = findSlotBySlice("MOTION.AXIS0.TargetPos");
        int sJogVel = findSlotBySlice("MOTION.AXIS0.JogVel");
        int sProfV  = findSlotBySlice("MOTION.AXIS0.ProfileVel");
        int sAccel  = findSlotBySlice("MOTION.AXIS0.Accel");
        int sDecel  = findSlotBySlice("MOTION.AXIS0.Decel");
        int sO1Cmd  = findSlotBySlice("MOTION.AXIS0.Out1Cmd");
        int sO2Cmd  = findSlotBySlice("MOTION.AXIS0.Out2Cmd");
        int sDMask  = findSlotBySlice("MOTION.AXIS0.DoutMask");

        bool cmdEn   = shmReadSlotBool(&g_mech_shm.globals[sEnable]) != 0;
        bool cmdQs   = shmReadSlotBool(&g_mech_shm.globals[sQStop]) != 0;
        bool cmdFwd  = shmReadSlotBool(&g_mech_shm.globals[sJogFwd]) != 0;
        bool cmdRev  = shmReadSlotBool(&g_mech_shm.globals[sJogRev]) != 0;
        bool cmdMv   = shmReadSlotBool(&g_mech_shm.globals[sMoveAb]) != 0;
        bool cmdHm   = shmReadSlotBool(&g_mech_shm.globals[sHome]) != 0;
        double tPos  = shmReadSlotFloat(&g_mech_shm.globals[sTgtPos]);
        double jv    = shmReadSlotFloat(&g_mech_shm.globals[sJogVel]);
        double pv    = shmReadSlotFloat(&g_mech_shm.globals[sProfV]);
        double acc   = shmReadSlotFloat(&g_mech_shm.globals[sAccel]);
        double dec   = shmReadSlotFloat(&g_mech_shm.globals[sDecel]);
        if (jv <= 0.0) jv = 2000.0;
        if (pv <= 0.0) pv = 20000.0;
        if (acc <= 0.0) acc = 50000.0;
        if (dec <= 0.0) dec = 50000.0;

        bool curO1 = shmReadSlotBool(&g_mech_shm.globals[sO1Cmd]) != 0;
        bool curO2 = shmReadSlotBool(&g_mech_shm.globals[sO2Cmd]) != 0;
        long curM  = shmReadSlotInt(&g_mech_shm.globals[sDMask]);
        if (!doutInit) {
            latchedDout = cast(uint)((curM & 3) | (curO1 ? 1 : 0) | (curO2 ? 2 : 0));
            prevO1 = curO1; prevO2 = curO2; prevMask = curM; doutInit = true;
        } else if (curO1 != prevO1 || curO2 != prevO2) {
            latchedDout = (curO1 ? 1u : 0u) | (curO2 ? 2u : 0u);
            prevO1 = curO1; prevO2 = curO2; prevMask = latchedDout;
            shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.DoutMask", latchedDout, latchedDout, format("%u", latchedDout).toStringz(), nowNs);
        } else if (curM != prevMask) {
            latchedDout = cast(uint)(curM & 3);
            prevMask = curM;
            prevO1 = (latchedDout & 1) != 0;
            prevO2 = (latchedDout & 2) != 0;
        }

        bool mvEdge = cmdMv && !prevMoveAbs;
        bool hmEdge = cmdHm && !prevHome;
        prevMoveAbs = cmdMv;
        prevHome    = cmdHm;
        bool jogAct = (cmdFwd && !cmdRev) || (cmdRev && !cmdFwd);

        if (jogAct || cmdQs) {
            sidecarSeq = 0; sidecarSeqCycles = 0;
        } else if (hmEdge) {
            sidecarSeq = 4; sidecarSeqCycles = 0;
        } else if (mvEdge) {
            sidecarLatchedTarget = tPos;
            sidecarSeq = 1; sidecarSeqCycles = 0;
        }

        byte outMode = 3;
        ushort cw = 0x0006;
        double targetVel = 0.0;
        if (!cmdEn) {
            outMode = 3; cw = 0x0006; sidecarHold23 = 0; sidecarSeq = 0; sidecarSeqCycles = 0;
        } else if (cmdQs && (mockSw & 0x006F) != 0x0027) {
            outMode = 3; cw = 0x0006; sidecarHold23 = 0;
        } else {
            ushort swStd = mockSw & 0x006F;
            if ((mockSw & 0x004F) == 0x0040) { cw = 0x0006; sidecarHold23 = 0; }
            else if (swStd == 0x0021)        { cw = 0x0007; sidecarHold23 = 0; }
            else if (swStd == 0x0023) {
                sidecarHold23++;
                cw = (sidecarHold23 <= 2) ? 0x0007 : 0x000F;
            } else if (swStd == 0x0027) {
                if (cmdQs) {
                    outMode = (mockModeDisp == 1) ? cast(byte)1 : cast(byte)3;
                    cw = 0x010F; // Halt without dropping Operation Enabled
                } else if (jogAct) {
                    outMode = 3;
                    cw = 0x000F;
                    targetVel = (mockModeDisp == 3) ? (cmdFwd ? jv : -jv) : 0.0;
                } else if (sidecarSeq == 4) { // HM_WAIT_MODE
                    outMode = 6; cw = 0x000F;
                    if (mockModeDisp == 6) sidecarSeqCycles++; else sidecarSeqCycles = 0;
                    if (sidecarSeqCycles >= 2) { sidecarSeq = 5; sidecarSeqCycles = 0; cw = 0x001F; }
                } else if (sidecarSeq == 5) { // HM_WAIT_ACK
                    outMode = 6;
                    if (mockModeDisp == 6 && (mockSw & 0x1000) != 0) {
                        sidecarSeq = 0; sidecarSeqCycles = 0; outMode = 3; cw = 0x000F;
                    } else {
                        sidecarSeqCycles++; cw = 0x001F;
                    }
                } else if (sidecarSeq == 1) { // PP_WAIT_MODE
                    outMode = 1; cw = 0x000F;
                    if (mockModeDisp == 1) sidecarSeqCycles++; else sidecarSeqCycles = 0;
                    if (sidecarSeqCycles >= 2) { sidecarSeq = 2; sidecarSeqCycles = 0; cw = 0x003F; }
                } else if (sidecarSeq == 2) { // PP_WAIT_ACK
                    outMode = 1;
                    if (mockModeDisp == 1 && (mockSw & 0x1000) != 0) {
                        sidecarSeq = 3; sidecarSeqCycles = 0; cw = 0x000F;
                    } else {
                        sidecarSeqCycles++; cw = 0x003F;
                    }
                } else if (sidecarSeq == 3) { // PP_MOVING
                    outMode = 1; cw = 0x000F;
                } else {
                    outMode = 3; cw = 0x000F;
                }
            }
        }

        // Mock ECR60 slave: enforce 2-cycle 0x6060->0x6061 mode-switch latency & ignore premature Bit-4 edges!
        bool modeJustSwitched = false;
        if (outMode != 0 && outMode != mockModeDisp) {
            if (outMode != mockPendingMode) { mockPendingMode = outMode; mockModeTicks = 1; }
            else mockModeTicks++;
            if (mockModeTicks >= 2) {
                mockModeDisp = mockPendingMode;
                mockModeTicks = 0;
                mockPpMoving = false;
                mockVel = 0.0;
                mockPrevCwInMode = cw;
                modeJustSwitched = true;
                if ((mockModeDisp == 1 || mockModeDisp == 6) && (cw & 0x0010) == 0) {
                    mockSw &= cast(ushort)~0x1000u;
                }
            }
        } else {
            mockPendingMode = mockModeDisp;
            mockModeTicks = 0;
        }

        if ((cw & 0x0004) == 0) { mockSw = 0x1207; mockSwitchedOnCycles = 0; mockVel = 0.0; mockPpMoving = false; }
        else if ((cw & 0x000F) == 0x0006) { mockSw = 0x1231; mockSwitchedOnCycles = 0; mockVel = 0.0; mockPpMoving = false; }
        else if ((cw & 0x000F) == 0x0007) {
            if ((mockSw & 0x006F) == 0x0021 || (mockSw & 0x006F) == 0x0023 || (mockSw & 0x006F) == 0x0027) {
                mockSw = 0x1233;
                mockSwitchedOnCycles++;
            }
            mockVel = 0.0; mockPpMoving = false;
        } else if ((cw & 0x000F) == 0x000F) {
            if (((mockSw & 0x006F) == 0x0023 && mockSwitchedOnCycles >= 2) || (mockSw & 0x006F) == 0x0027) {
                if ((mockSw & 0x006F) != 0x0027) mockSw = 0x1237;
            }
        }

        if ((mockSw & 0x006F) == 0x0027 && acc > 0.0 && dec > 0.0) {
            const double dt = 0.002;
            if ((cw & 0x0100) != 0) {
                mockPpMoving = false; mockVel = 0.0; mockSw |= 0x0400;
            } else if (mockModeDisp == 3) {
                mockPpMoving = false;
                mockVel = targetVel;
                mockPos += mockVel * dt;
                if (mockVel == 0.0) mockSw |= (0x0400 | 0x1000);
                else mockSw &= cast(ushort)~(0x0400u | 0x1000u);
            } else if (mockModeDisp == 1) {
                bool spEdge = !modeJustSwitched && ((cw & 0x0010) != 0) && ((mockPrevCwInMode & 0x0010) == 0);
                if ((cw & 0x0010) == 0) mockSw &= cast(ushort)~0x1000u;
                if (spEdge && pv > 0.0 && (!mockPpMoving || (cw & 0x0020) != 0)) {
                    mockPpTarget = sidecarLatchedTarget;
                    mockPpVel = pv;
                    mockPpMoving = true;
                    mockSw |= 0x1000;
                    mockSw &= cast(ushort)~0x0400u;
                }
                if (mockPpMoving) {
                    double rem = mockPpTarget - mockPos;
                    double step = mockPpVel * dt;
                    if (rem > step)       { mockPos += step; mockVel = mockPpVel; }
                    else if (rem < -step) { mockPos -= step; mockVel = -mockPpVel; }
                    else                  { mockPos = mockPpTarget; mockVel = 0.0; mockPpMoving = false; mockSw |= 0x0400; }
                } else {
                    mockVel = 0.0; mockSw |= 0x0400;
                }
            } else if (mockModeDisp == 6) {
                bool hmStartEdge = !modeJustSwitched && ((cw & 0x0010) != 0) && ((mockPrevCwInMode & 0x0010) == 0);
                if ((cw & 0x0010) == 0) mockSw &= cast(ushort)~0x1000u;
                if (hmStartEdge) {
                    mockPos = 0.0; mockVel = 0.0;
                    mockSw |= (0x0400 | 0x1000);
                }
            }
        } else {
            mockVel = 0.0;
        }
        if (!modeJustSwitched) mockPrevCwInMode = cw;

        bool isReady   = ((mockSw & 0x006F) == 0x0021 || (mockSw & 0x006F) == 0x0023 || (mockSw & 0x006F) == 0x0027);
        bool isEnabled = ((mockSw & 0x006F) == 0x0027);
        bool isReached = isEnabled && ((mockSw & 0x0400) != 0);

        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.Heartbeat",     cast(double)hbSeq, hbSeq, format("%d", hbSeq).toStringz(), nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.BusUp",         1.0, 1, "true",  nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.SlaveCount",    1.0, 1, "1",     nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.WkcExpected",   3.0, 3, "3",     nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.WkcActual",     3.0, 3, "3",     nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.ECAT.CycleJitterUs", 18.5, 18, "18.5", nowNs);

        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Statusword",    cast(double)mockSw, cast(long)mockSw, format("%u", mockSw).toStringz(), nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Ready",         isReady ? 1.0 : 0.0,   isReady ? 1 : 0,   isReady ? "true" : "false",   nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Enabled",       isEnabled ? 1.0 : 0.0, isEnabled ? 1 : 0, isEnabled ? "true" : "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.TargetReached", isReached ? 1.0 : 0.0, isReached ? 1 : 0, isReached ? "true" : "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Fault",         0.0, 0, "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.ErrorCode",     0.0, 0, "0",     nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.ActualPos",     mockPos, cast(long)mockPos, format("%.1f", mockPos).toStringz(), nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.ActualVel",     mockVel, cast(long)mockVel, format("%.1f", mockVel).toStringz(), nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.DinMask",       0.0, 0, "0",     nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.In3",           0.0, 0, "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.In4",           0.0, 0, "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.In5",           0.0, 0, "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.In6",           0.0, 0, "false", nowNs);
        bool o1 = (latchedDout & 1) != 0;
        bool o2 = (latchedDout & 2) != 0;
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Out1",          o1 ? 1.0 : 0.0, o1 ? 1 : 0, o1 ? "true" : "false", nowNs);
        shmWriteSidecarSlot(g_mech_shm, "MOTION.AXIS0.Out2",          o2 ? 1.0 : 0.0, o2 ? 1 : 0, o2 ? "true" : "false", nowNs);
    };

    int totalPlcScans = 0;
    auto runCoSimScans = (int n) {
        for (int i = 0; i < n; ++i) {
            runSingleTaskCycle("motion_scan_10ms");
            totalPlcScans++;
            stepMockEcr60Sidecar();
        }
        rebuildCachedStateAndTelemetry();
    };

    // Initial 10 co-sim scans -> Ready (0x1231)
    runCoSimScans(10);
    {
        auto tel12000 = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/api/telemetry", "127.0.0.1", g_local_api_token), false).bodyBytes);
        auto st12000  = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/api/state", "127.0.0.1", g_local_api_token), false).bodyBytes);
        auto st12001  = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true).bodyBytes);

        assertSelfTest(
            tel12000["ecat_bus_up"].boolean &&
            tel12000["ecat_slave_count"].integer == 1 &&
            tel12000["ecat_wkc_actual"].integer == 3 &&
            tel12000["globals_telemetry"]["MOTION.AXIS0.Ready"]["live_value"].boolean &&
            tel12000["globals_telemetry"]["MOTION.AXIS0.Statusword"]["live_value"].integer == 0x1231,
            "Suite 18: :12000 /api/telemetry missing BusUp/SlaveCount=1/WkcActual=3/Ready/Statusword=0x1231"
        );
        assertSelfTest(
            st12000["ecat_bus_up"].boolean &&
            st12000["ecat_slave_count"].integer == 1 &&
            st12000["ecat_wkc_actual"].integer == 3 &&
            st12000["globals_telemetry"]["MOTION.AXIS0.Statusword"]["live_value"].integer == 0x1231,
            "Suite 18: :12000 /api/state missing ecat_slave_count=1 / Statusword=0x1231"
        );
        assertSelfTest(
            st12001["ecat_bus_up"].boolean &&
            st12001["ecat_slave_count"].integer == 1 &&
            st12001["ecat_wkc_actual"].integer == 3 &&
            st12001["globals_map"]["MOTION.AXIS0.Statusword"].integer == 0x1231,
            "Suite 18: :12001 /_mech/state missing Statusword=0x1231"
        );

        // Verify Studio refuses to overwrite sidecar telemetry slot Statusword to 0
        setGlobalValueFromString("MOTION.AXIS0.Statusword", "0");
        assertSelfTest(mech_gvl_get_int_slot(findSlotBySlice("MOTION.AXIS0.Statusword")) == 0x1231,
            "Suite 18: Studio overwrote sidecar-owned Statusword to 0!");
    }

    // 18d. Toggle SERVO ENABLE & JOG FWD via :12001 Web HMI HTTP API across 25 PLC scans
    {
        auto rEn = callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.Enable","value":"1"}`), true);
        assertSelfTest(rEn.status == 200, "Suite 18: :12001 Enable POST failed");
        runCoSimScans(10);

        auto st12001 = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true).bodyBytes);
        assertSelfTest(
            st12001["globals_map"]["MOTION.AXIS0.Enabled"].boolean &&
            (st12001["globals_map"]["MOTION.AXIS0.Statusword"].integer & 0x006F) == 0x0027,
            "Suite 18: :12001 SERVO ENABLE did not drive mock ECR60 to Operation Enabled (0x0027)!"
        );

        auto rJogOn = callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.JogFwd","value":"1"}`), true);
        assertSelfTest(rJogOn.status == 200, "Suite 18: :12001 JogFwd=1 POST failed");
        runCoSimScans(15);
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.JogFwd","value":"0"}`), true);
        runCoSimScans(2);

        auto tel12000 = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/api/telemetry", "127.0.0.1", g_local_api_token), false).bodyBytes);
        auto stAfter  = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true).bodyBytes);
        double pos12001 = stAfter["globals_map"]["MOTION.AXIS0.ActualPos"].type == JSONType.float_
            ? stAfter["globals_map"]["MOTION.AXIS0.ActualPos"].floating
            : cast(double)stAfter["globals_map"]["MOTION.AXIS0.ActualPos"].integer;
        double pos12000 = tel12000["globals_telemetry"]["MOTION.AXIS0.ActualPos"]["live_value"].type == JSONType.float_
            ? tel12000["globals_telemetry"]["MOTION.AXIS0.ActualPos"]["live_value"].floating
            : cast(double)tel12000["globals_telemetry"]["MOTION.AXIS0.ActualPos"]["live_value"].integer;
        assertSelfTest(pos12001 > 40.0 && pos12000 > 40.0,
            format("Suite 18: :12001 JogFwd did not advance ActualPos (12001=%.1f, 12000=%.1f)", pos12001, pos12000));

        // 18d-2. Live mech-bench reproduction via :12001 HTTP API:
        //        Jog in PV (3) at 250,000 pulse/s to ~-78,732 -> click GO TO TARGET (TargetPos=0) ->
        //        verify 3->1 mode switch + Bit4->Bit12 handshake drives ActualPos to 0.0 and TargetReached==true!
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.JogVel","value":"250000"}`), true);
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.JogRev","value":"1"}`), true);
        runCoSimScans(158); // ~-78,940 pulses
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.JogRev","value":"0"}`), true);
        runCoSimScans(2);
        assertSelfTest(mockPos < -70_000.0 && mockModeDisp == 3,
            format("Suite 18: expected negative PV position before GO TO TARGET, got pos=%.1f mode=%d", mockPos, cast(int)mockModeDisp));

        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.ProfileVel","value":"250000"}`), true);
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.TargetPos","value":"0"}`), true);
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.MoveAbs","value":"1"}`), true);
        runCoSimScans(2); // Brief pulse then release MoveAbs=0 (proves PP_SEQ stays in PP!)
        callHttp18(buildHttpReq("POST", "/_mech/gvl/set", "127.0.0.1", g_local_api_token, "", `{"name":"MOTION.AXIS0.MoveAbs","value":"0"}`), true);
        runCoSimScans(175);

        auto stAfterGo = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true).bodyBytes);
        double posAfterGo = stAfterGo["globals_map"]["MOTION.AXIS0.ActualPos"].type == JSONType.float_
            ? stAfterGo["globals_map"]["MOTION.AXIS0.ActualPos"].floating
            : cast(double)stAfterGo["globals_map"]["MOTION.AXIS0.ActualPos"].integer;
        assertSelfTest(
            fabs(posAfterGo - 0.0) < 1e-3 &&
            stAfterGo["globals_map"]["MOTION.AXIS0.TargetReached"].boolean &&
            mockModeDisp == 1,
            format("Suite 18: :12001 GO TO TARGET(0) from -78k failed (pos=%.1f, tr=%s, mode=%d)",
                posAfterGo, stAfterGo["globals_map"]["MOTION.AXIS0.TargetReached"].toString(), cast(int)mockModeDisp)
        );
    }

    // 18e. Disarm, then re-enable, JOG FWD, and toggle OUT1 via :12000 Bottom Move Card HTTP API across 30 PLC scans
    {
        double posBefore12000 = mockPos;
        callHttp18(buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "", `{"values":{"MOTION.AXIS0.Enable":0}}`), false);
        runCoSimScans(5);
        assertSelfTest(!mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.Enabled")) && mockSw == 0x1231,
            "Suite 18: :12000 disarm failed to return drive to 0x1231");

        auto rEn12000 = callHttp18(
            buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "",
                `{"values":{"MOTION.AXIS0.ManualLease":1,"MOTION.AXIS0.QuickStop":0,"MOTION.AXIS0.Enable":1}}`),
            false
        );
        assertSelfTest(rEn12000.status == 200, "Suite 18: :12000 Bottom Move Card Enable failed");
        runCoSimScans(8);
        assertSelfTest(mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.Enabled")) == 1 && (mockSw & 0x006F) == 0x0027,
            "Suite 18: :12000 Bottom Move Card failed to reach Operation Enabled (0x0027)");

        auto rJog12000 = callHttp18(
            buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "",
                `{"values":{"MOTION.AXIS0.JogVel":4000,"MOTION.AXIS0.JogFwd":1,"MOTION.AXIS0.JogRev":0}}`),
            false
        );
        assertSelfTest(rJog12000.status == 200, "Suite 18: :12000 JogFwd failed");
        runCoSimScans(15);
        callHttp18(buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "", `{"values":{"MOTION.AXIS0.JogFwd":0,"MOTION.AXIS0.JogRev":0}}`), false);
        runCoSimScans(2);
        double posBeforeZero = mockPos;
        assertSelfTest(posBeforeZero > posBefore12000 + 80.0,
            "Suite 18: :12000 Bottom Move Card JogFwd did not advance ActualPos");

        // Trigger ZERO HERE (0x06 Method 35) on :12000 Bottom Move Card -> verify ActualPos zeroes to 0.0!
        callHttp18(buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "", `{"values":{"MOTION.AXIS0.Home":1}}`), false);
        runCoSimScans(2);
        callHttp18(buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "", `{"values":{"MOTION.AXIS0.Home":0}}`), false);
        runCoSimScans(10);
        assertSelfTest(fabs(mockPos) < 1e-3 && mockModeDisp == 3,
            format("Suite 18: ZERO HERE (0x06) failed to zero ActualPos (mockPos=%.1f mode=%d)", mockPos, cast(int)mockModeDisp));

        // Toggle OUT1 on :12000 Bottom Move Card -> verify Out1 == 1, DoutMask & 1 == 1, and In6 == 0!
        auto rOut1 = callHttp18(
            buildHttpReq("POST", "/api/gvl/set", "127.0.0.1", g_local_api_token, "",
                `{"values":{"MOTION.AXIS0.Out1Cmd":1,"MOTION.AXIS0.Out2Cmd":0,"MOTION.AXIS0.DoutMask":1}}`),
            false
        );
        assertSelfTest(rOut1.status == 200, "Suite 18: :12000 OUT1 toggle failed");
        runCoSimScans(5);

        auto tel12000 = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/api/telemetry", "127.0.0.1", g_local_api_token), false).bodyBytes);
        auto st12001  = parseJSON(cast(string)callHttp18(buildHttpReq("GET", "/_mech/state", "127.0.0.1"), true).bodyBytes);

        assertSelfTest(totalPlcScans >= 50 && countMotionSlots() == 38,
            format("Suite 18: expected >=50 scans & 38 MOTION slots, got scans=%d slots=%d", totalPlcScans, countMotionSlots()));
        assertSelfTest(
            tel12000["globals_telemetry"]["MOTION.AXIS0.Out1"]["live_value"].boolean &&
            (tel12000["globals_telemetry"]["MOTION.AXIS0.DoutMask"]["live_value"].integer & 1) == 1 &&
            !tel12000["globals_telemetry"]["MOTION.AXIS0.In6"]["live_value"].boolean &&
            st12001["globals_map"]["MOTION.AXIS0.Out1"].boolean &&
            !st12001["globals_map"]["MOTION.AXIS0.In6"].boolean,
            "Suite 18: :12000 OUT1 toggle failed or leaked into In6!"
        );
    }
}

// =========================================================================
// SUITE 19: Declarative AxisSupervisor (`axis_config` -> `g.AXIS.<NAME>`)
// =========================================================================
private void testAxisSupervisorScalingLimitsPullInAndBumpless(string workDir) {
    import core.stdc.string : strlen;
    import std.string : indexOf;
    import runtime.axis_supervisor : axisSupervisorIngress, axisSupervisorEgress, AxisMode;
    import runtime.sdk_codegen : scanAndAutoRegisterGlobals, generateMechSdkFiles;
    import runtime.so_compiler : LogicBlock, g_blocks, g_block_mutex, compileNativeBlock, unloadAllBlockSos;
    import scheduler : g_tasks, g_task_mutex, PlcTask, quiesceAllTaskThreads, runSingleTaskCycle;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : handleMainRequest, g_http_state_initialized, setGlobalValueFromString;

    // Compile-time @nogc nothrow check on AxisSupervisor ingress/egress passes
    static assert(__traits(compiles, () nothrow @nogc {
        axisSupervisorIngress();
        axisSupervisorEgress();
    }));

    static HttpRequest buildHttpReq19(string method, string path, string tok = "", string bodyJson = "") {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = "127.0.0.1";
        r.headers["host"] = "127.0.0.1:12000";
        r.headers["origin"] = "http://127.0.0.1:12000";
        if (tok.length > 0) r.headers["x-mech-token"] = tok;
        if (bodyJson.length > 0) {
            r.bodyStr = bodyJson;
            r.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return r;
    }

    static void writeSidecarSlot19(MechShmLayout* shm, string tagRef, double numVal, long intVal, const(char)* cStrVal) {
        int idx = shmFindSlotBySlice(shm, tagRef, true);
        if (idx < 0) return;
        auto slot = &shm.globals[idx];
        shmBeginSlotWrite(slot);
        slot.quality    = GVL_QUALITY_GOOD;
        slot.dirty      = 1;
        slot.updated_ns = monotonicNs();
        slot.num_val    = numVal;
        slot.int_val    = intVal;
        if (cStrVal !is null) {
            memset(slot.str_val.ptr, 0, slot.str_val.sizeof);
            size_t sl = strlen(cStrVal);
            if (sl > 239) sl = 239;
            if (sl > 0) memcpy(slot.str_val.ptr, cStrVal, sl);
        }
        shmEndSlotWrite(slot);
    }

    string s19Root = buildPath(workDir, "s19_axis_sup");
    mkdirRecurse(s19Root);
    string dbPath  = buildPath(s19Root, "axis_sup.sqlite");
    string shmPath = buildPath(s19Root, "mech_gvl_s19");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 19: failed creating temp SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 19: mmap failed");

    auto   prevShm    = g_mech_shm;
    auto   prevDb     = g_db;
    string prevTok    = g_local_api_token;
    bool   prevHttpIn = g_http_state_initialized;

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    sqlite3* s19Db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &s19Db) == SQLITE_OK && s19Db !is null, "Suite 19: sqlite3_open failed");

    g_mech_shm = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db = s19Db;
    g_http_state_initialized = true;
    g_local_api_token = "s19_admin_tok_0123456789abcdef";

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetShmGlobals();
        g_db = prevDb;
        if (s19Db !is null) sqlite3_close(s19Db);
        g_mech_shm = prevShm;
        g_local_api_token = prevTok;
        g_http_state_initialized = prevHttpIn;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    static HttpResponse callHttp19(HttpRequest r, bool dedicated = false) {
        return handleMainRequest(r, dedicated);
    }

    // 19a. Verify Phase 2 `axis_config` schema + automatic 'BACKSTOP' seeding + Phase 3 22 `g.AXIS.BACKSTOP.*` slots
    initSchemaOnDb(g_db);
    resetShmGlobals();
    hydrateFromActiveDb(true);

    {
        auto rGet = callHttp19(buildHttpReq19("GET", "/api/axes", g_local_api_token));
        assertSelfTest(rGet.status == 200, "Suite 19: GET /api/axes failed");
        auto aj = parseJSON(cast(string)rGet.bodyBytes);
        assertSelfTest(aj["ok"].boolean && aj["axes"].array.length == 1 &&
            aj["axes"][0]["name"].str == "BACKSTOP" &&
            aj["axes"][0]["motion_axis_idx"].integer == 0 &&
            aj["axes"][0]["units"].str == "in" &&
            fabs(aj["axes"][0]["pulses_per_unit"].floating - 10000.0) < 1e-6 &&
            fabs(aj["axes"][0]["soft_max"].floating - 96.0) < 1e-6,
            "Suite 19: default BACKSTOP row was not seeded cleanly into axis_config: " ~ aj.toString());

        int axisSlotCount = 0;
        for (uint i = 0; i < g_mech_shm.header.num_globals; ++i) {
            if (normalizeFamilyStr(readFixedStr(g_mech_shm.globals[i].family)) == "AXIS") axisSlotCount++;
        }
        assertSelfTest(axisSlotCount == 26, format("Suite 19: expected 26 AXIS.BACKSTOP.* slots, got %d", axisSlotCount));
        assertSelfTest(g_mech_shm.globals[findSlotBySlice("AXIS.BACKSTOP.TargetPos")].read_only == 0 &&
                       g_mech_shm.globals[findSlotBySlice("AXIS.BACKSTOP.NudgeDelta")].read_only == 0 &&
                       g_mech_shm.globals[findSlotBySlice("AXIS.BACKSTOP.AtTarget")].read_only == 1 &&
                       g_mech_shm.globals[findSlotBySlice("AXIS.BACKSTOP.ActualPos")].read_only == 1,
            "Suite 19: AXIS.BACKSTOP.* read_only flags mismatch");
    }

    // Register cross-bus simulated P1AM 24V discrete input tags in SHM
    registerOrUpdateGlobal("DI_HOME",    "bool", "false", 0, "P1AM Home Switch (NO)",  "00:00:00", "false", 0, false, true, "P1AM", "read_write");
    registerOrUpdateGlobal("DI_LIM_NEG", "bool", "true",  0, "P1AM Lim- Switch (NC)",  "00:00:00", "true",  0, false, true, "P1AM", "read_write");
    registerOrUpdateGlobal("DI_ESTOP",   "bool", "true",  0, "P1AM E-Stop Loop (NC)",  "00:00:00", "true",  0, false, true, "P1AM", "read_write");

    // Configure BACKSTOP with invert_dir=1, pull_in_dir=-1, pull_in_dist=0.25, active-low NC LimNeg & EStop, require_homing=1, home_offset=1.0
    {
        auto rSave = callHttp19(
            buildHttpReq19("POST", "/api/axes/save", g_local_api_token, `{
                "name":"BACKSTOP",
                "enabled_cfg":1,
                "motion_axis_idx":0,
                "units":"in",
                "pulses_per_unit":10000.0,
                "invert_dir":1,
                "in_pos_deadband":0.002,
                "pull_in_dir":-1,
                "pull_in_dist":0.25,
                "soft_min":0.0,
                "soft_max":96.0,
                "default_vel":4.0,
                "max_vel":10.0,
                "default_accel":20.0,
                "max_accel":50.0,
                "default_decel":20.0,
                "max_decel":50.0,
                "pin_home_tag":"P1AM.DI_HOME",
                "pin_home_invert":0,
                "pin_lim_neg_tag":"P1AM.DI_LIM_NEG",
                "pin_lim_neg_invert":1,
                "pin_lim_pos_tag":"MOTION.AXIS0.In5",
                "pin_lim_pos_invert":0,
                "pin_estop_tag":"P1AM.DI_ESTOP",
                "pin_estop_invert":1,
                "require_homing":1,
                "home_dir":-1,
                "home_search_vel":2.0,
                "home_latch_vel":0.4,
                "home_offset":1.0
            }`)
        );
        assertSelfTest(rSave.status == 200, "Suite 19: POST /api/axes/save failed: " ~ cast(string)rSave.bodyBytes);
    }

    // Control tags used by our compiled native .so Function Block to test 3-level g.AXIS.BACKSTOP.* syntax
    registerOrUpdateGlobal("fb_write_tgt_en", "bool",  "false", 0, "FB trigger write target", "00:00:00", "false", 0, false, true, "GENERAL", "read_write");
    registerOrUpdateGlobal("fb_cmd_tgt",      "float", "10.0",  0, "FB target pos",           "00:00:00", "10.0",  0, false, true, "GENERAL", "read_write");
    registerOrUpdateGlobal("fb_seen_at_tgt",  "bool",  "false", 0, "FB observed AtTarget",    "00:00:00", "false", 0, false, true, "GENERAL", "read_write");

    // 19b. Verify 3-level `g.AXIS.BACKSTOP.TargetPos` SDK codegen, zero bogus auto-registration, & read-only compile guard
    {
        uint numBeforeScan = g_mech_shm.header.num_globals;
        string fbSrc = q{
            g.general.fb_seen_at_tgt = g.AXIS.BACKSTOP.AtTarget;
            if (g.general.fb_write_tgt_en) {
                g.AXIS.BACKSTOP.TargetPos = g.general.fb_cmd_tgt;
                g.general.fb_write_tgt_en = false;
            }
        };
        scanAndAutoRegisterGlobals(fbSrc);
        assertSelfTest(g_mech_shm.header.num_globals == numBeforeScan,
            "Suite 19: scanAndAutoRegisterGlobals falsely created bogus AXIS.BACKSTOP global on 3-level path!");

        generateMechSdkFiles(true);

        // Verify read-only telemetry field `g.AXIS.BACKSTOP.AtTarget = true;` is rejected at compile time!
        LogicBlock badRoBlk;
        badRoBlk.name       = "s19_bad_ro_write";
        badRoBlk.block_type = "DLANG";
        badRoBlk.code       = "g.AXIS.BACKSTOP.AtTarget = true;";
        string roErr;
        assertSelfTest(!compileNativeBlock(badRoBlk, roErr),
            "Suite 19: writing read-only g.AXIS.BACKSTOP.AtTarget must fail compilation!");

        // Compile and schedule valid cyclic Function Block in task `s19_scan`
        LogicBlock seqBlk;
        seqBlk.name        = "s19_backstop_seq";
        seqBlk.block_type  = "DLANG";
        seqBlk.family      = "AXIS";
        seqBlk.task_name   = "s19_scan";
        seqBlk.task_order  = 10;
        seqBlk.enabled     = true;
        seqBlk.code        = fbSrc;
        string okErr;
        assertSelfTest(compileNativeBlock(seqBlk, okErr),
            "Suite 19: compileNativeBlock(s19_backstop_seq) with 3-level g.AXIS.BACKSTOP.* failed: " ~ okErr);

        synchronized (g_block_mutex) { g_blocks = [seqBlk]; }
        PlcTask tsk;
        tsk.task_name   = "s19_scan";
        tsk.interval_ms = 10.0;
        tsk.enabled     = true;
        synchronized (g_task_mutex) { g_tasks = [tsk]; }
        bumpScheduleGen();
    }

    // Co-simulated CiA 402 ECR60 drive (declarative PP + PV + mid-flight TargetPos updates)
    double mockRawPos      = -50_000.0; // With invert_dir=1 & zeroOffset=0 -> ActualPos = +5.0 in
    double mockRawVel      = 0.0;
    bool   mockDrvEnabled  = false;
    int    mockEnDelay     = 0;
    bool   mockTargetReach = false;

    auto stepMockCia402 = () {
        bool cmdEn  = mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.Enable")) != 0;
        bool cmdQs  = mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.QuickStop")) != 0;
        long mode   = mech_gvl_get_int_slot (findSlotBySlice("MOTION.AXIS0.Mode"));
        bool jFwd   = mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.JogFwd")) != 0;
        bool jRev   = mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.JogRev")) != 0;
        double jVel = mech_gvl_get_float_slot(findSlotBySlice("MOTION.AXIS0.JogVel"));
        double pVel = mech_gvl_get_float_slot(findSlotBySlice("MOTION.AXIS0.ProfileVel"));
        double tPos = mech_gvl_get_float_slot(findSlotBySlice("MOTION.AXIS0.TargetPos"));

        if (!cmdEn || cmdQs) {
            mockDrvEnabled  = false;
            mockEnDelay     = 0;
            mockRawVel      = 0.0;
            mockTargetReach = false;
        } else if (!mockDrvEnabled) {
            mockEnDelay++;
            if (mockEnDelay >= 2) {
                mockDrvEnabled  = true;
                mockTargetReach = true;
            }
        } else {
            const double dt = 0.025; // 25 ms step per co-sim tick
            if (mode == 3) {
                if (jFwd && !jRev)      mockRawVel = jVel;
                else if (jRev && !jFwd) mockRawVel = -jVel;
                else                    mockRawVel = 0.0;
                mockRawPos += mockRawVel * dt;
                mockTargetReach = (fabs(mockRawVel) < 1e-6);
            } else if (mode == 1) {
                double sp = pVel > 0.0 ? pVel : 20_000.0;
                double rem = tPos - mockRawPos;
                double maxStep = sp * dt;
                if (fabs(rem) <= 1e-3) {
                    mockRawPos      = tPos;
                    mockRawVel      = 0.0;
                    mockTargetReach = true;
                } else if (rem > maxStep) {
                    mockRawPos     += maxStep;
                    mockRawVel      = sp;
                    mockTargetReach = false;
                } else if (rem < -maxStep) {
                    mockRawPos     -= maxStep;
                    mockRawVel      = -sp;
                    mockTargetReach = false;
                } else {
                    mockRawPos      = tPos;
                    mockRawVel      = 0.0;
                    mockTargetReach = true;
                }
            }
        }

        // Physical home switch at rawPos >= +20,000 pulses (in negative engineering search direction since invert_dir=1!)
        bool physHomeActive = (mockRawPos >= 20_000.0);
        mech_gvl_set_bool_slot(findSlotBySlice("P1AM.DI_HOME"), physHomeActive ? 1 : 0);

        static long s19HbSeq = 0;
        ++s19HbSeq;
        writeSidecarSlot19(g_mech_shm, "MOTION.ECAT.Heartbeat",     cast(double)s19HbSeq, s19HbSeq, "1");
        writeSidecarSlot19(g_mech_shm, "MOTION.ECAT.BusUp",         1.0, 1, "true");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.Ready",        1.0, 1, "true");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.Enabled",      mockDrvEnabled ? 1.0 : 0.0, mockDrvEnabled ? 1 : 0, mockDrvEnabled ? "true" : "false");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.TargetReached",mockTargetReach ? 1.0 : 0.0, mockTargetReach ? 1 : 0, mockTargetReach ? "true" : "false");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.Fault",        0.0, 0, "false");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.ErrorCode",    0.0, 0, "0");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.ActualPos",    mockRawPos, cast(long)mockRawPos, "0");
        writeSidecarSlot19(g_mech_shm, "MOTION.AXIS0.ActualVel",    mockRawVel, cast(long)mockRawVel, "0");
    };

    auto runCoSim19 = (int n) {
        for (int k = 0; k < n; ++k) {
            runSingleTaskCycle("s19_scan");
            stepMockCia402();
        }
    };

    stepMockCia402();

    int sAxEn      = findSlotBySlice("AXIS.BACKSTOP.Enable");
    int sAxLease   = findSlotBySlice("AXIS.BACKSTOP.ManualLease");
    int sAxMode    = findSlotBySlice("AXIS.BACKSTOP.Mode");
    int sAxTgtPos  = findSlotBySlice("AXIS.BACKSTOP.TargetPos");
    int sAxProfVel = findSlotBySlice("AXIS.BACKSTOP.ProfileVel");
    int sAxProfAcc = findSlotBySlice("AXIS.BACKSTOP.ProfileAccel");
    int sAxNudge   = findSlotBySlice("AXIS.BACKSTOP.NudgeDelta");
    int sAxActPos  = findSlotBySlice("AXIS.BACKSTOP.ActualPos");
    int sAxAtTgt   = findSlotBySlice("AXIS.BACKSTOP.AtTarget");
    int sAxBusy    = findSlotBySlice("AXIS.BACKSTOP.IsBusy");
    int sAxIsEn    = findSlotBySlice("AXIS.BACKSTOP.IsEnabled");
    int sAxIsHomed = findSlotBySlice("AXIS.BACKSTOP.IsHomed");
    int sAxFaulted = findSlotBySlice("AXIS.BACKSTOP.IsFaulted");
    int sAxLimNeg  = findSlotBySlice("AXIS.BACKSTOP.LimNeg");
    int sAxEStop   = findSlotBySlice("AXIS.BACKSTOP.EStop");

    // 19c. Bumpless Anti-Lunge & require_homing==1 Gate
    {
        // Write stale TargetPos=80.0 & NudgeDelta=5.0 while disabled; mockRawPos=-50000 with invert_dir=1 -> ActualPos=+5.0 in
        mech_gvl_set_float_slot(sAxTgtPos, 80.0);
        mech_gvl_set_float_slot(sAxNudge,  5.0);
        runCoSim19(2);
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxActPos) - 5.0) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - 5.0) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxNudge)) < 1e-9,
            "Suite 19: Bumpless anti-lunge failed to sync TargetPos=ActualPos (5.0) while disabled!");

        // Verify HTTP setGlobalValueFromString cannot spoof read-only AtTarget
        setGlobalValueFromString("AXIS.BACKSTOP.AtTarget", "true");
        assertSelfTest(mech_gvl_get_bool_slot(sAxAtTgt) == 0,
            "Suite 19: HTTP setGlobalValueFromString spoofed read-only AXIS.BACKSTOP.AtTarget!");

        // Enable axis in PositionChase while IsHomed==false (require_homing==1): must NOT move or lunge!
        mech_gvl_set_bool_slot(sAxEn, 1);
        mech_gvl_set_int_slot(sAxMode, AxisMode.PositionChase);
        mech_gvl_set_float_slot(sAxTgtPos, 42.0);
        runCoSim19(6);
        assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1 &&
                       mech_gvl_get_bool_slot(sAxIsHomed) == 0 &&
                       fabs(mech_gvl_get_float_slot(sAxActPos) - 5.0) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - 5.0) < 1e-6 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 0,
            "Suite 19: require_homing==1 failed to block PositionChase before homing!");
    }

    // 19d. Cross-Bus Homing (`Mode = HomeSearch` against `P1AM.DI_HOME`, calibrating `home_offset = 1.0`)
    {
        mech_gvl_set_int_slot(sAxMode, AxisMode.HomeSearch);
        runCoSim19(180);
        assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 1 &&
                       mech_gvl_get_bool_slot(sAxBusy) == 0 &&
                       fabs(mech_gvl_get_float_slot(sAxActPos) - 1.0) <= 0.02 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - mech_gvl_get_float_slot(sAxActPos)) < 1e-6,
            format("Suite 19: cross-bus HomeSearch failed (IsHomed=%d, ActualPos=%.4f)",
                mech_gvl_get_bool_slot(sAxIsHomed), mech_gvl_get_float_slot(sAxActPos)));
    }

    // 19e. Settle in PositionChase, prove ZERO "One-Scan Lie" on AtTarget/IsBusy, AND verify Single-Direction
    //      Backlash Pull-In (`pull_in_dir=-1, pull_in_dist=0.25`) + Mid-Overshoot Target Update!
    {
        mech_gvl_set_int_slot(sAxMode, AxisMode.PositionChase);
        runCoSim19(5);
        assertSelfTest(mech_gvl_get_bool_slot(sAxAtTgt) == 1 && mech_gvl_get_bool_slot(sAxBusy) == 0,
            "Suite 19: expected AtTarget==true & IsBusy==false when resting at homed position");

        // Trigger compiled Dlang Function Block to write `g.AXIS.BACKSTOP.TargetPos = 10.0` on ONE scan
        // WITHOUT stepping the mock drive yet -> prove AtTarget drops to false & IsBusy rises to true on THAT EXACT SCAN!
        mech_gvl_set_float_slot(findSlotBySlice("GENERAL.fb_cmd_tgt"), 10.0);
        mech_gvl_set_bool_slot (findSlotBySlice("GENERAL.fb_write_tgt_en"), 1);
        runSingleTaskCycle("s19_scan"); // Single PLC scan ONLY (mock drive has NOT stepped yet!)

        assertSelfTest(mech_gvl_get_bool_slot(findSlotBySlice("GENERAL.fb_seen_at_tgt")) == 1,
            "Suite 19: Function Block did not observe AtTarget==true prior to writing new TargetPos");
        assertSelfTest(mech_gvl_get_bool_slot(sAxAtTgt) == 0 && mech_gvl_get_bool_slot(sAxBusy) == 1,
            "Suite 19: ONE-SCAN LIE DETECTED — AtTarget stayed true or IsBusy stayed false on the scan TargetPos changed!");

        // Because pull_in_dir = -1 and 10.0 > 1.0 (opposite to pull_in_dir!), intermediate leg must target 10.25 in!
        stepMockCia402();
        runCoSim19(45); // Advance mid-flight to ~5..6 in
        double midPos = mech_gvl_get_float_slot(sAxActPos);
        assertSelfTest(midPos > 2.5 && midPos < 9.5 && mech_gvl_get_bool_slot(sAxAtTgt) == 0 && mech_gvl_get_bool_slot(sAxBusy) == 1,
            format("Suite 19: expected mid-overshoot travel toward 10.25, got ActualPos=%.3f", midPos));

        // Mid-overshoot TargetPos update to 12.0 in -> must redirect overshoot to 12.25 in, never flicker AtTarget at 12.25, and pull in to 12.00!
        mech_gvl_set_float_slot(sAxTgtPos, 12.0);
        double maxObservedPos = midPos;
        bool prematureAtTarget = false;
        for (int step = 0; step < 200; ++step) {
            runSingleTaskCycle("s19_scan");
            double pNow = mech_gvl_get_float_slot(sAxActPos);
            if (pNow > maxObservedPos) maxObservedPos = pNow;
            if (mech_gvl_get_bool_slot(sAxAtTgt) != 0) {
                if (fabs(pNow - 12.0) > 0.0021) prematureAtTarget = true;
                break;
            }
            stepMockCia402();
        }
        assertSelfTest(!prematureAtTarget,
            "Suite 19: AtTarget flickered true at intermediate overshoot coordinate before pulling in to 12.0!");
        assertSelfTest(maxObservedPos >= 12.248 &&
                       fabs(mech_gvl_get_float_slot(sAxActPos) - 12.0) <= 0.002 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 1 &&
                       mech_gvl_get_bool_slot(sAxBusy) == 0,
            format("Suite 19: Backlash pull-in failed (maxPos=%.4f, finalPos=%.4f, AtTarget=%d)",
                maxObservedPos, mech_gvl_get_float_slot(sAxActPos), mech_gvl_get_bool_slot(sAxAtTgt)));

        // Move in natural pull-in direction (12.0 -> 8.0, delta < 0 == pull_in_dir): ZERO overshoot below 8.0!
        mech_gvl_set_float_slot(sAxTgtPos, 8.0);
        double minObservedPos = 12.0;
        for (int step = 0; step < 120; ++step) {
            runSingleTaskCycle("s19_scan");
            double pNow = mech_gvl_get_float_slot(sAxActPos);
            if (pNow < minObservedPos) minObservedPos = pNow;
            stepMockCia402();
        }
        assertSelfTest(minObservedPos >= 7.999 &&
                       fabs(mech_gvl_get_float_slot(sAxActPos) - 8.0) <= 0.002 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 1,
            format("Suite 19: Move in pull_in_dir (-1) unexpectedly overshot below 8.0 (minPos=%.4f)", minObservedPos));
    }

    // 19f. Atomic NudgeDelta Folding + Soft Travel Envelope + Dynamic Ceilings
    {
        mech_gvl_set_float_slot(sAxNudge, -0.125);
        runSingleTaskCycle("s19_scan"); // Single scan: NudgeDelta consumed -> TargetPos=7.875, NudgeDelta=0, AtTarget=false, IsBusy=true!
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxNudge)) < 1e-9 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - 7.875) < 1e-6 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 0 &&
                       mech_gvl_get_bool_slot(sAxBusy) == 1,
            "Suite 19: Atomic NudgeDelta folding or same-scan AtTarget drop failed!");
        stepMockCia402();
        runCoSim19(15);
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxActPos) - 7.875) <= 0.002 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 1,
            "Suite 19: Axis failed to settle at nudged coordinate 7.875");

        // Soft upper clamp [0, 96] + dynamic velocity ceiling (max_vel=10.0) + default_accel substitution (<=0 -> 20.0)
        mech_gvl_set_float_slot(sAxTgtPos,  250.0);
        mech_gvl_set_float_slot(sAxProfVel, 999.0);
        mech_gvl_set_float_slot(sAxProfAcc, -5.0);
        runSingleTaskCycle("s19_scan");
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxTgtPos)  - 96.0) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxProfVel) - 10.0) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxProfAcc) - 20.0) < 1e-6,
            "Suite 19: Soft travel envelope or dynamic velocity/accel clamping failed!");
        // Restore target back to current position
        mech_gvl_set_float_slot(sAxTgtPos, mech_gvl_get_float_slot(sAxActPos));
        stepMockCia402();
        runCoSim19(5);
    }

    // 19g. Directional Limit Switch (`LimNeg` active-low NC), `ManualLease` Bumpless Release, & Active-Low `EStop`
    {
        double posAtLim = mech_gvl_get_float_slot(sAxActPos);
        // Open NC LimNeg wire (`P1AM.DI_LIM_NEG = false` with `pin_lim_neg_invert = 1` -> `LimNeg == true`!)
        mech_gvl_set_bool_slot(findSlotBySlice("P1AM.DI_LIM_NEG"), 0);
        mech_gvl_set_float_slot(sAxTgtPos, posAtLim - 3.0); // Attempt negative travel into tripped LimNeg
        runCoSim19(5);
        assertSelfTest(mech_gvl_get_bool_slot(sAxLimNeg) == 1 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - posAtLim) < 1e-6 &&
                       fabs(mech_gvl_get_float_slot(sAxActPos) - posAtLim) < 1e-6,
            "Suite 19: Active-low LimNeg failed to block negative target!");

        // Positive backoff target (`posAtLim + 1.0`) MUST be permitted while LimNeg is active!
        mech_gvl_set_float_slot(sAxTgtPos, posAtLim + 1.0);
        runCoSim19(40);
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxActPos) - (posAtLim + 1.0)) <= 0.002,
            "Suite 19: Directional LimNeg blocked positive backoff move off the limit switch!");
        mech_gvl_set_bool_slot(findSlotBySlice("P1AM.DI_LIM_NEG"), 1); // Restore NC LimNeg

        // Engage ManualLease -> manually jog underlying MOTION.AXIS0 -> release ManualLease -> verify ZERO lunge!
        mech_gvl_set_bool_slot(sAxLease, 1);
        mech_gvl_set_int_slot  (findSlotBySlice("MOTION.AXIS0.Mode"),   3);
        mech_gvl_set_float_slot(findSlotBySlice("MOTION.AXIS0.JogVel"), 20_000.0);
        mech_gvl_set_bool_slot (findSlotBySlice("MOTION.AXIS0.JogRev"), 1);
        runCoSim19(10);
        mech_gvl_set_bool_slot (findSlotBySlice("MOTION.AXIS0.JogRev"), 0);
        runCoSim19(2);
        double posAfterManual = mech_gvl_get_float_slot(sAxActPos);
        assertSelfTest(posAfterManual > posAtLim + 1.2 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - posAfterManual) < 1e-6,
            "Suite 19: ManualLease blocked manual jog or failed to track TargetPos = ActualPos!");

        mech_gvl_set_bool_slot(sAxLease, 0); // Release ManualLease
        runCoSim19(5);
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxActPos) - posAfterManual) < 1e-6 &&
                       mech_gvl_get_bool_slot(sAxAtTgt) == 1,
            "Suite 19: Releasing ManualLease caused axis lunge!");

        // Open NC E-Stop loop (`P1AM.DI_ESTOP = false` with `pin_estop_invert = 1` -> `EStop == true`!)
        mech_gvl_set_float_slot(sAxNudge, 2.0);
        mech_gvl_set_bool_slot(findSlotBySlice("P1AM.DI_ESTOP"), 0);
        runCoSim19(2);
        assertSelfTest(mech_gvl_get_bool_slot(sAxEStop) == 1 &&
                       mech_gvl_get_bool_slot(sAxIsEn) == 0 &&
                       mech_gvl_get_bool_slot(sAxFaulted) == 1 &&
                       mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.Enable")) == 0 &&
                       mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.QuickStop")) == 1 &&
                       fabs(mech_gvl_get_float_slot(sAxNudge)) < 1e-9 &&
                       fabs(mech_gvl_get_float_slot(sAxTgtPos) - mech_gvl_get_float_slot(sAxActPos)) < 1e-6,
            "Suite 19: Active-low EStop interlock failed to disarm channel and zero NudgeDelta!");
    }
}

// =========================================================================
// SUITE 20: IEC 60204-1 Fieldbus Auto-Recovery, Armed BusLoss Fault (0xFF01)
//           & Slave Reboot Homing Invalidation (`boot_gen` in Ready._pad1)
// =========================================================================
private void testAxisSupervisorBusLossFaultAndBootGen(string workDir) {
    import core.stdc.string : strlen;
    import runtime.axis_supervisor : AxisMode, AXIS_FAULT_COMM_LOSS;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import scheduler : g_tasks, g_task_mutex, PlcTask, quiesceAllTaskThreads, runSingleTaskCycle;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : handleMainRequest, g_http_state_initialized;

    static void writeSidecarSlot20(MechShmLayout* shm, string tagRef, double numVal, long intVal, const(char)* cStrVal, ubyte qual = GVL_QUALITY_GOOD, uint pad1 = 0U) {
        int idx = shmFindSlotBySlice(shm, tagRef, true);
        if (idx < 0) return;
        auto slot = &shm.globals[idx];
        shmBeginSlotWrite(slot);
        slot.quality    = qual;
        slot.dirty      = 1;
        atomicStore(slot.aux_u32, pad1);
        slot.updated_ns = monotonicNs();
        slot.num_val    = numVal;
        slot.int_val    = intVal;
        if (cStrVal !is null) {
            memset(slot.str_val.ptr, 0, slot.str_val.sizeof);
            size_t sl = strlen(cStrVal);
            if (sl > 239) sl = 239;
            if (sl > 0) memcpy(slot.str_val.ptr, cStrVal, sl);
        }
        shmEndSlotWrite(slot);
    }

    string s20Root = buildPath(workDir, "s20_busloss");
    mkdirRecurse(s20Root);
    string dbPath  = buildPath(s20Root, "busloss.sqlite");
    string shmPath = buildPath(s20Root, "mech_gvl_s20");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 20: failed creating temp SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 20: mmap failed");

    auto   prevShm    = g_mech_shm;
    auto   prevDb     = g_db;
    string prevTok    = g_local_api_token;
    bool   prevHttpIn = g_http_state_initialized;

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    sqlite3* s20Db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &s20Db) == SQLITE_OK && s20Db !is null, "Suite 20: sqlite3_open failed");

    g_mech_shm = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db = s20Db;
    g_http_state_initialized = true;
    g_local_api_token = "s20_admin_tok_0123456789abcdef";

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetShmGlobals();
        g_db = prevDb;
        if (s20Db !is null) sqlite3_close(s20Db);
        g_mech_shm = prevShm;
        g_local_api_token = prevTok;
        g_http_state_initialized = prevHttpIn;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(g_db);
    resetShmGlobals();
    hydrateFromActiveDb(true);

    // Configure BACKSTOP with require_homing = 1, home_offset = 2.0 in, pulses_per_unit = 10000.0
    {
        HttpRequest req;
        req.method  = "POST";
        req.path    = "/api/axes/save";
        req.clientIp = "127.0.0.1";
        req.headers["host"] = "127.0.0.1:12000";
        req.headers["origin"] = "http://127.0.0.1:12000";
        req.headers["x-mech-token"] = g_local_api_token;
        req.bodyStr = `{
            "name":"BACKSTOP",
            "enabled_cfg":1,
            "motion_axis_idx":0,
            "units":"in",
            "pulses_per_unit":10000.0,
            "invert_dir":0,
            "in_pos_deadband":0.002,
            "pull_in_dir":0,
            "pull_in_dist":0.25,
            "soft_min":0.0,
            "soft_max":96.0,
            "default_vel":4.0,
            "max_vel":10.0,
            "default_accel":20.0,
            "max_accel":50.0,
            "default_decel":20.0,
            "max_decel":50.0,
            "pin_home_tag":"",
            "require_homing":1,
            "home_offset":2.0
        }`;
        req.rawBody = cast(ubyte[])req.bodyStr.dup;
        auto resp = handleMainRequest(req, false);
        assertSelfTest(resp.status == 200, "Suite 20: POST /api/axes/save failed");
    }

    PlcTask s20Task;
    s20Task.task_name   = "s20_scan";
    s20Task.interval_ms = 10.0;
    s20Task.enabled     = true;
    synchronized (g_task_mutex) { g_tasks = [s20Task]; }

    bool   mockBusUp   = true;
    uint   mockBootGen = 1U;
    double mockRawPos  = 10_000.0; // 1.0 in before homing

    auto syncMockBus = () {
        if (mockBusUp) {
            bool drvEn = mech_gvl_get_bool_slot(findSlotBySlice("MOTION.AXIS0.Enable")) != 0;
            if (drvEn && mech_gvl_get_int_slot(findSlotBySlice("MOTION.AXIS0.Mode")) == 1) {
                double tp = mech_gvl_get_float_slot(findSlotBySlice("MOTION.AXIS0.TargetPos"));
                double pv = mech_gvl_get_float_slot(findSlotBySlice("MOTION.AXIS0.ProfileVel")) * 0.025;
                if (tp > mockRawPos + pv) mockRawPos += pv;
                else if (tp < mockRawPos - pv) mockRawPos -= pv;
                else mockRawPos = tp;
            }
            static long s20HbSeq = 0;
            ++s20HbSeq;
            writeSidecarSlot20(g_mech_shm, "MOTION.ECAT.Heartbeat",      cast(double)s20HbSeq, s20HbSeq, "1");
            writeSidecarSlot20(g_mech_shm, "MOTION.ECAT.BusUp",          1.0, 1, "true");
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Ready",         1.0, 1, "true",  GVL_QUALITY_GOOD, mockBootGen);
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Enabled",       drvEn ? 1.0 : 0.0, drvEn ? 1 : 0, drvEn ? "true" : "false");
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Fault",         0.0, 0, "false");
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.TargetReached", 1.0, 1, "true");
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.ActualPos",     mockRawPos, cast(long)mockRawPos, "0");
        } else {
            // Mirror mech-ethercat offline cycle: disarm MOTION.AXIS0.Enable, BusUp=false, Fault=true, STALE Ready/ActualPos
            mech_gvl_set_bool_slot(findSlotBySlice("MOTION.AXIS0.Enable"), 0);
            writeSidecarSlot20(g_mech_shm, "MOTION.ECAT.BusUp",          0.0, 0, "false");
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Ready",         0.0, 0, "false", GVL_QUALITY_STALE, mockBootGen);
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Enabled",       0.0, 0, "false", GVL_QUALITY_STALE);
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.Fault",         1.0, 1, "true",  GVL_QUALITY_GOOD);
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.TargetReached", 0.0, 0, "false", GVL_QUALITY_STALE);
            writeSidecarSlot20(g_mech_shm, "MOTION.AXIS0.ActualPos",     mockRawPos, cast(long)mockRawPos, "0", GVL_QUALITY_STALE);
        }
    };

    auto runScans20 = (int n) {
        for (int i = 0; i < n; ++i) {
            syncMockBus();
            runSingleTaskCycle("s20_scan");
        }
    };

    int sAxEn      = findSlotBySlice("AXIS.BACKSTOP.Enable");
    int sAxFr      = findSlotBySlice("AXIS.BACKSTOP.FaultReset");
    int sAxMode    = findSlotBySlice("AXIS.BACKSTOP.Mode");
    int sAxTgtPos  = findSlotBySlice("AXIS.BACKSTOP.TargetPos");
    int sAxNudge   = findSlotBySlice("AXIS.BACKSTOP.NudgeDelta");
    int sAxActPos  = findSlotBySlice("AXIS.BACKSTOP.ActualPos");
    int sAxIsEn    = findSlotBySlice("AXIS.BACKSTOP.IsEnabled");
    int sAxIsHomed = findSlotBySlice("AXIS.BACKSTOP.IsHomed");
    int sAxFaulted = findSlotBySlice("AXIS.BACKSTOP.IsFaulted");
    int sAxFltCode = findSlotBySlice("AXIS.BACKSTOP.FaultCode");
    int sMotEn     = findSlotBySlice("MOTION.AXIS0.Enable");

    // 20a. Unarmed Bus Drop (`Enable == false`, `BusUp: true -> false -> true`, encoder shifted while offline)
    //      MUST auto-recover to clean fault-free disarmed standby (`IsFaulted == false`, `FaultCode == 0`, `TargetPos == ActualPos`)!
    runScans20(2);
    mockBusUp  = false;
    mockRawPos = 35_000.0; // Shaft moved manually to 3.5 in while unplugged
    runScans20(3);
    assertSelfTest(mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxIsEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxFaulted) == 0 &&
                   mech_gvl_get_int_slot(sAxFltCode) == 0 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - 3.5) < 1e-6,
        "Suite 20a: Unarmed bus drop unexpectedly latched a fault or failed bumpless tracking!");

    mockBusUp = true;
    runScans20(2);
    assertSelfTest(mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxFaulted) == 0 &&
                   mech_gvl_get_int_slot(sAxFltCode) == 0 &&
                   fabs(mech_gvl_get_float_slot(sAxActPos) - 3.5) < 1e-6 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - 3.5) < 1e-6,
        "Suite 20a: Unarmed bus recovery failed fault-free bumpless standby!");

    // 20b. Home Calibration -> Armed PositionChase -> Armed Bus Drop (`Enable == true`, `BusUp: true -> false`)
    //      MUST disarm `Enable = false`, latch `FaultCode = 0xFF01`, persist across `BusUp -> true`, and clear ONLY on `FaultReset`!
    mech_gvl_set_bool_slot(sAxEn, 1);
    mech_gvl_set_int_slot(sAxMode, AxisMode.HomeSearch);
    runScans20(3);
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 1 &&
                   fabs(mech_gvl_get_float_slot(sAxActPos) - 2.0) < 1e-6,
        "Suite 20b: Bench HomeSearch failed to calibrate home_offset=2.0!");

    mech_gvl_set_int_slot(sAxMode, AxisMode.PositionChase);
    mech_gvl_set_float_slot(sAxTgtPos, 6.0);
    runScans20(10);
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1 && mech_gvl_get_float_slot(sAxActPos) > 2.2,
        format("Suite 20b: Armed PositionChase failed to begin motion (isEn=%d actPos=%.3f)",
            mech_gvl_get_bool_slot(sAxIsEn), mech_gvl_get_float_slot(sAxActPos)));

    // Unplug cable mid-move while armed (`Enable == true`) with pending NudgeDelta!
    mockBusUp  = false;
    mockRawPos = 42_000.0;
    mech_gvl_set_float_slot(sAxNudge, 1.5);
    runScans20(1);
    assertSelfTest(mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sMotEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxIsEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxFaulted) == 1 &&
                   mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS &&
                   fabs(mech_gvl_get_float_slot(sAxNudge)) < 1e-9 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - mech_gvl_get_float_slot(sAxActPos)) < 1e-6,
        format("Suite 20b: Armed BusLoss failed to disarm & latch 0xFF01 (en=%d flt=%d code=0x%X)",
            mech_gvl_get_bool_slot(sAxEn), mech_gvl_get_bool_slot(sAxFaulted), mech_gvl_get_int_slot(sAxFltCode)));

    // Pulsing FaultReset while BusUp == false MUST NOT clear latched 0xFF01 fault!
    mech_gvl_set_bool_slot(sAxFr, 1);
    runScans20(1);
    mech_gvl_set_bool_slot(sAxFr, 0);
    runScans20(1);
    assertSelfTest(mech_gvl_get_bool_slot(sAxFaulted) == 1 &&
                   mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS,
        "Suite 20b: FaultReset prematurely cleared 0xFF01 while BusUp was still false!");

    // Reconnect cable (`BusUp -> true` without slave reboot: `boot_gen` still 1) -> 0xFF01 MUST persist & block Enable!
    mockBusUp = true;
    runScans20(2);
    mech_gvl_set_bool_slot(sAxEn, 1); // Attempt to re-arm before FaultReset
    runScans20(1);
    assertSelfTest(mech_gvl_get_bool_slot(sAxFaulted) == 1 &&
                   mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS &&
                   mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sMotEn) == 0,
        "Suite 20b: Latched 0xFF01 BusLoss fault did not persist or allowed Enable=true before FaultReset!");

    // Explicit FaultReset pulse while BusUp == true -> clears 0xFF01 cleanly while keeping Enable == false & IsHomed == true!
    mech_gvl_set_bool_slot(sAxFr, 1);
    runScans20(1);
    mech_gvl_set_bool_slot(sAxFr, 0);
    runScans20(1);
    assertSelfTest(mech_gvl_get_bool_slot(sAxFaulted) == 0 &&
                   mech_gvl_get_int_slot(sAxFltCode) == 0 &&
                   mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sAxIsHomed) == 1 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - mech_gvl_get_float_slot(sAxActPos)) < 1e-6,
        "Suite 20b: Explicit FaultReset with BusUp==true failed to clear 0xFF01 cleanly!");

    // 20c. Slave Power-Cycle / Tier-2 Reboot (`boot_gen: 1 -> 2` in `MOTION.AXIS0.Ready._pad1`)
    //      MUST immediately invalidate `IsHomed = false` & block `PositionChase` (`require_homing == 1`)!
    mockBootGen = 2U;
    mockRawPos  = 0.0; // Drive volatile 0x6064 counter wiped to 0 on power cycle
    runScans20(2);
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 0 &&
                   fabs(mech_gvl_get_float_slot(sAxActPos) - 0.0) < 1e-6 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - 0.0) < 1e-6,
        "Suite 20c: Slave boot_gen increment (1 -> 2) failed to invalidate IsHomed and zero software offset!");

    mech_gvl_set_bool_slot(sAxEn, 1);
    mech_gvl_set_int_slot(sAxMode, AxisMode.PositionChase);
    mech_gvl_set_float_slot(sAxTgtPos, 25.0);
    runScans20(4);
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 0 &&
                   fabs(mech_gvl_get_float_slot(sAxActPos) - 0.0) < 1e-6 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtPos) - 0.0) < 1e-6,
        "Suite 20c: PositionChase was NOT blocked after slave reboot invalidated IsHomed!");
}

// ============================================================================
// SUITE 21: Hardware Patchbay — Mechanical Ratio Calculator, @nogc Flick-to-Bind
//           Edge Ring Buffer, Stage Diff/Conflict Guard & IEC 60204-1 Deploy
// ============================================================================
private void testPatchbayCalcEdgesStageAndDeploy(string workDir, string repoRootCwd) {
    import std.file : readText, writeFile = write;
    import std.string : indexOf, split;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import scheduler : g_tasks, g_task_mutex, quiesceAllTaskThreads;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token, g_exec_root_override, g_workspace_root_cached;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : HttpRequest, HttpResponse, handleMainRequest, g_http_state_initialized;
    import runtime.axis_supervisor :
        computeMechanicalPulsesPerUnit,
        axisSupervisorIngress,
        axisSupervisorEgress;
    import runtime.patchbay :
        resetPatchbayEdgesForTest,
        patchbayScanDigitalInputEdges,
        g_patchbay_ecat_conf_override,
        g_patchbay_discovery_json_override,
        g_patchbay_dry_apply_ecat_conf;

    // ------------------------------------------------------------------------
    // 21a. Mechanical Ratio Calculator Precision & Zero-Denominator Rejection
    // ------------------------------------------------------------------------
    {
        double ppu = 0.0;
        string err;
        // 10000 steps/rev * (30 : 1) / 4.5 in == 66666.66666666667 pulses/in
        assertSelfTest(computeMechanicalPulsesPerUnit(10_000.0, 30.0, 1.0, 4.5, ppu, err),
            "Suite 21a: 10000 * 30:1 / 4.5 should succeed: " ~ err);
        assertSelfTest(fabs(ppu - (300_000.0 / 4.5)) < 1e-9,
            format("Suite 21a: expected 66666.6666666667, got %.10f", ppu));

        // 10000 steps/rev * (30 : 1) / 1.0 rev == 300000.0 pulses/rev
        assertSelfTest(computeMechanicalPulsesPerUnit(10_000.0, 30.0, 1.0, 1.0, ppu, err) &&
                       fabs(ppu - 300_000.0) < 1e-9,
            format("Suite 21a: expected 300000.0 pulses/rev, got %.6f", ppu));

        // Zero / negative denominator & factor rejection
        assertSelfTest(!computeMechanicalPulsesPerUnit(10_000.0, 30.0, 0.0, 4.5, ppu, err) && err.length > 0,
            "Suite 21a: gear_ratio_den == 0 must be rejected");
        assertSelfTest(!computeMechanicalPulsesPerUnit(10_000.0, 30.0, 1.0, 0.0, ppu, err) && err.length > 0,
            "Suite 21a: lead_per_rev == 0 must be rejected");
        assertSelfTest(!computeMechanicalPulsesPerUnit(-10_000.0, 30.0, 1.0, 1.0, ppu, err) && err.length > 0,
            "Suite 21a: negative drive_steps_per_rev must be rejected");
    }

    // Isolated ephemeral SQLite + SHM + mock ethercat.conf / discovery JSON
    string s21Root  = buildPath(workDir, "s21_patchbay");
    mkdirRecurse(s21Root);
    string dbPath   = buildPath(s21Root, "patchbay.sqlite");
    string shmPath  = buildPath(s21Root, "mech_gvl_s21");
    string ecatConf = buildPath(s21Root, "ethercat.conf");
    string discJson = buildPath(s21Root, "ethercat_discovery.json");

    writeFile(ecatConf,
        "MECH_ECAT_IFACE=auto\n" ~
        "MECH_ECAT_CYCLE_US=1000\n" ~
        "MECH_ECAT_MOTOR_CURRENT_MA=0\n" ~
        "MECH_ECAT_STEPS_PER_REV=10000\n");

    writeFile(discJson, `{
        "ok": true,
        "configured_iface": "auto",
        "active_iface": "enp8s0",
        "bus_up": true,
        "slave_count": 1,
        "candidate_ifaces": ["enp8s0"],
        "slaves": [{
            "slot": 1,
            "name": "ECR60",
            "vendor": "Rtelligent",
            "model": "ECR60",
            "drive_class": "open_loop_stepper",
            "al_state": "OP",
            "steps_per_rev": 10000,
            "motor_current_ma": 2800,
            "min_current_ma": 500,
            "max_current_ma": 6000
        }]
    }`);

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 21: failed creating temp SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 21: mmap failed");

    auto   prevShm      = g_mech_shm;
    auto   prevDb       = g_db;
    string prevTok      = g_local_api_token;
    bool   prevHttpIn   = g_http_state_initialized;
    string prevWsCached = g_workspace_root_cached;
    string prevExecOvr  = g_exec_root_override;
    string prevConfOvr  = g_patchbay_ecat_conf_override;
    string prevDiscOvr  = g_patchbay_discovery_json_override;
    bool   prevDryApply = g_patchbay_dry_apply_ecat_conf;

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    sqlite3* s21Db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &s21Db) == SQLITE_OK && s21Db !is null, "Suite 21: sqlite3_open failed");

    g_mech_shm                         = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic            = MECH_SHM_MAGIC;
    g_mech_shm.header.version_         = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen       = 1;
    g_db                               = s21Db;
    g_http_state_initialized           = true;
    g_local_api_token                  = "s21_admin_tok_0123456789abcdef";
    g_exec_root_override               = repoRootCwd;
    g_workspace_root_cached            = "";
    g_patchbay_ecat_conf_override      = ecatConf;
    g_patchbay_discovery_json_override = discJson;
    g_patchbay_dry_apply_ecat_conf     = true;

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetPatchbayEdgesForTest();
        resetShmGlobals();
        g_patchbay_ecat_conf_override      = prevConfOvr;
        g_patchbay_discovery_json_override = prevDiscOvr;
        g_patchbay_dry_apply_ecat_conf     = prevDryApply;
        g_exec_root_override               = prevExecOvr;
        g_workspace_root_cached            = prevWsCached;
        g_db                               = prevDb;
        if (s21Db !is null) sqlite3_close(s21Db);
        g_mech_shm                         = prevShm;
        g_local_api_token                  = prevTok;
        g_http_state_initialized           = prevHttpIn;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(g_db);
    resetShmGlobals();
    resetPatchbayEdgesForTest();
    hydrateFromActiveDb(true);

    HttpResponse callApi21(string method, string pathWithQuery, string jsonBody = "") {
        HttpRequest req;
        req.method  = method;
        auto qIdx   = pathWithQuery.indexOf("?");
        if (qIdx >= 0) {
            req.path = pathWithQuery[0 .. qIdx];
            foreach (pair; pathWithQuery[qIdx + 1 .. $].split("&")) {
                auto eq = pair.indexOf("=");
                if (eq > 0) req.queryParams[pair[0 .. eq]] = pair[eq + 1 .. $];
            }
        } else {
            req.path = pathWithQuery;
        }
        req.clientIp                = "127.0.0.1";
        req.headers["host"]         = "127.0.0.1:12000";
        req.headers["origin"]       = "http://127.0.0.1:12000";
        req.headers["x-mech-token"] = g_local_api_token;
        req.bodyStr                 = jsonBody;
        req.rawBody                 = cast(ubyte[])jsonBody.dup;
        return handleMainRequest(req, false);
    }

    // ------------------------------------------------------------------------
    // 21b. @nogc Digital Input Edge Ring Buffer + NC vs NO Polarity Inference
    // ------------------------------------------------------------------------
    int sIn3 = registerOrUpdateGlobal("AXIS0.In3", "bool", "true",  0, "ECR60 IN3 NC limit", "00:00:00", "true",  0, false, false, "MOTION", "read_only");
    int sDi2 = registerOrUpdateGlobal("di_2",      "bool", "false", 0, "Local NO sensor",    "00:00:00", "false", 0, false, false, "IO",     "read_only");
    assertSelfTest(sIn3 >= 0 && sDi2 >= 0, "Suite 21b: failed registering MOTION.AXIS0.In3 / IO.di_2");

    mech_gvl_set_bool_slot(sIn3, 1); // NC resting HIGH (1)
    mech_gvl_set_bool_slot(sDi2, 0); // NO resting LOW (0)
    resetPatchbayEdgesForTest();

    ulong tBase = monotonicNs();
    // Baseline scan (learns resting states: In3=1, di_2=0; emits 0 edges)
    patchbayScanDigitalInputEdges(g_mech_shm, tBase);

    // Flick NC switch MOTION.AXIS0.In3: 1 -> 0 -> 1
    mech_gvl_set_bool_slot(sIn3, 0);
    patchbayScanDigitalInputEdges(g_mech_shm, tBase + 5_000_000UL);
    mech_gvl_set_bool_slot(sIn3, 1);
    patchbayScanDigitalInputEdges(g_mech_shm, tBase + 25_000_000UL);

    // Flick NO switch IO.di_2: 0 -> 1 -> 0
    mech_gvl_set_bool_slot(sDi2, 1);
    patchbayScanDigitalInputEdges(g_mech_shm, tBase + 40_000_000UL);
    mech_gvl_set_bool_slot(sDi2, 0);
    patchbayScanDigitalInputEdges(g_mech_shm, tBase + 60_000_000UL);

    {
        auto eResp = callApi21("GET", "/api/patchbay/recent-edges?since_ms=0");
        assertSelfTest(eResp.status == 200, "Suite 21b: GET /api/patchbay/recent-edges failed");
        auto ej = parseJSON(cast(string)eResp.bodyBytes);
        assertSelfTest(ej["ok"].type == JSONType.true_, "Suite 21b: recent-edges ok != true");
        auto edges = ej["edges"].array;
        assertSelfTest(edges.length == 4, format("Suite 21b: expected 4 switch edges, got %d", edges.length));

        // Both press (1->0) and release (0->1) of NC switch MOTION.AXIS0.In3 must infer Active-Low == true!
        assertSelfTest(edges[0]["tag_name"].str == "MOTION.AXIS0.In3" &&
                       edges[0]["old_val"].type == JSONType.true_ &&
                       edges[0]["new_val"].type == JSONType.false_ &&
                       edges[0]["inferred_active_low"].type == JSONType.true_,
            "Suite 21b: NC press edge (1->0) failed to infer active_low=true: " ~ edges[0].toString());
        assertSelfTest(edges[1]["tag_name"].str == "MOTION.AXIS0.In3" &&
                       edges[1]["inferred_active_low"].type == JSONType.true_,
            "Suite 21b: NC release edge (0->1) failed to preserve active_low=true: " ~ edges[1].toString());

        // Both press (0->1) and release (1->0) of NO switch IO.di_2 must infer Active-Low == false!
        assertSelfTest(edges[2]["tag_name"].str == "IO.di_2" &&
                       edges[2]["old_val"].type == JSONType.false_ &&
                       edges[2]["new_val"].type == JSONType.true_ &&
                       edges[2]["inferred_active_low"].type == JSONType.false_,
            "Suite 21b: NO press edge (0->1) failed to infer active_low=false: " ~ edges[2].toString());
        assertSelfTest(edges[3]["tag_name"].str == "IO.di_2" &&
                       edges[3]["inferred_active_low"].type == JSONType.false_,
            "Suite 21b: NO release edge (1->0) failed to preserve active_low=false: " ~ edges[3].toString());
    }

    // ------------------------------------------------------------------------
    // 21c. /api/patchbay/state + /api/patchbay/stage Diff & Duplicate-Channel Guard
    // ------------------------------------------------------------------------
    {
        auto uiResp = callApi21("GET", "/");
        string uiHtml = cast(string)uiResp.bodyBytes;
        assertSelfTest(uiResp.status == 200 &&
                       uiHtml.indexOf("view-hardware-patchbay") >= 0 &&
                       uiHtml.indexOf("patchbay-wires-layer") >= 0 &&
                       uiHtml.indexOf("patchbay-drag-layer") >= 0 &&
                       uiHtml.indexOf("mod_patchbay.js") >= 0,
            "Suite 21c: :12000 HTML missing Hardware Patchbay SVG wire layers or JS module");
        auto pbJsResp = callApi21("GET", "/ui/modules/mod_patchbay.js");
        string pbJs = cast(string)pbJsResp.bodyBytes;
        assertSelfTest(pbJsResp.status == 200 &&
                       pbJs.indexOf("http://www.w3.org/2000/svg") >= 0 &&
                       pbJs.indexOf("createElementNS") >= 0 &&
                       pbJs.indexOf("document.createElement(") < 0,
            "Suite 21c: mod_patchbay.js missing strict SVG createElementNS wire builder");

        auto stResp = callApi21("GET", "/api/patchbay/state");
        assertSelfTest(stResp.status == 200, "Suite 21c: GET /api/patchbay/state failed");
        auto sj = parseJSON(cast(string)stResp.bodyBytes);
        assertSelfTest(sj["ok"].type == JSONType.true_ &&
                       sj["drives"].array.length >= 1 &&
                       sj["drives"].array[0]["model"].str == "ECR60" &&
                       sj["axes"].array.length == 1 &&
                       sj["axes"].array[0]["name"].str == "BACKSTOP",
            "Suite 21c: /api/patchbay/state missing ECR60 drive or BACKSTOP axis");

        // Duplicate drive-channel conflict: BACKSTOP and GAUGE both binding motion_axis_idx=0 must fail stage!
        auto dupResp = callApi21("POST", "/api/patchbay/stage", `{
            "axes": [
                {"name": "BACKSTOP", "enabled_cfg": 1, "motion_axis_idx": 0, "units": "in", "pulses_per_unit": 10000},
                {"name": "GAUGE",    "enabled_cfg": 1, "motion_axis_idx": 0, "units": "in", "pulses_per_unit": 10000}
            ]
        }`);
        auto dupJ = parseJSON(cast(string)dupResp.bodyBytes);
        assertSelfTest(dupJ["valid"].type == JSONType.false_ && dupJ["errors"].array.length >= 1,
            "Suite 21c: duplicate motion_axis_idx conflict was NOT rejected by /api/patchbay/stage!");

        // Zero denominator in mechanical calculator must also fail stage!
        auto zeroDenResp = callApi21("POST", "/api/patchbay/stage", `{
            "axes": [{
                "name": "BACKSTOP",
                "enabled_cfg": 1,
                "motion_axis_idx": 0,
                "mech_calc_enabled": 1,
                "drive_steps_per_rev": 10000,
                "gear_ratio_num": 30,
                "gear_ratio_den": 0,
                "lead_per_rev": 4.5
            }]
        }`);
        auto zeroDenJ = parseJSON(cast(string)zeroDenResp.bodyBytes);
        assertSelfTest(zeroDenJ["valid"].type == JSONType.false_,
            "Suite 21c: zero gear_ratio_den was NOT rejected by /api/patchbay/stage!");
    }

    string validDeployPayload = `{
        "ethercat": {
            "configured_iface": "auto",
            "motor_current_ma": 3800,
            "steps_per_rev": 10000
        },
        "axes": [{
            "name": "BACKSTOP",
            "enabled_cfg": 1,
            "motion_axis_idx": 0,
            "units": "in",
            "mech_calc_enabled": 1,
            "drive_steps_per_rev": 10000.0,
            "gear_ratio_num": 30.0,
            "gear_ratio_den": 1.0,
            "lead_per_rev": 4.5,
            "motor_current_ma": 3800,
            "soft_min": 0.0,
            "soft_max": 96.0,
            "default_vel": 3.0,
            "max_vel": 12.0,
            "default_accel": 15.0,
            "max_accel": 50.0,
            "default_decel": 15.0,
            "max_decel": 50.0,
            "pin_home_tag": "MOTION.AXIS0.In3",
            "pin_home_invert": 1,
            "pin_lim_neg_tag": "IO.di_2",
            "pin_lim_neg_invert": 0
        }],
        "nodes": [
            {"node_id": "ecat_drive_0", "node_type": "ecat_drive", "pos_x": 80, "pos_y": 64},
            {"node_id": "axis_BACKSTOP", "node_type": "axis_supervisor", "pos_x": 608, "pos_y": 80},
            {"node_id": "remote_ip_1", "node_type": "remote_ip", "pos_x": 608, "pos_y": 384,
             "meta": {"name": "P1AM_RACK_1", "ip": "192.0.2.55", "port": 502, "protocol": "MODBUS_TCP"}}
        ]
    }`;

    {
        auto stgResp = callApi21("POST", "/api/patchbay/stage", validDeployPayload);
        assertSelfTest(stgResp.status == 200, "Suite 21c: POST /api/patchbay/stage returned non-200");
        auto stgJ = parseJSON(cast(string)stgResp.bodyBytes);
        assertSelfTest(stgJ["valid"].type == JSONType.true_ &&
                       stgJ["requires_ecat_restart"].type == JSONType.true_ &&
                       stgJ["diff"].array.length >= 4,
            "Suite 21c: valid stage plan did not produce expected diffs: " ~ stgJ.toString());

        // Verify /stage is strictly dry-run (ethercat.conf & pulses_per_unit untouched before /deploy)
        assertSelfTest(readText(ecatConf).indexOf("MECH_ECAT_MOTOR_CURRENT_MA=0") >= 0,
            "Suite 21c: /api/patchbay/stage mutated ethercat.conf prematurely!");
    }

    // ------------------------------------------------------------------------
    // 21d. IEC 60204-1 Armed-Axis Deploy Guard + Bumpless Live In-Process Deploy
    // ------------------------------------------------------------------------
    int sBusUp    = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    int sMotRdy   = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    int sMotEn    = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
    int sMotCmdEn = mech_gvl_find_slot("MOTION.AXIS0.Enable");
    int sMotActP  = mech_gvl_find_slot("MOTION.AXIS0.ActualPos");
    int sAxEn     = mech_gvl_find_slot("AXIS.BACKSTOP.Enable");
    int sAxIsEn   = mech_gvl_find_slot("AXIS.BACKSTOP.IsEnabled");
    int sAxActP   = mech_gvl_find_slot("AXIS.BACKSTOP.ActualPos");
    int sAxTgtP   = mech_gvl_find_slot("AXIS.BACKSTOP.TargetPos");
    int sAxHomeSw = mech_gvl_find_slot("AXIS.BACKSTOP.HomeSwitch");
    int sAxLimNeg = mech_gvl_find_slot("AXIS.BACKSTOP.LimNeg");

    if (sBusUp < 0) sBusUp = registerOrUpdateGlobal("ECAT.BusUp", "bool", "true", 0, "Bus up", "00:00:00", "true", 0, false, false, "MOTION", "read_only");
    assertSelfTest(sMotEn >= 0 && sAxEn >= 0 && sAxActP >= 0 && sAxTgtP >= 0,
        "Suite 21d: missing MOTION.AXIS0 / AXIS.BACKSTOP slots");

    // Arm BACKSTOP at 200,000 raw pulses (= 20.0 in under initial 10,000 pulses/in)
    int sHb21 = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    if (sHb21 >= 0) {
        auto hbSl = &g_mech_shm.globals[sHb21];
        shmBeginSlotWrite(hbSl);
        hbSl.num_val    = 1.0;
        hbSl.int_val    = 1;
        hbSl.updated_ns = monotonicNs();
        hbSl.quality    = GVL_QUALITY_GOOD;
        shmEndSlotWrite(hbSl);
    }
    mech_gvl_set_bool_slot(sBusUp, 1);
    mech_gvl_set_bool_slot(sMotRdy, 1);
    mech_gvl_set_bool_slot(sMotEn, 1);
    mech_gvl_set_float_slot(sMotActP, 200_000.0);
    mech_gvl_set_bool_slot(sAxEn, 1);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1 &&
                   fabs(mech_gvl_get_float_slot(sAxActP) - 20.0) < 1e-6,
        "Suite 21d: failed arming BACKSTOP at 20.0 in before deploy guard test");

    // Attempt deploy while armed WITHOUT disarm_armed -> MUST refuse with HTTP 409!
    {
        auto blockedResp = callApi21("POST", "/api/patchbay/deploy", validDeployPayload);
        assertSelfTest(blockedResp.status == 409,
            format("Suite 21d: expected HTTP 409 when deploying to armed axis, got %d (%s)",
                blockedResp.status, cast(string)blockedResp.bodyBytes));
        auto bj = parseJSON(cast(string)blockedResp.bodyBytes);
        assertSelfTest("code" in bj && bj["code"].str == "AXIS_ARMED",
            "Suite 21d: expected code=='AXIS_ARMED' on 409 response");
    }

    // Disarm BACKSTOP cleanly at 200,000 pulses, then deploy live in-process!
    mech_gvl_set_bool_slot(sAxEn, 0);
    mech_gvl_set_bool_slot(sMotCmdEn, 0);
    mech_gvl_set_bool_slot(sMotEn, 0);
    mech_gvl_set_bool_slot(sIn3, 1); // NC switch resting HIGH (unpressed)
    mech_gvl_set_bool_slot(sDi2, 0); // NO switch resting LOW (unpressed)
    axisSupervisorIngress();
    axisSupervisorEgress();

    {
        auto depResp = callApi21("POST", "/api/patchbay/deploy", validDeployPayload);
        assertSelfTest(depResp.status == 200,
            format("Suite 21d: disarmed POST /api/patchbay/deploy failed (%d): %s",
                depResp.status, cast(string)depResp.bodyBytes));
        auto dj = parseJSON(cast(string)depResp.bodyBytes);
        assertSelfTest(dj["ok"].type == JSONType.true_ && dj["ecat_restarted"].type == JSONType.true_,
            "Suite 21d: deploy response missing ok/ecat_restarted");
        assertSelfTest(readText(ecatConf).indexOf("MECH_ECAT_MOTOR_CURRENT_MA=3800") >= 0,
            "Suite 21d: deploy did not update MECH_ECAT_MOTOR_CURRENT_MA=3800 in ethercat.conf");
    }

    // Verify new scaling (200,000 pulses / 66,666.6666667 pulses/in == 3.0 in!),
    // bumpless TargetPos == 3.0 in, and Enable == false (torque NEVER auto-rearmed!)
    assertSelfTest(mech_gvl_get_bool_slot(sAxEn) == 0 &&
                   mech_gvl_get_bool_slot(sMotCmdEn) == 0 &&
                   fabs(mech_gvl_get_float_slot(sAxActP) - 3.0) < 1e-5 &&
                   fabs(mech_gvl_get_float_slot(sAxTgtP) - 3.0) < 1e-5,
        format("Suite 21d: post-deploy scaling/bumpless mismatch (en=%d act=%.6f tgt=%.6f)",
            mech_gvl_get_bool_slot(sAxEn), mech_gvl_get_float_slot(sAxActP), mech_gvl_get_float_slot(sAxTgtP)));

    // Verify newly wired switches + Active-Low/Active-High polarity bubbles work live in AxisSupervisor!
    assertSelfTest(mech_gvl_get_bool_slot(sAxHomeSw) == 0 && mech_gvl_get_bool_slot(sAxLimNeg) == 0,
        "Suite 21d: unpressed NC Home (In3=1) and NO LimNeg (di_2=0) must both read false");
    mech_gvl_set_bool_slot(sIn3, 0); // Press NC Home switch (1 -> 0)
    mech_gvl_set_bool_slot(sDi2, 1); // Press NO Lim- switch (0 -> 1)
    axisSupervisorIngress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxHomeSw) == 1 && mech_gvl_get_bool_slot(sAxLimNeg) == 1,
        "Suite 21d: pressed NC Home (In3=0) and NO LimNeg (di_2=1) must both read true!");

    // Verify patchbay_nodes layout + remote_ip_1 persisted + stamp-hmi-widget stamps 12-widget card
    {
        auto st2 = parseJSON(cast(string)callApi21("GET", "/api/patchbay/state").bodyBytes);
        assertSelfTest(st2["remote_devices"].array.length == 1 &&
                       st2["remote_devices"].array[0]["name"].str == "P1AM_RACK_1" &&
                       st2["wires"].array.length == 3,
            "Suite 21d: persisted remote_ip_1 or 3 wires missing from /api/patchbay/state");

        auto hmiResp = callApi21("POST", "/api/patchbay/stamp-hmi-widget", `{"name":"BACKSTOP"}`);
        assertSelfTest(hmiResp.status == 200, "Suite 21d: POST /api/patchbay/stamp-hmi-widget failed");
        auto hj = parseJSON(cast(string)hmiResp.bodyBytes);
        assertSelfTest(hj["ok"].type == JSONType.true_ &&
                       hj["widget_count"].integer == 13 &&
                       hj["tab_title"].str == "AXIS: BACKSTOP",
            "Suite 21d: stamp-hmi-widget unexpected response: " ~ hj.toString());
    }
}

// ============================================================================
// 22. Wave 1 + Visual Pass 1 Hardening: IEC 60204-1 Lease/DisarmGen, _pad1
//     Compaction, Cartridge Round-Trip, Atomic Deploy, Unwired -1, Spotlight,
//     HMI 0.0625"/0.1250" Precision, FaultReset pulse_ms & HTTP Security
// ============================================================================
private void testWave1HardeningSafetyCartridgeAndSecurity(string workDir, string repoRootCwd) {
    import std.file : readText, writeFile = write;
    import std.string : indexOf, split;
    import core.sys.posix.sys.stat : chmod;
    import shm_layout;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import scheduler : quiesceAllTaskThreads, g_tasks, g_task_mutex;
    import webapp_hmi : g_webapp, g_webapp_mutex, g_hmi_cfg, g_hmi_mutex, formatHmiNumericValue, quantizeHmiSpinnerValue;
    import net.routes_hmi_webapp : tickServerHmiPulseReleases;
    import net.routes_fleet : exportFleetSnapshotJson, deployFleetSnapshotJson, computeCartridgeSha256, buildCartridgeCanonicalSummary;
    import runtime.axis_supervisor :
        AXIS_FAULT_COMM_LOSS,
        AxisConfigRow,
        upsertAxisConfigOnDb,
        loadAxisConfigsFromDb,
        hydrateAxisSupervisorFromDb,
        axisSupervisorIngress,
        axisSupervisorEgress;
    import runtime.patchbay :
        PatchbayNodeRow,
        upsertPatchbayNodeOnDb,
        loadPatchbayNodesFromDb,
        formatAxisSpotlightDiagnostic,
        g_patchbay_ecat_conf_override,
        g_patchbay_discovery_json_override,
        g_patchbay_apply_helper_override,
        g_patchbay_dry_apply_ecat_conf,
        g_patchbay_force_fail_ecat_helper,
        resetPatchbayEdgesForTest;

    string shmPath    = buildPath(workDir, "shm_s22_wave1");
    string dbPath1    = buildPath(workDir, "s22_wave1_src.sqlite");
    string dbPath2    = buildPath(workDir, "s22_wave1_dst.sqlite");
    string ecatConf   = buildPath(workDir, "s22_ethercat.conf");
    string discJson   = buildPath(workDir, "s22_discovery.json");
    string failHelper = buildPath(workDir, "fail_apply_ethercat_conf.sh");

    writeFile(ecatConf,
        "MECH_ECAT_IFACE=auto\n" ~
        "MECH_ECAT_CYCLE_US=1000\n" ~
        "MECH_ECAT_MOTOR_CURRENT_MA=2800\n" ~
        "MECH_ECAT_STEPS_PER_REV=10000\n"
    );
    writeFile(discJson, `{"ok":true,"configured_iface":"auto","active_iface":"enp8s0","bus_up":true,"slave_count":1,"candidate_ifaces":["enp8s0"],"slaves":[{"slot":1,"name":"ECR60","vendor":"Rtelligent","model":"ECR60","drive_class":"open_loop_stepper","al_state":"OP","steps_per_rev":10000,"motor_current_ma":2800,"min_current_ma":500,"max_current_ma":6000}]}`);
    writeFile(failHelper, "#!/bin/sh\necho 'mock systemctl restart mech-ethercat.service failed' >&2\nexit 1\n");
    chmod(failHelper.toStringz(), octal!755);

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 22: failed creating temp SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 22: mmap failed");

    auto   prevShm        = g_mech_shm;
    auto   prevDb         = g_db;
    string prevTok        = g_local_api_token;
    bool   prevHttpIn     = g_http_state_initialized;
    string prevWsCached   = g_workspace_root_cached;
    string prevExecOvr    = g_exec_root_override;
    string prevConfOvr    = g_patchbay_ecat_conf_override;
    string prevDiscOvr    = g_patchbay_discovery_json_override;
    string prevHelperOvr  = g_patchbay_apply_helper_override;
    bool   prevDryApply   = g_patchbay_dry_apply_ecat_conf;
    bool   prevForceFail  = g_patchbay_force_fail_ecat_helper;
    bool   prevWebEnabled;
    string prevWebAuthMode;
    synchronized (g_webapp_mutex) {
        prevWebEnabled  = g_webapp.enabled;
        prevWebAuthMode = g_webapp.auth_mode;
    }

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    sqlite3* s22Db1 = null;
    sqlite3* s22Db2 = null;
    assertSelfTest(sqlite3_open(dbPath1.toStringz(), &s22Db1) == SQLITE_OK && s22Db1 !is null, "Suite 22: sqlite3_open src failed");
    assertSelfTest(sqlite3_open(dbPath2.toStringz(), &s22Db2) == SQLITE_OK && s22Db2 !is null, "Suite 22: sqlite3_open dst failed");

    g_mech_shm                         = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic            = MECH_SHM_MAGIC;
    g_mech_shm.header.version_         = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen       = 1;
    g_db                               = s22Db1;
    g_http_state_initialized           = true;
    g_local_api_token                  = "s22_admin_tok_0123456789abcdef";
    g_exec_root_override               = repoRootCwd;
    g_workspace_root_cached            = "";
    g_patchbay_ecat_conf_override      = ecatConf;
    g_patchbay_discovery_json_override = discJson;
    g_patchbay_apply_helper_override   = "";
    g_patchbay_dry_apply_ecat_conf     = true;
    g_patchbay_force_fail_ecat_helper  = false;

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetPatchbayEdgesForTest();
        resetShmGlobals();
        synchronized (g_webapp_mutex) {
            g_webapp.enabled   = prevWebEnabled;
            g_webapp.auth_mode = prevWebAuthMode;
        }
        g_patchbay_ecat_conf_override      = prevConfOvr;
        g_patchbay_discovery_json_override = prevDiscOvr;
        g_patchbay_apply_helper_override   = prevHelperOvr;
        g_patchbay_dry_apply_ecat_conf     = prevDryApply;
        g_patchbay_force_fail_ecat_helper  = prevForceFail;
        g_exec_root_override               = prevExecOvr;
        g_workspace_root_cached            = prevWsCached;
        g_db                               = prevDb;
        if (s22Db1 !is null) sqlite3_close(s22Db1);
        if (s22Db2 !is null) sqlite3_close(s22Db2);
        g_mech_shm                         = prevShm;
        g_local_api_token                  = prevTok;
        g_http_state_initialized           = prevHttpIn;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(g_db);
    execSql(g_db, "INSERT INTO sys_globals (name, var_type, value_str, persistent, description, updated_at, initial_value, stale_timeout_ms, family, access_scope) VALUES ('s22_drop_me', 'int', '42', 0, 'Compaction probe', '00:00:00', '42', 0, 'GENERAL', 'read_write');");
    resetShmGlobals();
    resetPatchbayEdgesForTest();
    hydrateFromActiveDb(true);

    // ------------------------------------------------------------------------
    // 22a. IEC 60204-1 Heartbeat Lease Expiry (250 ms), boot_gen & disarm_gen
    //      Auto-Restart Block (require_homing == 0), and preserveCalibration
    // ------------------------------------------------------------------------
    AxisConfigRow axRow;
    axRow.name            = "BACKSTOP";
    axRow.enabled_cfg     = 1;
    axRow.motion_axis_idx = 0;
    axRow.units           = "in";
    axRow.pulses_per_unit = 10000.0;
    axRow.soft_min        = 0.0;
    axRow.soft_max        = 48.0;
    axRow.default_vel     = 2.0;
    axRow.max_vel         = 10.0;
    axRow.default_accel   = 10.0;
    axRow.max_accel       = 50.0;
    axRow.default_decel   = 10.0;
    axRow.max_decel       = 50.0;
    axRow.pin_home_tag    = "";
    axRow.require_homing  = 0; // Explicitly test require_homing == 0 auto-restart prevention!
    axRow.home_dir        = -1;
    axRow.home_search_vel = 1.0;
    axRow.home_latch_vel  = 0.2;
    axRow.home_offset     = 0.0;

    string upErr;
    assertSelfTest(upsertAxisConfigOnDb(g_db, axRow, upErr), "Suite 22a: upsertAxisConfigOnDb failed: " ~ upErr);
    hydrateAxisSupervisorFromDb(g_db, false);

    int sBusUp      = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    int sHeartbeat  = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    int sSlaveCnt   = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
    int sMotRdy     = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    int sMotEn      = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
    int sMotCmdEn   = mech_gvl_find_slot("MOTION.AXIS0.Enable");
    int sMotActPos  = mech_gvl_find_slot("MOTION.AXIS0.ActualPos");
    int sAxEn       = mech_gvl_find_slot("AXIS.BACKSTOP.Enable");
    int sAxFr       = mech_gvl_find_slot("AXIS.BACKSTOP.FaultReset");
    int sAxMode     = mech_gvl_find_slot("AXIS.BACKSTOP.Mode");
    int sAxIsEn     = mech_gvl_find_slot("AXIS.BACKSTOP.IsEnabled");
    int sAxIsFlt    = mech_gvl_find_slot("AXIS.BACKSTOP.IsFaulted");
    int sAxFltCode  = mech_gvl_find_slot("AXIS.BACKSTOP.FaultCode");
    int sAxIsHomed  = mech_gvl_find_slot("AXIS.BACKSTOP.IsHomed");
    int sAxActPos   = mech_gvl_find_slot("AXIS.BACKSTOP.ActualPos");
    assertSelfTest(sBusUp >= 0 && sHeartbeat >= 0 && sSlaveCnt >= 0 && sMotRdy >= 0 && sAxEn >= 0,
        "Suite 22a: missing MOTION.ECAT / AXIS.BACKSTOP SHM slots");

    auto refreshEcatHb = (long seqVal, ulong tsNs) {
        auto sl = &g_mech_shm.globals[sHeartbeat];
        shmBeginSlotWrite(sl);
        sl.num_val    = cast(double)seqVal;
        sl.int_val    = seqVal;
        sl.updated_ns = tsNs;
        sl.quality    = GVL_QUALITY_GOOD;
        shmEndSlotWrite(sl);
    };

    mech_gvl_set_bool_slot(sBusUp, 1);
    refreshEcatHb(10, monotonicNs());
    atomicStore(g_mech_shm.globals[sMotRdy].aux_u32, 0x5A17_0100U);
    atomicStore(g_mech_shm.globals[sSlaveCnt].aux_u32, 1U);
    mech_gvl_set_bool_slot(sMotRdy, 1);
    mech_gvl_set_bool_slot(sMotEn, 1);
    mech_gvl_set_float_slot(sMotActPos, 50_000.0);
    mech_gvl_set_bool_slot(sAxEn, 1);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1 && mech_gvl_get_bool_slot(sAxIsFlt) == 0,
        format("Suite 22a: BACKSTOP failed initial arming (sBusUp=%d[%d] sHb=%d sMotEn=%d[%d] sAxEn=%d[%d] isEn=%d isFlt=%d flt=0x%X)",
            sBusUp, mech_gvl_get_bool_slot(sBusUp), sHeartbeat,
            sMotEn, mech_gvl_get_bool_slot(sMotEn), sAxEn, mech_gvl_get_bool_slot(sAxEn),
            mech_gvl_get_bool_slot(sAxIsEn), mech_gvl_get_bool_slot(sAxIsFlt),
            mech_gvl_get_int_slot(sAxFltCode)));

    // 1) Stale MOTION.ECAT.Heartbeat (> 250 ms) while BusUp == true MUST trip 0xFF01 and clear Enable!
    refreshEcatHb(10, monotonicNs() - 300_000_000UL);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(
        mech_gvl_get_bool_slot(sAxIsEn) == 0 &&
        mech_gvl_get_bool_slot(sAxIsFlt) == 1 &&
        mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS &&
        mech_gvl_get_bool_slot(sAxEn) == 0 &&
        mech_gvl_get_bool_slot(sMotCmdEn) == 0,
        "Suite 22a: stale Heartbeat (>250ms) failed to trip 0xFF01 and disarm Enable"
    );

    // Fresh heartbeat recovers, MUST NOT auto-restart without explicit FaultReset!
    refreshEcatHb(11, monotonicNs());
    mech_gvl_set_bool_slot(sAxEn, 1);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(
        mech_gvl_get_bool_slot(sAxIsFlt) == 1 &&
        mech_gvl_get_bool_slot(sAxEn) == 0 &&
        mech_gvl_get_bool_slot(sMotCmdEn) == 0,
        "Suite 22a: axis auto-restarted after Heartbeat recovery without FaultReset!"
    );

    // Clear fault via FaultReset rising edge and re-arm
    mech_gvl_set_bool_slot(sAxFr, 1);
    axisSupervisorIngress();
    axisSupervisorEgress();
    mech_gvl_set_bool_slot(sAxFr, 0);
    mech_gvl_set_bool_slot(sAxEn, 1);
    refreshEcatHb(12, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1 && mech_gvl_get_bool_slot(sAxIsFlt) == 0,
        "Suite 22a: FaultReset did not clear Heartbeat comm fault");

    // 2) boot_gen change when require_homing == 0 MUST latch 0xFF01 and disarm Enable (zero auto-restart!)
    atomicStore(g_mech_shm.globals[sMotRdy].aux_u32, 0x5A17_0101U);
    refreshEcatHb(13, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(
        mech_gvl_get_bool_slot(sAxIsFlt) == 1 &&
        mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS &&
        mech_gvl_get_bool_slot(sAxEn) == 0 &&
        mech_gvl_get_bool_slot(sMotCmdEn) == 0,
        "Suite 22a: boot_gen change failed to latch 0xFF01 and disarm when require_homing==0!"
    );

    // Clear fault & re-arm
    mech_gvl_set_bool_slot(sAxFr, 1);
    refreshEcatHb(14, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    mech_gvl_set_bool_slot(sAxFr, 0);
    mech_gvl_set_bool_slot(sAxEn, 1);
    refreshEcatHb(15, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsEn) == 1, "Suite 22a: failed re-arming before disarm_gen test");

    // 3) disarm_gen change (MOTION.ECAT.SlaveCount.aux_u32) MUST latch 0xFF01 and disarm Enable!
    atomicStore(g_mech_shm.globals[sSlaveCnt].aux_u32, 2U);
    refreshEcatHb(16, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(
        mech_gvl_get_bool_slot(sAxIsFlt) == 1 &&
        mech_gvl_get_int_slot(sAxFltCode) == AXIS_FAULT_COMM_LOSS &&
        mech_gvl_get_bool_slot(sAxEn) == 0 &&
        mech_gvl_get_bool_slot(sMotCmdEn) == 0,
        "Suite 22a: disarm_gen change failed to latch 0xFF01 and disarm Enable!"
    );

    // Clear fault, perform bench zero calibration (Mode = 3 HomeSearch) on motion_axis_idx=0 so IsHomed == true
    mech_gvl_set_bool_slot(sAxFr, 1);
    refreshEcatHb(17, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    mech_gvl_set_bool_slot(sAxFr, 0);
    mech_gvl_set_bool_slot(sAxEn, 1);
    mech_gvl_set_int_slot(sAxMode, 3); // HomeSearch (switchless bench zero)
    refreshEcatHb(18, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 1, "Suite 22a: failed homing BACKSTOP for calibration test");

    // ------------------------------------------------------------------------
    // 22b. _pad1 Preservation Across bulkDeleteGlobalsFromShm (isHomed NOT Wiped!)
    // ------------------------------------------------------------------------
    int sEarlyDrop = mech_gvl_find_slot("GENERAL.s22_drop_me");
    int sMotRdyBeforeCompact = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    assertSelfTest(sEarlyDrop >= 0 && sEarlyDrop < sMotRdyBeforeCompact,
        format("Suite 22b: expected GENERAL.s22_drop_me (%d) < MOTION.AXIS0.Ready (%d)", sEarlyDrop, sMotRdyBeforeCompact));
    bulkDeleteGlobalsFromShm([GlobalKeyPair("GENERAL", "s22_drop_me")]);
    int sMotRdyAfterCompact = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    assertSelfTest(sMotRdyAfterCompact == sMotRdyBeforeCompact - 1 &&
                   atomicLoad(g_mech_shm.globals[sMotRdyAfterCompact].aux_u32) == 0x5A17_0101U,
        format("Suite 22b: bulkDeleteGlobalsFromShm failed compaction or wiped Ready.aux_u32 (slot %d->%d aux=0x%08X)!",
            sMotRdyBeforeCompact, sMotRdyAfterCompact,
            sMotRdyAfterCompact >= 0 ? atomicLoad(g_mech_shm.globals[sMotRdyAfterCompact].aux_u32) : 0U));

    sHeartbeat = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    sAxIsHomed = mech_gvl_find_slot("AXIS.BACKSTOP.IsHomed");
    sAxIsFlt   = mech_gvl_find_slot("AXIS.BACKSTOP.IsFaulted");
    refreshEcatHb(22, monotonicNs());
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 1 && mech_gvl_get_bool_slot(sAxIsFlt) == 0,
        "Suite 22b: bulkDeleteGlobalsFromShm caused false boot_gen mismatch / wiped IsHomed!");

    // 4) preserveCalibration MUST reject motion_axis_idx swap (0 -> 1) and clear IsHomed!
    axRow.motion_axis_idx = 1;
    assertSelfTest(upsertAxisConfigOnDb(g_db, axRow, upErr), "Suite 22a: upsert motion_axis_idx=1 failed");
    hydrateAxisSupervisorFromDb(g_db, true);
    sAxIsHomed = mech_gvl_find_slot("AXIS.BACKSTOP.IsHomed");
    assertSelfTest(mech_gvl_get_bool_slot(sAxIsHomed) == 0,
        "Suite 22a: preserveCalibration preserved IsHomed across motion_axis_idx swap (0 -> 1)!");

    // Restore motion_axis_idx = 0 & pulses_per_unit = 66666.6667 for cartridge & deploy split-brain tests
    axRow.motion_axis_idx   = 0;
    axRow.mech_calc_enabled = 1;
    axRow.drive_steps_per_rev = 10000.0;
    axRow.gear_ratio_num    = 10.0;
    axRow.gear_ratio_den    = 1.0;
    axRow.lead_per_rev      = 1.5;
    axRow.pulses_per_unit   = 66666.66666666667;
    assertSelfTest(upsertAxisConfigOnDb(g_db, axRow, upErr), "Suite 22c: upsert BACKSTOP failed");
    hydrateAxisSupervisorFromDb(g_db, false);

    // ------------------------------------------------------------------------
    // 22c. .mech_cartridge.json Round-Trip Preserving axis_config, patchbay_nodes & job_queue
    // ------------------------------------------------------------------------
    {
        PatchbayNodeRow pn;
        pn.node_id   = "remote_ip_1";
        pn.node_type = "remote_ip";
        pn.pos_x     = 640.0;
        pn.pos_y     = 320.0;
        pn.meta_json = `{"name":"W1_REMOTE_IO","ip":"192.0.2.55","port":502,"protocol":"MODBUS_TCP"}`;
        string pnErr;
        assertSelfTest(upsertPatchbayNodeOnDb(g_db, pn, pnErr), "Suite 22c: upsertPatchbayNodeOnDb failed: " ~ pnErr);

        int qStatus = 200;
        handleQueueHttpPayload("load", "POST", parseJSON(`{
            "job_code": "JOB-W1-625",
            "title": "Preset 1/16",
            "replace": true,
            "save_preset": true,
            "items": [{"part_name": "Flange 1/16", "target_pos": 18.0625, "qty_req": 4}]
        }`), qStatus);
        assertSelfTest(qStatus == 200, "Suite 22c: failed loading job_queue + job_queue_presets batch");

        string shaBefore = computeCartridgeSha256();
        JSONValue snapJson = exportFleetSnapshotJson();
        assertSelfTest(
            "axis_config" in snapJson && snapJson["axis_config"].array.length == 1 &&
            "patchbay_nodes" in snapJson && snapJson["patchbay_nodes"].array.length == 1 &&
            "job_queue" in snapJson && snapJson["job_queue"].array.length >= 1 &&
            "job_queue_presets" in snapJson && snapJson["job_queue_presets"].array.length >= 1,
            "Suite 22c: exportFleetSnapshotJson missing axis_config/patchbay_nodes/job_queue/job_queue_presets"
        );

        // Switch active g_db to fresh destination DB and deploy snapshot!
        initSchemaOnDb(s22Db2);
        g_db = s22Db2;
        resetShmGlobals();
        JSONValue depRes = deployFleetSnapshotJson(snapJson, false);
        assertSelfTest("ok" in depRes && depRes["ok"].type == JSONType.true_,
            "Suite 22c: deployFleetSnapshotJson failed on destination DB: " ~ depRes.toString());

        auto restoredAxes  = loadAxisConfigsFromDb(g_db);
        auto restoredNodes = loadPatchbayNodesFromDb(g_db);
        int qListStatus = 200;
        auto restoredQueue = handleQueueHttpPayload("", "GET", JSONValue.init, qListStatus);
        assertSelfTest(
            restoredAxes.length == 1 && restoredAxes[0].name == "BACKSTOP" &&
            fabs(restoredAxes[0].pulses_per_unit - 66666.6666667) < 1e-3,
            "Suite 22c: axis_config not preserved across .mech_cartridge.json import!"
        );
        assertSelfTest(
            restoredNodes.length == 1 && restoredNodes[0].node_id == "remote_ip_1",
            "Suite 22c: patchbay_nodes not preserved across .mech_cartridge.json import!"
        );
        assertSelfTest(
            "items" in restoredQueue && restoredQueue["items"].array.length >= 1 &&
            restoredQueue["items"].array[0]["job_code"].str == "JOB-W1-625" &&
            fabs(restoredQueue["items"].array[0]["target_pos"].floating - 18.0625) < 1e-6 &&
            "presets" in restoredQueue && restoredQueue["presets"].array.length >= 1,
            "Suite 22c: job_queue / job_queue_presets not preserved across .mech_cartridge.json import!"
        );
        assertSelfTest(shaBefore.length == 64, "Suite 22c: invalid cartridge SHA256");
    }

    // ------------------------------------------------------------------------
    // 22d. Patchbay Deploy Aborting Cleanly with Zero Split-Brain When Helper Fails
    // ------------------------------------------------------------------------
    HttpResponse callApi22(string method, string pathWithQuery, string jsonBody = "", string clientIp = "127.0.0.1", string tok = "__ADMIN__", bool dedicatedWeb = false) {
        HttpRequest req;
        req.method = method;
        auto qIdx  = pathWithQuery.indexOf("?");
        if (qIdx >= 0) {
            req.path = pathWithQuery[0 .. qIdx];
            foreach (pair; pathWithQuery[qIdx + 1 .. $].split("&")) {
                auto eq = pair.indexOf("=");
                if (eq > 0) req.queryParams[pair[0 .. eq]] = pair[eq + 1 .. $];
            }
        } else {
            req.path = pathWithQuery;
        }
        req.clientIp = clientIp;
        string portStr = dedicatedWeb ? "12001" : "12000";
        req.headers["host"]   = "127.0.0.1:" ~ portStr;
        req.headers["origin"] = "http://127.0.0.1:" ~ portStr;
        if (tok == "__ADMIN__") {
            req.headers["x-mech-token"] = g_local_api_token;
        } else if (tok.length > 0) {
            req.headers["x-mech-token"] = tok;
        }
        req.bodyStr = jsonBody;
        req.rawBody = cast(ubyte[])jsonBody.dup;
        return handleMainRequest(req, dedicatedWeb);
    }

    {
        // Disarm BACKSTOP and set raw ActualPos = 200,000 pulses (= 3.0 in at 66,666.67 pulses/in)
        sBusUp     = mech_gvl_find_slot("MOTION.ECAT.BusUp");
        sHeartbeat = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
        sMotEn     = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
        sMotActPos = mech_gvl_find_slot("MOTION.AXIS0.ActualPos");
        sAxEn      = mech_gvl_find_slot("AXIS.BACKSTOP.Enable");
        sAxActPos  = mech_gvl_find_slot("AXIS.BACKSTOP.ActualPos");
        mech_gvl_set_bool_slot(sBusUp, 1);
        refreshEcatHb(30, monotonicNs());
        mech_gvl_set_bool_slot(sMotEn, 0);
        mech_gvl_set_bool_slot(sAxEn, 0);
        mech_gvl_set_float_slot(sMotActPos, 200_000.0);
        axisSupervisorIngress();
        axisSupervisorEgress();
        assertSelfTest(fabs(mech_gvl_get_float_slot(sAxActPos) - 3.0) < 1e-4,
            "Suite 22d: pre-deploy ActualPos expected 3.0 in");

        // Point helper override at failing script (exit 1) and deploy BOTH steps_per_rev=20000 AND pulses_per_unit=20000
        g_patchbay_dry_apply_ecat_conf   = false;
        g_patchbay_apply_helper_override = failHelper;
        auto failDep = callApi22("POST", "/api/patchbay/deploy", `{
            "ethercat": {"configured_iface": "auto", "motor_current_ma": 2800, "steps_per_rev": 20000},
            "axes": [{
                "name": "BACKSTOP", "enabled_cfg": 1, "motion_axis_idx": 0, "units": "in",
                "mech_calc_enabled": 0, "pulses_per_unit": 20000.0,
                "soft_min": 0.0, "soft_max": 48.0, "default_vel": 2.0, "max_vel": 10.0,
                "default_accel": 10.0, "max_accel": 50.0, "default_decel": 10.0, "max_decel": 50.0
            }]
        }`);
        g_patchbay_apply_helper_override = "";
        g_patchbay_dry_apply_ecat_conf   = true;

        assertSelfTest(failDep.status == 500,
            format("Suite 22d: expected HTTP 500 when apply-ethercat-conf fails, got %d (%s)",
                failDep.status, cast(string)failDep.bodyBytes));
        auto fdj = parseJSON(cast(string)failDep.bodyBytes);
        assertSelfTest(fdj["ok"].type == JSONType.false_ && "code" in fdj && fdj["code"].str == "ECAT_APPLY_FAILED",
            "Suite 22d: missing code=='ECAT_APPLY_FAILED' on failed helper deploy");

        // Verify ZERO split-brain: SQLite axis_config AND live AxisSupervisor MUST still have 66,666.67 pulses/in (3.0 in, NOT 10.0 in!)
        auto dbAxesAfterFail = loadAxisConfigsFromDb(g_db);
        refreshEcatHb(31, monotonicNs());
        axisSupervisorIngress();
        axisSupervisorEgress();
        assertSelfTest(
            dbAxesAfterFail.length == 1 &&
            fabs(dbAxesAfterFail[0].pulses_per_unit - 66666.6666667) < 1e-3 &&
            fabs(mech_gvl_get_float_slot(sAxActPos) - 3.0) < 1e-4,
            format("Suite 22d: kinematic split-brain! DB ppu=%.3f ActualPos=%.4f after failed apply-ethercat-conf",
                dbAxesAfterFail.length ? dbAxesAfterFail[0].pulses_per_unit : -1.0,
                mech_gvl_get_float_slot(sAxActPos))
        );
    }

    // ------------------------------------------------------------------------
    // 22e. Deep-Nested JSON (400), Unauth >64KB Body (413), SQL Writable CTE (403),
    //      /api/cartridge/dir Jail (403), :12001 LAN Write Auth (401), & 0.0625" Precision
    // ------------------------------------------------------------------------
    {
        char[162] deepJson;
        foreach (i; 0 .. 81) deepJson[i] = '[';
        foreach (i; 81 .. 162) deepJson[i] = ']';
        auto deepResp = callApi22("POST", "/api/patchbay/stage", deepJson[].idup);
        assertSelfTest(deepResp.status == 400,
            format("Suite 22e: expected HTTP 400 on 81-deep nested JSON, got %d", deepResp.status));

        char[] bigUnauth = new char[70_000];
        bigUnauth[] = 'A';
        auto bigResp = callApi22("POST", "/api/auth/login", bigUnauth.idup, "192.0.2.99", "");
        assertSelfTest(bigResp.status == 413,
            format("Suite 22e: expected HTTP 413 on unauthenticated 70 KB body, got %d", bigResp.status));

        auto cteResp = callApi22("POST", "/api/db/query",
            `{"name":"local_historian","sql":"WITH d AS (DELETE FROM sensor_telemetry) SELECT * FROM d;"}`);
        assertSelfTest(cteResp.status == 403,
            format("Suite 22e: writable CTE bypassed /api/db/query read-only guard (status=%d)!", cteResp.status));

        auto jailResp = callApi22("POST", "/api/cartridge/dir", `{"custom_dir":"/etc"}`);
        assertSelfTest(jailResp.status == 403,
            format("Suite 22e: /api/cartridge/dir failed to block /etc traversal (status=%d)!", jailResp.status));

        // :12001 LAN write auth: default OPEN allows GET /_mech/state, blocks unauthenticated LAN POST /_mech/gvl/set (401)
        synchronized (g_webapp_mutex) {
            g_webapp.enabled   = true;
            g_webapp.auth_mode = "OPEN";
        }
        auto lanGet = callApi22("GET", "/_mech/state", "", "192.0.2.99", "", true);
        assertSelfTest(lanGet.status == 200, "Suite 22e: :12001 GET /_mech/state failed in OPEN mode");
        auto lanUnauthWrite = callApi22("POST", "/_mech/gvl/set", `{"name":"AXIS.BACKSTOP.TargetPos","value":"5.0"}`, "192.0.2.99", "", true);
        assertSelfTest(lanUnauthWrite.status == 401,
            format("Suite 22e: unauthenticated LAN POST /_mech/gvl/set on :12001 was not blocked (got %d)!", lanUnauthWrite.status));

        // 0.0625" (1/16"), 0.1250" (1/8"), 0.0010", and 0.015625" (1/64") HMI formatting & nudging without drift
        assertSelfTest(formatHmiNumericValue(0.0625, 0.0625, 4) == "0.0625",
            "Suite 22e: formatHmiNumericValue(0.0625) returned '" ~ formatHmiNumericValue(0.0625, 0.0625, 4) ~ "' instead of '0.0625'!");
        assertSelfTest(formatHmiNumericValue(0.0625, 0.0625, -1) == "0.0625",
            "Suite 22e: step-inferred formatHmiNumericValue(0.0625) drifted!");
        assertSelfTest(formatHmiNumericValue(0.125, 0.0625, 4) == "0.1250",
            "Suite 22e: formatHmiNumericValue(0.125, prec=4) returned '" ~ formatHmiNumericValue(0.125, 0.0625, 4) ~ "' instead of '0.1250'!");
        assertSelfTest(formatHmiNumericValue(0.001, 0.001, 4) == "0.0010",
            "Suite 22e: formatHmiNumericValue(0.001, prec=4) returned '" ~ formatHmiNumericValue(0.001, 0.001, 4) ~ "' instead of '0.0010'!");
        assertSelfTest(formatHmiNumericValue(0.015625, 0.015625, -1) == "0.015625",
            "Suite 22e: 6-decimal 1/64\" formatHmiNumericValue(0.015625) drifted!");
        double accumIn = 0.0;
        foreach (stepIdx; 0 .. 16) {
            accumIn = quantizeHmiSpinnerValue(accumIn + 0.0625, 0.0625, 0.0, 96.0, 4);
            if (stepIdx == 0) {
                assertSelfTest(fabs(accumIn - 0.0625) < 1e-12,
                    format("Suite 22e: first 1/16\" nudge drifted to %.6f (0.063 bug)!", accumIn));
            }
        }
        assertSelfTest(fabs(accumIn - 1.0) < 1e-12,
            format("Suite 22e: 16 x 0.0625\" nudges drifted to %.8f instead of exact 1.0!", accumIn));
    }

    // ------------------------------------------------------------------------
    // 22f. Visual Pass 1: `-1 Unwired` + `MECH_ECAT_IFACE="none"` Staging/Deploy,
    //      Plain-English Spotlight Diagnostics, Stamped `FaultReset` `pulse_ms` Auto-Release,
    //      & 32-Bit Servo Target Clamping in AxisSupervisor
    // ------------------------------------------------------------------------
    {
        // Plain-English Spotlight Diagnostic translations
        auto dBus = formatAxisSpotlightDiagnostic(0, false, false, true, 0xFF01, 0, false, false, 0.0, 0.0, 96.0, false, false, false, false, false);
        assertSelfTest(dBus.tone == "fault" && dBus.text == "BUS LOSS / DISARMED — Check cable & press Fault Reset",
            "Suite 22f: 0xFF01 spotlight mismatch: " ~ dBus.text);

        auto dDrv = formatAxisSpotlightDiagnostic(0, true, false, true, 0x3210, 0x000F, false, false, 0.0, 0.0, 96.0, false, false, false, false, false);
        assertSelfTest(dDrv.tone == "fault" && dDrv.text.indexOf("0x603F=0x3210") >= 0 && dDrv.text.indexOf("CiA 402 Fault Reaction Active") >= 0,
            "Suite 22f: 0x603F CiA 402 spotlight mismatch: " ~ dDrv.text);

        auto dUnhomed = formatAxisSpotlightDiagnostic(0, true, true, false, 0, 0x0027, false, true, 5.0, 0.0, 96.0, false, false, false, false, false);
        assertSelfTest(dUnhomed.tone == "warn" && dUnhomed.text == "UNHOMED — Home required before move",
            "Suite 22f: UNHOMED spotlight mismatch: " ~ dUnhomed.text);

        auto dSoftMin = formatAxisSpotlightDiagnostic(0, true, true, false, 0, 0x0027, true, true, 0.0, 0.0, 96.0, true, false, false, false, false);
        auto dSoftMax = formatAxisSpotlightDiagnostic(0, true, true, false, 0, 0x0027, true, true, 96.0, 0.0, 96.0, true, false, false, false, false);
        assertSelfTest(dSoftMin.text.indexOf("SOFT LIMIT MIN") >= 0 && dSoftMax.text.indexOf("SOFT LIMIT MAX") >= 0,
            "Suite 22f: SOFT LIMIT MIN/MAX spotlight mismatch: " ~ dSoftMin.text ~ " / " ~ dSoftMax.text);

        auto dArmed = formatAxisSpotlightDiagnostic(0, true, true, false, 0, 0x0027, true, true, 24.0, 0.0, 96.0, true, false, false, false, false);
        assertSelfTest(dArmed.tone == "ok" && dArmed.text.indexOf("READY / ARMED") == 0,
            "Suite 22f: READY / ARMED spotlight mismatch: " ~ dArmed.text);

        // Stamp BACKSTOP HMI card & test FaultReset pulse_ms auto-release
        auto stampResp = callApi22("POST", "/api/patchbay/stamp-hmi-widget", `{"name":"BACKSTOP"}`);
        assertSelfTest(stampResp.status == 200, "Suite 22f: stamp-hmi-widget failed");
        auto stampJ = parseJSON(cast(string)stampResp.bodyBytes);
        assertSelfTest(stampJ["widget_count"].integer == 13, "Suite 22f: expected 13 stamped widgets including spotlight");

        bool foundSpotlight = false;
        bool foundFltRstPulse = false;
        synchronized (g_hmi_mutex) {
            foreach (wj; g_hmi_cfg["widgets"].array) {
                if (wj["id"].str == "w_axsup_backstop_spotlight") {
                    foundSpotlight = (wj["type"].str == "custom_alarm_banner" && wj["axis_name"].str == "BACKSTOP");
                }
                if (wj["id"].str == "w_axsup_backstop_fltrst") {
                    foundFltRstPulse = (wj["pulse_ms"].integer == 220 && wj["release_value"].str == "0");
                }
            }
        }
        assertSelfTest(foundSpotlight && foundFltRstPulse,
            format("Suite 22f: missing spotlight (%s) or fltrst pulse_ms=220 (%s)", foundSpotlight, foundFltRstPulse));

        int sAxFltRst22 = mech_gvl_find_slot("AXIS.BACKSTOP.FaultReset");
        assertSelfTest(sAxFltRst22 >= 0, "Suite 22f: missing AXIS.BACKSTOP.FaultReset slot");
        mech_gvl_set_bool_slot(sAxFltRst22, 0);
        auto pulseActResp = callApi22("POST", "/api/hmi/action",
            `{"id":"w_axsup_backstop_fltrst","value":"1","no_timer_thread":true}`);
        assertSelfTest(pulseActResp.status == 200 && mech_gvl_get_bool_slot(sAxFltRst22) == 1,
            "Suite 22f: FaultReset did not pulse HIGH on /api/hmi/action");
        // Before pulse_ms (50 ms) -> still HIGH
        assertSelfTest(tickServerHmiPulseReleases(monotonicNs() + 50_000_000UL) == 0 &&
                       mech_gvl_get_bool_slot(sAxFltRst22) == 1,
            "Suite 22f: FaultReset released prematurely before pulse_ms!");
        // After pulse_ms (250 ms >= 220 ms) -> auto-released to 0!
        assertSelfTest(tickServerHmiPulseReleases(monotonicNs() + 250_000_000UL) == 1 &&
                       mech_gvl_get_bool_slot(sAxFltRst22) == 0,
            "Suite 22f: FaultReset failed pulse_ms auto-release back to 0!");

        // 32-bit servo target clamping in AxisSupervisor (large ppu * target > int32.max clamps to 2147483647 without sign-wrap)
        {
            AxisConfigRow clampRow;
            clampRow.name            = "BACKSTOP";
            clampRow.enabled_cfg     = 1;
            clampRow.motion_axis_idx = 0;
            clampRow.units           = "in";
            clampRow.pulses_per_unit = 100_000_000.0;
            clampRow.soft_min        = -50.0;
            clampRow.soft_max        = 50.0;
            clampRow.max_vel         = 10.0;
            clampRow.default_vel     = 2.0;
            clampRow.require_homing  = 0;
            string clampErr;
            assertSelfTest(upsertAxisConfigOnDb(g_db, clampRow, clampErr), "Suite 22f: upsert clampRow failed");
            hydrateAxisSupervisorFromDb(g_db, false);

            int sHbC = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
            int sBuC = mech_gvl_find_slot("MOTION.ECAT.BusUp");
            int sRdyC = mech_gvl_find_slot("MOTION.AXIS0.Ready");
            int sEnC  = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
            int sMotTgtC = mech_gvl_find_slot("MOTION.AXIS0.TargetPos");
            int sAxEnC   = mech_gvl_find_slot("AXIS.BACKSTOP.Enable");
            int sAxModeC = mech_gvl_find_slot("AXIS.BACKSTOP.Mode");
            int sAxTgtC  = mech_gvl_find_slot("AXIS.BACKSTOP.TargetPos");
            auto hbSlC = &g_mech_shm.globals[sHbC];
            shmBeginSlotWrite(hbSlC);
            hbSlC.num_val = 77.0; hbSlC.int_val = 77; hbSlC.updated_ns = monotonicNs(); hbSlC.quality = GVL_QUALITY_GOOD;
            shmEndSlotWrite(hbSlC);
            mech_gvl_set_bool_slot(sBuC, 1);
            mech_gvl_set_bool_slot(sRdyC, 1);
            mech_gvl_set_bool_slot(sEnC, 1);
            mech_gvl_set_bool_slot(sAxEnC, 1);
            mech_gvl_set_int_slot(sAxModeC, 1); // PositionChase
            axisSupervisorIngress();
            mech_gvl_set_float_slot(sAxTgtC, 30.0); // 30 * 1e8 = +3.0e9 > int32.max
            axisSupervisorEgress();
            assertSelfTest(fabs(mech_gvl_get_float_slot(sMotTgtC) - 2_147_483_647.0) < 1.0,
                format("Suite 22f: +3.0e9 pulse target failed 32-bit int.max clamp (got %.1f)!", mech_gvl_get_float_slot(sMotTgtC)));
            mech_gvl_set_float_slot(sAxTgtC, -30.0); // -30 * 1e8 = -3.0e9 < int32.min
            axisSupervisorEgress();
            assertSelfTest(fabs(mech_gvl_get_float_slot(sMotTgtC) - (-2_147_483_648.0)) < 1.0,
                format("Suite 22f: -3.0e9 pulse target failed 32-bit int.min clamp (got %.1f)!", mech_gvl_get_float_slot(sMotTgtC)));
            mech_gvl_set_bool_slot(sAxEnC, 0);
            mech_gvl_set_bool_slot(sEnC, 0);
            axisSupervisorIngress();
            axisSupervisorEgress();
        }

        // `-1 Unwired` staging & deploy with TWO unwired axes + MECH_ECAT_IFACE="none" (zero duplicate-channel conflict!)
        g_patchbay_force_fail_ecat_helper = false;
        g_patchbay_dry_apply_ecat_conf    = true;
        string unwiredPayload = `{
            "ethercat":{"configured_iface":"none","motor_current_ma":0,"steps_per_rev":10000},
            "axes":[
                {"name":"BACKSTOP","enabled_cfg":1,"motion_axis_idx":-1,"units":"in","pulses_per_unit":10000,"soft_min":0,"soft_max":96,"default_vel":2,"max_vel":10,"default_accel":10,"max_accel":50,"default_decel":10,"max_decel":50},
                {"name":"GAUGE","enabled_cfg":1,"motion_axis_idx":-1,"units":"in","pulses_per_unit":10000,"soft_min":0,"soft_max":48,"default_vel":2,"max_vel":10,"default_accel":10,"max_accel":50,"default_decel":10,"max_decel":50}
            ]
        }`;
        auto uwStg = callApi22("POST", "/api/patchbay/stage", unwiredPayload);
        assertSelfTest(uwStg.status == 200, "Suite 22f: /api/patchbay/stage for -1 unwired failed");
        auto uwStgJ = parseJSON(cast(string)uwStg.bodyBytes);
        assertSelfTest(uwStgJ["valid"].type == JSONType.true_,
            "Suite 22f: two -1 unwired axes + iface='none' rejected by stage: " ~ uwStgJ.toString());

        auto uwDep = callApi22("POST", "/api/patchbay/deploy", unwiredPayload);
        assertSelfTest(uwDep.status == 200,
            format("Suite 22f: /api/patchbay/deploy for -1 unwired failed (%d): %s", uwDep.status, cast(string)uwDep.bodyBytes));
        auto uwState = parseJSON(cast(string)callApi22("GET", "/api/patchbay/state").bodyBytes);
        assertSelfTest(uwState["wires"].array.length == 0 &&
                       uwState["axes"].array.length == 2 &&
                       uwState["axes"][0]["motion_axis_idx"].integer == -1 &&
                       uwState["axes"][0]["telemetry"]["diag_code"].str == "UNWIRED",
            "Suite 22f: deployed -1 unwired state mismatch: " ~ uwState.toString());
    }
}

private extern(C) char* mkdtemp(char* templ) nothrow @nogc;

private void cleanupSelfTestWorkDir(string workDir, string restoreCwd = "") nothrow {
    try {
        import std.file : chdir;
        if (restoreCwd.length > 0) chdir(restoreCwd);
    } catch (Throwable) {}
    try {
        if (exists(workDir)) rmdirRecurse(workDir);
    } catch (Throwable) {}
}

// ============================================================================
// 23. Wave 2 RT Spine: createLowLevelThread Cyclic Scan, Jitter Telemetry,
//     Single-Owner HAL Sync & PTHREAD_PRIO_INHERIT Lock Contention
// ============================================================================
private void testRtLowLevelThreadAndPrioInherit(string workDir) {
    import runtime.rt_sync : RtPiMutex;
    import runtime.patchbay : patchbayEdgeLockHasPrioInherit;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import scheduler : PlcTask, g_tasks, g_task_mutex, syncAllTaskThreads, quiesceAllTaskThreads,
        isTaskRunningOnLowLevelThread, hasActiveCyclicHalSyncOwner;

    string shmPath = buildPath(workDir, "s23_rt_shm.bin");
    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 23: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 23: mmap failed");

    auto prevShm     = g_mech_shm;
    bool prevCyclic  = g_cyclic_enabled;
    bool prevSafe    = g_safe_mode;

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_safe_mode                  = false;
    g_cyclic_enabled             = true;

    scope(exit) {
        g_cyclic_enabled = false;
        quiesceAllTaskThreads();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        resetShmGlobals();
        g_mech_shm       = prevShm;
        g_cyclic_enabled = prevCyclic;
        g_safe_mode      = prevSafe;
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    // 23a. Verify PTHREAD_PRIO_INHERIT on RtPiMutex and Patchbay edge lock
    RtPiMutex testMtx;
    testMtx.initialize(false);
    assertSelfTest(testMtx.hasPriorityInheritance(), "Suite 23a: RtPiMutex failed to enable PTHREAD_PRIO_INHERIT");
    testMtx.lock();
    testMtx.unlock();
    assertSelfTest(patchbayEdgeLockHasPrioInherit(), "Suite 23a: patchbay edge mutex missing PTHREAD_PRIO_INHERIT");

    // Multi-thread contention test (4 threads x 5,000 critical sections — zero force-steal corruption)
    ulong sharedCounter = 0;
    Thread[4] workers;
    foreach (wi; 0 .. 4) {
        workers[wi] = new Thread({
            foreach (_; 0 .. 5000) {
                testMtx.lock();
                sharedCounter = sharedCounter + 1;
                testMtx.unlock();
            }
        });
        workers[wi].start();
    }
    foreach (wi; 0 .. 4) workers[wi].join();
    assertSelfTest(sharedCounter == 20_000UL,
        format("Suite 23a: RtPiMutex lost updates under contention (expected 20000, got %d)", sharedCounter));

    // 23b. Verify pure @nogc cyclic task executes on unregistered createLowLevelThread & populates ShmTaskSlot jitter
    synchronized (g_block_mutex) { g_blocks = []; }
    synchronized (g_task_mutex) {
        PlcTask rtTask;
        rtTask.task_name   = "TASK_RT_1KHZ";
        rtTask.interval_ms = 1.0;
        rtTask.enabled     = true;
        rtTask.priority    = 1;
        g_tasks = [rtTask];
    }
    syncAllTaskThreads();

    bool sawCycles = false;
    for (int waitIter = 0; waitIter < 40; ++waitIter) {
        Thread.sleep(dur!"msecs"(5));
        if (isTaskRunningOnLowLevelThread("TASK_RT_1KHZ") && g_mech_shm.tasks[0].cycle_count >= 15) {
            sawCycles = true;
            break;
        }
    }
    assertSelfTest(sawCycles,
        format("Suite 23b: TASK_RT_1KHZ did not execute on createLowLevelThread (ll=%s, cycles=%d)",
            isTaskRunningOnLowLevelThread("TASK_RT_1KHZ"), g_mech_shm.tasks[0].cycle_count));
    assertSelfTest(g_mech_shm.tasks[0].os_tid > 0 &&
                   g_mech_shm.tasks[0].max_cycle_us >= g_mech_shm.tasks[0].last_cycle_us &&
                   g_mech_shm.tasks[0].max_jitter_us >= 0.0,
        "Suite 23b: ShmTaskSlot telemetry (os_tid / max_cycle_us / max_jitter_us) not populated");
    assertSelfTest(!hasActiveCyclicHalSyncOwner(),
        "Suite 23b: pure low-level RT task should leave fallback HAL sync unowned until a JIT task runs");
}

// ============================================================================
// 24. Wave 2 Control-Plane End-to-End: SIM_MODE Sequence (Clamp -> Move
//     Backstop -> Cut -> Retract), Spotlight Wait/Fault Banners, Safety
//     Interlock Hard-Clamp, Electronic Gearing & .mech_cartridge.json Round-Trip
// ============================================================================
private void testInterlockMatrixFsmSpotlightAndSimMode(string workDir, string repoRootCwd) {
    import std.string : indexOf;
    import scheduler : quiesceAllTaskThreads, g_tasks, g_task_mutex;
    import runtime.control_plane : ensureControlPlaneTablesOnDb, hydrateControlPlaneFromDb,
        stepFsmRunner, stepSafetyInterlocks, resetClearedLatchedInterlocks;
    import runtime.sim_backplane : setSimModeChecked, stepSimBackplaneIngress, stepSimBackplaneEgress, isSimModeActive;
    import runtime.axis_supervisor : ensureAxisConfigTableOnDb, hydrateAxisSupervisorFromDb,
        axisSupervisorIngress, axisSupervisorEgress;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token, g_exec_root_override, g_workspace_root_cached;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : handleMainRequest, g_http_state_initialized;
    import net.routes_fleet : exportFleetSnapshotJson, deployFleetSnapshotJson, computeCartridgeSha256, buildCartridgeCanonicalSummary;

    string shmPath = buildPath(workDir, "s24_cp_shm.bin");
    string dbPath1 = buildPath(workDir, "s24_src.sqlite");
    string dbPath2 = buildPath(workDir, "s24_dst.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 24: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 24: mmap failed");

    auto   prevShm      = g_mech_shm;
    auto   prevDb       = g_db;
    string prevTok      = g_local_api_token;
    bool   prevHttpIn   = g_http_state_initialized;
    string prevExecOvr  = g_exec_root_override;
    string prevWsCached = g_workspace_root_cached;

    quiesceAllTaskThreads();
    unloadAllBlockSos();

    sqlite3* db1 = null;
    sqlite3* db2 = null;
    assertSelfTest(sqlite3_open(dbPath1.toStringz(), &db1) == SQLITE_OK && db1 !is null, "Suite 24: sqlite3_open db1 failed");
    assertSelfTest(sqlite3_open(dbPath2.toStringz(), &db2) == SQLITE_OK && db2 !is null, "Suite 24: sqlite3_open db2 failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db                         = db1;
    g_http_state_initialized     = true;
    g_local_api_token            = "s24_admin_tok_0123456789abcdef";
    g_exec_root_override         = repoRootCwd;
    g_workspace_root_cached      = "";

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        resetShmGlobals();
        g_exec_root_override    = prevExecOvr;
        g_workspace_root_cached = prevWsCached;
        g_http_state_initialized = prevHttpIn;
        g_local_api_token       = prevTok;
        g_db                    = prevDb;
        g_mech_shm              = prevShm;
        if (db1 !is null) sqlite3_close(db1);
        if (db2 !is null) sqlite3_close(db2);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(db1);

    // 24a. Mandatory SQLite CHECK constraint: non-IDLE non-fault state with timeout_ms <= 0 MUST fail!
    {
        char* sqlErr = null;
        int badRc = sqlite3_exec(db1,
            "INSERT INTO fsm_states (machine_name, state_name, state_id, is_fault_state, timeout_ms) VALUES ('M_BAD', 'WORK', 10, 0, 0);".ptr,
            null, null, &sqlErr);
        if (sqlErr !is null) sqlite3_free(sqlErr);
        assertSelfTest(badRc != SQLITE_OK, "Suite 24a: SQLite CHECK constraint failed to reject timeout_ms = 0 on active step!");
    }

    // Pre-register interlock & sequence I/O tags in GVL (P0-02: safety_interlocks never auto-create missing tags!)
    execSql(db1, `INSERT OR REPLACE INTO sys_globals (name, var_type, value_str, persistent, description, initial_value, family, access_scope) VALUES
        ('GuardOpen',     'bool', 'false', 0, 'Blade guard open switch', 'false', 'DI', 'read_write'),
        ('ClampClosed',   'bool', 'false', 0, 'Clamp closed switch',     'false', 'DI', 'read_write'),
        ('CutDone',       'bool', 'false', 0, 'Cut done switch',         'false', 'DI', 'read_write'),
        ('RetractDone',   'bool', 'false', 0, 'Retract done switch',     'false', 'DI', 'read_write'),
        ('ClampSolenoid', 'bool', 'false', 0, 'Clamp solenoid coil',     'false', 'DO', 'read_write'),
        ('CutSolenoid',   'bool', 'false', 0, 'Cut solenoid coil',       'false', 'DO', 'read_write'),
        ('Start',         'bool', 'false', 0, 'Sequence start',          'false', 'SEQ', 'read_write'),
        ('Stop',          'bool', 'false', 0, 'Sequence stop',           'false', 'SEQ', 'read_write'),
        ('Reset',         'bool', 'false', 0, 'Sequence reset',          'false', 'SEQ', 'read_write');`);

    // Configure BACKSTOP master (idx 0) and BACKSTOP_SLAVE (idx 1, 2:1 FollowAxis electronic gearing)
    execSql(db1, "DELETE FROM axis_config;");
    execSql(db1, `INSERT INTO axis_config (
        name, enabled_cfg, motion_axis_idx, units, pulses_per_unit, soft_min, soft_max,
        default_vel, max_vel, default_accel, max_accel, default_decel, max_decel,
        bus_id, follow_master_axis, follow_ratio_num, follow_ratio_den
    ) VALUES
        ('BACKSTOP',       1, 0, 'in', 1000.0, 0.0, 48.0, 20.0, 40.0, 100.0, 200.0, 100.0, 200.0, 'ECAT', '',         1.0, 1.0),
        ('BACKSTOP_SLAVE', 1, 1, 'in', 1000.0, 0.0, 96.0, 40.0, 80.0, 200.0, 400.0, 200.0, 400.0, 'ECAT', 'BACKSTOP', 2.0, 1.0);`);
    hydrateFromActiveDb(true);
    quiesceAllTaskThreads();

    auto postApi24 = (string path, string bodyJsonStr) {
        HttpRequest req;
        req.method   = "POST";
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["authorization"] = "Bearer " ~ g_local_api_token;
        req.headers["content-type"]  = "application/json";
        req.bodyStr  = bodyJsonStr;
        return handleMainRequest(req, false);
    };

    // 24b. Engage SIM_MODE via POST /api/sim/mode
    auto simResp = postApi24("/api/sim/mode", `{"sim_mode":true}`);
    assertSelfTest(simResp.status == 200 && isSimModeActive(g_mech_shm),
        "Suite 24b: POST /api/sim/mode failed to enable SIM_MODE");

    // Deploy Clamp -> Move Backstop -> Cut -> Retract + Safety Interlock via POST /api/control-plane/deploy
    string cpPayload = `{
      "safety_interlocks": [
        {
          "name": "IL_GUARD_CUT",
          "enabled": true,
          "cause_tag": "DI.GuardOpen",
          "cause_op": "==",
          "cause_val": 1,
          "effect_target": "DO.CutSolenoid",
          "safe_val": 0,
          "latch_on_trip": true,
          "message": "Blade guard open — CutSolenoid clamped OFF",
          "sort_order": 10
        }
      ],
      "fsm_machines": [
        {
          "name": "SAW_SEQ",
          "enabled": true,
          "task_name": "",
          "initial_state": "IDLE",
          "fault_state": "FAULT",
          "reset_tag": "SEQ.Reset",
          "start_tag": "SEQ.Start",
          "stop_tag": "SEQ.Stop",
          "description": "Clamp -> Move Backstop -> Cut -> Retract"
        }
      ],
      "fsm_states": [
        {
          "machine_name": "SAW_SEQ", "state_name": "IDLE", "state_id": 0, "is_fault_state": false,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampSolenoid\",\"value_or_tag\":\"0\"},{\"action_op\":\"SET\",\"target_tag\":\"DO.CutSolenoid\",\"value_or_tag\":\"0\"}]",
          "dwell_min_ms": 0, "timeout_ms": 0, "timeout_fault_state": "FAULT", "timeout_msg": ""
        },
        {
          "machine_name": "SAW_SEQ", "state_name": "CLAMP", "state_id": 10, "is_fault_state": false,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampSolenoid\",\"value_or_tag\":\"1\"}]",
          "dwell_min_ms": 10, "timeout_ms": 2000, "timeout_fault_state": "FAULT", "timeout_msg": "Clamp switch timeout"
        },
        {
          "machine_name": "SAW_SEQ", "state_name": "MOVE_BACKSTOP", "state_id": 20, "is_fault_state": false,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"AXIS.BACKSTOP.Enable\",\"value_or_tag\":\"1\"},{\"action_op\":\"SET\",\"target_tag\":\"AXIS.BACKSTOP_SLAVE.Enable\",\"value_or_tag\":\"1\"},{\"action_op\":\"AXIS_MOVE_ABS\",\"target_tag\":\"AXIS.BACKSTOP\",\"value_or_tag\":\"5.0\"}]",
          "dwell_min_ms": 10, "timeout_ms": 4000, "timeout_fault_state": "FAULT", "timeout_msg": "Backstop move timeout"
        },
        {
          "machine_name": "SAW_SEQ", "state_name": "CUT", "state_id": 30, "is_fault_state": false,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"DO.CutSolenoid\",\"value_or_tag\":\"1\"}]",
          "dwell_min_ms": 10, "timeout_ms": 2000, "timeout_fault_state": "FAULT", "timeout_msg": "Cut stroke timeout"
        },
        {
          "machine_name": "SAW_SEQ", "state_name": "RETRACT", "state_id": 40, "is_fault_state": false,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"DO.CutSolenoid\",\"value_or_tag\":\"0\"},{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampSolenoid\",\"value_or_tag\":\"0\"}]",
          "dwell_min_ms": 10, "timeout_ms": 300, "timeout_fault_state": "FAULT", "timeout_msg": "Retract switch did not close in 0.3s"
        },
        {
          "machine_name": "SAW_SEQ", "state_name": "FAULT", "state_id": 99, "is_fault_state": true,
          "entry_actions_json": "[{\"action_op\":\"SET\",\"target_tag\":\"DO.CutSolenoid\",\"value_or_tag\":\"0\"},{\"action_op\":\"AXIS_STOP\",\"target_tag\":\"AXIS.BACKSTOP\",\"value_or_tag\":\"0\"}]",
          "dwell_min_ms": 0, "timeout_ms": 0, "timeout_fault_state": "FAULT", "timeout_msg": ""
        }
      ],
      "fsm_transitions": [
        {"machine_name":"SAW_SEQ","from_state":"IDLE","priority":10,"cond_tag":"SEQ.Start","cond_op":"==","cond_val":1,"to_state":"CLAMP"},
        {"machine_name":"SAW_SEQ","from_state":"CLAMP","priority":10,"cond_tag":"DI.ClampClosed","cond_op":"==","cond_val":1,"to_state":"MOVE_BACKSTOP"},
        {"machine_name":"SAW_SEQ","from_state":"MOVE_BACKSTOP","priority":10,"cond_tag":"AXIS.BACKSTOP.AtTarget","cond_op":"==","cond_val":1,"to_state":"CUT"},
        {"machine_name":"SAW_SEQ","from_state":"CUT","priority":10,"cond_tag":"DI.CutDone","cond_op":"==","cond_val":1,"to_state":"RETRACT"},
        {"machine_name":"SAW_SEQ","from_state":"RETRACT","priority":10,"cond_tag":"DI.RetractDone","cond_op":"==","cond_val":1,"to_state":"IDLE"}
      ]
    }`;
    auto depResp = postApi24("/api/control-plane/deploy", cpPayload);
    assertSelfTest(depResp.status == 200, "Suite 24b: /api/control-plane/deploy failed: " ~ cast(string)depResp.bodyBytes);

    ulong simNowNs = monotonicNs();
    auto stepDeterministicScan = (ulong advanceMs) {
        simNowNs += advanceMs * 1_000_000UL;
        double dtSec = cast(double)advanceMs / 1000.0;
        stepSimBackplaneIngress(g_mech_shm, simNowNs);
        axisSupervisorIngress();
        stepFsmRunner(g_mech_shm, simNowNs, "");
        stepSafetyInterlocks(g_mech_shm, simNowNs);
        axisSupervisorEgress();
        stepSimBackplaneEgress(g_mech_shm, simNowNs, dtSec);
    };

    stepDeterministicScan(5); // initialize IDLE

    // Start sequence -> enters CLAMP, DO.ClampSolenoid == 1
    assertSelfTest(postApi24("/api/sim/inject", `{"tag":"SEQ.Start","value":1}`).status == 200, "Suite 24c: inject Start failed");
    stepDeterministicScan(5);
    assertSelfTest(postApi24("/api/sim/inject", `{"tag":"SEQ.Start","value":0}`).status == 200, "Suite 24c: clear Start failed");
    assertSelfTest(mech_gvl_get_float("DO.ClampSolenoid") == 1.0, "Suite 24c: CLAMP entry action did not set DO.ClampSolenoid=1");

    // Advance >= 220 ms while DI.ClampClosed == 0 -> Spotlight MUST show WAITING + DI.ClampClosed!
    stepDeterministicScan(230);
    FsmSpotlightSnapshot spClamp;
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], spClamp) && spClamp.mode == FSM_MODE_WAITING,
        format("Suite 24c: expected FSM_MODE_WAITING (2) on missing DI.ClampClosed, got mode=%u", spClamp.mode));
    string clampBanner = readFixedStr(spClamp.banner_text);
    assertSelfTest(clampBanner.indexOf("WAITING") >= 0 && clampBanner.indexOf("ClampClosed") >= 0,
        "Suite 24c: Spotlight banner missing plain-English WAITING / ClampClosed explanation: " ~ clampBanner);

    // Close clamp -> transitions to MOVE_BACKSTOP, virtual physics moves BACKSTOP -> 5.0 in & SLAVE -> 10.0 in (2:1)!
    postApi24("/api/sim/inject", `{"tag":"DI.ClampClosed","value":1}`);
    for (int k = 0; k < 180; ++k) {
        stepDeterministicScan(10);
        if (shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], spClamp) && readFixedStr(spClamp.state_name) == "CUT") {
            break;
        }
    }
    assertSelfTest(readFixedStr(spClamp.state_name) == "CUT",
        "Suite 24d: Sequence did not reach CUT after virtual backstop positioning (state=" ~ readFixedStr(spClamp.state_name) ~ ")");
    double masterPos = mech_gvl_get_float("AXIS.BACKSTOP.ActualPos");
    double slavePos  = mech_gvl_get_float("AXIS.BACKSTOP_SLAVE.ActualPos");
    assertSelfTest(fabs(masterPos - 5.0) < 0.02 && fabs(slavePos - 10.0) < 0.05,
        format("Suite 24d: FollowAxis 2:1 electronic gearing mismatch (master=%.4f, slave=%.4f)", masterPos, slavePos));
    assertSelfTest(mech_gvl_get_float("DO.CutSolenoid") == 1.0, "Suite 24d: CUT state did not energize DO.CutSolenoid");

    // Trip safety interlock (DI.GuardOpen = 1) -> MUST hard-clamp DO.CutSolenoid to 0 despite FSM command & latch!
    mech_gvl_set_float("DO.CutSolenoid", 1.0);
    postApi24("/api/sim/inject", `{"tag":"DI.GuardOpen","value":1}`);
    stepDeterministicScan(10);
    assertSelfTest(mech_gvl_get_float("DO.CutSolenoid") == 0.0 &&
                   atomicLoad(g_mech_shm.header.interlock_trip_count) >= 1U,
        "Suite 24e: safety_interlocks failed to hard-clamp DO.CutSolenoid=0 on DI.GuardOpen");
    FsmSpotlightSnapshot spIl;
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[MECH_MAX_FSM_MACHINES - 1], spIl) &&
                   spIl.mode == FSM_MODE_INHIBITED &&
                   readFixedStr(spIl.banner_text).indexOf("INHIBITED:") == 0,
        "Suite 24e: safety_interlocks did not publish INHIBITED spotlight");

    // Clear guard; latch keeps it clamped until explicit interlock reset
    postApi24("/api/sim/inject", `{"tag":"DI.GuardOpen","value":0}`);
    mech_gvl_set_float("DO.CutSolenoid", 1.0);
    stepDeterministicScan(10);
    assertSelfTest(mech_gvl_get_float("DO.CutSolenoid") == 0.0, "Suite 24e: latched interlock released without reset!");
    assertSelfTest(postApi24("/api/control-plane/interlock/reset", `{}`).status == 200, "Suite 24e: interlock reset route failed");

    // Complete cut -> enters RETRACT, then leave DI.RetractDone=0 past 300ms timeout -> MUST trip into FAULT!
    postApi24("/api/sim/inject", `{"tag":"DI.CutDone","value":1}`);
    stepDeterministicScan(20);
    stepDeterministicScan(350);
    FsmSpotlightSnapshot spFlt;
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], spFlt) &&
                   spFlt.mode == FSM_MODE_FAULT &&
                   readFixedStr(spFlt.state_name) == "FAULT",
        "Suite 24f: mandatory timeout_ms failed to transition RETRACT -> FAULT");
    assertSelfTest(atomicLoad(g_mech_shm.flight_ring.head_seq) >= 5U,
        "Suite 24f: ShmFlightRing missing transition / interlock / timeout events");
    {
        import runtime.control_plane : flushFlightRingToSqlite, g_flight_sql_error_count;
        import shm_gvl : triggerFlightFreeze;
        import storage.snapshot_vault : flushDirtyRuntimeToSqlite;
        ulong baseSqlErrs = atomicLoad(g_flight_sql_error_count);
        flushFlightRingToSqlite(db1);
        long fsmLogRows = 0;
        sqlite3_stmt* flSt = null;
        if (sqlite3_prepare_v2(db1, "SELECT COUNT(*) FROM fsm_flight_log;", -1, &flSt, null) == SQLITE_OK && flSt !is null) {
            scope(exit) sqlite3_finalize(flSt);
            if (sqlite3_step(flSt) == SQLITE_ROW) fsmLogRows = sqlite3_column_int64(flSt, 0);
        }
        ulong deltaSqlErrs = atomicLoad(g_flight_sql_error_count) - baseSqlErrs;
        assertSelfTest(fsmLogRows >= 5 && deltaSqlErrs == 0,
            format("Suite 24f: flushFlightRingToSqlite failed to persist >=5 rows to fsm_flight_log (rows=%d, sqlErrs=%u)",
                fsmLogRows, deltaSqlErrs));

        // Verify legacy 5-col flight_recorder coexists cleanly alongside 12-col fsm_flight_log (P0-07)
        triggerFlightFreeze("SELFTEST", "Suite 24f dual-schema coexistence check");
        flushDirtyRuntimeToSqlite();
        long legRows = 0;
        sqlite3_stmt* legSt = null;
        if (sqlite3_prepare_v2(db1, "SELECT COUNT(*) FROM flight_recorder;", -1, &legSt, null) == SQLITE_OK && legSt !is null) {
            scope(exit) sqlite3_finalize(legSt);
            if (sqlite3_step(legSt) == SQLITE_ROW) legRows = sqlite3_column_int64(legSt, 0);
        }
        assertSelfTest(legRows >= 1, "Suite 24f: legacy flight_recorder table insert failed alongside fsm_flight_log");
    }

    // 24g. Full .mech_cartridge.json export, secret redaction & deterministic SHA-256 parity across differing job_queue IDs
    execSql(db1, `INSERT INTO job_queue (job_code, seq_order, part_name, target_pos, qty_req, qty_done, status, notes, updated_ms) VALUES
        ('JOB-24G', 1, 'CUT_FRAC_A', 12.0625, 4, 0, 'PENDING', '1/16 in test', 1000),
        ('JOB-24G', 2, 'CUT_FRAC_B', 24.1875, 2, 0, 'PENDING', '3/16 in test', 1000);`);
    execSql(db1, `INSERT OR REPLACE INTO sys_devices (name, protocol, address, port, db_name, db_user, db_password, api_key, description) VALUES
        ('erp_vault_test', 'MARIADB_MYSQL', '192.0.2.99', 3306, 'mfg_prod', 'plc_ro', 'PlainSecretPass!2026', 'PlainApiKey!2026', 'Vault Redaction Test');`);
    hydrateFromActiveDb(false);

    string sum1 = buildCartridgeCanonicalSummary();
    string sha1 = computeCartridgeSha256();
    JSONValue exported = exportFleetSnapshotJson();
    string exportedRaw = exported.toString();
    assertSelfTest(exportedRaw.indexOf("PlainSecretPass!2026") < 0 &&
                   exportedRaw.indexOf("PlainApiKey!2026") < 0 &&
                   exportedRaw.indexOf("***REDACTED***") >= 0,
        "Suite 24g: exportFleetSnapshotJson leaked plaintext sys_devices secrets!");
    assertSelfTest("safety_interlocks" in exported && exported["safety_interlocks"].array.length == 1 &&
                   "fsm_machines" in exported && exported["fsm_machines"].array.length == 1 &&
                   "fsm_states" in exported && exported["fsm_states"].array.length == 6 &&
                   "fsm_transitions" in exported && exported["fsm_transitions"].array.length == 5,
        "Suite 24g: exportFleetSnapshotJson omitted Wave 2 control-plane tables");

    // Switch to fresh db2, skew job_queue AUTOINCREMENT sequence to an offset (+5), seed node-local secret, and verify sha1 == sha2!
    initSchemaOnDb(db2);
    for (int skew = 0; skew < 5; ++skew) {
        execSql(db2, "INSERT INTO job_queue (job_code, seq_order, part_name, target_pos, qty_req, qty_done, status, notes, updated_ms) VALUES ('SKEW', 99, 'SKEW_PART', 1.0, 1, 0, 'DONE', '', 1);");
    }
    execSql(db2, "DELETE FROM job_queue;");
    execSql(db2, `INSERT OR REPLACE INTO sys_devices (name, protocol, address, port, db_name, db_user, db_password, api_key, description) VALUES
        ('erp_vault_test', 'MARIADB_MYSQL', '192.0.2.99', 3306, 'mfg_prod', 'plc_ro', 'Node2PreservedSecret!', 'Node2PreservedKey!', 'Vault Redaction Test');`);
    g_db = db2;
    hydrateFromActiveDb(true);
    quiesceAllTaskThreads();
    JSONValue impPayload = parseJSON("{}");
    impPayload["snapshot"]          = exported;
    impPayload["preserve_hardware"] = JSONValue(false);
    JSONValue impRes = deployFleetSnapshotJson(impPayload, false);
    assertSelfTest("ok" in impRes && impRes["ok"].type == JSONType.true_,
        "Suite 24g: deployFleetSnapshotJson failed on Wave 2 cartridge: " ~ impRes.toString());

    string sum2 = buildCartridgeCanonicalSummary();
    string sha2 = computeCartridgeSha256();
    if (sha1 != sha2) {
        import std.string : split;
        auto p1 = sum1.split(";");
        auto p2 = sum2.split(";");
        string diffDetail = format("len1=%d len2=%d", p1.length, p2.length);
        size_t maxP = p1.length > p2.length ? p1.length : p2.length;
        for (size_t di = 0; di < maxP; ++di) {
            string s1 = di < p1.length ? p1[di] : "<EOF>";
            string s2 = di < p2.length ? p2[di] : "<EOF>";
            if (s1 != s2) {
                diffDetail ~= format(" | firstDiff[%d]: s1=[%s] vs s2=[%s]", di, s1, s2);
                break;
            }
        }
        assertSelfTest(false,
            format("Suite 24g: computeCartridgeSha256 drifted (sha1=%s != sha2=%s): %s", sha1, sha2, diffDetail));
    }

    string preservedPass = "";
    {
        sqlite3_stmt* pst = null;
        if (sqlite3_prepare_v2(db2, "SELECT db_password FROM sys_devices WHERE name='erp_vault_test';", -1, &pst, null) == SQLITE_OK && pst !is null) {
            scope(exit) sqlite3_finalize(pst);
            if (sqlite3_step(pst) == SQLITE_ROW) preservedPass = colText(pst, 0);
        }
    }
    assertSelfTest(preservedPass == "Node2PreservedSecret!",
        "Suite 24g: importing ***REDACTED*** secret clobbered target node's existing sys_devices.db_password: " ~ preservedPass);

    JSONValue reExported = exportFleetSnapshotJson();
    assertSelfTest(reExported["safety_interlocks"].array.length == 1 &&
                   reExported["fsm_states"].array.length == 6 &&
                   reExported["fsm_transitions"].array.length == 5,
        "Suite 24g: Wave 2 control-plane rows lost on cartridge import");
    bool foundSlaveGear = false;
    foreach (axj; reExported["axis_config"].array) {
        if (axj["name"].str == "BACKSTOP_SLAVE" &&
            axj["follow_master_axis"].str == "BACKSTOP" &&
            fabs(axj["follow_ratio_num"].floating - 2.0) < 1e-6) {
            foundSlaveGear = true;
        }
    }
    assertSelfTest(foundSlaveGear,
        "Suite 24g: axis_config electronic gearing fields did not round-trip through .mech_cartridge.json");
}

// ============================================================================
// 25. Wave 2 MechScope: 1 kHz Lock-Free Ring Sampling, Pre-Trigger Window,
//     RISING & ON_FAULT Single-Shot Capture & /api/scope/snapshot Readout
// ============================================================================
private void testMechScope1kHzRingAndTrigger(string workDir, string repoRootCwd) {
    import std.string : indexOf;
    import runtime.control_plane : stepMechScopeSample;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token, g_exec_root_override, g_workspace_root_cached;
    import net.http_core : handleMainRequest, g_http_state_initialized;

    string shmPath = buildPath(workDir, "s25_scope_shm.bin");
    string dbPath  = buildPath(workDir, "s25_scope.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 25: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 25: mmap failed");

    auto   prevShm      = g_mech_shm;
    auto   prevDb       = g_db;
    string prevTok      = g_local_api_token;
    bool   prevHttpIn   = g_http_state_initialized;
    string prevExecOvr  = g_exec_root_override;
    string prevWsCached = g_workspace_root_cached;

    sqlite3* sDb = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &sDb) == SQLITE_OK && sDb !is null, "Suite 25: sqlite3_open failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db                         = sDb;
    g_http_state_initialized     = true;
    g_local_api_token            = "s25_admin_tok_0123456789abcdef";
    g_exec_root_override         = repoRootCwd;
    g_workspace_root_cached      = "";

    scope(exit) {
        resetShmGlobals();
        g_exec_root_override    = prevExecOvr;
        g_workspace_root_cached = prevWsCached;
        g_http_state_initialized = prevHttpIn;
        g_local_api_token       = prevTok;
        g_db                    = prevDb;
        g_mech_shm              = prevShm;
        if (sDb !is null) sqlite3_close(sDb);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(sDb);
    int ch0Slot = registerOrUpdateGlobal("scope_sig_a", "float", "0.0", 0, "Scope CH0", "", "0.0", 0, false, false, "GENERAL", "read_write");
    int ch1Slot = registerOrUpdateGlobal("scope_sig_b", "float", "0.0", 0, "Scope CH1", "", "0.0", 0, false, false, "GENERAL", "read_write");
    assertSelfTest(ch0Slot >= 0 && ch1Slot >= 0, "Suite 25: failed registering scope probe slots");

    auto callScopeApi = (string method, string path, string bodyJsonStr = "") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["authorization"] = "Bearer " ~ g_local_api_token;
        req.headers["content-type"]  = "application/json";
        req.bodyStr  = bodyJsonStr;
        return handleMainRequest(req, false);
    };

    // 25a. Configure SINGLE + RISING edge @ 5.0 with 25% pre-trigger (1024 pre-samples + 3072 post-samples = 4096)
    auto cfgResp = callScopeApi("POST", "/api/scope/config",
        `{"trigger_mode":"SINGLE","trigger_edge":"RISING","trigger_chan":0,"trigger_level":5.0,"pre_trigger_pct":25,"decimate":1,"channels":["scope_sig_a","scope_sig_b"]}`);
    assertSelfTest(cfgResp.status == 200, "Suite 25a: /api/scope/config failed: " ~ cast(string)cfgResp.bodyBytes);
    auto armResp = callScopeApi("POST", "/api/scope/arm", `{"armed":true}`);
    assertSelfTest(armResp.status == 200, "Suite 25a: /api/scope/arm failed");

    ulong tsNs = 1_000_000_000UL;
    // Feed 1,200 pre-trigger samples (< 5.0), cross 5.0 on sample 1,200, then feed 3,200 post-trigger samples
    for (int s = 0; s < 4500; ++s) {
        double v0 = (s < 1200) ? 1.0 : (5.0 + cast(double)(s - 1200) * 0.01);
        double v1 = cast(double)s;
        mech_gvl_set_float_slot(ch0Slot, v0);
        mech_gvl_set_float_slot(ch1Slot, v1);
        tsNs += 1_000_000UL;
        stepMechScopeSample(g_mech_shm, tsNs, false);
    }

    assertSelfTest(atomicLoad(g_mech_shm.mech_scope.state) == SCOPE_STATE_CAPTURED &&
                   g_mech_shm.mech_scope.armed == 0U,
        format("Suite 25a: RISING single-shot did not complete capture (state=%u, armed=%u)",
            atomicLoad(g_mech_shm.mech_scope.state), g_mech_shm.mech_scope.armed));

    auto snapResp = callScopeApi("GET", "/api/scope/snapshot");
    assertSelfTest(snapResp.status == 200, "Suite 25a: GET /api/scope/snapshot failed");
    JSONValue snap = parseJSON(cast(string)snapResp.bodyBytes);
    long winPts  = snap["window_samples"].integer;
    long trigOff = snap["trig_offset_idx"].integer;
    auto wf0     = snap["waveforms"].array[0]["samples"].array;
    assertSelfTest(winPts == 4096 && trigOff >= 1020 && trigOff <= 1028 && wf0.length == 4096,
        format("Suite 25a: unexpected snapshot window/trig_offset (win=%d, trigOff=%d)", winPts, trigOff));
    assertSelfTest(wf0[cast(size_t)(trigOff - 1)].floating < 5.0 &&
                   wf0[cast(size_t)trigOff].floating >= 5.0,
        "Suite 25a: pre-trigger retention or trigger index misaligned around 5.0 threshold!");

    // 25b. Re-arm SINGLE + ON_FAULT trigger and verify fault capture
    assertSelfTest(callScopeApi("POST", "/api/scope/config",
        `{"trigger_mode":"SINGLE","trigger_edge":"ON_FAULT","trigger_chan":0,"pre_trigger_pct":20,"decimate":1,"channels":["scope_sig_a"]}`).status == 200,
        "Suite 25b: /api/scope/config ON_FAULT failed");
    assertSelfTest(callScopeApi("POST", "/api/scope/arm", `{"armed":true}`).status == 200,
        "Suite 25b: /api/scope/arm ON_FAULT failed");

    for (int s = 0; s < 4400; ++s) {
        mech_gvl_set_float_slot(ch0Slot, (s == 1000) ? -99.0 : 2.5);
        tsNs += 1_000_000UL;
        stepMechScopeSample(g_mech_shm, tsNs, s == 1000);
    }
    assertSelfTest(atomicLoad(g_mech_shm.mech_scope.state) == SCOPE_STATE_CAPTURED,
        "Suite 25b: ON_FAULT single-shot trigger did not complete capture");
}

// ============================================================================
// 26. Wave 2.1 ("Audit Lockdown") Adversarial Verification:
//     (1) Airtight Safety Interlock Pipeline (HTTP/HMI/Header/ManualLease Clamp)
//     (2) Fail-Closed Interlock Tag Resolution, GVL_QUALITY_STALE Trip & Latch Survival
//     (3) Clutched Electronic Gearing (Non-Zero Engage, Master Fault 0xFF20, Cycle Reject)
//     (4) Dead-Man engine_heartbeat_ns Withheld on Wedged Active PlcTask
//     (5) Complete SIM_MODE Clamp, Bumpless SIM->LIVE_HW Reset & IEC 60204-1 Stop/Start
//     (6) Loopback CSRF Header Enforcement, Native .so ADMIN Gate & Per-IP Rate Limiter
// ============================================================================
private void testWave21AuditSafetyInterlocksGearingAndSim(string workDir, string repoRootCwd) {
    import core.stdc.string : strlen;
    import std.string : indexOf;
    import scheduler : quiesceAllTaskThreads, allActivePlcTasksFreshNogc, g_cyclic_enabled, g_safe_mode;
    import runtime.control_plane : hydrateControlPlaneFromDb, stepFsmRunner, stepSafetyInterlocks;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import runtime.axis_supervisor : AxisConfigRow, upsertAxisConfigOnDb, hydrateAxisSupervisorFromDb,
        axisSupervisorIngress, axisSupervisorEgress, AXIS_FAULT_MASTER_AXIS;
    import runtime.sim_backplane : isSimModeActive, setSimModeChecked;
    import hal.hal_core : HalIoPoint, g_io_points, g_hal_mutex, g_hal_do_dirty_mask, mech_hal_digital_write,
        mech_hal_sync_fast_shm, mech_hal_sync_io, rebuildFastHalMirrorTable;
    import hal.hal_can_i2c : mech_can_send, g_sim_suppressed_can_tx;
    import storage.schema_migrate : initSchemaOnDb, setSysKv, g_local_api_token, g_exec_root_override,
        g_workspace_root_cached, ApiKeyRecord, g_api_keys;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.auth_rbac : createOrGetAutoUiSession;
    import net.http_core : handleMainRequest, g_http_state_initialized, resetHttpRateLimiterForTest;
    import webapp_hmi : g_hmi_cfg, g_hmi_mutex;

    static void writeSidecarSlot26(MechShmLayout* shm, int idx, double numVal, long intVal, const(char)* cStrVal, ulong tsOvr = 0UL) {
        if (shm is null || idx < 0 || idx >= cast(int)MECH_MAX_GLOBALS) return;
        auto slot = &shm.globals[idx];
        shmBeginSlotWrite(slot);
        slot.quality    = GVL_QUALITY_GOOD;
        slot.dirty      = 1;
        slot.updated_ns = tsOvr > 0UL ? tsOvr : monotonicNs();
        slot.num_val    = numVal;
        slot.int_val    = intVal;
        if (cStrVal !is null) {
            memset(slot.str_val.ptr, 0, slot.str_val.sizeof);
            size_t sl = strlen(cStrVal);
            if (sl > 239) sl = 239;
            if (sl > 0) memcpy(slot.str_val.ptr, cStrVal, sl);
        }
        shmEndSlotWrite(slot);
    }

    string shmPath = buildPath(workDir, "s26_audit_shm.bin");
    string dbPath  = buildPath(workDir, "s26_audit.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 26: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 26: mmap failed");

    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 26: sqlite open failed");

    auto        prevShm       = g_mech_shm;
    auto        prevDb        = g_db;
    string      prevTok       = g_local_api_token;
    bool        prevHttpIn    = g_http_state_initialized;
    string      prevExecOvr   = g_exec_root_override;
    string      prevWsCached  = g_workspace_root_cached;
    bool        prevCyclic    = g_cyclic_enabled;
    bool        prevSafeMode  = g_safe_mode;
    auto        prevApiKeys   = g_api_keys.dup;
    HalIoPoint[] prevIoPts;
    synchronized (g_hal_mutex) { prevIoPts = g_io_points.dup; }
    JSONValue prevHmiCfg;
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }

    quiesceAllTaskThreads();
    memset(shmMapped, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm                    = cast(MechShmLayout*)shmMapped;
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();
    g_db                          = db;
    g_http_state_initialized      = true;
    g_local_api_token             = "s26_admin_tok_0123456789abcdef";
    g_exec_root_override          = repoRootCwd;
    g_workspace_root_cached       = "";
    g_cyclic_enabled              = true;
    g_safe_mode                   = false;
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        resetHttpRateLimiterForTest();
        resetShmGlobals();
        synchronized (g_hal_mutex) {
            g_io_points = prevIoPts;
            atomicStore(g_hal_do_dirty_mask, 0UL);
        }
        rebuildFastHalMirrorTable();
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        g_api_keys              = prevApiKeys;
        g_cyclic_enabled        = prevCyclic;
        g_safe_mode             = prevSafeMode;
        g_exec_root_override    = prevExecOvr;
        g_workspace_root_cached = prevWsCached;
        g_http_state_initialized = prevHttpIn;
        g_local_api_token       = prevTok;
        g_db                    = prevDb;
        g_mech_shm              = prevShm;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(db);
    setSysKv(db, "require_ui_login", "false");
    execSql(db, `INSERT OR REPLACE INTO sys_globals (name, var_type, value_str, persistent, description, initial_value, family, access_scope) VALUES
        ('LightCurtain', 'bool', 'false', 0, 'Safety light curtain', 'false', 'DI',  'read_write'),
        ('PressRam',     'bool', 'false', 0, 'Hydraulic press ram',  'false', 'DO',  'read_write'),
        ('ClampValve',   'bool', 'false', 0, 'Non-retentive clamp',  'false', 'DO',  'read_write'),
        ('Start',        'bool', 'false', 0, 'FSM Start',            'false', 'SEQ', 'read_write'),
        ('Stop',         'bool', 'false', 0, 'FSM Stop',             'false', 'SEQ', 'read_write'),
        ('Reset',        'bool', 'false', 0, 'FSM Reset',            'false', 'SEQ', 'read_write'),
        ('PartReady',    'bool', 'false', 0, 'FSM sensor',           'false', 'DI',  'read_write');`);

    execSql(db, "DELETE FROM axis_config;");
    execSql(db, `INSERT INTO axis_config (
        name, enabled_cfg, motion_axis_idx, units, pulses_per_unit, soft_min, soft_max,
        default_vel, max_vel, default_accel, max_accel, default_decel, max_decel,
        bus_id, follow_master_axis, follow_ratio_num, follow_ratio_den
    ) VALUES
        ('MASTER_X', 1, 0, 'in', 1000.0, -5.0, 48.0, 20.0, 50.0, 100.0, 200.0, 100.0, 200.0, 'ECAT', '',         1.0, 1.0),
        ('SLAVE_X',  1, 1, 'in', 1000.0, -5.0, 48.0, 20.0, 50.0, 100.0, 200.0, 100.0, 200.0, 'ECAT', 'MASTER_X', 1.0, 1.0);`);
    hydrateFromActiveDb(true);
    quiesceAllTaskThreads();

    // Bind DO_0 header pin to DO.PressRam and HMI button to DO.PressRam
    synchronized (g_hal_mutex) {
        HalIoPoint pt0;
        pt0.point         = "DO_0";
        pt0.direction     = "OUTPUT";
        pt0.io_type       = "DO";
        pt0.driver_mode   = "VIRTUAL_HAL";
        pt0.mirror_global = "DO.PressRam";
        pt0.fail_safe_mode = "FORCE_OFF";
        g_io_points       = [pt0];
        atomicStore(g_hal_do_dirty_mask, 0UL);
    }
    rebuildFastHalMirrorTable();
    synchronized (g_hmi_mutex) {
        g_hmi_cfg = parseJSON(`{"widgets":[{"id":"w_ram","type":"gui_button","watch_global":"DO.PressRam","write_global":"DO.PressRam","set_value":"1"}]}`);
    }

    auto callApi26 = (string method, string path, string bodyJsonStr = "", string tok = "ADMIN") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        if (tok == "ADMIN") req.headers["authorization"] = "Bearer " ~ g_local_api_token;
        else if (tok.length > 0) req.headers["x-mech-token"] = tok;
        req.headers["content-type"] = "application/json";
        req.bodyStr = bodyJsonStr;
        req.rawBody = cast(ubyte[])bodyJsonStr.dup;
        return handleMainRequest(req, false);
    };

    // ------------------------------------------------------------------------
    // 26a & 26b & 26c: Fail-Closed Deploy, Airtight Interlock Clamp & Latch Survival
    // ------------------------------------------------------------------------
    // Typoed cause_tag MUST be rejected with HTTP 400 and NEVER auto-created in GVL!
    auto badDep = callApi26("POST", "/api/control-plane/deploy", `{
      "safety_interlocks": [
        {"name":"IL_TYPO","enabled":true,"cause_tag":"DI.TypoedGhostSensor","cause_op":"==","cause_val":1,"effect_target":"DO.PressRam","safe_val":0,"latch_on_trip":true}
      ]
    }`);
    assertSelfTest(badDep.status == 400 && mech_gvl_find_slot("DI.TypoedGhostSensor") < 0,
        "Suite 26b: deploy failed to reject unresolved interlock cause_tag with HTTP 400!");

    string validCp = `{
      "safety_interlocks": [
        {"name":"IL_CURTAIN_DO","enabled":true,"cause_tag":"DI.LightCurtain","cause_op":"==","cause_val":1,"effect_target":"DO.PressRam","safe_val":0,"latch_on_trip":true,"sort_order":1},
        {"name":"IL_CURTAIN_AX","enabled":true,"cause_tag":"DI.LightCurtain","cause_op":"==","cause_val":1,"effect_target":"AXIS.MASTER_X","safe_val":0,"latch_on_trip":true,"sort_order":2}
      ],
      "fsm_machines": [
        {"name":"PRESS_FSM","enabled":true,"task_name":"","initial_state":"IDLE","fault_state":"FAULT","reset_tag":"SEQ.Reset","start_tag":"SEQ.Start","stop_tag":"SEQ.Stop"}
      ],
      "fsm_states": [
        {"machine_name":"PRESS_FSM","state_name":"IDLE","state_id":0,"is_fault_state":false,"entry_actions_json":"[{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampValve\",\"value_or_tag\":\"0\"}]","dwell_min_ms":0,"timeout_ms":0,"timeout_fault_state":"FAULT"},
        {"machine_name":"PRESS_FSM","state_name":"CLAMP","state_id":10,"is_fault_state":false,"entry_actions_json":"[{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampValve\",\"value_or_tag\":\"1\"}]","dwell_min_ms":0,"timeout_ms":1000,"timeout_fault_state":"FAULT"},
        {"machine_name":"PRESS_FSM","state_name":"FAULT","state_id":99,"is_fault_state":true,"entry_actions_json":"[{\"action_op\":\"SET\",\"target_tag\":\"DO.ClampValve\",\"value_or_tag\":\"0\"}]","dwell_min_ms":0,"timeout_ms":0,"timeout_fault_state":"FAULT"}
      ],
      "fsm_transitions": [
        {"machine_name":"PRESS_FSM","from_state":"IDLE","priority":10,"cond_tag":"SEQ.Start","cond_op":"==","cond_val":1,"to_state":"CLAMP"},
        {"machine_name":"PRESS_FSM","from_state":"CLAMP","priority":10,"cond_tag":"DI.PartReady","cond_op":"==","cond_val":1,"to_state":"IDLE"}
      ]
    }`;
    assertSelfTest(callApi26("POST", "/api/control-plane/deploy", validCp).status == 200,
        "Suite 26a: valid control-plane deploy failed");

    ulong nowNs = monotonicNs();
    mech_gvl_set_bool("DI.LightCurtain", 1);
    stepSafetyInterlocks(g_mech_shm, nowNs);
    mech_hal_sync_fast_shm(g_mech_shm);
    assertSelfTest(g_mech_shm.header.do_state[0] == 0, "Suite 26a: initial header do_state[0] not 0");

    // Attempt 1: HTTP /api/hmi/action trying to energize DO.PressRam=1 while interlocked
    auto hmiTry = callApi26("POST", "/api/hmi/action", `{"id":"w_ram","bind_global":"DO.PressRam","value":"1"}`);
    assertSelfTest(hmiTry.status == 200, "Suite 26a: /api/hmi/action HTTP status unexpected");
    // Out-of-band mech_hal_sync_io removed -> header do_state[0] MUST remain 0 immediately after HTTP handler!
    assertSelfTest(g_mech_shm.header.do_state[0] == 0,
        "Suite 26a: HTTP /api/hmi/action flushed inhibited DO.PressRam=1 to ShmHeader.do_state[0] out-of-band!");
    stepSafetyInterlocks(g_mech_shm, nowNs + 1_000_000UL);
    mech_hal_sync_fast_shm(g_mech_shm);
    assertSelfTest(mech_gvl_get_bool("DO.PressRam") == 0 && g_mech_shm.header.do_state[0] == 0,
        "Suite 26a: RT spine failed to clamp DO.PressRam & do_state[0] to 0");

    // Attempt 2: Direct mech_hal_digital_write(0, 1) setting dirty flag + header bit, followed by mech_hal_sync_io()
    mech_hal_digital_write(0, 1);
    mech_hal_sync_io();
    assertSelfTest(g_mech_shm.header.do_state[0] == 0 && (atomicLoad(g_hal_do_dirty_mask) & 1UL) == 0 && mech_gvl_get_bool("DO.PressRam") == 0,
        "Suite 26a: g_hal_do_dirty_mask / mech_hal_digital_write bypassed safety interlock clamp!");

    // Attempt 3: ManualLease + direct MOTION.AXIS0.Enable / JogFwd while AXIS.MASTER_X is interlocked
    int sBusUp   = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    int sHb      = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    int sM0Rdy   = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    int sM0DrvEn = mech_gvl_find_slot("MOTION.AXIS0.Enabled");
    int sM0Flt   = mech_gvl_find_slot("MOTION.AXIS0.Fault");
    int sM0Sw    = mech_gvl_find_slot("MOTION.AXIS0.Statusword");
    int sM0Pos   = mech_gvl_find_slot("MOTION.AXIS0.ActualPos");
    int sM0Err   = mech_gvl_find_slot("MOTION.AXIS0.ErrorCode");
    int sM0En    = mech_gvl_find_slot("MOTION.AXIS0.Enable");
    int sM0JogF  = mech_gvl_find_slot("MOTION.AXIS0.JogFwd");
    int sM0Tgt   = mech_gvl_find_slot("MOTION.AXIS0.TargetPos");
    int sM1Rdy   = mech_gvl_find_slot("MOTION.AXIS1.Ready");
    int sM1DrvEn = mech_gvl_find_slot("MOTION.AXIS1.Enabled");
    int sM1Flt   = mech_gvl_find_slot("MOTION.AXIS1.Fault");
    int sM1Sw    = mech_gvl_find_slot("MOTION.AXIS1.Statusword");
    int sM1Pos   = mech_gvl_find_slot("MOTION.AXIS1.ActualPos");
    int sM1En    = mech_gvl_find_slot("MOTION.AXIS1.Enable");
    int sM1Tgt   = mech_gvl_find_slot("MOTION.AXIS1.TargetPos");
    assertSelfTest(sBusUp >= 0 && sM0En >= 0 && sM1En >= 0, "Suite 26a: MOTION.AXIS* slots missing");

    writeSidecarSlot26(g_mech_shm, sBusUp, 1.0, 1, "true");
    writeSidecarSlot26(g_mech_shm, sHb, 10.0, 10, "10");
    mech_gvl_set_bool("AXIS.MASTER_X.ManualLease", 1);
    writeSidecarSlot26(g_mech_shm, sM0En,   1.0, 1, "true");
    writeSidecarSlot26(g_mech_shm, sM0JogF, 1.0, 1, "true");
    axisSupervisorIngress();
    stepSafetyInterlocks(g_mech_shm, nowNs + 2_000_000UL);
    axisSupervisorEgress();
    assertSelfTest(!shmReadSlotBool(&g_mech_shm.globals[sM0En]) && !shmReadSlotBool(&g_mech_shm.globals[sM0JogF]),
        "Suite 26a: ManualLease / raw MOTION.AXIS0 bypassed AXIS.MASTER_X safety interlock!");
    mech_gvl_set_bool("AXIS.MASTER_X.ManualLease", 0);

    // Clear DI.LightCurtain = 0, then redeploy control-plane -> latched interlock MUST survive deploy!
    mech_gvl_set_bool("DI.LightCurtain", 0);
    assertSelfTest(callApi26("POST", "/api/control-plane/deploy", validCp).status == 200,
        "Suite 26c: redeploy while idle failed");
    mech_gvl_set_bool("DO.PressRam", 1);
    stepSafetyInterlocks(g_mech_shm, nowNs + 3_000_000UL);
    assertSelfTest(mech_gvl_get_bool("DO.PressRam") == 0,
        "Suite 26c: POST /api/control-plane/deploy wiped active latched safety interlock!");

    // Explicit reset clears latch; then GVL_QUALITY_STALE on DI.LightCurtain (even while value == 0!) MUST trip fail-closed!
    assertSelfTest(callApi26("POST", "/api/control-plane/interlock/reset", `{}`).status == 200, "Suite 26b: interlock reset failed");
    mech_gvl_set_bool("DO.PressRam", 1);
    stepSafetyInterlocks(g_mech_shm, nowNs + 4_000_000UL);
    assertSelfTest(mech_gvl_get_bool("DO.PressRam") == 1, "Suite 26b: DO.PressRam should energize when curtain clear & GOOD");

    int sCurtain = mech_gvl_find_slot("DI.LightCurtain");
    assertSelfTest(sCurtain >= 0, "Suite 26b: DI.LightCurtain slot missing");
    g_mech_shm.globals[sCurtain].quality = GVL_QUALITY_STALE;
    stepSafetyInterlocks(g_mech_shm, nowNs + 5_000_000UL);
    assertSelfTest(mech_gvl_get_bool("DO.PressRam") == 0,
        "Suite 26b: GVL_QUALITY_STALE on DI.LightCurtain failed to trip safety interlock fail-closed!");
    g_mech_shm.globals[sCurtain].quality = GVL_QUALITY_GOOD;
    assertSelfTest(callApi26("POST", "/api/control-plane/interlock/reset", `{}`).status == 200, "Suite 26b: post-stale reset failed");

    // ------------------------------------------------------------------------
    // 26d: FollowAxis Non-Zero Clutch Engagement, Master Fault 0xFF20 & Cycle Reject
    // ------------------------------------------------------------------------
    {
        AxisConfigRow cycRow;
        cycRow.name               = "MASTER_X";
        cycRow.motion_axis_idx    = 0;
        cycRow.follow_master_axis = "SLAVE_X"; // SLAVE_X -> MASTER_X already exists -> 2-axis cycle!
        string cycErr;
        assertSelfTest(!upsertAxisConfigOnDb(db, cycRow, cycErr, true),
            "Suite 26d: upsertAxisConfigOnDb failed to reject MASTER_X <-> SLAVE_X circular FollowAxis loop!");

        AxisConfigRow zeroDenRow;
        zeroDenRow.name               = "SLAVE_X";
        zeroDenRow.motion_axis_idx    = 1;
        zeroDenRow.follow_master_axis = "MASTER_X";
        zeroDenRow.follow_ratio_den   = 0.0;
        assertSelfTest(!upsertAxisConfigOnDb(db, zeroDenRow, cycErr, true),
            "Suite 26d: upsertAxisConfigOnDb failed to reject follow_ratio_den == 0.0!");
    }

    // Master sits at 20.0" (20,000 pulses), Slave sits at 0.0" (0 pulses) -> engage clutch!
    long hbSeq = 20;
    ulong gearTs = monotonicNs();
    writeSidecarSlot26(g_mech_shm, sBusUp,   1.0,    1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sHb,      cast(double)hbSeq, hbSeq, "20", gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Rdy,   1.0,    1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM0DrvEn, 1.0,    1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Flt,   0.0,    0,      "false", gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Sw,    1079.0, 0x0437, "1079",  gearTs); // Operation Enabled
    writeSidecarSlot26(g_mech_shm, sM0Pos,   0.0,    0,      "0",     gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Err,   0.0,    0,      "0",     gearTs);
    writeSidecarSlot26(g_mech_shm, sM1Rdy,   1.0,    1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM1DrvEn, 1.0,    1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM1Flt,   0.0,    0,      "false", gearTs);
    writeSidecarSlot26(g_mech_shm, sM1Sw,    1079.0, 0x0437, "1079",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM1Pos,   0.0,    0,      "0",     gearTs);

    // Ensure rising edge 0 -> 1 on Enable for both axes
    mech_gvl_set_bool("AXIS.MASTER_X.Enable", 0);
    mech_gvl_set_bool("AXIS.SLAVE_X.Enable",  0);
    axisSupervisorIngress();
    axisSupervisorEgress();

    mech_gvl_set_bool("AXIS.MASTER_X.Enable", 1);
    mech_gvl_set_int ("AXIS.MASTER_X.Mode",   3); // ZeroHere at 0 pulses -> isHomed = true, zeroPulseOffset = 0!
    hbSeq++;
    gearTs += 2_000_000UL;
    writeSidecarSlot26(g_mech_shm, sHb, cast(double)hbSeq, hbSeq, "21", gearTs);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(mech_gvl_get_bool("AXIS.MASTER_X.IsHomed") == 1, "Suite 26d: MASTER_X ZeroHere homing failed");

    // Now move MASTER_X to 20.0" (20,000 pulses) BEFORE enabling SLAVE_X!
    mech_gvl_set_int  ("AXIS.MASTER_X.Mode",      1);
    mech_gvl_set_float("AXIS.MASTER_X.TargetPos", 20.0);
    hbSeq++;
    gearTs += 2_000_000UL;
    writeSidecarSlot26(g_mech_shm, sHb,    cast(double)hbSeq, hbSeq, "22",    gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Pos, 20_000.0, 20_000, "20000", gearTs);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(fabs(mech_gvl_get_float("AXIS.MASTER_X.ActualPos") - 20.0) < 1e-4,
        "Suite 26d: MASTER_X ActualPos did not reach 20.0 in");

    // Engage SLAVE_X at 0.0" in FollowAxis (Mode 4) -> MUST clutch at 0.0" with ZERO step jump to 20,000 pulses!
    mech_gvl_set_int ("AXIS.SLAVE_X.Mode",   4);
    mech_gvl_set_bool("AXIS.SLAVE_X.Enable", 1);
    hbSeq++;
    gearTs += 2_000_000UL;
    writeSidecarSlot26(g_mech_shm, sHb,    cast(double)hbSeq, hbSeq, "23",    gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Pos, 20_000.0, 20_000, "20000", gearTs);
    axisSupervisorIngress();
    axisSupervisorEgress();
    long firstSlavePulses = shmReadSlotInt(&g_mech_shm.globals[sM1Tgt]);
    assertSelfTest(shmReadSlotBool(&g_mech_shm.globals[sM1En]) && firstSlavePulses == 0,
        format("Suite 26d: FollowAxis stepped violently on engage (expected 0 pulses, got %d)!", firstSlavePulses));

    // Advance MASTER_X smoothly from 20.0" -> 20.02" (+20 pulses within 2ms slew limit) -> SLAVE_X commands +20 pulses!
    hbSeq++;
    gearTs += 2_000_000UL;
    writeSidecarSlot26(g_mech_shm, sHb,    cast(double)hbSeq, hbSeq, "24",    gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Pos, 20_020.0, 20_020, "20020", gearTs);
    axisSupervisorIngress();
    axisSupervisorEgress();
    long trackedSlavePulses = shmReadSlotInt(&g_mech_shm.globals[sM1Tgt]);
    assertSelfTest(trackedSlavePulses == 20,
        format("Suite 26d: FollowAxis relative clutch failed to track +20 pulse delta (got %d)", trackedSlavePulses));

    // Fault MASTER_X (Fault=true, Statusword 0x0008, ErrorCode 0x3210) -> SLAVE_X MUST disarm & latch AXIS_FAULT_MASTER_AXIS (0xFF20)!
    hbSeq++;
    gearTs += 2_000_000UL;
    writeSidecarSlot26(g_mech_shm, sHb,      cast(double)hbSeq, hbSeq, "25",    gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Flt,   1.0,      1,      "true",  gearTs);
    writeSidecarSlot26(g_mech_shm, sM0DrvEn, 0.0,      0,      "false", gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Sw,    8.0,      0x0008, "8",     gearTs);
    writeSidecarSlot26(g_mech_shm, sM0Err,   12816.0,  0x3210, "12816", gearTs);
    axisSupervisorIngress();
    axisSupervisorEgress();
    assertSelfTest(!shmReadSlotBool(&g_mech_shm.globals[sM1En]) &&
                   mech_gvl_get_bool("AXIS.SLAVE_X.IsFaulted") == 1 &&
                   mech_gvl_get_int("AXIS.SLAVE_X.FaultCode") == AXIS_FAULT_MASTER_AXIS,
        format("Suite 26d: Master drive fault failed to disarm SLAVE_X with 0xFF20 (en=%d, fault=%d, code=0x%X)",
            shmReadSlotBool(&g_mech_shm.globals[sM1En]) ? 1 : 0,
            mech_gvl_get_bool("AXIS.SLAVE_X.IsFaulted"),
            mech_gvl_get_int("AXIS.SLAVE_X.FaultCode")));

    // ------------------------------------------------------------------------
    // 26e: Deadlocked Active PlcTask Halts engine_heartbeat_ns (P0-04)
    // ------------------------------------------------------------------------
    {
        ulong tCheck = monotonicNs();
        g_mech_shm.tasks[2].active      = 1U;
        g_mech_shm.tasks[2].interval_ms = 10U;
        g_mech_shm.tasks[2].last_run_ns = tCheck - 5_000_000UL; // 5 ms ago (fresh)
        assertSelfTest(allActivePlcTasksFreshNogc(g_mech_shm, tCheck, 0),
            "Suite 26e: fresh sibling PlcTask falsely flagged stale");

        g_mech_shm.tasks[2].last_run_ns = tCheck - 400_000_000UL; // 400 ms ago (> 250 ms lease!)
        assertSelfTest(!allActivePlcTasksFreshNogc(g_mech_shm, tCheck, 0),
            "Suite 26e: wedged PlcTask (400 ms stale) failed to halt engine_heartbeat_ns!");
        g_mech_shm.tasks[2].active = 0U;
    }

    // ------------------------------------------------------------------------
    // 26f: IEC 60204-1 Stop/Start/Reset, Bumpless SIM->LIVE_HW, CSRF, RBAC & 429
    // ------------------------------------------------------------------------
    assertSelfTest(callApi26("POST", "/api/sim/mode", `{"sim_mode":true}`).status == 409,
        "Suite 26f: /api/sim/mode failed to reject SIM_MODE entry with HTTP 409 while MASTER_X was armed!");
    assertSelfTest(callApi26("POST", "/api/sim/mode", `{"sim_mode":true,"disarm_first":true}`).status == 200 && isSimModeActive(g_mech_shm),
        "Suite 26f: enable SIM_MODE with disarm_first=true failed");
    {
        ulong baseCanSupp = atomicLoad(g_sim_suppressed_can_tx);
        ubyte[8] dummyCan = [1, 2, 3, 4, 5, 6, 7, 8];
        assertSelfTest(mech_can_send(0, 0x123, dummyCan.ptr, 8) == 1 &&
                       atomicLoad(g_sim_suppressed_can_tx) == baseCanSupp + 1UL,
            "Suite 26f: mech_can_send attempted hardware TX during SIM_MODE instead of suppressing!");
    }

    ulong fsmTs = monotonicNs();
    stepFsmRunner(g_mech_shm, fsmTs, ""); // init IDLE

    // Hold SEQ.Stop = 1 while pulsing SEQ.Start 0 -> 1: Stop MUST dominate Start (stays IDLE)!
    mech_gvl_set_bool("SEQ.Stop",  1);
    mech_gvl_set_bool("SEQ.Start", 1);
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    FsmSpotlightSnapshot sp26;
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], sp26) && readFixedStr(sp26.state_name) == "IDLE",
        "Suite 26f: SEQ.Start overrode active SEQ.Stop (IEC 60204-1 violation)!");

    // Release SEQ.Stop = 0 while SEQ.Start remains held at 1: MUST NOT auto-start without fresh 0->1 Start edge!
    mech_gvl_set_bool("SEQ.Stop", 0);
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], sp26) && readFixedStr(sp26.state_name) == "IDLE",
        "Suite 26f: releasing SEQ.Stop with maintained SEQ.Start=1 auto-started FSM without rising edge!");

    // Cycle SEQ.Start 0 -> 1 cleanly -> transitions IDLE -> CLAMP and sets DO.ClampValve = 1!
    mech_gvl_set_bool("SEQ.Start", 0);
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    mech_gvl_set_bool("SEQ.Start", 1);
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], sp26) &&
                   readFixedStr(sp26.state_name) == "CLAMP" &&
                   mech_gvl_get_bool("DO.ClampValve") == 1,
        "Suite 26f: rising-edge SEQ.Start failed to transition IDLE -> CLAMP");

    // Let CLAMP time out (1000 ms) into FAULT while SEQ.Start is STILL held 1; pulse SEQ.Reset -> returns to IDLE, NOT CLAMP!
    fsmTs += 1_100_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], sp26) && readFixedStr(sp26.state_name) == "FAULT",
        "Suite 26f: CLAMP did not enter FAULT on timeout");
    mech_gvl_set_bool("SEQ.Reset", 1);
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    fsmTs += 5_000_000UL;
    stepFsmRunner(g_mech_shm, fsmTs, "");
    assertSelfTest(shmReadFsmSpotlight(&g_mech_shm.fsm_spotlights[0], sp26) && readFixedStr(sp26.state_name) == "IDLE",
        "Suite 26f: pulsing SEQ.Reset with maintained SEQ.Start=1 restarted motion out of FAULT (IEC 60204-1 §9.2.5.4 violation)!");
    mech_gvl_set_bool("SEQ.Start", 0);
    mech_gvl_set_bool("SEQ.Reset", 0);

    // Energize non-retentive DO.ClampValve=1 in SIM_MODE, expire MOTION.ECAT.Heartbeat, then exit SIM_MODE -> LIVE_HW!
    mech_gvl_set_bool("DO.ClampValve", 1);
    g_mech_shm.globals[sHb].updated_ns = 0;
    string simExitErr;
    int simHttpSt = 200;
    assertSelfTest(setSimModeChecked(false, true, simExitErr, simHttpSt), "Suite 26f: exit SIM_MODE failed: " ~ simExitErr);
    assertSelfTest(!isSimModeActive(g_mech_shm) &&
                   mech_gvl_get_bool("DO.ClampValve") == 0 &&
                   g_mech_shm.globals[sM0Sw].quality == GVL_QUALITY_STALE,
        "Suite 26f: SIM_DRY_RUN -> LIVE_HW failed bumpless coil zeroing or stale MOTION.* marking!");

    // P0-08 RBAC: ENGINEER rejected (403) on native DLANG /api/blocks/save; ADMIN allowed (200)
    {
        generateMechSdkFiles(true);
        ApiKeyRecord kEng;
        kEng.id = 260; kEng.name = "s26_eng"; kEng.key_token = "s26_engineer_key_0123456789abcdef"; kEng.role = "ENGINEER";
        g_api_keys ~= kEng;
        string blkBody = `{"name":"s26_native_blk","block_type":"DLANG","enabled":false,"code":"g.DO.ClampValve = false;"}`;
        assertSelfTest(callApi26("POST", "/api/blocks/save", blkBody, kEng.key_token).status == 403,
            "Suite 26f: ENGINEER was allowed to save native DLANG .so block (P0-08)!");
        auto admSave = callApi26("POST", "/api/blocks/save", blkBody, "ADMIN");
        assertSelfTest(admSave.status == 200,
            format("Suite 26f: ADMIN was rejected on /api/blocks/save (status=%d body=%s)!",
                admSave.status, cast(string)admSave.bodyBytes));
    }

    // P2-04 Loopback CSRF: 127.0.0.1 cookie POST without Origin/Sec-Fetch-Site/X-Requested-With -> 403; with X-Requested-With -> 200!
    {
        string sid = createOrGetAutoUiSession();
        HttpRequest csrfProbe;
        csrfProbe.method   = "POST";
        csrfProbe.path     = "/api/gvl/set";
        csrfProbe.clientIp = "127.0.0.1";
        csrfProbe.headers["host"]   = "127.0.0.1:12000";
        csrfProbe.headers["cookie"] = "mech_sid=" ~ sid;
        csrfProbe.bodyStr  = `{"name":"DO.ClampValve","value":"0"}`;
        csrfProbe.rawBody  = cast(ubyte[])csrfProbe.bodyStr.dup;
        assertSelfTest(handleMainRequest(csrfProbe, false).status == 403,
            "Suite 26f: loopback 127.0.0.1 cookie POST without Origin/X-Requested-With bypassed CSRF guard (P2-04)!");

        csrfProbe.headers["x-requested-with"] = "XMLHttpRequest";
        assertSelfTest(handleMainRequest(csrfProbe, false).status == 200,
            "Suite 26f: loopback cookie POST with X-Requested-With: XMLHttpRequest was rejected!");
    }

    // P2-04 Per-IP Token-Bucket Rate Limiter: flood from synthetic IP -> HTTP 429!
    {
        resetHttpRateLimiterForTest();
        bool saw429 = false;
        for (int r = 0; r < 500; ++r) {
            HttpRequest floodReq;
            floodReq.method   = "GET";
            floodReq.path     = "/api/health";
            floodReq.clientIp = "198.51.100.77";
            if (handleMainRequest(floodReq, false).status == 429) {
                saw429 = true;
                break;
            }
        }
        resetHttpRateLimiterForTest();
        assertSelfTest(saw429, "Suite 26f: per-IP HTTP token-bucket rate limiter failed to return HTTP 429 on flood!");
    }
}

// ============================================================================
// 27. Wave 2.2 ("UI Consolidation, Horizontal Layout & Patchbay Unification"):
//     (1) 2-Tier Domain Navigation, Bloat Purge & 100% Air-Gapped Offline UI Scan
//     (2) Named Multi-Sheet Patchbay, MechLink Rack + Onboard DIO + Port Nodes,
//         Auto-Mirror Binding, Cartridge Export/Import & Deterministic SHA256
//     (3) Snap-On Modules Exact 8-Package Roster & Public vs APT Install Hints
//     (4) MechScope Free-Run Default (CH0 Auto-Bound, CH1..7 Unassigned),
//         :12001?screen=2 Initial Screen Selection & 4-Decimal Cut-List Sample/Delete
// ============================================================================
private void testWave22PatchbaySheetsMechLinkNodesAndUiAirgap(string workDir, string repoRootCwd) {
    import std.string : indexOf, toLower, split;
    import scheduler : quiesceAllTaskThreads, g_cyclic_enabled, g_safe_mode;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos;
    import hal.hal_core : HalIoPoint, g_io_points, g_hal_mutex, g_hal_do_dirty_mask, rebuildFastHalMirrorTable;
    import hal.hal_mechlink : clearMechLinkRegistryForTest, ensureMechLinkTablesOnDb;
    import storage.schema_migrate : initSchemaOnDb, execSql, g_local_api_token, g_exec_root_override,
        g_workspace_root_cached, g_apt_repo_configured_override, g_devices, g_families;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : HttpRequest, HttpResponse, handleMainRequest, g_http_state_initialized, resetHttpRateLimiterForTest;
    import net.routes_fleet : computeCartridgeSha256, deployFleetSnapshotJson;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex, g_hmi_cfg, g_hmi_mutex;

    string shmPath = buildPath(workDir, "s27_wave22_shm.bin");
    string dbPath  = buildPath(workDir, "s27_wave22.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 27: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 27: mmap failed");

    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 27: sqlite open failed");

    ensureWebappMutex();
    auto         prevShm       = g_mech_shm;
    auto         prevDb        = g_db;
    string       prevTok       = g_local_api_token;
    bool         prevHttpIn    = g_http_state_initialized;
    string       prevExecOvr   = g_exec_root_override;
    string       prevWsCached  = g_workspace_root_cached;
    int          prevAptOvr    = g_apt_repo_configured_override;
    bool         prevCyclic    = g_cyclic_enabled;
    bool         prevSafeMode  = g_safe_mode;
    auto         prevDevices   = g_devices.dup;
    auto         prevFamilies  = g_families.dup;
    auto         prevWatchers  = g_watchers.dup;
    HalIoPoint[] prevIoPts;
    synchronized (g_hal_mutex) { prevIoPts = g_io_points.dup; }
    JSONValue prevHmiCfg;
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }
    bool prevWebEnabled;
    string prevWebAuthMode;
    string prevWebServeMode;
    synchronized (g_webapp_mutex) {
        prevWebEnabled   = g_webapp.enabled;
        prevWebAuthMode  = g_webapp.auth_mode;
        prevWebServeMode = g_webapp.serve_mode;
    }

    quiesceAllTaskThreads();
    clearMechLinkRegistryForTest();
    memset(shmMapped, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm                    = cast(MechShmLayout*)shmMapped;
    g_mech_shm.header.magic       = MECH_SHM_MAGIC;
    g_mech_shm.header.version_    = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen  = 1;
    resetShmGlobals();
    g_db                          = db;
    g_http_state_initialized      = true;
    g_local_api_token             = "s27_admin_tok_0123456789abcdef";
    g_exec_root_override          = repoRootCwd;
    g_workspace_root_cached       = "";
    g_apt_repo_configured_override = -1;
    g_cyclic_enabled              = false;
    g_safe_mode                   = false;
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        clearMechLinkRegistryForTest();
        resetHttpRateLimiterForTest();
        resetShmGlobals();
        synchronized (g_hal_mutex) {
            g_io_points = prevIoPts;
            atomicStore(g_hal_do_dirty_mask, 0UL);
        }
        rebuildFastHalMirrorTable();
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        synchronized (g_webapp_mutex) {
            g_webapp.enabled    = prevWebEnabled;
            g_webapp.auth_mode  = prevWebAuthMode;
            g_webapp.serve_mode = prevWebServeMode;
        }
        g_devices                      = prevDevices;
        g_families                     = prevFamilies;
        g_watchers                     = prevWatchers;
        g_apt_repo_configured_override = prevAptOvr;
        g_exec_root_override           = prevExecOvr;
        g_workspace_root_cached        = prevWsCached;
        g_local_api_token              = prevTok;
        g_http_state_initialized       = prevHttpIn;
        g_cyclic_enabled               = prevCyclic;
        g_safe_mode                    = prevSafeMode;
        g_mech_shm                     = prevShm;
        g_db                           = prevDb;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(db);
    ensureMechLinkTablesOnDb(db);

    HttpResponse callApi27(string method, string path, string bodyJson = "", bool isWebAppPort = false) {
        HttpRequest req;
        req.method   = method;
        auto qIdx = path.indexOf("?");
        if (qIdx >= 0) {
            req.path = path[0 .. qIdx];
            string qs = path[qIdx + 1 .. $];
            foreach (pair; qs.split("&")) {
                if (pair.length == 0) continue;
                auto eqIdx = pair.indexOf("=");
                if (eqIdx >= 0) req.queryParams[pair[0 .. eqIdx]] = pair[eqIdx + 1 .. $];
                else req.queryParams[pair] = "";
            }
        } else {
            req.path = path;
        }
        req.clientIp = "127.0.0.1";
        req.headers["host"]             = isWebAppPort ? "127.0.0.1:12001" : "127.0.0.1:12000";
        req.headers["origin"]           = isWebAppPort ? "http://127.0.0.1:12001" : "http://127.0.0.1:12000";
        req.headers["x-requested-with"] = "XMLHttpRequest";
        req.headers["x-mech-token"]     = g_local_api_token;
        if (bodyJson.length > 0) {
            req.bodyStr = bodyJson;
            req.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return handleMainRequest(req, isWebAppPort);
    }

    static void assertAirGappedText27(string label, string content) {
        size_t pos = 0;
        while (pos < content.length) {
            ptrdiff_t h1 = content[pos .. $].indexOf("http://");
            ptrdiff_t h2 = content[pos .. $].indexOf("https://");
            ptrdiff_t rel = -1;
            if (h1 >= 0 && (h2 < 0 || h1 <= h2)) rel = h1;
            else if (h2 >= 0) rel = h2;
            if (rel < 0) break;
            size_t uStart = pos + cast(size_t)rel;
            size_t uEnd = uStart;
            while (uEnd < content.length) {
                char c = content[uEnd];
                if (c <= ' ' || c == '"' || c == '\'' || c == '`' || c == '<' || c == '>' || c == ')') break;
                uEnd++;
            }
            string url = content[uStart .. uEnd];
            bool allowed = url.indexOf("http://www.w3.org/2000/svg") == 0 ||
                           url.indexOf("http://127.0.0.1") == 0 ||
                           url.indexOf("http://localhost") == 0;
            assertSelfTest(allowed, "Suite 27a: non-airgapped external URL in " ~ label ~ ": " ~ url);
            pos = uEnd;
        }
    }

    // ------------------------------------------------------------------------
    // 27a: 2-Tier Domain Navigation, Bloat Purge & 100% Air-Gapped Offline UI
    // ------------------------------------------------------------------------
    {
        auto rootResp = callApi27("GET", "/");
        string html = cast(string)rootResp.bodyBytes;
        assertSelfTest(rootResp.status == 200 && html.length > 4096, "Suite 27a: GET / failed");
        assertSelfTest(html.indexOf("v" ~ MECH_STUDIO_VERSION) >= 0,
            "Suite 27a: :12000 HTML missing v" ~ MECH_STUDIO_VERSION ~ " version stamp");
        assertSelfTest(html.indexOf("Axes (") >= 0 && html.indexOf("closeMotionDock()") >= 0,
            "Suite 27a: :12000 HTML missing Axes (N) quick-jog toggle or closeMotionDock()");
        assertSelfTest(html.indexOf("Master Hardware Interlocks: Evaluated every 1 ms AFTER all Function Blocks and Sequences") >= 0 &&
                       html.indexOf("Trigger Condition (Guard / Sensor / Fault)") >= 0 &&
                       html.indexOf("Forced Safe Output (Axis / Valve / Coil)") >= 0 &&
                       html.indexOf("Safe State Value") >= 0 &&
                       html.indexOf("Latch Until Reset") >= 0,
            "Suite 27a: Safety Interlock Matrix missing plain-English explanation strip or shop-English headers");
        assertSelfTest(html.indexOf("Save Screen") >= 0 &&
                       html.indexOf("Open Screen") >= 0 &&
                       html.indexOf("Manage Cut-List / Seed Demo Jobs") >= 0,
            "Suite 27a: HMI Builder missing Save Screen / Open Screen (:12001) / Manage Cut-List buttons");

        // Bloat purge assertions: GPS, Edge AI, and standalone Process Mapper must be absent from :12000
        assertSelfTest(html.indexOf("mod_gps.js") < 0 &&
                       html.indexOf("mod_ai.js") < 0 &&
                       html.indexOf("GPS &amp; GNSS") < 0 &&
                       html.indexOf("Edge AI &amp; Local ML") < 0 &&
                       html.indexOf("Process Mapper") < 0,
            "Suite 27a: retired GPS / Edge AI / Process Mapper bloat still present in :12000 HTML!");

        assertAirGappedText27("GET / (:12000 HTML)", html);
        foreach (jsPath; [
            "/ui/app.js",
            "/ui/modules/mod_core.js",
            "/ui/modules/mod_auth_api.js",
            "/ui/modules/mod_devices.js",
            "/ui/modules/mod_patchbay.js",
            "/ui/modules/mod_studio.js",
            "/ui/modules/mod_hmi.js",
            "/ui/modules/mod_sequences.js",
            "/ui/modules/mod_scope.js"
        ]) {
            auto jsResp = callApi27("GET", jsPath);
            assertSelfTest(jsResp.status == 200, "Suite 27a: failed serving " ~ jsPath);
            string jsTxt = cast(string)jsResp.bodyBytes;
            assertAirGappedText27(jsPath, jsTxt);
            if (jsPath == "/ui/app.js") {
                assertSelfTest(jsTxt.indexOf("Control & Automation") >= 0 &&
                               jsTxt.indexOf("Field I/O & HMI") >= 0 &&
                               jsTxt.indexOf("Data & Integrations") >= 0 &&
                               jsTxt.indexOf("Appliance & System") >= 0,
                    "Suite 27a: app.js missing 4 canonical top-level domain labels");
            }
        }
    }

    // ------------------------------------------------------------------------
    // 27b: Multi-Sheet Patchbay + MechLink Rack + Local DIO + Custom Port Node
    // ------------------------------------------------------------------------
    synchronized (g_db_mutex) {
        execSql(db, `INSERT OR REPLACE INTO hal_io_points
            (point, direction, mirror_global, description, bcm_pin, active_low, state, updated_at, fail_safe_mode, watchdog_global, io_type, driver_mode, target_block, target_hal_driver, target_hal_fn, target_device, on_payload, off_payload, hw_address, analog_value, unit)
            VALUES ('DI_0', 'IN', '', 'Onboard Home Sensor', 0, 0, 0, '12:00:00', 'FORCE_OFF', '', 'DI', 'VIRTUAL_HAL', '', '', '', '', '', '', '/dev/shm/mech_gvl:DI_0', 0.0, '');`);
        execSql(db, `INSERT OR REPLACE INTO nic_roles (ifname, role, ipv4_cidr, updated_at)
            VALUES ('enp3s0_io', 'DEDICATED_LOCAL_IO', '192.168.77.1/24', '12:00:00');`);
        execSql(db, `INSERT OR REPLACE INTO mechlink_nodes
            (uid_hex, alias_name, family_name, slot_num, io_ifname, assigned_ip, endpoint, udp_port,
             node_model, fw_version, mac_str, lease_timeout_ms, manifest_hash32, config_gen32,
             manifest_json, overrides_json, adopted_at)
            VALUES ('5031414D53415701', 'p1am_saw_rack', 'P1AM_SAW_RACK', 1, 'enp3s0_io', '192.168.77.11', '192.168.77.11', 12077,
             'P1AM-200', '1.2.0', 'none', 250, 305419896, 1,
             '{"slots":[{"slot_idx":1,"module_kind":1,"channel_count":1,"param_count":0,"module_code":1,"module_name":"P1-08SIM"},{"slot_idx":2,"module_kind":2,"channel_count":1,"param_count":0,"module_code":2,"module_name":"P1-08TD2"},{"slot_idx":3,"module_kind":8,"channel_count":0,"param_count":0,"module_code":8,"module_name":"P1-04PWM-POS"}],"channels":[{"chan_id":0,"slot_idx":1,"phys_ch":1,"data_type":1,"flags":0,"default_name":"s1_di1","tag_name":"s1_di1","unit_str":""},{"chan_id":1,"slot_idx":2,"phys_ch":1,"data_type":2,"flags":0,"default_name":"s2_do1","tag_name":"s2_do1","unit_str":""}],"params":[],"rpcs":[]}',
             '{}', datetime('now'));`);
    }
    hydrateFromActiveDb(true);

    // Pre-deploy Patchbay state must surface MechLink rack, local_dio_0, and host_ports
    {
        auto stResp = callApi27("GET", "/api/patchbay/state");
        assertSelfTest(stResp.status == 200, "Suite 27b: GET /api/patchbay/state failed");
        auto sj = parseJSON(cast(string)stResp.bodyBytes);
        assertSelfTest("mechlink_racks" in sj && sj["mechlink_racks"].array.length == 1 &&
                       sj["mechlink_racks"][0]["node_id"].str == "mechlink_p1am_saw_rack" &&
                       sj["mechlink_racks"][0]["axis_ports"].array.length == 1 &&
                       sj["mechlink_racks"][0]["pins"].array.length == 2,
            "Suite 27b: /api/patchbay/state failed to expose hydrated MechLink rack pins + positioner axis: " ~ sj.toString());
        assertSelfTest("local_io_nodes" in sj && sj["local_io_nodes"].array.length == 1 &&
                       sj["local_io_nodes"][0]["node_id"].str == "local_dio_0",
            "Suite 27b: /api/patchbay/state failed to expose onboard hal_io_points as local_dio_0");
        assertSelfTest("host_ports" in sj && sj["host_ports"].array.length >= 1,
            "Suite 27b: /api/patchbay/state failed to expose host_ports");
    }

    // Deploy multi-sheet Patchbay wiring: local_dio_0 (DI.DI_0 -> pin_home_tag) + MechLink (P1AM_SAW_RACK.s1_di1 -> pin_lim_neg_tag + bus_id P1AM_SAW_RACK:0 -> SAW_FEED drive)
    // plus a second sheet "Safety & Aux I/O" hosting a Modbus TCP port-bound node with custom wireable pin DO.VfdRun!
    string pbDeployJson = `{
        "sheets": ["Main Sheet", "Safety & Aux I/O"],
        "axes": [{
            "name": "SAW_FEED",
            "bus_id": "P1AM_SAW_RACK",
            "motion_axis_idx": 0,
            "units": "in",
            "pulses_per_unit": 2000.0,
            "soft_min": 0.0,
            "soft_max": 72.0,
            "max_vel": 12.0,
            "max_accel": 40.0,
            "pin_home_tag": "DI.DI_0",
            "pin_lim_neg_tag": "P1AM_SAW_RACK.s1_di1",
            "pin_lim_pos_tag": "",
            "pin_estop_tag": ""
        }],
        "nodes": [
            {"node_id": "local_dio_0",            "node_type": "local_io",        "pos_x": 60,  "pos_y": 80,  "sheet_name": "Main Sheet",       "meta_json": "{}"},
            {"node_id": "mechlink_p1am_saw_rack", "node_type": "mechlink_rack",   "pos_x": 60,  "pos_y": 280, "sheet_name": "Main Sheet",       "meta_json": "{\"uid_hex\":\"5031414D53415701\",\"alias_name\":\"p1am_saw_rack\"}"},
            {"node_id": "axis_SAW_FEED",          "node_type": "axis_supervisor", "pos_x": 520, "pos_y": 140, "sheet_name": "Main Sheet",       "meta_json": "{}"},
            {"node_id": "mb_vfd_1",               "node_type": "remote_ip",       "pos_x": 120, "pos_y": 110, "sheet_name": "Safety & Aux I/O", "meta_json": "{\"name\":\"Spindle VFD\",\"protocol\":\"MODBUS_TCP\",\"port_id\":\"enp3s0_io\",\"ip\":\"192.168.77.50:502\",\"pins\":[{\"name\":\"VfdRun\",\"io_type\":\"DO\",\"addr\":\"1\",\"tag\":\"DO.VfdRun\"}]}"}
        ]
    }`;
    {
        auto depResp = callApi27("POST", "/api/patchbay/deploy", pbDeployJson);
        assertSelfTest(depResp.status == 200,
            format("Suite 27b: POST /api/patchbay/deploy failed (%d): %s", depResp.status, cast(string)depResp.bodyBytes));

        // Onboard DI_0 mirror_global must have been auto-bound to "DI.DI_0" so real hardware edges feed SAW_FEED home switch!
        string boundMirror;
        synchronized (g_hal_mutex) {
            if (g_io_points.length > 0) boundMirror = g_io_points[0].mirror_global;
        }
        assertSelfTest(boundMirror == "DI.DI_0" && getGlobalSlotIndexStrict("DI", "DI_0") >= 0,
            "Suite 27b: Patchbay deploy failed to auto-bind g_io_points[0].mirror_global = 'DI.DI_0' (got '" ~ boundMirror ~ "')");
        assertSelfTest(getGlobalSlotIndexStrict("DO", "VfdRun") >= 0,
            "Suite 27b: Patchbay deploy failed to materialize custom Modbus node pin DO.VfdRun in GVL");

        auto stAfter = parseJSON(cast(string)callApi27("GET", "/api/patchbay/state").bodyBytes);
        assertSelfTest(stAfter["sheets"].array.length == 2 &&
                       stAfter["sheets"][0].str == "Main Sheet" &&
                       stAfter["sheets"][1].str == "Safety & Aux I/O",
            "Suite 27b: multi-sheet ordered list did not round-trip in /api/patchbay/state");

        bool sawHomeFromLocalDio = false;
        bool sawLimFromMechLink  = false;
        bool sawDrvFromMechLink  = false;
        foreach (wj; stAfter["wires"].array) {
            if (wj["id"].str == "w_home_SAW_FEED" && wj["from_node"].str == "local_dio_0") sawHomeFromLocalDio = true;
            if (wj["id"].str == "w_lim_neg_SAW_FEED" && wj["from_node"].str == "mechlink_p1am_saw_rack") sawLimFromMechLink = true;
            if (wj["id"].str == "w_drv_SAW_FEED" && wj["from_node"].str == "mechlink_p1am_saw_rack") sawDrvFromMechLink = true;
        }
        assertSelfTest(sawHomeFromLocalDio && sawLimFromMechLink && sawDrvFromMechLink,
            "Suite 27b: wires did not resolve to local_dio_0 / mechlink_p1am_saw_rack source cards: " ~ stAfter["wires"].toString());

        bool sawVfdSheet = false;
        foreach (rd; stAfter["remote_devices"].array) {
            if (rd["node_id"].str == "mb_vfd_1" &&
                rd["sheet_name"].str == "Safety & Aux I/O" &&
                rd["pins"].array.length == 1 &&
                rd["pins"][0]["tag"].str == "DO.VfdRun") {
                sawVfdSheet = true;
            }
        }
        assertSelfTest(sawVfdSheet, "Suite 27b: remote_ip node sheet_name / custom pins missing in /api/patchbay/state");
    }

    // Cartridge SHA256 determinism & .mech_cartridge.json export/import round-trip for multi-sheet Patchbay
    {
        string shaA1 = computeCartridgeSha256();
        string shaA2 = computeCartridgeSha256();
        assertSelfTest(shaA1.length == 64 && shaA1 == shaA2,
            "Suite 27b: computeCartridgeSha256 non-deterministic on multi-sheet Patchbay");

        auto expResp = callApi27("GET", "/api/cartridge/export_json");
        assertSelfTest(expResp.status == 200, "Suite 27b: GET /api/cartridge/export_json failed");
        auto expJson = parseJSON(cast(string)expResp.bodyBytes);
        assertSelfTest("patchbay_sheets" in expJson &&
                       expJson["patchbay_sheets"].array.length == 2 &&
                       expJson["patchbay_sheets"][1].str == "Safety & Aux I/O",
            "Suite 27b: exported .mech_cartridge.json missing patchbay_sheets");

        // Mutate sheet list -> SHA256 must change; then restore expJson -> SHA256 must match shaA1!
        string pbRenamed = `{
            "sheets": ["Main Sheet", "Renamed Sheet"],
            "axes": [],
            "nodes": [{"node_id": "mb_vfd_1", "node_type": "remote_ip", "pos_x": 120, "pos_y": 110, "sheet_name": "Renamed Sheet", "meta_json": "{}"}]
        }`;
        assertSelfTest(callApi27("POST", "/api/patchbay/deploy", pbRenamed).status == 200, "Suite 27b: rename deploy failed");
        string shaMut = computeCartridgeSha256();
        assertSelfTest(shaMut != shaA1, "Suite 27b: computeCartridgeSha256 ignored Patchbay sheet change!");

        JSONValue impRes = deployFleetSnapshotJson(expJson, false);
        assertSelfTest(impRes["ok"].type == JSONType.true_, "Suite 27b: deployFleetSnapshotJson restore failed: " ~ impRes.toString());
        string shaRestored = computeCartridgeSha256();
        assertSelfTest(shaRestored == shaA1,
            format("Suite 27b: restored multi-sheet cartridge SHA256 mismatch (%s != %s)", shaRestored, shaA1));
    }

    // ------------------------------------------------------------------------
    // 27c: Snap-On Modules Exact 8-Package Roster & Public vs APT Install Hints
    // ------------------------------------------------------------------------
    {
        import std.process : environment;
        string prevPkgEnv = environment.get("MECH_PACKAGES_DIR", "");
        string s27PkgDir  = buildPath(workDir, "s27_packages_d");
        mkdirRecurse(s27PkgDir);
        environment["MECH_PACKAGES_DIR"] = s27PkgDir;
        scope(exit) {
            if (prevPkgEnv.length > 0) environment["MECH_PACKAGES_DIR"] = prevPkgEnv;
            else environment.remove("MECH_PACKAGES_DIR");
            g_apt_repo_configured_override = prevAptOvr;
        }

        g_apt_repo_configured_override = 0; // 0 = Public / standalone node without custom APT mirror
        auto pubResp = callApi27("GET", "/api/snapon/modules");
        assertSelfTest(pubResp.status == 200, "Suite 27c: GET /api/snapon/modules failed");
        auto pubJson = parseJSON(cast(string)pubResp.bodyBytes);
        assertSelfTest(pubJson["ok"].type == JSONType.true_ &&
                       pubJson["apt_repo_configured"].type == JSONType.false_ &&
                       pubJson["mech_ai_installed"].type == JSONType.false_,
            "Suite 27c: public /api/snapon/modules flags mismatch: " ~ pubJson.toString());
        auto mods = pubJson["modules"].array;
        assertSelfTest(mods.length == 9, format("Suite 27c: expected exact 9 Snap-On modules, got %d", mods.length));
        foreach (m; mods) {
            string pkg = m["package"].str;
            assertSelfTest(pkg != "mech-ai" && pkg != "mech-voice",
                "Suite 27c: retired bloat package still present in /api/snapon/modules: " ~ pkg);
            string hint = m["install_hint"].str;
            assertSelfTest(hint.indexOf("dpkg -i") >= 0 && hint.indexOf("apt-get install") < 0,
                "Suite 27c: public node leaked hardcoded apt-get install hint: " ~ hint);
        }

        g_apt_repo_configured_override = 1; // 1 = Appliance with configured APT mirror
        auto aptJson = parseJSON(cast(string)callApi27("GET", "/api/snapon/modules").bodyBytes);
        assertSelfTest(aptJson["apt_repo_configured"].type == JSONType.true_ &&
                       aptJson["modules"][0]["install_hint"].str.indexOf("apt-get install") >= 0,
            "Suite 27c: configured APT mirror did not show apt-get install hint");
    }

    // ------------------------------------------------------------------------
    // 27d: MechScope Free-Run Default, Cut-List 4-Decimal Sample/Delete & :12001?screen=2
    // ------------------------------------------------------------------------
    {
        auto scJson = parseJSON(cast(string)callApi27("GET", "/api/scope/config").bodyBytes);
        assertSelfTest(scJson["ok"].type == JSONType.true_ &&
                       scJson["armed"].type == JSONType.true_ &&
                       scJson["trigger_mode"].integer == 0,
            "Suite 27d: MechScope did not default to Armed + Free Run (trigger_mode=0): " ~ scJson.toString());
        auto chArr = scJson["channels"].array;
        assertSelfTest(chArr.length == 8 && chArr[0].str.length > 0,
            "Suite 27d: MechScope CH 0 was not auto-bound on startup");
        for (size_t ci = 1; ci < 8; ci++) {
            assertSelfTest(chArr[ci].str.length == 0,
                format("Suite 27d: MechScope CH %d should default unassigned (''), got '%s'", ci, chArr[ci].str));
        }

        // Seed Sample Cut-List via POST /api/queue/sample -> verify 4-decimal 64.0625" precision & row delete
        auto smpResp = callApi27("POST", "/api/queue/sample", `{"job_code":"SAMPLE-CUTS"}`);
        assertSelfTest(smpResp.status == 200, "Suite 27d: POST /api/queue/sample failed");
        auto smpJson = parseJSON(cast(string)smpResp.bodyBytes);
        assertSelfTest(smpJson["ok"].type == JSONType.true_ &&
                       smpJson["items"].array.length == 4 &&
                       fabs(smpJson["items"][0]["target_pos"].floating - 64.0625) < 1e-6,
            "Suite 27d: /api/queue/sample did not preserve 4-decimal 64.0625 target_pos: " ~ smpJson.toString());
        long delId = smpJson["items"][3]["id"].integer;
        auto delResp = callApi27("POST", "/api/queue/delete", format(`{"id":%d}`, delId));
        auto delJson = parseJSON(cast(string)delResp.bodyBytes);
        assertSelfTest(delResp.status == 200 && delJson["items"].array.length == 3,
            "Suite 27d: POST /api/queue/delete failed to remove row");

        // :12001 URL query screen selection (?screen=2 -> SCREEN 3 = index 2)
        synchronized (g_hmi_mutex) {
            g_hmi_cfg = parseJSON(`{
                "title": "SAW OPS",
                "base_w": 1024,
                "base_h": 600,
                "tabs": ["MAIN OPS", "SAFETY", "CUT QUEUE"],
                "widgets": [{"id": "w_jt", "type": "job_table", "tab_index": 2, "x": 20, "y": 80, "w": 600, "h": 320, "unit": "in"}]
            }`);
        }
        synchronized (g_webapp_mutex) {
            g_webapp.enabled    = true;
            g_webapp.auth_mode  = "OPEN";
            g_webapp.serve_mode = "CANVAS_WEB_HMI";
        }
        auto hmiScreenResp = callApi27("GET", "/?screen=2", "", true);
        string hmiHtml = cast(string)hmiScreenResp.bodyBytes;
        assertSelfTest(hmiScreenResp.status == 200 &&
                       hmiHtml.indexOf("const INITIAL_SCREEN_IDX = 2;") >= 0 &&
                       hmiHtml.indexOf("Load Sample Cut-List") >= 0 &&
                       hmiHtml.indexOf("+ Add Cut / Preset") >= 0,
            "Suite 27d: :12001/?screen=2 failed to select INITIAL_SCREEN_IDX=2 or render inline Cut-List controls");
    }
}

// ============================================================================
// SUITE 28: Wave 2.3 — Equipment Object Bundles, Cross-Bus Valve Axis, iGX800 & SDK
// ============================================================================

private void testWave23EquipmentBundlesValveAxisIgxAndSdk(string workDir, string repoRootCwd) {
    import std.file : readText;
    import std.string : indexOf, split;
    import shm_layout;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos, g_mech_build_dir;
    import runtime.axis_supervisor : axisSupervisorIngress, axisSupervisorEgress, loadAxisConfigsFromDb;
    import runtime.equipment_bundles : bundleSupervisorIngress, bundleSupervisorEgress, loadEquipmentBundlesFromDb;
    import runtime.control_plane : stepSafetyInterlocks;
    import runtime.sim_backplane : stepSimBackplaneIngress, stepSimBackplaneEgress, setSimModeChecked, isSimModeActive;
    import net.http_core : handleMainRequest, g_http_state_initialized, resetHttpRateLimiterForTest;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex;

    // Guardrail check: Mech-ABI v3 layout MUST remain 100% frozen!
    static assert(SHM_GVL_VERSION == 3);
    static assert(MECH_MAX_GLOBALS == 4096);
    static assert(MECH_SHM_TOTAL_BYTES == 1_637_632);

    string shmPath = buildPath(workDir, "s28_wave23_shm.bin");
    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 28: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 28: mmap failed");

    string dbPath = buildPath(workDir, "s28_wave23_bundles.sqlite");
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 28: sqlite open failed");

    ensureWebappMutex();
    auto         prevShm      = g_mech_shm;
    auto         prevDb       = g_db;
    string       prevTok      = g_local_api_token;
    bool         prevHttpIn   = g_http_state_initialized;
    string       prevExecOvr  = g_exec_root_override;
    string       prevWsCached = g_workspace_root_cached;
    bool         prevCyclic   = g_cyclic_enabled;
    bool         prevSafeMode = g_safe_mode;
    auto         prevDevices  = g_devices.dup;
    auto         prevFamilies = g_families.dup;
    auto         prevWatchers = g_watchers.dup;

    quiesceAllTaskThreads();
    memset(shmMapped, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();
    g_db                     = db;
    g_http_state_initialized = true;
    g_local_api_token        = "s28_admin_tok_0123456789abcdef";
    g_exec_root_override     = repoRootCwd;
    g_workspace_root_cached  = "";
    g_cyclic_enabled         = false;
    g_safe_mode              = false;
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetHttpRateLimiterForTest();
        resetShmGlobals();
        g_devices                = prevDevices;
        g_families               = prevFamilies;
        g_watchers               = prevWatchers;
        g_exec_root_override     = prevExecOvr;
        g_workspace_root_cached  = prevWsCached;
        g_local_api_token        = prevTok;
        g_http_state_initialized = prevHttpIn;
        g_cyclic_enabled         = prevCyclic;
        g_safe_mode              = prevSafeMode;
        g_mech_shm               = prevShm;
        g_db                     = prevDb;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(db);
    execSql(db, "DELETE FROM axis_config;");
    execSql(db, "DELETE FROM equipment_bundles;");
    resetShmGlobals();
    hydrateFromActiveDb(true);

    HttpResponse callApi28(string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method   = method;
        auto qIdx = path.indexOf("?");
        if (qIdx >= 0) {
            req.path = path[0 .. qIdx];
            string qs = path[qIdx + 1 .. $];
            foreach (pair; qs.split("&")) {
                if (pair.length == 0) continue;
                auto eqIdx = pair.indexOf("=");
                if (eqIdx >= 0) req.queryParams[pair[0 .. eqIdx]] = pair[eqIdx + 1 .. $];
                else req.queryParams[pair] = "";
            }
        } else {
            req.path = path;
        }
        req.clientIp                    = "127.0.0.1";
        req.headers["host"]             = "127.0.0.1:12000";
        req.headers["origin"]           = "http://127.0.0.1:12000";
        req.headers["x-requested-with"] = "XMLHttpRequest";
        req.headers["x-mech-token"]     = g_local_api_token;
        req.headers["content-type"]     = "application/json";
        if (bodyJson.length > 0) {
            req.bodyStr = bodyJson;
            req.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return handleMainRequest(req, false);
    }

    ulong simNowNs = 10_000_000_000UL;
    void stepSpineScan28(ulong dtNs = 1_000_000UL) {
        simNowNs += dtNs;
        stepSimBackplaneIngress(g_mech_shm, simNowNs);
        axisSupervisorIngress(g_mech_shm, simNowNs);
        bundleSupervisorIngress(g_mech_shm, simNowNs);
        stepSafetyInterlocks(g_mech_shm, simNowNs);
        axisSupervisorEgress(g_mech_shm, simNowNs);
        bundleSupervisorEgress(g_mech_shm, simNowNs);
        stepSimBackplaneEgress(g_mech_shm, simNowNs);
    }

    static void writeSlotFloat28(MechShmLayout* shm, string fqTag, double val, ulong tsNs, ubyte qual = GVL_QUALITY_GOOD) {
        int s = mech_gvl_find_slot(fqTag.toStringz());
        assertSelfTest(s >= 0, "Suite 28: missing SHM slot " ~ fqTag);
        auto slot = &shm.globals[s];
        shmBeginSlotWrite(slot);
        slot.num_val    = val;
        slot.int_val    = cast(long)val;
        slot.updated_ns = tsNs;
        slot.quality    = qual;
        shmEndSlotWrite(slot);
    }

    static void writeSlotBool28(MechShmLayout* shm, string fqTag, bool val, ulong tsNs, ubyte qual = GVL_QUALITY_GOOD) {
        int s = mech_gvl_find_slot(fqTag.toStringz());
        assertSelfTest(s >= 0, "Suite 28: missing SHM slot " ~ fqTag);
        auto slot = &shm.globals[s];
        shmBeginSlotWrite(slot);
        slot.num_val    = val ? 1.0 : 0.0;
        slot.int_val    = val ? 1 : 0;
        slot.str_val[0] = val ? 't' : 'f';
        slot.str_val[1] = 0;
        slot.updated_ns = tsNs;
        slot.quality    = qual;
        shmEndSlotWrite(slot);
    }

    // Seed safety guard DI for sub-suite 28b
    registerOrUpdateGlobal("GuardOpen", "bool", "false", 0, "Machine Guard Interlock DI", "00:00:00", "false", 0, false, true, "DI", "read_write");
    registerOrUpdateGlobal("MachineCycleReady", "bool", "false", 0, "SDK Bundle Ready Flag", "00:00:00", "false", 0, false, true, "GENERAL", "read_write");

    // Deploy all 4 canonical cross-bus Equipment Bundles via Patchbay atomic deploy!
    string deployJson = `{
      "sheets": ["Main Sheet", "Power & Thermal"],
      "axes": [
        {
          "name": "HYDRAM",
          "enabled_cfg": 1,
          "drive_mode": "VALVE_2COIL",
          "motion_axis_idx": -1,
          "units": "in",
          "pulses_per_unit": 1000.0,
          "soft_min": 0.0,
          "soft_max": 36.0,
          "default_vel": 10.0,
          "max_vel": 20.0,
          "default_accel": 40.0,
          "max_accel": 80.0,
          "default_decel": 40.0,
          "max_decel": 80.0,
          "pos_feedback_tag": "CAN0.LINEAR_SCALE",
          "pos_feedback_scale": 0.001,
          "pos_feedback_offset": 0.0,
          "extend_out_tag": "P1AM.S2_DO1",
          "retract_out_tag": "P1AM.S2_DO2",
          "fast_out_tag": "P1AM.S2_DO3",
          "in_pos_band": 0.015,
          "approach_window": 0.250,
          "stall_timeout_ms": 500
        }
      ],
      "equipment_bundles": [
        {
          "bundle_name": "Clamp",
          "bundle_kind": "CYLINDER",
          "sub_mode": "SINGLE_SOLENOID",
          "sheet_name": "Main Sheet",
          "canvas_x": 640,
          "canvas_y": 160,
          "enabled": 1,
          "pins": {
            "extend_do":     {"tag": "P1AM.CYL_EXT_DO", "invert": false},
            "extended_di":   {"tag": "P1AM.CYL_EXT_DI", "invert": false},
            "retracted_di":  {"tag": "P1AM.CYL_RET_DI", "invert": false},
            "permissive_di": {"tag": "P1AM.AIR_OK_DI",  "invert": false}
          },
          "params": {
            "stroke_timeout_ms": 400,
            "confirm_dwell_ms": 200,
            "safe_state": "RETRACT",
            "sim_stroke_ms": 250
          }
        },
        {
          "bundle_name": "MainPack",
          "bundle_kind": "PRIMEMOVER",
          "sub_mode": "IC_ENGINE",
          "sheet_name": "Power & Thermal",
          "canvas_x": 640,
          "canvas_y": 128,
          "enabled": 1,
          "pins": {
            "run_do":        {"tag": "P1AM.IGX_RUN_DO",   "invert": false},
            "crank_do":      {"tag": "P1AM.IGX_CRANK_DO", "invert": false},
            "rpm_cmd_out":   {"tag": "CAN0.IGX_RPM_CMD",  "invert": false},
            "rpm_actual_in": {"tag": "CAN0.IGX_RPM_ACT",  "invert": false},
            "oil_ok_di":     {"tag": "P1AM.IGX_OIL_OK",   "invert": false},
            "temp_in":       {"tag": "CAN0.IGX_TEMP",     "invert": false}
          },
          "params": {
            "pre_start_ms": 300,
            "crank_disengage_rpm": 650.0,
            "max_crank_ms": 4000,
            "idle_rpm": 1400.0,
            "min_rpm": 1400.0,
            "max_rpm": 3600.0,
            "warmup_ms": 200,
            "oil_grace_ms": 600,
            "max_temp": 125.0,
            "rpm_band_tol": 75.0,
            "slew_rpm_per_sec": 4000.0
          }
        },
        {
          "bundle_name": "Zone1",
          "bundle_kind": "LOOP",
          "sub_mode": "SSR_PWM_DO",
          "sheet_name": "Power & Thermal",
          "canvas_x": 640,
          "canvas_y": 384,
          "enabled": 1,
          "pins": {
            "pv_in":      {"tag": "MINI.ZONE1_TC",  "invert": false},
            "ssr_out_do": {"tag": "MINI.ZONE1_SSR", "invert": false}
          },
          "params": {
            "sample_ms": 20,
            "pwm_period_ms": 200,
            "band_tol": 2.0,
            "sensor_min_fault": -40.0,
            "sensor_max_fault": 500.0,
            "high_limit_trip": 300.0,
            "default_setpoint": 95.0,
            "default_kp": 8.0,
            "default_ki": 2.5,
            "default_kd": 0.0
          }
        }
      ]
    }`;

    auto depResp = callApi28("POST", "/api/patchbay/deploy", deployJson);
    assertSelfTest(depResp.status == 200,
        format("Suite 28: Patchbay deploy failed (%d): %s", depResp.status, cast(string)depResp.bodyBytes));
    auto pbSt = parseJSON(cast(string)(callApi28("GET", "/api/patchbay/state").bodyBytes));
    assertSelfTest(pbSt["ok"].boolean &&
                   pbSt["axes"].array.length == 1 &&
                   pbSt["equipment_bundles"].array.length == 3 &&
                   pbSt["wires"].array.length >= 14,
        "Suite 28: Patchbay state missing deployed valve axis, equipment_bundles, or cross-bus wires");

    // ------------------------------------------------------------------------
    // 28a: VALVE_2COIL + Linear Encoder Cross-Bus Hydraulic Axis Supervision
    // ------------------------------------------------------------------------
    {
        writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 0.0, simNowNs);
        writeSlotBool28 (g_mech_shm, "P1AM.AIR_OK_DI",    true,  simNowNs);
        writeSlotBool28 (g_mech_shm, "P1AM.CYL_RET_DI",   true,  simNowNs);
        writeSlotBool28 (g_mech_shm, "P1AM.CYL_EXT_DI",   false, simNowNs);
        writeSlotFloat28(g_mech_shm, "MINI.ZONE1_TC",     22.0,  simNowNs);

        mech_gvl_set_bool("AXIS.HYDRAM.Enable", 0);
        stepSpineScan28();

        mech_gvl_set_int  ("AXIS.HYDRAM.Mode",       1);
        mech_gvl_set_float("AXIS.HYDRAM.ProfileVel", 10.0);
        mech_gvl_set_float("AXIS.HYDRAM.TargetPos",  14.250);
        mech_gvl_set_bool ("AXIS.HYDRAM.Enable",     1);
        stepSpineScan28();

        assertSelfTest(mech_gvl_get_bool("AXIS.HYDRAM.IsEnabled") == 1 &&
                       mech_gvl_get_bool("P1AM.S2_DO1") == 1 &&
                       mech_gvl_get_bool("P1AM.S2_DO2") == 0 &&
                       mech_gvl_get_bool("P1AM.S2_DO3") == 1,
            "Suite 28a: expected Extend=1, Retract=0, Fast=1 outside approach_window");

        // Advance linear encoder inside approach_window (14.100" -> |err| = 0.150 <= 0.250)
        writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 14100.0, simNowNs);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("P1AM.S2_DO1") == 1 &&
                       mech_gvl_get_bool("P1AM.S2_DO2") == 0 &&
                       mech_gvl_get_bool("P1AM.S2_DO3") == 0 &&
                       mech_gvl_get_bool("AXIS.HYDRAM.InPos") == 0,
            "Suite 28a: Fast coil failed to feather OFF inside approach_window!");

        // Settle inside in_pos_band (14.242" -> |err| = 0.008 <= 0.015)
        writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 14242.0, simNowNs);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("P1AM.S2_DO1") == 0 &&
                       mech_gvl_get_bool("P1AM.S2_DO2") == 0 &&
                       mech_gvl_get_bool("P1AM.S2_DO3") == 0 &&
                       mech_gvl_get_bool("AXIS.HYDRAM.InPos") == 1 &&
                       mech_gvl_get_bool("AXIS.HYDRAM.AtTarget") == 1,
            "Suite 28a: Valve coils failed anti-chatter shutoff or InPos=1 inside in_pos_band!");

        // Stall Watchdog (0xFF30): command 20.000" while encoder stays frozen at 14.242" for > 500 ms
        mech_gvl_set_float("AXIS.HYDRAM.TargetPos", 20.000);
        for (int k = 0; k < 540; ++k) {
            writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 14242.0, simNowNs);
            stepSpineScan28();
        }
        assertSelfTest(mech_gvl_get_bool("AXIS.HYDRAM.IsFaulted") == 1 &&
                       (mech_gvl_get_int("AXIS.HYDRAM.FaultCode") & 0xFFFF) == 0xFF30 &&
                       mech_gvl_get_bool("P1AM.S2_DO1") == 0 &&
                       mech_gvl_get_bool("P1AM.S2_DO3") == 0,
            format("Suite 28a: expected 0xFF30 valve stall fault, got 0x%04X",
                cast(uint)(mech_gvl_get_int("AXIS.HYDRAM.FaultCode") & 0xFFFF)));

        // Reset fault, re-arm, then inject GVL_QUALITY_STALE on linear scale -> 0xFF31!
        mech_gvl_set_bool("AXIS.HYDRAM.Enable", 0);
        mech_gvl_set_bool("AXIS.HYDRAM.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("AXIS.HYDRAM.IsFaulted") == 0, "Suite 28a: FaultReset did not clear 0xFF30");

        mech_gvl_set_bool("AXIS.HYDRAM.Enable", 1);
        stepSpineScan28();
        writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 14242.0, simNowNs, GVL_QUALITY_STALE);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("AXIS.HYDRAM.IsFaulted") == 1 &&
                       (mech_gvl_get_int("AXIS.HYDRAM.FaultCode") & 0xFFFF) == 0xFF31 &&
                       mech_gvl_get_bool("P1AM.S2_DO1") == 0,
            "Suite 28a: Stale encoder feedback failed to latch 0xFF31 and drop coils!");

        // Restore healthy feedback & clear fault
        writeSlotFloat28(g_mech_shm, "CAN0.LINEAR_SCALE", 0.0, simNowNs, GVL_QUALITY_GOOD);
        mech_gvl_set_bool("AXIS.HYDRAM.Enable", 0);
        mech_gvl_set_bool("AXIS.HYDRAM.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("AXIS.HYDRAM.IsFaulted") == 0, "Suite 28a: FaultReset did not clear 0xFF31");
    }

    // ------------------------------------------------------------------------
    // 28b: CYLINDER Bundle (SIM Stroke, Stroke Timeout, Dual-Sensor, Interlock)
    // ------------------------------------------------------------------------
    {
        string simErr;
        int simCode = 200;
        assertSelfTest(setSimModeChecked(true, true, simErr, simCode), "Suite 28b: enter SIM_MODE failed: " ~ simErr);
        stepSpineScan28();

        mech_gvl_set_bool("CYL.Clamp.CmdRetract", 0);
        mech_gvl_set_bool("CYL.Clamp.CmdExtend",  1);
        for (int k = 0; k < 300; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("CYL.Clamp.IsExtended") == 1 &&
                       mech_gvl_get_bool("CYL.Clamp.IsRetracted") == 0 &&
                       mech_gvl_get_bool("CYL.Clamp.Fault") == 0 &&
                       mech_gvl_get_int("CYL.Clamp.StrokeMs") >= 245,
            "Suite 28b: Cylinder SIM extend did not reach IsExtended=1 after sim_stroke_ms");

        mech_gvl_set_bool("CYL.Clamp.CmdExtend",  0);
        mech_gvl_set_bool("CYL.Clamp.CmdRetract", 1);
        for (int k = 0; k < 300; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("CYL.Clamp.IsRetracted") == 1,
            "Suite 28b: Cylinder SIM retract did not reach IsRetracted=1");

        // Exit SIM -> LIVE_HW to test physical reed timeout (FaultCode == 2) & dual-sensor conflict (FaultCode == 1)
        assertSelfTest(setSimModeChecked(false, true, simErr, simCode), "Suite 28b: exit SIM_MODE failed");
        assertSelfTest(mech_gvl_get_bool("CYL.Clamp.CmdExtend") == 0 && mech_gvl_get_bool("CYL.Clamp.CmdRetract") == 0,
            "Suite 28b: SIM -> LIVE_HW failed to zero CYL.Clamp commands");

        writeSlotBool28(g_mech_shm, "P1AM.AIR_OK_DI",  true,  simNowNs);
        writeSlotBool28(g_mech_shm, "P1AM.CYL_RET_DI", true,  simNowNs);
        writeSlotBool28(g_mech_shm, "P1AM.CYL_EXT_DI", false, simNowNs);
        stepSpineScan28();

        mech_gvl_set_bool("CYL.Clamp.CmdExtend", 1);
        // Cylinder leaves retracted reed, but extended reed never arrives within 400 ms -> FaultCode == 2!
        writeSlotBool28(g_mech_shm, "P1AM.CYL_RET_DI", false, simNowNs);
        for (int k = 0; k < 430; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("CYL.Clamp.Fault") == 1 &&
                       mech_gvl_get_int("CYL.Clamp.FaultCode") == 2 &&
                       mech_gvl_get_bool("P1AM.CYL_EXT_DO") == 0,
            format("Suite 28b: expected FaultCode=2 extend stroke timeout & safe retract, got %d",
                mech_gvl_get_int("CYL.Clamp.FaultCode")));

        // Reset fault, then assert BOTH end sensors -> FaultCode == 1 (DUAL END-SENSOR CONFLICT)
        mech_gvl_set_bool("CYL.Clamp.CmdExtend", 0);
        writeSlotBool28(g_mech_shm, "P1AM.CYL_RET_DI", true, simNowNs);
        mech_gvl_set_bool("CYL.Clamp.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("CYL.Clamp.FaultCode") == 0, "Suite 28b: FaultReset failed clearing FaultCode=2");

        writeSlotBool28(g_mech_shm, "P1AM.CYL_EXT_DI", true, simNowNs);
        writeSlotBool28(g_mech_shm, "P1AM.CYL_RET_DI", true, simNowNs);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("CYL.Clamp.Fault") == 1 &&
                       mech_gvl_get_int("CYL.Clamp.FaultCode") == 1,
            "Suite 28b: simultaneous extended+retracted DI failed to trip FaultCode=1!");

        writeSlotBool28(g_mech_shm, "P1AM.CYL_EXT_DI", false, simNowNs);
        mech_gvl_set_bool("CYL.Clamp.FaultReset", 1);
        stepSpineScan28();

        // Safety Interlock targeting CYL.Clamp MUST clamp extend coil safe-off even when CmdExtend=1!
        auto ilResp = callApi28("POST", "/api/control-plane/deploy", `{
          "safety_interlocks": [
            {"name":"IL_CLAMP_GUARD","enabled":true,"cause_tag":"DI.GuardOpen","cause_op":"==","cause_val":1,"effect_target":"CYL.Clamp","safe_val":0,"latch_on_trip":true}
          ]
        }`);
        assertSelfTest(ilResp.status == 200, "Suite 28b: deploy CYL.Clamp safety interlock failed");
        writeSlotBool28(g_mech_shm, "DI.GuardOpen", true, simNowNs);
        mech_gvl_set_bool("CYL.Clamp.CmdExtend", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("P1AM.CYL_EXT_DO") == 0 &&
                       mech_gvl_get_bool("CYL.Clamp.CmdExtend") == 0,
            "Suite 28b: Safety Interlock failed to force CYL.Clamp safe-off!");

        writeSlotBool28(g_mech_shm, "DI.GuardOpen", false, simNowNs);
        assertSelfTest(callApi28("POST", "/api/control-plane/interlock/reset", "{}").status == 200, "Suite 28b: interlock reset failed");
        stepSpineScan28();
    }

    // ------------------------------------------------------------------------
    // 28c: PRIMEMOVER IC_ENGINE (Honda iGX800) <1 ms Starter Cutout & Oil Kill
    // ------------------------------------------------------------------------
    {
        string simErr;
        int simCode = 200;
        assertSelfTest(setSimModeChecked(true, true, simErr, simCode), "Suite 28c: enter SIM_MODE failed");
        stepSpineScan28();

        mech_gvl_set_float("MOVER.MainPack.TargetRpm", 3400.0);
        mech_gvl_set_bool ("MOVER.MainPack.CmdRun",    1);

        // 200 ms into PRE_START (pre_start_ms = 300): run_do = 1, crank_do = 0
        for (int k = 0; k < 200; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("MOVER.MainPack.State") == 1 &&
                       mech_gvl_get_bool("P1AM.IGX_RUN_DO") == 1 &&
                       mech_gvl_get_bool("P1AM.IGX_CRANK_DO") == 0,
            "Suite 28c: iGX800 PRE_START prime state or outputs incorrect");

        // Cross 300 ms -> CRANKING (State == 2, crank_do == 1)
        for (int k = 0; k < 120; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("MOVER.MainPack.State") == 2 &&
                       mech_gvl_get_bool("P1AM.IGX_CRANK_DO") == 1,
            "Suite 28c: iGX800 did not assert crank_do during CRANKING");

        // Step 1 ms at a time and verify crank_do drops to 0 on the EXACT scan ActualRpm >= 650.0!
        bool sawExactCutout = false;
        for (int k = 0; k < 500; ++k) {
            stepSpineScan28();
            double rpm = mech_gvl_get_float("MOVER.MainPack.ActualRpm");
            if (rpm >= 650.0) {
                assertSelfTest(mech_gvl_get_bool("P1AM.IGX_CRANK_DO") == 0 &&
                               mech_gvl_get_int("MOVER.MainPack.State") >= 3,
                    format("Suite 28c: STARTER OVERRUN! ActualRpm=%.1f >= 650 but P1AM.IGX_CRANK_DO remained 1!", rpm));
                sawExactCutout = true;
                break;
            }
        }
        assertSelfTest(sawExactCutout, "Suite 28c: iGX800 SIM crank never crossed 650 RPM");

        // Step through warmup (200 ms) + RPM slew to 3400 RPM (AtSpeed == 1) and past oil_grace_ms (600 ms)
        for (int k = 0; k < 1200; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("MOVER.MainPack.State") == 4 &&
                       mech_gvl_get_bool("MOVER.MainPack.AtSpeed") == 1 &&
                       fabs(mech_gvl_get_float("MOVER.MainPack.ActualRpm") - 3400.0) <= 75.0,
            format("Suite 28c: iGX800 failed to reach AtSpeed at 3400 RPM (State=%d RPM=%.1f)",
                mech_gvl_get_int("MOVER.MainPack.State"), mech_gvl_get_float("MOVER.MainPack.ActualRpm")));

        // Inject low oil pressure (oil_ok_di = 0) -> single scan instant ignition kill (FaultCode == 10)!
        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"tag":"P1AM.IGX_OIL_OK","value":0}`).status == 200,
            "Suite 28c: /api/sim/inject oil drop failed");
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("P1AM.IGX_RUN_DO") == 0 &&
                       mech_gvl_get_bool("P1AM.IGX_CRANK_DO") == 0 &&
                       mech_gvl_get_int("MOVER.MainPack.State") == 6 &&
                       mech_gvl_get_int("MOVER.MainPack.FaultCode") == 10,
            "Suite 28c: low oil pressure failed instant ignition kill (FaultCode=10)!");

        // Clear fault injection, reset fault, re-command CmdRun=1, then exit SIM -> LIVE_HW bumpless reset!
        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"clear_all":true}`).status == 200, "Suite 28c: clear inject failed");
        mech_gvl_set_bool("MOVER.MainPack.CmdRun", 0);
        stepSpineScan28();
        mech_gvl_set_bool("MOVER.MainPack.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("MOVER.MainPack.FaultCode") == 0, "Suite 28c: FaultReset failed clearing oil fault");

        mech_gvl_set_bool("MOVER.MainPack.CmdRun", 1);
        stepSpineScan28();
        assertSelfTest(setSimModeChecked(false, true, simErr, simCode), "Suite 28c: exit SIM_MODE failed");
        assertSelfTest(mech_gvl_get_bool("MOVER.MainPack.CmdRun") == 0 &&
                       mech_gvl_get_bool("P1AM.IGX_RUN_DO") == 0 &&
                       mech_gvl_get_bool("P1AM.IGX_CRANK_DO") == 0,
            "Suite 28c: SIM -> LIVE_HW failed bumpless MOVER.MainPack.CmdRun=0 reset!");
    }

    // ------------------------------------------------------------------------
    // 28d: LOOP SSR_PWM_DO PID Tracking + Broken-Wire STALE (20) & High-Limit (21)
    // ------------------------------------------------------------------------
    {
        string simErr;
        int simCode = 200;
        assertSelfTest(setSimModeChecked(true, true, simErr, simCode), "Suite 28d: enter SIM_MODE failed");
        mech_gvl_set_float("LOOP.Zone1.Setpoint", 120.0);
        mech_gvl_set_bool ("LOOP.Zone1.Enable",   1);
        for (int k = 0; k < 4500; ++k) stepSpineScan28();
        assertSelfTest(mech_gvl_get_bool("LOOP.Zone1.InBand") == 1 &&
                       mech_gvl_get_bool("LOOP.Zone1.Fault") == 0 &&
                       fabs(mech_gvl_get_float("LOOP.Zone1.ActualPv") - 120.0) <= 2.0,
            format("Suite 28d: PID loop failed to converge InBand around 120.0 (ActualPv=%.2f)",
                mech_gvl_get_float("LOOP.Zone1.ActualPv")));

        // Inject broken thermocouple wire (GVL_QUALITY_STALE) -> immediate 0% / SSR=0 & FaultCode == 20!
        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"tag":"MINI.ZONE1_TC","quality":"STALE"}`).status == 200,
            "Suite 28d: /api/sim/inject STALE failed");
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_float("LOOP.Zone1.OutputPct") == 0.0 &&
                       mech_gvl_get_bool("MINI.ZONE1_SSR") == 0 &&
                       mech_gvl_get_bool("LOOP.Zone1.Enable") == 0 &&
                       mech_gvl_get_bool("LOOP.Zone1.Fault") == 1 &&
                       mech_gvl_get_int("LOOP.Zone1.FaultCode") == 20,
            "Suite 28d: broken-wire STALE sensor failed immediate 0% SSR cutoff (FaultCode=20)!");

        // Clear STALE, reset fault, re-enable, then inject High-Limit Trip (>= 300.0) -> FaultCode == 21!
        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"clear_all":true}`).status == 200, "Suite 28d: clear inject failed");
        stepSpineScan28();
        mech_gvl_set_bool("LOOP.Zone1.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("LOOP.Zone1.FaultCode") == 0, "Suite 28d: FaultReset failed clearing FaultCode=20");

        mech_gvl_set_bool("LOOP.Zone1.Enable", 1);
        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"tag":"MINI.ZONE1_TC","value":312.5}`).status == 200,
            "Suite 28d: /api/sim/inject high temp failed");
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_float("LOOP.Zone1.OutputPct") == 0.0 &&
                       mech_gvl_get_bool("MINI.ZONE1_SSR") == 0 &&
                       mech_gvl_get_int("LOOP.Zone1.FaultCode") == 21,
            "Suite 28d: over-temperature failed immediate 0% SSR cutoff (FaultCode=21)!");

        assertSelfTest(callApi28("POST", "/api/sim/inject", `{"clear_all":true}`).status == 200, "Suite 28d: clear inject 2 failed");
        writeSlotFloat28(g_mech_shm, "MINI.ZONE1_TC", 25.0, simNowNs, GVL_QUALITY_GOOD);
        stepSpineScan28();
        mech_gvl_set_bool("LOOP.Zone1.FaultReset", 1);
        stepSpineScan28();
        assertSelfTest(mech_gvl_get_int("LOOP.Zone1.FaultCode") == 0, "Suite 28d: FaultReset failed clearing FaultCode=21");
    }

    // ------------------------------------------------------------------------
    // 28e: Native Dlang `g.bundles.*` .so Compilation + Cartridge SHA-256 Parity
    // ------------------------------------------------------------------------
    {
        generateMechSdkFiles(true);
        string dSdk   = readText(buildPath(g_mech_build_dir, "mech_sdk.d"));
        string cppSdk = readText(buildPath(g_mech_build_dir, "mech_sdk.hpp"));
        assertSelfTest(dSdk.indexOf("struct MechBundlesAccessor") >= 0 &&
                       dSdk.indexOf("FB_BundleAxis") >= 0 &&
                       dSdk.indexOf("FB_Cylinder") >= 0 &&
                       dSdk.indexOf("FB_PrimeMover") >= 0 &&
                       dSdk.indexOf("FB_Loop") >= 0 &&
                       cppSdk.indexOf("struct _MechCppBundlesAccessor") >= 0,
            "Suite 28e: mech_sdk.d / mech_sdk.hpp missing strongly typed g.bundles.* wrappers!");

        string dCode = `
            g.bundles.MainPack.start();
            g.bundles.MainPack.setRpm(3200.0);
            g.bundles.Clamp.extend();
            g.bundles.HYDRAM.enable();
            g.bundles.HYDRAM.moveTo(8.500, 12.0);
            g.bundles.Zone1.enable(95.0);
            if (g.bundles.MainPack.atSpeed() &&
                g.bundles.Clamp.isExtended() &&
                g.bundles.HYDRAM.inPos() &&
                g.bundles.Zone1.inBand()) {
                g.GENERAL.MachineCycleReady = true;
            }
        `;
        JSONValue blkPayload = parseJSON("{}");
        blkPayload["name"]       = JSONValue("s28_bundle_machine_intent");
        blkPayload["block_type"] = JSONValue("DLANG");
        blkPayload["enabled"]    = JSONValue(false);
        blkPayload["code"]       = JSONValue(dCode);

        auto saveBlkResp = callApi28("POST", "/api/blocks/save", blkPayload.toString());
        assertSelfTest(saveBlkResp.status == 200,
            format("Suite 28e: native Dlang g.bundles.* Function Block failed to compile (%d): %s",
                saveBlkResp.status, cast(string)saveBlkResp.bodyBytes));

        // Run closed-loop SIM_DRY_RUN scans invoking the compiled native .so Function Block!
        mech_gvl_set_bool("GENERAL.MachineCycleReady", 0);
        mech_gvl_set_bool("MOVER.MainPack.CmdRun",     0);
        mech_gvl_set_bool("CYL.Clamp.CmdExtend",       0);
        mech_gvl_set_bool("AXIS.HYDRAM.Enable",        0);
        mech_gvl_set_bool("LOOP.Zone1.Enable",         0);
        stepSpineScan28();

        for (int cycle = 0; cycle < 4500; ++cycle) {
            if (cycle % 25 == 0) {
                auto runResp = callApi28("POST", "/api/block/run", `{"name":"s28_bundle_machine_intent"}`);
                assertSelfTest(runResp.status == 200, "Suite 28e: /api/block/run failed");
            }
            stepSpineScan28();
            if (mech_gvl_get_bool("GENERAL.MachineCycleReady") == 1) break;
        }
        assertSelfTest(mech_gvl_get_bool("GENERAL.MachineCycleReady") == 1,
            format("Suite 28e: compiled g.bundles.* block did not converge all 4 bundles in SIM_MODE " ~
                "(atSpeed=%d isExt=%d inPos=%d inBand=%d hydPos=%.3f pv=%.1f)",
                mech_gvl_get_bool("MOVER.MainPack.AtSpeed"),
                mech_gvl_get_bool("CYL.Clamp.IsExtended"),
                mech_gvl_get_bool("AXIS.HYDRAM.InPos"),
                mech_gvl_get_bool("LOOP.Zone1.InBand"),
                mech_gvl_get_float("AXIS.HYDRAM.ActualPos"),
                mech_gvl_get_float("LOOP.Zone1.ActualPv")));

        // Export .mech_cartridge.json -> Import into brand-new SQLite DB -> Verify identical SHA-256!
        string sum1 = buildCartridgeCanonicalSummary();
        string sha1 = computeCartridgeSha256();
        auto expResp = callApi28("GET", "/api/cartridge/export_json");
        assertSelfTest(expResp.status == 200,
            format("Suite 28e: /api/cartridge/export_json failed (%d): %s", expResp.status, cast(string)expResp.bodyBytes));
        string exportedJson = cast(string)expResp.bodyBytes;
        auto parsedCart = parseJSON(exportedJson);
        assertSelfTest(("equipment_bundles" in parsedCart) !is null &&
                       parsedCart["equipment_bundles"].array.length == 3 &&
                       parsedCart["axis_config"].array.length == 1 &&
                       parsedCart["axis_config"][0]["drive_mode"].str == "VALVE_2COIL",
            "Suite 28e: exported .mech_cartridge.json missing equipment_bundles or VALVE_2COIL axis_config");

        string freshDbPath = buildPath(workDir, "s28_fresh_cartridge_import.sqlite");
        sqlite3* freshDb = null;
        assertSelfTest(sqlite3_open(freshDbPath.toStringz(), &freshDb) == SQLITE_OK && freshDb !is null,
            "Suite 28e: freshDb open failed");
        scope(exit) {
            if (freshDb !is null) sqlite3_close(freshDb);
        }
        initSchemaOnDb(freshDb);
        execSql(freshDb, "DELETE FROM axis_config;");
        execSql(freshDb, "DELETE FROM equipment_bundles;");

        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        g_db = freshDb;
        resetShmGlobals();

        auto impResp = callApi28("POST", "/api/cartridge/import_json", exportedJson);
        assertSelfTest(impResp.status == 200,
            format("Suite 28e: /api/cartridge/import_json failed (%d): %s", impResp.status, cast(string)impResp.bodyBytes));
        string sum2 = buildCartridgeCanonicalSummary();
        string sha2 = computeCartridgeSha256();
        assertSelfTest(sha1 == sha2,
            format("Suite 28e: Cartridge SHA-256 mismatch across export/import round-trip (%s != %s)\nsum1=%s\nsum2=%s", sha1, sha2, sum1, sum2));
        assertSelfTest(loadEquipmentBundlesFromDb(freshDb).length == 3 &&
                       loadAxisConfigsFromDb(freshDb).length == 1 &&
                       loadAxisConfigsFromDb(freshDb)[0].drive_mode == "VALVE_2COIL",
            "Suite 28e: imported freshDb missing hydrated equipment_bundles or VALVE_2COIL axis_config");

        g_db = db;
    }
}

private void testWave24SingleWriterPwmLinearParportComediAndEgwNet(string workDir, string repoRootCwd) {
    import std.file : readText;
    import std.string : indexOf, split;
    import shm_layout;
    import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;
    import runtime.so_compiler : g_blocks, g_block_mutex, unloadAllBlockSos, g_mech_build_dir;
    import runtime.axis_supervisor : axisSupervisorIngress, axisSupervisorEgress, loadAxisConfigsFromDb;
    import runtime.equipment_bundles : bundleSupervisorIngress, bundleSupervisorEgress, loadEquipmentBundlesFromDb;
    import runtime.control_plane : stepSafetyInterlocks;
    import runtime.sim_backplane : stepSimBackplaneIngress, stepSimBackplaneEgress, setSimModeChecked, isSimModeActive;
    import net.http_core : handleMainRequest, g_http_state_initialized, resetHttpRateLimiterForTest;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex;
    import hal.hal_parport : configureMockParport, setMockParportInputs, getMockParportState,
        resetMockParportCounters, halParportFastIngressNogc, halParportFastEgressNogc,
        clearAllParportCards, scanParportDevicesJson;
    import hal.hal_comedi : configureMockComediPci1752, setMockComediInputs, getMockComediState,
        resetMockComediCounters, halComediFastIngressNogc, halComediFastEgressNogc,
        clearAllComediCards, scanComediDevicesJson;
    import hal.hal_mech_driver_net : MdnHeader, MdnDiscoverResp, MdnCycleCmd, MdnCycleTelem,
        MdnReflexPayload, MdnSetReflexesAck, EdgeReflexRuleWire, MDN_MAX_PACKET_BYTES,
        MDN_OP_DISCOVER_REQ, MDN_OP_DISCOVER_RESP, MDN_OP_CYCLE_CMD, MDN_OP_CYCLE_TELEM,
        MDN_OP_SET_REFLEXES, MDN_OP_SET_REFLEXES_ACK, REFLEX_COND_HIGH, REFLEX_OP_SET_LOW,
        MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_OUT, mdnBuildPacket, mdnValidatePacket,
        g_mdn_discovery_extra_targets, discoverMechDriverNetNodesJson,
        halMechDriverNetFastIngressNogc, halMechDriverNetFastEgressNogc, clearAllMechDriverNetNodes;

    // Mech-ABI v3 guardrail: 100% frozen
    static assert(SHM_GVL_VERSION == 3);
    static assert(MECH_MAX_GLOBALS == 4096);
    static assert(MECH_SHM_TOTAL_BYTES == 1_637_632);

    string shmPath = buildPath(workDir, "s29_wave24_shm.bin");
    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 29: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 29: mmap failed");

    string dbPath = buildPath(workDir, "s29_wave24.sqlite");
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 29: sqlite open failed");

    ensureWebappMutex();
    auto   prevShm      = g_mech_shm;
    auto   prevDb       = g_db;
    string prevTok      = g_local_api_token;
    bool   prevHttpIn   = g_http_state_initialized;
    string prevExecOvr  = g_exec_root_override;
    string prevWsCached = g_workspace_root_cached;
    bool   prevCyclic   = g_cyclic_enabled;
    bool   prevSafeMode = g_safe_mode;
    auto   prevDevices  = g_devices.dup;
    auto   prevFamilies = g_families.dup;
    auto   prevWatchers = g_watchers.dup;
    auto   prevExtraMdn = g_mdn_discovery_extra_targets.dup;

    quiesceAllTaskThreads();
    memset(shmMapped, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    resetShmGlobals();
    g_db                     = db;
    g_http_state_initialized = true;
    g_local_api_token        = "s29_admin_tok_0123456789abcdef";
    g_exec_root_override     = repoRootCwd;
    g_workspace_root_cached  = "";
    g_cyclic_enabled         = false;
    g_safe_mode              = false;
    atomicStore(g_sdk_override_scan_ns, 0UL);
    resetHttpRateLimiterForTest();

    scope(exit) {
        string dummyErr;
        int dummyCode = 200;
        setSimModeChecked(false, true, dummyErr, dummyCode);
        atomicStore(g_sdk_override_scan_ns, 0UL);
        clearAllParportCards();
        clearAllComediCards();
        clearAllMechDriverNetNodes();
        configureMockParport(0, false);
        configureMockComediPci1752(0, false);
        g_mdn_discovery_extra_targets = prevExtraMdn;
        quiesceAllTaskThreads();
        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        synchronized (g_task_mutex)  { g_tasks = []; }
        bumpScheduleGen();
        resetHttpRateLimiterForTest();
        resetShmGlobals();
        g_devices                = prevDevices;
        g_families               = prevFamilies;
        g_watchers               = prevWatchers;
        g_exec_root_override     = prevExecOvr;
        g_workspace_root_cached  = prevWsCached;
        g_local_api_token        = prevTok;
        g_http_state_initialized = prevHttpIn;
        g_cyclic_enabled         = prevCyclic;
        g_safe_mode              = prevSafeMode;
        g_mech_shm               = prevShm;
        g_db                     = prevDb;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
    }

    initSchemaOnDb(db);
    execSql(db, "DELETE FROM axis_config;");
    execSql(db, "DELETE FROM equipment_bundles;");
    resetShmGlobals();
    hydrateFromActiveDb(true);

    HttpResponse callApi29(string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method = method;
        auto qIdx = path.indexOf("?");
        if (qIdx >= 0) {
            req.path = path[0 .. qIdx];
            string qs = path[qIdx + 1 .. $];
            foreach (pair; qs.split("&")) {
                if (pair.length == 0) continue;
                auto eqIdx = pair.indexOf("=");
                if (eqIdx >= 0) req.queryParams[pair[0 .. eqIdx]] = pair[eqIdx + 1 .. $];
                else req.queryParams[pair] = "";
            }
        } else {
            req.path = path;
        }
        req.clientIp                    = "127.0.0.1";
        req.headers["host"]             = "127.0.0.1:12000";
        req.headers["origin"]           = "http://127.0.0.1:12000";
        req.headers["x-requested-with"] = "XMLHttpRequest";
        req.headers["x-mech-token"]     = g_local_api_token;
        req.headers["content-type"]     = "application/json";
        if (bodyJson.length > 0) {
            req.bodyStr = bodyJson;
            req.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return handleMainRequest(req, false);
    }

    ulong simNowNs = 20_000_000_000UL;
    void stepSpineScan29(ulong dtNs = 1_000_000UL) {
        simNowNs += dtNs;
        bool simAct = isSimModeActive();
        if (!simAct) {
            halParportFastIngressNogc(g_mech_shm, simNowNs);
            halComediFastIngressNogc(g_mech_shm, simNowNs);
        }
        halMechDriverNetFastIngressNogc(g_mech_shm, simNowNs);
        stepSimBackplaneIngress(g_mech_shm, simNowNs);
        axisSupervisorIngress(g_mech_shm, simNowNs);
        bundleSupervisorIngress(g_mech_shm, simNowNs);
        stepSafetyInterlocks(g_mech_shm, simNowNs);
        axisSupervisorEgress(g_mech_shm, simNowNs);
        bundleSupervisorEgress(g_mech_shm, simNowNs);
        stepSimBackplaneEgress(g_mech_shm, simNowNs);
        halParportFastEgressNogc(g_mech_shm, simAct);
        halComediFastEgressNogc(g_mech_shm, simAct);
        halMechDriverNetFastEgressNogc(g_mech_shm, simAct, simNowNs);
    }

    // Enable Mock Parport 0 & Mock Comedi PCI-1752 0 before Patchbay deploy
    configureMockParport(0, true);
    configureMockComediPci1752(0, true);
    assertSelfTest(scanParportDevicesJson().array.length >= 1, "Suite 29: scanParportDevicesJson missed mock parport0");
    assertSelfTest(scanComediDevicesJson().array.length >= 1, "Suite 29: scanComediDevicesJson missed mock comedi0");

    // Seed Single-Writer Globals via /api/global/save
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"HMI","name":"CutTarget","var_type":"float","value_str":"18.53125","initial_value":"18.53125","writer_owner":"HMI"}`).status == 200,
        "Suite 29a: failed saving HMI.CutTarget");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"SEQ","name":"FeedReady","var_type":"bool","value_str":"false","initial_value":"false","writer_owner":"BLOCK:block_feeder"}`).status == 200,
        "Suite 29a: failed saving SEQ.FeedReady");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"SEQ","name":"SawDone","var_type":"bool","value_str":"false","initial_value":"false","writer_owner":"BLOCK:block_saw"}`).status == 200,
        "Suite 29a: failed saving SEQ.SawDone");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"GENERAL","name":"PartPresent","var_type":"bool","value_str":"false","initial_value":"false","writer_owner":"ANY"}`).status == 200,
        "Suite 29a: failed saving GENERAL.PartPresent");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"GENERAL","name":"TrigBtn","var_type":"bool","value_str":"false","initial_value":"false","writer_owner":"ANY"}`).status == 200,
        "Suite 29a: failed saving GENERAL.TrigBtn");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"GENERAL","name":"RiseCnt","var_type":"int","value_str":"0","initial_value":"0","writer_owner":"ANY"}`).status == 200,
        "Suite 29a: failed saving GENERAL.RiseCnt");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"GENERAL","name":"FallCnt","var_type":"int","value_str":"0","initial_value":"0","writer_owner":"ANY"}`).status == 200,
        "Suite 29a: failed saving GENERAL.FallCnt");
    assertSelfTest(callApi29("POST", "/api/global/save",
        `{"family":"GENERAL","name":"PulseOut","var_type":"bool","value_str":"false","initial_value":"false","writer_owner":"ANY"}`).status == 200,
        "Suite 29a: failed saving GENERAL.PulseOut");

    // Deploy MOTOR_PWM_DIR Axis `Backstop` (owned by `block_saw`), Cylinder `Gate` (`OPEN_CLOSE`, extend_is_primary=false, owned by `block_saw`),
    // plus `parport_lpt0` (`PS2_BYTE_IN` + MPG `enc0`) and `comedi_daq0` (64-DO PCI-1752)
    string baseDeployJson = `{
      "sheets": ["Main Sheet"],
      "axes": [
        {
          "name": "BACKSTOP",
          "enabled_cfg": 1,
          "drive_mode": "MOTOR_PWM_DIR",
          "owner_block": "block_saw",
          "motion_axis_idx": -1,
          "units": "in",
          "pulses_per_unit": 1000.0,
          "soft_min": 0.0,
          "soft_max": 48.0,
          "default_vel": 6.0,
          "max_vel": 12.0,
          "default_accel": 30.0,
          "max_accel": 60.0,
          "default_decel": 30.0,
          "max_decel": 60.0,
          "pos_feedback_tag": "LPT0.ENC0_POS",
          "pos_feedback_scale": 1.0,
          "pos_feedback_offset": 0.0,
          "pwm_out_tag": "MINI.PWM_0",
          "fwd_out_tag": "MINI.DO_0",
          "rev_out_tag": "MINI.DO_1",
          "brake_out_tag": "MINI.DO_2",
          "min_pwm_pct": 15.0,
          "max_pwm_pct": 100.0,
          "dir_deadtime_ms": 25,
          "in_pos_band": 0.03125,
          "approach_window": 1.5,
          "stall_timeout_ms": 200
        }
      ],
      "equipment_bundles": [
        {
          "bundle_name": "Gate",
          "bundle_kind": "CYLINDER",
          "sub_mode": "DOUBLE_SOLENOID",
          "owner_block": "block_saw",
          "sheet_name": "Main Sheet",
          "canvas_x": 640,
          "canvas_y": 240,
          "enabled": 1,
          "pins": {
            "extend_do":    {"tag": "DAQ0.DO_10", "invert": false},
            "retract_do":   {"tag": "DAQ0.DO_11", "invert": false},
            "extended_di":  {"tag": "LPT0.DI_8",  "invert": false},
            "retracted_di": {"tag": "LPT0.DI_9",  "invert": false}
          },
          "params": {
            "alias_pair": "OPEN_CLOSE",
            "extend_is_primary": false,
            "hold_coil": true,
            "stroke_timeout_ms": 500,
            "confirm_dwell_ms": 150,
            "safe_state": "RELEASE",
            "sim_stroke_ms": 120
          }
        }
      ],
      "nodes": [
        {
          "node_id": "parport_lpt0",
          "node_type": "parport_card",
          "sheet_name": "Main Sheet",
          "pos_x": 64,
          "pos_y": 96,
          "meta": {
            "port_index": 0,
            "tag_prefix": "LPT0",
            "port_mode": "PS2_BYTE_IN",
            "dev_path": "/dev/parport0",
            "enc0": {"enabled": true, "pin_a_di": 0, "pin_b_di": 1, "scale_per_count": 0.03125}
          }
        },
        {
          "node_id": "comedi_daq0",
          "node_type": "comedi_card",
          "sheet_name": "Main Sheet",
          "pos_x": 64,
          "pos_y": 360,
          "meta": {
            "minor_index": 0,
            "tag_prefix": "DAQ0",
            "board_name": "Advantech PCI-1752",
            "dev_path": "/dev/comedi0",
            "di_count": 0,
            "do_count": 64,
            "ai_count": 0,
            "ao_count": 0,
            "cnt_count": 2
          }
        }
      ]
    }`;

    auto depResp = callApi29("POST", "/api/patchbay/deploy", baseDeployJson);
    assertSelfTest(depResp.status == 200,
        format("Suite 29: Patchbay deploy failed (%d): %s", depResp.status, cast(string)depResp.bodyBytes));

    // ------------------------------------------------------------------------
    // 29a: Single-Writer Compile-Time Enforcement, Physical Alias & Scan Timers
    // ------------------------------------------------------------------------
    {
        generateMechSdkFiles(true);

        bool expectCompileViolation(string blkName, string badCode, string label) {
            JSONValue p = parseJSON("{}");
            p["name"]       = JSONValue(blkName);
            p["block_type"] = JSONValue("DLANG");
            p["enabled"]    = JSONValue(false);
            p["code"]       = JSONValue(badCode);
            auto r = callApi29("POST", "/api/blocks/save", p.toString());
            string bodyTxt = cast(string)r.bodyBytes;
            bool rejected = (r.status != 200);
            if (!rejected) {
                try {
                    auto j = parseJSON(bodyTxt);
                    if ("ok" in j && j["ok"].type == JSONType.false_) rejected = true;
                } catch (Exception) {}
            }
            assertSelfTest(rejected && bodyTxt.indexOf("Single-Writer Violation") >= 0,
                format("Suite 29a: %s MUST fail compilation with 'Single-Writer Violation', got (%d): %s",
                    label, r.status, bodyTxt));
            return true;
        }

        // 1. Writing HMI-owned Global from any block -> compile-time Single-Writer Violation!
        expectCompileViolation("block_feeder", `g.hmi.CutTarget = 24.0;`, "HMI global write");
        // 2. Non-owner block commanding Axis `BACKSTOP` (owned by `block_saw`) -> Single-Writer Violation!
        expectCompileViolation("block_feeder", `g.bundles.BACKSTOP.moveTo(10.0, 4.0);`, "Foreign Axis moveTo");
        // 3. Non-owner block commanding Cylinder `Gate` (owned by `block_saw`) -> Single-Writer Violation!
        expectCompileViolation("block_feeder", `g.bundles.Gate.close();`, "Foreign Cylinder close");
        // 4. Non-owner block writing `SEQ.SawDone` (owned by `block_saw`) -> Single-Writer Violation!
        expectCompileViolation("block_feeder", `g.seq.SawDone = true;`, "Foreign block global write");

        // 5. Valid `block_feeder`: reads foreign bundles + HMI setpoint, writes its OWN `SEQ.FeedReady` using `heldFor`!
        {
            JSONValue pf = parseJSON("{}");
            pf["name"]       = JSONValue("block_feeder");
            pf["block_type"] = JSONValue("DLANG");
            pf["enabled"]    = JSONValue(false);
            pf["code"]       = JSONValue(`
                bool okRead = (g.hmi.CutTarget > 0.0) && (!g.bundles.BACKSTOP.fault) && (!g.bundles.Gate.isOpen || g.bundles.Gate.isOpen);
                g.seq.FeedReady = okRead && heldFor(g.general.PartPresent, 50);
            `);
            auto rf = callApi29("POST", "/api/blocks/save", pf.toString());
            assertSelfTest(rf.status == 200 && parseJSON(cast(string)rf.bodyBytes)["ok"].boolean,
                "Suite 29a: valid block_feeder failed to compile: " ~ cast(string)rf.bodyBytes);
        }

        // 6. Valid `block_saw`: owns `BACKSTOP`, `Gate` (`OPEN_CLOSE`, extend_is_primary=false), and `SEQ.SawDone`,
        //    plus exercises `risingEdge`, `fallingEdge`, and `pulseFor`!
        {
            JSONValue ps = parseJSON("{}");
            ps["name"]       = JSONValue("block_saw");
            ps["block_type"] = JSONValue("DLANG");
            ps["enabled"]    = JSONValue(false);
            ps["code"]       = JSONValue(`
                if (g.seq.FeedReady) {
                    g.bundles.Gate.close();
                } else {
                    g.bundles.Gate.open();
                }
                if (risingEdge(g.general.TrigBtn)) {
                    g.general.RiseCnt = g.general.RiseCnt + 1;
                }
                if (fallingEdge(g.general.TrigBtn)) {
                    g.general.FallCnt = g.general.FallCnt + 1;
                }
                g.general.PulseOut = pulseFor(g.general.TrigBtn, 40);
                g.seq.SawDone = g.bundles.BACKSTOP.inPosition;
            `);
            auto rs = callApi29("POST", "/api/blocks/save", ps.toString());
            assertSelfTest(rs.status == 200 && parseJSON(cast(string)rs.bodyBytes)["ok"].boolean,
                "Suite 29a: valid block_saw failed to compile: " ~ cast(string)rs.bodyBytes);
        }

        // Step monotonic scan time to prove `heldFor` TON semantics, 1-scan dropout reset, and `bumpSdkScanResetGen()`!
        bumpSdkScanResetGen();
        ulong tBase = 50_000_000_000UL;
        mech_gvl_set_bool("GENERAL.PartPresent", 1);

        atomicStore(g_sdk_override_scan_ns, tBase);
        assertSelfTest(callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`).status == 200, "run feeder 0ms");
        assertSelfTest(mech_gvl_get_bool("SEQ.FeedReady") == 0, "Suite 29a: heldFor must be false at t=0ms");

        atomicStore(g_sdk_override_scan_ns, tBase + 35_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);
        assertSelfTest(mech_gvl_get_bool("SEQ.FeedReady") == 0, "Suite 29a: heldFor must be false at t=35ms (<50ms)");

        // 1-scan dropout at t=45ms -> must immediately reset timer to 0!
        mech_gvl_set_bool("GENERAL.PartPresent", 0);
        atomicStore(g_sdk_override_scan_ns, tBase + 45_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);

        // Re-assert at t=50ms -> at t=85ms (only 35ms after re-assert) must STILL be false!
        mech_gvl_set_bool("GENERAL.PartPresent", 1);
        atomicStore(g_sdk_override_scan_ns, tBase + 50_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);
        atomicStore(g_sdk_override_scan_ns, tBase + 85_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);
        assertSelfTest(mech_gvl_get_bool("SEQ.FeedReady") == 0,
            "Suite 29a: 1-scan dropout failed to reset heldFor elapsed timer!");

        // At t=105ms (55ms >= 50ms continuous!) -> FeedReady turns TRUE!
        atomicStore(g_sdk_override_scan_ns, tBase + 105_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);
        assertSelfTest(mech_gvl_get_bool("SEQ.FeedReady") == 1,
            "Suite 29a: heldFor failed to turn true at 55ms continuous!");

        // Run `block_saw`: since `FeedReady == true` and `extend_is_primary == false`, `.close()` MUST energize Extend!
        mech_gvl_set_bool("GENERAL.TrigBtn", 0);
        callApi29("POST", "/api/block/run", `{"name":"block_saw"}`);
        assertSelfTest(mech_gvl_get_bool("CYL.Gate.CmdExtend") == 1 &&
                       mech_gvl_get_bool("CYL.Gate.CmdRetract") == 0,
            "Suite 29a: Gate.close() with extend_is_primary=false must set CmdExtend=1, CmdRetract=0!");

        // Test risingEdge, pulseFor (40ms), and fallingEdge on `block_saw`
        mech_gvl_set_bool("GENERAL.TrigBtn", 1);
        atomicStore(g_sdk_override_scan_ns, tBase + 110_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_saw"}`);
        assertSelfTest(mech_gvl_get_int("GENERAL.RiseCnt") == 1 &&
                       mech_gvl_get_int("GENERAL.FallCnt") == 0 &&
                       mech_gvl_get_bool("GENERAL.PulseOut") == 1,
            "Suite 29a: risingEdge / pulseFor failed on rising transition");

        // Next scan while TrigBtn stays 1 (t=125ms): RiseCnt stays 1 (1-scan!), PulseOut stays 1 (<40ms)
        atomicStore(g_sdk_override_scan_ns, tBase + 125_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_saw"}`);
        assertSelfTest(mech_gvl_get_int("GENERAL.RiseCnt") == 1 &&
                       mech_gvl_get_bool("GENERAL.PulseOut") == 1,
            "Suite 29a: risingEdge fired twice or pulseFor dropped early");

        // Drop TrigBtn=0 at t=160ms (> 110+40ms): FallCnt == 1 and PulseOut == 0!
        mech_gvl_set_bool("GENERAL.TrigBtn", 0);
        atomicStore(g_sdk_override_scan_ns, tBase + 160_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_saw"}`);
        assertSelfTest(mech_gvl_get_int("GENERAL.FallCnt") == 1 &&
                       mech_gvl_get_bool("GENERAL.PulseOut") == 0,
            "Suite 29a: fallingEdge or pulseFor expiry failed");

        // PLC Reset (`bumpSdkScanResetGen()`) must clear `__gshared TimerState[256]` immediately!
        bumpSdkScanResetGen();
        atomicStore(g_sdk_override_scan_ns, tBase + 200_000_000UL);
        callApi29("POST", "/api/block/run", `{"name":"block_feeder"}`);
        assertSelfTest(mech_gvl_get_bool("SEQ.FeedReady") == 0,
            "Suite 29a: bumpSdkScanResetGen() failed to reset heldFor state table!");
        atomicStore(g_sdk_override_scan_ns, 0UL);
    }

    // ------------------------------------------------------------------------
    // 29b: Uncoupled `MOTOR_PWM_DIR` Closed-Loop Linear Scale, Reversal Deadtime & 0xFF32 / 0xFF33
    // ------------------------------------------------------------------------
    {
        string simErr;
        int simCode = 200;
        assertSelfTest(setSimModeChecked(true, true, simErr, simCode), "Suite 29b: enter SIM_MODE failed: " ~ simErr);

        // Seed initial linear scale at 0.0" and command 18.53125" (18-17/32")
        mech_gvl_set_float("LPT0.ENC0_POS", 0.0);
        mech_gvl_set_int  ("AXIS.BACKSTOP.Mode",       1);
        mech_gvl_set_float("AXIS.BACKSTOP.ProfileVel", 12.0);
        mech_gvl_set_float("AXIS.BACKSTOP.TargetPos",  18.53125);
        mech_gvl_set_bool ("AXIS.BACKSTOP.Enable",     1);
        stepSpineScan29();

        assertSelfTest(mech_gvl_get_bool("MINI.DO_0") == 1 &&
                       mech_gvl_get_bool("MINI.DO_1") == 0 &&
                       mech_gvl_get_bool("MINI.DO_2") == 1 &&
                       mech_gvl_get_float("MINI.PWM_0") >= 95.0,
            format("Suite 29b: expected Fwd=1, BrakeRelease=1, PWM~100%% outside approach_window, got PWM=%.2f",
                mech_gvl_get_float("MINI.PWM_0")));

        bool sawApproachFeather = false;
        for (int k = 0; k < 4500; ++k) {
            stepSpineScan29();
            double act = mech_gvl_get_float("AXIS.BACKSTOP.ActualPos");
            double pwm = mech_gvl_get_float("MINI.PWM_0");
            if (fabs(18.53125 - act) < 0.75 && fabs(18.53125 - act) > 0.08 && pwm > 14.9 && pwm < 70.0) {
                sawApproachFeather = true;
            }
            if (mech_gvl_get_bool("AXIS.BACKSTOP.InPos") == 1) break;
        }
        double settledPos = mech_gvl_get_float("AXIS.BACKSTOP.ActualPos");
        assertSelfTest(sawApproachFeather &&
                       mech_gvl_get_bool("AXIS.BACKSTOP.InPos") == 1 &&
                       fabs(settledPos - 18.53125) <= 0.03125 &&
                       mech_gvl_get_float("MINI.PWM_0") == 0.0 &&
                       mech_gvl_get_bool("MINI.DO_0") == 0 &&
                       mech_gvl_get_bool("MINI.DO_1") == 0 &&
                       mech_gvl_get_bool("MINI.DO_2") == 0,
            format("Suite 29b: MOTOR_PWM_DIR failed 1/32\" target convergence (pos=%.5f, inPos=%d, feather=%s, pwm=%.2f)",
                settledPos, mech_gvl_get_bool("AXIS.BACKSTOP.InPos"), sawApproachFeather ? "yes" : "no",
                mech_gvl_get_float("MINI.PWM_0")));

        // Drive forward briefly toward 22.0", then immediately reverse to 6.0" -> verify 25ms 0% PWM deadtime!
        mech_gvl_set_float("AXIS.BACKSTOP.TargetPos", 22.0);
        for (int k = 0; k < 5; ++k) stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("MINI.DO_0") == 1, "Suite 29b: expected Fwd=1 before reversal");

        mech_gvl_set_float("AXIS.BACKSTOP.TargetPos", 6.0);
        for (int d = 0; d < 20; ++d) {
            stepSpineScan29();
            assertSelfTest(mech_gvl_get_float("MINI.PWM_0") == 0.0 &&
                           mech_gvl_get_bool("MINI.DO_0") == 0 &&
                           mech_gvl_get_bool("MINI.DO_1") == 0,
                format("Suite 29b: H-bridge reversal deadtime violated at scan %d (PWM=%.1f Fwd=%d Rev=%d)",
                    d + 1, mech_gvl_get_float("MINI.PWM_0"),
                    mech_gvl_get_bool("MINI.DO_0"), mech_gvl_get_bool("MINI.DO_1")));
        }
        for (int d = 0; d < 12; ++d) stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("MINI.DO_1") == 1 && mech_gvl_get_float("MINI.PWM_0") >= 15.0,
            "Suite 29b: Rev DO failed to engage after dir_deadtime_ms expired!");

        // Snapped-Chain / Slipping-Sprocket Watchdog (`0xFF32`): freeze linear scale at 15.0" for > 200ms
        assertSelfTest(callApi29("POST", "/api/sim/inject", `{"tag":"LPT0.ENC0_POS","value":15.0}`).status == 200,
            "Suite 29b: /api/sim/inject freeze failed");
        for (int k = 0; k < 240; ++k) stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("AXIS.BACKSTOP.IsFaulted") == 1 &&
                       (mech_gvl_get_int("AXIS.BACKSTOP.FaultCode") & 0xFFFF) == 0xFF32 &&
                       mech_gvl_get_float("MINI.PWM_0") == 0.0 &&
                       mech_gvl_get_bool("MINI.DO_0") == 0 &&
                       mech_gvl_get_bool("MINI.DO_1") == 0 &&
                       mech_gvl_get_bool("MINI.DO_2") == 0,
            format("Suite 29b: expected 0xFF32 chain stall fault & 0%% output cutoff, got 0x%04X",
                cast(uint)(mech_gvl_get_int("AXIS.BACKSTOP.FaultCode") & 0xFFFF)));

        // Reset 0xFF32, then inject Runaway / Inverted Encoder moving AWAY from 6.0" (15.0 -> 15.40 > +0.25") -> 0xFF33!
        callApi29("POST", "/api/sim/inject", `{"clear_all":true}`);
        mech_gvl_set_float("LPT0.ENC0_POS", 15.0);
        mech_gvl_set_bool ("AXIS.BACKSTOP.Enable", 0);
        mech_gvl_set_bool ("AXIS.BACKSTOP.FaultReset", 1);
        stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("AXIS.BACKSTOP.IsFaulted") == 0, "Suite 29b: FaultReset failed clearing 0xFF32");

        callApi29("POST", "/api/sim/inject", `{"tag":"LPT0.ENC0_POS","value":15.0}`);
        mech_gvl_set_float("AXIS.BACKSTOP.TargetPos", 6.0);
        mech_gvl_set_bool ("AXIS.BACKSTOP.Enable",    1);
        for (int k = 0; k < 30; ++k) stepSpineScan29(); // clear any reversal deadtime
        for (int k = 1; k <= 8; ++k) {
            double wrongWay = 15.0 + 0.06 * k; // reaches 15.48 (> 15.0 + 0.25) while driving toward 6.0!
            callApi29("POST", "/api/sim/inject", format(`{"tag":"LPT0.ENC0_POS","value":%.3f}`, wrongWay));
            stepSpineScan29();
            if (mech_gvl_get_bool("AXIS.BACKSTOP.IsFaulted") == 1) break;
        }
        assertSelfTest(mech_gvl_get_bool("AXIS.BACKSTOP.IsFaulted") == 1 &&
                       (mech_gvl_get_int("AXIS.BACKSTOP.FaultCode") & 0xFFFF) == 0xFF33 &&
                       mech_gvl_get_float("MINI.PWM_0") == 0.0 &&
                       mech_gvl_get_bool("MINI.DO_1") == 0,
            format("Suite 29b: expected 0xFF33 runaway fault & immediate output cutoff, got 0x%04X",
                cast(uint)(mech_gvl_get_int("AXIS.BACKSTOP.FaultCode") & 0xFFFF)));

        callApi29("POST", "/api/sim/inject", `{"clear_all":true}`);
        mech_gvl_set_bool("AXIS.BACKSTOP.Enable", 0);
        mech_gvl_set_bool("AXIS.BACKSTOP.FaultReset", 1);
        stepSpineScan29();
        assertSelfTest(setSimModeChecked(false, true, simErr, simCode), "Suite 29b: exit SIM_MODE failed");
    }

    // ------------------------------------------------------------------------
    // 29c: `ppdev` Parallel Port Silicon Inversion + 1 kHz MPG & Comedi 64-DO + SIM Clamp
    // ------------------------------------------------------------------------
    {
        // 1. Verify DB25 Pin 11 (Status bit 7 = 0x80) silicon inversion normalization on `LPT0.DI_12`
        setMockParportInputs(0, 0x00, 0x80); // rawStatus 0x80 => Pin 11 logical 0
        stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("LPT0.DI_12") == 0,
            "Suite 29c: rawStatus=0x80 (Pin 11 silicon-inverted) must normalize to LPT0.DI_12 == 0");

        setMockParportInputs(0, 0x00, 0x00); // rawStatus 0x00 => Pin 11 logical 1!
        stepSpineScan29();
        assertSelfTest(mech_gvl_get_bool("LPT0.DI_12") == 1,
            "Suite 29c: rawStatus=0x00 (Pin 11 5V HIGH) must normalize to LPT0.DI_12 == 1");

        // 2. Verify Control register silicon inversion (`0x0B`: bits 0,1,3 inverted; bit 2 Pin 16 non-inverted) + `0x20` PS/2 tri-state
        mech_gvl_set_bool("LPT0.DO_0", 1); // logical bit 0 = 1
        mech_gvl_set_bool("LPT0.DO_1", 0);
        mech_gvl_set_bool("LPT0.DO_2", 1); // logical bit 2 = 1 -> logical4 = 0x05 -> (0x05 ^ 0x0B) | 0x20 == 0x2E
        mech_gvl_set_bool("LPT0.DO_3", 0);
        stepSpineScan29();
        auto ppSt = getMockParportState(0);
        assertSelfTest(ppSt.last_control_out == 0x2EU,
            format("Suite 29c: expected raw PPWCONTROL=0x2E (silicon ^0x0B + 0x20 PS/2 tri-state), got 0x%02X", ppSt.last_control_out));

        // 3. Feed 40 forward Gray-code quadrature transitions and 12 reverse transitions on DI_0 / DI_1 (`scale = 0.03125`)
        static immutable ubyte[4] graySeq = [0x00, 0x01, 0x03, 0x02]; // QUAD_DELTA_LUT: 00->01(+1)->11(+1)->10(+1)->00(+1)
        uint phase = 0;
        setMockParportInputs(0, graySeq[0], 0x80);
        stepSpineScan29(); // seed prev_ab = 00
        for (int f = 0; f < 40; ++f) {
            phase = (phase + 1) & 3U;
            setMockParportInputs(0, graySeq[phase], 0x80);
            stepSpineScan29();
        }
        for (int r = 0; r < 12; ++r) {
            phase = (phase + 3) & 3U;
            setMockParportInputs(0, graySeq[phase], 0x80);
            stepSpineScan29();
        }
        assertSelfTest(mech_gvl_get_int("LPT0.ENC0_COUNTS") == 28 &&
                       fabs(mech_gvl_get_float("LPT0.ENC0_POS") - 0.875) < 1e-6,
            format("Suite 29c: MPG quadrature mismatch (counts=%d, pos=%.5f, expected 28 / 0.875)",
                mech_gvl_get_int("LPT0.ENC0_COUNTS"), mech_gvl_get_float("LPT0.ENC0_POS")));

        // 4. Comedi Advantech PCI-1752 64-DO across BOTH 32-bit `INSN_BITS` banks (`DO_0` + `DO_63`)
        mech_gvl_set_bool("DAQ0.DO_0",  1);
        mech_gvl_set_bool("DAQ0.DO_63", 1);
        stepSpineScan29();
        auto cmSt = getMockComediState(0);
        ulong expectedBits = (1UL << 0) | (1UL << 63);
        assertSelfTest(cmSt.last_do_bits64 == expectedBits && cmSt.bitfield_bank_writes >= 2,
            format("Suite 29c: Comedi 64-DO INSN_BITS mismatch (got 0x%016X, expected 0x%016X)",
                cmSt.last_do_bits64, expectedBits));

        // 5. Activate `SIM_MODE` -> verify ZERO physical `ppdev` or `comedi` write ioctls occur when DO tags change!
        string simErr;
        int simCode = 200;
        assertSelfTest(setSimModeChecked(true, true, simErr, simCode), "Suite 29c: enter SIM_MODE failed");
        resetMockParportCounters(0);
        resetMockComediCounters(0);
        mech_gvl_set_bool("LPT0.DO_1",  1);
        mech_gvl_set_bool("DAQ0.DO_31", 1);
        stepSpineScan29();
        assertSelfTest(getMockParportState(0).write_ioctl_count == 0 &&
                       getMockComediState(0).write_insn_count == 0,
            "Suite 29c: SIM_MODE leaked physical ioctl writes to parport or comedi!");
        assertSelfTest(setSimModeChecked(false, true, simErr, simCode), "Suite 29c: exit SIM_MODE failed");
    }

    // ------------------------------------------------------------------------
    // 29d: Networked `Mech-Driver 2.2.0` Discovery, Reflex Push, Link-Loss Stale Trip & Cartridge SHA-256
    // ------------------------------------------------------------------------
    {
        int srvFd = socket(AF_INET, SOCK_DGRAM, 0);
        assertSelfTest(srvFd >= 0, "Suite 29d: UDP socket failed");
        int flags = fcntl(srvFd, F_GETFL, 0);
        fcntl(srvFd, F_SETFL, flags | O_NONBLOCK);

        sockaddr_in bindAddr;
        memset(&bindAddr, 0, bindAddr.sizeof);
        bindAddr.sin_family      = AF_INET;
        bindAddr.sin_port        = htons(0);
        bindAddr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(srvFd, cast(const(sockaddr)*)&bindAddr, cast(socklen_t)bindAddr.sizeof) == 0,
            "Suite 29d: UDP bind 127.0.0.1:0 failed");

        sockaddr_in actualAddr;
        socklen_t actualLen = cast(socklen_t)actualAddr.sizeof;
        getsockname(srvFd, cast(sockaddr*)&actualAddr, &actualLen);
        ushort ephemPort = ntohs(actualAddr.sin_port);
        assertSelfTest(ephemPort > 0, "Suite 29d: invalid ephemeral UDP port");

        enum string EGW_TOK = "s29_egw_hmac_tok";
        shared bool stopMockEgw  = false;
        shared bool muteMockEgw  = false;
        shared uint rxReflexCnt  = 0;
        shared ubyte rxReflexSrc = 255;
        shared ubyte rxReflexDst = 255;
        shared ubyte rxReflexOp  = 255;
        shared ubyte mockDiBits  = 0x01; // IO_0 = HIGH (healthy permissive)
        shared ubyte lastDoCmd   = 0;

        auto egwThread = new Thread({
            ubyte[MDN_MAX_PACKET_BYTES] rxBuf;
            ubyte[MDN_MAX_PACKET_BYTES] txBuf;
            while (!atomicLoad(stopMockEgw)) {
                pollfd pfd;
                pfd.fd     = srvFd;
                pfd.events = POLLIN;
                if (poll(&pfd, 1, 5) <= 0) continue;
                sockaddr_in cli;
                socklen_t clen = cast(socklen_t)cli.sizeof;
                auto n = recvfrom(srvFd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&cli, &clen);
                if (n < cast(ptrdiff_t)MdnHeader.sizeof) continue;
                if (atomicLoad(muteMockEgw)) continue;

                MdnHeader hdr;
                const(ubyte)* pl = null;
                if (!mdnValidatePacket(rxBuf.ptr, cast(size_t)n, EGW_TOK, hdr, pl)) continue;

                if (hdr.opcode == MDN_OP_DISCOVER_REQ) {
                    MdnDiscoverResp dresp;
                    memset(&dresp, 0, dresp.sizeof);
                    string nid = "egw3001-bay1";
                    string mod = "Dell Edge Gateway 3001";
                    string fw  = "2.2.0";
                    memcpy(dresp.node_id.ptr, nid.ptr, nid.length);
                    memcpy(dresp.board_model.ptr, mod.ptr, mod.length);
                    memcpy(dresp.fw_version.ptr, fw.ptr, fw.length);
                    dresp.pin_count = 8;
                    dresp.uart_count = 2;
                    dresp.pin_modes = [
                        MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN, MDN_PIN_DIGITAL_IN,
                        MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT, MDN_PIN_DIGITAL_OUT
                    ];
                    dresp.comms_watchdog_ms = 60;
                    size_t txLen = mdnBuildPacket(txBuf, MDN_OP_DISCOVER_RESP, hdr.seq, &dresp, cast(ushort)dresp.sizeof, EGW_TOK);
                    sendto(srvFd, txBuf.ptr, txLen, 0, cast(const(sockaddr)*)&cli, clen);
                } else if (hdr.opcode == MDN_OP_SET_REFLEXES && hdr.payload_len == MdnReflexPayload.sizeof) {
                    MdnReflexPayload rpl;
                    memcpy(&rpl, pl, rpl.sizeof);
                    atomicStore(rxReflexCnt, cast(uint)rpl.rule_count);
                    if (rpl.rule_count > 0) {
                        atomicStore(rxReflexSrc, rpl.rules[0].src_pin);
                        atomicStore(rxReflexDst, rpl.rules[0].dst_pin);
                        atomicStore(rxReflexOp,  rpl.rules[0].op);
                    }
                    MdnSetReflexesAck ack;
                    ack.ok         = 1;
                    ack.rule_count = rpl.rule_count;
                    ack.status     = 0;
                    size_t txLen = mdnBuildPacket(txBuf, MDN_OP_SET_REFLEXES_ACK, hdr.seq, &ack, cast(ushort)ack.sizeof, EGW_TOK);
                    sendto(srvFd, txBuf.ptr, txLen, 0, cast(const(sockaddr)*)&cli, clen);
                } else if (hdr.opcode == MDN_OP_CYCLE_CMD && hdr.payload_len == MdnCycleCmd.sizeof) {
                    MdnCycleCmd cmd;
                    memcpy(&cmd, pl, cmd.sizeof);
                    atomicStore(lastDoCmd, cmd.safe_off_req ? cast(ubyte)0 : cmd.do_cmd_bits);
                    MdnCycleTelem tel;
                    memset(&tel, 0, tel.sizeof);
                    tel.status_flags      = 1;
                    tel.di_bits           = atomicLoad(mockDiBits);
                    tel.do_actual_bits    = atomicLoad(lastDoCmd);
                    tel.reflex_count      = cast(ubyte)atomicLoad(rxReflexCnt);
                    tel.comms_watchdog_ms = cmd.comms_watchdog_ms;
                    tel.uart_rx_frames[0] = 7;
                    size_t txLen = mdnBuildPacket(txBuf, MDN_OP_CYCLE_TELEM, hdr.seq, &tel, cast(ushort)tel.sizeof, EGW_TOK);
                    sendto(srvFd, txBuf.ptr, txLen, 0, cast(const(sockaddr)*)&cli, clen);
                }
            }
        });
        egwThread.isDaemon = true;
        egwThread.start();
        scope(exit) {
            atomicStore(stopMockEgw, true);
            egwThread.join();
            close(srvFd);
        }

        // 1. Auto-discover mock EGW-3001 over loopback MDN2 UDP
        g_mdn_discovery_extra_targets = [format("127.0.0.1:%u", ephemPort)];
        auto discArr = discoverMechDriverNetNodesJson(EGW_TOK, 80).array;
        assertSelfTest(discArr.length >= 1 &&
                       discArr[0]["node_id"].str == "egw3001-bay1" &&
                       discArr[0]["port"].integer == ephemPort,
            "Suite 29d: discoverMechDriverNetNodesJson failed to discover loopback EGW-3001 responder");

        // 2. Deploy `mech_driver_egw0` with `<1 ms` Local Edge Reflex Rule via `/api/patchbay/deploy`
        JSONValue fullDeploy = parseJSON(baseDeployJson);
        JSONValue egwNode = parseJSON(format(`{
          "node_id": "mech_driver_egw0",
          "node_type": "mech_driver_edge",
          "sheet_name": "Main Sheet",
          "pos_x": 64,
          "pos_y": 640,
          "meta": {
            "tag_prefix": "EGW0",
            "host_ip": "127.0.0.1",
            "port": %u,
            "auth_token": "%s",
            "comms_watchdog_ms": 60,
            "pin_modes": ["DI","DI","DI","DI","DO","DO","DO","DO"],
            "reflexes": [
              {"enabled": true, "src_pin": 0, "src_op": "HIGH", "dst_pin": 4, "dst_action": "FORCE_LOW", "hold_ms": 0}
            ]
          }
        }`, ephemPort, EGW_TOK));
        fullDeploy["nodes"].array ~= egwNode;

        auto egwDepResp = callApi29("POST", "/api/patchbay/deploy", fullDeploy.toString());
        assertSelfTest(egwDepResp.status == 200,
            format("Suite 29d: Patchbay deploy EGW-3001 failed (%d): %s", egwDepResp.status, cast(string)egwDepResp.bodyBytes));
        assertSelfTest(atomicLoad(rxReflexCnt) == 1 &&
                       atomicLoad(rxReflexSrc) == 0 &&
                       atomicLoad(rxReflexDst) == 4 &&
                       atomicLoad(rxReflexOp) == REFLEX_OP_SET_LOW,
            "Suite 29d: EGW-3001 responder did not receive expected SET_REFLEXES rule on deploy!");

        // Exchange live cyclic packets: EGW0.IO_0 becomes 1 (GOOD), ONLINE=1, UART0_RX=7
        mech_gvl_set_bool("EGW0.IO_4", 1);
        for (int k = 0; k < 6; ++k) {
            stepSpineScan29(5_000_000UL);
            Thread.sleep(dur!"msecs"(4));
            stepSpineScan29(1_000_000UL);
        }
        int io0Slot = mech_gvl_find_slot("EGW0.IO_0");
        assertSelfTest(io0Slot >= 0 &&
                       mech_gvl_get_bool("EGW0.ONLINE") == 1 &&
                       mech_gvl_get_bool("EGW0.IO_0") == 1 &&
                       g_mech_shm.globals[io0Slot].quality == GVL_QUALITY_GOOD &&
                       mech_gvl_get_int("EGW0.UART0_RX") == 7 &&
                       (atomicLoad(lastDoCmd) & (1U << 4)) != 0,
            "Suite 29d: live MDN2 cyclic telemetry / DO command exchange failed!");

        // 3. Configure Safety Interlock now that EGW0.IO_0 == 1 (GOOD): if `EGW0.IO_0 == 0` (or STALE fail-closed!), clamp `DAQ0.DO_0 = 0`!
        auto ilResp = callApi29("POST", "/api/control-plane/deploy", `{
          "safety_interlocks": [
            {"name":"IL_EGW_LINK","enabled":true,"cause_tag":"EGW0.IO_0","cause_op":"==","cause_val":0,"effect_target":"DAQ0.DO_0","safe_val":0,"latch_on_trip":true}
          ]
        }`);
        assertSelfTest(ilResp.status == 200, "Suite 29d: deploy IL_EGW_LINK interlock failed");

        mech_gvl_set_bool("DAQ0.DO_0", 1);
        stepSpineScan29(1_000_000UL);
        assertSelfTest(mech_gvl_get_bool("DAQ0.DO_0") == 1, "Suite 29d: DAQ0.DO_0 should stay 1 while EGW0.IO_0 is GOOD=1");

        // 4. Mute EGW-3001 responder (unplug Ethernet cable!) and step past 60ms comms_watchdog_ms -> STALE + Interlock Trip!
        atomicStore(muteMockEgw, true);
        for (int k = 0; k < 16; ++k) {
            stepSpineScan29(6_000_000UL); // 96 ms > 60 ms watchdog
        }
        assertSelfTest(mech_gvl_get_bool("EGW0.ONLINE") == 0 &&
                       g_mech_shm.globals[io0Slot].quality == GVL_QUALITY_STALE &&
                       mech_gvl_get_bool("DAQ0.DO_0") == 0,
            format("Suite 29d: EGW-3001 link loss failed to mark EGW0.IO_0 STALE and trip Safety Interlock (online=%d qual=%u do0=%d)",
                mech_gvl_get_bool("EGW0.ONLINE"), g_mech_shm.globals[io0Slot].quality, mech_gvl_get_bool("DAQ0.DO_0")));

        // 5. Cartridge Export -> Fresh DB Import -> SHA-256 Parity (`writer_owner`, `owner_block`, `MOTOR_PWM_DIR`, `alias_pair`, Wave 2.4 nodes)
        atomicStore(muteMockEgw, false);
        string sum1 = buildCartridgeCanonicalSummary();
        string sha1 = computeCartridgeSha256();
        auto expResp = callApi29("GET", "/api/cartridge/export_json");
        assertSelfTest(expResp.status == 200, "Suite 29d: /api/cartridge/export_json failed");
        string exportedJson = cast(string)expResp.bodyBytes;
        auto parsedCart = parseJSON(exportedJson);
        assertSelfTest(parsedCart["axis_config"].array.length == 1 &&
                       parsedCart["axis_config"][0]["drive_mode"].str == "MOTOR_PWM_DIR" &&
                       parsedCart["axis_config"][0]["owner_block"].str == "block_saw" &&
                       parsedCart["equipment_bundles"].array.length == 1 &&
                       parsedCart["equipment_bundles"][0]["owner_block"].str == "block_saw",
            "Suite 29d: exported .mech_cartridge.json missing MOTOR_PWM_DIR or owner_block metadata");

        string freshDbPath = buildPath(workDir, "s29_fresh_import.sqlite");
        sqlite3* freshDb = null;
        assertSelfTest(sqlite3_open(freshDbPath.toStringz(), &freshDb) == SQLITE_OK && freshDb !is null,
            "Suite 29d: freshDb open failed");
        scope(exit) {
            if (freshDb !is null) sqlite3_close(freshDb);
        }
        initSchemaOnDb(freshDb);
        execSql(freshDb, "DELETE FROM axis_config;");
        execSql(freshDb, "DELETE FROM equipment_bundles;");

        unloadAllBlockSos();
        synchronized (g_block_mutex) { g_blocks = []; }
        g_db = freshDb;
        resetShmGlobals();

        auto impResp = callApi29("POST", "/api/cartridge/import_json", exportedJson);
        assertSelfTest(impResp.status == 200,
            format("Suite 29d: /api/cartridge/import_json failed (%d): %s", impResp.status, cast(string)impResp.bodyBytes));
        string sum2 = buildCartridgeCanonicalSummary();
        string sha2 = computeCartridgeSha256();
        assertSelfTest(sha1 == sha2,
            format("Suite 29d: Cartridge SHA-256 mismatch across Wave 2.4 export/import (%s != %s)\nsum1=%s\nsum2=%s",
                sha1, sha2, sum1, sum2));

        g_db = db;
    }
}

// ============================================================================
// 30. Multi-Day Long-Haul Reliability: >50M-Tick Rollover & uint32 Wrap,
//     %.15g Exact Integer Precision, ShmMechScope 2^24 Float-Wrap,
//     Unengaged Bench vs AxisSupervisor 0xFF01 Recovery, :12001 OperatorSession
//     Continuity + Takeover, Zero-Thread-Leak Pulses & Bounded VmLck
// ============================================================================
private void testSoak50mRolloverOpSessionBenchAndRss(string workDir) {
    import std.file : dirEntries, SpanMode, readText;
    import std.string : indexOf, split, strip, startsWith;
    import scheduler : quiesceAllTaskThreads, g_tick_count;
    import runtime.axis_supervisor : AxisConfigRow, ensureAxisConfigTableOnDb, upsertAxisConfigOnDb,
        hydrateAxisSupervisorFromDb, axisSupervisorIngress, axisSupervisorEgress, AXIS_FAULT_COMM_LOSS;
    import runtime.control_plane : stepMechScopeSample;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token, g_sessions, ensureAuthMutex, SessionRecord;
    import webapp_hmi : g_webapp, g_webapp_mutex, ensureWebappMutex, g_hmi_mutex, g_hmi_cfg;
    import net.http_core : handleMainRequest, g_http_state_initialized;
    import net.auth_rbac : authenticateUserLogin, lookupStudioSession, STUDIO_SESSION_TTL_MS;
    import net.routes_hmi_webapp : resetHmiOperatorSessionForTests, scheduleServerHmiPulseRelease, tickServerHmiPulseReleases;

    string shmPath = buildPath(workDir, "s30_soak_shm.bin");
    string dbPath  = buildPath(workDir, "s30_soak.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 30: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 30: mmap failed");

    auto     prevShm      = g_mech_shm;
    sqlite3* prevDb       = g_db;
    string   prevTok      = g_local_api_token;
    bool     prevHttpInit = g_http_state_initialized;
    ulong    prevTicks    = g_tick_count;
    JSONValue prevHmiCfg;
    ensureWebappMutex();
    synchronized (g_hmi_mutex) { prevHmiCfg = g_hmi_cfg; }
    bool   prevWebEn;
    string prevWebAuth;
    synchronized (g_webapp_mutex) {
        prevWebEn   = g_webapp.enabled;
        prevWebAuth = g_webapp.auth_mode;
    }

    quiesceAllTaskThreads();
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 30: sqlite3_open failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    for (size_t ch = 0; ch < MECH_SCOPE_CHANNELS; ++ch) {
        g_mech_shm.mech_scope.slot_indices[ch] = -1;
    }
    g_db                     = db;
    g_http_state_initialized = true;
    g_local_api_token        = "s30_admin_tok_0123456789abcdef";

    scope(exit) {
        resetHmiOperatorSessionForTests();
        synchronized (g_webapp_mutex) {
            g_webapp.enabled   = prevWebEn;
            g_webapp.auth_mode = prevWebAuth;
        }
        synchronized (g_hmi_mutex) { g_hmi_cfg = prevHmiCfg; }
        resetShmGlobals();
        g_tick_count             = prevTicks;
        g_local_api_token        = prevTok;
        g_http_state_initialized = prevHttpInit;
        g_db                     = prevDb;
        g_mech_shm               = prevShm;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(db);
    ensureAxisConfigTableOnDb(db);
    resetShmGlobals();

    registerOrUpdateGlobal("ECAT.BusUp",         "bool",  "true",  0, "", "00:00:00", "true",  0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("ECAT.Heartbeat",     "int",   "0",     0, "", "00:00:00", "0",     0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("ECAT.SlaveCount",    "int",   "1",     0, "", "00:00:00", "1",     0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.ManualLease",  "bool",  "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.Enable",       "bool",  "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.FaultReset",   "bool",  "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.TargetPos",    "float", "0",     0, "", "00:00:00", "0",     0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.Ready",        "bool",  "true",  0, "", "00:00:00", "true",  0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.Enabled",      "bool",  "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.Fault",        "bool",  "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.TargetReached","bool",  "true",  0, "", "00:00:00", "true",  0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.ErrorCode",    "int",   "0",     0, "", "00:00:00", "0",     0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.ActualPos",    "float", "0",     0, "", "00:00:00", "0",     0, false, false, "MOTION", "read_only");
    registerOrUpdateGlobal("AXIS0.ActualVel",    "float", "0",     0, "", "00:00:00", "0",     0, false, false, "MOTION", "read_only");

    AxisConfigRow axRow;
    axRow.name            = "BACKSTOP";
    axRow.enabled_cfg     = 1;
    axRow.motion_axis_idx = 0;
    axRow.units           = "rev";
    axRow.pulses_per_unit = 300_000.0;
    axRow.require_homing  = 0;
    string upErr;
    assertSelfTest(upsertAxisConfigOnDb(db, axRow, upErr), "Suite 30: upsert BACKSTOP failed: " ~ upErr);
    hydrateAxisSupervisorFromDb(db, false);

    int sBusUp    = mech_gvl_find_slot("MOTION.ECAT.BusUp");
    int sHb       = mech_gvl_find_slot("MOTION.ECAT.Heartbeat");
    int sSlaves   = mech_gvl_find_slot("MOTION.ECAT.SlaveCount");
    int sMotEn    = mech_gvl_find_slot("MOTION.AXIS0.Enable");
    int sMotFr    = mech_gvl_find_slot("MOTION.AXIS0.FaultReset");
    int sMotMan   = mech_gvl_find_slot("MOTION.AXIS0.ManualLease");
    int sMotRdy   = mech_gvl_find_slot("MOTION.AXIS0.Ready");
    int sMotAct   = mech_gvl_find_slot("MOTION.AXIS0.ActualPos");
    int sMotTgt   = mech_gvl_find_slot("MOTION.AXIS0.TargetPos");
    int sAxFlt    = mech_gvl_find_slot("AXIS.BACKSTOP.IsFaulted");
    int sAxCode   = mech_gvl_find_slot("AXIS.BACKSTOP.FaultCode");
    assertSelfTest(sBusUp >= 0 && sHb >= 0 && sSlaves >= 0 && sMotEn >= 0 && sMotFr >= 0 && sAxCode >= 0,
        "Suite 30: missing MOTION/AXIS slots");

    auto setHb = (long hbSeq, ulong tsNs) {
        auto sl = &g_mech_shm.globals[sHb];
        shmBeginSlotWrite(sl);
        sl.int_val    = hbSeq;
        sl.num_val    = cast(double)hbSeq;
        sl.updated_ns = tsNs;
        sl.quality    = GVL_QUALITY_GOOD;
        shmEndSlotWrite(sl);
    };

    // 30a. %.15g exact precision & ShmMechScope > 2^24 (50,000,000+) int counter wrap
    mech_gvl_set_float_slot(sMotTgt, 181_757_694.0);
    char[64] sbuf = 0;
    shmReadSlotStr(&g_mech_shm.globals[sMotTgt], sbuf.ptr, sbuf.sizeof);
    assertSelfTest(fromStringz(sbuf.ptr) == "181757694",
        "Suite 30a: %.15g precision regression in str_val: got '" ~ fromStringz(sbuf.ptr).idup ~ "'");
    mech_gvl_set_float_slot(sMotTgt, 0.0);

    g_tick_count = 50_000_000UL;
    {
        HttpRequest scReq;
        scReq.method   = "POST";
        scReq.path     = "/api/scope/config";
        scReq.clientIp = "127.0.0.1";
        scReq.headers["authorization"] = "Bearer " ~ g_local_api_token;
        scReq.headers["content-type"]  = "application/json";
        scReq.bodyStr  = `{"trigger_mode":"FREE_RUN","decimate":1,"channels":["MOTION.ECAT.Heartbeat"]}`;
        assertSelfTest(handleMainRequest(scReq, false).status == 200, "Suite 30a: /api/scope/config failed");
        scReq.path    = "/api/scope/arm";
        scReq.bodyStr = `{"armed":true}`;
        assertSelfTest(handleMainRequest(scReq, false).status == 200, "Suite 30a: /api/scope/arm failed");
    }
    g_mech_shm.mech_scope.write_idx = 0U;
    ulong tBase = monotonicNs();
    setHb(50_000_001L, tBase);
    stepMechScopeSample(g_mech_shm, tBase, false);
    setHb(50_000_002L, tBase + 1_000_000UL);
    stepMechScopeSample(g_mech_shm, tBase + 1_000_000UL, false);
    float sc0 = g_mech_shm.mech_scope.samples[0][0];
    float sc1 = g_mech_shm.mech_scope.samples[0][1];
    assertSelfTest(fabs(cast(double)(sc1 - sc0) - 1.0) < 1e-4,
        format("Suite 30a: ShmMechScope 32-bit float froze at >50M ticks (sc0=%.1f sc1=%.1f)!", sc0, sc1));

    // 30b. Unengaged bench mode across >49.3M bootGen & uint32 disarmGen wrap (0xFFFFFFFE..0x00000005)
    mech_gvl_set_bool_slot(sBusUp, 1);
    atomicStore(g_mech_shm.globals[sMotRdy].aux_u32, 49_331_930U);
    atomicStore(g_mech_shm.globals[sSlaves].aux_u32, 0xFFFF_FFFEU);
    ulong curNs = monotonicNs();
    setHb(230_715_680L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);

    // Simulate idle link flaps wrapping disarmGen across uint32 boundary while unengaged
    foreach (uint dg; [0xFFFF_FFFFU, 1U, 2U, 5U]) {
        curNs += 1_000_000UL;
        atomicStore(g_mech_shm.globals[sSlaves].aux_u32, dg);
        atomicStore(g_mech_shm.globals[sMotRdy].aux_u32, 49_331_930U + (dg & 3U));
        setHb(230_715_681L + cast(long)(dg & 7U), curNs);
        axisSupervisorIngress(g_mech_shm, curNs);
        axisSupervisorEgress(g_mech_shm, curNs);
    }
    assertSelfTest(mech_gvl_get_int_slot(sAxCode) == 0 && mech_gvl_get_bool_slot(sAxFlt) == 0,
        format("Suite 30b: Idle unengaged link recovery falsely latched FaultCode=%d!", mech_gvl_get_int_slot(sAxCode)));

    // Operator enables MOTION.AXIS0.Enable directly on :12001 -> MUST NOT be overwritten to 0 by unengaged AxisSupervisor!
    mech_gvl_set_bool_slot(sMotEn, 1);
    curNs += 1_000_000UL;
    setHb(230_715_700L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);
    assertSelfTest(mech_gvl_get_bool_slot(sMotEn) == 1,
        "Suite 30b: Unengaged AxisSupervisor overwrote MOTION.AXIS0.Enable=1 back to 0!");

    // Now drop BusUp while MOTION.AXIS0.Enable == 1 -> MUST immediately disarm & latch 0xFF01,
    // and pulsing MOTION.AXIS0.FaultReset on :12001 once BusUp returns MUST clear 0xFF01!
    mech_gvl_set_bool_slot(sBusUp, 0);
    curNs += 1_000_000UL;
    setHb(230_715_701L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);
    assertSelfTest(mech_gvl_get_bool_slot(sMotEn) == 0 && mech_gvl_get_int_slot(sAxCode) == AXIS_FAULT_COMM_LOSS,
        "Suite 30b: Active bench BusLoss failed to disarm MOTION.AXIS0.Enable and latch 0xFF01!");

    mech_gvl_set_bool_slot(sBusUp, 1);
    mech_gvl_set_bool_slot(sMotFr, 1);
    curNs += 1_000_000UL;
    setHb(230_715_702L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);
    mech_gvl_set_bool_slot(sMotFr, 0);
    mech_gvl_set_bool_slot(sMotEn, 1);
    curNs += 1_000_000UL;
    setHb(230_715_703L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);
    assertSelfTest(mech_gvl_get_int_slot(sAxCode) == 0 && mech_gvl_get_bool_slot(sMotEn) == 1,
        "Suite 30b: :12001 MOTION.AXIS0.FaultReset failed to clear 0xFF01 and allow re-enable!");

    // Also verify ManualLease rising edge clears latched 0xFF01 when BusUp == true
    mech_gvl_set_bool_slot(sBusUp, 0);
    curNs += 1_000_000UL;
    setHb(230_715_704L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    assertSelfTest(mech_gvl_get_int_slot(sAxCode) == AXIS_FAULT_COMM_LOSS, "Suite 30b: expected 0xFF01 before ManualLease test");
    mech_gvl_set_bool_slot(sBusUp, 1);
    mech_gvl_set_bool_slot(sMotMan, 1);
    curNs += 1_000_000UL;
    setHb(230_715_705L, curNs);
    axisSupervisorIngress(g_mech_shm, curNs);
    axisSupervisorEgress(g_mech_shm, curNs);
    assertSelfTest(mech_gvl_get_int_slot(sAxCode) == 0, "Suite 30b: ManualLease rising edge failed to clear 0xFF01");
    mech_gvl_set_bool_slot(sMotMan, 0);

    // 30c. :12001 OperatorSession OPEN-mode continuity, multi-terminal 409 lock + Take Control, & Studio sliding TTL
    resetHmiOperatorSessionForTests();
    synchronized (g_webapp_mutex) {
        g_webapp.enabled   = true;
        g_webapp.auth_mode = "OPEN";
    }
    synchronized (g_hmi_mutex) {
        g_hmi_cfg = parseJSON(`{
            "tabs": ["AXIS 0 BENCH"],
            "widgets": [
                {"id":"w_enable","type":"gui_toggle_slider","tab_index":0,"label":"SERVO ENABLE","watch_global":"MOTION.AXIS0.Enable","write_global":"MOTION.AXIS0.Enable"},
                {"id":"w_flt_rst","type":"gui_button","tab_index":0,"label":"FAULT RESET","watch_global":"MOTION.AXIS0.FaultReset","write_global":"MOTION.AXIS0.FaultReset","pulse_ms":220}
            ]
        }`);
    }

    static HttpRequest mkHmiReq(string method, string path, string ip, string opCookie = "", string bodyJson = "") {
        HttpRequest r;
        r.method = method;
        r.path = path;
        r.clientIp = ip;
        r.headers["host"] = "127.0.0.1:12001";
        r.headers["origin"] = "http://127.0.0.1:12001";
        r.headers["x-requested-with"] = "XMLHttpRequest";
        if (opCookie.length > 0) r.headers["cookie"] = "mech_op_sid=" ~ opCookie;
        if (bodyJson.length > 0) {
            r.bodyStr = bodyJson;
            r.rawBody = cast(ubyte[])bodyJson.dup;
        }
        return r;
    }

    static string parseOpCookieHdr(ref HttpResponse resp) {
        if (auto sc = "Set-Cookie" in resp.extraHeaders) {
            foreach (part; (*sc).split(";")) {
                string kv = part.strip();
                if (kv.startsWith("mech_op_sid=")) return kv["mech_op_sid=".length .. $].strip();
            }
        }
        return "";
    }

    auto getRootA = mkHmiReq("GET", "/", "198.51.100.10");
    auto respRootA = handleMainRequest(getRootA, true);
    string opSidA = parseOpCookieHdr(respRootA);
    string rootHtml = cast(string)respRootA.bodyBytes;
    assertSelfTest(respRootA.status == 200 && opSidA.startsWith("mech_opsid_") &&
                   rootHtml.indexOf(`id="hmi-error-banner"`) >= 0 &&
                   rootHtml.indexOf("TAKE CONTROL") >= 0 &&
                   rootHtml.indexOf("sendHmiAction") >= 0,
        "Suite 30c: :12001 GET / failed to mint mech_op_sid or render error/takeover banner!");

    // Terminal A enables MOTION.AXIS0.Enable via :12001 (even after DHCP IP shift 198.51.100.10 -> 198.51.100.11)
    mech_gvl_set_bool_slot(sMotEn, 0);
    auto actA = mkHmiReq("POST", "/api/hmi/action", "198.51.100.11", opSidA,
        `{"id":"w_enable","bind_global":"MOTION.AXIS0.Enable","value":"1","toggle_state":"ON"}`);
    auto respActA = handleMainRequest(actA, true);
    assertSelfTest(respActA.status == 200 && mech_gvl_get_bool_slot(sMotEn) == 1,
        format("Suite 30c: Terminal A :12001 SERVO ENABLE failed (status=%d body=%s)!",
            respActA.status, cast(string)respActA.bodyBytes));

    // Terminal B opens :12001 while Terminal A's lease is active -> gets 409 OPERATOR_SESSION_LOCKED until Take Control
    auto getRootB = mkHmiReq("GET", "/", "198.51.100.22");
    auto respRootB = handleMainRequest(getRootB, true);
    string opSidB = parseOpCookieHdr(respRootB);
    assertSelfTest(opSidB.startsWith("mech_opsid_") && opSidB != opSidA, "Suite 30c: Terminal B did not get distinct mech_op_sid");

    auto actBDeny = mkHmiReq("POST", "/api/hmi/action", "198.51.100.22", opSidB,
        `{"id":"w_enable","bind_global":"MOTION.AXIS0.Enable","value":"0","toggle_state":"OFF"}`);
    auto respActBDeny = handleMainRequest(actBDeny, true);
    assertSelfTest(respActBDeny.status == 409 &&
                   (cast(string)respActBDeny.bodyBytes).indexOf("OPERATOR_SESSION_LOCKED") >= 0 &&
                   mech_gvl_get_bool_slot(sMotEn) == 1,
        format("Suite 30c: Contending Terminal B did not receive 409 OPERATOR_SESSION_LOCKED (got %d)!", respActBDeny.status));

    auto claimB = mkHmiReq("POST", "/api/hmi/session/claim", "198.51.100.22", opSidB, `{"takeover":true}`);
    assertSelfTest(handleMainRequest(claimB, true).status == 200, "Suite 30c: Terminal B Take Control claim failed");

    auto actBOk = mkHmiReq("POST", "/api/hmi/action", "198.51.100.22", opSidB,
        `{"id":"w_enable","bind_global":"MOTION.AXIS0.Enable","value":"0","toggle_state":"OFF"}`);
    assertSelfTest(handleMainRequest(actBOk, true).status == 200 && mech_gvl_get_bool_slot(sMotEn) == 0,
        "Suite 30c: Terminal B action failed after Take Control!");

    // Verify lookupStudioSession extends expires_mono_ms (sliding 7-day TTL, never hard-dying at 12h while active)
    {
        string slTok = "mech_sid_sliding_test_0123456789abcdef0123456789";
        ulong nearExp = (monotonicNs() / 1_000_000UL) + 5_000UL;
        synchronized (ensureAuthMutex()) {
            SessionRecord sr;
            sr.token = slTok;
            sr.username = "admin";
            sr.role = "ADMIN";
            sr.created_mono_ms = nearExp - 10_000UL;
            sr.last_seen_mono_ms = nearExp - 10_000UL;
            sr.expires_mono_ms = nearExp;
            g_sessions ~= sr;
        }
        string uOut, rOut;
        assertSelfTest(lookupStudioSession(slTok, uOut, rOut), "Suite 30c: lookupStudioSession failed");
        ulong renewedExp = 0;
        synchronized (ensureAuthMutex()) {
            foreach (ref s; g_sessions) {
                if (s.token == slTok) { renewedExp = s.expires_mono_ms; break; }
            }
        }
        assertSelfTest(renewedExp > nearExp + 86_400_000UL && STUDIO_SESSION_TTL_MS >= 7UL * 24UL * 3600UL * 1000UL,
            "Suite 30c: lookupStudioSession failed to extend sliding session TTL!");
    }

    // 30d. Zero-thread-leak pulse scheduler & bounded VmLck check (< 64 MB, no mlockall(MCL_FUTURE))
    static size_t countSelfThreads() {
        size_t n = 0;
        try {
            foreach (_; dirEntries("/proc/self/task", SpanMode.shallow)) n++;
        } catch (Exception) {}
        return n;
    }
    size_t thrBefore = countSelfThreads();
    foreach (_; 0 .. 100) {
        scheduleServerHmiPulseRelease("w_flt_rst", "MOTION.AXIS0.FaultReset", "0", 150, true);
    }
    size_t thrAfter = countSelfThreads();
    tickServerHmiPulseReleases(monotonicNs() + 1_000_000_000UL);
    assertSelfTest(thrAfter <= thrBefore + 2,
        format("Suite 30d: scheduleServerHmiPulseRelease leaked threads (%d -> %d across 100 pulses)!", thrBefore, thrAfter));

    if (exists("/proc/self/status")) {
        long vmLckKb = 0;
        foreach (ln; readText("/proc/self/status").split("\n")) {
            string s = ln.strip();
            if (s.startsWith("VmLck:")) {
                auto parts = s["VmLck:".length .. $].strip().split(" ");
                if (parts.length > 0) {
                    try { vmLckKb = to!long(parts[0].strip()); } catch (Exception) {}
                }
            }
        }
        assertSelfTest(vmLckKb < 65_536L,
            format("Suite 30d: VmLck=%d kB (>= 64 MB) — mlockall(MCL_FUTURE) regression!", vmLckKb));
    }
}

// ============================================================================
// 31. Stage B — B.O.B. Executive Least-Privilege Token (.bob_api_token 0640),
//     Loopback & /api/bob/* Scope Isolation, Default-Deny 'EXCLUDED',
//     Manifest Discovery, Asymmetric L0 Halt, BOB.* Telemetry, Tiered GVL Writes
//     & BOB_CALLABLE Function Block Invocation
// ============================================================================
private void testBobExposureLeastPrivilegeAndManifestRpc(string workDir) {
    import core.sys.posix.sys.stat : stat_t, stat;
    import std.file : readText;
    import std.string : strip, indexOf, startsWith;
    import scheduler : quiesceAllTaskThreads;
    import storage.schema_migrate : initSchemaOnDb, ensureLocalApiToken, ensureBobApiToken,
        g_local_api_token, g_bob_api_token, g_selftest_work_dir, MECH_STUDIO_VERSION;
    import storage.cartridge_hydrate : hydrateFromActiveDb;
    import net.http_core : HttpRequest, HttpResponse, handleMainRequest, g_http_state_initialized, resetHttpRateLimiterForTest;
    import net.routes_hmi_webapp : tickServerHmiPulseReleases;
    import net.routes_devices_db : buildSnapOnModulesJson;
    import runtime.so_compiler : g_blocks, g_block_mutex;

    // Hard ABI preservation invariant
    static assert(ShmVarSlot.sizeof == 360, "ShmVarSlot ABI drifted from 360 bytes");
    static assert(MECH_SHM_TOTAL_BYTES == 1_637_632, "MECH_SHM_TOTAL_BYTES ABI drifted from 1,637,632 bytes");

    string subDir  = buildPath(workDir, "s31_bob");
    mkdirRecurse(subDir);
    string shmPath = buildPath(subDir, "s31_shm.bin");
    string dbPath  = buildPath(subDir, "s31_studio.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 31: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 31: mmap failed");

    auto     prevShm       = g_mech_shm;
    sqlite3* prevDb        = g_db;
    string   prevLocalTok  = g_local_api_token;
    string   prevBobTok    = g_bob_api_token;
    string   prevWorkOvr   = g_selftest_work_dir;
    bool     prevHttpInit  = g_http_state_initialized;

    quiesceAllTaskThreads();
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 31: sqlite3_open failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db                         = db;
    g_selftest_work_dir          = subDir;
    g_http_state_initialized     = true;
    resetShmGlobals();
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        g_selftest_work_dir      = prevWorkOvr;
        g_local_api_token        = prevLocalTok;
        g_bob_api_token          = prevBobTok;
        g_http_state_initialized = prevHttpInit;
        g_db                     = prevDb;
        g_mech_shm               = prevShm;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        import core.sys.posix.unistd : unlink;
        unlink(shmPath.toStringz());
    }

    // 1. .bob_api_token (0640) vs .local_api_token (0600) creation & separation
    initSchemaOnDb(db);
    string localTokPath = buildPath(subDir, ".local_api_token");
    string bobTokPath   = buildPath(subDir, ".bob_api_token");
    assertSelfTest(exists(localTokPath) && exists(bobTokPath), "Suite 31.1: missing .local_api_token or .bob_api_token");
    string localTokDisk = readText(localTokPath).strip();
    string bobTokDisk   = readText(bobTokPath).strip();
    assertSelfTest(bobTokDisk.startsWith("mech_bob_") && bobTokDisk.length >= 48 && bobTokDisk != localTokDisk,
        "Suite 31.1: .bob_api_token malformed or identical to .local_api_token");
    stat_t stLocal, stBob;
    assertSelfTest(stat(localTokPath.toStringz(), &stLocal) == 0 && (stLocal.st_mode & octal!777) == octal!600,
        format("Suite 31.1: .local_api_token mode=%o (expected 0600)", stLocal.st_mode & octal!777));
    assertSelfTest(stat(bobTokPath.toStringz(), &stBob) == 0 && (stBob.st_mode & octal!777) == octal!640,
        format("Suite 31.1: .bob_api_token mode=%o (expected 0640)", stBob.st_mode & octal!777));

    auto callWithBob = (string method, string path, string bodyJson = "", string peerIp = "127.0.0.1") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = peerIp;
        req.headers["x-mech-bob-token"] = g_bob_api_token;
        req.headers["content-type"]     = "application/json";
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(req, false);
    };

    auto callWithAdmin = (string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["x-mech-token"] = g_local_api_token;
        req.headers["content-type"] = "application/json";
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(req, false);
    };

    // 2. Non-loopback IP with .bob_api_token -> 403 BOB_LOOPBACK_ONLY
    {
        auto r = callWithBob("GET", "/api/bob/manifest", "", "198.51.100.44");
        auto j = parseJSON(cast(string)r.bodyBytes);
        assertSelfTest(r.status == 403 && j["error_code"].str == "BOB_LOOPBACK_ONLY",
            "Suite 31.2: non-loopback BOB_EXEC failed to return 403 BOB_LOOPBACK_ONLY: " ~ (cast(string)r.bodyBytes));
    }

    // 3. Loopback .bob_api_token calling /api/admin/logs/clear, /api/terminal/exec,
    //    /api/block/save, and raw /api/gvl/set -> all 403 BOB_SCOPE_FORBIDDEN
    foreach (forbRoute; ["/api/admin/logs/clear", "/api/terminal/exec", "/api/block/save", "/api/gvl/set"]) {
        auto r = callWithBob("POST", forbRoute, `{"cmd":"id"}`);
        auto j = parseJSON(cast(string)r.bodyBytes);
        assertSelfTest(r.status == 403 && j["error_code"].str == "BOB_SCOPE_FORBIDDEN",
            format("Suite 31.3: %s with BOB_EXEC returned %d (%s), expected 403 BOB_SCOPE_FORBIDDEN",
                forbRoute, r.status, cast(string)r.bodyBytes));
    }
    // Public /api/health remains accessible
    assertSelfTest(callWithBob("GET", "/api/health").status == 200, "Suite 31.3: /api/health failed with BOB_EXEC");

    // Seed globals (default EXCLUDED, BOB_READABLE, BOB_WRITABLE tier 1 & tier 2, MOTION.AXIS0.*)
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"BENCH","name":"secret_excl","var_type":"float","value_str":"9.5"}`).status == 200,
        "Suite 31.4: save secret_excl failed");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"BENCH","name":"sensor_ro","var_type":"float","value_str":"42.25","bob_exposure":"BOB_READABLE","bob_min_tier":1}`).status == 200,
        "Suite 31.4: save sensor_ro failed");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"BENCH","name":"kerf_out","var_type":"float","value_str":"0.0","bob_exposure":"BOB_WRITABLE","bob_min_tier":1}`).status == 200,
        "Suite 31.4: save kerf_out failed");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"BENCH","name":"cmd_target_l2","var_type":"float","value_str":"10.0","bob_exposure":"BOB_WRITABLE","bob_min_tier":2}`).status == 200,
        "Suite 31.4: save cmd_target_l2 failed");

    // Register MOTION.AXIS0.* tags (all default EXCLUDED) for /api/bob/halt test
    registerOrUpdateGlobal("AXIS0.JogFwd",    "bool", "true",  0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.JogRev",    "bool", "true",  0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.MoveAbs",   "bool", "true",  0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");
    registerOrUpdateGlobal("AXIS0.QuickStop", "bool", "false", 0, "", "00:00:00", "false", 0, false, false, "MOTION", "read_write");

    // Seed two Function Blocks:
    //   a) rpc_only_blk: allow_remote_rpc=true, bob_exposure='EXCLUDED' (default!)
    //   b) index_kerf_offset: bob_exposure='BOB_CALLABLE', bob_min_tier=2, typed parameter kerf_in:float
    assertSelfTest(callWithAdmin("POST", "/api/block/save", `{
        "name": "rpc_only_blk",
        "block_type": "DLANG",
        "family": "BENCH",
        "enabled": true,
        "allow_remote_rpc": true,
        "code": "mech_print(\"rpc_only\");"
    }`).status == 200, "Suite 31.4: save rpc_only_blk failed");

    assertSelfTest(callWithAdmin("POST", "/api/block/save", `{
        "name": "index_kerf_offset",
        "block_type": "DLANG",
        "family": "BENCH",
        "enabled": true,
        "params_spec": "kerf_in:float=0.0625",
        "bob_exposure": "EXCLUDED",
        "code": "g.bench.kerf_out = kerf_in;\nmech_print(format(\"kerf=%.4f\", kerf_in));"
    }`).status == 200, "Suite 31.4: save index_kerf_offset initial EXCLUDED failed");

    // Verify toggling bob_exposure from EXCLUDED -> BOB_CALLABLE bumps shm.header.schema_gen
    // WITHOUT invalidating the compiled .so handle!
    void* dlBefore = null;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (b.name == "index_kerf_offset") dlBefore = b.dl_handle;
        }
    }
    uint genBeforeToggle = g_mech_shm.header.schema_gen;
    assertSelfTest(callWithAdmin("POST", "/api/block/save", `{
        "name": "index_kerf_offset",
        "block_type": "DLANG",
        "family": "BENCH",
        "enabled": true,
        "params_spec": "kerf_in:float=0.0625",
        "bob_exposure": "BOB_CALLABLE",
        "bob_min_tier": 2,
        "bob_require_confirm": true,
        "bob_spoken_alias": "index kerf offset | set blade kerf",
        "code": "g.bench.kerf_out = kerf_in;\nmech_print(format(\"kerf=%.4f\", kerf_in));"
    }`).status == 200, "Suite 31.4: promote index_kerf_offset to BOB_CALLABLE failed");
    assertSelfTest(g_mech_shm.header.schema_gen > genBeforeToggle,
        "Suite 31.4: promoting bob_exposure did not bump shm.header.schema_gen");
    void* dlAfter = null;
    synchronized (g_block_mutex) {
        foreach (ref b; g_blocks) {
            if (b.name == "index_kerf_offset") dlAfter = b.dl_handle;
        }
    }
    assertSelfTest(dlBefore !is null && dlAfter is dlBefore,
        "Suite 31.4: toggling bob_* metadata needlessly recompiled .so handle!");

    // 4. GET /api/bob/manifest omits EXCLUDED globals/blocks and lists only exposed items + typed params
    {
        auto mResp = callWithBob("GET", "/api/bob/manifest");
        assertSelfTest(mResp.status == 200, "Suite 31.4: GET /api/bob/manifest failed");
        auto mj = parseJSON(cast(string)mResp.bodyBytes);
        assertSelfTest(mj["studio_version"].str == MECH_STUDIO_VERSION, "Suite 31.4: studio_version mismatch");
        bool sawExclGlob = false, sawRoGlob = false, sawRwGlob = false;
        foreach (gItem; mj["exposed_globals"].array) {
            string k = gItem["key"].str;
            if (k == "BENCH.secret_excl") sawExclGlob = true;
            if (k == "BENCH.sensor_ro" && gItem["bob_exposure"].str == "BOB_READABLE") sawRoGlob = true;
            if (k == "BENCH.cmd_target_l2" && gItem["bob_exposure"].str == "BOB_WRITABLE" && gItem["bob_min_tier"].integer == 2) sawRwGlob = true;
        }
        assertSelfTest(!sawExclGlob && sawRoGlob && sawRwGlob,
            "Suite 31.4: manifest exposed_globals filtering failed: " ~ mj.toString());

        bool sawRpcOnlyBlk = false, sawCallableBlk = false;
        foreach (bItem; mj["callable_blocks"].array) {
            if (bItem["name"].str == "rpc_only_blk") sawRpcOnlyBlk = true;
            if (bItem["name"].str == "index_kerf_offset") {
                sawCallableBlk = (bItem["bob_min_tier"].integer == 2 &&
                                  bItem["bob_require_confirm"].type == JSONType.true_ &&
                                  bItem["parameters"].array.length == 1 &&
                                  bItem["parameters"].array[0]["name"].str == "kerf_in" &&
                                  bItem["parameters"].array[0]["var_type"].str == "float");
            }
        }
        assertSelfTest(!sawRpcOnlyBlk && sawCallableBlk,
            "Suite 31.4: manifest callable_blocks filtering/params failed: " ~ mj.toString());

        // Loopback ROLE_ADMIN diagnostic read of /api/bob/manifest also succeeds
        assertSelfTest(callWithAdmin("GET", "/api/bob/manifest").status == 200,
            "Suite 31.4: loopback ROLE_ADMIN denied GET /api/bob/manifest");
    }

    // 5. POST /api/bob/halt & POST /api/bob/telemetry (BOB.*) at bob_tier == 0; reject non-BOB.*
    {
        auto hResp = callWithBob("POST", "/api/bob/halt", `{"bob_tier":0,"utterance":"halt"}`);
        assertSelfTest(hResp.status == 200, "Suite 31.5: POST /api/bob/halt failed");
        assertSelfTest(
            mech_gvl_get_bool("MOTION.AXIS0.JogFwd") == 0 &&
            mech_gvl_get_bool("MOTION.AXIS0.JogRev") == 0 &&
            mech_gvl_get_bool("MOTION.AXIS0.MoveAbs") == 0 &&
            mech_gvl_get_bool("MOTION.AXIS0.QuickStop") == 1,
            "Suite 31.5: /api/bob/halt failed to clear JogFwd/JogRev/MoveAbs and assert QuickStop=true"
        );
        tickServerHmiPulseReleases(monotonicNs() + 500_000_000UL);
        assertSelfTest(mech_gvl_get_bool("MOTION.AXIS0.QuickStop") == 0,
            "Suite 31.5: QuickStop 250ms pulse failed to auto-release");

        auto tOk = callWithBob("POST", "/api/bob/telemetry", `{"values":{"BOB.Heartbeat":77,"BOB.SecurityTier":"L0"}}`);
        assertSelfTest(tOk.status == 200 && mech_gvl_get_int("BOB.Heartbeat") == 77,
            "Suite 31.5: POST /api/bob/telemetry failed on BOB.*");

        auto tBad = callWithBob("POST", "/api/bob/telemetry", `{"values":{"BENCH.kerf_out":9.9}}`);
        assertSelfTest(tBad.status == 403,
            "Suite 31.5: POST /api/bob/telemetry failed to reject non-BOB.* tag with 403");
    }

    // 6. POST /api/bob/gvl/set rejects EXCLUDED (403), BOB_READABLE (403), and tier 1 < 2 (403), then succeeds at tier 2
    {
        auto rExcl = callWithBob("POST", "/api/bob/gvl/set", `{"values":{"BENCH.secret_excl":1.0},"bob_tier":2}`);
        assertSelfTest(rExcl.status == 403 && parseJSON(cast(string)rExcl.bodyBytes)["error_code"].str == "BOB_EXPOSURE_EXCLUDED",
            "Suite 31.6: EXCLUDED tag write not rejected with BOB_EXPOSURE_EXCLUDED");

        auto rRo = callWithBob("POST", "/api/bob/gvl/set", `{"values":{"BENCH.sensor_ro":1.0},"bob_tier":2}`);
        assertSelfTest(rRo.status == 403 && parseJSON(cast(string)rRo.bodyBytes)["error_code"].str == "BOB_EXPOSURE_EXCLUDED",
            "Suite 31.6: BOB_READABLE tag write not rejected with BOB_EXPOSURE_EXCLUDED");

        auto rTier = callWithBob("POST", "/api/bob/gvl/set", `{"values":{"BENCH.cmd_target_l2":55.5},"bob_tier":1}`);
        auto jTier = parseJSON(cast(string)rTier.bodyBytes);
        assertSelfTest(rTier.status == 403 && jTier["error_code"].str == "BOB_INSUFFICIENT_TIER" && jTier["required_tier"].integer == 2,
            "Suite 31.6: tier 1 < 2 write not rejected with BOB_INSUFFICIENT_TIER");

        auto rOk = callWithBob("POST", "/api/bob/gvl/set", `{"values":{"BENCH.cmd_target_l2":55.5},"bob_tier":2,"utterance":"set target 55.5"}`);
        assertSelfTest(rOk.status == 200 && fabs(mech_gvl_get_float("BENCH.cmd_target_l2") - 55.5) < 1e-6,
            "Suite 31.6: BOB_WRITABLE tag write failed at tier 2");
    }

    // 7. POST /api/bob/block/invoke rejects EXCLUDED block EVEN when allow_remote_rpc==true (403),
    //    rejects insufficient tier (403), executes BOB_CALLABLE block with kwargs (200 OK) & logs security_logs
    {
        auto bExcl = callWithBob("POST", "/api/bob/block/invoke", `{"block":"rpc_only_blk","bob_tier":2}`);
        assertSelfTest(bExcl.status == 403 && parseJSON(cast(string)bExcl.bodyBytes)["error_code"].str == "BOB_EXPOSURE_EXCLUDED",
            "Suite 31.7: EXCLUDED block with allow_remote_rpc==true was not rejected with 403 BOB_EXPOSURE_EXCLUDED!");

        auto bTier = callWithBob("POST", "/api/bob/block/invoke", `{"block":"index_kerf_offset","kwargs":{"kerf_in":"0.125"},"bob_tier":1}`);
        auto jbTier = parseJSON(cast(string)bTier.bodyBytes);
        assertSelfTest(bTier.status == 403 && jbTier["error_code"].str == "BOB_INSUFFICIENT_TIER" && jbTier["required_tier"].integer == 2,
            "Suite 31.7: BOB_CALLABLE block at insufficient tier 1 not rejected with 403 BOB_INSUFFICIENT_TIER");

        auto bOk = callWithBob("POST", "/api/bob/block/invoke", `{"block":"index_kerf_offset","kwargs":{"kerf_in":"0.125"},"bob_tier":2,"utterance":"run index kerf offset with eighth inch"}`);
        auto jbOk = parseJSON(cast(string)bOk.bodyBytes);
        assertSelfTest(bOk.status == 200 && jbOk["ok"].type == JSONType.true_ &&
            fabs(mech_gvl_get_float("BENCH.kerf_out") - 0.125) < 1e-6 &&
            jbOk["output"].str.indexOf("kerf=0.1250") >= 0,
            "Suite 31.7: BOB_CALLABLE block execution with kwargs failed: " ~ (cast(string)bOk.bodyBytes));

        // Verify security_logs recorded BOB_BLOCK_INVOKE, BOB_LOOPBACK_ONLY, and BOB_SCOPE_FORBIDDEN
        long auditHits = 0;
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM security_logs WHERE action IN ('BOB_BLOCK_INVOKE','BOB_LOOPBACK_ONLY','BOB_SCOPE_FORBIDDEN');", -1, &st, null) == SQLITE_OK) {
            if (sqlite3_step(st) == SQLITE_ROW) auditHits = sqlite3_column_int64(st, 0);
            sqlite3_finalize(st);
        }
        assertSelfTest(auditHits >= 5, format("Suite 31.7: expected >= 5 BOB security_logs rows, got %d", auditHits));

        // Verify Snap-On Modules catalog includes mech-bob
        auto snapMods = buildSnapOnModulesJson();
        bool foundSnapBob = false;
        foreach (m; snapMods["modules"].array) {
            if (m["package"].str == "mech-bob" && m["systemd_unit"].str == "mech-bob.service") {
                foundSnapBob = true;
                break;
            }
        }
        assertSelfTest(foundSnapBob, "Suite 31.7: mech-bob missing from /api/snapon/modules catalog");
    }
}

void testMagistratePairingHostActionsAndAutonomousSchedules(string workDir) {
    import core.atomic : atomicStore, MemoryOrder;
    import core.sys.posix.unistd : unlink;
    import std.string : indexOf, split;
    import std.file : writeFile = write;
    import std.digest.sha : sha256Of, toHexString;
    import scheduler : quiesceAllTaskThreads;
    import storage.schema_migrate : initSchemaOnDb, g_local_api_token, g_bob_api_token,
        g_selftest_work_dir, MECH_STUDIO_VERSION, constantTimeEquals;
    import net.http_core : HttpRequest, HttpResponse, handleMainRequest,
        g_http_state_initialized, resetHttpRateLimiterForTest;
    import net.auth_rbac : generateStudioBobPairingPin, decodeHexSecret32,
        computeBobRequestSignatureHex, computeStudioResponseSignatureHex,
        currentBobAuthEpoch;
    import net.routes_bob : g_bob_remote_lease_until_ns;
    import runtime.host_actions : g_host_action_dry_run, g_host_action_fake_systemd_dir,
        g_host_action_fake_run_user_dir, g_last_host_action_dispatch;
    import runtime.autonomous_rules : hydrateAutonomousRulesFromDb,
        evaluateAutonomousRulesForLocalTime, isScheduleWindowActive;

    string subDir  = buildPath(workDir, "s32_magistrate");
    mkdirRecurse(subDir);
    string shmPath = buildPath(subDir, "s32_shm.bin");
    string dbPath  = buildPath(subDir, "s32_studio.sqlite");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 32: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 32: mmap failed");

    auto     prevShm       = g_mech_shm;
    sqlite3* prevDb        = g_db;
    string   prevLocalTok  = g_local_api_token;
    string   prevBobTok    = g_bob_api_token;
    string   prevWorkOvr   = g_selftest_work_dir;
    bool     prevHttpInit  = g_http_state_initialized;

    quiesceAllTaskThreads();
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 32: sqlite3_open failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db                         = db;
    g_selftest_work_dir          = subDir;
    g_http_state_initialized     = true;
    resetShmGlobals();
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        g_selftest_work_dir      = prevWorkOvr;
        g_local_api_token        = prevLocalTok;
        g_bob_api_token          = prevBobTok;
        g_http_state_initialized = prevHttpInit;
        g_db                     = prevDb;
        g_mech_shm               = prevShm;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(db);

    auto callWithAdmin = (string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["x-mech-token"] = g_local_api_token;
        req.headers["content-type"] = "application/json";
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(req, false);
    };

    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"MOTION","name":"ECAT.BusUp","var_type":"bool","value_str":"false","bob_exposure":"BOB_READABLE","bob_min_tier":1}`).status == 200,
        "Suite 32: failed seeding MOTION.ECAT.BusUp");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"AXIS","name":"BACKSTOP.enable","var_type":"bool","value_str":"false","bob_exposure":"BOB_WRITABLE","bob_min_tier":2}`).status == 200,
        "Suite 32: failed seeding AXIS.BACKSTOP.enable");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"AXIS","name":"BACKSTOP.quickstop","var_type":"bool","value_str":"false","bob_exposure":"BOB_WRITABLE","bob_min_tier":1}`).status == 200,
        "Suite 32: failed seeding AXIS.BACKSTOP.quickstop");
    assertSelfTest(callWithAdmin("POST", "/api/global/save",
        `{"family":"BENCH","name":"kerf_out","var_type":"float","value_str":"0.0","bob_exposure":"BOB_WRITABLE","bob_min_tier":1}`).status == 200,
        "Suite 32: failed seeding BENCH.kerf_out");

    JSONValue saveBlk = parseJSON("{}");
    saveBlk["name"]             = JSONValue("index_kerf_offset");
    saveBlk["block_type"]       = JSONValue("DLANG");
    saveBlk["family"]           = JSONValue("BENCH");
    saveBlk["params_spec"]      = JSONValue("kerf_in:float=0.125");
    saveBlk["bob_exposure"]     = JSONValue("BOB_CALLABLE");
    saveBlk["bob_min_tier"]     = JSONValue(2);
    saveBlk["execution_class"]  = JSONValue("MACHINE_ACTUATION");
    saveBlk["code"]             = JSONValue("g.bench.kerf_out = kerf_in;");
    assertSelfTest(callWithAdmin("POST", "/api/block/save", saveBlk.toString()).status == 200,
        "Suite 32: failed saving index_kerf_offset block");

    enum string REMOTE_BOB_IP = "192.0.2.50";
    enum string BOB_NODE_ID   = "bob-magistrate-01";

    // 1. Unsigned non-loopback request to /api/bob/manifest -> 401 BOB_HMAC_REQUIRED
    {
        HttpRequest uReq;
        uReq.method   = "GET";
        uReq.path     = "/api/bob/manifest";
        uReq.clientIp = REMOTE_BOB_IP;
        auto uResp = handleMainRequest(uReq, false);
        auto uj = parseJSON(cast(string)uResp.bodyBytes);
        assertSelfTest(uResp.status == 401 && uj["error_code"].str == "BOB_HMAC_REQUIRED",
            "Suite 32.1: unsigned non-loopback /api/bob/manifest did not return 401 BOB_HMAC_REQUIRED: " ~ (cast(string)uResp.bodyBytes));
    }

    // 2. 6-Digit One-Time Pairing PIN generation + POST /api/bob/pair
    string pin6 = generateStudioBobPairingPin(300);
    assertSelfTest(pin6.length == 6, "Suite 32.2: generateStudioBobPairingPin failed to return 6 digits");

    // Wrong PIN -> 401 BOB_PIN_INVALID
    {
        string badPin = (pin6 == "111111") ? "222222" : "111111";
        HttpRequest pBad;
        pBad.method   = "POST";
        pBad.path     = "/api/bob/pair";
        pBad.clientIp = REMOTE_BOB_IP;
        pBad.headers["content-type"] = "application/json";
        pBad.bodyStr  = format(`{"pin":"%s","bob_node_id":"%s","bob_alias":"magistrate-tablet"}`, badPin, BOB_NODE_ID);
        pBad.rawBody  = cast(ubyte[])pBad.bodyStr.dup;
        auto rBad = handleMainRequest(pBad, false);
        assertSelfTest(rBad.status == 401, "Suite 32.2: wrong PIN did not return 401");
    }

    // Valid PIN -> 200 + 256-bit hmac_secret; immediate reuse -> 401 BOB_PIN_NONE
    string hmacSecretHex = "";
    {
        HttpRequest pOk;
        pOk.method   = "POST";
        pOk.path     = "/api/bob/pair";
        pOk.clientIp = REMOTE_BOB_IP;
        pOk.headers["content-type"] = "application/json";
        pOk.bodyStr  = format(`{"pin":"%s","bob_node_id":"%s","bob_alias":"magistrate-tablet"}`, pin6, BOB_NODE_ID);
        pOk.rawBody  = cast(ubyte[])pOk.bodyStr.dup;
        auto rOk = handleMainRequest(pOk, false);
        auto jOk = parseJSON(cast(string)rOk.bodyBytes);
        assertSelfTest(rOk.status == 200 && jOk["ok"].type == JSONType.true_,
            "Suite 32.2: valid PIN pair failed: " ~ (cast(string)rOk.bodyBytes));
        hmacSecretHex = jOk["hmac_secret"].str;
        assertSelfTest(hmacSecretHex.length == 64 && jOk["studio_version"].str == MECH_STUDIO_VERSION,
            "Suite 32.2: invalid hmac_secret length or studio_version");

        // Reusing consumed one-time PIN fails with 401
        auto rReuse = handleMainRequest(pOk, false);
        assertSelfTest(rReuse.status == 401, "Suite 32.2: consumed one-time PIN was accepted twice!");
    }

    ubyte[32] secretKey;
    assertSelfTest(decodeHexSecret32(hmacSecretHex, secretKey), "Suite 32.3: decodeHexSecret32 failed");

    ulong nonceSeq = 1000;
    auto callSignedRemoteBob = (string method, string fullPath, string bodyJson = "", long tsOverride = 0, string explicitNonce = "") {
        HttpRequest req;
        req.method   = method;
        ptrdiff_t qm = fullPath.indexOf('?');
        if (qm >= 0) {
            req.path  = fullPath[0 .. cast(size_t)qm];
            req.query = fullPath[cast(size_t)qm + 1 .. $];
            foreach (kvp; req.query.split("&")) {
                ptrdiff_t eq = kvp.indexOf('=');
                if (eq > 0) req.queryParams[kvp[0 .. cast(size_t)eq]] = kvp[cast(size_t)eq + 1 .. $];
            }
        } else {
            req.path = fullPath;
        }
        req.clientIp = REMOTE_BOB_IP;
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        long tsVal   = (tsOverride != 0) ? tsOverride : currentBobAuthEpoch();
        string tsStr = to!string(tsVal);
        string nonce = explicitNonce.length > 0 ? explicitNonce : format("nonce_%016x", ++nonceSeq);
        string sig   = computeBobRequestSignatureHex(secretKey, method, fullPath, tsStr, nonce, req.rawBody);
        req.headers["content-type"] = "application/json";
        req.headers["x-bob-node"]   = BOB_NODE_ID;
        req.headers["x-bob-ts"]     = tsStr;
        req.headers["x-bob-nonce"]  = nonce;
        req.headers["x-bob-hmac"]   = sig;
        auto resp = handleMainRequest(req, false);
        if (resp.status < 400 || ("X-Studio-Hmac" in resp.extraHeaders) !is null) {
            if (auto pSig = "X-Studio-Hmac" in resp.extraHeaders) {
                string stTs = resp.extraHeaders["X-Studio-Ts"];
                string expStSig = computeStudioResponseSignatureHex(secretKey, resp.status, stTs, nonce, resp.bodyBytes);
                assertSelfTest(constantTimeEquals(*pSig, expStSig),
                    "Suite 32.3: mutual X-Studio-Hmac response signature mismatch!");
            }
        }
        return resp;
    };

    // 3. Signed GET /api/bob/manifest + Replay/Tamper/Skew/Scope rejections
    {
        string fixedNonce = "nonce_fixed_replay_test_0001";
        auto mResp = callSignedRemoteBob("GET", "/api/bob/manifest", "", 0, fixedNonce);
        assertSelfTest(mResp.status == 200 && ("X-Studio-Hmac" in mResp.extraHeaders) !is null,
            "Suite 32.3: signed GET /api/bob/manifest failed or lacked X-Studio-Hmac");
        auto mj = parseJSON(cast(string)mResp.bodyBytes);
        assertSelfTest(("station_id" in mj) !is null && ("station_alias" in mj) !is null &&
            ("axes" in mj) !is null && ("safety_contracts" in mj) !is null && ("url_presets" in mj) !is null,
            "Suite 32.3: manifest missing station_id/axes/safety_contracts/url_presets");

        bool sawOpenUrl = false, sawLaunchApp = false, sawLock = false, sawMute = false;
        foreach (bItem; mj["callable_blocks"].array) {
            string bn = bItem["name"].str;
            string ec = bItem["execution_class"].str;
            if (bn == "Open_URL" && ec == "HOST_ACTION") sawOpenUrl = true;
            if (bn == "Launch_Desktop_App" && ec == "HOST_ACTION") sawLaunchApp = true;
            if (bn == "Lock_Desktop_Session" && ec == "HOST_ACTION") sawLock = true;
            if (bn == "Set_System_Audio_Mute" && ec == "HOST_ACTION") sawMute = true;
        }
        assertSelfTest(sawOpenUrl && sawLaunchApp && sawLock && sawMute,
            "Suite 32.3: curated HOST_ACTION blocks missing from GET /api/bob/manifest");

        // Replay of fixedNonce -> 401 BOB_NONCE_REPLAY
        auto repResp = callSignedRemoteBob("GET", "/api/bob/manifest", "", 0, fixedNonce);
        assertSelfTest(repResp.status == 401 && parseJSON(cast(string)repResp.bodyBytes)["error_code"].str == "BOB_NONCE_REPLAY",
            "Suite 32.3: replayed nonce was not rejected with 401 BOB_NONCE_REPLAY");

        // Skewed timestamp (-45s) -> 401 BOB_HMAC_EXPIRED
        auto skewResp = callSignedRemoteBob("GET", "/api/bob/manifest", "", currentBobAuthEpoch() - 45);
        assertSelfTest(skewResp.status == 401 && parseJSON(cast(string)skewResp.bodyBytes)["error_code"].str == "BOB_HMAC_EXPIRED",
            "Suite 32.3: skewed timestamp was not rejected with 401 BOB_HMAC_EXPIRED");

        // Tampered payload -> 401 BOB_HMAC_INVALID
        HttpRequest tampReq;
        tampReq.method   = "POST";
        tampReq.path     = "/api/bob/exec";
        tampReq.clientIp = REMOTE_BOB_IP;
        string origBody  = `{"block":"Open_URL","params":{"target":"youtube"},"bob_tier":1}`;
        string tampBody  = `{"block":"Open_URL","params":{"target":"studio_hmi"},"bob_tier":1}`;
        string tsStr     = to!string(currentBobAuthEpoch());
        string nonce     = "nonce_tamper_probe_0002";
        tampReq.headers["content-type"] = "application/json";
        tampReq.headers["x-bob-node"]   = BOB_NODE_ID;
        tampReq.headers["x-bob-ts"]     = tsStr;
        tampReq.headers["x-bob-nonce"]  = nonce;
        tampReq.headers["x-bob-hmac"]   = computeBobRequestSignatureHex(secretKey, "POST", "/api/bob/exec", tsStr, nonce, cast(const(ubyte)[])origBody);
        tampReq.bodyStr  = tampBody;
        tampReq.rawBody  = cast(ubyte[])tampBody.dup;
        auto tampResp = handleMainRequest(tampReq, false);
        assertSelfTest(tampResp.status == 401 && parseJSON(cast(string)tampResp.bodyBytes)["error_code"].str == "BOB_HMAC_INVALID",
            "Suite 32.3: tampered body was not rejected with 401 BOB_HMAC_INVALID");

        // Scope confinement: signed Magistrate request to /api/block/save -> 403 BOB_SCOPE_FORBIDDEN
        auto scopeResp = callSignedRemoteBob("POST", "/api/block/save", `{"name":"evil"}`);
        assertSelfTest(scopeResp.status == 403 && parseJSON(cast(string)scopeResp.bodyBytes)["error_code"].str == "BOB_SCOPE_FORBIDDEN",
            "Suite 32.3: Magistrate HMAC allowed outside /api/bob/*!");
    }

    // 4. HOST_ACTION Open_URL("youtube") + seat0 Graphical Session Bridge (with ECAT.BusUp == 0 & zero motion lease!)
    {
        string fakeSysd = buildPath(workDir, "fake_systemd");
        string fakeRunUser = buildPath(workDir, "fake_run_user");
        mkdirRecurse(buildPath(fakeSysd, "seats"));
        mkdirRecurse(buildPath(fakeSysd, "sessions"));
        mkdirRecurse(buildPath(fakeRunUser, "1000"));
        writeFile(buildPath(fakeSysd, "seats", "seat0"), "ACTIVE=7\nSESSIONS=7\n");
        writeFile(buildPath(fakeSysd, "sessions", "7"),
            "UID=1000\nUSER=operator\nSEAT=seat0\nSTATE=active\nTYPE=wayland\nCLASS=user\nDISPLAY=:0\n");
        writeFile(buildPath(fakeRunUser, "1000", "wayland-0"), "");
        writeFile(buildPath(fakeRunUser, "1000", "bus"), "");

        g_host_action_dry_run = true;
        g_host_action_fake_systemd_dir = fakeSysd;
        g_host_action_fake_run_user_dir = fakeRunUser;
        scope(exit) {
            g_host_action_dry_run = false;
            g_host_action_fake_systemd_dir = "";
            g_host_action_fake_run_user_dir = "";
        }

        // Force motion lease expired and ECAT.BusUp = false
        atomicStore!(MemoryOrder.rel)(g_bob_remote_lease_until_ns, 0UL);
        setGlobalValueFromString("MOTION.ECAT.BusUp", "false");

        auto openResp = callSignedRemoteBob("POST", "/api/bob/exec",
            `{"block":"Open_URL","params":{"target":"youtube"},"bob_tier":1,"utterance":"open youtube on alpha"}`);
        auto oj = parseJSON(cast(string)openResp.bodyBytes);
        assertSelfTest(openResp.status == 200 && oj["ok"].type == JSONType.true_ &&
            oj["execution_class"].str == "HOST_ACTION" &&
            oj["resolved_url"].str == "https://www.youtube.com",
            "Suite 32.4: Open_URL(youtube) failed under ECAT.BusUp=0: " ~ (cast(string)openResp.bodyBytes));
        assertSelfTest(g_last_host_action_dispatch.seatSession.found &&
            g_last_host_action_dispatch.seatSession.uid == 1000 &&
            g_last_host_action_dispatch.seatSession.waylandDisplay == "wayland-0" &&
            g_last_host_action_dispatch.argv.length == 2 &&
            g_last_host_action_dispatch.argv[1] == "https://www.youtube.com",
            "Suite 32.4: seat0 graphical session resolver did not populate UID/Wayland/argv");

        // Reject arbitrary un-curated URL & raw shell keys
        auto uncurResp = callSignedRemoteBob("POST", "/api/bob/exec",
            `{"block":"Open_URL","params":{"target":"file:///etc/passwd"},"bob_tier":2}`);
        assertSelfTest(uncurResp.status == 400 && parseJSON(cast(string)uncurResp.bodyBytes)["error_code"].str == "HOST_URL_PRESET_UNKNOWN",
            "Suite 32.4: un-curated file:// URL was not rejected!");

        auto shResp = callSignedRemoteBob("POST", "/api/bob/exec",
            `{"block":"Open_URL","cmd":"uname -a","bob_tier":2}`);
        assertSelfTest(shResp.status == 400 && parseJSON(cast(string)shResp.bodyBytes)["error_code"].str == "BOB_RAW_SHELL_FORBIDDEN",
            "Suite 32.4: raw shell key 'cmd' was not rejected with 400 BOB_RAW_SHELL_FORBIDDEN!");
    }

    // 5. Remote MACHINE_ACTUATION 250ms Deadman Lease & Signed Order 66 Halt
    {
        atomicStore!(MemoryOrder.rel)(g_bob_remote_lease_until_ns, 0UL);
        auto staleAct = callSignedRemoteBob("POST", "/api/bob/exec",
            `{"block":"index_kerf_offset","params":{"kerf_in":0.25},"bob_tier":2}`);
        assertSelfTest(staleAct.status == 409 && parseJSON(cast(string)staleAct.bodyBytes)["error_code"].str == "BOB_DEADMAN_LEASE_EXPIRED",
            "Suite 32.5: remote MACHINE_ACTUATION without fresh 20Hz telemetry lease did not return 409 BOB_DEADMAN_LEASE_EXPIRED");

        auto telResp = callSignedRemoteBob("GET", "/api/bob/telemetry");
        auto tj = parseJSON(cast(string)telResp.bodyBytes);
        assertSelfTest(telResp.status == 200 && tj["lease_ttl_ms"].integer == 250 && tj["lease_active"].type == JSONType.true_,
            "Suite 32.5: GET /api/bob/telemetry failed to refresh 250ms deadman lease");

        auto freshAct = callSignedRemoteBob("POST", "/api/bob/exec",
            `{"block":"index_kerf_offset","params":{"kerf_in":0.25},"bob_tier":2}`);
        assertSelfTest(freshAct.status == 200 && fabs(mech_gvl_get_float("BENCH.kerf_out") - 0.25) < 1e-6,
            "Suite 32.5: remote MACHINE_ACTUATION failed with active deadman lease: " ~ (cast(string)freshAct.bodyBytes));

        // Arm axis enable and verify Order 66 halt disarms Enable + pulses QuickStop
        setGlobalValueFromString("AXIS.BACKSTOP.enable", "true");
        auto halt66 = callSignedRemoteBob("POST", "/api/bob/halt", `{"order_66":true,"utterance":"execute order 66"}`);
        auto hj = parseJSON(cast(string)halt66.bodyBytes);
        assertSelfTest(halt66.status == 200 && hj["order_66"].type == JSONType.true_ &&
            mech_gvl_get_bool("AXIS.BACKSTOP.enable") == 0,
            "Suite 32.5: signed Order 66 /api/bob/halt failed to disarm AXIS.BACKSTOP.enable");
    }

    // 6. Autonomous Local SCHEDULE_WINDOW Rules (Saturday 08:00..21:00 Power-Recovery + Midnight Wrap)
    {
        // Pure midnight-wrap unit checks (Friday = bit 5 = 32, 22:00..06:00 = 1320..360)
        assertSelfTest(isScheduleWindowActive(32, 1320, 360, 5, 23 * 60 + 15),
            "Suite 32.6: midnight-wrap Friday 23:15 should be active");
        assertSelfTest(isScheduleWindowActive(32, 1320, 360, 6, 2 * 60 + 30),
            "Suite 32.6: midnight-wrap Saturday 02:30 (spillover from Friday) should be active");
        assertSelfTest(!isScheduleWindowActive(32, 1320, 360, 6, 6 * 60 + 1),
            "Suite 32.6: midnight-wrap Saturday 06:01 should be inactive");
        assertSelfTest(!isScheduleWindowActive(32, 1320, 360, 5, 2 * 60 + 30),
            "Suite 32.6: midnight-wrap Friday 02:30 (Thursday not enabled) should be inactive");

        // Install Saturday (bit 6 = 64) 08:00 (480) .. 21:00 (1260) rule on night_light
        auto rRule = callSignedRemoteBob("POST", "/api/bob/rules",
            `{"rule_id":"sat_night_light","rule_name":"Saturday Night Light","rule_kind":"SCHEDULE_WINDOW","day_mask":64,"start_minute":480,"end_minute":1260,"target_tag":"GENERAL.night_light","on_value":true,"off_value":false,"bob_tier":2}`);
        assertSelfTest(rRule.status == 200 && parseJSON(cast(string)rRule.bodyBytes)["ok"].type == JSONType.true_,
            "Suite 32.6: POST /api/bob/rules failed: " ~ (cast(string)rRule.bodyBytes));

        // Simulate power loss & cold boot returning at 08:20 Saturday (wday=6, min=500) with Bob offline
        setGlobalValueFromString("GENERAL.night_light", "false");
        synchronized (g_db_mutex) {
            hydrateAutonomousRulesFromDb(g_db);
        }
        evaluateAutonomousRulesForLocalTime(6, 8 * 60 + 20);
        assertSelfTest(mech_gvl_get_bool("GENERAL.night_light") == 1,
            "Suite 32.6: Power-recovery at Saturday 08:20 inside 08:00..21:00 window did NOT drive GENERAL.night_light ON!");

        // Advance to Saturday 21:05 (wday=6, min=1265) -> turns OFF
        evaluateAutonomousRulesForLocalTime(6, 21 * 60 + 5);
        assertSelfTest(mech_gvl_get_bool("GENERAL.night_light") == 0,
            "Suite 32.6: Saturday 21:05 outside window did NOT drive GENERAL.night_light OFF!");

        // Advance to Sunday 08:20 (wday=0, min=500) -> remains OFF
        evaluateAutonomousRulesForLocalTime(0, 8 * 60 + 20);
        assertSelfTest(mech_gvl_get_bool("GENERAL.night_light") == 0,
            "Suite 32.6: Sunday 08:20 wrongly activated Saturday-only rule!");

        // List & delete via GET / DELETE /api/bob/rules
        auto listResp = callSignedRemoteBob("GET", "/api/bob/rules");
        assertSelfTest(listResp.status == 200 && parseJSON(cast(string)listResp.bodyBytes)["rules"].array.length >= 1,
            "Suite 32.6: GET /api/bob/rules did not list installed rule");

        auto delResp = callSignedRemoteBob("DELETE", "/api/bob/rules?id=sat_night_light");
        assertSelfTest(delResp.status == 200 && parseJSON(cast(string)delResp.bodyBytes)["deleted"].integer == 1,
            "Suite 32.6: DELETE /api/bob/rules?id=sat_night_light failed");
    }
}

private void testAgenticGovernanceRobddShadowAndMcp(string workDir) {
    import core.atomic : MemoryOrder;
    import core.sys.posix.unistd : unlink;
    import core.sys.posix.sys.socket : SOCK_STREAM, SOL_SOCKET, SO_REUSEADDR, setsockopt, listen, accept, recv, send;
    import std.file : readText, thisExePath;
    import std.path : dirName;
    import std.process : environment, pipeProcess, Redirect, wait;
    import std.string : indexOf, split, splitLines, startsWith, endsWith, toLower;
    import scheduler : quiesceAllTaskThreads;
    import runtime.so_compiler : g_mech_build_dir;

    string subDir  = buildPath(workDir, "suite33_agent_gov");
    mkdirRecurse(subDir);
    string bldDir  = buildPath(subDir, "mech_build");
    mkdirRecurse(bldDir);
    string dbPath  = buildPath(subDir, "mech_studio.sqlite");
    string shmPath = buildPath(subDir, "shm_gvl_suite33");

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    assertSelfTest(shmFd >= 0 && ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) == 0, "Suite 33: failed creating SHM");
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    assertSelfTest(shmMapped !is null && shmMapped !is MAP_FAILED, "Suite 33: mmap failed");

    auto     prevShm       = g_mech_shm;
    sqlite3* prevDb        = g_db;
    string   prevLocalTok  = g_local_api_token;
    string   prevBobTok    = g_bob_api_token;
    string   prevAgentTok  = g_agent_api_token;
    string   prevWorkOvr   = g_selftest_work_dir;
    string   prevDataOvr   = g_data_dir_override;
    string   prevBuildOvr  = g_mech_build_dir;
    string   prevActCart   = g_active_cartridge_path;
    bool     prevHttpInit  = g_http_state_initialized;

    quiesceAllTaskThreads();
    sqlite3* db = null;
    assertSelfTest(sqlite3_open(dbPath.toStringz(), &db) == SQLITE_OK && db !is null, "Suite 33: sqlite3_open failed");

    g_mech_shm                   = cast(MechShmLayout*)shmMapped;
    memset(g_mech_shm, 0, MECH_SHM_TOTAL_BYTES);
    g_mech_shm.header.magic      = MECH_SHM_MAGIC;
    g_mech_shm.header.version_   = SHM_GVL_VERSION;
    g_mech_shm.header.schema_gen = 1;
    g_db                         = db;
    g_selftest_work_dir          = subDir;
    g_data_dir_override          = subDir;
    g_mech_build_dir             = bldDir;
    g_active_cartridge_path      = dbPath;
    g_http_state_initialized     = true;
    resetShmGlobals();
    resetHttpRateLimiterForTest();

    scope(exit) {
        quiesceAllTaskThreads();
        resetShmGlobals();
        g_active_cartridge_path  = prevActCart;
        g_mech_build_dir         = prevBuildOvr;
        g_data_dir_override      = prevDataOvr;
        g_selftest_work_dir      = prevWorkOvr;
        g_agent_api_token        = prevAgentTok;
        g_bob_api_token          = prevBobTok;
        g_local_api_token        = prevLocalTok;
        g_http_state_initialized = prevHttpInit;
        g_db                     = prevDb;
        g_mech_shm               = prevShm;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
    }

    initSchemaOnDb(db);

    // 1. Verify .agent_api_token auto-provisioning (0640, prefix "mech_agent_") & ROLE_PROPOSER 403 isolation
    string agentTokFile = buildPath(subDir, ".agent_api_token");
    assertSelfTest(g_agent_api_token.startsWith("mech_agent_") && g_agent_api_token.length >= 43,
        "Suite 33.1: g_agent_api_token was not provisioned with 'mech_agent_' prefix: " ~ g_agent_api_token);
    assertSelfTest(exists(agentTokFile) && readText(agentTokFile).strip() == g_agent_api_token,
        "Suite 33.1: .agent_api_token file missing or mismatched");
    {
        stat_t st;
        assertSelfTest(stat(agentTokFile.toStringz(), &st) == 0 && (st.st_mode & octal!777) == octal!640,
            format("Suite 33.1: .agent_api_token permissions expected 0640, got %o", st.st_mode & octal!777));
    }

    auto callAdmin = (string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["x-mech-token"] = g_local_api_token;
        req.headers["content-type"] = "application/json";
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(req, false);
    };

    auto callProposer = (string method, string path, string bodyJson = "") {
        HttpRequest req;
        req.method   = method;
        req.path     = path;
        req.clientIp = "127.0.0.1";
        req.headers["x-mech-agent-token"] = g_agent_api_token;
        req.headers["content-type"]       = "application/json";
        req.bodyStr  = bodyJson;
        req.rawBody  = cast(ubyte[])bodyJson.dup;
        return handleMainRequest(req, false);
    };

    // Enforce strict 403 on all direct mutation, actuation, Bob, and governance-admin routes
    string[2][] forbiddenProposerRoutes = [
        ["POST", "/api/global/save"],
        ["POST", "/api/globals/bulk_delete"],
        ["POST", "/api/gvl/set"],
        ["POST", "/api/axes/save"],
        ["POST", "/api/patchbay/stage"],
        ["POST", "/api/control-plane/deploy"],
        ["POST", "/api/bob/gvl/set"],
        ["POST", "/api/bob/exec"],
        ["POST", "/api/bob/block/invoke"],
        ["POST", "/api/agent/proposals/prop_fake/approve"],
        ["POST", "/api/agent/proposals/prop_fake/reject"],
        ["POST", "/api/agent/rollback"]
    ];
    foreach (rt; forbiddenProposerRoutes) {
        auto rForb = callProposer(rt[0], rt[1], `{"name":"x","value":"1"}`);
        assertSelfTest(rForb.status == 403,
            format("Suite 33.1: ROLE_PROPOSER must receive 403 on %s %s, got %d (%s)",
                rt[0], rt[1], rForb.status, cast(string)rForb.bodyBytes));
    }

    // Wrong X-Mech-Agent-Token must receive 401
    {
        HttpRequest badTokReq;
        badTokReq.method   = "GET";
        badTokReq.path     = "/api/agent/topology";
        badTokReq.clientIp = "127.0.0.1";
        badTokReq.headers["x-mech-agent-token"] = "mech_agent_invalid_00000000000000000000000000";
        auto badTokResp = handleMainRequest(badTokReq, false);
        assertSelfTest(badTokResp.status == 401,
            "Suite 33.1: invalid X-Mech-Agent-Token did not return 401");
    }

    // Seed baseline plant tags + private secret tag
    string[4][] seedGlobals = [
        ["IO",     "CLAMP_CLOSED",        "bool",  "false"],
        ["IO",     "SPINDLE",             "bool",  "false"],
        ["IO",     "CYL_EXTEND",          "bool",  "false"],
        ["IO",     "CYL_RETRACT",         "bool",  "false"],
        ["IO",     "ESTOP_OK",            "bool",  "true"],
        ["IO",     "SAW_DOWN",            "bool",  "false"],
        ["AXIS",   "BACKSTOP.IsEnabled",  "bool",  "false"],
        ["AXIS",   "BACKSTOP.IsBusy",     "bool",  "false"],
        ["AXIS",   "BACKSTOP.ActualVel",  "float", "0.0"]
    ];
    foreach (sg; seedGlobals) {
        auto sr = callAdmin("POST", "/api/global/save", format(
            `{"family":"%s","name":"%s","var_type":"%s","value_str":"%s","bob_exposure":"BOB_READABLE","bob_min_tier":1}`,
            sg[0], sg[1], sg[2], sg[3]));
        assertSelfTest(sr.status == 200, "Suite 33.2: failed seeding " ~ sg[0] ~ "." ~ sg[1]);
    }
    assertSelfTest(callAdmin("POST", "/api/global/save",
        `{"family":"SECRET","name":"vault_key","var_type":"str","value_str":"TOP_SECRET_DO_NOT_LEAK","access_scope":"private","bob_exposure":"EXCLUDED"}`).status == 200,
        "Suite 33.2: failed seeding private SECRET.vault_key");

    // 2. GET /api/agent/topology & GET /api/agent/incidents completeness
    {
        auto topResp = callProposer("GET", "/api/agent/topology");
        assertSelfTest(topResp.status == 200, "Suite 33.2: GET /api/agent/topology failed: " ~ cast(string)topResp.bodyBytes);
        auto tj = parseJSON(cast(string)topResp.bodyBytes);
        assertSelfTest(tj["studio_version"].str == MECH_STUDIO_VERSION, "Suite 33.2: studio_version != " ~ MECH_STUDIO_VERSION);
        assertSelfTest(tj["cartridge_sha256"].str.length == 64, "Suite 33.2: cartridge_sha256 not 64 hex chars");
        assertSelfTest(("schema_gen" in tj) !is null && ("axes_armed_or_busy" in tj) !is null &&
            ("globals" in tj) !is null && ("axes" in tj) !is null && ("equipment_bundles" in tj) !is null &&
            ("safety_interlocks" in tj) !is null && ("callable_blocks" in tj) !is null &&
            ("hmi_summary" in tj) !is null && ("immutable_safety_contracts" in tj) !is null &&
            ("safety_contracts" in tj) !is null,
            "Suite 33.2: topology JSON missing required Machine-Twin Graph keys");
        assertSelfTest(tj["immutable_safety_contracts"].array.length >= 3,
            "Suite 33.2: immutable_safety_contracts must include the 3 factory safety contracts");

        auto incResp = callProposer("GET", "/api/agent/incidents");
        assertSelfTest(incResp.status == 200, "Suite 33.2: GET /api/agent/incidents failed");
        string incBody = cast(string)incResp.bodyBytes;
        auto ij = parseJSON(incBody);
        assertSelfTest(ij["cartridge_sha256"].str.length == 64 && ("schema_gen" in ij) !is null,
            "Suite 33.2: incidents JSON missing schema_gen or cartridge_sha256");
        assertSelfTest(incBody.indexOf("TOP_SECRET_DO_NOT_LEAK") < 0,
            "Suite 33.2: private GVL tag leaked into /api/agent/incidents!");
    }

    // 3a. Prove IMMUTABLE factory contracts CANNOT be disabled or overwritten
    {
        auto disResp = callProposer("POST", "/api/agent/proposals",
            `{"title":"Disable Factory Spindle Contract","rationale":"evil","author_agent":"test","safety_contracts":[{"contract_id":"SPINDLE_CLAMP_OPEN","enabled":false}]}`);
        auto dj = parseJSON(cast(string)disResp.bodyBytes);
        assertSelfTest(disResp.status == 422 && dj["status"].str == "REJECTED_UNSAFE" &&
            dj["violated_contract_id"].str == "SPINDLE_CLAMP_OPEN",
            "Suite 33.3a: attempt to disable immutable SPINDLE_CLAMP_OPEN was not rejected with 422 REJECTED_UNSAFE: " ~ cast(string)disResp.bodyBytes);
    }

    // 3b. Gate B ROBDD rejects unguarded spindle while clamp open (with counterexample + minimal guard)
    {
        JSONValue badSpindle = parseJSON("{}");
        badSpindle["title"]        = JSONValue("Unguarded Spindle Start");
        badSpindle["rationale"]    = JSONValue("Test ROBDD hazard catch");
        badSpindle["author_agent"] = JSONValue("selftest-agent");
        JSONValue fb = parseJSON("{}");
        fb["name"]       = JSONValue("unsafe_spindle_on");
        fb["block_type"] = JSONValue("DLANG");
        fb["family"]     = JSONValue("IO");
        fb["task_name"]  = JSONValue("FastScan");
        fb["code"]       = JSONValue("g.io.SPINDLE = true;");
        badSpindle["function_blocks"] = JSONValue([fb]);

        auto uResp = callProposer("POST", "/api/agent/proposals", badSpindle.toString());
        auto uj = parseJSON(cast(string)uResp.bodyBytes);
        assertSelfTest(uResp.status == 422 && uj["status"].str == "REJECTED_UNSAFE" &&
            uj["violated_contract_id"].str == "SPINDLE_CLAMP_OPEN",
            "Suite 33.3b: unguarded spindle did not fail Gate B ROBDD with SPINDLE_CLAMP_OPEN: " ~ cast(string)uResp.bodyBytes);
        assertSelfTest(("counterexample" in uj) !is null && uj["counterexample"].toString().toLower().indexOf("clamp_closed") >= 0,
            "Suite 33.3b: ROBDD counterexample missing clamp_closed witness: " ~ uj.toString());
        assertSelfTest(("suggested_guard" in uj) !is null && uj["suggested_guard"].toString().toLower().indexOf("clamp") >= 0,
            "Suite 33.3b: ROBDD suggested_guard missing minimal guard clause: " ~ uj.toString());
    }

    // 3c. Gate B ROBDD rejects opposing solenoid coils (SOLENOID_OPPOSING_COILS)
    {
        JSONValue badCoils = parseJSON("{}");
        badCoils["title"]        = JSONValue("Opposing Solenoid Coils");
        badCoils["rationale"]    = JSONValue("Test opposing-coil ROBDD proof");
        badCoils["author_agent"] = JSONValue("selftest-agent");
        JSONValue fb = parseJSON("{}");
        fb["name"]       = JSONValue("unsafe_dual_coil");
        fb["block_type"] = JSONValue("DLANG");
        fb["family"]     = JSONValue("IO");
        fb["task_name"]  = JSONValue("FastScan");
        fb["code"]       = JSONValue("g.io.CYL_EXTEND = true;\ng.io.CYL_RETRACT = true;");
        badCoils["function_blocks"] = JSONValue([fb]);

        auto cResp = callProposer("POST", "/api/agent/proposals", badCoils.toString());
        auto cj = parseJSON(cast(string)cResp.bodyBytes);
        assertSelfTest(cResp.status == 422 && cj["status"].str == "REJECTED_UNSAFE" &&
            cj["violated_contract_id"].str == "SOLENOID_OPPOSING_COILS",
            "Suite 33.3c: opposing coils did not fail Gate B ROBDD with SOLENOID_OPPOSING_COILS: " ~ cast(string)cResp.bodyBytes);
    }

    // 3d. Gate A Sandbox rejects forbidden imports (std.process)
    {
        JSONValue badImp = parseJSON("{}");
        badImp["title"] = JSONValue("Forbidden Import Attempt");
        JSONValue fb = parseJSON("{}");
        fb["name"]       = JSONValue("evil_proc");
        fb["block_type"] = JSONValue("DLANG");
        fb["code"]       = JSONValue("import std.process;\nauto r = executeShell(\"id\");");
        badImp["function_blocks"] = JSONValue([fb]);

        auto iResp = callProposer("POST", "/api/agent/proposals", badImp.toString());
        auto ij = parseJSON(cast(string)iResp.bodyBytes);
        assertSelfTest(iResp.status == 422 && ij["status"].str == "REJECTED" &&
            ij["gate_report"]["gate_a"]["passed"].type == JSONType.false_,
            "Suite 33.3d: forbidden import std.process was not rejected by Gate A!");
    }

    // 4. Gate A + Gate B + Gate C PASS on a valid multi-part proposal (global + interlock + BOB_CALLABLE block + sim_assertions)
    string verifiedPropId = "";
    {
        JSONValue goodProp = parseJSON("{}");
        goodProp["title"]         = JSONValue("Guarded Spindle Ready Counter & Clamp Interlock");
        goodProp["rationale"]     = JSONValue("Count clamped ready cycles safely and expose Bob skill");
        goodProp["author_agent"]  = JSONValue("mech-studio-agent-selftest");
        goodProp["shadow_cycles"] = JSONValue(100);

        JSONValue g1 = parseJSON("{}");
        g1["family"]        = JSONValue("DIAG");
        g1["name"]          = JSONValue("spindle_ready_ticks");
        g1["var_type"]      = JSONValue("int");
        g1["initial_value"] = JSONValue("0");
        g1["writer_owner"]  = JSONValue("BLOCK:guarded_spindle_counter");
        g1["bob_exposure"]  = JSONValue("BOB_READABLE");
        g1["bob_min_tier"]  = JSONValue(1);
        g1["description"]   = JSONValue("Clamped spindle-ready scan counter");
        goodProp["globals"] = JSONValue([g1]);

        JSONValue il1 = parseJSON("{}");
        il1["name"]          = JSONValue("clamp_open_spindle_kill");
        il1["enabled"]       = JSONValue(true);
        il1["cause_tag"]     = JSONValue("IO.CLAMP_CLOSED");
        il1["cause_op"]      = JSONValue("==");
        il1["cause_val"]     = JSONValue(0);
        il1["effect_target"] = JSONValue("IO.SPINDLE");
        il1["safe_val"]      = JSONValue(0);
        il1["latch_on_trip"] = JSONValue(false);
        il1["message"]       = JSONValue("Clamp open forces spindle off");
        goodProp["safety_interlocks"] = JSONValue([il1]);

        JSONValue fb1 = parseJSON("{}");
        fb1["name"]             = JSONValue("guarded_spindle_counter");
        fb1["block_type"]       = JSONValue("DLANG");
        fb1["family"]           = JSONValue("DIAG");
        fb1["task_name"]        = JSONValue("FastScan");
        fb1["execution_class"]  = JSONValue("MACHINE_ACTUATION");
        fb1["bob_exposure"]     = JSONValue("BOB_CALLABLE");
        fb1["bob_min_tier"]     = JSONValue(2);
        fb1["bob_spoken_alias"] = JSONValue("run guarded spindle check");
        fb1["code"]             = JSONValue(
            "if (g.io.CLAMP_CLOSED && g.io.ESTOP_OK) {\n" ~
            "    g.io.SPINDLE = true;\n" ~
            "    g.diag.spindle_ready_ticks = g.diag.spindle_ready_ticks + 1;\n" ~
            "} else {\n" ~
            "    g.io.SPINDLE = false;\n" ~
            "}"
        );
        goodProp["function_blocks"] = JSONValue([fb1]);

        JSONValue sa0 = parseJSON("{}");
        sa0["cycle"] = JSONValue(0);
        JSONValue stim = parseJSON("{}");
        stim["IO.CLAMP_CLOSED"] = JSONValue(true);
        stim["IO.ESTOP_OK"]     = JSONValue(true);
        sa0["stimulus"] = stim;

        JSONValue sa1 = parseJSON("{}");
        sa1["cycle"] = JSONValue(20);
        JSONValue exp = parseJSON("{}");
        exp["IO.SPINDLE"]               = JSONValue(true);
        exp["DIAG.spindle_ready_ticks"] = parseJSON(`{"op":">=","value":15}`);
        sa1["expect"] = exp;
        goodProp["sim_assertions"] = JSONValue([sa0, sa1]);

        auto pResp = callProposer("POST", "/api/agent/proposals", goodProp.toString());
        auto pj = parseJSON(cast(string)pResp.bodyBytes);
        assertSelfTest(pResp.status == 200 && pj["ok"].type == JSONType.true_ &&
            pj["status"].str == "VERIFIED_AWAITING_APPROVAL",
            "Suite 33.4: valid multi-part proposal failed 3-Gate pipeline: " ~ cast(string)pResp.bodyBytes);

        verifiedPropId = pj["proposal_id"].str;
        assertSelfTest(verifiedPropId.length > 0 &&
            pj["gate_report"]["gate_a"]["passed"].type == JSONType.true_ &&
            pj["gate_report"]["gate_b"]["passed"].type == JSONType.true_ &&
            pj["gate_report"]["gate_c"]["passed"].type == JSONType.true_,
            "Suite 33.4: Gate A/B/C report flags not all true");
        double maxUs = pj["max_scan_us"].type == JSONType.float_ ? pj["max_scan_us"].floating : cast(double)pj["max_scan_us"].integer;
        assertSelfTest(maxUs >= 0.0 && maxUs <= 250.0,
            format("Suite 33.4: shadow max_scan_us %.2f exceeded 250us budget", maxUs));

        // Live SHM must remain COMPLETELY untouched prior to admin approval!
        assertSelfTest(getGlobalSlotIndex("DIAG.spindle_ready_ticks") < 0 && mech_gvl_get_bool("IO.SPINDLE") == 0,
            "Suite 33.4: POST /api/agent/proposals mutated live /dev/shm/mech_gvl before approval!");

        // Verify GET /api/agent/proposals and GET /api/agent/proposals/<id>
        auto listR = callProposer("GET", "/api/agent/proposals");
        assertSelfTest(listR.status == 200 && parseJSON(cast(string)listR.bodyBytes)["proposals"].array.length >= 4,
            "Suite 33.4: GET /api/agent/proposals missing stored proposals");
        auto oneR = callProposer("GET", "/api/agent/proposals/" ~ verifiedPropId);
        assertSelfTest(oneR.status == 200 && parseJSON(cast(string)oneR.bodyBytes)["diff_lines"].array.length > 0,
            "Suite 33.4: GET /api/agent/proposals/<id> missing diff_lines");
    }

    // 5. Standstill/disarm 409 guard -> disarm -> approve (.bak + schema_gen) -> atomic rollback
    {
        int enSlot  = getGlobalSlotIndex("AXIS.BACKSTOP.IsEnabled");
        int bsySlot = getGlobalSlotIndex("AXIS.BACKSTOP.IsBusy");
        int velSlot = getGlobalSlotIndex("AXIS.BACKSTOP.ActualVel");
        assertSelfTest(enSlot >= 0 && bsySlot >= 0 && velSlot >= 0,
            "Suite 33.5: missing seeded AXIS.BACKSTOP.{IsEnabled,IsBusy,ActualVel} slots");

        // Arm AXIS.BACKSTOP.IsEnabled = 1 in SHM -> must block approval with HTTP 409!
        mech_gvl_set_bool_slot(enSlot, 1);
        auto armedApp = callAdmin("POST", "/api/agent/proposals/" ~ verifiedPropId ~ "/approve", "{}");
        assertSelfTest(armedApp.status == 409,
            format("Suite 33.5: approve while AXIS.BACKSTOP.IsEnabled=1 must return 409, got %d (%s)",
                armedApp.status, cast(string)armedApp.bodyBytes));

        // Disarm IsEnabled=0, but set non-zero ActualVel=12.5 -> must ALSO block approval with HTTP 409!
        mech_gvl_set_bool_slot(enSlot, 0);
        mech_gvl_set_float_slot(velSlot, 12.5);
        auto movingApp = callAdmin("POST", "/api/agent/proposals/" ~ verifiedPropId ~ "/approve", "{}");
        assertSelfTest(movingApp.status == 409,
            format("Suite 33.5: approve while AXIS.BACKSTOP.ActualVel=12.5 must return 409, got %d (%s)",
                movingApp.status, cast(string)movingApp.bodyBytes));

        // Disarm axis & zero velocity -> approve succeeds, writes .bak, bumps schema_gen, hydrates live SHM
        mech_gvl_set_bool_slot(enSlot, 0);
        mech_gvl_set_bool_slot(bsySlot, 0);
        mech_gvl_set_float_slot(velSlot, 0.0);

        uint genBeforeApprove = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        auto okApp = callAdmin("POST", "/api/agent/proposals/" ~ verifiedPropId ~ "/approve", "{}");
        auto aj = parseJSON(cast(string)okApp.bodyBytes);
        assertSelfTest(okApp.status == 200 && aj["ok"].type == JSONType.true_ &&
            aj["status"].str == "APPROVED_DEPLOYED",
            "Suite 33.5: ROLE_ADMIN approve failed after disarm: " ~ cast(string)okApp.bodyBytes);

        string bakPath = aj["backup_path"].str;
        assertSelfTest(bakPath.endsWith(".bak") && exists(bakPath),
            "Suite 33.5: automatic pre-approval .bak snapshot was not created at: " ~ bakPath);

        uint genAfterApprove = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        assertSelfTest(genAfterApprove > genBeforeApprove,
            format("Suite 33.5: shm.header.schema_gen did not increment (%u -> %u)", genBeforeApprove, genAfterApprove));
        assertSelfTest(getGlobalSlotIndex("DIAG.spindle_ready_ticks") >= 0,
            "Suite 33.5: approved tag DIAG.spindle_ready_ticks missing from live SHM after approve");

        // Atomic rollback restores pre-approval SQLite & SHM state while preserving ROLLED_BACK audit record
        auto rbResp = callAdmin("POST", "/api/agent/rollback", "{}");
        auto rbj = parseJSON(cast(string)rbResp.bodyBytes);
        assertSelfTest(rbResp.status == 200 && rbj["ok"].type == JSONType.true_,
            "Suite 33.5: POST /api/agent/rollback failed: " ~ cast(string)rbResp.bodyBytes);

        uint genAfterRollback = atomicLoad!(MemoryOrder.acq)(*cast(const shared(uint)*)&g_mech_shm.header.schema_gen);
        assertSelfTest(genAfterRollback > genAfterApprove,
            "Suite 33.5: schema_gen did not bump on rollback");
        assertSelfTest(getGlobalSlotIndex("DIAG.spindle_ready_ticks") < 0,
            "Suite 33.5: DIAG.spindle_ready_ticks persisted in live SHM after atomic .bak rollback!");

        auto postRbProp = callProposer("GET", "/api/agent/proposals/" ~ verifiedPropId);
        assertSelfTest(postRbProp.status == 200 &&
            parseJSON(cast(string)postRbProp.bodyBytes)["status"].str == "ROLLED_BACK",
            "Suite 33.5: proposal audit row was not preserved as ROLLED_BACK after .bak restore");
    }

    // 6. mech-studio-agent --version, --help, and headless --mcp JSON-RPC 2.0 stdio test
    {
        string agentBin = environment.get("MECH_AGENT_BIN", "").strip();
        if (agentBin.length == 0 || !exists(agentBin)) {
            string exeDir = dirName(thisExePath());
            foreach (cand; [
                buildPath(exeDir, "bin", "mech-studio-agent"),
                buildPath(exeDir, "mech-studio-agent"),
                "/usr/bin/mech-studio-agent"
            ]) {
                if (exists(cand)) { agentBin = cand; break; }
            }
        }
        assertSelfTest(agentBin.length > 0 && exists(agentBin),
            "Suite 33.6: mech-studio-agent binary not found for CLI/MCP smoke test");

        auto verRes = execute([agentBin, "--version"]);
        assertSelfTest(verRes.status == 0 && verRes.output.indexOf(MECH_STUDIO_VERSION) >= 0,
            "Suite 33.6: mech-studio-agent --version failed: " ~ verRes.output);

        auto hlpRes = execute([agentBin, "--help"]);
        assertSelfTest(hlpRes.status == 0 && hlpRes.output.indexOf("--mcp") >= 0 && hlpRes.output.indexOf("topology") >= 0,
            "Suite 33.6: mech-studio-agent --help missing --mcp or topology");

        // Start ephemeral 127.0.0.1:0 loopback HTTP listener bridging MCP tools/call -> handleMainRequest
        int srvFd = socket(AF_INET, SOCK_STREAM, 0);
        assertSelfTest(srvFd >= 0, "Suite 33.6: socket() failed");
        int one = 1;
        setsockopt(srvFd, SOL_SOCKET, SO_REUSEADDR, &one, cast(socklen_t)one.sizeof);
        sockaddr_in addr;
        addr.sin_family      = AF_INET;
        addr.sin_port        = htons(0);
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");
        assertSelfTest(bind(srvFd, cast(sockaddr*)&addr, cast(socklen_t)addr.sizeof) == 0, "Suite 33.6: bind(127.0.0.1:0) failed");
        assertSelfTest(listen(srvFd, 4) == 0, "Suite 33.6: listen() failed");
        socklen_t alen = cast(socklen_t)addr.sizeof;
        assertSelfTest(getsockname(srvFd, cast(sockaddr*)&addr, &alen) == 0, "Suite 33.6: getsockname() failed");
        ushort ephPort = ntohs(addr.sin_port);

        shared bool stopMiniHttp = false;
        auto srvThread = new Thread({
            while (!atomicLoad(stopMiniHttp)) {
                pollfd pfd;
                pfd.fd     = srvFd;
                pfd.events = POLLIN;
                int pr = poll(&pfd, 1, 50);
                if (pr <= 0 || (pfd.revents & POLLIN) == 0) continue;
                sockaddr_in cliAddr;
                socklen_t clen = cast(socklen_t)cliAddr.sizeof;
                int cfd = accept(srvFd, cast(sockaddr*)&cliAddr, &clen);
                if (cfd < 0) continue;
                scope(exit) close(cfd);

                ubyte[16384] rbuf;
                ptrdiff_t n = recv(cfd, rbuf.ptr, rbuf.length, 0);
                if (n <= 0) continue;
                string rawReq = cast(string)(rbuf[0 .. cast(size_t)n].idup);
                ptrdiff_t hdrEnd = rawReq.indexOf("\r\n\r\n");
                string hdrPart = hdrEnd >= 0 ? rawReq[0 .. cast(size_t)hdrEnd] : rawReq;
                string bdyPart = hdrEnd >= 0 ? rawReq[cast(size_t)(hdrEnd + 4) .. $] : "";
                auto hLines = hdrPart.split("\r\n");
                if (hLines.length == 0) continue;
                auto rlParts = hLines[0].split(" ");
                if (rlParts.length < 2) continue;
                HttpRequest req;
                req.method   = rlParts[0];
                req.path     = rlParts[1];
                req.clientIp = "127.0.0.1";
                req.bodyStr  = bdyPart;
                req.rawBody  = cast(ubyte[])bdyPart.dup;
                foreach (hl; hLines[1 .. $]) {
                    ptrdiff_t col = hl.indexOf(':');
                    if (col > 0) {
                        req.headers[hl[0 .. cast(size_t)col].strip().toLower()] = hl[cast(size_t)(col + 1) .. $].strip();
                    }
                }
                auto hResp = handleMainRequest(req, false);
                string wire = format("HTTP/1.1 %d OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
                    hResp.status, hResp.contentType, hResp.bodyBytes.length);
                send(cfd, wire.ptr, wire.length, 0);
                if (hResp.bodyBytes.length > 0) {
                    send(cfd, hResp.bodyBytes.ptr, hResp.bodyBytes.length, 0);
                }
            }
        });
        srvThread.start();
        scope(exit) {
            atomicStore(stopMiniHttp, true);
            srvThread.join();
            close(srvFd);
        }

        string[string] mcpEnv;
        mcpEnv["MECH_AGENT_TOKEN"] = g_agent_api_token;
        auto pipes = pipeProcess(
            [agentBin, "--mcp", "--endpoint", format("http://127.0.0.1:%u", cast(uint)ephPort)],
            Redirect.stdin | Redirect.stdout | Redirect.stderr,
            mcpEnv
        );

        pipes.stdin.writeln(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"suite33","version":"1.9.2"}}}`);
        pipes.stdin.writeln(`{"jsonrpc":"2.0","method":"notifications/initialized"}`);
        pipes.stdin.writeln(`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`);
        pipes.stdin.writeln(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"mech_get_topology","arguments":{}}}`);
        pipes.stdin.writeln(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"mech_approve_proposal","arguments":{"proposal_id":"x"}}}`);
        pipes.stdin.flush();
        pipes.stdin.close();

        string mcpStdout;
        foreach (line; pipes.stdout.byLineCopy()) {
            if (line.strip().length > 0) mcpStdout ~= line.strip() ~ "\n";
        }
        int mcpExit = wait(pipes.pid);
        assertSelfTest(mcpExit == 0, format("Suite 33.6: mech-studio-agent --mcp exited %d", mcpExit));

        auto rpcLines = mcpStdout.strip().splitLines();
        assertSelfTest(rpcLines.length == 4,
            format("Suite 33.6: expected 4 JSON-RPC responses (initialize, tools/list, 2x tools/call), got %d:\n%s",
                rpcLines.length, mcpStdout));

        auto rInit = parseJSON(rpcLines[0]);
        assertSelfTest(rInit["id"].integer == 1 && ("protocolVersion" in rInit["result"]) !is null,
            "Suite 33.6: MCP initialize response invalid");

        auto rTools = parseJSON(rpcLines[1]);
        auto toolsArr = rTools["result"]["tools"].array;
        assertSelfTest(toolsArr.length == 5,
            format("Suite 33.6: MCP tools/list must expose ONLY 5 ROLE_PROPOSER tools, got %d", toolsArr.length));
        bool[string] seenTools;
        foreach (tl; toolsArr) {
            string tname = tl["name"].str;
            seenTools[tname] = true;
            assertSelfTest(tname.toLower().indexOf("approve") < 0 && tname.toLower().indexOf("rollback") < 0 && tname.toLower().indexOf("reject") < 0,
                "Suite 33.6: forbidden admin tool leaked into MCP tools/list: " ~ tname);
        }
        foreach (reqTool; ["mech_get_topology", "mech_get_incidents", "mech_propose_changes", "mech_list_proposals", "mech_get_proposal_diff"]) {
            assertSelfTest((reqTool in seenTools) !is null, "Suite 33.6: MCP tools/list missing " ~ reqTool);
        }

        auto rCallTop = parseJSON(rpcLines[2]);
        auto topPayload = parseJSON(rCallTop["result"]["content"][0]["text"].str);
        assertSelfTest(rCallTop["id"].integer == 3 &&
            ("isError" !in rCallTop["result"] || rCallTop["result"]["isError"].type == JSONType.false_) &&
            topPayload["studio_version"].str == MECH_STUDIO_VERSION,
            "Suite 33.6: MCP tools/call mech_get_topology failed: " ~ rpcLines[2]);

        auto rCallForb = parseJSON(rpcLines[3]);
        bool forbBlocked = ("error" in rCallForb) !is null ||
            ("result" in rCallForb && "isError" in rCallForb["result"] && rCallForb["result"]["isError"].type == JSONType.true_);
        assertSelfTest(forbBlocked, "Suite 33.6: unexposed approve tool was not rejected in MCP tools/call!");
    }
}

int runSelfTestSuite() {
    ulong tStartNs = monotonicNs();
    initCoreSync();

    char[64] tmplBuf = 0;
    string tmplStr = "/tmp/mech_selftest_XXXXXX";
    tmplBuf[0 .. tmplStr.length] = tmplStr[];
    char* mkRes = mkdtemp(tmplBuf.ptr);
    assertSelfTest(mkRes !is null, "mkdtemp failed for isolated selftest workspace");
    string workDir = fromStringz(mkRes).idup;
    import std.file : getcwd, chdir;
    string prevCwd = getcwd();
    string execAssetRoot = resolveSelfTestExecRoot(prevCwd);
    chdir(workDir);
    import runtime.so_compiler : g_mech_build_dir;
    import storage.schema_migrate : g_selftest_work_dir, g_data_dir_override;
    import hmi.widget_spec : g_hmi_run_dir_override;
    string prevBuildDir   = g_mech_build_dir;
    string prevStWorkDir  = g_selftest_work_dir;
    string prevDataDirOvr = g_data_dir_override;
    string prevHmiRunOvr  = g_hmi_run_dir_override;
    g_mech_build_dir       = buildPath(workDir, "mech_build");
    g_selftest_work_dir    = workDir;
    g_data_dir_override    = workDir;
    g_hmi_run_dir_override = buildPath(workDir, "run");
    mkdirRecurse(g_mech_build_dir);
    mkdirRecurse(g_hmi_run_dir_override);
    scope(exit) {
        import scheduler : quiesceAllTaskThreads, g_task_mutex, g_tasks;
        quiesceAllTaskThreads();
        g_hmi_run_dir_override = prevHmiRunOvr;
        g_data_dir_override    = prevDataDirOvr;
        g_selftest_work_dir    = prevStWorkDir;
        g_mech_build_dir       = prevBuildDir;
        cleanupSelfTestWorkDir(workDir, prevCwd);
    }

    struct SuiteStep {
        string name;
        void delegate() run;
    }

    SuiteStep[33] steps = [
        SuiteStep("shm_slot_v2_seqlock_and_force",              { testShmSlotSeqlockAndForcedGuard(workDir); }),
        SuiteStep("native_so_sigfpe_trap_and_fenv",             { testNativeSoSigfpeTrapAndFenv(workDir); }),
        SuiteStep("cooperative_watchdog_abort",                 { testCooperativeWatchdogAbort(); }),
        SuiteStep("auth_rbac_and_hmi_writability",              { testAuthRbacAndHmiWritabilityMatrix(workDir); }),
        SuiteStep("sqlite_backup_and_blackbox_wrap",            { testSqliteBackupAndBlackboxWrap(workDir); }),
        SuiteStep("job_queue_and_shm_auto_advance",             { testJobQueueAndShmAutoAdvance(workDir); }),
        SuiteStep("mech_mini_udp_discovery_adopt_and_watchdog", { testMechMiniUdpDiscoveryAdoptAndWatchdog(workDir); }),
        SuiteStep("mechlink_v1_manifest_cycle_rpc_and_sniffer", { testMechLinkManifestCycleRpcAndSniffer(workDir); }),
        SuiteStep("wave2_snapshot_safety_scoping_and_rt",       { testWave2SnapshotSafetyScopingAndRtDecoupling(workDir); }),
        SuiteStep("wave3_security_rbac_and_egw3001_interop",    { testWave3SecurityRbacAndEgw3001Interop(workDir); }),
        SuiteStep("pre_release_xss_and_dynamic_wan_guard",      { testPreReleaseXssAndDynamicWanGuard(workDir); }),
        SuiteStep("mechlink_on_rack_axis_positioner",           { testMechLinkOnRackAxisPositioner(workDir); }),
        SuiteStep("v1_release_html_escape_and_route_guard",     { testV1ReleaseHtmlEscapeAndRouteGuard(workDir); }),
        SuiteStep("bulk_global_delete_and_device_cleanup",      { testBulkGlobalDeleteAndDeviceCleanup(workDir); }),
        SuiteStep("fhs_v12_studio_conf_and_starter_cartridge",  { testFhsStudioConfAndStarterCartridge(workDir); }),
        SuiteStep("fb_pid_and_fb_axis_ethercat_shm_integration",{ testFbPidAndFbAxisEthercatShmIntegration(workDir); }),
        SuiteStep("motion_bench_hmi_snapon_and_manual_lease",   { testMotionBenchHmiSnapOnAndManualLease(workDir, execAssetRoot); }),
        SuiteStep("ethercat_studio_cosim_50_scans_no_dup_slots",{ testEthercatStudioCosim50Scans(workDir, execAssetRoot); }),
        SuiteStep("axis_supervisor_scaling_limits_pullin_bmp",  { testAxisSupervisorScalingLimitsPullInAndBumpless(workDir); }),
        SuiteStep("axis_supervisor_busloss_fault_and_bootgen",  { testAxisSupervisorBusLossFaultAndBootGen(workDir); }),
        SuiteStep("patchbay_calc_edges_stage_and_deploy",       { testPatchbayCalcEdgesStageAndDeploy(workDir, execAssetRoot); }),
        SuiteStep("wave1_safety_cartridge_deploy_and_security", { testWave1HardeningSafetyCartridgeAndSecurity(workDir, execAssetRoot); }),
        SuiteStep("rt_lowlevel_thread_and_prio_inherit",        { testRtLowLevelThreadAndPrioInherit(workDir); }),
        SuiteStep("interlock_matrix_fsm_spotlight_and_sim_mode",{ testInterlockMatrixFsmSpotlightAndSimMode(workDir, execAssetRoot); }),
        SuiteStep("mechscope_1khz_ring_and_trigger",            { testMechScope1kHzRingAndTrigger(workDir, execAssetRoot); }),
        SuiteStep("wave2_1_audit_safety_interlocks_gearing_and_sim", { testWave21AuditSafetyInterlocksGearingAndSim(workDir, execAssetRoot); }),
        SuiteStep("wave2_2_patchbay_sheets_mechlink_nodes_and_ui_airgap", { testWave22PatchbaySheetsMechLinkNodesAndUiAirgap(workDir, execAssetRoot); }),
        SuiteStep("wave2_3_equipment_bundles_valve_axis_igx_and_sdk", { testWave23EquipmentBundlesValveAxisIgxAndSdk(workDir, execAssetRoot); }),
        SuiteStep("wave2_4_single_writer_pwm_linear_parport_comedi_and_egw_net", { testWave24SingleWriterPwmLinearParportComediAndEgwNet(workDir, execAssetRoot); }),
        SuiteStep("soak_50m_rollover_opsession_bench_and_rss",  { testSoak50mRolloverOpSessionBenchAndRss(workDir); }),
        SuiteStep("bob_exposure_least_privilege_and_manifest_rpc", { testBobExposureLeastPrivilegeAndManifestRpc(workDir); }),
        SuiteStep("magistrate_pairing_host_actions_and_schedules", { testMagistratePairingHostActionsAndAutonomousSchedules(workDir); }),
        SuiteStep("agentic_governance_robdd_shadow_and_mcp",    { testAgenticGovernanceRobddShadowAndMcp(workDir); }),
    ];

    writefln("[SELFTEST] Starting isolated Mech Studio verification in %s ...", workDir);
    stdout.flush();

    foreach (idx, ref step; steps) {
        ulong s0 = monotonicNs();
        try {
            step.run();
            double ms = cast(double)(monotonicNs() - s0) / 1_000_000.0;
            writefln("  [PASS %d/%d] %-34s (%.2f ms)", idx + 1, steps.length, step.name, ms);
            stdout.flush();
        } catch (Throwable e) {
            stderr.writefln("  [FAIL %d/%d] %s: %s", idx + 1, steps.length, step.name, e.msg);
            stderr.flush();
            return 1;
        }
    }

    double totalMs = cast(double)(monotonicNs() - tStartNs) / 1_000_000.0;
    writefln("[SELFTEST] ALL %d/%d SUITES PASSED (%.2f ms total).", steps.length, steps.length, totalMs);
    stdout.flush();
    return 0;
}
