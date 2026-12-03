module agent_cli_main;

import core.stdc.errno : errno, EINTR;
import core.sys.posix.netdb : addrinfo, getaddrinfo, freeaddrinfo, AI_ADDRCONFIG;
import core.sys.posix.sys.socket : socket, connect, send, recv, setsockopt,
    AF_UNSPEC, SOCK_STREAM, SOL_SOCKET, SO_RCVTIMEO, SO_SNDTIMEO;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.unistd : close;
import std.conv : to;
import std.file : exists, isFile, readText;
import std.format : format;
import std.json;
import std.process : environment;
import std.stdio : stdin, stdout, stderr, writeln, writefln;
import std.string : strip, split, splitLines, startsWith, endsWith, indexOf, toLower, toStringz;

import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import mech.abi : MECH_ABI_VERSION;

enum string AGENT_CLI_VERSION = "1.9.2";
enum string DEFAULT_ENDPOINT  = "http://127.0.0.1:12000";

private struct ParsedUrl {
    string host = "127.0.0.1";
    string port = "12000";
    string basePath = "";
}

private ParsedUrl parseEndpointUrl(string rawUrl) {
    ParsedUrl u;
    string s = rawUrl.strip();
    if (s.length == 0) s = DEFAULT_ENDPOINT;
    if (s.toLower().startsWith("http://")) s = s[7 .. $];
    else if (s.toLower().startsWith("https://")) s = s[8 .. $];
    ptrdiff_t slash = s.indexOf('/');
    string hostPort = slash >= 0 ? s[0 .. cast(size_t)slash] : s;
    if (slash >= 0) {
        u.basePath = s[cast(size_t)slash .. $];
        while (u.basePath.length > 0 && u.basePath[$ - 1] == '/') {
            u.basePath = u.basePath[0 .. $ - 1];
        }
    }
    if (hostPort.startsWith("[")) {
        ptrdiff_t rb = hostPort.indexOf(']');
        if (rb > 0) {
            u.host = hostPort[1 .. cast(size_t)rb];
            if (rb + 2 < cast(ptrdiff_t)hostPort.length && hostPort[cast(size_t)(rb + 1)] == ':') {
                u.port = hostPort[cast(size_t)(rb + 2) .. $];
            }
        }
    } else {
        ptrdiff_t col = hostPort.indexOf(':');
        if (col > 0) {
            u.host = hostPort[0 .. cast(size_t)col];
            u.port = hostPort[cast(size_t)(col + 1) .. $];
        } else if (hostPort.length > 0) {
            u.host = hostPort;
        }
    }
    if (u.host.length == 0) u.host = "127.0.0.1";
    if (u.port.length == 0) u.port = "12000";
    return u;
}

private struct SimpleHttpResp {
    int    status = 0;
    string bodyStr = "";
    string error = "";
}

