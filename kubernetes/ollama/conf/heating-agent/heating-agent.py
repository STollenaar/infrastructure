#!/usr/bin/env python3
"""heating-agent: runs the electric baseboard heating in Home Assistant room by room,
so a room is warm while it is used and cools off while it is not.

Each room (one thermostat, see ROOMS) has a comfort temperature, a setback
temperature and comfort windows: the times it is normally used. Outside its windows
a room sits at its setback. Before a window starts the room is pre-heated, so it is
at comfort when the window begins. How long that takes is learned per room: a small
model (warm-up rate at full power, heat loss per degree of indoor-outdoor
difference, heat from other sources) is fitted to the thermostat's own temperature
and heating-demand readings and the outdoor temperature.

On top of the schedule:
  presence  When everyone in PRESENCE_ENTITIES (person / device_tracker) has been away
            for AWAY_DELAY_MINUTES, every room goes to its away temperature.
            unknown / unavailable counts as no information. With no information the
            schedule runs as if someone is home. AWAY_SWITCH (an input_boolean, on =
            away) and the A2A `away` command force it.
  activity  Per-room sensors (e.g. TV plug power) keep a room at comfort, or bring
            it to comfort, while they are active and for ACTIVITY_LINGER_MINUTES after.
  weather   A forecast low at or below COLD_THRESHOLD_C within COLD_LOOKAHEAD_HOURS
            is a cold snap: setbacks are raised to COLD_MIN_SETPOINT. The outdoor
            temperature also feeds the pre-heat model.
  by hand   Changing a thermostat (in HA or on the wall) is never undone on the spot:
              - during comfort, the new value becomes that room's comfort temperature;
              - during a setback (or pre-heat or away), a value below the setback
                becomes the room's setback temperature; a higher value is kept for
                MANUAL_HOLD_HOURS, or until the room's next comfort window if sooner.
            Turning a thermostat off is respected: it is left alone until it is back
            on heat.

Every change is visible in HA: sensor.heating_agent_<room> shows each room's mode,
target and next change. Phone notifications only go out for things that need
attention: how a change by hand was taken, alerts (a heater running flat out
without warming the room, which means an open window or heaters without power;
thermostats dropping off the network; the old HA schedule automations switched back
on), and the weekly report. The weekly report compares heating kWh and cost with
what the house used before the agent at the same weather (BASELINE_MODEL); the LLM
adds a short summary and suggestions.

LiteLLM exposes this service as an A2A agent (see ../litellm/config.yaml). It
answers JSON-RPC message/send with plain-text commands:
  status              what every room is doing now and why
  report              the latest weekly report
  savings [days]      heating kWh / cost vs. the pre-agent baseline (default 7 days)
  away [hours]        treat the house as empty (until `home`/`auto`, or for hours)
  home                treat the house as occupied for 24 h, whatever presence says
  auto                follow presence again
  boost <room> [h]    comfort now for a room (default MANUAL_HOLD_HOURS)
  resume <room|all>   drop holds and boosts, back to the schedule
  anything else       answered by the LLM from the current status and report
"""

from __future__ import annotations

import json
import math
import os
import re
import secrets
import sys
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from zoneinfo import ZoneInfo

from websockets.sync.client import connect as ws_connect


def env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None:
        sys.exit(f"missing required environment variable {name}")
    return value


def env_bool(name: str, default: str) -> bool:
    return env(name, default).strip().lower() in ("1", "true", "yes", "on")


HA_URL = env("HA_URL").rstrip("/")
HA_TOKEN = env("HA_TOKEN")
LITELLM_URL = env("LITELLM_URL", "").rstrip("/")
LITELLM_KEY = env("LITELLM_KEY", "")
MODEL = env("MODEL", "gemma4-26b")
LLM_TIMEOUT = int(env("LLM_TIMEOUT", "900"))  # a cold model swap alone can take minutes
# Free-form questions over A2A. LiteLLM gives the agent about a minute to answer.
CHAT_TIMEOUT = int(env("CHAT_TIMEOUT", "50"))
TZ = ZoneInfo(env("TZ", "UTC"))

WEATHER_ENTITY = env("WEATHER_ENTITY", "weather.forecast_home")
# The meter and its $/kWh come from Home Assistant's Energy settings (the grid
# source). These two only override that when set.
METER_ENTITY_OVERRIDE = env("METER_ENTITY", "")
ENERGY_PRICE_OVERRIDE = env("ENERGY_PRICE", "")
# Rated heater wattage behind each thermostat; turns heating demand (%) into kWh.
HEATER_WATTS: dict[str, float] = json.loads(env("HEATER_WATTS", "{}"))
DEFAULT_HEATER_WATTS = float(env("DEFAULT_HEATER_WATTS", "1500"))

# HA notify services (without the "notify." prefix).
NOTIFY_SERVICES = [s.strip() for s in env("NOTIFY_SERVICES", "").split(",") if s.strip()]
QUIET_HOURS = env("QUIET_HOURS", "22-7")  # local hours without routine notifications

# Per thermostat: comfort, setback, schedule, activity, ... (see load_rooms).
ROOMS_CONFIG: dict = json.loads(env("ROOMS"))
PRESENCE_ENTITIES = [e.strip() for e in env("PRESENCE_ENTITIES", "").split(",") if e.strip()]
AWAY_SWITCH = env("AWAY_SWITCH", "")
AWAY_DELAY_MINUTES = float(env("AWAY_DELAY_MINUTES", "30"))
AWAY_SETBACK_C = float(env("AWAY_SETBACK_C", "15"))  # rooms go to min(own setback, this) while away
ACTIVITY_LINGER_MINUTES = float(env("ACTIVITY_LINGER_MINUTES", "30"))
PREHEAT_MAX_HOURS = float(env("PREHEAT_MAX_HOURS", "4"))
MANUAL_HOLD_HOURS = float(env("MANUAL_HOLD_HOURS", "3"))
COLD_THRESHOLD_C = float(env("COLD_THRESHOLD_C", "-12"))
COLD_LOOKAHEAD_HOURS = float(env("COLD_LOOKAHEAD_HOURS", "8"))
COLD_MIN_SETPOINT = float(env("COLD_MIN_SETPOINT", "16"))
# Sanity limits for configured temperatures. Values set by hand are taken as they are.
MIN_SETPOINT = float(env("MIN_SETPOINT", "10"))
MAX_SETPOINT = float(env("MAX_SETPOINT", "25"))
CONTROL_INTERVAL_SECONDS = float(env("CONTROL_INTERVAL_SECONDS", "120"))
# false: work out and show what it would do (sensor.heating_agent_*) without
# changing any thermostat.
AUTO_APPLY = env_bool("AUTO_APPLY", "true")
# Testing: no writes to Home Assistant at all (no setpoints, notifications, sensors).
DRY_RUN = env_bool("DRY_RUN", "false")
STATUS_ENTITIES = env_bool("STATUS_ENTITIES", "true")
REPORT_WEEKDAY = int(env("REPORT_WEEKDAY", "0"))  # 0 = Monday
REPORT_HOUR = int(env("REPORT_HOUR", "8"))
# Heating kWh/day the house used before the agent, by weather:
#   intercept + per_hdd * HDD + per_hdd_wind * HDD * wind_kmh / 25
# HDD = heating degree-days below hdd_base (C). sd = daily scatter (kWh) of that fit.
# rooms (optional): each thermostat's share of that heating, to show per room how far
# it is from its own pre-agent level.
BASELINE: dict = json.loads(env("BASELINE_MODEL", "{}"))
BACKFILL_DAYS = int(env("BACKFILL_DAYS", "7"))

PORT = int(env("PORT", "8080"))
AGENT_URL = env("AGENT_URL", f"http://heating-agent:{PORT}/")
STATE_FILE = env("STATE_FILE", "/data/state.json")

NOTIFY_TAG = "heating-agent"
HDD_BASE = float(BASELINE.get("hdd_base", 18))


def now_ts() -> float:
    return time.time()


def now_local() -> datetime:
    return datetime.fromtimestamp(now_ts(), TZ)


def log(*args) -> None:
    print(now_local().strftime("%Y-%m-%d %H:%M:%S"), *args, flush=True)


def when(ts: float | None) -> str:
    """Local time of ts, with the day when it is not today."""
    if ts is None:
        return "-"
    d, n = datetime.fromtimestamp(ts, TZ), now_local()
    if d.date() == n.date():
        return d.strftime("%H:%M")
    if d.date() == n.date() + timedelta(days=1):
        return "tomorrow " + d.strftime("%H:%M")
    return d.strftime("%a %H:%M")


def fmt(t: float | None) -> str:
    return "-" if t is None else f"{t:g}"


# ---------------------------------------------------------------- rooms and schedules

DAY_NAMES = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]


def parse_days(key: str) -> set[int]:
    """'daily', 'weekdays', 'weekend', 'mon', 'sun-thu', 'mon,wed,fri' -> weekday numbers."""
    key = key.strip().lower()
    named = {"daily": range(7), "weekdays": range(5), "weekend": (5, 6)}
    if key in named:
        return set(named[key])
    out: set[int] = set()
    for part in key.split(","):
        ends = [DAY_NAMES.index(p.strip()[:3]) for p in part.split("-")]
        i, last = ends[0], ends[-1]
        out.add(i)
        while i != last:
            i = (i + 1) % 7
            out.add(i)
    return out


