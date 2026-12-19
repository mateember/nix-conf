"""Unit tesztek a HeatingEngine üzleti logikájához (hardver és MQTT nélkül)."""

from __future__ import annotations

from pathlib import Path

import pytest

from app.engine import HeatingEngine
from app.models import (
    ControllerConfig,
    HeatingMode,
    HeatingParams,
    MqttTopicsConfig,
    RoomConfig,
    Zone,
    load_config,
)


def make_config() -> ControllerConfig:
    return ControllerConfig(
        mqtt=MqttTopicsConfig(),
        heating=HeatingParams(
            frost_temp=7.0,
            flow_temp_min=35.0,
            flow_temp_max=60.0,
            hysteresis_on=0.3,
            hysteresis_off=-0.1,
            valve_demand_on=15.0,
            valve_demand_off=5.0,
            min_on_seconds=480,
            min_off_seconds=300,
            dhw_in_frost_mode=False,
        ),
        rooms=(
            RoomConfig("trv_fsz_1", "Nappali", Zone.GROUND, 21.5),
            RoomConfig("trv_fsz_2", "Konyha", Zone.GROUND, 20.5),
            RoomConfig("trv_fsz_3", "Fürdő fsz", Zone.GROUND, 22.0),
            RoomConfig("trv_em_1", "Háló 1", Zone.UPSTAIRS, 20.0),
            RoomConfig("trv_em_2", "Háló 2", Zone.UPSTAIRS, 19.5),
            RoomConfig("trv_em_3", "Háló 3", Zone.UPSTAIRS, 19.0),
        ),
    )


def test_config_example_loads_cleanly() -> None:
    example_path = Path(__file__).resolve().parent.parent / "config.yaml.example"
    cfg = load_config(example_path)
    assert len(cfg.rooms) == 6
    assert sum(1 for r in cfg.rooms if r.zone == Zone.GROUND) == 3
    assert sum(1 for r in cfg.rooms if r.zone == Zone.UPSTAIRS) == 3
    assert cfg.heating.frost_temp == 7.0
    assert cfg.heating.flow_temp_min == 35.0
    assert cfg.heating.flow_temp_max == 60.0


def test_mode_switching_remembers_and_restores_setpoints() -> None:
    engine = HeatingEngine(make_config())

    # Teljes ház aktiválása -> minden szoba megkapja a default célhőfokát
    cmds = engine.set_mode(HeatingMode.FULL_HOUSE, now=100.0)
    assert cmds["trv_fsz_1"] == 21.5
    assert cmds["trv_em_1"] == 20.0

    # Felhasználó kézzel átállítja a nappalit 22.5-re és Háló 1-et 18.5-re (Z2M visszajelzés)
    changed_1 = engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 20.0, "current_heating_setpoint": 22.5}, now=110.0
    )
    changed_2 = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 18.0, "current_heating_setpoint": 18.5}, now=110.0
    )
    assert changed_1 is True
    assert changed_2 is True

    # Átváltás "Csak földszint"-re -> emelet 7.0 °C, földszint marad 22.5 / 20.5 / 22.0
    cmds = engine.set_mode(HeatingMode.GROUND_ONLY, now=120.0)
    assert cmds["trv_fsz_1"] == 22.5
    assert cmds["trv_em_1"] == 7.0
    assert cmds["trv_em_2"] == 7.0
    assert cmds["trv_em_3"] == 7.0

    # Átváltás "Fagyvédelem"-re -> minden 7.0 °C, de a megjegyzett célhőfokok megmaradnak!
    cmds = engine.set_mode(HeatingMode.FROST, now=130.0)
    assert all(temp == 7.0 for temp in cmds.values())

    # Ha a Z2M visszhangozza a 7.0 °C-ot fagyvédelemben, nem írhatja felül a megjegyzett 22.5-öt
    engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 15.0, "current_heating_setpoint": 7.0}, now=135.0
    )
    assert engine.state.remembered_setpoints["trv_fsz_1"] == 22.5
    assert engine.state.remembered_setpoints["trv_em_1"] == 18.5

    # Vissza "Teljes ház"-ra -> pontosan a felhasználó korábbi célhőfokai állnak vissza!
    cmds = engine.set_mode(HeatingMode.FULL_HOUSE, now=140.0)
    assert cmds["trv_fsz_1"] == 22.5
    assert cmds["trv_em_1"] == 18.5


