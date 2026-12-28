const assert = require('assert').strict;
const path = require('path');
const mode = process.argv[2];
assert(['original', 'candidate'].includes(mode));
const fixed = mode === 'candidate';
const tick = () => new Promise(resolve => setImmediate(resolve));
const events = [];
const requests = [];
const errors = [];
const commands = new Map();
let enabled = false;
let modules = [];
let lookup;
const repo = (Name, ...versions) => ({
    Name, FromRepository: true,
    Versions: versions.map(Version => ({Version, ModuleBase: 'fixture/' + Name + '/' + Version}))
});
global.mockHost = {
    TreeItem: class { constructor(label, state) { this.label = label; this.collapsibleState = state; } },
    ThemeIcon: class {},
    TreeItemCollapsibleState: {None:0, Collapsed:1},
    EventEmitter: class { fire(node) { events.push(node); } },
    window: {setStatusBarMessage() {}},
    commands: {registerCommand(id, action) { commands.set(id, action); return {dispose() {}}; }},
    workspace: {getConfiguration(section) {
        assert.equal(section, 'poshProTools');
        return {get: (key, fallback) => key === 'checkForModuleUpdates' ? enabled : fallback};
    }}
};
global.mockContainer = {
    Log() {},
    PowerShellService: {
        GetModules: async () => modules,
        FindModuleVersion: async name => { requests.push(name); return lookup(name); }
    }
};
const {ModuleViewProvider} = require(path.resolve('out/probe/module-view.js'));
const unhandled = err => errors.push(err.message);
process.on('unhandledRejection', unhandled);
function provider() {
    events.length = requests.length = 0;
    modules = [repo('Sample', '1.9.0')];
    lookup = () => '1.10.0';
    return new ModuleViewProvider();
}
function size(p) {
    return Array.isArray(p.highestVersion) ? p.highestVersion.length : p.highestVersion.size;
}
async function read(p) {
    const rows = await p.getChildren();
    assert.equal(rows.length, modules.length);
    await tick();
    return rows;
}
function check(p, row, expected) {
    const view = p.getTreeItem(row);
    assert.equal(view.description, expected ? '(Update Available - ' + expected + ')' : '');
    assert.equal(view.contextValue, expected ? 'update' : undefined);
}
async function main() {
    console.log('Checking', mode, process.version);
    let p = provider();
    await read(p);
    assert.equal(requests.length, 0);
    enabled = true;
    modules = [{...repo('Local', '1.0'), FromRepository:false}];
    await read(p);
    assert.equal(requests.length, 0);

    p = provider();
    const [first] = await read(p);
    check(p, first, '1.10.0');
    assert.equal((await p.getChildren(first)).length, 1);
    assert.equal(requests.length, 1);
    for (let i=1; i<10; ++i) check(p, (await read(p))[0], '1.10.0');
    console.log('Ten sequential root reads, requests', requests.length, 'retained', size(p));
    assert.equal(requests.length, fixed ? 1 : 10);
    assert.equal(size(p), fixed ? 1 : 10);
    modules = [repo('sample', '1.9.0', '1.10.0'), repo('Other', '1.9.0')];
    const [same, other] = await read(p);
    check(p, same, null);
    check(p, other, '1.10.0');
    assert.equal(requests.filter(n => n === 'Other').length, 1);
    assert.equal(requests.filter(n => n === 'sample').length, fixed ? 0 : 1);

    p = provider();
    let row = (await read(p))[0];
    p.refresh(row);
    check(p, (await read(p))[0], '1.10.0');
    assert.equal(requests.length, fixed ? 1 : 2);
    for (let i=0; i<10; ++i) {
        const next = '2.' + i + '.0';
        lookup = () => next;
        commands.get('moduleView.refresh')();
        assert.equal(events[events.length - 1], undefined);
        row = (await read(p))[0];
        check(p, row, next);
    }
    console.log('Ten explicit refreshes retrieved ten new versions. Retained', size(p));
    assert.equal(size(p), fixed ? 1 : 12);

    p = provider();
    const pending = [];
    lookup = () => new Promise(resolve => pending.push(resolve));
    const [a,b] = await Promise.all([read(p), read(p)]);
    console.log('Concurrent root requests', requests.length);
    assert.equal(requests.length, fixed ? 1 : 2);
    for (const resolve of pending) resolve('2.0.0');
    await tick();
    check(p, a[0], '2.0.0');
    check(p, b[0], '2.0.0');

    p = provider();
    let finish;
    lookup = () => new Promise(resolve => { finish = resolve; });
    const [old] = await read(p);
    p.refresh();
    lookup = () => '3.0.0';
    const [current] = await read(p);
    check(p, current, '3.0.0');
    finish('2.0.0');
    await tick();
    console.log('Superseded row updated', events.includes(old));
    assert.equal(events.includes(old), !fixed);
    check(p, (await read(p))[0], '3.0.0');
    assert.equal(requests.length, fixed ? 2 : 3);

    if (fixed) {
        for (const failure of [null, new Error('stale lookup failed')]) {
            p = provider();
            lookup = () => new Promise((resolve, reject) => {
                finish = () => failure ? reject(failure) : resolve(null);
            });
            const [stale] = await read(p);
            commands.get('moduleView.refresh')();
            lookup = () => '4.0.0';
            check(p, (await read(p))[0], '4.0.0');
            finish();
            await tick();
            lookup = () => '9.0.0';
            check(p, (await read(p))[0], '4.0.0');
            assert.equal(requests.length, 2);
            assert.equal(size(p), 1);
            assert.equal(events.includes(stale), false);
        }
        console.log('Superseded null and rejected lookups left the replacement intact.');

        p = provider();
        modules = [repo('Sample', '1.10.0')];
        check(p, (await read(p))[0], null);
        modules = [repo('SAMPLE', '1.0.0')];
        check(p, (await read(p))[0], '1.10.0');
        assert.equal(requests.length, 1);
        console.log('Reused equal version result, recalculated update for different installed versions.');
    }

    const invalid = [null, undefined, '', ' ', new Error('lookup failed')];
    if (fixed) invalid.push({}, 42);
    for (const bad of invalid) {
        p = provider();
        lookup = () => { if (bad instanceof Error) throw bad; return bad; };
        check(p, (await read(p))[0], null);
        if (fixed) assert.equal(size(p), 0);
        lookup = () => '2.0.0';
        check(p, (await read(p))[0], '2.0.0');
        assert.equal(requests.length, 2);
    }
    console.log('Unhandled rejections', errors.length);
    assert.deepEqual(errors, fixed ? [] : ['lookup failed']);
    console.log('Update checks, disabled setting, local modules, children, names, multiple installed versions, invalidation and retries verified.');
}
main().catch(err => { console.error(err); process.exitCode = 1; }).finally(() => {
    process.removeListener('unhandledRejection', unhandled);
});