private SimpleHttpResp performHttpJsonRequest(
    string endpoint,
    string method,
    string apiPath,
    string bodyStr,
    string[string] extraHeaders,
    int timeoutSec = 20
) {
    SimpleHttpResp resp;
    ParsedUrl u = parseEndpointUrl(endpoint);
    string fullPath = u.basePath ~ apiPath;

    addrinfo hints;
    hints.ai_family   = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags    = AI_ADDRCONFIG;

    addrinfo* res = null;
    if (getaddrinfo(u.host.toStringz(), u.port.toStringz(), &hints, &res) != 0 || res is null) {
        resp.error = format("Failed to resolve Studio endpoint %s:%s", u.host, u.port);
        return resp;
    }
    scope(exit) freeaddrinfo(res);

    int fd = -1;
    for (addrinfo* rp = res; rp !is null; rp = rp.ai_next) {
        int s = socket(rp.ai_family, rp.ai_socktype, rp.ai_protocol);
        if (s < 0) continue;
        timeval tv;
        tv.tv_sec  = timeoutSec;
        tv.tv_usec = 0;
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(uint)tv.sizeof);
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(uint)tv.sizeof);
        if (connect(s, rp.ai_addr, rp.ai_addrlen) == 0) {
            fd = s;
            break;
        }
        close(s);
    }
    if (fd < 0) {
        resp.error = format("Failed to connect to Mech-Studio at %s:%s", u.host, u.port);
        return resp;
    }
    scope(exit) close(fd);

    string reqText = format("%s %s HTTP/1.1\r\nHost: %s:%s\r\nConnection: close\r\nAccept: application/json\r\nX-Requested-With: mech-studio-agent\r\n",
        method, fullPath, u.host, u.port);
    foreach (hk, hv; extraHeaders) {
        if (hv.length > 0) {
            reqText ~= hk ~ ": " ~ hv ~ "\r\n";
        }
    }
    if (method == "POST") {
        reqText ~= format("Content-Type: application/json\r\nContent-Length: %d\r\n", bodyStr.length);
    }
    reqText ~= "\r\n" ~ bodyStr;

    const(char)* sendPtr = reqText.ptr;
    size_t remaining = reqText.length;
    while (remaining > 0) {
        auto sent = send(fd, sendPtr, remaining, 0);
        if (sent < 0) {
            if (errno == EINTR) continue;
            resp.error = "Socket write failed";
            return resp;
        }
        sendPtr   += sent;
        remaining -= cast(size_t)sent;
    }

    ubyte[] rawBuf;
    ubyte[8192] chunk = void;
    for (;;) {
        auto n = recv(fd, chunk.ptr, chunk.length, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        rawBuf ~= chunk[0 .. cast(size_t)n];
    }

    string rawStr = cast(string)rawBuf;
    ptrdiff_t hdrEnd = rawStr.indexOf("\r\n\r\n");
    if (hdrEnd < 0) {
        resp.error = "Malformed HTTP response from Studio";
        return resp;
    }
    string hdrBlock = rawStr[0 .. cast(size_t)hdrEnd];
    string rawBody  = rawStr[cast(size_t)(hdrEnd + 4) .. $];
    auto hdrLines = hdrBlock.split("\r\n");
    if (hdrLines.length > 0) {
        auto sp = hdrLines[0].split();
        if (sp.length >= 2) {
            try { resp.status = to!int(sp[1]); } catch (Exception) { resp.status = 0; }
        }
    }
    bool isChunked = false;
    foreach (hl; hdrLines[1 .. $]) {
        string low = hl.toLower();
        if (low.startsWith("transfer-encoding:") && low.indexOf("chunked") >= 0) {
            isChunked = true;
        }
    }
    if (isChunked) {
        char[] decoded;
        size_t pos = 0;
        while (pos < rawBody.length) {
            ptrdiff_t crlf = rawBody[pos .. $].indexOf("\r\n");
            if (crlf < 0) break;
            string hexLen = rawBody[pos .. pos + cast(size_t)crlf].strip();
            ptrdiff_t semi = hexLen.indexOf(';');
            if (semi >= 0) hexLen = hexLen[0 .. cast(size_t)semi].strip();
            size_t cLen = 0;
            try { cLen = to!size_t(hexLen, 16); } catch (Exception) { break; }
            pos += cast(size_t)crlf + 2;
            if (cLen == 0) break;
            if (pos + cLen > rawBody.length) {
                decoded ~= rawBody[pos .. $];
                break;
            }
            decoded ~= rawBody[pos .. pos + cLen];
            pos += cLen + 2;
        }
        resp.bodyStr = cast(string)decoded;
    } else {
        resp.bodyStr = rawBody;
    }
    return resp;
}

// ============================================================================
// Token Auto-Discovery (Strict Separation: .agent_api_token vs Admin Token)
// ============================================================================

private string readTrimmedFileIfReadable(string path) {
    if (path.length == 0) return "";
    try {
        if (exists(path) && isFile(path)) {
            return readText(path).strip();
        }
    } catch (Exception) {}
    return "";
}

private string resolveProposerToken(string explicitTok, string explicitFile) {
    if (explicitTok.strip().length > 0) return explicitTok.strip();
    if (explicitFile.strip().length > 0) {
        string t = readTrimmedFileIfReadable(explicitFile.strip());
        if (t.length > 0) return t;
    }
    string envTok = environment.get("MECH_AGENT_TOKEN", "").strip();
    if (envTok.length > 0) return envTok;
    string envFile = environment.get("MECH_AGENT_TOKEN_FILE", "").strip();
    if (envFile.length > 0) {
        string t = readTrimmedFileIfReadable(envFile);
        if (t.length > 0) return t;
    }
    foreach (cand; [
        "/var/lib/mech/mech-studio/.agent_api_token",
        ".agent_api_token"
    ]) {
        string t = readTrimmedFileIfReadable(cand);
        if (t.length > 0) return t;
    }
    return "";
}

