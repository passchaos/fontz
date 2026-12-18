#!/usr/bin/env python3
"""Decompress evidence and invoke only the exact runner's offline recompute."""

import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    root = Path(__file__).resolve().parents[1]
    inventory = json.loads((root / "archive-manifest.json").read_text())
    for name, record in inventory["artifacts"].items():
        raw = (root / name).read_bytes()
        assert hashlib.sha256(raw).hexdigest() == record["sha256"], name
        if name.endswith(".gz"):
            assert raw[4:8] == b"\0\0\0\0" and not raw[3] & 8, name
            data = gzip.decompress(raw)
            assert len(data) == record["uncompressed_bytes"], name
            assert hashlib.sha256(data).hexdigest() == record["uncompressed_sha256"], name
    with tempfile.TemporaryDirectory(prefix="fontz-alias-evidence-check-") as temporary:
        qualified = Path(temporary) / "qualified"
        qualified.mkdir()
        for path in (root / "qualified").iterdir():
            assert path.name.endswith(".gz"), path
            (qualified / path.stem).write_bytes(gzip.decompress(path.read_bytes()))
        subprocess.run([sys.executable, str(root / "scripts/compare_fontz.py"),
                        "--recompute", "--output", str(qualified)], check=True)
        archived = json.loads(gzip.decompress((root / "qualified/summary.json.gz").read_bytes()))
        recomputed = json.loads((qualified / "summary.json").read_text())
        assert archived == recomputed
        assert archived["row_count"] == 10 and archived["process_samples"] == 14
        assert archived["quality_and_work_invariants"] and not archived["all_gates_passed"]
    print("Raw SHA, deterministic gzip, exact offline recomputation and rejection verified.")


if __name__ == "__main__":
    main()
