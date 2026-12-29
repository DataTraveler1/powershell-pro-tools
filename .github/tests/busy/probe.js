// Disposable runner-only terminal experiment. No terminal output or input is retained.
const vscode = require('vscode');
const fs = require('node:fs');
const net = require('node:net');
const path = require('node:path');
const {setTimeout:pause} = require('node:timers/promises');
const cfg = require('./case.json');
const {resolvePowerShellSession, isCurrentPowerShellSession} = require('./resolver');
const base = Date.now();
const file = name => path.join(cfg.signals,name);
const quote = text => "'" + text.replaceAll("'","''") + "'";
const stamp = '[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()';
const cold = cfg.timing==='cold';
const receive = cfg.timing==='receive';
const idle = cfg.mode==='idle';
const expired = cfg.mode==='expired';
const prompt = expired || cfg.mode==='prompt';
let step='preflight';
function report(event,data={}) {
    fs.appendFileSync(cfg.report,JSON.stringify({event,ms:Date.now()-base,...data})+'\n');
}
function check(value,reason) {
    if (!value) {step=reason; throw Error('Observation stopped');}
}
async function bounded(task,limit) {
    let timer;
    try {
        return await Promise.race([task,new Promise((_,reject)=>{
            timer=setTimeout(()=>reject(Error('Deadline')),limit);
        })]);
    } finally {clearTimeout(timer);}
}
async function waitFor(test,limit) {
    const until=Date.now()+limit;
    do {
        if (test()) return true;
        await pause(60);
    } while(Date.now()<until);
    return !!test();
}
function record(name) {
    try {
        const value=fs.readFileSync(file(name),'utf8');
        return value.match(/^\d+\|\d+\|[a-z-]+\|[01]\|[01]$/) ? value.split('|') : undefined;
    } catch {return undefined;}
}
function tag(name,kind) {
    return '[IO.File]::WriteAllText('+quote(file(name))+',"$PID|$(' + stamp + ')|' + kind +
        '|$([int][bool](Get-Module PowerShellProTools.VSCode))|$([int][bool](Get-Module PowerShellProTools))")';
}
const sentinel='[IO.File]::AppendAllText('+quote(file('proof'))+',"$PID|$(' + stamp + ')"+[Environment]::NewLine)';
const release='[void]0';
function workload(job) {
    const read=[
        "$answer=Read-Host 'Fixture'",
        "$category=if ($answer -ceq "+quote(sentinel)+") {'sentinel'} elseif ($answer -ceq "+quote(release)+") {'release'} "+
        (receive?"elseif ($answer -ceq "+quote('Receive-Job -Id '+job.Id)+") {'receive'} ":"")+
        "elseif ($answer -like 'Import-Module *PowerShellProTools.VSCode.psd1*') {'bridge'} "+
        "elseif ($answer -like 'Import-Module *PowerShellProTools.psd1*') {'tools'} "+
        "elseif ($answer -like 'Start-PoshToolsServer *') {'server'} "+
        "elseif ($answer -like '*AppendAllText*') {'partial'} elseif (!$answer) {'empty'} else {'other'}"
    ].join('; ');
    const body=prompt ? read : "Start-Sleep -Seconds 7; $category='slept'";
    return '& { '+tag('start','started')+'; '+body+'; '+tag('finish','$category')+' }';
}
function reverse(pid) {
    return new Promise(resolve=>{
        const socket=net.connect('\\\\.\\pipe\\PPTPipeCode'+pid);
        let text='';
        const finish=state=>{ clearTimeout(timer); socket.destroy(); resolve(state); };
        const timer=setTimeout(()=>finish('deadline'),4000);
        socket.on('error',e=>finish(e.code==='ENOENT'?'absent':'error'));
        socket.on('connect',()=>socket.write(JSON.stringify({
            protocol:'vscode-api',id:'version',operation:'get',member:'version'
        })+'!PS'));
        socket.setEncoding('utf8');
        socket.on('data',chunk=>text+=chunk);
        socket.on('end',()=>{
            try {
                const value=JSON.parse(text);
                finish(value.id==='version' && value.success && value.result.value===vscode.version?'ok':'invalid');
            } catch { finish('invalid'); }
        });
    });
}
async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const persistence=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    check(persistence && vscode.version===cfg.editor && ms?.packageJSON.version===cfg.version && ppt && !ppt.isActive,'profile');
    check(fs.readdirSync(cfg.signals).length===0,'fresh');
    step='Microsoft readiness';
    const api=await bounded(ms.activate(),35000);
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bounded(api.waitUntilStarted(id),22000);
    const details=await bounded(api.getPowerShellVersionDetails(id),5000);
    const identity=await bounded(resolvePowerShellSession(ms,id,false),7000);
    check(identity && identity.pid>0,'pairing');
    const {terminal,pid}=identity;
    function requireTarget() {
        check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===terminal &&
            isCurrentPowerShellSession(identity) && !vscode.debug.activeDebugSession,'changed-target');
    }
    function send(text) {requireTarget(); terminal.sendText(text,true);}
    const literal=ppt.extensionPath.includes("[a] fixture's PPT");
    check(literal===(cfg.mode==='history-draft'),'installation path');
    report('ready',{version:cfg.version,editor:cfg.editor,runtime:details.version,pid,mode:cfg.mode,timing:cfg.timing,attempt:cfg.attempt,persistence,literal});
    step='preflight marker';
    send(tag('check','initial'));
    check(await waitFor(()=>record('check'),9000) && Number(record('check')[0])===pid,'preflight-pid');
    check(!ppt.isActive && record('check')[3]==='0' && record('check')[4]==='0','premature-activation');
    async function activate() {
        requireTarget();
        check(!ppt.isActive,'premature-activation');
        fs.writeFileSync(path.join(ppt.extensionPath,'verified.pid'),String(pid),{flag:'wx'});
        const active=await bounded(ppt.activate(),65000);
        if(active.problem) report('diagnostic',{error:active.problem.split('\n').filter(x=>!x.includes('PPT_BOOTSTRAP')).map(x=>x.trim()).join(' ').slice(0,450)});
        return active;
    }
    let service,activation,selection,job,delivery;
    if (!cold) {
        step='connected activation';
        service=await activate();
        check(service?.processId===pid && service.session.terminal===terminal,'initial connection');
        send(tag('connected','connected'));
        check(await waitFor(()=>record('connected'),8000) && Number(record('connected')[0])===pid,'connected-pid');
    }
    if(cfg.mode.startsWith('history-')){
        const draft=cfg.mode==='history-draft';
        if(draft) {
            requireTarget();
            terminal.sendText(tag('draft','draft')+'; ',false);
            await pause(1100);
            check(!record('draft'),'existing draft');
        }
        step='history insertion';
        const ok=await bounded(Promise.resolve(vscode.commands.executeCommand('historyView.insert',{history:sentinel})).then(()=>true,()=>false),12500);
        await pause(1300);
        const early=!!record('draft')||fs.existsSync(file('proof'));
        send(' ');
        await pause(1400);
        send(tag('barrier','idle'));
        check(await waitFor(()=>record('barrier'),9000),'history barrier');
        const proof=fs.existsSync(file('proof'))?fs.readFileSync(file('proof'),'utf8').trim().split(/\r?\n/):[];
        const reverseState=await reverse(pid);
        report('history',{ok,early,reverseState,draft,draftExecuted:!!record('draft'),proof:proof.length});
        check(!early && ok===!draft && !!record('draft')===draft && proof.length===(draft?0:1) &&
              proof.every(v=>Number(v.split('|')[0])===pid) && reverseState==='ok','history preservation');
        report('result',{pid,outcome:draft?'retained':'inserted',mode:cfg.mode});
        return;
    }
    async function getJob() {
        const jobs=await bounded(service.GetJobs(),8000);
        check(jobs?.length===1 && jobs[0].Name==='BusyFixture' && jobs[0].State==='Completed' &&
            Number.isSafeInteger(jobs[0].Id) && jobs[0].Id>0 && typeof jobs[0].HasMoreData==='boolean','job identity');
        return jobs[0];
    }
    if (receive) {
        step='prepare job';
        send('Start-ThreadJob -Name BusyFixture -ScriptBlock { $true } | Wait-Job -Timeout 6 | Out-Null; '+tag('job','prepared'));
        check(await waitFor(()=>record('job'),10000) && Number(record('job')[0])===pid,'job-pid');
        job=await getJob();
        check(job.HasMoreData,'job data');
        report('job',{pending:true});
    }
    let starts=0,ends=0;
    context.subscriptions.push(
        vscode.window.onDidStartTerminalShellExecution(e=>{if(e.terminal===terminal) starts++;}),
        vscode.window.onDidEndTerminalShellExecution(e=>{if(e.terminal===terminal) ends++;})
    );
    if (!idle) {
        step='begin workload';
        const script=workload(job);
        if (cfg.mode==='selection') {
            // Plain text avoids activating the candidate on a PowerShell document.
            const document=await vscode.workspace.openTextDocument({language:'plaintext',content:script});
            const editor=await vscode.window.showTextDocument(document);
            editor.selection=new vscode.Selection(document.lineAt(0).range.start,document.lineAt(0).range.end);
            check(vscode.window.activeTextEditor===editor && vscode.window.activeTerminal===terminal,'selection-target');
            requireTarget();
            selection=Promise.resolve(vscode.commands.executeCommand('PowerShell.RunSelection')).then(()=>true,()=>false);
        } else { send(script); }
        check(await waitFor(()=>record('start'),11000) && Number(record('start')[0])===pid,'workload-pid');
        await pause(650);
        check(!record('finish'),'not busy');
        report('busy',{pid,starts,ends,integration:!!terminal.shellIntegration});
    }
    step='dispatch';
    requireTarget();
    const requested=Date.now();
    const firstIndex=cold?0:service.events.length;
    if (cold) activation=activate();
    else {
        check(service.processId===pid && service.session.terminal===terminal,'connected target');
        delivery=Promise.resolve(vscode.commands.executeCommand('jobView.receive',{job})).then(()=>true,()=>false);
    }
    let released=false;
    if (prompt && !await waitFor(()=>record('finish'),expired?12500:6500)) {
        // Resolve a still-pending prompt with harmless input to separate delayed dispatch from consumption.
        released=true;
        send(release);
        report('released');
    }
    if (!idle) check(await waitFor(()=>record('finish'),13000),'workload deadline');
    if (selection) check(await bounded(selection,6000),'selection outcome');
    if (delivery) check(await bounded(delivery,10000)===!expired,'delivery');
    if (cold) {
        step='cold activation';
        service=await activation;
    }
    requireTarget();
    check(!!service && Array.isArray(service.events),'observer');
    const start=record('start'), finish=record('finish');
    const begin=start && Number(start[1]), end=finish && Number(finish[1]);
    if (!idle) {
        check(Number(finish[0])===pid && begin<=requested && requested<=end,'workload timing');
        report('completed',{kind:finish[2],elapsed:end-begin,starts,ends,bridge:finish[3]==='1',tools:finish[4]==='1'});
    }
    const sends=service.events.slice(firstIndex);
    check(sends.length>0 && sends.every(e=>e.pid===pid),'dispatch target');
    const during=sends.filter(e=>!idle && e.at>=begin && e.at<end).length;
    report('sends',{categories:sends.map(e=>e.kind),at:sends.map(e=>e.at-requested),during});
    step='postcondition';
    await pause(800);
    send(tag('barrier','idle'));
    check(await waitFor(()=>record('barrier'),9000) && Number(record('barrier')[0])===pid,'barrier-pid');
    await pause(550);
    const barrier=record('barrier');
    const proof=fs.existsSync(file('proof'))?fs.readFileSync(file('proof'),'utf8').trim().split(/\r?\n/):[];
    check(proof.every(item=>/^\d+\|\d+$/.test(item)&&Number(item.split('|')[0])===pid),'sentinel-pid');
    const delivered=proof.length?Number(proof[0].split('|')[1]):undefined;
    const connected=service.status===2 && service.processId===pid;
    let worker=false;
    if (connected) {
        const reply=await bounded(service.invokeMethod('ExecutePowerShell',['$PID'],false),7500);
        worker=!reply.Error && Number(reply.Data)===pid;
    }
    const reverseState=await reverse(pid);
    requireTarget();
    check(connected && worker && reverseState==='ok','unhealthy services');
    check(barrier[3]==='1' && barrier[4]==='1','module imports');
    if(prompt) check(released && finish[2]==='release','prompt consumed');
    if (receive) {
        const final=await getJob();
        check(final.HasMoreData===expired,'unexpected job receipt');
        check(final.Id===job.Id && sends.length===1 && sends[0].kind==='command','job target');
        if (idle) check(connected && worker && reverseState==='ok' && !final.HasMoreData,'idle control');
        report('result',{pid,outcome:expired?'expired':idle?'idle':'received',
            connected,worker,reverseState,pending:final.HasMoreData,released,answer:finish?.[2],during,
            dispatchDelay:sends[0].at-requested});
        return;
    }
    const consumed=finish && ['bridge','tools','server','sentinel','partial'].includes(finish[2]);
    const outcome=consumed?'consumed':cold?
        (!connected?'unconfirmed':idle?'idle':during?'scheduled':'deferred'):
        (!proof.length?'not-observed':idle?'idle':delivered<end?'interleaved':'delayed');
    if (idle) check(connected && worker && reverseState==='ok' && (cold||proof.length===1),'idle control');
    report('result',{pid,outcome,connected,worker,reverseState,bridge:barrier[3]==='1',tools:barrier[4]==='1',
        released,executions:proof.length,executionDelay:delivered===undefined?undefined:delivered-requested,
        afterBusy:delivered===undefined||idle?undefined:delivered-end,answer:finish?.[2],during,
        dispatchDelay:sends[0].at-requested});
}
exports.activate=context=>{
    if (process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(()=>report('failure',{step})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
