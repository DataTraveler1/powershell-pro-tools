// Observe the service and pin state in a separate runner-only bundle. The
// only replaced operation is the interactive choice from a one-item list.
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
                if (path.basename(args.path) === 'extension.ts') {
                    const activate='export async function activate(';
                    if (!contents.includes(activate)) throw new Error('Check activation observer');
                    contents=contents.replace(activate,'async function activateProduct(');
                    contents += '\nexport async function activate(context) { await activateProduct(context); return {service:Container.PowerShellService,pin:Container._commands.find(c=>c.pins?.pins instanceof Map)}; }\n';
                } else {
                    const picker="vscode.window.showQuickPick(choices, { placeHolder: 'Select the PowerShell session for this document' })";
                    if (!contents.includes(picker)) throw new Error('Check pin picker');
                    contents=contents.replace(picker,'Promise.resolve(choices.length === 1 ? choices[0] : undefined)');
                }
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(e=>{console.error(e); process.exitCode=1;});
