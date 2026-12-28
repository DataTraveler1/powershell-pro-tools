using System;
using System.IO;
using System.IO.Pipes;
using System.Diagnostics;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;
using System.Management.Automation.Language;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;
using PowerShellProTools.Common.Refactoring;
using PowerShellProTools.Host;
using PowerShellProTools.Host.Refactoring;
using PowerShellToolsPro;
using Xunit;

public class RenameComparisons
{
    private readonly string root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
    private readonly string output = Environment.GetEnvironmentVariable("PPT_REPORTS");
    private bool Fixed => Environment.GetEnvironmentVariable("PPT_FIXED") == "yes";
    [Fact]
    public async Task ApplyRenames()
    {
        var server=new PoshToolsServer();
        var pipe="WorkspaceProbe"+Guid.NewGuid().ToString("N");
        var serving=Task.Run(()=>server.Start(pipe));
        using var log=new NamedPipeClientStream(".",pipe+"_log",PipeDirection.In);
        await log.ConnectAsync(10000);
        async Task<JObject> Invoke(string method,params object[] args)
        {
            using var client=new NamedPipeClientStream(".",pipe,PipeDirection.InOut,PipeOptions.Asynchronous);
            await client.ConnectAsync(5000);
            var message=method=="exit" ? method : Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonConvert.SerializeObject(new {method,args})));
            await client.WriteAsync(Encoding.ASCII.GetBytes(message+"\r\n"));
            using var reader=new StreamReader(client);
            var answer=await reader.ReadToEndAsync().WaitAsync(TimeSpan.FromSeconds(8));
            return method=="exit" ? null : JObject.Parse(Encoding.UTF8.GetString(Convert.FromBase64String(answer)));
        }
        var drain=log.CopyToAsync(Stream.Null);
        var cases = new [] {
            ("variable-collision","$a=1; $b=2; $a",0,1,"$b","$a=1; $b=2; $a"),
            ("parameter-capture","$a=1; & { param($b) $a }; $a",0,1,"$b","$a=1; & { param($b) $a }; $a"),
            ("function-collision","function f {}\nfunction g {}\nf",2,0,"g","function f {}\nfunction g {}\nf"),
            ("braced-hyphen","$a=1; $a",0,1,"${item-name}", "${item-name}=1; ${item-name}"),
            ("filter","filter f { $_ }; f",0,7,"Get-Filtered","filter Get-Filtered { $_ }; Get-Filtered"),
            ("anonymous-reference","$a=1; 1 | ForEach-Object { $a + $_ }",0,1,"$b","$b=1; 1 | ForEach-Object { $b + $_ }"),
            ("function-parameter","function f($a) { $a }; $a",0,12,"b","function f($b) { $b }; $a"),
            ("unicode","$a=1; $a",0,1,"Δοκιμή","$Δοκιμή=1; $Δοκιμή"),
            ("scope-preserved","$script:a=1; $script:a",0,8,"$script:b","$script:b=1; $script:b"),
            ("scope-change","$script:a=1; $script:a",0,8,"$global:b","$script:a=1; $script:a"),
            ("case-only","$a=1; $A",0,1,"A","$A=1; $A"),
            ("bare", "$a=1\r\n$a", 0,1, "b", "$b=1\r\n$b"),
            ("braces", "$a=1\n\"${a}tail\"", 0,1, "$b", "$b=1\n\"${b}tail\""),
            ("splat", "$a=@{}\nGet-ChildItem @a", 0,1, "$b", "$b=@{}\nGet-ChildItem @b"),
            ("splat-cursor", "$a=@{}\nGet-ChildItem @a", 1,15, "b", "$b=@{}\nGet-ChildItem @b"),
            ("shadow", "$a=1; & { param($a) $a }; $a", 0,1,"$b", "$b=1; & { param($a) $a }; $b"),
            ("shadow-inner", "$a=1; & { param($a) $a }; $a", 0,17,"$b", "$a=1; & { param($b) $b }; $a"),
            ("function-local","function f { $a=1; $a }; $a", 0,14,"$b","function f { $b=1; $b }; $a"),
            ("short-name", "function f {}\nf", 1,0, "g", "function g {}\ng"),
            ("keyword-comment", "function <#foo#> f {}\nf", 1,0,"g", "function <#foo#> g {}\ng"),
            ("keyword-decl", "function <#foo#> f {}\nf", 0,17,"g", "function <#foo#> g {}\ng"),
            ("scope","$script:a=1; $script:a", 0,8, "b", "$script:b=1; $script:b"),
            ("invalid-name", "$a=1; $a", 0,1,"b; foo", "$a=1; $a"),
            ("new-name-braces", "$a=1; $a",0,1,"${b}", "$b=1; $b"),
            ("multi-line","function\nf {}\nf",2,0,"g","function\ng {}\ng"),
            ("command-keyword","function f {}\nf",1,0,"if","function f {}\nf"),
            ("splat-hyphen","$a=@{}; Get-ChildItem @a",0,1,"${item-name}", "$a=@{}; Get-ChildItem @a"),
            ("bare-hyphen","$a=1; $a",0,1,"item-name", "$a=1; $a"),
            ("broken-braces","$a=1; $a",0,1,"${b}; foo", "$a=1; $a"),
            ("scope-hyphen","$script:a=1; $script:a",0,8,"${script:item-name}", "${script:item-name}=1; ${script:item-name}"),
            ("case-function","function f {}; f",0,9,"F","function F {}; F"),
            ("case-collision","$a=1; $B=2",0,1,"b","$a=1; $B=2"),
            ("unrelated-parameter","$a=1; & { param($b) $b }; $a",0,1,"b","$b=1; & { param($b) $b }; $b"),
            ("unrelated-function","$a=1; function f { $b }; $a",0,1,"b","$b=1; function f { $b }; $b"),
            ("parameter-collision","& { param($a,$b) $a }",0,11,"b","& { param($a,$b) $a }")
        };
        if(!Fixed) cases=cases.Take(26).ToArray();
        var failures = new List<string>();
        var results = new List<object>();
        foreach(var (name, content, line, character, newName, expected) in cases)
        {
            Parser.ParseInput(content,out var tokens,out var errors);
            var pos=new {line,character};
            var fileName=Path.Combine(root,"script.ps1");
            var request=JsonConvert.SerializeObject(new {editorState=new {content,fileName,selectionStart=pos, selectionEnd=pos}});
            var reply=await Invoke("RenameSymbol",newName,root,request);
            Assert.True(string.IsNullOrEmpty((string)reply["Error"]),reply.ToString());
            var edits=reply["Data"].ToObject<TextEdit[]>();
            int Offset(TextPosition p) => content.Split('\n').Take(p.Line).Sum(s=>s.Length+1) + p.Character;
            var applied=content;
            int limit=content.Length;
            foreach(var edit in edits.OrderByDescending(e=>Offset(e.Start)))
            {
                Assert.Equal(TextEditType.Replace,edit.Type);
                Assert.Equal(fileName,edit.FileName);
                var start=Offset(edit.Start);
                var end=Offset(edit.End);
                Assert.InRange(end,start+1,limit);
                limit=start;
                applied=applied.Remove(start,end-start).Insert(start,edit.Content);
            }
            Parser.ParseInput(applied,out _,out var after);
            var ok=applied==expected && (content!=expected || edits.Length==0) && errors.Length==0 && after.Length==0;
            if(!ok) failures.Add(name);
            results.Add(new {name,content,newName,applied,expected,ok,errors=errors.Select(e=>e.Message),after=after.Select(e=>e.Message),
                tokens=tokens.Select(t=>new {kind=t.Kind.ToString(),t.Text}),edits});
        }
        await Invoke("exit");
        await serving.WaitAsync(TimeSpan.FromSeconds(8));
        File.WriteAllText(Path.Combine(output,"rename.json"),JsonConvert.SerializeObject(new {results,failures},Formatting.Indented));
        if(Fixed)
        {
            Assert.Equal(35,results.Count);
            Assert.Empty(failures);
        }
        else
        {
            foreach(var name in new[] {"variable-collision","parameter-capture","function-collision","braced-hyphen"}) Assert.Contains(name,failures);
            Assert.Equal(4,failures.Count);
        }
    }
}
