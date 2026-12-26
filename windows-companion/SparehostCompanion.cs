// Sparehost Companion for Windows: a small service inside a Windows virtual machine. When Sparehost, on the Mac, asks, it
// changes whether the account has a password (and Windows signs in by itself) and whether the display stays on, and it shares
// the clipboard with the Mac while Sync clipboard is on there.
//
// Sparehost talks to it over two virtual serial ports of this one machine: nothing listens on a network. com.sparehost.0 is
// for the changes: only Windows itself (the SYSTEM account) holds it while the service runs; requests and answers are JSON,
// one a line. com.sparehost.clipboard is for the clipboard (the class SharedClipboard, at the end of this file).
// The service is built from this file inside Windows, by the C# compiler Windows comes with (setup.cmd), so what runs is what
// you read here. That compiler knows C# 5: nothing newer in this file.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Pipes;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

[assembly: AssemblyTitle("Sparehost Companion")]
[assembly: AssemblyProduct("Sparehost Companion")]
[assembly: AssemblyCompany("Sparehost")]
[assembly: TargetFramework(".NETFramework,Version=v4.8")]   // long file paths work as .NET 4.8 has them

public class SparehostCompanion : ServiceBase {
    /// Raise it with every change here: Sparehost replaces an older one over the line.
    const int Build = 3;
    const string Port = @"\\.\Global\com.sparehost.0";
    const string Keep = @"SOFTWARE\Sparehost";
    const string Winlogon = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon";
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 4 * 1024 * 1024 };

    public static void Main(string[] args) {
        if (args.Length == 2 && args[0] == "clipboard") SharedClipboard.Run(args[1]); else ServiceBase.Run(new SparehostCompanion());
    }

    public SparehostCompanion() { ServiceName = "SparehostCompanion"; CanStop = true; CanShutdown = true; }

    protected override void OnStart(string[] args) {
        var line = new Thread(Listen);
        line.IsBackground = true;
        line.Start();
        var clipboard = new Thread(ShareClipboard);
        clipboard.IsBackground = true;
        clipboard.Start();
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
                case "storage": Storage(answer, steps); break;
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

    // MARK: More storage

    /// The disk got longer while Windows was off: drive C takes the empty room behind it (Windows' own diskpart does it).
    static void Storage(Dictionary<string, object> answer, List<string> steps) {
        string windows = Path.GetPathRoot(Environment.SystemDirectory);
        var drive = new DriveInfo(windows);
        long before = drive.TotalSize;
        string script = Path.Combine(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location), "storage.txt");
        File.WriteAllText(script, "rescan\r\nselect volume " + windows.Substring(0, 1) + "\r\nextend\r\n", Encoding.ASCII);
        try {
            var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "diskpart.exe"), "/s \"" + script + "\"");
            start.UseShellExecute = false; start.CreateNoWindow = true; start.RedirectStandardOutput = true;
            using (var run = Process.Start(start)) {
                string said = run.StandardOutput.ReadToEnd();
                run.WaitForExit();
                if (new DriveInfo(windows).TotalSize == before) steps.Add(said.Trim());
            }
        } finally { File.Delete(script); }
        answer["drive"] = new DriveInfo(windows).TotalSize.ToString();
    }

    // MARK: A newer one

    /// Builds the newer source next to this program, swaps the two, and ends: Windows starts the new one.
    static void Update(string source) {
        string here = Assembly.GetExecutingAssembly().Location, folder = Path.GetDirectoryName(here);
        string file = Path.Combine(folder, "new.cs"), made = Path.Combine(folder, "new.exe"), old = Path.Combine(folder, "old.exe");
        File.WriteAllText(file, Encoding.UTF8.GetString(Convert.FromBase64String(source)), new UTF8Encoding(true));
        File.Delete(made);
        string compiler = Path.Combine(RuntimeEnvironment.GetRuntimeDirectory(), "csc.exe");
        var start = new ProcessStartInfo(compiler, "/nologo /target:exe /out:\"" + made + "\" /r:System.ServiceProcess.dll /r:System.Web.Extensions.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll \"" + file + "\"");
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

    // MARK: The clipboard's helper

    /// Windows shows the clipboard only to programs on the signed-in person's desktop, and a service isn't on it. So the service
    /// starts this same program there, as that person, and gives it the clipboard's port, which only the service can open.
    static void ShareClipboard() {
        while (true) {
            try { ShareWithWhoIsHere(); } catch (Exception) { }
            Thread.Sleep(1000);
        }
    }

    static void ShareWithWhoIsHere() {
        int session = WTSGetActiveConsoleSessionId();
        IntPtr user;
        if (session < 0 || !WTSQueryUserToken(session, out user)) return;   // nobody is signed in
        IntPtr environment = IntPtr.Zero;
        var child = new PROCESS_INFORMATION();
        try {
            SafeFileHandle port = CreateFile(SharedClipboard.Port, 0xC0000000, 0, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
            using (port) {
                if (port.IsInvalid) return;
                string name = "sparehost-" + Guid.NewGuid().ToString("N");
                var rules = new PipeSecurity();
                using (var who = new WindowsIdentity(user)) rules.AddAccessRule(new PipeAccessRule(who.User, PipeAccessRights.ReadWrite, AccessControlType.Allow));
                rules.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), PipeAccessRights.FullControl, AccessControlType.Allow));
                // It stays open for as long as the service runs: when it closes, the helper ends too.
                using (var pipe = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 0, 0, rules)) {
                    CreateEnvironmentBlock(out environment, user, false);
                    string program = Assembly.GetExecutingAssembly().Location;
                    var start = new STARTUPINFO { desktop = @"winsta0\default" };
                    start.size = Marshal.SizeOf(start);
                    var command = new StringBuilder("\"" + program + "\" clipboard " + name);
                    if (!CreateProcessAsUser(user, program, command, IntPtr.Zero, IntPtr.Zero, false, 0x08000400, environment, null, ref start, out child)) return;
                    var arrived = pipe.BeginWaitForConnection(null, null);
                    if (!arrived.AsyncWaitHandle.WaitOne(20000)) return;
                    pipe.EndWaitForConnection(arrived);
                    int caller;
                    if (!GetNamedPipeClientProcessId(pipe.SafePipeHandle, out caller) || caller != child.processId) return;
                    IntPtr given;
                    if (!DuplicateHandle(Process.GetCurrentProcess().Handle, port, child.process, out given, 0, false, 2)) return;
                    port.Close();   // the helper's is the only one now: Sparehost sees the port close when the helper ends
                    pipe.Write(BitConverter.GetBytes(given.ToInt64()), 0, 8);
                    while (WaitForSingleObject(child.process, 1000) == 258 && WTSGetActiveConsoleSessionId() == session) { }
                }
            }
        } finally {
            if (child.process != IntPtr.Zero) {
                if (WaitForSingleObject(child.process, 0) == 258) TerminateProcess(child.process, 0);
                CloseHandle(child.process);
                CloseHandle(child.thread);
            }
            if (environment != IntPtr.Zero) DestroyEnvironmentBlock(environment);
            CloseHandle(user);
        }
    }

    // MARK: Windows' own functions

    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr process, thread; public int processId, threadId; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct STARTUPINFO {
        public int size; public string reserved, desktop, title;
        public int x, y, width, height, columns, rows, fill, flags;
        public short show, more; public IntPtr moreBytes, input, output, error;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "CreateProcessAsUserW", SetLastError = true)] static extern bool CreateProcessAsUser(IntPtr user, string program, StringBuilder command, IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags, IntPtr environment, string folder, ref STARTUPINFO start, out PROCESS_INFORMATION made);
    [DllImport("userenv.dll")] static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr user, bool inherit);
    [DllImport("userenv.dll")] static extern bool DestroyEnvironmentBlock(IntPtr environment);
    [DllImport("kernel32.dll")] static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out int process);
    [DllImport("kernel32.dll")] static extern bool DuplicateHandle(IntPtr from, SafeFileHandle handle, IntPtr to, out IntPtr made, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll")] static extern int WaitForSingleObject(IntPtr handle, int milliseconds);
    [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr process, int code);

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

// MARK: - The clipboard

/// Sync clipboard's end inside Windows: runs on the signed-in person's desktop, as that person, with no window. It and
/// Sparehost say the same things a virtual Mac's Companion does (Sources/ClipboardSync): each message is its length (4 bytes,
/// the big end first), then a binary property list with "t" for what it is.
///
///   state   from the Mac: sync is "on" or not          ping    to the Mac, every second
///   clip    either way: "items", the kinds copied      files, fetch, file, done, failed   copied files: the list when they
///                                                      are copied, the files themselves when something pastes them
///
/// Kinds have the Mac's names on the line (public.utf8-plain-text, public.html, public.rtf, public.png); this side translates.
public class SharedClipboard : NativeWindow {
    public const string Port = @"\\.\Global\com.sparehost.clipboard";
    const int Limit = 512 * 1024 * 1024, Piece = 1024 * 1024;

    static readonly uint Html = RegisterClipboardFormat("HTML Format"), Rtf = RegisterClipboardFormat("Rich Text Format"), Png = RegisterClipboardFormat("PNG"),
        Link = RegisterClipboardFormat("UniformResourceLocatorW"), Effect = RegisterClipboardFormat("Preferred DropEffect"),
        // Password managers put these on what they copy: Windows then keeps it out of its history and its cloud clipboard.
        Private = RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"), InHistory = RegisterClipboardFormat("CanIncludeInClipboardHistory"),
        InCloud = RegisterClipboardFormat("CanUploadToCloudClipboard");
    const uint Text = 13, Picture = 8, Files = 15;
    const string Concealed = "org.nspasteboard.ConcealedType";

    readonly Wire wire;
    readonly Control main;          // only to run things on this window's thread
    bool on;
    volatile string offered;        // the files copied here: their copy's id, and where they are
    List<string> offeredPaths = new List<string>();
    readonly Incoming incoming;

    /// `name`: the service's pipe. It brings the port, and closes when the service ends.
    public static void Run(string name) {
        var service = new NamedPipeClientStream(".", name, PipeDirection.InOut);
        service.Connect(20000);
        var bytes = new byte[8];
        for (int got = 0; got < 8; ) { int count = service.Read(bytes, got, 8 - got); if (count <= 0) return; got += count; }
        var wire = new Wire(new IntPtr(BitConverter.ToInt64(bytes, 0)));
        var life = new Thread(delegate() { try { service.ReadByte(); } catch (Exception) { } Environment.Exit(0); });
        life.IsBackground = true;
        life.Start();
        var window = new Thread(delegate() { var here = new SharedClipboard(wire); Application.Run(); GC.KeepAlive(here); });
        window.SetApartmentState(ApartmentState.STA);
        window.Start();
    }

    SharedClipboard(Wire wire) {
        this.wire = wire;
        incoming = new Incoming(wire);
        main = new Control();
        main.CreateControl();
        IntPtr made = main.Handle;
        CreateHandle(new CreateParams { Caption = "Sparehost clipboard", Parent = new IntPtr(-3) });   // a window for messages only
        AddClipboardFormatListener(Handle);
        again.Tick += delegate { TryAgain(); };
        var reader = new Thread(Listen);
        reader.IsBackground = true;
        reader.Start();
        var pulse = new Thread(delegate() {
            long before = 0, start = 0;
            for (int quiet = 0; ; Thread.Sleep(1000)) {
                wire.Send(Say("ping"));
                // After a big copy its memory goes back to Windows now, not when .NET next thinks of it. More than once: the
                // copy may still be in the making the first time.
                long moved = wire.Moved;
                if (moved != before) { if (quiet > 20) start = before; before = moved; quiet = 0; }
                else if (++quiet == 2 || quiet == 6 || quiet == 20) { if (moved - start > 16 * 1024 * 1024) GC.Collect(); }
            }
        });
        pulse.IsBackground = true;
        pulse.Start();
    }

    static Dictionary<string, object> Say(string what) { return new Dictionary<string, object> { { "t", what } }; }

    // MARK: From the Mac

    void Listen() {
        try { while (true) Hand(wire.Receive()); }
        catch (Exception) { Environment.Exit(0); }   // the line is gone or makes no sense: the service starts afresh
    }
    void Hand(Dictionary<string, object> message) {
        string what = message.ContainsKey("t") ? message["t"] as string : null;
        // Files are handled here: this window's thread may be waiting for them, in a paste.
        if (what == "file" || what == "done" || what == "failed") incoming.Take(what, message);
        else if (what == "fetch") SendFiles(message["id"] as string);
        else main.BeginInvoke(new Action(delegate() { try { Receive(what, message); } catch (Exception) { } }));
    }

    void Receive(string what, Dictionary<string, object> message) {
        if (what == "state") {
            bool now = message.ContainsKey("on") && message["on"] is bool && (bool)message["on"];
            if (on && !now) { offered = null; unwritten = null; unread = false; incoming.Forget(); }
            on = now;   // what was copied here before stays here
        } else if (what == "clip" && on) {
            var kinds = new Dictionary<string, byte[]>();
            var texts = new List<string>();
            foreach (object item in (List<object>)message["items"]) {
                foreach (var kind in (Dictionary<string, object>)item) {
                    var data = kind.Value as byte[];
                    if (data == null) continue;
                    if (kind.Key == "public.utf8-plain-text") texts.Add(Encoding.UTF8.GetString(data));
                    else if (!kinds.ContainsKey(kind.Key)) kinds[kind.Key] = data;
                }
            }
            Put(texts, kinds);
        } else if (what == "files" && on) {
            var names = new List<string>();
            foreach (object item in (List<object>)message["items"]) {
                string name = ((Dictionary<string, object>)item)["name"] as string;
                if (Incoming.Parts(name) != null && name.IndexOf('/') < 0) names.Add(name);
            }
            if (names.Count == 0) return;
            incoming.Expect((string)message["id"], names, Convert.ToInt64(message["total"]));
            Write(delegate() {
                SetClipboardData(Files, IntPtr.Zero);   // a promise: the files come when something asks for them
                Set(Effect, new byte[] { 1, 0, 0, 0 });  // a copy, not a move
            });
        }
    }

    void Put(List<string> texts, Dictionary<string, byte[]> kinds) {
        byte[] data, dib = null, png = null;
        if (texts.Count == 0 && kinds.TryGetValue("public.url", out data)) texts.Add(Encoding.UTF8.GetString(data));
        foreach (string kind in new[] { "public.png", "public.tiff", "public.jpeg" }) {
            if (png != null || !kinds.TryGetValue(kind, out data)) continue;
            try {
                using (var stream = new MemoryStream(data)) using (var picture = new Bitmap(stream)) {
                    dib = Dib(picture);
                    if (kind == "public.png") png = data;
                    else using (var made = new MemoryStream()) { picture.Save(made, ImageFormat.Png); png = made.ToArray(); }
                }
            } catch (Exception) { }   // a picture Windows can't read: the rest still goes
        }
        Write(delegate() {
            if (kinds.ContainsKey(Concealed)) { Set(Private, new byte[4]); Set(InHistory, new byte[4]); Set(InCloud, new byte[4]); }
            byte[] kind;
            if (kinds.TryGetValue("public.html", out kind)) Set(Html, ToWindowsHtml(Encoding.UTF8.GetString(kind)));
            if (kinds.TryGetValue("public.rtf", out kind)) Set(Rtf, kind);
            if (texts.Count > 0) {
                string text = string.Join("\n", texts.ToArray()).Replace("\r\n", "\n").Replace('\r', '\n').Replace("\n", "\r\n");
                Set(Text, Encoding.Unicode.GetBytes(text + "\0"));
            }
            if (png != null) Set(Png, png);
            if (dib != null) Set(Picture, dib);
        });
    }

    /// Empties the clipboard, which makes it this window's, then fills it.
    void Write(Action fill) {
        unwritten = null;
        if (!Open()) { unwritten = fill; return; }
        unread = false;
        try { EmptyClipboard(); fill(); } finally { CloseClipboard(); }
    }
    /// Another program may have it open for a moment, and nobody can open it while Windows is locked: what couldn't be put
    /// there, or read from it, waits here for the next try.
    bool Open() {
        for (int attempt = 0; attempt < 10; attempt++) { if (OpenClipboard(Handle)) return true; Thread.Sleep(25); }
        again.Start();
        return false;
    }
    readonly System.Windows.Forms.Timer again = new System.Windows.Forms.Timer { Interval = 500 };
    Action unwritten;
    bool unread;
    void TryAgain() {
        again.Stop();
        try { if (unwritten != null) Write(unwritten); else if (unread) Copied(); } catch (Exception) { }
    }
    static void Set(uint kind, byte[] data) {
        if (data.Length == 0) return;
        IntPtr memory = GlobalAlloc(2, new UIntPtr((uint)data.Length));
        if (memory == IntPtr.Zero) return;
        IntPtr at = GlobalLock(memory);
        if (at == IntPtr.Zero) { GlobalFree(memory); return; }
        Marshal.Copy(data, 0, at, data.Length);
        GlobalUnlock(memory);
        if (SetClipboardData(kind, memory) == IntPtr.Zero) GlobalFree(memory);
    }
    static byte[] Get(uint kind) {
        IntPtr memory = GetClipboardData(kind);
        if (memory == IntPtr.Zero) return null;
        ulong size = GlobalSize(memory).ToUInt64();
        if (size == 0 || size > Limit) return null;
        var data = new byte[size];
        IntPtr at = GlobalLock(memory);
        if (at == IntPtr.Zero) return null;
        Marshal.Copy(at, data, 0, data.Length);
        GlobalUnlock(memory);
        return data;
    }

    protected override void WndProc(ref Message message) {
        switch (message.Msg) {
            case 0x031D: try { Copied(); } catch (Exception) { } break;                     // WM_CLIPBOARDUPDATE
            case 0x0305: if ((uint)message.WParam.ToInt64() == Files) Paste(); break;        // WM_RENDERFORMAT
            case 0x0306: break;                                                              // WM_RENDERALLFORMATS: nothing is left behind
            default: base.WndProc(ref message); break;
        }
    }

    /// Something pastes the Mac's files: fetch them now, then say where they are.
    void Paste() {
        List<string> paths = null;
        try { paths = incoming.Fetch(); } catch (Exception) { }
        if (paths == null) return;
        byte[] names = Encoding.Unicode.GetBytes(string.Join("\0", paths.ToArray()) + "\0\0"), list = new byte[20 + names.Length];
        list[0] = 20;    // DROPFILES: the names start after it, in Unicode
        list[16] = 1;
        names.CopyTo(list, 20);
        Set(Files, list);
    }

    // MARK: To the Mac

    void Copied() {
        unread = false;
        if (!on || GetClipboardOwner() == Handle) return;
        var item = new Dictionary<string, object>();
        List<string> paths = null;
        if (!Open()) { unread = true; return; }
        unwritten = null;   // this copy is newer
        try {
            if (IsClipboardFormatAvailable(Files)) paths = Paths(GetClipboardData(Files));
            else {
                byte[] text = Get(Text), html = Get(Html), rtf = Get(Rtf), link = Get(Link);
                if (text != null) item["public.utf8-plain-text"] = Encoding.UTF8.GetBytes(Words(text).Replace("\r\n", "\n"));
                if (link != null) item["public.url"] = Encoding.UTF8.GetBytes(Words(link));
                if (html != null && (html = FromWindowsHtml(html)) != null) item["public.html"] = html;
                if (rtf != null) item["public.rtf"] = Trimmed(rtf);
                // Word and Excel add a picture of the text: then the text is what was meant.
                if (text == null || rtf == null) {
                    byte[] picture = Get(Png);
                    try { if (picture == null && IsClipboardFormatAvailable(Picture)) picture = ToPng(Get(Picture)); } catch (Exception) { }   // the rest still goes
                    if (picture != null) item["public.png"] = picture;
                }
                if (item.Count > 0 && IsClipboardFormatAvailable(Private)) item[Concealed] = new byte[0];
            }
        } finally { CloseClipboard(); }

        offered = null;
        if (paths != null && paths.Count > 0) {
            string id = Guid.NewGuid().ToString();
            lock (offeredPaths) { offeredPaths.Clear(); offeredPaths.AddRange(paths); }
            offered = id;
            Away(delegate() {   // counting a big folder takes a moment
                var items = new List<object>();
                long total = 0;
                var names = new Names();
                foreach (string path in paths) {
                    string name = names.Next(Path.GetFileName(path.TrimEnd('\\')));
                    bool folder = Directory.Exists(path);
                    if (name == "" || (!folder && !File.Exists(path))) continue;
                    long size = folder ? Size(new DirectoryInfo(Long(path))) : new FileInfo(Long(path)).Length;
                    total += size;
                    items.Add(new Dictionary<string, object> { { "name", name }, { "dir", folder }, { "size", size } });
                }
                if (items.Count == 0 || offered != id) return;
                var message = Say("files");
                message["id"] = id; message["items"] = items; message["total"] = total;
                wire.Send(message);
            });
        } else if (item.Count > 0) {
            long size = 0;
            foreach (object data in item.Values) size += ((byte[])data).Length;
            if (size > Limit) return;
            var message = Say("clip");
            message["items"] = new List<object> { item };
            Away(delegate() { wire.Send(message); });
        }
    }

    /// One after the other, off this window's thread.
    readonly Queue<Action> later = new Queue<Action>();
    bool working;
    void Away(Action act) {
        lock (later) {
            later.Enqueue(act);
            if (working) return;
            working = true;
        }
        ThreadPool.QueueUserWorkItem(delegate {
            while (true) {
                Action next;
                lock (later) { if (later.Count == 0) { working = false; return; } next = later.Dequeue(); }
                try { next(); } catch (Exception) { }
            }
        });
    }

    static long Size(DirectoryInfo folder) {
        long total = 0;
        try {
            foreach (var entry in folder.GetFileSystemInfos()) {
                if (IsLink(entry)) continue;
                var inside = entry as DirectoryInfo;
                total += inside != null ? Size(inside) : ((FileInfo)entry).Length;
            }
        } catch (UnauthorizedAccessException) { }
        return total;
    }
    /// A folder that is really a pointer somewhere else doesn't cross (a virtual Mac's links don't either).
    static bool IsLink(FileSystemInfo entry) { return entry is DirectoryInfo && (entry.Attributes & FileAttributes.ReparsePoint) != 0; }

    /// The Mac pasted: the copy's files go, a piece at a time.
    void SendFiles(string id) {
        List<string> paths;
        lock (offeredPaths) paths = new List<string>(offeredPaths);
        bool current = id != null && id == offered;
        ThreadPool.QueueUserWorkItem(delegate {
            var end = Say("done");
            try {
                if (!current) throw new IOException("that copy is no longer on the clipboard");
                var names = new Names();
                foreach (string path in paths) {
                    string name = names.Next(Path.GetFileName(path.TrimEnd('\\')));
                    if (name == "") continue;
                    if (Directory.Exists(path)) SendFolder(id, new DirectoryInfo(Long(path)), name); else SendFile(id, new FileInfo(Long(path)), name);
                }
            } catch (Exception e) { end = Say("failed"); end["why"] = e is IOException && !current ? e.Message : "Windows couldn't read a copied file"; }
            end["id"] = id ?? "";
            wire.Send(end);
        });
    }
    void SendFolder(string id, DirectoryInfo folder, string name) {
        wire.Send(new Dictionary<string, object> { { "t", "file" }, { "id", id }, { "kind", "dir" }, { "path", name } });
        var names = new Names();
        foreach (var entry in folder.GetFileSystemInfos()) {
            if (IsLink(entry)) continue;
            var inside = entry as DirectoryInfo;
            string path = name + "/" + names.Next(entry.Name);
            if (inside != null) SendFolder(id, inside, path); else SendFile(id, (FileInfo)entry, path);
        }
    }
    /// The names of one folder's files as the Mac takes them: at most 255 bytes long (a long Hindi or Chinese name is more), and
    /// all different (files picked in search results may share one).
    class Names {
        readonly HashSet<string> taken = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public string Next(string name) {
            if (name == "") return name;
            string end = Path.GetExtension(name), stem = Path.GetFileNameWithoutExtension(name), now = name;
            if (Encoding.UTF8.GetByteCount(end) > 100) { stem = name; end = ""; }
            for (int n = 2; ; n++) {
                int cut = stem.Length;
                while (Encoding.UTF8.GetByteCount(now) > 255) {
                    cut--;
                    if (cut > 0 && char.IsHighSurrogate(stem[cut - 1])) cut--;
                    now = stem.Substring(0, cut) + (n > 2 ? " " + (n - 1) : "") + end;
                }
                if (taken.Add(now)) return now;
                stem = stem.Substring(0, cut);
                now = stem + " " + n + end;
            }
        }
    }
    void SendFile(string id, FileInfo file, string name) {
        double changed = (file.LastWriteTimeUtc - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
        using (var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1)) {
            var buffer = new byte[Piece];
            for (bool first = true, last = false; !last; first = false) {
                int count = 0, got;
                while (count < Piece && (got = stream.Read(buffer, count, Piece - count)) > 0) count += got;
                last = count < Piece;
                byte[] data = buffer;
                if (last) { data = new byte[count]; Buffer.BlockCopy(buffer, 0, data, 0, count); }
                wire.Send(new Dictionary<string, object> { { "t", "file" }, { "id", id }, { "kind", "file" }, { "path", name }, { "data", data },
                    { "first", first }, { "last", last }, { "mode", 420 }, { "mtime", changed } });
            }
        }
    }

    static List<string> Paths(IntPtr drop) {
        var paths = new List<string>();
        if (drop == IntPtr.Zero) return paths;
        uint count = DragQueryFile(drop, 0xFFFFFFFF, null, 0);
        for (uint i = 0; i < count; i++) {
            var path = new StringBuilder((int)DragQueryFile(drop, i, null, 0) + 1);
            if (DragQueryFile(drop, i, path, path.Capacity) > 0) paths.Add(path.ToString());
        }
        return paths;
    }
    /// Windows' way to say "this path may be longer than 260 letters".
    internal static string Long(string path) {
        return path.StartsWith(@"\\?\") ? path : path.StartsWith(@"\\") ? @"\\?\UNC\" + path.Substring(2) : @"\\?\" + path;
    }

    // MARK: Kinds

    static string Words(byte[] unicode) { string text = Encoding.Unicode.GetString(unicode); int end = text.IndexOf('\0'); return end < 0 ? text : text.Substring(0, end); }
    static byte[] Trimmed(byte[] data) {
        int end = Array.IndexOf(data, (byte)0);
        if (end < 0) return data;
        var shorter = new byte[end];
        Buffer.BlockCopy(data, 0, shorter, 0, end);
        return shorter;
    }

    /// Windows puts a few lines before the page that say where it starts and ends, in bytes.
    static byte[] ToWindowsHtml(string page) {
        const string open = "<!--StartFragment-->", close = "<!--EndFragment-->";
        int body = page.IndexOf("<body", StringComparison.OrdinalIgnoreCase), end = page.LastIndexOf("</body", StringComparison.OrdinalIgnoreCase);
        int start = body < 0 ? -1 : page.IndexOf('>', body);
        if (start >= 0) { if (end <= start) end = page.Length; page = page.Substring(0, start + 1) + open + page.Substring(start + 1, end - start - 1) + close + page.Substring(end); }
        else page = "<html><body>" + open + page + close + "</body></html>";
        const string head = "Version:0.9\r\nStartHTML:{0:D10}\r\nEndHTML:{1:D10}\r\nStartFragment:{2:D10}\r\nEndFragment:{3:D10}\r\n";
        int before = string.Format(head, 0, 0, 0, 0).Length, from = page.IndexOf(open) + open.Length, to = page.LastIndexOf(close);
        return Encoding.UTF8.GetBytes(string.Format(head, before, before + Encoding.UTF8.GetByteCount(page),
            before + Encoding.UTF8.GetByteCount(page.Substring(0, from)), before + Encoding.UTF8.GetByteCount(page.Substring(0, to))) + page + "\0");
    }
    static byte[] FromWindowsHtml(byte[] data) {
        string head = Encoding.ASCII.GetString(data, 0, Math.Min(data.Length, 400));
        int from = Place(head, "StartHTML:"), to = Place(head, "EndHTML:");
        if (from <= 0 || to <= from) { from = Place(head, "StartFragment:"); to = Place(head, "EndFragment:"); }
        if (from <= 0 || to <= from || from >= data.Length) return null;
        string page = Encoding.UTF8.GetString(data, from, Math.Min(to, data.Length) - from).TrimEnd('\0');
        return Encoding.UTF8.GetBytes("<meta charset=\"utf-8\">" + page);
    }
    static int Place(string head, string name) {
        int at = head.IndexOf(name, StringComparison.Ordinal), value = 0;
        if (at < 0) return -1;
        for (at += name.Length; at < head.Length && char.IsDigit(head[at]) && value < 100000000; at++) value = value * 10 + head[at] - '0';
        return value;
    }

    /// A picture as every Windows program reads it: 24 bits, the last line first, see-through parts white.
    static byte[] Dib(Bitmap picture) {
        int width = picture.Width, height = picture.Height, row = (width * 3 + 3) / 4 * 4;
        var dib = new byte[checked(40 + row * height)];
        using (var flat = new Bitmap(width, height, PixelFormat.Format24bppRgb)) {
            using (var draw = Graphics.FromImage(flat)) { draw.Clear(Color.White); draw.DrawImage(picture, new Rectangle(0, 0, width, height)); }
            var bits = flat.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            for (int y = 0; y < height; y++) Marshal.Copy(new IntPtr(bits.Scan0.ToInt64() + (long)y * bits.Stride), dib, 40 + (height - 1 - y) * row, width * 3);
            flat.UnlockBits(bits);
        }
        BitConverter.GetBytes(40).CopyTo(dib, 0); BitConverter.GetBytes(width).CopyTo(dib, 4); BitConverter.GetBytes(height).CopyTo(dib, 8);
        dib[12] = 1; dib[14] = 24;
        BitConverter.GetBytes(row * height).CopyTo(dib, 20);
        BitConverter.GetBytes((int)(picture.HorizontalResolution / 0.0254)).CopyTo(dib, 24); BitConverter.GetBytes((int)(picture.VerticalResolution / 0.0254)).CopyTo(dib, 28);
        return dib;
    }
    /// A copied picture as a file would hold it (a BMP), then as PNG.
    static byte[] ToPng(byte[] dib) {
        if (dib == null || dib.Length < 40) return null;
        int head = BitConverter.ToInt32(dib, 0), bits = BitConverter.ToInt16(dib, 14), packing = BitConverter.ToInt32(dib, 16), colours = BitConverter.ToInt32(dib, 32);
        if (colours == 0 && bits <= 8) colours = 1 << bits;
        var file = new byte[14 + dib.Length];
        file[0] = (byte)'B'; file[1] = (byte)'M';
        BitConverter.GetBytes(file.Length).CopyTo(file, 2);
        BitConverter.GetBytes(14 + head + (head == 40 && packing == 3 ? 12 : 0) + colours * 4).CopyTo(file, 10);
        dib.CopyTo(file, 14);
        using (var stream = new MemoryStream(file)) using (var picture = new Bitmap(stream)) using (var made = new MemoryStream()) {
            picture.Save(made, ImageFormat.Png);
            return made.ToArray();
        }
    }

    [DllImport("user32.dll")] static extern bool AddClipboardFormatListener(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint RegisterClipboardFormat(string name);
    [DllImport("user32.dll")] static extern bool OpenClipboard(IntPtr window);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("user32.dll")] static extern bool EmptyClipboard();
    [DllImport("user32.dll")] static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")] static extern bool IsClipboardFormatAvailable(uint kind);
    [DllImport("user32.dll")] static extern IntPtr GetClipboardData(uint kind);
    [DllImport("user32.dll")] static extern IntPtr SetClipboardData(uint kind, IntPtr memory);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint flags, UIntPtr size);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalFree(IntPtr memory);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr memory);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr memory);
    [DllImport("kernel32.dll")] static extern UIntPtr GlobalSize(IntPtr memory);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern uint DragQueryFile(IntPtr drop, uint index, StringBuilder path, int size);
}

