#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'
require 'pathname'

ROOT = Pathname.new(__dir__).join('..', '..').expand_path
WORKFLOWS_DIR = ROOT.join('.github', 'workflows')

$failures = []

def assert(condition, message)
  return if condition

  $failures << message
end

def assert_equal(expected, actual, message)
  return if expected == actual

  $failures << "#{message}: expected #{expected.inspect}, got #{actual.inspect}"
end

def load_workflow(filename)
  path = WORKFLOWS_DIR.join(filename)
  unless path.exist?
    $failures << "Missing workflow file: #{path}"
    return [nil, nil]
  end

  raw = path.read
  data = YAML.safe_load(raw)
  [raw, data]
rescue Psych::SyntaxError => e
  $failures << "YAML syntax error in #{filename}: #{e.message}"
  [nil, nil]
end

def workflow_on(data)
  # Ruby 2.6 Psych parses unquoted `on:` as boolean `true`
  data['on'] || data[true] || {}
end

def check_local_uses_and_checkout(filename, data)
  jobs = data['jobs'] || {}
  jobs.each do |job_name, job|
    if job['uses']&.start_with?('./.github/')
      target = ROOT.join(job['uses'].delete_prefix('./'))
      assert(target.exist?, "#{filename} job #{job_name}: local uses target #{job['uses']} does not exist")
    end

    (job['steps'] || []).each_with_index do |step, idx|
      uses = step['uses']
      next unless uses

      if uses.start_with?('./.github/')
        target = ROOT.join(uses.delete_prefix('./'))
        assert(target.exist?, "#{filename} job #{job_name} step #{idx}: local uses target #{uses} does not exist")
      end

      next unless uses.start_with?('actions/checkout@')

      assert(
        uses.start_with?('actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'),
        "#{filename} job #{job_name}: actions/checkout must be pinned to 3d3c42e5aac5ba805825da76410c181273ba90b1, got #{uses}"
      )
      with_cfg = step['with'] || {}
      assert_equal(
        '.github/actions',
        with_cfg['sparse-checkout'],
        "#{filename} job #{job_name}: actions/checkout sparse-checkout"
      )
      assert_equal(
        false,
        with_cfg['persist-credentials'],
        "#{filename} job #{job_name}: actions/checkout persist-credentials"
      )
    end
  end
end

# 1. deploy-test.yml
deploy_raw, deploy_data = load_workflow('deploy-test.yml')
if deploy_data
  assert_equal(
    { 'group' => 'aws-test-env', 'cancel-in-progress' => false },
    deploy_data['concurrency'],
    'deploy-test.yml top-level concurrency'
  )
  assert(
    !deploy_raw.include?('by upstream-sync.yml'),
    'deploy-test.yml comment on workflow_call must no longer mention single upstream-sync.yml'
  )

  deploy_steps = deploy_data.dig('jobs', 'deploy', 'steps') || []

  restore_step = deploy_steps.find { |s| s['name'] == 'Run db-tools restore' }
  assert(!restore_step.nil?, 'deploy-test.yml must have Run db-tools restore step')
  assert_equal(
    '../../scripts/run-db-tools.sh restore',
    restore_step&.dig('run').to_s.strip,
    'Run db-tools restore must delegate to scripts/run-db-tools.sh restore'
  )

  auto_backup_step = deploy_steps.find { |s| s['name'] == 'Run db-tools backup (auto-destroy)' }
  assert(!auto_backup_step.nil?, 'deploy-test.yml must have Run db-tools backup (auto-destroy) step')
  if auto_backup_step
    assert_equal('auto-backup', auto_backup_step['id'], 'Run db-tools backup (auto-destroy) id')
    assert_equal(
      '../../scripts/run-db-tools.sh backup',
      auto_backup_step['run'].to_s.strip,
      'Run db-tools backup (auto-destroy) must delegate to scripts/run-db-tools.sh backup'
    )
  end

  assert(deploy_steps.none? { |s| s['name'] == 'Debug OIDC token claims' }, 'deploy-test.yml must not keep Debug OIDC token claims step')
  assert(deploy_steps.none? { |s| s['name'] == 'Print environment URLs' }, 'deploy-test.yml must not keep duplicate Print environment URLs step')

  teardown_steps = deploy_data.dig('jobs', 'teardown', 'steps') || []
  teardown_backup_step = teardown_steps.find { |s| s['name'] == 'Run db-tools backup' }
  assert_equal('backup', teardown_backup_step&.dig('id'), 'deploy-test.yml teardown backup id')
  assert_equal(
    '../../scripts/run-db-tools.sh backup',
    teardown_backup_step&.dig('run').to_s.strip,
    'deploy-test.yml teardown backup must delegate to scripts/run-db-tools.sh backup'
  )
  teardown_notify_step = teardown_steps.find { |s| s['name'] == 'Send Telegram — environment destroyed' }
  teardown_msg = teardown_notify_step&.dig('with', 'message').to_s
  assert(
    teardown_msg.include?("steps.backup.outcome == 'success'") && !teardown_msg.include?('• Backup saved ✓'),
    'deploy-test.yml teardown alert must reflect actual backup outcome'
  )

  _backup_raw, backup_data = load_workflow('backup-test.yml')
  if backup_data
    bk_step = (backup_data.dig('jobs', 'backup', 'steps') || []).find { |s| s['name'] == 'Run db-tools backup' }
    assert_equal(
      '../../scripts/run-db-tools.sh backup',
      bk_step&.dig('run').to_s.strip,
      'backup-test.yml must delegate to scripts/run-db-tools.sh backup'
    )
  end

  _destroy_raw, destroy_data = load_workflow('destroy-test.yml')
  if destroy_data
    ds_step = (destroy_data.dig('jobs', 'destroy', 'steps') || []).find { |s| s['name'] == 'Run db-tools backup' }
    ds_run = ds_step&.dig('run').to_s
    assert(
      ds_run.include?('../../scripts/run-db-tools.sh') &&
        ds_run.include?('--allow-missing-outputs') &&
        ds_run.include?('--force'),
      'destroy-test.yml must delegate to scripts/run-db-tools.sh with --allow-missing-outputs and --force'
    )
  end

  assert_equal(
    '${{ steps.auto-destroy.outcome }}',
    deploy_data.dig('jobs', 'deploy', 'outputs', 'auto_destroyed'),
    'deploy-test.yml deploy.outputs.auto_destroyed'
  )

  apply_step = deploy_steps.find { |s| s['name'] == 'Terraform apply' }
  assert_equal('apply', apply_step&.dig('id'), 'Terraform apply step id')
  assert_equal('terraform apply tfplan', apply_step&.dig('run').to_s.strip, 'Terraform apply must apply saved tfplan')

  start_step = deploy_steps.find { |s| s['name'] == 'Start app services' }
  assert(
    !start_step&.dig('run').to_s.include?('services-stable'),
    'Start app services must not duplicate aws ecs wait services-stable'
  )

  wait_step = deploy_steps.find { |s| s['name'] == 'Wait for ECS services to be stable' }
  wait_run = wait_step&.dig('run').to_s
  assert(
    wait_run.include?('--services panel bot cabinet subscription node'),
    'Wait for ECS services to be stable must wait on all 5 services in one call'
  )
  assert(!wait_run.include?('sleep 300'), 'Wait for ECS services to be stable must not sleep 300s')

  smoke_step = deploy_steps.find { |s| s['name'] == 'Smoke tests' }
  smoke_run = smoke_step&.dig('run').to_s
  assert(
    smoke_run.include?('--retry') && smoke_run.include?('--retry-all-errors'),
    'Smoke tests must use curl --retry and --retry-all-errors'
  )

  auto_destroy_step = deploy_steps.find { |s| s['name'] == 'Terraform destroy (auto)' }
  assert(!auto_destroy_step.nil?, 'deploy-test.yml must have Terraform destroy (auto) step')
  if auto_destroy_step
    assert_equal('auto-destroy', auto_destroy_step['id'], 'Terraform destroy (auto) id')
    ad_if = auto_destroy_step['if'].to_s
    assert(
      ad_if.include?('(success() || failure())') &&
        ad_if.include?('inputs.auto_destroy') &&
        ad_if.include?("steps.apply.outcome != 'skipped'") &&
        ad_if.include?("steps.auto-backup.outcome != 'failure'"),
      'Terraform destroy (auto) must run on post-apply failure when auto_destroy is true and auto-backup did not fail'
    )
  end

  notify_fail_job = deploy_data.dig('jobs', 'notify-failure')
  assert(!notify_fail_job.nil?, 'deploy-test.yml must have notify-failure job')
  if notify_fail_job
    assert_equal(['deploy'], Array(notify_fail_job['needs']), 'notify-failure needs')
    assert(notify_fail_job['if'].to_s.include?('failure()'), 'notify-failure if must check failure()')
    nf_step = notify_fail_job.dig('steps', 0) || {}
    assert_equal(
      'appleboy/telegram-action@68ac04bda0e0f4755e24649161566b4b6732cc83',
      nf_step['uses'],
      'notify-failure must use pinned appleboy/telegram-action'
    )
    nf_msg = nf_step.dig('with', 'message').to_s
    assert(
      nf_msg.include?('needs.deploy.outputs.auto_destroyed') && nf_msg.include?('destroy-test.yml'),
      'notify-failure message must report auto_destroyed status and mention destroy-test.yml'
    )
  end
