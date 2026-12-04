# Plan-only tests with mocked providers. No credentials or account needed.

mock_provider "aws" {
  override_during = plan

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
      arn        = "arn:aws:iam::111122223333:user/test"
      user_id    = "AIDATESTUSER"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111122223333:role/bedrock-invocation-logging-us-east-1"
    }
  }

  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:111122223333:key/11111111-2222-3333-4444-555555555555"
    }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:111122223333:log-group:/aws/bedrock/invocations"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::bedrock-data-events-111122223333-us-east-1"
    }
  }

  mock_data "aws_ssm_parameter" {
    defaults = {
      insecure_value = "proj_fromparameterstore"
    }
  }
}

mock_provider "time" {}

run "metadata_only_by_default" {
  command = plan

  module {
    source = "./modules/invocation-logging"
  }

  assert {
    condition     = output.log_group_name == "/aws/bedrock/invocations"
    error_message = "The default log group name must be /aws/bedrock/invocations."
  }

  assert {
    condition = alltrue([
      aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].text_data_delivery_enabled == false,
      aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].image_data_delivery_enabled == false,
      aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].embedding_data_delivery_enabled == false,
      aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].video_data_delivery_enabled == false,
    ])
    error_message = "All four content delivery flags must be false by default."
  }

  assert {
    condition     = strcontains(aws_kms_key.logs[0].policy, "arn:aws:logs:us-east-1:111122223333:log-group:/aws/bedrock/invocations")
    error_message = "The key policy must name the invocation log group ARN."
  }

  assert {
    condition     = strcontains(aws_iam_role.delivery.assume_role_policy, "arn:aws:bedrock:us-east-1:111122223333:*")
    error_message = "The trust policy must scope aws:SourceArn to Bedrock in this account and Region."
  }

  assert {
    condition     = length(aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].cloudwatch_config[0].large_data_delivery_s3_config) == 0
    error_message = "No large-data S3 block may exist by default."
  }
}

run "content_when_asked" {
  command = plan

  module {
    source = "./modules/invocation-logging"
  }

  variables {
    deliver_content = true
  }

  assert {
    condition     = aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].text_data_delivery_enabled == true
    error_message = "Text delivery must be on when deliver_content is true."
  }
}

run "large_bodies_to_s3_when_asked" {
  command = plan

  module {
    source = "./modules/invocation-logging"
  }

  variables {
    deliver_content        = true
    large_data_bucket_name = "my-bedrock-bodies"
  }

  assert {
    condition     = aws_bedrock_model_invocation_logging_configuration.this.logging_config[0].cloudwatch_config[0].large_data_delivery_s3_config[0].bucket_name == "my-bedrock-bodies"
    error_message = "The large-data block must name the supplied bucket."
  }

  assert {
    condition     = strcontains(aws_iam_role_policy.delivery.policy, "arn:aws:s3:::my-bedrock-bodies/bedrock-invocations/*")
    error_message = "The inline policy must allow PutObject on the large-data prefix."
  }
}

run "trail_records_data_events_for_mantle_and_model" {
  command = plan

  module {
    source = "./modules/data-events-trail"
  }

  assert {
    condition     = aws_cloudtrail.this.is_multi_region_trail && aws_cloudtrail.this.include_global_service_events
    error_message = "The trail must be multi-Region and include global service events."
  }

  assert {
    condition     = length(aws_cloudtrail.this.advanced_event_selector) == 3
    error_message = "There must be exactly three advanced event selectors."
  }

  assert {
    condition = alltrue([
      for selector in aws_cloudtrail.this.advanced_event_selector : (
        length([for field_selector in selector.field_selector : field_selector if field_selector.field == "resources.type"]) == 1 &&
        alltrue([for field_selector in selector.field_selector : length(field_selector.equals) == 1 if field_selector.field == "resources.type"])
      )
    ])
    error_message = "Each selector must have exactly one resources.type field selector holding exactly one value."
  }

  assert {
    condition = length(setsubtract(
      ["AWS::BedrockMantle::Project", "AWS::Bedrock::Model", "AWS::Bedrock::AsyncInvoke"],
      flatten([
        for selector in aws_cloudtrail.this.advanced_event_selector : [
          for field_selector in selector.field_selector : tolist(field_selector.equals) if field_selector.field == "resources.type"
        ]
      ])
    )) == 0
    error_message = "The selectors must cover all three default resource types."
  }

  assert {
    condition = alltrue(flatten([
      for selector in aws_cloudtrail.this.advanced_event_selector : [
        for field_selector in selector.field_selector : tolist(field_selector.equals) == tolist(["Data"]) if field_selector.field == "eventCategory"
      ]
    ]))
    error_message = "Every eventCategory field selector must equal exactly [\"Data\"]."
  }

  assert {
    condition     = strcontains(aws_s3_bucket_policy.trail.policy, "arn:aws:cloudtrail:us-east-1:111122223333:trail/bedrock-data-events")
    error_message = "The bucket policy must name the computed trail ARN."
  }
}

