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

  mock_data "aws_ssm_parameters_by_path" {
    defaults = {
      names  = ["/bedrock-mantle/projects/bob"]
      values = ["proj_fromparameterstore"]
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

run "mantle_caller_policy_fences_by_owner_tag" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_ids = { "us-east-1" = "proj_alice" }, principal_arns = ["arn:aws:iam::111122223333:role/alice"] }
      bob   = { principal_arns = ["arn:aws:iam::111122223333:role/bob"] }
    }
  }

  assert {
    condition = (
      jsondecode(output.caller_policies["alice"]).Statement[0].Effect == "Deny" &&
      jsondecode(output.caller_policies["alice"]).Statement[0].Resource == "*" &&
      jsondecode(output.caller_policies["alice"]).Statement[0].Condition.StringNotEquals["aws:ResourceTag/BedrockMantleOwner"] == "alice"
    )
    error_message = "Alice's policy must deny inference in any project, in any Region, not tagged with her name."
  }

  assert {
    condition     = !strcontains(output.caller_policies["alice"], "us-east-1") && !strcontains(output.caller_policies["alice"], "NotResource")
    error_message = "The caller policy must not name a Region or a project ARN."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(output.caller_policies["alice"]).Statement :
      statement.Effect == "Deny" &&
      contains(statement.Action, "bedrock-mantle:TagResource") &&
      contains(statement.Action, "bedrock-mantle:UntagResource") &&
      contains(statement.Action, "bedrock-mantle:CreateProject") &&
      statement.Condition["ForAnyValue:StringEquals"]["aws:TagKeys"][0] == "BedrockMantleOwner"
    ])
    error_message = "A caller must not set or remove the owner tag."
  }

  assert {
    condition     = output.project_arns["bob"]["us-east-1"] == "arn:aws:bedrock-mantle:us-east-1:111122223333:project/proj_fromparameterstore"
    error_message = "A Region without a project ID must read it from Parameter Store."
  }

  assert {
    condition     = aws_cloudwatch_metric_alarm.unattributed["us-east-1"].dimensions["Project"] == "default"
    error_message = "The unattributed alarm must watch the default project."
  }
}

run "mantle_attribution_many_regions" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    regions = ["us-gov-east-1", "us-gov-west-1"]
    projects = {
      alice = { project_ids = { "us-gov-east-1" = "proj_alice_east", "us-gov-west-1" = "proj_alice_west" }, principal_arns = [] }
    }
  }

  assert {
    condition     = length(aws_cloudwatch_metric_alarm.unattributed) == 2 && aws_cloudwatch_metric_alarm.unattributed["us-gov-west-1"].region == "us-gov-west-1"
    error_message = "One unattributed alarm per Region, in that Region."
  }

  assert {
    condition     = output.project_ids["alice"]["us-gov-west-1"] == "proj_alice_west" && length(output.owners_by_project_id) == 2
    error_message = "Each Region's project maps back to its owner."
  }

  assert {
    condition     = output.owners_by_project_id["proj_alice_west"].region == "us-gov-west-1"
    error_message = "The join output names the project's Region."
  }
}

run "mantle_owner_without_project_yet" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      carol = { principal_arns = [] }
    }
  }

  assert {
    condition     = jsondecode(output.caller_policies["carol"]).Statement[0].Condition.StringNotEquals["aws:ResourceTag/BedrockMantleOwner"] == "carol"
    error_message = "An owner whose project does not exist yet still gets the fence, so one apply is enough."
  }

  assert {
    condition     = length(output.owners_by_project_id) == 0 && length(output.project_ids["carol"]) == 0
    error_message = "An owner with no stored project ID is left out of the join until its project exists."
  }
}

run "mantle_custom_owner_tag_key" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    owner_tag_key = "team:owner"
    projects = {
      alice = { project_ids = { "us-east-1" = "proj_alice" }, principal_arns = [] }
    }
  }

  assert {
    condition     = jsondecode(output.caller_policies["alice"]).Statement[0].Condition.StringNotEquals["aws:ResourceTag/team:owner"] == "alice"
    error_message = "The fence must match the configured tag key."
  }
}

