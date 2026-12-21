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
from app.system_stats import SystemStats
from app.web import create_web_app


class FakeFacade:
    def __init__(self, engine: HeatingEngine) -> None:
        self.engine = engine
        self.connected = True
        self.last_command = engine.evaluate_boiler(now=0.0)
        self.system_stats = SystemStats(cpu_temp_c=45.2, ram_used_percent=38.0, disk_used_percent=22.5, uptime_hours=12.4)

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
async def test_web_ui_mode_frost_lock_and_upstairs_override_badge() -> None:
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
        # Fagyvédelemben a gombok zárolva vannak
        resp = await client.get("/")
        assert resp.status == 200
        body = await resp.text()
        assert "Nyaraló Okosfűtés" in body
        assert "Fagyvédelemben zárolva" in body

        # Váltás Csak földszint módra
        resp = await client.post("/mode", data={"mode": "Csak földszint"}, allow_redirects=False)
        assert resp.status == 302
        assert facade.engine.state.mode == HeatingMode.GROUND_ONLY

        # Aktív szoba állítása
        resp = await client.post("/room/trv_fsz_1/delta", data={"delta": "0.5"}, allow_redirects=False)
        assert resp.status == 302
        assert facade.engine.state.remembered_setpoints["trv_fsz_1"] == 21.5

        # Inaktív emeleti szoba kézi felülbírálása -> "Felülbírálva" jelvény a Web UI-n
        resp = await client.post("/room/trv_em_1/delta", data={"delta": "12.0"}, allow_redirects=False)
        assert resp.status == 302
        assert facade.engine.trvs["trv_em_1"].manual_override is True
        body_after = await (await client.get("/")).text()
        assert "Felülbírálva" in body_after

        health = await client.get("/health")
        assert health.status == 200
        payload = await health.json()
        assert payload["mode"] == "Csak földszint"
        assert payload["dhw_enable"] is True
