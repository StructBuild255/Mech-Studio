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
import db;
import webapp_hmi : g_hmi_cfg, g_hmi_mutex;
import http_server;
import runtime.sandbox_exec : WatchdogTimeoutError, mech_watchdog_poll, mech_check_watchdog,
    mechBlockFaultSignalHandler, installBlockFaultSignalHandlers, __sigsetjmp;
import runtime.blackbox;
import runtime.job_queue;
import hal_io;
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
            format("ML_OP_CYCLE_OUT blacked out while rpc_in_flight was active (only %llu frames sent)!", cycSentDuringRpc));
        MechLinkDiagSnapshot duringRpcDiag;
        assertSelfTest(getMechLinkDiagnosticsByAlias("p1am_rack", duringRpcDiag) &&
            duringRpcDiag.watchdog_state == "ACTIVE_LEASE" &&
            duringRpcDiag.timeout_count == 0,
            format("Expected ACTIVE_LEASE and 0 timeouts after 320ms in-flight RPC, got state=%s timeouts=%llu",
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
    import net.routes_fleet : exportFleetSnapshotJson, deployFleetSnapshotJson, computeCartridgeSha256;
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
        Thread.sleep(dur!"msecs"(8));
        uint tx0 = atomicLoad(cycleOutRxCount);
        mechLinkCyclicScan();
        mechLinkCyclicScan();
        for (int d = 0; d < 25 && atomicLoad(cycleOutRxCount) < tx0 + 1; d++) {
            drainSharedUdpSocketOnce(2);
            Thread.sleep(dur!"msecs"(1));
        }
        Thread.sleep(dur!"msecs"(2));
        drainSharedUdpSocketOnce(1);
        assertSelfTest(atomicLoad(cycleOutRxCount) == tx0 + 1,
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
    import scheduler : quiesceAllTaskThreads;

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
    import scheduler : quiesceAllTaskThreads;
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
    chdir(workDir);
    import runtime.so_compiler : g_mech_build_dir;
    import storage.schema_migrate : g_selftest_work_dir;
    string prevBuildDir = g_mech_build_dir;
    string prevStWorkDir = g_selftest_work_dir;
    g_mech_build_dir = buildPath(workDir, "mech_build");
    g_selftest_work_dir = workDir;
    mkdirRecurse(g_mech_build_dir);
    scope(exit) {
        g_selftest_work_dir = prevStWorkDir;
        g_mech_build_dir = prevBuildDir;
        cleanupSelfTestWorkDir(workDir, prevCwd);
    }

    struct SuiteStep {
        string name;
        void delegate() run;
    }

    SuiteStep[13] steps = [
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
