const fs = require('fs');
const path = require('path');
const assert = require('assert').strict;

module.exports = async function({editor,commands,results,root,select}) {
    for (const name of ['during-generation','rollback','editor-changed','alias','decline-form']) {
        const dir = path.join(root,name);
        fs.mkdirSync(dir);
        const input = path.join(dir,'Input.ps1');
        const logic = path.join(dir,'Input.form.ps1');
        const designer = path.join(dir,'Input.form.designer.ps1');
        const original = 'function Get-Fixture { param([string]$Name) "test:$Name" }';
        fs.writeFileSync(input,original);
        if (name === 'alias') fs.linkSync(input,logic);
        else fs.writeFileSync(logic,'old logic');
        fs.writeFileSync(designer,'old designer');
        editor.window.activeTextEditor = {document:{fileName:input}};
        editor.workspace.textDocuments = [editor.window.activeTextEditor.document,{fileName:designer,isDirty:false}];
        const item = {name,calls:[],warnings:[],errors:[],messages:[],offered:false};
        results.push(item);
        select(item);
        const link = fs.linkSync;
        const oldPush = item.calls.push;
        item.calls.push = function(...args) {
            if (name === 'during-generation') fs.writeFileSync(logic,'external edit');
            if (name === 'editor-changed') editor.workspace.textDocuments[1].isDirty = true;
            return oldPush.apply(this,args);
        };
        if (name === 'rollback') {
            fs.linkSync = (from,to) => {
                if (to === designer && !from.endsWith('.previous')) {
                    item.injected = true;
                    throw Error('Injected failure before replacing the designer');
                }
                return link(from,to);
            };
        }
        try { await commands['powershell.generateWinForm'](); } finally { fs.linkSync = link; }
        console.log(JSON.stringify(item));
        assert.equal(fs.readFileSync(input,'utf8'),original);
        assert.equal(fs.readFileSync(logic,'utf8'),name === 'alias' ? original : name === 'during-generation' ? 'external edit' : 'old logic');
        assert.equal(fs.readFileSync(designer,'utf8'),'old designer');
        assert.equal(item.calls.length,['alias','decline-form'].includes(name) ? 0 : 1);
        assert.equal(item.errors.length,name === 'decline-form' ? 0 : 1);
        assert.equal(fs.readdirSync(dir).length,3);
        if (name === 'rollback') assert(item.injected);
        item.preserved = true;
    }
};
