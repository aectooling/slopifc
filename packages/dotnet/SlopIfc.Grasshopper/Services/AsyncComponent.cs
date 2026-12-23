using Grasshopper.Kernel;
using Rhino;
using System.Windows.Forms;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Background work Write IFC can see upstream of its Model input (section 4).</summary>
public interface IAsyncWork
{
    /// <summary>A request is in flight, or its result is ready but its scheduled publication has
    /// not run yet.</summary>
    bool IsPending { get; }
}

/// <summary>One captured request, one worker, and publication in a scheduled GH solution.</summary>
public abstract class AsyncComponent<T> : IfcComponent, IAsyncWork where T : class
{
    private readonly object gate = new();
    private readonly SemaphoreSlim workerGate = new(1, 1);
    private object? requestKey;
    private CancellationTokenSource? cancellation;
    private T? result;
    private Exception? error;
    private bool finished;
    private bool published;
    private bool cancelled;
    private string progress = "Working…";
    private string progressStage = string.Empty;
    private long lastProgress;
    private bool redrawPending;
    private long requestRevision;

    public bool IsWorking { get { lock (gate) return cancellation is not null && !finished; } }

    public bool IsPending
    {
        get { lock (gate) return looking is not null || RequestPending; }
    }
    private bool RequestPending => cancellation is not null && (!finished || (result is not null && !published));

    // The look at a file in flight; its answer may start a new request.
    private object? looking;
    // This solve is the first to show the request's result or failure.
    private bool delivers;
    /// <summary>Counts the changes <see cref="Look"/> found. A request that reads a file has it in its key.</summary>
    protected long FileRevision { get; private set; }

    /// <summary>Asks <paramref name="changed"/> off the UI thread whether the finished request must run again
    /// because its file changed. The result stays published meanwhile. Only on <paramref name="demand"/> does a
    /// cancelled request run again, or the solve that first shows a result or failure look: otherwise a file
    /// that another program is writing would be read again and again.</summary>
    protected void Look(Func<bool> changed, bool demand = false, Action? looked = null)
    {
        var look = new object();
        lock (gate)
        {
            if (RequestPending || ((cancelled || delivers) && !demand)) return;
            looking = look;
        }
        _ = Task.Run(() =>
        {
            var again = false;
            try { again = changed(); }
            catch (Exception) { /* The request itself reported what is wrong with its file. */ }
            RhinoApp.InvokeOnUiThread((Action)(() =>
            {
                lock (gate)
                {
                    if (!ReferenceEquals(looking, look)) return; // A later solve looks again.
                    looking = null;
                }
                looked?.Invoke();
                if (!again) return;
                FileRevision++;
                RefreshSolution();
            }));
        });
    }

    // A disabled component keeps no result, so it never holds an upstream model alive (for
    // example a file Open IFC is reloading, section 3.9).
    public override void ClearData()
    {
        base.ClearData();
        if (Locked) Reset();
    }

    /// <summary>Called on the GH UI thread. Cancellation prevents publication even when native parsing cannot stop yet.</summary>
    public void CancelCurrentWork()
    {
        lock (gate)
        {
            if (cancellation is null || finished) return;
            var key = requestKey;
            ResetLocked();
            requestKey = key;
            cancelled = true;
            Message = "Cancelled";
        }
        RefreshSolution();
    }

    /// <summary>Explicitly retries the cancelled request on the GH UI thread.</summary>
    public void RetryCurrentWork()
    {
        lock (gate)
        {
            if (!cancelled) return;
            ResetLocked();
        }
        RefreshSolution();
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        Menu_AppendItem(menu, "Cancel current work", (_, _) => CancelCurrentWork(), IsWorking);
        bool canRetry;
        lock (gate) canRetry = cancelled;
        Menu_AppendItem(menu, "Retry cancelled work", (_, _) => RetryCurrentWork(), canRetry);
    }

    private void RefreshSolution()
    {
        var document = OnPingDocument();
        var revision = requestRevision;
        void Refresh()
        {
            lock (gate)
                if (revision != requestRevision || OnPingDocument() != document) return;
            ExpireSolution(false);
            document?.ScheduleSolution(1);
        }
        void OnEnd(object sender, GH_SolutionEventArgs args)
        {
            document!.SolutionEnd -= OnEnd;
            Refresh();
        }
        if (document?.SolutionState == GH_ProcessStep.Process) document.SolutionEnd += OnEnd;
        else Refresh();
    }

    protected AsyncComponent(string name, string nickname, string description, string subcategory,
        GH_Exposure exposure = GH_Exposure.primary) : base(name, nickname, description, subcategory, exposure) { }
    protected virtual void Release(T value) { }
    protected virtual void Discard(T value) => Release(value);

    protected override void OnSolveError() => Reset();
    protected override void AfterSolveInstance()
    {
        if (!Solved) Reset(); // Required input disappeared: invalidate any pending work.
        base.AfterSolveInstance();
    }

    protected void Compute(object key, Func<CancellationToken, T> work, Action<T> publish)
        => Compute(key, (token, _) => work(token), publish);

