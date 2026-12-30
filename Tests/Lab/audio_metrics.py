"""Validate the speaker submissions from the developer engine, without a sound card."""

from array import array
from bisect import bisect_left
from math import cos, log10, pi, sin, sqrt
import struct
import sys
import wave

RATE = 48000
PEAK = 4096
CROSSING = 128
QUIET = 64
RECORDS = 8192
DATA = 60 + 16 * RECORDS
LIMIT = 24 * 1024 * 1024
SECOND = 1_000_000_000


def check(condition, message):
    if not condition:
        raise ValueError(message)


class Capture:
    def __init__(self, path):
        size = path.stat().st_size
        check(DATA <= size <= DATA + LIMIT, "Empty, truncated or oversized speaker WAV")
        with path.open("rb") as source:
            header = source.read(DATA)
        check(header[0:4] == b"RIFF" and header[8:16] == b"WAVEfmt "
              and header[36:40] == b"avot" and header[DATA - 8:DATA - 4] == b"data",
              "Expected a developer speaker WAV with submission times")
        length, failed, count = struct.unpack_from("<III", header, 40)
        check(not failed, "Speaker tap stopped early. Check the engine log for a limit or format change")
        check(length == DATA - 52 and 0 < count <= RECORDS
              and struct.unpack_from("<I", header, 4)[0] + 8 == size
              and struct.unpack_from("<I", header, DATA - 4)[0] + DATA == size,
              "Incomplete WAV header or submission table")
        self.times, self.frames = [], []
        end = 0
        for i in range(count):
            ns, offset, n = struct.unpack_from("<QII", header, 52 + 16 * i)
            check(ns > 0 and (not i or ns >= self.times[-1]) and offset == end
                  and 0 < n <= 16384 and n % 4 == 0, f"Bad submission {i}")
            self.times.append(ns)
            self.frames.append(offset // 4)
            end += n
        check(end + DATA == size, "Submission table does not cover the WAV")
        with wave.open(str(path), "rb") as wav:
            check(wav.getparams()[:4] == (2, 2, RATE, end // 4), "Expected 48 kHz stereo S16")
            samples = array("h", wav.readframes(end // 4))
        if sys.byteorder != "little":
            samples.byteswap()
        self.channels = samples[::2], samples[1::2]

    def index(self, ns):
        i = bisect_left(self.times, ns)
        check(i < len(self.times), "Recording ended before the measurement")
        return i


def rms(samples):
    return sqrt(sum(n * n for n in samples) / len(samples))


def level(samples, gain, label):
    measured = rms(samples)
    check(measured > 0, f"{label} is silent")
    db = 20 * log10(measured * sqrt(2) / PEAK)
    check(abs(db - 20 * log10(gain)) <= 0.5, f"{label} level {db:.3f} dB relative to fixture")
    return round(db, 3)


def frequency(samples):
    # Ignore the tiny dither around zero. Count full rising cycles and
    # measure their span rather than rounding the count to an integer Hz.
    crossings = []
    armed = False
    for i, sample in enumerate(samples):
        if sample < -CROSSING:
            armed = True
        if armed and sample > CROSSING:
            crossings.append(i)
            armed = False
    check(len(crossings) >= 2, "No measurable tone")
    return RATE * (len(crossings) - 1) / (crossings[-1] - crossings[0])


def opening_gap(samples):
    """Return the first frame of silence and the start of the sweep."""
    ms = RATE // 1000
    # Skipping 29 periods of 1024 frames leaves 1381 ms of tone.
    # Allow for 8 ms of marker loss and round up to a whole 5 ms window.
    quiet = [i for i in range(1300, len(samples) // ms, 5)
             if max(map(abs, samples[i * ms:(i + 5) * ms])) < QUIET]
    check(quiet and 1375 <= quiet[0] <= 2010, "Missing or interrupted half-second gap")
    check(len(quiet) * 5 == quiet[-1] + 5 - quiet[0], "Interrupted gap or unexpected silence after restart")
    # The windows depend on each channel's onset. Find the last audible
    # tone sample and the first audible sweep sample on either side.
    last = next(i for i in range(quiet[0] * ms - 1, -1, -1) if abs(samples[i]) >= QUIET)
    first = next((i for i in range((quiet[-1] + 5) * ms, len(samples)) if abs(samples[i]) >= QUIET), None)
    check(first is not None, "No sweep after opening gap")
    # The sweep starts with a zero before its first audible sample.
    gap, sweep = last + 1, first - 1
    check(485 * ms <= sweep - gap <= 510 * ms, f"Opening gap lasted {(sweep - gap) / ms:.3f} ms")
    return gap, sweep


def opening_continuity(samples, edge, gap):
    """A missing or repeated period shifts a 1 kHz tone relative to its preceding cycle."""
    cycle = RATE // 1000
    recovery = None
    for i in range(cycle, gap):
        if abs(samples[i] - samples[i - cycle]) <= PEAK * 0.08:
            continue
        # A cycle straddling the marker has two different amplitudes.
        if edge <= i < edge + cycle:
            continue
        if recovery is None:
            # Measure the grace from the marker so a clipped onset cannot move it.
            check(i + 1 >= edge + 1100 * cycle, "Opening tone discontinuity before recovery")
            recovery = i
        # One cut changes at most one cycle of adjacent-cycle comparisons.
        check(i - recovery < cycle, "Repeated or extended opening tone discontinuity")
    return recovery


def opening(capture, request):
    first = capture.index(request)
    ms = RATE // 1000
    starts, gaps, cuts = [], [], []
    markers, pitches, durations = [], [], []
    delay = 0
    for channel in capture.channels:
        # Use the same crossing threshold as frequency(). A valid marker's
        # first sample above zero can round to 256 or less at reduced gain.
        onset = next((i for i in range(capture.frames[first], len(channel)) if abs(channel[i]) > CROSSING), None)
        check(onset is not None, "No opening tone")
        starts.append(onset)
        packet = bisect_left(capture.frames, onset + 1) - 1
        delay = max(delay, (capture.times[packet] - request) / 1e6)
        check(delay <= 2000, f"First tone took {delay:.1f} ms")
        data = channel[onset:onset + 3200 * ms]
        check(len(data) == 3200 * ms, "Incomplete opening")
        # Find the gain change relative to the preceding cycle. Measuring
        # the first peak alone can reject an exact 108 ms marker.
        high = next((i for i, n in enumerate(data) if abs(n) > 3000), None)
        check(high is not None and high >= ms, "Opening marker cut or repeated")
        edge = next((i for i in range(max(ms, high - ms // 2), high + 1)
                     if abs(data[i] - data[i - ms]) > CROSSING), high)
        check(abs(edge - 100 * ms) <= 8 * ms, "Opening marker cut or repeated")
        level(data[25 * ms:85 * ms], 0.5, "opening marker")
        level(data[200 * ms:1200 * ms], 1, "opening")
        hz = frequency(data[200 * ms:1200 * ms])
        check(abs(hz - 1000) <= 1, f"Opening frequency {hz:.2f} Hz")
        last = bisect_left(capture.frames, onset + 1200 * ms) - 1
        check(all(capture.times[i + 1] - capture.times[i] <= SECOND // 10 for i in range(packet, last)),
              "More than 100 ms between opening tone submissions")
        gap, sweep = opening_gap(data)
        gaps.append(onset + gap)
        markers.append(edge / ms)
        pitches.append(hz)
        durations.append((sweep - gap) / ms)
        cut = opening_continuity(data, edge, gap)
        if cut is not None:
            cuts.append(onset + cut)
        for at in (50, 250, 450):
            band = data[sweep + (at - 20) * ms:sweep + (at + 20) * ms]
            measured = frequency(band)
            check(abs(measured - (500 + 4 * at)) < 40, f"Bad sweep at {at} ms: {measured:.1f} Hz")
    check(abs(starts[0] - starts[1]) <= 8 * ms, "Opening markers disagree between channels")
    check(abs(gaps[0] - gaps[1]) <= 5 * ms, "Opening gaps disagree between channels")
    check(not cuts or len(cuts) == 2 and abs(cuts[0] - cuts[1]) <= ms,
          "Opening recovery differs between channels")

    def worst(values, target):
        # Break ties by value so swapping channels leaves the report unchanged.
        return max(values, key=lambda value: (abs(value - target), value))

    return dict(start_ms=round(delay, 3), marker_ms=round(worst(markers, 100), 3),
                opening_hz=round(worst(pitches, 1000), 3), gap_ms=round(worst(durations, 500)))


def continuous(samples):
    """Fit the phase once. A missing or replayed Android period shifts it."""
    check(len(samples) == 60 * RATE, "Need 60 seconds of continuous tone")
    level(samples[:RATE], 1, "long tone")
    step = 2 * pi * 997 / RATE
    sine = [sin(i * step) for i in range(RATE)]
    cosine = [cos(i * step) for i in range(RATE)]
    a = 2 * sum(v * x for v, x in zip(samples, sine)) / RATE
    b = 2 * sum(v * x for v, x in zip(samples, cosine)) / RATE
    reference = [round(a * s + b * c) for s, c in zip(sine, cosine)]
    for second in range(60):
        block = samples[second * RATE:(second + 1) * RATE]
        error = max(abs(x - y) for x, y in zip(block, reference))
        check(error <= PEAK * 0.08, f"Tone discontinuity in second {second + 1}, peak error {error}")


def analyse(path, events):
    capture = Capture(path)
    result = opening(capture, events["request"])
    result["levels_db"] = {}
    for key, gain in (("half", 0.5), ("quarter", 0.25), ("mute", 0),
                      ("restore", 0.25), ("full", 1)):
        start = capture.frames[capture.index(events[key] + SECOND // 2)]
        levels = []
        for channel in capture.channels:
            segment = channel[start:start + RATE]
            check(len(segment) == RATE, f"Short {key} measurement")
            if gain:
                levels.append(level(segment, gain, key))
                check(abs(frequency(segment) - 997) < 1, f"Wrong frequency at {key}")
            else:
                check(not any(segment), "Mute did not produce digital silence")
        result["levels_db"][key] = levels or "digital silence"
    first = capture.index(events["full"] + 2 * SECOND)
    start = capture.frames[first]
    end = bisect_left(capture.frames, start + 60 * RATE)
    check(end < len(capture.frames), "Capture ended during long tone")
    intervals = [capture.times[i + 1] - capture.times[i] for i in range(first, end)]
    result["longest_submission_gap_ms"] = round(max(intervals) / 1e6, 3)
    check(max(intervals) <= SECOND // 10, "More than 100 ms between tone submissions")
    for channel in capture.channels:
        continuous(channel[start:start + 60 * RATE])
    result["continuous_frames"] = 60 * RATE
    return result
