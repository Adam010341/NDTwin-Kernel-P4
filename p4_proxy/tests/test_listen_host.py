"""
The proxy's HTTP API listens on loopback unless it is told otherwise.

[Co-developed with claude code -- Adam]

The API has no authentication, and a few of its routes change the fabric (`/p4/readopt/{dpid}`
re-pushes the pipeline, `/p4/table_entry` and `/stats/flowentry/*` write rules). It used to bind
0.0.0.0, so anything that could reach the machine could call them. The default is now 127.0.0.1,
and NDTWIN_PROXY_HOST is the one way to listen anywhere else.

These tests take the real `claim_listen_socket` and ask the socket it returns where it is bound,
on port 0 so they never touch :8081: that is the same call `python main.py` makes, so they fail
on a change that moves the default back (or ignores the variable) and not merely on a changed
constant.
"""

import contextlib
import errno
import io
import os
import re
import socket
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
# Before anything imports `main` (tests/journal_isolation.py).
sys.path.append(os.path.dirname(os.path.abspath(__file__)))
import journal_isolation  # noqa: E402,F401

import proxy_agent.main as main  # noqa: E402

ENV = "NDTWIN_PROXY_HOST"
PROXY_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
MAIN = os.path.join(PROXY_DIR, "proxy_agent", "main.py")


def have_ipv6_loopback():
    try:
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s.bind(("::1", 0))
        s.close()
        return True
    except OSError:
        return False


def claim(env_value=None):
    """claim_listen_socket() with NDTWIN_PROXY_HOST set to env_value (or absent), port 0.
    Returns (bound host, bound family, stdout, stderr)."""
    with mock.patch.dict(os.environ):
        os.environ.pop(ENV, None)
        if env_value is not None:
            os.environ[ENV] = env_value
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            sock = main.claim_listen_socket(port=0)
        try:
            return sock.getsockname()[0], sock.family, out.getvalue(), err.getvalue()
        finally:
            sock.close()


def refused(env_value, host=None, port=0):
    """claim_listen_socket() expected to refuse. Returns (exit code, stderr)."""
    with mock.patch.dict(os.environ):
        os.environ.pop(ENV, None)
        if env_value is not None:
            os.environ[ENV] = env_value
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                sock = main.claim_listen_socket(host, port)
            except SystemExit as exc:
                return exc.code, err.getvalue()
        bound = sock.getsockname()
        sock.close()
        raise AssertionError("claim_listen_socket did not refuse %r; it bound %r"
                             % (env_value, bound))


class DefaultIsLoopback(unittest.TestCase):
    def test_the_default_socket_is_bound_to_127_0_0_1(self):
        host, _family, _out, _err = claim()
        self.assertEqual(
            "127.0.0.1", host,
            "with NDTWIN_PROXY_HOST unset the unauthenticated API must be reachable from this "
            "machine only")

    def test_an_empty_setting_is_the_default_not_all_interfaces(self):
        host, _f, _o, _e = claim("  ")
        self.assertEqual("127.0.0.1", host)

    def test_listen_host_reads_the_variable(self):
        self.assertEqual("127.0.0.1", main.listen_host({}))
        self.assertEqual("10.1.2.3", main.listen_host({ENV: " 10.1.2.3 "}))


class OptIn(unittest.TestCase):
    def test_a_named_address_is_honoured(self):
        # 127.0.0.2 is loopback on Linux, so this needs no real second interface; the old code
        # ignored the variable and bound 0.0.0.0, which this tells apart from 127.0.0.2.
        host, _f, _o, _e = claim("127.0.0.2")
        self.assertEqual("127.0.0.2", host)

    def test_all_interfaces_is_possible_and_warns(self):
        host, _f, out, err = claim("0.0.0.0")
        self.assertEqual("0.0.0.0", host)
        self.assertIn("WARNING", err)
        self.assertIn("no authentication", err)

    def test_ipv6_loopback_is_honoured(self):
        try:
            s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            s.bind(("::1", 0))
            s.close()
        except OSError:
            self.skipTest("no IPv6 loopback on this machine")
        host, family, _o, _e = claim("::1")
        self.assertEqual("::1", host)
        self.assertEqual(socket.AF_INET6, family)


