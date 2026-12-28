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
function kind(t) {
    if (t.name === 'PowerShell Extension') return 'main';
    if (t.name === 'PPT-control') return 'control';
    if (t.name === 'PPT-sink') return 'sink';
    if (t.name === 'PowerShell Extension (control)') return 'prefix';
    return t.name.startsWith('PowerShell Extension') ? 'other-prefix' : 'other';
}
async function bound(task, name, limit = 35000) {
    let timer;
    try {
        return await Promise.race([task, new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('Deadline: ' + name)), limit);
        })]);
    } finally { clearTimeout(timer); }
}
async function snapshot() {
    return Promise.all(vscode.window.terminals.map(async t => ({
        kind: kind(t), pid: await bound(t.processId, 'PID', 3000).catch(() => null),
        transient: t.creationOptions.isTransient ?? null, hidden: t.creationOptions.hideFromUser ?? null
    })));
}
async function mainPid(event) {
    const terminals = await snapshot();
    report(event, { terminals });
    const matches = terminals.filter(t => t.kind === 'main');
    if (matches.length !== 1 || !matches[0].pid) throw new Error('Ambiguous Microsoft terminal');
    return matches[0].pid;
}
// Same reverse request as the single-terminal Node fixture, sent to the live editor.
function reverse(pid, token, send) {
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
        socket.on('connect', () => socket.write(JSON.stringify(send ? {
            type:'vscode.Terminal.sendText',args:{name:send,text:'# fixture',addNewLine:false}
        } : token ? {
            protocol:'vscode-api', id:'ack', operation:'invoke', target:{path:['commands']},
            member:'executeCommand', arguments:[{kind:'primitive',value:'fixture.ack'}, {kind:'primitive',value:token}]
        } : {
            protocol: 'vscode-api', id: 'version', operation: 'get', member: 'version'
        }) + '!PS'));
        socket.setEncoding('utf8');
        socket.on('data', chunk => { text += chunk; });
        socket.on('end', () => {
            try {
                const reply = JSON.parse(text);
                if (send) return finish(text === '{}' ? 'ok' : 'invalid');
                if (token) return finish(reply.id === 'ack' && reply.success && reply.result.value === true ? 'ok' : 'invalid');
                finish(reply.id === 'version' && reply.success && reply.result.value === vscode.version ? 'ok' : 'invalid');
            } catch { finish('invalid'); }
        });
    });
}
// Observe only structural properties exposed to a peer extension. No raw options leave this function.
let previousSession;
async function observeOptions(api, ms, version, moment) {
    const storage = api.getStorageUri().fsPath;
    const lower = value => path.resolve(value).toLowerCase();
    for (const t of vscode.window.terminals) {
        const options = t.creationOptions;
        const raw = options.shellArgs;
        const args = Array.isArray(raw) ? raw.join(' ') : typeof raw === 'string' ? raw : '';
        const module = /Import-Module\s+'((?:[^']|'')+)'/i.exec(args)?.[1]?.replace(/''/g,"'");
        const session = /-SessionDetailsPath\s+'((?:[^']|'')+)'/i.exec(args)?.[1]?.replace(/''/g,"'");
        const log = /-LogPath\s+'((?:[^']|'')+)'/i.exec(args)?.[1]?.replace(/''/g,"'");
        const logRoot = api.getLogUri?.()?.fsPath;
        const pid = await bound(t.processId, 'terminal PID', 2500).catch(()=>null);
        const marker = logRoot && pid && path.join(logRoot,'StartEditorServices-' + pid + '.log');
        const logPidMarker = !!marker && !!fs.lstatSync(marker,{throwIfNoEntry:false})?.isFile();
        const inStorage = !!session && lower(path.dirname(session)) === lower(path.join(storage,'sessions'));
        const file = inStorage && /^PSES-VSCode-\d+-\d{6}\.json$/i.test(path.basename(session));
        const currentEditor = file && path.basename(session).startsWith('PSES-VSCode-' + process.env.VSCODE_PID + '-');
        const entry = {
            moment, kind:kind(t), transient:options.isTransient === true, shell:!!options.shellPath,
            log:!!log, logApi:!!logRoot, logPidMarker,
            logExact:!!log && !!logRoot && lower(log) === lower(logRoot),
            logParentMatch:!!log && !!logRoot && lower(path.dirname(log)) === lower(logRoot),
            exeApi:typeof version.exePath === 'string',
            shellExact:!!options.shellPath && typeof version.exePath === 'string' && lower(options.shellPath) === lower(version.exePath),
            absolute:!!options.shellPath && path.isAbsolute(options.shellPath),
            powerShell:!!options.shellPath && /^(pwsh|powershell)(\.exe)?$/i.test(path.basename(options.shellPath)),
            array:Array.isArray(raw), text:typeof raw === 'string', command:/\s-Command /i.test(args),
            startEditorServices:/;\s*Start-EditorServices\s/i.test(args),
            module:!!module && lower(module).startsWith(lower(ms.extensionPath) + path.sep),
            moduleExact:!!module && lower(module) === lower(path.join(ms.extensionPath,'modules','PowerShellEditorServices','PowerShellEditorServices.psd1')),
            details:!!session, inStorage, file, currentEditor, exists:file && !!fs.lstatSync(session,{throwIfNoEntry:false})?.isFile(),
            debugOnly:/-DebugServiceOnly\b/i.test(args), debugSession:!!vscode.debug.activeDebugSession,
            distinct:!!previousSession && file && previousSession !== session
        };
        if (kind(t) === 'main' && file) previousSession = session;
        report('options',entry);
    }
}
async function verifyResolver(ms, id, pid, moment) {
    const {resolvePowerShellSession,isCurrentPowerShellSession} = require('./resolver.js');
    const resolved = await bound(resolvePowerShellSession(ms,id,false), 'pairing', 12000);
    const same = !!resolved && resolved.pid === pid && await resolved.terminal.processId === pid;
    const current = isCurrentPowerShellSession(resolved);
    report('resolver', {moment,same,current});
    return same && current;
}
async function checkDebugger(api, ms, id, pid, temporary, ppt) {
    const [folder] = vscode.workspace.workspaceFolders;
    const details=await api.getPowerShellVersionDetails(id);
    const file = path.join(folder.uri.fsPath, 'debug.id');
    if (fs.existsSync(file)) fs.unlinkSync(file);
    const label = temporary ? 'temporary' : 'main';
    let session;
    const opened = vscode.debug.onDidStartDebugSession(value => { if (value.type === 'PowerShell') session = value; });
    let finished = false;
    const closed = vscode.debug.onDidTerminateDebugSession(value => { if (session && value.id === session.id) finished = true; });
    try {
        const launched = await bound(vscode.debug.startDebugging(folder, {
            name:'PowerShell identity smoke', type:'PowerShell', request:'launch',
            script:path.join(folder.uri.fsPath,'debug.ps1'), cwd:folder.uri.fsPath,
            createTemporaryIntegratedConsole:temporary, temporaryConsoleWindowActionOnDebugEnd:'close'
        }), 'debugger launch', 25000);
        report('debug-start', {temporary,launched});
        for (let attempt=0;attempt<160 && !fs.existsSync(file);attempt++) await pause(125);
        const observed = fs.existsSync(file) ? Number(fs.readFileSync(file,'utf8')) : 0;
        const terms = await snapshot();
        const found = !!observed && terms.some(t=>t.pid === observed);
        const active = vscode.debug.activeDebugSession;
        const matched = !!session && session.id === active?.id;
        const exposesPid = !!Number(active?.configuration?.processId);
        report('debug-role',{temporary,found,matched,exposesPid,main:observed === pid});
        await observeOptions(api, ms, details, label);
        const selected = ppt ? session(ppt).session?.pid === pid && session(ppt).status === 2 : await verifyResolver(ms,id,pid,label);
        if (ppt) {
            let blocked=false;
            try { session(ppt).SendTerminalCommand('# fixture'); }
            catch (error) { blocked=/debug/i.test(error.message); }
            report('debug-input',{temporary,blocked});
            check(blocked,'input blocked while debugging');
            await checkReverse(pid);
        }
        for (let attempt=0;attempt<160 && !finished;attempt++) await pause(125);
        report('debug-end',{temporary,finished,selected});
        return found && (observed === pid) !== temporary && selected && finished;
    } finally { opened.dispose(); closed.dispose(); }
}
async function checkDuplicate(ms, id, pid) {
    const output = new vscode.EventEmitter();
    let inputs = 0;
    const sink = vscode.window.createTerminal({
        name: 'PowerShell Extension',
        pty: {onDidWrite:output.event,open(){},close(){},handleInput(){inputs++;}}
    });
    sink.show(true);
    await pause(750);
    const duplicate = vscode.window.terminals.filter(t=>t.name === 'PowerShell Extension').length === 2;
    const selected = await verifyResolver(ms,id,pid,'duplicate');
    report('duplicate',{duplicate,selected,inputs});
    sink.dispose();
    output.dispose();
    return duplicate && selected && !inputs;
}
function check(condition, message) {
    if (!condition) {
        report('violation',{check:message});
        throw new Error('Fixture assertion');
    }
}
async function until(test, label, limit=30000) {
    const started=Date.now();
    do {
        if (await test()) return;
        await pause(125);
    } while (Date.now()-started < limit);
    throw new Error('Deadline: ' + label);
}
let expectedToken;
let deliveries=0;
function registerProof(context) {
    context.subscriptions.push(vscode.commands.registerCommand('fixture.ack', token => {
        deliveries++;
        return !!expectedToken && token === expectedToken;
    }));
}
async function checkReverse(pid) {
    const before=deliveries;
    expectedToken=require('node:crypto').randomUUID();
    try {
        const result=await reverse(pid,expectedToken);
        check(result === 'ok' && deliveries === before+1,'single local reverse delivery');
    } finally { expectedToken=undefined; }
}
function session(ppt) { return ppt.exports?.fixtureService?.(); }
async function checkIndex(service) {
    const dir=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const seed=path.join(dir,'seed.ps1');
    const contains=async (file, name)=>{
        const defs=await bound(service.GetFunctionDefinitions(file,dir),'workspace query',6500);
        return !!defs?.some(item=>item.Name === name);
    };
    await until(()=>contains(seed,'Get-PairMarker'),'seed registration',12000);
    const count=service.countAnalyzeWorkspaceFiles || 0;
    const file=path.join(dir,'marker-' + require('node:crypto').randomUUID() + '.ps1');
    const edit=new vscode.WorkspaceEdit();
    edit.createFile(vscode.Uri.file(file),{contents:Buffer.from('function Get-MarkerItem {}')});
    check(await vscode.workspace.applyEdit(edit),'workspace file creation');
    await until(()=>contains(file,'Get-MarkerItem'),'index refresh',12000);
    await pause(250);
    check(service.countAnalyzeWorkspaceFiles === count+1,'single analysis dispatch');
}
async function confirm(ppt,pid,stage,generation,prior) {
    const observed=config.mode === 'observed';
    const service=session(ppt);
    check(!observed || !!service,'service exposed');
    const started=Date.now();
    // Passively observe the session before any forward request could trigger reconnection.
    try {
        if (observed) {
            await until(()=>{
                if (service.status === 1) throw new Error('Failed startup');
                return service.status === 2 && service.session?.pid === pid;
            },'automatic recovery',45000);
        } else {
            await until(async()=>await reverse(pid) === 'ok','original bundle listener',45000);
        }
    } catch (error) {
        report('not-ready',{stage,status:service?.status,paired:service?.session?.pid === pid,last:service?.probeLast,
            runspace:!!service?.transport?.runspace,workspaceAdds:service?.countAddWorkspaceFolder || 0});
        throw error;
    }
    const elapsed=Date.now()-started;
    const oldStatus=prior ? await reverse(prior.pid) : undefined;
    if (prior) check(oldStatus === 'ENOENT','retired reverse endpoint');
    check(await reverse(pid) === 'ok','live reverse endpoint');
    await checkReverse(pid);
    if (observed) {
        const name=service.pipeName;
        const transport=service.transport;
        const runspace=transport?.runspace;
        check(!!name && !!runspace,'authenticated transport');
        if (prior) check(prior.name !== name && prior.transport !== transport && prior.transport.runspace !== runspace,'new connection lifetime');
        const response=await bound(service.invokeMethod('ExecutePowerShell',['$PID'],false),'forward ownership',10000);
        check(!response.Error && Number(response.Data) === pid,'same PowerShell process');
        await checkIndex(service);
        check(service.countAddWorkspaceFolder === generation,'exact workspace replay count');
        const confirmations=transport.countConfirm;
        check(confirmations >= 1,'session challenge received');
        await bound(Promise.all([service.Reconnect(),service.Reconnect()]),'revalidate ready session',15000);
        check(transport.countConfirm === confirmations+1,'fresh challenge on revalidation');
        check(service.status === 2 && service.pipeName === name && service.transport === transport &&
            service.transport.runspace === runspace && service.session.pid === pid,'idempotent reconfirmation');
        check(service.countAddWorkspaceFolder === generation,'no duplicate workspace registration');
        await checkReverse(pid);
    }
    report('ready-check',{stage,elapsed,observed,generation,workspaceAdds:service?.countAddWorkspaceFolder,
        analyses:service?.countAnalyzeWorkspaceFiles,deliveries,oldStatus});
    return {pid,name:service?.pipeName,transport:service?.transport};
}
async function retryAfterRestoringModule(ppt) {
    const service=session(ppt);
    check(service.status === 1 && !service.transport,'failed startup kept session inactive');
    await vscode.commands.executeCommand('notifications.clearAll');
    const manifest=path.join(ppt.extensionPath,'Modules','PowerShellProTools.VSCode','PowerShellProTools.VSCode.psd1');
    fs.renameSync(path.join(__dirname,'held.psd1'),manifest);
    await pause(500);
    const menu=vscode.commands.executeCommand('poshProTools.statusBarMenu');
    await pause(750);
    await vscode.commands.executeCommand('notification.acceptPrimaryAction');
    await bound(menu,'retry choice',10000);
    report('retry',{requested:true});
}
async function verifyNamedSinks(pid) {
    const output=new vscode.EventEmitter();
    const counts=[0,0];
    const sinks=['Fixture Console','fixture console'].map((name,index)=>vscode.window.createTerminal({
        name,pty:{onDidWrite:output.event,open(){},close(){},handleInput(){counts[index]++;}}
    }));
    for (const sink of sinks) sink.show(true);
    await pause(750);
    check(await reverse(pid,null,'Fixture Console') === 'ok','duplicate terminal response');
    await pause(500);
    check(!counts[0] && !counts[1],'ambiguous terminal receives no input');
    sinks[1].dispose();
    await until(()=>!vscode.window.terminals.includes(sinks[1]),'duplicate terminal closed',5000);
    check(await reverse(pid,null,'Fixture Console') === 'ok','unique terminal response');
    await until(()=>counts[0]>0,'unique terminal delivery',3000);
    check(counts[0]===1 && !counts[1],'single delivery to unique terminal');
    report('terminal-text',{ambiguous:0,unique:counts[0]});
    sinks[0].dispose();
    output.dispose();
}
async function prepareBystander() {
    const output = new vscode.EventEmitter();
    const rename = new vscode.EventEmitter();
    let inputs = 0;
    const terminal = vscode.window.createTerminal({
        name:'PPT-sink',pty:{onDidWrite:output.event,onDidChangeName:rename.event,open(){},close(){},handleInput(){inputs++;}}
    });
    terminal.show(true);
    await pause(750);
    return {
        async duplicate() {
            rename.fire('PowerShell Extension');
            await until(()=>vscode.window.terminals.find(t=>t.name === 'PowerShell Extension') === terminal,'duplicate ordered first',4000);
        },
        async verify(ppt) {
            for (const title of ['PowerShell Extension','PowerShell Extension (TEMP)']) {
                rename.fire(title);
                await pause(500);
                check(terminal.name === title,'bystander name retained');
                session(ppt).SendTerminalCommand('# fixture');
                await pause(350);
                check(inputs===0 && !terminal.exitStatus,'no delivery to bystander');
                report('bystander',{duplicate:title==='PowerShell Extension',inputs});
            }
            terminal.dispose(); output.dispose(); rename.dispose();
        }
    };
}
const flag = name => path.join(__dirname,'window-'+name);
const signal = name => fs.writeFileSync(flag(name),'ok');
const waitForSignal = name => until(()=>fs.existsSync(flag(name)),'companion window',75000);
async function openCompanion() {
    const root=vscode.workspace.workspaceFolders[0].uri.fsPath;
    await bound(vscode.commands.executeCommand('vscode.openFolder',vscode.Uri.file(path.join(path.dirname(root),'second')),true),'open companion');
    await waitForSignal('ready');
}
async function checkCompanion(ppt,pid,prior) {
    signal('ready');
    await waitForSignal('replaced');
    const service=session(ppt);
    check(await mainPid('peer-after') === pid && service.status===2 && service.pipeName===prior.name,'peer retained its original session');
    check(service.countAddWorkspaceFolder === 1,'no replay in unchanged window');
    await checkReverse(pid);
    const response=await bound(service.invokeMethod('ExecutePowerShell',['$PID'],false),'secondary process',10000);
    check(Number(response.Data)===pid,'peer host still paired');
    report('peer-ok');
    signal('ok');
}
async function longRequest(ppt,pid) {
    const service=session(ppt);
    const transport=service.transport;
    const generation=service.sessionId;
    const terminal=service.session.terminal;
    const settings=vscode.workspace.getConfiguration('poshProTools');
    const polling=settings.get('statusBar.performanceVisibility');
    const interval=settings.get('statusBar.performanceRefreshInterval');
    const foreground=config.track==='foreground';
    const script='Start-Sleep -Seconds 55; "completed"';
    const request=transport.request.bind(transport);
    const start=Date.now();
    let polls=0, confirms=0, started=0, activePolls=0, idlePollMs;
    let commandEndedAt, commands=0, reads=0, thrown=0, readMs, readFailure;
    let completed=false, outcome='pending';
    function trace(event,details={}) {
        report(event,{elapsed:Date.now()-start,status:service.status,generation:service.sessionId,
            original:service.transport===transport,closed:transport.closed,...details});
    }
    function failure(error) {
        if (error?.code) return error.code;
        if (/timed out/i.test(error?.message)) return 'timeout';
        if (/closed/i.test(error?.message)) return 'closed';
        if (/session changed/i.test(error?.message)) return 'replaced';
        return 'other';
    }
    trace('test',{polling,interval,foreground});
    check(polling===(config.track!=='control') && interval===5,'observed expected polling settings');
    // Only the harmless worker request gets the long-running operation's deadline.
    // The actual service timer, performance query, challenge and retirement run unchanged.
    transport.request=async function(method,args,timeout=30000) {
        const id=++started;
        const when=Date.now();
        if (method==='ExecutePowerShell' && args[0]===script) { commands++; timeout=600000; }
        if (method==='GetPerformance') { polls++; if (!commandEndedAt) activePolls++; }
        if (method==='ConfirmSession') confirms++;
        if (method==='GetPowerShellProcessPath') reads++;
        trace('begin',{id,method,timeout});
        try {
            const reply=await request(method,args,timeout);
            if (method==='GetPerformance' && commandEndedAt && when>=commandEndedAt &&
                idlePollMs===undefined && !reply.Error && reply.Data!=null) idlePollMs=Date.now()-commandEndedAt;
            trace('reply',{id,method,elapsedRequest:Date.now()-when,error:!!reply.Error});
            return reply;
        } catch(error) {
            trace('rejected',{id,method,elapsedRequest:Date.now()-when,reason:failure(error)});
            throw error;
        }
    };
    const dispose=transport.dispose.bind(transport);
    transport.dispose=function() { trace('retiring'); return dispose(); };
    async function competingRead() {
        if (!foreground) return;
        await pause(1000);
        const then=Date.now();
        try { await service.GetPowerShellProcessPath(); }
        catch(error) { thrown++; readFailure=failure(error); }
        readMs=Date.now()-then;
        trace('foreground',{thrown,readFailure,readMs});
    }
    const read=competingRead();
    try {
        const result=await bound(service.invokeMethod('ExecutePowerShell',[script],false),'long command',70000);
        completed=!result.Error && result.Data==='completed';
        outcome=completed?'completed':'error';
    } catch(error) { outcome=failure(error); }
    commandEndedAt=Date.now();
    trace('command',{completed,outcome});
    await bound(read,'competing read',38000);
    if (polling) {
        while (idlePollMs===undefined && Date.now()-commandEndedAt<10000) await pause(100);
    } else { await pause(1500); }
    const same=vscode.window.terminals.includes(terminal)&&await terminal.processId===pid;
    const reverseState=await reverse(pid);
    trace('summary',{same,polling,polls,activePolls,idlePollMs,reads,thrown,commands,confirms,
        retired:generation!==service.sessionId,completed,outcome,reverseState});
    check(same,'original PowerShell terminal stayed open');
    check(completed && commands===1 && commandEndedAt-start>=54000,'single uninterrupted worker request');
    check(activePolls===0 && (polling?idlePollMs<=10000:polls===0),'idle performance polling resumed');
    check(confirms===0 && generation===service.sessionId && service.transport===transport && !transport.closed &&
        service.status===2 && service.processId===pid && reverseState==='ok','no retry or session loss');
    if (foreground) {
        check(reads===1 && thrown===1 && ['timeout','ETIMEDOUT'].includes(readFailure) &&
            readMs>=25000 && readMs<41000,'single foreground read timed out without replay');
    }
}
async function run(context) {
    if (config.candidate) registerProof(context);
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt = vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const settings = vscode.workspace.getConfiguration('terminal.integrated').inspect('enablePersistentSessions');
    const enabled = vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    report('start', {editor: vscode.version, extension: ms?.packageJSON.version, enabled, global: settings?.globalValue,
        workspace: settings?.workspaceValue, product: !!ppt, process: process.pid, roots: vscode.workspace.workspaceFolders?.length});
    if (!ms || ms.packageJSON.version !== config.version || enabled !== config.enabled || !!ppt !== (config.mode !== 'microsoft')) {
        throw new Error('Profile mismatch');
    }
    context.subscriptions.push(vscode.window.onDidOpenTerminal(t => report('open', {kind: kind(t)})));
    context.subscriptions.push(vscode.window.onDidCloseTerminal(t => report('close', {kind: kind(t)})));
    if (phase === 'cold') {
        const control = vscode.window.createTerminal({name:'PPT-control', shellPath:process.env.ComSpec, shellArgs:['/d','/q']});
        report('control', {pid: await bound(control.processId, 'control', 10000)});
    }
    const bystander=config.ambiguity ? await prepareBystander() : undefined;
    const api = await bound(ms.activate(), 'Microsoft activation', 45000);
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({ dispose: () => api.unregisterExternalExtension(id) });
    let waiting;
    if (config.manual) {
        let resolved = false;
        waiting = ppt.activate();
        waiting.then(() => {resolved = true;}, () => {});
        await pause(3000);
        report('manual', {pending: !resolved, terminals: await snapshot()});
        await bound(vscode.commands.executeCommand('PowerShell.RestartSession'), 'manual start', 50000);
    }
    await bound(api.waitUntilStarted(id), 'Microsoft readiness', 20000);
    const version = await bound(api.getPowerShellVersionDetails(id), 'Microsoft version');
    report('ready', { version: version.version, api: Object.keys(api).sort() });
    const pid = await mainPid('before');
    const ordinary = vscode.window.terminals.find(t=>kind(t) === 'control');
    const ordinaryPid = ordinary && await ordinary.processId;
    if (config.candidate && (phase === 'cold' || enabled)) {
        check(!!ordinaryPid,'ordinary terminal present');
        const controlFile = path.join(__dirname,'ordinary-'+vscode.workspace.workspaceFolders[0].name);
        if (phase === 'cold') fs.writeFileSync(controlFile,String(ordinaryPid));
        else if (phase !== 'relaunch') check(ordinaryPid === Number(fs.readFileSync(controlFile,'utf8')),'ordinary terminal retained');
    }
    await observeOptions(api, ms, version, 'before');
    let initial;
    if (config.debug && !ppt) initial = await verifyResolver(ms,id,pid,'initial');
    let prior;
    if (ppt && pid) {
        if (bystander) await bystander.duplicate();
        const activation = waiting || ppt.activate();
        if (enabled && config.mode === 'guarded') {
            let resolved = false;
            activation.then(() => { resolved = true; }, () => {});
            await pause(2000);
            report('prompt', { pending: !resolved, reverse: await reverse(pid) });
            // Dismiss the notification in the test instance. Never choose Disable.
            await vscode.commands.executeCommand('notifications.clearAll');
        }
        await bound(activation, 'product activation', 75000);
        if (config.scenario === '-retry') await retryAfterRestoringModule(ppt);
        if (config.candidate) prior = await confirm(ppt,pid,'initial',1);
        else {
            await pause(900);
            report('activated', { reverse: await reverse(pid) });
        }
    }
    if (bystander) {
        await bystander.verify(ppt);
        await verifyNamedSinks(pid);
    }
    if (config.debug && ppt) {
        check(await checkDebugger(api,ms,id,pid,false,ppt),'main debugger');
        check(await checkDebugger(api,ms,id,pid,true,ppt),'temporary debugger');
        await checkReverse(pid);
    }
    if (config.scenario === '-long') await longRequest(ppt,pid);
    if (config.scenario === '-logger') {
        const current=session(ppt);
        prior.transport.logger.destroy();
        await until(()=>current.transport !== prior.transport,'logger loss noticed',5000);
        const next=await confirm(ppt,pid,'same-process',2);
        check(next.name !== prior.name && next.transport.runspace === prior.transport.runspace,'logger loss reattached to same runspace');
        report('reattached',{samePid:true,sameRunspace:true});
    }
    if (config.scenario === '-windows') {
        if (vscode.workspace.workspaceFolders[0].name === 'second') return checkCompanion(ppt,pid,prior);
        await openCompanion();
    }
    if ((phase === 'cold' || (config.candidate && phase === 'relaunch')) && config.restart) {
        if (!ppt) {
            const prefix = vscode.window.createTerminal({name:'PowerShell Extension (control)', shellPath:process.env.ComSpec, shellArgs:['/d','/q']});
            report('prefix', {pid: await bound(prefix.processId, 'prefix')});
        }
        await bound(vscode.commands.executeCommand('PowerShell.RestartSession'), 'session restart', 50000);
        await bound(api.waitUntilStarted(id), 'restarted Microsoft');
        await pause(1000);
        const next = await mainPid('session');
        if (next === pid) throw new Error('Restart did not replace the session');
        if (config.candidate) {
            await confirm(ppt,next,'replacement',2,prior);
            report('recovered',{changed:true});
            if (config.scenario === '-windows') {
                signal('replaced');
                await waitForSignal('ok');
            }
        } else report('replaced',{changed:true,previous:await reverse(pid),current:await reverse(next)});
        await observeOptions(api, ms, await api.getPowerShellVersionDetails(id), 'replacement');
        if (config.debug && !ppt) {
            const paired = await verifyResolver(ms,id,next,'replacement');
            const main = await checkDebugger(api,ms,id,next,false);
            const temporary = await checkDebugger(api,ms,id,next,true);
            const duplicate = await checkDuplicate(ms,id,next);
            if (!initial || !paired || !main || !temporary || !duplicate) throw new Error('Debugger role mismatch');
        }
    }
    if (config.candidate && ordinary) {
        check(vscode.window.terminals.includes(ordinary) && await ordinary.processId === ordinaryPid,'ordinary terminal untouched');
        report('preserved',{ordinary:true});
    }
    if (config.cycle && phase !== 'relaunch') {
        const [next, command] = {
            cold: ['reload', 'workbench.action.reloadWindow'],
            reload: ['extension-host', 'workbench.action.restartExtensionHost'],
            'extension-host': ['relaunch', 'workbench.action.quit']
        }[phase];
        fs.writeFileSync(marker, next);
        report('transition', {next});
        // The command's caller is part of the host that is being retired.
        // The outer runner requires the successor to start and finish its probes.
        try { await vscode.commands.executeCommand(command); }
        catch (error) {
            if (error.message !== 'Canceled') throw error;
            report('retired', {next});
        }
        return;
    }
    report('done', { terminals: await snapshot() });
    try { await vscode.commands.executeCommand('workbench.action.quit'); }
    catch (error) { if (error.message !== 'Canceled') throw error; }
}
exports.activate = function(context) {
    if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') return;
    run(context).catch(error => {
        report('failure', {message: /^Deadline: [a-zA-Z -]+$/.test(error.message) ? error.message : 'Probe failed'});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
