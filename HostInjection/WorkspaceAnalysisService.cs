using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation.Language;
using System.Threading;
using System.Threading.Tasks;

namespace PowerShellProTools.Host
{
    public class WorkspaceAnalysisService
    {
        private readonly List<Workspace> workspaces = new List<Workspace>();

        public void AnalyzeWorkspace(string root)
        {
            var workspace = GetWorkspace(root);
            if (workspace != null) Refresh(workspace, null);
        }

        private static bool IsScript(string path)
        {
            var extension = Path.GetExtension(path);
            return string.Equals(extension, ".ps1", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(extension, ".psm1", StringComparison.OrdinalIgnoreCase);
        }

        private void Refresh(Workspace workspace, HashSet<string> paths)
        {
            lock (workspace.AnalysisLock)
            {
                if (workspace.Removed) return;
                var next = new Workspace(workspace.Root);
                // A directory change can affect any descendant, including deleted scripts.
                if (paths == null || paths.Any(path => Directory.Exists(path) ||
                    path.Equals(workspace.Root, StringComparison.OrdinalIgnoreCase) || Workspace.Contains(path, workspace.Root) ||
                    workspace.FunctionDefinitions.Any(f => Workspace.Contains(path, f.FileName)) ||
                    workspace.Variables.Any(v => Workspace.Contains(path, v.FileName)) ||
                    workspace.ClassDefinitions.Any(c => Workspace.Contains(path, c.FileName))))
                {
                    try
                    {
                        foreach (var file in new DirectoryInfo(workspace.Root).EnumerateFiles("*", SearchOption.AllDirectories))
                        {
                            if (workspace.Removed) return;
                            if (IsScript(file.Name)) AnalyzeFile(next, file);
                        }
                    }
                    catch (DirectoryNotFoundException) { }
                    catch (UnauthorizedAccessException) { return; }
                    catch (IOException) { return; }
                }
                else
                {
                    paths.RemoveWhere(path => !IsScript(path));
                    if (paths.Count == 0) return;
                    next.FunctionDefinitions.AddRange(workspace.FunctionDefinitions.Where(f => !paths.Contains(f.FileName)));
                    next.Variables.AddRange(workspace.Variables.Where(v => !paths.Contains(v.FileName)));
                    next.ClassDefinitions.AddRange(workspace.ClassDefinitions.Where(c => !paths.Contains(c.FileName)));
                    foreach (var path in paths)
                    {
                        if (workspace.Removed) return;
                        var file = new FileInfo(path);
                        if (file.Exists) AnalyzeFile(next, file);
                    }
                }

                if (!workspace.Removed) workspace.Publish(next);
            }
        }

        private void AnalyzeFile(Workspace workspace, FileInfo file)
        {
            string text;
            for (int attempt = 1; ; attempt++)
            {
                try
                {
                    text = File.ReadAllText(file.FullName);
                    break;
                }
                catch (UnauthorizedAccessException)
                {
                    return;
                }
                catch (IOException)
                {
                    if (attempt >= 3 || !file.Exists) return;
                    Thread.Sleep(100);
                }
            }

            if (string.IsNullOrEmpty(text)) return;

            var ast = Parser.ParseInput(text, file.FullName, out Token[] tokens, out ParseError[] errors);

            FindVariables(workspace, file, ast);
            FindFunctions(workspace, file, ast);
            FindClasses(workspace, file, ast);
        }

        private static void FindClasses(Workspace workspace, FileInfo file, ScriptBlockAst ast)
        {
            var typeDefinitions = ast.FindAll(m => m is TypeDefinitionAst, true).Cast<TypeDefinitionAst>();

            foreach (var typeDef in typeDefinitions)
            {
                var classDefinition = new ClassDefinition
                {
                    FileName = file.FullName,
                    Name = typeDef.Name,
                    Character = typeDef.Extent.StartColumnNumber - 1,
                    Line = typeDef.Extent.StartLineNumber - 1
                };

                foreach(var member in typeDef.Members)
                {
                    var memberDefinition = new ClassMemberDefinition
                    {
                        FileName = file.FullName,
                        Name = member.Name,
                        Character = member.Extent.StartColumnNumber - 1,
                        Line = member.Extent.StartLineNumber - 1
                    };

                    classDefinition.Members.Add(memberDefinition);
                }

                var typeExpressionAsts = ast.FindAll(m => m is TypeExpressionAst typeExpression && typeExpression.TypeName.Name?.Equals(typeDef.Name, StringComparison.OrdinalIgnoreCase) == true, true).Cast<TypeExpressionAst>();

                foreach (var typeExpression in typeExpressionAsts)
                {
                    var refLoc = new ReferenceLocation
                    {
                        Ast = typeExpression,
                        FileName = typeExpression.Extent.File,
                        Character = typeExpression.Extent.StartColumnNumber - 1,
                        Line = typeExpression.Extent.StartLineNumber - 1
                    };

                    classDefinition.References.Add(refLoc);
                }

                workspace.ClassDefinitions.Add(classDefinition);
            }
        }

        private static void FindFunctions(Workspace workspace, FileInfo file, ScriptBlockAst ast)
        {
            var funcDefs = ast.FindAll(m => m is FunctionDefinitionAst, true).Cast<FunctionDefinitionAst>();

            foreach (var funcDef in funcDefs)
            {
                var commands = ast.FindAll(m => m is CommandAst commandAst && commandAst.GetCommandName()?.Equals(funcDef.Name, StringComparison.OrdinalIgnoreCase) == true, true).Cast<CommandAst>();

                var functionDefinition = new FunctionDefinition
                {
                    FileName = file.FullName,
                    Name = funcDef.Name,
                    Character = funcDef.Extent.StartColumnNumber - 1,
                    Line = funcDef.Extent.StartLineNumber - 1
                };

                foreach (var command in commands)
                {
                    var commandName = command.GetCommandName().ToLower();
                    var refLoc = new ReferenceLocation
                    {
                        Ast = command,
                        FileName = command.Extent.File,
                        Character = command.Extent.StartColumnNumber - 1,
                        Line = command.Extent.StartLineNumber - 1
                    };

                    functionDefinition.References.Add(refLoc);
                }

                var functionLocalVariables = funcDef.FindAll(m => m is VariableExpressionAst variable &&
                    variable.FindParent<FunctionDefinitionAst>() == funcDef, true).Cast<VariableExpressionAst>();

                functionDefinition.Variables.AddRange(functionLocalVariables);

                workspace.FunctionDefinitions.Add(functionDefinition);
            }
        }

        private static void FindVariables(Workspace workspace, FileInfo file, ScriptBlockAst ast)
        {
            var globalVariables = ast.FindAll(m => m is VariableExpressionAst && !m.IsNestedInFunction(), true)
                .Cast<VariableExpressionAst>()
                .Select(m => new VariableInfo
                {
                    FileName = file.FullName,
                    Ast = m,
                    Name = m.VariablePath.UserPath
                });

            workspace.Variables.AddRange(globalVariables);
        }

        public IEnumerable<FunctionDefinition> GetFunctionDefinitions(string file, string root)
        {
            var workspace = GetWorkspace(root);
            if (workspace == null) return Array.Empty<FunctionDefinition>();
            return workspace.FunctionDefinitions.Where(m => m.FileName.Equals(file, StringComparison.OrdinalIgnoreCase));
        }

        public Workspace AddWorkspace(string root)
        {
            return RegisterWorkspace(root, false);
        }

        internal Workspace RegisterWorkspace(string root, bool background)
        {
            Workspace workspace;
            lock (workspaces)
            {
                workspace = GetWorkspace(root);
                if (workspace != null) return workspace;
                workspace = new Workspace(root);
                workspaces.Add(workspace);
            }

            if (background) Task.Run(() => Refresh(workspace, null));
            else Refresh(workspace, null);
            return workspace;
        }

        public void AnalyzeFile(string file)
        {
            AnalyzeFiles(new[] { file });
        }

        public void AnalyzeFiles(IEnumerable<string> files)
        {
            var paths = new HashSet<string>(files.Where(path => !string.IsNullOrEmpty(path)), StringComparer.OrdinalIgnoreCase);
            Workspace[] roots;
            lock (workspaces) roots = workspaces.ToArray();

            foreach (var workspace in roots)
            {
                var changes = new HashSet<string>(paths.Where(path =>
                    workspace.InWorkspace(path) || Workspace.Contains(path, workspace.Root)), StringComparer.OrdinalIgnoreCase);
                if (changes.Count != 0) Refresh(workspace, changes);
            }
        }

        public void RemoveWorkspace(string root)
        {
            lock (workspaces)
            {
                var workspace = GetWorkspace(root);
                if (workspace == null) return;
                workspace.Removed = true;
                workspaces.Remove(workspace);
            }
        }

        public Workspace GetWorkspace(string root)
        {
            lock (workspaces)
            {
                return workspaces.FirstOrDefault(m => m.Root.Equals(root, StringComparison.OrdinalIgnoreCase));
            }
        }
    }

