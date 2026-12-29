import * as vscode from 'vscode';
import { ICommand } from '../commands/command';
import { Container } from '../container';
import { load, PowerShellLanguageId } from './../settings';

export class RapidSenseCommand implements ICommand {
    private rapidSenseEnabled = false;
    private enabling = false;
    private statusBarItem?: vscode.StatusBarItem;
    private provider?: vscode.Disposable;

    register(context: vscode.ExtensionContext) {
        if (load().statusBar.rapidSenseVisibility) {
            this.statusBarItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 1);
            this.statusBarItem.command = "poshProTools.toggleRapidSense";
            this.statusBarItem.text = "IntelliSense";
            this.statusBarItem.show();
            context.subscriptions.push(this.statusBarItem);
        }

        context.subscriptions.push(
            { dispose: () => this.provider?.dispose() },
            vscode.window.onDidChangeActiveTextEditor(() => this.updateProvider()),
            vscode.workspace.onDidChangeConfiguration(e => {
                if (e.affectsConfiguration(PowerShellLanguageId) && this.rapidSenseEnabled) {
                    return this.enableRapidSense("Settings changed. Refreshing RapidSense caches...");
                }
            }),
            vscode.debug.onDidTerminateDebugSession(() => {
                if (this.rapidSenseEnabled) return this.enableRapidSense("Refreshing RapidSense cache...", true);
            }),
            vscode.commands.registerCommand('poshProTools.toggleRapidSense', async () => {
                if (!Container.IsInitialized() || this.enabling) return;
                if (this.rapidSenseEnabled) {
                    this.setEnabled(false);
                } else {
                    await this.enableRapidSense("Enabling RapidSense fallback...");
                }
            })
        );
    }

    private setEnabled(enabled: boolean) {
        this.rapidSenseEnabled = enabled;
        this.updateProvider();
        if (this.statusBarItem) {
            this.statusBarItem.text = enabled ? "$(rocket) RapidSense (fallback)" : "IntelliSense";
            this.statusBarItem.tooltip = enabled
                ? "RapidSense supplies completions when PowerShell IntelliSense has no suggestions."
                : "Enable RapidSense as a fallback for PowerShell IntelliSense.";
        }
    }

    private updateProvider() {
        // Exact language matches run together and produce duplicates. VS Code
        // consults wildcard providers only when more specific providers have
        // no results. Limit registration to the active PowerShell editor.
        if (!this.rapidSenseEnabled || vscode.window.activeTextEditor?.document.languageId !== 'powershell') {
            this.provider?.dispose();
            this.provider = undefined;
        } else if (!this.provider) {
            this.provider = vscode.languages.registerCompletionItemProvider('*', this, "$", ".", "-", "[", "\\");
        }
    }

    async provideCompletionItems(document: vscode.TextDocument, position: vscode.Position, token: vscode.CancellationToken, context: vscode.CompletionContext) {
        if (!this.rapidSenseEnabled || document.languageId !== 'powershell' || token.isCancellationRequested || !context.triggerCharacter) return [];
        const line = document.lineAt(position.line).text;
        const items = await Container.PowerShellService.Complete(context.triggerCharacter, line, position.character);
        if (!this.rapidSenseEnabled || token.isCancellationRequested || !Array.isArray(items)) return [];
        return items.map(item => new vscode.CompletionItem(item.InsertText, item.CompletionKind));
    }

    private async enableRapidSense(title: string, refresh = false) {
        this.enabling = true;
        this.setEnabled(false);
        const settings = load();
        try {
            await vscode.window.withProgress({ location: vscode.ProgressLocation.Notification, title }, async () => {
                if (refresh) {
                    await Container.PowerShellService.RefreshCompletionCache();
                } else {
                    await Container.PowerShellService.InitializeRapidSense({
                        ignoredAssemblies: settings.ignoredAssemblies,
                        ignoredCommands: settings.ignoredCommands,
                        ignoredModules: settings.ignoredModules,
                        ignoredTypes: settings.ignoredTypes,
                        ignoredVariables: settings.ignoredVariables,
                        ignoredPaths: settings.ignoredPaths
                    });
                }
            });
            this.setEnabled(true);
        } catch (error) {
            Container.Log("RapidSense unavailable. " + error);
            vscode.window.showWarningMessage("RapidSense could not load its cache. PowerShell IntelliSense remains active.");
        } finally {
            this.enabling = false;
        }
    }
}
