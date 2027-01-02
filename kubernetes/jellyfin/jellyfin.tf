locals {
  timezone = "America/StJohns"
}

resource "kubernetes_deployment_v1" "jellyfin" {
  metadata {
    name      = "jellyfin"
    namespace = kubernetes_namespace_v1.jellyfin.id
    labels = {
      "app" = "jellyfin"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app" = "jellyfin"
      }
    }

    template {
      metadata {
        labels = {
          "app" = "jellyfin"
        }
        annotations = {
          # encoding.xml is only copied in when the pod starts (seed-livetv init
          # container), so roll the pod whenever it changes.
          "checksum/encoding" = sha256(kubernetes_config_map_v1.jellyfin_encoding.data["encoding.xml"])
        }
      }

      spec {
        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "node-role.kubernetes.io/worker"
                  operator = "In"
                  values = [
                    "hard-worker"
                  ]
                }
              }
            }
          }
        }
        security_context {
          fs_group = 1000
        }
        # No runtime_class_name: that only selected the NVIDIA container runtime to
        # inject the CUDA/NVENC userspace. jellyfin-ffmpeg already bundles Intel's
        # media driver, so the stock runtime plus /dev/dri from the device plugin is
        # all QSV needs.
        init_container {
          name  = "seed-livetv"
          image = "busybox:1.38"
          # encoding.xml is copied unconditionally: transcode settings are owned by
          # this repo, so changes made in the Jellyfin UI are reverted on restart.
          command = ["sh", "-c", "[ -e /config/config/livetv.xml ] || cp /seed/livetv.xml /config/config/livetv.xml; [ -e /config/config/network.xml ] || cp /seed-network/network.xml /config/config/network.xml; cp /seed-encoding/encoding.xml /config/config/encoding.xml"]
          security_context {
            run_as_user  = 1000
            run_as_group = 1000
          }
          volume_mount {
            name       = "config"
            mount_path = "/config/config"
          }
          volume_mount {
            name       = "livetv"
            mount_path = "/seed"
          }
          volume_mount {
            name       = "encoding"
            mount_path = "/seed-encoding"
          }
          volume_mount {
            name       = "network"
            mount_path = "/seed-network"
          }
        }
        container {
          name = "epg"
          # iptv-org/epg publishes no version tags, only master. The digest pins the
          # build; Renovate updates it in the "terraform providers" PR.
          image = "ghcr.io/iptv-org/epg:master@sha256:eaa16dfd07f1cabcdd2b82f8f9fb469288213aff3e03b7601902061c0b37caee"
          port {
            name           = "epg"
            container_port = 3000
          }
          volume_mount {
            name       = "epg-channels"
            mount_path = "/epg/public/channels.xml"
            sub_path   = "channels.xml"
          }
          volume_mount {
            name       = "epg-site-ntv-ca"
            mount_path = "/epg/sites/ntv.ca/ntv.ca.config.js"
            sub_path   = "ntv.ca.config.js"
          }
          volume_mount {
            name       = "jellyfin-tuner-m3u"
            mount_path = "/epg/public/tuner.m3u"
            sub_path   = "tuner.m3u"
          }
        }
        container {
          image = "jellyfin/jellyfin:12.4"
          name  = "jellyfin"
          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.jellyfin_env.metadata.0.name
            }
          }

          # Under NVIDIA nothing was requested here - the runtime handed over the
          # whole card via NVIDIA_VISIBLE_DEVICES=all. The Intel plugin instead
          # treats the GPU as a countable resource and mounts /dev/dri only for pods
          # that ask, so without this QSV has no device to open. Counts against
          # sharedDevNum in openebs/intel-gpu.tf.
          resources {
            limits = {
              "gpu.intel.com/xe" = 1
            }
            requests = {
              "gpu.intel.com/xe" = 1
            }
          }

          port {
            name           = "web"
            container_port = 8096
          }
          port {
            name           = "local-discovery"
            container_port = 7359
          }
          port {
            name           = "dlna"
            container_port = 1900
          }
          volume_mount {
            name       = "cache"
            mount_path = "/config/cache"
          }
          volume_mount {
            name       = "config"
            mount_path = "/config/config"
          }
          volume_mount {
            name       = "data"
            mount_path = "/config/data"
          }
          volume_mount {
            name       = "log"
            mount_path = "/config/log"
          }
          volume_mount {
            name       = "movies"
            mount_path = "/data/movies"
          }
          volume_mount {
            name       = "tv"
            mount_path = "/data/tv"
          }
          volume_mount {
            name       = "anime-shows"
            mount_path = "/data/anime-shows"
          }
          # Transcode scratch. Deliberately not on the NFS PVCs (~114 MB/s, sharing a
          # 1GbE link with the source reads of the same transcode) and not on the node
          # SSD, which is at 59% of its rated endurance with only ~5 TB of writes left
          # - an hour of transcoding writes ~27 GB at the bitrates this server serves.
          volume_mount {
            name       = "transcodes"
            mount_path = "/transcodes"
          }
        }
        volume {
          name = "transcodes"
          # tmpfs: no flash wear, faster than the SSD, no NFS contention. Counts
          # against node memory (43Gi total, ~8Gi in use), and overrunning the limit
          # evicts only this pod. Segments are ~8 GB/h at the 20 Mbps cap, so a long
          # movie does NOT fit: the GPU encodes at ~15x realtime and would write the
          # whole film ahead. EnableThrottling in encoding.xml pauses ffmpeg once it
          # is ThrottleDelaySeconds ahead, and segment deletion trims what's behind.
          empty_dir {
            medium     = "Memory"
            size_limit = "16Gi"
          }
        }
        volume {
          name = "cache"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_cache.metadata.0.name
          }
        }
        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_config.metadata.0.name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_data_local.metadata.0.name
          }
        }
        volume {
          name = "log"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_log.metadata.0.name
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
        volume {
          name = "anime-shows"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.jellyfin_anime_shows.metadata.0.name
          }
        }
        volume {
          name = "encoding"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_encoding.metadata.0.name
            items {
              key  = "encoding.xml"
              path = "encoding.xml"
            }
          }
        }
        volume {
          name = "system"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_restore_db.metadata.0.name
            items {
              key  = "system.xml"
              path = "system.xml"
            }
          }
        }
        volume {
          name = "network"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_network.metadata.0.name
            items {
              key  = "network.xml"
              path = "network.xml"
            }
          }
        }
        volume {
          name = "livetv"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_livetv.metadata.0.name
            items {
              key  = "livetv.xml"
              path = "livetv.xml"
            }
          }
        }
        volume {
          name = "epg-channels"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_epg_channels.metadata.0.name
            items {
              key  = "channels.xml"
              path = "channels.xml"
            }
          }
        }
        volume {
          name = "epg-site-ntv-ca"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_epg_site_ntv.metadata.0.name
            items {
              key  = "ntv.ca.config.js"
              path = "ntv.ca.config.js"
            }
          }
        }
        volume {
          name = "jellyfin-tuner-m3u"
          config_map {
            name = kubernetes_config_map_v1.jellyfin_tuner_m3u.metadata.0.name
            items {
              key  = "tuner.m3u"
              path = "tuner.m3u"
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec.0.replicas]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_data" {
  metadata {
    name      = "jellyfin-data"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_data_local" {
  metadata {
    name      = "jellyfin-data-local"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "openebs-hostpath"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
  wait_until_bound = false
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_cache" {
  metadata {
    name      = "jellyfin-cache"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_config" {
  metadata {
    name      = "jellyfin-config"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_log" {
  metadata {
    name      = "jellyfin-log"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_movies" {
  metadata {
    name      = "jellyfin-data-movies"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "200Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_shows" {
  metadata {
    name      = "jellyfin-data-shows"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "800Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_anime_shows" {
  metadata {
    name      = "jellyfin-data-anime-shows"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "100Gi"
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "jellyfin_anime_movies" {
  metadata {
    name      = "jellyfin-data-anime-movies"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "100Gi"
      }
    }
  }
}

resource "kubernetes_service_v1" "jellyfin_web" {
  metadata {
    name      = "jellyfin-web"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      "app" = "jellyfin"
    }
    port {
      name        = "web"
      port        = 8096
      target_port = "web"
    }
  }
  depends_on = [
    kubernetes_deployment_v1.jellyfin
  ]
}

resource "kubernetes_service_v1" "jellyfin_discovery" {
  metadata {
    name      = "jellyfin-local-discovery"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      "app" = "jellyfin"
    }
    port {
      name        = "local-discovery"
      port        = 7359
      target_port = "local-discovery"
    }
    port {
      name        = "dlna"
      port        = 1900
      target_port = "dlna"
    }
  }
}

resource "kubernetes_manifest" "jellyfin_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "jellyfin"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "jellyfin.home.spicedelver.me"
      policies         = [var.home_only_policy]
      tls = {
        secret = "jellyfin-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "jellyfin"
        service = kubernetes_service_v1.jellyfin_web.metadata.0.name
        port    = 8096
      }]
      routes = [{
        path = "/"
        action = {
          pass = "jellyfin"
        }
      }]
    }
  }
}

resource "kubernetes_manifest" "jellyfin_public_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "jellyfin-public"
      namespace = kubernetes_namespace_v1.jellyfin.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "jellyfin.spicedelver.me"
      externalDNS = {
        enable = true
      }
      tls = {
        secret = "jellyfin-public-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "jellyfin"
        service = kubernetes_service_v1.jellyfin_web.metadata.0.name
        port    = 8096
      }]
      routes = [{
        path = "/"
        action = {
          pass = "jellyfin"
        }
      }]
    }
  }
}

