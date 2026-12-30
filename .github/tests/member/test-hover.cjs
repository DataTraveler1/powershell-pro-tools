// Run from vscode/powershellprotools after npm ci. The provider and TextEditorState
// come from this checkout. VS Code is mocked, and GetHover replays real host output.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const esbuild = require(path.join(process.cwd(), 'node_modules/esbuild'));
const [side, input] = process.argv.slice(2);
const candidate = side === 'candidate';
assert.ok(['control', 'candidate'].includes(side));
const cases = JSON.parse(fs.readFileSync(input, 'utf8'));
// Keep relative imports intact so the real container cannot load unrelated UI modules.
function compile(file) {
    return esbuild.transformSync(fs.readFileSync(file, 'utf8'), {
        loader: 'ts', target: 'node12', format: 'cjs', sourcefile: file
    }).code;
}
const types = { exports: {} };
vm.runInNewContext(compile('src/types.ts'), { module: types, exports: types.exports });
let provider;
let allocations = 0;
const vscode = {
    languages: {
        registerHoverProvider(language, item) {
            assert.equal(language, 'powershell');
            assert.equal(provider, undefined);
            provider = item;
        }
    },
    MarkdownString: class {
        constructor(value, icons) { this.value = value; this.icons = icons; }
        appendMarkdown(value) { this.value += value; return this; }
        appendText(value) { this.value += value; return this; }
    },
    Hover: class {
        constructor(content) { ++allocations; this.content = content; }
    }
};
const service = {};
const mod = { exports: {} };
vm.runInNewContext(compile('src/commands/hoverProvider.ts'), {
    module: mod, exports: mod.exports,
    require(id) {
        if (id === 'vscode') return vscode;
        if (id === '../types') return types.exports;
        if (id === '../container') return { Container: { PowerShellService: service } };
        throw new Error('Unexpected dependency ' + id);
    }
});
new mod.exports.PowerShellHoverProvider();
assert.equal(typeof provider.provideHover, 'function');

async function run(item, reply, blank = false) {
    const lines = item.source.split(/\r?\n/);
    const document = {
        fileName: 'C:\\Hover.ps1', lineCount: lines.length, getText: () => item.source,
        lineAt(line) {
            assert.ok(line >= 0 && line < lines.length, item.id);
            return { text: lines[line], isEmptyOrWhitespace: !lines[line].trim(),
                range: { end: { character: lines[line].length } } };
        }
    };
    let calls = 0;
    allocations = 0;
    service.GetHover = async state => {
        ++calls;
        assert.equal(state.content, item.source);
        assert.equal(state.fileName, document.fileName);
        assert.equal(state.documentEnd.Line, lines.length - 1);
        assert.equal(state.documentEnd.Character, lines[lines.length - 1].length);
        assert.equal(state.selectionStart.Line, blank ? 1 : item.line, item.id);
        assert.equal(state.selectionStart.Character, item.character, item.id);
        assert.equal(state.selectionEnd, state.selectionStart);
        return reply;
    };
    const result = await provider.provideHover(document, { line: item.line, character: item.character }, {});
    assert.equal(calls, blank && candidate ? 0 : 1, item.id);
    if ((candidate && !item.expected) || reply == null) {
        assert.equal(result, null, item.id);
        assert.equal(allocations, 0, item.id);
    } else {
        assert.equal(allocations, 1, item.id);
        assert.ok(result instanceof vscode.Hover, item.id);
        assert.equal(result.content.value, reply.Markdown.split('/n').map(s => s + '\r\n').join(''), item.id);
        assert.equal(result.content.icons, true);
        assert.equal(result.content.isTrusted, true);
    }
}

(async () => {
    assert.equal(cases.length, 22);
    assert.equal(cases.filter(x => x.expected).length, 10);
    const suppressed = cases.filter(x => !x.expected);
    const empty = suppressed.filter(x => !x.markdown?.trim()).length;
    if (candidate) assert.equal(empty, suppressed.length);
    else assert.ok(empty > 0 && empty < suppressed.length, 'Reproduce both empty replies and over-broad AST hovers');
    for (const item of cases) await run(item, { Markdown: item.markdown });
    console.log(side, 'real host + provider:', suppressed.length, 'non-code cases,', empty,
        'empty host replies,', candidate ? 0 : suppressed.length, 'unwanted hovers, 10 valid hovers preserved');

    const memberReport = JSON.parse(fs.readFileSync(process.argv[4], 'utf8'));
    assert.equal(memberReport.side, 'candidate');
    assert.equal(memberReport.cases.length, 18);
    for (const item of memberReport.cases) {
        assert.equal(item.error, null, item.id);
        assert.ok(item.markdown.includes(item.expected), item.id);
        await run({ ...item, line: 0, character: item.cursor }, { Markdown: item.markdown });
    }
    console.log('Rendered all 18 member hover replies, including 10 after loading IIS.');

    const point = { id: 'response', source: '# text', line: 0, character: 3 };
    for (const reply of [null, undefined, { Markdown: '' }, { Markdown: '\r\n \t' }, { Markdown: ' /n  /n' }])
        await run(point, reply);
    for (const reply of [{}, { Markdown: null }]) {
        if (candidate) await run(point, reply);
        else await assert.rejects(() => run(point, reply), /split/);
    }
    await run({ ...point, expected: true }, { Markdown: '  **Value:** Ada /n**Type:** System.String/n' });
    for (const source of ['  \r\n$name', '\n$name', '   ', '']) {
        await run({ id: 'blank line', source, line: 0, character: 0 },
            { Markdown: '**Value:** Ada' }, true);
    }
    console.log(side, 'checked 7 empty or missing responses, formatted Markdown, and 4 blank-line positions');
})().catch(err => { console.error(err); process.exitCode = 1; });
