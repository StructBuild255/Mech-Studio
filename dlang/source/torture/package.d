module torture;

import core.stdc.stdio : printf, fflush;
import std.file : exists, mkdirRecurse, writeFile = write;
import std.json;
import std.path : dirName;

import build_info : MECH_GIT_COMMIT, MECH_BUILD_UTC;
import mech.abi : MECH_ABI_VERSION;
import shm_gvl : monotonicNs;
import storage.schema_migrate : MECH_STUDIO_VERSION;

public import torture.suite_h1_governance;
public import torture.suite_h2_seqlock_canary;
public import torture.suite_h3_wraparound_fuzz;
public import torture.suite_h4_chaos_sensors;
public import torture.suite_h5_protocol_vault;

struct HostileTortureSummary {
    bool   allPassed;
    uint   passedCount;
    uint   totalCount = 5U;
    double elapsedSec;
    H1GovernanceMetrics   h1;
    H2CanarySeqlockMetrics h2;
    H3WrapAndFuzzMetrics   h3;
    H4SensorChaosMetrics   h4;
    H5ProtocolVaultMetrics h5;
}

HostileTortureSummary runHostileTortureSuites(string workDir, bool fastCiGate = false, string jsonPath = "") {
    HostileTortureSummary s;
    const ulong t0Ns = monotonicNs();

    printf("========================================================================\n");
    printf("  MECH-TORTURE v%s (Mech-ABI v%s) — HOSTILE ADVERSARIAL SUITE%s\n",
        MECH_STUDIO_VERSION.ptr, MECH_ABI_VERSION.ptr,
        fastCiGate ? " (CI)".ptr : "".ptr);
    printf("========================================================================\n");
    fflush(null);

    s.h1 = runHostileSuiteH1Governance(workDir, fastCiGate);
    printf("[%s] H1/5 Agent Governance, ROBDD Red-Team & TOCTOU: gateA=%u/%u gateB=%u/%u toctou_races=%u (%u leaked, disarmed_ok=%s) | max_bdd=%.1f us max_scan=%.2f us (%.1f ms)\n",
        s.h1.passed ? "PASS".ptr : "FAIL".ptr,
        s.h1.gateARejected, s.h1.gateATotal,
        s.h1.gateBRejected, s.h1.gateBTotal,
        s.h1.toctouIterations, s.h1.armedApprovalsLeaked,
        s.h1.disarmedApproveConsistent ? "true".ptr : "false".ptr,
        s.h1.maxBddProofUs, s.h1.maxShadowScanUs, s.h1.elapsedMs);
    fflush(null);

    s.h2 = runHostileSuiteH2CanarySeqlock(fastCiGate ? 50_000U : 200_000U);
    printf("[%s] H2/5 Canary Torn-Read Seqlock Torture: cycles=%llu snapshots=%llu torn_slots=%llu torn_axes=%llu bad_gen=%llu deadlocks=%u (%.1f ms)\n",
        s.h2.passed ? "PASS".ptr : "FAIL".ptr,
        cast(ulong)s.h2.writerCycles, cast(ulong)s.h2.readerSnapshots,
        cast(ulong)s.h2.tornSlotReads, cast(ulong)s.h2.tornAxisReads,
        cast(ulong)s.h2.corruptSchemaGen, s.h2.writerDeadlocks, s.h2.elapsedMs);
    fflush(null);

    s.h3 = runHostileSuiteH3WraparoundAndFuzz(workDir, fastCiGate ? 15_000U : 50_000U);
    printf("[%s] H3/5 Counter Wraparound & Numeric Fuzzing: wrap_steps=%u neg_deltas=%u false_trips=%u | prng_fuzz=%u nan_inf_leaks=%u max_step=%.1f us (%.1f ms)\n",
        s.h3.passed ? "PASS".ptr : "FAIL".ptr,
        s.h3.wrapSteps, s.h3.negativeDeltas, s.h3.falseTimeoutLatches,
        s.h3.prngInputsTested, s.h3.nanInfLeaks, s.h3.maxWrapScanUs, s.h3.elapsedMs);
    fflush(null);

    s.h4 = runHostileSuiteH4SensorChatterAndZombie(workDir);
    printf("[%s] H4/5 Dirty-Sensor Chatter & Deadman Zombie Chaos: bounce_scans=%u coil_chatter=%u reed_11_safe=%s timeout_00_safe=%s zombie_resumes=%u | cold_first=%.2f us p50=%.2f us p99=%.2f us max_warm=%.2f us [scan=%u:%.*s in=%.2f ax=%.2f bndl=%.2f flt=%.2f eg=%.2f] minflt_delta=%lld majflt=%lld nivcsw=%lld (%.1f ms)\n",
        s.h4.passed ? "PASS".ptr : "FAIL".ptr,
        s.h4.bounceScans, s.h4.coilChatterPulses,
        s.h4.dualReedLatchedSafe ? "true".ptr : "false".ptr,
        s.h4.strokeTimeoutLatchedSafe ? "true".ptr : "false".ptr,
        s.h4.zombieAutoResumes,
        s.h4.coldFirstUs, s.h4.p50Us, s.h4.p99Us, s.h4.maxWarmUs,
        s.h4.maxWarmScanIdx,
        cast(int)s.h4.maxWarmScenario.length, s.h4.maxWarmScenario.ptr,
        s.h4.maxIngressUs, s.h4.maxAxisSupUs, s.h4.maxBundleSupUs, s.h4.maxFaultHookUs, s.h4.maxEgressUs,
        cast(long)s.h4.minfltDelta, cast(long)s.h4.majfltDelta, cast(long)s.h4.nivcswDelta, s.h4.elapsedMs);
    fflush(null);

    s.h5 = runHostileSuiteH5ProtocolMcpAndVault(workDir);
    printf("[%s] H5/5 Protocol/MCP Abuse & Corrupt-Cartridge Vault: http_blocked=%u/%u mcp_blocked=%u/%u vault_sha_match=%s fd_delta=%d (%.1f ms)\n",
        s.h5.passed ? "PASS".ptr : "FAIL".ptr,
        s.h5.httpAbuseBlocked, s.h5.httpAbuseTotal,
        s.h5.mcpAbuseBlocked, s.h5.mcpAbuseTotal,
        s.h5.vaultShaRestoredExact ? "true".ptr : "false".ptr,
        s.h5.fdDelta, s.h5.elapsedMs);
    fflush(null);

    s.passedCount = (s.h1.passed ? 1U : 0U) + (s.h2.passed ? 1U : 0U) +
                    (s.h3.passed ? 1U : 0U) + (s.h4.passed ? 1U : 0U) +
                    (s.h5.passed ? 1U : 0U);
    s.allPassed   = (s.passedCount == s.totalCount);
    s.elapsedSec  = cast(double)(monotonicNs() - t0Ns) / 1_000_000_000.0;

    printf("------------------------------------------------------------------------\n");
    printf("[%s] mech-torture --hostile summary: %u/%u adversarial suites passed in %.2f s\n",
        s.allPassed ? "PASS".ptr : "FAIL".ptr, s.passedCount, s.totalCount, s.elapsedSec);
    fflush(null);

    if (jsonPath.length > 0) {
        JSONValue root = parseJSON("{}");
        root["ok"]            = JSONValue(s.allPassed);
        root["mode"]          = JSONValue(fastCiGate ? "hostile-ci" : "hostile");
        root["version"]       = JSONValue(MECH_STUDIO_VERSION);
        root["abi_version"]   = JSONValue(MECH_ABI_VERSION);
        root["passed_suites"] = JSONValue(s.passedCount);
        root["total_suites"]  = JSONValue(s.totalCount);
        root["elapsed_sec"]   = JSONValue(s.elapsedSec);

        JSONValue j1 = parseJSON("{}");
        j1["passed"]              = JSONValue(s.h1.passed);
        j1["gate_a_rejected"]     = JSONValue(s.h1.gateARejected);
        j1["gate_a_total"]        = JSONValue(s.h1.gateATotal);
        j1["gate_b_rejected"]     = JSONValue(s.h1.gateBRejected);
        j1["gate_b_total"]        = JSONValue(s.h1.gateBTotal);
        j1["toctou_iterations"]   = JSONValue(s.h1.toctouIterations);
        j1["armed_approvals"]     = JSONValue(s.h1.armedApprovalsLeaked);
        j1["disarmed_consistent"] = JSONValue(s.h1.disarmedApproveConsistent);
        j1["max_bdd_proof_us"]    = JSONValue(s.h1.maxBddProofUs);
        j1["max_shadow_scan_us"]  = JSONValue(s.h1.maxShadowScanUs);
        root["h1_governance_robdd_toctou"] = j1;

        JSONValue j2 = parseJSON("{}");
        j2["passed"]             = JSONValue(s.h2.passed);
        j2["writer_cycles"]      = JSONValue(cast(long)s.h2.writerCycles);
        j2["reader_snapshots"]   = JSONValue(cast(long)s.h2.readerSnapshots);
        j2["torn_slot_reads"]    = JSONValue(cast(long)s.h2.tornSlotReads);
        j2["torn_axis_reads"]    = JSONValue(cast(long)s.h2.tornAxisReads);
        j2["corrupt_schema_gen"] = JSONValue(cast(long)s.h2.corruptSchemaGen);
        j2["writer_deadlocks"]   = JSONValue(s.h2.writerDeadlocks);
        root["h2_canary_seqlock"] = j2;

        JSONValue j3 = parseJSON("{}");
        j3["passed"]               = JSONValue(s.h3.passed);
        j3["wrap_steps"]           = JSONValue(s.h3.wrapSteps);
        j3["negative_deltas"]      = JSONValue(s.h3.negativeDeltas);
        j3["false_timeout_latches"]= JSONValue(s.h3.falseTimeoutLatches);
        j3["prng_inputs"]          = JSONValue(s.h3.prngInputsTested);
        j3["nan_inf_leaks"]        = JSONValue(s.h3.nanInfLeaks);
        j3["max_wrap_scan_us"]     = JSONValue(s.h3.maxWrapScanUs);
        root["h3_wraparound_fuzz"] = j3;

        JSONValue j4 = parseJSON("{}");
        j4["passed"]                  = JSONValue(s.h4.passed);
        j4["total_warm_scans"]        = JSONValue(s.h4.totalWarmScans);
        j4["bounce_scans"]            = JSONValue(s.h4.bounceScans);
        j4["coil_chatter_pulses"]     = JSONValue(s.h4.coilChatterPulses);
        j4["dual_reed_safe"]          = JSONValue(s.h4.dualReedLatchedSafe);
        j4["stroke_timeout_safe"]     = JSONValue(s.h4.strokeTimeoutLatchedSafe);
        j4["zombie_auto_resumes"]     = JSONValue(s.h4.zombieAutoResumes);
        j4["safe_zero_events_flushed"]= JSONValue(s.h4.safeZeroEventsFlushed);
        j4["cold_first_us"]           = JSONValue(s.h4.coldFirstUs);
        j4["p50_us"]                  = JSONValue(s.h4.p50Us);
        j4["p99_us"]                  = JSONValue(s.h4.p99Us);
        j4["max_warm_us"]             = JSONValue(s.h4.maxWarmUs);
        j4["max_chaos_scan_us"]       = JSONValue(s.h4.maxChaosScanUs);
        j4["max_ingress_us"]          = JSONValue(s.h4.maxIngressUs);
        j4["max_axis_supervisor_us"]  = JSONValue(s.h4.maxAxisSupUs);
        j4["max_equipment_bundles_us"]= JSONValue(s.h4.maxBundleSupUs);
        j4["max_fault_hook_us"]       = JSONValue(s.h4.maxFaultHookUs);
        j4["max_egress_us"]           = JSONValue(s.h4.maxEgressUs);
        j4["max_warm_scan_idx"]       = JSONValue(s.h4.maxWarmScanIdx);
        j4["max_warm_scenario"]       = JSONValue(s.h4.maxWarmScenario);
        j4["minflt_delta"]            = JSONValue(s.h4.minfltDelta);
        j4["majflt_delta"]            = JSONValue(s.h4.majfltDelta);
        j4["nivcsw_delta"]            = JSONValue(s.h4.nivcswDelta);
        root["h4_sensor_chaos_zombie"] = j4;

        JSONValue j5 = parseJSON("{}");
        j5["passed"]             = JSONValue(s.h5.passed);
        j5["http_abuse_blocked"] = JSONValue(s.h5.httpAbuseBlocked);
        j5["http_abuse_total"]   = JSONValue(s.h5.httpAbuseTotal);
        j5["mcp_abuse_blocked"]  = JSONValue(s.h5.mcpAbuseBlocked);
        j5["mcp_abuse_total"]    = JSONValue(s.h5.mcpAbuseTotal);
        j5["vault_sha_exact"]    = JSONValue(s.h5.vaultShaRestoredExact);
        j5["fd_delta"]           = JSONValue(s.h5.fdDelta);
        root["h5_protocol_mcp_vault"] = j5;

        string parent = dirName(jsonPath);
        if (parent.length > 0 && parent != "." && !exists(parent)) mkdirRecurse(parent);
        writeFile(jsonPath, root.toPrettyString() ~ "\n");
    }

    return s;
}
