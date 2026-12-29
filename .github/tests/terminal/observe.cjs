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
                    // Extension.exports is the activation result, not the CommonJS module.
                    const activate='export async function activate(';
                    if (!contents.includes(activate)) throw new Error('Check activation observer');
                    contents=contents.replace(activate,'async function activateProduct(');
                    contents += '\nexport async function activate(context) { await activateProduct(context); return {fixtureService:()=>Container.PowerShellService}; }\n';
                } else if (path.basename(args.path) === 'sessionTransport.ts') {
                    const anchor='async confirm(pid: number) {';
                    if (!contents.includes(anchor)) throw new Error('Check challenge observer');
                    contents=contents.replace(anchor,anchor+'\nthis.countConfirm = (this.countConfirm || 0) + 1;');
                    const connect='const result = await this.request("Connect", [], 30000);';
                    if (contents.includes(connect)) contents=contents.replace(connect,connect+
                        '\nthis.probeHandshake = {connect:result.Data === true, error:!!result.Error, module:/import|manifest/i.test(result.Error), runspace:/runspace/i.test(result.Error), scheduler:/scheduler/i.test(result.Error)};');
                } else {
                    const fault='Container.Log("PowerShell Pro Tools could not start. " + error);';
                    if(!contents.includes(fault)) throw new Error('Missing startup observer');
                    contents=contents.replace(fault,'this.problem=String(error);'+fault);
                    const retired='const transport = this.transport;\n        this.transport = undefined;';
                    contents=contents.replace(/\r\n/g,'\n').replace(retired,
                        'const transport = this.transport;\nif (transport) this.probeLast = {boot:transport.probeHandshake, challenges:transport.countConfirm || 0};\nthis.transport = undefined;');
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
