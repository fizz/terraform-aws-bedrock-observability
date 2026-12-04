terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
  }
}

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

variable "trail_name" {
  description = "Name of the data-events trail."
  type        = string
  default     = "bedrock-data-events"
}

variable "bucket_name" {
  description = "Name of the trail bucket. Null means bedrock-data-events-<account_id>-<region>."
  type        = string
  default     = null
}

variable "resource_types" {
  description = "Data-event resource types that the trail records. One advanced event selector is created per distinct type."
  type        = list(string)
  default = [
    "AWS::BedrockMantle::Project",
    "AWS::Bedrock::Model",
    "AWS::Bedrock::AsyncInvoke",
  ]

  validation {
    condition     = length(var.resource_types) > 0
    error_message = "resource_types must contain at least one resource type."
  }
}

variable "retention_days" {
  description = "Days before trail log files expire from the bucket."
  type        = number
  default     = 365
}

variable "deliver_to_cloudwatch_logs" {
  description = "Also deliver the trail to a CloudWatch log group, with saved Logs Insights queries for Mantle callers. Log ingestion is billed per GB."
  type        = bool
  default     = false
}

variable "log_group_name" {
  description = "Name of the trail's log group. Used only when deliver_to_cloudwatch_logs is true."
  type        = string
  default     = "/aws/cloudtrail/bedrock-data-events"
}

variable "log_retention_days" {
  description = "Retention in days for the trail's log group."
  type        = number
  default     = 90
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

  bucket_name = var.bucket_name != null ? var.bucket_name : "bedrock-data-events-${local.account_id}-${local.region}"

  # Built from parts, not read from the trail: the bucket policy that names it
  # must exist before the trail, because CloudTrail checks write access when
  # the trail is created.
  trail_arn = "arn:${local.partition}:cloudtrail:${local.region}:${local.account_id}:trail/${var.trail_name}"

  selector_types = distinct(var.resource_types)
}

# ---------------------------------------------------------------------------
# Bucket
# ---------------------------------------------------------------------------

# force_destroy is left unset on purpose: destroy fails while logs remain.
resource "aws_s3_bucket" "trail" {
  bucket = local.bucket_name

  tags = var.tags
}

resource "aws_s3_bucket_ownership_controls" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket = aws_s3_bucket.trail.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    id     = "expire-log-files"
    status = "Enabled"

    filter {}

    expiration {
      days = var.retention_days
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  bucket = aws_s3_bucket.trail.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "CloudTrailReadsBucketAcl"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.trail.arn
        Condition = {
          StringEquals = { "aws:SourceArn" = local.trail_arn }
        }
      },
      {
        Sid       = "CloudTrailWritesLogFiles"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.trail.arn}/AWSLogs/${local.account_id}/*"
        Condition = {
          StringEquals = { "aws:SourceArn" = local.trail_arn }
        }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.trail.arn,
          "${aws_s3_bucket.trail.arn}/*",
        ]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.trail]
}

# ---------------------------------------------------------------------------
# Trail
# ---------------------------------------------------------------------------

resource "aws_cloudtrail" "this" {
  name           = var.trail_name
  s3_bucket_name = aws_s3_bucket.trail.id

  is_multi_region_trail = true
  # AWS rejects a multi-Region trail without global service events, even one
  # that records no management events.
  include_global_service_events = true
  enable_log_file_validation    = true

  # An advanced event selector accepts one resources.type value, so there is
  # one selector per type. No management events are selected.
  dynamic "advanced_event_selector" {
    for_each = local.selector_types

    content {
      name = "Bedrock data events: ${advanced_event_selector.value}"

      field_selector {
        field  = "eventCategory"
        equals = ["Data"]
      }

      field_selector {
        field  = "resources.type"
        equals = [advanced_event_selector.value]
      }
    }
  }

  cloud_watch_logs_group_arn = var.deliver_to_cloudwatch_logs ? "${aws_cloudwatch_log_group.trail[0].arn}:*" : null
  cloud_watch_logs_role_arn  = var.deliver_to_cloudwatch_logs ? aws_iam_role.trail_logs[0].arn : null

  tags = var.tags

  depends_on = [aws_s3_bucket_policy.trail, aws_iam_role_policy.trail_logs]
}

# ---------------------------------------------------------------------------
# Optional delivery to CloudWatch Logs
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "trail" {
  count = var.deliver_to_cloudwatch_logs ? 1 : 0

  name              = var.log_group_name
  retention_in_days = var.log_retention_days

  tags = var.tags
}

resource "aws_iam_role" "trail_logs" {
  count = var.deliver_to_cloudwatch_logs ? 1 : 0

  name = "bedrock-data-events-logs-${local.region}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:SourceArn" = local.trail_arn }
        }
      },
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "trail_logs" {
  count = var.deliver_to_cloudwatch_logs ? 1 : 0

  name = "deliver-to-log-group"
  role = aws_iam_role.trail_logs[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.trail[0].arn}:log-stream:*"
      },
    ]
  })
}

# Every Mantle inference with its caller. The event carries no tokens; join
# the project to the AWS/BedrockMantle token metrics for those.
resource "aws_cloudwatch_query_definition" "mantle_inferences" {
  count = var.deliver_to_cloudwatch_logs ? 1 : 0

  name            = "bedrock/mantle-inferences-by-caller"
  log_group_names = [aws_cloudwatch_log_group.trail[0].name]

  query_string = <<-EOT
    fields @timestamp, userIdentity.arn as caller, userIdentity.onBehalfOf.userId as on_behalf_of,
      resources.0.ARN as project, requestParameters.model as model,
      requestParameters.service_tier as service_tier, requestParameters.callWithBearerToken as bearer_token
    | filter eventSource = "bedrock-mantle.amazonaws.com" and eventName = "CreateInference"
    | sort @timestamp desc
  EOT
}

resource "aws_cloudwatch_query_definition" "mantle_callers" {
  count = var.deliver_to_cloudwatch_logs ? 1 : 0

  name            = "bedrock/mantle-calls-per-caller-project-model"
  log_group_names = [aws_cloudwatch_log_group.trail[0].name]

  query_string = <<-EOT
    filter eventSource = "bedrock-mantle.amazonaws.com" and eventName = "CreateInference"
    | stats count(*) as calls by userIdentity.arn as caller, resources.0.ARN as project, requestParameters.model as model
    | sort calls desc
  EOT
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "trail_arn" {
  description = "ARN of the data-events trail."
  value       = aws_cloudtrail.this.arn
}

output "bucket_name" {
  description = "Name of the trail bucket."
  value       = aws_s3_bucket.trail.id
}

output "log_group_name" {
  description = "Name of the trail's log group, or null without CloudWatch Logs delivery."
  value       = one(aws_cloudwatch_log_group.trail[*].name)
}
