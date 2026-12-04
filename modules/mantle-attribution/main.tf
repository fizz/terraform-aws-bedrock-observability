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

variable "projects" {
  description = <<-EOT
    Mantle callers, keyed by a short owner name. Each owner has one project in
    each Region in var.regions, tagged <owner_tag_key> = <owner>.
    project_ids maps a Region to that Region's project ID (the last part of the
    project ARN). A Region left out is read from Parameter Store at
    <project_parameter_prefix>/<owner> in that Region, where the
    mantle-project-runbook and mantle-projects submodules write it.
    principal_arns lists the IAM principals that own the project; it labels the
    dashboard and the outputs and is not attached to anything.
    session_name is for owners who share one role with others, such as the users
    of one IAM Identity Center permission set, where the session name is the user
    name. Those owners are in shared_role_policy, matched by aws:userid.
  EOT
  type = map(object({
    project_ids    = optional(map(string), {})
    session_name   = optional(string)
    principal_arns = list(string)
  }))
  default = {}

  validation {
    condition     = alltrue([for owner in values(var.projects) : !contains(values(owner.project_ids), "default")])
    error_message = "The default project cannot belong to an owner. Calls without a project header land in it, so it is the unattributed bucket."
  }

  validation {
    condition     = alltrue([for owner in keys(var.projects) : can(regex("^[a-z0-9][a-z0-9-]{0,39}$", owner))])
    error_message = "Each owner name must be lowercase letters, digits and hyphens, 40 characters at most. The name is the owner tag's value."
  }

  validation {
    condition = alltrue([
      for owner in values(var.projects) : owner.session_name == null || can(regex("^[A-Za-z0-9_=,.@-]{2,64}$", owner.session_name))
    ])
    error_message = "A session_name must be a valid role session name: 2 to 64 letters, digits or _=,.@- characters. Wildcards are not allowed."
  }

  validation {
    condition     = length(compact([for owner in values(var.projects) : owner.session_name])) == length(distinct(compact([for owner in values(var.projects) : owner.session_name])))
    error_message = "Each session_name may belong to one owner only."
  }
}

variable "regions" {
  description = "Regions where owners have projects, and where the alarm and the dashboard look. Null means the provider's Region only. The caller policies do not depend on it: they allow inference in a project in any Region, as long as its owner tag names the caller."
  type        = list(string)
  default     = null

  validation {
    condition     = var.regions == null || (length(var.regions) > 0 && length(var.regions) == length(distinct(var.regions)))
    error_message = "regions must be null, or a non-empty list with no Region twice."
  }
}

variable "owner_tag_key" {
  description = "Tag key that names a project's owner. Must match the key the project submodules write."
  type        = string
  default     = "BedrockMantleOwner"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.:/=+@-]{1,128}$", var.owner_tag_key)) && !startswith(lower(var.owner_tag_key), "aws:")
    error_message = "owner_tag_key must be a valid tag key that does not start with aws:."
  }
}

variable "project_parameter_prefix" {
  description = "Parameter Store path that holds one project ID per owner in each Region."
  type        = string
  default     = "/bedrock-mantle/projects"
}

variable "unattributed_alarm_actions" {
  description = "Alarm actions (for example SNS topic ARNs) for traffic in the default project. An action must be in the alarm's Region. Empty means the alarms record state only."
  type        = list(string)
  default     = []
}

variable "alarm_period_seconds" {
  description = "Period of the unattributed-traffic alarm."
  type        = number
  default     = 300
}

variable "create_dashboard" {
  description = "Create a CloudWatch dashboard of tokens per project and model. A dashboard beyond the account's free allowance is billed monthly."
  type        = bool
  default     = false
}

variable "dashboard_name" {
  description = "Name of the dashboard."
  type        = string
  default     = "bedrock-mantle-attribution"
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
  regions    = sort(distinct(coalesce(var.regions, [data.aws_region.current.region])))

  owner_regions = {
    for pair in setproduct(keys(var.projects), local.regions) : "${pair[0]}@${pair[1]}" => { owner = pair[0], region = pair[1] }
  }
}

# Read the whole path, not one parameter per owner: a path with no parameters
# yet is an empty list, not an error. So this module can share an apply with
# the runbook that makes the projects. The caller policies need no project ID;
# an owner whose project does not exist yet is left out of the alarm join and
# the dashboard until the next plan finds the ID.
data "aws_ssm_parameters_by_path" "project_ids" {
  for_each = toset(local.regions)

  region = each.key
  path   = var.project_parameter_prefix
}

