#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks whether the xcframeworks declared in the .podspec files (CocoaPods)
# and in Package.swift (Swift Package Manager) are consistent with each other.
#
# Example of the problem this script detects: an .xcframework exists in
# Frameworks/ and is vendored by a .podspec (e.g.: CertifaceFortface.xcframework
# used by CertifaceSDK.podspec via CFFortfaceSDK), but there is no
# corresponding binaryTarget in Package.swift -> consumers via SPM
# end up without that framework and the build breaks.
#
# It also checks the runtime linkage of every vendored binary: each
# @rpath framework it loads must be shipped by the podspec / SPM product that
# ships the binary, either because it is vendored in Frameworks/ or because the
# package that provides it is declared as a dependency (see
# EXTERNAL_FRAMEWORKS). A missing runtime dependency does not break the build
# (the public .swiftinterface does not need to import it, and the linker does
# not resolve a dylib's own dependencies); the app only crashes at launch with
# "dyld: Library not loaded". That is how 'Shield-Ptr' went missing from 4.2.0
# to 4.3.1 while every other check passed.

require 'json'
require 'open3'
require 'set'

ROOT = File.expand_path('../..', __dir__)
Dir.chdir(ROOT)

# Frameworks that the vendored binaries load at runtime but that are NOT
# vendored in Frameworks/: they come from external packages, which must be
# declared in the .podspec files (pods) and in Package.swift (spm).
#
#   key   => name of the framework, as in '@rpath/<key>.framework/<key>'
#   pods  => CocoaPods dependencies that provide it (any of them is enough;
#            e.g. the release and debug flavors of the same SDK)
#   spm   => package identity (last path component of the URL, lowercased)
#            and product name that provide it in Swift Package Manager
#
# When a vendored binary starts linking a new external framework, this check
# fails until the framework is registered here. Register it only after
# declaring the provider in the podspecs and in Package.swift.
#
# The pod and SPM versions of each provider must match exactly, so that
# consumers get the same binaries through CocoaPods and SPM.
EXTERNAL_FRAMEWORKS = {
  'FaceTecSDK' => {
    pods: %w[OILiveness3D_FT OILiveness3D_FT-Debug],
    spm: { package: 'ios-liveness3d-ft', product: 'FaceTecSDK' }
  },
  'Fortface' => {
    pods: %w[CFFortfaceSDK],
    spm: { package: 'ios-certiface-fortface', product: 'Fortface' }
  },
  'IDLiveFaceCamera' => {
    pods: %w[CFFortfaceSDK],
    spm: { package: 'ios-certiface-fortface', product: 'Fortface' }
  },
  'IDLiveFaceDetection' => {
    pods: %w[CFFortfaceSDK],
    spm: { package: 'ios-certiface-fortface', product: 'Fortface' }
  },
  'IDLiveFaceIAD' => {
    pods: %w[CFFortfaceSDK],
    spm: { package: 'ios-certiface-fortface', product: 'Fortface' }
  },
  'iProov' => {
    pods: %w[iProov],
    spm: { package: 'ios', product: 'iProov' }
  },
  'ShieldPtr' => {
    pods: %w[Shield-Ptr],
    spm: { package: 'shield-ptr-spm', product: 'ShieldPtr' }
  }
}.freeze

# What happens to consumers when a link is not shipped, and where to report it.
LINK_KINDS = {
  strong: { consequence: '-> apps crash at launch with "dyld: Library not loaded".', severity: :error },
  weak: { consequence: '-> it is weak-linked, so its symbols are nil at runtime.', severity: :warning }
}.freeze

def run!(cmd)
  stdout, stderr, status = Open3.capture3(*cmd)
  unless status.success?
    warn "Command failed: #{cmd.join(' ')}"
    warn stderr
    exit 1
  end
  stdout
end

# Values of a podspec attribute declared at the top level and/or inside the
# 'ios' platform block.
def spec_attr(json, key)
  [json[key], json.dig('ios', key)].compact
end

# '1.2.3' or '= 1.2.3' -> '1.2.3'. Anything else ('~> 1.2', ranges) -> nil.
def exact_version(requirements)
  reqs = Array(requirements)
  return nil unless reqs.size == 1

  reqs.first.to_s.strip[/\A(?:=\s*)?(\d[0-9A-Za-z.+-]*)\z/, 1]
end

