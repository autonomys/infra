resource "null_resource" "setup-bare-consensus-bootstrap-nodes" {
  count = var.bare-consensus-bootstrap-node-config == null ? 0 : length(var.bare-consensus-bootstrap-node-config.bootstrap-nodes)

  connection {
    host           = var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].ipv4
    user           = var.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.ssh_agent_identity
    timeout        = "300s"
  }

  # init node
  provisioner "remote-exec" {
    inline = [
      <<-EOT
      sudo apt update -y
      sudo mkdir -p /home/${var.ssh_user}/subspace/
      sudo chown -R ${var.ssh_user}:${var.ssh_user} /home/${var.ssh_user}/subspace/ && sudo chmod -R 750 /home/${var.ssh_user}/subspace/
      EOT
    ]
  }

  # copy install file
  provisioner "file" {
    source      = "${var.path_to_scripts}/installer.sh"
    destination = "/home/${var.ssh_user}/subspace/installer.sh"
  }

  # install docker and docker compose
  provisioner "remote-exec" {
    inline = [
      <<-EOT
      sudo bash /home/${var.ssh_user}/subspace/installer.sh
      EOT
    ]
  }

}

resource "null_resource" "start-bare-consensus-boostrap-nodes" {
  count      = var.bare-consensus-bootstrap-node-config == null ? 0 : length(var.bare-consensus-bootstrap-node-config.bootstrap-nodes)
  depends_on = [null_resource.setup-bare-consensus-bootstrap-nodes]

  # trigger node re-deployment if anything changes in the node config
  triggers = var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index]

  connection {
    host           = var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].ipv4
    user           = var.ssh_user
    type           = "ssh"
    agent          = true
    agent_identity = var.ssh_agent_identity
    timeout        = "300s"
  }

  # copy config file
  provisioner "file" {
    source      = "./config.toml"
    destination = "/home/${var.ssh_user}/subspace/config.toml"
  }

  provisioner "file" {
    content     = var.ghcr_token
    destination = "/home/${var.ssh_user}/subspace/.ghcr_token"
  }

  # start docker containers
  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      trap 'sudo rm -f /home/${var.ssh_user}/subspace/config.toml /home/${var.ssh_user}/subspace/.ghcr_token; sudo docker logout ghcr.io >/dev/null 2>&1 || true' EXIT
      trap 'exit 1' HUP INT TERM

      # one-time private pull: the image is retagged under the public name the compose file uses
      if [ -s /home/${var.ssh_user}/subspace/.ghcr_token ]; then
        sudo docker login ghcr.io -u vedhavyas --password-stdin < /home/${var.ssh_user}/subspace/.ghcr_token
        sudo docker pull ${local.sec_node_image}
        sudo docker pull ${local.sec_bootstrap_image}
        sudo docker tag ${local.sec_node_image} ghcr.io/autonomys/node:${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].docker-tag}
        sudo docker tag ${local.sec_bootstrap_image} ghcr.io/autonomys/bootstrap-node:${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].docker-tag}
        sudo docker logout ghcr.io
      fi
      sudo rm -f /home/${var.ssh_user}/subspace/.ghcr_token

      # set hostname
      sudo hostnamectl set-hostname ${var.network_name}-bootstrap-node-${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].index}

      # create docker compose
      sudo docker run --rm --pull always -v /home/${var.ssh_user}/subspace:/data ghcr.io/autonomys/infra/node-utils:latest bootstrap \
            --network ${var.network_name} \
            --fqdn ${var.cloudflare_domain_fqdn} \
            --genesis-hash ${var.bare-consensus-bootstrap-node-config.genesis-hash} \
            --node-id ${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].index} \
            --docker-tag ${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].docker-tag} \
            --external-ip-v4 ${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].ipv4} \
            --sync-mode ${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].sync-mode} \
            --is-reserved ${var.bare-consensus-bootstrap-node-config.bootstrap-nodes[count.index].reserved-only}

      # start subspace node
      sudo docker compose -f /home/${var.ssh_user}/subspace/docker-compose.yml up -d --remove-orphans

      # a node that is not running, or restarts within 30s, fails the apply before old images are pruned
      i=0
      until [ "$(sudo docker inspect --type container -f '{{.State.Status}}' node 2>/dev/null)" = running ]; do
        i=$((i+1))
        if [ "$i" -ge 300 ]; then echo "node container not running after 300s" >&2; exit 1; fi
        sleep 1
      done
      restarts=$(sudo docker inspect --type container -f '{{.RestartCount}}' node)
      sleep 30
      if [ "$(sudo docker inspect --type container -f '{{.State.Status}} {{.RestartCount}}' node)" != "running $restarts" ]; then
        echo "node container restarted or stopped within 30s of starting" >&2; exit 1
      fi

      # drop images left by previous deploys; the running one is protected
      sudo docker image prune -af
      EOT
    ]
  }
}
