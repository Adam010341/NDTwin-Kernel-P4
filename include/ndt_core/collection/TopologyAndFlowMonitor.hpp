#pragma once

#include "../setting/AppConfig.hpp"
#include "common_types/GraphTypes.hpp" // for Graph
#include "common_types/SFlowType.hpp"  // for FlowKey, Path
#include "utils/NetemLinkFault.hpp"    // for netem::TcRunner (the startup residue sweep)
#include "utils/StopSignal.hpp"        // for StopSignal (a bounded stop)
#include "utils/Utils.hpp"             // for DeploymentMode
#include <chrono>                      // for milliseconds
#include <array>                       // for array
#include <atomic>                      // for atomic
#include <cstdint>                     // for uint32_t, uint64_t, int64_t
#include <map>                         // for map
#include <memory>                      // for shared_ptr
#include <mutex>                       // for mutex
#include <nlohmann/json.hpp>           // for json
#include <optional>                    // for optional
#include <set>                         // for set
#include <shared_mutex>                // for shared_mutex
#include <string>                      // for string, allocator
#include <thread>
#include <tuple>                      // for thread
#include <unordered_map>               // for unordered_map
#include <utility>                     // for pair
#include <vector>                      // for vector


static const std::string TOPOLOGY_FILE = AppConfig::TOPOLOGY_FILE;

static const std::string TOPOLOGY_FILE_MININET = AppConfig::TOPOLOGY_FILE_MININET;

static constexpr uint64_t EMPTY_LINK_THRESHOLD = 700000000;
static constexpr uint64_t MICE_FLOW_UNDER_THRESHOLD = 10000000;

using json = nlohmann::json;

class EventBus;

/**
 * @brief What applying one control-plane recovery report to an edge did.
 *
 * [Co-developed with claude code -- Adam]
 * doc/FIXED-ISSUES.md B-6. Returned rather than logged-and-forgotten because the HTTP
 * handler has to say which of the two happened: a caller that reads `200 link recovery processed`
 * and finds the edge still down would otherwise be looking at the kernel disagreeing with itself.
 */
enum class LinkRecoveryOutcome
{
    /// The edge is up. Any declaration it carried paired with a failure report and was withdrawn.
    Applied,

    /// A declaration is standing that this report does not pair with -- nothing was reported
    /// broken on this edge -- so it was NOT withdrawn and the edge was NOT marked up.
    Retained,

    /// [Co-developed with claude code -- Adam]
    /// doc/FIXED-ISSUES.md B-23. The declaration standing here was injected through
    /// /ndt/inject_link_failure, and only /ndt/inject_link_recovery ends an injection, so it was
    /// NOT withdrawn and the edge was NOT marked up -- whatever the control plane reported about
    /// this link before or after the injection. Separate from Retained because the reply has to
    /// say which: "nothing ever reported it broken" is false here whenever a report stands.
    InjectionRetained
};

/**
 * @brief How an interface the startup sweep found netem on relates to the fabric this twin holds.
 *
 * [Co-developed with claude code -- Adam]
 * The sweep reports; the reader acts. These three are not severities --
 * they are three different answers to "whose is this?", and an operator needs the difference:
 * a Link end is something /ndt/inject_link_recovery can take back, a HostFacing port is something
 * only the tool that attached it can, and an Unknown name means the fabric on this machine is not
 * the fabric in the topology file.
 */
enum class SweptInterface
{
    /// One end of a switch-to-switch link in the graph -- the set /ndt/inject_link_failure writes.
    Link,

    /// A switch port a HOST hangs off. tools/test_workflow/faults.sh and the chaos harness attach
    /// netem here, and the first version of the sweep could not see it at all.
    HostFacing,

    /// `s<N>-eth<M>`-shaped, and this graph names no such port. Either the fabric running on this
    /// machine is not the one in the topology file, or a switch's bridge_name is missing.
    Unknown
};

/// One interface the startup sweep found carrying netem, and whose it is.
/// [Co-developed with claude code -- Adam]
struct ResidualNetem
{
    std::string interface;
    SweptInterface kind = SweptInterface::Unknown;
};

class TopologyAndFlowMonitor
{
  public:
    TopologyAndFlowMonitor(std::shared_ptr<Graph> graph,
                           std::shared_ptr<std::shared_mutex> graphMutex,
                           std::shared_ptr<EventBus> eventBus,
                           int mode);
    ~TopologyAndFlowMonitor();

    /**
     * @brief Starts the topology and flow monitoring services.
     *
     * This function loads the static topology **synchronously, on the caller's thread**, and only
     * then sets the running flag and spawns two background threads:
     * 1. The main monitoring thread (run) for fetching topology data.
     * 2. The flow flushing thread (flushEdgeFlowLoop) for cleaning up stale flows.
     *
     * [Co-developed with claude code -- Adam]
     * The load used to be the first statement of `run()`, i.e. on the spawned thread, while
     * `start()` returned immediately -- so everything main.cpp sequences *after* `start()` raced
     * the JSON parse. Loading here makes "after start() returns, the switch-kind index is
     * populated" true by construction, at any file size. isStaticTopologyLoaded() is the
     * observable form of that postcondition.
     */
    void start();

    /**
     * @brief Whether the static topology load has completed.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The postcondition of start(), and the precondition every consumer of getSwitchKindGroups()
     * actually needs. It exists because that precondition used to be asserted by a *comment*
     * ("the switch-kind index is populated by now") that was false on every shipped topology
     * file, and nothing could tell the difference between "all switches are bmv2" and "no
     * switches have been read yet" -- both answer with an empty or non-bmv2 group set.
     *
     * False until the load pass finishes, true afterwards, and it never goes back: the static
     * topology is loaded exactly once (loadStaticTopologyFromFile refuses a second load).
     */
    bool isStaticTopologyLoaded() const noexcept
    {
        return m_staticTopologyLoaded.load(std::memory_order_acquire);
    }

    /**
     * @brief Which thread performed the static topology load.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The ordering itself, in a form that can be asserted rather than timed. "The topology is
     * loaded by the time start() returns" is only *usually* observable if the load is on another
     * thread -- a fast enough parse makes a racy implementation look correct, which is exactly
     * how the race survived on small topology files. Who did the loading does not depend on speed:
     * equal to the caller's id means start() did it synchronously; anything else, including a
     * default-constructed id, means it did not.
     */
    std::thread::id staticTopologyLoadedOnThread() const noexcept
    {
        return m_staticTopologyLoadThread.load(std::memory_order_acquire);
    }
    /**
     * @brief Loads the static topology synchronously and reports whether it worked.
     *
     * @return false if the topology could not be loaded. The caller must end the process; the
     *         reason has already been logged at CRITICAL, naming the file and the offending
     *         node or edge.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Call this *before* anything opens a socket. It exists because the load used to happen on
     * the thread start() spawns, so a topology the kernel cannot read was discovered a full
     * second after it had already bound :8000 and logged "Server Listening" -- see the
     * definition for the measurement. Idempotent: run() calls it too.
     */
    bool loadStaticTopology();

    /**
     * @brief Destructor for the TopologyAndFlowMonitor class.
     *
     * Calls the stop() method to terminate the monitoring thread and the edge flow
     * flushing thread, ensuring a clean shutdown and proper resource release.
     */
    void stop();

    /** @brief How long stop() waits before saying what it is still waiting on. Default 2 s.
     *
     * [Co-developed with claude code -- Adam]
     * See DeviceConfigurationAndPowerManager::setStopReportBound -- same seam, same
     * reason: a report that only fires when something is wrong cannot be tested without a way to
     * make it fire. Nothing in the kernel calls this.
     */
    void setStopReportBound(std::chrono::milliseconds bound);

    /**
     * @brief Prints the current graph -- every vertex and edge -- to the log at DEBUG.
     *
     * Debug output only. Takes no arguments, reads nothing but `m_graph`, and modifies nothing.
     *
     * [Co-developed with claude code -- Adam]
     * This declaration used to carry a nineteen-line docblock describing
     * `loadStaticTopologyFromFile` -- node/edge parsing stages, `@param path`, the file-not-found
     * behaviour -- none of which has anything to do with a parameterless printer. The header's
     * public section therefore taught that `logGraph()` builds the graph from a file. The real
     * loader is declared further down, `protected`, with its own accurate comment.
     */
    void logGraph();

    void updateLinkInfo(std::pair<uint32_t, uint32_t> agentIpAndPort,
                        uint64_t leftIn,
                        uint64_t leftOut,
                        uint64_t interfaceSpeed);

