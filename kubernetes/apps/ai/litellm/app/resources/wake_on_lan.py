"""Wake the GPU desktop before LiteLLM sends it a request.

The desktop hibernates while nobody uses it, and its network card wakes only
on a magic packet. Before a request to a model group with a deployment on the
desktop (the host in OLLAMA_BASE_URL, on one of the ports in WOL_PORTS), this
hook checks that port. If nothing answers, it sends a magic packet to the
desktop's address on UDP 9, repeats it every WOL_RESEND_SECONDS and waits up
to WOL_WAIT_SECONDS for the port to open. If the desktop doesn't come up, the
request fails with a 503 and later requests fail at once for
WOL_FAIL_HOLD_SECONDS, so a queue of callers doesn't wait in turn.

A refused connection means the desktop is up but the server on that port is
not, so the request fails at once without a magic packet.
"""

import asyncio
import os
import socket
import time
from urllib.parse import urlparse

from fastapi import HTTPException
from litellm._logging import verbose_proxy_logger as log
from litellm.integrations.custom_logger import CustomLogger


class WakeOnLan(CustomLogger):
    def __init__(self) -> None:
        super().__init__()
        self.host = urlparse(os.environ.get("OLLAMA_BASE_URL", "")).hostname
        mac = os.environ.get("OLLAMA_WOL_MAC", "").replace(":", "").replace("-", "")
        self.packet = b"\xff" * 6 + bytes.fromhex(mac) * 16 if len(mac) == 12 else None
        self.ports = {int(p) for p in os.environ.get("WOL_PORTS", "11434").split(",") if p.strip()}
        self.wait = float(os.environ.get("WOL_WAIT_SECONDS", "120"))
        self.resend = float(os.environ.get("WOL_RESEND_SECONDS", "15"))
        self.fail_hold = float(os.environ.get("WOL_FAIL_HOLD_SECONDS", "60"))
        self.locks: dict[int, asyncio.Lock] = {}
        self.failed_until: dict[int, float] = {}
        if not self.host or self.packet is None:
            log.warning("wake_on_lan: OLLAMA_BASE_URL or OLLAMA_WOL_MAC missing, hook disabled")

    async def _probe(self, port: int, timeout: float) -> str:
        """Return "open", "refused" or "down"."""
        try:
            _, writer = await asyncio.wait_for(asyncio.open_connection(self.host, port), timeout)
        except ConnectionRefusedError:
            return "refused"
        except (OSError, asyncio.TimeoutError):
            return "down"
        writer.close()
        try:
            await writer.wait_closed()
        except OSError:
            pass
        return "open"

    def _send_packet(self) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.sendto(self.packet, (self.host, 9))

    def _desktop_ports(self, model: str | None) -> set[int]:
        if not model:
            return set()
        from litellm.proxy.proxy_server import llm_router

        if llm_router is None:
            return set()
        # 1.115 moved deployments to registry(); get_model_list is its deprecated alias.
        registry = getattr(llm_router, "registry", None)
        try:
            deployments = registry().deployments(model) if callable(registry) else llm_router.get_model_list(model_name=model)
        except Exception:  # never fail a request because the lookup changed
            log.exception("wake_on_lan: could not list deployments for %s", model)
            return set()
        ports = set()
        for deployment in deployments or []:
            api_base = str((deployment.get("litellm_params") or {}).get("api_base") or "")
            if api_base.startswith("os.environ/"):
                api_base = os.environ.get(api_base.removeprefix("os.environ/"), "")
            url = urlparse(api_base)
            if url.hostname == self.host and url.port in self.ports:
                ports.add(url.port)
        return ports

    async def _wake(self, port: int) -> None:
        state = await self._probe(port, 1)
        if state == "open":
            return
        if state == "refused":
            raise HTTPException(status_code=503, detail=f"desktop is up but nothing listens on port {port}")
        if time.monotonic() < self.failed_until.get(port, 0):
            raise HTTPException(status_code=503, detail="desktop did not wake; not retrying yet")
        async with self.locks.setdefault(port, asyncio.Lock()):
            if await self._probe(port, 1) == "open":
                return
            if time.monotonic() < self.failed_until.get(port, 0):
                raise HTTPException(status_code=503, detail="desktop did not wake; not retrying yet")
            start = time.monotonic()
            next_send = start
            while time.monotonic() - start < self.wait:
                if time.monotonic() >= next_send:
                    self._send_packet()
                    next_send = time.monotonic() + self.resend
                if await self._probe(port, 2) == "open":
                    log.warning("wake_on_lan: desktop port %s up after %.0f s", port, time.monotonic() - start)
                    return
                await asyncio.sleep(2)
            self.failed_until[port] = time.monotonic() + self.fail_hold
            log.warning("wake_on_lan: desktop port %s still down after %.0f s", port, self.wait)
            raise HTTPException(status_code=503, detail=f"desktop did not wake within {self.wait:.0f} s")

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if not self.host or self.packet is None:
            return data
        for port in self._desktop_ports(data.get("model")):
            await self._wake(port)
        return data


proxy_handler_instance = WakeOnLan()
