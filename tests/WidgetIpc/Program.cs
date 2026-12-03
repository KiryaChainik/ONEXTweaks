using System.IO.Pipes;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using ONEXTweaks.WidgetBridge;
using Bridge = ONEXTweaks.WidgetBridge.Program;

int checks = 0;
void Check(bool condition, string name)
{
    if (!condition) throw new InvalidOperationException(name);
    checks++;
}

void Reject<T>(Action action, string name) where T : Exception
{
    try { action(); }
    catch (T) { checks++; return; }
    throw new InvalidOperationException(name);
}

string family = WidgetPackageIdentity.FamilyName;
string app = WidgetPackageIdentity.MainApplication;
Check(WidgetPackageIdentity.MatchesApplication(family + "!" + app, app), "The widget AUMID is accepted.");
Check(!WidgetPackageIdentity.MatchesApplication(family + "!ControllerDiagnosticHost", app), "The diagnostic host has a separate role.");
Check(!WidgetPackageIdentity.MatchesApplication("AnotherPackage!" + app, app), "A different package is rejected.");

using (var request = JsonDocument.Parse("""{"RequestId":42,"Function":7,"Command":2}"""))
{
    var header = Bridge.ReadWidgetHeader(request.RootElement);
    Check(header.Id == 42 && header.Command == 2 && (int)header.Function == 7, "V1 header values survive parsing.");
}
using (var request = JsonDocument.Parse("{}"))
{
    var header = Bridge.ReadWidgetHeader(request.RootElement);
    Check(header.Id == 0 && header.Command == -1 && (int)header.Function == 0, "V1 defaults survive parsing.");
}
foreach (string text in new[] { "null", "[]", """{"RequestId":"one"}""", """{"Function":1.5}""", """{"Command":0,"Command":1}""" })
{
    using var request = JsonDocument.Parse(text);
    Reject<InvalidDataException>(() => Bridge.ReadWidgetHeader(request.RootElement), "An invalid header was accepted.");
}

foreach (string text in new[] { """{"RequestId":1,"OnexHardwareHomeGet":true}""", """{"RequestId":2,"OnexLightingSet":"{}","OnexUserInput":true}""" })
{
    using var request = JsonDocument.Parse(text);
    Bridge.ValidateCalibrationRequest(request.RootElement, Bridge.ReadWidgetHeader(request.RootElement).Id);
    checks++;
}
foreach (string text in new[] { """{"RequestId":1,"Unknown":true}""", """{"RequestId":2,"OnexLightingSet":"{}"}""", """{"RequestId":3,"OnexHardwareHomeGet":true,"Unknown":true}""" })
{
    using var request = JsonDocument.Parse(text);
    Reject<UnauthorizedAccessException>(() => Bridge.ValidateCalibrationRequest(request.RootElement,
        Bridge.ReadWidgetHeader(request.RootElement).Id), "An out-of-scope calibration message was accepted.");
}

string limit = new('界', 262144);
using (var stream = new MemoryStream(Encoding.UTF8.GetBytes("\uFEFF{}\r\n" + limit + "\n[]\n")))
{
    var reader = new Bridge.WidgetFrameReader(stream);
    Check(await reader.ReadAsync(default) == "{}", "The initial BOM and CRLF are accepted.");
    Check(await reader.ReadAsync(default) == limit, "The Unicode limit is measured in characters.");
    Check(await reader.ReadAsync(default) == "[]", "Buffered frames are read independently.");
    Check(await reader.ReadAsync(default) == null, "EOF ends the connection.");
}
using (var stream = new MemoryStream(Encoding.UTF8.GetBytes(limit + "x\n")))
{
    try
    {
        await new Bridge.WidgetFrameReader(stream).ReadAsync(default);
        throw new InvalidOperationException("An oversized frame was accepted.");
    }
    catch (InvalidDataException) { checks++; }
}
using (var idle = new ProbeStream(partial: false))
using (var partial = new ProbeStream(partial: true))
{
    Task<string?> idleRead = new Bridge.WidgetFrameReader(idle).ReadAsync(default);
    Task<string?> partialRead = new Bridge.WidgetFrameReader(partial).ReadAsync(default);
    try
    {
        await partialRead.WaitAsync(TimeSpan.FromSeconds(15));
        throw new InvalidOperationException("The partial frame did not time out.");
    }
    catch (OperationCanceledException) { checks++; }
    Check(await idleRead == "{}", "Idle connections outlive the partial-frame timeout.");
}
Console.WriteLine($"Passed {checks} Widget IPC model checks.");

if (OperatingSystem.IsWindows())
{
    string pipeName = "ONEXTweaks.WidgetIpc.Test." + Guid.NewGuid().ToString("N");
    using var server = WidgetPipe.Create(pipeName);
    using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut,
        PipeOptions.Asynchronous, TokenImpersonationLevel.Impersonation);
    var pending = WidgetPipe.WaitForClient(server);
    await client.ConnectAsync(5000);
    await pending.WaitAsync(TimeSpan.FromSeconds(5));
    await client.WriteAsync("{}\n"u8.ToArray());
    Check(await new Bridge.WidgetFrameReader(server).ReadAsync(default) == "{}", "The Windows pipe read a real frame.");
    // Same user and session as the server. Rejection must come from the writer token's app identity.
    WidgetPipe.VerifyRequestWriter(server, true);
    Reject<UnauthorizedAccessException>(() => WidgetPipe.VerifyRequestWriter(server, false),
        "An unpackaged writer was accepted as the widget.");
    Console.WriteLine("Passed Windows writer-token check.");
}

sealed class ProbeStream(bool partial) : MemoryStream
{
    private bool sentFirstByte;

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        if (partial)
        {
            if (!sentFirstByte)
            {
                sentFirstByte = true;
                buffer.Span[0] = (byte)'{';
                return 1;
            }
            await Task.Delay(Timeout.InfiniteTimeSpan, cancellationToken);
            return 0;
        }
        await Task.Delay(TimeSpan.FromSeconds(11), cancellationToken);
        "{}\n"u8.CopyTo(buffer.Span);
        return 3;
    }
}