class NoWarningOnLoopback(unittest.TestCase):
    def test_other_loopback_addresses_do_not_warn(self):
        for value in ("127.0.0.2", "::1", "::ffff:127.0.0.1"):
            with self.subTest(value=value):
                if ":" in value and not have_ipv6_loopback():
                    self.skipTest("no IPv6 loopback on this machine")
                try:
                    host, _f, _o, err = claim(value)
                except SystemExit:
                    self.skipTest("this machine cannot bind %s" % value)
                self.assertNotIn("WARNING", err)

    def test_is_loopback_reads_the_address_not_its_spelling(self):
        for value in ("127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1"):
            self.assertTrue(main._is_loopback(value), value)
        for value in ("0.0.0.0", "::", "10.0.0.1", "192.168.1.5", "::ffff:10.0.0.1", "localhost"):
            self.assertFalse(main._is_loopback(value), value)


class BadValuesAreRefusedByName(unittest.TestCase):
    """A value that is not an address this machine can listen on must stop the proxy, name the
    variable and the value, and must not claim the port is taken."""

    def _assert_named_refusal(self, value):
        code, err = refused(value)
        self.assertNotEqual(0, code)
        self.assertIn(ENV, err)
        self.assertIn(repr(value), err)
        self.assertNotIn("already in use", err)

    def test_garbage(self):
        self._assert_named_refusal("not-an-address")

    def test_a_hostname_is_not_an_address(self):
        self._assert_named_refusal("localhost")

    def test_an_address_not_on_this_machine(self):
        # 192.0.2.0/24 is TEST-NET-1: never assigned to a real interface.
        self._assert_named_refusal("192.0.2.77")

    def test_only_a_taken_port_gets_the_already_running_text(self):
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            blocker.bind(("127.0.0.1", 0))
            blocker.listen(1)
            port = blocker.getsockname()[1]
            code, err = refused(None, port=port)
            self.assertNotEqual(0, code)
            self.assertIn("already in use", err)
            self.assertIn("Another proxy agent", err)
            # Something answered, so the connect path keeps the line about who would answer.
            self.assertIn("would answer from the other one", err)
        finally:
            blocker.close()


class SecondProxyOnAnotherAddress(unittest.TestCase):
    """Binding one address does not conflict with a listener on another, so before a
    non-wildcard address is bound the proxy looks for a running agent on loopback."""

    def test_a_listener_on_127_0_0_1_stops_an_agent_asked_for_127_0_0_2(self):
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            blocker.bind(("127.0.0.1", 0))
            blocker.listen(1)
            port = blocker.getsockname()[1]
            code, err = refused("127.0.0.2", port=port)
            self.assertNotEqual(0, code)
            self.assertIn("already in use", err)
            # The connect is tried first: a listener that answers is named as one.
            self.assertIn("something answers on 127.0.0.1:%d" % port, err)
        finally:
            blocker.close()

    def test_a_listener_on_127_0_0_1_stops_an_agent_asked_for_ipv6_loopback(self):
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            blocker.bind(("127.0.0.1", 0))
            blocker.listen(1)
            port = blocker.getsockname()[1]
            code, err = refused("::1", port=port)
            self.assertNotEqual(0, code)
            self.assertIn("already in use", err)
        finally:
            blocker.close()

    def test_a_listener_on_ipv6_loopback_stops_an_agent_asked_for_127_0_0_2(self):
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        blocker = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        try:
            blocker.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            blocker.bind(("::1", 0))
            blocker.listen(1)
            port = blocker.getsockname()[1]
            code, err = refused("127.0.0.2", port=port)
            self.assertNotEqual(0, code)
            self.assertIn("already in use", err)
        finally:
            blocker.close()

    def test_a_free_port_is_not_refused(self):
        host, _f, _o, _e = claim("127.0.0.2")
        self.assertEqual("127.0.0.2", host)

    def test_a_listener_on_the_requested_address_is_refused_by_the_bind(self):
        # The loopback probe cannot see 127.0.0.2, so this one is stopped by bind() itself:
        # the EADDRINUSE branch, which has to give the already-running text and not the
        # generic "cannot listen on" one.
        port = free_on_every_loopback()
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            blocker.bind(("127.0.0.2", port))
            blocker.listen(1)
            code, err = refused("127.0.0.2", port=port)
            self.assertNotEqual(0, code)
            self.assertIn("already in use", err)
            self.assertIn("Another proxy agent is almost certainly running", err)
            self.assertNotIn("may be running", err)
            self.assertNotIn("cannot listen on", err)
        finally:
            blocker.close()


