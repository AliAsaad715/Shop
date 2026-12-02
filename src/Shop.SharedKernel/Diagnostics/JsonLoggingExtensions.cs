using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Serilog;
using Serilog.Extensions.Logging;

namespace Shop.SharedKernel.Diagnostics;

public static class JsonLoggingExtensions
{
    public static ILoggingBuilder AddShopJsonLogging(this ILoggingBuilder logging, string service, string? instance = null)
    {
        var formatter = new ShopJsonLogFormatter(service, instance ?? Environment.MachineName);
        logging.ClearProviders();
        // Register a provider, not a replacement ILoggerFactory or global Log.Logger. Existing MEL filters and
        // WebApplicationFactory.ConfigureLogging(ClearProviders) keep their normal behavior.
        logging.Services.AddSingleton<ILoggerProvider>(_ => new SerilogLoggerProvider(new LoggerConfiguration()
            .MinimumLevel.Verbose().Enrich.FromLogContext().WriteTo.Console(formatter).CreateLogger(), dispose: true));
        return logging;
    }
}