end

# 2. upstream-sync-bot.yml
bot_raw, bot_data = load_workflow('upstream-sync-bot.yml')
if bot_data
  on_cfg = workflow_on(bot_data)
  assert_equal([{ 'cron' => '0 20 * * 5' }], on_cfg['schedule'], 'upstream-sync-bot.yml schedule')
  assert_equal(
    %w[all bot cabinet],
    on_cfg.dig('workflow_dispatch', 'inputs', 'service', 'options'),
    'upstream-sync-bot.yml workflow_dispatch service options'
  )
  assert_equal(
    { 'group' => '${{ github.workflow }}', 'cancel-in-progress' => false },
    bot_data['concurrency'],
    'upstream-sync-bot.yml concurrency'
  )

  jobs = bot_data['jobs'] || {}

  sync_bot_step = jobs.dig('sync-bot', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_bot_step.nil?, 'upstream-sync-bot.yml sync-bot must use ./.github/actions/sync-fork')
  if sync_bot_step
    assert_equal(
      'BEDOLAGA-DEV/remnawave-bedolaga-telegram-bot',
      sync_bot_step.dig('with', 'upstream_repo'),
      'sync-bot upstream_repo'
    )
    assert_equal(
      'amster2k2x/remnawave-bedolaga-telegram-bot',
      sync_bot_step.dig('with', 'target_repo'),
      'sync-bot target_repo'
    )
  end

  sync_cab_step = jobs.dig('sync-cabinet', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_cab_step.nil?, 'upstream-sync-bot.yml sync-cabinet must use ./.github/actions/sync-fork')
  if sync_cab_step
    assert_equal(
      'BEDOLAGA-DEV/bedolaga-cabinet',
      sync_cab_step.dig('with', 'upstream_repo'),
      'sync-cabinet upstream_repo'
    )
    assert_equal(
      'amster2k2x/remnawave-bedolaga-cabinet',
      sync_cab_step.dig('with', 'target_repo'),
      'sync-cabinet target_repo'
    )
  end
  assert(
    !bot_raw.include?('amster2k2x/bedolaga-cabinet'),
    'upstream-sync-bot.yml must not contain amster2k2x/bedolaga-cabinet typo'
  )

  deploy_test_job = jobs['deploy-test'] || {}
  assert_equal('./.github/workflows/deploy-test.yml', deploy_test_job['uses'], 'bot deploy-test uses')
  assert_equal(false, deploy_test_job.dig('with', 'auto_destroy'), 'bot deploy-test auto_destroy')
  assert_equal(%w[build-bot build-cabinet], Array(deploy_test_job['needs']).sort, 'bot deploy-test needs')
  assert(deploy_test_job['if'].to_s.include?('!cancelled()'), 'bot deploy-test if must include !cancelled()')

  deploy_prod_bot = jobs['deploy-prod-bot'] || {}
  assert_equal('./.github/workflows/deploy-prod-bot.yml', deploy_prod_bot['uses'], 'bot deploy-prod-bot uses')
  assert_equal(
    %w[build-bot build-cabinet deploy-test],
    Array(deploy_prod_bot['needs']).sort,
    'bot deploy-prod-bot needs'
  )
  assert(
    deploy_prod_bot.dig('with', 'image_tag').to_s.include?("|| 'latest'"),
    "bot deploy-prod-bot image_tag must fallback with || 'latest'"
  )
  assert(
    deploy_prod_bot.dig('with', 'cabinet_tag').to_s.include?("|| 'latest'"),
    "bot deploy-prod-bot cabinet_tag must fallback with || 'latest'"
  )

  check_local_uses_and_checkout('upstream-sync-bot.yml', bot_data)
end

