// [Co-developed with claude code -- Adam]
// See ObservedPath.hpp for what is decided here and why.
#include "ndt_core/collection/ObservedPath.hpp"

#include "ndt_core/collection/FlowLinkUsageCollector.hpp" // kFlowActiveWindowMs

#include <algorithm>
#include <boost/graph/adjacency_list.hpp>
#include <initializer_list>
#include <limits>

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
 * Two corners read a link as down that did not go down, and both only end a held chain (rule 4
 * reads none of this):
 *  - an operator disables and re-enables a switch: enabling sets isEnabled on every link of it,
 *    so a link discovery never listed then reads enabled and not up until discovery lists it;
 *  - a switch that has just come back (released by the derived liveness, or re-enabled): its
 *    links read enabled and not up until the next link poll raises them, so a held chain through
 *    it ends once in that window.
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
            link.knownDown = isKnownDown(edge);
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
