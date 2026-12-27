import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

type Resource = {
  kind: string;
  metadata: { name: string; namespace?: string };
  spec?: { template?: { spec: { containers: { image: string }[] } } };
};
const namespace = 'dockair-ingress';
const read = (name: string) => {
  const url = new URL(`../../examples/kubernetes/ingress/${name}.yaml`, import.meta.url);
  return Bun.YAML.parse(readFileSync(url, 'utf8')) as Resource[];
};
const controller = read('controller');
const demo = read('demo');

test('the HTTP controller can watch Secrets only in its dedicated namespace', () => {
  const account = { kind: 'ServiceAccount', name: 'traefik', namespace };
  const clusterKinds = new Set(['Namespace', 'IngressClass', 'ClusterRole', 'ClusterRoleBinding']);
  for (const obj of [...controller, ...demo]) {
    if (!clusterKinds.has(obj.kind)) expect(obj.metadata.namespace).toBe(namespace);
    if (obj.kind === 'ClusterRoleBinding' || obj.kind === 'RoleBinding') {
      const ref = obj.kind === 'ClusterRoleBinding' ? 'ClusterRole' : 'Role';
      expect(obj).toMatchObject({ roleRef: { kind: ref }, subjects: [account] });
    }
  }
  const roles = controller.filter(o => o.kind === 'ClusterRole');
  expect(roles).toHaveLength(1);
  expect(roles[0]).toMatchObject({ rules: [
    { apiGroups: ['networking.k8s.io'], resources: ['ingressclasses'], verbs: ['list', 'watch'] },
    { apiGroups: [''], resources: ['nodes'], verbs: ['list', 'watch'] },
  ] });
  const deployment = controller.find(o => o.kind === 'Deployment');
  expect(deployment).toMatchObject({ spec: { template: { spec: {
    serviceAccountName: account.name,
    containers: [{ args: expect.arrayContaining([
      `--providers.kubernetesingress.namespaces=${namespace}`, '--providers.kubernetesingress.ingressclass=dockair-http',
    ]) }],
  } } } });
});

test('the local Ingress opts into its own class and routes to both demo ports', () => {
  const ingressClass = controller.find(o => o.kind === 'IngressClass');
  expect(ingressClass?.metadata).toEqual({ name: 'dockair-http' });
  expect(controller.find(o => o.kind === 'Service')).toMatchObject({ spec: { type: 'LoadBalancer' } });
  const route = (path: string, name: string) => ({
    path, pathType: 'Prefix', backend: { service: { name: 'demo', port: { name } } },
  });
  expect(demo.find(o => o.kind === 'Ingress')).toMatchObject({ spec: {
    ingressClassName: ingressClass?.metadata.name,
    rules: [{ host: 'demo.test', http: { paths: [route('/', 'site'), route('/api', 'api')] } }],
  } });
  expect(demo.find(o => o.kind === 'Service')).toMatchObject({
    metadata: { name: 'demo' }, spec: { ports: [{ name: 'site' }, { name: 'api' }] },
  });
  for (const obj of [...controller, ...demo]) {
    if (obj.kind !== 'Deployment') continue;
    const containers = obj.spec?.template?.spec.containers ?? [];
    expect(containers.length).toBeGreaterThan(0);
    for (const container of containers) expect(container.image).toMatch(/@sha256:[0-9a-f]{64}$/);
  }
});
