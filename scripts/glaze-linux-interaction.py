#!/usr/bin/env python3
"""Actual packaged Glaze window interactions, via Linux AT-SPI and native X11 input.

No direct API requests or injected JavaScript. This exercises the current
bench/verify/evidence workflow, not real ECU flashing.
"""
import argparse
import json
import shutil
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


def native_dialog(title):
    # This driver runs on a dedicated Xvfb display. Zenity is a child
    # process rather than a window belonging to the packaged WebView.
    result = subprocess.run(["xdotool", "search", "--onlyvisible", "--name",
                             "^" + title + "$"], capture_output=True, text=True, timeout=5)
    ids = result.stdout.split()
    return ids[0] if len(ids) == 1 else None


def dialog_key(window_id, title, *keys):
    if native_dialog(title) != window_id:
        raise AssertionError("native dialog identity changed: " + title)
    subprocess.run(["xdotool", "windowfocus", "--sync", window_id], check=True, timeout=5)
    focus = subprocess.check_output(["xdotool", "getwindowfocus"], text=True, timeout=5).strip()
    if focus != window_id or native_dialog(title) != window_id:
        raise AssertionError("native dialog lost focus: " + title)
    subprocess.run(["xdotool", "key", "--clearmodifiers", *keys], check=True, timeout=5)


def dialog_accessibility(title):
    for app in pyatspi.Registry.getDesktop(0):
        for node in app:
            if name(node) == title and node.getState().contains(pyatspi.STATE_SHOWING):
                return node
    return None


def choose_dialog_path(window_id, title, path):
    # Ctrl+L may open the GTK location entry asynchronously. Wait for its
    # actual focus before typing, and for the exact path before submission.
    dialog_key(window_id, title, "ctrl+l")
    def focused_entry():
        root = dialog_accessibility(title)
        if root is not None:
            return next((n for n in walk(root) if role(n) in ("text", "entry")
                         and n.getState().contains(pyatspi.STATE_FOCUSED)), None)
        return None
    entry = wait_for("focused native location entry", focused_entry)
    if native_dialog(title) != window_id:
        raise AssertionError("native dialog changed before path input")
    # GTK's location entry can preserve an autocompleted suffix even
    # after Ctrl+A + synthetic typing. Set the actual native editable
    # control through AT-SPI, then require exact independent readback.
    editable = entry.queryEditableText()
    if not editable.setTextContents(str(path)):
        raise AssertionError("native location entry rejected text")
    wait_for("exact native location readback", lambda: text(entry) == str(path))
    if native_dialog(title) != window_id:
        raise AssertionError("native dialog changed before path submission")
    # Do not refocus the top-level window after typing: that can move focus
    # out of the GTK location editor. Return is sent once to the verified
    # focused editor. If the chooser remains, capture it rather than retry.
    if not entry.getState().contains(pyatspi.STATE_FOCUSED):
        raise AssertionError("native location editor lost focus")
    subprocess.run(["xdotool", "key", "--clearmodifiers", "Return"], check=True, timeout=5)
    wait_for("native dialog closed after selection", lambda: native_dialog(title) is None)


