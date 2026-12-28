const fs = require('node:fs');
const path = require('node:path');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const assert = require('node:assert/strict');
const {setTimeout: delay} = require('node:timers/promises');

async function main() {
    const script = JSON.parse(fs.readFileSync('package.json')).scripts.watch;
    for (const option of ['--target=node12', '--format=cjs', '--external:vscode', '--watch']) assert.ok(script.includes(option));
    const cwd = path.resolve('out/watch-fixture');
    const input = path.join(cwd,'src/extension.ts');
    const bundle = path.join(cwd,'out/extension.js');
    fs.mkdirSync(path.dirname(input), {recursive:true});
    fs.writeFileSync(path.join(cwd,'package.json'),JSON.stringify({private:true,scripts:{watch:script}}));
    fs.writeFileSync(input, 'export const marker: string = "initial-watch-marker";');
    const proc = spawn(process.env.ComSpec, ['/d','/c','npm run watch'], {cwd,stdio:['pipe','inherit','inherit']});
    const done = once(proc, 'exit');
    async function awaitBuild(marker) {
        for (let i=0;i<120;i++) {
            if (fs.existsSync(bundle) && fs.readFileSync(bundle,'utf8').includes(marker)) return;
            if (proc.exitCode !== null) throw Error('Watcher exited prematurely with ' + proc.exitCode);
            await delay(200);
        }
        throw Error('Watch rebuild timed out: ' + marker);
    }
    try {
        await awaitBuild('initial-watch-marker');
        fs.writeFileSync(input, 'export const marker: string = "updated-watch-marker";');
        await awaitBuild('updated-watch-marker');
        console.log('Watch fixture compiled and rebuilt on edit');
    } finally {
        proc.stdin.end();
        const timeout = setTimeout(() => { console.error('Watcher did not exit on stdin close'); process.exit(1); }, 15000);
        const [code] = await done;
        clearTimeout(timeout);
        assert.equal(code,0);
        console.log('Watcher exited cleanly after stdin closed');
    }
}
main().catch(e=>{console.error(e);process.exitCode=1;});
