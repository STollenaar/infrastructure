# heating-agent: runs the baseboard heating in Home Assistant room by room. Each room
# is at its comfort temperature during its comfort windows (heating_agent_rooms) and
# at its setback otherwise, and is pre-heated so it is warm when a window starts (the
# lead time is learned per room from its own warm-up / cool-down). Activity sensors
# keep a room warm while it is in use; presence sets the house to away; a cold snap
# raises the setbacks. Changing a thermostat by hand is never undone on the spot:
# during comfort hours it becomes that room's comfort temperature, outside them it is
# kept for MANUAL_HOLD_HOURS. sensor.heating_agent_<room> in HA shows what each room
# is doing and why; the phone only gets alerts, replies to hand changes, and a weekly
# report of kWh / cost against the pre-agent baseline at the same weather.
#
# LiteLLM registers it as an A2A agent (`agents:` in conf/litellm/config.yaml), so it
# can be reached through llm.home.spicedelver.me at /a2a/heating-agent.
#
# The script is conf/heating-agent/heating-agent.py. Like media-qc, it runs on a plain
# python image and installs its one dependency on start.
#
# Secrets, created by hand before applying:
#   /homeassistant/heating_agent_token  HA long-lived access token (HA profile ->
#                                       Security -> Long-lived access tokens)
#   /ollama/heating_agent_api_key       LiteLLM virtual key with access to MODEL

locals {
  heating_agent_port = 8080

  # Rated wattage of the baseboard heaters behind each thermostat. The thermostats
  # only report heating demand (% of time on), so these turn demand into kWh. They
  # are placeholders: read the real values off the heater labels. The report's
  # median_kwh_per_hour_without_heating vs the meter shows if they are far off.
  heating_agent_heater_watts = {
    "climate.stelpro_maestrostat"   = 1000 # Living Room
    "climate.stelpro_maestrostat_2" = 1250 # Kitchen
    "climate.stelpro_st218"         = 1000 # Bedroom
    "climate.stelpro_st218_2"       = 1000 # Office
  }

  # Per thermostat: comfort / setback (C) and the comfort windows, when the room is
  # used. A window belongs to the day it starts on; one that ends before it starts
  # runs past midnight. Day keys: daily, weekdays, weekend, mon..sun, or ranges like
  # sun-thu. The room is pre-heated so it is at comfort when a window starts.
  # activity: sensors that keep (or bring) the room to comfort while active, plus
  # 30 min; "above" compares a numeric state. idle_minutes: a window only stays warm
  # while an activity sensor was active within that many minutes.
  #
  # comfort is the starting value: a change by hand during comfort hours replaces it
  # (kept in the agent's state), and changing the number here resets that room to it.
  # The windows come from the old HA schedule automations and the plugs' daily pattern
  # (espresso 7-12 on weekdays, TV mostly 16-18, the office workstation 8-21).
  heating_agent_rooms = {
    "climate.stelpro_maestrostat" = { # Living Room
      comfort = 20
      setback = 17
      schedule = {
        weekdays = ["07:00-22:30"]
        weekend  = ["08:30-23:00"]
      }
      # The TV plug idles at ~10 W.
      activity = [{ entity = "sensor.living_room_tv_plug_power", above = 20 }]
    }
    "climate.stelpro_maestrostat_2" = { # Kitchen, open to the living room
      comfort = 20
      setback = 17
      schedule = {
        weekdays = ["07:00-22:30"]
        weekend  = ["08:30-23:00"]
      }
    }
    "climate.stelpro_st218" = { # Bedroom, nights only
      comfort = 17
      setback = 14
      schedule = {
        "sun-thu" = ["22:00-07:30"]
        "fri-sat" = ["22:30-09:30"]
      }
    }
    "climate.stelpro_st218_2" = { # Office
      comfort = 18
      setback = 15
      schedule = {
        weekdays = ["08:00-21:30"]
        weekend  = ["11:00-21:30"]
      }
      # The homelab plug reads ~225 W on its own and ~450-540 W with the
      # workstation on. Without the workstation for 2 h the office sets back.
      activity     = [{ entity = "sensor.office_homelab_plug_power", above = 420 }]
      idle_minutes = 120
    }
  }

  # Heating kWh/day before the agent (Nov 1 - Dec 2 2026, old on/off automations) by
  # weather: intercept + per_hdd * HDD + per_hdd_wind * HDD * wind_kmh / 25, with HDD
  # the heating degree-days below 18 C. Fitted on 32 days, R^2 0.68, scatter 3.6
  # kWh/day. rooms: each thermostat's share of it then. The weekly report compares
  # the house and each room against it.
  heating_agent_baseline = {
    label        = "Nov 1 - Dec 2 2026"
    intercept    = -3.81
    per_hdd      = 1.425
    per_hdd_wind = 0.534
    hdd_base     = 18
    sd           = 3.6
    rooms = {
      "climate.stelpro_maestrostat"   = 0.42  # Living Room
      "climate.stelpro_maestrostat_2" = 0.002 # Kitchen (heated by the living room)
      "climate.stelpro_st218"         = 0.351 # Bedroom
      "climate.stelpro_st218_2"       = 0.227 # Office
    }
  }
}

