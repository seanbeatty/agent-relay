"""File helpers: atomic_write and read_json.
Stdlib only, no work at import time."""
import json
import os
import tempfile
import time

def atomic_write(path, data, mode=None):
    """Write `data` (str as UTF-8, or bytes) to `path` via temp file + fsync + rename in
    the same directory. Resolves symlinks first (os.replace on a link would swap the link
    for a plain file), creates the directory, removes the temp file on failure.
    `mode`, if given, is always applied; otherwise an existing file keeps its mode and a new one gets the umask default.
    Bytes are written as given (no newline translation). The temp file is named
    <base>.tmp.<random> in the target dir."""
    real = os.path.realpath(path)
    d = os.path.dirname(real)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix="%s.tmp." % os.path.basename(real), dir=d)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data.encode("utf-8") if isinstance(data, str) else data)
            fh.flush()
            os.fsync(fh.fileno())
        if mode is None:
            try:
                mode = os.stat(real).st_mode & 0o7777
            except OSError:
                um = os.umask(0)
                os.umask(um)
                mode = 0o666 & ~um
        os.chmod(tmp, mode)
        os.replace(tmp, real)
        tmp = None
    finally:
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def read_json(path, default=None):
    """The JSON value in `path`, or `default` if it is missing, unreadable or not JSON."""
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default
