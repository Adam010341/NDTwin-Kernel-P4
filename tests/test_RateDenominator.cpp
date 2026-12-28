/**
 * A published link rate must be bytes converted to bits per second over the interval those bytes
 * accumulated.
 *
 * [Co-developed with claude code -- Adam]
 *
 * THE DEFECT. updateLinkInfoLeftLinkBandwidth used to take a finished bits-per-second figure,
 * and both of its callers produced that figure as `accumulator * 8` -- nothing on the path
 * divided by elapsed time. The rate loop sleeps a full second and then runs its body, so its
 * period is 1000 ms plus the body and never exactly 1000. Every rate the kernel published was
 * therefore overstated by (real period / 1 s): measurements put that period between 1001 and
 * 1074 ms depending on load, and an in-loop instrument read 1249 ms at 64 flows.
 *
 * WHY THESE ASSERTIONS AND NOT OTHERS. The specification is "bits per second", so the tests fix
 * the relationship between bytes, an interval, and the published figure, and derive nothing from
 * how the conversion is written. In particular they do NOT assert that the loop period reads
 * ~1000 ms after the fix -- that gate was proposed, and it is wrong: dividing by the measured
 * interval corrects the arithmetic without changing how long an iteration takes, so it would
 * stay true whether or not the division was ever added.
 *
 * WHAT THE FIRST TEST IS FOR. SameBytesOverTwoSecondsIsHalfTheRate is the one that fails on the
 * unfixed code; the rest constrain the shape of the fix. If only one test in this file can be
 * kept, keep that one.
 *
 * MUTATION GATE -- each mutation was applied, the suite run, and the named test confirmed to be
 * the one that went red. "The gate turned red" is not the check; which light turned red is.
 *
 *   1. drop the `/ elapsedSeconds`         -> SameBytesOverTwoSecondsIsHalfTheRate
 *   2. `> 0.0` becomes `>= 0.0`            -> ZeroIntervalPublishesNothing
 *   3. sentinel `-1.0` becomes `0.0`       -> DivisorStartsAtASentinelNotZero
 *   4. store elapsed BEFORE the guard      -> ZeroIntervalDoesNotRecordADivisor
 *
 * ===========================================================================================
 * THE SECOND SUITE IN THIS FILE -- FlowRateDenominator -- IS THE HALF THE FIRST NEVER COVERED.
 * [Co-developed with claude code -- Adam]
 *
 * Everything above concerns the LINK rate. The link fix enumerated its targets by
 * grepping `MultiplySampingRate`, which finds the two link accumulators and nothing else, so
 * f5e35561 divided the link path and left the per-flow rates beside it computing
 * `delta * 8 * samplingRate` -- bits per loop period, published as
 * `estimated_flow_sending_rate_bps_in_the_proceeding_1sec_timeslot`. Six tests, all six driving
 * updateLinkInfoLeftLinkBandwidth, and the defect the file exists to prevent survived one
 * function away. That is the reason the flow tests live in this file rather than a new one: a
 * reader who comes here to check "is the denominator gated" must not be able to read a green
 * suite and conclude yes for a path it never touches.
 *
 * FLOW MUTATION GATE -- tests/shell/mutate_flow_rate_denominator.sh.
 *
 *   F1. drop `/ elapsedSeconds` on the bit rate     -> FlowSameBytesOverTwoSecondsIsHalfTheRate
 *   F2. drop `/ elapsedSeconds` on the packet rate  -> FlowPacketRateIsPerSecondToo
 *   F3. `> 0.0` becomes `>= 0.0`                    -> ZeroIntervalLeavesTheFlowAlone
 *   F4. the loop passes a constant 1.0 (WIRING)     -> TheFlowDivisorIsMeasuredNotAssumed
 *
 * F4 is the one that matters most and the one an arithmetic-only test suite cannot have. A fix
 * wired to a constant passes every other test in this suite, and that is not hypothetical --
 * it is precisely the state this file was in between f5e35561 and today.
 *
 * [Co-developed with claude code -- Adam]
 * EACH SAMPLE IS SCALED BY ITS OWN SAMPLING RATE. A flow's counters used to hold raw sampled
 * bytes and the rate loop multiplied the whole interval by the rate of the LAST sample, which is
 * wrong by up to 256 times when one link reports a flow at rate 1 and at rate 256 within one
 * interval. The ingest now credits each sample with frameLength x rate bytes and rate packets,
 * so oneHopFlow below fills the counters as the ingest does, and the FlowIngest* tests at the
 * end feed real datagrams through the ingest and read both rate figures a flow publishes.
 *
 *   S1a. existing flow, ingress: bytes unscaled   -> FlowIngestScalesEachSampleByItsOwnRateLowThenHigh
 *   S1b. existing flow, egress: bytes unscaled    -> FlowIngestScalesAnEgressOnlySampleToo
 *   S2a. existing flow, ingress: packets unscaled -> FlowIngestScalesEachSampleByItsOwnRateLowThenHigh
 *   S2b. existing flow, egress: packets unscaled  -> FlowIngestScalesAnEgressOnlySampleToo
 *   S3.  new flow: counters unscaled              -> FlowIngestScalesEachSampleByItsOwnRateHighThenLow
 *   S4.  the window sums raw frame lengths        -> FlowIngestScalesEachSampleByItsOwnRateLowThenHigh
 *   S5.  the window counts samples                -> FlowIngestScalesEachSampleByItsOwnRateLowThenHigh
 *   S6.  a rate of 0 is kept as 0                 -> FlowIngestCountsARateOfZeroAsOne
 *   S7.  expiry leaves the window's packets       -> TheWindowExpiresBytesAndPacketsTogether
 *   S8.  expiry leaves the window's bytes         -> TheWindowExpiresBytesAndPacketsTogether
 *   S9.  frame x rate is cut to 32 bits           -> FlowIngestKeepsAProductOfTwoToThe32AndMore
 *
 * Two separate refreshes of the window (one per sum) cannot be caught here: the refresh reads
 * the steady clock inside the queue and the collector's read goes through one call, so a test
 * would need the collector to take a clock. AutoRefreshQueue::sumsAt() is the seam for the
 * queue itself (TheWindowEdgeSampleIsInBothSumsOrNeither); the single call in
 * calAvgFlowSendingRatesImmediately is held by its comment and by there being no other getter.
 */
