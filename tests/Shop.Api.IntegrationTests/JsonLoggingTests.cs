using System.Text.Json;
using Microsoft.Extensions.Logging;
using Npgsql;
using Shop.SharedKernel.Diagnostics;
using Shop.SharedKernel.Errors;
using Xunit;

namespace Shop.Api.IntegrationTests;

public sealed class JsonLoggingTests
{
    [Fact]
    public void CorrelationOriginIsAllowlistedInsteadOfRenderingAnArbitraryAmqpHeader()
    {
        var capture = new JsonLogCapture("worker", "worker-1");
        using var factory = LoggerFactory.Create(logging => logging.ClearProviders().AddProvider(capture.Provider()));
        var logger = factory.CreateLogger("Shop.CorrelationTest");
        foreach (var origin in new[] { "legacy_message", "fake-secret-origin" })
        {
            using var scope = logger.BeginScope(new Dictionary<string, object?> { ["correlation_origin"] = origin });
            logger.LogInformation(ShopLogEvents.EmailCompleted, "Completed {Outcome}", "success");
        }
        Assert.Equal("legacy_message", capture.Events[0].GetProperty("correlation_origin").GetString());
        Assert.False(capture.Events[1].TryGetProperty("correlation_origin", out _));
        Assert.DoesNotContain("fake-secret-origin", string.Join('\n', capture.Lines));
    }

    [Theory]
    [InlineData("api", "api1")]
    [InlineData("worker", "worker-container")]
    public void AllowlistDropsMessagesExceptionsAndUnknownPropertiesInEveryEvent(string service, string instance)
    {
        const string marker = "fake-password-token-cookie-marker";
        var capture = new JsonLogCapture(service, instance);
        using var factory = LoggerFactory.Create(logging => logging.ClearProviders().AddProvider(capture.Provider()));
        var logger = factory.CreateLogger("Shop.PrivacyTest");
        using (logger.BeginScope(new Dictionary<string, object?>
        {
            ["correlation_id"] = "ba872bed4e2a4fe7a2fc0684b40f7cdb", ["Authorization"] = marker,
            ["Cookie"] = marker, ["Body"] = new { Password = marker }, ["service"] = marker, ["instance"] = marker,
        }))
        {
            logger.LogInformation("Unstructured secret " + marker);
            logger.LogWarning("Secret {Password} {Token} {Query} {Path} {ConnectionString}", marker, marker, marker, marker, marker);
            logger.LogError(new InvalidOperationException(marker, new ArgumentException(marker)), "Failure " + marker);
            logger.LogError(ShopLogEvents.RequestFailed, "Safe {ErrorCode} {StatusCode}", ErrorCodes.Common.InternalError, 500);
        }
        Assert.Equal(4, capture.Lines.Length);
        Assert.DoesNotContain(marker, string.Join('\n', capture.Lines));
        var allowed = new HashSet<string>
        {
            "timestamp", "level", "service", "instance", "event", "correlation_id", "outcome", "source", "event_id",
            "method", "route", "status_code", "duration_ms", "error_code", "exception_type", "order_id", "message_id", "attempt", "client_ip", "trace_id",
        };
        foreach (var entry in capture.Events)
        {
            Assert.All(entry.EnumerateObject(), field => Assert.Contains(field.Name, allowed));
            Assert.Equal(service, entry.GetProperty("service").GetString());
            Assert.Equal(instance, entry.GetProperty("instance").GetString());
            Assert.EndsWith("Z", entry.GetProperty("timestamp").GetString());
            Assert.Equal("ba872bed4e2a4fe7a2fc0684b40f7cdb", entry.GetProperty("correlation_id").GetString());
        }
        Assert.Equal("System.ArgumentException", capture.Events[2].GetProperty("exception_type").GetString());
        Assert.Equal("common.internal_error", capture.Events[3].GetProperty("error_code").GetString());
    }

    [Fact]
    public void StableEventsAndSqlStatePreserveProofEvidenceWithoutFreeText()
    {
        var capture = new JsonLogCapture();
        using var factory = LoggerFactory.Create(logging => logging.ClearProviders().AddProvider(capture.Provider()));
        var logger = factory.CreateLogger("Shop.EventsTest");
        var order = Guid.NewGuid();
        var message = Guid.NewGuid();
        logger.LogInformation(ShopLogEvents.EmailCompleted, "Sent {OrderId} {MessageId} {Attempt} {Outcome}", order, message, 2, "success");
        logger.LogError(new PostgresException("fake-secret", "ERROR", "ERROR", "53300"), "database failure");
        factory.CreateLogger("Microsoft.Hosting.Lifetime").LogInformation(new EventId(14, "ListeningOn"), "address fake-secret");
        Assert.Equal("EmailCompleted", capture.Events[0].GetProperty("event").GetString());
        Assert.Equal(order.ToString(), capture.Events[0].GetProperty("order_id").GetString());
        Assert.Equal(message.ToString(), capture.Events[0].GetProperty("message_id").GetString());
        Assert.Equal(2, capture.Events[0].GetProperty("attempt").GetInt32());
        Assert.Equal("53300", capture.Events[1].GetProperty("error_code").GetString());
        Assert.Equal("HostListening", capture.Events[2].GetProperty("event").GetString());
        Assert.All(capture.Events, entry => Assert.Equal(JsonValueKind.Null, entry.GetProperty("correlation_id").ValueKind));
        Assert.DoesNotContain("fake-secret", string.Join('\n', capture.Lines));
    }

    [Fact]
    public void TrustedProxyAuditFieldsAcceptOnlyTypedAddressesAndTraceIds()
    {
        var capture = new JsonLogCapture();
        using var factory = LoggerFactory.Create(logging => logging.ClearProviders().AddProvider(capture.Provider()));
        var logger = factory.CreateLogger("Shop.ProxyTest");
        logger.LogInformation(ShopLogEvents.LoginRateLimitPartition, "Partition {ClientIp} {TraceId}", "192.0.2.1", "0HNABCDEF1234:00000001");
        logger.LogInformation(ShopLogEvents.LoginRateLimitPartition, "Partition {ClientIp} {TraceId}", "fake-secret-marker", "fake-secret-marker");
        Assert.Equal("192.0.2.1", capture.Events[0].GetProperty("client_ip").GetString());
        Assert.Equal("0HNABCDEF1234:00000001", capture.Events[0].GetProperty("trace_id").GetString());
        Assert.False(capture.Events[1].TryGetProperty("client_ip", out _));
        Assert.False(capture.Events[1].TryGetProperty("trace_id", out _));
        Assert.DoesNotContain("fake-secret-marker", string.Join('\n', capture.Lines));
    }
}
