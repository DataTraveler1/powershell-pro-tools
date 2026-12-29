// Observe the active PSES runspace from the bridge's private worker.
const vscode=require('vscode');
const fs=require('node:fs');
const path=require('node:path');
const {setTimeout:pause}=require('node:timers/promises');
const config=require('./case.json');
const start=Date.now();
function report(event,data={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,ms:Date.now()-start,...data})+'\n');
}
function check(value,name) {
    if (!value) throw new Error(name);
}
async function until(fn,name,limit=15000) {
    const end=Date.now()+limit;
    do { if(await fn())return; await pause(100); } while(Date.now()<end);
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
    await until(()=>service.status===2 && service.processId && service.transport?.runspace,'ready',50000);
    const {transport,session,processId:pid}=service;
    const original=transport.runspace;
    check(transport.countConfirm>0 && await session.terminal.processId===pid && /^[0-9a-f-]{36}$/.test(original),'initial owner');
    const output=path.join(__dirname,'session.json');
    check(!fs.existsSync(output),'fresh');
    const script=path.join(__dirname,'LocalSession.ps1').replace(/'/g,"''");
    session.terminal.sendText("& '"+script+"'",true);
    await until(()=>fs.existsSync(output)&&fs.statSync(output).size>0,'local child',30000);
    const fixture=JSON.parse(fs.readFileSync(output,'utf8'));
    report('child',fixture);
    check(fixture.pid===pid && fixture.runspace===original && fixture.initialState==='Opened' &&
        fixture.childPid.PSComputerName==='localhost' && fixture.childPid.RunspaceId===fixture.sessionRunspace &&
        fixture.childPid.value>0 && fixture.childPid.value!==pid && fixture.childEdition==='Desktop','child identity');
    const sessions=await service.GetSessions();
    const target=sessions.find(x=>x.Id===fixture.sessionId);
    check(target && Number.isSafeInteger(target.Id),'session discovery');
    const inspect=`
        $r = Get-Runspace | Where-Object { $_.InstanceId -eq [guid]'${original}' }
        $h = $r.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($r)
        $internal = $h.GetType().GetField('_internalHost',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($h)
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString()} | ConvertTo-Json -Compress`;
    async function state(stage) {
        check(service.processId===pid && service.transport===transport,'transport identity '+stage);
        const result=await service.invokeMethod('ExecutePowerShell',[inspect],false);
        check(!result.Error && !!result.Data,'host introspection '+stage);
        const info=JSON.parse(result.Data);
        report('state',{stage,...info});
        check(info.pid===pid && [original,fixture.sessionRunspace].includes(info.selected),'unrecognized runspace');
        return info;
    }
    function isLocal(s) {return s.selected===original && s.remote===false && s.pushed===false;}
    function isChild(s) {return s.selected===fixture.sessionRunspace && s.remote===true && s.pushed===true;}
    async function command(name,...args) {
        try {
            await vscode.commands.executeCommand('poshProTools.'+name,...args);
            report('command',{name,ok:true});
            return true;
        } catch (e) {
            report('command',{name,ok:false,message:String(e.message||e).slice(0,180)});
            return false;
        }
    }
    check(isLocal(await state('before')),'local before');
    const enterResult=await command('enterSession',{session:target});
    await pause(1200);
    const entered=isChild(await state('entered'));
    let refused=false;
    if (entered) {
        const blocked=await service.invokeMethod('ExecuteEditorCommand',['History','fixture', '', Date.now()+10000],false);
        refused=!!blocked.Error && /Return to the local PowerShell session first/.test(blocked.Error);
        report('local-only',{refused});
    }
    const exitResult=entered && await command('exitSession');
    await pause(1200);
    const exited=isLocal(await state('after'));
    if(exited) {
        const finish=path.join(__dirname,'finish.txt').replace(/'/g,"''");
        session.terminal.sendText("Remove-PSSession -Session $global:ProbeLocalSession -ErrorAction Stop; [IO.File]::WriteAllText('"+finish+"',[string]$PID)",true);
        await until(()=>fs.existsSync(finish) && Number(fs.readFileSync(finish,'utf8'))===pid,'local prompt');
    }
    report('done',{entered,exited,enterResult,exitResult,refused,passed:!!(entered&&exited&&enterResult&&exitResult&&refused)});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,180)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
