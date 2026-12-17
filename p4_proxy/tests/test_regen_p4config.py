"""
Tests for the p4.tmp step of p4_proxy/regen_p4runtime_pb2.py.

[Co-developed with claude code -- Adam]

The P4 tutorials' p4runtime_lib imports `p4.tmp.p4config_pb2`, which the p4runtime wheel does not
carry. The regeneration script writes it beside the other p4 modules, so that the proxy venv's own
interpreter can run a tutorials external controller. These tests run the script's `main` against a
SCRATCH COPY of this interpreter's `p4` package (the seam is `main(site_p4=...)`; running the script
itself still works on the interpreter's own package and still refuses one outside its prefix), so
nothing in the real site-packages is written. Every check that matters runs in a child interpreter on
the default protobuf backend, which is the one the proxy and a controller use.

Needs the P4Runtime protobufs and grpcio-tools (both in p4_proxy/requirements.txt, after the regen
step); the whole class is skipped where they are not installed, and below protobuf 4. The protobuf 3
path is exercised on a newer interpreter by setting the script's `protobuf_major` to 3. Run:

    PYTHONPATH=p4_proxy p4_proxy/venv/bin/python p4_proxy/tests/test_regen_p4config.py -v
"""

from __future__ import annotations

import hashlib
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

PROXY_DIR = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
SCRIPT = os.path.join(PROXY_DIR, "regen_p4runtime_pb2.py")

# The sha256 of the p4.tmp schema's serialized FileDescriptorProto, as a second copy: the script's own
# constant is checked against it, so changing the one without the other is red.
RECORDED_SHA256 = "34cb803b7d13769d39d05abce545b409196d54a264d02c78626fe1cb26cd2164"

try:
    import grpc_tools  # noqa: F401
    import google.protobuf
    from p4.v1 import p4runtime_pb2  # noqa: F401  (the p4 package must be the regenerated one)
    HAVE_TOOLS = int(google.protobuf.__version__.split(".")[0]) >= 4
except Exception:  # an interpreter without them: every test below is skipped, not failed
    HAVE_TOOLS = False

_DRIVER = """
import sys
sys.path.insert(0, %r)
import regen_p4runtime_pb2 as r
%s
sys.exit(r.main(site_p4=sys.argv[1]))
"""


