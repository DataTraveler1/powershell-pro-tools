import * as vscode from 'vscode';
import net = require('net');
import { Container } from '../container';
var fs = require('fs')
import * as path from 'path';
import { VSCodeApiDispatcher } from './vscodeApiDispatcher';

export default class VSCodeService {

    server: net.Server;
    decorations: any;
    apiDispatcher: VSCodeApiDispatcher;

    private readonly streams = new Set<net.Socket>();
    private disposed = false;
    private pending: { pid: number, challenge: string };
    private proof: any;
    private accepting = false;

    async init(pid: number): Promise<void> {
        if (!Number.isSafeInteger(pid) || pid <= 0) throw new Error("Invalid PowerShell process ID.");
        this.decorations = {};
        this.apiDispatcher = new VSCodeApiDispatcher();
        const pipePath = process.platform === "win32" ? `\\\\.\\pipe\\PPTPipeCode${pid}` : `/tmp/PPTPipeCode${pid}`;
        this.server = net.createServer(stream => this.receive(stream));
        await new Promise<void>((resolve, reject) => {
            const timeout = setTimeout(() => {
                this.dispose();
                reject(new Error("Timed out opening the VS Code pipe."));
            }, 5000);
            this.server.on("error", error => {
                clearTimeout(timeout);
                reject(error);
                if (this.accepting && !this.disposed) Container.PowerShellService.connectionLost(this);
            });
            this.server.listen(pipePath, () => {
                clearTimeout(timeout);
                if (this.disposed) {
                    this.server.close();
                    reject(new Error("The session was replaced."));
                } else resolve();
            });
        });
    }

    expectProbe(pid: number, challenge: string) {
        this.pending = { pid, challenge };
        this.proof = undefined;
    }

    verifyProbe(data: any): boolean {
        const proof = this.proof;
        this.proof = undefined;
        this.pending = undefined;
        if (!proof || !data || data.Protocol !== 1 || data.ProcessId !== proof.ProcessId ||
            data.RunspaceId !== proof.RunspaceId || data.RunspaceInstanceId !== proof.RunspaceInstanceId ||
            data.Challenge !== proof.Challenge || this.disposed) return false;

        this.accepting = true;
        return true;
    }

    private receive(stream: net.Socket) {
        if (this.disposed) { stream.destroy(); return; }
        this.streams.add(stream);
        stream.once("close", () => this.streams.delete(stream));
        stream.on("error", () => stream.destroy());
        stream.setTimeout(30000, () => stream.destroy());
        stream.setEncoding("utf8");
        let data = "";
        const receive = (chunk: string) => {
            data += chunk;
            if (data.length > 32 * 1024 * 1024) { stream.destroy(); return; }
            if (!data.endsWith("!PS")) return;
            // A connection carries exactly one request. The suffix and a UTF-8
            // character can both cross stream boundaries.
            stream.removeListener("data", receive);
            stream.setTimeout(0);
            const reply = (value?: string) => {
                if (!this.disposed && !stream.destroyed) stream.end(value || "");
            };
            try {
                const msg = JSON.parse(data.slice(0, -3));
                if (msg.type === "SessionProbe") {
                    const proof = msg.args;
                    if (!this.pending || !proof || proof.Protocol !== 1 || proof.ProcessId !== this.pending.pid ||
                        proof.Challenge !== this.pending.challenge || !Number.isSafeInteger(proof.RunspaceId) ||
                        proof.RunspaceId <= 0 || !proof.RunspaceInstanceId) {
                        stream.destroy();
                        return;
                    }
                    this.pending = undefined;
                    this.proof = proof;
                    reply(proof.Challenge);
                } else if (!this.accepting) {
                    stream.destroy();
                } else if (msg.protocol === "vscode-api" || msg.Protocol === "vscode-api") {
                    this.apiDispatcher.dispatch(this.normalizeApiRequest(msg))
                        .then(response => reply(JSON.stringify(response)))
                        .catch(() => stream.destroy());
                } else {
                    this.processMsg(msg, reply);
                }
            } catch {
                stream.destroy();
            }
        };
        stream.on("data", receive);
    }

    dispose() {
        if (this.disposed) return;
        this.disposed = true;
        this.accepting = false;
        this.pending = undefined;
        this.proof = undefined;
        if (this.server?.listening) this.server.close();
        for (const stream of this.streams) stream.destroy();
        this.streams.clear();
        for (const key of Object.keys(this.decorations || {})) this.decorations[key].dispose();
    }

    normalizeApiRequest(msg: any): any {
        const target = msg.target || msg.Target;
        const args = msg.arguments || msg.Arguments;

        return {
            protocol: msg.protocol || msg.Protocol,
            id: msg.id || msg.Id,
            operation: msg.operation || msg.Operation,
            target: target ? {
                path: target.path || target.Path,
                handle: target.handle ?? target.Handle,
                handleScope: target.handleScope ?? target.HandleScope,
                typeName: target.typeName || target.TypeName
            } : undefined,
            member: msg.member || msg.Member,
            arguments: args ? args.map(arg => ({
                kind: arg.kind || arg.Kind,
                value: arg.value === undefined ? arg.Value : arg.value,
                handle: arg.handle ?? arg.Handle,
                handleScope: arg.handleScope ?? arg.HandleScope,
                path: arg.path || arg.Path
            })) : []
        };
    }

