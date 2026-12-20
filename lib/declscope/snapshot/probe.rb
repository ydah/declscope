# frozen_string_literal: true

# Runs inside the application's process. Loads it, then prints its module structure as JSON.
# Input on stdin: {"root", "require", "eager_load", "modules"}.
require "json"

input = JSON.parse($stdin.read)
root = File.join(input.fetch("root"), "")
input.fetch("require").each { |path| require File.expand_path(path, root) }
if input["eager_load"] && defined?(Rails) && Rails.respond_to?(:application) && Rails.application
  Rails.application.eager_load!
end

name_of = Module.instance_method(:name)
named = ->(mod) { name_of.bind_call(mod) }
inside = ->(location) { location && location[0].start_with?(root) }
known = input.fetch("modules").to_h { |name| [name, true] }

methods = lambda do |mod, level|
  target = level == "singleton" ? mod.singleton_class : mod
  names = target.public_instance_methods(false) + target.protected_instance_methods(false) +
          target.private_instance_methods(false)
  names.uniq.to_h do |name|
    method = target.instance_method(name)
    visibility = if target.private_method_defined?(name, false) then "private"
                 elsif target.protected_method_defined?(name, false) then "protected"
                 else "public"
                 end
    location = method.source_location
    path = location[0].delete_prefix(root) if inside.call(location)
    ["#{level} #{name}", [visibility, path, path && location[1]]]
  end
end

targets = ObjectSpace.each_object(Module).select do |mod|
  name = named.call(mod)
  next false unless name && !mod.singleton_class?

  known[name] || mod.instance_methods(false).any? { |m| inside.call(mod.instance_method(m).source_location) } ||
    mod.private_instance_methods(false).any? { |m| inside.call(mod.instance_method(m).source_location) }
end

target_set = targets.to_h { |mod| [mod, true] }
modules = {}
others = {}
targets.each do |mod|
  ancestors = mod.ancestors.filter_map { |a| named.call(a) }
  singleton = mod.singleton_class.ancestors.filter_map do |a|
    if a.singleton_class?
      attached = a.respond_to?(:attached_object) ? a.attached_object : nil
      attached.is_a?(Module) && named.call(attached) ? [named.call(attached), "singleton"] : nil
    elsif named.call(a)
      [named.call(a), "instance"]
    end
  end
  own = methods.call(mod, "instance").merge(methods.call(mod, "singleton"))
  modules[named.call(mod)] = { "ancestors" => ancestors, "singleton" => singleton, "methods" => own }
  (mod.ancestors + mod.singleton_class.ancestors).each do |a|
    next if a.singleton_class? || target_set.key?(a) || !named.call(a)

    others[named.call(a)] ||= (a.instance_methods(false) + a.private_instance_methods(false)).map(&:to_s).uniq.sort
  end
end

$stdout.write(JSON.generate("modules" => modules, "others" => others))
