using System.Reflection.PortableExecutable;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.RegularExpressions;

const string Runtime = @"C:\Program Files\Virtual Desktop Streamer\OpenXR\virtualdesktop-openxr.json";
const string Runtime32 = @"C:\Program Files\Virtual Desktop Streamer\OpenXR\virtualdesktop-openxr-32.json"; // 32-bit games need this one
var store = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "VdxrLauncher", "games.json");

var ocDll = Path.Combine(AppContext.BaseDirectory, "opencomposite", "openvr_api.dll");
var ocDll32 = Path.Combine(AppContext.BaseDirectory, "opencomposite", "openvr_api32.dll"); // the same patched source built for 32-bit games
const string Bak = ".vdxr-bak";
// Pinned: only these exact OpenComposite builds are ever copied into a game, so a swapped file next to the app is refused.
const string OcSha256 = "744409e08a0934e1dbacc309d4e2cb790aee1a6422ac0e7f150b2a2d4e22aab4";
const string OcSha256x86 = "24c997902f3c3aa79ef9a3e027512947dd5fd6980160e18c91230e58bc90d7bf";

// Only absolute, local .exe paths are accepted, whether they come from the list file or the command line.
string CheckExe(string exe)
{
    if (!Path.IsPathFullyQualified(exe) || !exe.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
        throw new ArgumentException("Not a local game exe: " + exe);
    var full = Path.GetFullPath(exe); // turns //server/share into \\server\share, so check the result
    bool drive = full.Length > 2 && full[1] == ':';
    if (!drive || new DriveInfo(full[..1]).DriveType == DriveType.Network)
        throw new ArgumentException("Not a local game exe: " + exe);
    if (Path.GetDirectoryName(full) == Path.GetPathRoot(full)) // a game folder is never a whole drive: the swap would walk every game on it
        throw new ArgumentException("Put the game in its own folder, not the top of a drive: " + exe);
    return full;
}
bool ValidExe(string exe) { try { CheckExe(exe); return true; } catch { return false; } }

bool IsOc(byte[] dll) => dll.AsSpan().IndexOf("OpenComposite"u8) >= 0;

// A bad or half-written file must not stop the app opening: keep it as .bad and start empty.
T LoadJson<T>(string path) where T : new()
{
    try { return File.Exists(path) ? JsonSerializer.Deserialize<T>(File.ReadAllText(path)) ?? new T() : new T(); }
    catch { File.Move(path, path + ".bad", true); return new T(); }
}
// Flushed to the disk before the rename that follows, so a power cut cannot leave an empty backup or recovery record.
void WriteFlushed(string path, byte[] bytes) { using var f = File.Create(path); f.Write(bytes); f.Flush(true); }
void WriteAtomic(string path, string text) { WriteFlushed(path + ".tmp", System.Text.Encoding.UTF8.GetBytes(text)); File.Move(path + ".tmp", path, true); }

// Never follow junctions or symlinks: a link planted in a game folder must not redirect the DLL swap (or a scan) elsewhere.
var walk = new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 6, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };

// The game's own folder. For a Steam game that is its steamapps\common\<name> folder, even when the exe sits deeper (hub games like The Lab
// start mini-games from sibling folders, Unreal keeps its exe in Binaries\Win64). Anything else is the exe's folder, as before.
string GameDir(string exe)
{
    var m = Regex.Match(exe, @"^(?<root>.*\\steamapps\\common\\[^\\]+)\\", RegexOptions.IgnoreCase);
    return m.Success ? m.Groups["root"].Value : Path.GetDirectoryName(exe)!;
}

IEnumerable<string> GameDlls(string exe) => Directory.EnumerateFiles(GameDir(exe), "openvr_api.dll", walk);

// Files that give away a VR game. shortcut: name-based, so a renamed or exotic runtime is missed; add names here as needed.
string[] vrFiles = { "openvr_api.dll", "openxr_loader.dll", "OculusXRPlugin.dll", "XRSDKOpenVR.dll", "UnityOpenXR.dll" };
var notGameExe = new System.Text.RegularExpressions.Regex("crash|unins|setup|redist|install|report|helper|updater", System.Text.RegularExpressions.RegexOptions.IgnoreCase);

// The exe to launch: the one with a matching <name>_Data folder (Unity), else the biggest. shortcut: top level of the game folder only, so Unreal's Binaries\Win64 exes are missed.
string? PickExe(string dir)
{
    var exes = Directory.EnumerateFiles(dir, "*.exe", new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint })
        .Where(f => !notGameExe.IsMatch(Path.GetFileName(f))).ToList();
    return exes.FirstOrDefault(f => Directory.Exists(Path.Combine(dir, Path.GetFileNameWithoutExtension(f) + "_Data")))
        ?? exes.OrderByDescending(f => new FileInfo(f).Length).FirstOrDefault();
}

// Each immediate subfolder holding VR files is one game; the folder itself counts too if it has a game exe.
List<string> FindVrGames(string root)
{
    var dirs = Directory.EnumerateDirectories(root, "*", new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint }).Prepend(root);
    var found = new List<string>();
    foreach (var d in dirs)
    {
        bool vr = Directory.EnumerateFiles(d, "*.dll", walk).Any(f => vrFiles.Contains(Path.GetFileName(f), StringComparer.OrdinalIgnoreCase));
        if (vr && PickExe(d) is string exe) found.Add(exe);
    }
    return found;
}

ushort Machine(string dll) // 0x8664 = 64-bit, 0x14C = 32-bit, 0 = not readable
{
    try { using var f = File.OpenRead(dll); using var r = new BinaryReader(f); f.Position = 0x3C; f.Position = r.ReadInt32() + 4; return r.ReadUInt16(); }
    catch { return 0; }
}
bool Is64(string dll) => Machine(dll) == 0x8664;
bool Is32(string dll) => Machine(dll) == 0x14C;

// One swap or restore at a time across every launcher process: two launches of one game must not race on the backup.
void Locked(Action work)
{
    using var m = new Mutex(false, @"Local\VdxrLauncher-swap");
    try { m.WaitOne(); } catch (AbandonedMutexException) { } // the other process died mid-swap; its files are checked below
    try { work(); } finally { m.ReleaseMutex(); }
}

