using SlopIfc;
using System.Text;

internal static class OpenDiagnosticChecks
{
    internal static void Run(Action<bool, string> check)
    {
        const string head = "ISO-10303-21;\r\nHEADER;\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\nDATA;\r\n";
        const string end = "\r\nENDSEC;\r\nEND-ISO-10303-21;";
        foreach (var (prefix, suffix, reason) in new[]
        {
            ("#73=IFCWALL('D:", @"\Office');", @"\O is not a STEP escape"),
            ("#73 /* #9 */ ", "IFCWALL();", "expected '='"),
            ("#73=IFCWALL(); ", "#73=IFCWALL();", "duplicate STEP record id"),
        })
        {
            var data = Encoding.UTF8.GetBytes(head + prefix + suffix + end);
            var location = $"line 6, byte offset {head.Length + prefix.Length}, #73";
            try { IfcModel.Open(data).Dispose(); check(false, "expected open failure"); }
            catch (IfcException e)
            {
                check(e.NativeStatus == 3 && e.Message.Contains(location) && e.Message.Contains(reason), e.Message);
            }
            try { IfcEditModel.Open(data).Dispose(); check(false, "expected edit open failure"); }
            catch (IfcException e) { check(e.Message.Contains(location) && e.Message.Contains(reason), e.Message); }
        }
        var source = head + "#73=IFCDIRECTION((nan,0.));" + end;
        using var model = IfcModel.Open(Encoding.UTF8.GetBytes(source));
        var issue = model.Validate().GetProperty("diagnostics")[0];
        check(issue.GetProperty("instance_id").GetString() == "73" &&
            issue.GetProperty("byte_offset").GetInt32() == source.IndexOf("nan", StringComparison.Ordinal), issue.ToString());
    }
}
