"""A returned batch counts every product since the previous returned batch."""

import pytest

import slopifc


def pipes(excluded, openings):
    # Nine rows exercise more than one native worker run. Each excluded pipe
    # spans 40 km and fails the final render check even in a batch of its own.
    parts = []
    for i in range(9):
        shape = 23 if i in excluded else 21
        parts.append(f"#{100+i}=IFCPIPESEGMENT('p{i}',$,$,$,$,#12,#{shape},$,$);")
        if openings and i in excluded:
            # Off the axis, so this host also reports an uncut opening.
            parts.append(f"#{200+i}=IFCOPENINGELEMENT('o{i}',$,$,$,$,#32,#21,$,$);")
            parts.append(f"#{300+i}=IFCRELVOIDSELEMENT('r{i}',$,$,$,#{100+i},#{200+i});")
    return f"""ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCDIRECTION((0.,0.,1.));
#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#6=IFCUNITASSIGNMENT((#5));#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);
#8=IFCDIRECTION((0.919909908,0.388931671,0.049979169));#9=IFCDIRECTION((0.389418342,-0.921060994,0.));
#10=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.1875,0.0375);
#11=IFCAXIS2PLACEMENT3D(#1,#8,#9);#12=IFCLOCALPLACEMENT($,#11);
#13=IFCCARTESIANPOINT((40000.,0.,0.));#14=IFCAXIS2PLACEMENT3D(#13,$,$);
#15=IFCEXTRUDEDAREASOLID(#10,#2,#3,20.);#16=IFCEXTRUDEDAREASOLID(#10,#14,#3,20.);
#20=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#15));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));
#22=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#15,#16));#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));
#30=IFCCARTESIANPOINT((0.,10.,0.));#31=IFCAXIS2PLACEMENT3D(#30,$,$);#32=IFCLOCALPLACEMENT(#12,#31);
{''.join(parts)}
ENDSEC;END-ISO-10303-21;""".encode()


@pytest.mark.parametrize("workers", [1, 4])
@pytest.mark.parametrize("diagnostics", ["off", "best_effort"])
@pytest.mark.parametrize("target", [1, 8 * 1024 * 1024], ids=["byte", "spatial"])
@pytest.mark.parametrize("excluded,openings", [
    ({1}, False),
    ({0, 1, 4, 5, 8}, True),
    (set(range(9)), True),
], ids=["middle", "leading-consecutive-trailing", "all"])
def test_coverage_across_empty_batches(workers, diagnostics, target, excluded, openings):
    pytest.importorskip("numpy")
    options = slopifc.GeometryOptions(
        diagnostics=diagnostics, diagnostic_capacity=32 if diagnostics == "best_effort" else 0)
    limits = slopifc.GeometryBatchOptions(target_bytes=target)

    def counts(start, end):
        missing = sum(i in excluded for i in range(start, end))
        return slopifc.ProductCounts(end - start, end - start - missing, missing,
                                     missing if openings else 0)

    with slopifc.open_bytes(pipes(excluded, openings)) as model, model.iter_geometry(
            options, batches=limits, workers=workers) as batches:
        previous = 0
        for i in range(9):
            if i in excluded or (target > 1 and i < 8 and i + 1 not in excluded):
                continue
            batch = next(batches)
            assert batch.entities.express_ids.tolist() == [
                100 + j for j in range(previous, i + 1) if j not in excluded]
            assert batch.products == counts(previous, i + 1)
            assert batches.products == counts(0, i + 1)
            previous = i + 1

        # Only exhaustion exposes exclusions after the last returned batch.
        assert next(batches, None) is None
        assert batches.products == counts(0, 9)
        if diagnostics == "best_effort":
            assert [int(r["product_id"]) for r in batches.report["records"]
                    if r["detail"] == "render_precision"] == [100 + i for i in sorted(excluded)]
