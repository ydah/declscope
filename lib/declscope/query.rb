# frozen_string_literal: true

require "set"

module Declscope
  # Questions about one analysis, shared by the CLI, the language server and the MCP server.
  class Query
    attr_reader :analysis

    def initialize(analysis)
      @analysis = analysis
      @index = analysis.index
      @uses = {}
    end

    def declaration_at(path, line, column = nil)
      candidates = sites_in(path).select { |site| site.decl.line == line }
      return candidates.first unless column

      candidates.find { |site| covers?(site.decl, column) } || candidates.first
    end

    # Each [use, subject] pair whose use sits at the location.
    def uses_at(path, line, column = nil)
      pairs = uses_in(path).fetch(line, [])
      return pairs unless column

      exact = pairs.select { |use, _| covers?(use, column) }
      exact.empty? ? pairs : exact
    end

    # The subject of the declaration or use under the column, else of any on the line.
    def subject_at(path, line, column = nil)
      if column
        decl = sites_in(path).find { |site| site.decl.line == line && covers?(site.decl, column) }
        use = uses_in(path).fetch(line, []).find { |u, _| covers?(u, column) }
        return decl || use.last if decl || use
      end
      declaration_at(path, line) || uses_at(path, line).first&.last
    end

    # The declaration that findings call name, such as User#token.
    def named(name)
      sites = analysis.sites
      found = sites.find { |site| site.key == name }
      return found if found

      owner, last = name[/\A[\w:]*\w/], name[/@{0,2}[^:.#@]+\z/]
      other = sites.find { |site| site.decl.name == last }
      own = sites.select { |site| site.decl.owner == owner }.to_h { |site| [site.decl.name, site.key] }
      hint = other ? ". Did you mean #{other.key}?" : Declscope.suggest(last.to_s, own.keys) { |close| own[close] }
      raise ArgumentError, "no declaration #{name}#{hint.empty? ? ': give PATH:LINE[:COLUMN] or a name such as User#token' : hint}"
    end

    # The subjects of every declaration and use written at the location.
    def subjects_at(path, line, column = nil)
      decls = sites_in(path).select { |site| site.decl.line == line && (column.nil? || covers?(site.decl, column)) }
      uses = uses_in(path).fetch(line, []).select { |use, _| column.nil? || covers?(use, column) }
      (decls + uses.map(&:last)).uniq(&:decl)
    end

    def sites_in(path) = source(path) ? analysis.sites_in(path) : []
    def source(path) = analysis.source(path)

    # Uses in path that reach a declaration of another namespace.
    def borrowed(path)
      uses_in(path).values.flatten(1).reject { |use, site| site.home?(use) }
    end

    def explain_use(use, site)
      access = site.access(use)
      chain = @index.chain(use.owner, use.level)
      found = chain.include?([site.decl.owner, site.decl.level])
      through = if found || use.via == :super
                  []
                else
                  @index.children(use.owner, use.level).map(&:first)
                        .select { |child| @index.chain(child, use.level).any? { |owner, _| owner == site.decl.owner } }.sort
                end
      { location: location(use), name: use.name, kind: use.kind, owner: use.owner, level: use.level,
        ancestors: chain.map(&:first), through:, declaration: declaration(site),
        evidence: evidence(use), namespace: namespace(use.file), admitted: site.admits?(use),
        relation: relation(access), needs: site.needed.to_s, resolve: resolution(site, use),
        hidden_in: (site.decl.hider if access.same_namespace && use.file.identity != site.file.identity),
        defined_in: (use.file.path if use.file.identity != site.file.identity && site.defined_at?(use)) }
    end

    def scope_of(site)
      declaration(site).merge(
        origin: site.origin && "# declscope:#{site.origin.name}",
        needs: site.needed.to_s,
        uses: site.uses.map do |use|
          { location: location(use), namespace: namespace(use.file), evidence: evidence(use),
            admitted: site.admits?(use), relation: relation(site.access(use)) }
        end
      )
    end

    # Would a use from path be admitted? If not, which scope would admit it as well.
    def can_use(site, path)
      file = source(path)
      raise ArgumentError, "#{path} is not a source of this project" unless file

      owners = sites_in(path).map { |s| s.decl.owner } | file.facts.modules.map(&:first)
      owners = ["Object"] if owners.empty?
      use = owners.map do |owner|
        UseSite.new(site.decl.kind, owner, site.decl.name, site.decl.level, file, site.decl.location, nil, STATIC)
      end.max_by { |u| [site.admits?(u) ? 1 : 0, %w[ancestors descendants].index(relation(site.access(u))) || -1] }
      access = site.access(use)
      allowed = site.scope.admits?(access)
      needs = allowed ? site.scope : Scope.narrowest(site.line_accesses + site.nameable([access]),
                                                              max_names: site.max_names, classic: site.classic?)
      { declaration: site.key, scope: site.scope.to_s, allowed:, relation: relation(access),
        directive: allowed ? nil : "# declscope:#{needs}" }
    end

    def contract(path)
      file = source(path)
      raise ArgumentError, "#{path} is not a source of this project" unless file

      kept = ->(site) { site.decl.visibility == :private || site.origin }
      own = sites_in(path).select(&kept).map do |site|
        users = site.outside.map { |use| site.namespace_of(use) }.uniq.sort
        { declaration: site.key, scope: site.scope.to_s, usedBy: users,
          crossing: site.crossing.any? }
      end
      used = borrowed(path).group_by { |_, site| site }.select { |site, _| kept.call(site) }.map do |site, pairs|
        { declaration: site.key, path: site.file.path, scope: site.scope.to_s,
          crossing: pairs.any? { |use, _| !site.admits?(use) } }
      end
      { path:, namespace: namespace(file), declarations: own, uses: used.sort_by { |row| row[:declaration] } }
    end

    def contract_text(data)
      out = +"#{data[:path]} (namespace #{data[:namespace]})\nprivate declarations in this file\n"
      width = (data[:declarations] + data[:uses]).map { |row| row[:declaration].size }.max.to_i
      data[:declarations].each do |row|
        users = row[:usedBy].empty? ? "" : ", used from #{row[:usedBy].join(', ')}"
        out << "  #{row[:declaration].ljust(width)}  #{row[:scope]}#{users}#{row[:crossing] ? ', crossing' : ''}\n"
      end
      out << "  (none)\n" if data[:declarations].empty?
      out << "private declarations of other files used here\n"
      data[:uses].each do |row|
        out << "  #{row[:declaration].ljust(width)}  #{row[:path]}, #{row[:scope]}#{row[:crossing] ? ', crossing' : ''}\n"
      end
      out << "  (none)\n" if data[:uses].empty?
      out
    end

    def explain_text(data)
      out = +"#{data[:location]}: #{data[:kind]} #{data[:name]}\n"
      out << "  owner: #{data[:owner]} (#{data[:level]})\n"
      out << "  1. ancestors of #{data[:owner]}: #{data[:ancestors].join(', ')}\n"
      if data[:through].empty?
        out << "  2. found on that chain\n"
      else
        out << "  2. not on that chain; found through #{data[:through].join(', ')}\n"
      end
      decl = data[:declaration]
      out << "  declaration: #{decl[:declaration]} (#{decl[:location]}, #{decl[:visibility]})\n"
      out << "  evidence: #{data[:evidence].join(', ')}\n"
      by = if data[:defined_in] then "the definition in #{data[:defined_in]}"
           else data[:hidden_in] ? "the private_constant in #{data[:hidden_in]}" : decl[:scope]
           end
      verdict = data[:admitted] ? "admitted by #{by}" : "#{decl[:scope]} does not admit namespace #{data[:namespace].inspect}"
      out << "  verdict: #{verdict}\n"
      out << "  relation: #{data[:relation] || 'neither descendants nor ancestors'}\n"
      out << "  resolve: #{data[:resolve]}\n" unless data[:admitted]
      out
    end

    def scope_text(data)
      out = +"#{data[:location]}: #{data[:declaration]}\n  scope: #{data[:scope]}"
      out << " (#{data[:origin] || 'default'})\n  needs: #{data[:needs]}\n"
      # One line for each file and verdict, those not admitted first.
      place = ->(use) { use[:location].match(/\A(.*):(\d+):\d+\z/m).captures }
      groups = data[:uses].group_by { |use| [place[use].first, *use.values_at(:namespace, :relation, :admitted)] }
      groups.partition { |key, _| !key.last }.flatten(1).each do |(_, namespace, relation, admitted), uses|
        first = uses.first
        lines = uses.map { |use| place[use].last }.uniq - [place[first].last]
        also = ", also at line#{"s" if lines.size > 1} #{lines.join(", ")}" unless lines.empty?
        verdict = admitted ? "admitted" : "not admitted"
        out << "  #{first[:location]}: namespace #{namespace.inspect}, #{relation || 'no relation'}, #{verdict}#{also}\n"
      end
      out
    end

    def evidence(use) = use.evidence

    # A Mermaid flowchart of the files around a module and the private uses crossing between them.
    def map(name)
      raise ArgumentError, "unknown module #{name}" unless @index.module?(name)

      modules = @index.chain(name, :instance).map(&:first).to_set << name
      @index.modules.each { |owner| modules << owner if @index.descends?(owner, name) }
      files = analysis.sites.select { |site| modules.include?(site.decl.owner) || modules.include?(site.key) }
                      .map(&:file).uniq.sort_by(&:path)
      paths = files.to_set(&:path)
      edges = analysis.sites.select { |site| paths.include?(site.file.path) && site.scope != Scope::SHARED }
                      .flat_map do |site|
        site.outside.select { |use| paths.include?(use.file.path) }.map do |use|
          principal = Scope.explain(site.access(use)).first
          [use.file.path, site.file.path, principal == Scope::EVERYONE ? "shared" : principal.to_s, site.decl.name.to_s]
        end
      end.uniq.sort.group_by { |edge| edge.first(3) }
      # Files without an arrow say nothing beside those that have one.
      linked = edges.keys.flat_map { |from, to, _| [from, to] }.to_set
      files = files.select { |file| linked.include?(file.path) } if linked.any?
      ids = files.each_with_index.to_h { |file, i| [file.path, "f#{i}"] }
      # Mermaid writes a character that means something in a label as the number of it.
      label = ->(text) { "\"#{text.gsub(/["`#]/) { |char| "##{char.ord};" }}\"" }
      lines = ["flowchart LR"]
      files.each { |file| lines << "  #{ids[file.path]}[#{label.call(file.path)}]" }
      edges.each { |(from, to, principal), uses| lines << "  #{ids[from]} -- #{label.call("#{uses.map(&:last).join(', ')}: #{principal}")} --> #{ids[to]}" }
      lines.join("\n")
    end

    private

    # [use, subject] pairs of one file, by line.
    def uses_in(path)
      @uses[path] ||= if source(path)
                        @index.targets(path).map { |decl| analysis.site_of(decl) }
                              .sort_by { |site| [site.file.path, site.decl.location.start_offset] }
                              .flat_map { |site| site.uses.select { |use| use.file.path == path }.map { |use| [use, site] } }
                              .group_by { |use, _| use.line }
                      else
                        {}
                      end
    end

    def covers?(site, column)
      (0..site.location.length).cover?(column - 1 - site.location.start_column)
    end

    def location(site) = "#{site.file.path}:#{site.line}:#{site.column + 1}"
    def namespace(file) = file.core? ? "(core)" : file.namespace

    def declaration(site)
      { declaration: site.label, location: location(site.decl), visibility: site.decl.visibility,
        namespace: site.namespace, scope: site.scope.to_s }
    end

    def relation(access)
      return "test" if access.from_test
      return "descendants" if access.descendant
      return "ancestors" if access.ancestor

      nil
    end

    def resolution(site, use)
      target = site.needed
      if site.origin
        "replace # declscope:#{site.origin.name} with # declscope:#{target}"
      else
        "add # declscope:#{target} to the #{site.anchor.equal?(site.decl.start) ? 'declaration' : 'private_constant'}, or move #{site.decl.name} to #{use.file.path}"
      end
    end
  end
end