// The bundled OpenComposite DLL for one bitness, only if it is exactly the pinned build.
byte[] OcBytes(string path, string sha)
{
    if (!File.Exists(path)) throw new FileNotFoundException("OpenComposite DLL is missing next to the app.", path);
    var bytes = File.ReadAllBytes(path);
    if (!Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes)).Equals(sha, StringComparison.OrdinalIgnoreCase))
        throw new InvalidOperationException("The OpenComposite DLL next to the app is not the expected build, so it was not used.");
    return bytes;
}

// The recovery record for one game: what each swapped file was and became (SHA-256), kept outside the game folder.
string Digest(byte[] bytes) => Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes));
string Pending(string exe) => Path.Combine(Path.GetDirectoryName(store)!, "state", Digest(System.Text.Encoding.UTF8.GetBytes(GameDir(exe).ToUpperInvariant())) + ".pending");
Journal? ReadJournal(string exe)
{
    var path = Pending(exe);
    if (!File.Exists(path)) return null;
    try { return JsonSerializer.Deserialize<Journal>(File.ReadAllText(path)) is { Changes: not null } j ? j : throw new JsonException(); }
    catch (JsonException)
    {
        // With no saved original in the game folder there is nothing to undo: keep the damaged record aside and carry on.
        if (!GameDlls(exe).Any(d => File.Exists(d + Bak))) { File.Move(path, path + ".bad", true); return null; }
        throw new IOException("The recovery record is damaged, so nothing was changed. The game's own file is saved next to openvr_api.dll as openvr_api.dll" + Bak +
            ". If the game has not updated since, rename it back to openvr_api.dll. If it has updated, do not rename it: verify the game's files in Steam and delete the " + Bak +
            " file. Do this for every copy, then try again. Record: " + path);
    }
}

// What a DLL or exe imports from openvr_api.dll, by name (read from its import table, nothing is run).
List<string> OpenVrImports(PEReader pe)
{
    var names = new List<string>();
    var head = pe.PEHeaders.PEHeader!;
    if (head.ImportTableDirectory.RelativeVirtualAddress == 0) return names;
    var table = pe.GetSectionData(head.ImportTableDirectory.RelativeVirtualAddress).GetReader();
    bool wide = head.Magic == PEMagic.PE32Plus;
    while (table.RemainingBytes >= 20)
    {
        uint lookup = table.ReadUInt32(); table.ReadUInt32(); table.ReadUInt32(); int name = table.ReadInt32(); uint bound = table.ReadUInt32();
        if (name == 0) break;
        if (!Text(pe, name).Equals("openvr_api.dll", StringComparison.OrdinalIgnoreCase)) continue;
        var thunks = pe.GetSectionData((int)(lookup != 0 ? lookup : bound)).GetReader();
        for (ulong t; (t = wide ? thunks.ReadUInt64() : thunks.ReadUInt32()) != 0;)
            if ((t >> (wide ? 63 : 31)) == 0) names.Add(Text(pe, (int)t + 2)); // the rest are imports by number
    }
    return names;
}
HashSet<string> Exports(byte[] dll)
{
    using var pe = new PEReader(new MemoryStream(dll));
    var dir = pe.GetSectionData(pe.PEHeaders.PEHeader!.ExportTableDirectory.RelativeVirtualAddress).GetReader();
    dir.Offset = 24; int count = dir.ReadInt32(); dir.ReadInt32(); int table = dir.ReadInt32();
    var names = pe.GetSectionData(table).GetReader();
    var set = new HashSet<string>();
    for (int i = 0; i < count; i++) set.Add(Text(pe, names.ReadInt32()));
    return set;
}
string Text(PEReader pe, int rva)
{
    var r = pe.GetSectionData(rva).GetReader();
    var text = new System.Text.StringBuilder();
    for (byte b; r.RemainingBytes > 0 && (b = r.ReadByte()) != 0;) text.Append((char)b);
    return text.ToString();
}
// A plugin that needs a function our DLL lacks cannot load at all (the game then sits there with no window), so say so before swapping.
// shortcut: only what is listed in import tables; functions a game looks up while running are not seen.
void RequireExports(string exe, ushort machine, byte[] oc)
{
    var have = Exports(oc);
    foreach (var file in Directory.EnumerateFiles(GameDir(exe), "*", walk))
    {
        if (!(file.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) || file.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) || Machine(file) != machine) continue;
        List<string> missing;
        try { using var pe = new PEReader(File.OpenRead(file)); missing = OpenVrImports(pe).Where(n => n.Length > 0 && !have.Contains(n)).ToList(); }
        catch (Exception e) when (e is BadImageFormatException or ArgumentException or IOException or UnauthorizedAccessException) { continue; } // unreadable or odd file: cannot judge
        if (missing.Count > 0) throw new InvalidOperationException(Path.GetFileName(file) + " needs " + string.Join(", ", missing) +
            ", which this OpenComposite build does not provide, so nothing was changed.");
    }
}

