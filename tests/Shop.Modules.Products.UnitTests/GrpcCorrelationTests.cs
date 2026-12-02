using Grpc.Core;
using Inventory.V1;
using Microsoft.Extensions.DependencyInjection;
using Shop.Modules.Products.Contracts;
using Shop.SharedKernel.Diagnostics;
using Xunit;

namespace Shop.Modules.Products.UnitTests;

public sealed class GrpcCorrelationTests
{
    private const string CallerId = "BA872BED4E2A4FE7A2FC0684B40F7CDB";

    [Fact]
    public async Task AllInventoryMethodsSendOneNormalizedCallerId()
    {
        await using var testbed = await InventoryTestbed.StartAsync();
        testbed.Correlation.Initialize(CallerId);
        await testbed.Inventory.GetAvailableAsync(Guid.NewGuid(), CancellationToken.None);
        await testbed.Inventory.ReserveAsync(Guid.NewGuid(), [new StockLine(Guid.NewGuid(), 1)], CancellationToken.None);
        await testbed.Inventory.ReleaseAsync(Guid.NewGuid(), CancellationToken.None);

        Assert.Equal(3, testbed.Warehouse.Calls.Count);
        Assert.All(testbed.Warehouse.Calls, call => Assert.Equal(CallerId.ToLowerInvariant(), Assert.Single(call.CorrelationIds)));
    }

    [Fact]
    public async Task RetriesKeepTheSameIdWithoutAddingAnotherHeader()
    {
        await using var testbed = await InventoryTestbed.StartAsync(new Dictionary<string, string?>
        {
            ["Inventory:ReserveTimeout"] = "00:00:05",
        });
        testbed.Correlation.Initialize(CallerId);
        var attempts = 0;
        testbed.Warehouse.OnReserve = (_, _) => Interlocked.Increment(ref attempts) < 3
            ? throw new RpcException(new Status(StatusCode.Unavailable, "Controlled failure"))
            : Task.FromResult(new ReserveResponse { Reserved = true });

        Assert.True((await testbed.Inventory.ReserveAsync(Guid.NewGuid(), [new StockLine(Guid.NewGuid(), 1)], CancellationToken.None)).Success);
        Assert.Equal(3, testbed.Warehouse.Calls.Count);
        Assert.All(testbed.Warehouse.Calls, call => Assert.Equal(CallerId.ToLowerInvariant(), Assert.Single(call.CorrelationIds)));
    }

    [Fact]
    public async Task OverlappingScopesAndLaterBackgroundCallsNeverShareAnId()
    {
        await using var testbed = await InventoryTestbed.StartAsync(new Dictionary<string, string?>
        {
            ["Inventory:ReserveTimeout"] = "00:00:05",
        });
        var arrivals = 0;
        var allArrived = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        testbed.Warehouse.OnReserve = async (_, context) =>
        {
            if (Interlocked.Increment(ref arrivals) == 20) allArrived.SetResult();
            await allArrived.Task.WaitAsync(context.CancellationToken);
            return new ReserveResponse { Reserved = true };
        };

        var requests = Enumerable.Range(1, 20).Select(index => (Order: Guid.NewGuid(), Id: index.ToString("x32"))).ToArray();
        await Task.WhenAll(requests.Select(async request =>
        {
            await using var scope = testbed.CreateScope();
            scope.ServiceProvider.GetRequiredService<CorrelationContext>().Initialize(request.Id);
            await scope.ServiceProvider.GetRequiredService<IInventoryService>().ReserveAsync(
                request.Order, [new StockLine(Guid.NewGuid(), 1)], CancellationToken.None);
        }));
        foreach (var request in requests)
        {
            var call = Assert.Single(testbed.Warehouse.Calls, call => ((ReserveRequest)call.Request).OrderId == request.Order.ToString());
            Assert.Equal(request.Id, Assert.Single(call.CorrelationIds));
        }

        await testbed.Inventory.ReleaseAsync(Guid.NewGuid(), CancellationToken.None);
        Assert.Empty(Assert.Single(testbed.Warehouse.CallsTo("Release")).CorrelationIds);
        testbed.Correlation.Initialize(CallerId);
        await testbed.Inventory.GetAvailableAsync(Guid.NewGuid(), CancellationToken.None);
        testbed.Correlation.Clear();
        await testbed.Inventory.GetAvailableAsync(Guid.NewGuid(), CancellationToken.None);
        var reads = testbed.Warehouse.CallsTo("GetStock");
        Assert.Equal(CallerId.ToLowerInvariant(), Assert.Single(reads[0].CorrelationIds));
        Assert.Empty(reads[1].CorrelationIds);
    }
}
