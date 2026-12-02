using System.Diagnostics;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Routing;
using Shop.SharedKernel.Diagnostics;

namespace Shop.Api.Monitoring;

public sealed class RequestLoggingMiddleware(RequestDelegate next, ILogger<RequestLoggingMiddleware> logger)
{
    public async Task InvokeAsync(HttpContext context)
    {
        if (!context.Request.Path.StartsWithSegments("/api", StringComparison.OrdinalIgnoreCase))
        {
            await next(context);
            return;
        }
        var started = Stopwatch.GetTimestamp();
        if (HttpMethods.IsPost(context.Request.Method) &&
            context.Request.Path.Value?.TrimEnd('/').Equals("/api/v1/orders", StringComparison.OrdinalIgnoreCase) == true)
            logger.LogInformation(ShopLogEvents.OrderReceived, "Order request {Outcome}", "received");
        try { await next(context); }
        catch (OperationCanceledException) when (context.RequestAborted.IsCancellationRequested)
        {
            logger.LogInformation(ShopLogEvents.HttpRequestAborted, "HTTP {Method} {Outcome}", context.Request.Method, "aborted");
            throw;
        }
        catch (Exception exception)
        {
            logger.LogError(ShopLogEvents.RequestFailed, exception, "HTTP {Method} {Outcome}", context.Request.Method, "failure");
            throw;
        }
        // The exception handler can itself consume a client-cancellation exception and return a 499.
        if (context.RequestAborted.IsCancellationRequested)
        {
            logger.LogInformation(ShopLogEvents.HttpRequestAborted, "HTTP {Method} {Outcome}", context.Request.Method, "aborted");
            return;
        }
        var status = context.Response.StatusCode;
        var endpoint = context.GetEndpoint() ?? context.Features.Get<IExceptionHandlerFeature>()?.Endpoint;
        var route = (endpoint as RouteEndpoint)?.RoutePattern.RawText;
        logger.Log(status >= 500 ? LogLevel.Error : LogLevel.Information, ShopLogEvents.HttpRequestCompleted,
            "HTTP {Method} {Route} completed with {StatusCode} in {DurationMs} ms: {Outcome}",
            context.Request.Method, route, status, Stopwatch.GetElapsedTime(started).TotalMilliseconds,
            status >= 500 ? "failure" : status >= 400 ? "client_error" : "success");
    }
}