private string resolveAdminGovernorToken(string endpoint, string explicitTok, string explicitFile, out string errOut) {
    errOut = "";
    if (explicitTok.strip().length > 0) return explicitTok.strip();
    if (explicitFile.strip().length > 0) {
        string t = readTrimmedFileIfReadable(explicitFile.strip());
        if (t.length > 0) return t;
    }
    string envTok = environment.get("MECH_ADMIN_TOKEN", "").strip();
    if (envTok.length > 0) return envTok;
    string envFile = environment.get("MECH_ADMIN_TOKEN_FILE", "").strip();
    if (envFile.length > 0) {
        string t = readTrimmedFileIfReadable(envFile);
        if (t.length > 0) return t;
    }
    foreach (cand; [
        "/var/lib/mech/mech-studio/.local_api_token",
        ".local_api_token"
    ]) {
        string t = readTrimmedFileIfReadable(cand);
        if (t.length > 0) return t;
    }
    // Fallback: exchange 0640 /etc/mech/studio-admin.credentials via POST /api/auth/login
    foreach (credFile; [
        "/etc/mech/studio-admin.credentials",
        "/var/lib/mech/mech-studio/.initial_admin_credentials",
        ".initial_admin_credentials"
    ]) {
        string raw = readTrimmedFileIfReadable(credFile);
        if (raw.length == 0) continue;
        string user = "admin";
        string pass = "";
        foreach (ln; raw.splitLines()) {
            string s = ln.strip();
            if (s.startsWith("username=")) user = s["username=".length .. $].strip();
            else if (s.startsWith("password=")) pass = s["password=".length .. $].strip();
        }
        if (pass.length >= 4) {
            JSONValue reqJ = parseJSON("{}");
            reqJ["username"] = JSONValue(user);
            reqJ["password"] = JSONValue(pass);
            string[string] hdrs;
            auto lr = performHttpJsonRequest(endpoint, "POST", "/api/auth/login", reqJ.toString(), hdrs, 10);
            if (lr.status == 200) {
                try {
                    auto lj = parseJSON(lr.bodyStr);
                    if ("token" in lj && lj["token"].type == JSONType.string && lj["token"].str.length > 0) {
                        return lj["token"].str;
                    }
                } catch (Exception) {}
            }
        }
    }
    errOut = "Governor ADMIN credentials required: run with sudo (reads /var/lib/mech/mech-studio/.local_api_token) or set MECH_ADMIN_TOKEN.";
    return "";
}

// ============================================================================
// MCP Stdio JSON-RPC 2.0 Server Mode (`--mcp` — STRICTLY ROLE_PROPOSER ONLY!)
// ============================================================================

private JSONValue buildMcpToolsListJson() {
    JSONValue res = parseJSON("{}");
    res["tools"] = parseJSON(`[
        {
            "name": "mech_get_topology",
            "description": "Fetch the deterministic Machine-Twin Graph (globals, axes, equipment_bundles, safety_interlocks, callable_blocks, hmi_summary, and immutable + custom safety_contracts) from Mech-Studio.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        },
        {
            "name": "mech_get_incidents",
            "description": "Fetch recent safety interlock trips, axis/drive fault transitions, cycle-budget overruns, and non-private GVL ring-buffer snapshots.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        },
        {
            "name": "mech_propose_changes",
            "description": "Submit a zero-side-effect Cartridge Proposal through Mech-Studio's 3-Gate Verification Pipeline (Gate A: Goldmont LDC2 @nogc sandbox, Gate B: ROBDD formal hazard proof + counterexample/guard synthesis, Gate C: 1 kHz Shadow-SHM dry-run <=250 us). Stages VERIFIED_AWAITING_APPROVAL for human ROLE_ADMIN approval.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "proposal": {
                        "type": "object",
                        "description": "Cartridge proposal object containing title, rationale, author_agent, and optional globals, axes, equipment_bundles, safety_interlocks, function_blocks, hmi_tab_title, hmi_widgets, and sim_assertions.",
                        "properties": {
                            "title": { "type": "string" },
                            "rationale": { "type": "string" },
                            "author_agent": { "type": "string" },
                            "globals": { "type": "array" },
                            "axes": { "type": "array" },
                            "equipment_bundles": { "type": "array" },
                            "safety_interlocks": { "type": "array" },
                            "function_blocks": { "type": "array" },
                            "hmi_tab_title": { "type": "string" },
                            "hmi_widgets": { "type": "array" },
                            "sim_assertions": { "type": "array" }
                        },
                        "required": ["title"]
                    }
                },
                "required": ["proposal"]
            }
        },
        {
            "name": "mech_list_proposals",
            "description": "List staged, verified, deployed, rejected, and rolled-back agent proposals with Gate A/B/C proof metrics.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        },
        {
            "name": "mech_get_proposal_diff",
            "description": "Fetch the full unified diff and Gate A/B/C verification report (including ROBDD counterexamples and suggested minimal guards) for a specific proposal_id.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "proposal_id": {
                        "type": "string",
                        "description": "Proposal identifier (e.g. prop_...)"
                    }
                },
                "required": ["proposal_id"],
                "additionalProperties": false
            }
        }
    ]`);
    return res;
}