resource "kubernetes_config_map_v1" "jellyfin_env" {
  metadata {
    name      = "jellyfin"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "PUID"      = 1000
    "PGID"      = 1000
    "LOG_LEVEL" = "debug"
    "TZ"        = local.timezone

    # The NVIDIA_* pair that used to live here only steered the NVIDIA container
    # runtime's library injection. Intel has no equivalent knob: the device plugin
    # mounts /dev/dri and jellyfin-ffmpeg finds it on its own.
    JELLYFIN_CACHE_DIR  = "/config/cache"
    JELLYFIN_CONFIG_DIR = "/config/config"
    JELLYFIN_DATA_DIR   = "/config/data"
    JELLYFIN_LOG_DIR    = "/config/log"
  }
}

resource "kubernetes_config_map_v1" "jellyfin_restore_db" {
  metadata {
    name      = "jellyfin-restore-db"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "system.xml" = file("${path.module}/conf/jellyfin_system.xml")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_network" {
  metadata {
    name      = "jellyfin-network"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "network.xml" = file("${path.module}/conf/jellyfin_network.xml")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_encoding" {
  metadata {
    name      = "jellyfin-encoding"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "encoding.xml" = file("${path.module}/conf/jellyfin_encoding.xml")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_livetv" {
  metadata {
    name      = "jellyfin-livetv"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "livetv.xml" = file("${path.module}/conf/jellyfin_livetv.xml")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_epg_channels" {
  metadata {
    name      = "jellyfin-epg-channels"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "channels.xml" = file("${path.module}/conf/jellyfin_epg_channels.xml")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_epg_site_ntv" {
  metadata {
    name      = "jellyfin-epg-site-ntv-ca"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "ntv.ca.config.js" = file("${path.module}/conf/ntv.ca.config.js")
  }
}

resource "kubernetes_config_map_v1" "jellyfin_tuner_m3u" {
  metadata {
    name      = "jellyfin-tuner-m3u"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  data = {
    "tuner.m3u" = file("${path.module}/conf/jellyfin_tuner.m3u")
  }
}


resource "kubernetes_persistent_volume_claim_v1" "downloads" {
  metadata {
    name      = "media-downloads"
    namespace = kubernetes_namespace_v1.jellyfin.id
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-csi-main"
    resources {
      requests = {
        storage = "800Gi"
      }
    }
  }
}
