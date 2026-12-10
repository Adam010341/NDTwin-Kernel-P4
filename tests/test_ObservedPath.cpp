/**
 * @file test_ObservedPath.cpp
 * @brief A flow's `path` follows the links it was sampled on (ObservedPath.hpp).
 *
 * [Co-developed with claude code -- Adam]
 *
 * Seen on a live fabric on 2026-12-09: a rule moved a flow from spine s4 to spine s3, the links'
 * flow sets showed the move within a second, and the flow's `path` said s1-s4-s2 for the rest of
 * its life, because `path` was only the walk of the forwarding tables the kernel can read.
 *
 * The decision is a pure function, so most cases below call it directly on a graph index built
 * from a hand-made graph, with the clock as an argument. The ObservedPathRows cases go through the
 * collector: rows put in its table, one pass run, and the rows read back as the API serves them.
 *
 * The fabric is the lab's small one: s1 holds h1 (port 1) and h2 (port 2), s2 holds h3 (port 1)
 * and h4 (port 2), the spines s3 and s4 join s1 (s1 port 3 to s3, port 4 to s4) and s2 (s2 port
 * 3 to s3, port 4 to s4); s3 and s4 reach s1 on port 1 and s2 on port 2. Hosts sit on port 0 of
 * their own side. The flow is h2 -> h4 unless a case says otherwise. Chain A is s1-s4-s2, chain B
 * is s1-s3-s2.
 *
 * Every case asserts the outcome a user sees, and most also the rule that decided it (`reason`):
 * several rules refuse the same inputs, and only the reason tells which one did.
 */

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <map>
#include <memory>
#include <shared_mutex>
#include <string>
#include <thread>
#include <vector>

#include <boost/graph/adjacency_list.hpp>
#include <gtest/gtest.h>
#include <nlohmann/json.hpp>

#include "common_types/GraphTypes.hpp"
#include "common_types/SFlowType.hpp"
#include "event_system/EventBus.hpp"
#include "ndt_core/collection/Classifier.hpp"
#include "ndt_core/collection/FlowLinkUsageCollector.hpp"
#include "ndt_core/collection/ObservedPath.hpp"
#include "ndt_core/collection/TopologyAndFlowMonitor.hpp"
#include "utils/Logger.hpp"
#include "utils/Utils.hpp"

using json = nlohmann::json;
using sflow::HeldPath;
using sflow::HopRecord;
using sflow::Path;
using sflow::PathOutcome;
namespace obs = sflow::observed;

namespace sflow
{

/// Puts rows in a collector's flow table and runs one observed-path pass over them.
class ObservedPathTestPeer
{
  public:
    static void addRow(FlowLinkUsageCollector& collector, const FlowKey& key, FlowInfo info)
    {
        std::unique_lock<std::shared_mutex> lock(collector.m_flowInfoTableMutex);
        collector.m_flowInfoTable[key] = std::move(info);
    }

    static void runPass(FlowLinkUsageCollector& collector) { collector.updateObservedPaths(); }

    /// Sets every hop record of one row to @p nowSteady and leaves the rest of the row alone.
    static void refreshHops(FlowLinkUsageCollector& collector, const FlowKey& key, int64_t nowSteady)
    {
        std::unique_lock<std::shared_mutex> lock(collector.m_flowInfoTableMutex);
        const auto it = collector.m_flowInfoTable.find(key);
        if (it == collector.m_flowInfoTable.end())
        {
            return;
        }
        for (HopRecord& hop : it->second.hops)
        {
            hop.lastMs = nowSteady;
        }
    }
};

} // namespace sflow

namespace
{

// Addresses as the graph and the flow key hold them.
const uint32_t kH1 = utils::ipStringToUint32("10.0.1.1");
const uint32_t kH2 = utils::ipStringToUint32("10.0.2.2");
const uint32_t kH3 = utils::ipStringToUint32("10.0.3.3");
const uint32_t kH4 = utils::ipStringToUint32("10.0.4.4");
const uint32_t kX = utils::ipStringToUint32("10.0.9.9");
const uint32_t kY = utils::ipStringToUint32("10.0.9.10");
const uint32_t kZ = utils::ipStringToUint32("10.0.9.11");
const uint32_t kS1 = utils::ipStringToUint32("192.168.123.11");
const uint32_t kS2 = utils::ipStringToUint32("192.168.123.12");
const uint32_t kS3 = utils::ipStringToUint32("192.168.123.13");
const uint32_t kS4 = utils::ipStringToUint32("192.168.123.14");
const uint32_t kS5 = utils::ipStringToUint32("192.168.123.15");
const uint32_t kS6 = utils::ipStringToUint32("192.168.123.16");
const uint32_t kShared = utils::ipStringToUint32("192.168.123.50");
const uint32_t kNoSuchAgent = utils::ipStringToUint32("192.168.123.99");

/// Steady-clock milliseconds for the pure cases. Any value works; it is far from zero so that
/// "now - 3001" stays positive.
constexpr int64_t kNow = 1'000'000;

/// A hand-made graph, with every edge property the index reads set explicitly.
struct Fabric
{
    std::shared_ptr<Graph> graph = std::make_shared<Graph>();
    std::map<std::string, Graph::vertex_descriptor> at;

