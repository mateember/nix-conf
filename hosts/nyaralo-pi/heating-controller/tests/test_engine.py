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
            backup_frost_on_temp=6.5,
            backup_frost_off_temp=8.0,
            backup_frost_flow_temp=40.0,
            backup_temp_stale_seconds=300,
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
    assert cfg.heating.backup_frost_on_temp == 6.5
    assert cfg.heating.backup_frost_off_temp == 8.0


def test_mode_switching_remembers_and_restores_occupied_heating_setpoint() -> None:
    engine = HeatingEngine(make_config())

    # Teljes ház aktiválása -> minden szoba megkapja a default célhőfokát
    cmds = engine.set_mode(HeatingMode.FULL_HOUSE, now=100.0)
    assert cmds["trv_fsz_1"] == 21.5
    assert cmds["trv_em_1"] == 20.0

    # Felhasználó kézzel átállítja a nappalit 22.5-re és Háló 1-et 18.5-re (Sonoff Z2M: occupied_heating_setpoint)
    res_1 = engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 20.0, "occupied_heating_setpoint": 22.5}, now=110.0
    )
    res_2 = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 18.0, "occupied_heating_setpoint": 18.5}, now=110.0
    )
    assert res_1.state_changed is True
    assert res_2.state_changed is True
    assert res_1.corrective_commands == {}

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
    res_echo = engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=135.0
    )
    assert res_echo.state_changed is False
    assert engine.state.remembered_setpoints["trv_fsz_1"] == 22.5
    assert engine.state.remembered_setpoints["trv_em_1"] == 18.5

    # Vissza "Teljes ház"-ra -> pontosan a felhasználó korábbi célhőfokai állnak vissza!
    cmds = engine.set_mode(HeatingMode.FULL_HOUSE, now=140.0)
    assert cmds["trv_fsz_1"] == 22.5
    assert cmds["trv_em_1"] == 18.5


def test_rapid_back_and_forth_mode_switch_ignores_late_frost_echo_and_resends_active() -> None:
    """Gyors Teljes ház -> Fagyvédelem -> Teljes ház váltásnál a késői 7 °C ne írja felül a 22 °C-ot."""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.FULL_HOUSE, now=100.0)
    engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 20.0, "occupied_heating_setpoint": 22.0}, now=105.0
    )
    assert engine.state.remembered_setpoints["trv_fsz_1"] == 22.0

    # Gyors oda-vissza váltás 5 mp-en belül
    engine.set_mode(HeatingMode.FROST, now=110.0)
    engine.set_mode(HeatingMode.FULL_HOUSE, now=115.0)

    # Késve beérkezik a 7.0 °C-os visszhang a TRV-ről
    res = engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 20.0, "occupied_heating_setpoint": 7.0}, now=118.0
    )
    assert res.state_changed is False
    assert engine.state.remembered_setpoints["trv_fsz_1"] == 22.0
    assert engine.trvs["trv_fsz_1"].target_temp == 22.0
    # És biztonsági okból újraküldi a 22.0 °C-os visszaállító parancsot!
    assert res.corrective_commands == {"trv_fsz_1": 22.0}


def test_stale_setpoint_during_pending_does_not_overwrite_memory_or_stick_override() -> None:
    """Reprodukciós tesztek (#2 és #3): órákkal későbbi módváltásnál a régi Z2M visszhang ne rontson el semmit."""
    engine = HeatingEngine(make_config())

    # 1) Órákig Csak földszint módban voltunk (em_1 = 7.0 °C, megjegyzett = 20.0 °C)
    engine.set_mode(HeatingMode.GROUND_ONLY, now=0.0)
    engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=10.0
    )

    # 2 óra múlva Teljes házra váltunk -> kiküldi a 20.0 °C-ot (pending aktív)
    engine.set_mode(HeatingMode.FULL_HOUSE, now=7200.0)
    # Mielőtt a fej visszaigazolná a 20 °C-ot, érkezik egy rutin hőfok-riport a régi 7.0 °C-ával
    res_stale = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 14.8, "occupied_heating_setpoint": 7.0}, now=7205.0
    )
    assert res_stale.state_changed is False
    assert engine.state.remembered_setpoints["trv_em_1"] == 20.0
    assert engine.trvs["trv_em_1"].target_temp == 20.0

    # Visszaigazolja a 20.0 °C-ot -> pending törlődik
    engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 14.8, "occupied_heating_setpoint": 20.0}, now=7208.0
    )

    # 2) Fordítva: Teljes házról Csak földszintre váltunk -> kiküldi a 7.0 °C-ot (pending aktív)
    engine.set_mode(HeatingMode.GROUND_ONLY, now=7300.0)
    # A fej még a régi 20.0 °C-ot jelenti egy rutin riportban -> NE állítson manual_override=True-t és NE fűtsön!
    engine.update_trv_from_z2m(
        "trv_em_1",
        {"local_temperature": 15.0, "occupied_heating_setpoint": 20.0, "running_state": "heat"},
        now=7305.0,
    )
    assert engine.trvs["trv_em_1"].manual_override is False
    assert engine.trvs["trv_em_1"].target_temp == 7.0
    assert engine.evaluate_boiler(now=7305.0).ch_enable is False

    # A 7.0 °C visszaigazolásakor a manual_override biztosan False marad
    engine.update_trv_from_z2m(
        "trv_em_1",
        {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0, "running_state": "idle"},
        now=7308.0,
    )
    assert engine.trvs["trv_em_1"].manual_override is False
    assert engine.trvs["trv_em_1"].target_temp == 7.0


