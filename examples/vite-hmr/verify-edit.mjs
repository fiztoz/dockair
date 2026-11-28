import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { readFile, rename, writeFile } from 'node:fs/promises'
import { join } from 'node:path'

async function saveEdit(work, filename, message) {
  const path = join(work, filename)
  const original = await readFile(path, 'utf8')
  assert(original.includes('First edit'), 'Missing fixture text in ' + filename)
  const start = performance.now()
  await writeFile(path + '.new', original.replace('First edit', message))
  await rename(path + '.new', path)
  return start
}

export async function verifyEdit({ framework, work, url, browser, until }) {
  const message = 'Live edit ' + randomUUID()
  if (framework === 'nodemon') {
    const read = async () => (await fetch(url, { signal: AbortSignal.timeout(1000) })).json()
    const before = await read()
    assert.equal(before.message, 'First edit')
    const start = await saveEdit(work, 'server.mjs', message)
    let after
    await until(async () => {
      try { after = await read() } catch { return false }
      return after.message === message
    }, 'the restarted Nodemon child to serve the edit')
    assert.notEqual(after.pid, before.pid)
    assert.notEqual(after.started, before.started)
    return { childPIDs: [before.pid, after.pid], hostEditToHTTPMs: +(performance.now() - start).toFixed(1) }
  }

  const page = await browser.newPage()
  const frames = []
  const sockets = []
  page.on('websocket', ws => {
    sockets.push(ws.url())
    ws.on('framereceived', ({ payload }) => {
      try { frames.push(JSON.parse(payload)) } catch { /* Ignore non-JSON frames. */ }
    })
  })
  await page.goto(url, { waitUntil: 'domcontentloaded' })
  await page.getByRole('heading', { name: 'First edit', exact: true }).waitFor()
  if (framework === 'vite') {
    await until(() => frames.some(frame => frame.type === 'connected'), 'the Vite HMR WebSocket')
  } else {
    await until(() => sockets.some(ws => /^\/_next\/(webpack-)?hmr\/?$/.test(new URL(ws).pathname)), 'the Next.js HMR WebSocket')
    await page.getByRole('button', { name: 'Count 0', exact: true }).click()
    await page.getByRole('button', { name: 'Count 1', exact: true }).waitFor()
  }

  const documentToken = randomUUID()
  await page.evaluate(token => { window.documentToken = token }, documentToken)
  const filename = framework === 'vite' ? 'message.js' : 'pages/index.jsx'
  const start = await saveEdit(work, filename, message)
  await page.getByRole('heading', { name: message, exact: true }).waitFor()
  const hostEditToObservedDOMMs = +(performance.now() - start).toFixed(1)
  assert.equal(await page.evaluate(() => window.documentToken), documentToken, 'Document reloaded')
  if (framework === 'vite') {
    assert(frames.some(frame => frame.type === 'update' && frame.updates.some(update =>
      update.type === 'js-update' && update.acceptedPath === '/message.js')), 'Missing Vite JS update')
  } else {
    await page.getByRole('button', { name: 'Count 1', exact: true }).click()
    await page.getByRole('button', { name: 'Count 2', exact: true }).waitFor()
  }
  return { browser: browser.version(), documentToken, update: filename, hostEditToObservedDOMMs,
    ...(framework === 'next' ? { retainedCounter: 1, counterAfterSecondClick: 2 } : {}) }
}
