# frozen_string_literal: true

require "open3"
require "openssl"
require "rbconfig"
require "socket"

# The Lambda runtime's OpenSSL can do post-quantum key exchange, but Amazon
# Linux 2023's crypto policy doesn't offer it. openssl.cnf, loaded through
# OPENSSL_CONF, does. These read the first message the HTTP client sends, so
# they need the Lambda image and skip elsewhere (see the README).
RSpec.describe "openssl.cnf" do
  policy = "/etc/crypto-policies/back-ends/opensslcnf.config"
  config = File.expand_path("../openssl.cnf", __dir__)
  x25519_mlkem768 = 0x11ec
  x25519 = 0x001d

  before do
    openssl = Gem::Version.new(OpenSSL::OPENSSL_LIBRARY_VERSION[/\d+\.\d+/])
    unless File.exist?(policy) && openssl >= Gem::Version.new("3.5")
      skip "needs Amazon Linux 2023's crypto policy and OpenSSL 3.5"
    end
  end

  # The groups the client sends key shares for, in order of preference
  def key_shares(env)
    server = TCPServer.new("127.0.0.1", 0)
    hello = Thread.new do
      socket = server.accept
      header = socket.read(5)
      socket.read(header.unpack1("@3n"))
    ensure
      socket&.close
    end
    request = "HTTP.get('https://127.0.0.1:#{server.addr[1]}') rescue nil"
    _, errors, status = Open3.capture3(env, RbConfig.ruby, "-rhttp", "-e", request)
    raise errors unless status.success?
    groups_in(key_share_extension(hello.value))
  ensure
    server&.close
  end

  def key_share_extension(hello)
    pos = 4 + 2 + 32                        # handshake header, version, random
    pos += 1 + hello.getbyte(pos)           # session id
    pos += 2 + hello.unpack1("@#{pos}n")    # cipher suites
    pos += 1 + hello.getbyte(pos) + 2       # compression methods, length
    while pos < hello.bytesize
      type, length = hello.unpack("@#{pos}nn")
      return hello.byteslice(pos + 4, length) if type == 0x0033
      pos += 4 + length
    end
    ""
  end

  def groups_in(key_share)
    groups = []
    pos = 2
    while pos < key_share.bytesize
      group, length = key_share.unpack("@#{pos}nn")
      groups << group
      pos += 4 + length
    end
    groups
  end

  it "offers post-quantum key exchange first, beside the classical one" do
    # OpenSSL ignores a missing file, and the system policy with it, so without
    # this check the test would pass with no config at all
    expect(File).to exist(config)
    expect(key_shares("OPENSSL_CONF" => config)).to eq([x25519_mlkem768, x25519])
  end

  it "is needed: the system policy alone is classical" do
    expect(key_shares("OPENSSL_CONF" => nil)).to eq([x25519])
  end

  it "only adds to the system policy's groups" do
    groups = ->(path) { File.read(path)[/^Groups\s*=\s*(\S+)/, 1] }

    expect(groups.(config)).to eq("*X25519MLKEM768:#{groups.(policy)}")
  end
end
