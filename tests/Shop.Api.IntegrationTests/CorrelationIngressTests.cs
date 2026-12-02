using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Shop.Api.Monitoring;
using Shop.Api.Security;
using Shop.SharedKernel.Diagnostics;
using Shop.SharedKernel.Errors;
using Xunit;

namespace Shop.Api.IntegrationTests;

public sealed class CorrelationIngressTests
{
    private const string CallerId = "BA872BED4E2A4FE7A2FC0684B40F7CDB";

    [Theory]
    [InlineData(CallerId)]
    [InlineData("ba872bed4e2a4fe7a2fc0684b40f7cdb")]
    public async Task ValidCallerIdIsNormalizedAndReturnedWithoutChangingTheTraceContract(string supplied)
    {
        await using var host = await LoggingHost.StartAsync();
        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/echo");
        request.Headers.Add(CorrelationId.HeaderName, supplied);
        using var response = await host.Client.SendAsync(request);
        Assert.Equal(supplied.ToLowerInvariant(), Header(response));
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        Assert.Equal(Header(response), body.GetProperty("correlation").GetString());
        Assert.NotEqual(Header(response), body.GetProperty("trace").GetString());
        Assert.All(host.Logs.Events.Where(IsRequestCompletion), entry => Assert.Equal(Header(response), entry.GetProperty("correlation_id").GetString()));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("00000000000000000000000000000000")]
    [InlineData("ba872bed4e2a4fe7a2fc0684b40f7cd")]
    [InlineData("ba872bed4e2a4fe7a2fc0684b40f7cdb0")]
    [InlineData("abcdef12-3456-7890-abcd-ef1234567890")]
    [InlineData("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz")]
    [InlineData(" ba872bed4e2a4fe7a2fc0684b40f7cdb")]
    [InlineData("ba872bed4e2a4fe7a2fc0684b40f7cdb ")]
    [InlineData("ba872bed4e2a4fe7a2fc0684b40f7cdb,1234567890abcdef1234567890abcdef")]
    public async Task InvalidOrMissingIdIsReplacedWithoutRejectingTheRequest(string? supplied)
    {
        await using var host = await LoggingHost.StartAsync();
        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/echo");
        if (supplied is not null) request.Headers.TryAddWithoutValidation(CorrelationId.HeaderName, supplied);
        using var response = await host.Client.SendAsync(request);
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.True(CorrelationId.TryNormalize(Header(response), out var normalized));
        Assert.Equal(normalized, Header(response));
        Assert.NotEqual(supplied, Header(response));
    }

    [Fact]
    public async Task MultipleHeaderValuesAreReplacedAndAbsentRequestsDoNotReuseAnId()
    {
        await using var host = await LoggingHost.StartAsync();
        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/echo");
        request.Headers.TryAddWithoutValidation(CorrelationId.HeaderName, [CallerId, CallerId]);
        using var multiple = await host.Client.SendAsync(request);
        using var first = await host.Client.GetAsync("/health");
        using var second = await host.Client.GetAsync("/health");
        Assert.NotEqual(CallerId.ToLowerInvariant(), Header(multiple));
        Assert.Equal(3, new[] { Header(multiple), Header(first), Header(second) }.Distinct().Count());
    }

    [Theory]
    [InlineData("/api/status/400", 400)]
    [InlineData("/api/status/401", 401)]
    [InlineData("/api/status/403", 403)]
    [InlineData("/api/missing", 404)]
    [InlineData("/api/status/422", 422)]
    [InlineData("/api/status/429", 429)]
    [InlineData("/api/fail", 500)]
    public async Task ErrorResponsesKeepTheHeaderAndProduceOneCompletionWithTheFinalStatus(string path, int status)
    {
        await using var host = await LoggingHost.StartAsync();
        using var request = new HttpRequestMessage(HttpMethod.Get, path);
        request.Headers.Add(CorrelationId.HeaderName, CallerId);
        using var response = await host.Client.SendAsync(request);
        Assert.Equal(status, (int)response.StatusCode);
        Assert.Equal(CallerId.ToLowerInvariant(), Header(response));
        var entry = Assert.Single(host.Logs.Events, IsRequestCompletion);
        Assert.Equal(status, entry.GetProperty("status_code").GetInt32());
        Assert.Equal(status >= 500 ? "failure" : "client_error", entry.GetProperty("outcome").GetString());
        Assert.True(entry.GetProperty("duration_ms").GetDouble() >= 0);
        Assert.DoesNotContain("exception-secret-marker", string.Join('\n', host.Logs.Lines));
    }

