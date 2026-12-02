#!/usr/bin/env python3
"""Keep generation and Xcode on one reviewed set of dependency revisions.

The shared packages carry their own Package.resolved (what `swift build` and `swift test` use); an app's
Configuration/Package.resolved is what Xcode uses. Every pin the shared packages hold must be the app's pin too.
"""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import HTTP_PACKAGE, PACKAGE, ROOT, generation  # noqa: E402

xcode = json.loads((ROOT / "Configuration/Package.resolved").read_text())
locked = {p["identity"]: p["state"] for p in xcode["pins"]}
for package in [PACKAGE] + ([HTTP_PACKAGE] if generation().get("http") else []):
    for pin in json.loads((package / "Package.resolved").read_text())["pins"]:
        if locked.get(pin["identity"]) != pin["state"]:
            raise SystemExit(f"Xcode's lock ({ROOT.name}/Configuration/Package.resolved) and Packages/{package.name}'s differ for "
                             f"{pin['identity']}. Resolve and commit both locks together.")
