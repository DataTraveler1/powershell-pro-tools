// Disposable runner profiles only. Collect counts and known-symbol flags, never terminal or completion content.
const vscode=require('vscode');
const fs=require('node:fs');
const path=require('node:path');
const {setTimeout:pause}=require('node:timers/promises');
const config=require('./case.json');
const marker=path.join(__dirname,'phase');
const reload=fs.existsSync(marker);
let stage='start';
const now=Date.now();
function log(event, fields={}) {
    fs.appendFileSync(config.report,JSON.stringify({event,stage,elapsed:Date.now()-now,...fields})+'\n');
}
function check(test,label) {
    if (!test) throw new Error('Guard: '+label);
}
async function timeout(task,label,ms=18000) {
    let timer;
    try {
        return await Promise.race([task,new Promise((_,reject)=>{
            timer=setTimeout(()=>reject(new Error('Timeout: '+label)),ms);
        })]);
    } finally { clearTimeout(timer); }
}
async function until(check,label,ms=48000) {
    const end=Date.now()+ms;
    while (Date.now()<end) {
        if (await check()) return;
        await pause(175);
    }
    throw new Error('Timeout: '+label);
}
function kind(error) {
    return /map.*null|null.*map|undefined.*map/i.test(error?.message) ? 'missing array' :
        /^Timeout:/.test(error?.message) ? 'deadline' : 'provider error';
}
function summarize(items) {
    if (!Array.isArray(items)) return {array:false};
    const names=items.map(item=>String(item?.InsertText||item?.label?.label||item?.label||'').toLowerCase().trim());
    const insertions=items.map(item=>String(item?.textEdit?.newText||item?.insertText?.value||item?.insertText||item?.InsertText||item?.label?.label||item?.label||'').toLowerCase().trim());
    const effective=name=>insertions.filter(n=>n===name).length;
    const count=name=>names.filter(n=>n===name).length;
    return {array:true,n:names.length,item:count('get-item'),process:count('get-process'),
        effectivePID:effective('$pid'),effectiveBuiltin:effective('$psversiontable'),shortPID:count('pid'),shortBuiltin:count('psversiontable'),
        pid:count('$pid'),builtin:count('$psversiontable'),local:count('get-pptdoconly'),buffer:count('$pptbufferonly')};
}
async function completions(read) {
    try {
        const output=await timeout(read(),'completions');
        return summarize(output?.items||output);
    } catch (error) { return {error:kind(error)}; }
}
async function editor(doc,line,trigger) {
    return completions(()=>vscode.commands.executeCommand('vscode.executeCompletionItemProvider',
        doc.uri,doc.lineAt(line).range.end,trigger));
}
async function direct(feature,doc,line,trigger) {
    const source=new vscode.CancellationTokenSource();
    try {
        return await completions(()=>feature.provideCompletionItems(doc,doc.lineAt(line).range.end,source.token,
            {triggerKind:vscode.CompletionTriggerKind.TriggerCharacter,triggerCharacter:trigger}));
    } finally {source.dispose();}
}
async function inspectApi(service) {
    // Inspect the availability of the same private API the production command already uses.
    // Do not change any field or semaphore.
    const query=[
        '$a=[AppDomain]::CurrentDomain.GetAssemblies() | Where-Object {$_.GetName().Name -eq "Microsoft.PowerShell.EditorServices"} | Select-Object -First 1',
        '$t=$a.GetType("Microsoft.PowerShell.EditorServices.Services.Symbols.AstOperations")',
        '$m=[PowerShellProTools.IntelliSenseManager]',
        '$s=$m.GetField("semaphoreSlim","NonPublic,Static")',
        '$f=if ($t) {$t.GetField("s_completionHandle","NonPublic,Static")}',
        '[ordered]@{assembly=($null -ne $a);type=($null -ne $t);handle=($null -ne $f);manager=($null -ne $m);held=($null -ne $s -and $null -ne $s.GetValue($null))} | ConvertTo-Json -Compress'
    ].join(';');
    const result=await timeout(service.invokeMethod('ExecutePowerShell',[query],false),'inspect');
    const status=JSON.parse(result.Data);
    check(!result.Error && status.assembly && status.manager,'reflection observation');
    return {type:!!status.type,handle:!!status.handle,held:!!status.held};
}
async function snapshot(label,doc,subject) {
    stage=label;
    const api=subject?.service;
    const rapid=subject?.feature;
    const trace=subject?.rpc;
    const state={};
    const active=['enabled','reconfirmed','logger-recovered','logger-on','restarted','restart-on'].includes(label);
    if (active) await until(()=>rapid.rapidSenseEnabled,'ready cache');
    if (api) {
        check(api.status===2,'connected for observation');
        const bar=rapid.statusBarItem?.text;
        state.flag=rapid.rapidSenseEnabled;
        state.rapidLabel=bar==='$(rocket) RapidSense (fallback)';
        state.standardLabel=bar==='IntelliSense';
        state.privateApi=await inspectApi(api);
        state.host=await completions(()=>api.Complete('-','Get-',4));
        state.direct=await direct(rapid,doc,2,'-');
        state.variables=await direct(rapid,doc,3,'$');
    }
    state.combined=await editor(doc,2,'-');
    state.locals=await editor(doc,4,undefined);
    state.combinedVariables=await editor(doc,3,'$');
    if (trace) {
        state.rpcs=trace.calls.filter(entry=>entry.method!=='Complete').length;
        state.nullCompletions=trace.calls.filter(entry=>entry.method==='Complete' && entry.missing).length;
        state.psErrors=trace.powerShellErrors;
        state.disableErrors=trace.disableError;
        state.enableErrors=trace.enableError;
    }
    log('sample',state);
    check(state.combined.item===1 && state.combined.process===1,'unique command suggestions');
    check(state.locals.local===1,'Microsoft document completion');
    check(state.combinedVariables.effectivePID===1 && state.combinedVariables.effectiveBuiltin===1,'effective variable insertions');
    if(api) {
        check(state.flag===active && state.rapidLabel===active && state.standardLabel!==active,'truthful state');
        check(!state.disableErrors && !state.enableErrors && !state.privateApi.held,'no private operations');
        check(!trace.calls.some(c=>c.method.endsWith('PsesIntelliSense')),'no private RPCs');
        check(state.direct.array && state.variables.array,'provider safe');
        if(active) {
            check(state.host.array && state.direct.item===1 && state.direct.process===1,'RapidSense command cache');
            check(state.variables.pid===1 && state.variables.builtin===1,'RapidSense variable cache');
        } else check(!state.direct.n && !state.variables.n,'inactive provider');
    }
    return state;
}
async function toggle(subject,desired) {
    const {feature,rpc}=subject;
    check(feature.rapidSenseEnabled !== desired,'toggle precondition');
    const cursor=rpc.calls.length;
    await timeout(vscode.commands.executeCommand('poshProTools.toggleRapidSense'),'toggle',39000);
    await until(()=>feature.rapidSenseEnabled===desired,'toggle completion',39500);
    await pause(450);
    const changes=rpc.calls.slice(cursor).filter(call=>call.method!=='Complete');
    log('toggle',{desired,changes});
    check(desired ? changes.length===1 && changes[0].method==='InitializeRapidSense' && changes[0].ok : changes.length===0,'toggle RPC');
}
async function typeTrigger(doc,subject) {
    stage='editor-trigger';
    const ed=vscode.window.activeTextEditor;
    check(ed?.document===doc && !doc.isDirty && subject.feature.rapidSenseEnabled,'active PowerShell editor');
    const end=doc.lineAt(doc.lineCount-1).range.end;
    check(end.character===0,'empty final line');
    ed.selection = new vscode.Selection(end,end);
    await pause(450);
    const cursor=subject.rpc.calls.length;
    await timeout(vscode.commands.executeCommand('type',{text:'['}),'editor type');
    await until(()=>subject.rpc.calls.slice(cursor).some(c=>c.method==='Complete' && c.bracket),'bracket trigger',15000);
    const result=subject.rpc.calls.slice(cursor).find(c=>c.method==='Complete' && c.bracket);
    log('triggered',{bracket:result.bracket,array:result.array,entries:result.count,error:result.error});
    check(result.array && result.count>0 && !result.error,'fallback type cache');
    await pause(750);
    await vscode.commands.executeCommand('hideSuggestWidget');
    await vscode.commands.executeCommand('undo');
    await until(()=>!doc.isDirty,'undo trigger',3000);
}
async function pid() {
    const main=vscode.window.terminals.filter(t=>t.name==='PowerShell Extension');
    check(main.length===1,'unique PowerShell terminal');
    return timeout(main[0].processId,'process');
}
async function run(context) {
    const ms=vscode.extensions.getExtension('ms-vscode.powershell');
    const ppt=vscode.extensions.getExtension('ironmansoftware.powershellprotools');
    const enabled=vscode.workspace.getConfiguration('terminal.integrated').get('enablePersistentSessions');
    log(reload?'reloaded':'start',{editor:vscode.version,ms:ms?.packageJSON.version,enabled,mode:config.mode});
    check(ms?.packageJSON.version===config.version && enabled===config.enabled && !!ppt===(config.mode==='observed'),'profile');
    const api=await timeout(ms.activate(),'Microsoft startup',45000);
    const id=api.registerExternalExtension(context.extension.id);
    context.subscriptions.push({dispose:()=>api.unregisterExternalExtension(id)});
    await timeout(api.waitUntilStarted(id),'Microsoft readiness',30000);
    const subject=ppt && await timeout(ppt.activate(),'PPT activation',65000);
    const initialPid=await pid();
    const service=subject?.service;
    if (ppt) check(service?.status===2 && service.processId===initialPid && subject.feature,'product readiness');
    const uri=vscode.Uri.joinPath(vscode.workspace.workspaceFolders[0].uri,'observer.ps1');
    const doc=await vscode.workspace.openTextDocument(uri);
    check(doc.languageId==='powershell','PowerShell document');
    await vscode.window.showTextDocument(doc,{preview:false});
    await pause(1000);
    await editor(doc,2,'-'); // Warm language-service startup without invoking any product toggle.
    await snapshot(reload?'post-reload':'default',doc,subject);
    if (service && !reload) {
        await toggle(subject,true);
        await snapshot('enabled',doc,subject);
        const transport=service.transport;
        const runspace=transport.runspace;
        await timeout(service.Reconnect(),'same session confirmation');
        check(service.status===2 && service.transport===transport && service.processId===initialPid && transport.runspace===runspace,'same session');
        await snapshot('reconfirmed',doc,subject);
        check(subject.rpc.calls.filter(c=>c.method==='InitializeRapidSense').length===1,'no unnecessary rebuild');
        transport.logger.destroy();
        await until(()=>service.transport!==transport && service.status===2 && service.processId===initialPid,'logger recovery');
        check(service.transport.runspace===runspace,'same editor after logger loss');
        await snapshot('logger-recovered',doc,subject);
        check(subject.rpc.calls.filter(c=>c.method==='InitializeRapidSense').length===2,'logger cache rebuild');
        await toggle(subject,false);
        await snapshot('logger-off',doc,subject);
        await toggle(subject,true);
        await snapshot('logger-on',doc,subject);
        const recovered=service.transport;
        await timeout(vscode.commands.executeCommand('PowerShell.RestartSession'),'PowerShell restart',60000);
        await timeout(api.waitUntilStarted(id),'replacement session',45000);
        await until(()=>service.transport!==recovered && service.status===2 && service.processId && service.processId!==initialPid,'restart recovery');
        check(service.processId===await pid() && service.transport.runspace!==runspace,'replacement session');
        await snapshot('restarted',doc,subject);
        check(subject.rpc.calls.filter(c=>c.method==='InitializeRapidSense').length===4,'restart cache rebuild');
        await toggle(subject,false);
        await snapshot('restart-off',doc,subject);
        await toggle(subject,true);
        await snapshot('restart-on',doc,subject);
        await typeTrigger(doc,subject);
        fs.writeFileSync(marker,'reload');
        try {await vscode.commands.executeCommand('workbench.action.reloadWindow');}
        catch(error) { if (error.message!=='Canceled') throw error; }
        return;
    }
    log('done');
    try {await vscode.commands.executeCommand('workbench.action.quit');}
    catch(error) { if (error.message!=='Canceled') throw error; }
}
exports.activate=context=>{
    if (process.env.GITHUB_ACTIONS!=='true'||process.env.GITHUB_REPOSITORY!=='DataTraveler1/powershell-pro-tools') return;
    run(context).catch(error=>{
        const message=/^(Guard|Timeout): [\w -]+$/.test(error.message)?error.message:kind(error);
        log('failure',{message});
        void vscode.commands.executeCommand('workbench.action.quit');
    });
};