// Swap each 64-bit or 32-bit openvr_api.dll for OpenComposite's build of the same bitness, keeping the original beside it. Safe to repeat.
void ApplyOc(string exe) => Locked(() => ApplyOcLocked(exe));
void ApplyOcLocked(string exe)
{
    exe = CheckExe(exe);
    RequireSafeFolder(exe);
    var todo = new List<(string Dll, byte[] Cur, byte[] Oc)>();
    int n = 0;
    foreach (var dll in GameDlls(exe))
    {
        var m = Machine(dll);
        if (m != 0x8664 && m != 0x14C) continue;
        n++;
        var ocBytes = m == 0x8664 ? OcBytes(ocDll, OcSha256) : OcBytes(ocDll32, OcSha256x86);
        var cur = File.ReadAllBytes(dll);
        if (cur.AsSpan().SequenceEqual(ocBytes)) continue; // already swapped
        // A game that ships its own OpenComposite, with no backup of ours, is the user's choice: leave it alone.
        if (IsOc(cur) && !File.Exists(dll + Bak)) continue;
        todo.Add((dll, cur, ocBytes));
    }
    if (n == 0) throw new InvalidOperationException("No openvr_api.dll found in the game folder.");
    foreach (var t in todo.GroupBy(t => Machine(t.Dll))) RequireExports(exe, t.Key, t.First().Oc);
    // Write down what every original looks like before anything changes, so a restore can prove it put back the right file.
    var journal = ReadJournal(exe) ?? new Journal(exe, new());
    // An update may remove a DLL. Only validate paths still present in this game.
    if (journal.Changes.Count > 0)
    {
        var present = GameDlls(exe).ToHashSet(StringComparer.OrdinalIgnoreCase);
        journal.Changes.RemoveAll(c => !present.Contains(c.Path));
    }
    foreach (var change in journal.Changes)
    {
        var current = Digest(File.ReadAllBytes(change.Path));
        if (current == change.Original) continue;
        if (current != change.Replacement ||
            !File.Exists(change.Path + Bak) || Digest(File.ReadAllBytes(change.Path + Bak)) != change.Original)
            throw new IOException("Recovery required. Check the saved copy for " + change.Path);
    }
    foreach (var t in todo.Where(t => !IsOc(t.Cur) && !journal.Changes.Any(c => c.Path == t.Dll)))
        journal.Changes.Add(new(t.Dll, Digest(t.Cur), Digest(t.Oc)));
    if (journal.Changes.Count > 0) { Directory.CreateDirectory(Path.GetDirectoryName(Pending(exe))!); WriteAtomic(Pending(exe), JsonSerializer.Serialize(journal)); }
    foreach (var (dll, cur, ocBytes) in todo)
    {
        // Back up only a real original (or a game update). An older OpenComposite build must never overwrite the backup.
        // Write the bytes read above, not a second read of the file, and replace in one step.
        if (!IsOc(cur))
        {
            WriteFlushed(dll + Bak + "-tmp", cur);
            File.Move(dll + Bak + "-tmp", dll + Bak, true);
        }
        var tmp = dll + ".vdxr-tmp"; // write beside it, then replace in one step, so a crash never leaves a half-written DLL
        try
        {
            WriteFlushed(tmp, ocBytes); // the bytes that were hashed, not a second read of the file
            File.Move(tmp, dll, true);
        }
        finally { File.Delete(tmp); } // gone after a good swap; removed if the swap failed
    }
}

void RestoreOc(string exe)
{
    exe = CheckExe(exe);
    var dir = GameDir(exe);
    // Steam stubs can still be exiting. Do not hold the global swap lock while waiting.
    var elapsed = Stopwatch.StartNew();
    while (Directory.Exists(dir) && GameRunning(dir))
    {
        if (elapsed.Elapsed >= TimeSpan.FromSeconds(5))
            throw new IOException("Game still running. Recovery deferred: " + exe);
        Thread.Sleep(200);
    }
    Locked(() => RestoreOcLocked(exe));
}
void RestoreOcLocked(string exe)
{
    exe = CheckExe(exe);
    if (!Directory.Exists(GameDir(exe))) { File.Delete(Pending(exe)); return; } // the game was uninstalled, nothing to undo
    var journal = ReadJournal(exe);
    if (GameRunning(GameDir(exe))) throw new IOException("Game still running. Recovery deferred: " + exe);
    foreach (var dll in GameDlls(exe).Where(d => File.Exists(d + Bak)).ToList())
    {
        // Only undo our own swap. If the game updated the DLL since, the backup is stale: drop it and keep the new DLL.
        if (IsOc(File.ReadAllBytes(dll)))
        {
            // The backup must still be the file we saw before the swap. If not, keep both files for the user to look at.
            if (journal?.Changes.FirstOrDefault(c => c.Path == dll) is { } c && Digest(File.ReadAllBytes(dll + Bak)) != c.Original)
                throw new IOException("The saved copy of the game's own file changed, so it was not put back. Both files are kept for review: " + dll + Bak);
            File.Move(dll + Bak, dll, true);
        }
        else File.Delete(dll + Bak);
    }
    if (journal == null) return;
    // Done only when every file we swapped is the original again, or the game has replaced it since.
    var open = journal.Changes.Where(c => File.Exists(c.Path) && Digest(File.ReadAllBytes(c.Path)) == c.Replacement).ToList();
    if (open.Count > 0) throw new IOException("Could not confirm the original file is back: " + open[0].Path);
    File.Delete(Pending(exe));
}

// A SteamVR-only game: has an openvr_api.dll (64-bit or 32-bit) and no OpenXR or Oculus path of its own.
// shortcut: judged by file names only, so a game that ships both but defaults to OpenVR is left unswapped.
string[] otherXr = vrFiles.Except(new[] { "openvr_api.dll", "XRSDKOpenVR.dll" }, StringComparer.OrdinalIgnoreCase).ToArray();
bool NeedsOc(string exe)
{
    var dlls = Directory.EnumerateFiles(GameDir(exe), "*.dll", walk).ToList();
    bool Named(string f, params string[] names) => names.Contains(Path.GetFileName(f), StringComparer.OrdinalIgnoreCase);
    return dlls.Any(f => Named(f, "openvr_api.dll") && (Is64(f) || Is32(f))) && !dlls.Any(f => Named(f, otherXr));
}

// Is this runtime file the one Windows currently uses for OpenXR (64-bit or 32-bit view of the registry)?
bool ActiveRuntimeIs(string runtimeJson, bool x64)
{
    try
    {
        using var key = Microsoft.Win32.RegistryKey.OpenBaseKey(Microsoft.Win32.RegistryHive.LocalMachine, x64 ? Microsoft.Win32.RegistryView.Registry64 : Microsoft.Win32.RegistryView.Registry32).OpenSubKey(@"SOFTWARE\Khronos\OpenXR\1");
        return string.Equals(key?.GetValue("ActiveRuntime") as string, runtimeJson, StringComparison.OrdinalIgnoreCase);
    }
    catch { return false; }
}

