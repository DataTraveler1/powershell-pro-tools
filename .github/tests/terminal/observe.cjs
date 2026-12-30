// Test-only observer. Follow actual editor events and command requests. Choose
// the specified item from the real session list without interacting with the UI.
const fs=require('node:fs');
const path=require('node:path');
const esbuild=require(require.resolve('esbuild',{paths:[process.cwd()]}));
if (process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') throw new Error('Fork CI only');
function replace(source,anchor,replacement) {
    if (source.split(anchor).length!==2) throw new Error('Check observer anchor '+anchor);
    return source.replace(anchor,()=>replacement);
}
esbuild.build({
    entryPoints:['src/extension.ts'], bundle:true, external:['vscode'], platform:'node',
    format:'cjs', target:'node12', outfile:process.argv[2],
    plugins:[{
        name:'observe-pin',
        setup(build) {
            build.onLoad({filter:/[\\/](extension|sessions|sessionPins|sessionTransport)\.ts$/},args=>{
                let contents=fs.readFileSync(args.path,'utf8');
                const file=path.basename(args.path);
                if(file==='extension.ts'){
                    contents=replace(contents,'export async function activate(','async function activateProduct(');
                    contents+='\nimport { repeatFixture } from "./commands/sessionPins";\n'+
                        'export async function activate(context) { await activateProduct(context); return {repeatFixture,fixtureService:()=>Container.PowerShellService}; }\n';
                }else if(file==='sessionTransport.ts'){
                    const anchor='async confirm(pid: number) {';
                    contents=replace(contents,anchor,anchor+'\nthis.countConfirm=(this.countConfirm||0)+1;');
                }else if(file==='sessions.ts'){
                    contents=replace(contents,"vscode.window.showQuickPick(choices, { placeHolder: 'Select the PowerShell session for this document' })",'repeatFixture.pick(choices)');
                    const anchor='this.pins = new SessionPins(service, session => this.show(session));';
                    contents=replace(contents,anchor,anchor+' repeatFixture.owner=this;');
                    contents=contents.replaceAll('this._statusBarItem.show();','this._statusBarItem.show(); repeatFixture.visible=true;')
                        .replaceAll('this._statusBarItem.hide();','this._statusBarItem.hide(); repeatFixture.visible=false;');
                    contents+='\nimport { repeatFixture } from "./sessionPins";\n';
                }else if(file==='sessionPins.ts'){
                    contents=replace(contents,'vscode.window.onDidChangeActiveTextEditor(','repeatFixture.listen(');
                    contents+=[
                        'export const repeatFixture:any={',
                        '  next:null,visible:false,registrations:0,pending:0,log:()=>{},',
                        '  async pick(choices){',
                        '    const options=choices.map(x=>({name:x.label,id:x.session.Id,description:x.description}));',
                        '    const found=choices.filter(c=>c.session.Id===this.next);',
                        '    this.log("pick",{options,desired:this.next,found:found.length});',
                        '    if (this.next===null) return undefined;',
                        '    if (found.length!==1) throw new Error("Missing or ambiguous session choice");',
                        '    if (this.wait) await this.wait;',
                        '    return found[0];',
                        '  },',
                        '  listen(cb){',
                        '    const listener=++this.registrations;',
                        '    this.log("registered",{listener});',
                        '    return vscode.window.onDidChangeActiveTextEditor(editor=>{',
                        '      this.pending++;',
                        '      this.log("callback",{listener,file:editor?.document.uri.path.split("/").pop()});',
                        '      const result=cb(editor);',
                        '      Promise.resolve(result).then(()=>{this.pending--;this.log("resolved",{listener});},',
                        '        error=>{this.pending--;this.log("rejected",{listener,message:String(error.message||error).slice(0,140)});});',
                        '      return result;',
                        '    });',
                        '  }',
                        '};'
                    ].join('\n');
                }
                return {contents,loader:'ts'};
            });
        }
    }]
}).catch(e=>{console.error(e.message);process.exitCode=1;});
