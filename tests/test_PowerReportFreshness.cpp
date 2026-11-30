/**
 * /ndt/get_power_report under Mininet, against the switches' state at the moment of the request.
 *
 * [Co-developed with claude code -- Adam]
 *
 * The report was served from a copy the status worker stores once a round, a round starting
 * about 10 s after the previous one ends, and the worker's first round runs the moment the power
 * manager starts. At that moment the twin has seen no switch up: the topology file is loaded with
 * every switch down, and the first control-plane poll lands some tens of milliseconds later. So
 * for up to 10 s after the kernel started every switch read 0 mW -- the figure the API reference
 * reserves for a switch that is not reachable -- and a `ndt up` that finished inside that window
 * handed the user a report of zeros for a fabric it had just called up. The same copy also lagged
 * every power change made through the API, in both directions.
 *
 * What these tests pin, all through getPowerReport(), the call the endpoint makes, in MININET mode:
 *
 *   1. a request made before the status worker has run reports every switch that is up with its
 *      synthetic figure -- not an empty list, and not 0
 *   2. a switch that comes up after the worker's round is not 0 at the next request
 *   3. a switch powered off after the worker's round reads 0 at once
 *   4. every entry carries `power_path`, the switch's own, on both of the entry's exits (up, down)
 *   5. a host vertex gets no entry
 *   6. a switch the stored round does not have still gets its entry
 *
 * and one about the mode the change leaves alone:
 *
 *   7. in TESTBED mode, where each figure is read from the device, getPowerReport() serves the
 *      status worker's stored round exactly as it was stored -- a stored 0 for a switch that is
 *      up now, and a stored figure for a switch that is down now, included
 *
 * Tests 2, 3 and 6 start the manager's real workers, so that the round is the one the status
 * worker stores, and stop them again. The status worker stores its first round within
 * milliseconds of start(); the liveness worker's first tick is a second after start(), and every
 * test stops before it, so no `ovs-vsctl` is run. Test 3 has its switches up while the workers
 * run, so the flow-table worker also asks each of them for its table: a `curl` to localhost per
 * switch, which is refused when nothing listens there (and stop() ends it when something does).
 */

#include <chrono>
#include <cstdint>
#include <memory>
#include <optional>
#include <shared_mutex>
#include <string>
#include <thread>
#include <vector>

#include <gtest/gtest.h>
#include <boost/graph/adjacency_list.hpp>
#include <nlohmann/json.hpp>

#include "common_types/GraphTypes.hpp"
#include "event_system/EventBus.hpp"
#include "ndt_core/collection/Classifier.hpp"
#include "ndt_core/collection/TopologyAndFlowMonitor.hpp"
#include "ndt_core/power_management/DeviceConfigurationAndPowerManager.hpp"
#include "utils/Logger.hpp"
#include "utils/Utils.hpp"

namespace
{

using namespace std::chrono_literals;

/// Same seam as PowerProbe in test_SyntheticPower.cpp and ReportProbe in
/// test_CpuReportNoIpSwitch.cpp: re-exports what the assertions compare against.
class PowerReportProbe : public DeviceConfigurationAndPowerManager
{
  public:
    using DeviceConfigurationAndPowerManager::DeviceConfigurationAndPowerManager;
    using DeviceConfigurationAndPowerManager::syntheticPowerMilliwattsFor;
};

/// For test 7: stands in the stored round (a TESTBED round reads the devices over SSH and SNMP,
/// which no test can let the worker do), and answers every device read with nothing, so a change
/// that answered TESTBED at the request would dial no one from a unit test.
class TestbedRoundProbe : public DeviceConfigurationAndPowerManager
{
  public:
    using DeviceConfigurationAndPowerManager::DeviceConfigurationAndPowerManager;
    nlohmann::json round = nlohmann::json::array();

