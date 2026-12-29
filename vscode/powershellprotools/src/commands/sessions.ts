'use strict';
import * as vscode from 'vscode';
import { Container } from '../container';
import { ICommand } from './command';
import { SessionTreeItem } from '../treeView/sessionTreeView';
import { Session } from '../types';
import { SessionPins } from './sessionPins';

export class SessionCommands implements ICommand {
    private pins: SessionPins;
    private _statusBarItem: vscode.StatusBarItem;
    private available: Session[] = [];
    private request = 0;

    register(context: vscode.ExtensionContext) {
        const service = Container.PowerShellService;
        this._statusBarItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 1);
        this.pins = new SessionPins(service, session => this.show(session));
        context.subscriptions.push(
            this.pins,
            this._statusBarItem,
            service.onDidChangeConnection(() => {
                this.available = [];
                ++this.request;
            })
        );

        const register = (name: string, action: (node?: SessionTreeItem) => Promise<void>) => {
            context.subscriptions.push(vscode.commands.registerCommand(name, (node?: SessionTreeItem) => {
                ++this.request;
                if (Container.IsInitialized()) return action(node);
            }));
        };

        register('poshProTools.enterSession', async node => {
            if (node?.session) await this.pins.enter(node.session);
        });
        register('poshProTools.removeSession', async node => {
            if (!node?.session) return;
            await this.pins.remove(node.session);
            this.available = this.available.filter(session => session.InstanceId !== node.session.InstanceId);
            await vscode.commands.executeCommand('sessionsView.refresh');
        });
        register('poshProTools.exitSession', () => this.pins.exit());
        register('poshProTools.pinSession', () => this.pickSession());
        register('poshProTools.unpinSession', async () => {
            const editor = vscode.window.activeTextEditor;
            if (editor) await this.pins.unpin(editor);
        });
    }

    private show(session?: Session) {
        const routing = Container.PowerShellService.sessionRouting;
        this._statusBarItem.command = routing === "failed" ? "poshProTools.pinSession" : undefined;
        if (routing) {
            this._statusBarItem.text = routing === "switching"
                ? "$(sync~spin) Switching PowerShell session…"
                : "$(warning) Check PowerShell session";
            this._statusBarItem.tooltip = routing === "switching"
                ? "Wait for the session switch to finish before typing in the PowerShell console."
                : "Session switch failed. Check the console, return to the local prompt, then click to select a session.";
            this._statusBarItem.show();
        } else if (session) {
            this._statusBarItem.text = `$(pinned) Document pinned to ${session.Name}`;
            this._statusBarItem.tooltip = `${session.ComputerName} (session ${session.Id})`;
            this._statusBarItem.show();
        } else {
            this._statusBarItem.hide();
            this._statusBarItem.text = '';
            this._statusBarItem.tooltip = undefined;
        }
    }

    private async pickSession() {
        const editor = vscode.window.activeTextEditor;
        if (!editor) return;

        const service = Container.PowerShellService;
        const generation = service.sessionId;
        const revision = this.pins.revision;
        const request = this.request;
        const current = () => this.request === request && this.pins.revision === revision &&
            vscode.window.activeTextEditor === editor && service.sessionId === generation && !!service.processId;

        // Discover in the local editor only. Keep its choices while a pinned child
        // is active so cancelling a new selection cannot disturb the prompt.
        if (!this.pins.owned) {
            const sessions = await service.GetSessions();
            if (!current()) return;
            this.pins.confirmLocal();
            this.available = (sessions || []).filter(session => !!session);
        }
        if (!current()) return;
        if (!this.available.length) {
            vscode.window.showWarningMessage("No local sessions are available to pin. Return to the local PowerShell console and create a session first.");
            return;
        }

        // Display names are not unique. Carry the selected session through to
        // the host, which checks its identity again before entering it.
        const choices = this.available.map(session => ({
            label: session.Name,
            description: `${session.ComputerName} (session ${session.Id})`,
            session
        }));
        const choice = await vscode.window.showQuickPick(choices, { placeHolder: 'Select the PowerShell session for this document' });
        if (choice && current()) await this.pins.pin(editor, choice.session);
    }
}
