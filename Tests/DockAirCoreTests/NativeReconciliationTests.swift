import Foundation
import Testing

@testable import DockAirCore

/// Launches separate gateway processes so SIGKILL really drops all gateway FDs.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeGatewayRestartRecovery() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "alpine:3.22")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + directory + "/docker.sock"
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // Recovery uses isolated workloads. The dedicated anchor lifecycle case covers the persistent helper.
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let prefix = "dockair-recovery-" + newID().prefix(10)
    let script = #"""
        import http.client, json, os, select, signal, socket, subprocess, sys, time
        binary, directory, prefix, native = sys.argv[1:]
        sockpath = directory + '/docker.sock'
        resources, attachments, clients = [], [], []
        daemon = None
        logfile = open(directory + '/gateway.log', 'ab', buffering=0)
        class HTTP(http.client.HTTPConnection):
            def connect(self):
                self.sock = socket.socket(socket.AF_UNIX)
                self.sock.settimeout(15)
                self.sock.connect(sockpath)
        def api(method, path):
            connection = HTTP('localhost', timeout=15)
            try:
                connection.request(method, path)
                response = connection.getresponse()
                return response.status, response.read()
            finally: connection.close()
        def docker(args, code=0):
            result = subprocess.run(['docker'] + args, capture_output=True, timeout=60)
            assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
            return result.stdout
        def launch():
            global daemon
            daemon = subprocess.Popen([binary, 'serve', '--data-dir', directory + '/state', '--socket', sockpath],
                stdin=subprocess.DEVNULL, stdout=logfile, stderr=logfile)
            until = time.monotonic() + 30
            while time.monotonic() < until:
                assert daemon.poll() is None, open(directory + '/gateway.log').read()
                try:
                    if api('GET', '/_ping')[0] == 200: return
                except OSError: pass
                time.sleep(.05)
            raise AssertionError('gateway startup timeout')
        def stop(crash):
            global daemon
            daemon.send_signal(signal.SIGKILL if crash else signal.SIGTERM)
            code = daemon.wait(timeout=15)
            assert code == (-signal.SIGKILL if crash else 0), (code, open(directory + '/gateway.log').read())
            daemon = None
        def run(suffix, flags, command):
            name = prefix + suffix
            resources.append(name)
            docker(['run', '-d', '--name', name, '--network', 'none', '--memory', '256m', '--cpus', '1']
                + flags + ['alpine:3.22'] + command)
            return name
        class Attach:
            def __init__(self, name):
                self.sock = socket.socket(socket.AF_UNIX)
                self.sock.settimeout(15)
                self.sock.connect(sockpath)
                self.sock.sendall(('POST /v1.45/containers/' + name + '/attach?stream=1&stdin=1&stdout=1&stderr=1 HTTP/1.1\r\n'
                    'Host: localhost\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: 0\r\n\r\n').encode())
                self.buffer = b''
                self.expect(b'\r\n\r\n')
                assert self.last.startswith(b'HTTP/1.1 101'), self.last
                attachments.append(self)
            def expect(self, marker):
                while marker not in self.buffer:
                    data = self.sock.recv(32768)
                    assert data, ('attachment closed', marker, self.buffer)
                    self.buffer += data
                end = self.buffer.index(marker) + len(marker)
                self.last, self.buffer = self.buffer[:end], self.buffer[end:]
            def send(self, command): self.sock.sendall(command)
            def proof(self, label):
                self.send(('printf "' + label + '-%s\\n" ok\n').encode())
                self.expect(('\r\n' + label + '-ok\r\n').encode())
        try:
            launch()
            shell = run('-shell', ['-it'], ['sh'])
            first = Attach(shell)
            first.proof('before')
            started = docker(['inspect', '-f', '{{.State.StartedAt}}', shell])
            print('Checking SIGKILL recovery of live TTY stdin and resize', flush=True)
            stop(True)
            launch()
            assert docker(['inspect', '-f', '{{.State.StartedAt}}', shell]) == started
            second = Attach(shell)
            second.proof('after-crash')
            assert api('POST', '/containers/' + shell + '/resize?h=43&w=113')[0] == 200
            second.send(b'stty size\n')
            second.expect(b'\r\n43 113\r\n')
            print('Checking graceful restart preserves the same terminal', flush=True)
            stop(False)
            launch()
            third = Attach(shell)
            third.proof('after-stop')
            waiter = subprocess.Popen(['docker', 'wait', shell], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            clients.append(waiter)
            third.send(b'exit 29\n')
            stdout, stderr = waiter.communicate(timeout=20)
            assert waiter.returncode == 0 and stdout.strip() == b'29', (stdout, stderr)
            inspected = json.loads(docker(['inspect', shell]))[0]
            assert inspected['State']['ExitCode'] == 29 and not inspected['State']['Running'], inspected['State']
            assert os.listdir(directory + '/state/terminals') == []
            print('Checking native starts and stops are reconciled', flush=True)
            sleeper = run('-external', [], ['sleep', '300'])
            docker(['stop', '-t', '1', sleeper])
            previous = docker(['inspect', '-f', '{{.State.StartedAt}}', sleeper])
            events = subprocess.Popen(['docker', 'events', '--filter', 'container='+sleeper, '--format', '{{json .}}'],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            clients.append(events)
            time.sleep(.2)
            subprocess.run([native, 'start', sleeper], check=True, capture_output=True, timeout=30)
            # Wait until the new run identifier is persisted by the periodic reconciler.
            until = time.monotonic() + 10
            while time.monotonic() < until:
                state = json.load(open(directory + '/state/state.json'))
                record = next(r for r in state['Containers'].values() if r['Name'] == sleeper)
                if record.get('ObservedStart') and record['ObservedStart'] != previous.decode().strip(): break
                time.sleep(.05)
            else: raise AssertionError('native run was not reconciled')
            wait = subprocess.Popen(['docker', 'wait', sleeper], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            clients.append(wait)
            subprocess.run([native, 'stop', '--time', '1', sleeper], check=True, capture_output=True, timeout=30)
            out, err = wait.communicate(timeout=20)
            assert wait.returncode == 0 and int(out.strip()) >= 0, (out, err)
            time.sleep(.2)
            events.terminate()
            out, err = events.communicate(timeout=10)
            actions = [json.loads(line)['Action'] for line in out.splitlines()]
            assert 'start' in actions and 'die' in actions, (actions, out, err)
            print('Checking exits missed while offline stay explicitly unknown', flush=True)
            missed = run('-missed', [], ['sh', '-c',
                'echo before-out; echo before-err >&2; while [ ! -e /tmp/done ]; do sleep .05; done; '
                'echo offline-out; echo offline-err >&2; exit 31'])
            logs = subprocess.Popen(['docker', 'logs', '-f', missed], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            clients.append(logs)
            for channel, expected in ((logs.stdout, b'before-out\n'), (logs.stderr, b'before-err\n')):
                assert select.select([channel], [], [], 10)[0], ('follow timed out', expected)
                assert channel.readline() == expected
            logs.terminate()
            logs.wait(timeout=10)
            stop(True)
            subprocess.run([native, 'exec', missed, 'touch', '/tmp/done'], check=True, capture_output=True, timeout=30)
            until = time.monotonic() + 10
            while time.monotonic() < until:
                snapshot = json.loads(subprocess.check_output([native, 'inspect', missed], timeout=10))[0]
                if snapshot['status']['state'] == 'stopped': break
                time.sleep(.05)
            else: raise AssertionError('offline process did not exit')
            launch()
            assert docker(['inspect', '-f', '{{.State.ExitCode}}', missed]).strip() == b'-1'
            assert api('POST', '/containers/' + missed + '/wait')[0] == 501
            print('Checking retained stdout/stderr written before and during gateway downtime', flush=True)
            result = subprocess.run(['docker', 'logs', missed], capture_output=True, timeout=10)
            assert (result.returncode, result.stdout, result.stderr) == (
                0, b'before-out\noffline-out\n', b'before-err\noffline-err\n'), result
            for stream, suffix, expected in [(1,'stdout=1&stderr=0',result.stdout),(2,'stderr=1&stdout=0',result.stderr)]:
                status, body = api('GET', '/containers/' + missed + '/logs?' + suffix)
                data = b''
                while body:
                    assert len(body) >= 8 and body[:4] == bytes([stream,0,0,0]), body
                    size = int.from_bytes(body[4:8], 'big')
                    assert 0 < size <= len(body)-8, body
                    data += body[8:8+size]
                    body = body[8+size:]
                assert status == 200 and data == expected, (status, data)
            # Apple truncates its combined file on a new bootstrap. DockAir's labelled history persists.
            result = subprocess.run(['docker', 'start', '-a', missed], capture_output=True, timeout=30)
            assert result.stdout == b'before-out\noffline-out\n' and result.stderr == b'before-err\noffline-err\n', result
            replay = subprocess.run(['docker', 'logs', missed], capture_output=True, timeout=10)
            assert replay.stdout == result.stdout*2 and replay.stderr == result.stderr*2, replay
            print('native-recovery-ok', flush=True)
        finally:
            for attachment in attachments: attachment.sock.close()
            for client in clients:
                if client.poll() is None: client.kill()
                client.wait(timeout=10)
            for name in resources:
                subprocess.run([native, 'delete', '--force', name], capture_output=True, timeout=30)
            if daemon is not None:
                if daemon.poll() is None: daemon.terminate()
                daemon.wait(timeout=15)
            logfile.close()
            print(open(directory + '/gateway.log').read(), flush=True)
        assert 'Cannot schedule tasks on an EventLoop that has already shut down' not in open(directory + '/gateway.log').read()
        """#
    let code = try await ProcessRunner(binary: "/usr/bin/python3", environment: environment).stream(
        [
            "-c", script, root + "/.build/debug/dockair", directory, String(prefix),
            ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"]!,
        ], timeout: .seconds(240)
    ) { _, data in try FileHandle.standardError.write(contentsOf: data) }
    #expect(code == 0)
}
