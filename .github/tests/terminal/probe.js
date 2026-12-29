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
    const bPath=path.join(folder,'other.ps1');
    fs.writeFileSync(bPath,'# Second editor',{flag:'wx'});
    const a=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
    const b=await vscode.workspace.openTextDocument(vscode.Uri.file(bPath));
    const select=async doc=>{
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        check(vscode.window.activeTextEditor?.document===doc,'editor mismatch');
    };
    const tab=()=>vscode.window.activeTextEditor?.document===a?'A':vscode.window.activeTextEditor?.document===b?'B':'other';
    await select(a);
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    const switches=[];
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(e=>{
        if (!e) { report('cleared'); return; }
        const name=e.document===a?'A':e.document===b?'B':'other';
        switches.push({tab:name,ms:Date.now()-start});
        report('editor',{tab:name});
    }));
    const cmd=async (name,limit=20000)=>bound(vscode.commands.executeCommand(name), name,limit);
    let owned, pid, sequence=0;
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
    const child=async index=>{
        step='create SSH child '+index;
        const output=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(output),'unexpected fixture file');
        await send('& '+quote(path.join(__dirname,'SshSession.ps1'))+' '+index);
        check(await until(()=>exists(output),35000),'missing fixture file');
        const data=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',{index,...data});
        check(data.pid===pid && data.initialState==='Opened' && data.sender && data.transport==='SSHConnectionInfo' &&
            data.computer==='127.0.0.1' && data.remoteId===data.sessionRunspace && data.established &&
            data.socket?.pid===data.childPid && data.socket.subsystem==='powershell' &&
            data.socket.address==='127.0.0.1' && data.socket.peer==='127.0.0.1' &&
            data.childPid>0 && data.childPid!==pid && Number.isInteger(data.sessionId),'SSH child identity');
        identities.set(pid, data.runspace);
        identities.set(data.childPid, data.serverRunspace);
        await pause(350);
        return data;
    };
    // The only statement sent to an uncertain destination writes its PID and runspace ID.
    const identities=new Map();
    const markerPid=async label=>{
        step=label;
        const file=path.join(__dirname,'marker'+(++sequence)+'.txt');
        check(!fs.existsSync(file),'unexpected marker');
        await send('[IO.File]::WriteAllText('+quote(file)+',([string]$PID+"|"+[Runspace]::DefaultRunspace.InstanceId.ToString()))');
        check(await until(()=>exists(file),14000),'marker unavailable');
        const [raw,runspace]=fs.readFileSync(file,'utf8').split('|');
        const received=Number(raw);
        report('marker',{label,received,runspace,tab:tab(),pid});
        check(Number.isSafeInteger(received)&&received>0 && runspace && identities.get(received)===runspace,'unexpected prompt identity');
        await pause(200);
        return received;
    };
    await acquire();
    const first=await child(1);
    const pin=async (record,editor)=>{
        step='pin '+editor;
        check(tab()===editor,'pin editor');
        let ended=false, problem;
        const action=cmd('poshProTools.pinSession').then(()=>ended=true,e=>{problem=e; ended=true;});
        await pause(1700);
        check(!ended && Array.isArray(record.order) && record.order.length===(editor==='A'?1:2),'picker');
        // The product displays entries in Get-PSSession order. Verify the actual PID after picking.
        const index=record.order.indexOf(record.sessionId);
        check(index===0 || index===1,'picker order');
        if (index===1) await cmd('workbench.action.quickOpenSelectNext');
        await pause(400);
        await cmd('workbench.action.acceptSelectedQuickOpenItem');
        await action;
        if(problem)throw problem;
        await pause(600);
        check(await markerPid('pin-'+editor)===record.childPid,'unexpected pin destination');
    };
    await pin(first,'A');
    step='identify the generated terminal handle';
    const raw=await reverse(pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
    check(raw?.success && raw.result?.kind==='array' && raw.result.items.length===1,'unexpected terminal API response');
    const selected=raw.result.items[0];
    check(selected.kind==='handle' && Number.isInteger(selected.handle) && selected.handleScope,'missing handle');
    const handleRef={handle:selected.handle,handleScope:selected.handleScope};
    const named=await reverse(pid,{protocol:'vscode-api',id:'name',operation:'get',target:handleRef,member:'name'});
    check(named?.success && named.result?.value===owned.name,'not our PowerShell extension console');
    const sendBridge=async (kind,file)=>{
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
            !owned.exitStatus && await owned.processId===pid,'console changed');
        check(!fs.existsSync(file),'unexpected marker');
        const text="[IO.File]::WriteAllText("+quote(file)+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()))";
        const message=kind==='legacy'?
            {type:'vscode.Terminal.sendText',args:{name:owned.name,text,addNewLine:true}}:
            {protocol:'vscode-api',id:'send',operation:'invoke',target:handleRef,member:'sendText',arguments:[
                {kind:'primitive',value:text},{kind:'primitive',value:true}
            ]};
        const reply=await reverse(pid,message);
        check(reply && typeof reply==='object' && (kind==='legacy' || reply.id==='send'),'missing reply');
        return reply;
    };
    const refusals=[];

    // Exercise the real Pro Tools write guard during setup. A refused file
    // is never sent again. Every accepted marker must reach the intended prompt.
    const checkedSetup=async(label,expected)=>{
        step=label;
        for(let i=0;i<6;i++){
            const file=path.join(__dirname,label+'-guard-'+i+'.txt');
            const reply=await sendBridge('generated',file);
            if(!reply.success){
                check(reply.success===false && reply.error?.includes('Wait for the PowerShell session switch to finish') &&
                    !exists(file),'unexpected refusal');
                refusals.push(file);
                report('refused',{label,i});
                await pause(550);
                continue;
            }
            check(await until(()=>exists(file),14000),'setup marker unavailable');
            const [raw,runspace]=fs.readFileSync(file,'utf8').split('|');
            const received=Number(raw);
            report('marker',{label,received,runspace,tab:tab(),pid});
            check(received===expected && identities.get(received)===runspace,'wrong setup prompt');
            await pause(300);
            return;
        }
        throw new Error('setup switch failed to finish');
    };
    await select(b);
    await pause(1600);
    await checkedSetup('first-switch',pid);
    const second=await child(2);
    check(first.sessionRunspace!==second.sessionRunspace && first.childPid!==second.childPid && first.serverRunspace!==second.serverRunspace && first.socket.peerPort!==second.socket.peerPort,'duplicate session');
    await pin(second,'B');
    await select(a);
    await pause(2200);
    await checkedSetup('return-A',first.childPid);
    const regular=scenario==='ordinary-pair';
    const retained=scenario==='same-pair';
    let target=first;
    if (!regular) {
        if (scenario==='explicit-pair') await cmd('poshProTools.exitSession');
        else await send('Exit-PSSession');
        await pause(1000);
        check(await markerPid('after-exit')===pid,'manual exit');
        if (scenario==='different-pair') target=await child(3);
        const verify=path.join(__dirname,'known.txt');
        await send("[IO.File]::WriteAllText("+quote(verify)+",(Get-PSSession -Id "+target.sessionId+").Runspace.InstanceId.ToString())");
        check(await until(()=>exists(verify),10000) && fs.readFileSync(verify,'utf8')===target.sessionRunspace,'changed session before manual entry');
        report('confirmed',{id:target.sessionId,instance:target.sessionRunspace,same:target===first});
        await pause(300);
        await send('Enter-PSSession -Id '+target.sessionId);
        await pause(1400);
        check(await markerPid('manual')===target.childPid,'manual entry');
        if (scenario==='unpin-pair') {
            await cmd('poshProTools.unpinSession');
            await pause(600);
            check(await markerPid('after-unpin')===target.childPid,'unpin disturbed active session');
        }
    }
    await select(b);
    await pause(2000);
    const after=await markerPid('after-switch');
    await pause(1400);
    const later=await markerPid('after-settle');
    const expected=regular?second.childPid:target.childPid;
    const connected=await reverse(pid)==='ok';
    const stable=after===later;
    const matched=after===expected;
    check(refusals.every(item=>!fs.existsSync(item)),'replayed refused setup marker');
    report('result',{blockedSetup:refusals.length,scenario,expected,actual:after,later,stable,matched,connected,retained,
        disposition:after===pid?'local':after===first.childPid?'child-A':after===second.childPid?'child-B':'child-C'});
    check(connected && stable && tab()==='B','unreliable observation');
    check(after===second.childPid || after===target.childPid,'unknown prompt');
    check(matched,'expected prompt destination');
    report('done',{measured:true,matched});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
