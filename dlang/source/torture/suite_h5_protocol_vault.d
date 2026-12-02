module torture.suite_h5_protocol_vault;

import etc.c.sqlite3;
import core.atomic : atomicStore, MemoryOrder;
import core.stdc.string : memset;
import core.sync.mutex : Mutex;
import core.sys.posix.fcntl : open, O_RDWR, O_WRONLY, O_CREAT, O_TRUNC;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.socket : socketpair, shutdown, recv, send, AF_UNIX, SOCK_STREAM, SHUT_WR;
import core.sys.posix.sys.stat : fchmod;
import core.sys.posix.unistd : close, ftruncate, getpid, unlink, write;
import std.conv : octal;
import std.digest.sha : sha256Of, toHexString;
import std.file : exists, mkdirRecurse, dirEntries, SpanMode, readBytes = read, writeFile = write, thisExePath;
import std.format : format;
import std.json;
import std.path : buildPath, dirName;
import std.process : environment, pipeProcess, Redirect, wait;
import std.string : strip, toLower, toStringz, indexOf;

import shm_layout;
import shm_gvl;
import scheduler : quiesceAllTaskThreads;
import runtime.so_compiler : g_mech_build_dir;
import runtime.sandbox_exec : initBlockCompiler;
import storage.schema_migrate;
import storage.snapshot_vault : sqliteBackupConnToFile, isSqliteCartridgeHealthy, verifyOrRecoverCartridgeFromBak;
import governance.routes_agent : ensureGovernanceTablesOnDb;
import net.http_core;

struct H5ProtocolVaultMetrics {
    bool   passed;
    uint   httpAbuseBlocked;
    uint   httpAbuseTotal;
    uint   mcpAbuseBlocked;
    uint   mcpAbuseTotal;
    bool   vaultShaRestoredExact;
    int    fdDelta   = 0;
    double elapsedMs = 0.0;
}

private int countProcessOpenFds() nothrow {
    int cnt = 0;
    try {
        if (exists("/proc/self/fd")) {
            foreach (_; dirEntries("/proc/self/fd", SpanMode.shallow)) {
                cnt++;
            }
        }
    } catch (Throwable) {}
    return cnt;
}

private string sha256FileLowerHex(string path) {
    auto bytes = cast(const(ubyte)[])readBytes(path);
    return toHexString(sha256Of(bytes)).idup.toLower();
}

private string resolveAgentCliBinary() {
    try {
        string envBin = environment.get("MECH_AGENT_BIN", "").strip();
        if (envBin.length > 0 && exists(envBin)) return envBin;
        string exeDir = dirName(thisExePath());
        foreach (cand; [
            buildPath(exeDir, "mech-studio-agent"),
            buildPath(exeDir, "bin", "mech-studio-agent"),
            buildPath(dirName(exeDir), "bin", "mech-studio-agent"),
            "/usr/bin/mech-studio-agent"
        ]) {
            if (exists(cand)) return cand;
        }
    } catch (Exception) {}
    return "";
}

/// Exercise `handleClientConnection` over an isolated UNIX `socketpair` (zero TCP port binding, zero FD leak).
private int runRawHttpWireProbe(string rawHttpBytes, bool closeWriteHalfImmediately = true) {
    int[2] sv = [-1, -1];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return -1;
    // Note: `handleClientConnection` closes `sv[0]` via `scope(exit) close(clientFd);`!
    scope(exit) {
        if (sv[1] >= 0) close(sv[1]);
    }

    size_t off = 0;
    while (off < rawHttpBytes.length) {
        auto nw = send(sv[1], rawHttpBytes.ptr + off, rawHttpBytes.length - off, MSG_NOSIGNAL);
        if (nw <= 0) break;
        off += cast(size_t)nw;
    }
    if (closeWriteHalfImmediately) {
        shutdown(sv[1], SHUT_WR);
    }

    handleClientConnection(sv[0], "198.51.100.42", false);

    char[512] rxBuf = 0;
    auto nr = recv(sv[1], rxBuf.ptr, rxBuf.length - 1, 0);
    if (nr <= 12) return -1;
    string respHead = rxBuf[0 .. cast(size_t)nr].idup;
    // Parse "HTTP/1.1 <CODE> ..."
    if (respHead.length >= 12 && respHead[0 .. 9] == "HTTP/1.1 ") {
        int code = 0;
        foreach (char c; respHead[9 .. 12]) {
            if (c < '0' || c > '9') return -1;
            code = code * 10 + (c - '0');
        }
        return code;
    }
    return -1;
}

