using System.Net;
using System.Net.Sockets;
using System.Text;
using AbsCli.Api;
using AbsCli.Configuration;
using Xunit;

namespace AbsCli.Tests.Api;

[Collection("NLog")]
public class RetryAfterRefreshTests : IDisposable
{
    private readonly HttpListener _listener = new();
    private readonly string _server;
    private readonly string _tempDir;

    public RetryAfterRefreshTests()
    {
        var probe = new TcpListener(IPAddress.Loopback, 0);
        probe.Start();
        _server = $"http://127.0.0.1:{((IPEndPoint)probe.LocalEndpoint).Port}/";
        probe.Stop();
        _listener.Prefixes.Add(_server);
        _listener.Start();
        _tempDir = Path.Combine(Path.GetTempPath(), $"abs-cli-retry-{Guid.NewGuid()}");
        Directory.CreateDirectory(_tempDir);
    }

    private record Seen(string Method, string Path, string Body, string? Auth);

    private async Task<List<Seen>> ServeAsync(params (int Status, string Body)[] responses)
    {
        var seen = new List<Seen>();
        foreach (var (status, body) in responses)
        {
            var context = await _listener.GetContextAsync();
            using (var reader = new StreamReader(context.Request.InputStream))
                seen.Add(new Seen(context.Request.HttpMethod, context.Request.Url!.AbsolutePath,
                    await reader.ReadToEndAsync(), context.Request.Headers["Authorization"]));
            var bytes = Encoding.UTF8.GetBytes(body);
            context.Response.StatusCode = status;
            context.Response.ContentType = "application/json";
            context.Response.ContentLength64 = bytes.Length;
            await context.Response.OutputStream.WriteAsync(bytes);
            context.Response.Close();
        }
        return seen;
    }

    // Issue #89: the retry used to drop the body and hand the caller the 401's response.
    [Fact]
    public async Task PatchAfter401_ResendsTheBodyAndReturnsTheRetryResponse()
    {
        var manager = new ConfigManager(Path.Combine(_tempDir, "config.json"));
        manager.Save(new AppConfig
        {
            Server = _server,
            AccessToken = "old-access",
            RefreshToken = "old-refresh",
            LastVersionCheck = DateTimeOffset.UtcNow.AddHours(-1)
        });
        var client = new AbsApiClient(manager.Resolve(envLookup: _ => null), manager);

        var serving = ServeAsync(
            (401, "Unauthorized"),
            (200, """{"user":{"id":"u1","username":"tester","accessToken":"new-access","refreshToken":"new-refresh"}}"""),
            (200, """{"id":"item-1"}"""));
        var result = await client.PatchAsync("api/items/item-1/media", """{"title":"Renamed"}""");
        var seen = await serving;

        Assert.Equal("""{"id":"item-1"}""", result);
        Assert.Equal("/auth/refresh", seen[1].Path);
        Assert.Equal("PATCH", seen[2].Method);
        Assert.Equal(seen[0].Path, seen[2].Path);
        Assert.Equal("""{"title":"Renamed"}""", seen[0].Body);
        Assert.Equal(seen[0].Body, seen[2].Body);
        Assert.Equal("Bearer new-access", seen[2].Auth);
    }

    public void Dispose()
    {
        _listener.Close();
        if (Directory.Exists(_tempDir))
            Directory.Delete(_tempDir, recursive: true);
    }
}
