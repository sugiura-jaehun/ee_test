require 'capybara'
require 'json'
require 'selenium-webdriver'
require 'uri'

$stdout.sync = true
$stderr.sync = true

start_url = ENV.fetch('SMOKE_START_URL')
start_label = ENV.fetch('SMOKE_START_LABEL')
destination_label = ENV.fetch('SMOKE_DESTINATION_LABEL', '')
driver_mode = ENV.fetch('IOS_DRIVER_MODE', 'safari-driver')
udid = ENV.fetch('SIMULATOR_UDID')

capabilities = case driver_mode
when 'safari-driver'
  {
    'platformName' => 'iOS',
    'browserName' => 'Safari',
    'appium:automationName' => 'Safari',
    'appium:newCommandTimeout' => 300,
    'safari:useSimulator' => true,
    'safari:deviceUDID' => udid
  }
when 'xcuitest'
  {
    'platformName' => 'iOS',
    'browserName' => 'Safari',
    'appium:automationName' => 'XCUITest',
    'appium:udid' => udid,
    'appium:deviceName' => ENV.fetch('SIMULATOR_NAME', 'iPhone 16'),
    'appium:platformVersion' => ENV.fetch('SIMULATOR_IOS_VERSION'),
    'appium:webDriverAgentUrl' => 'http://127.0.0.1:8100',
    'appium:webviewConnectTimeout' => 30_000,
    'appium:webviewConnectRetries' => 30,
    'appium:includeSafariInWebviews' => true,
    'appium:newCommandTimeout' => 300,
    'appium:noReset' => true,
    'appium:nativeWebTap' => ENV.fetch('NATIVE_WEB_TAP', 'false') == 'true'
  }
else
  raise "Unsupported IOS_DRIVER_MODE: #{driver_mode}"
end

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

def install_event_probe(session, element)
  session.execute_script(<<~JS, element)
    const link = arguments[0];
    sessionStorage.removeItem('smoke-touch-events');
    for (const type of ['pointerdown', 'touchstart', 'touchend', 'mousedown', 'mouseup', 'click']) {
      document.addEventListener(type, event => {
        const events = JSON.parse(sessionStorage.getItem('smoke-touch-events') || '[]');
        if (events.length < 20) {
          events.push({
            type,
            hitLink: link.contains(event.target),
            tag: event.target && event.target.tagName,
            trusted: event.isTrusted
          });
          sessionStorage.setItem('smoke-touch-events', JSON.stringify(events));
        }
      }, { capture: true });
    }
  JS
end

def read_event_probe(session)
  session.evaluate_script("sessionStorage.getItem('smoke-touch-events')") || 'none'
rescue StandardError => e
  "unreadable (#{e.class}: #{e.message})"
end

def log_hit_test(session, element)
  info = session.evaluate_script(<<~JS, element)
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
        hitClass: hit ? hit.className : null,
        hitIsLink: hit ? el.contains(hit) : false
      };
    })()
  JS
  puts "Link geometry and hit test: #{JSON.generate(info)}"
end

begin
  puts "=== Starting Capybara + Selenium + Appium test (mode: #{driver_mode}) ==="
  connection_attempts = 0
  begin
    puts 'Visiting start URL...'
    session.visit(start_url)
  rescue Selenium::WebDriver::Error::SessionNotCreatedError,
         Selenium::WebDriver::Error::UnknownError => error
    connection_attempts += 1
    retryable = error.message.match?(/not listening|timed out while connecting|RWIApplication|ECONNREFUSED/i)
    raise unless retryable && connection_attempts < 3

    warn "Session startup retryable error (#{error.class}); retrying (attempt #{connection_attempts + 1} of 3): #{error.message}"
    sleep 3
    retry
  end

  puts "Loaded page path: #{URI.parse(session.current_url).path}"
  start_link = session.find(:link, start_label, exact: true, match: :first)
  start_page = URI.parse(session.current_url)
  expected_path = URI.join(start_page.to_s, start_link[:href]).path
  raise 'Start link does not lead to a different page' if expected_path == start_page.path

  puts "Found start link leading to #{expected_path}; scrolling into view"
  session.execute_script("arguments[0].scrollIntoView({ block: 'center' })", start_link)
  sleep 1
  log_hit_test(session, start_link)
  install_event_probe(session, start_link)

  click_methods = [
    ['capybara_click', -> { start_link.click }],
    ['w3c_mouse_action', -> {
      session.driver.browser.action.move_to(start_link.native).click.perform
    }],
    ['w3c_touch_action', -> {
      actions = session.driver.browser.action
      actions.add_pointer_input(:touch, 'finger')
      actions.click(start_link.native, device: 'finger').perform
    }],
    ['js_click', -> {
      session.execute_script('arguments[0].click()', start_link)
    }]
  ]

  succeeded_method = nil
  click_methods.each do |name, action|
    puts "Attempting click method: #{name}"
    begin
      action.call
    rescue StandardError => e
      warn "Click method #{name} raised #{e.class}: #{e.message}"
    end

    if session.has_current_path?(expected_path, ignore_query: true, wait: 10)
      succeeded_method = name
      puts "SUCCESS: Navigated to #{expected_path} using #{name}"
      break
    end

    warn "Click method #{name} did not navigate. Current path: #{URI.parse(session.current_url).path}, windows: #{session.windows.size}, events: #{read_event_probe(session)}"
  end

  unless succeeded_method
    raise "None of the click methods navigated to #{expected_path}"
  end

  puts "CLICK_METHOD=#{succeeded_method}"

  unless destination_label.empty?
    retries = 0
    begin
      destination = session.find(:link, destination_label, exact: true, visible: :all, match: :first)
      puts 'Scrolling to the destination consultation link'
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

      warn "Stale element while checking destination link; retrying (#{retries}/3)"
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
  puts "PASS: Reached #{expected_path} via #{succeeded_method}"
ensure
  begin
    session.driver.quit
  rescue StandardError => e
    warn "Driver cleanup warning: #{e.class}: #{e.message}"
  end
end
