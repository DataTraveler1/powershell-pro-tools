// Observe the real command, status object and RPC result categories without changing activation.
const path = require('node:path');
const fs = require('node:fs');
const esbuild = require(require.resolve('esbuild',{paths:[process.cwd()]}));
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw new Error('Fork CI only');
function once(value, before, after) {
    if (value.split(before).length !== 2) throw new Error('Review observation point');
    return value.replace(before,()=>after);
}
esbuild.build({
    entryPoints:['src/extension.ts'],bundle:true,external:['vscode'],platform:'node',
    format:'cjs',target:'node12',outfile:process.argv[2],
    plugins:[{
        name:'observe',
        setup(build) {
            build.onLoad({filter:/[\\/](extension|container|powershellservice)\.ts$/}, args=>{
                let contents=fs.readFileSync(args.path,'utf8');
                if (path.basename(args.path) === 'extension.ts') {
                    contents=once(contents,'export async function activate(','async function activateProduct(');
                    contents += [
                        '\nexport async function activate(context) {',
                        '  await activateProduct(context);',
                        '  return { service:Container.PowerShellService,',
                        '      feature:Container._commands.find(item=>"rapidSenseEnabled" in item),',
                        '      rpc:Container.observations };',
                        '}'
                    ].join('\n');
                } else if (path.basename(args.path) === 'container.ts') {
                    const anchor='static Log(msg: string) {';
                    contents=once(contents,anchor,[
                        'static observations={calls:[],disableError:0,enableError:0,powerShellErrors:0};',
                        anchor,
                        'if (/Error executing PowerShell/i.test(msg)) {',
                        '  this.observations.powerShellErrors++;',
                        '  if (/DisablePsesIntelliSense/i.test(msg)) this.observations.disableError++;',
                        '  else if (/EnablePsesIntelliSense/i.test(msg)) this.observations.enableError++;',
                        '}'
                    ].join('\n'));
                } else {
                    const anchor='const result = await transport.request(method, args, timeout);';
                    contents=once(contents,anchor,[
                        anchor,
                        'if (["InitializeRapidSense","DisablePsesIntelliSense","EnablePsesIntelliSense","RefreshCompletionCache","Complete"].includes(method)) {',
                        '  Container.observations.calls.push({method, error:!!result.Error, ok:result.Data===true,',
                        '      bracket:args[0]==="[",count:Array.isArray(result.Data)?result.Data.length:0,',
                        '      array:Array.isArray(result.Data), missing:result.Data==null});',
                        '}'
                    ].join('\n'));
                }
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(()=>{console.error('Observation build failed');process.exitCode=1;});
