const vscode = require('vscode');
const fs = require('node:fs/promises');
const path = require('node:path');

const file = '.dockair-rebuild-note.txt';
const command = 'remote-containers.rebuildContainer';
const directory = path.dirname(__dirname);
const requestPath = path.join(directory, 'rebuild-request.json');
const dispatchPath = path.join(directory, 'rebuild-dispatched.json');
const uuid = /^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$/i;

async function readControl(filePath) {
  try { return JSON.parse(await fs.readFile(filePath, 'utf8')); } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
}

async function readMarker(root, expected) {
  const uri = root.with({ path: '/opt/dockair-rebuild-marker' });
  const bytes = await vscode.workspace.fs.readFile(uri);
  if (!Buffer.from(bytes).equals(Buffer.from(expected + '\n'))) throw Error('Unexpected marker in remote image');
}

async function editNote(root, previous, append) {
  const uri = vscode.Uri.joinPath(root, file);
  if (!previous) {
    const create = new vscode.WorkspaceEdit();
    create.createFile(uri, { overwrite: false, ignoreIfExists: false });
    if (!await vscode.workspace.applyEdit(create)) throw Error('Could not create fresh rebuild note');
  }
  const bytes = await vscode.workspace.fs.readFile(uri);
  const doc = await vscode.workspace.openTextDocument(uri);
  const editor = await vscode.window.showTextDocument(doc, { preview: false });
  if (!Buffer.from(bytes).equals(Buffer.from(previous)) || doc.getText() !== previous || doc.isDirty) {
    throw Error('Unexpected workspace contents before rebuild editor operation');
  }
  const changed = await editor.edit(edit => edit.insert(doc.positionAt(previous.length), append));
  if (!changed || !doc.isDirty) throw Error('Rebuild editor operation did not modify the document');
  const saved = await doc.save();
  const value = previous + append;
  const actual = await vscode.workspace.fs.readFile(uri);
  if (!saved || doc.isDirty || doc.isClosed || doc.getText() !== value || !Buffer.from(actual).equals(Buffer.from(value))) {
    throw Error('Rebuild note did not reach a clean, open, saved state');
  }
  return { file, value, saved, dirty: doc.isDirty, closed: doc.isClosed };
}

async function proveUser(root) {
  const receipt = vscode.Uri.joinPath(root, '.dockair-rebuild-user.json');
  const name = 'DockAir rebuild user proof';
  const script = "import json,os,pwd,sys; json.dump({'uid':os.getuid(),'user':pwd.getpwuid(os.getuid()).pw_name},open(sys.argv[1],'w'))";
  const task = new vscode.Task({ type: 'process' }, vscode.workspace.getWorkspaceFolder(root), name, 'DockAir',
    new vscode.ProcessExecution('python3', ['-c', script, receipt.path], { cwd: root.path }));
  let listener, execution;
  try {
    const ended = new Promise(resolve => { listener = vscode.tasks.onDidEndTaskProcess(e => {
      if (e.execution.task.name === name) resolve(e.exitCode);
    }); });
    execution = await vscode.tasks.executeTask(task);
    if (await ended !== 0) throw Error('Rebuild user proof task failed');
    execution = undefined;
  } finally { listener?.dispose(); execution?.terminate(); }
}

exports.run = async (root, rebuild, run, log, timed, isDeactivated) => {
  const owner = vscode.extensions.getExtension('ms-vscode-remote.remote-containers');
  if (process.platform !== 'darwin' || vscode.env.remoteName !== 'dev-container'
    || owner?.extensionKind !== vscode.ExtensionKind.UI) throw Error('Expected the local Dev Containers extension in a remote window');
  if (!rebuild.native && ![rebuild.before, rebuild.after].every(value => typeof value === 'string' && value.length && !/[\r\n]/.test(value))
    || !rebuild.native && rebuild.before === rebuild.after) throw Error('Expected two distinct baked image markers');

  const previousDispatch = await readControl(dispatchPath);
  if (previousDispatch) {
    const request = await readControl(requestPath);
    if (!request || !uuid.test(request.run) || !uuid.test(request.challenge) || request.run === run
      || request.run !== previousDispatch.run || request.challenge !== previousDispatch.challenge) {
      throw Error('Rebuild activation does not match the original dispatch');
    }
    if (!rebuild.native) await timed('rebuild.readNewMarker', 2, () => readMarker(root, rebuild.after), 120_000);
    const previous = 'before:' + request.run + '\n';
    const saved = await timed('rebuild.saveAfter', 2, () => editNote(root, previous, 'after:' + request.challenge + '\n'));
    if (rebuild.native) await timed('rebuild.proveUser', 2, () => proveUser(root));
    log('rebuild-after', { firstRun: request.run, challenge: request.challenge, marker: rebuild.after, previous, ...saved });
    return;
  }

  if (!rebuild.native) await timed('rebuild.readOriginalMarker', 1, () => readMarker(root, rebuild.before), 120_000);
  const saved = await timed('rebuild.saveBefore', 1, () => editNote(root, '', 'before:' + run + '\n'));
  log('rebuild-before', { marker: rebuild.before, ...saved });
  const deadline = Date.now() + 180_000;
  let request;
  while (!(request = await readControl(requestPath))) {
    if (Date.now() >= deadline) throw Error('Timed out waiting for the changed Dockerfile');
    await new Promise(resolve => setTimeout(resolve, 250));
  }
  if (request.run !== run || !uuid.test(request.challenge)) throw Error('Rebuild request does not belong to this editor run');
  if (!(await vscode.commands.getCommands(true)).includes(command)) throw Error('The installed rebuild command is unavailable');
  await fs.writeFile(dispatchPath, JSON.stringify({ run, challenge: request.challenge }), { flag: 'wx', mode: 0o600 });
  log('rebuild-command', { command, challenge: request.challenge });
  // The installed extension prepares its own removal and reloads the window. Only the
  // next extension-host activation can record the image change and second editor save.
  try {
    await vscode.commands.executeCommand(command);
  } catch (error) {
    // Reload can cancel the old UI host's outstanding command after deactivate.
    if (!isDeactivated() || error?.message !== 'Canceled') throw error;
    log('rebuild-command-canceled-on-reload', { command, challenge: request.challenge });
  }
};
