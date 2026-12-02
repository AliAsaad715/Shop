namespace Shop.Messaging;

/// <summary>Wire metadata, independent of the business payload and the deduplication message ID.</summary>
public readonly record struct MessageCorrelation(string Id, string Origin)
{
    public const string OriginHeader = "x-correlation-origin";

    public static bool IsOrigin(string? origin) => origin is "request" or "background" or "legacy_outbox" or "legacy_message" or "generated";

    public static MessageCorrelation Resolve(string? value, Guid? messageId, string? origin = null)
    {
        if (value is { Length: 32 } && value.All(char.IsAsciiHexDigit) && value.Any(character => character != '0'))
            return new(value.ToLowerInvariant(), IsOrigin(origin) ? origin! : "request");
        // A legacy delivery must keep its identity on redelivery, DLQ replay and process restart.
        return messageId is { } id && id != Guid.Empty
            ? new(id.ToString("N"), "legacy_message")
            : new(Guid.NewGuid().ToString("N"), "generated");
    }
}
