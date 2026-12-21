"""Könnyűsúlyú, internet-független magyar vész-Web UI a Raspberry Pi 3B+-ra."""

from __future__ import annotations

import html
from typing import Protocol

from aiohttp import web

from .engine import HeatingEngine
from .models import BoilerCommand, HeatingMode, Zone
from .system_stats import SystemStats


class ControllerFacade(Protocol):
    engine: HeatingEngine
    connected: bool
    last_command: BoilerCommand
    system_stats: SystemStats

    def apply_mode(self, mode: HeatingMode) -> None: ...
    def apply_room_target(self, device: str, target_temp: float) -> None: ...
    def apply_dhw_override(self, enabled: bool) -> None: ...


def _fmt_temp(value: float | None) -> str:
    return f"{value:.1f} °C" if value is not None else "–"


def _fmt_bool(value: bool | None, yes: str = "Igen", no: str = "Nem") -> str:
    if value is None:
        return "–"
    return yes if value else no


def render_dashboard_html(facade: ControllerFacade) -> str:
    engine = facade.engine
    cmd = facade.last_command
    b = engine.boiler
    s = facade.system_stats
    current_mode = engine.state.mode

    mode_buttons = []
    for mode in (HeatingMode.FROST, HeatingMode.GROUND_ONLY, HeatingMode.FULL_HOUSE):
        active_cls = "btn active" if mode == current_mode else "btn"
        mode_buttons.append(
            f'<form method="post" action="/mode" style="display:inline">'
            f'<input type="hidden" name="mode" value="{html.escape(mode.value)}">'
            f'<button type="submit" class="{active_cls}">{html.escape(mode.value)}</button>'
            f"</form>"
        )

    def render_zone(zone: Zone, title: str) -> str:
        cards = []
        for room in engine.config.rooms:
            if room.zone != zone:
                continue
            trv = engine.trvs[room.device]
            is_active = engine.is_room_active_in_mode(room)
            target = trv.target_temp if trv.target_temp is not None else engine.desired_target_for_room(room)
            remembered = engine.state.remembered_setpoints.get(room.device, room.default_temp)
            if not trv.available:
                badge = '<span class="badge warn">Offline</span>'
            elif trv.system_mode == "off":
                badge = '<span class="badge warn">Kikapcsolva</span>'
            elif not is_active and trv.manual_override:
                badge = '<span class="badge warn">Felülbírálva</span>'
            elif is_active:
                badge = '<span class="badge ok">Aktív</span>'
            else:
                badge = '<span class="badge frost">Fagyvédelem</span>'
            valve_txt = f"{trv.valve_demand:.0f}%" if trv.valve_demand is not None else "–"
            bat_txt = f"{trv.battery}%" if trv.battery is not None else "–"

            if current_mode == HeatingMode.FROST:
                actions_html = f'<span class="muted">Fagyvédelemben zárolva ({engine.config.heating.frost_temp:.1f} °C) · Megjegyzett: {remembered:.1f} °C</span>'
            else:
                actions_html = (
                    f'<form method="post" action="/room/{html.escape(room.device)}/delta">'
                    f'<input type="hidden" name="delta" value="-0.5">'
                    f'<button type="submit" class="btn-sm">− 0,5 °C</button>'
                    f"</form>"
                    f'<span class="muted">Megjegyzett: {remembered:.1f} °C</span>'
                    f'<form method="post" action="/room/{html.escape(room.device)}/delta">'
                    f'<input type="hidden" name="delta" value="0.5">'
                    f'<button type="submit" class="btn-sm">+ 0,5 °C</button>'
                    f"</form>"
                )

            cards.append(
                f"""
                <div class="room-card">
                  <div class="room-head">
                    <strong>{html.escape(room.name)}</strong>
                    {badge}
                  </div>
                  <div class="room-temps">
                    <div><span class="lbl">Mért</span><div class="val">{_fmt_temp(trv.current_temp)}</div></div>
                    <div><span class="lbl">Cél</span><div class="val">{_fmt_temp(target)}</div></div>
                    <div><span class="lbl">Szelep</span><div class="val">{valve_txt}</div></div>
                    <div><span class="lbl">Elem</span><div class="val">{bat_txt}</div></div>
                  </div>
                  <div class="room-actions">
                    {actions_html}
                  </div>
                </div>
                """
            )
        return f"<h2>{html.escape(title)}</h2><div class='grid'>{''.join(cards)}</div>"

    mqtt_badge = '<span class="badge ok">MQTT Online</span>' if facade.connected else '<span class="badge warn">MQTT Offline</span>'
    boiler_badge = '<span class="badge ok">ESP32 Online</span>' if b.online else '<span class="badge warn">ESP32 Offline</span>'
    dhw_next = "0" if engine.state.dhw_override else "1"
    dhw_label = "HMV fagyvédelemben: ENGEDÉLYEZVE (kikapcsolás)" if engine.state.dhw_override else "HMV fagyvédelemben: tiltva (bekapcsolás)"

    return f"""<!doctype html>
<html lang="hu">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="refresh" content="15">
  <title>Nyaraló Okosfűtés – Vészvezérlő</title>
  <style>
    :root {{ color-scheme: dark; --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --accent:#38bdf8; --ok:#22c55e; --warn:#f59e0b; }}
    body {{ font-family: system-ui, -apple-system, sans-serif; background: var(--bg); color: #f8fafc; margin: 0; padding: 16px; max-width: 960px; margin-inline: auto; }}
    header {{ display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 16px; }}
    h1 {{ font-size: 1.35rem; margin: 0; }}
    h2 {{ font-size: 1.05rem; margin: 20px 0 10px; color: #cbd5e1; }}
    .card, .room-card {{ background: var(--card); border-radius: 12px; padding: 14px; border: 1px solid #334155; }}
    .modes {{ display: flex; flex-wrap: wrap; gap: 8px; margin-top: 10px; }}
    .btn {{ background: #334155; color: #f8fafc; border: 1px solid #475569; padding: 10px 14px; border-radius: 8px; cursor: pointer; font-weight: 600; }}
    .btn.active {{ background: var(--accent); color: #0f172a; border-color: var(--accent); }}
    .btn-sm {{ background: #334155; color: #f8fafc; border: 1px solid #475569; padding: 6px 10px; border-radius: 6px; cursor: pointer; font-weight: 600; }}
    .grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 12px; }}
    .room-head {{ display: flex; justify-content: space-between; align-items: center; margin-bottom: 10px; }}
    .room-temps {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 6px; text-align: center; margin-bottom: 10px; }}
    .lbl {{ font-size: 0.72rem; color: var(--muted); }}
    .val {{ font-size: 1.0rem; font-weight: 700; margin-top: 2px; }}
    .room-actions {{ display: flex; justify-content: space-between; align-items: center; gap: 6px; }}
    .muted {{ color: var(--muted); font-size: 0.82rem; }}
    .badge {{ font-size: 0.75rem; padding: 3px 8px; border-radius: 999px; font-weight: 600; }}
    .badge.ok {{ background: rgba(34,197,94,0.2); color: #86efac; }}
    .badge.frost {{ background: rgba(56,189,248,0.2); color: #7dd3fc; }}
    .badge.warn {{ background: rgba(245,158,11,0.2); color: #fde68a; }}
    .kv {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 10px; margin-top: 8px; }}
  </style>
</head>
<body>
  <header>
    <h1>Nyaraló Okosfűtés</h1>
    <div>{mqtt_badge} {boiler_badge}</div>
  </header>

  <section class="card">
    <div class="muted">Aktív üzemmód</div>
    <div class="modes">{''.join(mode_buttons)}</div>
    <div style="margin-top:12px">
      <form method="post" action="/dhw-override">
        <input type="hidden" name="enabled" value="{dhw_next}">
        <button type="submit" class="btn-sm">{html.escape(dhw_label)}</button>
      </form>
    </div>
  </section>

  <section class="card" style="margin-top:12px">
    <div style="display:flex;justify-content:space-between;align-items:center">
      <strong>Kazán (Immergas OpenTherm)</strong>
      <span class="muted">{html.escape(cmd.reason)}</span>
    </div>
    <div class="kv">
      <div><span class="lbl">Fűtéskérés (CH)</span><div class="val">{_fmt_bool(cmd.ch_enable, 'Aktív', 'Ki')}</div></div>
      <div><span class="lbl">Cél előremenő</span><div class="val">{cmd.target_flow_temp:.1f} °C</div></div>
      <div><span class="lbl">HMV (DHW)</span><div class="val">{_fmt_bool(cmd.dhw_enable, 'Engedélyezve', 'Tiltva')}</div></div>
      <div><span class="lbl">Mért vízhőfok</span><div class="val">{_fmt_temp(b.t_boiler)}</div></div>
      <div><span class="lbl">Láng / Moduláció</span><div class="val">{_fmt_bool(b.flame_on, 'Ég', 'Ki')} / {f'{b.rel_mod_level:.0f}%' if b.rel_mod_level is not None else '–'}</div></div>
      <div><span class="lbl">Vészhőmérő (DS18B20)</span><div class="val">{_fmt_temp(b.backup_temp)}</div></div>
      <div><span class="lbl">Rendszernyomás</span><div class="val">{f'{b.ch_pressure:.2f} bar' if b.ch_pressure is not None else '–'}</div></div>
      <div><span class="lbl">ESP32 Wi-Fi / Watchdog</span><div class="val">{f'{b.wifi_signal:.0f} dBm' if b.wifi_signal is not None else '–'} / {_fmt_bool(b.watchdog_active, 'VÉSZ!', 'OK')}</div></div>
    </div>
  </section>

  {render_zone(Zone.GROUND, 'Földszint')}
  {render_zone(Zone.UPSTAIRS, 'Emelet')}

  <footer class="card muted" style="margin-top:16px;display:flex;flex-wrap:wrap;gap:16px;justify-content:space-between">
    <span>Pi CPU: <strong>{_fmt_temp(s.cpu_temp_c)}</strong></span>
    <span>RAM: <strong>{f'{s.ram_used_percent:.1f}%' if s.ram_used_percent is not None else '–'}</strong></span>
    <span>SD: <strong>{f'{s.disk_used_percent:.1f}%' if s.disk_used_percent is not None else '–'}</strong></span>
    <span>Üzemidő: <strong>{f'{s.uptime_hours:.1f} óra' if s.uptime_hours is not None else '–'}</strong></span>
  </footer>
</body>
</html>
"""


