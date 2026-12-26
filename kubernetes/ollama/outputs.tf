output "ollama" {
  value = {
    namespace = kubernetes_namespace_v1.ollama
    service   = kubernetes_service_v1.ollama
  }
}
