using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace OsonPos.PrintAgent;

public sealed record LabelPermit(string AgentId, string StoreId, long UserId, long DeviceId, string DocumentType, string Fingerprint, long Expires);
public sealed record LabelPage(int Copies, byte[] Pixels);
public sealed record LabelRequest(Guid Id, Guid ProfileId, int Version, long RequestedAt, LabelPage[]? Pages);
public sealed record LabelResult(Guid Id, string Status, string? Message = null, int? WindowsJobId = null);
public sealed record LocalSettings(DateTimeOffset ServerTime, int MaxLabels, PrintProfile[] Profiles);

public sealed class LocalLabels(string agentId, string storeId, string token, string fingerprint,
    AgentJournal journal, SemaphoreSlim printerLock, Func<PrintProfile, LabelPage[], IPreparedPrint> prepare)
{
    private readonly byte[] key = HMACSHA256.HashData(
        Encoding.ASCII.GetBytes(Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(token)))),
        Encoding.ASCII.GetBytes("osonpos-labels-v1:" + agentId));
    private volatile LocalSettings? currentSettings;
    public LocalSettings? Settings { get => currentSettings; set => currentSettings = value; }

    public LabelPermit Authorize(string ticket)
    {
        var parts = ticket.Split('.');
        if (parts.Length != 2 || !CryptographicOperations.FixedTimeEquals(
            HMACSHA256.HashData(key, Encoding.ASCII.GetBytes(parts[0])), Convert.FromBase64String(parts[1])))
            throw new UnauthorizedAccessException();
        var permit = JsonSerializer.Deserialize<LabelPermit>(Convert.FromBase64String(parts[0]), AgentJson.Options)
            ?? throw new UnauthorizedAccessException();
        var now = DateTimeOffset.UtcNow;
        if (permit.AgentId != agentId || permit.StoreId != storeId || permit.DocumentType != "barcode"
            || permit.Fingerprint != fingerprint || permit.DeviceId <= 0 || permit.UserId <= 0
            || permit.Expires <= now.ToUnixTimeSeconds() || permit.Expires > now.AddHours(10).AddMinutes(1).ToUnixTimeSeconds()
            || Settings is not { } settings || settings.ServerTime < now.AddHours(-10) || settings.ServerTime > now.AddMinutes(1))
            throw new UnauthorizedAccessException();
        return permit;
    }

    public async Task<LabelResult> Handle(string ticket, LabelRequest request, CancellationToken ct)
    {
        if (request.Id == Guid.Empty) throw new InvalidDataException();
        await printerLock.WaitAsync(ct);
        try
        {
            var permit = Authorize(ticket);
            string owner = $"{permit.UserId}:{permit.DeviceId}";
            var previous = journal.ReadAll().FirstOrDefault(e => e.Job.Id == request.Id.ToString());
            if (previous != null)
            {
                if (previous.LocalOwner != owner) throw new UnauthorizedAccessException();
                return new(request.Id, previous.Stage == "submission_started" ? "unknown" : previous.Stage,
                    previous.LocalMessage, previous.WindowsJobId);
            }
            if (request.Pages is null) return new(request.Id, "unknown");
            var settings = Settings ?? throw new UnauthorizedAccessException();
            var profile = settings.Profiles.FirstOrDefault(p => p.Id == request.ProfileId && p.Version == request.Version
                && p.Selectable && p.DocumentType == "barcode" && p.LoadedMedia == "barcode");
            if (profile == null || profile.HeightMm is not > 0 || profile.WidthMm <= 0)
                return new(request.Id, "rejected", "Printer, qog‘oz yoki profil o‘zgargan. Sozlamalarni yangilang.");
            long age = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - request.RequestedAt;
            if (age < -60 || age >= 600) return new(request.Id, "rejected", "Topshiriq vaqti eskirgan. Qurilma vaqtini tekshiring.");
            int width = LabelRaster.Dots(profile.WidthMm);
            int height = LabelRaster.Dots(profile.HeightMm.Value);
            if (request.Pages.Length is < 1 or > 100 || width > 2400 || height > 2400 ||
                request.Pages.Any(p => p == null || p.Copies < 1 || p.Copies > profile.MaxCopies ||
                    p.Pixels?.Length != (width + 7) / 8 * height) ||
                request.Pages.Sum(p => (long)p.Copies) > Math.Min(1000, settings.MaxLabels))
                return new(request.Id, "rejected", "Yorliqlar soni yoki o‘lchami yaroqsiz.");
            var entry = new JournalEntry
            {
                Job = new AgentJob { Id = request.Id.ToString(), Profile = profile, Copies = request.Pages.Sum(p => p.Copies) },
                LocalOwner = owner,
                Stage = "submission_started"
            };
            bool started = false;
            try
            {
                using var prepared = prepare(profile, request.Pages);
                ct.ThrowIfCancellationRequested();
                if (Settings?.Profiles.Any(p => p.Id == profile.Id && p.Version == profile.Version &&
                    p.Selectable && p.LoadedMedia == "barcode" && p.LocalKey == profile.LocalKey) != true)
                    return new(request.Id, "rejected", "Printer sozlamalari o‘zgardi. Sozlamalarni yangilang.");
                journal.Save(entry);
                started = true;
                entry.WindowsJobId = prepared.Submit("OsonPOS labels " + request.Id, 1,
                    id => { entry.WindowsJobId = id; journal.Save(entry); }, ct.ThrowIfCancellationRequested);
                entry.Stage = "spooled";
            }
            catch (Exception error)
            {
                entry.Stage = started ? "unknown" : "failed_before_submission";
                entry.LocalMessage = started ? "Printer navbatini tekshiring."
                    : error.Message.StartsWith("paper_size_unsupported:") ? error.Message["paper_size_unsupported:".Length..].Trim()
                    : error.Message == "printer_not_found" ? "Tanlangan printer topilmadi. Admin printerni qayta biriktirsin."
                    : "Printer, drayver va yorliq o‘lchamini tekshiring.";
            }
            journal.Save(entry);
            return new(request.Id, entry.Stage, entry.LocalMessage, entry.WindowsJobId);
        }
        finally { printerLock.Release(); }
    }
}

