using System.Data.Common;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using Shop.Modules.Orders.Data;
using Shop.Modules.Orders.Domain;
using Shop.Modules.Orders.Outbox;
using Shop.SharedKernel.Diagnostics;
using Xunit;

namespace Shop.Modules.Orders.IntegrationTests;

[Collection("Outbox relay")]
public sealed class OutboxCorrelationTests(OutboxRelayFixture fixture) : IAsyncLifetime
{
    public async Task InitializeAsync()
    {
        fixture.Publisher.Reset();
        await using var scope = fixture.App.Services.CreateAsyncScope();
        await scope.ServiceProvider.GetRequiredService<OrdersDbContext>().OutboxMessages.ExecuteDeleteAsync();
    }

    public Task DisposeAsync() => Task.CompletedTask;

    [Fact]
    public async Task SeparateRequestsRetainTheirOwnIdsWhenAnotherScopePublishesTheBatchLater()
    {
        var ids = new[] { CorrelationId.Create(), CorrelationId.Create(), CorrelationId.Create() };
        var orders = await Task.WhenAll(ids.Select(SaveAsync));
        Assert.Empty(fixture.Publisher.Received);
        await fixture.RunOutboxPassAsync();
        foreach (var (order, index) in orders.Select((order, index) => (order, index)))
        {
            var row = Assert.Single(await fixture.OutboxRowsForAsync(order));
            var sent = Assert.Single(fixture.Publisher.Received, message => message.MessageId == row.Id);
            Assert.Equal(ids[index], row.CorrelationId);
            Assert.Equal(ids[index], sent.CorrelationId);
            Assert.Equal("request", sent.CorrelationOrigin);
        }
    }

    [Fact]
    public async Task RepublishKeepsTheOriginalRequestIdAndMessageId()
    {
        var id = CorrelationId.Create();
        var order = await SaveAsync(id);
        fixture.Publisher.Failure = _ => "controlled failure";
        await fixture.RunOutboxPassAsync();
        var failed = Assert.Single(await fixture.OutboxRowsForAsync(order));
        Assert.Null(failed.PublishedAt);
        fixture.Publisher.Failure = null;
        await fixture.RunOutboxPassAsync();
        Assert.Equal(2, fixture.Publisher.Received.Count);
        Assert.All(fixture.Publisher.Received, message =>
        {
            Assert.Equal(id, message.CorrelationId);
            Assert.Equal(failed.Id, message.MessageId);
        });
    }

    [Fact]
    public async Task LegacyMetadataIsCommittedBeforeThePublisherRunsAndSurvivesItsFailure()
    {
        var order = await SaveAsync(CorrelationId.Create());
        var row = Assert.Single(await fixture.OutboxRowsForAsync(order));
        await using (var scope = fixture.App.Services.CreateAsyncScope())
            await scope.ServiceProvider.GetRequiredService<OrdersDbContext>().Database.ExecuteSqlAsync($"""
                UPDATE orders.outbox_messages SET correlation_id = NULL, correlation_origin = NULL WHERE id = {row.Id}
                """);
        var hold = fixture.Publisher.HoldNextBatch();
        fixture.Publisher.Failure = _ => "controlled failure";
        var pass = fixture.RunOutboxPassAsync();
        try
        {
            await hold.Reached.Task.WaitAsync(TimeSpan.FromSeconds(10));
            // Read from a different connection while the publication transaction is still open.
            var prepared = Assert.Single(await fixture.OutboxRowsForAsync(order));
            Assert.Equal(row.Id.ToString("N"), prepared.CorrelationId);
            Assert.Equal("legacy_outbox", prepared.CorrelationOrigin);
        }
        finally { hold.Release.TrySetResult(); }
        await pass;
        fixture.Publisher.Failure = null;
        await fixture.RunOutboxPassAsync();
        Assert.All(fixture.Publisher.Received, message =>
        {
            Assert.Equal(row.Id.ToString("N"), message.CorrelationId);
            Assert.Equal("legacy_outbox", message.CorrelationOrigin);
        });
    }

    private async Task<Guid> SaveAsync(string correlation)
    {
        await using var scope = fixture.App.Services.CreateAsyncScope();
        scope.ServiceProvider.GetRequiredService<CorrelationContext>().Initialize(correlation);
        var db = scope.ServiceProvider.GetRequiredService<OrdersDbContext>();
        var order = Order.Place(OrdersApiFixture.CustomerA, "customer@shop.test",
            [(FakeProductCatalog.Book.Id, "Book", 19.95m, 1)], DateTimeOffset.UtcNow);
        db.Orders.Add(order);
        await db.SaveChangesAsync();
        return order.Id;
    }

