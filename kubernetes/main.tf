module "jellyfin" {
  source     = "./jellyfin"
  depends_on = [helm_release.cloudnativepg]

  home_only_policy = local.home_only_policy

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

  home_only_policy = local.home_only_policy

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

  home_only_policy = local.home_only_policy
}

module "ollama" {
  source = "./ollama"

  home_only_policy = local.home_only_policy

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

  home_only_policy = local.home_only_policy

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
