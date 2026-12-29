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
        call.then(r=>report('response',{request,op,ok:!r.Error,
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
    // VS Code can briefly clear the editor. Count that notification separately.
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(editor=>{
        report('active-editor',{file:editor?.document.uri.path.split('/').pop()});
    }));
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
        const file=vscode.window.activeTextEditor?.document;
        const mapped=owner.pins.pins.get(file?.uri.toString());
        const selected=fixture.children.find(c=>c.sessionRunspace===info.selected);
        check(info.pid===pid && (selected || info.selected===original),'unexpected frame');
        const snapshot={stage,...info,editor:path.basename(file.fileName),selectedName:selected?.name||'local',
            mapped:mapped?.Name||null,mappedId:mapped?.Id||null,mappings:owner.pins.pins.size,
            flag:!!owner.pins.owned,owned:owner.pins.owned?.InstanceId,registrations:observer.registrations,
            visible:observer.visible,status:owner._statusBarItem.text};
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
        check(isLocal(s) && !s.flag && !s.visible && !s.status,'explicit exit');
    }
    check((await pin(a,'first')).applied,'first pin');
    let expected=a;
    let directApplied;
    let cancelled=false, staleIgnored=false;
    if(config.scenario==='-direct' || duplicate){
        const from=tape.length;
        const direct=await pin(b,'direct');
        directApplied=direct.applied;
        const rows=tape.slice(from);
        const choices=rows.find(r=>r.event==='pick')?.options;
        check(choices?.length===2 && new Set(choices.map(c=>c.description)).size===2,'distinguishable choices');
        check(directApplied && rows.filter(r=>r.event==='request').map(r=>r.op).join(',')==='Exit,Enter','direct re-pin');
        expected=b;
    }
    if(config.scenario==='-cancel'){
        phase='cancel';
        observer.next=null;
        const from=tape.length;
        check(await command('pinSession'),'cancel returned');
        const s=await state(phase);
        const rows=tape.slice(from);
        cancelled=active(s,a) && rows.some(r=>r.event==='pick') && !rows.some(r=>r.event==='request');
        check(cancelled,'cancellation must leave active child untouched');
    }
    if(config.scenario==='-stale'){
        phase='stale';
        observer.next=b.sessionId;
        let release;
        observer.wait=new Promise(resolve=>release=resolve);
        const from=tape.length;
        const pending=command('pinSession');
        await until(()=>tape.slice(from).some(r=>r.event==='pick'),'delayed picker');
        await activate('other');
        await activate('pin');
        const before=tape.length;
        release();
        check(await pending,'stale result returned');
        const s=await state(phase);
        staleIgnored=active(s,a) && !tape.slice(before).some(r=>r.event==='request');
        check(staleIgnored,'changing editor must invalidate delayed choice');
    }
    if(config.scenario==='-same'||config.scenario==='-change'){
        const targets=config.scenario==='-same'?[a,a]:[b];
        for(const [index,child] of targets.entries()){
            await exit('exit-'+index);
            check((await pin(child,'pin-'+index)).applied,'explicit re-pin');
            expected=child;
        }
    }
    const registrations=observer.registrations;
    async function transition(stage,doc,op){
        phase=stage;
        const from=tape.length;
        await activate(doc);
        const s=await state(stage);
        const rows=tape.slice(from);
        const count=(event)=>rows.filter(x=>x.event===event).length;
        const requests=rows.filter(x=>x.event==='request' && x.op===op);
        const responses=rows.filter(x=>x.event==='response' && x.op===op);
        const editorEvents=rows.filter(x=>x.event==='active-editor' && x.file);
        const applicable=rows.filter(x=>x.event==='callback' && x.file);
        check(editorEvents.length===1 && editorEvents[0].file===doc+'.ps1','editor event identity');
        check(applicable.every(x=>x.file===editorEvents[0].file),'unexpected callback editor');
        const result={stage,op,editorEvents:editorEvents.length,emptyEvents:count('active-editor')-editorEvents.length,
            applicable:applicable.length,callbacks:count('callback'),resolved:count('resolved'),rejected:count('rejected'),
            requests:requests.length,accepted:responses.filter(x=>x.ok).length,errors:responses.filter(x=>!x.ok).length,
            targets:requests.map(x=>x.target),selected:s.selectedName};
        result.correct=op==='Exit'?isLocal(s) && !s.visible && !s.flag:active(s,expected);
        result.clean=result.correct && result.applicable===1 && result.resolved===result.callbacks && !result.rejected &&
            result.requests===1 && result.accepted===1 && !result.errors &&
            rows.filter(x=>x.event==='request' && ['Exit','Enter'].includes(x.op)).length===1 &&
            requests[0].identity===expected.sessionRunspace;
        report('transition',result);
        return {s,result};
    }
    const away=await transition('away','other','Exit');
    const back=await transition('back','pin','Enter');
    phase='verify';
    const connected=service.status===2 && service.processId===pid && service.transport===transport &&
        session.terminal===vscode.window.terminals[0] && vscode.window.terminals.length===1 &&
        !session.terminal.exitStatus && await session.terminal.processId===pid;
    check(connected,'editor connection lost');
    const markerFile=path.join(__dirname,'marker.txt');
    check(!fs.existsSync(markerFile),'fresh marker');
    session.terminal.sendText("[IO.File]::WriteAllText('"+markerFile.replace(/'/g,"''")+"',[string]$PID)",true);
    await until(()=>fs.existsSync(markerFile) && fs.statSync(markerFile).size>0,'missing marker');
    const markerPid=Number(fs.readFileSync(markerFile,'utf8'));
    const marker=markerPid===(fixture.children.find(c=>c.sessionRunspace===back.s.selected)?.childPid||pid);
    report('prompt',{markerPid,expectedPid:expected.childPid,marker});
    if(back.s.pushed)await exit('cleanup');
    check(away.result.clean && back.result.clean && marker && markerPid===expected.childPid && registrations===1,'session transition invariants');
    check(!tape.some(x=>x.event==='response' && !x.ok),'unexpected host rejection');
    report('done',{measured:true,registrations,connected,marker,directApplied,cancelled,staleIgnored,duplicate,
        requested:expected.name,actual:back.s.selectedName,expectedPrompt:markerPid===expected.childPid,
        rejections:away.result.rejected+back.result.rejected,
        correct:away.result.correct && back.result.correct,
        cleanSwitch:away.result.clean && back.result.clean});
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,180)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