    void addSwitch(const std::string& name, uint64_t dpid, uint32_t agentIp)
    {
        const auto v = boost::add_vertex(*graph);
        (*graph)[v].vertexType = VertexType::SWITCH;
        (*graph)[v].dpid = dpid;
        (*graph)[v].deviceName = name;
        (*graph)[v].ip = {agentIp};
        at[name] = v;
    }

    void addHost(const std::string& name, uint32_t ip)
    {
        const auto v = boost::add_vertex(*graph);
        (*graph)[v].vertexType = VertexType::HOST;
        (*graph)[v].dpid = 0;
        (*graph)[v].deviceName = name;
        (*graph)[v].ip = {ip};
        at[name] = v;
    }

    void oneWay(const std::string& a, uint32_t aPort, const std::string& b, uint32_t bPort)
    {
        auto [e, added] = boost::add_edge(at.at(a), at.at(b), *graph);
        EXPECT_TRUE(added) << a << " -> " << b;
        EdgeProperties& p = (*graph)[e];
        p.srcIp = (*graph)[at.at(a)].ip;
        p.srcDpid = (*graph)[at.at(a)].dpid;
        p.srcInterface = aPort;
        p.dstIp = (*graph)[at.at(b)].ip;
        p.dstDpid = (*graph)[at.at(b)].dpid;
        p.dstInterface = bPort;
    }

    /// Both directions of one cable.
    void link(const std::string& a, uint32_t aPort, const std::string& b, uint32_t bPort)
    {
        oneWay(a, aPort, b, bPort);
        oneWay(b, bPort, a, aPort);
    }

    /// Sets the state fields of one direction of a cable; the edge stays in the graph.
    void setState(const std::string& a,
                  const std::string& b,
                  bool isUp,
                  bool isEnabled,
                  bool adminDisabled = false,
                  bool declaredDown = false)
    {
        const auto [e, found] = boost::edge(at.at(a), at.at(b), *graph);
        ASSERT_TRUE(found) << a << " -> " << b;
        (*graph)[e].isUp = isUp;
        (*graph)[e].isEnabled = isEnabled;
        (*graph)[e].adminDisabled = adminDisabled;
        (*graph)[e].declaredDown = declaredDown;
    }

    obs::PathIndex index() const { return obs::PathIndex::fromGraph(*graph); }
};

/// The lab's small fabric; without s4 (and its four links) when @p withS4 is false.
Fabric
leafSpine(bool withS4 = true)
{
    Fabric f;
    f.addSwitch("s1", 1, kS1);
    f.addSwitch("s2", 2, kS2);
    f.addSwitch("s3", 3, kS3);
    if (withS4)
    {
        f.addSwitch("s4", 4, kS4);
    }
    f.addHost("h1", kH1);
    f.addHost("h2", kH2);
    f.addHost("h3", kH3);
    f.addHost("h4", kH4);
    f.link("h1", 0, "s1", 1);
    f.link("h2", 0, "s1", 2);
    f.link("h3", 0, "s2", 1);
    f.link("h4", 0, "s2", 2);
    f.link("s1", 3, "s3", 1);
    f.link("s2", 3, "s3", 2);
    if (withS4)
    {
        f.link("s1", 4, "s4", 1);
        f.link("s2", 4, "s4", 2);
    }
    return f;
}

/// h2 -> h4 over s3, as dual-port samples (ingress and egress port on every sample).
std::vector<HopRecord>
hopsB(int64_t at)
{
    return {{kS1, 2, 3, at}, {kS3, 1, 2, at}, {kS2, 3, 2, at}};
}

/// h2 -> h4 over s4, as dual-port samples.
std::vector<HopRecord>
hopsA(int64_t at)
{
    return {{kS1, 2, 4, at}, {kS4, 1, 2, at}, {kS2, 4, 2, at}};
}

/// The two chains in the walk's encoding: the source host with the port it is attached to, each
/// switch with the port it sends on, the destination host with 0 (calFlowPathByQueried).
Path
pathB()
{
    return Path{{kH2, 2}, {1, 3}, {3, 2}, {2, 2}, {kH4, 0}};
}

Path
pathA()
{
    return Path{{kH2, 2}, {1, 4}, {4, 2}, {2, 2}, {kH4, 0}};
}

obs::Decision
decideFor(const Fabric& f,
          const std::vector<HopRecord>& hops,
          const HeldPath& held = {},
          int64_t lastFreshEvictionMs = sflow::kNoFreshEviction,
          uint32_t src = kH2,
          uint32_t dst = kH4)
{
    return obs::decide(src, dst, hops, f.index(), kNow, lastFreshEvictionMs, held);
}

/// Chain A as a pass that observed it would hold it.
HeldPath
heldA(const Fabric& f)
{
    const obs::Decision d = decideFor(f, hopsA(kNow));
    EXPECT_EQ(d.outcome, PathOutcome::Observed) << "setup: chain A on its own must be accepted";
    EXPECT_EQ(d.held.path, pathA());
    return d.held;
}

/// The JSON a row carries for @p path, written out here rather than by the code under test.
json
asRowPath(const Path& path)
{
    json out = json::array();
    for (const auto& [node, interface] : path)
    {
        out.push_back({{"node", node}, {"interface", interface}});
    }
    return out;
}

bool
hasHop(const std::vector<HopRecord>& hops, const HopRecord& wanted)
{
    return std::find(hops.begin(), hops.end(), wanted) != hops.end();
}

} // namespace

