"""Adatmodellek és konfigurációbetöltés a nyaraló fűtésvezérlőhöz."""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path
from typing import Any

import yaml


class HeatingMode(str, Enum):
    """Támogatott fűtési üzemmódok (magyar UI / HA select feliratokkal)."""

    FROST = "Fagyvédelem"
    GROUND_ONLY = "Csak földszint"
    FULL_HOUSE = "Teljes ház"

    @classmethod
    def from_str(cls, value: str) -> "HeatingMode":
        normalized = value.strip()
        for mode in cls:
            if mode.value == normalized or mode.name.lower() == normalized.lower():
                return mode
        aliases = {
            "fagyvedelem": cls.FROST,
            "csak_foldszint": cls.GROUND_ONLY,
            "teljes_haz": cls.FULL_HOUSE,
        }
        key = normalized.lower()
        if key in aliases:
            return aliases[key]
        raise ValueError(f"Ismeretlen üzemmód: {value!r}")

    @property
    def slug(self) -> str:
        return {
            HeatingMode.FROST: "fagyvedelem",
            HeatingMode.GROUND_ONLY: "csak_foldszint",
            HeatingMode.FULL_HOUSE: "teljes_haz",
        }[self]


class Zone(str, Enum):
    GROUND = "ground"
    UPSTAIRS = "upstairs"


@dataclass(frozen=True)
class RoomConfig:
    device: str
    name: str
    zone: Zone
    default_temp: float = 21.0


@dataclass(frozen=True)
class MqttTopicsConfig:
    z2m_base_topic: str = "nyaralo_z2m"
    boiler_topic_prefix: str = "nyaralo_boiler"
    heating_topic_prefix: str = "nyaralo_heating"
    discovery_prefix: str = "homeassistant"


@dataclass(frozen=True)
class HeatingParams:
    frost_temp: float = 7.0
    default_active_temp: float = 21.0
    min_target_temp: float = 5.0
    max_target_temp: float = 28.0
    flow_temp_min: float = 35.0
    flow_temp_max: float = 60.0
    hysteresis_on: float = 0.3
    hysteresis_off: float = -0.1
    valve_demand_on: float = 15.0
    valve_demand_off: float = 5.0
    min_on_seconds: int = 480
    min_off_seconds: int = 300
    heartbeat_interval_seconds: int = 60
    dhw_in_frost_mode: bool = False
    trv_stale_seconds: int = 7200
    # Pi-oldali vész-fagyvédelem az ESP32 DS18B20 szenzora alapján (pl. ha az összes TRV lemerül)
    backup_frost_on_temp: float = 6.5
    backup_frost_off_temp: float = 8.0
    backup_frost_flow_temp: float = 40.0
    backup_temp_stale_seconds: int = 300


@dataclass(frozen=True)
class ControllerConfig:
    mqtt: MqttTopicsConfig
    heating: HeatingParams
    rooms: tuple[RoomConfig, ...]

    def room_by_device(self, device: str) -> RoomConfig | None:
        for room in self.rooms:
            if room.device == device:
                return room
        return None


@dataclass
class TrvState:
    device: str
    current_temp: float | None = None
    target_temp: float | None = None
    # Valós, élő szelepnyitás / fűtési igény (0..100 %, nem a max-nyitás beállítás!)
    valve_demand: float | None = None
    # Z2M termosztát üzemmód ("heat", "auto", "off") és futási állapot ("heat", "idle")
    system_mode: str | None = None
    running_state: str | None = None
    # True, ha inaktív zónában (Csak földszint módban az emeleten) kézzel felülbírálták a 7 °C-ot
    manual_override: bool = False
    battery: int | None = None
    available: bool = True
    last_updated: float | None = None


@dataclass(frozen=True)
class TrvUpdateResult:
    """Egy Z2M TRV üzenet feldolgozásának eredménye."""

    state_changed: bool
    corrective_commands: dict[str, float] = field(default_factory=dict)


@dataclass
class BoilerTelemetry:
    online: bool = False
    flame_on: bool | None = None
    ch_active: bool | None = None
    dhw_active: bool | None = None
    fault: bool | None = None
    t_boiler: float | None = None
    ch_pressure: float | None = None
    rel_mod_level: float | None = None
    backup_temp: float | None = None  # ESP32 DS18B20 kazánhelyiség vészhőmérő
    backup_temp_updated: float | None = None
    wifi_signal: float | None = None
    watchdog_active: bool | None = None
    last_updated: float | None = None


@dataclass(frozen=True)
class BoilerCommand:
    ch_enable: bool
    dhw_enable: bool
    target_flow_temp: float
    demand_ratio: float  # 0.0 .. 1.0
    reason: str