def test_expired_pending_retries_once_on_lost_zigbee_command() -> None:
    """Ha elveszett a visszaállító Zigbee parancs és 120 mp után még 7 °C-ot jelent, 1× újraküldi."""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.GROUND_ONLY, now=0.0)
    engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=10.0
    )

    # Órákkal később Teljes házra váltunk -> kiküldi a 20.0 °C-ot, de feltételezzük, hogy elveszett
    engine.set_mode(HeatingMode.FULL_HOUSE, now=7200.0)

    # 150 mp múlva (> 120 mp!) a fej még mindig 7.0 °C-ot jelent -> 1× újraküldi, memória marad 20.0!
    res_retry = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=7350.0
    )
    assert res_retry.state_changed is False
    assert res_retry.corrective_commands == {"trv_em_1": 20.0}
    assert engine.state.remembered_setpoints["trv_em_1"] == 20.0
    assert engine.trvs["trv_em_1"].target_temp == 20.0

    # Ha az újraküldés után megérkezik a 20.0 °C visszaigazolás -> minden rendben, pending törlődik
    res_ok = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 20.0}, now=7360.0
    )
    assert res_ok.corrective_commands == {}
    assert engine.state.remembered_setpoints["trv_em_1"] == 20.0

    # Ha viszont az újraküldés is elveszne és újabb >120 mp után is 7.0 °C jön -> nincs végtelen ciklus, elfogadja
    engine.set_mode(HeatingMode.GROUND_ONLY, now=8000.0)
    engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=8010.0
    )
    engine.set_mode(HeatingMode.FULL_HOUSE, now=9000.0)
    # 1. lejárat -> 1× újraküldés
    res_r1 = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=9200.0
    )
    assert res_r1.corrective_commands == {"trv_em_1": 20.0}
    # 2. lejárat (>120 mp az újraküldés után) -> elfogadja, nem spammel örökké
    res_r2 = engine.update_trv_from_z2m(
        "trv_em_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=9400.0
    )
    assert res_r2.corrective_commands == {}
    assert res_r2.state_changed is True
    assert engine.state.remembered_setpoints["trv_em_1"] == 7.0


def test_frost_mode_strictly_enforces_7c_against_manual_override() -> None:
    """Fagyvédelem módban a kézzel 22 °C-ra tekert TRV-t azonnal visszatolja 7 °C-ra, és nem fűt rá."""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.FROST, now=100.0)
    # Visszaigazolja a 7 °C-ot (pending törlődik)
    engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 15.0, "occupied_heating_setpoint": 7.0}, now=105.0
    )

    # Valaki kézzel 22 °C-ra tekeri a nappali TRV-t Fagyvédelemben
    res = engine.update_trv_from_z2m(
        "trv_fsz_1",
        {"local_temperature": 15.0, "occupied_heating_setpoint": 22.0, "running_state": "heat"},
        now=120.0,
    )
    assert res.corrective_commands == {"trv_fsz_1": 7.0}
    assert engine.trvs["trv_fsz_1"].target_temp == 7.0
    assert engine.trvs["trv_fsz_1"].manual_override is False
    assert engine.state.remembered_setpoints["trv_fsz_1"] == 21.5  # eredeti memória sértetlen

    # A kazán sem indulhat el 15 °C-os szobánál Fagyvédelemben
    assert engine.evaluate_boiler(now=120.0).ch_enable is False

    # Web UI-ból sem engedi eltekerni Fagyvédelemben
    cmds = engine.set_room_target("trv_fsz_1", 23.0, now=130.0)
    assert cmds == {"trv_fsz_1": 7.0}


