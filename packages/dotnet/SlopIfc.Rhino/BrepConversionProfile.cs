using System.Diagnostics;

namespace SlopIfc.Rhino;

/// <summary>Worker wall time; volume/area counters are nested within verification. Diagnostic only.</summary>
public sealed class BrepConversionProfile
{
    private readonly Dictionary<string, double> milliseconds = [];
    public IReadOnlyDictionary<string, double> Milliseconds => milliseconds;
    internal void Add(string phase, double elapsed) => milliseconds[phase] = milliseconds.GetValueOrDefault(phase) + elapsed;
    internal IDisposable Measure(string phase) => new Measurement(this, phase);
    private sealed class Measurement(BrepConversionProfile owner, string phase) : IDisposable
    {
        private readonly long started = Stopwatch.GetTimestamp();
        public void Dispose() => owner.milliseconds[phase] = owner.milliseconds.GetValueOrDefault(phase) + Stopwatch.GetElapsedTime(started).TotalMilliseconds;
    }
}
