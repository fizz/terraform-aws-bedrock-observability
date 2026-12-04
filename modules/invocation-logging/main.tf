terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9"
    }
  }
}

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

variable "log_group_name" {
  description = "Name of the CloudWatch log group that receives invocation records."
  type        = string
  default     = "/aws/bedrock/invocations"
}

variable "retention_days" {
  description = "Retention in days for the invocation log group."
  type        = number
  default     = 365
}

variable "deliver_content" {
  description = "Turns text, image, embedding and video body delivery on or off together."
  type        = bool
  default     = false
}

variable "kms_key_arn" {
  description = "ARN of an existing KMS key for the log group, or null to create one. A supplied key must already allow the regional CloudWatch Logs service principal, conditioned on kms:EncryptionContext:aws:logs:arn."
  type        = string
  default     = null
}

variable "role_propagation_wait" {
  description = "Duration to wait after the delivery role and its policy exist before logging is enabled."
  type        = string
  default     = "20s"
}

variable "large_data_bucket_name" {
  description = "S3 bucket for oversized bodies and image output. Used only when deliver_content is true."
  type        = string
  default     = null
}

variable "large_data_key_prefix" {
  description = "Key prefix inside the large-data bucket."
  type        = string
  default     = "bedrock-invocations/"
}

variable "tags" {
  description = "Tags applied to every taggable resource."
  type        = map(string)
  default     = {}
}

# ---------------------------------------------------------------------------
# Derived values
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  # Built from parts so the key policy does not depend on the log group,
  # which itself depends on the key.
  log_group_arn = "arn:${local.partition}:logs:${local.region}:${local.account_id}:log-group:${var.log_group_name}"

  effective_kms_key_arn = var.kms_key_arn != null ? var.kms_key_arn : aws_kms_key.logs[0].arn

  large_data_enabled = var.deliver_content && var.large_data_bucket_name != null

  bedrock_source_arn = "arn:${local.partition}:bedrock:${local.region}:${local.account_id}:*"

  # Price-weighted token figure: input x1, output x5, cache read x0.1,
  # cache write x1.25.
  weighted_tokens = "input_tokens + 5 * output_tokens + 0.1 * cache_read_tokens + 1.25 * cache_write_tokens"

  token_fields = join("\n", [
    "fields identity.arn as caller, modelId,",
    "  input.inputTokenCount as in_tokens,",
    "  output.outputTokenCount as out_tokens,",
    "  coalesce(input.cacheReadInputTokenCount, 0) as read_tokens,",
    "  coalesce(input.cacheWriteInputTokenCount, 0) as write_tokens",
  ])

  token_stats = "count(*) as calls, sum(in_tokens) as input_tokens, sum(out_tokens) as output_tokens, sum(read_tokens) as cache_read_tokens, sum(write_tokens) as cache_write_tokens"
}

# ---------------------------------------------------------------------------
# Encryption key (only when the caller does not supply one)
# ---------------------------------------------------------------------------

resource "aws_kms_key" "logs" {
  count = var.kms_key_arn == null ? 1 : 0

  description             = "Encrypts Bedrock invocation logs in ${local.region}"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountRootAdministers"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "CloudWatchLogsUsesKeyForInvocationLogGroup"
        Effect    = "Allow"
        Principal = { Service = "logs.${local.region}.amazonaws.com" }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*",
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = local.log_group_arn
          }
        }
      },
    ]
  })

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Log group
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "invocations" {
  name              = var.log_group_name
  retention_in_days = var.retention_days
  kms_key_id        = local.effective_kms_key_arn

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Delivery role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "delivery" {
  # IAM is global and there is one role per Region, so the Region is in the name.
  name = "bedrock-invocation-logging-${local.region}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "bedrock.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = local.account_id
          }
          ArnLike = {
            "aws:SourceArn" = local.bedrock_source_arn
          }
        }
      },
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "delivery" {
  name = "write-invocation-logs"
  role = aws_iam_role.delivery.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid      = "WriteInvocationLogStreams"
          Effect   = "Allow"
          Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
          Resource = "${local.log_group_arn}:log-stream:*"
        },
      ],
      local.large_data_enabled ? [
        {
          Sid      = "WriteLargeBodies"
          Effect   = "Allow"
          Action   = "s3:PutObject"
          Resource = "arn:${local.partition}:s3:::${var.large_data_bucket_name}/${var.large_data_key_prefix}*"
        },
      ] : [],
    )
  })
}

# Bedrock validates the role when logging is enabled. New IAM policy takes a
# few seconds to propagate, so wait before enabling logging.
resource "time_sleep" "role_propagation" {
  create_duration = var.role_propagation_wait

  triggers = {
    role_arn = aws_iam_role.delivery.arn
    policy   = aws_iam_role_policy.delivery.policy
  }
}

# ---------------------------------------------------------------------------
# Logging configuration (one per account and Region)
# ---------------------------------------------------------------------------

resource "aws_bedrock_model_invocation_logging_configuration" "this" {
  logging_config {
    text_data_delivery_enabled      = var.deliver_content
    image_data_delivery_enabled     = var.deliver_content
    embedding_data_delivery_enabled = var.deliver_content
    video_data_delivery_enabled     = var.deliver_content

    cloudwatch_config {
      log_group_name = aws_cloudwatch_log_group.invocations.name
      # Taken from the sleep so the order is role, policy, wait, configuration.
      role_arn = time_sleep.role_propagation.triggers["role_arn"]

      dynamic "large_data_delivery_s3_config" {
        for_each = local.large_data_enabled ? [1] : []

        content {
          bucket_name = var.large_data_bucket_name
          key_prefix  = var.large_data_key_prefix
        }
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Saved Logs Insights queries
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_query_definition" "tokens_by_caller" {
  name            = "bedrock/tokens-by-caller-and-model"
  log_group_names = [aws_cloudwatch_log_group.invocations.name]

  query_string = join("\n", [
    local.token_fields,
    "| stats ${local.token_stats} by caller, modelId",
    "| fields ${local.weighted_tokens} as price_weighted_tokens",
    "| sort price_weighted_tokens desc",
  ])
}

resource "aws_cloudwatch_query_definition" "callers_by_day" {
  name            = "bedrock/calls-by-caller-per-day"
  log_group_names = [aws_cloudwatch_log_group.invocations.name]

  query_string = join("\n", [
    local.token_fields,
    "| stats ${local.token_stats} by bin(1d) as day, caller",
    "| fields ${local.weighted_tokens} as price_weighted_tokens",
    "| sort day desc, price_weighted_tokens desc",
  ])
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "log_group_name" {
  description = "Name of the invocation log group."
  value       = aws_cloudwatch_log_group.invocations.name
}

output "log_group_arn" {
  description = "ARN of the invocation log group."
  value       = aws_cloudwatch_log_group.invocations.arn
}

output "delivery_role_arn" {
  description = "ARN of the role that Bedrock assumes to write invocation records."
  value       = aws_iam_role.delivery.arn
}

output "kms_key_arn" {
  description = "ARN of the KMS key that encrypts the log group, supplied or created."
  value       = local.effective_kms_key_arn
}