    convertToPosition(position) {
        return new vscode.Position(position._line, position._character);
    }

    convertToRange(range) {
        const start = this.convertToPosition(range._start);
        const end = this.convertToPosition(range._end);
        return new vscode.Range(start, end);
    }

    outDataGridView(args: any, callback) {

        if (!args) return;

        const cssUri = vscode.Uri.file(path.join(Container.context.extensionPath, 'resources', 'datatables.min.css')).with({ scheme: 'vscode-resource' });
        const jsUri = vscode.Uri.file(path.join(Container.context.extensionPath, 'resources', 'datatables.min.js')).with({ scheme: 'vscode-resource' });

        const panel = vscode.window.createWebviewPanel(
            'poshProToolsDataGrid',
            args.Title,
            vscode.ViewColumn.One,
            {
                enableScripts: true
            }
        );

        const resourcesHead = `<link rel="stylesheet" href="${cssUri}">
        <script src="${jsUri}"></script>`

        var welcomePath = Container.context.asAbsolutePath(path.join('resources', 'grid-view.html'));
        var text = fs.readFileSync(welcomePath, 'utf8');

        // Generate header
        let thead = '<thead><tr>';

        args.DataTable.DataColumns.forEach(x => {
            thead += `<th>${x.Label}</th>`
        })

        thead += "</tr></thead>"

        // Generate body
        let tbody = '<tbody>'

        args.DataTable.Data.forEach(x => {
            tbody += '<tr>'
            Object.keys(x.Values).forEach(key => {
                tbody += `<td>${x.Values[key].DisplayValue}</td>`
            })
            tbody += '</tr>'
        })

        panel.webview.html = text.replace('${head}', resourcesHead).replace('${thead}', thead).replace('${tbody}', tbody);

        panel.onDidDispose(x => {
            callback();
        })
    }

