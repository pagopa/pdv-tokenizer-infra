locals {
  token_backup_selection_tags = var.token_backup == null ? {} : var.token_backup.selection_tags
  token_backup_protected_tags = merge(
    local.token_backup_selection_tags,
    local.token_backup_expected_tags,
  )
  token_backup_continuous_tags = var.token_backup == null ? {} : (
    var.token_backup.enable_continuous_backup == false ? {} : var.token_backup.continuous_backup_selection_tags
  )
  token_backup_expected_tags = var.token_backup == null ? {} : (
    var.token_backup.enable_backup_coverage == false ? {} : var.token_backup.coverage_expected_resource_tags
  )
}

module "token_backup_defaults" {
  count = var.token_backup == null ? 0 : 1

  source = "git::https://github.com/pagopa/technology-aws-modules.git//IDVH/aws-backup?ref=932bdf611ce84e60c1a8fb9ec1ba81c10afa1df6"

  providers = {
    aws    = aws
    aws.dr = aws.eu-central-1
  }

  product_name    = "aws-backup"
  env             = var.environment
  aws_region      = var.aws_region
  solution_prefix = "${local.project}-token-backup"

  selection_tags                   = local.token_backup_selection_tags
  continuous_backup_selection_tags = length(local.token_backup_continuous_tags) == 0 ? null : local.token_backup_continuous_tags
  coverage_expected_resource_tags  = local.token_backup_expected_tags

  backup_schedule                = var.token_backup.backup_schedule
  default_plan_additional_rules  = var.token_backup.additional_rules
  coverage_policy                = var.token_backup.coverage_policy
  enable_backup_coverage         = var.token_backup.enable_backup_coverage
  enable_continuous_backup       = var.token_backup.enable_continuous_backup
  enable_restore_testing         = var.token_backup.enable_restore_testing
  restore_testing_resource_types = var.token_backup.restore_testing_resource_types

  additional_kms_key_ids = [aws_kms_key.dynamo_db.key_id]
  tags                   = var.tags

  depends_on = [
    aws_s3_bucket_notification.backup_test,
    aws_s3_bucket_notification.tokens_backup,
    aws_s3_object.backup_test_probe,
  ]
}
