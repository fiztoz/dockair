#!/usr/bin/env bun
// Copy this file into a private fixture directory. Never invoke Docker or open the socket.
const [flag, host, ...args] = Bun.argv.slice(2);
if (flag !== "--host" || host !== `unix://${import.meta.dir}/data/docker.sock`) process.exit(98);

const web = "a".repeat(64);
const cache = "b".repeat(64);
const members = [
  { ID: web, Names: "store-web-1", Image: "nginx:alpine", State: "running", Status: "Up 3 minutes",
    Service: "web", Health: "healthy", Hash: "1".repeat(64) },
  { ID: cache, Names: "store-cache-1", Image: "redis:7", State: "exited", Status: "Exited (0)",
    Service: "cache", Health: "", Hash: "2".repeat(64) },
];
function matches(...expected: string[]) {
  return args.length === expected.length && expected.every((value, i) => args[i] === value);
}
function row(value: object) {
  console.log(JSON.stringify(value));
}

if (matches("ps", "--all", "--no-trunc", "--format", "json")) {
  for (const { ID, Names, Image, State, Status } of members) row({ ID, Names, Image, State, Status });
} else if (args.length === 7 && args[6].startsWith("{") &&
  matches("ps", "--all", "--no-trunc", "--filter", "label=com.docker.compose.project", "--format", args[6])) {
  for (const member of members) {
    row({ ...member, Project: "store", Number: "1", OneOff: "False", Directory: "/fixture", Files: "/fixture/compose.yaml" });
  }
} else if (matches("stats", "--no-stream", "--format", "json", web)) {
  row({ CPUPerc: "3.5%", MemUsage: "68MiB / 512MiB" });
} else if (matches("logs", "--tail", "200", web) || matches("logs", "--tail", "200", cache)) {
  console.log(args[3] === web ? "Fixture: HTTP server ready on :8080" : "Fixture: cache stopped");
} else if (matches("image", "ls", "--no-trunc", "--format", "{{json .}}")) {
  row({ ID: "sha256:" + "c".repeat(64), Repository: "nginx", Tag: "alpine", Size: "42MB" });
} else if (matches("volume", "ls", "--format", "{{json .}}")) {
  row({ Name: "store-data", Driver: "local" });
} else if (matches("network", "ls", "--no-trunc", "--format", "{{json .}}")) {
  row({ ID: "d".repeat(64), Name: "store-network", Driver: "bridge" });
} else {
  console.error("Read-only Desktop fixture: unsupported request");
  process.exit(99);
}
