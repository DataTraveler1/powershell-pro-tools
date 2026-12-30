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
    const kind=config.scenario;
    check(['stop','remove','receive'].includes(kind),'unknown operation');
    const initial=kind==='stop'?'Running':'Completed', changed=kind==='stop'?'Stopped':kind==='receive'?'drained':'absent';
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
    check(details.version==='7.7.1' && details.version===config.engine,'wrong Microsoft PowerShell version');
    report('start',{editor:vscode.version,microsoft:config.version,ps:details.version,enabled,
        host:process.pid,scenario:config.scenario,bundle:config.hash});
    const terminals=()=>vscode.window.terminals.filter(t=>t.creationOptions.isTransient &&
        t.creationOptions.name==='PowerShell Extension' && !t.exitStatus);
    const log=pid=>path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log');
    const fixture=quote(f('Cycle.ps1'));
    const outcomes=[];
    let prior,seq=0;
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
        }
        async function sample(action='audit',expected='') {
            check(!terminal.exitStatus && terminals().length===1 && terminals()[0]===terminal &&
                await terminal.processId===pid && vscode.window.activeTextEditor?.document===doc,'unexpected console or document');
            const number=seq++;
            const args=[phase,kind,number,action];
            if(expected) {
                check(/^[0-9a-f-]{36}$/i.test(expected),'bad fixture ID');
                args.push(quote(expected));
            }
            terminal.sendText('& '+fixture+' '+args.join(' '),true);
            const current=await read(number+'-state',42000);
            check(current.pid===pid && current.shell===config.engine && current.space && current.file==='seed.ps1' && Array.isArray(current.jobs),'invalid receipt');
            await pause(450);
            return current;
        }
        step='prepare independent jobs';
        const state=await sample('prepare');
        const jobs=state.jobs,space=state.space;
        check(jobs.length===4 && jobs.every((j,i)=>j.instance && j.row.State===initial &&
            j.row.Name==='Fixture-'+phase+'-'+['selected','fresh','sentinel','native'][i] &&
            Number.isSafeInteger(j.row.Id) && j.count===1 && j.row.HasMoreData) &&
            new Set(jobs.map(j=>j.instance)).size===4,'unexpected fixture state');
        // Only the command boundary is under test. Capture the original PSJob fields,
        // record the independent job InstanceId and never copy that ID into the product payload.
        const node=i=>({job:jobs[i].row});
        if(phase) check(prior.space!==space && prior.node.job.Id===jobs[0].row.Id &&
            prior.node.job.Name!==jobs[0].row.Name && prior.instance!==jobs[0].instance,'missing number reuse');
        report('identity',{pid,space,shell:state.shell,file:state.file,jobs});
        async function audit(label,action='audit') {
            const current=await sample(action,action==='native'?jobs[3].instance:'');
            check(current.space===space && current.jobs.every(j=>jobs.some(original=>
                original.instance===j.instance && original.row.Id===j.row.Id && original.row.Name===j.row.Name)),
                'unexpected identity change');
            const found=jobs.map(j=>current.jobs.find(actual=>actual.instance===j.instance));
            const states=found.map(j=>kind==='receive' && j?.row.State==='Completed' && !j.row.HasMoreData &&
                j.count===0 ? 'drained' : j?.row.State??'absent');
            report('audit',{label,pid,space,states,counts:found.map(j=>j?.count??null),
                unread:found.map(j=>j?.row.HasMoreData??null)});
            check(states[2]===(action==='finish'?'Completed':initial) && found[2].count===1 &&
                found[2].row.HasMoreData,'bystander changed');
            for(const [index,item] of found.entries()) if(states[index]===initial)
                check(item.count===1 && item.row.HasMoreData,'output unexpectedly drained');
            return states;
        }
        const known=[initial,initial,initial,initial];
        async function measure(index,selection,label) {
            step=label;
            const before=await audit(label+'-before');
            check(before.every((value,i)=>value===known[i]) && before[index]===initial,'unexpected before state');
            const at=Date.now();
            const command=Promise.resolve(vscode.commands.executeCommand('jobView.'+kind,selection))
                .then(()=>'returned',()=>'rejected');
            const call=await bound(command,label,36000);
            const latency=Date.now()-at;
            const transitions=[];
            for(const [round,ms] of [150,1200,3200,6800].entries()) {
                await pause(ms);
                const states=await audit(label+'-'+round);
                check(states.every((value,i)=>i===index || value===known[i]),'collateral job change');
                transitions.push({elapsed:Date.now()-at,state:states[index]});
            }
            const final=transitions.at(-1).state;
            const change=transitions.findIndex(t=>t.state===changed);
            const outcome=final===changed?(change===0?'first-poll':'late'):
                transitions.every(t=>t.state===initial)?'unchanged':'other';
            const result={kind,label,call,latency,outcome,transitions,selectedName:selection.job.Name,
                currentName:jobs[index].row.Name,id:selection.job.Id,currentInstance:jobs[index].instance};
            report('outcome',result);
            outcomes.push({label,call,outcome});
            known[index]=final;
        }
        if(!phase)prior={pid,space,terminal,node:node(0),instance:jobs[0].instance};
        else {
            const receipt=await audit('replacement-arrived');
            check(receipt.every(x=>x===initial),'unavailable replacement job');
            await pause(2900);
            await measure(0,prior.node,'retained');
        }
        await measure(1,node(1),phase?'fresh-replacement':'fresh-original');
        step='independent native comparison';
        const native=await audit('native','native');
        check(native[3]===changed && native.slice(0,3).every((value,i)=>value===known[i]),'native control failed');
        report('native',{kind,id:jobs[3].row.Id,instance:jobs[3].instance,changed});
        await pause(1700);
        check((await audit('last')).every((value,i)=>value===native[i]),'late change');
        const released=await audit('release','finish');
        check(released.every((value,i)=>value===(native[i]==='Running'?'Completed':native[i])) &&
            await reverse(pid)==='ok','failed release or reverse check');
    }
    report('done',{kind,outcomes,native:2,bystanders:2});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message??e).slice(0,120)}))
        .finally(()=>vscode.commands.executeCommand('workbench.action.quit'));
};
