# media-to-text: a web page that turns audio and video files into text, on
# https://media-text.home.spicedelver.me. It transcribes (language detected or set
# by hand), estimates the dialect, translates the result, and exports TXT / SRT / VTT.
#
#   - transcription: whisper-large-v3 through LiteLLM (see llama-swap.tf).
#   - translation:   gemma4-26b through LiteLLM.
#   - dialect:       small classifiers on the CPU, downloaded to the PVC on first use
#     (conf/media-to-text/dialect.py). No model llama-swap can run does this well.
#
# The code is conf/media-to-text/. Like media-qc, it runs on a plain python image and
# installs what it needs on start. There is no login: the devices in
# media_to_text_devices_policy get in and see every file on it, all others get a 403.
#
# Secret, created by hand before applying:
#   /ollama/media_to_text_api_key   LiteLLM virtual key with access to the two models

locals {
  media_to_text_port  = 8080
  media_to_text_files = ["media-to-text.py", "dialect.py", "index.html"]
}

resource "kubernetes_deployment_v1" "media_to_text" {
  metadata {
    name      = "media-to-text"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "media-to-text"
    }
  }

  spec {
    replicas = 1

    # One worker, and the jobs are files on one volume.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "media-to-text"
      }
    }

    template {
      metadata {
        labels = {
          app = "media-to-text"
        }
        annotations = {
          "checksum/code" = sha256(jsonencode(kubernetes_config_map_v1.media_to_text_code.data))
        }
      }

      spec {
        # It opens files from anywhere with ffmpeg; it has no use for the API server.
        automount_service_account_token = false

        container {
          name    = "media-to-text"
          image   = "python:3.15-alpine"
          command = ["/bin/sh", "-ec"]
          args = [
            "apk add --no-cache ffmpeg >/dev/null && pip install --no-cache-dir --root-user-action=ignore -q 'numpy==2.6.0' && exec python3 -u /opt/media-to-text/media-to-text.py"
          ]

          port {
            container_port = local.media_to_text_port
          }

          env {
            name  = "TZ"
            value = "America/St_Johns"
          }
          env {
            name  = "LITELLM_URL"
            value = "http://${kubernetes_service_v1.litellm.metadata.0.name}.${kubernetes_namespace_v1.ollama.id}.svc.cluster.local:4000"
          }
          env {
            name  = "ASR_MODEL"
            value = "whisper-large-v3"
          }
          env {
            name  = "TRANSLATE_MODEL"
            value = "gemma4-26b"
          }
          env {
            name  = "MAX_UPLOAD_GB"
            value = "10"
          }
          # For the dialect classifier. Without it numpy starts a thread per core of
          # the node, whatever the pod is allowed to use.
          env {
            name  = "OPENBLAS_NUM_THREADS"
            value = "4"
          }
          env_from {
            secret_ref {
              name = kubernetes_manifest.media_to_text.manifest.spec.target.name
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.media_to_text_port
            }
            period_seconds = 10
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "2Gi"
            }
          }

          volume_mount {
            name       = "code"
            mount_path = "/opt/media-to-text"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }

        volume {
          name = "code"
          config_map {
            name = kubernetes_config_map_v1.media_to_text_code.metadata.0.name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.media_to_text_data.metadata.0.name
          }
        }
      }
    }
  }
}

resource "kubernetes_config_map_v1" "media_to_text_code" {
  metadata {
    name      = "media-to-text-code"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  data = { for f in local.media_to_text_files : f => file("${path.module}/conf/media-to-text/${f}") }
}

# Synced from SSM by External Secrets (ssm_broker.tf, group "ollama"). The parameter
# is also listed in aws/iam/ssm_broker.tf, which decides what that group may read.
resource "kubernetes_manifest" "media_to_text" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "media-to-text"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = var.ssm_store.kind
        name = var.ssm_store.name
      }
      target = {
        name           = "media-to-text"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            LITELLM_KEY = "{{ .LITELLM_KEY }}"
          }
        }
      }
      data = [
        {
          secretKey = "LITELLM_KEY"
          remoteRef = {
            key = "/ollama/media_to_text_api_key"
          }
        }
      ]
    }
  }
}

# Transcripts with their audio (~50 MB per hour, until the file is deleted on the
# page), uploads while they are being read, and the dialect classifiers (~360 MB per
# language used). On the NAS because an uploaded video can be several GB.
resource "kubernetes_persistent_volume_claim_v1" "media_to_text_data" {
  metadata {
    name      = "media-to-text-data"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  spec {
    storage_class_name = "nfs-csi-main"
    access_modes       = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "50Gi"
      }
    }
  }
}

resource "kubernetes_service_v1" "media_to_text" {
  metadata {
    name      = "media-to-text"
    namespace = kubernetes_namespace_v1.ollama.id
  }
  spec {
    type = "ClusterIP"
    selector = {
      app = "media-to-text"
    }
    port {
      port        = local.media_to_text_port
      target_port = local.media_to_text_port
    }
  }
}

# Only these devices may open the page; everyone else, also at home, gets a 403.
resource "kubernetes_manifest" "media_to_text_devices_policy" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "Policy"
    metadata = {
      name      = "media-to-text-devices"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      accessControl = {
        allow = [
          "192.168.1.223", # workstation; needs a fixed IP in the router
          # The laptop, over Tailscale. The gateway is the subnet router and hides who
          # is behind it, so this lets in every device on the tailnet, not just that one.
          "192.168.5.1",
        ]
      }
    }
  }
}

resource "kubernetes_manifest" "media_to_text_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "media-to-text"
      namespace = kubernetes_namespace_v1.ollama.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "media-text.home.spicedelver.me"
      # Instead of home_only_policy: this one is narrower.
      policies = [{
        name = kubernetes_manifest.media_to_text_devices_policy.manifest.metadata.name
      }]
      tls = {
        secret = "media-to-text-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "media-to-text"
        service = kubernetes_service_v1.media_to_text.metadata.0.name
        port    = local.media_to_text_port
        # The page uploads in 16 MiB pieces, so this does not limit the file size.
        "client-max-body-size" = "20m"
      }]
      routes = [{
        path = "/"
        action = {
          pass = "media-to-text"
        }
      }]
    }
  }
}
