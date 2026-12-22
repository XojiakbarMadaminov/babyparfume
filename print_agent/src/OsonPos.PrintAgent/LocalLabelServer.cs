using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("OsonPos.PrintAgent.Tests")]

namespace OsonPos.PrintAgent;

public sealed class LocalLabelServer : IDisposable
{
    public const int Port = 19463;
    private readonly TcpListener listener = new(IPAddress.Any, Port);
    private readonly SemaphoreSlim slots = new(6);
    private readonly X509Certificate2 certificate;
    private readonly string fingerprint;
    private readonly string settingsPath;
    private readonly LocalLabels labels;
    private readonly object settingsLock = new();
    private DateTimeOffset lastSave;

    public LocalLabelServer(AgentSettings settings, string token, AgentJournal journal, SemaphoreSlim printerLock)
    {
        string directory = Path.Combine(AgentStorage.Root, "lan", Guid.Parse(settings.AgentId).ToString());
        settingsPath = Path.Combine(directory, "profiles.dat");
        certificate = LoadCertificate(Path.Combine(directory, "certificate.dat"));
        fingerprint = certificate.GetCertHashString(HashAlgorithmName.SHA256).ToLowerInvariant();
        labels = new LocalLabels(settings.AgentId, settings.StoreId, token, fingerprint, journal, printerLock,
            (profile, pages) => new LabelRaster(profile, pages));
        if (File.Exists(settingsPath))
            labels.Settings = JsonSerializer.Deserialize<LocalSettings>(TokenProtection.Unprotect(File.ReadAllText(settingsPath)), AgentJson.Options);
        listener.Start(12);
    }

    internal static X509Certificate2 LoadCertificate(string path)
    {
        if (File.Exists(path))
        {
            var pfx = Convert.FromBase64String(TokenProtection.Unprotect(File.ReadAllText(path)));
            var cert = X509CertificateLoader.LoadPkcs12(pfx, null, X509KeyStorageFlags.UserKeySet);
            if (cert.NotAfter.ToUniversalTime() > DateTime.UtcNow.AddDays(1)) return cert;
            cert.Dispose();
        }
        using var key = RSA.Create(2048);
        var request = new CertificateRequest("CN=OsonPOS LAN", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        request.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension(new OidCollection { new("1.3.6.1.5.5.7.3.1") }, true));
        using var issued = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-5), DateTimeOffset.UtcNow.AddYears(2));
        var bytes = issued.Export(X509ContentType.Pkcs12);
        AgentJournal.AtomicWrite(path, TokenProtection.Protect(Convert.ToBase64String(bytes)));
        return X509CertificateLoader.LoadPkcs12(bytes, null, X509KeyStorageFlags.UserKeySet);
    }

    public static bool IsPrivate(IPAddress ip) => ip.GetAddressBytes() is
        [10, _, _, _] or [192, 168, _, _] or [172, >= 16 and <= 31, _, _];

    public object? Advertisement()
    {
        var addresses = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType != NetworkInterfaceType.Loopback)
            .SelectMany(n => n.GetIPProperties().UnicastAddresses).Select(a => a.Address)
            .Where(IsPrivate).Distinct().Take(8).Select(a => a.ToString()).ToArray();
        return addresses.Length == 0 ? null : new { addresses, fingerprint };
    }

    public void Update(JsonElement data, CancellationToken ct)
    {
        var current = data.Deserialize<LocalSettings>(AgentJson.Options);
        if (current?.Profiles == null || current.MaxLabels < 1) { Revoke(); return; }
        lock (settingsLock)
        {
            ct.ThrowIfCancellationRequested();
            var previous = labels.Settings;
            labels.Settings = current;
            if (previous?.MaxLabels == current.MaxLabels && lastSave > DateTimeOffset.UtcNow.AddMinutes(-2)
                && JsonSerializer.Serialize(previous.Profiles) == JsonSerializer.Serialize(current.Profiles)) return;
            AgentJournal.AtomicWrite(settingsPath, TokenProtection.Protect(JsonSerializer.Serialize(current, AgentJson.Options)));
            lastSave = DateTimeOffset.UtcNow;
        }
    }

    public void Revoke()
    {
        lock (settingsLock)
        {
            labels.Settings = null;
            if (File.Exists(settingsPath)) File.Delete(settingsPath);
        }
    }

    public async Task Listen(CancellationToken ct)
    {
        using var stop = ct.Register(listener.Stop);
        try
        {
            while (!ct.IsCancellationRequested)
            {
                var client = await listener.AcceptTcpClientAsync(ct);
                if (client.Client.RemoteEndPoint is not IPEndPoint remote || !IsPrivate(remote.Address) || !slots.Wait(0))
                {
                    client.Dispose();
                    continue;
                }
                _ = Serve(client, ct);
            }
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
    }

    private static async Task<byte[]> ReadFrame(Stream stream, int limit, CancellationToken ct)
    {
        byte[] header = new byte[4];
        await stream.ReadExactlyAsync(header, ct);
        int length = BinaryPrimitives.ReadInt32BigEndian(header);
        if (length < 1 || length > limit) throw new InvalidDataException();
        var body = new byte[length];
        await stream.ReadExactlyAsync(body, ct);
        return body;
    }

    private async Task Serve(TcpClient client, CancellationToken stop)
    {
        try
        {
            await Exchange(client, certificate, labels, stop);
        }
        catch (Exception error) when (error is IOException or SocketException or UnauthorizedAccessException or JsonException
            or FormatException or OperationCanceledException or InvalidDataException or System.Security.Authentication.AuthenticationException
            or ObjectDisposedException or CryptographicException)
        { }
        finally { client.Dispose(); slots.Release(); }
    }

    internal static async Task Exchange(TcpClient client, X509Certificate2 certificate, LocalLabels labels, CancellationToken stop)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
        timeout.CancelAfter(TimeSpan.FromSeconds(8));
        var ct = timeout.Token;
        using var stream = new SslStream(client.GetStream());
        await stream.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
        {
            ServerCertificate = certificate,
            EnabledSslProtocols = System.Security.Authentication.SslProtocols.Tls12 | System.Security.Authentication.SslProtocols.Tls13
        }, ct);
        var ticket = Encoding.ASCII.GetString(await ReadFrame(stream, 2048, ct));
        labels.Authorize(ticket);
        await stream.WriteAsync("OK\n"u8.ToArray(), ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(45));
        var request = JsonSerializer.Deserialize<LabelRequest>(await ReadFrame(stream, 8 * 1024 * 1024, ct), AgentJson.Options)
            ?? throw new InvalidDataException();
        timeout.CancelAfter(TimeSpan.FromMinutes(3));
        var result = await labels.Handle(ticket, request, ct);
        await stream.WriteAsync(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(result, AgentJson.Options) + "\n"), ct);
    }

    public void Dispose() { listener.Stop(); certificate.Dispose(); }
}
