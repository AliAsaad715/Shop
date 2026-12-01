using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Shop.Modules.Products.Contracts;
using Shop.SharedKernel.Auth;
using Xunit;
using Xunit.Abstractions;

namespace Shop.Api.IntegrationTests;

[Collection(R409Collection.Name)]
public sealed class ApiMetricsTests(R409ApiFixture fixture, ITestOutputHelper output) : IAsyncLifetime
{
    private readonly CancellationTokenSource _timeout = new(TimeSpan.FromSeconds(120));
    private readonly List<Replica> _replicas = [];

    public async Task InitializeAsync()
    {
        try
        {
            for (var i = 1; i <= 3; i++)
            {
                var parent = await fixture.CreateApiAsync(_timeout.Token);
                var inventory = new ControlledInventory();
                var name = $"api{i}";
                var factory = parent.WithWebHostBuilder(builder =>
                {
                    // Program reads this before builder.Build(), so supply a bootstrap host setting.
                    builder.UseSetting("INSTANCE_NAME", name);
                    builder.ConfigureTestServices(services =>
                    {
                        services.RemoveAll<IInventoryService>();
                        services.AddSingleton<IInventoryService>(inventory);
                    });
                });
                // The parent owns/disposes the derived factory as well, including a partially started host.
                var replica = new Replica(name, parent, inventory);
                _replicas.Add(replica);
                replica.Client = factory.CreateClient(new WebApplicationFactoryClientOptions
                {
                    BaseAddress = R409ApiFactory.BaseAddress, AllowAutoRedirect = false,
                });
                replica.Client.Timeout = TimeSpan.FromSeconds(15);
            }
        }
        catch
        {
            await DisposeAsync();
            throw;
        }
    }

    public async Task DisposeAsync()
    {
        foreach (var replica in _replicas)
        {
            replica.Client?.Dispose();
            await replica.Parent.DisposeAsync();
        }
        _replicas.Clear();
        _timeout.Dispose();
    }

    [Fact]
    public async Task ThreeRealHostsStartAtZeroAndCountSuccessAndMappedServerFailureExactlyOnce()
    {
        foreach (var replica in _replicas)
        {
            var initial = await ScrapeAsync(replica);
            AssertContract(initial);
            AssertCounts(initial, success: 0, clientErrors: 0, serverErrors: 0);
            Assert.Equal(0, initial.DurationSum);

            using var success = await OrderAsync(replica);
            Assert.Equal(HttpStatusCode.Created, success.StatusCode);
            Assert.Equal(replica.Name, Assert.Single(success.Headers.GetValues("X-Instance")));
            AssertCounts(await ScrapeAsync(replica), success: 1, clientErrors: 0, serverErrors: 0);

            replica.Inventory.Error = new InvalidOperationException("Controlled metrics test failure");
            using var failure = await OrderAsync(replica);
            Assert.Equal(HttpStatusCode.InternalServerError, failure.StatusCode);
            Assert.Equal("application/problem+json", failure.Content.Headers.ContentType?.MediaType);
            Assert.Equal(replica.Name, Assert.Single(failure.Headers.GetValues("X-Instance")));
            var problem = await failure.Content.ReadFromJsonAsync<JsonElement>(_timeout.Token);
            Assert.Equal("common.internal_error", problem.GetProperty("code").GetString());
            using var health = await replica.Client.GetAsync("/health", _timeout.Token);
            Assert.Equal(HttpStatusCode.OK, health.StatusCode);
            var final = await ScrapeAsync(replica);
            AssertCounts(final, success: 1, clientErrors: 0, serverErrors: 1);
            output.WriteLine($"{replica.Name}: 201 + mapped 500 + excluded health/scrapes; counter 2xx=1, 5xx=1, histogram count={final.DurationCount}");
        }
        // A shared/static registry would make the next replica's initial values nonzero.
    }

