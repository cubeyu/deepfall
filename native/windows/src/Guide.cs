// One non-activating, click-through guide. DSH's UIA frames and the window list are
// desktop pixels. Only the contents of this WPF window use device-independent units.
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Newtonsoft.Json.Linq;

namespace Deepfall
{
    sealed class Guide : Window
    {
        [DllImport("user32")] static extern bool SetWindowDisplayAffinity(IntPtr hwnd, uint affinity);
        [DllImport("user32")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32")] static extern bool IsIconic(IntPtr hwnd);
        [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out Native.Rect bounds, int size);
        [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int value, int size);

        readonly Border ring = new Border { BorderBrush = Brushes.DarkOrange, CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(3) };
        readonly Border bubble = new Border { Padding = new Thickness(8, 5, 8, 5), CornerRadius = new CornerRadius(8), BorderThickness = new Thickness(1) };
        readonly TextBlock line = new TextBlock { FontSize = 13, FontWeight = FontWeights.Medium, MaxWidth = 260, TextWrapping = TextWrapping.Wrap };
        readonly DispatcherTimer timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(80) };
        readonly Stopwatch age = new Stopwatch();
        readonly Hotkey input;
        readonly Action changed;
        IntPtr hwnd, target;
        int owner, front;
        Rect original, control;
        public Native.Rect? Target { get; private set; }

        public Guide(Hotkey input, Action changed)
        {
            this.input = input;
            this.changed = changed;
            WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize; AllowsTransparency = true;
            ShowActivated = ShowInTaskbar = false; Topmost = true; Background = Brushes.Transparent;
            Width = Height = 1;
            FontFamily = Look.Font;
            bubble.Child = Look.Use(line, TextBlock.ForegroundProperty, Look.Text);
            Look.Use(bubble, Border.BackgroundProperty, Look.Card);
            Look.Use(bubble, Border.BorderBrushProperty, Look.Edge);
            Content = new Canvas { Children = { ring, bubble } };
            timer.Tick += (_, __) => Follow();
            DpiChanged += (_, __) => Dispatcher.BeginInvoke(new Action(() => { if (IsVisible) Follow(true); }));
        }

        static int Pid(IntPtr handle) { Native.GetWindowThreadProcessId(handle, out var pid); return pid; }
        static Rect Pixels(Native.Rect r) => new Rect(r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top);
        static Rect Read(JArray a) => new Rect((double)a[0]!, (double)a[1]!, (double)a[2]!, (double)a[3]!);

        public void PointAt(JObject mark, string text)
        {
            Clear();
            if (!(mark["window"] is JArray w) || w.Count != 4 || !(mark["rect"] is JArray r) || r.Count != 4) return;
            target = new IntPtr((long)mark["windowId"]!);
            owner = Pid(target);
            // The submitted foreground window also has a pid. For other windows DSH supplies only the HWND.
            var pid = (int)mark["pid"]!;
            if (owner == 0 || pid != 0 && pid != owner) return;
            original = Read(w);
            control = Read(r);
            front = Pid(Native.GetForegroundWindow());
            line.Text = text;
            hwnd = new WindowInteropHelper(this).EnsureHandle();
            Native.ExStyle(hwnd, Native.ExToolWindow | Native.ExTransparent | Native.ExNoActivate, 0);
            SetWindowDisplayAffinity(hwnd, 0x11); // Best effort. DSH captures the target window separately.
            if (!input.Watch(true, mouseOnly: true)) return;
            Opacity = 0;
            Show();
            age.Restart();
            timer.Start();
            Follow(true);
        }

        void Follow(bool force = false)
        {
            if (age.Elapsed.TotalSeconds >= 15 || Pid(Native.GetForegroundWindow()) != front || Pid(target) != owner ||
                !IsWindowVisible(target) || IsIconic(target) ||
                DwmGetWindowAttribute(target, 14, out int cloaked, sizeof(int)) == 0 && cloaked != 0)
            { Clear(); return; }
            // Match DSH's extended frame bounds, excluding the invisible resize border.
            if (DwmGetWindowAttribute(target, 9, out Native.Rect now, Marshal.SizeOf<Native.Rect>()) != 0 && !Native.GetWindowRect(target, out now))
            { Clear(); return; }
            if (!force && Target.Equals(now)) return;
            var frame = Pixels(now);
            if (Math.Abs(frame.Width - original.Width) > 1 || Math.Abs(frame.Height - original.Height) > 1)
            { Clear(); return; }
            var at = Rect.Offset(control, frame.Left - original.Left, frame.Top - original.Top);
            foreach (var monitor in Native.Monitors())
            {
                var part = Rect.Intersect(at, Pixels(monitor.area));
                if (part.IsEmpty || part.Width * part.Height * 2 < at.Width * at.Height) continue;
                Target = now;
                if (!Place(at, Pixels(monitor.work))) { Clear(); return; }
                Opacity = 1;
                changed();
                return;
            }
            Clear();
        }

        bool Place(Rect at, Rect work)
        {
            var scale = VisualTreeHelper.GetDpi(this).DpiScaleX;
            var box = Rect.Inflate(at, 4 * scale, 4 * scale);
            bubble.Width = bubble.Height = double.NaN;
            bubble.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            var w = Math.Ceiling(bubble.DesiredSize.Width * scale);
            var h = Math.Ceiling(bubble.DesiredSize.Height * scale);
            var gap = 6 * scale;
            var x = Math.Max(work.Left, Math.Min(box.Left, work.Right - w));
            var y = Math.Max(work.Top, Math.Min(box.Top, work.Bottom - h));
            var note = Rect.Empty;
            foreach (var p in new[] { new Point(x, box.Bottom + gap), new Point(x, box.Top - gap - h),
                new Point(box.Right + gap, y), new Point(box.Left - gap - w, y) })
            {
                var candidate = new Rect(p.X, p.Y, w, h);
                if (work.Contains(candidate)) { note = candidate; break; }
            }
            bubble.Visibility = note.IsEmpty ? Visibility.Hidden : Visibility.Visible;
            var all = Rect.Union(box, note);
            int left = (int)Math.Floor(all.Left), top = (int)Math.Floor(all.Top);
            void Put(Border part, Rect bounds)
            {
                Canvas.SetLeft(part, (bounds.Left - left) / scale);
                Canvas.SetTop(part, (bounds.Top - top) / scale);
                part.Width = bounds.Width / scale;
                part.Height = bounds.Height / scale;
            }
            Put(ring, box);
            if (!note.IsEmpty) Put(bubble, note);
            return Native.SetWindowPos(hwnd, new IntPtr(-1), left, top, (int)Math.Ceiling(all.Right) - left,
                (int)Math.Ceiling(all.Bottom) - top, 0x0010);
        }

        public void Clear()
        {
            if (!timer.IsEnabled) return;
            timer.Stop();
            input.Watch(false, mouseOnly: true);
            Hide();
            Target = null;
            changed();
        }
    }
}
