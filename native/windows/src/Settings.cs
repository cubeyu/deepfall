// Settings and the first-start guide in one window: shortcut and start at sign-in, the model and its key,
// the block list picked from DSH's own app catalog, the theme and pointer animations, and about/update/uninstall.
// Windows 11's own window (Mica, round corners, a title bar in the theme) with a side list of pages and cards, as on the Mac.
// The pieces at the end put their words into the language in use, so what they are given here is the Chinese.
using System;
using System.Diagnostics;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using Newtonsoft.Json.Linq;
using Ui = Wpf.Ui.Controls;

namespace Deepfall
{
    sealed class Settings : Ui.FluentWindow
    {
        readonly PanelWindow panel;
        readonly ListBox nav = new ListBox { Margin = new Thickness(12, 4, 8, 12), BorderThickness = new Thickness(0), Background = Brushes.Transparent, ItemContainerStyle = Pill(typeof(ListBoxItem), ListBoxItem.IsSelectedProperty, 8) };
        readonly ContentControl page = new ContentControl();
        readonly Ui.TextBox hotkey = new Ui.TextBox { IsReadOnly = true, Width = 180, ClearButtonEnabled = false, TextAlignment = TextAlignment.Center, Cursor = Cursors.Hand };
        readonly Ui.ToggleSwitch autostart = new Ui.ToggleSwitch(), animations = new Ui.ToggleSwitch(), borrow = new Ui.ToggleSwitch();
        readonly TextBlock account = Note("");
        readonly Ui.InfoBar welcome = new Ui.InfoBar { Title = Lang.Of("欢迎使用 Deepfall"), Message = Lang.Of("先挑一家模型连上：填好 Key 点「验证并保存」，之后按唤醒快捷键呼出小窗，说话或打字都行。截图、读到的内容、指令和说话的录音，会发给你连上的模型公司或你自己填的地址；其余的，Deepfall 不往外发。"),
            IsOpen = true, IsClosable = false, Severity = Ui.InfoBarSeverity.Informational, Margin = new Thickness(0, 0, 0, 12) };
        readonly Ui.PasswordBox key = new Ui.PasswordBox { Margin = new Thickness(0, 12, 0, 12) };
        // The maker shown: the one picked here, else the one in use. Its words, links and key box are drawn when it changes.
        readonly (string choice, RadioButton button)[] makers = Segments("maker", Maker.All.GroupBy(m => m.Id).Select(g => (g.Key, g.First().Name)).ToArray()),
            sources = Segments("source", ("DEEPFALL_KIMI_API_KEY", "国内（kimi.com）"), ("DEEPFALL_KIMI_INTL_API_KEY", "海外（kimi.ai）")),
            levels = Segments("thinking", ("auto", "自动"), ("off", "关闭"), ("low", "低"), ("medium", "中"), ("high", "高"));
        readonly TextBlock inUse = Small(""), thinkingNote = Small(""), makerAbout = Small(""), hears = Note(""), tagline = new TextBlock { Opacity = 0.7, Margin = new Thickness(14, 0, 0, 0) };
        readonly StackPanel links = Row();
        readonly Border sourceTrack;
        readonly Ui.CardControl makerCard, thinkingCard;
        Maker? picked, drawn;
        // The invite code: its card on top of the first start's page, and the one in the key's place when the trial is picked.
        readonly Ui.Card invite, trialCard, keyCard, customCard;
        readonly TextBlock trialTitle = new TextBlock { FontSize = 14, TextWrapping = TextWrapping.Wrap }, trialStatus = Small("");
        readonly (string choice, RadioButton button)[] trialModels = Segments("trial", (PanelWindow.Sol, "GPT-6.2 Sol"), ("gpt-6.3-astra", "GPT-6.3 Astra"));
        readonly StackPanel trialPicker;
        readonly Ui.TextBox code, first;
        readonly Ui.Button trade, leave;
        // The user's own address: what is typed, and what of the stored one was last put in the boxes. A host from before it has no
        // word of it, and it is not offered; beside the first start's cards only by a line below the key.
        readonly Ui.TextBox url = new Ui.TextBox { PlaceholderText = "https://api.example.com/v1" }, model = new Ui.TextBox { PlaceholderText = Lang.Of("照服务商写的填") };
        readonly Ui.PasswordBox secret = new Ui.PasswordBox();
        readonly Ui.Button remove, byHand;
        (string? url, string? model) filled;
        string? sent;
        bool customizable = Maker.Custom.Stored;
        // The check of a key or an invite code under way, and whose it is; one for all of these windows, as closing one or opening
        // another is no change of mind. Another maker picked, a skip, a deletion or a newer check ends it unsaved.
        static int asking;
        static Maker? checking;
        public bool Connecting => checking != null || code.Text.Length > 0 || first.Text.Length > 0 || picked != null && picked != Maker.Of(panel.Vendor);
        int Check(Maker? m) { checking = m; panel.Unqueue(); return ++asking; }
        bool picking;   // a click that has just been taken as another maker's
        // The runtime's preparation (or a failure to start) as the status line has it, with cancel and retry.
        readonly TextBlock prep = Note(""), prepAbout = Small("");
        readonly Ui.CardControl prepCard, connection;
        readonly StackPanel blocked = new StackPanel(), found = new StackPanel();
        readonly Ui.TextBox search = new Ui.TextBox { PlaceholderText = Lang.Of("输入应用名，如 计算器、记事本"), Icon = Look.Icon(Ui.SymbolRegular.Search24), Height = 36, VerticalContentAlignment = VerticalAlignment.Center };
        readonly Ui.InfoBar note = new Ui.InfoBar { IsOpen = false, IsClosable = true, Severity = Ui.InfoBarSeverity.Informational, Margin = new Thickness(28, 0, 28, 16) };
        // The theme as three segments in one track: follow Windows, light, dark; the pet's and the panel's sizes the same way (#618).
        readonly (string choice, RadioButton button)[] themes = Segments("theme", (Theme.Follow, "跟随系统"), (Theme.Light, "浅色"), (Theme.Dark, "深色")),
            petSizes = Segments("pet", ("small", "小"), ("standard", "标准"), ("large", "大")), barSizes = Segments("bar", ("compact", "紧凑"), ("standard", "标准"), ("large", "宽大")),
            // Named the same whatever the language, so a wrong choice can always be undone.
            languages = Segments("language", (Lang.Follow, "跟随系统 / Follow system"), (Lang.Chinese, "中文"), (Lang.English, "English"));
        string? asked;
        // The look: which one, whether it moves, where its pictures come from; an import running keeps its staging folder.
        readonly (string choice, RadioButton button)[] firstLooks = Segments("appearance", ("bluebell", "桌宠蓝铃"), ("capsule", "极简胶囊"));
        readonly ComboBox looks = new ComboBox { MinWidth = 200 };
        readonly Ui.ToggleSwitch motion = new Ui.ToggleSwitch();
        readonly TextBlock source = Small("");
        readonly Ui.Button drop;
        static bool importing;
        bool filling;
        // The office extension's card. An install runs on when this window closes, one per panel; the timer redraws it.
        readonly TextBlock officeNote = Note("");
        readonly Ui.Button officeAct;
        readonly System.Windows.Threading.DispatcherTimer officeTick = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        static System.Threading.CancellationTokenSource? officeStop;
        static FormattableString? officeLine;

