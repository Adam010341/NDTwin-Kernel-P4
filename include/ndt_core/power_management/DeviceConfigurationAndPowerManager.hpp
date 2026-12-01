#pragma once

#include "utils/StopSignal.hpp" // for StopSignal (a bounded stop)
#include "utils/Utils.hpp"   // for DeploymentMode
#include <chrono>            // for milliseconds
#include <atomic>            // for atomic
#include <functional>        // for function (the T-11 programmed-entry predicate)
#include <memory>            // for shared_ptr
#include <nlohmann/json.hpp> // for json
#include <set>              // for set (pingWorker's edge-trigger memory)
#include <shared_mutex>
#include <stdint.h>           // for uint32_t, uint64_t
#include <optional>           // for optional
#include <set>                // for set (the missing-address WARN's edge trigger)
#include <string>             // for string, basic_string
#include <thread>             // for thread
#include <tuple>              // for tuple
#include <unordered_map>      // for unordered_map
#include <vector>             // for vector
class TopologyAndFlowMonitor; // lines 34-34
// [Co-developed with claude code -- Adam] FIXED-ISSUES F-6: isPollableForFlowTable takes this by
// const reference, which needs only the declaration. Forward-declared rather than including
// GraphTypes.hpp, matching how this header already treats TopologyAndFlowMonitor.
struct VertexProperties;

// [P4 Proxy Integration] Developed in collaboration with Gemini 3.1 Pro.
#include "ndt_core/power_management/IPowerStrategy.hpp"
// [Co-developed with claude code -- Adam]
// The concrete type, not just the interface: the 1 Hz worker feeds probe timestamps to the P4
// strategy's distrust bookkeeping (acceptLivenessUp), which is a bmv2 concern and has no meaning
// for OVS. Putting it on IPowerStrategy would give OVSPowerStrategy a method that can only
// return "yes, accept" -- an interface member no implementation shares is not an interface.
#include "ndt_core/power_management/P4PowerStrategy.hpp"
// [Co-developed with claude code -- Adam] FIXED-ISSUES F-6: UnreadSwitch and the carry-forward rule.
#include "ndt_core/power_management/StaleTableCarryForward.hpp"
// [Co-developed with claude code -- Adam] Per-switch `capabilities`, read from the same
// GET /p4/switch_state the bmv2 liveness verdict is read from.
#include "ndt_core/power_management/P4Capabilities.hpp"
// [Co-developed with claude code -- Adam] Per-switch `ryu_rules_lost`, from the same read.
#include "ndt_core/power_management/P4RulesLost.hpp"
// [Co-developed with claude code -- Adam] Per-switch `flow_stats`, from the same read.
#include "ndt_core/power_management/P4PathVisibility.hpp"
#include <mutex> // for mutex (m_p4CapabilitiesMutex)

using json = nlohmann::json;

namespace ndtClassifier
{
class Classifier;
}

/**
 * @brief Mapping between a switch management IP and its smart plug control endpoint.
 *
 * Used in TESTBED mode to power on/off a physical switch through a smart plug relay.
 */
struct SwitchInfo
{
    std::string switchIp;
    std::string plugIp;
    int plugIdx;
};

// This should align with real-world smart plug configuration

/**
 * @brief Tracks a run of consecutive failures so only its edges get logged.
 *
 * @details
 * The bridge query runs at 1 Hz, so logging every failure means one line per second for as long
 * as the fault lasts. That is how the liveness bug announced itself the first time: 3596 lines of
 * sudo errors in a single run, which buried everything else in the log. Reporting only the edges
 * keeps the fault visible without the flood.
 *
 * Its own type rather than a bare counter in the manager because the manager cannot be
 * constructed in a test without a topology monitor, a classifier and three background threads,
 * and "is it quiet after the first failure?" is exactly the property worth pinning.
 *
 * Not thread-safe: only pingWorker's thread touches it.
 *
 * [Co-developed with claude code -- Adam]
 */
class FailureRun
{
  public:
    /// @return true only for the first failure of a run, i.e. when the caller should log.
    bool recordFailure()
    {
        return m_consecutive++ == 0;
    }

    /// @return how many failures the run that just ended contained, or nullopt if none was open.
    std::optional<unsigned> recordSuccess()
    {
        if (m_consecutive == 0)
        {
            return std::nullopt;
        }
        return std::exchange(m_consecutive, 0u);
    }

  private:
    unsigned m_consecutive = 0;
};

/**
 * @brief Central manager for switch power control and device status telemetry.
 *
 * DeviceConfigurationAndPowerManager provides a unified interface to:
 *  - query and toggle switch power state (TESTBED: via smart plug / gateway; MININET: via
 * simulator),
 *  - periodically collect and cache device health metrics (power, CPU, memory, temperature),
 *  - fetch and cache OpenFlow table snapshots for switches, and
 *  - expose results in JSON form for REST/API handlers.
 *
 * The class runs background worker threads when start() is called:
 *  - a ping worker to track reachability (optional/implementation-defined),
 *  - a status update worker that refreshes cached telemetry,
 *  - an OpenFlow table update worker that refreshes cached flow tables.
 *
 * Concurrency:
 *  - Cached status JSON is protected by m_statusMutex (shared_mutex).
 *  - Cached OpenFlow tables are protected by m_openflowTablesMutex.
 *  - Public getters return snapshots from the cache, except getPowerReport() under MININET,
 *    which builds the report at the call.
 *
 * Deployment:
 *  - TESTBED mode controls real hardware using the smart plug table and GW_IP gateway URL.
 *  - MININET mode derives state from the simulator (e.g., OVS/Mininet topology).
 */
class DeviceConfigurationAndPowerManager
{
  public:
    /**
     * @brief Construct the device manager.
     *
     * @param topoMonitor Topology monitor used for mapping/lookup (e.g., IP<->switch).
     * @param mode        Deployment mode (TESTBED / MININET).
     * @param gwUrl       Gateway URL/IP used to reach the testbed control service (TESTBED).
     */
    DeviceConfigurationAndPowerManager(std::shared_ptr<TopologyAndFlowMonitor> topoMonitor,
                                       int mode,
                                       std::string gwUrl,
                                       std::shared_ptr<ndtClassifier::Classifier> classifier);

    /**
     * @brief Stops the background workers, so that none of them outlives this object.
     *
     * [Co-developed with claude code -- Adam]
     * FIXED-ISSUES B-5. This class was the only long-running component here with no destructor
     * at all, while start() leaves three std::thread members behind. Destroying a joinable
     * std::thread is std::terminate -- "terminate called without an active exception", SIGABRT,
     * exit status 134 -- and that is what the kernel did on every clean shutdown: reproduced
     * 7 times out of 7 on SIGINT, with the abort raised from ~DeviceConfigurationAndPowerManager
     * in the backtrace.
     *
     * Declared (rather than left implicit) so the join cannot be skipped by a caller that never
     * reaches stop(); TopologyAndFlowMonitor, FlowLinkUsageCollector, HistoricalDataManager and
     * ControllerAndOtherEventHandler all already own their threads this way, and this class was
     * the exception.
     *
     * [Co-developed with claude code -- Adam]
     * Virtual because the class is a base: its seams (p4Strategy, readFromDevice*,
     * readPowerOverSsh) exist so tests can derive from it, and it is created and destroyed as
     * itself too (main.cpp's make_shared), so a protected non-virtual destructor or `final` would
     * not fit. clang's -Wdelete-non-abstract-non-virtual-dtor (an error under -Werror) rejected
     * both main.cpp's make_shared and a test's unique_ptr to a derived probe (both destroy through
     * libstdc++'s headers, and the GCC build never reported either).
     */
    virtual ~DeviceConfigurationAndPowerManager();

