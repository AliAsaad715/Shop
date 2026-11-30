using Prometheus;

namespace Shop.Api.Monitoring;

public static class ApiMetricsExtensions
{
    public static IServiceCollection AddApiMetrics(this IServiceCollection services)
    {
        services.AddSingleton<ApiRequestMetrics>();
        return services;
    }

    public static IApplicationBuilder UseApiMetrics(this IApplicationBuilder app) =>
        app.UseMiddleware<ApiMetricsMiddleware>();

    public static IEndpointConventionBuilder MapApiMetrics(this IEndpointRouteBuilder endpoints)
    {
        var metrics = endpoints.ServiceProvider.GetRequiredService<ApiRequestMetrics>();
        // Private scrape target; Nginx blocks this route at the public edge. It does not use customer JWTs.
        return endpoints.MapMetrics(options => options.Registry = metrics.Registry)
            .AllowAnonymous().ExcludeFromDescription();
    }
}
