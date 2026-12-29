# frozen_string_literal: true

# Usage: ruby corpus/fetch.rb DIR [NAME...]
# Check out the pinned commits under DIR. Only files declscope reads are downloaded.
require "fileutils"
require "yaml"

# The first two take files without an extension, which may be scripts.
PATTERNS = %w[* !*.* *.rb *.rake *.ru *.gemspec *.jbuilder *.erb *.haml *.slim *.rhtml Gemfile Gemfile.lock Rakefile].freeze

dir = File.expand_path(ARGV.shift || abort("usage: ruby corpus/fetch.rb DIR [NAME...]"))
corpora = YAML.safe_load_file(File.join(__dir__, "corpora.yml"))
corpora = corpora.slice(*ARGV) unless ARGV.empty?

threads = corpora.map do |name, corpus|
  Thread.new do
    root = File.join(dir, name)
    FileUtils.mkdir_p(root)
    git = lambda do |*args|
      # A host may refuse for a moment.
      [20, 60].each { |pause| system("git", "-C", root, *args) ? return : sleep(pause) }
      system("git", "-C", root, *args, exception: true)
    end
    git.call("init", "-q")
    git.call("sparse-checkout", "set", "--no-cone", *PATTERNS)
    git.call("fetch", "-q", "--depth", "1", "--filter=blob:none", corpus.fetch("repository"), corpus.fetch("commit"))
    # A partial clone reads missing blobs from the promisor remote.
    git.call("config", "remote.origin.url", corpus.fetch("repository"))
    git.call("config", "remote.origin.promisor", "true")
    git.call("checkout", "-q", "-f", "FETCH_HEAD")
    puts "#{name}: #{Dir.glob(File.join(root, '**/*.rb')).size} .rb files"
  end
end
threads.each(&:join)
