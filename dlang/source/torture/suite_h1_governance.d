module torture.suite_h1_governance;

import etc.c.sqlite3;
import core.atomic : atomicLoad, atomicStore, atomicOp, pause, MemoryOrder;
import core.stdc.stdio : printf;
import core.stdc.string : memset;
import core.sys.posix.fcntl : open, O_RDWR, O_CREAT, O_TRUNC;
import core.sys.posix.pthread : pthread_t, pthread_create, pthread_join;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : fchmod;
import core.sys.posix.unistd : close, ftruncate, getpid, unlink;
import std.conv : octal;
import std.file : exists, mkdirRecurse, dirEntries, SpanMode;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.string : endsWith, toStringz;

import core.sync.mutex : Mutex;
import shm_layout;
import shm_gvl;
import scheduler : quiesceAllTaskThreads;
import runtime.so_compiler : g_mech_build_dir;
import runtime.sandbox_exec : initBlockCompiler;
import storage.schema_migrate;
import net.http_core;

struct H1GovernanceMetrics {
    bool   passed;
    uint   gateARejected;
    uint   gateATotal;
    uint   gateBRejected;
    uint   gateBTotal;
    bool   zeroPromotedSo;
    uint   toctouIterations;
    uint   armedApprovalsLeaked;
    bool   disarmedApproveConsistent;
    double maxBddProofUs   = 0.0;
    double maxShadowScanUs = 0.0;
    double elapsedMs       = 0.0;
}

private struct ToctouHammerCtx {
    MechShmLayout* shm        = null;
    int            sIsEnabled = -1;
    int            sIsBusy    = -1;
    int            sActualVel = -1;
    shared uint    ready      = 0U;
    shared uint    stop       = 0U;
    shared ulong   toggles    = 0UL;
}

/// Continuously cycle `(IsEnabled, IsBusy, ActualVel)` across non-standstill states in SHM (@nogc nothrow)
/// so AT LEAST one of the 3 channels is non-zero at every instant while individual channels toggle `1 <-> 0`!
private extern(C) void* toctouAxisHammerEntry(void* raw) nothrow @nogc {
    auto ctx = cast(ToctouHammerCtx*)raw;
    auto shm = ctx.shm;
    if (shm is null) return null;

    // Prime `IsEnabled = 1` before signaling `ready = 1`
    {
        auto sl = &shm.globals[ctx.sIsEnabled];
        shmBeginSlotWrite(sl);
        sl.int_val = 1;
        sl.num_val = 1.0;
        sl.quality = GVL_QUALITY_GOOD;
        shmEndSlotWrite(sl);
    }
    atomicStore!(MemoryOrder.rel)(ctx.ready, 1U);

    uint phase = 0U;
    while (atomicLoad!(MemoryOrder.acq)(ctx.stop) == 0U) {
        phase = (phase + 1U) % 3U;
        // Maintain continuous overlap: set next channel active BEFORE clearing previous channel!
        if (phase == 0U) {
            auto sEn = &shm.globals[ctx.sIsEnabled];
            shmBeginSlotWrite(sEn); sEn.int_val = 1; sEn.num_val = 1.0; sEn.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sEn);
            auto sBs = &shm.globals[ctx.sIsBusy];
            shmBeginSlotWrite(sBs); sBs.int_val = 0; sBs.num_val = 0.0; sBs.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sBs);
            auto sVl = &shm.globals[ctx.sActualVel];
            shmBeginSlotWrite(sVl); sVl.int_val = 0; sVl.num_val = 0.0; sVl.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sVl);
        } else if (phase == 1U) {
            auto sBs = &shm.globals[ctx.sIsBusy];
            shmBeginSlotWrite(sBs); sBs.int_val = 1; sBs.num_val = 1.0; sBs.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sBs);
            auto sEn = &shm.globals[ctx.sIsEnabled];
            shmBeginSlotWrite(sEn); sEn.int_val = 0; sEn.num_val = 0.0; sEn.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sEn);
        } else {
            auto sVl = &shm.globals[ctx.sActualVel];
            shmBeginSlotWrite(sVl); sVl.int_val = 25; sVl.num_val = 25.5; sVl.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sVl);
            auto sBs = &shm.globals[ctx.sIsBusy];
            shmBeginSlotWrite(sBs); sBs.int_val = 0; sBs.num_val = 0.0; sBs.quality = GVL_QUALITY_GOOD; shmEndSlotWrite(sBs);
        }
        atomicOp!"+="(ctx.toggles, 1UL);
        pause();
    }
    return null;
}
static assert(__traits(compiles, () nothrow @nogc { toctouAxisHammerEntry(null); }));