def test_homekit_radio_button_switches() -> None:
    engine = HeatingEngine(make_config())
    assert engine.get_mode_switches() == {
        "fagyvedelem": True,
        "csak_foldszint": False,
        "teljes_haz": False,
    }

    # HomeKit: "Csak földszint" kapcsoló ON
    cmds = engine.handle_mode_switch_command("csak_foldszint", True, now=10.0)
    assert cmds["trv_fsz_1"] == 21.5
    assert cmds["trv_em_1"] == 7.0
    assert engine.get_mode_switches() == {
        "fagyvedelem": False,
        "csak_foldszint": True,
        "teljes_haz": False,
    }

    # HomeKit: aktív "Csak földszint" kapcsoló OFF -> biztonságos Fagyvédelem módba lép
    cmds = engine.handle_mode_switch_command("csak_foldszint", False, now=20.0)
    assert all(temp == 7.0 for temp in cmds.values())
    assert engine.state.mode == HeatingMode.FROST
    assert engine.get_mode_switches()["fagyvedelem"] is True

    # HomeKit: Fagyvédelem OFF -> marad Fagyvédelemben (mindig pontosan egy ON!)
    cmds = engine.handle_mode_switch_command("fagyvedelem", False, now=30.0)
    assert cmds == {}
    assert engine.state.mode == HeatingMode.FROST
    assert sum(engine.get_mode_switches().values()) == 1


def test_dhw_behavior_for_combi_boiler() -> None:
    engine = HeatingEngine(make_config())

    # Fagyvédelemben alapból tiltva (config: dhw_in_frost_mode=False)
    cmd = engine.evaluate_boiler(now=100.0)
    assert cmd.dhw_enable is False

    # Kézi HMV felülbírálással fagyvédelemben is engedélyezhető
    engine.set_dhw_override(True)
    assert engine.evaluate_boiler(now=110.0).dhw_enable is True
    engine.set_dhw_override(False)
    assert engine.evaluate_boiler(now=120.0).dhw_enable is False

    # Normál módokban mindig engedélyezve van a HMV
    engine.set_mode(HeatingMode.GROUND_ONLY, now=130.0)
    assert engine.evaluate_boiler(now=130.0).dhw_enable is True

    engine.set_mode(HeatingMode.FULL_HOUSE, now=140.0)
    assert engine.evaluate_boiler(now=140.0).dhw_enable is True


def test_boiler_modulation_and_anti_short_cycling() -> None:
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.GROUND_ONLY, now=0.0)

    # Minden szoba meleg -> nincs fűtéskérés
    for dev in ("trv_fsz_1", "trv_fsz_2", "trv_fsz_3"):
        engine.update_trv_from_z2m(
            dev,
            {"local_temperature": 22.5, "current_heating_setpoint": 21.0, "pi_heating_demand": 0},
            now=10.0,
        )
    cmd = engine.evaluate_boiler(now=10.0)
    assert cmd.ch_enable is False
    assert cmd.target_flow_temp == 35.0

    # Nappali lehűl 18.0 °C-ra (cél 21.5 -> 3.5 °C eltérés) -> max előremenő (60 °C)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {"local_temperature": 18.0, "current_heating_setpoint": 21.5, "pi_heating_demand": 80},
        now=20.0,
    )
    cmd = engine.evaluate_boiler(now=20.0)
    assert cmd.ch_enable is True
    assert cmd.target_flow_temp == 60.0

    # 100 mp múlva eléri a célhőfokot (22.0 °C), de min_on_seconds=480 miatt még nem állhat le!
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {"local_temperature": 22.0, "current_heating_setpoint": 21.5, "pi_heating_demand": 0},
        now=120.0,
    )
    cmd = engine.evaluate_boiler(now=120.0)
    assert cmd.ch_enable is True
    assert "minimális üzemidő" in cmd.reason

    # 500 mp-nél (480 mp eltelt) már leáll
    cmd = engine.evaluate_boiler(now=500.0)
    assert cmd.ch_enable is False

    # 600 mp-nél (csak 100 mp telt el leállás óta, min_off=300) újra fűtést kér -> blokkolva!
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {"local_temperature": 20.5, "current_heating_setpoint": 21.5, "pi_heating_demand": 40},
        now=600.0,
    )
    cmd = engine.evaluate_boiler(now=600.0)
    assert cmd.ch_enable is False
    assert "kapcsolgatás-védelem" in cmd.reason

    # 805 mp-nél (305 mp eltelt) újra indul, mérsékelt előremenővel (35..60 °C között)
    cmd = engine.evaluate_boiler(now=805.0)
    assert cmd.ch_enable is True
    assert 35.0 < cmd.target_flow_temp < 60.0


def test_stale_or_offline_trv_does_not_trigger_runaway_heating() -> None:
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.FULL_HOUSE, now=0.0)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {"local_temperature": 15.0, "current_heating_setpoint": 21.5, "pi_heating_demand": 100},
        now=10.0,
    )
    engine.set_trv_availability("trv_fsz_1", False)
    assert engine.evaluate_boiler(now=20.0).ch_enable is False

    # Online, de 3 órája nem érkezett adat (trv_stale_seconds=7200) -> figyelmen kívül hagyva
    engine.set_trv_availability("trv_fsz_1", True)
    assert engine.evaluate_boiler(now=10.0 + 7300.0).ch_enable is False


def test_invalid_mode_raises_value_error() -> None:
    with pytest.raises(ValueError):
        HeatingMode.from_str("ismeretlen_mod")