run "no_trail_when_disabled" {
  command = plan

  variables {
    create_data_events_trail = false
  }

  assert {
    condition     = length(module.data_events_trail) == 0
    error_message = "The trail module must not be instantiated when disabled."
  }

  assert {
    condition     = output.trail_arn == null
    error_message = "trail_arn must be null when the trail is disabled."
  }
}

run "own_kms_key" {
  command = plan

  module {
    source = "./modules/invocation-logging"
  }

  variables {
    kms_key_arn = "arn:aws:kms:us-east-1:111122223333:key/mine"
  }

  assert {
    condition     = length(aws_kms_key.logs) == 0
    error_message = "No key may be created when one is supplied."
  }

  assert {
    condition     = aws_cloudwatch_log_group.invocations.kms_key_id == "arn:aws:kms:us-east-1:111122223333:key/mine"
    error_message = "The log group must use the supplied key."
  }
}

run "trail_to_cloudwatch_logs_when_asked" {
  command = plan

  module {
    source = "./modules/data-events-trail"
  }

  variables {
    deliver_to_cloudwatch_logs = true
  }

  assert {
    condition     = endswith(aws_cloudtrail.this.cloud_watch_logs_group_arn, ":*")
    error_message = "The trail must deliver to the log group ARN with the :* stream suffix."
  }

  assert {
    condition     = strcontains(aws_iam_role.trail_logs[0].assume_role_policy, "arn:aws:cloudtrail:us-east-1:111122223333:trail/bedrock-data-events")
    error_message = "The delivery role's trust policy must name the trail."
  }

  assert {
    condition     = strcontains(aws_cloudwatch_query_definition.mantle_inferences[0].query_string, "eventName = \"CreateInference\"")
    error_message = "The saved query must select CreateInference."
  }
}

run "trail_without_logs_by_default" {
  command = plan

  module {
    source = "./modules/data-events-trail"
  }

  assert {
    condition     = length(aws_cloudwatch_log_group.trail) == 0 && aws_cloudtrail.this.cloud_watch_logs_group_arn == null
    error_message = "No log group and no Logs delivery by default."
  }
}

run "mantle_caller_policy_denies_other_projects" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_id = "proj_alice", principal_arns = ["arn:aws:iam::111122223333:role/alice"] }
      bob   = { principal_arns = ["arn:aws:iam::111122223333:role/bob"] }
    }
  }

  assert {
    condition     = jsondecode(output.caller_policies["alice"]).Statement[0].NotResource[0] == "arn:aws:bedrock-mantle:us-east-1:111122223333:project/proj_alice"
    error_message = "Alice's policy must deny inference outside her own project."
  }

  assert {
    condition     = jsondecode(output.caller_policies["alice"]).Statement[0].Effect == "Deny"
    error_message = "The caller policy must be a Deny."
  }

  assert {
    condition     = output.project_arns["bob"] == "arn:aws:bedrock-mantle:us-east-1:111122223333:project/proj_fromparameterstore"
    error_message = "An owner without project_id must read it from Parameter Store."
  }

  assert {
    condition     = aws_cloudwatch_metric_alarm.unattributed.dimensions["Project"] == "default"
    error_message = "The unattributed alarm must watch the default project."
  }
}

run "mantle_shared_project_rejected" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_id = "proj_same", principal_arns = [] }
      bob   = { project_id = "proj_same", principal_arns = [] }
    }
  }

  expect_failures = [aws_cloudwatch_metric_alarm.unattributed]
}

