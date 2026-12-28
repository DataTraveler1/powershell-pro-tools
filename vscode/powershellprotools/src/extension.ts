'use strict';
import * as vscode from 'vscode';
import { packageAsExe } from './commands/packageAsExe';
import { convertToUdElement } from './commands/convertToUdElement';
import { profile, clearProfiling } from './commands/profile';
import { showWinFormDesigner } from './commands/formsDesigner';
import { generateWinForm } from './commands/generateWinForm';
import { PowerShellService } from './services/powershellservice';
import { Container } from './container';
import { showDataGrid } from './commands/showDataGrid';
import { statusBarItemMenu } from './commands/statusBarItemMenu';
import { InstallPoshToolsModule } from './commands/installPoshToolsModule';
import { generateTool } from './commands/generateTool';
import { AstTreeViewProvider } from './treeView/astTreeView';
import { HostProcessViewProvider } from './treeView/hostProcessView';
import { ModuleViewProvider } from './treeView/moduleTreeView';
import { ProviderViewProvider } from './treeView/providerTreeView';
import { QuickScriptViewProvider } from './treeView/quickScriptView';
import { VariableViewProvider } from './treeView/variableTreeView';
import { InfoViewProvider } from './treeView/infoTreeView';
import help from './commands/help';
import { ReflectionViewProvider } from './treeView/reflectionTreeView';
import { CustomTreeViewProvider } from './treeView/customTreeView';
import { HistoryTreeViewProvider } from './treeView/historyTreeView';
import { SessionTreeViewProvider } from './treeView/sessionTreeView';
import { JobTreeViewProvider } from './treeView/jobTreeView';
import { PowerShellRenameProvider } from './services/renameProvider';
import { registerWelcomeCommands } from './commands/welcomeCommand';
import { TreeViewProvider } from './treeView/treeViewProvider';

const version = "PowerShellProTools.Version";

export interface IExternalPowerShellDetails {
    exePath: string;
    version: string;
    displayName: string;
    architecture: string;
}

export interface IPowerShellExtensionClient {
    registerExternalExtension(id: string, apiVersion?: string): string;
    unregisterExternalExtension(uuid: string): boolean;
    getPowerShellVersionDetails(uuid: string): Promise<IExternalPowerShellDetails>;
    waitUntilStarted(uuid: string): Promise<void>;
    getStorageUri(): vscode.Uri;
}


export async function activate(context: vscode.ExtensionContext) {
    const service = new PowerShellService(context);
    context.subscriptions.push(showDataGrid(context));
    context.subscriptions.push(packageAsExe());
    context.subscriptions.push(convertToUdElement());
    context.subscriptions.push(profile());
    context.subscriptions.push(clearProfiling());
    context.subscriptions.push(showWinFormDesigner(context));
    context.subscriptions.push(generateWinForm());
    context.subscriptions.push(generateTool());
    context.subscriptions.push(InstallPoshToolsModule());
    context.subscriptions.push(help());
    context.subscriptions.push(statusBarItemMenu());
    Container.initialize(context, service);

    const treeViewProviders = createTreeViews(context);
    let replay: () => void;
    try {
        await service.Connect(() => {
            if (!replay) {
                replay = registerWorkspaceAnalysis(context);
                context.subscriptions.push(vscode.languages.registerRenameProvider(
                    { scheme: 'file', language: 'powershell' }, new PowerShellRenameProvider()));
                registerWelcomeCommands(context);
                context.globalState.update(version, vscode.extensions.getExtension("ironmansoftware.powershellprotools").packageJSON.version);
            }
            replay();
            treeViewProviders.forEach(provider => provider.refresh());
        });
    } catch (error) {
        // Keep the session menu available even if the first connection failed.
        Container.Log("Activation did not connect. " + error);
        vscode.window.showWarningMessage("PowerShell Pro Tools could not connect. Start Microsoft PowerShell and use Show Session Menu to retry.", "Retry")
            .then(choice => {
                if (choice === "Retry") service.Reconnect(undefined, true).catch(reason => Container.Log("Retry failed. " + reason));
            });
    }
}

