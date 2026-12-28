using PowerShellProTools.Host;
using PowerShellProTools.Host.Refactoring;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Management.Automation.Language;
using System.Text.RegularExpressions;

namespace PowerShellProTools.Common.Refactoring
{
    public class RenameSymbol 
    {
        public IEnumerable<TextEdit> Refactor(string newName, TextEditorState state, Ast ast, Workspace workspace)
        {
            var results = new List<TextEdit>();

            var variable = ast.GetAstUnderCursor<VariableExpressionAst>(state);
            if (variable != null)
            {
                var path = variable.VariablePath.UserPath;
                var prefix = path.Substring(0, path.LastIndexOf(':') + 1);
                var name = VariableName(newName, prefix);
                if (name == null) return results;

                // Only the supplied document has current offsets. An explicit script block
                // parameter can also shadow a variable in the containing function.
                var owner = VariableOwner(variable, path);
                var changingName = !path.Equals(name, StringComparison.OrdinalIgnoreCase);
                var needsBraces = name.IndexOf('-', prefix.Length) >= 0;
                foreach (var reference in (owner ?? ast).FindAll(node => node is VariableExpressionAst, true).Cast<VariableExpressionAst>())
                {
                    var current = reference.VariablePath.UserPath;
                    // Decline the entire edit if the new name is already bound here, or
                    // a nested parameter would capture a reference to the original name.
                    if (changingName && current.Equals(name, StringComparison.OrdinalIgnoreCase) &&
                        VariableOwner(reference, name, owner) == owner) return Array.Empty<TextEdit>();

                    if (!current.Equals(path, StringComparison.OrdinalIgnoreCase) ||
                        VariableOwner(reference, path) != owner) continue;
                    if (changingName && VariableOwner(reference, name, owner) != owner) return Array.Empty<TextEdit>();

                    // A braced variable is valid in expressions, but @{...} is a hashtable.
                    if (needsBraces && reference.Splatted) return Array.Empty<TextEdit>();
                    var braced = needsBraces || reference.Extent.Text.StartsWith("${", StringComparison.Ordinal);
                    var replacement = reference.Splatted ? "@" + name : braced ? "${" + name + "}" : "$" + name;
                    results.Add(Replace(state.FileName, reference.Extent, replacement));
                }
                return results;
            }

            var functions = ast.FindAll(node => node is FunctionDefinitionAst, true).Cast<FunctionDefinitionAst>().ToArray();
            if (functions.Length == 0 || !IsCommandName(newName)) return results;

            // Use the parser's name token so comments, line breaks and short names
            // occurring inside the keyword cannot move the definition edit.
            var names = FunctionNameTokens(state.Content);
            var definition = functions.FirstOrDefault(f =>
                names.TryGetValue(f.Extent.StartOffset, out var token) && ContainsPosition(token.Extent, state.SelectionStart));
            var commands = ast.FindAll(node => node is CommandAst, true).Cast<CommandAst>().ToArray();
            var functionName = definition?.Name ?? commands.FirstOrDefault(command =>
                command.CommandElements.Count > 0 && ContainsPosition(command.CommandElements[0].Extent, state.SelectionStart))?.GetCommandName();
            if (functionName == null) return results;

            var matches = functions.Where(f => f.Name.Equals(functionName, StringComparison.OrdinalIgnoreCase)).ToArray();
            // Don't rename calls when a definition is ambiguous or could not be edited.
            if (matches.Length != 1 || !names.TryGetValue(matches[0].Extent.StartOffset, out var nameToken) ||
                !nameToken.Text.Equals(functionName, StringComparison.OrdinalIgnoreCase)) return results;

            if (functions.Any(f => f != matches[0] && f.Name.Equals(newName, StringComparison.OrdinalIgnoreCase)))
                return results;

            results.Add(Replace(state.FileName, nameToken.Extent, newName));
            foreach (var command in commands)
            {
                if (command.GetCommandName()?.Equals(functionName, StringComparison.OrdinalIgnoreCase) == true)
                {
                    results.Add(Replace(state.FileName, command.CommandElements[0].Extent, newName));
                }
            }

            return results;
        }

        private static string VariableName(string input, string prefix)
        {
            if (string.IsNullOrEmpty(input)) return null;
            var braced = input.StartsWith("${", StringComparison.Ordinal) && input.EndsWith("}", StringComparison.Ordinal);
            if (braced)
                input = input.Substring(2, input.Length - 3);
            else if (input[0] == '$' || input[0] == '@')
                input = input.Substring(1);

            if (input.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) input = input.Substring(prefix.Length);
            // Renaming a simple variable must not change scope or introduce more expressions.
            var pattern = braced ? @"\A[\p{L}\p{Nd}_]+(?:-[\p{L}\p{Nd}_]+)*\z" : @"\A[\p{L}\p{Nd}_]+\z";
            return Regex.IsMatch(input, pattern) ? prefix + input : null;
        }

        private static Ast VariableOwner(VariableExpressionAst variable, string path, Ast boundary = null)
        {
            for (var parent = variable.Parent; parent != null; parent = parent.Parent)
            {
                // During a prospective rename the original parameter still has its old spelling.
                if (parent == boundary || parent is FunctionDefinitionAst) return parent;
                if (parent is ScriptBlockAst block && block.Parent is ScriptBlockExpressionAst &&
                    block.ParamBlock?.Parameters.Any(p => p.Name.VariablePath.UserPath.Equals(
                        path, StringComparison.OrdinalIgnoreCase)) == true) return block;
            }
            return null;
        }

        private static bool IsCommandName(string name)
        {
            if (string.IsNullOrEmpty(name)) return false;
            var parsed = Parser.ParseInput(name, out var tokens, out var errors);
            return errors.Length == 0 && tokens.Length == 2 && tokens[0].Text == name &&
                parsed.Find(node => node is CommandAst command && command.GetCommandName() == name, false) != null;
        }

        private static Dictionary<int, Token> FunctionNameTokens(string content)
        {
            Parser.ParseInput(content, out var tokens, out _);
            var names = new Dictionary<int, Token>();
            for (var i = 0; i < tokens.Length; i++)
            {
                var keyword = tokens[i];
                if (keyword.Kind != TokenKind.Function && keyword.Kind != TokenKind.Filter &&
                    keyword.Kind != TokenKind.Workflow) continue;

                var next = i + 1;
                while (next < tokens.Length && (tokens[next].Kind == TokenKind.Comment ||
                    tokens[next].Kind == TokenKind.NewLine || tokens[next].Kind == TokenKind.LineContinuation)) next++;
                if (next < tokens.Length) names[keyword.Extent.StartOffset] = tokens[next];
            }
            return names;
        }

        private static TextEdit Replace(string fileName, IScriptExtent extent, string text)
        {
            return new TextEdit
            {
                Content = text,
                FileName = fileName,
                Type = TextEditType.Replace,
                Start = new TextPosition
                {
                    Character = extent.StartColumnNumber - 1,
                    Line = extent.StartLineNumber - 1,
                    Index = extent.StartOffset
                },
                End = new TextPosition
                {
                    Character = extent.EndColumnNumber - 1,
                    Line = extent.EndLineNumber - 1,
                    Index = extent.EndOffset
                }
            };
        }

        private static bool ContainsPosition(IScriptExtent extent, TextPosition position)
        {
            return extent.StartLineNumber <= position.Line + 1 &&
                extent.EndLineNumber >= position.Line + 1 &&
                extent.StartColumnNumber <= position.Character + 1 &&
                extent.EndColumnNumber >= position.Character + 1;
        }
    }
}
