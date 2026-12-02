"""The app a gate script is checking, and the shared packages beside it.

ROOT is the app's folder: MACAPP_ROOT when a wrapper sets it, else the folder the script was run from.
"""
import json
import os
from pathlib import Path
import sys

TOOLS = Path(__file__).resolve().parent
MONOREPO = TOOLS.parent.parent
PACKAGE = MONOREPO / "Packages/AppAutomation"
HTTP_PACKAGE = MONOREPO / "Packages/AppAutomationHTTP"
ROOT = Path(os.environ.get("MACAPP_ROOT") or Path.cwd()).resolve()


def generation():
    """API/generation.json: coreModule, cliName, and whether the app serves HTTP."""
    path = ROOT / "API/generation.json"
    if not path.is_file():
        sys.exit(f"{ROOT} has no API/generation.json; run this from an app folder, or set MACAPP_ROOT.")
    return json.loads(path.read_text())
