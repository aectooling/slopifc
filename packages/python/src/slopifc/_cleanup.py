"""Model-owned nonblocking finalization, with no import-time threads.

CPython SimpleQueue operations are reentrant, including during GC. Failed
callbacks remain owned for a later drain; each drain attempts them only once.
Repeated failures (or asynchronous exceptions interrupting Python itself) cannot
promise eventual cleanup without another release. Forking active native calls
or inherited locked models is unsupported; fresh child models need no worker.
"""
import queue
import threading


class ModelLock:
    def __init__(self):
        self._lock = threading.RLock()
        self._pending = queue.SimpleQueue()
        self._draining = False

    def acquire(self, blocking=True, timeout=-1):
        return self._lock.acquire(blocking, timeout)

    def release(self):
        self._lock.release()
        # Must run AFTER unlocking: an enqueue racing with unlock either wins
        # its retry or is drained by this release (or the next lock winner).
        self.drain()

    def __enter__(self):
        self.acquire()
        return self

    def __exit__(self, *args):
        self.release()

    def __getattr__(self, name):
        return getattr(self._lock, name)

    def defer(self, release):
        self._pending.put(release)
        self.drain()

    def drain(self):
        failed = []
        try:
            while self._lock.acquire(False):
                if self._draining:
                    self._lock.release()
                    return
                self._draining = True
                try:
                    while True:
                        try:
                            callback = self._pending.get_nowait()
                        except queue.Empty:
                            break
                        try:
                            callback()
                        except BaseException:
                            failed.append(callback)
                        finally:
                            callback = None
                finally:
                    self._draining = False
                    self._lock.release()
                # Check AFTER unlocking, including this drain's own unlock.
                # A later publisher retries itself; a lock winner drains on exit.
                if self._pending.empty():
                    break
        finally:
            # Failed callbacks are retained, but never busy-retried in this drain.
            for callback in failed:
                self._pending.put(callback)


def finalize(lock, release, *, propagate=False):
    try:
        acquired = lock.acquire(blocking=False)
    except BaseException:
        acquired = lock.acquire(blocking=False)
    if not acquired:
        lock.defer(release)
        return
    try:
        release()
    except BaseException:
        try:
            release()
        except BaseException:
            lock.defer(release)
        if propagate:
            raise
    finally:
        lock.release()
