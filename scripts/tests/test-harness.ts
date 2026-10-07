import { test as bunTest } from "bun:test";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";

// Cleanup return values (for example child.kill's boolean) are ignored; any
// returned promise is still awaited and every thrown/rejected error is retained.
export type Cleanup = () => unknown;
export interface TestContext {
  after(cleanup: Cleanup): void;
}
type TestBody = (context: TestContext) => void | Promise<void>;

function resolveNode(): string {
  const command = process.env.NODE ?? "node";
  if (command.includes("/")) return command;
  for (const directory of (process.env.PATH ?? "").split(delimiter)) {
    const candidate = join(directory, command);
    try {
      accessSync(candidate, constants.X_OK);
      return candidate;
    } catch {
      // Keep searching PATH entries.
    }
  }
  throw new Error(`Unable to resolve Node executable: ${command}`);
}

export const node = resolveNode();

/** Provides the Node-style per-test after hook Bun's callback does not supply. */
export function test(name: string, body: TestBody, timeout = 15_000): void {
  bunTest(name, async () => {
    const cleanups: Cleanup[] = [];
    let failed = false;
    let failure: unknown;
    try {
      await body({ after: cleanup => cleanups.push(cleanup) });
    } catch (error) {
      failed = true;
      failure = error;
    }

    const cleanupFailures: unknown[] = [];
    for (const cleanup of cleanups.reverse()) {
      try {
        await cleanup();
      } catch (error) {
        cleanupFailures.push(error);
      }
    }

    if (failed && cleanupFailures.length > 0) {
      throw new AggregateError([failure, ...cleanupFailures], "Test and cleanup failed");
    }
    if (failed) throw failure;
    if (cleanupFailures.length === 1) throw cleanupFailures[0];
    if (cleanupFailures.length > 1) throw new AggregateError(cleanupFailures, "Test cleanup failed");
  }, timeout);
}
