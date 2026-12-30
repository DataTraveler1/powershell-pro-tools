// Test extension for disposable Windows runner profiles. No terminal content is collected.
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { setTimeout: pause } = require('node:timers/promises');
const config = require('./case.json');
const marker = path.join(__dirname, 'phase');
const phase = fs.existsSync(marker) ? fs.readFileSync(marker, 'utf8') : 'cold';
const start = Date.now();
function report(event, data = {}) {
    fs.appendFileSync(config.report, JSON.stringify({phase, ms: Date.now() - start, event, ...data}) + '\n');
}
async function bound(task, name, limit = 35000) {
    let timer;
    try {
        return await Promise.race([task, new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('Deadline: ' + name)), limit);
        })]);
    } finally { clearTimeout(timer); }
}
function reverse(pid, message) {
    return new Promise(resolve => {
        const socket = net.connect('\\\\.\\pipe\\PPTPipeCode' + pid);
        let text = '';
        const timer = setTimeout(() => finish('deadline'), 4000);
        function finish(result) {
            clearTimeout(timer);
            socket.destroy();
            resolve(result);
        }
        socket.on('error', e => finish(e.code));
        socket.on('connect', () => socket.write(JSON.stringify(message || {
            protocol: 'vscode-api', id: 'version', operation: 'get', member: 'version'
        }) + '!PS'));
        socket.setEncoding('utf8');
        socket.on('data', chunk => { text += chunk; });
        socket.on('end', () => {
            try {
                const reply = JSON.parse(text);
                if (message) return finish(reply);
                finish(reply.id === 'version' && reply.success && reply.result.value === vscode.version ? 'ok' : 'invalid');
            } catch { finish('invalid'); }
        });
    });
}

let step = 'profile';
function check(ok, name) { if (!ok) throw new Error(name); }
async function until(fn, limit=12000) {
    const deadline = Date.now()+limit;
    do {
        if (await fn()) return true;
        await pause(120);
    } while(Date.now()<deadline);
    return false;
}