    /**
     * @brief Query power state for one or more switches.
     *
     * Parses the "ip" query parameter from @p target. If ip is omitted or indicates
     * "all" (implementation-defined), it returns states for all known switches.
     *
     * @param target Full request target, e.g. "/ndt/get_switches_power_state?ip=10.10.10.12".
     * @return JSON mapping switch IP -> state string (e.g., "ON", "OFF", "error").
     * @throws std::runtime_error if the requested IP is unknown or not resolvable.
     */
    json getSwitchesPowerState(const std::string& target);

    /**
     * @brief Toggle power for a specific switch using a provided SwitchInfo record.
     *
     * Primarily intended for TESTBED mode where the plug endpoint is already known.
     *
     * [Co-developed with claude code -- Adam]
     * The three-argument overload that used to live here is gone. It was the honest
     * implementation -- bounded curl, HTTP status read, graph untouched on failure -- and it had
     * zero call sites on the day it was written and zero the day it was removed, while the
     * reachable path next to it kept answering `rc == 0`. Two implementations of one operation,
     * with the tested one unreachable, is worse than either alone: its URL had also drifted
     * (no `resource=outlet`), so "just wire it up" would have changed the request on real
     * hardware. Its logic now lives in setPowerStateTestbed, which is the path that runs.
     */

    /**
     * @brief Is @p ip an address this deployment recognises as one of its switches?
     *
     * [Co-developed with claude code -- Adam]
     * OV-3/OV-2, 2026-09-04. This exists so that the GET and the POST power endpoints answer the
     * SAME question the same way. `getSwitchesPowerState` already refused an unknown address --
     * it throws "Unknown switch IP", and HttpSession turns that into 404 -- while
     * `setSwitchPowerState` folded the same condition into a `false` alongside four genuine
     * server-side failures, and the POST answered 500. Two handlers each writing their own
     * version of one lookup is exactly why the two answers drifted apart.
     *
     * It asks whichever question the mode makes it: the smart-plug table in TESTBED (the same
     * `find_if` queryTestbed uses), the graph in every other mode (the same `findSwitchByIp`
     * queryMininet uses). @return false for an empty address, which is a malformed request
     * rather than an unknown switch and is refused earlier with 400.
     *
     * 🔴 This answers "do I know this address", NOT "can I power it". Those are different
     * questions with different status codes: a dpid with no power strategy is a known switch
     * whose power operation fails, and must stay a 500.
     */
    bool knowsSwitchIp(const std::string& ip) const;

    /**
     * @brief Toggle power for a switch using the appropriate backend.
     *
     * @param ip     Switch IP address.
     * @param action "on" or "off" (case handling is implementation-defined).
     * @return true on success; false if the IP is unknown or the operation fails.
     */
    bool setSwitchPowerState(const std::string& ip, const std::string& action);

    /**
     * @brief The power report: one entry per switch, `dpid`, `power_consumed` in mW, `power_path`.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * MININET mode: built at the call, by fetchPowerReportInternal(), so each entry follows the
     * switch's state at that moment (0 when it is not up, its synthetic figure when it is).
     * Every other mode: the status worker's last stored round, as it was stored (TESTBED reads
     * each figure from the device; a round starts about 10 s after the previous one ends).
     */
    json getPowerReport();
    /**
     * @brief Get the latest cached memory utilization report.
     */
    json getMemoryUtilization();
    /**
     * @brief Get the latest cached OpenFlow table snapshot as JSON.
     *
     * @return JSON describing OpenFlow tables for switches (schema implementation-defined).
     */
    json getOpenFlowTables();

    /**
     * @brief Teach the table view which optimistically-cached entries have actually been
     *        programmed, so it can stop serving the ones that have not.
     *
     * [Co-developed with claude code -- Adam]
     *
     * FIXED-ISSUES T-11, option A ("the listing reports only programmed entries").
     * `updateOpenFlowTables` writes the requested rule into the cache on the HTTP thread, before
     * the dispatcher has sent anything, and those rows are the phantom. Each carries a token
     * (see FlowJob::token); this predicate answers whether the southbound confirmed that token.
     *
     * Injected rather than depended on directly: the answer lives in Controller's
     * DispatchOutcomeLog, and this class has no business knowing about the dispatcher. It also
     * makes the filter testable without a Controller at all.
     *
     * **If never set, every tokened entry is treated as unconfirmed and therefore hidden.** That
     * is the conservative default and the deliberate one -- an unwired filter under-reports for
     * up to one poll interval, where the alternative silently restores the phantom this exists to
     * remove. Untokened entries (token 0, i.e. everything polled from a switch) are never hidden
     * either way.
     */
    void setProgrammedPredicate(std::function<bool(uint64_t)> isProgrammed);

    /**
     * @brief Get the latest cached CPU utilization report.
     */
    json getCpuUtilization();
    /**
     * @brief Get the latest cached temperature report.
     */
    json getTemperature();

    /**
     * @brief Get the cached power report for one device/switch.
     *
     * @param deviceIdentifier Switch identifier (IP, name, or DPID depending on implementation).
     * @return JSON report for the specified device, or an error JSON if unknown.
     */
    json getSingleSwitchPowerReport(const std::string& deviceIdentifier);
    /**
     * @brief Get the cached CPU report for one device/switch.
     *
     * @param deviceIdentifier Switch identifier (IP, name, or DPID depending on implementation).
     * @return JSON report for the specified device, or an error JSON if unknown.
     */
    json getSingleSwitchCpuReport(const std::string& deviceIdentifier);

    /**
     * @brief Update cached OpenFlow tables with externally provided JSON.
     *
     * Useful when another subsystem fetches OpenFlow state and pushes it into this manager.
     *
     * @param j OpenFlow table JSON snapshot.
     */
    void updateOpenFlowTables(const json& j);

    /**
     * @brief Start background workers that refresh cached status and OpenFlow tables.
     *
     * Launches m_pingThread, m_statusUpdateThread and m_openflowTablesUpdateThread.
     */
    void start();
    /**
     * @brief Stop all background workers and release resources.
     *
     * Signals shutdown, joins threads, and leaves cached values intact.
     */
    void stop();

    /** @brief How long stop() waits before saying what it is still waiting on. Default 2 s.
     *
     * [Co-developed with claude code -- Adam]
     * A seam, not a knob: the report is the last line of defence for a stop that is
     * somehow still not bounded, and a test cannot assert it fires without being able to make it
     * fire. Setting it to 0 makes the report unconditional, which is what
     * tests/test_KernelStopIsBounded.cpp does. Nothing in the kernel calls this.
     */
    void setStopReportBound(std::chrono::milliseconds bound);

    /**
     * @brief Is this an all-bmv2 fabric? -- the gate on the bmv2 liveness poll.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Not a const getter over a value fixed at start(): it derives the answer on first use
     * if start() could not, which is the half of the fix that survives someone reintroducing the
     * startup race. Public because it is also the only seam through which a test can see which
     * verdict the liveness worker will act on, without standing up a fabric.
     */
    bool dataPlaneIsBmv2();

    /**
     * @brief Whether the data-plane verdict rests on a topology that had been loaded.
     *
     * False means "not yet known", never "not bmv2". [Co-developed with claude code -- Adam]
     */
    bool dataPlaneKindDetermined() const noexcept { return m_dataPlaneKindDetermined.load(); }

    /**
     * @brief What the proxy last said each bmv2 switch may be asked to do, keyed by dpid.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The `capabilities` object of every switch in the most recent GET /p4/switch_state answer,
     * verbatim (see P4Capabilities.hpp). /ndt/get_graph_data puts each one on its switch's node.
     *
     * Empty -- so no node carries the key -- on an OVS fabric (the proxy is never asked), before
     * the first answer, and whenever the most recent attempt could not be read. The last one is
     * deliberate: "the kernel cannot read it, so the field is absent" is the rule the GUI's
     * reading is built on, and an answer kept from an earlier read would describe a proxy the
     * kernel can no longer see. It is replaced whole on every 1 Hz tick.
     *
     * ⚠️ "Every tick" is only as good as the tick. The record carries no timestamp: if pingWorker
     * stalls -- the `sudo ovs-vsctl list-br` it runs first on every MININET tick, bmv2 fabrics
     * included, has no deadline -- the last answer is served unchanged until the loop moves again.
     * bmv2 liveness has the same exposure, since it reads the same payload on the same tick.
     */
    p4caps::CapabilitiesByDpid p4CapabilitiesSnapshot() const;