        public Settings(PanelWindow panel)
        {
            this.panel = panel;
            Title = Lang.Of("Deepfall 设置"); Width = 840; Height = 520; MinWidth = 720; MinHeight = 480;
            WindowStartupLocation = WindowStartupLocation.CenterScreen; ResizeMode = ResizeMode.CanMinimize;
            ExtendsContentIntoTitleBar = true; WindowBackdropType = Ui.WindowBackdropType.Mica; WindowCornerPreference = Ui.WindowCornerPreference.Round;
            FontFamily = Look.Font;
            TextOptions.SetTextFormattingMode(this, TextFormattingMode.Ideal);
            hotkey.PreviewKeyDown += (_, e) =>
            {
                var k = e.Key == Key.System ? e.SystemKey : e.Key;
                e.Handled = true;
                if (k is Key.LeftAlt or Key.RightAlt or Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin) return;
                var gesture = string.Join("+", new[] { (ModifierKeys.Control, "Ctrl"), (ModifierKeys.Alt, "Alt"), (ModifierKeys.Shift, "Shift"), (ModifierKeys.Windows, "Windows") }
                    .Where(m => Keyboard.Modifiers.HasFlag(m.Item1)).Select(m => m.Item2).Concat(new[] { k.ToString() }));
                Say(Hotkey.Valid(gesture) && panel.SetHotkey(gesture) ? $"唤醒快捷键改成了 {gesture}。" : (FormattableString)$"{gesture} 用不了（要带 Ctrl 或 Alt，且没被别的程序占用）。");
                hotkey.Text = panel.HotkeyText;
            };
            autostart.Click += (_, __) => panel.SetAutostart(autostart.IsChecked == true);
            autostart.IsEnabled = Autostart.Installed;   // the Run entry is the installed app's: a portable copy never writes it
            animations.Click += (_, __) => panel.Send(new { action = animations.IsChecked == true ? "animations-on" : "animations-off" });
            borrow.Click += (_, __) => panel.Send(new { action = borrow.IsChecked == true ? "mouse-on" : "mouse-off" });
            search.KeyDown += (_, e) => { if (e.Key == Key.Enter) Find(); };
            looks.SelectionChanged += (_, __) => { if (!filling && looks.SelectedItem is ComboBoxItem { Tag: string look } && look != panel.Appearance) panel.SetLook(look); };
            motion.Click += (_, __) => panel.Motion = motion.IsChecked == true;
            drop = Act("删除这个皮肤", DropSkin);
            officeAct = Act("一键安装", () => Office(panel, false), true);
            officeTick.Tick += (_, __) => OfficeState();
            Closed += (_, __) => officeTick.Stop();
            var officeCard = Card(Ui.SymbolRegular.DocumentEdit24, "办公文档直编（Word / Excel / PPT）", "默认在后台安装。装好后，你点名的 Word、表格和演示文稿可以直接在文件里批量修改，一次改完更准。下载约 35 MB，占用约 110 MB，安装版和便携版共用，普通卸载时保留", officeAct);
            ((StackPanel)officeCard.Header!).Children.Add(officeNote);
            foreach (var (choice, button) in themes) button.Checked += (_, __) => { if (choice != panel.ThemeChoice) panel.SetTheme(choice); };
            foreach (var (choice, button) in petSizes) button.Checked += (_, __) => { if (choice != panel.PetSize) panel.PetSize = choice; };
            foreach (var (choice, button) in barSizes) button.Checked += (_, __) => { if (choice != panel.BarSize) panel.BarSize = choice; };
            // After the click is over: this window goes, another in the new language takes its place.
            foreach (var (choice, button) in languages) button.Checked += (_, __) => { if (choice != panel.LanguageChoice) Dispatcher.BeginInvoke(new Action(() => panel.SetLanguage(choice))); };

            Page("general", "常规", Ui.SymbolRegular.Settings24,
                Card(Ui.SymbolRegular.Keyboard24, "唤醒快捷键", "点一下右边的框，再按新组合，要带 Ctrl 或 Alt", hotkey),
                Card(Ui.SymbolRegular.Power24, "登录 Windows 时自动启动", Autostart.Installed ? "开机后 Deepfall 在托盘待命，按快捷键就能叫出小窗" : "便携版不写入开机启动项，要开机自启请用安装版", autostart),
                Card(Ui.SymbolRegular.LocalLanguage24, "语言 / Language", null, Track(languages)));
            foreach (var (choice, button) in makers) button.Checked += (_, __) => { if (choice != drawn?.Id || Unread) { Pick(Maker.Of(choice)!); picking = true; Dispatcher.BeginInvoke(new Action(() => picking = false)); } };
            foreach (var (_, button) in makers)
            {
                // Every click is a choice, one on the maker shown too: what the host last said may be from before the last click.
                button.Click += (_, __) => { if (!picking) Pick(drawn!); };
            }
            foreach (var (choice, button) in sources) button.Checked += (_, __) => { if (choice != drawn?.Env) Pick(Maker.All.First(m => m.Env == choice)); };
            // A key half typed keeps its maker on screen whatever the host says meanwhile.
            key.PasswordChanged += (_, __) => { if (key.Password.Length > 0) picked = drawn; };
            makerCard = Card(Ui.SymbolRegular.BrainCircuit24, "用哪家的模型", null, Track(makers));
            ((StackPanel)makerCard.Header!).Children.Add(inUse);
            foreach (var (choice, button) in levels) button.Checked += (_, __) => { if (choice != (string?)panel.State["thinking"]) panel.Think(choice); };
            thinkingCard = Card(Ui.SymbolRegular.Lightbulb24, "思考等级", null, Track(levels));
            ((StackPanel)thinkingCard.Header!).Children.Add(thinkingNote);
            sourceTrack = Track(sources);
            (sourceTrack.HorizontalAlignment, sourceTrack.Margin) = (HorizontalAlignment.Left, new Thickness(0, 12, 0, 0));
            byHand = Act("都不是？自己填接口地址", () => Pick(Maker.Custom));
            (byHand.Appearance, byHand.FontSize, byHand.Padding, byHand.Margin, byHand.BorderThickness) = (Ui.ControlAppearance.Transparent, 12, new Thickness(8, 4, 8, 4), new Thickness(-8, 8, 0, -8), new Thickness(0));
            keyCard = new Ui.Card { Margin = new Thickness(0, 0, 0, 4), Content = Stack(
                Header("API Key", null), makerAbout, Small("只存进 Windows 凭据管理器，不写文件"), sourceTrack, key,
                Row(Act("验证并保存", async () => await SaveKey(), true), Act("删除密钥", DropKey), links), byHand) };
            foreach (var (choice, button) in trialModels) button.Click += (_, __) => { if (choice != panel.TrialModel) panel.PickTrial(choice); };
            trialPicker = Stack(Row(new TextBlock { Text = Lang.Of("试用模型"), Margin = new Thickness(0, 0, 12, 0) }, Track(trialModels)),
                Small("共用试用余额和时间限制。Astra 消耗额度更快。"));
            trialPicker.Margin = new Thickness(0, 8, 0, 0);
            (invite, first, _) = Invite(Header("有邀请码吗？", "选好模型，填上邀请码就能试用，不用自己申请 Key。"),
                Act("没有，用自己的 Key", () => { Check(null); Say($""); first!.Text = ""; invite!.Visibility = Visibility.Collapsed; welcome.Visibility = Visibility.Visible; Model(); }));
            leave = Act("退出试用", Leave);
            remove = Act("删除这个接口", Remove);
            var tryRow = Row(Act("试连并保存", Try, true), remove);
            tryRow.Margin = new Thickness(0, 12, 0, 0);
            customCard = new Ui.Card { Margin = new Thickness(0, 0, 0, 4), Content = Stack(Header("兼容 OpenAI 的接口", Maker.Custom.About),
                Small("型号要能看图、会调工具。试连会真发几个很小的请求。通了才存进 Windows 凭据管理器，然后自动重启后台，当前对话会结束。"),
                Field("接口地址", url), Field("型号名", model), Field("API Key", secret), tryRow) };
            // As with a key: half typed, it keeps its card on screen.
            // Typing on ends a try of what was there before; a key once tried goes with its address.
            void Typed() { picked = drawn; if (panel.Own != null) panel.Own = (url.Text, model.Text); if (checking == Maker.Custom) { Check(null); Say($""); } }
            url.TextChanged += (_, __) => { if (!filling) { Typed(); if (sent != null && sent != url.Text.Trim()) (secret.Password, sent) = ("", null); } Hint(); };
            model.TextChanged += (_, __) => { if (!filling) Typed(); };
            secret.PasswordChanged += (_, __) => { if (!filling) Typed(); };
            foreach (var box in new Control[] { url, model, secret }) box.KeyDown += (_, e) => { if (e.Key == Key.Enter) _ = Try(); };
            (trialCard, code, trade) = Invite(Stack(trialTitle, trialStatus), leave);
            code.TextChanged += (_, __) => { if (code.Text.Length > 0) picked = drawn; };
            prepCard = Card(Ui.SymbolRegular.ArrowDownload24, "运行环境与后台", null,
                Row(Act("取消", panel.CancelPrepare), Act("重试", panel.RestartHost)));
            ((StackPanel)prepCard.Header!).Children.Add(prepAbout);
            ((StackPanel)prepCard.Header!).Children.Add(prep);
            connection = Card(Ui.SymbolRegular.PlugConnected24, "连接状态", null, account);
            if (panel.FirstSetup)
            {
                var capsule = new Border { CornerRadius = new CornerRadius(13), Padding = new Thickness(8, 4, 8, 4),
                    Child = Row(Look.Use(new TextBlock { Text = Lang.Of("输入指令"), FontSize = 12, Margin = new Thickness(0, 0, 6, 0) }, TextBlock.ForegroundProperty, Look.Dim),
                        Look.Use(Look.Icon(Ui.SymbolRegular.Mic24, 13), Control.ForegroundProperty, Look.Dim)) };
                capsule.SetResourceReference(Border.BackgroundProperty, Look.Card);
                foreach (var (choice, button) in firstLooks)
                {
                    var label = (string)button.Content;
                    System.Windows.Automation.AutomationProperties.SetName(button, label);
                    button.Padding = new Thickness(8, 5, 8, 5);
                    button.Content = Row(choice == "bluebell" ? new Image { Source = new System.Windows.Media.Imaging.BitmapImage(new Uri("pack://application:,,,/Bluebell.png")), Height = 50 } : (UIElement)capsule,
                        new TextBlock { Text = label, Margin = new Thickness(8, 0, 0, 0) });
                    button.Click += (_, __) => { if (choice != panel.Appearance) panel.SetLook(choice); };
                }
            }
            Page("account", "模型", Ui.SymbolRegular.BrainCircuit24,
                panel.FirstSetup ? Stack(Subtitle("桌面形象"), new Viewbox { Child = Track(firstLooks),
                    StretchDirection = StretchDirection.DownOnly, HorizontalAlignment = HorizontalAlignment.Left }) : null,
                invite, welcome, prepCard, makerCard, trialCard, thinkingCard, keyCard, customCard, connection);
            var find = Act("查找", Find, true);
            find.Height = 36;
            find.Margin = new Thickness(8, 0, 0, 0);
            var searchRow = new DockPanel { Margin = new Thickness(0, 4, 0, 8) };
            DockPanel.SetDock(find, Dock.Right);
            searchRow.Children.Add(find);
            searchRow.Children.Add(search);
            Page("blocklist", "禁止名单", Ui.SymbolRegular.HandLeft24,
                Subtitle("名单里的应用 Deepfall 一律不碰"), new Ui.Card { Content = blocked, Padding = new Thickness(16, 8, 16, 8) },
                Subtitle("添加应用"), Note("从电脑上的应用里挑，名字与 Windows 显示的一致。"), searchRow, found);
            var voiceCard = Card(Ui.SymbolRegular.Mic24, "语音", "点麦克风或按唤醒快捷键开始连续听，停顿约 1.5 秒自动发送；没有麦克风时直接打字", null);
            ((StackPanel)voiceCard.Header!).Children.Add(hears);
            Page("experience", "体验", Ui.SymbolRegular.Sparkle24,
                Card(Ui.SymbolRegular.Emoji24, "桌面形象", "蓝铃住在桌面右下角，点它打字、拖它挪地方，拖到左右或上边会躲起来探头；右键是菜单。输入条和回复贴着它弹出", looks),
                Card(Ui.SymbolRegular.ResizeLarge24, "桌宠大小", "立刻生效；极简胶囊下换回蓝铃或皮肤后按这个大小显示", Track(petSizes)),
                Card(Ui.SymbolRegular.TextFontSize24, "悬浮条大小", "输入条和回复整体放大或收紧，立刻生效", Track(barSizes)),
                Card(Ui.SymbolRegular.Play24, "动起来", "关掉只留静止的一帧；锁屏、睡眠、全屏和 Windows 关掉动画效果时也会自动停下", motion),
                new Ui.CardControl { Icon = Look.Icon(Ui.SymbolRegular.FolderAdd24, 20), Header = Stack(new TextBlock { Text = Lang.Of("皮肤"), FontSize = 14 }, source), Content = Row(drop, Act("导入皮肤文件夹…", ImportSkin)),
                    Margin = new Thickness(0, 0, 0, 4), Padding = new Thickness(16, 14, 16, 14) },
                Card(Ui.SymbolRegular.DarkTheme24, "外观主题", "跟随系统时随 Windows 自动切换", Track(themes)),
                Card(Ui.SymbolRegular.CursorClick24, "后台点不动时，借用我的鼠标", "先把窗口切到前面，还不行才借用键鼠。你一动就停，停手几秒后继续。", borrow),
                Card(Ui.SymbolRegular.CursorClick24, "操作时显示窗口边框和光标动画", "操作软件时窗口边缘亮起边框、光标飞到要点的地方；关掉后只静态标出位置", animations),
                voiceCard, officeCard);
            var about = new Ui.Card { Margin = new Thickness(0, 0, 0, 4), Content = Row(Look.Whale(28), Stack(
                new TextBlock { Text = "Deepfall " + Updates.Version + " for Windows", FontSize = 16, FontWeight = FontWeights.SemiBold, Margin = new Thickness(14, 0, 0, 2) },
                tagline)) };
            Page("about", "关于", Ui.SymbolRegular.Info24, about,
                Card(Ui.SymbolRegular.ArrowSync24, "检查更新", null, Act("检查更新", async () => { Say($"正在检查…"); try { Say(await Updates.Check()); } catch (Exception e) { Say($"没检查成：{e.Message}"); } })),
                Card(Ui.SymbolRegular.Folder24, "数据文件夹", "设置、禁止名单和小本子都在这里", Act("打开", () => Open(Paths.Data))),
                Card(Ui.SymbolRegular.Delete24, "卸载", null, Autostart.Installed
                    ? Row(Act("普通卸载", () => Open("ms-settings:appsfeatures"), true), Act("全部卸载…", RemoveAll))
                    : Row(Act("退出并打开文件夹", () => { Open(Paths.PortableFolder); panel.Quit(); }, true), Act("清除本机数据…", RemoveAll))));

            nav.SelectionChanged += (_, __) => { if (nav.SelectedItem is ListBoxItem { Tag: UIElement p }) { page.Content = p; key.Password = ""; Empty(); Say($""); } };
            var side = new DockPanel();
            var brand = Row(Look.Whale(18), new TextBlock { Text = "Deepfall", FontSize = 15, FontWeight = FontWeights.SemiBold, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            brand.Margin = new Thickness(26, 6, 0, 14);
            DockPanel.SetDock(brand, Dock.Top);
            side.Children.Add(brand);
            side.Children.Add(nav);
            var right = new DockPanel();
            DockPanel.SetDock(note, Dock.Bottom);
            right.Children.Add(note);
            right.Children.Add(new ScrollViewer { Content = page, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(28, 0, 28, 20) });
            var body = new Grid();
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(232) });
            body.ColumnDefinitions.Add(new ColumnDefinition());
            Grid.SetColumn(right, 1);
            body.Children.Add(side);
            body.Children.Add(right);
            var title = new Ui.TitleBar { Title = Title, ShowMaximize = false, CanMaximize = false };
            var root = new DockPanel();
            DockPanel.SetDock(title, Dock.Top);
            root.Children.Add(title);
            root.Children.Add(body);
            Content = root;
        }

