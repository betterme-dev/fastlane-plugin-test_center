require 'json'
require 'tempfile'

module TestCenter
  module Helper
    module MultiScanManager
      class SimulatorHelper
        def initialize(options)
          @options = options
          # TODO: add byebug to make sure we're mocking this
          @all_simulators = FastlaneCore::DeviceManager.simulators('iOS') 
        end

        # True when every simulator the clones were made from was erased by this process.
        attr_reader :cloned_from_erased

        def setup
          if @options[:parallel_testrun_count] > 1 && @options.fetch(:pre_delete_cloned_simulators, true)
            delete_multi_scan_cloned_simulators
          end
        end

        def parallel_destination_simulators
          remaining_desired_simulators = @options[:parallel_testrun_count] || 0

          simulators = []
          if @options[:reuse_simulators_for_parallel_testruns]
            matching_simulators = find_matching_destination_simulators(remaining_desired_simulators)
            remaining_desired_simulators -= matching_simulators.size
            (0...matching_simulators.size).each do |s|
              simulators << [matching_simulators[s]]
            end
          end

          if remaining_desired_simulators > 0
            simulators.concat(clone_destination_simulators(remaining_desired_simulators))
          end
          simulators
        end

        def find_matching_destination_simulators(remaining_desired_simulators)
          destination = Scan.config[:destination].clone.first

          desired_device = @all_simulators.find do |simulator|
            match = destination.match(/id=(?<udid>[^,]+)/) 
            match && match[:udid] == simulator.udid
          end

          matching_simulators = @all_simulators.find_all do |simulator|
            desired_device.os_version == simulator.os_version && simulator.name =~ /#{Regexp.escape(desired_device.name)} Clone \d #{self.class.name}<[^>]+>/ 
          end
          matching_simulators.first(remaining_desired_simulators)
        end

        def simulator_matches_destination(simulator, destination)
          match = destination.match(/id=(?<udid>[^,]+)/)
          if match
            found_match = (match[:udid] == simulator.udid)
          else
            match = destination.match(/name=(?<name>[^,]+)/)
            name = match[:name] || ''
            match = destination.match(/OS=(?<os_version>[^,]+)/)
            os_version = match[:os_version] || ''

            found_match = (name == simulator.name && os_version == simulator.os_version)
          end
          found_match
        end

        def clone_destination_simulators(remaining_desired_simulators)
          cloned_simulators = []

          run_count = remaining_desired_simulators
          destinations = Scan.config[:destination].clone
          original_simulators = @all_simulators.find_all do |simulator|
            found_simulator = destinations.find do |destination|
              simulator_matches_destination(simulator, destination)
            end
            if found_simulator
              destinations.delete(found_simulator)
            end

            !found_simulator.nil?
          end
          original_simulators.each(&:shutdown)
          @cloned_from_erased = original_simulators.any? && original_simulators.all? do |simulator|
            FastlaneCore::DeviceManager::Device.erased[simulator.udid]
          end
          (0...run_count).each do |batch_index|
            cloned_simulators << []
            original_simulators.each do |simulator|
              cloned_simulator = simulator.clone
              new_first_name = simulator.name.sub(/( ?\(.*| ?$)/, " Clone #{batch_index + 1}")
              FastlaneCore::UI.verbose("Cloned simulator #{simulator.name} to (name=#{new_first_name}, udid=#{cloned_simulator.udid}, OS=#{cloned_simulator.ios_version})")
              # The pid tells the clones of processes that test different devices at the same time apart.
              new_last_name = "#{self.class.name}<#{Process.pid}>"
              cloned_simulator.rename("#{new_first_name} #{new_last_name}")

              cloned_simulators.last << cloned_simulator
            end
          end
          cloned_simulators
        end

        # Only the clones the given process has made, however far it got with them.
        def self.delete_clones_of(pid)
          FastlaneCore::DeviceManager.simulators('iOS').each do |simulator|
            simulator.delete if simulator.name.end_with?("#{name}<#{pid}>")
          end
        end

        def delete_multi_scan_cloned_simulators
          FastlaneCore::DeviceManager.simulators('iOS').each do |simulator|
            simulator.delete if /#{self.class.name}<\d+>/ =~ simulator.name
          end
        end

        # Any app that ships with every iOS simulator will do: it only has to be a valid target.
        READINESS_PROBE_BUNDLE_ID = 'com.apple.Preferences'
        READINESS_PROBE_INTERVAL = 1

        # `simctl boot`, and even `simctl bootstatus`, return long before a fresh clone's
        # notification service answers when several clones start at once. An app that calls
        # UNUserNotificationCenter while it launches then hangs on its main thread, and the first
        # test of the batch fails on a launch that takes minutes. A simulated push goes through that
        # same service and returns only once it answers, so use it to tell when the clone is usable.
        #
        # This only ever waits. A simulator that does not answer in time is left as it is and gets
        # its tests anyway, because restarting it here would lose the batch.
        def self.wait_until_ready(udid, timeout)
          return true unless timeout.positive?

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          deadline = started + timeout
          Tempfile.create(['multi-scan-readiness', '.json']) do |payload|
            # It has to be a visible one: the service refuses a silent push whatever state it is in.
            payload.write(JSON.generate(aps: { alert: 'ready?' }))
            payload.flush
            command = ['xcrun', 'simctl', 'push', udid, READINESS_PROBE_BUNDLE_ID, payload.path]
            until command_succeeds_before?(deadline, command)
              if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                FastlaneCore::UI.important("Simulator #{udid} did not answer within #{timeout} seconds; starting its tests anyway. Last error: #{@last_probe_error || 'none, it hung'}")
                return false
              end
              sleep READINESS_PROBE_INTERVAL
            end
          end
          waited = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round
          FastlaneCore::UI.message("Simulator #{udid} was ready after #{waited} seconds")
          true
        end

        # simctl itself hangs for as long as the service does, so it needs a deadline of its own.
        def self.command_succeeds_before?(deadline, command)
          Tempfile.create('multi-scan-readiness-error') do |error|
            pid = Process.spawn(*command, out: File::NULL, err: error)
            loop do
              _, status = Process.waitpid2(pid, Process::WNOHANG)
              if status
                @last_probe_error = File.read(error.path).split.join(' ') unless status.success?
                return status.success?
              end

              if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                Process.kill('KILL', pid)
                Process.waitpid(pid)
                return false
              end
              sleep 0.1
            end
          end
        end

        def self.call_simulator_started_callback(options, devices)
          return unless options[:simulator_started_callback]
          return unless options[:platform] == :ios_simulator

          devices.each do |device|
            options[:simulator_started_callback].call(device.udid)
          end
        end
      end
    end
  end
end
