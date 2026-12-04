# frozen_string_literal: true

# AutoprojYAML - lets the original Ruby autoproj load package sets that are
# written in the declarative YAML format (options.yml, init.yml, packages.yml)
# and that use executable hook scripts for anything that is logic.
#
# A package set vendors this file and adds two entry points:
#
#   init.rb             require_relative "compat/autoproj_yaml"
#                       AutoprojYAML.load_init(__dir__)
#   packages.autobuild  AutoprojYAML.load_packages(__dir__)
#
# The buildconf (autoproj/) can use the same init.rb entry point for its own
# options.yml and init.yml.
#
# It also applies the buildconf's autoproj/settings.yml (see
# apply_cmake_settings, apply_osdep_overrides and apply_build_types) and the
# switches of its
# autoproj/package_defaults.yml (see load_package_defaults and
# apply_package_defaults).
#
# The Python tool reads the YAML files directly and ignores these Ruby files.
#
# Vendored copy: do not edit it in a package set or buildconf (the master copy
# is python/pybob2/data/compat/autoproj_yaml.rb in the pybob2 repository,
# installed with pybob2 as package data). To change a package
# set, edit its .yml files.

require "yaml"
require "open3"

# Several package sets may vendor this file: the first copy loaded is used.
# A package set whose format: is newer than that copy fails with a clear error.
return if defined?(AutoprojYAML::LOADER_VERSION)