        // `before` is the window this one replaces in another language: it opens exactly there, with the first start's guide as it was.
        public void Show(string? tab, Settings? before = null)
        {
            welcome.Visibility = tab == "account" && !Maker.All.Any(m => m.Stored) ? Visibility.Visible : Visibility.Collapsed;
            // The invite code is asked for first; the way with a key follows once it is skipped.
            invite.Visibility = welcome.Visibility == Visibility.Visible && Maker.Relay.Length > 0 && panel.Own == null ? Visibility.Visible : Visibility.Collapsed;
            if (invite.Visibility == Visibility.Visible) welcome.Visibility = Visibility.Collapsed;
            if (before != null)
            {
                (invite.Visibility, welcome.Visibility, WindowStartupLocation) = (before.invite.Visibility, before.welcome.Visibility, WindowStartupLocation.Manual);
                if (Native.GetWindowRect(new WindowInteropHelper(before).Handle, out var at))
                    Native.SetWindowPos(new WindowInteropHelper(this).EnsureHandle(), IntPtr.Zero, at.Left, at.Top, 0, 0, 0x0001 | 0x0004 | 0x0010);
            }
            if (tab != null || nav.SelectedItem == null) nav.SelectedItem = nav.Items.Cast<ListBoxItem>().First(t => (string)((FrameworkElement)t.Tag).Tag == (tab ?? "general"));
            picked = null;
            // Back where the address is to be filled in, with what was typed of it.
            if (panel.Own is var (at0, name0) && panel.Vendor == null) { (picked, filling) = (Maker.Custom, true); (url.Text, model.Text) = (at0, name0); filling = false; }
            Refresh();
            if (panel.Queued) Say(PanelWindow.Later);
            Show();
            if (picked != null) { UpdateLayout(); customCard.BringIntoView(); }
            if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
            Activate();
        }

