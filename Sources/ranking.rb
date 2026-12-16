require 'tmpdir'
require 'digest'
require 'socket'
require 'securerandom'
require 'timeout'
require 'fileutils'
require 'time'
require 'json'

# Each candidate gets a separate loopback core. No checks change the user's live proxy.
class Ranking
  def self.top(rows)
    rows.select { |r| r['codex_ms'] && r['agy_ms'] }.sort_by do |r|
      [r['codex_ms'].to_i + r['agy_ms'].to_i, r['score'].to_i, r['name']]
    end.first(3)
  end

  def self.fresh?(row)
    (0..604_800).cover?(Time.now - Time.iso8601(row.fetch('tested_at')))
  rescue KeyError, TypeError, ArgumentError
    false
  end

  def initialize(core, proxies, names, dns = nil, progress_path: nil, existing: [], source: 'farm', origins: {})
    @signatures = proxies.to_h do |node|
      key = node['name']
      [key, Digest::SHA256.hexdigest(JSON.generate(['ai-v2',source,origins[key],node,dns, node['dialer-proxy'] && proxies]))]
    end
    @core, @proxies, @names, @dns = core, proxies, names, dns
    @progress_path = progress_path
    @existing = Array(existing)
  end

  def valid?(row)
    row.is_a?(Hash) && @signatures.key?(row['name']) && row['fingerprint'] == @signatures[row['name']] && Ranking.fresh?(row)
  end

  def run
    existing_map = @existing.each_with_object({}) { |r, h| h[r['name']] = r if valid?(r) && r['codex_ms'] && r['agy_ms'] }
    results = []
    pending = []
    @names.each do |name|
      if existing_map.key?(name)
        results << existing_map[name]
      else
        pending << name
      end
    end

    jobs = Queue.new
    pending.each { |name| jobs << name }
    mutex = Mutex.new
    write_progress(results, pending.first)

    workers = [4, pending.size].min.times.map do
      Thread.new do
        loop do
          name = jobs.pop(true) rescue break
          mutex.synchronize { write_progress(results, name) }
          record = test(name).merge('fingerprint'=>@signatures[name])
          mutex.synchronize do
            results << record
            write_progress(results, nil)
          end
        end
      end
    end
    workers.each(&:value)
    top = Ranking.top(results)
    {'checked_at' => results.map { |r| r['tested_at'] }.compact.max || Time.now.iso8601, 'tested' => results.size, 'top' => top, 'results' => results}
  end

  def write_progress(results, current)
    return unless @progress_path
    payload = {
      'total' => @names.size,
      'completed' => results.size,
      'current' => current,
      'updated_at' => Time.now.iso8601,
      'results' => results
    }
    dir = File.dirname(@progress_path)
    Tempfile.create('rank-prog', dir) do |f|
      f.write(JSON.generate(payload))
      f.flush
      File.rename(f.path, @progress_path)
    end
  rescue StandardError
    nil
  end

  def cli(dir, env, args)
    workspace = File.join(dir, 'workspace')
    Dir.mkdir(workspace, 0700) unless Dir.exist?(workspace)
    output = File.join(dir, 'output')
    pid = Process.spawn(env, *args, chdir: workspace, pgroup: true, in: File::NULL, out: output, err: File::NULL)
    _, status = Timeout.timeout(45) { Process.wait2(pid) }
    status.success? ? File.read(output) : ''
  rescue Timeout::Error
    Process.kill('KILL', -pid) rescue nil
    Process.wait2(pid) rescue nil
    ''
  end

  def model(dir, proxy, service, log)
    nonce = 'OK' + SecureRandom.hex(5)
    prompt = "Reply with exactly #{nonce}. Do not use tools."
    env = {}
    %w[HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy].each { |k| env[k] = proxy }
    env['NO_PROXY'] = env['no_proxy'] = 'localhost,127.0.0.1,::1'
    env['PATH'] = [File.expand_path('~/.local/bin'), File.expand_path('~/.npm-global/bin'), '/opt/homebrew/bin', '/usr/local/bin', ENV['PATH']].join(':')
    offset = File.exist?(log) ? File.size(log) : 0
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if service == 'codex'
      answer = File.join(dir, 'reply')
      cli(dir, env, ['codex', 'exec', '--ignore-user-config', '--ephemeral', '--skip-git-repo-check', '-s', 'read-only', '-o', answer, prompt])
      reply = File.exist?(answer) ? File.read(answer) : ''
      domain = /(?:chatgpt\.com|api\.openai\.com):443/i
    else
      reply = cli(dir, env, ['agy', '--sandbox', '--mode', 'plan', '--disable-slash-commands', '--print-timeout', '40s', '-p', prompt])
      domain = /(?:cloudcode-pa|businessaicode|aiplatform|generativelanguage)\.googleapis\.com:443/i
    end
    ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round
    current_size = File.exist?(log) ? File.size(log) : 0
    length = [current_size - offset, 0].max
    trace = length > 0 ? File.binread(log, length, offset) : ''
    return ms if reply.strip == nonce && trace.match?(domain)
    nil
  end

  def detect_physical_interface
    out, status = Open3.capture2('/usr/sbin/netstat', '-rn', '-f', 'inet')
    return nil unless status.success?
    out.each_line do |line|
      parts = line.split
      next unless parts.first == 'default' && parts.size >= 4
      iface = parts[3]
      next if iface.nil? || iface.empty?
      next if iface.match?(/\A(?:utun|lo|bridge|awdl|llw|gif|stf|ap)/)
      return iface
    end
    nil
  rescue StandardError
    nil
  end

  def rewrite_probe_dns(dns_cfg)
    cleaned = Marshal.load(Marshal.dump(dns_cfg.reject { |key, _| key == 'listen' }))
    rewrite = lambda do |val|
      case val
      when String then val.gsub(/#(?:PROXY|当前节点)\b/, '#TIZI-PROBE')
      when Array then val.map { |item| rewrite.call(item) }
      when Hash then val.transform_values { |v| rewrite.call(v) }
      else val
      end
    end
    %w[nameserver fallback nameserver-policy].each do |k|
      cleaned[k] = rewrite.call(cleaned[k]) if cleaned.key?(k)
    end
    cleaned
  end

  def start_probe_core(dir, name)
    iface = detect_physical_interface
    2.times do
      port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
      path = File.join(dir, "core-#{port}.json")
      log = File.join(dir, "core-#{port}.log")
      cfg = {
        'mixed-port' => port, 'mode' => 'rule', 'allow-lan' => false, 'log-level' => 'info',
        'proxies' => @proxies,
        'proxy-groups' => [{'name' => 'TIZI-PROBE', 'type' => 'select', 'proxies' => [name]}],
        'rules' => ['MATCH,TIZI-PROBE']
      }
      cfg['interface-name'] = iface if iface
      if @dns
        cfg['dns'] = rewrite_probe_dns(@dns)
        %w[geoip.dat geosite.dat Country.mmdb].each do |file|
          src = File.join(File.dirname(@core), file)
          dst = File.join(dir, file)
          next if File.exist?(dst) || !File.exist?(src)
          begin
            File.link(src, dst)
          rescue Errno::EXDEV, Errno::EPERM
            FileUtils.cp(src, dst)
          end
        end
      end
      File.write(path, JSON.generate(cfg))
      pid = spawn(@core, '-d', dir, '-f', path, out: log, err: [:child, :out])
      ready = 80.times.any? do
        begin
          TCPSocket.open('127.0.0.1', port, &:close)
          true
        rescue Errno::ECONNREFUSED
          sleep 0.03
          false
        end
      end
      return [pid, port, log] if ready
      Process.kill('TERM', pid) rescue nil
      Process.wait2(pid) rescue nil
    end
    raise '测试内核启动失败'
  end

  def test(name)
    record = {'name' => name, 'tested_at' => Time.now.iso8601}
    Dir.mktmpdir('tizi-rank') do |dir|
      pid, port, log = start_probe_core(dir, name)
      begin
        proxy = "http://127.0.0.1:#{port}"
        urls = {
          'codex' => 'https://chatgpt.com/backend-api/codex/models',
          'agy' => 'https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels'
        }
        urls.each do |key, url|
          code, _, ok = Open3.capture3('/usr/bin/curl', '-q', '-sS', '-x', proxy, '--noproxy', '', '-o', '/dev/null', '-w', '%{http_code}', '--max-time', '6', url)
          record[key + '_http'] = ok.success? ? code.to_i : 0
        end
        if urls.keys.all? { |k| record[k + '_http'] > 0 }
          urls.keys.map do |key|
            Thread.new do
              work = File.join(dir, key)
              Dir.mkdir(work, 0700)
              [key, model(work, proxy, key, log)]
            end
          end.each { |thread| key, ms = thread.value; record[key + '_ms'] = ms }
          if record['codex_ms'] && record['agy_ms']
            record['score'] = [record['codex_ms'], record['agy_ms']].max
          end
        end
      ensure
        Process.kill('TERM', pid) rescue nil
        Process.wait2(pid) rescue nil
      end
    end
    record
  rescue Errno::ENOENT => e
    record.merge('error' => "缺少可执行文件 #{File.basename(e.message)}")
  rescue StandardError => e
    record.merge('error' => e.class.name)
  end
end
