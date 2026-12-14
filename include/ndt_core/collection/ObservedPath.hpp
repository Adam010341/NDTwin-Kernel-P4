// [Co-developed with claude code -- Adam]
//
// A flow's `path` follows the links the flow was sampled on.
//
// The kernel's `path` used to be only the walk of the forwarding tables it can read (the
// Classifier's view of each switch). A rule that moves a flow without the walk seeing it -- an
// ACL, a package's own table, a controller NDTwin does not hear from -- left `path` on the old
// route for the rest of the flow's life, while every link the flow really crossed was being
// sampled. Measured on a live fabric on 2026-12-09: a flow moved to the other spine by a rule kept
// its old `path` for about 39 s, although the links' flow sets showed the move within a second.
//
// What this file decides, once per pass of the 1 Hz path loop and for each flow:
//
//   - the links a flow was sampled on in the last W (kObservedPathWindowMs) are resolved from its
//     hop records (FlowInfo::hops) through an index of the graph built once per pass;
//   - when they form exactly one simple chain from the source host's link to the link into the
//     destination host, and every one of them is on it, that chain is the flow's `path`
//     (`observed`);
//   - otherwise `path` stays the last such chain while the flow keeps sending (`observed_held`),
//     or else it is the walk (`computed`, or `none` when the walk is empty).
//
// It never ends `path` where packets stop: a chain that stops at a switch is not accepted, so a
// flow dropped part-way keeps its last full chain or its computed path (unless that crosses a
// switch that is off or a link known to be down). A held chain ends only when the flow has been
// inactive for kFlowActiveWindowMs, when a different full chain is accepted, or when one of its
// links is known to be down, has a powered-off switch at either end, or leaves the graph. A link
// NDTwin has never seen up is not known to be down, so it does not end a held chain. Acceptance
// reads none of these marks: a chain fully sampled over a link known to be down is still accepted,
// and is then dropped again at the next pass unless it is sampled in full again.
//
// The decision is a pure function of its arguments (decide below), so every rule can be tested
// without a collector, a clock or a lock.
//
// The walk of the forwarding tables (`computed_path`) lives here too (walkComputedPath below),
// for the same reason: it reads one copy of the graph per pass and asks the Classifier through two
// callbacks, so it can be tested on a hand-made graph. It does not run through a switch whose
// power-off was commanded and confirmed (`admin_state` "off") or across a link known to be down
// (isUnusableForPath): it ends there, as it ends at a missing rule, and the flow's
// `computed_path` is empty.
#pragma once

#include "common_types/GraphTypes.hpp" // Graph
#include "common_types/SFlowType.hpp"  // FlowInfo, FlowKey, HopRecord, HeldPath, PathOutcome, Path

