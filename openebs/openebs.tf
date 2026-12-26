resource "kubernetes_namespace_v1" "openebs" {
  metadata {
    name = "openebs"
    labels = {
      "pod-security.kubernetes.io/audit"   = "privileged"
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/warn"    = "privileged"
    }
  }
}

resource "helm_release" "local_pv" {
  name      = "localpv"
  namespace = kubernetes_namespace_v1.openebs.id

  repository = "https://openebs.github.io/dynamic-localpv-provisioner"
  chart      = "localpv-provisioner"
  version    = "4.6.0"

  max_history = 5

  values = [templatefile("${path.module}/conf/openebs-values.yaml", {})]
}
