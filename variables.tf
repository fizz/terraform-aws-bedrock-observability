variable "log_group_name" {
  description = "Name of the CloudWatch log group that receives Bedrock invocation records."
  type        = string
  default     = "/aws/bedrock/invocations"
}

variable "log_retention_days" {
  description = "Retention in days for the invocation log group."
  type        = number
  default     = 365
}

variable "deliver_content" {
  description = "When true, prompt and response bodies are logged. When false, only metadata is logged, which is enough for attribution."
  type        = bool
  default     = false
}

variable "kms_key_arn" {
  description = "ARN of an existing KMS key for the log group. Null makes the module create a key."
  type        = string
  default     = null
}

variable "role_propagation_wait" {
  description = "Duration to wait after the delivery role and its policy exist before logging is enabled."
  type        = string
  default     = "20s"
}

variable "create_data_events_trail" {
  description = "Whether to create the Bedrock data-events trail. Set to true in only one stack per account."
  type        = bool
  default     = true
}

variable "trail_name" {
  description = "Name of the data-events trail."
  type        = string
  default     = "bedrock-data-events"
}

variable "trail_bucket_name" {
  description = "Name of the trail bucket. Null means bedrock-data-events-<account_id>-<region>."
  type        = string
  default     = null
}

variable "trail_resource_types" {
  description = "Data-event resource types that the trail records."
  type        = list(string)
  default = [
    "AWS::BedrockMantle::Project",
    "AWS::Bedrock::Model",
    "AWS::Bedrock::AsyncInvoke",
  ]
}

variable "large_data_bucket_name" {
  description = "S3 bucket for oversized bodies and image output. Used only when deliver_content is true. Null means those bodies are not delivered."
  type        = string
  default     = null
}

variable "large_data_key_prefix" {
  description = "Key prefix inside the large-data bucket."
  type        = string
  default     = "bedrock-invocations/"
}

variable "trail_retention_days" {
  description = "Days before trail log files expire from the trail bucket."
  type        = number
  default     = 365
}

variable "trail_to_cloudwatch_logs" {
  description = "Also deliver the data-events trail to CloudWatch Logs, with saved queries that list Mantle callers. Log ingestion is billed per GB."
  type        = bool
  default     = false
}

variable "trail_log_group_name" {
  description = "Name of the trail's log group."
  type        = string
  default     = "/aws/cloudtrail/bedrock-data-events"
}

variable "trail_log_retention_days" {
  description = "Retention in days for the trail's log group."
  type        = number
  default     = 90
}

variable "create_mantle_attribution" {
  description = "Create the Mantle attribution resources: an alarm on traffic in the default project, caller policy outputs, and an optional dashboard. Set to true in only one stack per account and Region."
  type        = bool
  default     = true
}

variable "mantle_projects" {
  description = "Mantle callers per owner, as in the mantle-attribution submodule. project_ids maps a Region to a project ID; a Region left out is read from Parameter Store in that Region. A session_name puts the owner in mantle_shared_role_policy."
  type = map(object({
    project_ids    = optional(map(string), {})
    session_name   = optional(string)
    principal_arns = list(string)
  }))
  default = {}
}

variable "mantle_regions" {
  description = "Regions where Mantle owners have projects: the runbook makes them there, and the alarms and dashboard watch them. Null means the provider's Region only. The caller policies hold in every Region either way."
  type        = list(string)
  default     = null
}

variable "mantle_owner_tag_key" {
  description = "Tag key that names a Mantle project's owner. The caller policies allow inference only in projects where it names the caller."
  type        = string
  default     = "BedrockMantleOwner"
}

variable "mantle_project_parameter_prefix" {
  description = "Parameter Store path that holds one Mantle project ID per owner."
  type        = string
  default     = "/bedrock-mantle/projects"
}

variable "mantle_unattributed_alarm_actions" {
  description = "Alarm actions for Mantle traffic in the default project."
  type        = list(string)
  default     = []
}

variable "create_mantle_dashboard" {
  description = "Create a CloudWatch dashboard of Mantle tokens per project."
  type        = bool
  default     = false
}

variable "create_mantle_project_runbook" {
  description = "Create the SSM Automation runbook that creates one Mantle project per owner. Needed in GovCloud, where Terraform cannot create projects. Set to true in only one stack per account and Region."
  type        = bool
  default     = false
}

variable "mantle_project_owners" {
  description = "Owners the runbook makes a project for on apply, through one State Manager association each. Needs create_mantle_project_runbook."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to every taggable resource in every submodule."
  type        = map(string)
  default     = {}
}
