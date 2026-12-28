const vscode = require('vscode');
const wrappers = new WeakMap();
const events = exports.events = {writes:[], picks:[]};
function wrap(terminal) {
    if (!wrappers.has(terminal)) wrappers.set(terminal, {
        get name() { return terminal.name; },
        get creationOptions() { return terminal.creationOptions; },
        get exitStatus() { return terminal.exitStatus; },
        get processId() { return terminal.processId; },
        sendText() { events.writes.push({terminal,debug:!!vscode.debug.activeDebugSession}); }
    });
    return wrappers.get(terminal);
}
exports.window = {
    get terminals() { return vscode.window.terminals.map(wrap); },
    async showQuickPick(items) {
        events.picks.push(items.length);
        return items.length === 1 ? items[0] : undefined;
    }
};
exports.debug = vscode.debug;
exports.workspace = vscode.workspace;
exports.Container = { Log(){} };
exports.SessionTransport = class {
    constructor(name) { this.name = name; this.reverse = {async init(){}}; }
    async start() { throw Error('recorded'); }
    dispose() {}
};
