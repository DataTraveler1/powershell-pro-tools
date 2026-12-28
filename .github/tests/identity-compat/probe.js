const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const {setTimeout:pause} = require('node:timers/promises');
const report = (event,details={}) => fs.appendFileSync(path.join(__dirname,'checks.jsonl'),JSON.stringify({event,...details})+'\n');
function check(ok, reason) { if (!ok) throw Error(reason); }
let step = 'start';
async function run(context) {
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const {events} = require('./adapter');
    const {PowerShellService,SessionStatus} = require('./powershellservice');
    const {resolvePowerShellSession:resolve} = require('./powerShellSession');
    const api = await ms.activate();
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await api.waitUntilStarted(id);
    const modern = typeof api.getLogUri === 'function';
    const version = await api.getPowerShellVersionDetails(id);
    report('ready',{editor:vscode.version,microsoft:ms.packageJSON.version,runtime:version.version,modern});
    check(modern === (ms.packageJSON.version !== '2024.4.0'),'API');
    function createService() {
        return Object.assign(new PowerShellService(context),{extension:ms,registration:id,ready:()=>{}});
    }
    function closeService(service) {
        service.registration = undefined;
        service.dispose();
    }
    let established;
    async function phase(moment) {
        step = moment;
        const terminals = vscode.window.terminals.filter(t=>t.name === 'PowerShell Extension');
        check(terminals.length === 1,'ambiguous');
        const terminal = terminals[0];
        const pid = await terminal.processId;
        events.picks.length = events.writes.length = 0;
        const automatic = await resolve(ms,id,false);
        const prompted = events.picks.length;
        const chosen = automatic || await resolve(ms,id,true);
        report('resolution',{moment,automatic:!!automatic,interactive:events.picks.length,pidMatch:chosen?.pid===pid});
        check(!prompted && !!automatic === modern && chosen?.pid===pid,'pairing');

        // Exercise the original connect path, including registration readiness
        // and module checks. All terminal writes and transport I/O are doubles.
        const service = createService();
        await service.Reconnect(undefined,!modern);
        const unrelated = events.writes.filter(w=>w.terminal!==terminal).length;
        const debug = events.writes.filter(w=>w.debug).length;
        report('dispatch',{moment,unrelated,debug,requested:events.writes.length});
        check(!unrelated && events.writes.length===3,'dispatch');
        if (moment === 'restart') established=service;
        else closeService(service);
        return pid;
    }
    const before = await phase('initial');
    await vscode.commands.executeCommand('PowerShell.RestartSession');
    await api.waitUntilStarted(id);
    await pause(1000);
    const after = await phase('restart');
    check(before !== after,'PID not replaced');
    step = 'debug launch';
    const [folder] = vscode.workspace.workspaceFolders;
    const file = path.join(folder.uri.fsPath,'debug.id');
    const launched = await vscode.debug.startDebugging(folder,{
        name:'PowerShell identity smoke',type:'PowerShell',request:'launch',
        script:path.join(folder.uri.fsPath,'debug.ps1'),cwd:folder.uri.fsPath,
        createTemporaryIntegratedConsole:false
    });
    check(launched,'launch');
    for (let attempt=0;attempt<150 && !fs.existsSync(file);attempt++) await pause(120);
    const same = fs.existsSync(file) && Number(fs.readFileSync(file,'utf8'))===after;
    report('busy',{same,active:vscode.debug.activeDebugSession?.type});
    check(same,'debug host');
    step = 'busy command';
    events.writes.length=0;
    let rejected = false;
    try { established.SendTerminalCommand('fixture',false); } catch (error) { rejected=/debugging/.test(error.message); }
    report('established',{requests:events.writes.length,active:!!vscode.debug.activeDebugSession,rejected});
    check(rejected && !events.writes.length && !!vscode.debug.activeDebugSession,'debugging input');
    closeService(established);
    events.writes.length=0;
    step = 'busy activation';
    const pending = createService();
    const start = Date.now();
    const trace = (label,details={})=>report(label,{elapsed:Date.now()-start,active:!!vscode.debug.activeDebugSession,...details});
    const timing = api.waitUntilStarted(id).then(()=>trace('api-ready'));
    const identity = resolve(ms,id,false).then(value=>trace('resolved',{match:value?.pid===after}));
    const connection = pending.Reconnect(undefined,!modern).then(()=>trace('attempt'),()=>trace('rejected'));
    for (let attempt=0;attempt<150 && vscode.debug.activeDebugSession;attempt++) await pause(120);
    check(!vscode.debug.activeDebugSession,'debug finish');
    await Promise.all([timing,identity,connection]);
    for(let i=0;i<30 && pending.status!==SessionStatus.Connected;i++) await pause(125);
    const unrelated = events.writes.filter(w=>w.terminal!==vscode.window.terminals.find(t=>t.name==='PowerShell Extension')).length;
    const debug = events.writes.filter(w=>w.debug).length;
    const total = events.writes.length;
    trace('dispatch',{moment:'debug',total,debug,unrelated,connected:pending.status===SessionStatus.Connected});
    check(!unrelated && !debug && total===(modern?3:0),'dispatch');
    check((pending.status===SessionStatus.Connected)===modern,'resume');
    closeService(pending);
    await phase('idle');
    report('done');
}
exports.activate = context => {
    if (process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(error=>report('failure',{step,reason:String(error.message).slice(0,230)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