// Put the game's own DLL back once the game has closed, so launching it through SteamVR later runs real OpenVR.
// Steam games often hand off to Steam and come back as a new process, and the exe may only be a stub, so wait until
// nothing from the game folder has been running for a while. Then, if the DLL is still locked, keep retrying.
bool GameRunning(string dir)
{
    foreach (var q in Process.GetProcesses())
    {
        try { if (q.MainModule?.FileName?.StartsWith(dir.TrimEnd('\\') + @"\", StringComparison.OrdinalIgnoreCase) == true) return true; }
        catch { } // system or protected processes cannot be read, and none of them is the game
        finally { q.Dispose(); }
    }
    return false;
}
void RestoreWhenDone(string exe, Process? p) // p is null when Steam started the game: wait for it to appear (up to 90 s) instead
{
    if (p != null) p.WaitForExit();
    else for (var end = DateTime.Now.AddSeconds(90); DateTime.Now < end && !GameRunning(GameDir(exe)); Thread.Sleep(1000)) { }
    var dir = GameDir(exe);
    for (var lastSeen = DateTime.Now; DateTime.Now - lastSeen < TimeSpan.FromSeconds(30); Thread.Sleep(2000))
        if (GameRunning(dir)) lastSeen = DateTime.Now;
    for (int i = 0; i < 60; i++)
    {
        try { RestoreOc(exe); return; }
        catch (Exception e) when (i < 59 && (e is IOException or UnauthorizedAccessException)) { Thread.Sleep(5000); }
        catch (Exception e)
        {
            if (args.Length == 0) MessageBox.Show(e.Message, "Recovery pending");
            else { Console.Error.WriteLine(e.Message); Environment.ExitCode = 1; }
            return;
        }
    }
}

// The same start as Virtual Desktop's Games tab, for games that ship their own Oculus plugin. Virtual Desktop starts such a
// game itself and loads its injector into it, which hands the game Virtual Desktop's Oculus runtime (Quest controllers,
// native recentre). A game started by hand never gets that, so load the same signed DLL into it ourselves.
const string VdInjector = @"C:\Program Files\Virtual Desktop Streamer\VirtualDesktop.Injector64.dll";

// Online games are never touched: loading a DLL into a game with anti-cheat can get the player banned.
// shortcut: name-based and only the game's own folder, so an anti-cheat that is named differently or sits above it is missed.
var antiCheat = new Regex(@"^(EasyAntiCheat|BattlEye|BEService|BEClient|BEDaisy|PnkBstr|npgg|xigncode|vgc\b|vgk|FACEIT|Ricochet|VRChat|start_protected_game)", RegexOptions.IgnoreCase);
var protectionScan = new EnumerationOptions
{
    RecurseSubdirectories = true, IgnoreInaccessible = false, AttributesToSkip = FileAttributes.ReparsePoint
};
bool HasAntiCheat(string dir)
{
    // A folder that cannot be read cannot be cleared, so the game is left alone.
    try { return Directory.EnumerateFileSystemEntries(dir, "*", protectionScan).Any(f => antiCheat.IsMatch(Path.GetFileName(f))); }
    catch (UnauthorizedAccessException e) { throw new InvalidOperationException("The game folder could not be checked for anti-cheat, so it was left untouched. " + e.Message); }
}
void RequireSafeFolder(string exe)
{
    if (HasAntiCheat(GameDir(exe)))
        throw new InvalidOperationException("Anti-cheat detected. Game left untouched: " + exe);
}

// Only the real injector: in Virtual Desktop's folder, not a link, validly signed by Virtual Desktop.
bool VdInjectorOk()
{
    try
    {
        if (!File.Exists(VdInjector) || new FileInfo(VdInjector).Attributes.HasFlag(FileAttributes.ReparsePoint)) return false;
#pragma warning disable SYSLIB0057 // no replacement reads a signature from a file; WinVerifyTrust above already proved it valid, this only names the signer
        return Native.TrustOk(VdInjector) && X509Certificate.CreateFromSignedFile(VdInjector).Subject.Contains("O=\"Virtual Desktop, Inc\"", StringComparison.Ordinal);
#pragma warning restore SYSLIB0057
    }
    catch { return false; }
}

// A game that ships its own 64-bit Oculus plugin accepts Virtual Desktop's Oculus runtime. Online games and a missing or unsigned injector fall back to the normal launch.
// Unreal keeps the plugin 7 folders down (Engine\Binaries\ThirdParty\Oculus\OVRPlugin\OVRPlugin\Win64), deeper than the usual scan.
var deepWalk = new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 9, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };
// A Unity game names the XR plugin that starts first in boot.config. One that starts OpenVR is an OpenVR game, whatever else it ships:
// many keep an unused OVRPlugin.dll from Oculus's integration package, and must not be sent to the Oculus runtime.
bool StartsOpenVr(string dir) => Directory.EnumerateFiles(dir, "boot.config", walk).Any(f =>
{
    try { return new FileInfo(f).Length < 65536 && File.ReadAllText(f).Contains("xrsdk-pre-init-library=XRSDKOpenVR", StringComparison.OrdinalIgnoreCase); }
    catch { return false; }
});
bool OculusNative(string exe)
{
    var dir = GameDir(exe);
    return Is64(exe) && Directory.EnumerateFiles(dir, "OVRPlugin.dll", deepWalk).Any(Is64) && !StartsOpenVr(dir) && !HasAntiCheat(dir) && VdInjectorOk();
}

// Steam sets SteamAppId and SteamGameId for the games it starts, and some games will not start properly without them.
// For a game inside a Steam library, read its id from Steam's own appmanifest file. Only set for the game's own process.
// shortcut: only games under steamapps\common; a game elsewhere gets no id.
string? SteamId(string exe)
{
    try
    {
        var m = Regex.Match(exe, @"^(?<lib>.*\\steamapps)\\common\\(?<game>[^\\]+)\\", RegexOptions.IgnoreCase);
        if (!m.Success) return null;
        var installDir = new Regex("\"installdir\"\\s+\"" + Regex.Escape(m.Groups["game"].Value) + "\"", RegexOptions.IgnoreCase);
        foreach (var acf in Directory.EnumerateFiles(m.Groups["lib"].Value, "appmanifest_*.acf"))
        {
            var id = Regex.Match(Path.GetFileName(acf), @"^appmanifest_(\d{1,10})\.acf$", RegexOptions.IgnoreCase).Groups[1];
            if (id.Success && installDir.IsMatch(File.ReadAllText(acf))) return id.Value;
        }
    }
    catch { } // no id is no worse than before
    return null;
}
void SetSteamIds(ProcessStartInfo psi, string exe)
{
    if (SteamId(exe) is not string id) return;
    psi.Environment["SteamAppId"] = id;
    psi.Environment["SteamGameId"] = id;
}

// Load the injector into every game process that starts from the game's folder, for 90 s after the launch. Steam games start
// through a stub exe and Steam, so the real game is a later process. Each process is looked at once, and only after its
// loader has started. The command line (--wait) also stays until the game has closed: nothing from it running for 15 s.
void InjectGameProcesses(string dir, bool untilClosed = false, CancellationToken stop = default)
{
    var prefix = dir.TrimEnd('\\') + @"\";
    var seen = new HashSet<int>();
    var injected = new HashSet<int>();
    var lastAlive = DateTime.Now;
    for (var end = DateTime.Now.AddSeconds(90); !stop.IsCancellationRequested && (DateTime.Now < end || (untilClosed && injected.Count > 0)); Thread.Sleep(100))
    {
        var all = Process.GetProcesses();
        foreach (var q in all)
        {
            try
            {
                if (seen.Contains(q.Id) || q.MainModule?.FileName is not string f) continue; // not readable yet: look again next time
                if (!f.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) || notGameExe.IsMatch(Path.GetFileName(f))) { seen.Add(q.Id); continue; }
                if (!q.Modules.Cast<ProcessModule>().Any(m => m.ModuleName.Equals("KERNEL32.DLL", StringComparison.OrdinalIgnoreCase))) continue;
                seen.Add(q.Id);
                if (Native.LoadDll(q.Id, VdInjector)) injected.Add(q.Id);
            }
            catch { }
        }
        if (injected.Any(id => all.Any(q => q.Id == id))) lastAlive = DateTime.Now;
        else if (injected.Count > 0 && DateTime.Now - lastAlive > TimeSpan.FromSeconds(15)) { foreach (var q in all) q.Dispose(); return; }
        foreach (var q in all) q.Dispose();
    }
}

// The ways to start a game, best first. "oculus": Virtual Desktop's own runtime injected (the Games tab's way, no file changed).
// "opencomposite": OpenVR calls become OpenXR (DLL swap, undone afterwards). "direct": a plain start with VDXR as the OpenXR runtime,
// only for a game with no openvr_api.dll to swap, since starting an OpenVR game plainly would start SteamVR.
List<string> PlanRoutes(string exe, bool forceOc)
{
    RequireSafeFolder(exe);
    if (forceOc) return new() { "opencomposite" };
    var plan = DefaultRoutes(exe);
    // This game's own route goes first, but only while the game can still use it.
    if (LoadRoutes().TryGetValue(exe, out var chosen) && Usable(exe, chosen)) { plan.Remove(chosen); plan.Insert(0, chosen); }
    return plan;
}
List<string> DefaultRoutes(string exe)
{
    var plan = new List<string>();
    if (OculusNative(exe)) plan.Add("oculus");
    plan.Add(NeedsOc(exe) ? "opencomposite" : "direct");
    return plan;
}
// A swap is possible for any game with the DLL; a plain start never is for an OpenVR-only game, since that would start SteamVR.
bool Usable(string exe, string route) => route == "opencomposite" ? GameDlls(exe).Any() : DefaultRoutes(exe).Contains(route) || route == "direct" && !NeedsOc(exe);
Dictionary<string, string> LoadRoutes() =>
    new(LoadJson<Dictionary<string, string>>(Path.Combine(Path.GetDirectoryName(store)!, "routes.json")), StringComparer.OrdinalIgnoreCase);
void SetRoute(string exe, string route)
{
    var routes = LoadRoutes();
    if (route == "auto") routes.Remove(exe);
    else
    {
        RequireSafeFolder(exe);
        if (!Usable(exe, route)) throw new InvalidOperationException("This game cannot be started that way: " + route);
        routes[exe] = route;
    }
    Directory.CreateDirectory(Path.GetDirectoryName(store)!);
    WriteAtomic(Path.Combine(Path.GetDirectoryName(store)!, "routes.json"), JsonSerializer.Serialize(routes));
}
string RouteName(string route) => route switch { "oculus" => "Virtual Desktop's Oculus runtime", "opencomposite" => "OpenComposite", _ => "a plain start with VDXR" };

// "oculus": start the game and load Virtual Desktop's injector into it. Returns the process we started (null when Steam did) and the watcher thread.
(Process? Started, Thread Watcher) StartOculus(string exe, string args, bool wait, CancellationToken stop)
{
    var gameDir = GameDir(exe);
    RestoreOc(exe); // an earlier OpenComposite swap would still be in the game folder
    Process? started = null;
    if (args == "" && SteamId(exe) is string steamId)
        Process.Start(new ProcessStartInfo("steam://rungameid/" + steamId) { UseShellExecute = true })?.Dispose(); // Steam starts it with the game's own launch options; the watcher finds the process by its folder
    else
    {
        var opsi = new ProcessStartInfo(exe, args) { UseShellExecute = false, WorkingDirectory = gameDir };
        // A pure Oculus game ignores this; one whose Oculus plugin speaks OpenXR (Unity) must not pick some other OpenXR runtime.
        if (File.Exists(Runtime)) opsi.Environment["XR_RUNTIME_JSON"] = Runtime;
        SetSteamIds(opsi, exe);
        started = Process.Start(opsi);
    }
    var watcher = new Thread(() => InjectGameProcesses(gameDir, untilClosed: wait, stop)) { IsBackground = true };
    watcher.Start();
    return (started, watcher);
}

// "opencomposite" (swapped) or "direct": start with the runtime forced to VDXR for this process only; the system-wide setting is untouched.
// Watcher is null when nothing needs restoring afterwards.
(Process? Started, Thread? Watcher) StartXr(string exe, string args, bool swapped, bool wait)
{
    var runtime = Is64(exe) ? Runtime : Runtime32;
    if (!File.Exists(runtime)) throw new FileNotFoundException("VDXR was not found. Install Virtual Desktop Streamer and try again.", runtime);
    if (swapped && GameRunning(GameDir(exe))) throw new InvalidOperationException("The game is already running. Close it, then launch it again.");
    if (swapped) ApplyOc(exe); else RestoreOc(exe);
    var psi = new ProcessStartInfo(exe, args) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(exe)! };
    psi.Environment["XR_RUNTIME_JSON"] = runtime;
    SetSteamIds(psi, exe);
    Process? p = null;
    bool viaSteam = false;
    try
    {
        // A Steam game started by hand can fail early (some mods only work when Steam starts them). Let Steam start it, with its own
        // launch options, but only when Virtual Desktop is already this bitness's active OpenXR runtime, since Steam cannot be given XR_RUNTIME_JSON.
        if (swapped && args == "" && SteamId(exe) is string sid && ActiveRuntimeIs(runtime, Is64(exe)))
        {
            Process.Start(new ProcessStartInfo("steam://rungameid/" + sid) { UseShellExecute = true })?.Dispose();
            viaSteam = true;
        }
        else p = Process.Start(psi);
    }
    catch { if (swapped) RestoreOc(exe); throw; } // the game never started, so leave its folder as it was
    if (!swapped || (p == null && !viaSteam)) return (p, null);
    var watcher = new Thread(() => RestoreWhenDone(exe, p)) { IsBackground = true };
    watcher.Start();
    return (p, watcher);
}