// === the decision ===============================================================================

// Both branches fresh after A was held: a fork. No decision is made; the drawing stays A.
TEST(ObservedPathDecide, AForkKeepsTheHeldChain)
{
    const Fabric f = leafSpine();
    const HeldPath held = heldA(f);

    std::vector<HopRecord> both = hopsA(kNow);
    for (const HopRecord& h : hopsB(kNow))
    {
        both.push_back(h);
    }
    const obs::Decision d = decideFor(f, both, held);

    EXPECT_EQ(d.outcome, PathOutcome::Held);
    EXPECT_EQ(d.held.path, pathA()) << "a fork must not replace the chain the flow was drawn on";
    EXPECT_EQ(d.reason, obs::Reason::Fork);
}

// W is 1000 ms, inclusive. The s1 sample alone names h2 -> s1, so its age decides.
TEST(ObservedPathDecide, AHopIsFreshForExactlyOneSecond)
{
    const Fabric f = leafSpine();

    std::vector<HopRecord> hops = hopsB(kNow);
    hops[0].lastMs = kNow - 1000;
    const obs::Decision inside = decideFor(f, hops);
    EXPECT_EQ(inside.outcome, PathOutcome::Observed) << "a sample exactly W old still counts";
    EXPECT_EQ(inside.held.path, pathB());

    hops[0].lastMs = kNow - 1001;
    const obs::Decision outside = decideFor(f, hops);
    EXPECT_EQ(outside.outcome, PathOutcome::Nothing) << "a sample older than W must not count";
    EXPECT_EQ(outside.reason, obs::Reason::NoSourceLink);
}

// A held chain ends when the flow is inactive (rule 1), or when one of its links leaves the
//    graph (rule 2) -- and in that pass the samples still decide (rule 2 goes on to rule 3).
TEST(ObservedPathDecide, AHeldChainEndsWhenTheFlowIsInactiveOrALinkOfItLeavesTheGraph)
{
    const Fabric f = leafSpine();
    const HeldPath held = heldA(f);

    // Inactive: the newest sample is 3001 ms old.
    const obs::Decision gone = decideFor(f, hopsA(kNow - 3001), held);
    EXPECT_EQ(gone.outcome, PathOutcome::Nothing);
    EXPECT_TRUE(gone.held.empty()) << "an inactive flow must not keep its held chain";
    EXPECT_EQ(gone.reason, obs::Reason::Inactive);

    // At exactly 3000 ms the flow is still active: nothing is fresh, so the chain is held.
    const obs::Decision still = decideFor(f, hopsA(kNow - 3000), held);
    EXPECT_EQ(still.outcome, PathOutcome::Held);
    EXPECT_EQ(still.held.path, pathA());

    // s4 and its links leave the graph. Chain B is fully sampled: accepted in the same pass.
    const Fabric noS4 = leafSpine(false);
    const obs::Decision moved = decideFor(noS4, hopsB(kNow), held);
    EXPECT_TRUE(moved.heldLinkGone);
    EXPECT_EQ(moved.outcome, PathOutcome::Observed)
        << "dropping the held chain must not end the pass: the samples still decide";
    EXPECT_EQ(moved.held.path, pathB());

    // s4 leaves the graph and only h2 -> s1 -> s3 is sampled: nothing is held any more.
    const obs::Decision dropped = decideFor(noS4, {{kS1, 2, 3, kNow}}, held);
    EXPECT_TRUE(dropped.heldLinkGone);
    EXPECT_EQ(dropped.outcome, PathOutcome::Nothing)
        << "a chain with a link the graph no longer has must not be held";
    EXPECT_TRUE(dropped.held.empty());
}

