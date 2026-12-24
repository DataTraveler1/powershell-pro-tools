using PowerShellProTools.Host.Refactoring;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using Xunit;

namespace PowerShellProTools.Host.Tests.Refactoring
{
    public class ConvertToSplatTests
    {
        private static void AssertSplatEdits(TextEditorState state, IEnumerable<TextEdit> result,
            string expectedParameters, string expectedCommand)
        {
            var edits = result.ToArray();
            Assert.Equal(2, edits.Length);
            var insert = edits[0];
            var replace = edits[1];

            Assert.Equal(TextEditType.Insert, insert.Type);
            Assert.Equal(new TextPosition(), insert.Start);
            Assert.Null(insert.End);
            Assert.Equal(expectedParameters, insert.Content);

            Assert.Equal(TextEditType.Replace, replace.Type);
            Assert.Equal(new TextPosition(), replace.Start);
            Assert.Equal(new TextPosition { Character = state.Content.Length, Index = state.Content.Length }, replace.End);
            Assert.Equal(expectedCommand, replace.Content);

            // Both edits use the original offsets, so replace the command before inserting the splat.
            var applied = new StringBuilder(state.Content)
                .Remove(replace.Start.Index, replace.End.Index - replace.Start.Index)
                .Insert(replace.Start.Index, replace.Content)
                .Insert(insert.Start.Index, insert.Content);
            Assert.Equal(expectedParameters + expectedCommand, applied.ToString());
        }

        [Fact]
        public void ShouldConvertBasicCommandToSplat()
        {
            var textEditorState = new TextEditorState
            {
                Content = "Get-Process -Name 'Notepad'",
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            AssertSplatEdits(textEditorState, result,
                "$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\n", "Get-Process @Parameters");
        }

        [Fact]
        public void ShouldConvertCommandWithCommandToSplat()
        {
            var textEditorState = new TextEditorState
            {
                Content = "Get-Process -Name 'Notepad' -Something (Get-Something)",
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            AssertSplatEdits(textEditorState, result,
                "$Parameters = @{\r\n\tName = 'Notepad'\r\n\tSomething = (Get-Something)\r\n}\r\n", "Get-Process @Parameters");
        }

        [Fact]
        public void ShouldConvertCommandWithBareStringToSplat()
        {
            var textEditorState = new TextEditorState
            {
                Content = "Get-Process -Name Notepad",
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            AssertSplatEdits(textEditorState, result,
                "$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\n", "Get-Process @Parameters");
        }

        [Fact]
        public void ShouldSupportSwitchParameters()
        {
            var command = "Export-Excel -Path $sTargetFile -WorksheetName $lsWorkSheetNames[$iSheets] -AutoNameRange -AutoSize -TableName $sTableName -ExcelChartDefinition $oChartDefinition";
            var expectedOutput = "$Parameters = @{\r\n" +
            "\tPath = $sTargetFile\r\n" +
            "\tWorksheetName = $lsWorkSheetNames[$iSheets]\r\n" +
            "\tAutoNameRange = $true\r\n" +
            "\tAutoSize = $true\r\n" +
            "\tTableName = $sTableName\r\n" +
            "\tExcelChartDefinition = $oChartDefinition\r\n" +
            "}\r\n";

            var textEditorState = new TextEditorState
            {
                Content = command,
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            Assert.Equal(expectedOutput, result.First().Content);
        }

        [Fact]
        public void ShouldLeaveUnknownArguments()
        {
            var textEditorState = new TextEditorState
            {
                Content = "Get-Process -Name Notepad Something",
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            var edits = result.ToArray();
            Assert.Equal(2, edits.Length);
            Assert.Equal(TextEditType.Insert, edits[0].Type);
            Assert.Equal(0, edits[0].Start.Index);
            Assert.Equal(TextEditType.Replace, edits[1].Type);
            Assert.Equal(0, edits[1].Start.Line);
            Assert.Equal(0, edits[1].Start.Character);
            Assert.Equal(0, edits[1].End.Line);
            Assert.Equal(textEditorState.Content.Length, edits[1].End.Character);
            Assert.Equal("$Parameters = @{\r\n\tName = 'Notepad'\r\n}\r\nGet-Process @Parameters Something",
                edits[0].Content + edits[1].Content);
        }

        [Fact]
        public void ShouldKeepPositionalArgumentsInOrderAndPreserveQuoting()
        {
            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = new TextEditorState
                {
                    Content = "Invoke-Example 'one two' -Name Test $third (Get-Date) -Verbose",
                    FileName = "C:\\MyFile.ps1",
                    SelectionStart = new TextPosition(),
                    SelectionEnd = new TextPosition()
                },
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            }).ToArray();

            Assert.Equal(2, result.Length);
            Assert.Equal("$Parameters = @{\r\n\tName = 'Test'\r\n\tVerbose = $true\r\n}\r\n", result[0].Content);
            Assert.Equal("Invoke-Example @Parameters 'one two' $third (Get-Date)", result[1].Content);
        }

        [Fact]
        public void ShouldConvertColonArguments()
        {
            var textEditorState = new TextEditorState
            {
                Content = "Get-Process -Name:Notepad -Confirm:$true",
                FileName = "C:\\MyFile.ps1",
                SelectionEnd = new TextPosition
                {
                    Line = 0,
                    Character = 0
                },
                SelectionStart = new TextPosition
                {
                    Line = 0,
                    Character = 0
                }
            };

            var result = RefactorService.Refactor(new RefactorRequest
            {
                EditorState = textEditorState,
                Properties = new List<RefactoringProperty>(),
                Type = RefactorType.ConvertToSplat
            });

            AssertSplatEdits(textEditorState, result,
                "$Parameters = @{\r\n\tName = 'Notepad'\r\n\tConfirm = $true\r\n}\r\n", "Get-Process @Parameters");
        }
    }
}
