const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: pause } = require('node:timers/promises');
const esbuild = require(require.resolve('esbuild', { paths: [process.cwd()] }));
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.GITHUB_REPOSITORY !== 'DataTraveler1/powershell-pro-tools') throw Error('Hosted Windows only');
const root = fs.mkdtempSync(path.join(process.env.RUNNER_TEMP, "PSES' test-"));
const log = path.join(root, 'window1');
const storage = path.join(root, 'storage');
const sessions = path.join(storage, 'sessions');
const installation = path.join(root, 'extension');
const modules = path.join(installation, 'modules', 'PowerShellEditorServices');
const exe = path.join(root, 'pwsh.exe');
const main = 'PowerShell Extension';
const expected = 'active registration';
const quote = value => "'" + value.replaceAll("'", "''") + "'";
const sessionFile = id => path.join(sessions, 'PSES-VSCode-222-' + id + '.json');
process.env.VSCODE_PID = '222';
for (const dir of [sessions, log]) fs.mkdirSync(dir, {recursive:true});
for (const id of [100001,100002]) fs.writeFileSync(sessionFile(id), '');
for (const pid of [51,52]) fs.writeFileSync(path.join(log, 'StartEditorServices-' + pid + '.log'), '');
const api = {
    async getPowerShellVersionDetails(id) { assert.equal(id, expected); return {exePath:exe.toUpperCase()}; },
    getStorageUri() { return {fsPath:storage}; },
    getLogUri() { return {fsPath:log}; }
};
const extension = {id:'ms-vscode.PowerShell', extensionPath:installation, exports:api, isActive:true};
let writes = 0, prompts = 0, picker;
function forbidden() { writes++; throw Error('Unexpected mutation'); }
const window = {
    terminals:[],
    async showQuickPick(items) { prompts++; return picker(items); }
};
function terminal(pid, json = 100001, changes = {}) {
    const command = 'Import-Module ' + quote(path.join(modules, 'PowerShellEditorServices.psd1')) +
        "; Start-EditorServices -HostName 'Visual Studio Code Host' -HostProfileId 'Microsoft.VSCode' " +
        '-EnableConsoleRepl -LogPath ' + quote(log) + ' -SessionDetailsPath ' + quote(sessionFile(json)) + ' -FeatureFlags @() ';
    return {
        name:main, processId: Promise.resolve(pid),
        creationOptions: { name:main, isTransient:true, shellPath:exe, shellArgs:['-NoProfile','-Command',command], ...changes },
        sendText:forbidden, show:forbidden, hide:forbidden, dispose:forbidden
    };
}

async function run() {
    const output = path.join(root, 'identity.cjs');
    await esbuild.build({
        entryPoints:['src/services/powerShellSession.ts'], platform:'node', bundle:true,
        target:'node12', format:'cjs', outfile:output, plugins:[{
            name:'observe',
            setup(build) {
                build.onResolve({filter:/^vscode$/}, () => ({path:'vscode', namespace:'test'}));
                build.onLoad({filter:/.*/, namespace:'test'}, () => ({contents:'module.exports = global.testEditor;'}));
            }
        }]
    });
    global.testEditor = {window, commands:{executeCommand:forbidden}};
    const {resolvePowerShellSession:resolve, isCurrentPowerShellSession:current} = require(output);
    async function attempt(terminals, interactive=false, ext=extension) {
        window.terminals = terminals;
        return resolve(ext, expected, interactive);
    }
    const real = terminal(51);
    const duplicate = terminal(52,100002);
    const debug = terminal(51);
    debug.creationOptions.shellArgs[2] += '-DebugServiceOnly ';
    const bystanders = [
        terminal(51,100001,{name:main+' (TEMP)'}), terminal(51,100001,{pty:{}}),
        terminal(51,100001,{isTransient:false}), terminal(51,100001,{shellArgs:[]}),
        terminal(51,100001,{shellPath:path.join(root,'other.exe')}),
        terminal(51,100001,{shellArgs:['-Command','Start-EditorServices']}),
        {name:main,processId:Promise.resolve(51),sendText:forbidden},
        terminal(51,100003), terminal(99), terminal(-1), terminal(undefined), debug,
        {...real, exitStatus:{code:0}}
    ];
    assert.equal(await attempt(bystanders,true),undefined);
    const first = await attempt([...bystanders,real]);
    assert.equal(first.terminal,real);
    assert.equal(first.pid,51);
    assert.equal(current(first),true);
    assert.equal(await attempt([real], false, {...extension, isActive:false}),undefined);
    assert.equal(await attempt([real], false, {...extension, extensionPath:root}),undefined);
    assert.equal(await attempt([real], false, {...extension, exports:{...api,getLogUri:()=>({fsPath:path.join(root,'window2')})}}),undefined);
    process.env.VSCODE_PID = '333';
    assert.equal(await attempt([real]),undefined);
    process.env.VSCODE_PID = '222';
    assert.equal(prompts,0);
    console.log('Verified window, extension, exact launch, marker, real file, executable and positive PID checks');

    assert.equal(await attempt([real,duplicate]),undefined);
    assert.equal(prompts,0);
    picker = items => items[1];
    assert.equal((await attempt([real,duplicate],true)).terminal,duplicate);
    picker = () => undefined;
    assert.equal(await attempt([real,duplicate],true),undefined);
    picker = items => { window.terminals=[duplicate]; return items[0]; };
    assert.equal(await attempt([real,duplicate],true),undefined);
    assert.equal(current(first),false);
    const legacy = {...extension,exports:{...api,getLogUri:undefined}};
    assert.equal(await attempt([real],false,legacy),undefined);
    picker = items => items[0];
    assert.equal((await attempt([real],true,legacy)).terminal,real);
    assert.equal(prompts,4);
    real.processId = Promise.resolve(61);
    assert.equal(current(first),false);
    console.log('Verified ambiguous, legacy, explicit selection, cancellation, closed and reused terminal cases');

    const delayed = terminal(pause(65,51));
    assert.equal((await attempt([delayed])).pid,51);
    const closing = terminal(pause(65,51));
    const waiting = attempt([closing]);
    await pause(20);
    window.terminals = [duplicate];
    assert.equal(await waiting,undefined);
    const unresolved = new Promise(()=>{});
    const before = Date.now();
    await Promise.all([
        attempt([terminal(unresolved)]).then(value=>assert.equal(value,undefined)),
        resolve({...extension,exports:{...api,getPowerShellVersionDetails:()=>unresolved}},expected).then(value=>assert.equal(value,undefined))
    ]);
    assert.ok(Date.now()-before < 5000);
    assert.equal(writes,0);
    console.log('Verified delayed, withdrawn, never-resolving PID and API, zero terminal mutations');

    // Race a new PSES candidate against a delayed PID. The first terminal
    // stays alive and is still listed, but it is no longer unambiguous.
    const starting = terminal(pause(90,51));
    const pending = attempt([starting]);
    await pause(30);
    window.terminals = [starting,duplicate];
    const changed = await pending;
    console.log('Selected despite new candidate:', !!changed);

    // The previous session's JSON may go away before its terminal closes.
    const ready = terminal(51);
    picker = items => {
        fs.renameSync(sessionFile(100001), path.join(root,'retired.json'));
        return items[0];
    };
    const retired = await attempt([ready,duplicate],true);
    console.log('Selected after retirement during explicit choice:', !!retired);
    const expectRace = process.env.PRODUCT.startsWith('ea6d33c');
    assert.equal(!!changed,expectRace);
    assert.equal(!!retired,expectRace);
    assert.equal(writes,0);
}
run().catch(error => {console.error(error); process.exitCode=1;});
