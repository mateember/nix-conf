"""Tiszta üzleti logika a nyaraló fűtésvezérléséhez (hardver- és MQTT-független).

Fő biztonsági és vezérlési szabályok:
- Sonoff TRV-k Z2M kulcsa az `occupied_heating_setpoint` (nem `current_heating_setpoint`).
- Módváltáskor az aktív zónák célhőfokát megjegyzi, az inaktív zónákat fagyvédelemre (7 °C) állítja.
- Fagyvédelem módban szigorúan kikényszeríti a 7 °C-ot (ha kézzel feltekerik, visszaküldi 7 °C-ra).
- Csak földszint módban engedélyezi az emeleti szobák kézi felülbírálását (`manual_override`),
  amit a Web UI jelvénnyel jelez, és a következő módváltásig fűt is rá.
- Kikapcsolt (`system_mode == "off"`) vagy zárt szelepes (`running_state == "idle"`) TRV nem indít kazánt.
- Ha minden TRV offline/elavult, az ESP32 DS18B20 vészhőmérője (`backup_temp`) alapján a Pi is
  biztosítja a fagyvédelmet (< 6,5 °C be, >= 8,0 °C ki), így élő heartbeat mellett sincs vakfolt.
"""

from __future__ import annotations

from dataclasses import dataclass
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
    TrvUpdateResult,
    Zone,
)


@dataclass(frozen=True)
class _PendingSetpoint:
    """Függőben lévő, általunk kiadott célhőfok-parancs állapota (visszhang- és újraküldés-kezeléshez)."""

    prev_target: float | None
    expected: float
    expires_at: float
    retries_left: int = 1