    processMsg(msg: any, callback) {

        var _this = this;

        switch (msg.type) {
            case "Terminated":
                callback();
                Container.PowerShellService.connectionLost(this);
                break;
            case "Out-GridView":
                this.outDataGridView(msg.args, callback);
                break;
            case "vscode.window.showErrorMessage":
                if (msg.args.items) {
                    vscode.window.showErrorMessage(msg.args.message, msg.args.options, ...msg.args.items).then(callback);
                }
                else {
                    vscode.window.showErrorMessage(msg.args.message, msg.args.options)
                    callback();
                }

                break;
            case "vscode.window.showInformationMessage":
                if (msg.args.items) {
                    vscode.window.showInformationMessage(msg.args.message, msg.args.options, ...msg.args.items).then(callback);
                }
                else {
                    vscode.window.showInformationMessage(msg.args.message, msg.args.options)
                    callback();
                }
                break;
            case "vscode.window.showWarningMessage":
                if (msg.args.items) {
                    vscode.window.showWarningMessage(msg.args.message, msg.args.options, ...msg.args.items).then(callback);
                }
                else {
                    vscode.window.showWarningMessage(msg.args.message, msg.args.options)
                    callback();
                }
                break;
            case "vscode.window.setStatusBarMessage":
                vscode.window.setStatusBarMessage(msg.args.message, msg.args.hideAfterTimeout);
                callback(null);
                break;
            case "vscode.window.showInputBox":
                vscode.window.showInputBox(msg.args).then(callback);
                break;
            case "vscode.window.showQuickPick":
                vscode.window.showQuickPick(msg.args.items, {
                    canPickMany: msg.args.canPickMany,
                    ignoreFocusOut: msg.args.ignoreFocusOut,
                    placeHolder: msg.args.placeHolder
                }).then(callback);
                break;
            case "vscode.window.openTextDocument":
                vscode.workspace.openTextDocument(msg.args).then(doc => {
                    vscode.window.showTextDocument(doc);
                    callback(JSON.stringify(doc));
                });
                break;
            case "vscode.workspace.textDocuments":
                callback(JSON.stringify(vscode.workspace.textDocuments));
                break;
            case "vscode.TextDocument.getText":
                const document = vscode.workspace.textDocuments.find(x => x.fileName === msg.args.fileName);

                if (msg.args.range) {
                    callback(document.getText(_this.convertToRange(msg.args.range)));
                }
                else {
                    callback(document.getText());
                }

                break;
            case "vscode.TextDocument.insert":
                const insertTextEditor = vscode.window.visibleTextEditors.find(x => x.document.fileName === msg.args.fileName);
                const position = _this.convertToPosition(msg.args.position);

                insertTextEditor.edit(x => {
                    x.insert(position, msg.args.text);
                }).then(success => {
                    if (!success) {
                        vscode.window.showErrorMessage("Failed to apply edit");
                    }
                    callback();
                })

                break;
            case "vscode.TextDocument.delete":
                const removeTextEditor = vscode.window.visibleTextEditors.find(x => x.document.fileName === msg.args.fileName);
                removeTextEditor.edit(x => {
                    x.delete(_this.convertToRange(msg.args.range));
                }).then(success => {
                    if (!success) {
                        vscode.window.showErrorMessage("Failed to apply edit");
                    }
                    callback();
                })

                break;
            case "vscode.TextEditor.clearDecoration":
                var _this = this;

                if (msg.args.key) {
                    _this.decorations[msg.args.key].dispose();
                    delete _this.decorations[msg.args.key];
                }
                else {
                    const keys = Object.keys(this.decorations);
                    keys.forEach(key => {
                        _this.decorations[key].dispose();
                        delete _this.decorations[key];
                    })
                }

                callback();
                break;
            case "vscode.TextEditor.setDecoration":
                const decorationEditor = vscode.window.visibleTextEditors.find(x => x.document.fileName === msg.args.filePath);
                const decorationRange = _this.convertToRange(msg.args.range);

                var backgroundColor = null;
                if (msg.args.backgroundColor) {
                    backgroundColor = new vscode.ThemeColor(msg.args.backgroundColor);
                }

                var borderColor = null;
                if (msg.args.borderColor) {
                    borderColor = new vscode.ThemeColor(msg.args.borderColor);
                }

                var color = null;
                if (msg.args.color) {
                    color = new vscode.ThemeColor(msg.args.color);
                }

                var outlineColor = null;
                if (msg.args.outlineColor) {
                    outlineColor = new vscode.ThemeColor(msg.args.outlineColor);
                }

                var rangeBehavior = null;
                switch (msg.args.rangeBehavior) {
                    case "ClosedClosed":
                        rangeBehavior = vscode.DecorationRangeBehavior.ClosedClosed;
                        break;
                    case "OpenClosed":
                        rangeBehavior = vscode.DecorationRangeBehavior.OpenClosed;
                        break;
                    case "OpenOpen":
                        rangeBehavior = vscode.DecorationRangeBehavior.OpenOpen;
                        break;
                    case "ClosedOpen":
                        rangeBehavior = vscode.DecorationRangeBehavior.ClosedOpen;
                        break;
                }

                var decorationType = vscode.window.createTextEditorDecorationType({
                    backgroundColor: backgroundColor,
                    border: msg.args.border,
                    borderColor: borderColor,
                    borderRadius: msg.args.borderRadius,
                    borderStyle: msg.args.borderStyle,
                    borderWidth: msg.args.borderWidth,
                    color: color,
                    cursor: msg.args.cursor,
                    fontStyle: msg.args.fontStyle,
                    fontWeight: msg.args.fontWeight,
                    isWholeLine: msg.args.isWholeLine,
                    letterSpacing: msg.args.letterSpacing,
                    opacity: msg.args.opacity,
                    outline: msg.args.outline,
                    outlineColor: outlineColor,
                    outlineStyle: msg.args.outlineStyle,
                    outlineWidth: msg.args.outlineWidth,
                    rangeBehavior: rangeBehavior,
                    textDecoration: msg.args.textDecoration,
                    //before = Before,
                    //after = After
                });

                this.decorations[msg.args.key] = decorationType;

                decorationEditor.setDecorations(decorationType, [decorationRange]);

                callback();

                break;
            case "vscode.window.visibleTextEditors":
                callback(JSON.stringify(vscode.window.visibleTextEditors.map(x => {
                    return {
                        "_document": x.document,
                        "_languageId": x.document.languageId
                    }
                })));
                break;
            case "vscode.TextEditor.hide":
                const editor = vscode.window.visibleTextEditors.find(x => x.document.fileName === msg.args.filePath);
                if (!editor) {
                    vscode.window.showErrorMessage(`Failed to find text editor for ${msg.args.filePath}`);
                    callback();
                }

                editor.hide();
                callback();
                break;
            case "vscode.window.terminals":
                callback(JSON.stringify(vscode.window.terminals));
                break;
            case "vscode.Terminal.sendText": {
                const matches = vscode.window.terminals.filter(terminal =>
                    !terminal.exitStatus && terminal.name.toLocaleLowerCase() === msg.args.name.toLocaleLowerCase());
                if (matches.length === 1) {
                    try {
                        Container.PowerShellService.checkPrompt(matches[0]);
                    } catch (error) {
                        void vscode.window.showErrorMessage(error.message);
                        callback(JSON.stringify({ success: false, error: error.message }));
                        break;
                    }
                    matches[0].sendText(msg.args.text, msg.args.addNewLine);
                } else {
                    vscode.window.showErrorMessage(matches.length
                        ? `More than one terminal is named ${msg.args.name}. Rename one before sending text.`
                        : `Failed to find terminal ${msg.args.name}`);
                }
                callback('{}');
                break;
            }
            default:
                callback(JSON.stringify({
                    success: false,
                    error: `Unsupported VS Code bridge message: ${msg.type || msg.Protocol || msg.protocol || '<missing type>'}`
                }));
                break;
        }
    }
}