# 3. upstream-sync-panel.yml
_panel_raw, panel_data = load_workflow('upstream-sync-panel.yml')
if panel_data
  on_cfg = workflow_on(panel_data)
  assert_equal([{ 'cron' => '5 5 * * 6' }], on_cfg['schedule'], 'upstream-sync-panel.yml schedule')
  assert_equal(
    %w[all remnawave-backend remnawave-frontend],
    on_cfg.dig('workflow_dispatch', 'inputs', 'service', 'options'),
    'upstream-sync-panel.yml workflow_dispatch service options'
  )
  assert_equal(
    { 'group' => '${{ github.workflow }}', 'cancel-in-progress' => false },
    panel_data['concurrency'],
    'upstream-sync-panel.yml concurrency'
  )

  jobs = panel_data['jobs'] || {}

  sync_fe = jobs.dig('sync-remnawave-frontend', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_fe.nil?, 'upstream-sync-panel.yml sync-remnawave-frontend must use ./.github/actions/sync-fork')
  if sync_fe
    assert_equal('remnawave/frontend', sync_fe.dig('with', 'upstream_repo'), 'sync-remnawave-frontend upstream_repo')
    assert_equal(
      'amster2k2x/remnawave-frontend',
      sync_fe.dig('with', 'target_repo'),
      'sync-remnawave-frontend target_repo'
    )
  end

  sync_be = jobs.dig('sync-remnawave-backend', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_be.nil?, 'upstream-sync-panel.yml sync-remnawave-backend must use ./.github/actions/sync-fork')
  if sync_be
    assert_equal('remnawave/backend', sync_be.dig('with', 'upstream_repo'), 'sync-remnawave-backend upstream_repo')
    assert_equal(
      'amster2k2x/remnawave-backend',
      sync_be.dig('with', 'target_repo'),
      'sync-remnawave-backend target_repo'
    )
  end

  build_be = jobs['build-remnawave-backend'] || {}
  assert_equal(
    %w[build-remnawave-frontend sync-remnawave-backend sync-remnawave-frontend],
    Array(build_be['needs']).sort,
    'build-remnawave-backend needs'
  )
  build_be_if = build_be['if'].to_s
  assert(
    build_be_if.include?('!cancelled()'),
    'build-remnawave-backend if must check !cancelled()'
  )
  assert(
    build_be_if.include?("needs.sync-remnawave-frontend.result != 'failure'"),
    "build-remnawave-backend if must check needs.sync-remnawave-frontend.result != 'failure'"
  )
  assert(
    build_be_if.include?("needs.sync-remnawave-backend.result != 'failure'"),
    "build-remnawave-backend if must check needs.sync-remnawave-backend.result != 'failure'"
  )
  assert(
    build_be_if.include?("needs.build-remnawave-frontend.result != 'failure'"),
    "build-remnawave-backend if must check needs.build-remnawave-frontend.result != 'failure'"
  )
  assert(
    build_be_if.include?("needs.build-remnawave-frontend.result == 'success'"),
    "build-remnawave-backend if must check needs.build-remnawave-frontend.result == 'success'"
  )

  deploy_test_job = jobs['deploy-test'] || {}
  assert_equal('./.github/workflows/deploy-test.yml', deploy_test_job['uses'], 'panel deploy-test uses')
  assert_equal(false, deploy_test_job.dig('with', 'auto_destroy'), 'panel deploy-test auto_destroy')
  assert_equal(['build-remnawave-backend'], Array(deploy_test_job['needs']), 'panel deploy-test needs')

  deploy_prod_panel = jobs['deploy-prod-panel'] || {}
  assert_equal('./.github/workflows/deploy-prod-panel.yml', deploy_prod_panel['uses'], 'panel deploy-prod-panel uses')
  assert_equal(
    %w[build-remnawave-backend deploy-test],
    Array(deploy_prod_panel['needs']).sort,
    'panel deploy-prod-panel needs'
  )
  assert_equal(
    '${{ needs.build-remnawave-backend.outputs.version }}',
    deploy_prod_panel.dig('with', 'image_tag'),
    'panel deploy-prod-panel image_tag'
  )

  check_local_uses_and_checkout('upstream-sync-panel.yml', panel_data)
end

# 4. upstream-sync-sub.yml
sub_raw, sub_data = load_workflow('upstream-sync-sub.yml')
if sub_data
  on_cfg = workflow_on(sub_data)
  assert_equal([{ 'cron' => '15 5 * * 6' }], on_cfg['schedule'], 'upstream-sync-sub.yml schedule')
  assert(on_cfg.key?('workflow_dispatch'), 'upstream-sync-sub.yml must enable workflow_dispatch')
  assert(
    on_cfg.dig('workflow_dispatch', 'inputs', 'service').nil?,
    'upstream-sync-sub.yml workflow_dispatch must not have service input'
  )
  assert_equal(
    { 'group' => '${{ github.workflow }}', 'cancel-in-progress' => false },
    sub_data['concurrency'],
    'upstream-sync-sub.yml concurrency'
  )

  jobs = sub_data['jobs'] || {}

  sync_sub = jobs.dig('sync-subscription-page', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_sub.nil?, 'upstream-sync-sub.yml sync-subscription-page must use ./.github/actions/sync-fork')
  if sync_sub
    assert_equal(
      'remnawave/subscription-page',
      sync_sub.dig('with', 'upstream_repo'),
      'sync-subscription-page upstream_repo'
    )
    assert_equal(
      'amster2k2x/remnawave-subscription-page',
      sync_sub.dig('with', 'target_repo'),
      'sync-subscription-page target_repo'
    )
  end

  build_sub = jobs['build-subscription-page'] || {}
  assert_equal(
    './.github/workflows/build-and-push-rw-subscription-page.yml',
    build_sub['uses'],
    'build-subscription-page uses'
  )

  deploy_prod_sub = jobs['deploy-prod-sub'] || {}
  assert_equal('./.github/workflows/deploy-prod-sub.yml', deploy_prod_sub['uses'], 'sub deploy-prod-sub uses')
  assert_equal(
    ['build-subscription-page'],
    Array(deploy_prod_sub['needs']),
    'sub deploy-prod-sub needs'
  )
  assert_equal(
    '${{ needs.build-subscription-page.outputs.version }}',
    deploy_prod_sub.dig('with', 'image_tag'),
    'sub deploy-prod-sub image_tag'
  )

  assert(
    !sub_raw.include?('deploy-test.yml'),
    'upstream-sync-sub.yml must not reference deploy-test.yml'
  )

  check_local_uses_and_checkout('upstream-sync-sub.yml', sub_data)
end

# 5. upstream-sync-node.yml
node_raw, node_data = load_workflow('upstream-sync-node.yml')
if node_data
  on_cfg = workflow_on(node_data)
  assert_equal([{ 'cron' => '25 5 * * 6' }], on_cfg['schedule'], 'upstream-sync-node.yml schedule')
  assert(on_cfg.key?('workflow_dispatch'), 'upstream-sync-node.yml must enable workflow_dispatch')
  assert(
    on_cfg.dig('workflow_dispatch', 'inputs', 'service').nil?,
    'upstream-sync-node.yml workflow_dispatch must not have service input'
  )
  assert_equal(
    { 'group' => '${{ github.workflow }}', 'cancel-in-progress' => false },
    node_data['concurrency'],
    'upstream-sync-node.yml concurrency'
  )

  jobs = node_data['jobs'] || {}

  sync_node = jobs.dig('sync-remnawave-node', 'steps')&.find { |s| s['uses'] == './.github/actions/sync-fork' }
  assert(!sync_node.nil?, 'upstream-sync-node.yml sync-remnawave-node must use ./.github/actions/sync-fork')
  if sync_node
    assert_equal('remnawave/node', sync_node.dig('with', 'upstream_repo'), 'sync-remnawave-node upstream_repo')
    assert_equal(
      'amster2k2x/remnawave-node',
      sync_node.dig('with', 'target_repo'),
      'sync-remnawave-node target_repo'
    )
  end

  build_node = jobs['build-remnawave-node'] || {}
  assert_equal(
    './.github/workflows/build-and-push-rw-node.yml',
    build_node['uses'],
    'build-remnawave-node uses'
  )

  deploy_prod_nodes = jobs['deploy-prod-nodes'] || {}
  assert_equal('./.github/workflows/deploy-prod-nodes.yml', deploy_prod_nodes['uses'], 'node deploy-prod-nodes uses')
  assert_equal(
    ['build-remnawave-node'],
    Array(deploy_prod_nodes['needs']),
    'node deploy-prod-nodes needs'
  )
  assert_equal(
    '${{ needs.build-remnawave-node.outputs.version }}',
    deploy_prod_nodes.dig('with', 'image_tag'),
    'node deploy-prod-nodes image_tag'
  )

  assert(
    !node_raw.include?('deploy-test.yml'),
    'upstream-sync-node.yml must not reference deploy-test.yml'
  )

  check_local_uses_and_checkout('upstream-sync-node.yml', node_data)
end

