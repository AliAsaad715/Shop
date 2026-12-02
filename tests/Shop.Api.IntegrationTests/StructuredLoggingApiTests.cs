using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Logging;
using Shop.Modules.Products.Contracts;
using Shop.SharedKernel.Auth;
using Shop.SharedKernel.Diagnostics;
using Xunit;

namespace Shop.Api.IntegrationTests;

[Collection(R409Collection.Name)]
public sealed class StructuredLoggingApiTests(R409ApiFixture fixture)
{
    [Fact]
    public async Task R609RealProgramKeepsUsefulEventsAndExcludesDistinctSecretsOnSuccessValidationAuthenticationAndExceptions()
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(120));
        var password = "R609-Password-" + Guid.NewGuid().ToString("N");
        var token = "R609-Token-" + Guid.NewGuid().ToString("N");
        var cookie = "R609-Cookie-" + Guid.NewGuid().ToString("N");
        var connectionString = "Host=private.invalid;Password=" + password;
        for (var index = 1; index <= 3; index++)
        {
            var name = $"api{index}";
            var logs = new JsonLogCapture("api", name);
            await using var parent = await fixture.CreateApiAsync(timeout.Token);
            var inventory = new FailingInventory(connectionString + " " + token + " " + cookie);
            var issuedTokens = new List<string>();
            var factory = parent.WithWebHostBuilder(builder =>
            {
                builder.UseSetting("INSTANCE_NAME", name);
                builder.ConfigureLogging(logging => logging.ClearProviders().AddProvider(logs.Provider()));
                builder.ConfigureTestServices(services =>
                {
                    services.RemoveAll<IInventoryService>();
                    services.AddSingleton<IInventoryService>(inventory);
                });
            });
            using var client = factory.CreateClient(new WebApplicationFactoryClientOptions { BaseAddress = R409ApiFactory.BaseAddress });
            var successId = Guid.NewGuid().ToString("N");
            using (var response = await SendOrderAsync(successId, authenticated: true))
            {
                Assert.Equal(HttpStatusCode.Created, response.StatusCode);
                Assert.Equal(successId, Assert.Single(response.Headers.GetValues(CorrelationId.HeaderName)));
                Assert.Equal(name, Assert.Single(response.Headers.GetValues("X-Instance")));
            }
            using (var response = await SendOrderAsync(Guid.NewGuid().ToString("N"), authenticated: false))
                Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
            using (var request = new HttpRequestMessage(HttpMethod.Post, $"/api/v1/auth/register?token={token}")
            {
                Content = JsonContent.Create(new { email = "invalid", password }),
            })
            {
                request.Headers.Add("Cookie", $"session={cookie}");
                request.Headers.Add("X-Unknown-Secret", token);
                using var response = await client.SendAsync(request, timeout.Token);
                Assert.Equal(HttpStatusCode.UnprocessableEntity, response.StatusCode);
                Assert.True(CorrelationId.TryNormalize(Assert.Single(response.Headers.GetValues(CorrelationId.HeaderName)), out _));
            }
            inventory.Fail = true;
            var failedId = Guid.NewGuid().ToString("N");
            using (var response = await SendOrderAsync(failedId, authenticated: true))
            {
                Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
                Assert.Equal(failedId, Assert.Single(response.Headers.GetValues(CorrelationId.HeaderName)));
                var problem = await response.Content.ReadFromJsonAsync<JsonElement>(timeout.Token);
                Assert.Equal("common.internal_error", problem.GetProperty("code").GetString());
                Assert.True(problem.TryGetProperty("traceId", out _));
            }
            using var health = await client.GetAsync("/health", timeout.Token);
            using var scrape = await client.GetAsync("/metrics", timeout.Token);
            var completed = logs.Events.Where(entry => entry.GetProperty("event").GetString() == "HttpRequestCompleted").ToArray();
            Assert.Equal(4, completed.Length);
            Assert.Equal(new[] { 201, 401, 422, 500 }, completed.Select(entry => entry.GetProperty("status_code").GetInt32()));
            Assert.Equal(3, logs.Events.Count(entry => entry.GetProperty("event").GetString() == "OrderReceived"));
            Assert.All(completed, entry => Assert.Equal(name, entry.GetProperty("instance").GetString()));
            Assert.Equal(successId, completed[0].GetProperty("correlation_id").GetString());
            Assert.Equal(failedId, completed[3].GetProperty("correlation_id").GetString());
            var raw = string.Join('\n', logs.Lines);
            foreach (var secret in new[] { password, token, cookie, connectionString }.Concat(issuedTokens))
                Assert.DoesNotContain(secret, raw);
            Assert.Contains(logs.Events, entry => entry.TryGetProperty("exception_type", out var type)
                && type.GetString() == typeof(InvalidOperationException).FullName);
            Assert.Contains(logs.Events, entry => entry.GetProperty("event").GetString() == "RequestFailed"
                && entry.GetProperty("correlation_id").GetString() == failedId);

            async Task<HttpResponseMessage> SendOrderAsync(string id, bool authenticated)
            {
                using var request = new HttpRequestMessage(HttpMethod.Post, $"/api/v1/orders?token={token}")
                {
                    Content = JsonContent.Create(new { lines = new[] { new { productId = R409ApiFactory.R409Catalog.Book.Id, quantity = 1 } }, password, token }),
                };
                request.Headers.Add(CorrelationId.HeaderName, id.ToUpperInvariant());
                request.Headers.Add("Cookie", $"session={cookie}");
                if (authenticated)
                {
                    var jwt = parent.Token(Guid.NewGuid(), Roles.Customer);
                    issuedTokens.Add(jwt);
                    request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", jwt);
                }
                else request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return await client.SendAsync(request, timeout.Token);
            }
        }
    }

    private sealed class FailingInventory(string exceptionMessage) : IInventoryService
    {
        internal bool Fail { get; set; }
        public Task<int> GetAvailableAsync(Guid productId, CancellationToken ct) => Task.FromResult(100);
        public Task ReleaseAsync(Guid orderId, CancellationToken ct) => Task.CompletedTask;
        public Task<ReserveResult> ReserveAsync(Guid orderId, IReadOnlyList<StockLine> lines, CancellationToken ct) =>
            Fail ? throw new InvalidOperationException(exceptionMessage) : Task.FromResult(new ReserveResult(success: true));
    }
}
