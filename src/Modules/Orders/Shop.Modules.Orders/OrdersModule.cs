using FluentValidation;
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Shop.Modules.Orders.Data;
using Shop.Modules.Orders.Outbox;
using Shop.Modules.Orders.Placement;
using Shop.Modules.Orders.Reading;
using Shop.Modules.Orders.Releases;
using Shop.Modules.Orders.StatusChanges;
using Shop.SharedKernel.Persistence;
using Shop.SharedKernel.Diagnostics;

namespace Shop.Modules.Orders;

public static class OrdersModule
{
    public static IServiceCollection AddOrdersModule(this IServiceCollection services)
    {
        services.AddModuleDbContext<OrdersDbContext>(OrdersDbContext.Schema);
        services.TryAddSingleton(TimeProvider.System);
        services.TryAddScoped<CorrelationContext>();

        // A release the warehouse can't take now is queued in pending_releases and retried in the background
        services.AddScoped<ReservationReleaser>();
        services.AddScoped<PendingReleaseProcessor>();
        services.AddOptions<PendingReleaseOptions>()
            .BindConfiguration(PendingReleaseOptions.Section)
            .Validate(options => options.PollInterval > TimeSpan.Zero, "Orders:PendingReleases:PollInterval must be more than 0.")
            .ValidateOnStart();
        services.AddHostedService<PendingReleaseWorker>();

        // The transactional outbox (task R4-02): order events are saved with the order, and the relay publishes them
        // through the host's IEventPublisher (AddShopMessaging)
        services.AddSingleton<OutboxSignal>();
        services.AddScoped<OutboxProcessor>();
        services.AddOptions<OutboxOptions>()
            .BindConfiguration(OutboxOptions.Section)
            .Validate(OutboxOptions.IsValid,
                "Orders:Outbox:PollInterval and Retention must be more than 0, and BatchSize between 1 and 500.")
            .ValidateOnStart();
        services.AddHostedService<OutboxRelay>();

        // One scan registers every validator in the module (placement, reading and status changes alike)
        services.AddValidatorsFromAssemblyContaining<CreateOrderRequestValidator>(includeInternalTypes: true);

        return services;
    }

    public static IEndpointRouteBuilder MapOrdersEndpoints(this IEndpointRouteBuilder endpoints)
    {
        CreateOrderEndpoint.Map(endpoints);
        OrderEndpoints.Map(endpoints);
        UpdateOrderStatusEndpoint.Map(endpoints);

        return endpoints;
    }
}
