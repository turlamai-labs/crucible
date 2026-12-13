#!/usr/bin/env python3
"""Reject active dependencies on the retired carrier; preserve historical notices."""
import re
import subprocess
from pathlib import Path

paths = subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0")
forbidden = re.compile(r"^(?:macos-host/|windows/|linux/|scripts/e2e/|scripts/acceptance/|rivet[^/]*\.rktd$|rivet-schema\.json$|app/backend\.rkt$|tests/backend-wire-test\.rkt$)")
dependency = re.compile(r"(?i)(?:github\.com[/:]turlamai/rivet(?:\.git)?|uses:\s*turlamai/rivet/|raco\s+rivet\b|\brivet/(?:backend|protocol|resources)\b|app/backend\.rkt|rivet-schema\.json|rivet(?:-acceptance)?\.rktd)")
errors = []
for path in filter(None, paths):
    if forbidden.search(path):
        errors.append(path)
    if path == "scripts/check-desktop-carrier.py":
        continue
    if path.startswith((".github/workflows/", "app/", "host/", "racket/", "scripts/", "tests/")) and Path(path).suffix in {".rkt", ".rktd", ".yml", ".yaml", ".sh", ".py", ".ps1", ".swift", ".json"}:
        for lineno, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
            if dependency.search(line):
                errors.append(f"{path}:{lineno}: {line.strip()}")
if errors:
    raise SystemExit("Retired carrier reference:\n" + "\n".join(errors))
print("Only the Glaze desktop carrier remains in active source and build paths.")