# 6. deploy-prod-nodes.yml (12-node canary rollout)
prod_nodes_raw, prod_nodes_data = load_workflow('deploy-prod-nodes.yml')
if prod_nodes_data
  on_cfg = workflow_on(prod_nodes_data)
  assert_equal('latest', on_cfg.dig('workflow_dispatch', 'inputs', 'image_tag', 'default'), 'deploy-prod-nodes.yml workflow_dispatch image_tag default')
  assert_equal('latest', on_cfg.dig('workflow_call', 'inputs', 'image_tag', 'default'), 'deploy-prod-nodes.yml workflow_call image_tag default')
  assert_equal('string', on_cfg.dig('workflow_call', 'inputs', 'image_tag', 'type'), 'deploy-prod-nodes.yml workflow_call image_tag type')

  jobs = prod_nodes_data['jobs'] || {}
  assert(!jobs.key?('approve-prod'), 'deploy-prod-nodes.yml must not have legacy approve-prod gate')
  assert(!jobs.key?('deploy-node'), 'deploy-prod-nodes.yml must not have legacy deploy-node job')

  notify_start = jobs['notify-start'] || {}
  assert_equal('ubuntu-latest', notify_start['runs-on'], 'notify-start runs-on')
  start_msg = notify_start.dig('steps', 0, 'with', 'message').to_s
  assert(start_msg.include?('Canary'), 'notify-start Telegram message must mention Canary')

  deploy_canary = jobs['deploy-canary'] || {}
  assert_equal(['notify-start'], Array(deploy_canary['needs']), 'deploy-canary needs')
  assert_equal('self-hosted', deploy_canary['runs-on'], 'deploy-canary runs-on')
  assert_equal(10, deploy_canary['timeout-minutes'], 'deploy-canary timeout-minutes')
  assert(deploy_canary['environment'].nil?, 'deploy-canary must not have environment gate (auto-deploy)')
  canary_deploy_step = deploy_canary.dig('steps')&.find { |s| s['uses'] == './.github/actions/deploy-node' }
  assert(!canary_deploy_step.nil?, 'deploy-canary must use ./.github/actions/deploy-node')
  assert_equal('node-01', canary_deploy_step&.dig('with', 'node'), 'deploy-canary node')
  assert_equal('PROD_NODE_01_HOST', canary_deploy_step&.dig('with', 'host_secret_name'), 'deploy-canary host_secret_name')
  assert_equal('${{ secrets.PROD_NODE_01_HOST }}', canary_deploy_step&.dig('with', 'host'), 'deploy-canary host')
  assert_equal('${{ secrets.PROD_SSH_KEY }}', canary_deploy_step&.dig('with', 'ssh_key'), 'deploy-canary ssh_key')
  assert_equal("${{ inputs.image_tag || 'latest' }}", canary_deploy_step&.dig('with', 'image_tag'), 'deploy-canary image_tag')

  notify_canary = jobs['notify-canary'] || {}
  assert_equal(['deploy-canary'], Array(notify_canary['needs']), 'notify-canary needs')
  assert_equal('ubuntu-latest', notify_canary['runs-on'], 'notify-canary runs-on')

  approve_wave2 = jobs['approve-wave-2'] || {}
  assert_equal(['deploy-canary'], Array(approve_wave2['needs']), 'approve-wave-2 needs')
  assert_equal('ubuntu-latest', approve_wave2['runs-on'], 'approve-wave-2 runs-on')
  assert_equal('prod-nodes-wave-2', approve_wave2['environment'], 'approve-wave-2 environment')

  deploy_wave2 = jobs['deploy-wave-2'] || {}
  assert_equal(['approve-wave-2'], Array(deploy_wave2['needs']), 'deploy-wave-2 needs')
  assert_equal('self-hosted', deploy_wave2['runs-on'], 'deploy-wave-2 runs-on')
  assert_equal(10, deploy_wave2['timeout-minutes'], 'deploy-wave-2 timeout-minutes')
  assert_equal(false, deploy_wave2.dig('strategy', 'fail-fast'), 'deploy-wave-2 fail-fast')
  assert_equal(2, deploy_wave2.dig('strategy', 'max-parallel'), 'deploy-wave-2 max-parallel')
  expected_wave2 = [
    { 'node' => 'node-02', 'host_secret' => 'PROD_NODE_02_HOST' },
    { 'node' => 'node-03', 'host_secret' => 'PROD_NODE_03_HOST' }
  ]
  assert_equal(expected_wave2, deploy_wave2.dig('strategy', 'matrix', 'include'), 'deploy-wave-2 matrix')
  wave2_deploy_step = deploy_wave2.dig('steps')&.find { |s| s['uses'] == './.github/actions/deploy-node' }
  assert(!wave2_deploy_step.nil?, 'deploy-wave-2 must use ./.github/actions/deploy-node')
  assert_equal('${{ matrix.node }}', wave2_deploy_step&.dig('with', 'node'), 'deploy-wave-2 node')
  assert_equal('${{ matrix.host_secret }}', wave2_deploy_step&.dig('with', 'host_secret_name'), 'deploy-wave-2 host_secret_name')
  assert_equal('${{ secrets[matrix.host_secret] }}', wave2_deploy_step&.dig('with', 'host'), 'deploy-wave-2 host')
  assert_equal('${{ secrets.PROD_SSH_KEY }}', wave2_deploy_step&.dig('with', 'ssh_key'), 'deploy-wave-2 ssh_key')
  assert_equal("${{ inputs.image_tag || 'latest' }}", wave2_deploy_step&.dig('with', 'image_tag'), 'deploy-wave-2 image_tag')

  notify_wave2 = jobs['notify-wave-2'] || {}
  assert_equal(['deploy-wave-2'], Array(notify_wave2['needs']), 'notify-wave-2 needs')
  assert_equal('ubuntu-latest', notify_wave2['runs-on'], 'notify-wave-2 runs-on')

  approve_fleet = jobs['approve-fleet'] || {}
  assert_equal(['deploy-wave-2'], Array(approve_fleet['needs']), 'approve-fleet needs')
  assert_equal('ubuntu-latest', approve_fleet['runs-on'], 'approve-fleet runs-on')
  assert_equal('prod-nodes-fleet', approve_fleet['environment'], 'approve-fleet environment')
  assert(approve_wave2['environment'] != approve_fleet['environment'], 'gate environments must be distinct')

  deploy_fleet = jobs['deploy-fleet'] || {}
  assert_equal(['approve-fleet'], Array(deploy_fleet['needs']), 'deploy-fleet needs')
  assert_equal('self-hosted', deploy_fleet['runs-on'], 'deploy-fleet runs-on')
  assert_equal(10, deploy_fleet['timeout-minutes'], 'deploy-fleet timeout-minutes')
  assert_equal(false, deploy_fleet.dig('strategy', 'fail-fast'), 'deploy-fleet fail-fast')
  assert_equal(2, deploy_fleet.dig('strategy', 'max-parallel'), 'deploy-fleet max-parallel')
  expected_fleet = (4..12).map do |i|
    num = format('%02d', i)
    { 'node' => "node-#{num}", 'host_secret' => "PROD_NODE_#{num}_HOST" }
  end
  assert_equal(expected_fleet, deploy_fleet.dig('strategy', 'matrix', 'include'), 'deploy-fleet matrix')
  fleet_deploy_step = deploy_fleet.dig('steps')&.find { |s| s['uses'] == './.github/actions/deploy-node' }
  assert(!fleet_deploy_step.nil?, 'deploy-fleet must use ./.github/actions/deploy-node')
  assert_equal('${{ matrix.node }}', fleet_deploy_step&.dig('with', 'node'), 'deploy-fleet node')
  assert_equal('${{ matrix.host_secret }}', fleet_deploy_step&.dig('with', 'host_secret_name'), 'deploy-fleet host_secret_name')
  assert_equal('${{ secrets[matrix.host_secret] }}', fleet_deploy_step&.dig('with', 'host'), 'deploy-fleet host')
  assert_equal('${{ secrets.PROD_SSH_KEY }}', fleet_deploy_step&.dig('with', 'ssh_key'), 'deploy-fleet ssh_key')
  assert_equal("${{ inputs.image_tag || 'latest' }}", fleet_deploy_step&.dig('with', 'image_tag'), 'deploy-fleet image_tag')

  all_nodes = [{ 'node' => 'node-01', 'host_secret' => 'PROD_NODE_01_HOST' }] +
              Array(deploy_wave2.dig('strategy', 'matrix', 'include')) +
              Array(deploy_fleet.dig('strategy', 'matrix', 'include'))
  expected_all = (1..12).map do |i|
    num = format('%02d', i)
    { 'node' => "node-#{num}", 'host_secret' => "PROD_NODE_#{num}_HOST" }
  end
  assert_equal(expected_all, all_nodes, 'deploy-prod-nodes.yml must cover all 12 unique nodes node-01..node-12')

  notify_result = jobs['notify-result'] || {}
  assert_equal('ubuntu-latest', notify_result['runs-on'], 'notify-result runs-on')
  assert_equal('always()', notify_result['if'], 'notify-result if')
  assert_equal(
    %w[approve-fleet approve-wave-2 deploy-canary deploy-fleet deploy-wave-2],
    Array(notify_result['needs']).sort,
    'notify-result needs'
  )
  dl_step = notify_result.dig('steps')&.find { |s| s['uses']&.start_with?('actions/download-artifact@') }
  assert_equal(true, dl_step&.dig('continue-on-error'), 'notify-result download-artifact continue-on-error')
  sum_step = notify_result.dig('steps')&.find { |s| s['id'] == 'summarize' }
  sum_run = sum_step&.dig('run').to_s
  assert(sum_run.include?('[ -e "$f" ] || continue'), 'notify-result summarize must guard empty glob')
  assert(sum_run.include?('Stopped at Approval Gate'), 'notify-result summarize must distinguish Stopped at Approval Gate')

  check_local_uses_and_checkout('deploy-prod-nodes.yml', prod_nodes_data)

  jobs.each do |job_name, job|
    (job['steps'] || []).each do |step|
      uses = step['uses']
      next unless uses && !uses.start_with?('./')

      assert(
        uses.match?(/\A[^@]+@[0-9a-f]{40}\z/),
        "deploy-prod-nodes.yml job #{job_name}: action #{uses} must be pinned to a 40-char SHA"
      )
    end
  end
