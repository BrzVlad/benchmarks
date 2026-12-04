// Combines OSUBENCH logcat lines (frame timing) with an EventPipe trace (GC events) into a summary.
// Without a trace, Mono's logcat GC log (debug.mono.log mono_log_level=debug,mono_log_mask=gc) is used when present.
//
// Usage: OsuBenchAnalyzer --logcat <logcat.txt> --out <dir> [--trace <trace.nettrace>]

using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Diagnostics.Tracing;
using Microsoft.Diagnostics.Tracing.Analysis;
using Microsoft.Diagnostics.Tracing.Analysis.GC;
using Microsoft.Diagnostics.Tracing.Parsers.Clr;

var options = ParseArgs(args);
if (!options.TryGetValue("logcat", out var logcatPath) || !options.TryGetValue("out", out var outDir))
{
    Console.Error.WriteLine("Usage: OsuBenchAnalyzer --logcat <logcat.txt> --out <dir> [--trace <trace.nettrace>]");
    return 2;
}

Directory.CreateDirectory(outDir);
var log = BenchLog.Parse(logcatPath);
if (log.Frequency == 0)
{
    Console.Error.WriteLine($"No OSUBENCH FRAMELOG line found in {logcatPath}.");
    return 1;
}

GcTrace? trace = options.TryGetValue("trace", out var tracePath) ? GcTrace.Load(tracePath) : GcTrace.LoadMonoLogcat(logcatPath);
if (trace != null && tracePath == null)
    tracePath = logcatPath;

// Maps a Stopwatch timestamp from logcat onto the trace's relative-milliseconds timeline.
double? offsetMs = null;
double offsetSpreadMs = 0;
var markerOffsets = new List<MarkerOffset>();
if (trace != null)
{
    // The first marker also pays for EventSource initialization between the two timestamps, so it is not used for alignment.
    var offsets = trace.Markers
        .Where(m => m.Name != "started" && log.Phases.Any(p => p.Name == m.Name && p.Ts == m.Ts))
        .Select(m => m.TraceMs - log.TicksToMs(m.Ts))
        .Order()
        .ToList();
    if (offsets.Count > 0)
    {
        offsetMs = offsets[offsets.Count / 2];
        offsetSpreadMs = offsets[^1] - offsets[0];
        markerOffsets = trace.Markers
            .Where(m => log.Phases.Any(p => p.Name == m.Name && p.Ts == m.Ts))
            .Select(m => new MarkerOffset(m.Name, m.TraceMs - log.TicksToMs(m.Ts) - offsets[offsets.Count / 2]))
            .ToList();
    }
}

double? ToTrace(long ts) => offsetMs is double o ? log.TicksToMs(ts) + o : null;

var slowFrameRows = log.SlowFrames.Select(s =>
{
    double? endMs = ToTrace(s.Ts);
    var overlapping = endMs is double e && trace != null ? trace.Pauses.Where(p => p.StartMs < e && p.EndMs > e - s.DeltaMs).ToList() : new List<Pause>();
    double overlap = endMs is double e2 ? overlapping.Sum(p => Math.Min(p.EndMs, e2) - Math.Max(p.StartMs, e2 - s.DeltaMs)) : 0;
    return new SlowFrameRow(s.Ts, PhaseAt(s.Ts), s.DeltaMs, endMs, overlapping.Count, overlap,
        string.Join(' ', overlapping.SelectMany(p => p.GcNumbers).Distinct()));
}).ToList();

var cases = new List<CaseSummary>();
foreach (var start in log.Phases.Where(p => p.Name.StartsWith("measure-start:", StringComparison.Ordinal)))
{
    string ruleset = start.Name["measure-start:".Length..];
    var end = log.Phases.FirstOrDefault(p => p.Name == $"measure-end:{ruleset}" && p.Ts > start.Ts);
    if (end == null)
        continue;

    cases.Add(Summarize(ruleset, start.Ts, end.Ts));
}

CaseSummary? total = null;
if (cases.Count > 0)
    total = Combine(cases);


var report = new Report(
    log.Result,
    log.Info,
    trace == null ? null : new TraceInfo(trace.Source, tracePath!, trace.EventsLost, trace.Markers.Count, offsetMs, offsetSpreadMs, markerOffsets, trace.Gcs.Count, trace.Pauses.Count),
    cases,
    total,
    log.Cases);

