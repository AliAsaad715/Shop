using Microsoft.Extensions.Logging;

namespace Shop.SharedKernel.Diagnostics;

/// <summary>Stable event names, independent of rendered messages and user input.</summary>
public static class ShopLogEvents
{
    public static readonly EventId HttpRequestCompleted = new(6001, nameof(HttpRequestCompleted));
    public static readonly EventId OrderReceived = new(6002, nameof(OrderReceived));
    public static readonly EventId HttpRequestAborted = new(6003, nameof(HttpRequestAborted));
    public static readonly EventId RequestFailed = new(6004, nameof(RequestFailed));
    public static readonly EventId DatabaseInitializationStarted = new(6010, nameof(DatabaseInitializationStarted));
    public static readonly EventId ModuleSeedingStarted = new(6011, nameof(ModuleSeedingStarted));
    public static readonly EventId DatabaseInitializationCompleted = new(6012, nameof(DatabaseInitializationCompleted));
    public static readonly EventId DatabaseInitializationFailed = new(6013, nameof(DatabaseInitializationFailed));
    public static readonly EventId ImageImportFailed = new(6014, nameof(ImageImportFailed));
    public static readonly EventId InvalidStartupArguments = new(6015, nameof(InvalidStartupArguments));
    public static readonly EventId ImageImportCompleted = new(6016, nameof(ImageImportCompleted));
    public static readonly EventId EmailCompleted = new(6020, nameof(EmailCompleted));
    public static readonly EventId EmailDuplicateIgnored = new(6021, nameof(EmailDuplicateIgnored));
    public static readonly EventId OutboxPublished = new(6022, nameof(OutboxPublished));
    public static readonly EventId OutboxPublishFailed = new(6023, nameof(OutboxPublishFailed));
    public static readonly EventId LoginRateLimitPartition = new(6030, nameof(LoginRateLimitPartition));
    public static readonly EventId WarehouseReleaseRetryFailed = new(6031, nameof(WarehouseReleaseRetryFailed));

    internal static string? NameFor(int id) => id switch
    {
        6001 => nameof(HttpRequestCompleted), 6002 => nameof(OrderReceived),
        6003 => nameof(HttpRequestAborted), 6004 => nameof(RequestFailed),
        6010 => nameof(DatabaseInitializationStarted), 6011 => nameof(ModuleSeedingStarted),
        6012 => nameof(DatabaseInitializationCompleted), 6013 => nameof(DatabaseInitializationFailed),
        6014 => nameof(ImageImportFailed), 6015 => nameof(InvalidStartupArguments),
        6016 => nameof(ImageImportCompleted),
        6020 => nameof(EmailCompleted), 6021 => nameof(EmailDuplicateIgnored),
        6022 => nameof(OutboxPublished),
        6023 => nameof(OutboxPublishFailed),
        6030 => nameof(LoginRateLimitPartition), 6031 => nameof(WarehouseReleaseRetryFailed),
        _ => null,
    };
}
