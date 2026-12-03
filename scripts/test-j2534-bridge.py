#!/usr/bin/env python3
"""Compile and exercise the real native bridge against a synthetic J2534 ABI.

No driver download, USB access, or vehicle is used. Requires Python 3 and a C11
compiler on macOS/Linux. Temporary shared libraries are removed after the run.
"""
from __future__ import annotations

import ctypes as C
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
TRACE = C.CFUNCTYPE(None, C.c_char_p, C.c_long, C.POINTER(C.c_ubyte), C.c_size_t, C.c_ulong)


class Frame(C.Structure):
    _fields_ = [("id", C.c_ulong), ("timestamp", C.c_ulong),
                ("length", C.c_size_t), ("data", C.c_ubyte * 8), ("is_extended", C.c_int)]


CAN_OBSERVER = C.CFUNCTYPE(None, C.POINTER(Frame), C.c_size_t)


class BridgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = ROOT / "Sources/CJ2534/CJ2534.c"
        if not source.exists():
            raise AssertionError("The native J2534 bridge has not been implemented")
        cls.temp = tempfile.TemporaryDirectory(prefix="subiescope-j2534-test-")
        directory = Path(cls.temp.name)
        darwin = sys.platform == "darwin"
        suffix = ".dylib" if darwin else ".so"
        cls.fixture_path = directory / ("fake-j2534" + suffix)
        bridge_path = directory / ("bridge" + suffix)
        common = [os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror", "-fPIC",
                  "-dynamiclib" if darwin else "-shared", "-pthread"]
        subprocess.run(common + [str(ROOT / "Tests/Fixtures/fake-j2534.c"), "-o", str(cls.fixture_path)], check=True)
        clock_fixture = ROOT / "Tests/Fixtures/bridge-test-clock.h"
        subprocess.run(common + ["-include", str(clock_fixture), str(source),
                                 "-I", str(source.parent / "include"), "-o", str(bridge_path)]
                       + ([] if darwin else ["-ldl"]), check=True)
        # Compile the unavailable-platform branch too, without POSIX headers.
        subprocess.run([common[0], "-std=c11", "-Wall", "-Wextra", "-Werror", "-D_WIN32", "-c",
                        str(source), "-I", str(source.parent / "include"), "-o", str(directory / "windows-stub.o")], check=True)
        cls.driver = C.CDLL(str(cls.fixture_path))
        cls.bridge = C.CDLL(str(bridge_path))
        cls.bridge.bridge_test_set_time_ms.argtypes = [C.c_uint64]
        cls.bridge.bridge_test_set_time_ms.restype = None
        cls.driver.fake_drain_broadcast_count.restype = C.c_ulong
        cls.driver.fake_backlog.argtypes = [C.c_ulong]
        cls.driver.fake_stat.argtypes = [C.c_uint]
        cls.driver.fake_stat.restype = C.c_ulong
        cls.driver.fake_tx.restype = C.POINTER(C.c_ubyte)
        cls.driver.fake_filter.argtypes = [C.c_uint]
        cls.driver.fake_filter.restype = C.POINTER(C.c_ubyte)
        cls.driver.fake_message_size.restype = cls.driver.fake_data_offset.restype = C.c_size_t
        b = cls.bridge
        b.ss_j2534_create.argtypes = [C.c_char_p, C.c_void_p, C.c_size_t]
        b.ss_j2534_create.restype = C.c_void_p
        b.ss_j2534_open.argtypes = [C.c_void_p, C.c_char_p, C.c_ulong, C.c_int]
        b.ss_j2534_open_can.argtypes = [C.c_void_p]
        b.ss_j2534_open_can.restype = C.c_long
        b.ss_j2534_exchange.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_void_p, C.c_size_t,
                                      C.c_void_p, C.c_size_t, C.POINTER(C.c_size_t), C.POINTER(C.c_ulong), C.c_ulong]
        b.ss_j2534_identify_ssm4.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_void_p, C.c_size_t,
                                            C.POINTER(C.c_size_t), C.POINTER(C.c_ulong), C.c_ulong]
        b.ss_j2534_identify_ssm4.restype = C.c_long
        b.ss_j2534_close.argtypes = [C.c_void_p]
        b.ss_j2534_destroy.argtypes = [C.c_void_p]
        b.ss_j2534_destroy.restype = None
        b.ss_j2534_error.argtypes = b.ss_j2534_version.argtypes = [C.c_void_p]
        b.ss_j2534_error.restype = b.ss_j2534_version.restype = C.c_char_p
        b.ss_j2534_voltage.argtypes = [C.c_void_p, C.POINTER(C.c_ulong)]
        b.ss_j2534_set_trace.argtypes = [C.c_void_p, TRACE]
        b.ss_j2534_set_trace.restype = None
        b.ss_ipc_read.argtypes = [C.c_int, C.c_void_p, C.c_size_t, C.c_ulong]
        b.ss_ipc_write.argtypes = [C.c_int, C.c_void_p, C.c_size_t, C.c_ulong]
        b.ss_kill_process.argtypes = [C.c_int]
        b.ss_kill_process.restype = None
        for name in ("ss_j2534_open", "ss_j2534_exchange", "ss_j2534_close", "ss_j2534_voltage", "ss_ipc_read", "ss_ipc_write"):
            getattr(b, name).restype = C.c_long

    def test_passive_can_reads_without_flow_control_or_writes(self):
        self.bridge.ss_j2534_read_can.argtypes = [C.c_void_p, C.POINTER(Frame),
                                                 C.c_size_t, C.POINTER(C.c_size_t)]
        self.bridge.ss_j2534_read_can.restype = C.c_long
        self.assertEqual(self.bridge.ss_j2534_open_can(self.handle), 0, self.error())
        frames, count = (Frame * 64)(), C.c_size_t()
        self.assertEqual(self.bridge.ss_j2534_read_can(self.handle, frames, len(frames), C.byref(count)), 0)
        self.assertEqual([(f.id, f.length, f.is_extended) for f in frames[:count.value]],
                         [(0x1ABCDE, 2, 1)] + [(i, 8, 0) for i in (0x140, 0x0D4, 0x149, 0x360, 0x368, 0x140, 0x152, 0x777)])
        self.assertEqual(bytes(frames[0].data[:frames[0].length]), bytes.fromhex("ABCD"))
        self.assertEqual(bytes(frames[1].data), bytes.fromhex("AA09DC0500001501"))
        self.assertEqual(self.bridge.ss_j2534_read_can(self.handle, frames, len(frames), C.byref(count)), 0)
        self.assertEqual(count.value, 0)
        self.driver.fake_mode(29)
        self.assertEqual(self.bridge.ss_j2534_read_can(self.handle, frames, len(frames), C.byref(count)), 18)
        self.assertEqual(count.value, 0)
        self.assertEqual(self.driver.fake_stat(7), 0x10000800)
        self.assertEqual(self.driver.fake_stat(8), 500000)
        self.assertEqual(self.driver.fake_stat(3), 1)
        out, length, stamp = (C.c_ubyte * 8)(), C.c_size_t(), C.c_ulong()
        self.assertEqual(self.bridge.ss_j2534_exchange(self.handle, 0x7E0, 0x7E8, b"\x01\x0c",
                         2, out, 8, C.byref(length), C.byref(stamp), 50), -3)
        self.assertEqual(self.driver.fake_stat(2), 0)
        self.assertEqual(self.bridge.ss_j2534_close(self.handle), 0)

    def open_mixed(self):
        self.observed = []
        def receive(frames, count):
            self.observed.extend((frame.id, frame.timestamp) for frame in frames[:count])
        self.observer = CAN_OBSERVER(receive)
        self.bridge.ss_j2534_open_mixed.argtypes = [C.c_void_p, CAN_OBSERVER]
        self.assertEqual(self.bridge.ss_j2534_open_mixed(self.handle, self.observer), 0, self.error())
        self.bridge.ss_j2534_read_can.argtypes = [C.c_void_p, C.POINTER(Frame), C.c_size_t, C.POINTER(C.c_size_t)]

    def read_mixed(self):
        frames, count = (Frame * 64)(), C.c_size_t()
        self.assertEqual(self.bridge.ss_j2534_read_can(self.handle, frames, len(frames), C.byref(count)), 0)
        return [(frame.id, frame.timestamp) for frame in frames[:count.value]]

    def test_mixed_opens_one_device_and_pumps_raw_frames_for_an_active_read(self):
        self.open_mixed()
        self.assertTrue(self.read_mixed())
        self.assertEqual([self.driver.fake_stat(i) for i in (0, 1, 2, 3)], [1, 1, 0, 1])
        self.assertEqual(self.exchange(timeout=1000)[:2], (0, b"\x62\xf1\x90\x5a"))
        self.assertEqual(self.observed, [(0x368, 500)])
        tx_index = next(i for i, event in enumerate(self.events) if event[0] == "tx")
        reply_reads = [code for op, code, _, _ in self.events[tx_index + 1:]
                       if op == "PassThruReadMsgs" and code >= 0]
        self.assertEqual(reply_reads, [0], "The fixture should reply as soon as its broadcast is delivered")
        self.assertEqual(self.read_mixed(), [(0x360, 600)])
        self.assertEqual(self.exchange(timeout=1000)[:2], (0, b"\x62\xf1\x90\x5a"))
        self.assertEqual([self.driver.fake_stat(i) for i in (0, 1, 2, 3)], [1, 2, 2, 2])
        self.assertEqual(self.bridge.ss_j2534_close(self.handle), 0)
        self.assertEqual([self.driver.fake_stat(i) for i in (4, 5, 6)], [2, 2, 1])
        self.assertEqual(self.exchange()[0], -3)
        self.assertEqual(self.bridge.ss_j2534_open_can(self.handle), 0)
        self.assertEqual(self.exchange()[0], -3)
        self.assertEqual(self.driver.fake_stat(2), 2)
        self.assertEqual(self.bridge.ss_j2534_close(self.handle), 0)

    def test_mixed_reports_raw_overflow_during_exchange_without_resend(self):
        self.open_mixed()
        self.read_mixed()
        self.driver.fake_mode(31)
        self.assertEqual(self.exchange()[0], 18)
        self.assertEqual(self.observed, [])
        self.assertEqual([self.driver.fake_stat(i) for i in (0, 1, 2)], [1, 2, 1])

    def test_mixed_diagnostic_channel_failure_sends_nothing(self):
        self.open_mixed()
        self.driver.fake_mode(30)
        self.assertEqual(self.exchange()[0], 7)
        self.assertEqual([self.driver.fake_stat(i) for i in (0, 1, 2)], [1, 1, 0])

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "temp"):
            cls.temp.cleanup()

    def setUp(self):
        self.driver.fake_reset()
        error = C.create_string_buffer(512)
        self.handle = self.bridge.ss_j2534_create(os.fsencode(self.fixture_path), error, len(error))
        self.assertTrue(self.handle, error.value)
        self.events = []
        self.callback = TRACE(lambda op, code, data, count, stamp:
                              self.events.append((op.decode(), code, C.string_at(data, count) if count else b"", stamp)))
        self.bridge.ss_j2534_set_trace(self.handle, self.callback)

    def tearDown(self):
        if self.handle:
            self.bridge.ss_j2534_destroy(self.handle)

    def open(self, extended=False):
        self.assertEqual(self.bridge.ss_j2534_open(self.handle, None, 500000, extended), 0, self.error())

    def error(self):
        return self.bridge.ss_j2534_error(self.handle).decode()

    def exchange(self, request=b"\x22\xf1\x90", tx=0x7E0, rx=0x7E8, capacity=4124, timeout=100):
        output = C.create_string_buffer(max(1, capacity))
        count, stamp = C.c_size_t(999), C.c_ulong(999)
        rc = self.bridge.ss_j2534_exchange(self.handle, tx, rx, request, len(request), output,
                                           capacity, C.byref(count), C.byref(stamp), timeout)
        self.assertLessEqual(count.value, capacity)
        return rc, output.raw[:count.value], stamp.value

    def test_native_long_abi_and_exact_padded_exchange(self):
        self.assertEqual(C.sizeof(C.c_ulong), 8, "Fixture verifies the supported LP64 ABI")
        self.assertEqual(self.driver.fake_message_size(), 4176)
        self.assertEqual(self.driver.fake_data_offset(), 48)
        self.assertEqual(self.driver.fake_stat(0), 0, "Loading must not open the adapter")
        self.open()
        self.assertEqual(self.exchange(), (0, b"\x62\xf1\x90\x5a", 0x12345678))
        self.assertEqual(C.string_at(self.driver.fake_tx(), 7), b"\0\0\x07\xe0\x22\xf1\x90")
        self.assertEqual(C.string_at(self.driver.fake_filter(0), 4), b"\xff\xff\xff\xff")
        self.assertEqual(C.string_at(self.driver.fake_filter(1), 4), b"\0\0\x07\xe8")
        self.assertEqual(C.string_at(self.driver.fake_filter(2), 4), b"\0\0\x07\xe0")
        self.assertEqual(self.driver.fake_stat(11), 0x40)
        self.assertEqual(self.driver.fake_stat(9), 0x40)
        self.assertEqual(self.driver.fake_stat(13), 0)
        self.assertIn(b"synthetic-driver", self.bridge.ss_j2534_version(self.handle))
        voltage = C.c_ulong()
        self.assertEqual(self.bridge.ss_j2534_voltage(self.handle, C.byref(voltage)), 0)
        self.assertEqual(voltage.value, 12345)

    def test_extended_identifiers_are_not_truncated(self):
        self.open(extended=True)
        self.assertEqual(self.exchange(tx=0x18DA10F1, rx=0x18DAF110)[0], 0)
        self.assertEqual(self.driver.fake_stat(7), 0x100)
        self.assertEqual(self.driver.fake_stat(11), 0x140)
        self.assertEqual(self.driver.fake_stat(9), 0x140)
        self.assertEqual(C.string_at(self.driver.fake_filter(1), 4), b"\x18\xda\xf1\x10")

    def test_endpoint_change_replaces_filter_once_without_reconnect(self):
        self.open()
        self.exchange()
        self.exchange()
        self.assertEqual((self.driver.fake_stat(3), self.driver.fake_stat(4)), (1, 0))
        self.exchange(tx=0x7E1, rx=0x7E9)
        self.assertEqual((self.driver.fake_stat(3), self.driver.fake_stat(4)), (2, 1))
        self.assertEqual((self.driver.fake_stat(0), self.driver.fake_stat(1)), (1, 1))
        self.assertEqual(C.string_at(self.driver.fake_filter(1), 4), b"\0\0\x07\xe9")
        filters = [(op, code) for op, code, _, _ in self.events if op in ("PassThruStartMsgFilter", "PassThruStopMsgFilter")]
        self.assertEqual(filters, [("PassThruStartMsgFilter", -1), ("PassThruStartMsgFilter", 0),
                                   ("PassThruStopMsgFilter", -1), ("PassThruStopMsgFilter", 0),
                                   ("PassThruStartMsgFilter", -1), ("PassThruStartMsgFilter", 0)])

    def test_partial_data_on_all_documented_read_statuses_is_kept(self):
        self.open()
        for mode in (1, 2, 3):
            with self.subTest(mode=mode):
                self.driver.fake_mode(mode)
                self.assertEqual(self.exchange()[0:2], (0, b"\x62\xf1\x90\x5a"))

    def test_transmit_and_first_frame_statuses_and_wrong_address_are_ignored(self):
        self.open()
        self.driver.fake_mode(12)
        self.assertEqual(self.exchange()[0:2], (0, b"\x62\xf1\x90\x5a"))
        self.assertEqual(len([e for e in self.events if e[0] == "rx"]), 5)

    def test_four_kib_payload_round_trips_without_elm_or_service_restriction(self):
        self.open()
        self.driver.fake_mode(13)
        payload = bytes(range(256)) * 16
        self.assertEqual(self.exchange(request=payload)[0:2], (0, payload))
        self.assertEqual(self.driver.fake_stat(10), 4100)
        self.assertEqual(C.string_at(self.driver.fake_tx(), 4100), b"\0\0\x07\xe0" + payload)

    def test_malformed_driver_lengths_counts_and_protocol_are_rejected(self):
        self.open()
        for mode in (6, 7, 8, 9, 10, 20, 22, 23):
            with self.subTest(mode=mode):
                self.driver.fake_mode(mode)
                self.assertEqual(self.exchange()[0:2], (-3, b""))
                self.assertTrue(self.error())

    def test_extra_bytes_are_excluded_and_zero_extra_index_is_supported(self):
        self.open()
        for mode in (18, 19):
            self.driver.fake_mode(mode)
            self.assertEqual(self.exchange()[0:2], (0, b"\x62\xf1\x90\x5a"))

    def test_small_response_buffer_is_rejected_without_overrun(self):
        self.open()
        self.assertEqual(self.exchange(capacity=2)[0:2], (-3, b""))
        self.assertIn("capacity", self.error().lower())

    def test_response_pending_uses_one_deadline_and_never_resends(self):
        self.open()
        self.driver.fake_mode(4)
        started = time.monotonic()
        self.assertEqual(self.exchange(timeout=45)[0:2], (-2, b""))
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, 0.4)
        self.assertGreaterEqual(elapsed, 0.025)
        self.assertEqual(self.driver.fake_stat(2), 1)
        self.assertIn("deadline", self.error().lower())

    def test_pending_with_trailing_bytes_is_malformed_not_an_extended_wait(self):
        self.open()
        self.driver.fake_mode(27)
        rc, data, stamp = self.exchange()
        self.assertEqual((rc, data, stamp), (-3, b"", 0))
        self.assertIn("trailing bytes", self.error())
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_empty_native_tx_and_start_notifications_are_not_payloads(self):
        self.open()
        self.driver.fake_mode(28)
        self.assertEqual(self.exchange(), (0, b"\x62\xf1\x90\x5a", 0x12345678))
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_pending_then_final_response_succeeds_without_resend(self):
        self.open()
        self.driver.fake_mode(5)
        self.assertEqual(self.exchange()[0:2], (0, b"\x62\xf1\x90\x5a"))
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_empty_reads_end_at_the_original_deadline(self):
        self.open()
        self.driver.fake_mode(11)
        started = time.monotonic()
        self.assertEqual(self.exchange(timeout=25)[0:2], (-2, b""))
        self.assertLess(time.monotonic() - started, 0.4)
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_identification_distinguishes_missing_reply_from_pending_timeout(self):
        self.open()
        output = C.create_string_buffer(32)
        count, stamp = C.c_size_t(), C.c_ulong()
        for mode, expected in ((11, -5), (4, -2)):
            self.driver.fake_mode(mode)
            status = self.bridge.ss_j2534_identify_ssm4(
                self.handle, 0x7E0, 0x7E8, output, len(output), C.byref(count), C.byref(stamp), 70)
            self.assertEqual((status, count.value, stamp.value), (expected, 0, 0))
            self.assertEqual(C.string_at(self.driver.fake_tx(), 7), b"\0\0\x07\xe0\x22\xf1\x00")
        self.assertEqual(self.driver.fake_stat(2), 2)

    def test_negative_response_and_other_service_pending_are_returned_raw(self):
        self.open()
        for mode, expected in ((14, b"\x7f\x99\x78"), (15, b"\x7f\x22\x11")):
            self.driver.fake_mode(mode)
            self.assertEqual(self.exchange()[0:2], (0, expected))

    def test_late_write_does_not_extend_request_deadline(self):
        self.open()
        self.driver.fake_mode(21)
        self.assertEqual(self.exchange(timeout=20)[0:2], (-2, b""))
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_finite_idle_backlog_requires_an_empty_read_before_one_write(self):
        self.open_mixed()
        self.read_mixed()
        # At 160 ms per stale ECU reply, 475 messages represent 76 s idle.
        for queued in (31, 32, 33, 475):
            with self.subTest(queued=queued):
                self.driver.fake_backlog(queued)
                self.observed.clear()
                raw_start = self.driver.fake_drain_broadcast_count()
                drained, writes = (self.driver.fake_stat(i) for i in (14, 2))
                self.assertEqual(self.exchange(timeout=1000)[:2], (0, b"\x62\xf1\x90\x5a"))
                self.assertEqual(self.driver.fake_stat(14) - drained, queued)
                self.assertEqual(self.driver.fake_stat(2) - writes, 1)
                self.assertEqual(self.driver.fake_stat(15), 0, "Wrote without an explicit empty read")
                raw_end = self.driver.fake_drain_broadcast_count()
                self.assertGreater(raw_end, raw_start)
                # Every batch added a uniquely stamped raw frame; none may be flushed or overwritten.
                self.assertEqual([t for ident, t in self.observed if ident == 0x149],
                                 list(range(raw_start + 1, raw_end + 1)))
                self.read_mixed()

    def test_bounded_drain_never_sends_into_an_uncleared_queue(self):
        self.open()
        self.driver.fake_mode(17)
        started = time.monotonic()
        self.assertEqual(self.exchange(timeout=100)[:2], (-6, b""))
        self.assertLess(time.monotonic() - started, 0.5)
        self.assertIn("not sent", self.error())
        self.assertEqual(self.driver.fake_stat(2), 0)
        self.driver.fake_mode(0)
        self.assertEqual(self.exchange()[:2], (0, b"\x62\xf1\x90\x5a"))
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_short_request_reserves_a_response_window_before_transmit(self):
        self.open()
        self.assertEqual(self.exchange(timeout=0)[:2], (-2, b""))
        self.assertEqual(self.driver.fake_stat(2), 0)
        # Model the time when a queued reply finishes validation. The same
        # production clock reads see a 5 ms drain budget and a 20 ms hard limit.
        start = 1000
        self.addCleanup(self.bridge.bridge_test_set_time_ms, 0)

        @TRACE
        def advance_on_validated_reply(op, code, data, count, stamp):
            if op == b"rx":
                self.bridge.bridge_test_set_time_ms(start + elapsed)

        self.callback = advance_on_validated_reply
        self.bridge.ss_j2534_set_trace(self.handle, self.callback)
        for elapsed, expected in ((4, 0), (5, -6), (19, -6), (20, -2), (50, -2)):
            with self.subTest(elapsed=elapsed):
                self.bridge.bridge_test_set_time_ms(start)
                self.driver.fake_backlog(1)
                writes_before = self.driver.fake_stat(2)

                status, response, _ = self.exchange(timeout=20)
                self.assertEqual(status, expected)
                self.assertEqual(response, b"\x62\xf1\x90\x5a" if expected == 0 else b"")
                self.assertEqual(self.driver.fake_stat(2) - writes_before, int(expected == 0))
                self.assertEqual(self.driver.fake_stat(15), 0, "Transmitted without a confirmed empty queue")

    def test_partial_presend_batch_status_still_needs_an_empty_probe(self):
        self.open()
        for mode in (0, 34, 35):
            with self.subTest(mode=mode):
                self.driver.fake_mode(mode)
                self.driver.fake_backlog(19)
                drained, writes = (self.driver.fake_stat(i) for i in (14, 2))
                self.assertEqual(self.exchange()[:2], (0, b"\x62\xf1\x90\x5a"))
                self.assertEqual(self.driver.fake_stat(14) - drained, 19)
                self.assertEqual(self.driver.fake_stat(2) - writes, 1)
                self.assertEqual(self.driver.fake_stat(15), 0)

    def test_raw_overflow_during_stale_drain_stops_before_writing(self):
        self.open_mixed()
        self.driver.fake_backlog(33)
        self.driver.fake_mode(31)
        self.assertEqual(self.exchange()[:2], (18, b""))
        self.assertEqual(self.observed, [])
        self.assertEqual(self.driver.fake_stat(2), 0)

    def test_invalid_second_stale_message_is_terminal_without_writing(self):
        self.open_mixed()
        self.driver.fake_backlog(3)
        self.driver.fake_mode(32)
        self.assertEqual(self.exchange()[:2], (-3, b""))
        self.assertEqual(self.driver.fake_stat(2), 0)

    def test_stale_queue_driver_overflow_is_not_a_recoverable_backlog(self):
        self.open_mixed()
        self.driver.fake_backlog(50)
        self.driver.fake_mode(33)
        self.assertEqual(self.exchange()[:2], (18, b""))
        self.assertEqual(self.driver.fake_stat(2), 0)

    def test_native_error_includes_operation_code_and_driver_detail(self):
        self.open()
        self.driver.fake_mode(16)
        self.assertEqual(self.exchange()[0], 7)
        self.assertIn("PassThruReadMsgs", self.error())
        self.assertIn("7", self.error())
        self.assertIn("synthetic read fault", self.error())

    def test_native_write_and_filter_timeouts_use_the_timeout_result(self):
        self.open()
        self.driver.fake_mode(24)
        self.assertEqual(self.exchange()[0], -2)
        self.assertIn("9", self.error())
        self.driver.fake_mode(25)
        self.assertEqual(self.exchange(tx=0x7E1, rx=0x7E9)[0], -2)
        self.assertIn("PassThruStopMsgFilter", self.error())
        self.assertEqual(self.driver.fake_stat(2), 1)

    def test_faulted_driver_is_not_closed_or_retried_implicitly(self):
        self.driver.fake_mode(26)
        self.assertEqual(self.bridge.ss_j2534_open(self.handle, None, 500000, 0), 7)
        self.assertEqual(self.bridge.ss_j2534_open(self.handle, None, 500000, 0), -3)
        self.bridge.ss_j2534_destroy(self.handle)
        self.handle = None
        self.assertEqual((self.driver.fake_stat(0), self.driver.fake_stat(1), self.driver.fake_stat(5), self.driver.fake_stat(6)), (1, 0, 0, 0))

    def test_destroy_does_not_close_or_disconnect_the_device(self):
        self.open()
        self.exchange()
        self.bridge.ss_j2534_destroy(self.handle)
        self.handle = None
        self.assertEqual((self.driver.fake_stat(4), self.driver.fake_stat(5), self.driver.fake_stat(6)), (0, 0, 0))

    def test_explicit_close_stops_filter_disconnects_and_closes_once(self):
        self.open()
        self.exchange()
        self.assertEqual(self.bridge.ss_j2534_close(self.handle), 0)
        self.assertEqual(self.bridge.ss_j2534_close(self.handle), 0)
        self.assertEqual((self.driver.fake_stat(4), self.driver.fake_stat(5), self.driver.fake_stat(6)), (1, 1, 1))

    def test_named_device_is_rejected_instead_of_silently_ignored(self):
        self.assertEqual(self.bridge.ss_j2534_open(self.handle, b"/dev/not-the-selected-adapter", 500000, 0), -3)
        self.assertEqual(self.driver.fake_stat(0), 0)
        self.assertIn("name", self.error().lower())

    def test_invalid_request_is_not_transmitted(self):
        self.open()
        for request, tx in ((b"", 0x7E0), (b"x" * 4125, 0x7E0), (b"x", 0x800)):
            self.assertEqual(self.exchange(request=request, tx=tx)[0], -3)
        self.assertEqual(self.driver.fake_stat(2), 0)

    def test_trace_reports_before_after_and_complete_addressed_payloads(self):
        self.open()
        self.exchange()
        self.assertIn(("PassThruOpen", -1, b"", 0), self.events)
        self.assertIn(("PassThruOpen", 0, b"", 0), self.events)
        self.assertIn(("tx", 0, b"\0\0\x07\xe0\x22\xf1\x90", 0), self.events)
        self.assertIn(("rx", 0, b"\0\0\x07\xe8\x62\xf1\x90\x5a", 0x12345678), self.events)

    def test_missing_symbol_has_an_explicit_loader_error(self):
        error = C.create_string_buffer(512)
        missing = self.bridge.ss_j2534_create(None, error, len(error))
        self.assertFalse(missing)
        self.assertTrue(error.value)
        # The process itself lacks PassThru exports; compile a tiny unrelated library.
        directory = Path(self.temp.name)
        source = directory / "empty.c"
        source.write_text("void unrelated(void) {}\n")
        path = directory / ("empty.dylib" if sys.platform == "darwin" else "empty.so")
        subprocess.run([os.environ.get("CC", "cc"), "-fPIC", "-dynamiclib" if sys.platform == "darwin" else "-shared",
                        str(source), "-o", str(path)], check=True)
        missing = self.bridge.ss_j2534_create(os.fsencode(path), error, len(error))
        self.assertFalse(missing)
        self.assertIn(b"PassThruOpen", error.value)

    def test_ipc_read_distinguishes_data_timeout_and_eof(self):
        read_fd, write_fd = os.pipe()
        try:
            buffer = C.create_string_buffer(32)
            started = time.monotonic()
            self.assertEqual(self.bridge.ss_ipc_read(read_fd, buffer, 32, 25), 0)
            self.assertLess(time.monotonic() - started, 0.3)
            os.write(write_fd, b"native-event\n")
            self.assertEqual(self.bridge.ss_ipc_read(read_fd, buffer, 32, 25), 13)
            self.assertEqual(buffer.raw[:13], b"native-event\n")
            os.close(write_fd); write_fd = -1
            self.assertEqual(self.bridge.ss_ipc_read(read_fd, buffer, 32, 25), -1)
        finally:
            os.close(read_fd)
            if write_fd >= 0: os.close(write_fd)

    def test_ipc_write_completes_partial_writes_and_bounds_backpressure(self):
        read_fd, write_fd = os.pipe()
        received = bytearray()
        payload = b"a" * 200000
        def consume():
            while len(received) < len(payload):
                block = os.read(read_fd, 4096)
                if not block: break
                received.extend(block)
        thread = threading.Thread(target=consume)
        try:
            thread.start()
            self.assertEqual(self.bridge.ss_ipc_write(write_fd, payload, len(payload), 1000), len(payload))
            thread.join(2)
            self.assertEqual(received, payload)
            started = time.monotonic()
            self.assertEqual(self.bridge.ss_ipc_write(write_fd, payload, len(payload), 30), -1)
            self.assertLess(time.monotonic() - started, 0.4)
        finally:
            os.close(write_fd)
            thread.join(2)
            os.close(read_fd)

    def test_ipc_broken_pipe_does_not_deliver_sigpipe(self):
        read_fd, write_fd = os.pipe()
        os.close(read_fd)
        old = signal.signal(signal.SIGPIPE, signal.SIG_DFL)
        try:
            self.assertEqual(self.bridge.ss_ipc_write(write_fd, b"x", 1, 20), -1)
        finally:
            signal.signal(signal.SIGPIPE, old)
            os.close(write_fd)

    def test_kill_only_targets_an_owned_child(self):
        # A mistaken kill(0), kill(-1), or kill(getpid()) would terminate this test.
        for pid in (-1, 0, 1, os.getpid(), os.getppid()):
            self.bridge.ss_kill_process(pid)
        process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
        try:
            self.bridge.ss_kill_process(process.pid)
            self.assertEqual(process.wait(timeout=2), -signal.SIGKILL)
        finally:
            if process.poll() is None:
                process.kill(); process.wait()


if __name__ == "__main__":
    unittest.main(verbosity=2)
