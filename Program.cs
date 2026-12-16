using System.Diagnostics;
using System.Text.Json;

const string Runtime = @"C:\Program Files\Virtual Desktop Streamer\OpenXR\virtualdesktop-openxr.json";
var store = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "VdxrLauncher", "games.json");

var ocDll = Path.Combine(AppContext.BaseDirectory, "opencomposite", "openvr_api.dll");
const string Bak = ".vdxr-bak";
// Pinned: only this exact OpenComposite build is ever copied into a game, so a swapped file next to the app is refused.
const string OcSha256 = "51fbb2a198b67756618c2a948a9b85c328459527401f6e9b116215bc2724ad33";

// Only absolute, local .exe paths are accepted, whether they come from the list file or the command line.
string CheckExe(string exe)
{
    if (!Path.IsPathRooted(exe) || exe.StartsWith(@"\\") || !exe.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
        throw new ArgumentException("Not a local game exe: " + exe);
    return Path.GetFullPath(exe);
}
bool ValidExe(string exe) { try { CheckExe(exe); return true; } catch { return false; } }

bool IsOc(byte[] dll) => dll.AsSpan().IndexOf("OpenComposite"u8) >= 0;

// A bad or half-written file must not stop the app opening: keep it as .bad and start empty.
T LoadJson<T>(string path) where T : new()
{
    try { return File.Exists(path) ? JsonSerializer.Deserialize<T>(File.ReadAllText(path)) ?? new T() : new T(); }
    catch { File.Move(path, path + ".bad", true); return new T(); }
}
void WriteAtomic(string path, string text) { File.WriteAllText(path + ".tmp", text); File.Move(path + ".tmp", path, true); }

// Never follow junctions or symlinks: a link planted in a game folder must not redirect the DLL swap (or a scan) elsewhere.
var walk = new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 6, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };

IEnumerable<string> GameDlls(string exe) => Directory.EnumerateFiles(Path.GetDirectoryName(exe)!, "openvr_api.dll", walk);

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

bool Is64(string dll)
{
    try { using var f = File.OpenRead(dll); using var r = new BinaryReader(f); f.Position = 0x3C; f.Position = r.ReadInt32() + 4; return r.ReadUInt16() == 0x8664; }
    catch { return false; }
}

// Swap each 64-bit openvr_api.dll for OpenComposite's, keeping the original beside it. Safe to repeat.
// shortcut: 64-bit only (only the x64 DLL is bundled), add the x86 one from the README link for 32-bit games.
void ApplyOc(string exe)
{
    exe = CheckExe(exe);
    if (!File.Exists(ocDll)) throw new FileNotFoundException("OpenComposite DLL is missing next to the app.", ocDll);
    var ocBytes = File.ReadAllBytes(ocDll);
    if (!Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(ocBytes)).Equals(OcSha256, StringComparison.OrdinalIgnoreCase))
        throw new InvalidOperationException("The OpenComposite DLL next to the app is not the expected build, so it was not used.");
    int n = 0;
    foreach (var dll in GameDlls(exe).Where(Is64))
    {
        n++;
        var cur = File.ReadAllBytes(dll);
        if (cur.AsSpan().SequenceEqual(ocBytes)) continue; // already swapped
        // Back up only a real original (or a game update). An older OpenComposite build must never overwrite the backup.
        if (!IsOc(cur)) File.Copy(dll, dll + Bak, true);
        File.WriteAllBytes(dll, ocBytes); // the bytes that were hashed, not a second read of the file
    }
    if (n == 0) throw new InvalidOperationException("No 64-bit openvr_api.dll found in the game folder. 32-bit OpenVR games are not supported yet.");
}

void RestoreOc(string exe)
{
    exe = CheckExe(exe);
    foreach (var dll in GameDlls(exe).Where(d => File.Exists(d + Bak))) File.Move(dll + Bak, dll, true);
}

// A SteamVR-only game: has a 64-bit openvr_api.dll and no OpenXR or Oculus path of its own.
// shortcut: judged by file names only, so a game that ships both but defaults to OpenVR is left unswapped.
string[] otherXr = { "openxr_loader.dll", "OculusXRPlugin.dll", "UnityOpenXR.dll" };
bool NeedsOc(string exe)
{
    var dir = Path.GetDirectoryName(exe)!;
    bool hasOpenVr = GameDlls(exe).Any(Is64);
    bool hasOther = Directory.EnumerateFiles(dir, "*.dll", walk).Any(f => otherXr.Contains(Path.GetFileName(f), StringComparer.OrdinalIgnoreCase));
    return hasOpenVr && !hasOther;
}

// Launch with the runtime forced to VDXR for this process only; the system-wide setting is untouched.
// OpenComposite is applied automatically to SteamVR-only games, and any earlier swap is undone for the rest.
void Launch(string exe, string args = "", bool forceOc = false)
{
    if (!File.Exists(Runtime)) throw new FileNotFoundException("VDXR was not found. Install Virtual Desktop Streamer and try again.", Runtime);
    exe = CheckExe(exe);
    if (!File.Exists(exe)) throw new FileNotFoundException("The game's exe was not found.", exe);
    if (forceOc || NeedsOc(exe)) ApplyOc(exe); else RestoreOc(exe);
    var psi = new ProcessStartInfo(exe, args) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(exe)! };
    psi.Environment["XR_RUNTIME_JSON"] = Runtime;
    Process.Start(psi);
}

