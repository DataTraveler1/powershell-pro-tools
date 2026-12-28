// Runner-only observability. Keep the activation body, pairing and transport unchanged.
const fs = require('node:fs');
const path = require('node:path');
const esbuild = require(require.resolve('esbuild', {paths:[process.cwd()]}));
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw new Error('Fork CI only');

esbuild.build({
    entryPoints:['src/extension.ts'], bundle:true, external:['vscode'], platform:'node',
    format:'cjs', target:'node12', outfile:process.argv[2],
    plugins:[{
        name:'observe',
        setup(build) {
            build.onLoad({filter:/[\\/](extension|powershellservice|sessionTransport)\.ts$/}, args=>{
                let contents=fs.readFileSync(args.path,'utf8');
                if (path.basename(args.path) === 'extension.ts') {
                    if (!contents.includes('Container.initialize(context, service)')) throw new Error('Check service observer');
                    contents += '\nexport function fixtureService() { return Container.PowerShellService; }\n';
                } else if (path.basename(args.path) === 'sessionTransport.ts') {
                    const anchor='async confirm(pid: number) {';
                    if (!contents.includes(anchor)) throw new Error('Check challenge observer');
                    contents=contents.replace(anchor,anchor+'\nthis.countConfirm = (this.countConfirm || 0) + 1;');
                } else {
                    for (const name of ['AddWorkspaceFolder','AnalyzeWorkspaceFiles']) {
                        const declaration = new RegExp('async ' + name + '\\([^\\n]+?\\{','g');
                        if ((contents.match(declaration) || []).length !== 1) throw new Error('Check workspace observer');
                        contents=contents.replace(declaration, s => s + '\nthis.count' + name + ' = (this.count' + name + ' || 0) + 1;');
                    }
                }
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(()=>{console.error('Observation build failed'); process.exitCode=1;});
