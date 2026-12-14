// [Co-developed with claude code -- Adam]
// See ObservedPath.hpp for what is decided here and why.
#include "ndt_core/collection/ObservedPath.hpp"

#include "ndt_core/collection/FlowLinkUsageCollector.hpp" // kFlowActiveWindowMs
#include "utils/Utils.hpp"                                // ipToString

#include <algorithm>
#include <boost/graph/adjacency_list.hpp>
#include <initializer_list>
#include <limits>
#include <spdlog/fmt/fmt.h>
#include <string>

namespace sflow::observed
{

namespace
{

/// Stored for a key that more than one link answers to. A lookup that finds it finds nothing.
constexpr std::size_t kAmbiguous = std::numeric_limits<std::size_t>::max();

template <typename Key>
void
keyOnce(std::map<Key, std::size_t>& map, const Key& key, std::size_t link)
{
    const auto [it, inserted] = map.emplace(key, link);
    if (!inserted && it->second != link)
    {
        it->second = kAmbiguous; // a key two links share names neither
    }
}

template <typename Key>
std::optional<std::size_t>
lookup(const std::map<Key, std::size_t>& map, const Key& key)
{
    const auto it = map.find(key);
    if (it == map.end() || it->second == kAmbiguous)
    {
        return std::nullopt;
    }
    return it->second;
}

std::optional<std::size_t>
portLookup(const std::map<std::pair<uint32_t, uint32_t>, std::size_t>& map,
           uint32_t agentIp,
           uint32_t port)
{
    if (port == 0)
    {
        return std::nullopt; // 0 is "no port" and names no link
    }
    return lookup(map, std::make_pair(agentIp, port));
}

/**
 * Whether NDTwin knows this link to be down, as opposed to not knowing its state.
 *
 * The topology loader starts every link not up and not enabled, and only discovery (updateLinks,
 * updateHosts) enables it, so "not up and not enabled" is a link never seen up: no evidence that
 * anything failed. A link is known to be down when an operator disabled it (adminDisabled, set
 * with isEnabled = false by disableSwitchAndEdges), when a failure was declared, reported or
 * injected for it (declaredDown, which leaves isEnabled as it was, so it may never have been
 * seen up), or when it was enabled and is no longer up (the derived liveness taking a switch's
 * links down, or a declaration). Nothing else sets isEnabled back to false.
 *
 * Two corners read a link as down that did not go down. Both end a held chain, and, through
 * isUnusableForPath, the walk of the forwarding tables too (rule 4 reads none of this):
 *  - an operator disables and re-enables a switch: enabling sets isEnabled on every link of it,
 *    so a link discovery never listed then reads enabled and not up until discovery lists it;
 *  - a switch that has just come back (released by the derived liveness, or re-enabled): its
 *    links read enabled and not up until a link poll lists them again, so a held chain through
 *    it ends once in that window, and a walk across one of them is empty until then.
 */
bool
isKnownDown(const EdgeProperties& edge)
{
    return edge.adminDisabled || edge.declaredDown || (edge.isEnabled && !edge.isUp);
}

/// A switch by its dpid, a host by its first address.
uint64_t
nodeIdOf(const VertexProperties& vertex)
{
    if (vertex.dpid != 0)
    {
        return vertex.dpid;
    }
    return vertex.ip.empty() ? 0 : vertex.ip.front();
}

/// The first link, in the graph's edge order, whose source addresses hold @p hostIp: the match
/// TopologyAndFlowMonitor::findEdgeByHostIp makes, inside one copy of the graph.
std::optional<Graph::edge_descriptor>
firstEdgeFromHost(const Graph& graph, uint32_t hostIp)
{
    for (auto [it, end] = boost::edges(graph); it != end; ++it)
    {
        const std::vector<uint32_t>& srcIp = graph[*it].srcIp;
        if (std::find(srcIp.begin(), srcIp.end(), hostIp) != srcIp.end())
        {
            return *it;
        }
    }
    return std::nullopt;
}

/// The first link, in the graph's edge order, leaving switch @p dpid on @p port: the match
/// TopologyAndFlowMonitor::findEdgeByDpidAndPort makes, inside one copy of the graph.
std::optional<Graph::edge_descriptor>
firstEdgeAtPort(const Graph& graph, uint64_t dpid, uint32_t port)
{
    for (auto [it, end] = boost::edges(graph); it != end; ++it)
    {
        const EdgeProperties& edge = graph[*it];
        if (edge.srcDpid == dpid && edge.srcInterface == port)
        {
            return *it;
        }
    }
    return std::nullopt;
}

/// The key prefixes of the two walk failures that are the network's state (isDeadElementKey).
constexpr const char* kPoweredOffKeyPrefix = "powered-off:";
constexpr const char* kKnownDownKeyPrefix = "known-down:";

/// How a walk ends at a link isUnusableForPath refused: the powered-off end, the far end first,
/// or else the link itself, named by its near end and port.
WalkFailure
deadElement(const Graph& graph, std::size_t from, std::size_t to, const EdgeProperties& edge)
{
    WalkFailure failure;
    for (const std::size_t end : {to, from})
    {
        if (graph[end].adminPoweredOff)
        {
            failure.kind = WalkFailureKind::PoweredOff;
            failure.node = graph[end].dpid;
            failure.key = fmt::format("{}{}", kPoweredOffKeyPrefix, failure.node);
            failure.message = fmt::format("dpid {} is powered off (admin_state off), so paths "
                                          "through it stay empty",
                                          failure.node);
            return failure;
        }
    }

    failure.kind = WalkFailureKind::KnownDown;
    failure.node = nodeIdOf(graph[from]);
    failure.port = edge.srcInterface;
    // A switch by its dpid, a host by its address written out.
    const bool fromHost = graph[from].dpid == 0;
    const std::string nodeText = fromHost
                                     ? utils::ipToString(static_cast<uint32_t>(failure.node))
                                     : std::to_string(failure.node);
    failure.key = fmt::format("{}{}:{}", kKnownDownKeyPrefix, nodeText, failure.port);
    failure.message = fmt::format("the link from {} {} port {} is known to be down (disabled, "
                                  "declared down, or enabled and not up), so paths across it "
                                  "stay empty",
                                  fromHost ? "host" : "dpid",
                                  nodeText,
                                  failure.port);
    return failure;
}

/**
 * Rule 4: follows the sampled links from the source host's link and says whether they are one
 * chain into the destination host with nothing left over. Writes the chain as far as it got into
 * @p chain, which the caller keeps only on Reason::Accepted.
 */
Reason
acceptChain(uint32_t srcIp,
            uint32_t dstIp,
            const std::set<std::size_t>& fresh,
            const PathIndex& index,
            int64_t nowSteady,
            int64_t lastFreshEvictionMs,
            HeldPath& chain)
{
    // A record younger than W was evicted within W: it may have been one side of a fork.
    if (lastFreshEvictionMs != kNoFreshEviction &&
        nowSteady - lastFreshEvictionMs <= kObservedPathWindowMs)
    {
        return Reason::RecentEviction;
    }

    const std::optional<std::size_t> a = index.sourceHostLink(srcIp);
    if (!a || fresh.count(*a) == 0)
    {
        return Reason::NoSourceLink;
    }
    const std::optional<std::size_t> b = index.destinationHostLink(dstIp);

    // The walk's encoding (FlowLinkUsageCollector::calFlowPathByQueried): the source host with
    // the switch port it is attached to, each switch with the port it sends on, then the
    // destination host with 0.
    const PathIndex::Link& first = index.link(*a);
    chain.path.emplace_back(srcIp, first.toPort);
    chain.edges.push_back(first.key);

    std::set<std::size_t> passed{first.from, first.to};
    std::set<std::size_t> onChain{*a};
    std::size_t steps = 1;
    std::size_t last = *a;
    std::size_t at = first.to;
    while (!index.node(at).isHost)
    {
        if (steps > fresh.size())
        {
            return Reason::StepLimit;
        }

        std::optional<std::size_t> next;
        std::size_t outs = 0;
        for (const std::size_t l : fresh)
        {
            if (index.link(l).from == at)
            {
                ++outs;
                if (!next)
                {
                    next = l;
                }
            }
        }
        if (outs == 0)
        {
            break; // the chain ends at this switch; decided below
        }
        if (outs > 1)
        {
            return Reason::Fork;
        }

        const PathIndex::Link& step = index.link(*next);
        chain.path.emplace_back(index.node(at).dpid, step.fromPort);
        chain.edges.push_back(step.key);
        if (!passed.insert(step.to).second)
        {
            return Reason::Cycle;
        }
        onChain.insert(*next);
        ++steps;
        last = *next;
        at = step.to;
    }

    // The chain must end by entering the destination host through its own link: not at a
    // switch where the samples stop, and not at some other host.
    const bool endsAtDestination = b.has_value() && last == *b;
    if (!endsAtDestination)
    {
        return index.node(at).isHost ? Reason::OtherHost : Reason::StopsAtSwitch;
    }

    for (const std::size_t l : fresh)
    {
        if (onChain.count(l) == 0)
        {
            return Reason::UnusedLink;
        }
    }

    chain.path.emplace_back(dstIp, 0);
    return Reason::Accepted;
}

} // namespace

// [Co-developed with claude code -- Adam]
bool
isUnusableForPath(const Graph& graph, std::size_t from, std::size_t to, const EdgeProperties& edge)
{
    return isKnownDown(edge) || graph[from].adminPoweredOff || graph[to].adminPoweredOff;
}

void
recordHop(FlowInfo& info, uint32_t agentIp, uint32_t inPort, uint32_t outPort, int64_t nowSteady)
{
    for (HopRecord& hop : info.hops)
    {
        if (hop.agentIp == agentIp && hop.inPort == inPort && hop.outPort == outPort)
        {
            hop.lastMs = nowSteady;
            return;
        }
    }
    if (info.hops.size() < kMaxHopRecords)
    {
        info.hops.push_back(HopRecord{agentIp, inPort, outPort, nowSteady});
        return;
    }
    const auto oldest = std::min_element(
        info.hops.begin(), info.hops.end(), [](const HopRecord& x, const HopRecord& y) {
            return x.lastMs < y.lastMs;
        });
    if (nowSteady - oldest->lastMs <= kObservedPathWindowMs)
    {
        info.lastFreshEvictionMs = nowSteady;
    }
    *oldest = HopRecord{agentIp, inPort, outPort, nowSteady};
}

PathIndex
PathIndex::fromGraph(const Graph& graph)
{
    PathIndex index;
    const std::size_t vertexCount = boost::num_vertices(graph);
    index.m_nodes.resize(vertexCount);
    for (std::size_t v = 0; v < vertexCount; ++v)
    {
        index.m_nodes[v].isHost = graph[v].dpid == 0;
        index.m_nodes[v].dpid = graph[v].dpid;
    }

    // Per vertex rather than through boost::edges: the same links, in a fixed order.
    std::map<std::pair<std::size_t, std::size_t>, std::size_t> byEnds;
    for (std::size_t from = 0; from < vertexCount; ++from)
    {
        for (auto [it, end] = boost::out_edges(from, graph); it != end; ++it)
        {
            const EdgeProperties& edge = graph[*it];
            const std::size_t to = boost::target(*it, graph);

            Link link;
            link.from = from;
            link.to = to;
            link.fromPort = edge.srcInterface;
            link.toPort = edge.dstInterface;
            link.knownDown = isUnusableForPath(graph, from, to, edge);
            link.key = ObservedEdgeKey{nodeIdOf(graph[from]),
                                       edge.srcInterface,
                                       index.m_nodes[from].isHost,
                                       nodeIdOf(graph[to]),
                                       edge.dstInterface,
                                       index.m_nodes[to].isHost};
            const std::size_t l = index.m_links.size();
            index.m_links.push_back(link);
            index.m_keys[link.key] = link.knownDown;
            byEnds[{from, to}] = l;

            // The port a switch sends on, keyed as findEdgeByAgentIpAndPort matches it.
            if (!index.m_nodes[from].isHost && !edge.srcIp.empty())
            {
                keyOnce(index.m_leaving, PortKey{edge.srcIp.front(), edge.srcInterface}, l);
            }
            // The host lookups: host vertices only, by every address the host has.
            if (index.m_nodes[from].isHost)
            {
                for (const uint32_t ip : graph[from].ip)
                {
                    keyOnce(index.m_hostOut, ip, l);
                }
            }
            if (index.m_nodes[to].isHost)
            {
                for (const uint32_t ip : graph[to].ip)
                {
                    keyOnce(index.m_hostIn, ip, l);
                }
            }
        }
    }

    // The link arriving at a port is the reverse of the one leaving it, as in
    // findReverseEdgeByAgentIpAndPort. A port whose leaving link is ambiguous names no arrival.
    for (const auto& [port, l] : index.m_leaving)
    {
        if (l == kAmbiguous)
        {
            index.m_arriving[port] = kAmbiguous;
            continue;
        }
        const auto reverse = byEnds.find({index.m_links[l].to, index.m_links[l].from});
        if (reverse != byEnds.end())
        {
            index.m_arriving[port] = reverse->second;
        }
    }

    // An address on more than one host link gives neither the source link nor the destination
    // link, whichever direction was found twice.
    std::set<uint32_t> ambiguousHosts;
    for (const auto* hostMap : {&index.m_hostOut, &index.m_hostIn})
    {
        for (const auto& [ip, l] : *hostMap)
        {
            if (l == kAmbiguous)
            {
                ambiguousHosts.insert(ip);
            }
        }
    }
    for (const uint32_t ip : ambiguousHosts)
    {
        for (auto* hostMap : {&index.m_hostOut, &index.m_hostIn})
        {
            const auto it = hostMap->find(ip);
            if (it != hostMap->end())
            {
                it->second = kAmbiguous;
            }
        }
    }
    return index;
}

std::optional<std::size_t>
PathIndex::arrivingAt(uint32_t agentIp, uint32_t port) const
{
    return portLookup(m_arriving, agentIp, port);
}

std::optional<std::size_t>
PathIndex::leavingAt(uint32_t agentIp, uint32_t port) const
{
    return portLookup(m_leaving, agentIp, port);
}

std::optional<std::size_t>
PathIndex::sourceHostLink(uint32_t hostIp) const
{
    return lookup(m_hostOut, hostIp);
}

std::optional<std::size_t>
PathIndex::destinationHostLink(uint32_t hostIp) const
{
    return lookup(m_hostIn, hostIp);
}

bool
PathIndex::contains(const ObservedEdgeKey& key) const
{
    return m_keys.count(key) > 0;
}

bool
PathIndex::isKnownDownLink(const ObservedEdgeKey& key) const
{
    const auto it = m_keys.find(key);
    return it != m_keys.end() && it->second;
}

Decision
decide(uint32_t srcIp,
       uint32_t dstIp,
       const std::vector<HopRecord>& hops,
       const PathIndex& index,
       int64_t nowSteady,
       int64_t lastFreshEvictionMs,
       const HeldPath& held)
{
    Decision out;

    // Rule 1. The row's `liveness` window, on the hop records' own steady clock.
    int64_t newest = std::numeric_limits<int64_t>::min();
    for (const HopRecord& hop : hops)
    {
        newest = std::max(newest, hop.lastMs);
    }
    if (hops.empty() || nowSteady - newest > kFlowActiveWindowMs)
    {
        out.reason = Reason::Inactive;
        return out; // nothing held: the row shows the walk
    }

    // Rule 2. A held link that is no longer in the graph, or is known to be down there, ends the
    // held chain; a link never seen up does not. Acceptance (rule 4) does not look at these marks:
    // the samples are the evidence, and a down mark can be stale.
    HeldPath kept = held;
    const bool heldLinkGone =
        std::any_of(kept.edges.begin(), kept.edges.end(), [&index](const ObservedEdgeKey& key) {
            return !index.contains(key) || index.isKnownDownLink(key);
        });
    if (!kept.empty() && heldLinkGone)
    {
        // A held link is gone or known to be down: forget the chain, and decide on the samples.
        kept = HeldPath{};
        out.heldLinkGone = true;
    }

    // Rule 3.
    std::set<std::size_t> fresh;
    for (const HopRecord& hop : hops)
    {
        if (nowSteady - hop.lastMs > kObservedPathWindowMs)
        {
            continue; // older than W
        }
        const auto arriving = index.arrivingAt(hop.agentIp, hop.inPort);
        const auto leaving = index.leavingAt(hop.agentIp, hop.outPort);
        if (arriving)
        {
            fresh.insert(*arriving);
        }
        if (leaving)
        {
            fresh.insert(*leaving);
        }
    }

    // Rule 4.
    HeldPath chain;
    out.reason = acceptChain(srcIp, dstIp, fresh, index, nowSteady, lastFreshEvictionMs, chain);
    if (out.reason == Reason::Accepted)
    {
        out.outcome = PathOutcome::Observed;
        out.held = std::move(chain);
        return out;
    }

    // Rules 5 and 6.
    if (!kept.empty())
    {
        out.outcome = PathOutcome::Held;
        out.held = std::move(kept);
        return out;
    }
    out.outcome = PathOutcome::Nothing;
    return out;
}

// [Co-developed with claude code -- Adam]
// Moved here from FlowLinkUsageCollector::calFlowPathByQueried, with its failure keys and messages
// unchanged, so that it reads one copy of the graph instead of the live one. It used to copy the
// graph once per flow and find each edge in the live graph, then read that edge's fields through
// the copy: an edge descriptor of this graph type points at the live edge's properties, whichever
// graph it is used with, so the read went to live memory without the lock. It read only a field
// nothing writes after the topology is loaded; the link state read below is written while the
// kernel runs, so every edge is now found in, and read from, the one copy.
WalkResult
walkComputedPath(const Graph& snapshot,
                 const FlowKey& key,
                 const Lookup& lookup,
                 const KnowsSwitch& knowsSwitch)
{
    WalkResult out;

    const std::optional<Graph::edge_descriptor> hostEdge = firstEdgeFromHost(snapshot, key.srcIP);
    if (!hostEdge)
    {
        out.ok = false;
        // Keyed on the source host only: every flow from an unknown host fails for the same one
        // reason, and keying on the 5-tuple would report each of them.
        out.failure.kind = WalkFailureKind::NoHostEdge;
        out.failure.node = key.srcIP;
        out.failure.key = "host-edge:" + utils::ipToString(key.srcIP);
        out.failure.message = fmt::format("no host edge for {}; flows from it cannot be traced "
                                          "(first seen for {} to {} proto {})",
                                          utils::ipToString(key.srcIP),
                                          utils::ipToString(key.srcIP),
                                          utils::ipToString(key.dstIP),
                                          key.protocol);
        return out;
    }

    Graph::edge_descriptor edge = *hostEdge;
    out.path.push_back(std::make_pair(key.srcIP, snapshot[edge].dstInterface));

    int hop = 0;
    for (hop = 0; hop < 100; ++hop)
    {
        const std::size_t from = boost::source(edge, snapshot);
        const std::size_t to = boost::target(edge, snapshot);

        // A link with a powered-off switch at either end, or known to be down, ends the walk: the
        // flow cannot be on a path through it. Checked first, on the source host's link too.
        if (isUnusableForPath(snapshot, from, to, snapshot[edge]))
        {
            out.ok = false;
            out.failure = deadElement(snapshot, from, to, snapshot[edge]);
            break;
        }

        // Reached host vertex?
        if (snapshot[to].dpid == 0)
        {
            const std::vector<uint32_t>& ips = snapshot[to].ip;
            if (std::find(ips.begin(), ips.end(), key.dstIP) != ips.end())
            {
                out.path.push_back(std::make_pair(key.dstIP, 0));
            }
            break;
        }

        const uint64_t dpid = snapshot[to].dpid;
        const std::optional<uint32_t> outPort = lookup(dpid);
        if (!outPort)
        {
            out.ok = false;
            // A switch the control plane never gave us, versus one whose table has no matching
            // rule: two causes worth telling apart.
            out.failure.node = dpid;
            if (!knowsSwitch(dpid))
            {
                out.failure.kind = WalkFailureKind::NoTable;
                out.failure.key = fmt::format("no-table:{}", dpid);
                out.failure.message =
                    fmt::format("no flow table for dpid {}; the control plane has "
                                "not reported it, so paths through it stay empty",
                                dpid);
            }
            else
            {
                out.failure.kind = WalkFailureKind::NoRule;
                out.failure.key = fmt::format("no-rule:{}", dpid);
                out.failure.message = fmt::format("dpid {} has a flow table but no rule matches "
                                                  "this flow; paths through it stay empty",
                                                  dpid);
            }
            break;
        }

        out.path.push_back(std::make_pair(dpid, *outPort));

        const std::optional<Graph::edge_descriptor> next =
            firstEdgeAtPort(snapshot, dpid, *outPort);
        if (!next)
        {
            out.ok = false;
            // The key is the dpid:port itself, which is the whole diagnostic: it says which link
            // the topology file is missing.
            out.failure.kind = WalkFailureKind::NoEdge;
            out.failure.node = dpid;
            out.failure.port = *outPort;
            out.failure.key = fmt::format("dpid-port:{}:{}", dpid, *outPort);
            out.failure.message =
                fmt::format("edge not found by dpid/port {}:{}; the topology file "
                            "has no link there, so paths through it stay empty",
                            dpid,
                            *outPort);
            break;
        }

        edge = *next;
    }

    if (hop >= 100)
    {
        out.ok = false;
        out.loop = true;
    }
    return out;
}

bool
isDeadElementKey(const std::string& key)
{
    return key.rfind(kPoweredOffKeyPrefix, 0) == 0 || key.rfind(kKnownDownKeyPrefix, 0) == 0;
}

const Path&
shownPath(const FlowInfo& info)
{
    return info.pathOutcome == PathOutcome::Nothing ? info.flowPath : info.observedHeld.path;
}

const char*
pathSourceLabel(PathOutcome outcome, bool computedPathEmpty)
{
    switch (outcome)
    {
        case PathOutcome::Observed:
            return "observed";
        case PathOutcome::Held:
            return "observed_held";
        case PathOutcome::Nothing:
            break;
    }
    return computedPathEmpty ? "none" : "computed";
}

nlohmann::json
pathToJson(const Path& path)
{
    nlohmann::json out = nlohmann::json::array();
    for (const auto& [node, interface] : path)
    {
        out.push_back({{"node", node}, {"interface", interface}});
    }
    return out;
}

} // namespace sflow::observed
