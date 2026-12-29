// Entry: Velopack's install hooks first, one instance per user session, then the floating panel with
// its tray icon and global shortcut. Settings the panel keeps live in %LOCALAPPDATA%\Deepfall\Data.
using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using Hardcodet.Wpf.TaskbarNotification;
using Microsoft.Win32;
using Velopack;
using Ui = Wpf.Ui.Controls;

namespace Deepfall
{
    static class Program
    {
        // Never persist the choice. Close all writers before cleanup, while this
        // process still owns the single-instance mutex.
        public static Action? AfterExit;
        [STAThread]
        static void Main()
        {
            // Uninstall removes the install folder and this install's sign-in entry only; the data folder stays, as the Mac keeps the
            // user's choices, and so does the runtime another copy may share (the settings say where it is). The trial's pass goes
            // with a build that has the trial: without it, the pass is another copy's.
            VelopackApp.Build().OnAfterInstallFastCallback(_ => Autostart.FirstInstall())
                .OnBeforeUninstallFastCallback(_ => { Autostart.Release(); if (Maker.Relay.Length > 0) Native.DeleteSecret(Maker.Trial.Target); }).Run();
            using var single = new Mutex(true, @"Local\Deepfall.Panel", out var first);
            using var show = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\Deepfall.Show");
            if (!first) { show.Set(); return; }
            Directory.CreateDirectory(Paths.Data);
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            Look.Apply(app, Theme.IsDark(Prefs.Load().Theme, Look.AppsUseLightTheme()));
            app.Startup += (_, __) => new PanelWindow(show).Boot();
            app.Run();
            AfterExit?.Invoke();
        }
    }

    // Start at sign-in through the user's own Run key: no service, no scheduled task, no elevation.
    static class Autostart
    {
        const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run";
        const string Registration = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\" + Paths.PackId;
        static string Exe => Assembly.GetEntryAssembly()!.Location;
        public static bool On { get { using var k = Registry.CurrentUser.OpenSubKey(Key); return k?.GetValue("Deepfall") is string; } }
        // Velopack's install; a portable copy, run from wherever it was unpacked, never adds itself to sign-in.
        public static bool Installed => string.Equals(Exe, Path.Combine(Paths.InstallRoot, "current", "Deepfall.exe"), StringComparison.OrdinalIgnoreCase)
            && !File.Exists(Path.Combine(Paths.InstallRoot, ".portable"));
        // Velopack invokes this before registering a new install, including a silent one.
        // Seed only a fresh install. The Run key itself still changes on first launch.
        public static void FirstInstall()
        {
            if (!Installed || File.Exists(Paths.Prefs)) return;
            using var old = Registry.CurrentUser.OpenSubKey(Registration);
            if (old == null) Seed(true);
        }
        // 0.21–0.28 would enable sign-in on a missing panel.json. A portable cleanup
        // leaves this older installation in place. Keep only its off switch.
        public static void KeepLegacyOff()
        {
            if (On || File.Exists(Paths.Prefs)) return;
            using var install = Registry.CurrentUser.OpenSubKey(Registration);
            if (!string.Equals(install?.GetValue("InstallLocation") as string, Paths.InstallRoot, StringComparison.OrdinalIgnoreCase)
                || !Version.TryParse(install?.GetValue("DisplayVersion") as string, out var v)
                || v < new Version(0, 21, 0) || v > new Version(0, 28, 0) || v >= new Version(Updates.Version)) return;
            var exe = Path.Combine(Paths.InstallRoot, "current", "Deepfall.exe");
            if (!File.Exists(exe) || File.Exists(Path.Combine(Paths.InstallRoot, ".portable"))) return;
            Cleanup.Check(exe);
            var app = AssemblyName.GetAssemblyName(exe);
            if (app.Name == "Deepfall" && app.Version.ToString(3) == v.ToString()) Seed(false);
        }
        static void Seed(bool on)
        {
            Cleanup.Check(Paths.Prefs);
            Directory.CreateDirectory(Paths.Data);
            using var file = new StreamWriter(new FileStream(Paths.Prefs, FileMode.CreateNew, FileAccess.Write));
            // Older readers treat an omitted language as Chinese, not the system default.
            file.Write(Newtonsoft.Json.JsonConvert.SerializeObject(new { Language = Lang.Follow, StartAtSignIn = on }));
        }
        public static void Release() { using var k = Registry.CurrentUser.CreateSubKey(Key); if (k.GetValue("Deepfall") as string == "\"" + Exe + "\"") k.DeleteValue("Deepfall", false); }
        public static void Set(bool on)
        {
            using var k = Registry.CurrentUser.CreateSubKey(Key);
            if (on) k.SetValue("Deepfall", "\"" + Exe + "\""); else k.DeleteValue("Deepfall", false);
        }
    }

