'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const {setTimeout: wait} = require('node:timers/promises');
const {once} = require('node:events');
const net = require('node:net');
const report = {};
const until = async check => {for(let i=0;i<100;i++){if(check())return; await wait(25);}throw Error('Timeout '+check);};
const listeners = {};
const event = key => f => {
  assert.ok(!listeners[key],key);
  listeners[key]=f;
  return {dispose(){delete listeners[key];}};
};
const folder = name=>({uri:{fsPath:name,scheme:'file'}});
const workspace = {
  workspaceFolders:[folder('root')],
  getConfiguration(){return {get(k,d){return k==='statusBar.statusVisibility'|| k==='clearScreenAfterLoad'?false:k==='checkForModuleUpdates'?true:d;}}}
};
for(const key of ['ChangeWorkspaceFolders','SaveTextDocument','CreateFiles','DeleteFiles','RenameFiles'])workspace['onDid'+key]=event(key);
const debug = {onDidTerminateDebugSession:event('debugEnd'),onDidStartDebugSession:event('debugStart')};
const win = {terminals:[],onDidOpenTerminal:event('open'),onDidCloseTerminal:event('close')};
const editor = {window:win, workspace,debug, TreeItem:class {},TreeItemCollapsibleState:{Collapsed:1},
  EventEmitter:class {fire(){} dispose(){}},commands:{registerCommand(){return {dispose(){}};}}};