// A fresh link that is not on the chain (s4 -> s2, sampled arriving at s2 port 4).
TEST(ObservedPathDecide, AFreshLinkOffTheChainIsNotAccepted)
{
    const Fabric f = leafSpine();
    std::vector<HopRecord> hops = hopsB(kNow);
    hops.push_back({kS2, 4, 0, kNow});

    const obs::Decision d = decideFor(f, hops);
    EXPECT_EQ(d.outcome, PathOutcome::Nothing);
    EXPECT_EQ(d.reason, obs::Reason::UnusedLink);
}

// Samples with one port only (the link-telemetry shape: ingress samples, and an egress sample
//    on the host-facing port), plus samples that name no link at all.
TEST(ObservedPathDecide, AHopThatNamesNoLinkIsIgnoredAndAOneSidedHopStillCounts)
{
    const Fabric f = leafSpine();
    const std::vector<HopRecord> hops = {
        {kS1, 2, 0, kNow},         // arrives at s1 from h2
        {kS1, 9, 7, kNow},         // ports with no link on them
        {kNoSuchAgent, 1, 2, kNow}, // an agent the graph does not have
        {kS3, 1, 0, kNow},         // arrives at s3 from s1
        {kS2, 3, 0, kNow},         // arrives at s2 from s3
        {kS2, 0, 2, kNow},         // leaves s2 for h4, no ingress port
    };

    const obs::Decision d = decideFor(f, hops);
    EXPECT_EQ(d.outcome, PathOutcome::Observed);
    EXPECT_EQ(d.held.path, pathB());
}

// Two hosts on one switch: one sample, two links.
TEST(ObservedPathDecide, TwoHostsOnOneSwitchAreAChainOfTwoLinks)
{
    const Fabric f = leafSpine();
    const obs::Decision d = decideFor(f, {{kS1, 1, 2, kNow}}, {}, sflow::kNoFreshEviction, kH1, kH2);
    EXPECT_EQ(d.outcome, PathOutcome::Observed);
    EXPECT_EQ(d.held.path, (Path{{kH1, 1}, {1, 2}, {kH2, 0}}));
}

// The chain is written exactly as the walk writes the same route, in both directions and for
//     both sample shapes.
TEST(ObservedPathDecide, TheChainIsWrittenAsTheWalkWritesTheSameRoute)
{
    const Fabric f = leafSpine();

    EXPECT_EQ(decideFor(f, hopsB(kNow)).held.path, pathB()) << "dual-port samples";

    const std::vector<HopRecord> linkMode = {
        {kS1, 2, 0, kNow}, {kS3, 1, 0, kNow}, {kS2, 3, 0, kNow}, {kS2, 0, 2, kNow}};
    EXPECT_EQ(decideFor(f, linkMode).held.path, pathB()) << "one-sided samples";

    // h4 -> h2 over s4: s2 sends on 4, s4 on 1, s1 on 2.
    const std::vector<HopRecord> back = {{kS2, 2, 4, kNow}, {kS4, 2, 1, kNow}, {kS1, 4, 2, kNow}};
    const obs::Decision d = decideFor(f, back, {}, sflow::kNoFreshEviction, kH4, kH2);
    ASSERT_EQ(d.outcome, PathOutcome::Observed);
    EXPECT_EQ(d.held.path, (Path{{kH4, 2}, {2, 4}, {4, 1}, {1, 2}, {kH2, 0}}));
}

// W fits inside the active window, so rule 4 can never accept a flow rule 1 calls inactive. A
// runtime check rather than a static_assert: another gate mutates the active window to 0, and a
// static_assert would turn that mutant into a build failure instead of a red test.
TEST(ObservedPathDecide, TheWindowFitsInTheActiveWindow)
{
    EXPECT_LE(sflow::kObservedPathWindowMs, sflow::kFlowActiveWindowMs);
}

// The four held-chain cases below share one shape: chain A held, the flow still active, nothing
// sampled in the last second, and one state of the link s1 -> s4, which stays in the graph.
static obs::Decision
heldAfter(Fabric& f,
          bool isUp,
          bool isEnabled,
          bool adminDisabled = false,
          bool declaredDown = false)
{
    const HeldPath held = heldA(f);
    f.setState("s1", "s4", isUp, isEnabled, adminDisabled, declaredDown);
    return decideFor(f, hopsA(kNow - 2000), held);
}

// A link the loader started not up and not enabled, which discovery never brought up, carries no
// evidence that anything failed: the held chain stays. The control is a link that is up.
TEST(ObservedPathDecide, AHeldChainStaysOverALinkNeverSeenUp)
{
    Fabric up = leafSpine();
    const obs::Decision control = heldAfter(up, true, true);
    EXPECT_EQ(control.outcome, PathOutcome::Held);
    EXPECT_FALSE(control.heldLinkGone);

    Fabric neverUp = leafSpine();
    const obs::Decision kept = heldAfter(neverUp, false, false);
    EXPECT_FALSE(kept.heldLinkGone) << "a link never seen up ended the held chain";
    EXPECT_EQ(kept.outcome, PathOutcome::Held);
    EXPECT_EQ(kept.held.path, pathA());
}

