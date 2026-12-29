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
        await pause(350);
        return data;
    };
    // The only statement sent to an uncertain destination writes its own PID.
    const markerPid=async label=>{
        step=label;
        const file=path.join(__dirname,'marker'+(++sequence)+'.txt');
        check(!fs.existsSync(file),'unexpected marker');
        await send('[IO.File]::WriteAllText('+quote(file)+',[string]$PID)');
        check(await until(()=>exists(file),14000),'marker unavailable');
        const received=Number(fs.readFileSync(file,'utf8'));
        check(Number.isSafeInteger(received)&&received>0,'invalid marker');
        report('marker',{label,received,tab:tab(),pid});
        await pause(200);
        return received;
    };
    await acquire();
    const first=await child(1);
    const pin=async i=>{
        step='pin '+i;
        check(tab()==='A','pin editor');
        let ended=false, problem;
        const action=cmd('poshProTools.pinSession').then(()=>ended=true,e=>{problem=e; ended=true;});
        // One local option. Use the workbench's real picker on the disposable runner.
        for(let n=0;n<12 && !ended;n++) {
            await pause(n===0?900:300);
            if(!ended) await cmd('workbench.action.acceptSelectedQuickOpenItem');
        }
        await action;
        if(problem)throw problem;
        await pause(500);
        check(await markerPid('pin'+i)===first.childPid.value,'pin did not reach the selected child');
    };
    let expected, actual, reused=null, unpinned=null;
    if (scenario!=='manual') await pin(1);
    if (['unpin','manual','foreign'].includes(scenario)) {
        if (scenario==='unpin') {
            await cmd('poshProTools.unpinSession');
            await pause(600);
            unpinned=await markerPid('after-unpin');
            check(unpinned===first.childPid.value,'unpin must leave the current prompt intact');
        }
        if (scenario!=='manual') {
            await send('Exit-PSSession');
            await pause(1000);
            check(await markerPid('before-manual')===pid,'local before manual');
        }
        const manual=await child(2);
        check(first.sessionRunspace!==manual.sessionRunspace && first.childPid.value!==manual.childPid.value,'distinct manual target');
        await send('Enter-PSSession -Id '+manual.sessionId);
        await pause(1300);
        check(await markerPid('manual')===manual.childPid.value,'manual enter');
        await select(b);
        await pause(2400);
        expected=manual.childPid.value;
        actual=await markerPid('manual-after-switch');
    } else if (['burst','rapidA','rapidB'].includes(scenario)) {
        const toA=scenario==='rapidA';
        if (!toA) {
            await select(b);
            await pause(1800);
            check(await markerPid('slow-away')===pid,'slow away');
        }
        const before=switches.length;
        const count=scenario==='burst'?5:1;
        step='burst';
        for (let n=0;n<count;n++) { await select(toA?b:a); await select(toA?a:b); }
        await pause(4500);
        report('burst',{sequence:switches.slice(before)});
        check(tab()===(toA?'A':'B') && switches.slice(before).map(x=>x.tab).join('')===(toA?'BA':'AB').repeat(count),'burst delivery');
        expected=toA?first.childPid.value:pid;
        actual=await markerPid('burst-end');
    } else {
        if (scenario==='repeated') {
            for (const i of [2,3]) {
                await cmd('poshProTools.exitSession');
                await pause(520);
                check(await markerPid('exit'+i)===pid,'return to local');
                await pin(i);
            }
        }
        await select(b);
        await pause(2200);
        const away=await markerPid('away');
        report('away',{reachedLocal:away===pid});
        check(away===pid,'unexpected destination after switching away');
        if (scenario==='replaced') {
            step='restart';
            const old=pid;
            await cmd('PowerShell.RestartSession',55000);
            await bound(api.waitUntilStarted(id),'restarted');
            await pause(1100);
            await acquire();
            check(pid!==old && await reverse(old)!=='ok' && tab()==='B','replacement boundary');
            const second=await child(2);
            reused=second.sessionId===first.sessionId;
            check(second.sessionRunspace!==first.sessionRunspace && second.runspace!==first.runspace &&
                second.childPid.value!==first.childPid.value,'replacement identity');
            report('slot',{reused});
            check(reused,'replacement must reproduce numeric slot reuse');
            expected=pid;
        } else expected=first.childPid.value;
        await select(a);
        await pause(2600);
        actual=await markerPid('return');
    }
    const connected=await reverse(pid)==='ok';
    report('result',{scenario,expected,actual,reused,unpinned,tab:tab(),matched:actual===expected,connected});
    check(connected,'lost endpoints');
    check(actual===expected,'unexpected PowerShell destination');
    report('done');
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