# Paths of the Mach-O binaries of every slice of an .xcframework.
def xcframework_binaries(xcframework)
  plist = JSON.parse(run!(['plutil', '-convert', 'json', '-o', '-', File.join(xcframework, 'Info.plist')]))
  plist.fetch('AvailableLibraries', []).filter_map do |lib|
    binary = lib['BinaryPath'] || File.join(lib['LibraryPath'], File.basename(lib['LibraryPath'], '.*'))
    path = File.join(xcframework, lib['LibraryIdentifier'], binary)
    path if File.file?(path)
  end
end

# Names of the @rpath frameworks/dylibs loaded by the binaries, split into
# strong (missing -> crash at launch) and weak (missing -> nil symbols) links.
def rpath_links(binaries)
  links = { strong: Set.new, weak: Set.new }

  binaries.each do |binary|
    cmd = nil
    run!(['otool', '-l', binary]).each_line do |line|
      if (m = line.match(/^\s*cmd (LC_\w+)/))
        cmd = m[1]
        next
      end

      m = line.match(%r{^\s*name @rpath/(?:([^/\s]+)\.framework/|(lib[^/\s]+)\.dylib\s)})
      next unless m

      name = m[1] || m[2]
      next if name.start_with?('libswift') # Swift runtime, shipped by the OS/toolchain

      case cmd
      when 'LC_LOAD_DYLIB', 'LC_REEXPORT_DYLIB', 'LC_LOAD_UPWARD_DYLIB' then links[:strong] << name
      when 'LC_LOAD_WEAK_DYLIB', 'LC_LAZY_LOAD_DYLIB' then links[:weak] << name
      end
    end
  end

  links
end

errors = []
warnings = []

# 1. Load all .podspec files from the repository root -----------------------

podspec_files = Dir.glob('*.podspec').sort
if podspec_files.empty?
  warn 'No .podspec found in the repository root.'
  exit 1
end

# 'Frameworks/X.xcframework' => ['CertifaceSDK.podspec', ...]
podspec_by_framework = Hash.new { |h, k| h[k] = [] }

# 'CertifaceSDK' => { file:, frameworks: [...], dependencies: { 'Pod' => ['1.0.0'] } }
local_pods = {}

podspec_files.each do |file|
  json = JSON.parse(run!(['pod', 'ipc', 'spec', file]))
  frameworks = spec_attr(json, 'vendored_frameworks').flat_map { |v| Array(v) }
  frameworks.each do |fw_path|
    podspec_by_framework[fw_path] << file
  end

  local_pods[json['name']] = {
    file: file,
    frameworks: frameworks,
    dependencies: spec_attr(json, 'dependencies').reduce({}, :merge)
  }
end

# 2. Load Package.swift -------------------------------------------------

unless File.exist?('Package.swift')
  warn 'Package.swift not found in the repository root.'
  exit 1
end

package_json = JSON.parse(run!(%w[swift package dump-package]))

# 'Frameworks/X.xcframework' => 'TargetName'
binary_targets = {}
target_dependencies = Hash.new { |h, k| h[k] = [] }
# 'TargetName' => [['package-identity', 'ProductName'], ...]
target_products = Hash.new { |h, k| h[k] = [] }

package_json.fetch('targets', []).each do |target|
  name = target['name']

  deps = (target['dependencies'] || []).filter_map do |dep|
    dep['target']&.first || dep['byName']&.first
  end
  target_dependencies[name] = deps

  target_products[name] = (target['dependencies'] || []).filter_map do |dep|
    product, package = dep['product']
    [package || product, product] if product
  end

  next unless target['type'] == 'binary'

  path = target['path']
  if path.nil? || !File.exist?(path)
    errors << "Package.swift: binaryTarget '#{name}' points to '#{path}', which does not exist on disk."
    next
  end

  binary_targets[path] = name
end

# 'package-identity' => { 'exact' => ['1.0.0'] } (or another requirement kind)
spm_requirements = {}
package_json.fetch('dependencies', []).each do |dep|
  source = dep['sourceControl']&.first
  spm_requirements[source['identity']] = source['requirement'] if source
end

# 3. xcframeworks present on disk --------------------------------------------

disk_frameworks = Dir.glob('Frameworks/*.xcframework').sort

# 4. Cross-check: disk x podspecs x Package.swift ----------------------------

