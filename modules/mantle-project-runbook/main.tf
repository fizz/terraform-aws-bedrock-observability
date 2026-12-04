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

variable "regions" {
  description = "Regions to define the runbook in and make each owner's project in. Null means the provider's Region only. The role is global and serves every Region listed."
  type        = list(string)
  default     = null

  validation {
    condition     = var.regions == null || (length(var.regions) > 0 && length(var.regions) == length(distinct(var.regions)))
    error_message = "regions must be null, or a non-empty list with no Region twice."
  }
}

variable "owner_tag_key" {
  description = "Tag key that names a project's owner. The mantle-attribution policies allow inference only in projects where this tag names the caller, so both must use the same key."
  type        = string
  default     = "BedrockMantleOwner"
}

variable "role_name" {
  description = "Name of the automation role. IAM is global, so two instances of this module in one account need different names."
  type        = string
  default     = "bedrock-mantle-ensure-project"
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
  regions    = toset(coalesce(var.regions, [data.aws_region.current.region]))

  # One association per owner in each Region.
  owner_regions = { for pair in setproduct(var.owners, local.regions) : "${pair[0]}@${pair[1]}" => { owner = pair[0], region = pair[1] } }
}

# ---------------------------------------------------------------------------
# Automation role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "automation" {
  name = var.role_name

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ssm.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike      = { "aws:SourceArn" = [for region in sort(local.regions) : "arn:${local.partition}:ssm:${region}:${local.account_id}:automation-execution/*"] }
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
        # UpdateProject and TagResource add the owner tag to a project made
        # before it.
        Action   = ["bedrock-mantle:ListProjects", "bedrock-mantle:GetProject", "bedrock-mantle:CreateProject", "bedrock-mantle:UpdateProject", "bedrock-mantle:TagResource", "bedrock-mantle:ListTagsForResource"]
        Resource = [for region in sort(local.regions) : "arn:${local.partition}:bedrock-mantle:${region}:${local.account_id}:project/*"]
      },
      {
        Sid      = "ProjectParameters"
        Effect   = "Allow"
        Action   = ["ssm:PutParameter"]
        Resource = [for region in sort(local.regions) : "arn:${local.partition}:ssm:${region}:${local.account_id}:parameter${var.parameter_prefix}/*"]
      },
    ]
  })
}

# ---------------------------------------------------------------------------
# Runbook
# ---------------------------------------------------------------------------

resource "aws_ssm_document" "this" {
  for_each = local.regions

  region          = each.key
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
            OwnerTagKey     = var.owner_tag_key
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

# One association per owner in each Region. With no schedule, State Manager
# runs the runbook once when the association is created and again when its
# parameters change. The runbook finds an existing project before it creates
# one, so a rerun changes nothing except a missing owner tag. Deleting an
# association leaves the project and its parameter.
resource "aws_ssm_association" "owner" {
  for_each = local.owner_regions

  region           = each.value.region
  name             = aws_ssm_document.this[each.value.region].name
  association_name = "${var.document_name}-${each.value.owner}"
  parameters       = { Owner = each.value.owner }
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "document_name" {
  description = "Name of the runbook, the same in every Region. Run it with aws ssm start-automation-execution --region <region> --document-name <name> --parameters Owner=<owner>."
  value       = var.document_name
}

output "regions" {
  description = "Regions the runbook is defined in."
  value       = sort(local.regions)
}

output "owner_tag_key" {
  description = "Tag key that names a project's owner."
  value       = var.owner_tag_key
}

output "automation_role_arn" {
  description = "Role the runbook assumes."
  value       = aws_iam_role.automation.arn
}

output "parameter_prefix" {
  description = "Parameter Store path of the project IDs."
  value       = var.parameter_prefix
}