    /**
     * @brief What the proxy last said each bmv2 switch's latest pipeline push wiped of the rules
     *        installed through the Ryu-compatible API, keyed by dpid (P4RulesLost.hpp).
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * KNOWN-ISSUES A-4c. Read, replaced and withdrawn exactly as p4CapabilitiesSnapshot's record
     * is, on the same tick; /ndt/get_graph_data puts each one on its switch's node. The ERROR line
     * for a record is logged once per record id, by pollP4SwitchState.
     */
    p4loss::RecordsByDpid p4RulesLostSnapshot() const;

    /**
     * @brief What the proxy last said each bmv2 switch's latest flow render left out, keyed by
     *        dpid (P4PathVisibility.hpp).
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The `flow_stats` object of every switch, read, replaced and withdrawn exactly as
     * p4CapabilitiesSnapshot's record is, on the same tick. /ndt/get_graph_data puts each one on
     * its switch's node, and the two flow-data endpoints mark the paths that cross a switch whose
     * `unrendered_entries` is not 0.
     */
    p4paths::FlowStatsByDpid p4FlowStatsSnapshot() const;

  protected:
    /**
     * @brief One tick of bmv2 evidence: ask the proxy, record each switch's capabilities from the
     *        answer, and hand the answer back for the liveness verdicts.
     *
     * @return The parsed GET /p4/switch_state body, or nullopt when the proxy was not asked (not
     *         an all-bmv2 MININET fabric) or could not be read.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Out of pingWorker for the reason p4VerdictFor is: a line inside the 1 Hz loop cannot be
     * reached by any test, so a mutation deleting it would survive. What is left inline is the one
     * call that also feeds every liveness verdict. The proxy is asked through fetchP4SwitchState,
     * which a test replaces.
     */
    std::optional<json> pollP4SwitchState();

    /**
     * @brief What the bridge list implies about one OVS switch.
     *
     * [Co-developed with claude code -- Adam]
     */
    enum class OvsLiveness
    {
        Up,      ///< The bridge is present.
        Down,    ///< The bridge list was read successfully and this bridge is absent.
        Unknown, ///< The bridge list could not be read; nothing can be concluded.
    };

    /**
     * @brief Decides an OVS switch's liveness from the bridges `ovs-vsctl list-br` reported.
     *
     * @param bridgeName The switch's Mininet bridge name, e.g. "s1".
     * @param bridges    The reported bridges, or nullopt when the query failed.
     *
     * @details
     * Separated out because the policy is what went wrong, twice over, and a policy in the
     * middle of a 100-line loop over a BGL graph cannot be tested:
     *
     *  - A failed query used to be indistinguishable from "no bridges exist", so one dropped
     *    `ovs-vsctl` call marked every switch down. Now that is Unknown, and the caller leaves
     *    the graph alone -- "cannot tell" must not be reported as "dead".
     *  - The old code never set a switch back *up* on success, only down on failure, so a
     *    single transient blip was permanent until Ryu happened to re-announce the switch.
     *
     * [Co-developed with claude code -- Adam]
     */
    static OvsLiveness ovsLivenessFor(const std::string& bridgeName,
                                      const std::optional<std::vector<std::string>>& bridges);

    /**
     * @brief How long a switch's last LLDP beacon may be before it stops counting as evidence.
     *
     * @details The proxy broadcasts beacons every 5 seconds, so anything under two intervals is
     * healthy and this leaves room for one missed round. [Co-developed with claude code -- Adam]
     */
    static constexpr double kLldpFreshSeconds = 12.0;

    /**
     * @brief How stale the proxy's own probe result may be before it is no longer trusted.
     *
     * @details The proxy probes every 2 seconds. A result older than this means its poller has
     * stalled, which is a fact about the proxy, not about the switch -- so it yields Unknown rather
     * than Down. [Co-developed with claude code -- Adam]
     */
    static constexpr double kProbeStaleSeconds = 15.0;

    /**
     * @brief Above this round-trip, an *empty* flow table is treated as a timeout, not as a fact.
     *
     * @details Ryu's `ofctl_rest` waits `DEFAULT_TIMEOUT = 1.0` seconds
     * (`ryu/lib/ofctl_utils.py:28`, awaited by `send_stats_request` at `:253`) for the switch's stats
     * reply and then answers with whatever it has -- which, when the reply never came, is an empty
     * table. On the wire that is byte-identical to "this switch genuinely has no rules": both are
     * `{"1": []}`. The round trip is the only thing that differs, and it differs widely.
     *
     * Measured on the OVS testbed, 2026-08-07, 151 samples:
     *
     * | state   | round trip      | body    |
     * |---------|-----------------|---------|
     * | healthy | 0.027 - 0.083 s | ~35 KB  |
     * | wedged  | 1.009 - 1.013 s | 9 bytes |
     *
     * 0.5 s sits six times above the worst healthy sample and half of Ryu's own timeout. The
     * asymmetry is deliberate: a false positive keeps the previous table and logs a warning, while a
     * false negative tells the twin a working fabric has no rules at all. Erring toward suspicion
     * costs a log line; erring the other way is what made the twin confidently wrong.
     *
     * [Co-developed with claude code -- Adam]
     */
    static constexpr double kFlowStatsSuspectSeconds = 0.5;

    /**
     * @brief Whether one `/stats/flow` reply may be believed.
     */
    enum class FlowStatsVerdict
    {
        Usable,          ///< Apply it: it has entries, or it was too fast to be a timeout.
        SuspectTimedOut, ///< Empty *and* slow. Keep the previous table; do not apply this one.
        ReportedFailure, ///< The body says "error": the control plane could not read the switch.
        /// The body parses and the switch's value is not a list of rules. Of the three
        /// ways to fail to read a switch, this was the one that produced no marker -- the junk was
        /// republished verbatim under the switch's own dpid, so a consumer doing `flows["3"]` as a
        /// list gets a type error, or, being lenient, "zero rules", with nothing saying why.
        /// [Co-developed with claude code -- Adam]
        NotUnderstood,
    };

    // [Co-developed with claude code -- Adam]
    // FIXED-ISSUES F-6, and worth a pointer because the two halves are not next to each other:
    // "keep the previous table" is NOT what the `continue` in fetchOpenFlowTablesInternal does.
    // That loop builds a fresh array and only records the dpid in FlowTableFetch::unread; the
    // keeping happens afterwards in openflowTablesUpdateWorker, via carryForwardUnreadTables.
    // Between 2026-08-07 and 2026-09-02 the second half was missing, and the sentences above --
    // in four skip paths, this enum, buildFlowStatsCommand's note and two test files -- described
    // a merge no code performed: the switch was deleted from the listing instead.

    /**
     * @brief One poll's worth of flow tables: what was read, and what could not be.
     *
     * [Co-developed with claude code -- Adam]
     *
     * FIXED-ISSUES F-6. `tables` used to be fetchOpenFlowTablesInternal's whole return value, and
     * openflowTablesUpdateWorker assigned it straight over the cache -- so a switch that failed to
     * read was not "kept", it was deleted, in contradiction of every comment on the four skip
     * paths. Reporting the failures alongside the data, instead of only to the log, is what lets
     * the worker carry the previous copy forward and mark it.
     *
     * `unread` holds only switches whose read was **attempted and failed**. A switch skipped for
     * being down never enters it: see the note at the top of the loop for why that distinction is
     * the whole safety of this fix.
     *
     * Protected rather than private so a test can reach it by subclassing, the way
     * test_FlowStatsTimeout.cpp's FlowStatsReader reaches FlowStatsVerdict.
     */
    struct FlowTableFetch
    {
        json tables = json::array();
        std::vector<UnreadSwitch> unread;

