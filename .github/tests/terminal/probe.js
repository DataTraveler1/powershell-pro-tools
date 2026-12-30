// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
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


const windows=Number(process.env.VSCODE_PID);
const extension=process.pid;
const dwell=[15,20,15,20,150,20,15,45,5];
const filename=name=>path.join(__dirname,name);
const stateFile=filename('state.json');
const state=fs.existsSync(stateFile)?JSON.parse(fs.readFileSync(stateFile,'utf8')):{
    began:Date.now(),window:windows,ordinary:0,stale:0,acks:0,prior:[],seed:require('node:crypto').randomUUID()
};
const phase=state.prior.length;
const start=Date.now();
let step='profile';
function report(event, data = {}) {
    fs.appendFileSync(config.report, JSON.stringify({event, phase, at:Date.now(), ms: Date.now()-start, ...data})+'\n');
}
function check(ok,name){ if(!ok) throw new Error('Check failed: '+name); }
async function until(test,name,limit=14000){
    const deadline=Date.now()+limit;
    do {
        if(await test()) return;
        await pause(100);
    } while(Date.now()<deadline);
    throw new Error('Deadline: '+name);
}

async function run(context) {
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    report('start',{editor:vscode.version,version:ms?.packageJSON.version,enabled,scenario:config.scenario,
        window:windows,extension,activated:ppt?.isActive,prior:state.prior.length});
    check(Number.isSafeInteger(windows)&&windows>0&&state.window===windows,'editor PID changed');
    check(phase<dwell.length&&(!phase||state.prior.at(-1).extension!==extension),'unexpected activation');
    check(vscode.version==='1.151.1'&&ms?.packageJSON.version===config.version&&
        ppt?.packageJSON.version==='2026.2.1'&&enabled===config.enabled,'fixture identity');
    const folder=vscode.workspace.workspaceFolders?.[0]?.uri.fsPath;
    check(folder&&vscode.workspace.workspaceFolders.length===1,'workspace count');
    const seed=path.join(folder,'seed.ps1');
    const original=vscode.window.activeTextEditor?.document.fileName===seed;
    if(phase)check(original,'editor did not survive restart');
    const controlName='PPT-control';
    step='ordinary shell';
    if(!phase) {
        const control=vscode.window.createTerminal({name:controlName,shellPath:process.env.ComSpec,shellArgs:['/d','/q']});
        state.ordinary=await bound(control.processId,'ordinary PID',10000);
        check(Number.isSafeInteger(state.ordinary)&&state.ordinary>0,'missing ordinary PID');
        control.sendText('set PPT07MARK='+state.seed,true);
    }
    let control;
    await until(async()=>{
        for(const term of vscode.window.terminals){
            if(await bound(term.processId,'shell identity',5000)===state.ordinary) control=term;
        }
        return !!control;
    },'ordinary shell recovery');
    const controlSample=async tag=>{
        check(vscode.window.terminals.includes(control)&&!control.exitStatus&&
            await control.processId===state.ordinary,'ordinary shell missing');
        const file=filename('cmd-'+phase+'-'+tag+'.txt');
        check(!fs.existsSync(file),'repeated shell sample');
        control.sendText('echo %PPT07MARK%>>"'+file+'"',true);
        await until(()=>fs.existsSync(file)&&fs.statSync(file).size>0,'ordinary shell sample');
        const retained=fs.readFileSync(file,'utf8').trim()===state.seed;
        report('control',{tag,ordinary:state.ordinary,retained});
        check(retained,'ordinary environment lost or duplicate delivery');
    };
    await controlSample('entry');
    step='startup';
    const api=await bound(ms.activate(),'Microsoft activation',45000);
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'Microsoft readiness');
    const details=await bound(api.getPowerShellVersionDetails(id),'PowerShell identity');
    const doc=await vscode.workspace.openTextDocument(vscode.Uri.file(seed));
    if(!phase) await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
    await bound(ppt.activate(),'package activation',65000);
    const all=vscode.window.terminals;
    const owned=all.find(t=>t!==control);
    const pid=owned&&await bound(owned.processId,'terminal PID',5000);
    report('inventory',{count:all.length,pid,ordinary:state.ordinary,transient:owned?.creationOptions.isTransient,
        ps:details.version,editorRetained:original,previous:state.prior.at(-1)?.pid});
    check(all.length===2&&all.includes(control)&&owned&&!owned.exitStatus&&owned.creationOptions.isTransient===true&&
        owned.creationOptions.name==='PowerShell Extension'&&path.relative(owned.creationOptions.shellPath,details.exePath)===''&&
        pid>0&&pid!==state.ordinary&&fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'console identity');
    const verify=async()=>{
        check(vscode.window.activeTextEditor?.document===doc&&!doc.isDirty,'editor changed');
        check(vscode.window.terminals.length===2&&vscode.window.terminals.includes(control)&&
            vscode.window.terminals.includes(owned)&&!owned.exitStatus&&await owned.processId===pid,'terminal lifetime');
        check(vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions')===enabled,'setting changed');
    };
    step='reverse readiness';
    await until(async()=>await reverse(pid)==='ok','reverse readiness',50000);
    const recoveryMs=phase?Date.now()-state.restartAt:null;
    const retired=[];
    for(const oldPid of new Set(state.prior.map(s=>s.pid))){
        if(pid===oldPid)continue;
        const status=await reverse(oldPid);
        retired.push({pid:oldPid,status});
        check(status==='ENOENT','old reverse endpoint still reachable');
    }
    check(await reverse(state.ordinary)==='ENOENT','unexpected bystander endpoint');
    await verify();
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'sample',operation,target,member,arguments:args});
    const get=async(target,member)=>{
        const reply=await call('get',target,member);
        check(reply?.success&&reply.id==='sample','reference read');
        return reply.result;
    };
    const terminals=await get({path:['window']},'terminals');
    const editor=await get({path:['window']},'activeTextEditor');
    const document=await get(editor,'document');
    check(terminals.kind==='array'&&terminals.items.length===2,'reverse terminal list');
    let terminal;
    for(const ref of terminals.items){
        if((await get(ref,'processId')).value===pid) terminal=ref;
    }
    check(terminal&&editor&&document&&(await get(document,'fileName')).value===seed&&
        (await get(terminal,'name')).value===owned.name,'wrong reference target');
    const scope=terminal.handleScope;
    check(scope&&[terminal,editor,document].every(ref=>ref.kind==='handle'&&ref.handleScope===scope)&&
        state.prior.every(p=>p.terminal.handleScope!==scope),'scope reused');
    let acks=0;
    const acknowledgement=require('node:crypto').randomUUID();
    context.subscriptions.push(vscode.commands.registerCommand('fixture.hostAck',tag=>{
        acks++;
        return tag===acknowledgement;
    }));
    const ack=async expected=>{
        const result=await call('invoke',{path:['commands']},'executeCommand',[
            {kind:'primitive',value:'fixture.hostAck'},{kind:'primitive',value:acknowledgement}]);
        check(result?.success&&result.result?.value===true&&acks===expected,'reverse confirmation');
    };
    await ack(1);
    step='stale references';
    const write=(target,text)=>call('invoke',target,'sendText',[
        {kind:'primitive',value:text},{kind:'primitive',value:true}]);
    const stale=reply=>check(reply?.id==='sample'&&reply.success===false&&
        reply.error?.includes('Stale VS Code API object handle'),'stale access allowed');
    for(const p of state.prior){
        stale(await call('get',p.editor,'document'));
        stale(await call('get',p.document,'fileName'));
        stale(await call('release',p.terminal));
        stale(await write(p.terminal,'echo stale >>"'+filename('stale.txt')+'"'));
        state.stale+=4;
    }
    report('ready',{pid,extension,ps:details.version,recoveryMs,retired,stale:phase*4,scopeFresh:true,
        reusedPid:state.prior.some(p=>p.pid===pid)});
    const ledger=filename('ledger.jsonl');
    const read=()=>fs.existsSync(ledger)&&fs.statSync(ledger).size>0?fs.readFileSync(ledger,'utf8').trim().split(/\r?\n/).filter(Boolean).map(line=>JSON.parse(line)):[];
    const noReplay=expected=>read().length===expected&&!fs.existsSync(filename('stale.txt'));
    await verify();
    check(noReplay(phase*2),'prior delivery replayed');
    step='idle';
    await pause(dwell[phase]*1000);
    await verify();
    await controlSample('after');
    await ack(2);
    check(await reverse(pid)==='ok'&&noReplay(phase*2),'connection lost during idle');
    const sample=async(action,n)=>{
        const script="'"+filename('HostSample.ps1').replaceAll("'","''")+"'";
        const reply=await write(terminal,'& '+script+' '+action+' '+phase);
        check(reply?.success,'sample command refused');
        await until(()=>read().length>=n,'sample receipt',23000);
        const record=read().at(-1);
        report('marker',record);
        check(record.phase===phase&&record.action===action&&record.pid===pid&&record.success&&
            record.complete&&record.job>0&&record.worker&&record.runspace&&noReplay(n),'receipt identity');
        return record;
    };
    step='prepare job';
    const job=await sample('prepare',phase*2+1);
    check(job.hasData&&job.count===1&&state.prior.every(p=>p.worker!==job.worker&&p.runspace!==job.runspace&&
        (p.pid!==pid||p.created!==job.created)),'job or runspace identity');
    step='forward command';
    const sent=Date.now();
    await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:job.job}}),'job receive',18000);
    const forwardMs=Date.now()-sent;
    const audit=await sample('audit',phase*2+2);
    check(audit.worker===job.worker&&audit.runspace===job.runspace&&audit.job===job.job&&
        !audit.hasData&&audit.count===0,'consumption or ownership');
    await pause(1400);
    await verify();
    check(acks===2&&noReplay(phase*2+2)&&await reverse(pid)==='ok','final checks');
    state.acks+=acks;
    state.prior.push({pid,worker:job.worker,runspace:job.runspace,created:job.created,extension,editor,terminal,document});
    report('result',{window:windows,extension,pid,ordinary:state.ordinary,recoveryMs,stale:phase*4,
        acks,busy:job.busy,forwardMs,dwell:dwell[phase],runspace:job.runspace,worker:job.worker,created:job.created,
        connected:true,matched:true,noReplay:true});
    if(phase<dwell.length-1){
        step='extension host restart';
        state.restartAt=Date.now();
        fs.writeFileSync(stateFile,JSON.stringify(state));
        report('restart',{next:phase+1,extension});
        try{await vscode.commands.executeCommand('workbench.action.restartExtensionHost');}
        catch(error){if(error.message!=='Canceled') throw error;}
        return;
    }
    report('done',{matched:true,connected:true,noReplay:true,ordinary:state.ordinary,window:windows,
        restarts:phase,deliveries:state.prior.length,acks:state.acks,stale:state.stale,duration:Date.now()-state.began});
    await vscode.commands.executeCommand('workbench.action.quit').catch(()=>{});
}
exports.activate=context=>{
    if(process.platform!=='win32'||process.env.GITHUB_ACTIONS!=='true'||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(error=>{
        const reason=String(error?.message||'');
        report('failure',{step,reason:/^(Deadline|Check failed): [\w -]+$/.test(reason)?reason:'Fixture operation failed'});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
