module governance.bdd_verify;

// ============================================================================
// Mech-Studio v1.9.0 — Vendored @nogc ROBDD Formal Safety Verifier,
// Counterexample Path Extractor & Minimal Guard Synthesizer
//
// Upstream Origin : Mech-Bob v0.7.4 (`source/bob/bdd_verify.d`)
// Upstream SHA256 : c4bc8abd2121f740163bbec7545d0608affe7e294bb9573eb94134f2fbc0cb08
//
// Implements Bryant (1986) / Brace-Rudell-Bryant (1990) canonical Reduced
// Ordered Binary Decision Diagrams inside a fixed, zero-GC value arena:
//   - Fixed `BddNode[2048]` arena + open-addressed `ushort[4096]` unique table
//   - Direct-mapped `IteCacheEntry[2048]` memo table for `ite(f, g, h)`
//   - Up to 32 ordered boolean propositions (`BDD_ZERO = 0`, `BDD_ONE = 1`)
//   - IMMUTABLE Factory Plant Safety Contracts (`SOLENOID_OPPOSING_COILS`,
//     `SPINDLE_CLAMP_OPEN`, `AXIS_MOVE_SAW_OR_ESTOP`) unconditionally unioned
//     into `totalHazard` — cannot be disabled or overwritten by any cartridge
//     table row or agent proposal.
// ============================================================================

import core.stdc.stdio : snprintf;
import core.stdc.string : memset, memcpy;
import core.stdc.math : fabs;
import core.time : MonoTime;

enum string UPSTREAM_BOB_BDD_VERIFY_SHA256 = "c4bc8abd2121f740163bbec7545d0608affe7e294bb9573eb94134f2fbc0cb08";

enum ushort BDD_ZERO    = 0;
enum ushort BDD_ONE     = 1;
enum ushort BDD_INVALID = 0xFFFF;

enum ubyte  MAX_BDD_VARS       = 32;
enum size_t MAX_BDD_NODES      = 2048;
enum size_t BDD_UNIQUE_BUCKETS = 4096; // Power of two (load factor <= 0.5)
enum size_t BDD_ITE_CACHE_SIZE = 2048; // Power of two

// Canonical pre-registered proposition indices (deterministic variable ordering)
enum ubyte VAR_ESTOP_ACTIVE = 0;
enum ubyte VAR_SAW_DOWN     = 1;
enum ubyte VAR_CLAMP_CLOSED = 2;
enum ubyte VAR_GUARD_OPEN   = 3;
enum ubyte VAR_AIR_LOW      = 4;
enum ubyte VAR_EXTEND_SOL   = 5;
enum ubyte VAR_RETRACT_SOL  = 6;
enum ubyte VAR_SPINDLE_RUN  = 7;
enum ubyte VAR_AXIS_MOVE    = 8;

pragma(inline, true)
void copyFixed(size_t N)(ref char[N] dst, const(char)[] src) @nogc nothrow pure {
    for (size_t i = 0; i < N; ++i) dst[i] = 0;
    if (src.length == 0) return;
    const size_t n = src.length < (N - 1) ? src.length : (N - 1);
    for (size_t i = 0; i < n; ++i) dst[i] = src[i];
    dst[n] = '\0';
}

pragma(inline, true)
const(char)[] cstrSlice(const(char)* p, size_t maxLen) @nogc nothrow pure {
    if (p is null || maxLen == 0) return "";
    size_t len = 0;
    while (len < maxLen && p[len] != '\0') ++len;
    return p[0 .. len];
}

pragma(inline, true)
bool eqIgnoreCase(const(char)[] a, const(char)[] b) @nogc nothrow pure {
    if (a.length != b.length) return false;
    for (size_t i = 0; i < a.length; ++i) {
        char ca = a[i];
        char cb = b[i];
        if (ca >= 'A' && ca <= 'Z') ca = cast(char)(ca + 32);
        if (cb >= 'A' && cb <= 'Z') cb = cast(char)(cb + 32);
        if (ca != cb) return false;
    }
    return true;
}

struct SafetyContractRecord {
    char[48]  contractId = 0;
    int       enabled    = 1;
    char[192] hazardExpr = 0;
    char[180] spokenHazard = 0;
    char[32]  preferredGuardVar = 0;
    int       preferredGuardVal = 1;
    char[64]  preferredGuardTag = 0;
    char[48]  preferredGuardSpoken = 0;
    char[32]  secondaryGuardVar = 0;
    int       secondaryGuardVal = 0;
    char[64]  secondaryGuardTag = 0;
    char[48]  secondaryGuardSpoken = 0;
}

enum BddProofStatus : ubyte {
    BDD_PROVEN_SAFE        = 0,
    BDD_UNSAFE_GUARD_READY = 1,
    BDD_UNSAFE_BLOCKED     = 2,
    BDD_ARENA_OVERFLOW     = 3
}

struct BddNode {
    ubyte  varIdx = 0xFF; // 0..31 for internal nodes, 0xFF for terminals
    ubyte  pad    = 0;
    ushort lo     = 0;
    ushort hi     = 0;
}
static assert(BddNode.sizeof <= 8);

struct IteCacheEntry {
    ulong  key   = 0;
    ushort res   = 0;
    bool   valid = false;
}

struct BddVarMeta {
    bool     inUse = false;
    bool     isControlledActuator = false;
    bool     defaultSafeVal = false;
    char[32] name = 0;
    char[64] gvlTag = 0;
    char[48] spokenWhenZero = 0;
    char[48] spokenWhenOne  = 0;
}

struct BddLiteral {
    ubyte varIdx = 0xFF;
    bool  value  = false;
}

struct SynthesizedGuardClause {
    bool     valid = false;
    ubyte    varIdx = 0xFF;
    bool     requiredBool = true;
    char[64] lhsSource = 0;
    char[8]  cmpOp     = 0;
    double   rhsVal    = 1.0;
    char[48] spokenGuard = 0;
}

struct BddVerificationReport {
    BddProofStatus            status = BddProofStatus.BDD_PROVEN_SAFE;
    ushort                    transitionRoot = BDD_ZERO;
    ushort                    hazardRoot     = BDD_ZERO;
    ushort                    intersectRoot  = BDD_ZERO;
    ushort                    guardedIntersectRoot = BDD_ZERO;
    uint                      proofNodes     = 0;
    double                    proofUs        = 0.0;
    char[48]                  violatedContractId = 0;
    BddLiteral[MAX_BDD_VARS]  counterexample;
    size_t                    numCounterexampleLits = 0;
    BddVarMeta[MAX_BDD_VARS]  varSnapshot;
    ubyte                     numVarsSnapshot = 0;
    SynthesizedGuardClause[2] guards;
    size_t                    numGuards = 0;
    char[200]                 spokenExplanation = 0;
    char[220]                 spokenPrompt      = 0;
    char[320]                 displaySummary    = 0;

    string statusLabel() const @nogc nothrow pure {
        final switch (status) {
            case BddProofStatus.BDD_PROVEN_SAFE:        return "BDD_PROVEN_SAFE";
            case BddProofStatus.BDD_UNSAFE_GUARD_READY: return "BDD_UNSAFE_GUARD_READY";
            case BddProofStatus.BDD_UNSAFE_BLOCKED:     return "BDD_UNSAFE_BLOCKED";
            case BddProofStatus.BDD_ARENA_OVERFLOW:     return "BDD_ARENA_OVERFLOW";
        }
    }
}