// CLI: --launch [--oc] <exe> [args...] (--oc forces the swap)  |   --restore <exe>   |   --scan <folder>   |   --needs-oc <exe>
if (args.Length >= 2 && args[0] == "--scan") { FindVrGames(args[1]).ForEach(Console.WriteLine); return; }
if (args.Length >= 2 && args[0] == "--needs-oc") { Console.WriteLine(NeedsOc(CheckExe(args[1]))); return; }
if (args.Length >= 2 && args[0] == "--restore") { RestoreOc(args[1]); return; }
if (args.Length >= 2 && args[0] == "--launch")
{
    bool oc = args[1] == "--oc";
    var rest = args.Skip(oc ? 2 : 1).ToArray();
    try { Launch(rest[0], string.Join(' ', rest.Skip(1)), oc); }
    catch (Exception e) { Console.Error.WriteLine(e.Message); Environment.Exit(1); }
    return;
}

using var single = new Mutex(true, @"Local\VdxrLauncher", out bool firstInstance);
if (!firstInstance) return; // two windows would overwrite each other's list

List<string> games = LoadJson<List<string>>(store).Where(ValidExe).Distinct().ToList();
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
    BackColor = Ink, ForeColor = Bone, Font = new Font("Segoe UI", 10.5f), Padding = new Padding(8) };
var list = new ListBox { Dock = DockStyle.Fill, DataSource = games, BackColor = Night, ForeColor = Bone, BorderStyle = BorderStyle.None, ItemHeight = 28 };
var bar = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 46, Padding = new Padding(0, 8, 0, 0) };
var mist = ColorTranslator.FromHtml("#9AA3B5");
var title = new Label { Text = "Your VR games", Dock = DockStyle.Top, Height = 40, ForeColor = Mist(), Font = new Font("Segoe UI", 12f, FontStyle.Bold), TextAlign = ContentAlignment.MiddleLeft };
var empty = new Label { Text = "No games yet.\nClick Add folder and point to the folder where your VR games are.", ForeColor = mist, BackColor = Night, TextAlign = ContentAlignment.MiddleCenter, Dock = DockStyle.Fill };
// Resetting the data source clears the selection, so reselect (the new game after Add, the neighbour after Remove).
void Refresh(int select)
{
    list.DataSource = null; list.DataSource = games; ShowEmpty();
    if (games.Count > 0) list.SelectedIndex = Math.Clamp(select, 0, games.Count - 1);
}
Button B(string t, EventHandler h, bool main = false)
{
    var b = new Button { Text = t, Width = main ? 150 : 110, Height = 32, FlatStyle = FlatStyle.Flat, BackColor = main ? Ember : Dusk, ForeColor = main ? Soot : Bone };
    b.FlatAppearance.BorderSize = 0; b.Click += h; bar.Controls.Add(b); return b; }

B("Add folder...", (_, _) =>
{
    using var d = new FolderBrowserDialog { Description = "Select the folder where your VR games are" };
    if (d.ShowDialog() != DialogResult.OK) return;
    List<string> hits;
    try { hits = FindVrGames(d.SelectedPath); } catch (Exception e) { MessageBox.Show(e.Message, "Add folder"); return; }
    var fresh = hits.Where(h => !games.Contains(h)).ToList();
    if (fresh.Count == 0) { MessageBox.Show(hits.Count == 0 ? "No VR games found in that folder." : "All games in that folder are already in the list.", "Add folder"); return; }
    games.AddRange(fresh); Save(); Refresh(games.Count - fresh.Count);
    MessageBox.Show($"Added {fresh.Count} VR game{(fresh.Count == 1 ? "" : "s")}.", "Add folder");
});
B("Add exe...", (_, _) =>
{
    using var d = new OpenFileDialog { Filter = "Game (*.exe)|*.exe" };
    if (d.ShowDialog() == DialogResult.OK && !games.Contains(d.FileName)) { games.Add(d.FileName); Save(); Refresh(games.Count - 1); }
});
B("Remove", (_, _) =>
{
    if (list.SelectedItem is not string s) return;
    try { RestoreOc(s); } catch (Exception e) { MessageBox.Show(e.Message, "Restore failed"); return; }
    int at = list.SelectedIndex;
    games.Remove(s); Save(); Refresh(at);
});
B("Launch in VR", (_, _) =>
{
    if (list.SelectedItem is not string s) { MessageBox.Show("Select a game in the list first.", "Nothing selected"); return; }
    try { Launch(s); } catch (Exception e) { MessageBox.Show(e.Message, "Launch failed"); }
}, main: true);
void ShowEmpty() => empty.Visible = games.Count == 0;
Color Mist() => mist;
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