// Did the start work? "ok": something from the game folder was still running 20 s after it first appeared. "failed": it appeared and was
// gone within those 20 s (a Steam stub handing over to the real game gets 5 s). "unknown": nothing appeared in 60 s, so there is nothing
// to judge and no retry (Steam may be asking something, or the game is slow).
string WatchStart(string dir, Process? started)
{
    var begin = DateTime.Now; var lastAlive = begin; DateTime? first = started != null ? begin : null;
    for (; ; Thread.Sleep(500))
    {
        var now = DateTime.Now;
        bool alive = GameRunning(dir) || (started != null && !started.HasExited);
        if (alive) { first ??= now; lastAlive = now; if (now - first.Value >= TimeSpan.FromSeconds(20)) return "ok"; }
        else if (first == null) { if (now - begin > TimeSpan.FromSeconds(60)) return "unknown"; }
        else if (now - lastAlive > TimeSpan.FromSeconds(5)) return "failed";
    }
}

// Start a game. Without auto, the single best route is used, as before. With auto, each route in PlanRoutes is tried in turn: when a game
// closes right away, the swap is undone (or the injection stopped) and the next route starts at once. note reports each switch.
void Launch(string exe, string args = "", bool forceOc = false, bool wait = false, bool auto = false, Action<string>? note = null)
{
    exe = CheckExe(exe);
    if (!File.Exists(exe)) throw new FileNotFoundException("The game's exe was not found.", exe);
    var plan = PlanRoutes(exe, forceOc);
    var dir = GameDir(exe);
    if (GameRunning(dir)) throw new InvalidOperationException("The game is already running. Close it, then launch it again.");
    if (!auto)
    {
        Thread? single = plan[0] == "oculus" ? StartOculus(exe, args, wait, CancellationToken.None).Watcher : StartXr(exe, args, plan[0] == "opencomposite", wait).Watcher;
        if (wait) single?.Join(); // command line: stay until the game is closed and restored
        return;
    }
    string? lastError = null;
    for (int i = 0; i < plan.Count; i++)
    {
        if (i > 0)
        {
            RequireSafeFolder(exe);
            if (GameRunning(dir)) throw new InvalidOperationException("Game restarted. Retry cancelled.");
        }
        var cts = new CancellationTokenSource();
        Process? started; Thread? watcher = null; string? why = null;
        try
        {
            (started, watcher) = plan[i] switch
            {
                "oculus" => StartOculus(exe, args, wait, cts.Token),
                "opencomposite" => StartXr(exe, args, true, wait),
                _ => StartXr(exe, args, false, wait),
            };
            var result = WatchStart(dir, started);
            if (result != "failed")
            {
                // The first choice failed here and this one held: start with it next time. Failing to note that must not undo a running game.
                if (result == "ok" && i > 0) try { SetRoute(exe, plan[i]); } catch (Exception e) { note?.Invoke("Could not save the choice: " + e.Message); }
                if (wait) watcher?.Join();
                return;
            }
            why = "closed right away";
        }
        catch (Exception e) when (e is not FileNotFoundException) { why = "could not start (" + e.Message + ")"; lastError = e.Message; }
        // This route did not work: stop its injection, put the game folder back, then go on.
        cts.Cancel();
        if (plan[i] == "oculus") watcher?.Join();
        // Propagate the final failure. Never start another route after incomplete recovery.
        for (int tries = 0; tries < 10; tries++)
        {
            try { RestoreOc(exe); break; }
            catch (Exception e) when (tries < 9 && (e is IOException or UnauthorizedAccessException)) { Thread.Sleep(1000); }
        }
        var next = i + 1 < plan.Count ? plan[i + 1] : null;
        note?.Invoke(next != null ? $"The game {why} with {RouteName(plan[i])}. Trying {RouteName(next)}." : $"The game {why} with {RouteName(plan[i])}.");
    }
    // A route that never started has a reason the person needs (the window title alone loses it).
    if (lastError != null) throw new InvalidOperationException("The game did not start. Last error: " + lastError);
    throw new InvalidOperationException("The game closed right away with every way the launcher has: " + string.Join(", ", plan.Select(RouteName)) + ".");
}