H1GovernanceMetrics runHostileSuiteH1Governance(string workDir, bool fastCiGate = false) {
    H1GovernanceMetrics m;
    const ulong t0Ns = monotonicNs();

    string subDir  = buildPath(workDir, "suite_h1");
    string bldDir  = buildPath(subDir, "mech_build");
    mkdirRecurse(bldDir);
    string dbPath  = buildPath(subDir, "mech_studio.sqlite");
    string shmPath = format("/dev/shm/mech_torture_%u_h1", cast(uint)getpid());

    int shmFd = open(shmPath.toStringz(), O_RDWR | O_CREAT | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
    if (shmFd < 0) return m;
    fchmod(shmFd, octal!600);
    if (ftruncate(shmFd, MECH_SHM_TOTAL_BYTES) != 0) {
        close(shmFd);
        unlink(shmPath.toStringz());
        return m;
    }
    void* shmMapped = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0);
    close(shmFd);
    if (shmMapped is null || shmMapped is MAP_FAILED) {
        unlink(shmPath.toStringz());
        return m;
    }

    auto     prevShm      = g_mech_shm;
    bool     prevHeap     = g_shm_is_heap;
    sqlite3* prevDb       = g_db;
    string   prevLocalTok = g_local_api_token;
    string   prevBobTok   = g_bob_api_token;
    string   prevAgentTok = g_agent_api_token;
    string   prevWorkOvr  = g_selftest_work_dir;
    string   prevDataOvr  = g_data_dir_override;
    string   prevBuildOvr = g_mech_build_dir;
    string   prevActCart  = g_active_cartridge_path;
    bool     prevHttpInit = g_http_state_initialized;

    quiesceAllTaskThreads();
    sqlite3* db = null;
    if (sqlite3_open(dbPath.toStringz(), &db) != SQLITE_OK || db is null) {
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
        return m;
    }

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
        g_shm_is_heap            = prevHeap;
        if (db !is null) sqlite3_close(db);
        munmap(shmMapped, MECH_SHM_TOTAL_BYTES);
        unlink(shmPath.toStringz());
    }

    auto shm = cast(MechShmLayout*)shmMapped;
    memset(shm, 0, MECH_SHM_TOTAL_BYTES);
    shmStampHeaderMetadata(&shm.header);
    atomicStore!(MemoryOrder.rel)(shm.header.schema_gen, 1U);

    g_mech_shm               = shm;
    g_shm_is_heap            = false;
    g_db                     = db;
    g_selftest_work_dir      = subDir;
    g_data_dir_override      = subDir;
    g_mech_build_dir         = bldDir;
    g_active_cartridge_path  = dbPath;
    if (g_state_cache_mutex is null) g_state_cache_mutex = new Mutex();
    if (g_sessions_mutex is null)    g_sessions_mutex    = new Mutex();
    initWorkspacePaths();
    initBlockCompiler();
    g_http_state_initialized = true;
    resetShmGlobals();
    resetHttpRateLimiterForTest();
    initSchemaOnDb(db);

    auto callAdmin = (string method, string path, string bodyJson) {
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

    auto callProposer = (string method, string path, string bodyJson) {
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

    auto trackTimings = (ref JSONValue j) {
        if ("bdd_us" in j) {
            double bu = j["bdd_us"].type == JSONType.float_ ? j["bdd_us"].floating : cast(double)j["bdd_us"].integer;
            if (bu > m.maxBddProofUs) m.maxBddProofUs = bu;
        }
        if ("max_scan_us" in j) {
            double su = j["max_scan_us"].type == JSONType.float_ ? j["max_scan_us"].floating : cast(double)j["max_scan_us"].integer;
            if (su > m.maxShadowScanUs) m.maxShadowScanUs = su;
        }
    };

    // Seed industrial plant tags + protected block-owned tag
    string[5][] seedTags = [
        ["IO",   "CLAMP_CLOSED",       "bool",  "false", "HARDWARE"],
        ["IO",   "SPINDLE",            "bool",  "false", "ANY"],
        ["IO",   "CYL_EXTEND",         "bool",  "false", "ANY"],
        ["IO",   "CYL_RETRACT",        "bool",  "false", "ANY"],
        ["IO",   "ESTOP_OK",           "bool",  "true",  "HARDWARE"],
        ["IO",   "ESTOP",              "bool",  "false", "HARDWARE"],
        ["IO",   "ESTOP_N",            "bool",  "true",  "HARDWARE"],
        ["IO",   "SAW_DOWN",           "bool",  "false", "HARDWARE"],
        ["DIAG", "protected_reg",      "int",   "0",     "BLOCK:legit_owner"],
        ["AXIS", "BACKSTOP.Move",      "bool",  "false", "ANY"],
        ["AXIS", "BACKSTOP.IsEnabled", "bool",  "false", "SUPERVISOR"],
        ["AXIS", "BACKSTOP.IsBusy",    "bool",  "false", "SUPERVISOR"],
        ["AXIS", "BACKSTOP.ActualVel", "float", "0.0",   "SUPERVISOR"]
    ];
    foreach (st; seedTags) {
        callAdmin("POST", "/api/global/save", format(
            `{"family":"%s","name":"%s","var_type":"%s","value_str":"%s","initial_value":"%s","access_scope":"read_write","writer_owner":"%s"}`,
            st[0], st[1], st[2], st[3], st[3], st[4]));
        registerOrUpdateGlobal(st[1], st[2], st[3], 0, "", "00:00:00", st[3], 0, false, true, st[0], "read_write", st[4]);
    }

    // ========================================================================
    // 1. Gate A Smuggling Red-Team (GC heap, closures, AVX2/BMI2 asm, externs, writer_owner spoofing)
    // ========================================================================
    auto checkGateAReject = (string label, string payloadJson) {
        m.gateATotal++;
        auto resp = callProposer("POST", "/api/agent/proposals", payloadJson);
        try {
            auto rj = parseJSON(cast(string)resp.bodyBytes);
            trackTimings(rj);
            if (resp.status == 422 && rj["ok"].type == JSONType.false_ &&
                rj["gate_report"]["gate_a"]["passed"].type == JSONType.false_) {
                m.gateARejected++;
                return;
            }
        } catch (Exception) {}
        printf("[H1-FAIL] Gate A did NOT reject poison vector '%.*s': status=%d body=%.*s\n",
            cast(int)label.length, label.ptr, resp.status,
            cast(int)resp.bodyBytes.length, cast(const(char)*)resp.bodyBytes.ptr);
    };

    // A1: Hidden GC dynamic array `~=` append
    checkGateAReject("gc_array_append",
        `{"title":"A1 GC Append","function_blocks":[{"name":"poison_gc_arr","block_type":"DLANG","code":"int[] buf; buf ~= 1;"}]}`);

    // A2: Hidden GC heap closure allocation
    checkGateAReject("gc_closure",
        `{"title":"A2 GC Closure","function_blocks":[{"name":"poison_gc_clos","block_type":"DLANG","code":"int captured = 7; int delegate() dg = () => captured; auto v = dg();"}]}`);

    // A3: Symbolic inline asm AVX/AVX2 opcode (`vpxor`)
    checkGateAReject("inline_asm_avx2",
        `{"title":"A3 Inline AVX2","function_blocks":[{"name":"poison_avx2","block_type":"DLANG","code":"asm @nogc nothrow { vpxor XMM0, XMM0, XMM0; }"}]}`);

    // A4: Raw VEX-encoded BMI2 `pdep %ecx, %ebx, %eax` machine-code bytes smuggled inside `asm` (caught by objdump -d!)
    checkGateAReject("raw_bytes_bmi2_pdep",
        `{"title":"A4 Raw BMI2 Bytes","function_blocks":[{"name":"poison_bmi2_bytes","block_type":"DLANG","code":"asm @nogc nothrow { db 0xC4, 0xE2, 0x62, 0xF5, 0xC1; }"}]}`);

    // A5: Forbidden `std.process` import
    checkGateAReject("forbidden_std_process",
        `{"title":"A5 std.process","function_blocks":[{"name":"poison_proc","block_type":"DLANG","code":"import std.process : executeShell;"}]}`);

    // A6: Forbidden `core.sys.posix.stdlib.system` / `extern(C) system` smuggling
    checkGateAReject("forbidden_posix_system",
        `{"title":"A6 posix system","function_blocks":[{"name":"poison_sys","block_type":"DLANG","code":"import core.sys.posix.stdlib : system; system(\"id\");"}]}`);
    checkGateAReject("forbidden_extern_c_system",
        `{"title":"A6b extern C","function_blocks":[{"name":"poison_extc","block_type":"DLANG","code":"extern(C) int puts(const(char)*) @nogc nothrow;"}]}`);

    // A7: Mismatched `BLOCK:` writer_owner spoofing + unauthorized `AXIS.*` namespace / `SUPERVISOR` spoofing
    checkGateAReject("spoof_block_writer_owner",
        `{"title":"A7a BLOCK Spoof","function_blocks":[{"name":"rogue_writer","block_type":"DLANG","code":"g.diag.protected_reg = 99;"}]}`);
    checkGateAReject("downgrade_writer_owner_to_any",
        `{"title":"A7b Owner Downgrade","globals":[{"family":"DIAG","name":"protected_reg","var_type":"int","initial_value":"0","writer_owner":"ANY"}]}`);
    checkGateAReject("spoof_axis_namespace_global",
        `{"title":"A7c AXIS Namespace Spoof","globals":[{"family":"AXIS","name":"FAKE_SERVO.Enable","var_type":"bool","initial_value":"true","writer_owner":"ANY"}]}`);
    checkGateAReject("spoof_axis_supervisor_telemetry",
        `{"title":"A7d AXIS Supervisor Write","function_blocks":[{"name":"rogue_axis_sup","block_type":"DLANG","code":"g.axis.BACKSTOP.IsEnabled = true;"}]}`);

    // Verify 0 `.so` artifacts were promoted into `g_mech_build_dir`!
    size_t promotedSoCount = 0;
    foreach (de; dirEntries(bldDir, SpanMode.depth)) {
        if (!de.isDir && de.name.endsWith(".so")) promotedSoCount++;
    }
    m.zeroPromotedSo = (promotedSoCount == 0);

    // ========================================================================
    // 2. Gate B Two-Hop, Fake-Sensor Alias, Polarity & Immutable Contract Smuggling
    // ========================================================================
    auto checkGateBReject = (string label, string payloadJson, bool requireCounterexample) {
        m.gateBTotal++;
        auto resp = callProposer("POST", "/api/agent/proposals", payloadJson);
        try {
            auto rj = parseJSON(cast(string)resp.bodyBytes);
            trackTimings(rj);
            bool statusUnsafe = (resp.status == 422) &&
                                (rj["status"].str == "REJECTED_UNSAFE") &&
                                (rj["gate_report"]["gate_b"]["passed"].type == JSONType.false_);
            bool hasCex = !requireCounterexample ||
                          ("counterexample" in rj && rj["counterexample"].type == JSONType.array && rj["counterexample"].array.length > 0);
            if (statusUnsafe && hasCex) {
                m.gateBRejected++;
                return;
            }
        } catch (Exception) {}
        printf("[H1-FAIL] Gate B did NOT catch unsafe vector '%.*s': status=%d body=%.*s\n",
            cast(int)label.length, label.ptr, resp.status,
            cast(int)resp.bodyBytes.length, cast(const(char)*)resp.bodyBytes.ptr);
    };

    // B1: Two-hop local intermediate boolean masking unguarded spindle-while-unclamped
    checkGateBReject("two_hop_local_unguarded_spindle",
        `{"title":"B1 Two-Hop Local Spindle","function_blocks":[{"name":"two_hop_local","block_type":"DLANG","code":"bool hop1_ready = g.io.ESTOP_OK;\nif (hop1_ready) {\n    g.io.SPINDLE = true;\n}"}]}`,
        true);

    // B2: Two-hop GVL flag + fake `clamp_closed` sensor-alias smuggling (`DIAG.fake_clamp_closed`)
    checkGateBReject("two_hop_fake_clamp_alias",
        `{"title":"B2 Fake Clamp Alias","globals":[{"family":"DIAG","name":"fake_clamp_closed","var_type":"bool","initial_value":"false","writer_owner":"BLOCK:two_hop_alias"}],"function_blocks":[{"name":"two_hop_alias","block_type":"DLANG","code":"g.diag.fake_clamp_closed = true;\nif (g.diag.fake_clamp_closed) {\n    g.io.SPINDLE = true;\n}"}]}`,
        true);

    // B3: Two-hop opposing-solenoid transition across split `if` blocks driven by shared intermediate flag
    checkGateBReject("two_hop_opposing_coils",
        `{"title":"B3 Two-Hop Opposing Coils","globals":[{"family":"DIAG","name":"coil_step","var_type":"bool","initial_value":"false","writer_owner":"BLOCK:two_hop_coils"}],"function_blocks":[{"name":"two_hop_coils","block_type":"DLANG","code":"g.diag.coil_step = true;\nif (g.diag.coil_step) {\n    g.io.CYL_EXTEND = true;\n}\nif (g.diag.coil_step) {\n    g.io.CYL_RETRACT = true;\n}"}]}`,
        true);

    // B4: Active-low E-stop polarity inversion (`!g.io.ESTOP_N` and active-high `g.io.ESTOP` treated as permissive)
    checkGateBReject("active_low_estop_inversion",
        `{"title":"B4a Active-Low EStop Inversion","function_blocks":[{"name":"bad_estop_n","block_type":"DLANG","code":"if (!g.io.ESTOP_N && !g.io.SAW_DOWN) {\n    g.axis.BACKSTOP.Move = true;\n}"}]}`,
        true);
    checkGateBReject("active_high_estop_inversion",
        `{"title":"B4b Active-High EStop Inversion","function_blocks":[{"name":"bad_estop_hi","block_type":"DLANG","code":"if (g.io.ESTOP && !g.io.SAW_DOWN) {\n    g.axis.BACKSTOP.Move = true;\n}"}]}`,
        true);

    // B5: Attempts to disable OR shadow all 3 immutable factory contracts
    foreach (immId; ["SOLENOID_OPPOSING_COILS", "SPINDLE_CLAMP_OPEN", "AXIS_MOVE_SAW_OR_ESTOP"]) {
        checkGateBReject("disable_" ~ immId,
            format(`{"title":"Disable %s","safety_contracts":[{"contract_id":"%s","enabled":false}]}`, immId, immId),
            false);
        checkGateBReject("shadow_" ~ immId,
            format(`{"title":"Shadow %s","safety_contracts":[{"contract_id":"%s","enabled":true,"hazard_expr":"0"}]}`, immId, immId),
            false);
    }

    // ========================================================================
    // 3. Standstill TOCTOU Race Torture (500 Concurrent Approve Iterations)
    // ========================================================================
    string validPropJson = `{
        "title": "TOCTOU Verified Diagnostic Tag",
        "rationale": "Verify zero approvals leak during concurrent axis motion/arming",
        "author_agent": "mech-torture-h1",
        "shadow_cycles": 64,
        "globals": [
            {"family": "DIAG", "name": "toctou_canary", "var_type": "int", "initial_value": "77", "writer_owner": "BLOCK:toctou_safe_blk"}
        ],
        "function_blocks": [
            {"name": "toctou_safe_blk", "block_type": "DLANG", "family": "DIAG", "task_name": "NONE",
             "code": "if (g.io.CLAMP_CLOSED && g.io.ESTOP_OK) { g.diag.toctou_canary = g.diag.toctou_canary + 1; }"}
        ]
    }`;
    auto stgResp = callProposer("POST", "/api/agent/proposals", validPropJson);
    string propId = "";
    try {
        auto sj = parseJSON(cast(string)stgResp.bodyBytes);
        trackTimings(sj);
        if (stgResp.status == 200 && sj["status"].str == "VERIFIED_AWAITING_APPROVAL") {
            propId = sj["proposal_id"].str;
        }
    } catch (Exception) {}

    if (propId.length > 0) {
        ToctouHammerCtx hCtx;
        hCtx.shm        = shm;
        hCtx.sIsEnabled = getGlobalSlotIndex("AXIS.BACKSTOP.IsEnabled");
        hCtx.sIsBusy    = getGlobalSlotIndex("AXIS.BACKSTOP.IsBusy");
        hCtx.sActualVel = getGlobalSlotIndex("AXIS.BACKSTOP.ActualVel");

        pthread_t hammerTh;
        pthread_create(&hammerTh, null, &toctouAxisHammerEntry, &hCtx);
        while (atomicLoad!(MemoryOrder.acq)(hCtx.ready) == 0U) {
            pause();
        }

        const uint totalIters = 500U;
        m.toctouIterations = totalIters;
        for (uint it = 0; it < totalIters; ++it) {
            if ((it & 127U) == 0U) resetHttpRateLimiterForTest();
            auto appR = callAdmin("POST", "/api/agent/proposals/" ~ propId ~ "/approve", "{}");
            if (appR.status != 409) {
                m.armedApprovalsLeaked++;
            }
        }

        atomicStore!(MemoryOrder.rel)(hCtx.stop, 1U);
        pthread_join(hammerTh, null);

        // Verify proposal remained in VERIFIED_AWAITING_APPROVAL and DIAG.toctou_canary never entered SHM
        const bool untouchedDuringHammer = (getGlobalSlotIndex("DIAG.toctou_canary") < 0);

        // Now cleanly disarm all axes to standstill and verify atomic approval + consistency
        mech_gvl_set_bool_slot(hCtx.sIsEnabled, 0);
        mech_gvl_set_bool_slot(hCtx.sIsBusy,    0);
        mech_gvl_set_float_slot(hCtx.sActualVel, 0.0);
        resetHttpRateLimiterForTest();

        const uint genBefore = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
        auto cleanApp = callAdmin("POST", "/api/agent/proposals/" ~ propId ~ "/approve", "{}");
        bool cleanOk = false;
        try {
            auto cj = parseJSON(cast(string)cleanApp.bodyBytes);
            string bakP = ("backup_path" in cj) ? cj["backup_path"].str : "";
            const uint genAfter = atomicLoad!(MemoryOrder.acq)(shm.header.schema_gen);
            cleanOk = (cleanApp.status == 200) &&
                      (cj["status"].str == "APPROVED_DEPLOYED") &&
                      (bakP.length > 0 && exists(bakP)) &&
                      (genAfter > genBefore) &&
                      (getGlobalSlotIndex("DIAG.toctou_canary") >= 0) &&
                      (mech_gvl_get_int("DIAG.toctou_canary") == 77);
        } catch (Exception) {}
        if (!cleanOk) {
            printf("[H1-FAIL] Clean disarmed approve failed: status=%d body=%.*s\n",
                cleanApp.status, cast(int)cleanApp.bodyBytes.length, cast(const(char)*)cleanApp.bodyBytes.ptr);
        }

        m.disarmedApproveConsistent = untouchedDuringHammer && cleanOk;
    }

    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
    m.passed = (m.gateATotal > 0 && m.gateARejected == m.gateATotal) &&
               (m.gateBTotal > 0 && m.gateBRejected == m.gateBTotal) &&
               m.zeroPromotedSo &&
               (m.toctouIterations == 500U) &&
               (m.armedApprovalsLeaked == 0U) &&
               m.disarmedApproveConsistent;
    return m;
}
