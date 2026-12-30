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
function publish(name,value){
    fs.writeFileSync(f(name+'.tmp'),JSON.stringify(value),{flag:'wx'});
    fs.renameSync(f(name+'.tmp'),f(name+'.json'));
}
async function run(context) {
    const packaged=config.scenario==='packaged';
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const application=Number(process.env.VSCODE_PID);
    check(vscode.version==='1.151.1' && enabled===config.enabled && ms?.packageJSON.version===config.version &&
        !!ppt===packaged && (!packaged || ppt.packageJSON.version==='2026.2.1') && application>0,'fixture');
    step='initial document';
    const uri=vscode.Uri.joinPath(vscode.workspace.workspaceFolders[0].uri,'seed.ps1');
    const doc=await vscode.workspace.openTextDocument(uri);
    await vscode.window.showTextDocument(doc,{preview:false});
    check(await until(()=>ms.isActive && (!packaged || ppt.isActive),90000),'inactive extension');
    const api=ms.exports;
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'startup');
    const details=await bound(api.getPowerShellVersionDetails(id),'identity');
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,application,host:process.pid,packaged});
    const fixture=quote(f('Cycle.ps1'));
    const bystander=vscode.window.createTerminal({name:'Fixture-control',shellPath:process.env.ComSpec,shellArgs:['/d','/q']});
    const ordinary=await bound(bystander.processId,'ordinary pid');
    bystander.sendText('set "PPT_CHECK=alive'+ordinary+'"',true);
    const token=async label=>{
        const file='control-'+phase+'-'+label+'.txt';
        check(!bystander.exitStatus && vscode.window.terminals.includes(bystander) && await bystander.processId===ordinary &&
            !exists(file) && vscode.window.activeTextEditor?.document===doc,'bystander or editor lost');
        bystander.sendText('>"'+f(file)+'" echo %PPT_CHECK%',true);
        check(await until(()=>exists(file)) && fs.readFileSync(f(file),'utf8').trim()==='alive'+ordinary,'ordinary state changed');
        report('sentinel',{ordinary,label});
    };
    const integrated=()=>vscode.window.terminals.filter(t=>t.creationOptions.isTransient &&
        t.creationOptions.name==='PowerShell Extension' && !t.exitStatus);
    const log=pid=>path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log');
    const previous=[];
    let settled,oldRequest,when;
    const receive=job=>vscode.commands.executeCommand('jobView.receive',{job:{Id:job}});
    for(phase=0;phase<3;phase++) {
        step='find owned console';
        const last=previous.at(-1);
        let terminal,pid,method=last?'passive':'startup';
        const ready=async()=>{
            const candidates=integrated().filter(t=>t!==last?.terminal);
            if(candidates.length!==1)return false;
            const t=candidates[0], n=await bound(t.processId,'terminal PID',6000);
            if(t.exitStatus || !Number.isSafeInteger(n) || n===last?.pid || !fs.existsSync(log(n)))return false;
            check(path.relative(t.creationOptions.shellPath,details.exePath)==='' && n!==ordinary,'not owned');
            terminal=t;pid=n;
            return true;
        };
        const begin=Date.now();
        if(last){
            step='Microsoft restart completion';
            method='PowerShell.RestartSession';
            const outcome=await bound(last.restart,'restart',75000);
            report('restart-completion',{outcome,previous:last.pid});
            check(await until(ready,45000),'no console after restart');
            check(outcome,'restart command rejected');
        }else check(await until(ready,25000),'no initial console');
        step='server connection';
        report('console',{pid,method,elapsed:Date.now()-begin});
        const inspect=tag=>{
            const old=previous.filter(t=>vscode.window.terminals.includes(t.terminal));
            report('inventory',{tag,terminalCount:vscode.window.terminals.length,old:old.map(t=>t.pid),
                active:integrated().length,priorBound:old.filter(t=>!t.terminal.exitStatus).length});
        };
        if(packaged)check(await until(async()=>await reverse(pid)==='ok',70000),'no bridge on current console');
        else check(await reverse(pid)==='ENOENT','unexpected bridge');
        await pause(2400);
        check(integrated().length===1 && integrated()[0]===terminal && await terminal.processId===pid,'unexpected owner change');
        const send=async command=>{
            check(!terminal.exitStatus && integrated().includes(terminal) && await terminal.processId===pid,'stale console');
            terminal.sendText(command,true);
        };
        let editor,document,scope;
        const call=(operation,target,member)=>reverse(pid,{protocol:'vscode-api',id:'resolve',operation,target,member});
        if(packaged){
            const get=async(target,member)=>{
                const reply=await call('get',target,member);
                check(reply?.success,'unresolved '+member);
                return reply.result;
            };
            editor=await get({path:['window']},'activeTextEditor');
            document=await get(editor,'document');
            scope=editor.handleScope;
            check(scope && scope===document.handleScope && (await get(document,'fileName')).value===uri.fsPath,'editor identity');
            for(const old of previous) {
                check(old.scope!==scope,'scope reused');
                for(const [operation,target,member] of [['get',old.document,'fileName'],['release',old.editor,undefined]]){
                    const reply=await call(operation,target,member);
                    check(reply?.success===false && reply.error?.includes('Stale VS Code API object handle'),'stale access');
                }
            }
        }
        inspect('connected');
        step='confirm live jobs';
        await token('connected');
        const n=10*phase;
        await send('& '+fixture+' '+n+' prepare');
        const state=await read(n+'-prepare',30000), space=state.id, ids=state.ids;
        check(state.pid===pid && space && !previous.some(x=>x.space===space) && ids.length===3 &&
            (!last || last.job===ids[0]),'replacement job numbers or ownership');
        report('identity',{pid,space,scope,ids,ordinary,method,stale:packaged?previous.length*2:0,elapsed:Date.now()-begin});
        async function audit(index,drained) {
            await send('& '+fixture+' '+(n+index)+' audit');
            const data=await read((n+index)+'-audit');
            const unread=data.jobs.filter(j=>j.data).map(j=>j.num);
            report('audit',{pid,space,n:n+index,unread,drained});
            check(data.pid===pid && data.id===space && data.jobs.length===3 && data.jobs.every(j=>j.complete &&
                ids.includes(j.num) && j.data===!(drained && j.num===ids[1]) && j.out===Number(j.data)),'wrong job read');
            await pause(600);
        }
        // Let any delayed command target the reused number before making a new request.
        await pause(phase===2?30000:2200);
        await audit(1,false);
        if(packaged) await bound(receive(ids[1]),'request output',18000);
        await pause(800);
        await audit(2,packaged);
        await token('verified');
        if(phase===2){
            await pause(6500);
            await audit(3,packaged);
            inspect('final');
            check(previous.every(p=>!vscode.window.terminals.includes(p.terminal)),'previous console still listed');
            if(packaged) {
                check(await reverse(pid)==='ok' && (await call('get',document,'fileName'))?.result?.value===uri.fsPath,'final reverse');
                check(settled && !settled.ok,'request never rejected');
            }
            check(!exists('10-interrupted-finish.json') && integrated().length===1,'old reply or new console');
            report('done',{pid,space,ordinary,delivered:packaged?3:0,reused:ids[0],noReplay:true,settled});
            await pause(1500);
            return;
        }
        step='arm verified process';
        publish('arm-'+phase,{application,pid,ordinary,host:process.pid,space,exe:details.exePath});
        const armed=await read('armed-'+phase);
        check(armed.pid===pid,'wrong native process');
        if(phase===1){
            step='unanswered prompt';
            await send('& '+fixture+' '+n+' interrupted');
            const waiting=await read(n+'-interrupted-start');
            check(waiting.pid===pid && waiting.id===space,'wrong prompt');
            await pause(2500);
            when=Date.now();
            if(packaged){
                const finish=ok=>{settled={ok,elapsed:Date.now()-when};report('settlement',settled);};
                oldRequest=Promise.resolve(receive(ids[0])).then(()=>finish(true),()=>finish(false));
            }
            await pause(1250);
            check(!settled && !exists(n+'-interrupted-finish.json'),'not waiting behind prompt');
        }
        step='terminate owned process';
        previous.push({pid,space,terminal,editor,document,scope,job:ids[0],requested:Date.now()});
        report('crash',{pid,mode:phase?'prompt':'idle',pending:!!oldRequest && !settled});
        publish('stop-'+phase,{pid,space});
        const deadline=Date.now()+12000;
        while(!exists('stopped-'+phase+'.json') && Date.now()<deadline)await pause(4);
        const closed=JSON.parse(fs.readFileSync(f('stopped-'+phase+'.json'),'utf8'));
        check(closed.pid===pid && closed.code!==0,'missing termination');
        const issued=Date.now();
        const listed=vscode.window.terminals.includes(terminal);
        const exitKnown=!!terminal.exitStatus;
        const prior=previous.at(-1);
        prior.restart=Promise.resolve(vscode.commands.executeCommand('PowerShell.RestartSession')).then(()=>true,()=>false);
        report('restart-attempt',{previous:pid,listed,exitKnown,sinceRequest:issued-prior.requested,
            sinceConfirmation:issued-closed.utc,issued});
        const detached=await until(async()=>await reverse(pid)==='ENOENT',15000);
        const removed=!vscode.window.terminals.includes(terminal);
        report('retired',{pid,code:closed.code,detached,removed,exit:terminal.exitStatus?.code});
        check(detached,'stale pipe after termination');
        await token('after');
    }
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message??e).slice(0,120)}))
        .finally(()=>vscode.commands.executeCommand('workbench.action.quit'));
};