// A link discovery had enabled that is no longer up (the derived liveness took it down) ends the
// held chain, and the samples still decide in the same pass. Acceptance reads no down mark.
TEST(ObservedPathDecide, AHeldChainEndsWhenALinkOfItWentDown)
{
    Fabric f = leafSpine();
    const obs::Decision ended = heldAfter(f, false, true);
    EXPECT_TRUE(ended.heldLinkGone);
    EXPECT_EQ(ended.outcome, PathOutcome::Nothing) << "a chain over a link that went down was held";
    EXPECT_TRUE(ended.held.empty());

    Fabric g = leafSpine();
    const HeldPath held = heldA(g);
    g.setState("s1", "s4", false, true);
    const obs::Decision moved = decideFor(g, hopsB(kNow), held);
    EXPECT_EQ(moved.outcome, PathOutcome::Observed) << "the samples still decide in the same pass";
    EXPECT_EQ(moved.held.path, pathB());

    const obs::Decision overDown = decideFor(g, hopsA(kNow));
    EXPECT_EQ(overDown.outcome, PathOutcome::Observed)
        << "acceptance does not read the down mark: the samples are the evidence";
    EXPECT_EQ(overDown.held.path, pathA());
}

// A failure declared for a link (reported, declared or injected) ends the held chain, even on a
// link discovery never enabled: the declaration leaves isEnabled as it was.
TEST(ObservedPathDecide, AHeldChainEndsWhenALinkOfItIsDeclaredDown)
{
    Fabric f = leafSpine();
    const obs::Decision ended = heldAfter(f, false, false, false, true);
    EXPECT_TRUE(ended.heldLinkGone);
    EXPECT_EQ(ended.outcome, PathOutcome::Nothing) << "a chain over a declared-down link was held";
}

// An operator's disable (disableSwitchAndEdges: not enabled, adminDisabled) ends the held chain,
// although the link still reads up.
TEST(ObservedPathDecide, AHeldChainEndsWhenAnOperatorDisablesALinkOfIt)
{
    Fabric f = leafSpine();
    const obs::Decision ended = heldAfter(f, true, false, true);
    EXPECT_TRUE(ended.heldLinkGone);
    EXPECT_EQ(ended.outcome, PathOutcome::Nothing) << "a chain over a disabled link was held";
}

// The samples stop at s4 (the 12-09 blackhole). Not accepted, and `path` never ends at s4: it
// is the held chain, or the walk.
TEST(ObservedPathDecide, AChainThatStopsAtASwitchIsNotAccepted)
{
    const Fabric f = leafSpine();
    const std::vector<HopRecord> hops = {{kS1, 2, 4, kNow}}; // h2 -> s1 -> s4, nothing after

    const obs::Decision alone = decideFor(f, hops);
    EXPECT_EQ(alone.outcome, PathOutcome::Nothing);
    EXPECT_TRUE(alone.held.empty());
    EXPECT_EQ(alone.reason, obs::Reason::StopsAtSwitch);

    const obs::Decision kept = decideFor(f, hops, decideFor(f, hopsB(kNow)).held);
    EXPECT_EQ(kept.outcome, PathOutcome::Held);
    EXPECT_EQ(kept.held.path, pathB());
}

// Everything after the source host's link is sampled, the source host's link is not.
TEST(ObservedPathDecide, NoSourceHostLinkMeansNoChain)
{
    const Fabric f = leafSpine();
    const obs::Decision d = decideFor(f, {{kS4, 1, 2, kNow}, {kS2, 4, 2, kNow}});
    EXPECT_EQ(d.outcome, PathOutcome::Nothing);
    EXPECT_EQ(d.reason, obs::Reason::NoSourceLink);
}

// h2 -> s1 -> s3 -> s4 -> s1: refused, and the call returns.
TEST(ObservedPathDecide, ACycleIsRefusedAndTheCallReturns)
{
    Fabric f = leafSpine();
    f.link("s3", 3, "s4", 3);
    const std::vector<HopRecord> hops = {{kS1, 2, 3, kNow}, {kS3, 1, 3, kNow}, {kS4, 3, 1, kNow}};

    const auto start = std::chrono::steady_clock::now();
    const obs::Decision d = decideFor(f, hops);
    const auto took = std::chrono::steady_clock::now() - start;

    EXPECT_EQ(d.outcome, PathOutcome::Nothing);
    EXPECT_EQ(d.reason, obs::Reason::Cycle);
    EXPECT_LT(took, std::chrono::seconds(1));
}

