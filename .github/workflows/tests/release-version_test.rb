require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

class ReleaseVersionTest < Minitest::Test
  SCRIPT = File.expand_path("../release-version.rb", __dir__)

  def setup
    @repo = Dir.mktmpdir("release-version-")
    @notes = File.join(@repo, "release-notes.md")
    @registry = File.join(@repo, "registry.json")
    bin = File.join(@repo, "bin")
    Dir.mkdir(bin)
    File.write(File.join(bin, "curl"), <<~SH)
      #!/bin/sh
      for url do :; done
      [ "$url" = "https://pub.dev/api/packages/aio_image_view" ] && [ "$REGISTRY_AVAILABLE" = yes ] || exit 22
      cat "$REGISTRY_FIXTURE"
    SH
    File.chmod(0o755, File.join(bin, "curl"))
    @env = {
      "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
      "REGISTRY_FIXTURE" => @registry,
      "REGISTRY_AVAILABLE" => "yes",
      "GITHUB_EVENT_NAME" => "pull_request",
      "GITHUB_SHA" => ""
    }
    git("init", "-q")
    write_pubspec("1.1.0")
    git("add", "pubspec.yaml")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "Baseline")
    @base = git("rev-parse", "HEAD").strip
    git("tag", "aio_image_view-v1.1.0")
    published("1.0.0-dev.1", "1.0.0", "1.1.0")
  end

  def teardown
    FileUtils.remove_entry(@repo)
  end

  def git(*args)
    output, status = Open3.capture2e("git", *args, chdir: @repo)
    raise output unless status.success?
    output
  end

  def write_pubspec(version, extra = "")
    File.write(File.join(@repo, "pubspec.yaml"), "name: aio_image_view\nversion: '#{version}'\n#{extra}")
  end

  def changelog(text)
    File.write(File.join(@repo, "CHANGELOG.md"), text)
  end

  def candidate(version)
    write_pubspec(version)
    changelog("# Changelog\n\n## [#{version}] - 2026-11-29\n\n### Fixed\n\n- New notes.\n\n## [1.0.0]\n\nOld notes.\n")
  end

  def published(*versions)
    File.write(@registry, JSON.generate(name: "aio_image_view", versions: versions.map { |v| {version: v} }))
  end

  def run_version(lane = "main", before = @base)
    Open3.capture3(@env, RbConfig.ruby, SCRIPT, lane, before, @notes, chdir: @repo)
  end

  def reject(reason, lane = "main", before = @base)
    _, error, status = run_version(lane, before)
    refute status.success?, "expected #{reason} to block the release"
    assert_match(reason, error)
  end

  def test_unchanged_version_and_branch_creation_do_not_release_or_need_the_registry
    @env["REGISTRY_AVAILABLE"] = "no"
    write_pubspec("1.1.0", "dependencies: {http: ^1.6.0}\n")
    output, _, status = run_version
    assert status.success?
    assert_empty output
    refute File.exist?(@notes)
    reject(/prerelease/, "dev")
    candidate("1.1.1")
    output, _, status = run_version("main", "0" * 40)
    assert status.success?
    assert_empty output
  end

  def test_lane_classification_and_valid_version
    candidate("1.2.0+build-with-hyphen")
    assert run_version.last.success?
    reject(/prerelease/, "dev")
    candidate("1.2.0-dev.1+build")
    assert run_version("dev").last.success?
    reject(/stable/)
    candidate("1.2.0-dev..1")
    reject(/Invalid/, "dev")
  end

  def test_notes_from_exact_version_are_shared_by_pr_and_release
    candidate("1.1.1")
    output, error, status = run_version
    assert status.success?, error
    assert_equal "version=1.1.1\ntag=aio_image_view-v1.1.1\n", output
    assert_equal "### Fixed\n\n- New notes.\n", File.read(@notes)
    changelog("## 1.1.10\n- Other version.\n")
    reject(/changelog/i)
    changelog("## 1.1.1\n\n## [1.1.0]\n- Previous version.\n")
    reject(/changelog/i)
  end

  def test_rejects_used_versions_in_git_or_pub_before_merge
    candidate("1.1.1")
    git("tag", "aio_image_view-v1.1.1")
    reject(/tag.*already/i)
    candidate("1.1.2")
    published("1.0.0", "1.1.2")
    reject(/already published/i)
  end

  def test_nonforward_history_and_distinct_release_lanes
    candidate("1.0.9")
    reject(/advance|newer/i)
    git("tag", "aio_image_view-v1.1.9")
    candidate("1.1.7")
    reject(/1\.1\.9/)
    published("1.1.0", "1.2.0", "2.0.0-dev.10")
    candidate("1.1.10")
    reject(/1\.2\.0/)
    candidate("1.2.1")
    assert run_version.last.success?, "stable fixes can precede next major prereleases"
    candidate("2.0.0-dev.2")
    reject(/2\.0\.0-dev\.10/, "dev")
    candidate("2.0.0-dev.11")
    assert run_version("dev").last.success?
  end

  def test_numeric_build_order_and_unrelated_tags
    published("1.1.0", "1.2.0+build.10")
    git("tag", "another_package-v99.0.0")
    candidate("1.2.0+build.2")
    reject(/1\.2\.0\+build\.10/)
    candidate("1.2.0+build.11")
    assert run_version.last.success?
  end

  def test_release_retry_requires_the_tagged_commit
    candidate("1.1.1")
    git("add", "pubspec.yaml", "CHANGELOG.md")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "Release")
    commit = git("rev-parse", "HEAD").strip
    git("tag", "aio_image_view-v1.1.1", commit)
    published("1.1.0", "1.1.1", "1.2.0")
    @env["GITHUB_SHA"] = commit
    reject(/tag.*already/i)
    @env["GITHUB_EVENT_NAME"] = "push"
    assert run_version.last.success?, "an exact release retry can finish its GitHub release"
    @env["GITHUB_SHA"] = @base
    reject(/tag.*already/i)
  end

  def test_missing_baseline_or_registry_fails_closed
    candidate("1.1.1")
    reject(/previous pubspec/i, "main", "missing-ref")
    published()
    reject(/pub\.dev/i)
    @env["REGISTRY_AVAILABLE"] = "no"
    reject(/registry|pub\.dev/i)
  end
  def commit_candidate(version)
    candidate(version)
    git("add", "CHANGELOG.md", "pubspec.yaml")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "Candidate")
    git("rev-parse", "HEAD").strip
  end

  def verify_tag(tag, sha)
    Open3.capture3(@env, RbConfig.ruby, SCRIPT, "--verify-tag", tag, sha, chdir: @repo)
  end

  def test_stable_publisher_accepts_annotated_ancestor_but_rejects_wrong_lane_name_and_sha
    tag = "aio_image_view-v1.1.1"
    commit = commit_candidate("1.1.1")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "tag.gpgsign=false", "tag", "-a", tag, "-m", "Release")
    annotated = git("rev-parse", "refs/tags/#{tag}").strip
    git("update-ref", "refs/remotes/origin/main", @base)
    git("update-ref", "refs/remotes/origin/dev", commit)
    _, error, status = verify_tag(tag, commit)
    refute status.success?
    assert_match(/main/, error)

    newer = commit_candidate("1.1.2")
    git("update-ref", "refs/remotes/origin/main", newer)
    assert verify_tag(tag, commit).last.success?
    assert verify_tag(tag, annotated).last.success?
    refute verify_tag(tag, newer).last.success?
    git("tag", "aio_image_view-v1.1.9", commit)
    refute verify_tag("aio_image_view-v1.1.9", commit).last.success?
    refute verify_tag("other-v1.1.1", commit).last.success?
  end

  def test_publisher_rejects_a_merged_topic_commit_with_the_release_version
    topic = commit_candidate("1.1.1")
    tree = git("rev-parse", "#{topic}^{tree}").strip
    merge = git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "commit-tree", tree, "-p", @base, "-p", topic, "-m", "Merge release").strip
    git("update-ref", "refs/remotes/origin/main", merge)
    git("tag", "aio_image_view-v1.1.1", topic)
    git("merge-base", "--is-ancestor", topic, merge)
    assert_equal git("show", "#{topic}:pubspec.yaml"), git("show", "#{merge}:pubspec.yaml")

    _, error, status = verify_tag("aio_image_view-v1.1.1", topic)
    refute status.success?, "A merged topic commit is outside the main release line."
    assert_match(/first-parent history of main/, error)
  end

  def test_prerelease_publisher_requires_the_dev_lane
    commit = commit_candidate("1.2.0-dev.1")
    tag = "aio_image_view-v1.2.0-dev.1"
    git("tag", tag, commit)
    git("update-ref", "refs/remotes/origin/main", commit)
    git("update-ref", "refs/remotes/origin/dev", @base)
    _, error, status = verify_tag(tag, commit)
    refute status.success?
    assert_match(/dev/, error)
    git("update-ref", "refs/remotes/origin/dev", commit)
    assert verify_tag(tag, commit).last.success?
  end

  def test_release_retry_accepts_only_a_published_release_in_the_right_lane
    release_file = File.expand_path("../auto-release.yml", __dir__)
    steps = YAML.safe_load(File.read(release_file)).fetch("jobs").fetch("release").fetch("steps")
    script = steps.find { |step| step["name"] == "Create GitHub release" }.fetch("run")
    gh = File.join(@repo, "bin", "gh")
    File.write(gh, <<~SH)
      #!/bin/sh
      case "$2" in
        view) [ "$EXISTING_STATE" != missing ] || exit 1; echo "$EXISTING_STATE" ;;
        create) echo created > "$RUNNER_TEMP/created" ;;
        *) exit 2 ;;
      esac
    SH
    File.chmod(0o755, gh)
    env = @env.merge("RUNNER_TEMP" => @repo, "RELEASE_TAG" => "aio_image_view-v1.1.1")
    {"main" => "stable", "dev" => "prerelease"}.each do |lane, expected|
      %w[stable prerelease draft].each do |state|
        _, _, status = Open3.capture3(env.merge("GITHUB_REF_NAME" => lane, "EXISTING_STATE" => state),
                                      "bash", "-eu", "-c", script, chdir: @repo)
        assert_equal state == expected, status.success?, "#{lane} with existing #{state}"
        refute File.exist?(File.join(@repo, "created"))
      end
    end
    _, error, status = Open3.capture3(env.merge("GITHUB_REF_NAME" => "main", "EXISTING_STATE" => "missing"),
                                      "bash", "-eu", "-c", script, chdir: @repo)
    assert status.success?, error
    assert File.exist?(File.join(@repo, "created"))
  end

end
