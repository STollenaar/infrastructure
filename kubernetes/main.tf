module "jellyfin" {
  source     = "./jellyfin"
  depends_on = [helm_release.cloudnativepg]

  ssm_store = {
    kind = kubernetes_manifest.ssm_store["jellyfin"].manifest.kind
    name = kubernetes_manifest.ssm_store["jellyfin"].manifest.metadata.name
  }
  vault_backend = {
    kind = kubernetes_manifest.vault_backend.manifest.kind
    name = kubernetes_manifest.vault_backend.manifest.metadata.name
  }
}

module "games" {
  source = "./games"

  ssm_store = {
    kind = kubernetes_manifest.ssm_store["games"].manifest.kind
    name = kubernetes_manifest.ssm_store["games"].manifest.metadata.name
  }
  vault_backend = {
    kind = kubernetes_manifest.vault_backend.manifest.kind
    name = kubernetes_manifest.vault_backend.manifest.metadata.name
  }
  ecr_repositories = {
    diplomacy_repo            = data.terraform_remote_state.ecr.outputs.diplomacy_repo.repository_url
    factorio_archipelago_repo = data.terraform_remote_state.ecr.outputs.factorio_archipelago_repo.repository_url
  }
}

module "homeassistant" {
  source = "./homeassistant"
}

module "ollama" {
  source = "./ollama"

  ssm_store = {
    kind = kubernetes_manifest.ssm_store["ollama"].manifest.kind
    name = kubernetes_manifest.ssm_store["ollama"].manifest.metadata.name
  }
  vault_backend = {
    kind = kubernetes_manifest.vault_backend.manifest.kind
    name = kubernetes_manifest.vault_backend.manifest.metadata.name
  }
}

module "planespotter" {
  source = "./planespotter"

  rtlsdr_adsb_serial = local.rtlsdr_adsb_serial
  ssm_store = {
    kind = kubernetes_manifest.ssm_store["planespotter"].manifest.kind
    name = kubernetes_manifest.ssm_store["planespotter"].manifest.metadata.name
  }
  vault_backend = {
    kind = kubernetes_manifest.vault_backend.manifest.kind
    name = kubernetes_manifest.vault_backend.manifest.metadata.name
  }
}