    [Fact]
    public async Task MappedClientAndAuthorizationFailuresIncreaseTrafficWithoutIncreasingServerErrors()
    {
        var replica = _replicas[0];
        replica.Inventory.Error = new DbUpdateConcurrencyException("Controlled concurrent write");
        using var conflict = await OrderAsync(replica);
        Assert.Equal(HttpStatusCode.Conflict, conflict.StatusCode);
        var problem = await conflict.Content.ReadFromJsonAsync<JsonElement>(_timeout.Token);
        Assert.Equal("common.concurrency_conflict", problem.GetProperty("code").GetString());

        using var anonymous = await OrderAsync(replica, authenticated: false);
        Assert.Equal(HttpStatusCode.Unauthorized, anonymous.StatusCode);
        using var admin = await OrderAsync(replica, role: Roles.Admin);
        Assert.Equal(HttpStatusCode.Forbidden, admin.StatusCode);
        using var missing = await replica.Client.GetAsync("/api/v1/missing", _timeout.Token);
        Assert.Equal(HttpStatusCode.NotFound, missing.StatusCode);
        AssertCounts(await ScrapeAsync(replica), success: 0, clientErrors: 4, serverErrors: 0);
    }

    [Fact]
    public async Task HealthScrapesStaticPagesAndOtherNonApiPathsDoNotChangeEitherMetric()
    {
        var replica = _replicas[0];
        var initial = await ScrapeAsync(replica);
        foreach (var path in new[]
        {
            "/health", "/health?probe=1", "/metrics", "/Metrics", "/metrics/", "/metrics?probe=1",
            "/docs", "/app/orders.html", "/app/css/app.css", "/images/products/missing.png",
            "/hubs/orders/negotiate", "/apiculture",
        })
        {
            using var response = await replica.Client.GetAsync(path, _timeout.Token);
            if (path.StartsWith("/metrics", StringComparison.OrdinalIgnoreCase))
                Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        }
        using var docs = await replica.Client.GetAsync("/openapi/v1.json", _timeout.Token);
        docs.EnsureSuccessStatusCode();
        var document = await docs.Content.ReadFromJsonAsync<JsonElement>(_timeout.Token);
        Assert.False(document.GetProperty("paths").TryGetProperty("/metrics", out _));
        var final = await ScrapeAsync(replica);
        AssertCounts(final, success: 0, clientErrors: 0, serverErrors: 0);
        Assert.Equal(initial.Samples.OrderBy(entry => entry.Key), final.Samples.OrderBy(entry => entry.Key));
    }

    [Fact]
    public async Task ConcurrentRequestsKeepExactCountsAndIdsNeverBecomeMetricLabels()
    {
        var replica = _replicas[0];
        var marker = Guid.NewGuid().ToString("N");
        var requests = Enumerable.Range(0, 20).Select(async i =>
        {
            using var response = await replica.Client.GetAsync($"/api/v1/products?marker={marker}&request={i}", _timeout.Token);
            Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        });
        await Task.WhenAll(requests);
        foreach (var id in new[] { Guid.NewGuid(), Guid.NewGuid() })
        {
            using var response = await replica.Client.GetAsync($"/api/v1/products/{id}?correlation_id={marker}", _timeout.Token);
            Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
        }
        var final = await ScrapeAsync(replica);
        AssertCounts(final, success: 20, clientErrors: 2, serverErrors: 0);
        AssertContract(final);
        Assert.DoesNotContain(marker, final.Text);
        Assert.DoesNotContain("/api/", final.Text);
        foreach (var other in _replicas.Skip(1)) AssertCounts(await ScrapeAsync(other), 0, 0, 0);
    }

    [Fact]
    public async Task DurationIsMeasuredInSecondsAndEveryBucketRemainsCumulative()
    {
        var replica = _replicas[0];
        replica.Inventory.Delay = TimeSpan.FromMilliseconds(200);
        using var response = await OrderAsync(replica);
        Assert.Equal(HttpStatusCode.Created, response.StatusCode);
        var final = await ScrapeAsync(replica);
        AssertCounts(final, success: 1, clientErrors: 0, serverErrors: 0);
        // Includes at least the deliberate 200 ms wait; a millisecond-valued sum would exceed this upper bound.
        Assert.InRange(final.DurationSum, .15, 15);
        double previous = 0;
        foreach (var bucket in new[] { "0.01", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "+Inf" })
        {
            var value = final.Samples[$"shop_api_request_duration_seconds_bucket{{le=\"{bucket}\"}}"];
            Assert.InRange(value, previous, final.DurationCount);
            previous = value;
        }
        Assert.Equal(final.DurationCount, previous);
    }

