// Expose a reference for the two service-driven cases. The activation test uses the normal bundle.
const fs = require('node:fs');
const esbuild = require(require.resolve('esbuild',{paths:[process.cwd()]}));
if (process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
    process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') throw new Error('Wrong runner');
esbuild.build({
    entryPoints:['src/extension.ts'], bundle:true, external:['vscode'], platform:'node',
    format:'cjs', target:'node12', outfile:process.argv[2],
    plugins:[{name:'observe', setup(build){
        build.onLoad({filter:/[\\/]extension\.ts$/},args=>{
            const source=fs.readFileSync(args.path,'utf8');
            const activation='export async function activate(';
            if(!source.includes(activation)) throw new Error('Missing activation');
            const contents=source.replace(activation,'async function activateProduct(')+
              '\nexport async function activate(context) {await activateProduct(context);return {fixtureService:()=>Container.PowerShellService};}\n';
            return {contents,loader:'ts'};
        });
    }}]
}).catch(()=>{console.error('Observer build failed');process.exitCode=1;});