def _default_env():
    env = {k: v for k, v in os.environ.items()
           if k not in ("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "PYTHONPATH")}
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


def _real_p4_dir():
    spec = importlib.util.find_spec("p4")
    return list(spec.submodule_search_locations)[0]


def _tree_digest(root):
    out = {}
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x != "__pycache__"]
        for f in files:
            p = os.path.join(d, f)
            with open(p, "rb") as fh:
                out[os.path.relpath(p, root)] = hashlib.sha256(fh.read()).hexdigest()
    return out


@unittest.skipUnless(HAVE_TOOLS, "P4Runtime protobufs or grpcio-tools not available in this interpreter")
class RegenWritesP4Tmp(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.real_p4 = _real_p4_dir()
        cls.real_before = _tree_digest(cls.real_p4)

    @classmethod
    def tearDownClass(cls):
        # What the tests promise: this interpreter's own p4 package is exactly as it was.
        assert _tree_digest(cls.real_p4) == cls.real_before, "a test wrote into the real p4 package"

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="test_regen_p4config_")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.site = os.path.join(self.root, "site")
        os.makedirs(self.site)
        # a scratch stand-in for site-packages/p4, without any p4.tmp the real one may have
        self.p4 = os.path.join(self.site, "p4")
        shutil.copytree(self.real_p4, self.p4, ignore=shutil.ignore_patterns("__pycache__", "tmp"))
        self.dst = os.path.join(self.p4, "tmp", "p4config_pb2.py")

    def drive(self, prelude="", site_p4=None):
        return subprocess.run([sys.executable, "-c", _DRIVER % (PROXY_DIR, prelude), site_p4 or self.p4],
                              capture_output=True, text=True, env=_default_env(), cwd=self.root)

    def on_default_backend(self, code):
        """Run `code` in a fresh interpreter whose only way to p4.tmp is the scratch site."""
        env = _default_env()
        env["PYTHONPATH"] = self.site
        return subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env,
                              cwd=self.root)

    # -- the schema written out in code --------------------------------------------------------

    def test_the_descriptor_written_in_code_has_the_recorded_sha256(self):
        code = ("import sys; sys.path.insert(0, %r); import regen_p4runtime_pb2 as r, hashlib; "
                "print(hashlib.sha256(r.p4config_descriptor().SerializeToString()).hexdigest()); "
                "print(r.P4CONFIG_SHA256)") % PROXY_DIR
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True,
                             env=_default_env(), cwd=self.root)
        self.assertEqual(out.returncode, 0, out.stderr)
        built, recorded = out.stdout.split()
        self.assertEqual(built, RECORDED_SHA256)
        self.assertEqual(recorded, RECORDED_SHA256)

    # -- the first run writes it, and it works ------------------------------------------------

    def test_the_first_run_writes_p4_tmp_and_a_message_round_trips_on_the_default_backend(self):
        self.assertFalse(os.path.exists(self.dst))
        out = self.drive()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertTrue(os.path.isfile(self.dst), out.stdout)
        self.assertIn("replaced p4/tmp/p4config_pb2.py", out.stdout)
        check = self.on_default_backend(
            "import os\n"
            "from p4.tmp import p4config_pb2 as m\n"
            "assert os.path.realpath(m.__file__) == os.path.realpath(%r), m.__file__\n"
            "c = m.P4DeviceConfig(reassign=True, device_data=b'\\x01')\n"
            "c.extras.kv['k'] = 'v'\n"
            "wire = c.SerializeToString()\n"
            "assert wire == b'\\x08\\x01\\x12\\x08\\x0a\\x06\\x0a\\x01k\\x12\\x01v\\x1a\\x01\\x01', wire\n"
            "back = m.P4DeviceConfig.FromString(wire)\n"
            "assert back == c and back.extras.kv['k'] == 'v' and back.reassign\n"
            "print('round-trip ok')\n" % self.dst)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertIn("round-trip ok", check.stdout)

    def test_the_first_run_leaves_the_p4_modules_it_did_not_need_to_change_alone(self):
        before = _tree_digest(self.p4)
        out = self.drive()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        after = _tree_digest(self.p4)
        added = sorted(set(after) - set(before))
        self.assertEqual(added, [os.path.join("tmp", "__init__.py"), os.path.join("tmp", "p4config_pb2.py")])
        self.assertEqual({k: v for k, v in after.items() if k in before}, before)

    # -- running it twice ----------------------------------------------------------------------

    def test_the_second_run_says_p4_tmp_is_already_current_and_writes_nothing(self):
        self.assertEqual(self.drive().returncode, 0)
        first = _tree_digest(self.p4)
        out = self.drive()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("already current: p4/tmp/p4config_pb2.py has the recorded schema", out.stdout)
        self.assertNotIn("replaced p4/tmp", out.stdout)
        self.assertEqual(_tree_digest(self.p4), first)

    # -- the protobuf 3 path: it reports, it never writes -------------------------------------

    def test_on_protobuf_3_with_no_p4_tmp_nothing_is_written_and_the_rebuild_is_pointed_to(self):
        before = _tree_digest(self.p4)
        out = self.drive(prelude="r.protobuf_major = lambda: 3")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(_tree_digest(self.p4), before, "the protobuf 3 path wrote:\n" + out.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.p4, "tmp")))
        self.assertIn("p4.tmp.p4config_pb2: absent", out.stdout)
        self.assertIn("this script does not write p4.tmp there", out.stdout)
        self.assertIn("is rebuilt by the procedure at the end of p4_proxy/requirements.txt "
                      '("UPGRADING AN EXISTING VENV")', out.stdout)
        self.assertNotIn("Install p4_proxy/requirements.txt", out.stdout + out.stderr)
        self.assertNotIn("checking the generated modules", out.stdout)

    def test_on_protobuf_3_a_valid_p4_tmp_is_reported_present_and_not_rewritten(self):
        self.assertEqual(self.drive().returncode, 0)
        before = _tree_digest(self.p4)
        out = self.drive(prelude="r.protobuf_major = lambda: 3")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("p4.tmp.p4config_pb2: present with the recorded schema", out.stdout)
        self.assertNotIn("rebuilt", out.stdout)
        self.assertEqual(_tree_digest(self.p4), before)

    def test_on_protobuf_3_a_p4_tmp_with_another_schema_is_reported_and_left_alone(self):
        os.makedirs(os.path.dirname(self.dst))
        with open(self.dst, "w") as f:
            f.write("class DESCRIPTOR:\n    serialized_pb = b'another schema'\n")
        before = _tree_digest(self.p4)
        out = self.drive(prelude="r.protobuf_major = lambda: 3")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("p4.tmp.p4config_pb2: present with another schema", out.stdout)
        self.assertIn("is rebuilt by the procedure at the end of p4_proxy/requirements.txt", out.stdout)
        self.assertEqual(_tree_digest(self.p4), before)

    def test_on_protobuf_3_a_p4_tmp_that_does_not_import_is_reported_and_left_alone(self):
        os.makedirs(os.path.dirname(self.dst))
        with open(self.dst, "w") as f:
            f.write("raise ImportError('an old module')\n")
        before = _tree_digest(self.p4)
        out = self.drive(prelude="r.protobuf_major = lambda: 3")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("p4.tmp.p4config_pb2: present and does not import", out.stdout)
        self.assertIn("is rebuilt by the procedure at the end of p4_proxy/requirements.txt", out.stdout)
        self.assertEqual(_tree_digest(self.p4), before)

    def test_on_protobuf_3_a_module_that_imports_from_elsewhere_or_does_not_round_trip_is_named_so(self):
        os.makedirs(os.path.dirname(self.dst))
        with open(self.dst, "w") as f:
            f.write("# a module\n")
        before = _tree_digest(self.p4)
        for code, label in ((5, "present but imports from elsewhere"), (6, "present but does not round-trip")):
            out = self.drive(prelude="r.protobuf_major = lambda: 3; r._VERIFY_P4CONFIG = "
                                     "'import sys; sys.exit(%d)'" % code)
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertIn("p4.tmp.p4config_pb2: %s." % label, out.stdout)
        self.assertEqual(_tree_digest(self.p4), before)

    def test_on_protobuf_3_a_p4_package_outside_the_prefix_is_refused_with_exit_2(self):
        stand_in = os.path.join(self.root, "elsewhere")
        os.makedirs(os.path.join(stand_in, "p4"))
        open(os.path.join(stand_in, "p4", "__init__.py"), "w").close()
        env = _default_env()
        env["PYTHONPATH"] = stand_in
        code = ("import sys; sys.path.insert(0, %r); import regen_p4runtime_pb2 as r; "
                "r.protobuf_major = lambda: 3; sys.exit(r.main())") % PROXY_DIR
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env,
                             cwd=self.root)
        self.assertEqual(out.returncode, 2, out.stdout + out.stderr)
        self.assertIn("is not inside this interpreter's prefix", out.stderr)

    # -- what it refuses -----------------------------------------------------------------------

    def test_a_schema_that_is_not_the_recorded_one_is_refused_and_nothing_is_written(self):
        out = self.drive(prelude="r.P4CONFIG_SHA256 = '0' * 64")
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("refusing: the p4.tmp descriptor built here has sha256", out.stderr)
        self.assertIn("p4.tmp was not written.", out.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.p4, "tmp")))

    def test_an_installed_p4_tmp_with_another_schema_is_left_alone(self):
        os.makedirs(os.path.dirname(self.dst))
        text = ("class DESCRIPTOR:\n    serialized_pb = b'another schema'\n"
                "class P4DeviceConfig:\n    pass\n")
        with open(self.dst, "w") as f:
            f.write(text)
        out = self.drive()
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("carries another schema than the recorded one", out.stderr)
        self.assertIn("p4.tmp was not written. Move that file away if it was not put there on purpose, "
                      "then run this script again.", out.stderr)
        with open(self.dst) as f:
            self.assertEqual(f.read(), text)

    def test_an_installed_p4_tmp_that_does_not_import_is_replaced(self):
        os.makedirs(os.path.dirname(self.dst))
        with open(self.dst, "w") as f:
            f.write("raise ImportError('an old module')\n")
        out = self.drive()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("does not import", out.stdout)
        self.assertIn("replaced p4/tmp/p4config_pb2.py", out.stdout)
        check = self.on_default_backend("from p4.tmp import p4config_pb2 as m; m.P4DeviceConfig()")
        self.assertEqual(check.returncode, 0, check.stderr)

    def test_a_p4_tmp_that_imports_from_elsewhere_is_refused_and_left_alone(self):
        # The child check says the module came from somewhere other than this package (exit 5):
        # injected, because nothing a user types makes a scratch site do that without a link.
        os.makedirs(os.path.dirname(self.dst))
        text = "# some module that imports\n"
        with open(self.dst, "w") as f:
            f.write(text)
        out = self.drive(prelude="r._VERIFY_P4CONFIG = 'import sys; print(\"  imported from elsewhere\"); "
                                 "sys.exit(5)'")
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("imports from somewhere other than", out.stderr)
        self.assertIn(os.path.realpath(self.dst), out.stderr)
        with open(self.dst) as f:
            self.assertEqual(f.read(), text)

    def _another_build_outside(self):
        """A directory outside the scratch site holding a module that imports (another build of it)."""
        self.assertEqual(self.drive().returncode, 0)
        outside = os.path.join(self.root, "outside")
        shutil.copytree(os.path.join(self.p4, "tmp"), outside, ignore=shutil.ignore_patterns("__pycache__"))
        with open(os.path.join(outside, "p4config_pb2.py"), "a") as f:
            f.write("\n# another build\n")
        shutil.rmtree(os.path.join(self.p4, "tmp"))
        return outside

    def test_a_p4_tmp_that_is_a_symlink_is_never_written_through(self):
        outside = self._another_build_outside()
        os.symlink(outside, os.path.join(self.p4, "tmp"))
        before = _tree_digest(outside)
        out = self.drive()
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("p4/tmp is a symbolic link", out.stderr)
        self.assertIn(os.path.realpath(outside), out.stderr)
        self.assertEqual(_tree_digest(outside), before)
        self.assertEqual(sorted(os.listdir(outside)), ["__init__.py", "p4config_pb2.py"])

    def test_a_dangling_symlink_where_the_module_goes_creates_nothing_at_its_target(self):
        outside = os.path.join(self.root, "outside")
        os.makedirs(outside)
        os.makedirs(os.path.dirname(self.dst))
        os.symlink(os.path.join(outside, "missing.py"), self.dst)
        out = self.drive()
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("p4/tmp/p4config_pb2.py is a symbolic link", out.stderr)
        self.assertEqual(os.listdir(outside), [])
        self.assertTrue(os.path.islink(self.dst))

    def test_a_generated_module_that_fails_the_check_leaves_the_installed_tree_unchanged(self):
        before = _tree_digest(self.p4)
        out = self.drive(prelude="r._VERIFY_P4CONFIG = 'import sys; sys.exit(4)'")
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("refusing: the generated p4.tmp module does not reproduce the recorded schema",
                      out.stderr)
        self.assertIn("p4.tmp was not written.", out.stderr)
        self.assertEqual(_tree_digest(self.p4), before)
        self.assertFalse(os.path.exists(os.path.join(self.p4, "tmp")))

    def test_running_the_script_refuses_a_p4_package_outside_its_prefix(self):
        # No seam here: the script itself, with a p4 package that is not in this interpreter's prefix
        # put ahead of the real one. It must stop before it writes anything.
        stand_in = os.path.join(self.root, "elsewhere")
        os.makedirs(os.path.join(stand_in, "p4"))
        open(os.path.join(stand_in, "p4", "__init__.py"), "w").close()
        env = _default_env()
        env["PYTHONPATH"] = stand_in
        before = _tree_digest(stand_in)
        out = subprocess.run([sys.executable, SCRIPT], capture_output=True, text=True, env=env,
                             cwd=self.root)
        self.assertEqual(out.returncode, 2, out.stdout + out.stderr)
        self.assertIn("is not inside this interpreter's prefix", out.stderr)
        self.assertEqual(_tree_digest(stand_in), before)


if __name__ == "__main__":
    unittest.main()
