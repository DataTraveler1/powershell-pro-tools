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
async function checkDebugger(api, ms, id, pid, temporary) {
    const [folder] = vscode.workspace.workspaceFolders;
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
        await observeOptions(api, ms, await api.getPowerShellVersionDetails(id), label);
        const selected = await verifyResolver(ms,id,pid,label);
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
async function run(context) {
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
    await observeOptions(api, ms, version, 'before');
    let initial;
    if (config.debug) initial = await verifyResolver(ms,id,pid,'initial');
    if (ppt && pid) {
        const activation = waiting || ppt.activate();
        if (enabled && config.mode === 'guarded') {
            let resolved = false;
            activation.then(() => { resolved = true; }, () => {});
            await pause(2000);
            report('prompt', { pending: !resolved, reverse: await reverse(pid) });
            // Dismiss the notification in the test instance. Never choose Disable.
            await vscode.commands.executeCommand('notifications.clearAll');
        }
        await bound(activation, 'product activation', 50000);
        await pause(900);
        report('activated', { reverse: await reverse(pid) });
    }
    if (phase === 'cold' && config.restart) {
        if (!ppt) {
            const prefix = vscode.window.createTerminal({name:'PowerShell Extension (control)', shellPath:process.env.ComSpec, shellArgs:['/d','/q']});
            report('prefix', {pid: await bound(prefix.processId, 'prefix')});
        }
        await bound(vscode.commands.executeCommand('PowerShell.RestartSession'), 'session restart', 50000);
        await bound(api.waitUntilStarted(id), 'restarted Microsoft');
        await pause(1000);
        const next = await mainPid('session');
        report('replaced', { changed: next !== pid, previous: await reverse(pid), current: await reverse(next) });
        if (next === pid) throw new Error('Restart did not replace the session');
        await observeOptions(api, ms, await api.getPowerShellVersionDetails(id), 'replacement');
        if (config.debug) {
            const paired = await verifyResolver(ms,id,next,'replacement');
            const main = await checkDebugger(api,ms,id,next,false);
            const temporary = await checkDebugger(api,ms,id,next,true);
            const duplicate = await checkDuplicate(ms,id,next);
            if (!initial || !paired || !main || !temporary || !duplicate) throw new Error('Debugger role mismatch');
        }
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
