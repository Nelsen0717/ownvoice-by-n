"""Runtime privacy boundary. The model downloader must never import this module."""
import os
import socket


class OfflineViolation(PermissionError):
    pass


def enforce_offline():
    for key in ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_DATASETS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "DO_NOT_TRACK"):
        os.environ[key] = "1"
    os.environ["TOKENIZERS_PARALLELISM"] = "false"
    os.environ["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
    if getattr(socket, "_ownvoice_guard", False):
        return
    original = socket.socket

    class LocalSocket(original):
        def connect(self, address):
            if self.family in (socket.AF_INET, socket.AF_INET6):
                raise OfflineViolation("原聲推理程序禁止網路連線")
            return super().connect(address)

        def connect_ex(self, address):
            if self.family in (socket.AF_INET, socket.AF_INET6):
                raise OfflineViolation("原聲推理程序禁止網路連線")
            return super().connect_ex(address)

        def sendto(self, *args):
            if self.family in (socket.AF_INET, socket.AF_INET6):
                raise OfflineViolation("原聲推理程序禁止網路連線")
            return super().sendto(*args)

    def no_dns(*args, **kwargs):
        raise OfflineViolation("原聲推理程序禁止 DNS 查詢")

    socket.socket = LocalSocket
    socket.getaddrinfo = no_dns
    socket._ownvoice_guard = True
