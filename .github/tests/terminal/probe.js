// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
// This fixture runs across consecutive workbench.action.reloadWindow calls.
// Keep a ledger outside the workspace so a replacement host can audit history.
const stateFile=path.join(__dirname,'state.json');
const delays=[config.longIdle ? 1805 : 15,10];
const state=fs.existsSync(stateFile) ? JSON.parse(fs.readFileSync(stateFile,'utf8')) :
    {started:Date.now(),records:[],receipts:[],pings:[]};
const phase=state.records.length, start=Date.now();
function report(event,data={}){
    fs.appendFileSync(config.report,JSON.stringify({event,phase,ms:Date.now()-state.started,...data})+'\n');
}
function read(name) {
    const file=path.join(__dirname,name+'.jsonl');
    if (!fs.existsSync(file)) return [];
    return fs.readFileSync(file,'utf8').split(/\r?\n/).slice(0,-1).map(row=>JSON.parse(row));
}
function alive(pid) {
    // Signal 0 checks existence only.
    try { process.kill(pid,0); return true; }
    catch(e) { if(e.code==='ESRCH') return false; throw e; }
}
async function bound(task, name, limit = 35000) {
    let timer;
    try {
        return await Promise.race([task, new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('Deadline: ' + name)), limit);
        })]);
    } finally { clearTimeout(timer); }
}
function reverse(pid, message) {
    return new Promise(resolve => {
        const socket = net.connect('\\\\.\\pipe\\PPTPipeCode' + pid);
        let text = '';
        const timer = setTimeout(() => finish('deadline'), 4000);
        function finish(result) {
            clearTimeout(timer);
            socket.destroy();
            resolve(result);
        }
        socket.on('error', e => finish(e.code));
        socket.on('connect', () => socket.write(JSON.stringify(message || {
            protocol: 'vscode-api', id: 'version', operation: 'get', member: 'version'
        }) + '!PS'));
        socket.setEncoding('utf8');
        socket.on('data', chunk => { text += chunk; });
        socket.on('end', () => {
            try {
                const reply = JSON.parse(text);
                if (message) return finish(reply);
                finish(reply.id === 'version' && reply.success && reply.result.value === vscode.version ? 'ok' : 'invalid');
            } catch { finish('invalid'); }
        });
    });
}

let step = 'profile';
function check(ok, name) { if (!ok) throw new Error(name); }
async function until(fn, limit=12000) {
    const deadline = Date.now()+limit;
    do {
        if (await fn()) return true;
        await pause(120);
    } while(Date.now()<deadline);
    return false;
}