def parse_window(text: str) -> tuple[int, int]:
    """'22:00-07:30' -> minutes since midnight (start, end). end <= start runs past midnight."""
    def minutes(x: str) -> int:
        h, m = x.strip().split(":")
        return int(h) * 60 + int(m)

    a, b = text.split("-")
    return minutes(a), minutes(b)


def clamp_config(t) -> float:
    return min(max(float(t), MIN_SETPOINT), MAX_SETPOINT)


def load_rooms(config: dict) -> dict[str, dict]:
    """ROOMS entries look like
        {"comfort": 20, "setback": 17,
         "schedule": {"weekdays": ["07:00-22:30"], "weekend": ["08:30-23:00"]},
         "activity": [{"entity": "sensor.tv_plug_power", "above": 20}],
         "linger_minutes": 30, "idle_minutes": 90, "name": "Living Room"}
    schedule keys: daily, weekdays, weekend, mon..sun, ranges like sun-thu; a window
    belongs to the day it starts on. activity: "above" (numeric state), "states" (a
    list), or neither (on / home / playing). idle_minutes: with activity sensors,
    a comfort window is only kept while one was active in the last idle_minutes."""
    rooms = {}
    for eid, cfg in config.items():
        schedule = []
        for days, windows in (cfg.get("schedule") or {}).items():
            for w in windows:
                schedule.append((parse_days(days), *parse_window(w)))
        comfort = clamp_config(cfg["comfort"])
        rooms[eid] = {
            "entity_id": eid,
            "name": cfg.get("name") or "",
            "comfort": comfort,
            "setback": min(clamp_config(cfg.get("setback", comfort)), comfort),
            "schedule": schedule,
            "schedule_text": "; ".join(f"{d}: {', '.join(w)}" for d, w in (cfg.get("schedule") or {}).items()) or "none",
            "activity": cfg.get("activity") or [],
            "linger": float(cfg.get("linger_minutes", ACTIVITY_LINGER_MINUTES)),
            "idle_minutes": float(cfg["idle_minutes"]) if cfg.get("idle_minutes") else None,
            "watts": float(HEATER_WATTS.get(eid, DEFAULT_HEATER_WATTS)),
            "demand_sensor": None,
        }
    return rooms


ROOMS = load_rooms(ROOMS_CONFIG)


def local_at(d: date, minutes: int) -> datetime:
    d += timedelta(days=minutes // 1440)
    minutes %= 1440
    return datetime(d.year, d.month, d.day, minutes // 60, minutes % 60, tzinfo=TZ)


def comfort_intervals(room: dict, around: float, days: int = 8) -> list[tuple[float, float]]:
    """The room's comfort windows from yesterday to `days` ahead, merged, as epoch pairs."""
    base = datetime.fromtimestamp(around, TZ).date() - timedelta(days=1)
    spans = []
    for i in range(days + 2):
        d = base + timedelta(days=i)
        for weekdays, a, b in room["schedule"]:
            if d.weekday() in weekdays:
                start = local_at(d, a)
                end = local_at(d + timedelta(days=1) if b <= a else d, b)
                spans.append((start.timestamp(), end.timestamp()))
    spans.sort()
    merged: list[list[float]] = []
    for s, e in spans:
        if merged and s <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], e)
        else:
            merged.append([s, e])
    return [(s, e) for s, e in merged]


def schedule_state(room: dict, at: float) -> tuple[tuple[float, float] | None, tuple[float, float] | None]:
    """(current comfort window or None, next comfort window or None)."""
    current = None
    for s, e in comfort_intervals(room, at):
        if s <= at < e:
            current = (s, e)
        elif s > at:
            return current, (s, e)
    return current, None


# ---------------------------------------------------------------- persistent state

state_lock = threading.RLock()
RUNTIME: dict = {"samples": {}, "struggle": {}, "posted": {}, "outdoor": None, "wind": None, "wx_last": None,
                 "forecast_at": 0.0, "coldest": None, "cold_snap": False, "presence": "", "away": False,
                 "away_until": None, "started": False, "report_running": False}


def new_room_state(eid: str) -> dict:
    room = ROOMS[eid]
    return {"comfort": room["comfort"], "comfort_seed": room["comfort"], "setback": room["setback"],
            "setback_seed": room["setback"], "seen": None, "written": None, "written_at": 0, "write_tries": 0,
            "override": None, "last_active": 0, "active_entity": None, "mode": None, "target": None,
            "reason": "", "next": None, "model": None, "unavailable_since": None, "unavailable_alerted": False,
            "struggle_alerted": 0, "preheat_for": None}


def load_state() -> dict:
    try:
        with open(STATE_FILE) as f:
            data = json.load(f)
    except FileNotFoundError:
        data = {}
    except Exception:
        log("state file unreadable, starting fresh")
        traceback.print_exc()
        data = {}
    if data and data.get("version") != 2:
        data = migrate_v1(data)
    data["version"] = 2
    for key, default in (("rooms", {}), ("presence_manual", None), ("away_since", None), ("weather_days", {}),
                         ("mode_days", {}), ("events", []), ("manual_changes", []), ("last_report", ""),
                         ("last_report_at", None), ("last_weekly", None), ("bad_days", []),
                         ("automation_warned", {}), ("cold_notified", 0), ("power_alerted", 0),
                         ("v2_started", None), ("backfilled", False)):
        data.setdefault(key, default)
    for eid, room in ROOMS.items():
        rs = data["rooms"].setdefault(eid, new_room_state(eid))
        for k, v in new_room_state(eid).items():
            rs.setdefault(k, v)
        # A changed value in ROOMS resets that room; otherwise what was set by hand stays.
        if rs["comfort_seed"] != room["comfort"]:
            rs["comfort"] = rs["comfort_seed"] = room["comfort"]
        if rs["setback_seed"] != room["setback"]:
            rs["setback"] = rs["setback_seed"] = room["setback"]
    return data


def migrate_v1(old: dict) -> dict:
    """v1 kept one target per room (ROOM_TARGETS, or what was set by hand). That
    becomes the comfort temperature, as long as its ROOM_TARGETS seed still matches."""
    rooms = {}
    for eid, room in ROOMS.items():
        rs = new_room_state(eid)
        seed = (old.get("target_seeds") or {}).get(eid)
        target = (old.get("targets") or {}).get(eid)
        if target is not None and seed == room["comfort"]:
            rs["comfort"] = float(target)
            rs["setback"] = min(rs["setback"], rs["comfort"])
        rs["seen"] = (old.get("seen_setpoints") or {}).get(eid)
        rooms[eid] = rs
    log("migrated v1 state: comfort " + ", ".join(f"{eid}={rs['comfort']:g}" for eid, rs in rooms.items()))
    return {"version": 2, "rooms": rooms, "migrated_from_v1": True}


STATE = load_state()


def save_state() -> None:
    with state_lock:
        os.makedirs(os.path.dirname(STATE_FILE) or ".", exist_ok=True)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump(STATE, f, indent=1, default=str)
        os.replace(tmp, STATE_FILE)


def event(room: str, text: str) -> None:
    with state_lock:
        STATE["events"].append({"t": now_local().isoformat(timespec="minutes"), "room": room, "event": text})
        STATE["events"] = STATE["events"][-300:]
    log(f"{room}: {text}" if room else text)


# ---------------------------------------------------------------- Home Assistant


def http_json(method: str, url: str, headers: dict, body=None, timeout: int = 30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json", **headers})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{method} {url} -> {e.code}: {e.read()[:500]!r}") from None
    if not raw:
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return raw.decode(errors="replace")


def ha(method: str, path: str, body=None, timeout: int = 30):
    return http_json(method, f"{HA_URL}{path}", {"Authorization": f"Bearer {HA_TOKEN}"}, body, timeout)


def ha_template(template: str) -> str:
    return str(ha("POST", "/api/template", {"template": template})).strip()


def ha_service(domain: str, service: str, data: dict, return_response: bool = False):
    suffix = "?return_response" if return_response else ""
    return ha("POST", f"/api/services/{domain}/{service}{suffix}", data)


def ha_states() -> dict[str, dict]:
    return {s["entity_id"]: s for s in ha("GET", "/api/states")}


def ws_url() -> str:
    return HA_URL.replace("https://", "wss://").replace("http://", "ws://") + "/api/websocket"


def ws_request(payload: dict, timeout: int = 60):
    """One websocket command on its own short-lived connection."""
    with ws_connect(ws_url(), max_size=64 * 1024 * 1024, open_timeout=20) as ws:
        hello = json.loads(ws.recv(timeout=20))
        if hello.get("type") != "auth_required":
            raise RuntimeError(f"unexpected websocket greeting: {hello}")
        ws.send(json.dumps({"type": "auth", "access_token": HA_TOKEN}))
        if json.loads(ws.recv(timeout=20)).get("type") != "auth_ok":
            raise RuntimeError("websocket auth failed")
        ws.send(json.dumps({"id": 1, **payload}))
        while True:
            msg = json.loads(ws.recv(timeout=timeout))
            if msg.get("id") == 1 and msg.get("type") == "result":
                if not msg.get("success"):
                    raise RuntimeError(f"{payload['type']} failed: {msg.get('error')}")
                return msg.get("result")