private void writeJsonRpcFrame(JSONValue msg, bool useContentLength) {
    string payload = msg.toString();
    if (useContentLength) {
        stdout.writef("Content-Length: %d\r\n\r\n%s", payload.length, payload);
    } else {
        stdout.writeln(payload);
    }
    stdout.flush();
}

private JSONValue makeJsonRpcResult(JSONValue idVal, JSONValue resultObj) {
    JSONValue r = parseJSON("{}");
    r["jsonrpc"] = JSONValue("2.0");
    r["id"]      = idVal;
    r["result"]  = resultObj;
    return r;
}

private JSONValue makeJsonRpcError(JSONValue idVal, int code, string message) {
    JSONValue r = parseJSON("{}");
    r["jsonrpc"] = JSONValue("2.0");
    r["id"]      = idVal;
    JSONValue e = parseJSON("{}");
    e["code"]    = JSONValue(code);
    e["message"] = JSONValue(message);
    r["error"]   = e;
    return r;
}

private int runMcpStdioServer(string endpoint, string explicitAgentTok, string explicitAgentFile) {
    bool useContentLength = false;
    while (!stdin.eof) {
        string line;
        try {
            line = stdin.readln();
        } catch (Exception) {
            break;
        }
        if (line is null) break;
        string trimmed = line.strip();
        if (trimmed.length == 0) continue;

        string jsonPayload = "";
        if (trimmed.toLower().startsWith("content-length:")) {
            useContentLength = true;
            size_t contentLen = 0;
            try {
                contentLen = to!size_t(trimmed["content-length:".length .. $].strip());
            } catch (Exception) {
                continue;
            }
            // Consume remaining headers up to blank line
            for (;;) {
                string hl = stdin.readln();
                if (hl is null || hl.strip().length == 0) break;
            }
            if (contentLen == 0) continue;
            ubyte[] buf = new ubyte[](contentLen);
            auto slice = stdin.rawRead(buf);
            jsonPayload = cast(string)slice;
        } else {
            jsonPayload = trimmed;
        }

        if (jsonPayload.strip().length == 0) continue;

        JSONValue req;
        try {
            req = parseJSON(jsonPayload);
        } catch (Exception e) {
            writeJsonRpcFrame(makeJsonRpcError(JSONValue(null), -32700, "Parse error: " ~ e.msg), useContentLength);
            continue;
        }
        if (req.type != JSONType.object) continue;

        bool hasId = ("id" in req) !is null;
        JSONValue reqId = hasId ? req["id"] : JSONValue(null);
        string method = ("method" in req && req["method"].type == JSONType.string) ? req["method"].str : "";

        // Notifications (no id) require zero response frame per JSON-RPC 2.0
        if (!hasId) {
            continue;
        }

        if (method == "initialize") {
            string clientProto = "2025-03-26";
            if ("params" in req && req["params"].type == JSONType.object &&
                "protocolVersion" in req["params"] && req["params"]["protocolVersion"].type == JSONType.string) {
                string cp = req["params"]["protocolVersion"].str.strip();
                if (cp == "2024-11-05" || cp == "2025-03-26") clientProto = cp;
            }
            JSONValue initRes = parseJSON("{}");
            initRes["protocolVersion"] = JSONValue(clientProto);
            initRes["capabilities"]    = parseJSON(`{"tools":{"listChanged":false}}`);
            JSONValue sInfo = parseJSON("{}");
            sInfo["name"]    = JSONValue("mech-studio-agent");
            sInfo["version"] = JSONValue(AGENT_CLI_VERSION);
            initRes["serverInfo"] = sInfo;
            writeJsonRpcFrame(makeJsonRpcResult(reqId, initRes), useContentLength);
            continue;
        }

        if (method == "ping") {
            writeJsonRpcFrame(makeJsonRpcResult(reqId, parseJSON("{}")), useContentLength);
            continue;
        }

        if (method == "tools/list") {
            writeJsonRpcFrame(makeJsonRpcResult(reqId, buildMcpToolsListJson()), useContentLength);
            continue;
        }

        if (method == "tools/call") {
            if ("params" !in req || req["params"].type != JSONType.object) {
                writeJsonRpcFrame(makeJsonRpcError(reqId, -32602, "Missing params object"), useContentLength);
                continue;
            }
            auto params = req["params"];
            string toolName = ("name" in params && params["name"].type == JSONType.string) ? params["name"].str : "";
            JSONValue argsObj = ("arguments" in params && params["arguments"].type == JSONType.object)
                ? params["arguments"] : parseJSON("{}");

            string agTok = resolveProposerToken(explicitAgentTok, explicitAgentFile);
            string[string] hdrs;
            if (agTok.length > 0) hdrs["X-Mech-Agent-Token"] = agTok;

            SimpleHttpResp hr;
            if (toolName == "mech_get_topology") {
                hr = performHttpJsonRequest(endpoint, "GET", "/api/agent/topology", "", hdrs);
            } else if (toolName == "mech_get_incidents") {
                hr = performHttpJsonRequest(endpoint, "GET", "/api/agent/incidents", "", hdrs);
            } else if (toolName == "mech_list_proposals") {
                hr = performHttpJsonRequest(endpoint, "GET", "/api/agent/proposals", "", hdrs);
            } else if (toolName == "mech_get_proposal_diff") {
                string pid = ("proposal_id" in argsObj && argsObj["proposal_id"].type == JSONType.string)
                    ? argsObj["proposal_id"].str.strip() : "";
                if (pid.length == 0 || pid.indexOf('/') >= 0) {
                    writeJsonRpcFrame(makeJsonRpcError(reqId, -32602, "Valid proposal_id is required"), useContentLength);
                    continue;
                }
                hr = performHttpJsonRequest(endpoint, "GET", "/api/agent/proposals/" ~ pid, "", hdrs);
            } else if (toolName == "mech_propose_changes") {
                JSONValue propObj = ("proposal" in argsObj && argsObj["proposal"].type == JSONType.object)
                    ? argsObj["proposal"] : argsObj;
                hr = performHttpJsonRequest(endpoint, "POST", "/api/agent/proposals", propObj.toString(), hdrs, 45);
            } else {
                // Strictly forbid approve / reject / rollback or unknown tools in MCP mode!
                writeJsonRpcFrame(makeJsonRpcError(reqId, -32602,
                    "Tool '" ~ toolName ~ "' is not exposed to ROLE_PROPOSER MCP clients (human governor approval required)"),
                    useContentLength);
                continue;
            }

            JSONValue callRes = parseJSON("{}");
            bool isErr = (hr.error.length > 0) || (hr.status < 200 || hr.status >= 300);
            string textPayload = hr.error.length > 0 ? format(`{"ok":false,"error":%s}`, JSONValue(hr.error).toString()) : hr.bodyStr;
            try {
                textPayload = parseJSON(textPayload).toPrettyString();
            } catch (Exception) {}
            JSONValue cItem = parseJSON("{}");
            cItem["type"] = JSONValue("text");
            cItem["text"] = JSONValue(textPayload);
            callRes["content"] = JSONValue([cItem]);
            callRes["isError"] = JSONValue(isErr);
            writeJsonRpcFrame(makeJsonRpcResult(reqId, callRes), useContentLength);
            continue;
        }

        writeJsonRpcFrame(makeJsonRpcError(reqId, -32601, "Method not found: " ~ method), useContentLength);
    }
    return 0;
}

