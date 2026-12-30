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
const exists = f => fs.existsSync(f) && fs.statSync(f).size>0;
const read = name => JSON.parse(fs.readFileSync(file(name),'utf8'));
function publish(name,value) {
    const dest=file(name);
    check(!fs.existsSync(dest),'duplicate signal '+name);
    fs.writeFileSync(dest+'.tmp',JSON.stringify(value),{flag:'wx'});
    fs.renameSync(dest+'.tmp',dest);
}
async function wait(name,limit=180000) {
    step='wait '+name;
    check(await until(()=>exists(file(name)),limit),'peer timeout '+name);
    return read(name);
}
const folder=vscode.workspace.workspaceFolders?.[0];
const side=folder?.name==='A'?'A':folder?.name==='B'?'B':'unknown';
const leader=side==='A';
const start=Date.now();
let round=0;
function report(event,data={}) {
    fs.appendFileSync(path.join(config.reports,side+'.jsonl'),JSON.stringify({event,side,round,at:Date.now(),ms:Date.now()-start,...data})+'\n');
}
const delays=[50000,60000,310000,50000,150000];
const quote=s=>"'"+s.replaceAll("'","''")+"'";
const ledger=()=>exists(file(side+'-ledger.txt'))?fs.readFileSync(file(side+'-ledger.txt'),'utf8').trim().split(/\r?\n/).map(x=>JSON.parse(x)):[];
async function run(context) {
    check(side!=='unknown' && vscode.workspace.workspaceFolders.length===1,'wrong workspace');
    if(leader)while(exists(file('resume-'+(round+1))))round++;
    check(round<delays.length,'unexpected restart');
    const opts=vscode.workspace.getConfiguration('terminal.integrated');
    const enabled=opts.get('enablePersistentSessions');
    const pref=opts.inspect('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    report('start',{editor:vscode.version,extension:ms?.packageJSON.version,enabled,global:pref?.globalValue,
        workspace:pref?.workspaceValue,host:process.pid,application:process.env.VSCODE_PID});
    check(pref?.globalValue===config.global && enabled===(leader?config.global:!config.global) &&
        (leader?pref.workspaceValue===undefined:pref.workspaceValue===enabled),'effective setting');
    check(vscode.version==='1.151.1' && ms?.packageJSON.version===config.version && ppt?.packageJSON.version==='2026.2.1','versions');
    step='editor';
    const uri=vscode.Uri.joinPath(folder.uri,side+'.ps1');
    if(!round) {
        const doc=await vscode.workspace.openTextDocument(uri);
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
    }
    check(await until(()=>vscode.window.activeTextEditor?.document.uri.fsPath===uri.fsPath,20000),'active editor not restored');
    step='session';
    const api=await bound(ms.activate(),'Microsoft activation',50000);
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'Microsoft started',50000);
    const details=await bound(api.getPowerShellVersionDetails(id),'powershell release');
    await bound(ppt.activate(),'product activation',70000);
    const main=vscode.window.terminals.filter(t=>t.creationOptions.isTransient && t.creationOptions.name==='PowerShell Extension');
    check(main.length===1,'ambiguous transient console');
    const owned=main[0],pid=await bound(owned.processId,'pid');
    check(Number.isSafeInteger(pid) && pid>0 && path.relative(owned.creationOptions.shellPath,details.exePath)==='' &&
        fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'unverified editor terminal');
    check(await until(async()=>await reverse(pid)==='ok',45000),'missing bridge');
    await pause(1000);
    const peerTerminals=()=>vscode.window.terminals.filter(t=>t!==owned);
    const priorState=round?read('A-'+(round-1)):undefined;
    let ordinary;
    const others=[];
    for(const shell of peerTerminals()){
        const id=await bound(shell.processId,'other terminal PID',15000);
        if(priorState && id===priorState.control)ordinary=shell;
        else{
            const endpoint=await reverse(id);
            const transient=!!shell.creationOptions.isTransient;
            report('additional',{id,transient,endpoint});
            check(Number.isSafeInteger(id) && id>0 && id!==pid && !shell.exitStatus &&
                !transient && endpoint==='ENOENT','unexpected bystander');
            others.push(shell);
        }
    }
    report('ready',{pid,ps:details.version,others:others.length,reused:!!ordinary});
    check(others.length<=1 && !!ordinary===(round>0 && enabled),'control presence');
    if(priorState && !enabled){
        const gone=()=>{try{process.kill(priorState.control,0);return false;}catch(e){return e.code==='ESRCH';}};
        check(await until(gone,16000),'old ordinary process still alive');
    }
    const retained=!!ordinary;
    if(!ordinary)ordinary=vscode.window.createTerminal({name:'Fixture-'+side,shellPath:process.env.ComSpec,shellArgs:['/d','/q']});
    const control=await bound(ordinary.processId,'ordinary PID');
    check(Number.isSafeInteger(control) && control!==pid && !ordinary.exitStatus,'control PID');
    if(!retained)ordinary.sendText('set "PPT_FIXTURE='+side+control+'"',true);
    async function checkOrdinary(n) {
        step='ordinary state';
        check(peerTerminals().length===1+others.length && peerTerminals().includes(ordinary) && others.every(t=>!t.exitStatus && peerTerminals().includes(t)) && !ordinary.exitStatus &&
            await ordinary.processId===control && vscode.window.terminals.includes(owned) && !owned.exitStatus &&
            await owned.processId===pid && vscode.window.activeTextEditor?.document.uri.fsPath===uri.fsPath,'window changed');
        const where=file(side+'-ordinary-'+n+'.txt');
        check(!fs.existsSync(where),'duplicate sentinel');
        ordinary.sendText('>"'+where+'" echo %PPT_FIXTURE%',true);
        check(await until(()=>exists(where)) && fs.readFileSync(where,'utf8').trim()===side+control,'sentinel state');
        report('sentinel',{control,pid,retained,token:true});
    }
    const call=(operation,target,member,args)=>reverse(pid,{protocol:'vscode-api',id:'pair',operation,target,member,arguments:args});
    const get=async(target,member)=>{
        const r=await call('get',target,member);
        check(r?.success && r.id==='pair','reverse '+member);
        return r.result;
    };
    const terms=await get({path:['window']},'terminals');
    const pos=vscode.window.terminals.indexOf(owned);
    check(terms.kind==='array' && terms.items.length===2+others.length && pos>=0,'terminal array');
    const handle=terms.items[pos];
    const editor=await get({path:['window']},'activeTextEditor');
    const doc=await get(editor,'document');
    check(handle.kind==='handle' && handle.handleScope && handle.handleScope===editor.handleScope &&
        (await get(handle,'name')).value===owned.name && (await get(doc,'fileName')).value===uri.fsPath,'wrong terminal or document');
    const write=(h,text)=>call('invoke',h,'sendText',[{kind:'primitive',value:text},{kind:'primitive',value:true}]);
    async function reject(other,label) {
        step='isolation '+label;
        check(other.handle.handleScope!==handle.handleScope,'shared handle scope');
        const marker=file('leak.txt');
        const replies=[await call('get',other.doc,'fileName'),await call('release',other.handle),
            await write(other.handle,'echo unexpected > "'+marker+'"')];
        check(replies.every(r=>r?.success===false && r.error?.includes('Stale VS Code API object handle')) &&
            !fs.existsSync(marker),'foreign or stale handle accepted');
        report('rejected',{label,count:replies.length});
    }
    let space,worker,job;
    let receipts=ledger().length;
    check(receipts===(leader?round*3:0),'unexpected prior ledger');
    async function record(action) {
        step=action;
        check(ledger().length===receipts,'unexpected receipt');
        const r=await write(handle,'& '+quote(file('Pair.ps1'))+' '+side+' '+round+' '+action);
        check(r?.success,'marker refused');
        check(await until(()=>ledger().length>receipts,25000),'missing receipt');
        const rows=ledger(),row=rows[receipts++];
        report('marker',{row});
        check(rows.length===receipts && row.success && row.round===round && row.side===side && row.action===action &&
            row.pid===pid && row.space && row.space===(space ||= row.space) && row.worker && row.worker===(worker ||= row.worker),'crossed or duplicate command');
        if(action==='prepare') job=row.job;
        check(row.job===job && row.pending===(action!=='audit') && row.count===Number(row.pending),'unexpected job state');
        await pause(450);
    }
    async function receive() {
        step='receive';
        await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:job}}),'receive',20000);
        await pause(400);
        await record('audit');
    }
    const publishIdentity=()=>publish(side+'-'+round,{pid,space,worker,control,host:process.pid,handle,doc,job});
    const isolate=async peer=>{
        check(peer.pid!==pid && peer.host!==process.pid && peer.space!==space && peer.control!==control &&
            peer.worker!==worker,'shared identity');
        await reject(peer,'peer');
        report('isolation',{pid,space,worker,control,peer:peer.pid,sameJobNumber:peer.job===job});
    };
    async function end() {
        await pause(1200);
        check(!fs.existsSync(file('leak.txt')) && ledger().length===receipts && await reverse(pid)==='ok' &&
            (await get(doc,'fileName')).value===uri.fsPath && opts.get('enablePersistentSessions')===enabled,'final state');
        report('complete',{pid,control,space,worker,receipts,connected:true,noReplay:true});
    }
    if(leader){
        if(!round)await bound(vscode.commands.executeCommand('vscode.openFolder',vscode.Uri.file(path.join(path.dirname(folder.uri.fsPath),'B')),true),'open companion');
        await checkOrdinary(round);
        if(round){
            const prior=read('A-'+(round-1));
            const old=await reverse(prior.pid);
            report('restored',{old,oldPid:prior.pid,pid,control,previous:prior.control,retained});
            check(prior.pid!==pid && prior.host!==process.pid && (control===prior.control)===enabled &&
                ['ENOENT','ECONNREFUSED'].includes(old),'prior generation still live');
            await reject(prior,'previous');
        }
        await record('prepare');
        publishIdentity();
        const peer=await wait('B-'+round);
        await isolate(peer);
        await record('peek');
        await receive();
        publish('drained-'+round,true);
        await wait('verified-'+round);
        step='dwell';
        report('dwell',{duration:delays[round]});
        await pause(delays[round]);
        await end();
        if(round===delays.length-1){
            publish('finish',true);
            await wait('done');
            report('done',{rounds:round+1});
            void vscode.commands.executeCommand('workbench.action.quit');
        }else{
            publish('resume-'+(round+1),true);
            try { await vscode.commands.executeCommand('workbench.action.reloadWindow'); }
            catch(error){ if(error.message!=='Canceled') throw error; }
        }
    }else{
        for(round=0;round<delays.length;round++) {
            await record('prepare');
            publishIdentity();
            const peer=await wait('A-'+round,540000);
            await isolate(peer);
            await wait('drained-'+round);
            await record('peek');
            await receive();
            await checkOrdinary(round);
            await end();
            publish('verified-'+round,true);
        }
        await wait('finish',270000);
        check(Date.now()-start>=620000 && await reverse(pid)==='ok' && ledger().length===15,'peer duration');
        report('done',{rounds:round,pid,control,worker,space});
        publish('done',true);
    }
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(async e=>{
        report('failure',{step,message:String(e.message||e).slice(0,140)});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
