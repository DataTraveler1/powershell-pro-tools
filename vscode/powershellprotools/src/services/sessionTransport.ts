import { randomBytes } from 'crypto';
import * as net from 'net';
import * as os from 'os';
import * as path from 'path';
import { Container } from '../container';
import VSCodeService from './vscodeService';

function endpoint(name: string) {
    return process.platform === "win32" ? `\\\\.\\pipe\\${name}` : path.join(os.tmpdir(), "CoreFxPipe_" + name);
}

// One instance belongs to one bootstrap. Old requests never follow a replacement process.
export class SessionTransport {
    readonly reverse = new VSCodeService();
    private readonly sockets = new Set<net.Socket>();
    private closed = false;
    private runspace: string;
    private logger: net.Socket;

    constructor(readonly name: string, private lost: () => void) {}

    private open(suffix = "") {
        if (this.closed) throw new Error("Session closed.");
        const socket = net.connect(endpoint(this.name + suffix));
        this.sockets.add(socket);
        socket.once("close", () => this.sockets.delete(socket));
        return socket;
    }

    async start(pid: number) {
        const deadline = Date.now() + 30000;
        while (!this.closed && Date.now() < deadline) {
            try {
                await this.connectLogger();
                break;
            } catch (error) {
                if (this.closed || !["ENOENT", "EBUSY", "ECONNREFUSED"].includes(error.code)) throw error;
                await new Promise(resolve => setTimeout(resolve, 250));
            }
        }
        if (!this.logger || this.closed) throw new Error("PowerShell did not start the session server.");
        const result = await this.request("Connect", [], 30000);
        if (result.Error || result.Data !== true) throw new Error("PowerShell could not initialize the VS Code runspace.");
        await this.confirm(pid);
    }

    private connectLogger(): Promise<void> {
        return new Promise((resolve, reject) => {
            const socket = this.open("_log");
            const timer = setTimeout(() => socket.destroy(new Error("Logger connection timed out.")), 5000);
            socket.once("connect", () => {
                clearTimeout(timer);
                this.logger = socket;
                resolve();
            });
            socket.on("data", chunk => Container.Log(Buffer.from(chunk.toString(), "base64").toString("utf8")));
            socket.on("error", reject);
            socket.once("close", () => {
                clearTimeout(timer);
                if (!this.closed && this.logger === socket) this.lost();
                reject(new Error("PowerShell logger closed."));
            });
        });
    }

    async confirm(pid: number) {
        const challenge = randomBytes(16).toString("hex");
        this.reverse.expectProbe(pid, challenge);
        const { Data, Error: failure } = await this.request("ConfirmSession", [pid, challenge], 10000);
        if (failure || !this.reverse.verifyProbe(Data) || (this.runspace && this.runspace !== Data.RunspaceInstanceId)) {
            throw new Error("PowerShell did not confirm both directions of this session.");
        }
        this.runspace = Data.RunspaceInstanceId;
    }

    request(method: string, args: any[], timeout = 30000): Promise<any> {
        return new Promise((resolve, reject) => {
            const request = Buffer.from(JSON.stringify({ method, args })).toString("base64");
            const socket = this.open();
            const timer = setTimeout(() => socket.destroy(new Error(`PowerShell request ${method} timed out.`)), timeout);
            let response = "";
            socket.setEncoding("ascii");
            socket.once("connect", () => {
                if (!this.closed) socket.write(request + "\r\n");
            });
            socket.on("error", reject);
            socket.once("close", () => {
                clearTimeout(timer);
                reject(new Error(`PowerShell closed the connection during ${method}.`));
            });
            socket.on("data", chunk => {
                if (this.closed) return;
                response += chunk;
                if (response.length > 64 * 1024 * 1024) {
                    socket.destroy(new Error("PowerShell response exceeds 64 MiB."));
                    return;
                }
                if (!response.endsWith("\n")) return;
                clearTimeout(timer);
                socket.end();
                try {
                    resolve(JSON.parse(Buffer.from(response, "base64").toString("utf8")));
                } catch (error) {
                    reject(error);
                }
            });
        });
    }

    dispose() {
        if (this.closed) return;
        this.closed = true;
        this.reverse.dispose();
        // The host watches this generation's logger for EOF, including window shutdown.
        for (const socket of this.sockets) socket.destroy();
        this.sockets.clear();
    }
}
