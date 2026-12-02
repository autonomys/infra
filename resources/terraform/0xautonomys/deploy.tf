locals {
  staging_dir = "/home/${var.ssh_user}/deploy/0xautonomys"
}

resource "null_resource" "deploy" {
  # re-run when the script changes or the box is replaced
  triggers = {
    instance_id = aws_instance.zeroxautonomys.id
    deploy_hash = filesha256("${path.module}/deploy.sh")
  }

  connection {
    host           = aws_eip.this.public_ip
    user           = var.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.ssh_agent_identity
    timeout        = "120s"
  }

  # A replaced box needs cloud-init to have created the agent user first. The
  # live box wasn't built by this cloud-init, so its status is not a failure.
  # The upload goes to a directory of the deploy user's own, not a fixed name
  # in /tmp, which the agent could claim first and rewrite before the sudo run.
  provisioner "remote-exec" {
    inline = [
      "cloud-init status --wait >/dev/null || true",
      "install -d -m 0700 ${local.staging_dir}",
    ]
  }

  provisioner "file" {
    source      = "${path.module}/deploy.sh"
    destination = "${local.staging_dir}/deploy.sh"
  }

  provisioner "remote-exec" {
    inline = ["sudo bash ${local.staging_dir}/deploy.sh"]
  }
}
