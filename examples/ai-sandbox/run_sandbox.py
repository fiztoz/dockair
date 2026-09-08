#!/usr/bin/env python3
"""Execute Python through DockAir's bounded-lifetime, network-free VM profile."""

import json
import os
import subprocess
import tempfile
import time
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[2]
TIMEOUT_SECONDS = 10


def execute_untrusted_code(code_str: str, allow_host_ai_proxy: bool = False) -> dict:
    """Return guest output and status; DockAir explicitly cleans up the guest VM."""
    if allow_host_ai_proxy:
        raise ValueError("The isolated profile does not expose host AI services.")
    binary = Path(os.environ.get("DOCKAIR_BIN", PROJECT_ROOT / "bin" / "dockair"))
    if not binary.is_file():
        raise FileNotFoundError("Build DockAir first with: make build")
    with tempfile.TemporaryDirectory(prefix="dockair-python-") as directory:
        script = Path(directory) / "payload.py"
        script.write_text(code_str, encoding="utf-8")
        started = time.perf_counter()
        # The Swift CLI owns the timeout and uses an independent task for VM cleanup.
        # A second subprocess timeout here would interrupt that cleanup.
        result = subprocess.run(
            [str(binary), "sandbox", "--timeout", f"{TIMEOUT_SECONDS}s",
             "--memory", "512M", "--cpus", "2", str(script)],
            capture_output=True, text=True, check=False,
        )
        return {
            "exit_code": result.returncode,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "duration_ms": int((time.perf_counter() - started) * 1000),
            "timed_out": result.returncode == 124,
        }


if __name__ == "__main__":
    payload = """import math, platform
print(f"Guest: {platform.system()} {platform.machine()}")
print([n for n in range(2, 50)
       if all(n % d for d in range(2, math.isqrt(n) + 1))])
"""
    result = execute_untrusted_code(payload)
    print(json.dumps(result, indent=2))
    raise SystemExit(result["exit_code"])
