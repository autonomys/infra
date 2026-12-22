variable "site" {
  description = "Which backend's site: public, the download side, or private, the upload side"
  type        = string

  validation {
    condition     = contains(["public", "private"], var.site)
    error_message = "site must be public or private."
  }
}

variable "hostnames" {
  description = "Names the site serves: the app's, and on a public site the S3 name, which serves S3 at its root, and the gateway alias, served on port 80 alone"
  type = object({
    app     = string
    s3      = optional(string)
    gateway = optional(string)
  })

  validation {
    condition = alltrue([
      for h in compact([var.hostnames.app, var.hostnames.s3, var.hostnames.gateway]) :
      can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", h))
    ])
    error_message = "hostnames must be lowercase DNS names."
  }
}

variable "auth" {
  description = "On a private site, an auth service reached at the upstream address, to serve under its own name. public_onboarding = false refuses auth's onboarding route, which then answers only on the auth port itself."
  type = object({
    hostname          = string
    port              = number
    public_onboarding = optional(bool, true)
  })
  default = null

  validation {
    condition = var.auth == null || try(
      can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.auth.hostname))
      && var.auth.port >= 1 && var.auth.port <= 65535 && floor(var.auth.port) == var.auth.port,
      false
    )
    error_message = "auth.hostname must be a lowercase DNS name, and auth.port from 1 to 65535."
  }
}

variable "root_redirect_url" {
  description = "Where / redirects on a public site, with the request's path and query appended; null answers 404"
  type        = string
  default     = null

  validation {
    condition     = var.root_redirect_url == null || can(regex("^https://([a-z0-9-]+\\.)+[a-z]{2,}(/[A-Za-z0-9._~/-]*)?$", var.root_redirect_url))
    error_message = "root_redirect_url must be null or an https URL."
  }
}

variable "upstream" {
  description = "Address the services are published on, the port of the API the site's /api and file routes reach, and Hasura's"
  type = object({
    address     = string
    api_port    = number
    hasura_port = number
  })

  validation {
    condition = can(cidrhost("${var.upstream.address}/32", 0)) && alltrue([
      for p in [var.upstream.api_port, var.upstream.hasura_port] : p >= 1 && p <= 65535 && floor(p) == p
    ])
    error_message = "upstream.address must be an IPv4 address, and the ports from 1 to 65535."
  }
}

variable "real_ip_from" {
  description = "Cloudflare ranges whose CF-Connecting-IP header nginx trusts as the client's address; empty trusts none, as production does"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.real_ip_from : can(cidrhost(c, 0))])
    error_message = "real_ip_from must be IPv4 CIDRs."
  }
}

variable "encoded_api_paths" {
  description = "Whether /api passes the path on as the client encoded it. false passes nginx's decoded one, which splits a path parameter holding an encoded slash."
  type        = bool
  default     = true
}

variable "partner_cors" {
  description = "Whether /api lets browsers on other sites send X-Customer-Reference and, on a private site, PATCH, as partners' apps do"
  type        = bool
  default     = true
}

variable "s3_host_only" {
  description = "Whether a public site serves the S3 API only on the S3 name, answering 410 at /s3 and /api/s3 on the app's. Needs encoded_api_paths. false serves it on both."
  type        = bool
  default     = true
}

variable "s3_listen_addresses" {
  description = "Local addresses that only the S3 name's HTTPS server listens on, besides every address, as production's S3-only address is"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for a in var.s3_listen_addresses : can(cidrhost("${a}/32", 0))])
    error_message = "s3_listen_addresses must be IPv4 addresses."
  }
}

variable "deploy" {
  description = "The host to install the site on by itself, over SSH as ssh_user with passwordless sudo, with the paths to fetch through nginx afterwards and the files of an earlier configuration to retire; null only renders the files, for a role that installs them in its own deploy"
  type = object({
    host               = string
    ssh_user           = string
    ssh_agent_identity = string
    check_paths        = optional(list(string), ["/api/health", "/hasura/healthz"])
    retire             = optional(list(string), [])
  })
  default = null

  validation {
    condition = var.deploy == null || try(
      length(var.deploy.check_paths) > 0
      && alltrue([for p in var.deploy.check_paths : can(regex("^/[A-Za-z0-9._~/-]*$", p))])
      && alltrue([for p in var.deploy.retire : can(regex("^/etc/nginx/[A-Za-z0-9._/-]+$", p)) && !strcontains(p, "..")]),
      false
    )
    error_message = "deploy.check_paths must be plain absolute paths, at least one, and deploy.retire paths under /etc/nginx/."
  }
}
