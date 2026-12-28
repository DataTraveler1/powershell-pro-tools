const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const {setTimeout:pause} = require('node:timers/promises');
const report = (event,details={}) => fs.appendFileSync(path.join(__dirname,'checks.jsonl'),JSON.stringify({event,...details})+'\n');
function check(ok,reason) { if(!ok) throw Error(reason); }
const started = path.join(process.env.RUNNER_TEMP,'busy.id');
const finished = path.join(process.env.RUNNER_TEMP,'idle.id');
function busy() { return fs.existsSync(started) && !fs.existsSync(finished); }
async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const {events} = require('./adapter');
    events.busy=busy;
    const {PowerShellService} = require('./powershellservice');
    const {resolvePowerShellSession:resolve} = require('./powerShellSession');
    const api=await ms.activate();
    const id=api.registerExternalExtension(context.extension.id);
    await api.waitUntilStarted(id);
    const version=await api.getPowerShellVersionDetails(id);
    const pair=await resolve(ms,id,false);
    check(pair,'pairing');
    const [terminal]=vscode.window.terminals;
    const sole=()=>vscode.window.terminals.length===1 && vscode.window.terminals[0]===terminal;
    check(sole() && await terminal.processId===pair.pid && terminal.name==='PowerShell Extension','sole verified host required');
    const create=()=>Object.assign(new PowerShellService(context),{extension:ms,registration:id,ready:()=>{}});
    const established=create();
    await established.Reconnect();
    check(events.writes.length===3&&events.writes.every(w=>w.terminal===terminal),'idle startup');
    events.writes.length=0;
    let starts=0,ends=0;
    vscode.window.onDidStartTerminalShellExecution?.(event=>{if(event.terminal===terminal) starts++;});
    vscode.window.onDidEndTerminalShellExecution?.(event=>{if(event.terminal===terminal) ends++;});
    const [folder]=vscode.workspace.workspaceFolders;
    const file=path.join(folder.uri.fsPath,'busy.ps1');
    const document=await vscode.workspace.openTextDocument(file);
    const editor=await vscode.window.showTextDocument(document);
    editor.selection=new vscode.Selection(document.lineAt(0).range.start,document.lineAt(0).range.end);
    check(!fs.existsSync(started)&&!fs.existsSync(finished),'fresh profile');
    check(sole() && vscode.window.activeTerminal===terminal && vscode.window.activeTextEditor===editor &&
        terminal.processId === pair.processId && !terminal.exitStatus && !vscode.debug.activeDebugSession,'active host precondition');
    const runSelection=vscode.commands.executeCommand('PowerShell.RunSelection');
    for(let i=0;i<140 && !fs.existsSync(started);i++) await pause(100);
    check(busy() && Number(fs.readFileSync(started,'utf8'))===pair.pid && !vscode.debug.activeDebugSession,'sleep marker');
    report('busy',{editor:vscode.version,extension:ms.packageJSON.version,runtime:version.version,starts,ends,shellIntegration:!!terminal.shellIntegration});
    let refused=false;
    try { established.SendTerminalCommand('fixture',false); } catch { refused=true; }
    report('established',{refused,requests:events.writes.length,busy:events.writes.filter(w=>w.busy).length});
    check(events.writes.every(w=>w.terminal===terminal),'connected target');
    events.writes.length=0;
    const pending=create();
    const start=Date.now();
    const trace=(label,values={})=>report(label,{ms:Date.now()-start,busy:busy(),starts,ends,...values});
    const readiness=api.waitUntilStarted(id).then(()=>trace('ready'));
    const details=api.getPowerShellVersionDetails(id).then(()=>trace('details'));
    const attempt=pending.Reconnect().then(()=>trace('returned'),()=>trace('rejected'));
    await Promise.all([runSelection,readiness,details,attempt]);
    for(let i=0;i<160 && !fs.existsSync(finished);i++) await pause(100);
    check(fs.existsSync(finished)&&Number(fs.readFileSync(finished,'utf8'))===pair.pid,'idle marker');
    await pause(650);
    const active=events.writes.filter(w=>w.busy).length;
    const unrelated=events.writes.filter(w=>w.terminal!==terminal).length;
    trace('startup',{active,total:events.writes.length,unrelated});
    check(!unrelated,'wrong startup target');
    established.registration=undefined;
    established.dispose();
    pending.dispose();
    report('done');
}
exports.activate=context=>{
    if (process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(error=>report('failure',{reason:String(error.message).slice(0,180)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
