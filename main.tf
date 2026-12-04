module "invocation_logging" {
  source = "./modules/invocation-logging"

  log_group_name         = var.log_group_name
  retention_days         = var.log_retention_days
  deliver_content        = var.deliver_content
  kms_key_arn            = var.kms_key_arn
  role_propagation_wait  = var.role_propagation_wait
  large_data_bucket_name = var.large_data_bucket_name
  large_data_key_prefix  = var.large_data_key_prefix
  tags                   = var.tags
}

module "data_events_trail" {
  source = "./modules/data-events-trail"
  count  = var.create_data_events_trail ? 1 : 0

  trail_name     = var.trail_name
  bucket_name    = var.trail_bucket_name
  resource_types = var.trail_resource_types
  retention_days = var.trail_retention_days
  tags           = var.tags
}
