// Evaluate the installed tree and all nested copies in the lockfile.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createRequire, builtinModules } = require('node:module');
const { spawnSync } = require('node:child_process');
const fromRoot = createRequire(path.resolve('package.json'));
const manifest = fromRoot('./package.json');
const lock = fromRoot('./package-lock.json').packages;
const [stage] = process.argv.slice(2);
const candidate = stage !== 'baseline';
assert.ok(['baseline', 'locked', 'fresh'].includes(stage));
assert.deepEqual((process.env.BATCH || '').split(',').filter(x => /^A[0-9]+$/.test(x)).sort(), ['A1','A2','A3','A5','A6']);
assert.equal(manifest.engines.vscode, '^1.46.0');
assert.equal(manifest.devDependencies.esbuild, candidate ? '^0.25.12' : '^0.13.8');
for (const option of ['--target=node12','--format=cjs','--external:vscode']) {
    assert.ok(manifest.scripts.bundle.includes(option));
}
const meta = fromRoot('./out/inputs.json');
const externals = new Set(Object.values(meta.outputs).flatMap(o => o.imports.map(i => i.path)));
// Older esbuild versions omit external require calls from outputs[].imports.
for (const match of fs.readFileSync('out/extension.js', 'utf8').matchAll(/\brequire\(["']([^"']+)["']\)/g)) {
    if (!match[1].startsWith('.')) externals.add(match[1]);
}
console.log(stage, Object.keys(meta.inputs).length, 'inputs, externals', [...externals].join(' '));
assert.match(fs.readFileSync('out/extension.js', 'utf8'), /require\(["']vscode["']\)/);
for (const mod of externals) {
    if (mod !== 'vscode' && !builtinModules.includes(mod.replace(/^node:/, ''))) assert.fail('Unexpected external: '+mod);
}
assert.ok(Object.keys(meta.inputs).some(input => input.endsWith('src/commands/convertToUdElement.ts')));
assert.ok(Object.keys(meta.inputs).some(input => input.includes('node_modules/parse5/')));

const copyPaths = name => Object.keys(lock).filter(k => k.endsWith('node_modules/' + name));
function absent(name) {
    assert.deepEqual(copyPaths(name), [], name + ' in lockfile');
    assert.ok(!Object.hasOwn(manifest.dependencies, name), name + ' in manifest');
    assert.ok(!fs.existsSync('node_modules/' + name), name + ' installed');
}
function checkInputs(names) {
    for (const name of names) {
        assert.ok(!Object.keys(meta.inputs).some(k => k.includes('node_modules/' + name + '/')), name + ' bundled');
        assert.ok(!externals.has(name), name + ' external');
    }
}
// Validate the original graph against controls and the fork-only removals on both install paths.
const retained = {'extract-zip':'^2.0.1','node-fetch':'2.6.1', moment:'^2.28.0', uuid:'^3.3.2', cheerio:'1.0.0-rc.2'};
if (candidate) {
    const retired = [...Object.keys(retained), 'lodash','debug','ms','css-select','css-what','nth-check','domutils','htmlparser2'];
    for (const name of retired) absent(name);
    checkInputs(retired);
    assert.equal(manifest.dependencies.parse5, '3.0.3');
    assert.equal(fromRoot('parse5/package.json').version, '3.0.3');
    console.log('Verified A1 and A5 removals in locked or fresh installation and input graph');
} else {
for (const [name, range] of Object.entries(retained)) {
    assert.equal(manifest.dependencies[name], range);
    assert.ok(copyPaths(name).length, name + ' missing from lock');
}
assert.ok(!Object.hasOwn(manifest.dependencies, 'parse5'), 'A5 unexpectedly present');
checkInputs(['extract-zip','node-fetch','moment','uuid']);
assert.ok(Object.keys(meta.inputs).some(input => input.includes('node_modules/cheerio/')));
}
const removed = ['axios','follow-redirects','json-rpc2','websocket-driver','websocket-extensions','faye-websocket',
    'http-parser-js','jsonparse','es5class','better-curry','object-assign'];
if (candidate) {
    for (const name of removed) absent(name);
    console.log('Both deleted chains absent in manifest, lock, installed tree, inputs and imports');
} else {
    assert.ok(manifest.dependencies.axios && manifest.dependencies['json-rpc2']);
    for (const name of ['axios','follow-redirects','json-rpc2','websocket-driver']) assert.ok(copyPaths(name).length);
}
checkInputs(removed);
const fromClient = createRequire(fromRoot.resolve('vscode-languageclient/package.json'));
const fromLint = createRequire(fromRoot.resolve('tslint/package.json'));
const semver = fromClient('semver');
assert.ok(semver.satisfies('1.46.3', '^1.46.0'));
assert.ok(!semver.satisfies('2.0.0', '^1.46.0'));
assert.ok(fromLint('semver').satisfies('5.7.3', '^5.3.0'));
function resolved(name, minimum, expectedMajor) {
    const versions = copyPaths(name).map(key => {
        const pkg = fromRoot('./' + key + '/package.json');
        assert.equal(pkg.version, lock[key].version);
        if (minimum) assert.ok(semver.gte(pkg.version, minimum), name + ' below ' + minimum);
        if (expectedMajor) assert.equal(semver.major(pkg.version), expectedMajor);
        return pkg.version;
    });
    assert.ok(versions.length, name + ' missing');
    console.log(name, versions.join(', '));
    return versions;
}
for (const [name, floor] of Object.entries({'js-yaml':'3.15.3', minimatch:'3.1.5','brace-expansion':'1.1.22'})) {
    const installed = resolved(name, candidate ? floor : null);
    if (stage === 'locked') assert.deepEqual(installed, [floor], name + ' pin');
}
const fromGlob = createRequire(fromLint.resolve('glob/package.json'));
assert.equal(fromGlob.resolve('minimatch'), fromLint.resolve('minimatch'));
const client = fromClient('semver/package.json').version;
const lint = fromLint('semver/package.json').version;
console.log('client semver', client, 'TSLint semver', lint);
assert.equal(semver.major(client), 6);
assert.equal(semver.major(lint), 5);
for (const v of resolved('semver')) {
    if (candidate) assert.ok(semver.satisfies(v, '^5.7.3 || ^6.3.2 || ^7.8.6'));
}
if (!candidate) resolved('lodash', null, 4);
const esbuild = resolved('esbuild', candidate ? '0.25.12' : null);
if (stage === 'locked') {
    assert.deepEqual([lint, client], ['5.7.3','6.3.2']);
    assert.equal(Object.keys(lock).length, 83);
    assert.equal(lock["node_modules/diff"].version, "4.0.4");
    assert.deepEqual(esbuild, ['0.25.12']);
}
if (candidate) assert.ok(semver.satisfies(process.version, fromRoot('esbuild/package.json').engines.node));
if (!candidate) for (const [parent,child] of [['cheerio','lodash'],['extract-zip','debug'],['debug','ms'],['cheerio','css-select'],
    ['css-select','css-what'],['css-select','nth-check']]) {
    const fromParent = createRequire(fromRoot.resolve(parent + '/package.json'));
    const version = fromParent(child + '/package.json').version;
    assert.ok(semver.satisfies(version,fromRoot(parent + '/package.json').dependencies[child]), parent + ' -> ' + child);
    console.log('retained', parent, '->', child, version);
}
resolved('parse5', '3.0.3', 3);
const fixture = 'out/tslint-fixture.ts';
fs.writeFileSync(fixture, 'const answer: number = 42\n');
const cli = fromRoot.resolve('tslint/bin/tslint');
const result = spawnSync(process.execPath, [cli,'-c','tslint.json','-t','json',fixture], {encoding:'utf8'});
if (result.stderr) console.log(result.stderr);
assert.equal(result.status, 0);
const diagnostics = JSON.parse(result.stdout).map(x => [x.ruleName,x.ruleSeverity,x.failure]);
console.log('TSLint', diagnostics);
assert.deepEqual(diagnostics, [['semicolon','WARNING','Missing semicolon']]);
console.log('Dependency checks passed:', process.env.BATCH, stage);

// Traverse actual nested installations separately from the npm lock and bundle manifest.
const found=[];
function inspect(folder) {
    for (const entry of fs.readdirSync(folder, { withFileTypes:true })) {
        if (!entry.isDirectory() || entry.name.startsWith('.')) continue;
        const location=path.join(folder,entry.name);
        if (entry.name.startsWith('@')) { inspect(location); continue; }
        const pkg=JSON.parse(fs.readFileSync(path.join(location,'package.json'),'utf8'));
        found.push([pkg.name,pkg.version,location]);
        const nested=path.join(location,'node_modules');
        if (fs.existsSync(nested)) inspect(nested);
    }
}
inspect('node_modules');
assert.ok(found.some(([n])=>n==='parse5'));
const domutils=found.filter(([n])=>n==='domutils');
const bundled=Object.keys(meta.inputs).filter(k=>k.includes('node_modules/domutils/'));
if (candidate) {
    for (const retired of ['domutils','css-select','cheerio','htmlparser2']) {
        assert.equal(found.filter(([n])=>n===retired).length,0,retired+' in installed modules');
        assert.ok(!Object.values(lock).some(p=>p.dependencies?.[retired]),retired+' in locked dependencies');
        assert.ok(![...externals].some(n=>n===retired || n.startsWith(retired+'/')));
    }
    assert.equal(bundled.length,0);
} else {
    assert.equal(domutils.length,1);
    assert.equal(domutils[0][1],'1.5.1');
    assert.ok(bundled.length>0);
}
const details={stage,found,bundled,domutils,inputs:Object.keys(meta.inputs),externals:[...externals]};
fs.writeFileSync(path.join(process.env.REPORTS,stage+'-graph.json'),JSON.stringify(details,null,2));
console.log(stage,'installed',found.length,'domutils copies',domutils.length,'module inputs',bundled.length);
