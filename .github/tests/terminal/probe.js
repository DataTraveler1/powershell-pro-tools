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
    const folder=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const input = 'function Get-Fixture { param([string]$Name) "live-marker:$Name" }';
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,pid});
    for(const name of ['form','tool']) {
        step='open '+name;
        const file=path.join(folder,name+'.ps1');
        fs.writeFileSync(file,input,{flag:'wx'});
        const doc=await vscode.workspace.openTextDocument(vscode.Uri.file(file));
        await vscode.window.showTextDocument(doc);
        await bound(ppt.activate(),'load',65000);
        check(await stillHere() && await reverse(pid)==='ok' && vscode.window.activeTextEditor.document===doc,'session identity');
        step='generate '+name;
        const stem=file.slice(0,-4)+'.form';
        const files=[stem+'.ps1',stem+'.designer.ps1'];
        if (name==='tool') files.push(stem+'.exe');
        check(!files.some(f=>fs.existsSync(f)),'outputs must be new');
        const began=Date.now();
        let ended=false,failed=false;
        const action=name==='form'?'powershell.generateWinForm':'powershell.generateTool';
        // Generate Tool waits for a Launch notification. Never choose that action.
        vscode.commands.executeCommand(action).then(()=>ended=true,()=>failed=true);
        const installed=()=>files.every(f=>fs.existsSync(f) && fs.statSync(f).size>0);
        check(await until(()=>failed || ended || installed(),240000) && !failed && installed(),'missing output');
        await pause(650);
        check(fs.readFileSync(file,'utf8')===input,'source changed');
        const logic=fs.readFileSync(files[0],'utf8');
        check(logic.includes(file) && logic.includes('Get-Fixture') && logic.includes(path.basename(files[1])) && !logic.includes('.form-'),'staged path');
        check(fs.readFileSync(files[1],'utf8').includes('InitializeComponent'),'designer');
        if(name==='tool') check(fs.readFileSync(files[2]).subarray(0,2).toString()==='MZ','missing executable');
        check(!fs.readdirSync(folder).some(n=>n.startsWith('.form-')),'staging retained');
        check(await stillHere() && await reverse(pid)==='ok','disconnected');
        report('generated',{name,bytes:files.map(f=>fs.statSync(f).size),elapsed:Date.now()-began,sourceUnchanged:true,connected:true});
    }
    report('result',{connected:true,forms:2,executables:1});
    report('done');
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:e.message.slice(0,80)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
