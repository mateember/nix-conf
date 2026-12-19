"""SD-kártya kímélő, atomi állapotmentés (csak tényleges változáskor ír lemezre)."""

from __future__ import annotations

import json
import logging
import os
from pathlib import Path

from .models import PersistedState

logger = logging.getLogger(__name__)


class StateStore:
    def __init__(self, path: str | Path) -> None:
        self.path = Path(path)
        self._last_written_json: str | None = None

    def load(self) -> PersistedState:
        if not self.path.exists():
            return PersistedState()
        try:
            content = self.path.read_text(encoding="utf-8")
            self._last_written_json = content
            raw = json.loads(content)
            if not isinstance(raw, dict):
                return PersistedState()
            return PersistedState.from_dict(raw)
        except Exception as exc:
            logger.warning("Állapotfájl (%s) betöltése sikertelen, alapértelmezett indulás: %s", self.path, exc)
            return PersistedState()

    def save(self, state: PersistedState) -> bool:
        """Atomi mentés (tmp + os.replace). True, ha ténylegesen történt lemezírás."""
        serialized = json.dumps(state.to_dict(), ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if serialized == self._last_written_json:
            return False

        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = self.path.with_name(f".{self.path.name}.tmp")
        with tmp_path.open("w", encoding="utf-8") as fh:
            fh.write(serialized)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, self.path)
        self._last_written_json = serialized
        return True