def test_ground_only_allows_upstairs_manual_override_with_flag() -> None:
    """Csak földszint módban az emelet kézi felülbírálása engedett, jelölve van, és fűt is rá."""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.GROUND_ONLY, now=100.0)
    # Emeleti TRV visszaigazolja a 7 °C-ot
    engine.update_trv_from_z2m(
        "trv_em_1",
        {"local_temperature": 16.0, "occupied_heating_setpoint": 7.0, "running_state": "idle"},
        now=105.0,
    )
    assert engine.trvs["trv_em_1"].manual_override is False
    assert engine.evaluate_boiler(now=105.0).ch_enable is False

    # Vendég feltekeri Háló 1-et 21 °C-ra
    res = engine.update_trv_from_z2m(
        "trv_em_1",
        {"local_temperature": 16.0, "occupied_heating_setpoint": 21.0, "running_state": "heat"},
        now=120.0,
    )
    assert res.corrective_commands == {}
    assert engine.trvs["trv_em_1"].manual_override is True
    assert engine.trvs["trv_em_1"].target_temp == 21.0
    assert engine.evaluate_boiler(now=120.0).ch_enable is True

    # Következő módváltáskor törlődik a felülbírálás
    engine.set_mode(HeatingMode.GROUND_ONLY, now=200.0)
    assert engine.trvs["trv_em_1"].manual_override is False
    assert engine.trvs["trv_em_1"].target_temp == 7.0


def test_off_or_idle_trv_never_triggers_boiler() -> None:
    """Kikapcsolt (system_mode=off) vagy zárt szelepes (running_state=idle) TRV nem indíthat kazánt."""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.FULL_HOUSE, now=0.0)

    # HomeKitben "Ki"-re állított termosztát (hiába hideg a szoba)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 15.0,
            "occupied_heating_setpoint": 22.0,
            "system_mode": "off",
            "running_state": "heat",
        },
        now=10.0,
    )
    assert engine.evaluate_boiler(now=10.0).ch_enable is False

    # Bekapcsolva, de a szelep zárva (pl. nyitott ablak érzékelés -> running_state=idle)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 15.0,
            "occupied_heating_setpoint": 22.0,
            "system_mode": "heat",
            "running_state": "idle",
        },
        now=20.0,
    )
    assert engine.evaluate_boiler(now=20.0).ch_enable is False

    # Ha a szelep kinyit (running_state=heat), rögtön indul a kazán
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 15.0,
            "occupied_heating_setpoint": 22.0,
            "system_mode": "heat",
            "running_state": "heat",
        },
        now=30.0,
    )
    assert engine.evaluate_boiler(now=30.0).ch_enable is True


def test_config_valve_opening_attributes_are_ignored() -> None:
    """Sem a Gen1 `valve_opening_degree`, sem a Gen2 `heating_valve_position` (0x600b max-nyitás beállítás)
    nem okozhat állandó 60 °C-os fűtést!"""
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.GROUND_ONLY, now=0.0)
    # Visszaigazolja a célhőfokot (pending törlése)
    engine.update_trv_from_z2m(
        "trv_fsz_1", {"local_temperature": 21.5, "occupied_heating_setpoint": 21.5}, now=5.0
    )

    # Meleg szoba, mindkét 0x600b konfig-mező 100%-on van -> NE fűtsön és ne lásson 100%-os szelepet!
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 21.5,
            "occupied_heating_setpoint": 21.5,
            "valve_opening_degree": 100,
            "heating_valve_position": 100,
        },
        now=10.0,
    )
    assert engine.trvs["trv_fsz_1"].valve_demand is None
    assert engine.evaluate_boiler(now=10.0).ch_enable is False

    # Gen2-n a valós jel a `running_state: heat` (50% közepes igény, nem fix 100% / 60 °C!)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 21.0,
            "occupied_heating_setpoint": 21.5,
            "heating_valve_position": 100,
            "running_state": "heat",
        },
        now=20.0,
    )
    assert engine.trvs["trv_fsz_1"].valve_demand == 50.0
    cmd = engine.evaluate_boiler(now=20.0)
    assert cmd.ch_enable is True
    assert cmd.target_flow_temp == 47.5  # 35 + 0.5 * (60 - 35) = 47.5 °C (nem 60 °C!)


