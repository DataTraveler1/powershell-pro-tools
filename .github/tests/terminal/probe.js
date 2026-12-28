// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const execFile = require('node:util').promisify(require('node:child_process').execFile);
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
    if (matches.length > 1 && config.version === '2024.2.2' && ['extension-host','relaunch'].includes(phase)) {
        // Characterize the historical Microsoft-only control without dispatching into either terminal.
        await pause(5000);
        const later = await snapshot();
        const stillAmbiguous = later.filter(t => t.kind === 'main').length > 1;
        const active = !!vscode.extensions.getExtension('ironmansoftware.powershellprotools')?.isActive;
        report('ambiguous', {terminals:later, stillAmbiguous, active, activationSkipped:config.mode !== 'microsoft'});
        if (active) throw new Error('Product activated during ambiguous observation');
        return undefined;
    }
    if (matches.length !== 1 || !matches[0].pid) throw new Error('Ambiguous Microsoft terminal');
    return matches[0].pid;
}
async function inspectDebugCommand(moment, pid) {
    if (!config.pidProbe) return;
    const command = 'PowerShell.WaitForPsesActivationAndReturnProcessId';
    const registered = (await vscode.commands.getCommands(true)).includes(command);
    const started = Date.now();
    const instant = {moment, pid, registered};
    try {
        const value = await bound(vscode.commands.executeCommand(command), 'debug command', 5000);
        const commandPid = Number(value);
        report('debug-command', {...instant, elapsed:Date.now()-started, commandPid, same:commandPid === pid});
    } catch (error) {
        report('debug-command', {...instant, elapsed:Date.now()-started,
            outcome:error.message === 'Deadline: debug command' ? 'timeout' : 'rejected'});
    }
    // The command can remain pending until editor disposal. No synthetic PID file or debugger.
    if (await mainPid('after-debug-command') !== pid) throw new Error('Terminal changed during PID inspection');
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
async function inspect(service, pid, event, recover = false) {
    const response = await bound(service.invokeMethod('GetPowerShellProcessPath', [], recover), event, 30000);
    const readOwner = () => execFile('pwsh.exe', ['-NoProfile', '-NonInteractive', '-File',
        path.join(__dirname, 'Inspect-Server.ps1'), service.pipeName], {timeout: 30000, windowsHide: true});
    let identity;
    try { identity = await readOwner(); }
    catch (error) {
        // Only repeat the independent, read-only PID inspection. Do not replay any editor action.
        report('inspection-retry', {eventUnderTest:event, code:error.code, timedOut:error.killed});
        identity = await readOwner();
    }
    const serverPid = Number(identity.stdout.trim());
    const reverseStatus = await reverse(pid);
    const same = serverPid === pid;
    const probe = await bound(service.invokeMethod('ExecutePowerShell', ['$PID'], false), 'PID method', 8000);
    report(event, {
        pid, serverPid, same, forward: !!response.Data && !response.Error, reverseStatus, connected: service.status === 2,
        executeAmbiguous: /AmbiguousMatchException/.test(probe.Error), executePidMatches: Number(probe.Data) === pid,
        connectResult: service.observedConnect?.Data, error: !!service.observedConnect?.Error,
        workspaceAdds: service.observedAdds || 0
    });
    if (!same || response.Error || !response.Data) throw new Error('PowerShell process mismatch');
    if (service.status !== 2 || service.observedConnect?.Data !== true) throw new Error('Missing session handshake');
    if (!recover && reverseStatus !== 'ok') throw new Error('Cold reverse request failed');
}
// This pseudoterminal has no shell. Its only observable result is an input count.
async function prepareSink() {
    const output = new vscode.EventEmitter();
    const rename = new vscode.EventEmitter();
    let count = 0;
    const sink = vscode.window.createTerminal({
        name: 'PPT-sink',
        pty: { onDidWrite: output.event, onDidChangeName: rename.event, open() {}, close() {}, handleInput() { count++; } }
    });
    sink.show(true);
    await pause(750);
    return async service => {
        for (const name of ['PowerShell Extension (TEMP)', 'PowerShell Extension']) {
            rename.fire(name);
            await pause(750);
            const selected = await bound(service.waitForPowerShellExtensionTerminal(), 'selection', 3000);
            const exact = vscode.window.terminals.find(t => t.name === 'PowerShell Extension');
            const before = count;
            if (selected === sink) service.SendTerminalCommand('# disposable probe');
            await pause(500);
            report('selection', { requested: name.endsWith('(TEMP)') ? 'temporary' : 'duplicate',
                renamed: sink.name === name, selectedSink: selected === sink, exactSink: exact === sink,
                inputEvents: count - before, terminals: await snapshot() });
        }
        sink.dispose();
        output.dispose();
        rename.dispose();
    };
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
    const trySelection = config.ambiguity ? await prepareSink() : undefined;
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
    await inspectDebugCommand('before-activation', pid);
    let service;
    if (ppt && pid) {
        const activation = waiting || ppt.activate();
        if (enabled && config.mode !== 'diagnostic') {
            let resolved = false;
            activation.then(() => { resolved = true; }, () => {});
            await pause(2000);
            report('prompt', { pending: !resolved, reverse: await reverse(pid) });
            // Dismiss the notification in the test instance. Never choose Disable.
            await vscode.commands.executeCommand('notifications.clearAll');
        }
        service = await bound(activation, 'product activation', 50000);
        await pause(900);
        report('activated', { reverse: await reverse(pid), diagnostic: !!service });
        if (config.mode === 'diagnostic') await inspect(service, pid, 'cold-check');
        if (trySelection) await trySelection(service);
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
        await inspectDebugCommand('before-reconnect', next);
        report('replaced', { changed: next !== pid, previous: await reverse(pid), current: await reverse(next) });
        if (next === pid) throw new Error('Restart did not replace the session');
        if (service) await inspect(service, next, 'reconnect', true);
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
        report('failure', {message: String(error.message || error).slice(0, 220)});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
