using System.Text.Json;
using Grpc.Health.V1;
using Grpc.HealthCheck;
using Microsoft.AspNetCore.Server.Kestrel.Core;

var mode = Environment.GetEnvironmentVariable("OBSERVABILITY_MODE") ?? "receiver";
if (mode is not ("receiver" or "inventory-stub"))
    throw new InvalidOperationException("Unknown observability support mode.");
var builder = WebApplication.CreateSlimBuilder(args);
builder.Logging.ClearProviders();
builder.WebHost.ConfigureKestrel(server =>
{
    server.Limits.MaxRequestBodySize = 262144;
    server.ListenAnyIP(8080, listen => listen.Protocols = HttpProtocols.Http1);
    if (mode == "inventory-stub") server.ListenAnyIP(50051, listen => listen.Protocols = HttpProtocols.Http2);
});
if (mode == "inventory-stub")
{
    builder.Services.AddGrpc();
    builder.Services.AddSingleton<InventoryStubState>();
    var health = new HealthServiceImpl();
    health.SetStatus("", HealthCheckResponse.Types.ServingStatus.Serving);
    health.SetStatus("inventory.v1.InventoryService", HealthCheckResponse.Types.ServingStatus.Serving);
    builder.Services.AddSingleton(health);
}
else builder.Services.AddSingleton<AlertJournal>();

var app = builder.Build();
app.MapGet("/health", () => Results.Text("Healthy"));
if (mode == "receiver")
{
    app.MapPost("/alerts", async (HttpRequest request, AlertJournal journal, CancellationToken ct) =>
    {
        try
        {
            var payload = await JsonSerializer.DeserializeAsync<AlertPayload>(request.Body,
                new JsonSerializerOptions(JsonSerializerDefaults.Web), ct);
            if (payload is null || !journal.IsValid(payload)) return Results.BadRequest();
            await journal.AppendAsync(payload, ct);
            SupportLog.Write("AlertNotificationReceived", payload.Alerts.Length);
            return Results.Ok();
        }
        catch (JsonException) { return Results.BadRequest(); }
    });
    app.MapGet("/events", async (AlertJournal journal, CancellationToken ct) =>
        Results.Text(await journal.ReadAsync(ct), "application/json"));
}
else
{
    app.MapGrpcService<InventoryStub>();
    app.MapGrpcService<HealthServiceImpl>();
    app.MapPost("/control", (StubControl control, InventoryStubState state) =>
    {
        if (control.FailEvery is < 0 or > 1000) return Results.BadRequest();
        state.Reset(control.FailEvery);
        return Results.Ok(state.Snapshot());
    });
    app.MapGet("/state", (InventoryStubState state) => state.Snapshot());
}
SupportLog.Write(mode == "receiver" ? "AlertReceiverStarted" : "InventoryStubStarted", 0);
await app.RunAsync();

internal static class SupportLog
{
    public static void Write(string name, int count) => Console.WriteLine(JsonSerializer.Serialize(new
    {
        timestamp = DateTimeOffset.UtcNow, level = "Information", service = "observability-support",
        instance = Environment.MachineName, @event = name, correlation_id = (string?)null,
        outcome = "success", alert_count = count,
    }));
}
