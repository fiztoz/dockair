// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && docker, "expected private socket and Docker executable");
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});

const rows = Object.fromEntries((await cli("system", "df", "--format", "{{json .}}")).stdout
  .trim().split("\n").map(line => JSON.parse(line)).map(row => [row.Type, row]));
const summary = (type, expected) => assert.deepEqual(rows[type], { Type: type, ...expected }, type);
assert.deepEqual(Object.keys(rows).sort(), ["Build Cache", "Containers", "Images", "Local Volumes"]);
// Images: the footprint is 205B and removing redis and solo frees their unique 50B.
summary("Images", { TotalCount: "3", Active: "1", Size: "205B", Reclaimable: "50B (24%)" });
summary("Containers", { TotalCount: "1", Active: "1", Size: "4.096kB", Reclaimable: "0B (0%)" });
summary("Local Volumes", { TotalCount: "2", Active: "1", Size: "0B", Reclaimable: "0B" });
summary("Build Cache", { TotalCount: "0", Active: "0", Size: "0B", Reclaimable: "0B" });

const verbose = (await cli("system", "df", "-v")).stdout;
assert.match(verbose, /REPOSITORY\s+TAG\s+IMAGE ID\s+CREATED\s+SIZE\s+SHARED SIZE\s+UNIQUE SIZE\s+CONTAINERS/);
assert.match(verbose, /^alpine\s+3\.22\s+fixture\s+.*\s150B\s+100B\s+50B\s+1$/m);
assert.match(verbose, /^redis\s+8\s+redis\s+.*\s130B\s+100B\s+30B\s+0$/m);
assert.match(verbose, /^example\.com\/solo\s+1\s+solo\s+.*\s20B\s+0B\s+20B\s+0$/m);
assert.match(verbose, /^\S+\s+alpine:3\.22\s+.*\s1\s+4\.1kB\s+.*\sUp\s+disk-usage-client-user$/m);
assert.match(verbose, /^dfdata\s+1\s+0B$/m);
assert.match(verbose, /^dfspare\s+0\s+0B$/m);
assert.match(verbose, /^Build cache usage: 0B$/m);
console.log("disk-usage-client-ok");
