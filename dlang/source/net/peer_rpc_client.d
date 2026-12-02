module net.peer_rpc_client;

import core.sys.posix.dlfcn;
import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC, F_GETFL, F_SETFL, O_NONBLOCK;
static import core.sys.posix.unistd;
import core.sys.posix.unistd : posixCloseFd = close;
import core.stdc.errno : errno, EINPROGRESS, EINTR, EAGAIN, EWOULDBLOCK;
import core.sync.mutex : Mutex;
import core.atomic : atomicLoad, atomicStore, atomicOp;
import core.stdc.fenv : fenv_t, fegetenv, fesetenv, feclearexcept, FE_ALL_EXCEPT;
import core.stdc.time : time_t, time;
import core.time : dur;
import core.stdc.string : strlen;
import std.string : fromStringz, toStringz, strip, toUpper, toLower, split, splitLines, startsWith, endsWith, indexOf, replace, join;
import std.conv : to;
import std.json;
import std.format : format;
import std.file : exists, mkdirRecurse, write, read, remove, dirEntries, SpanMode;
import std.process : execute, executeShell;
import std.regex : regex, matchAll;
import std.math : fabs, isNaN;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption, SocketShutdown;
import shm_gvl;
import hal.hal_core, hal.hal_mech_mini, hal.mechlink_proto, hal.hal_mechlink, hal.hal_port_sniffer, hal.hal_serial_modbus, hal.hal_can_i2c, hal.sdk_data_ml;
import control_loops;
import storage.schema_migrate : g_devices, g_devices_mutex, g_device_serial_mutex, ensureDevicesMutex, g_ai_models, g_ai_mutex, ensureAiMutex, g_families, FamilyDef, DeviceDef;
import scheduler : g_tasks, g_task_mutex, parseOwnedFamiliesList, resetTaskWatchdogForBlock;
import runtime.sandbox_exec : t_rpc_call_depth, t_block_stdout;

