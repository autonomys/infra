data "aws_ami" "ubuntu_amd64" {
  most_recent = true

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  owners = ["099720109477"]
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  host_iam_role_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    DenyParameterReads           = aws_iam_policy.deny_parameter_reads.arn
  }
}

# AmazonSSMManagedInstanceCore can read every Parameter Store parameter in the
# account, including other systems' secrets, and the hosts never need to
data "aws_iam_policy_document" "deny_parameter_reads" {
  statement {
    effect    = "Deny"
    actions   = ["ssm:GetParameter*"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "deny_parameter_reads" {
  name        = "${local.name}-deny-parameter-reads"
  description = "Stops Auto Drive instance roles reading Parameter Store"
  policy      = data.aws_iam_policy_document.deny_parameter_reads.json
  tags        = local.tags
}

################################################################################
# Auto-Drive Backend Instances
################################################################################

locals {
  backend_names = [
    for i in range(var.instances.backend_count) :
    try(var.instances.backend_names[i], "${local.name}-backend-${i}")
  ]
}

module "ec2_backend" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "~> 6.0"

  count                       = var.instances.backend_count
  name                        = local.backend_names[count.index]
  ami                         = data.aws_ami.ubuntu_amd64.id
  instance_type               = var.instances.backend_instance_type
  availability_zone           = element(module.vpc.azs, 0)
  subnet_id                   = element(module.vpc.public_subnets, 0)
  vpc_security_group_ids      = [aws_security_group.auto_drive_sg.id]
  associate_public_ip_address = true
  create_eip                  = true
  secondary_private_ips       = try([var.instances.backend_secondary_eips[local.backend_names[count.index]]], [])
  disable_api_stop            = false

  create_iam_instance_profile = true
  iam_role_name               = "${local.name}-backend"
  create_security_group       = false
  ignore_ami_changes          = true
  iam_role_description        = "IAM role for EC2 instance"
  iam_role_policies = merge(
    local.host_iam_role_policies,
    lookup(var.instances.backend_iam_role_policies, local.backend_names[count.index], {})
  )

  # Containers on Docker's bridge network are one hop further from the metadata
  # service than the host, so only backends whose containers read secrets with
  # the instance role get a hop limit of 2
  metadata_options = {
    http_tokens                 = "required"
    http_put_response_hop_limit = contains(keys(var.instances.backend_secrets), local.backend_names[count.index]) ? 2 : 1
  }

  enable_volume_tags = false
  root_block_device = {
    encrypted  = true
    type       = "gp3"
    throughput = 250
    size       = var.instances.backend_volume_size
    tags = merge(
      { "Name" = "${local.name}-backend-root-volume-${count.index}" },
      var.tags
    )
  }
  tags = merge(local.tags, { Role = "auto-drive" })
}

resource "aws_eip" "backend_secondary" {
  for_each = var.instances.backend_secondary_eips

  domain                    = "vpc"
  network_interface         = module.ec2_backend[index(local.backend_names, each.key)].primary_network_interface_id
  associate_with_private_ip = each.value

  tags = merge(local.tags, { Name = "${each.key}-secondary", Role = "auto-drive" })
}

data "aws_iam_policy_document" "backend_secrets" {
  for_each = var.instances.backend_secrets

  statement {
    actions = ["secretsmanager:GetSecretValue"]
    # Secrets Manager ends each secret's ARN with a random 6-character suffix
    resources = [
      for secret in each.value :
      "arn:${data.aws_partition.current.partition}:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:${secret}-??????"
    ]
  }
}

resource "aws_iam_role_policy" "backend_secrets" {
  for_each = var.instances.backend_secrets

  name   = "read-secrets"
  role   = module.ec2_backend[index(local.backend_names, each.key)].iam_role_name
  policy = data.aws_iam_policy_document.backend_secrets[each.key].json
}

################################################################################
# Gateway Instances
################################################################################

module "ec2_gateway" {
  source  = "terraform-aws-modules/ec2-instance/aws"
  version = "~> 6.0"

  count                       = var.instances.gateway_count
  name                        = try(var.instances.gateway_names[count.index], "${local.name}-gateway-${count.index}")
  ami                         = data.aws_ami.ubuntu_amd64.id
  instance_type               = var.instances.gateway_instance_type
  availability_zone           = element(module.vpc.azs, 0)
  subnet_id                   = element(module.vpc.public_subnets, 0)
  vpc_security_group_ids      = [aws_security_group.auto_drive_sg.id]
  associate_public_ip_address = true
  create_eip                  = true
  disable_api_stop            = false

  create_iam_instance_profile = true
  iam_role_name               = "${local.name}-gateway"
  create_security_group       = false
  ignore_ami_changes          = true
  iam_role_description        = "IAM role for EC2 instance"
  iam_role_policies           = local.host_iam_role_policies

  metadata_options = {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  enable_volume_tags = false
  root_block_device = {
    encrypted  = true
    type       = "gp3"
    throughput = 250
    size       = var.instances.gateway_volume_size
    tags = merge(
      { "Name" = "${local.name}-gateway-root-volume-${count.index}" },
      var.tags
    )
  }
  tags = merge(local.tags, { Role = "gateway" })
}

