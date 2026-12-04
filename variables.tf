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

variable "tags" {
  description = "Tags applied to every taggable resource in both submodules."
  type        = map(string)
  default     = {}
}
