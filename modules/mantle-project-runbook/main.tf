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

variable "document_name" {
  description = "Name of the SSM Automation document."
  type        = string
  default     = "BedrockMantleEnsureProject"
}

variable "project_name_prefix" {
  description = "Prefix of every project name the runbook creates. The owner name follows it."
  type        = string
  default     = "owner-"
}

variable "parameter_prefix" {
  description = "SSM Parameter Store path that holds one project ID per owner."
  type        = string
  default     = "/bedrock-mantle/projects"

  validation {
    condition     = startswith(var.parameter_prefix, "/") && !endswith(var.parameter_prefix, "/")
    error_message = "parameter_prefix must start with / and must not end with /."
  }
}

variable "endpoint_suffix" {
  description = "DNS suffix of the Mantle endpoint, bedrock-mantle.<region>.<suffix>."
  type        = string
  default     = "api.aws"
}

variable "owners" {
  description = "Owners to make a project for on apply. Each gets a State Manager association that runs the runbook once when it is created. Empty means the runbook is only defined, and is run by hand."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for owner in var.owners : can(regex("^[a-z0-9][a-z0-9-]{0,39}$", owner))])
    error_message = "Each owner must be lowercase letters, digits and hyphens, 40 characters at most, as the runbook requires."
  }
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
  account_id    = data.aws_caller_identity.current.account_id
  partition     = data.aws_partition.current.partition
  region        = data.aws_region.current.region
  role_name     = "bedrock-mantle-ensure-project-${local.region}"
  parameter_arn = "arn:${local.partition}:ssm:${local.region}:${local.account_id}:parameter${var.parameter_prefix}/*"
}

# ---------------------------------------------------------------------------
# Automation role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "automation" {
  name = local.role_name

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ssm.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:${local.partition}:ssm:${local.region}:${local.account_id}:automation-execution/*" }
        }
      },
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "automation" {
  name = "ensure-project"
  role = aws_iam_role.automation.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "MantleProjects"
        Effect = "Allow"
        # Project responses carry tags, so reading or listing projects also
        # authorizes ListTagsForResource on each project.
        Action   = ["bedrock-mantle:ListProjects", "bedrock-mantle:GetProject", "bedrock-mantle:CreateProject", "bedrock-mantle:ListTagsForResource"]
        Resource = "arn:${local.partition}:bedrock-mantle:${local.region}:${local.account_id}:project/*"
      },
      {
        Sid      = "ProjectParameters"
        Effect   = "Allow"
        Action   = ["ssm:PutParameter"]
        Resource = local.parameter_arn
      },
    ]
  })
}

# ---------------------------------------------------------------------------
# Runbook
# ---------------------------------------------------------------------------

resource "aws_ssm_document" "this" {
  name            = var.document_name
  document_type   = "Automation"
  document_format = "YAML"

  content = yamlencode({
    schemaVersion = "0.3"
    description   = "Make sure one Bedrock Mantle project exists for an owner, and record its ID in Parameter Store."
    assumeRole    = "{{ AutomationAssumeRole }}"
    parameters = {
      Owner = {
        type           = "String"
        description    = "Owner name: lowercase letters, digits and hyphens."
        allowedPattern = "^[a-z0-9][a-z0-9-]{0,39}$"
      }
      AutomationAssumeRole = {
        type    = "String"
        default = aws_iam_role.automation.arn
      }
    }
    mainSteps = [
      {
        name   = "EnsureProject"
        action = "aws:executeScript"
        inputs = {
          Runtime = "python3.11"
          Handler = "handler"
          Script  = file("${path.module}/create_project.py")
          InputPayload = {
            Owner           = "{{ Owner }}"
            NamePrefix      = var.project_name_prefix
            ParameterPrefix = var.parameter_prefix
            EndpointSuffix  = var.endpoint_suffix
          }
        }
        outputs = [
          { Name = "ProjectId", Selector = "$.Payload.ProjectId", Type = "String" },
          { Name = "ProjectArn", Selector = "$.Payload.ProjectArn", Type = "String" },
          { Name = "Created", Selector = "$.Payload.Created", Type = "Boolean" },
        ]
      },
    ]
    outputs = ["EnsureProject.ProjectId", "EnsureProject.ProjectArn", "EnsureProject.Created"]
  })

  tags = var.tags
}

# One association per owner. With no schedule, State Manager runs the runbook
# once when the association is created and again when its parameters change.
# The runbook finds an existing project before it creates one, so a rerun
# changes nothing. Deleting an association leaves the project and its parameter.
resource "aws_ssm_association" "owner" {
  for_each = toset(var.owners)

  name             = aws_ssm_document.this.name
  association_name = "${var.document_name}-${each.key}"
  parameters       = { Owner = each.key }
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "document_name" {
  description = "Name of the runbook. Run it with aws ssm start-automation-execution --document-name <name> --parameters Owner=<owner>."
  value       = aws_ssm_document.this.name
}

output "automation_role_arn" {
  description = "Role the runbook assumes."
  value       = aws_iam_role.automation.arn
}

output "parameter_prefix" {
  description = "Parameter Store path of the project IDs."
  value       = var.parameter_prefix
}