def in_quiet_hours(at: datetime | None = None) -> bool:
    at = at or now_local()
    try:
        a, b = (int(x) for x in QUIET_HOURS.split("-"))
    except ValueError:
        return False
    return a <= at.hour < b if a < b else at.hour >= a or at.hour < b


def notify(message: str, title: str = "Heating", tag: str = NOTIFY_TAG, urgent: bool = False) -> None:
    if DRY_RUN:
        log(f"[dry run] notify {title!r}: {message}")
        return
    data = {"tag": tag}
    if urgent:
        data.update({"importance": "high", "priority": "high", "ttl": 0})
    for service in NOTIFY_SERVICES:
        try:
            ha_service("notify", service, {"title": title, "message": message, "data": data})
        except Exception as e:
            log(f"notify.{service} failed: {e}")


def ha_notice(notice_id: str, title: str, message: str) -> None:
    """Same text in HA's notification bell, so it is there when HA is opened."""
    if DRY_RUN:
        log(f"[dry run] notice {notice_id}: {title}")
        return
    try:
        ha_service("persistent_notification", "create", {"notification_id": notice_id, "title": title, "message": message})
    except Exception as e:
        log(f"persistent_notification {notice_id} failed: {e}")


def ha_notice_dismiss(notice_id: str) -> None:
    if DRY_RUN:
        return
    try:
        ha_service("persistent_notification", "dismiss", {"notification_id": notice_id})
    except Exception as e:
        log(f"dismissing persistent_notification {notice_id} failed: {e}")


def set_temperature(eid: str, temp: float) -> None:
    ha_service("climate", "set_temperature", {"entity_id": eid, "temperature": temp})


def stat_start(row: dict) -> datetime:
    start = row["start"]
    if isinstance(start, (int, float)):
        return datetime.fromtimestamp(start / 1000, tz=timezone.utc).astimezone(TZ)
    return datetime.fromisoformat(start).astimezone(TZ)


def parse_ts(text: str) -> float:
    return datetime.fromisoformat(text).timestamp()


def energy_settings(states: dict[str, dict]) -> tuple[str, float | None, str]:
    """Meter entity, $/kWh and where the price came from, from the grid source in
    Home Assistant's Energy settings (a fixed price or a price entity). Env wins."""
    meter, price, source = "", None, "not configured"
    try:
        prefs = ws_request({"type": "energy/get_prefs"}) or {}
    except Exception as e:
        log(f"energy/get_prefs failed: {e}")
        prefs = {}
    grids = []
    for src in prefs.get("energy_sources", []):
        if src.get("type") == "grid":
            grids += src.get("flow_from") or [src]  # older HA nests meters under flow_from
    grids = [g for g in grids if g.get("stat_energy_from")]
    pick = next((g for g in grids if g["stat_energy_from"] == METER_ENTITY_OVERRIDE), grids[0] if grids else None)
    if pick:
        meter = pick["stat_energy_from"]
        if pick.get("entity_energy_price"):
            try:
                price, source = float(states[pick["entity_energy_price"]]["state"]), pick["entity_energy_price"]
            except (TypeError, ValueError, KeyError):
                log(f"price entity {pick['entity_energy_price']} has no usable state")
        elif pick.get("number_energy_price") is not None:
            price, source = float(pick["number_energy_price"]), "Home Assistant energy settings"
    if METER_ENTITY_OVERRIDE:
        meter = METER_ENTITY_OVERRIDE
    if ENERGY_PRICE_OVERRIDE:
        price, source = float(ENERGY_PRICE_OVERRIDE), "ENERGY_PRICE env"
    return meter, price, source


def discover_rooms() -> None:
    """Room names (HA area) and heating-demand sensors, once HA answers."""
    for eid, room in ROOMS.items():
        if not room["name"]:
            room["name"] = ha_template("{{ area_name('%s') or state_attr('%s', 'friendly_name') or '%s' }}" % (eid, eid, eid))
        room["demand_sensor"] = ha_template(
            "{{ device_entities(device_id('%s')) | select('match', 'sensor\\..*heating_demand') | first | default('') }}" % eid
        ) or None


# ---------------------------------------------------------------- room model (pre-heat)

# theta = [a, k, g]: the room temperature changes by
#   a * demand - k * (room - outdoor) + g      C per hour,
# a = warm-up at full power, k = heat loss per degree of difference, g = heat from
# elsewhere (other rooms, equipment). Seeded from the Dec 2026 warm-up / cool-down
# measurements, then fitted per room by recursive least squares on 45-minute slopes,
# using only stretches with the heater fully on (warming up) or fully off (cooling
# down). While the thermostat modulates around its setpoint its demand follows the
# room temperature, and fitting on that biases the warm-up rate toward zero.
SEED_THETA = [1.3, 0.02, 0.0]
SEED_P = [[0.25, 0.0, 0.0], [0.0, 0.0001, 0.0], [0.0, 0.0, 0.09]]
P_MAX_TRACE = 0.7
RLS_NOISE = 0.09  # (0.3 C/h)^2: slope noise from 0.1 C readings over 30 minutes
RLS_FORGET = 0.998  # per sample: about ten days of memory
SAMPLE_SECONDS = 2700


def room_model(rs: dict) -> dict:
    if not rs.get("model"):
        rs["model"] = {"theta": list(SEED_THETA), "P": [row[:] for row in SEED_P], "n": 0}
    return rs["model"]


def rls_update(m: dict, x: list[float], y: float) -> None:
    th, P = m["theta"], m["P"]
    Px = [sum(P[i][j] * x[j] for j in range(3)) for i in range(3)]
    den = RLS_NOISE + sum(x[i] * Px[i] for i in range(3))
    K = [v / den for v in Px]
    err = y - sum(th[i] * x[i] for i in range(3))
    m["theta"] = [th[i] + K[i] * err for i in range(3)]
    P = [[(P[i][j] - K[i] * Px[j]) / RLS_FORGET for j in range(3)] for i in range(3)]
    trace = P[0][0] + P[1][1] + P[2][2]
    if trace > P_MAX_TRACE:  # no excitation for a while: do not let P wind up
        P = [[v * P_MAX_TRACE / trace for v in row] for row in P]
    m["P"], m["n"] = P, m.get("n", 0) + 1


def learn(eid: str, rs: dict, ts: float, temp, demand, outdoor) -> None:
    """One reading. Every SAMPLE_SECONDS the temperature slope over that span, with
    the mean demand and indoor-outdoor difference, updates the room model."""
    if temp is None or demand is None or outdoor is None:
        return
    buf = RUNTIME["samples"].setdefault(eid, [])
    if buf and ts - buf[-1][0] > 20 * 60:  # a gap: start a new span
        buf.clear()
    buf.append((ts, float(temp), float(demand), float(outdoor)))
    span = buf[-1][0] - buf[0][0]
    if span < SAMPLE_SECONDS:
        return
    d = tin = tout = 0.0
    for (t0, T, dem, out), (t1, *_rest) in zip(buf, buf[1:]):
        d += (t1 - t0) * dem
        tin += (t1 - t0) * T
        tout += (t1 - t0) * out
    d, tin, tout = d / span / 100, tin / span, tout / span
    lowest = min(x[2] for x in buf[:-1])
    slope = (buf[-1][1] - buf[0][1]) / (span / 3600)
    buf[:] = [buf[-1]]
    if abs(slope) > 4:
        return  # a sensor jump, not the room
    heating, cooling = d >= 0.85 and lowest >= 70, d <= 0.05
    if not (heating or cooling):
        return  # modulating around the setpoint: not informative (see above)
    if heating and slope < -0.1:
        return  # heater on but the room cooling: window open or no power, not the room's normal behaviour
    rls_update(room_model(rs), [d, -(tin - tout), 1.0], slope)


def model_params(rs: dict) -> tuple[float, float, float]:
    a, k, g = room_model(rs)["theta"]
    # Physical bounds for a baseboard room: 0.6-4 C/h at full power, losing
    # 0.3-15%/h of the indoor-outdoor gap.
    return min(max(a, 0.6), 4.0), min(max(k, 0.003), 0.15), min(max(g, -0.5), 1.5)


def preheat_hours(rs: dict, temp, target: float, outdoor) -> float:
    """Hours at full power to bring the room from temp to target, with a margin."""
    if temp is None:
        return min(1.5, PREHEAT_MAX_HOURS)
    if temp >= target - 0.2:
        return 0.0
    a, k, g = model_params(rs)
    tout = outdoor if outdoor is not None else 0.0
    hours, t = 0.0, float(temp)
    while t < target - 0.1:
        rate = a - k * (t - tout) + g
        if rate < 0.05:
            return PREHEAT_MAX_HOURS
        hours += 0.1 / rate
        t += 0.1
        if hours > PREHEAT_MAX_HOURS:
            return PREHEAT_MAX_HOURS
    return min(PREHEAT_MAX_HOURS, hours * 1.15 + 0.25)


