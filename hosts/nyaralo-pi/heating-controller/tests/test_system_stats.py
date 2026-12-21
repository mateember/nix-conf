"""Unit tesztek a Pi rendszer-telemetria modulhoz."""

from __future__ import annotations

from pathlib import Path

from app.system_stats import (
    read_cpu_temp,
    read_disk_used_percent,
    read_ram_used_percent,
    read_uptime_hours,
)


def test_read_cpu_temp(tmp_path: Path) -> None:
    f = tmp_path / "temp"
    f.write_text("47850\n", encoding="utf-8")
    assert read_cpu_temp(f) == 47.9
    assert read_cpu_temp(tmp_path / "missing") is None


def test_read_ram_used_percent(tmp_path: Path) -> None:
    f = tmp_path / "meminfo"
    f.write_text(
        "MemTotal:        1000000 kB\n"
        "MemFree:          100000 kB\n"
        "MemAvailable:     650000 kB\n",
        encoding="utf-8",
    )
    assert read_ram_used_percent(f) == 35.0
    assert read_ram_used_percent(tmp_path / "missing") is None


def test_read_uptime_hours(tmp_path: Path) -> None:
    f = tmp_path / "uptime"
    f.write_text("9000.50 18000.00\n", encoding="utf-8")
    assert read_uptime_hours(f) == 2.5
    assert read_uptime_hours(tmp_path / "missing") is None


def test_read_disk_used_percent(tmp_path: Path) -> None:
    pct = read_disk_used_percent(tmp_path)
    assert pct is not None
    assert 0.0 <= pct <= 100.0
