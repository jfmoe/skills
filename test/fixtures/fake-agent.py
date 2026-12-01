#!/usr/bin/env python3
"""A stand-in for an interactive agent that reports its state with OSC 7501.

Usage: fake-agent.py [--flags...] [startup]

Prints ARGS: <its arguments> first; arguments starting with - are otherwise ignored.
  idle (default)  report idle and wait for a message
  slow            report working for 1.5 s first, as Codex does while it starts
  trust           report blocked (permission) until Enter; Escape exits
  signin          report blocked (auth) for 1.5 s, as agy does while it signs in
  hidden          show a trust prompt without any status until Enter, as Codex 0.172 does
  hidden2         show two such prompts in a row, as Codex does with trust, then hooks review
  child           report working, with the trust prompt as a blocked child record until Enter,
                  then keep working for 1.5 s, as Codex does while it starts
  silent          never report a status
  crash           exit 7 at once

A message is the text submitted with Enter; pasted text may span lines. Each message
prints GOT <lines> and TYPED: <the part that arrived as keystrokes>. Messages:
  work SECONDS [done|error|blocked|blocked2|question|exit:N]
                  work, then end that way. blocked asks for permission until Enter,
                  blocked2 asks twice, question waits for a typed answer. Escape while working interrupts, reports idle and
                  puts the message back in the input; ctrl+u clears a line of it.
  exit N          exit with code N
  ignore          print IGNORED and report nothing
  print N         print LINE 1 .. LINE N and a status bar of box-drawing characters, report done
  anything else   work briefly, print REPLY: <text>, report done
"""
import base64
import os
import select
import sys
import termios
import time
import tty

IN = sys.stdin.fileno()


def report(state, **keys):
    pairs = [f"state={state}", "app=fake"]
    for k, v in keys.items():
        if k == "msg":
            v = base64.b64encode(v.encode()).decode()
        pairs.append(f"{k}={v}")
    sys.stdout.write("\x1b]7501;" + ":".join(pairs) + "\x1b\\")
    sys.stdout.flush()


def say(text):
    sys.stdout.write(text + "\r\n")
    sys.stdout.flush()


def key(timeout=None):
    """Return the next input byte as str, or None after timeout."""
    ready, _, _ = select.select([IN], [], [], timeout)
    if not ready:
        return None
    b = os.read(IN, 1)
    if not b:
        sys.exit(0)
    return b.decode("latin-1")


def escape_sequence():
    seq = ""
    while True:
        c = key(0.05)
        if c is None:
            return seq
        seq += c
        if c == "~":
            return seq


typed = ""  # the text of the last message that arrived as keystrokes, not pasted


def read_message(msg=""):
    """Return the submitted text, or None on a bare Escape. msg is text already in the input."""
    global typed
    pasting, typed = False, ""
    while True:
        c = key()
        if c is None:
            continue
        if c == "\x1b":
            seq = escape_sequence()
            if seq == "[200~":
                pasting = True
            elif seq == "[201~":
                pasting = False
            elif seq == "" and not pasting:
                return None
        elif c == "\x15":  # ctrl+u: clear the current line, or join an empty one to the last
            msg = msg[:-1] if msg.endswith("\n") else msg[: msg.rfind("\n") + 1]
        elif c in ("\r", "\n"):
            if pasting:
                msg += "\n"
            else:
                return msg
        else:
            msg += c
            if not pasting:
                typed += c


def wait_enter():
    while key() not in ("\r", "\n"):
        pass


def work(seconds):
    """Work for seconds; return False if Escape interrupts."""
    report("working")
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if key(0.05) == "\x1b" and escape_sequence() == "":
            return False
    return True


def ask(n):
    report("blocked", kind="permission", msg=f"approve fake step {n}")
    say(f"BLOCKED {n}")
    wait_enter()


def main():
    modes = [a for a in sys.argv[1:] if not a.startswith("-")]
    startup = modes[0] if modes else "idle"
    sys.stdout.write("\x1b[?2004h")
    say("ARGS: " + " ".join(sys.argv[1:]))
    if startup == "crash":
        say("fake agent crashed")
        sys.exit(7)
    if startup == "slow":
        report("working")
        time.sleep(1.5)
    if startup == "signin":
        report("blocked", kind="auth", msg="Sign in required")
        time.sleep(1.5)
    if startup in ("hidden", "hidden2"):
        say("Trust this folder? Enter = yes")
        wait_enter()
    if startup == "hidden2":
        say("Review hooks? Enter = trust all")
        wait_enter()
    if startup == "child":
        report("working")
        report("blocked", id="startup/trust", kind="permission", msg="trust this folder")
        say("Trust this folder? Enter = yes")
        wait_enter()
        report("clear", id="startup/trust")
        time.sleep(1.5)  # still starting: the root record stays working
    if startup == "trust":
        report("blocked", kind="permission", msg="trust this folder")
        say("Trust this folder? Enter = yes, Escape = exit")
        while True:
            c = key()
            if c == "\x1b":
                sys.exit(0)
            if c in ("\r", "\n"):
                break
    if startup != "silent":
        report("idle")
    restored = ""
    while True:
        msg = read_message(restored)
        restored = ""
        if msg is None:
            continue
        say(f"GOT {len(msg.splitlines()) or 1} lines: " + msg.replace("\n", "|"))
        say("TYPED: " + typed)
        words = msg.split()
        cmd = words[0] if words else ""
        if cmd == "work":
            seconds = float(words[1]) if len(words) > 1 else 1
            end = words[2] if len(words) > 2 else "done"
            if not work(seconds):
                say("INTERRUPTED")
                restored = msg  # like Claude Code, put the interrupted message back in the input
                report("idle")
                continue
            if end.startswith("exit:"):
                say("EXITING")
                sys.exit(int(end[5:]))
            if end == "question":
                report("blocked", kind="question", msg="which colour?")
                say("QUESTION: which colour?")
                say("ANSWER: " + (read_message() or ""))
                work(0.3)
            for n in range({"blocked": 1, "blocked2": 2}.get(end, 0)):
                ask(n + 1)
                work(0.3)
            if end == "error":
                say("FAILED")
                report("error")
            else:
                say("WORKED")
                report("done")
        elif cmd == "exit":
            sys.exit(int(words[1]) if len(words) > 1 else 0)
        elif cmd == "ignore":
            say("IGNORED")
        elif cmd == "print":
            for i in range(1, int(words[1]) + 1):
                say(f"LINE {i}")
            say("────────────")
            report("done")
        else:
            work(0.2)
            say("REPLY: " + msg)
            report("done")


if __name__ == "__main__":
    saved = termios.tcgetattr(IN)
    tty.setraw(IN)
    try:
        main()
    finally:
        termios.tcsetattr(IN, termios.TCSADRAIN, saved)
