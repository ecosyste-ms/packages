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
