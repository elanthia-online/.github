# frozen_string_literal: true

# Run with: ruby test/lockfile_check_test.rb
# Exercises bin/lockfile-check, the CI wrapper around bin/sync-lockfile, with a
# directory reference so nothing touches the network.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

class LockfileCheckTest < Minitest::Test
  SCRIPT = File.expand_path('../bin/lockfile-check', __dir__)
  FIXTURES = File.expand_path('fixtures/lockfile-sync', __dir__)
  REFERENCE = File.join(FIXTURES, 'reference')
  ALIGNED = File.join(FIXTURES, 'aligned')

  def setup
    @tmp = Dir.mktmpdir
    @summary = File.join(@tmp, 'summary.md')
    FileUtils.touch(@summary)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  # Runs the script with a clean CI environment plus +env+; returns
  # [stdout+stderr, exit status].
  def run_check(env, chdir = @tmp)
    base = { 'RUNNER_TEMP' => @tmp, 'GITHUB_STEP_SUMMARY' => @summary, 'GITHUB_REPOSITORY' => 'elanthia-online/dr-scripts',
             'EVENT' => nil, 'PR_BASE' => nil, 'DIR' => nil, 'REFERENCE' => nil, 'DEFAULT_BRANCH' => nil,
             'REMOTE_REFERENCE' => nil }
    out, status = Open3.capture2e(base.merge(env), SCRIPT, chdir: chdir)
    [out, status.exitstatus]
  end

  def drifted_copy
    dir = File.join(@tmp, 'drifted')
    FileUtils.cp_r(ALIGNED, dir)
    File.write(File.join(dir, 'Gemfile.lock'), File.read(File.join(dir, 'Gemfile.lock')).sub('rake (13.4.2)', 'rake (13.4.1)'))
    dir
  end

  def test_empty_reference_turns_the_check_off
    out, status = run_check('REFERENCE' => '', 'DIR' => drifted_copy)
    assert_equal 0, status
    assert_match(/turned off/, out)
  end

  # A directory in +root+ named like the OWNER/REPO[@REF] +name+, holding
  # +files+'s Gemfile.lock and .ruby-version. sync-lockfile reads a reference
  # that exists as a directory instead of fetching it, so tests use this to
  # stand in for a remote reference offline.
  def local_copy_named(root, name, files)
    dir = File.join(root, name)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(files, dir)
    dir
  end

  def test_reference_repo_skips_itself
    out, status = run_check('REFERENCE' => 'elanthia-online/lich-5@main', 'GITHUB_REPOSITORY' => 'elanthia-online/lich-5',
                            'DEFAULT_BRANCH' => 'main', 'DIR' => drifted_copy)
    assert_equal 0, status
    assert_match(/is the reference/, out)
  end

  def test_reference_without_ref_also_skips_itself
    _, status = run_check('REFERENCE' => 'elanthia-online/lich-5', 'GITHUB_REPOSITORY' => 'elanthia-online/lich-5',
                          'DIR' => drifted_copy)
    assert_equal 0, status
  end

  # An explicit ref other than the default branch is a real comparison, even
  # in the reference repo itself (lockfile-sync.yml documents @REF).
  def test_reference_repo_with_another_ref_is_still_compared
    local_copy_named(@tmp, 'owner/repo@v1', REFERENCE)
    out, status = run_check('REFERENCE' => 'owner/repo@v1', 'GITHUB_REPOSITORY' => 'owner/repo', 'DEFAULT_BRANCH' => 'main',
                            'DIR' => drifted_copy)
    assert_equal 1, status, out
    assert_match(/gem rake/, out)
  end

  # ruby-ci.yml and lockfile-drift.yml set REMOTE_REFERENCE: a directory in the
  # checked-out repo named like the reference must not stand in for it.
  def test_remote_reference_refuses_a_local_directory_of_the_same_name
    drifted = drifted_copy
    local_copy_named(@tmp, 'elanthia-online/lich-5@main', drifted)
    out, status = run_check('REFERENCE' => 'elanthia-online/lich-5@main', 'REMOTE_REFERENCE' => '1', 'DIR' => drifted)
    assert_equal 2, status, out
    assert_match(/local path/, out)
    assert_match(/Couldn't check/, File.read(@summary))
  end

  def test_remote_reference_refuses_a_directory_reference
    out, status = run_check('REFERENCE' => REFERENCE, 'REMOTE_REFERENCE' => '1', 'DIR' => ALIGNED)
    assert_equal 2, status, out
    assert_match(%r{OWNER/REPO}, out)
  end

  def test_aligned_exits_0_and_writes_no_summary
    out, status = run_check('REFERENCE' => REFERENCE, 'DIR' => ALIGNED)
    assert_equal 0, status, out
    assert_empty File.read(@summary)
  end

  def test_drift_exits_1_with_the_fix_in_the_summary
    out, status = run_check('REFERENCE' => REFERENCE, 'DIR' => drifted_copy)
    assert_equal 1, status, out
    assert_match(/gem rake: 13\.4\.1 here, 13\.4\.2 in the reference/, out)
    summary = File.read(@summary)
    assert_match(/not aligned with/, summary)
    assert_match(%r{raw\.githubusercontent\.com/elanthia-online/\.github/main/bin/sync-lockfile \| ruby -}, summary)
  end

  # The printed fix names the reference and directory that were checked, and
  # stays the bare command for the defaults.
  def test_fix_command_names_a_custom_reference_and_directory
    drifted = drifted_copy
    _, status = run_check('REFERENCE' => REFERENCE, 'DIR' => drifted)
    assert_equal 1, status
    assert_includes File.read(@summary), "| ruby - --reference #{REFERENCE} #{drifted}\n"
  end

  def test_fix_command_is_bare_for_the_default_reference_and_directory
    work = drifted_copy
    local_copy_named(work, 'elanthia-online/lich-5@main', REFERENCE)
    out, status = run_check({ 'REFERENCE' => 'elanthia-online/lich-5@main' }, work)
    assert_equal 1, status, out
    assert_includes File.read(@summary), "/bin/sync-lockfile | ruby -\n"
  end

  def test_bad_reference_exits_2_not_1
    out, status = run_check('REFERENCE' => File.join(@tmp, 'missing'), 'DIR' => ALIGNED)
    assert_equal 2, status, out
    assert_match(/Couldn't check/, File.read(@summary))
  end

  # On a pull request, drift the base branch already has passes and drift the
  # pull request adds fails. Builds a repo with an "origin" holding the base.
  def test_pull_request_fails_only_for_drift_it_adds
    origin = File.join(@tmp, 'origin')
    FileUtils.cp_r(drifted_copy, origin)
    git = ->(dir, *args) { Open3.capture2e('git', '-C', dir, *args).tap { |o, s| assert s.success?, o } }
    git.call(origin, 'init', '-q')
    git.call(origin, '-c', 'user.name=t', '-c', 'user.email=t@t', 'add', '.')
    git.call(origin, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'base')
    base_sha = git.call(origin, 'rev-parse', 'HEAD').first.strip
    work = File.join(@tmp, 'work')
    assert system('git', 'clone', '-q', origin, work)

    _, status = run_check({ 'REFERENCE' => REFERENCE, 'EVENT' => 'pull_request', 'PR_BASE' => base_sha }, work)
    assert_equal 0, status, 'drift already on the base must not fail the pull request'

    File.write(File.join(work, '.ruby-version'), "4.0.8\n")
    out, status = run_check({ 'REFERENCE' => REFERENCE, 'EVENT' => 'pull_request', 'PR_BASE' => base_sha }, work)
    assert_equal 1, status, out
    assert_match(/\.ruby-version/, out)
  end

  def test_unfetchable_pull_request_base_exits_2
    work = File.join(@tmp, 'work')
    FileUtils.cp_r(ALIGNED, work)
    assert system('git', 'init', '-q', work)
    out, status = run_check({ 'REFERENCE' => REFERENCE, 'EVENT' => 'pull_request', 'PR_BASE' => 'deadbeef' * 5 }, work)
    assert_equal 2, status, out
    assert_match(/Couldn't fetch the pull request's base commit/, File.read(@summary))
  end
end
