"""Run a command on a pseudo-terminal and answer one polkit password prompt.

Usage: run0.py PASSWORD_FILE COMMAND [ARG...]

Exits with the command's status, 97 when it never asked for a password, or 98 when it was killed.
"""

import os
import pty
import select
import signal
import sys
import termios
import time

NO_PROMPT = 97
KILLED = 98
PROMPT = b"Password:"
TIMEOUT = 600


def echo_disabled(terminal: int, deadline: float) -> bool:
    """Wait for the prompting program to disable echo, which discards earlier input."""
    while termios.tcgetattr(terminal)[3] & termios.ECHO:
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.05)
    return True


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
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([terminal], [], [], remaining)[0]:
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
                if not echo_disabled(terminal, deadline):
                    os.kill(pid, signal.SIGKILL)
                    break
                os.write(terminal, password + b"\n")
                answered = True

    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    if status < 0:
        return KILLED
    return status if answered else NO_PROMPT


if __name__ == "__main__":
    sys.exit(main())
