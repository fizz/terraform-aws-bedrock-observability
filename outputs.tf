output "log_group_name" {
  description = "Name of the invocation log group."
  value       = module.invocation_logging.log_group_name
}

output "log_group_arn" {
  description = "ARN of the invocation log group."
  value       = module.invocation_logging.log_group_arn
}

output "delivery_role_arn" {
  description = "ARN of the role that Bedrock assumes to write invocation records."
  value       = module.invocation_logging.delivery_role_arn
}

output "trail_arn" {
  description = "ARN of the data-events trail, or null when the trail is not created."
  value       = one(module.data_events_trail[*].trail_arn)
}

output "trail_bucket_name" {
  description = "Name of the trail bucket, or null when the trail is not created."
  value       = one(module.data_events_trail[*].bucket_name)
}

output "trail_log_group_name" {
  description = "Name of the trail's log group, or null without CloudWatch Logs delivery."
  value       = one(module.data_events_trail[*].log_group_name)
}

output "mantle_caller_policies" {
  description = "IAM policy JSON per Mantle owner. Attach each to that owner's principals."
  value       = one(module.mantle_attribution[*].caller_policies)
}

output "mantle_shared_role_policy" {
  description = "IAM policy JSON for a role shared by the Mantle owners that have a session_name, or null."
  value       = one(module.mantle_attribution[*].shared_role_policy)
}

output "mantle_owners_by_project_id" {
  description = "Owner and principal ARNs per Mantle project ID."
  value       = one(module.mantle_attribution[*].owners_by_project_id)
}

output "mantle_unattributed_alarm_arns" {
  description = "ARN of the alarm on Mantle traffic in the default project, per Region."
  value       = one(module.mantle_attribution[*].unattributed_alarm_arns)
}

output "mantle_project_ids" {
  description = "Mantle project ID per owner, then per Region."
  value       = one(module.mantle_attribution[*].project_ids)
}

output "mantle_project_runbook_name" {
  description = "Name of the Mantle project runbook, or null when it is not created."
  value       = one(module.mantle_project_runbook[*].document_name)
}

output "kms_key_arn" {
  description = "ARN of the KMS key that encrypts the log group, supplied or created."
  value       = module.invocation_logging.kms_key_arn
}
