const fs = require('fs');
const path = require('path');
const assert = require('assert').strict;
const Module = require('module');
const [file, root, mode, report] = process.argv.slice(2);
const repaired = mode === 'candidate';
const results = [];
const commands = {};
let fault;
const editor = {
    commands: { registerCommand(id,fn) { commands[id]=fn; } },
    window: {
        showWarningMessage() { return Promise.resolve('Overwrite'); },
        showErrorMessage(error) { fault.errors.push(String(error)); },
        showInformationMessage() {
            if (fault.name !== 'launch') return;
            fs.writeFileSync(fault.exe, 'changed after generation');
            return Promise.resolve('Launch');
        }
    },
    env: { openExternal() { fault.opened = true; } },
    Uri: { file: p => p },
    workspace: {
        textDocuments: [],
        getConfiguration() {return {get(k,v) {return v;}};}
    },
    TreeItem: class {}, EventEmitter: class {fire(){}}
};
const originalLoad = Module._load;
const entry = new Module(file,module);
entry.filename = file;
entry.paths = Module._nodeModulePaths(path.dirname(file));
try {
    Module._load = (id,parent,main) => id === 'vscode' ? editor : originalLoad.call(Module,id,parent,main);
    entry._compile(fs.readFileSync(file,'utf8')+'\nmodule.exports = {Container,generateTool};\n',file);
} finally {Module._load=originalLoad;}
const { Container, generateTool } = entry.exports;
Container._initialized = true;
Container.Log = console.log;
Container._service = {
    async GenerateTool(input,output) {
        fs.writeFileSync(output,'new logic');
        fs.writeFileSync(output.slice(0,-4)+'.designer.ps1','new designer');
        fs.writeFileSync(output.slice(0,-4)+'.exe','new executable fixture');
        fault.stage = path.dirname(output);
    }
};
generateTool();
async function check(name) {
    const directory = path.join(root,name);
    fs.mkdirSync(directory,{recursive:true});
    const source = path.join(directory,'Sample.ps1');
    const logic = path.join(directory,'Sample.form.ps1');
    const designer = path.join(directory,'Sample.form.designer.ps1');
    const exe = path.join(directory,'Sample.form.exe');
    fault = {name,exe,errors:[],opened:false};
    results.push(fault);
    editor.window.activeTextEditor = {document:{fileName:source}};
    [source,logic,designer,exe].forEach((p,i) => fs.writeFileSync(p,['source','previous logic','previous designer','previous app'][i]));
    const link = fs.linkSync;
    fs.linkSync = (from,to) => {
        if (name==='no-links') throw Object.assign(new Error('No hard links on this volume'),{code:'ENOTSUP'});
        if (name==='writer' && to===designer && !from.endsWith('.previous')) {
            fs.writeFileSync(logic,'concurrent edit');
            throw new Error('Injected failure');
        }
        return link(from,to);
    };
    try {await commands['powershell.generateTool']();} finally {fs.linkSync=link;}
    fault.logic = fs.existsSync(logic) ? fs.readFileSync(logic,'utf8') : null;
    fault.previous = fs.existsSync(path.join(fault.stage,'Sample.form.ps1.previous'));
    console.log(JSON.stringify(fault));
    assert.equal(fs.readFileSync(source,'utf8'),'source');
    if (name==='launch') {
        assert.equal(fault.opened,!repaired);
        return;
    }
    if (name==='no-links') {
        assert.equal(fault.logic,repaired?'previous logic':null);
        assert.equal(fault.previous,!repaired);
    } else {
        assert.equal(fault.logic,repaired?'concurrent edit':'previous logic');
        assert.equal(fault.previous,repaired);
        if (repaired) assert(fault.errors.some(message => message.includes(fault.stage)));
    }
    assert.equal(fs.readFileSync(designer,'utf8'),'previous designer');
    assert.equal(fs.readFileSync(exe,'utf8'),'previous app');
}
async function main() {
    for (const name of ['no-links','writer','launch']) await check(name);
}
main().catch(e => {console.error(e);process.exitCode=1;}).finally(() => {
    fs.writeFileSync(report,JSON.stringify({mode,results},null,2));
});
