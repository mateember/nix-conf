"""Unit tesztek az SD-kártya kímélő, atomi állapotmentéshez."""

from __future__ import annotations

from pathlib import Path

from app.models import HeatingMode, PersistedState
from app.state_store import StateStore


def test_state_store_writes_only_on_actual_change(tmp_path: Path) -> None:
    state_file = tmp_path / "data" / "state.json"
    store = StateStore(state_file)

    # Nem létező fájl -> alapértelmezett Fagyvédelem
    loaded = store.load()
    assert loaded.mode == HeatingMode.FROST

    # Első mentés ténylegesen ír
    state = PersistedState(
        mode=HeatingMode.GROUND_ONLY,
        remembered_setpoints={"trv_fsz_1": 21.5},
        dhw_override=False,
    )
    assert store.save(state) is True
    assert state_file.exists()

    # Azonos állapot újbóli mentése NEM ír feleslegesen SD-kártyára
    assert store.save(state) is False

    # Változás esetén újra atomi írás történik
    state.remembered_setpoints["trv_fsz_1"] = 22.0
    assert store.save(state) is True

    # Új példánnyal visszatölthető
    reloaded = StateStore(state_file).load()
    assert reloaded.mode == HeatingMode.GROUND_ONLY
    assert reloaded.remembered_setpoints == {"trv_fsz_1": 22.0}
