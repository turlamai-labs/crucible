"""Drive actual Zenity dialogs; never mock their returned paths."""
import pathlib
import queue
import subprocess
import sys
import threading
import time

import pyatspi

ROOT = pathlib.Path(__file__).resolve().parents[1]
OUTPUT = pathlib.Path(sys.argv[1]).resolve()
OUTPUT.mkdir(parents=True, exist_ok=True)
TITLE = "Export verification evidence"
messages = queue.Queue()
log = OUTPUT / "native-dialog.log"

def walk(node, depth=0):
    if depth > 20:
        return
    yield node
    try:
        for child in node:
            if child is not None:
                yield from walk(child, depth + 1)
    except Exception:
        return

def wait(label, probe, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            result = probe()
            if result is not None:
                return result
        except Exception:
            pass
        time.sleep(0.15)
    raise RuntimeError("timed out: " + label)

def dialog():
    for app in pyatspi.Registry.getDesktop(0):
        for node in app:
            if node.name == TITLE and node.getState().contains(pyatspi.STATE_SHOWING):
                return node
    return None

def dump(root):
    return "\n".join(f"{n.getRoleName()} {n.name!r}" for n in walk(root))

proc = subprocess.Popen(
    ["racket", str(ROOT / "scripts/glaze-dialog-smoke.rkt"), str(OUTPUT)],
    cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    bufsize=1,
)
def read_log():
    with log.open("w", encoding="utf-8") as out:
        for line in proc.stdout:
            out.write(line)
            out.flush()
            print(line.rstrip(), flush=True)
            messages.put(line.rstrip())
threading.Thread(target=read_log, daemon=True).start()

def phase(expected):
    def probe():
        while not messages.empty():
            if messages.get_nowait() == expected:
                return True
        if proc.poll() is not None:
            raise RuntimeError(f"driver exited {proc.returncode}")
        return None
    wait(expected, probe)

active = None
try:
    phase("dialog-case: cancel")
    # Locate the actual dialog by exact title in the isolated Xvfb display.
    def native_window():
        result = subprocess.run(["xdotool", "search", "--onlyvisible", "--name",
                                 "^" + TITLE + "$"], capture_output=True, text=True)
        ids = result.stdout.split()
        return ids[0] if len(ids) == 1 else None
    window = wait("unique native cancel window", native_window)
    subprocess.run(["xdotool", "windowfocus", "--sync", window], check=True, timeout=5)
    subprocess.run(["xdotool", "key", "--clearmodifiers", "Escape"], check=True, timeout=5)
    phase("dialog-case: save")
    # The Racket phase is printed only after the previous Zenity process
    # has returned and cancellation was checked. X11 may reuse resource
    # IDs, so a different XID is neither necessary nor reliable.
    active = None
    window = wait("unique native save window", native_window)
    subprocess.run(["xdotool", "windowfocus", "--sync", window], check=True, timeout=5)
    # Use the actual GTK file chooser keyboard path. No AT-SPI cached
    # objects or direct injection of a dialog return value are required.
    # Ctrl+L focuses the location/name entry; type the exact absolute path.
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+l"], check=True, timeout=5)
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a"], check=True, timeout=5)
    subprocess.run(["xdotool", "type", "--clearmodifiers",
                    str(OUTPUT / "native-evidence.json")], check=True, timeout=5)
    subprocess.run(["xdotool", "key", "--clearmodifiers", "Return"], check=True, timeout=5)
    # The integration process verifies the actual selected output path
    # and every byte of the immutable snapshot before marking complete.
    phase("dialog-case: complete")
    if proc.wait(timeout=10) != 0:
        raise RuntimeError("native dialog test failed")
    if not (OUTPUT / "dialog-report.json").is_file():
        raise RuntimeError("missing dialog evidence")
except Exception:
    try:
        active = dialog()
        if active is not None:
            (OUTPUT / "failure-accessibility.txt").write_text(dump(active), encoding="utf-8")
    except Exception:
        pass
    raise
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
