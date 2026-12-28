// Separate, runner-only diagnostic bundle. Keep the original activation and service on disk.
const fs = require('node:fs');
const path = require('node:path');
const esbuild = require(require.resolve('esbuild', { paths: [process.cwd()] }));
if (process.env.GITHUB_ACTIONS !== 'true') throw new Error('Hosted diagnostics only');
function replace(source, before, after) {
    if (source.split(before).length !== 2) throw new Error('Unexpected diagnostic site');
    return source.replace(before, () => after);
}
esbuild.build({
    entryPoints: ['src/extension.ts'], bundle: true, external: ['vscode'], platform: 'node',
    format: 'cjs', target: 'node12', outfile: process.argv[2],
    plugins: [{
        name: 'inspect-session',
        setup(build) {
            build.onLoad({filter: /[\\/](extension|powershellservice)\.ts$/}, args => {
                let contents = fs.readFileSync(args.path, 'utf8');
                if (path.basename(args.path) === 'extension.ts') {
                    contents = replace(contents, 'if (persistentSessions) {', 'if (false) {');
                    contents = replace(contents, 'await finishActivation(context);', 'await finishActivation(context); return service;');
                } else {
                    contents = replace(contents, 'await this.invokeMethodWithRetry("Connect", []);',
                        'this.observedConnect = await this.invokeMethodWithRetry("Connect", []);');
                    contents = replace(contents, 'var result = await this.invokeMethod("AddWorkspaceFolder", [root]);',
                        'this.observedAdds = (this.observedAdds || 0) + 1; var result = await this.invokeMethod("AddWorkspaceFolder", [root]);');
                }
                return { contents, loader: 'ts' };
            });
        }
    }]
}).catch(err => { console.error(err); process.exitCode = 1; });
