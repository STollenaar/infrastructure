resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    annotations = {
      name                          = "monitoring"
      "iam.amazonaws.com/permitted" = ".*"
    }
    labels = {
      "networking/namespace"               = "monitoring"
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/audit"   = "privileged"
      "pod-security.kubernetes.io/warn"    = "privileged"
    }
    name = "monitoring"
  }
}


resource "null_resource" "prometheus_operator_crd_install" {
  triggers = {
    kubeconfig_filename = var.kubeconfig_file
  }
  provisioner "local-exec" {
    when    = destroy
    command = <<EOT
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} alertmanagerconfigs.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} alertmanagers.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} podmonitors.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} probes.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} prometheusagents.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} prometheuses.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} prometheusrules.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} scrapeconfigs.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} servicemonitors.monitoring.coreos.com
        kubectl delete crd --kubeconfig=${self.triggers.kubeconfig_filename} thanosrulers.monitoring.coreos.com
      EOT
  }
}

resource "helm_release" "prometheus_operator" {
  name = "prometheus-operator"
  depends_on = [
    null_resource.prometheus_operator_crd_install,
    # Grafana has no login, so its site must be closed to the internet first.
    kubernetes_manifest.grafana_virtualserver,
  ]

  chart       = "kube-prometheus-stack"
  repository  = "https://prometheus-community.github.io/helm-charts"
  version     = "97.3.1"
  namespace   = kubernetes_namespace_v1.monitoring.id
  timeout     = 300
  wait        = false
  max_history = 5

  values = [
    templatefile("${path.module}/conf/prometheus-operator-values.yaml",
    {})
  ]
}

# Replaces the Ingress the kube-prometheus-stack chart used to render
# (grafana.ingress). Grafana has no login (grafana.ini in the chart values), so
# home_only_policy is the only thing in front of it: keep it here. The service name is
# written out because the release depends on this resource, not the other way around.
resource "kubernetes_manifest" "grafana_virtualserver" {
  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "VirtualServer"
    metadata = {
      name      = "grafana"
      namespace = kubernetes_namespace_v1.monitoring.id
    }
    spec = {
      ingressClassName = "nginx"
      host             = "grafana.home.spicedelver.me"
      policies         = [local.home_only_policy]
      tls = {
        secret = "grafana-tls"
        "cert-manager" = {
          "cluster-issuer" = "letsencrypt-prod"
        }
        redirect = {
          enable = true
        }
      }
      upstreams = [{
        name    = "grafana"
        service = "prometheus-operator-grafana"
        port    = 80
      }]
      routes = [{
        path = "/"
        action = {
          pass = "grafana"
        }
      }]
    }
  }
}

# Disabled rather than deleted, so it is one line away from coming back if the Arc
# card gets rolled back to the GTX 980. It scrapes nvidia-smi, so it can only fail
# against an Intel GPU. The Intel replacement is helm_release.xpumd below.
#
# Still pointing at the old exporter and worth revisiting alongside it:
#   - kubernetes/conf/prometheus-operator-values.yaml  (nvidia-gpu-exporter scrape job)
#   - kubernetes/conf/grafana/nvidia-gpu-exporter.json (dashboard)
resource "helm_release" "nvidia_gpu_exporter" {
  count = 0

  name       = "nvidia-gpu-exporter"
  repository = "https://utkuozdemir.org/helm-charts"
  chart      = "nvidia-gpu-exporter"
  version    = "1.0.2" # Update to the latest version if needed
  namespace  = kubernetes_namespace_v1.monitoring.id

  max_history = 5

  values = [<<EOF
image:
    tag: 1.4.1
    repository: 405934267152.dkr.ecr.ca-central-1.amazonaws.com/nvidia-exporter
imagePullSecrets:
- name: ${kubernetes_manifest.monitoring_external_secret.manifest.spec.target.name}
nodeSelector:
  nvidia.com/gpu.present: "true"
volumes: []
volumeMounts: []    
EOF
  ]
}

