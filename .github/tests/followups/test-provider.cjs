// Use the actual packaged JS with one in-memory export for the private provider.
// Replay the rows returned by the host test. Only the editor and transport are stubs.
const assert = require('assert').strict;
const fs = require('fs');
const Module = require('module');
const path = require('path');
const [file, snapshot, mode] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(snapshot, 'utf8'));
let refresh;
const editor = {
    window: {},
    workspace: {getConfiguration() { return { get(key, fallback) { return fallback; } }; }},
    TreeItem: class { constructor(label, state) { this.label = label; this.collapsibleState = state; } },
    TreeItemCollapsibleState: {Collapsed: 1},
    EventEmitter: class { fire() {} },
    commands: {registerCommand(id, fn) { if (id === 'customView.refresh') refresh = fn; }}
};
const load = Module._load;
const entry = new Module(file, module);
entry.filename = file;
entry.paths = Module._nodeModulePaths(path.dirname(file));
try {
    Module._load = function(id, parent, main) {
        return id === 'vscode' ? editor : load.call(this, id, parent, main);
    };
    entry._compile(fs.readFileSync(file, 'utf8') + '\nmodule.exports = {Container, CustomTreeViewProvider};\n', file);
} finally { Module._load = load; }
const { Container, CustomTreeViewProvider } = entry.exports;
Container._service = {
    async GetTreeViews() { return [{ Label: 'Nested' }]; },
    async LoadChildren(view, node) {
        assert.equal(view, 'Nested');
        assert.ok(node === '' || node === 'Group');
        return node ? data.children : data.parent;
    }
};
async function main() {
    assert.ok(['original', 'candidate'].includes(mode));
    const provider = new CustomTreeViewProvider();
    for (let pass = 1; pass <= 2; pass++) {
        const [root] = await provider.getChildren();
        const [group] = await provider.getChildren(root);
        const [child, other] = await provider.getChildren(group);
        const items = [group, child, other].map(row => provider.getTreeItem(row));
        assert.deepEqual(items.map(x => x.label), ['Group', 'Child', 'Other']);
        assert.deepEqual(items.map(x => x.path), ['Group', 'Group\\Child', 'Group\\Other']);
        assert.deepEqual(items.map(x => x.contextValue), ['customViewItem', 'customViewItem', null]);
        assert.equal(data.parent[0].Description, 'Parent');
        assert.ok(/^Item\d+$/.test(data.children[0].Description));
        assert.equal(group.description, mode === 'candidate' ? 'Parent' : data.parent[0].Tooltip);
        assert.equal(child.description, mode === 'candidate' ? data.children[0].Description : data.children[0].Tooltip);
        console.log('Packaged view', process.version, pass, mode, JSON.stringify(items.map(x => [x.label,x.description])));
        refresh();
    }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
