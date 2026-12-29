// Fresh disposable window. All child PowerShell processes are local and empty.
const vscode=require('vscode');
const fs=require('node:fs');
const path=require('node:path');
const {setTimeout:pause}=require('node:timers/promises');
const config=require('./case.json');
const start=Date.now();
let stage='start';
function report(event,data={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,stage,ms:Date.now()-start,...data})+'\n');
}
function check(value,name) { if (!value) throw new Error(name); }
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
    const scenario=config.scenario;
    report('start',{editor:vscode.version,microsoft:config.version,enabled,version,scenario,extensionPid:process.pid});
    const {service,pin}=await ppt.activate();
    check(service && pin,'observer');
    const connected=()=>service.status===2 && service.processId && service.transport?.runspace;
    await until(connected,'ready',50000);
    const folder=vscode.workspace.workspaceFolders[0].uri;
    const open=file=>vscode.workspace.openTextDocument(vscode.Uri.joinPath(folder,file));
    const pinned=await open('pinned.ps1'), local=await open('local.ps1');
    const names=editor=>editor?.document===pinned?'pinned':editor?.document===local?'local':'other';
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(editor=>report('focus',{document:names(editor)})));
    const calls=[];
    const invoke=service.invokeMethod.bind(service);
    service.invokeMethod=async function(method,args,...rest) {
        if(method!=='ExecuteEditorCommand') return invoke(method,args,...rest);
        const item={operation:args[0],value:args[1],instance:args[2],pid:service.processId,stage};
        calls.push(item);
        report('attempt',item);
        try {
            const result=await invoke(method,args,...rest);
            item.ok=!result.Error;
            if(result.Error) item.reason=String(result.Error).replace(/\s+/g,' ').slice(0,160);
            return result;
        } catch(error) {
            item.ok=false;
            item.reason=String(error.message||error).slice(0,160);
            throw error;
        } finally { report('dispatch',item); }
    };
    function stored() {
        const old=pin.pins.pins.get(pinned.uri.toString());
        return {storedId:old?.Id,storedName:old?.Name,count:pin.pins.pins.size,
            flag:!!pin.pins.owned,bar:pin._statusBarItem.text};
    }
    async function settle() {
        await pause(1000);
        await until(()=>calls.every(x=>typeof x.ok==='boolean'),'unfinished editor command',20000);
        await pause(400);
    }
    async function show(doc,label) {
        stage=label;
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        await until(()=>vscode.window.activeTextEditor?.document===doc,'show '+label);
        await settle();
    }
    async function command(name,label) {
        stage=label;
        await vscode.commands.executeCommand('poshProTools.'+name);
        await settle();
    }
    async function owner() {
        const {session,transport,processId:pid}=service;
        check(connected() && /^[0-9a-f-]{36}$/.test(transport.runspace),'owner identity');
        const terminal=session.terminal;
        check(vscode.window.terminals.includes(terminal) && !terminal.exitStatus && await terminal.processId===pid,'terminal identity');
        const runspace=transport.runspace;
        report('owner',{pid,runspace,extensionPid:process.pid,generation:service.sessionId,active:names(vscode.window.activeTextEditor),...stored()});
        return {session,transport,pid,terminal,runspace};
    }
    async function child(current,label) {
        stage='child-'+label;
        const output=path.join(__dirname,label+'.json');
        check(!fs.existsSync(output) && service.processId===current.pid && current.terminal===service.session.terminal,'fresh child');
        const script=path.join(__dirname,'LocalSession.ps1').replace(/'/g,"''");
        current.terminal.sendText("& '"+script+"' -Label "+label,true);
        await until(()=>fs.existsSync(output)&&fs.statSync(output).size>0,'local child',30000);
        const fixture=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',fixture);
        check(fixture.pid===current.pid && fixture.runspace===current.runspace && fixture.initialState==='Opened' &&
            fixture.childPid.PSComputerName==='localhost' && fixture.childPid.RunspaceId===fixture.sessionRunspace &&
            fixture.childPid.value>0 && fixture.childPid.value!==current.pid && fixture.childEdition==='Desktop','child identity');
        const sessions=await service.GetSessions();
        report('sessions',{sessions});
        check(sessions.length===1 && sessions[0].Id===fixture.sessionId && sessions[0].Name===fixture.name,'session discovery');
        const selection=sessions[0];
        check(selection.InstanceId===fixture.sessionRunspace && selection.ConnectionId===service.sessionId,'discovery identity');
        return {...fixture,selection};
    }
    async function state(current,fixture) {
        check(service.processId===current.pid && service.transport===current.transport,'transport ownership');
        const inspect=`
        $r = Get-Runspace | Where-Object { $_.InstanceId -eq [guid]'${current.runspace}' }
        $h = $r.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($r)
        $internal = $h.GetType().GetField('_internalHost',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($h)
        $children=@(Get-Runspace | Where-Object { $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' })
        $missing=@($children | Where-Object { !$_.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic') })
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString();openChildren=$children.Count;missingHost=$missing.Count} | ConvertTo-Json -Compress`;
        const result=await service.invokeMethod('ExecutePowerShell',[inspect],false);
        check(!result.Error && !!result.Data,'host introspection');
        const info=JSON.parse(result.Data);
        const atLocal=info.selected===current.runspace && info.remote===false && info.pushed===false;
        const atChild=!!(fixture && info.selected===fixture.sessionRunspace && info.remote===true && info.pushed===true);
        report('state',{...info,atLocal,atChild,active:names(vscode.window.activeTextEditor),...stored()});
        check(info.pid===current.pid && (atLocal||atChild),'unexpected active frame');
        return {atLocal,atChild,...stored()};
    }

    await show(pinned,'open-pinned');
    const first=await owner();
    check((await state(first)).atLocal,'start local');
    const original=await child(first,'Original');
    await command('pinSession','pin');
    const initial=await state(first,original);
    check(initial.atChild && initial.flag && initial.count===1 && initial.storedId===original.sessionId,'pin did not enter');
    await show(local,'away');
    check((await state(first,original)).atLocal,'exit original');
    await show(pinned,'return-before');
    check((await state(first,original)).atChild,'return original');
    if (scenario==='control') {
        await command('unpinSession','unpin');
        const unpinned=await state(first,original);
        check(unpinned.atChild && !unpinned.flag && !unpinned.count && !unpinned.bar,'release ownership on unpin');
        await command('exitSession','explicit-exit');
        check((await state(first,original)).atLocal,'explicit exit after unpin');
    }
    if (scenario!=='active') {
        await show(local,'leave-before-restart');
        const away=await state(first,original);
        check(away.atLocal && !away.flag && away.count===(scenario==='control'?0:1),'pin before restart');
    }
    stage='restart';
    const boundary=calls.length;
    await vscode.commands.executeCommand('PowerShell.RestartSession');
    await api.waitUntilStarted(id);
    await until(()=>connected() && service.transport!==first.transport && service.processId!==first.pid,'restart recovery',60000);
    await settle();
    const second=await owner();
    check(first.terminal!==second.terminal && first.runspace!==second.runspace && first.pid!==second.pid,'not replaced');
    const after=await state(second);
    check(after.atLocal && !after.flag && !after.count && !after.bar,'pins and status must retire on replacement');
    check((await service.GetSessions()).length===0,'nonempty replacement');
    const replacement=scenario!=='empty' ? await child(second,'Replacement') : undefined;
    if (replacement) check(original.sessionRunspace!==replacement.sessionRunspace,'child not replaced');
    const reused=!!replacement && original.sessionId===replacement.sessionId;
    check(!replacement || (reused && original.name!==replacement.name),'exercise slot reuse');
    if(scenario==='active') await show(local,'leave-after-restart');
    await show(pinned,'return-after');
    const end=await state(second,replacement);
    // Confirm where a harmless explicit command actually runs, independently
    // of both the status bar and the scheduler's reported frame.
    const proof=path.join(__dirname,'prompt.txt');
    check(!fs.existsSync(proof) && second.terminal===service.session.terminal &&
        await second.terminal.processId===second.pid,'terminal for marker');
    second.terminal.sendText("[IO.File]::WriteAllText('"+proof.replace(/'/g,"''")+"',[string]$PID)",true);
    await until(()=>fs.existsSync(proof) && fs.statSync(proof).size>0,'prompt marker');
    const promptPid=Number(fs.readFileSync(proof,'utf8'));
    report('marker',{promptPid,editorPid:second.pid,childPid:replacement?.childPid.value});
    check(promptPid===(end.atChild?replacement.childPid.value:second.pid),'physical prompt disagrees with scheduler');
    const events=calls.slice(boundary);
    const entered=events.some(x=>x.operation==='Enter' && x.ok);
    const stale=events.filter(x=>x.operation==='Enter' && x.value===original.sessionId);
    const rejected=events.filter(x=>x.ok===false);
    const safe=end.atLocal && !end.flag && !end.count && !events.length;
    const outcome=end.atChild?'entered-other-child':safe?'local-cleared':
        rejected.length?'command-error':end.flag?'stale-pushed-flag':end.count?'stale-record':'unexpected-operation';
    const result={scenario,enabled,promptPid,replaced:true,originalId:original.sessionId,newId:replacement?.sessionId,reused,
        distinctNames:!!replacement && original.name!==replacement.name,statusText:end.bar,
        staleAttempts:stale.length,errors:rejected.length,requests:events.length,entered,atChild:end.atChild,
        flag:end.flag,retained:!!end.count,staleFlagOnRestart:after.flag,originalPinOnRestart:after.count===1,
        safe,outcome};
    report('observation',result);
    check(safe && !end.bar && promptPid===second.pid,'automatic transition after replacement');

    if(scenario==='collision') {
        stage='defenses';
        const previous=calls.length;
        for(const op of ['EnterSession','ExitSession','RemoveSession']) {
            let rejected=false;
            try { await service[op](original.selection); } catch { rejected=true; }
            check(rejected && calls.length===previous,'stale client '+op);
        }
        result.staleClientBlocked=true;

        // Bypass the client's connection check with a prior real runspace GUID.
        // The active process issued the same integer to an unrelated child.
        async function refuse(op,shouldBePushed) {
            const reply=await invoke('ExecuteEditorCommand',[op,original.sessionId,original.sessionRunspace,Date.now()+10000],false);
            const current=await state(second,replacement);
            report('guard',{op,rejected:!!reply.Error,stillLocal:current.atLocal,stillChild:current.atChild});
            check(reply.Error && (shouldBePushed?current.atChild:current.atLocal),'unverified host '+op);
        }
        await refuse('Enter',false);
        await refuse('RemoveSession',false);
        check((await service.GetSessions())[0]?.InstanceId===replacement.sessionRunspace,'wrong removal');
        await service.ExitSession(replacement.selection);
        check((await state(second,replacement)).atLocal,'already local automatic exit');
        await service.EnterSession(replacement.selection);
        check((await state(second,replacement)).atChild,'valid entry');
        await refuse('Exit',true);
        let blocked=false;
        try { await service.GetSessions(); } catch { blocked=true; }
        check(blocked,'unavailable session list must not masquerade as empty');
        const guarded=path.join(__dirname,'guarded.txt');
        check(!fs.existsSync(guarded) && service.session.terminal===second.terminal && await second.terminal.processId===second.pid,'guarded terminal');
        second.terminal.sendText("[IO.File]::WriteAllText('"+guarded.replace(/'/g,"''")+"',[string]$PID)",true);
        await until(()=>fs.existsSync(guarded) && fs.statSync(guarded).size>0,'guarded marker');
        result.preservedPid=Number(fs.readFileSync(guarded,'utf8'));
        check(result.preservedPid===replacement.childPid.value,'wrong exit affected actual prompt');
        await service.ExitSession();
        check((await state(second,replacement)).atLocal,'explicit exit');
        await service.RemoveSession(replacement.selection);
        check((await service.GetSessions()).length===0,'scoped removal');
        result.hostGuards=true;
    }
    if(scenario==='control') {
        const previous=calls.length;
        await command('pinSession','new-pin');
        const fresh=await state(second,replacement);
        check(fresh.atChild && fresh.flag && fresh.storedName===replacement.name,'new pin after restart');
        await show(local,'new-exit');
        const current=await state(second,replacement);
        check(current.atLocal && !current.flag && !current.bar,'exit replacement');
        const actions=calls.slice(previous);
        check(actions.map(e=>e.operation).join(',')==='Enter,Exit' &&
              actions.every(e=>e.ok && e.instance===replacement.sessionRunspace),'duplicate or unscoped transition');
        result.freshPin=true;
    }
    report('done',{...result,passed:true});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,200)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
