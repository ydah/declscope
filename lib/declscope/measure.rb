# frozen_string_literal: true

require "json"
require_relative "measure/callbacks"
require_relative "measure/markdown"

module Declscope
  class Measure
    # The outermost directory of tests that a file is in, where a configuration of its own can admit what helpers share.
    TESTS = %r{\A(?:(?!(?:app|lib)/)[^/]+/)*?(?:tests?|spec)(?=/)}

    def initialize(analysis, sources, packages: [])
      @files = sources.group_by(&:directory)
      @project = analysis.project
      @failed = packages & @project.failures.keys
      (packages - @failed).each { |dir| @files[dir] ||= [] }
      @sites = analysis.sites.group_by { |site| site.decl.file.path }
      @findings = analysis.findings.group_by(&:path)
    end

    def survey(format)
      packages = @files.map { |dir, files| package(dir, files) }
      rows = packages.map { |pkg| summary(pkg) }.sort_by do |row|
        weight = row.values_at(:boundary, :qualify).sum { |state| state[:reported] + state[:baselined] }
        [-weight, row[:package]]
      end
      totals = Rule::ALL.to_h do |rule|
        counts = packages.map { |pkg| pkg[:findings][rule] }
        total = %i[found reported ignored baselined].to_h { |key| [key, counts.sum { |count| count[key] }] }
        [rule, total.merge(asked: counts.any? { |count| count[:asked] }, keyable: keyable?(rule))]
      end
      report = { checks: checks, totals:, needs:, tests:, callbacks: callbacks, packages: rows }
      format == "json" ? JSON.pretty_generate(report) : survey_markdown(report)
    end

    def inspect_package(format)
      raise ArgumentError, "inspect requires one package" unless @files.size == 1

      report = package(*@files.first)
      format == "json" ? JSON.pretty_generate(report) : inspect_markdown(report)
    end

    private

    def boundary_findings
      @files.values.flatten.flat_map { |file| @findings.fetch(file.path, []) }
            .select { |finding| finding.rule == Rule::BOUNDARY && finding.state == :reported }
    end

    # How many crossings are of declarations in each directory of tests, most first.
    def tests
      boundary_findings.filter_map { |finding| finding.path[TESTS] }.tally
              .map { |directory, reported| { directory:, reported: } }.sort_by { |row| [-row[:reported], row[:directory]] }
    end

    # How many crossings a default that admits each relation would settle. files: some use has no relation.
    def needs
      kinds = boundary_findings.map do |finding|
        finding.subject.accesses.map do |use|
          next "descendants" if use.descendant
          next "ancestors" if use.ancestor

          use.from_test ? "test" : "files"
        end.uniq
      end
      kinds.map { |found| [%w[descendants ancestors test] & found, found.include?("files")] }.tally
           .map { |(relations, files), reported| { relations:, files:, reported: } }.sort_by { |row| [-row[:reported], row.to_s] }
    end

    def relative(file, path)
      path.delete_prefix(File.join(file.root, ""))
    end

    def chain(file)
      file.config_paths.map { |path| relative(file, path) }
    end

    def checks
      files = @files.values.filter_map(&:first)
      configs = files.group_by { |file| chain(file) }.map do |paths, group|
        rules = group.first.config["rules"]
        naming = rules["naming"]
        { chain: paths, packages: group.size,
          rules: { boundary: rules[Rule::BOUNDARY] == "on", qualify: naming[Rule::QUALIFY],
                   exported: naming["public"], fix: naming["fix"],
                   surplus: rules[Rule::SURPLUS], unused: rules[Rule::UNUSED] } }
      end
      baselines = files.filter_map { |file| file.config["baseline"] }.uniq.sort.map do |path|
        { path: relative(files.first, path), entries: Baseline.load(path).size }
      end
      { typeCheck: { packages: @files.size, failed: @failed }, configs:, baselines: }
    end

    def keyable?(rule)
      [Rule::BOUNDARY, Rule::QUALIFY, Rule::SURPLUS].include?(rule)
    end

    def counts(rules, namespaces, findings)
      naming = rules.dig("naming", Rule::QUALIFY)
      Rule::ALL.to_h do |rule|
        asked = if rule == Rule::QUALIFY
                  naming == "always" || (naming == "ondemand" && namespaces.size > 1)
                else
                  rules[rule] != "off"
                end
        states = findings.select { |f| f.rule == rule }.map(&:state)
        [rule, { asked:, keyable: keyable?(rule), found: states.size, ignored: states.count(:ignored),
                 baselined: states.count(:baselined), reported: states.count(:reported) }]
      end
    end

    def label(dir, file)
      owner = file.identity.first
      name = file.core? ? "(core)" : file.namespace
      owner == dir ? name : "#{owner}:#{name}"
    end

    def package(dir, files)
      if files.empty?
        config = @project.packages.fetch(dir)
        problems = @findings.select { |path, _| File.dirname(path) == dir }.values.flatten
        return { package: dir, config: config.paths.map { |path| relative(@project, path) }, allCore: false,
                 findings: counts(config.settings["rules"], [], problems), namespaces: [], crossings: [], edges: [], names: [] }
      end

      sites = files.flat_map { |file| @sites.fetch(file.path, []) }
      findings = files.flat_map { |file| @findings.fetch(file.path, []) }
      by_decl = findings.select(&:key).to_h { |f| [[f.path, f.rule, f.key.last], f] }
      by_namespace = sites.group_by { |site| site.decl.file.identity }
      namespaces = files.group_by(&:identity).map do |identity, members|
        targets = by_namespace.fetch(identity, [])
        { namespace: label(dir, members.first), core: members.first.core?,
          files: members.map { |file| File.basename(file.path) }.sort,
          declarations: targets.size, qualifyTargets: targets.count(&:qualify) }
      end.sort_by { |row| row[:namespace] }
      names = []
      edges = []
      sites.each do |site|
        file = site.decl.file
        name = label(dir, file)
        if (finding = by_decl[[file.path, Rule::QUALIFY, site.key]])
          names << { namespace: name, file: File.basename(file.path), declaration: site.key,
                     kind: site.decl.kind, exported: site.decl.visibility == :public,
                     state: finding.state == :ignored ? :exempt : finding.state, fixable: !finding.edits.empty? }
        end
        boundary = by_decl[[file.path, Rule::BOUNDARY, site.key]]
        site.outside.group_by { |use| use.file.identity }.each_value do |uses|
          edges << { from: label(dir, uses.first.file), to: name, declaration: site.key,
                     uses: uses.size, kind: site.decl.kind, state: edge_state(site, uses, boundary) }
        end
      end
      { package: dir, config: chain(files.first), allCore: files.all?(&:core?),
        findings: counts(files.first.config["rules"], namespaces, findings),
        namespaces:, crossings: crossings(edges, namespaces),
        edges: edges.sort_by { |edge| edge.values_at(:from, :to, :declaration) },
        names: names.sort_by { |row| row.values_at(:namespace, :declaration) } }
    end

    def edge_state(site, uses, finding)
      if !site.scope.everyone? && uses.any? { |use| !site.admits?(use) }
        return finding&.state || :unchecked
      end
      return :"declared(test)" if site.scope == Scope::SHARED_TEST

      site.origin ? :declared : :open
    end

    def crossings(edges, namespaces)
      sizes = namespaces.to_h { |ns| [ns[:namespace], ns[:declarations]] }
      pairs = edges.reject { |edge| edge[:state] == :open }.group_by { |edge| edge.values_at(:from, :to) }
      # Merging a pair clears a finding only when no third namespace reaches the declaration.
      violations = edges.select { |edge| %i[reported baselined].include?(edge[:state]) }
      clears = Hash.new(0)
      violations.group_by { |edge| edge.values_at(:to, :declaration) }.each_value do |group|
        clears[group.first.values_at(:from, :to).sort] += 1 if group.one?
      end
      pairs.map do |(from, to), group|
        states = group.map { |edge| edge[:state] }.tally
        { from:, to:, mutual: pairs.key?([to, from]), declared: states.fetch(:declared, 0),
          declaredTest: states.fetch(:"declared(test)", 0), baselined: states.fetch(:baselined, 0),
          reported: states.fetch(:reported, 0), ignored: states.fetch(:ignored, 0),
          unchecked: states.fetch(:unchecked, 0), reached: group.size, declarations: sizes.fetch(to),
          uses: group.sum { |edge| edge[:uses] }, clears: clears[[from, to].sort] }
      end.sort_by { |row| [-row[:reached], -row[:uses], row[:from], row[:to]] }
    end

    def qualify_rows(pkg)
      grouped = pkg[:names].group_by { |name| name[:namespace] }
      pkg[:namespaces].map do |ns|
        names = grouped.fetch(ns[:namespace], [])
        failed = names.count { |name| name[:state] != :exempt }
        { namespace: ns[:namespace], failing: failed, targets: ns[:qualifyTargets],
          exempt: names.size - failed, reported: names.count { |name| name[:state] == :reported },
          baselined: names.count { |name| name[:state] == :baselined } }
      end
    end

    def summary(pkg)
      boundary = pkg[:findings][Rule::BOUNDARY].slice(:asked, :reported, :baselined)
      qualify = pkg[:findings][Rule::QUALIFY].slice(:asked, :reported, :baselined)
      boundary[:declared] = pkg[:edges].select { |e| e[:state] == :declared }
                                      .uniq { |e| e.values_at(:to, :declaration) }.size
      qualify[:exempt] = pkg[:names].count { |name| name[:state] == :exempt }
      worst = qualify_rows(pkg).select { |r| r[:failing].positive? }
                               .max_by { |r| [r[:failing], -r[:targets]] }
      qualify[:worst] = worst.slice(:namespace, :failing, :targets) if worst
      core = pkg[:namespaces].sum { |ns| ns[:core] ? ns[:files].size : 0 }
      { package: pkg[:package], namespaces: pkg[:namespaces].size, coreFiles: core, allCore: pkg[:allCore],
        boundary:, qualify:, largest: pkg[:crossings].first&.slice(:from, :to, :reached, :uses) }.compact
    end
  end
end
