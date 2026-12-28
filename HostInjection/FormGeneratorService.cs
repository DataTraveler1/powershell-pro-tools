using IMS.FormDesigner;
using PowerShellProTools.Common;
using System;
using System.Collections;
using System.IO;
using System.Management.Automation;

namespace PowerShellProTools.Host
{
    public class FormGeneratorService : IFormGeneratorService
    {
        public void GenerateWinForm(string codeFilePath, string formPath, bool package)
        {
            var formGenerator = new FormGenerator();

            var text = File.ReadAllText(codeFilePath);

            var scriptBlock = ScriptBlock.Create(text);

            var path = formPath;
            var designer = Path.ChangeExtension(formPath, ".designer.ps1");

            var designerOutput = formGenerator.GenerateForm(scriptBlock);
            var logicOutput = formGenerator.GenerateLogic(text, codeFilePath, designer);

            File.WriteAllText(path, logicOutput);
            File.WriteAllText(designer, designerOutput);

            if (package)
            {
                PackageForm(path);
            }
        }

        private static void PackageForm(string formPath)
        {
            // Use the cmdlets shipped alongside this extension, even if a different version is installed.
            var moduleRoot = Path.GetDirectoryName(typeof(FormGeneratorService).Assembly.Location);
            var manifest = Path.Combine(moduleRoot, "..", "PowerShellProTools", "PowerShellProTools.psd1");
            var config = new Hashtable
            {
                ["Root"] = formPath,
                ["OutputPath"] = Path.GetDirectoryName(formPath),
                ["Bundle"] = new Hashtable { ["Enabled"] = true, ["Modules"] = true },
                ["Package"] = new Hashtable
                {
                    ["Enabled"] = true,
                    ["OutputName"] = Path.GetFileNameWithoutExtension(formPath),
                    ["DotNetVersion"] = "net472",
                    ["RuntimeIdentifier"] = "win-x64"
                }
            };

            using (var ps = PowerShell.Create())
            {
                ps.AddCommand("Import-Module").AddParameter("Name", manifest)
                    .AddParameter("ErrorAction", ActionPreference.Stop).Invoke();
                ps.Commands.Clear();

                var results = ps.AddCommand("Merge-Script").AddParameter("Config", config)
                    .AddParameter("ErrorAction", ActionPreference.Stop).Invoke();
                var expected = Path.ChangeExtension(formPath, ".exe");
                if (results.Count != 1 || !Equals(results[0].Properties["Success"]?.Value, true) ||
                    !string.Equals(results[0].Properties["OutputFileName"]?.Value as string, expected, StringComparison.OrdinalIgnoreCase) ||
                    !File.Exists(expected))
                {
                    throw new InvalidOperationException("The packager did not produce the expected application.");
                }
            }
        }
    }
}
