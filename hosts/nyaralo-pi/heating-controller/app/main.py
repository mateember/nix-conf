"""Belépési pont: összeköti az MQTT szolgáltatást, a periódikus ciklust és a Web UI-t."""

from __future__ import annotations

import asyncio
import logging
import os
import signal

from aiohttp import web

from .engine import HeatingEngine
from .models import load_config
from .mqtt_bridge import HeatingMqttService
from .state_store import StateStore
from .web import create_web_app

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger(__name__)


async def run() -> None:
    config_path = os.environ.get("CONFIG_PATH", "/app/config.yaml")
    state_path = os.environ.get("STATE_PATH", "/app/data/state.json")
    mqtt_host = os.environ.get("MQTT_HOST", "mosquitto")
    mqtt_port = int(os.environ.get("MQTT_PORT", "1883"))
    mqtt_user = os.environ.get("MQTT_USER") or None
    mqtt_password = os.environ.get("MQTT_PASSWORD") or None
    web_port = int(os.environ.get("WEB_PORT", "8099"))

    config = load_config(config_path)
    store = StateStore(state_path)
    initial_state = store.load()
    engine = HeatingEngine(config=config, initial_state=initial_state)

    mqtt_service = HeatingMqttService(
        config=config,
        engine=engine,
        store=store,
        host=mqtt_host,
        port=mqtt_port,
        username=mqtt_user,
        password=mqtt_password,
    )
    mqtt_service.start()

    app = create_web_app(mqtt_service)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, host="0.0.0.0", port=web_port)
    await site.start()
    logger.info("Vész-Web UI elindult a 0.0.0.0:%s címen", web_port)

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    try:
        while not stop_event.is_set():
            mqtt_service.tick()
            try:
                await asyncio.wait_for(stop_event.wait(), timeout=15.0)
            except asyncio.TimeoutError:
                continue
    finally:
        logger.info("Leállítás...")
        await runner.cleanup()
        mqtt_service.stop()


def main() -> None:
    asyncio.run(run())


if __name__ == "__main__":
    main()
