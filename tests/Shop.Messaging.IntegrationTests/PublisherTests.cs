using System.Text;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using RabbitMQ.Client;
using Shop.Messaging.Publishing;
using Xunit;

namespace Shop.Messaging.IntegrationTests;

/// <summary>
/// A publish counts only once RabbitMQ confirms it: confirmed messages are stored and persistent, an unroutable one
/// fails instead of vanishing, and failed emails reach the dead-letter queue.
/// </summary>
[Collection(RabbitMqCollection.Name)]
public sealed class PublisherTests(RabbitMqFixture fixture) : IAsyncLifetime
{
    private IHost _host = null!;
    private IEventPublisher _publisher = null!;

    public async Task InitializeAsync()
    {
        _host = await fixture.StartConnectedHostAsync();
        _publisher = _host.Services.GetRequiredService<IEventPublisher>();
        await fixture.PurgeAsync();
    }

    public async Task DisposeAsync()
    {
        await _host.StopAsync();
        _host.Dispose();
    }

    [Fact]
    public async Task ConfirmedOrderPlacedEventWaitsInTheEmailQueueAsAPersistentMessage()
    {
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced, """{"orderNumber":"SO-1001"}""");

        var results = await _publisher.PublishAsync([message], default);

        Assert.Equal(PublishResult.Success(message.MessageId), Assert.Single(results));
        var stored = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), stored.BasicProperties.MessageId);
        Assert.Equal(ShopTopology.DefaultExchange, stored.Exchange);
        Assert.Equal(ShopTopology.EmailQueue, stored.RoutingKey);
        Assert.Equal("order.placed", stored.BasicProperties.Type);
        Assert.Equal("application/json", stored.BasicProperties.ContentType);
        Assert.Equal(DeliveryModes.Persistent, stored.BasicProperties.DeliveryMode);
        Assert.Equal(message.OccurredAt.ToUnixTimeSeconds(), stored.BasicProperties.Timestamp.UnixTime);
        Assert.Equal("""{"orderNumber":"SO-1001"}""", Encoding.UTF8.GetString(stored.Body.Span));
    }

    [Fact]
    public async Task BatchIsConfirmedAndQueuedInListOrder()
    {
        var batch = Enumerable.Range(1, 100)
            .Select(n => RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced, $$"""{"n":{{n}}}"""))
            .ToList();

        var results = await _publisher.PublishAsync(batch, default);

        Assert.All(results, result => Assert.True(result.Confirmed, result.Failure));
        Assert.Equal(batch.Select(message => message.MessageId), results.Select(result => result.MessageId));
        Assert.Equal(100u, await fixture.CountAsync(ShopTopology.EmailQueue));
        var queued = new List<string>();
        for (var i = 0; i < batch.Count; i++)
        {
            queued.Add((await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: true)).BasicProperties.MessageId!);
        }

        Assert.Equal(batch.Select(message => message.MessageId.ToString()), queued);
    }

    [Fact]
    public async Task CorrelationIsAnAmqpPropertyOnBothDestinationsAndDoesNotReplaceMessageId()
    {
        var connection = await _host.Services.GetRequiredService<RabbitMqConnection>().GetAsync(default);
        await using var channel = await connection.CreateChannelAsync();
        var liveQueue = await ShopTopology.DeclareLiveQueueAsync(channel, default);
        var cid = Guid.NewGuid().ToString("N");
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced) with
        { CorrelationId = cid.ToUpperInvariant(), CorrelationOrigin = "request" };
        Assert.True(Assert.Single(await _publisher.PublishAsync([message], default)).Confirmed);
        foreach (var queue in new[] { ShopTopology.EmailQueue, liveQueue })
        {
            var stored = await RabbitMqFixture.GetSoonAsync(channel, queue, autoAck: true);
            Assert.Equal(cid, stored.BasicProperties.CorrelationId);
            Assert.Equal(message.MessageId.ToString(), stored.BasicProperties.MessageId);
            Assert.Equal("request", RabbitMqFixture.Header(stored.BasicProperties, MessageCorrelation.OriginHeader));
            Assert.Equal(message.Body.ToArray(), stored.Body.ToArray());
        }
    }

    [Fact]
    public async Task MissingEmailQueueFailsItsOrderWhileTheRestOfTheBatchIsConfirmed()
    {
        // As if someone deleted the email queue: order.placed must reach this exact queue. The next
        // test's host declares the queue again when it connects
        await fixture.Probe.QueueDeleteAsync(ShopTopology.EmailQueue, ifUnused: false, ifEmpty: false);
        var placed = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced);
        var changed = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderStatusChanged);

        var results = await _publisher.PublishAsync([placed, changed], default);

        Assert.False(results[0].Confirmed);
        Assert.Contains($"No queue is bound for '{ShopTopology.EmailQueue}'", results[0].Failure);
        Assert.True(results[1].Confirmed, results[1].Failure);

        // The channel survives a return, so the next batch goes through
        Assert.True((await _publisher.PublishAsync([RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderStatusChanged)], default))[0].Confirmed);
    }

    [Fact]
    public async Task LiveQueueCannotConfirmAnOrderWhenTheEmailQueueIsMissing()
    {
        var connection = await _host.Services.GetRequiredService<RabbitMqConnection>().GetAsync(default);
        await using var liveChannel = await connection.CreateChannelAsync();
        var liveQueue = await ShopTopology.DeclareLiveQueueAsync(liveChannel, default);
        await fixture.Probe.QueueDeleteAsync(ShopTopology.EmailQueue, ifUnused: false, ifEmpty: false);
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced);

        var result = Assert.Single(await _publisher.PublishAsync([message], default));

        Assert.False(result.Confirmed);
        Assert.False(await fixture.ExistsAsync(ShopTopology.EmailQueue));
        var live = await RabbitMqFixture.GetSoonAsync(liveChannel, liveQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), live.BasicProperties.MessageId);

        // A new host repairs the topology. Retry the same logical event, as the outbox does.
        using var repaired = await fixture.StartConnectedHostAsync();
        Assert.True(Assert.Single(await _publisher.PublishAsync([message], default)).Confirmed);
        var email = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), email.BasicProperties.MessageId);
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailQueue));
        await repaired.StopAsync();
    }

    [Fact]
    public async Task StatusChangeNobodyListensForIsConfirmedAndDropped()
    {
        // Until the live-update queues arrive (R4-07) no queue takes status changes, and that is fine: no page is
        // watching. Retrying would only hold up the outbox relay
        var changed = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderStatusChanged);

        var results = await _publisher.PublishAsync([changed], default);

        Assert.Equal(PublishResult.Success(changed.MessageId), Assert.Single(results));
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailQueue));
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailDeadLetterQueue));
    }

    [Fact]
    public async Task RejectedEmailMessageMovesToTheDeadLetterQueue()
    {
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced);
        Assert.True((await _publisher.PublishAsync([message], default))[0].Confirmed);

        // What the worker will do with an email that can never be sent (R4-05)
        var delivery = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: false);
        await fixture.Probe.BasicNackAsync(delivery.DeliveryTag, multiple: false, requeue: false);

        var dead = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailDeadLetterQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), dead.BasicProperties.MessageId);
        Assert.Equal("rejected", RabbitMqFixture.Header(dead.BasicProperties, "x-first-death-reason"));
        Assert.Equal(ShopTopology.EmailQueue, RabbitMqFixture.Header(dead.BasicProperties, "x-first-death-queue"));
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailQueue));
    }

    [Fact]
    public async Task EmailQueueDeadLettersAMessageOnceItsDeliveryLimitIsUsedUp()
    {
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced);
        Assert.True((await _publisher.PublishAsync([message], default))[0].Confirmed);

        // Every delivery fails and is rejected with requeue, as the worker will while the mail server is down (R4-05).
        // A requeued message takes a moment to be ready again, so this counts until the message shows up in the DLQ
        List<string> failedSoFar = [];
        await RabbitMqFixture.WaitUntilAsync(async () =>
        {
            if (await fixture.Probe.BasicGetAsync(ShopTopology.EmailQueue, autoAck: false) is { } delivery)
            {
                failedSoFar.Add(DeliveryCount(delivery));
                Assert.True(failedSoFar.Count <= 20, "The delivery limit never took effect.");
                await fixture.Probe.BasicRejectAsync(delivery.DeliveryTag, requeue: true);
            }

            return await fixture.CountAsync(ShopTopology.EmailDeadLetterQueue) == 1;
        }, "the message to reach the DLQ");

        var dead = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailDeadLetterQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), dead.BasicProperties.MessageId);
        Assert.Equal("delivery_limit", RabbitMqFixture.Header(dead.BasicProperties, "x-first-death-reason"));
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailQueue));

        // x-delivery-count is absent on the first delivery. A limit of 4 dead-letters the fifth failure:
        // the first delivery plus four retries.
        Assert.Equal(["0", "1", "2", "3", "4"], failedSoFar);
    }

    [Fact]
    public async Task NackWithRequeueNeverCountsTowardsTheDeliveryLimit()
    {
        var message = RabbitMqFixture.Event(ShopTopology.RoutingKeys.OrderPlaced);
        Assert.True((await _publisher.PublishAsync([message], default))[0].Confirmed);

        // RabbitMQ 4.3+ treats basic.nack as "give it back", not as a failure, so a worker that nacks a broken
        // email would retry it forever. Twice the limit here, and the message is still in the email queue
        for (var i = 0; i < ShopTopology.EmailDeliveryLimit * 2; i++)
        {
            var delivery = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: false);
            Assert.Equal("0", DeliveryCount(delivery));
            await fixture.Probe.BasicNackAsync(delivery.DeliveryTag, multiple: false, requeue: true);
        }

        var still = await RabbitMqFixture.GetSoonAsync(fixture.Probe, ShopTopology.EmailQueue, autoAck: true);
        Assert.Equal(message.MessageId.ToString(), still.BasicProperties.MessageId);
        Assert.Equal(0u, await fixture.CountAsync(ShopTopology.EmailDeadLetterQueue));
    }

    // Absent on a first delivery
    private static string DeliveryCount(BasicGetResult delivery) =>
        delivery.BasicProperties.Headers?.ContainsKey("x-delivery-count") == true
            ? RabbitMqFixture.Header(delivery.BasicProperties, "x-delivery-count")
            : "0";
}