end

# 7. Cleanup & Documentation
assert(
  !WORKFLOWS_DIR.join('upstream-sync.yml').exist?,
  '.github/workflows/upstream-sync.yml must not exist'
)

Dir.glob(WORKFLOWS_DIR.join('*.{yml,yaml}').to_s).sort.each do |wf_path|
  YAML.load_file(wf_path)
rescue Psych::SyntaxError => e
  $failures << "YAML syntax error in #{Pathname.new(wf_path).basename}: #{e.message}"
end

required_docs = [
  ROOT.join('README.md'),
  WORKFLOWS_DIR.join('deploy-test.yml')
]
optional_docs = [ROOT.join('.docs', 'ROADMAP.md')].select(&:exist?)

(required_docs + optional_docs).each do |doc_path|
  content = doc_path.read
  assert(
    !content.match?(/\bupstream-sync\.yml\b/),
    "#{doc_path.relative_path_from(ROOT)} must not contain bare upstream-sync.yml reference"
  )
end

readme_content = ROOT.join('README.md').read
%w[
  upstream-sync-bot.yml
  upstream-sync-panel.yml
  upstream-sync-sub.yml
  upstream-sync-node.yml
].each do |wf_name|
  assert(
    readme_content.include?(wf_name),
    "README.md must list #{wf_name}"
  )
end

assert(
  readme_content.include?('Canary node fleet deploy (1 → 2 → 9 across 12 nodes)') &&
    !readme_content.include?('Sequential node fleet deploy'),
  'README.md must document deploy-prod-nodes.yml as canary (not Sequential node fleet deploy)'
)

# 8. Blue-green Telegram webhook re-registration
reregister_script = ROOT.join('scripts', 'reregister-telegram-webhook.sh')
assert(reregister_script.exist?, 'scripts/reregister-telegram-webhook.sh must exist')
assert(reregister_script.executable?, 'scripts/reregister-telegram-webhook.sh must be executable')

_prod_bot_raw, prod_bot_data = load_workflow('deploy-prod-bot.yml')
if prod_bot_data
  jobs = prod_bot_data['jobs'] || {}
  assert(!jobs.key?('register-webhook'), 'deploy-prod-bot.yml must not have legacy register-webhook job')
  assert_equal(
    true,
    jobs.dig('deploy-bot', 'with', 'reregister_telegram_webhook'),
    'deploy-prod-bot.yml deploy-bot must enable reregister_telegram_webhook'
  )
  assert(
    Array(jobs.dig('deploy-cabinet', 'needs')).include?('deploy-bot'),
    'deploy-prod-bot.yml deploy-cabinet must depend on deploy-bot'
  )
end