struct EcaRuleBddInput {
    char[24] actionKind = 0;
    char[64] actionTarget = 0;
    char[64] actionVal = 0;
    char[64] lhs1 = 0;
    char[12] op1  = 0;
    double   rhs1 = 0.0;
    char[8]  joinOp = 0;
    char[64] lhs2 = 0;
    char[12] op2  = 0;
    double   rhs2 = 0.0;
    char[64] guardLhs1 = 0;
    char[12] guardOp1  = 0;
    double   guardRhs1 = 0.0;
    char[64] guardLhs2 = 0;
    char[12] guardOp2  = 0;
    double   guardRhs2 = 0.0;
}

struct MultiClauseBddStep {
    char[64][8] condTags;
    char[12][8] condOps;
    double[8]   condVals = 0.0;
    bool[8]     condIsOr = false;
    size_t      numConds = 0;

    char[64][8] actTags;
    bool[8]     actVals = false;
    size_t      numActs = 0;
}

// ============================================================================
// @nogc Static Arena Reduced Ordered Binary Decision Diagram Engine
// ============================================================================
struct RobddArena {
    BddNode[MAX_BDD_NODES]            nodes;
    ushort[BDD_UNIQUE_BUCKETS]        uniqueTable;
    IteCacheEntry[BDD_ITE_CACHE_SIZE] iteCache;
    BddVarMeta[MAX_BDD_VARS]          vars;
    ushort                            nodeCount = 0;
    ubyte                             numVars   = 0;
    bool                              overflow  = false;

    void reset() @nogc nothrow pure {
        for (size_t i = 0; i < BDD_UNIQUE_BUCKETS; ++i) {
            uniqueTable[i] = BDD_INVALID;
        }
        for (size_t i = 0; i < BDD_ITE_CACHE_SIZE; ++i) {
            iteCache[i] = IteCacheEntry.init;
        }
        for (size_t i = 0; i < MAX_BDD_VARS; ++i) {
            vars[i] = BddVarMeta.init;
        }
        nodes[BDD_ZERO] = BddNode(0xFF, 0, BDD_ZERO, BDD_ZERO);
        nodes[BDD_ONE]  = BddNode(0xFF, 0, BDD_ONE,  BDD_ONE);
        nodeCount = 2;
        numVars   = 0;
        overflow  = false;

        // Seed canonical 9 industrial propositions in deterministic order
        registerStandardVar(VAR_ESTOP_ACTIVE, "estop_active", "IO.ESTOP",
            "emergency stop clear", "emergency stop is active", false, false);
        registerStandardVar(VAR_SAW_DOWN, "saw_down", "IO.SAW_DOWN",
            "saw head clear", "saw head is down", false, false);
        registerStandardVar(VAR_CLAMP_CLOSED, "clamp_closed", "CYL.MITER_CLAMP.Closed",
            "miter clamp is open", "miter clamp closed", false, true);
        registerStandardVar(VAR_GUARD_OPEN, "guard_open", "IO.GUARD_OPEN",
            "safety guard closed", "safety guard is open", false, false);
        registerStandardVar(VAR_AIR_LOW, "air_low", "IO.AIR_PRESSURE",
            "shop air nominal", "shop air is low", false, false);
        registerStandardVar(VAR_EXTEND_SOL, "extend_sol", "CYL.MITER_CLAMP.Extend",
            "extend coil off", "extend coil energized", true, false);
        registerStandardVar(VAR_RETRACT_SOL, "retract_sol", "CYL.MITER_CLAMP.Retract",
            "retract coil off", "retract coil energized", true, false);
        registerStandardVar(VAR_SPINDLE_RUN, "spindle_run", "IO.SPINDLE",
            "spindle off", "spindle energized", true, false);
        registerStandardVar(VAR_AXIS_MOVE, "axis_move", "AXIS.BACKSTOP.Move",
            "axis motion inhibited", "axis motion commanded", true, false);
    }

    private void registerStandardVar(
        ubyte idx,
        const(char)[] name,
        const(char)[] tag,
        const(char)[] spkZero,
        const(char)[] spkOne,
        bool isActuator,
        bool safeVal
    ) @nogc nothrow pure {
        if (idx >= MAX_BDD_VARS) return;
        vars[idx].inUse                = true;
        vars[idx].isControlledActuator = isActuator;
        vars[idx].defaultSafeVal       = safeVal;
        copyFixed(vars[idx].name,           name);
        copyFixed(vars[idx].gvlTag,         tag);
        copyFixed(vars[idx].spokenWhenZero, spkZero);
        copyFixed(vars[idx].spokenWhenOne,  spkOne);
        if (idx + 1 > numVars) numVars = cast(ubyte)(idx + 1);
    }

    private static bool looksLikeActuatorVarNogc(const(char)[] rawName) @nogc nothrow pure {
        return containsAsciiCI(rawName, "PUMP") ||
               containsAsciiCI(rawName, "MOTOR") ||
               containsAsciiCI(rawName, "SOL") ||
               containsAsciiCI(rawName, "VALVE") ||
               containsAsciiCI(rawName, "COIL") ||
               containsAsciiCI(rawName, "COOLANT") ||
               containsAsciiCI(rawName, "_LAMP") ||
               containsAsciiCI(rawName, ".LAMP") ||
               (rawName.length > 3 && eqIgnoreCase(rawName[0 .. 3], "DO."));
    }

    ubyte findOrRegisterVar(
        const(char)[] rawName,
        const(char)[] gvlTagHint = "",
        bool isActuator = false
    ) @nogc nothrow pure {
        if (rawName.length == 0) return 0xFF;
        bool actFlag = isActuator || looksLikeActuatorVarNogc(rawName);
        for (ubyte i = 0; i < numVars; ++i) {
            if (!vars[i].inUse) continue;
            auto nm = cstrSlice(vars[i].name.ptr, vars[i].name.length);
            if (eqIgnoreCase(nm, rawName)) {
                if (i >= 9 && actFlag) vars[i].isControlledActuator = true;
                return i;
            }
        }
        if (numVars >= MAX_BDD_VARS) {
            overflow = true;
            return 0xFF;
        }
        ubyte idx = numVars++;
        vars[idx].inUse                = true;
        vars[idx].isControlledActuator = actFlag;
        vars[idx].defaultSafeVal       = false;
        copyFixed(vars[idx].name, rawName);
        if (gvlTagHint.length > 0) {
            copyFixed(vars[idx].gvlTag, gvlTagHint);
        } else {
            copyFixed(vars[idx].gvlTag, rawName);
        }
        copyFixed(vars[idx].spokenWhenZero, rawName);
        copyFixed(vars[idx].spokenWhenOne,  rawName);
        return idx;
    }

