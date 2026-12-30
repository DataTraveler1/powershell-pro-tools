using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using Common.Analysis;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;
using PowerShellToolsPro.Cmdlets.VSCode;

static void Check(bool valid, string message)
{
    if (!valid) throw new InvalidOperationException(message);
}

// Let the project references supply Json.NET in a fresh CLR outside PowerShell.
var jsonNet = typeof(JsonConvert).Assembly;
var version = FileVersionInfo.GetVersionInfo(jsonNet.Location);
Console.WriteLine($"Runtime Json.NET {version.FileVersion} from {jsonNet.Location}");
Check(version.FileMajorPart == 13 && version.FileMinorPart == 0 && version.FileBuildPart == 1, "Unexpected runtime DLL");
foreach (var lib in new[] { typeof(AnalysisIssue).Assembly, typeof(Serializers).Assembly })
{
    var reference = lib.GetReferencedAssemblies().Single(a => a.Name == "Newtonsoft.Json");
    Check(reference.Version == jsonNet.GetName().Version, $"Wrong assembly reference in {lib.GetName().Name}");
}
var issue = JsonConvert.DeserializeObject<AnalysisIssue>("""{"SuggestedCorrections":[{"Text":"fixed"}]}""");
Check(issue.Suggestions.Single().Text == "fixed", "Analysis correction not read");
var issueJson = JObject.Parse(JsonConvert.SerializeObject(issue));
Check((string)issueJson["SuggestedCorrections"][0]["Text"] == "fixed" && issueJson["Suggestions"] == null, "Incorrect property name");
var t = JsonConvert.DeserializeObject<VsCodeTerminal>("""{"_id":6,"_name":"PowerShell","_cols":100,"_rows":40}""");
Check(t.Id == 6 && t.Name == "PowerShell" && t.Columns == 100 && t.Rows == 40, "Terminal fields");
var col = new DataTableColumn("Café", "Name") { StringType = "System.String" };
var encoded = Serializers.ObjectToJson(col);
var decoded = JObject.Parse(Encoding.UTF8.GetString(Convert.FromBase64String(encoded)));
var copy = Serializers.ObjectFromJson<DataTableColumn>(encoded);
Check(decoded["Type"] == null && copy.Type == typeof(string) && copy.Label == col.Label && copy.PropertyScriptAccessor == "Name", "Grid round trip");
Console.WriteLine("Passed analysis corrections, VS Code terminal mapping and grid serialization.");

using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(18));
var cancel = timeout.Token;
using var pipe = new NamedPipeServerStream("PPTPipeCode" + Environment.ProcessId, PipeDirection.InOut, 1,
    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
var client = Task.Run(() => VSCodeProxyClient.Default.Get<string>(
    new VSCodeProxyTarget { Path = new[] { "window" } }, "name"), cancel);
await pipe.WaitForConnectionAsync(cancel);
var buffer = new byte[4096];
int length = 0;
while (length < 3 || !Encoding.UTF8.GetString(buffer, 0, length).EndsWith("!PS", StringComparison.Ordinal))
{
    var count = await pipe.ReadAsync(buffer.AsMemory(length), cancel);
    Check(count > 0, "Truncated request");
    length += count;
}
var request = JObject.Parse(Encoding.UTF8.GetString(buffer, 0, length - 3));
Check((string)request["protocol"] == "vscode-api" && (string)request["operation"] == "get" &&
    (string)request["target"]["path"][0] == "window" && (string)request["member"] == "name", "Incorrect request");
var reply = JsonConvert.SerializeObject(new {
    id = (string)request["id"], success = true, result = new { kind = "primitive", value = "Fenêtre" }
});
await pipe.WriteAsync(Encoding.UTF8.GetBytes(reply), cancel);
await pipe.FlushAsync(cancel);
pipe.WaitForPipeDrain();
pipe.Disconnect();
Check(await client.WaitAsync(cancel) == "Fenêtre", "Incorrect proxy result");
Console.WriteLine("Passed VSCodeProxyClient JSON request and response over a Windows named pipe.");