#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <nlohmann/json.hpp>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace sflow::observed
{

/**
 * @brief Records one sample's hop on its flow. Called by the ingest, under the flow-table lock.
 *
 * Finds the record for (agentIp, inPort, outPort) and sets its time; appends one when there is
 * none; on a full list (kMaxHopRecords) replaces the record with the oldest time. When the record
 * replaced was younger than W, the flow's lastFreshEvictionMs is set to @p nowSteady, which keeps
 * the next decisions from accepting a chain for W: the lost record could have been one side of a
 * fork.
 */
void recordHop(FlowInfo& info,
               uint32_t agentIp,
               uint32_t inPort,
               uint32_t outPort,
               int64_t nowSteady);

/**
 * @brief The graph as the path pass needs it, built once per pass under one shared hold of the
 *        graph mutex and then read without any lock.
 *
 * Lookups by (agent address, port) follow the ingest's own lookups (the edge leaving that port,
 * and the reverse of it for the edge arriving there), with two differences that keep a lookup
 * from naming the wrong link: a key two links share resolves to nothing (today's lookups take the
 * first one found), and port 0, which means "no port", is never looked up. Host lookups are built
 * from host vertices only (dpid 0), by any of the host's addresses; an address on more than one
 * host link gives no source link and no destination link.
 */
class PathIndex
{
  public:
    struct Link
    {
        ObservedEdgeKey key;
        std::size_t from = 0; ///< vertex number inside this index
        std::size_t to = 0;
        uint32_t fromPort = 0; ///< the edge's srcInterface
        uint32_t toPort = 0;   ///< the edge's dstInterface
        bool knownDown = false; ///< isUnusableForPath: the link known to be down, or a switch at
                                ///< either end powered off
    };

    struct Node
    {
        bool isHost = false;
        uint64_t dpid = 0;
    };

    static PathIndex fromGraph(const Graph& graph);

    /// The link arriving at (agentIp, port): the reverse of the one leaving it.
    std::optional<std::size_t> arrivingAt(uint32_t agentIp, uint32_t port) const;
    /// The link leaving (agentIp, port).
    std::optional<std::size_t> leavingAt(uint32_t agentIp, uint32_t port) const;
    /// a: the link from the host owning @p hostIp to its switch.
    std::optional<std::size_t> sourceHostLink(uint32_t hostIp) const;
    /// b: the link from its switch into the host owning @p hostIp.
    std::optional<std::size_t> destinationHostLink(uint32_t hostIp) const;
    /// Whether a link with this key is in the graph.
    bool contains(const ObservedEdgeKey& key) const;
    /// Whether a link with this key is in the graph and known to be down there: it went down
    /// after NDTwin saw it up, a failure was declared for it, an operator disabled it, or a
    /// switch at either end is powered off (isUnusableForPath).
    bool isKnownDownLink(const ObservedEdgeKey& key) const;

    const Link& link(std::size_t i) const { return m_links.at(i); }
    const Node& node(std::size_t v) const { return m_nodes.at(v); }
    std::size_t linkCount() const { return m_links.size(); }

  private:
    using PortKey = std::pair<uint32_t, uint32_t>;

    std::vector<Node> m_nodes;
    std::vector<Link> m_links;
    std::map<PortKey, std::size_t> m_leaving;
    std::map<PortKey, std::size_t> m_arriving;
    std::map<uint32_t, std::size_t> m_hostOut;
    std::map<uint32_t, std::size_t> m_hostIn;
    /// Every link's key, and whether that link is known to be down.
    std::map<ObservedEdgeKey, bool> m_keys;
};

/// Why a pass took, or did not take, the sampled links as the flow's path. Returned beside the
/// outcome so a test can name the rule that decided; nothing outside this file acts on it.
enum class Reason : uint8_t
{
    Accepted,       ///< one chain from the source host to the destination host, every link on it
    Inactive,       ///< no sample for longer than kFlowActiveWindowMs
    RecentEviction, ///< a hop record younger than W was evicted less than W ago
    NoSourceLink,   ///< the source host's link was not sampled in W
    Fork,           ///< a switch on the chain has more than one sampled link out
    Cycle,          ///< the chain comes back to a node it already passed
    StepLimit,      ///< more steps than sampled links (only reachable without the Cycle rule)
    StopsAtSwitch,  ///< the chain ends at a switch
    OtherHost,      ///< the chain ends at a host that is not the destination
    UnusedLink,     ///< a sampled link is not on the chain
};

struct Decision
{
    PathOutcome outcome = PathOutcome::Nothing;
    /// The chain kept for the next pass: the accepted one, the one still held, or empty.
    HeldPath held;
    Reason reason = Reason::Inactive;
    /// A link of the chain held before this pass is gone or known to be down (it was dropped).
    bool heldLinkGone = false;
};

/**
 * @brief One flow's decision for one pass. Pure: every input is an argument.
 *
 * The rules, in order; the first that matches decides.
 *   1. No hop record newer than kFlowActiveWindowMs: nothing is held; the walk is shown.
 *   2. A link of the held chain is not in @p index, or is known to be down there (it went down
 *      after NDTwin saw it up, a failure was declared for it, an operator disabled it, or a switch
 *      at either end is powered off; a link never seen up is not known to be down): the held
 *      chain is dropped, and the pass goes on to rule 3.
 *   3. The sampled links are those resolved from every hop record not older than W: its in port
 *      to the link arriving there, its out port to the link leaving there. A side that resolves to
 *      nothing is ignored.
 *   4. They are accepted, and become the held chain, when no record younger than W was evicted in
 *      the last W, the source host's link is among them, every switch reached from it has exactly
 *      one sampled link out, no node repeats, the chain ends by entering the destination host
 *      through its link, and every sampled link is on the chain.
 *   5. Otherwise a held chain is kept.
 *   6. Otherwise nothing is held; the walk is shown.
 *
 * @param srcIp, dstIp          The flow's addresses, network byte order (FlowKey's).
 * @param nowSteady             Steady clock, milliseconds, read once for the whole pass.
 * @param lastFreshEvictionMs   FlowInfo::lastFreshEvictionMs.
 * @param held                  FlowInfo::observedHeld, as the previous pass left it.
 */
Decision decide(uint32_t srcIp,
                uint32_t dstIp,
                const std::vector<HopRecord>& hops,
                const PathIndex& index,
                int64_t nowSteady,
                int64_t lastFreshEvictionMs,
                const HeldPath& held);

/**
 * @brief Whether a path may cross the link @p edge from vertex @p from to vertex @p to of @p graph.
 *
 * Not when the link is known to be down (an operator disabled it, a failure was declared for it,
 * or it was enabled and is no longer up; a link never seen up is not known to be down), or when a
 * switch at either end is powered off: a power-off was commanded and confirmed (`adminPoweredOff`,
 * served as `admin_state` "off"). A switch's own reachability (the vertex's `isUp`) is not read,
 * so a missed probe alone does not end a path; once the derived liveness has taken a switch's links
 * down (unusable on kMissesBeforeIsolating topology polls, reconcileDerivedLiveness), those links
 * read enabled and not up and end it like any link known to be down. Used by the walk below and by
 * PathIndex for the held chains, so both end at the same elements.
 */
bool isUnusableForPath(const Graph& graph,
                       std::size_t from,
                       std::size_t to,
                       const EdgeProperties& edge);

/// Why a walk of the forwarding tables ended without reaching a host.
enum class WalkFailureKind : uint8_t
{
    None,       ///< the walk did not fail
    NoHostEdge, ///< no link leaves a host holding the source address
    NoTable,    ///< no flow table was ever read for this switch
    NoRule,     ///< the switch's table has no rule with an output port for this flow
    NoEdge,     ///< the topology has no link at the switch port the rule sends on
    PoweredOff, ///< the link just crossed has a powered-off switch at one end
    KnownDown,  ///< the link just crossed is known to be down
};

/// The failure of one walk, as the path loop records it in its KeyedFailureLog.
struct WalkFailure
{
    WalkFailureKind kind = WalkFailureKind::None;
    /// The switch (dpid) or host (first address) the failure names: the powered-off switch for
    /// PoweredOff, the link's near end for KnownDown, the switch for NoTable, NoRule and NoEdge,
    /// the source address for NoHostEdge.
    uint64_t node = 0;
    /// The port the failure names: the near end's port of the link for KnownDown, the port the
    /// rule sends on for NoEdge, otherwise 0.
    uint32_t port = 0;
    /// One key per failing element, so that one element failing many flows is reported once.
    std::string key;
    /// The kernel.log line.
    std::string message;
};

/// The outcome of one walk.
struct WalkResult
{
    /// The path as far as the walk got. The caller serves it only when @p ok.
    Path path;
    /// The walk reached a host: the destination (the path ends with it) or another host (the path
    /// ends at the last switch, which is not a failure).
    bool ok = true;
    WalkFailure failure;
    /// More than 100 hops: a forwarding loop. Not a WalkFailure: the caller warns on every pass.
    bool loop = false;
};

/// The first output port a switch's table gives the flow being walked, or nothing (no table, no
/// matching rule, or a rule with no output port).
using Lookup = std::function<std::optional<uint32_t>(uint64_t dpid)>;
/// Whether a flow table was ever read for a switch (Classifier::knowsSwitch).
using KnowsSwitch = std::function<bool(uint64_t dpid)>;

/**
 * @brief Walks the forwarding tables for one flow over one copy of the graph. Pure: every input
 *        is an argument, and nothing but @p snapshot is read for the topology.
 *
 * Starts on the first link, in the graph's edge order, whose source addresses hold the flow's
 * source address (as TopologyAndFlowMonitor::findEdgeByHostIp), and after each switch takes the
 * first link leaving it on the port its table gives (as findEdgeByDpidAndPort). At the top of
 * every hop, the source host's link included and before anything else is read, the link just
 * crossed is checked with isUnusableForPath: an unusable link ends the walk (PoweredOff, naming
 * the powered-off end, the far end first; or KnownDown). Then a host ends the walk (the
 * destination is appended when this host holds its address), or the switch is looked up.
 *
 * @param snapshot     One copy of the graph, taken once for the whole pass.
 * @param key          The flow; its addresses are in network byte order, as the graph's.
 * @param lookup       The first output port a switch's table gives this flow.
 * @param knowsSwitch  Whether a table was read for a switch, to tell NoTable from NoRule.
 */
WalkResult walkComputedPath(const Graph& snapshot,
                            const FlowKey& key,
                            const Lookup& lookup,
                            const KnowsSwitch& knowsSwitch);

/// Whether a walk failure key names a powered-off switch or a link known to be down. The path
/// loop logs those at INFO: they are the network's state, not a fault of the twin.
bool isDeadElementKey(const std::string& key);

/// The path a flow row shows as `path`: the held chain when the last pass observed or held one,
/// the walk otherwise.
const Path& shownPath(const FlowInfo& info);

/// The row's `path_source`: "observed", "observed_held", "computed" or "none".
const char* pathSourceLabel(PathOutcome outcome, bool computedPathEmpty);

/// A path as the flow rows carry it: a list of {"node", "interface"}.
nlohmann::json pathToJson(const Path& path);

} // namespace sflow::observed
