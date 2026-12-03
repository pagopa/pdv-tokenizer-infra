## Token backups and dev S3 backup tests

Configure `token_backup` in each environment's `env/<environment>/terraform.tfvars`.
Set `token_backup = null` to disable the integration, or provide the workload
selection tags and any policy overrides. The module uses `environment` to
select the `standard` policy from the pinned `aws-backup` catalog. Omitted
overrides inherit that policy; an explicit `[]` replaces its additional rules
with none. `coverage_policy` replaces the whole catalog coverage policy rather
than merging individual fields. The separate
`backup_test_bucket` variable must also be explicitly configured or set to `null`.
Dev defines both objects. UAT and production currently set both to `null`.
Their commented `token_backup` configuration is for a future rollout covering
the `Token` table and the existing Token bucket. The policy below describes
what will run once that configuration is enabled.

The `Token` table and the dedicated dev test bucket receive the snapshot tag
`backup-workload=tokenizer-d-token`. Only the S3 test bucket receives
the continuous-backup tag `backup-continuous=tokenizer-d-s3`. Both
resources receive the independent expected-inventory tag
`backup-required=tokenizer-d-data`.
UAT and production apply their own snapshot and inventory tags to the `Token`
table and Token bucket. Only the bucket receives the continuous-backup tag.
Do not add these tags to provider-wide tags: this would widen backup scope or
make the coverage scanner discover its own incident table.

Dev supplies only workload tags and inherits its backup policy from the
catalog, with daily snapshots and no additional weekly or monthly rules.
Native DynamoDB PITR remains controlled independently by
`dynamodb_point_in_time_recovery_enabled`. When the catalog enables AWS Backup
continuous backup, supply `continuous_backup_selection_tags`; it must not
select DynamoDB. When coverage is enabled, supply `coverage_expected_resource_tags`.

The dev catalog tests DynamoDB and S3 daily at 05:00 UTC, with a 60-minute start window
and a one-hour validation window after restoration. The latter is not a restore
timeout or a guaranteed deletion deadline.
UAT and production inherit daily snapshots at 01:00 UTC and test DynamoDB and S3.
UAT retains snapshots for 14 days and tests restores on Sundays at 05:00 UTC.
Production retains snapshots and DR copies for 35 days and tests restores daily
at 05:00 UTC. The DR region is `eu-central-1`, matching the existing provider
alias. AWS Backup continuous restore points are retained for 14 days in UAT
and 35 days in production and apply only to the existing Token buckets.
Native DynamoDB PITR remains enabled.

The new production plan runs alongside the legacy plan, whose `Backup` tag and
365-day monthly retention are unchanged. Plan for overlapping backup costs.
Any retirement of the legacy plan requires a separate retention and recovery
review. Cross-account copies are not supported by this integration.

