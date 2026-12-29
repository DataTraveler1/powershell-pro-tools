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
    const child=async index=>{
        step='create SSH child '+index;
        const output=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(output),'unexpected fixture file');
        await send('& '+quote(path.join(__dirname,'SshSession.ps1'))+' '+index);
        check(await until(()=>exists(output),35000),'missing fixture file');
        const data=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',{index,...data});
        check(data.pid===pid && data.initialState==='Opened' && data.sender && data.transport==='SSHConnectionInfo' &&
            data.childName===(index===1?'PPTSSHA':'PPTSSHB') && data.computer===data.socket?.address && data.remoteId===data.sessionRunspace && data.established &&
            data.socket?.pid===data.childPid && data.socket.subsystem==='powershell' &&
            data.socket.address!==data.socket.peer && data.socket.address!=='127.0.0.1' &&
            data.childPid>0 && Number.isInteger(data.sessionId),'SSH child identity');
        identities.set('editor',{pid,runspace:data.runspace});
        identities.set(data.childName,{pid:data.childPid,runspace:data.serverRunspace});
        await pause(350);
        return data;
    };
    const identities=new Map();
    const {execFileSync}=require('node:child_process');
    const {randomUUID}=require('node:crypto');
    // Marker files are always local to the selected prompt. No shared directories.
    const marker=async label=>{
        step=label;
        const name='marker-'+randomUUID()+'.txt';
        const local=path.join(__dirname,name),remote='C:\\portable\\'+name;
        check(!fs.existsSync(local),'unexpected local marker');
        await send('$f=if($env:COMPUTERNAME -in "PPTSSHA","PPTSSHB"){'+quote(remote)+'}else{'+quote(local)+'};[IO.File]::WriteAllText($f,($env:COMPUTERNAME+"|"+$PID+"|"+[Runspace]::DefaultRunspace.InstanceId.ToString()))');
        await pause(500);
        let content,from;
        check(await until(()=>{
            if(exists(local)) {
                from='editor';
                content=fs.readFileSync(local,'utf8');
            } else {
                for(const server of ['PPTSSHA','PPTSSHB']) {
                    if(!identities.has(server))continue;
                    try {
                        content=execFileSync('docker',['exec',server.toLowerCase(),'cmd','/d','/c','type',remote],
                        {stdio:['ignore','pipe','pipe'],windowsHide:true,encoding:'utf8',timeout:5000});
                        from=server;
                        break;
                    } catch {continue;}
                }
            }
            return !!content;
        },16000),'marker unavailable');
        const [host,raw,runspace]=content.trim().split('|');
        const received=Number(raw);
        report('marker',{label,from,received,runspace,tab:tab(),pid});
        const expected=identities.get(from);
        check(host===(from==='editor'?process.env.COMPUTERNAME:from) && expected.pid===received &&
            expected.runspace===runspace && !!runspace,'unexpected prompt identity');
        await pause(200);
        return from;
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
        check(await marker('pin-'+editor)===record.childName,'unexpected pin destination');
    };
    await pin(first,'A');
    // Allow the marker pipeline to finish before testing navigation from an idle prompt.
    await pause(1700);
    await select(b);
    await pause(3500);
    const away=await marker('first-switch');
    if(away!=='editor') {
        await pause(4000);
        await marker('first-switch-later');
        throw new Error('expected local before second pin');
    }
    await pause(900);
    const second=await child(2);
    check(first.sessionRunspace!==second.sessionRunspace && first.childName!==second.childName && first.socket.address!==second.socket.address && first.serverRunspace!==second.serverRunspace,'duplicate session');
    await pin(second,'B');
    await pause(1700);
    await select(a);
    await pause(3500);
    check(await marker('return-A')===first.childName,'expected first pin on return to A');
    const regular=scenario==='ordinary-pair';
    const retained=scenario==='same-pair';
    let target=first;
    if (!regular) {
        await pause(1000);
        await send('Exit-PSSession');
        await pause(1000);
        check(await marker('after-exit')==='editor','manual exit');
        const verify=path.join(__dirname,'known.txt');
        await send("[IO.File]::WriteAllText("+quote(verify)+",(Get-PSSession -Id "+target.sessionId+").Runspace.InstanceId.ToString())");
        check(await until(()=>exists(verify),10000) && fs.readFileSync(verify,'utf8')===target.sessionRunspace,'changed session before manual entry');
        report('confirmed',{id:target.sessionId,instance:target.sessionRunspace,same:target===first});
        await pause(300);
        await send('Enter-PSSession -Id '+target.sessionId);
        await pause(1400);
        check(await marker('manual')===target.childName,'manual entry');
        if (scenario==='unpin-pair') {
            await cmd('poshProTools.unpinSession');
            await pause(600);
            check(await marker('after-unpin')===target.childName,'unpin disturbed active session');
        }
    }
    await pause(1700);
    await select(b);
    await pause(3500);
    const after=await marker('after-switch');
    await pause(1400);
    const later=await marker('after-settle');
    const expected=regular?second.childName:target.childName;
    const connected=await reverse(pid)==='ok';
    const stable=after===later;
    const matched=after===expected;
    report('result',{scenario,expected,actual:after,later,stable,matched,connected,retained,
        disposition:after});
    check(connected && stable && tab()==='B','unreliable observation');
    check(after===second.childName || after===target.childName,'unknown prompt');
    if(!retained)check(matched,'control destination');
    report('done',{measured:true,matched});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