disk_frameworks.each do |fw|
  pods = podspec_by_framework[fw]
  spm_target = binary_targets[fw]

  if pods.empty? && spm_target.nil?
    warnings << "'#{fw}' exists in Frameworks/, but is not referenced by any .podspec " \
                'nor by Package.swift. Orphan framework?'
    next
  end

  if !pods.empty? && spm_target.nil?
    errors << "'#{fw}' is vendored via CocoaPods in #{pods.join(', ')}, but there is NO " \
              'corresponding binaryTarget in Package.swift. Consumers via Swift Package ' \
              'Manager will not have access to this framework.'
  end

  if pods.empty? && !spm_target.nil?
    warnings << "'#{fw}' has a binaryTarget in Package.swift ('#{spm_target}'), but is not " \
                'vendored by any .podspec. Confirm whether this is intentional.'
  end
end

# Reverse direction: every declared vendored_framework must exist on disk.
podspec_by_framework.each do |fw, pods|
  next if File.exist?(fw)

  errors << "#{pods.join(', ')} declares vendored_frameworks '#{fw}', but the file/folder " \
            'does not exist in the repository.'
end

# 5. binaryTargets declared but unreachable from any product ----------------

# Targets and external products a library product ships, following target
# dependencies transitively.
product_closure = lambda do |product|
  targets = Set.new
  pending = (product['targets'] || []).dup

  until pending.empty?
    name = pending.pop
    next unless targets.add?(name)

    pending.concat(target_dependencies[name])
  end

  [targets, targets.flat_map { |t| target_products[t] }.to_set]
end

products = package_json.fetch('products', []).map do |product|
  targets, external_products = product_closure.call(product)
  { name: product['name'], targets: targets, external_products: external_products }
end

reachable = products.map { |p| p[:targets] }.reduce(Set.new, :|)

binary_targets.each do |path, name|
  next if reachable.include?(name)

  warnings << "binaryTarget '#{name}' (#{path}) is declared in Package.swift, but is not " \
              'reached by any product (library). It stays invisible to consumers via SPM.'
end

# 6. Runtime linkage: every @rpath framework loaded by a vendored binary must --
#    be shipped with it, by CocoaPods and by SPM.

# 'CertifaceSDK' => 'Frameworks/CertifaceSDK.xcframework'
local_framework_paths = disk_frameworks.to_h { |fw| [File.basename(fw, '.xcframework'), fw] }

# 'Frameworks/X.xcframework' => { strong: Set['ShieldPtr', ...], weak: Set[...] }
links_by_framework = disk_frameworks.to_h do |fw|
  binaries = xcframework_binaries(fw)
  warnings << "'#{fw}': no binary found in its Info.plist slices; runtime linkage not checked." if binaries.empty?
  [fw, rpath_links(binaries)]
end

report_for = ->(kind) { LINK_KINDS[kind][:severity] == :error ? errors : warnings }

# 'ShieldPtr' => { strong: Set['Frameworks/CertifaceSDK.xcframework'], weak: Set[] }
unknown_links = Hash.new { |h, k| h[k] = { strong: Set.new, weak: Set.new } }
links_by_framework.each do |fw, links|
  LINK_KINDS.each_key do |kind|
    links[kind].each do |name|
      next if local_framework_paths.key?(name) || EXTERNAL_FRAMEWORKS.key?(name)

      unknown_links[name][kind] << fw
    end
  end
end

unknown_links.each do |name, fws_by_kind|
  fws_by_kind.each do |kind, fws|
    next if fws.empty?

    report_for.call(kind) << "#{fws.to_a.join(', ')} loads '@rpath/#{name}' (#{kind} link), but '#{name}' " \
                             'is neither vendored in Frameworks/ nor registered in EXTERNAL_FRAMEWORKS ' \
                             "(#{File.basename(__FILE__)}). Declare the package that provides it in the " \
                             '.podspec(s) that vendor the binary and in Package.swift, then register it in ' \
                             "EXTERNAL_FRAMEWORKS #{LINK_KINDS[kind][:consequence]}"
  end
end

# Everything a local pod ships: its own vendored frameworks plus those of the
# local pods it depends on, and the external pods it depends on (directly or
# through local pods).
pod_closure_cache = {}
pod_closure = lambda do |pod_name, visiting = Set.new|
  next pod_closure_cache[pod_name] if pod_closure_cache.key?(pod_name)

  pod = local_pods.fetch(pod_name)
  frameworks = pod[:frameworks].to_set
  external_pods = Set.new
  visiting |= [pod_name]

  pod[:dependencies].each_key do |dep|
    if local_pods.key?(dep)
      next if visiting.include?(dep)

      dep_frameworks, dep_external_pods = pod_closure.call(dep, visiting)
      frameworks |= dep_frameworks
      external_pods |= dep_external_pods
    else
      external_pods << dep
    end
  end

  pod_closure_cache[pod_name] = [frameworks, external_pods]
end