    ushort mkNode(ubyte varIdx, ushort lo, ushort hi) @nogc nothrow pure {
        if (lo == BDD_INVALID || hi == BDD_INVALID || varIdx >= MAX_BDD_VARS) {
            overflow = true;
            return BDD_INVALID;
        }
        if (lo == hi) return lo;

        uint h = (cast(uint)varIdx * 2654435761u) ^
                 (cast(uint)lo     * 40503u)      ^
                 (cast(uint)hi     * 65537u);
        size_t mask = BDD_UNIQUE_BUCKETS - 1;
        for (size_t probe = 0; probe < BDD_UNIQUE_BUCKETS; ++probe) {
            size_t slot = (cast(size_t)h + probe) & mask;
            ushort cur  = uniqueTable[slot];
            if (cur == BDD_INVALID) {
                if (nodeCount >= MAX_BDD_NODES) {
                    overflow = true;
                    return BDD_INVALID;
                }
                ushort id = nodeCount++;
                nodes[id]         = BddNode(varIdx, 0, lo, hi);
                uniqueTable[slot] = id;
                return id;
            }
            if (nodes[cur].varIdx == varIdx && nodes[cur].lo == lo && nodes[cur].hi == hi) {
                return cur;
            }
        }
        overflow = true;
        return BDD_INVALID;
    }

    ushort bddVar(ubyte varIdx) @nogc nothrow pure {
        return mkNode(varIdx, BDD_ZERO, BDD_ONE);
    }

    ushort bddLit(ubyte varIdx, bool positive) @nogc nothrow pure {
        return positive ? mkNode(varIdx, BDD_ZERO, BDD_ONE)
                        : mkNode(varIdx, BDD_ONE,  BDD_ZERO);
    }

    ushort ite(ushort f, ushort g, ushort h) @nogc nothrow pure {
        if (f == BDD_INVALID || g == BDD_INVALID || h == BDD_INVALID) {
            overflow = true;
            return BDD_INVALID;
        }
        if (f == BDD_ONE)  return g;
        if (f == BDD_ZERO) return h;
        if (g == h)        return g;
        if (g == BDD_ONE && h == BDD_ZERO) return f;

        ulong key = (cast(ulong)f << 32) | (cast(ulong)g << 16) | cast(ulong)h;
        size_t cSlot = cast(size_t)(((key * 11400714819323198485UL) >> 53) & (BDD_ITE_CACHE_SIZE - 1));
        if (iteCache[cSlot].valid && iteCache[cSlot].key == key) {
            return iteCache[cSlot].res;
        }

        ubyte topVar = nodes[f].varIdx;
        if (nodes[g].varIdx < topVar) topVar = nodes[g].varIdx;
        if (nodes[h].varIdx < topVar) topVar = nodes[h].varIdx;
        if (topVar >= MAX_BDD_VARS) {
            overflow = true;
            return BDD_INVALID;
        }

        ushort fLo = (nodes[f].varIdx == topVar) ? nodes[f].lo : f;
        ushort fHi = (nodes[f].varIdx == topVar) ? nodes[f].hi : f;
        ushort gLo = (nodes[g].varIdx == topVar) ? nodes[g].lo : g;
        ushort gHi = (nodes[g].varIdx == topVar) ? nodes[g].hi : g;
        ushort hLo = (nodes[h].varIdx == topVar) ? nodes[h].lo : h;
        ushort hHi = (nodes[h].varIdx == topVar) ? nodes[h].hi : h;

        ushort rLo = ite(fLo, gLo, hLo);
        ushort rHi = ite(fHi, gHi, hHi);
        ushort res = mkNode(topVar, rLo, rHi);
        if (res != BDD_INVALID) {
            iteCache[cSlot] = IteCacheEntry(key, res, true);
        }
        return res;
    }

    ushort bddNot(ushort f) @nogc nothrow pure { return ite(f, BDD_ZERO, BDD_ONE); }
    ushort bddAnd(ushort f, ushort g) @nogc nothrow pure { return ite(f, g, BDD_ZERO); }
    ushort bddOr(ushort f, ushort g) @nogc nothrow pure { return ite(f, BDD_ONE, g); }
    ushort bddXor(ushort f, ushort g) @nogc nothrow pure { return ite(f, bddNot(g), g); }
    ushort bddImplies(ushort f, ushort g) @nogc nothrow pure { return ite(f, g, BDD_ONE); }

    ushort bddRestrict(ushort f, ubyte varIdx, bool val) @nogc nothrow pure {
        if (f == BDD_ZERO || f == BDD_ONE || f == BDD_INVALID || varIdx >= MAX_BDD_VARS) return f;
        ubyte v = nodes[f].varIdx;
        if (v > varIdx)  return f;
        if (v == varIdx) return val ? nodes[f].hi : nodes[f].lo;
        ushort rLo = bddRestrict(nodes[f].lo, varIdx, val);
        ushort rHi = bddRestrict(nodes[f].hi, varIdx, val);
        return mkNode(v, rLo, rHi);
    }

    ushort bddExists(ushort f, ubyte varIdx) @nogc nothrow pure {
        ushort c0 = bddRestrict(f, varIdx, false);
        ushort c1 = bddRestrict(f, varIdx, true);
        return bddOr(c0, c1);
    }

    bool evalAssignment(ushort root, uint bitmask) const @nogc nothrow pure {
        ushort cur = root;
        for (uint guard = 0; guard <= MAX_BDD_VARS; ++guard) {
            if (cur == BDD_ZERO) return false;
            if (cur == BDD_ONE)  return true;
            if (cur >= nodeCount) return false;
            ubyte v = nodes[cur].varIdx;
            if (v >= MAX_BDD_VARS) return false;
            bool bit = ((bitmask >> v) & 1u) != 0;
            cur = bit ? nodes[cur].hi : nodes[cur].lo;
        }
        return false;
    }

    size_t extractShortestSatPathNogc(
        ushort root,
        ref BddLiteral[MAX_BDD_VARS] outPath
    ) const @nogc nothrow pure {
        if (root == BDD_ZERO || root == BDD_INVALID || root >= nodeCount) return 0;
        if (root == BDD_ONE) return 0;

        enum ushort INF_DIST = 0x7FFF;
        ushort[MAX_BDD_NODES] dist;
        ubyte[MAX_BDD_NODES]  pickHi;
        for (size_t i = 0; i < nodeCount; ++i) {
            dist[i]   = INF_DIST;
            pickHi[i] = 0;
        }
        dist[BDD_ZERO] = INF_DIST;
        dist[BDD_ONE]  = 0;

        for (ushort id = 2; id < nodeCount; ++id) {
            ushort lo = nodes[id].lo;
            ushort hi = nodes[id].hi;
            ushort dLo = (lo < nodeCount && dist[lo] < INF_DIST) ? cast(ushort)(1 + dist[lo]) : INF_DIST;
            ushort dHi = (hi < nodeCount && dist[hi] < INF_DIST) ? cast(ushort)(1 + dist[hi]) : INF_DIST;
            if (dLo <= dHi) {
                dist[id]   = dLo;
                pickHi[id] = 0;
            } else {
                dist[id]   = dHi;
                pickHi[id] = 1;
            }
        }

        if (dist[root] >= INF_DIST) return 0;

        size_t nLits = 0;
        ushort cur   = root;
        for (size_t step = 0; step < MAX_BDD_VARS && cur >= 2 && cur < nodeCount; ++step) {
            bool takeHi = (pickHi[cur] != 0);
            outPath[nLits++] = BddLiteral(nodes[cur].varIdx, takeHi);
            cur = takeHi ? nodes[cur].hi : nodes[cur].lo;
        }
        return nLits;
    }
}

