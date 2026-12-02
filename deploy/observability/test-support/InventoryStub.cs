using Grpc.Core;
using Inventory.V1;

internal sealed record StubControl(int FailEvery);

internal sealed class InventoryStubState
{
    private readonly object _gate = new();
    private readonly Dictionary<Guid, bool> _outcomes = [];
    private int _failEvery, _unique, _attempts, _failures, _releases;

    public bool Fails(Guid order)
    {
        lock (_gate)
        {
            _attempts++;
            if (_outcomes.TryGetValue(order, out var failed)) return failed;
            if (_outcomes.Count >= 10000) throw new RpcException(new Status(StatusCode.ResourceExhausted, "Reset the demo stub"));
            _unique++;
            failed = _failEvery > 0 && _unique % _failEvery == 0;
            if (failed) _failures++;
            _outcomes.Add(order, failed);
            return failed;
        }
    }
    public void Release() { lock (_gate) _releases++; }
    public void Reset(int failEvery)
    {
        lock (_gate)
        {
            _outcomes.Clear();
            _failEvery = failEvery;
            _unique = _attempts = _failures = _releases = 0;
        }
    }
    public object Snapshot()
    {
        lock (_gate) return new { fail_every = _failEvery, unique_orders = _unique,
            rpc_attempts = _attempts, logical_failures = _failures, release_calls = _releases };
    }
}

internal sealed class InventoryStub(InventoryStubState state) : InventoryService.InventoryServiceBase
{
    public override Task<GetStockResponse> GetStock(GetStockRequest request, ServerCallContext context) =>
        Task.FromResult(new GetStockResponse { Available = 100000 });
    public override Task<ReserveResponse> Reserve(ReserveRequest request, ServerCallContext context)
    {
        if (!Guid.TryParse(request.OrderId, out var id) || id == Guid.Empty || request.Items.Count == 0 ||
            request.Items.Any(item => item.Quantity <= 0 || !Guid.TryParse(item.ProductId, out var product) || product == Guid.Empty))
            throw new RpcException(new Status(StatusCode.InvalidArgument, "Invalid demo reservation"));
        if (state.Fails(id)) throw new RpcException(new Status(StatusCode.Unavailable, "Controlled demo inventory failure"));
        return Task.FromResult(new ReserveResponse { Reserved = true });
    }
    public override Task<ReleaseResponse> Release(ReleaseRequest request, ServerCallContext context)
    {
        state.Release();
        return Task.FromResult(new ReleaseResponse());
    }
}
