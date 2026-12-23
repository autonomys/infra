locals {
  staging_dir = module.host.staging_dir
  staged_dir  = "${local.staging_dir}/auto-drive"
  # production's path, beside its project name
  deploy_dir = "/home/${var.deployer.ssh_user}/deploy/auto-drive"

  # every .yml in compose/ is uploaded and installed, and only those count
  # towards the trigger; COMPOSE_FILE picks the ones in use
  compose_dir = "${path.module}/compose"
  compose_files = concat(
    ["docker-compose.yml"],
    var.cap_local_logs ? ["docker-compose.log-cap.yml"] : [],
    length(local.worker_secret_keys) > 0 ? ["docker-compose.workers-env.yml"] : [],
  )

  # the services each profile starts, as the compose file assigns them
  profile_services = {
    base              = ["hasura"]
    frontend          = ["backend-worker", "backend-publish-worker", "backend-api"]
    "frontend-api"    = ["backend-api"]
    "frontend-worker" = ["backend-worker", "backend-publish-worker"]
    download          = ["backend-download-worker", "backend-download-api"]
    "download-api"    = ["backend-download-api"]
    "download-worker" = ["backend-download-worker"]
  }
  services = distinct(flatten([for p in var.profiles : local.profile_services[p]]))
  service_ports = {
    "hasura"                  = var.ports.hasura
    "backend-api"             = var.ports.backend_api
    "backend-worker"          = var.ports.backend_worker
    "backend-publish-worker"  = var.ports.backend_publish_worker
    "backend-download-api"    = var.ports.backend_download_api
    "backend-download-worker" = var.ports.backend_download_worker
  }
  ports = { for s in local.services : s => local.service_ports[s] }
  # the API the site's /api and file routes reach
  api_service = var.ingress.site == "public" ? "backend-download-api" : "backend-api"

  # Compose reads this from the deploy directory, both to fill in the compose
  # file and, through env_file, as the backend services' environment, as on
  # production's hosts. `docker compose` run there by hand sees what the deploy
  # does.
  module_env = {
    COMPOSE_PROJECT_NAME          = var.compose_project
    COMPOSE_FILE                  = join(":", local.compose_files)
    COMPOSE_PROFILES              = join(",", var.profiles)
    BACKEND_IMAGE                 = var.images.backend
    HASURA_IMAGE                  = var.images.hasura
    HASURA_ASSET_DIRS             = var.hasura.apply_sql_migrations ? "apps/hasura/metadata apps/hasura/migrations" : "apps/hasura/metadata"
    DATABASE_ID                   = var.database_id
    PUBLISH_ADDRESS               = var.publish_address
    LOKI_URL                      = var.loki_url
    HASURA_GRAPHQL_PORT           = var.ports.hasura
    BACKEND_API_PORT              = var.ports.backend_api
    BACKEND_WORKER_PORT           = var.ports.backend_worker
    BACKEND_PUBLISH_WORKER_PORT   = var.ports.backend_publish_worker
    BACKEND_DOWNLOAD_API_PORT     = var.ports.backend_download_api
    BACKEND_DOWNLOAD_WORKER_PORT  = var.ports.backend_download_worker
    HASURA_GRAPHQL_ENABLE_CONSOLE = tostring(var.hasura.enable_console)
    HASURA_GRAPHQL_CORS_DOMAIN    = var.hasura.cors_domain
    HASURA_GRAPHQL_JWT_SECRET     = jsonencode({ type = "RS256", key = var.hasura.jwt_public_key })
    HASURA_GRAPHQL_ADMIN_SECRET   = var.hasura_admin_secret
    DATABASE_URL                  = var.database_url
    RABBITMQ_URL                  = var.rabbitmq_url
    RPC_ENDPOINT                  = var.endpoints.rpc
    OBJECT_MAPPING_ARCHIVER_URL   = var.endpoints.object_mapping_archiver
    FILES_GATEWAY_URL             = var.endpoints.files_gateway
    AUTH_SERVICE_URL              = var.endpoints.auth_service
    EVM_CHAIN_ENDPOINT            = var.endpoints.evm_chain
    AUTH_SERVICE_API_KEY          = var.secrets.auth_service_api_key
    FILES_GATEWAY_TOKEN           = var.secrets.files_gateway_token
  }
  env_values = merge(var.settings, var.secrets.extra, local.module_env)
  # single-quoted, so Compose takes every value literally
  env_file = join("", [for k in sort(keys(local.env_values)) : "${k}='${local.env_values[k]}'\n"])

  # A second env_file for the worker services alone, quoted like the .env. A
  # host without worker secrets uploads a blank one, which the deploy discards.
  worker_secret_keys = nonsensitive(keys(var.worker_secrets))
  workers_env_file   = length(local.worker_secret_keys) == 0 ? "\n" : join("", [for k in local.worker_secret_keys : "${k}='${var.worker_secrets[k]}'\n"])

  # read by `docker run --env-file`, which takes values as written, unquoted
  migrate_env = "DATABASE_URL=${coalesce(var.migration_database_url, var.database_url)}\n"
}

