using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.Extensions.Logging;
using Serilog;
using Serilog.Core;
using Serilog.Events;
using Serilog.Extensions.Logging;
using Shop.SharedKernel.Diagnostics;

namespace Shop.Api.IntegrationTests;

internal sealed class JsonLogCapture(string service = "api", string instance = "api1") : ILogEventSink
{
    private readonly ShopJsonLogFormatter _formatter = new(service, instance);
    private readonly ConcurrentQueue<string> _lines = new();
    internal string[] Lines => _lines.ToArray();
    internal JsonElement[] Events => Lines.Select(line => JsonSerializer.Deserialize<JsonElement>(line)).ToArray();
    internal ILoggerProvider Provider() => new SerilogLoggerProvider(new LoggerConfiguration()
        .MinimumLevel.Verbose().Enrich.FromLogContext().WriteTo.Sink(this).CreateLogger(), dispose: true);

    public void Emit(LogEvent logEvent)
    {
        using var writer = new StringWriter();
        _formatter.Format(logEvent, writer);
        _lines.Enqueue(writer.ToString().TrimEnd('\r', '\n'));
    }
}