// ============================================================================
// Direct CLI Mode Entrypoint
// ============================================================================

private void printHelp() {
    writeln("mech-studio-agent v" ~ AGENT_CLI_VERSION ~ " — Native Dlang Agentic Governance CLI & MCP Stdio Plugin");
    writeln("");
    writeln("Usage:");
    writeln("  mech-studio-agent topology  [--endpoint <url>] [--pretty]");
    writeln("  mech-studio-agent incidents [--endpoint <url>] [--pretty]");
    writeln("  mech-studio-agent propose <proposal.json|-> [--endpoint <url>] [--pretty]");
    writeln("  mech-studio-agent proposals [--endpoint <url>] [--pretty]");
    writeln("  mech-studio-agent diff <proposal_id> [--endpoint <url>]");
    writeln("  mech-studio-agent approve <proposal_id> [--endpoint <url>]   (requires ROLE_ADMIN)");
    writeln("  mech-studio-agent reject <proposal_id>  [--endpoint <url>]   (requires ROLE_ADMIN)");
    writeln("  mech-studio-agent rollback [--proposal <id>] [--endpoint <url>] (requires ROLE_ADMIN)");
    writeln("  mech-studio-agent --mcp [--endpoint <url>]                   (JSON-RPC 2.0 MCP stdio server, ROLE_PROPOSER only)");
    writeln("  mech-studio-agent --version | --help");
}

