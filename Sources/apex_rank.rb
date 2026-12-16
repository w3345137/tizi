require 'time'

module ApexRanking
  def apex(action, *args)
    out, err, ok = Open3.capture3(File.join(__dir__, 'apex-select'), action, *args)
    raise err.strip unless ok.success?
    JSON.parse(out)
  end

  def load_resume_progress(path, valid_names)
    return {} unless File.file?(path)
    data = JSON.parse(File.read(path))
    if data['updated_at']
      age = Time.now - Time.iso8601(data['updated_at'])
      return {} if age > 604_800
    end
    Array(data['results']).each_with_object({}) do |row, map|
      next unless row.is_a?(Hash) && row['name'].is_a?(String) && valid_names.include?(row['name'])
      map[row['name']] = row.merge('tested_at' => row['tested_at'] || data['updated_at'] || File.mtime(path).iso8601)
    end
  rescue StandardError
    {}
  end

  # Follow the actual selector chain on both cores, including user-defined policy groups.
  def check_shared_apex
    bridge_names = unified_catalog.last.select do |node|
      node['port'].to_i == 7890 && %w[127.0.0.1 localhost ::1].include?(node['server'])
    end.map { |node| node['name'] }
    bridge_names << '农夫 · 跟随极速版当前线路'
    sockets = []
    sockets << @socket if File.socket?(@socket)
    sockets << tun_endpoint if tun_active?
    sockets.each do |ep|
      proxies = api('proxies', socket_path: ep).fetch('proxies')
      live = api('connections', socket_path: ep).fetch('connections', [])
      occupied = live.any? { |c| !(Array(c['chains']) & bridge_names).empty? }
      mode = api('configs', socket_path: ep).fetch('mode')
      roots = case mode
              when 'global' then ['GLOBAL']
              when 'rule' then api('rules', socket_path: ep).fetch('rules').map { |r| r['proxy'] }.uniq
              else []
              end
      occupied ||= roots.any? do |name|
        seen = {}
        while name && !seen[name] && !bridge_names.include?(name)
          seen[name] = true
          name = proxies.dig(name, 'now')
        end
        bridge_names.include?(name)
      end
      raise '已跳过测速：当前业务使用极速版共享线路。可切到其他出口后再测，或导入独立节点配置。' if occupied
    end
  end

  def rank_apex(resume: true)
    check_shared_apex
    original = apex('current') rescue nil
    raise '未读取到当前线路，无法在测试后恢复' unless original

    progress_path = File.join(Engine::STATE, 'apex-progress.json')
    names = apex('list')
    atomic(File.join(Engine::STATE, 'apex-nodes-cache.json'), names) unless names.empty?
    cached = resume ? load_resume_progress(progress_path, names) : {}
    digest = Digest::SHA256.hexdigest(JSON.generate(names))
    cached.select! { |_,r| r['bridge_digest']==digest && Ranking.fresh?(r) && r['codex_ms'] && r['agy_ms'] }
    results = []
    restore_warning = nil

    begin
      names.each do |name|
        if cached.key?(name)
          results << cached[name]
          next
        end
        atomic(progress_path, {
          'total' => names.size,
          'completed' => results.size,
          'current' => name,
          'updated_at' => Time.now.iso8601,
          'results' => results
        })
        check_shared_apex
        apex('select', name)
        node = {'type' => 'socks5', 'server' => '127.0.0.1', 'port' => 7890, 'name' => name}
        runner = Ranking.new(Engine::CORE, [node], [name], @base['dns'])
        r = runner.test(name)
        r = runner.test(name) if r['error']
        raise '测速期间节点发生变化' unless apex('current') == name
        r['bridge_digest'] = digest
        r['tested_at'] = Time.now.iso8601
        results << r
        atomic(progress_path, {
          'total' => names.size,
          'completed' => results.size,
          'current' => nil,
          'updated_at' => Time.now.iso8601,
          'results' => results
        })
      end
    ensure
      begin
        apex('select', original) if !original.empty? && apex('current') != original
      rescue StandardError => e
        restore_warning = "测速完成，但恢复原极速版节点「#{original}」失败：#{e.message}"
      end
    end

    report = {
      'tested' => results.size,
      'checked_at' => Time.now.iso8601,
      'results' => results,
      'top' => results.select { |r| r['codex_ms'] && r['agy_ms'] }.sort_by { |r| [(r['codex_ms'].to_i + r['agy_ms'].to_i) / 2.0, r['score'].to_i, r['name']] }.first(3),
      'digest' => Digest::SHA256.hexdigest(JSON.generate(nodes(farmer('')))),
      'named_apex' => true
    }
    atomic(File.join(Engine::STATE, 'ranking.json'), report)
    FileUtils.rm_f(progress_path)
    out = status
    out['rankWarning'] = restore_warning if restore_warning
    out
  end
end
