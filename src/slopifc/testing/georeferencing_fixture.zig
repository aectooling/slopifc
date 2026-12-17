const fixture = @import("step_fixture.zig");

pub const entities = [_][]const u8{
    "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
    "#2=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
    "#3=IFCUNITASSIGNMENT((#1));",
    "#4=IFCPROJECT('project',$,$,$,$,$,$,(#10,#11,#12),#3);",
    "#5=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);",
    "#6=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.3048),#2);",
    "#7=IFCCONVERSIONBASEDUNIT(#5,.LENGTHUNIT.,'FOOT',#6);",
    "#10=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#31,#34);",
    "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#31,$);",
    "#12=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#31,$);",
    "#13=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#10,$,.MODEL_VIEW.,$);",
    "#14=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#14,$,.MODEL_VIEW.,$);",
    "#20=IFCPROJECTEDCRS('EPSG:1234',$,'Datum',$,'Projection','Zone',#2);",
    "#21=IFCPROJECTEDCRS('Feet',$,$,$,$,$,#7);",
    "#22=IFCPROJECTEDCRS('Inherited',$,$,$,$,$,$);",
    "#30=IFCCARTESIANPOINT((1000.,2000.,3000.));",
    "#31=IFCAXIS2PLACEMENT3D(#30,#32,#33);",
    "#32=IFCDIRECTION((0.,0.,2.));",
    "#33=IFCDIRECTION((0.,2.,0.));",
    "#34=IFCDIRECTION((1.,0.));",
};

pub const operation = "#18446744073709551615=IFCMAPCONVERSION(#10,#20,500.,600.,10.,3.,4.,0.001);";
pub const source = fixture.document("IFC4", &(entities ++ .{operation}));