  protected:
    nlohmann::json storedPowerRound() const override { return round; }
    std::string readFromDevice(const std::string&) override { return ""; }
    std::string readFromDeviceArgv(const std::vector<std::string>&) override { return ""; }
    std::string readPowerOverSsh(const std::string&, const std::string&) override { return ""; }
};

/// The four switches of the P4 `basic` pod topology. Their synthetic figures are 92465, 98110,
/// 49053 and 73978 mW.
const std::vector<uint64_t> kDpids = {1, 2, 3, 4};

/// What every switch in these fixtures carries as its `power_path`.
const std::string kPowerPath = "synthetic";

/// Under the liveness worker's first tick (one second after start()), so a test that waits this
/// long and then stops has not let that worker ask `ovs-vsctl` anything.
constexpr auto kFirstRoundWait = 900ms;

/// The entry the report gives @p dpid, or nullopt when the report has none.
std::optional<nlohmann::json>
entryFor(const nlohmann::json& report, uint64_t dpid)
{
    if (!report.is_array())
    {
        return std::nullopt;
    }
    for (const auto& entry : report)
    {
        if (entry.is_object() && entry.contains("dpid") &&
            entry.at("dpid").get<uint64_t>() == dpid)
        {
            return entry;
        }
    }
    return std::nullopt;
}

/// The figure the report gives @p dpid, or nullopt when the report has no entry for it.
std::optional<std::int64_t>
figureFor(const nlohmann::json& report, uint64_t dpid)
{
    const auto entry = entryFor(report, dpid);
    if (!entry)
    {
        return std::nullopt;
    }
    return entry->at("power_consumed").get<std::int64_t>();
}

std::int64_t
syntheticFigureOf(uint64_t dpid)
{
    return static_cast<std::int64_t>(PowerReportProbe::syntheticPowerMilliwattsFor(dpid));
}

} // namespace

class PowerReportFreshnessTest : public ::testing::Test
{
  protected:
    static void SetUpTestSuite()
    {
        // The workers log on every path these tests drive, and Logger::instance() is null until
        // init runs. Level off, so a green run stays quiet.
        LogConfig cfg;
        cfg.level = spdlog::level::off;
        Logger::init(cfg);
    }

    void SetUp() override
    {
        m_graph = std::make_shared<Graph>();
        m_mutex = std::make_shared<std::shared_mutex>();
        m_bus = std::make_shared<EventBus>();
    }

    void TearDown() override
    {
        if (m_manager)
        {
            m_manager->stop();
        }
    }

    /// Builds the monitor and the manager in MININET mode. Nothing here starts a thread. The
    /// monitor is never started: the tests write the switches' state themselves, as the
    /// control-plane poll and the liveness worker would.
    void build()
    {
        const auto mode = utils::DeploymentMode::MININET;
        m_monitor = std::make_shared<TopologyAndFlowMonitor>(m_graph, m_mutex, m_bus, mode);
        // A real classifier, not nullptr: test 3 starts the flow-table worker with switches up,
        // and should anything answer its request, the reply is handed to the classifier.
        m_manager = std::make_unique<PowerReportProbe>(
            m_monitor, mode, "localhost", std::make_shared<ndtClassifier::Classifier>());
    }

    /// One switch, with a management address.
    Graph::vertex_descriptor addSwitch(uint64_t dpid, bool up)
    {
        const auto v = boost::add_vertex(*m_graph);
        (*m_graph)[v].vertexType = VertexType::SWITCH;
        (*m_graph)[v].dpid = dpid;
        (*m_graph)[v].isUp = up;
        (*m_graph)[v].powerPath = kPowerPath;
        (*m_graph)[v].ip.push_back(
            utils::ipStringToUint32("192.168.123." + std::to_string(10 + dpid)));
        return v;
    }

    /// One switch per entry of kDpids, all @p up or all down.
    void addSwitches(bool up)
    {
        for (uint64_t dpid : kDpids)
        {
            m_switches.push_back(addSwitch(dpid, up));
        }
    }

    /// Starts the manager, waits until the status worker has stored its first round, and stops
    /// it again. The CPU report is what is watched: the worker stores it in the same locked step
    /// as the power report, and its getter returns the stored copy as it is.
    void letTheStatusWorkerRunOnce()
    {
        m_manager->start();
        const auto deadline = std::chrono::steady_clock::now() + kFirstRoundWait;
        bool stored = false;
        while (std::chrono::steady_clock::now() < deadline)
        {
            if (m_manager->getCpuUtilization().size() == kDpids.size())
            {
                stored = true;
                break;
            }
            std::this_thread::sleep_for(2ms);
        }
        m_manager->stop();
        ASSERT_TRUE(stored) << "the status worker stored no round within "
                            << std::chrono::duration_cast<std::chrono::milliseconds>(
                                   kFirstRoundWait)
                                   .count()
                            << " ms of start(); this test cannot say anything about the report";
    }