locals {
  stored_project_ids = {
    for region, found in data.aws_ssm_parameters_by_path.project_ids : region => zipmap(found.names, nonsensitive(found.values))
  }

  # Project ID per owner and Region, for every pair whose ID is known.
  project_ids_flat = {
    for key, pair in local.owner_regions : key => merge(pair, {
      project_id = try(var.projects[pair.owner].project_ids[pair.region], local.stored_project_ids[pair.region]["${var.project_parameter_prefix}/${pair.owner}"])
    })
    if can(var.projects[pair.owner].project_ids[pair.region]) || can(local.stored_project_ids[pair.region]["${var.project_parameter_prefix}/${pair.owner}"])
  }

  project_ids = {
    for owner in keys(var.projects) : owner => { for key, entry in local.project_ids_flat : entry.region => entry.project_id if entry.owner == owner }
  }

  project_arns = {
    for owner, by_region in local.project_ids : owner => {
      for region, project_id in by_region : region => "arn:${local.partition}:bedrock-mantle:${region}:${local.account_id}:project/${project_id}"
    }
  }

  # Grouped so that a project ID given to two owners reaches the precondition
  # on the alarm instead of failing here on a duplicate key.
  owners_grouped_by_project_id = { for key, entry in local.project_ids_flat : entry.project_id => entry.owner... }

  # Only the project submodules may set or remove the owner tag, so no caller
  # can claim another owner's project or move one into or out of an owner's
  # count. aws:TagKeys is in the request for CreateProject, TagResource and
  # UntagResource.
  protect_owner_tag = {
    Sid       = "MantleOwnerTagOnlyFromTheProjectRunbook"
    Effect    = "Deny"
    Action    = ["bedrock-mantle:CreateProject", "bedrock-mantle:TagResource", "bedrock-mantle:UntagResource"]
    Resource  = "*"
    Condition = { "ForAnyValue:StringEquals" = { "aws:TagKeys" = [var.owner_tag_key] } }
  }

  # Deny inference in any project, in any Region, whose owner tag does not name
  # the owner. A project with no owner tag (the default project included)
  # fails StringNotEquals too, so the fence fails closed. A Deny holds even
  # when another policy grants bedrock-mantle:* broadly, so the project
  # dimension on the token metrics names the caller.
  caller_policies = {
    for owner in keys(var.projects) : owner => jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Sid       = "MantleInferenceOnlyInOwnProject"
          Effect    = "Deny"
          Action    = ["bedrock-mantle:CreateInference"]
          Resource  = "*"
          Condition = { StringNotEquals = { "aws:ResourceTag/${var.owner_tag_key}" = owner } }
        },
        local.protect_owner_tag,
      ]
    })
  }

  # One policy for a role that several owners share. aws:userid is
  # <role ID>:<session name>, so each owner's Deny applies only to that owner's
  # sessions, and the next Deny stops every session that has no project.
  # StringNotLike with several values matches only a value that matches none.
  session_owners = { for owner, project in var.projects : owner => project.session_name if project.session_name != null }

  shared_role_policy = length(local.session_owners) == 0 ? null : jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        for index, owner in sort(keys(local.session_owners)) : {
          Sid      = "MantleOnlyInOwnProject${index}"
          Effect   = "Deny"
          Action   = ["bedrock-mantle:CreateInference"]
          Resource = "*"
          Condition = {
            StringLike      = { "aws:userid" = "*:${local.session_owners[owner]}" }
            StringNotEquals = { "aws:ResourceTag/${var.owner_tag_key}" = owner }
          }
        }
      ],
      [
        {
          Sid       = "MantleOnlyForSessionsWithAProject"
          Effect    = "Deny"
          Action    = ["bedrock-mantle:CreateInference"]
          Resource  = "*"
          Condition = { StringNotLike = { "aws:userid" = [for owner in sort(keys(local.session_owners)) : "*:${local.session_owners[owner]}"] } }
        },
        local.protect_owner_tag,
      ],
    )
  })

  widget_statistic_period = 3600

  dashboard_entries = sort(keys(local.project_ids_flat))

  dashboard_widgets = [
    for index, key in local.dashboard_entries : {
      type   = "metric"
      x      = 0
      y      = index * 6
      width  = 24
      height = 6
      properties = {
        title  = "Mantle tokens: ${local.project_ids_flat[key].owner} in ${local.project_ids_flat[key].region} (${local.project_ids_flat[key].project_id})"
        region = local.project_ids_flat[key].region
        view   = "timeSeries"
        stat   = "Sum"
        period = local.widget_statistic_period
        metrics = [
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"InputTokens\" Project=\"${local.project_ids_flat[key].project_id}\"', 'Sum', ${local.widget_statistic_period})", id = "input${index}", label = "input" }],
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"OutputTokens\" Project=\"${local.project_ids_flat[key].project_id}\"', 'Sum', ${local.widget_statistic_period})", id = "output${index}", label = "output" }],
        ]
      }
    }
  ]

  unattributed_widgets = [
    for index, region in local.regions : {
      type   = "metric"
      x      = 0
      y      = (length(local.dashboard_entries) + index) * 6
      width  = 24
      height = 6
      properties = {
        title  = "Mantle tokens: unattributed (default project) in ${region}"
        region = region
        view   = "timeSeries"
        stat   = "Sum"
        period = local.widget_statistic_period
        metrics = [
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"InputTokens\" Project=\"default\"', 'Sum', ${local.widget_statistic_period})", id = "inputdefault${index}", label = "input" }],
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"OutputTokens\" Project=\"default\"', 'Sum', ${local.widget_statistic_period})", id = "outputdefault${index}", label = "output" }],
        ]
      }
    }
  ]
}