// ============================================================================
// @nogc Boolean Formula Parser (`&`, `&&`, `AND`, `|`, `||`, `OR`, `!`, `~`, `NOT`)
// ============================================================================
private struct ExprCursor {
    const(char)[] src;
    size_t        pos = 0;
    bool          err = false;
}

private void skipWsNogc(ref ExprCursor c) @nogc nothrow pure {
    while (c.pos < c.src.length) {
        char ch = c.src[c.pos];
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') c.pos++;
        else break;
    }
}

private bool isIdentCharNogc(char ch) @nogc nothrow pure {
    return (ch >= 'a' && ch <= 'z') ||
           (ch >= 'A' && ch <= 'Z') ||
           (ch >= '0' && ch <= '9') ||
           ch == '_' || ch == '.';
}

private bool matchKeywordOpNogc(ref ExprCursor c, const(char)[] kw) @nogc nothrow pure {
    skipWsNogc(c);
    if (c.pos + kw.length > c.src.length) return false;
    if (!eqIgnoreCase(c.src[c.pos .. c.pos + kw.length], kw)) return false;
    if (c.pos + kw.length < c.src.length && isIdentCharNogc(c.src[c.pos + kw.length])) return false;
    c.pos += kw.length;
    return true;
}

private ushort parseOrExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 16) { c.err = true; return BDD_INVALID; }
    ushort lhs = parseAndExprNogc(arena, c, depth + 1);
    while (!c.err) {
        skipWsNogc(c);
        bool isOr = false;
        if (c.pos + 1 < c.src.length && c.src[c.pos] == '|' && c.src[c.pos + 1] == '|') {
            c.pos += 2;
            isOr = true;
        } else if (c.pos < c.src.length && c.src[c.pos] == '|') {
            c.pos += 1;
            isOr = true;
        } else if (matchKeywordOpNogc(c, "OR")) {
            isOr = true;
        }
        if (!isOr) break;
        ushort rhs = parseAndExprNogc(arena, c, depth + 1);
        lhs = arena.bddOr(lhs, rhs);
    }
    return lhs;
}

private ushort parseAndExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 16) { c.err = true; return BDD_INVALID; }
    ushort lhs = parseUnaryExprNogc(arena, c, depth + 1);
    while (!c.err) {
        skipWsNogc(c);
        bool isAnd = false;
        if (c.pos + 1 < c.src.length && c.src[c.pos] == '&' && c.src[c.pos + 1] == '&') {
            c.pos += 2;
            isAnd = true;
        } else if (c.pos < c.src.length && c.src[c.pos] == '&') {
            c.pos += 1;
            isAnd = true;
        } else if (matchKeywordOpNogc(c, "AND")) {
            isAnd = true;
        }
        if (!isAnd) break;
        ushort rhs = parseUnaryExprNogc(arena, c, depth + 1);
        lhs = arena.bddAnd(lhs, rhs);
    }
    return lhs;
}

private ushort parseUnaryExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 20) { c.err = true; return BDD_INVALID; }
    skipWsNogc(c);
    if (c.pos < c.src.length && (c.src[c.pos] == '!' || c.src[c.pos] == '~')) {
        c.pos++;
        ushort sub = parseUnaryExprNogc(arena, c, depth + 1);
        return arena.bddNot(sub);
    }
    if (matchKeywordOpNogc(c, "NOT")) {
        ushort sub = parseUnaryExprNogc(arena, c, depth + 1);
        return arena.bddNot(sub);
    }
    if (c.pos < c.src.length && c.src[c.pos] == '(') {
        c.pos++;
        ushort inner = parseOrExprNogc(arena, c, depth + 1);
        skipWsNogc(c);
        if (c.pos < c.src.length && c.src[c.pos] == ')') {
            c.pos++;
        } else {
            c.err = true;
            return BDD_INVALID;
        }
        return inner;
    }

    skipWsNogc(c);
    size_t start = c.pos;
    while (c.pos < c.src.length && isIdentCharNogc(c.src[c.pos])) {
        c.pos++;
    }
    if (c.pos == start) {
        c.err = true;
        return BDD_INVALID;
    }
    auto tok = c.src[start .. c.pos];
    if (tok == "0" || eqIgnoreCase(tok, "false")) return BDD_ZERO;
    if (tok == "1" || eqIgnoreCase(tok, "true"))  return BDD_ONE;

    ubyte v = 0xFF;
    bool pos = true;
    if (mapTagClauseToBddLiteralNogc(arena, tok, "==", 1.0, false, v, pos) && v < MAX_BDD_VARS) {
        return arena.bddLit(v, pos);
    }
    v = arena.findOrRegisterVar(tok);
    if (v == 0xFF) {
        c.err = true;
        return BDD_INVALID;
    }
    return arena.bddVar(v);
}

ushort compileBooleanFormulaNogc(ref RobddArena arena, const(char)[] expr) @nogc nothrow pure {
    ExprCursor cur;
    cur.src = expr;
    cur.pos = 0;
    ushort root = parseOrExprNogc(arena, cur, 0);
    skipWsNogc(cur);
    if (cur.err || cur.pos != cur.src.length) return BDD_INVALID;
    return root;
}

// ============================================================================
// Tag / Clause -> Canonical ROBDD Proposition Mapping (@nogc nothrow)
// ============================================================================
private bool containsAsciiCI(const(char)[] hay, const(char)[] needle) @nogc nothrow pure {
    if (needle.length == 0 || hay.length < needle.length) return false;
    for (size_t i = 0; i + needle.length <= hay.length; ++i) {
        if (eqIgnoreCase(hay[i .. i + needle.length], needle)) return true;
    }
    return false;
}

private bool endsWithAsciiCI(const(char)[] hay, const(char)[] suffix) @nogc nothrow pure {
    if (hay.length < suffix.length) return false;
    return eqIgnoreCase(hay[hay.length - suffix.length .. $], suffix);
}

private const(char)[] stripSourcePrefixNogc(const(char)[] raw) @nogc nothrow pure {
    if (raw.length > 4 && (eqIgnoreCase(raw[0 .. 4], "GVL:") || eqIgnoreCase(raw[0 .. 4], "TAG:"))) {
        return raw[4 .. $];
    }
    if (raw.length > 5 && eqIgnoreCase(raw[0 .. 5], "PROP:")) {
        return raw[5 .. $];
    }
    if (raw.length > 2 && eqIgnoreCase(raw[0 .. 2], "g.")) {
        return raw[2 .. $];
    }
    return raw;
}

private bool evalThresholdAsPositiveBoolNogc(const(char)[] cmpOp, double rhsVal) @nogc nothrow pure {
    if (cmpOp == "==") return fabs(rhsVal) >= 0.5;
    if (cmpOp == "!=") return fabs(rhsVal) < 0.5;
    if (cmpOp == ">" || cmpOp == ">=") return rhsVal >= 0.0;
    if (cmpOp == "<" || cmpOp == "<=") return false;
    return fabs(rhsVal) >= 0.5;
}

