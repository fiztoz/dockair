"""Private Docker gateway lifecycle and subprocess checks for native pod verifiers."""
import contextlib
from pathlib import Path
import subprocess
import time


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def run(command, env, payload=None, timeout=120, status=0):
    result = subprocess.run(command, input=payload or b"", capture_output=True, env=env, timeout=timeout)
    if result.returncode != status:
        raise RuntimeError(f"{Path(command[0]).name} {command[1]} exited {result.returncode}: " +
                           result.stderr.decode(errors="replace")[-1400:])
    return result


@contextlib.contextmanager
def serve(work, env, binary):
    # A default-network anchor created by this private gateway would outlive its temporary
    # store. Verifiers that need one pass DOCKAIR_DEFAULT_NETWORK_ANCHOR=1 explicitly.
    env = {**env, "DOCKAIR_DEFAULT_NETWORK_ANCHOR": env.get("DOCKAIR_DEFAULT_NETWORK_ANCHOR", "0")}
    with (work / "gateway.log").open("ab") as log:
        child = subprocess.Popen([binary, "serve", "--data-dir", work / "state", "--socket", work / "docker.sock"],
                                 env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                 start_new_session=True)
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                require(child.poll() is None, "Private gateway exited during startup")
                if (work / "docker.sock").is_socket():
                    result = subprocess.run(["docker", "version", "--format", "{{.Server.APIVersion}}"], env=env,
                                            capture_output=True, timeout=8)
                    if result.returncode == 0:
                        break
                time.sleep(0.15)
            else:
                raise RuntimeError("Private gateway never became ready")
            yield
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