    [Fact]
    public async Task TwentyOverlappingRequestsKeepTheirScopesAcrossAwaitAndDoNotLeakAfterward()
    {
        await using var host = await LoggingHost.StartAsync();
        var tasks = Enumerable.Range(1, 20).Select(async index =>
        {
            var id = index.ToString("x32");
            using var request = new HttpRequestMessage(HttpMethod.Get, $"/api/overlap/{index}");
            request.Headers.Add(CorrelationId.HeaderName, id);
            using var response = await host.Client.SendAsync(request);
            Assert.Equal(HttpStatusCode.OK, response.StatusCode);
            Assert.Equal(id, Header(response));
        });
        await Task.WhenAll(tasks).WaitAsync(TimeSpan.FromSeconds(15));
        for (var index = 1; index <= 20; index++)
        {
            var order = new Guid(index, 0, 0, new byte[8]).ToString("D");
            var entries = host.Logs.Events.Where(entry => entry.TryGetProperty("order_id", out var value) && value.GetString() == order).ToArray();
            Assert.Equal(2, entries.Length);
            Assert.All(entries, entry => Assert.Equal(index.ToString("x32"), entry.GetProperty("correlation_id").GetString()));
        }
        Assert.Equal(20, host.Logs.Events.Count(IsRequestCompletion));
        using (var scope = host.App.Services.CreateScope())
        {
            Assert.Null(scope.ServiceProvider.GetRequiredService<CorrelationContext>().Id);
            scope.ServiceProvider.GetRequiredService<ILogger<CorrelationIngressTests>>().LogInformation("Background check");
        }
        Assert.Equal(JsonValueKind.Null, host.Logs.Events.Last().GetProperty("correlation_id").ValueKind);
        using var fresh = await host.Client.GetAsync("/api/echo");
        Assert.DoesNotContain(Header(fresh), Enumerable.Range(1, 20).Select(index => index.ToString("x32")));
    }

    [Fact]
    public async Task NonApiRequestsAreExcludedAndTheBrowserCanReadTheCorrelationHeader()
    {
        await using var host = await LoggingHost.StartAsync();
        foreach (var path in new[] { "/health", "/metrics", "/docs", "/images/item.png", "/apiculture" })
        {
            using var response = await host.Client.GetAsync(path);
            Assert.True(CorrelationId.TryNormalize(Header(response), out _));
        }
        Assert.DoesNotContain(host.Logs.Events, IsRequestCompletion);
        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/echo");
        request.Headers.Add("Origin", "https://frontend.shop.test");
        using var cors = await host.Client.SendAsync(request);
        Assert.Contains("X-Correlation-ID", string.Join(',', cors.Headers.GetValues("Access-Control-Expose-Headers")), StringComparison.OrdinalIgnoreCase);
        using var order = await host.Client.PostAsJsonAsync("/api/v1/orders", new { });
        var received = Assert.Single(host.Logs.Events, entry => entry.GetProperty("event").GetString() == "OrderReceived");
        Assert.Equal(Header(order), received.GetProperty("correlation_id").GetString());
    }

