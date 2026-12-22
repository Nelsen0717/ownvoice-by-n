"""Single-worker lifetime and allocation policy; imports no inference runtime."""
import queue
import threading
import time

IDLE_SECONDS = 30.0
CACHE_LIMIT_BYTES = 64 * 1024 * 1024
INFERENCE_OPERATIONS = frozenset(("prepare_dictation", "transcribe", "polish", "translate", "ask", "synthesize", "stream_step", "stream_finish"))
class IdleModelPolicy:
    """Only inference completion extends the deadline; reads never keep it alive."""
    def __init__(self, seconds=IDLE_SECONDS, clock=time.monotonic):
        self.seconds = float(seconds)
        if self.seconds <= 0:
            raise ValueError("Idle interval must be positive")
        self.clock = clock
        self.deadline = None

    def completed(self, loaded):
        self.deadline = self.clock() + self.seconds if loaded else None

    def clear(self):
        self.deadline = None

    def remaining(self):
        return None if self.deadline is None else max(0.0, self.deadline - self.clock())

    def expired(self):
        return self.deadline is not None and self.remaining() == 0


class RequestInbox:
    """The reader thread only moves bounded lines; all model work stays serial.

    select()+TextIOWrapper.readline() can strand a second line in Python's
    buffer. A bounded inbox handles buffered lines, partial lines and EOF while
    letting the model-owning thread wake up at its idle deadline.
    """
    MAX_LINE = 1024 * 1024

    def __init__(self, stream):
        self.messages = queue.Queue(maxsize=8)
        self.thread = threading.Thread(target=self._read, args=(stream,), daemon=True)
        self.thread.start()

    def _read(self, stream):
        try:
            while True:
                line = stream.readline(self.MAX_LINE + 1)
                if not line:
                    break
                if len(line) > self.MAX_LINE:
                    self.messages.put(ValueError("請求太大"))
                    while line and not line.endswith("\n"):
                        line = stream.readline(self.MAX_LINE + 1)
                else:
                    self.messages.put(line)
        except Exception as error:
            self.messages.put(error)
        finally:
            self.messages.put(None)

    def get(self, timeout=None):
        return self.messages.get(timeout=timeout)
