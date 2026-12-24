require 'open3'
require 'msgpack'

module CondaIndexHelper
  def compressed(body)
    data, status = Open3.capture2('zstd', '-qc', stdin_data: body, binmode: true)
    raise unless status.success?
    data
  end

  def stub_main
    root = 'https://repo.anaconda.com/pkgs/main'
    stub_request(:get, "#{root}/channeldata.json").to_return(body: {
      packages: { aiofiles: { home: 'https://github.com/Tinche/aiofiles', license: 'Apache 2.0', subdirs: ['linux-32'] } }
    }.to_json)
    record = { name: 'aiofiles', license: 'Apache 2.0', depends: ['python >=3.5,<3.6.0a0'], subdir: 'linux-32',
               sha256: 'a' * 64 }
    index = { 'packages' => {
      'aiofiles-0.3.2-py35_0.tar.bz2' => record.merge(version: '0.3.2', timestamp: 1522782297000),
      'aiofiles-0.4.0-py35_0.tar.bz2' => record.merge(version: '0.4.0', timestamp: 1535422431000)
    } }
    stub_request(:get, %r{\A#{Regexp.escape(root)}/[^/]+/repodata\.json\.zst\z}).to_return(body: compressed('{"packages":{}}'))
    stub_request(:get, "#{root}/linux-32/repodata.json.zst").to_return(body: compressed(index.to_json))
  end

  def stub_forge(name, home, version: '0.3.0')
    root = 'https://conda.anaconda.org/conda-forge'
    stub_request(:get, "#{root}/channeldata.json").to_return(body: { packages: { name => { home: home } } }.to_json)
    file = "#{name}-#{version}-py_0.conda"
    record = { 'name' => name, 'version' => version, 'subdir' => 'noarch', 'depends' => ['python >=3.11'],
               'sha256' => Digest::SHA256.digest(file) }
    shard = compressed({ 'packages.conda' => { file => record } }.to_msgpack)
    digest = Digest::SHA256.digest(shard)
    Ecosystem::Conda::Index::FORGE.each do |arch|
      data = { 'info' => { 'subdir' => arch }, 'shards' => arch == 'noarch' ? { name => digest } : {} }
      stub_request(:get, "#{root}/#{arch}/repodata_shards.msgpack.zst")
        .to_return(body: compressed(data.to_msgpack), headers: { 'ETag' => version })
    end
    stub_request(:get, "#{root}/noarch/#{digest.unpack1('H*')}.msgpack.zst").to_return(body: shard)
  end
end
