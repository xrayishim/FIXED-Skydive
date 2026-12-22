"""Geometry helpers for the local-only floating control panel."""
from dataclasses import dataclass


def clamp_position(center, top, width, height, screen_width, screen_height):
    """The whole panel remains reachable on the primary monitor."""
    return (max(0, min(int(center - width / 2), max(0, screen_width - width))),
            max(0, min(int(top), max(0, screen_height - height))))


def union(a, b):
    if a is None:
        return b
    return min(a[0],b[0]), min(a[1],b[1]), max(a[2],b[2]), max(a[3],b[3])


@dataclass
class IslandMask:
    """Cover both positions during a local move/resize/repaint."""
    current: tuple | None = None
    protected: tuple | None = None
    settle_at: float = 0.0

    def move(self, bounds, now):
        if bounds == self.current:
            return False
        self.protected = union(self.protected if now < self.settle_at else self.current, bounds)
        self.current = bounds
        self.settle_at = now + .45
        return True

    def area(self, now):
        return self.protected if now < self.settle_at else self.current
