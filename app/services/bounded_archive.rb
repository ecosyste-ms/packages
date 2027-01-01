class BoundedArchive
  MAX_BUFFERED_BYTES = 256.megabytes
  MAX_STREAM_BYTES = 4.gigabytes
  MAX_LINE_BYTES = 8.megabytes

  def self.read_all(io, limit: MAX_BUFFERED_BYTES)
    result = ''.b
    while (chunk = io.read(64.kilobytes)) && !chunk.empty?
      raise RemoteResponseLimit::Exceeded, 'Decoded file too large' if result.bytesize + chunk.bytesize > limit

      result << chunk
    end
    result
  ensure
    io.close
  end

  def self.gunzip(body)
    read_all(Zlib::GzipReader.new(StringIO.new(body)))
  end

  def self.each_file_line(path, &block)
    File.open(path) { |io| each_line(io, &block) }
  end

  def self.each_line(io, limit: MAX_STREAM_BYTES)
    remaining = limit
    io.each_line(MAX_LINE_BYTES + 1) do |line|
      remaining -= line.bytesize
      raise RemoteResponseLimit::Exceeded, 'Index exceeds byte limit' if remaining.negative? || line.bytesize > MAX_LINE_BYTES

      yield line
    end
  end

  def self.each_tar_entry(body)
    Zlib::GzipReader.wrap(StringIO.new(body)) do |gzip|
      Gem::Package::TarReader.new(gzip).each do |entry|
        raise RemoteResponseLimit::Exceeded, 'Tar exceeds byte limit' if gzip.pos + entry.header.size > MAX_STREAM_BYTES

        yield entry
      end
    end
  end

  def initialize(io)
    @io = io
    @remaining = MAX_STREAM_BYTES
  end

  def read(length, buffer = nil)
    check(@io.read([length, @remaining + 1].min, buffer))
  end

  def readpartial(length, buffer = nil)
    check(@io.readpartial([length, @remaining + 1].min, buffer))
  end

  def check(chunk)
    @remaining -= chunk.bytesize if chunk
    raise RemoteResponseLimit::Exceeded, 'Index exceeds byte limit' if @remaining.negative?

    chunk
  end
end
