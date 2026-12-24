using System;
using System.Collections.Generic;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Language;
using PowerShellProTools.Host.Refactoring;
using Xunit;

namespace ForkOnly
{
    public class EditProbe
    {
        private static string Apply(string input, bool extract = false)
        {
            var lines = input.Split('\n');
            var request = new RefactorRequest
            {
                Type = extract ? RefactorType.ExtractFunction : RefactorType.ConvertToSplat,
                Properties = new List<RefactoringProperty>(),
                EditorState = new TextEditorState
                {
                    Content = input,
                    FileName = @"C:\Fixture.ps1",
                    SelectionStart = new TextPosition(),
                    SelectionEnd = extract ? new TextPosition { Line = lines.Length - 1, Character = lines.Last().Length } : new TextPosition()
                }
            };
            if (extract)
                request.Properties.Add(new RefactoringProperty { Type = RefactorProperty.Name, Value = "Read-Example" });
            var edits = RefactorService.Refactor(request).ToArray();
            Assert.Equal(extract ? 1 : 2, edits.Length);
            Assert.Equal(TextEditType.Replace, edits.Last().Type);
            Assert.Equal(input.Length, edits.Last().End.Index);
            Assert.Equal(lines.Length - 1, edits.Last().End.Line);
            Assert.Equal(lines.Last().Length, edits.Last().End.Character);
            if (!extract) Assert.Equal(TextEditType.Insert, edits[0].Type);
            // Apply original-document ranges back to front, including ties at offset zero.
            var output = input;
            foreach (var edit in edits.Reverse())
            {
                Assert.Equal(0, edit.Start.Line);
                Assert.Equal(0, edit.Start.Character);
                Assert.Equal(0, edit.Start.Index);
                if (edit.Type == TextEditType.Replace)
                    output = output.Remove(edit.Start.Index, edit.End.Index - edit.Start.Index);
                output = output.Insert(edit.Start.Index, edit.Content);
            }
            Parser.ParseInput(output, out _, out ParseError[] errors);
            Assert.Empty(errors);
            return output;
        }

        private static string Run(string script)
        {
            using var ps = PowerShell.Create();
            var result = ps.AddScript(script).Invoke<string>();
            Assert.False(ps.HadErrors, string.Join(Environment.NewLine, ps.Streams.Error));
            return Assert.Single(result);
        }

        [Fact]
        public void ApplyTwoRealEditsAndParseAllFourResults()
        {
            var expected = "$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\nGet-Process @Parameters";
            Assert.Equal(expected, Apply("Get-Process -Name 'Notepad'"));
            Assert.Equal(expected, Apply("Get-Process -Name Notepad"));
            Assert.Equal(expected.Replace("}\r\n", "\tSomething = (Get-Something)\r\n}\r\n"),
                Apply("Get-Process -Name 'Notepad' -Something (Get-Something)"));
            Assert.Equal(expected.Replace("}\r\n", "\tConfirm = $true\r\n}\r\n"),
                Apply("Get-Process -Name:Notepad -Confirm:$true"));
        }

        [Fact]
        public void ComparePositionalBinding()
        {
            const string preamble = "function Invoke-Example { param($Name, [switch]$Loud) " +
                "\"$Name|$Loud|$($args -join ',')\" }\r\n$third = 'three'\r\n";
            foreach (var cmd in new[]
            {
                "Invoke-Example -Name Start Something",
                "Invoke-Example 'one two' -Name Start $third (1 + 2) -Loud",
                "Invoke-Example -Name:Start 'one two' 'it''s fine' $third",
                "Invoke-Example -Name Start 'extra words' -Loud"
            })
                Assert.Equal(Run(preamble + cmd), Run(preamble + Apply(cmd)));
            Assert.Equal("$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\nGet-Process @Parameters Something",
                Apply("Get-Process -Name Notepad Something"));
        }

        [Fact]
        public void PreserveLiteralInExtractedFunction()
        {
            const string input = "    if ($Version) {\r\n        \"[version]'$Version'\"\r\n    }\r\n\r\n    'done'";
            var script = Apply(input, true);
            Assert.StartsWith("    function Read-Example\r\n", script);
            Assert.Contains("            $Version\r\n", script);
            Assert.Contains("\"[version]'$Version'\"", script);
            Assert.DoesNotContain("[version]$Version", script);
            Assert.Equal("done", Run(script + "\r\nRead-Example -Version ''"));
            Assert.Equal("[version]'01.02'|done", Run(script + "\r\n(Read-Example -Version '01.02') -join '|'"));
        }
    }
}
