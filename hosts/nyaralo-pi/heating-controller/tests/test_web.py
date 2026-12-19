"""Unit tesztek a beépített magyar vész-Web UI végpontjaihoz."""

from __future__ import annotations

from aiohttp.test_utils import TestClient, TestServer
import pytest

from app.engine import HeatingEngine
from app.models import (
    ControllerConfig,
    HeatingMode,
    HeatingParams,
    MqttTopicsConfig,
    RoomConfig,
    Zone,
)
from app.web import create_web_app


class FakeFacade:
    def __init__(self, engine: HeatingEngine) -> None:
        self.engine = engine
        self.connected = True
        self.last_command = engine.evaluate_boiler(now=0.0)

    def apply_mode(self, mode: HeatingMode) -> None:
        self.engine.set_mode(mode, now=10.0)
        self.last_command = self.engine.evaluate_boiler(now=10.0)

    def apply_room_target(self, device: str, target_temp: float) -> None:
        self.engine.set_room_target(device, target_temp, now=10.0)
        self.last_command = self.engine.evaluate_boiler(now=10.0)

    def apply_dhw_override(self, enabled: bool) -> None:
        self.engine.set_dhw_override(enabled)
        self.last_command = self.engine.evaluate_boiler(now=10.0)


@pytest.mark.asyncio
async def test_web_ui_mode_and_room_controls() -> None:
    cfg = ControllerConfig(
        mqtt=MqttTopicsConfig(),
        heating=HeatingParams(),
        rooms=(
            RoomConfig("trv_fsz_1", "Nappali", Zone.GROUND, 21.0),
            RoomConfig("trv_em_1", "Emelet 1", Zone.UPSTAIRS, 19.5),
        ),
    )
    facade = FakeFacade(HeatingEngine(cfg))
    app = create_web_app(facade)

    async with TestClient(TestServer(app)) as client:
        resp = await client.get("/")
        assert resp.status == 200
        body = await resp.text()
        assert "Nyaraló Okosfűtés" in body
        assert "Nappali" in body

        resp = await client.post("/mode", data={"mode": "Csak földszint"}, allow_redirects=False)
        assert resp.status == 302
        assert facade.engine.state.mode == HeatingMode.GROUND_ONLY

        resp = await client.post("/room/trv_fsz_1/delta", data={"delta": "0.5"}, allow_redirects=False)
        assert resp.status == 302
        assert facade.engine.state.remembered_setpoints["trv_fsz_1"] == 21.5

        health = await client.get("/health")
        assert health.status == 200
        payload = await health.json()
        assert payload["mode"] == "Csak földszint"
        assert payload["dhw_enable"] is True
