'use strict';
import * as vscode from 'vscode';
import * as fs from 'fs';
import { Container } from '../container';

export function generateTool() {
    return vscode.commands.registerCommand('powershell.generateTool', async () => {
        if (!Container.IsInitialized()) return;

        if (vscode.window.activeTextEditor == null) {
            vscode.window.showErrorMessage("You must open a .ps1 file to generate a Windows Form.");
            return;
        }

        var fsPath = vscode.window.activeTextEditor.document.fileName;

        if (!fsPath.toLowerCase().endsWith('.ps1')) {
            vscode.window.showErrorMessage("You must open a .ps1 file to generate a Windows Form.");
            return;
        }

        const formPath = fsPath.replace(/\.ps1$/i, '.form.ps1');
        const exePath = fsPath.replace(/\.ps1$/i, '.form.exe');

        try {
            const designerPath = fsPath.replace(/\.ps1$/i, '.form.designer.ps1');
            const existing = [formPath, designerPath, exePath].filter(file => fs.existsSync(file));
            if (existing.length) {
                const choice = await vscode.window.showWarningMessage(
                    `Generate Tool will overwrite the following files.\n${existing.join('\n')}`,
                    { modal: true }, 'Overwrite');
                if (choice !== 'Overwrite') {
                    return;
                }
            }

            // Older servers can return success after writing just the form scripts.
            const previous = fs.existsSync(exePath) ? fs.statSync(exePath) : undefined;
            await Container.PowerShellService.GenerateTool(fsPath, formPath);
            const output = fs.existsSync(exePath) ? fs.statSync(exePath) : undefined;
            if (!output || !output.isFile() || !output.size ||
                (previous && previous.mtimeMs === output.mtimeMs && previous.size === output.size)) {
                throw new Error(`No new executable was created at ${exePath}.`);
            }
        } catch (error) {
            vscode.window.showErrorMessage(`Failed to generate tool. ${error.message || error}`);
            return;
        }

        var result = await vscode.window.showInformationMessage(`Generated application: ${exePath}`, 'Launch');
        if (result === 'Launch') {
            vscode.env.openExternal(vscode.Uri.file(exePath))
        }
    });
}