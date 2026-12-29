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
            build.onLoad({filter:/[\\/](extension|sessions)\.ts$/}, args=>{
                let contents=fs.readFileSync(args.path,'utf8');
                if (path.basename(args.path)==='extension.ts') {
                    const activate='export async function activate(';
                    if (!contents.includes(activate)) throw new Error('Check activation observer');
                    contents=contents.replace(activate,'async function activateProduct(');
                    contents += '\nexport async function activate(context) { await activateProduct(context); return {fixtureService:()=>Container.PowerShellService, fixtureSessions:()=>Container._commands.find(c=>c.pins?.pins instanceof Map)}; }\n';
                } else if (args.path.endsWith(path.join('commands','sessions.ts'))) {
                    // Supply only the named local selection. Keep the real registered pin command,
                    // editor-change handler, service, transport and host scheduling unchanged.
                    const picker="await vscode.window.showQuickPick(choices, { placeHolder: 'Select the PowerShell session for this document' })";
                    if (!contents.includes(picker)) throw new Error('Check session picker');
                    contents=contents.replace(picker,'await Promise.resolve(choices.find(choice=>choice.label===this.fixtureSelection))');
                }
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(()=>{console.error('Observation build failed'); process.exitCode=1;});