void resolveTargetNodeEndpoint(string targetNode, out string host, out ushort port, out string apiKey, out bool knownOffline, out ptrdiff_t matchedDevIdx) {
    host = "127.0.0.1";
    port = 12000;
    apiKey = "";
    knownOffline = false;
    matchedDevIdx = -1;
    string t = targetNode.strip();
    if (t.length == 0) return;

    // Strip scheme and path early so "http://10.77.0.50" or "10.77.0.50:12000" can match cleanly
    string cleanT = t;
    if (cleanT.startsWith("http://")) cleanT = cleanT[7 .. $];
    else if (cleanT.startsWith("https://")) cleanT = cleanT[8 .. $];
    auto slashIdx0 = cleanT.indexOf("/");
    if (slashIdx0 >= 0) cleanT = cleanT[0 .. slashIdx0];
    string cleanTLow = cleanT.strip().toLower();
    string bareHostLow = cleanTLow;
    ushort explicitPort = 0;
    auto colon0 = cleanT.indexOf(":");
    if (colon0 > 0) {
        bareHostLow = cleanT[0 .. colon0].strip().toLower();
        try {
            int ep = cleanT[colon0 + 1 .. $].strip().to!int;
            if (ep > 0 && ep <= 65535) explicitPort = cast(ushort)ep;
        } catch (Exception) {}
    }

    static bool isLikelyPeerRpcPort(int p) nothrow @nogc {
        if (p <= 0 || p > 65535) return false;
        if (p == 502 || p == 9600 || p == 19200 || p == 38400 || p == 57600 || p == 115200) return false;
        return true;
    }

    // 1. Check if targetNode matches a configured device in g_devices (prefer exact name or MECH_PEER)
    string tLow = t.toLower();
    ensureDevicesMutex();
    DeviceDef[] devSnapshot;
    synchronized (g_devices_mutex) {
        devSnapshot = g_devices.dup;
    }
    for (size_t i = 0; i < devSnapshot.length; i++) {
        string dn = devSnapshot[i].name.strip().toLower();
        string daRaw = devSnapshot[i].address.strip();
        if (daRaw.startsWith("http://")) daRaw = daRaw[7 .. $];
        else if (daRaw.startsWith("https://")) daRaw = daRaw[8 .. $];
        auto daSlash = daRaw.indexOf("/");
        if (daSlash >= 0) daRaw = daRaw[0 .. daSlash];
        string da = daRaw.toLower();
        string daHost = da;
        ushort daEmbeddedPort = 0;
        auto daColon = daRaw.indexOf(":");
        if (daColon > 0) {
            daHost = daRaw[0 .. daColon].strip().toLower();
            try {
                int dp = daRaw[daColon + 1 .. $].strip().to!int;
                if (dp > 0 && dp <= 65535) daEmbeddedPort = cast(ushort)dp;
            } catch (Exception) {}
        }
        ushort devPort = isLikelyPeerRpcPort(devSnapshot[i].port) ? cast(ushort)devSnapshot[i].port : (daEmbeddedPort > 0 ? daEmbeddedPort : 12000);
        string daPort = format("%s:%d", daHost, devPort);
        string dUuid = devSnapshot[i].node_uuid.strip().toLower();
        string dWg   = devSnapshot[i].wg_ip.strip();
        auto dWgSlash = dWg.indexOf('/');
        if (dWgSlash > 0) dWg = dWg[0 .. dWgSlash];
        string dWgLow = dWg.toLower();
        string dPhys = devSnapshot[i].physical_endpoint_ip.strip();
        string dPhysLow = dPhys.toLower();

        bool nameMatch = (dn == tLow || dn == cleanTLow || (dUuid.length > 0 && dUuid == cleanTLow));
        bool addrMatch = (da == cleanTLow || daHost == bareHostLow || daPort == cleanTLow ||
                          (dWgLow.length > 0 && dWgLow == bareHostLow) ||
                          (dPhysLow.length > 0 && dPhysLow == bareHostLow));
        if (nameMatch || addrMatch) {
            bool isPeerProto = (devSnapshot[i].protocol.strip().toUpper() == "MECH_PEER" || devSnapshot[i].sub_protocol.strip().toUpper() == "MECH_PEER");
            if (!nameMatch && !isPeerProto && matchedDevIdx >= 0) continue;
            matchedDevIdx = cast(ptrdiff_t)i;
            import storage.schema_migrate : g_wg_enabled;
            if (g_wg_enabled && dWg.length > 0) {
                t = dWg;
            } else if (dPhys.length > 0) {
                t = dPhys;
            } else if (daRaw.length > 0) {
                t = daRaw;
            }
            if (explicitPort > 0) {
                port = explicitPort;
            } else if (nameMatch || isPeerProto) {
                port = devPort;
            } else {
                port = 12000;
            }
            if (devSnapshot[i].api_token.length > 0) apiKey = devSnapshot[i].api_token;
            else if (devSnapshot[i].api_key.length > 0) apiKey = devSnapshot[i].api_key;
            if (!devSnapshot[i].online && devSnapshot[i].consec_failures >= 2 && devSnapshot[i].port == cast(int)port) {
                knownOffline = true;
            } else {
                knownOffline = false;
            }
            if (nameMatch || isPeerProto) break;
        }
    }

    // 2. Strip scheme and path if present
    if (t.startsWith("http://")) t = t[7 .. $];
    else if (t.startsWith("https://")) t = t[8 .. $];
    auto slashIdx = t.indexOf("/");
    if (slashIdx >= 0) t = t[0 .. slashIdx];

    // 3. Parse optional :port (defaults to :12000 when bare IP/hostname is provided)
    auto colonIdx = t.indexOf(":");
    if (colonIdx > 0) {
        host = t[0 .. colonIdx].strip();
        try {
            int p = t[colonIdx + 1 .. $].strip().to!int;
            if (p > 0 && p <= 65535) port = cast(ushort)p;
        } catch (Exception) {}
    } else if (t.length > 0) {
        host = t.strip();
    }
    if (explicitPort > 0) port = explicitPort;
    if (port == 0) port = 12000;

    // Fallback: if another device entry for this same host IP holds a paired token, use it
    if (apiKey.length == 0 && host.length > 0) {
        string hLow = host.toLower();
        for (size_t i = 0; i < devSnapshot.length; i++) {
            string tok = devSnapshot[i].api_token.length > 0 ? devSnapshot[i].api_token : devSnapshot[i].api_key;
            if (tok.length == 0 || tok == "dev_bypass") continue;
            string daRaw = devSnapshot[i].address.strip();
            if (daRaw.startsWith("http://")) daRaw = daRaw[7 .. $];
            else if (daRaw.startsWith("https://")) daRaw = daRaw[8 .. $];
            auto sl = daRaw.indexOf("/");
            if (sl >= 0) daRaw = daRaw[0 .. sl];
            auto cl = daRaw.indexOf(":");
            string daHost = (cl > 0 ? daRaw[0 .. cl] : daRaw).strip().toLower();
            if (daHost == hLow || devSnapshot[i].name.strip().toLower() == hLow) {
                apiKey = tok;
                break;
            }
        }
    }
}

void resolveTargetNodeEndpoint(string targetNode, out string host, out ushort port, out string apiKey) {
    bool dummyOffline;
    ptrdiff_t dummyIdx;
    resolveTargetNodeEndpoint(targetNode, host, port, apiKey, dummyOffline, dummyIdx);
}

// =========================================================================
// NODE-TO-NODE FLEET RPC TRANSPORT (peer.* / dev.*)
// -------------------------------------------------------------------------
// Audit Pass 2: The previous transport used a *blocking* std.socket connect()
// with 1.5 s SO_SNDTIMEO/SO_RCVTIMEO, so a peer.push() to an offline node
// stalled the calling Master Task thread for 1.5-3+ s on every scan (and the
// full TCP SYN retry window if SO_SNDTIMEO was not honoured).
// It is now a raw POSIX non-blocking socket with:
//   * connect() bounded by poll()  -> RPC_CONNECT_TIMEOUT_MS (200 ms)
//   * send+receive bounded by an absolute deadline (200 ms for GVL get/set,
//     1000 ms for remote block execution rpc_call)
//   * a per-endpoint circuit breaker: after any transport failure the endpoint
//     is skipped for RPC_PEER_BACKOFF_NS (5 s) and calls fail in ~1 us
//   * thread-local t_rpc_last_ok so blocks can distinguish "remote value is 0.0"
//     from "peer offline" (peer.lastOk(), peer.getFloatOr()).
// =========================================================================
import core.sys.posix.sys.socket : socket, connect, send, recv, getsockopt, setsockopt, sockaddr, socklen_t,
    AF_INET, SOCK_STREAM, SOL_SOCKET, SO_ERROR, MSG_NOSIGNAL;
