import * as vscode from 'vscode';
import { randomBytes } from 'crypto';
import { SessionTransport } from './sessionTransport';
import { startEditorServer } from './editorBootstrap';
import { PowerShellSession, resolvePowerShellSession, isCurrentPowerShellSession } from './powerShellSession';
import type { IPowerShellExtensionClient } from '../extension';
import type VSCodeService from './vscodeService';
import path = require("path");
import { Container } from '../container';
import { RapidSenseOptions } from './rapidSenseOptions';
import { FunctionDefinition, Hover, RefactorInfo, RefactorRequest, RefactorTextEdit, TextEditorState, Certificate, PSAssembly, PSType, PSMethod, PSProperty, PSField, PSNamespace, CustomTreeView, CustomTreeItem, Session, Job, Performance } from '../types';
import { load } from '../settings';

const fs = require('fs');

export enum SessionStatus {
    Initializing,
    Failed,
    Connected
}

export class PowerShellService {
    private statusBarItem: vscode.StatusBarItem;
    private sessionStatus: SessionStatus;
    private session: PowerShellSession;
    private transport: SessionTransport;
    private extension: vscode.Extension<IPowerShellExtensionClient>;
    private registration: string;
    private ready: () => void;
    private attempt: Promise<void>;
    private generation = 0;
    private inFlight = 0;
    private disposed = false;
    private readonly debuggers = new Set<string>();
    private readonly connectionChanged = new vscode.EventEmitter<boolean>();
    readonly onDidChangeConnection = this.connectionChanged.event;
    private deferred = false;
    private wakeup: ReturnType<typeof setTimeout>;
    sessionRouting?: "switching" | "failed";

    get pipeName() { return this.transport?.name; }
    get sessionId() { return this.generation; }
    get busy() { return this.inFlight > 0 || !!this.attempt; }
    get processId() {
        return this.status === SessionStatus.Connected && isCurrentPowerShellSession(this.session)
            ? this.session.pid : undefined;
    }

    get status() {
        return this.sessionStatus;
    }

    constructor(private readonly context: vscode.ExtensionContext) {
        const settings = load();
        if (settings.statusBar.statusVisibility) {
            this.statusBarItem =
                vscode.window.createStatusBarItem(
                    vscode.StatusBarAlignment.Right,
                    1);

            this.statusBarItem.command = "poshProTools.statusBarMenu";
            this.statusBarItem.show();

            context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor((textEditor) => {
                if (textEditor === undefined
                    || textEditor.document.languageId !== "powershell") {
                    this.statusBarItem.hide();
                } else {
                    this.statusBarItem.show();
                }
            }));

            context.subscriptions.push(this.statusBarItem);
        }

