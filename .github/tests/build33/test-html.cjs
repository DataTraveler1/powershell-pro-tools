// Load the actual bundle under a simulated editor and stop activation after command registration.
// Keep this smoke test compatible with Node 12.
const assert = require('assert').strict;
const Module = require('module');
const path = require('path');
const stop = new Error('registration complete');
let convert;
const host = {
    debug: { onDidStartDebugSession() {}, onDidTerminateDebugSession() {} },
    window: { onDidOpenTerminal() {}, onDidCloseTerminal() {} },
    workspace: {getConfiguration() { return { get(key, fallback) { return key === 'statusBar.statusVisibility' ? false : fallback; } }; }},
    EventEmitter: class { fire() {} dispose() {} },
    TreeItem: class TreeItem {},
    commands: {
        registerCommand(id, cb) {
            if (id === 'powershell.convertToUdElement') {
                convert = cb;
                throw stop;
            }
            return { dispose() {} };
        }
    }
};
const load = Module._load;
Module._load = function(id, parent, isMain) {
    return id === 'vscode' ? host : load.call(this, id, parent, isMain);
};

async function main() {
    const extension = require(path.resolve(process.env.TEST_BUNDLE || 'out/extension.js'));
    try {
        await extension.activate({subscriptions: []});
    } catch (e) {
        if (e !== stop) throw e;
    }
    assert.equal(typeof convert, 'function');
    const fixtures = [
        ['<div class="abc" id="n"><span>hi</span><br></div>', "New-UDElement -Tag 'div' -Attributes @{ className = 'abc'; id = 'n'; } -Content {\n\tNew-UDElement -Tag 'span'-Content {\n\t}\n\tNew-UDElement -Tag 'br'\n}\n"],
        ['<hr>tail<!--skip--><input disabled>', "New-UDElement -Tag 'hr'\nNew-UDElement -Tag 'input' -Attributes @{ disabled = ''; } \n"],
        ['<!DOCTYPE html><html><head><title>skip</title></head><body><p data-name="A&amp;B"></p></body></html>', "New-UDElement -Tag 'p' -Attributes @{ data-name = 'A&B'; } \n"],
        ['<ul><li>A<li>B</ul>', "New-UDElement -Tag 'ul'-Content {\n\tNew-UDElement -Tag 'li'-Content {\n\t}\n\tNew-UDElement -Tag 'li'-Content {\n\t}\n}\n"],
        ['only text', ''],
        ['<main><!--comment--><script>skip</script><b/></main>', "New-UDElement -Tag 'main'-Content {\n\tNew-UDElement -Tag 'b'\n}\n"],
        ['', undefined]
    ];
    for (const [html, expected] of fixtures) {
        const selection = {isEmpty: !html};
        let edits = 0;
        let text;
        host.window.activeTextEditor = {
            selection,
            document: { getText(s) { assert.equal(s, selection); return html; } },
            edit(fn) { fn({replace(s, value) { assert.equal(s, selection); text = value; edits++; }}); }
        };
        await convert();
        assert.equal(edits, html ? 1 : 0);
        assert.equal(text, expected, 'Conversion mismatch for ' + html + ' received ' + JSON.stringify(text));
    }
    console.log('Bundle load, partial activation and ' + fixtures.length + ' HTML conversion fixtures passed on Node ' + process.version);
}
main().catch(e => { console.error(e); process.exitCode = 1; });
