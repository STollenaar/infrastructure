# Request/response audit log to the vault-0 container's stdout; Alloy ships it
# to Loki. Without an audit device there is no record of who used which token,
# including the break-glass root token in SSM /vault/root.
#
# Sensitive values are HMAC'd by default. Root-token use shows up as
# auth.display_name = "root" / auth.policies = ["root"], e.g. in Loki:
#   {namespace="vault", container="vault"} | json | auth_display_name="root"
resource "vault_audit" "stdout" {
  type        = "file"
  path        = "stdout"
  description = "Audit log to stdout, collected by Alloy into Loki"

  options = {
    file_path = "stdout"
    format    = "json"
  }
}
