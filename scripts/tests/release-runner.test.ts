import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { retryPreview } from '../release/retry-preview';

function workflow(name: string) {
  const file = new URL(`../../.github/workflows/${name}.yml`, import.meta.url);
  return Bun.YAML.parse(readFileSync(file, 'utf8')) as any;
}

test('CI and release choose only a fixed hosted runner and matching Xcode', () => {
  const release = workflow('release');
  for (const job of [workflow('ci').jobs.verify, release.jobs.package]) {
    expect(job['runs-on']).toBe('xcode-27');
    expect(job.env.DEVELOPER_DIR).toBe('/Applications/Xcode_27.2.app/Contents/Developer');
    expect(job.env.MACOSX_DEPLOYMENT_TARGET).toBe('26.0');
  }
});

test('release still gates drafts on the separate macOS 26 installer test and a tag', () => {
  const jobs = workflow('release').jobs;
  expect(jobs.verify_macos_26.needs).toEqual(['package', 'sign']);
  expect(jobs.verify_macos_26.if).toContain("needs.sign.result == 'success'");
  expect(jobs.verify_macos_26.if).toContain("needs.sign.result == 'skipped'");
  expect(jobs.verify_macos_26.uses).toBe('./.github/workflows/verify-installer.yml');
  expect(workflow('verify-installer').jobs.verify['runs-on']).toBe('macos-26');
  expect(jobs.draft.needs).toEqual(['package', 'verify_macos_26']);
  expect(jobs.draft.if).toContain("github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')");
  expect(jobs.draft.if).toContain("needs.verify_macos_26.result == 'success'");
});

test('the disposable installer job checks its artifact before testing system changes', () => {
  const installer = workflow('verify-installer');
  expect(Object.keys(installer.jobs)).toEqual(['verify']);
  expect(installer.permissions).toEqual({ actions: 'read', contents: 'read' });
  const { steps, environment } = installer.jobs.verify;
  expect(environment).toBeUndefined();
  const lifecycle = steps.findIndex((s: any) => s.run?.includes('verify-installation.ts'));
  const checked = steps.findIndex((s: any) => s.run?.includes('verify-downloaded.sh'));
  expect(checked).toBeGreaterThanOrEqual(0);
  expect(lifecycle).toBeGreaterThan(checked);
  expect(steps[lifecycle].env.HOST_KIND).toBe('${{ runner.environment }}');
  expect(steps[lifecycle].env.VERSION).toBe('${{ steps.source.outputs.version }}');
  expect(steps[lifecycle]['continue-on-error']).toBeUndefined();
  expect(steps[lifecycle].if).toBeUndefined();
  const setup = steps.findIndex((s: any) => /^oven-sh\/setup-bun@[a-f0-9]{40}$/.test(s.uses));
  expect(setup).toBeGreaterThanOrEqual(0);
  expect(setup).toBeLessThan(lifecycle);
  expect(JSON.stringify(installer)).not.toContain('secrets.');
});

test('only the isolated protected tag job receives signing credentials', () => {
  const jobs = workflow('release').jobs;
  const { sign, ...others } = jobs;
  expect(JSON.stringify(others)).not.toContain('secrets.');
  expect(sign.environment).toBe('production-signing');
  expect(sign.needs).toBe('package');
  expect(sign.permissions).toEqual({ contents: 'read', actions: 'read' });
  expect(sign.if).toContain("needs.package.outputs.signing == 'developer-id'");
  expect(sign.if).toContain("github.event_name == 'push'");
  expect(sign.if).toContain('github.ref_protected');
  const privileged = sign.steps.filter((s: any) => JSON.stringify(s).includes('secrets.'));
  expect(privileged).toHaveLength(1);
  expect(privileged[0].run).toContain('signed-package.sh');
  // Certificate names and team IDs must not appear as plain step variables in public logs.
  const apple = [
    'APPLE_APPLICATION_IDENTITY', 'APPLE_INSTALLER_IDENTITY', 'APPLE_TEAM_ID',
    'APPLE_CERTIFICATES_P12_BASE64', 'APPLE_CERTIFICATES_PASSWORD', 'APPLE_ID', 'APPLE_APP_PASSWORD',
  ];
  for (const key of apple) {
    expect(privileged[0].env[key]).toBe('${{ secrets.' + key + ' }}');
  }
  expect(JSON.stringify(jobs)).not.toContain('vars.APPLE_');
  expect(sign.steps[0].with['persist-credentials']).toBe(false);
  expect(sign.steps[0].with.ref).toBe('${{ needs.package.outputs.commit }}');
  expect(sign.steps[1].with['artifact-ids']).toBe('${{ needs.package.outputs.input_id }}');
  expect(sign.steps[2].env.DIGEST).toBe('${{ needs.package.outputs.input_digest }}');
  expect(sign.steps[2].run).toContain('signing-input.py');
  expect(JSON.stringify(sign)).not.toContain('verify-assets.sh');
  expect(JSON.stringify(sign)).not.toContain('make ');
});

