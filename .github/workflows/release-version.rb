require "json"
require "open3"
require "yaml"

PACKAGE = "aio_image_view"
TAG_PREFIX = "#{PACKAGE}-v"
IDENTIFIERS = /[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*/
VERSION = /\A(\d+)\.(\d+)\.(\d+)(?:-(#{IDENTIFIERS}))?(?:\+(#{IDENTIFIERS}))?\z/
Version = Struct.new(:text, :prerelease, :order)

def identifiers(text)
  text.to_s.split(".").map { |part| part.match?(/\A\d+\z/) ? [0, part.to_i] : [1, part] }
end

# Pub orders numeric identifiers numerically, prereleases before stable, and
# build metadata after the otherwise identical version without it.
def parse_version(text)
  match = VERSION.match(text) if text.is_a?(String)
  return unless match
  pre = match[4]
  order = [match[1].to_i, match[2].to_i, match[3].to_i,
           pre ? 0 : 1, identifiers(pre), identifiers(match[5])]
  Version.new(text, !pre.nil?, order)
end

def pubspec_version(contents)
  pubspec = YAML.safe_load(contents)
  abort "Expected package #{PACKAGE}." unless pubspec.fetch("name") == PACKAGE
  text = pubspec.fetch("version")
  parse_version(text) || abort("Invalid package version #{text.inspect}.")
end

def output_of(message, *command)
  output, status = Open3.capture2(*command)
  abort message unless status.success?
  output
end

def published_versions
  json = output_of("Unable to read the pub.dev registry for #{PACKAGE}.",
                   "curl", "--fail", "--silent", "--show-error", "--retry", "2", "--max-time", "30",
                   "https://pub.dev/api/packages/#{PACKAGE}")
  catalog = JSON.parse(json)
  abort "Unexpected pub.dev package." unless catalog.fetch("name") == PACKAGE
  versions = catalog.fetch("versions")
  abort "Missing release history from pub.dev." unless versions.is_a?(Array) && !versions.empty?
  versions.map do |record|
    parse_version(record.fetch("version")) || abort("Invalid version in the pub.dev registry.")
  end
end

def release_notes(version)
  sections = File.read("CHANGELOG.md").split(/^##[ \t]+/).drop(1)
  bodies = sections.select do |section|
    heading = section.split(/\s+/, 2).first
    heading == version || heading == "[#{version}]"
  end
  abort "Expected exactly one changelog entry for #{version}." unless bodies.size == 1
  notes = bodies.first.partition("\n").last.strip
  unless notes.lines.any? { |line| !line.strip.empty? && !line.start_with?("#") }
    abort "Empty changelog entry for #{version}."
  end
  notes + "\n"
end

def verify_publish_tag(tag, event_sha)
  unless tag.start_with?(TAG_PREFIX) && parse_version(tag.delete_prefix(TAG_PREFIX)) &&
         event_sha.match?(/\A[0-9a-f]{40}\z/)
    abort "Expected an aio_image_view version tag and its event SHA."
  end
  commit = output_of("Invalid event SHA #{event_sha}.", "git", "rev-parse", "--verify", "#{event_sha}^{commit}").strip
  tagged = output_of("Missing release tag #{tag}.", "git", "rev-parse", "--verify", "refs/tags/#{tag}^{commit}").strip
  abort "Event SHA and #{tag} refer to different commits." unless commit == tagged

  manifest = output_of("Missing tagged pubspec.", "git", "show", "#{commit}:pubspec.yaml")
  version = pubspec_version(manifest)
  abort "Tag #{tag} does not match the tagged pubspec." unless tag == TAG_PREFIX + version.text
  lane = version.prerelease ? "dev" : "main"
  history = output_of("Unable to read the protected #{lane} branch.", "git", "rev-list",
                      "--first-parent", "refs/remotes/origin/#{lane}")
  unless history.each_line.any? { |sha| sha.chomp == commit }
    abort "Tagged commit #{commit} is outside the first-parent history of #{lane}."
  end
  puts "Verified #{tag} at #{commit} on #{lane}."
end

def validate_candidate(lane, before_sha, notes_file)
  abort "Expected a main or dev release lane." unless %w[main dev].include?(lane)
  version = pubspec_version(File.read("pubspec.yaml"))
  abort "main requires a stable version, got #{version.text}." if lane == "main" && version.prerelease
  abort "dev requires a prerelease version, got #{version.text}." if lane == "dev" && !version.prerelease
  return if before_sha == "0" * 40

  before = output_of("Unable to read the previous pubspec at #{before_sha}.", "git", "show", "#{before_sha}:pubspec.yaml")
  previous = pubspec_version(before)
  return if previous.text == version.text
  abort "Version #{version.text} must advance past #{previous.text}." unless (version.order <=> previous.order) == 1

  notes = release_notes(version.text)
  tag = TAG_PREFIX + version.text
  refs = output_of("Unable to read package tags.", "git", "for-each-ref",
                   "--format=%(refname:strip=2)", "refs/tags/#{TAG_PREFIX}*").lines.map(&:chomp)
  if refs.include?(tag)
    tag_commit = output_of("Unable to read #{tag}.", "git", "rev-parse", "refs/tags/#{tag}^{commit}").strip
    unless ENV["GITHUB_EVENT_NAME"] == "push" && tag_commit == ENV["GITHUB_SHA"]
      abort "Tag #{tag} already exists at #{tag_commit}."
    end
  else
    published = published_versions
    abort "Version #{version.text} is already published on pub.dev." if published.any? { |v| v.text == version.text }
    tagged = refs.map { |ref| parse_version(ref.delete_prefix(TAG_PREFIX)) }.compact
    history = published + tagged
    history.reject!(&:prerelease) if lane == "main"
    latest = history.max_by(&:order)
    if latest && (version.order <=> latest.order) != 1
      abort "Version #{version.text} must advance past #{latest.text}."
    end
  end

  File.write(notes_file, notes)
  puts "version=#{version.text}"
  puts "tag=#{tag}"
end

if ARGV.first == "--verify-tag"
  verify_publish_tag(*ARGV.drop(1))
else
  validate_candidate(*ARGV)
end