bool mapTagClauseToBddLiteralNogc(
    ref RobddArena arena,
    const(char)[] rawTag,
    const(char)[] cmpOp,
    double rhsVal,
    bool isActuatorWrite,
    out ubyte varIdxOut,
    out bool boolValOut
) @nogc nothrow pure {
    varIdxOut  = 0xFF;
    boolValOut = true;
    auto clean = stripSourcePrefixNogc(rawTag);
    if (clean.length == 0) return false;

    bool posState = evalThresholdAsPositiveBoolNogc(cmpOp, rhsVal);

    // 1. E-Stop propositions
    if (containsAsciiCI(clean, "ESTOP") || containsAsciiCI(clean, "E_STOP")) {
        bool invertedOk = containsAsciiCI(clean, "ESTOP_OK") || containsAsciiCI(clean, "E_STOP_OK") ||
                          containsAsciiCI(clean, "ESTOP_CLEAR");
        varIdxOut  = VAR_ESTOP_ACTIVE;
        boolValOut = invertedOk ? !posState : posState;
        return true;
    }

    // 2. Saw / Tool head down sensor
    if (containsAsciiCI(clean, "SAW_DOWN") || containsAsciiCI(clean, "HEAD_DOWN") ||
        containsAsciiCI(clean, "SAW_HEAD.Extended") || containsAsciiCI(clean, "SAW_HEAD_Extended") ||
        containsAsciiCI(clean, "BLADE_DOWN")) {
        varIdxOut  = VAR_SAW_DOWN;
        boolValOut = posState;
        return true;
    }
    if (containsAsciiCI(clean, "SAW_UP") || containsAsciiCI(clean, "SAW_CLEAR") ||
        containsAsciiCI(clean, "HEAD_UP")) {
        varIdxOut  = VAR_SAW_DOWN;
        boolValOut = !posState;
        return true;
    }

    // 3. Clamp closed / open feedback sensors (distinct from Extend/Retract coils!)
    if (!endsWithAsciiCI(clean, ".Extend") && !endsWithAsciiCI(clean, ".Retract") &&
        !endsWithAsciiCI(clean, "_Extend") && !endsWithAsciiCI(clean, "_Retract") &&
        !endsWithAsciiCI(clean, "_EXTEND") && !endsWithAsciiCI(clean, "_RETRACT")) {
        if (containsAsciiCI(clean, "CLAMP") &&
            (containsAsciiCI(clean, "CLOSED") || containsAsciiCI(clean, "LOCKED") ||
             containsAsciiCI(clean, "CLAMPED") || eqIgnoreCase(clean, "clamp_closed"))) {
            varIdxOut  = VAR_CLAMP_CLOSED;
            boolValOut = posState;
            return true;
        }
        if (containsAsciiCI(clean, "CLAMP") &&
            (containsAsciiCI(clean, "OPEN") || containsAsciiCI(clean, "UNCLAMP"))) {
            varIdxOut  = VAR_CLAMP_CLOSED;
            boolValOut = !posState;
            return true;
        }
    }

    // 4. Safety guard door
    if (containsAsciiCI(clean, "GUARD_OPEN") || eqIgnoreCase(clean, "guard_open")) {
        varIdxOut  = VAR_GUARD_OPEN;
        boolValOut = posState;
        return true;
    }
    if (containsAsciiCI(clean, "GUARD_CLOSED")) {
        varIdxOut  = VAR_GUARD_OPEN;
        boolValOut = !posState;
        return true;
    }

    // 5. Shop air pressure
    if (containsAsciiCI(clean, "AIR_PRESSURE") || eqIgnoreCase(clean, "air_low")) {
        varIdxOut = VAR_AIR_LOW;
        if (eqIgnoreCase(clean, "air_low")) {
            boolValOut = posState;
        } else if (cmpOp == "<" || cmpOp == "<=") {
            boolValOut = true;
        } else if (cmpOp == ">" || cmpOp == ">=") {
            boolValOut = false;
        } else {
            boolValOut = (rhsVal < 70.0);
        }
        return true;
    }

    // 6. Dual-acting cylinder opposing solenoid coils
    if (endsWithAsciiCI(clean, ".Extend") || endsWithAsciiCI(clean, "_Extend") ||
        endsWithAsciiCI(clean, "_EXTEND") || eqIgnoreCase(clean, "extend_sol") ||
        containsAsciiCI(clean, "EXTEND_SOL") || containsAsciiCI(clean, "EXTEND_COIL")) {
        varIdxOut  = VAR_EXTEND_SOL;
        boolValOut = posState;
        return true;
    }
    if (endsWithAsciiCI(clean, ".Retract") || endsWithAsciiCI(clean, "_Retract") ||
        endsWithAsciiCI(clean, "_RETRACT") || eqIgnoreCase(clean, "retract_sol") ||
        containsAsciiCI(clean, "RETRACT_SOL") || containsAsciiCI(clean, "RETRACT_COIL")) {
        varIdxOut  = VAR_RETRACT_SOL;
        boolValOut = posState;
        return true;
    }

    // 7. Spindle / Saw blade motor actuation
    if ((containsAsciiCI(clean, "SPINDLE") || containsAsciiCI(clean, "SAW_MOTOR") || containsAsciiCI(clean, "BLADE_MOTOR")) &&
        !containsAsciiCI(clean, "SPINDLE_RUNNING") && !containsAsciiCI(clean, "RPM") && !containsAsciiCI(clean, "LOAD")) {
        varIdxOut  = VAR_SPINDLE_RUN;
        boolValOut = posState;
        return true;
    }

    // 8. Axis motion command bits
    if (endsWithAsciiCI(clean, ".Move") || endsWithAsciiCI(clean, ".MoveAbs") ||
        endsWithAsciiCI(clean, "_Move") || endsWithAsciiCI(clean, "_MoveAbs") ||
        endsWithAsciiCI(clean, ".JogFwd") || endsWithAsciiCI(clean, ".JogRev") ||
        endsWithAsciiCI(clean, "_JogFwd") || endsWithAsciiCI(clean, "_JogRev") ||
        eqIgnoreCase(clean, "axis_move")) {
        varIdxOut  = VAR_AXIS_MOVE;
        boolValOut = posState;
        return true;
    }

    // 9. Dynamic proposition for custom cartridge contracts & user sensor tags
    ubyte dynIdx = arena.findOrRegisterVar(clean, rawTag, isActuatorWrite);
    if (dynIdx == 0xFF) return false;
    varIdxOut  = dynIdx;
    boolValOut = posState;
    return true;
}

// ============================================================================
// IMMUTABLE Factory Plant Safety Contracts (Cannot Be Disabled or Overwritten)
// ============================================================================
struct BuiltinContractSpec {
    const(char)[] id;
    const(char)[] expr;
    const(char)[] spokenHazard;
    const(char)[] guard1Var;
    int           guard1Val;
    const(char)[] guard1Tag;
    const(char)[] guard1Spoken;
    const(char)[] guard2Var;
    int           guard2Val;
    const(char)[] guard2Tag;
    const(char)[] guard2Spoken;
}