const sha = 'a'.repeat(40);
function preview(attempt = 1) {
  const repository = { full_name: 'fiztoz/dockair' };
  const run = {
    id: 42, repository, head_repository: repository, path: '.github/workflows/release.yml',
    event: 'workflow_dispatch', head_branch: 'main', head_sha: sha,
    status: 'completed', conclusion: 'failure', run_attempt: attempt,
  };
  const job = {
    id: 23, name: 'package', labels: ['xcode-27'], status: 'completed', run_attempt: attempt,
    conclusion: 'cancelled', runner_id: 0, runner_name: '', steps: [] as unknown[],
  };
  const listing = { total_count: 2, jobs: [job, { conclusion: 'skipped' }] };
  const annotation = {
    annotation_level: 'failure', message: 'The job was not acquired by Runner of type hosted even after multiple attempts',
  };
  const head = { sha };
  const posts: string[] = [];
  function api(path: string, method?: string) {
    if (method === 'POST') return posts.push(path);
    switch (path) {
      case 'actions/runs/42': return run;
      case `actions/runs/42/attempts/${attempt}/jobs`: return listing;
      case 'check-runs/23/annotations': return [annotation];
      case 'git/ref/heads/main': return { object: head };
      default: throw new Error(`Unexpected path ${path}`);
    }
  }
  return { run, job, listing, annotation, head, api, posts };
}

test('preview retry is dry by default and targets just the unassigned job on apply', () => {
  for (const attempt of [1, 2]) {
    const { job, api, posts } = preview(attempt);
    if (attempt === 2) job.labels = ['macos-26'];
    expect(retryPreview('42', sha, false, api)).toContain(`attempt ${attempt + 1}/3`);
    expect(posts).toEqual([]);
    retryPreview('42', sha, true, api);
    expect(posts).toEqual(['actions/jobs/23/rerun']);
  }
});

test('only the known ARM64 capacity notice may accompany the allocation failure', () => {
  const { api, annotation, posts } = preview();
  const notice = {
    annotation_level: 'notice',
    message: 'Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.',
  };
  const check = (annotations: typeof notice[]) => retryPreview('42', sha, false, (path, method) =>
    path === 'check-runs/23/annotations' ? annotations : api(path, method));
  for (const invalid of [[notice], [annotation, annotation], [annotation, notice, notice],
    [annotation, { ...notice, message: 'Unexpected notice' }], [annotation, { ...notice, annotation_level: 'warning' }]]) {
    expect(() => check(invalid)).toThrow('allocation error');
  }
  expect(check([annotation, notice])).toContain('eligible');
  expect(check([notice, annotation])).toContain('eligible');
  expect(posts).toEqual([]);
});

test('never retry a tag, stale run, real failure, ambiguous cancellation or exhausted run', () => {
  const cases: Array<(fixture: ReturnType<typeof preview>) => void> = [
    f => { f.run.event = 'push'; }, f => { f.run.head_branch = 'v0.24.0'; },
    f => { f.run.head_sha = 'b'.repeat(40); }, f => { f.head.sha = 'b'.repeat(40); },
    f => { f.run.run_attempt = 3; }, f => { f.run.head_repository = { full_name: 'other/repo' }; },
    f => { f.job.steps.push({ conclusion: 'failure' }); }, f => { f.job.runner_id = 123; },
    f => { f.job.labels = ['self-hosted']; }, f => { f.job.conclusion = 'failure'; },
    f => { f.job.run_attempt = 2; }, f => { f.annotation.message = 'Cancelled by a user'; },
    f => { f.listing.total_count++; }, f => { f.listing.jobs[1].conclusion = 'failure'; },
  ];
  for (const change of cases) {
    const fixture = preview();
    change(fixture);
    expect(() => retryPreview('42', sha, true, fixture.api)).toThrow();
    expect(fixture.posts).toEqual([]);
  }
});