class HeatingEngine:
    """Kezeli az üzemmódokat, a megjegyzett célhőfokokat, a kazánmodulációt és a hiszterézist."""

    # Mennyi ideig tekintünk egy nemrég kiküldött célhőfok-parancsot „folyamatban lévőnek” (mp)
    PENDING_TTL_SECONDS = 120.0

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

        # Pi-oldali DS18B20 vész-fagyvédelem hiszterézis állapota
        self._backup_frost_active: bool = False

        # Függőben lévő, általunk kiadott célhőfok-parancsok:
        # Az `prev_target` megkülönbözteti a Z2M-ből még beérkező régi visszhangot a tényleges új
        # felhasználói beállítástól, a `retries_left` pedig elveszett Zigbee parancsnál 1× újraküldést ad.
        self._pending_setpoints: dict[str, _PendingSetpoint] = {}
        # Mikor küldtünk utoljára fagyvédelmi (7 °C) parancsot az adott szobának: gyors oda-vissza
        # módváltásnál a késve beérkező 7 °C-os visszhang kiszűréséhez és a visszaállítás újraküldéséhez
        self._last_frost_sent_at: dict[str, float] = {}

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
        """Üzemmód váltása: menti az aktív szobák célhőfokát, törli a felülbírálásokat, és kiadja a TRV parancsokat."""
        ts = time.monotonic() if now is None else now
        old_mode = self.state.mode
        frost_temp = self.config.heating.frost_temp

        # 1. Mielőtt bármit módosítunk, elmentjük az aktuálisan aktív szobák ismert célhőfokait
        for room in self.config.rooms:
            if self.is_room_active_in_mode(room, old_mode):
                trv = self.trvs[room.device]
                if trv.target_temp is not None and not self._is_late_frost_echo(room.device, trv.target_temp, ts):
                    self.state.remembered_setpoints[room.device] = self._clamp_target(trv.target_temp)

        self.state.mode = new_mode

        # 2. Kiszámoljuk az új célhőfokokat minden TRV-hez és töröljük a korábbi kézi felülbírálásokat
        commands: dict[str, float] = {}
        for room in self.config.rooms:
            prev_target = self.trvs[room.device].target_temp
            target = round(self.desired_target_for_room(room, new_mode), 1)
            commands[room.device] = target
            self._pending_setpoints[room.device] = _PendingSetpoint(
                prev_target=prev_target,
                expected=target,
                expires_at=ts + self.PENDING_TTL_SECONDS,
                retries_left=1,
            )
            if abs(target - frost_temp) < 0.05:
                self._last_frost_sent_at[room.device] = ts
            # Módváltásnál a korábbi egyedi felülbírálások megszűnnek
            self.trvs[room.device].manual_override = False
            # Optimista helyi frissítés, hogy a Web UI azonnal az új értéket mutassa
            self.trvs[room.device].target_temp = target

        return commands

    def set_room_target(self, device: str, target_temp: float, now: float | None = None) -> dict[str, float]:
        """Egyedi szoba célhőfokának kézi beállítása (pl. Web UI-ból).

        - Fagyvédelem módban szigorúan 7,0 °C marad (nem engedi feltekerni).
        - Csak földszint módban az emeleten engedélyezi a kézi felülbírálást (`manual_override = True`).
        - Aktív zónában frissíti a megjegyzett célhőfokot is.
        """
        room = self.config.room_by_device(device)
        if room is None:
            raise KeyError(f"Ismeretlen TRV: {device}")
        ts = time.monotonic() if now is None else now
        frost_temp = self.config.heating.frost_temp

        # Fagyvédelem módban a 7 °C szigorúan ki van kényszerítve
        if self.state.mode == HeatingMode.FROST:
            clamped = round(frost_temp, 1)
            self.trvs[device].manual_override = False
            self._last_frost_sent_at[device] = ts
        else:
            clamped = self._clamp_target(target_temp)
            if self.is_room_active_in_mode(room):
                self.state.remembered_setpoints[device] = clamped
                self.trvs[device].manual_override = False
            else:
                # Csak földszint módban emeleti szoba kézi felülbírálása
                self.trvs[device].manual_override = abs(clamped - frost_temp) >= 0.05

        prev_target = self.trvs[device].target_temp
        self._pending_setpoints[device] = _PendingSetpoint(
            prev_target=prev_target,
            expected=clamped,
            expires_at=ts + self.PENDING_TTL_SECONDS,
            retries_left=1,
        )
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

    def update_trv_from_z2m(self, device: str, payload: dict[str, Any], now: float | None = None) -> TrvUpdateResult:
        """Frissíti egy TRV állapotát Zigbee2MQTT JSON üzenetből.

        Visszatérési értéke jelzi, hogy változott-e a lemezre mentendő állapot (`state_changed`),
        valamint tartalmazza az esetlegesen visszaküldendő korrekciós parancsokat
        (pl. Fagyvédelem kikényszerítés vagy elveszett visszaállítás újraküldése).
        """
        room = self.config.room_by_device(device)
        if room is None:
            return TrvUpdateResult(state_changed=False)

        ts = time.monotonic() if now is None else now
        trv = self.trvs[device]
        frost_temp = self.config.heating.frost_temp
        state_changed = False
        corrective_commands: dict[str, float] = {}

        if "local_temperature" in payload and payload["local_temperature"] is not None:
            trv.current_temp = float(payload["local_temperature"])

        # Termosztát üzemmód és futási állapot (Sonoff TRV: system_mode = off/heat/auto, running_state = idle/heat)
        if "system_mode" in payload and payload["system_mode"] is not None:
            trv.system_mode = str(payload["system_mode"]).strip().lower()

        if "running_state" in payload and payload["running_state"] is not None:
            trv.running_state = str(payload["running_state"]).strip().lower()

        # Sonoff TRV-k (TRVZB, TRV-ZBT / Gen2) Z2M-ben `occupied_heating_setpoint` kulcsot használnak!
        if "occupied_heating_setpoint" in payload and payload["occupied_heating_setpoint"] is not None:
            reported_target = round(float(payload["occupied_heating_setpoint"]), 1)
            pending = self._pending_setpoints.get(device)

            handled_by_pending = False
            if pending is not None:
                if abs(reported_target - pending.expected) < 0.05:
                    # A TRV visszaigazolta az általunk kiküldött parancsot
                    self._pending_setpoints.pop(device, None)
                    trv.target_temp = reported_target
                    trv.manual_override = (
                        self.state.mode == HeatingMode.GROUND_ONLY
                        and not self.is_room_active_in_mode(room)
                        and abs(reported_target - frost_temp) >= 0.05
                    )
                    handled_by_pending = True
                elif ts > pending.expires_at:
                    # A 120 mp-es ablak lejárt: ha a fej még mindig a régi értéket jelenti és van még
                    # 1 újrapróbálásunk (pl. elveszett Zigbee csomag / alvó fej miatt), egyszer újraküldjük!
                    if (
                        pending.retries_left > 0
                        and pending.prev_target is not None
                        and abs(reported_target - pending.prev_target) < 0.05
                    ):
                        self._pending_setpoints[device] = _PendingSetpoint(
                            prev_target=pending.prev_target,
                            expected=pending.expected,
                            expires_at=ts + self.PENDING_TTL_SECONDS,
                            retries_left=pending.retries_left - 1,
                        )
                        trv.target_temp = pending.expected
                        corrective_commands[device] = pending.expected
                        handled_by_pending = True
                    else:
                        # Elfogytak az újrapróbálások (vagy új érték jött) -> lezárjuk és elfogadjuk
                        self._pending_setpoints.pop(device, None)
                elif self.is_room_active_in_mode(room) and self._is_late_frost_echo(device, reported_target, ts):
                    # Gyors oda-vissza módváltás (Teljes ház -> Fagyvédelem -> Teljes ház) miatti késői 7 °C visszhang:
                    # NEM írjuk felül a megjegyzett célhőfokot, és újraküldjük a kívánt aktív célhőfokot!
                    trv.target_temp = pending.expected
                    corrective_commands[device] = pending.expected
                    handled_by_pending = True
                elif pending.prev_target is not None and abs(reported_target - pending.prev_target) < 0.05:
                    # Amíg egy parancsunk függőben van (<= 120 mp), a Z2M-ből még beérkező előző
                    # `occupied_heating_setpoint` (pl. rutin hőmérséklet-riportban a régi 7 °C vagy 20 °C)
                    # elavult visszhang: NEM írjuk felül vele a megjegyzett értéket vagy a `manual_override`-ot!
                    handled_by_pending = True
                else:
                    # A felhasználó ténylegesen egy új, harmadik hőfokra állította a fejet -> pending lezárva,
                    # a lenti normál ág feldolgozza!
                    self._pending_setpoints.pop(device, None)

            if not handled_by_pending:
                if self.state.mode == HeatingMode.FROST:
                    # Fagyvédelem mód szigorú kikényszerítése: ha nem 7 °C-on van, azonnal visszatoljuk 7 °C-ra!
                    if abs(reported_target - frost_temp) >= 0.05:
                        trv.target_temp = round(frost_temp, 1)
                        trv.manual_override = False
                        self._pending_setpoints[device] = _PendingSetpoint(
                            prev_target=reported_target,
                            expected=round(frost_temp, 1),
                            expires_at=ts + self.PENDING_TTL_SECONDS,
                            retries_left=1,
                        )
                        self._last_frost_sent_at[device] = ts
                        corrective_commands[device] = round(frost_temp, 1)
                    else:
                        trv.target_temp = reported_target
                        trv.manual_override = False
                elif self.is_room_active_in_mode(room):
                    # Aktív szoba kézi módosítása (fejen, HomeKitben vagy HA-ban) -> megjegyezzük!
                    trv.target_temp = reported_target
                    trv.manual_override = False
                    clamped = self._clamp_target(reported_target)
                    if abs(self.state.remembered_setpoints.get(device, -999.0) - clamped) >= 0.05:
                        self.state.remembered_setpoints[device] = clamped
                        state_changed = True
                else:
                    # Inaktív szoba Csak földszint módban (emelet): engedjük a kézi felülbírálást, és megjelöljük!
                    trv.target_temp = reported_target
                    trv.manual_override = abs(reported_target - frost_temp) >= 0.05

        # Valós szelepnyitás / fűtési igény kinyerése (valve_opening_degree NÉLKÜL, mert az max-nyitás beállítás!)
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
        return TrvUpdateResult(state_changed=state_changed, corrective_commands=corrective_commands)

    def set_trv_availability(self, device: str, available: bool) -> None:
        if device in self.trvs:
            self.trvs[device].available = available

    def update_backup_temp(self, temp_c: float, now: float | None = None) -> None:
        """Frissíti az ESP32 DS18B20 kazánhelyiség vészhőmérő értékét és időbélyegét."""
        ts = time.monotonic() if now is None else now
        self.boiler.backup_temp = float(temp_c)
        self.boiler.backup_temp_updated = ts
        self.boiler.last_updated = ts
        self.boiler.online = True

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

            # Kikapcsolt (HomeKit/HA "Ki") vagy zárt szelepes (pl. ablaknyitás, idle) TRV ne indítsa a kazánt!
            if trv.system_mode == "off":
                continue
            if trv.running_state == "idle":
                continue

            # Fagyvédelem módban mindig a szigorú frost_temp az irányadó célhőfok
            if self.state.mode == HeatingMode.FROST:
                target = hp.frost_temp
            else:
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
                # 0,3 °C .. 3,0 °C eltérés -> 0.0 .. 1.0 modulációs arány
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

        # Pi-oldali vész-fagyvédelem az ESP32 DS18B20 szenzor alapján:
        # akkor is véd a fagy ellen, ha az összes TRV lemerült/offline, miközben a Pi él és küldi a heartbeatet!
        backup_frost_triggered = self._evaluate_backup_frost(ts)
        if backup_frost_triggered:
            want_heat = True
            keep_heat = True
            demanding_rooms.append("DS18B20 vész-fagyvédelem")
            # Legalább a konfigurált vész előremenő vízhőfok (alapból 40 °C) biztosítása
            flow_span = hp.flow_temp_max - hp.flow_temp_min
            min_backup_ratio = max(0.0, min(1.0, (hp.backup_frost_flow_temp - hp.flow_temp_min) / flow_span))
            peak_demand = max(peak_demand, min_backup_ratio)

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

    def _evaluate_backup_frost(self, now: float) -> bool:
        """Kiértékeli a kazánhelyiség DS18B20 vészhőmérője alapján a Pi-oldali fagyvédelmet."""
        hp = self.config.heating
        b = self.boiler
        if not b.online or b.backup_temp is None:
            self._backup_frost_active = False
            return False
        if b.backup_temp_updated is not None and (now - b.backup_temp_updated) > hp.backup_temp_stale_seconds:
            self._backup_frost_active = False
            return False

        if b.backup_temp < hp.backup_frost_on_temp:
            self._backup_frost_active = True
        elif b.backup_temp >= hp.backup_frost_off_temp:
            self._backup_frost_active = False
        return self._backup_frost_active

    def _compute_dhw_enable(self) -> bool:
        if self.state.mode in (HeatingMode.GROUND_ONLY, HeatingMode.FULL_HOUSE):
            return True
        return self.config.heating.dhw_in_frost_mode or self.state.dhw_override

    def _clamp_target(self, temp: float) -> float:
        hp = self.config.heating
        return round(max(hp.min_target_temp, min(hp.max_target_temp, float(temp))), 1)

    def _is_late_frost_echo(self, device: str, temp: float, now: float) -> bool:
        """Igaz, ha nemrég küldtünk 7 °C-os parancsot és annak késői visszhangja érkezett meg."""
        sent_at = self._last_frost_sent_at.get(device)
        if sent_at is None:
            return False
        return (
            (now - sent_at) <= self.PENDING_TTL_SECONDS
            and abs(temp - self.config.heating.frost_temp) < 0.05
        )

    @staticmethod
    def _extract_valve_demand(payload: dict[str, Any]) -> float | None:
        """Valós szelepnyitás / fűtési igény kinyerése.

        FONTOS: Sem a Gen1 `valve_opening_degree`, sem a Gen2 (TRV-ZBT) `heating_valve_position`
        mező NEM az aktuális szelepállás – mindkettő a 0x600b max-nyitás beállítás (alapból 100%)!
        Mindkettőt szándékosan kihagyjuk, hogy ne kérjen állandó 60 °C-os előremenőt.
        """
        for key in ("pi_heating_demand", "position"):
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