immutable BuiltinContractSpec[3] IMMUTABLE_FACTORY_SAFETY_CONTRACTS = [
    BuiltinContractSpec(
        "SOLENOID_OPPOSING_COILS",
        "extend_sol & retract_sol",
        "Unsafe: opposing extend and retract solenoid coils could energize simultaneously.",
        "retract_sol", 0, "CYL.MITER_CLAMP.Retract", "retract coil off",
        "", 0, "", ""
    ),
    BuiltinContractSpec(
        "SPINDLE_CLAMP_OPEN",
        "spindle_run & !clamp_closed",
        "Unsafe: spindle could energize while miter clamp is open.",
        "clamp_closed", 1, "CYL.MITER_CLAMP.Closed", "miter clamp closed",
        "", 0, "", ""
    ),
    BuiltinContractSpec(
        "AXIS_MOVE_SAW_OR_ESTOP",
        "axis_move & (saw_down | estop_active)",
        "Unsafe: axis could move while saw head is down or emergency stop is active.",
        "saw_down", 0, "IO.SAW_DOWN", "saw head clear",
        "estop_active", 0, "IO.ESTOP", "emergency stop clear"
    )
];

bool isImmutableFactoryContractId(const(char)[] id) @nogc nothrow pure {
    for (size_t i = 0; i < IMMUTABLE_FACTORY_SAFETY_CONTRACTS.length; ++i) {
        if (eqIgnoreCase(id, IMMUTABLE_FACTORY_SAFETY_CONTRACTS[i].id)) return true;
    }
    return false;
}

private struct CompiledContractSlot {
    bool      valid = false;
    ushort    hazardBdd = BDD_ZERO;
    char[48]  contractId = 0;
    char[180] spokenHazard = 0;
    char[32]  guard1Var = 0;
    int       guard1Val = 1;
    char[64]  guard1Tag = 0;
    char[48]  guard1Spoken = 0;
    char[32]  guard2Var = 0;
    int       guard2Val = 0;
    char[64]  guard2Tag = 0;
    char[48]  guard2Spoken = 0;
}

/// Compiles `ImmutablePlantHazards U StationSafetyContracts`.
/// Factory contracts are ALWAYS compiled first and unioned unconditionally; any custom
/// contract attempting to shadow or disable a factory ID is ignored.
private size_t compileActiveContractsNogc(
    ref RobddArena arena,
    const(SafetyContractRecord)[] stationContracts,
    ref CompiledContractSlot[16] outSlots,
    out ushort unionHazardOut
) @nogc nothrow pure {
    unionHazardOut = BDD_ZERO;
    size_t n = 0;

    // 1. Always compile IMMUTABLE factory plant hazards first
    for (size_t i = 0; i < IMMUTABLE_FACTORY_SAFETY_CONTRACTS.length && n < outSlots.length; ++i) {
        auto fc = &IMMUTABLE_FACTORY_SAFETY_CONTRACTS[i];
        ushort hb = compileBooleanFormulaNogc(arena, fc.expr);
        if (hb == BDD_INVALID) continue;
        auto sl = &outSlots[n++];
        sl.valid     = true;
        sl.hazardBdd = hb;
        copyFixed(sl.contractId,   fc.id);
        copyFixed(sl.spokenHazard, fc.spokenHazard);
        copyFixed(sl.guard1Var,    fc.guard1Var);
        sl.guard1Val = fc.guard1Val;
        copyFixed(sl.guard1Tag,    fc.guard1Tag);
        copyFixed(sl.guard1Spoken, fc.guard1Spoken);
        copyFixed(sl.guard2Var,    fc.guard2Var);
        sl.guard2Val = fc.guard2Val;
        copyFixed(sl.guard2Tag,    fc.guard2Tag);
        copyFixed(sl.guard2Spoken, fc.guard2Spoken);
        unionHazardOut = arena.bddOr(unionHazardOut, hb);
    }

    // 2. Union enabled custom station contracts (never allowing overrides of factory IDs)
    for (size_t i = 0; i < stationContracts.length && n < outSlots.length; ++i) {
        const auto sc = &stationContracts[i];
        auto scId = cstrSlice(sc.contractId.ptr, sc.contractId.length);
        if (scId.length == 0 || isImmutableFactoryContractId(scId)) continue;
        if (sc.enabled == 0) continue;
        auto expr = cstrSlice(sc.hazardExpr.ptr, sc.hazardExpr.length);
        if (expr.length == 0) continue;
        ushort hb = compileBooleanFormulaNogc(arena, expr);
        if (hb == BDD_INVALID) continue;
        auto sl = &outSlots[n++];
        sl.valid     = true;
        sl.hazardBdd = hb;
        copyFixed(sl.contractId,   scId);
        copyFixed(sl.spokenHazard, cstrSlice(sc.spokenHazard.ptr, sc.spokenHazard.length));
        copyFixed(sl.guard1Var,    cstrSlice(sc.preferredGuardVar.ptr, sc.preferredGuardVar.length));
        sl.guard1Val = sc.preferredGuardVal;
        copyFixed(sl.guard1Tag,    cstrSlice(sc.preferredGuardTag.ptr, sc.preferredGuardTag.length));
        copyFixed(sl.guard1Spoken, cstrSlice(sc.preferredGuardSpoken.ptr, sc.preferredGuardSpoken.length));
        copyFixed(sl.guard2Var,    cstrSlice(sc.secondaryGuardVar.ptr, sc.secondaryGuardVar.length));
        sl.guard2Val = sc.secondaryGuardVal;
        copyFixed(sl.guard2Tag,    cstrSlice(sc.secondaryGuardTag.ptr, sc.secondaryGuardTag.length));
        copyFixed(sl.guard2Spoken, cstrSlice(sc.secondaryGuardSpoken.ptr, sc.secondaryGuardSpoken.length));
        unionHazardOut = arena.bddOr(unionHazardOut, hb);
    }
    return n;
}

private bool parseActionBoolValNogc(const(char)[] valStr) @nogc nothrow pure {
    if (valStr.length == 0) return true;
    if (valStr == "0" || valStr == "0.0" || eqIgnoreCase(valStr, "false") || eqIgnoreCase(valStr, "off")) return false;
    return true;
}

private void pushGuardCandidateNogc(
    ref RobddArena arena,
    const(char)[] varName,
    int reqIntVal,
    const(char)[] tagHint,
    const(char)[] spokenHint,
    ref SynthesizedGuardClause[2] guards,
    ref size_t numGuards
) @nogc nothrow pure {
    if (varName.length == 0 || numGuards >= guards.length) return;
    ubyte vIdx = arena.findOrRegisterVar(varName, tagHint);
    if (vIdx == 0xFF) return;
    for (size_t i = 0; i < numGuards; ++i) {
        if (guards[i].valid && guards[i].varIdx == vIdx) return;
    }
    auto g = &guards[numGuards++];
    g.valid        = true;
    g.varIdx       = vIdx;
    g.requiredBool = (reqIntVal != 0);
    if (tagHint.length > 0) {
        copyFixed(g.lhsSource, tagHint);
    } else {
        copyFixed(g.lhsSource, cstrSlice(arena.vars[vIdx].gvlTag.ptr, arena.vars[vIdx].gvlTag.length));
    }
    copyFixed(g.cmpOp, "==");
    g.rhsVal = g.requiredBool ? 1.0 : 0.0;
    if (spokenHint.length > 0) {
        copyFixed(g.spokenGuard, spokenHint);
    } else {
        auto spkFallback = g.requiredBool
            ? cstrSlice(arena.vars[vIdx].spokenWhenOne.ptr, arena.vars[vIdx].spokenWhenOne.length)
            : cstrSlice(arena.vars[vIdx].spokenWhenZero.ptr, arena.vars[vIdx].spokenWhenZero.length);
        copyFixed(g.spokenGuard, spkFallback);
    }
}