# Renders the site only; deploy.sh installs it, after the services it reaches
module "nginx" {
  source = "../auto-drive-nginx"

  site              = var.ingress.site
  hostnames         = var.ingress.hostnames
  auth              = var.ingress.auth
  root_redirect_url = var.ingress.root_redirect_url
  real_ip_from      = var.ingress.real_ip_from
  upstream = {
    address = var.publish_address
    # A service the profiles leave out has no port. 1 rather than 0 lets the
    # deploy's precondition say which profiles are missing, where the nginx
    # module would refuse the port without saying why.
    api_port    = max(lookup(local.ports, local.api_service, 0), 1)
    hasura_port = max(lookup(local.ports, "hasura", 0), 1)
  }
}

module "host" {
  source = "../host-bootstrap"

  deployer = var.deployer
  host     = var.host
  # to everyone, or to ingress.allow_from alone
  public_tcp_ports = length(var.ingress.allow_from) == 0 ? [80, 443] : []
  peer_rules = concat(var.peer_rules, [
    for rule in setproduct([80, 443], var.ingress.allow_from) : { port = rule[0], protocol = "tcp", from = rule[1] }
  ])
}

module "mesh" {
  source = "../wireguard-mesh"
  count  = var.mesh == null ? 0 : 1

  deployer     = var.deployer
  bootstrap_id = module.host.bootstrap_id
  host_ipv4    = var.host.ipv4
  mesh         = var.mesh
}

# Holds wait_for, so that the migrations and the deploy, which depend on this,
# run after whatever produced those IDs
resource "terraform_data" "wait_for" {
  input = var.wait_for
}

resource "null_resource" "migrate" {
  count = var.run_migrations ? 1 : 0

  # hashes only: the database credentials never reach the state
  triggers = {
    bootstrap_id     = module.host.bootstrap_id
    ipv4             = var.host.ipv4
    ssh_user         = var.deployer.ssh_user
    backend_image    = var.images.backend
    database_id      = var.database_id
    migrate_env_hash = nonsensitive(sha256(local.migrate_env))
    migrate_hash     = filemd5("${path.module}/migrate.sh")
  }

  connection {
    host           = var.host.ipv4
    user           = var.deployer.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.deployer.ssh_agent_identity
    timeout        = "300s"
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 0700 ${local.staged_dir}"]
  }

  provisioner "file" {
    source      = "${path.module}/migrate.sh"
    destination = "${local.staging_dir}/auto-drive-migrate.sh"
  }

  provisioner "file" {
    content     = local.migrate_env
    destination = "${local.staged_dir}/migrate.env"
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      sudo DEPLOY_USER=${var.deployer.ssh_user} \
        DEPLOY_DIR=${local.deploy_dir} \
        MIGRATE_ENV=${local.staged_dir}/migrate.env \
        BACKEND_IMAGE=${var.images.backend} \
        bash ${local.staging_dir}/auto-drive-migrate.sh
      EOT
    ]
  }

  depends_on = [module.mesh, terraform_data.wait_for]
}

