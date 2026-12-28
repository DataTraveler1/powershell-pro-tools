const vscode=require('vscode');
const net=require('node:net');
const fs=require('node:fs');
const path=require('node:path');
const assert=require('node:assert/strict');
const {randomBytes}=require('node:crypto');
const {setTimeout:sleep}=require('node:timers/promises');
const config=require('./case.json');
const unique=()=>randomBytes(16).toString('hex');
const endpoint=name=>'\\\\.\\pipe\\'+name;
const report=(event,detail={})=>fs.appendFileSync(config.report,JSON.stringify({event,...detail})+'\n');
const attempts=[];
const fixed=process.env.PPT_FIXED==='yes';
async function open(name,ms=10000) {
    const deadline=Date.now()+ms;
    let last;
    do {
        try {
            return await new Promise((resolve,reject)=>{
                const pipe=net.connect(endpoint(name));
                pipe.on('error', reject);
                pipe.once('connect',()=>resolve(pipe));
            });
        } catch(error) {last=error; attempts.push(error.code); if(!ms)throw error; await sleep(40);}
    } while(Date.now()<deadline);
    throw Error('Cannot open '+name+' '+last.code);
}
async function invoke(name,method,args=[],legacy=!fixed,singleAttempt=false) {
    const pipe=await open(name,singleAttempt?0:10000);
    return new Promise((resolve,reject)=>{
        const timer=setTimeout(()=>{pipe.destroy();reject(Error('Deadline: '+method));},30000);
        let result='';
        function finish() {
            clearTimeout(timer);
            pipe.destroy();
            try {
                if(!legacy) assert.ok(result.endsWith('\n'));
                resolve(JSON.parse(Buffer.from(result.trim(),'base64').toString('utf8')));
            } catch(error) {reject(error);}
        }
        pipe.setEncoding('utf8');
        pipe.on('error',reject);
        pipe.on('data',text=>{
            result+=text;
            if(legacy) {
                let value;
                try { value=JSON.parse(Buffer.from(result,'base64').toString('utf8')); }
                catch { return; }
                clearTimeout(timer);
                pipe.destroy();
                resolve(value);
            } else if(result.endsWith('\n')) finish();
        });
        pipe.on('end',()=>{if(legacy||!result.endsWith('\n'))finish();});
        pipe.write(Buffer.from(JSON.stringify({method,args})).toString('base64')+'\r\n');
    });
}
async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const api=await ms.activate();
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await api.waitUntilStarted(id);
    const terminals=vscode.window.terminals;
    assert.equal(terminals.length,1);
    const terminal=terminals[0];
    assert.equal(terminal.name,'PowerShell Extension');
    const pid=await terminal.processId;
    assert.ok(pid>0);
    const reverse='PPTPipeCode'+pid;
    const home=process.env.RUNNER_TEMP.replaceAll("'","''");
    const manifest=home+'/host/PowerShellProTools.VSCode.psd1';
    const marker=home+'/owner.json';
    terminal.sendText("Import-Module '"+manifest+"'; @{ pid=$PID; name=$Host.Name; id=[Runspace]::DefaultRunspace.Id; instance=[Runspace]::DefaultRunspace.InstanceId }|ConvertTo-Json|Set-Content '"+marker+"'");
    for(let i=0;i<90&&!fs.existsSync(marker);i++) await sleep(200);
    await sleep(200);
    const owner=JSON.parse(fs.readFileSync(marker,'utf8'));
    report('owner',{fixed,pid,owner});
    assert.equal(owner.pid,pid);
    async function start(legacy=!fixed) {
        const name=unique();
        terminal.sendText("Start-PoshToolsServer -PipeName '"+name+"'"+(legacy?'':' -Session'));
        const logger=await open(name+'_log',18000);
        logger.on('data',part=>{const text=Buffer.from(part.toString(),'base64').toString(); if(/exception|error|failed|runspace/i.test(text)) report('log',{text:text.slice(0,330)});});
        const connect=await invoke(name,'Connect',[],legacy);
        report('connect',{legacy,connect});
        assert.equal(connect.Data,true);
        return {name,logger};
    }
    const noLogger=unique();
    let waiting;
    if(fixed) {
        terminal.sendText("Start-PoshToolsServer -PipeName '"+noLogger+"' -Session");
        waiting=await open(noLogger);
        waiting.resume();
    }
    const first=await start();
    if(fixed) {
        await sleep(200);
        assert.equal(waiting.destroyed,true);
        await assert.rejects(open(noLogger+'_log',220));
        report('abandoned-before-logger');
    }
    const scalar=(await invoke(first.name,'ExecutePowerShell',['$PID'])).Data;
    if(fixed) assert.equal(scalar,null);
    else assert.equal(Number(scalar),pid);
    const duplicate=await invoke(first.name,'Connect');
    report('duplicate',{duplicate});
    assert.equal(duplicate.Data,false);
    await assert.rejects(open(reverse,120));
    if(!fixed) {
        const second=await start();
        assert.equal(Number((await invoke(first.name,'ExecutePowerShell',['$PID'])).Data),pid);
        assert.equal(Number((await invoke(second.name,'ExecutePowerShell',['$PID'])).Data),pid);
        report('legacy-concurrent-without-reverse');
        for(const item of [first,second]) {
            const client=await open(item.name);
            client.end('exit\r\n');
            item.logger.destroy();
        }
        return;
    }
    await checkSession(first,start,owner,reverse,terminal);
}
exports.activate=function(context) {
    if(process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools')return;
    run(context).then(()=>report('done'),err=>report('failure',{message:String(err.stack||err).slice(0,1400)}))
        .finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};

async function checkSession(first,start,owner,reverse,contextTerminal) {
    const request=(item,ch=unique(),pid=owner.pid)=>invoke(item.name,'ConfirmSession',[pid,ch]);
    async function reject(item,label,challenge,pid) {
        const before=Date.now();
        const r=await request(item,challenge,pid);
        assert.ok(r.Error&&!r.Data,label);
        report(label,{ms:Date.now()-before,message:r.Error.split('\n').slice(0,2)});
        assert.ok(Date.now()-before < 9000);
    }
    await reject(first,'missing-reverse');
    let mode='wrong';
    const calls=[];
    const server=net.createServer(socket=>{
        let text='';
        socket.on('error',()=>{});
        socket.on('data',b=>{
            text+=b.toString('utf8');
            if(!text.endsWith('!PS'))return;
            const msg=JSON.parse(text.slice(0,-3));
            calls.push(msg);
            if(mode==='hang')return;
            socket.end(mode==='right'?msg.args.Challenge:unique());
        });
    });
    await new Promise((resolve,reject)=>server.once('error',reject).listen(endpoint(reverse),resolve));
    await reject(first,'wrong-pid',unique(),owner.pid+1);
    await reject(first,'malformed-challenge','abc');
    assert.equal(calls.length,0);
    await reject(first,'wrong-response');
    mode='hang';
    await reject(first,'missing-response');
    mode='right';
    async function check(item,label) {
        const ch=unique(), r=await request(item,ch);
        const expected={Protocol:1,ProcessId:owner.pid,RunspaceId:owner.id,RunspaceInstanceId:owner.instance,Challenge:ch};
        assert.ok(!r.Error,r.Error);
        assert.deepEqual(r.Data,expected);
        assert.deepEqual(calls.at(-1),{type:'SessionProbe',args:expected});
        const scalar=(await invoke(item.name,'ExecutePowerShell',['$PID'])).Data;
        assert.equal(Number(scalar),owner.pid);
        const large=(await invoke(item.name,'ExecutePowerShell',["'x' * 524288"])).Data;
        assert.equal(large.length,524288);
        report(label,{id:owner.id,pid:owner.pid,large:large.length});
    }
    async function closed(item) {
        await sleep(350);
        assert.equal(item.logger.destroyed,true);
        await assert.rejects(open(item.name,220));
        await assert.rejects(open(item.name+'_log',220));
    }
    await check(first,'connected');
    await check(first,'reconfirmed');
    async function burst(item,singleAttempt) {
        attempts.length=0;
        const started=Date.now();
        const requests=Array.from({length:12},(_,i)=>invoke(item.name,'ExecutePowerShell',['[string]'+(i+100)],false,singleAttempt));
        const outcomes=await Promise.allSettled(requests);
        let ok=0;
        const errors=[];
        for(let i=0;i<outcomes.length;i++) {
            const o=outcomes[i];
            if(o.status==='fulfilled'&&o.value.Data===String(i+100)&&!o.value.Error) ok++;
            else errors.push(o.status==='rejected'?o.reason.message:'wrong reply');
        }
        report('burst',{singleAttempt,ok,errors,attempts:attempts.reduce((o,k)=>{o[k]=(o[k]||0)+1;return o},{}),elapsed:Date.now()-started});
        if(!singleAttempt) assert.equal(ok,12);
    }
    await burst(first,true);
    await burst(first,false);

    const output=process.env.RUNNER_TEMP.replaceAll("'","''")+'/actual-runspace.txt';
    const marker=await invoke(first.name,'ExecutePowerShellMainRunspace',["[IO.File]::WriteAllText('"+output+"',[runspace]::DefaultRunspace.InstanceId.ToString())"]);
    assert.ok(!marker.Error,marker.Error);
    assert.equal(fs.readFileSync(output,'utf8'),owner.instance);
    report('scheduler-target');
    const add="$global:ExtraProbe = [runspacefactory]::CreateRunspace($Host); $global:ExtraProbe.Open()";
    const remove="$global:ExtraProbe.Dispose(); Remove-Variable ExtraProbe -Scope Global";
    assert.ok(!(await invoke(first.name,'ExecutePowerShellMainRunspace',[add])).Error);
    await reject(first,'ambiguous-runspaces');
    contextTerminal.sendText(remove);
    await sleep(2000);
    await check(first,'unambiguous');
    const running=process.env.RUNNER_TEMP.replaceAll("'","''")+'/private-runspace.txt';
    const pending=invoke(first.name,'ExecutePowerShell',["[IO.File]::WriteAllText('"+running+"',[Runspace]::DefaultRunspace.InstanceId.ToString()); Start-Sleep -Seconds 35"]).then(()=>false,()=>true);
    for(let i=0;i<80&&!fs.existsSync(running);i++) await sleep(80);
    const workerId=fs.readFileSync(running,'utf8');
    assert.notEqual(workerId,owner.instance);
    const next=await start();
    await closed(first);
    await check(next,'replaced');
    assert.ok(await pending);
    const readState="@(Get-Runspace | Where-Object { $_.InstanceId -eq '"+workerId+"' -and $_.RunspaceStateInfo.State -notin 'Closed','Broken' }).Count";
    const started=Date.now();
    let status;
    do {
        status=await invoke(next.name,'ExecutePowerShell',[readState]);
        assert.ok(!status.Error,status.Error);
        if(status.Data==='0')break;
        await sleep(100);
    } while(Date.now()-started<3000);
    report('retired-runspace',{stillActive:status.Data,elapsed:Date.now()-started});
    assert.equal(status.Data,'0');
    const abandoned=await open(next.name);
    abandoned.write('incomplete');
    await sleep(100);
    next.logger.destroy();
    await closed(next);
    assert.ok(abandoned.destroyed);
    report('retired-on-logger-disconnect');
    const last=await start();
    await check(last,'restarted');
    assert.equal((await invoke(last.name,'RetireSession')).Data,true);
    await closed(last);
    report('retired-on-request');
    server.close();
    const legacy=await start(true);
    const client=await open(legacy.name);
    client.end('exit\r\n');
    legacy.logger.destroy();
    report('legacy-client');
}
