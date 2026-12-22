using OsonPos.PrintAgent;
using System.Security.Cryptography;
using System.Text;
using System.Drawing.Printing;
using System.Text.Json;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;

int passed = 0;
bool submittedDemo = false;
void Assert(bool condition, string message) { if (!condition) throw new Exception(message); }
async Task Check(string name, Func<Task> test) { await test(); passed++; Console.WriteLine("PASS " + name); }
string root = Path.Combine(Path.GetTempPath(), "OsonPosAgentTests", Guid.NewGuid().ToString());
AgentJob Job(DateTimeOffset? until = null) => new()
{
    Id = Guid.NewGuid().ToString(),
    ClaimToken = Guid.NewGuid().ToString(),
    Copies = 1,
    Sha256 = Convert.ToHexString(SHA256.HashData(Encoding.ASCII.GetBytes("%PDF-test"))),
    AutoSubmitUntil = until ?? DateTimeOffset.UtcNow.AddMinutes(10)
};
await Check("durable journal survives reopening", async () =>
{
    var journal = new AgentJournal(Path.Combine(root, "durable")); var entry = new JournalEntry { Job = Job(), Stage = "submission_started" }; journal.Save(entry);
    entry.WindowsJobId = 42; journal.Save(entry); var read = new AgentJournal(journal.Root).ReadAll().Single(); Assert(read.Stage == "submission_started" && read.WindowsJobId == 42, "journal lost"); await Task.CompletedTask;
});
await Check("normal execution and replay submits once", async () =>
{
    var api = new FakeApi(); var adapter = new FakePrinter(); var journal = new AgentJournal(Path.Combine(root, "normal")); var p = new JobProcessor(api, journal, adapter); var job = Job();
    await p.Execute(job, CancellationToken.None); await p.Execute(job, CancellationToken.None); Assert(adapter.Count == 1, "duplicate printing"); Assert(journal.ReadAll().Single().Stage == "spooled", "not recorded");
});
await Check("expired intent never reaches printer", async () =>
{
    var adapter = new FakePrinter(); var p = new JobProcessor(new FakeApi(), new AgentJournal(Path.Combine(root, "expiry")), adapter);
    await p.Execute(Job(DateTimeOffset.UtcNow.AddSeconds(-1)), CancellationToken.None); Assert(adapter.Count == 0, "printed after TTL");
});
await Check("ambiguous partial submission is not retried", async () =>
{
    var adapter = new FakePrinter { ThrowAfterStart = true }; var journal = new AgentJournal(Path.Combine(root, "partial")); var p = new JobProcessor(new FakeApi(), journal, adapter); var job = Job();
    await p.Execute(job, CancellationToken.None); await p.Execute(job, CancellationToken.None); Assert(adapter.Count == 1, "ambiguous replay"); Assert(journal.ReadAll().Single().Stage == "unknown", "false success");
});
await Check("lost spool acknowledgement recovers without another print", async () =>
{
    var api = new FakeApi { FailOnceAt = "spooled" }; var adapter = new FakePrinter(); var journal = new AgentJournal(Path.Combine(root, "ack")); var job = Job();
    try { await new JobProcessor(api, journal, adapter).Execute(job, CancellationToken.None); } catch (HttpRequestException) { }
    var recovered = new JobProcessor(api, new AgentJournal(journal.Root), adapter); await recovered.Recover(CancellationToken.None);
    Assert(adapter.Count == 1, "print repeated"); Assert(new AgentJournal(journal.Root).ReadAll().Single().Stage == "spooled", "ack lost");
});
await Check("lost submission grant remains conservative", async () =>
{
    var api = new FakeApi { FailOnceAt = "submitting" }; var adapter = new FakePrinter(); var journal = new AgentJournal(Path.Combine(root, "grant"));
    try { await new JobProcessor(api, journal, adapter).Execute(Job(), CancellationToken.None); } catch (HttpRequestException) { }
    await new JobProcessor(api, new AgentJournal(journal.Root), adapter).Recover(CancellationToken.None); Assert(adapter.Count == 0, "grant loss printed"); Assert(new AgentJournal(journal.Root).ReadAll().Single().Stage == "unknown", "grant loss not quarantined");
});
await Check("tampered document and unsafe URL are rejected", async () =>
{
    bool rejected = false; try { AgentApi.VerifyDocument(Encoding.ASCII.GetBytes("%PDF-bad"), new string('0', 64)); } catch (InvalidDataException) { rejected = true; }
    Assert(rejected, "hash ignored");
    rejected = false; try { AgentApi.ValidateServer("http://shop.example"); } catch (InvalidDataException) { rejected = true; }
    Assert(rejected, "HTTP accepted");
    Assert(AgentApi.ValidateServer("https://shop.example/").Scheme == "https", "HTTPS rejected"); await Task.CompletedTask;
});
await Check("revoked permission quarantines an unacknowledged grant", async () =>
{
    var api = new FakeApi { RejectAt = "submitting" }; var printer = new FakePrinter(); var journal = new AgentJournal(Path.Combine(root, "forbidden"));
    try { await new JobProcessor(api, journal, printer).Execute(Job(), CancellationToken.None); } catch (AgentHttpException) { }
    await new JobProcessor(api, new AgentJournal(journal.Root), printer).Recover(CancellationToken.None);
    Assert(printer.Count == 0, "permission denial printed"); Assert(new AgentJournal(journal.Root).ReadAll().Single().Stage == "unknown", "permission denial blocked journal recovery");
});
await Check("80 mm receipt uses the driver's declared 72 mm print area", async () =>
{
    var form = new PaperSize("80(72.1) x 297 mm", 283, 1169);
    var selected = PrinterPaperLayout.ReceiptForm(80, form, [form]);
    Assert(selected == form, "roll nominal width was not recognized");
    var layout = PrinterPaperLayout.Create("receipt", 80, 160, form.Width * .254,
        new(203, 203, 576, 2374, 576, 1279, 0, 0));
    Assert(layout.Bounds.Width == 576 && layout.Bounds.Height <= 1279, "receipt is cropped");
    Assert(layout.Scale < 1 && layout.Scale > .89, "wrong printable width scale");
    await Task.CompletedTask;
});
await Check("a 58 mm roll is not accepted as an 80 mm receipt", async () =>
{
    var form = new PaperSize("58(48) x 3276 mm", 189, 12897);
    Assert(PrinterPaperLayout.ReceiptForm(80, form, [form]) is null, "wrong roll was selected");
    bool rejected = false;
    try { PrinterPaperLayout.Create("receipt", 80, 160, 80, new(203, 203, 384, 2374, 384, 1279, 0, 0)); }
    catch (InvalidDataException) { rejected = true; }
    Assert(rejected, "wrong roll passed dimensions"); await Task.CompletedTask;
});
await Check("label dimensions stay strict and never use receipt scaling", async () =>
{
    bool rejected = false;
    try { PrinterPaperLayout.Create("barcode", 80, 160, 80, new(203, 203, 576, 2374, 576, 1279, 0, 0)); }
    catch (InvalidDataException) { rejected = true; }
    Assert(rejected, "label size was silently changed");
    var layout = PrinterPaperLayout.Create("barcode", 30, 20, 30, new(203, 203, 240, 160, 240, 160, 0, 0));
    Assert(layout.Scale == 1 && layout.Bounds.Width == 240, "label was scaled"); await Task.CompletedTask;
});
await Check("an 82 mm roll with an 80 mm print area is not selected for an 80 mm roll", async () =>
{
    var form = new PaperSize("82(80) x 3276 mm", 315, 12897);
    Assert(PrinterPaperLayout.ReceiptForm(80, form, [form]) is null, "printable width hid a different roll size");
    await Task.CompletedTask;
});
await Check("a receipt driver that ignores custom length is rejected", async () =>
{
    bool rejected = false;
    try { PrinterPaperLayout.Create("receipt", 80, 160, 80, new(203, 203, 640, 2374, 640, 2374, 0, 0)); }
    catch (InvalidDataException) { rejected = true; }
    Assert(rejected, "ignored receipt length was accepted"); await Task.CompletedTask;
});
await Check("LAN labels are limited to the paired store, printer, signed permit and ticket lifetime", async () =>
{
    var journal = new AgentJournal(Path.Combine(root, "lan"));
    var printer = new FakePrinter();
    var gate = new SemaphoreSlim(1);
    var agent = Guid.NewGuid().ToString();
    string certificatePath = Path.Combine(root, "cert.dat");
    using var certificate = LocalLabelServer.LoadCertificate(certificatePath);
    using var restored = LocalLabelServer.LoadCertificate(certificatePath);
    var pin = certificate.GetCertHashString(HashAlgorithmName.SHA256).ToLowerInvariant();
    Assert(pin == restored.GetCertHashString(HashAlgorithmName.SHA256).ToLowerInvariant(), "printer identity changed");
    var profile = new PrintProfile { Id = Guid.NewGuid(), Version = 3, Selectable = true, LoadedMedia = "barcode",
        DocumentType = "barcode", WidthMm = 30, HeightMm = 20, MaxCopies = 20 };
    var settings = new LocalSettings(DateTimeOffset.UtcNow, 1000, [profile]);
    LocalLabels NewServer() => new(agent, "12", "demo", pin, new AgentJournal(journal.Root), gate,
        (_,_) => printer.Prepare(Job(), [], CancellationToken.None).Result) { Settings = settings };
    var labels = NewServer();
    long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    string Ticket(string store, long expires, string fingerprint)
    {
        var claims = new { agent_id = agent, store_id = store, user_id = 7, device_id = 9,
            document_type = "barcode", fingerprint, expires };
        string payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(claims));
        var key = HMACSHA256.HashData(Encoding.UTF8.GetBytes(Convert.ToHexStringLower(SHA256.HashData("demo"u8))),
            Encoding.UTF8.GetBytes("osonpos-labels-v1:" + agent));
        return payload + "." + Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(payload)));
    }
    string ticket = Ticket("12", now+3600, pin);
    if (args is ["--flutter"])
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(35));
        listener.Start();
        var fixture = new LocalLabels(agent, "12", "demo", pin, new AgentJournal(Path.Combine(root, "mobile")), gate,
            (paper, pages) =>
            {
                Assert(paper.Id == profile.Id && pages.Length == 1 && pages[0].Copies == 5, "wrong Flutter page count");
                using var image = LabelRaster.Decode(240, 160, pages[0].Pixels);
                int ink = Enumerable.Range(0, 240).Count(x => image.GetPixel(x, 110).R == 0);
                Assert(ink is > 40 and < 190, "missing Flutter barcode");
                return printer.Prepare(Job(), [], default).Result;
            }) { Settings = settings };
        Console.WriteLine("FLUTTER " + JsonSerializer.Serialize(new
        {
            port = ((IPEndPoint)listener.LocalEndpoint).Port,
            lan = new { addresses = new[] { "192.168.1.42" }, agent_id = agent, ticket, fingerprint = pin, expires = now + 3600 },
            profile = new { id = profile.Id, version = 3, width_mm = 30, height_mm = 20, layout = new { show_price = true } }
        }));
        for (int i = 0; i < 2; i++)
        {
            using var peer = await listener.AcceptTcpClientAsync(timeout.Token);
            await LocalLabelServer.Exchange(peer, restored, fixture, timeout.Token);
        }
        Assert(printer.Count == 1, "Flutter status check printed again");
        return;
    }
    foreach (string bad in new[]{ Ticket("13",now+3600,pin), Ticket("12",now-1,pin), Ticket("12",now+3600,"other"), "A" + ticket })
    {
        bool rejected = false;
        try { labels.Authorize(bad); } catch (UnauthorizedAccessException) { rejected = true; }
        Assert(rejected, "invalid permit accepted");
    }
    var req = new LabelRequest(Guid.NewGuid(), profile.Id, 3, now, [new(5, new byte[4800])]);
    foreach (var invalid in new[]{req with {Version=2},req with {RequestedAt=now-600},
        req with {Pages=[new(21,new byte[4800])]},req with {Pages=[new(1,new byte[100])]}})
        Assert((await labels.Handle(ticket,invalid,default)).Status=="rejected","invalid request passed");
    profile.LoadedMedia="receipt";
    Assert((await labels.Handle(ticket,req,default)).Status=="rejected","wrong paper");
    profile.LoadedMedia="barcode";
    Assert(printer.Count==0,"invalid label was printed");
    LocalLabels? changing = null;
    changing = new LocalLabels(agent, "12", "demo", pin, new AgentJournal(journal.Root), gate,
        (_, _) =>
        {
            changing!.Settings = null;
            return printer.Prepare(Job(), [], default).Result;
        }) { Settings = settings };
    Assert((await changing.Handle(ticket, req, default)).Status == "rejected" && printer.Count == 0,
        "disabled profile printed after preparation");
    var results = await Task.WhenAll(Enumerable.Range(0, 3).Select(_=>Task.Run(()=>labels.Handle(ticket,req,default))));
    Assert(printer.Count==1 && results.All(r=>r.Status=="spooled"),"duplicate LAN label");
    Assert((await NewServer().Handle(ticket, req with {Pages=null},default)).WindowsJobId==42,"status lost");
    using (var listener = new TcpListener(IPAddress.Loopback, 0))
    using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12)))
    {
        listener.Start();
        var server = Task.Run(async () =>
        {
            using var peer = await listener.AcceptTcpClientAsync(timeout.Token);
            await LocalLabelServer.Exchange(peer, restored, labels, timeout.Token);
        });
        using var client = new TcpClient();
        await client.ConnectAsync((IPEndPoint)listener.LocalEndpoint, timeout.Token);
        using var tls = new SslStream(client.GetStream(), false, (_, remote, _, _) =>
            remote?.GetCertHashString(HashAlgorithmName.SHA256).ToLowerInvariant() == pin);
        await tls.AuthenticateAsClientAsync("localhost").WaitAsync(timeout.Token);
        async Task Frame(byte[] body)
        {
            await tls.WriteAsync(BitConverter.GetBytes(IPAddress.HostToNetworkOrder(body.Length)), timeout.Token);
            await tls.WriteAsync(body, timeout.Token);
        }
        using var reader = new StreamReader(tls);
        await Frame(Encoding.ASCII.GetBytes(ticket));
        Assert(await reader.ReadLineAsync(timeout.Token)=="OK","LAN handshake");
        await Frame(JsonSerializer.SerializeToUtf8Bytes(new {id=req.Id}));
        string response = await reader.ReadLineAsync(timeout.Token) ?? "";
        await server;
        Assert(JsonSerializer.Deserialize<LabelResult>(response,AgentJson.Options)?.Status=="spooled","LAN status lookup");
        Assert(printer.Count==1,"status request submitted another copy");
    }
    printer.ThrowAfterStart = true;
    var next = req with {Id=Guid.NewGuid()};
    Assert((await labels.Handle(ticket,next,default)).Status=="unknown","partial label status");
    Assert((await NewServer().Handle(ticket,next,default)).Status=="unknown" && printer.Count==2,"partial label resubmitted");
});
await Check("monochrome label rows and private LAN address ranges", () =>
{
    using var image = LabelRaster.Decode(9,2,[128,0,0,128]);
    Assert(image.GetPixel(0,0).R==0 && image.GetPixel(8,1).R==0 && image.GetPixel(1,0).R==255,"raster stride");
    Assert(LocalLabelServer.IsPrivate(System.Net.IPAddress.Parse("172.16.2.3"))
        && !LocalLabelServer.IsPrivate(System.Net.IPAddress.Parse("172.32.2.3")), "LAN filter");
    return Task.CompletedTask;
});
if (args.Length == 2 && args[0] == "--printer")
{
    await Check("installed receipt driver accepts an 80 mm receipt without submission", async () =>
    {
        using var device = new PrintDevice(args[1], 80, 160, "receipt");
        Assert(device.Layout.Bounds.Width <= device.Metrics.PrintableWidth, "receipt exceeds driver width");
        Assert(device.Layout.Bounds.Height <= device.Metrics.PrintableHeight, "receipt exceeds driver length");
        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { device.DriverPaperName, device.Metrics, device.Layout }, AgentJson.Options));
        foreach (var (width, height) in new[] { (30, 20), (40, 30), (38, 58) })
        {
            try
            {
                using var label = new PrintDevice(args[1], width, height);
                Console.WriteLine($"Label driver accepted {width} x {height} mm, {label.DpiX} dpi. No submission.");
            }
            catch (InvalidDataException e) { Console.WriteLine(e.Message); }
        }
        await Task.CompletedTask;
    });
}
if (args.Length == 2 && args[0] == "--pdf")
{
    await Check("Windows native PDF renderer reads real barcode document", async () =>
    {
        var file = await Windows.Storage.StorageFile.GetFileFromPathAsync(Path.GetFullPath(args[1])); var pdf = await Windows.Data.Pdf.PdfDocument.LoadFromFileAsync(file);
        Assert(pdf.PageCount == 2, "expected 2 labels, got " + pdf.PageCount); using var page = pdf.GetPage(0);
        Assert(Math.Abs(page.Size.Width * 25.4 / 96 - 30) < .5, "wrong label width"); Assert(Math.Abs(page.Size.Height * 25.4 / 96 - 20) < .5, "wrong label height");
        using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream(); await page.RenderToStreamAsync(stream);
        using var input = stream.AsStreamForRead(); input.Position = 0; using var output = File.Create(Path.Combine(root, "barcode-preview.png")); await input.CopyToAsync(output);
        Console.WriteLine("Preview: " + Path.Combine(root, "barcode-preview.png"));
    });
}
if (args.Length == 2 && args[0] == "--print-demo")
{
    await Check("one local diagnostic receipt reaches the selected Windows queue", async () =>
    {
        var printer = WindowsPrinters.List().Single(p => p.Name == args[1]);
        var job = Job();
        job.Profile = new() { PrinterName = printer.Name, LocalKey = printer.LocalKey, DocumentType = "receipt", WidthMm = 80 };
        using var prepared = await new WindowsPdfPrinter(Path.Combine(root, "demo")).Prepare(job, DemoReceiptPdf.Create(), CancellationToken.None);
        int id = prepared.Submit("OsonPOS TEST " + AgentVersion.Current, 1, id => Console.WriteLine("Windows spool job: " + id),
            () => { if (DateTimeOffset.UtcNow >= job.AutoSubmitUntil) throw new InvalidDataException("expired"); });
        Assert(id > 0, "Windows did not accept the diagnostic job");
        submittedDemo = true;
    });
}
Console.WriteLine(passed + " agent tests passed. " + (submittedDemo ? "One explicit local demo was submitted; no server or database was used." : "No print job was submitted."));

