output "files" {
  description = "The rendered files: nginx.conf; site.conf, the site; and site-bootstrap.conf, its port-80 servers alone, for certbot to validate through before the certificate exists"
  value = {
    "nginx.conf"          = local.nginx_conf
    "site.conf"           = local.site.tls
    "site-bootstrap.conf" = local.site.bootstrap
  }

  precondition {
    condition = var.site == "private" ? (
      var.hostnames.s3 == null && var.hostnames.gateway == null && var.root_redirect_url == null && length(var.s3_listen_addresses) == 0
    ) : var.auth == null
    error_message = "A private site serves the app name and, optionally, auth; the S3 and gateway names, the S3 addresses and the root redirect belong to a public site, and auth to a private one."
  }

  precondition {
    condition     = var.site == "private" || !var.s3_host_only || var.encoded_api_paths
    error_message = "s3_host_only needs encoded_api_paths: it finds /api/s3 requests by the path that passes on."
  }
}

output "cert_name" {
  description = "The certificate's name, the app's, under /etc/letsencrypt/live"
  value       = local.cert_name
}

output "cert_domains" {
  description = "The names the certificate covers"
  value       = local.cert_domains
}

output "nginx_lib" {
  description = "Path of nginx.sh, the shell functions that install the files and check the certificate, for a role that installs the site in its own deploy"
  value       = "${path.module}/nginx.sh"
}

output "deploy_id" {
  description = "Changes whenever the site is installed on deploy.host; null without deploy"
  value       = one(null_resource.deploy[*].id)
}