WriteCsv(Path.Combine(outDir, "fps-windows.csv"), "ts,phase,trace_ms,frames,window_ms,fps,max_ms",
    log.Windows.Select(w => Row(w.Ts, PhaseAt(w.Ts), ToTrace(w.Ts), w.Frames, w.WindowMs, w.Fps, w.MaxMs)));
WriteCsv(Path.Combine(outDir, "slow-frames.csv"), "ts,phase,delta_ms,trace_end_ms,overlapping_pauses,pause_overlap_ms,gc_numbers",
    slowFrameRows.Select(s => Row(s.Ts, s.Phase, s.DeltaMs, s.TraceEndMs, s.OverlappingPauses, s.PauseOverlapMs, s.GcNumbers)));
if (trace != null)
{
    WriteCsv(Path.Combine(outDir, "gcs.csv"),
        "number,phase,start_ms,generation,type,reason,duration_ms,pause_ms,suspend_ms,heap_before_mb,heap_after_mb,promoted_mb,allocated_since_last_mb",
        trace.Gcs.Select(g => Row(g.Number, PhaseAtTrace(g.StartMs), g.StartMs, g.Generation, g.Type, g.Reason, g.DurationMs, g.PauseMs, g.SuspendMs,
            g.HeapBeforeMb, g.HeapAfterMb, g.PromotedMb, g.AllocatedSinceLastMb)));
    WriteCsv(Path.Combine(outDir, "pauses.csv"), "start_ms,phase,duration_ms,suspend_ms,suspend_reason,gc_numbers",
        trace.Pauses.Select(p => Row(p.StartMs, PhaseAtTrace(p.StartMs), p.DurationMs, p.SuspendMs, p.Reason, string.Join(' ', p.GcNumbers))));
}