#include <arpa/inet.h>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <memory>
#include <shared_mutex>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

#include <gtest/gtest.h>
#include <boost/graph/adjacency_list.hpp>

#include "common_types/GraphTypes.hpp"
#include "common_types/SFlowType.hpp"
#include "event_system/EventBus.hpp"
#include "ndt_core/collection/Classifier.hpp"
#include "ndt_core/collection/FlowLinkUsageCollector.hpp"
#include "ndt_core/collection/TopologyAndFlowMonitor.hpp"
#include "utils/Logger.hpp"
#include "utils/Utils.hpp"

namespace
{

constexpr uint32_t kAgentIp = 0x0A000001;   // 10.0.0.1
constexpr uint32_t kPeerIp = 0x0A000002;    // 10.0.0.2
constexpr uint32_t kPort = 3;
constexpr uint64_t kLinkBandwidth = 1'000'000'000ULL;   // 1 Gbit/s, well above every rate here

/// One switch-to-switch edge addressable by (kAgentIp, kPort), which is the key the rate loop
/// hands to updateLinkInfoLeftLinkBandwidth.
struct RateFixture
{
    std::shared_ptr<Graph> graph = std::make_shared<Graph>();
    std::shared_ptr<std::shared_mutex> mutex = std::make_shared<std::shared_mutex>();
    std::shared_ptr<EventBus> bus = std::make_shared<EventBus>();
    std::unique_ptr<TopologyAndFlowMonitor> monitor;
    Graph::edge_descriptor edge;

    RateFixture()
    {
        auto a = boost::add_vertex(*graph);
        (*graph)[a].vertexType = VertexType::SWITCH;
        (*graph)[a].dpid = 1;
        (*graph)[a].deviceName = "s1";
        (*graph)[a].ip = {kAgentIp};

        auto b = boost::add_vertex(*graph);
        (*graph)[b].vertexType = VertexType::SWITCH;
        (*graph)[b].dpid = 5;
        (*graph)[b].deviceName = "s5";
        (*graph)[b].ip = {kPeerIp};

        auto [e, added] = boost::add_edge(a, b, *graph);
        EXPECT_TRUE(added);
        (*graph)[e].srcIp = {kAgentIp};
        (*graph)[e].srcInterface = kPort;
        (*graph)[e].dstIp = {kPeerIp};
        (*graph)[e].dstInterface = kPort;
        (*graph)[e].linkBandwidth = kLinkBandwidth;
        edge = e;

        monitor = std::make_unique<TopologyAndFlowMonitor>(graph, mutex, bus, utils::MININET);
    }

    void publish(uint64_t bytes, double seconds)
    {
        monitor->updateLinkInfoLeftLinkBandwidth({kAgentIp, kPort}, bytes, seconds);
    }