    std::shared_ptr<Graph> m_graph;
    std::shared_ptr<std::shared_mutex> m_mutex;
    std::shared_ptr<EventBus> m_bus;
    std::shared_ptr<TopologyAndFlowMonitor> m_monitor;
    std::unique_ptr<PowerReportProbe> m_manager;
    std::vector<Graph::vertex_descriptor> m_switches;
};

// 1. The window between the kernel starting and the status worker's first round. The switches
//    are already up (the fabric was built first), and a client asks at once.
TEST_F(PowerReportFreshnessTest, ARequestBeforeTheFirstStatusRoundReportsEveryUpSwitch)
{
    addSwitches(/*up=*/true);
    build();

    const nlohmann::json report = m_manager->getPowerReport();

    ASSERT_EQ(report.size(), kDpids.size())
        << "four switches are up and the report has an entry for " << report.size()
        << " of them: " << report.dump();
    for (uint64_t dpid : kDpids)
    {
        const auto mW = figureFor(report, dpid);
        ASSERT_TRUE(mW.has_value()) << "no entry for dpid " << dpid << " in " << report.dump();
        const std::int64_t expected = syntheticFigureOf(dpid);
        EXPECT_EQ(*mW, expected) << "dpid " << dpid << " is up";
    }
}

// 2. What a clean bring-up actually does: the status worker's first round sees every switch
//    down, the switches come up a moment later, and the next round is about 10 s away.
TEST_F(PowerReportFreshnessTest, ASwitchThatComesUpAfterARoundIsNotZeroAtTheNextRequest)
{
    addSwitches(/*up=*/false);
    build();
    ASSERT_NO_FATAL_FAILURE(letTheStatusWorkerRunOnce());

    for (const auto v : m_switches)
    {
        m_monitor->setVertexUp(v);
    }
    const nlohmann::json report = m_manager->getPowerReport();

    ASSERT_EQ(report.size(), kDpids.size()) << report.dump();
    for (uint64_t dpid : kDpids)
    {
        const auto mW = figureFor(report, dpid);
        ASSERT_TRUE(mW.has_value()) << "no entry for dpid " << dpid << " in " << report.dump();
        const std::int64_t expected = syntheticFigureOf(dpid);
        EXPECT_EQ(*mW, expected) << "dpid " << dpid << " is up and read " << *mW
                                 << " mW; 0 is the figure for a switch that is not reachable";
    }
}

// 3. The other direction: a round read every switch while it was up, then one is powered off
//    through the API. Its figure must be 0 now, not at the next round.
TEST_F(PowerReportFreshnessTest, ASwitchPoweredOffAfterARoundReadsZeroAtOnce)
{
    addSwitches(/*up=*/true);
    build();
    ASSERT_NO_FATAL_FAILURE(letTheStatusWorkerRunOnce());

    // dpid 2. setVertexPoweredOffByCommand is what both Mininet power strategies call once a
    // power-off is confirmed.
    m_monitor->setVertexPoweredOffByCommand(m_switches[1]);
    const nlohmann::json report = m_manager->getPowerReport();

    ASSERT_EQ(report.size(), kDpids.size()) << report.dump();
    for (std::size_t i = 0; i < kDpids.size(); ++i)
    {
        const uint64_t dpid = kDpids[i];
        const auto mW = figureFor(report, dpid);
        ASSERT_TRUE(mW.has_value()) << "no entry for dpid " << dpid << " in " << report.dump();
        const std::int64_t expected = (i == 1) ? 0 : syntheticFigureOf(dpid);
        EXPECT_EQ(*mW, expected) << "dpid " << dpid
                                 << ((i == 1) ? " was powered off" : " is still up");
    }
}

// 4. `power_path` says which path this build has for the switch's brand (API reference section
//    6). An entry served at the request must carry it as the stored round's entries do, on the
//    up exit and on the down exit alike.
TEST_F(PowerReportFreshnessTest, EveryEntryCarriesTheSwitchsPowerPath)
{
    addSwitches(/*up=*/true);
    build();
    m_monitor->setVertexDown(m_switches[2]); // dpid 3

    const nlohmann::json report = m_manager->getPowerReport();

    ASSERT_EQ(report.size(), kDpids.size()) << report.dump();
    for (uint64_t dpid : kDpids)
    {
        const auto entry = entryFor(report, dpid);
        ASSERT_TRUE(entry.has_value()) << "no entry for dpid " << dpid << " in " << report.dump();
        ASSERT_TRUE(entry->contains("power_path"))
            << "the entry for dpid " << dpid << " has no power_path: " << entry->dump();
        EXPECT_EQ(entry->at("power_path").get<std::string>(), kPowerPath)
            << "dpid " << dpid;
    }
}