def test_pi_side_backup_temp_frost_protection_when_all_trvs_offline() -> None:
    """Ha az összes TRV offline/elavult, a Pi a DS18B20 vészhőmérő alapján akkor is véd a fagy ellen."""
    engine = HeatingEngine(make_config())
    for room in engine.config.rooms:
        engine.set_trv_availability(room.device, False)

    # 10 °C a kazánhelyiségben -> nincs fűtés
    engine.update_backup_temp(10.0, now=100.0)
    assert engine.evaluate_boiler(now=100.0).ch_enable is False

    # 6.2 °C (< 6.5 °C) -> Pi-oldali DS18B20 vész-fagyvédelem elindítja a kazánt 40 °C-kal!
    engine.update_backup_temp(6.2, now=120.0)
    cmd = engine.evaluate_boiler(now=120.0)
    assert cmd.ch_enable is True
    assert cmd.target_flow_temp == 40.0
    assert "DS18B20" in cmd.reason

    # 7.2 °C (hiszterézis sávban: 6.5..8.0 °C) -> még fűt
    engine.update_backup_temp(7.2, now=700.0)
    assert engine.evaluate_boiler(now=700.0).ch_enable is True

    # 8.1 °C (>= 8.0 °C, és min_on_seconds eltelt) -> leáll
    engine.update_backup_temp(8.1, now=720.0)
    assert engine.evaluate_boiler(now=720.0).ch_enable is False

    # Elavult DS18B20 adat (>300 mp) nem indít vakon fűtést
    engine.update_backup_temp(5.0, now=1000.0)
    assert engine.evaluate_boiler(now=1400.0).ch_enable is False


def test_homekit_radio_button_switches() -> None:
    engine = HeatingEngine(make_config())
    assert engine.get_mode_switches() == {
        "fagyvedelem": True,
        "csak_foldszint": False,
        "teljes_haz": False,
    }

    cmds = engine.handle_mode_switch_command("csak_foldszint", True, now=10.0)
    assert cmds["trv_fsz_1"] == 21.5
    assert cmds["trv_em_1"] == 7.0
    assert engine.get_mode_switches() == {
        "fagyvedelem": False,
        "csak_foldszint": True,
        "teljes_haz": False,
    }

    cmds = engine.handle_mode_switch_command("csak_foldszint", False, now=20.0)
    assert all(temp == 7.0 for temp in cmds.values())
    assert engine.state.mode == HeatingMode.FROST
    assert engine.get_mode_switches()["fagyvedelem"] is True

    cmds = engine.handle_mode_switch_command("fagyvedelem", False, now=30.0)
    assert cmds == {}
    assert engine.state.mode == HeatingMode.FROST
    assert sum(engine.get_mode_switches().values()) == 1


def test_dhw_behavior_for_combi_boiler() -> None:
    engine = HeatingEngine(make_config())

    cmd = engine.evaluate_boiler(now=100.0)
    assert cmd.dhw_enable is False

    engine.set_dhw_override(True)
    assert engine.evaluate_boiler(now=110.0).dhw_enable is True
    engine.set_dhw_override(False)
    assert engine.evaluate_boiler(now=120.0).dhw_enable is False

    engine.set_mode(HeatingMode.GROUND_ONLY, now=130.0)
    assert engine.evaluate_boiler(now=130.0).dhw_enable is True

    engine.set_mode(HeatingMode.FULL_HOUSE, now=140.0)
    assert engine.evaluate_boiler(now=140.0).dhw_enable is True


def test_boiler_modulation_and_anti_short_cycling() -> None:
    engine = HeatingEngine(make_config())
    engine.set_mode(HeatingMode.GROUND_ONLY, now=0.0)

    for dev in ("trv_fsz_1", "trv_fsz_2", "trv_fsz_3"):
        engine.update_trv_from_z2m(
            dev,
            {
                "local_temperature": 22.5,
                "occupied_heating_setpoint": 21.0,
                "running_state": "idle",
            },
            now=10.0,
        )
    cmd = engine.evaluate_boiler(now=10.0)
    assert cmd.ch_enable is False
    assert cmd.target_flow_temp == 35.0

    # Nappali lehűl 18.0 °C-ra (cél 21.5 -> 3.5 °C eltérés) -> max előremenő (60 °C)
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 18.0,
            "occupied_heating_setpoint": 21.5,
            "pi_heating_demand": 80,
            "running_state": "heat",
        },
        now=20.0,
    )
    cmd = engine.evaluate_boiler(now=20.0)
    assert cmd.ch_enable is True
    assert cmd.target_flow_temp == 60.0

    # 100 mp múlva eléri a célhőfokot (22.0 °C), de min_on_seconds=480 miatt még nem állhat le!
    engine.update_trv_from_z2m(
        "trv_fsz_1",
        {
            "local_temperature": 22.0,
            "occupied_heating_setpoint": 21.5,
            "pi_heating_demand": 0,
            "running_state": "idle",
        },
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
        {
            "local_temperature": 20.5,
            "occupied_heating_setpoint": 21.5,
            "pi_heating_demand": 40,
            "running_state": "heat",
        },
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
        {
            "local_temperature": 15.0,
            "occupied_heating_setpoint": 21.5,
            "pi_heating_demand": 100,
            "running_state": "heat",
        },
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
