"""Könnyűsúlyú Raspberry Pi rendszer-telemetria (csak stdlib, lemezírás nélkül)."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import shutil


@dataclass(frozen=True)
class SystemStats:
    cpu_temp_c: float | None = None
    ram_used_percent: float | None = None
    disk_used_percent: float | None = None
    uptime_hours: float | None = None


def read_cpu_temp(thermal_path: Path = Path("/sys/class/thermal/thermal_zone0/temp")) -> float | None:
    try:
        raw = thermal_path.read_text(encoding="utf-8").strip()
        return round(int(raw) / 1000.0, 1)
    except Exception:
        return None


def read_ram_used_percent(meminfo_path: Path = Path("/proc/meminfo")) -> float | None:
    try:
        values: dict[str, int] = {}
        for line in meminfo_path.read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) >= 2:
                key = parts[0].rstrip(":")
                if key in ("MemTotal", "MemAvailable"):
                    values[key] = int(parts[1])
        total = values.get("MemTotal", 0)
        avail = values.get("MemAvailable")
        if total <= 0 or avail is None:
            return None
        used_pct = ((total - avail) / total) * 100.0
        return round(max(0.0, min(100.0, used_pct)), 1)
    except Exception:
        return None


def read_disk_used_percent(path: str | Path = "/") -> float | None:
    try:
        usage = shutil.disk_usage(path)
        if usage.total <= 0:
            return None
        return round((usage.used / usage.total) * 100.0, 1)
    except Exception:
        return None


def read_uptime_hours(uptime_path: Path = Path("/proc/uptime")) -> float | None:
    try:
        raw = uptime_path.read_text(encoding="utf-8").strip().split()[0]
        return round(float(raw) / 3600.0, 1)
    except Exception:
        return None


def collect_system_stats() -> SystemStats:
    return SystemStats(
        cpu_temp_c=read_cpu_temp(),
        ram_used_percent=read_ram_used_percent(),
        disk_used_percent=read_disk_used_percent("/"),
        uptime_hours=read_uptime_hours(),
    )
