using System.Net.Sockets;
using System.Text;
using Docker.DotNet;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Configurations;
using Npgsql;
using Testcontainers.PostgreSql;
using Testcontainers.Redis;

// Run only against the explicitly selected DockAir gateway; never select an ambient Docker context.
var endpoint = Environment.GetEnvironmentVariable("DOCKER_HOST");
Require(endpoint is not null && endpoint.StartsWith("unix://", StringComparison.Ordinal), "Set DOCKER_HOST to a DockAir Unix socket");
using var deadline = new CancellationTokenSource(TimeSpan.FromMinutes(12));
var ct = deadline.Token;
using var docker = new DockerClientBuilder().WithEndpoint(new Uri(endpoint!)).Build();
var info = await docker.System.GetSystemInfoAsync(ct);
Require(info.Driver == "apple-container" && info.OperatingSystem == "DockAir on macOS", "The selected runtime is not DockAir");

await Run("generic lifecycle", Generic);
await Run("network aliases", NetworkAliases);
await Run("one-shot exit", OneShot);
await Run("PostgreSQL module", Postgres);
await Run("Redis module", Redis);
await Run("Ryuk-owned resources", Reaper);
Console.WriteLine("PASS: 6 .NET scenarios");

async Task Run(string name, Func<Task> test)
{
    await test();
    Console.WriteLine($"PASS: {name}");
}

async Task Generic()
{
    await using var container = new ContainerBuilder("nginx:1.27-alpine")
        .WithEnvironment("PROOF", "env-ok")
        .WithLabel("tc.proof", "label-ok")
        .WithCreateParameterModifier(p =>
        {
            p.HostConfig ??= new Docker.DotNet.Models.HostConfig();
            p.HostConfig.Memory = 256 * 1024 * 1024;
            p.HostConfig.NanoCPUs = 1_000_000_000;
        })
        .WithPortBinding(80, true)
        .WithResourceMapping(Encoding.UTF8.GetBytes("pre-start-ok"), FilePath.Of("/usr/share/nginx/html/proof.txt"))
        .WithWaitStrategy(Wait.ForUnixContainer()
            .UntilInternalTcpPortIsAvailable(80)
            .UntilHttpRequestIsSucceeded(r => r.ForPort(80).ForPath("/proof.txt"))
            .UntilMessageIsLogged("start worker processes"))
        .Build();
    await container.StartAsync(ct);
    using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
    async Task CheckHttp() => Require(await http.GetStringAsync(new UriBuilder("http", container.Hostname,
        container.GetMappedPublicPort(80), "/proof.txt").Uri, ct) == "pre-start-ok", "HTTP body");
    await CheckHttp();
    var inspect = await docker.Containers.InspectContainerAsync(container.Id, ct);
    Require(inspect.Config?.Labels?["tc.proof"] == "label-ok" && inspect.State?.Running == true, "inspect label/state");
    Require(inspect.HostConfig?.Memory == 256 * 1024 * 1024 && inspect.HostConfig.NanoCPUs == 1_000_000_000, "resource limits");
    var exec = await container.ExecAsync(["sh", "-c", "printf '%s' \"$PROOF\"; printf err >&2; exit 3"], ct);
    Require(exec.ExitCode == 3 && exec.Stdout == "env-ok" && exec.Stderr == "err", "exec streams and exit code");
    await container.CopyAsync(Encoding.UTF8.GetBytes("post-start-ok"), "/tmp/after.txt", fileMode: Unix.FileMode600, ct: ct);
    Require(Encoding.UTF8.GetString(await container.ReadFileAsync("/tmp/after.txt", ct)) == "post-start-ok", "file round trip");
    var mode = await container.ExecAsync(["stat", "-c", "%a", "/tmp/after.txt"], ct);
    Require(mode.ExitCode == 0 && mode.Stdout.Trim() == "600", "copied file mode");
    var logs = await container.GetLogsAsync(timestampsEnabled: false, ct: ct);
    Require((logs.Stdout + logs.Stderr).Contains("start worker processes", StringComparison.Ordinal), "logs");
    await container.StopAsync(ct);
    await container.StartAsync(ct);
    await CheckHttp(); // Resolve the host port again after restart.
}