const baseline=config.scenario==='baseline';
async function run(context){
    check(phase<delays.length,'unexpected extra activation');
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version===config.editor && ms?.packageJSON.version===config.version && enabled===config.enabled && !!ppt===!baseline,'fixture');
    const status=vscode.workspace.getConfiguration('poshProTools.statusBar');
    const polling=status.get('performanceVisibility');
    const seconds=status.get('performanceRefreshInterval');
    report('configuration',{polling,seconds,arm:config.polling,enabled});
    if(!baseline) check(polling===(config.polling==='default') && seconds===5,'unexpected polling preference');
    const previous=state.records.at(-1);
    const main=Number(process.env.VSCODE_PID);
    report('activation',{main,extensionPid:process.pid,enabled});
    check(main>0 && (!previous || process.pid!==previous.host),'window identity');
    const controls=()=>vscode.window.terminals.filter(t=>t.name==='PPT-control');
    const integrated=()=>vscode.window.terminals.filter(t=>t.creationOptions.isTransient && t.creationOptions.name==='PowerShell Extension');
    const create=()=>vscode.window.createTerminal({name:'PPT-control',shellPath:config.pwsh,
        shellArgs:['-NoProfile','-NoLogo','-File',path.join(__dirname,'Control.ps1')],isTransient:false});
    let control;
    if(!previous) control=create();
    step='passive editor restoration';
    const file=path.join(vscode.workspace.workspaceFolders[0].uri.fsPath,'seed.ps1');
    const activeFile=()=>vscode.window.activeTextEditor?.document.fileName===file &&
        vscode.window.activeTextEditor.document.languageId==='powershell';
    report('observed',{initial:!previous,visible:activeFile(),microsoft:ms.isActive,product:!!ppt?.isActive});
    // Open exactly once. On each reload watch for automatic editor restoration.
    if(!previous){
        const doc=await vscode.workspace.openTextDocument(vscode.Uri.file(file));
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
    }
    check(await until(activeFile,40000),'missing restored editor');
    const visibleMs=Date.now()-start;
    step='passive extension activation';
    const ready=await until(()=>ms.isActive && (baseline || ppt.isActive),90000);
    report('activation-observed',{microsoft:ms.isActive,product:!!ppt?.isActive,visibleMs,activeMs:Date.now()-start});
    check(ready,'extensions did not activate automatically');
    step='passive terminal ownership';
    check(await until(()=>integrated().length===1,55000),'expected one transient terminal');
    const owned=integrated()[0], pid=await bound(owned.processId,'editor process',10000);
    const api=ms.exports;
    check(pid>0 && !owned.exitStatus && !!api &&
        await until(()=>fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),30000),'console identity');
    step='passive reverse endpoint';
    if(baseline) check(await reverse(pid)==='ENOENT','unexpected product endpoint');
    else check(await until(async()=>await reverse(pid)==='ok',55000),'unavailable reverse endpoint');
    check(activeFile() && integrated().length===1 && integrated()[0]===owned && !owned.exitStatus &&
        await owned.processId===pid,'initial ownership lost');
    report('passive',{pid,restored:!!previous,microsoft:ms.isActive,product:!!ppt?.isActive,
        matched:true,endpoint:!baseline,readyMs:Date.now()-start,beforeRegistration:true});
    // Only after all passive checks have passed, request additional identity metadata.
    step='verify running Microsoft console';
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    report('start',{scenario:config.scenario,enabled,editor:vscode.version,version:config.version,ps:details.version});
    check(details.version===config.engine,'Microsoft console version');
    check(path.relative(owned.creationOptions.shellPath,details.exePath)==='' &&
        integrated()[0]===owned && await owned.processId===pid,'wrong Microsoft console');
    const stray=()=>vscode.window.terminals.filter(t=>t!==owned && t!==control);
    let fallback;
    const snapshot=async moment=>{
        const rows=[];
        for(const t of vscode.window.terminals) {
            rows.push({role:t===owned?'editor':t===control?'control':'other',pid:await bound(t.processId,'extra PID',10000),
                transient:!!t.creationOptions.isTransient,editorPrefix:t.name.startsWith('PowerShell Extension'),
                name:t.name==='PPT-control'?'sentinel':/^(pwsh|powershell|Windows PowerShell|cmd)(\.exe)?$/i.test(t.name)?t.name:'other'});
        }
        report('snapshot',{moment,rows});
    };
    if(previous){
        step='restore ordinary terminal';
        const oldPipe=await reverse(previous.pid);
        const gone=await until(()=>!alive(previous.pid),10000);
        if(enabled) await until(()=>controls().length===1,15000);
        else await until(()=>!alive(previous.ordinary),10000);
        report('retired',{previous:previous.pid,pid,oldPipe,gone,ordinaryAlive:alive(previous.ordinary),restored:controls().length});
        check(previous.pid!==pid && gone && oldPipe==='ENOENT','previous console survived');
        check(controls().length===Number(enabled) && alive(previous.ordinary)===enabled,'unexpected persistence');
        if(!enabled){
            await snapshot('before-new-sentinel');
            check(stray().length<=1,'too many ambient terminals');
            fallback=stray()[0];
            if(fallback) {
                const ambient=await bound(fallback.processId,'ambient PID',10000);
                check(!fallback.creationOptions.isTransient && !fallback.name.startsWith('PowerShell Extension') &&
                    !fallback.exitStatus && ambient>0 && ambient!==pid && ambient!==previous.ordinary &&
                    await reverse(ambient)==='ENOENT','unexpected ambient terminal');
                report('ambient',{pid:ambient,unbound:true});
            }
        }
        control=enabled?controls()[0]:create();
    }
    const ordinary=await bound(control.processId,'ordinary PID',10000);
    check(ordinary>0 && ordinary!==pid && !control.exitStatus && !control.creationOptions.isTransient,'ordinary identity');
    if(previous) check((ordinary===previous.ordinary)===enabled,'ordinary process continuity');
    const settled=async()=>{
        const all=vscode.window.terminals;
        return all.length===2+Number(!!fallback) && (!fallback || (all.includes(fallback) && !fallback.exitStatus)) && integrated().length===1 && integrated()[0]===owned && await owned.processId===pid &&
            controls().length===1 && controls()[0]===control && await control.processId===ordinary &&
            !control.exitStatus && !owned.exitStatus && vscode.window.activeTextEditor?.document.fileName===file &&
            vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions')===enabled;
    };
    await snapshot('paired');
    check(await until(settled),'wrong terminal set');
    const quiet=async()=>{
        step='unattended';
        report('unattended',{seconds:delays[phase],pid,ordinary});
        const began=performance.now();
        await pause(delays[phase]*1000);
        const idleMs=Math.floor(performance.now()-began);
        report('unattendedComplete',{idleMs,pid,ordinary});
        check(idleMs>=delays[phase]*1000-1000,'short idle');
        return idleMs;
    };
    if(baseline){
        // Independently check that the original Microsoft console can run a command before reloading.
        const receipt=path.join(__dirname,'microsoft.jsonl').replace(/'/g,"''");
        const pulse=async mark=>{
            const script="[IO.File]::AppendAllText('"+receipt+"', (@{pid=$PID;engine=$PSVersionTable.PSVersion.ToString();mark="+mark+";runspace=[runspace]::DefaultRunspace.InstanceId.ToString()}|ConvertTo-Json -Compress)+[Environment]::NewLine)";
            owned.sendText(script,true);
            check(await until(()=>read('microsoft').length===mark+1,20000),'missing console receipt');
            const row=read('microsoft')[mark];
            report('receipt',{mark,pid:row.pid,engine:row.engine});
            check(row.engine===config.engine && row.pid===pid && row.mark===mark && !!row.runspace,'baseline console identity');
            return row.runspace;
        };
        const initialRunspace=await pulse(2*phase);
        control.sendText('ping-'+phase,true);
        check(await until(()=>read('ordinary').length===phase+1),'missing baseline ping');
        const pong=read('ordinary')[phase];
        check(pong.valid && pong.seq===phase && pong.pid===ordinary && pong.counter===(enabled?phase+1:1),'baseline ping state');
        if(previous) check((previous.session===pong.session)===enabled,'baseline continuity');
        const idleMs=await quiet();
        check(await settled() && read('ordinary').length===phase+1 && await reverse(pid)==='ENOENT','baseline failed');
        const after=await pulse(2*phase+1);
        check(after===initialRunspace,'baseline runspace changed');
        const record={pid,host:process.pid,main,ordinary,enabled,session:pong.session,ambient:!!fallback,runspace:after,idleMs};
        report('result',record);
        state.records.push(record);
        if(!previous) {
            fs.writeFileSync(stateFile,JSON.stringify(state));
            report('reload',{next:1});
            try {await vscode.commands.executeCommand('workbench.action.reloadWindow');}
            catch(e){if(e.message!=='Canceled') throw e;}
        }else {
            report('done',{matched:true,phases:2});
            void vscode.commands.executeCommand('workbench.action.quit');
        }
        return;
    }
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'reload',operation,target,member,arguments:args});
    const get=async(target,member)=>{
        const reply=await call('get',target,member);
        check(reply?.success && reply.id==='reload','read '+member);
        return reply.result;
    };
    const list=await get({path:['window']},'terminals');
    check(list.kind==='array' && list.items.length===vscode.window.terminals.length,'terminal list');
    const names=[];
    for(const t of list.items) names.push((await get(t,'name')).value);
    check(names.filter(n=>n===owned.name).length===1 && names.includes(control.name),'terminal names');
    const terminal=list.items[names.indexOf(owned.name)];
    const editor=await get({path:['window']},'activeTextEditor');
    const doc=await get(editor,'document');
    const scope=terminal.handleScope;
    check(scope && [terminal,editor,doc].every(t=>t.kind==='handle' && t.handleScope===scope && Number.isSafeInteger(t.handle)) &&
        (await get(doc,'fileName')).value===file && !state.records.some(e=>e.scope===scope),'invalid reference scope');
    const command=(ref,seq,action)=>call('invoke',ref,'sendText',[
        {kind:'primitive',value:"& '"+path.join(__dirname,'Probe.ps1').replace(/'/g,"''")+"' "+seq+' '+action},
        {kind:'primitive',value:true}
    ]);
    step='retired references';
    let stale=0;
    const blocked=reply=>{
        check(reply?.id==='reload' && reply.success===false && reply.error?.includes('Stale VS Code API object handle'),'stale access');
        stale++;
    };
    for(const old of state.records) {
        blocked(await call('get',old.editor,'document'));
        blocked(await call('get',old.doc,'fileName'));
        blocked(await call('release',old.terminal));
        blocked(await command(old.terminal,phase,'stale'));
    }
    const matches=()=>JSON.stringify(read('receipts'))===JSON.stringify(state.receipts) &&
        JSON.stringify(read('ordinary'))===JSON.stringify(state.pings);
    const awaitReceipt=async(name,entries)=>{
        const n=entries.length;
        check(await until(()=>read(name).length>n,22000),'missing receipt '+name);
        const rows=read(name);
        check(rows.length===n+1,'duplicate receipt '+name);
        entries.push(rows[n]);
        return rows[n];
    };
    const record={pid,host:process.pid,ordinary,scope,terminal,editor,doc};
    const exercise=async index=>{
        step='ordinary control';
        const seq=2*phase+index;
        check(await settled() && matches(),'drift or repeated input');
        control.sendText('ping-'+seq,true);
        const pong=await awaitReceipt('ordinary',state.pings);
        check(pong.valid && pong.seq===seq && pong.pid===ordinary &&
            pong.counter===(enabled?seq+1:index+1),'ordinary input or state');
        check(!index || record.session===pong.session,'ordinary state changed while idle');
        if(previous) check((previous.session===pong.session)===enabled,'ordinary session continuity');
        record.session=pong.session;
        step='reverse delivery';
        check(await reverse(pid)==='ok','not ready');
        const drive=async action=>{
            check((await command(terminal,seq,action))?.success,'send '+action);
            const entry=await awaitReceipt('receipts',state.receipts);
            report('receipt',{action,seq,pid:entry.pid,engine:entry.engine});
            check(entry.engine===config.engine && entry.ok && entry.seq===seq && entry.action===action && entry.pid===pid &&
                entry.complete && entry.unread===(action==='prepare') && entry.count===Number(entry.unread) &&
                entry.job>0 && !!entry.worker && !!entry.runspace,'invalid '+action);
            return entry;
        };
        const before=await drive('prepare');
        check(!state.records.some(r=>r.runspace===before.runspace || r.worker===before.worker),'stale server');
        if(index) check(record.runspace===before.runspace && record.worker===before.worker,'server changed while idle');
        record.runspace=before.runspace;
        record.worker=before.worker;
        await pause(650);
        step='forward delivery';
        await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:before.job,InstanceId:before.identity,ConnectionId:0}}),'receive',20000);
        await pause(450);
        step='independent audit';
        const after=await drive('audit');
        check(['job','identity','runspace','worker'].every(k=>before[k]===after[k]) && matches() && await settled(),'wrong job or replay');
        report('audit',{seq,index,pid,runspace:before.runspace,worker:before.worker,job:before.identity,
            ordinary,session:pong.session,counter:pong.counter,consumed:true,readyMs:Date.now()-start});
    };
    await exercise(0);
    const idleMs=await quiet();
    step='live console before reload';
    check(await settled() && matches(),'identity drift while idle');
    check((await get(doc,'fileName')).value===file,'stale active file after idle');
    await exercise(1);
    report('live',{pid,ordinary,session:record.session,runspace:record.runspace,worker:record.worker,scope,idleMs});
    await pause(1200);
    check(matches() && await settled() && await reverse(pid)==='ok','final audit');
    if(fallback) check(await reverse(await fallback.processId)==='ENOENT','ambient binding');
    report('result',{pid,host:process.pid,main,runspace:record.runspace,worker:record.worker,scope,ordinary,ambient:!!fallback,
        session:record.session,stale,enabled,idleMs,connected:true,matched:true,noReplay:true});
    state.records.push(record);
    if(state.records.length<delays.length){
        fs.writeFileSync(stateFile,JSON.stringify(state));
        report('reload',{next:phase+1});
        try {await vscode.commands.executeCommand('workbench.action.reloadWindow');}
        catch(e){if(e.message!=='Canceled') throw e;}
        return;
    }
    report('done',{matched:true,noReplay:true,duration:Date.now()-state.started,phases:state.records.length,
        receipts:state.receipts.length,pings:state.pings.length});
    void vscode.commands.executeCommand('workbench.action.quit');
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>{
        report('failure',{step,reason:String(e?.message??e).replace(/[\r\n]/g,' ').slice(0,120)});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