const load = Module._load;
const file = path.resolve('out/extension.js');
const entry = new Module(file,module);
entry.filename = file;
entry.paths = Module._nodeModulePaths(path.dirname(file));
try {
  Module._load = function(id,...args){return id==='vscode'?editor:load.call(this,id,...args);};
  entry._compile(fs.readFileSync(file,'utf8')+'\nmodule.exports={setBootstrap(fn){startEditorServer=fn;},PowerShellService,Container,ModuleViewProvider,registerWorkspaceAnalysis,SessionTransport};',file);
} finally {Module._load=load;}
const {PowerShellService,Container,ModuleViewProvider,registerWorkspaceAnalysis,SessionTransport}=entry.exports;
const root = path.join(process.env.RUNNER_TEMP,"fake'ext");
for(const name of ['PowerShellProTools.VSCode','PowerShellProTools']){
  const loc = path.join(root,'Modules',name); fs.mkdirSync(loc,{recursive:true});fs.writeFileSync(path.join(loc,name+'.psd1'),'');
}
const ctx={extensionPath:root,subscriptions:[]};
const requests=[];
const sent=[];
const starts=[];
entry.exports.setBootstrap(async(session,manifest,name)=>{
  assert.equal(path.resolve(manifest),path.join(root,'Modules','PowerShellProTools.VSCode','PowerShellProTools.VSCode.psd1'));
  assert.match(name,/^[0-9a-f]{32}$/);
  starts.push(session.pid);
});
const published=[];
const refreshes=[];
let next,checks=0,replays=0,ready;
const terminal = pid=>({name:'PowerShell Extension',processId:Promise.resolve(pid),sendText(t){sent.push([pid,t]);}});
const attach = pid=>{ const t=terminal(pid); win.terminals=[t]; next={terminal:t,pid,processId:t.processId};listeners.open(t);};
const held = {};
async function main(){
  const realRequest=SessionTransport.prototype.request;
  const transport=new SessionTransport('close'+process.pid,()=>{});
  const srv=net.createServer(s=>{s.on('error',()=>{});s.on('data',()=>{});}).listen('\\\\.\\pipe\\'+transport.name);
  await once(srv,'listening');
  await assert.rejects(realRequest.call(transport,'NoReply',[],150),/timed out/);
  const call=transport.request('Waiting',[],30000);
  await wait(50);transport.dispose();
  await assert.rejects(call);srv.close();report.closedAndTimedOut=true;
  Container.Log=()=>{};
  Container.FinishInitialize=()=>{};
  const service=Container._service=new PowerShellService(ctx);
  const provider = new ModuleViewProvider();
  const original = provider.refresh.bind(provider);
  provider.refresh=()=>{refreshes.push(service.processId);original();};
  service.identify=async()=>next;
  SessionTransport.prototype.start=async function(pid){this.pid=pid;};
  SessionTransport.prototype.confirm=async function(pid){checks++;await wait(25);assert.equal(this.pid,pid);};
  SessionTransport.prototype.request=async function(method,args){
    requests.push([this.pid,method,...args]);
    if(method==='WriteOnce') throw Error('Reply lost after delivery');
    if(method==='Slow')return new Promise(r=>held.slow=r);
    if(method==='AnalyzeWorkspaceFiles'&&this.pid===101)return new Promise(r=>held.scan=r);
    return {Data:true};
  };
  attach(101);
  const publish=()=>{
    published.push(service.processId);
    if(!ready)ready=registerWorkspaceAnalysis(ctx);
    ready();provider.refresh();
  };
  const active={id:'a',type:'PowerShell'};
  const other={id:'b',type:'PowerShell'};
  debug.activeDebugSession=active;
  listeners.debugStart(active);listeners.debugStart(other);
  await Promise.all([service.Connect(publish),...Array.from({length:12},()=>service.Reconnect())]);
  assert.deepEqual(sent,[]);assert.deepEqual(published,[]);
  debug.activeDebugSession=undefined;
  listeners.debugEnd(active);await wait(450);assert.deepEqual(sent,[]);
  listeners.debugEnd(other);
  await until(()=>requests.length===1);
  await Promise.all(Array.from({length:12},()=>service.Reconnect()));
  assert.equal(checks,1);assert.deepEqual(published,[101]);
  assert.deepEqual(starts,[101]); assert.deepEqual(sent,[]);
  await assert.rejects(service.invokeMethod('WriteOnce',[]),/Reply lost/);
  await until(()=>!service.attempt);assert.equal(checks,2);
  assert.equal(requests.filter(a=>a[1]==='WriteOnce').length,1);report.writeOnce=true;
  debug.activeDebugSession=active;listeners.debugStart(active);
  await assert.rejects(async()=>service.ReceiveJob(123),/debugging/);
  listeners.debugEnd(active);debug.activeDebugSession=undefined;
  await wait(500);assert.deepEqual(sent,[]);assert.deepEqual(starts,[101]);
  report.debuggerGuards=true;
  const oldTransport=service.transport;
  const slow=assert.rejects(service.invokeMethod('Slow',[]),/changed/);
  const reads=[];
  service.FindModuleVersion=()=>new Promise(r=>reads.push(r));
  const rows=[];
  const row=label=>({label,fromGallery:true,checkVersion(v){rows.push([label,v]);}});
  const late=provider.checkForUpdate(row('sample'));
  listeners.SaveTextDocument(folder('slow.ps1'));
  await until(()=>held.scan);
  listeners.SaveTextDocument(folder('queued.ps1'));
  await wait(150);
  const old=next.terminal;
  win.terminals=[];listeners.close(old);workspace.workspaceFolders=[folder('replacement'),folder('second')];
  attach(102);
  await until(()=>service.processId===102);
  service.connectionLost(oldTransport.reverse);
  const fresh=provider.checkForUpdate(row('SAMPLE'));
  assert.equal(reads.length,2);
  reads[1]('2.0.0');await fresh;
  reads[0]('1.0.0');await late;assert.deepEqual(rows,[['SAMPLE','2.0.0']]);
  report.lateModuleVersion=rows;
  held.slow({Data:true});await slow;
  held.scan({Data:true});
  listeners.SaveTextDocument(folder('new.ps1'));listeners.SaveTextDocument(folder('new.ps1'));
  await wait(300);
  const workspaceRequests=requests.filter(a=>/Workspace/.test(a[1]));
  assert.deepEqual(workspaceRequests,[[101,'AddWorkspaceFolder','root'],[101,'AnalyzeWorkspaceFiles','["slow.ps1"]'],
    [102,'AddWorkspaceFolder','replacement'],[102,'AddWorkspaceFolder','second'],[102,'AnalyzeWorkspaceFiles','["new.ps1"]']]);
  report.workspace=workspaceRequests;
  assert.deepEqual(published,[101,102]);assert.deepEqual(refreshes,published);
  for(const h of ctx.subscriptions) h.dispose();
  assert.equal(Object.keys(listeners).length,0);
  assert.equal(service.processId,undefined);
  await assert.rejects(service.Reconnect());
  assert.deepEqual(starts,[101,102]);assert.deepEqual(sent,[]);
  report.starts=starts;report.ready=published;report.sameGenerationChecks=checks;
  console.log(report);
  fs.writeFileSync(process.env.REPORT,JSON.stringify(report,null,2));
}
main().catch(error=>{console.error(error);process.exit(1);});
