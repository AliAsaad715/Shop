using System.Diagnostics.CodeAnalysis;

namespace Shop.SharedKernel.Diagnostics;

public static class CorrelationId
{
    public const string HeaderName = "X-Correlation-ID";

    public static bool TryNormalize(string? value, [NotNullWhen(true)] out string? normalized)
    {
        normalized = null;
        if (value is not { Length: 32 } || !value.All(char.IsAsciiHexDigit)
            || value.All(character => character == '0')) return false;
        normalized = value.ToLowerInvariant();
        return true;
    }

    public static string Create() => Guid.NewGuid().ToString("N");
}

/// <summary>One DI scope's correlation ID. Background scopes start without an HTTP identity.</summary>
public sealed class CorrelationContext
{
    public string? Id { get; private set; }

    public void Initialize(string id)
    {
        if (!CorrelationId.TryNormalize(id, out var normalized))
            throw new ArgumentException("A nonzero 32-character hexadecimal ID is required.", nameof(id));
        Id = normalized;
    }

    public void Clear() => Id = null;
}
