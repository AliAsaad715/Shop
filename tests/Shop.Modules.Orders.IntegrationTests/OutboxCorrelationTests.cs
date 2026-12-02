using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Shop.Modules.Orders.Data;
using Shop.Modules.Orders.Domain;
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
}