resource "kubernetes_manifest" "monitoring_external_secret" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ecr-auth"
      namespace = kubernetes_namespace_v1.monitoring.id
    }
    spec = {
      secretStoreRef = {
        name = kubernetes_manifest.vault_backend.manifest.metadata.name
        kind = kubernetes_manifest.vault_backend.manifest.kind
      }
      target = {
        name = "regcred"
        template = {
          type          = "kubernetes.io/dockerconfigjson"
          mergePolicy   = "Replace"
          engineVersion = "v2"
        }
      }
      data = [
        {
          secretKey = ".dockerconfigjson"
          remoteRef = {
            key      = "ecr-auth"
            property = ".dockerconfigjson"
          }
        }
      ]
    }
  }
}

resource "kubernetes_config_map_v1" "nvidia_gpu_exporter_dashboard" {
  metadata {
    name      = "nvidia-gpu-exporter-dashboard"
    namespace = kubernetes_namespace_v1.monitoring.id
    labels = {
      grafana_dashboard = "1"
    }
  }
  data = {
    "nvidia-gpu-exporter.json" = file("${path.module}/conf/grafana/nvidia-gpu-exporter.json")
  }
}

# Intel GPU metrics for the Arc card on the gpu-worker. This is the XPUM 2.x daemon
# (Go, OpenTelemetry-based), not the old intel/xpumanager image on DockerHub: that
# one stopped at v1.2.27, predates Battlemage, and its xpum_* REST exporter was
# retired in 2.0. Metrics come out as OTel hardware conventions (hw_gpu_info,
# hw_power_watts, ...) - see conf/grafana/intel-gpu.json.
resource "helm_release" "xpumd" {
  name       = "xpumd"
  namespace  = kubernetes_namespace_v1.monitoring.id
  repository = "oci://ghcr.io/intel/xpumanager/charts"
  chart      = "xpumd"
  version    = "2.4.0"

  max_history = 5

  values = [yamlencode({
    image = {
      # No tag: it defaults to the chart's appVersion (v2.4.0 for chart 2.4.0).
      # The chart's built-in config is written for that daemon version, so a
      # pinned tag goes stale on the next chart bump and the daemon rejects the
      # config (chart 2.4.0 + image v2.3.0 crash-looped on unknown keys).
      pullPolicy = "IfNotPresent"
    }
    # Request gpu.intel.com/monitoring from the device plugin (enableMonitoring in
    # openebs/intel-gpu.tf). The chart default is DRA, which this cluster doesn't run.
    gpuAccess = "plugin"
    nodeSelector = {
      "intel.com/gpu.present" = "true"
    }
    prometheus = {
      monitor = true
      # Must match the Prometheus CR's serviceMonitorSelector.
      release = helm_release.prometheus_operator.name
    }
    config = {
      service = {
        pipelines = {
          # The chart defines the prometheus exporter but leaves it out of the
          # metrics pipeline, so without this /metrics serves nothing.
          metrics = {
            receivers  = ["intel_xpu"]
            processors = ["intel_xpu_status"]
            exporters  = ["intel_xpu_info", "prometheus"]
          }
        }
      }
    }
  })]
}

resource "kubernetes_config_map_v1" "intel_gpu_dashboard" {
  metadata {
    name      = "intel-gpu-dashboard"
    namespace = kubernetes_namespace_v1.monitoring.id
    labels = {
      grafana_dashboard = "1"
    }
  }
  data = {
    "intel-gpu.json" = file("${path.module}/conf/grafana/intel-gpu.json")
  }
}

resource "helm_release" "loki" {
  name      = "loki"
  namespace = kubernetes_namespace_v1.monitoring.id

  repository = "https://grafana.github.io/helm-charts"
  chart      = "loki"
  version    = "7.8.0"

  max_history = 5

  values = [templatefile("${path.module}/conf/loki-values.yaml", {})]
}

# Ships container logs from every node into Loki. Without this Loki stays empty.
resource "helm_release" "alloy" {
  name      = "alloy"
  namespace = kubernetes_namespace_v1.monitoring.id

  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  version    = "1.17.0"

  depends_on = [helm_release.loki]

  max_history = 5

  values = [templatefile("${path.module}/conf/alloy-values.yaml", {})]
}