async Task NetworkAliases()
{
    await using var network = new NetworkBuilder().Build();
    await network.CreateAsync(ct);
    await using var server = new ContainerBuilder("nginx:1.27-alpine")
        .WithNetwork(network).WithNetworkAliases("web")
        .WithWaitStrategy(Wait.ForUnixContainer().UntilMessageIsLogged("start worker processes"))
        .Build();
    await server.StartAsync(ct);
    await using var client = new ContainerBuilder("alpine:3.22")
        .WithNetwork(network).WithCommand("sleep", "300").Build();
    await client.StartAsync(ct);
    var result = await client.ExecAsync(["wget", "-qO-", "http://web"], ct);
    Require(result.ExitCode == 0 && result.Stdout.Contains("Welcome to nginx!", StringComparison.Ordinal), "network alias lookup");
}

async Task OneShot()
{
    await using var container = new ContainerBuilder("alpine:3.22")
        .WithCommand("sh", "-c", "echo one-shot-out; echo one-shot-err >&2; exit 7")
        .WithWaitStrategy(Wait.ForUnixContainer().UntilMessageIsLogged("one-shot-out", o => o.WithMode(WaitStrategyMode.OneShot)))
        .Build();
    await container.StartAsync(ct);
    Require(await container.GetExitCodeAsync(ct) == 7, "one-shot exit code");
    var logs = await container.GetLogsAsync(timestampsEnabled: false, ct: ct);
    Require((logs.Stdout + logs.Stderr).Contains("one-shot-out", StringComparison.Ordinal)
        && (logs.Stdout + logs.Stderr).Contains("one-shot-err", StringComparison.Ordinal), "one-shot logs");
}

async Task Postgres()
{
    await using var container = new PostgreSqlBuilder("postgres:17-alpine")
        .WithDatabase("proof").WithUsername("proof").WithPassword("test-only-password")
        .Build();
    await container.StartAsync(ct);
    await using var connection = new NpgsqlConnection(container.GetConnectionString());
    await connection.OpenAsync(ct);
    await using var command = new NpgsqlCommand("SELECT 42", connection);
    Require((int)(await command.ExecuteScalarAsync(ct))! == 42, "PostgreSQL host query");
}

async Task Redis()
{
    await using var container = new RedisBuilder("redis:7.4-alpine").Build();
    await container.StartAsync(ct);
    using var client = new TcpClient();
    await client.ConnectAsync(container.Hostname, container.GetMappedPublicPort(6379), ct);
    var stream = client.GetStream();
    await stream.WriteAsync(Encoding.ASCII.GetBytes("*1\r\n$4\r\nPING\r\n"), ct);
    using var reader = new StreamReader(stream, Encoding.ASCII);
    Require(await reader.ReadLineAsync(ct) == "+PONG", "Redis host PING");
}

async Task Reaper()
{
    // Deliberately do not dispose these resources. The Swift harness verifies removal after
    // this process exits and Ryuk's default reconnection timeout elapses, including Ryuk itself.
    var network = new NetworkBuilder().Build();
    await network.CreateAsync(ct);
    var volume = new VolumeBuilder().Build();
    await volume.CreateAsync(ct);
    var container = new ContainerBuilder("alpine:3.22").WithNetwork(network)
        .WithVolumeMount(volume, "/proof").WithCommand("sleep", "300").Build();
    await container.StartAsync(ct);
    Require((await container.ExecAsync(["sh", "-c", "echo reaper-ok >/proof/data; cat /proof/data"], ct)).Stdout.Trim() == "reaper-ok", "reaper workload");
    Console.WriteLine($"RYUK-OWNED: {container.Id} {network.Name} {volume.Name}");
}

static void Require(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}
