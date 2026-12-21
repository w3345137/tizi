# Exercise the packaged shell's reload/rollback and Geo commit paths with
# temporary files, simulated interfaces and a stubbed control transport.
require 'tmpdir'
require 'fileutils'
require 'json'
require 'digest'
require 'open3'
Dir.mktmpdir('tizi-tun-test-') do |root|
  root = File.realpath(root)
  base = File.join(root,'tun')
  FileUtils.mkdir_p(File.join(base,'current'))
  script = File.read(File.expand_path('../Sources/tun.sh',__dir__))
  script = script.sub(/^base=.*$/,"base=\"#{base}\"").sub(/^legacy=.*$/,"legacy=\"#{root}/legacy\"")
  script = script.sub(/^running\(\).*$/, 'running() { return 0; }').gsub('[ -S "$sock" ]','[ -f "$sock" ]')
  %w[/sbin/ifconfig /sbin/route /usr/bin/curl].each { |cmd| script.gsub!(cmd, File.join(root,File.basename(cmd))) }
  File.write(File.join(root,'test.sh'),script)
  def make_tool(root,name,code)
    file=File.join(root,name)
    File.write(file,"#!/bin/bash\nset -eu\ncd \"$(dirname \"$0\")\"\n"+code)
    File.chmod(0700,file)
  end
  make_tool(root,'ifconfig',<<~'SH')
    case "$1" in
      utun478) echo 'inet 198.18.0.1' ;;
      utun479)
        if grep -q 'tizi-ipv6' applied.json 2>/dev/null || grep -q 'stale-v6' tun/current/config.json 2>/dev/null; then
          echo 'inet6 fdfe:dcba:9876::1 '
        else
          exit 1
        fi
        ;;
    esac
  SH
  make_tool(root,'route',<<~'SH')
    if grep -q 'broken' tun/current/config.json; then echo 'interface: en0'
    elif [[ "$*" == *-inet6* ]]; then
      if grep -q 'tizi-ipv6' applied.json 2>/dev/null || grep -q 'stale-v6' tun/current/config.json 2>/dev/null; then
        echo 'interface: utun479'
      else
        echo 'route: writing to routing socket: not in table' >&2
        exit 1
      fi
    else echo 'interface: utun478'; fi
  SH
  make_tool(root,'curl',<<~'SH')
    if [[ "$*" == *configs/geo* ]]; then
      for name in geoip.dat geosite.dat Country.mmdb; do printf fresh >"tun/current/$name"; done
    else
      cp tun/current/config.json applied.json
    fi
  SH
  FileUtils.touch(File.join(root,'legacy'))
  config = File.join(base,'current/config.json')
  candidate = File.join(root,'candidate')
  stable = JSON.generate('listeners'=>[{'name'=>'tizi-ipv6'}],'generation'=>'stable')
  v4only = JSON.generate('generation'=>'v4only')
  File.write(config,stable)
  File.write(File.join(root,'applied.json'),stable)
  run = lambda do |action,*args|
    _,err,status = Open3.capture3('/bin/bash',File.join(root,'test.sh'),action,'501',*args)
    raise err if status.exitstatus == 2
    status.success?
  end
  File.write(candidate,stable.sub('stable','broken'))
  raise if run.call('reload',candidate)
  raise unless File.read(config)==stable && File.read(File.join(root,'applied.json'))==stable
  puts 'PASS listener failure detected despite successful HTTP response; prior config reloaded'
  File.write(candidate,stable.sub('stable','next'))
  raise unless run.call('reload',candidate) && File.read(config)==File.read(candidate)
  raise unless run.call('rollback') && File.read(config)==stable
  puts 'PASS shell commits and restores previous generation'
  File.write(candidate,JSON.generate('generation'=>'stale-v6'))
  raise if run.call('reload',candidate)
  raise unless File.read(config)==stable && File.read(File.join(root,'applied.json'))==stable
  puts 'PASS stale utun479 after detach triggers rollback'
  File.write(candidate,v4only)
  raise unless run.call('reload',candidate) && File.read(config)==v4only
  puts 'PASS hot detach of utun479 verified'
  File.write(candidate,stable)
  raise unless run.call('reload',candidate) && File.read(config)==stable
  puts 'PASS hot reattach of utun479 verified'
  files = %w[geoip.dat geosite.dat Country.mmdb].map { |n| File.join(base,'current',n) }
  files.each { |f| File.write(f,'old') }
  hash = Digest::SHA256.hexdigest('fresh')
  raise if run.call('geo',hash,hash,'wrong')
  raise unless files.all? { |f| File.read(f)=='old' }
  puts 'PASS differing Geo digests restore all three assets'
  raise unless run.call('geo',hash,hash,hash) && files.all? { |f| File.read(f)=='fresh' }
  puts 'PASS matching Geo digests publish the complete set'
end
