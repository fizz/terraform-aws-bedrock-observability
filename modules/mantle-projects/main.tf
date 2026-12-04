# One Bedrock Mantle project per owner, through Cloud Control (awscc).
#
# Commercial Regions only: the CloudFormation type AWS::BedrockMantle::Project
# is not registered in GovCloud. There, use the mantle-project-runbook
# submodule, which writes the same Parameter Store paths.
#
# The awscc provider has no per-resource Region, so the projects go in the
# provider's Region. Call this module once per Region with an aliased awscc
# provider for each.

terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = ">= 1.112.0"
    }
  }
}

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

variable "owners" {
  description = "Owner names. Each one gets a project named <project_name_prefix><owner>."
  type        = set(string)

  validation {
    condition     = alltrue([for owner in var.owners : can(regex("^[a-z0-9][a-z0-9-]{0,39}$", owner))])
    error_message = "Owner names use lowercase letters, digits and hyphens, at most 40 characters."
  }
}

variable "project_name_prefix" {
  description = "Prefix of every project name. Keep it equal to the runbook's prefix so both find the same projects."
  type        = string
  default     = "owner-"
}

variable "parameter_prefix" {
  description = "Parameter Store path that holds one project ID per owner."
  type        = string
  default     = "/bedrock-mantle/projects"

  validation {
    condition     = startswith(var.parameter_prefix, "/") && !endswith(var.parameter_prefix, "/")
    error_message = "parameter_prefix must start with / and must not end with /."
  }
}

variable "owner_tag_key" {
  description = "Tag key that names a project's owner. Must match the key the mantle-attribution policies match on."
  type        = string
  default     = "BedrockMantleOwner"
}

variable "tags" {
  description = "Tags applied to every project and parameter."
  type        = map(string)
  default     = {}
}

# ---------------------------------------------------------------------------
# Projects
# ---------------------------------------------------------------------------

resource "awscc_bedrockmantle_project" "this" {
  for_each = var.owners

  name = "${var.project_name_prefix}${each.key}"
  tags = [for key, value in merge(var.tags, { (var.owner_tag_key) = each.key }) : { key = key, value = value }]
}

resource "aws_ssm_parameter" "project_id" {
  for_each = var.owners

  name        = "${var.parameter_prefix}/${each.key}"
  type        = "String"
  value       = awscc_bedrockmantle_project.this[each.key].project_id
  description = "Bedrock Mantle project for ${each.key}"

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "project_ids" {
  description = "Mantle project ID per owner."
  value       = { for owner, project in awscc_bedrockmantle_project.this : owner => project.project_id }
}

output "project_arns" {
  description = "Mantle project ARN per owner."
  value       = { for owner, project in awscc_bedrockmantle_project.this : owner => project.arn }
}
