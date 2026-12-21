# Run with /usr/bin/ruby tests/audit_regressions.rb. Uses loopback and an independent state directory.
require 'tmpdir'
require 'socket'
require 'timeout'

Dir.mktmpdir('tizi-audit-', '/tmp') do |state|
  state = File.realpath(state)
  ENV['TIZI_STATE_DIR'] = state
  ENV['TIZI_VERGE_DIR'] = File.join(state, 'verge')
  require_relative '../Sources/engine'
  def check(condition, label)
    raise label unless condition
    puts "PASS #{label}"
  end
  def expect_error(message)
    yield
    raise "expected error: #{message}"
  rescue StandardError => error
    raise unless error.message.include?(message) && !error.message.start_with?('expected error:')
  end
  def free_port
    TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
  end
  def persist(path, data)
    File.write(path, JSON.generate(data))
  end
  Engine.send(:remove_const, :PORT)
  Engine.const_set(:PORT, free_port)
  Engine.send(:remove_const, :CORE)
  Engine.const_set(:CORE, File.expand_path('../Vendor/mihomo-user', __dir__))
  class IsolatedEngine < Engine
    attr_accessor :lost_ack, :reject_tun_selection, :reject_tun_reload, :pretend_shared, :fail_settings
    def tun_endpoint; File.join(STATE, 'second.sock'); end
    def tun_active?; File.socket?(tun_endpoint); end
    def helper_version; HELPER_TARGET_VERSION; end
    def local_system_proxy?; false; end
    def check_outbound; true; end
    attr_accessor :samples
    def network_sample; samples.shift || raise('unexpected network probe'); end
    def native_ipv6_possible?; false; end
    def status; {}; end
    def save(settings)
      if fail_settings
        self.fail_settings = false
        raise 'settings fault'
      end
      super
    end
    def api(path, payload = nil, method: nil, socket_path: @socket)
      raise 'TUN rejected' if reject_tun_selection && socket_path == tun_endpoint && payload
      if pretend_shared && path == 'connections'
        return {'connections' => [{'chains' => ['农夫 · 跟随极速版当前线路']}]}
      end
      super
    end
    # Only the privileged transport is substituted. Both config writes, rules and selector readbacks use real Mihomo.
    def helper_command(command, payload = {}, _timeout = 60)
      path = File.join(STATE, 'core1', 'second.json')
      record = JSON.parse(File.read(path))
      version = record.fetch('x-tizi-generation','legacy')
      return {'generation'=>version, 'aaaa'=>record.dig('dns','ipv6'), 'ipv6_entry'=>record['ipv6'] != false, 'owned'=>false} if command=='tun.state'
      raise 'unexpected helper call' unless %w[tun.reload tun.rollback].include?(command)
      raise 'reload fault' if reject_tun_reload && command == 'tun.reload'
      path = File.join(STATE, 'core1', 'second.json')
      raise 'stale operation' unless version == payload['expected']
      next_config = command == 'tun.rollback' ? @previous_tun : payload.fetch('config').merge('x-tizi-generation'=>payload.fetch('generation'))
      @previous_tun = JSON.parse(File.read(path))
      next_config = next_config.merge('tun' => {'enable' => false}, 'external-controller-unix' => tun_endpoint,
                                      'mixed-port' => @previous_tun.fetch('mixed-port'))
      atomic(path, next_config)
      api('configs?force=true', {'path' => path}, socket_path: tun_endpoint)
      raise 'lost ack' if lost_ack && command == 'tun.reload'
    end
  end
  # Two test proxies and no external subscriptions, DNS providers or production assets.
  base = {'proxies' => %w[A B].map { |n| {'type'=>'socks5', 'name'=>n, 'server'=>'127.0.0.1', 'port'=>10000} },
          'rules'=>['MATCH,DIRECT'], 'mode'=>'rule'}
  base['dns'] = {'enable'=>true,'enhanced-mode'=>'redir-host','ipv6'=>false,'nameserver'=>['127.0.0.1']}
  persist(File.join(state, 'source.json'), base)
  endpoint = IsolatedEngine.new
  selector = lambda do |type, names|
    endpoint.comparable_config('proxy-groups'=>[{'name'=>Engine::POLICY,'type'=>type,'proxies'=>names}])
  end
  check(selector.call('select',%w[A B C]) == selector.call('select',%w[A C B]),'manual selector history is not drift')
  check(selector.call('select',%w[A B C]) != selector.call('select',%w[B A C]),'changed active selection detected')
  check(selector.call('fallback',%w[A B C]) != selector.call('fallback',%w[A C B]),'fallback priority remains significant')
  check(selector.call('select',%w[A B C]) != selector.call('select',%w[A B D]),'changed candidates detected')
  check(Engine.allocate.tap { |x| x.define_singleton_method(:helper_version) { Engine::HELPER_TARGET_VERSION } }.tun_endpoint == Engine::HELPER_SOCKET, 'target helper version routes TUN API through helper socket')
  prefs = {'rules'=>'DOMAIN,example.test,当前节点', 'mode'=>'rule', 'source'=>'verge', 'node'=>'A'}
  config = endpoint.build(prefs)
  check(config['rules'].last == 'MATCH,DIRECT' && config['rules'].size == 2, 'white list supplies DIRECT fallback')
  check(prefs['rules'].end_with?("MATCH,DIRECT"), 'normalized rules are saved')
  inherited = endpoint.build(prefs.merge('rule_policy'=>'inherit', 'rules'=>''))
  check(inherited['rules'].last == 'MATCH,当前节点', 'explicit legacy inheritance')
  persist(File.join(state, 'settings.json'), prefs)
  persist(File.join(state, 'runtime.json'), config)
  second = endpoint.dedicated_config(config).merge('tun'=>{'enable'=>false}, 'external-controller-unix'=>endpoint.tun_endpoint, 'mixed-port'=>free_port)
  Dir.mkdir(File.join(state, 'core1'))
  persist(File.join(state, 'core1', 'second.json'), second)

  pids = []
  sockets = []
  begin
    ['runtime.json', 'core1/second.json'].each_with_index do |f,index|
      dir = File.join(state, "core#{index}")
      Dir.mkdir(dir) unless File.directory?(dir)
      pids << Process.spawn(Engine::CORE, '-d', dir, '-f', File.join(state, f), out: File.join(state, "log#{index}"), err: [:child,:out])
      sock = index.zero? ? File.join(state,'control.sock') : endpoint.tun_endpoint
      Timeout.timeout(10) do
        loop do
          begin
            break if endpoint.api('configs',socket_path:sock).key?('mode')
          rescue StandardError
          end
          raise File.read(File.join(state, "log#{index}")) if Process.waitpid(pids.last, Process::WNOHANG)
          sleep 0.1
        end
      end
    end
    engine = IsolatedEngine.new
    echo_server = TCPServer.new('127.0.0.1', 0)
    sockets << echo_server
    echo = Thread.new do
      client = echo_server.accept
      begin
        loop { client.write(client.readpartial(128)) }
      rescue EOFError, IOError
      ensure
        client.close
      end
    end
    conn = TCPSocket.new('127.0.0.1', second['mixed-port'])
    sockets << conn
    dest = "127.0.0.1:#{echo_server.addr[1]}"
    conn.write("CONNECT #{dest} HTTP/1.1\r\nHost: #{dest}\r\n\r\n")
    Timeout.timeout(5) do
      header = conn.gets("\r\n\r\n")
      check(header.include?('200'), 'persistent test tunnel established')
      conn.write('before'); check(conn.read(6) == 'before', 'test tunnel carries data')
    end

    engine.run('choose', {'value'=>'global'})
    engine.run('choose', {'value'=>'rule'})
    engine.run('choose', {'group'=>Engine::POLICY, 'value'=>'B'})
    eps = [File.join(state, 'control.sock'), engine.tun_endpoint]
    check(eps.all? { |ep| engine.selections(ep)[Engine::POLICY] == 'B' }, 'both cores selected B')
    engine.reject_tun_selection = true
    expect_error('TUN rejected') { engine.run('choose', {'group'=>Engine::POLICY,'value'=>'A'}) }
    expect_error('TUN rejected') { engine.run('choose', {'value'=>'global'}) }
    engine.reject_tun_selection = false
    check(eps.all? { |ep| engine.selections(ep)[Engine::POLICY] == 'B' && engine.api('configs',socket_path:ep)['mode']=='rule' }, 'partial mode and selector writes rolled back')

    v4 = {'key'=>'one','kind'=>'仅 IPv4'}
    dual = {'key'=>'two','kind'=>'双栈'}
    engine.samples = [v4,dual]
    expect_error('网络未稳定') { engine.run('dns-policy', {'policy'=>'auto','key'=>'one'}) }
    check(engine.tun_state['aaaa']==true, 'network changes mid-probe preserve DNS')
    engine.samples = [v4,v4]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'one'})
    check(engine.tun_state['aaaa']==false && engine.tun_state['ipv6_entry']==false && engine.consistency(true)=='双端一致','v4-only disables IPv6 entry and AAAA without touching whitelist or selectors')
    v6_off = -> { engine.tun_state['ipv6_entry'] == false }
    check(!engine.rule_rows(eps.last).include?(NetworkHealth::FAST_ROW) && !engine.rule_rows(eps.first).include?(NetworkHealth::FAST_ROW), 'no legacy REJECT fast rule needed when IPv6 entry is detached')
    check(engine.rule_rows(eps.last)[-2] == ['Domain','example.test',Engine::POLICY], 'explicit proxy retains priority')
    %w[custom inherit].each do |policy|
      other = engine.dedicated_config(config, prefs.merge('ipv6_entry'=>false,'dns_policy'=>'ipv4','rule_policy'=>policy))
      check(other['ipv6'] == true && !other['rules'].include?(NetworkHealth::FAST_RULE), "keeps IPv6 entry in #{policy}")
    end
    revision = engine.tun_state['generation']
    engine.samples = [dual,dual]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'two'})
    check(engine.tun_state['aaaa']==true && engine.tun_state['ipv6_entry']==true && engine.tun_state['generation']!=revision,'dual stack restores IPv6 entry and AAAA and revision advances')
    check(!v6_off.call, 'dual stack reattaches IPv6 entry')
    expect_error('后续变更') { engine.restore_tun(revision,'legacy',{},[],'rule') }
    check(engine.tun_state['aaaa']==true && engine.tun_state['ipv6_entry']==true,'stale undo refused')
    engine.samples = [dual]
    expect_error('网络已变化') { engine.run('dns-policy', {'policy'=>'auto','key'=>'one'}) }
    check(engine.classify_network({4=>true,6=>true},{'tcp4'=>'已往返','udp4'=>'已往返','tcp6'=>'超时'})=='待确认','IPv6 timeout does not imply IPv4-only')
    check(engine.classify_network({4=>nil,6=>true},{'tcp6'=>'已往返'})=='IPv6 可达','IPv6-only networks keep AAAA')
    check(engine.classify_network({4=>true,6=>nil},{'tcp4'=>'已往返','udp4'=>'超时'})=='待确认','unknown UDP does not trigger adaptation')
    failures = {'tcp4'=>'已往返','udp4'=>'已往返','tcp6'=>'物理接口无路由','udp6'=>'物理接口无路由',
                'ipv6_checks'=>['物理接口无路由','超时','不可达','超时']}
    links = {4=>true,6=>true}
    kind = engine.classify_network(links, failures)
    check(kind=='IPv6 探测失败' && engine.desired_aaaa(kind)==false, 'assigned IPv6 with all four checks failing can prefer IPv4')
    partial = failures.merge('ipv6_checks'=>%w[不可达 超时 已往返 超时], 'udp6'=>'已往返')
    check(engine.desired_aaaa(engine.classify_network(links,partial)).nil?, 'one UDP success vetoes suppression')
    check(engine.classify_network(links,failures.merge('udp4'=>'超时'))=='待确认','failed IPv4 checks veto suppression')
    check(engine.classify_network(links,failures.merge('ipv6_checks'=>%w[不可达 超时 探测异常 超时]))=='待确认','probe exceptions do not count as route failures')
    outage = {'key'=>'two','kind'=>kind}
    engine.samples = [outage,dual]
    expect_error('网络未稳定') { engine.run('dns-policy', {'policy'=>'auto','key'=>'two'}) }
    check(engine.tun_state['aaaa'], 'one bad round cannot change DNS')
    engine.samples = [outage,outage]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'two'})
    check(!engine.tun_state['aaaa'] && !v6_off.call, 'failed probes with assigned IPv6 suppress AAAA but keep IPv6 entry')
    engine.samples = [v4,v4]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'one','background'=>true})
    check(v6_off.call, 'automatic update detaches IPv6 entry on IPv4-only network')
    uncertain = {'key'=>'two','kind'=>'待确认'}
    engine.samples = [uncertain,uncertain]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'two','background'=>true})
    check(!v6_off.call && !engine.tun_state['aaaa'], 'uncertain network reattaches IPv6 entry while keeping DNS')
    engine.samples = [dual,dual]
    engine.run('dns-policy', {'policy'=>'auto','key'=>'two','background'=>true})
    check(engine.tun_state['aaaa'] && !v6_off.call, 'automatic recovery on restored IPv6')
    engine.samples = [v4,v4]
    engine.lost_ack = true
    expect_error('lost ack') { engine.run('dns-policy', {'policy'=>'ipv4'}) }
    engine.lost_ack = false
    check(engine.tun_state['aaaa'] && !v6_off.call && JSON.parse(File.read(File.join(state,'settings.json')))['dns_policy']=='auto','manual DNS failure restores old policy')
    check(!v6_off.call && engine.consistency(true)=='双端一致','lost acknowledgement rolled back IPv6 entry state')
    engine.samples = [dual,dual]
    engine.run('dns-policy', {'policy'=>'ipv4'})
    check(!v6_off.call && !engine.tun_state['aaaa'], 'manual DNS on dual stack keeps IPv6 entry')
    engine.samples = [v4,dual]
    expect_error('网络未稳定') { engine.run('dns-policy', {'policy'=>'ipv4','key'=>'one','background'=>true}) }
    check(!v6_off.call, 'network transition cannot detach IPv6 entry')
    engine.samples = [v4,v4]
    engine.run('dns-policy', {'policy'=>'ipv4','key'=>'one','background'=>true})
    check(v6_off.call && engine.consistency(true)=='双端一致', 'manual policy detaches IPv6 entry even if AAAA already suppressed')
    saved = JSON.parse(File.read(File.join(state,'settings.json')))
    after_restart = IsolatedEngine.new.dedicated_config(engine.runtime_file, saved.merge('ipv6_entry'=>true))
    check(saved['dns_policy']=='ipv4' && saved['ipv6_entry']==false && !engine.tun_state['aaaa'] && after_restart['ipv6'] && !after_restart.dig('dns','ipv6'), 'manual preference persists and fresh TUN starts dual-entry until re-verified')
    engine.samples = [v4,v4]
    manual_rev = engine.tun_state['generation']
    engine.run('dns-policy', {'policy'=>'ipv4'})
    check(engine.tun_state['generation']==manual_rev,'same preference skips reload')
    expect_error('自动策略已取消') { engine.run('dns-policy', {'policy'=>'auto','background'=>true}) }
    check(engine.tun_state['generation']==manual_rev,'old background event cannot override manual preference')
    engine.samples = [dual,dual]
    engine.run('dns-policy', {'policy'=>'ipv4','key'=>'two','background'=>true})
    check(!v6_off.call && !engine.tun_state['aaaa'], 'native IPv6 recovery reattaches IPv6 entry while keeping manual DNS preference')
    engine.samples = [v4,v4]
    engine.run('dns-policy', {'policy'=>'ipv4'})
    check(v6_off.call, 're-detaches IPv6 entry on IPv4-only')
    engine.run('dns-policy', {'policy'=>'dual'})
    check(!v6_off.call, 'manual dual reattaches IPv6 entry immediately')
    check(engine.tun_state['aaaa'] && engine.consistency(true)=='双端一致','manual return to dual stack')
    cross = IsolatedEngine.new
    def cross.set_capture_proxy(enabled); @released = !enabled; end
    File.write(File.join(state,'system-proxy-requested'),'true')
    cross.switch_capture('tun')
    check(cross.instance_variable_get(:@released) && !File.exist?(File.join(state,'system-proxy-requested')),'release owned Wi-Fi after switching to ethernet')
    fixture = File.join(state, 'source.yaml')
    persist(fixture, {'proxies'=>[{'name'=>'C','type'=>'socks5','server'=>'127.0.0.1','port'=>10001}]})
    engine.reject_tun_reload = true
    2.times { expect_error('reload fault') { IsolatedEngine.new.tap { |e| e.reject_tun_reload=true }.run('sub-import-file', {'file'=>fixture}) } }
    check(!File.exist?(File.join(state,'subscriptions.json')) && Dir[File.join(state,'subs','*')].empty?, 'failed imports leave no catalog or node files')
    engine.reject_tun_reload = false
    engine.lost_ack = true
    expect_error('lost ack') { engine.run('apply', {'rules'=>'DOMAIN,lost.test,当前节点'}) }
    engine.lost_ack = false
    check(engine.consistency(true)=='双端一致' && !File.exist?(engine.pending_path), 'lost reply after successful TUN reload reconciled before rollback')
    engine.fail_settings = true
    expect_error('settings fault') { engine.run('apply', {'rules'=>'DOMAIN,changed.test,当前节点'}) }
    check(eps.all? { |ep| engine.api('rules',socket_path:ep)['rules'].none? { |r| r['payload']=='changed.test' } }, 'persistence failure restores both rule sets')
    IsolatedEngine.new.run('sub-import-file', {'file'=>fixture})
    check(eps.all? { |ep| engine.api('proxies', socket_path:ep)['proxies'].key?('C') }, 'subscription published to both cores')
    IsolatedEngine.new.run('apply', {'rules'=>'DOMAIN,new.test,当前节点'})
    check(eps.all? { |ep| engine.api('rules',socket_path:ep)['rules'].any? { |r| r['payload']=='new.test' } }, 'both rule sets updated')
    Timeout.timeout(5) { conn.write('after'); check(conn.read(5)=='after', 'same TCP connection survives config changes and rollback') }
    expect_error('订阅不存在') { IsolatedEngine.new.run('sub-remove', {'id'=>''}) }
    ids = JSON.parse(File.read(File.join(state,'subscriptions.json'))).map { |s| s['id'] }
    check(ids.size==1,'one successful import, no duplicate retries')
    IsolatedEngine.new.run('sub-remove',{'id'=>ids.first})
    check(eps.all? { |ep| !engine.api('proxies',socket_path:ep)['proxies'].key?('C') },'removal reaches both cores')
    engine.pretend_shared = true
    expect_error('已跳过测速') { engine.check_shared_apex }
    check(true,'shared upstream blocks Apex switching')
    names = %w[A B C D E]
    farm = {'proxies'=>[{'name'=>'跟随极速版当前线路'}]}
    persist(File.join(state,'apex-nodes-cache.json'), names)
    bridge_meta = {'bridge_digest'=>Digest::SHA256.hexdigest(JSON.generate(names)),'tested_at'=>(Time.now-10).iso8601}
    persist(File.join(state,'ranking.json'), {'named_apex'=>true,'checked_at'=>'2026-11-30T10:00:00Z','results'=>names.map.with_index { |n,i| bridge_meta.merge('name'=>n,'codex_ms'=>10+i,'agy_ms'=>10+i) }})
    persist(File.join(state,'apex-progress.json'), {'updated_at'=>'2026-12-01T10:00:00Z','results'=>[bridge_meta.merge('name'=>'A','tested_at'=>Time.now.iso8601)]})
    check(engine.merged_farm_ranking(farm)['top'].map { |r| r['name'] } == %w[B C D], 'new failed result supersedes old score and list is top three')

    # Verify TUN sniffer hardening: REALITY/VLESS servername added to skip-domain and TLS override-destination disabled
    reality_cfg = {
      'proxies' => [{'name' => 'R1', 'type' => 'vless', 'server' => 'node.example.test', 'port' => 443, 'servername' => 'www.apple.com'}],
      'sniffer' => {'enable' => true, 'sniff' => {'TLS' => {'ports' => [443, 8443]}}},
      'tun' => {'enable' => false},
      'dns' => {'ipv6' => false},
      'rules' => ['MATCH,DIRECT']
    }
    tun_out = engine.dedicated_config(reality_cfg)
    check(tun_out['ipv6'] && tun_out.dig('dns', 'ipv6') && tun_out.dig('tun', 'inet6-address') == [] &&
          reality_cfg.dig('dns', 'ipv6') == false && tun_out['rules'].last == 'MATCH,DIRECT',
          'IPv6 uses the dedicated listener and preserves whitelist fallback and local DNS settings')
    check(tun_out.dig('sniffer', 'override-destination') == false &&
          tun_out.dig('sniffer', 'sniff', 'TLS', 'override-destination') == false &&
          Array(tun_out.dig('sniffer', 'skip-domain')).include?('www.apple.com'),
          'TUN sniffer disables TLS override-destination and skips REALITY servername')

    # Verify standalone apex-standalone.yaml auto-detection and score merging
    standalone_yaml = File.join(state, 'apex-standalone.yaml')
    persist(standalone_yaml, {'proxies' => [
      {'name' => 'B', 'type' => 'vless', 'server' => 'example.net', 'port' => 11701, 'uuid' => '00000000-0000-0000-0000-000000000000', 'tls' => true, 'servername' => 'sni.test'},
      {'name' => 'C', 'type' => 'vless', 'server' => 'example.net', 'port' => 11702, 'uuid' => '00000000-0000-0000-0000-000000000000', 'tls' => true, 'servername' => 'sni2.test'}
    ]})
    standalone_engine = IsolatedEngine.new
    st_entries, st_proxies = standalone_engine.unified_catalog
    farm_entries = st_entries.select { |e| e['source'] == 'farm' }
    check(farm_entries.size == 2 && farm_entries.none? { |e| e['apex_virtual'] } &&
          st_proxies.any? { |p| p['name'] == '农夫 · B' && p['type'] == 'vless' },
          'apex-standalone.yaml loads native non-virtual VLESS nodes')
    check(standalone_engine.merged_farm_ranking(standalone_engine.farmer('')).empty?,
          'shared bridge scores cannot be reused for native nodes')
    s = JSON.parse(File.read(File.join(state,'settings.json')))
    s.merge!('source'=>'farm','node'=>'B')
    standalone_engine.build(s)
    check(s['marker']=='农夫 · B', 'source identity wins over duplicate runtime name')
    native = standalone_engine.nodes(standalone_engine.farmer(''))
    runner = Ranking.new(nil, native, %w[B C], base['dns'])
    def runner.test(name)
      {'name'=>name,'codex_ms'=>15,'agy_ms'=>20,'score'=>20,'tested_at'=>Time.now.iso8601}
    end
    report = runner.run.merge('named_apex'=>true)
    persist(File.join(state,'ranking.json'), report)
    check(standalone_engine.merged_farm_ranking(standalone_engine.farmer(''))['top'].size == 2,'verified native scores usable')
    changed = native.first.merge('port'=>9999)
    check(standalone_engine.merged_farm_ranking({'proxies'=>[changed]}).empty?, 'deleted and changed endpoints cannot reuse stale scores')
    check(!runner.valid?(report['results'].first.merge('tested_at'=>(Time.now-700000).iso8601)), 'expired scores invalid')
    expect_error('仅含 proxy-providers') { engine.parse_subscription_content('{"proxy-providers":{"example":{}}}') }
    check(true,'provider-only input rejected before publishing')
    standalone_engine.run('repair', {})
    standalone_engine.run('choose', {'group'=>Engine::POLICY, 'value'=>'农夫 · B'})
    standalone_engine.run('choose', {'group'=>Engine::POLICY_OPENAI, 'value'=>'农夫 · B'})
    standalone_engine.run('apply', {'rules'=>'DOMAIN,another.test,当前节点'})
    check(eps.all? { |ep| standalone_engine.selections(ep).values_at(Engine::POLICY,Engine::POLICY_OPENAI)==['农夫 · B','农夫 · B'] },'both cores keep same-name default and OpenAI nodes after rule edits')
    stale = standalone_engine.runtime_file
    stale['rules'][0] = 'DOMAIN,stale.test,当前节点'
    persist(File.join(state,'runtime.json'),stale)
    standalone_engine.migrate_runtime(true)
    check(standalone_engine.instance_variable_get(:@reconcile_warning) && standalone_engine.consistency(true)!='双端一致','startup detects stale rules without mutating running cores')
    standalone_engine.run('repair', {})
    check(standalone_engine.consistency(true)=='双端一致', 'explicit reconciliation restores consistent generation')
    Timeout.timeout(5) { conn.write('final'); check(conn.read(5)=='final', 'persistent connection survives DNS adaptation, rollback and reconciliation') }
    FileUtils.rm_f(standalone_yaml)
  ensure
    sockets.reverse_each(&:close)
    pids.each { |pid| Process.kill('TERM',pid) rescue nil }
    pids.each { |pid| Process.wait(pid) rescue nil }
  end
end