        /** @brief The walk stopped early because a stop was requested. **Do not apply this.**
         *
         * [Co-developed with claude code -- Adam]
         * `tables` then holds only the switches polled before the stop, and
         * applyFetchedTables assigns it over the whole cache -- so applying an abandoned round
         * deletes every switch the walk had not reached yet. carryForwardUnreadTables cannot save
         * them either: they are not in `unread`, because they were never asked.
         *
         * A field rather than an exception because this is not an error. The round did not fail;
         * it was cancelled, and the caller's correct response is to do nothing at all.
         */
        bool abandoned = false;
    };

    /**
     * @brief Whether this poll will ask the control plane about this vertex at all.
     *
     * [Co-developed with claude code -- Adam]
     *
     * @details FIXED-ISSUES F-6. A named predicate rather than the inline
     * `vertexType != SWITCH || isUp == false` it replaced, because it is the **only** gate in
     * front of `FlowTableFetch::unread` and therefore the entire boundary between the two facts
     * this fix must not confuse:
     *
     *   - **not asked** -- a host, or a switch that is down. There is no failed read here, so
     *     there is nothing to carry forward. Carrying one anyway would keep a dead switch's flow
     *     table alive for as long as it stays dead: F-4/F-16's optimistic direction, and a worse
     *     failure than the silent deletion F-6 is about.
     *   - **asked and unanswered** -- everything past this predicate. Those may be carried
     *     forward, marked stale.
     *
     * Inline, that distinction was a comment and nothing could test it: no unit test can drive
     * fetchOpenFlowTablesInternal, which spawns a curl per switch. As a static predicate over
     * plain VertexProperties it is testable with no graph, no network and no manager -- see
     * test_StaleTableCarryForward.cpp's PollPolicy tests, which are what makes a mutation of this
     * rule go red instead of silently through.
     *
     * @param props The vertex's properties as held in the topology graph.
     * @return true if the flow-table read should be attempted for this vertex.
     */
    static bool isPollableForFlowTable(const VertexProperties& props);

    /**
     * @brief Merge one poll's result into the served cache, under the write lock.
     *
     * [Co-developed with claude code -- Adam]
     *
     * @details FIXED-ISSUES F-6. Carries the previous table of every switch in
     * `fetched.unread` into `fetched.tables`, marked stale, and only then replaces the cache.
     *
     * Split out of openflowTablesUpdateWorker so it can be tested. The worker is a ten-second
     * sleep loop wrapped around a curl per switch, so nothing can drive it; while this logic
     * lived inline, the tests could show that carryForwardUnreadTables computed the right array
     * but never that `get_switch_openflow_table_entries` actually served it. A fix whose wiring
     * is untested is the same shape as the defect it fixes.
     *
     * `nowEpochSeconds` is a parameter rather than read here so a test can assert what
     * `stale_since` means.
     *
     * @param fetched         One poll: the switches read, and the ones that could not be.
     * @param nowEpochSeconds Wall-clock seconds to stamp newly-stale switches with.
     */
    void applyFetchedTables(FlowTableFetch fetched, std::int64_t nowEpochSeconds);

    /**
     * @brief Decide whether a `/stats/flow` reply is evidence or an artefact of Ryu's timeout.
     *
     * @param flows          The parsed `flows` value: table-id -> array of entries, or a bare array.
     * @param elapsedSeconds Round trip actually measured for this request.
     *
     * @details A reply carrying any entry at all is always usable -- slowness alone is not a fault
     * and a large table legitimately takes longer. Only the *combination* of "no entries anywhere"
     * and "slow" is suspect, because a genuinely empty table is the fastest possible answer: Ryu
     * already holds it and returns at once, whereas a lost reply costs the full timeout.
     *
     * An object carrying an "error" (or FastAPI's "detail") key is the P4 proxy saying the read
     * itself failed, and is ReportedFailure regardless of latency. This closed a real hole: the
     * fetch goes through `curl -s`, which never surfaces the HTTP status, so the body shape is the
     * only channel the failure can travel on -- and before this verdict existed, a proxy-side read
     * failure came back fast, sailed under kFlowStatsSuspectSeconds as an "empty table", and was
     * applied as an authoritative snapshot that blanked every flow's path for that switch. The
     * latency guard cannot catch it precisely because failing is faster than timing out. Zero
     * false-positive risk: a genuine table's keys are numeric table-id strings, never "error".
     *
     * Stateless and total, so it is testable without a control plane.
     * See tests/test_FlowStatsTimeout.cpp. [Co-developed with claude code -- Adam]
     */
    static FlowStatsVerdict classifyFlowStatsReply(const nlohmann::json& flows,
                                                   double elapsedSeconds);

    /**
     * @brief Decides one bmv2 switch's liveness from the evidence `GET /p4/switch_state` reported.
     *
     * @param dpid    The switch's datapath id.
     * @param payload The parsed proxy response, or nullopt when the proxy could not be reached or
     *                its answer did not parse.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     *
     * Replaces a stub that called `setVertexUp` for every bmv2 switch once a second with no
     * evidence at all, so a switch that had been killed reported healthy again within one second and
     * the twin could never show a fault. `is_up` also gates the power, CPU and temperature reports
     * and `getAvgLinkUsage`, so that one fabricated field made several others meaningless.
     *
     * Same three-state shape as ovsLivenessFor, and for the same reason: **Unknown must not be
     * reported as Down.** On the OVS side, conflating "the query failed" with "the bridge is absent"
     * marked an entire fabric dead from one dropped `ovs-vsctl` call. Here the equivalent mistake
     * would be worse, because a single unreachable proxy would take all ten switches down at once.
     *
     * The policy, in order:
     *
     *  - No payload (proxy unreachable, or unparseable) -> **Unknown**. This is the case that must
     *    never be Down.
     *  - No entry for this dpid -> **Unknown**. The proxy does not know about it, which is a
     *    configuration disagreement between the topology file and the proxy's switch table, not a
     *    dead switch.
     *  - `probe_ok` is null (no probe has completed yet) -> **Unknown**. Otherwise every run reports
     *    the whole fabric dead for its first two seconds.
     *  - `probe_ok` true -> **Up**. A P4Runtime RPC was round-tripped, which is the only signal that
     *    actually proves a bmv2 process is alive and serving.
     *  - `probe_age_s` beyond kProbeStaleSeconds -> **Unknown**. The proxy's poller has stalled; its
     *    last verdict says nothing about the switch now.
     *  - `probe_ok` false, but a beacon from this switch arrived within kLldpFreshSeconds ->
     *    **Unknown**. The two signals disagree, and acting on conflicting evidence is what a
     *    three-state policy exists to avoid. bmv2 answers control-plane RPCs whether or not its
     *    pipeline forwards, and conversely a busy switch can miss an RPC deadline while forwarding
     *    perfectly well.
     *  - `probe_ok` false with no fresh beacon -> **Down**. We asked, it did not answer, and nothing
     *    else suggests otherwise.
     */
    static OvsLiveness p4LivenessFor(uint64_t dpid, const std::optional<nlohmann::json>& payload);

    /**
     * @brief The age in seconds of the probe p4LivenessFor's verdict rests on, when the payload
     *        says; nullopt when it does not.
     *
     * [Co-developed with claude code -- Adam]
     * Separate from p4LivenessFor rather than returned beside the verdict, so the verdict policy
     * above keeps exactly the shape it had and this can be read on its own by a test. It reads
     * the same `probe_age_s` p4LivenessFor uses for its staleness branch -- one number, two
     * questions: "has the proxy's poller stalled" (that branch) and "was this probe taken before
     * or after we killed the switch" (this one). Only the second can distinguish a cache from an
     * observation, which is why the first was not enough.
     *
     * Malformed (a string where a number belongs) is nullopt, not zero: the same reading the
     * verdict policy refuses to trust must not become a confident "just now" here.
     */
    static std::optional<double> p4ProbeAgeSeconds(uint64_t dpid,
                                                   const std::optional<nlohmann::json>& payload);