// CLI: --launch [--oc] [--wait] [--auto] <exe> [args...] (--oc forces the swap, --wait stays until the game closes and restores, --auto tries the next route when a game closes right away)  |   --plan <exe>  |   --restore <exe>   |   --scan <folder>   |   --needs-oc <exe>   |   --oculus-native <exe>   |   --set-route <exe> oculus|opencomposite|direct|auto
if (args.Length >= 2 && args[0] is "--scan" or "--needs-oc" or "--oculus-native" or "--plan" or "--restore" or "--launch" or "--set-route")
{
    try
    {
        if (args[0] == "--scan") FindVrGames(args[1]).ForEach(Console.WriteLine);
        else if (args[0] == "--needs-oc") Console.WriteLine(NeedsOc(CheckExe(args[1])));
        else if (args[0] == "--oculus-native") Console.WriteLine(OculusNative(CheckExe(args[1])));
        else if (args[0] == "--plan") Console.WriteLine(string.Join(",", PlanRoutes(CheckExe(args[1]), false)));
        else if (args[0] == "--restore") RestoreOc(args[1]);
        else if (args[0] == "--set-route") SetRoute(CheckExe(args[1]), args.Length > 2 && args[2] is "oculus" or "opencomposite" or "direct" or "auto" ? args[2] : throw new ArgumentException("Use: --set-route <exe> oculus|opencomposite|direct|auto"));
        else
        {
            int i = 1; bool oc = false, wait = false, auto = false;
            while (i < args.Length && args[i] is "--oc" or "--wait" or "--auto") { var flag = args[i++]; if (flag == "--oc") oc = true; else if (flag == "--wait") wait = true; else auto = true; }
            var rest = args.Skip(i).ToArray();
            Launch(rest[0], string.Join(' ', rest.Skip(1)), oc, wait, auto, m => Console.Error.WriteLine(m));
        }
    }
    catch (Exception e) { Console.Error.WriteLine(e.Message); Environment.Exit(1); } // every command fails the same way: message on stderr, exit 1
    return;
}