sealed class FakeApi : IAgentApi
{
    public string? FailOnceAt;
    public string? RejectAt;
    public Task<AgentJob?> Claim(CancellationToken ct) => Task.FromResult<AgentJob?>(null);
    public Task<byte[]> Document(AgentJob job, CancellationToken ct) => Task.FromResult(Encoding.ASCII.GetBytes("%PDF-test"));
    public Task<string> Event(AgentJob job, JobEvent evt, CancellationToken ct) { if (RejectAt == evt.Status) throw new AgentHttpException(System.Net.HttpStatusCode.Forbidden, "denied"); if (FailOnceAt == evt.Status) { FailOnceAt = null; throw new HttpRequestException("lost response"); } return Task.FromResult(evt.Status); }
}
sealed class FakePrinter : IPrintAdapter
{
    public int Count; public bool ThrowAfterStart;
    public Task<IPreparedPrint> Prepare(AgentJob job, byte[] pdf, CancellationToken ct) => Task.FromResult<IPreparedPrint>(new Prepared(this));
    private sealed class Prepared(FakePrinter owner) : IPreparedPrint
    {
        public int Submit(string title, int copies, Action<int> created, Action beforePage) { beforePage(); owner.Count++; created(42); if (owner.ThrowAfterStart) throw new IOException("partial"); return 42; }
        public void Dispose() { }
    }
}
