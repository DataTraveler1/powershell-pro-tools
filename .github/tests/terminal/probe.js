// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');

const phase = config.launch;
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

const file = name => path.join(__dirname,name);
const quote = s => "'"+s.replace(/'/g,"''")+"'";
const read = f => JSON.parse(fs.readFileSync(f,'utf8'));
const lines = f => fs.existsSync(f) ? fs.readFileSync(f,'utf8').trim().split(/\r?\n/) : [];
const history = Array.from({length:phase-1},(_,i)=>read(file('state-'+(i+1)+'.json')));

async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const settings=vscode.workspace.getConfiguration('terminal.integrated');
    const enabled=settings.get('enablePersistentSessions');
    const restore=vscode.workspace.getConfiguration('window').inspect('restoreWindows');
    const revive=settings.inspect('persistentSessionReviveProcess');
    const policy=settings.get('persistentSessionReviveProcess');
    const behavior=vscode.workspace.getConfiguration('window').get('restoreWindows');
    const unset=[restore,revive].every(entry=>entry && entry.globalValue===undefined && entry.workspaceValue===undefined &&
        entry.workspaceFolderValue===undefined);
    report('defaults',{enabled,restore:behavior,restoreDefault:restore?.defaultValue,revive:policy,reviveDefault:revive?.defaultValue,unset});
    check(unset && policy===revive.defaultValue && behavior===restore.defaultValue,'unexpected setting override');
    check(['never','onExit','onExitAndWindowClose'].includes(policy),'unexpected revival policy');
    const project=vscode.workspace.workspaceFolders?.[0]?.uri.fsPath;
    const sameWorkspace=!!project && path.relative(config.project,project)==='' && vscode.workspace.workspaceFolders.length===1;
    report('launch',{editor:vscode.version,version:ms?.packageJSON.version,enabled,product:ppt?.packageJSON.version,
        extensionPid:process.pid,workspace:sameWorkspace,restored:phase>1});
    check(vscode.version==='1.151.1' && ms?.packageJSON.version===config.version && enabled===config.enabled &&
        ppt?.packageJSON.version==='2026.2.1','fixture');
    check(sameWorkspace,'missing workspace');
    const seed=path.join(project,'seed.ps1');
    const matchesEditor=()=>vscode.window.activeTextEditor?.document.uri.scheme==='file' &&
        path.relative(seed,vscode.window.activeTextEditor.document.fileName)==='' && !vscode.window.activeTextEditor.document.isDirty;
    step='automatic document restoration';
    if(phase===1) await vscode.window.showTextDocument(await vscode.workspace.openTextDocument(vscode.Uri.file(seed)),{preview:false});
    check(await until(matchesEditor,20000),'missing active document');
    step='automatic activation';
    check(await until(()=>ms.isActive && ppt.isActive,85000),'extensions inactive');
    const api=ms.exports;
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'session startup');
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario:'relaunch',
        active:true,automatic:true,editorRestored:phase>1});
    const integrated=()=>vscode.window.terminals.filter(t=>t.creationOptions.name==='PowerShell Extension' &&
        t.creationOptions.isTransient && t.creationOptions.shellPath && path.relative(t.creationOptions.shellPath,details.exePath)==='');
    step='console identity';
    check(await until(()=>integrated().length===1),'unexpected PowerShell terminal count');
    const owned=integrated()[0];
    const pid=await bound(owned.processId,'editor pid',7000);
    check(Number.isSafeInteger(pid) && pid>0 && !owned.exitStatus &&
        fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'missing owner proof');
    check(await until(async()=>await reverse(pid)==='ok',55000),'reverse pipe');
    const others=()=>vscode.window.terminals.filter(t=>t!==owned);
    step='ordinary terminal restoration';
    await pause(2500);
    const expect=phase>1 && enabled && policy!=='never';
    if(expect) await until(()=>others().length===1,22000);
    const prior=others();
    const boot=file('boot.txt');
    const previousIds=await Promise.all(prior.map(t=>bound(t.processId,'startup PID',10000)));
    check(previousIds.every(n=>Number.isSafeInteger(n)&&n>0&&n!==pid),'unidentified terminal');
    report('classify',{ids:previousIds,labels:prior.map(t=>t.name==='PPT-control'?'fixture':t.name===owned.name?'same':'other')});
    const reply=file('class-'+phase+'.json');
    check(await until(()=>fs.existsSync(reply),15000),'control classification timeout');
    const observed=read(reply);
    const revived=prior.filter((_,i)=>observed.controls.includes(previousIds[i]));
    const unrelated=prior.filter(t=>!revived.includes(t));
    if(expect) await until(()=>lines(boot).length===phase,10000);
    report('restore',{pid,expected:Number(expect),found:revived.length,owned:integrated().length,other:unrelated.length,
        unrelated:observed.other,starts:lines(boot).length});
    check(revived.length===Number(expect) && lines(boot).length===phase-1+Number(expect),'unexpected revived terminal count');
    check(unrelated.length<2 && observed.other.every(k=>['pwsh','powershell','cmd'].includes(k)),'unexpected additional terminal');
    const ordinary=expect?revived[0]:vscode.window.createTerminal({name:'PPT-control',shellPath:process.env.ComSpec,
        shellArgs:['/d','/q','/k',file('Control.cmd')]});
    ordinary.show(true);
    const ordinaryPid=await bound(ordinary.processId,'ordinary pid',18000);
    const title=()=>ordinary.name==='PPT-control'?'fixture':!ordinary.name?'pending':ordinary.name===owned.name?'same':'other';
    const before=title();
    await until(()=>title()==='fixture',2500);
    const controlsMatch=()=>others().length===1+unrelated.length && others().includes(ordinary) &&
        unrelated.every(t=>others().includes(t) && !t.exitStatus);
    report('control',{expected:expect,before,after:title(),ordinaryPid,isId:Number.isSafeInteger(ordinaryPid),
        distinct:ordinaryPid!==pid,live:!ordinary.exitStatus,tracked:controlsMatch()});
    check(Number.isSafeInteger(ordinaryPid) && ordinaryPid>0 && ordinaryPid!==pid,'control PID');
    check(!ordinary.exitStatus && controlsMatch(),'control identity');
    report('identity',{pid,ordinaryPid,extensionPid:process.pid,revived:expect});
    check(await until(()=>fs.existsSync(file('identified-'+phase)),10000),'missing process acknowledgement');
    check(await until(()=>lines(boot).length===phase,10000) && lines(boot).every(line=>line==='fixture'),'missing control launch');

    // Verify the restored terminal accepts fresh input, with a new shell environment.
    const terminalLog=file('control-'+phase+'.txt');
    ordinary.sendText('if defined PPT_RELAUNCH_NONCE (echo stale>>"'+terminalLog+'") else (echo fresh>>"'+terminalLog+'")',true);
    check(await until(()=>lines(terminalLog)[0]==='fresh'),'stale or absent control process');
    ordinary.sendText('set "PPT_RELAUNCH_NONCE=live"',true);
    ordinary.sendText('if defined PPT_RELAUNCH_NONCE echo live>>"'+terminalLog+'"',true);
    check(await until(()=>lines(terminalLog).join(',')==='fresh,live'),'ordinary terminal lost state');
    step='reverse handles';
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'sample',operation,target,member,arguments:args});
    const get=async(target,member)=>{
        const reply=await call('get',target,member);
        check(reply?.success && reply.id==='sample','read '+member);
        return reply.result;
    };
    const list=await get({path:['window']},'terminals');
    check(list.kind==='array' && list.items.length===2+unrelated.length,'terminal handles');
    const names=[]; for(const t of list.items) names.push((await get(t,'name')).value);
    check(names.filter(name=>name===owned.name).length===1 && names.includes(ordinary.name) && ordinary.name!==owned.name,'terminal handle names');
    const terminal=list.items[names.indexOf(owned.name)];
    const editor=await get({path:['window']},'activeTextEditor');
    const doc=await get(editor,'document');
    const scope=terminal.handleScope;
    check(scope && !history.some(h=>h.terminal.handleScope===scope) && [terminal,editor,doc].every(h=>h.kind==='handle' &&
        h.handleScope===scope && Number.isSafeInteger(h.handle)),'missing or repeated scope');
    check(path.relative((await get(doc,'fileName')).value,seed)==='','wrong editor document');
    const write=(target,text)=>call('invoke',target,'sendText',[{kind:'primitive',value:text},{kind:'primitive',value:true}]);
    const stale=file('unexpected.txt');
    const reject=async reply=>check(reply?.success===false && reply.error?.includes('Stale VS Code API object handle'),'stale reference accepted');
    step='stale handle isolation';
    for(const h of history){
        await reject(await call('get',h.editor,'document'));
        await reject(await call('get',h.doc,'fileName'));
        await reject(await call('release',h.terminal));
        await reject(await write(h.terminal,'[IO.File]::AppendAllText('+quote(stale)+',"stale")'));
    }
    report('references',{newScope:true,oldScopes:history.length,rejected:history.length*4});
    step='job delivery';
    const send=async action=>{
        const result=file(phase+'-'+action+'.json');
        check(!fs.existsSync(result) && !owned.exitStatus && await owned.processId===pid,'unexpected job state');
        check((await write(terminal,'& '+quote(file('Cycle.ps1'))+' '+phase+' '+action))?.success,'reverse delivery');
        check(await until(()=>fs.existsSync(result),25000),'missing job receipt');
        const obj=read(result);
        check(obj.pid===pid && obj.id && !history.some(h=>h.runspace===obj.id),'wrong process or runspace');
        return obj;
    };
    const initial=await send('prepare');
    const [fresh,held]=initial.ids;
    check(initial.ids.length===2 && fresh>0 && held>0 && fresh!==held,'job fixture');
    await pause(650);
    await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:fresh}}),'forward delivery',20000);
    await pause(600);
    const end=await send('audit');
    check(initial.id===end.id && end.jobs.length===2 && end.jobs.every(j=>j.complete &&
        (j.num===fresh?!j.data && j.out===0:j.num===held && j.data && j.out===1)),'job output audit');
    report('delivery',{pid,runspace:end.id,fresh,held,consumed:1,unread:1});
    const marker=file('receipt-'+phase+'.txt');
    const value=pid+'|'+end.id;
    check((await write(terminal,'[IO.File]::AppendAllText('+quote(marker)+',([string]$PID+"|"+[Runspace]::DefaultRunspace.InstanceId.ToString()))'))?.success,'marker delivery');
    check(await until(()=>fs.existsSync(marker)),'missing marker');
    ordinary.sendText('if defined PPT_RELAUNCH_NONCE echo final>>"'+terminalLog+'"',true);
    await pause(4500);
    step='final identity and replay audit';
    const current={terminal,editor,doc,runspace:end.id,value};
    for(const [index,ref] of [...history,current].entries()){
        check(fs.readFileSync(file('receipt-'+(index+1)+'.txt'),'utf8')===ref.value,'wrong delivery or replay');
        check(lines(file('control-'+(index+1)+'.txt')).join(',')==='fresh,live,final','control marker mismatch');
    }
    check(!fs.existsSync(stale) && matchesEditor() && await reverse(pid)==='ok' && integrated().length===1 && integrated()[0]===owned &&
        await owned.processId===pid && !owned.exitStatus && controlsMatch() && lines(boot).length===phase &&
        !ordinary.exitStatus && await ordinary.processId===ordinaryPid,'unexpected endpoint, command or terminal');
    fs.writeFileSync(file('state-'+phase+'.json'),JSON.stringify(current),{flag:'wx'});
    report('result',{pid,ordinaryPid,revived:expect,runspace:end.id,connected:true,matching:true,noReplay:true,control:true});
    report('done',{automatic:true,matched:true});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