    /// <summary>Like <see cref="Compute(object, Func{CancellationToken, Action{string}, T}, Action{T})"/>,
    /// with <paramref name="prepare"/> run on the calling (UI) thread only when <paramref name="key"/>
    /// starts new work, so a re-solve that matches the current key prepares nothing. The worker owns
    /// what it returns.</summary>
    protected void Compute<TInput>(object key, Func<TInput> prepare, Func<TInput, CancellationToken, Action<string>, T> work, Action<T> publish)
    {
        bool current;
        lock (gate) current = Equals(requestKey, key);
        if (current) Compute(key, (_, _) => throw new InvalidOperationException("The request is already current."), publish);
        else
        {
            var input = prepare();
            Compute(key, (token, report) => work(input, token, report), publish);
        }
    }

    protected void Compute(object key, Func<CancellationToken, Action<string>, T> work, Action<T> publish)
    {
        T? value;
        Exception? failure;
        lock (gate)
        {
            if (!Equals(requestKey, key))
            {
                ResetLocked();
                requestKey = key;
                cancellation = new();
                var source = cancellation;
                var document = OnPingDocument();
                _ = Task.Run(() => Complete(work, source, document));
            }
            value = result;
            failure = error;
            delivers = finished && !published;
            if (failure is not null) published = true;
            Message = cancelled ? "Cancelled" : finished ? string.Empty : progress;
        }
        if (failure is not null) AddRuntimeMessage(GH_RuntimeMessageLevel.Error, Failures.Describe(failure));
        else if (value is not null)
        {
            publish(value);
            lock (gate) published = true;
        }
    }

    private async Task Complete(Func<CancellationToken, Action<string>, T> work, CancellationTokenSource source, GH_Document? document)
    {
        T? value = null;
        Exception? failure = null;
        var acquired = false;
        try
        {
            // Parsing cannot cancel mid-open. Serialize workers so rapid path
            // changes cannot run several large native parsers concurrently.
            await workerGate.WaitAsync(source.Token).ConfigureAwait(false);
            acquired = true;
            source.Token.ThrowIfCancellationRequested();
            value = work(source.Token, status => ReportProgress(source, document, status));
        }
        catch (Exception problem) { failure = problem; }
        try
        {
            lock (gate)
            {
                if (!ReferenceEquals(source, cancellation))
                {
                    // A superseded result is discarded before the next worker may start, so that
                    // worker sees its release in progress (Open IFC's reload order).
                    if (value is not null) Discard(value);
                    source.Dispose();
                    return;
                }
                result = value;
                error = failure;
                finished = true;
            }
        }
        finally { if (acquired) workerGate.Release(); }
        if (document is null) return;
        // The worker never touches data access, parameters, or GH document state.
        RhinoApp.InvokeOnUiThread((Action)(() =>
        {
            void Schedule()
            {
                lock (gate)
                {
                    // Another solution may already have published this result
                    // before the queued UI callback runs. Keep those outputs.
                    if (!ReferenceEquals(source, cancellation) || published || OnPingDocument() != document) return;
                }
                // Mark the result dirty before scheduling: another solution may
                // erase this schedule, but will still publish the ready result.
                ExpireSolution(false);
                document.ScheduleSolution(1);
            }
            void OnEnd(object sender, GH_SolutionEventArgs args)
            {
                document.SolutionEnd -= OnEnd;
                Schedule();
            }
            // UI invokes can be reentrant while GH is solving. One-shot
            // deferral avoids expiring an object in the middle of its solve.
            if (document.SolutionState == GH_ProcessStep.Process) document.SolutionEnd += OnEnd;
            else Schedule();
        }));
    }

    private void ReportProgress(CancellationTokenSource source, GH_Document? document, string status)
    {
        source.Token.ThrowIfCancellationRequested();
        lock (gate)
        {
            if (!ReferenceEquals(source, cancellation) || finished) return;
            progress = status;
            // Count updates share a stage; stage transitions redraw immediately.
            var digit = status.AsSpan().IndexOfAnyInRange('0', '9');
            var stage = digit < 0 ? status : status[..digit];
            var now = Environment.TickCount64;
            if (redrawPending || (stage == progressStage && now - lastProgress < 100)) return;
            progressStage = stage;
            lastProgress = now;
            redrawPending = true;
        }
        RhinoApp.InvokeOnUiThread((Action)(() =>
        {
            lock (gate)
            {
                if (!ReferenceEquals(source, cancellation) || finished || OnPingDocument() != document) return;
                redrawPending = false;
                Message = progress;
            }
            Attributes?.ExpireLayout();
            global::Grasshopper.Instances.ActiveCanvas?.Invalidate();
        }));
    }

    protected void Reset() { lock (gate) ResetLocked(); }
    private void ResetLocked()
    {
        requestRevision++;
        looking = null; // A new request reads the file itself.
        // The running worker disposes its own source after noticing it is stale.
        cancellation?.Cancel();
        if (finished) cancellation?.Dispose();
        cancellation = null;
        requestKey = null;
        if (result is not null)
        {
            if (published) Release(result);
            else Discard(result);
        }
        result = null;
        error = null;
        finished = false;
        published = false;
        cancelled = false;
        progress = "Working…";
        progressStage = string.Empty;
        lastProgress = 0;
        redrawPending = false;
        Message = string.Empty;
    }

    public override void RemovedFromDocument(GH_Document document)
    {
        Reset();
        base.RemovedFromDocument(document);
    }
    public override void AddedToDocument(GH_Document document)
    {
        base.AddedToDocument(document);
        ExpireSolution(false);
    }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) Reset();
        base.DocumentContextChanged(document, context);
        if (context is GH_DocumentContext.Open or GH_DocumentContext.Loaded) ExpireSolution(false);
    }

}
