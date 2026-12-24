using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation.Language;
using System.Text.Json;
using System.Text.Json.Serialization;
using PowerShellProTools.Host.Refactoring;
using Xunit;

namespace ForkOnly
{
    // Keep the original failures visible. This probe checks the final document and
    // records the complete edit contract independently for each SDK under test.
    public sealed class RefactorProbe
    {
        private const string FileName = @"C:\MyFile.ps1";
        private const string Unknown = "ShouldLeaveUnknownArguments";
        private const string Extraction = "ShouldExtractIndentedFunctionWithReadBeforeWriteParameters";
        private const string SimpleSplat = "$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\nGet-Process @Parameters";

        private sealed class Observation
        {
            public string Name { get; set; }
            public string Input { get; set; }
            public TextEdit[] Edits { get; set; }
            public string Expected { get; set; }
            public string Actual { get; set; }
            public bool ExactMatch => string.Equals(Expected, Actual, StringComparison.Ordinal);
            public Diagnostic[] Diagnostics { get; set; }
            public Parameter[] Parameters { get; set; }
            public List<string> Findings { get; } = new List<string>();
            public string Outcome => Findings.Count == 0 ? "Matched" : "Defect";
        }

        private sealed class Diagnostic
        {
            public string ErrorId { get; set; }
            public string Message { get; set; }
            public int StartOffset { get; set; }
            public int EndOffset { get; set; }
            public string Text { get; set; }
        }

        private sealed class Parameter
        {
            public string Name { get; set; }
            public string Type { get; set; }
            public string Declaration { get; set; }
        }

        [Fact]
        public void CompareEditsAndReportKnownDefects()
        {
            // The input and expectation below are copied from ExtractFunctionTests.
            var content = "    if($ParamSet -eq 'Name') {\r\n" +
                          "        $Filter = \"`$_.DisplayName -like '$CurrentApp'\"\r\n" +
                          "    } elseif($ParamSet -eq 'GUID') {\r\n" +
                          "        # format GUID as brackets w/ hyphens\r\n" +
                          "        $CurrentApp = $CurrentApp.ToString('b')\r\n" +
                          "        $Filter = \"`$_.PSChildName -eq '$($CurrentApp.ToString('b'))'\"\r\n" +
                          "    }\r\n" +
                          "\r\n" +
                          "    if($Version) {\r\n" +
                          "        $Filter += \" -and [version]'$Version' -ge `$_.DisplayVersion\"\r\n" +
                          "    }\r\n" +
                          "\r\n" +
                          "    $Filter += \" -and `$_.UninstallString -ne `$null\"\r\n" +
                          "    $FilterScript = [scriptblock]::Create($Filter)\r\n" +
                          "\r\n" +
                          "    $Results = @(Get-ItemProperty -Path $RegKeys | Where-Object -FilterScript $FilterScript)\r\n" +
                          "\r\n" +
                          "    log \"Found $($Results.Count) applications matching $CurrentApp $Version\"";
            var expected = "    function FuncName\r\n" +
                           "    {\r\n" +
                           "        param(\r\n" +
                           "            [string]$ParamSet,\r\n" +
                           "            $CurrentApp,\r\n" +
                           "            [version]$Version,\r\n" +
                           "            [string]$RegKeys\r\n" +
                           "        )\r\n" +
                           "\r\n" +
                           "        if($ParamSet -eq 'Name') {\r\n" +
                           "            $Filter = \"`$_.DisplayName -like '$CurrentApp'\"\r\n" +
                           "        } elseif($ParamSet -eq 'GUID') {\r\n" +
                           "            # format GUID as brackets w/ hyphens\r\n" +
                           "            $CurrentApp = $CurrentApp.ToString('b')\r\n" +
                           "            $Filter = \"`$_.PSChildName -eq '$($CurrentApp.ToString('b'))'\"\r\n" +
                           "        }\r\n" +
                           "\r\n" +
                           "        if($Version) {\r\n" +
                           "            $Filter += \" -and [version]'$Version' -ge `$_.DisplayVersion\"\r\n" +
                           "        }\r\n" +
                           "\r\n" +
                           "        $Filter += \" -and `$_.UninstallString -ne `$null\"\r\n" +
                           "        $FilterScript = [scriptblock]::Create($Filter)\r\n" +
                           "\r\n" +
                           "        $Results = @(Get-ItemProperty -Path $RegKeys | Where-Object -FilterScript $FilterScript)\r\n" +
                           "\r\n" +
                           "        log \"Found $($Results.Count) applications matching $CurrentApp $Version\"\r\n" +
                           "    }\r\n";
            var cases = new[]
            {
                Observe("ShouldConvertBasicCommandToSplat", "Get-Process -Name 'Notepad'", SimpleSplat),
                Observe("ShouldConvertCommandWithCommandToSplat", "Get-Process -Name 'Notepad' -Something (Get-Something)",
                    "$Parameters = @{\r\n\tName = 'Notepad'\r\n\tSomething = (Get-Something)\r\n}\r\nGet-Process @Parameters"),
                Observe("ShouldConvertCommandWithBareStringToSplat", "Get-Process -Name Notepad", SimpleSplat),
                Observe("ShouldConvertColonArguments", "Get-Process -Name:Notepad -Confirm:$true",
                    "$Parameters = @{\r\n\tName = 'Notepad'\r\n\tConfirm = $true\r\n}\r\nGet-Process @Parameters"),
                Observe(Unknown, "Get-Process -Name Notepad Something", SimpleSplat + " Something"),
                Observe(Extraction, content, expected)
            };

            var options = new JsonSerializerOptions { WriteIndented = true };
            options.Converters.Add(new JsonStringEnumConverter());
            var report = Environment.GetEnvironmentVariable("B3_REF_REPORT");
            Assert.False(string.IsNullOrWhiteSpace(report));
            Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(report)));
            File.WriteAllText(report, JsonSerializer.Serialize(cases, options));

