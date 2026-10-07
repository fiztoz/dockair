import { test as nodeTest } from "node:test";

export const node = process.execPath;

// Preserve LIFO cleanup: reap child processes before removing their PID files.
// Node owns the after hook, including when a test fails or exceeds its timeout.
export function test(name, body, timeout = 15_000) {
  return nodeTest(name, { timeout }, async context => {
    const cleanups = [];
    context.after(async () => {
      const failures = [];
      for (const cleanup of cleanups.reverse()) {
        try {
          await cleanup();
        } catch (error) {
          failures.push(error);
        }
      }
      if (failures.length === 1) throw failures[0];
      if (failures.length > 1) throw new AggregateError(failures, "Test cleanup failed");
    });
    await body({ after: cleanup => cleanups.push(cleanup) });
  });
}
