using System.Net;
using DotNet.Testcontainers.Builders;
using Xunit;

namespace Shop.Api.IntegrationTests;

public sealed class MetricsIngressTests
{
    [Fact]
    public async Task ProductionNginxBlocksMetricsVariantsBeforeTheyCanReachAnUpstream()
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        var configuration = await File.ReadAllBytesAsync(Path.Combine(AppContext.BaseDirectory, "nginx", "default.conf"), timeout.Token);
        await using var nginx = new ContainerBuilder("nginx:1.30.7-alpine")
            .WithResourceMapping(configuration, "/etc/nginx/conf.d/default.conf")
            .WithPortBinding(80, true)
            .WithWaitStrategy(Wait.ForUnixContainer().UntilInternalTcpPortIsAvailable(80))
            .Build();
        await nginx.StartAsync(timeout.Token);
        var syntax = await nginx.ExecAsync(["nginx", "-t"], timeout.Token);
        Assert.True(syntax.ExitCode == 0, syntax.Stderr);
        using var client = new HttpClient
        {
            BaseAddress = new Uri($"http://{nginx.Hostname}:{nginx.GetMappedPublicPort(80)}"),
            Timeout = TimeSpan.FromSeconds(10),
        };
        foreach (var path in new[] { "/metrics", "/Metrics", "/metrics/", "/metrics?probe=1", "/METRICS/child", "/m%65trics" })
        {
            using var response = await client.GetAsync(path, timeout.Token);
            Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
            Assert.False(response.Headers.Contains("X-Instance"));
        }
        using var post = await client.PostAsync("/metrics", null, timeout.Token);
        Assert.Equal(HttpStatusCode.NotFound, post.StatusCode);
        // With no APIs on this network an ordinary proxied request fails differently. A catch-all 404 cannot pass.
        using var ordinary = await client.GetAsync("/api/v1/products", timeout.Token);
        Assert.Equal(HttpStatusCode.BadGateway, ordinary.StatusCode);
    }
}
