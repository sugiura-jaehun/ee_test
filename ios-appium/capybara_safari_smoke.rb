require 'capybara'
require 'json'
require 'net/http'
require 'selenium-webdriver'
require 'uri'

$stdout.sync = true
$stderr.sync = true

start_url = ENV.fetch('SMOKE_START_URL')
start_label = ENV.fetch('SMOKE_START_LABEL')
destination_label = ENV.fetch('SMOKE_DESTINATION_LABEL', '')
udid = ENV.fetch('SIMULATOR_UDID')
wda_url = ENV.fetch('WDA_URL', 'http://127.0.0.1:8100')

class WdaClient
  def initialize(base_url)
    @base_uri = URI(base_url)
    @session_id = nil
  end

  def start_session
    # Empty capabilities attach to the currently foregrounded app (Safari) without relaunching it.
    res = request(:post, '/session', { capabilities: { alwaysMatch: {} } })
    @session_id = res.dig('value', 'sessionId') || res['sessionId']
    raise "WDA did not return a sessionId: #{res.inspect}" unless @session_id

    puts "WDA session attached: #{@session_id}"
    @session_id
  end

  def window_size
    res = request(:get, "/session/#{@session_id}/window/size")
    res.fetch('value')
  end

  def tap(x, y)
    payload = {
      actions: [
        {
          type: 'pointer',
          id: 'finger1',
          parameters: { pointerType: 'touch' },
          actions: [
            { type: 'pointerMove', duration: 0, x: x.round, y: y.round },
            { type: 'pointerDown', button: 0 },
            { type: 'pause', duration: 60 },
            { type: 'pointerUp', button: 0 }
          ]
        }
      ]
    }
    request(:post, "/session/#{@session_id}/actions", payload)
  end

  def quit
    return unless @session_id

    request(:delete, "/session/#{@session_id}")
  rescue StandardError => e
    warn "WDA session cleanup warning: #{e.class}: #{e.message}"
  ensure
    @session_id = nil
  end

  private

  def request(method, path, body = nil)
    uri = URI.join(@base_uri.to_s.end_with?('/') ? @base_uri.to_s : "#{@base_uri}/", path.sub(%r{^/}, ''))
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = 15
    http.read_timeout = 60
    req = case method
          when :get then Net::HTTP::Get.new(uri)
          when :post then Net::HTTP::Post.new(uri)
          when :delete then Net::HTTP::Delete.new(uri)
          else raise "Unsupported HTTP method: #{method}"
          end
    if body
      req['Content-Type'] = 'application/json'
      req.body = JSON.generate(body)
    end
    resp = http.request(req)
    parsed = resp.body && !resp.body.empty? ? JSON.parse(resp.body) : {}
    unless resp.is_a?(Net::HTTPSuccess)
      raise "WDA #{method.upcase} #{path} failed (#{resp.code}): #{resp.body}"
    end
    parsed
  end
end

capabilities = {
  'platformName' => 'iOS',
  'browserName' => 'Safari',
  'appium:automationName' => 'Safari',
  'appium:newCommandTimeout' => 300,
  'safari:useSimulator' => true,
  'safari:deviceUDID' => udid
}

Capybara.register_driver(:ios_safari_appium) do |app|
  http = Selenium::WebDriver::Remote::Http::Default.new
  http.read_timeout = 180
  Capybara::Selenium::Driver.new(
    app,
    browser: :remote,
    url: 'http://127.0.0.1:4723',
    http_client: http,
    capabilities: [Selenium::WebDriver::Remote::Capabilities.new(capabilities)]
  )
end

Capybara.default_max_wait_time = 25
session = Capybara::Session.new(:ios_safari_appium)
wda = WdaClient.new(wda_url)

def hit_test(session, element)
  session.evaluate_script(<<~JS, element)
    (() => {
      const el = arguments[0];
      const rect = el.getBoundingClientRect();
      const cx = rect.left + rect.width / 2;
      const cy = rect.top + rect.height / 2;
      const hit = document.elementFromPoint(cx, cy);
      return {
        rect: {
          top: rect.top,
          left: rect.left,
          width: rect.width,
          height: rect.height
        },
        viewport: {
          width: window.innerWidth,
          height: window.innerHeight,
          scrollY: Math.round(window.scrollY)
        },
        hitTag: hit ? hit.tagName : null,
        hitIsLink: hit ? el.contains(hit) : false
      };
    })()
  JS
end

def install_event_probe(session, element)
  session.execute_script(<<~JS, element)
    const link = arguments[0];
    sessionStorage.removeItem('smoke-touch-events');
    for (const type of ['touchstart', 'touchend', 'pointerdown', 'pointerup', 'click']) {
      document.addEventListener(type, event => {
        const events = JSON.parse(sessionStorage.getItem('smoke-touch-events') || '[]');
        if (events.length < 20) {
          const touch = (event.changedTouches && event.changedTouches[0]) || (event.touches && event.touches[0]);
          const clientX = touch ? Math.round(touch.clientX) : (typeof event.clientX === 'number' ? Math.round(event.clientX) : null);
          const clientY = touch ? Math.round(touch.clientY) : (typeof event.clientY === 'number' ? Math.round(event.clientY) : null);
          events.push({
            type,
            hitLink: link.contains(event.target),
            tag: event.target && event.target.tagName,
            trusted: event.isTrusted,
            clientX,
            clientY
          });
          sessionStorage.setItem('smoke-touch-events', JSON.stringify(events));
        }
      }, { capture: true });
    }
  JS
end