@contextlib.contextmanager
def loopback_connect_dropped(address, port, code=errno.EAGAIN):
    """Connects to (address, port) fail with `code` whatever listens there, as on a host whose
    firewall drops loopback packets (EAGAIN, the way a timed-out connect ends) or refuses them
    (ECONNREFUSED): connect_ex() returns the code and connect() raises it. bind() is left
    alone, because such a filter does not touch it either."""
    real_connect_ex, real_connect = socket.socket.connect_ex, socket.socket.connect

    def dropped(addr):
        return (isinstance(addr, tuple) and len(addr) > 1 and addr[1] == port
                and addr[0].split("%", 1)[0] == address)

    def connect_ex(self, addr):
        return code if dropped(addr) else real_connect_ex(self, addr)

    def connect(self, addr):
        if dropped(addr):
            if code == errno.EAGAIN:
                raise TimeoutError("timed out")
            raise OSError(code, os.strerror(code))
        return real_connect(self, addr)

    with mock.patch.object(socket.socket, "connect_ex", connect_ex), \
            mock.patch.object(socket.socket, "connect", connect):
        yield


def ipv6_loopback_dropped(port):
    """Connects to [::1]:port get no answer (see loopback_connect_dropped)."""
    return loopback_connect_dropped("::1", port)


def ipv6_loopback_listener():
    """A V6ONLY listener on [::1], port picked by the kernel. Returns (socket, port)."""
    sock = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    sock.bind(("::1", 0))
    sock.listen(1)
    return sock, sock.getsockname()[1]


def ipv6_loopback_listener_free_on_ipv4():
    """A V6ONLY listener on [::1], on a port that nothing holds on 127.0.0.1 at the moment of
    asking, so that no unrelated 127.0.0.1 listener can answer before the proxy's bind check.
    Returns (socket, port); the listener stays open."""
    for _ in range(50):
        sock, port = ipv6_loopback_listener()
        v4 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            v4.bind(("127.0.0.1", port))
            return sock, port
        except OSError:
            sock.close()
        finally:
            v4.close()
    raise AssertionError("no port that [::1] and 127.0.0.1 can both take after 50 tries")


def free_on_both_loopbacks():
    """A port nothing holds on 127.0.0.1 or [::1] at the moment of asking."""
    for _ in range(50):
        holder, port = ipv6_loopback_listener()
        holder.close()
        v4 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            v4.bind(("127.0.0.1", port))
            return port
        except OSError:
            continue
        finally:
            v4.close()
    raise AssertionError("no port free on both loopback addresses")


def free_on_every_loopback():
    """A port nothing holds on 127.0.0.1 or, where ::1 can be bound, on [::1] at the moment of
    asking. A test that holds the port on one address binds it explicitly after this, so no
    unrelated listener on the other address can change what the agent does. Needs no IPv6."""
    return free_on_both_loopbacks() if have_ipv6_loopback() else free_port()


