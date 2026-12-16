locals {
  staging_dir = "/home/${var.ssh_user}/deploy/0xautonomys"
  secrets_dir = "${local.staging_dir}/secrets"

  # fetched from Infisical by manage.sh, and gitignored
  secret_files    = ["agent.env", "auto-respawn-wallet.json", "google-oauth-client.json"]
  secrets_present = alltrue([for f in local.secret_files : fileexists("${path.module}/${f}")])
}

resource "null_resource" "deploy" {
  # re-run when the script or a secret changes, or the box is replaced; only
  # the secrets' hashes reach the state
  triggers = {
    instance_id  = aws_instance.zeroxautonomys.id
    deploy_hash  = filesha256("${path.module}/deploy.sh")
    secrets_hash = local.secrets_present ? sha256(join("", [for f in local.secret_files : "${f}:${filesha256("${path.module}/${f}")}\n"])) : "missing"
  }

  lifecycle {
    precondition {
      condition     = local.secrets_present
      error_message = "The box's secrets are not in this directory. Fetch them with: ./resources/terraform/manage.sh 0xautonomys fetch-secrets"
    }
  }

  connection {
    host           = aws_eip.this.public_ip
    user           = var.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.ssh_agent_identity
    host_key       = var.host_key
    timeout        = "120s"

    # Terraform leaves each remote-exec script world writable before running it,
    # by default in /tmp, where the agent could rewrite it and get root.
    script_path = "/home/${var.ssh_user}/terraform_%RAND%.sh"
  }

  # A replaced box needs cloud-init to have created the agent user first. The
  # live box wasn't built by this cloud-init, so its status is not a failure.
  # Uploads go to directories of the deploy user's own, not a fixed name in
  # /tmp, which the agent could claim first and rewrite before the sudo run.
  provisioner "remote-exec" {
    inline = [
      "cloud-init status --wait >/dev/null || true",
      "install -d -m 0700 ${local.staging_dir} ${local.secrets_dir}",
    ]
  }

  provisioner "file" {
    source      = "${path.module}/deploy.sh"
    destination = "${local.staging_dir}/deploy.sh"
  }

  # The secrets go last, so an upload that fails early leaves none behind, and
  # deploy.sh removes them however it ends.
  provisioner "file" {
    source      = "${path.module}/agent.env"
    destination = "${local.secrets_dir}/agent.env"
  }

  provisioner "file" {
    source      = "${path.module}/auto-respawn-wallet.json"
    destination = "${local.secrets_dir}/auto-respawn-wallet.json"
  }

  provisioner "file" {
    source      = "${path.module}/google-oauth-client.json"
    destination = "${local.secrets_dir}/google-oauth-client.json"
  }

  provisioner "remote-exec" {
    inline = ["sudo SECRETS_DIR=${local.secrets_dir} bash ${local.staging_dir}/deploy.sh"]
  }
}
