require 'capybara'
require 'json'
require 'selenium-webdriver'
require 'uri'

$stdout.sync = true
$stderr.sync = true

browser = ENV.fetch('SMOKE_BROWSER', 'chrome')
start_url = ENV.fetch('SMOKE_START_URL')
start_label = ENV.fetch('SMOKE_START_LABEL')
destination_label = ENV.fetch('SMOKE_DESTINATION_LABEL', '')

capabilities = case browser
when 'chrome'
  {
    'platformName' => 'Android',
    'browserName' => 'Chrome',
    'appium:automationName' => 'UiAutomator2',
    'appium:udid' => ENV.fetch('ANDROID_SERIAL'),
    'appium:chromedriverExecutableDir' => ENV.fetch('CHROMEDRIVER_CACHE_DIR'),
    'appium:noReset' => true
  }
when 'safari'
  {
    'platformName' => 'iOS',
    'browserName' => 'Safari',
    'appium:automationName' => 'Safari',
    'appium:newCommandTimeout' => 300,
    'safari:useSimulator' => true,
    'safari:deviceUDID' => ENV.fetch('SIMULATOR_UDID')
  }
else
  raise "Unsupported SMOKE_BROWSER: #{browser}"
end

Capybara.register_driver(:mobile_appium) do |app|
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

Capybara.default_max_wait_time = 30
session = Capybara::Session.new(:mobile_appium)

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

begin
  puts "=== Starting mobile browser test with Capybara + Selenium + Appium (browser: #{browser}) ==="
  connection_attempts = 0
  begin
    puts 'Visiting start URL...'
    session.visit(start_url)
  rescue Selenium::WebDriver::Error::SessionNotCreatedError,
         Selenium::WebDriver::Error::UnknownError => error
    connection_attempts += 1
    retryable = error.message.match?(/not listening|timed out while connecting|RWIApplication|ECONNREFUSED/i)
    raise unless browser == 'safari' && retryable && connection_attempts < 3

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

  puts 'Clicking target link via Capybara...'
  start_link.click
  click_method = 'capybara_click'

  wait_seconds = browser == 'safari' ? 5 : 25
  unless session.has_current_path?(expected_path, ignore_query: true, wait: wait_seconds)
    raise "Did not reach #{expected_path} after clicking the link (actual: #{URI.parse(session.current_url).path})" unless browser == 'safari'

    # On GitHub Actions macOS VMs, safaridriver native touch synthesis can be dropped by Simulator.
    # Since hit-testing confirmed the link is visible and unobstructed, fall back to DOM click.
    warn 'Standard WebDriver click did not trigger navigation on iOS Simulator; falling back to DOM click'
    session.execute_script('arguments[0].click()', start_link)
    click_method = 'dom_click_fallback'
    unless session.has_current_path?(expected_path, ignore_query: true, wait: 15)
      raise "Did not reach #{expected_path} after clicking the link (actual: #{URI.parse(session.current_url).path})"
    end
  end

  puts "Reached #{expected_path} (CLICK_METHOD=#{click_method})"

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
    if browser == 'safari'
      system('xcrun', 'simctl', 'io', ENV.fetch('SIMULATOR_UDID'), 'screenshot', ENV['SCREENSHOT_PATH'])
    else
      system('adb', 'exec-out', 'screencap', '-p', out: ENV['SCREENSHOT_PATH'])
    end
  end
  sleep 2
  puts "PASS (#{browser}): Reached #{expected_path} via #{click_method}"
ensure
  begin
    session.driver.quit
  rescue StandardError => e
    warn "Driver cleanup warning: #{e.class}: #{e.message}"
  end
end
