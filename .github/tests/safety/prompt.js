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
    const trigger = config.scenario.replace('2','');
    const control=trigger.startsWith('control');
    const prompt=trigger.endsWith('prompt');
    const enabled = vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt = vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version === '1.151.1' && ms?.packageJSON.version === config.version &&
        enabled===config.enabled && !!ppt===!control,'fixture');
    step='editor startup';
    const api = await bound(ms.activate(),'activation',45000);
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'session startup');
    const details = await bound(api.getPowerShellVersionDetails(id),'identity');
    const terminals = vscode.window.terminals.filter(t=>t.name==='PowerShell Extension');
    check(terminals.length === 1 && vscode.window.terminals.length === 1,'terminal count');
    const terminal = terminals[0];
    const pid = await bound(terminal.processId,'pid',4000);
    const options=terminal.creationOptions;
    check(Number.isSafeInteger(pid) && pid>0 && !terminal.exitStatus && options.isTransient &&
        path.relative(options.shellPath,details.exePath)==='' && options.name==='PowerShell Extension' &&
        fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'ownership');
    const stillHere = async()=>vscode.window.terminals.includes(terminal) && !terminal.exitStatus &&
        await terminal.processId===pid;
    async function send(text,enter){
        check(await stillHere(),'terminal replaced');
        terminal.sendText(text,enter);
    }
    const file = label => path.join(__dirname,label+'.marker');
    const statement = label => "[IO.File]::AppendAllText('"+file(label).replaceAll("'","''")+"',([string]$PID+',')); ";
    function count(label) {
        if (!fs.existsSync(file(label))) return 0;
        const values=fs.readFileSync(file(label),'utf8').split(',').filter(Boolean);
        check(values.every(value=>Number(value)===pid),'wrong pid');
        return values.length;
    }
    report('profile',{editor:vscode.version,version:config.version,ps:details.version,enabled,trigger,pid,mode:config.mode});
    step='initial command';
    await send(statement('ready'),true);
    check(await until(()=>count('ready')===1),'initial prompt');
    if(ppt) check(!ppt.isActive,'early activation');
    await pause(1200);
    const marker=file('answer').replaceAll("'","''");
    const answer=()=>fs.existsSync(file('answer')) ? fs.readFileSync(file('answer'),'utf8').trim() : '';
    const safeAnswer=()=>['released','bridge','other','clean','appended'].includes(answer())?answer():'unobserved';
    const write="[IO.File]::WriteAllText('"+marker+"',$kind)";
    // The answer text is never written to the output. Keep only a category.
    if(prompt) {
        step='prompt ready';
        const classify="$kind=if($entry -ceq '1'){ 'released' }elseif($entry -like 'Import-Module *PowerShellProTools.VSCode.psd1*'){ 'bridge' }else{ 'other' }";
        await send("& { "+statement('waiting')+"$entry=Read-Host 'Fixture'; "+classify+"; "+write+" }",true);
        check(await until(()=>count('waiting')===1),'missing prompt');
    } else {
        step='draft ready';
        // No trailing semicolon. A fixture-only command records whether any parameters arrived.
        await send("function Write-FixtureRecord { $kind=if($args.Count -eq 0){'clean'}else{'appended'}; "+write+" }; "+statement('waiting'),true);
        check(await until(()=>count('waiting')===1),'missing command');
        await pause(800);
        await send("Write-FixtureRecord ",false);
    }
    await pause(1200);
    check(!answer() && (!ppt || !ppt.isActive),'early action');
    step='language activation';
    const began=Date.now();
    const folder=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const opening=(async()=>{
        const doc=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
        await vscode.window.showTextDocument(doc);
        return doc.languageId==='powershell';
    })().catch(()=>false);
    if (ppt && !prompt) {
        await until(()=>!!answer() || ppt.isActive,45000);
        await pause(1200);
    }
    const early=!!answer() || await until(()=>!!answer(),ppt && !prompt ? 600 : 6500);
    const delay=Date.now()-began;
    if(!early) await send(prompt?'1':' ',true);
    check(await until(()=>!!answer(),8000),'no classification');
    const category=safeAnswer();
    check(category!=='unobserved','category');
    report('answer',{category,early,delay});
    check(await bound(opening,'open document',18000),'language');
    const activated=ppt?await until(()=>ppt.isActive,44000):false;
    const endpoint=await reverse(pid);
    step='prompt recovery';
    await send(statement('after'),true);
    check(await until(()=>count('after')===1),'final prompt');
    const samePid=await stillHere();
    report('result',{trigger,prompt,mode:config.mode,enabled,category,early,delay,activated,
        connected:endpoint==='ok',samePid,after:count('after')});
    check(samePid && count('after')===1,'lost terminal');
    check(!early && category===(prompt?'released':'clean'),'input submitted early or altered');
    if(ppt) check(activated && endpoint==='ok','missing reverse response');
    report('done');
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(()=>report('failure',{step})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
