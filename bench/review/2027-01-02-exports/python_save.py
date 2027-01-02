"""Measure Python allocations during a streamed save, excluding native allocations."""
from hashlib import sha256
import json
from pathlib import Path
import sys
import tracemalloc

sys.path.insert(0, str(Path(sys.argv[1]).resolve()))
import slopifc


class Sink:
    def __init__(self):
        self.digest = sha256()
        self.size = self.max_chunk = 0

    def write(self, chunk):
        self.digest.update(chunk)
        self.size += len(chunk)
        self.max_chunk = max(self.max_chunk, len(chunk))
        return len(chunk)


with slopifc.open_for_edit(Path(sys.argv[2])) as model:
    for limit in (65536, 1048576):
        sink = Sink()
        tracemalloc.start()
        with model.write_to(sink, chunk_size=limit, mark_saved=False):
            pass
        peak = tracemalloc.get_traced_memory()[1]
        tracemalloc.stop()
        assert 0 < sink.max_chunk <= limit < sink.size
        print(json.dumps(dict(limit=limit, peak=peak, size=sink.size, largest=sink.max_chunk,
                              sha256=sink.digest.hexdigest())))
