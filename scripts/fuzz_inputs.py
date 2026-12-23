"""Input for scripts/fuzz: small models, damage to them, and a plain-text reader to check answers against."""
import collections
import functools
from pathlib import Path
import random
import re

ROOT = Path(__file__).resolve().parents[1]
ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$"

RECORD = re.compile(r"#(\d+)\s*=\s*([A-Za-z0-9_]*)\s*\(((?:'(?:[^']|'')*'|[^;'])*)\)\s*;")
TOKEN = re.compile(r"'(?:[^']|'')*'|\"[^\"]*\"|#\d+|[-+]?\d[\d.]*(?:[Ee][-+]?\d+)?|\.\w+\.|\w+|\s+|.", re.S)
BARE = re.compile(r"'(?:[^']|'')*'|/\*.*?\*/", re.S)
LINK = re.compile(r"IFC(REL|PROPERTY|ELEMENTQUANTITY|\w+TYPE$)", re.I)
HEAD = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('%s'));\nENDSEC;\nDATA;\n"
TAIL = "\nENDSEC;\nEND-ISO-10303-21;\n"
ODD = r"""$ * () (()) 0 -1 3 65536 4294967296 9223372036854775807 0. -1. 1.E-9 1.E16 1.E38 1.E155 1.E308 .T. .U. .AREA. '' 'a''b'
    '\X2\00E9\X0\' '\X2\D800\X0\' '\X2\00' '\' '§' "0" "1F" #0 #9999999 #4294967296 #18446744073709551615 (#0) ($,$) (1) (0.,0.,0.)
    ((1,2),(3)) IFCLABEL('x') IFCLABEL($) IFCREAL(1.E300) IFCPARAMETERVALUE(1.)""".split()
NESTS = (  # a record that refers to the one before it, its first reference, and where a model uses the last one
    ("IFCLOCALPLACEMENT({0},#9)", "$", ",#13,", ",{0},"), ("IFCBOOLEANRESULT(.UNION.,{0},{0})", "#20", "(#20)", "({0})"),
    ("IFCGEOMETRICSET(({1}))", "#20", "(#20)", "({0})"), ("IFCCOMPOSITEPROFILEDEF(.AREA.,$,({1}),$)", "#19", "SOLID(#19", "SOLID({0}"),
    ("IFCCOMPLEXPROPERTY('c',$,'u',({1}))", "#12", "',$,(#", "',$,({0},#"), ("IFCGROUP('g',$,$,$,{0})", "$", "#9999", "{0}"))


@functools.cache
def fixtures():
    """The repository's small models, the IFC text inside its Zig tests, and the entity types they use."""
    texts = [p.read_text("latin-1") for p in sorted((ROOT / "testdata").rglob("*")) if p.name.endswith((".ifc", ".ifc.txt"))]
    for path in sorted((ROOT / "src").rglob("*.zig")):
        for block in re.findall(r"(?:^[ \t]*\\\\.*\n)+", path.read_text("utf-8"), re.M):
            text = re.sub(r"^[ \t]*\\\\", "", block, flags=re.M)
            if len(text) < 60_000 and "{" not in text and re.search(r"^#\d+\s*=\s*IFC", text, re.M):
                texts.append(text if "DATA;" in text else HEAD % "IFC4" + text + TAIL)
    return texts, sorted({m[2].upper() for text in texts for m in RECORD.finditer(text)})


def arguments(text):
    parts, depth = [""], 0
    for token in TOKEN.findall(text):
        depth += (token == "(") - (token == ")")
        if token == "," and depth == 0:
            parts.append("")
        else:
            parts[-1] += token
    return parts