def recovery_floor(rs: dict, comfort: float, outdoor) -> float:
    """Lowest temperature the room can be brought back to comfort from within
    PREHEAT_MAX_HOURS at this outdoor temperature (same margin as pre-heat). A setback
    below it would leave the room cold when its comfort window starts."""
    a, k, g = model_params(rs)
    tout = outdoor if outdoor is not None else 0.0
    budget = max(0.0, (PREHEAT_MAX_HOURS - 0.25) / 1.15)
    hours, t = 0.0, comfort - 0.1
    while t > MIN_SETPOINT:
        rate = a - k * (t - tout) + g
        if rate < 0.05:
            return comfort  # cannot even get back to comfort at full power
        hours += 0.1 / rate
        if hours > budget:
            break
        t -= 0.1
    return min(comfort, math.ceil(round(t, 2) * 2) / 2)


# ---------------------------------------------------------------- inputs: weather, presence, activity


def sample_weather(states: dict[str, dict], now: float) -> None:
    a = (states.get(WEATHER_ENTITY) or {}).get("attributes") or {}
    t, wind = a.get("temperature"), a.get("wind_speed")
    RUNTIME["outdoor"], RUNTIME["wind"] = t, wind
    last, RUNTIME["wx_last"] = RUNTIME["wx_last"], now
    if t is None or last is None:
        return
    add_weather(now, min(now - last, 900), float(t), float(wind or 0))


def add_weather(at: float, secs: float, temp: float, wind: float) -> None:
    day = datetime.fromtimestamp(at, TZ).date().isoformat()
    d = STATE["weather_days"].setdefault(day, {"secs": 0.0, "hdd": 0.0, "wind": 0.0, "temp": 0.0})
    d["secs"] += secs
    d["hdd"] += max(0.0, HDD_BASE - temp) * secs
    d["wind"] += wind * secs
    d["temp"] += temp * secs


def update_forecast(states: dict[str, dict], now: float) -> None:
    """Hourly: is a cold snap coming (forecast low <= COLD_THRESHOLD_C soon)?"""
    if now - RUNTIME["forecast_at"] < 3600:
        return
    RUNTIME["forecast_at"] = now
    coldest = None
    try:
        resp = ha_service("weather", "get_forecasts", {"entity_id": WEATHER_ENTITY, "type": "hourly"}, return_response=True)
        for f in resp["service_response"][WEATHER_ENTITY]["forecast"]:
            ts = parse_ts(f["datetime"])
            if ts <= now + COLD_LOOKAHEAD_HOURS * 3600 and f.get("temperature") is not None:
                if coldest is None or f["temperature"] < coldest[1]:
                    coldest = (ts, f["temperature"])
    except Exception as e:
        log(f"hourly forecast failed: {e}")
    if RUNTIME["outdoor"] is not None and (coldest is None or RUNTIME["outdoor"] < coldest[1]):
        coldest = (now, RUNTIME["outdoor"])
    was = RUNTIME["cold_snap"]
    RUNTIME["coldest"] = coldest
    RUNTIME["cold_snap"] = bool(coldest and coldest[1] <= COLD_THRESHOLD_C)
    if RUNTIME["cold_snap"] and not was:
        event("", f"cold snap: {coldest[1]:g} C at {when(coldest[0])}; setbacks raised to at least {COLD_MIN_SETPOINT:g} C")
        with state_lock:
            fresh = now - STATE["cold_notified"] > 12 * 3600
            if fresh:
                STATE["cold_notified"] = now
        if fresh and not in_quiet_hours():
            notify(f"{coldest[1]:g} C expected at {when(coldest[0])}. Rooms are not set below {COLD_MIN_SETPOINT:g} C until it passes.",
                   title="Cold snap: heating adjusted")


def presence(states: dict[str, dict], now: float) -> tuple[bool, float | None, str]:
    """(away, known return time, description)."""
    manual = STATE["presence_manual"]
    if manual and manual.get("until") is not None and manual["until"] <= now:
        STATE["presence_manual"] = manual = None
        event("", "manual away/home ended; following presence again")
    if manual:
        until = manual.get("until")
        text = f"set to {manual['mode']} by command" + (f" until {when(until)}" if until else "")
        return manual["mode"] == "away", until if manual["mode"] == "away" else None, text
    if AWAY_SWITCH and (states.get(AWAY_SWITCH) or {}).get("state") == "on":
        return True, None, f"{AWAY_SWITCH} is on"
    known = []
    for eid in PRESENCE_ENTITIES:
        s = (states.get(eid) or {}).get("state")
        if s in (None, "", "unknown", "unavailable"):
            continue
        known.append(s in ("home", "on"))
    if not known:
        STATE["away_since"] = None
        return False, None, "presence unknown (schedule only)"
    if any(known):
        STATE["away_since"] = None
        return False, None, "home"
    STATE["away_since"] = STATE["away_since"] or now
    left = AWAY_DELAY_MINUTES * 60 - (now - STATE["away_since"])
    if left <= 0:
        return True, None, f"away since {when(STATE['away_since'])}"
    return False, None, f"just left (away mode in {left / 60:.0f} min)"


def activity_now(room: dict, states: dict[str, dict]) -> str | None:
    """The first activity sensor that is active, or None."""
    for rule in room["activity"]:
        s = states.get(rule.get("entity", ""))
        if not s or s["state"] in ("unknown", "unavailable"):
            continue
        if "above" in rule:
            try:
                if float(s["state"]) > float(rule["above"]):
                    return rule["entity"]
            except ValueError:
                pass
        elif "states" in rule:
            if s["state"] in rule["states"]:
                return rule["entity"]
        elif s["state"] in ("on", "home", "playing"):
            return rule["entity"]
    return None


# ---------------------------------------------------------------- control


def effective_setback(rs: dict) -> float:
    sb = rs["setback"]
    if RUNTIME["cold_snap"]:
        sb = max(sb, min(COLD_MIN_SETPOINT, rs["comfort"]))
    return sb


def away_temp(rs: dict) -> float:
    t = min(rs["setback"], AWAY_SETBACK_C)
    if RUNTIME["cold_snap"]:
        t = max(t, min(COLD_MIN_SETPOINT, rs["comfort"]))
    return t


def in_window_at(room: dict, at: float) -> bool:
    return schedule_state(room, at)[0] is not None


def decide(room: dict, rs: dict, temp, now: float) -> tuple[str, float, str, float | None]:
    """(mode, target C, reason, time of the next planned change)."""
    comfort = rs["comfort"]
    current, upcoming = schedule_state(room, now)
    ov = rs.get("override")
    if ov and ov["until"] > now and ov.get("until_preheat") and upcoming and not RUNTIME["away"]:
        # A value set by hand during a setback lasts until pre-heat has to start.
        if upcoming[0] - now <= preheat_hours(rs, temp, comfort, RUNTIME["outdoor"]) * 3600:
            ov["until"] = now
    if ov and ov["until"] > now:
        return "override", ov["temp"], f"{ov['reason']}, until {when(ov['until'])}", ov["until"]
    if ov:
        rs["override"] = None
        event(room["name"], f"{ov['reason']} ended, back to the schedule")
    if RUNTIME["away"]:
        back = RUNTIME["away_until"]
        if back and in_window_at(room, back):
            lead = preheat_hours(rs, temp, comfort, RUNTIME["outdoor"]) * 3600
            if back - now <= lead:
                return "preheat", comfort, f"warming up for your return at {when(back)}", back
        return "away", away_temp(rs), "nobody home", back
    if now - rs.get("last_active", 0) <= room["linger"] * 60:
        return "active", comfort, f"in use ({rs.get('active_entity')})", None
    sb = effective_setback(rs)
    floor = recovery_floor(rs, comfort, RUNTIME["outdoor"])
    held = f" (held at {floor:g} C so it can warm up in time)" if floor > sb else ""
    sb = max(sb, floor)
    if current:
        start, end = current
        idle = room["idle_minutes"]
        if idle and room["activity"] and now - start > idle * 60 and now - rs.get("last_active", 0) > idle * 60:
            return "idle", sb, f"not used for {idle:g} min (window until {when(end)}){held}", end
        return "comfort", comfort, f"until {when(end)}", end
    if upcoming:
        start = upcoming[0]
        lead = preheat_hours(rs, temp, comfort, RUNTIME["outdoor"]) * 3600
        # Once started, pre-heat runs until the window opens, so it does not flip
        # back to setback each time the room gets close to comfort early.
        if rs.get("preheat_for") == start or start - now <= lead:
            rs["preheat_for"] = start
            return "preheat", comfort, f"warming up for {when(start)}", start
        return "setback", sb, f"comfort from {when(start)}, pre-heat from about {when(start - lead)}{held}", start - lead
    return "setback", sb, f"no comfort windows{held}", None


def step_round(t: float, attrs: dict) -> float:
    step = float(attrs.get("target_temp_step") or 0.5)
    t = round(t / step) * step
    lo, hi = attrs.get("min_temp"), attrs.get("max_temp")
    if lo is not None:
        t = max(t, float(lo))
    if hi is not None:
        t = min(t, float(hi))
    return round(t, 1)


