# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"
require "minitest/autorun"
require_relative "../version"
require_relative "../ruby_runtime"
require_relative "isolated_git_env"

# Renders every fleet/repos/*.yml into a synthetic consumer skeleton and
# asserts the output shape. This is the only pre-merge coverage possible for
# consumers the fleet-validate dry-run cannot check out, such as private
# repositories.
module GoldenHelpers
  ROOT = File.expand_path("../..", __dir__)
  # Configs without an explicit group use the renderer's ecosystem defaults.
  DEPENDABOT_GROUPS = {
    "bundler" => "bundler-dependencies",
    "github-actions" => "github-actions",
    "cargo" => "cargo-dependencies",
    "npm" => "npm-dependencies",
    "swift" => "swift-dependencies",
    "terraform" => "terraform"
  }.freeze
  FLEET_PIN_IGNORE = "starhaven-io/.github/*"
  REUSABLE_USES_PATTERN = %r{
    uses:\s*"?
    (starhaven-io/\.github/\.github/workflows/reusable-[A-Za-z0-9_.-]+\.ya?ml)
    @(\S+?)"?
    \s*(\#.*)?$
  }x

  module_function

  def fleet_version
    File.read(File.join(ROOT, "fleet/VERSION")).strip
  end

  def repo_names
    YAML.safe_load_file(File.join(ROOT, "fleet/repos.yml"), permitted_classes: [], aliases: false).fetch("repos")
  end

  def repo_config(name)
    YAML.safe_load_file(File.join(ROOT, "fleet/repos/#{name}.yml"), permitted_classes: [], aliases: false)
  end

  def latest_release_tag
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV, "git", "-C", ROOT, "tag", "--merged", "HEAD", "--list", "v*"
    )
    raise "could not enumerate fleet release tags: #{stderr}" unless status.success?

    versions = stdout.lines.filter_map do |line|
      FleetVersion.parse(line.strip)
    rescue FleetVersion::Error
      nil
    end
    raise "no CalVer fleet release tag is reachable from HEAD" if versions.empty?

    versions.max.text
  end

  def render(repo_root, name)
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV,
      "ruby", "-rpathname", File.join(ROOT, "fleet/sync.rb"),
      "--hub-root", ROOT,
      "--repo-root", repo_root,
      "--repo-name", name
    )
    [stdout + stderr, status]
  end

  def check(repo_root, name)
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV,
      "ruby", "-rpathname", File.join(ROOT, "fleet/sync.rb"),
      "--hub-root", ROOT,
      "--repo-root", repo_root,
      "--repo-name", name,
      "--check"
    )
    [stdout + stderr, status]
  end

  # The minimum host files a consumer must carry before its first sync: every
  # tier-2 fence, empty. Fences for surfaces the config does not enable are
  # harmless; the renderer only touches blocks it manages.
  def write_skeleton(repo_root, name)
    File.write(File.join(repo_root, "AGENTS.md"), <<~MARKDOWN)
      # Agent Instructions

      <!-- fleet:block commit-and-pr-conventions -->
      <!-- fleet:end -->
    MARKDOWN
    File.write(File.join(repo_root, ".gitignore"), <<~GITIGNORE)
      # fleet:block local-state
      # fleet:end
    GITIGNORE
    File.write(File.join(repo_root, "justfile"), <<~JUSTFILE)
      # fleet:block install-hooks
      # fleet:end

      # fleet:block npm-policy
      # fleet:end

      # fleet:block audit
      # fleet:end

      # fleet:block pinprick-audit
      # fleet:end
    JUSTFILE
    File.write(File.join(repo_root, "README.md"), <<~MARKDOWN)
      # #{name}

      <!-- fleet:block badges -->
      <!-- fleet:end -->

      <!-- fleet:block license-section -->
      <!-- fleet:end -->
    MARKDOWN

    return unless File.exist?(File.join(ROOT, "fleet/repos/#{name}.yml"))

    params = repo_config(name)["params"] || {}
    Array(params.dig("npm-policy", "projects")).each do |project|
      FileUtils.mkdir_p(File.join(repo_root, project))
      File.write(File.join(repo_root, project, ".npmrc"), "# fleet:block npm-policy\n# fleet:end\n")
    end
    return unless params.dig("pinprick-audit", "pull-request") == false

    write_conclusion_gate(repo_root, params.fetch("conclusion"))
  end

  # Retiring a standalone audit requires the gate that replaces it.
  def write_conclusion_gate(repo_root, contract)
    needs = contract.fetch("audit-jobs")
    jobs = needs.to_h do |job|
      [job, { "uses" => "starhaven-io/.github/.github/workflows/reusable-pinprick-audit.yml@#{"0" * 40}",
              "with" => { "fail-on-findings" => true } }]
    end
    [*contract.fetch("intermediate-aggregates", []), "conclusion"].each do |job|
      jobs[job] = { "name" => job, "needs" => needs, "if" => "always()",
                    "env" => needs.to_h { |need| [need, "${{ needs.#{need}.result }}"] } }
      needs = [job]
    end
    contract.fetch("noncritical-jobs", {}).each_key { |job| jobs[job] = { "needs" => "conclusion" } }
    path = File.join(repo_root, contract.fetch("workflow"))
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, YAML.dump("on" => "pull_request", "jobs" => jobs))
  end
