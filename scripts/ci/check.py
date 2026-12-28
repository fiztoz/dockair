"""Run the offline checks within the hosted Mac's compiler and memory budget."""
import subprocess
from pathlib import Path


def report_compiler_usage():
    # Request executable names only. Command arguments can contain credentials.
    process_list = subprocess.check_output(
        ["ps", "-axo", "pcpu=,rss=,comm="], text=True
    )
    compilers = []
    for line in process_list.splitlines():
        cpu, rss, command = line.split(None, 2)
        name = Path(command).name
        if name.startswith(("swift", "clang")):
            compilers.append((int(rss), cpu, name))
    print("Active compiler processes (largest RSS first)", flush=True)
    for rss, cpu, name in sorted(compilers, reverse=True)[:6]:
        print(f"  {name}: {rss // 1024} MiB RSS, {cpu}% CPU", flush=True)
    subprocess.run(["sysctl", "vm.swapusage"], check=False)


if __name__ == "__main__":
    # SwiftPM's build job limit does not limit concurrent Swift Testing cases.
    # Each transport test exercises its own clients and connections.
    # Diagnose pathological expressions before the job times out with only a busy swift-frontend.
    flags = "--no-parallel -Xswiftc -Xfrontend -Xswiftc -solver-expression-time-threshold=15"
    with subprocess.Popen(["make", "check", "JOBS=2", f"SWIFT_TEST_FLAGS={flags}"]) as checks:
        while checks.poll() is None:
            try:
                checks.wait(timeout=120)
            except subprocess.TimeoutExpired:
                report_compiler_usage()
        raise SystemExit(checks.returncode)
