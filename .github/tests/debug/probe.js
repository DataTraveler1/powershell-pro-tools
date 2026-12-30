// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const phase=config.scenario;
const start = Date.now();
function report(event, data = {}) {
    fs.appendFileSync(config.report, JSON.stringify({phase, ms: Date.now() - start, event, ...data}) + '\n');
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
    const debug=phase!=='idle', breakpoint=phase==='paused';
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version==='1.151.1' && enabled===config.enabled &&
        ms?.packageJSON.version===config.version && ppt?.packageJSON.version==='2026.2.1','fixture');
    step='activation';
    const folder=vscode.workspace.workspaceFolders[0];
    const uri=vscode.Uri.joinPath(folder.uri,'debug.ps1');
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
    // This one setup command precedes all marker delivery. No marker includes a newline.
    owned.sendText('& '+quote(f('Observe.ps1')),true);
    const identity=await read('identity',32000);
    check(identity.pid===pid && identity.runspace && new Set(identity.ids).size===3,'wrong session');
    report('identity',identity);
    let sequence=0,session,finished=false,stopped;
    const expectDebug=()=>check(debug ? session && !finished && session.id===vscode.debug.activeDebugSession?.id &&
        !!stopped===breakpoint : !vscode.debug.activeDebugSession,'debug state changed');
    async function sample(label) {
        await current();
        const key=sequence++;
        fs.writeFileSync(f('signal-'+key),'go',{flag:'wx'});
        const state=await read('sample-'+key,6500);
        report('sample',{label,active:!!vscode.debug.activeDebugSession,stopped:!!stopped,...state});
        check(state.pid===pid && state.counts===state.unread && state.counts.length===3 &&
            state.counts.endsWith('1'),'observer error');
        return state;
    }
    async function receive(index,label) {
        const before=Date.now();
        const result=await bound(Promise.resolve(vscode.commands.executeCommand('jobView.receive',
            {job:{Id:identity.ids[index],InstanceId:identity.instances[index],ConnectionId:0}})).then(()=> 'accepted',e=>/debug/i.test(e.message)?'debug-refusal':'other-error'),
            'typed command',21000);
        report('receive',{label,result,id:identity.ids[index],elapsed:Date.now()-before});
        return result;
    }
    async function bridge(kind) {
        const raw=await reverse(pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
        check(raw?.success && raw.result?.kind==='array' && raw.result.items.length===1,'unexpected terminal list');
        const selected=raw.result.items[0];
        check(selected.kind==='handle' && Number.isInteger(selected.handle) && selected.handleScope,'missing handle');
        const target={handle:selected.handle,handleScope:selected.handleScope};
        const named=await reverse(pid,{protocol:'vscode-api',id:'name',operation:'get',target,member:'name'});
        check(named?.success && named.result?.value===owned.name,'wrong name');
        const message=kind==='legacy'?
            {type:'vscode.Terminal.sendText',args:{name:owned.name,text:'#L08',addNewLine:false}}:
            {protocol:'vscode-api',id:'send',operation:'invoke',target,member:'sendText',arguments:[
                {kind:'primitive',value:'#G08'},{kind:'primitive',value:false}
            ]};
        await current();
        expectDebug();
        const reply=await reverse(pid,message);
        check(reply && typeof reply==='object' && (kind==='legacy' || reply.id==='send'),'missing reply');
        const accepted=kind==='legacy'?Object.keys(reply).length===0:reply.success===true;
        report('bridge',{kind,accepted,debugRefusal:!!reply.error?.match(/debug/i),addNewLine:false});
        return accepted;
    }
    await pause(1200);
    const first=await sample('initial');
    check(first.counts==='111' && !first.occurrences,'initial data');
    check(await receive(0,'fresh')==='accepted','fresh control');
    await pause(700);
    check((await sample('control')).counts==='011','fresh control drain');

    const project=name=>path.join(folder.uri.fsPath,name);
    if(debug) {
        step='debug launch';
        context.subscriptions.push(
            vscode.debug.onDidStartDebugSession(s=>{if(s.type==='PowerShell') session=s;}),
            vscode.debug.onDidTerminateDebugSession(s=>{if(s.id===session?.id)finished=true;}),
            vscode.debug.registerDebugAdapterTrackerFactory('PowerShell',{
                createDebugAdapterTracker:()=>({onDidSendMessage(m) {
                    if(m.type!=='event')return;
                    if(m.event==='stopped') {
                        stopped={threadId:m.body.threadId,reason:m.body.reason};
                        report('stopped',stopped);
                    }
                    if(m.event==='continued') { stopped=undefined; report('continued'); }
                }})
            })
        );
        if(breakpoint) vscode.debug.addBreakpoints([new vscode.SourceBreakpoint(new vscode.Location(uri,new vscode.Position(1,0)))]);
        check(await bound(vscode.debug.startDebugging(folder,{
            name:'Input observation',type:'PowerShell',request:'launch',script:uri.fsPath,cwd:folder.uri.fsPath,
            createTemporaryIntegratedConsole:false
        }),'launch',32000),'debugger not launched');
        check(await until(()=>fs.existsSync(project('entered')) && (!breakpoint || stopped),25000),'missing debugger phase');
        await pause(1100);
        expectDebug();
        check(Number(fs.readFileSync(project('entered'),'utf8'))===pid && !fs.existsSync(project('completed')) &&
            (!breakpoint || stopped.reason==='breakpoint'),'wrong debugging target');
        report('debug',{pid,breakpoint,active:true});
    }
    step='compare delivery';
    expectDebug();
    const tested=await receive(1,'tested');
    if (debug) {
        for (const action of ['stop','remove','debug']) {
            expectDebug();
            const row={Id:identity.ids[1],InstanceId:identity.instances[1],ConnectionId:0};
            const result=await bound(Promise.resolve(vscode.commands.executeCommand('jobView.'+action,{job:row}))
                .then(()=> 'accepted',e=>/Wait for PowerShell debugging to finish/i.test(e.message)?'debug-refusal':'other-error'),
                'protected command',6500);
            report('protected',{action,result});
            check(result==='debug-refusal','missing debug guard '+action);
        }
    }
    const initial=await sample('before-draft');
    check(tested===(debug?'debug-refusal':'accepted') && initial.counts===(debug?'011':'001'),'typed result');
    expectDebug();
    // Compare the bridge to VS Code's own direct terminal API, with no submission.
    owned.sendText('#D08',false);
    await pause(950);
    const direct=await sample('draft');
    const generated=await bridge('generated');
    await pause(950);
    const middle=await sample('generated');
    const legacy=await bridge('legacy');
    await pause(1300);
    const before=await sample('legacy');
    expectDebug();
    check([direct,middle,before].every(s=>s.counts===initial.counts),'unexpected job change');
    if(!debug)check(generated && legacy && direct.draft && middle.generated && before.exact,'idle input control');
    if(debug) {
        step='resume';
        fs.writeFileSync(project('release'),'resume',{flag:'wx'});
        if(breakpoint)await bound(session.customRequest('continue',{threadId:stopped.threadId}),'resume',14000);
        check(await until(()=>finished && !vscode.debug.activeDebugSession && fs.existsSync(project('completed')),22000) &&
            Number(fs.readFileSync(project('completed'),'utf8'))===pid,'incomplete debug run');
        report('resumed',{pid});
    }
    step='follow-up';
    await pause(1800);
    const after=await sample('returned');
    await pause(11500);
    const late=await sample('late');
    check(after.counts===initial.counts && late.counts===initial.counts && await reverse(pid)==='ok','late job change or loss');
    report('done',{typed:tested,generated,legacy,exactDuring:before.exact,exactAfter:after.exact,exactLate:late.exact,
        complete:!debug || finished,unread:late.unread});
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
