# Read-only validation of the installed configuration shape with v7's actual validator.
require_relative '../Sources/engine'
require 'tmpdir'
Dir.mktmpdir('tizi-compat-') do |dir|
  source = File.read(File.expand_path('../Sources/helper.swift', __dir__))
  guard_source = source[source.index('func validTunInputs')...source.index('func handle(_ fd:')]
  main = File.join(dir,'main.swift')
  File.write(main, "import Foundation\n" + guard_source + <<~'SWIFT')
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let candidate = try JSONSerialization.jsonObject(with: data) as! [String:Any]
    precondition(validTunInputs(candidate))
    for extra: [String:Any] in [["dns":["listen":"127.0.0.1:0"]], ["tun":["enable":true]],
                               ["ipv6":"yes"], ["proxy-providers":["test":[:]]], ["proxies":[["plugin":"x"]]]] {
        precondition(!validTunInputs(candidate.merging(extra) { _,new in new }))
    }
    print("PASS helper accepts TUN schema (ipv6=\(candidate["ipv6"] ?? "nil")) and refuses unsupported input")
  SWIFT
  tester = File.join(dir,'guard')
  abort unless system('/usr/bin/swiftc', main, '-o', tester)
  e = Engine.new
  disk = e.runtime_file
  %w[geoip.dat geosite.dat Country.mmdb].each { |file| FileUtils.cp(File.join(Engine::STATE,file),dir) }
  [true, false].each do |v6|
    candidate = e.dedicated_config(disk, e.instance_variable_get(:@saved).merge('ipv6_entry'=>v6,'dns_policy'=>'ipv4','fast_ipv6'=>false))
    abort "unexpected ipv6=#{candidate['ipv6']}" unless candidate['ipv6'] == v6
    out, err, result = Open3.capture3(tester,stdin_data:JSON.generate(candidate))
    abort "helper validation failed (ipv6=#{v6}): #{err}" unless result.success?
    puts out
    candidate['x-tizi-generation']=SecureRandom.uuid
    config = File.join(dir,"candidate-#{v6}.json")
    File.write(config, JSON.generate(candidate), perm:0600)
    abort "Mihomo rejected candidate ipv6=#{v6}" unless system(File.expand_path('../Vendor/mihomo-user',__dir__),'-t','-d',dir,'-f',config,out:File::NULL,err:File::NULL)
  end
  puts 'PASS Mihomo accepts v7 dual-entry and ipv4-only metadata, no new TUN created'
  settings = e.instance_variable_get(:@saved)
  generated = e.build(settings.dup)
  generated['tun']['enable']=false
  abort 'unexpected drift' unless e.comparable_config(generated) == e.comparable_config(disk)
  puts 'PASS saved state matches runtime except for inactive selector ordering'
end