// Preview 52264819926: attempt two carried the successful package forward
// with a different job ID but the same upload time and attempt-one artifact.
function installerPreview(attempt = 1, built = 1) {
  const base = preview(attempt);
  const repo = { ...base.run.repository, id: 123 };
  const run = { ...base.run, repository: repo, head_repository: repo };
  const job = {
    ...base.job, run_id: 42, head_sha: sha, labels: ['macos-26'],
    name: 'Test release downloads on macOS 26 / Test release downloads on macOS 26',
  };
  const upload = {
    name: 'Run actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02', conclusion: 'success',
    started_at: '2026-12-28T10:00:24Z', completed_at: '2026-12-28T10:00:26Z',
  };
  const pkg = {
    ...job, id: 24, name: 'package', conclusion: 'success', runner_id: 123, labels: ['xcode-27'],
    steps: [
      { name: 'Stage signing input', conclusion: 'skipped' },
      { name: 'Transfer signing input', conclusion: 'skipped' },
      { name: 'Build unsigned installer', conclusion: 'success' },
      { name: 'Verify installer and per-user archive', conclusion: 'success' }, upload,
    ],
  };
  const draft = { ...job, id: 25, name: 'draft', conclusion: 'skipped' };
  const sign = { ...draft, id: 26, name: 'sign', runner_id: 0, runner_name: '', steps: [] };
  const listing = { total_count: 4, jobs: [job, pkg, draft, sign] };
  const artifact = {
    id: 65, name: `DockAir-0.24.0-macos-arm64-42-${built}`, digest: 'sha256:' + 'c'.repeat(64),
    expired: false, size_in_bytes: 123, created_at: upload.completed_at, expires_at: '2099-01-01T00:00:00Z',
    workflow_run: { id: 42, head_sha: sha, head_branch: 'main', repository_id: 123, head_repository_id: 123 },
  };
  const artifacts = { total_count: 1, artifacts: [artifact] };
  const original = structuredClone({ total_count: 4, jobs: listing.jobs.map(j => ({ ...j, id: j.id + 10, run_attempt: 1 })) });
  if (built === 2) {
    // A skipped workflow call has no nested job suffix.
    Object.assign(original.jobs[0], { name: 'Test release downloads on macOS 26', conclusion: 'skipped', labels: [] });
    Object.assign(original.jobs[1], { conclusion: 'cancelled', runner_id: 0, runner_name: '', steps: [] });
  }
  function api(path: string, method?: 'POST') {
    if (method) return base.api(path, method);
    if (path === 'actions/runs/42') return run;
    if (path === `actions/runs/42/attempts/${attempt}/jobs`) return listing;
    if (path === 'actions/runs/42/attempts/1/jobs') return original;
    if (path === 'actions/runs/42/artifacts') return artifacts;
    if (path === 'check-runs/33/annotations' || path === 'check-runs/34/annotations') return [base.annotation];
    return base.api(path);
  }
  const confirmation = `23:65:${artifact.digest}`;
  return { ...base, run, job, pkg, draft, listing, original, upload, artifact, artifacts, api, confirmation };
}

test('installer recovery is explicit and only reruns the unassigned verifier with the original upload', () => {
  for (const [attempt, built] of [[1, 1], [2, 1], [2, 2]]) {
    const f = installerPreview(attempt, built);
    const options = { version: '0.24.0' };
    expect(() => retryPreview('42', sha, true, f.api)).toThrow();
    const dry = retryPreview('42', sha, false, f.api, options);
    expect(dry).toContain(f.artifact.name);
    expect(dry).toContain(f.confirmation);
    expect(() => retryPreview('42', sha, true, f.api, options)).toThrow();
    expect(f.posts).toEqual([]);
    retryPreview('42', sha, true, f.api, { ...options, confirmation: f.confirmation });
    expect(f.posts).toEqual(['actions/jobs/23/rerun']);
  }
});