    // One global shortcut through RegisterHotKey (default Alt+Space): only the key-down message, no polling or hook.
    sealed class Hotkey : IDisposable
    {
        readonly HwndSource window = new HwndSource(new HwndSourceParameters("Deepfall hotkey") { ParentWindow = new IntPtr(-3) });
        public event Action? Pressed;
        public event Action? External;
        public event Action? MousePress;
        public bool Watch(bool on, bool mouseOnly = false) => Native.WatchInput(on ? window.Handle : IntPtr.Zero, mouseOnly);
        public Hotkey() => window.AddHook((IntPtr h, int msg, IntPtr w, IntPtr l, ref bool handled) => {
            if (msg == 0x0312 && w == (IntPtr)1) { Pressed?.Invoke(); handled = true; }
            if (msg == 0xff && Native.ExternalInput(l, out var press)) { if (press) MousePress?.Invoke(); External?.Invoke(); }
            return IntPtr.Zero;
        });
        public bool Register(string gesture)
        {
            Native.UnregisterHotKey(window.Handle, 1);
            if (!Valid(gesture) || !(new KeyGestureConverter().ConvertFromInvariantString(gesture) is KeyGesture g)) return false;
            uint mods = Native.ModNoRepeat;
            if (g.Modifiers.HasFlag(ModifierKeys.Alt)) mods |= Native.ModAlt;
            if (g.Modifiers.HasFlag(ModifierKeys.Control)) mods |= Native.ModControl;
            if (g.Modifiers.HasFlag(ModifierKeys.Shift)) mods |= Native.ModShift;
            if (g.Modifiers.HasFlag(ModifierKeys.Windows)) mods |= Native.ModWin;
            return Native.RegisterHotKey(window.Handle, 1, mods, (uint)KeyInterop.VirtualKeyFromKey(g.Key));
        }
        public static bool Valid(string gesture) { try { return new KeyGestureConverter().ConvertFromInvariantString(gesture) is KeyGesture; } catch { return false; } }
        public void Dispose() { Native.UnregisterHotKey(window.Handle, 1); window.Dispose(); }
    }

    // Velopack's own check, download and apply-and-restart. The feed URL is set at build time; none in the source.
    static class Updates
    {
        static readonly string Feed = Build.Given("Feed");
        static UpdateInfo? ready;
        public static bool Pending => ready != null;
        public static string Version => Assembly.GetExecutingAssembly().GetName().Version.ToString(3);
        public static async Task<FormattableString> Check()
        {
            if (Feed == "") return $"这个版本没有配置更新源。";
            var manager = new UpdateManager(Feed);
            if (!manager.IsInstalled) return $"直接运行的副本不自动更新，请用安装包安装。";
            var info = await manager.CheckForUpdatesAsync();
            if (info == null) return $"已经是最新版 {manager.CurrentVersion}。";
            await manager.DownloadUpdatesAsync(info);
            ready = info;
            return $"新版 {info.TargetFullRelease.Version} 下载好了，手上没事时自动重启安装。";
        }
        // Only when no task runs and the panel is down; Velopack ends whatever still runs from the old folder.
        public static void Apply(Host host)
        {
            var target = ready!.TargetFullRelease;
            ready = null;
            host.Stop();
            new UpdateManager(Feed).ApplyUpdatesAndRestart(target);
        }
    }

