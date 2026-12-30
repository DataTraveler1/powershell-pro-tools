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
    const a=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
    if(phase==='cold')await vscode.window.showTextDocument(a,{preview:false});
    check(await until(()=>vscode.window.activeTextEditor?.document===a),'restored editor');
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    let owned, pid;
    const acquire=async()=>{
        const terminals=vscode.window.terminals.filter(t=>t.creationOptions.isTransient && t.creationOptions.name==='PowerShell Extension');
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
    check(['cold','returned'].includes(phase),'unexpected phase');
    await acquire();
    const f=name=>path.join(__dirname,name);
    const fixture=quote(f('Cycle.ps1'));
    let local;
    async function read(name,limit=16000) {
        const where=f(name+'.json');
        check(await until(()=>exists(where),limit),'no '+name);
        const data=JSON.parse(fs.readFileSync(where,'utf8'));
        check(data.pid===pid && data.id && data.id===(local ||= data.id),'unexpected process or runspace');
        return data;
    }
    const previous=f('before.json');
    const receive=job=>vscode.commands.executeCommand('jobView.receive',{job:{Id:job}});
    const prepare=async n=>{
        await send('& '+fixture+' '+n+' prepare');
        const current=await read(n+'-prepare',35000);
        check(current.ids.length===3,'unexpected job count');
        await pause(600);
        return current.ids;
    };
    const phaseId=Number(process.env.VSCODE_PID);
    if (phase==='cold'){
        step='prepare old request';
        const ids=await prepare(1);
        const original={pid,local,job:ids[0],host:process.pid,app:phaseId};
        fs.writeFileSync(previous,JSON.stringify(original),{flag:'wx'});
        await send('& '+fixture+' 1 interrupted');
        await read('1-interrupted-start');
        const held=Date.now();
        await pause(60050);
        report('held',{elapsed:Date.now()-held,unanswered:!exists(f('1-interrupted-finish.json'))});
        check(Date.now()-held>=60000 && !exists(f('1-interrupted-finish.json')),'unsolicited input');
        step='reload with pending request';
        let settled=false;
        const requested=Date.now();
        const complete=ok=>{settled=true;report('settlement',{ok,elapsed:Date.now()-requested});};
        Promise.resolve(receive(ids[0])).then(()=>complete(true),()=>complete(false));
        await pause(1200);
        check(!settled && !exists(f('1-interrupted-finish.json')),'not waiting behind prompt');
        report('reload',{...original,pending:true,elapsed:Date.now()-requested});
        fs.writeFileSync(marker,'returned',{flag:'wx'});
        try {await vscode.commands.executeCommand('workbench.action.reloadWindow');}
        catch(e) {
            if(e?.message!=='Canceled') throw e;
            report('reload-promise-cancelled',{requestOutstanding:!settled});
        }
        return;
    }
    step='check retired owner';
    const prior=JSON.parse(fs.readFileSync(previous,'utf8'));
    const gone=()=>{try {process.kill(prior.pid,0);return false;}catch(e){return e.code==='ESRCH';}};
    const terminated=await until(gone,30000);
    const endpoint=await reverse(prior.pid);
    report('retired',{pid,app:phaseId,host:process.pid,old:prior.pid,terminated,endpoint,terminals:vscode.window.terminals.length});
    check(terminated && endpoint==='ENOENT' && pid!==prior.pid && process.pid!==prior.host && prior.app===phaseId,'old session not retired');
    const oldFinish=f('1-interrupted-finish.json');
    const oldStatus=()=>exists(oldFinish)?JSON.parse(fs.readFileSync(oldFinish,'utf8')).empty?'empty':'input':'no-reply';
    check(oldStatus()!=='input','unsolicited old input');
    step='prepare replacement jobs';
    const ids=await prepare(2);
    check(prior.local!==local && ids[0]===prior.job,'reference or ID reuse condition');
    async function audit(n,delivered){
        step='audit '+n;
        await send('& '+fixture+' '+n+' audit');
        const state=await read(n+'-audit');
        check(state.jobs.length===3 && state.jobs.every(j=>j.complete && ids.includes(j.num) &&
            j.data===!delivered.includes(j.num) && j.out===Number(j.data)),'unexpected job consumption');
        check(await reverse(pid)==='ok' && vscode.window.terminals.includes(owned) && !owned.exitStatus &&
            await owned.processId===pid && oldStatus()!=='input','session or input drift');
        report('audit',{pid,local,n,originalNumber:prior.job,unread:state.jobs.filter(j=>j.data).map(j=>j.num),delivered});
        await pause(500);
    }
    await pause(12000);
    await audit(2,[]);
    step='idle';
    const began=Date.now();
    report('dwell',{seconds:600});
    await pause(600100);
    const elapsed=Date.now()-began;
    check(elapsed>=600000,'short dwell');
    await audit(3,[]);
    step='new prompt';
    await send('& '+fixture+' 4 held');
    await read('4-held-start');
    await pause(650);
    let drained=false;
    const request=Promise.resolve(receive(ids[1])).then(()=>{drained=true;return true;},()=>false);
    await pause(2800);
    check(!drained && !exists(f('4-held-finish.json')),'unexpected prompt input');
    await send('[void]4');
    const answer=await read('4-held-finish');
    check(answer.deliberate && await bound(request,'new delivery',12000),'missing fresh output');
    await pause(800);
    await audit(4,[ids[1]]);
    await pause(4500);
    await audit(5,[ids[1]]);
    check(!fs.existsSync(f('1-interrupted-finish.json')) || oldStatus()==='empty','old input');
    report('result',{pid,local,elapsed,unreadOriginal:true,oldPrompt:oldStatus(),deliberate:answer.deliberate,
        delivered:1,reused:true,connected:true,noReplay:true});
    report('done',{matched:true});
}
exports.activate=context=>{
    if(process.platform!=='win32'||process.env.GITHUB_ACTIONS!=='true'||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).then(()=>{
        if(phase==='returned')return vscode.commands.executeCommand('workbench.action.quit');
    },e=>{
        report('failure',{step,reason:String(e?.message??e).slice(0,120)});
        return vscode.commands.executeCommand('workbench.action.quit');
    });
};