    private async Task<HttpResponseMessage> OrderAsync(Replica replica, bool authenticated = true, string role = Roles.Customer)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/api/v1/orders")
        {
            Content = JsonContent.Create(new { lines = new[] { new { productId = R409ApiFactory.R409Catalog.Book.Id, quantity = 1 } } }),
        };
        if (authenticated)
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", replica.Parent.Token(Guid.NewGuid(), role));
        return await replica.Client.SendAsync(request, _timeout.Token);
    }

    private async Task<Snapshot> ScrapeAsync(Replica replica)
    {
        using var response = await replica.Client.GetAsync("/metrics", _timeout.Token);
        Assert.Equal(HttpStatusCode.OK, response.StatusCode); // No JWT: the scrape endpoint explicitly overrides fallback auth.
        Assert.Equal("text/plain", response.Content.Headers.ContentType?.MediaType);
        var text = await response.Content.ReadAsStringAsync(_timeout.Token);
        var samples = text.Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Select(line => line.Trim()).Where(line => !line.StartsWith('#'))
            .Select(line => line.Split(' ', StringSplitOptions.RemoveEmptyEntries))
            .ToDictionary(parts => parts[0], parts => double.Parse(parts[1], CultureInfo.InvariantCulture));
        return new Snapshot(text, samples);
    }

    private static void AssertCounts(Snapshot snapshot, int success, int clientErrors, int serverErrors)
    {
        Assert.Equal(0, snapshot.Count("1xx"));
        Assert.Equal(success, snapshot.Count("2xx"));
        Assert.Equal(0, snapshot.Count("3xx"));
        Assert.Equal(clientErrors, snapshot.Count("4xx"));
        Assert.Equal(serverErrors, snapshot.Count("5xx"));
        Assert.Equal(success + clientErrors + serverErrors, snapshot.DurationCount);
    }

    private static void AssertContract(Snapshot snapshot)
    {
        Assert.Contains("# TYPE shop_api_requests_total counter", snapshot.Text);
        Assert.Contains("# TYPE shop_api_request_duration_seconds histogram", snapshot.Text);
        Assert.Equal(16, snapshot.Samples.Count); // Five status classes, nine buckets, count and sum, no other metric families.
        foreach (var name in snapshot.Samples.Keys)
        {
            if (name.StartsWith("shop_api_requests_total", StringComparison.Ordinal))
                Assert.Matches("^shop_api_requests_total\\{status_class=\"[1-5]xx\"\\}$", name);
            else if (name.StartsWith("shop_api_request_duration_seconds_bucket", StringComparison.Ordinal))
                Assert.Matches("^shop_api_request_duration_seconds_bucket\\{le=\"[^\"]+\"\\}$", name);
            else
                Assert.Contains(name, new[] { "shop_api_request_duration_seconds_count", "shop_api_request_duration_seconds_sum" });
        }
    }

    private sealed record Snapshot(string Text, Dictionary<string, double> Samples)
    {
        public double Count(string status) => Samples[$"shop_api_requests_total{{status_class=\"{status}\"}}"];
        public double DurationCount => Samples["shop_api_request_duration_seconds_count"];
        public double DurationSum => Samples["shop_api_request_duration_seconds_sum"];
    }

    private sealed record Replica(string Name, R409ApiFactory Parent, ControlledInventory Inventory)
    {
        public HttpClient Client { get; set; } = null!;
    }

    private sealed class ControlledInventory : IInventoryService
    {
        public Exception? Error { get; set; }
        public TimeSpan Delay { get; set; }
        public Task<int> GetAvailableAsync(Guid productId, CancellationToken ct) => Task.FromResult(100);
        public async Task<ReserveResult> ReserveAsync(Guid orderId, IReadOnlyList<StockLine> lines, CancellationToken ct)
        {
            if (Delay > TimeSpan.Zero) await Task.Delay(Delay, ct);
            if (Error is { } error) throw error;
            return new ReserveResult(success: true);
        }
        public Task ReleaseAsync(Guid orderId, CancellationToken ct) => Task.CompletedTask;
    }
}