    // The same short menu from the tray and from a right click on the pet, in the same Fluent style as the rest; tasks'
    // items are grey when no task can use them. Everything else lives in the settings window. Its words are put on again as
    // it opens, in the language in use then.
    static class Menus
    {
        public static ContextMenu Build(PanelWindow panel)
        {
            MenuItem Item(string text, Ui.SymbolRegular symbol, Action click)
            {
                var item = new MenuItem { Header = Lang.Of(text), Tag = text, Icon = Look.Icon(symbol) };
                item.Click += (_, __) => click();
                return item;
            }
            var guide = new MenuItem { Tag = "这次只教我：圈出来，你自己点", IsCheckable = true };
            guide.Click += (_, __) => panel.ToggleGuide();
            var resume = Item("继续任务", Ui.SymbolRegular.Play24, panel.Continue);
            var stop = Item("停止当前任务", Ui.SymbolRegular.RecordStop24, panel.StopTask);
            string? saveId = null;
            var save = Item("这次没做好", Ui.SymbolRegular.Save24, () => panel.SaveRecord(saveId));
            var read = Item("查看回复", Ui.SymbolRegular.Document24, panel.ReadReply);
            var look = Item("", Ui.SymbolRegular.Emoji24, panel.ToggleLook);
            var quick = new MenuItem { Tag = "模型与大小" };
            MenuItem Choice(string label, string key, bool selected)
            {
                var row = new MenuItem { Header = label, IsChecked = selected };
                row.Click += (_, __) => panel.ChooseQuick(key);
                return row;
            }
            var menu = new ContextMenu { FontFamily = Look.Font, MinWidth = 200 };
            foreach (var i in new object[] { Item("显示或收起小窗", Ui.SymbolRegular.Window24, () => panel.Toggle(false)), Item(Pet.Glance, Ui.SymbolRegular.Eye24, panel.Glance),
                guide, read, save, new Separator(), resume, stop, new Separator(), look, quick,
                Item("设置…", Ui.SymbolRegular.Settings24, () => panel.OpenSettings(null)), Item("重启后台", Ui.SymbolRegular.ArrowClockwise24, panel.RestartHost), new Separator(),
                Item("退出 Deepfall", Ui.SymbolRegular.Power24, panel.Quit) })
                menu.Items.Add(i);
            menu.Opened += (_, __) =>
            {
                quick.Items.Clear();
                foreach (var row in panel.Choices)
                    if ((string?)row["label"] is string label && (string?)row["key"] is string key)
                        quick.Items.Add(Choice(label, key, (bool?)row["checked"] == true));
                if (quick.Items.Count == 0) quick.Items.Add(Item("连接模型…", Ui.SymbolRegular.Settings24, () => panel.OpenSettings("account")));
                quick.Items.Add(new Separator());
                foreach (var (prefix, title, sizes) in PanelWindow.Sizes)
                {
                    var group = new MenuItem { Header = Lang.Of(title) };
                    foreach (var size in sizes)
                        group.Items.Add(Choice(Lang.Of(size.name), prefix + size.key, size.key == (prefix == "pet." ? panel.PetSize : panel.BarSize)));
                    quick.Items.Add(group);
                }
                guide.IsChecked = panel.Teaching;
                saveId = panel.SaveId;
                save.Visibility = saveId == null ? Visibility.Collapsed : Visibility.Visible;
                read.Visibility = panel.HasReply ? Visibility.Visible : Visibility.Collapsed;
                (resume.IsEnabled, stop.IsEnabled, look.Tag) = (panel.CanContinue, panel.CanStop, panel.PetOn ? "切回极简胶囊" : "开启桌宠蓝铃");
                foreach (var i in menu.Items.OfType<MenuItem>()) i.Header = Lang.Of((string)i.Tag);
            };
            return menu;
        }
    }

    sealed class Tray : IDisposable
    {
        readonly TaskbarIcon icon;
        public Tray(PanelWindow panel)
        {
            var menu = Menus.Build(panel);
            System.Drawing.Icon? image;
            try { image = System.Drawing.Icon.ExtractAssociatedIcon(Assembly.GetEntryAssembly()!.Location); } catch { image = System.Drawing.SystemIcons.Application; }
            icon = new TaskbarIcon { Icon = image, ToolTipText = "Deepfall", ContextMenu = menu, MenuActivation = PopupActivationMode.RightClick, NoLeftClickDelay = true };
            icon.TrayLeftMouseUp += (_, __) => panel.Toggle(false);
        }
        public void Dispose() => icon.Dispose();
    }
}