    [Fact]
    public async Task CancellationDisposesTheScopeAndNeverRecordsACompletedSuccess()
    {
        var logs = new JsonLogCapture();
        using var factory = LoggerFactory.Create(logging => logging.ClearProviders().AddProvider(logs.Provider()));
        foreach (var throws in new[] { false, true })
        {
            var context = new DefaultHttpContext();
            context.Request.Path = "/api/cancel";
            context.Request.Method = "GET";
            context.RequestAborted = new CancellationToken(canceled: true);
            var correlation = new CorrelationContext();
            var requests = new RequestLoggingMiddleware(_ => throws ? Task.FromCanceled(context.RequestAborted) : Task.CompletedTask,
                factory.CreateLogger<RequestLoggingMiddleware>());
            var ingress = new CorrelationMiddleware(requests.InvokeAsync, factory.CreateLogger<CorrelationMiddleware>());
            if (throws) await Assert.ThrowsAnyAsync<OperationCanceledException>(() => ingress.InvokeAsync(context, correlation));
            else await ingress.InvokeAsync(context, correlation);
            Assert.Null(correlation.Id);
        }
        Assert.Equal(2, logs.Events.Count(entry => entry.GetProperty("event").GetString() == "HttpRequestAborted"));
        Assert.DoesNotContain(logs.Events, IsRequestCompletion);
        factory.CreateLogger<CorrelationIngressTests>().LogInformation("After cancellation");
        Assert.Equal(JsonValueKind.Null, logs.Events.Last().GetProperty("correlation_id").ValueKind);
    }

    private static bool IsRequestCompletion(JsonElement entry) => entry.GetProperty("event").GetString() == "HttpRequestCompleted";
    private static string Header(HttpResponseMessage response) => Assert.Single(response.Headers.GetValues(CorrelationId.HeaderName));

    private sealed class LoggingHost(WebApplication app, JsonLogCapture logs) : IAsyncDisposable
    {
        internal WebApplication App { get; } = app;
        internal JsonLogCapture Logs { get; } = logs;
        internal HttpClient Client { get; } = app.GetTestClient();

        internal static async Task<LoggingHost> StartAsync()
        {
            var logs = new JsonLogCapture();
            var builder = WebApplication.CreateBuilder(new WebApplicationOptions { EnvironmentName = Environments.Production });
            builder.WebHost.UseTestServer();
            builder.Logging.ClearProviders().AddProvider(logs.Provider());
            builder.Services.AddScoped<CorrelationContext>();
            builder.Services.AddErrorContract();
            builder.Configuration["Cors:AllowedOrigins:0"] = "https://frontend.shop.test";
            builder.Services.AddBrowserSecurity();
            var app = builder.Build();
            app.UseMiddleware<CorrelationMiddleware>();
            app.UseMiddleware<RequestLoggingMiddleware>();
            app.UseExceptionHandler();
            app.UseRouting();
            app.UseFrontendCors();
            app.MapGet("/api/echo", (HttpContext context, CorrelationContext correlation) =>
                Results.Ok(new { correlation = correlation.Id, trace = context.TraceIdentifier }));
            app.MapGet("/api/status/{status:int}", (int status) => Results.StatusCode(status));
            app.MapGet("/api/fail", async Task<IResult> () =>
            {
                await Task.Yield();
                throw new InvalidOperationException("exception-secret-marker");
            });
            app.MapPost("/api/v1/orders", () => Results.Created("/api/v1/orders/1", new { }));
            app.MapGet("/health", () => "Healthy");
            var arrived = 0;
            var barrier = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            app.MapGet("/api/overlap/{index:int}", async (int index, ILogger<CorrelationIngressTests> logger) =>
            {
                var order = new Guid(index, 0, 0, new byte[8]);
                logger.LogInformation("Before await {OrderId}", order);
                if (Interlocked.Increment(ref arrived) == 20) barrier.TrySetResult();
                await barrier.Task.WaitAsync(TimeSpan.FromSeconds(10));
                logger.LogInformation("After await {OrderId}", order);
                return Results.Ok();
            });
            await app.StartAsync();
            return new LoggingHost(app, logs);
        }

        public async ValueTask DisposeAsync()
        {
            Client.Dispose();
            await App.DisposeAsync();
        }
    }
}
