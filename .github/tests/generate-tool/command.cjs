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
        '\nmodule.exports = {Container, PowerShellService, SessionTransport, generateTool, generateWinForm};\n', file);
} finally { Module._load = original; }
const {Container, PowerShellService, SessionTransport, generateTool, generateWinForm} = entry.exports;
Container._initialized = true;
Container.Log = console.log;
const service = Container._service = Object.create(PowerShellService.prototype);
// This fixture owns its standalone server and logger. Use the standalone protocol
// against that live pipe with a fixed process identity in place of VS Code.
const terminal = {processId:Promise.resolve(process.pid)};
editor.window.terminals = [terminal];
service.session = { pid:process.pid, processId:terminal.processId, terminal };
service.transport = new SessionTransport(pipe, () => { throw new Error('Lost fixture server'); });
// This test owns a live standalone StartAsync server. Its legacy wire format
// ends with the last base64 character, while an editor session appends LF.
// Use this reader only for that standalone endpoint. Never retry a write.
service.transport.request = function(method, args, timeout) {
    return new Promise((resolve, reject) => {
        const socket = this.open();
        const timer = setTimeout(() => socket.destroy(new Error('Standalone timeout')), timeout);
        let raw = '';
        socket.setEncoding('ascii');
        socket.once('connect', () => socket.write(Buffer.from(JSON.stringify({method, args})).toString('base64') + '\r\n'));
        socket.once('error', reject);
        socket.once('close', () => {
            clearTimeout(timer);
            reject(new Error('Incomplete standalone response for ' + method));
        });
        socket.on('data', chunk => {
            raw += chunk;
            if(raw.length % 4) return;
            let decoded;
            try { decoded = JSON.parse(Buffer.from(raw, 'base64').toString('utf8')); }
            catch { return; }
            assert.ok(decoded && ('Data' in decoded || 'Error' in decoded));
            resolve(decoded);
            socket.destroy();
        });
    });
};
service.inFlight = 0;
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
    editor.workspace.textDocuments = [editor.window.activeTextEditor.document];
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
    const staged = current.calls[0].args[1];
    assert.equal(path.dirname(path.dirname(staged)), dir);
    assert.equal(path.basename(staged),path.basename(logic));
    assert.deepEqual(current.calls[0].args, [input, staged, name !== 'form']);
    assert.equal(current.calls.length, 1);
    if (name.startsWith('legacy')) {
        assert.equal(current.calls[0].error, false);
        assert.equal(current.stale, name !== 'legacy-clean');
        assert(!current.offered && current.messages.length === 0 && current.errors.length === 1);
        return;
    }
    assert(current.form);
    if (name === 'blocked') assert.equal(fs.readFileSync(path.join(dir,'bin'),'utf8'),'blocked output fixture');
    const text = fs.readFileSync(logic,'utf8');
    assert(text.includes(input) && text.includes('$PSScriptRoot\\'+path.basename(designer)) && !text.includes(path.dirname(staged)));
    assert(!fs.existsSync(path.dirname(staged)));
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
async function recover(name) {
    const fixed = process.env.REPAIRED === 'yes';
    const dir = path.join(root, name);
    fs.mkdirSync(dir);
    const base = name === 'twice' ? 'Sample.ps1' : 'Sample';
    const input = path.join(dir, base + (name === 'uppercase' ? '.PS1' : '.ps1'));
    const logic = path.join(dir, base + '.form.ps1');
    const designer = path.join(dir, base + '.form.designer.ps1');
    const exe = path.join(dir, base + '.form.exe');
    const marker = 'function Get-Fixture { param([string]$Name) "test:$Name" }';
    fs.writeFileSync(input, marker);
    const packaged = name === 'late';
    const suffix = ['twice','uppercase'].includes(name);
    const originals = ['edited logic','edited designer','previous exe'];
    if (!suffix) [logic,designer,exe].forEach((file,i) => fs.writeFileSync(file, originals[i]));
    if (packaged) {
        fs.writeFileSync(path.join(dir,'Directory.Build.targets'),
            '<Project><Target Name="InjectedFailure" BeforeTargets="CoreCompile">' +
            '<WriteLinesToFile File="$(MSBuildThisFileDirectory)reached.txt" Lines="compiler" />' +
            '<Error Text="Requested fixture failure" /></Target></Project>');
    }
    editor.window.activeTextEditor = {document:{fileName:input, isDirty:name === 'source-dirty'}};
    editor.workspace.textDocuments = [editor.window.activeTextEditor.document,{fileName:logic,isDirty:name === 'logic-dirty'}];
    current = {name, calls:[], warnings:[], errors:[], messages:[], offered:false};
    results.push(current);
    const prompt = editor.window.showWarningMessage;
    editor.window.showWarningMessage = async (...args) => {
        const selection = await prompt(...args);
        if (name === 'change') fs.writeFileSync(logic,'writer during consent');
        return selection;
    };
    try {
        await commands[packaged ? 'powershell.generateTool' : 'powershell.generateWinForm']();
    } finally { editor.window.showWarningMessage = prompt; }
    current.correctPaths = fs.existsSync(logic) && fs.existsSync(designer);
    current.originals = [logic,designer,exe].map((file,i) => fs.existsSync(file) &&
        fs.readFileSync(file,'utf8') === (i===0 && name==='change' && fixed ? 'writer during consent' : originals[i]));
    current.reachedCompiler = fs.existsSync(path.join(dir,'reached.txt'));
    current.sourcePreserved = fs.readFileSync(input,'utf8') === marker;
    console.log(JSON.stringify(current));
    assert(current.sourcePreserved && !current.offered);
    if (suffix) return assert.equal(current.correctPaths, fixed);
    if (packaged) assert(current.reachedCompiler && current.errors.length === 1);
    assert.deepEqual(current.originals, [fixed,fixed,true]);
    if (fixed && !packaged) assert.equal(current.calls.length,0);
}

async function main() {
    for (const name of ['uppercase','twice','source-dirty','logic-dirty','change','late']) await recover(name);
    for (const name of ['form','decline-logic','decline-designer','decline-exe','decline-all','clean','stale','repeated','blocked','legacy-clean','legacy-stale']) await check(name);
    await require('./recovery.cjs')({editor,commands,results,root,select:item => current = item});
}
const deadline = setTimeout(() => { console.error('Pipe timeout'); process.exit(2); }, 240000);
main().catch(e => { console.error(e); process.exitCode = 1; }).finally(() => {
    clearTimeout(deadline);
    fs.writeFileSync(report, JSON.stringify({mode, node:process.version, results}, null, 2));
});