function registerWorkspaceAnalysis(context: vscode.ExtensionContext) {
    const service = Container.PowerShellService;
    const pending = new Set<string>();
    let timer: ReturnType<typeof setTimeout>;
    let disposed = false;
    let updates = Promise.resolve();

    // Keep folder changes and scans ordered, including while a previous scan is running.
    function enqueue(update: () => Promise<void>) {
        const generation = service.sessionId;
        updates = updates.then(() => {
            if (!disposed && service.sessionId === generation) return update();
        }).catch(error => {
            Container.Log(`Workspace analysis failed: ${error}`);
        });
    }

    function addFolder(folder: vscode.WorkspaceFolder) {
        if (folder.uri.scheme === 'file') enqueue(() => service.AddWorkspaceFolder(folder.uri.fsPath));
    }

    function changed(uri: vscode.Uri) {
        if (uri.scheme !== 'file') return;
        pending.add(uri.fsPath);
        if (timer) return;

        // Start one window per burst. Continued saves must not postpone the scan forever.
        timer = setTimeout(() => enqueue(() => {
            timer = undefined;
            const files = Array.from(pending);
            pending.clear();
            return service.AnalyzeWorkspaceFiles(files);
        }), 100);
    }

    context.subscriptions.push(
        vscode.workspace.onDidChangeWorkspaceFolders(e => {
            for (const folder of e.removed) {
                if (folder.uri.scheme === 'file') enqueue(() => service.RemoveWorkspaceFolder(folder.uri.fsPath));
            }
            e.added.forEach(addFolder);
        }),
        vscode.workspace.onDidSaveTextDocument(document => changed(document.uri)),
        vscode.workspace.onDidCreateFiles(e => e.files.forEach(changed)),
        vscode.workspace.onDidDeleteFiles(e => e.files.forEach(changed)),
        vscode.workspace.onDidRenameFiles(e => {
            for (const file of e.files) {
                changed(file.oldUri);
                changed(file.newUri);
            }
        }),
        {
            dispose() {
                disposed = true;
                clearTimeout(timer);
                pending.clear();
            }
        }
    );

    return () => {
        clearTimeout(timer);
        timer = undefined;
        pending.clear();
        updates = Promise.resolve();
        vscode.workspace.workspaceFolders?.forEach(addFolder);
    };
}

function createTreeViews(context: vscode.ExtensionContext): TreeViewProvider[] {
    Container.Log("Creating tree views.");

    return [
        registerTreeView(context, 'astView', new AstTreeViewProvider()),
        registerTreeView(context, 'hostProcessView', new HostProcessViewProvider()),
        registerTreeView(context, 'moduleView', new ModuleViewProvider()),
        registerTreeView(context, 'providerView', new ProviderViewProvider()),
        registerTreeView(context, 'quickScriptView', new QuickScriptViewProvider()),
        registerTreeView(context, 'variableView', new VariableViewProvider()),
        registerTreeView(context, 'infoView', new InfoViewProvider()),
        registerTreeView(context, 'reflectionView', new ReflectionViewProvider()),
        registerTreeView(context, 'customView', new CustomTreeViewProvider()),
        registerTreeView(context, 'historyView', new HistoryTreeViewProvider()),
        registerTreeView(context, 'sessionsView', new SessionTreeViewProvider()),
        registerTreeView(context, 'jobView', new JobTreeViewProvider())
    ];
}

function registerTreeView(context: vscode.ExtensionContext, id: string, provider: TreeViewProvider): TreeViewProvider {
    context.subscriptions.push(provider);
    context.subscriptions.push(vscode.window.createTreeView<vscode.TreeItem>(id, { treeDataProvider: provider }));

    return provider;
}