    /**
     * @brief Whether a bmv2 liveness Up may be written to the graph, and closes the distrust
     *        window when it may.
     *
     * [Co-developed with claude code -- Adam]
     * The join between the two halves: it turns the payload's `probe_age_s` into the absolute
     * moment the probe was taken and hands that to P4PowerStrategy::acceptLivenessUp, which owns
     * the record of when this switch was stopped. Not static, and not const: it writes the
     * once-per-episode warning's memory and, through the strategy, closes the window.
     */
    bool acceptP4LivenessUp(const std::string& swName,
                            uint64_t dpid,
                            const std::optional<nlohmann::json>& payload);

    /**
     * @brief The verdict the 1 Hz worker acts on for one bmv2 switch: p4LivenessFor's answer,
     *        with an Up that rests on a pre-kill probe downgraded to Unknown.
     *
     * [Co-developed with claude code -- Adam]
     * Extracted for the same reason ovsLivenessFor and p4LivenessFor were, and the mutation gate
     * is what made the reason concrete: while this lived inline in pingWorker's switch, the line
     * that consults the evidence could not be reached by any test -- the worker needs a running
     * proxy -- so a mutation deleting it survived. Policy that cannot be driven is policy that
     * is not gated.
     *
     * Downgraded to Unknown rather than to Down: a stale reading is an absence of current
     * evidence, not evidence of death, and Unknown is the branch this file already reserves for
     * "cannot tell, so do not touch the graph".
     */
    OvsLiveness p4VerdictFor(const std::string& swName,
                             uint64_t dpid,
                             const std::optional<nlohmann::json>& payload);

    /**
     * @brief The P4 strategy the 1 Hz worker consults about post-kill evidence.
     *
     * [Co-developed with claude code -- Adam]
     * A seam, in the same sense as the power strategies' executeSystemCommand: production has
     * exactly one implementation. It exists because the only way to open a distrust window is to
     * confirm a stop, and confirming a stop means running the real root helper against a real
     * bmv2 -- so a test that wants to ask "is a pre-kill probe declined" has no other way in. A
     * subclass hands back a strategy whose shell calls are recorded instead of run.
     */
    virtual P4PowerStrategy* p4Strategy() { return m_p4PowerStrategy.get(); }

    /// What the smart-plug gateway's reply says about a power request.
    /// [Co-developed with claude code -- Adam]
    struct RelayResult
    {
        bool ok = false;         ///< The gateway accepted the request.
        std::string detail;      ///< For the log: the status text, or why this failed.
    };

    /**
     * @brief Reads the smart-plug gateway's reply to a power request.
     *
     * @param response curl's output with the HTTP status appended on its own last line, i.e. what
     *                 `-w '\n%{http_code}'` produces. Empty when curl could not connect at all.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     *
     * Extracted as a pure function for the same reason ovsLivenessFor and p4LivenessFor were: the
     * decision is what was wrong, and a decision buried in a method that needs a topology monitor, a
     * classifier and a live gateway cannot be tested.
     *
     * What was wrong: the reply was scraped for a status string, that string was **only logged**,
     * and the graph was then updated to whatever state the caller had *asked for* -- so the twin
     * reported the request rather than the outcome. The curl had no `--fail`, no `%{http_code}` and
     * no `--max-time`, so an unreachable gateway produced an empty string and the code carried on to
     * mark the switch powered off. TESTBED-only, but TESTBED is where the switches are real.
     *
     * Keyed on the HTTP status rather than on the HTML text, because the status is a contract and the
     * text is a page that can be redesigned. The text is still reported, since it is what a human
     * needs when the status is 200 and the plug still did not move.
     *
     * A 200 does not prove the plug switched -- it proves the gateway accepted the request. That is
     * the strongest claim available here, and it is enough, because `pingWorker` pings the switch
     * once a second and will correct the graph if the plug did not actually operate. Updating the
     * graph on a *failed* request is what had no recovery path: nothing would contradict it until the
     * next ping, and in the meantime the twin actively lied.
     */
    static RelayResult interpretRelayResponse(const std::string& response);

    /**
     * @brief Builds the gateway request that switches one smart-plug outlet.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Pure, and separate from the method that runs it, for the reason stated above
     * interpretRelayResponse: the method needs a topology monitor, a classifier and a live
     * gateway, so nothing inside it can be asserted. What is asserted here is the wire format,
     * and it is worth asserting because getting it wrong is silent -- `curl -s` prints nothing,
     * and the reply to a request missing `resource` looks like the reply to a rejected one.
     *
     * `--max-time` because this runs inside a request handler, and `-w '\n%{http_code}'` because
     * interpretRelayResponse reads its verdict from that line. The query parameters match the
     * ones the power *report* sends to the same endpoint (see fetchPowerReportInternal), which
     * is the only evidence available here of what this gateway actually accepts.
     *
     * @param gwUrl  Gateway host (AppConfig::GW_IP).
     * @param si     Smart plug mapping for this switch.
     * @param action "on" or "off".
     * @return The argument vector for utils::execArgv. Not a command line -- see the note in the
     *         implementation for why `action` in particular must not be one.
     */
    static std::vector<std::string> buildRelayPowerCommand(const std::string& gwUrl,
                                                           const SwitchInfo& si,
                                                           const std::string& action);

    /**
     * @brief Builds the request that reads per-switch bmv2 liveness from the P4 proxy.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Extracted for the same reason as buildRelayPowerCommand: the method around it needs a live
     * proxy, so the only assertable thing is the wire format. `--max-time` matters here more than
     * anywhere else in this file -- this runs inside the 1 Hz ping loop, so an unbounded request
     * stalls liveness for every switch at once.
     *
     * @param proxyIpAndPort Host:port of the P4 proxy (AppConfig::P4_PROXY_IP_AND_PORT).
     */
    static std::string buildSwitchStateCommand(const std::string& proxyIpAndPort);

    /**
     * @brief Builds the request that reads one switch's flow tables from Ryu or the P4 proxy.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * This one was a bare `curl -s` until 2026-08-13 -- the last unbounded request in this file,
     * and on the worst path to leave unbounded: the sweep is serial over every switch, so one
     * unresponsive dpid stalled every later dpid's table too. Measured against a SIGSTOPed bmv2,
     * the proxy never answered at all.
     *
     * The bound is deliberately looser than the liveness poll's. The P4 proxy caps its own gRPC
     * read at 5 s and then answers {"error": ...} naming the switch; cutting before that trades a
     * body that identifies the failure for an empty one, which the caller can only report as
     * "switch N and possibly others". Losing that race costs diagnosis, not safety -- an empty
     * body is already handled by keeping the previous tables.
     *
     * @param ipAndPort Host:port of the controller for this switch (Ryu or the P4 proxy).
     * @param dpid      The switch's datapath id.
     */
    static std::string buildFlowStatsCommand(const std::string& ipAndPort, uint64_t dpid);