File.WriteAllText(Path.Combine(outDir, "summary.json"), JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
string markdown = Markdown(report);
File.WriteAllText(Path.Combine(outDir, "summary.md"), markdown);
Console.WriteLine(markdown);
return log.Result == "PASS" ? 0 : 1;

CaseSummary Summarize(string name, long startTs, long endTs)
{
    var windows = log.Windows.Where(w => w.StartTs >= startTs && w.Ts <= endTs).ToList();
    var slow = log.SlowFrames.Where(s => s.Ts > startTs && s.Ts <= endTs).ToList();
    double durationMs = log.TicksToMs(endTs) - log.TicksToMs(startTs);
    double windowMs = windows.Sum(w => w.WindowMs);
    var windowFps = windows.Select(w => w.Fps).Order().ToList();

    var fps = new FpsSummary(
        windowMs > 0 ? windows.Sum(w => w.Frames) * 1000 / windowMs : 0,
        windowFps.Count > 0 ? windowFps[0] : 0,
        Percentile(windowFps, 0.05),
        windows.Count,
        slow.Count,
        slow.Sum(s => s.DeltaMs),
        slow.Count > 0 ? slow.Max(s => s.DeltaMs) : windows.DefaultIfEmpty().Max(w => w?.MaxMs ?? 0),
        TopFrames(slow, windows));

    GcSummary? gc = null;
    if (trace != null && ToTrace(startTs) is double traceStart && ToTrace(endTs) is double traceEnd)
    {
        var pauses = trace.Pauses.Where(p => p.StartMs >= traceStart && p.StartMs < traceEnd).Select(p => p.DurationMs).Order().ToList();
        var gcs = trace.Gcs.Where(g => g.StartMs >= traceStart && g.StartMs < traceEnd).ToList();
        var slowOverlap = slowFrameRows.Where(s => s.Ts > startTs && s.Ts <= endTs).ToList();
        gc = new GcSummary(
            gcs.Count,
            gcs.GroupBy(g => $"gen{g.Generation}-{g.Type}").OrderBy(g => g.Key).ToDictionary(g => g.Key, g => g.Count()),
            pauses.Count,
            pauses.Sum(),
            durationMs > 0 ? pauses.Sum() / durationMs * 100 : 0,
            Percentile(pauses, 0.5),
            Percentile(pauses, 0.95),
            Percentile(pauses, 0.99),
            pauses.Count > 0 ? pauses[^1] : 0,
            Top(pauses),
            gcs.Sum(g => g.AllocatedSinceLastMb),
            slowOverlap.Count(s => s.OverlappingPauses > 0),
            slowOverlap.Sum(s => s.PauseOverlapMs));
    }

    return new CaseSummary(name, durationMs / 1000, fps, gc);
}

CaseSummary Combine(List<CaseSummary> all)
{
    double seconds = all.Sum(c => c.Seconds);
    var fps = new FpsSummary(
        all.Sum(c => c.Fps.AverageFps * c.Seconds) / seconds,
        all.Min(c => c.Fps.MinWindowFps),
        all.Min(c => c.Fps.P5WindowFps),
        all.Sum(c => c.Fps.Windows),
        all.Sum(c => c.Fps.SlowFrames),
        all.Sum(c => c.Fps.SlowFrameMs),
        all.Max(c => c.Fps.MaxFrameMs),
        Top(all.SelectMany(c => c.Fps.TopFrameMs)));

    GcSummary? gc = null;
    if (all.All(c => c.Gc != null) && trace != null)
    {
        var pauses = new List<double>();
        foreach (var c in all)
        {
            var start = log.Phases.First(p => p.Name == $"measure-start:{c.Name}");
            var end = log.Phases.First(p => p.Name == $"measure-end:{c.Name}" && p.Ts > start.Ts);
            double s = ToTrace(start.Ts)!.Value, e = ToTrace(end.Ts)!.Value;
            pauses.AddRange(trace.Pauses.Where(p => p.StartMs >= s && p.StartMs < e).Select(p => p.DurationMs));
        }

        pauses.Sort();
        gc = new GcSummary(
            all.Sum(c => c.Gc!.Collections),
            all.SelectMany(c => c.Gc!.CollectionsByKind).GroupBy(k => k.Key).OrderBy(g => g.Key).ToDictionary(g => g.Key, g => g.Sum(k => k.Value)),
            pauses.Count,
            pauses.Sum(),
            pauses.Sum() / (seconds * 1000) * 100,
            Percentile(pauses, 0.5),
            Percentile(pauses, 0.95),
            Percentile(pauses, 0.99),
            pauses.Count > 0 ? pauses[^1] : 0,
            Top(pauses),
            all.Sum(c => c.Gc!.AllocatedMb),
            all.Sum(c => c.Gc!.SlowFramesOverlappingPause),
            all.Sum(c => c.Gc!.SlowFramePauseOverlapMs));
    }

    return new CaseSummary("all", seconds, fps, gc);
}

string PhaseAt(long ts) => log.Phases.LastOrDefault(p => p.Ts <= ts)?.Name ?? "startup";

string PhaseAtTrace(double traceMs) =>
    offsetMs is double o ? log.Phases.LastOrDefault(p => log.TicksToMs(p.Ts) + o <= traceMs)?.Name ?? "startup" : "";

static List<double> Top(IEnumerable<double> values) => values.OrderDescending().Take(5).ToList();

// Frames over the slow threshold are logged individually; shorter ones are only known as each 500 ms window's maximum.
// Slow frames already appear as their window's maximum, so only windows without one contribute their maximum.
static List<double> TopFrames(List<SlowFrame> slow, List<FpsWindow> windows) =>
    Top(slow.Select(s => s.DeltaMs).Concat(windows.Where(w => !slow.Any(s => s.Ts > w.StartTs && s.Ts <= w.Ts)).Select(w => w.MaxMs)));

static double Percentile(List<double> sorted, double p) =>
    sorted.Count == 0 ? 0 : sorted[Math.Max(0, (int)Math.Ceiling(p * sorted.Count) - 1)];

static string Row(params object?[] values) => string.Join(',', values.Select(v => v switch
{
    null => "",
    double d => d.ToString("0.###", CultureInfo.InvariantCulture),
    string s when s.Contains(',') || s.Contains('"') => $"\"{s.Replace("\"", "\"\"")}\"",
    _ => Convert.ToString(v, CultureInfo.InvariantCulture),
}));

static void WriteCsv(string path, string header, IEnumerable<string> rows) =>
    File.WriteAllLines(path, rows.Prepend(header));

static Dictionary<string, string> ParseArgs(string[] args)
{
    var result = new Dictionary<string, string>();
    for (int i = 0; i + 1 < args.Length; i += 2)
        result[args[i].TrimStart('-')] = args[i + 1];
    return result;
}

