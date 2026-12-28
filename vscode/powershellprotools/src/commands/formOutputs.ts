import * as crypto from 'crypto';
import * as fs from 'fs';
import * as path from 'path';
import * as vscode from 'vscode';
import { Container } from '../container';

function fingerprint(file: string, expectedLinks: number = 1) {
    let stat: fs.Stats;
    try {
        stat = fs.lstatSync(file);
    } catch (error) {
        if (error.code === 'ENOENT') {
            return undefined;
        }
        throw error;
    }
    if (!stat.isFile() || stat.nlink !== expectedLinks) {
        throw new Error(`Cannot safely replace a directory or linked file: ${file}.`);
    }
    const hash = crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
    return [stat.dev, stat.ino, stat.mtimeMs, hash].join('/');
}

function checkEditors(files: string[]) {
    const names = files.map(file => path.resolve(file).toLowerCase());
    const dirty = vscode.workspace.textDocuments.find(doc => doc.isDirty &&
        names.indexOf(path.resolve(doc.fileName).toLowerCase()) >= 0);
    if (dirty) {
        throw new Error(`Save or discard pending edits in ${dirty.fileName} before generating the form.`);
    }
}

function verifyUnchanged(files: string[], before: string[]) {
    files.forEach((file, index) => {
        if (fingerprint(file) !== before[index]) {
            throw new Error(`File changed during generation: ${file}. Try again.`);
        }
    });
    checkEditors(files);
}

export async function generateFormOutputs(packageForm: boolean): Promise<{ file: string; verify: () => void } | undefined> {
    const editor = vscode.window.activeTextEditor;
    if (!editor || !/\.ps1$/i.test(editor.document.fileName)) {
        throw new Error('You must open a .ps1 file to generate a Windows Form.');
    }
    const source = editor.document.fileName;
    const base = source.slice(0, -4) + '.form';
    const outputs = [base + '.ps1', base + '.designer.ps1'];
    if (packageForm) {
        outputs.push(base + '.exe');
    }
    const files = [source, ...outputs];
    checkEditors(files);
    const original = files.map(file => fingerprint(file));
    if (!original[0]) {
        throw new Error('Save the source script before generating a form.');
    }

    const existing = outputs.filter((file, index) => original[index + 1]);
    if (existing.length) {
        const choice = await vscode.window.showWarningMessage(
            `Generating this form will overwrite the following files.\n${existing.join('\n')}`,
            { modal: true }, 'Overwrite');
        if (choice !== 'Overwrite') {
            return;
        }
        verifyUnchanged(files, original);
    }

    // Never give a remote or older host write access to the actual output paths.
    const stage = fs.mkdtempSync(path.join(path.dirname(source), '.form-'));
    const staged = outputs.map(file => path.join(stage, path.basename(file)));
    const backups = staged.map(file => file + '.previous');
    let recover = false;
    try {
        if (packageForm) {
            await Container.PowerShellService.GenerateTool(source, staged[0]);
        } else {
            await Container.PowerShellService.GenerateWinForm(source, staged[0]);
        }
        const generated = staged.map(file => {
            const stamp = fingerprint(file);
            if (!stamp || !fs.statSync(file).size) {
                throw new Error(`Missing generated file: ${path.basename(file)}.`);
            }
            return stamp;
        });
        if (fs.readFileSync(staged[0], 'utf8').includes(stage)) {
            throw new Error('The form generator did not produce portable scripts. Reload the extension.');
        }
        verifyUnchanged(files, original);

        const installed: number[] = [];
        const moved: number[] = [];
        try {
            outputs.forEach((file, index) => {
                if (original[index + 1]) {
                    // Establish a recovery link before removing the original name.
                    // A volume without link support fails with all originals in place.
                    fs.linkSync(file, backups[index]);
                    if (fingerprint(file, 2) !== original[index + 1]) {
                        throw new Error(`File changed before replacement: ${file}.`);
                    }
                    fs.unlinkSync(file);
                    moved.push(index);
                }
                // Creating a link fails if a concurrent writer took this name.
                fs.linkSync(staged[index], file);
                installed.push(index);
            });
            outputs.forEach((file, index) => {
                if (fingerprint(file, 2) !== generated[index]) {
                    throw new Error(`Output changed during replacement: ${file}.`);
                }
            });
        } catch (error) {
            for (const index of installed.reverse()) {
                try {
                    if (fingerprint(outputs[index], 2) !== generated[index]) {
                        throw new Error('Output changed.');
                    }
                    fs.unlinkSync(outputs[index]);
                } catch {
                    recover = true;
                }
            }
            for (const index of moved.reverse()) {
                try {
                    fs.linkSync(backups[index], outputs[index]);
                } catch {
                    recover = true;
                }
            }
            if (recover) {
                throw new Error(`${error.message} Recover the previous files from ${stage}.`);
            }
            throw error;
        }
        return {
            file: packageForm ? outputs[2] : outputs[0],
            verify: () => verifyUnchanged(outputs, generated)
        };
    } finally {
        if (!recover) {
            for (const file of [...staged, ...backups]) {
                try {
                    fs.unlinkSync(file);
                } catch (error) {
                    if (error.code !== 'ENOENT') {
                        Container.Log(`Cannot remove ${file}: ${error.message}`);
                    }
                }
            }
            try {
                fs.rmdirSync(stage);
            } catch (error) {
                Container.Log(`Cannot remove ${stage}: ${error.message}`);
            }
        }
    }
}
