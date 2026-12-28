const assert = require('node:assert/strict');
const esbuild = require(require.resolve('esbuild',{paths:[process.cwd()]}));
const path = require('node:path');
const fs = require('node:fs');
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw Error('Hosted Windows only');
const directory = fs.mkdtempSync(path.join(process.env.RUNNER_TEMP,'targeting-'));
const observed = [];
const name = 'PowerShell Extension';
const notices = [];
const window = {terminals:[],showErrorMessage(message) {notices.push(message);return Promise.resolve(undefined);}};
global.editor = {window,debug:{},Container:{Log(){}}};
function terminal(index, label) {
    return {name:label, processId:Promise.resolve(index),sendText(){observed.push(index);}};
}
async function run() {
    await esbuild.build({
        entryPoints:['src/services/vscodeService.ts','src/services/powershellservice.ts'],
        platform:'node',bundle:true,format:'cjs',target:'node12',outdir:directory,
        plugins:[{name:'observe',setup(build){
            build.onResolve({filter:/^(vscode|\.\.\/container)$/},()=>({path:'editor',namespace:'test'}));
            build.onLoad({filter:/.*/,namespace:'test'},()=>({contents:'module.exports = global.editor;'}));
        }}]
    });
    const Bridge = require(path.join(directory,'vscodeService.js')).default;
    const {PowerShellService,SessionStatus} = require(path.join(directory,'powershellservice.js'));
    const bridge = new Bridge();
    const main = terminal(10,name);
    const bystander = terminal(11,name.toLowerCase());
    function dispatch(label, terminals) {
        window.terminals = terminals;
        observed.length = 0;
        let replies = 0;
        bridge.processMsg({type:'vscode.Terminal.sendText',args:{name,text:'fixture',addNewLine:false}},()=>replies++);
        console.log(label,'requests',observed.slice(),'replies',replies);
        assert.equal(replies,1);
        return observed.slice();
    }
    assert.deepEqual(dispatch('unique',[main]),[10]);
    assert.deepEqual(dispatch('absent',[]),[]);
    assert.deepEqual(dispatch('duplicate',[bystander,main]),[]);
    assert.deepEqual(dispatch('reversed',[main,bystander]),[]);
    assert.deepEqual(dispatch('identical',[main,terminal(13,name)]),[]);
    assert.deepEqual(dispatch('expired',[{...bystander,exitStatus:{code:0}},main]),[10]);
    assert.deepEqual(dispatch('case-insensitive unique',[bystander]),[11]);
    assert.equal(notices.length,4);
    assert.equal(notices.filter(n=>n.includes('More than one')).length,3);
    window.terminals = [bystander,main];
    const service = Object.assign(Object.create(PowerShellService.prototype),{
        sessionStatus:SessionStatus.Connected,session:{terminal:main,pid:10,processId:main.processId},debuggers:new Set()
    });
    for (const debugging of [false,true]) {
        observed.length=0;
        global.editor.debug.activeDebugSession = debugging ? {type:'PowerShell'} : undefined;
        if (debugging) assert.throws(()=>service.SendTerminalCommand('fixture',false),/debugging/);
        else service.SendTerminalCommand('fixture',false);
        console.log('connected debugging',debugging,'requests',observed.slice());
        assert.deepEqual(observed,debugging?[]:[10]);
    }
    global.editor.debug.activeDebugSession = {type:'other'};
    service.trackDebugger({type:'powershell',id:'pending'});
    assert.throws(()=>service.SendTerminalCommand('fixture',false),/debugging/);
    service.debuggers.clear();
    service.SendTerminalCommand('fixture',false);
    assert.deepEqual(observed,[10]);
    main.processId=Promise.resolve(12);
    observed.length=0;
    assert.throws(()=>service.SendTerminalCommand('fixture',false));
    assert.deepEqual(observed,[]);
    console.log('Reused terminal rejected');
}
run().catch(e=>{console.error(e);process.exitCode=1;});