test('installer retries reject stale, signed, ambiguous or already executed jobs and artifacts', () => {
  const changes: Array<(f: ReturnType<typeof installerPreview>) => void> = [
    f => { f.run.event = 'push'; }, f => { f.run.run_attempt = 3; }, f => { f.head.sha = 'b'.repeat(40); },
    f => { f.job.id++; }, f => { f.job.name = 'verify'; }, f => { f.job.labels = ['xcode-27']; },
    f => { f.job.runner_name = 'assigned'; }, f => { f.job.steps.push({ conclusion: 'failure' }); },
    f => { f.annotation.message = 'installer failed'; }, f => { f.draft.conclusion = 'failure'; },
    f => { f.pkg.conclusion = 'failure'; }, f => { f.pkg.steps[0].conclusion = 'success'; },
    f => { f.pkg.steps[1].conclusion = 'success'; }, f => { f.pkg.steps[2].conclusion = 'skipped'; }, f => { f.upload.conclusion = 'failure'; },
    f => { f.listing.jobs[3].conclusion = 'success'; }, f => { f.listing.jobs[3].runner_id = 123; },
    f => { f.listing.total_count++; }, f => { f.artifacts.total_count++; }, f => { f.artifacts.artifacts = []; },
    f => { f.artifact.expired = true; }, f => { f.artifact.expires_at = '2026-12-28T10:00:27Z'; },
    f => { f.artifact.name = 'DockAir-0.24.0-macos-arm64-42-3'; }, f => { f.artifact.size_in_bytes = 0; },
    f => { f.artifact.workflow_run.head_sha = 'b'.repeat(40); }, f => { f.artifact.workflow_run.id++; },
    f => { f.artifact.workflow_run.repository_id++; }, f => { f.artifact.id++; },
    f => { f.artifact.digest = 'sha256:' + 'd'.repeat(64); }, f => { f.artifact.created_at = '2026-12-28T12:00:00Z'; },
    f => { f.original.jobs[0].conclusion = 'failure'; }, f => { f.original.jobs[1].conclusion = 'failure'; },
  ];
  for (const change of changes) {
    const f = installerPreview(2);
    change(f);
    expect(() => retryPreview('42', sha, true, f.api, { version: '0.24.0', confirmation: f.confirmation })).toThrow();
    expect(f.posts).toEqual([]);
  }
});

test('attempt-two packaging cannot conceal an earlier build failure', () => {
  const f = installerPreview(2, 2);
  f.original.jobs[1].steps.push({ name: 'Build unsigned installer', conclusion: 'failure' });
  expect(() => retryPreview('42', sha, true, f.api, { version: '0.24.0', confirmation: f.confirmation })).toThrow();
  expect(f.posts).toEqual([]);
});

test('installer apply rechecks the artifact and never repeats an ambiguous request', () => {
  for (const replace of [true, false]) {
    const f = installerPreview();
    let reads = 0;
    expect(() => retryPreview('42', sha, true, (path, method) => {
      if (path.endsWith('/artifacts') && ++reads === 2 && replace) f.artifact.id++;
      const response = f.api(path, method);
      if (method) throw new Error('ambiguous POST');
      return response;
    }, { version: '0.24.0', confirmation: f.confirmation })).toThrow();
    expect(f.posts).toEqual(replace ? [] : ['actions/jobs/23/rerun']);
  }
});

test('a concurrent rerun or an ambiguous POST result never leads to a second request', () => {
  const f = preview();
  expect(() => retryPreview('42', sha, true, (path, method) => {
    if (path === 'git/ref/heads/main') f.run.run_attempt++;
    return f.api(path, method);
  })).toThrow('attempt changed');
  expect(f.posts).toEqual([]);
  f.run.run_attempt = 1;
  expect(() => retryPreview('42', sha, true, (path, method) => {
    const response = f.api(path, method);
    if (method === 'POST') throw new Error('timeout');
    return response;
  })).toThrow('timeout');
  expect(f.posts).toEqual(['actions/jobs/23/rerun']);
});