static string Markdown(Report r)
{
    var sb = new StringBuilder();
    string f(double v) => v.ToString("0.##", CultureInfo.InvariantCulture);
    string top(List<double> v) => v.Count == 0 ? "-" : string.Join(", ", v.Select(x => x.ToString("0.#", CultureInfo.InvariantCulture)));
    sb.AppendLine($"# osu! Android gameplay benchmark: {r.Result ?? "NO RESULT"}");
    sb.AppendLine();
    foreach (var key in new[] { "runtime", "corelib", "mono_android", "device", "android_api", "gc_server", "gc_latency_mode", "frame_sync" })
        if (r.Info.TryGetValue(key, out var value))
            sb.AppendLine($"- {key}: {value}");
    if (r.Trace is TraceInfo { Source: "mono-logcat" } mt)
        sb.AppendLine($"- gc data: Mono logcat GC log, {mt.Collections} GCs, {mt.Pauses} pauses, {mt.Markers} markers (alignment spread {f(mt.OffsetSpreadMs ?? 0)} ms)");
    else if (r.Trace is TraceInfo t)
        sb.AppendLine($"- trace: {t.Collections} GCs, {t.Pauses} suspensions, {t.EventsLost} events lost, {t.Markers} markers (alignment spread {f(t.OffsetSpreadMs ?? 0)} ms)");
    else
        sb.AppendLine("- trace: not collected");
    sb.AppendLine();
    sb.AppendLine(r.Trace?.Source == "mono-logcat"
        ? "Frame timing is the interval between draw-loop iterations (logcat). Pauses are the stop-the-world times SGen logs for each GC_MINOR, GC_MAJOR and GC_MAJOR_CONCURRENT_FINISH; each pause is placed to end at its log line's timestamp (1 ms resolution)."
        : "Frame timing is the interval between draw-loop iterations (logcat). Pauses are runtime suspensions (SuspendEE start to RestartEE end) from the trace.");
    sb.AppendLine();
    sb.AppendLine("| ruleset | s | avg FPS | min 500ms FPS | p5 500ms FPS | frames >30ms | longest 5 frames ms | GCs | pause total ms | pause % | pause p50 | p95 | p99 | longest 5 pauses ms | slow frames w/ pause |");
    sb.AppendLine("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|");
    foreach (var c in r.Cases.Append(r.Total).OfType<CaseSummary>())
    {
        var g = c.Gc;
        sb.AppendLine($"| {c.Name} | {f(c.Seconds)} | {f(c.Fps.AverageFps)} | {f(c.Fps.MinWindowFps)} | {f(c.Fps.P5WindowFps)} | {c.Fps.SlowFrames} | {top(c.Fps.TopFrameMs)} | "
                      + (g == null ? "- | - | - | - | - | - | - | - |" : $"{g.Collections} | {f(g.PauseTotalMs)} | {f(g.PausePercent)} | {f(g.PauseP50Ms)} | {f(g.PauseP95Ms)} | {f(g.PauseP99Ms)} | {top(g.TopPauseMs)} | {g.SlowFramesOverlappingPause}/{c.Fps.SlowFrames} |"));
    }
    if (r.Total?.Gc is GcSummary tg)
        sb.AppendLine().AppendLine("GCs by kind (measured): " + string.Join(", ", tg.CollectionsByKind.Select(k => $"{k.Key}={k.Value}")));
    return sb.ToString();
}

sealed record Phase(string Name, long Ts);
sealed record FpsWindow(long Ts, long StartTs, int Frames, double WindowMs, double Fps, double MaxMs);
sealed record SlowFrame(long Ts, double DeltaMs);
sealed record SlowFrameRow(long Ts, string Phase, double DeltaMs, double? TraceEndMs, int OverlappingPauses, double PauseOverlapMs, string GcNumbers);
sealed record FpsSummary(double AverageFps, double MinWindowFps, double P5WindowFps, int Windows, int SlowFrames, double SlowFrameMs, double MaxFrameMs, List<double> TopFrameMs);
sealed record GcSummary(int Collections, Dictionary<string, int> CollectionsByKind, int Pauses, double PauseTotalMs, double PausePercent,
                        double PauseP50Ms, double PauseP95Ms, double PauseP99Ms, double PauseMaxMs, List<double> TopPauseMs, double AllocatedMb,
                        int SlowFramesOverlappingPause, double SlowFramePauseOverlapMs);
sealed record CaseSummary(string Name, double Seconds, FpsSummary Fps, GcSummary? Gc);
// Deviation of each marker from the median logcat-to-trace clock offset.
sealed record MarkerOffset(string Name, double DeviationMs);
sealed record TraceInfo(string Source, string Path, long EventsLost, int Markers, double? OffsetMs, double? OffsetSpreadMs, List<MarkerOffset> MarkerDeviations, int Collections, int Pauses);
sealed record Report(string? Result, Dictionary<string, string> Info, TraceInfo? Trace, List<CaseSummary> Cases, CaseSummary? Total, List<string> AppCases);

