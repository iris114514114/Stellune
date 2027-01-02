using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Reflection;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using Windows.Foundation;
using Windows.Storage.Streams;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Media.Control;

// Windows system dialogs can interpret this version resource using a legacy code page.
[assembly: AssemblyTitle("Stellune")]
[assembly: AssemblyProduct("Stellune")]
[assembly: AssemblyVersion("1.0.4.0")]
// One Windows process. Only the in-process Rust receiver owns keys,
// approves pairing, validates datagrams and injects input.
internal sealed class Stellune
{
    const int Port = 47821;
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string StartupName = "AirWand";
    static readonly string StartupCommand = "\"" + Application.ExecutablePath + "\"";
    const string ServiceId = "2ec74320-59a0-47fc-a56f-f1c31118e533";
    const string ChannelId = "2ec74321-59a0-47fc-a56f-f1c31118e533";
    static readonly string LogPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AirWand", "ble.log");

    readonly SemaphoreSlim writes = new SemaphoreSlim(1);
    readonly SemaphoreSlim notifications = new SemaphoreSlim(1);
    readonly MemoryStream partial = new MemoryStream();
    int expected;
    GattServiceProvider provider;
    GattLocalCharacteristic channel;
    GattSubscribedClient client;
    BluetoothLEDevice radio;
    BluetoothLEPreferredConnectionParametersRequest preference;
    readonly Stopwatch arrivals = new Stopwatch();
    int samples, bursts, gaps, reports;
    double totalMs, maxMs;
    UdpClient control;
    TcpClient pairing;

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate int StartupCallback(int toggle);
    static readonly StartupCallback Startup = StartupAction;

