const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { performance } = require('node:perf_hooks');
const logPath = path.join(__dirname, '../api-probe.jsonl');
const run = randomUUID();
let stopped = false;
const probeStartedAt = Date.now();
let heartbeat;
const log = (event, fields = {}) => fs.appendFileSync(logPath,
  JSON.stringify({ at: new Date().toISOString(), pid: process.pid, run, event, ...fields }) + '\n');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function timed(kind, round, fn) {
  const start = performance.now();
  log('start', { kind, round });
  const warning = setTimeout(() => log('slow', { kind, round, elapsedMs: performance.now() - start }), 5000);
  let deadline;
  try {
    const result = await Promise.race([fn(), new Promise((_, reject) => {
      deadline = setTimeout(() => reject(Error(kind + ' exceeded 30 seconds')), 30_000);
    })]);
    log('end', { kind, round, elapsedMs: performance.now() - start });
    return result;
  } catch (error) {
    log('error', { kind, round, elapsedMs: performance.now() - start, message: error.message });
    throw error;
  } finally { clearTimeout(warning); clearTimeout(deadline); }
}
async function fileLoop(root, until) {
  const uri = vscode.Uri.joinPath(root, '.dockair-api-fs.txt');
  for (let round = 1; !stopped && Date.now() < until; round++) {
    const value = 'filesystem:' + run + ':' + round + ':' + randomUUID() + '\n';
    await timed('fs.writeFile', round, () => vscode.workspace.fs.writeFile(uri, Buffer.from(value)));
    const actual = await timed('fs.readFile', round, () => vscode.workspace.fs.readFile(uri));
    if (Buffer.from(actual).toString() !== value) throw Error('Filesystem roundtrip mismatch');
    log('fs-round-ok', { round });
    await sleep(Date.now() - probeStartedAt < 120_000 ? 5000 : 60_000);
  }
}
async function documentLoop(root, until) {
  const uri = vscode.Uri.joinPath(root, '.dockair-api-document-' + run + '.txt');
  await timed('document.initialize', 0, () => vscode.workspace.fs.writeFile(uri, Buffer.from('initial\n')));
  for (let round = 1; !stopped && Date.now() < until; round++) {
    const doc = await timed('document.open', round, () => vscode.workspace.openTextDocument(uri));
    const value = 'document:' + run + ':' + round + ':' + randomUUID() + '\n';
    const edit = new vscode.WorkspaceEdit();
    edit.replace(uri, new vscode.Range(doc.positionAt(0), doc.positionAt(doc.getText().length)), value);
    if (!await timed('document.applyEdit', round, () => vscode.workspace.applyEdit(edit))) throw Error('Edit rejected');
    const saved = await timed('document.save', round, () => doc.save());
    log('save-state', {round, saved, dirty:doc.isDirty, closed:doc.isClosed});
    if (!saved || doc.isDirty || doc.isClosed) throw Error('Save did not reach an open, clean state');
    const actual = await timed('document.readBack', round, () => vscode.workspace.fs.readFile(uri));
    if (Buffer.from(actual).toString() !== value) throw Error('Document roundtrip mismatch');
    log('document-round-ok', { round });
    await sleep(Date.now() - probeStartedAt < 120_000 ? 5000 : 60_000);
  }
}
exports.activate = context => {
  const folder = vscode.workspace.workspaceFolders?.[0]?.uri;
  log('activation', { scheme: folder?.scheme, remote: vscode.env.remoteName, platform: process.platform });
  if (folder?.scheme !== 'vscode-remote' || folder.path !== '/workspaces/dockair-workspace') return;
  const until = Date.now() + 15 * 60_000;
  let last = performance.now();
  let ticks = 0;
  heartbeat = setInterval(() => {
    const now = performance.now();
    const deltaMs = now - last;
    last = now;
    if (++ticks % 30 === 0 || deltaMs > 1500) log('local-heartbeat', { deltaMs, ticks });
  }, 1000);
  context.subscriptions.push(vscode.workspace.onWillSaveTextDocument(event => {
    if (event.document.uri.path.includes('/.dockair-api-document-')) log('will-save');
  }));
  Promise.all([fileLoop(folder, until), documentLoop(folder, until)])
    .then(() => log('completed'))
    .catch(error => { stopped = true; log('failed', { message: error.message }); })
    .finally(() => clearInterval(heartbeat));
};
exports.deactivate = () => { stopped = true; clearInterval(heartbeat); log('deactivate'); };
