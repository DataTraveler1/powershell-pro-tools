// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const phase=config.scenario, mode=config.mode;
const start = Date.now();
function report(event, data = {}) {
    fs.appendFileSync(config.report, JSON.stringify({phase,mode, ms: Date.now() - start, event, ...data}) + '\n');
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


const f=name=>path.join(__dirname,name);
const exists=name=>fs.existsSync(f(name)) && fs.statSync(f(name)).size>0;
const quote=s=>"'"+s.replaceAll("'","''")+"'";
const read=async(name,limit=20000)=>{
    check(await until(()=>exists(name+'.json'),limit),'missing '+name);
    return JSON.parse(fs.readFileSync(f(name+'.json'),'utf8'));
};

async function run(context) {
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version==='1.151.1' && enabled===config.enabled &&
        ms?.packageJSON.version===config.version && ppt?.packageJSON.version==='2026.2.1','fixture');
    step='activation';
    const folder=vscode.workspace.workspaceFolders[0];
    const uri=vscode.Uri.joinPath(folder.uri,'seed.ps1');
    const doc=await vscode.workspace.openTextDocument(uri);
    await vscode.window.showTextDocument(doc,{preview:false});
    check(await until(()=>ms.isActive && ppt.isActive,90000),'inactive extension');
    const api=ms.exports;
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'startup');
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    const [owned]=vscode.window.terminals;
    check(owned && owned.creationOptions.isTransient && owned.creationOptions.name==='PowerShell Extension' &&
        path.relative(owned.creationOptions.shellPath,details.exePath)==='','unexpected console');
    const pid=await bound(owned.processId,'pid');
    const current=async()=>check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
        !owned.exitStatus && await owned.processId===pid,'console changed');
    await current();
    check(fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')) &&
        await reverse(pid)==='ok' && !vscode.debug.activeDebugSession,'initial identity');
    report('start',{editor:vscode.version,microsoft:config.version,ps:details.version,enabled,
        pid,host:process.pid,bundle:config.hash});
    step='observer setup';
    let key=0, outcome, dispatchedAt;
    const stops=[], started=new Set(), ended=new Set();
    const signal=name=>fs.writeFileSync(f(name),'signal',{flag:'wx'});
    context.subscriptions.push(
        vscode.debug.onDidStartDebugSession(s=>{
            if(s.type==='PowerShell') {started.add(s.id); report('debug-start');}
        }),
        vscode.debug.onDidTerminateDebugSession(s=>{
            if(s.type==='PowerShell') {ended.add(s.id); report('debug-end');}
        }),
        vscode.debug.registerDebugAdapterTrackerFactory('PowerShell',{
            createDebugAdapterTracker:s=>({onDidSendMessage(m) {
                if(m.type!=='event') return;
                if(m.event==='stopped') {
                    stops.push({session:s,thread:m.body.threadId});
                    report('stopped',{reason:m.body.reason,thread:m.body.threadId,atTarget:exists('reached') && !exists('resumed')});
                }
                if(m.event==='continued') report('continued');
            }})
        })
    );
    // The sole terminal command initializes an empty disposable profile.
    // Never submit anything to a debug prompt or an in-progress draft.
    if(phase==='break') signal('with-stop');
    await current();
    owned.sendText('& '+quote(f('Setup.ps1')),true);
    const identity=await read('identity',35000);
    check(identity.pid===pid && identity.runspace && identity.childPid>0 && identity.childPid!==pid &&
        identity.id>0 && identity.instance && identity.shell==='7.6.11','job identity');
    report('identity',identity);
    const child=name=>exists(name) && Number(fs.readFileSync(f(name),'utf8'))===identity.childPid;
    async function sample(label) {
        await current();
        const i=key++;
        signal('signal-'+i);
        const state=await read('sample-'+i,7000);
        report('sample',{label,...state});
        check(state.pid===pid && state.id===identity.id && state.instance===identity.instance && state.sentinel,
            'job identity or sentinel changed');
        return state;
    }
    await pause(1400);
    const first=await sample('initial');
    check(first.state==='Running' && first.child==='Running' && child('running') && !exists('reached') &&
        !vscode.debug.activeDebugSession && !stops.length && !started.size,'initial state');
    check(first.wrongMode===0 && first.debugJobErrors.length===0,'prior job error');
    report('mode',{initial:identity.initialMode,selected:identity.debugMode,atDispatch:first.debugMode});
    step='dispatch';
    dispatchedAt=Date.now();
    function settle(result) {
        outcome={...result,elapsed:Date.now()-dispatchedAt,afterTarget:child('resumed')};
        report('outcome',outcome);
    }
    report('dispatch',{id:identity.id,current:true});
    if(mode==='native') {
        signal('dispatch');
        check(await until(()=>exists('entered'),4500),'native setup');
        read('outcome',65000).then(settle,()=>settle({accepted:false,reason:'native-timeout'}));
    } else {
        const job={Id:identity.id,InstanceId:identity.instance,ConnectionId:0};
        Promise.resolve(vscode.commands.executeCommand('jobView.debug',{job})).then(
            ()=>settle({accepted:true}),
            e=>settle({accepted:false,reason:/could not complete/i.test(e.message)?'command-failure':
                /PowerShell debugging/i.test(e.message)?'guard':/selection/i.test(e.message)?'selection':
                /time/i.test(e.message)?'deadline':'other'})
        );
    }
    await pause(2800);
    const held=await sample('waiting');
    const pending=!outcome && held.state==='Running' && !exists('reached');
    report('waiting',{pending});
    if(outcome) {
        const wrongMode=held.wrongMode>first.wrongMode;
        report('done',{pending,accepted:outcome.accepted,positive:false,early:true,wrongMode,
            errorCount:held.debugJobErrors.length,acknowledgedRejection:wrongMode && outcome.accepted,
            active:!!vscode.debug.activeDebugSession,stops:stops.length,starts:started.size});
        return;
    }
    step='release job';
    signal('proceed');
    check(await until(()=>child('reached'),8500),'job did not run');
    let sent=false, targetFrame=false, beforeContinue=false;
    if(phase==='break') {
        await until(()=>stops.length || exists('resumed') || outcome,22000);
        if(stops.length) {
            step='DAP continue';
            const {session,thread}=stops[0];
            check(await until(()=>started.has(session.id) && session.id===vscode.debug.activeDebugSession?.id,6000),
                'no active session');
            check(session.type==='PowerShell' && !ended.has(session.id) && Number.isInteger(thread) &&
                child('reached') && !exists('resumed'),'unexpected stopped session');
            try {
                const trace=await bound(session.customRequest('stackTrace',{threadId:thread,startFrame:0,levels:8}),'stack',4500);
                const frames=trace.stackFrames || [];
                targetFrame=frames.some(frame=>/Target\.ps1$/i.test(frame.source?.name || frame.source?.path || ''));
                report('stack',{targetFrame,count:frames.length});
            } catch {report('stack',{unavailable:true});}
            const paused=await sample('stopped');
            await pause(650);
            beforeContinue=!exists('resumed') && !outcome && paused.state!=='Completed';
            check(beforeContinue && session.id===vscode.debug.activeDebugSession?.id && !ended.has(session.id),
                'job completed before continue');
            await bound(session.customRequest('continue',{threadId:thread}),'continue',11000);
            sent=true;
            report('sent-continue',{beforeContinue});
        }
    }
    step='completion';
    await until(()=>outcome && child('resumed') && !vscode.debug.activeDebugSession,13000);
    await pause(850);
    const final=await sample('returned');
    const returned=child('resumed') && final.state==='Completed' && final.child==='Completed';
    const accepted=!!outcome?.accepted && outcome.afterTarget;
    const debugComplete=sent && beforeContinue && stops.length===1 && started.size===1 && ended.has(stops[0].session.id);
    const positive=pending && accepted && returned && !final.debugJobErrors.length && !final.childErrors.length &&
        !vscode.debug.activeDebugSession &&
        (phase==='break'?debugComplete:!started.size && !stops.length);
    report('done',{pending,accepted,returned,stops:stops.length,starts:started.size,ends:ended.size,
        sent,targetFrame,beforeContinue,positive,unread:final.unread,childErrors:final.childErrors.length,
        wrongMode:final.wrongMode>first.wrongMode,errorCount:final.debugJobErrors.length});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message??e).slice(0,120)}))
        .finally(async()=>{
            fs.writeFileSync(f('done'),'done');
            await pause(300);
            await vscode.commands.executeCommand('workbench.action.quit');
        });
};