def handle_manual(room: dict, rs: dict, value: float, now: float) -> str:
    """A setpoint changed by hand (HA or the wall): work out what it means."""
    name, mode = room["name"], rs.get("mode")
    _current, upcoming = schedule_state(room, now)
    next_start = upcoming[0] if upcoming else None
    with state_lock:
        STATE["manual_changes"].append({"t": now_local().isoformat(timespec="minutes"), "room": name, "mode": mode, "value": value})
        STATE["manual_changes"] = STATE["manual_changes"][-100:]
    if mode in ("comfort", "active", "idle") or (mode == "preheat" and value > rs["comfort"]):
        if mode == "idle":
            rs["last_active"], rs["active_entity"] = now, "changed by hand"
        old, rs["comfort"], rs["override"] = rs["comfort"], value, None
        rs["setback"] = min(rs["setback"], value)
        return f"{name}: {value:g} C is now its comfort temperature (was {old:g} C)."
    if mode == "preheat":  # lowered while warming up: pause the pre-heat until the window opens
        if value < rs["setback"]:
            rs["setback"] = value
        rs["override"] = {"temp": value, "until": next_start or now + MANUAL_HOLD_HOURS * 3600, "reason": "set by hand"}
        return f"{name}: pre-heat paused, keeping {value:g} C until {when(rs['override']['until'])}, when its comfort window starts."
    if value < effective_setback(rs) and mode != "off":
        old, rs["setback"] = rs["setback"], value
        rs["override"] = {"temp": value, "until": next_start or now + 7 * 86400, "reason": "set by hand", "until_preheat": True}
        return f"{name}: {value:g} C is now its setback temperature, used while the room is not in use (was {old:g} C)."
    until = now + MANUAL_HOLD_HOURS * 3600
    if next_start and next_start > now:
        until = min(until, next_start)
    rs["override"] = {"temp": value, "until": until, "reason": "set by hand", "until_preheat": True}
    return (f"{name}: keeping {value:g} C until {when(until)} at the latest, then back to the schedule. "
            "Change it during comfort hours to make it the comfort temperature.")


def control_room(eid: str, room: dict, st: dict | None, states: dict[str, dict], now: float, notes: list[str]) -> None:
    rs = STATE["rooms"][eid]
    name = room["name"]
    if st is None or st["state"] in ("unavailable", "unknown"):
        since = rs["unavailable_since"] = rs["unavailable_since"] or now
        if now - since >= 1800 and not rs["unavailable_alerted"]:
            rs["unavailable_alerted"] = True
            event(name, "thermostat unavailable for 30 min")
            notes.append(f"{name}: the thermostat has been unavailable since {when(since)} (Zigbee?). Its heater keeps its last setpoint.")
        rs["mode"], rs["reason"] = "unavailable", "thermostat not reachable"
        return
    if rs["unavailable_since"]:
        event(name, "thermostat back")
    rs["unavailable_since"], rs["unavailable_alerted"] = None, False

    a = st["attributes"]
    sp, temp, demand = a.get("temperature"), a.get("current_temperature"), a.get("pi_heating_demand")
    learn(eid, rs, now, temp, demand, RUNTIME["outdoor"])

    active = activity_now(room, states)
    if active:
        rs["last_active"], rs["active_entity"] = now, active

    # Changed by hand: moved since the last look, and not to what the agent wrote.
    if sp is not None:
        sp = float(sp)
        seen, written = rs.get("seen"), rs.get("written")
        if seen is not None and abs(sp - seen) >= 0.25 and (written is None or abs(sp - written) >= 0.25) and rs.get("mode"):
            msg = handle_manual(room, rs, sp, now)
            rs["written"] = sp  # what is on the thermostat now is the agreed value
            event(name, f"changed by hand to {sp:g} C ({rs.get('mode')}): {msg}")
            notes.append(msg)
        rs["seen"] = sp

    if st["state"] != "heat":
        if rs.get("mode") != "off":
            event(name, f"thermostat is {st['state']}; leaving it alone")
        rs.update(mode="off", target=None, reason=f"thermostat {st['state']} (set by hand)", next=None)
        return

    mode, target, reason, nxt = decide(room, rs, temp, now)
    target = step_round(target, a)
    if (mode, target) != (rs.get("mode"), rs.get("target")):
        event(name, f"{mode} {target:g} C ({reason})")
    rs.update(mode=mode, target=target, reason=reason, next=nxt)
    day = now_local().date().isoformat()
    bucket = STATE["mode_days"].setdefault(day, {}).setdefault(eid, {})
    bucket[mode] = bucket.get(mode, 0) + CONTROL_INTERVAL_SECONDS

    if sp is None or abs(sp - target) >= 0.25:
        write_setpoint(eid, room, rs, target, sp, now)

    if struggling(eid, rs, now, temp, demand, sp):
        RUNTIME.setdefault("struggling_now", []).append(name)


def write_setpoint(eid: str, room: dict, rs: dict, target: float, current, now: float) -> None:
    if not AUTO_APPLY or DRY_RUN:
        return  # the plan is still shown in sensor.heating_agent_*
    if rs.get("written") == target and now - rs.get("written_at", 0) < 600:
        return  # sent recently; give the thermostat time to report it
    if rs.get("written") == target:
        rs["write_tries"] = rs.get("write_tries", 0) + 1
        if rs["write_tries"] == 3:
            event(room["name"], f"setpoint {target:g} C still not taken after 3 tries (thermostat shows {current})")
        if rs["write_tries"] > 3 and now - rs.get("written_at", 0) < 3600:
            return
    else:
        rs["write_tries"] = 0
    try:
        set_temperature(eid, target)
        rs["written"], rs["written_at"] = target, now
    except Exception as e:
        log(f"{room['name']}: set_temperature {target} failed: {e}")


def struggling(eid: str, rs: dict, now: float, temp, demand, sp) -> bool:
    """Heater at ~full power for 3 h, well below its setpoint, while the room does not
    warm although its model says it should: a window open, or no power to the heater.
    (A room that is just too cold for its heater in this weather is expected.)"""
    dq = RUNTIME["struggle"].setdefault(eid, [])
    if temp is None or demand is None or sp is None:
        dq.clear()
        return False
    dq.append((now, float(temp), float(demand), float(sp)))
    while len(dq) > 1 and dq[1][0] <= now - 3 * 3600:
        dq.pop(0)
    if dq[0][0] > now - 3 * 3600 + 600:
        return False
    mean_demand = sum(x[2] for x in dq) / len(dq)
    if mean_demand < 90 or min(x[3] - x[1] for x in dq) < 1.0 or dq[-1][1] - dq[0][1] >= 0.3:
        return False
    a, k, g = model_params(rs)
    tmean = sum(x[1] for x in dq) / len(dq)
    expected = (a - k * (tmean - (RUNTIME["outdoor"] if RUNTIME["outdoor"] is not None else 0.0)) + g) * 3
    return expected >= 1.0


def tick() -> None:
    now = now_ts()
    states = ha_states()
    notes: list[str] = []
    with state_lock:
        sample_weather(states, now)
    update_forecast(states, now)
    with state_lock:
        RUNTIME["away"], RUNTIME["away_until"], RUNTIME["presence"] = presence(states, now)
        RUNTIME["struggling_now"] = []
        for eid, room in ROOMS.items():
            control_room(eid, room, states.get(eid), states, now, notes)
        alerts = struggle_alerts(now)
        save_state()
    if notes:
        text = "\n".join(notes)
        notify(text, title="Heating")
        ha_notice(f"{NOTIFY_TAG}-manual", "Heating: your change", text)
    for title, text in alerts:
        notify(text, title=title, urgent=True)
        ha_notice(f"{NOTIFY_TAG}-alert", title, text)
    publish_status(now)


def struggle_alerts(now: float) -> list[tuple[str, str]]:
    rooms = RUNTIME["struggling_now"]
    if len(rooms) >= min(3, len(ROOMS)) and len(ROOMS) > 1:
        day = now_local().date().isoformat()
        if day not in STATE["bad_days"]:
            STATE["bad_days"] = (STATE["bad_days"] + [day])[-60:]
        if now - STATE["power_alerted"] > 6 * 3600:
            STATE["power_alerted"] = now
            event("", f"heaters at full power without warming: {', '.join(rooms)}")
            return [("Heating not working?", f"{', '.join(rooms)} have been heating at full power for 3 hours without getting warmer. "
                     "Check the heating breakers / power (like the Dec 22 outage) or open windows.")]
        return []
    out = []
    for name in rooms:
        eid = next(e for e, r in ROOMS.items() if r["name"] == name)
        rs = STATE["rooms"][eid]
        if now - rs["struggle_alerted"] > 24 * 3600:
            rs["struggle_alerted"] = now
            event(name, "heater at full power for 3 h without warming the room")
            out.append((f"{name}: heater can't keep up", f"{name} has been heating at full power for 3 hours without warming up. "
                        "A window or door open, or a heater fault?"))
    return out


# ---------------------------------------------------------------- status in HA


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_") or "room"


MODE_ICONS = {"comfort": "mdi:radiator", "active": "mdi:radiator", "preheat": "mdi:radiator", "override": "mdi:hand-back-right",
              "setback": "mdi:radiator-disabled", "idle": "mdi:radiator-disabled", "away": "mdi:home-export-outline", "off": "mdi:radiator-off"}


