const vscode = require('vscode');
const wrappers = new WeakMap();
const events = exports.events = {writes:[], picks:[]};
function wrap(terminal) {
    if (!wrappers.has(terminal)) wrappers.set(terminal, {
        get name() { return terminal.name; },
        get creationOptions() { return terminal.creationOptions; },
        get exitStatus() { return terminal.exitStatus; },
        get processId() { return terminal.processId; },
        sendText() { events.writes.push({terminal,debug:!!vscode.debug.activeDebugSession,busy:events.busy()}); }
    });
    return wrappers.get(terminal);
}
exports.window = {
    get terminals() { return vscode.window.terminals.map(wrap); },
    onDidStartTerminalShellExecution:vscode.window.onDidStartTerminalShellExecution,
    onDidEndTerminalShellExecution:vscode.window.onDidEndTerminalShellExecution,
    onDidOpenTerminal:vscode.window.onDidOpenTerminal,
    onDidCloseTerminal:vscode.window.onDidCloseTerminal,
    async showQuickPick(items) {
        events.picks.push(items.length);
        return items.length === 1 ? items[0] : undefined;
    }
};
exports.debug = vscode.debug;
exports.extensions = vscode.extensions;
exports.workspace = {
    getConfiguration(section) {
        if (section==='poshProTools') return {get(key,fallback) {
            if (key==='statusBar.statusVisibility'||key==='clearScreenAfterLoad') return false;
            return fallback;
        }};
        return vscode.workspace.getConfiguration(section);
    }
};
exports.Container = { Log(){}, FinishInitialize(){} };
exports.SessionTransport = class {
    constructor(name) { this.name = name; this.reverse = {async init(){}}; }
    async start() {}
    async confirm() {}
    dispose() {}
};