import core.sys.posix.netinet.in_ : sockaddr_in, htons, IPPROTO_TCP;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.arpa.inet : inet_pton;
import core.sys.posix.netdb : addrinfo, getaddrinfo, freeaddrinfo;
import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT, POLLERR, POLLHUP;

enum int RPC_CONNECT_TIMEOUT_MS = 75;
enum int RPC_GVL_IO_TIMEOUT_MS = 80;
enum int RPC_CALL_IO_TIMEOUT_MS = 600;
enum ulong RPC_PEER_BACKOFF_NS = 5_000_000_000UL;
enum ulong RPC_DNS_CACHE_TTL_NS = 300_000_000_000UL;
enum size_t MAX_RPC_DNS_CACHE_ENTRIES = 512;
enum size_t MAX_RPC_BACKOFF_ENTRIES   = 512;

__gshared Mutex g_rpc_peer_mutex;
alias g_rpc_backoff_mutex = g_rpc_peer_mutex;
__gshared ulong[string] g_rpc_peer_down_until_ns;
alias g_peer_backoff = g_rpc_peer_down_until_ns;
struct RpcDnsCacheEntry { uint addr_be; ulong resolved_ns; }
__gshared RpcDnsCacheEntry[string] g_rpc_dns_cache;

// g_rpc_peer_mutex initialized eagerly in db.d initCoreSync() + ensureRpcPeerMutex()

Mutex ensureRpcPeerMutex() nothrow {
    try {
        if (g_rpc_peer_mutex is null) {
            synchronized {
                if (g_rpc_peer_mutex is null) g_rpc_peer_mutex = newPiMutex();
            }
        }
        return g_rpc_peer_mutex;
    } catch (Throwable) {
        return null;
    }
}

private void enforceRpcBackoffCapLocked(ulong nowNs) nothrow {
    try {
        if (g_rpc_peer_down_until_ns.length < MAX_RPC_BACKOFF_ENTRIES) return;
        string[] expired;
        foreach (k, untilNs; g_rpc_peer_down_until_ns) {
            if (nowNs >= untilNs) expired ~= k;
        }
        foreach (ek; expired) g_rpc_peer_down_until_ns.remove(ek);
        while (g_rpc_peer_down_until_ns.length >= MAX_RPC_BACKOFF_ENTRIES) {
            string oldestKey = "";
            ulong earliestNs = ulong.max;
            foreach (k, untilNs; g_rpc_peer_down_until_ns) {
                if (untilNs < earliestNs || oldestKey.length == 0) {
                    earliestNs = untilNs;
                    oldestKey = k;
                }
            }
            if (oldestKey.length == 0) break;
            g_rpc_peer_down_until_ns.remove(oldestKey);
        }
    } catch (Throwable) {}
}

private void enforceRpcDnsCacheCapLocked(ulong nowNs) nothrow {
    try {
        if (g_rpc_dns_cache.length < MAX_RPC_DNS_CACHE_ENTRIES) return;
        string[] expired;
        foreach (k, c; g_rpc_dns_cache) {
            if (nowNs >= c.resolved_ns && (nowNs - c.resolved_ns) >= RPC_DNS_CACHE_TTL_NS) expired ~= k;
        }
        foreach (ek; expired) g_rpc_dns_cache.remove(ek);
        while (g_rpc_dns_cache.length >= MAX_RPC_DNS_CACHE_ENTRIES) {
            string oldestKey = "";
            ulong oldestNs = ulong.max;
            foreach (k, c; g_rpc_dns_cache) {
                if (c.resolved_ns < oldestNs || oldestKey.length == 0) {
                    oldestNs = c.resolved_ns;
                    oldestKey = k;
                }
            }
            if (oldestKey.length == 0) break;
            g_rpc_dns_cache.remove(oldestKey);
        }
    } catch (Throwable) {}
}

// Thread-local (D module-level variables are TLS by default)
bool t_rpc_last_ok = false;

export extern(C) int mech_dev_rpc_last_ok() nothrow @nogc {
    return t_rpc_last_ok ? 1 : 0;
}

private bool rpcPeerInBackoff(string key, ulong nowNs) nothrow {
    try {
        auto mtx = ensureRpcPeerMutex();
        if (mtx is null) return false;
        synchronized (mtx) {
            if (auto p = key in g_rpc_peer_down_until_ns) {
                if (nowNs < *p) return true;
                g_rpc_peer_down_until_ns.remove(key);
            }
        }
    } catch (Throwable) {}
    return false;
}