    /**
     * @brief A plausible synthetic power draw, in milliwatts, for a simulated switch.
     *
     * @param dpid The switch's datapath id, used as the seed.
     *
     * @details
     * Mininet and bmv2 have no PSU to read, so MININET mode has always made this figure up. It
     * used to be `uniform_int_distribution<uint64_t>(0, UINT64_MAX >> 4)` -- uniform over
     * [0, 2^60) -- which produced values like 193112054821787525 mW, i.e. 1.9x10^14 watts, and
     * re-rolled every poll so the number also jumped by 17 orders of magnitude between ticks.
     *
     * That matters more than "it is only a demo value": the Energy-Saving application consumes
     * this figure, so any decision it reached was made on noise.
     *
     * Seeded rather than random so a given switch reports a stable draw, which is what makes a
     * change meaningful -- the useful signal is a switch going to 0 when powered off (the caller's
     * `!isUp` branch), not per-tick jitter. Same idiom as the neighbouring synthetic CPU
     * (`10 + hash % 50` percent) and temperature (`25 + hash % 25` degrees) values, which seed on
     * the management IP because their JSON is keyed by it; this report is keyed by dpid, and a dpid
     * is always present, whereas a vertex's `ip` vector can be empty -- the MININET path must not
     * call `ip.front()`.
     *
     * Shared by the `/ndt/get_power_report` path and the Intent Translator's per-device query
     * (`getSingleSwitchPowerReport`), which previously had a private RNG each and so disagreed
     * about the same switch at the same instant.
     *
     * [Co-developed with claude code -- Adam]
     */
    static uint64_t syntheticPowerMilliwattsFor(uint64_t dpid);

    /**
     * @brief Renders a `pclose()` return value as something an operator can act on.
     *
     * @param status `pclose()`'s return value: a `waitpid()` wait status, or -1.
     *
     * @details
     * `pclose()` does not return the child's exit code -- it returns the wait status, so exit
     * code 1 is 256 and 127 is 32512. Logging it raw sent the reader looking for a meaning that
     * does not exist. Decoded here, and the two statuses this command actually produces are named:
     * 127 means ovs-vsctl is missing, 1 means it refused, which is what a sudo password prompt
     * looks like on a process with no controlling terminal -- the original cause of the fabric
     * showing as dead.
     *
     * [Co-developed with claude code -- Adam]
     */
    static std::string describeCommandStatus(int status);

    /**
     * @brief What the three device-health endpoints report when there is nothing to read.
     *
     * @details
     * Mininet and bmv2 have no CPU register, no memory gauge and no thermal sensor to poll --
     * the "switch" is a process, and the only CPU figure that exists is the host's, shared by
     * every switch on the machine. So MININET mode reports this sentinel rather than a number.
     *
     * It used to report a number: `10 + hash(ip) % 50` for CPU **and, byte for byte, the same
     * expression for memory**, plus `25 + hash(ip) % 25` for temperature. All three were
     * constant functions of the management IP, so a switch under full load and an idle one read
     * the same, and CPU and memory read the same as each other. `% 50` has fifty buckets, so on
     * a ten-switch topology two switches showing the identical percentage was the likely case,
     * not the unlucky one. That is F-1 in doc/FIXED-ISSUES.md.
     *
     * -1 rather than a new, more plausible-looking figure: a fabricated number that *varies*
     * would be worse than one that does not, because it would survive the questions that catch
     * this one. And -1 is not invented here -- it is the value all three functions already
     * initialise to for the SNMP-failure path, the value their `!isUp` branch already returns,
     * the value doc/2026-01-02_ndt_api.md documents as "SNMP query failed or data is
     * unavailable", the value tools/contract_test/spec.py already admits (`Num(min=-1, max=100)`)
     * and the value Web-GUI's DeviceInformation.tsx already renders as "unavailable".
     *
     * Contrast syntheticPowerMilliwattsFor above, which is deliberately NOT being replaced by
     * this: the Energy-Saving application consumes the power figure and needs a plausible one to
     * make any decision at all, whereas nothing acts on CPU, memory or temperature -- they are
     * displayed. A displayed number that is wrong is a claim; an absent one is not.
     *
     * To measure real CPU under Mininet, use tools/test_workflow/cpu_probe.py, which reads
     * /proc/<pid>/stat per switch process.
     *
     * [Co-developed with claude code -- Adam]
     */
    static constexpr int kHealthMetricUnavailable = -1;

    /**
     * @brief The management address of @p vp, or nullopt when the vertex carries none.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The four status-worker reports each opened their loop body with
     * `utils::ipToString(vp.ip.front())`, and `VertexProperties::ip` is a `std::vector` that
     * starts empty -- so a SWITCH vertex with no address was `front()` on an empty vector, i.e.
     * undefined behaviour, and in practice a SIGSEGV on the status thread that took the whole
     * kernel with it (gdb backtrace, 2026-09-04).
     *
     * The invariant "every switch has at least one address" is real and is enforced --
     * TopologyAndFlowMonitor::loadStaticTopologyFromFile refuses such a file at load (2da6954f),
     * which is why no production path reaches this today. It is enforced in *another subsystem*,
     * one file edit away, and the cost of it being wrong here is the process. This function is
     * the belt to that subsystem's braces: it makes the four reports answer rather than fault.
     *
     * Deliberately returns nullopt rather than a placeholder address: "0.0.0.0" would be a
     * plausible-looking answer to a question that has none, which is the failure mode this file
     * has been burned by twice already (see kHealthMetricUnavailable).
     */
    static std::optional<std::string> managementIpOf(const VertexProperties& vp);

    /**
     * @brief The report key for a switch that has no management address.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The CPU, memory and temperature bodies are keyed by management IP, so a switch without one
     * has no natural key -- and dropping it is not available either: `continue` here is exactly
     * the bug fixed on 2026-08-18, where a switch that vanished from the body rendered as **0%**
     * in the Web-GUI's `data[ip] || 0`, i.e. as an idle switch rather than an unreadable one.
     * tests/test_SimulatedDeviceMetrics.cpp pins that ("every switch must still have a key").
     *
     * So the entry is kept and keyed by dpid under this prefix. The prefix is what makes it safe:
     * `dpid:3` cannot be mistaken for, and cannot collide with, a dotted-quad, so no consumer that
     * parses keys as addresses turns it into a plausible one, and no real switch's key is
     * shadowed. The *value* is the documented sentinel (kHealthMetricUnavailable), not a third
     * invention -- doc/2026-01-02_ndt_api.md §12/§13 already say "-1 means SNMP query failed or
     * data is unavailable", which is precisely this switch's situation.
     *
     * 🔴 This is an outward-visible key shape: the CPU, memory and temperature bodies serve
     * `dpid:<n>` keys to every consumer, so changing it is a breaking change.
     */
    static std::string reportKeyForSwitchWithoutIp(uint64_t dpid);

    /**
     * @brief Edge-trigger for the missing-address WARN: true only on the first tick of an episode.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Same reasoning as FailureRun and as TopologyAndFlowMonitor's m_resurrectionDeclined: the
     * status worker re-reads the whole graph every round, so a per-round WARN is a line every
     * 10 s for as long as the topology is wrong -- the shape that put 3596 sudo errors in one run
     * and buried everything else. One line per dpid per episode; the episode ends, and the WARN
     * re-arms, when that dpid is next seen carrying an address.
     *
     * A dpid is claimed by whichever of the four reports runs first in a round
     * (statusUpdateWorker calls power, CPU, memory, temperature in that order), so the log gets
     * one line per episode rather than four.
     *
     * Not thread-safe, and does not need to be: only statusUpdateWorker's thread touches it in
     * production, exactly as FailureRun documents for pingWorker's.
     */
    bool noteSwitchMissingManagementIp(uint64_t dpid);

    /// Ends the episode for @p dpid, so a later disappearance warns again. See above.
    void noteSwitchHasManagementIp(uint64_t dpid);