// 5. Hosts are vertices of the same graph. The report is about switches; a host has no figure.
TEST_F(PowerReportFreshnessTest, AHostVertexGetsNoEntry)
{
    addSwitches(/*up=*/true);
    const auto host = boost::add_vertex(*m_graph);
    (*m_graph)[host].vertexType = VertexType::HOST;
    (*m_graph)[host].dpid = 0; // how the loader marks a vertex that is not a switch
    (*m_graph)[host].isUp = true;
    (*m_graph)[host].ip.push_back(utils::ipStringToUint32("10.0.0.1"));
    build();

    const nlohmann::json report = m_manager->getPowerReport();

    EXPECT_EQ(report.size(), kDpids.size())
        << "four switches and one host, and the report has " << report.size()
        << " entries: " << report.dump();
    EXPECT_FALSE(entryFor(report, 0).has_value()) << "the host got an entry: " << report.dump();
    for (uint64_t dpid : kDpids)
    {
        EXPECT_TRUE(entryFor(report, dpid).has_value())
            << "no entry for dpid " << dpid << " in " << report.dump();
    }
}

// 6. A switch the status worker's round never saw -- here one added to the graph after the round,
//    as a switch the round could not reach would be -- is still a switch of the fabric.
TEST_F(PowerReportFreshnessTest, ASwitchMissingFromTheStoredRoundStillGetsItsEntry)
{
    addSwitches(/*up=*/false);
    build();
    ASSERT_NO_FATAL_FAILURE(letTheStatusWorkerRunOnce());

    constexpr uint64_t kLateDpid = 5; // synthetic figure 68618 mW
    addSwitch(kLateDpid, /*up=*/true);
    const nlohmann::json report = m_manager->getPowerReport();

    const auto mW = figureFor(report, kLateDpid);
    ASSERT_TRUE(mW.has_value()) << "no entry for dpid " << kLateDpid << " in " << report.dump();
    const std::int64_t expected = syntheticFigureOf(kLateDpid);
    EXPECT_EQ(*mW, expected) << "dpid " << kLateDpid << " is up";
    for (uint64_t dpid : kDpids)
    {
        const auto down = figureFor(report, dpid);
        ASSERT_TRUE(down.has_value()) << "no entry for dpid " << dpid << " in " << report.dump();
        EXPECT_EQ(*down, 0) << "dpid " << dpid << " is down";
    }
}

// 7. TESTBED is left as it was: the figures are the last round's device reads, served as stored.
//    A switch that is up now with a stored 0 keeps the 0 (a read whose reply did not parse), and
//    one that is down now keeps the figure it was read at.
TEST_F(PowerReportFreshnessTest, TestbedServesTheStoredRoundAsItIs)
{
    addSwitches(/*up=*/true);
    const auto mode = utils::DeploymentMode::TESTBED;
    auto monitor = std::make_shared<TopologyAndFlowMonitor>(m_graph, m_mutex, m_bus, mode);
    monitor->setVertexDown(m_switches[2]); // dpid 3
    TestbedRoundProbe manager(
        monitor, mode, "localhost", std::make_shared<ndtClassifier::Classifier>());

    // dpid 1 read while up; dpid 2 up, its read produced 0; dpid 3 read while up, down now;
    // dpid 4 a switch nobody manages.
    manager.round.push_back(nlohmann::json{
        {"dpid", uint64_t{1}}, {"power_consumed", std::int64_t{61234}}, {"power_path", "ssh"}});
    manager.round.push_back(nlohmann::json{
        {"dpid", uint64_t{2}}, {"power_consumed", std::int64_t{0}}, {"power_path", "ssh"}});
    manager.round.push_back(nlohmann::json{
        {"dpid", uint64_t{3}}, {"power_consumed", std::int64_t{57000}}, {"power_path", "ssh"}});
    manager.round.push_back(nlohmann::json{
        {"dpid", uint64_t{4}}, {"power_consumed", std::int64_t{-1}}, {"power_path", "none"}});

    const nlohmann::json report = manager.getPowerReport();

    EXPECT_EQ(report, manager.round) << "served:  " << report.dump() << "\n"
                                     << "stored:  " << manager.round.dump();
}
