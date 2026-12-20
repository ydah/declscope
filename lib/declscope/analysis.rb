# frozen_string_literal: true

require_relative "analysis/subject"
require_relative "evidence"
require_relative "baseline"
require_relative "fix"

module Declscope
  Finding = Struct.new(:path, :line, :column, :rule, :message, :related, :key, :state, :edits, :subject) do
    def signature = [path, rule, key || message]

    def as_json
      json = { path:, line:, column:, rule:, message:, related:, fix: edits.any? }
      return json unless subject

      evidence = related.flat_map { |u| u[:evidence] || [] }.uniq
      json.merge(declaration: subject.label, scope: subject.scope.to_s, needs: subject.needed.to_s,
                 evidence: evidence.empty? ? ["static"] : evidence)
    end
  end

  class Analysis
    include Rule
    attr_reader :sources, :sites, :findings, :project, :index, :evidence

    # evidence: runtime evidence bound to sources. By default it is loaded from the project.
    def initialize(project, sources: project.sources, baseline: true, fixes: true, shrink: false,
                   evidence: Evidence.load(project.root)&.bind(sources))
      @project, @sources, @fixes = project, sources, fixes
      @shrink = shrink
      @evidence = evidence
      @gem = project.paths.any? { |path| path.end_with?(".gemspec") } if shrink
      @index = Index.new(sources, possible_names: project.excluded_names, evidence:)
      @sites = @index.declarations.map { |decl| Subject.new(decl, @index.uses(decl), @index) }
      nonempty = sources.reject(&:empty?)
      @multiple = [true, false].to_h do |tests|
        packages = (tests ? nonempty : nonempty.reject(&:test?)).group_by { |file| File.dirname(file.path) }
        [tests, packages.transform_values { |files| files.map(&:identity).uniq.size > 1 }]
      end
      @records = Hash.new { |cache, path| cache[path] = baseline ? Baseline.load(path).to_set : Set.new }
      @reserved = Set.new
      @used = {}.compare_by_identity
      @dependents = {}.compare_by_identity
      @findings = []
      sites.each { |site| check(site) }
      sources.each { |file| check_directives(file) }
      project.errors.each do |path, line, message|
        findings << Finding.new(path, line, 1, FILTER, message, [], nil, :reported, [])
      end
      findings.sort_by! { |d| [d.path, d.line, d.column, d.rule] }
    end

    def diagnostics
      @diagnostics ||= findings.select { |d| d.state == :reported }
    end

    # Validate exactly the edits selected by the caller, including interactions across rules.
    def verify(selected = diagnostics)
      changes = Fix.changes(selected)
      return if changes.empty?

      updated = sources.map { |file| changes.key?(file) ? file.with_content(changes[file]) : file }
      evidence = @evidence && Evidence.new(@evidence.snapshot, @evidence.trace).bind(updated)
      after = Analysis.new(@project, sources: updated, fixes: false, evidence:).diagnostics
      allowed = (diagnostics - selected.select { |d| d.edits.any? }).map(&:signature).tally
      return if after.all? { |d| (allowed[d.signature] = allowed.fetch(d.signature, 0) - 1) >= 0 }

      selected.each { |d| d.edits = [] }
    rescue Error
      selected.each { |d| d.edits = [] }
    end

    private

    def check(site)
      site.directives.each { |d| (@dependents[d] ||= []) << site }
      check_overpublic(site) if @shrink
      return if @shrink == :only

      check_boundary(site)
      check_qualify(site)
    end

    def check_overpublic(site)
      decl = site.decl
      return unless internal?(site.file) && decl.kind == :method && decl.visibility == :public
      return unless site.uses.all? { |use| use.via.nil? && use.owner == decl.owner }
      return if @index.uncertain?(decl)

      report(site, OVERPUBLIC, "#{site.label} has no visible callers outside its owner; consider making it private")
    end

    def check_boundary(site)
      return unless site.rules[BOUNDARY] == "on"

      uses = site.outside.reject { |u| site.admits?(u) }
      return if uses.empty?

      edits = @fixes && !site.origin ? Fix.insert(site.decl, site.insertion) : []
      report(site, BOUNDARY, site.boundary_message(uses), edits:, uses:)
    end

    def check_qualify(site)
      naming = site.rules["naming"]
      site.qualify = naming_target?(site, naming)
      return unless site.qualify
      return if Namespace.qualifies?(site.decl.name, site.namespace, naming["vocabulary"])

      records = @records[site.file.config["baseline"]]
      recorded = records.any? { |pkg, _, _, name| pkg == File.dirname(site.file.path) && name == site.key }
      edits = if (@fixes == :preview || (@fixes == true && naming["fix"])) && !recorded
                Fix.rename(site, @index, @reserved)
              else
                []
              end
      report(site, QUALIFY, "#{site.label} does not include namespace #{site.namespace.inspect}", edits:)
    end

    def internal?(file)
      return true unless @gem

      path = File.join(file.root, file.path)
      file.config["internal"].any? { |dir| path.start_with?(File.join(dir, "")) }
    end

    def naming_target?(site, naming)
      return false if naming[QUALIFY] == "never" || !site.namespace.match?(/\A[a-z_]/)
      return false if naming[QUALIFY] == "ondemand" && !@multiple[site.file.test?][File.dirname(site.file.path)]
      return false unless site.decl.visibility == :private || naming["public"]

      owner = site.decl.owner.rpartition("::").last
      owner == "Object" || Namespace.normalize(owner) != site.namespace ||
        (naming["mixins"] && @index.mixin?(site.decl))
    end

    def report(site, rule, message, edits: [], uses: [], location: site.decl.location)
      file = site.file
      key = [File.dirname(file.path), rule, site.namespace, site.key]
      state = if suppressed?(site.ignores, rule)
                :ignored
              elsif @records[file.config["baseline"]].include?(key)
                :baselined
              else
                :reported
              end
      related = uses.map do |u|
        { path: u.file.path, line: u.line, column: u.column + 1, evidence: u.evidence,
          message: "used here, in namespace #{u.file.namespace.inspect}" }
      end
      findings << Finding.new(file.path, location.start_line, location.start_column + 1, rule, message,
                              related, key, state, edits, site)
    end

    def suppressed?(directives, rule, except: nil)
      matched = false
      directives.each do |d|
        next if d.equal?(except) || d.name != "ignore"
        next unless d.rules.include?(rule) || (d.rules.empty? && rule != OVERPUBLIC)

        matched = @used[d] = true
      end
      matched
    end

    def check_directives(file)
      groups = file.directives
      file.errors.each do |line, message|
        next if @shrink == :only
        target = file.bindings[line]
        issue(file, line, 1, DIRECTIVE, message, groups[nil] + groups[target])
      end
      groups.each_value do |directives|
        directives.each do |d|
          next unless d.scope

          check_names(file, d, groups)
          reaching = @dependents.fetch(d, []).select { |s| s.origin.equal?(d) }
          check_scope(file, d, reaching) unless @shrink == :only
        end
      end
      return if file.config.dig("rules", UNUSED) == "off"

      groups.values.flatten.sort_by { |d| d.rules.include?(UNUSED) || d.rules.empty? ? 1 : 0 }.each do |d|
        next unless d.name == "ignore" && !@used[d]
        if d.rules.include?(OVERPUBLIC)
          next unless @shrink && internal?(file)
        elsif @shrink == :only
          next
        end
        next if @dependents.fetch(d, []).any? { |s| @index.uncertain?(s.decl) }

        unused(file, d, "")
      end
    end

    def check_scope(file, directive, reaching)
      rules = file.config["rules"]
      mode = rules[UNUSED]
      redundant = reaching.all? do |site|
        site.scope == site.fallback && (mode == "strict" || site.scopes[1] || site.decl.visibility != :private)
      end
      if redundant && mode != "off"
        reason = reaching.empty? ? "it reaches no declaration" : "it already has #{directive.name} scope"
        edits = @fixes && mode == "strict" ? Fix.remove(file, directive) : []
        unused(file, directive, ": #{reason}", edits)
      elsif rules[SURPLUS] != "off" && !reaching.empty?
        check_surplus(directive, reaching, rules[SURPLUS])
      end
    end

    def check_surplus(directive, reaching, mode)
      wide = reaching.select do |s|
        s.default == Scope::PRIVATE && s.surplus? && !@index.uncertain?(s.decl)
      end
      return if wide.empty?

      if wide.size == reaching.size
        report(wide.first, SURPLUS, "surplus # declscope:#{directive.name}: narrower scope is sufficient",
               location: directive.location)
      elsif mode == "strict"
        wide.each do |site|
          edits = @fixes ? Fix.insert(site.decl, site.sufficient) : []
          report(site, SURPLUS, "surplus #{site.scope} scope on #{site.label}: #{site.sufficient} suffices", edits:)
        end
      end
    end

    def check_names(file, directive, groups)
      @identities ||= sources.map(&:identity).to_set
      missing = directive.scope.names.reject { |name| @identities.include?(Subject.identity(file, name)) }
      return if missing.empty?

      target = file.bindings[directive.location.start_line]
      issue(file, directive.location.start_line, directive.location.start_column + 1, DIRECTIVE,
            "namespace #{missing.first.inspect} in # declscope:#{directive.name} does not exist",
            groups[nil] + groups[target])
    end

    def unused(file, d, reason, edits = [])
      loc = d.location
      target = file.bindings[loc.start_line]
      chain = @dependents[d]&.first&.chain
      levels = chain ? chain.map(&:last).drop_while { |line| line != target } : [target, nil]
      ignores = levels.flat_map { |line| file.directives[line] }
      label = loc.slice.partition(" -- ").first.strip
      issue(file, loc.start_line, loc.start_column + 1, UNUSED, "unused #{label}#{reason}", ignores, d, edits)
    end

    def issue(file, line, column, rule, message, ignores, except = nil, edits = [])
      state = suppressed?(ignores, rule, except:) ? :ignored : :reported
      findings << Finding.new(file.path, line, column, rule, message, [], nil, state, edits)
    end
  end
end
