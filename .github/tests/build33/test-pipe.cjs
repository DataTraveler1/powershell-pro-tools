// Exercise the real service and dispatcher with a stand-in for the VS Code host.
const assert = require('node:assert/strict');
const { once } = require('node:events');
const { createRequire } = require('node:module');
const { connect } = require('node:net');
const path = require('node:path');
const fromExtension = createRequire(path.resolve('package.json'));
const esbuild = fromExtension('esbuild');

async function main() {
    const out = path.join(process.env.RUNNER_TEMP, 'ppt-pipe-service.cjs');
    await esbuild.build({
        entryPoints: ['src/services/vscodeService.ts'],
        bundle: true, platform: 'node', format: 'cjs', outfile: out,
        plugins: [{
            name: 'host-fixture',
            setup(build) {
                build.onResolve({ filter: /^(vscode|\.\.\/container)$/ }, args => ({
                    path: args.path, namespace: 'fixture'
                }));
                build.onLoad({ filter: /.*/, namespace: 'fixture' }, args => ({
                    contents: args.path === 'vscode'
                        ? 'export const version = "fixture-version"; export const window = {terminals:[{name:"PowerShell Extension",processId:Promise.resolve(process.pid)}]};'
                        : 'export const Container = {Log() {}};'
                }));
            }
        }]
    });

    const Service = require(out).default;
    const service = new Service();
    const deadline = setTimeout(() => { console.error('Named pipe timeout'); process.exit(1); }, 12000);
    let client;
    try {
        await service.init(process.pid);
        const proof = {Protocol:1,ProcessId:process.pid,RunspaceId:5,RunspaceInstanceId:'a229f172-fd27-4105-96f7-a57a01118396',Challenge:require('crypto').randomBytes(16).toString('hex')};
        service.expectProbe(process.pid,proof.Challenge);
        const probe = connect(service.server.address());
        await once(probe,'connect');
        let confirmation = '';
        probe.setEncoding('utf8');
        probe.on('data', data => confirmation += data);
        const confirmed = once(probe,'end');
        probe.write(JSON.stringify({type:'SessionProbe',args:proof})+'!PS');
        await confirmed;
        assert.equal(confirmation,proof.Challenge);
        assert.equal(service.verifyProbe(proof),true);
        client = connect(service.server.address());
        await once(client, 'connect');
        client.setEncoding('utf8');
        let text = '';
        client.on('data', chunk => { text += chunk; });
        const end = once(client, 'end');
        client.write(JSON.stringify({ protocol: 'vscode-api', id: 'test-1', operation: 'get', member: 'version' }) + '!PS');
        await end;
        const response = JSON.parse(text);
        assert.equal(response.id, 'test-1');
        assert.equal(response.success, true);
        assert.equal(response.result.value, 'fixture-version');
        console.log('Named-pipe request and response passed with the real VS Code service and dispatcher.');
    } finally {
        clearTimeout(deadline);
        if (client) client.destroy();
        service.dispose();
    }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
