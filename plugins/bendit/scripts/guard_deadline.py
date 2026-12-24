"""guard_deadline -- every bendit guard refuses when it runs out of time.

Claude Code stops a hook at its timeout (10 s in hooks.json) and reads that
as a NON-blocking error: the call runs unguarded. The agent could force it --
`cd d && ` 3000 times took the Bash guard 27 s (final security review, I2).
So each guard starts this watchdog first: past DEADLINE seconds it writes a
plain refusal straight to stderr and ends the process with exit 2, whatever
the guard was doing (a thread: it does not need the guard's code to yield,
and it leaves SIGALRM to the guards' own per-glob alarms).
"""
from __future__ import annotations

import os
import threading

DEADLINE = 7.0   # below the 10 s hook timeout, above the push check's 6 s git budget


def start(guard: str, seconds: float = DEADLINE) -> threading.Timer:
    def refuse() -> None:
        try:
            os.write(2, (f'BLOCKED by bendit: {guard} could not finish checking this call within '
                         f'{seconds:g} seconds (Claude Code stops it at 10 and would then let the call '
                         f'run unchecked), so it refuses. Split the command into shorter ones.\n').encode())
        finally:
            os._exit(2)
    t = threading.Timer(seconds, refuse)
    t.daemon = True
    t.start()
    return t
