# frozen_string_literal: true

# Usage: ruby -Ilib corpus/sample.rb ROOT [COUNT] [SEED]
# Print randomly chosen boundary findings with their source, as a checklist for a person to judge.
require "declscope"

root = File.expand_path(ARGV.fetch(0) { abort "usage: ruby -Ilib corpus/sample.rb ROOT [COUNT] [SEED]" })
count, seed = ARGV.fetch(1, "50").to_i, ARGV.fetch(2, "1").to_i

project = Declscope::Project.new(root:, allow_errors: true)
analysis = Declscope::Analysis.new(project, baseline: false, fixes: false)
excerpt = lambda do |path, line|
  lines = analysis.source(path).content.lines
  first = [line - 3, 0].max
  "    #{path}:#{line}\n" + lines[first, 5].each_with_index.map { |text, i| "    #{first + i + 1 == line ? '>' : ' '} #{text}" }.join
end

analysis.diagnostics.select { |finding| finding.rule == "boundary" }.sample(count, random: Random.new(seed)).each do |finding|
  use = finding.related.first
  puts "- [ ] #{finding.message}", "", excerpt.call(finding.path, finding.line), "", excerpt.call(use[:path], use[:line]), ""
end
