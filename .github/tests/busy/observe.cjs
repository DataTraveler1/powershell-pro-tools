// Build a runner-only observer with the real service, transport and sendText.
const fs = require('node:fs');
const path = require('node:path');
const esbuild = require(require.resolve('esbuild',{paths:[process.cwd()]}));
if (process.env.GITHUB_ACTIONS!=='true' || process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') throw Error('Fork CI only');
function replace(text,before,after) {
    if (text.split(before).length!==2) throw Error('Unexpected observation site');
    return text.replace(before,()=>after);
}
esbuild.build({
    entryPoints:['src/extension.ts'],bundle:true,external:['vscode'],platform:'node',
    format:'cjs',target:'node12',outfile:process.argv[2],
    plugins:[{name:'observe',setup(build) {
        build.onLoad({filter:/[\\/](extension|powershellservice)\.ts$/},args=>{
            let contents=fs.readFileSync(args.path,'utf8');
            if(path.basename(args.path)==='extension.ts') {
                contents=replace(contents,'export async function activate(','async function startCandidate(');
                contents+='\nexport async function activate(context) { await startCandidate(context); return Container.PowerShellService; }\n';
            } else {
                if(contents.includes('.sendText('))throw Error('Unexpected console input');
                for(const [site,target] of [
                    ['await startEditorServer(session, bridge, transport.name);','session,"bootstrap"'],
                    ['const result = await this.invokeMethod("ExecuteEditorCommand", [command], false);','this.session,"command"']
                ])contents=replace(contents,site,'this.record('+target+');'+site);
                const fault='Container.Log("PowerShell Pro Tools could not start. " + error);';
                contents=replace(contents,fault,'this.problem=String(error);'+fault);
                const anchor='    private statusBarItem: vscode.StatusBarItem;';
                contents=replace(contents,anchor,anchor+
                    '\n    readonly events=[];\n'+
                    '    private record(session,kind) {\n'+
                    '        const proof=path.join(this.context.extensionPath,"verified.pid");\n'+
                    '        if (!fs.existsSync(proof) || Number(fs.readFileSync(proof,"utf8"))!==session.pid ||\n'+
                    '            !isCurrentPowerShellSession(session) || vscode.window.terminals.length!==1 || vscode.debug.activeDebugSession) throw Error("Fixture refused target");\n'+
                    '        this.events.push({kind,at:Date.now(),pid:session.pid});\n'+
                    '    }\n');
            }
            return {contents,loader:'ts'};
        });
    }}]
}).catch(()=>{console.error('Observation build failed');process.exitCode=1;});
