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
    await vscode.window.showTextDocument(a,{preview:false});
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    let owned, pid;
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
    await acquire();
    const f=name=>path.join(__dirname,name);
    const fixture=quote(f('Cycle.ps1'));
    let local, nextId=0;
    async function read(name,limit=16000) {
        const where=f(name+'.json');
        check(await until(()=>exists(where),limit),'no '+name);
        const data=JSON.parse(fs.readFileSync(where,'utf8'));
        check(data.pid===pid && data.id && data.id===(local ||= data.id),'unexpected process or runspace');
        return data;
    }
    const append=name=>"[IO.File]::AppendAllText("+quote(f(name))+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId+[Environment]::NewLine))";
    const one=name=>fs.existsSync(f(name)) && fs.readFileSync(f(name),'utf8')===pid+'|'+local+'\r\n';
    const proofs=[], rejected=[], unread=[], consumed=[];
    const assertProofs=()=>{
        check(proofs.every(one) && rejected.every(name=>!fs.existsSync(f(name))),'lost, duplicate or replayed history');
    };
    const checkState=async n=>{
        step='audit '+n;
        await send('& '+fixture+' '+n+' audit');
        const state=await read(n+'-audit');
        report('observed',{n,unread,consumed,wildcard:state.wildcard,jobs:state.jobs});
        check(state.jobs.length===unread.length+consumed.length && new Set(state.jobs.map(j=>j.num)).size===state.jobs.length && state.jobs.every(j=>j.complete &&
            (j.data?unread:consumed).includes(j.num)),'job state changed');
        check(await reverse(pid)==='ok','reverse pipe');
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
            !owned.exitStatus && await owned.processId===pid,'terminal identity');
        assertProofs();
        report('audit',{n,pid,id:local,unread:unread.length,consumed:consumed.length,history:proofs.length,reverse:true});
        await pause(600);
    };
    let unexpected=0; const started=Date.now();
    for(let n=1;n<=12;n++){
        step='jobs '+n;
        await send('& '+fixture+' '+n+' prepare');
        const jobs=await read(n+'-prepare',30000);
        check(jobs.ids.length===3 && jobs.ids.every(i=>Number.isSafeInteger(i) && i>0),'job identifiers');
        for (const mode of ['prompt','expired','busy']){
            step=n+' '+mode;
            const job=jobs.ids[['prompt','expired','busy'].indexOf(mode)];
            check(job>nextId,'job id reuse'); nextId=job;
            const tag=n+'-'+mode;
            await send('& '+fixture+' '+n+' '+mode);
            await read(tag+'-start');
            await pause(620);
            check(!exists(f(tag+'-finish.json')),'workload already done');
            const at=Date.now();
            const delivery=Promise.resolve(vscode.commands.executeCommand('jobView.receive',{job:{Id:job,InstanceId:jobs.instances[jobs.ids.indexOf(job)],ConnectionId:0}}))
                .then(()=>({ok:true,elapsed:Date.now()-at}),e=>({ok:false,elapsed:Date.now()-at,problem:String(e?.message||e).slice(0,120)}));
            const delay=mode==='expired'?12400:mode==='prompt'?3000+900*(n%5):0;
            if(delay){
                await pause(delay);
                check(!exists(f(tag+'-finish.json')),'prompt received unsolicited input');
                await send('[void]'+n);
            }
            const end=await read(tag+'-finish');
            const result=await bound(delivery,'job request',15000);
            const expired=mode==='expired';
            report('delivery',{n,mode,job,delay,at,deliberate:end.deliberate,...result});
            check(end.deliberate && !(expired && result.ok),'unsafe delivery');
            if(result.ok!==!expired || (expired && result.elapsed<9000)){
                ++unexpected;
                report('unexpected',{n,mode,job,at,elapsed:result.elapsed});
            }
            (result.ok?consumed:unread).push(job);
            await pause(850);
        }
        for (const draft of [true,false]){
            step='history '+n+' draft='+draft;
            const line='draft-'+n, name=(draft?'declined-':'inserted-')+n;
            check(!fs.existsSync(f(name)) && (!draft || !fs.existsSync(f(line))),'premature marker');
            if(draft){owned.sendText(append(line)+'; ',false);await pause(1100);}
            const ok=await bound(Promise.resolve(vscode.commands.executeCommand('historyView.insert',{history:append(name)}))
                .then(()=>true,()=>false),'history',16000);
            await pause(850);
            const early=fs.existsSync(f(name)) || (draft && fs.existsSync(f(line)));
            report('history',{n,draft,ok,early});
            check(!early && !(ok && draft),'unsafe history outcome');
            if(!ok && !draft){
                ++unexpected;
                rejected.push(name);
                report('unexpected',{n,mode:'insert'});
                continue;
            }
            await send(' ');
            const proof=draft?line:name;
            check(await until(()=>one(proof),10000),'history proof');
            proofs.push(proof);
            if(draft)rejected.push(name);
            await pause(850);
            assertProofs();
        }
        await checkState(n);
    }
    await pause(6000);
    await checkState(13);
    const duration=Date.now()-started;
    check(duration>=300000,'insufficient workload');
    report('result',{duration,pid,local,cycles:12,unread:unread.length,consumed:consumed.length,
        delivered:proofs.length,declined:rejected.length,unexpected,unchanged:true});
    check(unexpected===0 && unread.length===12 && consumed.length===24,'unexpected refusals');
    report('done',{matched:true});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
