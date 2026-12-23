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
const targets = (process.env.BATCH || '').split(',');
const check = id => stage !== 'baseline' && targets.includes(id);
assert.ok(['baseline', 'locked', 'fresh'].includes(stage));
const meta = fromRoot('./out/inputs.json');
const externals = new Set(Object.values(meta.outputs).flatMap(o => o.imports.map(i => i.path)));
// Older esbuild versions omit external require calls from outputs[].imports.
for (const match of fs.readFileSync('out/extension.js', 'utf8').matchAll(/\brequire\(["']([^"']+)["']\)/g)) {
    if (!match[1].startsWith('.')) externals.add(match[1]);
}
console.log(stage, Object.keys(meta.inputs).length, 'inputs, externals', [...externals].join(' '));
assert.match(fs.readFileSync('out/extension.js', 'utf8'), /require\(["']vscode["']\)/);
for (const mod of externals) {
    if (mod !== 'vscode' && !builtinModules.includes(mod.replace(/^node:/, ''))) console.log('Review external:', mod);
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
const unused = ['extract-zip','node-fetch','moment','uuid'];
checkInputs(unused);
if (check('A1')) {
    for (const n of unused) absent(n);
    console.log('No unused direct dependency remains');
} else {
    for (const n of unused) assert.ok(manifest.dependencies[n]);
}
if (check('A5')) {
    const removed = ['cheerio','css-select','nth-check','css-what'];
    for (const n of removed) absent(n);
    checkInputs(removed);
}
if (check('combined')) {
    const removed = ['axios','follow-redirects','json-rpc2','websocket-driver','debug','ms','lodash'];
    for (const name of removed) absent(name);
    checkInputs(removed);
}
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
for (const [name, floor] of Object.entries({'js-yaml':'3.15.2', minimatch:'3.1.3','brace-expansion':'1.1.21'})) {
    resolved(name, check('A2') ? floor : null);
}
const fromGlob = createRequire(fromLint.resolve('glob/package.json'));
assert.equal(fromGlob.resolve('minimatch'), fromLint.resolve('minimatch'));
const client = fromClient('semver/package.json').version;
const lint = fromLint('semver/package.json').version;
console.log('client semver', client, 'TSLint semver', lint);
assert.equal(semver.major(client), 6);
assert.equal(semver.major(lint), 5);
for (const v of resolved('semver')) {
    if (check('A3')) assert.ok(semver.satisfies(v, '^5.7.3 || ^6.3.2 || ^7.8.6'));
}
if (!check('combined')) resolved('lodash', check('A4') ? '4.18.0' : null, 4);
resolved('esbuild', check('A6') ? '0.25.0' : null);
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
