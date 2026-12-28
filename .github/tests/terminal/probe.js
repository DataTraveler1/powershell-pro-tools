// This fixture uses only normal active editor and document reads in its own disposable window.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const {setTimeout: pause} = require('node:timers/promises');
const config = require('./case.json');
const start = Date.now();
function report(event,data={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,ms:Date.now()-start,...data})+'\n');
}
function check(value,name) {
    if (!value) throw new Error(name);
}
async function until(fn,name,limit=30000) {
    const end=Date.now()+limit;
    do { if(await fn())return; await pause(125); } while(Date.now()<end);
    throw new Error(name);
}
async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    check(ms && ppt && ms.packageJSON.version===config.version && enabled===config.enabled,'disposable profile');
    const api=await ms.activate();
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await api.waitUntilStarted(id);
    const version=(await api.getPowerShellVersionDetails(id)).version;
    report('start',{editor:vscode.version,microsoft:config.version,enabled,version});
    await ppt.activate();
    const service=ppt.exports.fixtureService();
    const folder=vscode.workspace.workspaceFolders[0].uri;
    const files={};
    async function select(tag,column) {
        const doc=await vscode.workspace.openTextDocument(vscode.Uri.joinPath(folder,tag+'.txt'));
        check(doc.getText()==='fixture-'+tag,'fixture document');
        files[tag]=doc;
        await vscode.window.showTextDocument(doc,{viewColumn:column,preview:false,preserveFocus:false});
        await until(()=>vscode.window.activeTextEditor?.document===doc,'editor selection');
    }
    async function ready(stage,prior) {
        await until(()=>service.status===2 && service.processId && service.transport?.runspace &&
            (!prior || service.transport!==prior.transport),'ready '+stage,50000);
        const transport=service.transport, pid=service.processId, runspace=transport.runspace;
        const process=await service.session.terminal.processId;
        check(pid===process && transport.countConfirm>0,'confirmed '+stage);
        check(Number((await service.invokeMethod('ExecutePowerShell',['$PID'],false)).Data)===pid,'PID '+stage);
        report('ready-check',{stage,pid,runspace,workspaceAdds:service.countAddWorkspaceFolder});
        return {transport,pid,runspace};
    }
    async function read(step,pair) {
        const output=path.join(__dirname,step+'.json');
        const script=path.join(__dirname,'ReadFixture.ps1').replace(/'/g,"''");
        check(service.processId===pair.pid && service.transport===pair.transport,'owner '+step);
        check(!fs.existsSync(output),'fresh result '+step);
        const active=step==='capture'?'alpha':'beta';
        check(vscode.window.activeTextEditor?.document===files[active],'active document '+step);
        service.SendTerminalCommand("& '"+script+"' -Step "+step);
        await until(()=>fs.existsSync(output)&&fs.statSync(output).size>0,'result '+step,25000);
        const info=JSON.parse(fs.readFileSync(output,'utf8'));
        report('sample',info);
        check(info.step===step&&!info.failure && info.pid===pair.pid && info.runspace===pair.runspace,'reader '+step);
        if (step!=='capture'&&step!=='rebound')
            check(info.currentDoc==='beta'&&info.currentEditor==='beta','live reference '+step);
        return info;
    }
    const original=await ready('initial');
    await select('alpha',vscode.ViewColumn.One);
    const first=await read('capture',original);
    check(first.alphaHeld && first.doc==='alpha' && first.editor==='alpha','original reference');
    await select('beta',vscode.ViewColumn.Two);
    const before=await read('before',original);
    check(before.doc==='alpha' && before.editor==='alpha','ordinary selection change');
    const confirmations=original.transport.countConfirm;
    await service.Reconnect();
    check(service.transport===original.transport && service.transport.countConfirm===confirmations+1,'ordinary reconnect');
    const control=await read('confirmed',original);
    check(control.doc==='alpha'&&control.editor==='alpha','ordinary reconnect references');

    // Reuse the logger loss transition from the live session regression suite.
    original.transport.logger.destroy();
    const again=await ready('same-process',original);
    check(again.pid===original.pid && again.runspace===original.runspace,'same-process recovery');
    const stale=await read('rebound',again);
    const fresh=await read('fresh',again);
    const after=await read('after',again);
    check(stale.alphaHeld && fresh.alphaHeld && after.alphaHeld,'held references survive rebootstrap');
    const changed=[stale,fresh,after].some(sample=>sample.doc==='beta'||sample.editor==='beta');
    report('lifetime',{ordinary:true,changed,oldRead:stale.doc,afterFresh:fresh.doc,repeated:after.doc});

    await vscode.commands.executeCommand('PowerShell.RestartSession');
    await api.waitUntilStarted(id);
    const replacement=await ready('replacement',again);
    check(replacement.pid!==again.pid && replacement.runspace!==again.runspace,'replacement identity');
    await select('beta',vscode.ViewColumn.Two);
    const final=await read('replacement',replacement);
    check(!final.alphaHeld && final.doc==='missing' && final.editor==='missing','new runspace isolation');
    for(const [tag,doc] of Object.entries(files)) {
        check(!doc.isDirty&&!doc.isClosed && doc.getText()==='fixture-'+tag,'unchanged fixture '+tag);
    }
    report('done',{changed,isolated:true});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,200)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
