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

  trail_name                 = var.trail_name
  bucket_name                = var.trail_bucket_name
  resource_types             = var.trail_resource_types
  retention_days             = var.trail_retention_days
  deliver_to_cloudwatch_logs = var.trail_to_cloudwatch_logs
  log_group_name             = var.trail_log_group_name
  log_retention_days         = var.trail_log_retention_days
  tags                       = var.tags
}

module "mantle_attribution" {
  source = "./modules/mantle-attribution"
  count  = var.create_mantle_attribution ? 1 : 0

  projects                   = var.mantle_projects
  regions                    = var.mantle_regions
  owner_tag_key              = var.mantle_owner_tag_key
  project_parameter_prefix   = var.mantle_project_parameter_prefix
  unattributed_alarm_actions = var.mantle_unattributed_alarm_actions
  create_dashboard           = var.create_mantle_dashboard
  tags                       = var.tags
}

module "mantle_project_runbook" {
  source = "./modules/mantle-project-runbook"
  count  = var.create_mantle_project_runbook ? 1 : 0

  parameter_prefix = var.mantle_project_parameter_prefix
  owners           = var.mantle_project_owners
  regions          = var.mantle_regions
  owner_tag_key    = var.mantle_owner_tag_key
  tags             = var.tags
}
