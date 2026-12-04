# terraform-aws-bedrock-observability

This module records who uses Amazon Bedrock. It ties each call to the IAM principal that made it.

It does two things:

1. It turns on Bedrock model invocation logging in the provider's Region. Records go to an encrypted CloudWatch Logs log group. Two saved Logs Insights queries summarize token use per caller.
2. It can create one multi-Region CloudTrail trail. The trail records only the Bedrock data events that invocation logging cannot see. It writes to its own hardened S3 bucket.

The module changes no permissions for Bedrock callers. It blocks nothing. It only records.

## Why

Cost Explorer shows Bedrock spend by model and by account. It does not show the principal that made the call. Invocation logging and CloudTrail are the records that name the caller.

Invocation logging writes one record per bedrock-runtime call. Each record has the principal ARN, the model, the executing Region and the token counts. The two saved queries turn these records into an attribution report.

## Usage

```hcl
provider "aws" {
  region = "us-east-1"
}

module "bedrock_observability" {
  source = "github.com/fizzorange/terraform-aws-bedrock-observability"
}

# Logging in a second Region. The trail is already multi-Region, so this
# call adds logging only.
provider "aws" {
  alias  = "us_west_2"
  region = "us-west-2"
}

module "bedrock_logging_us_west_2" {
  source = "github.com/fizzorange/terraform-aws-bedrock-observability//modules/invocation-logging"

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
| bedrock-mantle inference (CreateInference) | Data-events trail only (`AWS::BedrockMantle::Project`) | Not in the log. CloudWatch metrics in the `AWS/BedrockMantle` namespace give them per project and model. |
| InvokeModelWithBidirectionalStream | Data-events trail (`AWS::Bedrock::Model`) | No |
| StartAsyncInvoke, GetAsyncInvoke | Data-events trail (`AWS::Bedrock::Model`, `AWS::Bedrock::AsyncInvoke`) | No |

The trail records data events only. Management events stay with your existing trail.

## Saved queries

Both queries read only the invocation log group. The `bedrock/` prefix puts them in one folder in the console.

- `bedrock/tokens-by-caller-and-model` groups by caller ARN and model ID.
- `bedrock/calls-by-caller-per-day` groups by day and caller ARN.

Each query reports `calls`, `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens` and `price_weighted_tokens`.

The weighted figure is input + 5 x output + 0.1 x cache read + 1.25 x cache write. These ratios match Anthropic model pricing on Bedrock. The figure is not dollars, but the ranking follows the bill.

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

## Requirements

- Terraform 1.7 or later.
- `hashicorp/aws` 6.0 or later.
- `hashicorp/time` 0.9 or later.

## Tests

Run `terraform test`. The tests are plan-level and use mocked providers. They need no credentials and no account. The tests use `override_during = plan`, so they need Terraform 1.11 or later.

## License

MIT. See `LICENSE`.
