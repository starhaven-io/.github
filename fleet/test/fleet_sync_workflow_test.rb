# frozen_string_literal: true

require "etc"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"
require "minitest/autorun"
require_relative "isolated_git_env"

module FleetSyncWorkflowHelpers
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOW = File.join(ROOT, ".github/workflows/fleet-sync.yml")
  TMPDIR = Dir.mktmpdir("fleet-sync-workflow-")

  CommandResult = Struct.new(:stdout, :stderr, :status, keyword_init: true) do
    def output
      [stdout, stderr].join
    end

    def success?
      status.success?
    end
  end

  module_function

  def git(repo, *args)
    stdout, stderr, status = Open3.capture3(ISOLATED_GIT_ENV, "git", *args, chdir: repo)
    raise "git #{args.join(" ")} failed:\n#{stdout}#{stderr}" unless status.success?

    stdout
  end

  def committed_repo(path, mode: 0o644)
    repo = Dir.mktmpdir("consumer-", TMPDIR)
    absolute = File.join(repo, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.write(absolute, "#!/bin/sh\nexit 0\n")
    FileUtils.chmod(mode, absolute)
    git(repo, "init", "-q")
    git(repo, "add", "-A")
    git(repo, "-c", "user.name=Fleet Sync Test", "-c", "user.email=fleet@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "baseline")
    repo
  end
end

Minitest.after_run { FileUtils.rm_rf(FleetSyncWorkflowHelpers::TMPDIR) }

class FleetSyncWorkflowTest < Minitest::Test
  include FleetSyncWorkflowHelpers

  SYNC_BRANCH = "fleet-sync-v2026.01.02.1"
  OPEN_PULL = { "number" => 1, "branch" => SYNC_BRANCH, "head" => "old", "state" => "open" }.freeze

  # The parts of GitHub that publication depends on, including closing a pull
  # request whose branch is moved to its base commit.
  FAKE_GH = <<~'RUBY'
    #!/usr/bin/env ruby
    require "json"
    path = ENV.fetch("FAKE_GITHUB")
    github = JSON.parse(File.read(path))
    refs, pulls, base = github.values_at("refs", "pulls", "base")
    fail_at = ->(point) { abort("injected failure: #{point}") if github["failure"] == point }
    option = ->(name) { ARGV[ARGV.index(name) + 1] }
    field = ->(name) { ARGV.find { |value| value.start_with?("#{name}=") }.delete_prefix("#{name}=") }
    move = lambda do |branch, sha|
      fail_at.call("move #{branch}")
      refs[branch] = sha
      pulls.select { |pull| pull["branch"] == branch }.each do |pull|
        pull["head"] = sha
        pull["state"] = "closed" if sha == base
      end
    end
    open_pull = ->(number) { pulls.find { |pull| pull["number"] == number.to_i && pull["state"] == "open" } || abort("not open") }

    case ARGV.reject { |value| value.start_with?("--paginate") }.join(" ")
    when %r{\Aapi /users/} then puts 1
    when %r{\Aapi repos/\S+/pulls\?}
      puts JSON.generate(pulls.select { |pull| pull["state"] == "open" }.map do |pull|
        { number: pull["number"], user: { login: "bot[bot]" }, base: { ref: "main" },
          head: { ref: pull["branch"], sha: pull["head"], repo: { full_name: ENV.fetch("REPOSITORY") } } }
      end)
    when %r{\Aapi repos/\S+/pulls -X POST}
      branch = JSON.parse($stdin.read).fetch("head").split(":").last
      pulls << { "number" => pulls.length + 1, "branch" => branch, "head" => refs.fetch(branch), "state" => "open" }
    when %r{\Aapi repos/\S+/git/ref/heads/(\S+)\z} then exit refs.key?($1)
    when %r{\Aapi repos/\S+/git/refs/heads/(\S+) -X PATCH} then move.call($1, field.call("sha"))
    when %r{\Aapi repos/\S+/git/refs/heads/(\S+) -X DELETE} then refs.delete($1) || abort("no such ref")
    when %r{\Aapi repos/\S+/git/refs -X POST}
      branch = field.call("ref").delete_prefix("refs/heads/")
      abort("ref exists") if refs.key?(branch)
      move.call(branch, field.call("sha"))
    when /\Aapi graphql/
      input = JSON.parse(File.read(option.call("--input"))).dig("variables", "input")
      branch = input.dig("branch", "branchName")
      fail_at.call("commit")
      abort("stale head") unless refs[branch] == input.fetch("expectedHeadOid")
      move.call(branch, "signed")
      puts JSON.generate(data: { createCommitOnBranch: { commit: { oid: "signed" } } })
    when /\Apr edit (\d+)/ then open_pull.call($1)
    when /\Apr merge (\d+)/ then open_pull.call($1)["auto_merge"] = option.call("--match-head-commit")
    else abort("unexpected gh call: #{ARGV.inspect}")
    end
    File.write(path, JSON.generate(github))
  RUBY

  def setup
    @workflow = YAML.safe_load_file(WORKFLOW, permitted_classes: [], aliases: false)
    @steps = @workflow.fetch("jobs").fetch("sync").fetch("steps")
  end

  def test_release_date_policy_uses_pacific_time_everywhere
    assert_equal "America/Los_Angeles", @workflow.fetch("env").fetch("TZ")
  end

  def test_rejects_tracked_mode_only_drift
    repo = committed_repo(".githooks/commit-msg")
    FileUtils.chmod(0o755, File.join(repo, ".githooks/commit-msg"))

    result = run_publishability_check(repo, ".githooks/commit-msg")

    refute result.success?, result.output
    assert_includes result.output, "cannot publish mode 100644 -> 100755"
  end

  def test_rejects_new_executable_file
    repo = committed_repo("README.md")
    hook = File.join(repo, ".githooks/pre-push")
    FileUtils.mkdir_p(File.dirname(hook))
    File.write(hook, "#!/bin/sh\nexit 0\n")
    FileUtils.chmod(0o755, hook)

    result = run_publishability_check(repo, ".githooks/pre-push")

    refute result.success?, result.output
    assert_includes result.output, "cannot publish a new 100755 entry"
  end

  def test_accepts_content_drift_with_stable_executable_mode
    repo = committed_repo(".githooks/commit-msg", mode: 0o755)
    File.write(File.join(repo, ".githooks/commit-msg"), "#!/bin/sh\nexit 1\n")

    result = run_publishability_check(repo, ".githooks/commit-msg")

    assert result.success?, result.output
  end

  def test_gate_precedes_write_token_and_publication
    names = @steps.map { |step| step["name"] }
    gate = names.index("Require publishable file modes")

    assert_operator gate, :<, names.index("Mint write token")
    assert_operator gate, :<, names.index("Create verified sync commit and open PR")
    assert_equal "steps.drift.outputs.changed == 'true'", @steps.fetch(gate).fetch("if")
  end

  def test_treats_changed_paths_as_literals
    repo = committed_repo("a1.yml", mode: 0o755)
    literal = File.join(repo, "a[1].yml")
    File.write(literal, "literal\n")
    FileUtils.chmod(0o644, literal)
    git(repo, "add", "-A")
    git(repo, "-c", "user.name=Fleet Sync Test", "-c", "user.email=fleet@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "add literal path")
    FileUtils.chmod(0o755, literal)

    result = run_publishability_check(repo, "a[1].yml")

    refute result.success?, result.output
    assert_includes result.output, "cannot publish mode 100644 -> 100755"
  end

  def test_rejects_symlinks
    repo = committed_repo("target")
    link = File.join(repo, "managed-link")
    File.symlink("target", link)
    git(repo, "add", "-A")
    git(repo, "-c", "user.name=Fleet Sync Test", "-c", "user.email=fleet@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "add symlink")

    result = run_publishability_check(repo, "managed-link")

    refute result.success?, result.output
    assert_includes result.output, "cannot publish a symlink"
  end

  def test_accepts_deletions_in_nul_delimited_manifest
    repo = committed_repo("retired.yml")
    File.unlink(File.join(repo, "retired.yml"))

    result = run_publishability_check(repo, "retired.yml")

    assert result.success?, result.output
  end

  def test_publication_binds_pull_request_to_commit_and_app_identity
    publication = publication_script

    assert_includes publication, "COMMIT_OID=$(jq -er"
    assert_includes publication, "pr_identity.rb preflight"
    assert_includes publication, "verified_pull select"
    assert_includes publication, '--head-oid "${COMMIT_OID}"'
    assert_includes publication, '--match-head-commit "${COMMIT_OID}"'
    assert_includes publication, 'gh api "repos/${REPOSITORY}/pulls" -X POST --input -'
    assert_operator publication.index("pr_identity.rb preflight"), :<, publication.index("point_branch() {")
    refute_includes publication, '|| echo "::warning::could not enable auto-merge'
    refute_includes publication, "gh pr list"
    refute_includes publication, "gh pr create"
    assert_operator publication.index('> "${COMMIT_REQUEST}"'), :<, publication.index("point_branch() {")
    assert_includes publication, 'gh api graphql --input "${COMMIT_REQUEST}"'
  end

  def test_large_publication_payload_is_written_without_an_argv_sized_value
    repo = committed_repo("README.md")
    line = "large payload\n"
    contents = line * ((Etc.sysconf(Etc::SC_ARG_MAX) / line.bytesize) + 1)
    File.write(File.join(repo, "README.md"), contents)
    File.binwrite(File.join(File.dirname(repo), "changed-files.nul"), "README.md\0retired.yml\0")
    builder = publication_script[/FILE_CHANGES_PATH=.*?(?=^point_branch\(\) \{)/m]
    refute_includes builder, "--argjson file_changes"
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV.merge("RUNNER_TEMP" => repo, "REPOSITORY" => "starhaven-io/test",
                             "STAGING_BRANCH" => "fleet-staging", "TITLE" => "test", "BOT_USER" => "bot",
                             "BOT_EMAIL" => "bot@example.invalid", "BASE_SHA" => "a" * 40),
      "bash", "-euo", "pipefail", "-c", builder, chdir: repo
    )
    assert status.success?, "#{stdout}#{stderr}"
    input = JSON.parse(File.read(File.join(repo, "fleet-commit-request.json"))).dig("variables", "input")
    assert_equal "a" * 40, input.fetch("expectedHeadOid")
    changes = input.fetch("fileChanges")
    assert_equal contents, changes.fetch("additions").first.fetch("contents").unpack1("m0")
    assert_equal [{ "path" => "retired.yml" }], changes.fetch("deletions")
    assert_raises(Errno::E2BIG) do
      Open3.capture3("jq", "-n", "--argjson", "file_changes",
                     File.read(File.join(repo, "fleet-file-changes.json")), ".")
    end
  end

  def test_updates_an_open_pull_request_without_closing_it
    github = publish(refs: { SYNC_BRANCH => "old" }, pulls: [OPEN_PULL])

    assert github.fetch("success"), github.fetch("output")
    assert_equal({ SYNC_BRANCH => "signed" }, github.fetch("refs"))
    assert_equal [OPEN_PULL.merge("head" => "signed", "auto_merge" => "signed")], github.fetch("pulls")
  end

  def test_opens_a_pull_request_for_a_new_sync_branch
    github = publish(refs: {}, pulls: [])

    assert github.fetch("success"), github.fetch("output")
    assert_equal({ SYNC_BRANCH => "signed" }, github.fetch("refs"))
    assert_equal [OPEN_PULL.merge("head" => "signed", "auto_merge" => "signed")], github.fetch("pulls")
  end

  def test_recovers_a_leftover_staging_branch
    github = publish(refs: { "fleet-staging" => "leftover" }, pulls: [])

    assert github.fetch("success"), github.fetch("output")
    assert_equal({ SYNC_BRANCH => "signed" }, github.fetch("refs"))
  end

  def test_a_failed_publication_leaves_the_open_pull_request_alone
    ["commit", "move #{SYNC_BRANCH}"].each do |failure|
      github = publish(refs: { SYNC_BRANCH => "old" }, pulls: [OPEN_PULL], failure: failure)

      refute github.fetch("success"), failure
      assert_equal({ SYNC_BRANCH => "old" }, github.fetch("refs"), failure)
      assert_equal [OPEN_PULL], github.fetch("pulls"), failure
    end
  end

  private

  def publish(refs:, pulls:, failure: nil)
    root = Dir.mktmpdir("publication-", TMPDIR)
    repo = committed_repo("README.md")
    FileUtils.mkdir_p([File.join(root, "release/fleet"), File.join(root, "bin")])
    FileUtils.mv(repo, File.join(root, "repo"))
    File.symlink(ROOT, File.join(root, "tool"))
    File.write(File.join(root, "release/fleet/VERSION"), "#{SYNC_BRANCH.delete_prefix("fleet-sync-")}\n")
    File.write(File.join(root, "repo/README.md"), "changed\n")
    File.binwrite(File.join(root, "changed-files.nul"), "README.md\0")
    File.write(File.join(root, "bin/gh"), FAKE_GH, perm: 0o755)
    state = File.join(root, "github.json")
    base = git(File.join(root, "repo"), "rev-parse", "HEAD").strip
    File.write(state, JSON.generate(refs: refs, pulls: pulls, base: base, failure: failure))
    output, status = Open3.capture2e(
      ISOLATED_GIT_ENV.merge("PATH" => "#{root}/bin:#{ENV.fetch("PATH")}", "FAKE_GITHUB" => state,
                             "RUNNER_TEMP" => root, "APP_SLUG" => "bot", "REPOSITORY" => "starhaven-io/test"),
      "bash", "-euo", "pipefail", "-c", publication_script, chdir: File.join(root, "repo")
    )
    JSON.parse(File.read(state)).merge("success" => status.success?, "output" => output)
  end

  def publication_script
    @steps.find { |step| step["name"] == "Create verified sync commit and open PR" }.fetch("run")
  end

  def run_publishability_check(repo, path)
    File.binwrite(File.join(File.dirname(repo), "changed-files.nul"), "#{path}\0")
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV,
      "bash", "-euo", "pipefail", "-c", publishability_script,
      chdir: repo
    )
    FleetSyncWorkflowHelpers::CommandResult.new(stdout: stdout, stderr: stderr, status: status)
  end

  def publishability_script
    @steps.find { |step| step["name"] == "Require publishable file modes" }.fetch("run")
  end
end