private void snapshotArenaVarsToReport(const ref RobddArena arena, ref BddVerificationReport rep) @nogc nothrow pure {
    rep.numVarsSnapshot = arena.numVars;
    for (ubyte i = 0; i < arena.numVars && i < MAX_BDD_VARS; ++i) {
        rep.varSnapshot[i] = arena.vars[i];
    }
}

// ============================================================================
// Core @nogc Verifier for ECA / Interlock / Block Transitions
// ============================================================================
BddVerificationReport verifyMultiClauseStepNogc(
    const ref MultiClauseBddStep step,
    const(SafetyContractRecord)[] stationContracts = null
) @nogc nothrow {
    BddVerificationReport rep;
    MonoTime t0 = MonoTime.currTime;

    RobddArena arena;
    arena.reset();

    CompiledContractSlot[16] contracts;
    ushort totalHazard = BDD_ZERO;
    size_t numContracts = compileActiveContractsNogc(arena, stationContracts, contracts, totalHazard);
    rep.hazardRoot = totalHazard;

    if (step.numActs == 0) {
        rep.status        = BddProofStatus.BDD_PROVEN_SAFE;
        rep.intersectRoot = BDD_ZERO;
        rep.proofNodes    = arena.nodeCount;
        rep.proofUs       = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        snapshotArenaVarsToReport(arena, rep);
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (0 actuator writes, %u nodes, %.1f us)", rep.proofNodes, rep.proofUs);
        copyFixed(rep.spokenExplanation, "Transition verified safe.");
        return rep;
    }

    bool[MAX_BDD_VARS] touchedVar = false;
    bool[MAX_BDD_VARS] commandedActVar = false;

    // 1. Encode guard/branch conditions
    ushort condBdd = BDD_ONE;
    for (size_t ci = 0; ci < step.numConds && ci < step.condTags.length; ++ci) {
        auto cTag = cstrSlice(step.condTags[ci].ptr, step.condTags[ci].length);
        auto cOp  = cstrSlice(step.condOps[ci].ptr,  step.condOps[ci].length);
        if (cTag.length == 0) continue;
        ubyte cv; bool cb;
        if (mapTagClauseToBddLiteralNogc(arena, cTag, cOp, step.condVals[ci], false, cv, cb)) {
            ushort lit = arena.bddLit(cv, cb);
            touchedVar[cv] = true;
            if (ci == 0) condBdd = lit;
            else condBdd = step.condIsOr[ci] ? arena.bddOr(condBdd, lit) : arena.bddAnd(condBdd, lit);
        }
    }

    // 2. Encode commanded post-state actuator outputs
    ushort transBdd = condBdd;
    ubyte primaryActVar = 0xFF;
    for (size_t ai = 0; ai < step.numActs && ai < step.actTags.length; ++ai) {
        auto aTag = cstrSlice(step.actTags[ai].ptr, step.actTags[ai].length);
        if (aTag.length == 0) continue;
        ubyte av = 0xFF;
        bool  ab = step.actVals[ai];
        if (mapTagClauseToBddLiteralNogc(arena, aTag, "==", step.actVals[ai] ? 1.0 : 0.0, true, av, ab) && av < MAX_BDD_VARS) {
            transBdd = arena.bddAnd(arena.bddExists(transBdd, av), arena.bddLit(av, ab));
            touchedVar[av]      = true;
            commandedActVar[av] = true;
            if (primaryActVar == 0xFF) primaryActVar = av;
        }
    }

    // 3. Frame axiom: uncommanded controlled actuators remain in default safe state (0),
    //    while uncontrolled plant sensors remain free in {0, 1}
    for (ubyte v = 0; v < arena.numVars; ++v) {
        if (arena.vars[v].inUse && arena.vars[v].isControlledActuator && !touchedVar[v]) {
            transBdd = arena.bddAnd(transBdd, arena.bddLit(v, arena.vars[v].defaultSafeVal));
        }
    }

    rep.transitionRoot = transBdd;
    ushort inter = arena.bddAnd(transBdd, totalHazard);
    rep.intersectRoot = inter;

    if (arena.overflow || inter == BDD_INVALID) {
        rep.status     = BddProofStatus.BDD_ARENA_OVERFLOW;
        rep.proofNodes = arena.nodeCount;
        rep.proofUs    = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        snapshotArenaVarsToReport(arena, rep);
        copyFixed(rep.spokenExplanation, "Safety proof arena limit reached; proposal blocked fail-safe.");
        copyFixed(rep.displaySummary,    "ROBDD: BDD_ARENA_OVERFLOW — blocked fail-safe.");
        return rep;
    }

    if (inter == BDD_ZERO) {
        rep.status     = BddProofStatus.BDD_PROVEN_SAFE;
        rep.proofNodes = arena.nodeCount;
        rep.proofUs    = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        snapshotArenaVarsToReport(arena, rep);
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (intersect=BDD_ZERO, %u nodes, %.1f us)",
            rep.proofNodes, rep.proofUs);
        copyFixed(rep.spokenExplanation, "Safety contracts proven satisfied.");
        return rep;
    }

    // 4. Unsafe transition (`inter != BDD_ZERO`): extract shortest counterexample & synthesize minimal guard
    rep.numCounterexampleLits = arena.extractShortestSatPathNogc(inter, rep.counterexample);

    const(CompiledContractSlot)* primaryViolated = null;
    for (size_t ci = 0; ci < numContracts; ++ci) {
        if (!contracts[ci].valid) continue;
        ushort ciInter = arena.bddAnd(transBdd, contracts[ci].hazardBdd);
        if (ciInter != BDD_ZERO && ciInter != BDD_INVALID) {
            if (primaryViolated is null) {
                primaryViolated = &contracts[ci];
                copyFixed(rep.violatedContractId, cstrSlice(contracts[ci].contractId.ptr, contracts[ci].contractId.length));
            }
            auto g1v = cstrSlice(contracts[ci].guard1Var.ptr, contracts[ci].guard1Var.length);
            if (g1v.length > 0) {
                ubyte gvIdx = arena.findOrRegisterVar(g1v);
                if (gvIdx < MAX_BDD_VARS && !commandedActVar[gvIdx]) {
                    pushGuardCandidateNogc(
                        arena, g1v, contracts[ci].guard1Val,
                        cstrSlice(contracts[ci].guard1Tag.ptr, contracts[ci].guard1Tag.length),
                        cstrSlice(contracts[ci].guard1Spoken.ptr, contracts[ci].guard1Spoken.length),
                        rep.guards, rep.numGuards
                    );
                } else if (gvIdx == VAR_RETRACT_SOL && commandedActVar[VAR_RETRACT_SOL] && !commandedActVar[VAR_EXTEND_SOL]) {
                    pushGuardCandidateNogc(
                        arena, "extend_sol", 0, "CYL.MITER_CLAMP.Extend", "extend coil off",
                        rep.guards, rep.numGuards
                    );
                }
            }
            auto g2v = cstrSlice(contracts[ci].guard2Var.ptr, contracts[ci].guard2Var.length);
            if (g2v.length > 0) {
                ubyte gv2Idx = arena.findOrRegisterVar(g2v);
                if (gv2Idx < MAX_BDD_VARS && !commandedActVar[gv2Idx]) {
                    pushGuardCandidateNogc(
                        arena, g2v, contracts[ci].guard2Val,
                        cstrSlice(contracts[ci].guard2Tag.ptr, contracts[ci].guard2Tag.length),
                        cstrSlice(contracts[ci].guard2Spoken.ptr, contracts[ci].guard2Spoken.length),
                        rep.guards, rep.numGuards
                    );
                }
            }
        }
    }

    if (rep.numGuards == 0) {
        for (size_t li = 0; li < rep.numCounterexampleLits; ++li) {
            ubyte v = rep.counterexample[li].varIdx;
            if (v < arena.numVars && !commandedActVar[v]) {
                bool safeBool = !rep.counterexample[li].value;
                pushGuardCandidateNogc(
                    arena,
                    cstrSlice(arena.vars[v].name.ptr, arena.vars[v].name.length),
                    safeBool ? 1 : 0,
                    cstrSlice(arena.vars[v].gvlTag.ptr, arena.vars[v].gvlTag.length),
                    "",
                    rep.guards, rep.numGuards
                );
                break;
            }
        }
    }

    ushort guardedTrans = transBdd;
    for (size_t gi = 0; gi < rep.numGuards; ++gi) {
        if (!rep.guards[gi].valid) continue;
        guardedTrans = arena.bddAnd(guardedTrans, arena.bddLit(rep.guards[gi].varIdx, rep.guards[gi].requiredBool));
    }
    ushort guardedInter = arena.bddAnd(guardedTrans, totalHazard);
    rep.guardedIntersectRoot = guardedInter;
    rep.proofNodes           = arena.nodeCount;
    rep.proofUs              = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
    snapshotArenaVarsToReport(arena, rep);

    auto spkHaz = (primaryViolated !is null)
        ? cstrSlice(primaryViolated.spokenHazard.ptr, primaryViolated.spokenHazard.length)
        : "Unsafe: transition could energize hardware while a safety permissive is open.";
    copyFixed(rep.spokenExplanation, spkHaz);

    if (rep.numGuards > 0 && guardedInter == BDD_ZERO && guardedTrans != BDD_ZERO) {
        rep.status = BddProofStatus.BDD_UNSAFE_GUARD_READY;
        auto g1Tag = cstrSlice(rep.guards[0].lhsSource.ptr, rep.guards[0].lhsSource.length);
        if (rep.numGuards == 1) {
            snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
                "[ROBDD COUNTEREXAMPLE — %.*s] %.*s | Suggested Guard: %.*s == %.0f (re-verified intersect=BDD_ZERO in %.1f us, %u nodes)",
                cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
                rep.violatedContractId.ptr,
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Tag.length, g1Tag.ptr,
                rep.guards[0].rhsVal, rep.proofUs, rep.proofNodes);
        } else {
            auto g2Tag = cstrSlice(rep.guards[1].lhsSource.ptr, rep.guards[1].lhsSource.length);
            snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
                "[ROBDD COUNTEREXAMPLE — %.*s] %.*s | Suggested Guards: %.*s == %.0f AND %.*s == %.0f (re-verified intersect=BDD_ZERO in %.1f us, %u nodes)",
                cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
                rep.violatedContractId.ptr,
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Tag.length, g1Tag.ptr, rep.guards[0].rhsVal,
                cast(int)g2Tag.length, g2Tag.ptr, rep.guards[1].rhsVal,
                rep.proofUs, rep.proofNodes);
        }
    } else {
        rep.status = BddProofStatus.BDD_UNSAFE_BLOCKED;
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "[ROBDD BLOCKED — %.*s] %.*s (intersect=%u, %u nodes, %.1f us)",
            cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
            rep.violatedContractId.ptr,
            cast(int)spkHaz.length, spkHaz.ptr,
            cast(uint)inter, rep.proofNodes, rep.proofUs);
    }
    return rep;
}

