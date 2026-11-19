// Docker is always directed to the private socket supplied by the Swift fixture.
// The gateway holds six events at ten-second intervals starting at 2020-01-01T00:00:00Z.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

const [socket, docker, base] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && docker?.startsWith("/") && base === "1577836800");
const cli = (...args: string[]) => promisify(execFile)(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});
const format = "{{.Type}} {{.Action}} {{.Actor.ID}}";
const lines = (stdout: string) => stdout.trim().split(/\r?\n/).filter(Boolean);
const get = (path: string) => new Promise<{ status: number | undefined; body: string }>((resolve, reject) => {
  const req = request({ socketPath: socket, method: "GET", path }, res => {
    const chunks: Buffer[] = [];
    res.on("data", chunk => chunks.push(Buffer.from(chunk)));
    res.on("error", reject);
    res.on("end", () => resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString() }));
  });
  req.setTimeout(5000, () => req.destroy(new Error("fixture request timed out")));
  req.on("error", reject);
  req.end();
});

// RFC 3339 and Unix bounds are converted by the real client; both bounds are inclusive.
const window = await cli("events", "--since", "2020-01-01T00:00:00Z", "--until", "2020-01-01T00:00:20Z", "--format", format);
assert.deepEqual(lines(window.stdout), ["container create c1", "container die c1", "network create n1"]);
const unix = await cli("events", "--since", "1577836810", "--until", "1577836830", "--format", format);
assert.deepEqual(lines(unix.stdout), ["container die c1", "network create n1", "container start c1"]);
const fractional = await cli("events", "--since", "1577836810.5", "--until", "1577836830.5", "--format", format);
assert.deepEqual(lines(fractional.stdout), ["network create n1", "container start c1"]);
const filtered = await cli(
  "events", "--since", "1577836800", "--until", "1577836830", "--filter", "type=container", "--filter", "event=die",
  "--format", format);
assert.deepEqual(lines(filtered.stdout), ["container die c1"]);
const labelled = await cli(
  "events", "--since", "1577836800", "--until", "1577836830", "--filter", "label=tier=front", "--format", format);
assert.deepEqual(lines(labelled.stdout), ["container create c1", "container die c1", "container start c1"]);
const network = await cli("events", "--since", base, "--until", "1577836830", "--filter", "network=fixture-",
  "--filter", "type=network", "--filter", "scope=local", "--format", format);
assert.deepEqual(lines(network.stdout), ["network create n1"]);
// A resource selector alone matches an actor, not a type: these container actors are named web.
const actorOnly = await cli("events", "--since", base, "--until", "1577836830", "--filter", "network=we", "--format", format);
assert.deepEqual(lines(actorOnly.stdout), lines(labelled.stdout));
const byImage = await cli("events", "--since", base, "--until", "1577836830", "--filter", "image=alpine",
  "--filter", "event=die", "--format", format);
assert.deepEqual(lines(byImage.stdout), ["container die c1"]);
const notPrefix = await cli("events", "--since", base, "--until", "1577836830", "--filter", "image=alpi", "--format", format);
assert.deepEqual(lines(notPrefix.stdout), []);
const otherScope = await cli("events", "--since", base, "--until", "1577836830", "--filter", "scope=swarm", "--format", format);
assert.deepEqual(lines(otherScope.stdout), []);
const healthWindow = ["events", "--since", base, "--until", "1577836850", "--format", format];
const health = await cli(...healthWindow, "--filter", "event=health_status", "--filter", "container=c1");
assert.deepEqual(lines(health.stdout), ["container health_status: healthy c1", "container health_status: unhealthy c1"]);
const exactHealth = await cli(...healthWindow, "--filter", "event=health_status: healthy");
assert.deepEqual(lines(exactHealth.stdout), ["container health_status: healthy c1"]);
const none = await cli("events", "--since", "1577836700", "--until", "1577836750", "--format", format);
assert.equal(none.stdout.trim(), "");

// A duration `until` in the future replays what is buffered, streams new events, then ends by itself.
await cli("volume", "create", "events-before");
const started = Date.now();
const following = cli("events", "--since", "1m", "--until=-2s", "--filter", "type=volume", "--filter", "volume=events-", "--format", format);
await new Promise(resolve => setTimeout(resolve, 500));
await cli("volume", "create", "other-volume");
await cli("volume", "create", "events-during");
const followed = await following;
const elapsed = Date.now() - started;
assert.deepEqual(lines(followed.stdout), ["volume create events-before", "volume create events-during"]);
assert.ok(elapsed >= 1000 && elapsed < 12000, `events ended after ${elapsed} ms`);

// The raw API: NDJSON with Moby's message fields, a normal end of response, and 400 for bad windows.
const raw = await get("/v1.45/events?since=1577836800&until=1577836810");
assert.equal(raw.status, 200);
const events = lines(raw.body).map(line => JSON.parse(line));
assert.deepEqual(events.map(event => event.Actor.ID), ["c1", "c1"]);
assert.deepEqual(events.map(event => event.timeNano), [1577836800000000000, 1577836810000000000]);
assert.deepEqual(events.map(event => event.time), [1577836800, 1577836810]);
for (const [query, message] of [
  ["since=abc", 'strconv.ParseInt: parsing "abc": invalid syntax'],
  ["until=1.x", 'strconv.ParseInt: parsing "x": invalid syntax'],
  ["since=20&until=10", "`since` time (20) cannot be after `until` time (10)"],
]) {
  const rejected = await get("/v1.45/events?" + query);
  assert.equal(rejected.status, 400);
  assert.equal(JSON.parse(rejected.body).message, message);
}
// Use a real client for all three mutations; the fixture runtime already has this image.
const created = (await cli("create", "--pull=never", "--name", "before-rename", "alpine:3.22", "true")).stdout.trim();
assert.match(created, /^[0-9a-f]{64}$/);
await cli("rename", created, "after-rename");
await cli("rm", created);
const observed = await cli("events", "--since", "1m", "--until", new Date(Date.now() + 200).toISOString(),
  "--filter", "image=alpine", "--filter", "container=" + created, "--filter", "event=rename", "--filter", "event=destroy",
  "--format", "{{.Action}} {{.Actor.Attributes.name}} {{.Actor.Attributes.image}}");
assert.deepEqual(lines(observed.stdout), ["rename after-rename alpine:3.22", "destroy after-rename alpine:3.22"]);
const exited = (await cli("create", "--pull=never", "--name", "observed-exit", "alpine:3.22", "true")).stdout.trim();
await cli("start", exited);
assert.equal((await cli("wait", exited)).stdout.trim(), "0");
const die = await cli("events", "--since", "1m", "--until", new Date(Date.now() + 200).toISOString(),
  "--filter", "container=" + exited, "--filter", "image=alpine", "--filter", "event=die",
  "--format", "{{.Actor.Attributes.name}} {{.Actor.Attributes.image}} {{.Actor.Attributes.exitCode}}");
assert.deepEqual(lines(die.stdout), ["observed-exit alpine:3.22 0"]);
console.log("events-client-ok");
