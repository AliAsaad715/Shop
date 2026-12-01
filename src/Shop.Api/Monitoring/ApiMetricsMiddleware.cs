using System.Diagnostics;

namespace Shop.Api.Monitoring;

internal sealed class ApiMetricsMiddleware(RequestDelegate next, ApiRequestMetrics metrics)
{
    public async Task InvokeAsync(HttpContext context)
    {
        // Segment matching counts /api and /api/... without counting /apiculture or operational/static routes.
        if (!context.Request.Path.StartsWithSegments("/api", StringComparison.OrdinalIgnoreCase))
        {
            await next(context);
            return;
        }

        var started = Stopwatch.GetTimestamp();

        await next(context);
        // The inner exception handler has already selected the response status. An escaped/aborted pipeline
        // is not a completed business request and must not be recorded as a successful response in a finally block.
        metrics.Record(context.Response.StatusCode, Stopwatch.GetElapsedTime(started).TotalSeconds);
    }
}
