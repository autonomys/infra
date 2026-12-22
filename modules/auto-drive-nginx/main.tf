locals {
  cert_name    = var.hostnames.app
  cert_domains = compact([var.hostnames.app, var.hostnames.s3, try(var.auth.hostname, null)])

  nginx_conf = templatefile("${path.module}/nginx.conf.tftpl", {
    real_ip_from = var.real_ip_from
  })
  # bootstrap: port 80 only, for certbot to validate through before the
  # certificate exists
  site = { for stage, tls in { bootstrap = false, tls = true } : stage => templatefile("${path.module}/site-${var.site}.conf.tftpl", {
    tls                 = tls
    app_host            = var.hostnames.app
    s3_host             = var.hostnames.s3
    gateway_host        = var.hostnames.gateway
    cert_name           = local.cert_name
    root_redirect_url   = var.root_redirect_url
    upstream            = var.upstream.address
    api_port            = var.upstream.api_port
    hasura_port         = var.upstream.hasura_port
    auth_host           = try(var.auth.hostname, null)
    auth_port           = try(var.auth.port, 0)
    auth_onboarding     = try(var.auth.public_onboarding, true)
    s3_listen_addresses = var.s3_listen_addresses
    encoded_api_paths   = var.encoded_api_paths
    partner_cors        = var.partner_cors
    s3_host_only        = var.s3_host_only
  }) }

  upload_dir = var.deploy == null ? null : "/home/${var.deploy.ssh_user}/subspace/auto-drive-nginx"
}

resource "null_resource" "deploy" {
  count = var.deploy == null ? 0 : 1

  triggers = {
    host            = var.deploy.host
    ssh_user        = var.deploy.ssh_user
    nginx_conf_hash = md5(local.nginx_conf)
    site_hash       = md5(local.site.tls)
    cert            = join(" ", local.cert_domains)
    check_paths     = join(" ", var.deploy.check_paths)
    retire          = join(" ", var.deploy.retire)
    deploy_hash     = filemd5("${path.module}/deploy.sh")
    nginx_lib_hash  = filemd5("${path.module}/nginx.sh")
  }

  connection {
    host           = var.deploy.host
    user           = var.deploy.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.deploy.ssh_agent_identity
    timeout        = "300s"
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 0700 ${local.upload_dir}"]
  }

  provisioner "file" {
    source      = "${path.module}/nginx.sh"
    destination = "${local.upload_dir}/nginx.sh"
  }

  provisioner "file" {
    source      = "${path.module}/deploy.sh"
    destination = "${local.upload_dir}/deploy.sh"
  }

  provisioner "file" {
    content     = local.nginx_conf
    destination = "${local.upload_dir}/nginx.conf"
  }

  provisioner "file" {
    content     = local.site.tls
    destination = "${local.upload_dir}/site.conf"
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      sudo STAGED_DIR=${local.upload_dir} \
        NGINX_LIB=${local.upload_dir}/nginx.sh \
        CERT_NAME=${local.cert_name} \
        CERT_DOMAINS='${join(" ", local.cert_domains)}' \
        CHECK_PATHS='${join(" ", var.deploy.check_paths)}' \
        NGINX_RETIRE='${join(" ", var.deploy.retire)}' \
        bash ${local.upload_dir}/deploy.sh
      EOT
    ]
  }
}