end

GOLDEN_TMPDIR = Dir.mktmpdir("fleet-golden-render-")
Minitest.after_run { FileUtils.rm_rf(GOLDEN_TMPDIR) }

class GoldenRenderTest < Minitest::Test
  include GoldenHelpers

  GoldenHelpers.repo_names.each do |repo|
    define_method("test_renders_#{repo.tr(".", "_")}") do
      assert_golden_render(repo)
    end
  end

  def test_every_repository_declares_a_conclusion_contract_or_cited_exception
    GoldenHelpers.repo_names.each do |name|
      config = repo_config(name)
      configured = params(config).key?("conclusion")
      excepted = exception?(config, "conclusion")
      assert configured ^ excepted, "#{name} must configure or cite exactly one conclusion contract outcome"
    end
  end

  def test_current_renderer_preflights_latest_release_templates
    workspace = Dir.mktmpdir("active-release-", GOLDEN_TMPDIR)
    release_root = File.join(workspace, "hub")
    release_tag = latest_release_tag
    stdout, stderr, status = Open3.capture3(
      ISOLATED_GIT_ENV, "git", "clone", "--quiet", "--branch", release_tag, "--single-branch", ROOT, release_root
    )
    assert status.success?, "could not check out #{release_tag}:\n#{stdout}#{stderr}"
    release_sha = Open3.capture2(ISOLATED_GIT_ENV, "git", "-C", release_root, "rev-parse", "HEAD").first.strip
    release_repos = YAML.safe_load_file(
      File.join(release_root, "fleet/repos.yml"), permitted_classes: [], aliases: false
    ).fetch("repos")

    release_repos.each do |name|
      repo_root = File.join(workspace, "consumer-#{name}")
      FileUtils.mkdir_p(repo_root)
      write_skeleton(repo_root, name)
      tagged_arguments = [
        "ruby", "-rpathname", File.join(release_root, "fleet/sync.rb"),
        "--hub-root", release_root,
        "--repo-root", repo_root,
        "--repo-name", name
      ]
      tagged_arguments << "--hub" if name == ".github"
      stdout, stderr, status = Open3.capture3(ISOLATED_GIT_ENV, *tagged_arguments)
      assert status.success?, "#{release_tag} could not seed #{name}:\n#{stdout}#{stderr}"

      arguments = [
        "ruby", "-rpathname", File.join(ROOT, "fleet/sync.rb"),
        "--hub-root", release_root,
        "--repo-root", repo_root,
        "--repo-name", name,
        "--publish",
        "--publication-preflight",
        "--main-ref", release_sha
      ]
      arguments << "--hub" if name == ".github"
      stdout, stderr, status = Open3.capture3(ISOLATED_GIT_ENV, *arguments)

      assert status.success?, "current renderer cannot preflight #{release_tag} for #{name}:\n#{stdout}#{stderr}"
    end
  end

  def assert_golden_render(name)
    repo_root = File.join(ENV.fetch("FLEET_GOLDEN_RENDER_DIR", GOLDEN_TMPDIR), "consumer-#{name}")
    FileUtils.mkdir_p(repo_root)
    write_skeleton(repo_root, name)

    output, status = render(repo_root, name)
    assert status.success?, "render failed for #{name}:\n#{output}"

    output, status = check(repo_root, name)
    assert status.success?, "render is not idempotent for #{name}:\n#{output}"

    config = repo_config(name)
    # The gate is a repo-owned input, so it is not part of the rendered output.
    gate = params(config).dig("conclusion", "workflow")
    FileUtils.rm_f(File.join(repo_root, gate)) if gate
    assert_includes %w[public private], config.fetch("visibility")
    assert_rendered_inventory(repo_root, name, config)
    assert_workflow_shapes(repo_root, name, config)
    assert_workflow_collection(repo_root, name)
  end

  private

  def params(config)
    config["params"] || {}
  end

  def exception?(config, key)
    (config["exceptions"] || {}).key?(key)
  end

  def expected_workflows(config)
    workflows = ["fleet-guard.yml"]
    workflows << "zizmor.yml" unless exception?(config, "zizmor")
    workflows << "pinprick-audit.yml" unless exception?(config, "pinprick-audit")
    workflows << "link-check.yml" if params(config)["link-check"]
    codeql = params(config)["codeql"] || {}
    workflows << "codeql.yml" if codeql["languages"] && !exception?(config, "codeql")
    workflows.sort
  end

  def assert_rendered_inventory(repo_root, name, config)
    rendered = Dir.children(File.join(repo_root, ".github/workflows")).sort
    assert_equal expected_workflows(config), rendered, "unexpected workflow inventory for #{name}"

    assert_equal File.read(File.join(ROOT, "fleet/repos/#{name}.yml")),
                 File.read(File.join(repo_root, ".fleet.yml")),
                 ".fleet.yml must be the hub config byte-for-byte for #{name}"

    license = config.fetch("license")
    if license == "none"
      refute_path_exists File.join(repo_root, "LICENSE")
    else
      assert_equal File.read(File.join(ROOT, "fleet/files/licenses/#{license}")),
                   File.read(File.join(repo_root, "LICENSE"))
    end

    assert_path_exists File.join(repo_root, ".mcp.json") if params(config)["astro-docs"]

    %w[commit-msg pre-push].each do |hook|
      assert File.executable?(File.join(repo_root, ".githooks", hook)),
             ".githooks/#{hook} must render executable for #{name}"
    end

    if params(config)["dependabot"]
      assert_dependabot(repo_root, name, config)
    else
      refute_path_exists File.join(repo_root, ".github/dependabot.yml")
    end

    if params(config)["renovate"]
      assert_renovate(repo_root, name)
    else
      refute_path_exists File.join(repo_root, "renovate.json")
    end

    assert_npm_policy(repo_root, config) if params(config)["npm-policy"]
    codecov = File.join(repo_root, "scripts/upload-codecov.py")
    if params(config)["codecov"]
      assert_equal File.read(File.join(ROOT, "fleet/files/upload-codecov.py")), File.read(codecov)
    else
      refute_path_exists codecov
    end
  end

  def assert_renovate(repo_root, name)
    path = File.join(repo_root, "renovate.json")
    rendered = JSON.parse(File.read(path))
    assert_equal ["local>starhaven-io/.github:renovate-config##{fleet_version}"],
                 rendered.fetch("extends"),
                 "renovate preset must pin the current fleet release for #{name}"
    assert_equal ["mergeConfidence:all-badges"], rendered.fetch("ignorePresets"),
                 "renovate stub must retain the Merge Confidence opt-out for #{name}"

    runtime = params(repo_config(name))["ruby-runtime"]
    if runtime && runtime["update-companions"]
      rule = rendered.fetch("packageRules").fetch(0)
      assert_equal ["ruby-version"], rule.fetch("matchManagers")
      assert_equal [runtime.fetch("version-file")], rule.fetch("matchFileNames")
      assert_equal false, rule.fetch("enabled")
      companions = rendered.fetch("packageRules").fetch(1)
      assert_equal RubyRuntime.paths(runtime), companions.fetch("matchFileNames")
      assert_equal true, companions.fetch("enabled")
      assert_equal "Ruby runtime", companions.fetch("groupName")
      assert_equal "ruby-{{{newMajor}}}.x", companions.fetch("group").fetch("branchTopic")
    else
      refute rendered.key?("packageRules"), "single-file runtimes must retain their existing update policy"
    end

    validator = ENV.fetch("FLEET_RENOVATE_VALIDATOR", "")
    return if validator.empty?

    assert File.executable?(validator), "configured Renovate validator is not executable: #{validator}"
    output, status = Open3.capture2e(validator, "--strict", "--no-global", path)
    assert status.success?, "Renovate validation failed for #{name}:\n#{output}"
  end

  def assert_dependabot(repo_root, name, config)
    rendered = YAML.safe_load_file(File.join(repo_root, ".github/dependabot.yml"),
                                   permitted_classes: [], aliases: false)
    assert_equal 2, rendered.fetch("version")

    updates = rendered.fetch("updates")
    updates.each { |entry| assert_dependabot_policy(entry, name) }

    # Comparing whole normalized entries, not ecosystem names: a dropped
    # `directories`, `allow`, or `ignore` still leaves the ecosystem intact.
    expected = config_dependabot_entries(config).map { |entry| normalized_config_entry(entry) }
    assert_equal expected.sort_by { |entry| dependabot_key(entry) },
                 updates.map { |entry| normalized_rendered_entry(entry) },
                 "dependabot entries mismatch for #{name}"
  end

  def assert_dependabot_policy(entry, name)
    label = "#{name}/#{entry.fetch("package-ecosystem")}"
    assert_equal({ "interval" => "weekly" }, entry.fetch("schedule"), "#{label} must keep the weekly schedule")
    assert_equal 7, entry.fetch("cooldown").fetch("default-days"), "#{label} must keep the 7-day cooldown"
    assert_equal 1, entry.fetch("groups").length, "#{label} must render exactly one group"
    return unless entry.fetch("package-ecosystem") == "github-actions"

    assert_includes entry.fetch("ignore").map { |ignore| ignore["dependency-name"] }, FLEET_PIN_IGNORE,
                    "#{label} must leave fleet pins to the sync"
    assert_includes entry.fetch("cooldown").fetch("exclude"), "starhaven-io/*",
                    "#{label} must not cool down first-party actions"
  end

  def config_dependabot_entries(config)
    raw = params(config).fetch("dependabot")
    return raw if raw.is_a?(Array)

    raw.flat_map do |ecosystem, directories|
      Array(directories).map { |directory| { "package-ecosystem" => ecosystem, "directory" => directory } }
    end
  end

  def normalized_config_entry(entry)
    ecosystem = entry.fetch("package-ecosystem")
    normalized = { "package-ecosystem" => ecosystem }
    normalized["directory"] = entry.fetch("directory") if entry.key?("directory")
    normalized["directories"] = entry.fetch("directories") if entry.key?("directories")
    normalized["allow"] = entry.fetch("allow").map { |allow| allow.fetch("dependency-type") } if entry["allow"]
    normalized["group"] = entry["group"] || DEPENDABOT_GROUPS.fetch(ecosystem, "#{ecosystem}-dependencies")
    normalized["ignore"] = Array(entry["ignore"]).map { |ignore| normalized_ignore(ignore) }
    normalized
  end

  def normalized_rendered_entry(entry)
    normalized = { "package-ecosystem" => entry.fetch("package-ecosystem") }
    normalized["directory"] = entry.fetch("directory") if entry.key?("directory")
    normalized["directories"] = entry.fetch("directories") if entry.key?("directories")
    normalized["allow"] = entry.fetch("allow").map { |allow| allow.fetch("dependency-type") } if entry["allow"]
    normalized["group"] = entry.fetch("groups").keys.fetch(0)
    normalized["ignore"] = entry.fetch("ignore", [])
                                .reject { |ignore| ignore.fetch("dependency-name") == FLEET_PIN_IGNORE }
                                .map { |ignore| normalized_ignore(ignore) }
    normalized
  end

  # `reason` renders as a YAML comment, so it is documentation, not data.
  def normalized_ignore(ignore)
    normalized = { "dependency-name" => ignore.fetch("dependency-name") }
    normalized["versions"] = ignore.fetch("versions") if ignore["versions"]
    normalized["update-types"] = ignore.fetch("update-types") if ignore["update-types"]
    normalized
  end

  def dependabot_key(entry)
    [entry.fetch("package-ecosystem"), entry["directory"].to_s, Array(entry["directories"]).join]
  end

  def assert_npm_policy(repo_root, config)
    checker = File.join(repo_root, "scripts/check-npm-install-policy.mjs")
    assert_equal File.read(File.join(ROOT, "fleet/files/check-npm-install-policy.mjs")), File.read(checker)

    projects = params(config).fetch("npm-policy").fetch("projects")
    assert_includes File.read(File.join(repo_root, "justfile")),
                    "node scripts/check-npm-install-policy.mjs #{projects.join(" ")}"
    return unless params(config).dig("npm-policy", "strict-allow-scripts")

    projects.each do |project|
      assert_includes File.read(File.join(repo_root, project, ".npmrc")), "\nstrict-allow-scripts=true\n",
                      "#{project}/.npmrc must enforce the install-script policy"
    end
  end

  def assert_workflow_shapes(repo_root, name, config)
    version = fleet_version
    Dir.glob(File.join(repo_root, ".github/workflows/*.yml")).each do |path|
      text = File.read(path)
      workflow = YAML.safe_load(text, permitted_classes: [], aliases: false)
      label = "#{name}/#{File.basename(path)}"

      assert workflow.key?(true), "#{label} must declare triggers"
      assert_equal({}, workflow.fetch("permissions"), "#{label} must keep top-level permissions empty")

      pins = text.scan(REUSABLE_USES_PATTERN)
      assert pins.any?, "#{label} must call a reusable workflow"
      pins.each do |workflow_path, ref, comment|
        assert_match(/\A\h{40}\z/, ref, "#{label} pins #{workflow_path} to #{ref}, not a full SHA")
        assert_equal "# #{version}", comment, "#{label} pin comment must carry the fleet version"
      end
    end

    assert_link_check(repo_root, name, config)
    assert_codeql(repo_root, name, config)
    assert_zizmor(repo_root, name, config)
    assert_pinprick(repo_root, name, config)
  end

  def assert_workflow_collection(repo_root, name)
    available = ENV.fetch("PATH").split(File::PATH_SEPARATOR).any? do |directory|
      File.executable?(File.join(directory, "zizmor"))
    end
    return unless available

    workflows = Dir.glob(File.join(repo_root, ".github/workflows/*.{yml,yaml}"))
    output, status = Open3.capture2e(
      "zizmor", "--offline", "--strict-collection", "--persona", "auditor", *workflows
    )
    assert status.success?, "workflow collection/audit failed for #{name}:\n#{output}"
  end

  def assert_link_check(repo_root, name, config)
    link = params(config)["link-check"]
    return unless link

    workflow = YAML.safe_load_file(File.join(repo_root, ".github/workflows/link-check.yml"),
                                   permitted_classes: [], aliases: false)
    triggers = workflow.fetch(true)
    assert_equal link.fetch("targets"),
                 workflow.fetch("jobs").fetch("lychee").fetch("with").fetch("args"),
                 "link-check args mismatch for #{name}"

    pull_request_paths = link.fetch("pull-request-paths", [])
    if pull_request_paths.empty?
      refute triggers.key?("pull_request"), "link-check for #{name} must not trigger on pull requests"
    else
      assert_equal pull_request_paths, triggers.fetch("pull_request").fetch("paths"),
                   "link-check pull-request paths mismatch for #{name}"
    end
  end

  def assert_codeql(repo_root, name, config)
    codeql = params(config)["codeql"] || {}
    if %w[midden pinprick].include?(name)
      assert codeql["languages"] && !exception?(config, "codeql"), "#{name} must retain CodeQL coverage"
    end
    return unless codeql["languages"] && !exception?(config, "codeql")

    workflow = YAML.safe_load_file(File.join(repo_root, ".github/workflows/codeql.yml"),
                                   permitted_classes: [], aliases: false)
    with = workflow.fetch("jobs").fetch("analyze").fetch("with")
    assert_equal codeql.fetch("languages"), JSON.parse(with.fetch("languages")),
                 "codeql languages mismatch for #{name}"

    paths = codeql.fetch("paths", [])
    assert_equal paths, workflow.fetch(true).fetch("push").fetch("paths", []), "codeql paths mismatch for #{name}" \
      unless paths.empty?

    assert_rust_codeql(workflow, name) if %w[midden pinprick].include?(name)
  end

  def assert_rust_codeql(workflow, name)
    with = workflow.fetch("jobs").fetch("analyze").fetch("with")
    assert_includes JSON.parse(with.fetch("languages")), "rust", "#{name} must scan Rust source"
    assert_includes JSON.parse(with.fetch("languages")), "actions", "#{name} must retain workflow analysis"
    assert_equal "none", with.fetch("build-mode"), "Rust extraction supports only build-mode none"
    assert_equal "", with.fetch("build-profile"), "Rust extraction must not invoke a Swift build profile"
    assert_equal "ubuntu-24.04", with.fetch("runner"), "Rust extraction needs the full runner's cargo and rustup"

    inputs = %w[
      src/main.rs src/memory/mod.rs tests/cli.rs build.rs Cargo.toml Cargo.lock
      rust-toolchain rust-toolchain.toml rust-project.json .cargo/config .cargo/config.toml
      crates/helper/src/lib.rs crates/helper/Cargo.toml crates/helper/Cargo.lock
      crates/helper/.cargo/config.toml .github/workflows/codeql.yml
    ]
    inputs.push("audited-actions/actions/checkout.json", "catalog-minisign.pub") if name == "pinprick"
    paths = workflow.fetch(true).fetch("push").fetch("paths").map do |pattern|
      assert_match(%r{\A[A-Za-z0-9_./*-]+\z}, pattern, "unsupported CodeQL test glob: #{pattern}")
      assert pattern.split("/").all? { |segment| segment == "**" || !segment.include?("**") },
             "CodeQL test globs require ** to occupy a whole path segment: #{pattern}"
      # Ruby requires a following slash for ** to match recursively, unlike GitHub's trailing /**.
      pattern.sub(%r{/\*\*\z}, "/**/*")
    end
    inputs.each do |input|
      assert paths.any? { |pattern| File.fnmatch?(pattern, input, File::FNM_PATHNAME | File::FNM_DOTMATCH) },
             "#{name} CodeQL must run when #{input} changes"
    end
  end

  def assert_zizmor(repo_root, name, config)
    return if exception?(config, "zizmor")

    workflow = YAML.safe_load_file(File.join(repo_root, ".github/workflows/zizmor.yml"),
                                   permitted_classes: [], aliases: false)
    push_paths = workflow.fetch(true).fetch("push").fetch("paths")
    assert_includes push_paths, ".github/workflows/**", "zizmor must watch workflows for #{name}"
    (params(config).dig("zizmor", "push-paths") || []).each do |path|
      assert_includes push_paths, path, "zizmor must watch configured path #{path} for #{name}"
    end

    pull_request_paths = params(config).dig("zizmor", "pull-request-paths") || []
    if pull_request_paths.empty?
      refute workflow.fetch(true).key?("pull_request")
    else
      assert_equal pull_request_paths, workflow.fetch(true).fetch("pull_request").fetch("paths")
    end
    job = workflow.fetch("jobs").fetch("zizmor")
    if params(config).dig("zizmor", "advanced-security") == false
      assert_equal false, job.fetch("with").fetch("advanced-security")
      assert_equal({ "contents" => "read", "actions" => "read" }, job.fetch("permissions"))
    else
      assert_equal "write", job.fetch("permissions").fetch("security-events")
    end
  end

  def assert_pinprick(repo_root, name, config)
    return if exception?(config, "pinprick-audit")

    workflow = YAML.safe_load_file(File.join(repo_root, ".github/workflows/pinprick-audit.yml"),
                                   permitted_classes: [], aliases: false)
    with = workflow.fetch("jobs").fetch("audit").fetch("with")
    triggers = workflow.fetch(true)
    if params(config).dig("pinprick-audit", "pull-request") == false
      refute triggers.key?("pull_request"), "pinprick-audit must not duplicate the aggregate for #{name}"
    else
      assert_equal [".github/workflows/**"], triggers.fetch("pull_request").fetch("paths")
    end
    assert with.key?("advanced-security"), "pinprick-audit must pass advanced-security for #{name}"
    assert_equal params(config).dig("pinprick-audit", "fail-on-findings") != false,
                 with.fetch("fail-on-findings"),
                 "pinprick-audit fail-on-findings mismatch for #{name}"
  end
end