// A record younger than W was evicted: no acceptance for W after the eviction.
TEST(ObservedPathDecide, AFreshRecordEvictedBlocksAcceptanceForOneWindow)
{
    // The ingest half: 64 records all younger than W, then one more.
    sflow::FlowInfo info;
    for (uint32_t i = 0; i < sflow::kMaxHopRecords; ++i)
    {
        obs::recordHop(info, kS1, 100 + i, 200 + i, kNow - 10);
    }
    obs::recordHop(info, kS2, 7, 8, kNow);
    EXPECT_EQ(info.lastFreshEvictionMs, kNow);

    // The decision half.
    const Fabric f = leafSpine();
    const obs::Decision blocked = decideFor(f, hopsB(kNow), {}, kNow - 1000);
    EXPECT_EQ(blocked.outcome, PathOutcome::Nothing);
    EXPECT_EQ(blocked.reason, obs::Reason::RecentEviction);

    const obs::Decision open = decideFor(f, hopsB(kNow), {}, kNow - 1001);
    EXPECT_EQ(open.outcome, PathOutcome::Observed);
    EXPECT_EQ(open.held.path, pathB());
}

// The chain from h2 reaches h1, a host that is not the destination.
TEST(ObservedPathDecide, AChainThatReachesAnotherHostIsNotAccepted)
{
    const Fabric f = leafSpine();
    const obs::Decision d = decideFor(f, {{kS1, 2, 1, kNow}});
    EXPECT_EQ(d.outcome, PathOutcome::Nothing);
    EXPECT_EQ(d.reason, obs::Reason::OtherHost);
}

// === the hop records ============================================================================

// On a full list the record with the oldest time is the one replaced.
TEST(ObservedPathHops, AFullListReplacesItsOldestRecord)
{
    sflow::FlowInfo info;
    for (uint32_t i = 0; i < sflow::kMaxHopRecords; ++i)
    {
        obs::recordHop(info, kS1, 100 + i, 200 + i, 1000 + i); // times 1000 .. 1063
    }
    ASSERT_EQ(info.hops.size(), sflow::kMaxHopRecords);

    obs::recordHop(info, kS2, 7, 8, 5000);

    EXPECT_EQ(info.hops.size(), sflow::kMaxHopRecords);
    EXPECT_FALSE(hasHop(info.hops, {kS1, 100, 200, 1000})) << "the oldest record must go";
    EXPECT_TRUE(hasHop(info.hops, {kS1, 163, 263, 1063})) << "the newest record must stay";
    EXPECT_TRUE(hasHop(info.hops, {kS2, 7, 8, 5000}));
    EXPECT_EQ(info.lastFreshEvictionMs, sflow::kNoFreshEviction)
        << "the record replaced was 4 s old, which is not younger than W";
}

// === the graph index ============================================================================

// What a lookup may not resolve.
TEST(ObservedPathIndex, AmbiguousKeysPortZeroAndSwitchAddressesResolveToNothing)
{
    Fabric f = leafSpine();
    f.addSwitch("s5", 5, kS5); // one cable only, to s1
    f.link("s1", 6, "s5", 1);
    f.addSwitch("s6", 6, kS6); // its only cable is on its port 0
    f.link("s6", 0, "s2", 6);
    f.addSwitch("s7", 7, kShared); // s7 and s8 share one agent address, both with a port 1
    f.addSwitch("s8", 8, kShared);
    f.link("s7", 1, "s3", 5);
    f.link("s8", 1, "s4", 5);
    f.addHost("hx", kX); // one host on two switches
    f.link("hx", 0, "s1", 8);
    f.link("hx", 0, "s2", 8);
    const obs::PathIndex index = f.index();

    // Controls: unique keys resolve to the link they name.
    const auto s1ToS3 = index.leavingAt(kS1, 3);
    ASSERT_TRUE(s1ToS3.has_value());
    EXPECT_EQ(index.link(*s1ToS3).key, (sflow::ObservedEdgeKey{1, 3, false, 3, 1, false}));
    const auto s3ToS1 = index.arrivingAt(kS1, 3);
    ASSERT_TRUE(s3ToS1.has_value());
    EXPECT_EQ(index.link(*s3ToS1).key, (sflow::ObservedEdgeKey{3, 1, false, 1, 3, false}));
    ASSERT_TRUE(index.sourceHostLink(kH2).has_value());
    ASSERT_TRUE(index.destinationHostLink(kH4).has_value());

    EXPECT_FALSE(index.leavingAt(kShared, 1).has_value()) << "a key two links share named one";
    EXPECT_FALSE(index.arrivingAt(kShared, 1).has_value()) << "a key two links share named one";
    EXPECT_FALSE(index.leavingAt(kS6, 0).has_value()) << "port 0 was looked up";
    EXPECT_FALSE(index.arrivingAt(kS6, 0).has_value()) << "port 0 was looked up";
    EXPECT_FALSE(index.sourceHostLink(kS5).has_value()) << "a switch's address gave a host link";
    EXPECT_FALSE(index.destinationHostLink(kS5).has_value())
        << "a switch's address gave a host link";
    EXPECT_FALSE(index.sourceHostLink(kX).has_value()) << "a host on two switches gave a link";
    EXPECT_FALSE(index.destinationHostLink(kX).has_value()) << "a host on two switches gave a link";
}

