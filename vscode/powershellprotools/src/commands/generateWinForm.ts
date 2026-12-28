'use strict';
import * as vscode from 'vscode';
import { Container } from '../container';
import { generateFormOutputs } from './formOutputs';

export function generateWinForm() {
    return vscode.commands.registerCommand('powershell.generateWinForm', async () => {
        if (!Container.IsInitialized()) {
            return;
        }
        try {
            const formPath = await generateFormOutputs(false);
            if (formPath) {
                const document = await vscode.workspace.openTextDocument(formPath);
                await vscode.window.showTextDocument(document);
            }
        } catch (error) {
            vscode.window.showErrorMessage(`Failed to generate form. ${error.message || error}`);
        }
    });
}