def publish_status(now: float) -> None:
    if not STATUS_ENTITIES or DRY_RUN:
        return
    with state_lock:
        payloads = {}
        for eid, room in ROOMS.items():
            rs = STATE["rooms"][eid]
            a, k, g = model_params(rs)
            payloads[f"sensor.heating_agent_{slug(room['name'])}"] = {
                "state": rs.get("mode") or "unknown",
                "attributes": {
                    "friendly_name": f"Heating {room['name']}",
                    "icon": MODE_ICONS.get(rs.get("mode"), "mdi:radiator"),
                    "thermostat": eid,
                    "target": rs.get("target"),
                    "comfort": rs["comfort"],
                    "setback": effective_setback(rs),
                    "reason": rs.get("reason"),
                    "next_change": datetime.fromtimestamp(rs["next"], TZ).isoformat(timespec="minutes") if rs.get("next") else None,
                    "schedule": room["schedule_text"],
                    "warmup_c_per_hour": round(a, 2),
                    "heat_loss_per_hour": round(k, 3),
                    "applies_changes": AUTO_APPLY,
                },
            }
        payloads["sensor.heating_agent"] = {
            "state": "away" if RUNTIME["away"] else "home",
            "attributes": {"friendly_name": "Heating agent", "icon": "mdi:home-thermometer",
                           "presence": RUNTIME["presence"], "cold_snap": RUNTIME["cold_snap"],
                           "outdoor": RUNTIME["outdoor"], "applies_changes": AUTO_APPLY,
                           "last_report": STATE.get("last_report_at")},
        }
    for entity, body in payloads.items():
        key = json.dumps(body, sort_keys=True, default=str)
        last = RUNTIME["posted"].get(entity)
        if last and last[0] == key and now - last[1] < 600:
            continue
        try:
            ha("POST", f"/api/states/{entity}", body)
            RUNTIME["posted"][entity] = (key, now)
        except Exception as e:
            log(f"posting {entity} failed: {e}")


def status_text() -> str:
    with state_lock:
        out = [f"Heating now ({now_local():%a %H:%M}): {RUNTIME['presence'] or 'starting'}; outdoor {fmt(RUNTIME['outdoor'])} C"
               + ("; cold snap" if RUNTIME["cold_snap"] else "")
               + ("" if AUTO_APPLY else "; observe-only (AUTO_APPLY=false), thermostats are not changed")]
        for eid, room in ROOMS.items():
            rs = STATE["rooms"][eid]
            a, k, _g = model_params(rs)
            out.append(f"- {room['name']}: {rs.get('mode') or '?'} {fmt(rs.get('target'))} C, {rs.get('reason') or ''} "
                       f"[comfort {rs['comfort']:g}, setback {effective_setback(rs):g}; warms {a:.1f} C/h, loses {k * 100:.1f}%/h of the indoor-outdoor gap]")
    return "\n".join(out)


# ---------------------------------------------------------------- startup: history backfill


def history(entity_ids: list[str], start: datetime, end: datetime) -> dict[str, list[dict]]:
    q = urllib.parse.urlencode({"filter_entity_id": ",".join(entity_ids), "end_time": end.isoformat(), "significant_changes_only": "0"})
    res = ha("GET", f"/api/history/period/{urllib.parse.quote(start.isoformat())}?{q}", timeout=180) or []
    return {series[0]["entity_id"]: series for series in res if series}


def backfill() -> None:
    """On first start: outdoor degree-days for the last days (for the weekly report)
    and the room models, from HA's recorded history."""
    end = now_local()
    start = end - timedelta(days=max(BACKFILL_DAYS, 1))
    series = history([WEATHER_ENTITY] + list(ROOMS), start, end)
    wx = [(parse_ts(s["last_updated"]), s["attributes"].get("temperature"), s["attributes"].get("wind_speed")) for s in series.get(WEATHER_ENTITY, [])]
    wx = [w for w in wx if w[1] is not None]
    if not wx:
        log("backfill: no weather history")
        return
    have = {d for d, v in STATE["weather_days"].items() if v["secs"] > 0}
    today = end.date().isoformat()
    for (t0, temp, wind), (t1, *_rest) in zip(wx, wx[1:] + [(end.timestamp(), None, None)]):
        t = t0
        while t < t1:  # split at midnight
            d = datetime.fromtimestamp(t, TZ)
            nxt = min(t1, (d.replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=1)).timestamp())
            key = d.date().isoformat()
            if key not in have and key != today:
                add_weather(t, nxt - t, float(temp), float(wind or 0))
            t = nxt

    def at(points, ts):  # step function lookup
        lo, hi = 0, len(points) - 1
        if ts < points[0][0]:
            return None
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if points[mid][0] <= ts:
                lo = mid
            else:
                hi = mid - 1
        return points[lo]

    for eid in ROOMS:
        pts = [(parse_ts(s["last_updated"]), s["attributes"].get("current_temperature"), s["attributes"].get("pi_heating_demand"))
               for s in series.get(eid, []) if s["state"] not in ("unavailable", "unknown")]
        if len(pts) < 10:
            continue
        rs = STATE["rooms"][eid]
        RUNTIME["samples"][eid] = []
        t = max(pts[0][0], wx[0][0])
        while t < end.timestamp():
            p, w = at(pts, t), at(wx, t)
            if p and w:
                learn(eid, rs, t, p[1], p[2], w[1])
            t += CONTROL_INTERVAL_SECONDS
        RUNTIME["samples"][eid] = []
        a, k, g = model_params(rs)
        log(f"backfill {ROOMS[eid]['name']}: {room_model(rs)['n']} samples -> warms {a:.2f} C/h at full power, "
            f"loses {k:.3f}/h per C of indoor-outdoor gap, other heat {g:+.2f} C/h")


def startup() -> None:
    discover_rooms()
    with state_lock:
        first = STATE["v2_started"] is None
        if first:
            STATE["v2_started"] = now_local().date().isoformat()
        need_backfill = not STATE["backfilled"]
    if need_backfill:
        try:
            with state_lock:
                backfill()
                STATE["backfilled"] = True
                save_state()
        except Exception:
            log("backfill failed; the models start from their defaults")
            traceback.print_exc()
    if first:
        ha_notice_dismiss(f"{NOTIFY_TAG}-applied")
        ha_notice_dismiss(f"{NOTIFY_TAG}-targets")
        lines = []
        for eid, room in ROOMS.items():
            rs = STATE["rooms"][eid]
            lines.append(f"- {room['name']}: {rs['comfort']:g} C during {room['schedule_text']}; {rs['setback']:g} C otherwise"
                         + (f"; also while {', '.join(r['entity'] for r in room['activity'])} is active" if room["activity"] else ""))
        text = ("The heating agent now runs each room on a schedule: warm while the room is used, set back while it is not, "
                "and pre-heated so it is warm on time. Change a thermostat during comfort hours to change its comfort temperature; "
                "outside them a change is kept for a few hours.\n" + "\n".join(lines))
        ha_notice(f"{NOTIFY_TAG}-intro", "Heating agent: room schedules", text)
    check_automations()
    RUNTIME["started"] = True


# ---------------------------------------------------------------- weekly report


def expected_kwh(hdd: float, wind: float) -> float:
    if not BASELINE:
        return 0.0
    return max(0.0, BASELINE.get("intercept", 0) + BASELINE.get("per_hdd", 0) * hdd + BASELINE.get("per_hdd_wind", 0) * hdd * wind / 25)