private void printFormattedJsonBody(string bodyStr, bool pretty) {
    if (!pretty) {
        writeln(bodyStr);
        return;
    }
    try {
        writeln(parseJSON(bodyStr).toPrettyString());
    } catch (Exception) {
        writeln(bodyStr);
    }
}

int main(string[] args) {
    string endpoint          = environment.get("MECH_STUDIO_ENDPOINT", DEFAULT_ENDPOINT);
    string explicitAgentTok  = "";
    string explicitAgentFile = "";
    string explicitAdminTok  = "";
    string explicitAdminFile = "";
    string rejectReason      = "";
    string rollbackPropId    = "";
    bool mcpMode             = false;
    bool pretty              = false;
    string[] pos;

    for (size_t i = 1; i < args.length; ++i) {
        string a = args[i];
        if (a == "--version" || a == "-V") {
            writefln("mech-studio-agent %s (abi=%s, commit=%s, built=%s)",
                AGENT_CLI_VERSION, MECH_ABI_VERSION, MECH_GIT_COMMIT, MECH_BUILD_UTC);
            return 0;
        } else if (a == "--help" || a == "-h" || a == "help") {
            printHelp();
            return 0;
        } else if (a == "--mcp") {
            mcpMode = true;
        } else if (a == "--pretty") {
            pretty = true;
        } else if (a == "--endpoint" && i + 1 < args.length) {
            endpoint = args[++i];
        } else if (a == "--agent-token" && i + 1 < args.length) {
            explicitAgentTok = args[++i];
        } else if (a == "--agent-token-file" && i + 1 < args.length) {
            explicitAgentFile = args[++i];
        } else if (a == "--admin-token" && i + 1 < args.length) {
            explicitAdminTok = args[++i];
        } else if (a == "--admin-token-file" && i + 1 < args.length) {
            explicitAdminFile = args[++i];
        } else if (a == "--reason" && i + 1 < args.length) {
            rejectReason = args[++i];
        } else if (a == "--proposal" && i + 1 < args.length) {
            rollbackPropId = args[++i];
        } else {
            pos ~= a;
        }
    }

    if (mcpMode) {
        return runMcpStdioServer(endpoint, explicitAgentTok, explicitAgentFile);
    }

    if (pos.length == 0) {
        printHelp();
        return 1;
    }

    string subcmd = pos[0].toLower();

    // 1. ROLE_PROPOSER Read & Propose Commands
    if (subcmd == "topology" || subcmd == "incidents" || subcmd == "proposals" || subcmd == "diff" || subcmd == "propose") {
        string agTok = resolveProposerToken(explicitAgentTok, explicitAgentFile);
        string[string] hdrs;
        if (agTok.length > 0) {
            hdrs["X-Mech-Agent-Token"] = agTok;
        } else {
            // Fallback to local admin token ONLY if .agent_api_token wasn't readable locally
            string dummyErr;
            string adm = resolveAdminGovernorToken(endpoint, explicitAdminTok, explicitAdminFile, dummyErr);
            if (adm.length > 0) hdrs["X-Mech-Token"] = adm;
        }

        SimpleHttpResp r;
        if (subcmd == "topology") {
            r = performHttpJsonRequest(endpoint, "GET", "/api/agent/topology", "", hdrs);
        } else if (subcmd == "incidents") {
            r = performHttpJsonRequest(endpoint, "GET", "/api/agent/incidents", "", hdrs);
        } else if (subcmd == "proposals") {
            r = performHttpJsonRequest(endpoint, "GET", "/api/agent/proposals", "", hdrs);
        } else if (subcmd == "diff") {
            if (pos.length < 2) {
                stderr.writeln("[ERROR] Usage: mech-studio-agent diff <proposal_id>");
                return 1;
            }
            r = performHttpJsonRequest(endpoint, "GET", "/api/agent/proposals/" ~ pos[1].strip(), "", hdrs);
            if (r.error.length == 0 && r.status == 200 && !pretty) {
                try {
                    auto j = parseJSON(r.bodyStr);
                    writefln("Proposal : %s (%s)", j["proposal_id"].str, j["status"].str);
                    writefln("Title    : %s", j["title"].str);
                    writefln("Metrics  : ROBDD %d nodes (%.1f us) | Shadow %d scans (max %.2f us)",
                        j["bdd_nodes"].integer,
                        j["bdd_us"].type == JSONType.float_ ? j["bdd_us"].floating : cast(double)j["bdd_us"].integer,
                        j["shadow_cycles"].integer,
                        j["max_scan_us"].type == JSONType.float_ ? j["max_scan_us"].floating : cast(double)j["max_scan_us"].integer);
                    writeln("------------------------------------------------------------------------");
                    writeln(j["diff_text"].str);
                    return 0;
                } catch (Exception) {}
            }
        } else if (subcmd == "propose") {
            if (pos.length < 2) {
                stderr.writeln("[ERROR] Usage: mech-studio-agent propose <proposal.json|->");
                return 1;
            }
            string srcArg = pos[1].strip();
            string payloadStr;
            if (srcArg == "-") {
                string line;
                while ((line = stdin.readln()) !is null) payloadStr ~= line;
            } else {
                if (!exists(srcArg) || !isFile(srcArg)) {
                    stderr.writefln("[ERROR] Proposal file not found: %s", srcArg);
                    return 1;
                }
                payloadStr = readText(srcArg);
            }
            r = performHttpJsonRequest(endpoint, "POST", "/api/agent/proposals", payloadStr, hdrs, 45);
        }

        if (r.error.length > 0) {
            stderr.writeln("[ERROR] " ~ r.error);
            return 1;
        }
        printFormattedJsonBody(r.bodyStr, pretty);
        return (r.status >= 200 && r.status < 300) ? 0 : 2;
    }

    // 2. STRICTLY ROLE_ADMIN Governor Commands (approve / reject / rollback)
    if (subcmd == "approve" || subcmd == "reject" || subcmd == "rollback") {
        string admErr;
        string admTok = resolveAdminGovernorToken(endpoint, explicitAdminTok, explicitAdminFile, admErr);
        if (admTok.length == 0) {
            stderr.writeln("[ERROR] " ~ admErr);
            return 1;
        }
        string[string] hdrs;
        hdrs["X-Mech-Token"] = admTok;

        SimpleHttpResp r;
        if (subcmd == "approve") {
            if (pos.length < 2) {
                stderr.writeln("[ERROR] Usage: mech-studio-agent approve <proposal_id>");
                return 1;
            }
            r = performHttpJsonRequest(endpoint, "POST", "/api/agent/proposals/" ~ pos[1].strip() ~ "/approve", "{}", hdrs, 30);
        } else if (subcmd == "reject") {
            if (pos.length < 2) {
                stderr.writeln("[ERROR] Usage: mech-studio-agent reject <proposal_id> [--reason <text>]");
                return 1;
            }
            JSONValue rj = parseJSON("{}");
            if (rejectReason.length > 0) rj["reason"] = JSONValue(rejectReason);
            r = performHttpJsonRequest(endpoint, "POST", "/api/agent/proposals/" ~ pos[1].strip() ~ "/reject", rj.toString(), hdrs, 20);
        } else if (subcmd == "rollback") {
            JSONValue rbj = parseJSON("{}");
            string pid = rollbackPropId.length > 0 ? rollbackPropId : (pos.length >= 2 ? pos[1].strip() : "");
            if (pid.length > 0) rbj["proposal_id"] = JSONValue(pid);
            r = performHttpJsonRequest(endpoint, "POST", "/api/agent/rollback", rbj.toString(), hdrs, 30);
        }

        if (r.error.length > 0) {
            stderr.writeln("[ERROR] " ~ r.error);
            return 1;
        }
        printFormattedJsonBody(r.bodyStr, true);
        return (r.status >= 200 && r.status < 300) ? 0 : 2;
    }

    stderr.writefln("[ERROR] Unknown subcommand '%s'. Run 'mech-studio-agent --help'.", subcmd);
    return 1;
}