The [IDVH backup wrapper and catalog](https://github.com/pagopa/technology-aws-modules/tree/932bdf611ce84e60c1a8fb9ec1ba81c10afa1df6/IDVH)
are pinned to the same commit. The module requires Terraform 1.14.3 or later;
local `tfenv` and CI use 1.14.3. The AWS provider remains pinned to 5.77.0.

### Phase 1 — baseline: default plan and event alerting

- Daily snapshots at 15:30 UTC retained for 14 days, for both `Token` and the S3
  test bucket.
- Primary-region vault encrypted with a dedicated KMS key. Vault Lock remains
  Governance, with bounds of 7 to 35 days.
  `vault_lock_changeable_for_days = 3` satisfies the upstream input validation
  but has no effect in Governance mode.
- The encrypted SNS topic is retained; this integration does not add an email
  subscription.
- Alerts cover failed backup/copy/restore jobs, disabling or scheduling deletion
  of the table/vault KMS keys. Phase 3 independently detects missing or stale
  snapshots. The failure rule is account/Region-wide, not scoped to this vault.
- No cross-region or cross-account copies. The upstream module enables DR
  copies only under its `prod` profile; dev is not mislabelled to bypass it.

### Phase 2 — active: continuous PITR

- `dynamodb_point_in_time_recovery_enabled = true` enables native DynamoDB PITR.
- Continuous backup selects only the S3 test bucket, with a 7-day PITR window.

The default snapshot plan and event alerting remain enabled. Vault Lock stays Governance
with retention bounds of 7 to 35 days. No cross-region/cross-account copy is
enabled.

### Phase 3 — active: independent backup coverage

Coverage adds independent inventory tags, a Lambda scanner, Scheduler, an incident-state
DynamoDB table, IAM permissions and scanner-health alarms.

The scanner runs every 10 minutes and expects a completed snapshot no older than
48 hours plus 6 hours of tolerance (54 hours total). Newly discovered resources
with no usable snapshot have 72 hours of grace from first observation; existing stale snapshots do not get
grace. Incident reminders recur every 6 hours.

Continuous recovery points and native DynamoDB PITR do not satisfy this snapshot
check. The scanner discovers resources matching every expected-inventory tag,
then checks recovery points; it does not directly validate backup-selection tags.
Removing only `backup-workload` leaves a resource monitored: an incident opens
when its last snapshot exceeds 54 hours. Removing `backup-required` after discovery
produces `scope_removed`, not recovery. A resource never seen with the expected
tag cannot be discovered, even if it should have backups.

The scan cadence and grace are dev catalog settings, not a production policy.
Initial snapshots taking longer than the grace can legitimately trigger
`missing` until completion. Five health alarms cover scan failure, missing success heartbeat, empty
inventory, Lambda errors and Lambda throttles. Their SNS/KMS delivery channel
is shared with coverage notifications, not independently monitored.

### Automatic restore testing — active

The plan selects the latest recovery point within seven days from the primary
vault, using the snapshot-selection tag and separate DynamoDB/S3 selections.
It restores to separate resources; it does not overwrite the source table/bucket.
AWS Backup initiates cleanup after validation or window expiry. Cleanup is
asynchronous, especially for S3, and must be checked separately. Do not rename
restored resources or alter service-managed cleanup identifiers.

No application/data-integrity validator or automatic
`PutRestoreValidationResult` integration is included. A completed restore is
restore viability evidence, not proof that every record/object is correct.
Daily tests incur restore and temporary-resource charges. The pinned coverage
module describes itself as a prototype; local validation is not live certification.

`backup_test_bucket` creates a uniquely named private, versioned, SSE-S3-encrypted
bucket with EventBridge notifications enabled and TLS-only access. It contains
only the synthetic `restore-probe.txt` object configured in tfvars. Do not store
real or personal data in it. The application EventBridge/Firehose ingestion path
remains disabled in dev. The test bucket has `force_destroy = false`.

Before deploying, check `aws backup describe-region-settings --region eu-south-1`:
the account/Region must opt in to S3 backups and support the intended advanced
DynamoDB management. These account-wide settings are not managed or overwritten
by this stack. The module supplies the S3 backup/restore IAM policy attachments.
In phase 2, the initial S3 continuous backup can take time; confirm it completes
before expecting a restorable PITR window.

From `src/main`, validate with:

```sh
terraform fmt -check 12-dynamodb-token.tf 13-eventbridge.tf 16-backup.tf 70-storage.tf 98-variables.tf 99-outputs.tf env/dev/terraform.tfvars env/uat/terraform.tfvars env/prod/terraform.tfvars
terraform init -backend=false
terraform validate
```

Before deploying, run `./terraform.sh plan dev -out=dev-backup.tfplan` and review
the plan. Existing backup and alerting resources should appear as moves to the
wrapper's child modules, not as destroy/create pairs. Expect a new
`terraform_data.catalog` object and no new SNS email subscription. Stop if the
plan proposes destroying or replacing existing resources, or shows unexpected
in-place changes. Retain the reviewed plan and a backend state version before
applying the moves. The upstream archive provider
writes its ZIP under `.terraform/` in the execution root even with `TF_DATA_DIR`;
use an authorized execution workspace if that location is restricted.
Run `./terraform.sh plan uat -out=uat-backup.tfplan` and then
`./terraform.sh plan prod -out=prod-backup.tfplan` against their respective
backends. Expect backup resources, in-place tag updates for the table and
bucket, and EventBridge notifications on the existing Token buckets. S3 has
one notification configuration per bucket: verify that no existing Lambda,
SNS, or SQS notifications would be overwritten. Verify S3 backup opt-in in each
account. Do not approve replacements or changes to the legacy production plan.
Verify snapshot, continuous backup, and restore jobs in UAT first. In prod,
verify the DR snapshot copy and the ability to restore from it separately.
Apply only reviewed plans through the approved workflow.

For phase-3/restore rollback, first retain incident/notification/job evidence and
check outstanding restore jobs and cleanup. Set `enable_backup_coverage = false` and
`enable_restore_testing = false`, then review the plan: it removes scanner
infrastructure (including its incident table) and restore schedules/selections,
not the backup plans, source resources, vault or keys. Export incident evidence
before applying; this is not a data-neutral rollback. Do not interrupt
service-managed cleanup without reviewing remaining temporary resources.

After phase 1 deployment, verify completed snapshot jobs for both resources and
SNS delivery. Perform a supervised manual restore to separate resources and
verify representative DynamoDB data and KMS access. In the restored S3 bucket,
compare `restore-probe.txt` with
the exact synthetic content from tfvars; a successful restore job alone is not
an application/data-integrity assertion. Exercise S3 version changes and PITR
without modifying the Terraform-managed probe unless that drift is intentional.
The outputs `token_backup_vault_name`, `token_backup_restore_testing_plan_arn`,
`backup_test_bucket_name` and `backup_test_probe_key` identify the test surfaces.

Also verify S3 continuous backup and DynamoDB PITR. Follow the supervised dev
tests below for coverage and restore testing.

Local configuration validation does not prove live backup, PITR, restore or
coverage delivery. No AWS apply is implied by these instructions.

Setting `token_backup = null` stops future protection and removes the selection tag. Do not
use it as a destructive rollback while recovery points are still needed: a
non-empty vault and the module's KMS `prevent_destroy` protection can block
removal. Preserve the vault, keys and recovery points until an explicit cleanup
is approved. Removing the test bucket also requires explicit cleanup of its
objects and versions; do not enable force-destroy as a rollback shortcut.
Governance mode in the same account is not an immutable,
credential-compromise-resistant backup architecture.

### Supervised dev test runbook

These are operator instructions, not automatically executed tests. Use only the
dev account in `eu-south-1`, after a reviewed deployment. Verifying delivery
requires an independently approved SNS subscriber. Confirm S3/advanced DynamoDB
backup settings, available Lambda concurrency
and permissions first. The operator needs the relevant read/test APIs,
`iam:PassRole` for the backup role, SNS publish and use of the topic CMK; an
AccessDenied is a failed prerequisite, not a successful alert test.

Run the following snippets in the same Bash session from `src/main`, with an
approved dev `AWS_PROFILE`. Initialize the **dev** backend first; outputs must
come from the deployed dev state, not the backend-free validation directory.
AWS CLI v2 and jq are required. No command below disables a workload key, stops
an application backup, or edits the scanner's incident records.

```bash
set -euo pipefail
command -v aws
command -v jq
export AWS_REGION=eu-south-1 AWS_DEFAULT_REGION=eu-south-1 AWS_PAGER=''
aws sts get-caller-identity
# Stop here unless the account is the expected dev account.
TEST_DIR=$(mktemp -d)
trap 'rm -f -- "$TEST_DIR/monitoring.json" "$TEST_DIR/scan.json" "$TEST_DIR/pattern.json" "$TEST_DIR/event.json"; rmdir -- "$TEST_DIR"' EXIT
terraform output -json token_backup_monitoring > "$TEST_DIR/monitoring.json"
TOPIC_ARN=$(jq -er '.sns_topic_arn' "$TEST_DIR/monitoring.json")
FUNCTION_ARN=$(jq -er '.coverage_function_arn' "$TEST_DIR/monitoring.json")
VAULT_NAME=$(terraform output -raw token_backup_vault_name)
# The wrapper does not export the IAM role, incident table, rules or alarms.
INCIDENT_TABLE="${VAULT_NAME}-backup-coverage-incidents"
TABLE_ARN=$(aws dynamodb describe-table --table-name "$INCIDENT_TABLE" | jq -er '.Table.TableArn')
BACKUP_ROLE_ARN=$(aws iam get-role --role-name "${VAULT_NAME}-backup-role" | jq -er '.Role.Arn')
```

#### Notification delivery and scanner baseline

```bash
aws sns publish --topic-arn "$TOPIC_ARN" \
  --subject '[DEV TEST] Backup notification delivery' \
  --message 'Synthetic delivery test only; no backup failure has occurred.'
aws lambda invoke --function-name "$FUNCTION_ARN" \
  --cli-binary-format raw-in-base64-out --payload '{}' "$TEST_DIR/scan.json"
jq . "$TEST_DIR/scan.json"
aws logs tail "/aws/lambda/${FUNCTION_ARN##*:}" --since 1h
```

Require actual email receipt, not just a SNS MessageId. A synchronous Lambda
invoke can return CLI success with `FunctionError`: inspect both the command
metadata and response JSON. Normally expect `status=SCANNED` and inventory size
at least two (`Token` and the test bucket); inventory may include other explicitly
tagged test resources. This means the scan completed, not that coverage is healthy.
Check logs and incident state as well. `EMPTY` is not a pass.

#### Missing snapshot within approximately one hour

Create a dedicated empty DynamoDB canary with **only the expected-inventory
tag**, not `backup-workload` or `backup-continuous`. This is intentional missing
coverage, not a change to any Terraform-managed workload.

```bash
CANARY="tokenizer-d-coverage-canary-$(date -u +%Y%m%d%H%M%S)"
CANARY_ARN=$(aws dynamodb create-table --table-name "$CANARY" \
  --billing-mode PAY_PER_REQUEST \
  --attribute-definitions AttributeName=pk,AttributeType=S \
  --key-schema AttributeName=pk,KeyType=HASH \
  --tags Key=backup-required,Value=tokenizer-d-data \
  --query 'TableDescription.TableArn' --output text)
aws dynamodb wait table-exists --table-name "$CANARY"
aws lambda invoke --function-name "$FUNCTION_ARN" \
  --cli-binary-format raw-in-base64-out --payload '{}' "$TEST_DIR/scan.json"
jq . "$TEST_DIR/scan.json"
aws dynamodb get-item --table-name "$INCIDENT_TABLE" --consistent-read \
  --key "{\"resource_arn\":{\"S\":\"$CANARY_ARN\"}}" \
  --query 'Item.payload.S' --output text | jq .
```

Initially expect `active=true`, `incident=false`, `reason=grace`. Record
`first_seen`. At the first successful scan at least 1800 seconds after that time,
expect email `event=opened`, `reason=missing`, and `incident=true`. With scheduled
scans every 10 minutes, allow roughly 40-50 minutes from creation, plus service
and email delays; this is not a delivery SLA. You may invoke the scanner again
after 72 hours from first observation instead of waiting for Scheduler.
Do not pass a fabricated timestamp in the payload: the handler uses its own clock.

If opening does not occur, inspect first-seen time, tags, recovery points, Lambda
logs, alarms, SNS subscription and incident state. Discovery/API failures should
raise health alarms rather than produce a successful coverage result.

#### Reminder, recovery, tag removal and cleanup

- **Reminder:** leave the canary without a snapshot. Six hours after the last
  notification, the next successful scan sends `reminder`. For a faster separate
  test, temporarily set `reminder_interval_seconds = 600` in dev tfvars, review
  and apply, then restore `21600`. This affects all active dev incidents.
- **Recovery:** after observing `missing`, create an on-demand snapshot:

  ```bash
  JOB_ID=$(aws backup start-backup-job --backup-vault-name "$VAULT_NAME" \
    --resource-arn "$CANARY_ARN" --iam-role-arn "$BACKUP_ROLE_ARN" \
    --lifecycle DeleteAfterDays=7 --query BackupJobId --output text)
  aws backup describe-backup-job --backup-job-id "$JOB_ID"
  ```

  Wait for `State=COMPLETED`, then invoke the scanner or wait for its next run.
  Expect `event=recovered`, `reason=fresh`, `incident=false`. `FAILED`, `PARTIAL`
  or a continuous recovery point is not sufficient. This on-demand snapshot does
  not require adding the plan-selection tag and does not enroll future backups.
- **Scope removal:** after the canary has been discovered, remove only its
  inventory tag:

  ```bash
  aws dynamodb untag-resource --resource-arn "$CANARY_ARN" \
    --tag-keys backup-required
  ```

  Next scan must send `scope_removed`, not `recovered`, and persist `active=false`.
  This also works for an open incident, but does not resolve its backup failure.
  Re-adding the inventory tag starts a new first-seen cycle.
- **Selection-tag loss:** removing only `backup-workload` does not immediately
  alert. A known fresh snapshot still qualifies until it exceeds 54 hours.
  The missing-canary test proves discovery without that selection tag without
  waiting two days or changing existing workload tags.
- **Stale snapshot:** use only the canary. Stop creating its snapshots and wait
  until the last completed point's `CreationDate` exceeds 54 hours; expect
  `opened/stale`. To accelerate, a separately reviewed temporary freshness policy
  can use maximum age `600` and tolerance `0`, after the canary snapshot has aged
  ten minutes. This changes the policy for **all** tagged resources and may alert
  on `Token`/S3 too; do not make that change for the normal missing-canary test.
  Restore `172800`/`21600` immediately afterwards and verify the resulting state.
- **Cleanup:** retain emails, scan logs, incident state and job IDs as test
  evidence. After `scope_removed`, delete only the empty table created above:

  ```bash
  aws dynamodb describe-table --table-name "$CANARY"
  # Verify this is the temporary canary created in this session before deleting.
  aws dynamodb delete-table --table-name "$CANARY"
  aws dynamodb wait table-not-exists --table-name "$CANARY"
  ```

  Do not delete the scanner's incident evidence. Any canary snapshot remains
  subject to its seven-day retention and vault policy; do not weaken Vault Lock
  or delete recovery points to speed up cleanup. Tests can incur backup charges.

#### Triggering the five scanner-health alarms

These alarms are separate from the `opened`/`reminder` coverage messages. On an
alarm that is currently **OK**, use a clearly labelled manual state transition:

```bash
ALARM_ARN=$(aws cloudwatch describe-alarms --alarm-names "${VAULT_NAME}-backup-coverage-scan-failure" \
  | jq -er '.MetricAlarms[0].AlarmArn')
ALARM_NAME=${ALARM_ARN#*:alarm:}
aws cloudwatch describe-alarms --alarm-names "$ALARM_NAME"
# Continue only if this is a healthy dev alarm with StateValue=OK and actions enabled.
aws cloudwatch set-alarm-state --alarm-name "$ALARM_NAME" \
  --state-value ALARM --state-reason 'DEV TEST: synthetic alarm state, not a scanner failure'
```

Repeat with each map key below if testing all alarm actions. Verify the email
and alarm history; the next metric evaluation normally restores the real state.
Do not force OK to silence a genuine fault. This tests CloudWatch action delivery,
not the metric producer or fault detector.

| Alarm map key | Real condition being monitored |
| --- | --- |
| `scan-failure` | Scanner emits `ScanFailure >= 1` |
| `missing-success` | No `ScanSuccess` heartbeat for two evaluation periods (10 minutes each) |
| `empty-inventory` | Scanner emits `EmptyInventory = 1` |
| `lambda-errors` | Lambda `Errors >= 1` |
| `lambda-throttles` | Lambda `Throttles >= 1` |

For fault-injection proof, use a separately approved isolated scanner: deny a
required read to test scan failure/Lambda errors; pause its Scheduler for missing
success; configure a tag matching no resources for empty inventory; exhaust its
concurrency for throttles. Do not induce these by changing the shared scanner's
IAM, stopping its monitoring or altering workload tags. The two-period heartbeat
alarm is not a precise 20-minute notification SLA.

#### Backup/copy/restore failure and KMS event matching

AWS Backup and KMS alerts use EventBridge rules, not CloudWatch alarm states.
Safely test their **deployed patterns** without failing jobs or disabling keys:

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
RULE_ARN=$(aws events describe-rule --name "${VAULT_NAME}-backup-failures" | jq -er '.Arn')
aws events describe-rule --name "${RULE_ARN##*/}" \
  --query EventPattern --output text > "$TEST_DIR/pattern.json"
for kind in Backup Copy Restore; do
  field=state
  if [ "$kind" = Restore ]; then field=status; fi
  for state in FAILED EXPIRED ABORTED; do
    jq -n --arg account "$ACCOUNT_ID" --arg region "$AWS_REGION" \
      --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg type "$kind Job State Change" --arg field "$field" --arg state "$state" \
      '{version:"0",id:"dev-test",account:$account,region:$region,time:$time,
        source:"aws.backup","detail-type":$type,resources:[],
        detail:{($field):$state}}' > "$TEST_DIR/event.json"
    aws events test-event-pattern --event-pattern "file://$TEST_DIR/pattern.json" \
      --event "file://$TEST_DIR/event.json"
  done
