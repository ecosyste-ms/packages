
require "test_helper"

class MavenTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    @ecosystem = Ecosystem::Maven.new(@registry)
    stub_request(:get, /\.jar\.sha1$/).to_return(status: 404, body: '')
    @package = Package.new(ecosystem: 'maven', name: 'dev.zio:zio-aws-autoscaling_3')
    @version = @package.versions.build(number: '5.17.224.2')
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, "https://central.sonatype.com/artifact/dev.zio/zio-aws-autoscaling_3/"
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, "https://central.sonatype.com/artifact/dev.zio/zio-aws-autoscaling_3/5.17.224.2"
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.224.2/zio-aws-autoscaling_3-5.17.224.2.jar"
  end

  test 'download_url uses the recorded packaging extension' do
    aar_version = @package.versions.build(number: '6.7.1', metadata: { 'packaging' => 'aar' })
    assert_equal "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/6.7.1/zio-aws-autoscaling_3-6.7.1.aar", @ecosystem.download_url(@package, aar_version)

    pom_version = @package.versions.build(number: '7.0.9', metadata: { 'packaging' => 'pom' })
    assert_equal "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/7.0.9/zio-aws-autoscaling_3-7.0.9.pom", @ecosystem.download_url(@package, pom_version)
  end

  test 'download_url falls back to jar for jar-like or unknown packaging' do
    bundle_version = @package.versions.build(number: '1.0.0', metadata: { 'packaging' => 'bundle' })
    assert_equal "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/1.0.0/zio-aws-autoscaling_3-1.0.0.jar", @ecosystem.download_url(@package, bundle_version)

    unknown_version = @package.versions.build(number: '1.0.0', metadata: { 'packaging' => 'dotnet-clr' })
    assert_equal "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/1.0.0/zio-aws-autoscaling_3-1.0.0.jar", @ecosystem.download_url(@package, unknown_version)
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "https://appdoc.app/artifact/dev.zio/zio-aws-autoscaling_3/"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "https://appdoc.app/artifact/dev.zio/zio-aws-autoscaling_3/5.17.224.2"
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_nil install_command
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_nil install_command
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/maven-metadata.xml"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:maven/dev.zio/zio-aws-autoscaling_3'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:maven/dev.zio/zio-aws-autoscaling_3@5.17.224.2'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://repo1.maven.org/maven2/archetype-catalog.xml")
      .to_return({ status: 200, body: file_fixture('maven/archetype-catalog.xml') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 1
    assert_equal all_package_names.last, 'am.ik.archetype:elm-spring-boot-blank-archetype'
  end

  test 'recently_updated_package_names pages through the Sonatype feed' do
    sonatype = "https://central.sonatype.com/api/internal/browse/components?repository=maven-central"
    stub_request(:post, sonatype)
      .with(body: { size: 20, page: 0, sortField: 'publishedDate', sortDirection: 'desc' }.to_json)
      .to_return(status: 200, body: { components: [{ id: 'pkg:maven/com.bucket4j/bucket4j_jdk17-core' }, { id: 'pkg:maven/com.bucket4j/bucket4j_jdk17-jcache' }] }.to_json)
    stub_request(:post, sonatype)
      .with(body: { size: 20, page: 1, sortField: 'publishedDate', sortDirection: 'desc' }.to_json)
      .to_return(status: 200, body: { components: [{ id: 'pkg:maven/net.serenity-bdd/serenity-core' }] }.to_json)
    stub_request(:post, sonatype)
      .with(body: { size: 20, page: 2, sortField: 'publishedDate', sortDirection: 'desc' }.to_json)
      .to_return(status: 200, body: { components: [] }.to_json)

    assert_equal ['com.bucket4j:bucket4j_jdk17-core', 'com.bucket4j:bucket4j_jdk17-jcache', 'net.serenity-bdd:serenity-core'], @ecosystem.recently_updated_package_names
    assert_not_requested :post, sonatype, body: { size: 20, page: 3, sortField: 'publishedDate', sortDirection: 'desc' }.to_json
    assert_not_requested :get, "https://maven.libraries.io/mavenCentral/recent"
  end

  test 'recently_updated_package_names keeps earlier Sonatype pages when a later one fails' do
    sonatype = "https://central.sonatype.com/api/internal/browse/components?repository=maven-central"
    stub_request(:post, sonatype)
      .with(body: { size: 20, page: 0, sortField: 'publishedDate', sortDirection: 'desc' }.to_json)
      .to_return(status: 200, body: { components: [{ id: 'pkg:maven/com.bucket4j/bucket4j_jdk17-core' }] }.to_json)
    stub_request(:post, sonatype)
      .with(body: { size: 20, page: 1, sortField: 'publishedDate', sortDirection: 'desc' }.to_json)
      .to_return(status: 200, body: 'not json')

    assert_equal ['com.bucket4j:bucket4j_jdk17-core'], @ecosystem.recently_updated_package_names
  end

  test 'package_metadata' do
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/maven-metadata.xml")
      .to_return({ status: 200, body: file_fixture('maven/maven-metadata.xml') })
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    package_metadata = @ecosystem.package_metadata('dev.zio:zio-aws-autoscaling_3')

    assert_equal package_metadata[:name], "dev.zio:zio-aws-autoscaling_3"
    assert_equal package_metadata[:description], "Low-level AWS wrapper for ZIO"
    assert_equal package_metadata[:homepage], "https://github.com/zio/zio-aws"
    assert_equal package_metadata[:licenses], "APL2"
    assert_equal package_metadata[:repository_url], "https://github.com/zio/zio-aws"
    assert_nil package_metadata[:keywords_array]
    assert_equal package_metadata[:namespace], "dev.zio"
  end

  test 'versions_metadata' do # skip: requires ENABLE_MAVEN_EFFECTIVE_POM
    skip unless ENV['ENABLE_MAVEN_EFFECTIVE_POM'] == 'true'
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/maven-metadata.xml")
      .to_return({ status: 200, body: file_fixture('maven/maven-metadata.xml') })
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.102.7/zio-aws-autoscaling_3-5.17.102.7.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.102.7.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    package_metadata = @ecosystem.package_metadata('dev.zio:zio-aws-autoscaling_3')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [
      {:number=>"5.17.225.2", :published_at=>"2022-07-12 12:10:25 +0000", :licenses=>"APL2",
       :metadata=>{:properties=>{}, :java_version=>nil, :maven_compiler_source=>nil, :maven_compiler_target=>nil, :maven_compiler_release=>nil, :repositories=>["https://repo.maven.apache.org/maven2"], :distribution_repositories=>[]}},
      {:number=>"5.17.102.7", :published_at=>"2022-07-12 12:10:25 +0000", :licenses=>"APL2",
       :metadata=>{:properties=>{}, :java_version=>nil, :maven_compiler_source=>nil, :maven_compiler_target=>nil, :maven_compiler_release=>nil, :repositories=>["https://repo.maven.apache.org/maven2"], :distribution_repositories=>[]}},
    ]
  end

  test 'dependencies_metadata' do # skip: requires ENABLE_MAVEN_EFFECTIVE_POM
    skip unless ENV['ENABLE_MAVEN_EFFECTIVE_POM'] == 'true'
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })

    dependencies_metadata = @ecosystem.dependencies_metadata('dev.zio:zio-aws-autoscaling_3', '5.17.225.2', {})

    assert_equal [
      {:package_name=>"dev.zio:zio-aws-core_3", :requirements=>"5.17.225.2", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"org.scala-lang:scala3-library_3", :requirements=>"3.1.3", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"software.amazon.awssdk:autoscaling", :requirements=>"2.17.225", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"dev.zio:zio_3", :requirements=>"2.0.0", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"dev.zio:zio-streams_3", :requirements=>"2.0.0", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"dev.zio:zio-mock_3", :requirements=>"1.0.0-RC8", :kind=>"compile", :ecosystem=>"maven"}
    ], dependencies_metadata
  end

  test 'versions_metadata includes Java version metadata for Quarkus' do # skip: requires ENABLE_MAVEN_EFFECTIVE_POM
    skip unless ENV['ENABLE_MAVEN_EFFECTIVE_POM'] == 'true'
    # Use the Quarkus parent POM fixture which has Java 11 configuration
    stub_request(:get, "https://repo1.maven.org/maven2/io/quarkus/quarkus-parent/maven-metadata.xml")
      .to_return({ status: 200, body: '<metadata><versioning><versions><version>3.2.0.Final</version></versions></versioning></metadata>' })
    stub_request(:get, "https://repo1.maven.org/maven2/io/quarkus/quarkus-parent/3.2.0.Final/quarkus-parent-3.2.0.Final.pom")
      .to_return({ status: 200, body: file_fixture('maven/quarkus-parent-3.2.0.Final.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    
    package_metadata = @ecosystem.package_metadata('io.quarkus:quarkus-parent')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    assert_equal first_version[:metadata][:java_version], "11"
    assert_equal first_version[:metadata][:maven_compiler_release], "11"
    assert_equal first_version[:metadata][:maven_compiler_source], "11"
    assert_equal first_version[:metadata][:maven_compiler_target], "11"
    assert first_version[:metadata][:properties].key?("maven.compiler.release")
    assert_equal first_version[:metadata][:properties]["maven.compiler.release"], "11"
  end

  test 'versions_metadata includes Java version metadata for Maven Compiler Plugin' do
    # Use the Maven Compiler Plugin POM fixture which has Java 8 configuration
    stub_request(:get, "https://repo1.maven.org/maven2/org/apache/maven/plugins/maven-compiler-plugin/maven-metadata.xml")
      .to_return({ status: 200, body: '<metadata><versioning><versions><version>3.11.0</version></versions></versioning></metadata>' })
    stub_request(:get, "https://repo1.maven.org/maven2/org/apache/maven/plugins/maven-compiler-plugin/3.11.0/maven-compiler-plugin-3.11.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/maven-compiler-plugin-3.11.0.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    
    package_metadata = @ecosystem.package_metadata('org.apache.maven.plugins:maven-compiler-plugin')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    # This one has javaVersion property which takes precedence
    assert_equal first_version[:metadata][:java_version], "8"
    assert_equal first_version[:metadata][:maven_compiler_source], "1.8"
    assert_equal first_version[:metadata][:maven_compiler_target], "1.8"
    assert first_version[:metadata][:properties].key?("javaVersion")
    assert_equal first_version[:metadata][:properties]["javaVersion"], "8"
  end

  test 'versions_metadata includes Java 17 version metadata' do # skip: requires ENABLE_MAVEN_EFFECTIVE_POM
    skip unless ENV['ENABLE_MAVEN_EFFECTIVE_POM'] == 'true'
    # Use the Java 17 example POM fixture
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/java17-example/maven-metadata.xml")
      .to_return({ status: 200, body: '<metadata><versioning><versions><version>1.0.0</version></versions></versioning></metadata>' })
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/java17-example/1.0.0/java17-example-1.0.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/java17-example.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    
    package_metadata = @ecosystem.package_metadata('com.example:java17-example')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    assert_equal first_version[:metadata][:java_version], "17"
    assert_equal first_version[:metadata][:maven_compiler_release], "17"
    assert first_version[:metadata][:properties].key?("java.version")
    assert_equal first_version[:metadata][:properties]["java.version"], "17"
  end

  test 'non_maven_central_registry_url' do
    jboss_registry = Registry.new(default: true, name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven')
    jboss_ecosystem = Ecosystem::Maven.new(jboss_registry)
    
    registry_url = jboss_ecosystem.registry_url(@package)
    assert_equal registry_url, "https://repository.jboss.org/nexus/content/repositories/releases/dev/zio/zio-aws-autoscaling_3/"
  end

  test 'non_maven_central_registry_url_with_version' do
    jboss_registry = Registry.new(default: true, name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven')
    jboss_ecosystem = Ecosystem::Maven.new(jboss_registry)
    
    registry_url = jboss_ecosystem.registry_url(@package, @version)
    assert_equal registry_url, "https://repository.jboss.org/nexus/content/repositories/releases/dev/zio/zio-aws-autoscaling_3/5.17.224.2/"
  end

  test 'jboss_all_package_names_with_archetype_catalog' do
    jboss_registry = Registry.new(default: true, name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })
    jboss_ecosystem = Ecosystem::Maven.new(jboss_registry)
    
    # Mock JBoss archetype-catalog.xml
    stub_request(:get, "https://repository.jboss.org/nexus/content/repositories/releases/archetype-catalog.xml")
      .to_return({ status: 200, body: file_fixture('maven/archetype-catalog.xml') })
    
    all_package_names = jboss_ecosystem.all_package_names
    assert_equal all_package_names.length, 1
    assert_equal all_package_names.last, 'am.ik.archetype:elm-spring-boot-blank-archetype'
  end


  test 'recently_updated_package_names_for_non_maven_central' do
    jboss_registry = Registry.new(default: true, name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })
    jboss_ecosystem = Ecosystem::Maven.new(jboss_registry)
    
    # Mock JBoss archetype-catalog.xml (empty)
    stub_request(:get, "https://repository.jboss.org/nexus/content/repositories/releases/archetype-catalog.xml")
      .with(headers: { 'Expect' => '', 'User-Agent' => 'packages.ecosyste.ms' })
      .to_return({ status: 200, body: '<archetype-catalog><archetypes></archetypes></archetype-catalog>' })
    
    # Non-central registries with empty archetype catalog return empty array
    recent_packages = jboss_ecosystem.recently_updated_package_names
    assert_equal recent_packages, []
  end

  test 'recent archetypes are matched by registry, package name and version' do
    registry = Registry.create!(name: 'catalog', url: 'https://catalog.example.org', ecosystem: 'maven',
                                metadata: { 'archetype_catalog' => true })
    other = Registry.create!(name: 'other', url: 'https://other.example.org', ecosystem: 'maven')
    registry.packages.create!(name: 'org.example:current', ecosystem: 'maven').versions.create!(number: '1')
    registry.packages.create!(name: 'org.example:updated', ecosystem: 'maven').versions.create!(number: '2')
    other.packages.create!(name: 'org.example:updated', ecosystem: 'maven').versions.create!(number: '1')

    entries = %w[current updated new].map do |artifact|
      "<archetype><groupId>org.example</groupId><artifactId>#{artifact}</artifactId><version>1</version></archetype>"
    end
    stub_request(:get, "#{registry.url}/archetype-catalog.xml")
      .to_return(body: "<archetype-catalog><archetypes>#{entries.join}</archetypes></archetype-catalog>")

    assert_equal %w[org.example:updated org.example:new], registry.recently_updated_package_names
  end

  test 'apache_all_package_names_with_archetype_catalog' do
    apache_registry = Registry.new(default: true, name: 'repository.apache.org-releases', url: 'https://repository.apache.org/content/repositories/releases', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })
    apache_ecosystem = Ecosystem::Maven.new(apache_registry)
    
    # Mock Apache archetype-catalog.xml
    stub_request(:get, "https://repository.apache.org/content/repositories/releases/archetype-catalog.xml")
      .to_return({ status: 200, body: file_fixture('maven/archetype-catalog.xml') })
    
    all_package_names = apache_ecosystem.all_package_names
    assert_equal all_package_names.length, 1
    assert_equal all_package_names.last, 'am.ik.archetype:elm-spring-boot-blank-archetype'
  end

  test 'extract_repository_urls_from_pom' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/repository-example/maven-metadata.xml")
      .to_return({ status: 200, body: file_fixture('maven/repository-example-metadata.xml') })
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/repository-example/1.0.0/repository-example-1.0.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/repository-example.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })
    
    package_metadata = @ecosystem.package_metadata('com.example:repository-example')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    # Check package-level metadata
    assert_includes package_metadata[:metadata][:repositories], 'https://repository.jboss.org/nexus/content/repositories/releases'
    assert_includes package_metadata[:metadata][:repositories], 'https://repository.apache.org/content/repositories/snapshots'
    assert_includes package_metadata[:metadata][:distribution_repositories], 'https://nexus.example.com/repository/releases'
    assert_includes package_metadata[:metadata][:distribution_repositories], 'https://nexus.example.com/repository/snapshots'
    
    # Check version-level metadata
    first_version = versions_metadata.first
    assert_includes first_version[:metadata][:repositories], 'https://repository.jboss.org/nexus/content/repositories/releases'
    assert_includes first_version[:metadata][:repositories], 'https://repository.apache.org/content/repositories/snapshots'
    assert_includes first_version[:metadata][:distribution_repositories], 'https://nexus.example.com/repository/releases'
    assert_includes first_version[:metadata][:distribution_repositories], 'https://nexus.example.com/repository/snapshots'
  end

  test 'recently_updated_from_archetype_catalog_for_non_maven_central' do
    jboss_registry = Registry.new(default: true, name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })
    jboss_ecosystem = Ecosystem::Maven.new(jboss_registry)
    
    # Mock JBoss archetype-catalog.xml with multiple packages
    catalog_xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <archetype-catalog>
        <archetypes>
          <archetype>
            <groupId>org.jboss</groupId>
            <artifactId>jboss-archetype</artifactId>
            <version>1.0.0</version>
          </archetype>
          <archetype>
            <groupId>org.jboss</groupId>
            <artifactId>jboss-archetype</artifactId>
            <version>2.0.0</version>
          </archetype>
          <archetype>
            <groupId>org.wildfly</groupId>
            <artifactId>wildfly-archetype</artifactId>
            <version>1.5.0</version>
          </archetype>
        </archetypes>
      </archetype-catalog>
    XML
    
    stub_request(:get, "https://repository.jboss.org/nexus/content/repositories/releases/archetype-catalog.xml")
      .with(headers: { 'Expect' => '', 'User-Agent' => 'packages.ecosyste.ms' })
      .to_return({ status: 200, body: catalog_xml })
    
    recent_packages = jboss_ecosystem.recently_updated_package_names
    
    # Should return unique package names from archetype catalog (all packages are "missing" since no DB lookup in test)
    assert_includes recent_packages, 'org.jboss:jboss-archetype'
    assert_includes recent_packages, 'org.wildfly:wildfly-archetype'
    assert_equal recent_packages.length, 2
  end

  test 'apache_snapshots_package_metadata_and_repository_extraction' do
    apache_snapshots_registry = Registry.new(default: true, name: 'repository.apache.org-snapshots', url: 'https://repository.apache.org/content/repositories/snapshots', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })
    apache_snapshots_ecosystem = Ecosystem::Maven.new(apache_snapshots_registry)

    # Mock Apache snapshots maven-metadata.xml and POM
    stub_request(:get, "https://repository.apache.org/content/repositories/snapshots/org/apache/maven/archetypes/maven-archetype-profiles/maven-metadata.xml")
      .to_return({ status: 200, body: file_fixture('maven/apache-snapshots-metadata.xml') })
    stub_request(:get, "https://repository.apache.org/content/repositories/snapshots/org/apache/maven/archetypes/maven-archetype-profiles/1.3-SNAPSHOT/maven-archetype-profiles-1.3-SNAPSHOT.pom")
      .to_return({ status: 200, body: file_fixture('maven/apache-snapshots.pom'), headers: { 'last-modified' => 'Sat, 24 Mar 2018 12:19:00 GMT' } })
    stub_request(:get, "https://repository.apache.org/content/repositories/snapshots/org/apache/maven/archetypes/maven-archetype-profiles/1.0-SNAPSHOT/maven-archetype-profiles-1.0-SNAPSHOT.pom")
      .to_return({ status: 200, body: file_fixture('maven/apache-snapshots.pom'), headers: { 'last-modified' => 'Sat, 24 Mar 2018 12:19:00 GMT' } })

    # Mock parent POM request (referenced in our test POM)
    stub_request(:get, "https://repository.apache.org/content/repositories/snapshots/org/apache/maven/archetypes/maven-archetype-bundles/1.3-SNAPSHOT/maven-archetype-bundles-1.3-SNAPSHOT.pom")
      .to_return({ status: 404 })

    # Test package metadata fetching
    package_metadata = apache_snapshots_ecosystem.package_metadata('org.apache.maven.archetypes:maven-archetype-profiles')

    assert_equal package_metadata[:name], 'org.apache.maven.archetypes:maven-archetype-profiles'
    assert_equal package_metadata[:description], 'An archetype which contains a sample Maven project which demonstrates the use of profiles.'
    assert_equal package_metadata[:namespace], 'org.apache.maven.archetypes'

    # Test repository URL extraction from package-level metadata
    assert_includes package_metadata[:metadata][:repositories], 'https://repository.apache.org/content/repositories/snapshots'
    assert_includes package_metadata[:metadata][:distribution_repositories], 'https://repository.apache.org/content/repositories/releases'
    assert_includes package_metadata[:metadata][:distribution_repositories], 'https://repository.apache.org/content/repositories/snapshots'

    # Test version metadata
    versions_metadata = apache_snapshots_ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata.length, 2
    assert_equal versions_metadata.first[:number], '1.3-SNAPSHOT'
    assert_equal versions_metadata.last[:number], '1.0-SNAPSHOT'

    # Test repository URL extraction from version-level metadata
    first_version = versions_metadata.first
    assert_includes first_version[:metadata][:repositories], 'https://repository.apache.org/content/repositories/snapshots'
    assert_includes first_version[:metadata][:distribution_repositories], 'https://repository.apache.org/content/repositories/releases'
    assert_includes first_version[:metadata][:distribution_repositories], 'https://repository.apache.org/content/repositories/snapshots'
  end

  test 'purl with non-default registry includes repository_url' do
    google_registry = Registry.new(name: 'maven.google.com', url: 'https://maven.google.com', ecosystem: 'maven', default: false)
    google_ecosystem = Ecosystem::Maven.new(google_registry)
    package = Package.new(ecosystem: 'maven', name: 'groovy:groovy')

    purl = google_ecosystem.purl(package)
    assert_equal purl, 'pkg:maven/groovy/groovy?repository_url=https://maven.google.com'
    assert Purl.parse(purl)
  end

  test 'purl with non-default registry and version includes repository_url' do
    google_registry = Registry.new(name: 'maven.google.com', url: 'https://maven.google.com', ecosystem: 'maven', default: false)
    google_ecosystem = Ecosystem::Maven.new(google_registry)
    package = Package.new(ecosystem: 'maven', name: 'groovy:groovy')
    version = Version.new(number: '1.0')

    purl = google_ecosystem.purl(package, version)
    assert_equal purl, 'pkg:maven/groovy/groovy@1.0?repository_url=https://maven.google.com'
    assert Purl.parse(purl)
  end

  test 'purl with default registry does not include repository_url' do
    default_registry = Registry.new(default: true, name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    default_ecosystem = Ecosystem::Maven.new(default_registry)
    package = Package.new(ecosystem: 'maven', name: 'groovy:groovy')

    purl = default_ecosystem.purl(package)
    assert_equal purl, 'pkg:maven/groovy/groovy'
    assert Purl.parse(purl)
  end

  test 'purl with default registry and version does not include repository_url' do
    default_registry = Registry.new(default: true, name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    default_ecosystem = Ecosystem::Maven.new(default_registry)
    package = Package.new(ecosystem: 'maven', name: 'groovy:groovy')
    version = Version.new(number: '1.0')

    purl = default_ecosystem.purl(package, version)
    assert_equal purl, 'pkg:maven/groovy/groovy@1.0'
    assert Purl.parse(purl)
  end

  test 'versions_metadata uses semantic version sorting not string sorting' do
    # Create a package metadata with versions that would be sorted incorrectly with string sorting
    # String sort would give: 2.9.9, 2.9.8, ..., 2.10.0 (wrong - 2.10.0 sorted after 2.9.x)
    # Semantic sort should give: 2.36.2, 2.36.1, 2.36.0, 2.35.11, ..., 2.10.0, 2.9.9 (correct)
    package_metadata = {
      name: 'test.package:semantic-version-test',
      versions: ['2.9.9', '2.10.0', '2.35.11', '2.36.0', '2.36.1', '2.36.2']
    }

    # Stub POM requests for the versions that would be selected (top 3 with semantic sorting)
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.36.2/semantic-version-test-2.36.2.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Thu, 24 Oct 2025 23:13:43 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.36.1/semantic-version-test-2.36.1.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Wed, 23 Oct 2025 22:51:50 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.36.0/semantic-version-test-2.36.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Wed, 23 Oct 2025 03:46:54 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.35.11/semantic-version-test-2.35.11.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Mon, 21 Oct 2025 22:48:18 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.10.0/semantic-version-test-2.10.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Fri, 01 Nov 2019 12:00:00 GMT' } })
    stub_request(:get, "https://repo1.maven.org/maven2/test/package/semantic-version-test/2.9.9/semantic-version-test-2.9.9.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Thu, 31 Oct 2019 12:00:00 GMT' } })

    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    # Verify versions are returned in semantic version order (newest first)
    assert_equal versions_metadata.length, 6
    assert_equal versions_metadata[0][:number], '2.36.2'
    assert_equal versions_metadata[1][:number], '2.36.1'
    assert_equal versions_metadata[2][:number], '2.36.0'
    assert_equal versions_metadata[3][:number], '2.35.11'
    assert_equal versions_metadata[4][:number], '2.10.0'
    assert_equal versions_metadata[5][:number], '2.9.9'
  end

  test 'download_pom handles missing Last-Modified header' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/test-package/1.0.0/test-package-1.0.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: {} })

    xml = @ecosystem.send(:download_pom, 'com.example', 'test-package', '1.0.0')

    assert_not_nil xml
    published_at_nodes = xml.locate("publishedAt")
    assert_empty published_at_nodes
  end

  test 'download_pom includes publishedAt when Last-Modified header is present' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/test-package/1.0.0/test-package-1.0.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })

    xml = @ecosystem.send(:download_pom, 'com.example', 'test-package', '1.0.0')

    assert_not_nil xml
    published_at_nodes = xml.locate("publishedAt")
    assert_equal published_at_nodes.length, 1
    assert_equal published_at_nodes.first.text, 'Tue, 12 Jul 2022 12:10:25 GMT'
  end

  test 'Central raises retryable errors for rate limits, transient responses and transport failures' do
    url = "#{@registry.url}/org/example/demo/maven-metadata.xml"
    [408, 425, 429, 500, 504].each do |status|
      stub_request(:get, url).to_return(status: status)
      error = assert_raises(Ecosystem::Maven::RetryableError) { @ecosystem.package_metadata('org.example:demo') }
      assert_includes error.message, status.to_s
    end

    [Faraday::TimeoutError.new, Faraday::ConnectionFailed.new, Faraday::ServerError.new(nil, { status: 503 })].each do |error|
      stub_request(:get, url).to_raise(error)
      assert_raises(Ecosystem::Maven::RetryableError) { @ecosystem.package_metadata('org.example:demo') }
    end
  end

  test 'Central keeps the 404 fallback and retries a transient failure loading that listing' do
    base = "#{@registry.url}/org/example/demo"
    stub_request(:get, "#{base}/maven-metadata.xml").to_return(status: 404)
    stub_request(:get, "#{base}/").to_return({ status: 503 }, { status: 404 })

    assert_raises(Ecosystem::Maven::RetryableError) { @ecosystem.package_metadata('org.example:demo') }
    assert_equal false, @ecosystem.package_metadata('org.example:demo')
  end

  test 'a transient Central POM response is not cached as a missing or valid POM' do
    base = "#{@registry.url}/net/jcip/jcip-annotations"
    stub_request(:get, "#{base}/maven-metadata.xml").to_return(
      body: '<metadata><versioning><versions><version>1.0</version></versions></versioning></metadata>')
    pom = stub_request(:get, "#{base}/1.0/jcip-annotations-1.0.pom").to_return(
      { status: 502, body: '<html>Bad Gateway</html>' },
      { status: 200, body: file_fixture('maven/jcip-annotations-1.0.pom') })

    assert_raises(Ecosystem::Maven::RetryableError) { @ecosystem.package_metadata('net.jcip:jcip-annotations') }
    assert_equal ['1.0'], @ecosystem.package_metadata('net.jcip:jcip-annotations')[:versions]
    assert_requested pom, times: 2
  end

  test 'other Maven registries retain their existing metadata failure handling' do
    registry = Registry.new(url: 'https://example.org/releases', ecosystem: 'maven')
    stub_request(:get, "#{registry.url}/org/example/demo/maven-metadata.xml").to_raise(Faraday::ConnectionFailed.new)
    assert_equal false, Ecosystem::Maven.new(registry).package_metadata('org.example:demo')
  end

  test 'fetch_package_metadata falls back to HTML directory listing when maven-metadata.xml is missing' do
    # Simulate a package without maven-metadata.xml (returns HTML 404 page with 200 status)
    stub_request(:get, "https://repo1.maven.org/maven2/net/jcip/jcip-annotations/maven-metadata.xml")
      .to_return({
        status: 200,
        body: '<html><head><title>404 Not Found</title></head><body><h1>404 Not Found</h1></body></html>'
      })

    # HTML directory listing fallback
    stub_request(:get, "https://repo1.maven.org/maven2/net/jcip/jcip-annotations/")
      .to_return({
        status: 200,
        body: '<html><body><a href="../">../</a><a href="1.0/">1.0/</a></body></html>'
      })

    # POM file for version 1.0
    stub_request(:get, "https://repo1.maven.org/maven2/net/jcip/jcip-annotations/1.0/jcip-annotations-1.0.pom")
      .to_return({
        status: 200,
        body: file_fixture('maven/jcip-annotations-1.0.pom'),
        headers: { 'last-modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' }
      })

    package_metadata = @ecosystem.package_metadata('net.jcip:jcip-annotations')

    assert_equal package_metadata[:name], "net.jcip:jcip-annotations"
    assert_equal package_metadata[:namespace], "net.jcip"
    assert_equal package_metadata[:versions], ["1.0"]
    assert_not_nil package_metadata[:homepage]
  end

  test 'versions_metadata handles missing publishedAt node gracefully' do
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/maven-metadata.xml")
      .to_return({ status: 200, body: file_fixture('maven/maven-metadata.xml') })
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: {} })
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.102.7/zio-aws-autoscaling_3-5.17.102.7.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.102.7.pom'), headers: {} })
    package_metadata = @ecosystem.package_metadata('dev.zio:zio-aws-autoscaling_3')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata.length, 2
    assert_equal versions_metadata[0][:number], "5.17.225.2"
    assert_nil versions_metadata[0][:published_at]
    assert_equal versions_metadata[1][:number], "5.17.102.7"
    assert_nil versions_metadata[1][:published_at]
  end

  def with_environment(name, value)
    old = ENV[name]
    value.nil? ? ENV.delete(name) : ENV[name] = value
    yield
  ensure
    old.nil? ? ENV.delete(name) : ENV[name] = old
  end

  def with_effective_pom_enabled(&block)
    with_environment('ENABLE_MAVEN_EFFECTIVE_POM', 'true', &block)
  end

  test 'dependencies_metadata uses pom binary' do
    skip 'pom binary not on PATH' unless system('which pom > /dev/null 2>&1')

    raw = file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom').read
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.pom")
      .to_return(status: 200, body: raw)
    @ecosystem.stubs(:wait_for_pom_capacity).returns(true)
    @ecosystem.expects(:release_pom_capacity).once

    dependencies = with_effective_pom_enabled do
      @ecosystem.dependencies_metadata('dev.zio:zio-aws-autoscaling_3', '5.17.225.2', nil)
    end

    assert_equal 6, dependencies.length
    core = dependencies.find { |dependency| dependency[:package_name] == 'dev.zio:zio-aws-core_3' }
    assert_equal '5.17.225.2', core[:requirements]
    assert_equal 'compile', core[:kind]
  end

  test 'generate_effective_pom falls back to input on failure' do
    @ecosystem.stubs(:wait_for_pom_capacity).returns(true)
    @ecosystem.expects(:release_pom_capacity).once
    out = with_effective_pom_enabled { @ecosystem.generate_effective_pom('not xml') }
    assert_equal 'not xml', out
  end

  test 'generate_effective_pom is a no-op when disabled' do
    raw = file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom').read
    assert_equal raw, @ecosystem.generate_effective_pom(raw)
  end

  test 'wait_for_pom_capacity defaults to five processes' do
    REDIS.expects(:eval)
      .with(kind_of(String), keys: ['pom:running_processes'], argv: [5, 60])
      .returns(1)

    acquired = with_environment('MAX_CONCURRENT_POM', nil) { @ecosystem.wait_for_pom_capacity }
    assert acquired
  end

  test 'wait_for_pom_capacity uses the configured process limit' do
    REDIS.expects(:eval)
      .with(kind_of(String), keys: ['pom:running_processes'], argv: [2, 60])
      .returns(1)

    acquired = with_environment('MAX_CONCURRENT_POM', '2') { @ecosystem.wait_for_pom_capacity }
    assert acquired
  end

  test 'generate_effective_pom falls back when pom capacity is unavailable' do
    REDIS.expects(:eval).returns(0)
    Open3.expects(:capture3).never

    out = with_environment('POM_CAPACITY_WAIT_TIMEOUT', '0') do
      with_effective_pom_enabled { @ecosystem.generate_effective_pom('raw pom') }
    end

    assert_equal 'raw pom', out
  end

  test 'release_pom_capacity decrements the shared counter' do
    REDIS.expects(:eval)
      .with(kind_of(String), keys: ['pom:running_processes'])
      .returns(0)

    assert_equal 0, @ecosystem.release_pom_capacity
  end

  test 'dependencies_metadata skips unresolved coordinates after resolving POM properties' do
    pom = <<~'XML'
      <project>
        <properties><suffix>core</suffix></properties>
        <dependencies>
          <dependency><groupId>${jdbc.driver.groupId}</groupId><artifactId>jdbc</artifactId></dependency>
          <dependency><groupId>org.eclipse</groupId><artifactId>swt.${osgi.platform}</artifactId></dependency>
          <dependency>
            <groupId>${library.group}</groupId>
            <artifactId>library-${suffix}</artifactId>
            <version>${library.version}</version>
          </dependency>
        </dependencies>
      </project>
    XML
    @ecosystem.stubs(:fetch_effective_pom).returns(body: pom)
    deps = @ecosystem.dependencies_metadata('org.example:app', '1.0', properties: { 'library.group' => 'org.example' })

    assert_equal ['org.example:library-core'], deps.pluck(:package_name)
  end

  test 'dependencies_metadata netty-nio-client' do # skip: requires ENABLE_MAVEN_EFFECTIVE_POM
    skip unless ENV['ENABLE_MAVEN_EFFECTIVE_POM'] == 'true'
    stub_request(:get, "https://repo1.maven.org/maven2/software/amazon/awssdk/netty-nio-client/2.5.6/netty-nio-client-2.5.6.pom")
      .to_return({ status: 200, body: file_fixture('maven/netty-nio-client/netty-nio-client-2.5.6.pom'), headers: { 'last-modified' => 'Fri, 08 Mar 2019 20:22:40 GMT' } })

    dependencies_metadata = @ecosystem.dependencies_metadata('software.amazon.awssdk:netty-nio-client', '2.5.6', {})

    assert_equal dependencies_metadata, [
      {:package_name=>"software.amazon.awssdk:annotations", :requirements=>"2.5.6", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"software.amazon.awssdk:http-client-spi", :requirements=>"2.5.6", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"software.amazon.awssdk:utils", :requirements=>"2.5.6", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-codec-http", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-codec-http2", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-codec", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-transport", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-common", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-buffer", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-handler", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"io.netty:netty-transport-native-epoll", :requirements=>"4.1.33.Final", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"com.typesafe.netty:netty-reactive-streams-http", :requirements=>"2.0.0", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"org.reactivestreams:reactive-streams", :requirements=>"1.0.2", :kind=>"compile", :ecosystem=>"maven"},
      {:package_name=>"org.slf4j:slf4j-api", :requirements=>"1.7.25", :kind=>"compile", :ecosystem=>"maven"},

      # test dependencies
      {:package_name=>"com.github.tomakehurst:wiremock", :requirements=>"2.18.0", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"org.apache.commons:commons-lang3", :requirements=>"3.4", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"junit:junit", :requirements=>"4.12", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"org.mockito:mockito-core", :requirements=>"1.10.19", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"org.assertj:assertj-core", :requirements=>"3.8.0", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"org.reactivestreams:reactive-streams-tck", :requirements=>"1.0.2", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"org.slf4j:slf4j-log4j12", :requirements=>"1.7.25", :kind=>"test", :ecosystem=>"maven"},
      {:package_name=>"log4j:log4j", :requirements=>"1.2.17", :kind=>"test", :ecosystem=>"maven"}
    ]

  end

  test 'mapping a POM with URL-only licenses deduplicates equivalent URLs' do
    xml = Ox.parse(<<~XML)
      <project>
        <licenses>
          <license><url>https://mit-license.org</url></license>
          <license><url>https://mit-license.org</url></license>
          <license><url>https://opensource.org/license/mit/</url></license>
          <license><url> http://www.apache.org/licenses/LICENSE-2.0.txt </url></license>
        </licenses>
      </project>
    XML
    assert_equal "MIT,Apache-2.0", @ecosystem.mapping_from_pom_xml(xml)[:licenses]
  end

  test 'empty, unknown and non-HTTP license URLs do not interrupt POM mapping' do
    xml = Ox.parse(<<~XML)
      <project>
        <description>Sample package</description>
        <licenses>
          <license><url/></license>
          <license><url>https://example.org/licenses/MIT</url></license>
          <license><url>https://mit-license.org.example.org/</url></license>
          <license><url>file://mit-license.org</url></license>
        </licenses>
      </project>
    XML
    assert_equal [], @ecosystem.licenses(xml)
    assert_equal "Sample package", @ecosystem.mapping_from_pom_xml(xml)[:description]
  end

  test 'license URLs support CDATA and preserve the order of distinct licenses' do
    xml = Ox.parse(<<~XML)
      <project>
        <licenses>
          <license><url><![CDATA[https://www.eclipse.org/legal/epl-2.0/]]></url></license>
          <license><url>https://www.mozilla.org/MPL/2.0/</url></license>
          <license><url>https://opensource.org/license/bsd-3-clause</url></license>
          <license><url>https://opensource.org/license/bsd-2-clause</url></license>
        </licenses>
      </project>
    XML
    assert_equal %w[EPL-2.0 MPL-2.0 BSD-3-Clause BSD-2-Clause], @ecosystem.licenses(xml)
  end

  test 'a license found in both comments and a URL is reported once' do
    xml = Ox.parse(<<~XML)
      <project>
        <!-- MIT License -->
        <licenses><license><url>http://opensource.org/licenses/MIT</url></license></licenses>
      </project>
    XML
    assert_equal ["MIT"], @ecosystem.licenses(xml)
  end

  test 'license names combine text and CDATA and take precedence over URLs' do
    xml = Ox.parse(<<~XML)
      <project>
        <licenses>
          <license>
            <name><![CDATA[Apache]]><!-- separator -->-2.0</name>
            <url>https://mit-license.org</url>
          </license>
        </licenses>
      </project>
    XML
    assert_equal "Apache-2.0", @ecosystem.mapping_from_pom_xml(xml)[:licenses]
  end

  test 'license URLs must match the complete value across text and CDATA' do
    xml = Ox.parse(<<~XML)
      <project>
        <licenses>
          <license><url>https://opensource.org/<![CDATA[license/mit]]></url></license>
          <license><url><![CDATA[https://www.apache.org/licenses/LICENSE-2.0]]>.unknown</url></license>
        </licenses>
      </project>
    XML
    assert_equal ["MIT"], @ecosystem.licenses(xml)
  end

  test 'license names are deduplicated in order of first appearance' do
    xml = Ox.parse(<<~XML)
      <project>
        <licenses>
          <license><name>MIT</name></license>
          <license><name>Apache-2.0</name></license>
          <license><name><![CDATA[MIT]]></name></license>
        </licenses>
      </project>
    XML
    assert_equal "MIT,Apache-2.0", @ecosystem.mapping_from_pom_xml(xml)[:licenses]
  end

  test 'repeated SPDX comments preserve the complete license expression once' do
    xml = Ox.parse(<<~XML)
      <project>
        <!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->
        <!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->
      </project>
    XML
    assert_equal ["MIT OR Apache-2.0"], @ecosystem.licenses(xml)
  end

  test 'licenses extracts SPDX-License-Identifier from POM comments' do
    xml = Ox.parse(file_fixture('maven/tyrus-bundles-2.2.2.pom').read)
    assert_equal ["EPL-2.0 OR GPL-2.0 WITH Classpath-exception-2.0"], @ecosystem.licenses(xml)
  end

  test 'licenses prefers license element over SPDX-License-Identifier comment' do
    pom = <<~XML
      <?xml version="1.0"?>
      <!-- SPDX-License-Identifier: MIT -->
      <project>
        <licenses><license><name>Apache-2.0</name></license></licenses>
      </project>
    XML
    xml = Ox.parse(pom)
    assert_equal ["Apache-2.0"], @ecosystem.licenses(xml)
  end

  test 'licenses_from_comments emits SPDX ids without commas' do
    pom = <<~XML
      <?xml version="1.0"?>
      <!-- See http://www.eclipse.org/legal/epl-2.0 for terms -->
      <project><artifactId>x</artifactId></project>
    XML
    xml = Ox.parse(pom)
    result = @ecosystem.licenses_from_comments(xml)
    assert_equal ["EPL-2.0"], result
    assert result.none? { |l| l.include?(",") }
  end

  test 'licenses_from_comments does not greedily match GPL substring' do
    pom = <<~XML
      <?xml version="1.0"?>
      <!-- This software is LGPL licensed -->
      <project><artifactId>x</artifactId></project>
    XML
    xml = Ox.parse(pom)
    assert_equal [], @ecosystem.licenses_from_comments(xml)
  end

  test 'download_pom is memoized within an instance' do
    pom_stub = stub_request(:get, "https://repo1.maven.org/maven2/com/example/test-package/1.0.0/test-package-1.0.0.pom")
      .to_return({ status: 200, body: file_fixture('maven/zio-aws-autoscaling_3-5.17.225.2.pom'), headers: { 'last-modified' => 'Tue, 12 Jul 2022 12:10:25 GMT' } })

    result1 = @ecosystem.send(:download_pom, 'com.example', 'test-package', '1.0.0')
    result2 = @ecosystem.send(:download_pom, 'com.example', 'test-package', '1.0.0')

    assert_not_nil result1
    assert_not_nil result2
    # Should only have made one HTTP request
    assert_requested(pom_stub, times: 1)
  end

  test 'version_integrity maps the .jar.sha1 sidecar to sha1 integrity' do
    stub_request(:get, "https://repo1.maven.org/maven2/dev/zio/zio-aws-autoscaling_3/5.17.225.2/zio-aws-autoscaling_3-5.17.225.2.jar.sha1")
      .to_return(status: 200, body: "16d2a89f307bc09e96af26d938ade5812550606a")
    integrity = @ecosystem.send(:version_integrity, 'dev.zio:zio-aws-autoscaling_3', '5.17.225.2')
    assert_equal "sha1-16d2a89f307bc09e96af26d938ade5812550606a", integrity
  end

  test 'version_integrity returns nil when no .jar.sha1 exists (pom-only / 404)' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/pom-only/1.0.0/pom-only-1.0.0.jar.sha1")
      .to_return(status: 404, body: "")
    integrity = @ecosystem.send(:version_integrity, 'com.example:pom-only', '1.0.0')
    assert_nil integrity
  end

  test 'version_integrity checks the sidecar of the artifact the packaging selects' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/airbnb/android/lottie/6.7.1/lottie-6.7.1.aar.sha1")
      .to_return(status: 200, body: "16d2a89f307bc09e96af26d938ade5812550606a")
    integrity = @ecosystem.send(:version_integrity, 'com.airbnb.android:lottie', '6.7.1', 'aar')
    assert_equal "sha1-16d2a89f307bc09e96af26d938ade5812550606a", integrity

    stub_request(:get, "https://repo1.maven.org/maven2/org/springframework/spring-framework-bom/7.0.9/spring-framework-bom-7.0.9.pom.sha1")
      .to_return(status: 200, body: "16d2a89f307bc09e96af26d938ade5812550606a")
    integrity = @ecosystem.send(:version_integrity, 'org.springframework:spring-framework-bom', '7.0.9', 'pom')
    assert_equal "sha1-16d2a89f307bc09e96af26d938ade5812550606a", integrity
  end

  test 'versions_metadata records packaging and relocation from the published pom' do
    pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>com.example</groupId><artifactId>old</artifactId><version>1.0.0</version><packaging>pom</packaging><distributionManagement><relocation><groupId>com.example</groupId><artifactId>new</artifactId></relocation></distributionManagement></project>'
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/old/1.0.0/old-1.0.0.pom")
      .to_return(status: 200, body: pom)
    relocated_pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>com.example</groupId><artifactId>new</artifactId><version>1.0.0</version><packaging>jar</packaging></project>'
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/new/1.0.0/new-1.0.0.pom")
      .to_return(status: 200, body: relocated_pom)
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/old/1.0.0/old-1.0.0.pom.sha1")
      .to_return(status: 404, body: "")
    @ecosystem.stubs(:generate_effective_pom).with(pom).returns(pom)
    @ecosystem.stubs(:generate_effective_pom).with(relocated_pom).returns(relocated_pom)

    versions = @ecosystem.versions_metadata({ name: 'com.example:old', versions: ['1.0.0'] })
    assert_equal 1, versions.length
    assert_equal 'pom', versions.first[:metadata][:packaging]
    assert_equal({ 'groupId' => 'com.example', 'artifactId' => 'new', 'version' => '1.0.0' }, versions.first[:metadata][:relocation])
  end

  test 'versions_metadata treats a relocation pom without packaging as pom-only' do
    pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>com.example</groupId><artifactId>old</artifactId><version>1.0.0</version><distributionManagement><relocation><groupId>com.example</groupId><artifactId>new</artifactId></relocation></distributionManagement></project>'
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/old/1.0.0/old-1.0.0.pom")
      .to_return(status: 200, body: pom)
    relocated_pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>com.example</groupId><artifactId>new</artifactId><version>1.0.0</version><packaging>jar</packaging></project>'
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/new/1.0.0/new-1.0.0.pom")
      .to_return(status: 200, body: relocated_pom)
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/old/1.0.0/old-1.0.0.pom.sha1")
      .to_return(status: 200, body: "16d2a89f307bc09e96af26d938ade5812550606a")
    @ecosystem.stubs(:generate_effective_pom).with(pom).returns(pom)
    @ecosystem.stubs(:generate_effective_pom).with(relocated_pom).returns(relocated_pom)

    versions = @ecosystem.versions_metadata({ name: 'com.example:old', versions: ['1.0.0'] })
    assert_equal 1, versions.length
    assert_equal 'pom', versions.first[:metadata][:packaging]
    assert_equal 'sha1-16d2a89f307bc09e96af26d938ade5812550606a', versions.first[:integrity]
  end

  test 'versions_metadata and dependencies_metadata share one .pom fetch per version' do
    pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>com.example</groupId><artifactId>foo</artifactId><version>1.0.0</version><dependencies><dependency><groupId>junit</groupId><artifactId>junit</artifactId><version>4.13</version></dependency></dependencies></project>'
    pom_stub = stub_request(:get, "https://repo1.maven.org/maven2/com/example/foo/1.0.0/foo-1.0.0.pom")
      .to_return(status: 200, body: pom, headers: { 'Last-Modified' => 'Wed, 01 Jan 2025 00:00:00 GMT' })
    @ecosystem.stubs(:generate_effective_pom).with(pom).returns(pom)

    @ecosystem.versions_metadata({ name: 'com.example:foo', versions: ['1.0.0'] })
    deps = @ecosystem.dependencies_metadata('com.example:foo', '1.0.0', nil)

    assert_equal 'junit:junit', deps.first[:package_name]
    assert_requested pom_stub, times: 1
  end

  test 'dependencies_metadata returns [] when pom is 404' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/gone/1.0.0/gone-1.0.0.pom")
      .to_return(status: 404)
    assert_equal [], @ecosystem.dependencies_metadata('com.example:gone', '1.0.0', nil)
  end

  test 'is_maven_central? recognises the Google mirror' do
    r = Registry.new(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'x', ecosystem: 'maven')
    assert Ecosystem::Maven.new(r).send(:is_maven_central?)
  end

  test 'check_status_url on the Google mirror uses maven-metadata.xml' do
    r = Registry.new(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'x', ecosystem: 'maven')
    eco = Ecosystem::Maven.new(r)
    assert_equal "https://maven-central.storage-download.googleapis.com/maven2/dev/zio/zio-aws-autoscaling_3/maven-metadata.xml", eco.check_status_url(@package)
  end

  test 'check_status marks a package removed on a Nexus 3 registry that answers 200 for missing directories' do
    registry = Registry.create!(name: 'repository.cloudera.com', url: 'https://repository.cloudera.com/repository/cloudera-repos', ecosystem: 'maven')
    present = registry.packages.create!(name: 'org.apache.hadoop:hadoop-common', ecosystem: 'maven', status: 'removed')
    missing = registry.packages.create!(name: 'org.example:missing', ecosystem: 'maven')
    stub_request(:head, %r{repository\.cloudera\.com/.*/$}).to_return(status: 200)
    stub_request(:head, 'https://repository.cloudera.com/repository/cloudera-repos/org/apache/hadoop/hadoop-common/maven-metadata.xml').to_return(status: 200)
    stub_request(:head, 'https://repository.cloudera.com/repository/cloudera-repos/org/example/missing/maven-metadata.xml').to_return(status: 404)

    present.check_status
    missing.check_status

    assert_equal 'active', present.reload.read_attribute(:status)
    assert_equal 'removed', missing.reload.status
  end

  test 'HTML directory listing fallback on the Google mirror fetches index.html' do
    r = Registry.new(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'x', ecosystem: 'maven')
    eco = Ecosystem::Maven.new(r)

    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/maven-metadata.xml")
      .to_raise(Faraday::ResourceNotFound.new(nil, { status: 404 }))
    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/index.html")
      .to_return(status: 200, body: '<html><body><pre><a href=../>../</a><a href="1.0/">1.0/</a></pre></body></html>')
    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/1.0/jcip-annotations-1.0.pom")
      .to_return(status: 200, body: file_fixture('maven/jcip-annotations-1.0.pom'), headers: { 'last-modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' })

    package_metadata = eco.package_metadata('net.jcip:jcip-annotations')
    assert_equal ['1.0'], package_metadata[:versions]
    assert_not_requested :get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/"
  end

  test 'namespace_package_names on the Google mirror fetches index.html' do
    r = Registry.new(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'x', ecosystem: 'maven')
    eco = Ecosystem::Maven.new(r)

    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/com/bucket4j/index.html")
      .to_return(status: 200, body: '<html><body><pre><a href="../">../</a><a href="bucket4j_jdk17-core/">bucket4j_jdk17-core/</a><a href="maven-metadata.xml">maven-metadata.xml</a></pre></body></html>')

    assert_equal ['com.bucket4j:bucket4j_jdk17-core'], eco.namespace_package_names('com.bucket4j')
    assert_not_requested :get, "https://maven-central.storage-download.googleapis.com/maven2/com/bucket4j/"
  end

  test 'namespace_package_names on Maven Central uses the bare directory url' do
    stub_request(:get, "https://repo1.maven.org/maven2/com/bucket4j/")
      .to_return(status: 200, body: '<html><body><pre><a href="../">../</a><a href="bucket4j_jdk17-core/">bucket4j_jdk17-core/</a></pre></body></html>')

    assert_equal ['com.bucket4j:bucket4j_jdk17-core'], @ecosystem.namespace_package_names('com.bucket4j')
    assert_not_requested :get, "https://repo1.maven.org/maven2/com/bucket4j/index.html"
  end

  test 'syncing a new package queues its missing namespace siblings' do
    r = Registry.create!(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'repo1.maven.org', ecosystem: 'maven')
    r.packages.create!(name: 'net.jcip:jcip-existing', namespace: 'net.jcip', ecosystem: 'maven')
    r.packages.create!(name: 'net.jcip.sub:thing', namespace: 'net.jcip.sub', ecosystem: 'maven')

    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/maven-metadata.xml")
      .to_return(status: 200, body: "<metadata><versioning><versions><version>1.0</version></versions></versioning></metadata>")
    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/1.0/jcip-annotations-1.0.pom")
      .to_return(status: 200, body: file_fixture('maven/jcip-annotations-1.0.pom'), headers: { 'last-modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' })
    stub_request(:head, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/jcip-annotations/maven-metadata.xml")
      .to_return(status: 200)
    listing = stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/net/jcip/index.html")
      .to_return(status: 200, body: '<html><body><pre><a href="../">../</a><a href="jcip-annotations/">jcip-annotations/</a><a href="jcip-existing/">jcip-existing/</a><a href="jcip-missing/">jcip-missing/</a><a href="sub/">sub/</a></pre></body></html>')

    Registry.any_instance.expects(:sync_packages_async).with(['net.jcip:jcip-missing'])
    r.sync_package('net.jcip:jcip-annotations')

    assert r.packages.find_by(name: 'net.jcip:jcip-annotations')
    assert_requested listing, times: 1
  end

  def stub_google_mirror_sync(pom_headers)
    mirror = 'https://maven-central.storage-download.googleapis.com/maven2'
    stub_request(:get, "#{mirror}/net/jcip/jcip-annotations/maven-metadata.xml")
      .to_return(status: 200, body: "<metadata><versioning><versions><version>1.0</version></versions></versioning></metadata>")
    stub_request(:head, "#{mirror}/net/jcip/jcip-annotations/maven-metadata.xml").to_return(status: 200)
    stub_request(:get, "#{mirror}/net/jcip/jcip-annotations/1.0/jcip-annotations-1.0.pom")
      .to_return(status: 200, body: file_fixture('maven/jcip-annotations-1.0.pom'), headers: pom_headers)
    stub_request(:get, "#{mirror}/net/jcip/index.html").to_return(status: 200, body: '<html></html>')
    Registry.create!(url: mirror, name: 'repo1.maven.org', ecosystem: 'maven')
  end

  test 'syncing from the Google mirror dates a version by its upload time, not the bucket time' do
    MavenCentralPublishedAtWorker.clear
    registry = stub_google_mirror_sync('last-modified' => 'Sun, 14 Jul 2019 15:07:46 GMT',
                                       'x-goog-meta-last-modified' => '"Thu, 14 Aug 2008 02:49:00 GMT"')

    registry.sync_package('net.jcip:jcip-annotations')

    version = registry.packages.find_by(name: 'net.jcip:jcip-annotations').versions.find_by(number: '1.0')
    assert_equal Time.utc(2008, 8, 14, 2, 49, 0), version.published_at
    assert_equal 0, MavenCentralPublishedAtWorker.jobs.size
  end

  test 'syncing from the Google mirror leaves bulk-imported versions undated and dates them from Central later' do
    MavenCentralPublishedAtWorker.clear
    registry = stub_google_mirror_sync('last-modified' => 'Sun, 14 Jul 2019 15:07:46 GMT')
    central = stub_request(:head, "https://repo1.maven.org/maven2/net/jcip/jcip-annotations/1.0/jcip-annotations-1.0.pom")
      .to_return(status: 200, headers: { 'Last-Modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' })

    registry.sync_package('net.jcip:jcip-annotations')

    version = registry.packages.find_by(name: 'net.jcip:jcip-annotations').versions.find_by(number: '1.0')
    assert_nil version.read_attribute(:published_at)
    assert_not_requested central
    assert_equal [[registry.id, 'net.jcip:jcip-annotations', '1.0']], MavenCentralPublishedAtWorker.jobs.map { |job| job['args'] }

    MavenCentralPublishedAtWorker.drain

    assert_equal Time.utc(2008, 8, 14, 2, 49, 0), version.reload.read_attribute(:published_at)
    package = version.package.reload
    assert_equal Time.utc(2008, 8, 14, 2, 49, 0), package.first_release_published_at
    assert_equal Time.utc(2008, 8, 14, 2, 49, 0), package.latest_release_published_at
    assert_requested central, times: 1
  end

  test 'syncing from Maven Central uses Last-Modified and queues no Central lookups' do
    MavenCentralPublishedAtWorker.clear
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/foo/maven-metadata.xml")
      .to_return(status: 200, body: "<metadata><versioning><versions><version>1.0.0</version></versions></versioning></metadata>")
    stub_request(:get, "https://repo1.maven.org/maven2/com/example/foo/1.0.0/foo-1.0.0.pom")
      .to_return(status: 200, body: file_fixture('maven/jcip-annotations-1.0.pom'), headers: { 'Last-Modified' => 'Wed, 01 Jan 2025 00:00:00 GMT' })
    registry = Registry.create!(url: 'https://repo1.maven.org/maven2', name: 'repo1.maven.org', ecosystem: 'maven')
    eco = Ecosystem::Maven.new(registry)

    versions = eco.versions_metadata(eco.package_metadata('com.example:foo'))

    assert_equal Time.utc(2025, 1, 1), versions.first[:published_at]
    assert_equal 0, MavenCentralPublishedAtWorker.jobs.size
  end

  test 'sync_subpackages_async lists each namespace at most once a day' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    r = Registry.create!(url: 'https://repo1.maven.org/maven2', name: 'repo1.maven.org', ecosystem: 'maven')
    package = r.packages.create!(name: 'com.bucket4j:bucket4j_jdk17-caffeine', namespace: 'com.bucket4j', ecosystem: 'maven')
    listing = stub_request(:get, "https://repo1.maven.org/maven2/com/bucket4j/")
      .to_return(status: 200, body: '<html><body><pre><a href="bucket4j_jdk17-caffeine/">bucket4j_jdk17-caffeine/</a><a href="bucket4j_jdk17-core/">bucket4j_jdk17-core/</a></pre></body></html>')
    r.stubs(:sync_packages_async)

    eco = Ecosystem::Maven.new(r)
    eco.sync_subpackages_async(package)
    eco.sync_subpackages_async(package)

    assert_requested listing, times: 1
  end

  test 'sync_subpackages_async skips registries other than Maven Central' do
    r = Registry.create!(url: 'https://repo.jenkins-ci.org/public', name: 'repo.jenkins-ci.org', ecosystem: 'maven')
    package = r.packages.create!(name: 'org.jenkins-ci:foo', namespace: 'org.jenkins-ci', ecosystem: 'maven')

    Ecosystem::Maven.new(r).sync_subpackages_async(package)

    assert_not_requested :get, "https://repo.jenkins-ci.org/public/org/jenkins-ci/"
  end

  test 'sync_missing_namespace_packages on the Google mirror queues artifacts missing from the namespace' do
    r = Registry.create!(url: 'https://maven-central.storage-download.googleapis.com/maven2', name: 'repo1.maven.org', ecosystem: 'maven')
    r.packages.create!(name: 'com.bucket4j:bucket4j_jdk17-caffeine', namespace: 'com.bucket4j', ecosystem: 'maven')
    r.stubs(:sleep)

    stub_request(:get, "https://maven-central.storage-download.googleapis.com/maven2/com/bucket4j/index.html")
      .to_return(status: 200, body: '<html><body><pre><a href="../">../</a><a href="bucket4j_jdk17-caffeine/">bucket4j_jdk17-caffeine/</a><a href="bucket4j_jdk17-core/">bucket4j_jdk17-core/</a></pre></body></html>')

    r.expects(:sync_packages_async).with(['com.bucket4j:bucket4j_jdk17-core'])
    r.sync_missing_namespace_packages
  end

  def stub_scm_pom(group_path, artifact, scm_xml, parent_xml: '')
    stub_request(:get, "https://repo1.maven.org/maven2/#{group_path}/#{artifact}/maven-metadata.xml")
      .to_return(status: 200, body: "<metadata><versioning><versions><version>1.0</version></versions></versioning></metadata>")
    stub_request(:get, "https://repo1.maven.org/maven2/#{group_path}/#{artifact}/1.0/#{artifact}-1.0.pom")
      .to_return(status: 200, body: "<project><modelVersion>4.0.0</modelVersion>#{parent_xml}<groupId>#{group_path.tr('/', '.')}</groupId><artifactId>#{artifact}</artifactId><version>1.0</version>#{scm_xml}</project>")
  end

  test 'repository_url uses scm connection with Gitweb scm url' do
    stub_scm_pom('org/apache/commons', 'commons-math3', <<~XML)
      <scm>
        <connection>scm:git:http://git-wip-us.apache.org/repos/asf/commons-math.git</connection>
        <url>https://git-wip-us.apache.org/repos/asf?p=commons-math.git</url>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('org.apache.commons:commons-math3')

    assert_equal 'https://gitbox.apache.org/repos/asf/commons-math.git', metadata[:repository_url]
  end

  test 'repository_url keeps the repository root when scm connection has a module path' do
    stub_scm_pom('org/apache/hbase', 'hbase-client', <<~XML)
      <scm>
        <connection>scm:git:git://gitbox.apache.org/repos/asf/hbase.git/hbase-build-configuration/hbase-client</connection>
        <url>https://gitbox.apache.org/repos/asf?p=hbase.git/hbase-build-configuration/hbase-client</url>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('org.apache.hbase:hbase-client')

    assert_equal 'https://gitbox.apache.org/repos/asf/hbase.git', metadata[:repository_url]
  end

  test 'repository_url keeps the repository name from a Gitweb scm url without a connection' do
    stub_scm_pom('org/apache/commons', 'commons-text', <<~XML)
      <scm>
        <url>https://gitbox.apache.org/repos/asf?p=commons-text.git;a=summary</url>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('org.apache.commons:commons-text')

    assert_equal 'https://gitbox.apache.org/repos/asf/commons-text.git', metadata[:repository_url]
  end

  test 'repository_url strips the scm transport prefix from a GitHub connection' do
    stub_scm_pom('com/example', 'github-connection', <<~XML)
      <scm>
        <connection>scm:git:https://github.com/example/widgets.git/widgets-core</connection>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('com.example:github-connection')

    assert_equal 'https://github.com/example/widgets', metadata[:repository_url]
  end

  test 'repository_url prefers the child scm over the parent scm' do
    stub_scm_pom('org/apache/hbase', 'hbase', <<~XML)
      <scm>
        <connection>scm:git:git://gitbox.apache.org/repos/asf/hbase.git</connection>
        <url>https://gitbox.apache.org/repos/asf?p=hbase.git</url>
      </scm>
    XML
    stub_scm_pom('org/apache/hbase', 'hbase-thirdparty', <<~XML, parent_xml: '<parent><groupId>org.apache.hbase</groupId><artifactId>hbase</artifactId><version>1.0</version></parent>')
      <scm>
        <connection>scm:git:https://github.com/apache/hbase-thirdparty.git</connection>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('org.apache.hbase:hbase-thirdparty')

    assert_equal 'https://github.com/apache/hbase-thirdparty', metadata[:repository_url]
  end

  test 'repository_url uses the parent scm when the child has none and no homepage' do
    stub_scm_pom('org/apache/hbase', 'hbase', <<~XML)
      <scm>
        <connection>scm:git:git://gitbox.apache.org/repos/asf/hbase.git</connection>
      </scm>
    XML
    stub_scm_pom('org/apache/hbase', 'hbase-common', '', parent_xml: '<parent><groupId>org.apache.hbase</groupId><artifactId>hbase</artifactId><version>1.0</version></parent>')

    metadata = @ecosystem.package_metadata('org.apache.hbase:hbase-common')

    assert_equal 'https://gitbox.apache.org/repos/asf/hbase.git', metadata[:repository_url]
  end

  test 'repository_url ignores non-Git scm connections' do
    stub_scm_pom('com/example', 'svn-project', <<~XML)
      <scm>
        <connection>scm:svn:https://svn.example.com/repos/project/trunk</connection>
        <url>https://github.com/example/svn-project</url>
      </scm>
    XML

    metadata = @ecosystem.package_metadata('com.example:svn-project')

    assert_equal 'https://github.com/example/svn-project', metadata[:repository_url]
  end

  test 'all_package_names is empty for a non-Central registry without an archetype catalog' do
    registry = Registry.new(name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven')
    assert_equal [], Ecosystem::Maven.new(registry).all_package_names
    assert_not_requested :get, /archetype-catalog\.xml/
  end

  test 'declared_repositories_key reads POM repositories' do
    assert_equal 'repositories', Ecosystem::Maven.declared_repositories_key
  end

  test 'resolvable_dependency_name? drops placeholders and names without a groupId' do
    assert Ecosystem::Maven.resolvable_dependency_name?('io.confluent:kafka-avro-serializer')
    refute Ecosystem::Maven.resolvable_dependency_name?('${project.groupId}:core')
    refute Ecosystem::Maven.resolvable_dependency_name?('core')
  end
end
