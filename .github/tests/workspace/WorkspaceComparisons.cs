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

public class WorkspaceComparisons
{
    private readonly string root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
    private readonly string output = Environment.GetEnvironmentVariable("PPT_REPORTS");
    private bool Fixed => Environment.GetEnvironmentVariable("PPT_FIXED") == "yes";
    private string Fixture(string name, string content)
    {
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, name);
        File.WriteAllText(path,content);
        return path;
    }
    private void Report(string name, object data) =>
        File.WriteAllText(Path.Combine(output, name + ".json"), JsonConvert.SerializeObject(data,Formatting.Indented));

    [Fact]
    public async Task SharingViolationAndEmptyFile()
    {
        var locked=Fixture("locked.ps1","function Test-Locked {}");
        Fixture("empty.psm1","");
        Fixture("healthy.ps1","function Test-Healthy {}");
        var service=new WorkspaceAnalysisService();
        var workspace=service.AddWorkspace(root);
        Task scan;
        bool completed;
        using (File.Open(locked,FileMode.Open,FileAccess.ReadWrite,FileShare.None))
        {
            var started=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            scan=Task.Run(()=>{started.SetResult(true);service.AnalyzeWorkspace(root);});
            await started.Task.WaitAsync(TimeSpan.FromSeconds(10));
            completed=await Task.WhenAny(scan,Task.Delay(1800))==scan;
        }
        await scan.WaitAsync(TimeSpan.FromSeconds(10));
        var observed=workspace.FunctionDefinitions.Select(x=>x.Name).ToArray();
        service.AnalyzeWorkspace(root);
        var recovered=workspace.FunctionDefinitions.Select(x=>x.Name).ToArray();
        Report("retry",new { completed,observed,recovered });
        Assert.Equal(Fixed,completed);
        Assert.Contains("Test-Healthy",observed);
        Assert.Contains("Test-Locked",recovered);
        Assert.Contains("Test-Healthy",recovered);
    }

    [Theory]
    [InlineData(25)]
    [InlineData(500)]
    public void MeasureRepeatedSaves(int count)
    {
        var file=Fixture("active.ps1","$old=1");
        for(int i=1;i<count;i++) Fixture($"other{i}.ps1",$"$v{i}=1");
        var service=new WorkspaceAnalysisService();
        var clock=Stopwatch.StartNew();
        var workspace=service.AddWorkspace(root);
        var initialMs=clock.Elapsed.TotalMilliseconds;
        Assert.Equal(count,workspace.Variables.Count);
        var repeated=new List<object>();
        for(int i=0;i<5;i++)
        {
            var before=workspace.Variables.Select(v=>v.Ast).ToHashSet();
            File.WriteAllText(file,$"$update{i}=1");
            clock.Restart();
            service.AnalyzeFile(file);
            var ms=clock.Elapsed.TotalMilliseconds;
            var replaced=workspace.Variables.Count(v=>!before.Contains(v.Ast));
            repeated.Add(new {ms,replaced});
            Assert.Equal(count,workspace.Variables.Count);
            Assert.Contains(workspace.Variables,v=>v.Name=="update"+i);
            Assert.Equal(Fixed ? 1 : count,replaced);
        }
        var beforeOther=workspace.Variables.Select(v=>v.Ast).ToHashSet();
        service.AnalyzeFile(Fixture("readme.txt","unrelated"));
        var replacedByText=workspace.Variables.Count(v=>!beforeOther.Contains(v.Ast));
        Report("scan-"+count,new {count,initialMs,repeated,replacedByText});
        Assert.Equal(Fixed ? 0 : count,replacedByText);
    }

    [Fact]
    public void CrossFileAndLiveEdits()
    {
        var here=Fixture("here.ps1","$item=2\n$item\n");
        var other=Fixture("other.ps1","$item=3\n");
        var workspace=new WorkspaceAnalysisService().AddWorkspace(root);
        TextEdit[] Rename(string text,int line,int col, string name)
        {
            var pos=new TextPosition { Line=line,Character=col };
            var state=new TextEditorState {FileName=here,Content=text,SelectionStart=pos,SelectionEnd=pos};
            var ast=Parser.ParseInput(text,out _,out _);
            return new RenameSymbol().Refactor(name,state,ast,workspace).ToArray();
        }
        var live=Rename("# changed\n\n$item=1\n$item\n",2,1,"$renamed");
        var shortName=Rename("function f { }\nf\n",1,0,"New-Function");
        var local=Rename("function Get-Local {\n$item=1\n$item\n}\n",1,1,"$renamed");
        Report("rename",new {live,shortName,local});
        if(!Fixed)
        {
            Assert.Contains(live,x=>x.FileName==other);
            Assert.Contains(live,x=>x.Start.Line==0);
            Assert.Contains(shortName,x=>x.Start.Line==0&&x.Start.Character==0);
            Assert.Empty(local);
            return;
        }
        Assert.Equal(2,live.Length);
        Assert.All(live,x=>Assert.Equal(here,x.FileName));
        Assert.Equal(new[] {2,3},live.Select(x=>x.Start.Line).ToArray());
        Assert.Equal(2,shortName.Length);
        Assert.Contains(shortName,x=>x.Start.Line==0&&x.Start.Character==9);
        Assert.Equal(2,local.Length);
    }

    [Fact]
    public void MultipleRootsAndDirectoryDeletion()
    {
        var sub=Directory.CreateDirectory(Path.Combine(root,"child")).FullName;
        var file=Fixture(@"child\file.ps1","$before=1");
        Fixture("root.ps1","$keep=1");
        var sibling=Directory.CreateDirectory(root+"-other").FullName;
        var index=new WorkspaceAnalysisService();
        var primary=index.AddWorkspace(root);
        var nested=index.AddWorkspace(sub);
        var separate=index.AddWorkspace(sibling);
        File.WriteAllText(file,"$after=1");
        index.AnalyzeFile(file);
        Assert.Contains(primary.Variables,x=>x.Name=="after");
        var nestedUpdated=nested.Variables.Any(x=>x.Name=="after");
        File.Delete(file);
        Directory.Delete(sub);
        index.AnalyzeFile(sub);
        Assert.Single(primary.Variables);
        Assert.Empty(separate.Variables);
        Report("roots",new {nestedUpdated,nestedRemaining=nested.Variables.Count});
        Assert.Equal(Fixed,nestedUpdated);
        Assert.Equal(Fixed,nested.Variables.Count==0);
    }

    [Fact]
    public async Task WorkspaceRemovalOverRealPipe()
    {
        var server=new PoshToolsServer();
        var index=(WorkspaceAnalysisService)typeof(PoshToolsServer).GetField("_workspaceAnalysisService", System.Reflection.BindingFlags.NonPublic|System.Reflection.BindingFlags.Instance).GetValue(server);
        Fixture("control.ps1","function Get-Control {}");
        index.AddWorkspace(root);
        var second=Directory.CreateDirectory(Path.Combine(root,"nested")).FullName;
        index.AddWorkspace(second);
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
        var reflection=typeof(PoshToolsServer).GetMethods().Where(m=>m.DeclaringType==typeof(PoshToolsServer)).Select(m=>new {m.Name,m.IsGenericMethod,signature=m.ToString()}).ToArray();
        Report("reflection",reflection);
        var overload=await Invoke("ExecutePowerShell","$PID");
        if(Fixed)
        {
            Assert.True(string.IsNullOrEmpty((string)overload["Error"]),overload.ToString());
            Assert.Equal(Process.GetCurrentProcess().Id.ToString(),(string)overload["Data"]);
            var change=Fixture("new.ps1","function Get-Added {}");
            var nested=Fixture(@"nested\child.psm1","function Get-Nested {}");
            var batch=await Invoke("AnalyzeWorkspaceFiles",JsonConvert.SerializeObject(new[] {nested,change,nested}));
            Assert.True(string.IsNullOrEmpty((string)batch["Error"]),batch.ToString());
            Assert.True(SpinWait.SpinUntil(()=>index.GetWorkspace(root).FunctionDefinitions.Count==3 &&
                index.GetWorkspace(second).FunctionDefinitions.Count==1,TimeSpan.FromSeconds(5)));
            var temporary=Directory.CreateDirectory(Path.Combine(root,"temporary")).FullName;
            for(int i=0;i<5;i++)
            {
                await Invoke("AddWorkspaceFolder",temporary);
                Assert.NotNull(index.GetWorkspace(temporary));
                await Invoke("RemoveWorkspaceFolder",temporary);
                Assert.Null(index.GetWorkspace(temporary));
            }
            Assert.Empty(index.GetFunctionDefinitions(change,temporary));
        }
        else Assert.Contains("AmbiguousMatchException",(string)overload["Error"]);
        var referenced=Fixture("referenced.ps1","function Get-Ref { param($n) $n }\nGet-Ref 1\n");
        index.AnalyzeFile(referenced);
        var local=index.GetFunctionDefinitions(referenced,root).Single();
        var localPath=local.References.Single().FileName;
        var serialized="";
        try { serialized=JsonConvert.SerializeObject(local); }
        catch(JsonSerializationException ex){ serialized=ex.Message; }
        JObject lookup=null;
        string error=null;
        try { lookup=await Invoke("GetFunctionDefinitions",referenced,root); }
        catch(Exception ex){error=ex.GetType().Name;}
        Report("definitions",new {localPath,serialized,error,lookup});
        if(Fixed)
        {
            Assert.Null(error);
            Assert.Equal(referenced,localPath);
            Assert.Equal("Get-Ref",(string)lookup["Data"][0]["Name"]);
            Assert.Equal(referenced,(string)lookup["Data"][0]["References"][0]["FileName"]);
            Assert.Equal(1,(int)lookup["Data"][0]["References"][0]["Line"]);
            Assert.DoesNotContain("\"Ast\"",serialized);
        }
        else
        {
            Assert.Null(localPath);
            Assert.Contains("Self referencing loop",serialized);
            Assert.Equal("JsonReaderException",error);
        }
        var result=await Invoke("RemoveWorkspaceFolder",root);
        var removed=index.GetWorkspace(root)==null;
        var otherKept=index.GetWorkspace(second)!=null;
        var unknown=await Invoke("NoSuchWorkspaceMethod",root);
        var healthy=await Invoke("GetPowerShellProcessPath");
        await Invoke("exit");
        await serving.WaitAsync(TimeSpan.FromSeconds(8));
        Report("rpc",new {result,removed,otherKept,unknown,healthy,overload});
        Assert.Equal(Fixed,removed);
        Assert.True(otherKept);
        Assert.Contains("Method not found",(string)unknown["Error"]);
        Assert.False(string.IsNullOrEmpty((string)healthy["Data"]));
        if(Fixed) Assert.True(string.IsNullOrEmpty((string)result["Error"]));
        else Assert.Contains("Method not found",(string)result["Error"]);
    }
}
