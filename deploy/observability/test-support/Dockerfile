FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY Directory.Build.props Directory.Packages.props global.json ./
COPY contracts/ contracts/
COPY deploy/observability/test-support/ deploy/observability/test-support/
RUN dotnet publish deploy/observability/test-support/Shop.Observability.TestSupport.csproj -c Release -o /app/publish -p:UseAppHost=false

FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app
RUN mkdir -p /data && chown $APP_UID:$APP_UID /data
COPY --from=build /app/publish .
USER $APP_UID
EXPOSE 8080 50051
ENTRYPOINT ["dotnet", "Shop.Observability.TestSupport.dll"]
