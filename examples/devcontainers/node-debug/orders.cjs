const fs = require('node:fs');
const inspector = require('node:inspector');
const path = require('node:path');

const orderId = process.argv[2];
if (!/^[A-Za-z0-9-]+$/.test(orderId ?? '')) throw Error('Supply an order ID');
const quantity = Number(process.argv[3] ?? 1);
if (!Number.isSafeInteger(quantity) || quantity < 1 || quantity > 256) throw Error('Supply 1 to 256 units');
const prefix = path.join(__dirname, '.dockair-order-' + orderId);
function save(name, data) {
  const file = prefix + '.' + name + '.json';
  fs.writeFileSync(file + '.tmp', JSON.stringify(data));
  fs.renameSync(file + '.tmp', file);
}
inspector.open(9229, '127.0.0.1');
save('ready', { pid: process.pid, uid: process.getuid(), address: new URL(inspector.url()).hostname, port: 9229 });
const expires = Date.now() + 90_000;
function processOrder() {
  const units = quantity;
  const total = units * 7; // Set a source breakpoint here.
  if (fs.existsSync(prefix + '.release')) {
    save('done', { orderId, units, total, pid: process.pid, uid: process.getuid(), platform: process.platform });
  } else if (Date.now() < expires) {
    setTimeout(processOrder, 150);
  } else {
    throw Error('Timed out waiting for order release');
  }
}
processOrder();