    // [Co-developed with claude code -- Adam]
    // Takes BYTES and the interval they accumulated over, and does the bits-per-second
    // conversion itself. It used to take a finished bps figure, and both callers produced that
    // figure as `accumulator * 8` -- no division by anything. The rate loop's period is a second
    // of sleep PLUS the body, never exactly 1000 ms, so every published rate was overstated by
    // (real period / 1 s).
    //
    // WHY THE SIGNATURE CHANGED RATHER THAN THE CALL SITES. There are two call sites, and a
    // partial fix is worse than none: a read-out table would show one edge class
    // corrected and another not, which reads as "further from 1" or "a third mechanism is
    // acting" -- both wrong verdicts pointing at problems that do not exist. Taking an argument
    // that did not exist before makes a missed call site a compile error instead.
    //
    // elapsedSeconds must be the interval between the PREVIOUS drain of the accumulator and this
    // one, not the loop's start-to-start period: the bytes accumulated over the former.
    void updateLinkInfoLeftLinkBandwidth(std::pair<uint32_t, uint32_t> agentIpAndPort,
                                         uint64_t accumulatedBytes,
                                         double elapsedSeconds);

    // The divisor the most recent call actually used. The acceptance gate asserts this
    // equals the independently measured interval for the same iteration, which is a check the
    // code can fail -- unlike "the loop period should read ~1000 ms", which stays true whether
    // or not the division was ever added.
    double lastRateDivisorSeconds() const { return m_lastRateDivisorSeconds.load(); }

    std::optional<Graph::vertex_descriptor> findVertexByIp(uint32_t ip) const;
    std::optional<Graph::vertex_descriptor> findVertexByIpNoLock(uint32_t ip) const;

