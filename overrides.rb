# Ruby only: the YAML format has no metapackage weak dependencies yet, so the
# Python tool does not read this file. The PURE_MARS switch is in
# package_defaults.yml.

metapackage('rock.simulation').weak_dependencies = true