def read_event_probe(session)
  raw = session.evaluate_script("sessionStorage.getItem('smoke-touch-events')")
  raw ? JSON.parse(raw) : []
rescue StandardError => e
  warn "Could not read event probe: #{e.class}: #{e.message}"
  []
end

begin
  puts '=== Starting Hybrid iPhone Safari test (Capybara + SafariDriver + WDA native tap) ==='
  connection_attempts = 0
  begin
    puts 'Visiting start URL...'
    session.visit(start_url)
  rescue Selenium::WebDriver::Error::SessionNotCreatedError,
         Selenium::WebDriver::Error::UnknownError => error
    connection_attempts += 1
    retryable = error.message.match?(/not listening|timed out while connecting|RWIApplication|ECONNREFUSED/i)
    raise unless retryable && connection_attempts < 3

    warn "Safari WebDriver startup retry (#{connection_attempts + 1}/3): #{error.message}"
    sleep 3
    retry
  end

  puts "Loaded page path: #{URI.parse(session.current_url).path}"
  start_link = session.find(:link, start_label, exact: true, match: :first)
  start_page = URI.parse(session.current_url)
  expected_path = URI.join(start_page.to_s, start_link[:href]).path
  raise 'Start link does not lead to a different page' if expected_path == start_page.path

  puts "Found target link leading to #{expected_path}; scrolling into view"
  session.execute_script("arguments[0].scrollIntoView({ block: 'center' })", start_link)
  sleep 1

  info = hit_test(session, start_link)
  puts "Link geometry and hit test: #{JSON.generate(info)}"
  raise 'Target link is obscured or outside the viewport' unless info['hitIsLink']

  install_event_probe(session, start_link)

  wda.start_session
  screen = wda.window_size
  puts "WDA screen size: #{JSON.generate(screen)}"

  scale_x = screen['width'].to_f / info['viewport']['width'].to_f
  # iOS 26 Safari Compact/Bottom bar places WebView directly below the Dynamic Island / status bar (~62pt on iPhone 17).
  top_offset = 62.0
  target_cx = info['rect']['left'] + info['rect']['width'] / 2.0
  target_cy = info['rect']['top'] + info['rect']['height'] / 2.0
  tap_x = (target_cx * scale_x).round
  tap_y = (top_offset + target_cy * scale_x).round

  puts "Sending WDA native touch tap at (#{tap_x}, #{tap_y}) [viewport center=(#{target_cx.round}, #{target_cy.round}), scale=#{scale_x.round(3)}, top_offset=#{top_offset}]"
  wda.tap(tap_x, tap_y)

  unless session.has_current_path?(expected_path, ignore_query: true, wait: 10)
    events = read_event_probe(session)
    puts "Events after first native tap: #{JSON.generate(events)}"
    landed = events.find { |e| e['clientY'] }
    if landed
      measured_offset = tap_y - (landed['clientY'] * scale_x)
      corrected_y = (measured_offset + target_cy * scale_x).round
      puts "Calibrating top_offset from landed clientY=#{landed['clientY']}: measured_offset=#{measured_offset.round(1)}, retrying native tap at (#{tap_x}, #{corrected_y})"
      session.execute_script("sessionStorage.removeItem('smoke-touch-events')")
      wda.tap(tap_x, corrected_y)
    end

    unless session.has_current_path?(expected_path, ignore_query: true, wait: 12)
      events_after = read_event_probe(session)
      warn "Events after retry: #{JSON.generate(events_after)}"
      raise "Native WDA tap did not navigate to #{expected_path} (actual: #{URI.parse(session.current_url).path})"
    end
  end

  recorded_events = read_event_probe(session)
  puts "Recorded touch events on page: #{JSON.generate(recorded_events)}"
  trusted_touch = recorded_events.any? { |e| e['trusted'] == true && %w[touchstart touchend pointerdown click].include?(e['type']) }
  puts "Trusted native touch confirmed: #{trusted_touch}"
  puts "Reached #{expected_path} (CLICK_METHOD=wda_native_tap)"

  unless destination_label.empty?
    retries = 0
    begin
      destination = session.find(:link, destination_label, exact: true, visible: :all, match: :first)
      puts 'Scrolling to destination consultation link'
      session.execute_script("arguments[0].scrollIntoView({ block: 'center' })", destination)
      sleep 1
      in_viewport = session.evaluate_script(<<~JS, destination)
        (() => {
          const { top, right, bottom, left } = arguments[0].getBoundingClientRect();
          const viewport = window.visualViewport;
          return top >= viewport.offsetTop && left >= viewport.offsetLeft &&
            bottom <= viewport.offsetTop + viewport.height &&
            right <= viewport.offsetLeft + viewport.width;
        })()
      JS
    rescue Selenium::WebDriver::Error::StaleElementReferenceError
      retries += 1
      raise if retries >= 3

      warn "Stale element on destination page; retrying (#{retries}/3)"
      sleep 1
      retry
    end
    puts "Destination link visible in viewport: #{in_viewport}"
    raise 'Destination consultation link is outside the visible screen' unless in_viewport
  end

  if ENV['SCREENSHOT_PATH']
    system('xcrun', 'simctl', 'io', udid, 'screenshot', ENV['SCREENSHOT_PATH'])
  end
  sleep 2
  puts "PASS: Reached #{expected_path} via wda_native_tap (trusted=#{trusted_touch})"
ensure
  wda.quit
  begin
    session.driver.quit
  rescue StandardError => e
    warn "Driver cleanup warning: #{e.class}: #{e.message}"
  end
end
