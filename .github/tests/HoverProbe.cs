using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using HostInjection;
using NSubstitute;
using PowerShellProTools.Host;
using PowerShellProTools.Host.Refactoring;
using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using Xunit;

namespace ForkOnly
{
    public class HoverProbe
    {
        [Fact]
        public void Collect()
        {
            var side = Environment.GetEnvironmentVariable("D7_SIDE");
            Assert.Contains(side, new[] { "control", "candidate" });
            var server = Substitute.For<IPoshToolsServer>();
            server.GetVariables(false).Returns(new[] {
                new Variable { VarName = "name", VarValue = "Ada", Type = "System.String" }
            });
            var service = new HoverService(server);
            var results = new List<object>();
            void Read(string id, string marked, string expected = null)
            {
                // The tilde marks the actual zero-based UTF-16 VS Code position.
                int cursor = marked.IndexOf('~');
                Assert.True(cursor >= 0 && cursor == marked.LastIndexOf('~'));
                var prefix = marked.Substring(0, cursor);
                var position = new TextPosition
                {
                    Line = prefix.Count(c => c == '\n'),
                    Character = prefix.Length - prefix.LastIndexOf('\n') - 1
                };
                var source = marked.Remove(cursor, 1);
                var hover = service.GetHover(new TextEditorState {
                    Content = source, FileName = @"C:\Hover.ps1", SelectionStart = position, SelectionEnd = position
                });
                var markdown = hover?.Markdown;
                if (expected != null) Assert.True(markdown?.Contains(expected) == true, id + " returned " + markdown);
                else if (side == "candidate") Assert.True(string.IsNullOrWhiteSpace(markdown), id + " returned " + markdown);
                results.Add(new { id, source, line = position.Line, character = position.Character, expected, markdown });
            }

            Read("variable", "  $na~me", "**Value:** Ada");
            Read("property", "$name.Le~ngth", "**Type:** System.Int32");
            Read("method", "[System.Math]::A~bs(-1)", "**Signature:**");
            Read("type", "[Sy~stem.String]", "TypeExpressionAst");
            Read("command", "Get-~Process", "StringConstantExpressionAst");
            Read("keyword", "i~f ($true) { 1 }", "IfStatementAst");
            Read("inside-string", "Write-Output 'hash ~# { }'", "StringConstantExpressionAst");
            Read("quoted-brace", "Write-Output '~{'", "StringConstantExpressionAst");
            Read("hashtable", "~@{n = 1}", "HashtableAst");
            Read("after-line-break", "# first\r\n\t$~name", "**Value:** Ada");

            Read("comment-only", "# some ~words");
            Read("comment-line", "if ($true) {\r\n  # some ~words\r\n}");
            Read("trailing-comment", "$name # ~message");
            Read("block-comment", "<# block\r\n   co~mment #>\r\n$name");
            Read("left-brace", "function Test-Hover ~{ }");
            Read("right-brace", "if ($true) {1~}");
            Read("closing-line", "if ($true) {\r\n $name\r\n~}");
            Read("hashtable-brace", "@~{n = 1}");
            Read("gap", "Write-Output  ~  $name");
            Read("variable-end", "$name~  ");
            Read("indentation", "~  $name");
            Read("end-of-line", "$name~\r\nGet-Process");
            File.WriteAllText(Environment.GetEnvironmentVariable("D7_CASES"), JsonSerializer.Serialize(results));
        }
    }
}