run "mantle_default_project_rejected" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_id = "default", principal_arns = [] }
    }
  }

  expect_failures = [var.projects]
}

run "mantle_project_runbook" {
  command = plan

  module {
    source = "./modules/mantle-project-runbook"
  }

  assert {
    condition     = strcontains(aws_iam_role.automation.assume_role_policy, "arn:aws:ssm:us-east-1:111122223333:automation-execution/*")
    error_message = "The runbook role must trust only automation executions in this account and Region."
  }

  assert {
    condition = alltrue([
      for action in ["bedrock-mantle:ListProjects", "bedrock-mantle:CreateProject", "bedrock-mantle:ListTagsForResource"] :
      contains(jsondecode(aws_iam_role_policy.automation.policy).Statement[0].Action, action)
    ])
    error_message = "The runbook role needs ListProjects, CreateProject and ListTagsForResource."
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.automation.policy).Statement[1].Resource == "arn:aws:ssm:us-east-1:111122223333:parameter/bedrock-mantle/projects/*"
    error_message = "The runbook may write only under the project parameter prefix."
  }

  assert {
    condition     = yamldecode(aws_ssm_document.this.content).mainSteps[0].action == "aws:executeScript"
    error_message = "The runbook must run a script step, not a Lambda."
  }
}

run "mantle_shared_role_policy" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_id = "proj_alice", session_name = "alice", principal_arns = [] }
      bob   = { project_id = "proj_bob", session_name = "bob", principal_arns = [] }
      batch = { project_id = "proj_batch", principal_arns = ["arn:aws:iam::111122223333:role/batch"] }
    }
  }

  assert {
    condition     = length(jsondecode(output.shared_role_policy).Statement) == 3
    error_message = "One Deny per owner with a session name, and one for every other session."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(output.shared_role_policy).Statement :
      statement.Effect == "Deny" &&
      try(statement.NotResource[0], "") == "arn:aws:bedrock-mantle:us-east-1:111122223333:project/proj_alice" &&
      try(statement.Condition.StringLike["aws:userid"], "") == "*:alice"
    ])
    error_message = "Alice's session must be denied inference outside her own project."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(output.shared_role_policy).Statement :
      statement.Effect == "Deny" &&
      try(statement.Resource, "") == "*" &&
      try(jsonencode(sort(statement.Condition.StringNotLike["aws:userid"])), "") == jsonencode(["*:alice", "*:bob"])
    ])
    error_message = "A session with no project must be denied Mantle inference."
  }

  assert {
    condition     = !strcontains(output.shared_role_policy, "proj_batch")
    error_message = "An owner without a session name has its own role and stays out of the shared policy."
  }
}

run "mantle_shared_role_policy_null_without_sessions" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      batch = { project_id = "proj_batch", principal_arns = [] }
    }
  }

  assert {
    condition     = output.shared_role_policy == null
    error_message = "No owner with a session name means no shared-role policy."
  }
}

run "mantle_duplicate_session_rejected" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice  = { project_id = "proj_alice", session_name = "alice", principal_arns = [] }
      alice2 = { project_id = "proj_alice2", session_name = "alice", principal_arns = [] }
    }
  }

  expect_failures = [var.projects]
}

run "mantle_project_runbook_owners" {
  command = plan

  module {
    source = "./modules/mantle-project-runbook"
  }

  variables {
    owners = ["alice", "bob"]
  }

  assert {
    condition     = length(aws_ssm_association.owner) == 2
    error_message = "One association per owner runs the runbook on apply."
  }

  assert {
    condition     = aws_ssm_association.owner["alice"].parameters["Owner"] == "alice" && aws_ssm_association.owner["alice"].name == "BedrockMantleEnsureProject"
    error_message = "The association runs the runbook with the owner's name."
  }
}

run "mantle_project_runbook_bad_owner_rejected" {
  command = plan

  module {
    source = "./modules/mantle-project-runbook"
  }

  variables {
    owners = ["Alice Smith"]
  }

  expect_failures = [var.owners]
}

run "root_mantle_defaults" {
  command = plan

  assert {
    condition     = length(module.mantle_attribution) == 1 && length(module.mantle_project_runbook) == 0
    error_message = "Attribution is on by default; the runbook is opt-in."
  }
}
