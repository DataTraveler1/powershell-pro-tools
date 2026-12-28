import * as vscode from 'vscode';
import { Container } from '../container';
var fs = require('fs')
import * as path from 'path';
import net = require('net');

function init(panel: vscode.WebviewPanel, pid: number) {
    const server = net.createServer(function (stream) {
        stream.on('data', (c) => {
            const str = c.toString();
            const msg = JSON.parse(str);
            panel.webview.postMessage(msg)
            stream.end();
        });
    });

    const pipePath = process.platform === "win32" ? `\\\\.\\pipe\\PPTPipePerformance${pid}` : `/tmp/PPTPipePerformance${pid}`;
    server.on("error", error => Container.Log("Grid listener failed. " + error));
    server.listen(pipePath);
    const close = vscode.window.onDidCloseTerminal(() => {
        if (Container.PowerShellService.processId !== pid) server.close();
    });
    panel.onDidDispose(() => {
        close.dispose();
        if (server.listening) server.close();
    });
}

export function showDataGrid(context: vscode.ExtensionContext) {
    return vscode.commands.registerCommand('poshProTools.dataGrid', async () => {
        if (!Container.IsInitialized()) return;

        const pid = Container.PowerShellService.processId;
        if (!pid) return;

        const cssUri = vscode.Uri.file(path.join(context.extensionPath, 'resources', 'datatables.min.css')).with({ scheme: 'vscode-resource' });
        const jsUri = vscode.Uri.file(path.join(context.extensionPath, 'resources', 'datatables.min.js')).with({ scheme: 'vscode-resource' });

        const panel = vscode.window.createWebviewPanel(
            'poshProToolsDataGrid',
            'PowerShell Grid View',
            vscode.ViewColumn.One,
            {
                enableScripts: true
            }
        );

        init(panel, pid);

        const resourcesHead = `<link rel="stylesheet" href="${cssUri}">
        <script src="${jsUri}"></script>`

        var text = getText();
        panel.webview.html = text.replace('${head}', resourcesHead);

    })
}

function getText() {
    var welcomePath = Container.context.asAbsolutePath(path.join('resources', 'grid-view.html'));
    return fs.readFileSync(welcomePath, 'utf8');
}