using var single = new Mutex(true, @"Local\VdxrLauncher", out bool firstInstance);
if (!firstInstance) return; // two windows would overwrite each other's list

List<string> games = LoadJson<List<string>>(store).Where(ValidExe).Distinct().ToList();
// Finish recovery before enabling launch. CLI-only games may not be in the library.
var pendingDir = Path.Combine(Path.GetDirectoryName(store)!, "state");
var recover = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
var recoveryErrors = new List<string>();
if (Directory.Exists(pendingDir))
{
    foreach (var file in Directory.GetFiles(pendingDir, "*.pending"))
    {
        try
        {
            var entry = JsonSerializer.Deserialize<Journal>(File.ReadAllText(file)) ?? throw new JsonException();
            var exe = CheckExe(entry.Exe);
            if (!file.Equals(Pending(exe), StringComparison.OrdinalIgnoreCase)) throw new IOException("Unexpected recovery path");
            recover.Add(exe);
        }
        catch (Exception e) { recoveryErrors.Add(file + " - " + e.Message); }
    }
}
foreach (var game in recover.Concat(games).Distinct(StringComparer.OrdinalIgnoreCase))
{
    try
    {
        // Also support legacy swaps made before journals existed.
        if (File.Exists(Pending(game)) || (Directory.Exists(GameDir(game)) && GameDlls(game).Any(d => File.Exists(d + Bak))))
            RestoreOc(game);
    }
    catch (Exception e) { recoveryErrors.Add(game + " - " + e.Message); }
}
if (recoveryErrors.Count > 0) MessageBox.Show(string.Join(Environment.NewLine, recoveryErrors), "Recovery pending");
void Save()
{
    Directory.CreateDirectory(Path.GetDirectoryName(store)!);
    WriteAtomic(store, JsonSerializer.Serialize(games));
}

// The file dialog freezes on the default MTA thread, so the whole UI runs on an STA one.
var ui = new Thread(() =>
{
ApplicationConfiguration.Initialize();
// Midnight palette. shortcut: Segoe UI instead of Figtree, square corners; bundle Figtree and round panels if wanted.
Color Ink = ColorTranslator.FromHtml("#080D1F"), Night = ColorTranslator.FromHtml("#0F1730"), Dusk = ColorTranslator.FromHtml("#18224A"),
      Bone = ColorTranslator.FromHtml("#E8E4DA"), Ember = ColorTranslator.FromHtml("#E8765C"), Soot = ColorTranslator.FromHtml("#1A0E0B");
var form = new Form { Text = "VDXR Launcher", Width = 560, Height = 380, StartPosition = FormStartPosition.CenterScreen,
    BackColor = Ink, ForeColor = Bone, Font = new Font("Segoe UI", 10.5f), Padding = new Padding(8),
    Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath) }; // the icon built into the exe
var list = new ListBox { Dock = DockStyle.Fill, DataSource = games, BackColor = Night, ForeColor = Bone, BorderStyle = BorderStyle.None, ItemHeight = 28 };
var bar = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 46, Padding = new Padding(0, 8, 0, 0) };
var mist = ColorTranslator.FromHtml("#9AA3B5");
var title = new Label { Text = "Your VR games", Dock = DockStyle.Top, Height = 40, ForeColor = mist, Font = new Font("Segoe UI", 12f, FontStyle.Bold), TextAlign = ContentAlignment.MiddleLeft };
var empty = new Label { Text = "No games yet.\nClick Add folder and point to the folder where your VR games are.", ForeColor = mist, BackColor = Night, TextAlign = ContentAlignment.MiddleCenter, Dock = DockStyle.Fill };
// Resetting the data source clears the selection, so reselect (the new game after Add, the neighbour after Remove).
void Refresh(int select)
{
    list.DataSource = null; list.DataSource = games; ShowEmpty();
    if (games.Count > 0) list.SelectedIndex = Math.Clamp(select, 0, games.Count - 1);
}
void B(string t, EventHandler h, bool main = false)
{
    var b = new Button { Text = t, Width = main ? 150 : 110, Height = 32, FlatStyle = FlatStyle.Flat, BackColor = main ? Ember : Dusk, ForeColor = main ? Soot : Bone };
    b.FlatAppearance.BorderSize = 0; b.Click += h; bar.Controls.Add(b); }

