// Exercise Generate Tool in separate processes. Double the editor and generator only.
// Interrupt a child immediately after a real filesystem operation, before JS finally.
const fs = require('fs');
const path = require('path');
const assert = require('assert').strict;
const Module = require('module');
const {spawnSync} = require('child_process');
const [file, mode, action] = process.argv.slice(2);
const root = process.env.FIXTURE;
assert.ok(process.env.GITHUB_ACTIONS === 'true' && root === path.join(process.env.RUNNER_TEMP,'files08'));
const names = ['Sample.form.ps1','Sample.form.designer.ps1','Sample.form.exe'];
const original = ['prior logic','prior designer','prior app'];
const generated = ['new logic','new designer','new app'];
function paths(dir) { return names.map(n => path.join(dir,n)); }
function read(p) { return fs.existsSync(p) ? fs.readFileSync(p,'utf8') : null; }

async function runChild() {
    const dir = path.join(root, mode);
    const source = path.join(dir,'Sample.ps1');
    const outputs = paths(dir);
    let stage, command;
    const record = {prompts:0, success:false, error:null, calls:0};
    const editor = {
        commands: { registerCommand(id, fn) { command = fn; } },
        window: {
            activeTextEditor:{document:{fileName:source}},
            showWarningMessage() { ++record.prompts; return Promise.resolve('Overwrite'); },
            showErrorMessage(e) { record.error=String(e).replaceAll(dir,'<fixture>'); },
            showInformationMessage() { record.success=true; }
        },
        workspace: {textDocuments:[],getConfiguration(){return {get(k,v){return v;}};}},
        TreeItem:class {}, EventEmitter:class {fire(){}}
    };
    const load = Module._load;
    const entry = new Module(file,module);
    entry.filename = file;
    entry.paths = Module._nodeModulePaths(path.dirname(file));
    try {
        Module._load = (id,parent,main) => id === 'vscode' ? editor : load.call(Module,id,parent,main);
        entry._compile(fs.readFileSync(file,'utf8')+'\nmodule.exports={Container,generateTool};\n',file);
    } finally { Module._load=load; }
    const {Container,generateTool} = entry.exports;
    Container._initialized=true;
    Container.Log=()=>{};
    Container._service={async GenerateTool(input,output){
        ++record.calls;
        assert.equal(input, source);
        stage=path.dirname(output);
        assert.equal(path.dirname(stage), dir);
        assert.ok(path.basename(stage).startsWith('.form-'));
        paths(stage).forEach((p,i)=>fs.writeFileSync(p,generated[i],{flag:'wx'}));
        if (action==='compile-error') throw new Error('synthetic compiler failure');
    }};
    generateTool();
    const link = fs.linkSync, unlink=fs.unlinkSync;
    fs.unlinkSync = p => {
        const i=outputs.indexOf(p);
        unlink(p);
        if (i>=0 && action==='gap-'+i) process.exit(73);
    };
    fs.linkSync=(from,to)=>{
        const i = outputs.indexOf(to);
        if (i===2 && !from.endsWith('.previous') && ['late-error','writer'].includes(action)) {
            if (action==='writer') fs.writeFileSync(outputs[0],'concurrent edit');
            throw new Error('synthetic third installation error');
        }
        link(from,to);
        if (i>=0 && action==='linked-'+i) process.exit(73);
    };
    try { await command(); } finally {fs.linkSync=link;fs.unlinkSync=unlink;}
    fs.writeFileSync(path.join(dir,action+'.json'),JSON.stringify(record));
}

function inspect(dir) {
    const output = paths(dir);
    const stages = fs.readdirSync(dir).filter(n=>n.startsWith('.form-'));
    const backups = stages.map(n=>paths(path.join(dir,n)).map(p=>read(p+'.previous')));
    const contents = output.map(read);
    const links = output.map(p=>fs.existsSync(p)?fs.statSync(p).nlink:0);
    const priorAccounted = original.every((text,i)=>contents[i]===text || backups.some(b=>b[i]===text));
    return {contents,links,backups,priorAccounted,completeNew:contents.every((s,i)=>s===generated[i])};
}
function runParent() {
    const rows=[];
    for (const name of ['normal','compile-error','late-error','writer','gap-0','linked-0','gap-1','linked-1','gap-2','linked-2']) {
        const dir=path.join(root,name);
        fs.mkdirSync(dir);
        const source=path.join(dir,'Sample.ps1');
        fs.writeFileSync(source,'unchanged input');
        paths(dir).forEach((p,i)=>fs.writeFileSync(p,original[i]));
        const interrupted=/^(gap|linked)-/.test(name);
        function invoke(step,expected) {
            const child=spawnSync(process.execPath,[__filename,file,name,step],{encoding:'utf8',timeout:30000,windowsHide:true});
            assert.equal(child.status,expected,child.stderr || String(child.error));
            assert.equal(read(source),'unchanged input');
            return expected ? null : JSON.parse(read(path.join(dir,step+'.json')));
        }
        const row={name, result:invoke(name,interrupted?73:0), after:inspect(dir)};
        if (interrupted) {
            row.retry=invoke('retry',0);
            row.afterRetry=inspect(dir);
        }
        rows.push(row);
        console.log(JSON.stringify(row));
        fs.writeFileSync(process.env.REPORT,JSON.stringify({product:process.env.PRODUCT,validation:process.env.GITHUB_SHA,rows},null,2));
        if (name==='normal') {
            assert.ok(row.result.success && row.after.completeNew);
            assert.equal(row.after.backups.length,0);
        } else if (interrupted) {
            assert.ok(row.after.priorAccounted);
            const index=Number(name.at(-1));
            assert.equal(row.after.contents[index],name.startsWith('gap-') ? null : generated[index]);
        } else {
            assert.ok(row.result.error && !row.result.success && row.after.priorAccounted);
            if (name==='writer') {
                assert.equal(row.after.contents[0],'concurrent edit');
                assert.match(row.result.error,/Recover the previous files/);
            } else assert.deepEqual(row.after.contents,original);
        }
    }
}
if (action) runChild().catch(e=>{console.error(e);process.exitCode=1;});
else runParent();
