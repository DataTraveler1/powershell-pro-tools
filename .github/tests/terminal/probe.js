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
    const enabled = vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt = vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version === '1.151.1' && ms?.packageJSON.version === config.version &&
        enabled===config.enabled && !!ppt===(trigger!=='baseline'),'fixture');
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
    let service, previous;
    if (config.mode==='observed') {
        step='initial connection';
        const product=await bound(ppt.activate(),'product',80000);
        service=product.fixtureService();
        previous=service.transport;
        check(service.status===2 && service.processId===pid && !!previous.runspace && await reverse(pid)==='ok','preflight');
    } else if(ppt) check(!ppt.isActive,'early activation');
    await pause(1200);
    step='control';
    // Prove a line sent without Enter remains editable and runs once on explicit submission.
    await send(statement('control'),false);
    await pause(1400);
    check(count('control')===0,'premature control');
    await send(' ',true);
    check(await until(()=>count('control')===1),'control missing');
    await pause(750);
    step='draft';
    await send(statement('draft'),false);
    await pause(1400);
    check(count('draft')===0 && count('control')===1,'unexpected early execution');
    if (trigger==='startup') check(!ppt.isActive,'early activation');
    const began=Date.now();
    let firstSeen;
    const timer=setInterval(()=>{if(firstSeen===undefined && fs.existsSync(file('draft'))) firstSeen=Date.now()-began;},30);
    step='transition';
    let confirmed=false,changed=false,sameRunspace=false;
    try {
        if (trigger==='startup') {
            await bound(ppt.activate(),'product',80000);
            confirmed=await reverse(pid)==='ok';
        } else if (trigger==='check') {
            await bound(service.Reconnect(),'check',15000);
            confirmed=service.status===2 && service.transport===previous && await reverse(pid)==='ok';
        } else if (trigger==='restore') {
            previous.logger.destroy();
            await until(()=>service.transport!==previous && (service.status===1 || service.status===2),47000);
            changed=service.transport!==previous;
            sameRunspace=service.transport?.runspace===previous.runspace;
            confirmed=changed && sameRunspace && service.status===2 && service.processId===pid && await reverse(pid)==='ok';
        } else {
            await pause(4500);
            confirmed=await stillHere();
        }
        await pause(1200);
    } finally {clearInterval(timer);}
    const beforeEnter = count('draft');
    report('observation',{confirmed,changed,sameRunspace,beforeEnter,firstSeen,elapsed:Date.now()-began});
    step='final command';
    await send(' ',true);
    await pause(750);
    await send(statement('after'),true);
    check(await until(()=>count('after')===1),'final prompt');
    await pause(400);
    const afterEnter=count('draft');
    const classification = beforeEnter>0 ? 'submitted-without-enter' : afterEnter===1 ? 'preserved' : 'lost-or-duplicated';
    report('result',{trigger,mode:config.mode,enabled,classification,beforeEnter,afterEnter,confirmed,changed,sameRunspace,
        firstSeen,control:count('control'),after:count('after'),samePid:await stillHere()});
    check(confirmed && await stillHere() && count('control')===1 && count('after')===1,'invalid transition');
    if (trigger==='baseline') check(classification==='preserved','control did not preserve');
    report('done');
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(()=>report('failure',{step})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