        this.setSessionStatus(SessionStatus.Initializing);
        // Observe replacement before asking Microsoft PowerShell to start.
        this.trackDebugger(vscode.debug.activeDebugSession);
        context.subscriptions.push(this,
            vscode.debug.onDidStartDebugSession(session => this.trackDebugger(session)),
            vscode.debug.onDidTerminateDebugSession(session => {
                this.debuggers.delete(session.id);
                if (this.deferred && !this.debuggers.size && !this.disposed) this.scheduleReconnect();
            }),
            vscode.window.onDidCloseTerminal(terminal => {
                if (terminal === this.session?.terminal) this.connectionLost(this.transport?.reverse);
            }),
            vscode.window.onDidOpenTerminal(terminal => {
                if (this.disposed || !this.ready || this.attempt) return;
                if (this.session && !isCurrentPowerShellSession(this.session)) {
                    this.connectionLost(this.transport.reverse);
                } else if (!this.session && terminal.name === "PowerShell Extension") {
                    this.scheduleReconnect();
                }
            }));
    }

    private trackDebugger(session: vscode.DebugSession) {
        if (session?.type.toLowerCase() === "powershell") this.debuggers.add(session.id);
    }

    private get debugging() {
        return this.debuggers.size > 0 || vscode.debug.activeDebugSession?.type.toLowerCase() === "powershell";
    }

    // Never initialize in the debugger's runspace. Resume after the last PowerShell debug session.
    private deferForDebugger() {
        this.deferred = this.debugging;
        if (this.deferred) Container.Log("Waiting for PowerShell debugging to finish.");
        return this.deferred;
    }

    setSessionStatus(status: SessionStatus): void {
        // Set color and icon for 'Running' by default
        let statusIconText = "$(sync) PowerShell Pro Tools";
        let statusColor = "#f3fc74";
        let toolTip = "PowerShell Pro Tools is connecting...";

        if (status === SessionStatus.Connected) {
            statusIconText = "$(link) PowerShell Pro Tools";
            statusColor = "#affc74";
            toolTip = "PowerShell Pro Tools is connected";
        } else if (status === SessionStatus.Failed) {
            statusIconText = "$(alert) PowerShell Pro Tools";
            statusColor = "#fcc174";
            toolTip = "PowerShell Pro Tools failed to connect. Check out the Output channel for PowerShell Pro Tools for more information.";
        }

        if (this.statusBarItem) {
            this.statusBarItem.color = statusColor;
            this.statusBarItem.text = statusIconText;
            this.statusBarItem.tooltip = toolTip;
        }

        const connected = this.sessionStatus === SessionStatus.Connected;
        this.sessionStatus = status;
        if (connected !== (status === SessionStatus.Connected)) {
            this.connectionChanged.fire(!connected);
        }
    }

    Connect(ready: () => void): Promise<void> {
        this.ready = ready;
        return this.Reconnect();
    }

    Reconnect(callback?: () => void, interactive = false): Promise<void> {
        if (this.disposed) return Promise.reject(new Error("Extension closed."));
        clearTimeout(this.wakeup);
        if (!this.attempt) {
            const generation = this.generation;
            const attempt = this.connect(generation, interactive).catch(error => {
                if (generation === this.generation && !this.disposed) {
                    this.retire();
                    if (this.status === SessionStatus.Initializing && this.deferForDebugger()) return;
                    this.setSessionStatus(SessionStatus.Failed);
                    Container.Log("PowerShell Pro Tools could not start. " + error);
                }
                throw error;
            }).finally(() => {
                if (this.attempt === attempt) this.attempt = undefined;
            });
            this.attempt = attempt;
        }
        return callback ? this.attempt.then(callback) : this.attempt;
    }

    private scheduleReconnect() {
        clearTimeout(this.wakeup);
        this.wakeup = setTimeout(() => {
            if (!this.disposed) this.Reconnect().catch(error => Container.Log("Reconnect failed. " + error));
        }, 350);
    }

    connectionLost(reverse: VSCodeService) {
        if (this.disposed || !this.transport || this.transport.reverse !== reverse) return;
        this.retire();
        this.setSessionStatus(SessionStatus.Initializing);
        this.scheduleReconnect();
    }

    private retire() {
        ++this.generation;
        this.inFlight = 0;
        this.attempt = undefined;
        const transport = this.transport;
        this.transport = undefined;
        this.session = undefined;
        transport?.dispose();
    }

    dispose() {
        if (this.disposed) return;
        this.disposed = true;
        this.connectionChanged.dispose();
        clearTimeout(this.wakeup);
        this.retire();
        if (this.registration) this.extension.exports.unregisterExternalExtension(this.registration);
    }

    private check(generation: number) {
        if (this.disposed || generation !== this.generation) throw new Error("Session superseded.");
    }

    private async wait<T>(operation: Thenable<T>, ms: number): Promise<T> {
        let timeout: ReturnType<typeof setTimeout>;
        try {
            return await Promise.race([operation, new Promise<never>((_, reject) => {
                timeout = setTimeout(() => reject(new Error("Timed out waiting for Microsoft PowerShell.")), ms);
            })]);
        } finally {
            clearTimeout(timeout);
        }
    }

    private async identify(generation: number, interactive: boolean): Promise<PowerShellSession> {
        if (!this.extension) {
            this.extension = vscode.extensions.getExtension<IPowerShellExtensionClient>("ms-vscode.PowerShell") ||
                vscode.extensions.getExtension<IPowerShellExtensionClient>("ms-vscode.PowerShell-Preview");
        }
        if (!this.extension) throw new Error("Install the Microsoft PowerShell extension.");
        await this.wait(this.extension.activate(), 45000);
        this.check(generation);
        const api = this.extension.exports;
        if (!this.registration) this.registration = api.registerExternalExtension("ironmansoftware.powershellprotools");
        await this.wait(api.waitUntilStarted(this.registration), 30000);
        this.check(generation);
        const until = Date.now() + 15000;
        do {
            const session = await resolvePowerShellSession(this.extension, this.registration, interactive);
            this.check(generation);
            if (session && isCurrentPowerShellSession(session)) return session;
            if (interactive) break;
            await new Promise(resolve => setTimeout(resolve, 500));
            this.check(generation);
        } while (Date.now() < until);
        throw new Error("Unable to identify the Microsoft PowerShell session. Start PowerShell, then use Show Session Menu to retry.");
    }

    private async connect(generation: number, interactive: boolean) {
        if (this.transport && this.status === SessionStatus.Connected) {
            if (isCurrentPowerShellSession(this.session)) {
                await this.transport.confirm(this.session.pid);
                this.check(generation);
                return;
            }
            this.connectionLost(this.transport.reverse);
            return;
        }

        this.setSessionStatus(SessionStatus.Initializing);
        if (this.deferForDebugger()) return;
        const session = await this.identify(generation, interactive);
        this.check(generation);
        const transport = new SessionTransport(randomBytes(16).toString("hex"),
            () => this.connectionLost(transport.reverse));
        this.transport = transport;
        this.session = session;
        await transport.reverse.init(session.pid);
        this.check(generation);
        if (this.deferForDebugger()) {
            this.retire();
            return;
        }
        if (!isCurrentPowerShellSession(session)) throw new Error("PowerShell closed before startup.");
        const relative = path.join("Modules", "PowerShellProTools.VSCode", "PowerShellProTools.VSCode.psd1");
        const packaged = path.join(this.context.extensionPath, relative);
        const bridge = fs.existsSync(packaged) ? packaged : path.join(this.context.extensionPath, "src", relative);
        if (!fs.existsSync(bridge)) throw new Error("Missing PowerShell Pro Tools host module.");
        await startEditorServer(session, bridge, transport.name);
        this.check(generation);
        if (!isCurrentPowerShellSession(session)) throw new Error("PowerShell was replaced during startup.");
        await transport.start(session.pid);
        this.check(generation);
        if (!isCurrentPowerShellSession(session)) throw new Error("PowerShell was replaced during startup.");
        this.setSessionStatus(SessionStatus.Connected);
        Container.FinishInitialize();
        this.ready();
        Container.Log("Connected to the PowerShell session.");
    }

    async InvokePowerShell(command: string): Promise<any> {
        const response = await this.invokeMethod("ExecutePowerShell", [command]);
        if (response.Error) throw new Error(response.Error);
        return response;
    }

    async invokeMethod(method: string, args: Array<any>, recover = true): Promise<any> {
        const transport = this.transport;
        if (!transport || !this.processId) {
            if (transport && this.status === SessionStatus.Connected) this.connectionLost(transport.reverse);
            throw new Error("PowerShell Pro Tools is not connected.");
        }
        ++this.inFlight;
        try {
            const timeout = method === "GenerateWinForm" || method === "InstallModule" ||
                method === "ExecuteEditorCommand" ? 600000 : 30000;
            const result = await transport.request(method, args, timeout);
            if (this.transport !== transport || !this.processId) throw new Error("PowerShell session changed.");
            return result;
        } catch (error) {
            // Delivery may already have happened. Revalidate the session for future
            // operations without replaying this request, especially a file write.
            // The host dispatches one request at a time. A short request can time
            // out behind a longer one. Probing the same busy pipe could cancel both.
            if (recover && this.transport === transport && this.inFlight === 1 && !this.attempt) {
                this.Reconnect().catch(reason => Container.Log("Session check failed. " + reason));
            }
            throw error;
        } finally {
            if (this.transport === transport) --this.inFlight;
        }
    }

    async Package(packageConfig: string): Promise<any> {
        await this.editorCommand("Package", packageConfig);
    }

    async UpdateModuleVersion(name: string, version: string) {
        await this.editorCommand("Update", name, version);
    }

    async OpenPsScriptPad(file: string): Promise<any> {
        var response = await this.invokeMethod("OpenPsScriptPad", [file]);
        return response.Data;
    }

    async InitializeRapidSense(options: RapidSenseOptions): Promise<void> {
        const response = await this.invokeMethod("InitializeRapidSense", [JSON.stringify(options)]);
        if (response.Error || response.Data !== true) throw new Error("RapidSense cache initialization failed.");
    }

    async RefreshCompletionCache(): Promise<any> {
        const response = await this.invokeMethod("RefreshCompletionCache", []);
        if (response.Error) throw new Error("RapidSense cache refresh failed.");
        return response.Data;
    }


    async InstallPoshToolsModule(): Promise<any> {
        var response = await this.invokeMethod("InstallPoshToolsModule", []);
        return response.Data;
    }

    async GetVariables(): Promise<any> {
        const settings = load();
        var response = await this.invokeMethod("GetVariables", [settings.excludeAutomaticVariables]);
        return response.Data;
    }

    async ExpandVariable(path: string): Promise<any> {
        var response = await this.invokeMethod("ExpandVariable", [path]);
        return response.Data;
    }

    async GetAst(path: string): Promise<any> {
        var response = await this.invokeMethod("ParseAst", [path]);
        return response.Data;
    }

    async GetAstByHashcode(hashcode: string): Promise<any> {
        var response = await this.invokeMethod("GetAstChildren", [hashcode]);
        return response.Data;
    }

    async GetModulePath(name: string, version: string): Promise<string> {
        return this.invokeMethod("GetModulePath", [name, version]);
    }

    async FindModuleVersion(name: string): Promise<string> {
        var response = await this.invokeMethod("FindModuleVersion", [name]);
        return response.Data;
    }

    async UninstallModule(name: string, version: string): Promise<string> {
        return await this.invokeMethod("UninstallModule", [name, version]);
    }

    async UpdateModule(name: string): Promise<string> {
        return await this.invokeMethod("UpdateModule", [name]);
    }

    async GetModules(): Promise<any> {
        var response = await this.invokeMethod("GetModules", []);
        return response.Data;
    }

    async GetProviders(): Promise<string[]> {

        var response = await this.invokeMethod("GetProviders", []);
        return response.Data;
    }

    async GetProviderDrives(provider: string): Promise<string[]> {
        var response = await this.invokeMethod("GetProviderDrives", [provider]);
        return response.Data;
    }

    async GetContainers(parent: string): Promise<any[]> {
        var result = await this.invokeMethod("GetContainers", [parent]);
        return result.Data;
    }

    async GetItems(parent: string): Promise<any[]> {
        var result = await this.invokeMethod("GetItems", [parent]);
        return result.Data;
    }

    async MeasureScript(fileName: string): Promise<any> {
        var result = await this.invokeMethod("MeasureScript", [fileName]);
        return result.Data;
    }

    private updateShow: boolean;

    async GetPSHostProcess(): Promise<any> {
        var response = await this.invokeMethod("GetPSHostProcesses", []);
        return response.Data;
    }

    async GetRunspaces(processId: number): Promise<any> {
        var response = await this.invokeMethod("GetRunspaces", [processId]);
        return response.Data;
    }

    AttachToRunspace(processId: number, runspaceId: number) {
        vscode.debug.startDebugging(vscode.workspace.workspaceFolders[0], {
            name: "PowerShell Attach",
            type: "PowerShell",
            request: "attach",
            processId,
            runspaceId
        });
    }

    async Complete(trigger: string, currentLine: string, position: number): Promise<any> {
        var response = await this.invokeMethod("Complete", [trigger, currentLine, position]);
        return response.Data;
    }

    async GenerateWinForm(codeFilePath: string, formPath: string): Promise<any> {
        const response = await this.invokeMethod("GenerateWinForm", [codeFilePath, formPath, false], false);
        if (response.Error) {
            throw new Error(response.Error);
        }
    }

    async GenerateTool(codeFilePath: string, formPath: string): Promise<any> {
        const response = await this.invokeMethod("GenerateWinForm", [codeFilePath, formPath, true], false);
        if (response.Error) {
            throw new Error(response.Error);
        }
    }

    async ShowFormDesigner(codeFilePath: string, designerFilePath: string): Promise<any> {
        await this.invokeMethod("ShowWinFormDesigner", [designerFilePath, codeFilePath]);
    }


    async ShowWpfFormDesigner(codeFilePath: string): Promise<any> {
        await this.invokeMethod("ShowWpfFormDesigner", [codeFilePath]);
    }

    async ConvertToPowerShellFromFile(fileName: string): Promise<string> {
        var result = await this.invokeMethod("ConvertToPowerShellFromFile", [fileName]);
        return result.Data;
    }

    async ConvertToPowerShell(script: string): Promise<string> {
        var result = await this.invokeMethod("ConvertToPowerShell", [script]);
        return result.Data;
    }

    async ConvertToCSharpFromFile(fileName: string): Promise<string> {
        var result = await this.invokeMethod("ConvertToCSharpFromFile", [fileName]);
        return result.Data;
    }

    async ConvertToCSharp(script: string): Promise<string> {
        var result = await this.invokeMethod("ConvertToCSharp", [script]);
        return result.Data;
    }

    async GetItemProperty(path: string): Promise<string> {
        var result = await this.invokeMethod("GetItemProperty", [path]);
        return result.Data;
    }

    async ViewItems(path: string): Promise<string> {
        var result = await this.invokeMethod("ViewItems", [path]);
        return result.Data;
    }

    async GetPowerShellProcessPath(): Promise<string> {
        var result = await this.invokeMethod("GetPowerShellProcessPath", []);
        return result.Data;
    }

    async RenameSymbol(newName: string, workspaceRoot: string, request: RefactorRequest): Promise<Array<RefactorTextEdit>> {
        return this.invokeWorkspaceMethod("RenameSymbol", [newName, workspaceRoot, JSON.stringify(request)]);
    }

    async Refactor(request: RefactorRequest): Promise<Array<RefactorTextEdit>> {
        var result = await this.invokeMethod("Refactor", [JSON.stringify(request)]);
        return result.Data;
    }

    async GetValidRefactors(request: RefactorRequest): Promise<Array<RefactorInfo>> {
        var result = await this.invokeMethod("GetValidRefactors", [JSON.stringify(request)]);
        return result.Data;
    }

    async GetHover(state: TextEditorState): Promise<Hover> {
        var result = await this.invokeMethod("GetHover", [JSON.stringify(state)]);
        return result.Data;
    }

    private async invokeWorkspaceMethod(method: string, args: Array<any>): Promise<any> {
        const result = await this.invokeMethod(method, args);
        if (result.Error) throw new Error(result.Error);
        return result.Data;
    }

    async AddWorkspaceFolder(root: string): Promise<any> {
        return this.invokeWorkspaceMethod("AddWorkspaceFolder", [root]);
    }

    async AnalyzeWorkspaceFile(file: string): Promise<any> {
        return this.invokeWorkspaceMethod("AnalyzeWorkspaceFile", [file]);
    }

    async AnalyzeWorkspaceFiles(files: string[]): Promise<void> {
        if (!files.length) return;

        const result = await this.invokeMethod("AnalyzeWorkspaceFiles", [JSON.stringify(files)]);
        // Older hosts only accept one path. Never retry an ambiguous failure as separate scans.
        if (result.Error === "Method not found: AnalyzeWorkspaceFiles") {
            for (const file of files) {
                await this.AnalyzeWorkspaceFile(file);
            }
        } else if (result.Error) {
            throw new Error(result.Error);
        }
    }

    async RemoveWorkspaceFolder(root: string): Promise<any> {
        return this.invokeWorkspaceMethod("RemoveWorkspaceFolder", [root]);
    }

    async GetFunctionDefinitions(file: string, root: string): Promise<Array<FunctionDefinition>> {
        return this.invokeWorkspaceMethod("GetFunctionDefinitions", [file, root]);
    }

    async GetCodeSigningCerts(): Promise<Array<Certificate>> {
        var result = await this.invokeMethod("GetCodeSigningCerts", []);
        return result.Data;
    }

    async SignScript(filePath: string, certificatePath: string): Promise<any> {
        var result = await this.invokeMethod("SignScript", [filePath, certificatePath]);
        return result.Data;
    }

    async GetAssemblies(): Promise<Array<PSAssembly>> {
        var result = await this.invokeMethod("GetAssemblies", []);
        return result.Data;
    }

    async GetTypes(assembly: string, parentNamespace: string): Promise<Array<PSType>> {
        var result = await this.invokeMethod("GetTypes", [assembly, parentNamespace]);
        return result.Data;
    }

    async GetNamespaces(assembly: string, parentNamespace: string): Promise<Array<PSNamespace>> {
        var result = await this.invokeMethod("GetNamespaces", [assembly, parentNamespace]);
        return result.Data;
    }

    async GetMethods(assembly: string, typeName: string): Promise<Array<PSMethod>> {
        var result = await this.invokeMethod("GetMethods", [assembly, typeName]);
        return result.Data;
    }

    async GetProperties(assembly: string, typeName: string): Promise<Array<PSProperty>> {
        var result = await this.invokeMethod("GetProperties", [assembly, typeName]);
        return result.Data;
    }

    async GetFields(assembly: string, typeName: string): Promise<Array<PSField>> {
        var result = await this.invokeMethod("GetFields", [assembly, typeName]);
        return result.Data;
    }

    async FindType(typeName: string): Promise<PSType> {
        var result = await this.invokeMethod("FindType", [typeName]);
        return result.Data;
    }

    async DecompileType(assemblyName: string, fullTypeName: string): Promise<string> {
        var result = await this.invokeMethod("DecompileType", [assemblyName, fullTypeName]);
        return result.Data;
    }

    async LoadAssembly(assemblyPath: string): Promise<void> {
        var result = await this.invokeMethod("LoadAssembly", [assemblyPath]);
        return result.Data;
    }

    async GetTreeViews(): Promise<Array<CustomTreeView>> {
        var result = await this.invokeMethod("GetTreeViews", []);
        return result.Data;
    }

    async LoadChildren(treeViewId: string, path: string): Promise<Array<CustomTreeItem>> {
        var result = await this.invokeMethod("LoadChildren", [treeViewId, path]);
        return result.Data;
    }

    async InvokeChild(treeViewId: string, path: string): Promise<void> {
        await this.invokeMethod("InvokeChild", [treeViewId, path]);
    }

    async RefreshTreeView(treeViewId: string): Promise<void> {
        await this.invokeMethod("RefreshTreeView", [treeViewId]);
    }

    async GetHistory(): Promise<Array<string>> {
        const count = vscode.workspace.getConfiguration("terminal.integrated.shellIntegration").get("history") as Number;

        var result = await this.invokeMethod("GetHistory", [count]);
        return result.Data;
    }

    async GetSessions(): Promise<Array<Session>> {
        const connection = this.sessionId;
        const result = await this.invokeMethod("GetSessions", []);
        if (result.Error || !Array.isArray(result.Data)) {
            Container.Log("PowerShell session discovery failed. " + result.Error);
            throw new Error("Could not list sessions. Return to the local PowerShell session and try again.");
        }
        return result.Data.map((session: Session) => ({ ...session, ConnectionId: connection }));
    }

    private async sessionCommand(operation: "Enter" | "Exit" | "RemoveSession", session: Session) {
        if (!session?.InstanceId || !Number.isSafeInteger(session.Id) || session.ConnectionId !== this.sessionId) {
            throw new Error("PowerShell session changed. Refresh the session list and select the session again.");
        }
        await this.editorCommand(operation, session.Id, session.InstanceId);
    }

    async EnterSession(session: Session): Promise<void> {
        await this.sessionCommand("Enter", session);
    }

    async ExitSession(owned?: Session): Promise<void> {
        if (owned !== undefined) return this.sessionCommand("Exit", owned);
        await this.editorCommand("Exit");
    }

    async RemoveSession(session: Session): Promise<void> {
        await this.sessionCommand("RemoveSession", session);
    }

    async GetJobs(): Promise<Array<Job>> {
        const connection = this.sessionId;
        const result = await this.invokeMethod("GetJobs", []);
        this.check(connection);
        if (result.Error || !Array.isArray(result.Data)) {
            Container.Log("PowerShell job discovery failed. " + result.Error);
            throw new Error("Could not list jobs. Check the PowerShell console and refresh the Jobs view.");
        }
        return result.Data.map((job: Job) => ({ ...job, ConnectionId: connection }));
    }

    private async jobCommand(operation: "DebugJob" | "RemoveJob" | "ReceiveJob" | "StopJob", job: Job) {
        // A replacement PowerShell session can reuse a job number. The host
        // checks the instance again in the editor runspace before acting.
        if (job?.ConnectionId !== this.sessionId || !Number.isSafeInteger(job.Id) || job.Id <= 0 ||
            typeof job.InstanceId !== "string" || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(job.InstanceId) ||
            job.InstanceId === "00000000-0000-0000-0000-000000000000") {
            throw new Error("PowerShell job selection is no longer valid. Refresh the Jobs view and select the job again.");
        }
        await this.editorCommand(operation, String(job.Id), job.InstanceId);
    }

    async DebugJob(job: Job): Promise<void> {
        await this.jobCommand("DebugJob", job);
    }

    async RemoveJob(job: Job): Promise<void> {
        await this.jobCommand("RemoveJob", job);
    }

    async ReceiveJob(job: Job): Promise<void> {
        await this.jobCommand("ReceiveJob", job);
    }

    async StopJob(job: Job): Promise<void> {
        await this.jobCommand("StopJob", job);
    }

    async FindModule(module: string): Promise<Array<string>> {
        var result = await this.invokeMethod("FindModule", [module]);
        return result.Data;
    }

    async InstallModule(module: string): Promise<void> {
        await this.invokeMethod("InstallModule", [module]);
    }

    async GetPerformance(): Promise<Performance> {
        var result = await this.invokeMethod("GetPerformance", [], false);
        return result.Data;
    }

    async InsertHistory(text: string) {
        await this.editorCommand("History", text);
    }

    // Never defer user input for delivery to a later prompt. Other terminals
    // are independent of the PowerShell extension's session routing.
    checkPrompt(terminal?: vscode.Terminal) {
        if (terminal && terminal !== this.session?.terminal) return;
        if (this.sessionRouting === "switching") {
            throw new Error("Wait for the PowerShell session switch to finish, then try again.");
        }
        if (this.sessionRouting === "failed") {
            throw new Error("Check the PowerShell console and select a session before sending commands.");
        }
    }

    private async editorCommand(operation: string, value: string | number = "", version = "") {
        if (!this.processId) throw new Error("PowerShell Pro Tools is not connected.");
        if (this.debugging) throw new Error("Wait for PowerShell debugging to finish.");
        if (operation !== "Enter" && operation !== "Exit") this.checkPrompt();
        const args = [operation, value, version, Date.now() + 10000];
        const result = await this.invokeMethod("ExecuteEditorCommand", args, false);
        if (result.Error) {
            Container.Log("Editor command failed. " + result.Error);
            throw new Error("PowerShell could not complete the command. Check the console and PowerShell Pro Tools output.");
        }
    }
}
