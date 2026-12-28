// Deterministic event and transport doubles around the real activation callback and TS services.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const { setTimeout: pause } = require('node:timers/promises');
const esbuild = require(require.resolve('esbuild', { paths: [process.cwd()] }));
const [mode, product] = process.argv.slice(2);
const candidate = mode === 'candidate';
const events = {};
const logs = [];
const sent = [];
const result = { product, validation: process.env.GITHUB_SHA, mode };
function event(name) {
    events[name] = new Set();
    return handler => {
        events[name].add(handler);
        return { dispose: () => events[name].delete(handler) };
    };
}
function emit(name, payload) { events[name].forEach(fn => fn(payload)); }
const file = fsPath => ({ scheme: 'file', fsPath });
const root = name => ({uri: file('C:\\' + name)});
const roots = [root('left'), root('right')];
const workspace = {
    workspaceFolders: roots,
    getWorkspaceFolder: uri => roots.find(f => uri.fsPath.startsWith(f.uri.fsPath + '\\')),
    onDidChangeWorkspaceFolders: event('folders'), onDidSaveTextDocument: event('save'),
    onDidCreateFiles: event('create'), onDidDeleteFiles: event('delete'), onDidRenameFiles: event('rename')
};
global.fixtureVscode = {
    workspace, Uri: {file}, window: {activeTextEditor: {}},
    extensions: { getExtension: () => ({packageJSON:{version:'fixture'}}) },
    languages: { registerRenameProvider: () => ({dispose(){}}) },
    WorkspaceEdit: class { constructor(){ this.items=[]; } replace(...args){ this.items.push(args); } },
    Position: class {}, Range: class {}, Selection: class {}
};
global.fixtureContainer = { Log: message => logs.push(message), VSCodeService: {init(){}} };
async function run() {
    const extension = fs.readFileSync('src/extension.ts','utf8');
    const a = extension.indexOf('async function finishActivation(');
    const b = extension.indexOf('function createTreeViews(');
    assert.ok(a > 0 && b > a);
    const source = [
        "import * as vscode from 'vscode';",
        "import {PowerShellRenameProvider} from './services/renameProvider';",
        "import {PowerShellService} from './services/powershellservice';",
        'const Container = global.fixtureContainer, version = "test";',
        'const powerShellService = Container.PowerShellService = Object.create(PowerShellService.prototype);',
        'const createTreeViews = () => [], registerWelcomeCommands = () => {}, waitForPowerShellExtensionTerminal = () => ({});',
        extension.slice(a,b),
        'export {finishActivation, powerShellService, PowerShellRenameProvider};'
    ].join('\n');
    const outfile = path.join(process.env.RUNNER_TEMP,mode + '-workspace.cjs');
    await esbuild.build({
        stdin:{contents:source,loader:'ts',resolveDir:path.resolve('src')}, outfile, bundle:true, format:'cjs',platform:'node',
        plugins:[{name:'host',setup(build){
            build.onResolve({filter:/^(vscode|\.\.\/container)$/},args => ({path:args.path,namespace:'fixture'}));
            build.onLoad({filter:/.*/,namespace:'fixture'},args => ({contents:args.path === 'vscode'
                ? 'module.exports=global.fixtureVscode;' : 'export const Container=global.fixtureContainer;'}));
        }}]
    });
    const { finishActivation, powerShellService: service, PowerShellRenameProvider } = require(outfile);
    service.Connect = async callback => callback();
    let reply = () => ({Data:null});
    service.invokeMethod = async (method,args) => { sent.push([method,args]); return reply(method,args); };
    const subscriptions = [];
    await finishActivation({subscriptions, globalState:{update(){}}});
    await pause(50);
    assert.deepEqual(sent.splice(0),roots.map(f => ['AddWorkspaceFolder',[f.uri.fsPath]]));
    const files = ['left\\a.ps1','right\\b.psm1','left\\dir','right\\deleted','left\\old','right\\new','right\\old.ps1','left\\new.ps1','left\\save.ps1']
        .map(name => file('C:\\' + name));
    emit('create',{files:files.slice(0,2)});
    emit('delete',{files:files.slice(2,4)});
    emit('rename',{files:[{oldUri:files[4],newUri:files[5]},{oldUri:files[6],newUri:files[7]}]});
    for(let i=0;i<12;i++) emit('save',{uri:files[8]});
    await pause(400);
    const scans = sent.splice(0);
    const paths = scans.flatMap(([method,args]) => method === 'AnalyzeWorkspaceFiles' ? JSON.parse(args[0]) : args);
    result.burst = {calls:scans.length, distinct:new Set(paths).size, paths};
    if (candidate) {
        assert.equal(scans.length,1);
        assert.equal(scans[0][0],'AnalyzeWorkspaceFiles');
        assert.equal(scans[0][1].length,1);
        assert.deepEqual(paths.sort(), files.map(f=>f.fsPath).sort());
        emit('delete',{files:[]});
        emit('create',{files:[{scheme:'untitled', fsPath:'untitled'}]});
        await pause(300);
        assert.equal(sent.length,0);
    } else {
        assert.equal(scans.length,15);
        assert.deepEqual([...new Set(paths)], [files[0],files[2],files[5],files[8]].map(f=>f.fsPath));
    }
    emit('folders',{removed:[root('right')],added:[root('third')]});
    await pause(100);
    assert.deepEqual(sent.splice(0).map(([method,args]) => method + ':' + args[0]).sort(),
        ['AddWorkspaceFolder:C:\\third','RemoveWorkspaceFolder:C:\\right']);
    reply = () => ({Error:'workspace rejected',Data:null});
    const failures = [
        service.AddWorkspaceFolder('A'), service.RemoveWorkspaceFolder('B'), service.AnalyzeWorkspaceFile('C'),
        service.GetFunctionDefinitions('file','root'), service.RenameSymbol('new','root',{})
    ];
    const outcomes = await Promise.allSettled(failures);
    result.rejected = outcomes.filter(x=>x.status === 'rejected').length;
    assert.equal(result.rejected,candidate ? failures.length : 0);
    if (candidate) {
        sent.length=0;
        await assert.rejects(service.AnalyzeWorkspaceFiles(['a','b']),/workspace rejected/);
        assert.equal(sent.length,1);
        sent.length=0;
        reply = method => method === 'AnalyzeWorkspaceFiles' ? {Error:'Method not found: AnalyzeWorkspaceFiles'} : {};
        await service.AnalyzeWorkspaceFiles(['a','b']);
        assert.deepEqual(sent.splice(0),[['AnalyzeWorkspaceFiles',['["a","b"]']],['AnalyzeWorkspaceFile',['a']],['AnalyzeWorkspaceFile',['b']]]);
        reply = () => ({Error:'drop this batch'});
        emit('save',{uri:files[0]});
        await pause(300);
        assert.ok(logs.some(m=>m.includes('drop this batch')));
        sent.length=0;
        let releaseScan;
        reply = () => new Promise(resolve=>{releaseScan=resolve;});
        emit('save',{uri:files[0]});
        await pause(200);
        emit('save',{uri:files[1]});
        await pause(200);
        emit('save',{uri:files[2]});
        await pause(200);
        assert.equal(sent.length,1);
        reply = () => ({});
        releaseScan({});
        await pause(300);
        assert.deepEqual(sent.splice(0),[
            ['AnalyzeWorkspaceFiles',[JSON.stringify([files[0].fsPath])]],
            ['AnalyzeWorkspaceFiles',[JSON.stringify([files[1].fsPath,files[2].fsPath])]]
        ]);
        result.slowScanCoalesced = true;
        reply = () => ({Error:'Method not found: Unexpected'});
        await assert.rejects(service.AnalyzeWorkspaceFiles(['a','b']),/Method not found: Unexpected/);
        assert.equal(sent.length,1);
        sent.length=0;
        reply = () => Promise.reject(new Error('timeout'));
        await assert.rejects(service.AnalyzeWorkspaceFiles(['a','b']),/timeout/);
        assert.equal(sent.length,1);
        result.fallbackOnlyWhenMissing = true;
    }
    const provider = new PowerShellRenameProvider();
    const document = { uri:files[0], fileName:files[0].fsPath, lineCount:1, version:1, getText:()=>'$a',
        lineAt:()=>({range:{end:{character:2}},firstNonWhitespaceCharacterIndex:0,text:'$a'}) };
    const position = {line:0,character:1};
    const edits = [{FileName:document.fileName,Type:1,Start:{Line:0,Character:0},End:{Line:0,Character:2},Content:'$b'}];
    for (const scenario of ['unchanged','edited','closed','cancelled']) {
        document.isClosed=false;
        const token = {isCancellationRequested:false};
        let release;
        reply = () => new Promise(resolve=>{release=resolve;});
        const pending = provider.provideRenameEdits(document,position,'b',token);
        if (scenario === 'edited') document.version++;
        if (scenario === 'closed') document.isClosed=true;
        if (scenario === 'cancelled') token.isCancellationRequested=true;
        release({Data:edits});
        const answer = await pending;
        result[scenario] = answer?.items.length ?? 0;
        assert.equal(result[scenario], candidate && scenario !== 'unchanged' ? 0 : 1);
    }
    reply=()=>({});
    sent.length=0;
    if(candidate) {
        await provider.provideRenameEdits(document, position, 'b', {isCancellationRequested:true});
        assert.equal(sent.length,0);
    }
    if (candidate) emit('save',{uri:files[0]});
    subscriptions.forEach(d=>d.dispose());
    emit('save',{uri:files[1]});
    await pause(300);
    result.listenersAfterDispose = Object.values(events).reduce((n,s)=>n+s.size,0);
    assert.equal(result.listenersAfterDispose,candidate?0:5);
    assert.equal(sent.length,candidate?0:1);
}
run().catch(error=>{console.error(error); process.exitCode=1;}).finally(()=>{
    console.log(JSON.stringify(result));
    fs.writeFileSync(path.join(process.env.RUNNER_TEMP,'results',mode+'.json'),JSON.stringify(result,null,2));
});
