"""Regenerate the Unicode 15.0 category transitions used by the XSD NFA."""

import struct
import unicodedata
from pathlib import Path

if __name__ == "__main__":
    if unicodedata.unidata_version != "15.0.0":
        raise SystemExit("Use Python with Unicode 15.0.0 data")
    output = bytearray()
    previous = None
    for codepoint in range(0x110000):
        category = unicodedata.category(chr(codepoint))
        value = 2 if category == "Nd" else int(category[0] not in "PZC")
        if value != previous:
            output.extend(struct.pack("<I", codepoint << 2 | value))
            previous = value
    Path(__file__).with_name("unicode-categories.bin").write_bytes(output)
