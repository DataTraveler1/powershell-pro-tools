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
        service.init();
        await once(service.server, 'listening');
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
        if (service.server) service.server.close();
    }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
