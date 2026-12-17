// Sparehost Companion for Windows: a small service inside a Windows virtual machine that changes two things when Sparehost,
// on the Mac, asks: whether the account has a password (and Windows signs in by itself), and whether the display stays on.
//
// Sparehost talks to it over a virtual serial port of this one machine (com.sparehost.0): nothing listens on a network, and
// only Windows itself (the SYSTEM account) holds the port while the service runs. Requests and answers are JSON, one a line.
// The service is built from this file inside Windows, by the C# compiler Windows comes with (setup.cmd), so what runs is what
// you read here. That compiler knows C# 5: nothing newer in this file.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

[assembly: AssemblyTitle("Sparehost Companion")]
[assembly: AssemblyProduct("Sparehost Companion")]
[assembly: AssemblyCompany("Sparehost")]

public class SparehostCompanion : ServiceBase {
    /// Raise it with every change here: Sparehost replaces an older one over the line.
    const int Build = 1;
    const string Port = @"\\.\Global\com.sparehost.0";
    const string Keep = @"SOFTWARE\Sparehost";
    const string Winlogon = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon";
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 4 * 1024 * 1024 };

    public static void Main() { ServiceBase.Run(new SparehostCompanion()); }

    public SparehostCompanion() { ServiceName = "SparehostCompanion"; CanStop = true; CanShutdown = true; }

    protected override void OnStart(string[] args) {
        var line = new Thread(Listen);
        line.IsBackground = true;
        line.Start();
    }

    // MARK: The line

    /// The port is there only while Sparehost's machine has it, and reads fail while nobody is at the other end: try again.
    static void Listen() {
        while (true) {
            try {
                using (var handle = CreateFile(Port, 0xC0000000, 0, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero)) {
                    if (!handle.IsInvalid) using (var stream = new FileStream(handle, FileAccess.ReadWrite, 4096, true)) Serve(stream);
                }
            } catch (Exception) { }
            Thread.Sleep(500);
        }
    }

    static void Serve(FileStream stream) {
        var buffer = new byte[4096];
        var waiting = new MemoryStream();
        while (true) {
            int count = stream.Read(buffer, 0, buffer.Length);
            if (count <= 0) { Thread.Sleep(200); continue; }
            for (int i = 0; i < count; i++) {
                if (buffer[i] != 10) { if (waiting.Length < 4 * 1024 * 1024) waiting.WriteByte(buffer[i]); continue; }
                string text = Encoding.UTF8.GetString(waiting.ToArray());
                waiting.SetLength(0);
                if (text.Trim().Length == 0) continue;
                byte[] answer = Encoding.UTF8.GetBytes(Answer(text) + "\n");
                stream.Write(answer, 0, answer.Length);
                stream.Flush();
                if (restart) { Thread.Sleep(300); Environment.Exit(1); }   // Windows starts the new one (setup.cmd: sc failure)
            }
        }
    }
    static bool restart;

    static string Answer(string text) {
        var answer = new Dictionary<string, object>();
        try {
            var ask = Json.Deserialize<Dictionary<string, object>>(text);
            answer["id"] = Word(ask, "id");
            var steps = new List<string>();
            switch (Word(ask, "do")) {
                case "state": break;
                case "passwordless":
                    if (Word(ask, "on") == "true") PasswordlessOn(Word(ask, "password"), steps); else PasswordlessOff(Word(ask, "password"), Word(ask, "newPassword"), steps);
                    break;
                case "awake":
                    if (Word(ask, "on") == "true") AwakeOn(steps); else AwakeOff(steps);
                    break;
                case "update": Update(Word(ask, "source")); break;
                default: throw new Problem("This Sparehost Companion doesn't know that.");
            }
            if (steps.Count > 0) answer["steps"] = string.Join("\n", steps.ToArray());
            State(answer);
            answer["ok"] = "true";
        } catch (Exception e) {
            answer["ok"] = "false";
            answer["error"] = e is Problem ? e.Message : "Windows said: " + e.Message;
        }
        return Json.Serialize(answer);
    }

    class Problem : Exception { public Problem(string text) : base(text) { } }
    const string WrongPassword = "That password was not accepted.";

    static string Word(Dictionary<string, object> ask, string key) {
        object value;
        return ask.TryGetValue(key, out value) && value != null ? value.ToString() : "";
    }

    static void State(Dictionary<string, object> answer) {
        string user = User();
        answer["build"] = Build.ToString();
        answer["user"] = user;
        answer["account"] = user == "" ? "none" : !Exists(user) ? "work" : IsMicrosoft(user) ? "microsoft" : "local";
        bool password = user == "" || !Exists(user) || IsMicrosoft(user) || HasPassword(user);
        answer["hasPassword"] = password ? "true" : "false";
        answer["passwordless"] = !password && SignsInAs(user) ? "true" : "false";
        if (!password) NeverExpires(user);
        answer["awake"] = Minutes(Display, DisplayOff) == 0 && Minutes(Sleep, SleepAfter) == 0 ? "true" : "false";
    }

    // MARK: The account

    /// Who is at the screen; when nobody is signed in, who signs in by itself, or who was here last.
    static string User() {
        int session = WTSGetActiveConsoleSessionId();
        IntPtr text; int size;
        if (session >= 0 && WTSQuerySessionInformation(IntPtr.Zero, session, 5, out text, out size)) {
            string name = Marshal.PtrToStringUni(text);
            WTSFreeMemory(text);
            if (!string.IsNullOrEmpty(name)) return name;
        }
        using (var key = Registry.LocalMachine.OpenSubKey(Winlogon)) {
            string name = key.GetValue("DefaultUserName") as string;
            if (!string.IsNullOrEmpty(name) && Exists(name)) return name;
        }
        using (var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI")) {
            string name = key == null ? null : key.GetValue("LastLoggedOnUser") as string;
            if (name != null) name = name.Substring(name.LastIndexOf('\\') + 1);
            return !string.IsNullOrEmpty(name) && Exists(name) ? name : "";
        }
    }

    static bool Exists(string user) {
        IntPtr info;
        if (NetUserGetInfo(null, user, 1, out info) != 0) return false;
        NetApiBufferFree(info);
        return true;
    }

    /// Signed in with a Microsoft account: its password is Microsoft's, not this machine's.
    static bool IsMicrosoft(string user) {
        IntPtr info;
        if (NetUserGetInfo(null, user, 24, out info) != 0) return false;
        bool online = Marshal.ReadInt32(info) != 0;
        NetApiBufferFree(info);
        return online;
    }

    static string checkedUser = "";
    static DateTime checkedChange;
    static bool checkedAnswer;

    /// Found by trying an empty password, once for each password: Windows counts wrong tries and locks an account after ten.
    static bool HasPassword(string user) {
        IntPtr info;
        if (NetUserGetInfo(null, user, 1, out info) != 0) return true;
        int age = Marshal.ReadInt32(info, 2 * IntPtr.Size);   // USER_INFO_1: name, password, password_age (seconds)
        NetApiBufferFree(info);
        DateTime changed = DateTime.UtcNow.AddSeconds(-age);
        if (user == checkedUser && Math.Abs((changed - checkedChange).TotalSeconds) < 30) return checkedAnswer;
        IntPtr token;
        bool signedIn = LogonUser(user, ".", "", 2, 0, out token);
        int error = Marshal.GetLastWin32Error();
        if (signedIn) CloseHandle(token);
        // 1327, 1330, 1907: the empty password is right, but not allowed this way, expired, or due for a change.
        bool empty = signedIn || error == 1327 || error == 1330 || error == 1907;
        if (empty || error == 1326) { checkedUser = user; checkedChange = changed; checkedAnswer = !empty; }   // anything else: ask again
        return !empty;
    }

    static bool SignsInAs(string user) {
        using (var key = Registry.LocalMachine.OpenSubKey(Winlogon))
            return (key.GetValue("AutoAdminLogon") as string) == "1" && string.Equals(key.GetValue("DefaultUserName") as string, user, StringComparison.OrdinalIgnoreCase);
    }

    static string Account() {
        string user = User();
        if (user == "") throw new Problem("Windows has no account yet. Finish its setup first, then try again.");
        if (!Exists(user)) throw new Problem("“" + user + "” is a work or school account, and its password isn't this Windows' to change.");
        if (IsMicrosoft(user)) throw new Problem("“" + user + "” signs in with a Microsoft account, and its password is Microsoft's. In Windows, choose Settings ▸ Accounts ▸ Your info ▸ Sign in with a local account instead, then try again.");
        return user;
    }

    /// Windows' own change, with the old password: what Windows keeps locked with it (saved logins) stays readable.
    static void Change(string user, string old, string now) {
        // As the account itself: Windows refuses (error 5) when the service changes it in its own name. Windows never lets
        // a service sign in with an empty password (1327), so then it must be signed in already.
        IntPtr token;
        int error = LogonUser(user, ".", old, 2, 0, out token) ? 0 : Marshal.GetLastWin32Error();
        if (old == "" && (error == 1327 || error == 1330 || error == 1907)) {
            if (!WTSQueryUserToken(WTSGetActiveConsoleSessionId(), out token)) throw new Problem("Nobody is signed in to Windows. Sign in there, then try again.");
            error = 0;
        }
        if (error == 0) {
            using (WindowsIdentity.Impersonate(token)) error = NetUserChangePassword(Environment.MachineName, user, old, now);
            CloseHandle(token);
        }
        if (error == 0) { checkedUser = ""; return; }   // a wrong one keeps the answer: each new check counts toward the lockout
        if (error == 1326) throw new Problem(WrongPassword);
        if (error == 86) throw new Problem(WrongPassword);
        if (error == 1909) throw new Problem("Windows has locked the account after too many wrong passwords. Wait ten minutes, then try again.");
        if (error == 2245) throw new Problem("This Windows doesn't allow that password: its rules ask for a longer or a different one.");
        throw new Problem("Windows didn't change the password (error " + error + ").");
    }

    static void PasswordlessOn(string password, List<string> steps) {
        string user = Account();
        if (HasPassword(user)) { Change(user, password, ""); steps.Add("OK|The password of “" + user + "” is gone"); }
        NeverExpires(user);
        using (var key = Registry.LocalMachine.OpenSubKey(Winlogon, true)) {
            key.SetValue("AutoAdminLogon", "1");
            key.SetValue("DefaultUserName", user);
            key.SetValue("DefaultDomainName", ".");
            key.SetValue("DefaultPassword", "");
            key.DeleteValue("AutoLogonCount", false);
        }
        steps.Add("OK|It signs in by itself");
        AskAfterSleep(false);
    }

    static void PasswordlessOff(string password, string now, List<string> steps) {
        string user = Account();
        if (now == "") throw new Problem("Turning passwordless off needs a new password.");
        Change(user, HasPassword(user) ? password : "", now);
        steps.Add("OK|“" + user + "” has its new password");
        using (var key = Registry.LocalMachine.OpenSubKey(Winlogon, true)) {
            key.SetValue("AutoAdminLogon", "0");
            key.DeleteValue("DefaultPassword", false);
            key.DeleteValue("AutoLogonCount", false);
        }
        steps.Add("OK|It asks for the password when it starts");
        AskAfterSleep(true);
    }

    /// An account Windows Setup makes must change its password after 42 days, even an empty one.
    static void NeverExpires(string user) {
        IntPtr info;
        if (NetUserGetInfo(null, user, 1, out info) != 0) return;
        int flags = Marshal.ReadInt32(info, 4 * IntPtr.Size + 8);   // USER_INFO_1: …, age, privilege, home, comment, flags
        NetApiBufferFree(info);
        if ((flags & 0x10000) != 0) return;
        int parameter;
        var wanted = new USER_INFO_1008 { flags = flags | 0x10000 };
        NetUserSetInfo(null, user, 1008, ref wanted, out parameter);
    }

    // MARK: The display and sleep

    static readonly Guid Display = new Guid("7516b95f-f776-4464-8c53-06167f40cc99"), DisplayOff = new Guid("3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e");
    static readonly Guid Sleep = new Guid("238c9fa8-0aad-41ed-83f4-97be242c8f20"), SleepAfter = new Guid("29f6c1db-86da-48c5-9fdb-f2b67b1f44da");
    static readonly Guid NoGroup = new Guid("fea3413e-7e05-4911-9a71-700331f1c294"), AskOnWake = new Guid("0e796bdb-100d-47d6-a2d5-f7d2daa51f51");

    static Guid Scheme() {
        IntPtr at;
        if (PowerGetActiveScheme(IntPtr.Zero, out at) != 0) throw new Problem("Windows didn't say which power settings it uses.");
        var scheme = (Guid)Marshal.PtrToStructure(at, typeof(Guid));
        LocalFree(at);
        return scheme;
    }
    static uint Read(Guid group, Guid setting) {
        Guid scheme = Scheme();
        uint value;
        return PowerReadACValueIndex(IntPtr.Zero, ref scheme, ref group, ref setting, out value) == 0 ? value : 0;
    }
    static void Write(Guid group, Guid setting, uint value) {
        Guid scheme = Scheme();
        uint error = PowerWriteACValueIndex(IntPtr.Zero, ref scheme, ref group, ref setting, value);
        if (error == 0) error = PowerSetActiveScheme(IntPtr.Zero, ref scheme);
        if (error != 0) throw new Problem("Windows didn't change its power settings (error " + error + ").");
    }
    static uint Minutes(Guid group, Guid setting) { return (Read(group, setting) + 59) / 60; }

    static void AwakeOn(List<string> steps) {
        uint display = Read(Display, DisplayOff), sleep = Read(Sleep, SleepAfter);
        using (var keep = Registry.LocalMachine.CreateSubKey(Keep)) {
            if (display != 0 || sleep != 0) { keep.SetValue("DisplayBefore", (int)display); keep.SetValue("SleepBefore", (int)sleep); }
        }
        Write(Display, DisplayOff, 0);
        Write(Sleep, SleepAfter, 0);
        steps.Add("OK|Its display stays on and it never sleeps");
    }

    /// Back to what it was; 10 and 30 minutes when Sparehost itself set Windows up awake.
    static void AwakeOff(List<string> steps) {
        uint display = 600, sleep = 1800;
        using (var keep = Registry.LocalMachine.CreateSubKey(Keep)) {
            display = (uint)(int)keep.GetValue("DisplayBefore", (int)display);
            sleep = (uint)(int)keep.GetValue("SleepBefore", (int)sleep);
        }
        Write(Display, DisplayOff, display);
        Write(Sleep, SleepAfter, sleep);
        steps.Add("OK|Windows' own times are back: display off " + After(display) + ", sleep " + After(sleep));
    }
    static string After(uint seconds) { return seconds == 0 ? "never" : "after " + (seconds + 59) / 60 + " minutes"; }

    static void AskAfterSleep(bool ask) { try { Write(NoGroup, AskOnWake, ask ? 1u : 0u); } catch (Problem) { } }

    // MARK: A newer one

    /// Builds the newer source next to this program, swaps the two, and ends: Windows starts the new one.
    static void Update(string source) {
        string here = Assembly.GetExecutingAssembly().Location, folder = Path.GetDirectoryName(here);
        string file = Path.Combine(folder, "new.cs"), made = Path.Combine(folder, "new.exe"), old = Path.Combine(folder, "old.exe");
        File.WriteAllText(file, Encoding.UTF8.GetString(Convert.FromBase64String(source)), new UTF8Encoding(true));
        File.Delete(made);
        string compiler = Path.Combine(RuntimeEnvironment.GetRuntimeDirectory(), "csc.exe");
        var start = new ProcessStartInfo(compiler, "/nologo /target:exe /out:\"" + made + "\" /r:System.ServiceProcess.dll /r:System.Web.Extensions.dll \"" + file + "\"");
        start.UseShellExecute = false; start.CreateNoWindow = true; start.RedirectStandardOutput = true;
        using (var run = Process.Start(start)) { run.StandardOutput.ReadToEnd(); run.WaitForExit(); }
        if (!File.Exists(made)) throw new Problem("The newer Sparehost Companion couldn't be built.");
        File.Delete(old);
        File.Move(here, old);
        for (int attempt = 0; ; attempt++) {
            try { File.Move(made, here); break; }   // a virus scan may hold the new file for a moment
            catch (Exception) { if (attempt == 10) { File.Move(old, here); throw; } Thread.Sleep(500); }
        }
        restart = true;
    }

    // MARK: Windows' own functions

    [StructLayout(LayoutKind.Sequential)] struct USER_INFO_1008 { public int flags; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("kernel32.dll")] static extern int WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "WTSQuerySessionInformationW", SetLastError = true)] static extern bool WTSQuerySessionInformation(IntPtr server, int session, int what, out IntPtr text, out int size);
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSQueryUserToken(int session, out IntPtr token);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr memory);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool LogonUser(string user, string domain, string password, int type, int provider, out IntPtr token);
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)] static extern int NetUserGetInfo(string server, string user, int level, out IntPtr info);
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)] static extern int NetUserSetInfo(string server, string user, int level, ref USER_INFO_1008 info, out int parameter);
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)] static extern int NetUserChangePassword(string domain, string user, string old, string now);
    [DllImport("netapi32.dll")] static extern int NetApiBufferFree(IntPtr memory);
    [DllImport("powrprof.dll")] static extern uint PowerGetActiveScheme(IntPtr root, out IntPtr scheme);
    [DllImport("powrprof.dll")] static extern uint PowerSetActiveScheme(IntPtr root, ref Guid scheme);
    [DllImport("powrprof.dll")] static extern uint PowerReadACValueIndex(IntPtr root, ref Guid scheme, ref Guid group, ref Guid setting, out uint value);
    [DllImport("powrprof.dll")] static extern uint PowerWriteACValueIndex(IntPtr root, ref Guid scheme, ref Guid group, ref Guid setting, uint value);
}
