import { randomBytes } from 'node:crypto';

/** Generate all destructive-operation selectors internally, never from the caller. */
export function newIdentity() {
  const owner = randomBytes(16).toString('hex');
  // Leave room under DockAir's 63-character limit for Compose's temporary
  // recreation prefix, including the longest service name (`cache`).
  return { owner, project: `dockairrb${owner}`, image: `dockair-rebuild-${owner}:fixture` };
}

/** Strip ambient Docker and Compose configuration before setting private fixture values. */
export function sanitizedEnvironment(source: NodeJS.ProcessEnv): NodeJS.ProcessEnv {
  return Object.fromEntries(Object.entries(source).filter(([key]) =>
    !/^(DOCKER_|COMPOSE_|BUILDX_|BUILDKIT_|DOCKAIR_)/.test(key) && key !== 'DEBUG'));
}

/** Fail closed before deleting an image, including when inspection is incomplete. */
export function imageOwned(identity: ReturnType<typeof newIdentity>, tag: string, labels: unknown): boolean {
  if (tag !== identity.image || !labels || typeof labels !== 'object') return false;
  return (labels as Record<string, unknown>)['com.dockair.tests.compose-rebuild.owner'] === identity.owner;
}
