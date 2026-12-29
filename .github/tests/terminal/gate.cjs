// Disposable fixture. It never launches a terminal or controls another application.
const assert=require('node:assert/strict');
const path=require('node:path');
const os=require('node:os');
const esbuild=require(require.resolve('esbuild',{paths:[process.cwd()]}));
if (process.platform!=='win32'||process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') throw new Error('Fork Windows job required');
const old=process.env.EXPECT==='baseline';
const writes=[], requests=[], warnings=[], handlers={}, editors=[], connections=[];
const signal=hooks=>cb=>{hooks.push(cb);return {dispose(){}}};
const terminal=name=>({name,processId:Promise.resolve(42),sendText:text=>writes.push(name+'/'+text)});
const main=terminal('PowerShell Extension'), other=terminal('Different terminal');
const doc=id=>({document:{uri:{toString:()=>id}}});
const A=doc('A'), B=doc('B'), C=doc('C');
const bar={text:'',visible:false,show(){this.visible=true},hide(){this.visible=false}};
global.fixture={Container:{Log(){},IsInitialized:()=>true},window:{
    activeTextEditor:A,terminals:[main,other],createStatusBarItem:()=>bar,onDidChangeActiveTextEditor:signal(editors),
    showWarningMessage:text=>warnings.push(text),showErrorMessage:text=>warnings.push(text),
    showQuickPick:choices=>choices[0]
},commands:{registerCommand:(key,fn)=>handlers[key]=fn},debug:{},StatusBarAlignment:{Right:1}};
async function run(){
    const outfile=path.join(os.tmpdir(),'routing.cjs');
    await esbuild.build({stdin:{contents:[
        'export {SessionCommands} from "./src/commands/sessions";',
        'export {PowerShellService} from "./src/services/powershellservice";',
        'export {default as VSCodeService} from "./src/services/vscodeService";',
        'export {VSCodeApiDispatcher} from "./src/services/vscodeApiDispatcher";'
    ].join('\n'),resolveDir:process.cwd()},bundle:true,platform:'node',outfile,plugins:[{name:'fixture',setup(build){
        build.onResolve({filter:/^(vscode|\.\.\/container)$/},a=>({path:a.path,namespace:'shim'}));
        build.onLoad({filter:/.*/,namespace:'shim'},()=>({contents:'module.exports=global.fixture;'}));
    }}]});
    const {SessionCommands,PowerShellService,VSCodeService,VSCodeApiDispatcher}=require(outfile);
    const service=global.fixture.Container.PowerShellService=Object.create(PowerShellService.prototype);
    Object.assign(service,{generation:1,onDidChangeConnection:signal(connections),debuggers:new Set(),
        session:{terminal:main,pid:42,processId:main.processId},sessionStatus:2});
    const target={Id:1,Name:'TestA',ComputerName:'Disposable',InstanceId:'a',ConnectionId:1};
    const commands=new SessionCommands();
    commands.register({subscriptions:[]});
    const legacy=new VSCodeService();
    const api=new VSCodeApiDispatcher();
    const legacyWrite=name=>legacy.processMsg({type:'vscode.Terminal.sendText',args:{name,text:'legacy'}},()=>{});
    const generatedWrite=(index,member='sendText')=>api.dispatch({id:'1',target:{path:['window','terminals',index]},
        operation:'invoke',member,arguments:[{kind:'primitive',value:'generated'}]});
    const select=editor=>{global.fixture.window.activeTextEditor=editor;for(const cb of editors)cb(editor)};
    const command=name=>handlers['poshProTools.'+name]();
    let pending;
    service.invokeMethod=async (method,args)=>{
        if(method==='GetSessions')return {Data:[target]};
        assert.equal(method,'ExecuteEditorCommand');
        requests.push(args[0]);
        if(pending&&args[0]===pending.op){const hold=pending;pending=undefined;hold.started();return hold.response}
        return {};
    };
    function hold(op){
        let started,finish;
        const waiting=new Promise(resolve=>started=resolve);
        const response=new Promise(resolve=>finish=resolve);
        pending={op,started,response};
        return {waiting,finish};
    }
    const observed=[];
    async function writesWhile(stage){
        const before=requests.length, base=writes.length;
        const promises=[service.InsertHistory('x'),service.ReceiveJob(2),service.DebugJob(2),service.Package('x'),service.UpdateModuleVersion('x','1')];
        const results=await Promise.allSettled(promises);
        legacyWrite(main.name);
        const result=await generatedWrite('0');
        const triggered=requests.length-before, direct=writes.length-base;
        const blocked=results.filter(r=>r.status==='rejected').length;
        const item={stage,triggered,direct,blocked,success:result.success,visible:bar.visible,text:bar.text};
        observed.push(item);
        console.log(JSON.stringify(item));
        if(old){assert.equal(triggered,5);assert.equal(direct,2)}
        else{assert.equal(triggered,0);assert.equal(blocked,5);assert.equal(direct,0);assert.equal(result.success,false);assert.ok(bar.visible&&bar.text)}
        legacyWrite(other.name);
        assert.equal((await generatedWrite('1')).success,true);
        assert.equal(writes.length-base-direct,2);
    }
    await command('pinSession');
    assert.equal(commands.pins.owned.InstanceId,'a');
    const first=hold('Exit');
    select(B);
    if(!old)assert.match(bar.text,/switch/i);
    await first.waiting;
    await writesWhile('exit pending');
    first.finish({});
    await commands.pins.pending;
    assert.equal(bar.visible,false);
    const total=requests.length;
    await service.InsertHistory('ok');
    assert.equal(requests.length,total+1);
    assert.equal((await generatedWrite('0')).success,true);
    assert.equal(writes.filter(x=>x.startsWith(main.name)).length,old?3:1);
    const next=hold('Enter');
    select(A);
    await next.waiting;
    select(B);
    await writesWhile('superseded enter');
    const unwind=hold('Exit');
    next.finish({});
    await unwind.waiting;
    await writesWhile('unwind superseded entry');
    unwind.finish({Error:'unconfirmed'});
    await commands.pins.pending;
    await writesWhile('failed exit');
    select(C);
    await commands.pins.pending;
    await writesWhile('unrelated navigation after failure');
    await command('exitSession');
    assert.equal(bar.visible,false);
    await service.InsertHistory('ok');
    const stale=hold('Enter');
    select(A);
    await stale.waiting;
    ++service.generation;
    connections.forEach(cb=>cb(false));
    stale.finish({Error:'stale'});
    await new Promise(resolve=>setImmediate(resolve));
    assert.equal(bar.visible,false);
    await service.InsertHistory('ok');
    assert.equal(commands.pins.pins.size,0);
    assert.equal(commands.pins.owned,undefined);
    assert.equal(requests.filter(x=>x==='History').length,old?observed.length+3:3);
    console.log(JSON.stringify({checks:observed.length,warnings:warnings.length,mode:process.env.EXPECT,requests}));
}
const timeout=setTimeout(()=>{console.error('Stalled fixture');process.exit(1)},20000);
run().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>clearTimeout(timeout));
