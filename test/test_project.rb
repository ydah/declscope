# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "declscope"
require "declscope/project"
require "declscope/workspace"

class TestProject < Minitest::Test
  include Declscope

  def setup
    @root = File.realpath(Dir.mktmpdir)
    write "Gemfile"
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write(path, content = "")
    file = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, content)
    file
  end

  def project(**options)
    Project.new(root: @root, **options)
  end

  def source(path, content)
    write path, content
    project.sources.find { |file| file.path == path }
  end

  def test_modules_that_a_name_in_another_module_starts_from
    write "lib/shop.rb", "module Shop; class Cart; end; end"
    write "lib/item.rb", "module Shop; class Cart::Item; class Tag::Low; end; end; end"
    write "lib/core.rb", "class Core; end"
    write "lib/patch.rb", "module Shop; class Core::Patch; end; class ::Cart::Top; end; end"
    write "app/shop/core/view.rb", "module Shop; class Core::View; end; end"
    names = ->(files, path) { files.sources.find { |file| file.path == path }.facts.modules.map(&:first) }
    files = Workspace.new(root: @root)
    assert_equal %w[Shop Shop::Cart::Item Shop::Cart::Item::Tag::Low], names.call(files.project, "lib/item.rb")
    assert_equal %w[Shop Core::Patch Cart::Top], names.call(files.project, "lib/patch.rb")
    assert_equal %w[Shop Shop::Core::View], names.call(files.project, "app/shop/core/view.rb")
    files.open("lib/core.rb", "module Shop; module Core; end; end")
    assert_equal %w[Shop Shop::Core::Patch Cart::Top], names.call(files.project, "lib/patch.rb")
    kept = files.project.sources
    assert(files.project.sources.each_with_index.all? { |file, i| file.equal?(kept[i]) })
  end

  def test_files_that_go_away_during_the_search
    write "a.rb"
    gone = [write("gone.rb"), File.dirname(write("gone/b.rb"))]
    racing = Class.new(Project) do
      define_method(:listing) { |*args| super(*args).tap { FileUtils.rm_rf(gone) } }
    end
    assert_equal ["Gemfile", "a.rb"], racing.new(root: @root).sources.map(&:path)
  end

  def test_root_and_file_selection
    %w[lib/vendor lib/tmp lib/node_modules lib/.git vendor/app app/node_modules].each { |dir| write "#{dir}/a.rb", "bad syntax(" }
    paths = %w[Gemfile Rakefile app/a.rb app/b.rake app/c.ru app/d.gemspec app/e.jbuilder app/i.thor app/models/vendor/a.rb]
    paths.each { |path| write path }
    write "app/f.rb", "# DO NOT EDIT\ndef old_secret; end"
    write "app/g.rb", "# auto-generated\nputs @cache"
    write "app/h.html.erb", "<%= @email.downcase %>"
    write "app/a.rb", "class A; end\n# auto-generated"
    Dir.chdir(File.join(@root, "app")) { assert_equal @root, Project.root }
    files = project
    assert_equal paths, files.sources.map(&:path)
    %w[old_secret @cache @email downcase].each { |name| assert_includes files.excluded_names, name }
  end

  def test_code_that_only_an_older_ruby_accepts
    write "a.rb", "class A\n  private def go = 1\n  def set(x) = x[0, k: 1] = go\nend"
    assert_includes project.sources.map(&:path), "a.rb"
  end

  def test_syntax_error
    write "lib/oops.rb", "def oops("
    error = assert_raises(Error) { project.sources }
    assert_includes error.message, "lib/oops.rb"
  end

  def test_a_generator_template_only_mentions_names
    template = "class <%= name %>\n  def run = helper\nend"
    write "a.rb", "class A\n  private def helper = 1\n  private def unused = 1\nend"
    write "lib/generators/x/templates/model.rb", template
    files = project
    assert_equal %w[Gemfile a.rb], files.sources.map(&:path)
    assert_includes files.excluded.fetch("lib/generators/x/templates/model.rb"), "helper"
    write "lib/generators/x/model.rb", template
    assert_raises(Error) { project }
  end

  def test_composition
    write ".declscope.yaml", <<~YAML
      defaults: {private_methods: shared}
      rules:
        boundary: off
        surplus: off
        naming:
          public: true
          vocabulary: {Mouse: [wheel], bag: [item]}
      uses: {callbacks: [my_hook]}
      baseline: current.yml
    YAML
    write "app/.declscope.yml", <<~YAML
      rules:
        boundary: on
        naming:
          vocabulary: {mouse: [], Bag: [object]}
    YAML
    config = source("app/x.rb", "def x; end").config
    assert_equal "shared", config.dig("defaults", "private_methods")
    assert_equal "private", config.dig("defaults", "private_constants")
    assert_equal "on", config.dig("rules", "boundary")
    assert_equal "off", config.dig("rules", "surplus")
    assert_equal true, config.dig("rules", "naming", "public")
    assert_equal({ "mouse" => ["wheel"], "bag" => ["object"] }, config.dig("rules", "naming", "vocabulary"))
    assert_equal %w[my_hook], config.dig("uses", "callbacks")
    assert_equal File.join(@root, "current.yml"), config["baseline"]
    assert_equal "off", project.sources.first.config.dig("rules", "boundary")
  end

  def test_files_named_for_tests_are_tests_only_where_tests_are_kept
    tests = %w[test_a.rb test/b/test_b.rb gems/x/tests/test_c.rb spec/support/test_d.rb app/e_test.rb lib/f_spec.rb]
    others = %w[lib/test_flight.rb app/controllers/test_requests_controller.rb tools/test_common.rb]
    (tests + others).each { |path| write path }
    assert_equal tests.sort, project.sources.select(&:test?).map(&:path)
  end

  def test_validation
    ["rules: {extra: 3}", "rules: {surplus: on}", "rules: {naming: {fix: sometimes}}",
     "filter: {only: app/}", "tests: {roots: [test]}", "defaults: {private_methods: maybe}",
     "defaults: {private_methods: shared(user)}", "defaults: {private_methods: shared()}",
     "{compat: declscope, defaults: {private_methods: shared(descendants)}}",
     "filter: {only: [../app]}", "bad: bad"].each do |invalid|
      write ".declscope.yaml", invalid
      error = assert_raises(ArgumentError, invalid) { project.sources }
      assert_includes error.message, ".declscope.yaml"
    end
    write ".declscope.yaml", "rules: {surplux: off}"
    assert_match(/surplux.*surplus/, assert_raises(ArgumentError) { project.sources }.message)
  end

  def test_nested_filters
    write ".declscope.yml", <<~YAML
      filter:
        only: ["app/**"]
        omit: ["gen/", "./app/x.rb", "skip?.rb"]
    YAML
    write "app/.declscope.yaml", 'filter: {only: ["**/*.rb"], omit: ["other/**"]}'
    write "lib/.declscope.yaml", 'filter: {only: ["*.rb"], omit: ["b.rb"]}'
    %w[app/gen/x.rb app/nested/gen/z.rb app/nested/x.rb app/u.rb app/x.rb app/other/x.rb
       app/nested/skip1.rb app/nested/other/x.rb lib/a.rb lib/b.rb].each { |path| write path }
    files = project
    assert_equal %w[app/nested/other/x.rb app/nested/x.rb app/u.rb], files.sources.map(&:path)
    assert_equal 1, files.errors.size
    path, line, message = files.errors.first
    assert_equal ["lib/a.rb", 1], [path, line]
    assert_match(/filter.only stated in .* matches 1 file/, message)
  end

  def test_filters_with_alternatives
    write ".declscope.yaml", 'filter: {only: ["{app,lib/**}/*.rb"], omit: ["{b,x_{c,d}}.rb"]}'
    %w[app/a.rb app/b.rb app/x_c.rb app/in/a.rb lib/in/a.rb lib/in/x_d.rb db/a.rb].each { |path| write path }
    assert_equal %w[app/a.rb lib/in/a.rb], project.sources.map(&:path)
  end

  def test_explicit_config_and_baseline
    write ".declscope.yml", "invalid: a"
    write "lib/a.rb"
    write "lib/.declscope.yml", "invalid: b"
    baseline = write "lib/.declscope-baseline.yaml"
    explicit = write "settings.yml", "filter: {only: ['lib/**']}"
    files = project(config: explicit)
    assert_equal ["lib/a.rb"], files.sources.map(&:path)
    assert_equal baseline, files.sources.first.config["baseline"]
    assert_equal [explicit], files.sources.first.config_paths
    assert_includes files.paths, explicit
    assert_includes files.paths, baseline
  end

  def test_only_cancelled_above_a_local_omit
    write ".declscope.yaml", 'filter: {only: ["app/**"]}'
    write "lib/.declscope.yaml", 'filter: {only: ["*.rb"]}'
    write "lib/sub/.declscope.yml", 'filter: {omit: ["extra.rb"]}'
    write "lib/sub/extra.rb", "not ruby ("
    write "lib/sub/read.rb"
    assert_equal ["lib/sub/read.rb"], project.errors.map(&:first)
  end

  def test_with_content
    main = source("app/user.rb", "# declscope:namespace account\nclass User; end")
    original = source("spec/user_spec.rb", "class Test; end")
    copy = original.with_content("# declscope:ignore\nclass Test; end")
    assert_equal main.identity, copy.identity
    assert_equal ["ignore"], copy.directives[2].map(&:name)
    assert_empty original.directives
    assert_equal @root, copy.root
  end

  def test_namespace
    %w[user_repository UserRepository user-repository user_repository_test user_repository_spec
       test_user_repository].each do |name|
      assert_equal "user_repository", source("#{name}.rb", "").namespace
    end
    assert_equal "2fa", source("2fa.rb", "").namespace
    assert_equal "api_key", Namespace.normalize("APIKey")
    %w[load_user_repository_cache user_repositories UserRepositoryCache USER_REPOSITORY_LIMIT].each do |name|
      assert Namespace.qualifies?(name, "user_repository")
    end
    refute Namespace.qualifies?("superuser_repository", "user_repository")
    assert Namespace.qualifies?("wheel_delta", "mouse", "mouse" => ["wheel"])
  end

  def test_test_roots_and_namespace_overrides
    main = source("app/models/user.rb", "")
    write "lib/models/user.rb"
    assert_equal main.identity, source("spec/models/user_spec.rb", "").identity
    assert_equal main.identity, source("test/models/test_user.rb", "").identity
    other = source("app/models/user/authentication.rb", "# declscope:namespace ../user\nmodule X; end")
    assert_equal main.identity, other.identity
    refute_equal main.identity, source("else/user.rb", "").identity
    core = source("app/models/billing.rb", "# declscope:core\nclass Billing; end")
    assert core.core?
    assert_equal core.identity, source("spec/models/billing_spec.rb", "").identity
    assert_empty project(tests: false).sources.select(&:test?)
  end

  def test_tests_of_engines_and_gems_find_their_subjects
    %w[user core/app/models/user core/lib/shop/cache core/lib/shop/tax core/lib/other/tax lib/shop/cache lib/shop/io/pipe].each { |path| write "#{path}.rb" }
    tests = { "core/spec/models/user_spec.rb" => "core/app/models/user.rb", "core/spec/cache_spec.rb" => "core/lib/shop/cache.rb",
              "test/test_cache.rb" => "lib/shop/cache.rb", "test/io/pipe_test.rb" => "lib/shop/io/pipe.rb" }
    [*tests.keys, "core/spec/tax_spec.rb", "contest/user_test.rb"].each { |path| write path }
    files = project.sources.to_h { |file| [file.path, file.identity] }
    tests.each { |test, subject| assert_equal files[subject], files[test], test }
    assert_equal ["core/spec", "tax"], files["core/spec/tax_spec.rb"]
    assert_equal ["contest", "user"], files["contest/user_test.rb"]
  end

  def test_custom_test_roots_and_patterns
    write ".declscope.yaml", <<~YAML
      tests:
        roots: {checks: [src]}
        patterns: ["checks/**/*.rb"]
    YAML
    main = source("src/user.rb", "")
    assert_equal main.identity, source("checks/user.rb", "").identity
    refute source("spec/user_spec.rb", "").test?
  end

  def test_directive_locations
    file = source("auth.rb", <<~'CODE')
      # frozen_string_literal: true
      # declscope:namespace user

      # declscope:shared

      module User::Authentication
        # declscope:private
        def digest(value) = Digest::SHA256.hexdigest(value)

        def normalize(value) # declscope:shared -- Billing も使う
          value.to_s.strip
        end

        def reset
          # declscope:shared
          @token_cache = {}
        end
      end
    CODE
    assert_empty file.errors
    assert_equal({ nil => [2, 4], 8 => [7], 10 => [10], 16 => [15] },
                 file.directives.transform_values { |entries| entries.map { |d| d.location.start_line } })
    assert_equal "Billing も使う", file.directives[10].first.reason
    assert_equal "user", file.namespace
  end

  def test_malformed_and_misplaced
    file = source("user_spec.rb", <<~CODE)
      #declscope:shared
      #  declscope:shared
      # declscope: shared
      =begin
      # declscope:private
      =end
      # declscope:namespace Billing
      # declscope:namespace ../missing/user
      # declscope:shared(test)
      class User
        # declscope:core
        # declscope:bogus
        def test
          # declscope:private
          puts "hello"
        end
      end
    CODE
    assert_equal [1, 2, 3, 5, 7, 8, 9, 11, 12, 14], file.errors.map(&:first)
    assert_match(/valid snake_case/, file.errors[4].last)
    assert_match(/does not exist/, file.errors[5].last)
    assert_match(/misplaced/, file.errors.last.last)
    assert_empty file.directives
  end

  def test_mistakes_in_scopes_name_what_to_write
    {
      "private(b)" => "write # declscope:shared(b)", "private()" => "write # declscope:private", "shared (b)" => "write # declscope:shared(b)",
      "shared()" => "empty principal", "ignore(boundary)" => "write # declscope:ignore boundary", "share(b)" => "Did you mean shared?"
    }.each do |text, advice|
      file = source("a.rb", "class A\n  # declscope:#{text}\n  private def one = 1\nend\n")
      assert_equal [2], file.errors.map(&:first), text
      assert file.errors[0].last.end_with?(advice) || file.errors[0].last.start_with?(advice), file.errors[0].last
    end
  end

  def test_duplicate_and_conflicting
    file = source("a.rb", <<~CODE)
      # declscope:private
      # declscope:private
      # declscope:shared
      class User
        # declscope:ignore boundary, qualify
        private def foo = 1 # declscope:ignore qualify,boundary
        # declscope:ignore typo
        # declscope:ignore boundary,
        private attr_reader :a
      end
    CODE
    assert_equal [2, 3, 6, 7, 8], file.errors.map(&:first)
    assert_equal ["private"], file.directives[4].map(&:name)
    assert_equal ["boundary", "qualify"], file.directives[6].first.rules
    assert_equal 9, file.bindings[8]
  end

  def test_scope
    assert_equal Scope::PRIVATE, Scope.narrowest([])
    test_use = Access.new("user_spec", false, true, false, false)
    assert_equal Scope::SHARED_TEST, Scope.narrowest([test_use])
    other = test_use.with(namespace: "user", from_test: false)
    assert_equal Scope::SHARED, Scope.narrowest([test_use, other], classic: true)
    assert_equal "shared(test, user)", Scope.narrowest([test_use, other]).to_s
    assert_equal Scope::SHARED, Scope.narrowest([other.with(namespace: nil)])
  end
end
