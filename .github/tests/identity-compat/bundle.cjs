const esbuild = require(require.resolve('esbuild', {paths:[process.cwd()]}));
const path = require('node:path');
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw Error('Windows Actions only');
esbuild.build({
    entryPoints:['src/services/powershellservice.ts','src/services/powerShellSession.ts'],
    outdir:path.join(process.env.RUNNER_TEMP,'probes'), platform:'node', format:'cjs', target:'node18', bundle:true,
    plugins:[{
        name:'record-dispatch',
        setup(build) {
            build.onResolve({filter:/^vscode$/},()=>({path:'./adapter.js',external:true}));
            build.onResolve({filter:/^\.\/sessionTransport$/},()=>({path:'./adapter.js',external:true}));
            build.onResolve({filter:/^\.\.\/container$/},()=>({path:'./adapter.js',external:true}));
        }
    }]
}).catch(error=>{console.error(error);process.exitCode=1;});
