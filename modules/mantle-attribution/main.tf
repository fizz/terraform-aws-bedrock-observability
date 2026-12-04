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
    Mantle projects, one per caller, keyed by a short owner name. project_id is
    the Mantle project ID (the last part of the project ARN). Leave it null to
    read the ID from Parameter Store at <project_parameter_prefix>/<owner>,
    where the mantle-project-runbook and mantle-projects submodules write it.
    principal_arns lists the IAM principals that own the project; it labels the
    dashboard and the outputs and is not attached to anything.
    session_name is for owners who share one role with others, such as the users
    of one IAM Identity Center permission set, where the session name is the user
    name. Those owners are in shared_role_policy, matched by aws:userid.
  EOT
  type = map(object({
    project_id     = optional(string)
    session_name   = optional(string)
    principal_arns = list(string)
  }))
  default = {}

  validation {
    condition     = alltrue([for owner in values(var.projects) : owner.project_id != "default"])
    error_message = "The default project cannot belong to an owner. Calls without a project header land in it, so it is the unattributed bucket."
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

variable "project_parameter_prefix" {
  description = "Parameter Store path that holds one project ID per owner, read for owners whose project_id is null."
  type        = string
  default     = "/bedrock-mantle/projects"
}

variable "unattributed_alarm_actions" {
  description = "Alarm actions (for example SNS topic ARNs) for traffic in the default project. Empty means the alarm records state only."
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

data "aws_ssm_parameter" "project_id" {
  for_each = { for owner, project in var.projects : owner => project if project.project_id == null }

  name = "${var.project_parameter_prefix}/${each.key}"
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  project_ids = {
    for owner, project in var.projects : owner => coalesce(project.project_id, try(data.aws_ssm_parameter.project_id[owner].insecure_value, null))
  }

  # Grouped so that a project shared by two owners reaches the precondition on
  # the alarm instead of failing here on a duplicate key.
  owners_grouped_by_project_id = { for owner, project_id in local.project_ids : project_id => owner... }

  project_arn_prefix = "arn:${local.partition}:bedrock-mantle:${local.region}:${local.account_id}:project"

  project_arns = { for owner, project_id in local.project_ids : owner => "${local.project_arn_prefix}/${project_id}" }

  # Deny inference everywhere except the owner's project. A Deny with
  # NotResource holds even when another policy grants bedrock-mantle:* broadly,
  # so the project dimension on the token metrics names the caller.
  caller_policies = {
    for owner, project_arn in local.project_arns : owner => jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Sid         = "MantleInferenceOnlyInOwnProject"
          Effect      = "Deny"
          Action      = ["bedrock-mantle:CreateInference"]
          NotResource = [project_arn]
        },
      ]
    })
  }

  # One policy for a role that several owners share. aws:userid is
  # <role ID>:<session name>, so each owner's Deny applies only to that owner's
  # sessions, and the last Deny stops every session that has no project.
  # StringNotLike with several values matches only a value that matches none.
  session_owners = { for owner, project in var.projects : owner => project.session_name if project.session_name != null }

  shared_role_policy = length(local.session_owners) == 0 ? null : jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        for index, owner in sort(keys(local.session_owners)) : {
          Sid         = "MantleOnlyInOwnProject${index}"
          Effect      = "Deny"
          Action      = ["bedrock-mantle:CreateInference"]
          NotResource = [local.project_arns[owner]]
          Condition   = { StringLike = { "aws:userid" = "*:${local.session_owners[owner]}" } }
        }
      ],
      [
        {
          Sid       = "MantleOnlyForSessionsWithAProject"
          Effect    = "Deny"
          Action    = ["bedrock-mantle:CreateInference"]
          Resource  = "*"
          Condition = { StringNotLike = { "aws:userid" = [for owner in sort(keys(local.session_owners)) : "*:${local.session_owners[owner]}"] } }
        }
      ],
    )
  })

  widget_statistic_period = 3600

  dashboard_widgets = [
    for index, owner in sort(keys(var.projects)) : {
      type   = "metric"
      x      = 0
      y      = index * 6
      width  = 24
      height = 6
      properties = {
        title  = "Mantle tokens: ${owner} (${local.project_ids[owner]})"
        region = local.region
        view   = "timeSeries"
        stat   = "Sum"
        period = local.widget_statistic_period
        metrics = [
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"InputTokens\" Project=\"${local.project_ids[owner]}\"', 'Sum', ${local.widget_statistic_period})", id = "input${index}", label = "input" }],
          [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"OutputTokens\" Project=\"${local.project_ids[owner]}\"', 'Sum', ${local.widget_statistic_period})", id = "output${index}", label = "output" }],
        ]
      }
    }
  ]

  unattributed_widget = {
    type   = "metric"
    x      = 0
    y      = length(var.projects) * 6
    width  = 24
    height = 6
    properties = {
      title  = "Mantle tokens: unattributed (default project)"
      region = local.region
      view   = "timeSeries"
      stat   = "Sum"
      period = local.widget_statistic_period
      metrics = [
        [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"InputTokens\" Project=\"default\"', 'Sum', ${local.widget_statistic_period})", id = "inputdefault", label = "input" }],
        [{ expression = "SEARCH('{AWS/BedrockMantle,Model,Project} MetricName=\"OutputTokens\" Project=\"default\"', 'Sum', ${local.widget_statistic_period})", id = "outputdefault", label = "output" }],
      ]
    }
  }
}

# ---------------------------------------------------------------------------
# Unattributed traffic
# ---------------------------------------------------------------------------

# A call without a project header lands in the default project, where no owner
# can be named. Any inference there means a caller skipped its project.
resource "aws_cloudwatch_metric_alarm" "unattributed" {
  alarm_name          = "bedrock-mantle-unattributed-${local.region}"
  alarm_description   = "Bedrock Mantle inference in the default project. These tokens cannot be attributed to a caller."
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
      condition     = length(distinct(values(local.project_ids))) == length(local.project_ids)
      error_message = "Each project ID may belong to one owner only. A shared project cannot attribute tokens."
    }

    precondition {
      condition     = !contains(values(local.project_ids), "default")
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
  dashboard_body = jsonencode({ widgets = concat(local.dashboard_widgets, [local.unattributed_widget]) })
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "project_arns" {
  description = "Mantle project ARN per owner."
  value       = local.project_arns
}

output "caller_policies" {
  description = "IAM policy JSON per owner. Attach each one to that owner's principals; the module attaches nothing."
  value       = local.caller_policies
}

output "shared_role_policy" {
  description = "IAM policy JSON for a role shared by the owners that have a session_name, or null when none has one. Attach it to the shared role, or as a customer managed policy of the permission set. Each owner may call Mantle only in its own project, and any other session on the role not at all."
  value       = local.shared_role_policy
}

output "owners_by_project_id" {
  description = "Owner name and principal ARNs per Mantle project ID, for joining the token metrics to callers."
  value       = { for project_id, owners in local.owners_grouped_by_project_id : project_id => { owner = owners[0], principal_arns = var.projects[owners[0]].principal_arns } }
}

output "unattributed_alarm_arn" {
  description = "ARN of the default-project alarm."
  value       = aws_cloudwatch_metric_alarm.unattributed.arn
}

output "dashboard_name" {
  description = "Dashboard name, or null without the dashboard."
  value       = var.create_dashboard ? aws_cloudwatch_dashboard.this[0].dashboard_name : null
}
