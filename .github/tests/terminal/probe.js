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
    if(['start','marker','identity','done','failure'].includes(event))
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
    const helper=path.join(__dirname,'ProbeFrameIdentity.cs').replace(/'/g,"''");
    const load=await service.invokeMethod('ExecutePowerShell',[
        "Add-Type -Path '"+helper+"' -ErrorAction Stop; [bool]('ProbeFrameIdentity' -as [type])"
    ],false);
    check(!load.Error && load.Data==='True','load identity observer');
    const inspect=`
        $r = Get-Runspace | Where-Object { $_.InstanceId -eq [guid]'${original}' }
        $h = $r.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($r)
        $internal = $h.GetType().GetField('_internalHost',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($h)
        $identity=[ProbeFrameIdentity]::Sample($internal)
        $children=@(Get-Runspace | Where-Object { $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' })
        $missing=@($children | Where-Object { !$_.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic') })
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString();openChildren=$children.Count;missingHost=$missing.Count; identity=$identity} | ConvertTo-Json -Depth 4 -Compress`;
    async function state(stage,current=transport) {
        check(service.processId===pid && service.transport===current,'transport identity '+stage);
        const result=await service.invokeMethod('ExecutePowerShell',[inspect],false);
        check(!result.Error && !!result.Data,'host introspection '+stage);
        const info=JSON.parse(result.Data);
        const file=vscode.window.activeTextEditor?.document;
        report('identity',{stage,pid:info.pid,selected:info.selected,pushed:info.pushed,...info.identity});
        check(info.identity?.present && info.identity.sameHost,'unverified CurrentRunspace identity');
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
    async function exit(stage){
        phase=stage;
        check(await command('exitSession'),'explicit exit command');
        await pause(700);
        const s=await state(stage);
        check(isLocal(s) && !s.flag && !s.visible && !s.status && !s.action && !s.routing && !s.blocked,'explicit exit and recovery');
    }
    check((await pin(a,'first')).applied,'first pin');
    const scenario=config.scenario;
    async function connected(){
        return service.status===2 && service.processId===pid && service.transport===transport &&
            session.terminal===vscode.window.terminals[0] && vscode.window.terminals.length===1 &&
            !session.terminal.exitStatus && await session.terminal.processId===pid;
    }
    async function send(value){
        check(await connected(),'disconnected before prompt command');
        session.terminal.sendText(value,true);
    }
    async function marker(tag,s){
        const file=path.join(__dirname,tag+'.txt');
        const expected=fixture.children.find(c=>c.sessionRunspace===s.selected)?.childPid||pid;
        check(!fs.existsSync(file),'fresh marker '+tag);
        await send("[IO.File]::WriteAllText('"+file.replace(/'/g,"''")+"',[string]$PID)");
        await until(()=>fs.existsSync(file)&&fs.statSync(file).size>0,'missing marker '+tag);
        const received=Number(fs.readFileSync(file,'utf8'));
        report('marker',{tag,expected,received,selected:s.selected,owned:s.owned,flag:s.flag});
        check(received===expected,'prompt and frame disagree '+tag);
        await pause(300);
        return received;
    }
    async function unpin(stage){
        phase=stage;
        check(await command('unpinSession'),'unpin command');
        await pause(500);
        const s=await state(stage);
        check(isChild(s,a) && !s.mappings && !s.flag && !s.visible && !s.status,'unpin left child in place');
    }
    async function manual(text,stage,child){
        phase=stage;
        const start=tape.length;
        report('prompt-command',{text});
        await send(text);
        await pause(900);
        let s;
        await until(async()=>{
            s=await state(stage);
            return child?isChild(s,child):isLocal(s);
        },'manual prompt transition '+stage,10000);
        const actualPid=await marker(stage,s);
        check(!tape.slice(start).some(x=>x.event==='request' && ['Enter','Exit'].includes(x.op)),'manual transition issued an RPC');
        return {actualPid,s};
    }
    const pinned=await state('pinned');
    const firstPid=await marker('pinned',pinned);
    const first=tape.filter(x=>x.event==='request' && x.op==='Enter');
    check(first.length===1 && first[0].identity===a.sessionRunspace && firstPid===a.childPid,'initial pin request');
    check(active(await state('after-first-marker'),a),'pin after command');
    await pause(750);
    check(active(await state('after-first-wait'),a),'pin after wait');
    const from=tape.length;
    if(scenario==='-unpin-first')await unpin('unpin-first');
    let local,manualPid,manualGuid;
    if(scenario!=='-ordinary'){
        if(scenario==='-explicit'){
            await exit('explicit');
            local=await state('after-command');
            await marker('after-command',local);
        } else {
            local=(await manual('Exit-PSSession','manual-exit')).s;
        }
        if(scenario!=='-exit-only'){
            const child=scenario==='-different'?b:a;
            const text=scenario==='-object'?'Enter-PSSession -Session (Get-PSSession -Id '+child.sessionId+')':
                'Enter-PSSession -Id '+child.sessionId;
            const entry=await manual(text,'manual-entry',child);
            manualPid=entry.actualPid;
            manualGuid=entry.s.selected;
        }
    }
    if(scenario==='-unpin-after')await unpin('unpin-after');
    phase='before-switch';
    await pause(700);
    const before=await state(phase);
    check(before.editor==='pin.ps1' && !tape.slice(from).some(x=>x.event==='active-editor'&&x.file),'unexpected editor switch');
    check(manualGuid?manualGuid===before.selected:(scenario==='-ordinary'?active(before,a):isLocal(before)),'entry before switch');
    phase='away';
    const boundary=tape.length;
    await activate('other');
    const away=await state('away');
    await pause(900);
    const final=await state('settled');
    check(away.selected===final.selected && [isLocal(final),isChild(final,a),isChild(final,b)].filter(Boolean).length===1,'unstable destination');
    const actualPid=await marker('after-switch',final);
    const after=await state('after-marker');
    check(after.selected===final.selected && after.editor==='other.ps1' && await connected(),'post-marker state');
    const rows=tape.slice(boundary);
    const events=rows.filter(r=>r.event==='active-editor' && r.file);
    check(events.length===1 && events[0].file==='other.ps1','editor event identity');
    const requests=rows.filter(r=>r.event==='request' && ['Enter','Exit'].includes(r.op));
    const replies=rows.filter(r=>r.event==='response' && ['Enter','Exit'].includes(r.op));
    check(requests.every(r=>replies.filter(x=>x.request===r.request).length===1),'missing response');
    const exits=requests.filter(r=>r.op==='Exit');
    const accepted=replies.filter(r=>r.op==='Exit' && r.ok).length;
    const expectedGuid=manualGuid||original;
    const matched=expectedGuid===final.selected && actualPid===(manualPid||pid);
    let available;
    if(isLocal(final)){
        phase='inventory';
        const items=await service.GetSessions();
        available=items.some(s=>s.Id===a.sessionId && s.InstanceId===a.sessionRunspace && s.ConnectionId===service.sessionId);
        report('after-inventory',{items,available});
    }
    const guarded=scenario==='-same'||scenario==='-object';
    const other=scenario==='-different';
    const normal=scenario==='-ordinary'||scenario==='-exit-only';
    const scoped=guarded||other||normal;
    check(matched && !after.flag,'wrong destination or stale owner');
    const refused=guarded||other;
    const warned=after.visible && after.status.includes('$(warning)') && after.action==='poshProTools.pinSession';
    const pendingSeen=events[0].routing==='switching' && events[0].visible && events[0].pending && events[0].blocked;
    if(scoped)check(pendingSeen,'missing synchronous switch warning');
    if(refused){
        check(warned && [away,final,after].every(s=>s.routing==='failed' && s.visible && s.blocked),'missing failure warning');
        const cursor=tape.length;
        let rejected=false;
        try { await service.InsertHistory(''); } catch { rejected=true; }
        check(rejected && !tape.slice(cursor).some(r=>r.event==='request' && r.op==='History'),'failed route admitted input');
    }else{
        check(!after.routing && !after.visible && !after.status && !after.blocked,'unexpected warning or block');
    }
    check(exits.length===(scoped?1:0) && requests.length===exits.length && accepted===(normal?1:0),'unexpected navigation request');
    if(scoped)check(exits[0].target===a.sessionId && exits[0].identity===a.sessionRunspace,'scoped exit target');
    if(guarded)check(!before.identity.pinnedFrame && before.identity.pinnedRunspace && firstPid===manualPid &&
        before.owned===a.sessionRunspace && replies[0].ownershipRefused,'same session guard');
    if(other)check(!before.identity.pinnedFrame && !before.identity.pinnedRunspace && replies[0].differentSession,'different session guard');
    if(normal)check(available && isLocal(after),'local or surviving PSSession');
    if(local)check(local.identity.localFrame && local.identity.localRunspace,'local frame restored');
    // Explicit exit must still work after automatic exit refuses or unpin surrenders ownership.
    let userExit=false;
    if(manualGuid){
        const start=tape.length;
        await exit('explicit-after-switch');
        const calls=tape.slice(start).filter(x=>x.event==='request' && x.op==='Exit');
        check(calls.length===1 && !calls[0].identity && !calls[0].target,'explicit Exit has no automatic target');
        userExit=true;
    }
    const samples=tape.filter(r=>r.event==='identity');
    const stableControls=samples.filter(r=>['first','pinned','after-first-marker','after-first-wait'].includes(r.stage));
    report('done',{scenario,userExit,pendingSeen,warned,blockedAfter:after.blocked,recovered:!blocked()&&!service.sessionRouting,ownershipRefused:!!replies[0]?.ownershipRefused,differentSession:!!replies[0]?.differentSession,measured:true,connected:await connected(),marker:true,matched,
        linkedAll:samples.every(r=>r.linked),stableReads:samples.every(r=>r.stableRead),
        allReferenceTypes:samples.every(r=>r.referenceType),
        stableControl:stableControls.length===4 && stableControls.every(r=>r.pinnedFrame && r.pinnedRunspace),
        manualExitRestoredFrame:local?.identity.localFrame,
        beforePinnedFrame:before.identity.pinnedFrame,beforePinnedRunspace:before.identity.pinnedRunspace,
        beforeStableFrame:before.identity.previousFrame,beforeStableRunspace:before.identity.previousRunspace,
        afterLocalFrame:after.identity.localFrame,afterLocalRunspace:after.identity.localRunspace,
        editorPid:pid,editorGuid:original,pinnedId:a.sessionId,pinnedGuid:pinned.selected,firstPid,
        localAfterExit:local?.selected,ownedAfterExit:local?.owned,flagAfterExit:local?.flag,manualGuid,manualPid,
        sameEntry:!!manualGuid && manualGuid===pinned.selected && manualPid===firstPid,
        flagBefore:before.flag,ownerBefore:before.owned,visibleBefore:before.visible,mappingsBefore:before.mappings,
        editorEvents:events.length,callbacks:rows.filter(r=>r.event==='callback' && r.file).length,
        enterRequests:requests.length-exits.length,exitRequests:exits.length,
        accepted,refused:exits.length-accepted,exitIds:exits.map(r=>r.target),exitGuids:exits.map(r=>r.identity),
        expectedGuid,actualGuid:final.selected,actualPid,destination:final.selectedName,available,
        flagAfter:final.flag,visibleAfter:final.visible,mappingsAfter:final.mappings,
        automaticPop:!!manualGuid && accepted>0 && isLocal(final)});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).replace(/[^a-zA-Z0-9 -]/g,'').slice(0,60)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