// An address found on two host links in ONE direction gives no link in either direction.
TEST(ObservedPathIndex, AnAddressFoundTwiceInOneDirectionGivesNoLinkInEither)
{
    Fabric f = leafSpine();
    f.addHost("hy", kY); // two links out of it, one into it
    f.oneWay("hy", 0, "s1", 9);
    f.oneWay("hy", 0, "s2", 9);
    f.oneWay("s1", 9, "hy", 0);
    f.addHost("hz", kZ); // two links into it, one out of it
    f.oneWay("s1", 10, "hz", 0);
    f.oneWay("s2", 10, "hz", 0);
    f.oneWay("hz", 0, "s1", 10);
    const obs::PathIndex index = f.index();

    EXPECT_FALSE(index.sourceHostLink(kY).has_value());
    EXPECT_FALSE(index.destinationHostLink(kY).has_value())
        << "found twice going out, so the one link coming in must not be used either";
    EXPECT_FALSE(index.sourceHostLink(kZ).has_value())
        << "found twice coming in, so the one link going out must not be used either";
    EXPECT_FALSE(index.destinationHostLink(kZ).has_value());
    ASSERT_TRUE(index.sourceHostLink(kH2).has_value()) << "control: a host on one switch";
}

// === the rows the API serves ====================================================================

class ObservedPathRows : public ::testing::Test
{
  protected:
    static void SetUpTestSuite()
    {
        LogConfig cfg;
        cfg.level = spdlog::level::off;
        Logger::init(cfg);
    }

    void SetUp() override
    {
        m_fabric = leafSpine();
        auto bus = std::make_shared<EventBus>();
        m_monitor = std::make_shared<TopologyAndFlowMonitor>(
            m_fabric.graph, std::make_shared<std::shared_mutex>(), bus, utils::MININET);
        m_collector = std::make_shared<sflow::FlowLinkUsageCollector>(
            m_monitor, nullptr, bus, utils::MININET, nullptr);
    }

    /// A row as the ingest would leave it, last sampled just now.
    static sflow::FlowInfo freshRow()
    {
        sflow::FlowInfo info;
        info.startTime = utils::getCurrentTimeMillisSystemClock();
        info.endTime = info.startTime;
        return info;
    }

    void add(uint16_t srcPort, sflow::FlowInfo info)
    {
        sflow::FlowKey key{};
        key.srcIP = kH2;
        key.dstIP = kH4;
        key.srcPort = srcPort;
        key.dstPort = 5001;
        key.protocol = 17;
        sflow::ObservedPathTestPeer::addRow(*m_collector, key, std::move(info));
    }

    void runPass() { sflow::ObservedPathTestPeer::runPass(*m_collector); }

    json rowFrom(uint16_t srcPort)
    {
        for (const json& row : m_collector->getFlowInfoJson())
        {
            if (row.at("src_port").get<uint16_t>() == srcPort)
            {
                return row;
            }
        }
        ADD_FAILURE() << "no row from port " << srcPort;
        return json::object();
    }

    Fabric m_fabric;
    std::shared_ptr<TopologyAndFlowMonitor> m_monitor;
    std::shared_ptr<sflow::FlowLinkUsageCollector> m_collector;
};

// The 12-09 case: the walk says s1-s4-s2, every link of s1-s3-s2 was sampled in the last
//    second. `path` is s1-s3-s2, and the walk is kept beside it.
TEST_F(ObservedPathRows, TheLinksAFlowWasSampledOnAreItsPathAndTheWalkStaysBeside)
{
    sflow::FlowInfo info = freshRow();
    info.flowPath = pathA();
    info.hops = hopsB(utils::getCurrentTimeMillisSteadyClock());
    add(40000, std::move(info));

    runPass();

    const json row = rowFrom(40000);
    EXPECT_EQ(row.value("path", json()), asRowPath(pathB())) << row.dump();
    EXPECT_EQ(row.value("path_source", std::string{}), "observed") << row.dump();
    EXPECT_EQ(row.value("computed_path", json()), asRowPath(pathA())) << row.dump();
}

// No walk at all (an external control plane, or a walk that failed): a full chain is the path.
TEST_F(ObservedPathRows, AFullChainIsThePathWhenThereIsNoWalk)
{
    sflow::FlowInfo info = freshRow();
    info.hops = hopsB(utils::getCurrentTimeMillisSteadyClock());
    add(40000, std::move(info));

    runPass();

    const json row = rowFrom(40000);
    EXPECT_EQ(row.value("path", json()), asRowPath(pathB())) << row.dump();
    EXPECT_EQ(row.value("path_source", std::string{}), "observed") << row.dump();
    EXPECT_EQ(row.value("computed_path", json()), json::array()) << row.dump();
}