sealed class BenchLog
{
    public long Frequency;
    public string? Result;
    public readonly Dictionary<string, string> Info = new();
    public readonly List<Phase> Phases = new();
    public readonly List<FpsWindow> Windows = new();
    public readonly List<SlowFrame> SlowFrames = new();
    public readonly List<string> Cases = new();

    public double TicksToMs(long ts) => ts * 1000.0 / Frequency;

    private static readonly Regex line = new(@"\bOSUBENCH\s*:\s(?<kind>[A-Z]+)\s?(?<rest>.*)$", RegexOptions.Compiled);
    private static readonly Regex pair = new(@"(?<k>\w+)=(?<v>\S+)", RegexOptions.Compiled);

    public static BenchLog Parse(string path)
    {
        var log = new BenchLog();
        foreach (string raw in File.ReadLines(path))
        {
            var m = line.Match(raw);
            if (!m.Success)
                continue;

            string rest = m.Groups["rest"].Value.TrimEnd('\r');
            var kv = pair.Matches(rest).ToDictionary(p => p.Groups["k"].Value, p => p.Groups["v"].Value);
            long L(string k) => long.Parse(kv[k], CultureInfo.InvariantCulture);
            double D(string k) => double.Parse(kv[k], CultureInfo.InvariantCulture);

            switch (m.Groups["kind"].Value)
            {
                case "INFO":
                    int eq = rest.IndexOf('=');
                    if (eq > 0)
                        log.Info[rest[..eq]] = rest[(eq + 1)..];
                    break;
                case "FRAMELOG":
                    log.Frequency = L("frequency");
                    break;
                case "PHASE":
                    log.Phases.Add(new Phase(kv["name"], L("ts")));
                    break;
                case "FPS":
                    log.Windows.Add(new FpsWindow(L("ts"), L("start_ts"), (int)L("frames"), D("window_ms"), D("fps"), D("max_ms")));
                    break;
                case "SLOW":
                    log.SlowFrames.Add(new SlowFrame(L("ts"), D("delta_ms")));
                    break;
                case "CASE":
                    log.Cases.Add(rest);
                    break;
                case "RESULT":
                    log.Result = rest;
                    break;
            }
        }

        return log;
    }
}

sealed record Marker(string Name, long Ts, double TraceMs);
sealed record Gc(int Number, double StartMs, int Generation, string Type, string Reason, double DurationMs, double PauseMs, double SuspendMs,
                 double HeapBeforeMb, double HeapAfterMb, double PromotedMb, double AllocatedSinceLastMb);
sealed record Pause(double StartMs, double EndMs, double SuspendMs, string Reason, List<int> GcNumbers)
{
    public double DurationMs => EndMs - StartMs;
}

sealed class GcTrace
{
    public string Source = "eventpipe";
    public readonly List<Marker> Markers = new();
    public readonly List<Gc> Gcs = new();
    public readonly List<Pause> Pauses = new();
    public long EventsLost;

    public static GcTrace Load(string path)
    {
        var result = new GcTrace();
        using var source = new EventPipeEventSource(path);

        source.NeedLoadedDotNetRuntimes();
        source.AddCallbackOnProcessStart(process => process.AddCallbackOnDotNetRuntimeLoad(runtime => runtime.GCEnd += (_, gc) =>
            result.Gcs.Add(new Gc(gc.Number, gc.StartRelativeMSec, gc.Generation, gc.Type.ToString(), gc.Reason.ToString(), gc.DurationMSec,
                gc.PauseDurationMSec, gc.SuspendDurationMSec, gc.HeapSizeBeforeMB, gc.HeapSizeAfterMB, gc.PromotedMB, gc.AllocedSinceLastGCMB))));

        // Raw suspensions: SuspendEEStart -> RestartEEStop is the time managed threads are stopped.
        double? suspendStart = null, suspendEnd = null;
        string reason = "";
        var gcsInPause = new List<int>();
        int? backgroundGc = null;
        source.Clr.GCSuspendEEStart += e =>
        {
            suspendStart = e.TimeStampRelativeMSec;
            suspendEnd = null;
            reason = e.Reason.ToString();
            gcsInPause = backgroundGc is int b ? new List<int> { b } : new List<int>();
        };
        source.Clr.GCSuspendEEStop += e => suspendEnd = e.TimeStampRelativeMSec;
        source.Clr.GCStart += e =>
        {
            if (suspendStart != null && !gcsInPause.Contains(e.Count))
                gcsInPause.Add(e.Count);
            if (e.Type == GCType.BackgroundGC)
                backgroundGc = e.Count;
        };
        source.Clr.GCStop += e =>
        {
            if (backgroundGc == e.Count)
                backgroundGc = null;
        };
        source.Clr.GCRestartEEStop += e =>
        {
            if (suspendStart is double s)
                result.Pauses.Add(new Pause(s, e.TimeStampRelativeMSec, (suspendEnd ?? s) - s, reason, gcsInPause));
            suspendStart = null;
        };

        source.Dynamic.All += e =>
        {
            if (e.ProviderName == "OsuBench" && e.EventName == "PhaseMarker")
                result.Markers.Add(new Marker((string)e.PayloadByName("name"), Convert.ToInt64(e.PayloadByName("timestamp")), e.TimeStampRelativeMSec));
        };

        source.Process();
        result.EventsLost = source.EventsLost;
        result.Gcs.Sort((a, b) => a.StartMs.CompareTo(b.StartMs));
        return result;
    }