        public void Prep() { prep.Text = Lang.T(panel.Prep); prepCard.Visibility = panel.Prep == null ? Visibility.Collapsed : Visibility.Visible; OfficeState(); }

        public void Refresh()
        {
            Prep();
            hotkey.Text = panel.HotkeyText;
            autostart.IsChecked = Autostart.Installed && Autostart.On;
            animations.IsChecked = panel.Animations;
            borrow.IsChecked = panel.MouseAllowed;
            if (panel.FirstSetup) foreach (var (choice, button) in firstLooks) button.IsChecked = choice == panel.Appearance;
            foreach (var (choice, button) in themes) button.IsChecked = choice == panel.ThemeChoice;
            foreach (var (choice, button) in petSizes) button.IsChecked = choice == panel.PetSize;
            foreach (var (choice, button) in barSizes) button.IsChecked = choice == panel.BarSize;
            foreach (var (choice, button) in languages) button.IsChecked = choice == panel.LanguageChoice;
            Model();
            filling = true;
            looks.Items.Clear();
            foreach (var (tag, label) in new[] { ("bluebell", Lang.Of("蓝铃（默认）")), ("capsule", Lang.Of("极简胶囊")) }.Concat(Shelf.List(importing: importing).Select(s => ("skin:" + s[0], s[1]))))
                looks.Items.Add(new ComboBoxItem { Content = label, Tag = tag });
            looks.SelectedItem = looks.Items.Cast<ComboBoxItem>().FirstOrDefault(i => (string)i.Tag == panel.Appearance) ?? looks.Items[1];
            filling = false;
            motion.IsChecked = panel.Motion;
            var m = Shelf.Folder(panel.Appearance) is string dir ? Skin.Manifest(dir) : null;
            source.Text = Lang.T(m == null ? $"极简胶囊不读任何图片。可导入含 skin.json、社区 pet.json 或一张 PNG 的文件夹，只读图片，不运行任何东西"
                : (FormattableString)$"来源：{(string?)m["author"] ?? Lang.Of("未提供")}　许可：{Lang.Of((string?)m["license"] ?? "未提供")}");
            drop.Visibility = panel.Appearance.StartsWith("skin:") ? Visibility.Visible : Visibility.Collapsed;
            OfficeState();
            Apps(blocked, panel.Blocked, "移出", a => panel.Send(new { action = "unblock", text = a.ToString() }), "名单是空的：除了 Deepfall 自己，所有应用都可以操作。");
            Rows();
        }