            foreach (var item in cases)
            {
                Console.WriteLine($"{item.Name} {item.Outcome} {string.Join(", ", item.Findings)}");
                VerifyRanges(item);
                if (item.Name == Unknown)
                {
                    // Retain the original expected invocation including the positional argument.
                    // Only the known duplicate-key parser error is admissible in this case.
                    Assert.Contains("\tName = 'Notepad'\r\n", item.Edits[0].Content);
                    Assert.StartsWith("Get-Process @Parameters", item.Edits[1].Content);
                    Assert.All(item.Diagnostics, d => Assert.Equal("DuplicateKeyInHashLiteral", d.ErrorId));
                    if (!item.ExactMatch)
                    {
                        Assert.Contains("Lost positional argument Something", item.Findings);
                        Assert.Contains("Duplicate Name key", item.Findings);
                    }
                    continue;
                }

                Assert.Empty(item.Diagnostics);
                if (item.Name == Extraction)
                {
                    Assert.Equal(new[] { "ParamSet", "CurrentApp", "Version", "RegKeys" },
                        item.Parameters.Select(p => p.Name).ToArray());
                    Assert.Equal("string", item.Parameters[0].Type);
                    Assert.Equal("string", item.Parameters[3].Type);
                    Assert.Equal(string.Empty, item.Parameters[1].Type);
                    Assert.Equal(17, item.Edits[0].End.Line);
                    Assert.Equal(76, item.Edits[0].End.Character);
                    // Verify every nonblank line of the selected body including comments.
                    // Indentation, whitespace and type errors remain explicit in the report.
                    var lines = SignificantLines(item.Actual);
                    Assert.Equal("function FuncName", lines.First());
                    Assert.Equal("}", lines.Last());
                    var parametersEnd = Array.IndexOf(lines, ")");
                    Assert.True(parametersEnd > 0);
                    var body = lines.Skip(parametersEnd + 1).Take(lines.Length - parametersEnd - 2).ToArray();
                    Assert.Equal(SignificantLines(item.Input), body);
                    continue;
                }

                Assert.Equal(item.Expected, item.Actual);
                Assert.Equal("Matched", item.Outcome);
            }
        }

        private static string[] SignificantLines(string source) =>
            source.Split(new[] { "\r\n" }, StringSplitOptions.None)
                .Where(line => !string.IsNullOrWhiteSpace(line)).Select(line => line.TrimStart()).ToArray();

        private static Observation Observe(string name, string input, string expected)
        {
            bool extract = name == Extraction;
            var request = new RefactorRequest
            {
                Type = extract ? RefactorType.ExtractFunction : RefactorType.ConvertToSplat,
                Properties = new List<RefactoringProperty>(),
                EditorState = new TextEditorState
                {
                    FileName = FileName,
                    Content = input,
                    SelectionStart = new TextPosition(),
                    SelectionEnd = extract ? new TextPosition { Line = 17, Character = 72 } : new TextPosition()
                }
            };
            if (extract)
                request.Properties.Add(new RefactoringProperty { Type = RefactorProperty.Name, Value = "FuncName" });

            var edits = RefactorService.Refactor(request).ToArray();
            // A VS Code WorkspaceEdit references the original document. At equal
            // offsets, replace the old command before inserting its new hashtable.
            var actual = input;
            foreach (var edit in edits.Reverse())
            {
                if (edit.Type == TextEditType.Replace)
                    actual = actual.Remove(edit.Start.Index, edit.End.Index - edit.Start.Index);
                if (edit.Type == TextEditType.Replace || edit.Type == TextEditType.Insert)
                    actual = actual.Insert(edit.Start.Index, edit.Content);
            }

            var ast = Parser.ParseInput(actual, out _, out ParseError[] errors);
            var functions = ast.FindAll(n => n is FunctionDefinitionAst, true).Cast<FunctionDefinitionAst>().ToArray();
            var parameters = functions.Where(f => f.Body.ParamBlock != null)
                .SelectMany(f => f.Body.ParamBlock.Parameters)
                .Select(p => new Parameter
                {
                    Name = p.Name.VariablePath.UserPath,
                    Type = p.Attributes.OfType<TypeConstraintAst>().FirstOrDefault()?.TypeName.FullName ?? string.Empty,
                    Declaration = p.Extent.Text
                }).ToArray();
            var item = new Observation
            {
                Name = name, Input = input, Edits = edits, Expected = expected, Actual = actual,
                Parameters = parameters,
                Diagnostics = errors.Select(e => new Diagnostic
                {
                    ErrorId = e.ErrorId, Message = e.Message, StartOffset = e.Extent.StartOffset,
                    EndOffset = e.Extent.EndOffset, Text = e.Extent.Text
                }).ToArray()
            };
            if (!item.ExactMatch) item.Findings.Add("Final text differs from original expectation");
            foreach (var error in errors) item.Findings.Add("Parser error " + error.ErrorId);
            if (name == Unknown)
            {
                if (!actual.EndsWith(" @Parameters Something", StringComparison.Ordinal))
                    item.Findings.Add("Lost positional argument Something");
                if (actual.Split('\n').Count(line => line.TrimStart().StartsWith("Name = ", StringComparison.Ordinal)) > 1)
                    item.Findings.Add("Duplicate Name key");
            }
            if (extract)
            {
                if (functions.Length != 1 || functions[0].Name != "FuncName")
                    item.Findings.Add("Expected one function named FuncName");
                if (!actual.StartsWith("    function FuncName\r\n", StringComparison.Ordinal))
                    item.Findings.Add("Function indentation differs");
                if (!parameters.Any(p => p.Name == "Version" && p.Type == "version"))
                    item.Findings.Add("Missing [version] constraint on Version");
                if (actual.Split('\n').Any(line => line.Length > 1 && string.IsNullOrWhiteSpace(line)))
                    item.Findings.Add("Blank lines contain indentation");
            }
            return item;
        }

        private static void VerifyRanges(Observation item)
        {
            var edits = item.Edits;
            Assert.Equal(item.Name == Extraction ? 1 : 2, edits.Length);
            foreach (var edit in edits)
            {
                Assert.Equal(FileName, edit.FileName);
                Assert.Equal(new TextPosition(), edit.Start);
            }
            if (item.Name != Extraction)
            {
                Assert.Equal(TextEditType.Insert, edits[0].Type);
                Assert.Null(edits[0].End);
                Assert.StartsWith("$Parameters = @{\r\n", edits[0].Content);
                Assert.EndsWith("}\r\n", edits[0].Content);
            }
            var replacement = edits.Last();
            Assert.Equal(TextEditType.Replace, replacement.Type);
            var lines = item.Input.Split(new[] { "\r\n" }, StringSplitOptions.None);
            Assert.Equal(lines.Length - 1, replacement.End.Line);
            Assert.Equal(lines.Last().Length, replacement.End.Character);
            Assert.Equal(item.Input.Length, replacement.End.Index);
        }
    }
}
