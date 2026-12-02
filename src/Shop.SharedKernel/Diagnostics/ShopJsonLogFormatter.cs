using System.Globalization;
using System.Diagnostics;
using System.Net;
using System.Reflection;
using System.Text.Json;
using Npgsql;
using Serilog.Events;
using Serilog.Formatting;
using Shop.SharedKernel.Errors;

namespace Shop.SharedKernel.Diagnostics;

/// <summary>
/// The console's output boundary. Never renders a message, exception text, scope object or arbitrary property.
/// Service/instance are constructor values, so log properties cannot override the host identity.
/// </summary>
public sealed class ShopJsonLogFormatter(string service, string instance) : ITextFormatter
{
    private static readonly HashSet<string> ErrorCodesAllowed = typeof(ErrorCodes).GetNestedTypes()
        .SelectMany(type => type.GetFields(BindingFlags.Public | BindingFlags.Static))
        .Where(field => field.IsLiteral && field.FieldType == typeof(string))
        .Select(field => (string)field.GetRawConstantValue()!).ToHashSet(StringComparer.Ordinal);
    private static readonly HashSet<string> Outcomes = new(StringComparer.Ordinal)
        { "success", "received", "client_error", "failure", "aborted", "warning", "info" };
    private static readonly HashSet<string> Methods = new(StringComparer.Ordinal)
        { "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT" };

    public void Format(LogEvent logEvent, TextWriter output)
    {
        var source = Text(logEvent, "SourceContext");
        var id = EventNumber(logEvent);
        var name = source == "Microsoft.Hosting.Lifetime" && id == 14 ? "HostListening"
            : ShopLogEvents.NameFor(id) ?? (source?.StartsWith("Shop.", StringComparison.Ordinal) == true ? "ApplicationLog" : "FrameworkLog");
        var outcome = Text(logEvent, "Outcome");
        var fields = new Dictionary<string, object?>
        {
            ["timestamp"] = logEvent.Timestamp.UtcDateTime.ToString("O", CultureInfo.InvariantCulture),
            ["level"] = logEvent.Level.ToString(), ["service"] = service, ["instance"] = instance,
            ["event"] = name, ["outcome"] = outcome is not null && Outcomes.Contains(outcome) ? outcome
                : logEvent.Level >= LogEventLevel.Error ? "failure" : logEvent.Level == LogEventLevel.Warning ? "warning" : "info",
            ["correlation_id"] = CorrelationId.TryNormalize(Text(logEvent, "correlation_id"), out var correlation) ? correlation : null,
        };
        if (source is { Length: > 0 and <= 256 }) fields["source"] = source;
        if (id != 0) fields["event_id"] = id;
        if (Text(logEvent, "correlation_origin") is { } origin &&
            origin is "request" or "background" or "legacy_outbox" or "legacy_message" or "generated")
            fields["correlation_origin"] = origin;
        // Existing R5 trusted-proxy audit fields: parse their types instead of printing headers or scope text.
        if (IPAddress.TryParse(Text(logEvent, "ClientIp"), out var address)) fields["client_ip"] = address.ToString();
        if (Text(logEvent, "TraceId") is { } trace &&
            (ActivityContext.TryParse(trace, null, out _) || Guid.TryParseExact(trace, "N", out _) ||
             (trace.Length == 22 && trace[13] == ':' && trace[..13].All(character => char.IsAsciiDigit(character) || character is >= 'A' and <= 'V') &&
              trace[14..].All(char.IsAsciiHexDigit)))) fields["trace_id"] = trace;
        if (Text(logEvent, "Method") is { } method && Methods.Contains(method)) fields["method"] = method;
        if (Text(logEvent, "Route") is { Length: > 0 and <= 512 } route) fields["route"] = route;
        if (Number(logEvent, "StatusCode") is { } status && status is >= 100 and <= 599) fields["status_code"] = status;
        if (Scalar(logEvent, "DurationMs") is double duration && double.IsFinite(duration) && duration >= 0) fields["duration_ms"] = duration;
        if (Number(logEvent, "Attempt") is >= 0 and var attempt) fields["attempt"] = attempt;
        AddId(logEvent, fields, "OrderId", "order_id");
        AddId(logEvent, fields, "MessageId", "message_id");

        var error = Text(logEvent, "ErrorCode");
        if (error is not null && ErrorCodesAllowed.Contains(error)) fields["error_code"] = error;
        if (logEvent.Exception is { } exception)
        {
            var cause = exception.GetBaseException();
            fields["exception_type"] = cause.GetType().FullName;
            // Preserve capacity diagnostics without exposing database error text or connection strings.
            if (cause is PostgresException { SqlState.Length: 5 } postgres &&
                postgres.SqlState.All(character => char.IsAsciiDigit(character) || character is >= 'A' and <= 'Z'))
                fields["error_code"] = postgres.SqlState;
        }
        output.WriteLine(JsonSerializer.Serialize(fields));
    }

    private static void AddId(LogEvent logEvent, Dictionary<string, object?> fields, string property, string field)
    {
        var value = Scalar(logEvent, property);
        if (value is Guid id && id != Guid.Empty) fields[field] = id.ToString("D");
        else if (value is string text && (Guid.TryParseExact(text, "D", out id) || Guid.TryParseExact(text, "N", out id)) && id != Guid.Empty)
            fields[field] = id.ToString("D");
    }

    private static object? Scalar(LogEvent logEvent, string name) =>
        logEvent.Properties.TryGetValue(name, out var value) && value is ScalarValue scalar ? scalar.Value : null;
    private static string? Text(LogEvent logEvent, string name) => Scalar(logEvent, name) as string;
    private static int? Number(LogEvent logEvent, string name) => Scalar(logEvent, name) is int value ? value : null;
    private static int EventNumber(LogEvent logEvent)
    {
        if (!logEvent.Properties.TryGetValue("EventId", out var value)) return 0;
        if (value is ScalarValue { Value: int number }) return number;
        return value is StructureValue structure && structure.Properties.FirstOrDefault(property => property.Name == "Id")?.Value
            is ScalarValue { Value: int id } ? id : 0;
    }
}
