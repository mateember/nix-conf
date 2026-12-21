"""MQTT kliens, Home Assistant Discovery és kazán/TRV parancsküldés."""

from __future__ import annotations

import json
import logging
import threading
import time
from typing import Any

import paho.mqtt.client as mqtt

from .engine import HeatingEngine
from .models import BoilerCommand, ControllerConfig, HeatingMode
from .state_store import StateStore
from .system_stats import SystemStats, collect_system_stats

logger = logging.getLogger(__name__)


class HeatingMqttService:
    """Összeköti a HeatingEngine-t a helyi Pi Mosquitto brókerrel."""

    def __init__(
        self,
        config: ControllerConfig,
        engine: HeatingEngine,
        store: StateStore,
        host: str,
        port: int,
        username: str | None = None,
        password: str | None = None,
    ) -> None:
        self.config = config
        self.engine = engine
        self.store = store
        self.host = host
        self.port = port
        self.username = username
        self.password = password

        self.lock = threading.RLock()
        self.connected = False
        self.last_heartbeat_sent: float | None = None
        self.last_command: BoilerCommand = self.engine.evaluate_boiler()
        self.system_stats: SystemStats = collect_system_stats()
        self._last_published_ch: bool | None = None
        self._last_published_dhw: bool | None = None
        self._last_published_flow: float | None = None

        self.client = mqtt.Client(
            callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
            client_id="nyaralo_heating_controller",
            protocol=mqtt.MQTTv311,
        )
        if self.username:
            self.client.username_pw_set(self.username, self.password)

        ht = self.config.mqtt.heating_topic_prefix
        self.client.will_set(f"{ht}/availability", "offline", qos=1, retain=True)
        self.client.on_connect = self._on_connect
        self.client.on_disconnect = self._on_disconnect
        self.client.on_message = self._on_message
        self.client.reconnect_delay_set(min_delay=2, max_delay=30)

    def start(self) -> None:
        logger.info("Csatlakozás az MQTT brókerhez: %s:%s", self.host, self.port)
        self.client.connect_async(self.host, self.port, keepalive=60)
        self.client.loop_start()

    def stop(self) -> None:
        ht = self.config.mqtt.heating_topic_prefix
        try:
            self.client.publish(f"{ht}/availability", "offline", qos=1, retain=True)
        except Exception:
            pass
        self.client.loop_stop()
        self.client.disconnect()

    def _on_connect(self, client: mqtt.Client, userdata: Any, flags: Any, reason_code: Any, properties: Any) -> None:
        if reason_code.is_failure:
            logger.error("MQTT csatlakozás sikertelen: %s", reason_code)
            return
        self.connected = True
        logger.info("MQTT csatlakozva (%s:%s)", self.host, self.port)

        z2m = self.config.mqtt.z2m_base_topic
        boiler = self.config.mqtt.boiler_topic_prefix
        ht = self.config.mqtt.heating_topic_prefix

        # Feliratkozások
        for room in self.config.rooms:
            client.subscribe(f"{z2m}/{room.device}", qos=1)
            client.subscribe(f"{z2m}/{room.device}/availability", qos=1)

        client.subscribe(f"{ht}/mode/set", qos=1)
        client.subscribe(f"{ht}/mode_switch/+/set", qos=1)
        client.subscribe(f"{ht}/dhw_override/set", qos=1)

        # Kazán ESPHome telemetria feliratkozások
        client.subscribe(f"{boiler}/status", qos=1)
        client.subscribe(f"{boiler}/sensor/+/state", qos=1)
        client.subscribe(f"{boiler}/binary_sensor/+/state", qos=1)

        with self.lock:
            self._publish_discovery()
            self._publish_controller_state()
            self.tick(force_publish=True)

    def _on_disconnect(
        self, client: mqtt.Client, userdata: Any, disconnect_flags: Any, reason_code: Any, properties: Any
    ) -> None:
        self.connected = False
        logger.warning("MQTT kapcsolat megszakadt (%s)", reason_code)

    def _on_message(self, client: mqtt.Client, userdata: Any, msg: mqtt.MQTTMessage) -> None:
        topic = msg.topic
        payload_str = msg.payload.decode("utf-8", errors="replace").strip()

        z2m = self.config.mqtt.z2m_base_topic
        boiler = self.config.mqtt.boiler_topic_prefix
        ht = self.config.mqtt.heating_topic_prefix

        with self.lock:
            try:
                if topic == f"{ht}/mode/set":
                    mode = HeatingMode.from_str(payload_str)
                    self.apply_mode(mode)
                elif topic.startswith(f"{ht}/mode_switch/") and topic.endswith("/set"):
                    slug = topic.split("/")[2]
                    turn_on = payload_str.upper() in ("ON", "TRUE", "1")
                    self.apply_mode_switch(slug, turn_on)
                elif topic == f"{ht}/dhw_override/set":
                    enabled = payload_str.upper() in ("ON", "TRUE", "1")
                    self.apply_dhw_override(enabled)
                elif topic.startswith(f"{z2m}/"):
                    self._handle_z2m_message(topic[len(z2m) + 1 :], payload_str)
                elif topic.startswith(f"{boiler}/"):
                    self._handle_boiler_message(topic[len(boiler) + 1 :], payload_str)
            except Exception as exc:
                logger.exception("Hiba az MQTT üzenet feldolgozásakor (%s): %s", topic, exc)

    def apply_mode(self, mode: HeatingMode) -> None:
        with self.lock:
            trv_commands = self.engine.set_mode(mode)
            self.store.save(self.engine.state)
            self._publish_trv_commands(trv_commands)
            self._publish_controller_state()
            self.tick(force_publish=True)

    def apply_mode_switch(self, slug: str, turn_on: bool) -> None:
        with self.lock:
            previous_mode = self.engine.state.mode
            trv_commands = self.engine.handle_mode_switch_command(slug, turn_on)
            self.store.save(self.engine.state)
            self._publish_trv_commands(trv_commands)

            # HomeKit visszaugrás biztosítása: ha a Fagyvédelem kapcsolót OFF-ra nyomják,
            # rövid OFF -> ON átmenetet publikálunk, hogy a HA és a HomeKit UI biztosan visszaugorjon ON-ra.
            if not turn_on and slug == HeatingMode.FROST.slug and previous_mode == HeatingMode.FROST and self.connected:
                ht = self.config.mqtt.heating_topic_prefix
                self.client.publish(f"{ht}/mode_switch/{slug}/state", "OFF", qos=1, retain=False)

            self._publish_controller_state()
            self.tick(force_publish=True)

    def apply_room_target(self, device: str, target_temp: float) -> None:
        with self.lock:
            trv_commands = self.engine.set_room_target(device, target_temp)
            self.store.save(self.engine.state)
            self._publish_trv_commands(trv_commands)
            self.tick(force_publish=True)

    def apply_dhw_override(self, enabled: bool) -> None:
        with self.lock:
            self.engine.set_dhw_override(enabled)
            self.store.save(self.engine.state)
            self._publish_controller_state()
            self.tick(force_publish=True)

    def tick(self, force_publish: bool = False) -> None:
        """Periodikus kiértékelés + ESP32 parancsok és watchdog heartbeat küldése."""
        with self.lock:
            now = time.monotonic()
            cmd = self.engine.evaluate_boiler(now=now)
            self.last_command = cmd

            if not self.connected:
                return

            boiler = self.config.mqtt.boiler_topic_prefix
            ht = self.config.mqtt.heating_topic_prefix
            hb_interval = self.config.heating.heartbeat_interval_seconds
            heartbeat_due = (
                self.last_heartbeat_sent is None or (now - self.last_heartbeat_sent) >= hb_interval
            )

            changed = (
                force_publish
                or cmd.ch_enable != self._last_published_ch
                or cmd.dhw_enable != self._last_published_dhw
                or self._last_published_flow is None
                or abs(cmd.target_flow_temp - self._last_published_flow) >= 0.5
            )

            if changed or heartbeat_due:
                self.client.publish(
                    f"{boiler}/switch/ch_enable/command",
                    "ON" if cmd.ch_enable else "OFF",
                    qos=1,
                    retain=False,
                )
                self.client.publish(
                    f"{boiler}/switch/dhw_enable/command",
                    "ON" if cmd.dhw_enable else "OFF",
                    qos=1,
                    retain=False,
                )
                self.client.publish(
                    f"{boiler}/number/target_flow_temp/command",
                    f"{cmd.target_flow_temp:.1f}",
                    qos=1,
                    retain=False,
                )
                self.client.publish(
                    f"{boiler}/command/heartbeat",
                    str(int(time.time())),
                    qos=1,
                    retain=False,
                )

                self._last_published_ch = cmd.ch_enable
                self._last_published_dhw = cmd.dhw_enable
                self._last_published_flow = cmd.target_flow_temp
                self.last_heartbeat_sent = now

                # Saját állapot publikálása HA felé
                self.client.publish(
                    f"{ht}/boiler_demand",
                    "ON" if cmd.ch_enable else "OFF",
                    qos=1,
                    retain=True,
                )
                self.client.publish(
                    f"{ht}/target_flow_temp",
                    f"{cmd.target_flow_temp:.1f}",
                    qos=1,
                    retain=True,
                )
                self.client.publish(
                    f"{ht}/demand_percent",
                    f"{int(round(cmd.demand_ratio * 100))}",
                    qos=1,
                    retain=True,
                )

                # Pi rendszer-telemetria (CPU hőfok, RAM %, SD %, uptime) – csak heartbeat-kor
                if heartbeat_due:
                    self._publish_system_stats()

    def _handle_z2m_message(self, subtopic: str, payload_str: str) -> None:
        if subtopic.endswith("/availability"):
            device = subtopic[: -len("/availability")]
            avail = True
            if payload_str.startswith("{"):
                data = json.loads(payload_str)
                avail = str(data.get("state", "online")).lower() == "online"
            else:
                avail = payload_str.lower() == "online"
            self.engine.set_trv_availability(device, avail)
            return

        if "/" in subtopic:
            return
        data = json.loads(payload_str)
        if not isinstance(data, dict):
            return
        result = self.engine.update_trv_from_z2m(subtopic, data)
        if result.state_changed:
            self.store.save(self.engine.state)
        if result.corrective_commands:
            self._publish_trv_commands(result.corrective_commands)
        self.tick()

    def _handle_boiler_message(self, subtopic: str, payload_str: str) -> None:
        now = time.monotonic()
        b = self.engine.boiler
        if subtopic == "status":
            b.online = payload_str.lower() == "online"
            b.last_updated = now
            return

        parts = subtopic.split("/")
        if len(parts) != 3 or parts[2] != "state":
            return

        kind, name = parts[0], parts[1]
        b.online = True
        b.last_updated = now

        if kind == "binary_sensor":
            val = payload_str.upper() in ("ON", "TRUE", "1")
            if name == "flame_on":
                b.flame_on = val
            elif name == "ch_active":
                b.ch_active = val
            elif name == "dhw_active":
                b.dhw_active = val
            elif name == "fault_indication":
                b.fault = val
            elif name == "watchdog_active":
                b.watchdog_active = val
        elif kind == "sensor":
            try:
                fval = float(payload_str)
            except ValueError:
                return
            if name == "t_boiler":
                b.t_boiler = fval
            elif name == "ch_pressure":
                b.ch_pressure = fval
            elif name == "rel_mod_level":
                b.rel_mod_level = fval
            elif name == "backup_temp":
                self.engine.update_backup_temp(fval, now=now)
                self.tick()
            elif name == "wifi_signal":
                b.wifi_signal = fval

    def _publish_trv_commands(self, trv_commands: dict[str, float]) -> None:
        if not self.connected or not trv_commands:
            return
        z2m = self.config.mqtt.z2m_base_topic
        for device, temp in trv_commands.items():
            # Sonoff TRV-k (TRVZB, TRV-ZBT / Gen2) Z2M-ben `occupied_heating_setpoint` kulcsot fogadnak
            payload = json.dumps({"occupied_heating_setpoint": round(temp, 1)})
            self.client.publish(f"{z2m}/{device}/set", payload, qos=1, retain=False)

    def _publish_controller_state(self) -> None:
        if not self.connected:
            return
        ht = self.config.mqtt.heating_topic_prefix
        self.client.publish(f"{ht}/availability", "online", qos=1, retain=True)
        self.client.publish(f"{ht}/mode/state", self.engine.state.mode.value, qos=1, retain=True)
        for slug, is_on in self.engine.get_mode_switches().items():
            self.client.publish(
                f"{ht}/mode_switch/{slug}/state",
                "ON" if is_on else "OFF",
                qos=1,
                retain=True,
            )
        self.client.publish(
            f"{ht}/dhw_override/state",
            "ON" if self.engine.state.dhw_override else "OFF",
            qos=1,
            retain=True,
        )

    def _publish_discovery(self) -> None:
        """Home Assistant MQTT Discovery üzenetek (minden unique_id/object_id `nyaralo_` prefixszel)."""
        dp = self.config.mqtt.discovery_prefix
        ht = self.config.mqtt.heating_topic_prefix
        device_info = {
            "identifiers": ["nyaralo_heating_controller"],
            "name": "Nyaraló Fűtésvezérlő",
            "manufacturer": "Nyaraló Okosotthon",
            "model": "Pi 3B+ Local-First Controller",
        }
        avail = {"topic": f"{ht}/availability"}

        # 1. HA Select üzemmódválasztó
        self._pub_disc(
            f"{dp}/select/nyaralo_heating/mode/config",
            {
                "name": "Fűtési üzemmód",
                "unique_id": "nyaralo_heating_mode",
                "object_id": "nyaralo_heating_mode",
                "command_topic": f"{ht}/mode/set",
                "state_topic": f"{ht}/mode/state",
                "options": [m.value for m in HeatingMode],
                "icon": "mdi:home-thermometer",
                "availability": avail,
                "device": device_info,
            },
        )

        # 2. 3× szinkronizált Switch HomeKit kompatibilitáshoz
        switch_labels = {
            HeatingMode.FROST: ("Mód: Fagyvédelem", "mdi:snowflake-thermometer"),
            HeatingMode.GROUND_ONLY: ("Mód: Csak földszint", "mdi:home-floor-g"),
            HeatingMode.FULL_HOUSE: ("Mód: Teljes ház", "mdi:home-thermometer"),
        }
        for mode, (label, icon) in switch_labels.items():
            slug = mode.slug
            self._pub_disc(
                f"{dp}/switch/nyaralo_heating/mode_{slug}/config",
                {
                    "name": label,
                    "unique_id": f"nyaralo_mode_{slug}",
                    "object_id": f"nyaralo_mode_{slug}",
                    "command_topic": f"{ht}/mode_switch/{slug}/set",
                    "state_topic": f"{ht}/mode_switch/{slug}/state",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "icon": icon,
                    "availability": avail,
                    "device": device_info,
                },
            )

        # 3. HMV kézi felülbírálás fagyvédelemben
        self._pub_disc(
            f"{dp}/switch/nyaralo_heating/dhw_override/config",
            {
                "name": "HMV engedélyezés fagyvédelemben",
                "unique_id": "nyaralo_dhw_override",
                "object_id": "nyaralo_dhw_override",
                "command_topic": f"{ht}/dhw_override/set",
                "state_topic": f"{ht}/dhw_override/state",
                "payload_on": "ON",
                "payload_off": "OFF",
                "icon": "mdi:water-boiler",
                "availability": avail,
                "device": device_info,
            },
        )

        # 4. Diagnosztikai szenzorok
        self._pub_disc(
            f"{dp}/binary_sensor/nyaralo_heating/boiler_demand/config",
            {
                "name": "Kazán fűtéskérés",
                "unique_id": "nyaralo_boiler_demand",
                "object_id": "nyaralo_boiler_demand",
                "state_topic": f"{ht}/boiler_demand",
                "payload_on": "ON",
                "payload_off": "OFF",
                "device_class": "heat",
                "availability": avail,
                "device": device_info,
            },
        )
        self._pub_disc(
            f"{dp}/sensor/nyaralo_heating/target_flow_temp/config",
            {
                "name": "Cél előremenő vízhőfok",
                "unique_id": "nyaralo_target_flow_temp",
                "object_id": "nyaralo_target_flow_temp",
                "state_topic": f"{ht}/target_flow_temp",
                "unit_of_measurement": "°C",
                "device_class": "temperature",
                "availability": avail,
                "device": device_info,
            },
        )
        self._pub_disc(
            f"{dp}/sensor/nyaralo_heating/demand_percent/config",
            {
                "name": "Aktív hőigény",
                "unique_id": "nyaralo_demand_percent",
                "object_id": "nyaralo_demand_percent",
                "state_topic": f"{ht}/demand_percent",
                "unit_of_measurement": "%",
                "icon": "mdi:fire",
                "availability": avail,
                "device": device_info,
            },
        )

        # 5. Pi 3B+ rendszer-diagnosztika (HA Discovery)
        pi_sensors = [
            ("pi_cpu_temp", "Pi CPU hőmérséklet", "°C", "temperature", "mdi:thermometer"),
            ("pi_ram_percent", "Pi RAM használat", "%", None, "mdi:memory"),
            ("pi_disk_percent", "Pi SD használat", "%", None, "mdi:micro-sd"),
            ("pi_uptime", "Pi üzemidő", "h", "duration", "mdi:clock-outline"),
        ]
        for key, label, unit, dev_cls, icon in pi_sensors:
            cfg_payload: dict[str, Any] = {
                "name": label,
                "unique_id": f"nyaralo_{key}",
                "object_id": f"nyaralo_{key}",
                "state_topic": f"{ht}/system/{key}",
                "unit_of_measurement": unit,
                "icon": icon,
                "entity_category": "diagnostic",
                "availability": avail,
                "device": device_info,
            }
            if dev_cls:
                cfg_payload["device_class"] = dev_cls
            self._pub_disc(f"{dp}/sensor/nyaralo_heating/{key}/config", cfg_payload)

    def _publish_system_stats(self) -> None:
        stats = collect_system_stats()
        self.system_stats = stats
        ht = self.config.mqtt.heating_topic_prefix
        if stats.cpu_temp_c is not None:
            self.client.publish(f"{ht}/system/pi_cpu_temp", f"{stats.cpu_temp_c:.1f}", qos=1, retain=True)
        if stats.ram_used_percent is not None:
            self.client.publish(f"{ht}/system/pi_ram_percent", f"{stats.ram_used_percent:.1f}", qos=1, retain=True)
        if stats.disk_used_percent is not None:
            self.client.publish(f"{ht}/system/pi_disk_percent", f"{stats.disk_used_percent:.1f}", qos=1, retain=True)
        if stats.uptime_hours is not None:
            self.client.publish(f"{ht}/system/pi_uptime", f"{stats.uptime_hours:.1f}", qos=1, retain=True)

    def _pub_disc(self, topic: str, payload: dict[str, Any]) -> None:
        self.client.publish(topic, json.dumps(payload, ensure_ascii=False), qos=1, retain=True)
