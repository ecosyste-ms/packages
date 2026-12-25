module Cleanup
  class Conan < Base
    STATE_KEY = 'conan_cleanup'.freeze
    RECIPE_INDEX_FULL_NAME = 'conan-io/conan-center-index'.freeze

    def validate_run
      raise ArgumentError, 'Expected a Conan registry' unless @registry.ecosystem.casecmp?('conan')
    end

    def remaining(after_name)
      super.where("repo_metadata->>'full_name' = ?", RECIPE_INDEX_FULL_NAME)
    end

    def repair_package(registry, package, _prepared)
      id = package.id
      package = registry.sync_package(package.name, force: true, maintenance: true)
      raise 'Conan sync did not return the existing package' unless package.is_a?(Package) && package.id == id
      {}
    end
  end
end
