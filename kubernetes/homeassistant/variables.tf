# Policy that keeps a site off the internet (../ingress.tf); goes on every .home host.
variable "home_only_policy" {
  type = object({
    name      = string
    namespace = string
  })
}
