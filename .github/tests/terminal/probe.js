// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
let phase=0;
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
    const observed=config.scenario==='observer';
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version==='1.151.1' && enabled===config.enabled &&
        ms?.packageJSON.version===config.version && ppt?.packageJSON.version==='2026.2.1','fixture');
    step='activation';
    const uri=vscode.Uri.joinPath(vscode.workspace.workspaceFolders[0].uri,'seed.ps1');
    const doc=await vscode.workspace.openTextDocument(uri);
    await vscode.window.showTextDocument(doc,{preview:false});
    check(await until(()=>ms.isActive && ppt.isActive,90000),'inactive extension');
    const api=ms.exports;
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'startup');
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    const observer=observed ? ppt.exports : undefined;
    let refreshes=0;
    if(observed) {
        check(observer?.jobs && observer?.generation,'missing provider observer');
        context.subscriptions.push(observer.jobs.onDidChangeTreeData(()=>{refreshes++;}));
    }
    report('start',{editor:vscode.version,microsoft:config.version,ps:details.version,enabled,
        host:process.pid,scenario:config.scenario,bundle:config.hash});
    const terminals=()=>vscode.window.terminals.filter(t=>t.creationOptions.isTransient &&
        t.creationOptions.name==='PowerShell Extension' && !t.exitStatus);
    const log=pid=>path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log');
    const fixture=quote(f('Cycle.ps1'));
    async function receive(row,label) {
        const at=Date.now();
        const attempt=Promise.resolve(vscode.commands.executeCommand('jobView.receive',row))
            .then(()=>true,()=>false);
        const resolved=await bound(attempt,label,22000);
        report('receive',{label,resolved,elapsed:Date.now()-at,id:row.job.Id,name:row.job.Name});
        return resolved;
    }
    let prior,outcome;
    for(phase=0;phase<2;phase++) {
        if(phase) {
            step='Microsoft restart';
            report('restart',{pid:prior.pid,previous:prior.space});
            await bound(vscode.commands.executeCommand('PowerShell.RestartSession'),'restart',65000);
            await bound(api.waitUntilStarted(id),'replacement',50000);
        }
        step='verify console and reverse endpoint';
        let terminal,pid;
        check(await until(async()=>{
            const candidates=terminals();
            if(candidates.length!==1 || candidates[0]===prior?.terminal) return false;
            const t=candidates[0], n=await bound(t.processId,'terminal PID',6000);
            if(t.exitStatus || !Number.isSafeInteger(n) || n===prior?.pid || !fs.existsSync(log(n)))return false;
            check(path.relative(t.creationOptions.shellPath,details.exePath)==='','unexpected executable');
            if(await reverse(n)!=='ok') return false;
            terminal=t;pid=n;
            return true;
        },70000),'missing connection');
        await pause(2200);
        if(phase) {
            check(await until(async()=>await reverse(prior.pid)==='ENOENT'),'prior listener present');
            if(observed)check(observer.generation()!==prior.generation && refreshes>prior.refreshes,'provider did not refresh');
        }
        const n=phase*10;
        async function sample(index) {
            check(!terminal.exitStatus && terminals().length===1 && terminals()[0]===terminal &&
                await terminal.processId===pid && vscode.window.activeTextEditor?.document===doc,'unexpected console or document');
            const action=index?'audit':'prepare';
            terminal.sendText('& '+fixture+' '+(n+index)+' '+action,true);
            const current=await read((n+index)+'-'+action,32000);
            check(current.pid===pid && current.space && current.file==='seed.ps1' &&
                current.jobs.length===3 && current.jobs.every((j,i)=>j.instance && j.row.State==='Completed' &&
                    j.row.Name==='Fixture-'+n+'-'+['selected','fresh','sentinel'][i] &&
                    Number.isSafeInteger(j.row.Id) && j.count===Number(j.row.HasMoreData)),'invalid receipt');
            await pause(450);
            return current;
        }
        step='prepare completed jobs';
        const state=await sample(0);
        const space=state.space;
        check(state.jobs.every(j=>j.count===1) && new Set(state.jobs.map(j=>j.instance)).size===3,'unavailable output');
        if(phase) check(prior.space!==space && prior.node.job.Id===state.jobs[0].row.Id &&
            prior.node.job.Name!==state.jobs[0].row.Name && prior.instance!==state.jobs[0].instance,'missing number reuse');
        report('identity',{pid,space,shell:state.shell,file:state.file,jobs:state.jobs,refreshes,generation:observer?.generation()});
        async function audit(index,label) {
            const current=await sample(index);
            check(current.space===space && current.jobs.every((j,i)=>j.instance===state.jobs[i].instance &&
                j.row.Id===state.jobs[i].row.Id),'unexpected identity change');
            const counts=current.jobs.map(j=>j.count).join('');
            report('audit',{pid,space,label,counts,selected:current.jobs[0].instance});
            return counts;
        }
        step='capture selection';
        // Exact package receives PSJob-shaped arguments. Only the observer can retain
        // the original TreeItem object and confirm that its provider has refreshed.
        const rows=observed ? await bound(observer.jobs.getNodes(),'fetch provider') :
            state.jobs.map(j=>({job:j.row}));
        const select=i=>rows.find(node=>node.job.Id===state.jobs[i].row.Id);
        check(rows.length===3 && state.jobs.every((j,i)=>select(i)?.job.Name===j.row.Name &&
            select(i).job.HasMoreData && (!observed || select(i).contextValue==='jobcompleted')),'invalid tree rows');
        check(await audit(1,'before')==='111','output changed during capture');
        if(!phase) {
            prior={pid,space,terminal,node:select(0),instance:state.jobs[0].instance,generation:observer?.generation(),refreshes};
            step='original fresh control';
            check(await receive(select(1),'fresh-original'),'fresh request failed');
            check(await audit(2,'original-control')==='101','wrong original job');
            continue;
        }
        step='quiet control';
        await pause(3500);
        check(await audit(2,'delayed-before')==='111','spontaneous delivery');
        step='retained selection';
        const resolved=await receive(prior.node,'retained');
        const counts=await audit(3,'after-retained');
        check(['011','111'].includes(counts),'wrong bystander');
        outcome=counts==='011'?'drained-replacement':resolved?'unread-returned':'unread-rejected';
        report('result',{outcome,resolved,old:prior.instance,current:state.jobs[0].instance,id:prior.node.job.Id,
            oldName:prior.node.job.Name,newName:select(0).job.Name});
        step='replacement fresh control';
        check(await receive(select(1),'fresh-replacement'),'fresh replacement request failed');
        const expected=counts[0]+'01';
        check(await audit(4,'replacement-control')===expected,'wrong replacement control');
        await pause(11500);
        check(await audit(5,'late')===expected && await reverse(pid)==='ok','late delivery or disconnection');
        report('done',{outcome,controls:2,unreadSentinel:true,observer:observed,refreshes});
    }
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message??e).slice(0,120)}))
        .finally(()=>vscode.commands.executeCommand('workbench.action.quit'));
};
