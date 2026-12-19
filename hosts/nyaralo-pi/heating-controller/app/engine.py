"""Tiszta üzleti logika a nyaraló fűtésvezérléséhez (hardver- és MQTT-független)."""

from __future__ import annotations

import time
from typing import Any

from .models import (
    BoilerCommand,
    BoilerTelemetry,
    ControllerConfig,
    HeatingMode,
    PersistedState,
    RoomConfig,
    TrvState,
    Zone,
)


class HeatingEngine:
    """Kezeli az üzemmódokat, a megjegyzett célhőfokokat, a kazánmodulációt és a hiszterézist."""

    def __init__(self, config: ControllerConfig, initial_state: PersistedState | None = None) -> None:
        self.config = config
        self.state = initial_state if initial_state is not None else PersistedState()

        # Minden konfigurált szobához biztosítunk kiinduló aktív célhőfokot
        for room in self.config.rooms:
            if room.device not in self.state.remembered_setpoints:
                self.state.remembered_setpoints[room.device] = round(room.default_temp, 1)

        self.trvs: dict[str, TrvState] = {
            room.device: TrvState(device=room.device) for room in self.config.rooms
        }
        self.boiler = BoilerTelemetry()

        # Anti-short-cycling belső állapot
        self._ch_on: bool = False
        self._last_ch_change: float | None = None

        # Függőben lévő, általunk kiadott célhőfok-parancsok (hogy a visszhang ne írja felül a memóriát)
        self._pending_setpoints: dict[str, tuple[float, float]] = {}  # device -> (expected_temp, expires_at)

    def is_room_active_in_mode(self, room: RoomConfig, mode: HeatingMode | None = None) -> bool:
        active_mode = mode if mode is not None else self.state.mode
        if active_mode == HeatingMode.FROST:
            return False
        if active_mode == HeatingMode.GROUND_ONLY:
            return room.zone == Zone.GROUND
        return True

    def desired_target_for_room(self, room: RoomConfig, mode: HeatingMode | None = None) -> float:
        if self.is_room_active_in_mode(room, mode):
            return self.state.remembered_setpoints.get(room.device, room.default_temp)
        return self.config.heating.frost_temp

    def set_mode(self, new_mode: HeatingMode, now: float | None = None) -> dict[str, float]:
        """Üzemmód váltása: menti az aktív szobák célhőfokát, és visszaadja a kiadandó TRV parancsokat."""
        ts = time.monotonic() if now is None else now
        old_mode = self.state.mode

        # 1. Mielőtt bármit módosítunk, elmentjük az aktuálisan aktív szobák ismert célhőfokait
        for room in self.config.rooms:
            if self.is_room_active_in_mode(room, old_mode):
                trv = self.trvs[room.device]
                if trv.target_temp is not None and not self._is_pending_frost_echo(room.device, trv.target_temp, ts):
                    self.state.remembered_setpoints[room.device] = self._clamp_target(trv.target_temp)

        self.state.mode = new_mode

        # 2. Kiszámoljuk az új célhőfokokat minden TRV-hez
        commands: dict[str, float] = {}
        for room in self.config.rooms:
            target = round(self.desired_target_for_room(room, new_mode), 1)
            commands[room.device] = target
            self._pending_setpoints[room.device] = (target, ts + 120.0)
            # Optimista helyi frissítés, hogy a UI azonnal lássa
            self.trvs[room.device].target_temp = target

        return commands

    def set_room_target(self, device: str, target_temp: float, now: float | None = None) -> dict[str, float]:
        """Egyedi szoba célhőfokának kézi beállítása (pl. Web UI-ból)."""
        room = self.config.room_by_device(device)
        if room is None:
            raise KeyError(f"Ismeretlen TRV: {device}")
        ts = time.monotonic() if now is None else now
        clamped = self._clamp_target(target_temp)

        if self.is_room_active_in_mode(room):
            self.state.remembered_setpoints[device] = clamped

        self._pending_setpoints[device] = (clamped, ts + 120.0)
        self.trvs[device].target_temp = clamped
        return {device: clamped}

    def set_dhw_override(self, enabled: bool) -> None:
        self.state.dhw_override = bool(enabled)

    def get_mode_switches(self) -> dict[str, bool]:
        """HomeKit rádiógomb-kapcsolók állapota: egyszerre szigorúan csak egy ON."""
        return {
            mode.slug: (self.state.mode == mode)
            for mode in (HeatingMode.FROST, HeatingMode.GROUND_ONLY, HeatingMode.FULL_HOUSE)
        }

    def handle_mode_switch_command(
        self, switch_slug: str, turn_on: bool, now: float | None = None
    ) -> dict[str, float]:
        """HomeKit switch parancs kezelése rádiógomb logikával."""
        target_mode = HeatingMode.from_str(switch_slug)
        if turn_on:
            if self.state.mode != target_mode:
                return self.set_mode(target_mode, now=now)
            return {}

        # Ha az aktuálisan aktív normál módot kapcsolják ki -> biztonságos Fagyvédelem módba lép
        if self.state.mode == target_mode and target_mode != HeatingMode.FROST:
            return self.set_mode(HeatingMode.FROST, now=now)
        # Fagyvédelmet kikapcsolni nem lehet (marad Fagyvédelemben, hogy mindig pontosan 1 legyen ON)
        return {}

    def update_trv_from_z2m(self, device: str, payload: dict[str, Any], now: float | None = None) -> bool:
        """Frissíti egy TRV állapotát Zigbee2MQTT JSON üzenetből. True, ha a mentendő állapot változott."""
        room = self.config.room_by_device(device)
        if room is None:
            return False

        ts = time.monotonic() if now is None else now
        trv = self.trvs[device]
        state_changed = False

        if "local_temperature" in payload and payload["local_temperature"] is not None:
            trv.current_temp = float(payload["local_temperature"])

        if "current_heating_setpoint" in payload and payload["current_heating_setpoint"] is not None:
            reported_target = round(float(payload["current_heating_setpoint"]), 1)
            trv.target_temp = reported_target

            pending = self._pending_setpoints.get(device)
            if pending is not None:
                expected, expires_at = pending
                if ts <= expires_at and abs(reported_target - expected) < 0.05:
                    self._pending_setpoints.pop(device, None)
                elif ts > expires_at:
                    self._pending_setpoints.pop(device, None)

            # Ha a szoba aktív a jelenlegi módban és nem a saját fagyvédelmi parancsunk visszhangja,
            # megjegyezzük az új célhőfokot (pl. ha a fejen vagy HomeKitben állították át)
            if self.is_room_active_in_mode(room) and not self._is_pending_frost_echo(device, reported_target, ts):
                clamped = self._clamp_target(reported_target)
                if abs(self.state.remembered_setpoints.get(device, -999.0) - clamped) >= 0.05:
                    self.state.remembered_setpoints[device] = clamped
                    state_changed = True

        # Sonoff TRV Gen2 / Z2M szelepnyitás / pi_heating_demand támogatása
        demand_val = self._extract_valve_demand(payload)
        if demand_val is not None:
            trv.valve_demand = max(0.0, min(100.0, demand_val))

        if "battery" in payload and payload["battery"] is not None:
            try:
                trv.battery = int(round(float(payload["battery"])))
            except (TypeError, ValueError):
                pass

        trv.available = True
        trv.last_updated = ts
        return state_changed

    def set_trv_availability(self, device: str, available: bool) -> None:
        if device in self.trvs:
            self.trvs[device].available = available

    def evaluate_boiler(self, now: float | None = None) -> BoilerCommand:
        """Kiszámolja a kazán fűtéskérését, HMV állapotát és cél előremenő vízhőfokát."""
        ts = time.monotonic() if now is None else now
        hp = self.config.heating

        dhw_enable = self._compute_dhw_enable()

        want_heat = False
        keep_heat = False
        peak_demand = 0.0
        demanding_rooms: list[str] = []

        for room in self.config.rooms:
            trv = self.trvs[room.device]
            if not trv.available:
                continue
            if trv.last_updated is not None and (ts - trv.last_updated) > hp.trv_stale_seconds:
                continue

            # Ha még nem érkezett célhőfok a TRV-ről, a vezérlő kívánt célhőfokát vesszük alapul
            target = trv.target_temp if trv.target_temp is not None else self.desired_target_for_room(room)
            delta = (target - trv.current_temp) if trv.current_temp is not None else None
            valve = trv.valve_demand

            room_wants_start = False
            room_wants_continue = False
            room_ratio = 0.0

            if delta is not None:
                if delta >= hp.hysteresis_on:
                    room_wants_start = True
                if delta > hp.hysteresis_off:
                    room_wants_continue = True
                # 0.3 °C .. 3.0 °C eltérés -> 0.0 .. 1.0 arány
                if delta > 0:
                    room_ratio = max(room_ratio, min(1.0, delta / 3.0))

            if valve is not None:
                # Szelepnyitás csak akkor indít/tart fűtést, ha nincs már túlfűtve a szoba
                not_overheated = delta is None or delta > hp.hysteresis_off
                if valve >= hp.valve_demand_on and not_overheated:
                    room_wants_start = True
                if valve > hp.valve_demand_off and not_overheated:
                    room_wants_continue = True
                if not_overheated and valve > 0:
                    room_ratio = max(room_ratio, min(1.0, valve / 100.0))

            if room_wants_start:
                want_heat = True
                demanding_rooms.append(room.name)
            if room_wants_continue:
                keep_heat = True
            peak_demand = max(peak_demand, room_ratio)

        # Hiszterézis + anti-short-cycling döntés
        desired_ch = want_heat if not self._ch_on else (want_heat or keep_heat)
        reason = "nincs hőigény"

        if desired_ch != self._ch_on:
            elapsed = (ts - self._last_ch_change) if self._last_ch_change is not None else None
            if desired_ch:
                # Bekapcsolás előtt min_off_seconds ellenőrzése
                if elapsed is not None and elapsed < hp.min_off_seconds:
                    desired_ch = False
                    remaining = int(hp.min_off_seconds - elapsed)
                    reason = f"kapcsolgatás-védelem (újraindításig {remaining} mp)"
                else:
                    self._ch_on = True
                    self._last_ch_change = ts
                    reason = f"hőigény: {', '.join(demanding_rooms) or 'aktív zóna'}"
            else:
                # Kikapcsolás előtt min_on_seconds ellenőrzése
                if elapsed is not None and elapsed < hp.min_on_seconds:
                    desired_ch = True
                    remaining = int(hp.min_on_seconds - elapsed)
                    reason = f"minimális üzemidő ({remaining} mp hátra)"
                else:
                    self._ch_on = False
                    self._last_ch_change = ts
                    reason = "hőigény megszűnt"
        else:
            if self._ch_on:
                reason = f"fűtés aktív ({', '.join(demanding_rooms) or 'hiszterézis tartás'})"

        # Előremenő vízhőfok számítása (35–60 °C)
        if desired_ch:
            flow_span = hp.flow_temp_max - hp.flow_temp_min
            target_flow = round(hp.flow_temp_min + (peak_demand * flow_span), 1)
            target_flow = max(hp.flow_temp_min, min(hp.flow_temp_max, target_flow))
        else:
            target_flow = hp.flow_temp_min
            peak_demand = 0.0

        return BoilerCommand(
            ch_enable=desired_ch,
            dhw_enable=dhw_enable,
            target_flow_temp=target_flow,
            demand_ratio=round(peak_demand, 2),
            reason=reason,
        )

    def _compute_dhw_enable(self) -> bool:
        if self.state.mode in (HeatingMode.GROUND_ONLY, HeatingMode.FULL_HOUSE):
            return True
        return self.config.heating.dhw_in_frost_mode or self.state.dhw_override

    def _clamp_target(self, temp: float) -> float:
        hp = self.config.heating
        return round(max(hp.min_target_temp, min(hp.max_target_temp, float(temp))), 1)

    def _is_pending_frost_echo(self, device: str, temp: float, now: float) -> bool:
        pending = self._pending_setpoints.get(device)
        if pending is None:
            return False
        expected, expires_at = pending
        return (
            now <= expires_at
            and abs(expected - self.config.heating.frost_temp) < 0.05
            and abs(temp - self.config.heating.frost_temp) < 0.05
        )

    @staticmethod
    def _extract_valve_demand(payload: dict[str, Any]) -> float | None:
        for key in ("pi_heating_demand", "valve_opening_degree", "position"):
            if key in payload and payload[key] is not None:
                try:
                    return float(payload[key])
                except (TypeError, ValueError):
                    continue
        if payload.get("running_state") == "heat":
            return 50.0
        if payload.get("running_state") == "idle":
            return 0.0
        return None
