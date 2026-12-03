using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Management;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace TongjiVpnClashGuard
{
    static class Program
    {
        internal const string TaskName = "TongjiVpnClashGuard";

        [STAThread]
        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0].ToLowerInvariant() : "";
            if (mode == "--watch")
            {
                bool created2;
                using (var m2 = new Mutex(true, "Global\\TongjiVpnClashGuardWatch", out created2))
                {
                    if (!created2) return 0;
                    Guard.RunLoop();
                }
                return 0;
            }
            if (mode == "--repair") { Guard.RepairOnce(verbose: true); return Guard.LastOk ? 0 : 1; }
            if (mode == "--install") { return TaskMgr.Install(); }
            if (mode == "--uninstall") { return TaskMgr.Uninstall(); }
            if (mode == "--status") { Console.WriteLine(Guard.StatusText()); return 0; }

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            bool created;
            using (var mutex = new Mutex(true, "TongjiVpnClashGuardTray", out created))
            {
                if (!created) { MessageBox.Show("守护托盘已经在运行。", "同济 VPN-Clash 守护（便携版）"); return 0; }
                var tray = new TrayApp();
                Application.Run(new ApplicationContext());
            }
            return 0;
        }
    }

    static class Log
    {
        static string PickDir()
        {
            try
            {
                var exeDir = Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName);
                var d = Path.Combine(exeDir, "guard-data");
                Directory.CreateDirectory(d);
                var probe = Path.Combine(d, ".w");
                System.IO.File.WriteAllText(probe, "x");
                System.IO.File.Delete(probe);
                return d;
            }
            catch
            {
                var d = Path.Combine(Path.GetTempPath(), "tongji-vpn-clash-guard");
                Directory.CreateDirectory(d);
                return d;
            }
        }
        public static readonly string Dir = PickDir();
        public static string File { get { return Path.Combine(Dir, "guard.log"); } }
        public static string StateFile { get { return Path.Combine(Dir, "state.txt"); } }

        public static void Write(string msg)
        {
            try
            {
                Directory.CreateDirectory(Dir);
                var fi = new FileInfo(File);
                if (fi.Exists && fi.Length > 2 * 1024 * 1024) System.IO.File.Move(File, File + ".1");
                System.IO.File.AppendAllText(File, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + msg + Environment.NewLine, Encoding.UTF8);
            }
            catch { }
        }
    }

    static class Elevation
    {
        [DllImport("shell32.dll", SetLastError = true)]
        static extern IntPtr ShellExecute(IntPtr hwnd, string op, string file, string parameters, string dir, int show);

        public static bool IsAdmin()
        {
            var id = System.Security.Principal.WindowsIdentity.GetCurrent();
            return new System.Security.Principal.WindowsPrincipal(id)
                .IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
        }

        public static bool Relaunch(string arg)
        {
            try
            {
                var exe = Process.GetCurrentProcess().MainModule.FileName;
                var r = ShellExecute(IntPtr.Zero, "runas", exe, arg, Path.GetDirectoryName(exe), 1);
                return (long)r > 32;
            }
            catch { return false; }
        }
    }

    static class Net
    {
        static readonly string[] TunMarkers = { "Meta", "Clash", "TUN", "Mihomo", "sing-box" };
        static readonly string[] CampusPrefixes = { "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "202.120.0.0/16" };
        static readonly string[] CampusDns = { "202.120.190.208", "202.120.190.108" };
        const string VpnHost = "vpn.tongji.cn";
        static readonly string[] CampusDomains = {
            "agi.tongji.edu.cn", "hpc.tongji.edu.cn", "www.tongji.edu.cn",
            "study.tongji.edu.cn", "my.tongji.edu.cn"
        };

        public static bool IsTun(string name, string desc)
        {
            var s = (name + "|" + desc).ToLowerInvariant();
            foreach (var m in TunMarkers) if (s.Contains(m.ToLowerInvariant())) return true;
            return false;
        }

        public static NetworkInterface Vpn()
        {
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != OperationalStatus.Up) continue;
                var n = (ni.Name + "|" + ni.Description);
                if (n.IndexOf("Array Networks", StringComparison.OrdinalIgnoreCase) < 0) continue;
                foreach (var ua in ni.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var ip = ua.Address.ToString();
                    if (ip.StartsWith("169.254.")) continue;
                    return ni;
                }
            }
            return null;
        }

        public static string VpnIp(NetworkInterface ni)
        {
            if (ni == null) return null;
            foreach (var ua in ni.GetIPProperties().UnicastAddresses)
                if (ua.Address.AddressFamily == AddressFamily.InterNetwork && !ua.Address.ToString().StartsWith("169.254."))
                    return ua.Address.ToString();
            return null;
        }

        public static int IfIndex(NetworkInterface ni)
        {
            try { return ni.GetIPProperties().GetIPv4Properties().Index; } catch { return -1; }
        }

        public class Route
        {
            public string Prefix, NextHop;
            public int IfIndex, Metric;
        }

        public static List<Route> Routes()
        {
            var list = new List<Route>();
            try
            {
                var scope = new ManagementScope(@"\\.\ROOT\StandardCimv2");
                scope.Connect();
                using (var s = new ManagementObjectSearcher(scope,
                    new ObjectQuery("SELECT DestinationPrefix,NextHop,InterfaceIndex,RouteMetric FROM MSFT_NetRoute WHERE AddressFamily=2")))
                {
                    foreach (ManagementObject o in s.Get())
                    {
                        list.Add(new Route
                        {
                            Prefix = Convert.ToString(o["DestinationPrefix"]),
                            NextHop = Convert.ToString(o["NextHop"]),
                            IfIndex = o["InterfaceIndex"] == null ? -1 : Convert.ToInt32(o["InterfaceIndex"]),
                            Metric = o["RouteMetric"] == null ? 0 : Convert.ToInt32(o["RouteMetric"])
                        });
                    }
                }
            }
            catch (Exception ex) { Log.Write("[warn] 读取路由失败: " + ex.Message); }
            return list;
        }

        public static string AdapterName(int ifIndex)
        {
            try
            {
                var ni = NetworkInterface.GetAllNetworkInterfaces().FirstOrDefault(x => IfIndex(x) == ifIndex);
                return ni == null ? "" : ni.Name + "|" + ni.Description;
            }
            catch { return ""; }
        }

        public static bool IsTunIf(int ifIndex)
        {
            var n = AdapterName(ifIndex);
            var i = n.IndexOf('|');
            if (i < 0) return false;
            return IsTun(n.Substring(0, i), n.Substring(i + 1));
        }

        public static Route PhysDefault()
        {
            var vpn = Vpn();
            int vi = vpn == null ? -1 : IfIndex(vpn);
            return Routes().Where(r => r.Prefix == "0.0.0.0/0" && r.IfIndex != vi && !IsTunIf(r.IfIndex))
                             .OrderBy(r => r.Metric).FirstOrDefault();
        }

        public static string PhysGateway(out int ifIndex)
        {
            ifIndex = -1;
            var d = PhysDefault();
            if (d != null) { ifIndex = d.IfIndex; return d.NextHop; }

            var vpn = Vpn();
            int vi = vpn == null ? -1 : IfIndex(vpn);
            // MotionPro 会把 vpn.tongji.cn 的 /32 钉到物理网关
            var ips = Resolve(VpnHost);
            foreach (var ip in ips)
            {
                var r = Routes().FirstOrDefault(x => x.Prefix == ip + "/32" && x.IfIndex != vi && !IsTunIf(x.IfIndex)
                                                     && !string.IsNullOrEmpty(x.NextHop) && x.NextHop != "0.0.0.0");
                if (r != null) { ifIndex = r.IfIndex; return r.NextHop; }
            }
            // DHCP 里的网关
            try
            {
                using (var s = new ManagementObjectSearcher("SELECT * FROM Win32_NetworkAdapterConfiguration WHERE IPEnabled=TRUE"))
                    foreach (ManagementObject o in s.Get())
                    {
                        var gws = o["DefaultIPGateway"] as string[];
                        if (gws == null) continue;
                        var gw = gws.FirstOrDefault(g => g != null && g.Contains("."));
                        if (gw == null) continue;
                        var desc = Convert.ToString(o["Description"]);
                        var ni = NetworkInterface.GetAllNetworkInterfaces()
                            .FirstOrDefault(x => x.Description == desc && IfIndex(x) > 0);
                        if (ni != null) { ifIndex = IfIndex(ni); return gw; }
                    }
            }
            catch { }
            // 上次记录
            var st = ReadState();
            if (st.ContainsKey("physGw") && st.ContainsKey("physIf"))
            {
                ifIndex = int.Parse(st["physIf"]);
                return st["physGw"];
            }
            return null;
        }

        public static List<string> Resolve(string host)
        {
            var list = new List<string>();
            try
            {
                foreach (var a in System.Net.Dns.GetHostAddresses(host))
                    if (a.AddressFamily == AddressFamily.InterNetwork) list.Add(a.ToString());
            }
            catch { }
            return list;
        }

        public static Dictionary<string, string> ReadState()
        {
            var d = new Dictionary<string, string>();
            try
            {
                if (!System.IO.File.Exists(Log.StateFile)) return d;
                foreach (var line in System.IO.File.ReadAllLines(Log.StateFile))
                {
                    var i = line.IndexOf('=');
                    if (i > 0) d[line.Substring(0, i).Trim()] = line.Substring(i + 1).Trim();
                }
            }
            catch { }
            return d;
        }

        public static void SaveState(int vpnIf, string vpnGw, int physIf, string physGw)
        {
            try
            {
                Directory.CreateDirectory(Log.Dir);
                System.IO.File.WriteAllLines(Log.StateFile, new[]
                {
                    "vpnIf=" + vpnIf, "vpnGw=" + vpnGw, "physIf=" + physIf, "physGw=" + physGw
                });
            }
            catch { }
        }

        public static bool Run(string exe, string args, out string output)
        {
            output = "";
            try
            {
                var psi = new ProcessStartInfo(exe, args)
                {
                    CreateNoWindow = true,
                    UseShellExecute = false,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    StandardOutputEncoding = Encoding.UTF8,
                    StandardErrorEncoding = Encoding.UTF8
                };
                using (var p = Process.Start(psi))
                {
                    output = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
                    p.WaitForExit(15000);
                    return p.HasExited && p.ExitCode == 0;
                }
            }
            catch (Exception ex) { output = ex.Message; return false; }
        }

        public static bool AddRoute(string prefix, int ifIndex, string nextHop, int metric)
        {
            var args = string.Format("interface ipv4 add route prefix={0} interface={1} nexthop={2} metric={3} store=active",
                                     prefix, ifIndex, nextHop, metric);
            string o;
            if (Run("netsh", args, out o)) return true;
            Log.Write("[warn] add route 失败 " + prefix + ": " + o.Trim());
            return false;
        }

        public static bool DelRoute(string prefix, int ifIndex)
        {
            string o;
            return Run("netsh", string.Format("interface ipv4 delete route prefix={0} interface={1} store=active", prefix, ifIndex), out o);
        }
    }

    static class Guard
    {
        public static bool LastOk = true;

        static readonly string[] CampusPrefixes = { "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "202.120.0.0/16" };
        static readonly string[] CampusDns = { "202.120.190.208", "202.120.190.108" };
        static readonly string[] CampusDomains = {
            "agi.tongji.edu.cn", "hpc.tongji.edu.cn", "www.tongji.edu.cn",
            "study.tongji.edu.cn", "my.tongji.edu.cn"
        };
        const string VpnHost = "vpn.tongji.cn";

        public static string StatusText()
        {
            var vpn = Net.Vpn();
            string ip = Net.VpnIp(vpn);
            int vi = vpn == null ? -1 : Net.IfIndex(vpn);
            var routes = Net.Routes();
            bool vpnDefault = vi > 0 && routes.Any(r => r.Prefix == "0.0.0.0/0" && r.IfIndex == vi);
            bool physDefault = routes.Any(r => r.Prefix == "0.0.0.0/0" && r.IfIndex != vi && !Net.IsTunIf(r.IfIndex));
            bool campusOk = vi > 0 && CampusPrefixes.All(p => routes.Any(r => r.Prefix == p && r.IfIndex == vi));
            bool tun = NetworkInterface.GetAllNetworkInterfaces()
                .Any(n => n.OperationalStatus == OperationalStatus.Up && Net.IsTun(n.Name, n.Description));
            bool hostsOk = HostsOk();

            var sb = new StringBuilder();
            sb.AppendLine("VPN      : " + (ip != null ? "已连接 " + ip : "未连接"));
            sb.AppendLine("分流     : " + (campusOk ? "已生效（校园网段走 VPN）" : "未生效"));
            sb.AppendLine("VPN 默认 : " + (vpnDefault ? "是（正在抢 Clash 流量！）" : "否"));
            sb.AppendLine("物理默认 : " + (physDefault ? "正常" : "缺失（可能没网）"));
            sb.AppendLine("Clash TUN: " + (tun ? "开启" : "关闭"));
            sb.AppendLine("hosts    : " + (hostsOk ? "校园域名已写入" : "未写入（TUN 下校内域名会解析失败）"));
            return sb.ToString();
        }

        public static bool HostsOk()
        {
            try
            {
                var hf = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\drivers\\etc\\hosts");
                return System.IO.File.Exists(hf) &&
                       System.IO.File.ReadAllText(hf).Contains("# >>> tongji-vpn campus hosts (auto) >>>");
            }
            catch { return false; }
        }

        public static void SyncHosts(bool force = false)
        {
            try
            {
                var hf = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\drivers\\etc\\hosts");
                var lines = System.IO.File.Exists(hf) ? System.IO.File.ReadAllLines(hf).ToList() : new List<string>();
                if (!force && lines.Contains("# >>> tongji-vpn campus hosts (auto) >>>")) return;

                var entries = new List<string>();
                foreach (var d in CampusDomains)
                {
                    var ip = Net.Resolve(d).FirstOrDefault();
                    if (ip != null) entries.Add(ip + " " + d);
                }
                if (entries.Count == 0) return;

                var kept = new List<string>();
                bool inBlock = false;
                foreach (var l in lines)
                {
                    if (l.Trim() == "# >>> tongji-vpn campus hosts (auto) >>>") { inBlock = true; continue; }
                    if (l.Trim() == "# <<< tongji-vpn campus hosts (auto) <<<") { inBlock = false; continue; }
                    if (!inBlock) kept.Add(l);
                }
                kept.Add("");
                kept.Add("# >>> tongji-vpn campus hosts (auto) >>>");
                kept.AddRange(entries);
                kept.Add("# <<< tongji-vpn campus hosts (auto) <<<");
                System.IO.File.WriteAllLines(hf, kept, new UTF8Encoding(false));
                string _o1; Net.Run("ipconfig", "/flushdns", out _o1);
                Log.Write("[hosts] 写入 " + entries.Count + " 条校园域名");
            }
            catch (Exception ex) { Log.Write("[hosts] 失败: " + ex.Message); }
        }

        static void EnsureRoute(string prefix, int ifIndex, string nextHop, int metric)
        {
            var cur = Net.Routes();
            if (cur.Any(r => r.Prefix == prefix && r.IfIndex == ifIndex &&
                             string.Equals(r.NextHop, nextHop, StringComparison.OrdinalIgnoreCase)))
                return;
            // 同前缀但不同下一跳/接口的旧路由先删掉，避免冲突
            foreach (var r in cur.Where(r => r.Prefix == prefix && r.IfIndex == ifIndex && r.NextHop != nextHop))
                Net.DelRoute(prefix, ifIndex);
            Net.AddRoute(prefix, ifIndex, nextHop, metric);
        }

        static bool CampusRouted(int vi, List<Net.Route> routes)
        {
            return CampusPrefixes.All(p => routes.Any(r => r.Prefix == p && r.IfIndex == vi));
        }

        public static void RepairOnce(bool verbose)
        {
            LastOk = true;
            try
            {
                if (!Elevation.IsAdmin()) { Log.Write("[warn] 非管理员，无法改路由"); LastOk = false; return; }

                SyncHosts();

                var vpn = Net.Vpn();
                var routes = Net.Routes();
                int vi = vpn == null ? -1 : Net.IfIndex(vpn);
                var vpnDefault = vi > 0 ? routes.FirstOrDefault(r => r.Prefix == "0.0.0.0/0" && r.IfIndex == vi) : null;
                bool campusOk = vi > 0 && CampusRouted(vi, routes);
                bool physDefault = routes.Any(r => r.Prefix == "0.0.0.0/0" && r.IfIndex != vi && !Net.IsTunIf(r.IfIndex));

                if (vpn == null)
                {
                    if (!physDefault)
                    {
                        int pif; var pgw = Net.PhysGateway(out pif);
                        if (pgw != null) { Net.AddRoute("0.0.0.0/0", pif, pgw, 10); Log.Write("[fix] VPN 未连，恢复物理默认 " + pgw); }
                    }
                    return;
                }
                if (campusOk && vpnDefault == null && physDefault) return;

                int physIf; var physGw = Net.PhysGateway(out physIf);
                if (physGw == null) { Log.Write("[warn] 找不到物理网关"); LastOk = false; return; }

                string vpnGw = vpnDefault != null ? vpnDefault.NextHop : Net.ReadState().ContainsKey("vpnGw") ? Net.ReadState()["vpnGw"] : null;
                if (vpnGw == null) { Log.Write("[warn] 找不到 VPN 网关"); LastOk = false; return; }

                Log.Write("[fix] 触发: vpnDefault=" + (vpnDefault != null) + " campus=" + campusOk +
                          " physDefault=" + physDefault + " physGw=" + physGw + "@" + physIf);

                EnsureRoute("0.0.0.0/0", physIf, physGw, 10);
                foreach (var p in CampusPrefixes) EnsureRoute(p, vi, vpnGw, 1);
                foreach (var d in CampusDns) EnsureRoute(d + "/32", vi, vpnGw, 1);
                foreach (var ip in Net.Resolve(VpnHost)) EnsureRoute(ip + "/32", physIf, physGw, 1);
                if (vpnDefault != null) Net.DelRoute("0.0.0.0/0", vi);
                foreach (var r in Net.Routes().Where(r => r.IfIndex == vi))
                {
                    if (r.Prefix.StartsWith("192.168.") || r.Prefix.StartsWith("10.245.") || r.Prefix.StartsWith("172."))
                        if (!CampusPrefixes.Contains(r.Prefix)) Net.DelRoute(r.Prefix, vi);
                }
                string _o2; Net.Run("reg", "add \"HKLM\\SOFTWARE\\VPN\\VPN2\" /v SSTPRouteMonitorOff /t REG_DWORD /d 1 /f", out _o2);
                Net.SaveState(vi, vpnGw, physIf, physGw);
                Log.Write("[fix] 完成");
            }
            catch (Exception ex) { Log.Write("[error] " + ex.Message); LastOk = false; }
        }

        public static void RunLoop()
        {
            Log.Write("=== guard 启动 ===");
            while (true)
            {
                try { RepairOnce(false); } catch { }
                Thread.Sleep(2000);
            }
        }
    }

    static class TaskMgr
    {
        static void StopRunningGuards()
        {
            int self = Process.GetCurrentProcess().Id;
            foreach (var p in Process.GetProcessesByName("guard"))
            {
                try
                {
                    if (p.Id == self) continue;
                    p.Kill();
                    p.WaitForExit(5000);
                }
                catch { }
            }
        }

        static string StableExe()
        {
            return Path.Combine(Log.Dir, "guard.exe");
        }

        public static int Install()
        {
            if (!Elevation.IsAdmin())
            {
                Elevation.Relaunch("--install");
                return 0;
            }
            try
            {
                Directory.CreateDirectory(Log.Dir);
                var self = Process.GetCurrentProcess().MainModule.FileName;
                var stable = StableExe();

                // 先停掉正在运行的守护：否则 guard.exe 被占用，复制会失败
                string oStop;
                Net.Run("schtasks", "/end /tn \"" + Program.TaskName + "\"", out oStop);
                StopRunningGuards();
                Thread.Sleep(800);

                if (!string.Equals(self, stable, StringComparison.OrdinalIgnoreCase))
                {
                    bool copied = false;
                    for (int i = 0; i < 6 && !copied; i++)
                    {
                        try { System.IO.File.Copy(self, stable, true); copied = true; }
                        catch (IOException) { StopRunningGuards(); Thread.Sleep(1000); }
                    }
                    if (!copied) throw new IOException("无法覆盖 " + stable + "（仍被占用）");
                }

                var xml = @"<?xml version=""1.0"" encoding=""UTF-16""?>
<Task version=""1.2"" xmlns=""http://schemas.microsoft.com/windows/2004/02/mit/task"">
  <RegistrationInfo><Description>Tongji VPN + Clash guard: keep campus CIDRs on the VPN and everything else on TUN</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled></BootTrigger>
    <LogonTrigger><Enabled>true</Enabled></LogonTrigger>
  </Triggers>
  <Principals>
    <Principal id=""Author"">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context=""Author"">
    <Exec>
      <Command>__EXE__</Command>
      <Arguments>--watch</Arguments>
    </Exec>
  </Actions>
</Task>";
                var xmlPath = Path.Combine(Log.Dir, "task.xml");
                System.IO.File.WriteAllText(xmlPath, xml.Replace("__EXE__", stable), new UnicodeEncoding(false, true));

                string o;
                Net.Run("schtasks", "/delete /tn \"" + Program.TaskName + "\" /f", out o);
                bool ok = Net.Run("schtasks", "/create /tn \"" + Program.TaskName + "\" /xml \"" + xmlPath + "\" /f", out o);
                if (ok) Net.Run("schtasks", "/run /tn \"" + Program.TaskName + "\"", out o);
                Log.Write("[task] install " + (ok ? "ok -> " + stable : "失败: " + o.Trim()));
                return ok ? 0 : 1;
            }
            catch (Exception ex)
            {
                Log.Write("[task] install 异常: " + ex.Message);
                return 1;
            }
        }

        public static int Uninstall()
        {
            if (!Elevation.IsAdmin()) { Elevation.Relaunch("--uninstall"); return 0; }
            string o;
            Net.Run("schtasks", "/end /tn \"" + Program.TaskName + "\"", out o);
            Net.Run("schtasks", "/delete /tn \"" + Program.TaskName + "\" /f", out o);
            StopRunningGuards();
            Log.Write("[task] uninstall");
            return 0;
        }

        public static bool Installed()
        {
            string o;
            return Net.Run("schtasks", "/query /tn \"" + Program.TaskName + "\"", out o);
        }
    }

    class TrayApp : IDisposable
    {
        readonly NotifyIcon icon;
        readonly ToolStripMenuItem statusItem;

        public TrayApp()
        {
            statusItem = new ToolStripMenuItem("状态") { Enabled = false };
            var menu = new ContextMenuStrip();
            menu.Items.Add(statusItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("查看详细状态", null, (s, e) => MessageBox.Show(Guard.StatusText(), "同济 VPN-Clash 守护",
                MessageBoxButtons.OK, MessageBoxIcon.Information));
            menu.Items.Add("立即修复一次", null, (s, e) =>
            {
                if (!Elevation.IsAdmin()) Elevation.Relaunch("--repair");
                else { Guard.RepairOnce(true); MessageBox.Show("已执行修复。\n\n" + Guard.StatusText(), "守护"); }
            });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("开机自启（可选，注册计划任务）", null, (s, e) =>
            {
                if (TaskMgr.Install() == 0 && TaskMgr.Installed())
                    MessageBox.Show("已安装并启动守护任务。", "守护");
                else if (!Elevation.IsAdmin()) { }
                else MessageBox.Show("安装失败，详见日志。", "守护", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            });
            menu.Items.Add("取消开机自启", null, (s, e) => { TaskMgr.Uninstall(); MessageBox.Show("已卸载守护任务。", "守护"); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("打开日志", null, (s, e) => Open(Log.File));
            menu.Items.Add("打开 Clash Verge", null, (s, e) => Open(@"C:\Program Files\Clash Verge\clash-verge.exe"));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出", null, (s, e) => { icon.Visible = false; Application.Exit(); });

            icon = new NotifyIcon
            {
                Icon = SystemIcons.Shield,
                Text = "同济 VPN-Clash 守护（便携版）",
                Visible = true,
                ContextMenuStrip = menu
            };
            icon.DoubleClick += (s, e) => MessageBox.Show(Guard.StatusText(), "同济 VPN-Clash 守护",
                MessageBoxButtons.OK, MessageBoxIcon.Information);

            var worker = new Thread(() => { Guard.RunLoop(); }) { IsBackground = true };
            worker.Start();

            var t = new System.Windows.Forms.Timer { Interval = 5000 };
            t.Tick += (s, e) => Refresh();
            t.Start();
            Refresh();
        }

        void Refresh()
        {
            var vpn = Net.Vpn();
            bool connected = Net.VpnIp(vpn) != null;
            var routes = Net.Routes();
            int vi = connected ? Net.IfIndex(vpn) : -1;
            bool stealing = vi > 0 && routes.Any(r => r.Prefix == "0.0.0.0/0" && r.IfIndex == vi);
            bool campus = vi > 0 && new[] { "10.0.0.0/8", "192.168.0.0/16", "202.120.0.0/16" }.All(p => routes.Any(r => r.Prefix == p && r.IfIndex == vi));

            string state = connected ? (stealing ? "⚠ VPN 抢路由" : campus ? "✓ 分流正常" : "… 待修复") : "未连 VPN";
            statusItem.Text = "状态：" + state;
            icon.Text = ("同济 VPN-Clash 守护 — " + state).Substring(0, Math.Min(63, ("同济 VPN-Clash 守护 — " + state).Length));
        }

        static void Open(string path)
        {
            try { if (File.Exists(path)) Process.Start(path); } catch { }
        }

        public void Dispose() { icon.Visible = false; icon.Dispose(); }
    }
}
