const vscode = require('vscode');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {setTimeout:pause} = require('node:timers/promises');
const {mode, report, ...versions} = require('./config.json');
const paired = mode === 'paired';
const guarded = mode === 'guarded';
function record(event, detail = {}) {
    fs.appendFileSync(report,JSON.stringify({mode,event,...detail}) + '\n');
}
async function run(context) {
    const {workspace, Uri, WorkspaceEdit} = vscode;
    const enabled = workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    record('start',{...versions,editor:vscode.version,microsoft:ms.packageJSON.version,enabled});
    assert.equal(enabled,false);
    const terminal = vscode.window.createTerminal({name:'PPT-control',shellPath:process.env.ComSpec,shellArgs:['/d','/q']});
    record('control',{pid:await terminal.processId});
    const api = await ms.activate();
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await api.waitUntilStarted(id);
    record('ready',{version:(await api.getPowerShellVersionDetails(id)).version});
    const service = await vscode.extensions.getExtension('ironmansoftware.powershellprotools').activate();
    assert.equal(service.status,2);
    record('connected');
    const terminals = vscode.window.terminals.filter(t=>t.name === 'PowerShell Extension');
    assert.equal(terminals.length,1);
    const pid = await terminals[0].processId;
    const response = await service.invokeMethod('ExecutePowerShell',['$PID'],false);
    const match = Number(response.Data) === pid;
    const ambiguous = /AmbiguousMatchException/.test(response.Error);
    record('identity',{pid,match,ambiguous});
    assert.ok(paired ? match && !response.Error : ambiguous);

    const [left,right] = workspace.workspaceFolders.map(f=>f.uri);
    assert.equal(path.basename(left.fsPath),'left');
    assert.equal(path.basename(right.fsPath),'right');
    const a = Uri.joinPath(left,'First item.ps1');
    const b = Uri.joinPath(right,'Second.psm1');
    const c = Uri.joinPath(right,'Moved First.ps1');
    const d = Uri.joinPath(left,'Moved Second.psm1');
    const calls = [];
    const invoke = service.invokeMethod.bind(service);
    service.invokeMethod = async (method,args,...options) => {
        if (method === 'AnalyzeWorkspaceFiles') {
            assert.equal(args.length,1);
            calls.push({method,paths:JSON.parse(args[0]).map(p=>path.basename(p))});
        } else if (method === 'AnalyzeWorkspaceFile') {
            calls.push({method,paths:[path.basename(args[0])]});
        } else if (['AddWorkspaceFolder','RemoveWorkspaceFolder'].includes(method)) {
            calls.push({method});
        }
        return invoke(method,args,...options);
    };
    async function names(uri) {
        const defs = await service.GetFunctionDefinitions(uri.fsPath,path.dirname(uri.fsPath));
        return defs.map(f=>f.Name);
    }
    async function observe(event, files, expected) {
        let actual;
        await pause(450);
        for (let i=0; i<30; i++) {
            actual = [];
            for (const file of files) {
                try { actual.push(await names(file)); }
                catch { actual.push(null); }
            }
            if (!expected || JSON.stringify(actual) === JSON.stringify(expected)) break;
            await pause(200);
        }
        record(event,{actual,calls});
        if (expected) assert.deepEqual(actual,expected);
        return calls.splice(0);
    }
    await observe('initial',[a,b],[['Get-Left'],['Get-Right']]);
    const move = new WorkspaceEdit();
    move.renameFile(a,c);
    move.renameFile(b,d);
    assert.equal(await workspace.applyEdit(move),true);
    const moves = await observe('moved',[a,b,c,d],guarded ? null : [[],[],['Get-Left'],['Get-Right']]);
    if (guarded) return;
    const batches = moves.filter(c=>c.method === 'AnalyzeWorkspaceFiles');
    assert.equal(batches.length,1);
    assert.deepEqual(batches[0].paths.sort(),[a,b,c,d].map(p=>path.basename(p.fsPath)).sort());
    assert.equal(moves.filter(c=>c.method === 'AnalyzeWorkspaceFile').length,paired ? 0 : 4);

    const doc = await workspace.openTextDocument(c);
    const edit = new WorkspaceEdit();
    edit.replace(c,doc.lineAt(0).range,'function Get-Saved {}');
    assert.equal(await workspace.applyEdit(edit),true);
    assert.equal(await doc.save(),true);
    await observe('saved',[c,d],[['Get-Saved'],['Get-Right']]);

    const x = Uri.joinPath(left,'Added.ps1');
    const y = Uri.joinPath(right,'Module.psm1');
    const create = new WorkspaceEdit();
    create.createFile(x,{contents:Buffer.from('function Get-Added {}')});
    create.createFile(y,{contents:Buffer.from('function Get-ModuleItem {}')});
    assert.equal(await workspace.applyEdit(create),true);
    await observe('created',[x,y],[['Get-Added'],['Get-ModuleItem']]);
    const remove = new WorkspaceEdit();
    remove.deleteFile(x);
    remove.deleteFile(y);
    assert.equal(await workspace.applyEdit(remove),true);
    await observe('deleted',[x,y,c,d],[[],[],['Get-Saved'],['Get-Right']]);

    if (paired) {
        assert.equal(workspace.updateWorkspaceFolders(1,1),true);
        await observe('remove-root',[c,d],[[],['Get-Right']]);
        assert.equal(workspace.updateWorkspaceFolders(1,0,{uri:right}),true);
        await observe('readd-root',[c,d],[['Get-Saved'],['Get-Right']]);
        const current = await service.invokeMethod('ExecutePowerShell',['$PID'],false);
        assert.equal(Number(current.Data),pid);
        const active = await workspace.openTextDocument(c);
        const project = new WorkspaceEdit();
        project.replace(c,active.lineAt(0).range,'function Get-Projected { param($Value) $Value }\nGet-Projected 42');
        assert.equal(await workspace.applyEdit(project),true);
        assert.equal(await active.save(),true);
        await observe('projected',[c],[['Get-Projected']]);
        const [definition] = await service.GetFunctionDefinitions(c.fsPath,right.fsPath);
        assert.equal(definition.References.length,1);
        assert.equal(definition.References[0].Line,1);
        assert.equal(definition.References[0].FileName.toLowerCase(),c.fsPath.toLowerCase());
        record('references',{count:definition.References.length,line:definition.References[0].Line});
    }
}
exports.activate = context => {
    if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') return;
    const deadline = new Promise((_,reject)=>setTimeout(()=>reject(new Error('Probe deadline')),85000));
    Promise.race([run(context),deadline]).then(()=>record('done'),error=>record('failure',{message:String(error.message || error).slice(0,260)}))
        .finally(()=>vscode.commands.executeCommand('workbench.action.quit'));
};
