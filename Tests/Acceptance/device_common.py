"""Shared expectations for device checks."""

from frames import Unavailable
from protocol import Rejected, require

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
