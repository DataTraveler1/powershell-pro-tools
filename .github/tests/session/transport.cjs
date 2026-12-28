'use strict';
const assert = require("assert").strict;
const net = require("net");
const { once } = require("events");
const path = require("path");
const fs = require("fs");
const esbuild = require("esbuild");
const Module = require("module");
const { randomBytes } = require("crypto");
const { setTimeout: delay } = require("timers/promises");
const candidate = process.env.CANDIDATE === 'yes';
const output = {};
const deadline = setTimeout(() => { console.error('Timed out'); process.exit(1); }, 40000);
const sockets = new Set();
const container = { Log() {}, FinishInitialize() {} };
const terminal = { name:'PowerShell Extension', processId:Promise.resolve(process.pid) };
const api = { version: 'session-test', window:{terminals:[terminal]} };
const settings = {load:()=>({statusBar:{statusVisibility:false}})};
const original = Module._load;
Module._load = (name, ...args) => name === 'vscode' ? api :
  name === '../container' ? {Container:container} :
  name === '../settings' ? settings : original(name, ...args);

function load(file) {
  const out = path.join(process.env.RUNNER_TEMP, file + '.cjs');
  esbuild.buildSync({bundle:true,entryPoints:['src/services/'+file+'.ts'],outfile:out,
    platform:'node',external:['vscode','../container','../settings']});
  return require(out);
}
function bounded(promise,ms=1500) {
    return Promise.race([promise,delay(ms,'timeout')]);
}
async function main() {
    const { PowerShellService, SessionStatus } = load('powershellservice');
    const Service = load('vscodeService').default;
    const id = randomBytes(12).toString('hex');
    const pathName = '\\\\.\\pipe\\' + id;
    const ctx = {subscriptions:[]};
    const transport = candidate ? new (load('sessionTransport').SessionTransport)(id,()=>{}) : null;
    const service = candidate ? {setSessionStatus(){},invokeMethod:(m,a)=>transport.request(m,a,3000)} : new PowerShellService(ctx,id);
    container.PowerShellService = service;
    service.setSessionStatus(SessionStatus.Connected);
    let requests = 0;
    const forward = net.createServer(socket => {
      sockets.add(socket);
      socket.on('error', () => {});
      socket.once('data', () => {
        requests++;
        const response = Buffer.from(JSON.stringify({Data:'z'.repeat(180000),Error:null})).toString('base64');
        socket.write(response.slice(0,63));
        setTimeout(()=>socket.end(response.slice(63)+'\n'),50);
      });
    }).listen(pathName);
    await once(forward,'listening');
    const response = await bounded(service.invokeMethod('Large',[],false).catch(e => ({error:e.name})),3500);
    output.largeReply = response.Data?.length === 180000;
    output.requests=requests;
    for(const s of sockets)s.destroy();
    forward.close();
    const reverse = new Service();
    const start = reverse.init(process.pid);
    if(candidate) await start;
    else await once(reverse.server,'listening');
    const address=reverse.server.address();
    async function open(){
      const socket=net.connect(address);
      sockets.add(socket);
      socket.on('error',()=>{});
      await once(socket,'connect');
      let data='';
      socket.setEncoding('utf8');
      socket.on('data',x=>{data+=x;});
      const read=new Promise(resolve=>socket.once('close',()=>resolve(data)));
      return {socket,read};
    }
    const msg = id => JSON.stringify({protocol:'vscode-api',id,operation:'get',member:'version'})+'!PS';
    if (candidate) {
      const proof={Protocol:1,ProcessId:process.pid,RunspaceId:2,RunspaceInstanceId:randomBytes(16).toString('hex'),Challenge:randomBytes(16).toString('hex')};
      reverse.expectProbe(process.pid,proof.Challenge);
      const client=await open();
      client.socket.write(JSON.stringify({type:'SessionProbe',args:proof})+'!PS');
      assert.equal(await bounded(client.read),proof.Challenge);
      assert.equal(reverse.verifyProbe(proof),true);
      output.reverseProof=true;
    }
    const a=await open();
    const b=await open();
    const first=msg('first 🧰');
    a.socket.write(Buffer.from(first).subarray(0,Buffer.from(first).indexOf(240)+1));
    await delay(70);
    b.socket.write(msg('second'));
    await delay(70);
    a.socket.write(Buffer.from(first).subarray(Buffer.from(first).indexOf(240)+1,Buffer.byteLength(first)-2));
    await delay(50);
    a.socket.write('PS');
    const replies=await Promise.all([bounded(a.read),bounded(b.read)]);
    output.concurrent=replies.every((value,i)=>{
      try { const x=JSON.parse(value);return x.success&&x.result.value==='session-test'&&x.id===(i?'second':'first 🧰'); }
      catch {return false;}
    });
    for (const s of sockets)s.destroy();
    if(candidate)reverse.dispose();else reverse.server.close();
    console.log(output);
    fs.writeFileSync(process.env.REPORT,JSON.stringify(output,null,2));
    assert.equal(output.largeReply,candidate);
    assert.equal(output.concurrent,candidate);
    assert.equal(output.requests,1);
}
main().then(()=>{clearTimeout(deadline);process.exit(0)},error=>{console.error(error);process.exit(1)});
