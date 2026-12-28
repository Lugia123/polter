"""In-process authorization for a trusted Web Debugger host."""

from dataclasses import dataclass
from enum import Enum
from threading import Lock
from time import monotonic_ns


class Denied(PermissionError):
    """The requested session action is unauthorized or the page is busy."""


class Access(Enum):
    READ = "read"
    WRITE = "write"


def _validate_task(task):
    if type(task) is not int or task <= 0:
        raise ValueError("task must be a positive integer")


@dataclass(frozen=True)
class Caller:
    task: int
    terminal: str

    def __post_init__(self):
        _validate_task(self.task)
        if type(self.terminal) is not str or not self.terminal:
            raise ValueError("terminal must be a nonempty string")


@dataclass(frozen=True)
class Target:
    browser: str
    page: str
    document: str

    def __post_init__(self):
        for identifier in (self.browser, self.page, self.document):
            if type(identifier) is not str or not identifier:
                raise ValueError("target identifiers must be nonempty strings")

    @property
    def page_key(self):
        return (self.browser, self.page)


@dataclass(frozen=True, eq=False)
class Generation:
    target: Target
    task: int


@dataclass(frozen=True, eq=False)
class Lease:
    generation: Generation
    caller: Caller
    access: Access
    expires_at_ns: int


class Sessions:
    def __init__(self, *, clock=monotonic_ns):
        self._clock = clock
        self._lock = Lock()
        self._active = {}

    def authorize(self, *, target: Target, task: int) -> Generation:
        """Open a task's generation for one verified document."""
        _validate_task(task)
        with self._lock:
            if any(g.target.page_key == target.page_key for g in self._active):
                raise Denied("page already authorized")
            generation = Generation(target, task)
            self._active[generation] = set()
            return generation

    def grant(
        self, generation: Generation, *, caller: Caller, access: Access, ttl_ms: int
    ) -> Lease:
        """Grant this terminal a finite lease in the current generation."""
        if type(ttl_ms) is not int or ttl_ms <= 0:
            raise ValueError("ttl_ms must be a positive integer")
        if not isinstance(access, Access):
            raise ValueError("invalid access mode")
        with self._lock:
            leases = self._active.get(generation)
            if leases is None or caller.task != generation.task:
                raise Denied("inactive generation or wrong task")
            now = self._clock()
            expired = {lease for lease in leases if now >= lease.expires_at_ns}
            leases.difference_update(expired)
            if access is Access.WRITE and any(
                lease.access is Access.WRITE for lease in leases
            ):
                raise Denied("page already has a writer")
            lease = Lease(generation, caller, access, now + ttl_ms * 1_000_000)
            leases.add(lease)
            return lease

    def check(
        self, lease: Lease, *, caller: Caller, target: Target, access: Access
    ) -> None:
        """Require the same live lease at dispatch and at result delivery."""
        with self._lock:
            leases = self._active.get(lease.generation)
            if leases is None or lease not in leases:
                raise Denied("inactive lease")
            if caller != lease.caller or target != lease.generation.target:
                raise Denied("caller or target mismatch")
            if self._clock() >= lease.expires_at_ns:
                raise Denied("lease expired")
            if access is not Access.READ and access is not lease.access:
                raise Denied("access mode denied")

    def release(self, lease: Lease) -> None:
        """Release one terminal's lease, for example on terminal disconnect."""
        with self._lock:
            leases = self._active.get(lease.generation)
            if leases is not None:
                leases.discard(lease)

    def revoke(self, generation: Generation) -> None:
        """Invalidate the generation and all its leases."""
        with self._lock:
            self._active.pop(generation, None)