# 6a. CocoaPods
local_pods.each do |pod_name, pod|
  shipped_frameworks, shipped_pods = pod_closure.call(pod_name)

  pod[:frameworks].each do |fw|
    links = links_by_framework[fw] or next

    LINK_KINDS.each do |kind, info|
      report = report_for.call(kind)
      links[kind].each do |name|
        if (local_fw = local_framework_paths[name])
          next if shipped_frameworks.include?(local_fw)

          providers = podspec_by_framework[local_fw]
          report << "#{pod[:file]}: '#{fw}' loads '#{name}' (#{kind} link), but neither #{pod[:file]} " \
                    "nor its local dependencies vendor '#{local_fw}'" \
                    "#{providers.empty? ? '' : " (vendored by #{providers.join(', ')})"} #{info[:consequence]}"
        elsif (provider = EXTERNAL_FRAMEWORKS[name])
          next if provider[:pods].any? { |p| shipped_pods.include?(p) }

          report << "#{pod[:file]}: '#{fw}' loads '#{name}' (#{kind} link), but #{pod[:file]} does not " \
                    "depend on #{provider[:pods].map { |p| "'#{p}'" }.join(' or ')} " \
                    "(e.g.: s.dependency '#{provider[:pods].first}', '<version>') #{info[:consequence]}"
        end
      end
    end
  end
end

# 6b. Swift Package Manager
products.each do |product|
  product[:targets].each do |target|
    fw = binary_targets.key(target) or next
    links = links_by_framework[fw] or next

    LINK_KINDS.each do |kind, info|
      report = report_for.call(kind)
      links[kind].each do |name|
        if (local_fw = local_framework_paths[name])
          dep_target = binary_targets[local_fw]
          next if dep_target && product[:targets].include?(dep_target)

          report << "Package.swift: product '#{product[:name]}' ships binaryTarget '#{target}', which " \
                    "loads '#{name}' (#{kind} link), but the product does not reach " \
                    "#{dep_target ? "binaryTarget '#{dep_target}'" : "any binaryTarget for '#{local_fw}'"} " \
                    "#{info[:consequence]}"
        elsif (provider = EXTERNAL_FRAMEWORKS[name])
          spm = provider[:spm]
          next if product[:external_products].include?([spm[:package], spm[:product]])

          report << "Package.swift: product '#{product[:name]}' ships binaryTarget '#{target}', which " \
                    "loads '#{name}' (#{kind} link), but the product does not depend on " \
                    ".product(name: \"#{spm[:product]}\", package: \"#{spm[:package]}\") #{info[:consequence]}"
        end
      end
    end
  end
end

# 7. External providers: same version in the podspecs and in Package.swift ---

EXTERNAL_FRAMEWORKS.values.uniq.each do |provider|
  spm = provider[:spm]
  requirement = spm_requirements[spm[:package]] or next # not declared: reported by step 6b if needed
  spm_version = requirement['exact']&.first

  local_pods.each_value do |pod|
    provider[:pods].each do |pod_dep|
      next unless pod[:dependencies].key?(pod_dep)

      pod_version = exact_version(pod[:dependencies][pod_dep])

      if pod_version.nil? || spm_version.nil?
        warnings << "#{pod[:file]} requires '#{pod_dep}' #{pod[:dependencies][pod_dep].inspect} and " \
                    "Package.swift requires '#{spm[:package]}' #{requirement.to_json}: not both exact " \
                    'versions, so they could not be compared.'
      elsif pod_version != spm_version
        errors << "#{pod[:file]} requires '#{pod_dep}' #{pod_version}, but Package.swift requires " \
                  "'#{spm[:package]}' #{spm_version}. Consumers via CocoaPods and via SPM get different " \
                  'versions of the same SDK.'
      end
    end
  end
end

# 8. Report -----------------------------------------------------------------

puts '== Consistency check: Podspecs x Package.swift =='
puts

checked_links = links_by_framework.values.sum { |l| (l[:strong] | l[:weak]).size }
puts "Runtime linkage: #{links_by_framework.size} xcframeworks, #{checked_links} @rpath links checked."
puts

if warnings.any?
  puts "Warnings (#{warnings.size}):"
  warnings.each { |w| puts "  - #{w}" }
  puts
end

if errors.any?
  puts "Errors (#{errors.size}):"
  errors.each { |e| puts "  - #{e}" }
  puts
  puts 'FAILED: fix the inconsistencies above before merging into main.'
  exit 1
end

puts 'OK: no critical inconsistency found between the .podspec files and Package.swift.'
