# frozen_string_literal: true

# Usage: ruby corpus/run.rb DIR [NAME...]
# Analyze the checkouts under DIR without configuration and record the findings per rule in
# corpus/results/NAME.json. On copies, check that fixes converge and leave every file valid Ruby,
# and that a baseline clears the findings. Prints time and memory as a Markdown table.
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"

EXE = File.expand_path("../exe/declscope", __dir__)
RESULTS = File.join(__dir__, "results")
# Every rule and fix that is off by default.
ALL_FIXES = { "rules" => { "surplus" => "strict", "unused" => "strict",
                           "naming" => { "qualify" => "always", "fix" => true } } }.freeze

def declscope(root, *args)
  out, err, status = Open3.capture3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, *args, chdir: root)
  raise "declscope #{args.join(' ')} failed in #{root}: #{err[0, 2000]}" unless [0, 3].include?(status.exitstatus)

  out
end

def findings(root) = JSON.parse(declscope(root, "--format", "json")).fetch("findings")

def identity(finding) = finding.values_at("path", "rule", "message")

# Copies share blocks with the checkout where the file system can.
def copy(root)
  Dir.mktmpdir do |dir|
    target = File.join(File.realpath(dir), File.basename(root))
    flags = RUBY_PLATFORM.include?("darwin") ? %w[-Rc] : %w[-R --reflink=auto]
    system("cp", *flags, root, target, exception: true)
    yield target
  end
end

def invalid_files(root, original)
  Dir.glob("**/*.rb", base: root).select do |path|
    source = File.binread(File.join(root, path))
    next if source == File.binread(File.join(original, path))

    begin
      RubyVM::InstructionSequence.compile(source.force_encoding(Encoding::UTF_8), path)
      false
    rescue SyntaxError
      true
    end
  end
end

def check_fixes(root, config)
  copy(root) do |target|
    File.write(File.join(target, ".declscope.yaml"), YAML.dump(config)) unless config.empty?
    before = findings(target)
    after = before
    # A fix held back in one pass because of another can be safe in the next.
    passes = (1..10).find do
      declscope(target, "--fix")
      after = findings(target)
      after.none? { |f| f["fix"] }
    end
    { "fixable" => before.count { |f| f["fix"] }, "passes" => passes, "left_fixable" => after.count { |f| f["fix"] },
      "new" => (after.map { |f| identity(f) } - before.map { |f| identity(f) }).size,
      "invalid" => invalid_files(target, root).size }
  end
end

def check_baseline(root)
  copy(root) do |target|
    declscope(target, "baseline")
    findings(target).size
  end
end

def measure(root)
  script = <<~RUBY
    require "declscope"
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    project = Declscope::Project.new(root: Dir.pwd)
    findings = Declscope::Analysis.new(project).diagnostics
    seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    puts JSON.generate(files: project.sources.size, seconds: seconds.round(1),
                       megabytes: `ps -o rss= -p \#{Process.pid}`.to_i / 1024, rules: findings.map(&:rule).tally.sort.to_h)
  RUBY
  out, status = Open3.capture2(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rjson", "-e", script, chdir: root)
  raise "analysis failed in #{root}" unless status.success?

  JSON.parse(out)
end

Thread.report_on_exception = false
dir = File.expand_path(ARGV.shift || abort("usage: ruby corpus/run.rb DIR [NAME...]"))
names = ARGV.empty? ? YAML.safe_load_file(File.join(__dir__, "corpora.yml")).keys : ARGV
rows = names.to_h do |name|
  root = File.join(dir, name)
  measured = measure(root)
  jobs = { "fix" => -> { check_fixes(root, {}) }, "all_fixes" => -> { check_fixes(root, ALL_FIXES) },
           "after_baseline" => -> { check_baseline(root) } }
  checks = jobs.map { |key, job| Thread.new { [key, job.call] } }.to_h(&:value)
  [name, measured.merge(checks)]
end

puts "| Corpus | Files | Seconds | MB |", "| --- | ---: | ---: | ---: |"
rows.each { |name, row| puts "| #{name} | #{row['files']} | #{row['seconds']} | #{row['megabytes']} |" }

FileUtils.mkdir_p(RESULTS)
rows.each do |name, row|
  File.write(File.join(RESULTS, "#{name}.json"), "#{JSON.pretty_generate(row.except('seconds', 'megabytes'))}\n")
end

broken = rows.select do |_, row|
  row["after_baseline"].positive? || row.values_at("fix", "all_fixes").any? { |fix| fix.values_at("left_fixable", "invalid").any?(&:positive?) }
end
abort "fixes or baselines failed for #{broken.keys.join(', ')}" unless broken.empty?