run "mantle_shared_project_rejected" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_ids = { "us-east-1" = "proj_same" }, principal_arns = [] }
      bob   = { project_ids = { "us-east-1" = "proj_same" }, principal_arns = [] }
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
      alice = { project_ids = { "us-east-1" = "default" }, principal_arns = [] }
    }
  }

  expect_failures = [var.projects]
}

run "mantle_bad_owner_name_rejected" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      "Alice Smith" = { principal_arns = [] }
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
    error_message = "The runbook role must trust only automation executions in this account."
  }

  assert {
    condition = alltrue([
      for action in ["bedrock-mantle:ListProjects", "bedrock-mantle:CreateProject", "bedrock-mantle:UpdateProject", "bedrock-mantle:TagResource", "bedrock-mantle:ListTagsForResource"] :
      contains(jsondecode(aws_iam_role_policy.automation.policy).Statement[0].Action, action)
    ])
    error_message = "The runbook role needs to list, create and tag projects."
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.automation.policy).Statement[1].Resource == ["arn:aws:ssm:us-east-1:111122223333:parameter/bedrock-mantle/projects/*"]
    error_message = "The runbook may write only under the project parameter prefix."
  }

  assert {
    condition     = yamldecode(aws_ssm_document.this["us-east-1"].content).mainSteps[0].action == "aws:executeScript"
    error_message = "The runbook must run a script step, not a Lambda."
  }

  assert {
    condition     = yamldecode(aws_ssm_document.this["us-east-1"].content).mainSteps[0].inputs.InputPayload.OwnerTagKey == "BedrockMantleOwner"
    error_message = "The runbook must tag projects with the owner tag key."
  }
}

run "mantle_project_runbook_many_regions" {
  command = plan

  module {
    source = "./modules/mantle-project-runbook"
  }

  variables {
    regions = ["us-gov-east-1", "us-gov-west-1"]
    owners  = ["alice", "bob"]
  }

  assert {
    condition     = length(aws_ssm_document.this) == 2 && aws_ssm_document.this["us-gov-west-1"].region == "us-gov-west-1"
    error_message = "One runbook per Region, in that Region."
  }

  assert {
    condition     = length(aws_ssm_association.owner) == 4 && aws_ssm_association.owner["alice@us-gov-west-1"].region == "us-gov-west-1"
    error_message = "One association per owner in each Region."
  }

  assert {
    condition     = length(jsondecode(aws_iam_role_policy.automation.policy).Statement[0].Resource) == 2
    error_message = "The one role may manage projects in each listed Region."
  }
}

run "mantle_shared_role_policy" {
  command = plan

  module {
    source = "./modules/mantle-attribution"
  }

  variables {
    projects = {
      alice = { project_ids = { "us-east-1" = "proj_alice" }, session_name = "alice", principal_arns = [] }
      bob   = { project_ids = { "us-east-1" = "proj_bob" }, session_name = "bob", principal_arns = [] }
      batch = { project_ids = { "us-east-1" = "proj_batch" }, principal_arns = ["arn:aws:iam::111122223333:role/batch"] }
    }
  }

  assert {
    condition     = length(jsondecode(output.shared_role_policy).Statement) == 4
    error_message = "One Deny per owner with a session name, one for every other session, and one guarding the owner tag."
  }

  assert {
    condition = anytrue([
      for statement in jsondecode(output.shared_role_policy).Statement :
      statement.Effect == "Deny" &&
      try(statement.Resource, "") == "*" &&
      try(statement.Condition.StringLike["aws:userid"], "") == "*:alice" &&
      try(statement.Condition.StringNotEquals["aws:ResourceTag/BedrockMantleOwner"], "") == "alice"
    ])
    error_message = "Alice's session must be denied inference in any project not tagged with her name."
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
    condition     = !strcontains(output.shared_role_policy, "batch")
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
      batch = { project_ids = { "us-east-1" = "proj_batch" }, principal_arns = [] }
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
      alice  = { project_ids = { "us-east-1" = "proj_alice" }, session_name = "alice", principal_arns = [] }
      alice2 = { project_ids = { "us-east-1" = "proj_alice2" }, session_name = "alice", principal_arns = [] }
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
    condition     = aws_ssm_association.owner["alice@us-east-1"].parameters["Owner"] == "alice" && aws_ssm_association.owner["alice@us-east-1"].name == "BedrockMantleEnsureProject"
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