resource "kubernetes_deployment_v1" "heating_agent" {
  metadata {
    name      = "heating-agent"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "heating-agent"
    }
  }

  spec {
    replicas = 1

    # Room state and the learned room models live in one state file.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "heating-agent"
      }
    }

    template {
      metadata {
        labels = {
          app = "heating-agent"
        }
        annotations = {
          "checksum/script" = sha256(file("${path.module}/conf/heating-agent/heating-agent.py"))
        }
      }

      spec {
        container {
          name    = "heating-agent"
          image   = "python:3.15-alpine"
          command = ["/bin/sh", "-ec"]
          # tzdata: alpine has no zoneinfo database.
          args = [
            "pip install --no-cache-dir --root-user-action=ignore -q 'websockets==15.0.1' 'tzdata==2025.2' && exec python3 -u /opt/heating-agent/heating-agent.py"
          ]

          port {
            container_port = local.heating_agent_port
          }

          env {
            name  = "TZ"
            value = "America/St_Johns"
          }
          env {
            name  = "HA_URL"
            value = "http://homeassistant.homeassistant.svc.cluster.local:8123"
          }
          env {
            name  = "LITELLM_URL"
            value = "http://${kubernetes_service_v1.litellm.metadata.0.name}.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:4000"
          }
          # Writes the weekly summary and answers questions over A2A. It does not
          # control anything.
          env {
            name  = "MODEL"
            value = "gemma4-26b"
          }
          # What goes in the agent card, i.e. where LiteLLM sends A2A requests.
          env {
            name  = "AGENT_URL"
            value = "http://heating-agent.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:${local.heating_agent_port}/"
          }
          env {
            name  = "ROOMS"
            value = jsonencode(local.heating_agent_rooms)
          }
          env {
            name  = "HEATER_WATTS"
            value = jsonencode(local.heating_agent_heater_watts)
          }
          # The meter and its $/kWh are read from Home Assistant's Energy settings
          # (grid source) on every scan. METER_ENTITY / ENERGY_PRICE env vars would
          # override them; leave them unset to follow what is configured there.
          env {
            name  = "WEATHER_ENTITY"
            value = "weather.forecast_home"
          }
          # Companion app phone of person.stephen: alerts, replies to hand changes,
          # the weekly report.
          env {
            name  = "NOTIFY_SERVICES"
            value = "mobile_app_vocmobile"
          }
          # No routine notifications overnight. Alerts and replies to hand changes
          # still go out.
          env {
            name  = "QUIET_HOURS"
            value = "22-7"
          }
          # Away when all of these are away for 30 min. person.stephen stays unknown
          # until the companion app reports location (or the Wi-Fi connection
          # sensor); until then the schedules run as if someone is home, and the A2A
          # `away [hours]` command sets away by hand.
          env {
            name  = "PRESENCE_ENTITIES"
            value = "person.stephen"
          }
          # Rooms go to min(their setback, this) while away.
          env {
            name  = "AWAY_SETBACK_C"
            value = "15"
          }
          # Limits for the temperatures in heating_agent_rooms. Values set by hand are
          # used as they are.
          env {
            name  = "MIN_SETPOINT"
            value = "10"
          }
          env {
            name  = "MAX_SETPOINT"
            value = "23"
          }
          # A forecast low at or below this within COLD_LOOKAHEAD_HOURS is a cold snap:
          # setbacks are raised to COLD_MIN_SETPOINT (never above a room's comfort).
          env {
            name  = "COLD_THRESHOLD_C"
            value = "-12"
          }
          env {
            name  = "COLD_LOOKAHEAD_HOURS"
            value = "8"
          }
          env {
            name  = "COLD_MIN_SETPOINT"
            value = "16"
          }
          # "false": observe only. The plan still shows in sensor.heating_agent_*,
          # but no thermostat is changed.
          env {
            name  = "AUTO_APPLY"
            value = "true"
          }
          # A setpoint raised by hand outside comfort hours is kept this long (or
          # until the room's next comfort window).
          env {
            name  = "MANUAL_HOLD_HOURS"
            value = "3"
          }
          env {
            name  = "BASELINE_MODEL"
            value = jsonencode(local.heating_agent_baseline)
          }
          env {
            name  = "STATE_FILE"
            value = "/data/state.json"
          }
          env_from {
            secret_ref {
              name = kubernetes_manifest.heating_agent.manifest.spec.target.name
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.heating_agent_port
            }
            period_seconds = 10
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "64Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }

          volume_mount {
            name       = "script"
            mount_path = "/opt/heating-agent"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }

        volume {
          name = "script"
          config_map {
            name = kubernetes_config_map_v1.heating_agent_script.metadata.0.name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.heating_agent_data.metadata.0.name
          }
        }
      }
    }
  }
}

resource "kubernetes_config_map_v1" "heating_agent_script" {
  metadata {
    name      = "heating-agent-script"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  data = {
    "heating-agent.py" = file("${path.module}/conf/heating-agent/heating-agent.py")
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "ollama").
resource "kubernetes_manifest" "heating_agent" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "heating-agent"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "heating-agent"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            HA_TOKEN    = "{{ .HA_TOKEN }}"
            LITELLM_KEY = "{{ .LITELLM_KEY }}"
          }
        }
      }
      data = [
        {
          secretKey = "HA_TOKEN"
          remoteRef = {
            key = "/homeassistant/heating_agent_token"
          }
        },
        {
          secretKey = "LITELLM_KEY"
          remoteRef = {
            key = "/ollama/heating_agent_api_key"
          }
        }
      ]
    }
  }
}

# Room state (comfort / setback set by hand, holds), the learned room models and the
# daily weather log for the weekly report, so a restart keeps them.
resource "kubernetes_persistent_volume_claim_v1" "heating_agent_data" {
  metadata {
    name      = "heating-agent-data"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "100Mi"
      }
    }
  }
}

resource "kubernetes_service_v1" "heating_agent" {
  metadata {
    name      = "heating-agent"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      app = "heating-agent"
    }
    port {
      port        = local.heating_agent_port
      target_port = local.heating_agent_port
    }
  }
}