_apps_tpl_raw, apps_tpl_data = load_workflow('deploy-prod-apps-template.yml')
if apps_tpl_data
  on_cfg = workflow_on(apps_tpl_data)
  reregister_input = on_cfg.dig('workflow_call', 'inputs', 'reregister_telegram_webhook') || {}
  assert_equal('boolean', reregister_input['type'], 'deploy-prod-apps-template.yml reregister_telegram_webhook type')
  assert_equal(false, reregister_input['default'], 'deploy-prod-apps-template.yml reregister_telegram_webhook default')

  jobs = apps_tpl_data['jobs'] || {}
  deploy_steps = jobs.dig('blue-green-deploy', 'steps') || []

  copy_step = deploy_steps.find { |s| s['name'] == 'Copy helper scripts to VPS' }
  copy_run = copy_step&.dig('run').to_s
  assert(
    copy_run.include?('scripts/reregister-telegram-webhook.sh') &&
      copy_run.include?('chmod +x') &&
      copy_run.include?('/tmp/reregister-telegram-webhook.sh'),
    'deploy-prod-apps-template.yml must copy and chmod +x reregister-telegram-webhook.sh'
  )

  pre_snap_step = deploy_steps.find { |s| s['name'] == 'Snapshot Telegram webhook (pre-deploy)' }
  assert(!pre_snap_step.nil?, 'deploy-prod-apps-template.yml must have Snapshot Telegram webhook (pre-deploy) step')
  if pre_snap_step
    assert(
      pre_snap_step['if'].to_s.include?('inputs.reregister_telegram_webhook'),
      'Snapshot Telegram webhook (pre-deploy) must be gated by inputs.reregister_telegram_webhook'
    )
    assert(
      pre_snap_step['run'].to_s.include?('/tmp/reregister-telegram-webhook.sh snapshot') &&
        pre_snap_step['run'].to_s.include?('${{ inputs.service_name }}-${{ steps.current-slot.outputs.active }}'),
      'Snapshot Telegram webhook (pre-deploy) must snapshot active slot'
    )
  end

  post_snap_step = deploy_steps.find { |s| s['name'] == 'Snapshot Telegram webhook (post-swap)' }
  assert(!post_snap_step.nil?, 'deploy-prod-apps-template.yml must have Snapshot Telegram webhook (post-swap) step')
  if post_snap_step
    assert(
      post_snap_step['if'].to_s.include?('inputs.reregister_telegram_webhook') &&
        post_snap_step['if'].to_s.include?("steps.swap.outcome == 'success'"),
      'Snapshot Telegram webhook (post-swap) must be gated by inputs.reregister_telegram_webhook and swap success'
    )
    assert(
      post_snap_step['run'].to_s.include?('/tmp/reregister-telegram-webhook.sh snapshot') &&
        post_snap_step['run'].to_s.include?('${{ inputs.service_name }}-${{ steps.current-slot.outputs.target }}'),
      'Snapshot Telegram webhook (post-swap) must snapshot target slot'
    )
  end

  stop_idx = deploy_steps.index { |s| s['name'] == 'Stop old slot' }
  restore_idx = deploy_steps.index { |s| s['name'] == 'Re-register Telegram webhook' }
  assert(!stop_idx.nil?, 'deploy-prod-apps-template.yml must have Stop old slot step')
  assert(!restore_idx.nil?, 'deploy-prod-apps-template.yml must have Re-register Telegram webhook step')
  if stop_idx && restore_idx
    assert(restore_idx > stop_idx, 'Re-register Telegram webhook must run AFTER Stop old slot')
    restore_step = deploy_steps[restore_idx]
    assert(
      restore_step['if'].to_s.include?('inputs.reregister_telegram_webhook') &&
        restore_step['if'].to_s.include?("steps.swap.outcome == 'success'"),
      'Re-register Telegram webhook must be gated by inputs.reregister_telegram_webhook and swap success'
    )
    assert(
      restore_step['run'].to_s.include?('/tmp/reregister-telegram-webhook.sh restore') &&
        restore_step['run'].to_s.include?('${{ inputs.service_name }}-${{ steps.current-slot.outputs.target }}'),
      'Re-register Telegram webhook must restore on target slot'
    )
  end

  rollback_step = deploy_steps.find { |s| s['id'] == 'rollback' }
  assert(!rollback_step.nil?, 'deploy-prod-apps-template.yml must have rollback step')
  if rollback_step
    assert(
      rollback_step['if'].to_s.include?("steps.swap.outcome != 'success'"),
      'Rollback must guard with steps.swap.outcome != success'
    )
    rb_run = rollback_step['run'].to_s
    assert(
      rb_run.include?('inputs.reregister_telegram_webhook') &&
        rb_run.include?('/tmp/reregister-telegram-webhook.sh restore') &&
        rb_run.include?('${{ inputs.service_name }}-${{ steps.current-slot.outputs.active }}'),
      'Rollback must restore Telegram webhook on active slot when reregister_telegram_webhook is true'
    )
  end

  notify_msg = jobs.dig('notify-result', 'steps', 0, 'with', 'message').to_s
  assert(
    notify_msg.include?("needs.blue-green-deploy.outputs.rolled_back == 'true'") &&
      notify_msg.include?('Rolled Back') &&
      notify_msg.include?('Manual Check Required'),
    'deploy-prod-apps-template.yml notify-result must gate Rolled Back on rolled_back output and report Manual Check Required otherwise'
  )

  jobs.each do |job_name, job|
    (job['steps'] || []).each do |step|
      uses = step['uses']
      next unless uses

      assert(
        uses.match?(/\A[^@]+@[0-9a-f]{40}\z/),
        "deploy-prod-apps-template.yml job #{job_name}: action #{uses} must be pinned to a 40-char SHA"
      )
    end
  end
end

# 9. Version & image_tag validation (shell injection hardening)
TAG_REGEX = '^[0-9A-Za-z_][0-9A-Za-z._-]{0,127}$'

%w[deploy-prod-apps-template.yml deploy-prod-sub.yml deploy-prod-nodes.yml].each do |wf_name|
  _raw, data = load_workflow(wf_name)
  next unless data

  (data['jobs'] || {}).each do |job_name, job|
    (job['steps'] || []).each_with_index do |step, idx|
      run_script = step['run'].to_s
      assert(
        !run_script.include?('inputs.image_tag'),
        "#{wf_name} job #{job_name} step #{idx}: must not interpolate inputs.image_tag in run:"
      )
    end
  end
end

_build_tpl_raw, build_tpl_data = load_workflow('build-and-push-template.yml')
if build_tpl_data
  ver_step = build_tpl_data.dig('jobs', 'prepare', 'steps')&.find { |s| s['id'] == 'get-version' }
  ver_run = ver_step&.dig('run').to_s
  assert(
    ver_run.include?(TAG_REGEX) && ver_run.include?('"null"'),
    'build-and-push-template.yml prepare get-version must validate VERSION with OCI tag regex and reject null'
  )

  inspect_step = build_tpl_data.dig('jobs', 'merge-manifests', 'steps')&.find { |s| s['name'] == 'Inspect' }
  assert(!inspect_step.nil?, 'build-and-push-template.yml merge-manifests must have Inspect step')
  if inspect_step
    assert(
      !inspect_step['run'].to_s.include?('needs.prepare.outputs.version'),
      'build-and-push-template.yml Inspect must not interpolate needs.prepare.outputs.version in run:'
    )
    assert_equal(
      '${{ needs.prepare.outputs.version }}',
      inspect_step.dig('env', 'VERSION'),
      'build-and-push-template.yml Inspect must pass VERSION via env'
    )
    assert_equal(
      '${{ inputs.image }}',
      inspect_step.dig('env', 'IMAGE'),
      'build-and-push-template.yml Inspect must pass IMAGE via env'
    )
  end
end

_fe_raw, fe_data = load_workflow('build-and-push-rw-frontend.yml')
if fe_data
  fe_ver_step = fe_data.dig('jobs', 'build-frontend', 'steps')&.find { |s| s['id'] == 'get-version' }
  fe_ver_run = fe_ver_step&.dig('run').to_s
  assert(
    fe_ver_run.include?(TAG_REGEX) && fe_ver_run.include?('"null"'),
    'build-and-push-rw-frontend.yml get-version must validate VERSION with OCI tag regex and reject null'
  )
end

{
  'deploy-prod-apps-template.yml' => 'blue-green-deploy',
  'deploy-prod-sub.yml' => 'deploy-sub'
}.each do |wf_name, job_name|
  _raw, data = load_workflow(wf_name)
  next unless data

  validate_step = data.dig('jobs', job_name, 'steps')&.first
  assert_equal('Validate image_tag', validate_step&.dig('name'), "#{wf_name} #{job_name} first step must validate image_tag")
  assert(
    validate_step&.dig('run').to_s.include?(TAG_REGEX),
    "#{wf_name} #{job_name} Validate image_tag must use OCI tag regex"
  )
  assert_equal(
    "${{ inputs.image_tag || 'latest' }}",
    validate_step&.dig('env', 'IMAGE_TAG'),
    "#{wf_name} #{job_name} Validate image_tag must read IMAGE_TAG from env"
  )
end

