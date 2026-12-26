import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

const read = (name: string) => readFileSync(new URL(`../../examples/kubernetes/${name}`, import.meta.url), 'utf8');
const objects = Bun.YAML.parse(read('dynamic/provisioner.yaml')) as { kind: string }[];
function resource<T>(kind: string): T {
  const matches = objects.filter(o => o.kind === kind);
  expect(matches).toHaveLength(1);
  return matches[0] as T;
}
const config = resource<{ data: Record<string, string> }>('ConfigMap').data;
type Controller = { serviceAccountName: string; containers: { args: string[]; image: string }[] };
const controller = resource<{ spec: { template: { spec: Controller } } }>('Deployment').spec.template.spec;

test('dynamic storage is opt-in, waits for a consumer and supplies no prebound PV', () => {
  const sc = resource<{
    metadata: { name: string; annotations?: Record<string, string> };
    provisioner: string; volumeBindingMode: string; reclaimPolicy: string;
  }>('StorageClass');
  expect(sc.metadata.name).toBe('dockair-local');
  for (const key of ['storageclass.kubernetes.io', 'storageclass.beta.kubernetes.io']) {
    expect(sc.metadata.annotations?.[`${key}/is-default-class`]).not.toBe('true');
  }
  expect(sc.volumeBindingMode).toBe('WaitForFirstConsumer');
  expect(sc.reclaimPolicy).toBe('Delete');
  expect(objects.some(o => o.kind === 'PersistentVolume' || o.kind === 'PersistentVolumeClaim')).toBe(false);
  const claim = Bun.YAML.parse(read('dynamic/claim.yaml')) as {
    kind: string; metadata: { name: string }; spec: { storageClassName: string; volumeName?: string };
  };
  expect(claim.kind).toBe('PersistentVolumeClaim');
  expect(claim.spec.storageClassName).toBe(sc.metadata.name);
  expect(claim.spec.volumeName).toBeUndefined();
  expect(Bun.YAML.parse(read('client.yaml'))).toMatchObject({
    spec: { volumes: [{ persistentVolumeClaim: { claimName: claim.metadata.name } }] },
  });
  expect(controller.containers[0].args).toContain(`--provisioner-name=${sc.provisioner}`);
});

test('the controller and tokenless helper are pinned and pod creation is namespace scoped', () => {
  const pod = Bun.YAML.parse(config['helperPod.yaml']) as { spec: { containers: { image: string }[] } };
  for (const image of [controller.containers[0].image, pod.spec.containers[0].image]) {
    expect(image).toMatch(/@sha256:[0-9a-f]{64}$/);
  }
  expect(controller.containers[0].args).toContain('--service-account-name=helper');
  expect(objects.filter(o => o.kind === 'ServiceAccount')).toContainEqual({
    apiVersion: 'v1', kind: 'ServiceAccount', metadata: { name: 'helper', namespace: 'dockair-storage' },
    automountServiceAccountToken: false,
  });
  const subjects = [{ kind: 'ServiceAccount', name: controller.serviceAccountName, namespace: 'dockair-storage' }];
  expect(resource('RoleBinding')).toMatchObject({ metadata: { namespace: 'dockair-storage' }, subjects });
  expect(resource('ClusterRoleBinding')).toMatchObject({ subjects });
  for (const rule of resource<{ rules: { resources: string[] }[] }>('ClusterRole').rules) {
    expect(rule.resources).not.toContain('pods');
    expect(rule.resources).not.toContain('*');
  }
});

test('the provisioner teardown refuses the root, unrelated paths and nested directories', () => {
  const root = JSON.parse(config['config.json']).nodePathMap[0].paths[0];
  expect(root).toBe('/var/lib/dockair/dynamic');
  // Never run a real deletion. Only shell builtins and the recording function are available.
  const script = `rm() { printf '%s\\n' "$@"; }\n${config.teardown}`;
  const run = (dir: string) => Bun.spawnSync(['/bin/sh', '-c', script], {
    env: { PATH: '/dev/null', VOL_DIR: dir }, stdout: 'pipe', stderr: 'pipe',
  });
  const volume = `${root}/pvc-123_default_sample`;
  const accepted = run(volume);
  expect(accepted.exitCode).toBe(0);
  expect(accepted.stdout.toString()).toBe(`-rf\n--\n${volume}\n`);
  const rejected = ['', '/', root, `${root}/..`, `${root}/unrelated`,
    `${volume}/pvc-456_default_test`, `${root}-other/pvc-123_default_sample`];
  for (const path of rejected) {
    const result = run(path);
    expect(result.exitCode).not.toBe(0);
    expect(result.stdout.length).toBe(0);
  }
});