def claim_on(host, port):
    """claim_listen_socket(host, port) with NDTWIN_PROXY_HOST unset; returns the bound address,
    or raises AssertionError with the refusal text when it refuses."""
    with mock.patch.dict(os.environ):
        os.environ.pop(ENV, None)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                sock = main.claim_listen_socket(host, port)
            except SystemExit as exc:
                raise AssertionError("claim_listen_socket(%r, %d) refused (exit %r):\n%s"
                                     % (host, port, exc.code, err.getvalue()))
    try:
        return sock.getsockname()[:2]
    finally:
        sock.close()


def unbindable(address, port):
    """The reason the proxy gives when a loopback address cannot be bound but nothing answered."""
    return "%s:%d cannot be bound, though nothing answered a connection there" % (address, port)


def assert_plain_refusal(test, text, address, port):
    """The refusal for a loopback address that cannot be bound though nothing answered there:
    its reason, and none of the lines that are only true when something answered."""
    test.assertIn("port %d is already in use (%s)" % (port, unbindable(address, port)), text)
    test.assertIn("Another proxy agent may be running", text)
    for false_here in ("listening", "answers on", "would answer", "almost certainly"):
        test.assertNotIn(false_here, text)


def assert_drop_in_place(test, port, address="::1", code=errno.EAGAIN):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    probe = socket.socket(family, socket.SOCK_STREAM)
    try:
        probe.settimeout(0.5)
        test.assertEqual(code, probe.connect_ex((address, port)),
                         "the simulated drop is not in place")
    finally:
        probe.close()


class ListenerBehindADroppingFirewall(unittest.TestCase):
    """A host firewall that drops IPv6 loopback packets makes a connect to [::1] time out
    even while an agent listens there; bind() still sees that agent. The drop is simulated
    on the connect only, so this runs the same wherever ::1 can be bound."""

    def setUp(self):
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")

    def _refused_behind_drop(self, env_value):
        blocker, port = ipv6_loopback_listener_free_on_ipv4()
        try:
            with ipv6_loopback_dropped(port):
                assert_drop_in_place(self, port)
                code, err = refused(env_value, port=port)
        finally:
            blocker.close()
        return port, code, err

    def test_an_agent_asked_for_127_0_0_2_is_refused(self):
        _port, code, err = self._refused_behind_drop("127.0.0.2")
        self.assertNotEqual(0, code)
        self.assertIn("already in use", err)
        self.assertIn("Another proxy agent", err)

    def test_an_agent_on_the_default_address_is_refused(self):
        _port, code, err = self._refused_behind_drop(None)
        self.assertNotEqual(0, code)
        self.assertIn("already in use", err)
        self.assertIn("Another proxy agent", err)

    def test_the_refusal_names_the_address_and_does_not_say_it_answered(self):
        for value in ("127.0.0.2", None):
            with self.subTest(value=value):
                port, _code, err = self._refused_behind_drop(value)
                assert_plain_refusal(self, err, "[::1]", port)

    def test_a_timeout_with_nothing_bound_is_not_a_refusal(self):
        # The port is free on both loopback addresses; only the [::1] connect times out.
        port = free_on_both_loopbacks()
        for host, want in (("127.0.0.2", "127.0.0.2"), (None, "127.0.0.1"), ("::1", "::1")):
            with self.subTest(host=host):
                with ipv6_loopback_dropped(port):
                    assert_drop_in_place(self, port)
                    bound = claim_on(host, port)
                self.assertEqual((want, port), bound)