private void rpcMarkPeerDown(string key) nothrow {
    try {
        auto mtx = ensureRpcPeerMutex();
        if (mtx is null) return;
        ulong nowNs = monotonicNs();
        synchronized (mtx) {
            if ((key in g_rpc_peer_down_until_ns) is null) enforceRpcBackoffCapLocked(nowNs);
            g_rpc_peer_down_until_ns[key] = nowNs + RPC_PEER_BACKOFF_NS;
        }
    } catch (Throwable) {}
}

private void rpcMarkPeerUp(string key) nothrow {
    try {
        auto mtx = ensureRpcPeerMutex();
        if (mtx is null) return;
        synchronized (mtx) {
            g_rpc_peer_down_until_ns.remove(key);
        }
    } catch (Throwable) {}
}

void rpcTripPeerBackoff(string key) nothrow {
    rpcMarkPeerDown(key);
}

void rpcClearAllPeerBackoffs() nothrow {
    try {
        auto mtx = ensureRpcPeerMutex();
        if (mtx is null) return;
        synchronized (mtx) {
            g_rpc_peer_down_until_ns.clear();
        }
    } catch (Throwable) {}
}

void rpcClearPeerBackoff(string key) nothrow {
    rpcMarkPeerUp(key);
}

/// Resolve an IPv4 host to network-order address. Dotted quads never touch DNS.
/// Hostnames use getaddrinfo() (blocking) but results are cached for 5 minutes.
private bool rpcResolveIpv4(string host, out uint addrBe) nothrow {
    addrBe = 0;
    try {
        string h = host.strip();
        if (h.length == 0 || h == "localhost") h = "127.0.0.1";
        uint tmp = 0;
        if (inet_pton(AF_INET, h.toStringz(), &tmp) == 1) {
            addrBe = tmp;
            return true;
        }
        ulong nowNs = monotonicNs();
        auto mtx = ensureRpcPeerMutex();
        if (mtx !is null) {
            synchronized (mtx) {
                if (auto c = h in g_rpc_dns_cache) {
                    if (nowNs - c.resolved_ns < RPC_DNS_CACHE_TTL_NS) {
                        addrBe = c.addr_be;
                        return true;
                    }
                }
            }
        }
        addrinfo hints;
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_STREAM;
        addrinfo* res = null;
        if (getaddrinfo(h.toStringz(), null, &hints, &res) != 0 || res is null) return false;
        scope(exit) freeaddrinfo(res);
        if (res.ai_addr is null) return false;
        auto sin = cast(sockaddr_in*)res.ai_addr;
        addrBe = sin.sin_addr.s_addr;
        if (mtx !is null) {
            synchronized (mtx) {
                if ((h in g_rpc_dns_cache) is null) enforceRpcDnsCacheCapLocked(nowNs);
                g_rpc_dns_cache[h] = RpcDnsCacheEntry(addrBe, nowNs);
            }
        }
        return true;
    } catch (Throwable) {
        return false;
    }
}

private int rpcRemainingMs(ulong deadlineNs) nothrow @nogc {
    ulong nowNs = monotonicNs();
    if (nowNs >= deadlineNs) return 0;
    ulong rem = (deadlineNs - nowNs) / 1_000_000UL;
    if (rem == 0) rem = 1;
    return rem > int.max ? int.max : cast(int)rem;
}

private bool isManagerRpcTarget(string host, ushort port, string apiPath) nothrow {
    try {
        if (port == 12010) return true;
        if (apiPath.startsWith("/api/manager/")) return true;
        if (apiPath == "/api/fleet/heartbeat" || apiPath == "/api/fleet/report" || apiPath == "/api/fleet/preapprove") {
            return true;
        }
        import storage.schema_migrate : g_manager_url;
        string mgrUrl = g_manager_url.strip();
        if (mgrUrl.length > 0) {
            string u = mgrUrl;
            if (u.startsWith("http://")) u = u[7 .. $];
            else if (u.startsWith("https://")) u = u[8 .. $];
            auto sl = u.indexOf("/");
            if (sl >= 0) u = u[0 .. sl];
            string mh = u;
            ushort mp = 12010;
            auto col = u.indexOf(":");
            if (col > 0) {
                mh = u[0 .. col].strip();
                try { mp = u[col + 1 .. $].strip().to!ushort; } catch (Exception) {}
            }
            if (port == mp && (mh.toLower() == host.strip().toLower() ||
                ((mh == "localhost" || mh == "127.0.0.1") && (host == "localhost" || host == "127.0.0.1")))) {
                return true;
            }
        }
    } catch (Throwable) {}
    return false;
}

