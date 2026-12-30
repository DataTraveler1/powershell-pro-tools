// Node 12+ fixture for the emitted command, real settings loader and mock VS Code boundary.
const assert = require('assert').strict;
const Module = require('module');
const path = require('path');
const entry = path.resolve('out/rapid/services/rapidsense.js');
const commandId = 'poshProTools.toggleRapidSense';
const active = '$(rocket) RapidSense (fallback)';
const idle = 'IntelliSense';
assert.equal(process.argv[2], 'candidate');

async function exercise(visible) {
    const calls = [], warnings = [];
    const callback = {};
    const status = { shows: 0, show() { this.shows++; } };
    const disposable = { dispose() {} };
    let ignored = 'alpha', initialized = false, created = 0, registrations = 0;
    const service = {
        processId: 1234,
        onDidChangeConnection(fn) { callback.connection = fn; return disposable; },
        async InitializeRapidSense(options) {
            assert.equal(options.ignoredPaths, ignored);
            calls.push('rapid:' + ignored);
        },
        async RefreshCompletionCache() { calls.push('cache'); },
        async Complete(trigger, text, position) {
            assert.deepEqual([trigger, text, position], ['$', '$', 1]);
            return [{ InsertText: '$Example', CompletionKind: 5 }];
        }
    };
    const host = {
        StatusBarAlignment: { Right: 2 },
        ProgressLocation: { Notification: 15 },
        CompletionItem: class { constructor(label, kind) { this.label = label; this.kind = kind; } },
        commands: { registerCommand(id, fn) {
            assert.equal(id, commandId);
            callback.toggle = fn;
            return disposable;
        } },
        languages: { registerCompletionItemProvider(language, provider, ...triggers) {
            assert.equal(language, '*');
            assert.ok(triggers.includes('$'));
            callback.provider = provider;
            assert.equal(++registrations, 1);
            return { dispose() {assert.equal(--registrations, 0);} };
        } },
        debug: { onDidTerminateDebugSession(fn) { callback.debug = fn; return disposable; } },
        workspace: {
            getConfiguration(section) {
                assert.equal(section, 'poshProTools');
                return { get(key, fallback) {
                    if (key === 'statusBar.rapidSenseVisibility') return visible;
                    if (key === 'ignoredPaths') return ignored;
                    return fallback;
                } };
            },
            onDidChangeConfiguration(fn) { callback.change = fn; return disposable; }
        },
        window: {
            activeTextEditor: { document: { languageId: 'powershell' } },
            onDidChangeActiveTextEditor(fn) {callback.editor = fn;return disposable;},
            createStatusBarItem() { created++; return status; },
            withProgress(options, worker) { return worker(); },
            showWarningMessage(message) { warnings.push(message); }
        }
    };
    const load = Module._load;
    Module._load = function(id, parent, main) {
        if (id === 'vscode') return host;
        if (id === '../container') return { Container: { Log() {}, IsInitialized: () => initialized, PowerShellService: service } };
        return load.call(this, id, parent, main);
    };
    let RapidSenseCommand;
    try {
        for (const file of [entry, path.resolve('out/rapid/settings.js')]) delete require.cache[require.resolve(file)];
        RapidSenseCommand = require(entry).RapidSenseCommand;
    } finally { Module._load = load; }

    function checkText(text) {
        assert.equal(created, visible ? 1 : 0);
        assert.equal(status.shows, created);
        assert.equal(registrations, text === active ? 1 : 0);
        if (visible) {
            assert.equal(status.command, commandId);
            assert.equal(status.text, text);
        }
    }
    const feature = new RapidSenseCommand();
    async function complete(languageId = 'powershell') {
        const items = await feature.provideCompletionItems(
            { languageId, lineAt: () => ({text: '$'}) }, {line: 0, character: 1}, {}, { triggerCharacter: '$' });
        return items.map(item => [item.label, item.kind]);
    }
    const changed = { affectsConfiguration: key => key === 'poshProTools' };
    feature.register({subscriptions: []});
    checkText(idle);
    await callback.toggle();
    initialized = true;
    await callback.change(changed);
    assert.deepEqual(calls, []);
    assert.deepEqual(await complete(), []);

    await callback.toggle();
    checkText(active);
    assert.equal(callback.provider, feature);
    assert.deepEqual(await complete(), [['$Example', 5]]);
    assert.deepEqual(await complete('javascript'), []);
    host.window.activeTextEditor.document.languageId = 'javascript';
    callback.editor();
    assert.equal(registrations,0);
    host.window.activeTextEditor.document.languageId = 'powershell';
    callback.editor();
    checkText(active);
    await callback.change({ affectsConfiguration: () => false });
    assert.deepEqual(calls, ['rapid:alpha']);
    ignored = 'beta';
    await callback.change(changed);
    ignored = 'gamma';
    await callback.change(changed);
    checkText(active);
    await callback.debug();
    const expected = ['rapid:alpha','rapid:beta','rapid:gamma','cache'];
    assert.deepEqual(calls, expected);
    await callback.toggle();
    checkText(idle);
    assert.deepEqual(await complete(), []);
    await callback.change(changed);
    await callback.debug();
    assert.deepEqual(calls, expected);
    await callback.toggle();
    checkText(active);
    await callback.toggle();
    checkText(idle);
    assert.deepEqual(calls, expected.concat('rapid:gamma'));

    await callback.toggle();
    const pending = complete();
    callback.connection(false);
    checkText(idle);
    assert.deepEqual(await pending, []);
    await callback.connection(true);
    checkText(active);
    service.Complete = async () => null;
    assert.deepEqual(await complete(), []);
    service.Complete = async () => { throw Error('fixture'); };
    assert.deepEqual(await complete(), []);
    callback.connection(false);
    let release;
    service.InitializeRapidSense = () => new Promise(resolve => { release = resolve; });
    const stale = callback.connection(true);
    checkText(idle);
    await callback.toggle(); // Cancel the outstanding restoration.
    release();
    await stale;
    checkText(idle);
    assert.equal(warnings.length,0);
    service.InitializeRapidSense = async () => { throw Error('fixture'); };
    await callback.toggle();
    checkText(idle);
    assert.equal(warnings.length,1);
    console.log(process.version + ' ' + (visible ? 'visible' : 'hidden') +
        ' passed toggle, settings, debug, provider selection, stale request and failed initialization checks');
}
exercise(true).then(() => exercise(false)).catch(error => { console.error(error); process.exitCode = 1; });
