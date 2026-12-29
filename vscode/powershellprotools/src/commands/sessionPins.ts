import * as vscode from 'vscode';
import type { PowerShellService } from '../services/powershellservice';
import type { Session } from '../types';

export class SessionPins implements vscode.Disposable {
    private readonly pins = new Map<string, Session>();
    private readonly listeners: vscode.Disposable[];
    private owner?: { file: string, session: Session };
    private pending = Promise.resolve();
    private switching = 0;
    private failed = false;
    private selection = 0;
    private disposed = false;

    constructor(private readonly service: PowerShellService, private readonly show: (session?: Session) => void) {
        this.listeners = [
            service.onDidChangeConnection(() => this.reset()),
            vscode.window.onDidChangeActiveTextEditor(editor => {
                // A switch can briefly clear the editor before reporting the next file.
                if (!editor) return;
                ++this.selection;
                this.route(editor).catch(() => {
                    void vscode.window.showWarningMessage(
                        "Could not switch the pinned PowerShell session. Check the active console before running commands.");
                });
            })
        ];
    }

    get revision() { return this.selection; }
    get owned() { return this.owner?.session; }

    private release() {
        this.owner = undefined;
        this.refresh();
    }

    private refresh() {
        this.service.sessionRouting = this.switching ? "switching" : this.failed ? "failed" : undefined;
        this.show(this.owned);
    }

    // A successful session picker query is executed on the local editor runspace.
    confirmLocal() {
        if (!this.switching && !this.owner && this.failed) {
            this.failed = false;
            this.refresh();
        }
    }

    private reset() {
        ++this.selection;
        this.pins.clear();
        this.switching = 0;
        this.failed = false;
        this.release();
        this.pending = Promise.resolve();
    }

    dispose() {
        this.disposed = true;
        this.listeners.forEach(item => item.dispose());
        this.reset();
    }

    // Explicit actions share the queue with navigation. A failed operation rejects
    // its own caller without blocking future work or replaying the failed command.
    private enqueue(action: (valid: () => boolean) => Promise<boolean | void>, routing = false): Promise<void> {
        const generation = this.service.sessionId;
        const valid = () => !this.disposed && this.service.sessionId === generation && !!this.service.processId;
        // Mark the prompt synchronously, before a command can overtake this
        // editor event. Keep the guard across both legs and superseding events.
        if (!valid()) return Promise.resolve();
        if (routing) {
            ++this.switching;
            this.refresh();
        }
        const operation = this.pending.then(async () => {
            if (!valid()) return;
            try {
                const confirmed = await action(valid);
                if (confirmed && valid()) this.failed = false;
            } catch (error) {
                if (routing && valid()) this.failed = true;
                throw error;
            } finally {
                if (routing && valid()) {
                    --this.switching;
                    this.refresh();
                }
            }
        });
        this.pending = operation.catch(() => {});
        return operation;
    }

    private async leaveOwned() {
        const session = this.owned;
        if (!session) return;
        this.release();
        // The host checks this identity on the editor thread before popping.
        await this.service.ExitSession(session);
    }

    private route(editor: vscode.TextEditor, selected?: Session) {
        const revision = this.selection;
        const file = editor.document.uri.toString();
        if (!selected && !this.owned && !this.switching && !this.pins.has(file)) return Promise.resolve();
        return this.enqueue(async valid => {
            const current = () => valid() && revision === this.selection && vscode.window.activeTextEditor === editor;
            if (!current() || (this.failed && !selected)) return;
            const target = selected || this.pins.get(file);
            if (this.owned) await this.leaveOwned();
            if (!target || !current()) return true;

            try {
                await this.service.EnterSession(target);
            } catch (error) {
                if (valid()) this.pins.delete(file);
                throw error;
            }
            if (!valid()) return;
            // A newer editor event may have arrived during Enter. Retain ownership
            // so the latest queued selection can unwind this exact child.
            this.owner = { file, session: target };
            this.pins.set(file, target);
            return true;
        }, true);
    }

    pin(editor: vscode.TextEditor, session: Session) {
        return this.route(editor, session);
    }

    unpin(editor: vscode.TextEditor) {
        const file = editor.document.uri.toString();
        return this.enqueue(async () => {
            this.pins.delete(file);
            // Leave the interactive session with the user. A later tab switch
            // must not exit a session they have taken over or entered manually.
            if (this.owner?.file === file) this.release();
        });
    }

    enter(session: Session) {
        return this.enqueue(async valid => {
            // An old session-tree item cannot displace a current pin.
            if (this.owned && session.ConnectionId === this.service.sessionId) await this.leaveOwned();
            if (!valid()) return;
            await this.service.EnterSession(session);
            return true;
        }, true);
    }

    exit() {
        return this.enqueue(async valid => {
            await this.service.ExitSession();
            if (valid()) this.release();
            return true;
        }, true);
    }

    remove(session: Session) {
        return this.enqueue(async valid => {
            await this.service.RemoveSession(session);
            if (!valid()) return;
            for (const [file, pin] of this.pins) {
                if (pin.InstanceId === session.InstanceId) this.pins.delete(file);
            }
            if (this.owned?.InstanceId === session.InstanceId) this.release();
        });
    }
}