module AutoprojYAML
    LOADER_VERSION = 1
    FORMAT_VERSION = 1

    class FormatError < Autoproj::ConfigError
        def initialize(message, file = nil)
            super(file)
            @message = message
        end

        def message
            file ? "#{file}: #{@message}" : @message
        end

        alias to_s message
    end

    PACKAGE_TYPES = {
        "cmake" => :cmake_package,
        "autotools" => :autotools_package,
        "ruby" => :ruby_package,
        "python" => :python_package,
        "orogen" => :orogen_package,
        "catkin" => :catkin_package,
        "import" => :import_package
    }.freeze

    OPTIONS_KEYS = %w[format options defaults].freeze
    OPTION_KEYS = %w[type default values doc read_from_env].freeze
    INIT_KEYS = %w[format computed git_servers environment ignore hooks
                   displayed_error_line_count orogen].freeze
    PACKAGES_KEYS = %w[format packages metapackages].freeze
    # a metapackage entry in its mapping form (the list form gives packages only)
    METAPACKAGE_KEYS = %w[packages weak].freeze
    PACKAGE_KEYS = %w[
        name type when move_to depends_on optional_depends_on provides
        default replaces_osdeps environment cmake autotools ruby tests doc hooks
        parallel_build_level orogen
    ].freeze
    # init.yml orogen: (Autobuild::Orogen's class settings) and a package's
    # orogen: (its own)
    OROGEN_KEYS = %w[corba extended_states options].freeze

    # A source.yml version_control entry "<dir>/.*" (autoproj turns it into
    # the regexp ^<dir>/.*) whose definition does not use $PACKAGE or
    # $PACKAGE_BASENAME describes one repository that holds several packages.
    SHARED_ENTRY = %r{\A\^([\w/-]+)/\.\*\z}.freeze
    PACKAGE_HOOKS = %w[post_import post_install].freeze
    # post_update and post_build: autoproj's post_command hooks :update and
    # :build (CLI::Main.register_post_command_hook), run after the command
    COMMAND_HOOKS = { "post_update" => :update, "post_build" => :build }.freeze
    INIT_HOOKS = (%w[init] + COMMAND_HOOKS.keys).freeze
    # AUTOPROJ_START_DIR: the directory autoproj was started from, its
    # working directory (autoproj never changes it); nil when it is gone
    START_DIR = begin
        Dir.pwd
    rescue SystemCallError
        nil
    end
    SETTINGS_FILE = "settings.yml"
    SETTINGS_KEYS = %w[osdep_overrides build_type cmake].freeze
    CMAKE_SETTINGS = %w[show_make_messages delete_obsolete_files_in_prefix
                        always_use_doc_target].freeze
    # autoproj's Configuration predicates (Autoproj.config.<name>?, i.e.
    # config.get(name, default)) and their built-in defaults: the value a
    # settings.yml cmake: {config: <name>} reads when nothing sets one
    CONFIG_PREDICATE_DEFAULTS = {
        "separate_prefixes" => false, "isolate_ruby_shims" => false,
        "randomize_layout" => false, "prefer_indep_over_os_packages" => false,
        "import_log_enabled" => true, "shell_helpers" => true
    }.freeze
    PACKAGE_DEFAULTS_FILE = "package_defaults.yml"
    PACKAGE_DEFAULTS_KEYS = %w[format switches weak_metapackages].freeze
    SWITCH_KEYS = %w[doc default read_from_env packages].freeze
    RULE_FILTERS = %w[type name package_set].freeze
    RULE_KEYS = (RULE_FILTERS + %w[default]).freeze
    # The type a package_defaults.yml rule matches, by the package's exact
    # autobuild class (Autobuild::CMake is cmake, or catkin when it uses
    # package.xml). Other classes: their name in snake case.
    CLASS_TYPES = {
        "Autobuild::Orogen" => "orogen",
        "Autobuild::Autotools" => "autotools",
        "Autobuild::Ruby" => "ruby",
        "Autobuild::Python" => "python",
        "Autobuild::ImporterPackage" => "import",
        "Autobuild::GenomModule" => "genom",
        "Autobuild::InstalledPkgConfig" => "pkgconfig",
        "Autobuild::DummyPackage" => "dummy"
    }.freeze
    RULE_TYPES = (PACKAGE_TYPES.keys + %w[genom pkgconfig dummy]).freeze

    # Names of the options (options.yml) and computed values (init.yml, init
    # hooks). They are passed to hooks as AUTOPROJ_CONFIG_<NAME>.
    @exported_config ||= []
    # Packages not defined because their when: condition is false
    @disabled_packages ||= []
    # [package set, dir] of the shared repositories already checked
    @checked_shared_repositories ||= []
    # import dirs of shared repositories checked out or updated in this run
    @shared_imported ||= []
    # whether the buildconf's package_defaults.yml was looked for
    @package_defaults_read ||= false
    # the buildconf's package_defaults.yml: { file:, switches: [...],
    # weak_metapackages: [...] }
    @package_defaults ||= nil
    # metapackage name => the package set whose packages.yml created it
    # (weak: is only for a set's own metapackages)
    @metapackage_owners ||= {}
    # option name => the options.yml that declares it, switch name =>
    # package_defaults.yml (switches and options share one namespace)
    @option_files ||= {}
    @switch_files ||= {}
    # package name => [default, switch, rule number], for the switches
    # that are on (set by apply_package_defaults)
    @package_defaults_result ||= {}
    # values the package sets set directly (options.yml defaults:): used
    # when config.yml has none, never asked, never saved; and the package
    # sets they were collected for
    @package_values ||= {}
    @package_values_of ||= nil
    # settings.yml cmake: values that follow an option: setting => [option,
    # file], resolved when autobuild reads the setting (CMakeConfigSettings)
    @cmake_config_settings ||= {}
    # package set name => [[hook, spec, ctx]] of its init.yml's post_update
    # and post_build hooks, and whether they are registered with autoproj
    @command_hooks ||= {}
    @command_hooks_registered ||= false
    # package sets whose init.yml orogen: options were added (once each:
    # the buildconf's init.rb is loaded more than once)
    @orogen_options_from ||= {}
    # Unknown keys (user, 2026-12-03: "should not stop the execution ... but
    # ignored and reported after the execution finished"): check_keys and
    # read_yaml drop them, with what is under them, and record them here
    # ([file, where, key] => message, once each); listed once autoproj has
    # finished, also when it failed or was interrupted. Same text as pybob2's
    # yamlutil.ignore_key.
    @ignored_keys ||= {}
    unless @ignored_keys_reported
        @ignored_keys_reported = true
        pid = Process.pid
        at_exit { AutoprojYAML.report_ignored_keys if Process.pid == pid }
    end

    class << self
        attr_reader :exported_config, :package_defaults, :package_defaults_result, :package_values

        # --- entry points --------------------------------------------------

        # Called from the package set's (or the buildconf's) init.rb. Loads
        # options.yml, then init.yml.
        def load_init(dir)
            pkg_set = Autoproj.current_package_set
            # before any package is defined: CMake packages copy
            # delete_obsolete_files_in_prefix when they are created
            apply_cmake_settings(ws)
            # a buildconf whose init.rb is not the compat entry point: its
            # switches are declared before the first package set's options
            unless pkg_set.main? || @package_defaults_read
                load_package_defaults(ws.manifest.main_package_set, ws.config_dir)
            end
            options_file = File.join(dir, "options.yml")
            if pkg_set.main?
                # the buildconf loads before the package sets are known: its
                # own values before its options
                apply_package_values(pkg_set, dir, options_file) if File.file?(options_file)
            else
                collect_package_values
            end
            if File.file?(options_file)
                data = read_yaml(options_file, OPTIONS_KEYS)
                declare_options(data["options"] || {}, Context.new(pkg_set, dir, options_file))
            end
            # the buildconf's switches: after its options, before its init.yml
            load_package_defaults(pkg_set, dir) if pkg_set.main?

            file = File.join(dir, "init.yml")
            return unless File.file?(file)

            data = read_yaml(file, INIT_KEYS, "options" => "options.yml")
            if data.key?("displayed_error_line_count")
                # autobuild's global setting: the init.yml loaded last wins
                # (the buildconf's, loaded again after the package sets')
                Autobuild.displayed_error_line_count =
                    error_line_count(data["displayed_error_line_count"], file)
            end
            ctx = Context.new(pkg_set, dir, file)

            apply_computed(data["computed"] || {}, ctx)
            (data["git_servers"] || {}).each { |name, spec| git_server(name, spec, ctx) }
            apply_global_environment(data["environment"] || {}, ctx, init_yml: true)
            Array(data["ignore"]).each { |rx| Autobuild.ignore(Regexp.new(rx)) }
            apply_orogen_class(data["orogen"], ctx) unless data["orogen"].nil?

            hooks = check_keys(data["hooks"] || {}, INIT_HOOKS, file, "hooks")
            run_init_hook(hooks["init"], ctx) if hooks["init"]
            # by name: the buildconf's init.rb is loaded more than once
            @command_hooks[pkg_set.name] = COMMAND_HOOKS.keys.flat_map do |hook|
                value = hooks[hook]
                specs = value.kind_of?(Array) ? value : [value].compact
                specs.map { |spec| [hook, check_hook_spec(spec, ctx), ctx] }
            end
            register_command_hooks
        end

        # init.yml's displayed_error_line_count: a positive integer, or all
        # (any case) for autobuild's 'ALL'
        def error_line_count(value, file)
            return "ALL" if value.kind_of?(String) && value.casecmp?("all")
            return value if value.kind_of?(Integer) && value > 0

            raise FormatError.new("displayed_error_line_count can only be a positive integer "\
                                  "or 'ALL' (or all), got #{value.inspect}", file)
        end

        # Called from the package set's packages.autobuild
        def load_packages(dir)
            pkg_set = Autoproj.current_package_set
            file = File.join(dir, "packages.yml")
            return unless File.file?(file)

            data = read_yaml(file, PACKAGES_KEYS)
            ctx = Context.new(pkg_set, dir, file)

            defined = []
            Array(data["packages"]).each do |spec|
                spec = check_keys(spec, PACKAGE_KEYS, file, "package #{spec['name'] if spec.kind_of?(Hash)}")
                defined << spec if define_package(spec, ctx)
            end
            apply_move_to(defined, ctx)
            # Packages switched off by a condition are dropped from
            # metapackages; any other unknown name is still an error.
            metapackages = data["metapackages"] || {}
            raise FormatError.new("metapackages must be a mapping", file) unless metapackages.kind_of?(Hash)

            metapackages.each do |name, pkgs|
                where = "metapackage #{name}"
                weak = nil
                if pkgs.kind_of?(Hash)
                    # mapping form: { packages: [...], weak: true|false }
                    pkgs = check_keys(pkgs, METAPACKAGE_KEYS, file, where)
                    if pkgs.key?("weak")
                        weak = pkgs["weak"]
                        raise FormatError.new("#{where}: weak must be true or false", file) unless [true, false].include?(weak)

                        check_own_metapackage(name.to_s, pkg_set, where, file)
                    end
                    pkgs = pkgs["packages"]
                end
                created = !Autoproj.workspace.manifest.find_metapackage(name)
                meta = metapackage(name, *(Array(pkgs) - @disabled_packages))
                @metapackage_owners[name.to_s] = pkg_set.name if created
                meta.weak_dependencies = weak unless weak.nil?
            end
        end

        # weak: only for the set's own metapackages: its implicit ones
        # (<set>, <set>.all) and those its packages.yml creates. Another
        # set's metapackage is made weak in the buildconf's
        # package_defaults.yml.
        def check_own_metapackage(name, pkg_set, where, file)
            return if [pkg_set.name, "#{pkg_set.name}.all"].include?(name)

            manifest = Autoproj.workspace.manifest
            return unless manifest.find_metapackage(name)

            owner = @metapackage_owners[name]
            return if owner == pkg_set.name

            owner ||= manifest.each_package_set.find { |s| [s.name, "#{s.name}.all"].include?(name) }&.name
            what = owner ? "the package set #{owner}'s" : "an existing"
            raise FormatError.new("#{where}: weak is only for the package set's own metapackages, "\
                                  "#{name} is #{what} metapackage; make it weak in the buildconf's "\
                                  "package_defaults.yml (weak_metapackages: [#{name}])", file)
        end

        # --- settings.yml (buildconf) ---------------------------------------

        # Reads autoproj/settings.yml of the buildconf. Returns [file, data],
        # data being {} if there is no such file.
        def read_settings(ws)
            file = File.join(ws.config_dir, SETTINGS_FILE)
            return [file, {}] unless File.file?(file)

            data = begin
                YAML.safe_load(File.read(file), filename: file) || {}
            rescue Psych::SyntaxError => e
                raise FormatError.new(e.message, file)
            end
            [file, check_keys(data, SETTINGS_KEYS, file, "top level")]
        end

        # cmake: autobuild's CMake class settings, for every CMake package:
        #
        #   cmake:
        #     show_make_messages: true               # Autobuild::CMake.show_make_messages
        #     delete_obsolete_files_in_prefix: true  # Autobuild::CMake.delete_obsolete_files_in_prefix
        #
        # A key that is not given keeps autobuild's value. Called from every
        # load_init, i.e. before the packages are defined.
        #
        # A value may also follow a configuration option:
        #
        #   delete_obsolete_files_in_prefix: {config: separate_prefixes}
        #
        # It is read when autobuild reads the setting: when a CMake package
        # is defined (delete_obsolete_files_in_prefix) or built
        # (show_make_messages); see resolve_cmake_config.
        def apply_cmake_settings(ws)
            file, data = read_settings(ws)
            apply_cmake_values(data["cmake"], file)
        end

        # settings.yml's cmake: section (or the same values, from the oracle)
        def apply_cmake_values(cmake, file)
            return if cmake.nil?

            check_keys(cmake, CMAKE_SETTINGS, file, "cmake").each do |key, value|
                if value.kind_of?(Hash)
                    name = check_keys(value, %w[config], file, "cmake: #{key}")["config"]
                    unless name.kind_of?(String) && !name.empty?
                        raise FormatError.new(
                            "cmake: #{key}: config: expected the name of a boolean option", file)
                    end

                    Autobuild::CMake.send("#{key}=", false)
                    unless Autobuild::CMake.singleton_class.include?(CMakeConfigSettings)
                        Autobuild::CMake.singleton_class.prepend(CMakeConfigSettings)
                    end
                    @cmake_config_settings[key] = [name, file]
                elsif [true, false].include?(value)
                    Autobuild::CMake.send("#{key}=", value)
                else
                    raise FormatError.new(
                        "cmake: #{key} must be true, false or {config: <option>}", file)
                end
            end
        end

        # The value of a cmake: {config: <option>} setting: the option's
        # value, which must be a boolean; without a value, autoproj's
        # built-in default of Autoproj.config.<option>? (separate_prefixes:
        # false), and an error for any other undeclared option (as
        # config.get(name) raises)
        def resolve_cmake_config(key)
            name, file = @cmake_config_settings.fetch(key)
            boolean_option(name, "cmake: #{key}", file)
        end

        # The value of a {config: <option>} setting (cmake:, orogen:)
        def boolean_option(name, where, file)
            config = ws.config
            value =
                if config.has_value_for?(name) || config.declared?(name)
                    config.get(name)
                elsif CONFIG_PREDICATE_DEFAULTS.key?(name)
                    CONFIG_PREDICATE_DEFAULTS[name]
                else
                    raise FormatError.new("#{where}: {config: #{name}}: #{name} is not "\
                                          "a declared option and has no value", file)
                end
            unless [true, false].include?(value)
                raise FormatError.new("#{where}: {config: #{name}} needs a boolean option, "\
                                      "#{name} is #{value.inspect}", file)
            end
            value
        end

        # init.yml orogen: Autobuild::Orogen's class settings. corba and
        # extended_states are set (true, false, null, or {config: <boolean
        # option>} read now); options are added once per package set
        def apply_orogen_class(section, ctx)
            orogen = check_keys(section, OROGEN_KEYS, ctx.file, "orogen")
            %w[corba extended_states].each do |key|
                next unless orogen.key?(key)

                Autobuild::Orogen.send("#{key}=", orogen_flag(orogen[key], ctx.file, "orogen: #{key}"))
            end
            options = orogen_options(orogen["options"], ctx, "orogen: options")
            return if options.empty? || @orogen_options_from[ctx.pkg_set.name]

            @orogen_options_from[ctx.pkg_set.name] = true
            Autobuild::Orogen.orogen_options.concat(options)
        end

        def orogen_flag(value, file, where)
            return value if [true, false, nil].include?(value)

            if value.kind_of?(Hash)
                name = check_keys(value, %w[config], file, where)["config"]
                unless name.kind_of?(String) && !name.empty?
                    raise FormatError.new("#{where}: config: expected the name of a boolean option", file)
                end

                return boolean_option(name, where, file)
            end
            raise FormatError.new("#{where} must be true, false, null or {config: <option>}", file)
        end

        def orogen_options(value, ctx, where)
            return [] if value.nil?

            options = Array(value)
            unless options.all? { |o| o.kind_of?(String) }
                raise FormatError.new("#{where} must be a list of strings", ctx.file)
            end

            ctx.expand(options)
        end

        def cmake_config_setting?(key)
            @cmake_config_settings.key?(key)
        end

        def forget_cmake_config_setting(key)
            @cmake_config_settings.delete(key)
        end

        # osdep_overrides: maps OS dependency names to the source package(s)
        # that replace them:
        #
        #   osdep_overrides:
        #     opencv: external/opencv
        #     boost: [external/boost, external/boost_python]
        #
        # Every entry is forced (add_osdeps_overrides force: true): the source
        # packages are used even where the OS package is available. Called
        # once all package sets are loaded (see OsdepOverridesHook).
        def apply_osdep_overrides(ws)
            file, data = read_settings(ws)
            overrides = data["osdep_overrides"] || {}
            unless overrides.kind_of?(Hash)
                raise FormatError.new("osdep_overrides: expected a mapping from OS dependency "\
                                      "names to package names", file)
            end

            overrides.each do |osdep, packages|
                osdep = osdep.to_s
                packages = Array(packages)
                if packages.empty? || !packages.all? { |p| p.kind_of?(String) }
                    raise FormatError.new("osdep_overrides: #{osdep}: expected a package name "\
                                          "or a list of package names", file)
                end
                if ws.os_package_resolver.availability_of(osdep) == Autoproj::OSPackageResolver::NO_PACKAGE
                    raise FormatError.new("osdep_overrides: #{osdep} is not an OS dependency", file)
                end
                packages.each do |pkg_name|
                    next if ws.manifest.find_package_definition(pkg_name)

                    raise FormatError.new("osdep_overrides: #{osdep}: unknown package #{pkg_name}", file)
                end
                ws.manifest.add_osdeps_overrides(osdep, package: nil, packages: packages.dup, force: true)
            end
        end

        # build_type: sets CMAKE_BUILD_TYPE of CMake-based packages (cmake,
        # orogen, catkin):
        #
        #   build_type:
        #     global: Release          # all CMake packages
        #     packages:                # optional, per package
        #       demo/libfoo: Debug
        #
        # Precedence: packages: > global > the package's own CMAKE_BUILD_TYPE
        # define. global is applied like the usual buildconf idiom
        #
        #   Autobuild::Package.each do |name, pkg|
        #       pkg.define "CMAKE_BUILD_TYPE", "Release" if pkg.kind_of?(Autobuild::CMake)
        #   end
        #
        # i.e. as a define on every CMake package. Called after all package
        # setup blocks and overrides.rb files (see BuildTypeHook), so both
        # global and packages: win over what the package sets defined.
        def apply_build_types(ws)
            file, data = read_settings(ws)
            return unless (build_type = data["build_type"])

            build_type = check_keys(build_type, %w[global packages], file, "build_type")
            if (global = build_type["global"])
                raise FormatError.new("build_type: global must be a string", file) unless global.kind_of?(String)

                ws.manifest.each_autobuild_package do |pkg|
                    pkg.define("CMAKE_BUILD_TYPE", global) if pkg.kind_of?(Autobuild::CMake)
                end
            end

            packages = build_type["packages"] || {}
            unless packages.kind_of?(Hash)
                raise FormatError.new("build_type: packages must map package names to build types", file)
            end

            packages.each do |name, type|
                unless type.kind_of?(String)
                    raise FormatError.new("build_type: #{name}: the build type must be a string", file)
                end
                next if @disabled_packages.include?(name) # switched off by a when: condition

                unless (pkg_def = ws.manifest.find_package_definition(name))
                    raise FormatError.new("build_type: unknown package #{name}", file)
                end
                unless pkg_def.autobuild.kind_of?(Autobuild::CMake)
                    raise FormatError.new("build_type: #{name} is not a CMake package", file)
                end

                pkg_def.autobuild.define("CMAKE_BUILD_TYPE", type)
            end
        end

        # --- package_defaults.yml (buildconf) ---------------------------------

        # package_defaults.yml: switches (boolean options) whose rules set
        # packages' default:
        #
        #   switches:
        #     PURE_MARS:
        #       doc: Do you want to make a pure-mars build without rock-stuff?
        #       default: false
        #       read_from_env: true
        #       packages:
        #         - type: orogen
        #           default: false
        #         - name: "*vizkit*"
        #           default: false
        #
        # Called from the buildconf's load_init, after its options.yml and
        # before its init.yml (autoproj loads that init.rb three times:
        # declaring again is harmless), or, if the buildconf's init.rb is not
        # the compat entry point, before the first package set's options.yml.
        def load_package_defaults(pkg_set, dir)
            @package_defaults_read = true
            file = File.join(dir, PACKAGE_DEFAULTS_FILE)
            return unless File.file?(file)

            data = read_yaml(file, PACKAGE_DEFAULTS_KEYS)
            switches = data["switches"] || {}
            raise FormatError.new("switches must be a mapping", file) unless switches.kind_of?(Hash)

            ctx = Context.new(pkg_set, dir, file)
            parsed = switches.map do |name, spec|
                name = name.to_s
                where = "switch #{name}"
                spec = check_keys(spec, SWITCH_KEYS, file, where)
                if (option_file = @option_files[name])
                    raise FormatError.new("#{where}: #{option_file} already declares an option #{name} "\
                                          "(switches and options share one namespace)", file)
                end
                if spec.key?("default") && ![true, false].include?(spec["default"])
                    raise FormatError.new("#{where}: default must be true or false", file)
                end
                rules = parse_switch_rules(spec["packages"], where, file)
                opt = { "type" => "boolean" }.merge(spec.slice("doc", "default", "read_from_env"))
                @switch_files[name] = file
                declare_option(name, opt, ctx)
                { name: name, rules: rules }
            end
            weak = data["weak_metapackages"]
            weak = [weak] if weak.kind_of?(String)
            weak ||= []
            unless weak.kind_of?(Array) && weak.all? { |n| n.kind_of?(String) }
                raise FormatError.new("weak_metapackages must be a list of metapackage names", file)
            end

            @package_defaults = { file: file, switches: parsed, weak_metapackages: weak }
        end

        def parse_switch_rules(rules, where, file)
            raise FormatError.new("#{where}: packages is missing (a list of rules)", file) if rules.nil?
            raise FormatError.new("#{where}: packages must be a list of rules", file) unless rules.kind_of?(Array)

            rules.each_with_index.map do |rule, i|
                rule_where = "#{where}, rule #{i + 1}"
                rule = check_keys(rule, RULE_KEYS, file, rule_where)
                filters = {}
                RULE_FILTERS.each do |key|
                    next unless rule.key?(key)

                    values = rule[key]
                    values = [values] if values.kind_of?(String)
                    if !values.kind_of?(Array) || values.empty? ||
                       !values.all? { |v| v.kind_of?(String) && !v.empty? }
                        raise FormatError.new("#{rule_where}: #{key} must be a string or a non-empty list "\
                                              "of strings", file)
                    end
                    if key == "type" && !(unknown = values - RULE_TYPES).empty?
                        raise FormatError.new("#{rule_where}: unknown package type(s) #{unknown.join(', ')} "\
                                              "(known: #{RULE_TYPES.join(', ')})", file)
                    end
                    values = values.map { |v| [v, glob_regexp(v)] } if key == "name"
                    filters[key] = values
                end
                if filters.empty?
                    raise FormatError.new("#{rule_where}: needs at least one of type, name, package_set", file)
                end
                raise FormatError.new("#{rule_where}: default is missing (true or false)", file) unless rule.key?("default")
                unless [true, false].include?(rule["default"])
                    raise FormatError.new("#{rule_where}: default must be true or false", file)
                end

                { index: i + 1, filters: filters, default: rule["default"] }
            end
        end

        # A name glob: * any characters (also /), ? one character, [abc]
        # [a-z] [!abc] a character class, everything else literal. Same
        # translation as pybob2's _glob_regexp.
        def glob_regexp(pattern)
            out = +""
            i = 0
            n = pattern.size
            while i < n
                c = pattern[i]
                i += 1
                case c
                when "*" then out << ".*"
                when "?" then out << "."
                when "["
                    j = pattern.index("]", i < n && pattern[i] == "!" ? i + 1 : i)
                    if j.nil? || j == i
                        out << Regexp.escape(c)
                        next
                    end
                    body = pattern[i...j]
                    negate = body.start_with?("!")
                    body = body[1..] if negate
                    if body.empty?
                        out << Regexp.escape("[#{pattern[i...j]}]")
                        i = j + 1
                        next
                    end
                    parts = +""
                    k = 0
                    while k < body.size
                        if k + 2 < body.size && body[k + 1] == "-"
                            parts << "#{Regexp.escape(body[k])}-#{Regexp.escape(body[k + 2])}"
                            k += 3
                        else
                            parts << Regexp.escape(body[k])
                            k += 1
                        end
                    end
                    out << "[#{'^' if negate}#{parts}]"
                    i = j + 1
                else
                    out << Regexp.escape(c)
                end
            end
            Regexp.new("\\A#{out}\\z", Regexp::MULTILINE)
        end

        # The type name of a package for package_defaults.yml rules
        def package_type(pkg)
            klass = pkg.class.name.to_s
            return pkg.use_package_xml? ? "catkin" : "cmake" if klass == "Autobuild::CMake"

            CLASS_TYPES.fetch(klass) do
                klass.split("::").last.to_s.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
            end
        end

        def rule_matches?(rule, pkg_def)
            filters = rule[:filters]
            return false if filters["type"] && !filters["type"].include?(package_type(pkg_def.autobuild))
            return false if filters["name"] && filters["name"].none? { |_, rx| rx.match?(pkg_def.name) }
            return false if filters["package_set"] && !filters["package_set"].include?(pkg_def.package_set.name)

            true
        end

        # The switches that are on, in file order
        def active_switches(ws)
            return [] unless @package_defaults

            @package_defaults[:switches].find_all { |s| ws.config.get(s[:name]) == true }
        end

        # Applies the rules of the switches that are on. Called once every
        # package is defined (after the setup blocks and overrides.rb, see
        # PackageDefaultsHook), before autoproj resolves the selection. Per
        # package, the last matching rule wins: default false removes it
        # from every metapackage except the <set>.all ones, default true
        # adds it back to its package set's metapackage. Exclusions and
        # ignores the manifest made through a metapackage are kept.
        def apply_package_defaults(ws)
            manifest = ws.manifest
            manifest.each_package_set do |pkg_set|
                next if pkg_set.main? || !pkg_set.local_dir

                file = File.join(pkg_set.local_dir, PACKAGE_DEFAULTS_FILE)
                next unless File.file?(file)

                raise FormatError.new("package_defaults.yml is only read from the buildconf "\
                                      "(autoproj/), not from the package set #{pkg_set.name}", file)
            end
            main_file = File.join(ws.config_dir, PACKAGE_DEFAULTS_FILE)
            if File.file?(main_file) && !@package_defaults
                raise FormatError.new("its switches were not declared: neither the buildconf's init.rb "\
                                      "nor a package set's calls AutoprojYAML.load_init "\
                                      "(compat/autoproj_yaml.rb)", main_file)
            end

            @package_defaults_result = {}
            apply_weak_metapackages(manifest)
            active = active_switches(ws)
            return if active.empty?

            decisions = {}
            manifest.each_package_definition do |pkg_def|
                active.each do |switch|
                    switch[:rules].each do |rule|
                        decisions[pkg_def.name] = [rule[:default], switch[:name], rule[:index]] if rule_matches?(rule, pkg_def)
                    end
                end
            end
            all_metapackages = manifest.each_package_set.map { |s| "#{s.name}.all" }
            decisions.each do |name, (value, _switch, _index)|
                pkg_def = manifest.find_package_definition(name)
                if value
                    manifest.metapackage(pkg_def.package_set.name, pkg_def.autobuild)
                    next
                end
                excluded = manifest.excluded?(name)
                reason = manifest.exclusion_reason(name) if excluded
                ignored = manifest.ignored?(name)
                manifest.each_metapackage do |meta|
                    meta.remove(name) unless all_metapackages.include?(meta.name)
                end
                manifest.invalidate_ignored_package_names
                manifest.exclude_package(name, reason) if excluded && !manifest.excluded?(name)
                manifest.ignore_package(name) if ignored && !manifest.ignored?(name)
            end
            manifest.invalidate_ignored_package_names
            @package_defaults_result = decisions
        end

        # weak_metapackages: applied once all package sets' packages are
        # loaded, before autoproj first resolves the layout
        # (WeakMetapackagesHook, warn: true), and again after the setup
        # blocks and overrides.rb (apply_package_defaults), which it
        # overrides. An unknown name is a warning: the set that defines it
        # may not be part of this workspace.
        def apply_weak_metapackages(manifest, warn: false)
            return unless @package_defaults

            @package_defaults[:weak_metapackages].each do |name|
                if (meta = manifest.find_metapackage(name))
                    meta.weak_dependencies = true
                elsif warn
                    Autoproj.warn "#{@package_defaults[:file]}: weak_metapackages: there is no "\
                                  "metapackage #{name}, ignored"
                end
            end
        end

        # For pybob2's oracle (python/tests/oracle/dump_autoproj.rb)
        def package_defaults_json(ws)
            switches = {}
            (@package_defaults ? @package_defaults[:switches] : []).each do |s|
                switches[s[:name]] = ws.config.get(s[:name]) == true
            end
            {
                "switches" => switches,
                "packages" => @package_defaults_result.sort.to_h { |name, decision| [name, decision.first] }
            }
        end

        # --- options.yml -----------------------------------------------------

        # The values that the package sets set directly (options.yml
        # defaults:): every package set's in order, the buildconf's last (a
        # later one replaces an earlier one), before the first package set's
        # options are resolved. A value answers an option of the same name
        # declared anywhere: it is never asked (see ConfigurationValues).
        def collect_package_values
            main = ws.manifest.main_package_set
            sets = ws.manifest.each_package_set.reject(&:main?)
            key = sets.map(&:object_id)
            return if @package_values_of == key

            @package_values_of = key
            (sets + [main]).each do |pkg_set|
                file = options_file_of(pkg_set)
                apply_package_values(pkg_set, File.dirname(file), file) if File.file?(file)
            end
        end

        def options_file_of(pkg_set)
            File.join(pkg_set.main? ? ws.config_dir : pkg_set.local_dir, "options.yml")
        end

        def apply_package_values(pkg_set, dir, file)
            data = read_yaml(file, OPTIONS_KEYS)
            values = data["defaults"] || {}
            raise FormatError.new("defaults must be a mapping", file) unless values.kind_of?(Hash)

            options = data["options"] || {}
            ctx = Context.new(pkg_set, dir, file, nil, early: true)
            values.each do |name, value|
                name = name.to_s
                if options.kind_of?(Hash) && options.key?(name)
                    raise FormatError.new("defaults: #{name} is also declared as an option in this file", file)
                end
                if value.kind_of?(Array) || value.kind_of?(Hash)
                    raise FormatError.new("defaults: #{name}: the value must be a string, a boolean, "\
                                          "a number or null", file)
                end
                @package_values[name] = ctx.expand(value)
                @exported_config << name unless @exported_config.include?(name)
            end
        end

        def declare_options(options, ctx)
            raise FormatError.new("options must be a mapping", ctx.file) unless options.kind_of?(Hash)

            options.each do |name, opt|
                opt = check_keys(opt, OPTION_KEYS, ctx.file, "option #{name}")
                if File.basename(ctx.file) == "options.yml"
                    if (switch_file = @switch_files[name])
                        raise FormatError.new("option #{name}: #{switch_file} already declares a switch "\
                                              "#{name} (switches and options share one namespace)", ctx.file)
                    end
                    @option_files[name] ||= ctx.file
                end
                declare_option(name, opt, ctx)
            end
        end

        # Declares one option and resolves it: asked, or the default in
        # non-interactive mode, or the environment with read_from_env
        def declare_option(name, opt, ctx)
            kw = { doc: Array(opt["doc"] || name) }
            kw[:default] = opt["default"].to_s if opt.key?("default")
            kw[:possible_values] = opt["values"].map(&:to_s) if opt["values"]
            ws.config.declare(name, opt["type"] || "string", **kw)
            override_from_env(name, opt["read_from_env"], ctx) if opt.key?("read_from_env")
            # Resolve every option when the package set loads (asks the
            # user, or takes the default in non-interactive mode), so that
            # conditions, expansions and hooks all see the same value. The
            # value keeps its type (a boolean option stays a boolean).
            # Configuration#configure does not store a default taken in
            # non-interactive mode (is_default): the option keeps no value,
            # and each later get takes the default again.
            ws.config.get(name)
            @exported_config << name unless @exported_config.include?(name)
        end

        # read_from_env: true takes the option's value from the environment
        # variable of the same name when it is set and not empty. The value
        # is validated like an answer to the option's question. It is not
        # saved to config.yml, so it only applies while the variable is set.
        def override_from_env(name, flag, ctx)
            unless [true, false].include?(flag)
                raise FormatError.new("option #{name}: read_from_env must be true or false", ctx.file)
            end
            return unless flag

            value = ENV[name]
            return if value.nil? || value.empty?

            begin
                value = ws.config.declared_options.fetch(name).validate(value)
            rescue Autoproj::InputError => e
                raise FormatError.new("option #{name}: invalid value in the environment variable "\
                                      "#{name}: #{e.message}", ctx.file)
            end
            ws.config.override(name, value)
        end

        # --- init.yml --------------------------------------------------------

        # computed:
        #   NAME: value                     # plain (expanded) value
        #   NAME: [{when: ..., value: ...}, {value: ...}]   # first match wins
        def apply_computed(computed, ctx)
            computed.each do |name, rules|
                value =
                    if rules.kind_of?(Array)
                        rule = rules.find { |r| condition?(r["when"], ctx) }
                        raise FormatError.new("no rule matched for computed value #{name}", ctx.file) unless rule

                        rule["value"]
                    else
                        rules
                    end
                set_config(name, ctx.expand(value))
            end
        end

        def set_config(name, value)
            ws.config.set(name, value.to_s, true)
            @exported_config << name unless @exported_config.include?(name)
        end

        def git_server(name, spec, ctx)
            spec = check_keys(spec, %w[host http_url ssh_url access], ctx.file, "git server #{name}")
            kw = {}
            kw[:http_url] = spec["http_url"] if spec["http_url"]
            kw[:ssh_url] = spec["ssh_url"] if spec["ssh_url"]
            kw[:default] = spec["access"] if spec["access"]
            require "autoproj/git_server_configuration"
            Autoproj.git_server_configuration(name.upcase, spec.fetch("host"), **kw)
        end

        # init.yml's environment: section, or an init hook's (which has no
        # isolate)
        def apply_global_environment(env, ctx, init_yml: false)
            keys = (init_yml ? %w[isolate] : []) + %w[set add_path inherit]
            env = check_keys(env, keys, ctx.file, "environment")
            isolate = env["isolate"]
            unless isolate.nil? || [true, false].include?(isolate)
                raise FormatError.new("environment: isolate must be true or false", ctx.file)
            end
            Autoproj.isolate_environment if isolate # before the section's other entries
            (env["set"] || {}).each { |k, v| Autoproj.env_set(k, *Array(ctx.expand(v))) }
            (env["add_path"] || {}).each { |k, v| Autoproj.env_add_path(k, *Array(ctx.expand(v))) }
            Array(env["inherit"]).each { |k| Autoproj.env_inherit(k) }
        end

        # The init hook prints YAML (or JSON) on stdout:
        #   config: {NAME: value}
        #   environment: {set: {...}, add_path: {...}}
        def run_init_hook(spec, ctx)
            cmd = hook_command(spec, ctx)
            out, err, status = Open3.capture3(hook_env("init", ctx), *cmd, chdir: ctx.dir)
            unless status.success?
                raise FormatError.new("init hook #{cmd.first} failed (#{status.exitstatus}): #{err.strip}", ctx.file)
            end

            result = out.strip.empty? ? {} : YAML.safe_load(out)
            result = check_keys(result, %w[config environment], ctx.file, "init hook output")
            (result["config"] || {}).each { |k, v| set_config(k, v) }
            apply_global_environment(result["environment"] || {}, ctx)
        end

        # --- packages.yml ------------------------------------------------------

        def define_package(spec, ctx)
            name = spec.fetch("name")
            unless condition?(spec["when"], ctx)
                @disabled_packages << name
                return false
            end

            method = PACKAGE_TYPES.fetch(spec["type"]) do
                raise FormatError.new("package #{name}: unknown type #{spec['type'].inspect}", ctx.file)
            end

            send(method, name) do |pkg|
                setup_shared_repository(pkg, ctx)
                apply_package_settings(pkg, spec, ctx.for_package(pkg))
            end
            remove_from_default(name) if spec["default"] == false
            Array(spec["replaces_osdeps"]).each do |osdep|
                Autoproj.add_osdeps_overrides(osdep, package: name)
            end
            true
        end

        # move_to moves a package's checkout into another directory; the
        # checkout keeps its name (like autoproj's move_package). For a
        # package of a shared repository the whole repository checkout moves,
        # so all its packages must give the same move_to.
        def apply_move_to(specs, ctx)
            checkouts = Hash.new { |h, k| h[k] = [] }
            shared_move_to = {}
            specs.each do |spec|
                name = spec["name"]
                move_to = (ctx.expand(spec["move_to"]).to_s if spec["move_to"])
                shared_dir, = shared_repository_of(ws.manifest.find_package_definition(name))
                if shared_dir
                    if shared_move_to.key?(shared_dir) && shared_move_to[shared_dir] != move_to
                        raise FormatError.new("all packages of the shared repository #{shared_dir} must "\
                                              "have the same move_to (#{name} differs)", ctx.file)
                    end
                    shared_move_to[shared_dir] = move_to
                    checkout = move_to ? File.join(move_to, File.basename(shared_dir)) : shared_dir
                    if move_to
                        subdir = name.delete_prefix("#{shared_dir}/")
                        ws.manifest.moved_packages[name] = File.join(checkout, subdir)
                    end
                    checkouts[checkout] << "shared repository #{shared_dir}"
                else
                    move_package(name, move_to) if move_to
                    checkouts[move_to ? File.join(move_to, File.basename(name)) : name] << "package #{name}"
                end
            end
            checkouts.each do |path, owners|
                next if owners.uniq.size == 1

                raise FormatError.new("#{owners.uniq.join(' and ')} would be checked out at "\
                                      "the same place: #{path}", ctx.file)
            end
        end

        # Applies the settings of a package definition. Runs in the package's
        # setup block, once its paths are known.
        def apply_package_settings(pkg, spec, ctx)
            # expanded: per-OS choices come from init.yml computed values
            Array(spec["depends_on"]).each { |d| pkg.depends_on(ctx.expand(d)) }
            Array(spec["optional_depends_on"]).each { |d| pkg.optional_dependency(ctx.expand(d)) }
            Array(spec["provides"]).each { |p| pkg.provides(p) }

            where = "package #{pkg.name}"
            unless (level = spec["parallel_build_level"]).nil?
                unless level.kind_of?(Integer) && level > 0
                    raise FormatError.new("#{where}: parallel_build_level must be a positive "\
                                          "integer, got #{level.inspect}", ctx.file)
                end

                pkg.parallel_build_level = level
            end
            env = check_keys(spec["environment"] || {}, %w[set add_path], ctx.file, "#{where}: environment")
            (env["set"] || {}).each { |k, v| pkg.env_set(k, *Array(ctx.expand(v))) }
            (env["add_path"] || {}).each { |k, v| pkg.env_add_path(k, *Array(ctx.expand(v))) }

            if (cmake = type_section(pkg, spec, "cmake", Autobuild::CMake, ctx))
                cmake = check_keys(cmake, %w[defines], ctx.file, "#{where}: cmake")
                (cmake["defines"] || {}).each { |k, v| pkg.define(k, ctx.expand(v)) }
            end
            if (autotools = type_section(pkg, spec, "autotools", Autobuild::Autotools, ctx))
                autotools = check_keys(autotools, %w[configure_flags autogen], ctx.file, "#{where}: autotools")
                pkg.configureflags.concat(ctx.expand(Array(autotools["configure_flags"])))
                pkg.using[:autogen] = autotools["autogen"] if autotools["autogen"]
            end
            if (ruby = type_section(pkg, spec, "ruby", Autobuild::Ruby, ctx))
                ruby = check_keys(ruby, %w[setup_task], ctx.file, "#{where}: ruby")
                pkg.rake_setup_task = ruby["setup_task"] if ruby.key?("setup_task")
            end
            if (orogen = type_section(pkg, spec, "orogen", Autobuild::Orogen, ctx))
                orogen = check_keys(orogen, OROGEN_KEYS, ctx.file, "#{where}: orogen")
                %w[corba extended_states].each do |key|
                    next unless orogen.key?(key)

                    pkg.send("#{key}=", orogen_flag(orogen[key], ctx.file, "#{where}: orogen: #{key}"))
                end
                pkg.orogen_options.concat(orogen_options(orogen["options"], ctx,
                                                         "#{where}: orogen: options"))
            end

            apply_utility(pkg, pkg.test_utility, spec["tests"], "test", ctx) if spec.key?("tests")
            apply_utility(pkg, pkg.doc_utility, spec["doc"], "doc", ctx) if spec.key?("doc")

            hooks = check_keys(spec["hooks"] || {}, PACKAGE_HOOKS, ctx.file, "#{where}: hooks")
            hooks.each { |phase, hook| register_package_hook(pkg, phase, hook, ctx) }
        end

        # Separate method so that each block captures its own hook spec
        def register_package_hook(pkg, phase, hook, ctx)
            case phase
            # autoproj runs post_import blocks for every checked-out package
            # each time it loads the workspace (show, envsh, build). The hook
            # runs only after a checkout or an update run, which is what
            # autobuild's updated? records. For a package of a shared
            # repository whose import ran in this run, also when another
            # package's import checked out or updated that repository (with
            # --checkout-only, autoproj leaves the other packages alone once
            # the checkout exists).
            when "post_import"
                pkg.post_import do
                    if pkg.updated? || (pkg.import_invoked? && @shared_imported.include?(pkg.importdir))
                        run_package_hook(pkg, phase, hook, ctx)
                    end
                end
            when "post_install" then pkg.post_install { run_package_hook(pkg, phase, hook, ctx) }
            end
        end

        # Returns the type-specific section (cmake:, autotools:, ruby:); giving
        # one that does not match the package type is an error
        def type_section(pkg, spec, key, klass, ctx)
            return unless (section = spec[key])
            return section if pkg.kind_of?(klass)

            raise FormatError.new("package #{pkg.name}: #{key}: given, but the package is a "\
                                  "#{pkg.class.name.split('::').last} package", ctx.file)
        end

        # tests: / doc: accept false (not available), or a command spec
        # ({run:, args:, output_dir:}) that replaces the default task
        def apply_utility(pkg, utility, spec, phase, ctx)
            if spec == false
                utility.available = false
                return
            end
            key = phase == "test" ? "tests" : phase
            spec = check_keys(spec, %w[run args output_dir], ctx.file, "package #{pkg.name}: #{key}")
            if spec["output_dir"]
                # relative paths are relative to the source directory
                utility.source_dir = File.expand_path(ctx.expand(spec["output_dir"]), pkg.srcdir)
            else
                utility.no_results = true
            end
            # cmake/autotools packages already got a default task (make doc,
            # make test). autobuild has no public API to replace it.
            if utility.has_task?
                Rake::Task[utility.task_name].clear_actions
                utility.instance_variable_set(:@task, nil)
            end
            utility.task { run_package_hook(pkg, phase, spec, ctx) }
        end

        def run_package_hook(pkg, phase, spec, ctx)
            cmd = hook_command(spec, ctx)
            pkg.progress_start "#{phase} %s", done_message: "#{phase} done %s" do
                pkg.run(phase, *cmd, working_directory: pkg.srcdir, env: hook_env(phase, ctx, pkg))
            end
        end

        # --- shared repositories ---------------------------------------------

        # Packages matched by a SHARED_ENTRY share one checkout at <dir>:
        # package <dir>/<sub> is the subdirectory <sub> of that checkout. In
        # the Ruby autoproj this means a common importdir, and the importer is
        # marked interactive so that autoproj never runs two imports of the
        # same repository in parallel.
        def setup_shared_repository(pkg, ctx)
            pkg_def = ws.manifest.find_package_definition(pkg.name)
            return unless (shared_dir, repo = shared_repository_of(pkg_def))

            # same repository = same type and URL. Branch, tag, ... may be
            # overridden, but only for all members at once (see below)
            unless pkg_def.vcs.type == repo.type && pkg_def.vcs.url == repo.url
                raise FormatError.new("package #{pkg.name} is inside the shared repository "\
                                      "#{shared_dir}/.* but imports from #{pkg_def.vcs}", ctx.file)
            end

            check_shared_members(shared_dir, pkg_def, ctx)
            subdir = pkg.name.delete_prefix("#{shared_dir}/")
            unless pkg.srcdir.end_with?("/#{subdir}")
                raise FormatError.new("package #{pkg.name} of the shared repository #{shared_dir} "\
                                      "was moved outside of the repository checkout", ctx.file)
            end

            pkg.importdir = pkg.srcdir.delete_suffix("/#{subdir}")
            pkg.importer.interactive = true
            pkg.singleton_class.prepend(SharedImportTracker) unless pkg.singleton_class.include?(SharedImportTracker)
        end

        # Records that a shared repository was checked out or updated
        def shared_imported(importdir)
            @shared_imported << importdir unless @shared_imported.include?(importdir)
        end

        # Returns [dir, VCSDefinition] for the last shared-repository entry of
        # the package's own package set that matches it, or nil
        def shared_repository_of(pkg_def)
            pkg_set = pkg_def.package_set
            pkg_set.version_control.reverse_each do |name_match, spec|
                next unless name_match.kind_of?(Regexp) && name_match.match?(pkg_def.name)
                next unless (m = SHARED_ENTRY.match(name_match.source))
                next if spec.to_s.match?(/\$PACKAGE(_BASENAME)?\b/)

                vcs_spec, = pkg_set.version_control_field(
                    pkg_def.name, [[name_match, spec]], validate: false
                )
                repo = begin
                    Autoproj::VCSDefinition.from_raw(vcs_spec)
                rescue ArgumentError
                    next # the entry only sets options (e.g. branch:)
                end
                return [m[1], repo] unless repo.none?
            end
            nil
        end

        # All packages of one shared repository must end up with the same
        # import definition (same branch, tag, ...), since they share a checkout
        def check_shared_members(shared_dir, pkg_def, ctx)
            key = [pkg_def.package_set.name, shared_dir]
            return if @checked_shared_repositories.include?(key)

            @checked_shared_repositories << key
            ws.manifest.each_package_definition do |other|
                next if other == pkg_def || other.package_set != pkg_def.package_set
                next unless other.name.start_with?("#{shared_dir}/")
                next unless shared_repository_of(other)&.first == shared_dir
                next if other.vcs.eql?(pkg_def.vcs)

                raise FormatError.new("packages #{pkg_def.name} and #{other.name} share the "\
                                      "repository #{shared_dir} but resolve to different import "\
                                      "definitions (#{pkg_def.vcs.to_hash} vs #{other.vcs.to_hash})", ctx.file)
            end
        end

        # --- hooks ---------------------------------------------------------

        # A hook spec is "path" or {run: path, args: [...]}. A run value that
        # contains a slash is relative to the package set; otherwise it is
        # looked up in PATH.
        def hook_command(spec, ctx)
            spec = { "run" => spec } if spec.kind_of?(String)
            run = spec.fetch("run")
            run = File.expand_path(run, ctx.dir) if run.include?("/")
            [run, *ctx.expand(Array(spec["args"])).map(&:to_s)]
        end

        def check_hook_spec(spec, ctx)
            return spec if spec.kind_of?(String) || (spec.kind_of?(Hash) && spec.key?("run"))

            raise FormatError.new("hook #{spec.inspect}: missing key run", ctx.file)
        end

        # The post_update and post_build scripts as autoproj post_command
        # hooks, registered once per process
        def register_command_hooks
            return if @command_hooks_registered
            return unless defined?(Autoproj::CLI::Main) &&
                          Autoproj::CLI::Main.respond_to?(:register_post_command_hook)

            @command_hooks_registered = true
            COMMAND_HOOKS.each do |hook, name|
                Autoproj::CLI::Main.register_post_command_hook(name) do |hook_ws, args|
                    AutoprojYAML.run_post_command_hooks(hook, hook_ws, args)
                end
            end
        end

        # The post_<hook> scripts of the package sets in order, the
        # buildconf's last, each in its package set's directory. Besides
        # hook_env, they get the sorted names of the selected source
        # packages, and for post_update of the OS packages, one per line. A
        # failing script raises FormatError (a ConfigError): the command
        # fails, later scripts do not run.
        def run_post_command_hooks(hook, hook_ws, args)
            lists = {
                "AUTOPROJ_SOURCE_PACKAGES" =>
                    args[:source_packages].to_a.map(&:to_s).uniq.sort.join("\n"),
                "AUTOPROJ_OSDEP_PACKAGES" =>
                    (args[:osdep_packages].to_a.map(&:to_s).uniq.sort.join("\n") if args.key?(:osdep_packages))
            }
            main = hook_ws.manifest.main_package_set
            sets = []
            hook_ws.manifest.each_package_set { |pkg_set| sets << pkg_set unless pkg_set == main }
            (sets + [main]).each do |pkg_set|
                (@command_hooks[pkg_set.name] || []).each do |name, spec, ctx|
                    run_command_hook(hook, spec, ctx, lists) if name == hook
                end
            end
        end

        def run_command_hook(hook, spec, ctx, lists)
            cmd = hook_command(spec, ctx)
            $stdout.flush
            $stderr.flush
            begin
                pid = Process.spawn(hook_env(hook, ctx).merge(lists), [cmd.first, cmd.first],
                                    *cmd[1..-1], chdir: ctx.dir)
            rescue SystemCallError => e
                raise FormatError.new("#{hook} hook #{cmd.first} failed: #{e.message.split(' - ').first}",
                                      ctx.file)
            end
            Process.wait(pid)
            return if $?.success?

            raise FormatError.new("#{hook} hook #{cmd.first} failed (#{$?.exitstatus})", ctx.file)
        end

        def hook_env(hook, ctx, pkg = nil)
            env = {
                "AUTOPROJ_HOOK" => hook,
                "AUTOPROJ_ROOT" => ws.root_dir,
                "AUTOPROJ_PREFIX" => ws.prefix_dir,
                "AUTOPROJ_SOURCE_DIR" => ctx.dir,
                "AUTOPROJ_PACKAGE_SET" => ctx.pkg_set.name
            }
            env["AUTOPROJ_START_DIR"] = START_DIR if START_DIR
            @exported_config.each do |name|
                # a declared option without a value: its default (non-interactive)
                next unless ws.config.has_value_for?(name) || ws.config.declared?(name)

                env["AUTOPROJ_CONFIG_#{name.upcase.gsub(/\W/, '_')}"] = ws.config.get(name).to_s
            end
            if pkg
                env["AUTOPROJ_PACKAGE"] = pkg.name
                env["AUTOPROJ_PACKAGE_SRCDIR"] = pkg.srcdir
                env["AUTOPROJ_PACKAGE_PREFIX"] = pkg.prefix
                env["AUTOPROJ_PACKAGE_BUILDDIR"] = pkg.builddir if pkg.respond_to?(:builddir)
            end
            env
        end

        # --- conditions ----------------------------------------------------

        def condition?(cond, ctx)
            return true if cond.nil?
            raise FormatError.new("condition must be a mapping: #{cond.inspect}", ctx.file) unless cond.kind_of?(Hash)

            names, versions = ws.operating_system
            cond.all? do |key, value|
                case key
                when "all" then value.all? { |c| condition?(c, ctx) }
                when "any" then value.any? { |c| condition?(c, ctx) }
                when "not" then !condition?(value, ctx)
                when "os" then !(names & strings(value)).empty?
                when "os_version" then !(versions & strings(value)).empty?
                when "config"
                    value.all? { |k, v| strings(v).include?(ws.config.get(k).to_s) }
                when "osdep_available"
                    resolver = ws.os_package_resolver
                    ok = [Autoproj::OSPackageResolver::AVAILABLE, Autoproj::OSPackageResolver::IGNORE]
                    strings(value).all? { |n| ok.include?(resolver.availability_of(n)) }
                else
                    raise FormatError.new("unknown condition #{key}", ctx.file)
                end
            end
        end

        # --- helpers -------------------------------------------------------

        def ws
            Autoproj.workspace
        end

        def strings(value)
            Array(value).map(&:to_s)
        end

        # A newer format: is an error; unknown keys are ignored (check_keys).
        # moved: keys that this file had in an earlier draft => where they
        # went, which the record names
        def read_yaml(file, allowed, moved = {})
            data = YAML.safe_load(File.read(file), filename: file) || {}
            raise FormatError.new("top level must be a mapping", file) unless data.kind_of?(Hash)

            format = data.fetch("format", FORMAT_VERSION)
            if format > FORMAT_VERSION
                raise FormatError.new("format #{format} is newer than this loader (#{FORMAT_VERSION}); "\
                                      "update compat/autoproj_yaml.rb", file)
            end
            moved = moved.select { |key, _| data.key?(key) }
            moved.each { |key, target| ignore_key(file, "top level", key, target) }
            data = data.reject { |key, _| moved.key?(key) } unless moved.empty?
            check_keys(data, allowed, file, "top level")
        rescue Psych::SyntaxError => e
            raise FormatError.new(e.message, file)
        end

        # Unknown keys are ignored (ignore_key) and left out of the returned
        # hash
        def check_keys(hash, allowed, file, where)
            raise FormatError.new("#{where} must be a mapping", file) unless hash.kind_of?(Hash)

            unknown = hash.keys - allowed
            return hash if unknown.empty?

            unknown.each { |key| ignore_key(file, where, key) }
            hash.select { |key, _| allowed.include?(key) }
        end

        # Records an unknown key (or one that moved to moved_to, another
        # file) as ignored
        def ignore_key(file, where, key, moved_to = nil)
            message = if moved_to
                          "#{key}: moved to #{moved_to}, ignored"
                      else
                          "unknown key #{key} in #{where}, ignored"
                      end
            @ignored_keys[[file, where, key.to_s]] ||= file ? "#{file}: #{message}" : message
        end

        # at_exit: the list of the ignored keys
        def report_ignored_keys
            @ignored_keys.each_value { |message| Autoproj.warn message }
        end
    end

    # Variable expansion: $NAME, with \$ for a literal dollar sign. Same
    # syntax as source.yml.
    class Context
        attr_reader :pkg_set, :dir, :file, :pkg

        # early: options.yml defaults:, expanded before any option is known
        def initialize(pkg_set, dir, file, pkg = nil, early: false)
            @pkg_set = pkg_set
            @dir = dir
            @file = file
            @pkg = pkg
            @early = early
        end

        def for_package(pkg)
            Context.new(pkg_set, dir, file, pkg)
        end

        def expand(value)
            case value
            when String then value.gsub(/\\\$|\$(\w+)/) { Regexp.last_match(1) ? lookup(Regexp.last_match(1)).to_s : "$" }
            when Array then value.map { |v| expand(v) }
            when Hash then value.transform_values { |v| expand(v) }
            else value
            end
        end

        def lookup(name)
            ws = Autoproj.workspace
            if pkg
                case name
                when "PACKAGE" then return pkg.name
                when "PACKAGE_BASENAME" then return File.basename(pkg.name)
                when "SRCDIR" then return pkg.srcdir
                when "PREFIX" then return pkg.prefix
                when "BUILDDIR" then return pkg.builddir if pkg.respond_to?(:builddir)
                when "TESTS_ENABLED" then return pkg.test_utility.enabled? ? "ON" : "OFF"
                end
            end
            case name
            when "AUTOPROJ_ROOT" then return ws.root_dir
            when "AUTOPROJ_PREFIX" then return ws.prefix_dir
            when "AUTOPROJ_CONFIG" then return ws.config_dir
            when "AUTOPROJ_SOURCE_DIR" then return dir
            end
            constants = ws.manifest.constant_definitions.merge(pkg_set.constants_definitions)
            return constants[name] if constants.key?(name)
            if @early
                raise AutoprojYAML::FormatError.new(
                    "unknown variable $#{name} in defaults: the values a package set sets are "\
                    "expanded before the options are known (only $AUTOPROJ_ROOT, $AUTOPROJ_PREFIX, "\
                    "$AUTOPROJ_CONFIG, $AUTOPROJ_SOURCE_DIR and constants)", file)
            end
            return ws.config.get(name) if ws.config.has_value_for?(name) || ws.config.declared?(name)

            raise AutoprojYAML::FormatError.new("unknown variable $#{name}", file)
        end
    end