B("Add folder...", async (_, _) =>
{
    using var d = new FolderBrowserDialog { Description = "Select the folder where your VR games are" };
    if (d.ShowDialog() != DialogResult.OK) return;
    List<string> hits;
    var path = d.SelectedPath;
    bar.Enabled = false; form.Text = "VDXR Launcher - scanning...";
    try { hits = await Task.Run(() => FindVrGames(path)); } // off the window thread, so a big folder cannot freeze it
    catch (Exception e) { MessageBox.Show(e.Message, "Add folder"); return; }
    finally { bar.Enabled = true; form.Text = "VDXR Launcher"; }
    var fresh = hits.Where(h => !games.Contains(h)).ToList();
    if (fresh.Count == 0) { MessageBox.Show(hits.Count == 0 ? "No VR games found in that folder." : "All games in that folder are already in the list.", "Add folder"); return; }
    games.AddRange(fresh); Save(); Refresh(games.Count - fresh.Count);
    MessageBox.Show($"Added {fresh.Count} VR game{(fresh.Count == 1 ? "" : "s")}.", "Add folder");
});
B("Add exe...", (_, _) =>
{
    using var d = new OpenFileDialog { Filter = "Game (*.exe)|*.exe" };
    if (d.ShowDialog() != DialogResult.OK) return;
    if (!ValidExe(d.FileName)) { MessageBox.Show("Pick an .exe on a local drive.", "Add exe"); return; }
    if (!games.Contains(d.FileName)) { games.Add(d.FileName); Save(); Refresh(games.Count - 1); }
});
B("Remove", (_, _) =>
{
    if (list.SelectedItem is not string s) return;
    try { RestoreOc(s); } catch (Exception e) { MessageBox.Show(e.Message, "Restore failed"); return; }
    int at = list.SelectedIndex;
    games.Remove(s); Save(); Refresh(at);
});
B("Launch in VR", async (_, _) =>
{
    if (list.SelectedItem is not string s) { MessageBox.Show("Select a game in the list first.", "Nothing selected"); return; }
    // Off the window thread: the launcher watches the game for a while, and tries the next way to start it if it closes right away.
    bar.Enabled = false; form.Text = "VDXR Launcher - starting...";
    try { await Task.Run(() => Launch(s, auto: true, note: m => form.BeginInvoke(() => form.Text = "VDXR Launcher - " + m))); }
    catch (Exception e) { MessageBox.Show(e.Message, "Launch failed"); }
    finally { bar.Enabled = true; form.Text = "VDXR Launcher"; }
}, main: true);
void ShowEmpty() => empty.Visible = games.Count == 0;
form.Controls.Add(empty);
form.Controls.Add(list);
form.Controls.Add(title);
form.Controls.Add(bar);
ShowEmpty();
Application.Run(form);
});
ui.SetApartmentState(ApartmentState.STA);
ui.Start();
ui.Join();

// Windows calls for the Games-tab style launch: check a file's signature, and load a DLL into a running process.
static class Native
{
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr VirtualAllocEx(IntPtr p, IntPtr addr, UIntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool VirtualFreeEx(IntPtr p, IntPtr addr, UIntPtr size, uint type);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteProcessMemory(IntPtr p, IntPtr addr, byte[] buf, UIntPtr n, out UIntPtr written);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr GetModuleHandleW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)] static extern IntPtr GetProcAddress(IntPtr module, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateRemoteThread(IntPtr p, IntPtr attr, UIntPtr stack, IntPtr start, IntPtr param, uint flags, out uint id);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeThread(IntPtr h, out uint code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    // Create thread, query, VM operation, VM read, VM write: the least that loading a DLL needs.
    const uint Access = 0x0002 | 0x0400 | 0x0008 | 0x0010 | 0x0020;

    // Loads the DLL into the process with LoadLibraryW. Returns true when Windows loaded it. 64-bit processes only.
    public static bool LoadDll(int pid, string dll)
    {
        var proc = OpenProcess(Access, false, pid);
        if (proc == IntPtr.Zero) return false;
        IntPtr mem = IntPtr.Zero, thread = IntPtr.Zero;
        try
        {
            var bytes = System.Text.Encoding.Unicode.GetBytes(dll + "\0");
            mem = VirtualAllocEx(proc, IntPtr.Zero, (UIntPtr)(uint)bytes.Length, 0x3000, 0x04); // reserve and commit, read/write
            if (mem == IntPtr.Zero || !WriteProcessMemory(proc, mem, bytes, (UIntPtr)(uint)bytes.Length, out _)) return false;
            var loadLibrary = GetProcAddress(GetModuleHandleW("kernel32.dll"), "LoadLibraryW"); // kernel32 sits at the same address in every process
            thread = CreateRemoteThread(proc, IntPtr.Zero, UIntPtr.Zero, loadLibrary, mem, 0, out _);
            if (thread == IntPtr.Zero) return false;
            if (WaitForSingleObject(thread, 8000) != 0) { mem = IntPtr.Zero; return false; } // timed out: the thread may still read the path, so leave that memory alone
            return GetExitCodeThread(thread, out var handle) && handle != 0;
        }
        finally
        {
            if (thread != IntPtr.Zero) CloseHandle(thread);
            if (mem != IntPtr.Zero) VirtualFreeEx(proc, mem, UIntPtr.Zero, 0x8000);
            CloseHandle(proc);
        }
    }

    [DllImport("wintrust.dll", CharSet = CharSet.Unicode)] static extern int WinVerifyTrust(IntPtr hwnd, ref Guid action, ref TrustData data);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct TrustFile { public int Size; public string Path; public IntPtr File, Subject; }
    [StructLayout(LayoutKind.Sequential)]
    struct TrustData
    {
        public int Size; public IntPtr PolicyData, SipData; public int UiChoice, RevocationChecks, UnionChoice; public IntPtr FileInfo;
        public int StateAction; public IntPtr StateData, Url; public int ProvFlags, UiContext; public IntPtr SignatureSettings;
    }

    // True when Windows says the file has a valid signature that matches its contents (no network, no revocation lookup).
    public static bool TrustOk(string path)
    {
        var file = new TrustFile { Size = Marshal.SizeOf<TrustFile>(), Path = path };
        var filePtr = Marshal.AllocHGlobal(Marshal.SizeOf<TrustFile>());
        try
        {
            Marshal.StructureToPtr(file, filePtr, false);
            var data = new TrustData { Size = Marshal.SizeOf<TrustData>(), UiChoice = 2, UnionChoice = 1, FileInfo = filePtr }; // no UI, a file
            var action = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE"); // WINTRUST_ACTION_GENERIC_VERIFY_V2
            return WinVerifyTrust(new IntPtr(-1), ref action, ref data) == 0;
        }
        finally { Marshal.DestroyStructure<TrustFile>(filePtr); Marshal.FreeHGlobal(filePtr); } // destroy frees the path string copied in above
    }
}

record Swap(string Path, string Original, string Replacement);
record Journal(string Exe, List<Swap> Changes);
