module TestCenter
  module Helper
    module MultiScanManager
      class TestBatchWorkerPool
        def initialize(options)
          @options = options
        end

        def is_serial?
          @options.fetch(:parallel_testrun_count, 1) == 1
        end

        def setup_workers
          if is_serial?
            setup_serial_workers
          else
            setup_parallel_workers
          end
        end

        def setup_cloned_simulators
          return [] unless @options[:platform] == :ios_simulator

          @simhelper = SimulatorHelper.new(
            parallel_testrun_count: @options[:parallel_testrun_count],
            pre_delete_cloned_simulators: @options.fetch(:pre_delete_cloned_simulators, true),
            reuse_simulators_for_parallel_testruns: @options[:reuse_simulators_for_parallel_testruns] || false
          )
          @simhelper.setup
          @clones = @simhelper.parallel_destination_simulators
          main_pid = Process.pid
          unless @options[:reuse_simulators_for_parallel_testruns]
            at_exit do
              clean_up_cloned_simulators(@clones) if Process.pid == main_pid
            end
          end
          # boot all the simulators _before_ calling `xcodebuilt test` to avoid
          # testmanagerd connection failures.
          @clones.flatten.each(&:shutdown)
          @clones.flatten.each(&:disable_hardware_keyboard)
          @clones.flatten.each(&:boot)
          SimulatorHelper.call_simulator_started_callback(@options, @clones.flatten)
          @clones
        end

        def destination_for_worker(worker_index)
          # each worker has its own simulators to work with
          return @options[:destination] unless @options[:platform] == :ios_simulator

          @clones[worker_index].map do |simulator|
            "platform=iOS Simulator,id=#{simulator.udid}"
          end
        end

        def simulator_devices_for_worker(worker_index)
          return nil unless @options[:platform] == :ios_simulator
          @clones[worker_index]
        end

        def setup_parallel_workers
          warmup = CloneWarmup.new(@options[:clone_warmup_lock])
          warmup.hold do
            setup_cloned_simulators
            FastlaneCore::UI.message(clones_state_message) if @options[:platform] == :ios_simulator
            wait_for_all_clones if pristine_clones?
          end
          wait_for_clones_of_other_devices(warmup) if pristine_clones?
          desired_worker_count = @options[:parallel_testrun_count]
          @workers = []
          (0...desired_worker_count).each do |worker_index|
            @workers << ParallelTestBatchWorker.new(parallel_scan_options(worker_index))
          end
        end

        def parallel_scan_options(worker_index)
          options = @options.reject { |key| %i[device devices].include?(key) }
          options[:destination] = destination_for_worker(worker_index)
          if @options[:platform] == :ios_simulator
            options[:scan_devices_override] = simulator_devices_for_worker(worker_index)
          end
          # Give each worker a dedicated raw xcodebuild log. The parent tails it
          # while the child runs, even when the caller did not set buildlog_path.
          options[:buildlog_path] = @options[:buildlog_path] ? buildlog_path_for_worker(worker_index) : Dir.mktmpdir("multi-scan-worker-#{worker_index + 1}-logs-")
          options[:derived_data_path] = derived_data_path_for_worker(worker_index)
          options[:batch_index] = worker_index
          options[:test_batch_results] = @options[:test_batch_results]
          options[:pristine_simulators] = pristine_clones?
          options
        end

        # A batch that starts on the first ready clone runs its first test while the others are still
        # booting and the machine is at its busiest, so no batch starts before every clone answers.
        # They share one deadline, so a clone that never answers costs the timeout once and not once
        # per clone. Only the notification service is checked: other services, Health for one, can
        # still be silent after this.
        def wait_for_all_clones
          timeout = @options[:simulator_ready_timeout].to_i
          return unless timeout.positive?

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          @clones.flatten.each do |simulator|
            left = (deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)).ceil
            SimulatorHelper.wait_until_ready(simulator.udid, [left, 1].max)
          end
        end

        # The clones of a device that is tested at the same time keep the machine just as busy.
        def wait_for_clones_of_other_devices(warmup)
          timeout = @options[:simulator_ready_timeout].to_i
          return unless timeout.positive?
          return if warmup.wait_for_others(timeout)

          FastlaneCore::UI.important("The simulators of another device were not ready within #{timeout} seconds; starting the tests anyway")
        end

        # :reset_simulator already erased the original before the build, and it then had the whole
        # build to boot and settle; nothing was installed on it before it was cloned. Erasing the
        # clones again throws that away and makes all of them set iOS up at the same moment, which
        # is what starves the first tests. When multi_scan did not build, or the erase did not go
        # through, nothing is known about what the clones inherited, so they are erased as before.
        def pristine_clones?
          return false unless @options[:platform] == :ios_simulator
          return false if @options[:reuse_simulators_for_parallel_testruns]

          return false if @options[:test_without_building]

          @simhelper&.cloned_from_erased == true
        end

        # The clones are erased by scan, and only with :reset_simulator
        def clones_state_message
          return 'Fresh simulators are clean, keeping them as they are' if pristine_clones?
          return 'Fresh simulators are not known to be clean, erasing them' if @options[:reset_simulator]

          'Simulators are not erased (:reset_simulator is off), they keep what the originals had'
        end

        def buildlog_path_for_worker(worker_index)
          # ensure that simultaneous simulators are not writing to the same log
          # at the same time.
          File.join(File.expand_path(@options[:buildlog_path]), "worker-#{worker_index + 1}-logs")
        end

        def derived_data_path_for_worker(worker_index)
          # ensure that simultaneous simulators are not writing diagnostics to
          # the same location at the same time.
          Dir.mktmpdir(['derived_data_path', "-worker-#{(worker_index + 1).to_s}"])
        end

        def clean_up_cloned_simulators(clones)
          return if clones.nil?

          clones.flatten.each(&:delete)
        end

        def shutdown_cloned_simulators(clones)
          return if clones.nil?

          clones.flatten.each(&:shutdown)
        end

        def setup_serial_workers
          serial_scan_options = @options.reject { |key| %i[device devices].include?(key) }
          serial_scan_options[:destination] ||= Scan&.config&.fetch(:destination)
          @workers = [ TestBatchWorker.new(serial_scan_options) ]
        end

        def wait_for_worker
          if is_serial?
            return @workers[0]
          else
            if_no_available_workers = Proc.new do
              worker = nil
              loop do
                freed_child_proc_pid = Process.wait
                worker = @workers.find do |w|
                  w.pid == freed_child_proc_pid
                end

                break if worker
              end
              worker.process_results
              worker
            end

            first_ready_to_work_worker = @workers.find(if_no_available_workers) do |worker|
              worker.state == :ready_to_work
            end
          end
        end

        def wait_for_all_workers
          unless is_serial?
            busy_workers = @workers.each.select { |w| w.state == :working }
            # The worker decides how long it is worth waiting for: one the watchdog had to stop
            # may never die, and waiting on it here is what kept whole jobs alive for hours.
            busy_workers.each(&:wait_for_exit)
            shutdown_cloned_simulators(@clones)
            busy_workers.each { |w| w.process_results }
          end
        end
      end
    end
  end
end