    public class ClassDefinition
    {
        public string Name { get; set; }
        public string FileName { get; set; }
        public int Line { get; set; }
        public int Character { get; set; }
        public TypeDefinitionAst Ast { get; set; }
        public List<ClassMemberDefinition> Members { get; set; } = new List<ClassMemberDefinition>();
        public List<ReferenceLocation> References { get; set; } = new List<ReferenceLocation>();
    }

    public class ClassMemberDefinition
    {
        public string Name { get; set; }
        public string FileName { get; set; }
        public int Line { get; set; }
        public int Character { get; set; }
    }

    public class FunctionDefinition
    {
        public string Name { get; set; }
        public string FileName { get; set; }
        public int Line { get; set; }
        public int Character { get; set; }
        // Keep parent-linked PowerShell syntax trees inside the host.
        [Newtonsoft.Json.JsonIgnore]
        public FunctionDefinitionAst Ast { get; set; }
        public List<ReferenceLocation> References { get; set; } = new List<ReferenceLocation>();
        [Newtonsoft.Json.JsonIgnore]
        public List<VariableExpressionAst> Variables { get; set; } = new List<VariableExpressionAst>();
    }

    public class VariableInfo
    {
        public string Name { get; set; }
        public string FileName { get; set; }
        public VariableExpressionAst Ast { get; set; }
    }