def damage(text, r):
    """Change a few records, half of the time ones that link others, and sometimes the bytes."""
    found = list(RECORD.finditer(text))
    if not found:
        return text
    rows = [[m[1], m[2], arguments(m[3])] for m in found]
    links, ids = [row for row in rows if LINK.match(row[1])], [row[0] for row in rows]
    for _ in range(r.choice((1, 1, 1, 2, 3, 5))):
        row = r.choice(links if links and r.random() < .5 else rows)
        args, i, what = row[2], r.randrange(len(row[2])), r.random()
        if what < .45:  # one token of one argument
            tokens = TOKEN.findall(args[i]) or ["$"]
            at = r.randrange(len(tokens))
            tokens[at] = "#" + r.choice([*ids, row[0]]) if tokens[at][0] == "#" and r.random() < .7 else r.choice(ODD)
            args[i] = "".join(tokens)
        elif what < .6:
            del args[r.randint(1, len(args)):]
        elif what < .7:
            args.insert(i, r.choice(ODD))
        elif what < .8 and args[i][:1] == "(":
            inner = args[i][1:-1]
            args[i] = r.choice(("()", f"({','.join([inner] * r.choice((2, 60, 2000)))})", "(" * 70 + inner + ")" * 70))
        elif what < .9:
            row[1] = r.choice(fixtures()[1])
        else:  # repeat, move or renumber a record
            rows.insert(r.randrange(len(rows)), [r.choice(ids), row[1], list(args)])
            if r.random() < .7 and row in rows:
                rows.remove(row)
    text = text[:found[0].start()] + "\n".join(f"#{a}={b}({','.join(c)});" for a, b, c in rows) + text[found[-1].end():]
    if r.random() < .15:
        at = r.randrange(len(text))
        text = r.choice((text[:at], text[:at] + r.choice("\0'\\;)(\"#\xff") + text[at:], text.replace("\n", "\r"), text.replace("ENDSEC;", "")))
    return text


def guid(number, r):
    """Mostly unique; sometimes a repeat, in another case, too short, or escaped."""
    text = "%022d" % (number - (r.random() < .08))
    return r.choices((text, "abcABC" + text[6:], text[:-1], text[:-1] + "''", text[:-1] + "\\X\\3" + text[-1]), (86, 8, 2, 2, 2))[0]


def property_model(r, schema=None):
    """A few walls with shared, typed, repeated and overridden property sets."""
    schema = schema or r.choice(("IFC4", "IFC4", "IFC2X3", "IFC4X3_ADD2"))
    old, last = schema == "IFC2X3", 30
    owner = "#1" if old else r.choice(("$", "#1"))
    rows = """#1=IFCOWNERHISTORY(#2,#3,$,.ADDED.,$,$,$,0);|#2=IFCPERSONANDORGANIZATION(#4,#5,$);|#3=IFCAPPLICATION(#5,'1','a','a');
        |#4=IFCPERSON($,'p',$,$,$,$,$,$);|#5=IFCORGANIZATION($,'o',$,$,$);|#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#9,$);
        |#8=IFCUNITASSIGNMENT((#10));|#9=IFCAXIS2PLACEMENT3D(#11,$,$);|#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);|#11=IFCCARTESIANPOINT((0.,0.,0.));
        |#12=IFCPROPERTYSINGLEVALUE('P',$,$,$);|#13=IFCLOCALPLACEMENT($,#9);|#17=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#7,$,.MODEL_VIEW.,$);
        |#18=IFCDIRECTION((0.,0.,1.));|#19=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,2.);|#20=IFCEXTRUDEDAREASOLID(#19,#9,#18,3.);
        |#21=IFCSHAPEREPRESENTATION(#17,'Body','SweptSolid',(#20));|#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#21));""".replace("\n        ", "").split("|")

    def add(kind, rest):
        nonlocal last
        last += r.choice((1, 1, 1, 2, 7))
        rows.append(f"#{last}={kind}(" + ("" if "VALUE" in kind else f"'{guid(last, r)}',{owner},") + rest + ");")
        return last

    refs = lambda ids, most=99: ",".join(f"#{i}" for i in r.sample(ids, r.randint(1, min(most, len(ids)))))
    project, building = add("IFCPROJECT", "'P',$,$,$,$,(#7),#8"), add("IFCBUILDING", "'B',$,$,#13,$,$,.ELEMENT.,$,$,$")
    storey = add("IFCBUILDINGSTOREY", "'L',$,$,#13,$,$,.ELEMENT.,0.")
    add("IFCRELAGGREGATES", f"$,$,#{project},(#{building})"), add("IFCRELAGGREGATES", f"$,$,#{building},(#{storey})")
    walls = [add("IFCWALL", f"'w{i}',$,$,#13,{r.choice(('$', '#22'))},$" + ",$" * (not old)) for i in range(r.choice((2, 3, 5, 8, 20)))]
    add("IFCRELCONTAINEDINSPATIALSTRUCTURE", f"$,$,({','.join(f'#{w}' for w in walls)}),#{storey}")
    values = [add("IFCPROPERTYSINGLEVALUE", f"'{r.choice('PQRS')}',$,{value},$") for value in r.choices(("IFCLABEL('a')", "IFCREAL(1.5)", "IFCBOOLEAN(.T.)", "$"), k=r.randint(2, 8))]
    sets = [add("IFCPROPERTYSET", f"'{r.choice('ABCD')}',$,({refs(values, 3)})") for _ in range(r.randint(1, 6))]
    for _ in range(r.randrange(3)):
        kind = add("IFCWALLTYPE", f"'t',$,$,({refs(sets, 2)}),$,$,$,.STANDARD.")
        add("IFCRELDEFINESBYTYPE", f"$,$,({refs(walls)}),#{kind}")
    for each in sets * r.choice((1, 1, 2)):
        members = refs(walls) + r.choice(("", "", f",#{r.choice(walls)}"))
        if old and r.random() < .3:
            add("IFCRELOVERRIDESPROPERTIES", f"$,$,({members}),#{each},({refs(values, 1)})")
        else:
            add("IFCRELDEFINESBYPROPERTIES", f"$,$,({members})," + (f"#{each}" if old or r.random() < .7 else f"IFCPROPERTYSETDEFINITIONSET(({refs(sets, 3)}))"))
    return HEAD % schema + "\n".join(rows if r.random() < .7 else r.sample(rows, len(rows))) + TAIL


