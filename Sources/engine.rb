# frozen_string_literal: true
require 'yaml'
require 'json'
require 'open3'
require 'tempfile'
require 'fileutils'
require 'digest'
require 'shellwords'
require 'socket'
require 'uri'
require 'timeout'
require 'base64'
require 'securerandom'
require 'time'
require_relative 'health'
require_relative 'ranking'
require_relative 'apex_rank'

class Engine
  include ApexRanking
  include NetworkHealth
  SUPPORT = File.expand_path('~/Library/Application Support')
  VERGE = ENV.fetch('TIZI_VERGE_DIR', File.join(SUPPORT, 'io.github.clash-verge-rev.clash-verge-rev'))
  STATE = ENV.fetch('TIZI_STATE_DIR', File.join(SUPPORT, 'Tizi'))
  CORE = File.join(__dir__, 'mihomo-user')
  PORT = 17897
  LABEL = 'local.bin.tizi.core'
  DEVICE = 'utun478'
  POLICY = '当前节点'
  POLICY_OPENAI = 'AI · OpenAI'
  POLICY_GOOGLE = 'AI · Google'
  HELPER_SOCKET = '/var/run/local.bin.tizi.helper.sock'
  HELPER_TARGET_VERSION = '7'
  SUPPORTED_HELPER_VERSIONS = %w[1 2 3 4 5 6 7].freeze

  DEFAULT_BYPASS = [
    '127.0.0.1', 'localhost', '*.local', '169.254/16',
    '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16',
    'fc00::/7', 'fe80::/10', '*.lan', '<local>'
  ].freeze

  AI_RULES = [
    "DOMAIN-SUFFIX,openai.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,chatgpt.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,oaistatic.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,oaiusercontent.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,ai.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,sora.com,#{POLICY_OPENAI}",
    "DOMAIN-SUFFIX,generativelanguage.googleapis.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,aiplatform.googleapis.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,cloudcode-pa.googleapis.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,daily-cloudcode-pa.googleapis.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,gemini.google.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,aistudio.google.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,deepmind.com,#{POLICY_GOOGLE}",
    "DOMAIN-SUFFIX,antigravity.google,#{POLICY_GOOGLE}"
  ].freeze

  def initialize
    @socket = File.join(STATE, 'control.sock')
    @baseline = File.join(STATE, 'source.json')
    @config = File.join(STATE, 'runtime.json')
    @subs_file = File.join(STATE, 'subscriptions.json')
    @subs_dir = File.join(STATE, 'subs')
    @providers_dir = File.join(STATE, 'providers')
    @base = File.exist?(@baseline) ? JSON.parse(File.read(@baseline)) : {}
    @file = File.join(STATE, 'settings.json')
    @saved = File.exist?(@file) ? JSON.parse(File.read(@file)) : {}
    @saved['rule_policy'] ||= legacy_rule_policy(@saved['rules'])
    @subs = File.exist?(@subs_file) ? JSON.parse(File.read(@subs_file)) : []
  end

  def tun_socket_path
    "/var/run/local.bin.tizi.tun.#{Process.uid}.sock"
  end

  def legacy_rule_policy(rules)
    terminal = rules.to_s.lines.map(&:strip).reject { |r| r.empty? || r.start_with?('#') }.last.to_s
    terminal = terminal.sub(/\Amatch\s*,\s*/i, 'MATCH,')
    return 'whitelist' if terminal == 'MATCH,DIRECT'
    return 'custom' if terminal.to_s.start_with?('MATCH,')
    rules.to_s.empty? && !File.exist?(@file) ? 'whitelist' : 'inherit'
  end

  def tun_endpoint
    helper_version.to_i >= 4 ? HELPER_SOCKET : tun_socket_path
  end

  def parse_yaml_string(content)
    text = content.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    begin
      YAML.safe_load(text, permitted_classes: [Symbol], aliases: true)
    rescue ArgumentError
      YAML.safe_load(text, [], [], true)
    rescue Psych::DisallowedClass
      tree = Psych.parse_stream(text)
      tree.each do |node|
        next unless node.is_a?(Psych::Nodes::Scalar) && node.plain && node.value.start_with?(':')
        node.style = Psych::Nodes::Scalar::DOUBLE_QUOTED
        node.plain = false
        node.quoted = true
      end
      YAML.safe_load(tree.yaml, [], [], true)
    end
  rescue Psych::Exception
    nil
  end

  def yaml(path)
    content = File.read(path)
    parsed = parse_yaml_string(content)
    if parsed.is_a?(Hash)
      return parsed
    end
    # Fallback: try Base64-decoded YAML
    decoded = Base64.decode64(content.strip) rescue nil
    if decoded && !decoded.empty?
      parsed2 = parse_yaml_string(decoded)
      return parsed2 if parsed2.is_a?(Hash)
    end
    raise 'YAML 格式错误，请选择标准 Clash 配置文件。'
  end

  def api(path, payload = nil, method: nil, socket_path: @socket)
    if socket_path == HELPER_SOCKET
      return helper_command('tun.api', {'method' => method || (payload ? 'PUT' : 'GET'),
                                        'path' => '/' + path, 'body' => payload})['result'] || {}
    end
    args = ['/usr/bin/curl', '-q', '--silent', '--show-error', '--fail', '--max-time', '15',
            '--noproxy', '*', '--unix-socket', socket_path]
    if payload
      verb = method || 'PUT'
      args += ['-X', verb, '-H', 'Content-Type: application/json', '--data-binary', '@-']
    elsif method
      args += ['-X', method]
    end
    out, _, result = Open3.capture3(*args, "http://localhost/#{path}", stdin_data: payload ? JSON.generate(payload) : '')
    raise '独立内核不可用或拒绝了配置，请点「启动独立内核」。' unless result.success?
    out.empty? ? {} : JSON.parse(out)
  end

  def helper_call(payload, timeout = 60)
    return nil unless File.socket?(HELPER_SOCKET)
    socket = nil
    Timeout.timeout(timeout) do
      socket = UNIXSocket.new(HELPER_SOCKET)
      socket.write(JSON.generate(payload))
      socket.shutdown(Socket::SHUT_WR)
      return JSON.parse(socket.read)
    end
  rescue StandardError
    nil
  ensure
    socket.close if socket && !socket.closed?
  end

  def helper_version
    response = helper_call({'command' => 'ping'}, 2)
    return nil unless response.is_a?(Hash) && response['ok'] == true
    response['version'].to_s
  end

  def helper_available?
    ver = helper_version
    ver && SUPPORTED_HELPER_VERSIONS.include?(ver)
  end

  def helper_command(command, payload = {}, timeout = 60)
    response = helper_call({'command' => command}.merge(payload), timeout)
    raise '特权助手不可用，请先在系统设置中安装。' unless response
    raise response['error'].to_s unless response['ok']
    response
  end

  def proxy_admin(command)
    ver = helper_version
    if ver && SUPPORTED_HELPER_VERSIONS.include?(ver)
      payload = {}
      if command == 'take' && ver.to_i >= 2
        bypass = Array(@saved['bypass']).map(&:to_s).map(&:strip).reject(&:empty?)
        payload['bypass'] = bypass.empty? ? DEFAULT_BYPASS : bypass
        payload['port'] = PORT
      end
      helper_command("proxy.#{command}", payload, 30)
    else
      admin(File.join(__dir__, 'network'), command, Process.uid.to_s, PORT.to_s)
    end
  end

  def stop_tun
    if helper_available?
      helper_command('tun.stop', {}, 60)
    else
      admin(File.join(__dir__, 'tun.sh'), 'stop', Process.uid.to_s)
    end
  end

  def nodes(config)
    return [] unless config.is_a?(Hash)
    Array(config['proxies']).select { |n| n.is_a?(Hash) && n['name'].is_a?(String) }
  end

  def filter_info_nodes(list)
    list.reject { |n| n['name'].to_s.match?(/\A(?:剩余流量|套餐到期|距离下次重置|官网|到期时间|重置剩余)[：:\s]?/) }
  end

  def default_farm_path
    standalone = File.join(STATE, 'apex-standalone.yaml')
    return standalone if File.file?(standalone)
    File.join(STATE, 'apex-nodes.json')
  end

  def farmer(path)
    return @pending_farm if @pending_farm
    data = yaml(path.to_s.empty? ? default_farm_path : path)
    raise '农夫山泉配置中没有可用的 proxies 节点。' unless data.is_a?(Hash) && !nodes(data).empty?
    data
  end

  def farm_names(path)
    filter_info_nodes(nodes(farmer(path))).map { |n| n['name'] }
  end

  def sub_data_path(id)
    raise '无效的订阅 ID。' unless id.to_s.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/)
    File.join(@subs_dir, "#{id}.json")
  end

  def load_sub_data(id)
    return @pending_data[id] if @pending_data && @pending_data.key?(id)
    path = sub_data_path(id)
    File.file?(path) ? JSON.parse(File.read(path)) : {}
  rescue StandardError
    {}
  end

  def apex_running?
    system('/usr/bin/pgrep', '-f', '农夫山泉-极速版.app/Contents/MacOS/', out: File::NULL, err: File::NULL)
  end

  def read_apex_quota
    plist_path = File.expand_path('~/Library/Preferences/com.nfsqapp.clients.apex.plist')
    if File.file?(plist_path)
      raw, _, ok = Open3.capture3('/usr/bin/plutil', '-convert', 'json', '-o', '-', plist_path)
      if ok.success? && !raw.empty?
        plist = JSON.parse(raw) rescue {}
        sub_str = plist['flutter.xboard_domain_subscription']
        cfg_str = plist['flutter.config']
        sub = sub_str.is_a?(String) ? (JSON.parse(sub_str) rescue {}) : {}
        cfg = cfg_str.is_a?(String) ? (JSON.parse(cfg_str) rescue {}) : {}

        latest_profile = nil
        if cfg['profiles'].is_a?(Array) && !cfg['profiles'].empty?
          cur_id = cfg['currentProfileId'].to_s
          latest_profile = cfg['profiles'].find { |p| p['id'].to_s == cur_id } || cfg['profiles'].last
        end
        p_info = latest_profile.is_a?(Hash) ? (latest_profile['subscriptionInfo'] || {}) : {}

        total = (sub['transferLimit'] || p_info['total']).to_i
        upload = (sub['uploadedBytes'] || p_info['upload']).to_i
        download = (sub['downloadedBytes'] || p_info['download']).to_i
        if total > 0
          used = upload + download
          remaining = [total - used, 0].max
          expire = (sub['expiredAt'] || p_info['expire']).to_i
          updated = latest_profile.is_a?(Hash) ? latest_profile['lastUpdateDate'].to_s : ''
          return {
            'name' => '农夫山泉',
            'plan_name' => sub['planName'].to_s,
            'upload' => upload,
            'download' => download,
            'used' => used,
            'total' => total,
            'remaining' => remaining,
            'expire' => expire > 0 ? expire : nil,
            'updated_at' => updated,
            'source' => 'apex_plist'
          }
        end
      end
    end

    # Fallback: parse info nodes from farmer.json if available
    farmer_path = File.join(STATE, 'farmer.json')
    if File.file?(farmer_path)
      fdata = JSON.parse(File.read(farmer_path)) rescue {}
      rem_node = nodes(fdata).find { |n| n['name'].to_s.start_with?('剩余流量') }
      if rem_node && rem_node['name'].to_s =~ /([0-9]+(?:\.[0-9]+)?)\s*GB/i
        rem_bytes = ($1.to_f * 1024 * 1024 * 1024).to_i
        return {
          'name' => '农夫山泉',
          'plan_name' => '',
          'upload' => 0,
          'download' => 0,
          'used' => 0,
          'total' => 0,
          'remaining' => rem_bytes,
          'expire' => nil,
          'updated_at' => File.mtime(farmer_path).iso8601,
          'source' => 'farmer_cache'
        }
      end
    end
    nil
  rescue StandardError
    nil
  end

  def read_baseline_quota
    profiles_path = File.join(VERGE, 'profiles.yaml')
    return nil unless File.file?(profiles_path)
    parsed = parse_yaml_string(File.read(profiles_path))
    return nil unless parsed.is_a?(Hash) && parsed['items'].is_a?(Array)
    cur_uid = parsed['current'].to_s
    item = parsed['items'].find { |i| i.is_a?(Hash) && i['uid'].to_s == cur_uid } ||
           parsed['items'].find { |i| i.is_a?(Hash) && i['extra'].is_a?(Hash) && i['extra']['total'].to_i > 0 }
    return nil unless item.is_a?(Hash) && item['extra'].is_a?(Hash)
    ex = item['extra']
    total = ex['total'].to_i
    return nil unless total > 0
    upload = ex['upload'].to_i
    download = ex['download'].to_i
    used = upload + download
    {
      'name' => item['name'].to_s.empty? ? '本地基线' : item['name'].to_s,
      'plan_name' => '',
      'upload' => upload,
      'download' => download,
      'used' => used,
      'total' => total,
      'remaining' => [total - used, 0].max,
      'expire' => ex['expire'].to_i > 0 ? ex['expire'].to_i : nil,
      'updated_at' => item['updated'].to_i > 0 ? Time.at(item['updated'].to_i).iso8601 : '',
      'source' => 'verge_profiles'
    }
  rescue StandardError
    nil
  end

  def apex_cached_node_names
    names = []
    seen = {}
    add_name = lambda do |n|
      s = n.to_s.strip
      return if s.empty? || s == '跟随极速版当前线路' || seen[s]
      seen[s] = true
      names << s
    end

    cache_file = File.join(STATE, 'apex-nodes-cache.json')
    if File.file?(cache_file)
      arr = JSON.parse(File.read(cache_file)) rescue []
      Array(arr).each { |n| add_name.call(n) }
      return names if arr.is_a?(Array)
    end

    rank_file = File.join(STATE, 'ranking.json')
    if File.file?(rank_file)
      rep = JSON.parse(File.read(rank_file)) rescue {}
      if rep['named_apex']
        Array(rep['results']).each { |r| add_name.call(r['name']) if r.is_a?(Hash) }
      end
    end

    prog_file = File.join(STATE, 'apex-progress.json')
    if File.file?(prog_file)
      prog = JSON.parse(File.read(prog_file)) rescue {}
      Array(prog['results']).each { |r| add_name.call(r['name']) if r.is_a?(Hash) }
    end

    farmer_file = File.join(STATE, 'farmer.json')
    if File.file?(farmer_file)
      fdata = JSON.parse(File.read(farmer_file)) rescue {}
      filter_info_nodes(nodes(fdata)).each { |n| add_name.call(n['name']) }
    end

    names
  end

  def merged_farm_ranking(farm)
    merged = {}
    checked_at = ''
    farm_node_names = filter_info_nodes(nodes(farm)).map { |n| n['name'] }
    is_bridge = nodes(farm).any? { |node| node['name'] == '跟随极速版当前线路' }

    farm_node_names = apex_cached_node_names if is_bridge
    evaluator = Ranking.new(CORE, nodes(farm), farm_node_names, @base['dns'])
    sources = [['ranking.json', 'checked_at'], ['apex-progress.json', 'updated_at']]
    sources.each do |file, date_key|
      path = File.join(STATE, file)
      next unless File.file?(path)
      report = JSON.parse(File.read(path)) rescue {}
      if file == 'ranking.json'
        next unless report['named_apex'] || report['digest'] == Digest::SHA256.hexdigest(JSON.generate(nodes(farm)))
      else
        overlap = Array(report['results']).any? { |r| r.is_a?(Hash) && farm_node_names.include?(r['name']) }
        next unless is_bridge || overlap
      end
      stamp = report[date_key] || File.mtime(path).iso8601
      Array(report['results']).each do |row|
        next unless row.is_a?(Hash) && row['name'].is_a?(String)
        next unless farm_node_names.include?(row['name'])
        if is_bridge
          next unless Ranking.fresh?(row) && row['bridge_digest'] == Digest::SHA256.hexdigest(JSON.generate(farm_node_names))
        else
          next unless file == 'ranking.json' && evaluator.valid?(row)
        end
        name = row['name']
        date = row['tested_at'] || stamp
        old = merged[name]
        next if old && Time.parse(old['tested_at']) > Time.parse(date)
        merged[name] = row.merge('tested_at' => date)
      end
      checked_at = stamp if checked_at.empty? || Time.parse(stamp) > Time.parse(checked_at)
    end
    results = merged.values
    return {} if results.empty?
    checked_at = results.max_by { |r| Time.parse(r['tested_at']) }['tested_at']
    top = Ranking.top(results)
    {
      'checked_at' => checked_at,
      'tested' => results.size,
      'top' => top,
      'results' => results
    }
  end

  # Collect unified node catalog across baseline (Verge), user subscriptions, and Farm/Apex.
  def unified_catalog
    used_runtime_names = {}
    entries = []
    proxy_objects = []

    allocate_name = lambda do |desired, prefix|
      candidate = desired
      if used_runtime_names.key?(candidate)
        candidate = "#{prefix} · #{desired}"
      end
      suffix = 2
      while used_runtime_names.key?(candidate)
        candidate = "#{prefix} · #{desired} (#{suffix})"
        suffix += 1
      end
      used_runtime_names[candidate] = true
      candidate
    end

    # 1. Baseline / Verge nodes
    verge_nodes = filter_info_nodes(nodes(@base))
    verge_map = {}
    verge_nodes.each do |raw|
      rt = allocate_name.call(raw['name'], '基线')
      verge_map[raw['name']] = rt
      obj = raw.dup
      obj['name'] = rt
      proxy_objects << obj
      entries << {
        'name' => raw['name'],
        'runtime_name' => rt,
        'source' => 'verge',
        'source_id' => 'verge',
        'source_name' => '本地基线',
        'type' => raw['type'].to_s,
        'server' => raw['server'].to_s,
        'port' => raw['port'].to_i
      }
    end
    proxy_objects.each do |obj|
      dep = obj['dialer-proxy']
      obj['dialer-proxy'] = verge_map[dep] if dep && verge_map.key?(dep)
    end

    # 2. User subscriptions (URL or imported files)
    @subs.each do |sub|
      sid = sub['id'].to_s
      sname = sub['name'].to_s.empty? ? sid : sub['name'].to_s
      sdata = load_sub_data(sid)
      sub_nodes = filter_info_nodes(nodes(sdata))
      sub_map = {}
      added = []
      sub_nodes.each do |raw|
        rt = allocate_name.call(raw['name'], sname)
        sub_map[raw['name']] = rt
        obj = raw.dup
        obj['name'] = rt
        added << obj
        entries << {
          'name' => raw['name'],
          'runtime_name' => rt,
          'source' => "sub:#{sid}",
          'source_id' => sid,
          'source_name' => sname,
          'type' => raw['type'].to_s,
          'server' => raw['server'].to_s,
          'port' => raw['port'].to_i
        }
      end
      added.each do |obj|
        dep = obj['dialer-proxy']
        obj['dialer-proxy'] = sub_map[dep] if dep && sub_map.key?(dep)
      end
      proxy_objects.concat(added)
    end

    # 3. Farm / Apex nodes
    begin
      farm_cfg = farmer(@saved['file'])
      f_nodes = filter_info_nodes(nodes(farm_cfg))
      is_apex_bridge = (f_nodes.map { |n| n['name'] } == ['跟随极速版当前线路'])
      if is_apex_bridge
        raw = f_nodes.first
        rt_bridge = allocate_name.call("农夫 · #{raw['name']}", '农夫')
        obj = raw.dup
        obj['name'] = rt_bridge
        proxy_objects << obj

        named = apex_cached_node_names
        if named.empty?
          entries << {
            'name' => raw['name'],
            'runtime_name' => rt_bridge,
            'source' => 'farm',
            'source_id' => 'farm',
            'source_name' => '农夫山泉',
            'type' => raw['type'].to_s,
            'server' => raw['server'].to_s,
            'port' => raw['port'].to_i,
            'apex_virtual' => false
          }
        else
          named.each do |fname|
            rt_virtual = allocate_name.call("农夫 · #{fname}", '农夫')
            entries << {
              'name' => fname,
              'runtime_name' => rt_virtual,
              'source' => 'farm',
              'source_id' => 'farm',
              'source_name' => '农夫山泉',
              'type' => '极速版',
              'server' => '127.0.0.1',
              'port' => 7890,
              'apex_virtual' => true
            }
          end
        end
      else
        farm_map = {}
        added = []
        f_nodes.each do |raw|
          rt = allocate_name.call("农夫 · #{raw['name']}", '农夫')
          farm_map[raw['name']] = rt
          obj = raw.dup
          obj['name'] = rt
          added << obj
          entries << {
            'name' => raw['name'],
            'runtime_name' => rt,
            'source' => 'farm',
            'source_id' => 'farm',
            'source_name' => '农夫山泉',
            'type' => raw['type'].to_s,
            'server' => raw['server'].to_s,
            'port' => raw['port'].to_i,
            'apex_virtual' => false
          }
        end
        added.each do |obj|
          dep = obj['dialer-proxy']
          obj['dialer-proxy'] = farm_map[dep] if dep && farm_map.key?(dep)
        end
        proxy_objects.concat(added)
      end
    rescue StandardError
      nil
    end

    [entries, proxy_objects]
  end

  def find_runtime_name(entries, source, node_name)
    return nil if node_name.to_s.empty?
    candidates = source.to_s.empty? ? entries : entries.select { |e| e['source'] == source }
    match = candidates.find { |e| e['name'] == node_name } || candidates.find { |e| e['runtime_name'] == node_name }
    match && match['runtime_name']
  end

  def resolve_group!(s, key, entries)
    value = s[key].to_s
    return value if ['', POLICY, 'DIRECT'].include?(value)
    ref = s[key + '_ref']
    if ref
      value = find_runtime_name(entries, ref['source'], ref['name'])
      raise 'AI 节点已移除，请先切换该策略组。' unless value
    end
    item = entries.find { |e| e['runtime_name'] == value }
    raise 'AI 节点已移除，请先切换该策略组。' unless item
    s[key + '_ref'] = item.slice('source','name')
    s[key] = value
  end

  def status
    entries, catalog = unified_catalog
    hver = helper_version
    result = {
      'settings' => @saved,
      'verge' => entries.select { |e| e['source'] == 'verge' }.map { |e| e['name'] },
      'all_nodes' => entries,
      'subscriptions' => @subs,
      'helper' => (hver && SUPPORTED_HELPER_VERSIONS.include?(hver)) ? true : false,
      'helper_version' => hver,
      'helper_outdated' => (!hver.nil? && hver != HELPER_TARGET_VERSION),
      'default_bypass' => DEFAULT_BYPASS,
      'has_verge_config' => File.exist?(File.join(VERGE, 'clash-verge.yaml'))
    }

    begin
      farm = farmer(@saved['file'])
      names = farm_names(@saved['file'])
      follows = (names == ['跟随极速版当前线路'])
      result['follows_apex'] = follows
      result['farm_total'] = follows ? [apex_cached_node_names.size, names.size].max : names.size
      merged_rep = merged_farm_ranking(farm)
      result['farm'] = merged_rep.fetch('top', []).map { |r| r['name'] }
      result['ranking'] = merged_rep
    rescue StandardError
      result['farm'] = []
      result['follows_apex'] = false
    end

    result['warning'] = @reconcile_warning if @reconcile_warning
    result['apex_quota'] = read_apex_quota
    result['baseline_quota'] = read_baseline_quota
    result['apex_running'] = apex_running?

    verge_path = File.join(STATE, 'verge-ranking.json')
    if File.file?(verge_path)
      measured = JSON.parse(File.read(verge_path)) rescue {}
      if measured['results']
        evaluator = pool_runner(entries, catalog, [])
        rows = measured['results'].select { |r| evaluator.valid?(r) }
        result['vergeRanking'] = {'results'=>rows,'checked_at'=>rows.map { |r| r['tested_at'] }.max, 'top'=>Ranking.top(rows)}
      end
    end

    progress_path = File.join(STATE, 'rank-progress.json')
    apex_progress = File.join(STATE, 'apex-progress.json')
    if File.file?(progress_path)
      result['rankProgress'] = JSON.parse(File.read(progress_path)) rescue nil
    elsif File.file?(apex_progress)
      result['rankProgress'] = JSON.parse(File.read(apex_progress)) rescue nil
    end

    begin
      result['tun'] = tun_active?
      endpoint = result['tun'] ? tun_endpoint : @socket
      result['tun_socket'] = endpoint if result['tun']
      runtime = api('configs', socket_path: endpoint)
      proxies = api('proxies', socket_path: endpoint).fetch('proxies')
      result['mode'] = runtime['mode']
      result['online'] = true
      result['port'] = PORT
      current = proxies[POLICY]
      openai_grp = proxies[POLICY_OPENAI]
      google_grp = proxies[POLICY_GOOGLE]
      now_policy = current ? current['now'] : nil
      # Support both legacy marker indirection and direct hot-switched node names.
      if now_policy && proxies[now_policy] && proxies[now_policy]['type'] == 'Selector' && now_policy.start_with?('Tizi-')
        now_policy = proxies[now_policy]['now']
      end
      result['current_node'] = now_policy
      result['openai_now'] = openai_grp ? openai_grp['now'] : POLICY
      result['google_now'] = google_grp ? google_grp['now'] : POLICY
      result['active'] = !now_policy.nil? && !now_policy.empty?
      ver_info = api('version') rescue {}
      result['core_version'] = ver_info['version']
    rescue StandardError => e
      result['online'] = false
      result['error'] = e.message
    end
    result
  end

  def build(s)
    config = Marshal.load(Marshal.dump(@base))
    entries, all_proxy_objects = unified_catalog
    raise '暂无任何可用代理节点，请先添加订阅或导入配置。' if all_proxy_objects.empty?

    existing_group_names = Array(config['proxy-groups']).map { |g| g['name'] }
    reserved = [POLICY, POLICY_OPENAI, POLICY_GOOGLE, 'GLOBAL']

    all_node_names = all_proxy_objects.map { |n| n['name'] }
    target_rt = find_runtime_name(entries, s['source'], s['node'])
    if target_rt && !all_node_names.include?(target_rt)
      if s['source'] == 'farm' && all_node_names.include?('农夫 · 跟随极速版当前线路')
        target_rt = '农夫 · 跟随极速版当前线路'
      else
        target_rt = nil
      end
    end
    if target_rt.nil? && s['source'] == 'farm' && all_node_names.include?('农夫 · 跟随极速版当前线路')
      target_rt = '农夫 · 跟随极速版当前线路'
    end
    raise '默认节点已移除，请先切换默认出口。' if !target_rt && !s['node'].to_s.empty?
    target_rt ||= all_proxy_objects.first['name']
    if s['node'].to_s.empty?
      entry = entries.find { |e| e['runtime_name'] == target_rt }
      s.merge!('source'=>entry['source'],'node'=>entry['name']) if entry
    end

    ordered_default = [target_rt] + all_node_names.reject { |n| n == target_rt } + ['DIRECT']

    openai_sel = resolve_group!(s, 'openai_node', entries)
    openai_list = [POLICY] + all_node_names + ['DIRECT']
    if !openai_sel.empty? && openai_list.include?(openai_sel)
      openai_list = [openai_sel] + openai_list.reject { |n| n == openai_sel }
    end

    google_sel = resolve_group!(s, 'google_node', entries)
    google_list = [POLICY] + all_node_names + ['DIRECT']
    if !google_sel.empty? && google_list.include?(google_sel)
      google_list = [google_sel] + google_list.reject { |n| n == google_sel }
    end

    config['proxies'] = all_proxy_objects

    # Merge proxy-providers and rule-providers from subscriptions if present
    merged_pp = (config['proxy-providers'] || {}).dup
    merged_rp = (config['rule-providers'] || {}).dup
    @subs.each do |sub|
      sid = sub['id'].to_s
      sdata = load_sub_data(sid)
      if sdata['proxy-providers'].is_a?(Hash)
        sdata['proxy-providers'].each do |k, v|
          next unless v.is_a?(Hash)
          copy = v.dup
          copy['path'] = File.join(@providers_dir, sid, "pp-#{Digest::SHA256.hexdigest(k)[0, 12]}.yaml")
          merged_pp["#{sid}-#{k}"] = copy
        end
      end
      if sdata['rule-providers'].is_a?(Hash)
        sdata['rule-providers'].each do |k, v|
          next unless v.is_a?(Hash)
          copy = v.dup
          copy['path'] = File.join(@providers_dir, sid, "rp-#{Digest::SHA256.hexdigest(k)[0, 12]}.yaml")
          raise "规则来源重名：#{k}" if merged_rp.key?(k)
          merged_rp[k] = copy
        end
      end
    end
    config['proxy-providers'] = merged_pp unless merged_pp.empty?
    config['rule-providers'] = merged_rp unless merged_rp.empty?

    groups = Array(config['proxy-groups']).reject { |g| reserved.include?(g['name']) || g['name'].to_s.start_with?('Tizi-') }
    # Re-map any existing group proxies that still reference valid names or fallback to POLICY
    valid_targets = all_node_names + groups.map { |g| g['name'] } + reserved + %w[DIRECT REJECT]
    groups.each do |g|
      next unless g['proxies'].is_a?(Array)
      filtered = g['proxies'].select { |p| valid_targets.include?(p) }
      if g['name'] == 'PROXY'
        # Keep legacy PROXY group aligned with the active selected node so DNS/fallback never gets stuck on a dead node.
        g['proxies'] = ([POLICY] + filtered).uniq
      else
        g['proxies'] = filtered.empty? ? [POLICY] : filtered
      end
    end

    groups.unshift({'name' => POLICY, 'type' => 'select', 'proxies' => ordered_default})
    groups << {'name' => POLICY_OPENAI, 'type' => 'select', 'proxies' => openai_list}
    groups << {'name' => POLICY_GOOGLE, 'type' => 'select', 'proxies' => google_list}
    groups << {'name' => 'GLOBAL', 'type' => 'select', 'proxies' => [POLICY] + all_node_names + ['DIRECT']}
    config['proxy-groups'] = groups

    # Rewrite any DNS upstream pinned to #PROXY so Mihomo DoH/DoT always follows the active POLICY node.
    if config['dns'].is_a?(Hash)
      rewrite_dns_entry = lambda do |val|
        case val
        when String then val.gsub(/#PROXY\b/, "##{POLICY}")
        when Array then val.map { |item| rewrite_dns_entry.call(item) }
        when Hash then val.transform_values { |v| rewrite_dns_entry.call(v) }
        else val
        end
      end
      %w[nameserver fallback nameserver-policy].each do |k|
        config['dns'][k] = rewrite_dns_entry.call(config['dns'][k]) if config['dns'].key?(k)
      end
    end

    base_rules = Array(config['rules'])
    default_group = base_rules.reverse.find { |r| r.start_with?('MATCH,') }.to_s.split(',')[1]
    custom_rules = s.fetch('rules', '').to_s.lines.map(&:strip).reject { |r| r.empty? || r.start_with?('#') }
    custom_rules.each_with_index do |rule, i|
      raise "自定义规则第 #{i + 1} 条缺少策略。" unless rule.include?(',')
      fields = rule.split(',').map(&:strip)
      next unless fields.first.to_s.casecmp('MATCH').zero?
      raise 'MATCH 必须是最后一条自定义规则。' unless i == custom_rules.size - 1
      raise 'MATCH 需要一个明确的兜底策略。' unless fields.size == 2 && !fields.last.empty?
      custom_rules[i] = "MATCH,#{fields.last}"
    end

    all_known_names = (existing_group_names + all_node_names).uniq
    inherited = base_rules.map do |r|
      parts = r.split(',')
      index = parts.last == 'no-resolve' ? -2 : -1
      if parts.first == 'MATCH' || (parts[index] == default_group && all_known_names.include?(default_group))
        parts[index] = POLICY
      end
      parts.join(',')
    end
    inherited << "MATCH,#{POLICY}" unless default_group && !default_group.empty?

    # Custom rules take highest priority -> AI policy groups -> inherited base rules
    case s.fetch('rule_policy', @saved.fetch('rule_policy', 'whitelist'))
    when 'whitelist'
      raise '白名单的兜底必须是 MATCH,DIRECT。' if custom_rules.last.to_s.start_with?('MATCH,') && custom_rules.last != 'MATCH,DIRECT'
      unless custom_rules.last == 'MATCH,DIRECT'
        custom_rules << 'MATCH,DIRECT'
        s['rules'] = [s['rules'].to_s.rstrip, 'MATCH,DIRECT'].reject(&:empty?).join("\n")
      end
      config['rules'] = custom_rules
    when 'inherit'
      raise '继承基线时请移除自定义 MATCH 兜底。' if custom_rules.last.to_s.start_with?('MATCH,')
      config['rules'] = custom_rules + AI_RULES + inherited
    when 'custom'
      raise '自定义兜底模式需要末条 MATCH。' unless custom_rules.last.to_s.start_with?('MATCH,')
      config['rules'] = custom_rules
    else
      raise '未知规则策略。'
    end

    mode = s.fetch('mode', 'rule')
    mode = 'rule' unless %w[direct rule global].include?(mode)
    config['mode'] = mode
    config['mixed-port'] = PORT
    config['allow-lan'] = false
    config['bind-address'] = '127.0.0.1'
    config['external-controller-unix'] = @socket
    config['tun'] = (config['tun'] || {}).merge('enable' => !!s['tun'])
    config['tun'].merge!('auto-route' => true, 'auto-detect-interface' => true) if s['tun']
    s['marker'] = target_rt
    config
  end

  def validate(config)
    FileUtils.mkdir_p(@providers_dir, mode: 0700)
    Tempfile.create(['tizi-', '.yaml']) do |f|
      f.write(JSON.generate(config))
      f.flush
      output, status = Open3.capture2e(CORE, '-t', '-d', STATE, '-f', f.path)
      unless status.success?
        index = output[/rules\[(\d+)\]/i, 1]
        raise(index ? "内核校验失败，请检查第 #{index.to_i + 1} 条有效规则的类型、参数和策略名。" : "内核校验失败：#{output.lines.last.to_s.strip}")
      end
    end
  end

  def reload(config)
    api('configs?force=true', {'payload' => JSON.generate(config)})
  end

  def save(s)
    atomic(@file, s)
    @saved = s
  end

  def atomic(path, data)
    FileUtils.mkdir_p(File.dirname(path), mode: 0700)
    Tempfile.create('new', File.dirname(path)) do |f|
      f.write(JSON.generate(data))
      f.flush
      f.fsync
      File.rename(f.path, path)
    end
  end

  def import_verge(path = File.join(VERGE, 'clash-verge.yaml'), persist: true)
    original = yaml(path)
    raise 'Verge 配置中没有可用节点。' if filter_info_nodes(nodes(original)).empty?
    allowed_keys = %w[proxies proxy-groups proxy-providers rule-providers rules dns sniffer ipv6 tun log-level unified-delay tcp-concurrent]
    base = original.select { |k, _| allowed_keys.include?(k) }
    base.merge!('mode' => 'rule', 'mixed-port' => PORT, 'allow-lan' => false, 'bind-address' => '127.0.0.1', 'external-controller-unix' => @socket)
    base['tun'] = (base['tun'] || {}).merge('enable' => false)
    base['dns']&.delete('listen')
    validate(base)
    atomic(@baseline, base) if persist
    @base = base
  end

  def parse_userinfo(header_line)
    return nil unless header_line && !header_line.empty?
    info = {}
    header_line.scan(/(upload|download|total|expire)\s*=\s*(\d+)/i) do |k, v|
      info[k.downcase] = v.to_i
    end
    info.empty? ? nil : info
  end

  def fetch_subscription_url(url, use_proxy: true)
    raise '订阅链接必须以 http:// 或 https:// 开头。' unless url.to_s.strip.match?(/\Ahttps?:\/\//i)
    raise '本地代理未就绪，无法通过代理更新订阅。' if use_proxy && !File.socket?(@socket)
    Dir.mktmpdir('tizi-sub') do |dir|
      hdr = File.join(dir, 'headers.txt')
      body = File.join(dir, 'body.txt')
      args = ['/usr/bin/curl', '-q', '-sS', '-L', '--fail', '--max-time', '25',
              '-A', 'clash-verge/v2.0.0 mihomo', '-D', hdr, '-o', body]
      args.concat(use_proxy ? ['--proxy', "http://127.0.0.1:#{PORT}", '--noproxy', ''] : ['--noproxy', '*'])
      _, err, st = Open3.capture3(*args, '--', url.strip)
      raise "拉取订阅失败：#{err.strip}" unless st.success? && File.size?(body)
      headers = File.read(hdr).force_encoding(Encoding::UTF_8).scrub
      ui_line = headers.lines.reverse.find { |l| l.match?(/\Asubscription-userinfo:/i) }
      [File.read(body), parse_userinfo(ui_line)]
    end
  end

  def parse_subscription_content(raw)
    parsed = parse_yaml_string(raw)
    unless parsed.is_a?(Hash) && (!nodes(parsed).empty? || parsed['proxy-providers'])
      decoded = Base64.decode64(raw.strip) rescue nil
      if decoded && !decoded.empty?
        parsed2 = parse_yaml_string(decoded)
        parsed = parsed2 if parsed2.is_a?(Hash)
      end
    end
    raise '订阅内容不是有效的 Clash YAML/JSON（未发现 proxies 节点）。' unless parsed.is_a?(Hash) && (!nodes(parsed).empty? || parsed['proxy-providers'])
    raise '暂不支持仅含 proxy-providers 的订阅，请提供包含 proxies 的配置。' if filter_info_nodes(nodes(parsed)).empty?
    raise '同一订阅存在重名节点，请先去重。' if nodes(parsed).map { |n| n['name'] }.uniq.size != nodes(parsed).size
    {
      'proxies' => nodes(parsed),
      'proxy-providers' => parsed['proxy-providers'].is_a?(Hash) ? parsed['proxy-providers'] : nil,
      'rule-providers' => parsed['rule-providers'].is_a?(Hash) ? parsed['rule-providers'] : nil
    }.compact
  end

  def selections(socket)
    proxies = api('proxies', socket_path: socket).fetch('proxies')
    proxies.each_with_object({}) { |(name, p), out| out[name] = p['now'] if p['type'] == 'Selector' && p['now'] }
  end

  def select_on(socket, group, name)
    path = "proxies/#{URI.encode_www_form_component(group).gsub('+', '%20')}"
    api(path, {'name' => name}, socket_path: socket)
    raise "策略组 #{group} 的实际节点不符。" unless api(path, socket_path: socket)['now'] == name
  end

  def apply_choices(socket, desired)
    current = selections(socket)
    desired.each { |group, name| select_on(socket, group, name) unless current[group] == name }
  end

  def runtime_file
    File.file?(@config) ? JSON.parse(File.read(@config)) : nil
  end

  def restore_file(path, previous)
    previous.nil? ? FileUtils.rm_f(path) : atomic(path, previous)
  end

  def run_undo(steps, error)
    failures = []
    steps.reverse_each do |restore|
      begin
        restore.call
      rescue StandardError => e
        failures << e.message
      end
    end
    raise error if failures.empty?
    raise "#{error.message}；恢复未完成：#{failures.join('；')}"
  end

  def choose(input)
    endpoints = [@socket]
    endpoints << tun_endpoint if tun_active?
    group, value = input['group'], input.fetch('value')
    settings = @saved.dup
    disk = runtime_file
    raise '缺少运行配置。' unless disk
    next_disk = Marshal.load(Marshal.dump(disk))
    if group
      key = {POLICY => 'marker', POLICY_OPENAI => 'openai_node', POLICY_GOOGLE => 'google_node'}.fetch(group)
      settings[key] = value == POLICY && group != POLICY ? '' : value
      if group != POLICY
        settings.delete(key + '_ref')
        resolve_group!(settings, key, unified_catalog.first)
      end
      if group == POLICY
        entry = unified_catalog.first.find { |node| node['runtime_name'] == value }
        raise '节点不在当前目录。' unless entry
        settings.merge!('source' => entry['source'], 'node' => entry['name'])
      end
      g = next_disk.fetch('proxy-groups').find { |row| row['name'] == group }
      raise '节点不在该策略组。' unless g && g.fetch('proxies').include?(value)
      g['proxies'] = [value] + (g['proxies'] - [value])
      read = ->(ep) { selections(ep).fetch(group) }
      write = ->(ep, v) { select_on(ep, group, v) }
    else
      raise '未知分流模式。' unless %w[rule global direct].include?(value)
      settings['mode'] = next_disk['mode'] = value
      read = ->(ep) { api('configs', socket_path: ep).fetch('mode') }
      write = lambda do |ep, v|
        api('configs', {'mode' => v}, method: 'PATCH', socket_path: ep)
        raise '模式读回不一致。' unless read.call(ep) == v
      end
    end
    before = endpoints.map { |ep| read.call(ep) }
    undo = []
    begin
      endpoints.each_with_index do |ep, index|
        next if before[index] == value
        undo << -> { write.call(ep, before[index]) unless read.call(ep) == before[index] }
        write.call(ep, value)
      end
      endpoints.each { |ep| raise '接管状态读回不一致。' unless read.call(ep) == value }
      settings['config_digest'] = Digest::SHA256.hexdigest(JSON.generate(next_disk))
      atomic(@config, next_disk)
      undo << -> { atomic(@config, disk) }
      save(settings)
    rescue StandardError => error
      run_undo(undo, error)
    end
    status
  end

  def pending_path
    File.join(STATE, 'pending-change.json')
  end

  def record_change(settings, local, tun)
    token = SecureRandom.uuid
    before = tun ? tun_state.fetch('generation') : nil
    settings['generation'] = token if tun
    settings['config_digest'] = Digest::SHA256.hexdigest(JSON.generate(local))
    atomic(pending_path, {'generation'=>token, 'previous'=>before, 'digest'=>settings['config_digest'], 'time'=>Time.now.to_i})
    [token,before]
  end

  def restore_tun(token, before, choices, previous_rows, mode)
    current = tun_state.fetch('generation')
    if current == token
      helper_command('tun.rollback', {'expected'=>token}, 120)
    elsif current != before
      raise 'TUN 已有更新版本，未覆盖后续变更'
    end
    raise 'TUN 恢复版本不符' unless tun_state['generation'] == before
    apply_choices(tun_endpoint, choices)
    raise 'TUN 回滚读回不符' unless rule_rows(tun_endpoint)==previous_rows && api('configs',socket_path:tun_endpoint)['mode']==mode
  end

  def commit_config(settings, config, online: true, dns_only: false)
    previous = runtime_file
    local = config.merge('tun' => config.fetch('tun').merge('enable' => false))
    tun = online && settings['tun']
    settings['fast_ipv6'] = false
    want_v6 = settings.key?('ipv6_entry') ? settings['ipv6_entry'] == true : settings['dns_policy'] == 'dual'
    settings['ipv6_entry'] = want_v6
    settings['dns_aaaa'] = want_v6 unless settings.key?('dns_aaaa')
    raise '请先升级特权助手，以便在当前 TUN 上热更新配置。' if tun && helper_version != HELPER_TARGET_VERSION
    sockets = online ? [@socket] : []
    sockets << tun_endpoint if tun
    old_choices = sockets.to_h { |ep| [ep, selections(ep)] }
    desired = {POLICY => settings.fetch('marker'), POLICY_OPENAI => settings['openai_node'], POLICY_GOOGLE => settings['google_node']}
    desired.transform_values! { |name| name.to_s.empty? ? POLICY : name }
    desired.each do |group, name|
      choices = local.fetch('proxy-groups').find { |g| g['name'] == group }.fetch('proxies')
      next if choices.include?(name)
      desired[group] = POLICY
      settings[group == POLICY_OPENAI ? 'openai_node' : 'google_node'] = ''
    end
    undo = []
    begin
      if !dns_only && settings['source'] == 'farm' && farm_names(settings['file']) == ['跟随极速版当前线路'] &&
         !['', '跟随极速版当前线路'].include?(settings['node'].to_s)
        original = apex('current')
        if original != settings['node']
          undo << -> { apex('select', original) }
          apex('select', settings['node'])
        end
      end
      existing_pending = File.exist?(pending_path)
      token, before = record_change(settings, local, tun)
      if online
        raise '缺少可回滚的本地配置。' unless previous
        original_mode = api('configs').fetch('mode')
        unless dns_only
          old_rows = rule_rows(@socket)
          undo << lambda do
            reload(previous.merge('mode' => original_mode))
            apply_choices(@socket, old_choices.fetch(@socket))
            raise '本地回滚读回不符' unless rule_rows(@socket) == old_rows && api('configs')['mode'] == original_mode
          end
          reload(local)
        end
        if tun
          old_tun = rule_rows(tun_endpoint)
          old_mode = api('configs', socket_path:tun_endpoint)['mode']
          undo << -> { restore_tun(token, before, old_choices.fetch(tun_endpoint), old_tun, old_mode) }
          request = {'config'=>dedicated_config(config, settings), 'generation'=>token,'expected'=>before}
          helper_command('tun.reload', request, 120)
          applied = tun_state
          raise 'TUN 提交版本不符' unless applied['generation'] == token
          if config.dig('dns','enable') && applied['aaaa'] != request['config'].dig('dns','ipv6')
            raise 'TUN DNS 配置读回不符'
          end
          if applied.key?('ipv6_entry') && applied['ipv6_entry'] != request['config']['ipv6']
            raise 'TUN IPv6 入口配置读回不符'
          end
        end
        signatures = sockets.map do |ep|
          if dns_only
            previous_choices = old_choices.fetch(ep)
            apply_choices(ep, previous_choices) if ep != @socket
            raise '更新期间节点选择发生变化' unless selections(ep) == previous_choices
          else
            apply_choices(ep, desired)
          end
          raise '分流模式与运行配置不符。' unless api('configs', socket_path: ep)['mode'] == config['mode']
          proxies = api('proxies', socket_path: ep).fetch('proxies')
          raise '运行内核缺少新配置的节点。' unless local.fetch('proxies').all? { |p| proxies.key?(p.fetch('name')) }
          api('rules', socket_path: ep).fetch('rules').map { |r| r.values_at('type', 'payload', 'proxy') }
        end
        raise '本地规则读回数量不符。' unless signatures.first.size == local.fetch('rules').size
        raise '本地规则内容读回不符。' unless rule_match?(local.fetch('rules'), signatures.first)
        if tun
          expected = expected_tun_rows(signatures.first, settings)
          raise 'TUN 规则与本地配置不一致。' unless expected == signatures.last
        end
        check_outbound if tun || local_system_proxy?
      end
      atomic(@config, local)
      undo << -> { restore_file(@config, previous) }
      if block_given?
        @catalog_writing = true
        yield
      end
      save(settings)
      FileUtils.rm_f(pending_path)
    rescue StandardError => error
      begin
        run_undo(undo, error)
      rescue StandardError => restored
        FileUtils.rm_f(pending_path) if token && restored.equal?(error) && !existing_pending
        raise
      end
    end
  end

  def commit_catalog(changes, settings: @saved)
    previous = changes.keys.to_h { |path| [path, File.file?(path) ? JSON.parse(File.read(path)) : nil] }
    s = settings.dup
    online = File.socket?(@socket)
    raise '本地控制端口不符。' if online && api('configs')['mixed-port'] != PORT
    s['tun'] = tun_active?
    raise 'TUN 正在运行，但本地内核不可用。' if s['tun'] && !online
    s['mode'] = api('configs', socket_path: s['tun'] ? tun_endpoint : @socket).fetch('mode') if online
    config = build(s)
    validate(config)
    commit_config(s, config, online: online) do
      changes.each { |path, data| atomic(path, data) }
    end
  rescue StandardError
    if @catalog_writing
      previous.each { |path, data| data.nil? ? FileUtils.rm_f(path) : atomic(path, data) }
    end
    raise
  ensure
    @catalog_writing = false
    @pending_data = nil
    @pending_farm = nil
  end

  def commit_subscriptions
    changes = (@pending_data || {}).to_h { |id, data| [sub_data_path(id), data] }
    commit_catalog(changes.merge(@subs_file => @subs))
  end

  def migrate_runtime(online)
    old = JSON.parse(File.read(@config))
    required = [POLICY, POLICY_OPENAI, POLICY_GOOGLE]
    disk_names = Array(old['proxy-groups']).map { |g| g['name'] }
    live = online ? api('proxies').fetch('proxies') : {}
    _, catalog_proxies = unified_catalog
    return if catalog_proxies.empty?
    catalog_names = catalog_proxies.map { |p| p['name'] }
    disk_proxy_names = Array(old['proxies']).map { |p| p['name'] }
    groups_ok = (required - disk_names).empty? && (!online || (required - live.keys).empty?)
    proxies_ok = (catalog_names - disk_proxy_names).empty? && (!online || (catalog_names - live.keys).empty?)
    if groups_ok && proxies_ok
      begin
        expected = build(@saved.dup)
      rescue StandardError => error
        raise unless online
        @reconcile_warning = error.message
        return
      end
      healthy = old['rules'] == expected['rules'] && old['proxies'] == expected['proxies'] &&
                (!online || ['仅本地','双端一致'].include?(consistency(tun_active?)))
      return if healthy && !File.exist?(pending_path)
    end
    if online
      @reconcile_warning = '配置与运行状态不一致，请在网络健康中核对并重新应用。'
      return
    end

    raise '配置待核对，未覆盖运行文件' if File.exist?(pending_path) && tun_active?
    next_settings = @saved.merge('tun' => online && tun_active?)
    next_settings['mode'] = online ? api('configs', socket_path: next_settings['tun'] ? tun_endpoint : @socket).fetch('mode') : old.fetch('mode', 'rule')
    config = build(next_settings)
    validate(config)
    commit_config(next_settings, config, online: online)
  end

  def bootstrap
    %w[geoip.dat geosite.dat Country.mmdb].each do |name|
      dest = File.join(STATE, name)
      FileUtils.cp(File.join(__dir__, name), dest) unless File.exist?(dest)
    end
    if @base.empty?
      if File.exist?(File.join(VERGE, 'clash-verge.yaml'))
        import_verge
      else
        @base = {'mode' => 'rule', 'mixed-port' => PORT, 'allow-lan' => false, 'bind-address' => '127.0.0.1', 'external-controller-unix' => @socket, 'rules' => ['MATCH,DIRECT']}
        atomic(@baseline, @base)
      end
    end
    farm_cache = File.join(STATE, 'apex-nodes.json')
    unless File.exist?(farm_cache)
      atomic(farm_cache, {'proxies' => [{'name' => '跟随极速版当前线路', 'type' => 'socks5', 'server' => '127.0.0.1', 'port' => 7890, 'udp' => true}]})
    end
    atomic(@config, @base) unless File.exist?(@config)
    online = File.socket?(@socket) && (api('configs')['mixed-port'] == PORT rescue false)
    migrate_runtime(online)
    return status if online
    begin
      probe = TCPServer.new('127.0.0.1', PORT)
      probe.close
    rescue Errno::EADDRINUSE
      raise "独立端口 #{PORT} 已被占用。"
    end
    binary = File.join(STATE, 'mihomo-user')
    FileUtils.install(CORE, binary, mode: 0700) unless File.exist?(binary) && FileUtils.compare_file(CORE, binary)
    plist = File.expand_path("~/Library/LaunchAgents/#{LABEL}.plist")
    FileUtils.mkdir_p(File.dirname(plist))
    spec = {'Label' => LABEL, 'ProgramArguments' => [binary, '-d', STATE, '-f', @config], 'RunAtLoad' => true, 'KeepAlive' => true}
    _, err, ok = Open3.capture3('/usr/bin/plutil', '-convert', 'xml1', '-o', plist, '-', stdin_data: JSON.generate(spec))
    raise "无法保存 LaunchAgent：#{err}" unless ok.success?
    domain = "gui/#{Process.uid}"
    unless system('/bin/launchctl', 'print', "#{domain}/#{LABEL}", out: File::NULL, err: File::NULL)
      raise '用户服务启动失败' unless system('/bin/launchctl', 'bootstrap', domain, plist)
    end
    50.times do
      return status if File.socket?(@socket) && (api('configs')['mixed-port'] == PORT rescue false)
      sleep 0.1
    end
    raise '独立内核未就绪，请检查端口和用户登录项。'
  end

  def admin(*args)
    script = "on run argv\ndo shell script (item 1 of argv) with administrator privileges\nend run"
    quoted = args.map { |arg| "'" + arg.to_s.b.gsub("'") { "'\\''" } + "'" }
    command = quoted.join(' ').force_encoding(Encoding::UTF_8)
    _, err, ok = Open3.capture3('/usr/bin/osascript', '-e', script, command)
    raise "系统操作失败：#{err.to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip}" unless ok.success?
  end

  def tun_active?
    system('/bin/launchctl', 'print', "system/local.bin.tizi.tun.#{Process.uid}", out: File::NULL, err: File::NULL) &&
      system('/sbin/ifconfig', DEVICE, out: File::NULL, err: File::NULL)
  end

  def check_node
    group = api('proxies').fetch('proxies')[POLICY]
    raise '请先选择一个节点。' unless group
    path = URI.encode_www_form_component(POLICY)
    response = api("proxies/#{path}/delay?timeout=8500&url=https%3A%2F%2Fexample.com")
    raise '所选节点未通过 HTTPS 测试。' unless response['delay'].to_i > 0
    response['delay']
  rescue StandardError
    raise '所选节点未通过 HTTPS 测试。请更换节点或导入最新配置。'
  end

  def check_outbound
    check_node unless api('configs')['mode'] == 'direct'
    _, _, ok = Open3.capture3('/usr/bin/curl', '-q', '--fail', '--silent', '--noproxy', '', '--proxy', "http://127.0.0.1:#{PORT}", '--max-time', '12', '-o', '/dev/null', 'https://example.com/')
    raise '独立端口的 HTTPS 检查失败，当前系统网络仍由原入口负责。请更换节点或检查规则。' unless ok.success?
  end

  def configure_tun(config)
    verge_sock = '/tmp/verge/verge-mihomo.sock'
    if File.socket?(verge_sock)
      raw, _, ok = Open3.capture3('/usr/bin/curl', '-qsSf', '--unix-socket', verge_sock, '--max-time', '2', 'http://localhost/configs')
      raise 'Clash Verge 的 TUN 正在运行，请先在 Verge 关闭 TUN。' if ok.success? && JSON.parse(raw).dig('tun', 'enable')
    end
    unless helper_version == HELPER_TARGET_VERSION
      admin(File.join(__dir__, 'install-helper.sh'), 'install', Process.uid.to_s)
      raise '新版特权助手未就绪。' unless helper_version == HELPER_TARGET_VERSION
    end
    token = SecureRandom.uuid
    want_v6 = @saved['dns_policy'] == 'dual'
    helper_command('tun.start', {'config' => dedicated_config(config, @saved.merge('dns_policy' => want_v6 ? 'dual' : 'ipv4', 'dns_aaaa' => want_v6, 'ipv6_entry' => want_v6, 'fast_ipv6' => false)), 'generation'=>token}, 120)
    raise 'TUN 启动版本不符' unless tun_state['generation'] == token
    @saved.merge!('generation'=>token, 'dns_policy' => want_v6 ? 'dual' : 'ipv4', 'dns_aaaa' => want_v6, 'ipv6_entry' => want_v6, 'fast_ipv6' => false)
  end

  def dedicated_config(config, settings = @saved)
    dedicated = Marshal.load(Marshal.dump(config.reject { |k, _| %w[mixed-port external-controller-unix allow-lan bind-address].include?(k) }))
    tun_cfg = dedicated.fetch('tun').merge('enable' => true, 'device' => DEVICE, 'auto-route' => true, 'auto-detect-interface' => true)
    excludes = Array(tun_cfg['route-exclude-address']).map(&:to_s)
    %w[100.64.0.0/10].each { |cidr| excludes << cidr unless excludes.include?(cidr) }
    tun_cfg['route-exclude-address'] = excludes
    # Keep the primary gVisor instance IPv4-only so existing TCP flows survive reloads.
    # Default is IPv4-only; only attach the dedicated IPv6 TUN listener (utun479) when explicitly enabled.
    ipv6_entry = settings.key?('ipv6_entry') ? settings['ipv6_entry'] == true : settings['dns_policy'] == 'dual'
    dedicated['ipv6'] = ipv6_entry
    dedicated['dns']['ipv6'] = ipv6_entry && settings.fetch('dns_aaaa', ipv6_entry) if dedicated['dns'].is_a?(Hash)
    tun_cfg['inet6-address'] = []
    dedicated['tun'] = tun_cfg
    # Prevent TUN TLS sniffer from rewriting REALITY/VLESS proxy handshakes (e.g. servername=www.apple.com)
    # when mihomo-user or isolated probe cores traverse TUN.
    if dedicated['sniffer'].is_a?(Hash) && dedicated['sniffer']['enable']
      sniffer = dedicated['sniffer']
      sniffer['override-destination'] = false
      if sniffer['sniff'].is_a?(Hash) && sniffer['sniff']['TLS'].is_a?(Hash)
        sniffer['sniff']['TLS']['override-destination'] = false
      end
      skip_domains = Array(sniffer['skip-domain']).map(&:to_s)
      Array(dedicated['proxies']).each do |proxy|
        next unless proxy.is_a?(Hash)
        [proxy['servername'], proxy['sni']].each do |host|
          h = host.to_s.strip
          next if h.empty? || skip_domains.include?(h)
          skip_domains << h
        end
      end
      sniffer['skip-domain'] = skip_domains unless skip_domains.empty?
    end
    prefix_rules = ['PROCESS-NAME,mihomo-user,DIRECT', 'PROCESS-NAME,ApexCore,DIRECT', 'PROCESS-NAME,bindrive-tsnet,DIRECT']
    dedicated['rules'] = prefix_rules + Array(config['rules']).reject { |r| prefix_rules.include?(r) }
    dedicated
  end

  def local_system_proxy?
    raw, result = Open3.capture2('/usr/sbin/scutil', '--proxy')
    raise '无法读取系统代理状态。' unless result.success?
    values = raw.scan(/^\s*(\w+) : (.+)$/).to_h
    %w[HTTP HTTPS SOCKS].any? do |kind|
      values["#{kind}Enable"] == '1' && values["#{kind}Port"] == PORT.to_s &&
        %w[127.0.0.1 localhost ::1].include?(values["#{kind}Proxy"])
    end
  end

  def set_capture_proxy(enabled)
    proxy_admin(enabled ? 'take' : 'release')
    20.times do
      return if local_system_proxy? == enabled
      sleep 0.1
    end
    raise '系统代理状态未按预期更新。'
  end

  def start_capture_tun
    config = JSON.parse(File.read(@config))
    config['mode'] = api('configs').fetch('mode')
    groups = api('proxies').fetch('proxies')
    configure_tun(config)
    selected = Array(config['proxy-groups']).select { |group| group['type'] == 'select' }.each_with_object({}) do |group, out|
      name = group.fetch('name')
      current = groups.dig(name, 'now')
      out[name] = current if current
    end
    apply_choices(tun_endpoint, selected)
    raise 'TUN 模式读回不一致。' unless api('configs', socket_path: tun_endpoint)['mode'] == config['mode']
  end

  # Establish and verify requested entries before releasing any previous entry.
  def transition_capture(system_on, tun_on, refresh_system: false)
    if system_on && (refresh_system || !local_system_proxy?)
      check_outbound
      set_capture_proxy(true)
    end
    if tun_on && !tun_active?
      check_outbound
      start_capture_tun
      raise 'TUN 接管未就绪。' unless tun_active?
    end
    owned = File.exist?(File.join(STATE,'system-proxy-requested')) ||
      (helper_version == HELPER_TARGET_VERSION && tun_state['owned'])
    set_capture_proxy(false) if !system_on && (local_system_proxy? || owned)
    stop_tun if !tun_on && tun_active?
    raise '接管状态与请求不一致。' unless local_system_proxy? == system_on && !!tun_active? == tun_on
  end

  def switch_capture(mode, refresh_system: false)
    raise '未知接管方式。' unless %w[off system tun].include?(mode)
    system_before = local_system_proxy?
    tun_before = !!tun_active?
    flag = File.join(STATE, 'system-proxy-requested')
    had_flag = File.exist?(flag)
    begin
      transition_capture(mode == 'system', mode == 'tun', refresh_system: refresh_system)
      check_outbound if mode == 'system' && tun_before
      mode == 'system' ? atomic(flag, true) : FileUtils.rm_f(flag)
      save(@saved.merge('tun' => mode == 'tun', 'capture_intent'=>mode))
    rescue StandardError => failure
      begin
        transition_capture(system_before, tun_before)
        had_flag ? atomic(flag, true) : FileUtils.rm_f(flag)
      rescue StandardError => recovery
        raise "#{failure.message}；恢复原接管状态失败：#{recovery.message}"
      end
      raise failure
    end
  end

  def pool_runner(entries, catalog, names, existing = [], progress = nil)
    origins = entries.to_h { |e| [e['runtime_name'],e['source']] }
    Ranking.new(CORE, catalog, names, @base['dns'], existing:existing, progress_path:progress, source:'pool', origins:origins)
  end

  # Long, independent checks release the mutation lock. The shared Apex
  # selector still needs exclusive access for the duration of a switch.
  attr_accessor :operation_lock
  def catalog_digest
    Digest::SHA256.hexdigest(JSON.generate([unified_catalog, @base['dns']]))
  end

  def isolated_rank(runner)
    return runner.run unless operation_lock
    original = catalog_digest
    operation_lock.flock(File::LOCK_UN)
    begin
      report = runner.run
    ensure
      operation_lock.flock(File::LOCK_EX)
    end
    raise '测速过程中目录已变化，请重新测速。' unless original == Engine.new.catalog_digest
    report
  end

  GEO_FILES = %w[geoip.dat geosite.dat Country.mmdb].freeze

  def geo_hashes
    GEO_FILES.to_h { |name| [name, Digest::SHA256.file(File.join(STATE,name)).hexdigest] }
  end

  def update_geo
    tun = tun_active?
    raise '更新前请升级助手 v7' if tun && helper_version != HELPER_TARGET_VERSION
    raise '配置待核对，请先检查网络健康' if File.exist?(pending_path) || (tun && consistency(true) != '双端一致')
    before = tun_state if tun
    Dir.mktmpdir('geo-', STATE) do |dir|
      GEO_FILES.each { |name| FileUtils.cp(File.join(STATE,name),dir) }
      begin
        _, _, ok = Open3.capture3('/usr/bin/curl','-qfsS','--max-time','105','--noproxy','*','--unix-socket',@socket,'-X','POST','http://localhost/configs/geo')
        raise '本地 Geo 更新失败' unless ok.success?
        hashes = geo_hashes
        if tun
          begin
            helper_command('tun.geo', {'expected'=>before['generation'],'geo'=>hashes}, 145)
          rescue StandardError
            raise unless tun_state['geo'] == hashes
          end
          raise '双端 Geo 文件摘要不符' unless tun_state['geo'] == hashes
        end
      rescue StandardError => error
        GEO_FILES.each { |name| File.rename(File.join(dir,name), File.join(STATE,name)) }
        reload(runtime_file)
        raise error
      end
    end
    status
  end

  def run(cmd, input)
    if File.exist?(pending_path) && !%w[start status health repair capture stop release install-helper uninstall-helper].include?(cmd)
      raise '上次配置提交待核对，请在网络健康中重新应用。'
    end
    case cmd
    when 'geo'
      return update_geo
    when 'health'
      return health
    when 'dns-policy'
      return dns_policy(input)
    when 'repair'
      raise '请先启动本地内核' unless File.socket?(@socket)
      s = @saved.merge('tun'=>tun_active?)
      candidate = build(s)
      validate(candidate)
      commit_config(s, candidate)
      return status
    when 'choose'
      return choose(input)
    when 'start'
      return bootstrap
    when 'status'
      return status
    when 'save-settings'
      merged = @saved.merge(input)
      save(merged)
      return status
    when 'stop'
      owned = File.join(STATE, 'system-proxy-requested')
      if File.exist?(owned) || local_system_proxy? || (helper_version == HELPER_TARGET_VERSION && tun_state['owned'])
        proxy_admin('release')
        FileUtils.rm_f(owned)
      end
      stop_tun if tun_active?
      target = "gui/#{Process.uid}/#{LABEL}"
      if system('/bin/launchctl', 'print', target, out: File::NULL, err: File::NULL)
        raise '停止独立内核失败' unless system('/bin/launchctl', 'bootout', target)
      end
      FileUtils.rm_f(File.expand_path("~/Library/LaunchAgents/#{LABEL}.plist"))
      save(@saved.merge('capture_intent'=>'off','tun'=>false))
      return status
    when 'install-helper'
      admin(File.join(__dir__, 'install-helper.sh'), 'install', Process.uid.to_s)
      50.times do
        break if helper_version == HELPER_TARGET_VERSION
        sleep 0.1
      end
      raise '特权助手未就绪，请检查 /var/log/local.bin.tizi.helper.log。' unless helper_version == HELPER_TARGET_VERSION
      return status
    when 'uninstall-helper'
      if File.exist?(File.join(STATE, 'system-proxy-requested')) || (helper_version == HELPER_TARGET_VERSION && tun_state['owned'])
        proxy_admin('release')
        FileUtils.rm_f(File.join(STATE, 'system-proxy-requested'))
      end
      stop_tun if tun_active?
      admin(File.join(__dir__, 'install-helper.sh'), 'uninstall', Process.uid.to_s)
      save(@saved.merge('capture_intent'=>'off','tun'=>false))
      return status
    when 'test'
      return status.merge('latency' => check_node)
    when 'sync'
      import_verge(input['path'] || File.join(VERGE, 'clash-verge.yaml'), persist: false)
      commit_catalog(@baseline => @base)
      return status
    when 'sub-add'
      name = input['name'].to_s.strip
      url = input['url'].to_s.strip
      use_proxy = input.key?('use_proxy') ? !!input['use_proxy'] : true
      raise '请输入订阅名称。' if name.empty?
      raw, userinfo = fetch_subscription_url(url, use_proxy: use_proxy)
      parsed = parse_subscription_content(raw)
      id = 'sub-' + SecureRandom.hex(4)
      @pending_data = {id => parsed}
      @subs << {
        'id' => id,
        'name' => name,
        'url' => url,
        'use_proxy' => use_proxy,
        'updated_at' => Time.now.iso8601,
        'node_count' => filter_info_nodes(nodes(parsed)).size,
        'userinfo' => userinfo,
        'last_error' => nil
      }
      commit_subscriptions
      return status
    when 'sub-import-file'
      name = input['name'].to_s.strip
      file = input['file'].to_s.strip
      raise '请选择文件。' unless File.file?(file)
      name = File.basename(file, File.extname(file)) if name.empty?
      parsed = parse_subscription_content(File.read(file))
      id = 'file-' + SecureRandom.hex(4)
      @pending_data = {id => parsed}
      @subs << {
        'id' => id,
        'name' => name,
        'url' => '',
        'use_proxy' => false,
        'updated_at' => Time.now.iso8601,
        'node_count' => filter_info_nodes(nodes(parsed)).size,
        'userinfo' => nil,
        'last_error' => nil
      }
      commit_subscriptions
      return status
    when 'sub-update'
      target_id = input['id'].to_s
      targets = target_id.empty? ? @subs.select { |x| !x['url'].to_s.empty? } : @subs.select { |x| x['id'] == target_id }
      raise '没有可更新的 URL 订阅。' if targets.empty?
      errors = []
      targets.each do |sub|
        begin
          raw, userinfo = fetch_subscription_url(sub['url'], use_proxy: sub['use_proxy'] != false)
          parsed = parse_subscription_content(raw)
          (@pending_data ||= {})[sub['id']] = parsed
          sub['updated_at'] = Time.now.iso8601
          sub['node_count'] = filter_info_nodes(nodes(parsed)).size
          sub['userinfo'] = userinfo if userinfo
          sub['last_error'] = nil
        rescue StandardError => e
          sub['last_error'] = e.message
          errors << "#{sub['name']}: #{e.message}"
        end
      end
      commit_subscriptions
      res = status
      res['warning'] = errors.join('；') unless errors.empty?
      return res
    when 'sub-remove'
      target_id = input['id'].to_s
      raise '订阅不存在。' unless target_id.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/) && @subs.any? { |sub| sub['id'] == target_id }
      [@subs_dir, @providers_dir].each do |dir|
        raise '订阅目录路径异常。' if File.symlink?(dir) || File.dirname(File.expand_path(dir)) != File.expand_path(STATE)
      end
      @subs.reject! { |sub| sub['id'] == target_id }
      commit_subscriptions
      FileUtils.rm_f(sub_data_path(target_id))
      FileUtils.rm_rf(File.join(@providers_dir, target_id))
      return status
    when 'rank-targets'
      # Targeted AI dual-end ranking for selected runtime node names (saves CLI quota & time!)
      target_names = Array(input['names']).map(&:to_s).reject(&:empty?)
      resume = input.key?('resume') ? !!input['resume'] : true
      entries, all_proxy_objects = unified_catalog
      selected_names = target_names.empty? ? all_proxy_objects.map { |n| n['name'] } : (target_names & all_proxy_objects.map { |n| n['name'] })
      raise '没有可测速的目标节点。' if selected_names.empty?
      progress_path = File.join(STATE, 'rank-progress.json')
      existing = []
      if resume && File.file?(progress_path)
        prev = JSON.parse(File.read(progress_path)) rescue {}
        existing = Array(prev['results'])
      end
      runner = pool_runner(entries, all_proxy_objects, selected_names, existing, progress_path)
      report = isolated_rank(runner)
      # Merge into verge-ranking.json as unified report
      report_path = File.join(STATE, 'verge-ranking.json')
      old_results = (File.file?(report_path) ? JSON.parse(File.read(report_path)).fetch('results', []) : []) rescue []
      merged_map = old_results.select { |row| runner.valid?(row) }.each_with_object({}) { |r, h| h[r['name']] = r if r['name'] }
      report['results'].each { |r| merged_map[r['name']] = r }
      all_res = merged_map.values
      final_report = {
        'checked_at' => all_res.map { |row| row['tested_at'] }.max,
        'tested' => all_res.size,
        'top' => Ranking.top(all_res),
        'results' => all_res,
        'digest' => Digest::SHA256.hexdigest(JSON.generate(all_proxy_objects))
      }
      atomic(report_path, final_report)
      FileUtils.rm_f(progress_path)
      return status
    when 'rank-all'
      resume = input.key?('resume') ? !!input['resume'] : true
      names = unified_catalog.first.reject { |e| e['source']=='farm' }.map { |e| e['runtime_name'] }
      run('rank-targets', {'names'=>names, 'resume'=>resume}) unless names.empty?
      begin
        return run('rank', input.merge('resume' => resume))
      rescue StandardError => e
        return status.merge('rankWarning' => "基线节点测速已完成。农夫山泉：#{e.message}")
      end
    when 'rank', 'import'
      resume = input.key?('resume') ? !!input['resume'] : true
      if cmd == 'rank' && farm_names(@saved['file']) == ['跟随极速版当前线路']
        raise '共享线路测速已跳过；需在农夫测速入口确认后执行。' unless input['shared_switch'] == true
        return rank_apex(resume: resume)
      end
      path = cmd == 'import' ? input.fetch('file') : @saved['file']
      data = farmer(path)
      names = farm_names(path)
      progress_path = File.join(STATE, 'rank-progress.json')
      existing = []
      if cmd == 'rank' && resume
        if File.file?(progress_path)
          prev = JSON.parse(File.read(progress_path)) rescue {}
          existing = Array(prev['results'])
        else
          existing = Array(merged_farm_ranking(data)['results'])
        end
      end
      runner = Ranking.new(CORE, nodes(data), names, @base['dns'], progress_path: progress_path, existing: existing)
      report = cmd == 'rank' ? isolated_rank(runner) : runner.run
      report['digest'] = Digest::SHA256.hexdigest(JSON.generate(nodes(data)))
      report['named_apex'] = true
      if cmd == 'import'
        @pending_farm = {'proxies' => nodes(data)}
        # Build the catalog against the candidate, even if the old settings point to another file.
        changes = {File.join(STATE, 'apex-nodes.json') => @pending_farm, File.join(STATE, 'ranking.json') => report}
        commit_catalog(changes, settings: @saved.merge('file' => ''))
      else
        atomic(File.join(STATE, 'ranking.json'), report)
      end
      FileUtils.rm_f(progress_path)
      return status
    when 'capture'
      switch_capture(input.fetch('mode'))
      return status
    when 'take'
      switch_capture('system', refresh_system: true)
      return status
    when 'release'
      proxy_admin('release')
      FileUtils.rm_f(File.join(STATE, 'system-proxy-requested'))
      save(@saved.merge('capture_intent'=>tun_active? ? 'tun' : 'off'))
      return status
    end

    raise '未知操作。' unless %w[apply validate].include?(cmd)
    merged_input = @saved.merge(input)
    # Rule/node edits preserve the live entry; only the capture command switches it.
    merged_input['tun'] = tun_active? if cmd == 'apply'
    %w[openai_node google_node].each do |key|
      merged_input.delete(key + '_ref') if input.key?(key) && input[key] != @saved[key]
    end
    config = build(merged_input)
    validate(config)
    return {'valid' => true} if cmd == 'validate'

    commit_config(merged_input, config)
    status
  end

end

if $PROGRAM_NAME == __FILE__
  begin
    FileUtils.mkdir_p(Engine::STATE, mode: 0700)
    File.open(File.join(Engine::STATE, 'lock'), File::RDWR | File::CREAT, 0600) do |lock|
      lock.flock(%w[status health].include?(ARGV.first) ? File::LOCK_SH : File::LOCK_EX)
      raw = STDIN.read
      payload = raw.strip.empty? ? {} : JSON.parse(raw)
      engine = Engine.new
      if ARGV.first.start_with?('rank') || ARGV.first == 'import'
        File.open(File.join(Engine::STATE, 'ranking.lock'), File::RDWR | File::CREAT, 0600) do |rank_lock|
          raise '已有测速任务在运行。' unless rank_lock.flock(File::LOCK_EX | File::LOCK_NB)
          engine.operation_lock = lock
          puts JSON.generate(engine.run(ARGV.first, payload))
        end
      else
        puts JSON.generate(engine.run(ARGV.fetch(0), payload))
      end
    end
  rescue StandardError => e
    puts JSON.generate('failure' => e.message.to_s.dup.force_encoding(Encoding::UTF_8).scrub)
    exit 1
  end
end