    public class ReferenceLocation
    {
        [Newtonsoft.Json.JsonIgnore]
        public Ast Ast { get; set; }
        public string FileName { get; set; }
        public int Line { get; set; }
        public int Character { get; set; }
    }

    public class Workspace
    {
        public Workspace(string root)
        {
            Root = root;
        }

        public bool InWorkspace(string path)
        {
            return Root.Equals(path, StringComparison.OrdinalIgnoreCase) || Contains(Root, path);
        }

        internal static bool Contains(string directory, string path)
        {
            if (!path.StartsWith(directory, StringComparison.OrdinalIgnoreCase)) return false;
            if (path.Length == directory.Length) return false;
            return directory.EndsWith(Path.DirectorySeparatorChar.ToString(), StringComparison.Ordinal) ||
                path[directory.Length] == Path.DirectorySeparatorChar || path[directory.Length] == Path.AltDirectorySeparatorChar;
        }

        private sealed class Index
        {
            public readonly List<ClassDefinition> Classes = new List<ClassDefinition>();
            public readonly List<FunctionDefinition> Functions = new List<FunctionDefinition>();
            public readonly List<VariableInfo> Variables = new List<VariableInfo>();
        }

        private volatile Index index = new Index();
        internal volatile bool Removed;
        internal void Publish(Workspace next) => index = next.index;
        public object AnalysisLock { get; set; } = new object();
        public string Root { get; set; }
        public List<ClassDefinition> ClassDefinitions => index.Classes;
        public List<FunctionDefinition> FunctionDefinitions => index.Functions;
        public List<VariableInfo> Variables => index.Variables;
    }
}
