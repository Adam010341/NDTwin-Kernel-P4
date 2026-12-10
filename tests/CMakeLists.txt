# tests/CMakeLists.txt
add_executable(
  test_routing_strategy
  test_LoggerEnvironment.cpp
  # [Co-developed with claude code -- Adam] `--logfile` was documented as taking a
  # path and was in fact a boolean, so the named file stayed 0 bytes and stderr said nothing.
  # Next to test_LoggerEnvironment.cpp because they are the two halves of the same object: that
  # one owns "a logger exists", this one owns "it logs where it was told to".
  test_LoggerCliArgs.cpp
  test_RoutingStrategies.cpp
  test_EstimatedRates.cpp
  test_RateDenominator.cpp
  test_LeftBandwidthCapacity.cpp
  test_FlowPathRecomputeInterval.cpp
  test_SwitchKindDispatch.cpp
  test_SFlowParsing.cpp
  test_GoldenFixture.cpp
  test_SFlowEmitterRoundtrip.cpp
  # [Co-developed with claude code -- Adam] The three FlowKey families, the
  # ihl-derived L4 offset, and which of the two byte banks a sample lands in. Next to the two
  # suites above because it is the same subject read from the other end -- those pin the datagram
  # layout the parser requires, this pins what the parser makes of the frame inside it.
  test_FlowKeyFamilies.cpp
  test_ClassifierDropRule.cpp
  test_EventBus.cpp
  test_P4FlowStatsToClassifier.cpp
  test_OvsLiveness.cpp
  test_SyntheticPower.cpp
  # [Co-developed with claude code -- Adam] F-1: the CPU/memory/temperature figures MININET mode
  # used to invent. Next to test_SyntheticPower.cpp because they are the same question about the
  # other three endpoints, and the answers deliberately differ -- power keeps a plausible
  # synthetic value because the Energy-Saving App acts on it; these three do not, because nothing
  # acts on them and a displayed wrong number is a claim.
  test_SimulatedDeviceMetrics.cpp
  # [Co-developed with claude code -- Adam] Under Mininet, /ndt/get_power_report read 0 mW for
  # every switch for up to 10 s after the kernel started, and lagged power changes as long. Next
  # to test_SyntheticPower.cpp: that one owns the figure, this one owns when it is served.
  test_PowerReportFreshness.cpp
  test_KeyedFailureLog.cpp
  test_IpToString.cpp
  test_FlowDispatcher.cpp
  test_DispatchOutcomeLog.cpp
  test_PendingEntryFilter.cpp
  test_Controller.cpp
  test_ParamParsing.cpp
  # [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md B-2b/B-4: the shell-free executor.
  test_ExecArgv.cpp
  test_SimulationRequestValidation.cpp
  test_OvsPowerStrategy.cpp
  test_P4PowerStrategy.cpp
  test_P4Liveness.cpp
  test_RelayResponse.cpp
  test_RequestDeadlines.cpp
  test_FlowTableCacheOptionalFields.cpp
  # [Co-developed with claude code -- Adam] CIDR destinations (accepted on the P4 proxy's
  # Ryu-compatible path since 2026-10-23): the table cache's row lookup and the pre-queue check.
  test_FlowTableCacheCidr.cpp
  test_ReverseEdgeLookup.cpp
  test_LastHopAttribution.cpp
  test_AllDestinationPaths.cpp
  test_HttpSessionRouting.cpp
  test_LLMResponseParsing.cpp
  test_LockManager.cpp
  test_LockLeaseExpiry.cpp
  test_LockOwnership.cpp
  test_ClassifierActionForms.cpp
  test_FlowStatsTimeout.cpp
  test_StaleTableCarryForward.cpp
  test_FlowTableConcurrency.cpp
  test_TopKFlowInfoLocking.cpp
  # FIXED-ISSUES B-x, flow liveness. [Co-developed with claude code -- Adam]
  test_FlowLiveness.cpp
  test_FlowBatchPartition.cpp
  test_TopologyAndFlowMonitor.cpp
  test_TopologyAndFlowMonitor_mininet.cpp
  test_TopologyPollRound.cpp
  test_AdministrativeDisable.cpp
  test_AdminDisableConsumers.cpp
  test_OptimisticTopologyReporting.cpp
  test_ApiKeyNotLogged.cpp
  test_IntentTaskOutcomes.cpp
  test_HttpSessionStatusCodes.cpp
  # [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md F-13.
  test_GroupMeterExistence.cpp
  test_HistoricalLogging.cpp
  test_CommandFailure.cpp
  test_TopologyUrlAndPathJson.cpp
  test_SmartPlugFields.cpp
  test_PathNodeParsing.cpp
  test_ApplicationManager.cpp
  # [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md B-5: the kernel aborted on its own
  # shutdown path -- a joinable std::thread destroyed by ~DeviceConfigurationAndPowerManager.
  # Death tests: the failure is process death, so it cannot be asserted from inside the process.
  test_PowerManagerShutdown.cpp
  # [Co-developed with claude code -- Adam] The startup race that left bmv2 liveness off for
  # the whole process lifetime. Asserts the ordering, not the outcome -- see the file header.
  test_DataPlaneKindOrdering.cpp
  # [Co-developed with claude code -- Adam] The sFlow drop counters were
  # reachable from none of the 105 JSON keys the kernel serves. Gate for the health verdict.
  test_TelemetryHealth.cpp
  # [Co-developed with claude code -- Adam] the listening sockets were inherited by
  # the sh/curl children popen() forks, so :8000 and :6343 outlived the kernel by ~2 s and the
  # restart inside that window blamed a second kernel that did not exist.
  test_CloseOnExecSockets.cpp
  # [Co-developed with claude code -- Adam] the topology poll overwrote a
  # commanded power-off and the resurrection was permanent. Both directions -- see the header.
  test_PollDoesNotResurrect.cpp
  # [Co-developed with claude code -- Adam] a host edge naming a dpid no switch
  # has was dropped with one WARN (40 edges in, 39 served), and src_interface 0 / 999999 passed
  # with no range check. Both are now load-time refusals -- see the file header for why the host
  # side of a host edge must keep its documented port 0.
  test_TopologyInputValidation.cpp
  # [Co-developed with claude code -- Adam] a connection refused in 6 ms was reported
  # as a 30-second timeout. Real loopback sockets -- the classification lives in curl's exit code,
  # so a fake would have to invent the very thing under test. ~2 s for the one case that waits.
  test_RefusedIsNotTimeout.cpp
  # [Co-developed with claude code -- Adam] "said it would stop, hasn't". Both
  # workers read their stop flag only between rounds, so a stop waited out one curl per switch
  # (81.09 s measured) or per topology endpoint. Timed against a listener that never answers.
  test_KernelStopIsBounded.cpp
  # [Co-developed with claude code -- Adam] The sFlow collector's stop(): a lost wakeup in its
  # worker queue, a destination-path fetch and periodic sleeps nothing could end, and a shutdown
  # drain outside the worker's try/catch. Ephemeral ports only.
  test_CollectorStopsPromptly.cpp
  # [Co-developed with claude code -- Adam] 2026-09-03:
  # `is_up` answered two questions at once, so a commanded-off switch and a crashed one were the
  # same shape. Split into admin_state + reachable, is_up kept as a deprecated alias.
  test_IsUpSplit.cpp
  # [Co-developed with claude code -- Adam] a SWITCH vertex with an empty `ip` made
  # the status worker's four reports call `front()` on an empty vector -- SIGSEGV on that thread,
  # which ends the kernel. Includes the reachability evidence (updateSwitches invents no vertex),
  # so the day that stops being true, this suite says so. One death test; forks once.
  test_CpuReportNoIpSwitch.cpp
  # [Co-developed with claude code -- Adam] FIXED-ISSUES C-4: B-1's phantom filter covered the
  # read path on both planes but only ever had a confirmation signal on one. Ryu answers 200
  # before any switch has seen the FLOW_MOD, so the OVS half stamped a token on an entry nothing
  # had observed and served it 0.257 s after the POST. Next to test_PendingEntryFilter.cpp in
  # spirit -- that one owns the rule, this one owns what the two planes are allowed to confirm.
  test_PhantomFilterCoversOvs.cpp

  # [Co-developed with claude code -- Adam] One POST
  # /ndt/modify_nickname rewrote all 3998 lines of a topology file the repository tracks
  # (2026-09-04); a first fix got that down to one line, and one line still moved the file's sha256,
  # so `ndt status --check` still reported the kernel's own write as "the topology file has
  # been edited" (measured live 2026-09-05). The final fix stops the kernel writing model files at all
  # and keeps the operator's names in an overlay outside setting/. This owns both halves: the
  # model file is byte-identical after a rename, for every shipped topology, and the name
  # comes back on the next load. Renamed from test_NicknameDoesNotRewriteTheFile.cpp, whose
  # subject -- how tidily the model file is rewritten -- no longer exists.
  test_NicknameOverlay.cpp

  # [Co-developed with claude code -- Adam] the seven `ip[0]` sites the earlier `ip.front()` fix's own
  # grep found and left alone. `operator[]` is not a milder `front()` -- both are
  # `*(_M_start + n)`, and a default-constructed std::vector has _M_start == nullptr. Five of the
  # seven read a HOST, and the load-time gate that keeps `ip` non-empty covers SWITCH vertices
  # only. Seven contained death tests, one per site, because on an ordinary build the unfixed code
  # produces no red line -- it takes the binary down mid-suite with no verdict for anything.
  test_AddresslessNodeReplies.cpp

  # [Co-developed with claude code -- Adam] the eighth `ip[0]`, which the `ip.front()` fix's
  # inventory (sixteen) and the `ip[0]` rescan-and-fix (seven more) both walked past -- updateHosts
  # indexes the attachment switch's address list to key the reverse edge. SWITCH-class, so the
  # load-time gate does cover it and no production route was found; pinned anyway, because that
  # gate is one `if` in another subsystem and is younger than the call sites leaning on it. One
  # contained death test plus five in-process tests, which are about WHICH parts of a hosts entry
  # a guard is allowed to cost: only the reverse edge is keyed by the missing address.
  test_AddresslessAttachmentSwitch.cpp

  # [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md B-6, the follow-up: where a netem
  # may be attached so that cutting a link does not silently replace TCLink's htb -- the rule
  # tools/test_workflow/faults.sh bought with the lost 2026-08-13 overnight round, moved into the
  # kernel for POST /ndt/inject_link_failure. Pure functions over real `tc qdisc show` output; no
  # test here runs tc.
  test_NetemLinkFault.cpp

  # [Co-developed with claude code -- Adam] 2026-09-07:
  # A switch this build has no data plane for was admitted and marked "nobody manages this",
  # and then the power manager went on sending it Brocade's OIDs and an SSH `show power` every
  # ten seconds while nothing outside the process could see the mark at all. Counts the calls a
  # marked switch must NOT cause -- which is why DeviceConfigurationAndPowerManager grew three
  # virtual transport seams -- and pins the mark onto /ndt/get_graph_data and into one line at
  # load. Nothing here shells out; the three seams are all replaced.
  test_ExemptSwitchIsNotDialled.cpp

  # [Co-developed with claude code -- Adam] get_openflow_capacity served a vendor catalogue
  # whose smallest number was 3.4x what the bmv2 fabric under it actually held, and never
  # mentioned bmv2 at all. This owns the property that the ceiling is READ from the pipeline the
  # running switch loaded -- so the fixtures say 512 and 2048, never 1024.
  test_OpenflowCapacityReport.cpp

  # [Co-developed with claude code -- Adam] doc/FIXED-ISSUES.md G-15: run_layers.sh chose the model to validate the
  # fabric against from (data plane, live host count) and never asked the kernel, and setting/
  # holds more than one model with the same dpids and the same cardinality -- so validating one
  # fabric against another's model was green by construction. This owns the kernel's side of the
  # answer: the file, the digest of its BYTES at load, and the fact that neither follows the
  # file afterwards.
  test_TopologyLoadedModelReported.cpp

  # [Co-developed with claude code -- Adam] doc/2026-01-02_ndt_api.md section 3, `capabilities`:
  # each bmv2 switch's `capabilities`, verbatim from GET /p4/switch_state, on its
  # /ndt/get_graph_data node -- and absent, never invented, whenever the kernel has none to copy.
  test_P4Capabilities.cpp

  # [Co-developed with claude code -- Adam] doc/2026-01-02_ndt_api.md sections 3 and 4: each P4
  # switch's `flow_stats`, and `path_unconfirmed_at` on the flow rows whose path crosses a switch
  # whose tables the twin cannot fully read. The pure functions; the wiring is in the file above.
  test_P4PathVisibility.cpp

  # [Co-developed with claude code -- Adam] doc/2026-01-02_ndt_api.md section 4: a flow's `path`
  # follows the links it was sampled on, with `path_source` and `computed_path` beside it. The
  # decision as a pure function, the graph index, the hop records, and the rows as served.
  test_ObservedPath.cpp

  # [Co-developed with claude code -- Adam] The /ndt/p4 routes: relayed to a fake proxy on a
  # loopback port with method, query and body intact, the proxy's status and body handed back
  # unchanged, and nothing relayed off the allowlist or on a fabric with no P4 switch.
  test_P4Passthrough.cpp
)
# [Co-developed with claude code -- Adam]
# NdtCore_RoutingManagementLib declares no target_link_libraries of its own, so there
# is no transitive closure here. FlowRoutingManager.o pulls in TopologyAndFlowMonitor,
# EventBus and FlowLinkUsageCollector; list them explicitly so tests that touch the
# strategy dispatch logic link.
target_link_libraries(
  test_routing_strategy
  GTest::gtest_main
  NdtCore_RoutingManagementLib
  NdtCore_CollectionLib
  NdtCore_PowerManagementLib
  NdtCore_ApplicationLib
  # [Co-developed with claude code -- Adam]
  # Added for test_HttpSessionRouting. NdtCore_HttpLib declares Utils/EventSystem/Collection/
  # EventHandling but not the managers HttpSession's handlers call into, so the rest are listed
  # here: IntentTranslator, DataManagement and EventHandling complete the closure.
  NdtCore_HttpLib
  NdtCore_IntentTranslatorLib
  NdtCore_DataManagementLib
  NdtCore_EventHandlingLib
  EventSystemLib
  UtilsLib
  ssh
  OpenSSL::Crypto
  OpenSSL::SSL
  Boost::system
  Boost::url
)