    [Fact]
    public async Task LegacyRowArrivingAfterPreparationWaitsUntilItsMetadataHasCommitted()
    {
        await SaveAsync(CorrelationId.Create());
        var lateId = Guid.CreateVersion7();
        await using var scope = fixture.App.Services.CreateAsyncScope();
        var appDb = scope.ServiceProvider.GetRequiredService<OrdersDbContext>();
        var interceptor = new BeforeClaim(async ct =>
        {
            // An older writer commits after the relay's metadata preparation but before its claim query.
            await using var writerScope = fixture.App.Services.CreateAsyncScope();
            var writer = writerScope.ServiceProvider.GetRequiredService<OrdersDbContext>();
            var occurred = DateTimeOffset.UtcNow.AddDays(-1);
            var payload = "{}";
            await writer.Database.ExecuteSqlAsync($"""
                INSERT INTO orders.outbox_messages (id, type, payload, occurred_at, attempts)
                VALUES ({lateId}, 'order.placed', {payload}::jsonb, {occurred}, 0)
                """, ct);
        });
        var options = new DbContextOptionsBuilder<OrdersDbContext>()
            .UseNpgsql(appDb.Database.GetConnectionString()).AddInterceptors(interceptor).Options;
        await using var relayDb = new OrdersDbContext(options);
        var processor = new OutboxProcessor(relayDb, fixture.Publisher,
            Options.Create(new OutboxOptions { BatchSize = 3 }), TimeProvider.System, NullLogger<OutboxProcessor>.Instance);

        await processor.PublishPendingAsync(default);
        Assert.DoesNotContain(fixture.Publisher.Received, message => message.MessageId == lateId);
        var pending = await appDb.OutboxMessages.AsNoTracking().SingleAsync(row => row.Id == lateId);
        Assert.Null(pending.CorrelationId);
        Assert.Null(pending.PublishedAt);

        var hold = fixture.Publisher.HoldNextBatch();
        var next = processor.PublishPendingAsync(default);
        try
        {
            await hold.Reached.Task.WaitAsync(TimeSpan.FromSeconds(10));
            var prepared = await appDb.OutboxMessages.AsNoTracking().SingleAsync(row => row.Id == lateId);
            Assert.Equal(lateId.ToString("N"), prepared.CorrelationId);
            Assert.Equal("legacy_outbox", prepared.CorrelationOrigin);
        }
        finally { hold.Release.TrySetResult(); }
        await next;
        Assert.Equal(lateId.ToString("N"), Assert.Single(fixture.Publisher.Received,
            message => message.MessageId == lateId).CorrelationId);
    }

    private sealed class BeforeClaim(Func<CancellationToken, Task> insert) : DbCommandInterceptor
    {
        private int _called;
        public override async ValueTask<InterceptionResult<DbDataReader>> ReaderExecutingAsync(
            DbCommand command, CommandEventData eventData, InterceptionResult<DbDataReader> result,
            CancellationToken cancellationToken = default)
        {
            if (command.CommandText.Contains("SELECT * FROM orders.outbox_messages", StringComparison.Ordinal) &&
                Interlocked.Exchange(ref _called, 1) == 0)
                await insert(cancellationToken);
            return result;
        }
    }

    [Fact]
    public async Task MixedPublishOutcomesLogEachStoredIdAndAttemptWithoutPrivateFailureText()
    {
        var firstId = CorrelationId.Create();
        var secondId = CorrelationId.Create();
        var firstOrder = await SaveAsync(firstId);
        var secondOrder = await SaveAsync(secondId);
        var first = Assert.Single(await fixture.OutboxRowsForAsync(firstOrder));
        var second = Assert.Single(await fixture.OutboxRowsForAsync(secondOrder));
        fixture.Publisher.Failure = message => message.MessageId == first.Id ? "fake-private-publish-failure" : null;
        var logs = new OutboxJsonLogCapture();
        using var logging = LoggerFactory.Create(builder => builder.ClearProviders().AddProvider(logs.Provider()));
        await using var scope = fixture.App.Services.CreateAsyncScope();
        var processor = new OutboxProcessor(scope.ServiceProvider.GetRequiredService<OrdersDbContext>(), fixture.Publisher,
            Options.Create(new OutboxOptions { BatchSize = 3 }), TimeProvider.System, logging.CreateLogger<OutboxProcessor>());
        await processor.PublishPendingAsync(default);

        foreach (var expected in new[]
        {
            (Event: "OutboxPublishFailed", Id: firstId, Message: first.Id, Outcome: "failure"),
            (Event: "OutboxPublished", Id: secondId, Message: second.Id, Outcome: "success"),
        })
        {
            var entry = Assert.Single(logs.Events, entry => entry.GetProperty("event").GetString() == expected.Event);
            Assert.Equal(expected.Id, entry.GetProperty("correlation_id").GetString());
            Assert.Equal(expected.Message, entry.GetProperty("message_id").GetGuid());
            Assert.Equal(1, entry.GetProperty("attempt").GetInt32());
            Assert.Equal(expected.Outcome, entry.GetProperty("outcome").GetString());
        }
        Assert.DoesNotContain("fake-private-publish-failure", string.Join('\n', logs.Lines));
    }
}