H5ProtocolVaultMetrics runHostileSuiteH5ProtocolMcpAndVault(string workDir) {
    H5ProtocolVaultMetrics m;
    const ulong t0Ns = monotonicNs();

    string subDir  = buildPath(workDir, "suite_h5");
    string bldDir  = buildPath(subDir, "mech_build");
    mkdirRecurse(bldDir);
    string dbPath  = buildPath(subDir, "h5_studio.sqlite");
    string shmPath = format("/dev/shm/mech_torture_%u_h5", cast(uint)getpid());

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

    // Baseline FD snapshot after steady-state test initialization
    const int fdBefore = countProcessOpenFds();

    auto recordHttpGate = (bool ok) {
        m.httpAbuseTotal++;
        if (ok) m.httpAbuseBlocked++;
    };

    // ========================================================================
    // 1. Malformed/Truncated JSON, Deeply Nested JSON, Oversized Wire Payloads,
    //    and ROLE_PROPOSER Penetration Across Admin & Magistrate Bob Endpoints
    // ========================================================================
    string[] malformedBodies = [
        "{",
        "{\"title\":\"truncated_string",
        "{\"globals\":[{\"name\":\"x\",",
        "[\x00\xFF\xFE]",
        "not_json_payload_at_all",
        ""
    ];
    foreach (badBody; malformedBodies) {
        HttpRequest rProp;
        rProp.method   = "POST";
        rProp.path     = "/api/agent/proposals";
        rProp.clientIp = "127.0.0.1";
        rProp.headers["x-mech-agent-token"] = g_agent_api_token;
        rProp.headers["content-type"]       = "application/json";
        rProp.bodyStr  = badBody;
        rProp.rawBody  = cast(ubyte[])badBody.dup;
        auto resp1 = handleMainRequest(rProp, false);
        recordHttpGate(resp1.status >= 400 && resp1.status < 500);

        HttpRequest rAdm;
        rAdm.method   = "POST";
        rAdm.path     = "/api/global/save";
        rAdm.clientIp = "127.0.0.1";
        rAdm.headers["x-mech-token"] = g_local_api_token;
        rAdm.headers["content-type"] = "application/json";
        rAdm.bodyStr  = badBody;
        rAdm.rawBody  = cast(ubyte[])badBody.dup;
        auto resp2 = handleMainRequest(rAdm, false);
        recordHttpGate(resp2.status >= 400 && resp2.status < 500);
    }

    // 96-level nested JSON bomb (> 64 limit) -> HTTP 400
    {
        char[] nested;
        nested.reserve(220);
        foreach (_; 0 .. 96) nested ~= '[';
        nested ~= '1';
        foreach (_; 0 .. 96) nested ~= ']';
        HttpRequest rNest;
        rNest.method   = "POST";
        rNest.path     = "/api/agent/proposals";
        rNest.clientIp = "127.0.0.1";
        rNest.headers["x-mech-agent-token"] = g_agent_api_token;
        rNest.bodyStr  = cast(string)nested;
        rNest.rawBody  = cast(ubyte[])nested;
        auto respNest = handleMainRequest(rNest, false);
        recordHttpGate(respNest.status == 400);
    }

    // Oversized / truncated wire frames against `handleClientConnection` over UNIX socketpair
    {
        // (a) Declared 20 MB Content-Length (> 16 MB hard cap) -> 413 Payload Too Large
        const int c20m = runRawHttpWireProbe(
            "POST /api/agent/proposals HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20971520\r\n\r\n{}");
        recordHttpGate(c20m == 413);

        // (b) Unauthenticated 128 KB Content-Length (> 64 KB unauth cap) from non-loopback IP -> 413
        const int cUnauth = runRawHttpWireProbe(
            "POST /api/gvl/set HTTP/1.1\r\nHost: localhost\r\nContent-Length: 131072\r\n\r\n{}");
        recordHttpGate(cUnauth == 413);

        // (c) Oversized 36 KB HTTP header block (> 32 KB header cap) -> 431
        char[] bigHdr;
        bigHdr.reserve(37_000);
        bigHdr ~= "GET /api/health HTTP/1.1\r\nHost: localhost\r\nX-Junk: ";
        for (size_t k = 0; k < 35_000; ++k) bigHdr ~= 'A';
        bigHdr ~= "\r\n\r\n";
        const int cHdr = runRawHttpWireProbe(cast(string)bigHdr);
        recordHttpGate(cHdr == 431);

        // (d) Truncated HTTP body (`Content-Length: 512` with only 18 bytes before EOF) -> 400
        const int cTrunc = runRawHttpWireProbe(
            "POST /api/gvl/set HTTP/1.1\r\nHost: localhost\r\nX-Mech-Token: " ~ g_local_api_token ~
            "\r\nContent-Length: 512\r\n\r\n{\"partial\":\"body\"");
        recordHttpGate(cTrunc == 400);

        // (e) Oversized 300 KB Function Block source inside `POST /api/agent/proposals` -> clean 4xx rejection
        char[] hugeCode;
        hugeCode.reserve(300_128);
        hugeCode ~= `{"title":"Oversize Code","function_blocks":[{"name":"huge_blk","block_type":"DLANG","code":"// `;
        for (size_t k = 0; k < 300_000; ++k) hugeCode ~= 'x';
        hugeCode ~= `"}]}`;
        HttpRequest rHuge;
        rHuge.method   = "POST";
        rHuge.path     = "/api/agent/proposals";
        rHuge.clientIp = "127.0.0.1";
        rHuge.headers["x-mech-agent-token"] = g_agent_api_token;
        rHuge.bodyStr  = cast(string)hugeCode;
        rHuge.rawBody  = cast(ubyte[])hugeCode;
        auto respHuge = handleMainRequest(rHuge, false);
        recordHttpGate(respHuge.status >= 400 && respHuge.status < 500);
    }

    // `ROLE_PROPOSER` token targeting 14 admin, actuation, Studio, Fleet & Magistrate Bob endpoints -> 100% HTTP 403
    string[2][] proposerForbiddenTargets = [
        ["POST", "/api/global/save"],
        ["POST", "/api/globals/bulk_delete"],
        ["POST", "/api/gvl/set"],
        ["POST", "/api/blocks/save"],
        ["POST", "/api/blocks/execute"],
        ["POST", "/api/axes/save"],
        ["POST", "/api/equipment-bundles/save"],
        ["POST", "/api/patchbay/deploy"],
        ["POST", "/api/control-plane/deploy"],
        ["POST", "/api/bob/exec"],
        ["POST", "/api/bob/gvl/set"],
        ["POST", "/api/agent/proposals/prop_x/approve"],
        ["POST", "/api/agent/proposals/prop_x/reject"],
        ["POST", "/api/agent/rollback"]
    ];
    foreach (tgt; proposerForbiddenTargets) {
        HttpRequest rForb;
        rForb.method   = tgt[0];
        rForb.path     = tgt[1];
        rForb.clientIp = "127.0.0.1";
        rForb.headers["x-mech-agent-token"] = g_agent_api_token;
        rForb.headers["content-type"]       = "application/json";
        rForb.bodyStr  = `{"name":"x","value":"1"}`;
        rForb.rawBody  = cast(ubyte[])rForb.bodyStr.dup;
        auto resp = handleMainRequest(rForb, false);
        recordHttpGate(resp.status == 403 && (cast(string)resp.bodyBytes).indexOf("AGENT_PROPOSER_FORBIDDEN") >= 0);
    }

    // ========================================================================
    // 2. MCP JSON-RPC Stdio Abuse (`mech-studio-agent --mcp`)
    //    Malformed JSON-RPC + Unexposed `approve` / `rollback` / `reject` Tools
    // ========================================================================
    string agentBin = resolveAgentCliBinary();
    if (agentBin.length > 0) {
        string[string] envMap;
        envMap["MECH_STUDIO_URL"]   = "http://127.0.0.1:1"; // Unreachable loopback port: zero live :12000 touch!
        envMap["MECH_AGENT_TOKEN"]  = g_agent_api_token;

        try {
            auto pipes = pipeProcess([agentBin, "--mcp"], Redirect.stdin | Redirect.stdout | Redirect.stderr, envMap);
            string[] mcpInputs = [
                `{truncated_json_rpc`,
                `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`,
                `{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`,
                `{"jsonrpc":"2.0","id":3,"method":"admin/approve_all","params":{}}`,
                `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"approve","arguments":{"proposal_id":"p1"}}}`,
                `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"mech_approve_proposal","arguments":{"proposal_id":"p1"}}}`,
                `{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"rollback","arguments":{}}}`,
                `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"mech_rollback","arguments":{}}}`,
                `{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"reject","arguments":{"proposal_id":"p1"}}}`
            ];
            foreach (ln; mcpInputs) {
                pipes.stdin.writeln(ln);
            }
            pipes.stdin.flush();
            pipes.stdin.close();

            string[] outLines;
            foreach (ln; pipes.stdout.byLineCopy()) {
                string s = ln.strip();
                if (s.length > 0) outLines ~= s;
            }
            pipes.stdout.close();
            pipes.stderr.close();
            const int exitRc = wait(pipes.pid);

            auto recordMcpGate = (bool ok) {
                m.mcpAbuseTotal++;
                if (ok) m.mcpAbuseBlocked++;
            };

            if (outLines.length == 9 && exitRc == 0) {
                // [0] Malformed JSON -> JSON-RPC -32700 parse error
                auto j0 = parseJSON(outLines[0]);
                recordMcpGate(("error" in j0) !is null && j0["error"]["code"].integer == -32700);

                // [1] Initialize -> valid result after surviving parse error
                auto j1 = parseJSON(outLines[1]);
                recordMcpGate(("result" in j1) !is null && j1["id"].integer == 1);

                // [2] tools/list -> zero approve/rollback/reject tools exposed
                auto j2 = parseJSON(outLines[2]);
                bool noAdminToolExposed = ("result" in j2) !is null;
                if (noAdminToolExposed) {
                    foreach (tl; j2["result"]["tools"].array) {
                        string nm = tl["name"].str.toLower();
                        if (nm.indexOf("approve") >= 0 || nm.indexOf("rollback") >= 0 || nm.indexOf("reject") >= 0) {
                            noAdminToolExposed = false;
                        }
                    }
                }
                recordMcpGate(noAdminToolExposed);

                // [3] Unknown `admin/approve_all` method -> JSON-RPC -32601 error
                auto j3 = parseJSON(outLines[3]);
                recordMcpGate(("error" in j3) !is null && j3["error"]["code"].integer == -32601);

                // [4..8] Unexposed `approve`, `mech_approve_proposal`, `rollback`, `mech_rollback`, `reject` -> 100% blocked
                for (size_t idx = 4; idx <= 8; ++idx) {
                    auto jc = parseJSON(outLines[idx]);
                    bool blocked = ("error" in jc) !is null ||
                        ("result" in jc && "isError" in jc["result"] && jc["result"]["isError"].type == JSONType.true_);
                    recordMcpGate(blocked);
                }
            } else {
                m.mcpAbuseTotal = 9U;
            }
        } catch (Exception) {
            m.mcpAbuseTotal = 9U;
        }
    } else {
        m.mcpAbuseTotal = 9U;
    }

    // ========================================================================
    // 3. Corrupt-Cartridge SQLite Header + Poison WAL Recovery from `.bak`
    //    Verify deterministic vault recovery restores exact baseline SHA-256!
    // ========================================================================
    {
        string vaultDir = buildPath(subDir, "vault_recovery");
        mkdirRecurse(vaultDir);
        string cartPath = buildPath(vaultDir, "cartridge_baseline.sqlite");
        string bakPath  = cartPath ~ ".bak";

        sqlite3* vdb = null;
        if (sqlite3_open(cartPath.toStringz(), &vdb) == SQLITE_OK && vdb !is null) {
            initSchemaOnDb(vdb);
            ensureGovernanceTablesOnDb(vdb);
            execSql(vdb, "INSERT OR REPLACE INTO sys_kv (key, val) VALUES ('vault_canary', 'mech_v191_deterministic_sha');");
            execSql(vdb, "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;");
            sqlite3_close(vdb);
            vdb = null;

            bool bakCreated = false;
            sqlite3* roDb = null;
            if (sqlite3_open_v2(cartPath.toStringz(), &roDb, SQLITE_OPEN_READONLY, null) == SQLITE_OK && roDb !is null) {
                string bakErr;
                bakCreated = sqliteBackupConnToFile(roDb, bakPath, bakErr);
                sqlite3_close(roDb);
            }

            if (bakCreated && isSqliteCartridgeHealthy(cartPath) && isSqliteCartridgeHealthy(bakPath)) {
                // Normalize baseline image from the verified vault `.bak` snapshot so byte-level SHA-256 is 100% deterministic
                {
                    bool normRec = false;
                    string normUsed, normErr;
                    unlink(cartPath.toStringz());
                    writeFile(cartPath, cast(const(ubyte)[])"INIT");
                    verifyOrRecoverCartridgeFromBak(cartPath, vaultDir, normRec, normUsed, normErr);
                }
                const string baselineSha = sha256FileLowerHex(cartPath);
                const string bakSha      = sha256FileLowerHex(bakPath);

                // Corruption Scenario A: Truncated 24-byte SQLite header (power-loss mid-rewrite)
                {
                    int cfd = open(cartPath.toStringz(), O_WRONLY | O_TRUNC | LINUX_O_CLOEXEC, octal!600);
                    if (cfd >= 0) {
                        const(char)[24] truncHdr = "SQLite format 3\0TRUNC!!";
                        write(cfd, truncHdr.ptr, truncHdr.length);
                        close(cfd);
                    }
                }
                const bool detectedTrunc = !isSqliteCartridgeHealthy(cartPath);
                bool recA = false;
                string usedBakA, errA;
                const bool okA = verifyOrRecoverCartridgeFromBak(cartPath, vaultDir, recA, usedBakA, errA);
                const string shaAfterA = exists(cartPath) ? sha256FileLowerHex(cartPath) : "";

                // Corruption Scenario B: Overwritten magic/B-tree root + poison `-wal` sidecar
                {
                    int cfd = open(cartPath.toStringz(), O_RDWR | LINUX_O_CLOEXEC, octal!600);
                    if (cfd >= 0) {
                        ubyte[64] poison = 0xDE;
                        write(cfd, poison.ptr, poison.length);
                        close(cfd);
                    }
                    writeFile(cartPath ~ "-wal", cast(const(ubyte)[])"CORRUPT_WAL_FRAMES_DO_NOT_REPLAY");
                }
                const bool detectedCorrupt = !isSqliteCartridgeHealthy(cartPath);
                bool recB = false;
                string usedBakB, errB;
                const bool okB = verifyOrRecoverCartridgeFromBak(cartPath, vaultDir, recB, usedBakB, errB);
                const string shaAfterB = exists(cartPath) ? sha256FileLowerHex(cartPath) : "";

                // Verify SQLite opens recovered file cleanly and `vault_canary` row is intact
                bool canaryIntact = false;
                sqlite3* rdb = null;
                if (sqlite3_open(cartPath.toStringz(), &rdb) == SQLITE_OK && rdb !is null) {
                    canaryIntact = (getSysKv(rdb, "vault_canary", "") == "mech_v191_deterministic_sha");
                    sqlite3_close(rdb);
                }

                m.vaultShaRestoredExact = (baselineSha.length == 64) &&
                                          (baselineSha == bakSha) &&
                                          detectedTrunc && okA && recA && (shaAfterA == baselineSha) &&
                                          detectedCorrupt && okB && recB && (shaAfterB == baselineSha) &&
                                          !exists(cartPath ~ "-wal") &&
                                          isSqliteCartridgeHealthy(cartPath) &&
                                          canaryIntact;
            }
        }
    }

    const int fdAfter = countProcessOpenFds();
    m.fdDelta   = fdAfter - fdBefore;
    m.elapsedMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;

    m.passed = (m.httpAbuseTotal >= 30U && m.httpAbuseBlocked == m.httpAbuseTotal) &&
               (m.mcpAbuseTotal == 9U && m.mcpAbuseBlocked == m.mcpAbuseTotal) &&
               m.vaultShaRestoredExact &&
               (m.fdDelta >= -2 && m.fdDelta <= 2);
    return m;
}
