require "test_helper"

class OpenapiTest < ActiveSupport::TestCase
  test 'OpenAPI schema references resolve' do
    spec = YAML.load_file(Rails.root.join('openapi/api/v1/openapi.yaml'))
    references = schema_references(spec)
    assert_not_empty references
    references.uniq.each do |ref|
      assert spec.dig(*ref.delete_prefix('#/').split('/')), "Missing OpenAPI reference #{ref}"
    end
  end

  test 'openapi.yaml documents artifact endpoints' do
    document = YAML.load_file(Rails.root.join('openapi/api/v1/openapi.yaml'))

    assert document.dig('paths', '/artifacts/lookup')
    assert document.dig('paths', '/artifacts/{artifactId}')
    assert document.dig('paths', '/registries/{registryName}/packages/{packageName}/versions/{versionNumber}/artifacts')
    assert document.dig('components', 'schemas', 'Artifact')
    assert document.dig('components', 'schemas', 'ArtifactLookup')

    lookup = document.dig('paths', '/artifacts/lookup', 'get')
    assert_includes lookup['description'], 'integrity, sha256, sha1, or sha512'
    assert_equal %w[200 400], lookup.fetch('responses').keys

    nested = document.dig('paths', '/registries/{registryName}/packages/{packageName}/versions/{versionNumber}/artifacts', 'get')
    assert_equal %w[200 404], nested.fetch('responses').keys
  end

  test 'openapi operation ids are unique' do
    document = YAML.load_file(Rails.root.join('openapi/api/v1/openapi.yaml'))
    operation_ids = document.fetch('paths').values.flat_map do |path|
      path.values.filter_map do |operation|
        operation['operationId'] if operation.is_a?(Hash)
      end
    end

    assert_equal operation_ids.uniq, operation_ids
  end

  def schema_references(node)
    case node
    when Hash
      return [node['$ref']] if node.key?('$ref')
      node.values.flat_map { |value| schema_references(value) }
    when Array
      node.flat_map { |value| schema_references(value) }
    else
      []
    end
  end
end
