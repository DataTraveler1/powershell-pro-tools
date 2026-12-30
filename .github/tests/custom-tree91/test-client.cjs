// Run from vscode/powershellprotools after npm ci.
const assert = require('assert').strict;
const { createRequire } = require('module');
const path = require('path');
const fromExtension = createRequire(path.resolve('package.json'));

async function main() {
    const mode = process.argv[2];
    assert.ok(['original', 'candidate'].includes(mode));
    const out = path.join(process.env.RUNNER_TEMP, 'custom-tree-client.cjs');
    await fromExtension('esbuild').build({
        entryPoints: ['src/treeView/customTreeView.ts'],
        bundle: true, platform: 'node', format: 'cjs', target: 'node12', outfile: out,
        plugins: [{
            name: 'custom-tree-host',
            setup(build) {
                build.onResolve({ filter: /^(vscode|\.\.\/container)$/ }, args => ({ path: args.path, namespace: 'fixture' }));
                build.onLoad({ filter: /.*/, namespace: 'fixture' }, args => ({
                    contents: args.path === 'vscode'
                        ? 'module.exports = global.treeFixture.vscode;'
                        : 'exports.Container = global.treeFixture.container;'
                }));
            }
        }]
    });
    const service = {
        GetTreeViews: async () => [{ Label: 'Root', Tooltip: 'Root tip', Description: 'Root detail' }],
        LoadChildren: async (id, itemPath) => {
            assert.equal(id, 'Root');
            switch (itemPath) {
                case '': return [
                    { Label: 'Group', Tooltip: 'Group tip', Description: 'Group detail', Path: 'Group', TreeViewId: id, HasChildren: true, CanInvoke: true },
                    { Label: 'Leaf', Tooltip: 'Leaf tip', Description: 'Leaf detail', Path: 'Leaf', TreeViewId: id, HasChildren: false, CanInvoke: false }
                ];
                case 'Group': return [{ Label: 'Nested', Description: 'Nested detail', Path: 'Group\\Nested', TreeViewId: id }];
                default: throw Error('Unexpected path ' + itemPath);
            }
        }
    };
    let refresh;
    global.treeFixture = {
        vscode: {
            TreeItem: class { constructor(label, state) { this.label = label; this.collapsibleState = state; } },
            EventEmitter: class { fire() {} },
            TreeItemCollapsibleState: { Collapsed: 1 },
            commands: { registerCommand(name, command) { assert.equal(name, 'customView.refresh'); refresh = command; } }
        },
        container: { PowerShellService: service }
    };
    const { CustomTreeViewProvider } = require(out);
    const provider = new CustomTreeViewProvider();
    for (let pass = 1; pass <= 2; pass++) {
        const [root] = await provider.getChildren();
        const [parent, leaf] = await provider.getChildren(root);
        const [nested] = await provider.getChildren(parent);
        const nodes = [root, parent, leaf, nested].map(x => provider.getTreeItem(x));
        const labels = nodes.map(x => x.label);
        const tips = nodes.map(x => x.tooltip);
        const details = nodes.map(x => x.description);
        assert.deepEqual(labels, ['Root', 'Group', 'Leaf', 'Nested']);
        assert.deepEqual(tips, ['Root tip', 'Group tip', 'Leaf tip', undefined]);
        assert.deepEqual(details, mode === 'candidate'
            ? ['Root detail', 'Group detail', 'Leaf detail', 'Nested detail']
            : ['Root detail', 'Group tip', 'Leaf tip', undefined]);
        assert.equal(parent.contextValue, 'customViewItem');
        assert.equal(leaf.contextValue, null);
        assert.equal(nested.path, 'Group\\Nested');
        console.log('Custom view', pass, mode, JSON.stringify({ labels, tips, details }));
        refresh();
    }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
