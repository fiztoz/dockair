import Foundation
import Testing

@testable import DockAirCore

/// Real Docker clients, host pseudo-terminals, and Linux guest PTYs.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeInteractiveDockerCLI() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await runtime.pull("alpine:3.22", platform: "linux/arm64")
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let script = #"""
        import errno, fcntl, os, pty, select, signal, struct, subprocess, sys, termios, time
        prefix = sys.argv[1]
        resources = []
        clients = []
        def docker(args, data=None, code=0):
            result = subprocess.run(['docker'] + args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
            assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
            assert b'error waiting for container' not in result.stderr, result.stderr
            return result.stdout
        def run_args(suffix, flags=()):
            name = prefix + suffix
            resources.append(name)
            return ['run', '--name', name, '--network', 'none', '--memory', '256m', '--cpus', '1'] + list(flags) + ['alpine:3.22']
        class Terminal:
            def __init__(self, args):
                self.master, slave = pty.openpty()
                fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
                def own_terminal():
                    os.setsid()
                    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
                self.process = subprocess.Popen(['docker'] + args, stdin=slave, stdout=slave, stderr=slave, close_fds=True, preexec_fn=own_terminal)
                os.close(slave)
                self.buffer = b''
                clients.append(self)
            def send(self, value):
                os.write(self.master, value)
            def expect(self, value, timeout=15, retry_resize=False):
                until = time.monotonic() + timeout
                while value not in self.buffer:
                    if time.monotonic() >= until:
                        state = subprocess.run(['ps', '-o', 'stat=,wchan=,comm=', '-p', str(self.process.pid)], capture_output=True)
                        for name in resources:
                            detail = subprocess.run(['docker', 'exec', name, 'sh', '-c', 'ps; for t in /dev/pts/[0-9]* /dev/console; do echo "$t"; stty -F "$t" size; done'], capture_output=True, timeout=10)
                            print(name, detail.stdout, detail.stderr, flush=True)
                        raise AssertionError(('terminal timeout', value, self.buffer, self.process.poll(), state.stdout))
                    if retry_resize:
                        os.kill(self.process.pid, signal.SIGWINCH)
                    readable, _, _ = select.select([self.master], [], [], .1)
                    if readable:
                        try:
                            data = os.read(self.master, 32768)
                        except OSError as error:
                            if error.errno == errno.EIO: data = b''
                            else: raise
                        assert data, ('terminal closed', value, self.buffer, self.process.poll())
                        self.buffer += data
                position = self.buffer.index(value) + len(value)
                self.buffer = self.buffer[position:]
            def resize(self, rows, columns):
                fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack('HHHH', rows, columns, 0, 0))
                os.kill(self.process.pid, signal.SIGWINCH)
                self.send(('while [ "$(stty size)" != "%d %d" ]; do sleep .05; done; printf "resize-%%s\\n" ok\n' % (rows, columns)).encode())
                # Docker's initial resize can still be awaiting its HTTP reply when
                # the prompt arrives, before it subscribes to SIGWINCH. Repeat the
                # notification until the guest confirms the size within our deadline.
                self.expect(b'\r\nresize-ok\r\n', retry_resize=True)
                self.expect(b'# ')
            def wait(self, code):
                actual = self.process.wait(timeout=15)
                while select.select([self.master], [], [], 0)[0]:
                    try: data = os.read(self.master, 32768)
                    except OSError: break
                    if not data: break
                    self.buffer += data
                assert actual in (code if isinstance(code, tuple) else (code,)), (actual, code, self.buffer)
            def close(self):
                if self.process.poll() is None:
                    self.process.kill()
                    self.process.wait(timeout=5)
                os.close(self.master)
        try:
            print('Checking foreground output and exit status', flush=True)
            out = docker(run_args('-foreground') + ['sh', '-c', 'printf foreground-ok; exit 23'], code=23)
            assert out == b'foreground-ok', out
            assert docker(['logs', prefix+'-foreground']) == out
            print('Checking piped stdin, binary data, and EOF', flush=True)
            payload = bytes(range(256)) * 512
            assert docker(run_args('-stdin', ['-i']) + ['cat'], data=payload) == payload
            print('Checking TTY output without stdin', flush=True)
            assert docker(run_args('-tty-output', ['-t']) + ['printf', 'tty-output\n']) == b'tty-output\r\n'
            print('Checking interactive run, resize, Ctrl-C, and detach', flush=True)
            terminal = Terminal(run_args('-shell', ['-it']) + ['sh'])
            terminal.expect(b'# ')
            terminal.send(b'printf "terminal-%s\\n" ok\n')
            terminal.expect(b'\r\nterminal-ok\r\n')
            terminal.expect(b'# ')
            for rows, columns in [(37, 111), (24, 80), (37, 111)]:
                terminal.resize(rows, columns)
            terminal.send(b'sh -c \'printf "sleep-%s\\n" ready; exec sleep 30\'\n')
            terminal.expect(b'\r\nsleep-ready\r\n')
            terminal.send(b'\x03')
            terminal.expect(b'# ')
            terminal.send(b'\x10')
            time.sleep(.05)
            terminal.send(b'\x11')
            terminal.wait(0)
            assert docker(['inspect', '-f', '{{.State.Running}}', prefix+'-shell']).strip() == b'true'
            print('Checking reattach and custom detach keys', flush=True)
            attached = Terminal(['attach', '--detach-keys', 'ctrl-x,ctrl-y', prefix+'-shell'])
            attached.send(b'printf "reattach-%s\\n" ok\n')
            attached.expect(b'\r\nreattach-ok\r\n')
            attached.expect(b'# ')
            attached.send(b'\x18\x19')
            # Docker handles escape locally; attach returns 1 on Docker 29.8.0.
            # Container liveness and the next successful attachment prove detach.
            attached.wait((0, 1))
            assert docker(['inspect', '-f', '{{.State.Running}}', prefix+'-shell']).strip() == b'true'
            final = Terminal(['attach', prefix+'-shell'])
            final.send(b'exit 19\n')
            final.wait(19)
            assert docker(['wait', prefix+'-shell']).strip() == b'19'
            print('Checking interactive exec and exec stdin', flush=True)
            docker(run_args('-exec', ['-d']) + ['sleep', '300'])
            execution = Terminal(['exec', '-it', prefix+'-exec', 'sh'])
            execution.expect(b'# ')
            execution.resize(41, 109)
            execution.send(b'printf "exec-terminal-%s\\n" ok\n')
            execution.expect(b'\r\nexec-terminal-ok\r\n')
            execution.send(b'exit 17\n')
            execution.wait(17)
            assert docker(['exec', '-i', prefix+'-exec', 'sh', '-c', 'cat; exit 7'], data=payload, code=7) == payload
            print('Checking burst exec output with a paused receiver', flush=True)
            burst = subprocess.Popen(['docker', 'exec', prefix+'-exec', 'head', '-c', '8388608', '/dev/zero'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                time.sleep(.25)
                stdout, stderr = burst.communicate(timeout=30)
                assert burst.returncode == 0 and stdout == bytes(8388608), (burst.returncode, len(stdout), stderr)
            finally:
                if burst.poll() is None:
                    burst.kill()
                    burst.wait(timeout=5)
            print('Checking detached exec keeps draining output', flush=True)
            detached = Terminal(['exec', '-it', prefix+'-exec', 'sh', '-c', 'printf "exec-detach-ready\\n"; sleep .5; head -c 1048576 /dev/zero; printf done > /tmp/exec-detached'])
            detached.expect(b'exec-detach-ready\r\n')
            detached.send(b'\x10\x11')
            # Docker 29.8.2 also returns 1 for a locally escaped exec.
            # The marker proves that the guest command survives and drains.
            detached.wait((0, 1))
            assert docker(['exec', prefix+'-exec', 'sh', '-c', 'for i in $(seq 1 100); do [ -f /tmp/exec-detached ] && { cat /tmp/exec-detached; exit; }; sleep .05; done; exit 1']) == b'done'
            assert docker(['inspect', '-f', '{{.State.Running}}', prefix+'-exec']).strip() == b'true'
            print('native-terminal-ok', flush=True)
        finally:
            for client in clients: client.close()
            for name in resources:
                subprocess.run(['docker', 'rm', '-f', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        """#
    do {
        let code = try await ProcessRunner(binary: "/usr/bin/python3", environment: environment).stream(
            ["-c", script, "dockair-terminal-" + String(newID().prefix(10))], timeout: .seconds(300)
        ) { _, data in try FileHandle.standardError.write(contentsOf: data) }
        #expect(code == 0)
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        await server.stop()
    } catch {
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        await server.stop()
        throw error
    }
}