def period_numbers(start_day: date, end_day: date) -> dict:
    """Heating and meter kWh per day in [start_day, end_day), with the baseline."""
    states = ha_states()
    meter, price, price_source = energy_settings(states)
    start = datetime(start_day.year, start_day.month, start_day.day, tzinfo=TZ)
    end = datetime(end_day.year, end_day.month, end_day.day, tzinfo=TZ)
    ids = [r["demand_sensor"] for r in ROOMS.values() if r["demand_sensor"]] + ([meter] if meter else [])
    stats = ws_request({"type": "recorder/statistics_during_period", "start_time": start.isoformat(), "end_time": end.isoformat(),
                        "statistic_ids": ids, "period": "hour", "types": ["mean", "change"]}, timeout=120) or {}
    keys = [(start_day + timedelta(days=i)).isoformat() for i in range((end_day - start_day).days)]
    days = {k: {"rooms": {eid: [0.0, 0] for eid in ROOMS}, "meter": [0.0, 0]} for k in keys}
    for eid, room in ROOMS.items():
        for row in stats.get(room["demand_sensor"] or "", []):
            k = stat_start(row).date().isoformat()
            if row.get("mean") is not None and k in days:
                days[k]["rooms"][eid][0] += room["watts"] / 1000 * row["mean"] / 100
                days[k]["rooms"][eid][1] += 1
    for row in stats.get(meter, []) if meter else []:
        k = stat_start(row).date().isoformat()
        if row.get("change") is not None and 0 <= row["change"] < 50 and k in days:  # < 50: skip meter resets
            days[k]["meter"][0] += row["change"]
            days[k]["meter"][1] += 1
    with state_lock:
        wdays, bad, modes = dict(STATE["weather_days"]), set(STATE["bad_days"]), dict(STATE["mode_days"])
    out = []
    for k in keys:
        v, w = days[k], wdays.get(k)
        w_ok = bool(w and w["secs"] >= 20 * 3600)
        hdd = w["hdd"] / w["secs"] if w and w["secs"] else None
        wind = w["wind"] / w["secs"] if w and w["secs"] else None
        heat = sum(x[0] for x in v["rooms"].values())
        rooms_ok = all(x[1] >= 22 for x in v["rooms"].values())
        out.append({"day": k, "heat": heat, "rooms": {e: x[0] for e, x in v["rooms"].items()}, "meter": v["meter"][0],
                    "meter_ok": v["meter"][1] >= 23, "hdd": hdd, "wind": wind,
                    "outdoor": w["temp"] / w["secs"] if w and w["secs"] else None,
                    "expected": expected_kwh(hdd, wind) if w_ok else None,
                    "ok": rooms_ok and w_ok and k not in bad and bool(BASELINE)})
    clean = [d for d in out if d["ok"]]
    exp = sum(d["expected"] for d in clean)
    act = sum(d["heat"] for d in clean)
    shares = BASELINE.get("rooms") or {}
    vs_own = {}
    for eid, room in ROOMS.items():
        own = exp * float(shares.get(eid, 0))
        if own >= 0.05 * exp > 0:  # skip rooms that hardly heated before (e.g. warmed by a neighbour)
            vs_own[room["name"]] = round(sum(d["rooms"][eid] for d in clean) / own, 2)
    wx_out = [d["outdoor"] for d in out if d["outdoor"] is not None]
    wx_hdd = [d["hdd"] for d in out if d["hdd"] is not None]
    mode_hours = {}
    for eid, room in ROOMS.items():
        tot: dict[str, float] = {}
        cnt = 0
        for k in keys:
            m = (modes.get(k) or {}).get(eid)
            if m:
                cnt += 1
                for mode, secs in m.items():
                    tot[mode] = tot.get(mode, 0) + secs / 3600
        mode_hours[room["name"]] = {mode: round(h / cnt, 1) for mode, h in tot.items()} if cnt else {}
    heat_total = sum(d["heat"] for d in out)
    return {
        "from": keys[0] if keys else None, "to": keys[-1] if keys else None, "days": len(out), "comparable_days": len(clean),
        "heat_kwh": round(heat_total, 1), "meter_kwh": round(sum(d["meter"] for d in out), 1),
        "meter_complete": all(d["meter_ok"] for d in out), "price_per_kwh": price, "price_source": price_source,
        "heat_cost": round(heat_total * price, 2) if price is not None else None,
        "rooms_kwh": {ROOMS[e]["name"]: round(sum(d["rooms"][e] for d in out), 1) for e in ROOMS},
        "comparable_heat_kwh": round(act, 1), "comparable_expected_kwh": round(exp, 1),
        "vs_baseline_pct": round(100 * (act - exp) / exp, 1) if exp > 0 else None,
        "rooms_vs_own_baseline": vs_own,
        "noise_pct": round(100 * BASELINE.get("sd", 3.6) * len(clean) ** 0.5 / exp, 1) if exp > 0 else None,
        "avg_outdoor": round(sum(wx_out) / len(wx_out), 1) if wx_out else None,
        "avg_hdd": round(sum(wx_hdd) / len(wx_hdd), 1) if wx_hdd else None,
        "hours_per_day_by_mode": mode_hours, "per_day": out,
    }


def numbers_text(n: dict, since: dict | None = None) -> str:
    def money(v):
        return f" (${v:,.2f})" if v is not None else ""

    d0, d1 = date.fromisoformat(n["from"]), date.fromisoformat(n["to"])
    lines = [f"Heating {d0:%b} {d0.day} - {d1:%b} {d1.day} ({n['days']} days): about {n['heat_kwh']:g} kWh{money(n['heat_cost'])}; "
             f"whole house {n['meter_kwh']:g} kWh" + ("" if n["meter_complete"] else " (meter has gaps)") + "."]
    if n["avg_outdoor"] is not None:
        lines.append(f"Outdoor average {n['avg_outdoor']:g} C ({n['avg_hdd']:g} degree-days/day).")
    if n["vs_baseline_pct"] is not None:
        lines.append(f"Before the agent ({BASELINE.get('label', 'baseline')}) the same weather took about {n['comparable_expected_kwh']:g} kWh; "
                     f"this period {n['comparable_heat_kwh']:g} kWh: {n['vs_baseline_pct']:+g}% "
                     f"(over {n['comparable_days']} comparable days; +/-{n['noise_pct']:g}% is normal scatter).")
    else:
        lines.append("Not enough complete days (weather and heating data) to compare with the baseline.")
    total = n["heat_kwh"] or 1
    def room_part(r, v):
        ratio = n["rooms_vs_own_baseline"].get(r)
        return f"{r} {v:g} kWh ({100 * v / total:.0f}%" + (f", {ratio:g}x its pre-agent level" if ratio is not None else "") + ")"

    lines.append("By room: " + ", ".join(room_part(r, v) for r, v in sorted(n["rooms_kwh"].items(), key=lambda x: -x[1]))
                 + (" (pre-agent level: same weather, comparable days)." if n["rooms_vs_own_baseline"] else "."))
    comfort = {r: sum(h for m, h in modes.items() if m in ("comfort", "active", "preheat", "override")) for r, modes in n["hours_per_day_by_mode"].items() if modes}
    if comfort:
        lines.append("Hours per day warm (comfort, pre-heat, in use, by hand): " + ", ".join(f"{r} {h:.1f}" for r, h in comfort.items()) + ".")
    if since and since["vs_baseline_pct"] is not None:
        lines.append(f"Since the room schedules started ({since['from']}): {since['vs_baseline_pct']:+g}% vs before, over {since['comparable_days']} comparable days.")
    return "\n".join(lines)


def llm(messages: list[dict], timeout: int, max_tokens: int = 900) -> str:
    if not LITELLM_URL or not LITELLM_KEY:
        raise RuntimeError("no LiteLLM configured")
    body = {"model": MODEL, "messages": messages, "temperature": 0.3, "max_tokens": max_tokens,
            # Gemma 4 thinks by default, which took minutes; the prompt spells things out.
            "chat_template_kwargs": {"enable_thinking": False}}
    resp = http_json("POST", f"{LITELLM_URL}/v1/chat/completions", {"Authorization": f"Bearer {LITELLM_KEY}"}, body, timeout)
    choice = resp["choices"][0]
    if choice.get("finish_reason") == "length":
        raise RuntimeError(f"model hit max_tokens ({max_tokens})")
    return choice["message"]["content"].strip()


def room_context() -> list[dict]:
    with state_lock:
        out = []
        for eid, room in ROOMS.items():
            rs = STATE["rooms"][eid]
            a, k, g = model_params(rs)
            out.append({"room": room["name"], "heater_watts": room["watts"], "comfort_c": rs["comfort"], "setback_c": rs["setback"],
                        "comfort_windows": room["schedule_text"], "activity_sensors": [r.get("entity") for r in room["activity"]],
                        "warmup_c_per_hour_full_power": round(a, 2), "heat_loss_fraction_per_hour": round(k, 3),
                        "other_heat_c_per_hour": round(g, 2), "now": {"mode": rs.get("mode"), "target": rs.get("target"), "reason": rs.get("reason")}})
        return out


REPORT_PROMPT = """You write the weekly heating summary for a homeowner with electric baseboard
heaters, read on a phone. The heating agent runs each room on a schedule (comfort
while used, setback otherwise, pre-heated so it is warm on time). You get the week's
numbers, the rooms (comfort/setback temperatures, comfort windows, a fitted model:
heat_loss_fraction_per_hour is how fast the room loses its warmth, higher = leakier),
and the changes the homeowner made by hand. rooms_vs_own_baseline is each room's
heating divided by what it used before the agent at the same weather (1.0 = same).

Write:
1. Two or three sentences on how the week went: kWh and cost, and the comparison with
   before the agent at the same weather. If the difference is within the stated
   normal scatter, say it is within noise. Do not invent numbers.
2. Up to three suggestions, each one line starting with "- ", the most valuable first,
   each with its estimated effect. Rule of thumb: every 1 C lower in a room saves about
   {per_degree:.0f}% of that room's heating at this week's temperatures; a room's share of
   the total is in rooms_kwh. Good suggestions: a room far above its own pre-agent
   level or much leakier than the others (check windows, doors, drafts, the
   thermostat's spot), a comfort temperature that could drop 0.5-1 C, a comfort window
   that is longer than the room is used (hand changes at the same time of day are a
   hint), a lower setback. Do not suggest what is already configured. No suggestion if
   nothing stands out.
Plain text, no markdown headings, under 120 words."""


def weekly_report(send: bool = True) -> str:
    today = now_local().date()
    n = period_numbers(today - timedelta(days=7), today)
    with state_lock:
        started = STATE["v2_started"]
        cutoff = (now_local() - timedelta(days=7)).isoformat(timespec="minutes")
        changes = [c for c in STATE["manual_changes"] if c["t"] >= cutoff]
    since = None
    if started and date.fromisoformat(started) < today - timedelta(days=7):
        since = period_numbers(max(date.fromisoformat(started), today - timedelta(days=90)), today)
    text = numbers_text(n, since)
    indoor = sum(r["comfort_c"] for r in room_context()) / len(ROOMS)
    gap = max(5.0, indoor - (n["avg_outdoor"] if n["avg_outdoor"] is not None else 0.0))
    try:
        summary = llm([{"role": "system", "content": REPORT_PROMPT.format(per_degree=100 / gap)},
                       {"role": "user", "content": json.dumps({"numbers": {k: v for k, v in n.items() if k != "per_day"},
                                                               "since_start": {k: v for k, v in (since or {}).items() if k != "per_day"},
                                                               "rooms": room_context(), "changes_by_hand": changes}, default=str)}],
                      LLM_TIMEOUT)
        text = f"{text}\n\n{summary}"
    except Exception as e:
        log(f"report summary from the LLM failed: {e}")
    with state_lock:
        STATE["last_report"], STATE["last_report_at"] = text, now_local().isoformat(timespec="minutes")
        save_state()
    if send:
        short = f"{n['heat_kwh']:g} kWh for heating" + (f" (${n['heat_cost']:,.2f})" if n["heat_cost"] is not None else "")
        if n["vs_baseline_pct"] is not None:
            short += f", {n['vs_baseline_pct']:+g}% vs. before the agent at the same weather"
        notify(short + ". Details in Home Assistant.", title="Heating: last week")
        ha_notice(f"{NOTIFY_TAG}-weekly", "Heating: last week", text)
    return text


