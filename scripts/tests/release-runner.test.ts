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
    expect(job['runs-on']).toBe("${{ vars.DOCKAIR_BUILD_RUNNER == 'xcode-27' && 'xcode-27' || 'macos-26' }}");
    expect(job.env.DEVELOPER_DIR).toBe("${{ vars.DOCKAIR_BUILD_RUNNER == 'xcode-27' && '/Applications/Xcode_27.2.app/Contents/Developer' || '/Applications/Xcode_26.4.1.app/Contents/Developer' }}");
    expect(job.env.MACOSX_DEPLOYMENT_TARGET).toBe('26.0');
  }
});

test('release still gates drafts on the separate macOS 26 installer test and a tag', () => {
  const jobs = workflow('release').jobs;
  expect(jobs.verify_macos_26.needs).toBe('package');
  expect(jobs.verify_macos_26.uses).toBe('./.github/workflows/verify-installer.yml');
  expect(workflow('verify-installer').jobs.verify['runs-on']).toBe('macos-26');
  expect(jobs.draft.needs).toEqual(['package', 'verify_macos_26']);
  expect(jobs.draft.if).toBe("github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')");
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
    id: 23, name: 'package', labels: ['macos-26'], status: 'completed', run_attempt: attempt,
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
    if (attempt === 2) job.labels = ['xcode-27'];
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