/// Bounded-latency HTTP/1.1 POST. Returns the response body ("" on any failure).
/// Sets t_rpc_last_ok = true only when a complete HTTP response was received.
string performRpcHttpPost(string targetNode, string apiPath, string jsonBody,
                          int ioTimeoutMs = RPC_GVL_IO_TIMEOUT_MS,
                          int connectTimeoutMs = RPC_CONNECT_TIMEOUT_MS,
                          string overrideToken = "") {
    t_rpc_last_ok = false;
    string host;
    ushort port;
    string apiKey;
    bool knownOffline = false;
    ptrdiff_t devIdx = -1;
    resolveTargetNodeEndpoint(targetNode, host, port, apiKey, knownOffline, devIdx);
    string peerKey = format("%s:%d", host, port);
    if (knownOffline || rpcPeerInBackoff(peerKey, monotonicNs())) return "";

    void markDown() nothrow {
        rpcMarkPeerDown(peerKey);
        try {
            if (devIdx >= 0 && cast(size_t)devIdx < g_devices.length) {
                g_devices[cast(size_t)devIdx].online = false;
                g_devices[cast(size_t)devIdx].consec_failures++;
                g_devices[cast(size_t)devIdx].last_status = "OFFLINE";
            }
        } catch (Throwable) {}
    }

    ulong t0Ns = monotonicNs();
    uint addrBe;
    if (!rpcResolveIpv4(host, addrBe)) {
        markDown();
        return "";
    }

    int fd = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
    if (fd < 0) fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return "";
    scope(exit) posixCloseFd(fd);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int nodelay = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, cast(socklen_t)nodelay.sizeof);

    sockaddr_in sa;
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    sa.sin_addr.s_addr = addrBe;

    // 1. Non-blocking connect bounded by poll() (<= 75 ms fast-fail)
    if (connect(fd, cast(sockaddr*)&sa, cast(socklen_t)sa.sizeof) != 0) {
        if (errno != EINPROGRESS && errno != EINTR) {
            markDown();
            return "";
        }
        pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        int pr = poll(&pfd, 1, connectTimeoutMs > 0 ? connectTimeoutMs : RPC_CONNECT_TIMEOUT_MS);
        if (pr <= 0) {
            markDown();
            return "";
        }
        int soErr = 0;
        socklen_t errLen = cast(socklen_t)soErr.sizeof;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) != 0 || soErr != 0) {
            markDown();
            return "";
        }
    }

    ulong deadlineNs = monotonicNs() + cast(ulong)(ioTimeoutMs > 0 ? ioTimeoutMs : RPC_GVL_IO_TIMEOUT_MS) * 1_000_000UL;

    bool isMgrReq = isManagerRpcTarget(host, port, apiPath);
    string tok = overrideToken.strip().length > 0 ? overrideToken.strip() : apiKey.strip();
    if (tok == "dev_bypass") tok = "";
    if (tok.length == 0 && (isMgrReq || apiPath == "/api/devices/pair_handshake")) {
        import storage.schema_migrate : g_manager_token, g_local_api_token;
        tok = g_manager_token.strip().length > 0 ? g_manager_token.strip() : g_local_api_token;
    }
    if (tok.length == 0 && (host == "127.0.0.1" || host == "localhost")) {
        import storage.schema_migrate : g_local_api_token;
        tok = g_local_api_token;
    }
    string authHeaders = "";
    if (tok.length > 0) {
        if (isMgrReq) {
            authHeaders = format("X-Mech-Manager-Token: %s\r\n", tok);
        } else {
            static shared ulong g_rpc_nonce_seq = 0;
            import core.sys.posix.unistd : getpid;
            import net.auth_rbac : currentBobAuthEpoch, computeFleetRpcSignatureHex;
            ulong nSeq = atomicOp!"+="(g_rpc_nonce_seq, 1UL);
            string tsStr = to!string(currentBobAuthEpoch());
            string nonceStr = format("rpc-%u-%x-%x", cast(uint)getpid(), monotonicNs(), nSeq);
            string rpcSig = computeFleetRpcSignatureHex(
                tok, "POST", apiPath, tsStr, nonceStr, cast(const(ubyte)[])jsonBody
            );
            authHeaders = format(
                "X-Mech-Token: %s\r\nX-Mech-Api-Key: %s\r\nX-Mech-Rpc-Ts: %s\r\nX-Mech-Rpc-Nonce: %s\r\nX-Mech-Rpc-Hmac: %s\r\n",
                tok, tok, tsStr, nonceStr, rpcSig
            );
        }
    }

    string reqStr = format(
        "POST %s HTTP/1.1\r\nHost: %s:%d\r\nContent-Type: application/json\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n%s",
        apiPath, host, port,
        authHeaders,
        jsonBody.length, jsonBody
    );

    // 2. Send with absolute deadline
    const(ubyte)[] sendBytes = cast(const(ubyte)[])reqStr;
    size_t totalSent = 0;
    while (totalSent < sendBytes.length) {
        ptrdiff_t sent = send(fd, sendBytes.ptr + totalSent, sendBytes.length - totalSent, MSG_NOSIGNAL);
        if (sent > 0) {
            totalSent += cast(size_t)sent;
            continue;
        }
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            int rem = rpcRemainingMs(deadlineNs);
            if (rem <= 0) { markDown(); return ""; }
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            if (poll(&pfd, 1, rem) <= 0) { markDown(); return ""; }
            continue;
        }
        markDown();
        return "";
    }

    // 3. Receive with absolute deadline; stop early once Content-Length is satisfied
    ubyte[4096] buf;
    char[] respData;
    ptrdiff_t hdrEnd = -1;
    long contentLen = -1;
    bool complete = false;
    while (true) {
        ptrdiff_t n = recv(fd, buf.ptr, buf.length, 0);
        if (n > 0) {
            respData ~= cast(const(char)[])buf[0 .. n];
            if (respData.length > 262144) break;
            if (hdrEnd < 0) {
                hdrEnd = (cast(string)respData).indexOf("\r\n\r\n");
                if (hdrEnd >= 0) {
                    foreach (line; (cast(string)respData[0 .. hdrEnd]).split("\r\n")) {
                        auto c = line.indexOf(":");
                        if (c > 0 && line[0 .. c].strip().toLower() == "content-length") {
                            try { contentLen = line[c + 1 .. $].strip().to!long; } catch (Exception) {}
                        }
                    }
                }
            }
            if (hdrEnd >= 0 && contentLen >= 0 && cast(long)respData.length - (hdrEnd + 4) >= contentLen) {
                complete = true;
                break;
            }
            continue;
        }
        if (n == 0) { // orderly EOF (server uses Connection: close)
            complete = hdrEnd >= 0;
            break;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            int rem = rpcRemainingMs(deadlineNs);
            if (rem <= 0) break;
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            if (poll(&pfd, 1, rem) <= 0) break;
            continue;
        }
        break;
    }

    if (!complete) {
        markDown();
        return "";
    }
    rpcMarkPeerUp(peerKey);
    try {
        ensureDevicesMutex();
        synchronized (g_devices_mutex) {
            if (devIdx >= 0 && cast(size_t)devIdx < g_devices.length) {
                double latMs = cast(double)(monotonicNs() - t0Ns) / 1_000_000.0;
                latMs = cast(double)(cast(long)(latMs * 100.0 + 0.5)) / 100.0;
                g_devices[cast(size_t)devIdx].online = true;
                g_devices[cast(size_t)devIdx].last_seen_ms = monotonicNs() / 1_000_000UL;
                g_devices[cast(size_t)devIdx].consec_failures = 0;
                g_devices[cast(size_t)devIdx].last_latency_ms = latMs;
                g_devices[cast(size_t)devIdx].last_status = "ONLINE";
            }
        }
    } catch (Throwable) {}
    string fullResp = cast(string)respData;
    int httpStatus = 200;
    {
        auto firstNl = fullResp.indexOf("\r\n");
        string statusLine = firstNl > 0 ? fullResp[0 .. firstNl] : fullResp;
        auto parts = statusLine.split();
        if (parts.length >= 2) {
            try { httpStatus = parts[1].to!int; } catch (Exception) {}
        }
    }
    t_rpc_last_ok = (httpStatus >= 200 && httpStatus < 300);
    string bodyStr = fullResp[hdrEnd + 4 .. $];
    if (contentLen >= 0 && contentLen < cast(long)bodyStr.length) bodyStr = bodyStr[0 .. cast(size_t)contentLen];
    return bodyStr.strip();
}

