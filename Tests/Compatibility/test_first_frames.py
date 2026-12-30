"""first_frames.py: what it makes of frame times, and what it sends and reads."""

from contextlib import redirect_stdout
import io
import json
import socket
import subprocess
import threading
import unittest
from unittest.mock import patch

import first_frames


class Clock:
    """A clock that the test moves, so no test waits."""

    def __init__(self):
        self.time = 100.0

    def __call__(self):
        return self.time


class FirstFramesTests(unittest.TestCase):
    def test_every_gap_is_listed_and_a_still_menu_is_not_taken_for_the_stall(self):
        # A splash at once, nothing for 25 seconds, a menu that moves for a while and then
        # stands still until the window closes. The still menu is the longer gap, and it
        # is not the compiler's.
        times = [0.4, 0.5, 0.9, 25.9, 26.0, 26.1, 26.2, 28.9, 29.0]
        self.assertEqual(first_frames.summary(times, 90),
                         dict(frames=9, first=0.4, gaps=[[0.9, 25.9, 25.0], [26.2, 28.9, 2.7], [29.0, None, 61.0]]))

    def test_a_display_that_never_changes_is_one_gap_without_an_end(self):
        self.assertEqual(first_frames.summary([], 30), dict(frames=0, first=None, gaps=[[0.0, None, 30.0]]))

    def test_a_second_or_less_without_a_frame_is_no_gap(self):
        self.assertEqual(first_frames.summary([0.5, 1.5, 2.5, 3.4], 4)["gaps"], [])
        self.assertEqual(first_frames.summary([0.5, 1.6], 2)["gaps"], [[0.5, 1.6, 1.1]])

    def test_frames_outside_the_window_do_not_count(self):
        self.assertEqual(first_frames.summary([-1.0, 2.0, 31.0], 30)["frames"], 1)

    def test_it_subscribes_launches_and_times_only_its_displays_frames(self):
        ours, engine = socket.socketpair()
        clock, asked, launched = Clock(), [], []

        def serve():
            stream = engine.makefile("rb")
            asked.append(stream.readline())
            # Sent in one piece, and the clock moves only when the launch runs: the
            # times below come from the clock, and not from how fast this thread is.
            engine.sendall(b"ok\nframes 2 1 4 4 16 0 shm:/x\nframe 2 1\nframe 3 9\ngpu context\nframe 2 2\n")
        server = threading.Thread(target=serve)
        server.start()

        def launch():
            launched.append(clock.time)
            clock.time += 1.5
        with ours:
            # Keep the subscription open until the last millisecond expires.
            times = first_frames.frame_times(ours, 2, 1.501, launch, now=clock)
        server.join()
        engine.close()
        self.assertEqual(asked, [b"subscribe 2\n"])
        self.assertEqual(launched, [100.0], "after the subscription, so no frame is missed")
        self.assertEqual(times, [1.5, 1.5], "the two frames of display 2, and nothing else")

    def test_a_lost_stream_is_not_a_whole_window_of_stillness(self):
        for reply in (b"ok", b"ok\n", b"ok\nframe 2 1\n", b"ok\nframe 2"):
            ours, engine = socket.socketpair()
            launched = []
            with self.subTest(reply=reply), ours, engine:
                engine.sendall(reply)
                engine.shutdown(socket.SHUT_WR)
                with self.assertRaisesRegex(ConnectionError, "closed"):
                    first_frames.frame_times(ours, 2, 90, lambda: launched.append(True), now=Clock())
                self.assertEqual(launched, [True] if reply.startswith(b"ok\n") else [])

    def test_a_frame_without_a_valid_sequence_does_not_end_a_gap(self):
        ours, engine = socket.socketpair()
        with ours, engine:
            engine.sendall(b"ok\nframe 2\nframe 2 0\nframe 2 broken\nframe 2 18446744073709551616\n")
            self.assertEqual(first_frames.frame_times(ours, 2, 0.001, lambda: None, now=Clock()), [])

    def test_a_partial_event_at_the_deadline_is_not_a_still_picture(self):
        ours, engine = socket.socketpair()
        with ours, engine:
            engine.sendall(b"ok\nframe 2 1\nframe 2 2")
            with self.assertRaisesRegex(ConnectionError, "incomplete"):
                first_frames.frame_times(ours, 2, 0.001, lambda: None, now=Clock())

    def test_only_unplugging_the_observed_display_ends_the_measurement(self):
        ours, engine = socket.socketpair()
        with ours, engine:
            engine.sendall(b"ok\nframes-off 3\nframe 2 18446744073709551615\n")
            self.assertEqual(first_frames.frame_times(ours, 2, 0.001, lambda: None, now=Clock()), [0])
        ours, engine = socket.socketpair()
        with ours, engine:
            engine.sendall(b"ok\nframe 2 1\nframes-off 2\nframe 2 1\n")
            with self.assertRaisesRegex(ConnectionError, "Display 2 disconnected"):
                first_frames.frame_times(ours, 2, 1, lambda: None, now=Clock())

    def test_frame_collection_does_not_wait_for_the_launch_command(self):
        collecting = threading.Event()
        launched = threading.Event()

        def run_command(command, **options):
            launched.set()
            self.assertTrue(collecting.wait(5))
            if command == ["fail"]:
                raise subprocess.CalledProcessError(1, command)

        def measure(sock, display, seconds, launch):
            launch()
            self.assertTrue(launched.wait(5))
            collecting.set()
            return [0.1]

        with patch.object(socket, "socket") as connection, patch.object(first_frames, "frame_times", measure), \
                patch.object(subprocess, "run", run_command):
            output = io.StringIO()
            with redirect_stdout(output):
                first_frames.main(["--runtime", ".", "--", "launch"])
            self.assertEqual(json.loads(output.getvalue())["first"], 0.1)
            output = io.StringIO()
            with redirect_stdout(output), self.assertRaises(subprocess.CalledProcessError):
                first_frames.main(["--runtime", ".", "--", "fail"])
            connection.return_value.__enter__.return_value.shutdown.assert_called_once_with(socket.SHUT_RD)
            self.assertEqual(output.getvalue(), "")

    def test_an_engine_that_refuses_is_an_error(self):
        ours, engine = socket.socketpair()
        engine.sendall(b"error no such display 99\n")
        with ours, engine, self.assertRaisesRegex(ConnectionError, "no such display"):
            first_frames.frame_times(ours, 99, 1, lambda: None)


if __name__ == "__main__":
    unittest.main()
