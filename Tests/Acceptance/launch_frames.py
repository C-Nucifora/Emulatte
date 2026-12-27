"""Drive the real simulator ring on a per-launch clock in runner tests."""

import time
from unittest.mock import patch

from launch import observe


class LaunchFrames:
    """With `keep_painting`, only a launched display waits, and only until its
    launch has been observed. The other checks of a whole run need live frames."""

    def __init__(self, sim, *, keep_painting=False):
        self.sim = sim
        self.keep_painting = keep_painting
        # Stop periodic repainting before the launch. Commands still publish
        # synchronously, so the reader cannot lose a slot to a busy host.
        with sim.lock:
            if keep_painting:
                sim.hold_launches = True
            else:
                sim.paused = time.monotonic()

    def observe(self, engine, start, before, row, seconds, *, size=None, final_window=None):
        screen = self.sim.screens[engine.port]
        transition = screen.sequence
        read = engine.event

        def receive():
            try:
                return read(time.monotonic() + engine.timeout)[1]
            except TimeoutError as error:
                raise AssertionError("Simulator publication did not arrive") from error

        def events():
            # Attach may still be in flight. Launch has already painted the
            # transition by the time the guest acknowledges the request.
            while engine.sequence < transition:
                fields = receive()
                yield (start + 0.01 if engine.sequence == transition else start - 0.01), fields

            times = [0.04]
            if final_window is not None:
                times.append(seconds - final_window / 2)
            for offset in times:
                with self.sim.lock:
                    attached = engine.port in self.sim.screens
                    if attached:
                        self.sim.paint(screen)
                        if self.keep_painting:
                            screen.next_frame = None
                if not attached:
                    # An observation callback unplugged this port. Consume
                    # any replacement layout before the removal.
                    while True:
                        fields = receive()
                        yield start + 0.05, fields
                        if fields[0] == "frames-off":
                            return
                yield start + offset, receive()

        pending = events()

        def event(deadline):
            item = next(pending, None)
            if item is None or item[0] >= deadline:
                raise TimeoutError("End of launch sample")
            return item

        try:
            with patch.object(engine, "event", event):
                return observe(engine, start, before, row, seconds,
                               size=size, final_window=final_window)
        finally:
            if self.keep_painting:
                with self.sim.lock:
                    screen.next_frame = time.monotonic()
                    self.sim.changed.set()
