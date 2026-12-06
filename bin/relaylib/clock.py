"""Timestamps. Stdlib only, no work at import time."""
import time


def id_stamp(t=None):
    """The timestamp prefix of a message id, 20261122T180504, in UTC so ids sort the same on every host
    whatever its time zone. (Ids made before 2026-11-22 used the sender's local time.)"""
    return time.strftime("%Y%m%dT%H%M%S", time.gmtime(t))


def now_iso_local_offset():
    """2026-07-01T05:34:56-0700 (machine-local time, seconds, %z offset without colon).
    Used for receipts and bridge records."""
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")
