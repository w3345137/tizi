# frozen_string_literal: true
require 'ipaddr'

# Read-only probes. Never fall back to the default (possibly virtual) interface.
module NetworkHealth
  ENDPOINTS = {4 => %w[223.5.5.5 1.1.1.1], 6 => %w[2400:3200::1 2606:4700:4700::1111]}.freeze
  def desired_aaaa(kind)
    case kind
    when '仅 IPv4', 'IPv6 探测失败' then false
    when '双栈', 'IPv6 可达' then true
    end
  end

  def physical_links
    out, ok = Open3.capture2('/usr/sbin/scutil', '--nwi')
    raise '系统网络状态不可用' unless ok.success?
    links = Socket.getifaddrs
    [4, 6].to_h do |version|
      raise '网络接口信息不完整' unless out.include?("IPv#{version} network interface information")
      section = out.split("IPv#{version} network interface information", 2).last.to_s.split('REACH :', 2).first
      name = section.to_s[/^\s*(en\d+)\s+: flags/, 1]
      link = links.find do |i|
        addr = i.addr
        i.name == name && addr && (version == 4 ? addr.ipv4? : addr.ipv6? && !addr.ipv6_linklocal? && !addr.ipv6_loopback?)
      end
      [version, link && [name, link.ifindex, link.addr.ip_address]]
    end
  end

  def network_key(links)
    Digest::SHA256.hexdigest(JSON.generate(links))[0, 16]
  end

  def physical_probe(version, link, udp, ip)
    return '无接口' unless link
    route, _, ok = Open3.capture3('/sbin/route','-n','get',version == 4 ? '-inet' : '-inet6','-ifscope',link.first,ip)
    return '物理接口无路由' unless ok.success? && route[/interface:\s*(\S+)/, 1] == link.first
    socket = Socket.new(version == 4 ? :INET : :INET6, udp ? :DGRAM : :STREAM)
    # Darwin SDK netinet/in.h IP_BOUND_IF and netinet6/in6.h IPV6_BOUND_IF.
    socket.setsockopt(version == 4 ? Socket::IPPROTO_IP : Socket::IPPROTO_IPV6, version == 4 ? 25 : 125, link[1])
    socket.bind(Socket.sockaddr_in(0, link[2]))
    Timeout.timeout(2.5) do
      socket.connect(Socket.sockaddr_in(udp ? 53 : 443, ip))
      if udp
        nonce = SecureRandom.random_bytes(2)
        query = nonce + [0x0100,1,0,0,0].pack('n*') + "\x07example\x03com\0".b + [1,1].pack('n*')
        socket.send(query, 0)
        packet = socket.recv(1500)
        return '应答异常' unless packet.bytesize >= query.size && packet.start_with?(nonce) &&
          (packet.getbyte(2) & 128) != 0 && packet[12,query.size-12] == query[12..-1]
      end
    end
    '已往返'
  rescue Timeout::Error, Errno::ETIMEDOUT
    '超时'
  rescue Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ECONNREFUSED
    '不可达'
  rescue SystemCallError, SocketError
    '探测异常'
  ensure
    socket.close if socket
  end

  def classify_network(links, results)
    v4 = results['tcp4'] == '已往返'
    v6 = results['tcp6'] == '已往返'
    return '双栈' if v4 && v6
    return 'IPv6 可达' if v6
    return '仅 IPv4' if v4 && links[4] && !links[6] && results['udp4'] == '已往返' && !native_ipv6_possible?
    checks = results.fetch('ipv6_checks', [])
    if links[4] && links[6] && v4 && results['udp4'] == '已往返' &&
       checks.size == ENDPOINTS[6].size * 2 && checks.all? { |v| %w[物理接口无路由 不可达 超时].include?(v) }
      return 'IPv6 探测失败'
    end
    '待确认'
  end

  # A timeout alone is never evidence for suppressing AAAA. Include secondary
  # interfaces and IPv6-only/NAT64 networks in this conservative veto.
  def native_ipv6_possible?
    Socket.getifaddrs.any? do |i|
      next false unless i.name.start_with?('en','bridge','pdp_ip') && i.addr && i.addr.ipv6?
      address = IPAddr.new(i.addr.ip_address.split('%').first)
      IPAddr.new('2000::/3').include?(address) || IPAddr.new('64:ff9b::/96').include?(address)
    end
  end

  def network_sample
    links = physical_links
    jobs = [4,6].product([false,true]).to_h do |version, udp|
      probe = Thread.new do
        answers = []
        ENDPOINTS.fetch(version).each do |ip|
          answers << physical_probe(version, links[version], udp, ip)
          break if answers.last == '已往返'
        end
        answers
      end
      ["#{udp ? 'udp' : 'tcp'}#{version}", probe]
    end
    results = jobs.transform_values(&:value)
    data = results.transform_values do |answers|
      answers.include?('已往返') ? '已往返' : (answers.uniq.one? ? answers.first : '未通过')
    end
    data['ipv6_checks'] = results['tcp6'] + results['udp6']
    kind = links == physical_links ? classify_network(links, data) : '待确认'
    data.merge('kind'=>kind, 'recommended_aaaa'=>desired_aaaa(kind), 'key'=>network_key(links), 'interface'=>links.values.compact.map(&:first).uniq.join(' / '),
               'sampled'=>Time.now.to_i)
  end

  def rule_rows(ep)
    api('rules',socket_path:ep).fetch('rules').map { |r| r.values_at('type','payload','proxy') }
  end

  # Legacy rule row kept only for smooth upgrade verification before the first v7 reload.
  FAST_RULE = 'AND,((IN-NAME,tizi-ipv6),(NETWORK,tcp),(DOMAIN-REGEX,^$),(IP-CIDR6,2000::/3,no-resolve)),REJECT'
  FAST_ROW = ['AND','((InName,tizi-ipv6) && (Network,tcp) && (DomainRegex,^$) && (IPCIDR,2000::/3))','REJECT'].freeze

  def fallback_eligible?(settings, terminal)
    %w[ipv4 auto].include?(settings['dns_policy']) && settings['rule_policy'] == 'whitelist' &&
      terminal == 'MATCH,DIRECT'
  end

  def expected_tun_rows(rows, settings = @saved)
    prefix = %w[mihomo-user ApexCore bindrive-tsnet].map { |n| ['ProcessName', n, 'DIRECT'] }
    result = prefix + rows.reject { |rule| prefix.include?(rule) }
    result.insert(-2, FAST_ROW) if settings['fast_ipv6'] == true
    result
  end

  def rule_match?(lines, rows)
    return false unless lines.length == rows.length
    lines.zip(rows).all? do |line, (type,payload,target)|
      fields = line.split(',')
      fields.pop if fields.last == 'no-resolve'
      policy = fields.pop
      kind = fields.shift.delete('-').upcase.sub(/IPCIDR6$/, 'IPCIDR')
      next false unless policy == target && kind == type.upcase
      raw = fields.join(',')
      if %w[AND OR NOT].include?(kind)
        normalize = ->(s) { s.gsub(/(\)\s*(?:&&|\|\|)\s*\()/, '),(').gsub(/\b(?:DST-PORT|DOMAIN-SUFFIX|DOMAIN-KEYWORD|PROCESS-NAME|IP-CIDR6?)\b/i) { |m| m.delete('-') }.downcase }
        normalize.call(raw) == normalize.call(payload)
      else
        raw == payload.to_s
      end
    end
  end

  def consistency(tun)
    disk = runtime_file
    return '缺少运行配置' unless disk
    if @saved['config_digest'] && @saved['config_digest'] != Digest::SHA256.hexdigest(JSON.generate(disk))
      return '磁盘版本不符'
    end
    rows = rule_rows(@socket)
    return '磁盘与本地规则不符' unless rule_match?(disk.fetch('rules'), rows)
    mode = api('configs')['mode']
    return '本地模式不符' unless mode == disk['mode']
    choices = selections(@socket)
    groups = [Engine::POLICY,Engine::POLICY_OPENAI,Engine::POLICY_GOOGLE]
    return '本地节点不符' unless groups.all? { |g| choices[g] && choices[g] == disk['proxy-groups'].find { |x| x['name']==g }&.dig('proxies',0) }
    return '仅本地' unless tun
    ep = tun_endpoint
    return '双端规则不符' unless expected_tun_rows(rows) == rule_rows(ep)
    return '双端模式不符' unless api('configs', socket_path:ep)['mode'] == mode
    remote = selections(ep)
    return '双端节点不符' unless groups.all? { |g| choices[g] == remote[g] }
    '双端一致'
  rescue StandardError
    '读回失败'
  end

  def tun_state
    helper_command('tun.state', {}, 95)
  end

  # Switching moves the active item to the front. Only the remaining entries
  # of our manual selectors may be reordered. Keep fallback priority intact.
  def comparable_config(config)
    groups = Array(config['proxy-groups']).map do |group|
      names = group['proxies']
      next group unless group['type'] == 'select' && names.is_a?(Array) && names.size > 1 &&
        [Engine::POLICY, Engine::POLICY_OPENAI, Engine::POLICY_GOOGLE].include?(group['name'])
      group.merge('proxies' => names.take(1) + names.drop(1).sort)
    end
    config.merge('proxy-groups'=>groups)
  end

  def health
    info = network_sample
    tun = !!tun_active?
    info['consistency'] = consistency(tun)
    if info['consistency'] == '双端一致' || info['consistency'] == '仅本地'
      begin
        disk = runtime_file
        candidate = build(@saved.dup)
        keys = %w[rules proxies mode proxy-groups]
        unless comparable_config(disk).slice(*keys) == comparable_config(candidate).slice(*keys)
          info['consistency'] = '保存配置待核对'
        end
      rescue StandardError
        info['consistency'] = '配置生成异常'
      end
    end
    info['policy'] = @saved.fetch('dns_policy','dual')
    info['intent'] = @saved['capture_intent'] || (@saved['tun'] ? 'tun' : nil)
    info['pending'] = File.exist?(pending_path)
    info['tun'] = tun
    route4, _, ok4 = Open3.capture3('/sbin/route','-n','get','-inet','192.0.2.1')
    info['v4_entry'] = tun && ok4 && route4[/interface:\s*(\S+)/,1] == Engine::DEVICE
    if tun
      seen = api('connections',socket_path:tun_endpoint).fetch('connections', [])
      info['responses'] = ['DEFAULT-TUN','tizi-ipv6'].map do |name|
        seen.count { |item| item.dig('metadata','inboundName') == name && item['download'].to_i > 0 }
      end
    end
    route, _, ok = Open3.capture3('/sbin/route','-n','get','-inet6','2001:db8::1')
    info['v6_entry'] = tun && ok && route[/interface:\s*(\S+)/,1] == 'utun479'
    if tun && helper_version == Engine::HELPER_TARGET_VERSION
      state = tun_state
      info['aaaa'] = state['aaaa']
      info['ipv6_entry'] = state.fetch('ipv6_entry', true)
      info['fast_ipv6'] = @saved['fast_ipv6'] == true
      if info['consistency'] == '双端一致' && disk.dig('dns','enable')
        want_v6_entry = !(info['kind'] == '仅 IPv4' && fallback_eligible?(@saved, disk['rules'].last))
        dns_change = info['policy'] == 'auto' && !info['recommended_aaaa'].nil? && info['recommended_aaaa'] != state['aaaa']
        info['needs_update'] = dns_change || want_v6_entry != info['ipv6_entry'] || info['fast_ipv6']
      end
      info['generation'] = state['generation']
      info['owned'] = state['owned']
      info['geo'] = state.fetch('geo',{}).size == 3 && state['geo'].all? do |file, digest|
        path = File.join(Engine::STATE,file)
        File.file?(path) && Digest::SHA256.file(path).hexdigest == digest
      end
      if @saved['generation'] && @saved['generation'] != info['generation']
        info['consistency'] = '配置版本不符'
      end
    end
    info
  end

  def dns_policy(input)
    policy = input.fetch('policy')
    raise '未知 DNS 策略' unless %w[dual ipv4 auto].include?(policy)
    raise '请在 TUN 规则模式中设置' unless tun_active? && api('configs')['mode']=='rule' && !local_system_proxy?
    raise '请先升级助手 v7' unless helper_version == Engine::HELPER_TARGET_VERSION
    raise '请先核对双端配置' unless consistency(true) == '双端一致' && !File.exist?(pending_path)
    state = tun_state
    raise 'TUN 版本已变化' if @saved['generation'] && state['generation'] != @saved['generation']
    raise '自动策略已取消' if input['background'] && @saved['dns_policy'] != policy
    disk = runtime_file
    raise '当前内核 DNS 未启用' unless disk.dig('dns','enable')
    s = @saved.merge('dns_policy'=>policy, 'tun'=>true)
    enabled = policy != 'ipv4'
    want_v6_entry = true
    current_v6_entry = state.fetch('ipv6_entry', true)
    eligible = fallback_eligible?(s, disk['rules'].last)
    if policy == 'auto' || eligible
      first = network_sample
      if (policy == 'auto' || input['background']) && first['key'] != input['key']
        raise '网络已变化，等待下次检测'
      end
      sleep 1.0
      second = network_sample
      raise '网络未稳定，保留原配置' unless first.values_at('key','kind') == second.values_at('key','kind')
      want_v6_entry = !(eligible && second['kind'] == '仅 IPv4')
      if policy == 'auto'
        enabled = desired_aaaa(second['kind'])
        # On an uncertain network, restore IPv6 capture without changing DNS.
        enabled = state['aaaa'] if enabled.nil? && (!current_v6_entry || @saved['fast_ipv6'])
        raise '网络未稳定，保留原配置' if enabled.nil?
      end
    end
    enabled = false unless want_v6_entry
    s.merge!('dns_aaaa'=>enabled, 'ipv6_entry'=>want_v6_entry, 'fast_ipv6'=>false)
    if state['aaaa'] == enabled && current_v6_entry == want_v6_entry && !@saved['fast_ipv6']
      save(s)
    else
      raise '策略已变化，请重新检测' unless api('configs')['mode']=='rule' && tun_active? && !local_system_proxy?
      commit_config(s, disk, dns_only: true)
    end
    status
  end
end
