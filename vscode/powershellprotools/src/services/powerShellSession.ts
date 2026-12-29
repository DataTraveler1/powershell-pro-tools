import { promises as fs } from 'fs';
import * as path from 'path';
import * as vscode from 'vscode';
import type { IPowerShellExtensionClient } from '../extension';

export interface PowerShellSession {
    readonly terminal: vscode.Terminal;
    readonly pid: number;
    readonly exePath: string;
    readonly processId: Thenable<number | undefined>;
}

export function isCurrentPowerShellSession(session: PowerShellSession): boolean {
    // VS Code replaces this promise when reusing a terminal for a different process.
    return !!session && vscode.window.terminals.indexOf(session.terminal) >= 0 &&
        !session.terminal.exitStatus && session.terminal.processId === session.processId;
}

async function bounded<T>(task: Thenable<T>): Promise<T | undefined> {
    let timer: ReturnType<typeof setTimeout>;
    try {
        return await Promise.race([task, new Promise<undefined>(resolve => {
            timer = setTimeout(() => resolve(undefined), 3000);
        })]);
    } catch {
        return undefined;
    } finally {
        clearTimeout(timer);
    }
}

function samePath(left: string, right: string): boolean {
    return !!left && !!right && path.isAbsolute(left) && path.isAbsolute(right) && path.relative(left, right) === '';
}

// Microsoft's process.ts starts the PSES console and, separately, a temporary
// debug terminal. Inspect only the expected launch fields, never terminal text.
function consoleLaunch(terminal: vscode.Terminal, exe: string, modulePath: string, sessions: string, log: string) {
    const options = (terminal as vscode.Terminal & {
        creationOptions?: vscode.TerminalOptions & { isTransient?: boolean };
    }).creationOptions;
    if (!options || 'pty' in options || options.name !== 'PowerShell Extension' ||
        options.isTransient !== true || !samePath(options.shellPath, exe)) return;

    const args = options.shellArgs;
    if (!Array.isArray(args) || args.length < 2) return;
    const flag = args[args.length - 2];
    const value = args[args.length - 1];
    const command = flag === '-Command' ? value :
        flag === '-EncodedCommand' ? Buffer.from(value, 'base64').toString('utf16le') : '';
    const module = /^Import-Module '((?:[^']|'')+)'; Start-EditorServices /.exec(command);
    if (!module || !samePath(module[1].replace(/''/g, "'"), modulePath) ||
        !command.includes("-HostProfileId 'Microsoft.VSCode'") || /-DebugServiceOnly\b/.test(command)) return;

    const files = / -LogPath '((?:[^']|'')+)' -SessionDetailsPath '((?:[^']|'')+)' /.exec(command);
    if (!files || (log && !samePath(files[1].replace(/''/g, "'"), log))) return;
    const file = files[2].replace(/''/g, "'");
    const name = /^PSES-VSCode-(\d+)-\d{6}\.json$/.exec(path.basename(file));
    if (name && name[1] === process.env.VSCODE_PID && samePath(path.dirname(file), sessions)) return file;
}

async function regularFile(file: string): Promise<boolean> {
    const stat = await bounded(fs.lstat(file));
    return !!stat && stat.isFile();
}

export async function resolvePowerShellSession(
    extension: vscode.Extension<IPowerShellExtensionClient>, id: string, interactive = false
): Promise<PowerShellSession | undefined> {
    if (!extension?.isActive || !/^ms-vscode\.powershell(-preview)?$/i.test(extension.id)) return;
    const api = extension.exports as IPowerShellExtensionClient & { getLogUri?(): vscode.Uri };
    const details = await bounded(api.getPowerShellVersionDetails(id));
    if (!details?.exePath) return;
    const modulePath = path.join(extension.extensionPath, 'modules', 'PowerShellEditorServices', 'PowerShellEditorServices.psd1');
    const sessions = path.join(api.getStorageUri().fsPath, 'sessions');
    const log = api.getLogUri?.().fsPath;
    const launch = (terminal: vscode.Terminal) =>
        !terminal.exitStatus && consoleLaunch(terminal, details.exePath, modulePath, sessions, log);
    async function hasEvidence({ terminal, pid }: PowerShellSession): Promise<boolean> {
        const file = launch(terminal);
        if (!file) return false;
        // PSES StartEditorServicesCommand writes a PID-named file in the
        // extension's per-window log directory. Check only file metadata.
        const marker = log && path.join(log, 'StartEditorServices-' + pid + '.log');
        const [live, recorded] = await Promise.all([regularFile(file), marker && regularFile(marker)]);
        return live && (!marker || recorded);
    }

    const observed = new Map<vscode.Terminal, Thenable<number | undefined>>();
    const candidates = await Promise.all(vscode.window.terminals.filter(launch).map(async terminal => {
        const processId = terminal.processId;
        observed.set(terminal, processId);
        const pid = await bounded(processId);
        if (!Number.isSafeInteger(pid) || pid <= 0) return;
        const session = { terminal, pid, processId, exePath: details.exePath };
        if (await hasEvidence(session)) return session;
    }));
    const current = candidates.filter(isCurrentPowerShellSession);
    let selected = log && current.length === 1 ? current[0] : undefined;
    if (!selected && interactive && current.length) {
        // Older extension releases don't expose getLogUri. Never choose by name
        // or remember a user's choice across a change of process.
        const choice = await vscode.window.showQuickPick(current.map(session => ({
            label: 'PowerShell Extension (PID ' + session.pid + ')',
            session
        })), { placeHolder: 'Choose the Microsoft PowerShell session to start Pro Tools in, or cancel' });
        selected = choice?.session;
    }

    // A restart can retire the session file before VS Code closes its terminal,
    // or introduce a competing process while a PID or user choice is pending.
    if (!selected || !await hasEvidence(selected) || !isCurrentPowerShellSession(selected)) return;
    if (vscode.window.terminals.some(t => launch(t) && observed.get(t) !== t.processId)) return;
    return selected;
}
