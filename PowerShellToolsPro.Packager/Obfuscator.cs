using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Xml.Linq;

namespace PowerShellToolsPro.Packager
{
    public class Obfuscator
    {
        public string Obfuscate(string assemblyPath, string destinationPath, string powerShellVersion)
        {
            if (powerShellVersion == "Windows PowerShell")
            {
                ObfuscateWinPS(assemblyPath, destinationPath);
                return destinationPath;
            }
            else
            {
                Output?.Invoke(this, "Skipping obfuscation for PowerShell Core packages because mutating .NET single-file bundle metadata can increase antivirus false positives.");
                return assemblyPath;
                //return ObfuscatePS(assemblyPath, destinationPath);
            }
        }

        public void ObfuscateWinPS(string assemblyPath, string destinationPath)
        {
            using (var workspace = new Workspace(assemblyPath))
            {
                ExtractObfuscar(workspace.ToolPath);
                RunObfuscar(workspace.ToolPath, workspace.ConfigPath);
                File.Copy(workspace.OutputPath, Path.Combine(destinationPath, Path.GetFileName(assemblyPath)), true);
                Output?.Invoke(this, "Obfuscation complete: " + destinationPath);
            }
        }

        public string ObfuscatePS(string assemblyPath, string destinationPath)
        {
            var dllPath = Path.ChangeExtension(assemblyPath, ".dll");
            using (var workspace = new Workspace(dllPath))
            {
                StartDotNet("new tool-manifest", workspace.Root);
                StartDotNet("tool install --local Obfuscar.GlobalTool --version 2.2.33", workspace.Root);
                StartDotNet($"tool run obfuscar.console \"{workspace.ConfigPath}\"", workspace.Root);
                File.Copy(workspace.OutputPath, dllPath, true);
                Output?.Invoke(this, "Obfuscation complete: " + destinationPath);
            }
            return assemblyPath;
        }

        public event EventHandler<string> Output;

        private static string StartDotNet(string arguments, string workingDirectory, string exe = "dotnet")
        {
            var process = new Process();
            process.StartInfo = new ProcessStartInfo(exe, arguments);
            process.StartInfo.WindowStyle = ProcessWindowStyle.Hidden;
            process.StartInfo.WorkingDirectory = workingDirectory;
            process.StartInfo.CreateNoWindow = true;
            process.StartInfo.UseShellExecute = false;
            process.StartInfo.RedirectStandardOutput = true;
            process.StartInfo.RedirectStandardError = true;

            try
            {
                process.Start();
            }
            catch (Win32Exception ex)
            {
                if (ex.NativeErrorCode == 2)
                {
                    throw new Exception("You need to install .NET Core SDK to use packaging. You can download it from Microsoft. https://dotnet.microsoft.com/download");
                }
                throw;
            }

            var output = process.StandardOutput.ReadToEnd();
            var error = process.StandardError.ReadToEnd();
            process.WaitForExit();

            if (process.ExitCode != 0)
            {
                throw new Exception("Failed to build.");
            }

            return output;
        }

        private void RunObfuscar(string toolPath, string configurationFile)
        {
            var process = new Process();
            process.StartInfo = new ProcessStartInfo(toolPath, "\"" + configurationFile + "\"");
            process.EnableRaisingEvents = true;
            process.StartInfo.UseShellExecute = false;
            process.StartInfo.CreateNoWindow = true;
            process.StartInfo.RedirectStandardOutput = true;
            process.StartInfo.RedirectStandardError = true;
            process.Start();
            process.WaitForExit();
            var output = process.StandardOutput.ReadToEnd();
            var errorOutput = process.StandardError.ReadToEnd();
            if (Output != null)
            {
                Output(this, output);
                Output(this, errorOutput);
            }
            if (process.ExitCode != 0)
            {
                throw new Win32Exception(process.ExitCode);
            }
        }

        private void ExtractObfuscar(string toolPath)
        {
            using (var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("PowerShellToolsPro.Packager.Obfuscar.Console.exe"))
            {
                using (var file = new FileStream(toolPath, FileMode.CreateNew, FileAccess.Write))
                {
                    resource.CopyTo(file);
                }
            }
        }

        internal static void InstallGlobalTool(string path)
        {
            StartDotNet("new tool-manifest", Path.GetDirectoryName(path));
            StartDotNet("tool install --local Obfuscar.GlobalTool --version 2.2.33", Path.GetDirectoryName(path));
        }

        private sealed class Workspace : IDisposable
        {
            public string Root { get; }
            public string ToolPath { get; }
            public string ConfigPath { get; }
            public string OutputPath { get; }

            public Workspace(string assemblyPath)
            {
                var assembly = new FileInfo(assemblyPath);
                Root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
                ToolPath = Path.Combine(Root, "Obfuscar.Console.exe");
                ConfigPath = Path.Combine(Root, "obfuscar.xml");
                var output = Path.Combine(Root, "out");
                OutputPath = Path.Combine(output, assembly.Name);

                if (Directory.Exists(Root)) throw new IOException("Unexpected tool workspace.");
                Directory.CreateDirectory(Root);
                try
                {
                    Directory.CreateDirectory(output);
                    var config = new XDocument(
                        new XElement("Obfuscator",
                            new XElement("Var", new XAttribute("name", "InPath"), new XAttribute("value", assembly.DirectoryName)),
                            new XElement("Var", new XAttribute("name", "OutPath"), new XAttribute("value", output)),
                            new XElement("Var", new XAttribute("name", "UseUnicodeNames"), new XAttribute("value", "true")),
                            new XElement("Module", new XAttribute("file", "$(InPath)\\" + assembly.Name))));
                    using (var stream = File.Open(ConfigPath, FileMode.CreateNew, FileAccess.Write))
                    {
                        config.Save(stream);
                    }
                }
                catch
                {
                    Dispose();
                    throw;
                }
            }

            public void Dispose()
            {
                try
                {
                    if ((File.GetAttributes(Root) & FileAttributes.ReparsePoint) != 0) return;
                    File.Delete(ConfigPath);
                    File.Delete(ToolPath);
                    CleanFolder(Path.Combine(Root, ".config"), "dotnet-tools.json");
                    CleanFolder(Path.GetDirectoryName(OutputPath), Path.GetFileName(OutputPath), "Mapping.txt");
                    Directory.Delete(Root);
                }
                catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException)
                {
                    Trace.TraceWarning(ex.Message);
                }
            }

            private static void CleanFolder(string folder, params string[] names)
            {
                if (!Directory.Exists(folder) || (File.GetAttributes(folder) & FileAttributes.ReparsePoint) != 0) return;
                foreach (var name in names) File.Delete(Path.Combine(folder, name));
                Directory.Delete(folder);
            }
        }
    }
}
