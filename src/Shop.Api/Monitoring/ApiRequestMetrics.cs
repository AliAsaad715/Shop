using Prometheus;

namespace Shop.Api.Monitoring;

// Owned by one host, never the global registry: several hosts in a process must have independent counters too.
internal sealed class ApiRequestMetrics
{
    private static readonly string[] StatusClasses = ["1xx", "2xx", "3xx", "4xx", "5xx"];
    private readonly Counter _requests;
    private readonly Histogram _duration;

    public CollectorRegistry Registry { get; } = Metrics.NewCustomRegistry();

    public ApiRequestMetrics()
    {
        var factory = Metrics.WithCustomRegistry(Registry);
        _requests = factory.CreateCounter("shop_api_requests_total", "Completed API requests by final HTTP status class.",
            new CounterConfiguration { LabelNames = ["status_class"] });
        _duration = factory.CreateHistogram("shop_api_request_duration_seconds", "API request processing duration in seconds.",
            new HistogramConfiguration { Buckets = [.01, .05, .1, .25, .5, 1, 2.5, 5] });

        // A fresh, healthy replica must expose zero errors, without inventing a duration observation.
        foreach (var status in StatusClasses) _requests.WithLabels(status).Publish();
        _duration.Publish();
    }

    public void Record(int statusCode, double seconds)
    {
        var statusClass = statusCode / 100;
        if (statusClass is < 1 or > 5) return;
        _requests.WithLabels(StatusClasses[statusClass - 1]).Inc();
        _duration.Observe(seconds);
    }
}
