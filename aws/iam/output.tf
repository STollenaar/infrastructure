output "iam_users" {
  value = {
    vault_user   = aws_iam_user.vault_user
    route53_user = aws_iam_user.route53_user
  }
}

output "iam_roles" {
  value = {
    for k, r in {
      vault_ecr_role    = aws_iam_role.vault_ecr
      external_dns_role = aws_iam_role.extenral_dns_role
    } : k => { id = r.id, name = r.name, arn = r.arn }
  }
}

output "ssm_broker_roles" {
  value = { for k, r in aws_iam_role.ssm_broker : k => { name = r.name, arn = r.arn } }
}