/// Bounded-latency HTTP/1.1 GET. Returns the response body ("" on any failure).
string performRpcHttpGet(string targetNode, string apiPath,
                         int ioTimeoutMs = RPC_GVL_IO_TIMEOUT_MS,
                         int connectTimeoutMs = RPC_CONNECT_TIMEOUT_MS,
                         string overrideToken = "") {
    t_rpc_last_ok = false;
    string host;
    ushort port;
    string apiKey;
    bool knownOffline = false;
    ptrdiff_t devIdx = -1;
    resolveTargetNodeEndpoint(targetNode, host, port, apiKey, knownOffline, devIdx);
    if (overrideToken.strip().length > 0) apiKey = overrideToken.strip();
    string peerKey = format("%s:%d", host, port);
    if (knownOffline || rpcPeerInBackoff(peerKey, monotonicNs())) return "";

    void markDown() nothrow {
        rpcMarkPeerDown(peerKey);
    }

    uint addrBe;
    if (!rpcResolveIpv4(host, addrBe)) {
        markDown();
        return "";
    }

    int fd = socket(AF_INET, SOCK_STREAM | LINUX_SOCK_CLOEXEC, 0);
    if (fd < 0) fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return "";
    scope(exit) posixCloseFd(fd);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int nodelay = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, cast(socklen_t)nodelay.sizeof);

    sockaddr_in sa;
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    sa.sin_addr.s_addr = addrBe;

    if (connect(fd, cast(sockaddr*)&sa, cast(socklen_t)sa.sizeof) != 0) {
        if (errno != EINPROGRESS && errno != EINTR) {
            markDown();
            return "";
        }
        pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        int pr = poll(&pfd, 1, connectTimeoutMs > 0 ? connectTimeoutMs : RPC_CONNECT_TIMEOUT_MS);
        if (pr <= 0) {
            markDown();
            return "";
        }
        int soErr = 0;
        socklen_t errLen = cast(socklen_t)soErr.sizeof;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) != 0 || soErr != 0) {
            markDown();
            return "";
        }
    }

    ulong deadlineNs = monotonicNs() + cast(ulong)(ioTimeoutMs > 0 ? ioTimeoutMs : RPC_GVL_IO_TIMEOUT_MS) * 1_000_000UL;
    bool isMgrReq = isManagerRpcTarget(host, port, apiPath);
    string tok = apiKey.strip();
    if (tok == "dev_bypass") tok = "";
    if (tok.length == 0 && isMgrReq) {
        import storage.schema_migrate : g_manager_token, g_local_api_token;
        tok = g_manager_token.strip().length > 0 ? g_manager_token.strip() : g_local_api_token;
    }
    string authHeaders = "";
    if (tok.length > 0) {
        if (isMgrReq) {
            authHeaders = format("X-Mech-Manager-Token: %s\r\n", tok);
        } else {
            static shared ulong g_rpc_get_nonce_seq = 0;
            import core.sys.posix.unistd : getpid;
            import net.auth_rbac : currentBobAuthEpoch, computeFleetRpcSignatureHex;
            ulong nSeq = atomicOp!"+="(g_rpc_get_nonce_seq, 1UL);
            string tsStr = to!string(currentBobAuthEpoch());
            string nonceStr = format("rpcg-%u-%x-%x", cast(uint)getpid(), monotonicNs(), nSeq);
            string rpcSig = computeFleetRpcSignatureHex(
                tok, "GET", apiPath, tsStr, nonceStr, null
            );
            authHeaders = format(
                "X-Mech-Token: %s\r\nX-Mech-Api-Key: %s\r\nX-Mech-Rpc-Ts: %s\r\nX-Mech-Rpc-Nonce: %s\r\nX-Mech-Rpc-Hmac: %s\r\n",
                tok, tok, tsStr, nonceStr, rpcSig
            );
        }
    }

    string reqStr = format(
        "GET %s HTTP/1.1\r\nHost: %s:%d\r\n%sConnection: close\r\n\r\n",
        apiPath, host, port, authHeaders
    );

    const(ubyte)[] sendBytes = cast(const(ubyte)[])reqStr;
    size_t totalSent = 0;
    while (totalSent < sendBytes.length) {
        ptrdiff_t sent = send(fd, sendBytes.ptr + totalSent, sendBytes.length - totalSent, MSG_NOSIGNAL);
        if (sent > 0) {
            totalSent += cast(size_t)sent;
            continue;
        }
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            int rem = rpcRemainingMs(deadlineNs);
            if (rem <= 0) { markDown(); return ""; }
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            if (poll(&pfd, 1, rem) <= 0) { markDown(); return ""; }
            continue;
        }
        markDown();
        return "";
    }

    ubyte[4096] buf;
    char[] respData;
    ptrdiff_t hdrEnd = -1;
    long contentLen = -1;
    bool complete = false;
    while (true) {
        ptrdiff_t n = recv(fd, buf.ptr, buf.length, 0);
        if (n > 0) {
            respData ~= cast(const(char)[])buf[0 .. n];
            if (respData.length > 262144) break;
            if (hdrEnd < 0) {
                hdrEnd = (cast(string)respData).indexOf("\r\n\r\n");
                if (hdrEnd >= 0) {
                    foreach (line; (cast(string)respData[0 .. hdrEnd]).split("\r\n")) {
                        auto c = line.indexOf(":");
                        if (c > 0 && line[0 .. c].strip().toLower() == "content-length") {
                            try { contentLen = line[c + 1 .. $].strip().to!long; } catch (Exception) {}
                        }
                    }
                }
            }
            if (hdrEnd >= 0 && contentLen >= 0 && cast(long)respData.length - (hdrEnd + 4) >= contentLen) {
                complete = true;
                break;
            }
            continue;
        }
        if (n == 0) {
            complete = hdrEnd >= 0;
            break;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            int rem = rpcRemainingMs(deadlineNs);
            if (rem <= 0) break;
            pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            if (poll(&pfd, 1, rem) <= 0) break;
            continue;
        }
        break;
    }

    if (!complete) {
        markDown();
        return "";
    }
    rpcMarkPeerUp(peerKey);
    string fullResp = cast(string)respData;
    int httpStatus = 200;
    {
        auto firstNl = fullResp.indexOf("\r\n");
        string statusLine = firstNl > 0 ? fullResp[0 .. firstNl] : fullResp;
        auto parts = statusLine.split();
        if (parts.length >= 2) {
            try { httpStatus = parts[1].to!int; } catch (Exception) {}
        }
    }
    t_rpc_last_ok = (httpStatus >= 200 && httpStatus < 300);
    string bodyStr = fullResp[hdrEnd + 4 .. $];
    if (contentLen >= 0 && contentLen < cast(long)bodyStr.length) bodyStr = bodyStr[0 .. cast(size_t)contentLen];
    return bodyStr.strip();
}