end

# Hooks that apply the buildconf's settings.yml and package_defaults.yml at
# the right moments.
module AutoprojYAML
    # options.yml defaults: a value a package set sets is used when
    # config.yml (and the overrides) have none, also for a declared option,
    # which is then not asked. It is not stored in the configuration, so
    # config.yml never saves it (autoproj's config.get(name, default)).
    module ConfigurationValues
        def get(key, *default_value)
            values = AutoprojYAML.package_values
            if !overrides.has_key?(key) && !config.has_key?(key) && values.has_key?(key)
                return values[key].dup
            end

            super
        end

        def has_value_for?(name)
            super || AutoprojYAML.package_values.has_key?(name)
        end
    end

    # Prepended to Autobuild::CMake's singleton class once a settings.yml
    # cmake: value follows an option: autobuild reads the class setting when
    # a CMake package is defined (delete_obsolete_files_in_prefix, copied
    # into the package) or built (show_make_messages), and then gets the
    # option's value. Setting the class value (Ruby code, or a later
    # true/false) replaces it, as any later assignment does in autobuild.
    module CMakeConfigSettings
        AutoprojYAML::CMAKE_SETTINGS.each do |key|
            define_method("#{key}?") do
                AutoprojYAML.cmake_config_setting?(key) ? AutoprojYAML.resolve_cmake_config(key) : super()
            end
            define_method("#{key}=") do |value|
                AutoprojYAML.forget_cmake_config_setting(key)
                super(value)
            end
        end
    end

    # Prepended to the packages of a shared repository: records the
    # repository when an import checked it out or updated it
    module SharedImportTracker
        def import(*args, **options)
            result = super
            AutoprojYAML.shared_imported(importdir) if updated?
            result
        end
    end

    # osdep_overrides: right after all package sets' packages and importers
    # are loaded, and before autoproj excludes the OS dependencies that are
    # not available on this system. A forced source package therefore also
    # replaces an OS dependency that does not exist on this OS.
    module OsdepOverridesHook
        def mark_unavailable_osdeps_as_excluded
            AutoprojYAML.apply_osdep_overrides(ws)
            super
        end
    end

    # build_type: after all package setup blocks and overrides.rb files have
    # run, so that per-package build types win over the packages' own defines
    module BuildTypeHook
        def finalize_package_setup
            result = super
            AutoprojYAML.apply_build_types(self)
            result
        end
    end

    # package_defaults.yml: also after all package setup blocks and
    # overrides.rb files, so that the rules see every package. Every
    # command resolves its selection after this (InspectionTool#finalize_setup
    # for show/envsh/..., CLI::Update#finish_loading_configuration for
    # update and build)
    module PackageDefaultsHook
        def finalize_package_setup
            result = super
            AutoprojYAML.apply_package_defaults(self)
            result
        end
    end

    # package_defaults.yml weak_metapackages, a first time: once every
    # package set's packages are loaded, before the layout is resolved
    module WeakMetapackagesHook
        def load_package_set_information(**options)
            result = super
            AutoprojYAML.apply_weak_metapackages(ws.manifest, warn: true)
            result
        end
    end
end

[
    [Autoproj::Configuration, :get, AutoprojYAML::ConfigurationValues],
    [Autoproj::Ops::Configuration, :mark_unavailable_osdeps_as_excluded, AutoprojYAML::OsdepOverridesHook],
    [Autoproj::Workspace, :finalize_package_setup, AutoprojYAML::BuildTypeHook],
    [Autoproj::Workspace, :finalize_package_setup, AutoprojYAML::PackageDefaultsHook],
    [Autoproj::Ops::Configuration, :load_package_set_information, AutoprojYAML::WeakMetapackagesHook]
].each do |klass, method_name, hook|
    unless klass.method_defined?(method_name) || klass.private_method_defined?(method_name)
        raise "compat/autoproj_yaml.rb: this autoproj version has no #{klass}##{method_name}, "\
              "cannot apply autoproj/settings.yml and autoproj/package_defaults.yml"
    end
    klass.prepend(hook)
end
