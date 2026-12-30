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
let cycle=0;
function report(event, data = {}) {
    fs.appendFileSync(config.report, JSON.stringify({phase, cycle, ms: Date.now() - start, event, ...data}) + '\n');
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
    const servers=new Map();
    const child=async index=>{
        step='create local child '+index;
        const output=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(output),'unexpected fixture file');
        await send('& '+quote(path.join(__dirname,'LocalSession.ps1'))+' '+index);
        check(await until(()=>exists(output),35000),'missing fixture file');
        const data=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',{index,...data});
        check(data.pid===pid && data.initialState==='Opened' && data.childEdition==='Desktop' &&
            data.childPid?.PSComputerName==='localhost' && data.childPid.RunspaceId===data.sessionRunspace &&
            data.childPid.value>0 && data.childPid.value!==pid && Number.isInteger(data.sessionId),'local child identity');
        check(/^[0-9a-f-]{36}$/i.test(data.serverRunspace),'missing server identity');
        servers.set(data.childPid.value,data.serverRunspace);
        await pause(350);
        return data;
    };
    // Identify the process and its actual server runspace, independently of the pin.
    const markerPid=async label=>{
        step=label;
        const file=path.join(__dirname,'marker'+(++sequence)+'.txt');
        check(!fs.existsSync(file),'unexpected marker');
        await send("[IO.File]::WriteAllText("+quote(file)+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()))");
        check(await until(()=>exists(file),14000),'marker unavailable');
        const [raw,runspace]=fs.readFileSync(file,'utf8').split('|');
        const received=Number(raw);
        check(Number.isSafeInteger(received)&&received>0,'invalid marker');
        report('marker',{label,received,runspace,tab:tab(),pid});
        const local=received===pid;
        check(runspace && runspace===(local?first.runspace:servers.get(received)),'unexpected server identity');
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
        check(!ended && /^[A-Za-z]+$/.test(record.name),'picker');
        // Navigate in the same order as the local Get-PSSession result.
        const i=record.options.indexOf(record.sessionId);
        check(i>=0 && i<2 && record.options.length===(editor==='A'?1:2),'picker order');
        if(i===1) await cmd('workbench.action.quickOpenSelectNext');
        await pause(400);
        await cmd('workbench.action.acceptSelectedQuickOpenItem');
        await action;
        if(problem)throw problem;
        await pause(600);
        check(await markerPid('pin-'+editor)===record.childPid.value,'unexpected pin destination');
    };
    await pin(first,'A');
    step='identify the generated terminal handle';
    const raw=await reverse(pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
    check(raw?.success && raw.result?.kind==='array' && raw.result.items.length===1,'unexpected terminal API response');
    const selected=raw.result.items[0];
    check(selected.kind==='handle' && Number.isInteger(selected.handle) && selected.handleScope,'missing handle');
    const target={handle:selected.handle,handleScope:selected.handleScope};
    const named=await reverse(pid,{protocol:'vscode-api',id:'name',operation:'get',target,member:'name'});
    check(named?.success && named.result?.value===owned.name,'not our PowerShell extension console');
    const sendBridge=async (kind,file)=>{
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
            !owned.exitStatus && await owned.processId===pid,'console changed');
        check(!fs.existsSync(file),'unexpected marker');
        const text="[IO.File]::AppendAllText("+quote(file)+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()))";
        const message=kind==='legacy'?
            {type:'vscode.Terminal.sendText',args:{name:owned.name,text,addNewLine:true}}:
            {protocol:'vscode-api',id:'send',operation:'invoke',target,member:'sendText',arguments:[
                {kind:'primitive',value:text},{kind:'primitive',value:true}
            ]};
        const reply=await reverse(pid,message);
        check(reply && typeof reply==='object' && (kind==='legacy' || reply.id==='send'),'missing reply');
        return reply;
    };
    const refusals=[], delivered=[];
    const waiting='Wait for the PowerShell session switch to finish';
    const warning='Check the PowerShell console and select a session';
    const noReplay=()=>refusals.every(file=>!fs.existsSync(file)) &&
        delivered.every(({file,value})=>fs.readFileSync(file,'utf8')===value);
    const fresh=async (kind,label,expected,runspace,allowPending=false)=>{
        step=label;
        const deadline=Date.now()+15000;
        do {
            const file=path.join(__dirname,'fresh-'+(++sequence)+'.txt');
            const reply=await sendBridge(kind,file);
            if(allowPending && reply.success===false && reply.error?.includes(waiting)){
                check(!fs.existsSync(file),'unexpected pending delivery');
                refusals.push(file);
                report('pending-check',{label,kind,sequence});
                await pause(550);
                continue;
            }
            check(kind==='legacy'?Object.keys(reply).length===0:reply.success===true,'unexpected refusal '+label);
            check(await until(()=>exists(file),14000),'missing healthy marker');
            const value=fs.readFileSync(file,'utf8');
            const [raw,actual]=value.split('|');
            report('marker',{label,kind,sequence,received:Number(raw),runspace:actual,tab:tab(),pid});
            check(value===expected+'|'+runspace,'unexpected healthy destination');
            delivered.push({file,value});
            await pause(400);
            return;
        } while(Date.now()<deadline);
        throw new Error('route never confirmed');
    };
    let checkedRefusals=0;
    const refuse=async (stage,expectedMessage)=>{
        step='check '+stage;
        for(const kind of ['legacy','generated']){
            const file=path.join(__dirname,'declined-'+cycle+'-'+stage+'-'+kind+'.txt');
            const reply=await sendBridge(kind,file);
            const declined=reply.success===false && reply.error?.includes(expectedMessage);
            report('refusal',{stage,kind,declined:!!declined,error:reply.error?.slice(0,120)});
            check(declined && !fs.existsSync(file),'expected routing refusal '+kind);
            refusals.push(file);
        }
        // Synthetic out-of-range job. Only the immediate editor-side refusal counts.
        let error;
        try { await bound(vscode.commands.executeCommand('jobView.receive',{job:{Id:2147483647}}),'receive',1500); }
        catch(e){error=String(e?.message || e);}
        const declined=error?.includes(expectedMessage);
        report('refusal',{stage,kind:'ReceiveJob',declined:!!declined,error:error?.slice(0,120)});
        check(declined,'expected command refusal');
        checkedRefusals+=3;
    };
    const runCycle=async scenario=>{
        const roundStart=Date.now();
        const initialDeliveries=delivered.length, initialRefusals=refusals.length;
        const initialSwitches=switches.length;
        report('round',{scenario,pid,child:first.childPid.value});
        if(cycle>1){
            await select(a);
            await fresh('generated','return-A',first.childPid.value,first.serverRunspace,true);
        }
        if(scenario==='pending'){
            step='start short bounded child pipeline';
            const ready=path.join(__dirname,'ready'+cycle+'.txt'), release=path.join(__dirname,'release'+cycle+'.txt'), done=path.join(__dirname,'finished'+cycle+'.txt');
            check([ready,release,done].every(f=>!fs.existsSync(f)),'unexpected fixture state');
            const hold="& { $end=[datetime]::UtcNow.AddSeconds(8); [IO.File]::WriteAllText("+quote(ready)+",[string]$PID); while(-not [IO.File]::Exists("+quote(release)+") -and [datetime]::UtcNow -lt $end){Start-Sleep -Milliseconds 50}; [IO.File]::WriteAllText("+quote(done)+",[string]$PID) }";
            await send(hold);
            try {
                check(await until(()=>exists(ready),12000) && Number(fs.readFileSync(ready,'utf8'))===first.childPid.value,'expected active child');
                await select(b);
                check(tab()==='B' && switches.slice(initialSwitches).some(e=>e.tab==='B'),'missing editor event');
                const before=Date.now();
                await refuse('immediate',waiting);
                await select(a);
                await select(b);
                check(switches.slice(-3).map(e=>e.tab).join('')==='BAB','missing superseding events');
                await refuse('superseded',waiting);
                await pause(Math.max(0,1600-(Date.now()-before)));
                await refuse('at-1600ms',waiting);
                check(!fs.existsSync(done),'child already released');
                report('blocked',{pid:first.childPid.value,elapsed:Date.now()-before,stillHeld:true});
            } finally {
                fs.writeFileSync(release,'1',{flag:'wx'});
            }
            check(await until(()=>exists(done),12000) && Number(fs.readFileSync(done,'utf8'))===first.childPid.value,'child completion');
            await pause(3300);
        }else{
            step='manual re-entry';
            await send('Exit-PSSession');
            await pause(1000);
            check(await markerPid('manual-exit')===pid,'manual exit');
            await send('Enter-PSSession -Id '+first.sessionId);
            await pause(1400);
            check(await markerPid('entered')===first.childPid.value,'manual entry');
            await select(b);
            await pause(3400);
            await refuse('unconfirmed',warning);
            check(await markerPid('preserved')===first.childPid.value,'lost manual session');
            if(scenario==='picker'){
                step='return to local and cancel verified session picker';
                await send('Exit-PSSession');
                await pause(1100);
                check(await markerPid('manual-return')===pid,'return to local');
                // A typed exit alone does not establish a verified route.
                await refuse('typed-return',warning);
                let ended=false,problem;
                const action=cmd('poshProTools.pinSession').then(()=>ended=true,e=>{problem=e;ended=true});
                await pause(1500);
                check(!ended,'expected a picker after local verification');
                for(let n=0;n<16 && !ended;n++) {
                    await cmd('workbench.action.closeQuickOpen');
                    await pause(300);
                }
                await action;
                if(problem) throw problem;
                report('recovery',{action:'cancel-picker'});
            }else{
                step='explicit exit';
                const at=Date.now(), sent=performance.now();
                try {
                    await cmd('poshProTools.exitSession');
                    report('explicit',{at,ok:true,elapsed:performance.now()-sent,pid});
                } catch (problem) {
                    report('explicit',{at,ok:false,elapsed:performance.now()-sent,pid});
                    await pause(1000);
                    const connected=await reverse(pid)==='ok';
                    report('post-error',{connected,noReplay:noReplay()});
                    if(connected) await markerPid('after-exit-error');
                    step='explicit exit';
                    throw problem;
                }
                await pause(1000);
                report('recovery',{action:'explicit-exit'});
            }
        }
        step='verify destination and resume delivery';
        await fresh('generated','healthy-generated',pid,first.runspace,scenario==='pending');
        await fresh('legacy','healthy-legacy',pid,first.runspace);
        await pause(Math.max(1600,10000-(Date.now()-roundStart)));
        const actual=await markerPid('settled');
        const intact=noReplay();
        const matched=actual===pid && intact;
        const connected=await reverse(pid)==='ok';
        report('result',{scenario,expected:pid,actual,matched,connected,noReplay:intact,declinedWrites:refusals.length-initialRefusals,
            deliveredWrites:delivered.length-initialDeliveries,editorEvents:switches.length-initialSwitches,elapsed:Date.now()-roundStart});
        check(matched && connected && tab()==='B','final state');
    };
    const started=Date.now();
    for(let index=1;index<=32;index++){
        cycle=index;
        await runCycle(['pending','failed','pending','picker'][(index-1)%4]);
    }
    await pause(3000);
    check(noReplay() && await reverse(pid)==='ok','failed final audit');
    report('done',{measured:true,matched:true,noReplay:true,duration:Date.now()-started,pid,child:first.childPid.value,
        delivered:delivered.length,declined:checkedRefusals,declinedWrites:refusals.length,editorEvents:switches.length});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
