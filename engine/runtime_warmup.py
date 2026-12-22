"""Prepare Python text libraries while speech is being recorded, without weights.

One daemon thread per worker, at most one attempt. It never calls load/generate,
touches personal data, downloads anything, or keeps a model alive. A short
utterance can continue through ASR without waiting for the import to finish.
"""
import importlib
import threading


class TextRuntimeWarmup:
    def __init__(self, importer=None):
        self._importer = importer or (lambda: importlib.import_module("mlx_lm"))
        self._lock = threading.Lock()
        self._started = False
        self.ready = threading.Event()
        self.finished = threading.Event()

    def start(self):
        with self._lock:
            if self._started:
                return
            self._started = True
        def run():
            try:
                self._importer()
                self.ready.set()
            except Exception:
                # Normal polish retains its existing error/retry behavior.
                pass
            finally:
                self.finished.set()
        threading.Thread(target=run, name="ownvoice-text-import", daemon=True).start()