/// The Mac's copied files, as they arrive: into a folder of this account's own, one for each copy.
class Incoming {
    static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Sparehost\Clipboard");
    readonly object gate = new object();
    readonly Wire wire;
    string id, state = "none", folder;
    List<string> names;
    long total;
    DateTime heard;
    FileStream output;
    string writing;
    /// Where each path on the Mac is here: names Windows doesn't allow change, and two that would become one stay two.
    readonly Dictionary<string, string> places = new Dictionary<string, string>();
    readonly HashSet<string> taken = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

    /// How long a copy's files stay once they have come: a paste may still be copying out of their folder.
    static readonly TimeSpan Kept = TimeSpan.FromHours(1);
    public Incoming(Wire wire) { this.wire = wire; CleanUp(Kept); }

    public void Expect(string id, List<string> names, long total) {
        lock (gate) {
            Drop();
            this.id = id; this.names = names; this.total = total;
            state = "waiting";
            folder = Path.Combine(Root, DateTime.UtcNow.Ticks.ToString("x"));
            places.Clear();
            taken.Clear();
            foreach (string name in names) Place(new[] { name });
        }
        CleanUp(Kept);
    }
    string Place(string[] parts) {
        string mac = "", here = "";
        foreach (string part in parts) {
            mac += "/" + part;
            string known;
            if (!places.TryGetValue(mac, out known)) {
                string name = Allowed(part), stem = Path.GetFileNameWithoutExtension(name), end = Path.GetExtension(name);
                known = here == "" ? name : here + "\\" + name;
                for (int n = 2; !taken.Add(known); n++) known = (here == "" ? "" : here + "\\") + stem + " (" + n + ")" + end;
                places[mac] = known;
            }
            here = known;
        }
        return here;
    }
    /// Sync went off: the files that waited here go too.
    public void Forget() { lock (gate) { Drop(); id = null; state = "none"; } CleanUp(TimeSpan.Zero); }
    void Drop() {
        if (output != null) { output.Dispose(); output = null; }
        if (state == "coming") { state = "failed"; Monitor.PulseAll(gate); }
    }

