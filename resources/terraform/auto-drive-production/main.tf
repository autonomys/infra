module "auto_drive" {
  source = "../../../modules/auto-drive"

  providers = {
    aws = aws
  }

  environment = "prod"

  vpc = {
    cidr            = "10.0.0.0/16"
    private_subnets = ["10.0.1.0/24", "10.0.2.0/24", "10.0.3.0/24"]
    public_subnets  = ["10.0.101.0/24", "10.0.102.0/24", "10.0.103.0/24"]
    az_count        = 3
  }

  rabbitmq = {
    instance_type   = "mq.m7g.medium"
    version         = "3.13"
    deployment_mode = "SINGLE_INSTANCE"
    username        = var.rabbitmq_username
  }

  instances = {
    backend_count         = 2
    backend_instance_type = "m7a.large"
    backend_names         = ["auto-drive-mainnet-private", "auto-drive-mainnet-public"]
    gateway_count         = 1
    gateway_instance_type = "m7a.large"
    gateway_names         = ["auto-drive-files-gateway-mainnet"]
    backend_volume_size   = 500
    gateway_volume_size   = 800

    # s3.auto-drive gets its own public address so it can leave the Cloudflare
    # proxy without exposing the EIP behind public.auto-drive and gateway
    backend_secondary_eips = {
      "auto-drive-mainnet-public" = "10.0.101.250"
    }

    backend_secrets = {
      "auto-drive-mainnet-private" = ["MainnetPublishingPrivateKey2"]
    }

    # For the CloudWatch agent installed on the private backend
    backend_iam_role_policies = {
      "auto-drive-mainnet-private" = {
        CloudWatchAgentServerPolicy = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
      }
    }
  }

  database = {
    instance_class          = "db.t4g.xlarge"
    engine_version          = "17.9"
    allocated_storage       = 50
    max_storage             = 500
    multi_az                = true
    backup_retention_period = 14
  }
}
