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
    const {randomUUID}=require('node:crypto');
    await acquire();
    step='create remote session';
    const output=path.join(__dirname,'session.json');
    check(!fs.existsSync(output),'unexpected fixture file');
    await send('& '+quote(path.join(__dirname,'LocalSession.ps1')));
    check(await until(()=>exists(output),50000),'missing fixture file');
    const first=JSON.parse(fs.readFileSync(output,'utf8'));
    report('child',first);
    check(first.pid===pid && first.initialState==='Opened' && first.transport==='WSManConnectionInfo' &&
        first.tls && first.remote && first.sameRunspace && first.childName==='ProbeRemote' &&
        first.childPid!==pid && first.childPid>0 && first.childToken?.length===32 && Number.isInteger(first.sessionId),'remote identity');
    await pause(500);

    // The only action at an unknown prompt is to identify the shell to the fixture.
    const destination=async label=>{
        step=label;
        const file=path.join('C:\\Markers','ppt-'+randomUUID()+'.txt');
        check(!fs.existsSync(file),'unexpected marker');
        await send('[IO.File]::WriteAllText('+quote(file)+',"$PID,$global:PptTestId")');
        check(await until(()=>exists(file),16000),'marker unavailable');
        const [received,token]=fs.readFileSync(file,'utf8').trim().split(',');
        const same=token===first.childToken;
        const from=Number(received)===pid?'editor':'remote';
        report('marker',{label,from,received:Number(received),same,tab:tab(),pid});
        if(from==='editor')check(!token,'editor marker');
        else check(Number(received)===first.childPid && same,'remote session marker');
        await pause(200);
        return from;
    };
    const pin=async i=>{
        step='pin '+i;
        check(tab()==='A','pin editor');
        let ended=false, problem;
        const action=cmd('poshProTools.pinSession').then(()=>ended=true,e=>{problem=e; ended=true;});
        // One WSMan option. Use the workbench's real picker on the disposable runner.
        for(let n=0;n<12 && !ended;n++) {
            await pause(n===0?900:300);
            if(!ended) await cmd('workbench.action.acceptSelectedQuickOpenItem');
        }
        await action;
        if(problem)throw problem;
        await pause(500);
        check(await destination('pin'+i)==='remote','pin did not reach the selected child');
    };
    if(scenario!=='manual')await pin(1);
    const switchTo=async doc=>{
        await select(doc);
        await pause(2500);
        check(tab()===(doc===a?'A':'B'),'switch target');
    };
    let actual;
    if(scenario==='single'){
        await switchTo(b);
        check(await destination('away')==='editor','unexpected destination after switching away');
        await switchTo(a);
        actual=await destination('return');
    }else{
        if(scenario==='unpin'){
            await cmd('poshProTools.unpinSession');
            await pause(600);
            check(await destination('after-unpin')==='remote','unpin changed prompt');
        }
        if(scenario!=='manual'){
            await send('Exit-PSSession');
            await pause(1000);
        }
        check(await destination('before-manual')==='editor','manual entry baseline');
        report('manual-target',{sessionId:first.sessionId,sessionRunspace:first.sessionRunspace,same:true});
        await send('Enter-PSSession -Id '+first.sessionId);
        await pause(1400);
        check(await destination('manual')==='remote','manual entry to same WSMan runspace');
        await switchTo(b);
        actual=await destination('manual-after-switch');
    }
    const connected=await reverse(pid)==='ok';
    const matched=actual==='remote';
    const disposition=matched?'retained':scenario==='same'?'manual-reentry-popped':'unexpected-control-destination';
    report('result',{scenario,expected:'remote',actual,tab:tab(),matched,connected,disposition});
    check(connected,'lost endpoints');
    check(tab()===(scenario==='single'?'A':'B'),'final tab');
    if(scenario!=='same')check(matched,'unexpected control destination');
    report('done');
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