done
RULE_ARN=$(aws events describe-rule --name "${VAULT_NAME}-kms-deletion-alert" | jq -er '.Arn')
aws events describe-rule --name "${RULE_ARN##*/}" \
  --query EventPattern --output text > "$TEST_DIR/pattern.json"
KEY_ID=$(jq -er '.detail.requestParameters.keyId | map(select(type == "string")) | .[0]' "$TEST_DIR/pattern.json")
for event_name in DisableKey ScheduleKeyDeletion; do
  jq -n --arg account "$ACCOUNT_ID" --arg region "$AWS_REGION" \
    --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg key "$KEY_ID" --arg name "$event_name" \
    '{version:"0",id:"dev-test",account:$account,region:$region,time:$time,
      source:"aws.kms","detail-type":"AWS API Call via CloudTrail",resources:[],
      detail:{eventSource:"kms.amazonaws.com",eventName:$name,requestParameters:{keyId:$key}}}' \
    > "$TEST_DIR/event.json"
  aws events test-event-pattern --event-pattern "file://$TEST_DIR/pattern.json" \
    --event "file://$TEST_DIR/event.json"
done
```

Expect `Result=true`. Also test negative cases: `COMPLETED` for jobs and an
unmonitored key ID must return false. Accepted state matching is not a claim that
every job type emits every state. `test-event-pattern` sends **no notification**;
SNS publish separately tests email delivery. Together they do not prove the
EventBridge-to-encrypted-SNS service path. Do not try to publish custom events
with reserved `aws.backup`/`aws.kms` sources.

To prove the real service path, observe an actual controlled canary snapshot
failure or cancellation (`ABORTED`, where cancellation is supported), or a
deliberately failing restore to a separate disposable target under a dedicated
test role. Never revoke the shared backup/restore role's permissions to create a
failure. Copy failures cannot be exercised end-to-end in this dev integration
because DR copies are disabled. KMS live fault tests require a separately
approved disposable **monitored** key; never disable or schedule deletion of the
source-table, vault or SNS key. Synthetic matching remains the safe baseline.

#### Restore testing evidence

After usable recovery points exist, wait for the daily 05:00 UTC run and its
one-hour start window, then inspect AWS Backup restore jobs for the plan ARN
from `token_backup_restore_testing_plan_arn`. For an earlier supervised test,
temporarily set the restore cron in dev tfvars to a near-future UTC time, review
and apply, then restore `cron(0 5 * * ? *)`; the start window and restore duration
mean completion within one hour is not guaranteed.

Record each job's `RestoreJobId`, `Status`, `StatusMessage`,
`CreatedResourceArn`, validation and deletion status. Require a completed
DynamoDB restore and a completed S3 restore. During the validation window,
compare the S3 `restore-probe.txt` with the exact tfvars content and inspect
representative DynamoDB data without exporting real records to logs. These are
manual checks, not automated integrity assertions. Verify eventual cleanup of
both temporary resources, including S3 lifecycle cleanup which can take days.
A restore failure should match the restore EventBridge rule; a data mismatch or
cleanup/validation failure is not automatically covered by that job-failure rule.
See [AWS restore testing](https://docs.aws.amazon.com/aws-backup/latest/devguide/restore-testing.html).

## Requirements

| Name | Version |
|------|---------|
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.6.0 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | 5.20.0 |

## Providers

| Name | Version |
|------|---------|
| <a name="provider_aws"></a> [aws](#provider\_aws) | 5.20.0 |
| <a name="provider_aws.eu-central-1"></a> [aws.eu-central-1](#provider\_aws.eu-central-1) | 5.20.0 |
| <a name="provider_null"></a> [null](#provider\_null) | 3.2.2 |

## Modules

| Name | Source | Version |
|------|--------|---------|
| <a name="module_api_tokenizer_4xx_error_alarm"></a> [api\_tokenizer\_4xx\_error\_alarm](#module\_api\_tokenizer\_4xx\_error\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarms-by-multiple-dimensions | 3.0 |
| <a name="module_api_tokenizer_5xx_error_alarm"></a> [api\_tokenizer\_5xx\_error\_alarm](#module\_api\_tokenizer\_5xx\_error\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarms-by-multiple-dimensions | 3.0 |
| <a name="module_api_tokenizer_low_latency_alarm"></a> [api\_tokenizer\_low\_latency\_alarm](#module\_api\_tokenizer\_low\_latency\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarms-by-multiple-dimensions | 3.0 |
| <a name="module_api_tokenizer_throttle_limit_alarm"></a> [api\_tokenizer\_throttle\_limit\_alarm](#module\_api\_tokenizer\_throttle\_limit\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarm | 3.0 |
| <a name="module_backup"></a> [backup](#module\_backup) | pagopa/backup/aws | 1.3.4 |
| <a name="module_dn_zone"></a> [dn\_zone](#module\_dn\_zone) | terraform-aws-modules/route53/aws//modules/zones | 2.0 |
| <a name="module_dynamo_successful_request_latency"></a> [dynamo\_successful\_request\_latency](#module\_dynamo\_successful\_request\_latency) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarm | 3.0.0 |
| <a name="module_dynamodb_table_token"></a> [dynamodb\_table\_token](#module\_dynamodb\_table\_token) | terraform-aws-modules/dynamodb-table/aws | 3.3.0 |
| <a name="module_lambda_api_usage_metrics"></a> [lambda\_api\_usage\_metrics](#module\_lambda\_api\_usage\_metrics) | terraform-aws-modules/lambda/aws | 4.18 |
| <a name="module_log_filter_throttle_limit_tokenizer"></a> [log\_filter\_throttle\_limit\_tokenizer](#module\_log\_filter\_throttle\_limit\_tokenizer) | terraform-aws-modules/cloudwatch/aws//modules/log-metric-filter | 3.0 |
| <a name="module_metric_alarms"></a> [metric\_alarms](#module\_metric\_alarms) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarm | 3.0.0 |
| <a name="module_nlb"></a> [nlb](#module\_nlb) | terraform-aws-modules/alb/aws | 8.7.0 |
| <a name="module_nlb_unhealthy_unhealthy_targets_alarm"></a> [nlb\_unhealthy\_unhealthy\_targets\_alarm](#module\_nlb\_unhealthy\_unhealthy\_targets\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarms-by-multiple-dimensions | 3.0 |
| <a name="module_sentinel"></a> [sentinel](#module\_sentinel) | git::https://github.com/pagopa/terraform-aws-sentinel.git | v1.0.1 |
| <a name="module_vpc"></a> [vpc](#module\_vpc) | terraform-aws-modules/vpc/aws | 5.0.0 |
| <a name="module_vpc_endpoints"></a> [vpc\_endpoints](#module\_vpc\_endpoints) | terraform-aws-modules/vpc/aws//modules/vpc-endpoints | 5.0.0 |
| <a name="module_webacl_count_alarm"></a> [webacl\_count\_alarm](#module\_webacl\_count\_alarm) | terraform-aws-modules/cloudwatch/aws//modules/metric-alarms-by-multiple-dimensions | 3.0 |

## Resources

| Name | Type |
|------|------|
| [aws_acm_certificate.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/acm_certificate) | resource |
| [aws_api_gateway_account.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_account) | resource |
| [aws_api_gateway_api_key.additional](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_api_key) | resource |
| [aws_api_gateway_api_key.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_api_key) | resource |
| [aws_api_gateway_deployment.openapi_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_deployment) | resource |
| [aws_api_gateway_deployment.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_deployment) | resource |
| [aws_api_gateway_documentation_version.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_documentation_version) | resource |
| [aws_api_gateway_domain_name.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_domain_name) | resource |
| [aws_api_gateway_integration.openapi_tokenizer_integration](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_integration) | resource |
| [aws_api_gateway_integration_response.openapi_tokenizer_integration_200](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_integration_response) | resource |
| [aws_api_gateway_method.get_item](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_method) | resource |
| [aws_api_gateway_method_response.openapi_tokenizer_response_200](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_method_response) | resource |
| [aws_api_gateway_method_settings.openapi_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_method_settings) | resource |
| [aws_api_gateway_method_settings.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_method_settings) | resource |
| [aws_api_gateway_resource.folder](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_resource) | resource |
| [aws_api_gateway_resource.item](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_resource) | resource |
| [aws_api_gateway_rest_api.openapi_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_rest_api) | resource |
| [aws_api_gateway_rest_api.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_rest_api) | resource |
| [aws_api_gateway_stage.openapi_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_stage) | resource |
| [aws_api_gateway_stage.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_stage) | resource |
| [aws_api_gateway_usage_plan.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_usage_plan) | resource |
| [aws_api_gateway_usage_plan_key.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_usage_plan_key) | resource |
| [aws_api_gateway_usage_plan_key.tokenizer_additional](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_usage_plan_key) | resource |
| [aws_api_gateway_vpc_link.apigw](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/api_gateway_vpc_link) | resource |
| [aws_apigatewayv2_api_mapping.openapi_tokrnizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/apigatewayv2_api_mapping) | resource |
| [aws_apigatewayv2_api_mapping.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/apigatewayv2_api_mapping) | resource |
| [aws_appautoscaling_policy.app_down](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/appautoscaling_policy) | resource |
| [aws_appautoscaling_policy.app_up](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/appautoscaling_policy) | resource |
| [aws_appautoscaling_policy.ecs_policy_cpu](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/appautoscaling_policy) | resource |
| [aws_appautoscaling_policy.ecs_policy_memory](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/appautoscaling_policy) | resource |
| [aws_appautoscaling_target.ecs_target](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/appautoscaling_target) | resource |
| [aws_cloudhsm_v2_cluster.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudhsm_v2_cluster) | resource |
| [aws_cloudhsm_v2_hsm.hsm1](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudhsm_v2_hsm) | resource |
| [aws_cloudwatch_dashboard.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_dashboard) | resource |
| [aws_cloudwatch_event_rule.lambda_schedule](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_event_rule) | resource |
| [aws_cloudwatch_event_target.lambda_target](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_event_target) | resource |
| [aws_cloudwatch_log_group.ecs_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.lambda_logs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_metric_alarm.cpu_utilization_high](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.cpu_utilization_low](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.mem_utilization_high](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_query_definition.apigw_429](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.apigw_count_rate_limit](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.ecs_exception](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.ecs_log_by_traceid](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.ecs_log_by_x_amzn_traceid](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.ecs_log_level_error](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_cloudwatch_query_definition.ecs_provisioned_throughput_exception](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/cloudwatch_query_definition) | resource |
| [aws_ecr_lifecycle_policy.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/ecr_lifecycle_policy) | resource |
| [aws_ecr_repository.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/ecr_repository) | resource |
| [aws_ecs_cluster.ecs_cluster](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/ecs_cluster) | resource |
| [aws_ecs_service.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/ecs_service) | resource |
| [aws_ecs_task_definition.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/ecs_task_definition) | resource |
| [aws_iam_group.developers](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_group) | resource |
| [aws_iam_group_policy_attachment.deny_secrets_devops](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_group_policy_attachment) | resource |
| [aws_iam_group_policy_attachment.power_user](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_group_policy_attachment) | resource |
| [aws_iam_policy.deny_secrets_devops](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.deploy_ecs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.dynamodb_backup](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.dynamodb_rw](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.ecs_allow_hsm](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.ecs_allow_kms](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_policy.execute_command_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_policy) | resource |
| [aws_iam_role.apigw](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role.dynamodb_backup](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role.ecs_execution_task](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role.githubecsdeploy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role.pipe](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role.s3_api_gateyway_role](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.cloudwatch](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.dynamodb_backup](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.source](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.target](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.deploy_ec2_ecr_full_access](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.deploy_ecs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.ecsTaskExecutionRole_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.ecs_allow_hsm](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.ecs_allow_kms](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.ecs_dynamodb_rw](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.ecs_execute_command_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.s3_policy_attach](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.x_ray_daemon_write_access](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/iam_role_policy_attachment) | resource |
| [aws_kms_alias.dynamo_db](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/kms_alias) | resource |
| [aws_kms_alias.dynamo_db_replica](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/kms_alias) | resource |
| [aws_kms_key.dynamo_db](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/kms_key) | resource |
| [aws_kms_key.dynamo_db_replica](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/kms_key) | resource |
| [aws_lambda_permission.allow_eventbridge](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/lambda_permission) | resource |
| [aws_pipes_pipe.token](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/pipes_pipe) | resource |
| [aws_route.accepter](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/route) | resource |
| [aws_route53_record.cert_validation](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/route53_record) | resource |
| [aws_route53_record.dev](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/route53_record) | resource |
| [aws_route53_record.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/route53_record) | resource |
| [aws_route53_record.uat](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/route53_record) | resource |
| [aws_s3_bucket.openapidocs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_acl.openapidocs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/s3_bucket_acl) | resource |
| [aws_s3_bucket_ownership_controls.openapidocs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.openapidocs](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_object.openapi_tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/s3_object) | resource |
| [aws_security_group.nsg_task](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/security_group) | resource |
| [aws_security_group.vpc_tls](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/security_group) | resource |
| [aws_security_group_rule.nsg_task_egress_rule](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/security_group_rule) | resource |
| [aws_security_group_rule.nsg_task_ingress_rule](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/security_group_rule) | resource |
| [aws_security_group_rule.task_hsm](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/security_group_rule) | resource |
| [aws_sns_topic.alarms](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/sns_topic) | resource |
| [aws_sns_topic_subscription.alarms_email](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/sns_topic_subscription) | resource |
| [aws_sns_topic_subscription.alarms_opsgenie](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/sns_topic_subscription) | resource |
| [aws_sqs_queue.target](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue_policy.target](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/sqs_queue_policy) | resource |
| [aws_wafv2_web_acl.main](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/wafv2_web_acl) | resource |
| [aws_wafv2_web_acl_association.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/wafv2_web_acl_association) | resource |
| [aws_xray_sampling_rule.xray_sampling_rule_exclude_health_check](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/resources/xray_sampling_rule) | resource |
| [null_resource.docker_packaging](https://registry.terraform.io/providers/hashicorp/null/latest/docs/resources/resource) | resource |
| [aws_api_gateway_export.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/api_gateway_export) | data source |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/caller_identity) | data source |
| [aws_ecs_task_definition.tokenizer](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/ecs_task_definition) | data source |
| [aws_iam_policy.ec2_ecr_full_access](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy) | data source |
| [aws_iam_policy.power_user](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy) | data source |
| [aws_iam_policy.s3_full_access](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy) | data source |
| [aws_iam_policy.x_ray_daemon_write_access](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy) | data source |
| [aws_iam_policy_document.dynamodb_endpoint_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.ecs_tasks_assume_role_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.generic_endpoint_policy](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/iam_policy_document) | data source |
| [aws_network_interface.hsm](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/network_interface) | data source |
| [aws_network_interface.nlb](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/network_interface) | data source |
| [aws_route_tables.accepter](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/route_tables) | data source |
| [aws_secretsmanager_secret.devops](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/secretsmanager_secret) | data source |
| [aws_secretsmanager_secret.email_operation](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/secretsmanager_secret) | data source |
| [aws_secretsmanager_secret_version.email_operation_lt](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/secretsmanager_secret_version) | data source |
| [aws_security_group.default](https://registry.terraform.io/providers/hashicorp/aws/5.20.0/docs/data-sources/security_group) | data source |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| <a name="input_dynamodb_alarms"></a> [dynamodb\_alarms](#input\_dynamodb\_alarms) | n/a | <pre>list(<br/>    object({<br/>      actions_enabled     = bool<br/>      alarm_name          = string<br/>      alarm_description   = string<br/>      comparison_operator = string<br/>      evaluation_periods  = number<br/>      datapoints_to_alarm = number<br/>      threshold           = number<br/>      period              = number<br/>      unit                = string<br/>      namespace           = string<br/>      metric_name         = string<br/>      statistic           = string<br/>  }))</pre> | n/a | yes |
| <a name="input_public_dns_zones"></a> [public\_dns\_zones](#input\_public\_dns\_zones) | Route53 Hosted Zone | `map(any)` | n/a | yes |
| <a name="input_tokenizer_plans"></a> [tokenizer\_plans](#input\_tokenizer\_plans) | Usage plan with its api key and rate limit. | <pre>list(object({<br/>    key_name        = string<br/>    burst_limit     = number<br/>    rate_limit      = number<br/>    additional_keys = list(string)<br/>    method_throttle = list(object({<br/>      path        = string<br/>      burst_limit = number<br/>      rate_limit  = number<br/>    }))<br/>  }))</pre> | n/a | yes |
| <a name="input_apigw_access_logs_enable"></a> [apigw\_access\_logs\_enable](#input\_apigw\_access\_logs\_enable) | Enable api gateway access logs | `bool` | `false` | no |
| <a name="input_apigw_custom_domain_create"></a> [apigw\_custom\_domain\_create](#input\_apigw\_custom\_domain\_create) | Create apigw Custom Domain with its tls certificate | `bool` | `false` | no |
| <a name="input_apigw_data_trace_enabled"></a> [apigw\_data\_trace\_enabled](#input\_apigw\_data\_trace\_enabled) | Specifies whether data trace logging is enabled. It effects the log entries pushed to Amazon CloudWatch Logs. | `bool` | `false` | no |
| <a name="input_apigw_execution_logs_retention"></a> [apigw\_execution\_logs\_retention](#input\_apigw\_execution\_logs\_retention) | Api gateway exection logs retention (days) | `number` | `7` | no |
| <a name="input_app_name"></a> [app\_name](#input\_app\_name) | App name. Tokenizer | `string` | `"tokenizer"` | no |
| <a name="input_aws_region"></a> [aws\_region](#input\_aws\_region) | AWS region to create resources. Default Milan | `string` | `"eu-south-1"` | no |
| <a name="input_azs"></a> [azs](#input\_azs) | Availability zones | `list(string)` | <pre>[<br/>  "eu-south-1a",<br/>  "eu-south-1b",<br/>  "eu-south-1c"<br/>]</pre> | no |
| <a name="input_container_port_tokenizer"></a> [container\_port\_tokenizer](#input\_container\_port\_tokenizer) | Container port tokenizer | `number` | `8080` | no |
| <a name="input_create_cloudhsm"></a> [create\_cloudhsm](#input\_create\_cloudhsm) | Create cloudhsm cluster to enctypt dynamodb tables | `bool` | `false` | no |
| <a name="input_create_event_bridge_pipe"></a> [create\_event\_bridge\_pipe](#input\_create\_event\_bridge\_pipe) | Create event bridge pipe. | `bool` | `false` | no |
| <a name="input_dns_record_ttl"></a> [dns\_record\_ttl](#input\_dns\_record\_ttl) | Dns record ttl (in sec) | `number` | `86400` | no |
| <a name="input_dynamodb_point_in_time_recovery_enabled"></a> [dynamodb\_point\_in\_time\_recovery\_enabled](#input\_dynamodb\_point\_in\_time\_recovery\_enabled) | Enable dynamodb point in time recovery | `bool` | `false` | no |
| <a name="input_dynamodb_region_replication_enable"></a> [dynamodb\_region\_replication\_enable](#input\_dynamodb\_region\_replication\_enable) | Enable dyamodb deplicaton in a secondary region. | `bool` | `false` | no |
| <a name="input_ecr_keep_nr_images"></a> [ecr\_keep\_nr\_images](#input\_ecr\_keep\_nr\_images) | Number of images to keep. | `number` | `10` | no |
| <a name="input_ecs_as_threshold"></a> [ecs\_as\_threshold](#input\_ecs\_as\_threshold) | ECS Tasks autoscaling settings. | <pre>object({<br/>    cpu_min = number<br/>    cpu_max = number<br/>    mem_min = number<br/>    mem_max = number<br/>  })</pre> | <pre>{<br/>  "cpu_max": 80,<br/>  "cpu_min": 20,<br/>  "mem_max": 80,<br/>  "mem_min": 60<br/>}</pre> | no |
| <a name="input_ecs_autoscaling"></a> [ecs\_autoscaling](#input\_ecs\_autoscaling) | ECS Service autoscaling. | <pre>object({<br/>    max_capacity       = number<br/>    min_capacity       = number<br/>    scale_in_cooldown  = number<br/>    scale_out_cooldown = number<br/>  })</pre> | <pre>{<br/>  "max_capacity": 3,<br/>  "min_capacity": 1,<br/>  "scale_in_cooldown": 180,<br/>  "scale_out_cooldown": 40<br/>}</pre> | no |
| <a name="input_ecs_enable_execute_command"></a> [ecs\_enable\_execute\_command](#input\_ecs\_enable\_execute\_command) | Specifies whether to enable Amazon ECS Exec for the tasks within the service. | `bool` | `false` | no |
| <a name="input_ecs_logs_retention_days"></a> [ecs\_logs\_retention\_days](#input\_ecs\_logs\_retention\_days) | Specifies the number of days you want to retain log events in the specified log group. | `number` | `7` | no |
| <a name="input_enable_container_insights"></a> [enable\_container\_insights](#input\_enable\_container\_insights) | Enable container insight in ECS cluster | `bool` | `false` | no |
| <a name="input_enable_nat_gateway"></a> [enable\_nat\_gateway](#input\_enable\_nat\_gateway) | Enable/Create nat gateway | `bool` | `false` | no |
| <a name="input_enable_opsgenie"></a> [enable\_opsgenie](#input\_enable\_opsgenie) | Send alarm via opsgenie. | `bool` | `false` | no |
| <a name="input_enable_sentinel_logs"></a> [enable\_sentinel\_logs](#input\_enable\_sentinel\_logs) | Create all resources required to sento logs to azure sentinel. | `bool` | `false` | no |
| <a name="input_env_short"></a> [env\_short](#input\_env\_short) | Evnironment short. | `string` | `"d"` | no |
| <a name="input_environment"></a> [environment](#input\_environment) | Environment | `string` | `"dev"` | no |
| <a name="input_event_bridge_desired_state"></a> [event\_bridge\_desired\_state](#input\_event\_bridge\_desired\_state) | Event bridge pipe desired state. | `string` | `"RUNNING"` | no |
| <a name="input_github_tokenizer_repo"></a> [github\_tokenizer\_repo](#input\_github\_tokenizer\_repo) | Github repository allowed to run action for ECS deploy. | `string` | `"pagopa/pdv-ms-tokenizer"` | no |
| <a name="input_lambda_usage_plan"></a> [lambda\_usage\_plan](#input\_lambda\_usage\_plan) | n/a | <pre>object({<br/>    schedule_expression = string<br/>  })</pre> | <pre>{<br/>  "schedule_expression": "cron(55 * * * ? *)"<br/>}</pre> | no |
| <a name="input_ms_tokenizer_enable_confidential_filter"></a> [ms\_tokenizer\_enable\_confidential\_filter](#input\_ms\_tokenizer\_enable\_confidential\_filter) | Enable a filter to avoid logging confidential data | `bool` | `false` | no |
| <a name="input_ms_tokenizer_enable_single_line_stack_trace_logging"></a> [ms\_tokenizer\_enable\_single\_line\_stack\_trace\_logging](#input\_ms\_tokenizer\_enable\_single\_line\_stack\_trace\_logging) | Enable logging stack trace in a single line | `bool` | `false` | no |
| <a name="input_ms_tokenizer_log_level"></a> [ms\_tokenizer\_log\_level](#input\_ms\_tokenizer\_log\_level) | Log level micro service tokenizer | `string` | `"DEBUG"` | no |
| <a name="input_ms_tokenizer_rest_client_log_level"></a> [ms\_tokenizer\_rest\_client\_log\_level](#input\_ms\_tokenizer\_rest\_client\_log\_level) | Rest client log level micro service tokenizer | `string` | `"FULL"` | no |
| <a name="input_publish_x-ray_image"></a> [publish\_x-ray\_image](#input\_publish\_x-ray\_image) | Run docker command to push x-ray image | `bool` | `false` | no |
| <a name="input_replica_count"></a> [replica\_count](#input\_replica\_count) | Number of task replica | `number` | `1` | no |
| <a name="input_sentinel_servcie_account_id"></a> [sentinel\_servcie\_account\_id](#input\_sentinel\_servcie\_account\_id) | Microsoft Sentinel's service account ID for AWS. | `string` | `"197857026523"` | no |
| <a name="input_sentinel_workspace_id"></a> [sentinel\_workspace\_id](#input\_sentinel\_workspace\_id) | Sentinel workspece id | `string` | `null` | no |
| <a name="input_sqs_consumer_principals"></a> [sqs\_consumer\_principals](#input\_sqs\_consumer\_principals) | AWS iam that can read from the sqs queue. | `list(string)` | `[]` | no |
| <a name="input_table_token_stream_enabled"></a> [table\_token\_stream\_enabled](#input\_table\_token\_stream\_enabled) | Enable Streams | `bool` | `false` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | n/a | `map(any)` | <pre>{<br/>  "CreatedBy": "Terraform"<br/>}</pre> | no |
| <a name="input_task_cpu"></a> [task\_cpu](#input\_task\_cpu) | Container cpu quota. | `number` | `256` | no |
| <a name="input_task_memory"></a> [task\_memory](#input\_task\_memory) | Container memory quota. | `number` | `512` | no |
| <a name="input_tokenizer_image_version"></a> [tokenizer\_image\_version](#input\_tokenizer\_image\_version) | Image version in task definition | `string` | `"latest"` | no |
| <a name="input_vpc_cidr"></a> [vpc\_cidr](#input\_vpc\_cidr) | VPC cidr. | `string` | `"10.1.0.0/16"` | no |
| <a name="input_vpc_internal_subnets_cidr"></a> [vpc\_internal\_subnets\_cidr](#input\_vpc\_internal\_subnets\_cidr) | Internal subnets list of cidr. Mainly for private endpoints | `list(string)` | <pre>[<br/>  "10.1.201.0/24",<br/>  "10.1.202.0/24",<br/>  "10.1.203.0/24"<br/>]</pre> | no |
| <a name="input_vpc_peering"></a> [vpc\_peering](#input\_vpc\_peering) | Vpc peering configuration | <pre>object({<br/>    owner_connection_id = string<br/>    owner_cidr_block    = string<br/>  })</pre> | `null` | no |
| <a name="input_vpc_private_subnets_cidr"></a> [vpc\_private\_subnets\_cidr](#input\_vpc\_private\_subnets\_cidr) | Private subnets list of cidr. | `list(string)` | <pre>[<br/>  "10.1.1.0/24",<br/>  "10.1.2.0/24",<br/>  "10.1.3.0/24"<br/>]</pre> | no |
| <a name="input_vpc_public_subnets_cidr"></a> [vpc\_public\_subnets\_cidr](#input\_vpc\_public\_subnets\_cidr) | Private subnets list of cidr. | `list(string)` | <pre>[<br/>  "10.1.101.0/24",<br/>  "10.1.102.0/24",<br/>  "10.1.103.0/24"<br/>]</pre> | no |
| <a name="input_web_acl_visibility_config"></a> [web\_acl\_visibility\_config](#input\_web\_acl\_visibility\_config) | Cloudwatch metric eneble for web acl rules. | <pre>object({<br/>    cloudwatch_metrics_enabled = bool<br/>    sampled_requests_enabled   = bool<br/>  })</pre> | <pre>{<br/>  "cloudwatch_metrics_enabled": false,<br/>  "sampled_requests_enabled": false<br/>}</pre> | no |
| <a name="input_x_ray_daemon_container_cpu"></a> [x\_ray\_daemon\_container\_cpu](#input\_x\_ray\_daemon\_container\_cpu) | Container cpu quota. | `number` | `32` | no |
| <a name="input_x_ray_daemon_container_memory"></a> [x\_ray\_daemon\_container\_memory](#input\_x\_ray\_daemon\_container\_memory) | Container memory quota. | `number` | `256` | no |
| <a name="input_x_ray_daemon_image_sha"></a> [x\_ray\_daemon\_image\_sha](#input\_x\_ray\_daemon\_image\_sha) | X-Ray daemon image sha | `string` | `"sha256:9f3e1362e1e986fc5e631389b499068e1db82762e6fdb572ed6b5e54b43f0744"` | no |
| <a name="input_x_ray_daemon_image_uri"></a> [x\_ray\_daemon\_image\_uri](#input\_x\_ray\_daemon\_image\_uri) | X-Ray daemon image URI | `string` | `"public.ecr.aws/xray/aws-xray-daemon"` | no |
| <a name="input_x_ray_daemon_image_version"></a> [x\_ray\_daemon\_image\_version](#input\_x\_ray\_daemon\_image\_version) | Image version in task definition | `string` | `"latest"` | no |

## Outputs

| Name | Description |
|------|-------------|
| <a name="output_api_gateway_endpoint"></a> [api\_gateway\_endpoint](#output\_api\_gateway\_endpoint) | n/a |
| <a name="output_cloudhsm_cluster_certificates"></a> [cloudhsm\_cluster\_certificates](#output\_cloudhsm\_cluster\_certificates) | n/a |
| <a name="output_cloudhsm_cluster_id"></a> [cloudhsm\_cluster\_id](#output\_cloudhsm\_cluster\_id) | cloud hsm |
| <a name="output_cloudhsm_hsm_id"></a> [cloudhsm\_hsm\_id](#output\_cloudhsm\_hsm\_id) | n/a |
| <a name="output_clouthsm_hsm_eni_ip"></a> [clouthsm\_hsm\_eni\_ip](#output\_clouthsm\_hsm\_eni\_ip) | n/a |
| <a name="output_dynamodb_table_token_arn"></a> [dynamodb\_table\_token\_arn](#output\_dynamodb\_table\_token\_arn) | n/a |
| <a name="output_dynamodb_table_token_id"></a> [dynamodb\_table\_token\_id](#output\_dynamodb\_table\_token\_id) | n/a |
| <a name="output_dynamodb_table_token_stream_arn"></a> [dynamodb\_table\_token\_stream\_arn](#output\_dynamodb\_table\_token\_stream\_arn) | n/a |
| <a name="output_ecs_definition_task_arn"></a> [ecs\_definition\_task\_arn](#output\_ecs\_definition\_task\_arn) | # ecs |
| <a name="output_ecs_definition_task_revision"></a> [ecs\_definition\_task\_revision](#output\_ecs\_definition\_task\_revision) | n/a |
| <a name="output_ecs_task_definition_tokenizer_arn"></a> [ecs\_task\_definition\_tokenizer\_arn](#output\_ecs\_task\_definition\_tokenizer\_arn) | n/a |
| <a name="output_ecs_task_definition_tokenizer_revision"></a> [ecs\_task\_definition\_tokenizer\_revision](#output\_ecs\_task\_definition\_tokenizer\_revision) | n/a |
| <a name="output_github_ecs_deploy_role_arn"></a> [github\_ecs\_deploy\_role\_arn](#output\_github\_ecs\_deploy\_role\_arn) | github action role. |
| <a name="output_nlb_hostname"></a> [nlb\_hostname](#output\_nlb\_hostname) | NLB |
| <a name="output_openapi_endpoint"></a> [openapi\_endpoint](#output\_openapi\_endpoint) | n/a |
| <a name="output_public_dns_servers"></a> [public\_dns\_servers](#output\_public\_dns\_servers) | n/a |
| <a name="output_public_dns_zone_name"></a> [public\_dns\_zone\_name](#output\_public\_dns\_zone\_name) | Dns |
| <a name="output_publsh_dokcer_image_x-ray"></a> [publsh\_dokcer\_image\_x-ray](#output\_publsh\_dokcer\_image\_x-ray) | n/a |
| <a name="output_sentinel_queue_url"></a> [sentinel\_queue\_url](#output\_sentinel\_queue\_url) | n/a |
| <a name="output_sentinel_role_arn"></a> [sentinel\_role\_arn](#output\_sentinel\_role\_arn) | sentinel |
| <a name="output_tokenizer_api_ids"></a> [tokenizer\_api\_ids](#output\_tokenizer\_api\_ids) | n/a |
| <a name="output_tokenizer_api_keys"></a> [tokenizer\_api\_keys](#output\_tokenizer\_api\_keys) | n/a |
| <a name="output_tokenizerinvoke_url"></a> [tokenizerinvoke\_url](#output\_tokenizerinvoke\_url) | n/a |
| <a name="output_vpc_cidr"></a> [vpc\_cidr](#output\_vpc\_cidr) | n/a |
