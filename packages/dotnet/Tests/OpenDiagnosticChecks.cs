using SlopIfc;
using System.Text;

internal static class OpenDiagnosticChecks
{
    internal static void Run(Action<bool, string> check)
    {
        const string head = "ISO-10303-21;\r\nHEADER;\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\nDATA;\r\n";
        const string end = "\r\nENDSEC;\r\nEND-ISO-10303-21;";
        var start = "\uFEFF" + head + "#73=IFCDIRECTION((";
        var source = Encoding.UTF8.GetBytes(start + "nan,0.));" + end);
        using (var reader = IfcModel.Open(source))
        using (var owner = IfcEditModel.Open(source))
        {
            var diagnostic = reader.Validate().GetProperty("diagnostics")[0];
            var position = diagnostic.GetProperty("byte_offset").GetInt32();
            check(diagnostic.GetProperty("instance_id").GetString() == "73" &&
                position == Encoding.UTF8.GetByteCount(start), diagnostic.ToString());
            // Explicit work budget selects v1. Unlimited validation uses v2.
            foreach (var budget in new ulong?[] { 1000, null })
            {
                try { owner.Validate(workBudget: budget); check(false, "expected live validation failure"); }
                catch (IfcEditException e)
                {
                    check(e.Code == IfcEditErrorCode.InvalidValue &&
                        e.Message.Contains($"MalformedToken at line 6, byte offset {position}, #73"), e.Message);
                }
            }
            check(owner.Validate(workBudget: 0).GetProperty("verdict").GetString() == "indeterminate",
                "a zero budget stops before decoding the bad row");
        }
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
        foreach (var (prefix, bad) in new[]
        {
            ("(", "nan\r\n,0.));"),
            ("(", "1E999,0.));"),
            ("(1. ", "'wrong\r\nextra',0.));"),
            ("(1.,0.)", ";#74=IFCWALL();"),
        })
        {
            var before = "\uFEFF" + head + "#1=VENDOR('ok');\r\n#73=IFCDIRECTION(" + prefix;
            var bytes = Encoding.UTF8.GetBytes(before + bad + end);
            var offset = Encoding.UTF8.GetByteCount(before);
            using var model = IfcModel.Open(bytes);
            var issue = model.Validate().GetProperty("diagnostics")[0];
            check(issue.GetProperty("instance_id").GetString() == "73" &&
                issue.GetProperty("byte_offset").GetInt32() == offset, issue.ToString());
            try { IfcEditModel.Open(bytes).Dispose(); check(false, "expected extension admission failure"); }
            catch (IfcException e) { check(e.Message.Contains($"line 7, byte offset {offset}, #73"), e.Message); }
        }
    }
}