    static void CleanUp(TimeSpan older) {
        try {
            foreach (string path in Directory.GetDirectories(Root)) {
                if (older > TimeSpan.Zero && DateTime.UtcNow - Directory.GetLastWriteTimeUtc(path) < older) continue;
                try { Directory.Delete(SharedClipboard.Long(path), true); } catch (Exception) { }
            }
        } catch (Exception) { }
    }

    /// The copy's files, fetched once: where they are, or null if they can't come.
    public List<string> Fetch() {
        lock (gate) {
            if (id == null) return null;
            if (state == "waiting" || state == "failed") {
                Directory.CreateDirectory(folder);
                if (new DriveInfo(Path.GetPathRoot(folder)).AvailableFreeSpace - total < 1L << 30) return null;   // a paste never fills the disk
                state = "coming";
                heard = DateTime.UtcNow;
                wire.Send(new Dictionary<string, object> { { "t", "fetch" }, { "id", id } });
            }
            while (state == "coming") {
                Monitor.Wait(gate, 1000);
                if (state == "coming" && (DateTime.UtcNow - heard).TotalSeconds > 30) Drop();
            }
            if (state != "done") return null;
            Directory.SetLastWriteTimeUtc(folder, DateTime.UtcNow);   // its hour starts now
            var paths = new List<string>();
            foreach (string name in names) {
                string path = Path.Combine(folder, Place(new[] { name }));
                if (File.Exists(path) || Directory.Exists(path)) paths.Add(path);
            }
            return paths.Count > 0 ? paths : null;
        }
    }

