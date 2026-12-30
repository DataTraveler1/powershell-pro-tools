// Test extension for disposable Windows runner profiles. Only synthetic, unsubmitted comment markers are observed.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const execFile = require("node:util").promisify(require("node:child_process").execFile);
const phase='identity';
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
    const a=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
    await vscode.window.showTextDocument(a,{preview:false});
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    check(ppt.packageJSON.version==='2026.2.1' && process.env.PPT08_PROFILE,'package and fixture identity');
    const ordinaryName='PPT08 Ordinary';
    const mainName='PowerShell Extension';
    const read = async (pid, name) => {
        const args=['-NoLogo','-NoProfile','-NonInteractive','-File',path.join(__dirname,'Fixture.ps1'),
            '-TargetProcess',String(pid)];
        if (name) args.push('-Action','by-name','-TerminalName',name);
        try {
            const {stdout}=await execFile(details.exePath,args,{timeout:16000,windowsHide:true});
            const data=JSON.parse(stdout.trim());
            check(data.pid===pid,'fixture pid');
            return data;
        } catch (e) {
            const category=String(e.stderr||'').match(/Runner scope|Unexpected process|Fixture process changed|Unexpected synthetic terminal name|Bridge mismatch|Unexpected cmdlet|Unrecognized buffer|Unexpected observer response|Access is denied|timed out|GetBufferState|Cannot bind|cannot be loaded|not recognized/i);
            throw new Error('Fixture '+(name?'cmdlet':'sample')+' '+String(category?.[0]||e.code||'response invalid'));
        }
    };
    let ordinary, ordinaryPid;
    async function getMain(previous) {
        step='identify console';
        let terminal,pid;
        check(await until(async()=>{
            const candidates=vscode.window.terminals.filter(t=>t!==ordinary && !t.exitStatus);
            if(candidates.length!==1 || candidates[0]===previous?.terminal) return false;
            terminal=candidates[0];
            pid=await bound(terminal.processId,'terminal id',5000);
            return Number.isSafeInteger(pid) && pid>0 && pid!==previous?.pid &&
                await reverse(pid)==='ok';
        },65000),'replacement not available');
        const opts=terminal.creationOptions;
        check(opts.isTransient && path.relative(opts.shellPath,details.exePath)==='' &&
            opts.name===mainName && terminal.name===mainName &&
            fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'ownership');
        return {terminal,pid};
    }
    async function verify(main) {
        const list=vscode.window.terminals;
        check(list.length===2 && list.includes(main.terminal) && list.includes(ordinary) &&
            !main.terminal.exitStatus && !ordinary.exitStatus && main.terminal.name===mainName &&
            ordinary.name===ordinaryName && await main.terminal.processId===main.pid &&
            await ordinary.processId===ordinaryPid && await reverse(main.pid)==='ok','unexpected terminal change');
    }
    async function references(main) {
        await verify(main);
        const raw=await reverse(main.pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
        check(raw?.success && raw.result?.items?.length===2,'terminal list');
        const result={};
        for (const entry of raw.result.items) {
            check(entry.kind==='handle' && Number.isInteger(entry.handle) && entry.handleScope,'handle');
            const target={handle:entry.handle,handleScope:entry.handleScope};
            const property=async member=>{
                const reply=await reverse(main.pid,{protocol:'vscode-api',id:member,operation:'get',target,member});
                check(reply?.success,'read '+member);
                return reply.result.value;
            };
            const name=await property('name');
            const pid=await property('processId');
            check(name===mainName ? pid===main.pid : name===ordinaryName && pid===ordinaryPid,'handle identity');
            result[name===mainName?'main':'ordinary']={name,pid,target};
        }
        check(result.main && result.ordinary,'distinct handles');
        return result;
    }
    let samples=0, priorStart;
    async function sample(main,label,primary,other) {
        step='sample '+label;
        await verify(main);
        await pause(700);
        const [left,right]=await Promise.all([read(main.pid),read(ordinaryPid)]);
        report('sample',{label,left,right,extensionHost:process.pid});
        check(left.count===1 && right.count===1,'PSReadLine presence');
        check(left.markers===primary && right.markers===other &&
            left.cursor===primary.length && right.cursor===other.length,'unexpected marker or caret');
        check(!priorStart || priorStart===right.started,'ordinary process changed');
        priorStart=right.started;
        samples++;
    }
    async function generated(main,ref,marker,stale) {
        step='generated '+marker;
        await verify(main);
        check(/^#PPT08[A-G]$/.test(marker),'marker format');
        const response=await reverse(main.pid,{protocol:'vscode-api',id:'send',operation:'invoke',
            target:ref.target,member:'sendText',arguments:[{kind:'primitive',value:marker},{kind:'primitive',value:false}]});
        const rejected=response?.success===false && response.error?.includes('Stale VS Code API object handle');
        report('generated',{marker,stale,ack:response?.success===true,rejected,handle:ref.target.handle});
        check(stale?rejected:response?.success===true,'generated handle outcome');
    }
    const old=await getMain();
    ordinary=vscode.window.createTerminal({name:ordinaryName,shellPath:details.exePath,shellArgs:['-NoLogo','-NoProfile']});
    ordinary.show(true);
    ordinaryPid=await bound(ordinary.processId,'ordinary pid',15000);
    check(Number.isSafeInteger(ordinaryPid) && ordinaryPid>0 && ordinaryPid!==old.pid,'ordinary identity');
    await pause(3000);
    const saved=await references(old);
    await sample(old,'before','', '');
    await generated(old,saved.ordinary,'#PPT08A',false);
    await sample(old,'ordinary control','','#PPT08A');
    step='restart';
    await bound(vscode.commands.executeCommand('PowerShell.RestartSession'),'restart',65000);
    await bound(api.waitUntilStarted(id),'session readiness',50000);
    const current=await getMain(old);
    await pause(2300);
    const fresh=await references(current);
    check(saved.main.target.handleScope!==fresh.main.target.handleScope &&
        saved.ordinary.target.handleScope!==fresh.ordinary.target.handleScope,'unchanged scope');
    report('restart',{previous:old.pid,current:current.pid,ordinary:ordinaryPid,
        sameName:saved.main.name===fresh.main.name,newScope:true,
        oldHandles:[saved.main.target.handle,saved.ordinary.target.handle],
        freshHandles:[fresh.main.target.handle,fresh.ordinary.target.handle]});
    await sample(current,'replacement','','#PPT08A');
    await generated(current,saved.main,'#PPT08B',true);
    await sample(current,'old managed handle','','#PPT08A');
    await generated(current,saved.ordinary,'#PPT08C',true);
    await sample(current,'old ordinary handle','','#PPT08A');
    // The legacy API takes the saved name, not a retained process or object.
    for (const role of ['main','ordinary']) {
        step='explicit name '+role;
        await verify(current);
        const response=await read(current.pid,saved[role].name);
        check(response.invoked,'legacy invocation');
        report('legacy',{role,oldPid:saved[role].pid,currentPid:fresh[role].pid});
        await sample(current,'saved name '+role,'#PPT08D',role==='main'?'#PPT08A':'#PPT08A#PPT08E');
    }
    await generated(current,fresh.main,'#PPT08F',false);
    await sample(current,'fresh managed handle','#PPT08D#PPT08F','#PPT08A#PPT08E');
    await generated(current,fresh.ordinary,'#PPT08G',false);
    await sample(current,'fresh ordinary handle','#PPT08D#PPT08F','#PPT08A#PPT08E#PPT08G');
    await pause(6000);
    await sample(current,'quiet recheck','#PPT08D#PPT08F','#PPT08A#PPT08E#PPT08G');
    report('done',{samples,settings:enabled,main:current.pid,ordinary:ordinaryPid,extensionHost:process.pid});
}
exports.activate=context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
        process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message??e).slice(0,110)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
