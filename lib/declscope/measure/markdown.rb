# frozen_string_literal: true

# declscope:namespace ../measure

module Declscope
  class Measure
    # More arrows than this cannot be told apart. The crossings come largest first.
    DRAWN = 30
    private_constant :DRAWN

    private

    def table(headers, rows)
      cells = [headers, *rows].map do |row|
        row.map { |c| c.to_s.gsub("|") { "\\|" }.tr("\r\n", " ") }
      end
      widths = cells.transpose.map { |col| col.map(&:size).max }
      cells.insert(1, widths.map { |width| "-" * width })
      cells.map { |row| "| #{row.zip(widths).map { |cell, w| cell.ljust(w) }.join(' | ')} |" }.join("\n")
    end

    def config_label(paths)
      paths.empty? ? "defaults" : paths.map { |path| "`#{path}`" }.join(" → ")
    end

    def survey_markdown(report)
      checks = report[:checks]
      rows = []
      checks[:configs].each do |config|
        rules = config[:rules]
        modes = ["boundary #{rules[:boundary] ? 'on' : 'off'}", "qualify #{rules[:qualify]}"]
        modes << "public" if rules[:exported]
        modes << "fix" if rules[:fix]
        modes.concat(["surplus #{rules[:surplus]}", "unused #{rules[:unused]}"])
        rows << ["config", config_label(config[:chain]), config[:packages]]
        rows << ["rules", modes.join(", "), config[:packages]]
      end
      checks[:baselines].each { |b| rows << ["baseline", "`#{b[:path]}`, #{Declscope.count(b[:entries], "entry", "entries")}", ""] }
      rows << ["parse", "#{Declscope.count(checks[:typeCheck][:packages], "package")} ok", ""]
      sections = ["## Checks in force", table(%w[check value packages], rows)]
      unless checks[:typeCheck][:failed].empty?
        sections << "## Failed packages" << checks[:typeCheck][:failed].map { |dir| "- #{dir}" }.join("\n")
      end
      rows = report[:totals].map do |rule, count|
        values = count.values_at(:found, :ignored, :baselined, :reported)
        values[2] = "-" unless count[:keyable]
        ["`#{rule}`", *(count[:asked] ? values : %w[- - - -])]
      end
      sections << "## Findings" << table(%w[rule found ignored baselined reported], rows)
      if report[:needs].any?
        rows = report[:needs].map do |need|
          relations = "`shared(#{need[:relations].join(", ")})`" if need[:relations].any?
          [[relations, ("other files" if need[:files])].compact.join(" and "), need[:reported]]
        end
        sections << "## What the boundary findings need" << table(%w[scope reported], rows)
      end
      if report[:tests].any?
        places = report[:tests].first(3).map { |row| "`#{row[:directory]}` (#{row[:reported]})" }
        places << "#{report[:tests].size - 3} more" if report[:tests].size > 3
        sections << "Declared in directories of tests: #{places.join(", ")}. If tests share these helpers, a " \
                    "`.declscope.yaml` in the directory can admit that with `defaults`."
      end
      { callbacks: "take names of private methods", blocks: "run blocks on an instance" }.each do |key, what|
        next if report[:macros][key].empty?

        sections << "## Macros that seem to #{what}" <<
          table(%w[macro methods], report[:macros][key].map { |row| ["`#{row[:macro]}`", row[:methods]] }) <<
          "Nothing else uses these methods. List the macros under `uses.#{key}` in `.declscope.yaml` to count them as uses."
      end
      boundary = []
      qualify = []
      report[:packages].each do |pkg|
        label = "`#{pkg[:package]}`"
        b = pkg[:boundary]
        q = pkg[:qualify]
        cross = pkg[:largest]
        worst = q[:worst]
        boundary << [label + (pkg[:allCore] ? " [all core]" : ""),
                     *(b[:asked] ? b.values_at(:reported, :baselined, :declared) : %w[- - -]),
                     cross ? "#{cross[:from]} → #{cross[:to]} (#{Declscope.count(cross[:reached], "declaration")})" : "-"]
        qualify << [label, *(q[:asked] ? q.values_at(:reported, :baselined, :exempt) : %w[- - -]),
                    worst ? "#{worst[:namespace]} #{worst[:failing]} of #{worst[:targets]}" : "-"]
      end
      sections << "## Packages — boundary" << packages([*%w[package reported baselined declared], "largest crossing"], boundary)
      sections << "## Packages — qualify" << packages([*%w[package reported baselined exempt], "worst namespace"], qualify)
      sections.join("\n\n")
    end

    # A large project has hundreds of packages with nothing to tell.
    def packages(headers, rows)
      empty, shown = rows.partition { |_, *cells| cells.all? { |cell| ["-", 0].include?(cell) } }
      note = "#{Declscope.count(empty.size, "package")} with nothing to show." unless empty.empty?
      [(table(headers, shown) unless shown.empty?), note].compact.join("\n\n")
    end

    def inspect_markdown(pkg)
      sections = ["# #{pkg[:package]}"]
      sections << "Config files: #{config_label(pkg[:config])}" unless pkg[:config].empty?
      sections << "> No files were analyzed in this package." if pkg[:namespaces].empty?
      sections << "> Every file is in the core namespace." if pkg[:allCore]
      naming = pkg[:findings][Rule::QUALIFY][:asked]
      sections << "## Crossings" << crossings_markdown(pkg)
      if naming
        rows = qualify_rows(pkg).map do |row|
          next [row[:namespace], *%w[- - - -]] if row[:namespace] == "(core)"

          [*row.values_at(:namespace, :exempt, :baselined, :reported), "#{row[:failing]} of #{row[:targets]}"]
        end
        sections << "## Qualify" << table(%w[namespace exempt baselined reported saturation], rows)
      end
      rows = pkg[:namespaces].map do |ns|
        [ns[:namespace], ns[:files].map { |name| "`#{name}`" }.join(", "), ns[:declarations],
         *((ns[:core] ? "-" : ns[:qualifyTargets]) if naming)]
      end
      sections << "## Namespaces" << table([*%w[namespace files declarations], *("qualify targets" if naming)], rows)
      sections.join("\n\n")
    end

    def crossings_markdown(pkg)
      crossings = pkg[:crossings]
      if crossings.empty?
        return pkg[:edges].empty? ? "Nothing crosses a namespace in this package." : "The default scopes admit every crossing."
      end

      sections = [diagram(crossings.first(DRAWN))]
      sections << "The diagram shows the #{DRAWN} largest of #{crossings.size} crossings." if crossings.size > DRAWN
      sections << crossing_table(crossings, pkg[:findings][Rule::BOUNDARY][:asked])
      open_count = pkg[:edges].count { |edge| edge[:state] == :open }
      sections << "Left out: #{Declscope.count(open_count, "edge")} that the default scopes admit." if open_count.positive?
      reached = most_reached(pkg)
      sections << "## Most-reached declarations except `(core)`" << reached if reached
      sections.join("\n\n")
    end

    def diagram(crossings)
      nodes = crossings.flat_map { |c| c.values_at(:from, :to) }.uniq.each_with_index.to_h
      lines = ["```mermaid", "graph LR"]
      nodes.each do |name, index|
        safe = name.gsub(/[^[:alnum:]._():\/-]/) { |char| "##{char.ord};" }
        lines << %(  n#{index}["#{safe}"])
      end
      crossings.each do |c|
        arrow = if c[:reported].positive?
                  "==>"
                elsif c[:baselined].positive?
                  "-->"
                else
                  "-.->"
                end
        lines << "  n#{nodes[c[:from]]} #{arrow}|#{c[:reached]}| n#{nodes[c[:to]]}"
      end
      (lines << "```").join("\n")
    end

    def crossing_table(crossings, asked)
      rows = crossings.map do |c|
        counts = c.values_at(:declared, :declaredTest, :baselined, :reported, :clears)
        ["#{c[:from]} → #{c[:to]}", c[:mutual] ? "yes" : "", *(asked ? counts : %w[- - - - -]),
         "#{c[:reached]} of #{c[:declarations]}", c[:uses]]
      end
      grid = table(%w[crossing mutual declared declared(test) baselined reported clears reached uses], rows)
      "<details>\n<summary>Table of crossings (#{rows.size})</summary>\n\n#{grid}\n\n</details>"
    end

    def most_reached(pkg)
      edges = pkg[:edges].reject { |e| e[:state] == :open || e[:to] == "(core)" }
      return if edges.empty?

      groups = edges.group_by { |e| e.values_at(:to, :declaration) }
      rows = groups.sort_by do |(ns, decl), uses|
        [-uses.size, -uses.sum { |e| e[:uses] }, ns, decl]
      end.first(10).map do |(ns, decl), uses|
        ["`#{decl}`", ns, Declscope.count(uses.size, "namespace"), uses.first[:state]]
      end
      table(["declaration", "namespace", "reached from", "state"], rows)
    end
  end
end