    /**
     * @brief managementIpOf(), plus the edge-triggered WARN. The form the four reports call.
     *
     * @return The address to key this switch's entry by, or nullopt -- in which case the caller
     *         must still emit an entry, under reportKeyForSwitchWithoutIp(), valued at the
     *         documented sentinel. Answering nullopt is not permission to drop the switch.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::optional<std::string> managementIpForReport(const VertexProperties& vp);

    /// dpids already warned about for a missing management address. [Co-developed with claude
    /// code -- Adam]
    std::set<uint64_t> m_switchesMissingManagementIp;

    // ---------------------------------------------------------------------------------------
    // A switch this build has no brand path for is not dialled. [Co-developed with claude
    // code -- Adam]
    // ---------------------------------------------------------------------------------------

    /**
     * @brief The sentence every exemption site says, so all six say the same one.
     *
     * @details
     * A switch whose `brand_name` this build has no data plane for is admitted at topology load
     * only when its node declares an explicit, valid `switch_kind`, and on condition that the graph
     * mark it as one whose power and telemetry nobody manages -- and then this file went on
     * dialling it anyway. In TESTBED mode the six
     * brand-branching sites below all fall into an `else` written for
     * "Brocade / Others (Currently via SSH)": a Cisco admitted by its `switch_kind` was sent
     * Brocade's power OID, Brocade's CPU OID, Brocade's memory OID and an SSH `show power`. Every
     * one of those is a question the machine was never going to answer, asked once every ten
     * seconds, forever.
     *
     * The mark said "nobody manages this". The code did not read the mark. This is the reading.
     */
    static std::string exemptionNoteFor(const VertexProperties& vp);

    /**
     * @brief Edge-trigger for the exemption INFO: true only on the first tick of an episode.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * Exactly the shape and exactly the reason of noteSwitchMissingManagementIp above:
     * statusUpdateWorker re-reads the whole graph every ten seconds and calls four reports in it,
     * so an un-edge-triggered line here is four lines every ten seconds for as long as the fabric
     * contains an exempted switch -- which is forever, because a brand does not change. That is
     * the shape that put 3596 sudo errors into one run and buried everything else in it.
     *
     * A dpid is claimed by whichever of the four reports reaches it first (power, CPU, memory,
     * temperature, in statusUpdateWorker's order), so the log gets one line per episode rather
     * than four. The episode ends, and the line re-arms, if that dpid is ever seen carrying a
     * brand path again.
     *
     * 🔴 Not thread-safe, and it does not have to be, on the same terms the missing-address set
     * states: only statusUpdateWorker's thread runs the TESTBED branch of the four reports (under
     * MININET getPowerReport() runs fetchPowerReportInternal() on request threads, a path that
     * never reaches this set). The two SINGLE-switch
     * endpoints are reached from the HTTP/IntentTranslator thread instead, so they deliberately
     * do NOT touch this set -- they log unconditionally, once per request, which is what every
     * other request handler does and is not a flood.
     */
    bool noteSwitchExemptFromBrandPaths(uint64_t dpid);

    /// Ends the episode for @p dpid, so a later exemption logs again. See above.
    void noteSwitchHasBrandPath(uint64_t dpid);

    /**
     * @brief isExemptFromBrandPaths(), plus the edge-triggered INFO. The form the four reports
     *        call, immediately before they would otherwise dial the switch.
     *
     * [Co-developed with claude code -- Adam]
     */
    bool exemptFromBrandPathsForReport(const VertexProperties& vp);

    /// dpids already logged as exempt this episode. [Co-developed with claude code -- Adam]
    std::set<uint64_t> m_switchesExemptFromBrandPaths;

    // ---------------------------------------------------------------------------------------
    // The transport the six brand-branching sites read a switch through. Test seams, in the same
    // sense as the power strategies' executeSystemCommand: production has exactly one
    // implementation each and it is the free function this file used to call inline.
    //
    // They exist because "an exempted switch is not dialled" is a claim about a call that does
    // NOT happen, and the only way to assert that is to count the calls. Before this, the six
    // sites called utils::execCommand / utils::execArgv / getPowerReportViaSsh directly, so a
    // test could only have asserted it by letting a unit test run snmpget and ssh against a
    // switch that is not there -- which asserts nothing and takes ten seconds a go.
    //
    // 🔴 THREE SEAMS, AND A DOUBLE MUST REPLACE ALL THREE. The same warning
    // OVSPowerStrategy.hpp gives about executeArgvCommand: a test double that overrides
    // readFromDevice alone still lets getSingleSwitchCpuReport's argv calls and the power
    // report's SSH call through to the real machine, and the count it reports would be a
    // comfortable lie. [Co-developed with claude code -- Adam]
    // ---------------------------------------------------------------------------------------

    /// Runs one shell command against a switch and returns its output. @see utils::execCommand.
    virtual std::string readFromDevice(const std::string& cmd);

    /// Runs one argv command against a switch and returns its output. @see utils::execArgv.
    virtual std::string readFromDeviceArgv(const std::vector<std::string>& argv);

    /// Reads one switch's `show power` over SSH. @see getPowerReportViaSsh.
    virtual std::string readPowerOverSsh(const std::string& ip, const std::string& username);

    // [Co-developed with claude code -- Adam]
    // Protected rather than private for the test seam the neighbouring policy helpers use (see
    // PowerProbe in test_SyntheticPower.cpp, LivenessProbe in test_OvsLiveness.cpp): a derived
    // class in a test can re-export them and drive the real function over a hand-built graph.
    // The public accessors read m_cached*, which only statusUpdateWorker fills (except
    // getPowerReport() under MININET, which calls fetchPowerReportInternal() itself), so reaching
    // the reports through them would mean starting the background thread.
    json fetchMemoryReportInternal();
    json fetchCpuReportInternal();
    json fetchTemperatureReportInternal();
    // [Co-developed with claude code -- Adam]
    // Moved up from private to join its three siblings. statusUpdateWorker calls
    // all four in one round and all four read a switch's management address, so a test that
    // drives "one status round" over a hand-built graph has to be able to call all four -- and
    // this was the only one it could not reach.
    json fetchPowerReportInternal();

    /**
     * @brief The status worker's last stored power round, copied under m_statusMutex.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * What getPowerReport() serves outside MININET mode. Virtual for the same reason as the read
     * seams above: a TESTBED round reads the devices over SSH and SNMP, so a test cannot let the
     * worker store one, and stands in a round of its own here instead. Production has exactly
     * this one implementation.
     */
    virtual json storedPowerRound() const;

  private:
    std::shared_ptr<TopologyAndFlowMonitor> m_topologyAndFlowMonitor;
    utils::DeploymentMode m_mode;
    std::atomic<bool> m_running{false};
    std::thread m_pingThread;

    // [P4 Proxy Integration] Developed in collaboration with Gemini 3.1 Pro.
    std::unique_ptr<IPowerStrategy> m_ovsPowerStrategy;
    // [Co-developed with claude code -- Adam] Concrete: see the include note.
    std::unique_ptr<P4PowerStrategy> m_p4PowerStrategy;

    /// Switches whose liveness Up is currently being declined as a pre-kill reading, so the
    /// warning is emitted once per episode rather than once per second.
    ///
    /// [Co-developed with claude code -- Adam]
    /// Touched only by pingWorker's thread, like FailureRun above and for the same reason: ten
    /// identical warnings per second is how the last log flood happened.
    std::set<std::string> m_decliningStaleUp;

    /**
     * @brief Selects the power strategy for a switch, in O(1).
     *
     * Keyed on the switch's typed SwitchKind rather than a brand-name string compare, and
     * takes a dpid so it needs no graph copy. Returns nullptr for an unknown dpid instead
     * of defaulting to OVS, which would run ovs-vsctl against a bmv2 switch.
     *
     * [Co-developed with claude code -- Adam]
     */
    IPowerStrategy* getPowerStrategyForDpid(uint64_t dpid) const;

    /**
     * @brief True when every switch in the loaded topology is bmv2.
     *
     * Cached because the liveness worker runs every second and hosts carry no SwitchKind of
     * their own -- but only cached once it is *known*; see m_dataPlaneKindDetermined.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::atomic<bool> m_dataPlaneIsBmv2{false};

    /**
     * @brief Whether m_dataPlaneIsBmv2 was derived from a topology that had actually been loaded.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * The missing bit. "No switches have been read yet" and "these switches are not bmv2"
     * used to produce the same value -- false -- and it was latched at a moment when only the
     * first could be true. This separates them: false here means *not yet known*, and the answer
     * is derived again at the point of use rather than believed.
     */
    std::atomic<bool> m_dataPlaneKindDetermined{false};