    std::optional<Graph::edge_descriptor> findEdgeByAgentIpAndPort(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;
    std::optional<Graph::edge_descriptor> findEdgeByAgentIpAndPortNoLock(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;

    /// The edge leaving (agentIp, port), but only when its far end is a host (dstDpid == 0 --
    /// hosts carry no datapath id in this graph). Engaged for the last hop of a flow's path;
    /// nullopt for switch-to-switch edges and unknown ports.
    std::optional<Graph::edge_descriptor> findEdgeToHostByAgentIpAndPort(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;

    std::optional<Graph::edge_descriptor> findReverseEdgeByAgentIpAndPort(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;
    std::optional<Graph::edge_descriptor> findReverseEdgeByAgentIpAndPortNoLock(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;

    std::optional<std::pair<uint32_t, uint32_t>> getAgentKeyFromTheOtherSide(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;
    std::optional<std::pair<uint32_t, uint32_t>> getAgentKeyFromTheOtherSideNoLock(
        const std::pair<uint32_t, uint32_t>& agentIpAndPort) const;

    std::optional<Graph::edge_descriptor> findEdgeByDpidAndPort(
        std::pair<uint64_t, uint32_t> dpidAndPort) const;
    std::optional<Graph::edge_descriptor> findEdgeByDpidAndPortNoLock(
        std::pair<uint64_t, uint32_t> dpidAndPort) const;

    std::optional<Graph::edge_descriptor> findEdgeBySrcAndDstDpid(
        std::pair<uint64_t, uint64_t> srcDpidAndDstDpid) const;
    std::optional<Graph::edge_descriptor> findEdgeBySrcAndDstDpidNoLock(
        std::pair<uint64_t, uint64_t> srcDpidAndDstDpid) const;

    std::optional<Graph::edge_descriptor> findEdgeByHostIp(uint32_t hostIp) const;
    std::optional<Graph::edge_descriptor> findEdgeByHostIpNoLock(uint32_t hostIp) const;
    std::optional<Graph::edge_descriptor> findEdgeByHostIp(std::vector<uint32_t> hostIp) const;
    std::optional<Graph::edge_descriptor> findEdgeByHostIpNoLock(
        std::vector<uint32_t> hostIp) const;
    std::optional<Graph::edge_descriptor> findReverseEdgeByHostIp(uint32_t hostIp) const;
    std::optional<Graph::edge_descriptor> findReverseEdgeByHostIp(
        std::vector<uint32_t> hostIp) const;

    std::optional<Graph::edge_descriptor> findEdgeBySrcAndDstIp(uint32_t srcIp,
                                                                uint32_t dstIp) const;
    std::optional<Graph::edge_descriptor> findEdgeBySrcAndDstIpNoLock(uint32_t srcIp,
                                                                      uint32_t dstIp) const;

    void setEdgeDown(Graph::edge_descriptor e);
    void setEdgeDownNoLock(Graph::edge_descriptor e);
    void setEdgeUp(Graph::edge_descriptor e);
    void setEdgeUpNoLock(Graph::edge_descriptor e);
    void setEdgeEnable(Graph::edge_descriptor e);
    void setEdgeEnableNoLock(Graph::edge_descriptor e);
    void setEdgeDisable(Graph::edge_descriptor e);
    void setEdgeDisableNoLock(Graph::edge_descriptor e);

    /**
     * @brief Records that a link failure was DECLARED for @p e, and takes it down.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-6 -- the edge version of the vertex split documented below, arrived at
     * the same way and for the same reason. The two writers of edge liveness answer different
     * questions and must be different calls, because only one of them is allowed to survive a
     * topology poll:
     *
     *   setEdgeDown / setEdgeUp        -- an OBSERVATION. Discovery and the derived-liveness pass.
     *                                     Leaves `declaredDown` alone in both directions.
     *   setEdgeDownByDeclaration       -- an INTENT that was carried out: this link is to be down.
     *                                     `updateLinks` may not overrule it. The two writers below
     *                                     add the note that says who asked; no endpoint calls
     *                                     this one directly any more (B-23).
     *                                     [Co-developed with claude code -- Adam]
     *   setEdgeDownByReportedFailure   -- the same intent, PLUS the note that the control plane
     *                                     said it saw the break (/ndt/link_failure_detected).
     *   setEdgeDownByInjection         -- the same intent, PLUS the note that it was injected
     *                                     (/ndt/inject_link_failure), which only the body of
     *                                     clearEdgeDeclaredDown may end (B-23).
     *   applyReportedLinkRecovery      -- /ndt/link_recovery_detected. Spends that note, and only
     *                                     then withdraws the declaration -- never an injected one.
     *   clearEdgeDeclaredDown          -- the unconditional withdrawal:
     *                                     /ndt/inject_link_recovery.
     *
     * Calling setEdgeDown from the push path instead of this is the defect: it is
     * indistinguishable from the control plane's own opinion, so the next `updateLinks` lifts
     * `isUp` straight back -- measured 5 times in 5, within 30 s, on 2026-09-04.
     *
     * @warning The declaration is PERMANENT until it is withdrawn, and a topology poll
     *          is no longer the only thing that cannot end it: a bare `EventLinkAdd` rediscovery
     *          cannot either. That is the deliberate other half of FIXED-ISSUES B-6 -- the old failure mode was
     *          an injection that ended early and silently, and the new one is an injection that
     *          never ends. Both directions have to be asserted by anything that injects.
     */
    void setEdgeDownByDeclaration(Graph::edge_descriptor e);

    /**
     * @brief Declares @p e failed AND records that the control plane reported the break.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-6. /ndt/link_failure_detected, and nothing else, writes this (both
     * directions through setLinkDownByReportedFailure; a missing reverse edge is refused first and
     * nothing is written): it is Ryu's notification endpoint, so a call to it is the twin being
     * TOLD a link broke. /ndt/inject_link_failure writes setEdgeDownByInjection's body instead --
     * an operator asking for a link to be down is not the control plane observing that it is.
     *
     * The difference is spent by applyReportedLinkRecovery: one report, one withdrawal.
     *
     * On an edge that is `injected` the report is still recorded -- the control plane did see the
     * break, which the injection's netem caused -- and it buys nothing until
     * clearEdgeDeclaredDown ends the injection and spends it (B-23).
     */
    void setEdgeDownByReportedFailure(Graph::edge_descriptor e);

    /**
     * @brief Declares @p e failed AND records that the declaration is an injection.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-23. /ndt/inject_link_failure, and nothing else, writes this, through
     * setLinkDownByInjection. The `injected` note is what makes applyReportedLinkRecovery decline
     * for this edge even when a control-plane failure report stands for it, and only
     * clearEdgeDeclaredDown's body (/ndt/inject_link_recovery) clears it.
     */
    void setEdgeDownByInjection(Graph::edge_descriptor e);

    /**
     * @brief Applies a control-plane recovery report (/ndt/link_recovery_detected) to @p e.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-6, and the whole of the rule settled on 2026-09-07 after a live
     * run: **a withdrawal has to pair with a reported break.**
     *
     *   - `injected` set         -> the declaration is an injection, and only
     *                               clearEdgeDeclaredDown ends one. Leave everything alone,
     *                               including any standing report. Returns InjectionRetained
     *                               (B-23).
     *   - `failureReported` set  -> the report pairs with it. Spend it, withdraw any declaration,
     *                               mark the edge up. Returns Applied.
     *   - nothing reported, but a declaration is standing -> this is a bare rediscovery. Leave the
     *                               declaration AND `isUp` alone. Returns Retained.
     *   - nothing reported, nothing declared -> mark the edge up (the report is evidence and the
     *                               next poll may be 30 s away). Returns Applied.
     *
     * WHY: measured 2026-09-07 00:08 (a live OVS run). Killing Ryu and restarting it with the same argv made
     * `on_link_add` fire for every link LLDP rediscovered, and `intelligent_router.py` POSTs
     * /ndt/link_recovery_detected from there -- so within one second of the control plane coming
     * back, every standing declaration in the fabric had been withdrawn (9 of 9 samples over the
     * next 90 s). Nothing about the fabric had recovered; the controller had merely been restarted.
     *
     * @warning This is ONE lock acquisition on purpose. The old shape was
     *          `clearEdgeDeclaredDown(e); setEdgeUp(e);` from the handler -- two acquisitions with
     *          a window between them in which the edge published `is_up: false` with no
     *          declaration, which is the one combination a poll is allowed to lift.
     */
    LinkRecoveryOutcome applyReportedLinkRecovery(Graph::edge_descriptor e);

    /**
     * @brief Withdraws a standing link-failure declaration for @p e, unconditionally.
     *
     * The withdrawal /ndt/inject_link_recovery makes: an operator who injected a failure is
     * entitled to take it back without the control plane's agreement. Also spends any standing
     * failure report and the `injected` note, because the episode is over either way.
     *
     * Deliberately does NOT touch `isUp`: whether the link is carrying traffic again is discovery's
     * call, and discovery has evidence -- this call answers only "is the twin still holding a
     * declared failure against this edge". /ndt/inject_link_recovery raises the edge as well,
     * because a caller saying "it recovered" is itself evidence and the next poll may be 30 s away;
     * it does both through withdrawLinkDeclarationAndRaise, under one lock.
     * [Co-developed with claude code -- Adam]
     */
    void clearEdgeDeclaredDown(Graph::edge_descriptor e);

    /**
     * @brief The link writers: both directions of one link, under ONE lock.
     *
     * [Co-developed with claude code -- Adam]
     * Every link endpoint writes both directions of the link it names, and each of these is the
     * per-edge writer of the same name applied to @p fwd and then @p rev, in one critical section:
     *
     *   setLinkDownByReportedFailure     -- /ndt/link_failure_detected
     *   setLinkDownByInjection           -- /ndt/inject_link_failure
     *   applyReportedLinkRecovery        -- /ndt/link_recovery_detected; the two outcomes in order
     *   withdrawLinkDeclarationAndRaise  -- /ndt/inject_link_recovery: clearEdgeDeclaredDown and
     *                                       setEdgeUp on each direction
     *
     * Written apart, the two directions of a link can disagree, and not only while a request is
     * running. A reader that takes the lock between them sees the link down one way and up the
     * other, a state no request asked for. Worse, two requests whose directions interleave leave
     * it that way for good: an /ndt/inject_link_recovery that lands between the two halves of an
     * /ndt/inject_link_failure withdraws the first direction and leaves the second one injected.
     *
     * @warning withdrawLinkDeclarationAndRaise exists for the same reason as the @warning on
     *          applyReportedLinkRecovery. The handler used to call `clearEdgeDeclaredDown(e);
     *          setEdgeUp(e);`, two acquisitions, and an /ndt/inject_link_failure that landed
     *          between them was undone by the raise: the edge stayed injected and declared down
     *          with `isUp` true, and the topology poll never lowered it, because it only raises
     *          the links it lists.
     *
     * The event an endpoint emits per direction is emitted after the call returns, so a handler
     * of that event sees both directions written.
     */
    void setLinkDownByReportedFailure(Graph::edge_descriptor fwd, Graph::edge_descriptor rev);
    void setLinkDownByInjection(Graph::edge_descriptor fwd, Graph::edge_descriptor rev);
    std::pair<LinkRecoveryOutcome, LinkRecoveryOutcome>
    applyReportedLinkRecovery(Graph::edge_descriptor fwd, Graph::edge_descriptor rev);
    void withdrawLinkDeclarationAndRaise(Graph::edge_descriptor fwd, Graph::edge_descriptor rev);

    /// Whether a declared link failure is still standing for @p e.
    /// [Co-developed with claude code -- Adam]
    bool getEdgeDeclaredDown(Graph::edge_descriptor e);

    /// Whether an unspent control-plane failure report is standing for @p e.
    /// [Co-developed with claude code -- Adam]
    bool getEdgeFailureReported(Graph::edge_descriptor e);

    /// Whether the declaration standing for @p e was injected (B-23).
    /// [Co-developed with claude code -- Adam]
    bool getEdgeInjected(Graph::edge_descriptor e);

    /**
     * @brief Every `sN-ethM` this twin could have attached netem to: both ends of every
     *        switch-to-switch link, deduplicated, in graph order.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-6. Exactly the set /ndt/inject_link_failure can reach and no
     * wider: a switch with no `bridge_name` is skipped rather than guessed at, and host-facing
     * edges are excluded because the link endpoints refuse dpid 0 outright.
     *
     * 🆕 The host-facing sweep changed what this is FOR, not what it contains. It was the startup sweep's scope;
     * it is now the sweep's Link classifier, and the sweep reads the whole machine.
     */
    std::vector<std::string> mininetLinkInterfaces() const;

    /**
     * @brief Every `sN-ethM` a HOST hangs off: the switch-side port of each host attachment.
     *
     * [Co-developed with claude code -- Adam]
     * Derived from the graph the same way as mininetLinkInterfaces(): the SWITCH end of an
     * edge whose other end is a HOST. Deduplicated, in graph order, and a switch with no
     * `bridge_name` is skipped rather than guessed at.
     *
     * @note The host's OWN interface (`h<N>-eth0`) is not here and cannot be: it lives in the
     *       host's network namespace, and this process reads the root namespace. Naming the
     *       boundary is the point -- see warnAboutResidualNetem.
     */
    std::vector<std::string> mininetHostFacingInterfaces() const;

    /**
     * @brief Startup sweep: does the machine already carry netem this kernel does not know about?
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md B-6. Decided 2026-09-06: **WARN, do not clear, and do
     * not turn it into a declaration.** Widened on 2026-09-07 from "both ends of every
     * switch-to-switch link" to **every Mininet interface this machine's root namespace shows**.
     *
     * A declaration lives in this process and a netem lives in the machine's qdisc tree, so a
     * kernel restart separates them: `declaredDown` is deliberately not read back from any file
     * (see EdgeProperties), which makes a fresh kernel's clean `down_reason` say nothing at all
     * about whether packets are flowing. This is the one line that stops that from being silent.
     *
     * 🔴 WHY THE SCOPE HAD TO GROW. The first sweep read only the interfaces
     * /ndt/inject_link_failure can write to, on the reasoning that residue anywhere else has no
     * owner this kernel can name. But that is not where this repository's faults land:
     * testbed_topo.py attaches hosts to s1..s4 at ports 3 and up, and the chaos harness's DEFAULT
     * netem interface is `s1-eth3` (doc/audit/2026-08-28_chaos-harness/harness/chaos.py:487,544)
     * -- a host-facing port. For exactly those faults the sweep's silence was a false all-clear,
     * which is the one thing it exists not to be. The answer is not to shrink what is reported but
     * to say whose it is: an interface is now reported as a link end, as a host-facing port, or as
     * a name this topology does not contain, and an operator reads the classification.
     *
     * 🔴 AND WHAT IT STILL CANNOT SEE. `h<N>-eth0` lives inside the host's network namespace.
     * Reaching it needs `mnexec -a <pid>`, which is a different privilege and a different failure
     * mode, so the sweep deliberately stops at the root namespace. **This sweep being quiet does not
     * mean the fabric is clean; it means the root namespace is.** Stated in the API manual §2b.
     *
     * It does NOT clear the netem: removing a fault this process did not create would destroy
     * whatever experiment did create it, and `tools/test_workflow/faults.sh` is entitled to have
     * netem on an interface. It does NOT declare the edge down either: inventing a declaration
     * from a qdisc reading would be the twin manufacturing its own evidence. Both of those get
     * WIDER, not narrower, once host-facing and unknown interfaces are in scope: the sweep now
     * sees residue it could not possibly own.
     *
     * @param run the tc seam; production passes utils::netem::readOnlyTcRunner() -- **not**
     *        realTcRunner(), because the bare `tc qdisc show` this issues is outside the tc sudoers
     *        rules NetemLinkFault.hpp lists and needs no privilege anyway. See readOnlyTcRunner.
     * @return what was found and whose it is, in the order the qdisc tree lists it. Empty on a
     *         clean root namespace, on an unreadable tree (a WARN says which), and on every
     *         non-MININET deployment (there is no Mininet interface to read).
     */
    std::vector<ResidualNetem> warnAboutResidualNetem(const utils::netem::TcRunner& run);

    void setVertexDown(Graph::vertex_descriptor v);
    void setVertexUp(Graph::vertex_descriptor v);
    bool getVertexIsUp(Graph::vertex_descriptor v);

    /**
     * @brief Records that a commanded power-off for @p v was carried out, and takes it down.
     *
     * [Co-developed with claude code -- Adam]
     * The two writers of vertex liveness answer different questions and must be
     * different calls, because only one of them is allowed to survive a topology poll:
     *
     *   setVertexDown / setVertexUp        -- an OBSERVATION. The 1 Hz liveness worker, and the
     *                                         readopt-confirmed end of powerOn. Leaves
     *                                         `adminPoweredOff` alone in both directions.
     *   setVertexPoweredOffByCommand       -- an INTENT that was carried out. Called only from a
     *                                         power strategy, only where the actuation was
     *                                         confirmed. Discovery may not overrule it.
     *   clearVertexAdminPowerOff           -- that intent is spent: a process is serving again.
     *
     * Calling setVertexDown from a power path instead of this is the defect: it is
     * indistinguishable from the liveness worker's opinion, so the next `updateSwitches` lifts
     * `isUp` straight back and no later poll ever writes false again.
     */
    void setVertexPoweredOffByCommand(Graph::vertex_descriptor v);

    /**
     * @brief Forgets a commanded power-off, because a power-on has confirmed a process is up.
     *
     * Deliberately does NOT touch `isUp`: whether the switch is *usable* is still the business of
     * the caller that can tell (powerOn only claims up once readopt succeeded), and of the
     * liveness worker. This call answers only "is the twin still holding an off command against
     * this switch". [Co-developed with claude code -- Adam]
     */
    void clearVertexAdminPowerOff(Graph::vertex_descriptor v);

    /// Whether a commanded power-off is still standing for @p v.
    /// [Co-developed with claude code -- Adam]
    bool getVertexAdminPoweredOff(Graph::vertex_descriptor v);
    void setVertexEnable(Graph::vertex_descriptor v);
    void setVertexDisable(Graph::vertex_descriptor v);
    std::pair<uint64_t, uint32_t> getEdgeStats(Graph::edge_descriptor e) const;
    std::pair<uint64_t, uint32_t> getEdgeStatsNoLock(Graph::edge_descriptor e) const;
    std::set<sflow::FlowKey> getEdgeFlowSet(Graph::edge_descriptor e) const;
    std::set<sflow::FlowKey> getEdgeFlowSetNoLock(Graph::edge_descriptor e) const;
    Graph getGraph() const;

    /**
     * @brief Runs @p fn on the graph under one shared hold of the graph mutex, without a copy.
     *
     * [Co-developed with claude code -- Adam]
     * For a reader that needs one consistent view of every edge, once: getGraph() would copy
     * every edge's flow set to give it that. @p fn must not call back into this monitor (the
     * mutex is not recursive), must not take another lock, and must not keep a reference to the
     * graph after it returns.
     */
    template <typename Fn>
    void visitGraphShared(Fn&& fn) const
    {
        std::shared_lock lock(*m_graphMutex);
        std::forward<Fn>(fn)(static_cast<const Graph&>(*m_graph));
    }

    void setVertexDeviceName(Graph::vertex_descriptor v, std::string name);
    void setVertexNickname(Graph::vertex_descriptor v, std::string name);
    bool getVertexIsEnabled(Graph::vertex_descriptor v);
    void setMininetBridgePorts(Graph::vertex_descriptor v, std::vector<std::string> ports);
    std::vector<std::string> getMininetBridgePorts(Graph::vertex_descriptor v);

    // [Co-developed with claude code -- Adam]
    // A-4f. The sFlow sibling of the two above, and stored the same way for the same reason:
    // `ovs-vsctl del-br` destroys the bridge's sFlow record and the address on its agent
    // interface, so the graph has to hold them across the power cycle or they are gone.
    void setBridgeSflowState(Graph::vertex_descriptor v, SflowBridgeState state);
    SflowBridgeState getBridgeSflowState(Graph::vertex_descriptor v);
    double getAvgLinkUsage(const Graph& g) const;

    std::optional<Graph::vertex_descriptor> findSwitchByDpid(uint64_t dpid) const;
    std::optional<Graph::vertex_descriptor> findSwitchByDpidNoLock(uint64_t dpid) const;

    /**
     * @brief Returns which data plane a switch runs, in O(1).
     *
     * Built once when the topology loads. Callers on the flow-install hot path use this
     * instead of getGraph() + findSwitchByDpid(): the former deep-copied the entire BGL
     * graph (every vertex string, ip vector and ecmp group) and the latter did an O(V)
     * scan, once per flow entry, from one worker thread per DPID.
     *
     * @return nullopt when the dpid is not a switch in the loaded topology. Callers must
     *         treat that as an error rather than defaulting to a data plane.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::optional<SwitchKind> getSwitchKind(uint64_t dpid) const;

    /**
     * @brief The topology file this run actually uses.
     *
     * Single source of truth, honouring the NDTWIN_TOPO_FILE override. Every read and
     * every write of the topology JSON must go through this: the device-rename paths used
     * to hardcode the OVS file, so renaming a device while running the P4 fabric wrote
     * into the wrong topology.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::string activeTopologyPath() const;

    /**
     * @brief Where the names the API set are kept -- NEVER inside setting/.
     *
     * Since 2026-09-06 the kernel no longer writes the model file at all; a rename lands
     * here instead and is laid back over the graph the next time the topology loads. The
     * path is derived from activeTopologyPath(), one overlay per model, because dpids 1-10
     * exist in BOTH the OVS and the P4 topology -- a single shared overlay would put OVS
     * nicknames onto a bmv2 fabric, which is the same collision the comment above
     * activeTopologyPath() records as having corrupted a topology file once already.
     *
     * NDTWIN_NICKNAME_OVERLAY overrides it outright (tests, and anyone running the kernel
     * from a directory that has no .test_run/). An empty value counts as unset.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::string nicknameOverlayPath() const;

    /**
     * @brief Lays the overlay's names over the graph. The caller holds the graph WRITE lock.
     *
     * Called as the last act of the static load, so `get_nickname` and `get_graph_data`
     * -- both of which read VertexProperties straight out of the graph -- answer with the
     * name the operator set rather than the one the shipped model file carries.
     *
     * Never throws: a missing overlay is the normal case, and an unreadable one is a
     * warning, because a kernel that refuses to start over a cosmetic file is worse than
     * one that starts with the shipped names.
     *
     * [Co-developed with claude code -- Adam]
     */
    void applyNicknameOverlayNoLock();

    /**
     * @brief Groups the loaded switches by data plane, for validation and logging.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::map<SwitchKind, std::vector<uint64_t>> getSwitchKindGroups() const;

    /**
     * @brief Sets the three `/v1.0/topology/` URLs (switches, hosts, links) from a base.
     *
     * [Co-developed with claude code -- Adam]
     */
    void setTopologyApiUrls(const std::string& base);

    /**
     * @brief The three URLs the topology poll will actually fetch: switches, hosts, links.
     *
     * [Co-developed with claude code -- Adam]
     * The read side of setTopologyApiUrls, and the only way to observe which control plane this
     * monitor is aimed at. It exists because the default used to be a file-local constant
     * hard-coding localhost:8080 rather than AppConfig::RYU_IP_AND_PORT, and no test could see
     * the difference -- the symptom of the bug was a poll that quietly fetched nothing, which
     * looks identical to a control plane with nothing to report.
     */
    const std::array<std::string, 3>& topologyApiUrls() const { return m_ryuUrl; }

    /**
     * @brief Aims the topology poll at Ryu or at the P4 proxy, based on the loaded switch kinds.
     *
     * @details
     * Must run after the topology file is loaded; calling it earlier always sees an empty graph
     * and silently keeps the Ryu default. Only an all-bmv2 topology is re-pointed.
     *
     * [Co-developed with claude code -- Adam]
     */
    void configureTopologyApiUrls();

    /**
     * @brief Fails loudly when the loaded topology mixes data planes.
     *
     * The strategy dispatch is per-DPID and would happily drive a mixed fabric, but
     * nothing else in the stack is ready for one: a single Mininet run is either OVS or
     * bmv2, and the telemetry and liveness paths assume one kind. Validating here turns a
     * confusing runtime mixture into a clear startup error. Enabling mixed topologies
     * later means relaxing this check, not redesigning the dispatch.
     *
     * 🔴 IT ANSWERS FALSE FOR TWO DIFFERENT GRAPHS, AND SINCE 2026-09-07 BOTH ARE REFUSALS.
     * A graph with more than one switch kind is the mixed-fabric case; a graph with NO switches is the
     * other. Both are decided from the DOCUMENT in
     * validateStaticTopologyJson, before the first add_vertex, so a file that reaches this
     * function has already passed both; the call at the end of parseStaticTopologyFile uses this
     * return value as the second layer. `allowMixed` relaxes only the mixture: a switchless
     * topology is refused whatever the flag says, because the flag is an opt-in to running two
     * data planes and not to running none.
     *
     * @param allowMixed when true, logs the mixture as a warning instead of failing.
     * @return true when the topology is acceptable.
     *
     * [Co-developed with claude code -- Adam]
     */
    bool validateDataPlaneHomogeneity(bool allowMixed) const;

    std::optional<Graph::vertex_descriptor> findSwitchByIp(uint32_t ip) const;
    std::optional<Graph::vertex_descriptor> findSwitchByIpNoLock(uint32_t ip) const;

    std::optional<Graph::vertex_descriptor> findVertexByMac(uint64_t mac) const;
    std::optional<Graph::vertex_descriptor> findVertexByMacNoLock(uint64_t mac) const;

    std::optional<Graph::vertex_descriptor> findVertexByMininetBridgeName(
        const std::string& name) const;
    std::optional<Graph::vertex_descriptor> findVertexByMininetBridgeNameNoLock(
        const std::string& name) const;

    std::optional<Graph::vertex_descriptor> findVertexByDeviceName(const std::string& name) const;
    std::optional<Graph::vertex_descriptor> findVertexByDeviceNameNoLock(
        const std::string& name) const;

    std::map<uint64_t, std::string> m_dpidToIpStrMap;
    std::map<std::string, std::string> m_dpidStrToIpStrMap;
    std::map<std::string, uint64_t> m_ipStrToDpidMap;
    std::map<std::string, std::string> m_ipStrToDpidStrMap;

    std::vector<sflow::Path> getAllPathsBetweenTwoHosts(sflow::FlowKey flowKey,
                                                        uint64_t swDpid,
                                                        uint64_t dstSwDpid);

    /// @return false when no switch in the graph carries that dpid, in which case nothing was
    ///         written. The caller answers an operator and must not report work it did not do.
    bool disableSwitchAndEdges(uint64_t dpid);
    bool enableSwitchAndEdges(uint64_t dpid);

    std::vector<sflow::Path> bfsAllPathsToDst(
        const Graph& g,
        Graph::vertex_descriptor dstSwitch,
        const uint32_t& dstIp,
        const std::vector<uint32_t>& allHostIps,
        std::unordered_map<uint64_t,
                           std::vector<std::tuple<uint32_t, uint32_t, uint32_t, uint32_t>>>&
            newOpenflowTables);

    json getStaticTopologyJson();

    // for llm
    /**
     * @brief Bandwidth and status of the link between two switches, identified by **IP address**.
     *
     * [Co-developed with claude code -- Adam]
     * The parameters were named `dpid1`/`dpid2` here while the definition names them `ip1_str`/
     * `ip2_str` and parses them with `ipStringToUint32` + `findSwitchByIpNoLock`. Behaviour was
     * never wrong -- the one caller (IntentTranslator's GET_A_LINK_BANDWIDTH_UTILIZATION branch)
     * passes the result of `getSwitchIpByName` -- but it stores it in a variable called
     * `dpid1_opt` under a comment saying "Get the DPIDs", so every name on the path said dpid and
     * only the body said IP.
     * Renamed rather than left alone because it has already cost someone a wrong call: a test
     * written against this declaration passed dpids, landed in the not-found branch, and the reply
     * on that branch carries `error`/`missing_devices` and **no `status` key** at all.
     */
    json getLinkBandwidthBetweenSwitches(const std::string& switchIp1, const std::string& switchIp2);
    json getTopKCongestedLinksJson(int k);
    // for llm

    bool touchEdgeFlow(Graph::edge_descriptor e, const sflow::FlowKey& key);

  private:
    std::mutex m_configurationFileMutex;
    /// Thread entry: a try/catch around runLoop(), so nothing reaches std::terminate.
    void run();
    /// The poll loop proper. Everything run() used to be.
    void runLoop();

  protected:
    /**
     * @brief Applies one control-plane topology reply to the graph.
     *
     * Protected rather than private for the same reason as loadStaticTopologyFromFile below: these
     * are the discovery writers, and the property worth testing about them is what they must
     * *not* do -- overwrite an operator's `adminDisabled`. Driving them with a poll-shaped reply
     * is the only way to assert that without standing up Ryu.
     *
     * [Co-developed with claude code -- Adam]
     */
    void updateSwitches(const std::string& topologyData);
    void updateHosts(const std::string& topologyData);
    void updateLinks(const std::string& topologyData);

    /**
     * @brief Moves what a repeatedly-unusable switch carries to down, and says why.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md F-14 and F-16. The three discovery writers above assign `isUp = true`
     * at six sites and `false` at none, and the only writers of `false` anywhere in the process
     * are the power actuation paths, the liveness poll (switch vertices only -- see "Hosts are
     * deliberately not touched here" in DeviceConfigurationAndPowerManager::pingWorker) and
     * `/ndt/link_failure_detected`, which is keyed on a pair of dpids and so cannot name a
     * host-facing edge at all. Between them, no host vertex and no host-facing edge had any path
     * to `false`.
     *
     * What this does NOT do, and why. The obvious repair is to make the poll reconciling --
     * remember what the control plane reported this pass and take down whatever it stopped
     * reporting. That repair is unrunnable on the feed that matters: **both control planes'
     * host tables are append-only.** Ryu's `HostState` (ryu/topology/switches.py:190-200) is a
     * `setdefault` map with no timeout, whose only deletion path fires when a port turns out not
     * to be an edge port; the P4 proxy's graph says so in its own words at
     * p4_proxy/proxy_agent/topology_manager.py:539 -- "The graph is append-only -- nothing
     * anywhere calls remove_node/remove_edge". A host that has been unplugged for an hour is
     * still in both replies. Absence-based reconciliation would compile, would pass any unit
     * test that feeds it a reply with the host removed, and would never once fire against a real
     * control plane. On the links feed it would be worse than useless: a legal empty array from
     * a converging Ryu would take the whole graph down, which is the failure
     * kTopologyConnectTimeoutSeconds exists to prevent.
     *
     * So this derives instead of reconciling, from the one signal that *is* evidence-backed:
     * the switch's own liveness, which the 1 Hz poll writes through a three-state policy
     * (`ovsLivenessFor` / `p4LivenessFor`) where "could not tell" never writes the graph. A
     * vertex reading `isUp = false` therefore means some poll positively observed the switch
     * absent. Everything reachable only through such a switch is unreachable, and that is a
     * statement the twin is entitled to make.
     *
     * Recovery clears the reason but does **not** set anything back up: bringing a thing up is
     * discovery's job, because discovery has evidence for it. A derivation that both took
     * something down and put it back would be the seventh site in this file asserting liveness
     * it never observed.
     *
     * Called at the end of updateGraph, so within one pass the discovery writers run first and
     * this has the last word. Protected for the same reason as the writers above: the property
     * worth testing is what it does to a graph, and that needs no Ryu.
     */
    void reconcileDerivedLiveness();

    /**
     * @brief Consecutive topology polls a switch must be unusable before what it carries is
     *        taken down.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The noise this guards against is not in the derivation, which has none -- it is in the
     * signal being derived from. `isUp = false` on a switch is a positive observation (the
     * bridge list was read and the bridge was absent), but a power cycle produces a real one
     * between `del-br` and `add-br`, and so does a bmv2 restart.
     *
     * Two, not one, because one would let that window isolate a dozen hosts and put them back
     * a poll later. Two, not more, because the poll is 5 s while converging and 30 s after
     * (run()), so two passes already span at least five independent 1 Hz liveness observations
     * -- and every extra pass is another 30 s in which an isolated host reads as connected,
     * which is the optimistic direction this whole family of defects lives in.
     *
     * Recovery is deliberately asymmetric at one pass: a switch that answers is unambiguous,
     * and being slow in that direction means reporting an outage that has ended.
     */
    static constexpr unsigned kMissesBeforeIsolating = 2;

    /**
     * @brief Applies one poll's three replies and then re-derives what they cannot say.
     *
     * [Co-developed with claude code -- Adam]
     * Moved from private to protected alongside the writers it calls, for a reason a mutation
     * gate made concrete: with the derivation reachable only through this function, a test that
     * calls reconcileDerivedLiveness() directly proves the derivation works and proves nothing
     * about it being wired to anything. Deleting the call from the body left every test green.
     *
     * The ordering inside it is load-bearing -- the discovery writers raise, this lowers, and
     * lowering must come last -- so the ordering is the thing that needs a test, and this is the
     * only seam through which one can see it.
     */
    void updateGraph(const std::string&, const std::string&, const std::string&);

  public:
    /**
     * @brief What the last poll round was, in the shape /ndt/get_graph_data serves it.
     *
     * [Co-developed with claude code -- Adam]
     * The third channel of the A-2 fix, and the one the 2026-09-03 evidence
     * showed was missing entirely:
     * with /links answering HTTP 500 the graph read 14/14 nodes and 40/40 edges up and the
     * response's top-level keys were exactly ["edges","nodes"] -- no field anywhere said the
     * round had been half-read. A log line only helps someone already reading the log; every
     * consumer of the graph reads this endpoint instead.
     *
     * Additive: a new top-level key on an object `tools/contract_test/spec.py:235` declares
     * non-strict (`schema.py:138`, `Obj(strict=False)` exists so "a kernel that *adds* a field is
     * not breaking anything"). Same additive rule the flow-table path used for `stale_since` /
     * `stale_polls` / `last_error`, and for the same reason: wrapping or reshaping breaks the two
     * out-of-repo consumers, adding a key breaks none of them.
     */
    json pollRoundJson() const;

    /**
     * @brief The model this kernel actually loaded: its path, the sha256 of its bytes at the
     *        moment they were read, and when that was. Empty object when nothing has loaded.
     *
     * [Co-developed with claude code -- Adam]
     * `tools/test_workflow/run_layers.sh` chose the model to validate the graph against from
     * (data plane, live host count) and never asked the kernel which file it had opened.
     * `setting/` holds two models with the same ten dpids and the same 10/4/40 cardinality
     * (StaticNetworkTopologyP4_10Switches_4Hosts.json and the OVS family's 4-host file), so
     * validating fabric A against model B was green **by construction** -- the per-node identity
     * checks pass because the numbers agree, and no check anywhere could see that the twin was
     * describing a different network. The instrument could not know what it was testing.
     *
     * Three fields rather than one, and the sha is of the FILE'S BYTES rather than of its path:
     * a path answers "which file", a hash answers "which contents", and the failure this exists
     * to catch -- a model edited while the kernel holds the old one in memory -- moves only the
     * second. `topology_loaded_at` is what lets a reader date the answer.
     *
     * 🔴 Recorded at load and never recomputed. Re-reading the file per request would report
     * whatever is on disk NOW, which is precisely the thing a consumer must be able to compare
     * against; the kernel's job here is to say what it is serving, not what the disk says.
     *
     * 🔴 Absence is meaningful. A kernel built before this change (baseline `28b8b13`) serves
     * none of the three keys, and a consumer that meets that must read it as "the kernel did not
     * say" -- not as a licence to guess. Additive top-level keys on a non-strict object, the same
     * additive rule as `topology_round` above.
     */
    json loadedTopologyJson() const;

  protected:
    /**
     * @brief Loads nodes and edges from a topology JSON.
     *
     * Protected rather than private so tests can load a purpose-built topology without
     * standing up the Ryu REST calls that pollControlPlaneTopology performs. Same seam
     * pattern as IPowerStrategy::executeSystemCommand.
     *
     * [Co-developed with claude code -- Adam]
     */
    void loadStaticTopologyFromFile(const std::string& path);

    /**
     * @brief The body of loadStaticTopologyFromFile, reporting where it got to.
     *
     * @param where set to a description of the node or edge currently being read, so the
     *        wrapper can name it when this throws. Empty means nothing was reached.
     *
     * [Co-developed with claude code -- Adam]
     */
    void parseStaticTopologyFile(const std::string& path, std::string& where);

    /**
     * @brief One startup WARN naming every switch this build has no power/telemetry path for.
     *
     * [Co-developed with claude code -- Adam]
     * The `switch_kind` exemption is granted silently
     * at load time; this is the line that says it happened. Prints nothing when no switch is
     * exempt. The full reasoning, including why this is WARN rather than INFO and why it is not
     * made redundant by `power_path` on the wire, is at the definition.
     *
     * 🔴 NoLock: parseStaticTopologyFile holds a unique_lock on m_graphMutex, which is not
     * recursive, so this must not take one. A caller that does not already hold the lock must.
     */
    void warnAboutSwitchesWithNoBrandPathNoLock() const;

    /**
     * @brief Let this monitor load a topology whose switches are not all one data plane.
     *
     * [Co-developed with claude code -- Adam]
     * Defaults to AppConfig::ALLOW_MIXED_DATAPLANE, which is a `static constexpr bool`
     * and therefore not something a test can vary. That did not matter while the homogeneity
     * check only logged; it matters now that the check REFUSES, because "a mixed topology is
     * still accepted when the operator has opted in" became a claim about loading, and a claim
     * with no way to assert it is a claim nobody is keeping.
     *
     * Protected rather than public, and for the same reason as loadStaticTopologyFromFile above:
     * it is a seam for tests, not an operator control. The supported way to run a mixed fabric is
     * still the compile-time flag -- there is deliberately no endpoint, no CLI switch and no
     * setter reachable from outside this class hierarchy, because "mixed" disables assumptions
     * the telemetry and liveness paths make and must not be flippable at run time.
     */
    void setAllowMixedDataPlane(bool allow)
    {
        m_allowMixedDataPlane = allow;
    }

    /**
     * @brief Builds the curl command for one topology endpoint.
     *
     * [Co-developed with claude code -- Adam]
     * Extracted for the same reason as DeviceConfigurationAndPowerManager::buildFlowStatsCommand:
     * the method around it needs a live control plane, so nothing inside it can be asserted, but
     * the wire format can -- and here the wire format *is* the fix. See
     * kTopologyConnectTimeoutSeconds for why both deadlines are on it.
     */
    static std::string buildTopologyFetchCommand(const std::string& url);

    /**
     * @brief What separates the body from the HTTP status in one fetch's captured stdout.
     *
     * [Co-developed with claude code -- Adam]
     * `utils::execCommand` is a plain popen(): it hands back stdout and throws the exit status
     * away, so before this the status line was not merely ignored, it was unreachable. curl's
     * `--write-out` is the one channel that survives that, because it writes to the same stdout
     * the body does. The marker is deliberately not JSON and deliberately long: it is split on
     * from the RIGHT, so a body that happens to contain it still cannot move the split.
     *
     * `%{http_code}` is 000 when curl never got a status line at all -- refused connection,
     * DNS failure, or either of the two deadlines -- which is exactly the case that was already
     * being detected by the empty body, so the two agree rather than compete.
     */
    static constexpr const char* kHttpStatusSentinel = "@@ndt-topology-http-status@@";

    /**
     * @brief How one endpoint's reply turned out.
     *
     * [Co-developed with claude code -- Adam]
     * Observed 2026-09-03: the test was `!body.empty()` and nothing else, so an HTTP 500 with a JSON error body, a 200
     * carrying a JSON object instead of an array, and a 200 carrying `<html>not json</html>` all
     * counted as answered and the round was recorded Complete. Measured, each arm held for at
     * least three poll intervals; only a genuinely empty body ever went red.
     *
     * The vocabulary is the flow-table path's, on purpose -- `no_response`, `reported_failure`,
     * `unparseable` are spelled exactly as `StaleTableCarryForward.hpp` spells them, so a consumer
     * or a scraper that already switches on one path's tokens needs no second table for this one.
     * `wrong_shape` is new to both and is added to both (see classifyFlowStatsReply): it is the
     * case where the body parses and is still not the thing the endpoint promised.
     */
    enum class EndpointOutcome
    {
        Ok,              ///< 2xx, non-empty, parses, and is the JSON array the endpoint promises.
        NoResponse,      ///< Nothing came back at all: status 000, or an empty body.
        ReportedFailure, ///< The control plane answered, with a non-2xx status.
        Unparseable,     ///< 2xx, non-empty, and not JSON.
        WrongShape       ///< 2xx and valid JSON, but not the array this endpoint must return.
    };

    /// @see EndpointOutcome. Kept as literals a runbook can grep, next to the enum they name.
    static constexpr const char* kOutcomeOk = "ok";
    static constexpr const char* kOutcomeNoResponse = "no_response";
    static constexpr const char* kOutcomeReportedFailure = "reported_failure";
    static constexpr const char* kOutcomeUnparseable = "unparseable";
    static constexpr const char* kOutcomeWrongShape = "wrong_shape";

    /// The token for @p outcome. Never a sentence: this is what lands in the API and the log.
    static const char* endpointOutcomeToken(EndpointOutcome outcome);

    /**
     * @brief One endpoint's reply, after the status has been read.
     *
     * [Co-developed with claude code -- Adam]
     * `body` is empty unless the reply is usable, and that is the load-bearing part: it is what
     * lets every writer downstream keep the early-return-on-empty behaviour it already had, so a
     * 500's error body is no longer fed to updateLinks. Before this it was -- the only trace a
     * 500 /links left in the log was 16 lines of "ignoring a links entry with no src/dst
     * endpoint", which reads like a malformed fabric rather than a failed read.
     */
    struct EndpointReply
    {
        std::string body;
        long httpStatus{0};
        EndpointOutcome outcome{EndpointOutcome::NoResponse};

        bool usable() const { return outcome == EndpointOutcome::Ok; }
    };

    /**
     * @brief Splits one fetch's captured stdout into body + status and judges it.
     *
     * [Co-developed with claude code -- Adam]
     * Pure and static for the same reason as buildTopologyFetchCommand: the method around it
     * needs a live control plane, so nothing inside it can be asserted, but this rule can -- and
     * this rule is the fix. Feed it what curl printed; it decides which of the five outcomes the
     * endpoint produced.
     *
     * 🔴 `[]` stays an answer. A 200 carrying two bytes of empty JSON array is Ok, not
     * NoResponse and not WrongShape: an OVS fabric answers exactly that on all three endpoints
     * until LLDP has finished discovering, which is every boot, and calling it a fault is the
     * mistake this file has already made once in the other direction.
     */
    static EndpointReply classifyEndpointReply(const std::string& rawCurlOutput);

    /**
     * @brief Seconds curl may spend reaching the control plane before giving up on one request.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md A-2. This poll used to be three bare `curl -s` calls through
     * utils::execCommand, which is a plain popen(): no deadline anywhere, so an unresponsive
     * controller held the polling thread until the process exited. Measured once at 733 seconds
     * and still climbing -- the twin showed all 40 links down and 10 switches disabled while the
     * fabric forwarded at 0% loss, and nothing recovered it short of a restart.
     *
     * Two deadlines because they cover different failures, both observed in this repo:
     * connect-timeout is the one that bit FlowLinkUsageCollector, where a curl to a `localhost`
     * that resolved to an IPv6 loopback nobody was listening on took **131 seconds** because the
     * SYNs were dropped rather than refused; max-time bounds a control plane that accepts the
     * connection and then stalls mid-body, which is the shape of the Ryu wedge itself.
     *
     * 2 s and 5 s: the poll runs every 5 s while converging and every 30 s afterwards, and makes
     * three of these requests in sequence. A fully wedged control plane therefore costs at most
     * ~15 s per pass instead of the rest of the run. The comparable in-repo numbers are the 1 Hz
     * liveness poll's `--max-time 3` and this exact wedge's `--connect-timeout 2 --max-time 10`.
     */
    static constexpr int kTopologyConnectTimeoutSeconds = 2;
    /// @see kTopologyConnectTimeoutSeconds
    static constexpr int kTopologyRequestTimeoutSeconds = 5;

    /**
     * @brief How much of one control-plane poll round answered.
     *
     * [Co-developed with claude code -- Adam]
     * doc/FIXED-ISSUES.md A-2, a related gap. One round fetches switches,
     * hosts and links as three separate requests, and updateSwitches/updateHosts/updateLinks each
     * return early on an empty body -- so a round where only some endpoints answer still applies
     * the part that did, leaving a graph assembled from replies of two different ages.
     *
     * That application policy is deliberately UNCHANGED. See noteAndAnnouncePollRound for why
     * all-or-nothing is the wrong direction for this particular bug. What was missing is that the
     * mixed-age graph was indistinguishable from one a complete round produced: nothing in the
     * log and nothing in this object said which of the two had just happened.
     */
    enum class PollRoundKind
    {
        /// No round has finished yet. The initial value, and never a classification result --
        /// starting at Silent would report a wedge before the first request had been made.
        NotYetPolled,
        /// All three endpoints were READ: 2xx, parsed, and the promised array. Until 2026-09-03
        /// this said "produced a body", and that is the defect -- a 500 produces a body.
        Complete,
        Partial, ///< At least one endpoint was read and at least one was not.
        /// None was read. Note this now covers a control plane answering 500 on all three, which
        /// is not silence; the endpoint-level tokens carry that distinction and the log line
        /// beside m_topologyFetchFailures still separates the two by naming the reason.
        Silent
    };

    /**
     * @brief Classifies one round from whether each endpoint produced a body.
     *
     * [Co-developed with claude code -- Adam]
     * Pure and static for the same reason as buildTopologyFetchCommand: the method around it
     * needs a live control plane, so nothing inside that method can be asserted, but this rule
     * can. Never returns NotYetPolled -- a finished round is one of the other three.
     */
    static PollRoundKind classifyPollRound(EndpointOutcome switches,
                                           EndpointOutcome hosts,
                                           EndpointOutcome links);

    /**
     * @brief Whether this round earns the partial-round line, given what the previous round was.
     *
     * [Co-developed with claude code -- Adam]
     * Edge-triggered, the same shape and for the same reason as m_topologyFetchFailures: this
     * poll repeats every 5-30 s forever, and a control plane that stays half-wedged must not
     * write a line per poll until the disk fills. A Silent round does not earn this line -- the
     * warning next to m_topologyFetchFailures already owns that case, and saying it twice would
     * make the two faults harder to tell apart rather than easier.
     */
    static bool shouldAnnouncePartialRound(PollRoundKind previous, PollRoundKind current);

    /**
     * @brief Records this round's completeness and announces a newly partial one.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Takes the three reply bodies rather than reading them from the poll, so a test can drive it
     * with poll-shaped replies without standing up Ryu. Same seam pattern as the discovery
     * writers above.
     *
     * 🔴 An empty body and an empty JSON list are NOT the same thing, and this is the one place
     * the difference is decided. utils::execCommand returns curl's stdout and swallows its exit
     * status, so a request that timed out yields "" while a fabric that genuinely has no links
     * yields "[]" -- two bytes, and a perfectly good answer. An OVS fabric reports exactly that
     * for as long as LLDP has not finished discovering, which is every boot. Keying silence on
     * anything but `empty()` would turn that normal state into a reported fault, which is the
     * mistake this file has already made in the other direction once.
     *
     * @return this round's kind, which is also what lastPollRoundKind() will now report.
     */
    PollRoundKind noteAndAnnouncePollRound(const EndpointReply& switches,
                                           const EndpointReply& hosts,
                                           const EndpointReply& links);

    /**
     * @brief What the most recently finished poll round was; NotYetPolled before the first.
     *
     * [Co-developed with claude code -- Adam]
     * The readable half of the fix. The log line says a mixed-age graph was applied; this says so
     * to anything that can hold a reference to the monitor, which is what a test can check and
     * what a future /ndt/get_graph_data freshness field would read.
     */
    PollRoundKind lastPollRoundKind() const { return m_lastPollRoundKind; }

    /**
     * @brief The grep token on the partial-round line.
     *
     * [Co-developed with claude code -- Adam]
     * Named so a runbook, a log scraper and the test cannot drift apart -- but the test asserts
     * the literal as well as this constant, because a test that only compares against this symbol
     * would follow a rename and stay green while every existing scraper broke.
     */
    static constexpr const char* kPartialRoundToken = "topology-round-partial";

  private:
    void initializeMappingsFromGraph();
    void flushEdgeFlowLoop();

    /// The body of setEdgeDownByDeclaration, for a caller that already holds *m_graphMutex
    /// uniquely. setEdgeDownByReportedFailure and setEdgeDownByInjection write their note and
    /// the declaration under ONE lock through this, so no other writer (an
    /// /ndt/inject_link_recovery in particular) can run between the two and leave a declaration
    /// without its note. [Co-developed with claude code -- Adam]
    void declareEdgeDownNoLock(Graph::edge_descriptor e);

    /// The bodies of setEdgeDownByReportedFailure, setEdgeDownByInjection,
    /// applyReportedLinkRecovery and clearEdgeDeclaredDown, for a caller that already holds
    /// *m_graphMutex uniquely: the link writers apply them to both directions under one lock.
    /// [Co-developed with claude code -- Adam]
    void reportEdgeDownNoLock(Graph::edge_descriptor e);
    void injectEdgeDownNoLock(Graph::edge_descriptor e);
    LinkRecoveryOutcome applyReportedLinkRecoveryNoLock(Graph::edge_descriptor e);
    void clearEdgeDeclaredDownNoLock(Graph::edge_descriptor e);

    /// Set by the first loadStaticTopology() call, so run() does not repeat main's work.
    std::atomic<bool> m_staticTopologyLoadAttempted{false};
    /// The verdict of that one attempt, for any later caller.
    std::atomic<bool> m_staticTopologyLoadOk{false};

    /// What loadedTopologyJson() serves. See that declaration for why each field is here.
    /// [Co-developed with claude code -- Adam]
    struct LoadedTopologyRecord
    {
        std::string path;          ///< absolute, resolved once at load time
        std::string sha256;        ///< of the file's bytes as read, lowercase hex
        std::int64_t loadedAt{0};  ///< epoch seconds
        bool recorded{false};      ///< false means nothing has been read -- not "empty file"
    };
    LoadedTopologyRecord m_loadedTopology;
    /// Written by whichever thread runs the load, read by loadedTopologyJson() on an HTTP
    /// thread. Same reason m_pollRoundMutex exists, and a separate mutex for the same reason:
    /// this record has nothing to do with a poll round and must not wait on one.
    mutable std::mutex m_loadedTopologyMutex;

    /// Records the file just read, for loadedTopologyJson(). Takes the BYTES rather than the
    /// path so the hash cannot drift from what was parsed. [Co-developed with claude code -- Adam]
    void noteLoadedTopology(const std::string& path, const std::string& bytes);

    /// sha256 of a byte string, lowercase hex -- the same digest `sha256sum` prints, so a shell
    /// caller can compare the two directly. [Co-developed with claude code -- Adam]
    static std::string sha256Hex(const std::string& bytes);

    uint64_t hashDstIp(const std::string& str);

    std::array<std::string, 3> m_ryuUrl;

    /// (switches up, hosts up, edges up). Change signal for the polling loop in run().
    /// [Co-developed with claude code -- Adam]
    std::tuple<std::size_t, std::size_t, std::size_t> graphLivenessSummary() const;

    /// The REST poll alone, without re-reading the static topology file. See the implementation for
    /// why the two must not be repeated together. [Co-developed with claude code -- Adam]
    void pollControlPlaneTopology();

    /// Fetches one topology endpoint, bounded, and reads the status line as well as the body.
    /// [Co-developed with claude code -- Adam]
    EndpointReply fetchTopologyEndpoint(const std::string& url);

    /// The three roles, in the order m_ryuUrl holds them. Named rather than counted for the same
    /// reason the silent-endpoint list is: "hosts is unreadable" and "one of three is unreadable"
    /// are different messages. [Co-developed with claude code -- Adam]
    static constexpr std::array<const char*, 3> kEndpointRoles = {"switches", "hosts", "links"};

    /// How many consecutive polling passes left at least one endpoint silent.
    ///
    /// [Co-developed with claude code -- Adam]
    /// Edge-triggered on purpose, the same shape as FailureRun in
    /// DeviceConfigurationAndPowerManager.hpp -- a persistent wedge is one warning, not one every
    /// poll. Not that class itself only because reusing it would pull that whole header into this
    /// one; the duplication is two lines and is noted here so it can be hoisted into utils/ later.
    /// Touched only by the polling thread.
    unsigned m_topologyFetchFailures = 0;

    /// dpid -> consecutive topology polls this switch has been unusable. Cleared the moment it is
    /// usable again. Touched only by reconcileDerivedLiveness, i.e. only by the polling thread --
    /// same ownership as m_topologyFetchFailures above, and for the same reason it needs no mutex.
    /// [Co-developed with claude code -- Adam]
    std::map<uint64_t, unsigned> m_switchUnusablePolls;

    /// dpids for which discovery has already declined to lift `isUp` over a standing commanded
    /// power-off, so the WARN is written once per episode rather than once per poll.
    ///
    /// [Co-developed with claude code -- Adam]
    /// Edge-triggered for the same reason as m_topologyFetchFailures above: the
    /// control plane keeps listing a commanded-off switch for as long as it is configured to know
    /// about it -- which is for ever, in a Mininet fabric -- so a line per decline would be one
    /// line per switch every 30 s until someone powers it back on. Written under *m_graphMutex
    /// (updateSwitches already holds it, and clearVertexAdminPowerOff takes it), which is what
    /// lets the poll thread and an HTTP power thread both touch it.
    std::set<uint64_t> m_resurrectionDeclined;

    /// (dpid, port) pairs for which updateLinks has already declined to lift `isUp` over a standing
    /// link-failure declaration, so the WARN is written once per episode rather than once per poll.
    ///
    /// [Co-developed with claude code -- Adam]
    /// doc/FIXED-ISSUES.md B-6, and the same edge-triggering as m_resurrectionDeclined above --
    /// with a sharper reason for it here. Ryu goes on listing a link that was declared failed for
    /// ever, because a declaration has no LLDP consequence: nothing about the fabric changed, only
    /// what the twin was told. So a line per decline is a line per declared edge every 30 s, with
    /// no end. Cleared by clearEdgeDeclaredDown and withdrawLinkDeclarationAndRaise, and by
    /// applyReportedLinkRecovery when it applies a report: the episode ending. Also by
    /// setEdgeDownByInjection and setLinkDownByInjection when an edge newly becomes injected.
    /// [Co-developed with claude code -- Adam]
    /// Written under *m_graphMutex (updateLinks already holds it; the other writers take it).
    std::set<std::pair<uint64_t, uint32_t>> m_linkResurrectionDeclined;

    /// Switch management addresses this run has already seen offered as hosts, so the warning is
    /// written once and not once every 5 to 30 seconds forever.
    ///
    /// [Co-developed with claude code -- Adam]
    /// Edge-triggered for the reason KeyedFailureLog exists in this repo at all: the condition is
    /// structural, not transient -- neither control plane's host table forgets anything -- so it
    /// holds for the life of the process, and a line that repeats for the life of the process is
    /// how a warning naming the exact misconfigured port ended up buried in 41 MB and unread.
    /// Never cleared, because there is no recovery anyone needs a second line about.
    /// Touched only by the polling thread.
    std::set<uint32_t> m_switchIpsOfferedAsHosts;

    /// Per-endpoint outcome of the last finished round, in kEndpointRoles order. Written by the
    /// polling thread, read by pollRoundJson() on an HTTP thread -- hence the mutex, which
    /// m_lastPollRoundKind does without only because a PollRoundKind is a word.
    /// [Co-developed with claude code -- Adam]
    struct EndpointRoundRecord
    {
        long httpStatus{0};
        EndpointOutcome outcome{EndpointOutcome::NoResponse};
    };
    std::array<EndpointRoundRecord, 3> m_lastRoundEndpoints{};
    mutable std::mutex m_pollRoundMutex;

    /// What the last finished poll round was. Read by lastPollRoundKind(), written by
    /// noteAndAnnouncePollRound(), and -- like m_topologyFetchFailures above -- touched only by
    /// the polling thread. [Co-developed with claude code -- Adam]
    PollRoundKind m_lastPollRoundKind = PollRoundKind::NotYetPolled;

    std::atomic<bool> m_running{false};

    std::thread m_thread;
    std::thread m_flushEdgeFlowLoop;

    // [Co-developed with claude code -- Adam]
    // m_running is read between rounds; this is read inside one, and it is what kills
    // the `curl --max-time 5` the poll is blocked in when main.cpp prints `Exiting` and calls
    // stop(). See utils/StopSignal.hpp.
    utils::StopSignal m_stopSignal;
    std::chrono::milliseconds m_stopReportBound{2000};

    std::shared_ptr<Graph> m_graph;
    std::shared_ptr<std::shared_mutex> m_graphMutex;
    std::shared_ptr<EventBus> m_eventBus;

    // [Co-developed with claude code -- Adam]
    // Written by updateLinkInfoLeftLinkBandwidth, read by the acceptance gate. Starts at
    // a negative sentinel rather than 0: zero is a legal-looking divisor and would let "nobody
    // has published a rate yet" pass a gate that is checking the divisor was correct.
    std::atomic<double> m_lastRateDivisorSeconds{-1.0};

    utils::DeploymentMode m_mode;

    /// @see setAllowMixedDataPlane. Initialised from AppConfig::ALLOW_MIXED_DATAPLANE.
    /// [Co-developed with claude code -- Adam]
    bool m_allowMixedDataPlane;

    // [Co-developed with claude code -- Adam]
    // dpid -> data plane, built once in loadStaticTopologyFromFile. Has its own mutex so
    // the flow-install hot path never contends with graph readers or writers.
    std::unordered_map<uint64_t, SwitchKind> m_dpidToSwitchKind;
    mutable std::shared_mutex m_switchKindMutex;

    // [Co-developed with claude code -- Adam]
    // Read by isStaticTopologyLoaded(); written once, at the end of start()'s synchronous
    // load pass. Release/acquire rather than relaxed: a reader that sees this true must also see
    // every m_dpidToSwitchKind write that preceded it, on whatever thread it is reading from.
    std::atomic<bool> m_staticTopologyLoaded{false};
    std::atomic<std::thread::id> m_staticTopologyLoadThread{};
};
