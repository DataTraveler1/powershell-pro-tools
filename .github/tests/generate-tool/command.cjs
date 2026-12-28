const assert = require('assert').strict;
const fs = require('fs');
const path = require('path');
const Module = require('module');
const [file, pipe, root, report, mode] = process.argv.slice(2);
const fixed = mode === 'candidate';
const results = [];
const commands = {};
let current;
const editor = {
    commands: {registerCommand(id, fn) { commands[id] = fn; }},
    window: {
        showWarningMessage(text, options, action) {
            assert.equal(options.modal, true);
            assert.equal(action, 'Overwrite');
            current.warnings.push(text);
            return Promise.resolve(current.name.startsWith('decline-') ? undefined : action);
        },
        showInformationMessage(text, action) {
            current.messages.push(String(text));
            current.offered = action === 'Launch';
            return Promise.resolve(undefined);
        },
        showErrorMessage(text) { current.errors.push(String(text)); },
        showTextDocument() {}
    },
    env: {openExternal() { throw Error('No launch permitted'); }},
    workspace: {
        openTextDocument(file) { current.opened = file; return Promise.resolve(file); },
        getConfiguration() { return {get(key, fallback) { return fallback; }}; }
    },
    TreeItem: class {}, EventEmitter: class { fire() {} }
};
const original = Module._load;
const entry = new Module(file, module);
entry.filename = file;
entry.paths = Module._nodeModulePaths(path.dirname(file));
try {
    Module._load = (id, parent, main) => id === 'vscode' ? editor : original.call(Module, id, parent, main);
    entry._compile(fs.readFileSync(file, 'utf8') +
        '\nmodule.exports = {Container, PowerShellService, generateTool, generateWinForm};\n', file);
} finally { Module._load = original; }
const {Container, PowerShellService, generateTool, generateWinForm} = entry.exports;
Container._initialized = true;
Container.Log = console.log;
const service = Container._service = Object.create(PowerShellService.prototype);
service.pipeName = pipe;
service.sessionStatus = 2;
const invoke = service.invokeMethod.bind(service);
service.invokeMethod = async (method, args) => {
    const response = current.name.startsWith('legacy') ? {Data:null, Error:null}
        : await invoke(method, args, false);
    current.calls.push({method, args, error: !!response.Error, result: response.Data});
    return response;
};
generateTool();
generateWinForm();

async function check(name) {
    const dir = path.join(root, name === 'repeated' ? 'folder.ps1 name' : name);
    fs.mkdirSync(dir);
    const stem = name === 'repeated' ? 'Sample.ps1' : 'Sample';
    const input = path.join(dir, stem + (name === 'stale' ? '.PS1' : '.ps1'));
    const logic = path.join(dir, stem + '.form.ps1');
    const designer = path.join(dir, stem + '.form.designer.ps1');
    const output = path.join(dir, stem + '.form.exe');
    const bystander = path.join(process.env.TEMP, path.basename(input));
    const stagedName = path.join(process.env.TEMP, path.basename(logic));
    const guardForm = process.env.TREE === 'together';
    const protectedFiles = guardForm ? [bystander, stagedName] : [bystander];
    for (const other of protectedFiles) {
        if (!fs.existsSync(other)) fs.writeFileSync(other, 'bystander');
        assert.equal(fs.readFileSync(other, 'utf8'), 'bystander');
    }
    const marker = 'function Get-Fixture { param([string]$Name) "generate-marker:' + name + ':$Name" }';
    fs.writeFileSync(input, marker);
    if (['stale','legacy-stale','blocked'].includes(name)) fs.writeFileSync(output, 'old application fixture');
    const outputs = [logic, designer, output];
    const single = ['decline-logic','decline-designer','decline-exe'].indexOf(name);
    if (single >= 0) fs.writeFileSync(outputs[single], 'user document');
    if (name === 'decline-all' || name === 'stale') {
        fs.writeFileSync(logic, 'original logic');
        fs.writeFileSync(designer, 'original designer');
        fs.writeFileSync(output, 'old application fixture');
    }
    const existing = outputs.filter(p => fs.existsSync(p));
    const before = existing.map(p => fs.readFileSync(p));
    if (name === 'blocked') fs.writeFileSync(path.join(dir,'bin'), 'blocked output fixture');
    editor.window.activeTextEditor = {document: {fileName: input}};
    current = {name, warnings: [], calls: [], messages: [], errors: [], offered: false};
    results.push(current);
    await commands[name === 'form' ? 'powershell.generateWinForm' : 'powershell.generateTool']();
    current.created = fs.existsSync(output);
    current.stale = current.created && fs.readFileSync(output).equals(Buffer.from('old application fixture'));
    current.sourcePreserved = fs.readFileSync(input, 'utf8') === marker;
    current.form = fs.existsSync(logic) && fs.existsSync(designer);
    console.log(JSON.stringify(current));
    assert(current.sourcePreserved);
    for (const other of protectedFiles) assert.equal(fs.readFileSync(other, 'utf8'), 'bystander');
    current.protectedNames = protectedFiles.map(other => path.basename(other));
    assert.equal(current.warnings.length, existing.length ? 1 : 0);
    if (existing.length) assert.deepEqual(current.warnings[0].split('\n').slice(1), existing);
    if (name.startsWith('decline-')) {
        assert.equal(current.calls.length, 0);
        assert(!current.offered && !current.messages.length && !current.errors.length);
        assert.deepEqual(outputs.filter(p => fs.existsSync(p)), existing);
        assert.deepEqual(existing.map(p => fs.readFileSync(p)), before);
        current.unchanged = true;
        return;
    }
    if (name === 'stale') {
        for (const [i,file] of existing.entries()) assert(!fs.readFileSync(file).equals(before[i]));
        current.overwritten = true;
    }
    assert.equal(current.calls[0].method, 'GenerateWinForm');
    assert.deepEqual(current.calls[0].args, [input, logic, name !== 'form']);
    assert.equal(current.calls.length, 1);
    if (name.startsWith('legacy') || name === 'blocked') {
        assert.equal(current.calls[0].error, name === 'blocked');
        assert.equal(current.stale, name !== 'legacy-clean');
        assert(!current.offered && current.messages.length === 0 && current.errors.length === 1);
        return;
    }
    assert(current.form);
    assert.equal(current.calls[0].error, false);
    if (name === 'form') {
        assert.equal(current.opened, logic);
        assert(!current.created && !current.offered);
    } else {
        assert(current.offered && current.messages[0].includes(output));
        assert.equal(current.created, fixed || name === 'stale');
        assert.equal(current.stale, !fixed && name === 'stale');
    }
}
async function main() {
    for (const name of ['form','decline-logic','decline-designer','decline-exe','decline-all','clean','stale','repeated','blocked','legacy-clean','legacy-stale']) await check(name);
}
const deadline = setTimeout(() => { console.error('Pipe timeout'); process.exit(2); }, 240000);
main().catch(e => { console.error(e); process.exitCode = 1; }).finally(() => {
    clearTimeout(deadline);
    fs.writeFileSync(report, JSON.stringify({mode, node:process.version, results}, null, 2));
});
