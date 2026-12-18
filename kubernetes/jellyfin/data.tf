data "aws_ssm_parameter" "surfshark_openvpn_user" {
  name = "/surfshark/openvpn/user"
}

data "aws_ssm_parameter" "surfshark_openvpn_password" {
  name = "/surfshark/openvpn/password"
}

data "aws_ssm_parameter" "surfshark_wireguard_public_key" {
  name = "/surfshark/wireguard/public_key"
}

data "aws_ssm_parameter" "surfshark_wireguard_private_key" {
  name = "/surfshark/wireguard/private_key"
}

data "aws_ssm_parameter" "backblaze_access_key" {
  name = "/backblaze/access_key_id"
}

data "aws_ssm_parameter" "backblaze_access_secret_key" {
  name = "/backblaze/access_secret_key"
}

data "aws_ssm_parameter" "media_qc_notify_webhook_url" {
  name = "/jellyfin/media_qc_notify_webhook_url"
}

data "aws_ssm_parameter" "media_qc_api_key" {
  name = "/ollama/media_qc_api_key"
}

data "aws_ssm_parameter" "radarr_api_key" {
  name = "/jellyfin/radarr/api_key"
}

data "aws_ssm_parameter" "sonarr_api_key" {
  name = "/jellyfin/sonarr/api_key"
}

data "aws_ssm_parameter" "qbittorrent_password" {
  name = "/jellyfin/qbittorrent/password"
}

data "aws_ssm_parameter" "postgres_password" {
  name = "/jellyfin/postgres/password"
}
