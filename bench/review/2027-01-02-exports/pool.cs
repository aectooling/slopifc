// Run with the .NET 10 SDK. Enable pool events only around the save.
#:project ../../../packages/dotnet/SlopIfc/SlopIfc.csproj
#:property PublishAot=false
using System.Diagnostics.Tracing;
using SlopIfc;

using var model = IfcEditModel.Open(args[0]);
using var listener = new RentListener();
listener.Collect = true;
using var saved = model.WriteTo(Stream.Null, chunkSize: 1 << 20, markSaved: false);
listener.Collect = false;
if ((ulong)listener.Largest < saved.ByteCount || saved.ByteCount == 0)
    throw new Exception("Expected one small chunk and a corresponding pool rental");
Console.WriteLine($"Saved {saved.ByteCount} bytes. Largest rental {listener.Largest} bytes.");

sealed class RentListener : EventListener
{
    public bool Collect;
    public int Largest;
    protected override void OnEventSourceCreated(EventSource source)
    {
        if (source.Name == "System.Buffers.ArrayPoolEventSource")
            EnableEvents(source, EventLevel.Verbose);
    }
    protected override void OnEventWritten(EventWrittenEventArgs e)
    {
        if (Collect && e.EventName == "BufferRented" && e.Payload?[1] is int bytes)
            Largest = Math.Max(bytes, Largest);
    }
}