def housekeeping() -> None:
    now = now_local()
    week = f"{now.isocalendar().year}-W{now.isocalendar().week:02d}"
    with state_lock:
        due = now.weekday() == REPORT_WEEKDAY and now.hour >= REPORT_HOUR and STATE["last_weekly"] != week
        if due:
            STATE["last_weekly"] = week
        cut = (now.date() - timedelta(days=400)).isoformat()
        STATE["weather_days"] = {k: v for k, v in STATE["weather_days"].items() if k >= cut}
        mcut = (now.date() - timedelta(days=100)).isoformat()
        STATE["mode_days"] = {k: v for k, v in STATE["mode_days"].items() if k >= mcut}
    if due and not RUNTIME["report_running"]:
        threading.Thread(target=run_report, daemon=True).start()
    if now.minute < CONTROL_INTERVAL_SECONDS / 60 and now.hour == 9:
        check_automations()


def run_report() -> None:
    RUNTIME["report_running"] = True
    try:
        weekly_report()
    except Exception:
        traceback.print_exc()
    finally:
        RUNTIME["report_running"] = False


def check_automations() -> None:
    """The old HA schedule automations turn heat on and off at fixed times; switched
    back on, they would fight the room schedules."""
    try:
        states = ha_states()
    except Exception:
        return
    for eid, s in states.items():
        name = (s["attributes"].get("friendly_name") or "").lower()
        if not eid.startswith("automation.") or s["state"] != "on" or "heat" not in name:
            continue
        with state_lock:
            if now_ts() - STATE["automation_warned"].get(eid, 0) < 7 * 86400:
                continue
            STATE["automation_warned"][eid] = now_ts()
        notify(f"'{s['attributes'].get('friendly_name')}' is enabled. It turns heat on/off at fixed times and will fight the "
               "heating agent's room schedules. Disable it, or change the room schedules instead.", title="Heating: old automation on")


# ---------------------------------------------------------------- background loop


def controller() -> None:
    while True:
        started = time.time()
        try:
            if not RUNTIME["started"]:
                startup()
            tick()
            housekeeping()
        except Exception:
            traceback.print_exc()
        time.sleep(max(5.0, CONTROL_INTERVAL_SECONDS - (time.time() - started)))


# ---------------------------------------------------------------- A2A server


def agent_card() -> dict:
    return {
        "protocolVersion": "0.3.0",
        "name": "heating-agent",
        "description": "Runs the baseboard heating room by room in Home Assistant: comfort while a room is used, setback otherwise, "
                       "pre-heated on time, with presence, activity and the weather. Reports weekly savings.",
        "url": AGENT_URL,
        "preferredTransport": "JSONRPC",
        "version": "2.0.0",
        "capabilities": {"streaming": False, "pushNotifications": False},
        "defaultInputModes": ["text/plain"],
        "defaultOutputModes": ["text/plain"],
        "skills": [
            {"id": "status", "name": "Status", "description": "What every room is doing now and why.", "tags": ["heating"], "examples": ["status"]},
            {"id": "savings", "name": "Savings", "description": "Heating kWh and cost vs. before the agent, weather-adjusted.", "tags": ["heating", "energy"], "examples": ["savings", "savings 30", "report"]},
            {"id": "away", "name": "Away / home", "description": "Set the house to away (optionally for some hours), home, or back to presence.", "tags": ["heating"], "examples": ["away 48", "home", "auto"]},
            {"id": "boost", "name": "Boost / resume", "description": "Comfort now for a room, or back to its schedule.", "tags": ["heating"], "examples": ["boost office 2", "resume all"]},
            {"id": "ask", "name": "Ask", "description": "Questions about the heating, answered from the current status.", "tags": ["heating"], "examples": ["Which room uses the most power?"]},
        ],
    }


def find_room(word: str) -> str | None:
    word = word.lower()
    for eid, room in ROOMS.items():
        if eid == word or room["name"].lower().startswith(word) or slug(room["name"]).startswith(word):
            return eid
    return None


def handle_text(text: str) -> str:
    words = text.strip().split()
    cmd = words[0].lower() if words else "status"
    args = words[1:]
    now = now_ts()
    if cmd in ("status", "now"):
        return status_text()
    if cmd == "report":
        with state_lock:
            report = STATE["last_report"]
        return (report or "No weekly report yet; 'savings' shows the numbers so far.") + "\n\n" + status_text()
    if cmd in ("savings", "usage"):
        days = min(max(int(args[0]), 1), 365) if args and args[0].isdigit() else 7
        today = now_local().date()
        return numbers_text(period_numbers(today - timedelta(days=days), today))
    if cmd in ("away", "home", "auto"):
        with state_lock:
            if cmd == "auto":
                STATE["presence_manual"] = None
                msg = "Following presence again."
            else:
                hours = float(args[0]) if args and re.fullmatch(r"\d+(\.\d+)?", args[0]) else (24.0 if cmd == "home" else None)
                until = now + hours * 3600 if hours else None
                STATE["presence_manual"] = {"mode": cmd, "until": until}
                msg = f"House set to {cmd}" + (f" until {when(until)}" if until else " until you send 'home' or 'auto'") + "."
                if cmd == "away" and until:
                    msg += " Rooms that are normally warm then are pre-heated for your return."
            save_state()
        event("", msg)
        return msg
    if cmd in ("boost", "resume"):
        targets = list(ROOMS) if args and args[0].lower() == "all" else [find_room(args[0])] if args else []
        if not targets or None in targets:
            return f"Which room? One of: {', '.join(r['name'] for r in ROOMS.values())}" + (" or all." if cmd == "resume" else ".")
        with state_lock:
            for eid in targets:
                rs = STATE["rooms"][eid]
                if cmd == "boost":
                    hours = float(args[1]) if len(args) > 1 and re.fullmatch(r"\d+(\.\d+)?", args[1]) else MANUAL_HOLD_HOURS
                    rs["override"] = {"temp": rs["comfort"], "until": now + hours * 3600, "reason": "boost"}
                else:
                    rs["override"] = None
            save_state()
        names = ", ".join(ROOMS[e]["name"] for e in targets)
        event("", f"{cmd}: {names}")
        return (f"Boosting {names} to comfort." if cmd == "boost" else f"{names}: back to the schedule.") + " It takes effect within two minutes."
    with state_lock:
        report = STATE["last_report"]
        events = STATE["events"][-40:]
    try:
        return llm([{"role": "system", "content": "Answer questions about this home's heating from the status, rooms, recent events and weekly report. "
                                                  "Be brief. Commands the user can send: status, savings [days], away [hours], home, auto, boost <room> [hours], resume <room|all>."},
                    {"role": "user", "content": json.dumps({"status": status_text(), "rooms": room_context(), "recent_events": events,
                                                            "weekly_report": report, "question": text}, default=str)}],
                   CHAT_TIMEOUT, max_tokens=600)
    except Exception as e:
        log(f"chat answer failed: {e}")
        return f"(The model did not answer in time; here is the current status.)\n\n{status_text()}"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def send_json(self, code: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path in ("/.well-known/agent-card.json", "/.well-known/agent.json"):
            self.send_json(200, agent_card())
        elif self.path == "/healthz":
            self.send_json(200, {"ok": True})
        else:
            self.send_json(404, {"error": "not found"})

    def do_POST(self):
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        except ValueError:
            return self.send_json(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}})
        rid = req.get("id")
        if req.get("method") != "message/send":
            return self.send_json(200, {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": f"method {req.get('method')} not supported"}})
        msg = (req.get("params") or {}).get("message") or {}
        text = " ".join(p.get("text", "") for p in msg.get("parts", []) if p.get("kind", "text") == "text")
        try:
            answer = handle_text(text)
        except Exception as e:
            traceback.print_exc()
            answer = f"Error: {e}"
        result = {"kind": "message", "messageId": secrets.token_hex(8), "role": "agent", "parts": [{"kind": "text", "text": answer}]}
        if msg.get("contextId"):
            result["contextId"] = msg["contextId"]
        self.send_json(200, {"jsonrpc": "2.0", "id": rid, "result": result})


def main() -> None:
    if not ROOMS:
        sys.exit("ROOMS is empty: nothing to control")
    if not NOTIFY_SERVICES:
        log("NOTIFY_SERVICES is empty: notices only go to HA's notification bell")
    log(f"heating-agent v2 on :{PORT}; {'changing thermostats' if AUTO_APPLY and not DRY_RUN else 'observe only'}; rooms: {', '.join(ROOMS)}")
    threading.Thread(target=controller, daemon=True).start()
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