// A row no chain was accepted for shows the walk: "computed" when there is one, "none" when
//     there is not. The two observed labels are pinned here too.
TEST_F(ObservedPathRows, ARowWithNoChainSaysWhetherItHasAComputedPath)
{
    sflow::FlowInfo walked = freshRow();
    walked.flowPath = pathA();
    add(40000, std::move(walked));
    add(40001, freshRow());

    runPass();

    const json withWalk = rowFrom(40000);
    EXPECT_EQ(withWalk.value("path_source", std::string{}), "computed") << withWalk.dump();
    EXPECT_EQ(withWalk.value("path", json()), asRowPath(pathA())) << withWalk.dump();
    const json without = rowFrom(40001);
    EXPECT_EQ(without.value("path_source", std::string{}), "none") << without.dump();
    EXPECT_EQ(without.value("path", json()), json::array()) << without.dump();

    EXPECT_STREQ(obs::pathSourceLabel(PathOutcome::Observed, false), "observed");
    EXPECT_STREQ(obs::pathSourceLabel(PathOutcome::Held, true), "observed_held");
}

// A row inserted the way the ingest creates one, before any pass: never "observed".
TEST_F(ObservedPathRows, ARowBeforeItsFirstPassShowsTheComputedPath)
{
    EXPECT_EQ(sflow::FlowInfo{}.pathOutcome, PathOutcome::Nothing);

    sflow::FlowInfo info;
    info.startTime = utils::getCurrentTimeMillisSystemClock();
    info.endTime = info.startTime;
    info.flowPath = pathA();
    add(40000, std::move(info));

    const json row = rowFrom(40000); // no pass has run
    EXPECT_EQ(row.value("path_source", std::string{}), "computed") << row.dump();
    EXPECT_EQ(row.value("path", json()), asRowPath(pathA())) << row.dump();
    EXPECT_EQ(row.value("computed_path", json()), asRowPath(pathA())) << row.dump();
}

// === the 1 Hz loop ==============================================================================

/// The real collector with its sFlow socket on an ephemeral port, as test_CollectorStopsPromptly
/// starts it.
class LoopCollector : public sflow::FlowLinkUsageCollector
{
  public:
    LoopCollector(std::shared_ptr<TopologyAndFlowMonitor> monitor, std::shared_ptr<EventBus> bus)
        : sflow::FlowLinkUsageCollector(std::move(monitor),
                                        nullptr,
                                        std::move(bus),
                                        utils::DeploymentMode::MININET,
                                        std::make_shared<ndtClassifier::Classifier>())
    {
        setReceivePortForTesting(0);
    }

    using sflow::FlowLinkUsageCollector::setControlPlaneForTesting;
};

class ObservedPathLoop : public ::testing::Test
{
  protected:
    static void SetUpTestSuite()
    {
        LogConfig cfg;
        cfg.level = spdlog::level::off;
        Logger::init(cfg);
    }
};

// The collector's own path loop, started by start() and stopped by stop(), decides the observed
// path: a row whose samples form a full chain reads "observed" within a few passes. The samples
// are kept younger than W while it waits.
TEST_F(ObservedPathLoop, TheRunningPathLoopDecidesTheObservedPath)
{
    const Fabric f = leafSpine();
    auto bus = std::make_shared<EventBus>();
    auto monitor = std::make_shared<TopologyAndFlowMonitor>(
        f.graph, std::make_shared<std::shared_mutex>(), bus, utils::MININET);
    LoopCollector collector(monitor, bus);
    collector.setControlPlaneForTesting("127.0.0.1:9"); // nothing is fetched from a real one

    sflow::FlowKey key{};
    key.srcIP = kH2;
    key.dstIP = kH4;
    key.srcPort = 40000;
    key.dstPort = 5001;
    key.protocol = 17;
    sflow::FlowInfo info;
    info.startTime = utils::getCurrentTimeMillisSystemClock();
    info.endTime = info.startTime;
    info.hops = hopsB(utils::getCurrentTimeMillisSteadyClock());
    sflow::ObservedPathTestPeer::addRow(collector, key, std::move(info));

    collector.start(1, 64);
    std::string source;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(4);
    while (std::chrono::steady_clock::now() < deadline)
    {
        sflow::ObservedPathTestPeer::refreshHops(
            collector, key, utils::getCurrentTimeMillisSteadyClock());
        for (const json& row : collector.getFlowInfoJson())
        {
            if (row.at("src_port").get<uint16_t>() == 40000)
            {
                source = row.value("path_source", std::string{});
            }
        }
        if (source == "observed")
        {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    collector.stop();

    EXPECT_EQ(source, "observed") << "the path loop never decided this row's observed path";
}
