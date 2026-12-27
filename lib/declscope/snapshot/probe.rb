# frozen_string_literal: true

# Runs inside the application's process. Loads it, then answers with its module structure.
# Input on stdin: {root:, require:, eager_load:, modules:}. Both sides are marshaled, since loading
# json here could activate another version than the application's.
input = Marshal.load($stdin.binmode)
# What the application prints must not mix with the answer.
answer = STDOUT.dup.binmode
STDOUT.reopen(STDERR)

begin
  root = File.join(input.fetch(:root), "")
  lib = File.join(root, "lib")
  $LOAD_PATH.unshift(lib) if File.directory?(lib) && !$LOAD_PATH.include?(lib)
  input.fetch(:require).each do |name|
    path = File.expand_path(name, root)
    require(File.file?(path) || File.file?("#{path}.rb") ? path : name)
  end
  if input[:eager_load] && defined?(Rails) && Rails.respond_to?(:application) && Rails.application
    Rails.application.eager_load!
  end

  # Classes may have methods of their own by these names.
  own = %i[name singleton_class singleton_class? ancestors instance_method instance_methods public_instance_methods
           protected_instance_methods private_instance_methods private_method_defined? protected_method_defined?]
        .to_h { |name| [name, Module.instance_method(name)] }
  ask = ->(mod, name, *args) { own.fetch(name).bind_call(mod, *args) }
  named = ->(mod) { ask.(mod, :name) }
  inside = ->(location) { location && location[0].start_with?(root) }
  known = input.fetch(:modules).to_h { |name| [name, true] }

  methods = lambda do |mod, level|
    target = level == "singleton" ? ask.(mod, :singleton_class) : mod
    names = %i[public_instance_methods protected_instance_methods private_instance_methods].flat_map { |kind| ask.(target, kind, false) }
    names.uniq.to_h do |name|
      visibility = if ask.(target, :private_method_defined?, name, false) then "private"
                   elsif ask.(target, :protected_method_defined?, name, false) then "protected"
                   else "public"
                   end
      location = ask.(target, :instance_method, name).source_location
      path = location[0].delete_prefix(root) if inside.(location)
      ["#{level} #{name}", [visibility, path, path && location[1]]]
    end
  end

  targets = ObjectSpace.each_object(Module).select do |mod|
    name = named.(mod)
    next false unless name && !ask.(mod, :singleton_class?)

    known[name] || %i[instance_methods private_instance_methods].any? do |kind|
      ask.(mod, kind, false).any? { |m| inside.(ask.(mod, :instance_method, m).source_location) }
    end
  end

  target_set = targets.each_with_object({}.compare_by_identity) { |mod, set| set[mod] = true }
  modules = {}
  others = {}
  targets.each do |mod|
    ancestors = ask.(mod, :ancestors)
    singleton = ask.(ask.(mod, :singleton_class), :ancestors)
    chain = singleton.filter_map do |a|
      if ask.(a, :singleton_class?)
        attached = a.respond_to?(:attached_object) ? a.attached_object : nil
        Module === attached && named.(attached) ? [named.(attached), "singleton"] : nil
      elsif named.(a)
        [named.(a), "instance"]
      end
    end
    modules[named.(mod)] = { "ancestors" => ancestors.filter_map(&named), "singleton" => chain,
                             "methods" => methods.(mod, "instance").merge(methods.(mod, "singleton")) }
    (ancestors + singleton).each do |a|
      next if ask.(a, :singleton_class?) || target_set.key?(a) || !named.(a)

      others[named.(a)] ||= %i[instance_methods private_instance_methods].flat_map { |kind| ask.(a, kind, false) }.map(&:to_s).uniq.sort
    end
  end
  answer.write(Marshal.dump("modules" => modules, "others" => others))
rescue Exception => e
  calls = Array(e.backtrace).grep_v(/\A#{Regexp.escape(__FILE__)}:/).map { |call| "  from #{call}" }
  answer.write(Marshal.dump([e.detailed_message(highlight: false), *calls].join("\n").lines.first(5).join))
end
answer.close
# What the application does at exit, such as running tests, is of no use here.
exit!(0)
