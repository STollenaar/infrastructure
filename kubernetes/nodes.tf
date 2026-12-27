locals {
  worker_nodes = [for node in data.kubernetes_nodes.workers.nodes : node.status[0].addresses[index(node.status[0].addresses.*.type, "InternalIP")].address]
}

data "kubernetes_nodes" "workers" {
  metadata {
    labels = {
      "node-role.kubernetes.io/worker" = "worker"
    }
  }
}
