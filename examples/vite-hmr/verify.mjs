import assert from 'node:assert/strict'
import { execFile, spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { existsSync } from 'node:fs'
import { cp, mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { delimiter, join, resolve } from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { promisify } from 'node:util'
import { performance } from 'node:perf_hooks'
import { chromium } from 'playwright-core'
import { verifyEdit } from './verify-edit.mjs'

const run = promisify(execFile)
const framework = process.argv[2] || 'vite'
assert(['vite', 'next', 'nodemon'].includes(framework), 'Expected vite, next or nodemon')
const initImage = process.env.DOCKAIR_INIT_IMAGE
assert(initImage, 'Set DOCKAIR_INIT_IMAGE to the built guest mirror image')
const dockair = resolve(process.env.DOCKAIR_BIN || join(import.meta.dirname, '../../bin/dockair'))
const executablePath = process.env.BROWSER_BIN || [
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
  '/Applications/Chromium.app/Contents/MacOS/Chromium',
].find(path => path && existsSync(path))
if (framework !== 'nodemon') assert(executablePath && existsSync(executablePath), 'Set BROWSER_BIN to a Chromium browser executable')
const modules = join(import.meta.dirname, 'node_modules')
const requiredModule = { vite: '@rollup/rollup-linux-arm64-musl', next: '@next/swc-linux-arm64-musl', nodemon: 'nodemon' }[framework]
assert(existsSync(join(modules, requiredModule)), 'Install the Linux arm64 musl dependencies as described in README.md')

const root = await mkdtemp('/private/tmp/dockair-vite-')
const socket = join(root, 'gateway', 'docker.sock')
const work = join(root, 'app')
const project = 'dockair-' + framework + '-' + randomUUID()
const name = project + '-web-1'
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(DOCKER|DOCKAIR)_/.test(key)))
Object.assign(env, {
  DOCKER_CONFIG: join(root, 'docker-config'), DOCKAIR_INIT_IMAGE: initImage,
  DOCKAIR_DEFAULT_NETWORK_ANCHOR: '0',
})
const command = async (bin, args) => (await run(bin, args, { env, timeout: 90000 })).stdout.trim()
const docker = (...args) => command('docker', ['--host', 'unix://' + socket, ...args])
const inspect = async () => JSON.parse(await docker('inspect', name))[0]
const gatewayArgs = ['--data-dir', join(root, 'gateway')]
const compose = (...args) => command(dockair, [
  'compose', ...gatewayArgs, '-p', project, '-f', join(import.meta.dirname, 'compose.yaml'), ...args,
])
let browser, watcher, watchDone, verified, started = false, projectStarted = false
let interrupted = false
for (const sig of ['SIGINT', 'SIGTERM']) process.once(sig, () => { interrupted = true })
function check() {
  assert(!interrupted, 'Verification interrupted')
  if (watcher) assert(watcher.exitCode === null && watcher.signalCode === null, 'Guest mirror exited')
}
async function until(test, description) {
  const end = performance.now() + 45000
  do {
    check()
    if (await test()) return
    await sleep(100)
  } while (performance.now() < end)
  throw new Error('Timed out waiting for ' + description)
}
try {
  await cp(join(import.meta.dirname, framework === 'vite' ? 'app' : framework), work, { recursive: true })
  await mkdir(env.DOCKER_CONFIG)
  const userPlugins = join(process.env.DOCKER_CONFIG || join(homedir(), '.docker'), 'cli-plugins')
  const composeDirs = process.env.PATH.split(delimiter).filter(dir => existsSync(join(dir, 'docker-compose')))
  await writeFile(join(env.DOCKER_CONFIG, 'config.json'), JSON.stringify({ cliPluginsExtraDirs: [userPlugins, ...composeDirs] }))
  await command(dockair, ['start', ...gatewayArgs])
  started = true
  projectStarted = true
  await compose('up', '-d', '--wait')
  watcher = spawn(dockair, ['watch', ...gatewayArgs, '--source', work, name], { env, stdio: ['ignore', 'inherit', 'inherit'] })
  watchDone = new Promise(resolve => {
    watcher.once('error', resolve)
    watcher.once('exit', resolve)
  })
  const before = await inspect()
  assert.equal(before.HostConfig.NetworkMode, 'bridge')
  const boot = await docker('exec', name, 'cat', '/proc/sys/kernel/random/boot_id')
  const [binding] = before.NetworkSettings.Ports['5173/tcp']
  assert.equal(binding.HostIp, '127.0.0.1')
  const url = 'http://127.0.0.1:' + binding.HostPort
  await until(async () => {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(1000) })
      await response.body.cancel()
      return response.ok
    } catch { return false }
  }, framework + ' to serve the mirrored app')
  if (framework !== 'nodemon') {
    browser = await chromium.launch({ executablePath, headless: true, handleSIGINT: false, handleSIGTERM: false })
  }
  const result = await verifyEdit({ framework, work, url, browser, until })
  const after = await inspect()
  assert.equal(after.Id, before.Id)
  assert.equal(after.State.StartedAt, before.State.StartedAt)
  assert.equal(await docker('exec', name, 'cat', '/proc/sys/kernel/random/boot_id'), boot)
  check()
  const [native] = JSON.parse(await command('container', ['inspect', name]))
  assert.equal(native.configuration.runtimeHandler, 'container-runtime-linux')
  await compose('up', '-d', '--wait')
  const repeated = await inspect()
  assert.equal(repeated.Id, before.Id)
  assert.deepEqual(repeated.NetworkSettings.Ports, before.NetworkSettings.Ports)
  verified = {
    initImage, runtime: native.configuration.runtimeHandler, containerID: before.Id, bootID: boot,
    startedAt: after.State.StartedAt, hostPort: binding.HostPort, ...result,
  }
} catch (error) {
  if (projectStarted) console.error(await docker('logs', '--tail', '40', name).catch(String))
  throw error
} finally {
  try {
    await browser?.close()
  } finally {
    if (watcher) {
      watcher.kill('SIGTERM')
      const kill = setTimeout(() => watcher.kill('SIGKILL'), 3000)
      try { await watchDone } finally { clearTimeout(kill) }
    }
    if (projectStarted) await compose('down')
    if (started) await command(dockair, ['stop', ...gatewayArgs])
    await rm(root, { force: true, recursive: true })
  }
}
console.log(framework + ' passed', JSON.stringify(verified))