def create_web_app(facade: ControllerFacade) -> web.Application:
    app = web.Application()

    async def handle_index(_request: web.Request) -> web.Response:
        return web.Response(text=render_dashboard_html(facade), content_type="text/html")

    async def handle_health(_request: web.Request) -> web.Response:
        return web.json_response(
            {
                "status": "ok",
                "mqtt_connected": facade.connected,
                "mode": facade.engine.state.mode.value,
                "ch_enable": facade.last_command.ch_enable,
                "dhw_enable": facade.last_command.dhw_enable,
                "target_flow_temp": facade.last_command.target_flow_temp,
            }
        )

    async def handle_mode(request: web.Request) -> web.Response:
        data = await request.post()
        mode_str = str(data.get("mode", ""))
        try:
            mode = HeatingMode.from_str(mode_str)
        except ValueError as exc:
            raise web.HTTPBadRequest(text=str(exc)) from exc
        facade.apply_mode(mode)
        raise web.HTTPFound("/")

    async def handle_room_delta(request: web.Request) -> web.Response:
        device = request.match_info["device"]
        room = facade.engine.config.room_by_device(device)
        if room is None:
            raise web.HTTPNotFound(text=f"Ismeretlen szoba: {device}")
        data = await request.post()
        try:
            delta = float(data.get("delta", "0"))
        except ValueError as exc:
            raise web.HTTPBadRequest(text="Érvénytelen hőfok-eltérés") from exc

        trv = facade.engine.trvs[device]
        base = trv.target_temp if trv.target_temp is not None else facade.engine.desired_target_for_room(room)
        facade.apply_room_target(device, base + delta)
        raise web.HTTPFound("/")

    async def handle_dhw_override(request: web.Request) -> web.Response:
        data = await request.post()
        enabled = str(data.get("enabled", "0")) in ("1", "true", "True", "ON")
        facade.apply_dhw_override(enabled)
        raise web.HTTPFound("/")

    app.router.add_get("/", handle_index)
    app.router.add_get("/health", handle_health)
    app.router.add_post("/mode", handle_mode)
    app.router.add_post("/room/{device}/delta", handle_room_delta)
    app.router.add_post("/dhw-override", handle_dhw_override)
    return app