resource "null_resource" "deploy" {
  # hashes only: the credentials themselves never reach the state
  triggers = {
    bootstrap_id    = module.host.bootstrap_id
    ipv4            = var.host.ipv4
    ssh_user        = var.deployer.ssh_user
    migrate_id      = join("", null_resource.migrate[*].id)
    compose_hash    = sha1(join("", [for f in sort(fileset(local.compose_dir, "*.yml")) : "${f}:${filesha1("${local.compose_dir}/${f}")}\n"]))
    env_hash        = nonsensitive(sha256(local.env_file))
    workers_env     = nonsensitive(sha256(sensitive(local.workers_env_file)))
    nginx_conf_hash = md5(module.nginx.files["nginx.conf"])
    site_hash       = md5(join("", [module.nginx.files["site-bootstrap.conf"], module.nginx.files["site.conf"]]))
    cert            = join(" ", concat(module.nginx.cert_domains, [var.ingress.letsencrypt.email, tostring(var.ingress.letsencrypt.staging)]))
    deploy_hash     = filemd5("${path.module}/deploy.sh")
    nginx_lib_hash  = filemd5(module.nginx.nginx_lib)
    port_guard_hash = filemd5("${var.deployer.path_to_scripts}/compose-port-guard.py")
  }

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.ports))) == length(local.ports)
      error_message = "Two running services would publish the same host port; set ports so each is distinct."
    }

    precondition {
      condition     = contains(local.services, local.api_service) && contains(local.services, "hasura")
      error_message = "The site routes /hasura and /api: a public one needs the base and download (or download-api) profiles, a private one base and frontend (or frontend-api)."
    }

    precondition {
      condition     = alltrue([for f in local.compose_files : fileexists("${local.compose_dir}/${f}")])
      error_message = "COMPOSE_FILE names a file that is not in the module's compose/ directory."
    }

    precondition {
      condition     = nonsensitive(alltrue([for v in values(local.env_values) : !strcontains(tostring(v), "'")]))
      error_message = "A value for the .env contains a single quote, which its quoting can't hold."
    }

    precondition {
      condition = (
        length(setintersection(keys(var.settings), keys(local.module_env))) == 0
        && length(setintersection(nonsensitive(keys(var.secrets.extra)), concat(keys(var.settings), keys(local.module_env)))) == 0
      )
      error_message = "settings or secrets.extra repeat a key the module sets itself, or each other."
    }

    precondition {
      condition = length(setintersection(
        local.worker_secret_keys,
        concat(keys(var.settings), nonsensitive(keys(var.secrets.extra)), keys(local.module_env)),
      )) == 0
      error_message = "worker_secrets repeat a key the .env sets."
    }

    precondition {
      condition     = length(local.worker_secret_keys) == 0 || length(setintersection(local.services, ["backend-worker", "backend-publish-worker"])) > 0
      error_message = "worker_secrets is set, but the profiles run no worker service to read it."
    }
  }

  connection {
    host           = var.host.ipv4
    user           = var.deployer.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.deployer.ssh_agent_identity
    timeout        = "300s"
  }

  # Only the deploy user can read it, since provisioners can't set a file's
  # mode; deploy.sh empties it however it ends. The .env and workers.env, which
  # hold the credentials, go last, so an upload that fails early leaves none
  # behind.
  provisioner "remote-exec" {
    inline = ["install -d -m 0700 ${local.staged_dir}"]
  }

  provisioner "file" {
    source      = "${path.module}/deploy.sh"
    destination = "${local.staging_dir}/auto-drive-deploy.sh"
  }

  provisioner "file" {
    source      = module.nginx.nginx_lib
    destination = "${local.staging_dir}/auto-drive-nginx.sh"
  }

  provisioner "file" {
    source      = "${var.deployer.path_to_scripts}/compose-port-guard.py"
    destination = "${local.staging_dir}/compose-port-guard.py"
  }

  # the trailing slash uploads the directory's contents
  provisioner "file" {
    source      = "${local.compose_dir}/"
    destination = local.staged_dir
  }

  provisioner "file" {
    content     = module.nginx.files["nginx.conf"]
    destination = "${local.staged_dir}/nginx.conf"
  }

  provisioner "file" {
    content     = module.nginx.files["site-bootstrap.conf"]
    destination = "${local.staged_dir}/site-bootstrap.conf"
  }

  provisioner "file" {
    content     = module.nginx.files["site.conf"]
    destination = "${local.staged_dir}/site.conf"
  }

  provisioner "file" {
    content     = local.workers_env_file
    destination = "${local.staged_dir}/workers.env"
  }

  provisioner "file" {
    content     = local.env_file
    destination = "${local.staged_dir}/.env"
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      sudo DEPLOY_USER=${var.deployer.ssh_user} \
        DEPLOY_DIR=${local.deploy_dir} \
        STAGED_DIR=${local.staged_dir} \
        PRIVATE_ADDRESSES='${var.mesh == null ? "" : var.mesh.address}' \
        PORT_GUARD=${local.staging_dir}/compose-port-guard.py \
        NGINX_LIB=${local.staging_dir}/auto-drive-nginx.sh \
        CERT_NAME=${module.nginx.cert_name} \
        CERT_DOMAINS='${join(" ", module.nginx.cert_domains)}' \
        LE_EMAIL='${var.ingress.letsencrypt.email}' \
        LE_STAGING=${var.ingress.letsencrypt.staging} \
        bash ${local.staging_dir}/auto-drive-deploy.sh
      EOT
    ]
  }

  depends_on = [module.mesh, terraform_data.wait_for, null_resource.migrate]
}
