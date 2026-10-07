// Build a scoped guest image; never change Apple Container's global default.
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {dirname, join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const root=resolve(dirname(fileURLToPath(import.meta.url)), '..');
const source=join(root,'.build/checkouts/containerization');
const revision='c0185aea5c04fcd4d1cfe9359e0066a380835403';
const git=args=>execFileSync('git',['-C',source,...args],{encoding:'utf8'}).trim();
assert.equal(git(['rev-parse','HEAD']),revision,'Resolve the pinned Containerization 0.42.0 dependency first');
assert.equal(git(['status','--porcelain','--untracked-files=no']),'','Build requires an unchanged upstream checkout');
const patch=readFileSync(join(root,'scripts/patches/containerization-0.42.0-io-backpressure.patch'));
const patchHash=createHash('sha256').update(patch).digest('hex');
const tag='dockair-vminit:0.42.0-io-'+patchHash.slice(0,12);
const context=mkdtempSync(join(root,'.build/dockair-guest-init-'));
mkdirSync(join(context,'source'));
cpSync(source,join(context,'source'),{recursive:true,filter:path=>!['.git','.build','.swiftpm'].includes(path.split('/').at(-1))});
const applied=spawnSync('patch',['-p1','--batch','--forward'],{cwd:join(context,'source'),input:patch,encoding:'utf8'});
assert.equal(applied.status,0,applied.stdout+applied.stderr);
for(const file of ['Dockerfile','package-root.sh'])cpSync(join(root,'scripts/guest-init',file),join(context,file));
writeFileSync(join(context,'build-record.json'),JSON.stringify({revision,patchHash,tag},null,2));
console.log(JSON.stringify({context,tag,revision,patchHash},null,2));
const binary=process.env.DOCKAIR_CONTAINER??'container';
const buildArgs=['build','--tag',tag,'--file',join(context,'Dockerfile')];
const environment={...process.env};
// Apple's CLI recreates the builder even for a NO_COLOR environment change.
// Preserve its resource, SSH and managed environment settings explicitly.
const inspected=spawnSync(binary,['inspect','buildkit'],{encoding:'utf8'});
if(inspected.status===0){
  const [builder]=JSON.parse(inspected.stdout);
  if(builder){
    assert.equal(builder.configuration.image.reference,'ghcr.io/apple/container-builder-shim/builder:0.13.1',
      'Refusing to risk replacing an unfamiliar shared builder');
    const configuration=builder.configuration;
    buildArgs.push('--cpus',String(configuration.resources.cpus),'--memory',String(configuration.resources.memoryInBytes));
    for(const key of ['NO_COLOR','BUILDKIT_COLORS']){
      delete environment[key];
      const value=configuration.initProcess.environment.find(entry=>entry.startsWith(key+'='));
      if(value)environment[key]=value.slice(key.length+1);
    }
    if(configuration.ssh){
      assert.ok(environment.SSH_AUTH_SOCK,'The existing builder requires its SSH agent');
      buildArgs.push('--ssh','default');
    }
  }
}
buildArgs.push(context);
const result=spawnSync(binary,buildArgs,{stdio:'inherit',env:environment});
assert.equal(result.status,0,'Guest image build failed; retained context: '+context);
console.log('\nBuilt '+tag+'\nStart a fresh DockAir gateway with DOCKAIR_INIT_IMAGE='+tag+'. Existing guests retain their current init image.');
