# frozen_string_literal: true

require "capybara"
require "capybara/selenium/driver"
require "capybara/selenium/driver_specializations/chrome_driver"

# Chrome 158+ rejects Capybara 3.40's wildcard during teardown. Our tests
# only visit their own server. Use the origin of the session being reset,
# even when a different named session is current. Keep the requested storage
# types and let cleanup failures fail the test.
if Capybara::VERSION == "3.40.0"
  module ChromeTestOrigin
    private

    def execute_cdp(command, params = {})
      if command == "Storage.clearDataForOrigin" && params[:origin] == "*" && session&.server
        params = params.merge(origin: session.server.base_url)
      end

      super(command, params)
    end
  end

  Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeTestOrigin)
end
