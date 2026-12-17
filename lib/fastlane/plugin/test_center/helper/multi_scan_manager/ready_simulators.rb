module TestCenter
  module Helper
    module MultiScanManager
      # Extends one Scan::Runner so that its simulators are usable before xcodebuild starts.
      #
      # This has to happen inside scan. With :reset_simulator it erases the simulators itself, so
      # whatever was booted and waited for before it ran is gone, and xcodebuild would boot an
      # erased simulator and launch the app into it while iOS is still setting itself up.
      module ReadySimulators
        attr_accessor :simulator_ready_timeout

        def prelaunch_simulators
          super
          return unless simulator_ready_timeout.to_i.positive?

          Scan.devices.to_a.each do |device|
            # Not Device#boot: scan resets a copy of the device, so this one still has its state
            # cached as Booted and would skip the boot.
            `xcrun simctl boot #{device.udid} 2>/dev/null`
            SimulatorHelper.wait_until_ready(device.udid, simulator_ready_timeout)
          end
        end
      end
    end
  end
end
