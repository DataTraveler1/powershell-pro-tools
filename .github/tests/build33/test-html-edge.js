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
    const fs = require('fs');
    const [which, reference] = process.argv.slice(2);
    assert.ok(['baseline', 'locked', 'packaged-upstream', 'packaged-candidate'].includes(which));
    const packaged = which.startsWith('packaged-');
    const control = which === 'baseline' || which === 'packaged-upstream';
    assert.equal(Boolean(process.env.TEST_BUNDLE), packaged);
    const cases = [
        '', '   ', 'text', '<!-- comment -->', '<html></html>',
        '<div><section>file</section></div><input disabled/>',
        '<!doctype html><!--before--><html><head><title>Hello</title></head><body><p>🧪</p></body></html>',
        '<HEAD><META charset="utf-8"></HEAD><BODY><B>abc</B></BODY>',
        '<html><body><p title="A &amp; B" data-x="foo" class="a b">é</p></body></html>',
        'a<div>x<i>y</i>z</div><br>tail', '<ul><li>a<li>b</ul>', '<p><hr></p>',
        '<p id="first" id="second" CLASS="Title" hidden></p>',
        '<svg viewBox="0 0 2 2"><path d="M 1 1"/></svg>',
        '<math><mi>x</mi></math>', '<table><tr><td>hello<td>world</table>',
        '<div><script>foo</script><style>p{}</style><!--ignore--></div>',
        '<template><p>Hi</p></template><p>ok</p>', '<noscript><p>fallback</p></noscript>',
        '<p><a href="https://example.org/a?b=1&amp;c=2">Name</a></p>',
        '<table>text<tr><td>cell</td></tr></table>', '<span><b><i>abc</b>xyz</i></span>',
        '<x-component data-label="first" aria-hidden="true"><br/></x-component>',
        '<div><body class="alt"><input readonly></body></div>',
        '<textarea>&amp; <tag></textarea>', '<button title="Paul\'s">Hi</button>',
        '<em>e</em>\r\n<b>b</b>', '<a href="#"><img alt="" src="a"/></a>'
    ];
    async function run(html, expectNoEdit = false) {
        const selection = {isEmpty: !html};
        const edits = [];
        host.window.activeTextEditor = {
            selection,
            document: { getText(s) { assert.equal(s, selection); return html; } },
            edit(fn) {
                assert.ok(!expectNoEdit, 'Unexpected editor.edit for ' + html);
                fn({replace(s, text) { assert.equal(s, selection); edits.push(text); }});
            }
        };
        await convert();
        return edits;
    }
    const outputs = [];
    for (const html of cases) {
        const edits = await run(html);
        assert.equal(edits.length, html ? 1 : 0);
        outputs.push(edits);
    }
    // The locked job compares both revisions. Each fresh VSIX runs in its own
    // job, so compare the two Node runtimes and log a digest across jobs.
    const serialized = JSON.stringify(outputs);
    if ((which === 'baseline' || packaged) && !fs.existsSync(reference)) fs.writeFileSync(reference, serialized);
    const expected = JSON.parse(fs.readFileSync(reference));
    for (let i=0;i<cases.length;i++) assert.deepEqual(outputs[i], expected[i], 'Mismatch for ' + cases[i]);
    console.log(which, process.version, cases.length, 'matching HTML cases');
    console.log(which, process.version, 'HTML outputs SHA256', require('crypto').createHash('sha256').update(serialized).digest('hex'));
    const framesets = [
        '<frameset><frame src="x"></frameset>',
        '<!doctype html><html><head><title>Legacy</title></head><frameset></frameset></html>',
        '<FRAMESET rows="50%,50%"><frameset><frame></frameset><frame></FRAMESET>',
        '<html><frameset><frame><noframes>Unavailable</noframes></frameset></html>'
    ];
    for (const html of framesets) {
        if (!control) {
            assert.deepEqual(await run(html, true), []);
            console.log(which, process.version, 'frameset left unchanged, no editor call', html);
        } else {
            await assert.rejects(run(html, true), error => {
                console.log(which, process.version, 'frameset', error.name, error.message, html);
                return error instanceof TypeError && /firstChild/.test(error.message);
            });
        }
    }
    assert.deepEqual(await run('<p title="frameset"></p>'), ["New-UDElement -Tag 'p' -Attributes @{ title = 'frameset'; } \n"]);
    console.log(which, process.version, 'normal conversion after framesets passed');
}
main().catch(e => { console.error(e); process.exitCode = 1; });