class ListenerOnIPv4LoopbackThatDoesNotAnswer(unittest.TestCase):
    """The same check for a listener on 127.0.0.1 whose connects get no good answer: the throwaway
    bind has to look on 127.0.0.1 as well as on ::1. This needs no IPv6 on the machine."""

    def test_an_agent_asked_for_127_0_0_2_is_refused(self):
        for code in (errno.EAGAIN, errno.ECONNREFUSED):
            with self.subTest(code=errno.errorcode[code]):
                port = free_on_every_loopback()
                blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                try:
                    blocker.bind(("127.0.0.1", port))
                    blocker.listen(1)
                    with loopback_connect_dropped("127.0.0.1", port, code):
                        assert_drop_in_place(self, port, "127.0.0.1", code)
                        exit_code, err = refused("127.0.0.2", port=port)
                finally:
                    blocker.close()
                self.assertNotEqual(0, exit_code)
                self.assertIn(unbindable("127.0.0.1", port), err)
                assert_plain_refusal(self, err, "127.0.0.1", port)


class RecentlyClosedListener(unittest.TestCase):
    def test_connections_left_in_time_wait_do_not_stop_an_agent_asked_for_127_0_0_2(self):
        # A listener set up the way the proxy's own socket is (SO_REUSEADDR) accepts a
        # connection and closes it first, so the port is left in TIME_WAIT on 127.0.0.1, then
        # stops: what a just-stopped agent leaves behind.
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        port = free_on_every_loopback()
        listener.bind(("127.0.0.1", port))
        listener.listen(1)
        client = socket.create_connection(("127.0.0.1", port), timeout=5)
        accepted, _peer = listener.accept()
        accepted.close()
        client.recv(1)
        client.close()
        listener.close()
        # Without SO_REUSEADDR the port cannot be bound now: the closed connection still holds it.
        plain = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            with self.assertRaises(OSError, msg="nothing left in TIME_WAIT on the port") as ctx:
                plain.bind(("127.0.0.1", port))
            self.assertEqual(errno.EADDRINUSE, ctx.exception.errno)
        finally:
            plain.close()
        self.assertEqual(("127.0.0.2", port), claim_on("127.0.0.2", port))

    def test_a_port_held_after_a_plain_server_closed_is_refused_only_in_plain_words(self):
        # A server WITHOUT SO_REUSEADDR accepts one connection, closes it first and stops, so the
        # port stays in TIME_WAIT on 127.0.0.1. Unlike an agent's own leftovers, that blocks even
        # a bind with SO_REUSEADDR. A refusal here is tolerated, not required: the port is not
        # free, and the state ends when the kernel lets the port go. What the test holds the
        # proxy to is the text: it must not claim that something listens or answers there.
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        port = free_on_every_loopback()
        server.bind(("127.0.0.1", port))
        server.listen(1)
        client = socket.create_connection(("127.0.0.1", port), timeout=5)
        accepted, _peer = server.accept()
        accepted.close()
        client.recv(1)
        client.close()
        server.close()
        reusing = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            reusing.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            with self.assertRaises(OSError, msg="the closed connection does not hold the port "
                                                "against SO_REUSEADDR, so this tests nothing") as ctx:
                reusing.bind(("127.0.0.1", port))
            self.assertEqual(errno.EADDRINUSE, ctx.exception.errno)
        finally:
            reusing.close()
        try:
            bound = claim_on("127.0.0.2", port)
        except AssertionError as refusal:
            assert_plain_refusal(self, str(refusal), "127.0.0.1", port)
        else:
            self.assertEqual(("127.0.0.2", port), bound)

    def test_connections_an_agent_on_ipv6_loopback_left_do_not_stop_an_agent_asked_for_127_0_0_2(self):
        # (The test above, for an agent that ran on ::1.) Needs a working TCP connection over
        # ::1, which a host that drops IPv6 loopback packets cannot make.
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        listener = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        port = free_on_both_loopbacks()
        listener.bind(("::1", port))
        listener.listen(1)
        try:
            client = socket.create_connection(("::1", port), timeout=2)
        except OSError as exc:
            listener.close()
            self.skipTest("a connect to [::1] gets no answer on this machine (%s)" % exc)
        accepted, _peer = listener.accept()
        accepted.close()
        client.recv(1)
        client.close()
        listener.close()
        plain = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        try:
            plain.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            with self.assertRaises(OSError, msg="nothing left in TIME_WAIT on the port") as ctx:
                plain.bind(("::1", port))
            self.assertEqual(errno.EADDRINUSE, ctx.exception.errno)
        finally:
            plain.close()
        self.assertEqual(("127.0.0.2", port), claim_on("127.0.0.2", port))