# [Co-developed with claude code -- Adam] Boost.Graph false positive: see ../CMakeLists.txt.
set_property(SOURCE test_TopologyAndFlowMonitor.cpp test_TopologyAndFlowMonitor_mininet.cpp
    APPEND PROPERTY COMPILE_OPTIONS "${NDTWIN_BOOST_GRAPH_MAYBE_UNINITIALIZED}")

include(GoogleTest)
gtest_discover_tests(test_routing_strategy)

# [Co-developed with claude code -- Adam]
# The ThreadSanitizer instrument for updateHosts' unlocked graph read. Its own executable
# for two reasons, and neither is style:
#
#   1. It must be buildable under -DSANITIZER=tsan without dragging in HttpSession.cpp and
#      LLMAgent.cpp, which cost about 1.6 GB of resident memory each to compile *un*instrumented.
#      Linking only Collection/EventSystem/Utils keeps a TSan build to the three files in
#      NdtCore_CollectionLib plus googletest.
#   2. Each case has to run in its own process, so one verdict cannot contaminate another: TSan
#      keeps reporting into whatever run is in flight, and a case whose job is to be CLEAN cannot
#      share a process with one that is allowed to report.
#
# Deliberately NOT registered with gtest_discover_tests: this is not a ctest case. It takes
# minutes, it only means anything under a sanitizer, and its evidence run was recorded when it
# was written. It IS built by the ordinary build, so
# it cannot rot unnoticed -- which also means local_ci.sh's asan/tsan/clang jobs now COMPILE it
# (one .cpp and one link on top of libraries they already build) without running it. See the file
# header for how to run it.
add_executable(test_update_hosts_race test_UpdateHostsRace.cpp)
target_link_libraries(
  test_update_hosts_race
  GTest::gtest_main
  NdtCore_CollectionLib
  EventSystemLib
  UtilsLib
  ssh
  OpenSSL::Crypto
  OpenSSL::SSL
  Boost::system
  Boost::url
)

