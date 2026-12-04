# terraform-aws-bedrock-observability

This module records who uses Amazon Bedrock. It ties each call to the IAM principal that made it.

It does three things:

1. It turns on Bedrock model invocation logging in the provider's Region. Records go to an encrypted CloudWatch Logs log group. Two saved Logs Insights queries summarize token use per caller.
2. It can create one multi-Region CloudTrail trail. The trail records only the Bedrock data events that invocation logging cannot see. It writes to its own hardened S3 bucket, and optionally to CloudWatch Logs.
3. It attributes Bedrock Mantle (the OpenAI-compatible endpoint) tokens to callers, through one Mantle project per caller. See [Mantle attribution](#mantle-attribution).

The module attaches no permissions to Bedrock callers. It outputs one optional Deny policy per Mantle caller, which you attach.

## Why

Cost Explorer shows Bedrock spend by model and by account. It does not show the principal that made the call. Invocation logging and CloudTrail are the records that name the caller.

Invocation logging writes one record per bedrock-runtime call. Each record has the principal ARN, the model, the executing Region and the token counts. The two saved queries turn these records into an attribution report.

## Usage

```hcl
provider "aws" {
  region = "us-east-1"
}

module "bedrock_observability" {
  source  = "fizz/bedrock-observability/aws"
  version = "~> 1.0"
}

# Logging in a second Region. The trail is already multi-Region, so this
# call adds logging only.
provider "aws" {
  alias  = "us_west_2"
  region = "us-west-2"
}

module "bedrock_logging_us_west_2" {
  source  = "fizz/bedrock-observability/aws//modules/invocation-logging"
  version = "~> 1.0"

  providers = {
    aws = aws.us_west_2
  }
}
```

Create the trail in one stack per account. In every other stack, set `create_data_events_trail = false`.

## Coverage

| API | Recorded by | Token counts |
|---|---|---|
| InvokeModel, InvokeModelWithResponseStream, Converse, ConverseStream | Invocation logging. These are also CloudTrail management events, so an existing account trail already names their callers. | Yes, in the log |
| bedrock-mantle inference (CreateInference) | Data-events trail (`AWS::BedrockMantle::Project`): caller, model, service tier, project | Not in the event. `AWS/BedrockMantle` metrics give them per project and model, so one project per caller names the caller. See [Mantle attribution](#mantle-attribution). |
| InvokeModelWithBidirectionalStream | Data-events trail (`AWS::Bedrock::Model`) | No |
| StartAsyncInvoke, GetAsyncInvoke | Data-events trail (`AWS::Bedrock::Model`, `AWS::Bedrock::AsyncInvoke`) | No |

The trail records data events only. Management events stay with your existing trail.

## Saved queries

Both queries read only the invocation log group. The `bedrock/` prefix puts them in one folder in the console.

- `bedrock/tokens-by-caller-and-model` groups by caller ARN and model ID.
- `bedrock/calls-by-caller-per-day` groups by day and caller ARN.

Each query reports `calls`, `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens` and `price_weighted_tokens`.

The weighted figure is input + 5 x output + 0.1 x cache read + 1.25 x cache write. These ratios match Anthropic model pricing on Bedrock. The figure is not dollars, but the ranking follows the bill.

## Mantle attribution

Bedrock Mantle splits the record in two:

- The CloudTrail `CreateInference` data event names the caller (`userIdentity.arn`, and `userIdentity.onBehalfOf` for IAM Identity Center users), the model, the service tier and the project. It carries no token counts.
- The `AWS/BedrockMantle` CloudWatch metrics carry `InputTokens` and `OutputTokens` by `Project` and `Model`. They do not name the caller.

The project is the join key. A call names its project in the `OpenAI-Project` header. A call without the header lands in the project `default`, where no caller can be named. So the module works like this:

1. Each caller gets one project in each Region in `mantle_regions`. The project carries the tag `BedrockMantleOwner = <owner>`. The `mantle-project-runbook` submodule creates the projects with an SSM Automation runbook (every partition, GovCloud included). The `mantle-projects` submodule creates them with Terraform (commercial Regions). Both write the project ID to Parameter Store at `/bedrock-mantle/projects/<owner>` in the project's Region.
2. `mantle_projects` lists the owners. A Region missing from an owner's `project_ids` is read from Parameter Store in that Region.
3. The `mantle_caller_policies` output holds one Deny per owner. It denies `bedrock-mantle:CreateInference` in any project, in any Region, unless the project's owner tag names that owner. Attach it to the owner's principals. A Deny wins over any Allow, so the owner's calls can only land in the owner's projects. An untagged project, `default` included, fails the condition, so the fence fails closed.
   The same policy denies `CreateProject`, `TagResource` and `UntagResource` with the owner tag key. Only the runbook role sets the tag, so no caller can claim another owner's project.
   When several owners share one role, such as the users of one IAM Identity Center permission set, give each owner a `session_name` and attach `mantle_shared_role_policy` to the role instead. Each owner's Deny applies only to sessions whose `aws:userid` ends in `:<session_name>`. One more Deny stops every other session on the role, so a user with no project cannot call Mantle. Identity Center sets the session name to the user name.
4. An alarm in each Region fires on any inference in the `default` project. That traffic is unattributed.
5. An optional dashboard shows tokens per owner, Region and model.

The policies name no Region and no project ID. Adding a Region means adding it to `mantle_regions`; the policies do not change.

```hcl
module "bedrock_observability" {
  source  = "fizz/bedrock-observability/aws"
  version = "~> 2.0"

  create_mantle_project_runbook = true # GovCloud: Terraform cannot create projects there
  trail_to_cloudwatch_logs      = true

  mantle_regions        = ["us-gov-east-1", "us-gov-west-1"]
  mantle_project_owners = ["alice"]
  mantle_projects = {
    alice = { principal_arns = ["arn:aws:iam::111122223333:role/alice"] } # IDs from Parameter Store
  }
}
```

`mantle_project_owners` makes the apply create the projects: one State Manager association per owner and Region runs the runbook once. One apply is enough. The policies need no project ID, and an owner whose project does not exist yet joins the alarm and the dashboard on the next plan. To run the runbook by hand instead:

```sh
aws ssm start-automation-execution --region us-gov-west-1 --document-name BedrockMantleEnsureProject --parameters Owner=alice
```

The runbook is idempotent. It reuses an active project named `owner-<owner>`, and creates one only when none exists. It adds the owner tag to a project that lacks it. It runs as one global role, which may list, create and tag projects in the listed Regions and write only under the parameter prefix. There is no Lambda function.

`mantle_unattributed_alarm_actions` go to every Region's alarm. An SNS action must be in the alarm's Region, so with several Regions call the `mantle-attribution` submodule once per Region instead, or leave the actions empty.

`mantle-projects` needs the `hashicorp/awscc` provider, so the root module does not call it. The awscc provider has no per-resource Region, so call it once per Region with an aliased provider:

```hcl
module "mantle_projects" {
  source  = "fizz/bedrock-observability/aws//modules/mantle-projects"
  version = "~> 2.0"

  owners = ["alice", "bob"]
}
```

With `trail_to_cloudwatch_logs = true`, two saved queries read the trail's log group:

- `bedrock/mantle-inferences-by-caller` lists each call with its caller, Identity Center user, project, model, service tier and whether it used a Bedrock API key.
- `bedrock/mantle-calls-per-caller-project-model` counts calls per caller, project and model.

## Things to know

- Invocation logging is one setting per account and Region. Every apply replaces it. Only one stack may own it in each account and Region, or the stacks overwrite each other.
- The default is metadata only. Attribution needs nothing more. If you turn content on, prompts and responses stay for the log retention period.
- Bedrock sends bodies larger than 100 KB, and image output, only to S3. Without a large-data bucket, those bodies are dropped. The module grants only `s3:PutObject` on the key prefix. You own the bucket and its policy.
- Bedrock checks the delivery role when logging is turned on. New IAM policy takes a few seconds to propagate. The module waits 20 seconds by default.
- A cross-Region inference profile call is billed, metered and logged in the Region you called. The record names the executing Region in `inferenceRegion`. Log the Regions you call, not every Region a profile can route to.
- AWS rejects a multi-Region trail that does not include global service events. The trail includes them.
- An advanced event selector accepts only one `resources.type` value. The trail has one selector per type.
- A member account cannot add these selectors to a Control Tower organization trail. That is why this is a separate trail. Data events are billed per event. Bedrock data-event volume is small compared to runtime calls. If you already own a trail, you can add the same selectors to it and set `create_data_events_trail = false`.
- The trail bucket has no force-destroy on purpose. Destroy fails while logs remain in it.
- Every ARN uses the partition from the partition data source, so the module works in AWS GovCloud (US). Drop any resource type that a partition does not offer.
- Invocation logging has no organization-wide switch. It runs per account and Region. For the organization view, add a CUR 2.0 export in the management account with IAM principal data included. It gives dollars per principal across member accounts, Marketplace model charges included, about a day late. The invocation log adds the model, token and Region detail that the bill lacks.
- Mantle metrics appear within a few minutes of a call. Token counts per project are exact.
- Listing Mantle projects also needs `bedrock-mantle:ListTagsForResource` on the projects. The runbook role has it.
- The alarms and the runbook documents are per account and Region, and the runbook role is per account. Create them in one stack only.
- If you supply `kms_key_arn`, the key policy must already allow `logs.<region>.amazonaws.com`, with an `ArnLike` condition on `kms:EncryptionContext:aws:logs:arn` that matches the log group ARN.

## Use with a spend-limit module

This module records. A companion spend-limit module enforces. The companion reads the log group at `/aws/bedrock/invocations`. Pass it this module's `log_group_name` output.

Only one module may write the invocation logging configuration in each account and Region. The companion's own logging submodule creates the same role name (`bedrock-invocation-logging-<region>`) and the same log group. Running both fails with `EntityAlreadyExists`. To migrate from the companion's logging, keep the defaults and use `moved` blocks so that only state changes.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `log_group_name` | string | `"/aws/bedrock/invocations"` | Log group for invocation records. |
| `log_retention_days` | number | `365` | Log group retention in days. |
| `deliver_content` | bool | `false` | Log prompt and response bodies. |
| `kms_key_arn` | string | `null` | Existing key for the log group. Null creates one. |
| `role_propagation_wait` | string | `"20s"` | Wait after the role exists before logging is turned on. |
| `create_data_events_trail` | bool | `true` | Create the data-events trail. |
| `trail_name` | string | `"bedrock-data-events"` | Trail name. |
| `trail_bucket_name` | string | `null` | Trail bucket. Null means `bedrock-data-events-<account_id>-<region>`. |
| `trail_resource_types` | list(string) | the three types above | Data-event resource types to record. |
| `large_data_bucket_name` | string | `null` | Bucket for large bodies. Used only with `deliver_content = true`. |
| `large_data_key_prefix` | string | `"bedrock-invocations/"` | Key prefix in that bucket. |
| `trail_retention_days` | number | `365` | Days before trail log files expire. |
| `trail_to_cloudwatch_logs` | bool | `false` | Also deliver the trail to CloudWatch Logs, with two saved Mantle queries. |
| `trail_log_group_name` | string | `"/aws/cloudtrail/bedrock-data-events"` | The trail's log group. |
| `trail_log_retention_days` | number | `90` | Retention of the trail's log group. |
| `create_mantle_attribution` | bool | `true` | Create the default-project alarm and the caller policy outputs. |
| `mantle_projects` | map(object) | `{}` | Owner => `{ project_ids = optional(map(string)), session_name = optional(string), principal_arns = list(string) }`. `project_ids` maps Region to project ID. |
| `mantle_regions` | list(string) | `null` | Regions with owner projects, alarms and dashboard widgets. Null means the provider's Region. |
| `mantle_owner_tag_key` | string | `"BedrockMantleOwner"` | Tag key that names a project's owner. |
| `mantle_project_parameter_prefix` | string | `"/bedrock-mantle/projects"` | Parameter Store path of project IDs. |
| `mantle_unattributed_alarm_actions` | list(string) | `[]` | Actions for the default-project alarm. |
| `create_mantle_dashboard` | bool | `false` | Dashboard of tokens per project. |
| `create_mantle_project_runbook` | bool | `false` | SSM Automation runbook that creates projects. |
| `mantle_project_owners` | list(string) | `[]` | Owners the runbook makes a project for on apply. |
| `tags` | map(string) | `{}` | Tags for every taggable resource. |

## Outputs

| Name | Description |
|---|---|
| `log_group_name` | Invocation log group name. |
| `log_group_arn` | Invocation log group ARN. |
| `delivery_role_arn` | Role that Bedrock assumes to write records. |
| `trail_arn` | Trail ARN, or null without the trail. |
| `trail_bucket_name` | Trail bucket name, or null without the trail. |
| `kms_key_arn` | Key that encrypts the log group. |
| `trail_log_group_name` | Trail log group, or null without Logs delivery. |
| `mantle_caller_policies` | Deny policy JSON per Mantle owner. |
| `mantle_shared_role_policy` | Deny policy JSON for a role the session-named owners share, or null. |
| `mantle_owners_by_project_id` | Owner, Region and principals per Mantle project ID. |
| `mantle_project_ids` | Project ID per owner, then per Region. |
| `mantle_unattributed_alarm_arns` | Default-project alarm ARN per Region. |
| `mantle_project_runbook_name` | Runbook name, or null. |

## Requirements

- Terraform 1.7 or later.
- `hashicorp/aws` 6.0 or later.
- `hashicorp/time` 0.9 or later.
- `hashicorp/awscc` 1.112.0 or later, for the `mantle-projects` submodule only.

## Tests

Run `terraform test`. The tests are plan-level and use mocked providers. They need no credentials and no account. The tests use `override_during = plan`, so they need Terraform 1.11 or later.

## License

MIT. See `LICENSE`.