        // The model page and the lines elsewhere that name the maker in use.
        void Model()
        {
            var m = panel.OneMaker ? Maker.All[0] : picked ?? Maker.Of(panel.Vendor ?? panel.Wanted) ?? (panel.Trial != null ? Maker.Trial : Maker.All.FirstOrDefault(x => x.Stored && (x.Own || panel.State.Count == 0))) ?? Maker.All[0];
            var unread = Unread;
            if (m != drawn)
            {
                // A key typed for one maker never goes to another, nor does a code stay behind.
                drawn = m;
                key.Password = code.Text = first.Text = ""; Empty();
                Say($"");
                key.PlaceholderText = Lang.T($"粘贴 {m.Name} 的 Key（Ctrl+V）");
                makerAbout.Text = Lang.Of(m.About);
                links.Children.Clear();
                foreach (var (text, url) in m.Links) links.Children.Add(new Ui.HyperlinkButton { Content = Lang.Of(text), NavigateUri = url });
            }
            // The trial has no key to paste: a code goes there, and what is left of it.
            bool trial = m == Maker.Trial, custom = m == Maker.Custom;
            var note = panel.Trial?["note"] != null;
            (keyCard.Visibility, trialCard.Visibility) = (trial || custom || unread ? Visibility.Collapsed : Visibility.Visible, trial ? Visibility.Visible : Visibility.Collapsed);
            customCard.Visibility = custom && !unread ? Visibility.Visible : Visibility.Collapsed;
            remove.Visibility = Maker.Custom.Stored ? Visibility.Visible : Visibility.Collapsed;
            // The boxes follow what is stored, never over what is being typed.
            var kept = Maker.Kept();
            if (filled != (kept?.url, kept?.model)) { filled = (kept?.url, kept?.model); filling = true; (url.Text, model.Text) = (filled.url ?? "", filled.model ?? ""); filling = false; }
            Hint();
            trialTitle.Text = Lang.Of(m.Stored ? "试用" : m.About);
            trialStatus.Text = Lang.T(Trial.Status(panel.Trial));
            trialStatus.Visibility = trialStatus.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            code.PlaceholderText = Lang.Of(m.Stored ? "换一个新码" : "邀请码");
            (trade.Content, trade.Appearance) = (Lang.Of(m.Stored ? "保存" : "开始试用"), m.Stored ? Ui.ControlAppearance.Secondary : Ui.ControlAppearance.Primary);
            leave.Visibility = m.Stored ? Visibility.Visible : Visibility.Collapsed;
            if (trial || m.Stored) invite.Visibility = welcome.Visibility = Visibility.Collapsed;   // the one asks for the same code, the other tells of a key and of nobody in between; neither is news once there is a key
            // One picker, either beside the first code or beside the existing trial and its balance.
            var card = trial ? trialCard : invite;
            if (trialPicker.Parent != card.Content)
            {
                (trialPicker.Parent as StackPanel)?.Children.Remove(trialPicker);
                ((StackPanel)card.Content).Children.Insert(1, trialPicker);
            }
            foreach (var (choice, button) in trialModels) button.IsChecked = choice == panel.TrialModel;
            prepAbout.Text = Lang.Of(trial && m.Stored ? "第一次打开要联网下载约 173 MB（运行环境和 DeepSeek 官方后台引擎），装好后长期复用"
                : "第一次打开要联网下载约 173 MB（运行环境和 DeepSeek 官方后台引擎），装好后长期复用；下载时可以先填 Key");
            makerCard.Visibility = panel.OneMaker ? Visibility.Collapsed : Visibility.Visible;
            sourceTrack.Visibility = m.Id == "kimi" ? Visibility.Visible : Visibility.Collapsed;
            // More of them in the same room, so each a little narrower.
            if (panel.State.Count > 0) customizable = panel.State.ContainsKey("custom");
            var fresh = welcome.Visibility == Visibility.Visible;
            byHand.Visibility = fresh && (customizable || panel.State.Count == 0) ? Visibility.Visible : Visibility.Collapsed;
            var offered = invite.Visibility != Visibility.Visible && (custom || customizable && !fresh);
            var shown = makers.Length - (offered ? 0 : 1);
            foreach (var (choice, button) in makers)
            {
                button.Visibility = offered || choice != "custom" ? Visibility.Visible : Visibility.Collapsed;
                (button.MinWidth, button.Padding) = shown < 5 ? (76, new Thickness(14, 5, 14, 5)) : shown == 5 ? (56, new Thickness(10, 5, 10, 5)) : (48, new Thickness(8, 5, 8, 5));
                button.IsChecked = !unread && choice == m.Id;
            }
            foreach (var (choice, button) in sources) button.IsChecked = choice == m.Env;
            // Kimi's other membership, when only that one has a key.
            var other = m.Stored ? null : Maker.All.FirstOrDefault(x => x.Id == m.Id && x.Stored);
            inUse.Text = unread ? Lang.Of("没读出你上次选的是哪家，点一下要用的那家。") : panel.Vendor == m.Id ? Lang.T(other != null ? $"现在用的是{other.Place}那把。填好{m.Place}的 Key 就换过去。" : (FormattableString)$"正在用 {panel.ModelName}") : Lang.Of(trial ? m.Stored && !note ? "试用开好了" : "填好邀请码就能用" : custom && !m.Stored ? "填好下面三样，试通了就能用" : Ready(m) ? "Key 已存好" : "填好 Key 就能用");
            // The levels are those of the model in use, so they show beside that maker only; an older host names none.
            var has = (panel.State["levels"] as JArray)?.Select(l => (string?)l).ToArray() ?? new string?[0];
            thinkingCard.Visibility = has.Length > 0 && panel.Vendor == m.Id ? Visibility.Visible : Visibility.Collapsed;
            foreach (var (choice, button) in levels) (button.Visibility, button.IsChecked) = (has.Contains(choice) ? Visibility.Visible : Visibility.Collapsed, choice == (string?)panel.State["thinking"]);
            thinkingNote.Text = Lang.Of(has.Contains("auto") ? "默认自动。每件事先想一步，接着直接做，做久了再想。切换会开启新对话。" : "默认是低，这家的模型关不掉思考。切换会开启新对话。");
            var now = Maker.Of(panel.Vendor);
            connection.Visibility = note ? Visibility.Collapsed : Visibility.Visible;   // the trial's own card says why already
            account.Text = now == null ? Lang.Of(unread ? "还没连上模型。" : trial && m.Stored ? "试用开好了，后台起来就能用。" : Maker.All.Any(x => x.Stored && (x.Own || x == Maker.Custom && panel.State.Count == 0)) ? "Key 已存好，后台起来就能用。" : "还没连上模型。")
                : !now.Own ? Lang.T($"已连接：{Lang.Of(now.Name)}，{panel.ModelName}") : Lang.T($"已连接：{now.Name}，{(now.Id == "deepseek" && (string?)panel.State["provider"] == "deepseek-account" ? Lang.Of("本机登录") : now.Stored ? Lang.Of("专用 API Key（存在 Windows 凭据管理器）") : (string?)panel.State["provider"] ?? Lang.Of("本机登录"))}");
            hears.Text = Lang.T(panel.Hears != null ? $"说话由 {Maker.Of(panel.Hears == "trial" ? "openai" : panel.Hears)?.Name} 识别。" : panel.Deaf ? panel.NoSpeech : null);
            hears.Visibility = hears.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            tagline.Text = Lang.T(panel.ModelName is string name ? $"用 {name} 操作你眼前的电脑" : (FormattableString)$"操作你眼前的电脑");
        }
        // The host could not read which was picked: none is shown as picked until one is.
        bool Unread => picked == null && panel.Vendor == "";
        // Its key is there, or DeepSeek's own sign-in, which only the host knows.
        bool Ready(Maker m) => m.Stored || m == Maker.All[0] && (bool?)panel.Model(m.Id)?["ready"] == true;
        // A maker with a key is used from the click on; one without shows where its key goes.
        void Pick(Maker m)
        {
            picked = m;
            if (checking != null && checking != m) { Check(null); Say($""); }
            panel.Own = m == Maker.Custom && panel.Vendor == null && !Maker.All.Any(x => x.Stored) ? (url.Text, model.Text) : null;
            if (Ready(m)) panel.Use(m.Id);
            if (m.Id == panel.Vendor && m.Stored) picked = null;   // the page follows the host again
            Model();
        }
        static readonly FormattableString NotSaved = $"没存上，再试一次。";   // Credential Manager refused; what was in use stays
        // A place for an invite code, with what goes through the relay said beside it. Enter counts as the button.
        (Ui.Card card, Ui.TextBox code, Ui.Button start) Invite(UIElement head, Ui.Button other)
        {
            var code = new Ui.TextBox { PlaceholderText = Lang.Of("邀请码"), IsUndoEnabled = false, Margin = new Thickness(0, 12, 0, 12) };
            Ui.Button? start = null;
            start = Act("开始试用", async () => { start!.IsEnabled = false; try { await Redeem(code); } finally { start.IsEnabled = true; } }, true);
            code.KeyDown += (_, e) => { if (e.Key == Key.Enter && start.IsEnabled) start.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent)); };
            var told = Small("试用时，截图、指令和录音会先经过 Deepfall 的中转服务器，再发给 OpenAI。中转只记用量，不留内容。");
            told.Margin = new Thickness(0, 12, 0, 0);
            return (new Ui.Card { Margin = new Thickness(0, 0, 0, 4), Content = Stack(head, code,
                Row(start, other, new Ui.HyperlinkButton { Content = Lang.Of("了解详情"), NavigateUri = Maker.Relay + "/privacy" }), told) }, code, start);
        }
        // The code is traded for a pass, stored where a key would be, and the host starts again on the trial.
        async Task Redeem(Ui.TextBox box)
        {
            var value = box.Text.Trim();
            if (value.Length == 0) { Check(null); Say($"先填邀请码。"); return; }
            Say($"正在核对邀请码…");
            var mine = Check(Maker.Trial);
            var (pass, said) = await Trial.Redeem(value);
            if (mine != asking) return;
            checking = null;
            if (pass != null && !Native.SaveSecret(Maker.Trial.Target, pass)) said = NotSaved;
            else if (pass != null)
            {
                box.Text = "";
                picked = Maker.Trial;
                panel.RestartHost("trial");
            }
            panel.Tell(said);
        }
        void Leave()
        {
            Check(null);
            if (!Native.DeleteSecret(Maker.Trial.Target)) { Say($"没删掉，过一会儿再试。"); return; }
            picked = null;
            panel.Leave("trial");
            Say($"正在退出试用…");
        }
        // The host sends a few real requests to the address before it is kept. A key left empty is the stored one while the address
        // is the stored one, and no key otherwise: a key never goes to another address.
        async Task Try()
        {
            var (at, name, value) = (url.Text.Trim(), model.Text.Trim(), secret.Password.Trim());
            var mine = Check(null);
            if (at.Length == 0 || name.Length == 0) { Say($"先填接口地址和型号名。"); return; }
            if (value.Length == 0 && Maker.Kept() is { } kept && kept.url == at && kept.key != "none") value = kept.key;
            (checking, sent) = (Maker.Custom, at);
            Say(panel.Up ? PanelWindow.Asking : PanelWindow.Later);
            var said = await panel.Try(at, name, value);
            if (said == null || mine != asking) return;
            checking = null;
            if (!((string?)said["route"] is string route)) { panel.Tell($"{(string?)said["error"] ?? Lang.Of("没试成，再试一次。")}"); return; }
            if (!Native.SaveSecret(Maker.Custom.Target, route + " " + (value.Length > 0 ? value : "none"))) { panel.Tell(NotSaved); return; }
            Empty();
            panel.Own = null;
            panel.RestartHost("custom");
            panel.Tell($"试通了，已保存，后台正在重启。");
        }
        // Emptied by the window, which is no change of mind; by the user, it is.
        void Empty() { filling = true; secret.Password = ""; filling = false; }
        void Hint() => secret.PlaceholderText = Lang.Of(filled.url != null && url.Text.Trim() == filled.url ? "已存，不换就留空" : "换地址要重填；自己电脑上的可以不填");
        void Remove()
        {
            Check(null);
            if (!Native.DeleteSecret(Maker.Custom.Target)) { Say($"没删掉，过一会儿再试。"); return; }
            Empty();
            picked = Maker.Custom;
            panel.Leave("custom");
            Say($"已删除。");
        }
        void DropKey()
        {
            picked = drawn;
            Check(null);
            if (!drawn!.Stored) { Say($"这里还没存 Key。"); return; }
            if (!Native.DeleteSecret(drawn.Target)) { Say($"没删掉，过一会儿再试。"); return; }
            Say($"密钥已删除。");
            panel.RestartHost();
        }

        // Opened from the panel: below it when they would overlap, so the title bar stays in reach, and never off the screen.
        public void Below(Window above)
        {
            var me = new WindowInteropHelper(this).Handle;
            if (!Native.GetWindowRect(new WindowInteropHelper(above).Handle, out var p) || !Native.GetWindowRect(me, out var s)) return;
            // The panel's card sits 18 px (at 100 %) inside its transparent window; the gap below it is half that.
            var edge = (int)(18 * VisualTreeHelper.GetDpi(above).DpiScaleY);
            var top = p.Bottom - edge / 2;
            if (s.Top >= top || s.Right <= p.Left + edge || s.Left >= p.Right - edge) return;
            var area = Native.WorkAreaUnderPointer();
            Native.SetWindowPos(me, IntPtr.Zero, s.Left, Math.Max(area.Top, Math.Min(top, area.Bottom - (s.Bottom - s.Top))), 0, 0, 0x0001 | 0x0004 | 0x0010);
        }

        void Find() { asked = Guid.NewGuid().ToString(); shown = null; found.Children.Clear(); Say($"正在找…"); panel.Send(new { action = "find", text = search.Text, id = asked }); }
        public void Found(JArray items)
        {
            shown = items;
            Rows();
            Say(items.Count == 0 ? $"没找到，换个名字试试。" : items.OfType<JObject>().All(OnList) ? $"找到 {items.Count} 个，都已在禁止名单里。" : (FormattableString)$"找到 {items.Count} 个，点「加入」放进禁止名单。");
        }
        // The last search's rows, drawn again whenever the list changes: an app taken off it can be added again.
        JArray? shown;
        bool OnList(JObject a) => (string?)a["id"] is string id && panel.Blocked.OfType<JObject>().Any(b => (string?)b["id"] == id);
        void Rows()
        {
            if (shown != null) Apps(found, shown, "加入", a => panel.Send(new { action = "block", text = a.ToString() }), null, OnList, a => Say($"已把「{(string?)a["name"]}」加入禁止名单。"));
        }

        // One row per app: its name, its path or id on hover, and one action at the right; a found app already on
        // the list, or just added, shows a greyed 「已加入」.
        static void Apps(Panel list, JArray apps, string verb, Action<JObject> act, string? empty, Func<JObject, bool>? added = null, Action<JObject>? done = null)
        {
            list.Children.Clear();
            foreach (var a in apps.OfType<JObject>())
            {
                var row = new DockPanel { Margin = new Thickness(0, 4, 0, 4), ToolTip = (string?)a["id"] };
                Ui.Button? button = null;
                void Added() { button!.Content = Lang.Of("已加入"); button.IsEnabled = false; }
                button = Act(verb, () => { act(a); if (added != null) Added(); done?.Invoke(a); });
                if (added?.Invoke(a) == true) Added();
                DockPanel.SetDock(button, Dock.Right);
                row.Children.Add(button);
                row.Children.Add(new TextBlock { Text = (string?)a["name"], FontSize = 14, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
                list.Children.Add(list is StackPanel { Parent: Ui.Card } ? row : new Ui.Card { Content = row, Padding = new Thickness(16, 6, 12, 6), Margin = new Thickness(0, 0, 0, 4) });
            }
            if (apps.Count == 0 && empty != null) list.Children.Add(Note(empty));
        }

        // Windows' own folder picker; the folder is only read, then converted and checked in a staging folder beside the skins.
        async Task ImportSkin()
        {
            if (importing) return;
            var folder = Native.PickFolder(new WindowInteropHelper(this).Handle, Lang.Of("选一个皮肤文件夹：含 skin.json、社区 pet.json，或只有一张 PNG"));
            if (folder == null) return;
            importing = true;
            Say($"正在导入…");
            try { var id = await Task.Run(() => Shelf.Install(folder, Mascot.CutClassic)); importing = false; panel.SetLook("skin:" + id); Say($"已导入。"); }
            catch (Exception e) { Say($"没导入：{(e is Refusal why ? why.Why : (FormattableString)$"这个文件夹读不了")}"); }
            finally { importing = false; }
        }
        // The skin in use: the capsule first, then its copy goes; the folder picked at import is never touched.
        void DropSkin()
        {
            if (!(Shelf.Folder(panel.Appearance) is string dir) || !panel.Appearance.StartsWith("skin:")) return;
            panel.SetLook("capsule");
            try { System.IO.Directory.Delete(dir, true); Say($"已删除。"); } catch (Exception e) when (e is System.IO.IOException || e is UnauthorizedAccessException) { Say($"没删掉，过一会儿再试。"); }
            Refresh();
        }

        // Velopack's fast uninstall callback cannot ask questions or cancel. Only
        // this explicit action touches the shared data, never an update or a repair.
        void RemoveAll()
        {
            bool installed = Autostart.Installed;
            var prompt = Lang.Of("将永久删除安装版和便携版共用的运行环境、办公扩展、密钥、试用凭证、设置、记忆和记录（含截图）。保留你的文档。此操作无法撤销。");
            if (!installed) prompt += "\n" + Lang.Of("便携版请自行删除。安装版及其自启保留，再启动会重建环境。");
            if (MessageBox.Show(this, prompt, Lang.Of(installed ? "全部卸载 Deepfall？" : "清除本机数据？"),
                MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            if (checking != null || importing || officeStop != null || !panel.ReadyToRemove)
            {
                Say($"请先结束任务或等待安装完成。");
                return;
            }
            var root = System.IO.Path.Combine(Paths.Local, "Deepfall");
            try { CheckRemoval(installed, root); }
            catch (System.IO.FileNotFoundException) { Say($"无法确认安装和卸载程序的位置。未清理，请检查后重试。"); return; }
            catch (Exception) { Say($"目录有重叠、链接或无法访问。未清理，请检查后重试。"); return; }
            Program.AfterExit = () => ClearLocal(installed, root);
            panel.Quit();
        }
        static string? CheckRemoval(bool installed, string root)
        {
            string? updater = null;
            if (installed)
            {
                var app = Velopack.Locators.VelopackLocator.Current;
                var exe = System.IO.Path.Combine(Paths.InstallRoot, "current", "Deepfall.exe");
                updater = System.IO.Path.Combine(Paths.InstallRoot, "Update.exe");
                if (!Autostart.Installed || app.IsPortable || app.AppId != Paths.PackId ||
                    !string.Equals(app.RootAppDir, Paths.InstallRoot, StringComparison.OrdinalIgnoreCase) ||
                    !string.Equals(app.UpdateExePath, updater, StringComparison.OrdinalIgnoreCase) ||
                    !System.IO.File.Exists(exe) || !System.IO.File.Exists(updater))
                    throw new System.IO.FileNotFoundException();
                Cleanup.Check(exe);
                Cleanup.Check(updater);
            }
            Cleanup.CheckWorkspace(root, installed);
            return updater;
        }
        static void ClearLocal(bool installed, string root)
        {
            try
            {
                // A protected folder may have changed while the background service exited.
                var updater = CheckRemoval(installed, root);
                // An in-use file must not prevent independent credential removal.
                bool keys = true;
                foreach (var m in Maker.All.Append(Maker.Trial).Distinct())
                    keys &= Native.DeleteSecret(m.Target) & Native.Absent(m.Target);
                bool clean;
                try { clean = Cleanup.Clear(root, installed); }
                finally { if (!installed) Autostart.KeepLegacyOff(); }
                if (!keys) throw new System.IO.IOException();
                if (installed)
                {
                    Autostart.Release();
                    if (Autostart.On) throw new System.IO.IOException();
                }
                if (!clean) MessageBox.Show(Lang.Of("数据文件夹里仍有文档或无法确认归属的文件。"), "Deepfall");
                if (updater != null && Process.Start(new ProcessStartInfo(updater, "--uninstall") { UseShellExecute = false }) == null)
                    throw new System.IO.IOException();
            }
            catch (Exception)
            {
                MessageBox.Show(Lang.Of("清理未完成，文件或密钥可能仍在。请检查占用和权限后重试。"), "Deepfall");
            }
        }

        // Wait for the plugin: it carries the package list. New sessions pick up automatic installs.
        static string OfficePython => System.IO.Path.Combine(Runtime.Office, "python.exe");
        static DateTime nextOffice;
        public static async Task Office(PanelWindow panel, bool auto)
        {
            if (auto && (officeStop != null || DateTime.UtcNow < nextOffice || Environment.GetEnvironmentVariable("DEEPFALL_OFFICE_PYTHON") != null)) return;
            if (officeStop != null) { panel.SkipOffice = true; officeStop.Cancel(); return; }
            if (!Runtime.OwnOffice) { if (!auto) panel.Tell($"保留自定义或链接的办公环境。"); return; }
            var installed = System.IO.File.Exists(OfficePython);
            if (!auto) panel.SkipOffice = installed;
            else if (installed) { nextOffice = DateTime.MaxValue; return; }
            if (installed)
            {
                panel.RestartHost();   // its commands, which may hold the files, end with it
                officeLine = Runtime.RemoveOffice() ? null : (FormattableString)$"有文件还在用，没卸载掉，稍后再点一次。";
                panel.OfficeChanged();
                return;
            }
            var list = System.IO.Path.Combine(Paths.Home, "profiles", "deepfall", "node_modules", Modules.Plugin, "src", "office.txt");
            if (panel.Prep != null || !System.IO.File.Exists(list)) { if (!auto) panel.Tell($"后台还在准备运行环境，等它准备好再装办公扩展。"); return; }
            var stop = officeStop = new System.Threading.CancellationTokenSource();
            officeLine = $"安装中：选下载来源…";
            panel.OfficeChanged();
            try { await Task.Run(() => Runtime.InstallOffice(list, t => officeLine = t, stop.Token)); officeLine = null; }
            catch (Exception e) { nextOffice = DateTime.UtcNow.AddMinutes(30); officeLine = stop.IsCancellationRequested ? $"已取消。" : (FormattableString)$"没装好：{Refusal.Of(e)}。日志：{Paths.Log}"; return; }
            finally { officeStop = null; stop.Dispose(); panel.OfficeChanged(); }
            if (!auto && panel.CanRestartOffice) { panel.Tell($"办公文档直编装好了，后台正在重启生效。"); panel.RestartHost(); }
        }
        public void OfficeState()
        {
            var installed = System.IO.File.Exists(OfficePython);
            officeNote.Text = Lang.T(officeStop != null || officeLine != null ? officeLine : installed ? $"已安装，约 {Runtime.Size(Runtime.Office) / 1e6:0} MB" : (FormattableString)$"未安装");
            officeAct.Content = Lang.Of(officeStop != null ? "取消" : installed ? "卸载" : "一键安装");
            officeAct.Appearance = officeStop == null && !installed ? Ui.ControlAppearance.Primary : Ui.ControlAppearance.Secondary;
            if (officeStop == null) officeTick.Stop(); else officeTick.Start();
        }

        // A free model-list call checks the key before it is stored, as the Mac does. The answer's body is read only for the
        // makers' own words on a bad key and on a region they do not serve; neither it nor the key is shown or kept.
        async Task SaveKey()
        {
            var m = drawn!;
            var mine = Check(null);
            var value = key.Password.Trim();
            if (value.Length == 0) { Say($"先填 API Key。"); return; }
            if (value.Any(c => c <= ' ' || c > '~')) { Say(m.Unknown); return; }   // no key has these, and a request header cannot carry them
            Say($"正在向 {m.Company} 免费验证…");
            checking = m;
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            http.DefaultRequestHeaders.TryAddWithoutValidation(m.Header, m.Header == "Authorization" ? "Bearer " + value : value);
            int code;
            string body;
            try { using var answer = await http.GetAsync(m.Check); code = (int)answer.StatusCode; body = await answer.Content.ReadAsStringAsync(); }
            catch { if (mine == asking) { checking = null; panel.Tell($"连不上 {m.Company}，检查一下网络再试。"); } return; }
            if (mine != asking) return;
            checking = null;
            if (m.Refusal(code, body) is FormattableString why) { panel.Tell(why); return; }
            if (!Native.SaveSecret(m.Target, value)) { panel.Tell(NotSaved); return; }
            foreach (var other in Maker.All) if (other.Id == m.Id && other != m) Native.DeleteSecret(other.Target);
            key.Password = "";
            panel.RestartHost(m.Id == "deepseek" ? "deepseek:key" : m.Id);
            panel.Tell($"验证通过，已保存，后台正在用新密钥重启。");
        }

        public void Say(FormattableString text) { note.Message = Lang.T(text); note.IsOpen = note.Message.Length > 0; }
        internal static void Open(string target) { try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true }); } catch { } }

        // ---- the pieces: pages in the side list, cards, rows and buttons ----
        void Page(string tag, string header, Ui.SymbolRegular symbol, params UIElement?[] items)
        {
            header = Lang.Of(header);
            var p = Stack(new TextBlock { Text = header, FontSize = 26, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 4, 0, 18) });
            p.Tag = tag;
            foreach (var i in items) if (i != null) p.Children.Add(i);
            var icon = Look.Icon(symbol, 18);
            icon.Margin = new Thickness(0, 0, 12, 0);
            nav.Items.Add(new ListBoxItem { Tag = p, Margin = new Thickness(0, 1, 0, 1),
                Content = Row(icon, new TextBlock { Text = header, FontSize = 14, VerticalAlignment = VerticalAlignment.Center }) });
        }
        // The side list's rows and the theme's segments as on the Mac: Deepfall blue with white text when chosen, the theme's
        // faint fill on hover, the theme's text colour otherwise.
        static Style Pill(Type type, DependencyProperty chosenWhen, double radius)
        {
            var fill = new FrameworkElementFactory(typeof(Border), "fill");
            fill.SetValue(Border.CornerRadiusProperty, new CornerRadius(radius));
            fill.SetValue(Border.BackgroundProperty, Brushes.Transparent);
            fill.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
            var content = new FrameworkElementFactory(typeof(ContentPresenter));
            content.SetValue(HorizontalAlignmentProperty, new TemplateBindingExtension(Control.HorizontalContentAlignmentProperty));
            fill.AppendChild(content);
            var template = new ControlTemplate(type) { VisualTree = fill };
            var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
            hover.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension("SubtleFillColorSecondaryBrush"), "fill"));
            var chosen = new Trigger { Property = chosenWhen, Value = true };
            chosen.Setters.Add(new Setter(Border.BackgroundProperty, new SolidColorBrush(Look.Deep), "fill"));
            chosen.Setters.Add(new Setter(Control.ForegroundProperty, Brushes.White));
            template.Triggers.Add(hover);
            template.Triggers.Add(chosen);
            var style = new Style(type);
            var segment = type == typeof(RadioButton);
            foreach (var (p, v) in new (DependencyProperty, object?)[] { (Control.TemplateProperty, template), (Control.ForegroundProperty, new DynamicResourceExtension("TextFillColorPrimaryBrush")),
                (FrameworkElement.FocusVisualStyleProperty, null), (FrameworkElement.CursorProperty, Cursors.Hand),
                (Control.HorizontalContentAlignmentProperty, segment ? HorizontalAlignment.Center : HorizontalAlignment.Left),
                (Control.PaddingProperty, segment ? new Thickness(14, 5, 14, 5) : new Thickness(12, 9, 12, 9)) })
                style.Setters.Add(new Setter(p, v));
            return style;
        }
        static (string choice, RadioButton button)[] Segments(string group, params (string choice, string label)[] items) =>
            items.Select(t => (t.choice, new RadioButton { Content = Lang.Of(t.label), GroupName = group, Style = Pill(typeof(RadioButton), ToggleButton.IsCheckedProperty, 6), MinWidth = 76 })).ToArray();
        static Border Track((string choice, RadioButton button)[] segments)
        {
            var track = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(3), BorderThickness = new Thickness(1), Child = Row(segments.Select(t => (UIElement)t.button).ToArray()) };
            track.SetResourceReference(Border.BackgroundProperty, "ControlFillColorDefaultBrush");
            track.SetResourceReference(Border.BorderBrushProperty, "ControlStrokeColorDefaultBrush");
            return track;
        }
        static Ui.CardControl Card(Ui.SymbolRegular symbol, string header, string? detail, UIElement? right) =>
            new Ui.CardControl { Icon = Look.Icon(symbol, 20), Header = Header(header, detail), Content = right, Margin = new Thickness(0, 0, 0, 4), Padding = new Thickness(16, 14, 16, 14) };
        static StackPanel Header(string header, string? detail)
        {
            var p = Stack(new TextBlock { Text = Lang.Of(header), FontSize = 14, TextWrapping = TextWrapping.Wrap });
            if (detail != null) p.Children.Add(Small(detail));
            return p;
        }
        static DockPanel Field(string label, UIElement box)
        {
            var name = new TextBlock { Text = Lang.Of(label), Width = 96, VerticalAlignment = VerticalAlignment.Center };
            DockPanel.SetDock(name, Dock.Left);
            return new DockPanel { Margin = new Thickness(0, 8, 0, 0), Children = { name, box } };
        }
        static TextBlock Subtitle(string text) => new TextBlock { Text = Lang.Of(text), FontSize = 14, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 14, 0, 8) };
        static TextBlock Note(string text) => new TextBlock { Text = Lang.Of(text), TextWrapping = TextWrapping.Wrap, Opacity = 0.75, Margin = new Thickness(0, 2, 0, 6) };
        static TextBlock Small(string text) => new TextBlock { Text = Lang.Of(text), FontSize = 12, Opacity = 0.7, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 12, 0) };
        static StackPanel Stack(params UIElement[] items) { var p = new StackPanel(); foreach (var i in items) p.Children.Add(i); return p; }
        static StackPanel Row(params UIElement[] items)
        {
            var p = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            foreach (var i in items) { if (i is FrameworkElement f) f.VerticalAlignment = VerticalAlignment.Center; p.Children.Add(i); }
            return p;
        }
        static Ui.Button Act(string text, Action click, bool primary = false) => Act(text, () => { click(); return Task.CompletedTask; }, primary);
        static Ui.Button Act(string text, Func<Task> click, bool primary = false)
        {
            var b = new Ui.Button { Content = Lang.Of(text), Appearance = primary ? Ui.ControlAppearance.Primary : Ui.ControlAppearance.Secondary, Padding = new Thickness(16, 6, 16, 6),
                MinWidth = 72, Margin = new Thickness(0, 0, 8, 0) };
            b.Click += async (_, __) => await click();
            return b;
        }
    }
}
