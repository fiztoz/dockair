const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: sleep } = require('node:timers/promises');

// Runs in the isolated editor's local extension host. The document belongs to
// its remote workspace. Only the runner can create this window's close request.
exports.run = async (root, run, log) => {
  const uri = vscode.Uri.joinPath(root, 'message.txt');
  const document = await vscode.workspace.openTextDocument(uri);
  const before = document.getText();
  const editor = await vscode.window.showTextDocument(document);
  if (!await editor.edit(change => change.insert(document.positionAt(before.length), run + '\n'))) {
    throw Error('Remote document edit was refused');
  }
  if (!await document.save() || document.isDirty || document.isClosed) throw Error('Remote document save failed');
  log('stop-compose-saved', { before, after: document.getText() });
  const close = path.join(__dirname, '../close-' + run);
  const deadline = Date.now() + 120_000;
  while (!fs.existsSync(close)) {
    if (Date.now() >= deadline) throw Error('No close request for this window');
    await sleep(200);
  }
  log('stop-compose-closing');
  await vscode.commands.executeCommand('workbench.action.closeWindow');
};
