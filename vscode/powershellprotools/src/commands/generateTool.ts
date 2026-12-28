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
            const generated = await generateFormOutputs(true);
            if (!generated) {
                return;
            }

            const result = await vscode.window.showInformationMessage(`Generated application: ${generated.file}`, 'Launch');
            if (result === 'Launch') {
                generated.verify();
                await vscode.env.openExternal(vscode.Uri.file(generated.file));
            }
        } catch (error) {
            vscode.window.showErrorMessage(`Failed to generate tool. ${error.message || error}`);
        }
    });
}
