// The same 10 restarts in separate, disposable VS Code windows. The original
// VSIX is tested as shipped, then an observer inspects host-side identity.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const observed = config.scenario === 'observer';
const start = Date.now();
let step='profile', iteration=0;
function report(event, data={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,step,iteration,ms:Date.now()-start,...data})+'\n');
}
function check(ok,name) { if(!ok) throw new Error(name); }
function classify(result,started,expires) {
    const error=result.Error||'';
    const remaining=/remaining=(-?\d+)/.exec(error);
    const reason=!error?'ok':error.includes('Editor command expired')?'expired':
        error.includes('No pushed PowerShell session')?'no-child':
        error.includes('The selected PowerShell session has changed')?'changed':
        error.includes('not the pinned session')?'different':
        error.includes('ownership could not be verified')?'ownership':
        error.includes('CanceledException')?'cancelled':'other';
    return {elapsed:Date.now()-started,requested:expires-started,reason,
        remaining:remaining?Number(remaining[1]):undefined};
}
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
    const open=file=>vscode.workspace.openTextDocument(vscode.Uri.joinPath(folder,file));
    const pinned=await open('pinned.ps1'), local=await open('local.ps1');
    const cmd=(name,limit=25000)=>bound(vscode.commands.executeCommand(name),name,limit);
    const show=async doc=>{
        step=doc===pinned?'pinned':'local';
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        check(await until(()=>vscode.window.activeTextEditor?.document===doc),'editor focus');
    };
    await show(pinned);
    const apiResult=await bound(ppt.activate(),'extension startup',60000);
    const {service,pin}=observed?apiResult:{};
    let invoke;
    const calls=[];
    if(observed) {
        check(service && pin,'observer');
        invoke=service.invokeMethod.bind(service);
        service.invokeMethod=async function(method,args,...rest) {
            if(method!=='ExecuteEditorCommand') return invoke(method,args,...rest);
            const started=Date.now();
            const op={operation:args[0],value:args[1],instance:args[2],pid:service.processId};
            calls.push(op);
            report('attempt',op);
            try {
                const result=await invoke(method,args,...rest);
                op.ok=!result.Error;
                Object.assign(op,classify(result,started,args[3]));
                return result;
            } finally { report('dispatch',op); }
        };
    }
    report('start',{editor:vscode.version,microsoft:config.version,ps:details.version,enabled,
        scenario:config.scenario,extensionPid:process.pid,observed});
    const exists=f=>fs.existsSync(f)&&fs.statSync(f).size>0;
    const quote=file=>"'"+file.replace(/'/g,"''")+"'";
    const refused=[],sent=new Map(),generations=new Set(),serverIds=new Set();
    let sequence=0;
    async function verify(c) {
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===c.terminal &&
            !c.terminal.exitStatus && await c.terminal.processId===c.pid,'terminal identity');
        if(observed) check(service.processId===c.pid && service.session.terminal===c.terminal &&
            service.transport===c.transport,'service ownership');
    }
    async function acquire(old) {
        step='acquire';
        let terminal,pid;
        check(await until(async()=>{
            if(vscode.window.terminals.length!==1) return false;
            terminal=vscode.window.terminals[0];
            if(terminal.exitStatus || terminal===old?.terminal) return false;
            pid=await bound(terminal.processId,'process id',5000);
            return Number.isSafeInteger(pid) && pid>0 && pid!==old?.pid &&
                (!observed || (service.processId===pid && service.transport?.runspace &&
                    service.transport!==old?.transport)) && await reverse(pid)==='ok';
        },65000),'new endpoint');
        const opts=terminal.creationOptions;
        check(opts.isTransient && path.relative(opts.shellPath,details.exePath)==='' &&
            opts.name==='PowerShell Extension' &&
            fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'PowerShell ownership');
        const raw=await reverse(pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
        check(raw?.success && raw.result?.kind==='array' && raw.result.items.length===1,'list terminals');
        const selected=raw.result.items[0];
        check(selected.kind==='handle' && Number.isInteger(selected.handle) && selected.handleScope,'missing handle');
        const target={handle:selected.handle,handleScope:selected.handleScope};
        const named=await reverse(pid,{protocol:'vscode-api',id:'name',operation:'get',target,member:'name'});
        check(named?.success && named.result?.value===terminal.name,'wrong terminal');
        const current={terminal,pid,target,transport:service?.transport,runspace:service?.transport?.runspace};
        await verify(current);
        report('owner',{pid,extensionPid:process.pid,generation:service?.sessionId,
            numericHandle:target.handle,reusedHandle:!!old && target.handle===old.target.handle});
        if(old) {
            check(target.handleScope!==old.target.handleScope,'stale dispatcher');
            const file=path.join(__dirname,'stale'+iteration+'.txt');
            check(!fs.existsSync(file),'unexpected stale fixture');
            const reply=await send(current,old.target,file);
            check(reply?.success===false && reply.error?.includes('Stale VS Code API object handle') &&
                !fs.existsSync(file),'stale handle dispatch');
            refused.push(file);
            report('stale',{blocked:true,pid,oldPid:old.pid});
        }
        await pause(700);
        return current;
    }
    function markerText(file) {
        return "[IO.File]::AppendAllText("+quote(file)+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()+';'))";
    }
    const send=(c,target,file)=>reverse(c.pid,{protocol:'vscode-api',id:'send',operation:'invoke',target,member:'sendText',
        arguments:[{kind:'primitive',value:markerText(file)},{kind:'primitive',value:true}]});
    async function child(c) {
        step='child';
        await verify(c);
        const index=iteration+1;
        const file=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(file),'unexpected fixture file');
        c.terminal.sendText('& '+quote(path.join(__dirname,'LocalSession.ps1'))+' '+index,true);
        check(await until(()=>exists(file),35000),'child unavailable');
        const data=JSON.parse(fs.readFileSync(file,'utf8'));
        report('child',data);
        check(data.pid===c.pid && data.initialState==='Opened' && data.childEdition==='Desktop' &&
            data.childPid?.PSComputerName==='localhost' && data.childPid.RunspaceId===data.sessionRunspace &&
            data.childPid.value>0 && data.childPid.value!==c.pid && Number.isInteger(data.sessionId) &&
            data.options.length===1 && data.options[0]===data.sessionId && data.name==='TestChild'+index &&
            /^[0-9a-f-]{36}$/i.test(data.serverRunspace) && !generations.has(data.runspace) &&
            !serverIds.has(data.serverRunspace),'child identity');
        generations.add(data.runspace);
        serverIds.add(data.serverRunspace);
        Object.assign(c,{data});
        await pause(350);
        if(observed) {
            const list=await service.GetSessions();
            check(c.transport.runspace===data.runspace && list.length===1 &&
                list[0].InstanceId===data.sessionRunspace && list[0].Id===data.sessionId &&
                list[0].ConnectionId===service.sessionId,'session discovery');
            c.selection=list[0];
        }
    }

    const names=editor=>editor?.document===pinned?'pinned':editor?.document===local?'local':'other';
    function stored() {
        const old=pin.pins.pins.get(pinned.uri.toString());
        return {storedId:old?.Id,storedName:old?.Name,count:pin.pins.pins.size,
            flag:!!pin.pins.owned,bar:pin._statusBarItem.text};
    }

    async function readFrame(current,fixture) {
        check(service.processId===current.pid && service.transport===current.transport,'transport ownership');
        const inspect=`
        $r = Get-Runspace | Where-Object { $_.InstanceId -eq [guid]'${current.runspace}' }
        $h = $r.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($r)
        $internal = $h.GetType().GetField('_internalHost',[Reflection.BindingFlags]'Instance, NonPublic').GetValue($h)
        $children=@(Get-Runspace | Where-Object { $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' })
        $missing=@($children | Where-Object { !$_.GetType().GetProperty('Host',[Reflection.BindingFlags]'Instance, NonPublic') })
        [ordered]@{pid=$PID; pushed=$internal.IsRunspacePushed; remote=$internal.Runspace.RunspaceIsRemote; selected=$internal.Runspace.InstanceId.ToString();openChildren=$children.Count;missingHost=$missing.Count} | ConvertTo-Json -Compress`;
        const result=await service.invokeMethod('ExecutePowerShell',[inspect],false);
        check(!result.Error && !!result.Data,'host introspection');
        const info=JSON.parse(result.Data);
        const atLocal=info.selected===current.runspace && info.remote===false && info.pushed===false;
        const atChild=!!(fixture && info.selected===fixture.sessionRunspace && info.remote===true && info.pushed===true);
        report('state',{...info,atLocal,atChild,active:names(vscode.window.activeTextEditor),...stored()});
        check(info.pid===current.pid && (atLocal||atChild),'unexpected active frame');
        return {atLocal,atChild,...stored()};
    }



    async function marker(c,label,remote,guarded=false) {
        step=label;
        await verify(c);
        let file;
        const before=Date.now();
        while(true) {
            file=path.join(__dirname,'marker'+(++sequence)+'.txt');
            check(!fs.existsSync(file),'unexpected marker');
            if(!guarded) {
                c.terminal.sendText(markerText(file),true);
                break;
            }
            const reply=await send(c,c.target,file);
            if(reply?.success===true) break;
            check(reply?.success===false && reply.error?.includes('Wait for the PowerShell session switch') &&
                !fs.existsSync(file),'unexpected routing refusal');
            refused.push(file);
            report('pending',{label,sequence});
            check(Date.now()-before<18000,'routing deadline');
            await pause(500);
        }
        const ready=()=>exists(file)&&fs.readFileSync(file,'utf8').endsWith(';');
        if(!await until(ready,15000)) {
            report('delayed',{label,pid:c.pid,connected:await reverse(c.pid)==='ok',exists:fs.existsSync(file)});
            if(observed) await state(c,remote);
            check(await until(ready,20000),'missing marker after additional observation');
        }
        const text=fs.readFileSync(file,'utf8');
        const expected=remote?c.data.childPid.value:c.pid;
        const guid=remote?c.data.serverRunspace:c.data.runspace;
        const matched=text===expected+'|'+guid+';';
        report('marker',{label,guarded,expected,received:Number(text.split('|')[0]),matched,elapsed:Date.now()-before});
        check(matched,'unexpected marker destination');
        sent.set(file,text);
        await pause(300);
    }
    function noReplay() {
        check(refused.every(file=>!fs.existsSync(file)) &&
            [...sent].every(([file,text])=>fs.readFileSync(file,'utf8')===text),'unexpected replay');
    }
    async function state(c,remote) {
        await verify(c);
        const info=await readFrame(c,c.data);
        check(remote?info.atChild:info.atLocal,'wrong host frame');
        return info;
    }
    check(observed,'observer only');
    const current=await acquire();
    await child(current);
    await state(current,false);
    await marker(current,'before',false);
    step='paired deadlines';
    let pairs=0;
    const started=performance.now();
    const counts={};
    async function sample(budget) {
        const origin=performance.now();
        const sent=Date.now(), expires=sent+budget;
        const reply=await invoke('ExecuteEditorCommand',['Exit',current.data.sessionId,
            current.data.sessionRunspace,expires],false);
        const elapsed=performance.now()-origin;
        const diagnosis=classify(reply,sent,expires);
        const info={...diagnosis,sent,expires,msTaken:+elapsed.toFixed(3)};
        if(diagnosis.remaining!==undefined)info.receivedAt=expires-diagnosis.remaining;
        const key=budget+'-'+diagnosis.reason;
        counts[key]=(counts[key]||0)+1;
        check(diagnosis.reason==='ok'||(diagnosis.reason==='expired' && Number.isFinite(diagnosis.remaining)),'unexpected host response');
        return info;
    }
    for(let block=0;block<12;block++){
        const low=await sample(-100);
        const high=await sample(12500);
        report('controls',{block,low,high});
        check(low.reason==='expired' && low.remaining<=0 && high.reason==='expired' && high.remaining>10000,'control response');
        const batch=[];
        for(let n=0;n<70 && performance.now()-started<(block+1)*8000;n++){
            const order=pairs%2===0?[10000,9950]:[9950,10000];
            const a=await sample(order[0]);
            await pause(7+n%17);
            const b=await sample(order[1]);
            batch.push([a,b]);
            pairs++;
            await pause(23+n%19);
        }
        report('batch',{block,batch,pairs});
        await state(current,false);
        await pause(Math.max(50,(block+1)*8000-(performance.now()-started)));
    }
    await marker(current,'after',false);
    noReplay();
    check(pairs>=12 && await reverse(current.pid)==='ok','incomplete measurement');
    report('done',{measured:true,pairs,counts,msTaken:performance.now()-started});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{message:String(e?.message??e).slice(0,140)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
