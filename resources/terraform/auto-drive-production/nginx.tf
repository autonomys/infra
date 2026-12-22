# nginx on the two backends, from the templates staging's backends use.
# auto-drive's own workflow deploys the services behind it; only nginx is
# installed from here. The certificates were issued on the hosts, and certbot
# there renews them.

locals {
  # where production's services are published, as auto-drive's compose file and
  # .env set them
  backend_upstream = {
    address     = "127.0.0.1"
    api_port    = 3000
    hasura_port = 6565
  }

  # The configuration that was installed by hand. Temporary: once the first apply
  # has moved it aside, remove this and the module's deploy.retire.
  hand_installed_nginx = ["/etc/nginx/backend.conf", "/etc/nginx/hasura.conf"]

  # Temporary: off, as in the hand-installed configuration, until each is turned
  # on in an apply of its own. Staging has them all. s3_host_only needs
  # encoded_api_paths. Once one is on here, remove the input from the module, so
  # staging and production can no longer differ by it.
  encoded_api_paths = false
  partner_cors      = false
  s3_host_only      = false
}

module "nginx_private" {
  source = "../../../modules/auto-drive-nginx"

  site      = "private"
  hostnames = { app = "mainnet.auto-drive.autonomys.xyz" }
  upstream  = local.backend_upstream

  encoded_api_paths = local.encoded_api_paths
  partner_cors      = local.partner_cors

  deploy = {
    host               = module.auto_drive.ec2_backend_public_ips_by_name["auto-drive-mainnet-private"]
    ssh_user           = "ubuntu"
    ssh_agent_identity = var.ssh_agent_identity
    retire             = local.hand_installed_nginx
  }
}

module "nginx_public" {
  source = "../../../modules/auto-drive-nginx"

  site = "public"
  hostnames = {
    app     = "public.auto-drive.autonomys.xyz"
    s3      = "s3.auto-drive.autonomys.xyz"
    gateway = "gateway.autonomys.xyz"
  }
  root_redirect_url = "https://explorer.ai3.storage"
  upstream          = local.backend_upstream
  encoded_api_paths = local.encoded_api_paths
  partner_cors      = local.partner_cors
  s3_host_only      = local.s3_host_only

  # the address behind the S3 name's own EIP, which serves nothing else
  s3_listen_addresses = [module.auto_drive.ec2_backend_secondary_eips["auto-drive-mainnet-public"].private_ip]

  deploy = {
    host               = module.auto_drive.ec2_backend_public_ips_by_name["auto-drive-mainnet-public"]
    ssh_user           = "ubuntu"
    ssh_agent_identity = var.ssh_agent_identity
    retire             = local.hand_installed_nginx
  }

  # one host at a time, so a change that fails on the first never reaches this one
  depends_on = [module.nginx_private]
}
