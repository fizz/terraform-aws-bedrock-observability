# Plan-only tests with mocked providers. Run from modules/mantle-projects.

mock_provider "aws" {
  override_during = plan
}

mock_provider "awscc" {
  override_during = plan

  mock_resource "awscc_bedrockmantle_project" {
    defaults = {
      project_id = "proj_mocked"
      arn        = "arn:aws:bedrock-mantle:us-east-1:111122223333:project/proj_mocked"
    }
  }
}

run "one_project_and_parameter_per_owner" {
  command = plan

  variables {
    owners = ["alice", "bob"]
  }

  assert {
    condition     = awscc_bedrockmantle_project.this["alice"].name == "owner-alice"
    error_message = "Project names must be the prefix followed by the owner."
  }

  assert {
    condition     = aws_ssm_parameter.project_id["bob"].name == "/bedrock-mantle/projects/bob"
    error_message = "The parameter path must match the runbook's."
  }

  assert {
    condition     = aws_ssm_parameter.project_id["bob"].value == "proj_mocked"
    error_message = "The parameter must hold the project ID."
  }

  assert {
    condition     = contains([for tag in awscc_bedrockmantle_project.this["alice"].tags : tag.value if tag.key == "Owner"], "alice")
    error_message = "Each project must carry an Owner tag."
  }
}

run "bad_owner_name_rejected" {
  command = plan

  variables {
    owners = ["Alice Smith"]
  }

  expect_failures = [var.owners]
}
