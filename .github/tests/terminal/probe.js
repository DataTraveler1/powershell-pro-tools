// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const marker = path.join(__dirname, 'phase');
const phase = fs.existsSync(marker) ? fs.readFileSync(marker, 'utf8') : 'cold';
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

async function run(context) {
    const scenario=config.scenario;
    const enabled = vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt = vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version === '1.151.1' && ms?.packageJSON.version === config.version &&
        enabled===config.enabled && !!ppt,'fixture');
    step='editor startup';
    const api = await bound(ms.activate(),'activation',45000);
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'session startup');
    const details = await bound(api.getPowerShellVersionDetails(id),'identity');
    const folder=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const bPath=path.join(folder,'other.ps1');
    fs.writeFileSync(bPath,'# Second editor',{flag:'wx'});
    const a=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
    const b=await vscode.workspace.openTextDocument(vscode.Uri.file(bPath));
    const select=async doc=>{
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        check(vscode.window.activeTextEditor?.document===doc,'editor mismatch');
    };
    const tab=()=>vscode.window.activeTextEditor?.document===a?'A':vscode.window.activeTextEditor?.document===b?'B':'other';
    await select(a);
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    const switches=[];
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(e=>{
        if (!e) { report('cleared'); return; }
        const name=e.document===a?'A':e.document===b?'B':'other';
        switches.push({tab:name,ms:Date.now()-start});
        report('editor',{tab:name});
    }));
    const cmd=async (name,limit=20000)=>bound(vscode.commands.executeCommand(name), name,limit);
    let owned, pid, sequence=0;
    const acquire=async()=>{
        const terminals=vscode.window.terminals;
        check(terminals.length===1,'terminal count');
        owned=terminals[0];
        pid=await bound(owned.processId,'pid',4000);
        const options=owned.creationOptions;
        check(Number.isSafeInteger(pid) && pid>0 && !owned.exitStatus && options.isTransient &&
            path.relative(options.shellPath,details.exePath)==='' && options.name==='PowerShell Extension' &&
            fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'ownership');
        check(await until(async()=>await reverse(pid)==='ok',55000),'unavailable endpoint');
        report('verified',{pid});
        await pause(600);
    };
    const send=async text=>{
        check(vscode.window.terminals.includes(owned) && !owned.exitStatus && await owned.processId===pid,'lost console');
        owned.sendText(text,true);
    };
    const exists=f=>fs.existsSync(f)&&fs.statSync(f).size>0;
    const quote=file=>"'"+file.replace(/'/g,"''")+"'";
    const servers=new Map();
    const child=async index=>{
        step='create local child '+index;
        const output=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(output),'unexpected fixture file');
        await send('& '+quote(path.join(__dirname,'LocalSession.ps1'))+' '+index);
        check(await until(()=>exists(output),35000),'missing fixture file');
        const data=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',{index,...data});
        check(data.pid===pid && data.initialState==='Opened' && data.childEdition==='Desktop' &&
            data.childPid?.PSComputerName==='localhost' && data.childPid.RunspaceId===data.sessionRunspace &&
            data.childPid.value>0 && data.childPid.value!==pid && Number.isInteger(data.sessionId),'local child identity');
        check(/^[0-9a-f-]{36}$/i.test(data.serverRunspace),'missing server identity');
        servers.set(data.childPid.value,data.serverRunspace);
        await pause(350);
        return data;
    };
    await acquire();
    const first=await child(1);
    const count=20;
    const began=Date.now();
    const ledger=path.join(__dirname,'ledger.jsonl');
    check(!fs.existsSync(ledger),'unexpected ledger');
    const read=()=>!exists(ledger)?[]:fs.readFileSync(ledger,'utf8').trim().split(/\r?\n/).map(line=>JSON.parse(line));
    const assertConsole=async()=>{
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
            !owned.exitStatus && await owned.processId===pid && tab()==='A' && !a.isDirty,'editor or terminal replaced');
        check(vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions')===enabled,'persistence changed');
    };
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'sample',operation,target,member,arguments:args});
    const get=async(target,member)=>{
        const reply=await call('get',target,member);
        check(reply?.success && reply.id==='sample','read '+member);
        return reply.result;
    };
    const scopes=new Set(), workers=new Set(), references=[];
    const handles=async()=>{
        const list=await get({path:['window']},'terminals');
        check(list.kind==='array'&&list.items.length===1,'terminal list');
        const terminal=list.items[0];
        const editor=await get({path:['window']},'activeTextEditor');
        const doc=await get(editor,'document');
        const scope=terminal.handleScope;
        check(scope && !scopes.has(scope) && [terminal,editor,doc].every(h=>h.kind==='handle'&&
            h.handleScope===scope && Number.isSafeInteger(h.handle)),'missing or repeated scope');
        check((await get(terminal,'name')).value===owned.name && (await get(doc,'fileName')).value===a.fileName,'wrong handles');
        scopes.add(scope);
        return {terminal,editor,doc};
    };
    const write=(terminal,action,cycle)=>call('invoke',terminal,'sendText',[
        {kind:'primitive',value:'& '+quote(path.join(__dirname,'Reconnect.ps1'))+' '+action+' '+cycle},
        {kind:'primitive',value:true}
    ]);
    let n=0;
    const expect=async(action,cycle)=>{
        check(await until(()=>read().length>n,20000),'missing ledger entry');
        const records=read();
        const entry=records[n++];
        report('marker',entry);
        check(entry.success && records.length===n && entry.action===action && entry.cycle===cycle &&
            entry.pid===pid && entry.runspace===first.runspace && entry.child===first.sessionRunspace &&
            entry.childPid===first.childPid.value && /^[0-9a-f-]{36}$/i.test(entry.worker),'wrong or duplicate delivery');
        return entry.worker;
    };
    const deliver=async(ref,cycle)=>{
        await assertConsole();
        check((await write(ref.terminal,'check',cycle))?.success,'current handle write refused');
        const worker=await expect('check',cycle);
        check(!workers.has(worker),'reused worker');
        workers.add(worker);
        return worker;
    };
    const reject=async reply=>check(reply?.id==='sample' && reply.success===false &&
        reply.error?.includes('Stale VS Code API object handle'),'unexpected stale response');
    step='initial confirmation';
    let current=await handles();
    let worker=await deliver(current,0);
    references.push(current);
    for(let cycle=1;cycle<=count;cycle++){
        step='controlled loss '+cycle;
        await pause(Math.max(1200,began+cycle*15000-Date.now()));
        await assertConsole();
        check(await reverse(pid)==='ok' && read().length===n,'unrequested loss or duplicate');
        const started=Date.now();
        await send('& '+quote(path.join(__dirname,'Reconnect.ps1'))+' loss '+cycle);
        check(await expect('loss',cycle)===worker,'unexpected worker');
        step='automatic recovery '+cycle;
        check(await until(async()=>await reverse(pid)==='ok',65000),'reverse confirmation failed');
        const elapsed=Date.now()-started;
        const previous=current;
        current=await handles();
        const reused=['terminal','editor','doc'].filter(k=>current[k].handle===previous[k].handle).length;
        step='stale references '+cycle;
        for (const old of new Set([references[0],previous])){
            await reject(await call('get',old.editor,'document'));
            await reject(await call('get',old.doc,'fileName'));
            await reject(await call('release',old.terminal));
            await reject(await write(old.terminal,'check',-cycle));
        }
        step='fresh delivery '+cycle;
        worker=await deliver(current,cycle);
        references.push(current);
        report('recovery',{cycle,elapsed,pid,worker,scopes:scopes.size,reused,stale:cycle===1?4:8});
    }
    step='final checks';
    await pause(2500);
    await assertConsole();
    const records=read();
    check(records.length===2*count+1 && records.every((entry,i)=>entry.cycle===Math.ceil(i/2) &&
        entry.action===(i%2?'loss':'check')),'duplicate or delayed delivery');
    const connected=await reverse(pid)==='ok';
    check(connected && scopes.size===count+1 && workers.size===count+1 && Date.now()-began>=300000,'endurance result');
    report('result',{scenario,connected,matched:true,noReplay:true,pid,recoveries:count,deliveries:count+1,
        workers:workers.size,scopes:scopes.size,elapsed:Date.now()-began});
    report('done',{recoveries:count,matched:true});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
