using Shop.SharedKernel.Diagnostics;

namespace Shop.Api.Monitoring;

public sealed class CorrelationMiddleware(RequestDelegate next, ILogger<CorrelationMiddleware> logger)
{
    public async Task InvokeAsync(HttpContext context, CorrelationContext correlation)
    {
        var supplied = context.Request.Headers[CorrelationId.HeaderName];
        var id = supplied.Count == 1 && CorrelationId.TryNormalize(supplied[0], out var normalized)
            ? normalized : CorrelationId.Create();
        correlation.Initialize(id);
        context.Response.OnStarting(() =>
        {
            context.Response.Headers[CorrelationId.HeaderName] = id;
            return Task.CompletedTask;
        });
        using var scope = logger.BeginScope(new Dictionary<string, object?> { ["correlation_id"] = id });
        try { await next(context); }
        finally { correlation.Clear(); }
    }
}
