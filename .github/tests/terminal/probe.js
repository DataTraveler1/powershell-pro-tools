// Observe the active PSES runspace from the bridge's private worker.
const vscode=require('vscode');
const fs=require('node:fs');
const path=require('node:path');
const {setTimeout:pause}=require('node:timers/promises');
const config=require('./case.json');
const start=Date.now();
let phase='setup';
const tape=[];
function report(event,data={}) {
    const row={event,phase,ms:Date.now()-start,...data};
    tape.push(row);
    // Only emit case IDs, process/runspace IDs, stage names and boolean observations.
    if(['start','marker','identity','done','failure','recovery','disconnect','pin','child'].includes(event))
        fs.appendFileSync(config.report,JSON.stringify(row)+'\n');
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
    report('start',{editor:vscode.version,microsoft:config.version,enabled,version,mode:config.scenario});
    await ppt.activate();
    const service=ppt.exports.fixtureService();
    await until(()=>service.status===2 && service.processId && service.transport?.runspace,'ready',50000);
    const {transport,session,processId:pid}=service;
    const original=transport.runspace;
    check(transport.countConfirm>0 && await session.terminal.processId===pid && /^[0-9a-f-]{36}$/.test(original),'initial owner');
    const output=path.join(__dirname,'session.json');
    check(!fs.existsSync(output),'fresh');
    const script=path.join(__dirname,'LocalSession.ps1').replace(/'/g,"''");
    const duplicate=config.scenario==='-duplicate';
    session.terminal.sendText("& '"+script+"'"+(duplicate?' -Duplicate':''),true);
    await until(()=>fs.existsSync(output)&&fs.statSync(output).size>0,'local child',30000);
    const fixture=JSON.parse(fs.readFileSync(output,'utf8'));
    report('child',fixture);
    const [a,b]=fixture.children;
    check(!fixture.errorId && fixture.pid===pid && fixture.runspace===original && fixture.children.length===2,'fixture identity');
    check(fixture.children.every(c=>c.state==='Opened' && c.computer==='localhost' && c.childRunspace===c.sessionRunspace &&
        c.childPid>0 && c.childPid!==pid && c.edition==='Desktop') &&
        a.sessionId!==b.sessionId && (a.name===b.name)===duplicate && a.childPid!==b.childPid &&
        a.sessionRunspace!==b.sessionRunspace,'distinct local children');
    const sessions=await service.GetSessions();
    report('inventory',{sessions});
    check(fixture.children.every(c=>sessions.filter(s=>s.Id===c.sessionId && s.Name===c.name && s.InstanceId===c.sessionRunspace && s.ConnectionId===service.sessionId).length===1),'session discovery');
    const observer=ppt.exports.repeatFixture;
    check(observer.owner && observer.registrations===1,'fresh observers');
    observer.log=report;
    const owner=observer.owner;
    const invoke=service.invokeMethod.bind(service);
    let sequence=0;
    service.invokeMethod=function(method,args,...rest){
        if(!['GetSessions','ExecuteEditorCommand'].includes(method)) return invoke(method,args,...rest);
        const op=method==='GetSessions'?method:args[0];
        const request=++sequence;
        report('request',{request,op,target:args[1],identity:args[2]});
        const call=invoke(method,args,...rest);
        call.then(r=>report('response',{request,op,ok:!r.Error,ownershipRefused:String(r.Error).includes("pinned session was re-entered"),differentSession:String(r.Error).includes("not the pinned session"),
            count:method==='GetSessions'?r.Data?.length:undefined,
            error:r.Error?String(r.Error).replace(/\s+/g,' ').slice(0,300):undefined}),
            e=>report('response',{request,op,ok:false,error:String(e.message).slice(0,150)}));
        return call;
    };
    const folder=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const documents={};
    for(const name of ['pin','other']){
        const file=path.join(folder,name+'.ps1');
        fs.writeFileSync(file,'# '+name+'\n',{flag:'wx'});
        documents[name]=await vscode.workspace.openTextDocument(vscode.Uri.file(file));
    }
    async function activate(name){
        const doc=documents[name];
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        await until(()=>vscode.window.activeTextEditor?.document===doc,'activate '+name);
        await pause(800);
        await until(()=>!observer.pending,'callbacks still pending',30000);
        await owner.pins.pending;
        await pause(500);
        check(vscode.window.activeTextEditor?.document===doc && !observer.pending,'settled editor');
    }
    await activate('other');
    await activate('pin');
    function blocked(){
        try { service.checkPrompt(session.terminal); return false; } catch { return true; }
    }
    // VS Code can briefly clear the editor. Count that notification separately.
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(editor=>{
        report('active-editor',{routing:service.sessionRouting,visible:observer.visible,pending:owner._statusBarItem.text.includes('$(sync~spin)'),blocked:blocked(),file:editor?.document.uri.path.split('/').pop()});
    }));
    const inspect=`
        $r = Get-Runspace | Where-Object { $_.InstanceId -eq [guid]'${original}' }
        $h = $r.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($r)
        $internal = $h.GetType().GetField('_internalHost',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($h)
        $children=@(Get-Runspace | Where-Object { $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' })
        $missing=@($children | Where-Object { !$_.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic') })
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString();openChildren=$children.Count;missingHost=$missing.Count} | ConvertTo-Json -Depth 4 -Compress`;
    async function state(stage,current=service.transport) {
        check(service.processId===pid && service.transport===current,'transport identity '+stage);
        const result=await service.invokeMethod('ExecutePowerShell',[inspect],false);
        check(!result.Error && !!result.Data,'host introspection '+stage);
        const info=JSON.parse(result.Data);
        const file=vscode.window.activeTextEditor?.document;
        report('identity',{stage,pid:info.pid,selected:info.selected,pushed:info.pushed});
        const mapped=owner.pins.pins.get(file?.uri.toString());
        const selected=fixture.children.find(c=>c.sessionRunspace===info.selected);
        check(info.pid===pid && (selected || info.selected===original),'unexpected frame');
        const snapshot={stage,...info,editor:path.basename(file.fileName),selectedName:selected?.name||'local',
            mapped:mapped?.Name||null,mappedId:mapped?.Id||null,mappings:owner.pins.pins.size,
            flag:!!owner.pins.owned,owned:owner.pins.owned?.InstanceId,registrations:observer.registrations,
            routing:service.sessionRouting,blocked:blocked(),action:owner._statusBarItem.command,visible:observer.visible,status:owner._statusBarItem.text};
        report('state',snapshot);
        return snapshot;
    }
    function isLocal(s){return s.selected===original && s.remote===false && s.pushed===false;}
    function isChild(s,child){return s.selected===child.sessionRunspace && s.remote===true && s.pushed===true;}
    function active(s,child){return isChild(s,child) && s.flag && s.visible && s.status.endsWith(' '+child.name)
        && s.owned===child.sessionRunspace && s.mappedId===child.sessionId && s.mappings===1;}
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
    async function pin(child,stage){
        phase=stage;
        observer.next=child.sessionId;
        const before=observer.registrations;
        const ok=await command('pinSession');
        await pause(700);
        const s=await state(stage);
        const applied=ok && active(s,child) && observer.registrations===before && before===1;
        report('pin',{requested:child.name,ok,applied,registrations:s.registrations});
        return {s,applied};
    }
    const verifyTerminal=async()=>{
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===session.terminal &&
            !session.terminal.exitStatus && await session.terminal.processId===pid,'terminal changed');
        check(vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions')===enabled,'persistence changed');
    };
    async function marker(tag,child){
        const file=path.join(__dirname,tag+'.txt');
        const expected=child?.childPid||pid;
        const expectedGuid=child?.serverRunspace||original;
        await verifyTerminal();
        check(!fs.existsSync(file),'fresh marker '+tag);
        session.terminal.sendText("[IO.File]::WriteAllText('"+file.replace(/'/g,"''")+"',([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()))",true);
        await until(()=>fs.existsSync(file)&&fs.statSync(file).size>0,'missing marker '+tag,20000);
        const [raw,actualGuid]=fs.readFileSync(file,'utf8').split('|');
        const received=Number(raw);
        report('marker',{tag,expected,received,expectedGuid,actualGuid});
        check(received===expected && actualGuid===expectedGuid,'prompt and frame disagree '+tag);
        await pause(400);
    }
    function cleared() {
        return !owner.pins.owned && !owner.pins.pins.size && !observer.visible &&
            !owner.available.length && !service.sessionRouting && !owner._statusBarItem.text;
    }
    const started=Date.now();
    const cycles=12;
    let previous=transport;
    for(let cycle=1;cycle<=cycles;cycle++){
        const child=cycle%2?a:b;
        await verifyTerminal();
        const generation=service.sessionId;
        const stale=(await service.GetSessions()).find(x=>x.Id===child.sessionId);
        check(stale && stale.InstanceId===child.sessionRunspace && stale.ConnectionId===generation,'initial target');
        const before=tape.length;
        check((await pin(child,'pin-'+cycle)).applied,'pin '+cycle);
        await marker('entered-'+cycle,child);
        await pause(800);
        phase='loss-'+cycle;
        const loss=Date.now();
        check(service.transport===previous && service.status===2 && service.processId===pid,'lost contact before test');
        previous.logger.destroy();
        await until(()=>service.transport!==previous,'logger did not retire');
        await until(()=>service.status!==0,'recovery timed out',65000);
        const refusalMs=Date.now()-loss;
        const refused=service.status===1 && !service.transport && !service.processId;
        report('disconnect',{cycle,refused,refusalMs,cleared:cleared(),generation:service.sessionId});
        check(refused && cleared() && service.sessionId!==generation,'unsafe automatic recovery');
        await pause(900);
        await marker('held-'+cycle,child);
        phase='return-'+cycle;
        await verifyTerminal();
        session.terminal.sendText('Exit-PSSession',true);
        await pause(1700);
        await marker('exited-'+cycle);
        check(service.status===1 && !service.transport && !service.processId,'unexpected reconnection before retry');
        const retry=Date.now();
        // Exercise the same interactive Retry entry point as the session menu.
        await service.Reconnect(undefined,true);
        const active=service.transport;
        const retryMs=Date.now()-retry;
        check(active && previous!==active && active.runspace===original && active.countConfirm>0 &&
            service.status===2 && service.processId===pid && service.session.terminal===session.terminal,'retry did not confirm original runspace');
        let staleRejected=false;
        try {await service.EnterSession(stale);}
        catch(error){staleRejected=String(error.message).includes('session changed');}
        check(staleRejected,'old session target accepted');
        const fresh=await service.GetSessions();
        check(fixture.children.every(c=>fresh.filter(s=>s.Id===c.sessionId && s.InstanceId===c.sessionRunspace &&
            s.ConnectionId===service.sessionId).length===1),'missing child after retry');
        phase='navigate-'+cycle;
        await activate('other');
        await activate('pin');
        const final=await state('after-'+cycle);
        check(isLocal(final) && cleared() && observer.registrations===1,'lost local identity or retained old pin');
        await marker('restored-'+cycle);
        const rows=tape.slice(before);
        const requests=rows.filter(x=>x.event==='request' && (x.op==='Enter'||x.op==='Exit'));
        const callbacks=rows.filter(x=>x.event==='callback' && x.file).length;
        check(callbacks===2 && requests.length===1 && requests[0].op==='Enter' &&
            requests[0].identity===child.sessionRunspace,'duplicate callback or unexpected routing');
        report('recovery',{cycle,child:child.name,generation,restoredGeneration:service.sessionId,refused,refusalMs,
            retryMs,staleRejected,requests:requests.length,callbacks,pid,runspace:active.runspace,registrations:observer.registrations});
        previous=active;
        await pause(Math.max(250,started+cycle*15000-Date.now()));
    }
    await pause(1000);
    await verifyTerminal();
    const allRoutes=tape.filter(x=>x.event==='request' && (x.op==='Enter'||x.op==='Exit'));
    check(allRoutes.length===cycles && allRoutes.every(x=>x.op==='Enter'),'unexpected late routing');
    const connected=service.status===2 && service.processId===pid && service.transport===previous;
    const matched=tape.filter(x=>x.event==='marker').length===4*cycles;
    check(connected && matched && cleared() && observer.registrations===1,'final identity');
    report('done',{measured:true,connected,marker:matched,matched,cycles,registrations:observer.registrations,
        elapsed:Date.now()-started,runspace:original,pid});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).replace(/[^a-zA-Z0-9 -]/g,'').slice(0,60)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
