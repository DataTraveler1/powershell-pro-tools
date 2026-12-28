// Bundle the real module tree, base provider, settings and version comparator.
// Only the extension host and service boundary are supplied by the fixture.
const { createRequire } = require('module');
const path = require('path');
const esbuild = createRequire(path.resolve('package.json'))('esbuild');
esbuild.build({
    entryPoints: ['src/treeView/moduleTreeView.ts'],
    bundle: true, platform: 'node', format: 'cjs', target: 'node12',
    outfile: 'out/probe/module-view.js', metafile: true,
    plugins: [{
        name: 'module-tree-boundaries',
        setup(build) {
            build.onResolve({filter: /^(vscode|\.\.\/container)$/}, args => ({
                path: args.path, namespace: 'fixture'
            }));
            build.onLoad({filter: /.*/, namespace: 'fixture'}, args => ({
                contents: args.path === 'vscode'
                    ? 'module.exports = global.mockHost;'
                    : 'export const Container = global.mockContainer;'
            }));
        }
    }]
}).then(result => {
    const inputs = Object.keys(result.metafile.inputs);
    for (const file of ['treeView/moduleTreeView', 'treeView/treeViewProvider', 'settings', 'utilities/versioning']) {
        if (!inputs.includes('src/' + file + '.ts')) throw new Error('Missing source ' + file);
    }
    console.log('Source inputs', inputs);
}).catch(error => { console.error(error); process.exitCode = 1; });
