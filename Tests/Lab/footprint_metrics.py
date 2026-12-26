"""Measurements for one avo-vmm process. No system-wide memory attribution."""

import ctypes
import json
import math
import re
import statistics
import struct
import time


class Process:
    """Darwin proc_info.h and mach_time.h. Task CPU times are Mach ticks."""

    TASK = struct.Struct("=6Q12i")  # proc_taskinfo
    FD = struct.Struct("=iI")       # proc_fdinfo

    def __init__(self, pid):
        self.pid = pid
        self.info = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_pidinfo
        self.info.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_uint64,
                              ctypes.c_void_p, ctypes.c_int)
        scale = (ctypes.c_uint32 * 2)()
        if ctypes.CDLL(None).mach_timebase_info(scale) or not all(scale):
            raise OSError("Cannot read the Mach clock scale")
        self.numer, self.denom = scale

    def read(self, flavour, buf=None):
        n = self.info(self.pid, flavour, 0, buf, ctypes.sizeof(buf) if buf is not None else 0)
        if n <= 0:
            raise OSError(ctypes.get_errno(), f"proc_pidinfo({self.pid}, {flavour}) failed")
        return n

    def sample(self):
        buf = ctypes.create_string_buffer(self.TASK.size)
        if self.read(4, buf) != self.TASK.size:  # PROC_PIDTASKINFO
            raise ValueError("Incomplete proc_taskinfo")
        now = time.monotonic_ns()
        task = self.TASK.unpack(buf.raw)
        ticks = task[2] + task[3]
        # PROC_PIDLISTFDS with no buffer returns a size estimate, not the count.
        while True:
            size = self.read(1)
            used = self.read(1, ctypes.create_string_buffer(size))
            if used < size:
                break
        if used % self.FD.size:
            raise ValueError("Incomplete proc_fdinfo")
        return dict(host_ns=now, cpu_ns=ticks * self.numer // self.denom,
                    rss_bytes=task[1], threads=task[15], fds=used // self.FD.size)


def physical(text, path):
    """Read the current kernel ledger in bytes. Never match the peak or a region total."""
    match = re.search(r"(?im)^\s*(?:phys_footprint|physical footprint|footprint)\s*[:=]?\s+"
                      r"([\d,]+)\s*(?:B|bytes)?\s*(?:\(.*\))?\s*$", text)
    if match:
        return int(match[1].replace(",", ""))

    def values(item):
        if isinstance(item, dict):
            for key, child in item.items():
                if key == "phys_footprint" and type(child) is int:
                    yield child
                else:
                    yield from values(child)
        elif isinstance(item, list):
            for child in item:
                yield from values(child)

    if path.is_file():
        readings = set(values(json.loads(path.read_text())))
        if len(readings) == 1:
            return readings.pop()
    raise ValueError("No unambiguous current phys_footprint in footprint -f bytes output")


class GPU:
    """The renderer writes a line at most every five seconds, and only on activity."""

    def __init__(self, log):
        self.log = log
        self.last = {}
        self.observed = None

    def sample(self, now):
        while True:
            pos = self.log.tell()
            line = self.log.readline()
            if not line.endswith(b"\n"):
                self.log.seek(pos)
                break
            match = re.search(rb"\[gpu\] ctx=(\d+) res=(\d+) blobs=(\d+) mapped=(\d+)MiB\b", line)
            if match:
                self.observed = now
                self.last = dict(zip(("contexts", "resources", "blobs", "mapped_mib"),
                                     map(int, match.groups())))
        if self.observed is None:
            return None
        return dict(self.last, age_s=round((now - self.observed) / 1e9, 3))


def counters(reply):
    fields = {}
    for word in reply.split():
        name, sep, value = word.partition("=")
        if not name or not sep or not value.isdigit() or name in fields:
            raise ValueError(f"Unexpected stats field {word!r}")
        fields[name] = int(value)
    if not fields:
        raise ValueError("No engine counters")
    return fields


def quantities(row):
    for key in ("footprint_bytes", "rss_bytes", "cpu_ns", "cpu_percent", "threads", "fds",
                "sample_ms", "interval_ms"):
        yield key, row[key]
    for key, value in (row["gpu"] or {}).items():
        yield "gpu." + key, value
    for key, value in row["stats"].items():
        yield "stats." + key, value


def summary(samples):
    columns = {}
    for row in samples:
        for name, value in quantities(row):
            columns.setdefault(name, []).append(value)
    result = {}
    for name, values in columns.items():
        values.sort()
        n = len(values)
        result[name] = dict(n=n, median=statistics.median(values),
                            p95=values[math.ceil(0.95 * n) - 1], maximum=values[-1])
    return result


def finish(report):
    phases = report["phases"]
    for phase in phases.values():
        phase["summary"] = summary(phase["samples"])
    if "return_idle" in phases:
        before = phases["idle"]["summary"]
        after = phases["return_idle"]["summary"]
        report["return_minus_idle"] = {
            name: {key: after[name][key] - before[name][key] for key in ("median", "p95", "maximum")}
            for name in before if name in after
        }
        if not after.get("stats.memory.reports", {}).get("maximum"):
            report["warnings"].append("No balloon reports observed with --return-free-memory")


def table(report):
    print("Phase        Quantity                Median          P95          Max")
    groups = [(name, phase["summary"]) for name, phase in report["phases"].items()]
    if "return_minus_idle" in report:
        groups.append(("on - off", report["return_minus_idle"]))
    for name, metrics in groups:
        for key, unit, scale in (("footprint_bytes", "Footprint MiB", 2**20),
                                 ("rss_bytes", "RSS MiB", 2**20), ("cpu_percent", "CPU %", 1),
                                 ("threads", "Threads", 1), ("fds", "Open descriptors", 1),
                                 ("gpu.resources", "GPU resources", 1), ("gpu.mapped_mib", "GPU mapped MiB", 1),
                                 ("stats.memory.returned_mib", "Returned MiB", 1)):
            if key in metrics:
                numbers = " ".join(f"{metrics[key][field] / scale:12.2f}"
                                   for field in ("median", "p95", "maximum"))
                print(f"{name:12} {unit:18} {numbers}")
    for warning in report["warnings"]:
        print("Warning:", warning)
