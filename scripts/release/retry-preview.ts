// Run locally: a job that never got a runner cannot retry itself.
import { execFileSync } from 'node:child_process';

const repo = 'fiztoz/dockair';
const unavailable = 'The job was not acquired by Runner of type hosted even after multiple attempts';
type API = (path: string, method?: 'POST') => any;

function requireMatch(condition: boolean, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

export function retryPreview(id: string, sha: string, apply: boolean, api: API) {
  requireMatch(/^[1-9]\d*$/.test(id) && /^[0-9a-f]{40}$/.test(sha), 'Expected a run ID and full commit SHA');
  const path = `actions/runs/${id}`;
  function inspect() {
    const run = api(path);
    requireMatch(String(run.id) === id && run.path === '.github/workflows/release.yml' &&
      run.repository.full_name === repo && run.head_repository.full_name === repo &&
      run.event === 'workflow_dispatch' && run.head_branch === 'main' && run.head_sha === sha &&
      run.status === 'completed' && run.conclusion === 'failure', 'Not a failed unsigned preview for this main commit');
    requireMatch([1, 2].includes(run.run_attempt), 'Three-attempt limit reached or invalid attempt');
    return run.run_attempt;
  }
  const attempt = inspect();
  const { jobs, total_count } = api(`${path}/attempts/${attempt}/jobs`);
  const [job] = jobs.filter((item: any) => item.conclusion !== 'skipped');
  requireMatch(jobs.length === total_count && jobs.every((item: any) => item === job || item.conclusion === 'skipped') &&
    job?.name === 'package' && Number.isSafeInteger(job.id) && job.id > 0 && job.run_attempt === attempt &&
    job.status === 'completed' && job.conclusion === 'cancelled' && job.runner_id === 0 && job.runner_name === '' &&
    Array.isArray(job.steps) && job.steps.length === 0 && Array.isArray(job.labels) && job.labels.length === 1 &&
    ['macos-26', 'xcode-27'].includes(job.labels[0]), 'Not an unassigned, zero-step package job');
  const annotations = api(`check-runs/${job.id}/annotations`);
  const capacity = 'Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.';
  const failures = annotations.filter((a: any) => a.annotation_level === 'failure' && a.message === unavailable);
  const notices = annotations.filter((a: any) => a.annotation_level === 'notice' && a.message === capacity);
  requireMatch(failures.length === 1 && notices.length <= 1 && annotations.length === 1 + notices.length,
    'Missing exact GitHub hosted runner allocation error or unexpected annotations');
  requireMatch(api('git/ref/heads/main').object.sha === sha && inspect() === attempt, 'Branch or attempt changed');
  // Target only the failed job and its dependencies downstream, never a whole run.
  if (apply) api(`actions/jobs/${job.id}/rerun`, 'POST');
  return `${apply ? 'Requested' : 'Dry run: eligible for'} attempt ${attempt + 1}/3 for preview ${id} (${job.labels[0]}, ${sha})`;
}

if (import.meta.main) {
  try {
    const [id, flag, ...extra] = Bun.argv.slice(2);
    requireMatch(!!id && (flag === undefined || flag === '--apply') && !extra.length,
      'Usage: bun scripts/release/retry-preview.ts RUN_ID [--apply]');
    const sha = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    console.log(retryPreview(id, sha, flag === '--apply', (path, method) => {
      const args = ['api', '--hostname', 'github.com', `repos/${repo}/${path}`];
      if (method) args.push('--method', method);
      const result = execFileSync('gh', args, { encoding: 'utf8', timeout: 30000 });
      if (!method) return JSON.parse(result);
    }));
  } catch (error) {
    console.error(error instanceof Error ? error.message : 'Preview check failed');
    process.exitCode = 1;
  }
}