@dataclass
class PersistedState:
    mode: HeatingMode = HeatingMode.FROST
    remembered_setpoints: dict[str, float] = field(default_factory=dict)
    dhw_override: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "mode": self.mode.value,
            "remembered_setpoints": {
                k: round(float(v), 1) for k, v in sorted(self.remembered_setpoints.items())
            },
            "dhw_override": bool(self.dhw_override),
        }

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> "PersistedState":
        mode_raw = raw.get("mode", HeatingMode.FROST.value)
        try:
            mode = HeatingMode.from_str(str(mode_raw))
        except ValueError:
            mode = HeatingMode.FROST
        remembered: dict[str, float] = {}
        raw_sp = raw.get("remembered_setpoints", {})
        if isinstance(raw_sp, dict):
            for k, v in raw_sp.items():
                try:
                    remembered[str(k)] = round(float(v), 1)
                except (TypeError, ValueError):
                    continue
        return cls(
            mode=mode,
            remembered_setpoints=remembered,
            dhw_override=bool(raw.get("dhw_override", False)),
        )


def load_config(path: str | Path) -> ControllerConfig:
    """Betölti és validálja a YAML konfigurációs fájlt."""
    cfg_path = Path(path)
    with cfg_path.open("r", encoding="utf-8") as fh:
        raw = yaml.safe_load(fh) or {}

    mqtt_raw = raw.get("mqtt", {}) or {}
    mqtt = MqttTopicsConfig(
        z2m_base_topic=str(mqtt_raw.get("z2m_base_topic", "nyaralo_z2m")),
        boiler_topic_prefix=str(mqtt_raw.get("boiler_topic_prefix", "nyaralo_boiler")),
        heating_topic_prefix=str(mqtt_raw.get("heating_topic_prefix", "nyaralo_heating")),
        discovery_prefix=str(mqtt_raw.get("discovery_prefix", "homeassistant")),
    )

    h_raw = raw.get("heating", {}) or {}
    heating = HeatingParams(
        frost_temp=float(h_raw.get("frost_temp", 7.0)),
        default_active_temp=float(h_raw.get("default_active_temp", 21.0)),
        min_target_temp=float(h_raw.get("min_target_temp", 5.0)),
        max_target_temp=float(h_raw.get("max_target_temp", 28.0)),
        flow_temp_min=float(h_raw.get("flow_temp_min", 35.0)),
        flow_temp_max=float(h_raw.get("flow_temp_max", 60.0)),
        hysteresis_on=float(h_raw.get("hysteresis_on", 0.3)),
        hysteresis_off=float(h_raw.get("hysteresis_off", -0.1)),
        valve_demand_on=float(h_raw.get("valve_demand_on", 15.0)),
        valve_demand_off=float(h_raw.get("valve_demand_off", 5.0)),
        min_on_seconds=int(h_raw.get("min_on_seconds", 480)),
        min_off_seconds=int(h_raw.get("min_off_seconds", 300)),
        heartbeat_interval_seconds=int(h_raw.get("heartbeat_interval_seconds", 60)),
        dhw_in_frost_mode=bool(h_raw.get("dhw_in_frost_mode", False)),
        trv_stale_seconds=int(h_raw.get("trv_stale_seconds", 7200)),
        backup_frost_on_temp=float(h_raw.get("backup_frost_on_temp", 6.5)),
        backup_frost_off_temp=float(h_raw.get("backup_frost_off_temp", 8.0)),
        backup_frost_flow_temp=float(h_raw.get("backup_frost_flow_temp", 40.0)),
        backup_temp_stale_seconds=int(h_raw.get("backup_temp_stale_seconds", 300)),
    )

    if heating.flow_temp_min >= heating.flow_temp_max:
        raise ValueError("flow_temp_min kisebb kell legyen, mint flow_temp_max")

    rooms_raw = raw.get("rooms", []) or []
    if not rooms_raw:
        raise ValueError("Legalább egy szobát (TRV-t) definiálni kell a config.yaml-ben")

    rooms: list[RoomConfig] = []
    seen_devices: set[str] = set()
    for item in rooms_raw:
        device = str(item["device"]).strip()
        if not device or device in seen_devices:
            raise ValueError(f"Érvénytelen vagy duplikált TRV eszközazonosító: {device!r}")
        seen_devices.add(device)
        zone = Zone(str(item["zone"]).strip().lower())
        rooms.append(
            RoomConfig(
                device=device,
                name=str(item.get("name", device)),
                zone=zone,
                default_temp=float(item.get("default_temp", heating.default_active_temp)),
            )
        )

    return ControllerConfig(mqtt=mqtt, heating=heating, rooms=tuple(rooms))
