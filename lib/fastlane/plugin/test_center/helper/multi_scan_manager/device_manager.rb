require 'tmpdir'

module FastlaneCore
  class DeviceManager
    class Device
      def clone
        raise 'Can only clone iOS Simulators' unless self.is_simulator
        Device.new(
          name: self.name,
          udid: `xcrun simctl clone #{self.udid} '#{self.name}'`.chomp,
          os_type: self.os_type,
          os_version: self.os_version,
          state: self.state,
          is_simulator: self.is_simulator
        )
      end

      # fastlane's own #reset ignores whether the erase worked. Remember it, so that nobody takes a
      # simulator for a clean one when it still holds what an earlier run left on it.
      def self.erased
        @erased ||= {}
      end

      def reset
        UI.message("Resetting #{self}")
        shutdown
        `xcrun simctl erase #{self.udid}`
        Device.erased[self.udid] = $?.success?
        UI.important("Could not erase #{self}") unless Device.erased[self.udid]
      end

      def rename(newname)
        `xcrun simctl rename #{self.udid} '#{newname}'`
        self.name = newname
      end

      def disable_hardware_keyboard
        # Every process that prepares simulators rewrites this one file as a whole, so two at once
        # would lose each other's change.
        File.open(Device.keyboard_preferences_lock, File::RDWR | File::CREAT) do |lock|
          lock.flock(File::LOCK_EX)
          write_hardware_keyboard_preference
        end
      end

      def self.keyboard_preferences_lock
        File.join(Dir.tmpdir, 'multi_scan-keyboard-preferences.lock')
      end

      def write_hardware_keyboard_preference
        UI.verbose("Disabling hardware keyboard for #{self.udid}")
        plist_filepath = File.expand_path("~/Library/Preferences/com.apple.iphonesimulator.plist")
        keyboard_pref_key = ":DevicePreferences:#{self.udid}:ConnectHardwareKeyboard"

        command = "/usr/libexec/PlistBuddy -c \"Set #{keyboard_pref_key} false\" #{plist_filepath} 2>/dev/null || "
        command << "/usr/libexec/PlistBuddy -c \"Add #{keyboard_pref_key} bool false\" #{plist_filepath}"

        `#{command}`
      end

      def boot
        return unless is_simulator
        return unless os_type == "iOS"
        return if self.state == 'Booted'

        UI.message("Booting #{self}")

        `xcrun simctl boot #{self.udid} 2>/dev/null`
        self.state = 'Booted'
      end

      def shutdown
        return unless is_simulator
        return unless os_type == "iOS"
        return if self.state == 'Shutdown'

        UI.message("Shutting down #{self.udid}")
        `xcrun simctl shutdown #{self.udid} 2>/dev/null`
        self.state = 'Shutdown'
      end
    end
  end
end
