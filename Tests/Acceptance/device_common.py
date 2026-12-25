"""Shared expectations for device checks."""

import json
from pathlib import Path

from frames import Unavailable
from protocol import Rejected, require

CONTRACT = Path(__file__).resolve().parents[2] / "Android/GuestService/protocol.json"
OPERATIONS = json.loads(CONTRACT.read_text(encoding="utf-8"))["operations"]

SAFE, RESTORE, HUMAN, STOP = "safe", "restore", "interactive", "destructive"
SERVICE = "org.local.emulatte.guest"
ROOT = dict(id="test", name="Empty", directory=True, size=0, modified=0, writable=False)


def need(value, reason):
    if not value:
        raise Unavailable(reason)
    return value


def fields(data, **types):
    for key, kind in types.items():
        require(type(data.get(key)) is kind, f"Expected {key} as {kind.__name__}, got {data.get(key)!r}")
    return data


def refused(action, code=None):
    try:
        action()
    except Rejected as error:
        require(error.code == code, f"Expected code {code}, got {error.code}: {error}")
        return f"{error.code or 'rejected'}: {error}"
    raise ValueError(f"Expected rejection ({code or 'no code'}), got success")


def check_shape(value, shape, path):
    """Check required fields and element types. Ignore extra reply fields."""
    if isinstance(shape, dict):
        require(isinstance(value, dict), f"Expected an object at {path}")
        for field, child in shape.items():
            name = field.rstrip("?")
            if field.endswith("?") and name not in value:
                continue
            require(name in value, f"Missing {path}.{name}")
            check_shape(value[name], child, f"{path}.{name}")
    elif isinstance(shape, list):
        require(isinstance(value, list), f"Expected an array at {path}")
        for index, item in enumerate(value):
            check_shape(item, shape[0], f"{path}[{index}]")
    elif shape != "any":
        types = {"integer": (int,), "number": (int, float), "boolean": (bool,), "string": (str,)}
        require(type(value) in types[shape], f"Expected {shape} at {path}, got {type(value).__name__}")


def checked_reply(op, reply):
    check_shape(reply, OPERATIONS[op]["reply"], op)
    return reply
