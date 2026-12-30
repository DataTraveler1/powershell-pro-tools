// Real VS Code editor with the shipped host and a service-only observer.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');

const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');

const start = Date.now();
let step='profile', iteration=0;
function report(event, data={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,step,iteration,ms:Date.now()-start,...data})+'\n');
}
function check(ok,name) { if(!ok) throw new Error(name); }
async function until(fn, limit=15000) {
    const end=Date.now()+limit;
    do {
        if(await fn()) return true;
        await pause(120);
    } while(Date.now()<end);
    return false;
}

async function bound(task, name, limit = 35000) {
    let timer;
    try {
        return await Promise.race([task, new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('Deadline: ' + name)), limit);
        })]);
    } finally { clearTimeout(timer); }
}
async function run(context) {
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version==='1.151.1' && ms?.packageJSON.version===config.version &&
        enabled===config.enabled && ppt?.packageJSON.version==='2026.2.1','fixture');
    const api=await bound(ms.activate(),'activation',45000);
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'session startup');
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    const folder=vscode.workspace.workspaceFolders[0].uri;
    const doc=await vscode.workspace.openTextDocument(vscode.Uri.joinPath(folder,'fixture.ps1'));
    await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
    check(await until(()=>vscode.window.activeTextEditor?.document===doc),'editor focus');
    const service=await bound(ppt.activate(),'extension startup',60000);
    check(service?.processId && service.session?.terminal && service.transport?.runspace,'service');
    const transport=service.transport;
    const pid=service.processId;
    const terminal=service.session.terminal;
    const candidate=config.scenario==='candidate';
    report('start',{editor:vscode.version,microsoft:config.version,ps:details.version,enabled,
        scenario:config.scenario,observed:true,pid,runspace:transport.runspace,product:config.product});
    async function verify() {
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===terminal &&
            !terminal.exitStatus && await terminal.processId===pid && service.transport===transport &&
            service.processId===pid && service.session.terminal===terminal,'console identity');
    }
    async function send(text) {
        await verify();
        terminal.sendText(text,true);
    }
    const fixture="& '"+path.join(__dirname,'Jobs.ps1').replaceAll("'","''")+"' ";
    async function read(tag) {
        const file=path.join(__dirname,tag+'.json');
        check(await until(()=>fs.existsSync(file),30000),'missing '+tag);
        const info=JSON.parse(fs.readFileSync(file,'utf8'));
        check(info.pid===pid && info.runspace===transport.runspace,'terminal runspace');
        return info;
    }
    step='prepare independent job output';
    await verify();
    await bound(transport.confirm(pid),'reverse connection');
    const plan=[
        {mode:'control',ms:6000},
        ...Array.from({length:4},(_,i)=>(i%2?[10002,10001,10000,9999]:[9999,10000,10001,10002])
            .map(ms=>({mode:'boundary',ms}))).flat(),
        {mode:'stale',ms:-1000},
        {mode:'far',ms:12500},
        {mode:'far',ms:60000},
        {mode:'stale',ms:500,delay:1200},
        {mode:'held',ms:4000,delay:2300},
        {mode:'held',ms:10000},
        {mode:'control',ms:6000}
    ];
    await send(fixture+'prepare '+plan.length);
    const ready=await read('ready');
    check(ready.hostHash===config.hostHash && ready.ids.length===plan.length &&
        new Set(ready.ids).size===plan.length && ready.ids.every(x=>Number.isSafeInteger(x)&&x>0),'fixture identities');
    report('loaded',{hostHash:ready.hostHash,jobs:ready.ids.length});
    step='exact budgets';
    const exact=new Map(Object.entries({
        '-1000':0,'-1':0,'0':0,'1':1,'25':25,'9998':9998,'9999':9999,'10000':10000,
        '10001':10000,'10002':10000,'10003':10000,'10049':10000,'10050':10000,
        '10051':0,'10052':0,'12500':0,min:0,max:0,wrap:0,far:0,last:1
    }));
    check(Array.isArray(ready.tests) && ready.tests.length===(candidate?exact.size:0),'helper identity');
    for(const test of ready.tests) {
        const expected=exact.get(test.label);
        check(expected!==undefined && (expected?test.timeout===expected:test.rejected===true),'exact boundary '+test.label);
        exact.delete(test.label);
        report('exact',test);
    }
    const outcomes=new Map();
    const audit=async i=>{
        step='audit '+i;
        await send(fixture+'audit '+i);
        const state=await read('audit-'+i);
        check(state.jobs.length===plan.length && new Set(state.jobs.map(j=>j.job)).size===plan.length,'incomplete audit');
        for(const job of state.jobs){
            const unread=outcomes.get(job.job)!=='ok';
            check(ready.ids.includes(job.job) && job.complete && job.pending===unread && job.count===(unread?1:0),
                'job output inconsistent '+job.job);
        }
        report('audit',{i,unread:state.jobs.filter(j=>j.pending).map(j=>j.job),checked:state.jobs.length});
        await pause(450);
    };
    await audit(0);
    let unexpected=0;
    for(let i=0;i<plan.length;i++){
        iteration=i+1;
        const {mode,ms,delay=0}=plan[i];
        const id=ready.ids[i];
        step=mode+' '+ms;
        const held=mode==='held';
        if(held){
            await send(fixture+'wait '+iteration);
            await read('busy-'+iteration);
            await pause(600);
        }
        let reason, elapsed, sentAfter;
        try {
            const created=performance.now();
            const expires=Date.now()+ms;
            if(delay)await pause(delay);
            await verify();
            sentAfter=performance.now()-created;
            const answer=await bound(service.invokeMethod('ExecuteEditorCommand',['ReceiveJob',id,'',expires],false),
                'editor command',16000);
            elapsed=performance.now()-created;
            const error=answer.Error||'';
            reason=!error?'ok':error.includes('Editor command expired')?'expired':
                error.includes('CanceledException')?'cancelled':'other';
            report('request',{id,mode,requested:ms,sentAfter:+sentAfter.toFixed(3),elapsed:+elapsed.toFixed(3),reason});
            outcomes.set(id,reason);
        } finally {
            if(held) {
                check(!fs.existsSync(path.join(__dirname,'release-'+iteration+'.json')),'unsolicited prompt input');
                await send('[void]'+iteration);
                check((await read('release-'+iteration)).deliberate,'prompt received other input');
                report('released',{id,deliberate:true});
                await pause(600);
            }
        }
        // A budget here is generated on the client. Transit time and clock
        // differences change what the host actually receives. The separate
        // exact cases above test the 50 ms margin deterministically.
        const valid=mode==='control'?reason==='ok':
            mode==='stale'||mode==='far'?reason==='expired':
            held?(reason==='cancelled'||reason==='expired') && sentAfter<ms-500 &&
                elapsed>=ms-250 && elapsed<ms+1500:
            reason==='ok'||(!candidate&&reason==='expired');
        if(!valid){++unexpected;report('unexpected',{id,mode,requested:ms,reason});}
        if(held || i===16 || i===20)await audit(iteration);
    }
    await audit(50);
    await pause(3500);
    await audit(51);
    await bound(transport.confirm(pid),'final reverse check');
    await verify();
    const accepted=[...outcomes.values()].filter(status=>status==='ok').length;
    report('result',{requests:plan.length,accepted,unread:plan.length-accepted,unexpected,
        exact:ready.tests.length,held:2,connected:true,noReplay:true});
    check(outcomes.size===plan.length && unexpected===0,'unexpected outcome count '+unexpected);
    report('done',{matched:true,measured:true,requests:plan.length,noReplay:true});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{message:String(e?.message??e).slice(0,140)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