    /**
     * @brief Recomputes m_dataPlaneIsBmv2 from the loaded topology. Refuses if it is not loaded.
     *
     * [Co-developed with claude code -- Adam]
     */
    void refreshDataPlaneKind();

    void fetchSmartPlugInfoFromFile(const std::string& path);
    // Extract "ip" parameter from target; empty if absent
    std::string parseIpParam(const std::string& target) const;

    // Query real hardware via Flask relay for TESTBED mode
    json queryTestbed(const std::string& ipParam) const;

    // Query Mininet topology for switch up/down state
    json queryMininet(const std::string& ipParam) const;
    /**
     * @brief Parse a `/stats/flow` body, distinguishing "did not parse" from "parsed as empty".
     *
     * @return The parsed value, or nullopt when the body is not JSON at all.
     *
     * @details It used to return `json::array()` on a parse failure, which made a corrupted body
     * indistinguishable from a switch reporting no rules. That was harmless while
     * `Classifier::updateFromQueriedTables` ignored empty arrays -- and became data loss the moment
     * it stopped, because applying an empty snapshot bumps the epoch and sweeps every rule for that
     * dpid. An HTTP 500 error page or a truncated body would silently wipe a switch's flow table.
     *
     * The latency check in classifyFlowStatsReply does not cover this: a parse failure is local, so
     * it comes back fast, and fast-and-empty is exactly what that check treats as trustworthy.
     *
     * [Co-developed with claude code -- Adam]
     */
    std::optional<json> parseFlowStatsTextToJson(const std::string& responseText) const;

    bool pingSwitch(const std::string& ip, int timeout_sec);
    void pingWorker(int interval_sec);

    /// Failure-run state for the `ovs-vsctl list-br` query. [Co-developed with claude code -- Adam]
    FailureRun m_bridgeQueryFailures;

    /**
     * @brief Warns on the first failure of a run only, then stays quiet. See FailureRun.
     *
     * [Co-developed with claude code -- Adam]
     */
    void reportBridgeQueryFailure(const std::string& reason);

    /**
     * @brief Reports recovery, once, including how many failures the run contained.
     *
     * [Co-developed with claude code -- Adam]
     */
    void reportBridgeQueryRecovered();

    /// Failure-run state for the `GET /p4/switch_state` fetch. Separate from the OVS one because a
    /// run of failures against the proxy is a different fault with a different fix, and folding
    /// them together would report a recovery that did not happen.
    /// [Co-developed with claude code -- Adam]
    FailureRun m_switchStateFailures;

    /// Failure-run state for the per-switch `/stats/flow/<dpid>` fetch, which previously logged an
    /// error per switch per poll when the control plane was absent -- 216 of them during one
    /// four-minute outage. [Co-developed with claude code -- Adam]
    FailureRun m_flowStatsFetchFailures;

    /// [Co-developed with claude code -- Adam]
    /// Separate run from m_flowStatsFetchFailures: "the control plane did not answer" and "it
    /// answered with an empty table it could not actually see" are different faults with different
    /// fixes, and collapsing them would report the wedge as an outage.
    FailureRun m_flowStatsTimeouts;

    /**
     * @brief Fetches `GET /p4/switch_state` from the proxy, or nullopt if it could not be read.
     *
     * @details
     * [Co-developed with claude code -- Adam]
     * nullopt covers an unreachable proxy, a non-2xx reply and a body that does not parse, because
     * all three mean the same thing to the caller: no evidence. Distinguishing them in the *log* is
     * useful and done; distinguishing them in the return value would invite a branch that treats one
     * of them as "down".
     *
     * Edge-triggered logging, as with the bridge query: this runs at 1 Hz, so warning every time is
     * how the sudo failure buried the log in 3596 lines.
     *
     * [Co-developed with claude code -- Adam] Virtual so a test can stand in for the proxy when it
     * drives pollP4SwitchState; production has exactly this one implementation.
     */
    virtual std::optional<json> fetchP4SwitchState();

    /// pollP4SwitchState's record of each switch's `capabilities`, served by
    /// p4CapabilitiesSnapshot. Written on the ping thread, read on HTTP session threads.
    /// [Co-developed with claude code -- Adam]
    mutable std::mutex m_p4CapabilitiesMutex;
    p4caps::CapabilitiesByDpid m_p4Capabilities;
    /// The `ryu_rules_lost` records, under the same mutex, and which ids have been logged.
    /// The announcer is touched only by pollP4SwitchState (the ping thread).
    /// [Co-developed with claude code -- Adam]
    p4loss::RecordsByDpid m_p4RulesLost;
    p4loss::Announcer m_p4RulesLostAnnouncer;
    /// The `flow_stats` records, under the same mutex. [Co-developed with claude code -- Adam]
    p4paths::FlowStatsByDpid m_p4FlowStats;

    // Helpers for TESTBED mode
    bool setPowerStateTestbed(const SwitchInfo& si, const std::string& action);
    // Helpers for MININET mode
    bool setPowerStateMininet(uint32_t ipUint, const std::string& action);

    /**
     * @brief The main loop for the m_statsUpdateThread.
     *
     * Periodically calls all the "fetch...Internal" functions and
     * updates the cached member variables under a lock.
     */
    void statusUpdateWorker();
    void openflowTablesUpdateWorker();
    // --- The *actual* (slow) data-fetching functions ---
    // These are the original implementations, just renamed.
    // fetchPowerReportInternal / fetchMemoryReportInternal / fetchCpuReportInternal /
    // fetchTemperatureReportInternal are declared in the protected section above, for the test
    // seam. [Co-developed with claude code -- Adam]

    /// Returns both halves of the poll: see FlowTableFetch, declared protected above beside
    /// FlowStatsVerdict so a test can reach it by subclassing the way FlowStatsReader does. The
    /// method itself stays private -- it talks to the network.
    FlowTableFetch fetchOpenFlowTablesInternal();

    std::vector<SwitchInfo> switchSmartPlugTable;

    std::thread m_statusUpdateThread;
    std::thread m_openflowTablesUpdateThread;

    // [Co-developed with claude code -- Adam]
    // m_running says "stop was requested" to a loop that is between rounds;
    // m_stopSignal says it to a worker that is *inside* one -- it wakes the sleeps and kills the
    // in-flight curl. Both are kept: m_running is read in a dozen places that are not shutdown
    // paths, and narrowing it is a bigger change than this fix.
    utils::StopSignal m_stopSignal;
    std::chrono::milliseconds m_stopReportBound{2000};
    mutable std::shared_mutex m_statusMutex;
    mutable std::shared_mutex m_openflowTablesMutex;

    json m_cachedPowerReport;
    json m_cachedCpuReport;
    json m_cachedMemoryReport;
    json m_cachedTemperatureReport;
    json m_cachedOpenFlowTables;

    /// T-11: answers whether a cached entry's token was confirmed by the southbound. Guarded by
    /// m_openflowTablesMutex, which is also the lock held while filtering, so it is set once at
    /// wiring time and read under the same lock as the cache it filters.
    /// [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md C-4. Says, once per change,
    /// that the flow-table view is short of rows and where to read why. See the definition for
    /// the edge trigger and why it is not per-read.
    void reportWithheldRows(std::size_t withheld);

    std::function<bool(uint64_t)> m_isProgrammed;

    /// [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md C-4. The last count
    /// reportWithheldRows announced, so the line is edge-triggered rather than emitted on every
    /// read. Atomic because getOpenFlowTables holds only a shared lock and several readers can be
    /// inside it at once.
    std::atomic<std::size_t> m_lastWithheldRows{0};

    std::string GW_IP;

    std::shared_ptr<ndtClassifier::Classifier> m_classifier;
};