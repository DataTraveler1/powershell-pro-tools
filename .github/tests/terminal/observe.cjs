// Expose the existing service for runner-only RPCs with an explicit expires argument.
const fs = require('node:fs');
const esbuild = require(require.resolve('esbuild', {paths:[process.cwd()]}));
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw new Error('Fork CI only');
esbuild.build({
    entryPoints:['src/extension.ts'], bundle:true, external:['vscode'], platform:'node',
    format:'cjs', target:'node12', outfile:process.argv[2],
    plugins:[{
        name:'observe',
        setup(build) {
            build.onLoad({filter:/[\\/]src[\\/]extension\.ts$/}, args=>{
                let contents=fs.readFileSync(args.path,'utf8');
                const activate='export async function activate(';
                if (!contents.includes(activate)) throw new Error('Check activation observer');
                contents=contents.replace(activate,'async function activateProduct(');
                contents+='\nexport async function activate(context) { await activateProduct(context); return Container.PowerShellService; }\n';
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(e=>{console.error(e); process.exitCode=1;});
