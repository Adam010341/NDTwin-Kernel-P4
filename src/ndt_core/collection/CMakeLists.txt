# src/ndt_core/collection/CMakeLists.txt
add_library(NdtCore_CollectionLib STATIC
    FlowLinkUsageCollector.cpp
    TopologyAndFlowMonitor.cpp
    Classifier.cpp
    # [Co-developed with claude code -- Adam] The path a flow was sampled on (ObservedPath.hpp).
    ObservedPath.cpp
)

# [Co-developed with claude code -- Adam] Boost.Graph false positive: see ../../../CMakeLists.txt.
set_property(SOURCE TopologyAndFlowMonitor.cpp ObservedPath.cpp APPEND PROPERTY
    COMPILE_OPTIONS "${NDTWIN_BOOST_GRAPH_MAYBE_UNINITIALIZED}")