async function run(context) {
    const scenario=config.scenario;
    const enabled = vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    const ms = vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt = vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    check(vscode.version === '1.151.1' && ms?.packageJSON.version === config.version &&
        enabled===config.enabled && !!ppt,'fixture');
    step='editor startup';
    const api = await bound(ms.activate(),'activation',45000);
    const id = api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await bound(api.waitUntilStarted(id),'session startup');
    const details = await bound(api.getPowerShellVersionDetails(id),'identity');
    const folder=vscode.workspace.workspaceFolders[0].uri.fsPath;
    const bPath=path.join(folder,'other.ps1');
    fs.writeFileSync(bPath,'# Second editor',{flag:'wx'});
    const a=await vscode.workspace.openTextDocument(vscode.Uri.file(path.join(folder,'seed.ps1')));
    const b=await vscode.workspace.openTextDocument(vscode.Uri.file(bPath));
    const select=async doc=>{
        await vscode.window.showTextDocument(doc,{preview:false,preserveFocus:false});
        check(vscode.window.activeTextEditor?.document===doc,'editor mismatch');
    };
    const tab=()=>vscode.window.activeTextEditor?.document===a?'A':vscode.window.activeTextEditor?.document===b?'B':'other';
    await select(a);
    await bound(ppt.activate(),'package activation',65000);
    report('start',{editor:vscode.version,version:config.version,ps:details.version,enabled,scenario});
    const switches=[];
    context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(e=>{
        if (!e) { report('cleared'); return; }
        const name=e.document===a?'A':e.document===b?'B':'other';
        switches.push({tab:name,ms:Date.now()-start});
        report('editor',{tab:name});
    }));
    const cmd=async (name,limit=20000)=>bound(vscode.commands.executeCommand(name), name,limit);
    let owned, pid, sequence=0;
    const acquire=async()=>{
        const terminals=vscode.window.terminals;
        check(terminals.length===1,'terminal count');
        owned=terminals[0];
        pid=await bound(owned.processId,'pid',4000);
        const options=owned.creationOptions;
        check(Number.isSafeInteger(pid) && pid>0 && !owned.exitStatus && options.isTransient &&
            path.relative(options.shellPath,details.exePath)==='' && options.name==='PowerShell Extension' &&
            fs.existsSync(path.join(api.getLogUri().fsPath,'StartEditorServices-'+pid+'.log')),'ownership');
        check(await until(async()=>await reverse(pid)==='ok',55000),'unavailable endpoint');
        report('verified',{pid});
        await pause(600);
    };
    const send=async text=>{
        check(vscode.window.terminals.includes(owned) && !owned.exitStatus && await owned.processId===pid,'lost console');
        owned.sendText(text,true);
    };
    const exists=f=>fs.existsSync(f)&&fs.statSync(f).size>0;
    const quote=file=>"'"+file.replace(/'/g,"''")+"'";
    const child=async index=>{
        step='create SSH child '+index;
        const output=path.join(__dirname,'session'+index+'.json');
        check(!fs.existsSync(output),'unexpected fixture file');
        await send('& '+quote(path.join(__dirname,'SshSession.ps1'))+' '+index);
        check(await until(()=>exists(output),35000),'missing fixture file');
        const data=JSON.parse(fs.readFileSync(output,'utf8'));
        report('child',{index,...data});
        check(data.pid===pid && data.initialState==='Opened' && data.sender && data.transport==='SSHConnectionInfo' &&
            data.childName===(index===1?'PPTSSHA':'PPTSSHB') && data.computer===data.socket?.address && data.remoteId===data.sessionRunspace && data.established &&
            data.socket?.pid===data.childPid && data.socket.subsystem==='powershell' &&
            data.socket.address!==data.socket.peer && data.socket.address!=='127.0.0.1' &&
            data.childPid>0 && Number.isInteger(data.sessionId),'SSH child identity');
        identities.set('editor',{pid,runspace:data.runspace});
        identities.set(data.childName,{pid:data.childPid,runspace:data.serverRunspace});
        await pause(350);
        return data;
    };
    const identities=new Map();
    const {execFileSync}=require('node:child_process');
    const {randomUUID}=require('node:crypto');
    // Marker files are always local to the selected prompt. No shared directories.
    const ledger='receipts-'+randomUUID()+'.txt';
    const local=path.join(__dirname,ledger), remote='C:\\portable\\'+ledger;
    const expected=new Map([['editor',[]],['PPTSSHA',[]],['PPTSSHB',[]]]);
    const serverLines=server=>{
        const content=server==='editor' ? (exists(local)?fs.readFileSync(local,'utf8'):'') :
            execFileSync('docker',['exec',server.toLowerCase(),'cmd','/d','/c','if','exist',remote,'type',remote],
                {stdio:['ignore','pipe','pipe'],windowsHide:true,encoding:'utf8',timeout:10000});
        return content.trim().split(/\r?\n/).filter(Boolean);
    };
    const verify=()=>{
        for (const [name,lines] of expected){
            const received=serverLines(name);
            report('ledger',{name,expected:lines.length,count:received.length});
            check(JSON.stringify(lines)===JSON.stringify(received),'ledger mismatch on '+name);
        }
    };
    let handle, declined=0, pending=0;
    const marker=async(label,where,action='guarded')=>{
        step=label;
        const begin=Date.now();
        while(Date.now()-begin<22000){
            const seq=++sequence;
            const text='$f=if($env:COMPUTERNAME -in "PPTSSHA","PPTSSHB"){'+quote(remote)+'}else{'+quote(local)+'};[IO.File]::AppendAllText($f,("'+seq+'|"+$env:COMPUTERNAME+"|"+$PID+"|"+[Runspace]::DefaultRunspace.InstanceId.ToString()+[Environment]::NewLine))';
            if(action==='raw') await send(text);
            else {
                check(vscode.window.terminals.length===1 && vscode.window.terminals[0]===owned &&
                    !owned.exitStatus && await owned.processId===pid,'changed terminal');
                const reply=await reverse(pid,{protocol:'vscode-api',id:'send',operation:'invoke',target:handle,member:'sendText',arguments:[
                    {kind:'primitive',value:text},{kind:'primitive',value:true}
                ]});
                check(reply?.id==='send' && typeof reply.success==='boolean','bridge response');
                if(!reply.success){
                    const switching=reply.error?.includes('Wait for the PowerShell session switch to finish');
                    const failed=reply.error?.includes('Check the PowerShell console and select a session');
                    report('refusal',{label,seq,switching,failed,elapsed:Date.now()-begin});
                    if(action==='blocked' && failed){declined++;return;}
                    check(switching,'unexpected refusal');
                    pending++;
                    await pause(650);
                    continue;
                }
                check(action!=='blocked','accepted on unverified route');
            }
            await pause(560);
            const model=identities.get(where);
            const host=where==='editor'?process.env.COMPUTERNAME:where;
            const line=[seq,host,model.pid,model.runspace].join('|');
            let found;
            const received=await until(()=>{
                found=serverLines(where).find(item=>item.startsWith(seq+'|'));
                return !!found;
            },8000);
            if(!received){
                for(const name of expected.keys()) report('search',{label,seq,name,found:serverLines(name).some(x=>x.startsWith(seq+'|'))});
            }
            report('marker',{label,seq,where,action,tab:tab(),received:found,elapsed:Date.now()-begin});
            check(received && found===line,'marker identity mismatch');
            expected.get(where).push(line);
            await pause(350);
            return where;
        }
        throw new Error('route did not settle');
    };
    await acquire();
    const terminals=await reverse(pid,{protocol:'vscode-api',id:'list',operation:'get',target:{path:['window']},member:'terminals'});
    check(terminals?.success && terminals.result.items.length===1,'terminal enumeration');
    const entry=terminals.result.items[0];
    check(entry.kind==='handle' && Number.isInteger(entry.handle) && entry.handleScope,'handle');
    handle={handle:entry.handle,handleScope:entry.handleScope};
    const first=await child(1);
    const pin=async (record,editor)=>{
        step='pin '+editor;
        check(tab()===editor,'pin editor');
        let ended=false, problem;
        const action=cmd('poshProTools.pinSession').then(()=>ended=true,e=>{problem=e; ended=true;});
        await pause(1700);
        check(!ended && /^[A-Za-z]+$/.test(record.name),'picker');
        // Navigate in the same order as the local Get-PSSession result.
        const i=record.options.indexOf(record.sessionId);
        check(i>=0 && i<2 && record.options.length===(editor==='A'?1:2),'picker order');
        if(i===1) await cmd('workbench.action.quickOpenSelectNext');
        await pause(400);
        await cmd('workbench.action.acceptSelectedQuickOpenItem');
        await action;
        if(problem)throw problem;
        await pause(600);
        check(await marker('pin-'+editor,record.childName)===record.childName,'unexpected pin destination');
    };
    await pin(first,'A');
    await select(b);
    await marker('local-setup','editor');
    const second=await child(2);
    check(first.sessionRunspace!==second.sessionRunspace && first.childName!==second.childName && first.socket.address!==second.socket.address && first.serverRunspace!==second.serverRunspace,'duplicate session');
    await pin(second,'B');
    const origin=Date.now();
    for(let n=1;n<=24;n++){
        const before=Date.now();
        const manual=n%4===0;
        await select(a);
        await marker('to-A-'+n,first.childName);
        if(manual){
            await send('Exit-PSSession');
            await pause(1400);
            await marker('local-'+n,'editor','raw');
            await send('Enter-PSSession -Id '+first.sessionId);
            await pause(1700);
            await marker('manual-'+n,first.childName,'raw');
        }
        await select(b);
        if(manual){
            await marker('decline-'+n,undefined,'blocked');
            await marker('preserved-'+n,first.childName,'raw');
            await pause(1600);
            await marker('confirmed-'+n,first.childName,'raw');
            await cmd('poshProTools.exitSession');
            await marker('recovered-'+n,'editor');
            verify();
        } else {
            await marker('to-B-'+n,second.childName);
        }
        check(tab()==='B' && await reverse(pid)==='ok','disconnected or wrong editor');
        await pause(Math.max(450,13000-(Date.now()-before)));
        report('cycle',{n,pid,manual,declined,pending,sequence,elapsed:Date.now()-origin});
    }
    await pause(3500);
    verify();
    const duration=Date.now()-origin;
    const delivered=[...expected.values()].reduce((count,lines)=>count+lines.length,0);
    check(declined===6 && sequence===declined+pending+delivered && duration>=300000,'incomplete stress');
    report('result',{duration,pid,cycles:24,delivered,declined,pending,sequence,noReplay:true});
    report('done',{matched:true});
}
exports.activate = context=>{
    if(process.platform!=='win32' || process.env.GITHUB_ACTIONS!=='true' ||
       process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(e=>report('failure',{step,reason:String(e?.message ?? e).slice(0,110)})).finally(()=>void vscode.commands.executeCommand('workbench.action.quit'));
};