# ---------------------------------------------------------------------------
# Unattributed traffic
# ---------------------------------------------------------------------------

# A call without a project header lands in the default project, where no owner
# can be named. Any inference there means a caller skipped its project. One
# alarm per Region, because the metric is Regional.
resource "aws_cloudwatch_metric_alarm" "unattributed" {
  for_each = toset(local.regions)

  region              = each.key
  alarm_name          = "bedrock-mantle-unattributed-${each.key}"
  alarm_description   = "Bedrock Mantle inference in the default project in ${each.key}. These tokens cannot be attributed to a caller."
  namespace           = "AWS/BedrockMantle"
  metric_name         = "Inferences"
  dimensions          = { Project = "default" }
  statistic           = "Sum"
  period              = var.alarm_period_seconds
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = var.unattributed_alarm_actions
  ok_actions          = var.unattributed_alarm_actions

  tags = var.tags

  lifecycle {
    precondition {
      condition     = alltrue([for project_id, owners in local.owners_grouped_by_project_id : length(distinct(owners)) == 1])
      error_message = "Each project ID may belong to one owner only. A shared project cannot attribute tokens."
    }

    precondition {
      condition     = !contains([for entry in values(local.project_ids_flat) : entry.project_id], "default")
      error_message = "The default project cannot belong to an owner, including one read from Parameter Store."
    }
  }
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_dashboard" "this" {
  count = var.create_dashboard ? 1 : 0

  dashboard_name = var.dashboard_name
  dashboard_body = jsonencode({ widgets = concat(local.dashboard_widgets, local.unattributed_widgets) })
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "regions" {
  description = "Regions where owners have projects."
  value       = local.regions
}

output "project_ids" {
  description = "Mantle project ID per owner, then per Region."
  value       = local.project_ids
}

output "project_arns" {
  description = "Mantle project ARN per owner, then per Region."
  value       = local.project_arns
}

output "caller_policies" {
  description = "IAM policy JSON per owner. Attach each one to that owner's principals; the module attaches nothing. The policy holds in every Region."
  value       = local.caller_policies
}

output "shared_role_policy" {
  description = "IAM policy JSON for a role shared by the owners that have a session_name, or null when none has one. Attach it to the shared role, or as a customer managed policy of the permission set. Each owner may call Mantle only in projects tagged with its name, and any other session on the role not at all."
  value       = local.shared_role_policy
}

output "owners_by_project_id" {
  description = "Owner name, Region and principal ARNs per Mantle project ID, for joining the token metrics to callers."
  value = {
    for project_id, entries in { for key, entry in local.project_ids_flat : entry.project_id => entry... } : project_id => {
      owner          = entries[0].owner
      region         = entries[0].region
      principal_arns = var.projects[entries[0].owner].principal_arns
    }
  }
}

output "owner_tag_key" {
  description = "Tag key that names a project's owner."
  value       = var.owner_tag_key
}

output "unattributed_alarm_arns" {
  description = "ARN of the default-project alarm per Region."
  value       = { for region, alarm in aws_cloudwatch_metric_alarm.unattributed : region => alarm.arn }
}

output "dashboard_name" {
  description = "Dashboard name, or null without the dashboard."
  value       = var.create_dashboard ? aws_cloudwatch_dashboard.this[0].dashboard_name : null
}