    public void Take(string what, Dictionary<string, object> message) {
        lock (gate) {
            if (state != "coming" || message["id"] as string != id) return;
            heard = DateTime.UtcNow;
            try {
                if (what == "file") { Keep(message); return; }
                if (output != null) { output.Dispose(); output = null; }
                state = what == "done" ? "done" : "failed";
                Monitor.PulseAll(gate);
            } catch (Exception) { Drop(); }
        }
    }

    void Keep(Dictionary<string, object> message) {
        var parts = Parts(message["path"] as string);
        if (parts == null || !places.ContainsKey("/" + parts[0])) throw new IOException();
        string path = SharedClipboard.Long(Path.Combine(folder, Place(parts)));
        if (message["kind"] as string == "dir") { Directory.CreateDirectory(path); return; }
        if ((bool)message["first"]) {
            if (output != null) output.Dispose();
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            output = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1);
            writing = path;
        }
        if (output == null || writing != path) throw new IOException();
        var data = (byte[])message["data"];
        output.Write(data, 0, data.Length);
        if (!(bool)message["last"]) return;
        output.Dispose();
        output = null;
        File.SetLastWriteTimeUtc(path, new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(Convert.ToDouble(message["mtime"])));
    }

    /// The names in a path that arrived, or null if it could lead out of the folder.
    public static string[] Parts(string path) {
        if (string.IsNullOrEmpty(path)) return null;
        string[] parts = path.Split('/');
        foreach (string part in parts) if (part == "" || part == "." || part == ".." || part.IndexOf('\0') >= 0) return null;
        return parts;
    }
    /// A Mac's file name as Windows allows it: no \ : * ? " < > |, no dot or space at the end, not a device's name.
    static string Allowed(string name) {
        var made = new StringBuilder(name.Normalize());
        for (int i = 0; i < made.Length; i++) if (made[i] < ' ' || "\\/:*?\"<>|".IndexOf(made[i]) >= 0) made[i] = '_';
        while (made.Length > 0 && (made[made.Length - 1] == '.' || made[made.Length - 1] == ' ')) made.Length--;
        string here = made.Length == 0 ? "_" : made.ToString(), stem = here.Split('.')[0].TrimEnd().ToUpperInvariant();
        bool device = stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL" || (stem.Length == 4 && (stem.StartsWith("COM") || stem.StartsWith("LPT")) && char.IsDigit(stem[3]));
        return device ? "_" + here : here;
    }
}

