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
            const generated = await generateFormOutputs(false);
            if (generated) {
                const document = await vscode.workspace.openTextDocument(generated.file);
                await vscode.window.showTextDocument(document);
            }
        } catch (error) {
            vscode.window.showErrorMessage(`Failed to generate form. ${error.message || error}`);
        }
    });
}
