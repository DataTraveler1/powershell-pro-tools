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
function category(error) {
    const clean=String(error||'').replace(/\x1b\[[0-9;]*m/g,'').replace(/\s+/g,' ');
    for(const [label,match] of [
        ['null-method',/null-valued|null reference/i],['host-count',/expected one visual studio code/i],
        ['remote-frame',/return to the local/i],['worker-initialization',/initialize the VS Code runspace/i],
        ['property',/property|GetValue|GetProperty/i],['runspace',/Get-Runspace/i],
        ['host-start',/StartEditorSession/i],['sdk-invoke',/\$ps.Invoke/i],['timeout',/timed out/i]
    ]) if (match.test(clean)) return label;
    return clean.length?'other':'none';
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
    const push=config.scenario==='-pushed';
    report('start',{editor:vscode.version,microsoft:config.version,enabled,version,push,mode:config.mode});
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
        $children=@(Get-Runspace | Where-Object { $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' })
        $missing=@($children | Where-Object { !$_.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic') })
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString();openChildren=$children.Count;missingHost=$missing.Count} | ConvertTo-Json -Compress`;
    async function state(stage,current=transport) {
        check(service.processId===pid && service.transport===current,'transport identity '+stage);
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
    let entered=false;
    if (push) {
        const enterResult=await command('enterSession',{session:target});
        await pause(1200);
        entered=isChild(await state('entered'));
        check(entered && enterResult,'child did not enter');
    }
    const verifyTerminal=async()=>{
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===session.terminal &&
            !session.terminal.exitStatus && await session.terminal.processId===pid,'terminal changed');
    };
    async function marker(tag) {
        await verifyTerminal();
        const file=path.join(__dirname,tag+'.txt');
        check(!fs.existsSync(file),'fresh marker');
        session.terminal.sendText("[IO.File]::WriteAllText('"+file.replace(/'/g,"''")+"',[string]$PID)",true);
        await until(()=>fs.existsSync(file) && fs.statSync(file).size>0,'missing '+tag);
        const process=Number(fs.readFileSync(file,'utf8'));
        report('marker',{tag,process});
        return process;
    }
    await verifyTerminal();
    transport.logger.destroy();
    await until(()=>service.transport!==transport,'logger did not retire');
    const began=Date.now();
    while (service.status===0 && Date.now()-began<35000) await pause(200);
    await pause(1200);
    const refused=service.status===1 && !service.transport && !service.processId;
    const automatic=service.status===2 && service.processId===pid;
    report('recovery',{refused,automatic,status:service.status,transport:!!service.transport,elapsed:Date.now()-began,error:category(service.problem)});
    const held=(await marker('held'))===(push?fixture.childPid.value:pid);
    check(held,'prompt identity changed');
    if(push) {
        await verifyTerminal();
        session.terminal.sendText("Exit-PSSession",true);
        await pause(1800);
    }
    const exited=(await marker('exited'))===pid;
    check(exited,'manual exit did not restore original process');
    // Exercise the same interactive retry entry point as the session menu, without UI automation.
    let retry=true;
    try { await service.Reconnect(undefined,true); } catch (err) {
        retry=false;
        report('retry-error',{category:category(err.message||err)});
    }
    const active=service.transport;
    const confirmed=!!(retry && active && active!==transport && active.runspace===original &&
        active.countConfirm>0 && service.status===2 && service.processId===pid);
    report('retry',{retry,confirmed,status:service.status});
    const restored=confirmed && isLocal(await state('after',active));
    await verifyTerminal();
    session.terminal.sendText("Remove-PSSession -Session $global:ProbeLocalSession -ErrorAction Stop",true);
    const usable=(await marker('clean'))===pid;
    report('done',{entered,refused,automatic,held,exited,retry,confirmed,restored,usable,passed:!!((push?refused:automatic)&&restored&&usable)});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,180)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