/// The port to the Mac: whole messages, read by one thread and written by any.
class Wire {
    const int Largest = 520 * 1024 * 1024, Step = 32 * 1024;
    readonly IntPtr port, reading = CreateEvent(IntPtr.Zero, true, false, null), sending = CreateEvent(IntPtr.Zero, true, false, null);
    readonly object turn = new object();
    long moved;
    /// How much has crossed in messages of any size (the one each second aside).
    public long Moved { get { return Interlocked.Read(ref moved); } }
    public Wire(IntPtr port) { this.port = port; }

    public void Send(Dictionary<string, object> message) {
        byte[] body = PropertyList.Write(message);
        if (body.Length > Largest) return;
        var head = BitConverter.GetBytes(body.Length);
        Array.Reverse(head);
        lock (turn) { Move(head, true); Move(body, true); }
    }
    public Dictionary<string, object> Receive() {
        var head = new byte[4];
        Move(head, false);
        Array.Reverse(head);
        int length = BitConverter.ToInt32(head, 0);
        if (length <= 0 || length > Largest) throw new IOException("not a message");
        var body = new byte[length];
        Move(body, false);
        return (Dictionary<string, object>)PropertyList.Read(body);
    }

    /// Writes or fills the whole buffer. A port that gives nothing is gone: the program ends, and the service starts it again.
    void Move(byte[] data, bool write) {
        var pin = GCHandle.Alloc(data, GCHandleType.Pinned);
        IntPtr overlapped = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(NativeOverlapped)));
        try {
            for (int at = 0; at < data.Length; ) {
                int count = Math.Min(Step, data.Length - at), moved = 0;
                Marshal.StructureToPtr(new NativeOverlapped { EventHandle = write ? sending : reading }, overlapped, false);
                IntPtr place = new IntPtr(pin.AddrOfPinnedObject().ToInt64() + at);
                bool done = write ? WriteFile(port, place, count, IntPtr.Zero, overlapped) : ReadFile(port, place, count, IntPtr.Zero, overlapped);
                if (!done && Marshal.GetLastWin32Error() != 997) Environment.Exit(0);
                if (!GetOverlappedResult(port, overlapped, out moved, true) || moved <= 0) Environment.Exit(0);
                at += moved;
            }
            if (data.Length > 4096) Interlocked.Add(ref this.moved, data.Length);
        } finally { Marshal.FreeHGlobal(overlapped); pin.Free(); }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateEvent(IntPtr security, bool manual, bool set, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadFile(IntPtr file, IntPtr data, int count, IntPtr moved, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteFile(IntPtr file, IntPtr data, int count, IntPtr moved, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetOverlappedResult(IntPtr file, IntPtr overlapped, out int moved, bool wait);
}

/// Apple's binary property list, as much of it as the messages use: text, numbers, yes or no, bytes, lists and dictionaries.
static class PropertyList {
    public static object Read(byte[] data) {
        if (data.Length < 40 || Encoding.ASCII.GetString(data, 0, 8) != "bplist00") throw new IOException("not a property list");
        int end = data.Length - 32, place = data[end + 6], mark = data[end + 7];
        long count = Number(data, end + 8, 8), top = Number(data, end + 16, 8), table = Number(data, end + 24, 8);
        if (count <= 0 || place < 1 || mark < 1 || table < 8 || table + count * place > end) throw new IOException("not a property list");
        Func<long, int, object> read = null;
        read = delegate(long index, int depth) {
            if (index < 0 || index >= count || depth > 16) throw new IOException("not a property list");
            int at = checked((int)Number(data, checked((int)(table + index * place)), place)), kind = data[at] >> 4, low = data[at] & 15;
            at++;
            if (kind == 0) return low == 9;
            if (kind == 1) return Number(data, at, 1 << low);
            if (kind == 2) {
                var bytes = new byte[1 << low];
                Buffer.BlockCopy(data, at, bytes, 0, bytes.Length);
                Array.Reverse(bytes);
                return low == 3 ? BitConverter.ToDouble(bytes, 0) : (double)BitConverter.ToSingle(bytes, 0);
            }
            int length = low;
            if (low == 15) { int size = 1 << (data[at] & 15); length = checked((int)Number(data, at + 1, size)); at += 1 + size; }
            if (kind == 4) { var bytes = new byte[length]; Buffer.BlockCopy(data, at, bytes, 0, length); return bytes; }
            if (kind == 5) return Encoding.ASCII.GetString(data, at, length);
            if (kind == 6) return Encoding.BigEndianUnicode.GetString(data, at, checked(length * 2));
            if (kind == 10) {
                var list = new List<object>();
                for (int i = 0; i < length; i++) list.Add(read(Number(data, at + i * mark, mark), depth + 1));
                return list;
            }
            if (kind == 13) {
                var made = new Dictionary<string, object>();
                for (int i = 0; i < length; i++) made[(string)read(Number(data, at + i * mark, mark), depth + 1)] = read(Number(data, at + (length + i) * mark, mark), depth + 1);
                return made;
            }
            throw new IOException("not a property list");
        };
        return read(top, 0);
    }

    static long Number(byte[] data, int at, int size) {
        long value = 0;
        if (size == 16) { at += 8; size = 8; }
        for (int i = 0; i < size; i++) value = value << 8 | data[at + i];
        return value;
    }

    public static byte[] Write(Dictionary<string, object> top) {
        var all = new List<object>();
        var inside = new Dictionary<int, int[]>();
        Gather(top, all, inside);
        var made = new MemoryStream();
        var places = new long[all.Count];
        made.Write(Encoding.ASCII.GetBytes("bplist00"), 0, 8);
        for (int i = 0; i < all.Count; i++) {
            places[i] = made.Position;
            object value = all[i];
            byte[] bytes = value as byte[];
            string text = value as string;
            if (value is bool) made.WriteByte((bool)value ? (byte)9 : (byte)8);
            else if (value is double) { made.WriteByte(0x23); var real = BitConverter.GetBytes((double)value); Array.Reverse(real); made.Write(real, 0, 8); }
            else if (bytes != null) { Head(made, 4, bytes.Length); made.Write(bytes, 0, bytes.Length); }
            else if (text != null) { Head(made, 6, text.Length); var letters = Encoding.BigEndianUnicode.GetBytes(text); made.Write(letters, 0, letters.Length); }
            else if (inside.ContainsKey(i)) {
                int[] parts = inside[i];
                if (value is List<object>) Head(made, 10, parts.Length); else Head(made, 13, parts.Length / 2);
                foreach (int part in parts) Big(made, part, 4);
            } else { made.WriteByte(0x13); Big(made, Convert.ToInt64(value), 8); }
        }
        long table = made.Position;
        foreach (long place in places) Big(made, place, 4);
        made.Write(new byte[] { 0, 0, 0, 0, 0, 0, 4, 4 }, 0, 8);
        Big(made, all.Count, 8); Big(made, 0, 8); Big(made, table, 8);
        return made.ToArray();
    }
    static int Gather(object value, List<object> all, Dictionary<int, int[]> inside) {
        int index = all.Count;
        all.Add(value);
        var list = value as List<object>;
        var pairs = value as Dictionary<string, object>;
        if (list != null) { var parts = new int[list.Count]; for (int i = 0; i < parts.Length; i++) parts[i] = Gather(list[i], all, inside); inside[index] = parts; }
        if (pairs != null) {
            var parts = new int[pairs.Count * 2];
            int i = 0;
            foreach (var pair in pairs) { parts[i] = Gather(pair.Key, all, inside); parts[pairs.Count + i] = Gather(pair.Value, all, inside); i++; }
            inside[index] = parts;
        }
        return index;
    }
    static void Head(Stream made, int kind, int length) {
        if (length < 15) { made.WriteByte((byte)(kind << 4 | length)); return; }
        made.WriteByte((byte)(kind << 4 | 15));
        made.WriteByte(0x12);
        Big(made, length, 4);
    }
    static void Big(Stream made, long value, int size) { for (int i = size - 1; i >= 0; i--) made.WriteByte((byte)(value >> (8 * i))); }
}
