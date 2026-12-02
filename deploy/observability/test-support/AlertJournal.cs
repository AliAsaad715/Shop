using System.Text.Json;

internal sealed record AlertPayload(string Receiver, string Status, AlertItem[] Alerts);
internal sealed record AlertItem(string Status, Dictionary<string, string> Labels,
    Dictionary<string, string> Annotations, DateTimeOffset StartsAt, DateTimeOffset EndsAt);

internal sealed class AlertJournal
{
    private static readonly HashSet<string> Names = ["EmailQueueFull", "EmailQueueBacklogHigh", "ApiHighErrorRate", "ApiReplicaDown"];
    private static readonly string[] LabelKeys = ["alertname", "replica", "queue", "vhost", "job", "instance", "severity", "service"];
    private static readonly string[] AnnotationKeys = ["summary", "threshold", "first_check"];
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly string _file;

    public AlertJournal()
    {
        var directory = Environment.GetEnvironmentVariable("ALERT_JOURNAL_DIRECTORY") ?? "/data";
        Directory.CreateDirectory(directory);
        _file = Path.Combine(directory, "alerts.jsonl");
    }

    public bool IsValid(AlertPayload payload) => payload.Status is "firing" or "resolved" &&
        payload.Receiver is { Length: > 0 and <= 128 } && payload.Alerts is { Length: > 0 and <= 100 } &&
        payload.Alerts.All(alert => alert is not null && alert.Status is "firing" or "resolved" &&
            alert.Labels is not null && alert.Annotations is not null &&
            alert.Labels.TryGetValue("alertname", out var name) && Names.Contains(name) &&
            AnnotationKeys.All(key => alert.Annotations.TryGetValue(key, out var value) && value is { Length: > 0 and <= 1024 }));

    public async Task AppendAsync(AlertPayload payload, CancellationToken ct)
    {
        var normalized = new
        {
            received_at = DateTimeOffset.UtcNow, receiver = payload.Receiver, status = payload.Status,
            alerts = payload.Alerts.Select(alert => new
            {
                status = alert.Status,
                labels = alert.Labels.Where(pair => LabelKeys.Contains(pair.Key) && pair.Value is { Length: <= 512 })
                    .ToDictionary(pair => pair.Key, pair => pair.Value),
                annotations = alert.Annotations.Where(pair => AnnotationKeys.Contains(pair.Key))
                    .ToDictionary(pair => pair.Key, pair => pair.Value),
                starts_at = alert.StartsAt, ends_at = alert.EndsAt,
            }),
        };
        var json = JsonSerializer.Serialize(normalized) + "\n";
        await _gate.WaitAsync(ct);
        try { await File.AppendAllTextAsync(_file, json, ct); }
        finally { _gate.Release(); }
    }

    public async Task<string> ReadAsync(CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try
        {
            var lines = File.Exists(_file) ? await File.ReadAllLinesAsync(_file, ct) : [];
            return "[" + string.Join(',', lines.TakeLast(1000)) + "]";
        }
        finally { _gate.Release(); }
    }
}