export extern(C) const(char)* mech_dev_rpc_call(const(char)* targetNode, const(char)* blockName, const(char)* argsStr) nothrow {
    t_rpc_last_ok = false;
    if (targetNode is null || blockName is null) return "";
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string target = fromStringz(targetNode).idup;
        string bname = fromStringz(blockName).idup;
        string targs = argsStr !is null ? fromStringz(argsStr).idup : "";
        if (t_rpc_call_depth > 1) {
            return `{"ok":true,"status":"RECURSION_GUARD"}`.toStringz();
        }
        t_rpc_call_depth++;
        scope(exit) t_rpc_call_depth--;

        JSONValue reqJson = parseJSON("{}");
        reqJson["block"] = JSONValue(bname);
        reqJson["test_args"] = JSONValue(targs);
        reqJson["rpc_depth"] = JSONValue(t_rpc_call_depth);

        string respBody = performRpcHttpPost(target, "/api/rpc/call", reqJson.toString(), RPC_CALL_IO_TIMEOUT_MS);
        if (respBody.length == 0) { t_rpc_last_ok = false; return "".toStringz(); }
        try {
            auto j = parseJSON(respBody);
            if ("ok" in j && j["ok"].type == JSONType.false_) t_rpc_last_ok = false;
            if ("output" in j && j["output"].type == JSONType.string && j["output"].str.length > 0) {
                return j["output"].str.toStringz();
            }
        } catch (Exception) {}
        return respBody.toStringz();
    } catch (Throwable) {
        t_rpc_last_ok = false;
        return "".toStringz();
    }
}

