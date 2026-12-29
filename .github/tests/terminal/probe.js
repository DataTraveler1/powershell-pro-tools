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
    const scenario=config.scenario;
    report('start',{editor:vscode.version,microsoft:config.version,enabled,version,scenario,mode:config.mode});
    await ppt.activate();
    const service=ppt.exports.fixtureService();
    await until(()=>service.status===2 && service.processId && service.transport?.runspace,'ready',50000);
    const {transport,session,processId:pid}=service;
    const original=transport.runspace;
    check(await session.terminal.processId===pid && /^[0-9a-f-]{36}$/.test(original),'initial owner');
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
        report('state',{stage,...info,editor:active(),shown,flag:!!commands._runspacePushed,match:bar.text==='$(pinned) Document pinned to '+target.Name});
        check(info.pid===pid && [original,fixture.sessionRunspace].includes(info.selected),'unrecognized runspace');
        return info;
    }
    function isLocal(s) {return s.selected===original && s.remote===false && s.pushed===false;}
    function isChild(s) {return s.selected===fixture.sessionRunspace && s.remote===true && s.pushed===true;}
    const commands=ppt.exports.fixtureSessions();
    check(commands && target.Name,'pin command and named child');
    commands.fixtureSelection=target.Name;
    const bar=commands._statusBarItem;
    const root=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const docs={};
    for (const name of ['B','A']) {
        const file=path.join(root,name+'.ps1');
        fs.writeFileSync(file,'# Fixture '+name+'\n');
        docs[name]=await vscode.workspace.openTextDocument(file);
        await vscode.window.showTextDocument(docs[name],{preview:false});
    }
    function label(editor) {
        if (!editor) return 'none';
        return editor.document===docs.A ? 'A' : editor.document===docs.B ? 'B' : 'other';
    }
    function active() {return label(vscode.window.activeTextEditor);}
    await until(()=>active()==='A' && vscode.window.tabGroups.activeTabGroup.tabs.length===2,'two active tabs');
    await pause(300);
    let shown=false,seq=0,stage='setup';
    let last=Date.now(), pending=0;
    const events=[];
    // Keep timings in memory. Do not await or dispatch anything inside the event listener.
    function note(type,fields={}) {
        last=Date.now();
        events.push({type,stage,at:last-start,active:active(),flag:!!commands._runspacePushed,shown,pending,...fields});
    }
    for (const verb of ['show','hide']) {
        const originalBar=bar[verb].bind(bar);
        bar[verb]=(...args)=>{
            const result=originalBar(...args);
            shown=verb==='show';
            note(verb);
            return result;
        };
    }
    const invoke=service.invokeMethod.bind(service);
    service.invokeMethod=function(method,args,...rest) {
        if (method!=='ExecuteEditorCommand') return invoke(method,args,...rest);
        const id=++seq,op=args[0];
        pending++;
        note('begin',{id,op});
        const request=invoke(method,args,...rest);
        request.then(r=>{
            pending--;
            const reason=!r.Error?'none':/No pushed PowerShell session/i.test(r.Error)?'no-pushed-session':
                /Return to the local/i.test(r.Error)?'child-active':/expired/i.test(r.Error)?'expired':'other';
            note('end',{id,op,ok:!r.Error,reason});
        },()=>{pending--;note('end',{id,op,ok:false,reason:'transport'});});
        return request;
    };
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(editor=>note('editor',{name:label(editor)})));
    async function settle(label) {
        await pause(600);
        await until(()=>pending===0 && Date.now()-last>=600,'quiet '+label,20000);
    }
    async function checkpoint(mark,expected,required) {
        await settle(mark);
        const s=await state(mark);
        check(active()===expected && (isLocal(s)||isChild(s)),'known target '+mark);
        const child=isChild(s),pinned=expected==='A';
        const matched=child===pinned && shown===pinned && !!commands._runspacePushed===pinned &&
            (!pinned || bar.text==='$(pinned) Document pinned to '+target.Name);
        report('check',{mark,expected,child,matched,shown,pushed:!!commands._runspacePushed});
        if (required) check(matched,'control '+mark);
        return {child,matched,shown,pushed:!!commands._runspacePushed};
    }
    async function marker() {
        check(service.transport===transport && !session.terminal.exitStatus && await session.terminal.processId===pid,'identity at prompt');
        const file=path.join(__dirname,'marker.txt');
        check(!fs.existsSync(file),'unused marker');
        session.terminal.sendText("[IO.File]::WriteAllText('"+file.replace(/'/g,"''")+"',[string]$PID)",true);
        await until(()=>fs.existsSync(file) && fs.statSync(file).size>0,'PID marker');
        const process=Number(fs.readFileSync(file,'utf8'));
        report('marker',{process});
        return process;
    }
    try {
        check(isLocal(await state('before')),'local before');
        await vscode.commands.executeCommand('poshProTools.pinSession');
        const pinned=commands._pinnedTextEditors.size===1 && commands._pinnedTextEditors.get(docs.A.uri)?.Id===target.Id;
        check(pinned,'single pin');
        await checkpoint('pinned','A',true);
        const next=()=>vscode.commands.executeCommand('workbench.action.nextEditorInGroup');
        const final=scenario.endsWith('-b')?'B':'A';
        if (final==='B') {
            await next();
            await checkpoint('starting-local','B',true);
        }
        stage='trial';
        const plan=final==='B'?['A','B']:['B','A'];
        if (scenario==='-slow') {
            await next();
            await checkpoint('slow-first','B',true);
            await next();
        } else if (scenario.startsWith('-fast')) {
            await next();
            await next();
        } else {
            await Promise.all([next(),next()]);
        }
        const first=await checkpoint('settled',final,false);
        await pause(1000);
        const second=await checkpoint('repeat',final,false);
        const stable=JSON.stringify(first)===JSON.stringify(second);
        const prompt=await marker();
        const confirmed=prompt===(second.child?fixture.childPid.value:pid);
        const trial=events.filter(e=>e.stage==='trial');
        const editors=trial.filter(e=>e.type==='editor' && ['A','B'].includes(e.name));
        const observed=editors.map(e=>e.name);
        const complete=observed.join('')===plan.join('') && service.transport===transport && active()===final;
        const errors=trial.filter(e=>e.type==='end' && !e.ok).length;
        const ops=trial.filter(e=>e.type==='begin').map(e=>e.op);
        const elapsed=editors.length>=2?editors[1].at-editors[0].at:null;
        const overlap=editors.some(e=>e.pending>0);
        report('done',{complete,pinned,stable,confirmed,scenario,final,plan,observed,transitions:observed.length,elapsed,overlap,ops,errors,
            matched:second.matched,actual:second.child?'child':'local',shown:second.shown,pushed:second.pushed,
            passed:complete && stable && confirmed && second.matched && errors===0});
    } finally {
        for (const item of events) report('trace',item);
    }
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>report('failure',{message:String(error.message||error).slice(0,180)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
