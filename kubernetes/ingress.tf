# F5 NGINX Ingress Controller. Routing lives in VirtualServer / TransportServer /
# Policy resources next to each service, not in Ingress objects.
#
# This release replaces the community ingress-nginx chart that previously held the
# same release name. Swapping it needs an ordered bootstrap, because Helm installs
# a chart's crds/ directory on install but never on upgrade, and because
# kubernetes_manifest resolves a CRD against the live API at *plan* time:
#
#   tofu destroy -target=helm_release.nginx_ingress   # uninstall ingress-nginx, free the IP
#   tofu apply   -target=helm_release.nginx_ingress   # fresh install: NIC + its CRDs
#   tofu apply                                        # VirtualServers and everything else
#
# Letting Terraform upgrade this release in place instead would swap the chart
# without ever installing the CRDs, and every VirtualServer would fail to plan.
resource "helm_release" "nginx_ingress" {
  depends_on = [
    helm_release.cert_manager,
    # controller.externalDNSGroupVersion needs this CRD; NIC exits at start without it.
    kubernetes_manifest.external_dns_dnsendpoint_crd,
  ]
  name      = "nginx-ingress"
  namespace = "default"

  chart       = "nginx-ingress"
  repository  = "https://helm.nginx.com/stable"
  version     = "2.9.2"
  max_history = 5

  values = [templatefile("${path.module}/conf/nginx-ingress-values.yaml", {
    # Raw UDP passthrough for the Space Engineers dedicated server game port.
    # The listener is declared here; games/spaceengineers.tf binds a
    # TransportServer to it by name.
    spaceengineers_game_port = 27016
  })]
}

# Keeps the .home sites off the internet. Their names resolve to private addresses,
# but that alone does not protect them: the router forwards 443 to this same nginx for
# the public sites, and nginx picks the site by the name in the request, so anyone
# sending a .home name to the public IP got in. Everyone not listed here gets a 403.
#
# Every VirtualServer with a .home host must list this policy. It works because nginx
# sees the real client address (externalTrafficPolicy Local in
# conf/nginx-ingress-values.yaml); behind a proxy or with Cluster it would not.
resource "kubernetes_manifest" "home_only_policy" {
  depends_on = [helm_release.nginx_ingress]

  manifest = {
    apiVersion = "k8s.nginx.org/v1"
    kind       = "Policy"
    metadata = {
      name      = "home-only"
      namespace = "default"
    }
    spec = {
      accessControl = {
        allow = [
          "192.168.1.0/24", # home network
          "192.168.5.0/24", # servers; also Tailscale, which arrives as the gateway (.1)
          "10.244.0.0/16",  # pods, e.g. the Discord bots calling llm.home
        ]
      }
    }
  }
}

locals {
  home_only_policy = {
    name      = kubernetes_manifest.home_only_policy.manifest.metadata.name
    namespace = kubernetes_manifest.home_only_policy.manifest.metadata.namespace
  }
}
