"""`ndt help` lists the keys of --role-ipv4-route, the next-hop ones included.

[Co-developed with claude code -- Adam]

    python3 tests/python/test_ndt_help_route_role.py -v

It reads tools/test_workflow/ndt, which is outside tools/p4_exercise, so it lives here, where the
whole tree is always present (tools/p4_exercise/tests is copied on its own by several gates).
"""
import os
import unittest

# abspath, not realpath: a gate that links tests/ into a copy of the tree must read the copy.
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
NDT = os.path.join(REPO, "tools", "test_workflow", "ndt")


class TheNdtHelpNamesTheNextKeysTest(unittest.TestCase):
    def test_the_up_help_lists_the_next_table_keys(self):
        with open(NDT, encoding="utf-8") as fh:
            text = fh.read()
        needle = ("--role-ipv4-route [owner=,]table=,match_field=,action=,"
                  "(dst_mac=|next_id=,next_table=,next_match_field=),port=")
        self.assertTrue(needle in text, f"ndt's help does not say {needle!r}")

    def test_the_up_help_says_the_next_table_shape_is_read_only(self):
        with open(NDT, encoding="utf-8") as fh:
            text = fh.read()
        self.assertTrue("parameter); read-only, owner package" in text,
                        "ndt's help does not say the next-hop shape is read-only")

    def test_the_no_role_sentence_points_at_the_next_table_flag(self):
        with open(NDT, encoding="utf-8") as fh:
            text = " ".join(fh.read().split())
        needle = ("unless its forwarding table uses NDTwin's own names or you name a route "
                  "through a next-hop table as above.")
        self.assertTrue(needle in text, f"ndt's help does not say {needle!r}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
