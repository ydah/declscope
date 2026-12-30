# frozen_string_literal: true

require_relative "analysis/subject"
require_relative "evidence"
require_relative "baseline"
require_relative "fix"
require_relative "unreferenced"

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
    # revision: changes whenever update moves the analysis.
    attr_reader :sources, :project, :index, :evidence, :revision, :unreferenced

    # shrink: also check overpublic, or check only that if it is :only. dead: check only unreferenced.
    # evidence: runtime evidence. By default it is loaded from the project.
    def initialize(project, sources: project.sources, baseline: true, fixes: true, shrink: false, dead: false,
                   evidence: Evidence.load(project.root))
      @baseline, @fixes, @shrink, @dead = baseline, fixes, shrink, dead
      analyze(project, sources, evidence)
    end

    # Move to a later state of the project, checking again only what the difference reaches.
    # The outcome equals that of a new analysis. Findings handed out before stay as they were.
    def update(project, sources: project.sources, evidence: Evidence.load(project.root))
      return analyze(project, sources, evidence) if @broken || evidence || @evidence

      if @index.current?(sources, project.excluded) && gems(project) == @gems && @records.all? { |path, records| records_in(path).equal?(records) }
        # Callers may have changed the findings they got.
        @findings = @diagnostics = nil
        @project, @sources = project, sources
        return self
      end

      @broken = true
      dirty = @index.update(sources, project.excluded)
      stale = refresh(project, sources)
      if dirty == :all
        @checked.clear
        @sites.clear
      else
        (dirty | stale).each do |path|
          @checked.delete(path)
          @sites.delete(path)
        end
      end
      @broken = false
      self
    end

    def source(path) = @index.file(path)
    def sites = sources.flat_map { |file| sites_in(file.path) }

    # The findings of dead, which a check does not have, about these declarations. By default these are
    # all that are unused, or none without a locked gem, as any gem may use them.
    def dead(sites = Packs.lockfile(project.root).empty? ? [] : Unreferenced.new(self).sites)
      @found, @used = [], {}.compare_by_identity
      sites.each { |site| report_unreferenced(site) }
      ordered(@found.select { |finding| finding.state == :reported })
    end

    # Subjects for the declarations in one file.
    def sites_in(path)
      @sites[path] ||= begin
        sites = @index.declarations_in(path).map { |decl| Subject.new(decl, @index.uses(decl), @index) }
        sites.group_by { |site| site.anchor.start_line }.each_value do |line|
          line.each { |site| site.line = line } if line.size > 1
        end
        sites
      end
    end

    def site_of(decl) = sites_in(decl.file.path).find { |site| site.decl.equal?(decl) }

    def findings
      @findings ||= begin
        found = sources.flat_map { |file| @checked[file.path] ||= check_file(file) }.map(&:dup)
        project.errors.each do |path, line, message|
          found << Finding.new(path, line, 1, FILTER, message, [], nil, :reported, [])
        end
        project.errors.empty? ? found : ordered(found)
      end
    end

    # Files that shrink leaves out because a gem has them and the configuration names nothing internal.
    def published = @gems.empty? ? [] : sources.select { |file| file.config["internal"].empty? && !internal?(file) }

    def diagnostics
      @diagnostics ||= findings.select { |d| d.state == :reported }
    end

    # Validate exactly the edits selected by the caller, including interactions across rules.
    def verify(selected = diagnostics)
      5.times do
        changes = Fix.changes(selected)
        return if changes.empty?

        found = unexpected(applied(changes).diagnostics, selected, changes)
        return if found.empty?

        # Give up the edits in the files that new findings name, and check the rest again. A class of the
        # same name in another script may be what an edit there uncovers.
        paths = found.flat_map { |d| [d.path, *d.related.map { |use| use[:path] }] }.to_set
        labels = found.filter_map { |d| d.subject&.label }.to_set
        edited = selected.select { |d| d.edits.any? }
        suspects = edited.select { |d| d.edits.any? { |edit| paths.include?(edit.file.path) } }
        suspects = edited.select { |d| labels.include?(d.subject&.label) } if suspects.empty?
        (suspects.empty? ? edited : suspects).each { |d| d.edits = [] }
      end
      selected.each { |d| d.edits = [] }
    rescue Error
      selected.each { |d| d.edits = [] }
    end

    # The analysis after changes, a hash of new contents by source. It is kept, so that checking
    # the fixes again after an edit is as cheap as the edit.
    def applied(changes)
      @fixed = (@fixed || {}).select { |file, _| changes.key?(file) }
      updated = sources.map do |file|
        next file unless (text = changes[file])

        identity, content, copy = @fixed[file]
        next copy if identity == file.identity && content == text

        copy = file.with_content(text)
        @fixed[file] = [file.identity, text, copy]
        copy
      end
      if @evidence
        evidence = Evidence.new(@evidence.snapshot, @evidence.trace)
        Analysis.new(project, sources: updated, fixes: false, evidence:)
      elsif @after
        @after.update(project, sources: updated, evidence: nil)
      else
        @after = dup.detach.update(project, sources: updated, evidence: nil)
      end
    end

    # Edits that take out the unused methods and variables among the findings, apart from those that something may still need.
    # Returns why these stay, by finding.
    def remove(selected)
      require_relative "removal"
      Removal.new(self).propose(selected)
    end

    # The tokens that can name each kind. Keywords have their own.
    NAMES = { method: %i[IDENTIFIER METHOD_NAME], ivar: [:INSTANCE_VARIABLE], cvar: [:CLASS_VARIABLE], constant: [:CONSTANT] }.freeze
    private_constant :NAMES
    # Other code may refer to a declaration to rename.
    Doubt = Class.new(ArgumentError)

    # Edits that give a private declaration another name everywhere. Raises ArgumentError when they
    # could miss a reference or change what other code refers to. force: even if it could miss one.
    def rename(site, name, force: false)
      decl = site.decl
      refuse = ->(reason) { raise ArgumentError, "cannot rename #{site.label} to #{name}: #{reason}" }
      refuse.call("it is #{decl.visibility}, so any code may use it") unless decl.visibility == :private
      token, *rest = Prism.lex(name).value.map { |item, _| item.type }
      refuse.call("that is not a name for this kind of declaration") unless rest == [:EOF] && NAMES.fetch(decl.kind).include?(token)
      refuse.call("tests used it where syntax shows no use") unless site.uses.all?(&:static?)
      doubt = ->(reason) { raise Doubt, "cannot rename #{site.label} to #{name}: #{reason}" }
      reason = @index.rename_doubt(decl) unless force
      doubt.call(reason) if reason
      reason = @index.rename_obstacle(decl, name)
      refuse.call(reason) if reason
      doubt.call("nothing here refers to it, so what does may be out of sight") if !force && @index.unseen?(decl)

      edits = Fix.replace(site, @index, name) or refuse.call("it is written in another form somewhere")
      before = census(@index) { |other| other.equal?(decl) ? name : other.name }
      refuse.call("other code would refer to something else") unless before == census(applied(Fix.merge(edits)).index, &:name)
      edits
    end

    # What a rename cannot check: code outside the project that shares an instance with the declaration.
    def rename_caution(site, name)
      decl = site.decl
      outside = foreign(@index.unknown_ancestors(decl).compact.sort, [decl.name, name])
      outside << "what includes #{decl.owner}" if @index.unknown_host?(decl)
      outside.concat(extensions(decl))
      "#{outside.join(', ')} may also define or use #{decl.name} or #{name}" if outside.any?
    end

    # The analysis of an earlier state, for a comparison of the findings.
    def before(project) = dup.detach.update(project)

    protected

    def detach
      @index = @index.dup
      @checked = @checked.dup
      @sites = {}
      @fixes = @fixed = @after = false
      self
    end

    private

    # The ancestors outside the project whose code has one of the names, with the place, or is not installed.
    def foreign(ancestors, names)
      written = names.map(&:b)
      variables = Regexp.union(written.grep(/\A@/).map { |name| name.delete_prefix("@") })
      word = /(?<![\w@$])#{Regexp.union(written)}(?![\w?!])|attr_(?:reader|writer|accessor)\b(?:[^\n]*,[ \t]*\n)*[^\n]*\b#{variables}\b/n
      places, read = {}, Set.new
      outermost = ancestors.to_h { |path| [path, path[/[^:]+/].b] }
      unless ancestors.empty?
        Packs.installed(Packs.gems(@project.root).values.compact).each do |path|
          next if path.match?(Packs::CARRIERS)

          text = File.binread(path)
          defined = outermost.values.uniq.select { |mod| text.include?(mod) && text.match?(/^[ \t]*(?:class|module)[ \t]+(?:::)?#{mod}\b/n) }
          read.merge(defined)
          offset = text.index(word) if defined.any? { |mod| !places.key?(mod) }
          defined.each { |mod| places[mod] ||= "#{path}:#{text[0, offset].count("\n") + 1}" } if offset
        end
      end
      outermost.filter_map do |path, mod|
        next "#{path} (#{places[mod]})" if places[mod]

        core = Object.const_get(path) if Object.const_defined?(path) && Object.const_source_location(path) == []
        path unless core ? names.none? { |name| core.method_defined?(name) || core.private_method_defined?(name) } : read.include?(mod)
      end
    end

    # The gems with a file that has both the name and the outermost module of the declaration.
    def extensions(decl)
      mod, name = /\b#{decl.owner[/[^:]+/].b}\b/n, /(?<![\w@$])#{Regexp.escape(decl.name.b)}(?!\w)/n
      found = Packs.neighbors(@project.root).select do |_, dir|
        Dir[File.join(dir, "{lib,app}/**/*.rb")].any? { |path| File.binread(path).then { |text| text.match?(name) && text.match?(mod) } }
      end
      found.keys.sort.map { |gem| "the gem #{gem}" }
    end

    # The number of uses of each declaration, by its name as the block gives it.
    def census(index)
      index.declarations.to_h { |decl| [[decl.kind, decl.owner, decl.level, yield(decl)], index.uses(decl).size] }
    end

    # Findings after the edits that were not there before and left alone.
    def unexpected(after, selected, changes)
      edited = selected.select { |d| d.edits.any? }.to_set.compare_by_identity
      allowed = diagnostics.reject { |d| edited.include?(d) }.map(&:signature).tally
      if @evidence
        fixed = edited.to_set(&:signature)
        outdated = without_evidence_on(changes.keys.map(&:path)).diagnostics.map(&:signature)
        allowed.merge!(outdated.reject { |signature| fixed.include?(signature) }.tally) { |_, *counts| counts.max }
      end
      after.reject { |d| (allowed[d.signature] = allowed.fetch(d.signature, 0) - 1) >= 0 }
    end

    # Any edit outdates the records about its file, and what they hid is not the edit's doing.
    def without_evidence_on(paths)
      evidence = Evidence.new(@evidence.snapshot, @evidence.trace).bind(sources, stale: paths)
      Analysis.new(project, sources:, fixes: false, evidence:)
    end

    def analyze(project, sources, evidence)
      @broken = true
      @evidence = evidence&.bind(sources)
      @index = Index.new(sources, excluded: project.excluded, evidence: @evidence)
      @checked, @sites = {}, {}
      refresh(project, sources)
      @broken = false
      self
    end

    # The directories of gems, whose public methods other code may call.
    def gems(project)
      return [] unless @shrink

      project.paths.filter_map { |path| File.join(File.expand_path(File.dirname(path), project.root), "") if path.end_with?(".gemspec") }.sort
    end

    def records_in(path) = @baseline ? Baseline.records(path) : Baseline::NONE

    # Take over what checks read besides the index. Returns the paths whose checks read a changed part.
    def refresh(project, sources)
      @revision = @revision.to_i + 1
      @findings = @diagnostics = nil
      alike = alike?(sources)
      left_out = @project&.excluded&.keys
      @project, @sources, @outside = project, sources, nil
      @unreferenced = nil
      # These checks read more than the parts that the index reports as changed. A new name must differ from all others.
      @checked.clear if @shrink || @dead || [true, :preview].include?(@fixes)
      @reserved = Set.new
      @gems = gems(project)
      identities, multiple, records = @identities, @multiple, @records
      unless alike
        @identities = sources.to_set(&:identity)
        nonempty = sources.reject(&:empty?)
        @multiple = { true => several(nonempty), false => several(nonempty.reject(&:test?)) }
      end
      @records = sources.map { |file| file.config["baseline"] }.uniq.to_h { |path| [path, records_in(path)] }
      renamed = identities != @identities || left_out != project.excluded.keys
      stale = sources.select do |file|
        path = file.config["baseline"]
        dir = file.directory
        (renamed && file.directives.any? { |_, group| group.any? { |d| d.scope&.names&.any? } }) ||
          multiple&.dig(file.test?)&.include?(dir) != @multiple[file.test?].include?(dir) || !records[path].equal?(@records[path])
      end
      stale.to_set(&:path)
    end

    # Whether the sources have the namespaces they had. A file that stays may take that of another,
    # but only when the other one changes.
    def alike?(sources)
      return false unless @identities && sources.size == @sources.size

      sources.each_with_index.all? do |file, i|
        old = @sources[i]
        old.equal?(file) || [old.path, old.identity, old.test?, old.empty?] == [file.path, file.identity, file.test?, file.empty?]
      end
    end

    # The directories whose files have more than one namespace.
    def several(files)
      first = {}
      files.each_with_object(Set.new) do |file, found|
        dir = file.directory
        found << dir unless (first[dir] ||= file.identity) == file.identity
      end
    end

    def ordered(findings)
      findings.sort_by.with_index { |d, i| [d.path, d.line, d.column, d.rule, i] }
    end

    # Directives act within their file, so a file's findings depend only on its own checks.
    def check_file(file)
      @used = {}.compare_by_identity
      @dependents = {}.compare_by_identity
      @found = []
      sites_in(file.path).each { |site| check(site) }
      check_directives(file)
      ordered(@found)
    end

    def check(site)
      site.directives.each { |d| (@dependents[d] ||= []) << site }
      return check_unreferenced(site) if @dead

      check_overpublic(site) if @shrink
      return if @shrink == :only

      check_boundary(site)
      check_qualify(site)
    end

    # Ruby and its standard library call these on an object that code hands to them, but not if they are private.
    PROTOCOL = %w[== === =~ <=> eql? to_h to_json to_sym deconstruct deconstruct_keys encode_with full_message succ write].freeze

    # How calls without an object are written. A private method answers them.
    PLAIN = [nil, :block].freeze

    def check_overpublic(site)
      decl = site.decl
      return unless decl.kind == :method && decl.visibility == :public
      return unless site.uses.all? { |use| PLAIN.include?(use.via) && use.owner == decl.owner }
      # Without any caller in sight, a framework is the likely one.
      return if @index.uncertain?(decl) || site.idle? || !internal?(site.file)
      return if @index.implicit?(decl) || PROTOCOL.include?(decl.name)
      # A library that has the overridden method may call it too.
      return if @index.overrides_unseen?(decl)
      # So may the module that has it, with public_send.
      return if nested?(decl) || @index.inherited_uses(decl).any? { |use| !PLAIN.include?(use.via) }

      report(site, OVERPUBLIC, "#{site.label} has no visible callers outside its owner; consider making it private#{hint(decl)}")
    end

    # What to mind when making it private. The keyword private has no effect on def self.name.
    def hint(decl)
      return " but not #{decl.name}=" if writer_outside?(decl)

      " with private_class_method" if decl.level == :singleton && decl.file.content.byteslice(decl.location.start_offset - 1) == "."
    end

    # Whether another method defines it when it runs, where there is no private to write.
    def nested?(decl)
      sites_in(decl.file.path).any? do |site|
        outer = site.decl.start
        site.decl.kind == :method && outer.start_offset < decl.start.start_offset && outer.end_offset >= decl.start.end_offset
      end
    end

    # Whether attr_accessor declares the method along with a writer that code outside may call.
    def writer_outside?(decl)
      writer = sites_in(decl.file.path).find do |site|
        site.decl.name == "#{decl.name}=" && site.decl.start == decl.start && site.decl.owner == decl.owner && site.decl.level == decl.level
      end
      writer && (writer.idle? || @index.uncertain?(writer.decl) || writer.uses.any? { |use| use.owner != decl.owner })
    end

    def check_unreferenced(site)
      @unreferenced ||= Unreferenced.new(self)
      report_unreferenced(site) if @unreferenced.include?(site)
    end

    def report_unreferenced(site)
      verb = %i[ivar cvar].include?(site.decl.kind) ? "reads" : "refers to"
      report(site, UNREFERENCED, "#{site.idle? ? "nothing" : "only unused code"} #{verb} private #{site.label}")
    end

    def check_boundary(site)
      return unless site.rules[BOUNDARY] == "on"

      uses = site.crossing
      return if uses.empty?

      edits = @fixes && !site.origin ? Fix.insert(site, site.insertion) : []
      report(site, BOUNDARY, site.boundary_message(uses), edits:, uses:)
    end

    def check_qualify(site)
      naming = site.rules["naming"]
      site.qualify = naming_target?(site, naming)
      return unless site.qualify
      return if Namespace.qualifies?(site.decl.name, site.namespace, naming["vocabulary"])

      records = @records[site.file.config["baseline"]]
      recorded = records.any? { |pkg, _, _, name| pkg == site.file.directory && name == site.key }
      edits = if (@fixes == :preview || (@fixes == true && naming["fix"])) && !recorded
                Fix.rename(site, @index, @reserved)
              else
                []
              end
      report(site, QUALIFY, "#{site.label} does not include namespace #{site.namespace.inspect}", edits:)
    end

    def advice_only? = @shrink == :only || @dead

    def internal?(file)
      path = File.join(file.root, file.path)
      return true if @gems.none? { |dir| path.start_with?(dir) }

      file.config["internal"].any? { |dir| path.start_with?(File.join(dir, "")) }
    end

    def naming_target?(site, naming)
      return false if naming[QUALIFY] == "never" || !site.namespace.match?(/\A[a-z_]/)
      return false if naming[QUALIFY] == "ondemand" && !@multiple[site.file.test?].include?(site.file.directory)
      return false unless site.decl.visibility == :private || naming["public"]
      return false if @index.implicit?(site.decl)

      owner = site.decl.owner.rpartition("::").last
      owner == "Object" || Namespace.normalize(owner) != site.namespace ||
        (naming["mixins"] && @index.mixin?(site.decl))
    end

    def report(site, rule, message, edits: [], uses: [], location: site.decl.location)
      file = site.file
      key = [file.directory, rule, site.namespace, site.key]
      state = if suppressed?(site.ignores, rule)
                :ignored
              elsif @records[file.config["baseline"]].include?(key)
                :baselined
              else
                :reported
              end
      related = uses.map do |u|
        { path: u.file.path, line: u.line, column: u.column + 1, evidence: u.evidence,
          message: "used here, in namespace #{site.namespace_of(u).inspect}" }
      end
      @found << Finding.new(file.path, location.start_line, location.start_column + 1, rule, message,
                              related, key, state, edits, site)
    end

    def suppressed?(directives, rule, except: nil)
      matched = false
      directives.each do |d|
        next if d.equal?(except) || d.name != "ignore"
        next unless d.rules.include?(rule) || (d.rules.empty? && !ADVICE.include?(rule))

        matched = @used[d] = true
      end
      matched
    end

    def check_directives(file)
      groups = file.directives
      file.errors.each do |line, message|
        next if advice_only?

        target = file.bindings[line]
        issue(file, line, 1, DIRECTIVE, message, groups[nil] + groups[target])
      end
      groups.each_value do |directives|
        directives.each do |d|
          next unless d.scope

          check_names(file, d, groups)
          reaching = @dependents.fetch(d, []).select { |s| s.origin.equal?(d) }
          check_scope(file, d, reaching) unless advice_only?
        end
      end
      return if file.config.dig("rules", UNUSED) == "off"

      groups.values.flatten.sort_by { |d| d.rules.include?(UNUSED) || d.rules.empty? ? 1 : 0 }.each do |d|
        next unless d.name == "ignore" && !@used[d]
        if d.rules.include?(UNREFERENCED)
          next unless @dead
        elsif d.rules.include?(OVERPUBLIC)
          next unless @shrink && internal?(file)
        elsif advice_only?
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
          edits = @fixes ? Fix.insert(site, site.sufficient) : []
          report(site, SURPLUS, "surplus #{site.scope} scope on #{site.label}: #{site.sufficient} suffices", edits:)
        end
      end
    end

    def check_names(file, directive, groups)
      missing = directive.scope.names.reject { |name| namespace?(Subject.identity(file, name)) }
      return if missing.empty?

      target = file.bindings[directive.location.start_line]
      issue(file, directive.location.start_line, directive.location.start_column + 1, DIRECTIVE,
            "namespace #{missing.first.inspect} in # declscope:#{directive.name} does not exist#{suggestion(file, missing.first)}",
            groups[nil] + groups[target])
    end

    # A namespace of that name in one other directory, or a principal or namespace with a similar name.
    def suggestion(file, name)
      directory, base = Subject.identity(file, name)
      others = @identities.select { |_, namespace| namespace == base }
      path = Subject.principal(file, others.first) if others.one?
      return ". Did you mean #{path}?" if path

      similar = @identities.filter_map { |dir, namespace| "#{name[%r{.*/}]}#{namespace}" if dir == directory && !namespace.empty? }
      Declscope.suggest(name, Scope::RELATIONS.map(&:to_s) + similar)
    end

    # Files that are left out, such as those with a syntax error, have the namespaces that their paths give.
    def namespace?(identity)
      @outside ||= @project.excluded.keys.select(&:valid_encoding?).flat_map do |path|
        [true, false].map { |test| [File.dirname(path), Namespace.from_path(path, test)] }
      end.to_set
      @identities.include?(identity) || @outside.include?(identity)
    end

    def unused(file, d, reason, edits = [])
      loc = d.location
      target = file.bindings[loc.start_line]
      chain = @dependents[d]&.first&.chain
      levels = chain ? chain.map(&:last).drop_while { |line| line != target } : [target, nil]
      ignores = levels.flat_map { |line| file.directives[line] }
      label = loc.slice(file.content).partition(" -- ").first.strip
      issue(file, loc.start_line, loc.start_column + 1, UNUSED, "unused #{label}#{reason}", ignores, d, edits)
    end

    def issue(file, line, column, rule, message, ignores, except = nil, edits = [])
      state = suppressed?(ignores, rule, except:) ? :ignored : :reported
      @found << Finding.new(file.path, line, column, rule, message, [], nil, state, edits)
    end
  end
end