BddVerificationReport verifyEcaRuleRobddNogc(
    const ref EcaRuleBddInput rule,
    const(SafetyContractRecord)[] stationContracts = null
) @nogc nothrow {
    auto actKind = cstrSlice(rule.actionKind.ptr, rule.actionKind.length);
    auto actTgt  = cstrSlice(rule.actionTarget.ptr, rule.actionTarget.length);
    auto actVal  = cstrSlice(rule.actionVal.ptr, rule.actionVal.length);

    MultiClauseBddStep step;
    if (!eqIgnoreCase(actKind, "ANNOUNCE") && actTgt.length > 0) {
        copyFixed(step.actTags[0], actTgt);
        step.actVals[0] = eqIgnoreCase(actKind, "PULSE_GVL") ? true : parseActionBoolValNogc(actVal);
        step.numActs = 1;
    }

    auto lhs1 = cstrSlice(rule.lhs1.ptr, rule.lhs1.length);
    if (lhs1.length > 0 && step.numConds < 8) {
        size_t k = step.numConds++;
        copyFixed(step.condTags[k], lhs1);
        copyFixed(step.condOps[k],  cstrSlice(rule.op1.ptr, rule.op1.length));
        step.condVals[k] = rule.rhs1;
    }
    auto lhs2 = cstrSlice(rule.lhs2.ptr, rule.lhs2.length);
    auto jOp  = cstrSlice(rule.joinOp.ptr, rule.joinOp.length);
    if (lhs2.length > 0 && (eqIgnoreCase(jOp, "AND") || eqIgnoreCase(jOp, "OR")) && step.numConds < 8) {
        size_t k = step.numConds++;
        copyFixed(step.condTags[k], lhs2);
        copyFixed(step.condOps[k],  cstrSlice(rule.op2.ptr, rule.op2.length));
        step.condVals[k] = rule.rhs2;
        step.condIsOr[k] = eqIgnoreCase(jOp, "OR");
    }
    auto g1 = cstrSlice(rule.guardLhs1.ptr, rule.guardLhs1.length);
    if (g1.length > 0 && step.numConds < 8) {
        size_t k = step.numConds++;
        copyFixed(step.condTags[k], g1);
        copyFixed(step.condOps[k],  cstrSlice(rule.guardOp1.ptr, rule.guardOp1.length));
        step.condVals[k] = rule.guardRhs1;
    }
    auto g2 = cstrSlice(rule.guardLhs2.ptr, rule.guardLhs2.length);
    if (g2.length > 0 && step.numConds < 8) {
        size_t k = step.numConds++;
        copyFixed(step.condTags[k], g2);
        copyFixed(step.condOps[k],  cstrSlice(rule.guardOp2.ptr, rule.guardOp2.length));
        step.condVals[k] = rule.guardRhs2;
    }

    return verifyMultiClauseStepNogc(step, stationContracts);
}
