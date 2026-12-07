#!/usr/bin/env python3
"""Stand-in for an agent prompt: enables bracketed paste (as Claude Code and
Codex do), puts the terminal in raw mode, and logs every byte it receives to
the file given as argv[1], so a test can compare it with what Munja sent.
Ctrl-D quits. Never acts on Return."""
import os, sys, termios, tty

out = open(sys.argv[1], "ab", buffering=0)   # append: the test truncates between runs
fd = sys.stdin.fileno()
saved = termios.tcgetattr(fd)
tty.setraw(fd)
w = sys.stdout.write
w("\x1b[?2004h")                      # bracketed paste on
w("paste-echo: waiting for a paste (ctrl-d quits)\r\n")
sys.stdout.flush()
try:
    while True:
        data = os.read(fd, 65536)
        if not data or data == b"\x04":
            break
        out.write(data)
        w(repr(data)[:400] + "\r\n")
        sys.stdout.flush()
finally:
    w("\x1b[?2004l")
    termios.tcsetattr(fd, termios.TCSADRAIN, saved)
