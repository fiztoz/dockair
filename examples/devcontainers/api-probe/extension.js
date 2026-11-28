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
async function timed(kind, round, fn, timeoutMs = 30_000) {
  const start = performance.now();
  log('start', { kind, round });
  const warning = setTimeout(() => log('slow', { kind, round, elapsedMs: performance.now() - start }), 5000);
  let deadline;
  try {
    const result = await Promise.race([fn(), new Promise((_, reject) => {
      deadline = setTimeout(() => reject(Error(kind + ' exceeded ' + timeoutMs / 1000 + ' seconds')), timeoutMs);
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
async function runSavedTask(root, uri, round, interpreter) {
  const name = 'Run DockAir ' + interpreter + ' ' + run + ' round ' + round;
  const receipt = uri.path + '.' + round + (interpreter === 'sh' || interpreter === 'typescript' ? '.txt' : '.json');
  const process = interpreter === 'typescript'
    ? new vscode.ProcessExecution('sh', [root.path + '/.dockair-typescript-task.sh', uri.path, receipt], { cwd: root.path })
    : new vscode.ProcessExecution(interpreter, [uri.path, receipt], { cwd: root.path });
  const task = new vscode.Task({ type: 'process' }, vscode.workspace.getWorkspaceFolder(root), name, 'DockAir',
    process);
  let listener, execution;
  try {
    return await timed(interpreter === 'typescript' ? 'task.runTypeScript' : interpreter === 'sh' ? 'task.runFeature' : 'task.runPython', round, async () => {
      const ended = new Promise(resolve => {
        listener = vscode.tasks.onDidEndTaskProcess(event => {
          if (event.execution.task.name === name) resolve(event.exitCode);
        });
      });
      execution = await vscode.tasks.executeTask(task);
      log('task-started', { round, interpreter });
      const exitCode = await ended;
      if (exitCode !== 0) throw Error('Remote task exited with ' + exitCode);
      execution = undefined;
      return exitCode;
    }, interpreter === 'typescript' ? 120_000 : 30_000);
  } finally {
    listener?.dispose();
    execution?.terminate();
  }
}
async function formatJavaScript(root, challenge) {
  const command = 'prettier.forceFormatDocument';
  const deadline = Date.now() + 100_000;
  while (!(await vscode.commands.getCommands(true)).includes(command)) {
    if (Date.now() >= deadline) throw Error('Prettier did not register its formatting command');
    await sleep(500);
  }
  const uri = vscode.Uri.joinPath(root, 'format-' + challenge + '.js');
  const raw = 'export const receipt={id:"' + challenge + '",ok:true};';
  await vscode.workspace.fs.writeFile(uri, Buffer.from(raw));
  const document = await vscode.workspace.openTextDocument(uri);
  await vscode.window.showTextDocument(document, { preview: false });
  await vscode.commands.executeCommand(command);
  if (!document.isDirty || !await document.save() || document.isDirty) throw Error('Prettier did not change and save the document');
  return uri.path;
}
async function sourceControl(root, scm, round, challenge) {
  const uri = vscode.Uri.joinPath(root, scm.file);
  const doc = await vscode.workspace.openTextDocument(uri);
  const editor = await vscode.window.showTextDocument(doc, { preview: false });
  let repository;
  const deadline = Date.now() + 20_000;
  while (!repository) {
    const roots = await vscode.commands.executeCommand('git.api.getRepositories');
    if (roots.length > 1 || (roots.length && vscode.Uri.parse(roots[0]).path !== root.path)) throw Error('Unexpected Git repository in the remote window');
    repository = roots[0];
    if (!repository) {
      if (Date.now() >= deadline) throw Error('Git did not discover the disposable repository');
      await sleep(200);
    }
  }
  if (round === 1) {
    if (doc.getText() !== scm.baseline) throw Error('Unexpected Source Control baseline');
    const changed = await editor.edit(builder => builder.replace(new vscode.Range(doc.positionAt(0), doc.positionAt(doc.getText().length)), 'editor:' + challenge + '\n'));
    if (!changed || !doc.isDirty || !await doc.save() || doc.isDirty) throw Error('Source Control edit did not save');
  }
  // Wait for the extension to observe the same edit that its SCM command will operate on.
  const command = round === 1 ? 'git.stageAll' : 'git.unstageAll';
  const group = round === 1 ? 'workingTreeChanges' : 'indexChanges';
  while (true) {
    await vscode.commands.executeCommand('git.refresh');
    const state = await vscode.commands.executeCommand('git.api.getRepositoryState', repository);
    if (!state || state.HEAD?.commit !== scm.head || state.remotes.length) throw Error('Unexpected Source Control repository state');
    if (state[group].length === 1 && vscode.Uri.parse(state[group][0].uri).path === uri.path) break;
    if (Date.now() >= deadline) throw Error('Git did not observe ' + scm.file + ' in ' + group);
    await sleep(200);
  }
  await vscode.commands.executeCommand(command);
  return { command, file: uri.path, content: doc.getText() };
}
async function composeDocuments(root, editorUser, nodeDebug, formatter, scm, featureTask, typescriptTask) {
  const suffix = typescriptTask ? '.ts' : featureTask ? '.sh' : editorUser ? '.py' : '.txt';
  const uri = vscode.Uri.joinPath(root, '.dockair-compose-editor-' + run + suffix);
  const program = typescriptTask ? 'const value: string = "__DOCKAIR_CHALLENGE__";\nconsole.log(value);\n' : editorUser && fs.readFileSync(path.join(__dirname, featureTask ? 'feature-task.sh' : 'nonroot-task.py'), 'utf8');
  await timed('document.initialize', 0, () => vscode.workspace.fs.writeFile(uri, Buffer.from('initial\n')));
  for (const round of [1, 2]) {
    let challenge = randomUUID();
    if (round === 2) {
      const control = path.join(__dirname, '../compose-reconnected.json');
      const deadline = Date.now() + 120_000;
      while (!fs.existsSync(control) && Date.now() < deadline) await sleep(250);
      const request = JSON.parse(fs.readFileSync(control, 'utf8'));
      if (request.run !== run) throw Error('Reconnect challenge belongs to another client');
      challenge = request.challenge;
    }
    const value = editorUser ? program.replace('__DOCKAIR_CHALLENGE__', challenge) : 'compose-editor:' + run + ':' + round + ':' + challenge + '\n';
    const doc = await timed('document.open', round, () => vscode.workspace.openTextDocument(uri));
    const editor = await timed('document.show', round, () => vscode.window.showTextDocument(doc, { preview: false }));
    const changed = await timed('document.edit', round, () => editor.edit(builder =>
      builder.replace(new vscode.Range(doc.positionAt(0), doc.positionAt(doc.getText().length)), value)));
    if (!changed || !doc.isDirty) throw Error('Expected a modified editor document');
    const saved = await timed('document.save', round, () => doc.save());
    if (!saved || doc.isDirty || doc.isClosed) throw Error('Expected an open and clean saved editor document');
    const actual = await timed('document.readBack', round, () => vscode.workspace.fs.readFile(uri));
    if (Buffer.from(actual).toString() !== value) throw Error('Compose document contents differ after save');
    const exitCode = editorUser ? await runSavedTask(root, uri, round, typescriptTask ? 'typescript' : featureTask ? 'sh' : 'python3') : undefined;
    const debuggerResult = nodeDebug ? await timed('debug.attachNode', round,
      () => require('./node-debug').debugOrder(root, challenge), 65_000) : undefined;
    const formattedFile = formatter && await timed('formatter.prettier', round, () => formatJavaScript(root, challenge), 120_000);
    const git = scm && await timed('git.sourceControl', round, () => sourceControl(root, scm, round, challenge));
    log('compose-editor-saved', { round, challenge, saved, dirty: doc.isDirty, closed: doc.isClosed, exitCode, debuggerResult, formattedFile, git });
  }
}
exports.activate = context => {
  const folder = vscode.workspace.workspaceFolders?.[0]?.uri;
  log('activation', { scheme: folder?.scheme, remote: vscode.env.remoteName, path: folder?.path, platform: process.platform });
  const compose = path.join(__dirname, 'compose.json');
  if (fs.existsSync(compose)) {
    const expected = JSON.parse(fs.readFileSync(compose, 'utf8'));
    if (expected.reopenFolder && folder?.scheme === 'file' && !vscode.env.remoteName
      && fs.realpathSync(folder.fsPath) === expected.reopenFolder) {
      const marker = path.join(__dirname, '../reopen-issued');
      if (fs.existsSync(marker)) return;
      fs.writeFileSync(marker, run, { flag: 'wx' });
      const command = 'remote-containers.reopenInContainer';
      log('reopen-issued', { command });
      vscode.commands.executeCommand(command).catch(error => log('failed', { message: error.message }));
      return;
    }
    const authorityMatches = expected.reopenFolder
      ? vscode.env.remoteName === 'dev-container' && folder?.authority.startsWith('dev-container+')
      : folder?.authority === expected.authority;
    if (folder?.scheme === 'vscode-remote' && authorityMatches && folder.path === expected.path) {
      const task = expected.stopCompose
        ? require('./stop-compose').run(folder, run, log)
        : expected.rebuild
        ? require('./rebuild').run(folder, expected.rebuild, run, log, timed, () => stopped)
        : composeDocuments(folder, expected.editorUser, expected.nodeDebug, expected.formatter, expected.scm, expected.featureTask, expected.typescriptTask);
      task.catch(error => log('failed', { message: error.message }));
    }
    return;
  }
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
