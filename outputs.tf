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

output "kms_key_arn" {
  description = "ARN of the KMS key that encrypts the log group, supplied or created."
  value       = module.invocation_logging.kms_key_arn
}
