using System.Diagnostics;
using System.Text.Json;

const string Runtime = @"C:\Program Files\Virtual Desktop Streamer\OpenXR\virtualdesktop-openxr.json";
var store = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "VdxrLauncher", "games.json");

var ocDll = Path.Combine(AppContext.BaseDirectory, "opencomposite", "openvr_api.dll");
const string Bak = ".vdxr-bak";

IEnumerable<string> GameDlls(string exe) => Directory.EnumerateFiles(Path.GetDirectoryName(exe)!, "openvr_api.dll", SearchOption.AllDirectories);

bool Is64(string dll)
{
    try { using var f = File.OpenRead(dll); using var r = new BinaryReader(f); f.Position = 0x3C; f.Position = r.ReadInt32() + 4; return r.ReadUInt16() == 0x8664; }
    catch { return false; }
}

// Swap each 64-bit openvr_api.dll for OpenComposite's, keeping the original beside it. Safe to repeat.
// shortcut: 64-bit only (only the x64 DLL is bundled), add the x86 one from the README link for 32-bit games.
void ApplyOc(string exe)
{
    if (!File.Exists(ocDll)) throw new FileNotFoundException("OpenComposite DLL is missing next to the app.", ocDll);
    var ocBytes = File.ReadAllBytes(ocDll);
    int n = 0;
    foreach (var dll in GameDlls(exe).Where(Is64))
    {
        n++;
        if (File.ReadAllBytes(dll).AsSpan().SequenceEqual(ocBytes)) continue; // already swapped
        File.Copy(dll, dll + Bak, true); // a differing DLL is an original (or a game update), so refresh the backup
        File.Copy(ocDll, dll, true);
    }
    if (n == 0) throw new InvalidOperationException("No 64-bit openvr_api.dll found in the game folder. 32-bit OpenVR games are not supported yet.");
}

void RestoreOc(string exe)
{
    foreach (var dll in GameDlls(exe).Where(d => File.Exists(d + Bak))) File.Move(dll + Bak, dll, true);
}

// Launch with the runtime forced to VDXR for this process only; the system-wide setting is untouched.
void Launch(string exe, string args = "", bool oc = false)
{
    if (!File.Exists(Runtime)) throw new FileNotFoundException("Can't find VDXR. Install Virtual Desktop Streamer, then try again.", Runtime);
    if (!File.Exists(exe)) throw new FileNotFoundException("That game's exe has moved or been deleted.", exe);
    if (oc) ApplyOc(exe);
    var psi = new ProcessStartInfo(exe, args) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(exe)! };
    psi.Environment["XR_RUNTIME_JSON"] = Runtime;
    Process.Start(psi);
}

// CLI: --launch [--oc] <exe> [args...]   |   --restore <exe>
if (args.Length >= 2 && args[0] == "--restore") { RestoreOc(args[1]); return; }
if (args.Length >= 2 && args[0] == "--launch")
{
    bool oc = args[1] == "--oc";
    var rest = args.Skip(oc ? 2 : 1).ToArray();
    try { Launch(rest[0], string.Join(' ', rest.Skip(1)), oc); }
    catch (Exception e) { Console.Error.WriteLine(e.Message); Environment.Exit(1); }
    return;
}

List<string> games = File.Exists(store) ? JsonSerializer.Deserialize<List<string>>(File.ReadAllText(store)) ?? new() : new();
// OpenComposite flags live in their own file so a games.json from an older build still loads.
var ocStore = Path.Combine(Path.GetDirectoryName(store)!, "opencomposite.json");
HashSet<string> ocGames = File.Exists(ocStore) ? JsonSerializer.Deserialize<HashSet<string>>(File.ReadAllText(ocStore)) ?? new() : new();
void Save()
{
    Directory.CreateDirectory(Path.GetDirectoryName(store)!);
    File.WriteAllText(store, JsonSerializer.Serialize(games));
    File.WriteAllText(ocStore, JsonSerializer.Serialize(ocGames));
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
var list = new ListBox { Dock = DockStyle.Fill, DataSource = games, BackColor = Night, ForeColor = Bone, BorderStyle = BorderStyle.None, ItemHeight = 28, FormattingEnabled = true };
list.Format += (_, e) => e.Value = e.ListItem is string g && ocGames.Contains(g) ? g + "   (OpenComposite)" : e.ListItem;
var ocBox = new CheckBox { Text = "SteamVR (OpenVR) game: use OpenComposite", Dock = DockStyle.Bottom, Height = 30, ForeColor = Bone };
bool syncing = false;
list.SelectedIndexChanged += (_, _) => { syncing = true; ocBox.Checked = list.SelectedItem is string g && ocGames.Contains(g); syncing = false; };
ocBox.CheckedChanged += (_, _) =>
{
    if (syncing || list.SelectedItem is not string g) return;
    if (ocBox.Checked) ocGames.Add(g);
    else { ocGames.Remove(g); try { RestoreOc(g); } catch (Exception e) { MessageBox.Show(e.Message, "Restore failed"); } }
    Save(); list.Invalidate();
};
var bar = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 46, Padding = new Padding(0, 8, 0, 0) };
var mist = ColorTranslator.FromHtml("#9AA3B5");
var title = new Label { Text = "Pick a game. I'll point it at your Quest.", Dock = DockStyle.Top, Height = 40, ForeColor = Mist(), Font = new Font("Segoe UI", 12f, FontStyle.Bold), TextAlign = ContentAlignment.MiddleLeft };
var empty = new Label { Text = "Nothing here yet.\nHit Add game and point me at a VR game's exe.", ForeColor = mist, BackColor = Night, TextAlign = ContentAlignment.MiddleCenter, Dock = DockStyle.Fill };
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

B("Add game...", (_, _) =>
{
    using var d = new OpenFileDialog { Filter = "Game (*.exe)|*.exe" };
    if (d.ShowDialog() == DialogResult.OK && !games.Contains(d.FileName)) { games.Add(d.FileName); Save(); Refresh(games.Count - 1); }
});
B("Remove", (_, _) =>
{
    if (list.SelectedItem is not string s) return;
    try { RestoreOc(s); } catch (Exception e) { MessageBox.Show(e.Message, "Restore failed"); return; }
    int at = list.SelectedIndex;
    games.Remove(s); ocGames.Remove(s); Save(); Refresh(at);
});
B("Launch in VR", (_, _) =>
{
    if (list.SelectedItem is not string s) { MessageBox.Show("Click a game in the list first.", "Nothing selected"); return; }
    try { Launch(s, "", ocGames.Contains(s)); } catch (Exception e) { MessageBox.Show(e.Message, "That didn't launch"); }
}, main: true);
void ShowEmpty() => empty.Visible = games.Count == 0;
Color Mist() => mist;
form.Controls.Add(empty);
form.Controls.Add(list);
form.Controls.Add(title);
form.Controls.Add(ocBox);
form.Controls.Add(bar);
ShowEmpty();
Application.Run(form);
});
ui.SetApartmentState(ApartmentState.STA);
ui.Start();
ui.Join();
