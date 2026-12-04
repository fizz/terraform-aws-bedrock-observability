# Provenance

This module was built clean-room on 2026-12-04.

- Specification: behavior only, written by one agent from an earlier private draft.
  sha256 464e3d9e3a8f15ce2adb5a7c61c6063b063bf740e53ab866b7d5affa2b2929ea
- Builder: a separate agent that read only the specification and public documentation.
- Forbidden-path list given to the builder:
  sha256 cc9ffe2eb39b4375d3a668f78b4cdf8bf3eb9054a69dd624cffc30029e4152a5
- History scan: no organization, customer or person names. The only 12-digit numbers
  are the placeholder account IDs 111122223333 and 555555555555.
- Interface: variable names, output names and resource addresses match the draft, so
  a caller can move to this module with `moved` blocks alone.

Known limitation: the builder obeyed the fence by instruction. No hook blocked its
file reads.

## 1.1.0

The Mantle submodules (`mantle-attribution`, `mantle-project-runbook`, `mantle-projects`)
and the trail's CloudWatch Logs option were written from public AWS documentation, the
published `hashicorp/aws` and `hashicorp/awscc` provider schemas, and the observed shape
of one test call's CloudTrail event and CloudWatch metrics. No private source was read.
The same leak scan found no organization, customer or person names and no account IDs
other than the placeholders.

## 2.0.0

1.2.0 was never released; its changes ship in 2.0.0.

`session_name`, `shared_role_policy` and the runbook's `owners` associations were written
from the public IAM condition-key documentation (`aws:userid`) and the SSM
`CreateAssociation` API model.

The owner-tag fence and the `regions` input were written from the public Service
Authorization Reference for `bedrock-mantle` (`aws:ResourceTag`, `aws:TagKeys`), the
Bedrock project tagging documentation, and the `region` argument of `hashicorp/aws` 6.
No private source was read. The same leak scan found no organization, customer or person
names and no account IDs other than the placeholders.