    [DllImport("airwand_core.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.ApplicationDirectory | DllImportSearchPath.System32)]
    static extern void run_receiver(StartupCallback callback);

    [DllImport("airwand_core.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.ApplicationDirectory | DllImportSearchPath.System32)]
    static extern int take_media_status_request();

    [DllImport("airwand_core.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.ApplicationDirectory | DllImportSearchPath.System32)]
    static extern void set_media_status(byte status);

    static int StartupAction(int toggle)
    {
        try
        {
            bool enabled;
            using (var key = Registry.CurrentUser.OpenSubKey(RunKey))
                enabled = key != null && StartupCommand.Equals(key.GetValue(StartupName));
            if (toggle != 0) SetStartup(enabled = !enabled);
            return enabled ? 1 : 0;
        }
        catch (Exception e) { Log("Startup preference: " + e.Message); return -1; }
    }

    [STAThread]
    static void Main(string[] args)
    {
        if (args.Length == 1 && (args[0] == "--enable-startup" || args[0] == "--disable-startup"))
        {
            SetStartup(args[0] == "--enable-startup");
            return;
        }
        bool first;
        using (var mutex = new Mutex(true, @"Local\AirWandBLE", out first))
        {
            if (!first) return;
            Directory.CreateDirectory(Path.GetDirectoryName(LogPath));
            var bluetooth = new Stellune();
            Task.Run((Func<Task>)bluetooth.Start);
            Task.Run((Func<Task>)RefreshMediaStatus);
            run_receiver(Startup);
            GC.KeepAlive(bluetooth);
        }
    }

    static async Task RefreshMediaStatus()
    {
        GlobalSystemMediaTransportControlsSessionManager manager = null;
        while (true)
        {
            await Task.Delay(250);
            if (take_media_status_request() == 0) continue;
            try
            {
                if (manager == null)
                    manager = await Run(GlobalSystemMediaTransportControlsSessionManager.RequestAsync());
                var session = manager.GetCurrentSession();
                var info = session == null ? null : session.GetPlaybackInfo();
                byte state = 0;
                if (info != null)
                {
                    switch (info.PlaybackStatus)
                    {
                        case GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing:
                            state = 2;
                            break;
                        case GlobalSystemMediaTransportControlsSessionPlaybackStatus.Paused:
                        case GlobalSystemMediaTransportControlsSessionPlaybackStatus.Stopped:
                            state = 1;
                            break;
                    }
                }
                set_media_status(state);
            }
            catch (Exception)
            {
                manager = null;
                set_media_status(0);
            }
            if (manager == null) await Task.Delay(1000);
        }
    }

    static void SetStartup(bool enabled)
    {
        using (var key = Registry.CurrentUser.CreateSubKey(RunKey))
        {
            if (enabled) key.SetValue(StartupName, StartupCommand);
            else if (StartupCommand.Equals(key.GetValue(StartupName)))
                key.DeleteValue(StartupName, false);
        }
    }

    static void Log(string message)
    {
        try { File.AppendAllText(LogPath, DateTime.Now.ToString("s") + " " + message + Environment.NewLine); }
        catch (IOException) { }
    }

    // Use the WinRT metadata installed with Windows, without a separate SDK.
    static Task<T> Run<T>(IAsyncOperation<T> operation)
    {
        var completion = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        operation.Completed = (result, status) => {
            try { completion.TrySetResult(result.GetResults()); }
            catch (Exception e) { completion.TrySetException(e); }
        };
        return completion.Task;
    }

    static byte[] Bytes(IBuffer buffer)
    {
        using (var reader = DataReader.FromBuffer(buffer))
        {
            var bytes = new byte[buffer.Length];
            reader.ReadBytes(bytes);
            return bytes;
        }
    }

    async Task Start()
    {
        try
        {
            var service = await Run(GattServiceProvider.CreateAsync(new Guid(ServiceId)));
            if (service.Error != BluetoothError.Success) throw new Exception(service.Error.ToString());
            provider = service.ServiceProvider;
            var options = new GattLocalCharacteristicParameters {
                CharacteristicProperties = GattCharacteristicProperties.Write |
                    GattCharacteristicProperties.WriteWithoutResponse | GattCharacteristicProperties.Notify,
                WriteProtectionLevel = GattProtectionLevel.Plain
            };
            var result = await Run(provider.Service.CreateCharacteristicAsync(new Guid(ChannelId), options));
            if (result.Error != BluetoothError.Success) throw new Exception(result.Error.ToString());
            channel = result.Characteristic;
            channel.WriteRequested += OnWrite;
            channel.SubscribedClientsChanged += OnSubscribers;
            provider.AdvertisementStatusChanged += (s, e) => Log("BLE " + e.Status + " " + e.Error);
            Log("Advertising requested");
            provider.StartAdvertising(new GattServiceProviderAdvertisingParameters {
                IsConnectable = true, IsDiscoverable = true
            });
        }
        catch (Exception e)
        {
            Log("Startup: " + e.Message);
            MessageBox.Show(e.Message, "星汐 · Bluetooth", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    async void OnSubscribers(GattLocalCharacteristic sender, object args)
    {
        await writes.WaitAsync();
        try
        {
            var next = sender.SubscribedClients.FirstOrDefault();
            if (client != null && next != null && SamePeer(client, next.Session)) return;
            Reset();
            if (next == null) return;
            var udp = new UdpClient(AddressFamily.InterNetwork);
            udp.Connect(IPAddress.Loopback, Port);
            client = next;
            control = udp;
            Log("BLE subscribed, notify bytes=" + next.MaxNotificationSize);
            arrivals.Reset();
            samples = bursts = gaps = reports = 0;
            totalMs = maxMs = 0;
            ReceiveReplies(udp, next);
            PreferFastConnection(next);
        }
        catch (Exception e) { Log("Subscription: " + e.Message); }
        finally { writes.Release(); }
    }

    static bool SamePeer(GattSubscribedClient peer, GattSession session)
    {
        return peer.Session.DeviceId.Id == session.DeviceId.Id;
    }

    // Hold the preference only while this phone is subscribed. The central
    // ultimately chooses the interval. Unsupported drivers keep their defaults.
    async void PreferFastConnection(GattSubscribedClient peer)
    {
        BluetoothLEDevice device = null;
        try
        {
            device = await Run(BluetoothLEDevice.FromIdAsync(peer.Session.DeviceId.Id));
            if (device == null) { Log("BLE parameters unavailable"); return; }
            await writes.WaitAsync();
            try
            {
                if (client != peer) return;
                radio = device;
                device = null;
                ReportInterval(radio);
                radio.ConnectionParametersChanged += ParametersChanged;
                preference = radio.RequestPreferredConnectionParameters(
                    BluetoothLEPreferredConnectionParameters.ThroughputOptimized);
                Log("BLE throughput request " + preference.Status);
            }
            finally { writes.Release(); }
        }
        catch (Exception e) { Log("BLE preference unavailable: " + e.HResult.ToString("X")); }
        finally { if (device != null) device.Dispose(); }
    }

    void ParametersChanged(BluetoothLEDevice device, object args)
    {
        if (device == radio) ReportInterval(device);
    }

    static void ReportInterval(BluetoothLEDevice device)
    {
        try
        {
            var p = device.GetConnectionParameters();
            Log("BLE interval ms=" + p.ConnectionInterval * 1.25 + " latency events=" + p.ConnectionLatency);
        }
        catch (Exception) { /* Telemetry is optional. */ }
    }

    // Sample only timing, never packet contents. Exclude idle time and
    // keep disk I/O off the GATT write path.
    void RecordArrival()
    {
        if (reports >= 3) return;
        double ms = arrivals.Elapsed.TotalMilliseconds;
        bool started = arrivals.IsRunning;
        arrivals.Restart();
        if (!started || ms > 150) return;
        totalMs += ms;
        maxMs = Math.Max(maxMs, ms);
        if (ms < 3) bursts++;
        if (ms > 25) gaps++;
        if (++samples < 120) return;
        string report = String.Format("BLE 120 gaps avg={0:F1}ms max={1:F1}ms under3={2} over25={3}",
                                      totalMs / samples, maxMs, bursts, gaps);
        ThreadPool.QueueUserWorkItem(_ => Log(report));
        reports++;
        totalMs = maxMs = 0;
        samples = bursts = gaps = 0;
    }

    // Bits 7/6 delimit messages, bit 5 selects TCP pairing, low 5 bits
    // count fragments. A new START discards any incomplete previous frame.
    async void OnWrite(GattLocalCharacteristic sender, GattWriteRequestedEventArgs args)
    {
        var deferral = args.GetDeferral();
        await writes.WaitAsync();
        try
        {
            var request = await Run(args.GetRequestAsync());
            if (request == null) return;
            bool accepted = client != null && SamePeer(client, args.Session) &&
                request.Offset == 0 && HandleFragment(Bytes(request.Value));
            if (request.Option == GattWriteOption.WriteWithResponse)
            {
                if (accepted) request.Respond();
                else request.RespondWithProtocolError(0x0e);
            }
        }
        catch (Exception e) { Log("Write: " + e.Message); }
        finally { writes.Release(); deferral.Complete(); }
    }

    bool HandleFragment(byte[] bytes)
    {
        // Acknowledge readiness only after the caller has subscribed.
        if (bytes.Length == 1 && bytes[0] == 0) return true;
        if (bytes.Length < 2) return false;
        int flags = bytes[0];
        if ((flags & 128) != 0)
        {
            partial.SetLength(0);
            expected = flags & 32;
        }
        else if (partial.Length == 0) return false;
        if ((flags & 63) != expected || partial.Length + bytes.Length - 1 > 1200)
        {
            partial.SetLength(0);
            return false;
        }
        partial.Write(bytes, 1, bytes.Length - 1);
        expected = (flags & 32) | ((flags + 1) & 31);
        if ((flags & 64) == 0) return true;
        var data = partial.ToArray();
        partial.SetLength(0);
        if ((flags & 32) != 0)
        {
            if (data[0] != '{' || data.Contains((byte)10)) return false;
            if (pairing != null) pairing.Close();
            pairing = new TcpClient(AddressFamily.InterNetwork);
            Pair(pairing, client, data);
            return true;
        }
        if (data.Length < 56 || data[0] != 'O' || data[1] != 'B') return false;
        control.Send(data, data.Length);
        RecordArrival();
        return true;
    }

    async void Pair(TcpClient socket, GattSubscribedClient peer, byte[] hello)
    {
        try
        {
            using (socket)
            {
                await socket.ConnectAsync(IPAddress.Loopback, Port);
                var stream = socket.GetStream();
                await stream.WriteAsync(hello, 0, hello.Length);
                stream.WriteByte(10);
                using (var reader = new StreamReader(stream, Encoding.UTF8))
                {
                    for (int i = 0; i < 2; i++)
                    {
                        var line = await reader.ReadLineAsync();
                        if (line == null || socket != pairing) return;
                        await Notify(peer, Encoding.UTF8.GetBytes(line), 32);
                    }
                }
            }
        }
        catch (Exception e) { if (socket == pairing) Log("Pairing: " + e.Message); }
    }

    async void ReceiveReplies(UdpClient socket, GattSubscribedClient peer)
    {
        while (socket == control)
        {
            try
            {
                var reply = await socket.ReceiveAsync();
                await Notify(peer, reply.Buffer, 0);
                continue;
            }
            catch (ObjectDisposedException) { return; }
            catch (Exception e)
            {
                if (socket != control) return;
                Log("Reply: " + e.Message);
            }
            await Task.Delay(250);
        }
    }

    async Task Notify(GattSubscribedClient peer, byte[] data, int kind)
    {
        await notifications.WaitAsync();
        try
        {
            int size = Math.Max(19, (int)peer.MaxNotificationSize - 1);
            for (int pos = 0, seq = 0; pos < data.Length && client == peer; pos += size, seq++)
            {
                int count = Math.Min(size, data.Length - pos);
                var part = new byte[count + 1];
                part[0] = (byte)(kind | (seq & 31) | (pos == 0 ? 128 : 0) |
                    (pos + count == data.Length ? 64 : 0));
                System.Buffer.BlockCopy(data, pos, part, 1, count);
                IBuffer buffer;
                using (var writer = new DataWriter())
                {
                    writer.WriteBytes(part);
                    buffer = writer.DetachBuffer();
                }
                var sent = await Run(channel.NotifyValueAsync(buffer, peer));
                if (sent.Status != GattCommunicationStatus.Success) break;
            }
        }
        finally { notifications.Release(); }
    }

    void Reset()
    {
        client = null;
        if (radio != null)
        {
            var previous = radio;
            radio = null;
            try { previous.ConnectionParametersChanged -= ParametersChanged; } catch (Exception) { }
            if (preference != null) preference.Dispose();
            preference = null;
            previous.Dispose();
        }
        var udp = control;
        control = null;
        if (udp != null) udp.Close();
        if (pairing != null) pairing.Close();
        pairing = null;
        partial.SetLength(0);
    }
}
