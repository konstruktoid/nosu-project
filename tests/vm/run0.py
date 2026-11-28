"""Run a command on a pseudo-terminal and answer one polkit password prompt.

Usage: run0.py PASSWORD_FILE COMMAND [ARG...]

Exits with the command's status, or 97 when it never asked for a password.
"""

import os
import pty
import select
import signal
import sys
import time

NO_PROMPT = 97
PROMPT = b"Password:"
TIMEOUT = 600


def main() -> int:
    """Drive the command and return its exit status."""
    with open(sys.argv[1], "rb") as handle:
        password = handle.readline().rstrip(b"\n")
    command = sys.argv[2:]

    pid, terminal = pty.fork()
    if pid == 0:
        os.execvp(command[0], command)

    seen = b""
    answered = False
    deadline = time.monotonic() + TIMEOUT
    while True:
        ready, _, _ = select.select([terminal], [], [], max(0, deadline - time.monotonic()))
        if not ready:
            os.kill(pid, signal.SIGKILL)
            break
        try:
            data = os.read(terminal, 4096)
        except OSError:
            break
        if not data:
            break
        os.write(sys.stdout.fileno(), data)
        if not answered:
            seen += data
            if PROMPT in seen:
                os.write(terminal, password + b"\n")
                answered = True

    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    return status if answered else NO_PROMPT


if __name__ == "__main__":
    sys.exit(main())
