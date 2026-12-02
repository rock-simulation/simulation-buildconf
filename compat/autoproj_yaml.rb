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
# apply_osdep_overrides and apply_build_types).
#
# The Python tool reads the YAML files directly and ignores these Ruby files.
#
# Vendored copy: do not edit it in a package set or buildconf (the master copy
# is compat/autoproj_yaml.rb in the pybob2 repository). To change a package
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

    OPTIONS_KEYS = %w[format options].freeze
    OPTION_KEYS = %w[type default values doc read_from_env].freeze
    INIT_KEYS = %w[format computed git_servers environment ignore hooks].freeze
    PACKAGES_KEYS = %w[format packages metapackages].freeze
    PACKAGE_KEYS = %w[
        name type when move_to depends_on optional_depends_on provides
        default replaces_osdeps environment cmake autotools ruby tests doc hooks
    ].freeze

    # A source.yml version_control entry "<dir>/.*" (autoproj turns it into
    # the regexp ^<dir>/.*) whose definition does not use $PACKAGE or
    # $PACKAGE_BASENAME describes one repository that holds several packages.
    SHARED_ENTRY = %r{\A\^([\w/-]+)/\.\*\z}.freeze
    PACKAGE_HOOKS = %w[post_import post_install].freeze
    INIT_HOOKS = %w[init].freeze
    SETTINGS_FILE = "settings.yml"
    SETTINGS_KEYS = %w[osdep_overrides build_type].freeze

    # Names of the options (options.yml) and computed values (init.yml, init
    # hooks). They are passed to hooks as AUTOPROJ_CONFIG_<NAME>.
    @exported_config = []
    # Packages not defined because their when: condition is false
    @disabled_packages = []
    # [package set, dir] of the shared repositories already checked
    @checked_shared_repositories = []

    class << self
        attr_reader :exported_config

        # --- entry points --------------------------------------------------

        # Called from the package set's (or the buildconf's) init.rb. Loads
        # options.yml, then init.yml.
        def load_init(dir)
            pkg_set = Autoproj.current_package_set
            options_file = File.join(dir, "options.yml")
            if File.file?(options_file)
                data = read_yaml(options_file, OPTIONS_KEYS)
                declare_options(data["options"] || {}, Context.new(pkg_set, dir, options_file))
            end

            file = File.join(dir, "init.yml")
            return unless File.file?(file)

            data = read_yaml(file, INIT_KEYS, "options" => "options.yml")
            ctx = Context.new(pkg_set, dir, file)

            apply_computed(data["computed"] || {}, ctx)
            (data["git_servers"] || {}).each { |name, spec| git_server(name, spec, ctx) }
            apply_global_environment(data["environment"] || {}, ctx)
            Array(data["ignore"]).each { |rx| Autobuild.ignore(Regexp.new(rx)) }

            hooks = check_keys(data["hooks"] || {}, INIT_HOOKS, file, "hooks")
            run_init_hook(hooks["init"], ctx) if hooks["init"]
        end

        # Called from the package set's packages.autobuild
        def load_packages(dir)
            pkg_set = Autoproj.current_package_set
            file = File.join(dir, "packages.yml")
            return unless File.file?(file)

            data = read_yaml(file, PACKAGES_KEYS)
            ctx = Context.new(pkg_set, dir, file)

            defined = Array(data["packages"]).find_all do |spec|
                check_keys(spec, PACKAGE_KEYS, file, "package #{spec['name'] if spec.kind_of?(Hash)}")
                define_package(spec, ctx)
            end
            apply_move_to(defined, ctx)
            # Packages switched off by a condition are dropped from
            # metapackages; any other unknown name is still an error.
            (data["metapackages"] || {}).each do |name, pkgs|
                metapackage(name, *(pkgs - @disabled_packages))
            end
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

            check_keys(build_type, %w[global packages], file, "build_type")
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

        # --- options.yml -----------------------------------------------------

        def declare_options(options, ctx)
            raise FormatError.new("options must be a mapping", ctx.file) unless options.kind_of?(Hash)

            options.each do |name, opt|
                opt = check_keys(opt, OPTION_KEYS, ctx.file, "option #{name}")
                kw = { doc: Array(opt["doc"] || name) }
                kw[:default] = opt["default"].to_s if opt.key?("default")
                kw[:possible_values] = opt["values"].map(&:to_s) if opt["values"]
                ws.config.declare(name, opt["type"] || "string", **kw)
                override_from_env(name, opt["read_from_env"], ctx) if opt.key?("read_from_env")
                # Resolve every option when the package set loads (asks the
                # user, or takes the default in non-interactive mode), so that
                # conditions, expansions and hooks all see the same value. The
                # value keeps its type (a boolean option stays a boolean).
                value = ws.config.get(name)
                # autoproj does not store a default taken in non-interactive
                # mode. Keep it for this run (not saved to config.yml, as in
                # autoproj) so that hooks get it and nothing resolves it again.
                ws.config.override(name, value) unless ws.config.has_value_for?(name)
                @exported_config << name unless @exported_config.include?(name)
            end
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

        def apply_global_environment(env, ctx)
            env = check_keys(env, %w[set add_path inherit], ctx.file, "environment")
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
            Array(spec["depends_on"]).each { |d| pkg.depends_on(d) }
            Array(spec["optional_depends_on"]).each { |d| pkg.optional_dependency(d) }
            Array(spec["provides"]).each { |p| pkg.provides(p) }

            env = check_keys(spec["environment"] || {}, %w[set add_path], ctx.file, "environment")
            (env["set"] || {}).each { |k, v| pkg.env_set(k, *Array(ctx.expand(v))) }
            (env["add_path"] || {}).each { |k, v| pkg.env_add_path(k, *Array(ctx.expand(v))) }

            if (cmake = type_section(pkg, spec, "cmake", Autobuild::CMake, ctx))
                check_keys(cmake, %w[defines], ctx.file, "cmake")
                (cmake["defines"] || {}).each { |k, v| pkg.define(k, ctx.expand(v)) }
            end
            if (autotools = type_section(pkg, spec, "autotools", Autobuild::Autotools, ctx))
                check_keys(autotools, %w[configure_flags autogen], ctx.file, "autotools")
                pkg.configureflags.concat(ctx.expand(Array(autotools["configure_flags"])))
                pkg.using[:autogen] = autotools["autogen"] if autotools["autogen"]
            end
            if (ruby = type_section(pkg, spec, "ruby", Autobuild::Ruby, ctx))
                check_keys(ruby, %w[setup_task], ctx.file, "ruby")
                pkg.rake_setup_task = ruby["setup_task"] if ruby.key?("setup_task")
            end

            apply_utility(pkg, pkg.test_utility, spec["tests"], "test", ctx) if spec.key?("tests")
            apply_utility(pkg, pkg.doc_utility, spec["doc"], "doc", ctx) if spec.key?("doc")

            hooks = check_keys(spec["hooks"] || {}, PACKAGE_HOOKS, ctx.file, "hooks")
            hooks.each { |phase, hook| register_package_hook(pkg, phase, hook, ctx) }
        end

        # Separate method so that each block captures its own hook spec
        def register_package_hook(pkg, phase, hook, ctx)
            case phase
            # autoproj runs post_import blocks for every checked-out package
            # each time it loads the workspace (show, envsh, build). The hook
            # runs only after a checkout or an update run, which is what
            # autobuild's updated? records.
            when "post_import"
                pkg.post_import { run_package_hook(pkg, phase, hook, ctx) if pkg.updated? }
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
            spec = check_keys(spec, %w[run args output_dir], ctx.file, phase)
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

        def hook_env(hook, ctx, pkg = nil)
            env = {
                "AUTOPROJ_HOOK" => hook,
                "AUTOPROJ_ROOT" => ws.root_dir,
                "AUTOPROJ_PREFIX" => ws.prefix_dir,
                "AUTOPROJ_SOURCE_DIR" => ctx.dir,
                "AUTOPROJ_PACKAGE_SET" => ctx.pkg_set.name
            }
            @exported_config.each do |name|
                next unless ws.config.has_value_for?(name)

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

        # moved: keys that this file had in an earlier draft => where they
        # went, for a clearer error than "unknown key"
        def read_yaml(file, allowed, moved = {})
            data = YAML.safe_load(File.read(file), filename: file) || {}
            if data.kind_of?(Hash)
                moved.each do |key, target|
                    raise FormatError.new("#{key}: moved to #{target}", file) if data.key?(key)
                end
            end
            check_keys(data, allowed, file, "top level")
            format = data.fetch("format", FORMAT_VERSION)
            if format > FORMAT_VERSION
                raise FormatError.new("format #{format} is newer than this loader (#{FORMAT_VERSION}); "\
                                      "update compat/autoproj_yaml.rb", file)
            end
            data
        rescue Psych::SyntaxError => e
            raise FormatError.new(e.message, file)
        end

        def check_keys(hash, allowed, file, where)
            raise FormatError.new("#{where} must be a mapping", file) unless hash.kind_of?(Hash)

            unknown = hash.keys - allowed
            unless unknown.empty?
                raise FormatError.new("unknown key(s) #{unknown.join(', ')} in #{where}", file)
            end

            hash
        end
    end

    # Variable expansion: $NAME, with \$ for a literal dollar sign. Same
    # syntax as source.yml.
    class Context
        attr_reader :pkg_set, :dir, :file, :pkg

        def initialize(pkg_set, dir, file, pkg = nil)
            @pkg_set = pkg_set
            @dir = dir
            @file = file
            @pkg = pkg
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
            return ws.config.get(name) if ws.config.has_value_for?(name) || ws.config.declared?(name)

            raise AutoprojYAML::FormatError.new("unknown variable $#{name}", file)
        end
    end
end

# Hooks that apply the buildconf's settings.yml at the right moments.
module AutoprojYAML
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
end

{
    Autoproj::Ops::Configuration => [:mark_unavailable_osdeps_as_excluded, AutoprojYAML::OsdepOverridesHook],
    Autoproj::Workspace => [:finalize_package_setup, AutoprojYAML::BuildTypeHook]
}.each do |klass, (method_name, hook)|
    unless klass.method_defined?(method_name) || klass.private_method_defined?(method_name)
        raise "compat/autoproj_yaml.rb: this autoproj version has no #{klass}##{method_name}, "\
              "cannot apply autoproj/settings.yml"
    end
    klass.prepend(hook)
end