    uint64_t usage() const { return (*graph)[edge].linkBandwidthUsage; }
};

// --- the rate itself ---------------------------------------------------------------------

TEST(RateDenominator, SameBytesOverTwoSecondsIsHalfTheRate)
{
    // LOAD-BEARING. This is the defect: on the unfixed code both calls publish bytes*8 and the
    // two figures come out equal. Stated as a relationship between two calls rather than as an
    // absolute so that it tests the division and not one particular arithmetic spelling.
    RateFixture oneSecond;
    RateFixture twoSeconds;

    oneSecond.publish(1'000'000, 1.0);
    twoSeconds.publish(1'000'000, 2.0);

    EXPECT_EQ(oneSecond.usage(), 8'000'000u) << "1 MB in 1 s is 8 Mbit/s";
    EXPECT_EQ(twoSeconds.usage(), 4'000'000u)
        << "the same bytes over twice the interval is half the rate; equal figures here mean "
           "nothing divided by the interval";
}

TEST(RateDenominator, TheIntervalActuallyUsedIsTheOneSupplied)
{
    // The acceptance gate reads this accessor and compares it against the interval
    // measured independently for the same iteration. If the accessor reported anything other
    // than the divisor, the gate would be checking itself.
    RateFixture fix;
    fix.publish(500'000, 1.0432);
    EXPECT_DOUBLE_EQ(fix.monitor->lastRateDivisorSeconds(), 1.0432);
}

TEST(RateDenominator, ARealisticLoopPeriodOverstatesByExactlyThatPeriod)
{
    // The measured quantity, stated as the thing that matters: at the quiet-arm loop period the
    // old code overstates by 4.3%, which is the size of the effect the fix exists to remove.
    // Pinned so a future "simplification" back to bytes*8 has to argue with a number.
    RateFixture fix;
    fix.publish(1'000'000, 1.0432);
    const double asIfOneSecond = 8'000'000.0;
    EXPECT_NEAR(static_cast<double>(fix.usage()), asIfOneSecond / 1.0432, 1.0);
    EXPECT_LT(fix.usage(), asIfOneSecond) << "a period longer than 1 s must LOWER the rate";
}

// --- the interval that cannot produce a rate ---------------------------------------------

TEST(RateDenominator, ZeroIntervalPublishesNothing)
{
    // Zero bytes per zero seconds is not zero bits per second, and an edge carrying 0 looks
    // exactly like an idle link. Refusing leaves the previous measurement in place, which is at
    // least a measurement.
    RateFixture fix;
    fix.publish(1'000'000, 1.0);
    const uint64_t before = fix.usage();

    fix.publish(9'999'999, 0.0);
    EXPECT_EQ(fix.usage(), before) << "a zero interval must not overwrite a real measurement";
}

TEST(RateDenominator, NegativeIntervalPublishesNothing)
{
    RateFixture fix;
    fix.publish(1'000'000, 1.0);
    const uint64_t before = fix.usage();

    fix.publish(9'999'999, -0.5);   // a clock that went backwards
    EXPECT_EQ(fix.usage(), before);
}

TEST(RateDenominator, ZeroIntervalDoesNotRecordADivisor)
{
    // The gate asserts lastRateDivisorSeconds equals the measured interval. If a refused call
    // still recorded its interval, a run in which every publish was refused would present a
    // divisor the gate could pass -- the instrument would agree with itself about a rate that
    // was never published.
    RateFixture fix;
    fix.publish(1'000'000, 1.25);
    fix.publish(1'000'000, 0.0);
    EXPECT_DOUBLE_EQ(fix.monitor->lastRateDivisorSeconds(), 1.25)
        << "the last divisor must be the last one actually used";
}

TEST(RateDenominator, DivisorStartsAtASentinelNotZero)
{
    // Before anything is published there is no divisor. Zero is a value the gate could read as
    // "an interval was used", so the initial value has to sit outside the legal range.
    RateFixture fix;
    EXPECT_LT(fix.monitor->lastRateDivisorSeconds(), 0.0)
        << "'no rate published yet' must not be representable as a legal divisor";
}

// ============================== the per-flow rate ==========================================
// [Co-developed with claude code -- Adam]  See this file's header for why these are here.

namespace
{

constexpr uint32_t kSamplingRate = 256;

/// One flow observed at one hop, with `sampledBytes` sampled bytes and `sampledPackets` sampled
/// packets banked since the last pass, all taken at `samplingRate`. Both counters are on the
/// ingress side; the production code sums ingress and egress before differencing, and which
/// side carried the bytes is not what these tests are about.
///
/// [Co-developed with claude code -- Adam] The counters are filled as the ingest fills them: each
/// sample is credited with its frame length x its rate in bytes and its rate in packets, so the
/// counters hold what the samples stand for on the wire and the rate pass multiplies nothing.
sflow::FlowInfo
oneHopFlow(uint64_t sampledBytes, uint64_t sampledPackets, uint32_t samplingRate = kSamplingRate)
{
    sflow::FlowInfo info;
    sflow::AgentKey hop{};
    hop.agentIP = 0x0A000001;
    hop.interfacePort = 3;
    sflow::FlowStats& stats = info.agentFlowStats[hop];
    stats.ingressByteCountCurrent = sampledBytes * samplingRate;
    stats.ingresspacketCountCurrent = sampledPackets * samplingRate;
    return info;
}

/// The whole point of the sampling multiplier: `sampledBytes` observed at 1/N stands for N times
/// as many bytes on the wire. Written out here so the tests state the expected rate from the
/// definition of bits per second rather than from the expression under test.
uint64_t
expectedBps(uint64_t sampledBytes, double seconds, uint32_t samplingRate = kSamplingRate)
{
    return static_cast<uint64_t>(static_cast<double>(sampledBytes) * 8.0 * samplingRate / seconds);
}

}   // namespace

TEST(FlowRateDenominator, FlowSameBytesOverTwoSecondsIsHalfTheRate)
{
    // LOAD-BEARING, and the exact analogue of SameBytesOverTwoSecondsIsHalfTheRate one suite up.
    // On the unfixed code both calls produce `delta * 8 * samplingRate` and the two figures come
    // out equal. Stated as a relationship between two intervals so it tests the division rather
    // than one arithmetic spelling.
    sflow::FlowInfo oneSecond = oneHopFlow(1'000, 10);
    sflow::FlowInfo twoSeconds = oneHopFlow(1'000, 10);

    ASSERT_TRUE(sflow::updateFlowRatesForInterval(oneSecond, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(twoSeconds, 2.0, MICE_FLOW_UNDER_THRESHOLD));

    EXPECT_EQ(oneSecond.estimatedFlowSendingRatePeriodically, expectedBps(1'000, 1.0));
    EXPECT_EQ(twoSeconds.estimatedFlowSendingRatePeriodically, expectedBps(1'000, 2.0))
        << "the same sampled bytes over twice the interval is half the rate; equal figures here "
           "mean nothing divided by the interval";
    EXPECT_EQ(oneSecond.estimatedFlowSendingRatePeriodically,
              2 * twoSeconds.estimatedFlowSendingRatePeriodically);
}

TEST(FlowRateDenominator, FlowPacketRateIsPerSecondToo)
{
    // Its own test rather than an extra assertion above: the two rates are two statements in the
    // source and a fix applied to one of them must not be able to pass by borrowing the other's
    // coverage. That is the shape of this whole suite in miniature.
    sflow::FlowInfo oneSecond = oneHopFlow(1'000, 40);
    sflow::FlowInfo twoSeconds = oneHopFlow(1'000, 40);

    ASSERT_TRUE(sflow::updateFlowRatesForInterval(oneSecond, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(twoSeconds, 2.0, MICE_FLOW_UNDER_THRESHOLD));

    EXPECT_EQ(oneSecond.estimatedPacketSendingRatePeriodically, 40u * kSamplingRate);
    EXPECT_EQ(twoSeconds.estimatedPacketSendingRatePeriodically, 40u * kSamplingRate / 2);
}

TEST(FlowRateDenominator, ARealisticLoopPeriodOverstatesTheFlowRateByThatPeriod)
{
    // The measured quantity, at this project's own recorded loop periods. 1.0432 s is the
    // quiet arm; 1.2487 s is the windowed mean this repo logged at 64 flows on 2026-08-25
    // (FlowLinkUsageCollector.hpp, kFlowActiveWindowMs's rationale). The second number is the
    // point of the test: the error is not a fixed unit slip, it grows with the flow count, so
    // two readings taken at different loads were never comparable with each other either.
    sflow::FlowInfo quiet = oneHopFlow(1'000, 10);
    sflow::FlowInfo busy = oneHopFlow(1'000, 10);

    ASSERT_TRUE(sflow::updateFlowRatesForInterval(quiet, 1.0432, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(busy, 1.2487, MICE_FLOW_UNDER_THRESHOLD));

    const double asIfOneSecond = static_cast<double>(expectedBps(1'000, 1.0));
    EXPECT_NEAR(static_cast<double>(quiet.estimatedFlowSendingRatePeriodically),
                asIfOneSecond / 1.0432, 1.0);
    EXPECT_NEAR(static_cast<double>(busy.estimatedFlowSendingRatePeriodically),
                asIfOneSecond / 1.2487, 1.0);
    EXPECT_LT(busy.estimatedFlowSendingRatePeriodically,
              quiet.estimatedFlowSendingRatePeriodically)
        << "a longer period must LOWER the rate, and it must do so by more at 64 flows than at "
           "one -- that load dependence is the damage this ticket is about";
}

TEST(FlowRateDenominator, AnElephantIsDecidedOnTheDividedRate)
{
    // The consequence, not the arithmetic, and the one that changed decisions rather than
    // citations. MICE_FLOW_UNDER_THRESHOLD is an ABSOLUTE 10 Mbit/s, so a uniform rescale walks
    // flows across it -- which is why the ordering survived the defect (see the test above) and
    // the flag did not.
    //
    // 5000 sampled bytes at 1/256 is 10.24 Mbit banked in the interval. Over the 1.2487 s period
    // this repo logged at 64 flows that is a flow really sending 8.20 Mbit/s -- a mouse. The
    // undivided figure is the same 10.24 Mbit/s the one-second column shows, so it was promoted.
    // Same bytes, same threshold, two periods, two verdicts, and only one of them is true.
    constexpr uint64_t kSampledBytes = 5'000;   // *8*256 = 10.24 Mbit in the interval
    sflow::FlowInfo overOneSecond = oneHopFlow(kSampledBytes, 10);
    sflow::FlowInfo overRealPeriod = oneHopFlow(kSampledBytes, 10);

    ASSERT_TRUE(
        sflow::updateFlowRatesForInterval(overOneSecond, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(
        sflow::updateFlowRatesForInterval(overRealPeriod, 1.2487, MICE_FLOW_UNDER_THRESHOLD));

    EXPECT_GE(overOneSecond.estimatedFlowSendingRatePeriodically, MICE_FLOW_UNDER_THRESHOLD);
    EXPECT_TRUE(overOneSecond.isElephantFlowPeriodically)
        << "10.24 Mbit in one second really is an elephant";

    EXPECT_LT(overRealPeriod.estimatedFlowSendingRatePeriodically, MICE_FLOW_UNDER_THRESHOLD);
    EXPECT_FALSE(overRealPeriod.isElephantFlowPeriodically)
        << "the same bytes over a 1.2487 s period are 8.20 Mbit/s, a mouse -- an elephant here "
           "means the threshold was applied to a figure that never had a denominator";
}

TEST(FlowRateDenominator, OneDivisorForEveryFlowSoTheOrderSurvives)
{
    // The question that separates "the numbers were wrong" from "the decisions were wrong".
    //
    // runFlowRatePass measures ONE interval and hands the same value to every flow in the walk,
    // so the defect was a uniform rescale within a pass. That is why top-k ORDER was never
    // affected -- getTopKFlowInfoJson sorts on this field, and a common positive factor cannot
    // reorder anything -- while the ELEPHANT flag was, because MICE_FLOW_UNDER_THRESHOLD is an
    // absolute 10 Mbit/s and a rescale walks flows across it. This test pins both halves so a
    // future change that gave flows different denominators (per-flow last-sample timestamps,
    // say) could not be made without a red light: that change would be a correctness improvement
    // for the absolute values and a silent reordering of every consumer's top-k.
    sflow::FlowInfo bigQuiet = oneHopFlow(4'000, 40);
    sflow::FlowInfo smallQuiet = oneHopFlow(1'000, 10);
    sflow::FlowInfo bigBusy = oneHopFlow(4'000, 40);
    sflow::FlowInfo smallBusy = oneHopFlow(1'000, 10);

    ASSERT_TRUE(sflow::updateFlowRatesForInterval(bigQuiet, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(smallQuiet, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(bigBusy, 1.2487, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(smallBusy, 1.2487, MICE_FLOW_UNDER_THRESHOLD));

    EXPECT_GT(bigQuiet.estimatedFlowSendingRatePeriodically,
              smallQuiet.estimatedFlowSendingRatePeriodically);
    EXPECT_GT(bigBusy.estimatedFlowSendingRatePeriodically,
              smallBusy.estimatedFlowSendingRatePeriodically)
        << "a common divisor must not reorder two flows";

    // 4:1 in, 4:1 out, at both periods -- to a truncation unit.
    EXPECT_NEAR(static_cast<double>(bigQuiet.estimatedFlowSendingRatePeriodically) /
                    static_cast<double>(smallQuiet.estimatedFlowSendingRatePeriodically),
                4.0, 0.001);
    EXPECT_NEAR(static_cast<double>(bigBusy.estimatedFlowSendingRatePeriodically) /
                    static_cast<double>(smallBusy.estimatedFlowSendingRatePeriodically),
                4.0, 0.001);
}

TEST(FlowRateDenominator, ZeroIntervalLeavesTheFlowAlone)
{
    // Same refusal as the link path, and the same reason: a flow reading 0 is indistinguishable
    // from a flow that stopped, and this file has already paid once for a stale rate that looked
    // like a measurement. The counters must survive too -- unlike the link accumulator, which
    // its caller zeroes unconditionally, these bytes are still owed to the next interval.
    sflow::FlowInfo info = oneHopFlow(1'000, 10);
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(info, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    const uint64_t before = info.estimatedFlowSendingRatePeriodically;
    ASSERT_GT(before, 0u);

    info.agentFlowStats.begin()->second.ingressByteCountCurrent += 9'999;
    EXPECT_FALSE(sflow::updateFlowRatesForInterval(info, 0.0, MICE_FLOW_UNDER_THRESHOLD));

    EXPECT_EQ(info.estimatedFlowSendingRatePeriodically, before)
        << "a zero interval must not overwrite a real measurement";
    EXPECT_EQ(info.agentFlowStats.begin()->second.ingressByteCountPrevious,
              1'000u * kSamplingRate)
        << "and it must not drain the counters either -- those bytes are owed to the next pass";
}

TEST(FlowRateDenominator, NegativeIntervalLeavesTheFlowAlone)
{
    sflow::FlowInfo info = oneHopFlow(1'000, 10);
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(info, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    const uint64_t before = info.estimatedFlowSendingRatePeriodically;

    EXPECT_FALSE(sflow::updateFlowRatesForInterval(info, -0.5, MICE_FLOW_UNDER_THRESHOLD));
    EXPECT_EQ(info.estimatedFlowSendingRatePeriodically, before);
}

TEST(FlowRateDenominator, CountersAreDrainedSoTheNextIntervalStartsFromHere)
{
    // The numerator is a delta, so the divisor is only correct if the subtrahend advances with
    // it. A pass that computed the right rate and forgot to snapshot would report the whole
    // flow's lifetime bytes over one interval, every interval.
    sflow::FlowInfo info = oneHopFlow(1'000, 10);
    ASSERT_TRUE(sflow::updateFlowRatesForInterval(info, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    ASSERT_GT(info.estimatedFlowSendingRatePeriodically, 0u);

    ASSERT_TRUE(sflow::updateFlowRatesForInterval(info, 1.0, MICE_FLOW_UNDER_THRESHOLD));
    EXPECT_EQ(info.estimatedFlowSendingRatePeriodically, 0u)
        << "no new bytes in the second interval means no rate in the second interval";
    EXPECT_FALSE(info.isElephantFlowPeriodically);
}

// --- the wiring, which no arithmetic test can reach ----------------------------------------

namespace
{

/// Exposes one rate pass, same pattern as ConcurrentCollector in test_FlowTableConcurrency.cpp.
class RatePassCollector : public sflow::FlowLinkUsageCollector
{
  public:
    RatePassCollector(std::shared_ptr<TopologyAndFlowMonitor> monitor,
                      std::shared_ptr<EventBus> bus,
                      std::shared_ptr<ndtClassifier::Classifier> classifier)
        : sflow::FlowLinkUsageCollector(std::move(monitor),
                                        nullptr,
                                        std::move(bus),
                                        utils::DeploymentMode::MININET,
                                        std::move(classifier))
    {
    }

    using sflow::FlowLinkUsageCollector::runFlowRatePass;
};

std::unique_ptr<RatePassCollector>
makeRatePassCollector()
{
    auto bus = std::make_shared<EventBus>();
    auto monitor = std::make_shared<TopologyAndFlowMonitor>(std::make_shared<Graph>(),
                                                           std::make_shared<std::shared_mutex>(),
                                                           bus,
                                                           utils::DeploymentMode::MININET);
    return std::make_unique<RatePassCollector>(
        monitor, bus, std::make_shared<ndtClassifier::Classifier>());
}

}   // namespace

TEST(FlowRateDenominator, TheFlowDivisorIsMeasuredNotAssumed)
{
    // 🔴 THE TEST THIS SUITE EXISTS FOR. Every other assertion in this suite passes against a
    // fix that computes `bytes * 8 * rate / elapsedSeconds` and is then handed a hardcoded 1.0
    // by the loop -- which is exactly the state the kernel was in for the per-flow path, with a
    // fully tested divided link path one function away.
    //
    // It asserts the divisor against a clock the collector does not share, rather than against a
    // fixed band: if this laptop stalls mid-test both numbers grow together and the test stays
    // honest, while a constant 1.0 diverges from a 300 ms wait by twenty times the tolerance.
    auto collector = makeRatePassCollector();

    collector->runFlowRatePass();   // anchors the interval
    const auto opened = std::chrono::steady_clock::now();
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    collector->runFlowRatePass();   // measures it
    const double wallSeconds =
        std::chrono::duration<double>(std::chrono::steady_clock::now() - opened).count();

    const double divisor = collector->lastFlowRateDivisorSeconds();
    ASSERT_GT(divisor, 0.0) << "no per-flow divisor was recorded at all";
    EXPECT_NEAR(divisor, wallSeconds, 0.02 + wallSeconds * 0.10)
        << "the divisor must be the interval that actually elapsed (" << wallSeconds
        << " s), not a constant";
}

TEST(FlowRateDenominator, TheFlowDivisorStartsAtASentinelNotZero)
{
    auto collector = makeRatePassCollector();
    EXPECT_LT(collector->lastFlowRateDivisorSeconds(), 0.0)
        << "'no per-flow rate published yet' must not be readable as a legal divisor";
}

// ===== each sample is scaled by its own sampling rate, through the real ingest ================
// [Co-developed with claude code -- Adam]
//
// One flow, one link, one interval, samples taken at DIFFERENT rates -- the case the rate of the
// last sample could not get right. The datagrams are built the way test_FlowKeyFamilies.cpp builds
// them (Brocade flow samples in the two-record shape the MININET parser reads), with the one
// addition that the sampling rate is a parameter. Both published figures are read: the periodic
// one through runFlowRatePass and the `_in_the_last_sec` one through the sliding window.

namespace
{

constexpr uint32_t kIngestAgentIp = 0xC0A87B0B;   // 192.168.123.11
constexpr uint32_t kIngestInPort = 3;
constexpr uint32_t kIngestOutPort = 4;

void
pushWord(std::vector<char>& out, uint32_t hostOrder)
{
    const uint32_t net = htonl(hostOrder);
    const char* p = reinterpret_cast<const char*>(&net);
    out.insert(out.end(), p, p + 4);
}

void
pushBe16(std::vector<uint8_t>& out, uint16_t value)
{
    out.push_back(static_cast<uint8_t>(value >> 8));
    out.push_back(static_cast<uint8_t>(value & 0xFF));
}

/// Ethernet + IPv4 + UDP header + `payloadBytes` of zeros: a frame of 42 + payloadBytes bytes of
/// the one UDP flow 10.0.0.1:5001 -> 10.0.0.4:40997.
std::vector<uint8_t>
udpFrame(size_t payloadBytes)
{
    std::vector<uint8_t> frame(6, 0x02);   // destination MAC
    frame.insert(frame.end(), 6, 0x01);    // source MAC
    pushBe16(frame, 0x0800);
    frame.push_back(0x45);                 // version 4, ihl 5
    frame.push_back(0x00);
    pushBe16(frame, static_cast<uint16_t>(28 + payloadBytes));
    pushBe16(frame, 1);
    pushBe16(frame, 0);                    // not a fragment
    frame.push_back(64);                   // ttl
    frame.push_back(17);                   // UDP
    pushBe16(frame, 0);
    const uint32_t src = ::inet_addr("10.0.0.1");
    const uint32_t dst = ::inet_addr("10.0.0.4");
    const uint8_t* srcBytes = reinterpret_cast<const uint8_t*>(&src);
    const uint8_t* dstBytes = reinterpret_cast<const uint8_t*>(&dst);
    frame.insert(frame.end(), srcBytes, srcBytes + 4);
    frame.insert(frame.end(), dstBytes, dstBytes + 4);
    pushBe16(frame, 5001);
    pushBe16(frame, 40997);
    pushBe16(frame, static_cast<uint16_t>(8 + payloadBytes));
    pushBe16(frame, 0);
    frame.insert(frame.end(), payloadBytes, 0x00);
    return frame;
}

/// One sample as the ingest sees it: a frame of `frameLength` bytes (at least 42), sampled at
/// 1 in `rate`, taken on the ingress side or, with `ingressSide` false, on the egress side only.
/// Every sample names all three fields.
struct IngestSample
{
    uint32_t frameLength;
    uint32_t rate;
    bool ingressSide;
};

/// A one-sample Brocade datagram, in the layout appendBrocadeSample in test_FlowKeyFamilies.cpp
/// builds, with the sampling rate taken from the sample.
std::vector<char>
datagramOf(const IngestSample& sample)
{
    const std::vector<uint8_t> frame = udpFrame(sample.frameLength - 42);
    const uint32_t ingress = sample.ingressSide ? kIngestInPort : 0;
    const uint32_t egress = kIngestOutPort;
    const size_t paddedFrameBytes = ((frame.size() + 3) / 4) * 4;
    const auto rawRecordBytes = static_cast<uint32_t>(16 + paddedFrameBytes);
    const uint32_t bodyBytes = 8 * 4 + (2 + 4) * 4 + 2 * 4 + rawRecordBytes;

    std::vector<char> out;
    pushWord(out, 5);   // version
    pushWord(out, 1);   // address type: IPv4
    pushWord(out, kIngestAgentIp);
    pushWord(out, 1);        // sub-agent id
    pushWord(out, 1);        // datagram sequence
    pushWord(out, 125000);   // uptime
    pushWord(out, 1);        // one sample

    pushWord(out, 1);           // sample type: flow_sample
    pushWord(out, bodyBytes);   // sample length
    pushWord(out, 1);           // sample sequence
    pushWord(out, (2u << 24) | ingress);
    pushWord(out, sample.rate);
    pushWord(out, sample.rate);   // sample pool
    pushWord(out, 0);             // dropped
    pushWord(out, ingress);
    pushWord(out, egress);
    pushWord(out, 2);      // flow record count
    pushWord(out, 1001);   // record[0]: extended_switch
    pushWord(out, 16);
    for (int i = 0; i < 4; ++i)
    {
        pushWord(out, 0);
    }
    pushWord(out, 1);   // record[1]: raw packet header
    pushWord(out, rawRecordBytes);
    pushWord(out, 1);   // header protocol: Ethernet
    pushWord(out, static_cast<uint32_t>(frame.size()));
    pushWord(out, 0);   // stripped
    pushWord(out, static_cast<uint32_t>(frame.size()));
    for (size_t i = 0; i < frame.size(); i += 4)
    {
        uint32_t word = 0;
        for (size_t b = 0; b < 4; ++b)
        {
            word = (word << 8) | ((i + b < frame.size()) ? frame[i + b] : uint8_t(0));
        }
        pushWord(out, word);
    }
    return out;
}

/// What a sample list stands for on the wire, from the definition: each frame times its own rate.
struct WireTotals
{
    uint64_t bytes = 0;
    uint64_t packets = 0;
};

WireTotals
wireTotalsOf(const std::vector<IngestSample>& samples)
{
    WireTotals totals;
    for (const auto& sample : samples)
    {
        const uint64_t rate = (sample.rate > 0) ? sample.rate : 1;
        totals.bytes += uint64_t(sample.frameLength) * rate;
        totals.packets += rate;
    }
    return totals;
}

std::string
switchNode(uint64_t dpid)
{
    return R"({
      "vertex_type": 0,
      "mac": 0,
      "ip": ["192.168.123.)" + std::to_string(10 + dpid) + R"("],
      "dpid": )" + std::to_string(dpid) + R"(,
      "device_name": "s)" + std::to_string(dpid) + R"(",
      "nickname": "",
      "brand_name": "BMv2",
      "bridge_name": "s)" + std::to_string(dpid) + R"(",
      "device_layer": 1,
      "ecmp_groups": []
    })";
}

/// Exposes the protected loader, which is the production writer of the switch-kind index.
class LoadableMonitor : public TopologyAndFlowMonitor
{
  public:
    LoadableMonitor(std::shared_ptr<Graph> g,
                    std::shared_ptr<std::shared_mutex> m,
                    std::shared_ptr<EventBus> bus)
        : TopologyAndFlowMonitor(std::move(g), std::move(m), std::move(bus), utils::MININET)
    {
    }

    using TopologyAndFlowMonitor::loadStaticTopologyFromFile;
};

class IngestCollector : public sflow::FlowLinkUsageCollector
{
  public:
    IngestCollector(std::shared_ptr<TopologyAndFlowMonitor> monitor,
                    std::shared_ptr<EventBus> bus,
                    std::shared_ptr<ndtClassifier::Classifier> classifier)
        : sflow::FlowLinkUsageCollector(std::move(monitor),
                                        nullptr,
                                        std::move(bus),
                                        utils::DeploymentMode::MININET,
                                        std::move(classifier))
    {
    }

    using sflow::FlowLinkUsageCollector::calAvgFlowSendingRatesImmediately;
    using sflow::FlowLinkUsageCollector::handlePacket;
    using sflow::FlowLinkUsageCollector::runFlowRatePass;
};

/// A collector over an all-bmv2 one-switch topology, so lookupOfport is the identity and a
/// sample's ports survive into the flow's per-agent key (with the ports mapped to 0 there is no
/// ingress side left to credit). The topology file is a temporary one.
class IngestRig
{
  public:
    IngestRig()
    {
        static const bool loggerReady = []
        {
            LogConfig cfg;
            cfg.level = spdlog::level::off;
            Logger::init(cfg);
            return true;
        }();
        (void)loggerReady;

        const auto topoPath = std::filesystem::temp_directory_path() /
                              ("ndt_rate_ingest_" + std::to_string(::getpid()) + ".json");
        {
            std::ofstream ofs(topoPath);
            ofs << "{\n  \"nodes\": [\n" << switchNode(1) << "\n  ],\n  \"edges\": []\n}\n";
        }
        auto graph = std::make_shared<Graph>();
        auto bus = std::make_shared<EventBus>();
        auto monitor = std::make_shared<LoadableMonitor>(
            graph, std::make_shared<std::shared_mutex>(), bus);
        monitor->loadStaticTopologyFromFile(topoPath.string());
        std::error_code ec;
        std::filesystem::remove(topoPath, ec);
        collector = std::make_unique<IngestCollector>(
            monitor, bus, std::make_shared<ndtClassifier::Classifier>());
    }

    void feed(const IngestSample& sample)
    {
        std::vector<char> datagram = datagramOf(sample);
        collector->handlePacket(datagram.data(), datagram.size());
    }

    void feedAll(const std::vector<IngestSample>& samples)
    {
        for (const auto& sample : samples)
        {
            feed(sample);
        }
    }

    /// The one flow the datagrams carry.
    sflow::FlowInfo theFlow() const
    {
        const auto table = collector->getFlowInfoTable();
        EXPECT_EQ(table.size(), 1u);
        return table.empty() ? sflow::FlowInfo{} : table.begin()->second;
    }

    /// Both figures a flow publishes, after one pass of each rate loop, against the wire totals.
    /// All samples are on one side. The flow's hop is keyed by the port of that side, which is
    /// what shows which branch of the ingest took them: the ingress side is keyed by the input
    /// port and credits the ingress counters, the egress-only side by the output port and the
    /// egress counters.
    void expectBothFigures(const std::vector<IngestSample>& samples)
    {
        ASSERT_FALSE(samples.empty());
        const bool ingress = samples.front().ingressSide;
        const WireTotals wire = wireTotalsOf(samples);
        feedAll(samples);

        const sflow::FlowInfo banked = theFlow();
        ASSERT_EQ(banked.agentFlowStats.size(), 1u);
        const auto& [hopKey, hopStats] = *banked.agentFlowStats.begin();
        EXPECT_EQ(hopKey.interfacePort, ingress ? kIngestInPort : kIngestOutPort)
            << "the flow's hop is keyed by the port of the side the samples were taken on";
        EXPECT_EQ(ingress ? hopStats.ingressByteCountCurrent : hopStats.egressByteCountCurrent,
                  wire.bytes);
        EXPECT_EQ(ingress ? hopStats.ingresspacketCountCurrent : hopStats.egresspacketCountCurrent,
                  wire.packets);
        EXPECT_EQ(ingress ? hopStats.egressByteCountCurrent : hopStats.ingressByteCountCurrent, 0u)
            << "nothing may be banked on the other side";

        // `_in_the_last_sec`: the sliding window, summed over the one hop (no division).
        collector->calAvgFlowSendingRatesImmediately();
        const sflow::FlowInfo immediate = theFlow();
        EXPECT_EQ(immediate.estimatedFlowSendingRateImmediately, wire.bytes * 8)
            << "the window must hold each sample's frame length times that sample's own rate";
        EXPECT_EQ(immediate.estimatedPacketSendingRateImmediately, wire.packets)
            << "the window must hold each sample's own rate as its packets";

        // The periodic figure: the same wire totals over the interval the pass measured.
        collector->runFlowRatePass();
        const double interval = collector->lastFlowRateDivisorSeconds();
        ASSERT_GT(interval, 0.0);
        const sflow::FlowInfo periodic = theFlow();
        EXPECT_EQ(periodic.estimatedFlowSendingRatePeriodically,
                  static_cast<uint64_t>(static_cast<double>(wire.bytes) * 8.0 / interval))
            << "bit rate over " << interval << " s";
        EXPECT_EQ(periodic.estimatedPacketSendingRatePeriodically,
                  static_cast<uint64_t>(static_cast<double>(wire.packets) / interval))
            << "packet rate over " << interval << " s";
    }

    std::unique_ptr<IngestCollector> collector;
};

}   // namespace

TEST(FlowRateDenominator, FlowIngestScalesEachSampleByItsOwnRateLowThenHigh)
{
    // LOAD-BEARING. One link reports the flow once at rate 1 and then once at rate 256. The rate
    // of the last sample times everything banked read this as 300 B x 256 = 76 800 B and
    // 2 x 256 = 512 packets; the wire carried 100 + 200 x 256 = 51 300 B and 1 + 256 = 257
    // packets. The second sample takes the existing-flow branch of the ingest.
    IngestRig rig;
    rig.expectBothFigures({{100, 1, true}, {200, 256, true}});
}

TEST(FlowRateDenominator, FlowIngestScalesEachSampleByItsOwnRateHighThenLow)
{
    // The other order, which the first test cannot stand in for: the rate of the last sample is
    // now 1, so the old figure was 300 B x 1 = 300 B, 2 packets -- 171 times too small. The
    // first sample, at rate 256, takes the new-flow branch of the ingest.
    IngestRig rig;
    rig.expectBothFigures({{200, 256, true}, {100, 1, true}});
}

TEST(FlowRateDenominator, FlowIngestAtOneConstantRateIsWhatItWasBefore)
{
    // One rate throughout: every figure is frame lengths x 8 x 256 and packets x 256, the same
    // as when the rate loop multiplied. Passes before the change and after it; it is here so
    // that the change cannot move a constant-rate flow.
    IngestRig rig;
    rig.expectBothFigures({{100, 256, true}, {150, 256, true}, {200, 256, true}});
}

TEST(FlowRateDenominator, FlowIngestCountsARateOfZeroAsOne)
{
    // A datagram whose sampling rate field is 0 is worth one frame each, as it was.
    IngestRig rig;
    rig.expectBothFigures({{100, 0, true}, {200, 0, true}});
}

TEST(FlowRateDenominator, FlowIngestScalesAnEgressOnlySampleToo)
{
    // The egress-only shape (no input port) banks into the egress counters; the same scaling
    // has to hold there. The first sample, at 256, is the new-flow branch; the second, at 1,
    // and the third, at 256 again, are the existing-flow branch -- and only the third can
    // tell a scaled credit from an unscaled one there, because at rate 1 the two are equal.
    IngestRig rig;
    rig.expectBothFigures({{200, 256, false}, {100, 1, false}, {300, 256, false}});
}

TEST(FlowRateDenominator, FlowIngestKeepsAProductOfTwoToThe32AndMore)
{
    // 1500 bytes at 1 in 4 000 000 stand for 6e9 bytes per sample, past what 32 bits hold. The
    // second sample takes the existing-flow branch, so the counter itself is past 2^33 as well.
    IngestRig rig;
    rig.expectBothFigures({{1500, 4'000'000, true}, {1500, 4'000'000, true}});
}

TEST(FlowRateDenominator, TheWindowExpiresBytesAndPacketsTogether)
{
    // The sliding window keeps the scaled bytes and the scaled packets of each sample and drops
    // both when the sample expires. Header only: one sample is stamped 5 s ago, so the push that
    // adds it also expires it.
    const int64_t now = utils::getCurrentTimeMillisSteadyClock();
    sflow::AutoRefreshQueue window;
    window.push({100 * 256, 256, now - 5'000});
    window.push({200 * 256, 256, now});
    EXPECT_EQ(window.size(), 1u);
    const sflow::WindowSums sums = window.sums();
    EXPECT_EQ(sums.scaledBytes, 200u * 256) << "the expired sample's bytes must leave the sum";
    EXPECT_EQ(sums.scaledPackets, 256u) << "and its packets must leave the packet sum";
}

TEST(FlowRateDenominator, TheWindowEdgeSampleIsInBothSumsOrNeither)
{
    // A sample exactly one window old is still in (the window drops what is MORE than its
    // interval old), and one millisecond later it is gone -- from both sums at once. Read at one
    // instant through the seam sumsAt(), because with the real clock the edge cannot be hit.
    const int64_t stamp = utils::getCurrentTimeMillisSteadyClock();
    sflow::AutoRefreshQueue window;
    window.push({100 * 256, 256, stamp});

    const sflow::WindowSums atTheEdge = window.sumsAt(stamp + TIME_UNIT_INTERVAL);
    EXPECT_EQ(atTheEdge.scaledBytes, 100u * 256);
    EXPECT_EQ(atTheEdge.scaledPackets, 256u);

    const sflow::WindowSums pastIt = window.sumsAt(stamp + TIME_UNIT_INTERVAL + 1);
    EXPECT_EQ(pastIt.scaledBytes, 0u);
    EXPECT_EQ(pastIt.scaledPackets, 0u);
}

}   // namespace