def nested(r):
    """One record per level: a long chain, a cycle, or a small graph with very many paths."""
    record, first, use, instead = r.choice(NESTS)
    depth, width = r.choice(((3000, 1), (100, 1), (40, 2), (9, 4)))
    names = [first, *(f"#{100_000 + k}" for k in range(depth))]
    if r.random() < .25:
        names[0] = names[-1]
    rows = [f"{names[k + 1]}={record.format(names[k], ','.join([names[k]] * width))};" for k in range(depth)]
    return property_model(r, "IFC4").replace(use, instead.format(names[-1])).replace(TAIL, "\n" + "\n".join(rows) + TAIL)


def make(check, case, n, models):
    """Case n of a check: first the models given, then generated ones."""
    if n < len(models):
        return Path(models[n]).read_bytes()
    r = random.Random(case)
    if check == "files":
        text = damage(r.choices((r.choice(fixtures()[0]), property_model(r), nested(r)), (.75, .2, .05))[0], r)
    else:
        text = property_model(r) if r.random() < .7 else r.choice(fixtures()[0])
        if check == "edit" and r.random() < .3:
            text = damage(text, r)
    return text.encode("latin-1", "replace")


class Text:
    """The records of a file by plain text search, without slopifc."""

    def __init__(self, data):
        text = data.decode("latin-1")
        self.rows = {int(m[1]): (m[2].upper(), m[3]) for m in RECORD.finditer(text)}
        self.kinds = collections.defaultdict(list)
        for i, (kind, _) in self.rows.items():
            self.kinds[kind].append(i)
        bare = BARE.sub("''", text)
        self.missing = {int(x) for x in re.findall(r"#(\d+)", bare)} - {int(x) for x in re.findall(r"#(\d+)\s*=", bare)} - {0}

    def of(self, *kinds):
        return [i for kind in kinds for i in self.kinds.get(kind, ())]

    def argument(self, i, index):
        args = arguments(self.rows[i][1]) if i in self.rows else []
        return args[index] if index < len(args) else ""

    def refs(self, i, index):
        return [int(x) for x in re.findall(r"#(\d+)", BARE.sub("", self.argument(i, index)))]

    def holders(self, i):
        named = re.compile(rf"#0*{i}(?!\d)")
        return {h for h, (_, args) in self.rows.items() if named.search(args) and named.search(BARE.sub("", args))}


def bits(guid):
    """The 16 random bytes that make this GlobalId."""
    return functools.reduce(lambda number, letter: number * 64 + ALPHABET.index(letter), guid, 0).to_bytes(16, "big")
