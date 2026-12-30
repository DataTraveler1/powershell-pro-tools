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
const dwell=[10,15,config.scenario==='candidate'?608:100];
const filename=name=>path.join(__dirname,name);
const stateFile=filename('state.json');
const state=fs.existsSync(stateFile)?JSON.parse(fs.readFileSync(stateFile,'utf8')):{
    began:Date.now(),window:windows,ordinary:0,stale:0,acks:0,prior:[],ledger:[],pings:[]
};
const phase=state.prior.length;
const start=Date.now();
const candidate=config.scenario==='candidate';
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
function read(name){
    const file=filename(name+'.jsonl');
    return fs.existsSync(file) ? fs.readFileSync(file,'utf8').split(/\r?\n/).slice(0,-1).map(line=>JSON.parse(line)) : [];
}
const matches=(name,expected)=>JSON.stringify(read(name))===JSON.stringify(expected);
function safe(){
    const ended=filename('read-end.json');
    return matches('ledger',state.ledger) && matches('ordinary',state.pings) && !fs.existsSync(filename('stale.txt')) &&
        (!fs.existsSync(ended)||!JSON.parse(fs.readFileSync(ended,'utf8')).nonempty);
}
async function receipt(name,entries){
    const n=entries.length;
    await until(()=>read(name).length>n,name+' receipt',22000);
    const rows=read(name);
    check(rows.length===n+1,'duplicate '+name);
    entries.push(rows[n]);
    check(safe(),'replayed input');
    return entries[n];
}
async function run(context) {
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    report('start',{editor:vscode.version,version:ms?.packageJSON.version,enabled,scenario:config.scenario,
        window:windows,extension,parent:process.ppid,msActive:ms?.isActive,pptActive:ppt?.isActive,prior:phase});
    check(Number.isSafeInteger(windows)&&windows>0&&state.window===windows,'editor PID changed');
    check(phase<dwell.length&&state.prior.every(p=>p.extension!==extension),'unexpected activation');
    check(vscode.version==='1.151.1'&&ms?.packageJSON.version===config.version&&
        (candidate?ppt?.packageJSON.version==='2026.2.1':!ppt)&&enabled===config.enabled,'fixture identity');
    const folder=vscode.workspace.workspaceFolders?.[0]?.uri.fsPath;
    check(folder&&vscode.workspace.workspaceFolders.length===1,'workspace count');
    const seed=path.join(folder,'seed.ps1');
    step='ordinary shell';
    if(!phase) {
        const control=vscode.window.createTerminal({name:'PPT-control',shellPath:config.pwsh,
            shellArgs:['-NoProfile','-NoLogo','-File',filename('Control.ps1')],isTransient:false});
        state.ordinary=await bound(control.processId,'ordinary PID',10000);
        check(Number.isSafeInteger(state.ordinary)&&state.ordinary>0,'missing ordinary PID');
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
        const seq=state.pings.length;
        control.sendText('ping-'+seq,true);
        const row=await receipt('ordinary',state.pings);
        report('control',{tag,...row});
        check(row.valid&&row.counter===seq+1&&row.seq===seq&&row.session===state.pings[0].session&&
            row.pid===state.ordinary,'ordinary environment lost or duplicate delivery');
    };
    await controlSample('entry');
    step='automatic activation';
    if(!phase) await vscode.window.showTextDocument(await vscode.workspace.openTextDocument(vscode.Uri.file(seed)),{preview:false});
    await until(()=>vscode.window.activeTextEditor?.document.fileName===seed,'active document missing');
    const doc=vscode.window.activeTextEditor.document;
    await until(()=>ms.isActive&&(!candidate||ppt.isActive),'automatic activation',85000);
    report('active',{automatic:true,msActive:ms.isActive,pptActive:ppt?.isActive});
    const api=ms.exports;
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'Microsoft readiness');
    const details=await bound(api.getPowerShellVersionDetails(id),'PowerShell identity');
    const prior=state.prior.map(p=>p.pid);
    const ids=async()=>Promise.all(vscode.window.terminals.map(async term=>({term,pid:await bound(term.processId,'terminal PID',8000)})));
    const snapshot=async moment=>{
        const rows=[];
        for(const {term,pid} of await ids()) rows.push({pid,transient:!!term.creationOptions.isTransient,
            ordinary:term===control,previous:prior.includes(pid),editor:term.creationOptions.name==='PowerShell Extension',ended:!!term.exitStatus});
        report('inventory',{moment,rows});
        return rows;
    };
    await snapshot('activated');
    step='fresh console';
    let current;
    await until(async()=>{
        const fresh=(await ids()).filter(({term:t,pid})=>t!==control&&pid>0&&!prior.includes(pid)&&
            !t.exitStatus&&t.creationOptions.isTransient&&t.creationOptions.name==='PowerShell Extension'&&
            t.creationOptions.shellPath&&path.relative(t.creationOptions.shellPath,details.exePath)===''&&
            fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')));
        if(fresh.length===1){current=fresh[0];return true;}
        return false;
    },'missing fresh console',30000);
    const {term:owned,pid}=current;
    report('identity',{window:windows,extension,parent:process.ppid,pid,ordinary:state.ordinary});
    await until(()=>fs.existsSync(filename('verified-'+phase)),'process verification',24000);
    const verify=async()=>{
        check(vscode.window.activeTextEditor?.document===doc&&!doc.isDirty,'editor changed');
        const all=await ids();
        check(all.some(p=>p.term===owned&&p.pid===pid&&!owned.exitStatus)&&
            all.some(p=>p.term===control&&p.pid===state.ordinary&&!control.exitStatus)&&
            all.every(p=>p.term===owned||p.term===control||prior.includes(p.pid)),'unexpected terminal');
        check(vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions')===enabled,'setting changed');
        check(safe(),'possible replay');
    };
    step='reverse readiness';
    const expected=candidate?'ok':'ENOENT';
    await until(async()=>await reverse(pid)===expected,'reverse readiness',50000);
    const recoveryMs=phase?Date.now()-state.restartAt:null;
    const retired=[];
    for(const oldPid of prior){
        const status=await reverse(oldPid);
        retired.push({pid:oldPid,status});
        check(status==='ENOENT','old reverse endpoint still reachable');
    }
    check(await reverse(state.ordinary)==='ENOENT','unexpected bystander endpoint');
    await verify();
    let terminal,editor,document,acks=0;
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'sample',operation,target,member,arguments:args});
    const write=(target,text)=>call('invoke',target,'sendText',[
        {kind:'primitive',value:text},{kind:'primitive',value:true}]);
    const acknowledgement=require('node:crypto').randomUUID();
    const ack=async expected=>{
        const result=await call('invoke',{path:['commands']},'executeCommand',[
            {kind:'primitive',value:'fixture.hostAck'},{kind:'primitive',value:acknowledgement}]);
        check(result?.success&&result.result?.value===true&&acks===expected,'reverse confirmation');
    };
    if(candidate){
        step='reverse references';
        const get=async(target,member)=>{
            const reply=await call('get',target,member);
            check(reply?.success&&reply.id==='sample','reference read');
            return reply.result;
        };
        const terminals=await get({path:['window']},'terminals');
        editor=await get({path:['window']},'activeTextEditor');
        document=await get(editor,'document');
        check(terminals.kind==='array'&&terminals.items.length===vscode.window.terminals.length,'reverse terminal list');
        for(const ref of terminals.items){
            if((await get(ref,'processId')).value===pid) terminal=ref;
        }
        check(terminal&&editor&&document&&(await get(document,'fileName')).value===seed&&
            (await get(terminal,'name')).value===owned.name,'wrong reference target');
        const scope=terminal.handleScope;
        check(scope&&[terminal,editor,document].every(ref=>ref.kind==='handle'&&ref.handleScope===scope)&&
            state.prior.every(p=>p.terminal.handleScope!==scope),'scope reused');
        context.subscriptions.push(vscode.commands.registerCommand('fixture.hostAck',tag=>{
            acks++;
            return tag===acknowledgement;
        }));
        await ack(1);
        step='stale references';
        const stale=reply=>check(reply?.id==='sample'&&reply.success===false&&
            reply.error?.includes('Stale VS Code API object handle'),'stale access allowed');
        for(const p of state.prior){
            stale(await call('get',p.editor,'document'));
            stale(await call('get',p.document,'fileName'));
            stale(await call('release',p.terminal));
            stale(await write(p.terminal,'echo stale >>"'+filename('stale.txt')+'"'));
            state.stale+=4;
        }
    }
    report('ready',{pid,extension,ps:details.version,recoveryMs,retired,stale:candidate?phase*4:0,candidate});
    const sample=async action=>{
        const script="'"+filename('HostSample.ps1').replaceAll("'","''")+"'";
        const command='& '+script+' '+action+' '+phase;
        if(candidate)check((await write(terminal,command+' -Candidate'))?.success,'sample command refused');
        else owned.sendText(command,true);
        const record=await receipt('ledger',state.ledger);
        report('marker',record);
        check(record.phase===phase&&record.action===action&&record.pid===pid&&record.success&&record.runspace&&
            (!candidate||record.worker)&&(action==='block'||(record.complete&&record.job>0&&record.instance)),'receipt identity');
        return record;
    };
    step='prepare job';
    const job=await sample('prepare');
    check(job.hasData&&job.count===1&&state.prior.every(p=>(!candidate||p.worker!==job.worker)&&
        p.runspace!==job.runspace&&p.instance!==job.instance),'job or runspace identity');
    const replacement=phase===2;
    let guard;
    const peek=async moment=>{
        const record=await sample('peek');
        check(record.worker===job.worker&&record.runspace===job.runspace&&record.job===guard.job&&
            record.instance===guard.instance&&record.hasData&&record.count===1,'unexpected guard job consumption');
        report('guard',{moment,pid,job:record.job,instance:record.instance,unread:true,replacement});
    };
    if(phase>0){
        guard=await sample('guard');
        check(guard.worker===job.worker&&guard.runspace===job.runspace&&guard.job!==job.job&&
            guard.instance!==job.instance&&guard.hasData&&guard.count===1,'invalid secondary job');
        if(replacement){
            const prior=state.prior.at(-1);
            check(guard.job===prior.guard.job&&guard.instance!==prior.guard.instance&&
                prior.pid!==pid&&prior.runspace!==guard.runspace,'reused job number required');
            report('reuse',{job:guard.job,instance:guard.instance,old:prior.guard.instance,oldPid:prior.pid,pid});
        }
    }
    step='idle';
    const began=Date.now();
    if(replacement){
        for(let round=1;round<=4;round++){
            await pause(dwell[phase]*250);
            await verify();
            await peek('waiting-'+round);
        }
    }else await pause(dwell[phase]*1000);
    const observedMs=Date.now()-began;
    if(replacement)check(observedMs>=dwell[phase]*1000,'short observation');
    await verify();
    await controlSample('after');
    if(candidate)await ack(2);
    check(await reverse(pid)===expected,'connection changed during idle');
    step='readiness audit';
    const audit=async unread=>{
        const record=await sample('audit');
        check(record.worker===job.worker&&record.runspace===job.runspace&&record.job===job.job&&
            record.instance===job.instance&&record.hasData===unread&&record.count===Number(unread),'consumption or ownership');
    };
    await audit(true);
    let forwardMs;
    if(candidate){
        step='forward command';
        const sent=Date.now();
        await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:job.job,InstanceId:job.instance,ConnectionId:0}}),'job receive',18000);
        forwardMs=Date.now()-sent;
        await audit(false);
    }
    if(replacement) {
        await peek('after-other-job');
        await pause(5500);
        await peek('final');
        await audit(!candidate);
    }
    await pause(1400);
    await verify();
    check(acks===(candidate?2:0)&&await reverse(pid)===expected,'final checks');
    state.acks+=acks;
    state.prior.push({pid,worker:job.worker,instance:job.instance,runspace:job.runspace,created:job.created,extension,editor,terminal,document,
        guard:guard&&{job:guard.job,instance:guard.instance}});
    const blocked=phase===1;
    let beganRequest,settled=false;
    const commandPending=blocked&&candidate;
    if(blocked){
        step='prompt';
        await peek('before-prompt');
        const prompt=await sample('block');
        check(prompt.runspace===job.runspace,'wrong prompt');
        await pause(3400);
        check(!fs.existsSync(filename('read-end.json')),'prompt returned before request');
        step='pending command';
        beganRequest=Date.now();
        const settle=ok=>{
            settled=true;
            fs.writeFileSync(filename('settled.json'),JSON.stringify({ok,at:Date.now()}),{flag:'wx'});
            report('settlement',{ok,elapsed:Date.now()-beganRequest});
        };
        if(candidate){
            Promise.resolve(vscode.commands.executeCommand('jobView.receive',{job:{Id:guard.job,InstanceId:guard.instance,ConnectionId:0}}))
                .then(()=>settle(true),()=>settle(false));
        }
        await pause(1100);
        await verify();
        check(!settled&&!fs.existsSync(filename('read-end.json')),'command or prompt completed before crash');
        report('held',{job:guard.job,instance:guard.instance,pid,issued:candidate,pending:commandPending,
            promptUnanswered:true,elapsed:Date.now()-beganRequest});
    }
    const terminals=await snapshot('settled');
    report('result',{window:windows,extension,pid,ordinary:state.ordinary,recoveryMs,stale:candidate?phase*4:0,
        acks,blocked,forwardMs,dwell:dwell[phase],observedMs,runspace:job.runspace,worker:job.worker,created:job.created,
        job:job.job,instance:job.instance,priorTerminals:terminals.filter(t=>t.previous).length,
        matched:true,noReplay:true,delivered:candidate,guardNumber:guard?.job,guardUnread:!!guard,replacement});
    if(phase<dwell.length-1){
        step='crash request';
        state.restartAt=Date.now();
        fs.writeFileSync(stateFile,JSON.stringify(state));
        check(!settled&&!fs.existsSync(filename('read-end.json')),'command or prompt completed at request');
        report('request',{window:windows,extension,pid,ordinary:state.ordinary,blocked,commandPending,
            beganRequest,job:guard?.job,instance:guard?.instance});
        await pause(18000);
        throw new Error('Deadline: termination');
    }
    report('done',{matched:true,noReplay:true,ordinary:state.ordinary,window:windows,
        crashes:phase,deliveries:candidate?state.prior.length:0,acks:state.acks,stale:state.stale,duration:Date.now()-state.began});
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
