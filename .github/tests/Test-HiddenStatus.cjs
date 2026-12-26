// Run on the Windows runner in vscode/powershellprotools after npm ci and npm run compile.
// node node_modules/typescript/bin/tsc -p ./ --outDir out/rapid
// node ../../.github/tests/Test-HiddenStatus.cjs control|candidate
// Exercise the emitted command and real settings loader. Only the VS Code APIs and
// the Container/PowerShell service boundary are simulated. Compatible with Node 12.
const assert = require('assert').strict;
const Module = require('module');
const path = require('path');
const side = process.argv[2];
assert.ok(['control', 'candidate'].includes(side));
const entry = path.resolve('out/rapid/services/rapidsense.js');
const commandId = 'poshProTools.toggleRapidSense';

async function exercise(visible) {
    const expectBug = !visible && side === 'control';
    const calls = [];
    const pending = [];
    const callback = {};
    const status = { shows: 0, show() { this.shows++; } };
    const disposable = { dispose() {} };
    let ignored = 'alpha';
    let initialized = false;
    let created = 0;
    const service = {
        async DisablePsesIntelliSense(options) {
            assert.equal(options.ignoredPaths, ignored);
            calls.push('rapid:' + ignored);
        },
        async EnablePsesIntelliSense() { calls.push('pses'); },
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
            assert.equal(language, 'powershell');
            assert.ok(triggers.includes('$'));
            callback.provider = provider;
            return disposable;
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
            createStatusBarItem() { created++; return status; },
            withProgress(options, worker) {
                // The command starts asynchronous progress without awaiting it.
                // Observe its failure immediately and check the exact result below.
                const work = worker();
                pending.push(work.then(() => null, error => error));
                return work;
            }
        }
    };
    const load = Module._load;
    Module._load = function(id, parent, main) {
        if (id === 'vscode') return host;
        if (id === '../container') return { Container: { IsInitialized: () => initialized, PowerShellService: service } };
        return load.call(this, id, parent, main);
    };
    let RapidSenseCommand;
    try {
        // Use a fresh command and settings module for each visibility case.
        for (const file of [entry, path.resolve('out/rapid/settings.js')]) delete require.cache[require.resolve(file)];
        RapidSenseCommand = require(entry).RapidSenseCommand;
    } finally { Module._load = load; }

    function checkText(text) {
        assert.equal(created, visible ? 1 : 0);
        assert.equal(status.shows, created);
        if (visible) {
            assert.equal(status.command, commandId);
            assert.equal(status.text, text);
        }
    }
    function checkError(error) {
        assert.ok(error instanceof TypeError, 'Expected a missing status item TypeError');
        assert.ok(/undefined/.test(error.message) && /text/.test(error.message), error.message);
        assert.ok(error.stack.includes('rapidsense.js'), error.stack);
    }
    async function finish(broken) {
        assert.equal(pending.length, 1);
        const error = await pending.shift();
        if (broken) checkError(error);
        else if (error) throw error;
    }
    async function complete() {
        const items = await callback.provider.provideCompletionItems(
            { lineAt: () => ({text: '$'}) }, {line: 0, character: 1}, {}, { triggerCharacter: '$' });
        return items.map(item => [item.label, item.kind]);
    }
    const changed = { affectsConfiguration: key => key === 'poshProTools' };
    new RapidSenseCommand().register({subscriptions: []});
    checkText('IntelliSense');
    await callback.toggle();
    initialized = true;
    await callback.change(changed);
    assert.deepEqual(calls, []);
    assert.deepEqual(await complete(), []);

    await callback.toggle();
    await finish(expectBug);
    checkText('$(rocket) RapidSense');
    assert.deepEqual(await complete(), [['$Example', 5]]);
    await callback.change({ affectsConfiguration: () => false });
    assert.deepEqual(calls, ['rapid:alpha']);

    ignored = 'beta';
    await callback.change(changed);
    await finish(expectBug);
    assert.deepEqual(calls, ['rapid:alpha', 'pses', 'rapid:beta']);
    ignored = 'gamma';
    await callback.change(changed);
    if (!expectBug) await finish(false);
    assert.equal(pending.length, 0);
    const expected = ['rapid:alpha', 'pses', 'rapid:beta'];
    if (!expectBug) expected.push('pses', 'rapid:gamma');
    assert.deepEqual(calls, expected);
    checkText('$(rocket) RapidSense');
    await callback.debug();
    await finish(false);
    expected.push('cache');

    if (expectBug) {
        await assert.rejects(callback.toggle(), err => { checkError(err); return true; });
    } else {
        await callback.toggle();
        expected.push('pses');
        if (visible) assert.equal(status.color, null);
    }
    checkText('IntelliSense');
    assert.deepEqual(await complete(), []);
    await callback.change(changed);
    await callback.debug();
    assert.equal(pending.length, 0);
    assert.deepEqual(calls, expected);
    if (!expectBug) {
        await callback.toggle();
        await finish(false);
        await callback.toggle();
        checkText('IntelliSense');
        assert.deepEqual(calls, expected.concat('rapid:gamma', 'pses'));
    }
    console.log(process.version + ' ' + side + ' ' + (visible ? 'visible' : 'hidden') +
        (expectBug ? ' reproduced status TypeErrors, stalled refresh and missed PSES restoration' :
            ' passed double toggle, two settings refreshes, completion, debug refresh and PSES restoration'));
}

exercise(true).then(() => exercise(false)).catch(error => { console.error(error); process.exitCode = 1; });
