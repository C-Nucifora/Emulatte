"""first_frames.py: what it makes of frame times, and what it sends and reads."""

import socket
import threading
import unittest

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
            engine.sendall(b"ok\n")
            # Sent in one piece, and the clock moves only when the launch runs: the
            # times below come from the clock, and not from how fast this thread is.
            engine.sendall(b"frames 2 1 4 4 16 0 shm:/x\nframe 2 1\nframe 3 9\ngpu context\nframe 2 2\n")
            engine.shutdown(socket.SHUT_WR)
        server = threading.Thread(target=serve)
        server.start()

        def launch():
            launched.append(clock.time)
            clock.time += 1.5
        with ours:
            times = first_frames.frame_times(ours, 2, 60, launch, now=clock)
        server.join()
        engine.close()
        self.assertEqual(asked, [b"subscribe 2\n"])
        self.assertEqual(launched, [100.0], "after the subscription, so no frame is missed")
        self.assertEqual(times, [1.5, 1.5], "the two frames of display 2, and nothing else")

    def test_an_engine_that_refuses_is_an_error(self):
        ours, engine = socket.socketpair()
        engine.sendall(b"error no such display 99\n")
        with ours, engine, self.assertRaisesRegex(ConnectionError, "no such display"):
            first_frames.frame_times(ours, 99, 1, lambda: None)


if __name__ == "__main__":
    unittest.main()