# [Co-developed with claude code -- Adam]
# libFuzzer harnesses. Off by default and clang-only: libFuzzer ships with clang, so this needs
# no install, but it cannot build under GCC. Kept out of the default build because a fuzz target
# is not a test -- it is a campaign you run deliberately, and its findings become regression
# cases in test_SFlowParsing.cpp.
#
#   cmake -S . -B build-fuzz -DFUZZING=ON -DCMAKE_CXX_COMPILER=clang++ \
#         -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_FLAGS=-Wno-error=deprecated-declarations
#   cmake --build build-fuzz -j"$(nproc)"
#   ./build-fuzz/bin/fuzz_sflow tests/fixtures -max_total_time=60
option(FUZZING "Build the libFuzzer harnesses (clang only)" OFF)
if(FUZZING)
  if(NOT CMAKE_CXX_COMPILER_ID MATCHES "Clang")
    message(FATAL_ERROR "FUZZING=ON requires clang; libFuzzer ships with it and not with GCC")
  endif()
  add_executable(fuzz_sflow fuzz/fuzz_sflow.cpp)
  # On the target rather than the directory: the top-level CMakeLists clears directory
  # COMPILE_OPTIONS around FetchContent, which is how sanitizer flags have been lost before.
  target_compile_options(fuzz_sflow PRIVATE -fsanitize=fuzzer,address -g -O1)
  target_link_options(fuzz_sflow PRIVATE -fsanitize=fuzzer,address)
  target_link_libraries(
    fuzz_sflow
    NdtCore_CollectionLib
    NdtCore_EventHandlingLib
    NdtCore_DataManagementLib
    EventSystemLib
    UtilsLib
    ssh
    OpenSSL::Crypto
    OpenSSL::SSL
    Boost::system
    Boost::url
  )
endif()
