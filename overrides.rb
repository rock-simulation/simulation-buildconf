# Ruby only: the YAML format has no workspace exclusions or metapackage weak
# dependencies yet, so the Python tool does not read this file. The PURE_MARS
# option itself is declared in options.yml.

metapackage('rock.simulation').weak_dependencies = true

if Autoproj.config.get('PURE_MARS')
    Autoproj.manifest.each_autobuild_package do |p|
        if p.kind_of?(Autobuild::Orogen) or p.name.include?("vizkit")
            Autoproj.manifest.add_exclusion p.name,"No-orogen-stuff"
        end
    end
end
