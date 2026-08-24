class Version < ApplicationRecord
  include EcosystemsApiClient
  include VersionAdvisories
  
  validates_presence_of :package_id, :number
  validates_uniqueness_of :number, scope: :package_id, case_sensitive: false

  belongs_to :package
  belongs_to :registry, optional: true
  counter_culture :package
  has_many :dependencies, dependent: :delete_all
  has_many :runtime_dependencies, -> { where kind: %w[runtime normal] }, class_name: "Dependency"
  has_many :artifacts, dependent: :delete_all

  def self.preload_recent_packages(versions)
    ActiveRecord::Associations::Preloader.new(
      records: versions,
      associations: :package,
      scope: Package.for_version_response(recent_tag_projection(versions)).readonly.preload(:registry)
    ).call
    preload_repository_tags(versions)
  end

  def self.preload_repository_tags(versions)
    return unless ENV["SHARED_VERSION_TAGS"] == "true"

    linked = versions.select { |v| v.number && v.package.tag_repository_id }
    pairs = linked.map { |v| [v.package.tag_repository_id, v.number.delete_prefix("v")] }.uniq
    tags = Tag.for_versions(pairs)
    linked.map(&:package).uniq.each { |package| package.recent_tags = tags.fetch(package.tag_repository_id, []) }
  end

  def self.recent_tag_projection(versions)
    names = versions.group_by(&:package_id).transform_values do |releases|
      releases.flat_map do |release|
        number = release.number.to_s.delete_prefix("v")
        number.start_with?("v") ? [release.number] : [number, "v#{number}"]
      end
    end
    # Preserve repository order when both 1.0 and v1.0 match the same release.
    Arel.sql(<<~SQL, JSON.generate(names))
      (SELECT json_agg(tag ORDER BY position)
       FROM (SELECT packages.repo_metadata -> 'tags' AS tags, ?::jsonb -> packages.id::text AS names OFFSET 0) repo
       CROSS JOIN LATERAL json_array_elements(CASE WHEN json_typeof(tags) = 'array' THEN tags END)
         WITH ORDINALITY AS entries(tag, position)
       WHERE jsonb_exists(repo.names, tag ->> 'name')
      )
    SQL
  end

  def self.sortable_columns
    {
      'published_at' => 'published_at',
      'created_at' => 'created_at',
      'updated_at' => 'updated_at',
      'number' => 'number',
    }
  end

  scope :created_after, ->(created_at) { where('created_at > ?', created_at) }
  scope :published_after, ->(published_at) { where('published_at > ?', published_at) }
  scope :published_before, ->(published_at) { where('published_at < ?', published_at) }
  scope :updated_after, ->(updated_at) { where('updated_at > ?', updated_at) }
  scope :created_before, ->(created_at) { where('created_at < ?', created_at) }
  scope :updated_before, ->(updated_at) { where('updated_at < ?', updated_at) }

  scope :active, -> { where(status: nil) }

  def immutable
    metadata['immutable'] if metadata.is_a?(Hash)
  end

  # nil when the registry reported no license for this version
  def normalized_licenses
    LicenseNormalization.normalize(licenses) if licenses.present?
  end

  def license_expression
    LicenseNormalization.expression(licenses, multiple: package&.multiple_licenses_operator)
  end

  def opam_archived?
    package&.ecosystem == 'opam' && metadata&.dig('archived') == true
  end

  def self.normalize_integrity(params)
    integrity = params[:integrity]

    if integrity.blank?
      if params[:sha256].present?
        integrity = "sha256-#{params[:sha256].to_s.downcase}"
      elsif params[:sha1].present?
        integrity = "sha1-#{params[:sha1].to_s.downcase}"
      elsif params[:sha512].present?
        integrity = "sha512-#{params[:sha512].to_s.downcase}"
      end
    end

    return if integrity.blank?

    integrity = integrity.to_s

    if integrity.match?(/\A[a-fA-F0-9]+\z/)
      integrity = integrity.downcase

      if integrity.length == 64
        "sha256-#{integrity}"
      elsif integrity.length == 40
        "sha1-#{integrity}"
      elsif integrity.length == 128
        "sha512-#{integrity}"
      else
        integrity
      end
    else
      integrity.sub(/\A(sha256|sha1|sha512)[-:=](.+)\z/i) do
        digest = Regexp.last_match(2)
        digest = digest.downcase if digest.match?(/\A[a-fA-F0-9]+\z/)

        "#{Regexp.last_match(1).downcase}-#{digest}"
      end
    end
  end

  def sync_artifacts(artifacts_metadata)
    return if artifacts_metadata.nil?

    now = Time.current
    rows = artifacts_metadata.map do |artifact_metadata|
      artifact_metadata = artifact_metadata.with_indifferent_access
      attributes = Artifact::SYNC_ATTRIBUTES.index_with { |attribute| artifact_metadata[attribute] }
      raise ArgumentError, 'Artifact identifier is required' if attributes[:identifier].blank?

      attributes.merge(version_id: id, created_at: now, updated_at: now)
    end
    rows = rows.index_by { |row| row[:identifier] }.values

    Artifact.transaction do
      identifiers = rows.pluck(:identifier)
      missing_artifacts = artifacts.where.not(status: 'removed').or(artifacts.where(status: nil))
      missing_artifacts = missing_artifacts.where.not(identifier: identifiers) if identifiers.any?
      missing_artifacts.update_all(status: 'removed', updated_at: now)

      if rows.any?
        Artifact.upsert_all(
          rows,
          unique_by: [:version_id, :identifier],
          update_only: Artifact::SYNC_ATTRIBUTES - [:identifier]
        )
      end
    end
  end

  def to_param
    number.gsub(/(\r\n|\n)/, "%0A")
  end

  def download_url
    package.registry.ecosystem_instance.download_url(package, self)
  end

  def install_command
    package.registry.ecosystem_instance.install_command(package, self)
  end

  def registry_url
    package.registry.ecosystem_instance.registry_url(package, self)
  end

  def documentation_url
    package.registry.ecosystem_instance.documentation_url(package, self)
  end

  def published_at
    @published_at ||= read_attribute(:published_at).presence || created_at
  end

  def registry_published_at
    read_attribute(:published_at)
  end

  def archive_list
    return [] unless download_url.present?

    begin
      ecosystems_api_get(archive_list_url) || []
    rescue
      []
    end
  end

  def archive_contents(path)
    return {} unless download_url.present?

    begin
      ecosystems_api_get(archive_contents_url(path)) || {}
    rescue
      {}
    end
  end

  def archive_list_url
    "https://archives.ecosyste.ms/api/v1/archives/list?url=#{CGI.escape(download_url)}"
  end

  def archive_contents_url(path)
    "https://archives.ecosyste.ms/api/v1/archives/contents?url=#{CGI.escape(download_url)}&path=#{path}"
  end

  def archive_basename
    File.basename(download_url)
  end

  def <=>(other)
    if package&.ecosystem == 'opam'
      return Ecosystem::Opam.compare_versions(other.number, number)
    end

    if valid_number? && Vers.valid?(other.number, version_scheme)
      comparison = Vers.compare_with_scheme(other.number, number, version_scheme)
      return comparison unless comparison.zero?
    end

    compare_by_published_at_and_number(other)
  rescue ArgumentError
    compare_by_published_at_and_number(other)
  end

  def compare_by_published_at_and_number(other)
    comparison = (other.published_at || Time.at(0)) <=> (published_at || Time.at(0))
    return comparison unless comparison.zero?

    other.number.to_s <=> number.to_s
  end

  def related_versions
    @related_versions ||= package.try(:versions).try(:sort)
  end

  def version_index
    related_versions.index(self)
  end

  def next_version
    related_versions[version_index - 1]
  end

  def previous_version
    related_versions[version_index + 1]
  end

  def to_s
    number
  end

  def update_integrity_async
    return if integrity.present?
    return if download_url.blank?
    UpdateIntegrityWorker.perform_async(id)
  end

  def update_integrity
    return if integrity.present?
    return if download_url.blank?

    update(integrity: calculate_integrity['sri'])
  end

  def check_integrity
    return if integrity.blank?
    return if download_url.blank?

    calculate_integrity['sri'] == integrity
  end

  def calculate_integrity
    begin
      ecosystems_api_get(digest_url) || {}
    rescue
      {}
    end
  end

  def purl
    package.registry.ecosystem_instance.purl(package, self)
  end

  LIVE_EVENT_ATTRS = [:id, :number, :published_at, :licenses, :integrity, :status, :metadata,
                      :created_at, :updated_at, :latest].freeze
  LIVE_EVENT_METHODS = [:download_url, :registry_url, :documentation_url, :install_command,
                        :purl, :related_tag].freeze

  def as_live_event_json
    as_json(only: LIVE_EVENT_ATTRS, methods: LIVE_EVENT_METHODS)
  end

  def digest_url
    "https://digest.ecosyste.ms/digest?url=#{CGI.escape(download_url)}&encoding=hex&algorithm=sha256" # TODO encoding and algorithm should come from ecosystem_instance
  end

  def diff_url(other_version)
    if [other_version, self].sort.first == self
      url_1 = CGI.escape(other_version.download_url)
      url_2 = CGI.escape(download_url)
    else
      url_1 = CGI.escape(download_url)
      url_2 = CGI.escape(other_version.download_url)
    end
    "https://diff.ecosyste.ms/diff?url_1=#{url_1}&url_2=#{url_2}"
  end

  def compare_url
    return unless related_tag && related_tag['download_url'].present?
    return unless download_url.present?
    return if related_tag['download_url'] == download_url
    "https://diff.ecosyste.ms/diff?url_1=#{download_url}&url_2=#{related_tag['download_url']}"
  end

  def related_tag
    target = number&.delete_prefix('v')
    package.each_version_tag { |tag_number, tag| return tag if tag_number == target }
    nil
  end

  def valid_number?
    return @valid_number if defined?(@valid_number)

    @valid_number = Vers.valid?(number, version_scheme)
  end

  def stable?
    return !prerelease? if package&.ecosystem == 'opam'
    valid_number? && !prerelease?
  end

  def prerelease?
    return number.include?('~') if package&.ecosystem == 'opam'
    Vers.prerelease?(number, version_scheme)
  end

  def version_scheme
    @version_scheme ||= package.registry.ecosystem_instance.version_scheme
  end

end