    private static readonly Regex logcatTime = new(@"^(?<t>\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})\s", RegexOptions.Compiled);
    private static readonly Regex monoGc = new(@"\bMono\s*: (?<kind>GC_MINOR|GC_MAJOR|GC_MAJOR_CONCURRENT_FINISH): \((?<reason>[^)]*)\) time (?<time>[\d.]+)ms, stw (?<stw>[\d.]+)ms(?<rest>.*)$", RegexOptions.Compiled);
    private static readonly Regex osuPhase = new(@"\bOSUBENCH\s*: PHASE ts=(?<ts>\d+) name=(?<name>\S+)", RegexOptions.Compiled);
    private static readonly Regex kib = new(@"(?<k>promoted|in use:) (?<v>\d+)K", RegexOptions.Compiled);

    // Builds a GC timeline from SGen's per-collection log lines. Times are logcat milliseconds since the first line;
    // OSUBENCH PHASE lines act as the markers that align the frame log's Stopwatch timestamps with that timeline.
    public static GcTrace? LoadMonoLogcat(string path)
    {
        var result = new GcTrace { Source = "mono-logcat" };
        DateTime? origin = null;
        foreach (string raw in File.ReadLines(path))
        {
            string line = raw.TrimEnd('\r');
            var tm = logcatTime.Match(line);
            if (!tm.Success)
                continue;

            var time = DateTime.ParseExact(tm.Groups["t"].Value, "MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture);
            origin ??= time;
            if (time < origin)
                time = time.AddYears(1);
            double ms = (time - origin.Value).TotalMilliseconds;

            if (osuPhase.Match(line) is { Success: true } pm)
            {
                result.Markers.Add(new Marker(pm.Groups["name"].Value, long.Parse(pm.Groups["ts"].Value, CultureInfo.InvariantCulture), ms));
                continue;
            }

            var m = monoGc.Match(line);
            if (!m.Success)
                continue;

            double D(string g) => double.Parse(m.Groups[g].Value, CultureInfo.InvariantCulture);
            double stw = D("stw");
            string kind = m.Groups["kind"].Value switch
            {
                "GC_MINOR" => "Minor",
                "GC_MAJOR" => "Major",
                _ => "MajorConcurrent",
            };
            var sizes = kib.Matches(m.Groups["rest"].Value).ToList();
            double promotedMb = sizes.Where(x => x.Groups["k"].Value == "promoted").Sum(x => double.Parse(x.Groups["v"].Value, CultureInfo.InvariantCulture)) / 1024;
            double inUseMb = sizes.Where(x => x.Groups["k"].Value == "in use:").Sum(x => double.Parse(x.Groups["v"].Value, CultureInfo.InvariantCulture)) / 1024;
            int number = result.Gcs.Count + 1;
            result.Gcs.Add(new Gc(number, ms - stw, kind == "Minor" ? 0 : 2, kind, m.Groups["reason"].Value, D("time"), stw, 0, 0, inUseMb, promotedMb, 0));
            result.Pauses.Add(new Pause(ms - stw, ms, 0, m.Groups["reason"].Value, new List<int> { number }));
        }

        return result.Gcs.Count > 0 ? result : null;
    }
}
