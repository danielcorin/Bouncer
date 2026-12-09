#!/usr/bin/env python3
"""Put freshly generated sources in place (`--write`), or compare them with the committed ones (`--check`).

The committed generated files are the only record: the gate's `generated` step runs the generators again and fails
when their output differs, so a spec edited without regenerating, or a generated file edited by hand, can't land.
There is no stored hash of the inputs to keep in step (one more file every operation changed, on which two chats
adding operations always collided).
"""
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import ROOT  # noqa: E402
DIRECTORIES = [Path(p) for p in ("Sources/Shared/API/Generated", "Sources/CLI/Generated", "Sources/HTTP/Generated")]


def contents(root):
    return {str(p.relative_to(root)): p.read_bytes() for d in DIRECTORIES if (root / d).is_dir() for p in sorted((root / d).rglob("*")) if p.is_file()}


mode, generated = sys.argv[1], Path(sys.argv[2])
if mode == "--write":
    before = contents(ROOT)
    for directory in DIRECTORIES:
        shutil.rmtree(ROOT / directory, ignore_errors=True)
        # A CLI-only app generates no HTTP sources.
        if (generated / directory).is_dir():
            shutil.copytree(generated / directory, ROOT / directory)
    # With a third argument, the files this run changed (written, rewritten, or removed), one per line, for
    # generate-api.sh to claim for the chat that ran it.
    if len(sys.argv) > 3:
        after = contents(ROOT)
        changed = sorted(path for path in set(before) | set(after) if before.get(path) != after.get(path))
        Path(sys.argv[3]).write_text("".join(f"{path}\n" for path in changed))
elif mode == "--check":
    fresh, committed = contents(generated), contents(ROOT)
    differing = sorted(path for path in set(fresh) | set(committed) if fresh.get(path) != committed.get(path))
    if differing:
        for path in differing:
            print(f"Generated output differs: {path}", file=sys.stderr)
        sys.exit("Generated API sources are stale or edited. Run scripts/generate-api.sh and commit the spec and generated files together.")
    print("Generated CLI, DTOs, dispatch, and catalog are current.")
else:
    sys.exit("Unknown generation mode")
