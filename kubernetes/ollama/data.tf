data "aws_ssm_parameter" "heating_agent_ha_token" {
  name = "/homeassistant/heating_agent_token"
}

data "aws_ssm_parameter" "heating_agent_api_key" {
  name = "/ollama/heating_agent_api_key"
}

data "aws_ssm_parameter" "postgres_password" {
  name = "/ollama/postgres/password"
}

data "aws_ssm_parameter" "admin_password" {
  name = "/ollama/admin_password"
}