class SimultaneousStart(unittest.TestCase):
    def test_sockets_bound_with_reuseaddr_but_not_listening_do_not_stop_an_agent(self):
        # Two agents starting at once: each one's throwaway socket, or its real socket before
        # listen(), sits bound with SO_REUSEADDR and not listening. That is no running agent.
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        port = free_on_both_loopbacks()
        held = []
        try:
            for family, addr in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
                if family == socket.AF_INET6 and not have_ipv6_loopback():
                    continue
                s = socket.socket(family, socket.SOCK_STREAM)
                held.append(s)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if family == socket.AF_INET6:
                    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                s.bind((addr, port))
            self.assertEqual(("127.0.0.2", port), claim_on("127.0.0.2", port))
        finally:
            for s in held:
                s.close()


class OnlyAddressInUseCounts(unittest.TestCase):
    """The throwaway bind refuses a start only on EADDRINUSE. Any other failure there (no IPv6,
    no ::1 address, a port this user may not bind) leaves loopback free."""

    def _binds_with_ipv6_bind_failing(self, code):
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        port = free_on_both_loopbacks()
        real_bind = socket.socket.bind
        failed = []  # one entry per bind to [::1]:port that was made to fail

        def bind(sock, addr):
            if (isinstance(addr, tuple) and len(addr) > 1 and addr[1] == port
                    and addr[0].split("%", 1)[0] == "::1"):
                failed.append(addr)
                raise OSError(code, os.strerror(code))
            return real_bind(sock, addr)

        with mock.patch.object(socket.socket, "bind", bind):
            bound = claim_on(None, port)
        self.assertGreaterEqual(len(failed), 1, "the proxy never tried to bind [::1]:%d, so "
                                                "the failure set up here was not used" % port)
        return port, bound

    def test_no_ipv6_loopback_address(self):
        port, bound = self._binds_with_ipv6_bind_failing(errno.EADDRNOTAVAIL)
        self.assertEqual(("127.0.0.1", port), bound)

    def test_a_port_this_user_may_not_bind_on_ipv6_loopback(self):
        port, bound = self._binds_with_ipv6_bind_failing(errno.EACCES)
        self.assertEqual(("127.0.0.1", port), bound)

    def test_no_ipv6_at_all(self):
        port = free_on_both_loopbacks() if have_ipv6_loopback() else free_port()
        real_socket = socket.socket

        refused_ipv6 = []  # one entry per IPv6 socket the proxy asked for and was refused

        def no_ipv6(family=socket.AF_INET, *args, **kwargs):
            if family == socket.AF_INET6:
                refused_ipv6.append(family)
                raise OSError(errno.EAFNOSUPPORT, os.strerror(errno.EAFNOSUPPORT))
            return real_socket(family, *args, **kwargs)

        with mock.patch.object(socket, "socket", no_ipv6):
            bound = claim_on(None, port)
        # Two, because the connect check and the bind check each ask for one IPv6 socket.
        self.assertGreaterEqual(len(refused_ipv6), 2,
                                "the proxy asked for fewer IPv6 sockets than its connect check and "
                                "its bind check need, so the failure set up here was not used by both")
        self.assertEqual(("127.0.0.1", port), bound)


