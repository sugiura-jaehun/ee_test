require 'capybara'
require 'json'
require 'net/http'
require 'selenium-webdriver'
require 'uri'

$stdout.sync = true
$stderr.sync = true

start_url = ENV.fetch('SMOKE_START_URL', 'https://pla-cole.wedding/')
start_label = ENV.fetch('SMOKE_START_LABEL', 'プロに相談')
destination_label = ENV.fetch('SMOKE_DESTINATION_LABEL', '')
udid = ENV.fetch('SIMULATOR_UDID')
appium_url = 'http://127.0.0.1:4723'

capabilities = {
  'platformName' => 'iOS',
  'appium:automationName' => 'XCUITest',
  'appium:udid' => udid,
  'appium:deviceName' => ENV.fetch('SIMULATOR_NAME'),
  'appium:platformVersion' => ENV.fetch('SIMULATOR_IOS_VERSION'),
  'appium:bundleId' => 'org.example.webviewsmoke',
  'appium:webDriverAgentUrl' => 'http://127.0.0.1:8100',
  'appium:isHeadless' => true,
  'appium:noReset' => true,
  'appium:newCommandTimeout' => 300,
  'appium:webviewConnectTimeout' => 30_000,
  'appium:webviewConnectRetries' => 30,
  'appium:nativeWebTap' => ENV.fetch('NATIVE_WEB_TAP', 'false') == 'true',
  'appium:processArguments' => {
    'env' => { 'WEBVIEW_START_URL' => start_url }
  }
}

Capybara.register_driver(:ios_webview_appium) do |app|
  http = Selenium::WebDriver::Remote::Http::Default.new
  http.read_timeout = 180
  Capybara::Selenium::Driver.new(
    app,
    browser: :remote,
    url: appium_url,
    http_client: http,
    capabilities: [Selenium::WebDriver::Remote::Capabilities.new(capabilities)]
  )
end

Capybara.default_max_wait_time = 30
session = Capybara::Session.new(:ios_webview_appium)

def appium_request(base_url, method, path, body = nil)
  uri = URI.join("#{base_url}/", path.sub(%r{^/}, ''))
  http = Net::HTTP.new(uri.host, uri.port)
  http.open_timeout = 15
  http.read_timeout = 90
  req = method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
  if body
    req['Content-Type'] = 'application/json'
    req.body = JSON.generate(body)
  end
  resp = http.request(req)
  parsed = resp.body && !resp.body.empty? ? JSON.parse(resp.body) : {}
  raise "Appium #{method.upcase} #{path} failed (#{resp.code}): #{resp.body}" unless resp.is_a?(Net::HTTPSuccess)

  parsed
end

def switch_to_webview_context(appium_url, session_id, timeout: 60)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  last_contexts = []
  loop do
    contexts = appium_request(appium_url, :get, "/session/#{session_id}/contexts").fetch('value', [])
    last_contexts = contexts
    puts "Available contexts: #{contexts.inspect}"
    webview = contexts.find { |c| c.start_with?('WEBVIEW_') }
    if webview
      puts "Switching to context: #{webview}"
      appium_request(appium_url, :post, "/session/#{session_id}/context", { name: webview })
      return webview
    end
    break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    sleep 2
  end
  raise "No WEBVIEW context appeared within #{timeout}s (last contexts: #{last_contexts.inspect})"
end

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
          top: Math.round(rect.top),
          left: Math.round(rect.left),
          width: Math.round(rect.width),
          height: Math.round(rect.height)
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
    for (const type of ['touchstart', 'touchend', 'pointerdown', 'click']) {
      document.addEventListener(type, event => {
        const events = JSON.parse(sessionStorage.getItem('smoke-touch-events') || '[]');
        if (events.length < 20) {
          events.push({
            type,
            hitLink: link.contains(event.target),
            trusted: event.isTrusted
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
  puts "=== Starting iOS WKWebView App test with Capybara + Selenium + Appium (iOS #{ENV['SIMULATOR_IOS_VERSION']}) ==="
  sid = session.driver.browser.session_id
  puts "Appium XCUITest session created: #{sid}"

  switch_to_webview_context(appium_url, sid, timeout: 60)

  expected_host = URI.parse(start_url).host
  Selenium::WebDriver::Wait.new(timeout: 30, interval: 1, message: 'WebView did not finish loading start URL').until do
    url = session.current_url.to_s
    URI.parse(url).host == expected_host
  rescue URI::InvalidURIError
    false
  end

  puts "WebView loaded page path: #{URI.parse(session.current_url).path}"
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

  puts 'Clicking target link via Capybara...'
  start_link.click
  click_method = 'capybara_click'

  unless session.has_current_path?(expected_path, ignore_query: true, wait: 12)
    warn "Standard click did not navigate (events: #{JSON.generate(read_event_probe(session))}); falling back to DOM click"
    session.execute_script('arguments[0].click()', start_link)
    click_method = 'dom_click_fallback'
    unless session.has_current_path?(expected_path, ignore_query: true, wait: 15)
      raise "WebView did not reach #{expected_path} (actual: #{URI.parse(session.current_url).path})"
    end
  end

  events = read_event_probe(session)
  puts "Reached #{expected_path} (CLICK_METHOD=#{click_method}, events=#{JSON.generate(events)})"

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
  puts "PASS (ios-webview): Reached #{expected_path} via #{click_method}"
ensure
  begin
    session.driver.quit
  rescue StandardError => e
    warn "Driver cleanup warning: #{e.class}: #{e.message}"
  end
end