deploy_node_action_path = ROOT.join('.github', 'actions', 'deploy-node', 'action.yml')
assert(deploy_node_action_path.exist?, '.github/actions/deploy-node/action.yml must exist')
if deploy_node_action_path.exist?
  action_data = YAML.safe_load(deploy_node_action_path.read)
  action_steps = action_data.dig('runs', 'steps') || []
  action_steps.each do |step|
    uses = step['uses']
    next unless uses

    assert(uses.match?(/\A[^@]+@[0-9a-f]{40}\z/), "deploy-node action #{uses} must be pinned to a 40-char SHA")
  end
  dep_step = action_steps.find { |s| s['id'] == 'deploy' }
  assert(dep_step&.dig('run').to_s.include?(TAG_REGEX), 'deploy-node action deploy step must validate IMAGE_TAG with OCI tag regex')
  assert_equal("${{ inputs.image_tag || 'latest' }}", dep_step&.dig('env', 'IMAGE_TAG'), 'deploy-node action deploy step must pass IMAGE_TAG via env')
  keyscan_step = action_steps.find { |s| s['run'].to_s.include?('ssh-keyscan') }
  assert(
    keyscan_step&.dig('run').to_s.include?('mktemp') &&
      keyscan_step&.dig('run').to_s.include?('[ ! -s "$KNOWN_HOSTS" ]') &&
      keyscan_step&.dig('run').to_s.include?('SSH_KNOWN_HOSTS='),
    'deploy-node action ssh-keyscan must use checked mktemp SSH_KNOWN_HOSTS file'
  )
  assert(
    dep_step&.dig('run').to_s.include?('-o UserKnownHostsFile="$SSH_KNOWN_HOSTS"') &&
      dep_step&.dig('run').to_s.include?('-o StrictHostKeyChecking=yes'),
    'deploy-node action ssh must use SSH_KNOWN_HOSTS and StrictHostKeyChecking=yes'
  )
  upload_step = action_steps.find { |s| s['uses']&.start_with?('actions/upload-artifact@') }
  assert_equal('node-result-${{ inputs.node }}', upload_step&.dig('with', 'name'), 'deploy-node action upload artifact name')
end

# Behavioral bash check of the exact validation regex
%w[latest 1.4.2 v2.0.0-rc.1 abc_123].each do |valid_tag|
  ok = system('bash', '-c', '[[ "$1" =~ ^[0-9A-Za-z_][0-9A-Za-z._-]{0,127}$ ]]', '_', valid_tag)
  assert(ok, "OCI tag regex must accept valid tag #{valid_tag.inspect}")
end

['', '-flag', '1.0.0; id', '$(whoami)', '`id`', '1.0.0 2.0.0', "1.0.0\n2.0.0"].each do |bad_tag|
  ok = system('bash', '-c', '[[ "$1" =~ ^[0-9A-Za-z_][0-9A-Za-z._-]{0,127}$ ]]', '_', bad_tag)
  assert(!ok, "OCI tag regex must reject invalid tag #{bad_tag.inspect}")
end

ver_null_ok = system('bash', '-c', '[[ -n "$1" && "$1" != "null" && "$1" =~ ^[0-9A-Za-z_][0-9A-Za-z._-]{0,127}$ ]]', '_', 'null')
assert(!ver_null_ok, 'Version validation must reject literal "null"')

# 10. Prod deploy concurrency & ephemeral known_hosts
if apps_tpl_data
  assert_equal(
    { 'group' => 'deploy-prod-${{ inputs.ssh_host_secret }}', 'cancel-in-progress' => false },
    apps_tpl_data.dig('jobs', 'blue-green-deploy', 'concurrency'),
    'deploy-prod-apps-template.yml blue-green-deploy concurrency'
  )
end

_prod_sub_raw, prod_sub_data = load_workflow('deploy-prod-sub.yml')
if prod_sub_data
  assert_equal(
    { 'group' => 'deploy-prod-PROD_BOT_VPS_HOST', 'cancel-in-progress' => false },
    prod_sub_data.dig('jobs', 'deploy-sub', 'concurrency'),
    'deploy-prod-sub.yml deploy-sub concurrency'
  )
  sub_start_msg = prod_sub_data.dig('jobs', 'notify-start', 'steps', 0, 'with', 'message').to_s
  assert_equal(
    1,
    sub_start_msg.scan('Prod Subscription Page Deploy Started').size,
    'deploy-prod-sub.yml notify-start must not duplicate banner'
  )
  assert(
    sub_start_msg.include?("inputs.image_tag || 'latest'"),
    'deploy-prod-sub.yml notify-start must fallback image_tag to latest'
  )
  sub_result_msg = prod_sub_data.dig('jobs', 'notify-result', 'steps', 0, 'with', 'message').to_s
  assert(
    sub_result_msg.include?("inputs.image_tag || 'latest'"),
    'deploy-prod-sub.yml notify-result must fallback image_tag to latest'
  )
end

if prod_nodes_data
  assert_equal(
    { 'group' => 'deploy-prod-nodes', 'cancel-in-progress' => false },
    prod_nodes_data['concurrency'],
    'deploy-prod-nodes.yml top-level concurrency'
  )
end

