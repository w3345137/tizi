# Real Mihomo rule matching, with loopback SOCKS listeners and no outbound access.
require 'tmpdir'
require 'ipaddr'
Dir.mktmpdir('tizi-v6-', '/tmp') do |dir|
  ENV['TIZI_STATE_DIR'] = dir
  require_relative '../Sources/engine'
  engine = Engine.new
  reserved = Array.new(2) { TCPServer.new('127.0.0.1',0) }
  ports = reserved.map { |s| s.addr[1] }
  socket = File.join(dir,'control.sock')
  listeners = %w[tizi-ipv6 other].zip(ports).map do |name,port|
    {'name'=>name, 'listen'=>'127.0.0.1', 'port'=>port, 'type'=>'socks'}
  end
  # Reject all controls too. The hit counters identify which policy won.
  config = {'mode'=>'rule','ipv6'=>true,'external-controller-unix'=>socket,'listeners'=>listeners,
            'rules'=>['IP-CIDR6,2001:db8::2/128,REJECT,no-resolve', NetworkHealth::FAST_RULE, 'MATCH,REJECT']}
  file = File.join(dir,'config.json')
  File.write(file, JSON.generate(config))
  reserved.each(&:close)
  pid = Process.spawn(File.expand_path('../Vendor/mihomo-user',__dir__), '-d',dir,'-f',file,
                      out: File.join(dir,'log'),err: [:child,:out])
  begin
    160.times do
      break if File.socket?(socket) && ports.all? { |port| TCPSocket.open('127.0.0.1',port) { true } rescue false }
      sleep 0.05
    end
    raise 'rule readback mismatch' unless engine.rule_rows(socket)[1] == NetworkHealth::FAST_ROW
    counts = -> { engine.api('rules')['rules'].map { |row| row.fetch('extra').fetch('hitCount') } }
    [[0,'2001:db8::1',1],[0,'2001:db8::2',0],[1,'2001:db8::1',2],[0,'fd00::1',2],
     [0,'64:ff9b::c000:201',2],[0,'192.0.2.1',2],[0,'example.test',2]].each do |listener,host,index|
      dest = if host == 'example.test'
               [3,host.size].pack('CC') + host
             else
               address = IPAddr.new(host)
               [address.ipv6? ? 4 : 1].pack('C') + address.hton
             end
      wanted = counts.call
      wanted[index] += 1
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Timeout.timeout(2) do
        TCPSocket.open('127.0.0.1', ports[listener]) do |s|
          s.write([5,1,0].pack('C*'))
          raise 'handshake' unless s.read(2) == [5,0].pack('C*')
          s.write([5,1,0].pack('C*') + dest + [443].pack('n'))
          raise 'connect' unless s.read(10).start_with?([5,0].pack('C*'))
          begin
            s.write('hello')
            raise 'unexpected reply' unless s.read(1).nil?
          rescue Errno::ECONNRESET, Errno::EPIPE
          end
        end
      end
      ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
      raise "wrong route for #{host}" unless counts.call == wanted
      puts "PASS #{listeners[listener]['name']} #{host} rule #{index} in #{ms.round(1)} ms"
    end
  rescue StandardError
    warn File.read(File.join(dir,'log'))
    raise
  ensure
    Process.kill('TERM', pid) rescue nil
    Process.wait(pid)
  end
end
