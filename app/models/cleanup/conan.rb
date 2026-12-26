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
      # a normal sync may have corrected the URL already, so the maintenance
      # sync would see no URL change and leave the index metadata behind
      package.update!(repo_metadata: {}, repo_metadata_updated_at: nil, issue_metadata: nil)
      package = registry.sync_package(package.name, force: true, maintenance: true)
      raise 'Conan sync did not return the existing package' unless package.is_a?(Package) && package.id == id
      {}
    end
  end
end