%w[deploy-prod-apps-template.yml deploy-prod-sub.yml deploy-prod-nodes.yml].each do |wf_name|
  raw, data = load_workflow(wf_name)
  next unless data

  assert(!raw.include?('~/.ssh/known_hosts'), "#{wf_name} must not append to ~/.ssh/known_hosts")

  (data['jobs'] || {}).each do |job_name, job|
    (job['steps'] || []).each_with_index do |step, idx|
      run_script = step['run'].to_s
      next if run_script.empty?

      if run_script.include?('ssh-keyscan')
        assert(
          run_script.include?('mktemp') &&
            run_script.include?('[ ! -s "$KNOWN_HOSTS" ]') &&
            run_script.include?('SSH_KNOWN_HOSTS='),
          "#{wf_name} job #{job_name} step #{idx}: ssh-keyscan must write to a checked mktemp SSH_KNOWN_HOSTS file"
        )
      end

      run_script.each_line do |line|
        next unless line.match?(/(^|[(\s])(ssh|scp)\s+/)

        assert(
          line.include?('-o UserKnownHostsFile="$SSH_KNOWN_HOSTS"') &&
            line.include?('-o StrictHostKeyChecking=yes'),
          "#{wf_name} job #{job_name} step #{idx}: ssh/scp call must use SSH_KNOWN_HOSTS and StrictHostKeyChecking=yes (#{line.strip})"
        )
      end
    end
  end
end

# 11. db-tools backup/restore scripts must not enable shell tracing (secret leak guard)
%w[backup.sh restore.sh].each do |script_name|
  script_path = ROOT.join('scripts', script_name)
  assert(script_path.exist?, "scripts/#{script_name} must exist")
  next unless script_path.exist?

  content = script_path.read
  assert(content.match?(/^set -eu\b/), "scripts/#{script_name} must use set -eu")
  assert(
    !content.match?(/^set\s+-[a-zA-Z]*[xv][a-zA-Z]*/) &&
      !content.match?(/^set\s+-o\s+(xtrace|verbose)\b/),
    "scripts/#{script_name} must not enable shell tracing (-x/-v/xtrace/verbose)"
  )
end

# 12. build-and-push-template.yml source commit SHA & Telegram result alerts
if build_tpl_data
  prepare_job = build_tpl_data.dig('jobs', 'prepare') || {}
  assert_equal(
    '${{ steps.commit-sha.outputs.sha }}',
    prepare_job.dig('outputs', 'commit_sha'),
    'build-and-push-template.yml prepare must export commit_sha output'
  )
  commit_step = (prepare_job['steps'] || []).find { |s| s['id'] == 'commit-sha' }
  assert(!commit_step.nil?, 'build-and-push-template.yml prepare must have commit-sha step')
  assert(
    commit_step&.dig('run').to_s.include?('git rev-parse HEAD'),
    'build-and-push-template.yml commit-sha step must run git rev-parse HEAD'
  )

  build_step = (build_tpl_data.dig('jobs', 'build-images', 'steps') || []).find { |s| s['id'] == 'build' }
  build_args = build_step&.dig('with', 'build-args').to_s
  assert(
    build_args.include?("__RW_METADATA_GIT_BACKEND_COMMIT={0}', needs.prepare.outputs.commit_sha"),
    'build-and-push-template.yml must pass needs.prepare.outputs.commit_sha for __RW_METADATA_GIT_BACKEND_COMMIT'
  )
  assert(
    !build_args.include?('__RW_METADATA_GIT_BACKEND_COMMIT={0}\', github.sha'),
    'build-and-push-template.yml must not pass github.sha for __RW_METADATA_GIT_BACKEND_COMMIT'
  )

  notify_job = build_tpl_data.dig('jobs', 'notify-tg-result') || {}
  assert_equal(
    %w[build-images merge-manifests prepare scan-images secret-scan],
    Array(notify_job['needs']).sort,
    'build-and-push-template.yml notify-tg-result needs'
  )
  notify_msg = notify_job.dig('steps', 0, 'with', 'message').to_s
  assert(
    notify_msg.include?('needs.secret-scan.result') &&
      notify_msg.include?('needs.build-images.result'),
    'build-and-push-template.yml notify-tg-result must report secret-scan and build-images results'
  )
  assert(
    notify_msg.include?('https://github.com/${{ github.repository }}/actions/runs/${{ github.run_id }}'),
    'build-and-push-template.yml notify-tg-result must link to github.repository workflow run'
  )
  assert(
    !notify_msg.include?('https://github.com/${{ inputs.repo }}/actions/runs/'),
    'build-and-push-template.yml notify-tg-result must not link to inputs.repo workflow run'
  )
end

# 13. Prod node compose image matches build-and-push-rw-node.yml
_build_node_raw, build_node_data = load_workflow('build-and-push-rw-node.yml')
node_compose_path = ROOT.join('docker', 'compose', 'prod', 'docker-compose-node.yml')
assert(node_compose_path.exist?, 'docker/compose/prod/docker-compose-node.yml must exist')
if build_node_data && node_compose_path.exist?
  expected_dh_image = build_node_data.dig('jobs', 'build', 'with', 'dockerhub_image')
  compose_data = YAML.safe_load(node_compose_path.read, aliases: true)
  assert_equal(
    "#{expected_dh_image}:${IMAGE_TAG:-latest}",
    compose_data.dig('services', 'remnanode', 'image'),
    'docker-compose-node.yml remnanode image must match build-and-push-rw-node.yml dockerhub_image'
  )
end

# 14. CI workflow runs all test suites on PRs and pushes to main
_ci_raw, ci_data = load_workflow('ci.yml')
if ci_data
  on_cfg = workflow_on(ci_data)
  assert(on_cfg.key?('pull_request'), 'ci.yml must trigger on pull_request')
  assert_equal(['main'], on_cfg.dig('push', 'branches'), 'ci.yml must trigger on push to main')
  ci_steps = ci_data.dig('jobs', 'test', 'steps') || []
  checkout_step = ci_steps.find { |s| s['uses']&.start_with?('actions/checkout@') }
  assert_equal(
    'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1',
    checkout_step&.dig('uses'),
    'ci.yml must pin actions/checkout'
  )
  assert_equal(false, checkout_step&.dig('with', 'persist-credentials'), 'ci.yml checkout persist-credentials must be false')
  ci_runs = ci_steps.map { |s| s['run'].to_s }.join("\n")
  %w[
    scripts/tests/test-workflows.rb
    scripts/tests/test-blue-green-switch.sh
    scripts/tests/test-sync-fork.sh
    scripts/tests/test-reregister-webhook.sh
    scripts/tests/test-run-db-tools.sh
  ].each do |test_script|
    assert(ci_runs.include?(test_script), "ci.yml must run #{test_script}")
  end
end

# 15. Build workflows avoid redundant checkouts and double Trivy scans
if build_tpl_data
  %w[notify-tg-start merge-manifests].each do |job_name|
    steps = build_tpl_data.dig('jobs', job_name, 'steps') || []
    has_checkout = steps.any? { |s| s['uses'].to_s.start_with?('actions/checkout@') }
    assert(!has_checkout, "build-and-push-template.yml #{job_name} must not checkout source code")
  end

  merge_job = build_tpl_data.dig('jobs', 'merge-manifests') || {}
  assert_equal(
    %w[build-images prepare],
    Array(merge_job['needs']).sort,
    'build-and-push-template.yml merge-manifests needs'
  )
  assert(
    (merge_job['steps'] || []).none? { |s| s['id'] == 'get-version' },
    'build-and-push-template.yml merge-manifests must reuse prepare version instead of re-extracting'
  )

  scan_job = build_tpl_data.dig('jobs', 'scan-images') || {}
  assert(scan_job['permissions'].nil?, 'build-and-push-template.yml scan-images must not request unused permissions')
  trivy_steps = (scan_job['steps'] || []).select { |s| s['uses'].to_s.start_with?('aquasecurity/trivy-action@') }
  assert_equal(1, trivy_steps.size, 'build-and-push-template.yml scan-images must run a single Trivy step')
  assert_equal(
    'CRITICAL,HIGH',
    trivy_steps.first&.dig('with', 'severity'),
    'build-and-push-template.yml Trivy step severity'
  )
end

if fe_data
  %w[notify-tg-start notify-tg-result].each do |job_name|
    steps = fe_data.dig('jobs', job_name, 'steps') || []
    has_checkout = steps.any? { |s| s['uses'].to_s.start_with?('actions/checkout@') }
    assert(!has_checkout, "build-and-push-rw-frontend.yml #{job_name} must not checkout source code")
  end
end

# 16. Unused template inputs and dead frontend env vars are removed
if build_tpl_data
  tpl_inputs = workflow_on(build_tpl_data).dig('workflow_call', 'inputs') || {}
  %w[version_jq_path matrix_json frontend_artifact_name frontend_artifact_path metadata_git_branch].each do |unused_input|
    assert(!tpl_inputs.key?(unused_input), "build-and-push-template.yml must not declare unused input #{unused_input}")
  end
end

if apps_tpl_data
  apps_inputs = workflow_on(apps_tpl_data).dig('workflow_call', 'inputs') || {}
  assert(!apps_inputs.key?('health_header'), 'deploy-prod-apps-template.yml must not declare unused input health_header')
end

if fe_data
  assert(fe_data['env'].nil?, 'build-and-push-rw-frontend.yml must not declare unused top-level env block')
end

if $failures.empty?
  puts 'ALL WORKFLOW TESTS PASSED'
  exit 0
else
  warn "WORKFLOW TEST FAILURES (#{$failures.size}):"
  $failures.each { |f| warn "  - #{f}" }
  exit 1
end