#: The child runs main.py as `__main__` (the production entry) with :8081 rewritten to a port
#: the parent found free -- in bind() AND in connect_ex(), the proxy's loopback probe, so nothing
#: here touches the real :8081 whatever is or is not listening on it -- and uvicorn.Server
#: replaced by a stub that reports the socket it was handed.
_CHILD = (
    "import runpy, sys, socket, uvicorn\n"
    "def _rewrite(addr):\n"
    "    if isinstance(addr, tuple) and len(addr) > 1 and addr[1] == 8081:\n"
    "        return (addr[0], %(port)d) + tuple(addr[2:])\n"
    "    return addr\n"
    "_bind, _connect_ex = socket.socket.bind, socket.socket.connect_ex\n"
    "socket.socket.bind = lambda self, addr: _bind(self, _rewrite(addr))\n"
    "socket.socket.connect_ex = lambda self, addr: _connect_ex(self, _rewrite(addr))\n"
    "class Stub:\n"
    "    def __init__(self, config): self.config = config\n"
    "    def run(self, sockets=None):\n"
    "        print('BOUND', sockets[0].getsockname()[0])\n"
    "        print('CONFIG', self.config.host, self.config.port == sockets[0].getsockname()[1])\n"
    "        sys.exit(0)\n"
    "uvicorn.Server = Stub\n"
    "sys.argv = [%(main)r]\n"
    "runpy.run_path(%(main)r, run_name='__main__')\n"
)


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]
    finally:
        s.close()


class MainBlockBindsTheConfiguredAddress(unittest.TestCase):
    """The `if __name__ == '__main__'` block itself, not claim_listen_socket in isolation: a
    block that passed its own address (or 0.0.0.0) would survive every test above."""

    def _spawn(self, value, port):
        env = dict(os.environ, PYTHONPATH=PROXY_DIR, PYTHONUNBUFFERED="1")
        env.pop(ENV, None)
        if value is not None:
            env[ENV] = value
        return subprocess.run(
            [sys.executable, "-c", _CHILD % {"main": os.path.abspath(MAIN), "port": port}],
            cwd=PROXY_DIR, env=env, capture_output=True, text=True, timeout=120)

    def _run(self, value):
        proc = self._spawn(value, free_on_every_loopback())
        m = re.search(r"^BOUND (\S+)$", proc.stdout, re.M)
        self.assertTrue(m, "no BOUND line:\n" + proc.stdout[-1500:] + proc.stderr[-1500:])
        c = re.search(r"^CONFIG (\S+) (\S+)$", proc.stdout, re.M)
        return m.group(1), c.groups()

    def test_default(self):
        bound, (cfg_host, same_port) = self._run(None)
        self.assertEqual("127.0.0.1", bound)
        self.assertEqual(("127.0.0.1", "True"), (cfg_host, same_port))

    def test_configured(self):
        bound, (cfg_host, same_port) = self._run("127.0.0.2")
        self.assertEqual("127.0.0.2", bound)
        self.assertEqual(("127.0.0.2", "True"), (cfg_host, same_port))

    def test_a_taken_port_stops_the_entry_point(self):
        # Through the real entry point, with the port the child was redirected to taken.
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            blocker.bind(("127.0.0.1", 0))
            blocker.listen(1)
            proc = self._spawn(None, blocker.getsockname()[1])
        finally:
            blocker.close()
        self.assertNotEqual(0, proc.returncode)
        self.assertIn("already in use", proc.stderr)
        self.assertNotIn("BOUND", proc.stdout)


class StartupSaysWhere(unittest.TestCase):
    def test_an_ipv6_address_is_logged_in_brackets(self):
        if not have_ipv6_loopback():
            self.skipTest("no IPv6 loopback on this machine")
        _h, _f, out, _e = claim("::1")
        self.assertIn("HTTP API listening on [::1]:", out)

    def test_the_address_is_logged_and_loopback_does_not_warn(self):
        host, _f, out, err = claim()
        self.assertIn("HTTP API listening on 127.0.0.1:", out)
        self.assertNotIn("WARNING", err)


if __name__ == "__main__":
    unittest.main(verbosity=2)
