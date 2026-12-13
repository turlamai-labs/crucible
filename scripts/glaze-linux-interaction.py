#!/usr/bin/env python3
"""Actual packaged Glaze window interactions, via Linux AT-SPI only.

No direct API requests or injected JavaScript. This exercises the current
bench/verify development page, not the future complete desktop workflow.
"""
import argparse
import json
import subprocess
import time
from pathlib import Path

import pyatspi


def walk(node):
    yield node
    try:
        count = node.childCount
    except Exception:
        return
    for index in range(count):
        try:
            child = node.getChildAtIndex(index)
            if child is not None:
                yield from walk(child)
        except Exception:
            continue


def name(node):
    try:
        return node.name or ""
    except Exception:
        return ""


def role(node):
    try:
        return node.getRoleName()
    except Exception:
        return ""


def text(node):
    try:
        value = node.queryText()
        return value.getText(0, value.characterCount)
    except Exception:
        return ""


def wait_for(description, probe, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = probe()
        if value:
            return value
        time.sleep(0.15)
    raise AssertionError("timed out: " + description)


def window():
    for node in walk(pyatspi.Registry.getDesktop(0)):
        if role(node) == "frame" and name(node).startswith("FlashPilot"):
            return node


def button(frame, label):
    return wait_for(label, lambda: next(
        (n for n in walk(frame) if role(n) == "push button" and name(n) == label), None
    ))


def press(frame, label):
    node = button(frame, label)
    action = node.queryAction()
    if action.nActions < 1 or not action.doAction(0):
        raise AssertionError("AT-SPI click failed: " + label)


def visible(frame, *fragments):
    payload = "\n".join(name(n) + "\n" + text(n) for n in walk(frame))
    return all(fragment in payload for fragment in fragments)


def snapshot(frame):
    return [{"role": role(n), "name": name(n), "text": text(n)} for n in walk(frame)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--plan", required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    trace = []
    frame = None

    def check(action, *fragments):
        press(frame, action)
        wait_for(action + " result", lambda: visible(frame, *fragments))
        trace.append({"action": action, "assertions": list(fragments)})

    try:
        frame = wait_for("packaged FlashPilot window", window)
        check("Refresh status", "FlashPilot sim-ecu", "Ready · simulator", "Simulator status refreshed.")
        check("Validate bench", "transport.alive", '"passed": true')
        check("Read simulated DTCs", '"dtcs":', '"ok": true')
        # Exercise the documented keyboard navigation rather than depend on
        # WebKitGTK's AT-SPI action dispatch for this focus-changing button.
        nav = button(frame, "Plans")
        if not nav.queryComponent().grabFocus():
            raise AssertionError("could not focus Plans navigation")
        wait_for("focused Plans navigation",
                 lambda: nav.getState().contains(pyatspi.STATE_FOCUSED))
        subprocess.run(["xdotool", "key", "--clearmodifiers", "Return"],
                       check=True, timeout=5)
        # WebKitGTK exposes the list's accessible name rather than the
        # decorative heading. Verify the new view and its actual fixture.
        def plans_ready():
            nodes = list(walk(frame))
            return (any(role(n) == "heading" and name(n) == "Plans" for n in nodes)
                    and any(name(n) == "Bundled simulator plans" for n in nodes)
                    and any(role(n) == "toggle button" and name(n).startswith("plan.sim.json")
                            for n in nodes))
        wait_for("Plans result", plans_ready)
        trace.append({"action": "Plans", "input": "native keyboard Return",
                      "assertions": ["Plans heading", "Bundled simulator plans", "plan.sim.json toggle"]})
        check("Verify without ECU contact", "passed", "Fingerprint:")
        field = wait_for("local plan path field", lambda: next(
            (n for n in walk(frame) if name(n) == "Local plan path"
             and role(n) in ("text", "entry")), None
        ))
        def enter_path(value):
            # WebKitGTK exposes the HTML input as an AT-SPI entry but the
            # EditableText interface can be absent. Focus that exact entry
            # through accessibility, then use native X11 keyboard events.
            if not field.queryComponent().grabFocus():
                raise AssertionError("could not focus plan path field")
            wait_for("focused plan field",
                     lambda: field.getState().contains(pyatspi.STATE_FOCUSED))
            subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a"], check=True, timeout=5)
            subprocess.run(["xdotool", "type", "--clearmodifiers", "--", value], check=True, timeout=10)
            wait_for("entered plan path", lambda: text(field) == value)

        enter_path(args.plan + ".missing")
        check("Verify without ECU contact", "plan-unreadable")
        enter_path(args.plan + ".invalid")
        check("Verify without ECU contact", "plan-invalid")
        enter_path(args.plan)
        check("Verify without ECU contact", "passed", "Fingerprint:")
        check("Evidence", '"verificationId":', '"ok": true')
    except Exception:
        if frame is not None:
            print("AT-SPI failure snapshot:", json.dumps(snapshot(frame), ensure_ascii=False), flush=True)
        raise
    finally:
        (args.output / "interaction-trace.json").write_text(
            json.dumps({"platform": "linux", "scope": "packaged bench, plan verification and evidence views",
                        "completed": len(trace) == 9, "actions": trace}, indent=2),
            encoding="utf-8"
        )
        if frame is not None:
            (args.output / "accessibility.json").write_text(
                json.dumps(snapshot(frame), ensure_ascii=False, indent=2), encoding="utf-8"
            )


if __name__ == "__main__":
    main()
