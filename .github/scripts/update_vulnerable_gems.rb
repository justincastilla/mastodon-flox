# frozen_string_literal: true

# Updates only the gems that bundler-audit reports as vulnerable, and writes a
# pull request description. Used by .github/workflows/gem-security-updates.yml.
#
# Usage: bundle exec ruby .github/scripts/update_vulnerable_gems.rb SUMMARY_FILE

# rubocop:disable I18n/RailsI18n/DecorateString -- maintainer-facing output

require 'bundler'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

# Advisories contain non-ASCII text, whatever the locale is.
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path('../..', __dir__)
CONFIG = File.join(ROOT, 'config/bundler-audit.yml')

# bundler-audit exits 1 both for findings and for errors, so rely on its JSON.
def audit(dir)
  command = ['bundle', 'exec', 'bundler-audit', 'check', dir, '--format', 'json']
  command.push('--config', CONFIG) if File.exist?(CONFIG)
  output, error, = Open3.capture3(*command, chdir: ROOT)
  JSON.parse(output).fetch('results')
rescue JSON::ParserError, KeyError
  abort "bundler-audit did not return a report:\n#{error}#{output}"
end

def vulnerable_gems(results)
  results.filter_map { |result| result.dig('gem', 'name') }.uniq.sort
end

def locked_versions(dir)
  Bundler::LockfileParser.new(File.read(File.join(dir, 'Gemfile.lock'))).specs.to_h { |spec| [spec.name, spec.version.to_s] }
end

def update_lockfile(dir, gems, *flags)
  Bundler.with_unbundled_env do
    system({ 'BUNDLE_GEMFILE' => File.join(dir, 'Gemfile') }, 'bundle', 'lock', '--update', *gems, '--conservative', *flags, chdir: dir)
  end
end

# `bundle lock` rewrites these sections for the versions that ran it. Keep the
# original ones.
def restore_tool_versions(dir)
  pattern = /^(?:RUBY VERSION|BUNDLED WITH)\n.*\z/m
  original = File.read(File.join(ROOT, 'Gemfile.lock'))[pattern]
  path = File.join(dir, 'Gemfile.lock')
  File.write(path, File.read(path).sub(pattern) { original }) if original
end

# Advisory text comes from a third party: keep it on one line and inert.
def plain(text)
  text.to_s.gsub(/\s+/, ' ').gsub(/[|<>\[\]`@\\]/, ' ').strip
end

def advisory_rows(results)
  results.filter_map do |result|
    next unless result['advisory']

    advisory = result['advisory']
    id = advisory['ghsa'] ? "GHSA-#{advisory['ghsa'].delete_prefix('GHSA-')}" : advisory['id']
    "| #{plain(result.dig('gem', 'name'))} | #{plain(id)} | #{plain(advisory['criticality'] || 'unrated')} | #{plain(advisory['title'])} |"
  end
end

def summary(before, after, results, remaining)
  changes = (before.keys | after.keys).sort.reject { |name| before[name] == after[name] }
  lines = ['Updates the gems that `bundler-audit` reports as vulnerable on `main`.', '', '| Gem | From | To |', '|---|---|---|']
  lines.concat(changes.map { |name| "| #{name} | #{before[name] || 'new'} | #{after[name] || 'removed'} |" })
  lines.push('', '## Advisories', '', '| Gem | Advisory | Severity | Issue |', '|---|---|---|---|', *advisory_rows(results))
  lines.push('', '## Still vulnerable', '', "Needs a manual fix, usually because another gem or the Gemfile holds it back: #{remaining.join(', ')}.") if remaining.any?
  lines.push('', 'Opened by the Gem Security Updates workflow. Wait for the tests to pass before merging.')
  "#{lines.join("\n")}\n"
end

summary_file = ARGV.fetch(0) { abort 'Usage: update_vulnerable_gems.rb SUMMARY_FILE' }

results = audit(ROOT)
if results.empty?
  puts 'No vulnerable gems.'
  exit
end

# Work on a copy: bundler-audit has to keep running from the installed bundle,
# which would no longer match an updated Gemfile.lock.
Dir.mktmpdir do |dir|
  FileUtils.cp(%w(Gemfile Gemfile.lock .ruby-version).map { |name| File.join(ROOT, name) }, dir)
  before = locked_versions(dir)

  # Prefer patch releases, and move further only for gems that still need it.
  remaining = vulnerable_gems(results)
  [['--patch'], ['--minor'], []].each do |flags|
    break if remaining.empty?

    puts "Updating #{remaining.join(', ')} #{flags.join}"
    update_lockfile(dir, remaining, *flags) || warn('bundle lock failed, trying the next level')
    remaining = vulnerable_gems(audit(dir))
  end

  restore_tool_versions(dir)
  FileUtils.cp(File.join(dir, 'Gemfile.lock'), File.join(ROOT, 'Gemfile.lock'))
  File.write(summary_file, summary(before, locked_versions(dir), results, remaining))
  puts "Still vulnerable: #{remaining.join(', ')}" if remaining.any?
end

# rubocop:enable I18n/RailsI18n/DecorateString
