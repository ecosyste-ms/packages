require "test_helper"

class HuggingfaceTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: "huggingface.co", url: "https://huggingface.co", ecosystem: "huggingface")
    @ecosystem = Ecosystem::Huggingface.new(@registry)
    @package = Package.new(ecosystem: "huggingface", name: "openai-community/gpt2")
    @version = @package.versions.build(number: "0123456789abcdef0123456789abcdef01234567")
  end

  test "registry_url" do
    assert_equal "https://huggingface.co/openai-community/gpt2", @ecosystem.registry_url(@package)
  end

  test "registry_url with version" do
    assert_equal "https://huggingface.co/openai-community/gpt2/tree/0123456789abcdef0123456789abcdef01234567", @ecosystem.registry_url(@package, @version)
  end

  test "download_url is nil because models have no universal archive" do
    assert_nil @ecosystem.download_url(@package, @version)
  end

  test "documentation_url" do
    assert_equal "https://huggingface.co/openai-community/gpt2", @ecosystem.documentation_url(@package)
  end

  test "documentation_url with version" do
    assert_equal "https://huggingface.co/openai-community/gpt2/tree/0123456789abcdef0123456789abcdef01234567", @ecosystem.documentation_url(@package, @version)
  end

  test "install_command" do
    assert_equal "hf download openai-community/gpt2", @ecosystem.install_command(@package)
  end

  test "install_command with version" do
    assert_equal "hf download openai-community/gpt2 --revision 0123456789abcdef0123456789abcdef01234567", @ecosystem.install_command(@package, @version)
  end

  test "purl" do
    assert_equal "pkg:huggingface/openai-community/gpt2", @ecosystem.purl(@package)
    assert Purl.parse(@ecosystem.purl(@package))
  end

  test "purl with version" do
    assert_equal "pkg:huggingface/openai-community/gpt2@0123456789abcdef0123456789abcdef01234567", @ecosystem.purl(@package, @version)
    assert Purl.parse(@ecosystem.purl(@package, @version))
  end

  test "all_package_names follows cursor pagination" do
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1")
      .to_return(
        status: 200,
        headers: { "Link" => "<https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page>; rel=\"next\"" },
        body: file_fixture("huggingface/models-page-1.json")
      )
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page")
      .to_return(status: 200, body: file_fixture("huggingface/models-page-2.json"))

    assert_equal ["openai-community/gpt2", "stabilityai/sdxl-turbo", "sentence-transformers/all-MiniLM-L6-v2"], @ecosystem.all_package_names
  end

  test "sync_missing_packages_async enqueues missing models across pages" do
    registry = Registry.create!(default: true, name: "Hugging Face discovery", url: "https://huggingface-discovery.example", ecosystem: "huggingface")
    registry.packages.create!(name: "openai-community/gpt2", ecosystem: "huggingface")
    ecosystem = Ecosystem::Huggingface.new(registry)
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1")
      .to_return(
        status: 200,
        headers: { "Link" => "<https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page>; rel=\"next\"" },
        body: file_fixture("huggingface/models-page-1.json")
      )
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page")
      .to_return(status: 200, body: file_fixture("huggingface/models-page-2.json"))
    SyncPackageWorker.expects(:perform_bulk).with([[registry.id, "stabilityai/sdxl-turbo"]])
    SyncPackageWorker.expects(:perform_bulk).with([[registry.id, "sentence-transformers/all-MiniLM-L6-v2"]])

    assert_equal 2, ecosystem.sync_missing_packages_async
    assert_equal "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page", registry.reload.metadata[Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY]
  end

  test "sync_missing_packages_async stops after MAX_PAGES_PER_SYNC pages" do
    registry = Registry.create!(default: true, name: "Hugging Face discovery cap", url: "https://huggingface-discovery-cap.example", ecosystem: "huggingface")
    ecosystem = Ecosystem::Huggingface.new(registry)
    stub_request(:get, %r{\Ahttps://huggingface\.co/api/models\?}).to_return do |request|
      page = request.uri.query_values["cursor"].to_i
      {
        status: 200,
        headers: { "Link" => "<https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=#{page + 1}>; rel=\"next\"" },
        body: [{ id: "org/model-#{page}" }].to_json
      }
    end
    SyncPackageWorker.stubs(:perform_bulk)

    assert_equal Ecosystem::Huggingface::MAX_PAGES_PER_SYNC, ecosystem.sync_missing_packages_async
    assert_requested :get, %r{huggingface\.co/api/models}, times: Ecosystem::Huggingface::MAX_PAGES_PER_SYNC
    assert_equal "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=#{Ecosystem::Huggingface::MAX_PAGES_PER_SYNC}", registry.reload.metadata[Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY]
  end

  test "sync_missing_packages_async keeps progress when a later page fails" do
    registry = Registry.create!(default: true, name: "Hugging Face discovery partial", url: "https://huggingface-discovery-partial.example", ecosystem: "huggingface")
    ecosystem = Ecosystem::Huggingface.new(registry)
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1")
      .to_return(
        status: 200,
        headers: { "Link" => "<https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page>; rel=\"next\"" },
        body: file_fixture("huggingface/models-page-1.json")
      )
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page").to_return(status: 503)
    SyncPackageWorker.expects(:perform_bulk).once

    assert_equal 2, ecosystem.sync_missing_packages_async
    assert_equal "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=next-page", registry.reload.metadata[Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY]
  end

  test "sync_missing_packages_async stays on the last page at the end of the catalogue" do
    registry = Registry.create!(
      default: true,
      name: "Hugging Face discovery end",
      url: "https://huggingface-discovery-end.example",
      ecosystem: "huggingface",
      metadata: { Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY => "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=last-page" }
    )
    ecosystem = Ecosystem::Huggingface.new(registry)
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=last-page")
      .to_return(status: 200, body: file_fixture("huggingface/models-page-2.json"))
    SyncPackageWorker.expects(:perform_bulk).with([
      [registry.id, "sentence-transformers/all-MiniLM-L6-v2"]
    ])

    assert_equal 1, ecosystem.sync_missing_packages_async
    assert_equal "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=last-page", registry.reload.metadata[Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY]
  end

  test "sync_missing_packages_async keeps its cursor when the API fails" do
    registry = Registry.create!(
      default: true,
      name: "Hugging Face discovery failure",
      url: "https://huggingface-discovery-failure.example",
      ecosystem: "huggingface",
      metadata: { Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY => "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=retry" }
    )
    ecosystem = Ecosystem::Huggingface.new(registry)
    stub_request(:get, "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=retry").to_return(status: 503)

    assert_equal 0, ecosystem.sync_missing_packages_async
    assert_equal "https://huggingface.co/api/models?limit=1000&sort=createdAt&direction=1&cursor=retry", registry.reload.metadata[Ecosystem::Huggingface::SYNC_MISSING_CURSOR_KEY]
  end

  test "recently_updated_package_names" do
    stub_request(:get, "https://huggingface.co/api/models?limit=300&sort=lastModified&direction=-1")
      .to_return(status: 200, body: file_fixture("huggingface/models-page-1.json"))

    assert_equal ["openai-community/gpt2", "stabilityai/sdxl-turbo"], @ecosystem.recently_updated_package_names
  end

  test "package_metadata" do
    stub_model_request

    metadata = @ecosystem.package_metadata(@package.name)

    assert_equal "openai-community/gpt2", metadata[:name]
    assert_equal "openai-community", metadata[:namespace]
    assert_nil metadata[:repository_url]
    assert_nil metadata[:description]
    assert_equal "mit", metadata[:licenses]
    assert_equal ["transformers", "pytorch", "license:mit", "text-generation"], metadata[:keywords_array]
    assert_equal 123456, metadata[:downloads]
    assert_equal "last-month", metadata[:downloads_period]
    assert_equal 420, metadata[:metadata][:likes]
    assert_equal false, metadata[:metadata][:gated]
    assert_equal({ "license" => "mit" }, metadata[:metadata][:card_data])
    assert_equal ["pytorch_model.bin"], metadata[:metadata][:files]
  end

  test "sync replaces NULs in widget text and sentence arrays without changing literal escapes" do
    @registry.save!
    model = {
      id: "example/widget", _id: "model-id", sha: "a" * 40,
      cardData: { license: "mit", widget: [
        { text: "café\u0000猫\u0000", example_title: "Sample" },
        { source_sentence: "a\u0000b", sentences: ["ok", "c\u0000d\u0000", "literal \\u0000"] },
        { text: "literal \\u0000" },
        { src: "image.png" }
      ] }
    }
    stub_request(:get, "https://huggingface.co/api/models/example/widget").to_return(body: model.to_json)

    package = @registry.sync_package(model[:id]).reload

    assert_equal "hf:model-id", package.metadata["normalized_name"]
    assert_equal model[:sha], package.versions.sole.number
    assert_equal({
      "license" => "mit",
      "widget" => [
        { "text" => "café\uFFFD猫\uFFFD", "example_title" => "Sample" },
        { "source_sentence" => "a\uFFFDb", "sentences" => ["ok", "c\uFFFDd\uFFFD", "literal \\u0000"] },
        { "text" => "literal \\u0000" },
        { "src" => "image.png" }
      ]
    }, package.metadata["card_data"])
  end

  test "sync replaces NULs in model card keys and tags" do
    @registry.save!
    model = {
      id: "example/keys", _id: "model-id", sha: "a" * 40,
      tags: ["a\u0000b", "license:mit\u0000"],
      cardData: { "extra\u0000key" => { "nested\u0000" => "value" } }
    }
    stub_request(:get, "https://huggingface.co/api/models/example/keys").to_return(body: model.to_json)

    package = @registry.sync_package(model[:id]).reload

    assert_equal({ "extra\uFFFDkey" => { "nested\uFFFD" => "value" } }, package.metadata["card_data"])
    assert_equal ["a\uFFFDb", "license:mit\uFFFD"], package.keywords_array
    assert_equal "mit\uFFFD", package.licenses
  end

  test "mapping replaces NULs throughout card data without modifying the response" do
    card = {
      "widget" => [{ "inputs" => { "values" => ["a\u0000b", nil, false, 42] } }],
      "notes" => "unchanged\u0000",
      "license" => "custom\u0000license"
    }
    model = { "id" => "example/widget", "cardData" => card }
    original = model.deep_dup

    mapped = @ecosystem.map_package_metadata(model)

    assert_equal original, model
    assert_equal "custom\uFFFDlicense", mapped[:licenses]
    assert_equal({
      "widget" => [{ "inputs" => { "values" => ["a\uFFFDb", nil, false, 42] } }],
      "notes" => "unchanged\uFFFD",
      "license" => "custom\uFFFDlicense"
    }, mapped[:metadata][:card_data])
  end

  test "sync stores the model ID separately from the name and revision and retains it across partial responses" do
    registry = Registry.create!(default: true, name: "huggingface.co", url: "https://huggingface.co", ecosystem: "huggingface")
    model = { id: "biohub/esmfold_v1", sha: "75a3841ee059df2bf4d56688166c8fb459ddd97a" }
    identifier = "6361644e19e7e4bf45733f2a"
    url = "https://huggingface.co/api/models/biohub/esmfold_v1"
    stub_request(:get, url).to_return(body: model.to_json)

    worker = SyncPackageWorker.new
    worker.perform(registry.id, model[:id], true)
    package = registry.packages.find_by!(name: model[:id])
    refute package.metadata.key?("huggingface_id")

    stub_request(:get, url).to_return(body: model.merge(_id: identifier).to_json)
    worker.perform(registry.id, model[:id], true)
    assert_equal identifier, package.reload.metadata.fetch("huggingface_id")

    stub_request(:get, url).to_return(body: model.merge(likes: 42).to_json)
    worker.perform(registry.id, model[:id], true)
    assert_equal identifier, package.reload.metadata.fetch("huggingface_id")
    assert_equal 42, package.metadata.fetch("likes")
    assert_equal model[:sha], package.versions.sole.number
  end

  test "a model transfer preserves the package, revisions and dependencies through the scheduled worker" do
    registry = @registry.tap(&:save!)
    old_name = "facebook/esmfold_v1"
    new_name = "biohub/esmfold_v1"
    identifier = "6361644e19e7e4bf45733f2a"
    original = sync_model(registry, old_name, identifier)
    revision = original.versions.sole
    dependency = revision.dependencies.sole
    redirect_model(old_name, new_name, identifier)

    SyncPackageByIdWorker.new.perform(registry.id, original.id)

    assert_equal new_name, original.reload.name
    assert_equal "biohub", original.namespace
    assert_equal identifier, original.metadata["huggingface_id"]
    assert_equal ["a" * 40, "b" * 40], original.versions.order(:number).pluck(:number)
    assert_equal dependency.id, revision.reload.dependencies.sole.id
    assert_equal original.id, registry.packages.sole.id
    assert_equal "pkg:huggingface/biohub/esmfold_v1", original.purl
  end

  test "syncing the new name first retains the original package and revision history" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "old/tool", "model-id")
    revision = original.versions.sole
    dependency = revision.dependencies.sole
    redirect_model(original.name, "new/tool", "model-id")

    SyncPackageWorker.new.perform(registry.id, "new/tool")
    assert_equal original.id, registry.packages.sole.id
    assert_equal "new/tool", original.reload.name
    assert_equal ["a" * 40, "b" * 40], original.versions.order(:number).pluck(:number)
    assert_equal dependency.id, revision.reload.dependencies.sole.id
  end

  test "backfilling a stored ID preserves revision history when the new name syncs first" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "old/tool", "model-id")
    original.update_columns(metadata: { huggingface_id: "model-id" }, updated_at: Time.utc(2026, 12, 15, 10))
    revision = original.versions.sole
    redirect_model(original.name, "new/tool", "model-id")

    assert_equal 1, registry.ecosystem_instance.backfill_normalized_names
    SyncPackageWorker.new.perform(registry.id, "new/tool")

    assert_equal original.id, registry.packages.sole.id
    assert_equal "new/tool", original.reload.name
    assert_equal ["a" * 40, "b" * 40], original.versions.order(:number).pluck(:number)
    assert_equal original.id, revision.reload.package_id
  end

  test "backfill handles tied timestamps, preserves metadata and skips existing keys" do
    registry = @registry.tap(&:save!)
    timestamp = Time.utc(2026, 12, 15, 10)
    packages = %w[first second third].map do |name|
      registry.packages.create!(name: name, ecosystem: "huggingface", updated_at: timestamp,
                                metadata: { huggingface_id: name, likes: 42 })
    end
    packages.last.update_columns(metadata: { huggingface_id: "third", normalized_name: "existing" })

    assert_equal 2, registry.ecosystem_instance.backfill_normalized_names(batch_size: 1)
    assert_equal 0, registry.ecosystem_instance.backfill_normalized_names
    assert_equal ["hf:first", "hf:second", "existing"], packages.map { |package| package.reload.metadata["normalized_name"] }
    assert_equal 42, packages.first.metadata["likes"]
    assert_equal timestamp, packages.first.updated_at
  end

  test "ambiguous model IDs cannot claim a new name" do
    registry = @registry.tap(&:save!)
    first = sync_model(registry, "first/tool", "duplicate")
    second = sync_model(registry, "second/tool", "different")
    second.update_columns(metadata: first.metadata)
    redirect_model(first.name, "new/tool", "duplicate")

    SyncPackageWorker.new.perform(registry.id, "new/tool", true)

    assert_equal [first.name, second.name], registry.packages.order(:id).pluck(:name)
    assert_equal [1, 1], [first.versions.count, second.versions.count]
  end

  test "a case-only rename keeps the package ID and is idempotent" do
    registry = @registry.tap(&:save!)
    old_name = "Comfy-Org/flux1-dev"
    new_name = "Comfy-Org/Flux-1-Dev"
    original = sync_model(registry, old_name, "model-id")
    redirect_model(old_name, new_name, "model-id")

    2.times { SyncPackageWorker.new.perform(registry.id, old_name, true) }

    assert_equal new_name, original.reload.name
    assert_equal 2, original.versions.count
    assert_equal original.id, registry.packages.sole.id
  end

  test "missing and conflicting IDs never transfer a model or attach unrelated revisions" do
    registry = @registry.tap(&:save!)
    [[nil, "incoming"], ["no-response-id", nil], ["original", "different"]].each_with_index do |(stored, incoming), i|
      old_name = "old/model#{i}"
      new_name = "new/model#{i}"
      original = sync_model(registry, old_name, stored)
      original.update_columns(last_synced_at: 2.months.ago)
      before = original.attributes.except("last_synced_at", "last_status_checked_at")
      redirect_model(old_name, new_name, incoming)

      SyncPackageWorker.new.perform(registry.id, old_name, true)
      refute Package.active.outdated.exists?(original.id)
      UpdateVersionsWorker.new.perform(original.id)
      SyncPackageByIdWorker.new.perform(registry.id, original.id)

      assert_equal before, original.reload.attributes.except("last_synced_at", "last_status_checked_at")
      assert_equal "a" * 40, original.versions.sole.number
      refute registry.packages.exists?(name: new_name)
    end
  end

  test "a reused name cannot replace an existing model ID" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "owner/tool", "first")
    before = original.attributes.except("last_synced_at")
    stub_request(:get, "https://huggingface.co/api/models/owner/tool")
      .to_return(body: { id: original.name, _id: "second", sha: "b" * 40 }.to_json)

    SyncPackageWorker.new.perform(registry.id, original.name, true)
    UpdateVersionsWorker.new.perform(original.id)

    assert_equal before, original.reload.attributes.except("last_synced_at")
    assert_equal "a" * 40, original.versions.sole.number
  end

  test "a redirect can backfill the ID of a destination without an old package" do
    registry = @registry.tap(&:save!)
    target = sync_model(registry, "new/tool", nil)
    redirect_model("old/tool", target.name, "incoming")

    SyncPackageWorker.new.perform(registry.id, "old/tool", true)

    assert_equal target.id, registry.packages.sole.id
    assert_equal "incoming", target.reload.metadata["huggingface_id"]
    assert_equal 2, target.versions.count
  end

  test "a redirected status check leaves the model eligible for sync without changing its identity" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "first/tool", "first")
    original.update_columns(last_synced_at: 2.months.ago, last_status_checked_at: nil)
    before = original.reload.attributes.except("last_status_checked_at")
    redirect_model(original.name, "second/tool", "second")

    CheckPackageStatusWorker.new.perform(registry.id, original.id)

    assert Package.active.outdated.exists?(original.id)
    assert_operator original.reload.last_status_checked_at, :>, 1.minute.ago
    assert_equal before, original.attributes.except("last_status_checked_at")
  end

  test "an occupied destination preserves both packages and advances only the source cooldown" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "first/tool", "same-id")
    target = sync_model(registry, "second/tool", "different")
    target.update_columns(metadata: original.metadata)
    original.update_columns(last_synced_at: 2.months.ago)
    before = [original.attributes.except("last_synced_at"), target.attributes]
    redirect_model(original.name, target.name, "same-id")

    SyncPackageWorker.new.perform(registry.id, original.name, true)

    refute Package.active.outdated.exists?(original.id)
    assert_equal before, [original.reload.attributes.except("last_synced_at"), target.reload.attributes]
    assert_equal [1, 1], [original.versions.count, target.versions.count]
  end

  test "access failures do not rename or delete a model" do
    registry = @registry.tap(&:save!)
    original = sync_model(registry, "owner/tool", "first")
    revision = original.versions.sole
    [401, 404].each do |status|
      stub_request(:get, "https://huggingface.co/api/models/owner/tool").to_return(status: status)
      SyncPackageWorker.new.perform(registry.id, original.name, true)
      assert_equal "owner/tool", original.reload.name
      assert_equal revision.id, original.versions.sole.id
    end
  end

  def sync_model(registry, name, identifier)
    model = { id: name, _id: identifier, sha: "a" * 40, tags: ["base_model:example/base"] }
    stub_request(:get, "https://huggingface.co/api/models/#{name}").to_return(body: model.compact.to_json)
    SyncPackageWorker.new.perform(registry.id, name, true)
    registry.packages.find_by!(name: name)
  end

  def redirect_model(old_name, new_name, identifier)
    url = "https://huggingface.co/api/models/#{new_name}"
    stub_request(:get, "https://huggingface.co/api/models/#{old_name}").to_return(status: 307, headers: { "Location" => url })
    stub_request(:get, url).to_return(body: { id: new_name, _id: identifier, sha: "b" * 40 }.compact.to_json)
  end

  test "sync_package records base models as dependencies of the current revision" do
    registry = Registry.create!(default: true, name: "Hugging Face deps", url: "https://huggingface.co", ecosystem: "huggingface")
    stub_request(:get, "https://huggingface.co/api/models/unsloth/Qwen3-8B-GGUF")
      .to_return(status: 200, body: {
        id: "unsloth/Qwen3-8B-GGUF",
        sha: "a6adef130ffb23ddaf1a62fec9dced968c9bc482",
        tags: ["gguf", "base_model:Qwen/Qwen3-8B", "base_model:quantized:Qwen/Qwen3-8B", "base_model:Qwen/Qwen3-8B-Base"]
      }.to_json)

    package = registry.sync_package("unsloth/Qwen3-8B-GGUF")

    deps = package.versions.find_by!(number: "a6adef130ffb23ddaf1a62fec9dced968c9bc482").dependencies.order(:package_name)
    assert_equal [["Qwen/Qwen3-8B", "quantized"], ["Qwen/Qwen3-8B-Base", "base_model"]], deps.pluck(:package_name, :kind)
    assert deps.all? { |dep| dep.ecosystem == "huggingface" && dep.requirements == "*" }
  end

  test "versions_metadata uses the model revision without treating it as an integrity hash" do
    stub_model_request

    metadata = @ecosystem.package_metadata(@package.name)
    versions = @ecosystem.versions_metadata(metadata)

    assert_equal [{
      number: "0123456789abcdef0123456789abcdef01234567",
      published_at: "2026-08-19T12:34:56.000Z",
      metadata: {
        revision: "0123456789abcdef0123456789abcdef01234567",
        created_at: "2022-11-23T17:29:44.000Z",
        last_modified: "2026-08-19T12:34:56.000Z"
      }
    }], versions
  end

  test "a stale model sync makes one request and a later status check fetches fresh data" do
    @registry.save!
    package = @registry.packages.create!(name: @package.name, ecosystem: "huggingface", status: "active", last_synced_at: 2.months.ago)
    request = stub_model_request

    SyncPackageByIdWorker.new.perform(@registry.id, package.id)

    assert_requested request, times: 1
    assert_equal @version.number, package.reload.versions.sole.number
    assert_equal "active", package.read_attribute(:status)

    stub_request(:get, "https://huggingface.co/api/models/#{package.name}").to_return(status: 404)
    CheckPackageStatusWorker.new.perform(@registry.id, package.id)
    assert_equal "removed", package.reload.status
  end

  test "outdated model refreshes leave capacity for recent syncs" do
    @registry.rate_limit = 3
    @registry.save!
    6.times do |i|
      @registry.packages.create!(name: "owner/model-#{i}", ecosystem: "huggingface", status: "active", last_synced_at: 2.months.ago)
    end

    @registry.stubs(:pending_package_syncs).returns([2, 0])
    SyncPackageByIdWorker.clear
    SyncPackageWorker.clear
    freeze_time do
      @registry.sync_one_percent_of_packages(period: 2.seconds)
      jobs = SyncPackageByIdWorker.jobs
      assert_equal [0, 0.5, 1, 1.5], jobs.map { |job| job['at'] - Time.current.to_f }
      assert_equal ['low'], jobs.pluck('queue').uniq
    end

    names = 6.times.map { |i| "owner/new-#{i}" }
    @registry.sync_packages_async(names, period: 2.seconds)
    assert_equal names.map { |name| [@registry.id, name] }, SyncPackageWorker.jobs.pluck('args')
    assert SyncPackageWorker.jobs.all? { |job| job['queue'] == 'critical' && !job['at'] }
  ensure
    SyncPackageByIdWorker.clear
    SyncPackageWorker.clear
  end

  test "a rate limited detail request fails the job and the model can be synced on retry" do
    @registry.save!
    url = "https://huggingface.co/api/models/#{@package.name}"
    stub_request(:get, url).to_return(status: 429, headers: { "Retry-After" => "60" })
      .then.to_return(status: 200, body: file_fixture("huggingface/openai-community-gpt2.json"))

    worker = SyncPackageWorker.new
    error = assert_raises(Ecosystem::Huggingface::RetryableError) { worker.perform(@registry.id, @package.name) }
    assert_match(/429/, error.message)
    config = YAML.load_file(Rails.root.join("config/appsignal.yml"))
    assert_includes config.fetch("production").fetch("ignore_errors"), error.class.name
    assert_empty @registry.packages

    worker.perform(@registry.id, @package.name)
    assert_equal ["0123456789abcdef0123456789abcdef01234567"], @registry.packages.find_by!(name: @package.name).versions.pluck(:number)
  end

  test "transient failures are not cached as missing model metadata" do
    url = "https://huggingface.co/api/models/#{@package.name}"
    stub_request(:get, url).to_return(status: 503)
    assert_raises(Ecosystem::Huggingface::RetryableError) { @ecosystem.package_metadata(@package.name) }

    stub_model_request
    assert_equal @package.name, @ecosystem.package_metadata(@package.name)[:name]
  end

  test "an exhausted connection failure is retryable but a missing model is not" do
    @ecosystem.stubs(:request).raises(Faraday::ConnectionFailed.new("connection refused"))
    assert_raises(Faraday::ConnectionFailed) { @ecosystem.package_metadata(@package.name) }
    assert_equal false, @ecosystem.check_status(@package)

    @ecosystem.unstub(:request)
    stub_request(:get, "https://huggingface.co/api/models/#{@package.name}").to_return(status: 404)
    assert_equal false, @ecosystem.package_metadata(@package.name)
  end

  test "check_status returns removed for a missing model" do
    stub_request(:get, "https://huggingface.co/api/models/openai-community/gpt2").to_return(status: 404)

    assert_equal "removed", @ecosystem.check_status(@package)
  end

  test "check_status returns removed for the 401 anonymous requests get for missing models" do
    stub_request(:get, "https://huggingface.co/api/models/openai-community/gpt2")
      .to_return(status: 401, body: { error: "Invalid username or password." }.to_json)

    assert_equal "removed", @ecosystem.check_status(@package)
  end

  test "requests send HF_TOKEN as a bearer token" do
    ENV.stubs(:[]).returns(nil)
    ENV.stubs(:[]).with("HF_TOKEN").returns("hf_test")
    stub_request(:get, "https://huggingface.co/api/models/openai-community/gpt2")
      .with(headers: { "Authorization" => "Bearer hf_test" })
      .to_return(status: 200, body: file_fixture("huggingface/openai-community-gpt2.json"))

    assert_equal "openai-community/gpt2", @ecosystem.package_metadata(@package.name)[:name]
  end

  test "requests omit the token for other hosts" do
    ENV.stubs(:[]).returns(nil)
    ENV.stubs(:[]).with("HF_TOKEN").returns("hf_test")
    stub_request(:get, "https://example.com/models").to_return(status: 200, body: "[]")

    @ecosystem.request("https://example.com/models")

    assert_requested(:get, "https://example.com/models") { |req| !req.headers.key?("Authorization") }
  end

  test "check_status does not mark a model removed when the API errors" do
    stub_request(:get, "https://huggingface.co/api/models/openai-community/gpt2").to_return(status: 503)

    assert_equal false, @ecosystem.check_status(@package)
  end

  private

  def stub_model_request
    stub_request(:get, "https://huggingface.co/api/models/openai-community/gpt2")
      .to_return(status: 200, body: file_fixture("huggingface/openai-community-gpt2.json"))
  end
end
