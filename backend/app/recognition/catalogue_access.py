"""Who may add covers to the catalogue (S4-06).

JamSCAN accounts live on the phone, so the server cannot check who is signed
in. Additions are therefore:

- **off** unless the server is started with ``JAMSCAN_ADDITIONS_KEY``;
- accepted only with that key in the ``X-JamScan-Key`` header. The app sends
  it, and only while a profile is signed in;
- **rate-limited** per device (``X-JamScan-Device``, else the client address)
  and per day for the whole server, so a leaked key cannot flood Discogs or
  the queue.

The key is built into the app, so it stops random clients, not someone who
unpacks the app. Checking each user would need accounts on the server.
"""

import hmac
import threading
import time
from collections import deque
from collections.abc import Callable

from fastapi import HTTPException, status

HOUR = 3600.0
DAY = 24 * HOUR


class AdditionsGuard:
    def __init__(
        self,
        key: str | None,
        per_device_per_hour: int = 10,
        per_day: int = 100,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._key = key or None
        self.per_device_per_hour = per_device_per_hour
        self.per_day = per_day
        self._clock = clock
        self._lock = threading.Lock()
        self._devices: dict[str, deque[float]] = {}
        self._server: deque[float] = deque()

    @property
    def enabled(self) -> bool:
        return self._key is not None

    def check(self, provided_key: str | None, device: str) -> None:
        """Raise 503 when additions are off, 401 for a wrong key and 429 over
        a limit; otherwise count this addition."""
        if self._key is None:
            raise HTTPException(
                status.HTTP_503_SERVICE_UNAVAILABLE,
                "Catalogue additions are off on this server.",
            )
        if not provided_key or not hmac.compare_digest(
            provided_key.encode(), self._key.encode()
        ):
            raise HTTPException(
                status.HTTP_401_UNAUTHORIZED, "Missing or wrong additions key."
            )
        now = self._clock()
        with self._lock:
            mine = self._devices.setdefault(device, deque())
            _drop_older(mine, now - HOUR)
            _drop_older(self._server, now - DAY)
            if len(mine) >= self.per_device_per_hour:
                raise _too_many(mine[0] + HOUR - now, "this device")
            if len(self._server) >= self.per_day:
                raise _too_many(self._server[0] + DAY - now, "this server today")
            mine.append(now)
            self._server.append(now)


def _drop_older(times: deque[float], limit: float) -> None:
    while times and times[0] <= limit:
        times.popleft()


def _too_many(wait: float, scope: str) -> HTTPException:
    return HTTPException(
        status.HTTP_429_TOO_MANY_REQUESTS,
        f"Too many catalogue additions from {scope}.",
        headers={"Retry-After": str(max(1, round(wait)))},
    )