def displayed_verification(frame):
    # Compare the actual rendered JSON through AT-SPI. Do not query the
    # backend or reconstruct its result from the input fixture.
    for node in walk(frame):
        for value in (text(node), name(node)):
            if not value.strip().startswith("{"):
                continue
            try:
                result = json.loads(value)
            except (TypeError, ValueError):
                continue
            if (isinstance(result, dict) and result.get("verificationId")
                    and result.get("ok") is True and result.get("fingerprint")):
                return result
    return None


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
        # Exercise the documented keyboard navigation. WebKitGTK exposes
        # the list's accessible name rather than its decorative heading.
        def go_to_plans():
            nav = button(frame, "Plans")
            if not nav.queryComponent().grabFocus():
                raise AssertionError("could not focus Plans navigation")
            wait_for("focused Plans navigation",
                     lambda: nav.getState().contains(pyatspi.STATE_FOCUSED))
            subprocess.run(["xdotool", "key", "--clearmodifiers", "Return"],
                           check=True, timeout=5)
            def plans_ready():
                nodes = list(walk(frame))
                return (any(role(n) == "heading" and name(n) == "Plans" for n in nodes)
                        and any(name(n) == "Bundled simulator plans" for n in nodes)
                        and any(role(n) == "toggle button" and name(n).startswith("plan.sim.json")
                                for n in nodes))
            wait_for("Plans result", plans_ready)
            trace.append({"action": "Plans", "input": "native keyboard Return",
                          "assertions": ["Plans heading", "Bundled simulator plans", "plan.sim.json toggle"]})

        go_to_plans()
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
        before = wait_for("displayed verification JSON", lambda: displayed_verification(frame))
        go_to_plans()

        def read_path_field():
            return next((text(n) for n in walk(frame) if name(n) == "Local plan path"
                         and role(n) in ("text", "entry")), None)

        before_path = wait_for("retained local plan path", read_path_field)
        if Path(before_path).resolve() != Path(args.plan).resolve():
            raise AssertionError("local path not retained on returning to Plans")

        open_title = "Choose a FlashPilot plan"
        press(frame, "Choose plan")
        opened = wait_for("unique native open dialog", lambda: native_dialog(open_title))
        dialog_key(opened, open_title, "Escape")
        wait_for("native picker cancellation", lambda: visible(
            frame, "Plan selection cancelled; the current selection is unchanged."))
        if read_path_field() != before_path:
            raise AssertionError("picker cancellation changed selection")
        trace.append({"action": "Choose plan / cancel",
                      "assertions": ["native cancel", "unchanged selected path"]})

        chosen = Path(args.plan).resolve().with_name("chosen-plan.json")
        if chosen.exists():
            raise AssertionError("expected a fresh chosen plan")
        shutil.copyfile(args.plan, chosen)
        press(frame, "Choose plan")
        opened = wait_for("unique native open dialog", lambda: native_dialog(open_title))
        choose_dialog_path(opened, open_title, chosen)
        wait_for("native selected path readback", lambda: read_path_field() == str(chosen))
        wait_for("new selection invalidates verification", lambda: visible(frame, "No plan verified yet."))
        trace.append({"action": "Choose plan / open",
                      "assertions": ["exact selected path", "previous verification cleared"]})

        check("Verify without ECU contact", "passed", "Fingerprint:")
        check("Evidence", '"verificationId":', '"ok": true')
        displayed = wait_for("new displayed verification JSON", lambda: displayed_verification(frame))
        if (displayed["verificationId"] == before["verificationId"]
                or Path(displayed["file"]).resolve() != chosen):
            raise AssertionError("verification did not bind to the newly selected plan")
        (args.output / "displayed-verification.json").write_text(
            json.dumps(displayed, ensure_ascii=False, indent=2), encoding="utf-8")
        target = (args.output / "packaged-verification.json").resolve()
        if target.exists():
            raise AssertionError("expected fresh export destination")
        save_title = "Export verification evidence"
        press(frame, "Export verification evidence")
        saved = wait_for("unique native save dialog", lambda: native_dialog(save_title))
        dialog_key(saved, save_title, "Escape")
        wait_for("native export cancellation", lambda: visible(frame, "Export cancelled. No file was written."))
        if target.exists():
            raise AssertionError("cancelled export created evidence")
        trace.append({"action": "Export verification evidence / cancel",
                      "assertions": ["native cancel", "no output file"]})

        press(frame, "Export verification evidence")
        saved = wait_for("unique native save dialog", lambda: native_dialog(save_title))
        choose_dialog_path(saved, save_title, target)
        wait_for("native evidence saved", lambda: visible(frame, "Verification evidence exported."))
        wait_for("actual evidence file", target.is_file)
        trace.append({"action": "Export verification evidence / save",
                      "assertions": ["native save", "exact selected output file"]})
    except Exception:
        if frame is not None:
            print("AT-SPI failure snapshot:", json.dumps(snapshot(frame), ensure_ascii=False), flush=True)
        for title in ("Choose a FlashPilot plan", "Export verification evidence"):
            root = dialog_accessibility(title)
            if root is not None:
                rows = snapshot(root)
                print("Native dialog failure snapshot:", title,
                      json.dumps(rows, ensure_ascii=False), flush=True)
                (args.output / ("native-dialog-" + ("open" if title.startswith("Choose") else "save") + ".json")).write_text(
                    json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf-8")
        raise
    finally:
        (args.output / "interaction-trace.json").write_text(
            json.dumps({"platform": "linux", "scope": "packaged bench, plan verification and native open/save journey",
                        "completed": len(trace) == 16, "actions": trace}, indent=2),
            encoding="utf-8"
        )
        if frame is not None:
            (args.output / "accessibility.json").write_text(
                json.dumps(snapshot(frame), ensure_ascii=False, indent=2), encoding="utf-8"
            )


if __name__ == "__main__":
    main()
