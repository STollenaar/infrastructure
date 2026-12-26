resource "kubernetes_deployment_v1" "decluttarr" {
  metadata {
    name      = "decluttarr"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      app = "decluttarr"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "decluttarr"
      }
    }

    template {
      metadata {
        labels = {
          app = "decluttarr"
        }
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.decluttarr_config.data["config.yaml"])
        }
      }

      spec {
        container {
          name  = "decluttarr"
          image = "ghcr.io/manimatter/decluttarr:v2.2.0"

          env {
            name  = "TZ"
            value = local.timezone
          }
          env {
            name  = "PUID"
            value = "1000"
          }
          env {
            name  = "PGID"
            value = "1000"
          }

          env_from {
            secret_ref {
              name = kubernetes_manifest.decluttarr_secrets.manifest.spec.target.name
            }
          }

          volume_mount {
            name       = "config"
            mount_path = "/app/config/config.yaml"
            sub_path   = "config.yaml"
          }
          volume_mount {
            name       = "movies"
            mount_path = "/movies"
          }
          volume_mount {
            name       = "tv"
            mount_path = "/tv"
          }


          image_pull_policy = "Always"
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.decluttarr_config.metadata[0].name
          }
        }
        volume {
          name = "movies"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_movies.metadata.0.name
          }
        }
        volume {
          name = "tv"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_shows.metadata.0.name
          }
        }


        restart_policy = "Always"
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_config_map_v1" "decluttarr_config" {
  metadata {
    name      = "decluttarr-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }

  data = {
    "config.yaml" = <<-EOT
      general:
        log_level: INFO
        test_run: false
        # 2 min, not 10: 'remove_bad_files' only inspects torrents while they are in a
        # downloading state, so a ~1GB fake that finishes inside one cycle is never seen.
        timer: 2
        ignored_download_clients:
          - emulerr
        protected_tag: "Don't Kill"

      job_defaults:
        max_strikes: 3
        min_days_between_searches: 7
        max_concurrent_searches: 3

      jobs:
        # Marks non-media/sample/unavailable files as "do not download" in qBittorrent,
        # then blocklists + removes the torrent when nothing wanted is left. Removal and
        # blocklisting are not configurable: RemoveBadFiles sets blocklist = True itself.
        #
        # Note it only inspects files with priority > 0, and qBittorrent's
        # Session\ExcludedFileNames (see conf/qbittorrent.conf) already parks .exe/.lnk
        # and friends at priority 0 on add. So for those fakes this job now finds nothing
        # left to stop, and the remove + blocklist happens via remove_failed_imports
        # below ("No files found are eligible for import"). Same outcome, different job.
        remove_bad_files:
          keep_archives: false
        remove_failed_downloads:
        # Blocklists + removes completed downloads the *arrs refuse to import.
        # Patterns are fnmatch (case-sensitive, exact unless wildcards are used).
        # Deliberately excluded (need manual action, not removal): "Unknown Series/Movie",
        # "Unable to parse file", "matched to series by ID", "Not enough free space", TBA titles.
        remove_failed_imports:
          message_patterns:
            # Not an upgrade over what's already on disk
            - "Not a Custom Format upgrade for existing*"
            - "Not an upgrade for existing*"
            - "Not a quality revision upgrade for existing*"
            - "*file already imported at*"
            # Malicious / fake releases
            - "*Found potentially dangerous file with extension*"
            - "*Found executable file with extension*"
            - "Invalid video file*"
            - "No files found are eligible for import*"
            - "No audio tracks detected*"
            - "Sample"
            - "Unable to determine if file is a sample*"
            # Season packs missing episodes (everything importable is already imported)
            - "One or more episodes expected in this release were not imported or missing from the release*"
        remove_metadata_missing:
        remove_missing_files:
        remove_orphans:
        # Owned by the blocklist-pruner CronJob instead (blocklist_pruner.tf), which
        # can do "stalled 3 days, blocked 18 days" - decluttarr can express neither
        # half, and a stall block created here would be indistinguishable from a
        # bad-format one, so it could never be expired safely. Leave this off.
        remove_stalled: false
        remove_unmonitored:
        search_unmet_cutoff:
        search_missing:

      instances:
        sonarr:
          - base_url: "http://${kubernetes_service_v1.sonarr.metadata.0.name}:8989"
            api_key: !ENV SONARR_KEY
        radarr:
          - base_url: "http://${kubernetes_service_v1.radarr.metadata.0.name}:7878"
            api_key: !ENV RADARR_KEY

      download_clients:
        qbittorrent:
          - base_url: "http://${kubernetes_service_v1.qbittorrent.metadata.0.name}:8080"
            username: !ENV QBITTORRENT_USERNAME
            password: !ENV QBITTORRENT_PASSWORD
    EOT
  }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "jellyfin").
resource "kubernetes_manifest" "decluttarr_secrets" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "decluttarr-secrets"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "decluttarr-secrets"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            QBITTORRENT_PASSWORD = "{{ .QBITTORRENT_PASSWORD }}"
            QBITTORRENT_USERNAME = "admin"
            RADARR_KEY           = "{{ .RADARR_KEY }}"
            SONARR_KEY           = "{{ .SONARR_KEY }}"
          }
        }
      }
      data = [
        {
          secretKey = "RADARR_KEY"
          remoteRef = {
            key = "/jellyfin/radarr/api_key"
          }
        },
        {
          secretKey = "SONARR_KEY"
          remoteRef = {
            key = "/jellyfin/sonarr/api_key"
          }
        },
        {
          secretKey = "QBITTORRENT_PASSWORD"
          remoteRef = {
            key = "/jellyfin/qbittorrent/password"
          }
        }
      ]
    }
  }
}
