const vscode = require('vscode');

const name = 'Attach to the order worker';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function receipt(uri) {
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    try { return JSON.parse(Buffer.from(await vscode.workspace.fs.readFile(uri)).toString()); }
    catch (error) { if (error.code !== 'FileNotFound') throw error; }
    await sleep(100);
  }
  throw Error('Missing debugger workload receipt: ' + uri.path);
}
function belongsTo(session, folder) {
  for (let item = session; item; item = item.parentSession) {
    if (item.name === name && item.workspaceFolder?.uri.toString() === folder.uri.toString()) return true;
  }
  return false;
}
async function pausedOrderFrame(sessions, source, line) {
  const deadline = Date.now() + 20_000;
  let lastLocation = 'no paused stack reported';
  while (Date.now() < deadline) {
    for (const session of sessions) {
      try {
        const { threads } = await session.customRequest('threads');
        for (const { id: threadId } of threads) {
          const { stackFrames } = await session.customRequest('stackTrace', { threadId, startFrame: 0, levels: 1 });
          const frame = stackFrames[0];
          if (!frame) continue;
          lastLocation = frame.source?.path + ':' + frame.line;
          if ([source.path, source.toString()].includes(frame.source?.path) && frame.line === line + 1) {
            return { session, threadId, frameId: frame.id };
          }
        }
      } catch {
        // Active targets have no stack until the debugger installs the breakpoint and stops.
      }
    }
    await sleep(200);
  }
  throw Error('The debugger did not report the order breakpoint: ' + lastLocation);
}
exports.debugOrder = async (root, challenge) => {
  const folder = vscode.workspace.getWorkspaceFolder(root);
  const source = vscode.Uri.joinPath(root, 'orders.cjs');
  const document = await vscode.workspace.openTextDocument(source);
  const line = document.getText().split('\n').findIndex(text => text.includes('const total = units * 7;'));
  if (line < 0) throw Error('Missing order breakpoint line');
  const breakpoint = new vscode.SourceBreakpoint(new vscode.Location(source, new vscode.Position(line, 0)));
  const prefix = '.dockair-order-' + challenge;
  const expectedUnits = 1 + Number.parseInt(challenge.slice(0, 2), 16);
  const task = new vscode.Task({ type: 'process' }, folder, 'Order worker ' + challenge, 'DockAir',
    new vscode.ProcessExecution('node', [source.path, challenge, String(expectedUnits)], { cwd: root.path, env: { NODE_OPTIONS: '' } }));
  let execution, session;
  const sessions = new Set();
  const listener = vscode.debug.onDidStartDebugSession(s => {
    if (belongsTo(s, folder)) {
      sessions.add(s);
      if (s.name === name) session = s;
    }
  });
  let taskListener;
  const ended = new Promise(resolve => {
    taskListener = vscode.tasks.onDidEndTaskProcess(event => {
      if (event.execution.task.name === task.name) resolve(event.exitCode);
    });
  });
  try {
    vscode.debug.addBreakpoints([breakpoint]);
    execution = await vscode.tasks.executeTask(task);
    const ready = await receipt(vscode.Uri.joinPath(root, prefix + '.ready.json'));
    if (ready.address !== '127.0.0.1' || ready.port !== 9229 || !Number.isInteger(ready.pid) || ready.pid < 1) {
      throw Error('The order worker did not open the expected guest loopback listener');
    }
    if (!await vscode.debug.startDebugging(folder, name)) throw Error('VS Code refused its workspace attach configuration');
    const paused = await pausedOrderFrame(sessions, source, line);
    const evaluate = async expression => (await paused.session.customRequest('evaluate', {
      expression, frameId: paused.frameId, context: 'watch',
    })).result;
    const matches = await evaluate('orderId === ' + JSON.stringify(challenge) + ' && process.platform === "linux"');
    const pid = Number(await evaluate('process.pid'));
    const uid = Number(await evaluate('process.getuid()'));
    const units = Number(await evaluate('units'));
    if (matches !== 'true' || pid !== ready.pid || uid !== ready.uid || units !== expectedUnits) {
      throw Error('Unexpected paused order variables');
    }
    await vscode.workspace.fs.writeFile(vscode.Uri.joinPath(root, prefix + '.release'), Buffer.from(challenge));
    vscode.debug.removeBreakpoints([breakpoint]);
    await paused.session.customRequest('continue', { threadId: paused.threadId });
    const completed = await receipt(vscode.Uri.joinPath(root, prefix + '.done.json'));
    if (completed.pid !== pid || completed.total !== units * 7 || completed.orderId !== challenge) {
      throw Error('Resumed order worker produced an unexpected result');
    }
    if (session) await vscode.debug.stopDebugging(session);
    session = undefined;
    let timeout;
    try {
      const exit = await Promise.race([ended, new Promise((_, reject) => {
        timeout = setTimeout(() => reject(Error('Order worker did not exit')), 10_000);
      })]);
      if (exit !== 0) throw Error('Order worker exited with ' + exit);
    } finally { clearTimeout(timeout); }
    execution = undefined;
    return { file: source.path, line: line + 1, pid, uid, units, orderId: challenge, total: completed.total };
  } finally {
    vscode.debug.removeBreakpoints([breakpoint]);
    listener.dispose();
    taskListener.dispose();
    if (session) await vscode.debug.stopDebugging(session);
    execution?.terminate();
  }
};
