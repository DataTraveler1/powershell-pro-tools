'use strict';
import * as vscode from 'vscode';
import { Container } from '../container';
import { ICommand } from './command';
import { HistoryTreeItem } from '../treeView/historyTreeView';

export class HistoryTreeViewCommands implements ICommand {
    register(context: vscode.ExtensionContext) {
        context.subscriptions.push(this.Command());
    }

    Command() {
        return vscode.commands.registerCommand('historyView.insert', async (node: HistoryTreeItem) => {
            Container.PowerShellService.SendTerminalCommand(node.history, false);
        })
    }
}
