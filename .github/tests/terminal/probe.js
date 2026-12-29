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
function reverse(pid) {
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
        socket.on('connect', () => socket.write(JSON.stringify({
            protocol: 'vscode-api', id: 'version', operation: 'get', member: 'version'
        }) + '!PS'));
        socket.setEncoding('utf8');
        socket.on('data', chunk => { text += chunk; });
        socket.on('end', () => {
            try {
                const reply = JSON.parse(text);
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
        report('input',{label});
        await send("[IO.File]::WriteAllText("+quote(file)+",([string]$PID+'|'+[Runspace]::DefaultRunspace.InstanceId.ToString()+'|'+[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()))");
        check(await until(()=>exists(file),14000),'marker unavailable');
        const [raw,runspace,clock]=fs.readFileSync(file,'utf8').split('|');
        const received=Number(raw);
        check(Number.isSafeInteger(received)&&received>0,'invalid marker');
        report('marker',{label,received,runspace,tab:tab(),pid,executed:Number(clock)-start});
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
    const delay=Number(scenario.replace(/^[a-z]+/,''));
    check([170,600,1600].includes(delay),'delay');
    const prior=Date.now();
    await select(b);
    await pause(delay);
    const early=await markerPid('first-switch');
    const firstAt=Date.now()-prior;
    await pause(2700);
    const after=await markerPid('second');
    await pause(1800);
    const later=await markerPid('third');
    const expected=pid;
    const connected=await reverse(pid)==='ok';
    const stable=after===later;
    const matched=later===expected;
    const timeline=[];
    for(const source of ['client','server']){
        const file=process.env.PPT_TRACE+'.'+source;
        const raw=fs.readFileSync(file,'utf8');
        for(const line of raw.split(/\r?\n/).filter(Boolean)){
            const [wall,signal,op,thread]=line.split('|');
            timeline.push({source,at:Number(wall)-start,signal,op,thread});
        }
    }
    timeline.sort((a,b)=>a.at-b.at);
    const exit=timeline.filter(e=>e.op==='Exit');
    const mode=timeline.find(e=>e.signal==='priority')?.op;
    const expectedMode=scenario.startsWith('next')?'Next':'Normal';
    check(mode===expectedMode,'incorrect priority');
    const waiting=timeline.filter(e=>e.signal==='waiting');
    report('trace',{timeline,mode,delay,waiting:waiting.length});
    report('exit',{exit});
    check(exit.length>0,'missing automatic exit trace');
    report('result',{scenario,expected,early,firstAt,delay,mode,actual:later,after,later,stable,matched,connected,
        disposition:later===pid?'local':'child'});
    check(connected && tab()==='B','invalid observation');
    check([early,after,later].every(x=>x===pid || x===first.childPid.value),'unknown prompt');
    report('done',{measured:true,matched});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
