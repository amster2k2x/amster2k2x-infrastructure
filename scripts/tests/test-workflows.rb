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

# 6. Cleanup & Documentation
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

if $failures.empty?
  puts 'ALL WORKFLOW TESTS PASSED'
  exit 0
else
  warn "WORKFLOW TEST FAILURES (#{$failures.size}):"
  $failures.each { |f| warn "  - #{f}" }
  exit 1
end
