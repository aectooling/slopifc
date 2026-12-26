namespace SlopIfc.Tests;

internal static class EnumeratedPropertyChecks
{
    internal static void Run(Action<bool, string> check)
    {
        using var edit = IfcEditModel.Open("""
            ISO-10303-21;
            HEADER;
            FILE_SCHEMA(('IFC4'));
            ENDSEC;
            DATA;
            #1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);
            #2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);
            #3=IFCPROPERTYENUMERATION('PEnum_ElementStatus',(IFCLABEL('EXISTING'),IFCLABEL('DEMOLISH')),$);
            #4=IFCPROPERTYENUMERATEDVALUE('Status','phase',(IFCLABEL('EXISTING')),#3);
            #5=IFCPROPERTYENUMERATEDVALUE('Free',$,(IFCIDENTIFIER('A')),$);
            #6=IFCPROPERTYSET('0000000000000000000006',$,'Pset_WallCommon',$,(#4,#5));
            #7=IFCRELDEFINESBYPROPERTIES('0000000000000000000007',$,$,$,(#1,#2),#6);
            ENDSEC;
            END-ISO-10303-21;
            """u8.ToArray());
        const string set = "Pset_WallCommon";
        ulong Status(ulong wall) => edit.FindPropertyByName(wall, set, "Status")!.PropertyId;
        var before = edit.GetRevision();
        foreach (var (value, type) in new[] { ("OTHER", "IFCLABEL"), ("DEMOLISH", "IFCTEXT") })
        {
            try
            {
                edit.SetProperty(1, set, "Status", IfcEditValue.Text(value), new() { ValueType = type, Convert = true });
                throw new Exception("Accepted an invalid enumeration member");
            }
            catch (IfcEditException)
            {
                check(edit.GetRevision() == before && Status(1) == 4, "invalid selection left shared set intact");
            }
        }

        edit.SetProperty(1, set, "Status", IfcEditValue.Text("DEMOLISH"));
        var changed = Status(1);
        check(changed != 4 && Status(2) == 4, "isolated enumerated property");
        edit.Undo();
        check(Status(1) == 4, "undo enumeration split");
        edit.Redo();
        check(Status(1) == changed, "redo enumeration split");
        edit.SetProperty(1, set, "Status", IfcEditValue.Text("EXISTING"), new() { Convert = true, ValueType = "IFCLABEL" });
        edit.SetProperty(1, set, "Free", IfcEditValue.Text("B"));
        var free = edit.FindPropertyByName(1, set, "Free")!.PropertyId;
        using var saved = edit.SaveBuffered();
        using var model = IfcModel.Open(saved.Bytes);
        var status = model.Find(changed)!.Value;
        check(status.IsA("IfcPropertyEnumeratedValue") && status.GetAttribute("EnumerationReference").ReferenceId == 3 &&
            status.GetAttribute("Description").Text == "phase" && status.GetAttribute("EnumerationValues", 0, 0).Text == "EXISTING",
            "enumeration metadata and selection survive save");
        check(model.Find(free)!.Value.GetAttribute("EnumerationValues", 0).Text == "IFCIDENTIFIER" &&
            model.Find(free)!.Value.GetAttribute("EnumerationValues", 0, 0).Text == "B",
            "unreferenced enumeration keeps its wrapper");
    }
}
