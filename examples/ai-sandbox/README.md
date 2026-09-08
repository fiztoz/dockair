# Python sandbox example

This helper uses the implemented `dockair sandbox` command. It mounts only the
submitted script in a private read-only directory, sets CPU/memory limits, disables networking,
and explicitly removes the randomly named VM after completion, timeout or interruption.

```sh
make build
container system start
container image pull python:3.12-alpine
python3 examples/ai-sandbox/run_sandbox.py
```

`execute_untrusted_code(code)` returns `exit_code`, `stdout`, `stderr`,
`duration_ms` and `timed_out`. A timeout returns exit code 124. The ten-second
execution budget includes any image pull; pre-pull the image for repeat runs.
Cleanup has a separate thirty-second budget. An outstanding native preparation or
cleanup RPC can delay cancellation until Apple's service returns. Runtime readiness
checks precede execution. Cleanup failures are reported on stderr and require checking the named
container in the native runtime.

Set `DOCKAIR_BIN` to choose another built DockAir binary. The Swift sandbox connects
directly to the active Apple Container XPC service. The host AI proxy from the research is
not implemented; requesting it raises an explicit error. Runtime isolation and
resource limits do not establish a guarantee against every hypervisor vulnerability.
