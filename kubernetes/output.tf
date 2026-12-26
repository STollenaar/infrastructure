output "vault_namespace" {
  value = kubernetes_namespace_v1.vault
}

output "ollama" {
  value = module.ollama.ollama
}

output "github_arc" {
  value = {
    namespace   = kubernetes_namespace_v1.github_actions_runner
    secret_name = kubernetes_manifest.controller_manager.manifest.spec.target.name
    version     = local.github_arc_version
  }
}

output "discordbots" {
  value = {
    namespace   = kubernetes_namespace_v1.discordbots
    secret_name = kubernetes_manifest.discordbots_external_secret.manifest.spec.target.name
  }
}

output "pennymoon" {
  value = {
    namespace   = kubernetes_namespace_v1.pennymoon
    secret_name = kubernetes_manifest.pennymoon_external_secret.manifest.spec.target.name
  }
}