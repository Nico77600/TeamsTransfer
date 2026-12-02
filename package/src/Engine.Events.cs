// =============================================================================
//  TeamsTransfer - engine: structured job events (JSON lines), keep awake, sleep detection
// -----------------------------------------------------------------------------
//  Author  : Nicolas Fabert
//  Version : 1.1.0
//
//  Every run writes one JSON object per line to events.jsonl in its job folder; the console and
//  the HTML report read that stream (EventTail).
//  Kinds: plan, step, object, wait, rate, warn, error, slept, info, result.
//  AwakeKeeper keeps Windows from entering idle sleep during long runs (SetThreadExecutionState
//  is per-thread, so a dedicated background thread holds it until Dispose).
// =============================================================================
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace TeamsTransfer
{
    /// <summary>Thread-safe JSON-lines event log. Each call flushes one complete UTF-8 line.</summary>
    public sealed class EventLog : IDisposable
    {
        public const int Version = 1;
        readonly object _lock = new object();
        readonly FileStream _fs;
        readonly Func<DateTime> _clock;
        readonly Timer _heartbeat;
        readonly double _sleptSeconds;
        DateTime _lastTick;
        bool _disposed;
        public string Path { get; private set; }
        public long Count { get; private set; }
        public DateTime LastEventUtc { get; private set; }

        public EventLog(string path, Func<DateTime> clock = null, int heartbeatMs = 5000, double sleptSeconds = 120)
        {
            if (string.IsNullOrEmpty(path)) throw new ArgumentException("Events file path is required.", nameof(path));
            Path = System.IO.Path.GetFullPath(path);
            string dir = System.IO.Path.GetDirectoryName(Path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            _fs = new FileStream(Path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete, 4096, FileOptions.WriteThrough);
            _clock = clock ?? (() => DateTime.UtcNow);
            _sleptSeconds = sleptSeconds;
            _lastTick = _clock();
            LastEventUtc = _lastTick;
            if (heartbeatMs > 0) _heartbeat = new Timer(_ => { try { Heartbeat(); } catch (Exception) { } }, null, heartbeatMs, heartbeatMs);
        }

        public static string Iso(DateTime utc) { return utc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture); }

        /// <summary>Detects a wall-clock jump larger than the sleep threshold and emits a slept event.</summary>
        public void Heartbeat() { CheckSlept(_clock()); }

        void CheckSlept(DateTime now)
        {
            DateTime from;
            lock (_lock) { from = _lastTick; _lastTick = now; }
            double gap = (now - from).TotalSeconds;
            if (gap > _sleptSeconds)
                WriteCore("slept", new Dictionary<string, object> { { "from", Iso(from) }, { "to", Iso(now) }, { "seconds", Math.Round(gap) } }, now);
        }

        public void Write(string kind, IDictionary fields)
        {
            if (string.IsNullOrEmpty(kind)) throw new ArgumentException("Event kind is required.", nameof(kind));
            DateTime now = _clock();
            if (kind != "slept") CheckSlept(now);
            WriteCore(kind, fields, now);
        }

        void WriteCore(string kind, IDictionary fields, DateTime now)
        {
            byte[] line;
            using (var ms = new MemoryStream())
            {
                using (var w = new Utf8JsonWriter(ms))
                {
                    w.WriteStartObject();
                    w.WriteNumber("v", Version);
                    w.WriteString("t", Iso(now));
                    w.WriteString("e", kind);
                    if (fields != null)
                        foreach (DictionaryEntry kv in fields)
                        {
                            string name = Convert.ToString(kv.Key, CultureInfo.InvariantCulture);
                            if (name == "v" || name == "t" || name == "e" || kv.Value == null) continue;
                            w.WritePropertyName(name);
                            Value(w, kv.Value);
                        }
                    w.WriteEndObject();
                }
                ms.WriteByte((byte)'\n');
                line = ms.ToArray();
            }
            lock (_lock)
            {
                if (_disposed) return;
                _fs.Write(line, 0, line.Length);
                _fs.Flush();
                Count++;
                LastEventUtc = now;
            }
        }

        static void Value(Utf8JsonWriter w, object v)
        {
            if (v == null) { w.WriteNullValue(); return; }
            if (v is string) { w.WriteStringValue((string)v); return; }
            if (v is bool) { w.WriteBooleanValue((bool)v); return; }
            if (v is DateTime) { w.WriteStringValue(Iso((DateTime)v)); return; }
            if (v is DateTimeOffset) { w.WriteStringValue(Iso(((DateTimeOffset)v).UtcDateTime)); return; }
            if (v is double || v is float || v is decimal)
            {
                double d = Convert.ToDouble(v, CultureInfo.InvariantCulture);
                if (double.IsNaN(d) || double.IsInfinity(d)) w.WriteNullValue(); else w.WriteNumberValue(d);
                return;
            }
            if (v is sbyte || v is byte || v is short || v is ushort || v is int || v is uint || v is long) { w.WriteNumberValue(Convert.ToInt64(v, CultureInfo.InvariantCulture)); return; }
            if (v is ulong) { w.WriteNumberValue((ulong)v); return; }
            if (v is Enum) { w.WriteStringValue(v.ToString()); return; }
            var dict = v as IDictionary;
            if (dict != null)
            {
                w.WriteStartObject();
                foreach (DictionaryEntry kv in dict)
                {
                    if (kv.Value == null) continue;
                    w.WritePropertyName(Convert.ToString(kv.Key, CultureInfo.InvariantCulture));
                    Value(w, kv.Value);
                }
                w.WriteEndObject();
                return;
            }
            var seq = v as IEnumerable;
            if (seq != null)
            {
                w.WriteStartArray();
                foreach (object o in seq) Value(w, o);
                w.WriteEndArray();
                return;
            }
            w.WriteStringValue(Convert.ToString(v, CultureInfo.InvariantCulture));
        }

        static Dictionary<string, object> D(params object[] kv)
        {
            var d = new Dictionary<string, object>();
            for (int i = 0; i + 1 < kv.Length; i += 2) d[(string)kv[i]] = kv[i + 1];
            return d;
        }

        public void Plan(string job, IEnumerable<KeyValuePair<string, string>> steps)
        {
            var list = new List<object>();
            foreach (var s in steps) list.Add(D("id", s.Key, "title", s.Value));
            Write("plan", D("job", job, "steps", list));
        }

        public void Step(string id, string state, long done = -1, long total = -1, long bytes = -1, long bytesTotal = -1, string msg = null)
        {
            Write("step", D("id", id, "state", state, "done", done >= 0 ? (object)done : null, "total", total >= 0 ? (object)total : null,
                "bytes", bytes >= 0 ? (object)bytes : null, "bytesTotal", bytesTotal >= 0 ? (object)bytesTotal : null, "msg", msg));
        }

        public void Wait(string reason, double seconds, int count = -1, double waited = -1)
        {
            Write("wait", D("reason", reason, "seconds", seconds, "count", count >= 0 ? (object)count : null, "waited", waited >= 0 ? (object)waited : null));
        }

        public void Rate(string window, double itemsPerSecond) { Write("rate", D("window", window, "itemsPerSecond", Math.Round(itemsPerSecond, 2))); }

        public void Warn(string code, string step, string key, string msg) { Write("warn", D("code", code, "step", step, "key", key, "msg", msg)); }

        public void Error(string code, string msg, string tech = null) { Write("error", D("code", code, "msg", msg, "tech", tech)); }

        public void Info(string msg) { Write("info", D("msg", msg)); }

        public void Result(int exit, bool complete, IDictionary counts = null, string next = null, string reason = null)
        {
            Write("result", D("exit", exit, "complete", complete, "counts", counts, "next", next, "reason", reason));
        }

        public void Dispose()
        {
            lock (_lock)
            {
                if (_disposed) return;
                _disposed = true;
            }
            if (_heartbeat != null) _heartbeat.Dispose();
            _fs.Dispose();
        }
    }

    public sealed class EventTailResult
    {
        public string[] Lines = new string[0];
        public long Offset;
    }

    /// <summary>Incremental line reader for events.jsonl by byte offset.</summary>
    public static class EventTail
    {
        public static EventTailResult Read(string path, long offset)
        {
            var r = new EventTailResult { Offset = offset };
            if (!File.Exists(path)) return r;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (fs.Length < offset) offset = 0;
                r.Offset = offset;
                long n = fs.Length - offset;
                if (n <= 0) return r;
                if (n > 64L * 1024 * 1024) n = 64L * 1024 * 1024;
                var buf = new byte[n];
                fs.Position = offset;
                int got = 0;
                while (got < n) { int k = fs.Read(buf, got, (int)(n - got)); if (k <= 0) break; got += k; }
                int last = got - 1;
                while (last >= 0 && buf[last] != (byte)'\n') last--;
                if (last < 0) return r;
                string text = new UTF8Encoding(false).GetString(buf, 0, last + 1);
                var lines = new List<string>();
                foreach (string l in text.Split('\n')) { string t = l.TrimEnd('\r'); if (t.Length > 0) lines.Add(t); }
                r.Lines = lines.ToArray();
                r.Offset = offset + last + 1;
            }
            return r;
        }
    }

    /// <summary>Prevents Windows idle sleep until Dispose. Held on its own background thread because SetThreadExecutionState is per-thread.</summary>
    public sealed class AwakeKeeper : IDisposable
    {
        const uint EsContinuous = 0x80000000, EsSystemRequired = 0x00000001;
        [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);

        readonly ManualResetEventSlim _started = new ManualResetEventSlim(false);
        readonly ManualResetEventSlim _release = new ManualResetEventSlim(false);
        readonly Thread _thread;
        bool _disposed;
        public bool Succeeded { get; private set; }
        public bool IsActive { get; private set; }
        public uint StateBeforeRelease { get; private set; }

        AwakeKeeper()
        {
            _thread = new Thread(Run) { IsBackground = true, Name = "TeamsTransfer keep awake" };
        }

        public static AwakeKeeper Begin()
        {
            var k = new AwakeKeeper();
            k._thread.Start();
            k._started.Wait(5000);
            return k;
        }

        void Run()
        {
            Succeeded = OperatingSystem.IsWindows() && SetThreadExecutionState(EsContinuous | EsSystemRequired) != 0;
            IsActive = Succeeded;
            _started.Set();
            _release.Wait();
            if (OperatingSystem.IsWindows()) StateBeforeRelease = SetThreadExecutionState(EsContinuous);
            IsActive = false;
        }

        public void Dispose()
        {
            lock (this) { if (_disposed) return; _disposed = true; }
            _release.Set();
            _thread.Join(5000);
            IsActive = false;
        }
    }
}
