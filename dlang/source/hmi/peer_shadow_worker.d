module hmi.peer_shadow_worker;

import core.thread : Thread;
import core.time : dur;
import core.atomic : atomicLoad, atomicStore, atomicFetchAdd, MemoryOrder;
import std.string : strip, toLower, toUpper, indexOf, startsWith, format;
import std.json;

import hmi.widget_spec;
import runtime.blackbox;
import webapp_hmi;
import storage.schema_migrate : g_devices, g_devices_mutex, ensureDevicesMutex;
import net.peer_rpc_client : performRpcHttpPost, t_rpc_last_ok, rpcClearPeerBackoff, resolveTargetNodeEndpoint;
import shm_gvl : g_shutdown_requested;

__gshared Thread g_peer_shadow_thread = null;
__gshared bool[string] g_peer_prev_online;
__gshared uint[string] g_peer_fail_streak;
shared bool g_peer_shadow_force_rescan = false;

void notifyPeerShadowConfigUpdated() nothrow @nogc {
    atomicStore(g_peer_shadow_force_rescan, true);
}

private void extractPeerBindingsFromText(string text, ref string[][string] subsByPeer) {
    if (text.length < 7) return;
    size_t pos = 0;
    while (pos + 6 < text.length) {
        ptrdiff_t idx = text[pos .. $].indexOf("peer:");
        if (idx < 0) idx = text[pos .. $].indexOf("PEER:");
        if (idx < 0) break;
        size_t start = pos + cast(size_t)idx;
        size_t end = start + 5;
        while (end < text.length) {
            char c = text[end];
            bool okChar = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                          (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' || c == ':';
            if (!okChar) break;
            end++;
        }
        string candidate = text[start .. end];
        string pNode, pTag;
        if (parsePeerTagBinding(candidate, pNode, pTag)) {
            addPeerTagSub(subsByPeer, pNode, pTag);
        }
        pos = end;
    }
}

private void addPeerTagSub(ref string[][string] subsByPeer, string peerName, string tagName) {
    string pClean = peerName.strip();
    string tClean = tagName.strip();
    if (pClean.length == 0 || tClean.length == 0) return;
    string pKey = pClean;
    if (auto existing = pKey in subsByPeer) {
        foreach (et; *existing) {
            if (et.toLower() == tClean.toLower()) return;
        }
        (*existing) ~= tClean;
    } else {
        subsByPeer[pKey] = [tClean];
    }
}

private void collectActivePeerSubscriptions(out string[][string] subsByPeer, bool includeMeshHeartbeatPeers) {
    // 1. Collect from g_hmi_cfg widgets
    try {
        if (g_hmi_mutex !is null) {
            synchronized (g_hmi_mutex) {
                if (g_hmi_cfg.type == JSONType.object && "widgets" in g_hmi_cfg && g_hmi_cfg["widgets"].type == JSONType.array) {
                    static immutable string[5] keys = ["bind_global", "bound_global", "write_global", "target_global", "watch_global"];
                    foreach (w; g_hmi_cfg["widgets"].array) {
                        if (w.type != JSONType.object) continue;
                        foreach (gk; keys) {
                            if (auto pv = gk in w) {
                                if (pv.type == JSONType.string) {
                                    string pNode, pTag;
                                    if (parsePeerTagBinding(pv.str, pNode, pTag)) {
                                        addPeerTagSub(subsByPeer, pNode, pTag);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    } catch (Throwable) {}

    // 2. Collect from custom WebApp HTML/JS source
    try {
        ensureWebappMutex();
        string htmlSrc, jsSrc;
        synchronized (g_webapp_mutex) {
            htmlSrc = g_webapp.html_code;
            jsSrc = g_webapp.js_code;
        }
        extractPeerBindingsFromText(htmlSrc, subsByPeer);
        extractPeerBindingsFromText(jsSrc, subsByPeer);
    } catch (Throwable) {}

    // 3. Include any previously requested tags in g_peer_tag_shadow
    if (g_peer_tag_shadow !is null && g_peer_tag_shadow.header.magic == MECH_PEER_SHADOW_MAGIC) {
        uint cnt = atomicLoad!(MemoryOrder.acq)(g_peer_tag_shadow.header.slot_count);
        if (cnt > MAX_PEER_SHADOW_SLOTS) cnt = cast(uint)MAX_PEER_SHADOW_SLOTS;
        for (uint i = 0; i < cnt; i++) {
            auto sl = &g_peer_tag_shadow.slots[i];
            if (sl.used == 0) continue;
            import core.stdc.string : strlen;
            size_t plen = strlen(sl.peer_name.ptr);
            size_t tlen = strlen(sl.tag_name.ptr);
            if (plen > 0 && tlen > 0) {
                addPeerTagSub(subsByPeer, sl.peer_name[0 .. plen].idup, sl.tag_name[0 .. tlen].idup);
            }
        }
    }

    // 4. Periodically include configured MECH_PEER mesh nodes so online/offline transitions are tracked
    if (includeMeshHeartbeatPeers) {
        try {
            ensureDevicesMutex();
            synchronized (g_devices_mutex) {
                foreach (ref d; g_devices) {
                    if (d.address.strip().length == 0) continue;
                    string proto = d.protocol.strip().toUpper();
                    string subProto = d.sub_protocol.strip().toUpper();
                    if (proto == "MECH_PEER" || subProto == "MECH_PEER") {
                        string dn = d.name.strip();
                        if (dn.length > 0 && (dn !in subsByPeer)) {
                            subsByPeer[dn] = [];
                        }
                    }
                }
            }
        } catch (Throwable) {}
    }
}

private bool recordPeerTransitionIfNeeded(string peerName, string endpointDesc, bool sampleOk) nothrow {
    try {
        string key = peerName.toLower();
        if (sampleOk) {
            g_peer_fail_streak[key] = 0;
            if (auto prev = key in g_peer_prev_online) {
                if (!(*prev)) {
                    *prev = true;
                    recordBlackboxEvent(
                        BlackboxEventType.PEER_MESH_STATE,
                        BlackboxSeverity.INFO,
                        peerName,
                        "Peer ONLINE via " ~ endpointDesc,
                        -1, 0, 1
                    );
                }
            } else {
                g_peer_prev_online[key] = true;
            }
            return false;
        }

        uint streak = 1;
        if (auto ps = key in g_peer_fail_streak) {
            streak = (*ps) + 1;
            *ps = streak;
        } else {
            g_peer_fail_streak[key] = 1;
        }

        // Require 3 consecutive failed probes before declaring peer OFFLINE (absorbs Wi-Fi DTIM jitter)
        if (streak < 3) {
            return true; // transient miss: caller should clear circuit-breaker backoff for immediate retry
        }

        if (auto prev = key in g_peer_prev_online) {
            if (*prev) {
                *prev = false;
                recordBlackboxEvent(
                    BlackboxEventType.PEER_MESH_STATE,
                    BlackboxSeverity.WARN,
                    peerName,
                    "Peer OFFLINE (" ~ endpointDesc ~ ")",
                    -1, 0, 0
                );
            }
        } else {
            g_peer_prev_online[key] = false;
            recordBlackboxEvent(
                BlackboxEventType.PEER_MESH_STATE,
                BlackboxSeverity.WARN,
                peerName,
                "Peer OFFLINE at initial probe (" ~ endpointDesc ~ ")",
                -1, 0, 0
            );
        }
    } catch (Throwable) {}
    return false;
}

void pollPeerShadowOnce(ulong cycleIdx) {
    if (g_peer_tag_shadow is null) return;

    bool includeMeshPeers = ((cycleIdx % 4) == 0); // 1 Hz mesh health check alongside 4 Hz tag sync
    string[][string] subsByPeer;
    collectActivePeerSubscriptions(subsByPeer, includeMeshPeers);
    if (subsByPeer.length == 0) return;

    bool forceProbeOffline = ((cycleIdx % 10) == 0); // Every 2.5s clear backoff to detect peer recovery

    foreach (peerName, tagList; subsByPeer) {
        string host;
        ushort port;
        string apiKey;
        bool knownOffline;
        ptrdiff_t devIdx = -1;
        resolveTargetNodeEndpoint(peerName, host, port, apiKey, knownOffline, devIdx);
        string peerKey = format("%s:%d", host, port);

        if (forceProbeOffline) {
            rpcClearPeerBackoff(peerKey);
            if (devIdx >= 0) {
                try {
                    ensureDevicesMutex();
                    synchronized (g_devices_mutex) {
                        if (cast(size_t)devIdx < g_devices.length && !g_devices[cast(size_t)devIdx].online) {
                            // Allow single recovery probe without tripping cyclic PLC block stalls
                            if (g_devices[cast(size_t)devIdx].consec_failures >= 2) {
                                g_devices[cast(size_t)devIdx].consec_failures = 1;
                            }
                        }
                    }
                } catch (Throwable) {}
            }
        }

        string respBody = performRpcHttpPost(peerName, "/api/rpc/gvl", `{"action":"list"}`, 400, 350);
        bool ok = t_rpc_last_ok && respBody.length > 0;
        string[string] remoteValsLower; // key: "family.name" and bare "name" in lowercase

        if (ok) {
            try {
                auto j = parseJSON(respBody);
                if (j.type == JSONType.object && "ok" in j && j["ok"].type == JSONType.true_ &&
                    "globals" in j && j["globals"].type == JSONType.array) {
                    foreach (gi; j["globals"].array) {
                        if (gi.type != JSONType.object) continue;
                        string gName = ("name" in gi && gi["name"].type == JSONType.string) ? gi["name"].str.strip() : "";
                        if (gName.length == 0) continue;
                        string gFam = ("family" in gi && gi["family"].type == JSONType.string) ? gi["family"].str.strip() : "GENERAL";
                        string gVal = "";
                        if (auto pv = "value" in gi) {
                            gVal = pv.type == JSONType.string ? pv.str : pv.toString();
                        }
                        string scopedKey = (gFam ~ "." ~ gName).toLower();
                        remoteValsLower[scopedKey] = gVal;
                        string bareKey = gName.toLower();
                        if (bareKey !in remoteValsLower || gFam.toUpper() == "GENERAL") {
                            remoteValsLower[bareKey] = gVal;
                        }
                    }
                } else {
                    ok = false;
                }
            } catch (Exception) {
                ok = false;
            }
        }

        if (recordPeerTransitionIfNeeded(peerName, peerKey, ok)) {
            rpcClearPeerBackoff(peerKey);
        }

        foreach (tagName; tagList) {
            if (!ok) {
                upsertPeerShadowEntry(g_peer_tag_shadow, peerName, tagName, "", false);
                continue;
            }
            string lookupKey = tagName.strip().toLower();
            if (auto pv = lookupKey in remoteValsLower) {
                upsertPeerShadowEntry(g_peer_tag_shadow, peerName, tagName, *pv, true);
            } else {
                // Fallback direct get in case tag was scoped differently
                JSONValue gReq = parseJSON("{}");
                gReq["action"] = JSONValue("get");
                gReq["name"] = JSONValue(tagName);
                string singleBody = performRpcHttpPost(peerName, "/api/rpc/gvl", gReq.toString(), 350, 300);
                if (t_rpc_last_ok && singleBody.length > 0) {
                    try {
                        auto sj = parseJSON(singleBody);
                        if ("ok" in sj && sj["ok"].type == JSONType.true_ && "value" in sj) {
                            auto sv = sj["value"];
                            string sVal = sv.type == JSONType.string ? sv.str : sv.toString();
                            upsertPeerShadowEntry(g_peer_tag_shadow, peerName, tagName, sVal, true);
                            continue;
                        }
                    } catch (Exception) {}
                }
                upsertPeerShadowEntry(g_peer_tag_shadow, peerName, tagName, "", false);
            }
        }
    }

    atomicFetchAdd(g_peer_tag_shadow.header.poll_cycle_count, 1UL);
}

private void peerHmiShadowWorkerLoop() {
    ulong cycle = 0;
    while (!atomicLoad(g_shutdown_requested)) {
        try {
            if (atomicLoad(g_peer_shadow_force_rescan)) {
                atomicStore(g_peer_shadow_force_rescan, false);
                cycle = 0;
            }
            pollPeerShadowOnce(cycle++);
        } catch (Throwable) {}
        for (int s = 0; s < 5 && !atomicLoad(g_shutdown_requested) && !atomicLoad(g_peer_shadow_force_rescan); s++) {
            Thread.sleep(dur!"msecs"(50)); // ~4 Hz (250 ms) with 50 ms config-update wakeup
        }
    }
}

void startPeerHmiShadowWorker() {
    initPeerShadowWriter(MECH_PEER_SHADOW_SHM_PATH);
    if (g_peer_shadow_thread !is null) return;
    g_peer_shadow_thread = new Thread(&peerHmiShadowWorkerLoop);
    g_peer_shadow_thread.isDaemon = true;
    g_peer_shadow_thread.start();
}
