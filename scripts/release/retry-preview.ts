// Run locally: a job that never got a runner cannot retry itself.
import { execFileSync } from 'node:child_process';

const repo = 'fiztoz/dockair';
const unavailable = 'The job was not acquired by Runner of type hosted even after multiple attempts';
const installerCall = 'Test release downloads on macOS 26';
const installerName = `${installerCall} / ${installerCall}`;
const uploadName = 'Run actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02';
type API = (path: string, method?: 'POST') => any;
type Installer = { version: string; confirmation?: string };

function requireMatch(condition: boolean, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

function allocationFailure(api: API, job: any, attempt: number, installer: boolean) {
  const labels = installer ? ['macos-26'] : ['macos-26', 'xcode-27'];
  requireMatch(job?.name === (installer ? installerName : 'package') && Number.isSafeInteger(job.id) && job.id > 0 &&
    job.run_attempt === attempt && job.status === 'completed' && job.conclusion === 'cancelled' &&
    job.runner_id === 0 && job.runner_name === '' && Array.isArray(job.steps) && job.steps.length === 0 &&
    Array.isArray(job.labels) && job.labels.length === 1 && labels.includes(job.labels[0]),
    'Not an unassigned, zero-step allocation failure for the requested job');
  const annotations = api(`check-runs/${job.id}/annotations`);
  const capacity = 'Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.';
  const failures = annotations.filter((a: any) => a.annotation_level === 'failure' && a.message === unavailable);
  const notices = annotations.filter((a: any) => a.annotation_level === 'notice' && a.message === capacity);
  requireMatch(failures.length === 1 && notices.length <= 1 && annotations.length === 1 + notices.length,
    'Missing exact GitHub hosted runner allocation error or unexpected annotations');
}

function unsignedUpload(pkg: any) {
  requireMatch(pkg?.status === 'completed' && pkg.conclusion === 'success' && pkg.runner_id > 0 &&
    pkg.labels?.length === 1 && pkg.labels[0] === 'xcode-27' && Array.isArray(pkg.steps),
    'Expected successful hosted packaging');
  function step(name: string, conclusion: string) {
    const matches = pkg.steps.filter((s: any) => s.name === name);
    requireMatch(matches.length === 1 && matches[0].conclusion === conclusion, `Unexpected step: ${name}`);
    return matches[0];
  }
  step('Stage signing input', 'skipped');
  step('Transfer signing input', 'skipped');
  step('Build unsigned installer', 'success');
  step('Verify installer and per-user archive', 'success');
  return step(uploadName, 'success');
}

export function retryPreview(id: string, sha: string, apply: boolean, api: API, installer?: Installer) {
  requireMatch(/^[1-9]\d*$/.test(id) && /^[0-9a-f]{40}$/.test(sha), 'Expected a run ID and full commit SHA');
  const path = `actions/runs/${id}`;
  function inspect() {
    const run = api(path);
    requireMatch(String(run.id) === id && run.path === '.github/workflows/release.yml' &&
      run.repository.full_name === repo && run.head_repository.full_name === repo &&
      run.event === 'workflow_dispatch' && run.head_branch === 'main' && run.head_sha === sha &&
      run.status === 'completed' && run.conclusion === 'failure', 'Not a failed unsigned preview for this main commit');
    requireMatch([1, 2].includes(run.run_attempt), 'Three-attempt limit reached or invalid attempt');
    return run;
  }
  const run = inspect();
  const attempt = run.run_attempt;
  function jobsFor(n: number): any[] {
    const { jobs, total_count } = api(`${path}/attempts/${n}/jobs`);
    requireMatch(Array.isArray(jobs) && jobs.length === total_count, 'Incomplete job listing');
    return jobs;
  }
  function installerJobs(n: number, skipped = false) {
    const jobs = jobsFor(n);
    const sign = jobs.find(j => j.name === 'sign');
    requireMatch(jobs.length === 4 && new Set(jobs.map(j => j.id)).size === 4 &&
      sign?.conclusion === 'skipped' && sign.runner_id === 0 && !sign.runner_name &&
      Array.isArray(sign.steps) && sign.steps.length === 0 &&
      jobs.every(j => j.run_id === run.id && j.run_attempt === n && j.head_sha === sha && j.status === 'completed') &&
      jobs.some(j => j.name === 'draft' && j.conclusion === 'skipped'), 'Unexpected preview jobs');
    const pkg = jobs.find(j => j.name === 'package');
    const verifier = jobs.find(j => j.name === (skipped ? installerCall : installerName));
    requireMatch(!!pkg && !!verifier, 'Expected package and installer jobs');
    return { pkg, verifier };
  }
  function artifactFor(version: string, upload: any) {
    const listing = api(`${path}/artifacts`);
    requireMatch(listing.total_count === 1 && listing.artifacts?.length === 1, 'Expected one original upload');
    const artifact = listing.artifacts[0];
    const source = artifact.workflow_run;
    const created = Date.parse(artifact.created_at);
    requireMatch(Number.isSafeInteger(artifact.id) && artifact.id > 0 && artifact.size_in_bytes > 0 &&
      /^sha256:[0-9a-f]{64}$/.test(artifact.digest) && artifact.expired === false &&
      Date.parse(artifact.expires_at) > Date.now() && created >= Date.parse(upload.started_at) &&
      created <= Date.parse(upload.completed_at) && source?.id === run.id && source.head_branch === 'main' &&
      source.head_sha === sha && Number.isSafeInteger(run.repository.id) && run.repository.id === run.head_repository.id &&
      source.repository_id === run.repository.id && source.head_repository_id === run.repository.id,
      'Missing, expired or mismatched preview artifact');
    const prefix = `DockAir-${version}-macos-arm64-${id}-`;
    const built = [1, 2].find(n => n <= attempt && artifact.name === prefix + n);
    requireMatch(/^\d+\.\d+\.\d+$/.test(version) && built !== undefined, 'Unexpected package version or attempt');
    return { built, artifact };
  }

  let job;
  let detail = '';
  if (installer) {
    const { pkg, verifier } = installerJobs(attempt);
    job = verifier;
    allocationFailure(api, job, attempt, true);
    const upload = unsignedUpload(pkg);
    const { artifact, built } = artifactFor(installer.version, upload);
    if (attempt === 2) {
      // GitHub gives carried jobs new IDs. Match the original upload, not the current job ID.
      const previous = installerJobs(1, built === 2);
      if (built === 1) {
        const original = unsignedUpload(previous.pkg);
        requireMatch(original.started_at === upload.started_at && original.completed_at === upload.completed_at,
          'Original package upload changed');
        allocationFailure(api, previous.verifier, 1, true);
      } else {
        requireMatch(previous.verifier.conclusion === 'skipped', 'Installer ran before packaging');
        allocationFailure(api, previous.pkg, 1, false);
      }
    }
    const confirmation = `${job.id}:${artifact.id}:${artifact.digest}`;
    detail = `\nInstaller only: ${artifact.name}\nConfirmation: ${confirmation}`;
    if (apply) {
      requireMatch(installer.confirmation === confirmation, 'Supply the exact confirmation from the installer dry run');
      const latest = artifactFor(installer.version, upload);
      requireMatch(latest.built === built && `${job.id}:${latest.artifact.id}:${latest.artifact.digest}` === confirmation,
        'Artifact changed before retry');
    }
  } else {
    const active = jobsFor(attempt).filter(item => item.conclusion !== 'skipped');
    requireMatch(active.length === 1, 'Expected only a failed package job');
    job = active[0];
    allocationFailure(api, job, attempt, false);
  }
  requireMatch(api('git/ref/heads/main').object.sha === sha && inspect().run_attempt === attempt, 'Branch or attempt changed');
  // Never retry a POST, even if the response is lost.
  if (apply) api(`actions/jobs/${job.id}/rerun`, 'POST');
  return `${apply ? 'Requested' : 'Dry run: eligible for'} attempt ${attempt + 1}/3 for preview ${id} (${job.labels[0]}, ${sha})${detail}`;
}

if (import.meta.main) {
  try {
    const [id, ...args] = Bun.argv.slice(2);
    const installer = args[0] === '--installer';
    if (installer) args.shift();
    const apply = args[0] === '--apply';
    requireMatch(!!id && (args.length === 0 || (apply && args.length === (installer ? 2 : 1))),
      'Usage: bun scripts/release/retry-preview.ts RUN_ID [--apply] | RUN_ID --installer [--apply CONFIRMATION]');
    const git = (...args: string[]) => execFileSync('git', args, { encoding: 'utf8' }).trim();
    const sha = git('rev-parse', 'HEAD');
    const version = installer ? git('show', `${sha}:Sources/DockAirCore/Version.swift`)
      .match(/^public let dockAirVersion = "(\d+\.\d+\.\d+)"$/m)?.[1] ?? '' : '';
    console.log(retryPreview(id, sha, apply, (path, method) => {
      const args = ['api', '--hostname', 'github.com', `repos/${repo}/${path}`];
      if (method) args.push('--method', method);
      const result = execFileSync('gh', args, { encoding: 'utf8', timeout: 30000 });
      if (!method) return JSON.parse(result);
    }, installer ? { version, confirmation: args[1] } : undefined));
  } catch (error) {
    console.error(error instanceof Error ? error.message : 'Preview check failed');
    process.exitCode = 1;
  }
}
