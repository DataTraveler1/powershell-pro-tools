'use strict';
import * as vscode from 'vscode';
import { Container } from '../container';
import { generateFormOutputs } from './formOutputs';

export function generateTool() {
    return vscode.commands.registerCommand('powershell.generateTool', async () => {
        if (!Container.IsInitialized()) {
            return;
        }

        try {
            const exePath = await generateFormOutputs(true);
            if (!exePath) {
                return;
            }

            const result = await vscode.window.showInformationMessage(`Generated application: ${exePath}`, 'Launch');
            if (result === 'Launch') {
                await vscode.env.openExternal(vscode.Uri.file(exePath));
            }
        } catch (error) {
            vscode.window.showErrorMessage(`Failed to generate tool. ${error.message || error}`);
        }
    });
}