export extern(C) int mech_dev_rpc_set_global(const(char)* targetNode, const(char)* varName, const(char)* valStr) nothrow {
    t_rpc_last_ok = false;
    if (targetNode is null || varName is null || valStr is null) return 0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string target = fromStringz(targetNode).idup;
        string gname = fromStringz(varName).idup;
        string gval = fromStringz(valStr).idup;

        JSONValue reqJson = parseJSON("{}");
        reqJson["action"] = JSONValue("set");
        reqJson["name"] = JSONValue(gname);
        reqJson["value"] = JSONValue(gval);

        string respBody = performRpcHttpPost(target, "/api/rpc/gvl", reqJson.toString());
        if (respBody.length == 0) { t_rpc_last_ok = false; return 0; }
        auto j = parseJSON(respBody);
        bool ok = ("ok" in j && j["ok"].type == JSONType.true_);
        t_rpc_last_ok = ok;
        return ok ? 1 : 0;
    } catch (Throwable) {
        t_rpc_last_ok = false;
        return 0;
    }
}

export extern(C) double mech_dev_rpc_get_float(const(char)* targetNode, const(char)* varName) nothrow {
    t_rpc_last_ok = false;
    if (targetNode is null || varName is null) return 0.0;
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string target = fromStringz(targetNode).idup;
        string gname = fromStringz(varName).idup;

        JSONValue reqJson = parseJSON("{}");
        reqJson["action"] = JSONValue("get");
        reqJson["name"] = JSONValue(gname);

        string respBody = performRpcHttpPost(target, "/api/rpc/gvl", reqJson.toString());
        t_rpc_last_ok = false;
        if (respBody.length == 0) return 0.0;
        auto j = parseJSON(respBody);
        if ("ok" in j && j["ok"].type == JSONType.false_) return 0.0;
        if ("value" in j) {
            auto v = j["value"];
            if (v.type == JSONType.string) {
                string sv = v.str.strip();
                if (sv == "true" || sv == "TRUE") { t_rpc_last_ok = true; return 1.0; }
                if (sv == "false" || sv == "FALSE") { t_rpc_last_ok = true; return 0.0; }
                if (sv.length > 0) {
                    double d = sv.to!double;
                    t_rpc_last_ok = true;
                    return d;
                }
            } else if (v.type == JSONType.true_) {
                // Pass 3: raw JSON booleans (peer.getBool / getBoolOr against non-string payloads)
                t_rpc_last_ok = true;
                return 1.0;
            } else if (v.type == JSONType.false_) {
                t_rpc_last_ok = true;
                return 0.0;
            } else if (v.type == JSONType.float_) {
                t_rpc_last_ok = true;
                return v.floating;
            } else if (v.type == JSONType.integer) {
                t_rpc_last_ok = true;
                return cast(double)v.integer;
            } else if (v.type == JSONType.uinteger) {
                t_rpc_last_ok = true;
                return cast(double)v.uinteger;
            }
        }
        return 0.0;
    } catch (Throwable) {
        t_rpc_last_ok = false;
        return 0.0;
    }
}

export extern(C) const(char)* mech_dev_rpc_get_str(const(char)* targetNode, const(char)* varName) nothrow {
    t_rpc_last_ok = false;
    if (targetNode is null || varName is null) return "";
    enterSdkCritical();
    scope(exit) exitSdkCritical();
    try {
        string target = fromStringz(targetNode).idup;
        string gname = fromStringz(varName).idup;

        JSONValue reqJson = parseJSON("{}");
        reqJson["action"] = JSONValue("get");
        reqJson["name"] = JSONValue(gname);

        string respBody = performRpcHttpPost(target, "/api/rpc/gvl", reqJson.toString());
        t_rpc_last_ok = false;
        if (respBody.length == 0) return "".toStringz();
        auto j = parseJSON(respBody);
        if ("ok" in j && j["ok"].type == JSONType.false_) return "".toStringz();
        if ("value" in j) {
            auto v = j["value"];
            t_rpc_last_ok = true;
            if (v.type == JSONType.string) return v.str.toStringz();
            return v.toString().toStringz();
        }
        return "".toStringz();
    } catch (Throwable) {
        t_rpc_last_ok = false;
        return "".toStringz();
    }
}