public sealed class LabelRaster : IPreparedPrint
{
    private readonly PrintDevice device;
    private readonly LabelPage[] pages;
    private readonly int width;
    private readonly int height;

    public static int Dots(double mm) => (int)Math.Round(mm * 8, MidpointRounding.AwayFromZero);

    public LabelRaster(PrintProfile profile, LabelPage[] pages)
    {
        WindowsPrinters.Validate(profile);
        this.pages = pages;
        width = Dots(profile.WidthMm);
        height = Dots(profile.HeightMm!.Value);
        device = new PrintDevice(profile.PrinterName, profile.WidthMm, profile.HeightMm.Value);
    }

    public static Bitmap Decode(int width, int height, byte[] pixels)
    {
        var bitmap = new Bitmap(width, height, PixelFormat.Format1bppIndexed);
        var palette = bitmap.Palette;
        palette.Entries[0] = Color.White;
        palette.Entries[1] = Color.Black;
        bitmap.Palette = palette;
        var bits = bitmap.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.WriteOnly, bitmap.PixelFormat);
        try
        {
            int row = (width + 7) / 8;
            for (int y = 0; y < height; y++) Marshal.Copy(pixels, row * y, bits.Scan0 + y * bits.Stride, row);
        }
        finally { bitmap.UnlockBits(bits); }
        return bitmap;
    }

    public int Submit(string title, int copies, Action<int> onJobCreated, Action beforePage)
    {
        beforePage();
        int spool = device.Start(title);
        try
        {
            onJobCreated(spool);
            foreach (var page in pages)
            {
                using var bitmap = Decode(width, height, page.Pixels);
                for (int i = 0; i < page.Copies; i++)
                {
                    beforePage();
                    device.Page(bitmap);
                }
            }
            device.End();
            return spool;
        }
        catch { device.Abort(); throw; }
    }
    public void Dispose() => device.Dispose();
}
