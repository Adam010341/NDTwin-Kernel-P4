// SPDX-License-Identifier: Apache-2.0
// [Co-developed with claude code -- Adam]
//
// A destination route that takes two tables, as ONOS fabric.p4's routing_v4 -> next.simple
// does: `route` matches the destination and only sets a next id; `nexthop` matches that id and
// sets the egress port. The next ids the runtime files use are NOT port numbers, so code that
// renders a route's next id as its output port gives a wrong answer here.
//
// The other tables are here so the binding has something to refuse, or the join something to ignore:
//   route_prof     a route table behind an action profile (its rows read back with no action);
//   nexthop_alt    a second direct table on the same key, with a port parameter of the same name;
//   nexthop_sel    the same key behind an action selector (an ECMP group table);
//   nexthop_lpm    the next id matched as LPM, not EXACT;
//   nexthop_wide   a 32-bit next id key, where the route action's next id is 16 bits;
//   nexthop_pair   a second key beside the next id;
//   nexthop_tags   no action that sets a port;
//   acl            a table that is neither the route nor the next hop.
// The route table also lists set_next_tagged (a second parameter) and set_next_wide (a 32-bit
// next id), for the same reason, and drop. The route action's parameter (nid), the next table's
// key (meta.hop_ref) and the role's own key (next_id) are three different names, and fwd takes
// the port as its SECOND parameter.
//
// Compiled from inside this directory:
//   p4c-bm2-ss --p4v 16 --p4runtime-files build/two_step_route.p4.p4info.txtpb \
//              -o build/two_step_route.json two_step_route.p4
#include <core.p4>
#include <v1model.p4>

const bit<16> ETHERTYPE_IP4 = 0x800;

header eth_t {
    bit<48> dst_mac;
    bit<48> src_mac;
    bit<16> ethertype;
}

header ip4_t {
    bit<4>  version;
    bit<4>  ihl;
    bit<8>  tos;
    bit<16> total_len;
    bit<16> ident;
    bit<3>  flags;
    bit<13> frag;
    bit<8>  ttl;
    bit<8>  proto;
    bit<16> csum;
    bit<32> src;
    bit<32> dst;
}

struct meta_t {
    bit<16> hop_ref;
    bit<32> hop_ref32;
    bit<12> vlan;
}

struct hdrs_t {
    eth_t eth;
    ip4_t ip4;
}

parser HopParser(packet_in packet, out hdrs_t hdr, inout meta_t meta,
                 inout standard_metadata_t standard_metadata) {
    state start {
        packet.extract(hdr.eth);
        transition select(hdr.eth.ethertype) {
            ETHERTYPE_IP4: parse_ip4;
            default: accept;
        }
    }
    state parse_ip4 {
        packet.extract(hdr.ip4);
        transition accept;
    }
}

control HopVerify(inout hdrs_t hdr, inout meta_t meta) {
    apply { }
}

control HopIngress(inout hdrs_t hdr, inout meta_t meta,
                   inout standard_metadata_t standard_metadata) {
    action discard() {
        mark_to_drop(standard_metadata);
    }

    action drop() {
        mark_to_drop(standard_metadata);
    }

    action set_next(bit<16> nid) {
        meta.hop_ref = nid;
    }

    action set_next_tagged(bit<16> nid, bit<8> tos) {
        meta.hop_ref = nid;
        hdr.ip4.tos = tos;
    }

    action set_next_wide(bit<32> nid) {
        meta.hop_ref32 = nid;
    }

    action fwd(bit<48> dmac, bit<9> egress) {
        standard_metadata.egress_spec = egress;
        hdr.eth.src_mac = hdr.eth.dst_mac;
        hdr.eth.dst_mac = dmac;
        hdr.ip4.ttl = hdr.ip4.ttl - 1;
    }

    action send(bit<9> egress) {
        standard_metadata.egress_spec = egress;
    }

    action tag(bit<12> vlan) {
        meta.vlan = vlan;
    }

    table route {
        key = {
            hdr.ip4.dst: lpm;
        }
        actions = {
            set_next;
            set_next_tagged;
            set_next_wide;
            drop;
            discard;
            NoAction;
        }
        size = 1024;
        default_action = NoAction();
    }

    action_profile(32w16) route_profile;

    table route_prof {
        key = {
            hdr.ip4.dst: lpm;
        }
        actions = {
            set_next;
        }
        implementation = route_profile;
        size = 16;
    }

    table nexthop_alt {
        key = {
            meta.hop_ref: exact;
        }
        actions = {
            send;
        }
        size = 16;
    }

    table nexthop {
        key = {
            meta.hop_ref: exact;
        }
        actions = {
            fwd;
            send;
            tag;
            @defaultonly discard;
        }
        size = 1024;
        default_action = discard();
    }

    action_selector(HashAlgorithm.crc16, 32w64, 32w10) hop_selector;

    table nexthop_sel {
        key = {
            meta.hop_ref: exact;
            hdr.ip4.src: selector;
        }
        actions = {
            fwd;
            send;
        }
        implementation = hop_selector;
        size = 1024;
    }

    table nexthop_lpm {
        key = {
            meta.hop_ref: lpm;
        }
        actions = {
            send;
        }
        size = 16;
    }

    table nexthop_wide {
        key = {
            meta.hop_ref32: exact;
        }
        actions = {
            send;
        }
        size = 16;
    }

    table nexthop_pair {
        key = {
            meta.hop_ref: exact;
            standard_metadata.ingress_port: exact;
        }
        actions = {
            send;
        }
        size = 16;
    }

    table nexthop_tags {
        key = {
            meta.hop_ref: exact;
        }
        actions = {
            tag;
        }
        size = 16;
    }

    table acl {
        key = {
            hdr.ip4.src: ternary;
        }
        actions = {
            discard;
            NoAction;
        }
        size = 16;
        default_action = NoAction();
    }

    apply {
        if (hdr.ip4.isValid()) {
            if (hdr.ip4.tos == 6) {
                route_prof.apply();
            } else {
                route.apply();
            }
            if (hdr.ip4.tos == 7) {
                nexthop_alt.apply();
            } else if (hdr.ip4.tos == 1) {
                nexthop_sel.apply();
            } else if (hdr.ip4.tos == 2) {
                nexthop_lpm.apply();
            } else if (hdr.ip4.tos == 3) {
                nexthop_wide.apply();
            } else if (hdr.ip4.tos == 4) {
                nexthop_pair.apply();
            } else if (hdr.ip4.tos == 5) {
                nexthop_tags.apply();
            } else {
                nexthop.apply();
            }
            acl.apply();
        }
    }
}

control HopEgress(inout hdrs_t hdr, inout meta_t meta,
                  inout standard_metadata_t standard_metadata) {
    apply { }
}

control HopChecksum(inout hdrs_t hdr, inout meta_t meta) {
    apply {
        update_checksum(
            hdr.ip4.isValid(),
            { hdr.ip4.version, hdr.ip4.ihl, hdr.ip4.tos, hdr.ip4.total_len, hdr.ip4.ident,
              hdr.ip4.flags, hdr.ip4.frag, hdr.ip4.ttl, hdr.ip4.proto, hdr.ip4.src,
              hdr.ip4.dst },
            hdr.ip4.csum,
            HashAlgorithm.csum16);
    }
}

control HopDeparser(packet_out packet, in hdrs_t hdr) {
    apply {
        packet.emit(hdr.eth);
        packet.emit(hdr.ip4);
    }
}

V1Switch(HopParser(), HopVerify(), HopIngress(), HopEgress(), HopChecksum(),
         HopDeparser()) main;
